#!/usr/bin/env bash
set -euo pipefail

# Check that upstream-tracking stays on the history line of the manifest's
# fixed sync baseline (FORK_MANIFEST.json sync.baseline_sha).
# Usage: check-baseline.sh pre|post
#   pre  (after compare, before merge): the baseline commit must exist locally
#        (fork history plus fetched upstream), and the baseline and the
#        tracking commit must be on one line: baseline is an ancestor of the
#        tracking commit, or the tracking commit is an ancestor of the baseline
#        (forks created with --existing start behind upstream HEAD).
#   post (after a successful merge, or when already in sync): the baseline must
#        be an ancestor of the tracking commit.
# Inputs via env:
#   BASELINE_SHA  40-char lowercase SHA (from the identity step)
#   TRACKING_REF  fully-qualified ref (refs/...) or 40-char SHA of the tracking
#                 commit (default: refs/heads/upstream-tracking)

SHA_RE='^[0-9a-f]{40}$'

# Strip anything that could break out of a workflow command line.
sanitize() {
  printf '%s' "$1" | tr -cd '[:alnum:] ._/:()-' | cut -c1-200
}

MODE="${1:-}"
if [ "${MODE}" != "pre" ] && [ "${MODE}" != "post" ]; then
  echo "::error::check-baseline.sh: mode must be 'pre' or 'post', got '$(sanitize "${MODE}")'."
  exit 1
fi

BASELINE_SHA="${BASELINE_SHA:-}"
if ! [[ "${BASELINE_SHA}" =~ ${SHA_RE} ]]; then
  echo "::error::Sync baseline SHA is missing or not a 40-char lowercase SHA: '$(sanitize "${BASELINE_SHA}")'. The identity step must provide sync.baseline_sha."
  exit 1
fi

TRACKING_REF="${TRACKING_REF:-refs/heads/upstream-tracking}"
if [[ "${TRACKING_REF}" =~ ${SHA_RE} ]]; then
  TRACKING_SHA="${TRACKING_REF}"
elif [[ "${TRACKING_REF}" == refs/* ]] && git check-ref-format "${TRACKING_REF}"; then
  # show-ref --verify matches only the exact ref; rev-parse would fall back to a
  # tag literally named like the ref when the real one is missing.
  if ! TRACKING_SHA=$(git show-ref --verify --hash "${TRACKING_REF}" 2>/dev/null); then
    echo "::error::Tracking ref '${TRACKING_REF}' does not exist; cannot check the sync baseline."
    exit 1
  fi
else
  echo "::error::TRACKING_REF must be a fully-qualified ref (refs/...) or a 40-char SHA: '$(sanitize "${TRACKING_REF}")'."
  exit 1
fi
if ! TRACKING_SHA=$(git rev-parse --verify --quiet "${TRACKING_SHA}^{commit}"); then
  echo "::error::Tracking ref '$(sanitize "${TRACKING_REF}")' does not resolve to a commit; cannot check the sync baseline."
  exit 1
fi

if ! git cat-file -e "${BASELINE_SHA}^{commit}" 2>/dev/null; then
  echo "::error::Sync baseline ${BASELINE_SHA} was not found in fork or upstream history. Upstream may have rewritten its history, or FORK_MANIFEST.json sync.baseline_sha is wrong."
  exit 1
fi

# is_ancestor <a> <b>: 0 if a is an ancestor of b, 1 if not; exits on git errors.
is_ancestor() {
  local rc=0
  git merge-base --is-ancestor "$1" "$2" || rc=$?
  if [ "${rc}" -gt 1 ]; then
    echo "::error::git merge-base --is-ancestor $1 $2 failed (exit ${rc}); cannot check the sync baseline."
    exit 1
  fi
  return "${rc}"
}

if [ "${MODE}" = "pre" ]; then
  if is_ancestor "${BASELINE_SHA}" "${TRACKING_SHA}"; then
    echo "Baseline ${BASELINE_SHA} is an ancestor of upstream-tracking ${TRACKING_SHA}."
  elif is_ancestor "${TRACKING_SHA}" "${BASELINE_SHA}"; then
    echo "upstream-tracking ${TRACKING_SHA} is behind baseline ${BASELINE_SHA} (fork created with --existing); the sync will move it past the baseline."
  else
    echo "::error::upstream-tracking ${TRACKING_SHA} and baseline ${BASELINE_SHA} are not on one history line: upstream-tracking was replaced or rewound off the baseline's history."
    exit 1
  fi
else
  if ! is_ancestor "${BASELINE_SHA}" "${TRACKING_SHA}"; then
    echo "::error::Sync baseline ${BASELINE_SHA} is not an ancestor of upstream-tracking ${TRACKING_SHA} after the sync; upstream history no longer contains the baseline."
    exit 1
  fi
  echo "Baseline ${BASELINE_SHA} is an ancestor of upstream-tracking ${TRACKING_SHA}."
fi
