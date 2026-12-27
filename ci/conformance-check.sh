#!/usr/bin/env bash
# scripts/conformance-check.sh — enforce the armitage Makefile contract mechanically.
#
# Fails (exit 1) if a required `make` target is missing or is an unfilled/stub recipe
# where the repo's archetype requires it to do real work. This is what keeps
# standardization a property of the system rather than of anyone's discipline.
#
# Usage:
#   conformance-check.sh --archetype "python-web"          [repo-dir]
#   conformance-check.sh --archetype "apple"                [repo-dir]
#   conformance-check.sh --archetype "python-web apple"     [repo-dir]
#
# Run in CI (a step in each repo) AND locally via `make conformance`.
#
# Contract (all repos have all 7 targets): ci build test lint deploy health logs
#   • python-web:  deploy + health do REAL work (PM2 reload, real health check).
#   • apple-only:  deploy is an explicit ERROR (no deploy lane); health is a no-op OK;
#                  `archive` should exist for unsigned artifacts.
#
# Also enforced: the Makefile's own ARCHETYPE declaration must be legal and must agree
# with the --archetype argument. The archetype vocabulary is python-web and apple; the
# pre-2026-07-04 A/B spellings are dead (armitage commit d8a991b), and a repo still
# declaring one is not being checked at all -- this script exits 2 on an unrecognized
# archetype, which a CI step reads as a usage error rather than a conformance pass.
# APP_PORT, when declared, must be a real port number: every service shares one Straylight
# host and ports are allocated in armitage/docs/ports.md, never picked ad hoc.
#
# Also enforced (if the repo has .github/workflows/): a workflow MUST NOT provision
# Python with actions/setup-python on the self-hosted Linux runner (wintermute).
# Wintermute runs non-LTS Ubuntu, for which GitHub ships no prebuilt Python, so
# setup-python hard-fails ("version 'X' ... not found for Ubuntu <ver>"). Provision
# Python via uv instead (astral-sh/setup-uv + `uv python install`), exactly as
# templates/workflows/python-web-ci.yml does.
#
# Warn on oversized agent instructions. Override the default 24,000-byte
# budget with AGENT_DOC_BUDGET_BYTES. Enforce tighter limits in app tests.
set -euo pipefail

ARCHETYPE=""
REPO_DIR="."
while [ $# -gt 0 ]; do
  case "$1" in
    --archetype) ARCHETYPE="$2"; shift 2 ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) REPO_DIR="$1"; shift ;;
  esac
done
[ -n "$ARCHETYPE" ] || { echo "ERROR: --archetype is required (python-web, apple, or 'python-web apple')" >&2; exit 2; }

MAKEFILE="$REPO_DIR/Makefile"
[ -f "$MAKEFILE" ] || { echo "FAIL: no Makefile at $MAKEFILE" >&2; exit 1; }

# Normalize archetype string. Commas become spaces
# too, so "python-web,apple" and "python-web apple" parse identically.
norm="$(printf '%s' "$ARCHETYPE" | tr 'a-z,' 'A-Z ' )"
has_python_web=0; has_apple=0
while IFS= read -r profile; do
  case "$profile" in
    PYTHON-WEB) has_python_web=1 ;;
    APPLE) has_apple=1 ;;
    "") ;;
    *) echo "ERROR: unknown archetype '$profile' (expected python-web or apple)" >&2; exit 2 ;;
  esac
done < <(printf '%s\n' "$norm" | tr -s '[:space:]' '\n')
[ $has_python_web -eq 1 ] || [ $has_apple -eq 1 ] || { echo "ERROR: archetype must include python-web and/or apple" >&2; exit 2; }

REQUIRED="ci build test lint deploy health logs"

fails=0; warns=0
fail() { echo "  ✗ FAIL: $*"; fails=$((fails+1)); }
warn() { echo "  ! WARN: $*"; warns=$((warns+1)); }
ok()   { echo "  ✓ $*"; }

# Does a target exist? (a line beginning `name:`)
target_exists() { grep -Eq "^$1:" "$MAKEFILE"; }

# Prerequisites listed after the colon on the target line (first definition).
target_prereqs() {
  grep -E "^$1:" "$MAKEFILE" | head -1 | sed -E "s/^$1:[[:space:]]*//; s/(^|[[:space:]])#.*//" | xargs 2>/dev/null || true
}

# Recipe body of a target: the tab-indented lines following its definition.
target_recipe() {
  awk -v t="$1" '
    $0 ~ "^"t":" { cap=1; next }
    cap==1 {
      if ($0 ~ /^\t/) { print substr($0,2); next }
      if ($0 ~ /^[[:space:]]*$/) { next }
      cap=0
    }
  ' "$MAKEFILE"
}

