#!/usr/bin/env bash
# Collect the post-run sync status for the job summary and the sync-stalled issue.
# Runs with if: always(); it must never fail the job, so problems are reported
# as ::warning:: and the script always exits 0 (deliberately no `set -e`/`-u`).
#
# Inputs via env:
#   DEFAULT_BRANCH         upstream/fork default branch name
#   JOB_STATUS             job.status (success|failure|cancelled)
#   FETCH_OUTCOME, IDENTITY_OUTCOME, BASELINE_PRE_OUTCOME, MERGE_OUTCOME,
#   BASELINE_POST_OUTCOME, PUSH_OUTCOME   steps.<id>.outcome
#   MERGE_SUCCESS          steps.merge.outputs.merge_success
#   PR_NUMBER              sync PR number, if any
#   NEEDS_PR, MERGED_PR, NEEDS_PR_TRACKING_SHA   steps.needs-pr outputs: a merged
#                          sync PR whose head is the tracking SHA (rebase or
#                          squash merge) also counts as merged
# Outputs to $GITHUB_OUTPUT: tracking_sha, upstream_sha, commits_behind,
#   oldest_unsynced_date, merged, merged_pr, reason, result
# Writes a markdown table to $GITHUB_STEP_SUMMARY.
set -o pipefail
trap 'exit 0' EXIT

SHA_RE='^[0-9a-f]{40}$'

warn() { echo "::warning::$*"; }

# resolve_ref <fully-qualified ref>: exact ref only (no tag fallback), peeled.
resolve_ref() {
  local sha
  sha=$(git show-ref --verify --hash "$1" 2>/dev/null) || return 1
  sha=$(git rev-parse --verify --quiet "${sha}^{commit}" 2>/dev/null) || return 1
  [[ "${sha}" =~ ${SHA_RE} ]] || return 1
  printf '%s' "${sha}"
}

TRACKING_SHA=""
UPSTREAM_SHA=""
COMMITS_BEHIND=""
OLDEST_DATE=""
MERGED=""
REASON=""
RESULT=""

BRANCH_OK=false
if [ -n "${DEFAULT_BRANCH:-}" ] && git check-ref-format "refs/remotes/upstream/${DEFAULT_BRANCH}" 2>/dev/null; then
  BRANCH_OK=true
else
  warn "Sync status: DEFAULT_BRANCH is missing or invalid; upstream and default-branch status unavailable."
fi
BRANCH_LABEL="$(printf '%s' "${DEFAULT_BRANCH:-}" | tr -cd '[:alnum:]._/-' | cut -c1-100)"

# Tracking SHA after the run: local HEAD if this run pushed it, otherwise the
# fork's upstream-tracking as fetched at checkout.
if [ "${PUSH_OUTCOME:-}" = "success" ]; then
  TRACKING_SHA=$(git rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || TRACKING_SHA=""
  [[ "${TRACKING_SHA}" =~ ${SHA_RE} ]] || TRACKING_SHA=""
else
  TRACKING_SHA=$(resolve_ref refs/remotes/origin/upstream-tracking) || TRACKING_SHA=""
fi
[ -n "${TRACKING_SHA}" ] || warn "Sync status: could not determine the upstream-tracking SHA."

if [ "${BRANCH_OK}" = "true" ]; then
  UPSTREAM_SHA=$(resolve_ref "refs/remotes/upstream/${DEFAULT_BRANCH}") || UPSTREAM_SHA=""
  [ -n "${UPSTREAM_SHA}" ] || warn "Sync status: could not resolve refs/remotes/upstream/${BRANCH_LABEL}."
fi

if [ -n "${TRACKING_SHA}" ] && [ -n "${UPSTREAM_SHA}" ]; then
  COMMITS_BEHIND=$(git rev-list --count "${TRACKING_SHA}..${UPSTREAM_SHA}" 2>/dev/null) || COMMITS_BEHIND=""
  [[ "${COMMITS_BEHIND}" =~ ^[0-9]+$ ]] || { COMMITS_BEHIND=""; warn "Sync status: could not count commits behind upstream."; }
  if [ -n "${COMMITS_BEHIND}" ] && [ "${COMMITS_BEHIND}" -gt 0 ]; then
    # sed reads all input, so no SIGPIPE under pipefail.
    OLDEST_TS=$(git log --format=%ct "${TRACKING_SHA}..${UPSTREAM_SHA}" 2>/dev/null | sort -n | sed -n 1p)
    if [[ "${OLDEST_TS}" =~ ^[0-9]+$ ]]; then
      OLDEST_DATE=$(date -u -d "@${OLDEST_TS}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || OLDEST_DATE=""
    fi
    [ -n "${OLDEST_DATE}" ] || warn "Sync status: could not determine the oldest unsynced upstream commit date."
  fi
fi

if [ -n "${TRACKING_SHA}" ] && [ "${BRANCH_OK}" = "true" ]; then
  if DEFAULT_SHA=$(resolve_ref "refs/remotes/origin/${DEFAULT_BRANCH}"); then
    git merge-base --is-ancestor "${TRACKING_SHA}" "${DEFAULT_SHA}" 2>/dev/null
    case "$?" in
      0) MERGED=true ;;
      1) MERGED=false ;;
      *) warn "Sync status: git merge-base --is-ancestor failed." ;;
    esac
  else
    warn "Sync status: could not resolve refs/remotes/origin/${BRANCH_LABEL}."
  fi
