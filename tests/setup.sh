#!/usr/bin/env bash
# Checks scripts/setup-github.sh with stubs for gh, curl, nc, open and xdg-open.
# Needs bash, git and jq. Creates no app and talks to no server.
# The ${{ }} of GitHub workflows and the test token are meant literally:
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

SCRIPT="$ROOT/scripts/setup-github.sh"
FIXTURE="$ROOT/tests/fixtures/setup/conversion.json"
RELEASE="$(sed -n 's/^RELEASE=//p' "$SCRIPT")"
BIN="$T/bin"
OUT="$T/out"     # what the stubs record
W="$T/work"      # the clone of the repo that runs the agent
TMPD="$T/tmp"    # TMPDIR of the script: has to be empty afterwards
KEY='sk-ant-test key $HOME "quoted" \back'
PEM="$(jq -r .pem "$FIXTURE")"
mkdir -p "$BIN"

# --- Stubs ---------------------------------------------------------------------
cat >"$BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_OUT/gh.args"
case "$1 $2" in
  "auth status") exit "${STUB_GH_AUTH:-0}" ;;
  "repo view")
    [[ -z "${STUB_NO_REPO:-}" ]] || exit 1
    case "$*" in
      *defaultBranchRef*) echo "${STUB_DEFAULT:-main}" ;;
      *) echo "${STUB_REPO:-acme/app}" ;;
    esac ;;
  "workflow run") ;;
  "run list") echo "4711 https://github.com/acme/app/actions/runs/4711" ;;
  "run watch") echo "watching the run"; exit "${STUB_WATCH:-0}" ;;
  "api user") echo "${STUB_USER:-acme}" ;;
  "api users/"*) echo "${STUB_OWNER_TYPE:-User}" ;;
  "variable list") printf '%s' "${STUB_VARS:-}" ;;
  "secret list") printf '%s' "${STUB_SECRETS:-}" ;;
  "variable set")
    prev=""
    for arg in "$@"; do
      if [[ "$prev" == "--body" ]]; then printf '%s' "$arg" >"$STUB_OUT/variable.$3"; fi
      prev="$arg"
    done ;;
  "secret set")
    [[ "$3" != "${STUB_SECRET_FAIL:-}" ]] || exit 1
    cat >"$STUB_OUT/secret.$3" ;;
  *) echo "unexpected gh call: $*" >>"$STUB_OUT/unexpected"; exit 1 ;;
esac
EOF
cat >"$BIN/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_OUT/curl.args"
if [[ -n "${STUB_CURL_FAIL:-}" ]]; then
  echo "curl: (22) The requested URL returned error: 422" >&2
  exit 22
fi
cat "$STUB_FIXTURE"
EOF
# nc: answers like a browser that GitHub redirected, taking state from the form the browser got.
cat >"$BIN/nc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$STUB_OUT/nc.args"
case "${STUB_NC:-ok}" in
  fail) exit 1 ;;
  silent) sleep 1; exit 0 ;;
esac
cat >"$STUB_OUT/nc.response"
for _ in $(seq 50); do [[ -s "$STUB_OUT/form.html" ]] && break; sleep 0.1; done
state="$(sed -n 's/.*[?&]state=\([A-Za-z0-9]*\).*/\1/p' "$STUB_OUT/form.html" | head -n 1)"
code=c0de42
case "${STUB_NC:-ok}" in
  wrongstate) state=0000 ;;
  badcode) code='../x' ;;