# Strip recipe comments (# ...) and blank lines → the "real" command lines.
recipe_commands() {
  target_recipe "$1" | sed -E 's/^[[:space:]]*#.*//' | grep -vE '^[[:space:]]*$' || true
}

# Structural only. Recognize standalone placeholders without evaluating Make
# or running the target. A chain of prerequisites can legitimately do the work.
is_stub() {
  local t="$1" cmds prereqs
  if grep -Fq 'TODO(' <<< "$(target_recipe "$t")"; then return 0; fi
  cmds="$(recipe_commands "$t")"
  prereqs="$(target_prereqs "$t")"
  [ -z "$prereqs" ] || return 1
  ! printf '%s\n' "$cmds" | awk '
    { sub(/^[[:space:]@+-]+/, ""); sub(/[[:space:]]+#.*/, ""); sub(/[;[:space:]]+$/, "") }
    $0 != "" && $0 !~ /^(true|:|exit[[:space:]]+0)$/ { real=1 }
    END { exit !real }
  '
}

# Does a target's recipe deliberately error (non-zero exit)?
is_error_target() {
  grep -Eq '(\&\&[[:space:]]*false|^[[:space:]]*false|exit[[:space:]]+[1-9]|ERROR)' <<< "$(recipe_commands "$1")"
}

echo "armitage conformance — $REPO_DIR  (archetype: python-web=$has_python_web apple=$has_apple)"
echo

# 1) All required targets must exist.
echo "[1] required targets present"
for t in $REQUIRED; do
  if target_exists "$t"; then ok "$t defined"; else fail "$t is MISSING"; fi
done
echo

# 2) Always-real targets must not be stubs.
echo "[2] core targets have recipes or prerequisites (ci build test logs)"
for t in ci build test logs; do
  target_exists "$t" || continue
  if is_stub "$t"; then fail "$t is an unfilled stub"; else ok "$t is filled"; fi
done
# lint: real work expected, but apple repos may legitimately defer linting → warn not fail.
if target_exists lint; then
  if is_stub lint; then
    if [ $has_python_web -eq 1 ]; then fail "lint is an unfilled stub (required for python-web)"; else warn "lint is a stub (acceptable for apple if linting not yet adopted — make it explicit)"; fi
  else ok "lint is filled"; fi
fi
echo

# 3) Archetype-specific deploy/health behavior.
echo "[3] deploy + health match archetype"
if [ $has_python_web -eq 1 ]; then
  # python-web → deploy and health must be real.
  if target_exists deploy; then
    if is_stub deploy; then fail "deploy is a stub but python-web requires a real deploy"
    elif is_error_target deploy && ! grep -Eqi 'pm2|make' <<< "$(recipe_commands deploy)"; then
      fail "deploy only errors out, but python-web must actually deploy"
    else ok "deploy structurally present"
      grep -qi 'pm2' <<< "$(recipe_commands deploy; recipe_commands activate)" || warn "deploy and activate recipes do not mention pm2 — PM2 is the mandated service manager"
    fi
  fi
  if target_exists health; then
    if is_stub health; then fail "health is a stub but python-web requires a real health check"
    else ok "health structurally present"; fi
  fi
  grep -Eqi 'pm2|log' <<< "$(recipe_commands logs)" || warn "logs recipe doesn't reference pm2/logs — should surface service logs for python-web"
fi
if [ $has_apple -eq 1 ]; then
  # Apple-only repos have no service lane. Combined python-web+apple repos use
  # the real python-web deploy/health contract above and must not be rejected
  # merely because they also produce an Apple app.
  if [ $has_python_web -eq 0 ]; then
    if target_exists deploy; then
      if is_error_target deploy; then ok "deploy correctly errors (no deploy lane for apple)"
      else fail "apple-only repo: deploy must be an explicit error (no deploy lane), not a real/no-op deploy"; fi
    fi
    if target_exists health; then
      ok "health present (no-op OK for apple)"
    fi
  else
    ok "combined repo uses the python-web deploy + health contract"
  fi
  # apple should produce unsigned archives.
  if target_exists archive; then
    if is_stub archive; then warn "archive is a stub — fill it to produce unsigned artifacts"; else ok "archive defined"; fi
  else
    warn "no 'archive' target — add one for unsigned artifacts on main (optional but recommended for apple)"
  fi
  # Signing is optional. If any part is declared, require the whole lane.
  signed=(release-ios archive-signed export-ipa upload-testflight)
  has_signed=0
  for t in "${signed[@]}"; do
    if target_exists "$t"; then has_signed=1; fi
  done
  if [ "$has_signed" -eq 1 ]; then
    for t in "${signed[@]}"; do
      if ! target_exists "$t"; then
        fail "optional signed-release target '$t' is missing — the signed lane is incomplete"
      elif is_stub "$t"; then
        fail "optional signed-release target '$t' is declared but stubbed — remove the incomplete lane or implement it"
      else
        ok "$t defined (optional signed TestFlight lane)"
      fi
    done
  fi
fi
echo

# 4) Workflows must provision Python via uv on self-hosted non-macOS runners, NOT
#    actions/setup-python. Self-hosted runners can use unsupported Linux distributions,
#    where setup-python has no prebuilt interpreter. This scan is deliberately per-job:
#    setup-python in a hosted/macOS job must not contaminate a separate Linux job.
echo "[4] workflows provision Python safely per job (not actions/setup-python on self-hosted non-macOS)"
WF_DIR="$REPO_DIR/.github/workflows"
if [ -d "$WF_DIR" ]; then
  wf_checked=0
  sp_fails_before=$fails
  for wf in "$WF_DIR"/*.yml "$WF_DIR"/*.yaml; do
    [ -f "$wf" ] || continue
    wf_checked=$((wf_checked+1))
    # Emit one line per job: job name, self-hosted flag, explicit macOS flag, setup-python
    # flag. Restrict `uses:` detection to actual step mapping keys; prose/comments and
    # `run:` script content cannot match those positions.
    while IFS='|' read -r job self_hosted explicit_macos uses_setup_python; do
      [ -n "$job" ] || continue
      if [ "$uses_setup_python" = "1" ] && [ "$self_hosted" = "1" ] && [ "$explicit_macos" != "1" ]; then
        fail "$(basename "$wf") job '$job': uses actions/setup-python on a self-hosted runner without an explicit macOS label.
         REMEDIATION — self-hosted non-macOS runners may lack a prebuilt Python for their OS.
         Provision Python via uv instead, mirroring
         templates/workflows/python-web-ci.yml:
             - name: Install uv
               uses: astral-sh/setup-uv@v5
             - name: Provision Python (uv)
               run: |
                 uv python install 3.13
                 echo \"PYTHON=\$(uv python find 3.13)\" >> \"\$GITHUB_ENV\"
         then call \"\$PYTHON\" / \"\$PYTHON\" -m pip / \"\$PYTHON\" -m alembic — never bare
         python3 / pip / alembic off the system PATH."
      elif [ "$uses_setup_python" = "1" ]; then
        warn "$(basename "$wf") job '$job': uses actions/setup-python on a GitHub-hosted or explicitly macOS runner (allowed, but prefer the uv pattern for parity with CI)."
      fi
    done < <(awk '
      function emit_job() {
        if (job != "") print job "|" self_hosted "|" explicit_macos "|" uses_setup_python
      }
      function inspect_runner(value, lower) {
        lower = tolower(value)
        if (lower ~ /self-hosted/) self_hosted = 1
        if (lower ~ /macos/) explicit_macos = 1
      }
      /^[[:space:]]*#/ { next }
      /^jobs:[[:space:]]*($|#)/ { in_jobs = 1; next }
      in_jobs && /^[^[:space:]]/ { emit_job(); in_jobs = 0; job = ""; next }
      !in_jobs { next }
      /^  [^[:space:]#][^:]*:[[:space:]]*($|#)/ {
        emit_job()
        job = $0
        sub(/^  /, "", job)
        sub(/:[[:space:]]*.*$/, "", job)
        self_hosted = explicit_macos = uses_setup_python = 0
        in_runs_on = 0
        next
      }
      job == "" { next }
      /^    runs-on:[[:space:]]*/ {
        runner = $0
        sub(/^    runs-on:[[:space:]]*/, "", runner)
        inspect_runner(runner)
        in_runs_on = (runner == "")
        next
      }
      in_runs_on && /^      -[[:space:]]*/ {
        runner = $0
        sub(/^      -[[:space:]]*/, "", runner)
        inspect_runner(runner)
        next
      }
      /^    [^[:space:]][^:]*:/ { in_runs_on = 0 }
      /^      -[[:space:]]+uses:[[:space:]]*["\047]?actions\/setup-python([@[:space:]]|$)/ ||
      /^        uses:[[:space:]]*["\047]?actions\/setup-python([@[:space:]]|$)/ {
        uses_setup_python = 1
      }
      END { if (in_jobs) emit_job() }
    ' "$wf")
  done
  if [ "$wf_checked" -eq 0 ]; then
    warn ".github/workflows/ exists but contains no .yml or .yaml workflow files"
  elif [ "$fails" -eq "$sp_fails_before" ]; then
    ok "no actions/setup-python on self-hosted non-macOS runners across $wf_checked workflow file(s)"
  fi
else
  ok "no .github/workflows/ under $REPO_DIR — nothing to scan"
fi
echo

# 5) The Makefile's own declared config must be legal and must agree with the invocation.
# A stale ARCHETYPE is invisible otherwise: an illegal value makes this script exit 2, so
# the repo's CI reports a usage error and the contract is never actually checked. That is
# the failure mode SpatializeStudio sat in for five weeks after the A/B rename.
echo "[5] declared archetype and port are self-consistent"
makefile_var() {
  sed -nE "s/^[[:space:]]*$1[[:space:]]*[?:]?=[[:space:]]*([^#]*).*/\1/p" "$MAKEFILE" 2>/dev/null | head -1 | xargs || true
}

declared_archetype="$(makefile_var ARCHETYPE)"
if [ -z "$declared_archetype" ]; then
  warn "Makefile declares no ARCHETYPE — add it (see templates/Makefile.template) so 'make conformance' and CI cannot disagree"
else
  dnorm="$(printf '%s' "$declared_archetype" | tr 'a-z,' 'A-Z ')"
  d_python_web=0; d_apple=0; d_illegal=""
  for tok in $dnorm; do
    case "$tok" in
      PYTHON-WEB) d_python_web=1 ;;
      APPLE)      d_apple=1 ;;
      *)          d_illegal="${d_illegal} ${tok}" ;;
    esac
  done
  if [ -n "$d_illegal" ]; then
    fail "Makefile declares ARCHETYPE '$declared_archetype', which is not a legal archetype.
         The vocabulary is 'python-web' and 'apple' (or 'python-web,apple').
         The pre-2026-07-04 A/B spellings are dead: A => python-web, B => apple.
         REMEDIATION: fix ARCHETYPE in the Makefile, the --archetype argument in this
         repo's workflow, and the ARCHETYPE GitHub repo variable — all three, or the
         mismatch just moves."
  elif [ "$d_python_web" != "$has_python_web" ] || [ "$d_apple" != "$has_apple" ]; then
    fail "Makefile declares ARCHETYPE '$declared_archetype' but this run was invoked with --archetype '$ARCHETYPE' — it does not match the --archetype argument.
         Two sources of truth disagree; one of them is lying to CI."
  else
    ok "declared ARCHETYPE matches the --archetype argument ($declared_archetype)"
  fi
