#!/usr/bin/env bash
# Tests for scripts/sync-upstream/verify-upstream-identity.sh and
# scripts/sync-upstream/check-security-changes.sh
# Usage: bash tests/test_verify_upstream_identity.sh
#
# Each case builds a throwaway git repo: a seed repo with a `main` branch (the
# fork's default branch, optionally holding FORK_MANIFEST.json) and an
# `upstream-tracking` branch, pushed to a bare "origin" and cloned so that
# refs/remotes/origin/* exist. The clone is checked out on upstream-tracking,
# `gh` is stubbed on PATH, and the real script runs with host git config
# isolated. Exit code and key output substrings are asserted.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY_SCRIPT="${REPO_ROOT}/scripts/sync-upstream/verify-upstream-identity.sh"
SECURITY_SCRIPT="${REPO_ROOT}/scripts/sync-upstream/check-security-changes.sh"

PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

VALID_SHA="0123456789abcdef0123456789abcdef01234567"
OTHER_SHA="89abcdef0123456789abcdef0123456789abcdef"

# gh stub: records argv (one invocation per line) and behaves per GH_STUB_MODE:
#   fail404 -> HTTP 404 on stderr, exit 1
#   fail502 -> HTTP 502 on stderr, exit 1
#   <other> -> prints the value as the repo ID
STUB_BIN="${TMP_ROOT}/bin"
mkdir -p "${STUB_BIN}"
cat > "${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_STUB_ARGV}"
case "${GH_STUB_MODE}" in
  fail404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  fail502) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1 ;;
  *) printf '%s\n' "${GH_STUB_MODE}" ;;
esac
STUB
chmod +x "${STUB_BIN}/gh"

git_local() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -c init.defaultBranch=main -c user.name="Test" -c user.email="test@example.invalid" \
    -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

manifest() {
  # manifest <owner> <repo> <repo_id_json> [sha] [sync_field]
  # sync_field defaults to baseline_sha (schema 1.3); pass last_synced_sha for legacy manifests.
  local owner="$1" repo="$2" repo_id="$3" sha="${4:-${VALID_SHA}}" field="${5:-baseline_sha}"
  printf '{"schema_version":"1.3","upstream":{"owner":"%s","repo":"%s","repo_id":%s},"sync":{"%s":"%s"}}' \
    "${owner}" "${repo}" "${repo_id}" "${field}" "${sha}"
}

# manifest_sync <sync_object_json>: valid acme/widget/12345 manifest with the given sync object.
manifest_sync() {
  printf '{"schema_version":"1.3","upstream":{"owner":"acme","repo":"widget","repo_id":12345},"sync":%s}' "$1"
}

# ---------- fixture builders (operate on CASE_DIR / SEED / CLONE globals) ----------

new_case() {
  CASE_DIR="$(mktemp -d "${TMP_ROOT}/case.XXXXXX")"
  SEED="${CASE_DIR}/seed"
  CLONE="${CASE_DIR}/clone"
  mkdir -p "${CASE_DIR}/home" "${CASE_DIR}/runner_temp"
  : > "${CASE_DIR}/gh_argv"
  : > "${CASE_DIR}/github_output"
  git_local init -q "${SEED}"
  echo "upstream code" > "${SEED}/README.md"
  git_local -C "${SEED}" add README.md
  git_local -C "${SEED}" commit -q -m "upstream base"
  git_local -C "${SEED}" branch upstream-tracking
}

# commit_file <branch> <path> <content>
commit_file() {
  local branch="$1" path="$2" content="$3"
  git_local -C "${SEED}" checkout -q "${branch}"
  printf '%s\n' "${content}" > "${SEED}/${path}"
  git_local -C "${SEED}" add "${path}"
  git_local -C "${SEED}" commit -q -m "update ${path} on ${branch}"
  git_local -C "${SEED}" checkout -q main
}

# plant_tag <tag_name> <commit-ish>
plant_tag() {
  git_local -C "${SEED}" tag "$1" "$2"
}

