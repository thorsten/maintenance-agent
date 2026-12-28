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
# Apart from the "-e NAME" pairs the arguments are exactly these: no further mount, no further
# way for variables to get in.
rest="$(awk 'skip { skip = 0; next } $0 == "-e" { skip = 1; next } { print }' "$OUT/docker.args" | tr '\n' ' ')"
summary_dir="$(sed -n 's/^\(.*\):\/summary$/\1/p' "$OUT/docker.args")"
[[ "$rest" == "run --rm -v $summary_dir:/summary ghcr.io/thorsten/maintenance-agent:1.2.3 " ]] \
  || fail "unexpected arguments for docker: $rest"
[[ "$summary_dir" == "$T/runner/"* ]] || fail "summary directory not below RUNNER_TEMP"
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

# Every optional variable of the list is passed when it is set. The list is public interface.
OPTIONAL=(BRANCH_PREFIX MAX_TURNS CI_LOG_LINES NEEDS_HUMAN_LABEL AGENT_LABEL REPORT_LANGUAGE
  ALLOWED_TOOLS AGENT_NAME AGENT_EMAIL GITHUB_SEARCH_SCOPE GITHUB_API GITHUB_GRAPHQL_URL
  ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL
  MAINT_MODE)
assignments=()
for name in "${OPTIONAL[@]}"; do assignments+=("$name=value-of-$name"); done
action "${assignments[@]}"
for name in "${OPTIONAL[@]}"; do
  passed "$name" || fail "$name of the list not passed"
  in_container "$name=value-of-$name" || fail "$name changed on the way"
done
[[ "$(grep -cx -- '-e' "$OUT/docker.args")" == "$(( ${#OPTIONAL[@]} + 8 ))" ]] \
  || fail "more or fewer variables passed than the list and the inputs name"

# On GitHub Enterprise Server the runner names the API of the server. The REST API follows it,
# as the GraphQL URL does, unless GITHUB_API is set.
action GITHUB_API_URL=https://ghe.example/api/v3
in_container "GITHUB_API=https://ghe.example/api/v3" || fail "GITHUB_API does not follow the runner"
action GITHUB_API_URL=https://ghe.example/api/v3 GITHUB_API=https://other.example
in_container "GITHUB_API=https://other.example" || fail "GITHUB_API from the step overridden"

# Gateway settings and either credential type reach the shared container by variable name.
action ANTHROPIC_API_KEY=api-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model
for line in ANTHROPIC_API_KEY=api-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model; do
  passed "${line%%=*}" || fail "${line%%=*} not passed for a gateway"
  in_container "$line" || fail "$line not in the shared gateway environment"
done
action ANTHROPIC_AUTH_TOKEN=bearer-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model
for line in ANTHROPIC_AUTH_TOKEN=bearer-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model; do
  passed "${line%%=*}" || fail "${line%%=*} not passed for a gateway"
  in_container "$line" || fail "$line not in the shared gateway environment"
done
if grep -qF 'api-secret' "$OUT/docker.args" || grep -qF 'bearer-secret' "$OUT/docker.args"; then
  fail "gateway credential in the command line"
fi

# A key from the environment works like the input.
action ANTHROPIC_API_KEY=sk-env
in_container "ANTHROPIC_API_KEY=sk-env" || fail "key from the environment lost"

# The token of a Claude subscription instead of an API key.
action MA_CLAUDE_CODE_OAUTH_TOKEN=oauth-test
passed CLAUDE_CODE_OAUTH_TOKEN || fail "token input not passed"
in_container "CLAUDE_CODE_OAUTH_TOKEN=oauth-test" || fail "token input changed on the way"
if passed ANTHROPIC_API_KEY; then fail "ANTHROPIC_API_KEY passed with only the token input"; fi
if grep -q 'oauth-test' "$OUT/docker.args"; then fail "token in the command line"; fi
if grep -q '^MA_CLAUDE_CODE_OAUTH_TOKEN=' "$OUT/docker.env"; then fail "token input left in the environment"; fi

# pass-env as people type it: spaces, an empty entry, a trailing comma, a name that is not set.
action MA_PASS_ENV='AWS_REGION, CLAUDE_CODE_USE_BEDROCK,,NOT_SET,' AWS_REGION=eu-central-1 \
  CLAUDE_CODE_USE_BEDROCK=1 SECRET_THING=x
passed AWS_REGION || fail "pass-env: AWS_REGION not passed"
passed CLAUDE_CODE_USE_BEDROCK || fail "pass-env: name after a space not passed"
if passed NOT_SET; then fail "pass-env: unset name passed"; fi
if passed SECRET_THING; then fail "pass-env opened the door for another variable"; fi
# One name per line works too.
action MA_PASS_ENV=$'AWS_REGION\nCLAUDE_CODE_USE_BEDROCK\n' AWS_REGION=eu-central-1 CLAUDE_CODE_USE_BEDROCK=1
passed AWS_REGION || fail "pass-env on lines: first name not passed"
passed CLAUDE_CODE_USE_BEDROCK || fail "pass-env on lines: second name not passed"