esac
printf 'GET /callback?code=%s&state=%s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n' "$code" "$state"
# A browser keeps the connection open: the script must not wait for nc to end.
sleep 5
EOF
cat >"$BIN/open" <<'EOF'
#!/usr/bin/env bash
if [[ -f "$1" ]]; then cp "$1" "$STUB_OUT/form.html"; echo "$1" >"$STUB_OUT/form.path"; else echo "$1" >>"$STUB_OUT/opened"; fi
EOF
cp "$BIN/open" "$BIN/xdg-open"
chmod +x "$BIN"/*

# --- Running the script --------------------------------------------------------
# Variables a case may set in front of the call, e.g. STUB_NC=fail run ...
PASS=(STUB_GH_AUTH STUB_NO_REPO STUB_REPO STUB_VARS STUB_SECRETS STUB_SECRET_FAIL STUB_CURL_FAIL
  STUB_NC SETUP_TIMEOUT STUB_USER STUB_OWNER_TYPE STUB_DEFAULT STUB_WATCH)

fresh() {
  rm -rf "$OUT" "$W" "$TMPD" "$T/remote.git"
  mkdir -p "$OUT" "$TMPD"
  git init --quiet "$W"
  # On main, with a remote to push to, as a clone of the repo would be.
  git init --quiet --bare "$T/remote.git"
  git -C "$W" symbolic-ref HEAD refs/heads/main
  git -C "$W" remote add origin "$T/remote.git"
  git -C "$W" config branch.main.remote origin
  git -C "$W" config branch.main.merge refs/heads/main
  if [[ -n "${STAGED:-}" ]]; then
    printf 'work in progress\n' >"$W/$STAGED"
    git -C "$W" add "$STAGED"
  fi
  if [[ -n "${EXISTING_WORKFLOW:-}" ]]; then
    mkdir -p "$W/.github/workflows"
    printf '%s\n' "$EXISTING_WORKFLOW" >"$W/.github/workflows/maintenance-agent.yml"
  fi
}
environment() {
  local name
  ENV=(PATH="$BIN:$PATH" HOME="$T" TMPDIR="$TMPD" STUB_OUT="$OUT" STUB_FIXTURE="$FIXTURE"
    GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=tester@example.invalid
    GIT_COMMITTER_NAME=Tester GIT_COMMITTER_EMAIL=tester@example.invalid)
  for name in "${PASS[@]}"; do
    if [[ -n "${!name+x}" ]]; then ENV+=("$name=${!name}"); fi
  done
}
# run <stdin> [arguments...]
run() {
  local input="$1"
  shift
  fresh
  environment
  (cd "$W" && printf '%s' "$input" | env -i "${ENV[@]}" bash "$SCRIPT" "$@" \
    >"$OUT/stdout" 2>"$OUT/stderr")
}
# run_paste <address with STATE in it> [arguments...]: nc fails (or does what PASTE_NC says), the
# address is typed in once the browser has the form, so that it can carry the state of this run.
run_paste() {
  local address="$1" pid state status=0
  shift
  fresh
  STUB_NC="${PASTE_NC:-fail}" environment
  rm -f "$T/in"
  mkfifo "$T/in"
  (cd "$W" && env -i "${ENV[@]}" bash "$SCRIPT" "$@" <"$T/in" >"$OUT/stdout" 2>"$OUT/stderr") &
  pid=$!
  exec 3>"$T/in"
  printf '1\n%s\n' "$KEY" >&3
  for _ in $(seq 100); do [[ -s "$OUT/form.html" ]] && break; sleep 0.1; done
  state="$(form_state)"
  printf '%s\n' "${address//STATE/$state}" >&3
  # FIRST_RUN: the answer to the question about the first run, once it is asked.
  if [[ -n "${FIRST_RUN:-}" ]]; then
    for _ in $(seq 100); do grep -q 'start a first run that' "$OUT/stderr" && break; sleep 0.1; done
    printf '%s\n' "$FIRST_RUN" >&3
  fi
  exec 3>&-
  wait "$pid" || status=$?
  return "$status"
}
form_state() { sed -n 's/.*[?&]state=\([A-Za-z0-9]*\).*/\1/p' "$OUT/form.html" | head -n 1; }
form_action() { sed -n 's/.*<form[^>]* action="\([^"]*\)".*/\1/p' "$OUT/form.html"; }
manifest() {
  sed -n 's/.*name="manifest" value="\([^"]*\)".*/\1/p' "$OUT/form.html" \
    | sed -e 's/&quot;/"/g' -e "s/&#39;/'/g" -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g'
}
stored_anything() { compgen -G "$OUT/variable.*" >/dev/null || compgen -G "$OUT/secret.*" >/dev/null; }
# refused <description> <stdin> [arguments...]: stops with a message and stores nothing.
refused() {
  local what="$1" input="$2"
  shift 2
  if run "$input" "$@"; then fail "$what: accepted"; fi
  grep -q '^setup: ' "$OUT/stderr" || fail "$what: no message"
  if stored_anything; then fail "$what: stored something"; fi
}
# no_leaks: neither the private key nor the model token outside the secrets.
no_leaks() {
  local f
  for f in "$OUT"/gh.args "$OUT"/curl.args "$OUT"/nc.args "$OUT"/stdout "$OUT"/stderr \
           "$W/.github/workflows/maintenance-agent.yml"; do
    [[ -e "$f" ]] || continue
    if grep -qF "MIIfaketestkey" "$f"; then fail "private key in $f"; fi
    if grep -qF "sk-ant-test" "$f"; then fail "model token in $f"; fi
    if grep -qF "client-secret-test" "$f"; then fail "client secret in $f"; fi
  done
  [[ -z "$(ls -A "$TMPD")" ]] || fail "files left in TMPDIR: $(ls -A "$TMPD")"
  if compgen -G "$T/maintenance-agent-setup.*" >/dev/null; then fail "setup directory left in HOME"; fi
}