fi

declared_port="$(makefile_var APP_PORT)"
if [ -n "$declared_port" ]; then
  if ! [[ "$declared_port" =~ ^[1-9][0-9]{3,4}$ ]] || [ "$declared_port" -lt 1024 ] || [ "$declared_port" -gt 65535 ]; then
    fail "APP_PORT '$declared_port' is not a port number in 1024-65535. Ports on the shared Straylight host are allocated in armitage/docs/ports.md."
  elif [ "$has_python_web" -eq 0 ] && [ "$has_apple" -eq 1 ]; then
    warn "APP_PORT is declared but this is an apple-only repo, which has no service lane — harmless, but confusing"
  else
    ok "APP_PORT $declared_port is a valid port"
  fi
fi

# --- Agent-facing docs -------------------------------------------------------
# Size only. Deliberately generic: what belongs in a guide differs per repo, but
# "it loads every session and nobody prunes it" is universal.
echo "Agent-facing docs (context budget):"
AGENT_DOC_BUDGET_BYTES="${AGENT_DOC_BUDGET_BYTES:-24000}"
docs_found=0
for doc in CLAUDE.md AGENTS.md; do
  doc_path="$REPO_DIR/$doc"
  [ -f "$doc_path" ] || continue
  docs_found=$((docs_found+1))
  doc_size="$(wc -c < "$doc_path" | tr -d '[:space:]')"
  if [ "$doc_size" -gt "$AGENT_DOC_BUDGET_BYTES" ]; then
    warn "$doc is ${doc_size} bytes, over the ${AGENT_DOC_BUDGET_BYTES}-byte context budget.
         It loads into every agent session. Move detail into docs/ (rationale and
         history, per-plan status, review findings) and keep the guide to the rules
         an agent needs every time."
  else
    ok "$doc is ${doc_size} bytes (budget ${AGENT_DOC_BUDGET_BYTES})"
  fi
done
[ "$docs_found" -gt 0 ] || ok "no CLAUDE.md or AGENTS.md under $REPO_DIR — nothing to size"
echo

echo "----------------------------------------"
if [ $fails -gt 0 ]; then
  echo "RESULT: NON-CONFORMANT — $fails failure(s), $warns warning(s)"
  exit 1
fi
echo "RESULT: CONFORMANT — 0 failures, $warns warning(s)"
exit 0