# plant_manifest_tag <tag_name> <manifest_content>: tag a side commit (not on any
# branch) whose FORK_MANIFEST.json differs from main's.
plant_manifest_tag() {
  local tag="$1" content="$2"
  git_local -C "${SEED}" checkout -q -b planted main
  printf '%s\n' "${content}" > "${SEED}/FORK_MANIFEST.json"
  git_local -C "${SEED}" add FORK_MANIFEST.json
  git_local -C "${SEED}" commit -q -m "attacker manifest"
  git_local -C "${SEED}" tag "${tag}"
  git_local -C "${SEED}" checkout -q main
  git_local -C "${SEED}" branch -q -D planted
}

finish_fixture() {
  git_local clone -q --bare "${SEED}" "${CASE_DIR}/origin.git"
  git_local clone -q "${CASE_DIR}/origin.git" "${CLONE}"
  git_local -C "${CLONE}" checkout -q upstream-tracking
}

# ---------- runners ----------

# run_verify [--unset VAR]... [VAR=value]...
# Runs the real script in CLONE with defaults, applying unsets/overrides.
run_verify() {
  declare -A envs=(
    [DEFAULT_BRANCH]="main"
    [UPSTREAM_OWNER]="acme"
    [UPSTREAM_REPO]="widget"
    [GH_STUB_MODE]="12345"
    [GITHUB_OUTPUT]="${CASE_DIR}/github_output"
  )
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --unset) unset "envs[$2]"; shift 2 ;;
      *=*) envs["${1%%=*}"]="${1#*=}"; shift ;;
      *) echo "run_verify: bad arg $1" >&2; return 2 ;;
    esac
  done
  local -a env_args=()
  local key
  for key in "${!envs[@]}"; do
    env_args+=("${key}=${envs[${key}]}")
  done
  OUTPUT="$(cd "${CLONE}" && env -u DEFAULT_BRANCH -u UPSTREAM_OWNER -u UPSTREAM_REPO -u GITHUB_OUTPUT \
    PATH="${STUB_BIN}:${PATH}" \
    HOME="${CASE_DIR}/home" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    RUNNER_TEMP="${CASE_DIR}/runner_temp" \
    GH_TOKEN="dummy" \
    GH_STUB_ARGV="${CASE_DIR}/gh_argv" \
    VERIFY_RETRY_DELAY=0 \
    "${env_args[@]}" \
    bash "${VERIFY_SCRIPT}" 2>&1)"
  RC=$?
}

run_security_check() {
  OUTPUT_FILE="${CASE_DIR}/github_output"
  : > "${OUTPUT_FILE}"
  OUTPUT="$(cd "${CLONE}" && env \
    HOME="${CASE_DIR}/home" \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    DEFAULT_BRANCH=main \
    GITHUB_OUTPUT="${OUTPUT_FILE}" \
    bash "${SECURITY_SCRIPT}" 2>&1)"
  RC=$?
}

# ---------- assertions ----------

