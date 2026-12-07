#!/usr/bin/env bash
# Shared helpers for the sync-tags create-* scripts. Sourced, not executed:
#   . "$(dirname "${BASH_SOURCE[0]}")/issue-helpers.sh"
#
# Failure policy: a failed duplicate lookup or a failed `gh issue create` (rate
# limit, missing label, outage) must never create duplicates. Callers warn with
# the gh error text and stop creating issues for the rest of the run, then
# write their outputs. The security alert scripts (mutation, deletion, drift)
# then exit 1 so the run is red; create-new-tag-issues.sh exits 0 (it is
# informational and the next run retries).
#
# Uses GITHUB_REPOSITORY and SYNC_TAGS_TMPDIR (default /tmp).

SYNC_TAGS_TMPDIR="${SYNC_TAGS_TMPDIR:-/tmp}"
GH_ERROR=""
_ISSUE_HELPER_ID="$(basename "${0}" .sh)"
EXISTING_TITLES_FILE="${SYNC_TAGS_TMPDIR}/${_ISSUE_HELPER_ID}.existing_titles.txt"
GH_ERR_FILE="${SYNC_TAGS_TMPDIR}/${_ISSUE_HELPER_ID}.gh_err.txt"

# issue_cap <VAR_NAME> <default>: prints the value of $VAR_NAME if it is a
# non-negative integer, else warns (when set) and prints <default>.
issue_cap() {
  local name="$1" default="$2" value
  value="${!name:-}"
  if [ -z "${value}" ]; then
    echo "${default}"
  elif [[ "${value}" =~ ^[0-9]+$ ]]; then
    echo "$((10#${value}))"
  else
    echo "::warning::${name}='${value}' is not a non-negative integer; using ${default}" >&2
    echo "${default}"
  fi
}

# load_existing_titles <state> <label> <title-prefix>: titles of every issue
# (not PR) in <state> (open|closed|all) carrying <label> whose title starts with
# <title-prefix>, written to EXISTING_TITLES_FILE. Uses the paginated REST
# issue list (no search: no 1000-result cap, no index lag), one lookup per run
# however large the backlog. The prefix filter separates issue types that share
# a label. Returns 1 with GH_ERROR set if gh fails.
load_existing_titles() {
  local state="$1" label="$2" prefix="$3"
  # The label and state go into a URL, the prefix into a jq string literal.
  if ! [[ "${state}" =~ ^(open|closed|all)$ && "${label}" =~ ^[a-z0-9-]+$ ]] \
    || [[ "${prefix}" == *'"'* || "${prefix}" == *'\'* ]]; then
    echo "::error::load_existing_titles: unsupported arguments '${state}' '${label}' '${prefix}'"
    exit 1
  fi
  : > "${EXISTING_TITLES_FILE}"
  if ! gh api --paginate \
    "repos/${GITHUB_REPOSITORY}/issues?state=${state}&labels=${label}&per_page=100" \
    --jq ".[] | select(.pull_request == null) | .title | select(startswith(\"${prefix}\"))" \
    > "${EXISTING_TITLES_FILE}" 2> "${GH_ERR_FILE}"; then
    GH_ERROR="$(tr '\n' ' ' < "${GH_ERR_FILE}")"
    return 1
  fi
}

# title_exists <title>: 0 if an issue with exactly this title was found by
# load_existing_titles (or created this run), 1 if not. Other grep results are fatal.
title_exists() {
  local rc=0
  grep -Fxq -- "$1" "${EXISTING_TITLES_FILE}" || rc=$?
  if [ "${rc}" -gt 1 ]; then
    echo "::error::Could not read ${EXISTING_TITLES_FILE} (grep exit ${rc})."
    exit 1
  fi
  return "${rc}"
}

# create_issue <title> <labels> <body>: returns 1 with GH_ERROR set if gh fails.
create_issue() {
  if ! gh issue create \
    --repo "${GITHUB_REPOSITORY}" \
    --title "$1" \
    --label "$2" \
    --body "$3" 2> "${GH_ERR_FILE}"; then
    GH_ERROR="$(tr '\n' ' ' < "${GH_ERR_FILE}")"
    return 1
  fi
  # A created title counts as existing for the rest of the run.
  printf '%s\n' "$1" >> "${EXISTING_TITLES_FILE}"
}

# display_tag <raw>: a raw (attacker-controlled) tag name made safe to print in
# a workflow command or summary: control characters dropped, % escaped (the
# runner unescapes %25/%0A/%0D in messages), at most 100 characters.
display_tag() {
  printf '%s' "$1" | tr -d '[:cntrl:]' | sed 's/%/%25/g' | cut -c1-100
}

# summary_list <heading> <lines>: append a bullet list to the job summary
# (not subject to the per-step annotation limits).
summary_list() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -n "$2" ] || return 0
  {
    echo "### $1"
    echo ""
    printf '%s' "$2"
    echo ""
  } >> "${GITHUB_STEP_SUMMARY}"
}
