#!/usr/bin/env bash
# Checks scripts/setup-gitlab.sh with stubs for glab, open and xdg-open.
# Needs bash, git and jq. Creates no token and talks to no server. The answers of the stub follow
# GitLab's API documentation (tests/fixtures/setup-gitlab/), they are not recorded.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

SCRIPT="$ROOT/scripts/setup-gitlab.sh"
FIXTURE="$ROOT/tests/fixtures/setup-gitlab/project.json"
RELEASE="$(sed -n 's/^RELEASE=//p' "$SCRIPT")"
BIN="$T/bin"
OUT="$T/out"
W="$T/work"
KEY='sk-ant-test-key-1234'
mkdir -p "$BIN"

# --- Stubs ---------------------------------------------------------------------
cat >"$BIN/glab" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_OUT/glab.args"
[[ "$1 ${2:-}" != "auth status" ]] || exit "${STUB_AUTH:-0}"
[[ "$1" == "api" ]] || { echo "unexpected: $*" >>"$STUB_OUT/unexpected"; exit 1; }
shift
method=GET endpoint="" body=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --method|-X) method="$2"; shift 2 ;;
    -H|--header) shift 2 ;;
    --input) body="$(cat)"; shift 2 ;;
    *) endpoint="$1"; shift ;;
  esac
done
record() { printf '%s' "$body" >"$STUB_OUT/$1"; }
case "$method $endpoint" in
  "GET projects/:id")
    [[ -z "${STUB_NO_PROJECT:-}" ]] || exit 1
    jq --arg kind "${STUB_NS_KIND:-group}" '.namespace.kind = $kind' "$STUB_FIXTURE" ;;
  "GET projects/42/variables?per_page=100") printf '%s' "${STUB_VARS:-[]}" ;;
  "POST groups/7/access_tokens")
    record token.request
    [[ -z "${STUB_TOKEN_FAIL:-}" ]] || exit 1
    echo '{"id": 1, "token": "glpat-created-token"}' ;;
  "POST projects/42/variables"|"PUT projects/42/variables/"*)
    key="$(printf '%s' "$body" | jq -r .key)"
    [[ "$key" != "${STUB_VAR_FAIL:-}" ]] || exit 1
    record "var.$key"
    echo "$method" >"$STUB_OUT/var.$key.method"
    echo '{}' ;;
  "GET projects/42/pipeline_schedules?per_page=100") printf '%s' "${STUB_SCHEDULES:-[]}" ;;
  "POST projects/42/pipeline_schedules")
    sid=7
    [[ "$(printf '%s' "$body" | jq -r .description)" != *Renovate* ]] || sid=8
    record "schedule.$sid"
    echo "{\"id\": $sid}" ;;
  "POST projects/42/pipeline_schedules/"*/variables)
    sid="${endpoint#projects/42/pipeline_schedules/}"; sid="${sid%/variables}"
    record "schedule.$sid.variable"; echo '{}' ;;
  "POST projects/42/pipeline_schedules/7/play") touch "$STUB_OUT/played"; echo '{}' ;;
  "GET projects/42/pipeline_schedules/7")
    if [[ -e "$STUB_OUT/played" ]]; then
      jq -n --arg s "${STUB_RUN_STATUS:-success}" \
        '{id: 7, last_pipeline: {id: 2, status: $s, web_url: "https://gitlab.example/acme/app/-/pipelines/2"}}'
    else
      echo '{"id": 7, "last_pipeline": {"id": 1, "status": "success"}}'
    fi ;;
  *) echo "unexpected: $method $endpoint" >>"$STUB_OUT/unexpected"; exit 1 ;;