# --- Bash 3.2 and secrets: constructs the script must not use --------------------
if grep -nE 'mapfile|readarray|declare -A|<<<|\$\{[A-Za-z_]+,,|wait -n' "$SCRIPT"; then
  fail "construct that macOS's Bash 3.2 lacks, or a here-string that writes a temp file"
fi
[[ "$RELEASE" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no RELEASE=vX.Y.Z line in the script"
[[ -x "$SCRIPT" ]] || fail "script not executable"

# --- Normal run with an API key --------------------------------------------------
run "$(printf '1\n%s\n' "$KEY")" || fail "normal run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/variable.MAINT_APP_CLIENT_ID")" == "Iv23litest" ]] || fail "client ID not stored"
[[ "$(cat "$OUT/secret.MAINT_APP_PRIVATE_KEY")" == "$PEM" ]] || fail "private key not stored as is"
[[ "$(cat "$OUT/secret.ANTHROPIC_API_KEY")" == "$KEY" ]] || fail "special characters: API key changed"
[[ ! -e "$OUT/secret.CLAUDE_CODE_OAUTH_TOKEN" ]] || fail "subscription token stored without asking"
[[ ! -e "$OUT/unexpected" ]] || fail "unexpected gh call: $(cat "$OUT/unexpected")"
# Every gh call names the target repo explicitly.
grep -E '^(variable|secret) (list|set)' "$OUT/gh.args" | grep -qv -- '--repo acme/app' \
  && fail "gh call without --repo acme/app"
# The form: posted to GitHub with a random state.
[[ "$(form_action)" =~ ^https://github\.com/settings/apps/new\?state=[0-9a-f]{32}$ ]] \
  || fail "form action: $(form_action)"
m="$(manifest)"
[[ "$(jq -r .name <<<"$m")" == "maintenance-agent-acme" ]] || fail "default app name"
[[ "$(jq -r .public <<<"$m")" == "false" ]] || fail "app not private"
[[ "$(jq -r .hook_attributes.active <<<"$m")" == "false" ]] || fail "webhook not off"
[[ "$(jq -r .url <<<"$m")" == "https://thorsten.github.io/maintenance-agent/" ]] || fail "url"
[[ "$(jq -cS .default_permissions <<<"$m")" == '{"actions":"read","checks":"read","contents":"write","issues":"write","pull_requests":"write","statuses":"read","workflows":"write"}' ]] \
  || fail "permissions: $(jq -cS .default_permissions <<<"$m")"
redirect="$(jq -r .redirect_url <<<"$m")"
[[ "$redirect" =~ ^http://127\.0\.0\.1:([0-9]+)/callback$ ]] || fail "redirect_url: $redirect"
port="${BASH_REMATCH[1]}"
[[ "$(cat "$OUT/nc.args")" == "-l 127.0.0.1 $port" ]] || fail "nc not on 127.0.0.1:$port: $(cat "$OUT/nc.args")"
head -n 1 "$OUT/nc.response" | grep -q '^HTTP/1.1 200 OK' || fail "no answer to the browser"
# The exchange.
grep -qx 'https://api.github.com/app-manifests/c0de42/conversions' "$OUT/curl.args" || fail "exchange URL"
grep -qx 'POST' "$OUT/curl.args" || fail "exchange not a POST"
# The workflow file and the installation page.
wf="$W/.github/workflows/maintenance-agent.yml"
grep -qF "uses: thorsten/maintenance-agent@$RELEASE" "$wf" || fail "workflow not pinned to $RELEASE"
grep -qF 'anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}' "$wf" || fail "workflow: model input"
# The mode comes from the variable MAINT_MODE: unset or unknown lists, only two values write.
grep -qF "list-only: \${{ vars.MAINT_MODE != 'dry-run' && vars.MAINT_MODE != 'live' }}" "$wf" \
  || fail "workflow: list-only does not follow MAINT_MODE"
grep -qF "dry-run: \${{ vars.MAINT_MODE == 'dry-run' }}" "$wf" || fail "workflow: dry-run does not follow MAINT_MODE"
[[ "$(grep -cE '^ *(list-only|dry-run):' "$wf")" == "2" ]] || fail "workflow: more than one way to set the mode"
[[ ! -e "$OUT/variable.MAINT_MODE" ]] || fail "MAINT_MODE set by the setup"
# Without a yes nothing is committed, pushed or started.
[[ -z "$(git -C "$W" rev-list --all 2>/dev/null)" ]] || fail "committed without a yes"
if grep -q '^workflow run\|^run ' "$OUT/gh.args"; then fail "run started without a yes"; fi
grep -qF 'gh variable set MAINT_MODE --repo acme/app --body live' "$OUT/stderr" || fail "way to go live not shown"
grep -qF 'app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}' "$wf" || fail "workflow: client ID"
grep -qx 'https://github.com/apps/maintenance-agent-acme/installations/new' "$OUT/opened" \
  || fail "installation page not opened"
no_leaks

# --- Subscription token, organisation, own name -----------------------------------
STUB_REPO=acme-org/app STUB_OWNER_TYPE=Organization \
  run "$(printf '2\ntok-123\n')" --org acme-org --name my-agent || fail "org run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.CLAUDE_CODE_OAUTH_TOKEN")" == "tok-123" ]] || fail "subscription token"
[[ ! -e "$OUT/secret.ANTHROPIC_API_KEY" ]] || fail "API key stored for a subscription"
grep -qF 'claude-code-oauth-token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' \
  "$W/.github/workflows/maintenance-agent.yml" || fail "workflow: subscription input"
[[ "$(form_action)" =~ ^https://github\.com/organizations/acme-org/settings/apps/new\?state= ]] \
  || fail "org form action: $(form_action)"
[[ "$(manifest | jq -r .name)" == "my-agent" ]] || fail "--name not in the manifest"

# --- Gateway with an API key: store its URL/model and reuse the action input -------------
run "$(printf '3\nhttps://litellm.example\nteam/model-id\n1\n%s\n' "$KEY")" \
  || fail "gateway API-key run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.ANTHROPIC_API_KEY")" == "$KEY" ]] || fail "gateway API key not stored"
[[ "$(cat "$OUT/variable.ANTHROPIC_BASE_URL")" == "https://litellm.example" ]] || fail "gateway URL not stored as a variable"
[[ "$(cat "$OUT/variable.ANTHROPIC_MODEL")" == "team/model-id" ]] || fail "gateway model not stored as a variable"
wf="$W/.github/workflows/maintenance-agent.yml"
grep -qF 'anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}' "$wf" || fail "gateway API key does not use the action input"
grep -qF 'ANTHROPIC_BASE_URL: ${{ vars.ANTHROPIC_BASE_URL }}' "$wf" || fail "gateway URL reference missing"
grep -qF 'ANTHROPIC_MODEL: ${{ vars.ANTHROPIC_MODEL }}' "$wf" || fail "gateway model reference missing"
if grep -qF 'ANTHROPIC_AUTH_TOKEN:' "$wf"; then fail "API-key gateway workflow has bearer auth"; fi
no_leaks

# --- Gateway with a bearer token: use env, not the API-key input --------------------
run "$(printf '3\nhttps://gateway.example\nprovider/model\n2\n%s\n' "$KEY")" \
  || fail "gateway bearer run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.ANTHROPIC_AUTH_TOKEN")" == "$KEY" ]] || fail "gateway bearer token not stored"
[[ ! -e "$OUT/secret.ANTHROPIC_API_KEY" ]] || fail "bearer gateway stored an API key"
wf="$W/.github/workflows/maintenance-agent.yml"
grep -qF 'ANTHROPIC_AUTH_TOKEN: ${{ secrets.ANTHROPIC_AUTH_TOKEN }}' "$wf" || fail "bearer token reference missing"
grep -qF 'ANTHROPIC_BASE_URL: ${{ vars.ANTHROPIC_BASE_URL }}' "$wf" || fail "bearer gateway URL reference missing"
grep -qF 'ANTHROPIC_MODEL: ${{ vars.ANTHROPIC_MODEL }}' "$wf" || fail "bearer gateway model reference missing"
if grep -qF 'anthropic-api-key:' "$wf"; then fail "bearer gateway workflow uses API-key input"; fi
no_leaks

# --- Gateway value overwrites are checked before the app is created -------------------
STUB_VARS=$'ANTHROPIC_BASE_URL\n' refused "gateway variable overwrite, answer no" \
  "$(printf '3\nhttps://gateway.example\nprovider/model\n1\n%s\nn\n' "$KEY")"
[[ ! -e "$OUT/form.html" ]] || fail "gateway overwrite refusal: app was created"
STUB_VARS=$'ANTHROPIC_BASE_URL\nANTHROPIC_MODEL\n' run \
  "$(printf '3\nhttps://new-gateway.example\nnew/model\n1\n%s\ny\n' "$KEY")" \
  || fail "gateway overwrite approval failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/variable.ANTHROPIC_BASE_URL")" == "https://new-gateway.example" ]] || fail "gateway URL not overwritten"
[[ "$(cat "$OUT/variable.ANTHROPIC_MODEL")" == "new/model" ]] || fail "gateway model not overwritten"

# --- Existing credential conflicts require manual resolution before setup continues -----
STUB_SECRETS=$'CLAUDE_CODE_OAUTH_TOKEN\n' refused "gateway credential conflict" \
  "$(printf '3\nhttps://gateway.example\nprovider/model\n1\n%s\n' "$KEY")"
grep -qF 'remove or resolve them manually' "$OUT/stderr" || fail "credential conflict guidance missing"
[[ ! -e "$OUT/form.html" ]] || fail "credential conflict: app was created"

# Long existing-name output with an early credential match must still detect conflicts.
large_existing=""
for ((i = 0; i < 2000; i++)); do large_existing+="FILLER_$i"$'\n'; done
large_existing+="CLAUDE_CODE_OAUTH_TOKEN"
STUB_SECRETS="$large_existing" refused "credential conflict in long list" \
  "$(printf '3\nhttps://gateway.example\nprovider/model\n1\n%s\n' "$KEY")"
grep -qF 'CLAUDE_CODE_OAUTH_TOKEN' "$OUT/stderr" || fail "large existing list: credential match was missed"

# --- Empty gateway answers stop before any mutation ------------------------------------
refused "empty gateway URL" "$(printf '3\n\n')"
refused "empty gateway model" "$(printf '3\nhttps://gateway.example\n\n')"
refused "empty gateway credential" "$(printf '3\nhttps://gateway.example\nprovider/model\n2\n\n')"

# --- Existing workflow is preserved and manual gateway changes are explained -------------
EXISTING_WORKFLOW='# preserved' run \
  "$(printf '3\nhttps://gateway.example\nprovider/model\n2\n%s\n' "$KEY")" \
  || fail "gateway with existing workflow failed"
[[ "$(cat "$W/.github/workflows/maintenance-agent.yml")" == '# preserved' ]] || fail "gateway setup changed existing workflow"
grep -qF 'add env references for ANTHROPIC_AUTH_TOKEN, ANTHROPIC_BASE_URL and ANTHROPIC_MODEL' "$OUT/stderr" \
  || fail "gateway manual workflow instructions missing"

# --- Long owner: the default name is cut to GitHub's 34 characters -----------------
STUB_REPO=a-very-long-organisation-name-xyz/app STUB_OWNER_TYPE=Organization run "$(printf '1\n%s\n' "$KEY")" \
  || fail "long owner failed: $(cat "$OUT/stderr")"
name="$(manifest | jq -r .name)"
(( ${#name} <= 34 )) || fail "long owner: name has ${#name} characters"
[[ "$name" == maintenance-agent-a-very-long-* && "$name" != *- ]] || fail "long owner: name $name"

# --- Paste instead of nc, with spaces around the address ---------------------------
run_paste '  http://127.0.0.1:1/callback?code=c0de42&state=STATE  ' \
  || fail "paste: run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.ANTHROPIC_API_KEY")" == "$KEY" ]] || fail "paste: key not stored"
grep -qx 'https://api.github.com/app-manifests/c0de42/conversions' "$OUT/curl.args" || fail "paste: code"
if run_paste 'http://127.0.0.1:1/callback?code=c0de42&state=0000'; then fail "paste: wrong state accepted"; fi
if stored_anything; then fail "paste: wrong state stored something"; fi

# --- First run: commit, push, start and watch, only after a yes ----------------------------
# A file the user has staged stays out of the commit.
STAGED=wip.txt FIRST_RUN=y run_paste 'http://127.0.0.1:1/callback?code=c0de42&state=STATE' \
  || fail "first run: $(cat "$OUT/stderr")"
[[ "$(git -C "$W" log --format=%s main)" == "ci: add the maintenance agent" ]] || fail "first run: no commit"
[[ "$(git -C "$W" show --name-only --format= main)" == ".github/workflows/maintenance-agent.yml" ]] \
  || fail "first run: commit holds more than the workflow file"
[[ "$(git -C "$W" diff --cached --name-only)" == "wip.txt" ]] || fail "first run: staged file not left staged"
[[ "$(git -C "$T/remote.git" rev-parse main)" == "$(git -C "$W" rev-parse main)" ]] || fail "first run: not pushed"
grep -qx 'workflow run maintenance-agent.yml --repo acme/app' "$OUT/gh.args" || fail "first run: not started"
grep -qx 'run watch 4711 --repo acme/app --exit-status' "$OUT/gh.args" || fail "first run: not watched"
grep -qx 'https://github.com/acme/app/actions/runs/4711' "$OUT/opened" || fail "first run: page not opened"
if grep -q 'Commit and push' "$OUT/stderr"; then fail "first run: manual steps shown all the same"; fi
no_leaks
FIRST_RUN=n run_paste 'http://127.0.0.1:1/callback?code=c0de42&state=STATE' || fail "answer no failed"
[[ -z "$(git -C "$W" rev-list --all)" ]] || fail "answer no: committed"
if grep -q '^workflow run' "$OUT/gh.args"; then fail "answer no: run started"; fi
grep -q 'Commit and push' "$OUT/stderr" || fail "answer no: manual steps not shown"
# A failed run is reported, the setup itself is done.
STUB_WATCH=1 FIRST_RUN=y run_paste 'http://127.0.0.1:1/callback?code=c0de42&state=STATE' \
  || fail "failed first run ends the setup with an error"
grep -q 'first run failed' "$OUT/stderr" || fail "failed first run not reported"
# Not on the default branch: no question, nothing committed.
STUB_DEFAULT=trunk run "$(printf '1\n%s\n' "$KEY")" || fail "other default branch failed"
if grep -q 'start a first run that' "$OUT/stderr"; then fail "other default branch: asked all the same"; fi
grep -q 'not on the default branch trunk' "$OUT/stderr" || fail "other default branch: not named"
[[ -z "$(git -C "$W" rev-list --all)" ]] || fail "other default branch: committed"

# --- The app belongs to the account that owns the repo ------------------------------
# A repo of an organisation, without --org: the app is created there, or it could not be
# installed on the repo.
STUB_REPO=acme-org/app STUB_OWNER_TYPE=Organization run "$(printf '1\n%s\n' "$KEY")" \
  || fail "org repo without --org failed: $(cat "$OUT/stderr")"
[[ "$(form_action)" =~ ^https://github\.com/organizations/acme-org/settings/apps/new\? ]] \
  || fail "org repo without --org: app not created in the organisation: $(form_action)"
STUB_REPO=Acme-Org/app STUB_OWNER_TYPE=Organization run "$(printf '1\n%s\n' "$KEY")" --org acme-org \
  || fail "--org in another case refused"
STUB_REPO=acme-org/app STUB_OWNER_TYPE=Organization \
  refused "--org of another organisation" "$(printf '1\n%s\n' "$KEY")" --org other-org
[[ ! -e "$OUT/form.html" ]] || fail "--org of another organisation: browser opened"
refused "--org for a user's repo" "$(printf '1\n%s\n' "$KEY")" --org acme-org
STUB_REPO=someone-else/app refused "repo of another user" "$(printf '1\n%s\n' "$KEY")"
[[ ! -e "$OUT/form.html" ]] || fail "repo of another user: browser opened"

# --- The browser gets the form from HOME, and the path is shown --------------------------
run "$(printf '1\n%s\n' "$KEY")" || fail "form path run failed"
[[ "$(cat "$OUT/form.path")" == "$T"/maintenance-agent-setup.*/form.html ]] \
  || fail "form not below HOME: $(cat "$OUT/form.path")"
grep -qF "file://$(cat "$OUT/form.path")" "$OUT/stderr" || fail "path of the form not shown"

# --- nc listens, but the redirect never reaches it: the pasted address works all the same -----
PASTE_NC=silent run_paste 'http://127.0.0.1:1/callback?code=c0de42&state=STATE' \
  || fail "paste while nc listens: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.ANTHROPIC_API_KEY")" == "$KEY" ]] || fail "paste while nc listens: key"

# --- Refusals before anything is created --------------------------------------------
refused "bad name" "1\nx\n" --name 'x;rm'
[[ ! -e "$OUT/gh.args" ]] || fail "bad name: gh called"
refused "name too long" "1\nx\n" --name 'abcdefghijabcdefghijabcdefghijabcde'
refused "bad org" "1\nx\n" --org 'bad org'
refused "unknown argument" "1\nx\n" --nonsense
STUB_GH_AUTH=1 refused "gh not logged in" "$(printf '1\n%s\n' "$KEY")"
STUB_NO_REPO=1 refused "no repo" "$(printf '1\n%s\n' "$KEY")"
[[ ! -e "$OUT/form.html" ]] || fail "no repo: browser opened"
refused "bad choice" "$(printf '3\n%s\n' "$KEY")"
refused "empty token" "$(printf '1\n\n')"

# --- Existing values ----------------------------------------------------------------
STUB_SECRETS=$'ANTHROPIC_API_KEY\n' refused "existing secret, answer no" "$(printf '1\n%s\nn\n' "$KEY")"
[[ ! -e "$OUT/form.html" ]] || fail "existing secret: app created after a no"
STUB_SECRETS=$'ANTHROPIC_API_KEY\n' run "$(printf '1\n%s\ny\n' "$KEY")" || fail "existing secret, answer yes"
[[ -e "$OUT/secret.ANTHROPIC_API_KEY" ]] || fail "existing secret, yes: not stored"
STUB_VARS=$'MAINT_APP_CLIENT_ID\n' run "$(printf '1\n%s\n' "$KEY")" --yes || fail "existing variable, --yes"
[[ -e "$OUT/variable.MAINT_APP_CLIENT_ID" ]] || fail "--yes: variable not stored"
EXISTING_WORKFLOW='# mine' run "$(printf '1\n%s\n' "$KEY")" || fail "existing workflow file"
[[ "$(cat "$W/.github/workflows/maintenance-agent.yml")" == "# mine" ]] || fail "existing workflow file changed"
if grep -q 'start a first run that' "$OUT/stderr"; then fail "existing workflow file: first run offered"; fi

# --- Answers that do not belong to this setup ------------------------------------------
STUB_NC=wrongstate refused "wrong state" "$(printf '1\n%s\n' "$KEY")"
[[ ! -e "$OUT/curl.args" ]] || fail "wrong state: code exchanged"
STUB_NC=badcode refused "bad code" "$(printf '1\n%s\n' "$KEY")"
[[ ! -e "$OUT/curl.args" ]] || fail "bad code: exchanged"
STUB_NC=silent SETUP_TIMEOUT=2 refused "no redirect" "$(printf '1\n%s\n' "$KEY")"
grep -q "no answer from GitHub" "$OUT/stderr" || fail "timeout not named"
no_leaks

# --- Failures after the app exists ------------------------------------------------------
STUB_CURL_FAIL=1 refused "exchange fails" "$(printf '1\n%s\n' "$KEY")"
grep -qF "https://github.com/settings/apps" "$OUT/stderr" || fail "exchange fails: app page not named"
STUB_CURL_FAIL=1 STUB_REPO=acme-org/app STUB_OWNER_TYPE=Organization \
  refused "exchange fails, org" "$(printf '1\n%s\n' "$KEY")" --org acme-org
grep -qF "https://github.com/organizations/acme-org/settings/apps" "$OUT/stderr" \
  || fail "exchange fails, org: app page not named"
if STUB_SECRET_FAIL=MAINT_APP_PRIVATE_KEY run "$(printf '1\n%s\n' "$KEY")"; then
  fail "failing secret accepted"
fi
grep -q "MAINT_APP_CLIENT_ID" "$OUT/stderr" || fail "failing secret: stored values not named"
grep -qF "https://github.com/settings/apps/maintenance-agent-acme" "$OUT/stderr" \
  || fail "failing secret: page for a new key not named"
no_leaks

echo "Setup test passed"
