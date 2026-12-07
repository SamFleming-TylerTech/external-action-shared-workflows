#!/usr/bin/env bash
# Sync Tags tests: the real `run:` bodies of .github/workflows/sync-tags.yml
# (extracted with python3 + PyYAML) and the scripts/sync-tags/*.sh they call,
# run against local bare repos standing in for upstream and fork:
#   1. Workflow wiring: the steps exist, fetch steps pass the right
#      OUTPUT_PREFIX, mutation/deletion alerts run before the new-tag issue step
#      (so it can never suppress them) with their `if:` conditions intact, and
#      every `comm` and non -V `sort` runs under LC_ALL=C (the tag lists are
#      written in `sort -V` order, which is not the collation comm needs).
#   2. Fetch -> new tags -> mutations -> deletions -> pinned-tag check for:
#      interleaved versions (v1.9.0/v1.10.0, v2/v10, v1.0.0-rc1/v1.0.0), a fork
#      holding a subset, upstream/fork/both without tags, annotated vs
#      lightweight tags, a real mutation, a real new tag and deletion, and
#      pinned-tag drift.
#   3. Fail-closed checks: unreachable remote, missing fork tag data.
#   4. The create-* issue steps with a stateful `gh` stub (REST issue list
#      with state/label filters, pagination, open/closed issues, PRs): the
#      exact lookup per script, the peeled commit SHA for annotated tags, the
#      per-run caps (newest first, backlog worked off over later runs; cap
#      exits 0), closed alerts staying closed and re-points raising new ones,
#      lookup/create failures (no duplicates, outputs written; exit 1 for the
#      security alerts, exit 0 for new-tag issues).
#   5. The whole job with every `if:` evaluated from the YAML: a failed alert
#      step does not stop later steps (!cancelled()), a failed fetch does not
#      let anything act on missing data, an upstream fetch failure still runs
#      the fork-only drift check, a failed find-new-tags does not skip mutation
#      or deletion detection, a failed manifest checkout does not read as "no
#      drift", the Summary says N/A for checks that did not run, and a
#      cancelled run does not proceed.
#   6. Tag names outside a-zA-Z0-9._+- (or empty once sanitised): no issue;
#      skipped with a warning for new tags and deletions, ::error:: and exit 1
#      for mutations; never counted as deferred or towards a cap.
# Usage: bash tests/test_sync_tags_scripts.sh
#
# Hermetic: `git ls-remote` runs against local bare repos (no network), host
# git config is isolated, and every case gets its own SYNC_TAGS_TMPDIR so the
# scripts never touch the real /tmp/*_tags*.txt files the workflow uses.
# Steps run like Actions' default shell for `run:` without `shell:` (bash -e).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/sync-tags.yml"
SCRIPTS_DIR="${REPO_ROOT}/scripts/sync-tags"

if ! python3 -I -c 'import yaml' 2>/dev/null; then
  echo "FAIL: python3 with PyYAML is required (e.g. 'pip install pyyaml' or 'apt-get install python3-yaml')"
  echo
  echo "Summary: 0 passed, 1 failed"
  exit 1
fi

PASS_COUNT=0
FAIL_COUNT=0
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

git_local() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -c init.defaultBranch=main -c user.name="Test" -c user.email="test@example.invalid" \
    -c commit.gpgsign=false -c tag.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

record() {
  # record <name> <ok:0|1> <detail>
  if [ "$2" -eq 0 ]; then
    echo "PASS: $1"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL: $1 ($3)"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

# check <name> <detail> <command...>: PASS if the command succeeds.
check() {
  local name="$1" detail="$2"
  shift 2
  if "$@"; then record "${name}" 0 ""; else record "${name}" 1 "${detail}"; fi
}

# ============================ 1. workflow wiring ============================

STEP_DIR="${TMP_ROOT}/steps"
mkdir -p "${STEP_DIR}"
# Every step of the job gets a short key (an unknown step name fails the
# extraction, so a new step cannot slip past these tests). Per key: <key>.sh
# (run body, run steps only), <key>.if, <key>.id, <key>.env (literal env
# values). "order" lists all keys in workflow order.
if python3 -I - "${WORKFLOW}" "${STEP_DIR}" <<'PY'
import sys, yaml, pathlib
wf = yaml.safe_load(open(sys.argv[1]))
out = pathlib.Path(sys.argv[2])
keys = {
    "Verify reusable workflow identity": "identity",
    "Checkout shared-workflows scripts": "co_scripts",
    "Fetch upstream tags with SHAs": "up",
    "Fetch fork tags with SHAs": "fork",
    "Find new tags": "new",
    "Detect tag mutations": "mut",
    "Detect tag deletions": "del",
    "Create alerts for tag mutations": "mutalerts",
    "Create alerts for tag deletions": "delalerts",
    "Checkout fork for manifest": "co_manifest",
    "Copy manifest to workspace root": "copy",
    "Verify pinned tags against manifest": "pin",
    "Create alerts for manifest drift": "driftalerts",
    "Create issues for new tags": "newissues",
    "Summary": "summary",
}
steps = wf["jobs"]["check-tags"]["steps"]
order = []
for s in steps:
    key = keys.get(s.get("name"))
    if key is None:
        sys.exit("unknown step: %r" % s.get("name"))
    order.append(key)
    if "run" in s:
        (out / f"{key}.sh").write_text(s["run"])
    (out / f"{key}.if").write_text(str(s.get("if", "")) + "\n")
    (out / f"{key}.id").write_text(str(s.get("id", "")) + "\n")
    env = s.get("env") or {}
    (out / f"{key}.env").write_text(
        "".join(f"{k}={v}\n" for k, v in env.items() if "${{" not in str(v)))
missing = set(keys.values()) - set(order)
if missing:
    sys.exit("missing steps: " + ", ".join(sorted(missing)))
(out / "order").write_text(" ".join(order) + "\n")
PY
then
  record "extract sync-tags.yml steps" 0 ""
else
  record "extract sync-tags.yml steps" 1 "python3/yaml extraction failed"
fi
read -r -a STEP_KEYS < "${STEP_DIR}/order" 2>/dev/null || STEP_KEYS=()

# wf_sim.py: evaluates a step's `if:` the way the runner does and resolves its
# env from the YAML, against a job state directory (<id>.outcome, <id>.out =
# that step's GITHUB_OUTPUT, plus `failed` / `cancelled` marker files).
#   eval <workflow> <step-index> <jobdir>  -> prints true|false
#   env  <workflow> <step-index> <jobdir>  -> NUL-separated KEY=VALUE
#   expr <expression> <jobdir>             -> prints true|false (self-tests)
# Supported: ${{ }}, !, &&, ||, ==, !=, parentheses, '...' literals,
# success() failure() always() cancelled(), steps.<id>.outcome,
# steps.<id>.outputs.<name>, inputs.*, secrets.*, github.repository,
# job.workflow_*. No status function -> implicit success() &&. Comparison
# follows Actions: strings compare case-insensitively; differing types are
# coerced to numbers (null -> 0, '' -> 0), so a missing output != '0' is false.
SIM="${TMP_ROOT}/wf_sim.py"
cat > "${SIM}" <<'PY'
import sys, re, json, math, pathlib, yaml

CONTEXT = {"inputs.upstream_owner": "up", "inputs.upstream_repo": "widget",
           "secrets.GITHUB_TOKEN": "x", "github.repository": "acme/fork",
           "job.workflow_repository": "acme/shared", "job.workflow_sha": "0" * 40}

def outputs(path):
    res = {}
    if not path.exists():
        return res
    lines = path.read_text().split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]; i += 1
        if not line:
            continue
        lt, eq = line.find("<<"), line.find("=")
        if lt >= 0 and (eq < 0 or lt < eq):
            key, delim, buf = line[:lt], line[lt + 2:], []
            while i < len(lines) and lines[i] != delim:
                buf.append(lines[i]); i += 1
            i += 1
            res[key] = "\n".join(buf)
        elif eq >= 0:
            res[line[:eq]] = line[eq + 1:]
    return res

def state(jobdir):
    jobdir = pathlib.Path(jobdir)
    st = {"cancelled": (jobdir / "cancelled").exists(), "failed": (jobdir / "failed").exists(), "steps": {}}
    for f in jobdir.glob("*.outcome"):
        sid = f.name[: -len(".outcome")]
        st["steps"][sid] = {"outcome": f.read_text().strip(), "outputs": outputs(jobdir / f"{sid}.out")}
    return st

TOKEN = re.compile(r"\s*(\(|\)|&&|\|\||==|!=|!|'(?:[^']|'')*'|[A-Za-z_][A-Za-z0-9_.-]*\(\)|[A-Za-z_][A-Za-z0-9_.-]*)")

def tokens(expr):
    pos, out = 0, []
    expr = expr.strip()
    while pos < len(expr):
        m = TOKEN.match(expr, pos)
        if not m:
            raise SyntaxError("cannot parse at %r" % expr[pos:])
        out.append(m.group(1)); pos = m.end()
        while pos < len(expr) and expr[pos].isspace():
            pos += 1
    return out

def num(v):
    if v is None: return 0.0
    if isinstance(v, bool): return 1.0 if v else 0.0
    try: return float(v) if v.strip() else 0.0
    except ValueError: return math.nan

def eq(a, b):
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()
    if type(a) is type(b):
        return a == b
    return num(a) == num(b)

def truthy(v):
    return v not in (None, False, "", 0)

