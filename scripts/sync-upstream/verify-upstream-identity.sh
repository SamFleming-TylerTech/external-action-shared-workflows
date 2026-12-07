#!/usr/bin/env bash
set -euo pipefail

# Verify upstream repo identity against FORK_MANIFEST.json (fail closed)
# The manifest is read from the fork's default branch via the fully-qualified
# ref refs/remotes/origin/${DEFAULT_BRANCH}, never from the working tree (the
# checked-out upstream-tracking branch is a pure upstream mirror) and never via
# the short name origin/${DEFAULT_BRANCH}, which a tag of that name would shadow.
# Inputs via env: GH_TOKEN (already set), DEFAULT_BRANCH, UPSTREAM_OWNER, UPSTREAM_REPO
# Optional env: VERIFY_RETRY_DELAY (seconds before retrying a non-404 API failure, default 5)

NAME_RE='^[A-Za-z0-9._-]+$'

# Strip anything that could break out of a workflow command line.
sanitize() {
  printf '%s' "$1" | tr -cd '[:alnum:] ._/:()-' | cut -c1-200
}

for var in DEFAULT_BRANCH UPSTREAM_OWNER UPSTREAM_REPO; do
  if [ -z "${!var:-}" ]; then
    echo "::error::Required environment variable ${var} is not set."
    exit 1
  fi
done

if ! [[ "${UPSTREAM_OWNER}" =~ ${NAME_RE} ]] || ! [[ "${UPSTREAM_REPO}" =~ ${NAME_RE} ]]; then
  echo "::error::UPSTREAM_OWNER/UPSTREAM_REPO contain characters not allowed in GitHub names."
  exit 1
fi

BRANCH_REF="refs/remotes/origin/${DEFAULT_BRANCH}"
if ! git check-ref-format "${BRANCH_REF}"; then
  echo "::error::DEFAULT_BRANCH is not a valid branch name."
  exit 1
fi

CREATED_DIR=""
if [ -z "${RUNNER_TEMP:-}" ]; then
  CREATED_DIR="$(mktemp -d)"
fi
WORK_DIR="${RUNNER_TEMP:-${CREATED_DIR}}"
MANIFEST="$(mktemp "${WORK_DIR}/fork-manifest.XXXXXX")"
GH_ERR="$(mktemp "${WORK_DIR}/gh-stderr.XXXXXX")"
trap 'rm -f "${MANIFEST}" "${GH_ERR}"; if [ -n "${CREATED_DIR}" ]; then rm -rf "${CREATED_DIR}"; fi' EXIT

# show-ref --verify matches only the exact ref; rev-parse would fall back to a
# tag literally named refs/remotes/origin/<branch> when the real ref is missing.
if ! BRANCH_SHA=$(git show-ref --verify --hash "${BRANCH_REF}" 2>/dev/null) \
   || ! git rev-parse --verify --quiet "${BRANCH_SHA}^{commit}" > /dev/null; then
  echo "::error::Fork default branch ref '${BRANCH_REF}' does not exist. Upstream identity cannot be verified."
  exit 1
fi

if ! git show "${BRANCH_SHA}:FORK_MANIFEST.json" > "${MANIFEST}" 2>/dev/null; then
  echo "::error::FORK_MANIFEST.json not found on fork default branch '${BRANCH_REF}'. Upstream identity cannot be verified."
  exit 1
fi

if ! jq -e . "${MANIFEST}" > /dev/null 2>&1; then
  # jq -e also fails for top-level null/false, so the message covers both cases.
  echo "::error::FORK_MANIFEST.json on '${BRANCH_REF}' is not a JSON object (invalid JSON, null or false)."
  exit 1
fi

if ! jq -e 'type=="object" and (.upstream|type=="object")' "${MANIFEST}" > /dev/null 2>&1; then
  echo "::error::FORK_MANIFEST.json on '${BRANCH_REF}' must be a JSON object with an 'upstream' object."
  exit 1
