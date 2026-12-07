#!/usr/bin/env bash
set -euo pipefail

# Create GitHub issues for upstream tag mutations (SHA changed).
# Inputs via env:
#   GH_TOKEN            - GitHub token for gh CLI
#   MUTATED_DATA        - multiline mutation details from detect-tag-mutations.sh
#   GITHUB_REPOSITORY   - owner/repo (auto-set by GHA)
#   UPSTREAM_OWNER      - upstream repository owner
#   UPSTREAM_REPO       - upstream repository name
#   SYNC_TAGS_TMPDIR    - scratch directory (default /tmp)
#   MAX_MUTATION_ALERTS - most alerts to create per run (default 10)
# Outputs to $GITHUB_OUTPUT (always): alerts_created, alerts_deferred,
#   alerts_deferred_reason (empty if nothing was deferred),
#   unsupported_tags (names outside a-zA-Z0-9._+- or empty once sanitised)
#
# A mutated tag whose name cannot be used as-is gets no issue (the name would be
# mangled), but it is a tag the fork carries and it moved, so it is not just
# skipped: it is reported with ::error:: and in the job summary, and the step
# exits 1. It does not count as deferred or towards the cap.
#
# One alert per (tag, upstream commit): the title carries the full upstream
# SHA, and existing alerts are looked up open AND closed (label
# security-alert). A benign re-tag closed by a reviewer stays closed; a later
# re-point to another commit raises a new alert. The full SHA (not a short
# prefix) is used because an attacker could grind a commit whose short SHA
# matches a closed benign alert and so suppress the new one.
#
# A mass re-tag (every upstream tag force-pushed, as in past supply chain
# attacks) would otherwise mean one issue per tag and trip GitHub's content
# creation limits, so alerts are capped per run, newest tag first; the rest are
# listed in the job summary and alerted on later runs (cap: exit 0). A failed
# lookup or create creates nothing further and exits 1 so the run is red.

. "$(dirname "${BASH_SOURCE[0]}")/issue-helpers.sh"

MAX_MUTATION_ALERTS="$(issue_cap MAX_MUTATION_ALERTS 10)"
TITLE_PREFIX="[SECURITY ALERT] Upstream tag mutated: "
DATA_FILE="${SYNC_TAGS_TMPDIR}/mutation_alerts.newest_first.txt"

ALERTS_CREATED=0
DEFERRED=0
UNSUPPORTED=0
UNSUPPORTED_LINES=""
DEFERRED_LINES=""
CREATING=1
STOP_REASON=""
write_outputs() {
  echo "alerts_created=${ALERTS_CREATED}" >> "$GITHUB_OUTPUT"
  echo "unsupported_tags=${UNSUPPORTED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred=${DEFERRED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred_reason=$([ "${DEFERRED}" -gt 0 ] && echo "${STOP_REASON}")" >> "$GITHUB_OUTPUT"
}
trap write_outputs EXIT

# defer <tag> <upstream> <fork>: count, warn and remember a mutation left unalerted.
defer() {
  echo "::warning::Upstream tag mutated: $1 upstream=$2 fork=$3 (alert deferred)"
  DEFERRED=$((DEFERRED + 1))
  DEFERRED_LINES="${DEFERRED_LINES}- \`$1\`: upstream \`$2\`, fork \`$3\`"$'\n'
}

printf '%s\n' "${MUTATED_DATA}" | sort -rV > "${DATA_FILE}"

if ! load_existing_titles all security-alert "${TITLE_PREFIX}"; then
  echo "::warning::Could not look up existing mutation alerts; creating none this run to avoid duplicates (next run retries): ${GH_ERROR}"
  CREATING=0
  STOP_REASON="issue lookup failed"
fi