class Parser:
    def __init__(self, toks, st):
        self.t, self.i, self.st = toks, 0, st
    def peek(self): return self.t[self.i] if self.i < len(self.t) else None
    def take(self): tok = self.peek(); self.i += 1; return tok
    def parse(self):
        v = self.orexpr()
        if self.peek() is not None: raise SyntaxError("trailing %r" % self.peek())
        return v
    def orexpr(self):
        v = self.andexpr()
        while self.peek() == "||":
            self.take(); r = self.andexpr(); v = v if truthy(v) else r
        return v
    def andexpr(self):
        v = self.cmp()
        while self.peek() == "&&":
            self.take(); r = self.cmp(); v = r if truthy(v) else v
        return v
    def cmp(self):
        v = self.unary()
        while self.peek() in ("==", "!="):
            op = self.take(); r = self.unary()
            v = eq(v, r) if op == "==" else not eq(v, r)
        return v
    def unary(self):
        if self.peek() == "!":
            self.take(); return not truthy(self.unary())
        return self.atom()
    def atom(self):
        tok = self.take()
        if tok == "(":
            v = self.orexpr()
            if self.take() != ")": raise SyntaxError("missing )")
            return v
        if tok.startswith("'"):
            return tok[1:-1].replace("''", "'")
        st = self.st
        if tok == "success()": return not st["cancelled"] and not st["failed"]
        if tok == "failure()": return st["failed"] and not st["cancelled"]
        if tok == "always()": return True
        if tok == "cancelled()": return st["cancelled"]
        if tok in CONTEXT: return CONTEXT[tok]
        m = re.fullmatch(r"steps\.([A-Za-z0-9_-]+)\.(outcome|conclusion)", tok)
        if m:
            s = st["steps"].get(m.group(1)); return s["outcome"] if s else None
        m = re.fullmatch(r"steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)", tok)
        if m:
            s = st["steps"].get(m.group(1)); return s["outputs"].get(m.group(2)) if s else None
        raise SyntaxError("unsupported token %r" % tok)

def evaluate(expr, st):
    expr = str(expr or "").strip()
    m = re.fullmatch(r"\$\{\{(.*)\}\}", expr, re.S)
    if m: expr = m.group(1).strip()
    if not re.search(r"\b(success|failure|always|cancelled)\(\)", expr):
        expr = "success()" + (" && (" + expr + ")" if expr else "")
    return truthy(Parser(tokens(expr), st).parse())

def interpolate(value, st):
    def rep(m):
        v = Parser(tokens(m.group(1)), st).parse()
        return "" if v is None else str(v)
    return re.sub(r"\$\{\{(.*?)\}\}", rep, str(value))

def step(wf, idx):
    return yaml.safe_load(open(wf))["jobs"]["check-tags"]["steps"][int(idx)]

cmd = sys.argv[1]
if cmd == "eval":
    print("true" if evaluate(step(sys.argv[2], sys.argv[3]).get("if"), state(sys.argv[4])) else "false")
elif cmd == "env":
    st = state(sys.argv[4])
    for k, v in (step(sys.argv[2], sys.argv[3]).get("env") or {}).items():
        sys.stdout.write(f"{k}={interpolate(v, st)}\0")
elif cmd == "expr":
    print("true" if evaluate(sys.argv[2], state(sys.argv[3])) else "false")
else:
    sys.exit("usage")
PY

# Evaluator self-tests (so the job-level tests below cannot pass vacuously).
SIM_JOB="${TMP_ROOT}/sim-self"
mkdir -p "${SIM_JOB}"
echo success > "${SIM_JOB}/a.outcome"
printf 'n=0\nm=3\nblock<<D\nx\nD\n' > "${SIM_JOB}/a.out"
sim_expect() {
  local got
  got="$(python3 -I "${SIM}" expr "$1" "${SIM_JOB}" 2>&1)"
  check "wf_sim self-test: [$1] -> $2" "got ${got}" [ "${got}" = "$2" ]
}
sim_expect "steps.a.outputs.n != '0'" false
sim_expect "steps.a.outputs.m != '0'" true
sim_expect "steps.missing.outputs.n != '0'" false
sim_expect "steps.a.outputs.nope != '0'" false
sim_expect "\${{ !cancelled() && steps.a.outcome == 'success' && steps.a.outputs.m != '0' }}" true
sim_expect "steps.a.outcome == 'failure'" false
touch "${SIM_JOB}/failed"
sim_expect "steps.a.outputs.m != '0'" false
sim_expect "\${{ !cancelled() && steps.a.outputs.m != '0' }}" true
touch "${SIM_JOB}/cancelled"
sim_expect "\${{ !cancelled() && steps.a.outputs.m != '0' }}" false
sim_expect "\${{ always() }}" true

# before <a> <b>: step key <a> comes before <b> in the workflow.
before() {
  local i=0 pa="" pb="" k
  for k in "${STEP_KEYS[@]}"; do
    [ "${k}" = "$1" ] && pa="${i}"
    [ "${k}" = "$2" ] && pb="${i}"
    i=$((i + 1))
  done
  [ -n "${pa}" ] && [ -n "${pb}" ] && [ "${pa}" -lt "${pb}" ]
}
detection_order_ok() {
  before up fork && before fork new && before new mut && before mut del && before del pin
}
alert_order_ok() {
  before mut mutalerts && before del delalerts && before mutalerts newissues && before delalerts newissues
}
ORDER_TXT="${STEP_KEYS[*]}"
check "detection steps run in order fetch upstream, fetch fork, new, mutations, deletions, pinned" \
  "order: ${ORDER_TXT}" detection_order_ok
# A failing new-tag issue step must never suppress a security alert.
check "mutation and deletion alerts run after detection and before new-tag issues" \
  "order: ${ORDER_TXT}" alert_order_ok

# if_is <key> <expected if:>
if_is() { [ "$(cat "${STEP_DIR}/$1.if" 2>/dev/null)" = "$2" ]; }
ifs_ok() {
  local src="\${{ !cancelled() && steps.workflow-identity.outcome == 'success' && steps.scripts.outcome == 'success' }}"
  local both="\${{ !cancelled() && steps.upstream-tags.outcome == 'success' && steps.fork-tags.outcome == 'success' }}"
  local manifest="\${{ !cancelled() && steps.fork-tags.outcome == 'success' && steps.manifest-checkout.outcome == 'success' }}"
  if_is up "${src}" && if_is fork "${src}" \
  && if_is new "${both}" && if_is mut "${both}" && if_is del "${both}" \
  && if_is mutalerts "\${{ !cancelled() && steps.mutations.outcome == 'success' && steps.mutations.outputs.mutation_count != '0' }}" \
  && if_is delalerts "\${{ !cancelled() && steps.deletions.outcome == 'success' && steps.deletions.outputs.deletion_count != '0' }}" \
  && if_is co_manifest "\${{ !cancelled() && steps.fork-tags.outcome == 'success' }}" \
  && if_is copy "${manifest}" \
  && if_is pin "${manifest}" \
  && if_is driftalerts "\${{ !cancelled() && steps.manifest-check.outcome == 'success' && steps.manifest-check.outputs.drift_count != '0' }}" \
  && if_is newissues "\${{ !cancelled() && steps.new-tags.outcome == 'success' && steps.new-tags.outputs.new_tag_count != '0' }}" \
  && if_is summary "\${{ !cancelled() }}"
}
check "steps from the fetches on use !cancelled() and gate on the outcome of the steps whose data they use" \
  "$(for k in up fork new mut del mutalerts delalerts co_manifest copy pin driftalerts newissues summary; do printf '%s: %s; ' "${k}" "$(cat "${STEP_DIR}/${k}.if" 2>/dev/null)"; done)" ifs_ok
ids_ok() {
  grep -qx mutation-alerts "${STEP_DIR}/mutalerts.id" && grep -qx deletion-alerts "${STEP_DIR}/delalerts.id" \
    && grep -qx drift-alerts "${STEP_DIR}/driftalerts.id" && grep -qx create-issues "${STEP_DIR}/newissues.id" \
    && grep -qx manifest-check "${STEP_DIR}/pin.id" && grep -qx workflow-identity "${STEP_DIR}/identity.id" \
    && grep -qx scripts "${STEP_DIR}/co_scripts.id" && grep -qx manifest-checkout "${STEP_DIR}/co_manifest.id"
}
check "gated-on steps have ids (workflow-identity, scripts, manifest-checkout, mutation-alerts, deletion-alerts, drift-alerts, create-issues)" \
  "$(for k in identity co_scripts co_manifest mutalerts delalerts driftalerts newissues pin; do printf '%s=%s ' "${k}" "$(cat "${STEP_DIR}/${k}.id" 2>/dev/null)"; done)" ids_ok
check "no step uses always() (a cancelled run must not proceed)" \
  "$(cat "${STEP_DIR}"/*.if 2>/dev/null | grep always | tr '\n' ' ')" \
  bash -c '! cat "$1"/*.if | grep -q "always()"' _ "${STEP_DIR}"
# Cancelled after the mutation alerts: no later step may run.
CANCEL_JOB="${TMP_ROOT}/cancel-job"
mkdir -p "${CANCEL_JOB}"
for sid in upstream-tags fork-tags new-tags mutations deletions; do echo success > "${CANCEL_JOB}/${sid}.outcome"; done
printf 'new_tag_count=2\n' > "${CANCEL_JOB}/new-tags.out"
printf 'mutation_count=1\n' > "${CANCEL_JOB}/mutations.out"
printf 'deletion_count=1\n' > "${CANCEL_JOB}/deletions.out"
echo failure > "${CANCEL_JOB}/mutation-alerts.outcome"
touch "${CANCEL_JOB}/failed" "${CANCEL_JOB}/cancelled"
CANCEL_RUNS=""
for idx in "${!STEP_KEYS[@]}"; do
  before mutalerts "${STEP_KEYS[idx]}" || continue
  [ "$(python3 -I "${SIM}" eval "${WORKFLOW}" "${idx}" "${CANCEL_JOB}" 2>&1)" = "false" ] || CANCEL_RUNS="${CANCEL_RUNS} ${STEP_KEYS[idx]}"
done
check "after cancellation no later step runs" "would run:${CANCEL_RUNS}" [ -z "${CANCEL_RUNS}" ]
check "fetch steps pass OUTPUT_PREFIX upstream / fork" \
  "up: $(cat "${STEP_DIR}/up.env" 2>/dev/null) fork: $(cat "${STEP_DIR}/fork.env" 2>/dev/null)" \
  bash -c 'grep -qx "OUTPUT_PREFIX=upstream" "$1" && grep -qx "OUTPUT_PREFIX=fork" "$2"' \
  _ "${STEP_DIR}/up.env" "${STEP_DIR}/fork.env"