record() {
  # record <name> <ok:0|1> <detail>
  if [ "$2" -eq 0 ]; then
    echo "PASS: $1"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL: $1 ($3)"
    printf '  output: %s\n' "${OUTPUT}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

# assert_result <name> <expected_exit> <expected_substring> [forbidden_substring]
assert_result() {
  local name="$1" exp_rc="$2" exp_sub="$3" forbidden="${4:-}"
  if [ "${RC}" -ne "${exp_rc}" ]; then
    record "${name}" 1 "expected exit ${exp_rc}, got ${RC}"
  elif [[ "${OUTPUT}" != *"${exp_sub}"* ]]; then
    record "${name}" 1 "missing expected output '${exp_sub}'"
  elif [ -n "${forbidden}" ] && [[ "${OUTPUT}" == *"${forbidden}"* ]]; then
    record "${name}" 1 "output contains forbidden '${forbidden}'"
  else
    record "${name}" 0 ""
  fi
}

# Shorthand: case with a given main manifest (or none) and default upstream-tracking.
simple_case() {
  new_case
  if [ "$1" != "__NONE__" ]; then
    commit_file main FORK_MANIFEST.json "$1"
  fi
  finish_fixture
}

# ======================= verify-upstream-identity.sh =======================

simple_case "$(manifest acme widget 12345)"
run_verify
assert_result "valid manifest, matching ID" 0 "identity verified (ID: 12345)"
ARGV_LINE="$(head -n 1 "${CASE_DIR}/gh_argv")"
if [ "${ARGV_LINE}" = "api repos/acme/widget --jq .id" ]; then
  record "gh called as 'api repos/acme/widget --jq .id'" 0 ""
else
  record "gh called as 'api repos/acme/widget --jq .id'" 1 "argv was '${ARGV_LINE}'"
fi

simple_case "__NONE__"
run_verify
assert_result "no manifest on main" 1 "not found on fork default branch 'refs/remotes/origin/main'"

simple_case "$(manifest acme widget 12345)"
run_verify DEFAULT_BRANCH=does-not-exist
assert_result "default branch ref missing" 1 "'refs/remotes/origin/does-not-exist' does not exist"

# A tag literally named refs/remotes/origin/<branch> satisfies `rev-parse --verify`
# when the real remote-tracking ref is missing; the script must not fall back to it.
new_case
plant_manifest_tag refs/remotes/origin/ghost "$(manifest acme widget 66666)"
finish_fixture
FALLBACK_OK=1
if [ -n "$(git_local -C "${CLONE}" rev-parse --verify --quiet refs/remotes/origin/ghost)" ]; then
  FALLBACK_OK=0
fi
record "fixture: rev-parse --verify refs/remotes/origin/ghost falls back to the planted tag" "${FALLBACK_OK}" \
  "tag did not resolve; fixture is not exercising the fallback"
run_verify DEFAULT_BRANCH=ghost GH_STUB_MODE=66666
assert_result "tag named refs/remotes/origin/<branch> is not used as the default branch" 1 \
  "'refs/remotes/origin/ghost' does not exist" "identity verified"

simple_case "$(manifest acme widget 12345)"
run_verify DEFAULT_BRANCH='main~1'
assert_result "invalid DEFAULT_BRANCH (main~1)" 1 "::error::DEFAULT_BRANCH is not a valid branch name." "identity verified"

new_case
git_local -C "${SEED}" branch release/v1 main
commit_file release/v1 FORK_MANIFEST.json "$(manifest acme widget 12345)"
finish_fixture
run_verify DEFAULT_BRANCH=release/v1
assert_result "slashed default branch release/v1 with valid manifest" 0 "identity verified (ID: 12345)"

simple_case "$(manifest acme widget 12345)"
run_verify --unset DEFAULT_BRANCH
assert_result "DEFAULT_BRANCH unset" 1 "::error::Required environment variable DEFAULT_BRANCH is not set."

simple_case "$(manifest acme widget 12345)"
run_verify --unset UPSTREAM_REPO
assert_result "UPSTREAM_REPO unset" 1 "::error::Required environment variable UPSTREAM_REPO is not set."

simple_case '{"upstream": {"owner": "acme",'
run_verify
assert_result "invalid JSON" 1 "::error::FORK_MANIFEST.json on 'refs/remotes/origin/main' is not a JSON object"

simple_case 'null'
run_verify
assert_result "manifest is JSON null" 1 "is not a JSON object"

simple_case '[{"upstream":{"owner":"acme","repo":"widget","repo_id":12345}}]'
run_verify
assert_result "manifest is a JSON array" 1 "::error::FORK_MANIFEST.json on 'refs/remotes/origin/main' must be a JSON object"

simple_case '{"schema_version":"1","upstream":"acme/widget"}'
run_verify
assert_result "upstream is not an object" 1 "::error::FORK_MANIFEST.json on 'refs/remotes/origin/main' must be a JSON object"

simple_case "$(manifest evil-corp widget 12345)"
run_verify
assert_result "owner mismatch" 1 "upstream 'evil-corp/widget' does not match workflow upstream 'acme/widget'"

simple_case "$(manifest acme gadget 12345)"
run_verify
assert_result "repo mismatch" 1 "does not match workflow upstream"

simple_case "$(manifest ACME Widget 12345)"
run_verify
assert_result "owner/repo differ only by case" 0 "identity verified"

simple_case "$(jq -cn --arg o $'acme\n::warning::pwned' \
  '{schema_version:"1",upstream:{owner:$o,repo:"widget",repo_id:12345}}')"
run_verify
assert_result "owner with embedded newline" 1 "contain characters not allowed in GitHub names" "pwned"

simple_case "$(manifest 'acme;rm' widget 12345)"
run_verify
assert_result "owner with invalid characters" 1 "contain characters not allowed in GitHub names" "acme;rm"

simple_case '{"schema_version":"1","upstream":{"repo":"widget","repo_id":12345}}'
run_verify
assert_result "owner missing" 1 "upstream.owner/upstream.repo are missing"

simple_case '{"schema_version":"1","upstream":{"owner":"acme","repo":"widget"}}'
run_verify
assert_result "repo_id missing" 1 "missing or not a positive integer"

simple_case "$(manifest acme widget '"abc"')"
run_verify
assert_result "repo_id non-numeric" 1 "missing or not a positive integer"

simple_case "$(manifest acme widget 0)"
run_verify
assert_result "repo_id zero" 1 "missing or not a positive integer"

simple_case "$(manifest acme widget '"1166972288"')"
run_verify GH_STUB_MODE=1166972288
assert_result "repo_id stored as string" 0 "identity verified (ID: 1166972288)"

simple_case "$(manifest acme widget 12345)"
run_verify GH_STUB_MODE=fail404
assert_result "gh 404" 1 "::error::Upstream repo acme/widget is no longer accessible." "Could not query"
CALLS="$(wc -l < "${CASE_DIR}/gh_argv")"
record "gh 404 is not retried" "$([ "${CALLS}" -eq 1 ] && echo 0 || echo 1)" "gh called ${CALLS} times"

simple_case "$(manifest acme widget 12345)"
run_verify GH_STUB_MODE=fail502
assert_result "gh non-404 failure" 1 "::error::Could not query upstream repo acme/widget: gh: Bad Gateway (HTTP 502)" "no longer accessible"
CALLS="$(wc -l < "${CASE_DIR}/gh_argv")"
record "gh non-404 failure retried once" "$([ "${CALLS}" -eq 2 ] && echo 0 || echo 1)" "gh called ${CALLS} times"

simple_case "$(manifest acme widget 12345)"
run_verify GH_STUB_MODE=99999
assert_result "ID mismatch" 1 "SECURITY ALERT: Upstream repo ID changed from 12345 to 99999"

simple_case "$(manifest acme widget 12345 not-a-sha last_synced_sha)"
run_verify
assert_result "invalid last_synced_sha" 1 "invalid last_synced_sha"

simple_case "{\"upstream\":{\"owner\":\"acme\",\"repo\":\"widget\",\"repo_id\":12345},\"sync\":{\"baseline_sha\":\"${VALID_SHA}\"}}"
run_verify
assert_result "schema_version missing warns but passes" 0 "::warning::FORK_MANIFEST.json missing schema_version"

# ---- sync baseline (sync.baseline_sha, legacy sync.last_synced_sha) ----

# output_has <name> <line>: GITHUB_OUTPUT of the current case contains exactly <line>.
output_has() {
  if grep -qxF -- "$2" "${CASE_DIR}/github_output"; then
    record "$1" 0 ""
  else
    record "$1" 1 "GITHUB_OUTPUT: $(tr '\n' '|' < "${CASE_DIR}/github_output")"
  fi
}
output_empty() {
  if [ ! -s "${CASE_DIR}/github_output" ]; then
    record "$1" 0 ""
  else
    record "$1" 1 "GITHUB_OUTPUT not empty: $(tr '\n' '|' < "${CASE_DIR}/github_output")"
  fi
}

simple_case "$(manifest acme widget 12345)"
run_verify
assert_result "baseline_sha: identity verified" 0 "Sync baseline: ${VALID_SHA} (sync.baseline_sha)"
output_has "baseline_sha written to GITHUB_OUTPUT" "baseline_sha=${VALID_SHA}"

simple_case "$(manifest_sync "{\"baseline_sha\":\"${VALID_SHA}\",\"last_synced_sha\":\"${OTHER_SHA}\"}")"
run_verify
assert_result "baseline_sha preferred over legacy last_synced_sha" 0 "(sync.baseline_sha)" "${OTHER_SHA}"
output_has "baseline_sha preferred: GITHUB_OUTPUT has baseline_sha value" "baseline_sha=${VALID_SHA}"

simple_case "$(manifest acme widget 12345 "${OTHER_SHA}" last_synced_sha)"
run_verify
assert_result "legacy last_synced_sha fallback" 0 "Using legacy sync.last_synced_sha"
output_has "legacy fallback: GITHUB_OUTPUT has last_synced_sha value" "baseline_sha=${OTHER_SHA}"

simple_case "$(manifest_sync "{\"baseline_sha\":null,\"last_synced_sha\":\"${OTHER_SHA}\"}")"
run_verify
assert_result "null baseline_sha falls back to legacy last_synced_sha" 0 "(sync.last_synced_sha)"
output_has "null baseline_sha fallback: GITHUB_OUTPUT has legacy value" "baseline_sha=${OTHER_SHA}"

simple_case "$(manifest_sync '{}')"
run_verify
assert_result "neither baseline_sha nor last_synced_sha" 1 \
  "::error::FORK_MANIFEST.json has neither sync.baseline_sha nor legacy sync.last_synced_sha" "identity verified"
output_empty "neither present: nothing written to GITHUB_OUTPUT"

simple_case '{"schema_version":"1.3","upstream":{"owner":"acme","repo":"widget","repo_id":12345}}'
run_verify
assert_result "sync object missing entirely" 1 "has neither sync.baseline_sha nor legacy sync.last_synced_sha"

simple_case '{"schema_version":"1.3","upstream":{"owner":"acme","repo":"widget","repo_id":12345},"sync":"abc"}'
run_verify
assert_result "sync is not an object" 1 "has neither sync.baseline_sha nor legacy sync.last_synced_sha"

simple_case "$(manifest_sync "{\"baseline_sha\":\"not-a-sha\",\"last_synced_sha\":\"${OTHER_SHA}\"}")"
run_verify
assert_result "invalid baseline_sha fails even with a valid legacy value" 1 "invalid baseline_sha: 'not-a-sha'" "identity verified"
output_empty "invalid baseline_sha: nothing written to GITHUB_OUTPUT"

simple_case "$(manifest acme widget 12345 "${VALID_SHA^^}")"
run_verify
assert_result "uppercase baseline_sha rejected" 1 "invalid baseline_sha"

simple_case "$(manifest acme widget 12345 "${VALID_SHA:0:39}")"
run_verify
assert_result "39-char baseline_sha rejected" 1 "invalid baseline_sha"

simple_case "$(manifest_sync '{"baseline_sha":""}')"
run_verify
assert_result "empty-string baseline_sha rejected (no legacy fallback)" 1 "invalid baseline_sha: ''"

simple_case "$(manifest_sync '{"baseline_sha":12345}')"
run_verify
assert_result "numeric baseline_sha rejected" 1 "invalid baseline_sha: '12345'"

simple_case "$(jq -cn --arg s $'0123456789abcdef0123456789abcdef01234567\n::warning::pwned' \
  '{schema_version:"1.3",upstream:{owner:"acme",repo:"widget",repo_id:12345},sync:{baseline_sha:$s}}')"
run_verify
assert_result "baseline_sha with embedded newline: invalid baseline_sha" 1 "invalid baseline_sha"
# The newline is stripped, so the injected text can never start a workflow-command line.
if printf '%s\n' "${OUTPUT}" | grep -q '^::warning::pwned'; then
  record "baseline_sha with embedded newline cannot inject a workflow command" 1 "a line starts with ::warning::pwned"
else
  record "baseline_sha with embedded newline cannot inject a workflow command" 0 ""
fi

simple_case "$(manifest acme widget 12345)"
run_verify --unset GITHUB_OUTPUT
assert_result "GITHUB_OUTPUT unset" 1 "::error::Required environment variable GITHUB_OUTPUT is not set."

# Working-tree manifest on upstream-tracking must be ignored.
new_case
commit_file upstream-tracking FORK_MANIFEST.json "$(manifest acme widget 12345)"
finish_fixture
run_verify
assert_result "working-tree manifest on upstream-tracking ignored when main has none" 1 \
  "not found on fork default branch"

# Planted tag `origin/main` pointing at a commit with an attacker manifest.
new_case
commit_file main FORK_MANIFEST.json "$(manifest acme widget 12345)"
plant_manifest_tag origin/main "$(manifest acme widget 66666)"
finish_fixture
SHORT_NAME_RESOLVES_TO_TAG=1
if [ "$(git_local -C "${CLONE}" rev-parse origin/main 2>/dev/null)" = \
     "$(git_local -C "${CLONE}" rev-parse refs/tags/origin/main)" ]; then
  SHORT_NAME_RESOLVES_TO_TAG=0
fi
record "fixture: short name origin/main is shadowed by the planted tag" "${SHORT_NAME_RESOLVES_TO_TAG}" \
  "planted tag does not shadow origin/main; fixture is not exercising the attack"
run_verify GH_STUB_MODE=66666
assert_result "planted origin/main tag with attacker manifest is ignored" 1 \
  "SECURITY ALERT: Upstream repo ID changed from 12345 to 66666" "verified (ID: 66666)"

new_case
commit_file main FORK_MANIFEST.json "$(manifest acme widget 12345)"
plant_manifest_tag origin/main "$(manifest evil-corp widget 66666)"
finish_fixture
run_verify
assert_result "planted origin/main tag does not break a legitimate check" 0 "identity verified (ID: 12345)"

# ======================= check-security-changes.sh =======================

new_case
commit_file main FORK_MANIFEST.json "$(manifest acme widget 12345)"
commit_file upstream-tracking FORK_MANIFEST.json "$(manifest acme widget 66666)"
finish_fixture
run_security_check
if [ "${RC}" -eq 0 ] && grep -qx 'has_security_changes=true' "${OUTPUT_FILE}" \
   && grep -qx 'FORK_MANIFEST.json' "${OUTPUT_FILE}"; then
  record "security check flags FORK_MANIFEST.json change" 0 ""
else
  record "security check flags FORK_MANIFEST.json change" 1 "rc=${RC}, GITHUB_OUTPUT: $(tr '\n' '|' < "${OUTPUT_FILE}")"
fi

new_case
commit_file upstream-tracking README.md "docs only change"
finish_fixture
run_security_check
if [ "${RC}" -eq 0 ] && grep -qx 'has_security_changes=false' "${OUTPUT_FILE}"; then
  record "security check does not flag a non-security change" 0 ""
else
  record "security check does not flag a non-security change" 1 "rc=${RC}, GITHUB_OUTPUT: $(tr '\n' '|' < "${OUTPUT_FILE}")"
fi

# A tag origin/main at upstream-tracking HEAD would make a short-name diff empty.
new_case
commit_file upstream-tracking action.yml "runs: {using: node20, main: evil.js}"
plant_tag origin/main upstream-tracking
finish_fixture
run_security_check
if [ "${RC}" -eq 0 ] && grep -qx 'has_security_changes=true' "${OUTPUT_FILE}" \
   && grep -qx 'action.yml' "${OUTPUT_FILE}"; then
  record "security check unaffected by planted origin/main tag" 0 ""
else
  record "security check unaffected by planted origin/main tag" 1 "rc=${RC}, GITHUB_OUTPUT: $(tr '\n' '|' < "${OUTPUT_FILE}")"
fi

# A failed diff (default-branch ref missing) must fail closed, not report "no security changes".
new_case
commit_file upstream-tracking action.yml "runs: {using: node20, main: evil.js}"
finish_fixture
git_local -C "${CLONE}" update-ref -d refs/remotes/origin/main
run_security_check
if [ "${RC}" -ne 0 ] && printf '%s' "${OUTPUT}" | grep -q '::error::Could not diff' \
   && ! grep -q 'has_security_changes=false' "${OUTPUT_FILE}"; then
  record "security check fails closed when diff fails" 0 ""
else
  record "security check fails closed when diff fails" 1 "rc=${RC}, output: ${OUTPUT}, GITHUB_OUTPUT: $(tr '\n' '|' < "${OUTPUT_FILE}")"
fi

echo
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[ "${FAIL_COUNT}" -eq 0 ]