esac
EOF
cat >"$BIN/open" <<'EOF'
#!/usr/bin/env bash
echo "$1" >>"$STUB_OUT/opened"
EOF
cp "$BIN/open" "$BIN/xdg-open"
chmod +x "$BIN"/*

# --- Running the script --------------------------------------------------------
PASS=(STUB_AUTH STUB_NO_PROJECT STUB_NS_KIND STUB_VARS STUB_TOKEN_FAIL STUB_VAR_FAIL STUB_SCHEDULES
  STUB_RUN_STATUS)

fresh() {
  rm -rf "$OUT" "$W" "$T/remote.git"
  mkdir -p "$OUT"
  git init --quiet "$W"
  git init --quiet --bare "$T/remote.git"
  git -C "$W" symbolic-ref HEAD "refs/heads/${BRANCH:-main}"
  git -C "$W" remote add origin "$T/remote.git"
  git -C "$W" config "branch.${BRANCH:-main}.remote" origin
  git -C "$W" config "branch.${BRANCH:-main}.merge" "refs/heads/${BRANCH:-main}"
  if [[ -n "${EXISTING_CI+x}" ]]; then printf '%s\n' "$EXISTING_CI" >"$W/.gitlab-ci.yml"; fi
  if [[ -n "${STAGED:-}" ]]; then
    printf 'work in progress\n' >"$W/$STAGED"
    git -C "$W" add "$STAGED"
  fi
}
# run <stdin> [arguments...]
run() {
  local input="$1" name
  shift
  fresh
  local env=(PATH="$BIN:$PATH" HOME="$T" STUB_OUT="$OUT" STUB_FIXTURE="$FIXTURE" SETUP_POLL=0
    GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=tester@example.invalid
    GIT_COMMITTER_NAME=Tester GIT_COMMITTER_EMAIL=tester@example.invalid)
  for name in "${PASS[@]}"; do
    if [[ -n "${!name+x}" ]]; then env+=("$name=${!name}"); fi
  done
  (cd "$W" && printf '%s' "$input" | env -i "${env[@]}" bash "$SCRIPT" "$@" \
    >"$OUT/stdout" 2>"$OUT/stderr")
}
value() { jq -r .value "$OUT/var.$1"; }
masked() { jq -r .masked "$OUT/var.$1"; }
stored_anything() { compgen -G "$OUT/var.*" >/dev/null; }
refused() {
  local what="$1" input="$2"
  shift 2
  if run "$input" "$@"; then fail "$what: accepted"; fi
  grep -q '^setup: ' "$OUT/stderr" || fail "$what: no message"
  if stored_anything; then fail "$what: stored something"; fi
}
no_leaks() {
  local f
  for f in "$OUT/glab.args" "$OUT/stdout" "$OUT/stderr" "$W/.gitlab-ci.yml"; do
    [[ -e "$f" ]] || continue
    if grep -qF "$KEY" "$f"; then fail "model key in $f"; fi
    if grep -qF "glpat-" "$f"; then fail "GitLab token in $f"; fi
  done
}
# Answers: model choice, model value, Renovate, then what the case needs.
answers() { printf '%s\n' "$@"; }

# --- Constructs macOS's Bash 3.2 lacks --------------------------------------------
if grep -nE 'mapfile|readarray|declare -A|<<<|\$\{[A-Za-z_]+,,|wait -n' "$SCRIPT"; then
  fail "construct that macOS's Bash 3.2 lacks, or a here-string that writes a temp file"
fi
[[ "$RELEASE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no RELEASE=vX.Y.Z line in the script"
[[ -x "$SCRIPT" ]] || fail "script not executable"

# --- Group project, API key, no Renovate --------------------------------------------
run "$(answers 1 "$KEY" n)" || fail "normal run failed: $(cat "$OUT/stderr")"
[[ ! -e "$OUT/unexpected" ]] || fail "unexpected glab call: $(cat "$OUT/unexpected")"
[[ "$(jq -cS '{scopes, access_level, name}' "$OUT/token.request")" == '{"access_level":30,"name":"maintenance-agent","scopes":["api","write_repository"]}' ]] \
  || fail "token request: $(cat "$OUT/token.request")"
[[ "$(jq -r .expires_at "$OUT/token.request")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || fail "token request: no expiry date"
[[ "$(value MAINT_GITLAB_TOKEN)" == "glpat-created-token" && "$(masked MAINT_GITLAB_TOKEN)" == "true" ]] \
  || fail "MAINT_GITLAB_TOKEN not stored masked"
[[ "$(value ANTHROPIC_API_KEY)" == "$KEY" && "$(masked ANTHROPIC_API_KEY)" == "true" ]] \
  || fail "ANTHROPIC_API_KEY not stored masked"
[[ "$(value MAINT_GROUP)" == "acme" && "$(masked MAINT_GROUP)" == "false" ]] || fail "MAINT_GROUP"
[[ ! -e "$OUT/var.CLAUDE_CODE_OAUTH_TOKEN" ]] || fail "subscription token stored without asking"
[[ "$(cat "$OUT/var.MAINT_GITLAB_TOKEN.method")" == "POST" ]] || fail "new variable not created with POST"
grep -qxF "  - remote: 'https://raw.githubusercontent.com/thorsten/maintenance-agent/$RELEASE/gitlab/maintenance-agent.yml'" \
  "$W/.gitlab-ci.yml" || fail ".gitlab-ci.yml: no include of $RELEASE"
[[ "$(jq -cS . "$OUT/schedule.7")" == '{"active":true,"cron":"17 4 * * *","cron_timezone":"UTC","description":"Maintenance agent","ref":"main"}' ]] \
  || fail "agent schedule: $(cat "$OUT/schedule.7")"
[[ "$(jq -cS . "$OUT/schedule.7.variable")" == '{"key":"MAINT_TASK","value":"agent"}' ]] || fail "agent schedule variable"
[[ ! -e "$OUT/schedule.8" ]] || fail "Renovate schedule without a yes"
# Without a yes nothing is committed, pushed or started.
[[ -z "$(git -C "$W" rev-list --all 2>/dev/null)" ]] || fail "committed without a yes"
[[ ! -e "$OUT/played" ]] || fail "run started without a yes"
grep -qF 'glab variable update MAINT_MODE live' "$OUT/stderr" || fail "way to go live not shown"
grep -q 'expires on' "$OUT/stderr" || fail "expiry of the created token not named"
no_leaks

# --- Renovate as well, and the subscription token --------------------------------------
run "$(answers 2 "$KEY" y)" || fail "Renovate run failed: $(cat "$OUT/stderr")"
[[ "$(value CLAUDE_CODE_OAUTH_TOKEN)" == "$KEY" ]] || fail "subscription token"
[[ ! -e "$OUT/var.ANTHROPIC_API_KEY" ]] || fail "API key stored for a subscription"
[[ "$(jq -r '.description + " " + .cron' "$OUT/schedule.8")" == "Maintenance agent: Renovate 17 1 * * *" ]] \
  || fail "Renovate schedule: $(cat "$OUT/schedule.8")"
[[ "$(jq -r .value "$OUT/schedule.8.variable")" == "renovate" ]] || fail "Renovate schedule variable"
[[ -e "$OUT/schedule.7" ]] || fail "agent schedule missing next to Renovate"

# --- No group: the token is pasted -----------------------------------------------------
STUB_NS_KIND=user run "$(answers 1 "$KEY" n glpat-pasted-token)" || fail "user project: $(cat "$OUT/stderr")"
[[ ! -e "$OUT/token.request" ]] || fail "user project: group token requested"
[[ "$(value MAINT_GITLAB_TOKEN)" == "glpat-pasted-token" ]] || fail "user project: pasted token not stored"
[[ ! -e "$OUT/var.MAINT_GROUP" ]] || fail "user project: MAINT_GROUP set"
grep -qF 'https://gitlab.example/-/user_settings/personal_access_tokens?name=maintenance-agent&scopes=api,write_repository' \
  "$OUT/stderr" || fail "user project: page for a token not shown"
if grep -q 'expires on' "$OUT/stderr"; then fail "user project: expiry of a pasted token claimed"; fi
no_leaks
STUB_TOKEN_FAIL=1 run "$(answers 1 "$KEY" n glpat-pasted-token)" || fail "group token refused: $(cat "$OUT/stderr")"
[[ "$(value MAINT_GITLAB_TOKEN)" == "glpat-pasted-token" ]] || fail "group token refused: pasted token not stored"
STUB_NS_KIND=user refused "no token pasted" "$(answers 1 "$KEY" n '')"

# --- Existing variables ---------------------------------------------------------------
STUB_VARS='[{"key":"ANTHROPIC_API_KEY"}]' refused "existing variable, answer no" "$(answers 1 "$KEY" n n)"
[[ ! -e "$OUT/token.request" ]] || fail "existing variable, no: token created all the same"
STUB_VARS='[{"key":"ANTHROPIC_API_KEY"}]' run "$(answers 1 "$KEY" n y)" || fail "existing variable, yes"
[[ "$(cat "$OUT/var.ANTHROPIC_API_KEY.method")" == "PUT" ]] || fail "existing variable not updated with PUT"
STUB_VARS='[{"key":"MAINT_GROUP"}]' run "$(answers 1 "$KEY" n)" --yes || fail "--yes"
[[ "$(value MAINT_GROUP)" == "acme" ]] || fail "--yes: not stored"
STUB_VAR_FAIL=ANTHROPIC_API_KEY run "$(answers 1 "$KEY" n)" && fail "failing variable accepted"
grep -q "Stored so far: MAINT_GITLAB_TOKEN" "$OUT/stderr" || fail "failing variable: stored values not named"

# --- .gitlab-ci.yml that exists already ---------------------------------------------------
EXISTING_CI=$'stages: [test]\n\nlint:\n  script: [make lint]' run "$(answers 1 "$KEY" n)" || fail "existing CI file"
head -n 1 "$W/.gitlab-ci.yml" | grep -qx 'stages: \[test\]' || fail "existing CI file: content lost"
grep -q "maintenance-agent/$RELEASE/gitlab/maintenance-agent.yml" "$W/.gitlab-ci.yml" || fail "existing CI file: include not appended"
EXISTING_CI=$'include:\n  - local: other.yml' run "$(answers 1 "$KEY" n)" || fail "CI file with include"
[[ "$(cat "$W/.gitlab-ci.yml")" == $'include:\n  - local: other.yml' ]] || fail "CI file with include: changed"
grep -qF "  - remote: '" "$OUT/stderr" || fail "CI file with include: line to add not shown"
if grep -q 'start a first run' "$OUT/stderr"; then fail "CI file with include: first run offered"; fi

# --- Schedules that exist already ---------------------------------------------------------
STUB_SCHEDULES='[{"id": 5, "description": "Maintenance agent"}]' run "$(answers 1 "$KEY" n)" \
  || fail "existing schedule: $(cat "$OUT/stderr")"
[[ ! -e "$OUT/schedule.7" ]] || fail "existing schedule created again"

# --- First run: commit, push, play and wait, only after a yes -------------------------------
STAGED=wip.txt run "$(answers 1 "$KEY" n y)" || fail "first run: $(cat "$OUT/stderr")"
[[ "$(git -C "$W" log --format=%s main)" == "ci: add the maintenance agent" ]] || fail "first run: no commit"
[[ "$(git -C "$W" show --name-only --format= main)" == ".gitlab-ci.yml" ]] || fail "first run: commit holds more"
[[ "$(git -C "$W" diff --cached --name-only)" == "wip.txt" ]] || fail "first run: staged file not left staged"
[[ "$(git -C "$T/remote.git" rev-parse main)" == "$(git -C "$W" rev-parse main)" ]] || fail "first run: not pushed"
[[ -e "$OUT/played" ]] || fail "first run: schedule not played"
grep -qx 'https://gitlab.example/acme/app/-/pipelines/2' "$OUT/opened" || fail "first run: pipeline not opened"
if grep -q 'Commit and push' "$OUT/stderr"; then fail "first run: manual steps shown all the same"; fi
no_leaks
STUB_RUN_STATUS=failed run "$(answers 1 "$KEY" n y)" || fail "failed first run ends the setup with an error"
grep -q "ended with 'failed'" "$OUT/stderr" || fail "failed first run not reported"
run "$(answers 1 "$KEY" n n)" || fail "first run, answer no"
[[ -z "$(git -C "$W" rev-list --all)" ]] || fail "first run, no: committed"
grep -q 'Commit and push' "$OUT/stderr" || fail "first run, no: manual steps not shown"
BRANCH=feature run "$(answers 1 "$KEY" n)" || fail "other branch"
grep -q 'not on the default branch main' "$OUT/stderr" || fail "other branch: not named"
if grep -q 'start a first run' "$OUT/stderr"; then fail "other branch: first run offered"; fi

# --- Refusals before anything is created ------------------------------------------------
STUB_AUTH=1 refused "glab not logged in" "$(answers 1 "$KEY" n)"
STUB_NO_PROJECT=1 refused "no project" "$(answers 1 "$KEY" n)"
refused "bad choice" "$(answers 3 "$KEY" n)"
refused "empty model value" "$(answers 1 '' n)"
[[ ! -e "$OUT/token.request" ]] || fail "empty model value: token created"
refused "unknown argument" "$(answers 1 "$KEY" n)" --nonsense

echo "Setup GitLab test passed"