# Collation guard: every `comm`, and every `sort` that is not a human-order
# `sort -V`/`sort -rV`, must run as `LC_ALL=C comm` / `LC_ALL=C sort` (the
# comm inputs must be sorted in the same collation comm uses). Checked per
# occurrence in command position (line start or after whitespace, |, ;, &, (),
# so `LC_ALL=C comm ... | sort -V` passes, a message like "comm: ..." is not
# a command, and dropping LC_ALL=C from either `sort -u` in tag_set_compare fails.
COMM_FILES=("${STEP_DIR}"/*.sh)
for f in "${SCRIPTS_DIR}"/*.sh; do COMM_FILES+=("${f}"); done
collation_offenders() {
  local f n line occ
  for f in "$@"; do
    n=0
    while IFS= read -r line || [ -n "${line}" ]; do
      n=$((n + 1))
      [[ "${line}" =~ ^[[:space:]]*# ]] && continue
      while IFS= read -r occ; do
        [ -z "${occ}" ] && continue
        case "${occ}" in
          "LC_ALL=C "*) ;;
          "sort -V"*|"sort -rV"*) ;;
          *) echo "${f}:${n}:${occ}" ;;
        esac
      done < <(printf '%s\n' "${line}" \
        | grep -oE '(^|[[:space:]|;&(])(LC_ALL=C +)?(sort|comm)( +-[[:alnum:]]+)*([[:space:]]|$)' \
        | sed -E 's/^[[:space:]|;&(]//; s/[[:space:]]+$//' || true)
    done < "${f}"
  done
}
GUARD_SAMPLE="${TMP_ROOT}/collation_sample.sh"
cat > "${GUARD_SAMPLE}" <<'EOF'
LC_ALL=C sort -u "${a}" > "${out}.lc_c.1"
sort -u "${b}" > "${out}.lc_c.2"
LC_ALL=C comm -12 --check-order "${x}" "${y}" | sort -V > "${out}"
comm -23 a b > c
sort -rV new_tags.txt > newest
# sort -u in a comment is ignored
echo "comm: file 1 is not in sorted order"
EOF
GUARD_HITS="$(collation_offenders "${GUARD_SAMPLE}" | cut -d: -f2 | tr '\n' ' ')"
check "collation guard self-test: flags exactly lines 2 and 4" "flagged lines: ${GUARD_HITS}" \
  [ "${GUARD_HITS}" = "2 4 " ]
COMM_OUT="$(collation_offenders "${COMM_FILES[@]}")"
check "every comm and non -V sort runs under LC_ALL=C (workflow run steps + scripts/sync-tags)" \
  "offending: ${COMM_OUT//$'\n'/ | }" [ -z "${COMM_OUT}" ]
check "tag_set_compare sorts both inputs with LC_ALL=C sort -u (fixture for the guard above)" \
  "LC_ALL=C sort -u lines in tag-sets.sh: $(grep -c 'LC_ALL=C sort -u' "${SCRIPTS_DIR}/tag-sets.sh" 2>&1)" \
  [ "$(grep -v '^[[:space:]]*#' "${SCRIPTS_DIR}/tag-sets.sh" 2>/dev/null | grep -c 'LC_ALL=C sort -u')" -eq 2 ]

# Tag files must go through SYNC_TAGS_TMPDIR (default /tmp) everywhere: a step
# that still hard-codes /tmp/ would read stale data while the others use the
# override, and these tests would no longer be isolated from the host.
TMP_OUT="$(grep -Hn '/tmp/' "${COMM_FILES[@]}" 2>/dev/null \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
check "no hard-coded /tmp/ paths (workflow run steps + scripts/sync-tags)" \
  "offending lines: ${TMP_OUT//$'\n'/ | }" [ -z "${TMP_OUT}" ]

# ================================ fixtures ================================
#
# Seed repo with four commits C1..C4 on main. Each case clones it bare into
# upstream.git and fork.git (no tags) and plants tags directly in the bare repos.

SEED="${TMP_ROOT}/seed"
git_local init -q "${SEED}"
for i in 1 2 3 4; do
  printf 'v%s\n' "${i}" > "${SEED}/README.md"
  git_local -C "${SEED}" add README.md
  git_local -C "${SEED}" commit -q -m "C${i}"
done
C1="$(git_local -C "${SEED}" rev-parse HEAD~3)"
C2="$(git_local -C "${SEED}" rev-parse HEAD~2)"
C3="$(git_local -C "${SEED}" rev-parse HEAD~1)"
C4="$(git_local -C "${SEED}" rev-parse HEAD)"

# new_case [empty-upstream]: fresh CASE_DIR, UP/FORK bare repos, workspace WS
# with .shared-workflows -> repo root (what the checkout step provides), and
# T = SYNC_TAGS_TMPDIR. empty-upstream: UP is a brand-new repo with no commits.
new_case() {
  CASE_DIR="$(mktemp -d "${TMP_ROOT}/case.XXXXXX")"
  mkdir -p "${CASE_DIR}/home" "${CASE_DIR}/tags" "${CASE_DIR}/ws" "${CASE_DIR}/bin"
  WS="${CASE_DIR}/ws"
  T="${CASE_DIR}/tags"
  ln -s "${REPO_ROOT}" "${WS}/.shared-workflows"
  UP="${CASE_DIR}/upstream.git"
  FORK="${CASE_DIR}/fork.git"
  if [ "${1:-}" = "empty-upstream" ]; then
    git_local init -q --bare "${UP}"
  else
    git_local clone -q --bare "${SEED}" "${UP}"
  fi
  git_local clone -q --bare "${SEED}" "${FORK}"
}

# lw <repo> <tag> <sha>: lightweight tag; an <repo> <tag> <sha>: annotated tag.
lw() { git_local -C "$1" tag "$2" "$3"; }
an() { git_local -C "$1" tag -a -m "release $2" "$2" "$3"; }

manifest() { printf '%s\n' "$1" > "${WS}/FORK_MANIFEST.json"; }

# run_step <key> [VAR=value]...: run the extracted step in WS with its own
# GITHUB_OUTPUT (out.<key>); stdout+stderr go to log.<key>. Locale as on
# ubuntu runners (LANG=C.UTF-8, no LC_ALL).
run_step() {
  local key="$1"
  shift
  : > "${CASE_DIR}/out.${key}"
  (cd "${WS}" && env -u LC_ALL -u LC_COLLATE LANG=C.UTF-8 HOME="${CASE_DIR}/home" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
    PATH="${CASE_DIR}/bin:${PATH}" SYNC_TAGS_TMPDIR="${T}" GITHUB_OUTPUT="${CASE_DIR}/out.${key}" \
    GITHUB_STEP_SUMMARY="${CASE_DIR}/step_summary.md" \
    "$@" bash -e "${STEP_DIR}/${key}.sh") > "${CASE_DIR}/log.${key}" 2>&1
}

# run_pipeline: fetch upstream, fetch fork, new, mutations, deletions, pinned.
# Stops at the first failing step (as Actions would); sets FAILED_STEP/FAILED_LOG.
run_pipeline() {
  FAILED_STEP=""
  FAILED_LOG=""
  local key rc
  for key in up fork new mut del pin; do
    case "${key}" in
      up) run_step up REMOTE_URL="${UP}" OUTPUT_PREFIX=upstream ;;
      fork) run_step fork REMOTE_URL="${FORK}" OUTPUT_PREFIX=fork ;;
      *) run_step "${key}" ;;
    esac
    rc=$?
    if [ "${rc}" -ne 0 ]; then
      FAILED_STEP="${key} (rc=${rc})"
      FAILED_LOG="$(tr '\n' '|' < "${CASE_DIR}/log.${key}")"
      return 1
    fi
  done
  return 0
}

# out_val <key> <name>: value of output <name> from out.<key> (key=value or
# key<<DELIM blocks); empty lines inside blocks are dropped.
out_val() {
  awk -v want="$2" '
    blk { if ($0 == delim) { blk = 0; next } if (cur == want && $0 != "") print; next }
    {
      lt = index($0, "<<"); eq = index($0, "=")
      if (lt > 0 && (eq == 0 || lt < eq)) { cur = substr($0, 1, lt - 1); delim = substr($0, lt + 2); blk = 1; next }
      if (eq > 0 && substr($0, 1, eq - 1) == want) print substr($0, eq + 1)
    }' "${CASE_DIR}/out.$1" 2>/dev/null
}

# lines <a> <b>...: the arguments as newline-terminated lines (nothing if none).
lines() { [ "$#" -eq 0 ] || printf '%s\n' "$@"; }

# expect_file <label> <file> [line...]: file content equals the given lines
# exactly, in that order (no lines = empty file).
expect_file() {
  local label="$1" file="$2"
  shift 2
  local want got
  want="$(lines "$@")"
  got="$(cat "${file}" 2>/dev/null || echo "<missing ${file##*/}>")"
  check "${label}" "want [${want//$'\n'/ }] got [${got//$'\n'/ }]" [ "${got}" = "${want}" ]
}

# expect_out <label> <key> <name> [line...]: output value equals the given lines.
expect_out() {
  local label="$1" key="$2" name="$3"
  shift 3
  local want got
  want="$(lines "$@")"
  got="$(out_val "${key}" "${name}")"
  check "${label}" "${name}: want [${want//$'\n'/ | }] got [${got//$'\n'/ | }]" [ "${got}" = "${want}" ]
}

expect_pipeline_ok() {
  run_pipeline
  check "$1: all steps exit 0" "failed step ${FAILED_STEP}: ${FAILED_LOG}" [ -z "${FAILED_STEP}" ]
}

# ===================== 2. pipeline cases =====================

# --- interleaved versions, fork holds a subset (all lightweight) ---
new_case
lw "${UP}" v1.0.0-rc1 "${C1}"; lw "${UP}" v1.0.0 "${C1}"; lw "${UP}" v1.9.0 "${C2}"
lw "${UP}" v1.10.0 "${C3}"; lw "${UP}" v2 "${C3}"; lw "${UP}" v10 "${C4}"
lw "${FORK}" v1.0.0 "${C1}"; lw "${FORK}" v1.10.0 "${C3}"; lw "${FORK}" v10 "${C4}"
expect_pipeline_ok "interleaved subset"
expect_file "interleaved subset: upstream tag list kept in sort -V order" "${T}/upstream_tags.txt" \
  v1.0.0 v1.0.0-rc1 v1.9.0 v1.10.0 v2 v10
expect_out "interleaved subset: new_tag_count=3" new new_tag_count 3
expect_file "interleaved subset: new tags v1.0.0-rc1 v1.9.0 v2 (sort -V order)" "${T}/new_tags.txt" \
  v1.0.0-rc1 v1.9.0 v2
