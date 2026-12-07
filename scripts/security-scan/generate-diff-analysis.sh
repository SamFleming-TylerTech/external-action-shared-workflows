#!/usr/bin/env bash
set -euo pipefail

# write_output <key> <value>: append one GITHUB_OUTPUT entry. File lists span
# several lines when more than one file matches; written as key=value, the
# extra lines are bare (the runner rejects the file) or, if they contain `=`,
# read as further outputs. Multi-line values therefore use the heredoc form
# with a random delimiter; single-line values keep the plain key=value form.
write_output() {
  local key="$1" value="$2" delimiter
  if [[ "${value}" == *[$'\n\r']* ]]; then
    delimiter="EOF_$(head -c 16 /dev/urandom | xxd -p)"
    {
      printf '%s<<%s\n' "${key}" "${delimiter}"
      printf '%s\n' "${value}"
      printf '%s\n' "${delimiter}"
    } >> "$GITHUB_OUTPUT"
  else
    printf '%s=%s\n' "${key}" "${value}" >> "$GITHUB_OUTPUT"
  fi
}

# Fully-qualified refs only: a fork tag named origin/<branch> must not shadow
# the remote-tracking branches that define the analysed range.
git fetch --no-tags origin \
  "+refs/heads/upstream-tracking:refs/remotes/origin/upstream-tracking" \
  "+refs/heads/${DEFAULT_BRANCH}:refs/remotes/origin/${DEFAULT_BRANCH}"
if ! BASE_SHA=$(git rev-parse --verify --quiet "refs/remotes/origin/${DEFAULT_BRANCH}^{commit}"); then
  echo "::error::Could not resolve refs/remotes/origin/${DEFAULT_BRANCH} to a commit."
  exit 1
fi
if ! HEAD_SHA=$(git rev-parse --verify --quiet "refs/remotes/origin/upstream-tracking^{commit}"); then
  echo "::error::Could not resolve refs/remotes/origin/upstream-tracking to a commit."
  exit 1
fi

FILES_CHANGED=$(git diff --name-only "${BASE_SHA}...${HEAD_SHA}" | wc -l)
LINES_ADDED=$(git diff --numstat "${BASE_SHA}...${HEAD_SHA}" | awk '{s+=$1} END {print s+0}')
LINES_REMOVED=$(git diff --numstat "${BASE_SHA}...${HEAD_SHA}" | awk '{s+=$2} END {print s+0}')

echo "files_changed=${FILES_CHANGED}" >> "$GITHUB_OUTPUT"
echo "lines_added=${LINES_ADDED}" >> "$GITHUB_OUTPUT"
echo "lines_removed=${LINES_REMOVED}" >> "$GITHUB_OUTPUT"

MANIFEST_CHANGES=$(git diff --name-only "${BASE_SHA}...${HEAD_SHA}" -- 'action.yml' 'action.yaml' || true)
write_output manifest_changes "${MANIFEST_CHANGES:-None}"

SCRIPT_CHANGES=$(git diff --name-only "${BASE_SHA}...${HEAD_SHA}" -- '*.sh' '*.ps1' '*.py' || true)
write_output script_changes "${SCRIPT_CHANGES:-None}"

BINARY_CHANGES=$(git diff --numstat "${BASE_SHA}...${HEAD_SHA}" | grep -E '^-\s+-\s+' | awk '{print $3}' || true)
write_output binary_changes "${BINARY_CHANGES:-None}"

echo "base_sha=${BASE_SHA}" >> "$GITHUB_OUTPUT"
echo "head_sha=${HEAD_SHA}" >> "$GITHUB_OUTPUT"