# --- The inputs --------------------------------------------------------------
# The value must stay literal: the test proves that nothing expands or runs it.
# shellcheck disable=SC2016
action MA_DRY_RUN=true MA_LIST_ONLY=true MA_MAX_PRS=2 MA_OWNER=other \
  MA_ONLY_PR='acme/app#12; touch injected $(id) "x"'
# shellcheck disable=SC2016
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
# Two ways to reach the model in the inputs: unclear which one is used and paid.
refuse "API key and subscription token" MA_ANTHROPIC_API_KEY=sk-test MA_CLAUDE_CODE_OAUTH_TOKEN=oauth-test
grep -q "anthropic-api-key" "$T/refusal.log" || fail "refusal does not name the inputs"
refuse "pass-env with a value" MA_PASS_ENV='AWS_REGION=eu'
refuse "pass-env with shell syntax" MA_PASS_ENV='A;B'
refuse "pass-env with a space in a name" MA_PASS_ENV='AWS REGION' AWSREGION=x
# A setting that has an input is set with the input. In the environment it would lose against
# the input's default without a word: DRY_RUN=1 would become a real run.
refuse "DRY_RUN in the environment" DRY_RUN=1
refuse "LIST_ONLY in the environment" LIST_ONLY=1
refuse "ONLY_PR in the environment" ONLY_PR='acme/app#1'
refuse "MAX_PRS in the environment" MAX_PRS=1
refuse "GITHUB_OWNER in the environment" GITHUB_OWNER=other
grep -q "input 'owner'" "$T/refusal.log" || fail "refusal does not name the input to use"
action DRY_RUN= ONLY_PR= || fail "empty setting in the environment refused"
rm "$A/VERSION"
refuse "missing VERSION"
printf 'nonsense\n' >"$A/VERSION"
refuse "VERSION without a version"
action MA_IMAGE=registry.example/own:7 || fail "image input needs no VERSION"
printf '1.2.3\n' >"$A/VERSION"

# --- Isolated mode -----------------------------------------------------------
action MA_ISOLATED=true MA_ANTHROPIC_API_KEY=sk-test MA_DRY_RUN=true \
  ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model
[[ ! -e "$OUT/docker.args" ]] || fail "isolated mode called docker itself"
for line in AGENT_IMAGE=ghcr.io/thorsten/maintenance-agent:1.2.3 PLATFORM=github \
            GITHUB_TOKEN=secret-token GITHUB_OWNER=acme DRY_RUN=1 ANTHROPIC_API_KEY=sk-test \
            ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model; do
  grep -qxF -- "$line" "$OUT/run.env" || fail "isolated: $line not in the environment of bin/run.sh"
done
grep -q "isolated summary" "$T/step-summary.md" || fail "isolated: summary not in the job summary"
# The token under its input name would be a platform token that bin/run.sh does not know as one.
if grep -q '^MA_TOKEN=\|^MA_ANTHROPIC_API_KEY=' "$OUT/run.env"; then fail "isolated: input secrets left in the environment"; fi
action MA_ISOLATED=true MA_CLAUDE_CODE_OAUTH_TOKEN=oauth-test
grep -qxF -- "CLAUDE_CODE_OAUTH_TOKEN=oauth-test" "$OUT/run.env" || fail "isolated: token input lost"
if grep -q '^MA_CLAUDE_CODE_OAUTH_TOKEN=' "$OUT/run.env"; then fail "isolated: token input left in the environment"; fi
action MA_ISOLATED=true ANTHROPIC_AUTH_TOKEN=bearer-secret \
  ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model
for line in ANTHROPIC_AUTH_TOKEN=bearer-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model; do
  grep -qxF -- "$line" "$OUT/run.env" || fail "isolated: $line not in the orchestrator environment"
done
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
grep -q "isolated summary" "$T/step-summary.md" || fail "isolated: no summary after a failed run"

# --- Outside of GitHub Actions: no job summary, no error ---------------------
rm -f "$OUT"/*
env -i PATH="$T/bin:$PATH" STUB_OUT="$OUT" MA_TOKEN=secret-token MA_OWNER=acme TMPDIR="$T/runner" \
  "$A/scripts/action.sh" || fail "run without RUNNER_TEMP and GITHUB_STEP_SUMMARY"
[[ -e "$OUT/docker.args" ]] || fail "run without the runner's variables did not start"

# --- action.yml and the script use the same names ----------------------------
# A typo there would leave an input unread: a dry run would become a real one.
[[ "$(grep -o 'MA_[A-Z_]*' "$ROOT/action.yml" | sort -u)" == "$(grep -o 'MA_[A-Z_]*' "$ROOT/scripts/action.sh" | sort -u)" ]] \
  || fail "action.yml and scripts/action.sh do not use the same MA_ variables"

echo "Action test passed"
