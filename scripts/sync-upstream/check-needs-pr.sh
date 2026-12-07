#!/usr/bin/env bash
set -euo pipefail

# Decide whether a sync PR is needed. Runs after a successful push, or when
# already in sync, so a run that pushed but failed before opening a PR is
# recovered by the next run.
#
# needs_pr=false when either:
#   1. the fork's default branch already contains upstream-tracking HEAD
#      (merge-commit merges; fast path, no API call), or
#   2. a MERGED same-repo PR from upstream-tracking into the default branch has
#      headRefOid == upstream-tracking HEAD. upstream-tracking only moves by
#      sync fast-forwards, so that PR's content is exactly this HEAD, whatever
#      the merge method (rebase and squash merges rewrite the SHAs, so (1)
#      never holds for them).
#      Sync PRs must be merged with a merge commit (the PR body says so); rule 2
#      is kept as a safety net so a squash or rebase merge done anyway does not
#      re-open a PR for the same HEAD right after it. It cannot fix the later
#      PRs, which re-show the already-merged commits.
# If the PR lookup fails, warn and keep the ancestry result (an extra PR is the
# safe direction). Git errors fail closed.
#
# Inputs via env: DEFAULT_BRANCH, GH_TOKEN, REPO (owner/name)
# Optional env: TRACKING_REF (fully-qualified ref, default refs/heads/upstream-tracking)
# Outputs to $GITHUB_OUTPUT: needs_pr (true|false), merge_base (SHA or empty),
#   merged_pr (number of the merged PR matched by rule 2, or empty),
#   tracking_sha (the upstream-tracking HEAD these results describe)

SHA_RE='^[0-9a-f]{40}$'
TRACKING_REF="${TRACKING_REF:-refs/heads/upstream-tracking}"
BRANCH_REF="refs/remotes/origin/${DEFAULT_BRANCH:-}"

if [ -z "${DEFAULT_BRANCH:-}" ] || ! git check-ref-format "${BRANCH_REF}"; then
  echo "::error::DEFAULT_BRANCH is missing or not a valid branch name."
  exit 1
fi
if [[ "${TRACKING_REF}" != refs/* ]] || ! git check-ref-format "${TRACKING_REF}"; then
  echo "::error::TRACKING_REF must be a fully-qualified ref (refs/...)."
  exit 1
fi

# resolve <ref>: exact ref only (no tag fallback), peeled to a commit.
resolve() {
  local sha
  sha=$(git show-ref --verify --hash "$1" 2>/dev/null) || return 1
  git rev-parse --verify --quiet "${sha}^{commit}"
}

if ! TRACKING_SHA=$(resolve "${TRACKING_REF}"); then
  echo "::error::Could not resolve ${TRACKING_REF} to a commit."
  exit 1
fi
if ! DEFAULT_SHA=$(resolve "${BRANCH_REF}"); then
  echo "::error::Could not resolve ${BRANCH_REF} to a commit."
  exit 1
fi

RC=0
git merge-base --is-ancestor "${TRACKING_SHA}" "${DEFAULT_SHA}" || RC=$?
case "${RC}" in
  0) NEEDS_PR=false ;;
  1) NEEDS_PR=true ;;
  *) echo "::error::git merge-base --is-ancestor failed (exit ${RC})."; exit 1 ;;
esac

# find_merged_pr: sets PR_FOUND to the number of a merged same-repo PR from
# upstream-tracking into DEFAULT_BRANCH whose head is TRACKING_SHA (empty if
# none). Returns non-zero, with LOOKUP_ERROR set, when the lookup itself failed.
PR_FOUND=""
LOOKUP_ERROR=""
find_merged_pr() {
  local json
  if [ -z "${GH_TOKEN:-}" ] || ! [[ "${REPO:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    LOOKUP_ERROR="GH_TOKEN or REPO is missing or invalid"
    return 1
  fi
  if ! json=$(gh pr list --repo "${REPO}" --head upstream-tracking --base "${DEFAULT_BRANCH}" \
      --state merged --json number,headRefOid,mergedAt,baseRefName,headRefName,isCrossRepository \
      --limit 20); then
    LOOKUP_ERROR="gh pr list failed"
    return 1
  fi
  # Filter again on every field: never trust that the server-side filters held.
  # Entries with a malformed headRefOid or number are ignored.
  if ! PR_FOUND=$(jq -r --arg base "${DEFAULT_BRANCH}" --arg sha "${TRACKING_SHA}" '
      if type != "array" then error("expected a JSON array") else . end
      | [ .[]
          | select(type == "object")
          | select(.baseRefName == $base and .headRefName == "upstream-tracking")
          | select(.isCrossRepository == false)
          | select((.mergedAt | type) == "string")
          | select((.headRefOid | type) == "string" and (.headRefOid | test("^[0-9a-f]{40}$")))
          | select(.headRefOid == $sha)
          | select((.number | type) == "number" and .number >= 1 and .number == (.number | floor))
          | .number ]
      | first // empty' 2>/dev/null <<< "${json}"); then
    PR_FOUND=""
    LOOKUP_ERROR="unexpected gh pr list output"
    return 1
  fi
}

MERGED_PR=""
if [ "${NEEDS_PR}" = "true" ]; then
  if find_merged_pr; then
    if [[ "${PR_FOUND}" =~ ^[1-9][0-9]*$ ]]; then
      MERGED_PR="${PR_FOUND}"
      NEEDS_PR=false
    fi
  else
    echo "::warning::Could not look up merged sync PRs (${LOOKUP_ERROR}); falling back to the ancestry check, which may re-open a PR for changes that are already merged."
  fi
fi

MERGE_BASE=$(git merge-base "${DEFAULT_SHA}" "${TRACKING_SHA}" 2>/dev/null || true)
if ! [[ "${MERGE_BASE}" =~ ${SHA_RE} ]]; then
  MERGE_BASE=""
fi

if [ -n "${MERGED_PR}" ]; then
  echo "Merged sync PR #${MERGED_PR} has head ${TRACKING_SHA}; its content is on ${BRANCH_REF} (rebase or squash merge). No sync PR needed."
elif [ "${NEEDS_PR}" = "true" ]; then
  echo "${BRANCH_REF} does not contain upstream-tracking ${TRACKING_SHA}; a sync PR is needed."
else
  echo "${BRANCH_REF} already contains upstream-tracking ${TRACKING_SHA}; no sync PR needed."
fi
{
  echo "needs_pr=${NEEDS_PR}"
  echo "merge_base=${MERGE_BASE}"
  echo "merged_pr=${MERGED_PR}"
  echo "tracking_sha=${TRACKING_SHA}"
} >> "${GITHUB_OUTPUT}"