expect_file "interleaved subset: common tags v1.0.0 v1.10.0 v10" "${T}/common_tags.txt" v1.0.0 v1.10.0 v10
expect_out "interleaved subset: mutation_count=0" mut mutation_count 0
expect_out "interleaved subset: deletion_count=0" del deletion_count 0
expect_file "interleaved subset: no deleted tags" "${T}/deleted_upstream_tags.txt"
expect_out "interleaved subset: no manifest -> drift_count=0" pin drift_count 0

# --- interleaved versions with a mutation on a common tag ---
new_case
lw "${UP}" v1.9.0 "${C1}"; lw "${UP}" v1.10.0 "${C2}"; lw "${UP}" v2 "${C2}"; lw "${UP}" v10 "${C3}"
lw "${FORK}" v1.10.0 "${C2}"; lw "${FORK}" v10 "${C4}"
expect_pipeline_ok "interleaved mutation"
expect_out "interleaved mutation: v10 mutation detected" mut mutated_tags "v10 upstream=${C3} fork=${C4}"
expect_out "interleaved mutation: mutation_count=1" mut mutation_count 1
expect_file "interleaved mutation: new tags v1.9.0 v2" "${T}/new_tags.txt" v1.9.0 v2
# The mutation step on its own (fetch -> mutations), so its comparison is
# checked even if an earlier step would have stopped the pipeline.
mkdir -p "${CASE_DIR}/tags-mut"
T="${CASE_DIR}/tags-mut"
run_step up REMOTE_URL="${UP}" OUTPUT_PREFIX=upstream \
  && run_step fork REMOTE_URL="${FORK}" OUTPUT_PREFIX=fork \
  && run_step mut
RC=$?
check "interleaved mutation, mutation step alone: rc 0, v10 detected, common v1.10.0 v10" \
  "rc=${RC}, mutated_tags=[$(out_val mut mutated_tags)], common=[$(tr '\n' ' ' < "${T}/common_tags.txt" 2>/dev/null)], log: $(tr '\n' '|' < "${CASE_DIR}/log.mut")" \
  bash -c '[ "$1" -eq 0 ] && [ "$2" = "v10 upstream=$3 fork=$4" ] && [ "$(tr "\n" " " < "$5")" = "v1.10.0 v10 " ]' \
  _ "${RC}" "$(out_val mut mutated_tags)" "${C3}" "${C4}" "${T}/common_tags.txt"

# --- interleaved versions, fork has tags upstream deleted ---
new_case
lw "${UP}" v1.10.0 "${C1}"; lw "${UP}" v10 "${C2}"
lw "${FORK}" v1.9.0 "${C1}"; lw "${FORK}" v1.10.0 "${C1}"; lw "${FORK}" v2 "${C2}"; lw "${FORK}" v10 "${C2}"
expect_pipeline_ok "interleaved deletions"
expect_out "interleaved deletions: deletion_count=2" del deletion_count 2
expect_file "interleaved deletions: deleted v1.9.0 v2 (sort -V order)" "${T}/deleted_upstream_tags.txt" v1.9.0 v2
expect_out "interleaved deletions: new_tag_count=0" new new_tag_count 0
expect_out "interleaved deletions: mutation_count=0" mut mutation_count 0

# --- genuine new tag and genuine deletion (plain names) ---
new_case
lw "${UP}" v1.0.0 "${C1}"; lw "${UP}" v1.1.0 "${C2}"
lw "${FORK}" v0.9.0 "${C1}"; lw "${FORK}" v1.0.0 "${C1}"
expect_pipeline_ok "new + deleted"
expect_out "new + deleted: new_tag_count=1" new new_tag_count 1
expect_file "new + deleted: new tag v1.1.0" "${T}/new_tags.txt" v1.1.0
expect_out "new + deleted: deletion_count=1" del deletion_count 1
expect_file "new + deleted: deleted tag v0.9.0" "${T}/deleted_upstream_tags.txt" v0.9.0
expect_out "new + deleted: mutation_count=0" mut mutation_count 0

# gh stub (python) for the issue-creating steps. State in GH_STATE:
#   issues.jsonl  {"number","state":"open"|"closed","labels":[...],"title","pr"}
#   api.calls     argv of each `gh api` call, tab-separated, one per line
#   api.pages     one line per page served
#   create.count  number of `gh issue create` calls so far
#   creates.log   "<title>|<body>" (newlines -> spaces) per successful create
# `gh api [--paginate] repos/<repo>/issues?state=&labels=&per_page= --jq <expr>`
# filters by state (default open) and labels (all must match), newest number
# first, serves per_page items per page (only the first page without
# --paginate) and runs the real jq on each page. Issues and PRs both come back,
# as from the REST endpoint. GH_API_FAIL=1 or GH_API_FAIL_LABEL=<label> makes
# the lookup fail; GH_CREATE_FAIL_AT=<n> makes only the n-th create fail.
# Anything else (e.g. `gh issue list`) is an error.
GH_STUB="${TMP_ROOT}/gh_stub.py"
cat > "${GH_STUB}" <<'PY'
import sys, os, json, subprocess, urllib.parse
st = os.environ["GH_STATE"]
def path(n): return os.path.join(st, n)
def load():
    with open(path("issues.jsonl")) as f:
        return [json.loads(l) for l in f if l.strip()]
def append(name, text):
    with open(path(name), "a") as f:
        f.write(text)
args = sys.argv[1:]
repo = os.environ.get("GITHUB_REPOSITORY", "")
if args[:1] == ["api"]:
    append("api.calls", "\t".join(args) + "\n")
    paginate, jq, endpoint, i = False, None, None, 1
    while i < len(args):
        a = args[i]
        if a == "--paginate": paginate = True
        elif a == "--jq": jq = args[i + 1]; i += 1
        elif a.startswith("-"): sys.exit("gh stub: unsupported api flag " + a)
        elif endpoint is None: endpoint = a
        else: sys.exit("gh stub: unexpected api argument " + a)
        i += 1
    ep, _, query = endpoint.partition("?")
    if ep != "repos/%s/issues" % repo:
        sys.exit("gh stub: unexpected endpoint " + endpoint)
    qs = dict(urllib.parse.parse_qsl(query))
    labels = [l for l in qs.get("labels", "").split(",") if l]
    fail_label = os.environ.get("GH_API_FAIL_LABEL")
    if os.environ.get("GH_API_FAIL") or (fail_label and fail_label in labels):
        sys.stderr.write("gh: API rate limit exceeded for installation ID 1 (HTTP 403)\n")
        sys.exit(1)
    state, per = qs.get("state", "open"), int(qs.get("per_page", "30"))
    items = [x for x in load() if (state == "all" or x["state"] == state)
             and all(l in x["labels"] for l in labels)]
    items.sort(key=lambda x: -x["number"])
    pages = [items[k:k + per] for k in range(0, len(items), per)] or [[]]
    if not paginate:
        pages = pages[:1]
    for page in pages:
        append("api.pages", "page\n")
        objs = []
        for x in page:
            o = {"number": x["number"], "title": x["title"], "state": x["state"],
                 "labels": [{"name": l} for l in x["labels"]]}
            if x.get("pr"):
                o["pull_request"] = {"url": "https://api.github.com/pulls/%d" % x["number"]}
            objs.append(o)
        data = json.dumps(objs)
        if jq is None:
            sys.stdout.write(data + "\n")
            continue
        r = subprocess.run(["jq", "-r", jq], input=data, text=True, capture_output=True)
        if r.returncode:
            sys.stderr.write(r.stderr); sys.exit(1)
        sys.stdout.write(r.stdout)
    sys.exit(0)
if args[:2] == ["issue", "create"]:
    n = int(open(path("create.count")).read()) + 1
    open(path("create.count"), "w").write(str(n))
    if os.environ.get("GH_CREATE_FAIL_AT") == str(n):
        sys.stderr.write("HTTP 403: You have exceeded a secondary rate limit\n")
        sys.exit(1)
    opts, i = {}, 2
    while i < len(args):
        opts[args[i]] = args[i + 1]; i += 2
    num = max([x["number"] for x in load()], default=0) + 1
    append("issues.jsonl", json.dumps({"number": num, "state": "open",
        "labels": opts["--label"].split(","), "title": opts["--title"]}) + "\n")
    append("creates.log", opts["--title"] + "|" + opts["--body"].replace("\n", " ") + "\n")
    print("https://github.com/%s/issues/%d" % (repo, num))
    sys.exit(0)
sys.stderr.write("gh stub: unexpected args: " + " ".join(args) + "\n")
sys.exit(1)
PY

install_gh_stub() {
  GH_STATE="${CASE_DIR}/gh-state"
  mkdir -p "${GH_STATE}"
  : > "${GH_STATE}/issues.jsonl"
  : > "${GH_STATE}/creates.log"
  : > "${GH_STATE}/api.calls"
  : > "${GH_STATE}/api.pages"
  echo 0 > "${GH_STATE}/create.count"
  printf '#!/bin/sh\nexec python3 -I "%s" "$@"\n' "${GH_STUB}" > "${CASE_DIR}/bin/gh"
  chmod +x "${CASE_DIR}/bin/gh"
}

# seed_issues <count> <state> <labels> <title> [pr]: add issues; a title
# containing %d gets 1..count substituted.
seed_issues() {
  python3 -I - "${GH_STATE}/issues.jsonl" "$@" <<'PY'
import sys, json
f, count, state, labels, title = sys.argv[1:6]
pr = len(sys.argv) > 6 and sys.argv[6] == "pr"
with open(f) as fh:
    nums = [json.loads(l)["number"] for l in fh if l.strip()]
n = max(nums, default=0)
with open(f, "a") as fh:
    for k in range(1, int(count) + 1):
        n += 1
        rec = {"number": n, "state": state, "labels": labels.split(","),
               "title": title.replace("%d", str(k)) if "%d" in title else title}
        if pr:
            rec["pr"] = True
        fh.write(json.dumps(rec) + "\n")
PY
}

# gh_step <key> [VAR=value]...: run an issue-creating step against the stub;
# sets RC. creates.log, api.calls and api.pages hold this run only.
gh_step() {
  local key="$1"
  shift
  : > "${GH_STATE}/creates.log"
  : > "${GH_STATE}/api.calls"
  : > "${GH_STATE}/api.pages"
  run_step "${key}" GH_TOKEN=x GITHUB_REPOSITORY=acme/fork UPSTREAM_OWNER=up UPSTREAM_REPO=widget \
    GH_STATE="${GH_STATE}" "$@"
  RC=$?
}