fi

# Rebase/squash merges rewrite SHAs, so ancestry never holds for them. The
# needs-pr step matched a merged sync PR by head SHA; trust it only for the
# same tracking SHA this step reports.
MERGED_PR_OK=""
if [ "${MERGED}" != "true" ] && [ "${NEEDS_PR:-}" = "false" ] \
   && [[ "${MERGED_PR:-}" =~ ^[1-9][0-9]*$ ]] && [ -n "${TRACKING_SHA}" ] \
   && [ "${NEEDS_PR_TRACKING_SHA:-}" = "${TRACKING_SHA}" ]; then
  MERGED=true
  MERGED_PR_OK="${MERGED_PR}"
fi

PR_NUMBER_OK=""
[[ "${PR_NUMBER:-}" =~ ^[1-9][0-9]*$ ]] && PR_NUMBER_OK="${PR_NUMBER}"

case "${JOB_STATUS:-}" in
  success)
    if [ -n "${TRACKING_SHA}" ] && [ -n "${UPSTREAM_SHA}" ] && [ "${TRACKING_SHA}" != "${UPSTREAM_SHA}" ]; then
      REASON=other
      RESULT="Stalled: upstream-tracking did not reach upstream HEAD"
    else
      RESULT="Success"
    fi
    ;;
  cancelled)
    RESULT="Cancelled"
    ;;
  *)
    # Reasons: fetch|identity|baseline|divergence|tampering|push|other
    if [ "${FETCH_OUTCOME:-}" = "failure" ]; then
      REASON=fetch
    elif [ "${IDENTITY_OUTCOME:-}" = "failure" ]; then
      REASON=identity
    elif [ "${BASELINE_PRE_OUTCOME:-}" = "failure" ] || [ "${BASELINE_POST_OUTCOME:-}" = "failure" ]; then
      REASON=baseline
    elif [ "${MERGE_SUCCESS:-}" = "false" ]; then
      REASON=divergence
    elif [ "${MERGE_OUTCOME:-}" = "failure" ]; then
      REASON=tampering
    elif [ "${PUSH_OUTCOME:-}" = "failure" ]; then
      REASON=push
    else
      REASON=other
    fi
    RESULT="Failed (reason: ${REASON})"
    ;;
esac

case "${MERGED}" in
  true)
    MERGED_LABEL="Merged into \`${BRANCH_LABEL}\`"
    [ -n "${MERGED_PR_OK}" ] && MERGED_LABEL="${MERGED_LABEL} (PR #${MERGED_PR_OK})"
    ;;
  false)
    if [ -n "${PR_NUMBER_OK}" ]; then
      MERGED_LABEL="Awaiting review (PR #${PR_NUMBER_OK})"
    else
      MERGED_LABEL="Awaiting review (no open sync PR)"
    fi
    ;;
  *) MERGED_LABEL="Unknown" ;;
esac

code_or() { if [ -n "$1" ]; then printf '`%s`' "$1"; else printf '%s' "$2"; fi; }

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "tracking_sha=${TRACKING_SHA}"
    echo "upstream_sha=${UPSTREAM_SHA}"
    echo "commits_behind=${COMMITS_BEHIND}"
    echo "oldest_unsynced_date=${OLDEST_DATE}"
    echo "merged=${MERGED}"
    echo "merged_pr=${MERGED_PR_OK}"
    echo "reason=${REASON}"
    echo "result=${RESULT}"
  } >> "${GITHUB_OUTPUT}" 2>/dev/null || warn "Sync status: could not write step outputs."
else
  warn "Sync status: GITHUB_OUTPUT is not set; step outputs not written."
fi

SUMMARY="$(
  echo "### Upstream sync status"
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Upstream HEAD | $(code_or "${UPSTREAM_SHA}" unknown) |"
  echo "| Tracking HEAD (\`upstream-tracking\`) | $(code_or "${TRACKING_SHA}" unknown) |"
  echo "| Commits behind upstream | ${COMMITS_BEHIND:-unknown} |"
  if [ -n "${OLDEST_DATE}" ]; then
    echo "| Oldest unsynced upstream commit | ${OLDEST_DATE} |"
  fi
  echo "| Default branch | ${MERGED_LABEL} |"
  echo "| Result | ${RESULT:-unknown} |"
)"
echo "${SUMMARY}"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  printf '%s\n' "${SUMMARY}" >> "${GITHUB_STEP_SUMMARY}" 2>/dev/null || warn "Sync status: could not write the job summary."
else
  warn "Sync status: GITHUB_STEP_SUMMARY is not set; job summary not written."
fi
exit 0