while IFS= read -r LINE; do
  [ -z "${LINE}" ] && continue

  RAW_TAG=$(echo "${LINE}" | awk '{print $1}')
  UPSTREAM_SHA=$(echo "${LINE}" | awk -F= '{print $2}' | awk '{print $1}' | tr -cd '0-9a-f')
  FORK_SHA=$(echo "${LINE}" | awk -F= '{print $3}' | tr -cd '0-9a-f')
  # Sanitize tag name (attacker-controlled upstream input)
  TAG=$(echo "${RAW_TAG}" | tr -cd 'a-zA-Z0-9._+-')
  if [ -z "${TAG}" ] || [ "${TAG}" != "${RAW_TAG}" ]; then
    SHOWN="$(display_tag "${RAW_TAG}")"
    echo "::error::Upstream tag mutated: '${SHOWN}' upstream=${UPSTREAM_SHA} fork=${FORK_SHA}; its name has characters outside a-zA-Z0-9._+- so no alert issue was opened. Investigate by hand."
    UNSUPPORTED=$((UNSUPPORTED + 1))
    UNSUPPORTED_LINES="${UNSUPPORTED_LINES}- \`${SHOWN}\`: upstream \`${UPSTREAM_SHA}\`, fork \`${FORK_SHA}\`"$'\n'
    continue
  fi

  ISSUE_TITLE="${TITLE_PREFIX}${TAG} -> ${UPSTREAM_SHA}"

  if [ "${STOP_REASON}" = "issue lookup failed" ]; then
    defer "${TAG}" "${UPSTREAM_SHA}" "${FORK_SHA}"
    continue
  fi

  if title_exists "${ISSUE_TITLE}"; then
    echo "Alert already exists for mutated tag ${TAG} -> ${UPSTREAM_SHA}, skipping"
    continue
  fi

  if [ "${CREATING}" -eq 1 ] && [ "${ALERTS_CREATED}" -ge "${MAX_MUTATION_ALERTS}" ]; then
    CREATING=0
    STOP_REASON="cap MAX_MUTATION_ALERTS=${MAX_MUTATION_ALERTS} reached"
  fi
  if [ "${CREATING}" -eq 0 ]; then
    defer "${TAG}" "${UPSTREAM_SHA}" "${FORK_SHA}"
    continue
  fi

  if ! create_issue "${ISSUE_TITLE}" "upstream-sync,needs-security-review,security-alert" "## Upstream Tag Mutation Detected: ${TAG}

The upstream tag \`${TAG}\` now points to a **different commit** than the fork's copy. This could indicate:

- A **supply chain attack** (tag force-pushed to malicious code)
- An upstream maintainer **re-tagging** a release (bad practice but sometimes benign)
- A **compromised upstream account**

### Details

| | SHA |
|---|---|
| **Fork (pinned)** | \`${FORK_SHA}\` |
| **Upstream (changed)** | \`${UPSTREAM_SHA}\` |

### Upstream comparison

[\`${FORK_SHA}...${UPSTREAM_SHA}\`](https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/compare/${FORK_SHA}...${UPSTREAM_SHA})

### Required Actions

1. **Do NOT update the fork tag** until investigation is complete
2. Review the diff between the two SHAs above
3. Check upstream release notes and issue tracker for explanations
4. Contact the upstream maintainer if no explanation is found
5. If benign: close this issue with a note explaining the change. It is not reopened for this upstream commit; if upstream re-points \`${TAG}\` again, a new alert is opened.
6. If malicious: consider removing the fork tag and notifying dependent teams

> **The fork's tag is safe** -- it still points to the original reviewed commit."; then
    echo "::warning::Failed to create the mutation alert for tag ${TAG}; creating no more alerts this run (next run retries): ${GH_ERROR}"
    CREATING=0
    STOP_REASON="issue create failed"
    defer "${TAG}" "${UPSTREAM_SHA}" "${FORK_SHA}"
    continue
  fi

  ALERTS_CREATED=$((ALERTS_CREATED + 1))
  echo "Created mutation alert for tag ${TAG} -> ${UPSTREAM_SHA}"
done < "${DATA_FILE}"

summary_list "Upstream tag mutations with unsupported tag names (no issue opened; investigate by hand)" "${UNSUPPORTED_LINES}"
FAILED=0
[ "${UNSUPPORTED}" -gt 0 ] && FAILED=1

if [ "${DEFERRED}" -gt 0 ]; then
  summary_list "Upstream tag mutations without an alert yet (${STOP_REASON})" "${DEFERRED_LINES}"
  if [ "${STOP_REASON}" = "issue lookup failed" ] || [ "${STOP_REASON}" = "issue create failed" ]; then
    echo "::error::${DEFERRED} tag mutation alert(s) could not be created (${STOP_REASON}); ${ALERTS_CREATED} created this run. See the job summary for the list."
    exit 1
  fi
  echo "::warning::${DEFERRED} tag mutation alert(s) left for later runs (${STOP_REASON}); ${ALERTS_CREATED} created this run."
fi
exit "${FAILED}"