# created_titles: tags of this run's creates ("<prefix>: <tag>[ -> <sha>]").
created_titles() { cut -d'|' -f1 "${GH_STATE}/creates.log" | sed 's/^.*: //; s/ -> .*$//' | tr '\n' ' '; }
step_log() { tr '\n' '|' < "${CASE_DIR}/log.$1"; }

# expect_lookup <label> <key> <issue-label> <title-prefix>: the run made
# exactly one lookup, the paginated REST issue list, state=all, filtered by
# <issue-label> and <title-prefix>.
expect_lookup() {
  local want got
  want="$(printf 'api\t--paginate\trepos/acme/fork/issues?state=all&labels=%s&per_page=100\t--jq\t.[] | select(.pull_request == null) | .title | select(startswith("%s"))' "$3" "$4")"
  got="$(cat "${GH_STATE}/api.calls")"
  check "$1" "want [${want//$'\t'/ <TAB> }] got [${got//$'\t'/ <TAB> }]" [ "${got}" = "${want}" ]
}

install_gh_stub
gh_step newissues
check "create-new-tag-issues: one issue for v1.1.0 with its SHA, issues_created=1" \
  "rc=${RC}, gh: $(cat "${GH_STATE}/creates.log"), log: $(step_log newissues)" \
  bash -c '[ "$1" -eq 0 ] && [ "$(wc -l < "$2")" -eq 1 ] \
    && grep -q "^\[Security Review\] New upstream release: v1.1.0|.*Commit SHA:\*\* \`$3\`" "$2" \
    && [ "$4" = "1" ]' _ "${RC}" "${GH_STATE}/creates.log" "${C2}" "$(out_val newissues issues_created)"
expect_lookup "create-new-tag-issues lookup: REST list, state=all, label upstream-release, title prefix" newissues \
  upstream-release "[Security Review] New upstream release: "
gh_step newissues
check "create-new-tag-issues: rerun skips the existing issue (issues_created=0, deferred=0)" \
  "rc=${RC}, created: $(created_titles), issues_created=$(out_val newissues issues_created), deferred=$(out_val newissues new_tags_deferred)" \
  bash -c '[ "$1" -eq 0 ] && [ ! -s "$2" ] && [ "$3" = "0" ] && [ "$4" = "0" ]' \
  _ "${RC}" "${GH_STATE}/creates.log" "$(out_val newissues issues_created)" "$(out_val newissues new_tags_deferred)"
gh_step delalerts
check "create-deletion-alerts: one notice for v0.9.0" \
  "rc=${RC}, gh: $(cat "${GH_STATE}/creates.log"), log: $(step_log delalerts)" \
  bash -c '[ "$1" -eq 0 ] && [ "$(wc -l < "$2")" -eq 1 ] \
    && grep -q "^\[Security Notice\] Upstream tag removed: v0.9.0|" "$2"' _ "${RC}" "${GH_STATE}/creates.log"
expect_lookup "create-deletion-alerts lookup: REST list, state=all, label upstream-sync, title prefix" delalerts \
  upstream-sync "[Security Notice] Upstream tag removed: "

# --- upstream with no tags (brand-new upstream repo, no commits) ---
new_case empty-upstream
lw "${FORK}" v1.0.0 "${C1}"; lw "${FORK}" v1.10.0 "${C2}"; lw "${FORK}" v1.9.0 "${C2}"
expect_pipeline_ok "upstream without tags"
expect_file "upstream without tags: empty upstream tag list" "${T}/upstream_tags.txt"
expect_out "upstream without tags: new_tag_count=0" new new_tag_count 0
expect_out "upstream without tags: mutation_count=0" mut mutation_count 0
# Existing semantics: every fork tag upstream lacks is reported as deleted.
expect_out "upstream without tags: deletion_count=3 (every fork tag)" del deletion_count 3
expect_file "upstream without tags: deleted v1.0.0 v1.9.0 v1.10.0" "${T}/deleted_upstream_tags.txt" \
  v1.0.0 v1.9.0 v1.10.0

# --- fork with no tags ---
new_case
lw "${UP}" v1.0.0 "${C1}"; an "${UP}" v1.10.0 "${C3}"; lw "${UP}" v1.9.0 "${C2}"
expect_pipeline_ok "fork without tags"
expect_file "fork without tags: empty fork tag commit map" "${T}/fork_tag_commits.txt"
expect_out "fork without tags: new_tag_count=3" new new_tag_count 3
expect_file "fork without tags: new tags v1.0.0 v1.9.0 v1.10.0" "${T}/new_tags.txt" v1.0.0 v1.9.0 v1.10.0
expect_out "fork without tags: mutation_count=0" mut mutation_count 0
expect_out "fork without tags: deletion_count=0" del deletion_count 0
expect_out "fork without tags: no manifest -> drift_count=0" pin drift_count 0
manifest '{"pinned_tags": []}'
run_step pin
RC=$?
check "fork without tags: manifest with no pinned tags -> rc 0, drift_count=0" \
  "rc=${RC}, drift_count=$(out_val pin drift_count), log: $(tr '\n' '|' < "${CASE_DIR}/log.pin")" \
  bash -c '[ "$1" -eq 0 ] && [ "$2" = "0" ]' _ "${RC}" "$(out_val pin drift_count)"
manifest "{\"pinned_tags\": [{\"tag\": \"v1.0.0\", \"fork_sha\": \"${C1}\"}]}"
run_step pin
RC=$?
check "fork without tags: pinned v1.0.0 -> rc 0, drift_count=1" \
  "rc=${RC}, drift_count=$(out_val pin drift_count), log: $(tr '\n' '|' < "${CASE_DIR}/log.pin")" \
  bash -c '[ "$1" -eq 0 ] && [ "$2" = "1" ]' _ "${RC}" "$(out_val pin drift_count)"
expect_out "fork without tags: drift details live=MISSING" pin drift_details "v1.0.0 manifest=${C1} live=MISSING"

# --- both without tags ---
new_case empty-upstream
expect_pipeline_ok "both without tags"
expect_out "both without tags: new_tag_count=0" new new_tag_count 0
expect_out "both without tags: mutation_count=0" mut mutation_count 0
expect_out "both without tags: deletion_count=0" del deletion_count 0
expect_out "both without tags: drift_count=0" pin drift_count 0
fsize() { if [ -f "$1" ]; then wc -c < "$1"; else echo missing; fi; }
check "both without tags: no new/common/deleted tags" \
  "new=$(fsize "${T}/new_tags.txt") common=$(fsize "${T}/common_tags.txt") deleted=$(fsize "${T}/deleted_upstream_tags.txt")" \
  bash -c '[ -f "$1" ] && [ ! -s "$1" ] && [ -f "$2" ] && [ ! -s "$2" ] && [ -f "$3" ] && [ ! -s "$3" ]' \
  _ "${T}/new_tags.txt" "${T}/common_tags.txt" "${T}/deleted_upstream_tags.txt"

# --- annotated vs lightweight tags on the same commits: not a mutation ---
new_case
an "${UP}" v1.0.0 "${C1}"; lw "${UP}" v1.1.0 "${C2}"; an "${UP}" v1.10.0 "${C3}"
lw "${FORK}" v1.0.0 "${C1}"; an "${FORK}" v1.1.0 "${C2}"; an "${FORK}" v1.10.0 "${C3}"
UP_V100_OBJ="$(git_local -C "${UP}" rev-parse refs/tags/v1.0.0)"
check "fixture: upstream v1.0.0 is an annotated tag object, not the commit" \
  "tag object ${UP_V100_OBJ}, commit ${C1}" [ "${UP_V100_OBJ}" != "${C1}" ]
expect_pipeline_ok "annotated vs lightweight"
expect_file "annotated vs lightweight: upstream tag->commit map peels annotated tags" \
  "${T}/upstream_tag_commits.txt" "${C1} v1.0.0" "${C2} v1.1.0" "${C3} v1.10.0"
expect_file "annotated vs lightweight: fork tag->commit map peels annotated tags" \
  "${T}/fork_tag_commits.txt" "${C1} v1.0.0" "${C2} v1.1.0" "${C3} v1.10.0"
expect_out "annotated vs lightweight: mutation_count=0" mut mutation_count 0
expect_out "annotated vs lightweight: new_tag_count=0" new new_tag_count 0
expect_out "annotated vs lightweight: deletion_count=0" del deletion_count 0

# --- genuine mutation (annotated upstream re-pointed, lightweight fork) ---
new_case
an "${UP}" v1.0.0 "${C2}"; lw "${UP}" v1.1.0 "${C3}"
lw "${FORK}" v1.0.0 "${C1}"; lw "${FORK}" v1.1.0 "${C3}"
expect_pipeline_ok "mutation"
expect_out "mutation: mutation_count=1" mut mutation_count 1
expect_out "mutation: v1.0.0 upstream=C2 fork=C1" mut mutated_tags "v1.0.0 upstream=${C2} fork=${C1}"

# --- pinned-tag drift ---
new_case
lw "${UP}" v1.9.0 "${C1}"; an "${UP}" v1.10.0 "${C2}"
lw "${FORK}" v1.9.0 "${C1}"; an "${FORK}" v1.10.0 "${C2}"
manifest "{\"pinned_tags\": [{\"tag\": \"v1.9.0\", \"fork_sha\": \"${C1}\"}, {\"tag\": \"v1.10.0\", \"fork_sha\": \"${C1}\"}]}"
expect_pipeline_ok "pinned drift"
expect_out "pinned drift: drift_count=1" pin drift_count 1
expect_out "pinned drift: v1.10.0 manifest=C1 live=C2" pin drift_details "v1.10.0 manifest=${C1} live=${C2}"
check "pinned drift: v1.9.0 verified" "log: $(tr '\n' '|' < "${CASE_DIR}/log.pin")" \
  grep -q "Pinned tag v1.9.0 verified" "${CASE_DIR}/log.pin"
expect_out "pinned drift: mutation_count=0" mut mutation_count 0

# ============ 4. issue creation: caps, lookup and create failures ============

