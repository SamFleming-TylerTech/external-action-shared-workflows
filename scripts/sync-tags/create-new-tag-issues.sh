#!/usr/bin/env bash
set -euo pipefail

# Create GitHub issues for new upstream tags that need security review.
# Inputs via env:
#   GH_TOKEN           - GitHub token for gh CLI
#   GITHUB_REPOSITORY  - owner/repo (auto-set by GHA)
#   UPSTREAM_OWNER     - upstream repository owner
#   UPSTREAM_REPO      - upstream repository name
#   SYNC_TAGS_TMPDIR   - directory with the tag files (default /tmp)
#   MAX_NEW_TAG_ISSUES - most issues to create per run (default 10)
# Outputs to $GITHUB_OUTPUT (always, even when stopping early):
#   issues_created           - issues created this run
#   new_tags_deferred        - new tags still without an issue, left for later runs
#   new_tags_deferred_reason - why (cap reached, lookup or create failed); empty if none
#   unsupported_tags_skipped - tags whose names fall outside a-zA-Z0-9._+- (or
#                              are empty once sanitised): warned and skipped, no
#                              issue, not counted as deferred or towards the cap
#
# Tags are handled newest first (sort -rV). Tags that already have an issue
# (open or closed, label upstream-release) are skipped and do not count
# towards the cap, so a backlog (e.g. a first run against a big upstream) is
# worked through over several runs. A failed lookup or create warns, stops
# creating issues and still exits 0: these issues are informational and the
# next run retries (see issue-helpers.sh).

. "$(dirname "${BASH_SOURCE[0]}")/issue-helpers.sh"

MAX_NEW_TAG_ISSUES="$(issue_cap MAX_NEW_TAG_ISSUES 10)"
TITLE_PREFIX="[Security Review] New upstream release: "
NEWEST_FIRST="${SYNC_TAGS_TMPDIR}/new_tags.newest_first.txt"

ISSUES_CREATED=0
DEFERRED=0
UNSUPPORTED=0
CREATING=1
STOP_REASON=""
write_outputs() {
  echo "issues_created=${ISSUES_CREATED}" >> "$GITHUB_OUTPUT"
  echo "unsupported_tags_skipped=${UNSUPPORTED}" >> "$GITHUB_OUTPUT"
  echo "new_tags_deferred=${DEFERRED}" >> "$GITHUB_OUTPUT"
  echo "new_tags_deferred_reason=$([ "${DEFERRED}" -gt 0 ] && echo "${STOP_REASON}")" >> "$GITHUB_OUTPUT"
}
trap write_outputs EXIT

sort -rV "${SYNC_TAGS_TMPDIR}/new_tags.txt" > "${NEWEST_FIRST}"

if ! load_existing_titles all upstream-release "${TITLE_PREFIX}"; then
  echo "::warning::Could not look up existing new-release issues; creating none this run to avoid duplicates (next run retries): ${GH_ERROR}"
  CREATING=0
  STOP_REASON="issue lookup failed"
fi

while IFS= read -r RAW_TAG; do
  [ -z "${RAW_TAG}" ] && continue
  # Sanitize tag name (attacker-controlled upstream input)
  TAG=$(echo "${RAW_TAG}" | tr -cd 'a-zA-Z0-9._+-')
  if [ -z "${TAG}" ] || [ "${TAG}" != "${RAW_TAG}" ]; then
    echo "::warning::Skipping new upstream tag '$(display_tag "${RAW_TAG}")': name has characters outside a-zA-Z0-9._+-; review it by hand."
    UNSUPPORTED=$((UNSUPPORTED + 1))
    continue
  fi

  ISSUE_TITLE="${TITLE_PREFIX}${TAG}"

  if [ "${CREATING}" -eq 0 ] && [ "${STOP_REASON}" = "issue lookup failed" ]; then
    DEFERRED=$((DEFERRED + 1))
    continue
  fi

  if title_exists "${ISSUE_TITLE}"; then
    echo "Issue already exists for tag ${TAG}, skipping"
    continue
  fi

  if [ "${CREATING}" -eq 1 ] && [ "${ISSUES_CREATED}" -ge "${MAX_NEW_TAG_ISSUES}" ]; then
    CREATING=0
    STOP_REASON="cap MAX_NEW_TAG_ISSUES=${MAX_NEW_TAG_ISSUES} reached"
  fi
  if [ "${CREATING}" -eq 0 ]; then
    DEFERRED=$((DEFERRED + 1))
    continue
  fi

  # Peeled commit SHA (annotated tags resolve to their commit, not the tag object)
  TAG_SHA=$(awk -v tag="${TAG}" '$2 == tag {print $1}' "${SYNC_TAGS_TMPDIR}/upstream_tag_commits.txt")
  if [ -z "${TAG_SHA}" ]; then
    TAG_SHA="unknown"
  fi

  if ! create_issue "${ISSUE_TITLE}" "upstream-release,needs-security-review" "## New Upstream Release: ${TAG}

A new tag \`${TAG}\` has been detected in the upstream repository.

- **Upstream Release:** [${TAG}](https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/tag/${TAG})
- **Tag:** \`${TAG}\`
- **Commit SHA:** \`${TAG_SHA}\`

### Security Review Checklist

- [ ] Review the changelog and release notes
- [ ] Diff against the previous tag for unexpected changes
- [ ] Check for new or modified dependencies
- [ ] Run CodeQL or static analysis scan on the release
- [ ] Check for added or modified binary files

### After Review: Create the Tag

Once the security review is complete, create and push the tag:

\`\`\`bash
git tag -a ${TAG} ${TAG_SHA} -m \"Reviewed: \$(date -u +%Y-%m-%dT%H:%M:%SZ) by @reviewer\"
git push origin ${TAG}
\`\`\`

> **Do NOT create the tag until the security review is complete.**"; then
    echo "::warning::Failed to create the issue for tag ${TAG}; creating no more issues this run (next run retries): ${GH_ERROR}"
    CREATING=0
    STOP_REASON="issue create failed"
    DEFERRED=$((DEFERRED + 1))
    continue
  fi

  ISSUES_CREATED=$((ISSUES_CREATED + 1))
  echo "Created issue for tag ${TAG}"
done < "${NEWEST_FIRST}"

if [ "${DEFERRED}" -gt 0 ]; then
  echo "::warning::${DEFERRED} new upstream tag(s) left for later runs (${STOP_REASON}); ${ISSUES_CREATED} issue(s) created this run."
fi
echo "New-tag issues created: ${ISSUES_CREATED}, deferred: ${DEFERRED}"