fi

# Validate manifest integrity
SCHEMA_VER=$(jq -r '.schema_version // empty' "${MANIFEST}")
if [ -z "${SCHEMA_VER}" ]; then
  echo "::warning::FORK_MANIFEST.json missing schema_version"
fi

LAST_SHA=$(jq -r '.sync.last_synced_sha? // empty' "${MANIFEST}")
if [ -n "${LAST_SHA}" ] && ! [[ "${LAST_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::FORK_MANIFEST.json has invalid last_synced_sha: '$(sanitize "${LAST_SHA}")'. Manual correction required."
  exit 1
fi

# The manifest must describe the same upstream the workflow was asked to sync
# (GitHub owner/repo names are case-insensitive).
MANIFEST_OWNER=$(jq -r '.upstream.owner // empty' "${MANIFEST}")
MANIFEST_REPO=$(jq -r '.upstream.repo // empty' "${MANIFEST}")
if ! [[ "${MANIFEST_OWNER}" =~ ${NAME_RE} ]] || ! [[ "${MANIFEST_REPO}" =~ ${NAME_RE} ]]; then
  echo "::error::FORK_MANIFEST.json upstream.owner/upstream.repo are missing or contain characters not allowed in GitHub names."
  exit 1
fi
if [ "${MANIFEST_OWNER,,}" != "${UPSTREAM_OWNER,,}" ] || [ "${MANIFEST_REPO,,}" != "${UPSTREAM_REPO,,}" ]; then
  echo "::error::FORK_MANIFEST.json upstream '${MANIFEST_OWNER}/${MANIFEST_REPO}' does not match workflow upstream '${UPSTREAM_OWNER}/${UPSTREAM_REPO}'."
  exit 1
fi

EXPECTED_ID=$(jq -r '.upstream.repo_id // empty' "${MANIFEST}")
if ! [[ "${EXPECTED_ID}" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::FORK_MANIFEST.json upstream.repo_id is missing or not a positive integer: '$(sanitize "${EXPECTED_ID}")'."
  exit 1
fi

# Look up the live upstream repo ID; retry once on non-404 failures.
ACTUAL_ID=""
GH_RC=0
for attempt in 1 2; do
  GH_RC=0
  ACTUAL_ID=$(gh api "repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}" --jq '.id' 2> "${GH_ERR}") || GH_RC=$?
  if [ "${GH_RC}" -eq 0 ] || grep -q 'HTTP 404' "${GH_ERR}"; then
    break
  fi
  if [ "${attempt}" -eq 1 ]; then
    sleep "${VERIFY_RETRY_DELAY:-5}"
  fi
done

if [ "${GH_RC}" -ne 0 ]; then
  if grep -q 'HTTP 404' "${GH_ERR}"; then
    echo "::error::Upstream repo ${UPSTREAM_OWNER}/${UPSTREAM_REPO} is no longer accessible."
  else
    GH_ERR_LINE="$(head -n 1 "${GH_ERR}")"
    echo "::error::Could not query upstream repo ${UPSTREAM_OWNER}/${UPSTREAM_REPO}: $(sanitize "${GH_ERR_LINE:-gh exited ${GH_RC}}")"
  fi
  exit 1
fi

if ! [[ "${ACTUAL_ID}" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Could not query upstream repo ${UPSTREAM_OWNER}/${UPSTREAM_REPO}: unexpected repo ID '$(sanitize "${ACTUAL_ID}")'."
  exit 1
fi

if [ "${ACTUAL_ID}" != "${EXPECTED_ID}" ]; then
  echo "::error::SECURITY ALERT: Upstream repo ID changed from ${EXPECTED_ID} to ${ACTUAL_ID}."
  echo "::error::This may indicate the repository was deleted and re-created (name squatting attack)."
  exit 1
fi

echo "Upstream repo identity verified (ID: ${ACTUAL_ID})"