# expect_gh <label> <key> <rc> <created-tags> <out-name>=<value>... [log~<text>...] [nolog~<text>...]
#   created-tags: space-separated tag names in creation order ("" = none).
expect_gh() {
  local label="$1" key="$2" want_rc="$3" want_created="$4" a name val got ok=0 why=""
  shift 4
  [ "${RC}" -eq "${want_rc}" ] || { ok=1; why="${why} rc=${RC} (want ${want_rc});"; }
  got="$(created_titles)"
  [ "${got}" = "${want_created}" ] || { ok=1; why="${why} created [${got}] want [${want_created}];"; }
  for a in "$@"; do
    case "${a}" in
      log~*) grep -qF -- "${a#log~}" "${CASE_DIR}/log.${key}" || { ok=1; why="${why} log lacks '${a#log~}';"; } ;;
      nolog~*) ! grep -qF -- "${a#nolog~}" "${CASE_DIR}/log.${key}" || { ok=1; why="${why} log has '${a#nolog~}';"; } ;;
      *=*)
        name="${a%%=*}"; val="${a#*=}"
        [ "$(out_val "${key}" "${name}")" = "${val}" ] \
          || { ok=1; why="${why} ${name}=$(out_val "${key}" "${name}") (want ${val});"; }
        ;;
    esac
  done
  record "${label}" "${ok}" "${why} log: $(step_log "${key}")"
}

MUT_LABELS="upstream-sync,needs-security-review,security-alert"
DRIFT_LABELS="security-alert,needs-security-review"

# --- annotated upstream tag: the issue must give the peeled commit ---
new_case
an "${UP}" v2.0.0 "${C3}"; lw "${UP}" v1.0.0 "${C1}"
lw "${FORK}" v1.0.0 "${C1}"
UP_V200_OBJ="$(git_local -C "${UP}" rev-parse refs/tags/v2.0.0)"
expect_pipeline_ok "annotated new tag"
install_gh_stub
gh_step newissues
check "annotated new tag: issue gives the commit SHA (not the tag object) and tags the commit" \
  "rc=${RC}, commit ${C3}, tag object ${UP_V200_OBJ}, gh: $(cat "${GH_STATE}/creates.log")" \
  bash -c '[ "$1" -eq 0 ] && grep -qF "**Commit SHA:** \`$3\`" "$2" && grep -qF "git tag -a v2.0.0 $3 -m" "$2" \
    && ! grep -qF "$4" "$2"' _ "${RC}" "${GH_STATE}/creates.log" "${C3}" "${UP_V200_OBJ}"

# --- 15 new tags, default cap 10 ---
new_case
for i in $(seq 1 15); do lw "${UP}" "v1.${i}.0" "${C1}"; done
expect_pipeline_ok "15 new tags"
expect_out "15 new tags: new_tag_count=15" new new_tag_count 15
install_gh_stub
gh_step newissues
expect_gh "cap run 1: 10 issues newest first, 5 deferred, warning, exit 0" newissues 0 \
  "v1.15.0 v1.14.0 v1.13.0 v1.12.0 v1.11.0 v1.10.0 v1.9.0 v1.8.0 v1.7.0 v1.6.0 " \
  issues_created=10 new_tags_deferred=5 "new_tags_deferred_reason=cap MAX_NEW_TAG_ISSUES=10 reached" \
  "log~::warning::5 new upstream tag(s) left for later runs"
gh_step newissues
expect_gh "cap run 2: remaining 5 created, none deferred, no warning" newissues 0 \
  "v1.5.0 v1.4.0 v1.3.0 v1.2.0 v1.1.0 " issues_created=5 new_tags_deferred=0 new_tags_deferred_reason= "nolog~::warning::"
gh_step newissues
expect_gh "cap run 3: everything filed, nothing created" newissues 0 "" issues_created=0 new_tags_deferred=0

install_gh_stub
gh_step newissues MAX_NEW_TAG_ISSUES=3
expect_gh "MAX_NEW_TAG_ISSUES=3: 3 created, 12 deferred" newissues 0 "v1.15.0 v1.14.0 v1.13.0 " \
  issues_created=3 new_tags_deferred=12
install_gh_stub
gh_step newissues MAX_NEW_TAG_ISSUES=lots
expect_gh "MAX_NEW_TAG_ISSUES=lots: warning, default cap 10" newissues 0 \
  "v1.15.0 v1.14.0 v1.13.0 v1.12.0 v1.11.0 v1.10.0 v1.9.0 v1.8.0 v1.7.0 v1.6.0 " \
  issues_created=10 new_tags_deferred=5 "log~::warning::MAX_NEW_TAG_ISSUES='lots'"

# --- new-tag lookup fails: create nothing, still exit 0, outputs written ---
install_gh_stub
gh_step newissues GH_API_FAIL=1
expect_gh "new-tag lookup failure: no issues, warning with the gh error, exit 0" newissues 0 "" \
  issues_created=0 new_tags_deferred=15 "new_tags_deferred_reason=issue lookup failed" \
  "log~API rate limit exceeded" "log~::warning::Could not look up existing new-release issues"
check "new-tag lookup failure: gh issue create never called" \
  "create calls: $(cat "${GH_STATE}/create.count")" [ "$(cat "${GH_STATE}/create.count")" -eq 0 ]

# --- new-tag create fails on the 3rd issue: stop, exit 0; next run continues ---
install_gh_stub
gh_step newissues GH_CREATE_FAIL_AT=3
expect_gh "new-tag create failure partway: stops after 2, warning with error, exit 0" newissues 0 \
  "v1.15.0 v1.14.0 " issues_created=2 new_tags_deferred=13 "new_tags_deferred_reason=issue create failed" \
  "log~::warning::Failed to create the issue for tag v1.13.0" "log~secondary rate limit"
check "new-tag create failure partway: no create attempted after the failure" \
  "create calls: $(cat "${GH_STATE}/create.count")" [ "$(cat "${GH_STATE}/create.count")" -eq 3 ]
gh_step newissues
expect_gh "new-tag create failure: next run picks up from v1.13.0" newissues 0 \
  "v1.13.0 v1.12.0 v1.11.0 v1.10.0 v1.9.0 v1.8.0 v1.7.0 v1.6.0 v1.5.0 v1.4.0 " \
  issues_created=10 new_tags_deferred=3

# --- more than 1000 existing issues across pages are all seen ---
install_gh_stub
for i in $(seq 6 15); do seed_issues 1 closed upstream-release "[Security Review] New upstream release: v1.${i}.0"; done
seed_issues 1 open upstream-release "[Security Review] New upstream release: v1.5.0" pr
seed_issues 1100 open upstream-release "[Security Review] New upstream release: filler-%d"
gh_step newissues
expect_gh "1111 labelled items: the 10 oldest (closed, on the last pages) are seen; the PR is ignored" newissues 0 \
  "v1.5.0 v1.4.0 v1.3.0 v1.2.0 v1.1.0 " issues_created=5 new_tags_deferred=0
check "1111 labelled items: all 12 pages of 100 were fetched in one paginated lookup" \
  "pages: $(wc -l < "${GH_STATE}/api.pages"), api calls: $(wc -l < "${GH_STATE}/api.calls")" \
  bash -c '[ "$(wc -l < "$1")" -eq 12 ] && [ "$(wc -l < "$2")" -eq 1 ]' _ "${GH_STATE}/api.pages" "${GH_STATE}/api.calls"

# --- 12 mutated tags: mutation alerts capped at 10, newest first ---
new_case
for i in $(seq 1 12); do lw "${UP}" "v1.${i}.0" "${C2}"; lw "${FORK}" "v1.${i}.0" "${C1}"; done
expect_pipeline_ok "12 mutations"
expect_out "12 mutations: mutation_count=12" mut mutation_count 12
MUT_DATA="$(out_val mut mutated_tags)"
install_gh_stub
gh_step mutalerts MUTATED_DATA="${MUT_DATA}"
expect_gh "mutation alerts: cap reached exits 0; 10 created newest first, 2 deferred and warned" mutalerts 0 \
  "v1.12.0 v1.11.0 v1.10.0 v1.9.0 v1.8.0 v1.7.0 v1.6.0 v1.5.0 v1.4.0 v1.3.0 " \
  alerts_created=10 alerts_deferred=2 "alerts_deferred_reason=cap MAX_MUTATION_ALERTS=10 reached" \
  "log~::warning::Upstream tag mutated: v1.2.0 upstream=${C2} fork=${C1} (alert deferred)" \
  "log~::warning::Upstream tag mutated: v1.1.0 upstream=${C2} fork=${C1} (alert deferred)" "nolog~::error::"
expect_lookup "mutation alerts lookup: REST list, state=all, label security-alert, title prefix" mutalerts \
  security-alert "[SECURITY ALERT] Upstream tag mutated: "
check "mutation alert title carries the full upstream SHA" "titles: $(cut -d'|' -f1 "${GH_STATE}/creates.log" | head -1)" \
  grep -qxF "[SECURITY ALERT] Upstream tag mutated: v1.12.0 -> ${C2}" <(cut -d'|' -f1 "${GH_STATE}/creates.log")
check "deferred mutations are listed in the job summary" "summary: $(tr '\n' '|' < "${CASE_DIR}/step_summary.md" 2>/dev/null)" \
  bash -c 'grep -qF "Upstream tag mutations without an alert yet (cap MAX_MUTATION_ALERTS=10 reached)" "$1" && grep -qF "\`v1.1.0\`: upstream \`$2\`" "$1"' \
  _ "${CASE_DIR}/step_summary.md" "${C2}"
gh_step mutalerts MUTATED_DATA="${MUT_DATA}"
expect_gh "mutation alerts run 2: remaining 2 created" mutalerts 0 "v1.2.0 v1.1.0 " alerts_created=2 alerts_deferred=0
install_gh_stub
gh_step mutalerts MUTATED_DATA="${MUT_DATA}" GH_API_FAIL=1
expect_gh "mutation alert lookup failure: none created, every mutation warned, exit 1" mutalerts 1 "" \
  alerts_created=0 alerts_deferred=12 "alerts_deferred_reason=issue lookup failed" "log~API rate limit exceeded" \
  "log~::warning::Upstream tag mutated: v1.12.0" "log~::warning::Upstream tag mutated: v1.1.0" \
  "log~::error::12 tag mutation alert(s) could not be created (issue lookup failed)"
install_gh_stub
gh_step mutalerts MUTATED_DATA="${MUT_DATA}" GH_CREATE_FAIL_AT=1
expect_gh "mutation alert create failure: stops, warning with error, exit 1" mutalerts 1 "" \
  alerts_created=0 alerts_deferred=12 "alerts_deferred_reason=issue create failed" \
  "log~Failed to create the mutation alert for tag v1.12.0" "log~secondary rate limit" "log~::error::"

