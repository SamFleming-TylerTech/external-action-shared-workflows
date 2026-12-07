#!/usr/bin/env bash
set -euo pipefail

# Create GitHub issues for manifest drift detections.
# Inputs via env:
#   GH_TOKEN           - GitHub token for gh CLI
#   DRIFT_DATA         - multiline drift details from verify-pinned-tags.sh
#   GITHUB_REPOSITORY  - owner/repo (auto-set by GHA)
#   SYNC_TAGS_TMPDIR   - scratch directory (default /tmp)
# Outputs to $GITHUB_OUTPUT (always): alerts_created, alerts_deferred,
#   alerts_deferred_reason (empty if nothing was deferred)
#
# One alert per (tag, live fork SHA): the title carries the live SHA (or
# MISSING), and existing alerts are looked up open AND closed (label
# security-alert, shared with mutation alerts, so the title prefix is filtered
# too). A drift closed as intentional stays closed; the fork tag moving again
# raises a new alert.
#
# Not capped: drift is bounded by the pinned_tags list in the fork's own
# FORK_MANIFEST.json. A failed lookup or create creates nothing further and
# exits 1 so the run is red.

. "$(dirname "${BASH_SOURCE[0]}")/issue-helpers.sh"

TITLE_PREFIX="[SECURITY ALERT] Fork tag drift detected: "

ALERTS_CREATED=0
DEFERRED=0
DEFERRED_LINES=""
STOP_REASON=""
write_outputs() {
  echo "alerts_created=${ALERTS_CREATED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred=${DEFERRED}" >> "$GITHUB_OUTPUT"
  echo "alerts_deferred_reason=$([ "${DEFERRED}" -gt 0 ] && echo "${STOP_REASON}")" >> "$GITHUB_OUTPUT"
}
trap write_outputs EXIT

defer() {
  echo "::warning::Fork tag drift: $1 manifest=$2 live=$3 (alert deferred)"
  DEFERRED=$((DEFERRED + 1))
  DEFERRED_LINES="${DEFERRED_LINES}- \`$1\`: manifest \`$2\`, live \`$3\`"$'\n'
}

if ! load_existing_titles all security-alert "${TITLE_PREFIX}"; then
  echo "::warning::Could not look up existing drift alerts; creating none this run to avoid duplicates (next run retries): ${GH_ERROR}"
  STOP_REASON="issue lookup failed"
fi

while IFS= read -r LINE; do
  [ -z "${LINE}" ] && continue

  RAW_TAG=$(echo "${LINE}" | awk '{print $1}')
  MANIFEST_SHA=$(echo "${LINE}" | awk -F= '{print $2}' | awk '{print $1}' | tr -cd '0-9a-f')
  LIVE_SHA=$(echo "${LINE}" | awk -F= '{print $3}' | tr -cd '0-9a-zA-Z')

  # Sanitize tag name (attacker-controlled upstream input)
  TAG=$(echo "${RAW_TAG}" | tr -cd 'a-zA-Z0-9._+-')
  if [ "${TAG}" != "${RAW_TAG}" ]; then
    echo "::warning::Tag name sanitized: '${RAW_TAG}' -> '${TAG}'"
  fi

  ISSUE_TITLE="${TITLE_PREFIX}${TAG} -> ${LIVE_SHA}"

  if [ "${STOP_REASON}" = "issue lookup failed" ]; then
    defer "${TAG}" "${MANIFEST_SHA}" "${LIVE_SHA}"
    continue
  fi

  if title_exists "${ISSUE_TITLE}"; then
    echo "Alert already exists for drifted tag ${TAG} -> ${LIVE_SHA}, skipping"
    continue
  fi

  if [ -n "${STOP_REASON}" ]; then
    defer "${TAG}" "${MANIFEST_SHA}" "${LIVE_SHA}"
    continue
  fi

  if ! create_issue "${ISSUE_TITLE}" "security-alert,needs-security-review" "## Fork Tag Drift Detected: ${TAG}

The fork's tag \`${TAG}\` no longer matches the SHA recorded in \`FORK_MANIFEST.json\`. This could indicate:

- **Fork-side tampering** (someone force-pushed a tag in the fork)
- **Manual tag recreation** without updating the manifest
- **Manifest corruption** from a bad merge

### Details

| Source | SHA |
|--------|-----|
| **FORK_MANIFEST.json (expected)** | \`${MANIFEST_SHA}\` |
| **Live fork tag** | \`${LIVE_SHA}\` |

### Required Actions

1. **Investigate** who changed the fork tag and why
2. **Verify** the current tag points to reviewed, safe code
3. **Update** FORK_MANIFEST.json if the change was intentional
4. **Revert** the tag if the change was unauthorized

Closing this issue is not undone by later runs while the tag stays at \`${LIVE_SHA}\`; if the tag moves again, a new alert is opened."; then
    echo "::warning::Failed to create the drift alert for tag ${TAG}; creating no more alerts this run (next run retries): ${GH_ERROR}"
    STOP_REASON="issue create failed"
    defer "${TAG}" "${MANIFEST_SHA}" "${LIVE_SHA}"
    continue
  fi

  ALERTS_CREATED=$((ALERTS_CREATED + 1))
  echo "Created drift alert for tag ${TAG} -> ${LIVE_SHA}"
done <<< "${DRIFT_DATA}"

if [ "${DEFERRED}" -gt 0 ]; then
  summary_list "Pinned tag drift without an alert yet (${STOP_REASON})" "${DEFERRED_LINES}"
  echo "::error::${DEFERRED} drift alert(s) could not be created (${STOP_REASON}); ${ALERTS_CREATED} created this run. See the job summary for the list."
  exit 1
fi
