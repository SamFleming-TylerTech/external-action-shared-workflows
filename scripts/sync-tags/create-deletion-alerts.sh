#!/usr/bin/env bash
set -euo pipefail

# Create GitHub issues for tags deleted from upstream.
# Inputs via env:
#   GH_TOKEN            - GitHub token for gh CLI
#   GITHUB_REPOSITORY   - owner/repo (auto-set by GHA)
#   UPSTREAM_OWNER      - upstream repository owner
#   UPSTREAM_REPO       - upstream repository name
#   SYNC_TAGS_TMPDIR    - directory with the tag files (default /tmp)
#   MAX_DELETION_ALERTS - most notices to create per run (default 10)
# Outputs to $GITHUB_OUTPUT (always): alerts_created, alerts_deferred,
#   alerts_deferred_reason (empty if nothing was deferred),
#   unsupported_tags_skipped (names outside a-zA-Z0-9._+- or empty once
#   sanitised: warned and skipped, not deferred, no effect on cap or exit code)
#
# One notice per tag: a deletion has no new state to report, so existing
# notices are looked up open AND closed (label upstream-sync, which sync PRs
# and stall issues share, so the title prefix is filtered too) and a closed
# notice stays closed.
#
# An upstream that drops all its tags reports every fork tag as deleted, so
# notices are capped per run, newest tag first; the rest are listed in the job
# summary and left for later runs (cap: exit 0). A failed lookup or create
# creates nothing further and exits 1 so the run is red.

. "$(dirname "${BASH_SOURCE[0]}")/issue-helpers.sh"

MAX_DELETION_ALERTS="$(issue_cap MAX_DELETION_ALERTS 10)"
TITLE_PREFIX="[Security Notice] Upstream tag removed: "
NEWEST_FIRST="${SYNC_TAGS_TMPDIR}/deleted_upstream_tags.newest_first.txt"

ALERTS_CREATED=0
DEFERRED=0
UNSUPPORTED=0
DEFERRED_LINES=""
CREATING=1
STOP_REASON=""
write_outputs() {
  echo "alerts_created=${ALERTS_CREATED}" >> "$GITHUB_OUTPUT"
  echo "unsupported_tags_skipped=${UNSUPPORTED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred=${DEFERRED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred_reason=$([ "${DEFERRED}" -gt 0 ] && echo "${STOP_REASON}")" >> "$GITHUB_OUTPUT"
}
trap write_outputs EXIT

defer() {
  DEFERRED=$((DEFERRED + 1))
  DEFERRED_LINES="${DEFERRED_LINES}- \`$1\`"$'\n'
}

sort -rV "${SYNC_TAGS_TMPDIR}/deleted_upstream_tags.txt" > "${NEWEST_FIRST}"

if ! load_existing_titles all upstream-sync "${TITLE_PREFIX}"; then
  echo "::warning::Could not look up existing deletion notices; creating none this run to avoid duplicates (next run retries): ${GH_ERROR}"
  CREATING=0
  STOP_REASON="issue lookup failed"
fi

while IFS= read -r RAW_TAG; do
  [ -z "${RAW_TAG}" ] && continue
  # Sanitize tag name (attacker-controlled upstream input)
  TAG=$(echo "${RAW_TAG}" | tr -cd 'a-zA-Z0-9._+-')
  if [ -z "${TAG}" ] || [ "${TAG}" != "${RAW_TAG}" ]; then
    echo "::warning::Skipping deleted upstream tag '$(display_tag "${RAW_TAG}")': name has characters outside a-zA-Z0-9._+-; review it by hand."
    UNSUPPORTED=$((UNSUPPORTED + 1))
    continue
  fi

  ISSUE_TITLE="${TITLE_PREFIX}${TAG}"

  if [ "${STOP_REASON}" = "issue lookup failed" ]; then
    defer "${TAG}"
    continue
  fi

  if title_exists "${ISSUE_TITLE}"; then
    echo "Notice already exists for deleted tag ${TAG}, skipping"
    continue
  fi

  if [ "${CREATING}" -eq 1 ] && [ "${ALERTS_CREATED}" -ge "${MAX_DELETION_ALERTS}" ]; then
    CREATING=0
    STOP_REASON="cap MAX_DELETION_ALERTS=${MAX_DELETION_ALERTS} reached"
  fi
  if [ "${CREATING}" -eq 0 ]; then
    defer "${TAG}"
    continue
  fi

  if ! create_issue "${ISSUE_TITLE}" "upstream-sync,needs-security-review" "## Upstream Tag Removed: ${TAG}

The tag \`${TAG}\` exists in this fork but is **no longer present** in the upstream repository.

This could indicate:

- Upstream maintainer **retracted a release** (e.g. due to a bug or vulnerability)
- Upstream repository **housekeeping** (removing old pre-releases)
- A **compromised upstream account** deleting tags before re-creating them

### Required Actions

- [ ] Check the upstream release page for context: [${UPSTREAM_OWNER}/${UPSTREAM_REPO} releases](https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases)
- [ ] Determine if the fork should continue using this tag
- [ ] If the tag was retracted due to a vulnerability, stop using it immediately

> **The fork's tag is unaffected** -- it still exists and points to the original commit."; then
    echo "::warning::Failed to create the deletion notice for tag ${TAG}; creating no more notices this run (next run retries): ${GH_ERROR}"
    CREATING=0
    STOP_REASON="issue create failed"
    defer "${TAG}"
    continue
  fi

  ALERTS_CREATED=$((ALERTS_CREATED + 1))
  echo "Created deletion notice for tag ${TAG}"
done < "${NEWEST_FIRST}"

if [ "${DEFERRED}" -gt 0 ]; then
  summary_list "Upstream tag deletions without a notice yet (${STOP_REASON})" "${DEFERRED_LINES}"
  if [ "${STOP_REASON}" = "issue lookup failed" ] || [ "${STOP_REASON}" = "issue create failed" ]; then
    echo "::error::${DEFERRED} upstream tag deletion notice(s) could not be created (${STOP_REASON}); ${ALERTS_CREATED} created this run. See the job summary for the list."
    exit 1
  fi
  echo "::warning::${DEFERRED} upstream tag deletion notice(s) left for later runs (${STOP_REASON}); ${ALERTS_CREATED} created this run."
fi