# --- a closed (benign) mutation alert stays closed; a re-point raises a new one ---
new_case
lw "${UP}" v1.0.0 "${C2}"; lw "${FORK}" v1.0.0 "${C1}"
expect_pipeline_ok "benign mutation"
install_gh_stub
seed_issues 1 closed "${MUT_LABELS}" "[SECURITY ALERT] Upstream tag mutated: v1.0.0 -> ${C2}"
seed_issues 1 open security-alert "[SECURITY ALERT] Upstream tag mutated: v1.0.0 -> ${C3}" pr
gh_step mutalerts MUTATED_DATA="$(out_val mut mutated_tags)"
expect_gh "closed benign mutation alert (same upstream SHA) is not recreated" mutalerts 0 "" \
  alerts_created=0 alerts_deferred=0 "log~Alert already exists for mutated tag v1.0.0 -> ${C2}"
git_local -C "${UP}" tag -f v1.0.0 "${C3}" > /dev/null
expect_pipeline_ok "benign mutation, then re-pointed"
gh_step mutalerts MUTATED_DATA="$(out_val mut mutated_tags)"
expect_gh "re-point to a new upstream SHA raises a new alert (a PR with that title does not count)" mutalerts 0 "v1.0.0 " \
  alerts_created=1 alerts_deferred=0
check "re-point alert title names the new SHA" "creates: $(cut -d'|' -f1 "${GH_STATE}/creates.log")" \
  grep -qxF "[SECURITY ALERT] Upstream tag mutated: v1.0.0 -> ${C3}" <(cut -d'|' -f1 "${GH_STATE}/creates.log")

# --- upstream drops all 12 tags: deletion notices capped at 10 ---
new_case empty-upstream
for i in $(seq 1 12); do lw "${FORK}" "v1.${i}.0" "${C1}"; done
expect_pipeline_ok "12 deletions"
expect_out "12 deletions: deletion_count=12" del deletion_count 12
install_gh_stub
seed_issues 1 closed upstream-sync,needs-security-review "[Security Notice] Upstream tag removed: v1.12.0"
gh_step delalerts
expect_gh "deletion notices: closed notice kept closed, cap exits 0, 10 created newest first, 1 deferred" delalerts 0 \
  "v1.11.0 v1.10.0 v1.9.0 v1.8.0 v1.7.0 v1.6.0 v1.5.0 v1.4.0 v1.3.0 v1.2.0 " \
  alerts_created=10 alerts_deferred=1 "log~::warning::1 upstream tag deletion notice(s) left for later runs" "nolog~::error::"
install_gh_stub
gh_step delalerts GH_API_FAIL=1
expect_gh "deletion lookup failure: none created, exit 1" delalerts 1 "" alerts_created=0 alerts_deferred=12 \
  "alerts_deferred_reason=issue lookup failed" "log~::warning::Could not look up existing deletion notices" "log~::error::"
install_gh_stub
gh_step delalerts GH_CREATE_FAIL_AT=2
expect_gh "deletion create failure partway: stops after 1, exit 1" delalerts 1 "v1.12.0 " \
  alerts_created=1 alerts_deferred=11 "log~Failed to create the deletion notice for tag v1.11.0" "log~::error::"

# --- drift alerts: closed alert for the same live SHA kept closed, failures, re-point ---
new_case
an "${UP}" v1.0.0 "${C2}"; an "${FORK}" v1.0.0 "${C2}"; lw "${FORK}" v1.2.0 "${C3}"
manifest "{\"pinned_tags\": [{\"tag\": \"v1.1.0\", \"fork_sha\": \"${C1}\"}, {\"tag\": \"v1.0.0\", \"fork_sha\": \"${C1}\"}, {\"tag\": \"v1.2.0\", \"fork_sha\": \"${C1}\"}]}"
expect_pipeline_ok "drift alerts"
expect_out "drift alerts: drift_count=3" pin drift_count 3
DRIFT="$(out_val pin drift_details)"
install_gh_stub
seed_issues 1 closed "${DRIFT_LABELS}" "[SECURITY ALERT] Fork tag drift detected: v1.0.0 -> ${C2}"
gh_step driftalerts DRIFT_DATA="${DRIFT}" GH_CREATE_FAIL_AT=1
expect_gh "drift create failure: exit 1; the tag with an alert is skipped, not counted or warned as deferred" driftalerts 1 "" \
  alerts_created=0 alerts_deferred=2 "alerts_deferred_reason=issue create failed" \
  "log~Failed to create the drift alert for tag v1.1.0" \
  "log~::warning::Fork tag drift: v1.2.0 manifest=${C1} live=${C3} (alert deferred)" \
  "log~Alert already exists for drifted tag v1.0.0 -> ${C2}" "nolog~Fork tag drift: v1.0.0"
gh_step driftalerts DRIFT_DATA="${DRIFT}"
expect_gh "drift alerts: next run creates v1.1.0 (MISSING) and v1.2.0, closed v1.0.0 stays closed" driftalerts 0 "v1.1.0 v1.2.0 " \
  alerts_created=2 alerts_deferred=0
expect_lookup "drift alerts lookup: REST list, state=all, label security-alert, title prefix" driftalerts \
  security-alert "[SECURITY ALERT] Fork tag drift detected: "
check "drift alert titles carry the live SHA (or MISSING)" "creates: $(cut -d'|' -f1 "${GH_STATE}/creates.log" | tr '\n' '|')" \
  bash -c 'cut -d"|" -f1 "$1" | grep -qxF "[SECURITY ALERT] Fork tag drift detected: v1.1.0 -> MISSING" \
    && cut -d"|" -f1 "$1" | grep -qxF "[SECURITY ALERT] Fork tag drift detected: v1.2.0 -> $2"' _ "${GH_STATE}/creates.log" "${C3}"
git_local -C "${FORK}" tag -f v1.0.0 "${C4}" > /dev/null
expect_pipeline_ok "drift alerts, fork tag moved again"
gh_step driftalerts DRIFT_DATA="$(out_val pin drift_details)"
expect_gh "drift: the fork tag moving to another SHA raises a new alert" driftalerts 0 "v1.0.0 " alerts_created=1
gh_step driftalerts DRIFT_DATA="${DRIFT}" GH_API_FAIL=1
expect_gh "drift lookup failure: none created, drift warned, exit 1" driftalerts 1 "" \
  alerts_created=0 alerts_deferred=3 "alerts_deferred_reason=issue lookup failed" \
  "log~::warning::Fork tag drift: v1.1.0 manifest=${C1} live=MISSING (alert deferred)" "log~::error::"

# ============ 5. whole job: step conditions from the YAML ============
#
# run_job [VAR=value]...: runs every step of check-tags in order like the
# runner: each `if:` is evaluated by wf_sim.py against the outcomes/outputs so
# far, env comes from the YAML (expressions resolved), `uses:` steps and the
# identity check are successful no-ops, the fetch steps get REMOTE_URL pointed
# at UP/FORK, and extra VAR=value pairs go to every step. Keys listed in
# SIM_FAIL_STEPS (space-separated) fail without running when their if: holds
# (e.g. a failed checkout, or a script crash). JOB_LOG gets one
# "<key>=<outcome>" line per step; ${JOB}/failed marks a failed job.
run_job() {
  JOB="${CASE_DIR}/job"
  mkdir -p "${JOB}"
  JOB_LOG="${JOB}/log"
  : > "${JOB_LOG}"
  : > "${CASE_DIR}/step_summary.md"
  local idx=0 key id outcome
  local -a envs
  for key in "${STEP_KEYS[@]}"; do
    id="$(cat "${STEP_DIR}/${key}.id")"
    if [ "$(python3 -I "${SIM}" eval "${WORKFLOW}" "${idx}" "${JOB}" 2>&1)" != "true" ]; then
      outcome=skipped
    elif [[ " ${SIM_FAIL_STEPS:-} " == *" ${key} "* ]]; then
      outcome=failure
      : > "${CASE_DIR}/out.${key}"
    else
      case "${key}" in
        identity|co_scripts|co_manifest) outcome=success; : > "${CASE_DIR}/out.${key}" ;;
        *)
          envs=()
          mapfile -d '' envs < <(python3 -I "${SIM}" env "${WORKFLOW}" "${idx}" "${JOB}")
          case "${key}" in
            up) envs+=("REMOTE_URL=${UP}") ;;
            fork) envs+=("REMOTE_URL=${FORK}") ;;
          esac
          if run_step "${key}" "${envs[@]}" GITHUB_REPOSITORY=acme/fork GH_STATE="${GH_STATE:-}" "$@"; then
            outcome=success
          else
            outcome=failure
          fi
          ;;
      esac
    fi
    echo "${key}=${outcome}" >> "${JOB_LOG}"
    if [ -n "${id}" ]; then
      echo "${outcome}" > "${JOB}/${id}.outcome"
      if [ "${outcome}" != skipped ]; then cp "${CASE_DIR}/out.${key}" "${JOB}/${id}.out"; fi
    fi
    if [ "${outcome}" = failure ]; then touch "${JOB}/failed"; fi
    idx=$((idx + 1))
  done
}
job_outcomes() { tr '\n' ' ' < "${JOB_LOG}"; }

# One of each: new tag v2.0.0, mutation v1.0.0, deletion v0.9.0, drift v1.0.0.
build_job_case() {
  new_case
  lw "${UP}" v1.0.0 "${C2}"; lw "${UP}" v2.0.0 "${C3}"
  lw "${FORK}" v1.0.0 "${C1}"; lw "${FORK}" v0.9.0 "${C1}"
  manifest "{\"pinned_tags\": [{\"tag\": \"v1.0.0\", \"fork_sha\": \"${C2}\"}]}"
  install_gh_stub
}

