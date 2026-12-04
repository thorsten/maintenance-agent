#!/usr/bin/env bash
# Checks scripts/action.sh, the script behind action.yml, with stubs for docker and bin/run.sh.
# Needs bash only. Starts no container and no agent.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

# --- A copy of the action with a version of its own --------------------------
A="$T/action"
OUT="$T/out"
mkdir -p "$A/scripts" "$A/bin" "$T/bin" "$T/runner" "$OUT"
cp "$ROOT/scripts/action.sh" "$A/scripts/"
printf '1.2.3\n' >"$A/VERSION"

# docker stub: its arguments one per line, its environment, and a summary in the mounted directory.
cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_OUT/docker.args"
env >"$STUB_OUT/docker.env"
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-v" ]]; then echo "| shared summary |" >"${arg%%:*}/summary.md"; fi
  prev="$arg"
done
exit "${STUB_EXIT:-0}"
EOF
# bin/run.sh stub for the isolated mode.
cat >"$A/bin/run.sh" <<'EOF'
#!/usr/bin/env bash
env >"$STUB_OUT/run.env"
echo "| isolated summary |" >"$SUMMARY_FILE"
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$T/bin/docker" "$A/bin/run.sh"

# action [NAME=value...]: runs the script in an environment that holds nothing but the runner's
# variables, a token, an owner and what the case adds.
action() {
  rm -f "$OUT"/* "$T/step-summary.md"
  env -i PATH="$T/bin:$PATH" STUB_OUT="$OUT" RUNNER_TEMP="$T/runner" \
    GITHUB_STEP_SUMMARY="$T/step-summary.md" MA_TOKEN=secret-token MA_OWNER=acme \
    "$@" "$A/scripts/action.sh"
}
passed() { grep -qx -- "$1" "$OUT/docker.args"; }
in_container() { grep -qxF -- "$1" "$OUT/docker.env"; }
# refuse <description> [NAME=value...]: the script has to fail before it starts anything.
refuse() {
  local what="$1"
  shift
  if action "$@" 2>"$T/refusal.log"; then fail "$what accepted"; fi
  grep -q '^maintenance-agent action: ' "$T/refusal.log" || fail "$what: no message"
  [[ ! -e "$OUT/docker.args" && ! -e "$OUT/run.env" ]] || fail "$what: run started all the same"
}

# --- Shared mode, defaults ---------------------------------------------------
action MA_ANTHROPIC_API_KEY=sk-test
[[ "$(tail -n 1 "$OUT/docker.args")" == "ghcr.io/thorsten/maintenance-agent:1.2.3" ]] \
  || fail "image does not follow VERSION"
[[ "$(sed -n '1,2p' "$OUT/docker.args" | tr '\n' ' ')" == "run --rm " ]] || fail "not docker run --rm"
for name in PLATFORM GITHUB_TOKEN GITHUB_OWNER MAX_PRS DRY_RUN LIST_ONLY ONLY_PR ANTHROPIC_API_KEY; do
  passed "$name" || fail "$name not passed"
done
for line in PLATFORM=github GITHUB_TOKEN=secret-token GITHUB_OWNER=acme MAX_PRS=5 DRY_RUN=0 \
            LIST_ONLY=0 ONLY_PR= ANTHROPIC_API_KEY=sk-test; do
  in_container "$line" || fail "$line not in the environment of the run"
done
if grep -q 'secret-token\|sk-test' "$OUT/docker.args"; then fail "secret in the command line"; fi
[[ "$(grep -cx -- '-v' "$OUT/docker.args")" == "1" ]] || fail "not exactly one mount"
if grep -q 'docker.sock' "$OUT/docker.args"; then fail "Docker socket mounted"; fi
grep -qx -- 'SUMMARY_FILE=/summary/summary.md' "$OUT/docker.args" || fail "SUMMARY_FILE not set"
grep -q "shared summary" "$T/step-summary.md" || fail "summary not in the job summary"
[[ -z "$(ls -A "$T/runner")" ]] || fail "summary directory left behind"

# --- Which variables are passed ----------------------------------------------
# Listed and unset: not passed. Unlisted: never passed.
action SECRET_THING=x
if passed REPORT_LANGUAGE; then fail "unset REPORT_LANGUAGE passed"; fi
if passed ANTHROPIC_API_KEY; then fail "ANTHROPIC_API_KEY passed without a key"; fi
if passed SECRET_THING; then fail "unlisted variable passed"; fi
if grep -q 'MA_' "$OUT/docker.args"; then fail "an input variable was passed"; fi

# Listed and set, also set to nothing: passed.
action REPORT_LANGUAGE=German AGENT_LABEL= ANTHROPIC_MODEL=some-model
passed REPORT_LANGUAGE || fail "REPORT_LANGUAGE not passed"
passed AGENT_LABEL || fail "empty AGENT_LABEL not passed"
in_container "AGENT_LABEL=" || fail "AGENT_LABEL not empty in the run"
passed ANTHROPIC_MODEL || fail "ANTHROPIC_MODEL not passed"

# A key from the environment works like the input.
action ANTHROPIC_API_KEY=sk-env
in_container "ANTHROPIC_API_KEY=sk-env" || fail "key from the environment lost"

# pass-env as people type it: spaces, an empty entry, a trailing comma, a name that is not set.
action MA_PASS_ENV='AWS_REGION, CLAUDE_CODE_USE_BEDROCK,,NOT_SET,' AWS_REGION=eu-central-1 \
  CLAUDE_CODE_USE_BEDROCK=1 SECRET_THING=x
passed AWS_REGION || fail "pass-env: AWS_REGION not passed"
passed CLAUDE_CODE_USE_BEDROCK || fail "pass-env: name after a space not passed"
if passed NOT_SET; then fail "pass-env: unset name passed"; fi
if passed SECRET_THING; then fail "pass-env opened the door for another variable"; fi

# --- The inputs --------------------------------------------------------------
action MA_DRY_RUN=true MA_LIST_ONLY=true MA_MAX_PRS=2 MA_OWNER=other \
  MA_ONLY_PR='acme/app#12; touch injected $(id) "x"'
for line in DRY_RUN=1 LIST_ONLY=1 MAX_PRS=2 GITHUB_OWNER=other \
            'ONLY_PR=acme/app#12; touch injected $(id) "x"'; do
  in_container "$line" || fail "$line not in the environment of the run"
done
[[ ! -e injected && ! -e "$A/injected" ]] || fail "only-pr was executed"

# Empty means off: a scheduled run has no manual inputs.
action MA_DRY_RUN= MA_LIST_ONLY= MA_ISOLATED= MA_MAX_PRS= MA_IMAGE= MA_PASS_ENV=
in_container "DRY_RUN=0" || fail "empty dry-run is not off"
in_container "MAX_PRS=5" || fail "empty max-prs is not the default"
[[ -e "$OUT/docker.args" ]] || fail "empty isolated is not the shared mode"

action MA_IMAGE=registry.example/own:7
[[ "$(tail -n 1 "$OUT/docker.args")" == "registry.example/own:7" ]] || fail "image input ignored"

# --- Refusals ----------------------------------------------------------------
refuse "dry-run: yes" MA_DRY_RUN=yes
refuse "list-only: 1" MA_LIST_ONLY=1
refuse "isolated: True" MA_ISOLATED=True
refuse "empty token" MA_TOKEN=
refuse "empty owner" MA_OWNER=
refuse "pass-env with a value" MA_PASS_ENV='AWS_REGION=eu'
refuse "pass-env with shell syntax" MA_PASS_ENV='A;B'
printf 'nonsense\n' >"$A/VERSION"
refuse "VERSION without a version"
action MA_IMAGE=registry.example/own:7 || fail "image input needs no VERSION"
printf '1.2.3\n' >"$A/VERSION"

# --- Isolated mode -----------------------------------------------------------
action MA_ISOLATED=true MA_ANTHROPIC_API_KEY=sk-test MA_DRY_RUN=true
[[ ! -e "$OUT/docker.args" ]] || fail "isolated mode called docker itself"
for line in AGENT_IMAGE=ghcr.io/thorsten/maintenance-agent:1.2.3 PLATFORM=github \
            GITHUB_TOKEN=secret-token GITHUB_OWNER=acme DRY_RUN=1 ANTHROPIC_API_KEY=sk-test; do
  grep -qxF -- "$line" "$OUT/run.env" || fail "isolated: $line not in the environment of bin/run.sh"
done
grep -q "isolated summary" "$T/step-summary.md" || fail "isolated: summary not in the job summary"
action MA_ISOLATED=true MA_IMAGE=registry.example/own:7
grep -qxF -- "AGENT_IMAGE=registry.example/own:7" "$OUT/run.env" || fail "isolated: image input ignored"

# --- A failed run ------------------------------------------------------------
status=0
action STUB_EXIT=3 || status=$?
[[ "$status" == "3" ]] || fail "exit code of the run not returned (got $status)"
grep -q "shared summary" "$T/step-summary.md" || fail "no summary after a failed run"
status=0
action MA_ISOLATED=true STUB_EXIT=4 || status=$?
[[ "$status" == "4" ]] || fail "isolated: exit code of the run not returned (got $status)"

# --- Outside of GitHub Actions: no job summary, no error ---------------------
rm -f "$OUT"/*
env -i PATH="$T/bin:$PATH" STUB_OUT="$OUT" MA_TOKEN=secret-token MA_OWNER=acme TMPDIR="$T/runner" \
  "$A/scripts/action.sh" || fail "run without RUNNER_TEMP and GITHUB_STEP_SUMMARY"
[[ -e "$OUT/docker.args" ]] || fail "run without the runner's variables did not start"

echo "Action test passed"