build_job_case
run_job
check "job, no failures: every step succeeds and the job is green" "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=success fork=success new=success mut=success del=success mutalerts=success delalerts=success co_manifest=success copy=success pin=success driftalerts=success newissues=success summary=success " ] && [ ! -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"
check "job, no failures: one alert/issue of each kind" "created: $(created_titles)" \
  [ "$(created_titles)" = "v1.0.0 v0.9.0 v1.0.0 v2.0.0 " ]

build_job_case
run_job GH_API_FAIL_LABEL=security-alert
check "job, alert lookup failing: mutation and drift alert steps fail, every later step still runs, job red" \
  "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=success fork=success new=success mut=success del=success mutalerts=failure delalerts=success co_manifest=success copy=success pin=success driftalerts=failure newissues=success summary=success " ] && [ -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"
check "job, alert lookup failing: deletion notice and new-tag issue still created" "created: $(created_titles)" \
  [ "$(created_titles)" = "v0.9.0 v2.0.0 " ]
check "job, alert lookup failing: summary shows created/deferred counts with the reason and lists the deferred tags" \
  "summary: $(tr '\n' '|' < "${CASE_DIR}/step_summary.md")" \
  bash -c 'grep -qxF -- "- **Mutation alerts:** created 0, deferred 1 (issue lookup failed)" "$1" \
    && grep -qxF -- "- **Deletion notices:** created 1, deferred 0" "$1" \
    && grep -qxF -- "- **Drift alerts:** created 0, deferred 1 (issue lookup failed)" "$1" \
    && grep -qxF -- "- **New-tag issues:** created 1, deferred 0" "$1" \
    && grep -qF "### Upstream tag mutations without an alert yet (issue lookup failed)" "$1" \
    && grep -qF "### Pinned tag drift without an alert yet (issue lookup failed)" "$1"' _ "${CASE_DIR}/step_summary.md"

build_job_case
FORK="${CASE_DIR}/does-not-exist.git"
run_job
check "job, fork fetch failing: nothing acts on missing data (all data steps skipped), Summary runs" \
  "outcomes: $(job_outcomes), gh calls: $(cat "${GH_STATE}/api.calls") creates: $(cat "${GH_STATE}/create.count")" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=success fork=failure new=skipped mut=skipped del=skipped mutalerts=skipped delalerts=skipped co_manifest=skipped copy=skipped pin=skipped driftalerts=skipped newissues=skipped summary=success " ] \
    && [ ! -s "$2" ] && [ "$(cat "$3")" = "0" ]' _ "${JOB_LOG}" "${GH_STATE}/api.calls" "${GH_STATE}/create.count"

summary_has() { grep -qxF -- "$1" "${CASE_DIR}/step_summary.md"; }
summary_txt() { tr '\n' '|' < "${CASE_DIR}/step_summary.md"; }

build_job_case
run_job
check "job, no failures: Summary shows the real counts" "summary: $(summary_txt)" \
  bash -c 'grep -qxF -- "- **New tags found:** 1" "$1" && grep -qxF -- "- **Tag mutations detected:** 1" "$1" \
    && grep -qxF -- "- **Tag deletions detected:** 1" "$1" && grep -qxF -- "- **Pinned tag drift detected:** 1" "$1"' \
  _ "${CASE_DIR}/step_summary.md"

# Upstream gone/private/down: the job goes red, but fork-only drift detection still runs.
build_job_case
UP="${CASE_DIR}/upstream-gone.git"
run_job
check "job, upstream fetch failing: fork fetch, manifest checkout/copy/verify and drift alert run; upstream-dependent steps skipped; red" \
  "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=failure fork=success new=skipped mut=skipped del=skipped mutalerts=skipped delalerts=skipped co_manifest=success copy=success pin=success driftalerts=success newissues=skipped summary=success " ] && [ -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"
check "job, upstream fetch failing: only the drift alert is created" "created: $(created_titles)" \
  [ "$(created_titles)" = "v1.0.0 " ]
check "job, upstream fetch failing: Summary says N/A for the comparisons and gives the drift count" "summary: $(summary_txt)" \
  bash -c 'grep -qxF -- "- **New tags found:** N/A" "$1" && grep -qxF -- "- **Tag mutations detected:** N/A" "$1" \
    && grep -qxF -- "- **Tag deletions detected:** N/A" "$1" && grep -qxF -- "- **Pinned tag drift detected:** 1" "$1"' \
  _ "${CASE_DIR}/step_summary.md"

# find-new-tags crashing must not skip mutation or deletion detection.
build_job_case
SIM_FAIL_STEPS="new" run_job
check "job, find-new-tags failing: mutation and deletion detection and alerts still run; new-tag issues skipped; red" \
  "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=success fork=success new=failure mut=success del=success mutalerts=success delalerts=success co_manifest=success copy=success pin=success driftalerts=success newissues=skipped summary=success " ] && [ -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"
check "job, find-new-tags failing: mutation, deletion and drift alerts created" "created: $(created_titles)" \
  [ "$(created_titles)" = "v1.0.0 v0.9.0 v1.0.0 " ]
check "job, find-new-tags failing: Summary says N/A for new tags only" "summary: $(summary_txt)" \
  bash -c 'grep -qxF -- "- **New tags found:** N/A" "$1" && grep -qxF -- "- **Tag mutations detected:** 1" "$1" \
    && grep -qxF -- "- **Tag deletions detected:** 1" "$1"' _ "${CASE_DIR}/step_summary.md"

# A failed manifest checkout must not read as "no drift".
build_job_case
SIM_FAIL_STEPS="co_manifest" run_job
check "job, manifest checkout failing: copy, verify and drift alerts skipped; red" "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=success co_scripts=success up=success fork=success new=success mut=success del=success mutalerts=success delalerts=success co_manifest=failure copy=skipped pin=skipped driftalerts=skipped newissues=success summary=success " ] && [ -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"
check "job, manifest checkout failing: Summary says drift N/A, not 0" "summary: $(summary_txt)" \
  bash -c 'grep -qxF -- "- **Pinned tag drift detected:** N/A" "$1" && ! grep -qF "Pinned tag drift detected:** 0" "$1"' \
  _ "${CASE_DIR}/step_summary.md"

# Identity guard failing: no scripts, nothing else runs; Summary still reports.
build_job_case
SIM_FAIL_STEPS="identity" run_job
check "job, identity guard failing: only Summary runs; red" "outcomes: $(job_outcomes)" \
  bash -c '[ "$(tr "\n" " " < "$1")" = "identity=failure co_scripts=skipped up=skipped fork=skipped new=skipped mut=skipped del=skipped mutalerts=skipped delalerts=skipped co_manifest=skipped copy=skipped pin=skipped driftalerts=skipped newissues=skipped summary=success " ] && [ -e "$2" ]' \
  _ "${JOB_LOG}" "${JOB}/failed"

# ============ 6. tag names that cannot be used as-is ============
# `zz/1.0` (has /) and `{}` (empty once sanitised) sort before v* under sort -rV,
# so they are seen first: they must not use up the cap or be counted as deferred.

new_case
lw "${UP}" v1.0.0 "${C1}"; lw "${FORK}" v1.0.0 "${C1}"
lw "${UP}" v1.2.0 "${C2}"; lw "${UP}" v1.3.0 "${C2}"; lw "${UP}" "zz/1.0" "${C2}"; lw "${UP}" "{}" "${C2}"
expect_pipeline_ok "unsupported new tag names"
install_gh_stub
gh_step newissues MAX_NEW_TAG_ISSUES=2
expect_gh "new tags zz/1.0 and {}: skipped with a warning, not deferred, cap 2 still creates v1.3.0 v1.2.0" newissues 0 \
  "v1.3.0 v1.2.0 " issues_created=2 new_tags_deferred=0 unsupported_tags_skipped=2 \
  "log~::warning::Skipping new upstream tag 'zz/1.0'" "log~::warning::Skipping new upstream tag '{}'"

new_case empty-upstream
lw "${FORK}" v0.9.0 "${C1}"; lw "${FORK}" "zz/1.0" "${C1}"; lw "${FORK}" "{}" "${C1}"
expect_pipeline_ok "unsupported deleted tag names"
install_gh_stub
gh_step delalerts MAX_DELETION_ALERTS=1
expect_gh "deleted zz/1.0 and {}: skipped with a warning, not deferred, exit 0; cap 1 still creates v0.9.0" delalerts 0 \
  "v0.9.0 " alerts_created=1 alerts_deferred=0 unsupported_tags_skipped=2 \
  "log~::warning::Skipping deleted upstream tag 'zz/1.0'" "log~::warning::Skipping deleted upstream tag '{}'" "nolog~::error::"

new_case
lw "${UP}" v1.0.0 "${C2}"; lw "${FORK}" v1.0.0 "${C1}"
lw "${UP}" "zz/1.0" "${C2}"; lw "${FORK}" "zz/1.0" "${C1}"
expect_pipeline_ok "unsupported mutated tag name"
install_gh_stub
gh_step mutalerts MUTATED_DATA="$(out_val mut mutated_tags)" MAX_MUTATION_ALERTS=1
expect_gh "mutated zz/1.0: no issue, ::error:: naming it, exit 1; not deferred and cap 1 still alerts v1.0.0" mutalerts 1 \
  "v1.0.0 " alerts_created=1 alerts_deferred=0 unsupported_tags=1 \
  "log~::error::Upstream tag mutated: 'zz/1.0' upstream=${C2} fork=${C1}"
check "mutated zz/1.0 is listed in the job summary" "summary: $(summary_txt)" \
  grep -qF "\`zz/1.0\`: upstream \`${C2}\`, fork \`${C1}\`" "${CASE_DIR}/step_summary.md"

# ===================== 3. fail-closed =====================

new_case
run_step up REMOTE_URL="${CASE_DIR}/does-not-exist.git" OUTPUT_PREFIX=upstream
RC=$?
check "fetch fails when the remote cannot be listed" \
  "rc=${RC}, log: $(tr '\n' '|' < "${CASE_DIR}/log.up")" [ "${RC}" -ne 0 ]

new_case
manifest "{\"pinned_tags\": [{\"tag\": \"v1.0.0\", \"fork_sha\": \"${C1}\"}]}"
run_step pin
RC=$?
check "pinned-tag check fails closed when fork tag data was never fetched" \
  "rc=${RC}, log: $(tr '\n' '|' < "${CASE_DIR}/log.pin")" \
  bash -c '[ "$1" -ne 0 ] && grep -q "::error::" "$2"' _ "${RC}" "${CASE_DIR}/log.pin"

new_case
lw "${UP}" v1.0.0 "${C1}"
run_step up REMOTE_URL="${UP}" OUTPUT_PREFIX=upstream
run_step new
RC=$?
check "new-tag step fails when the fork tag list is missing" \
  "rc=${RC}, log: $(tr '\n' '|' < "${CASE_DIR}/log.new")" [ "${RC}" -ne 0 ]

echo
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[ "${FAIL_COUNT}" -eq 0 ]
