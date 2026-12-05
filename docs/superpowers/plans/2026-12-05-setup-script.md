# Setup Script Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `scripts/setup-github.sh` creates the GitHub App from a manifest, stores its values and the model access in the repo that runs the agent, writes the workflow file and opens the installation page.

**Architecture:** One interactive Bash script, fetched by users with `gh` from a release tag. It posts an app manifest through a local HTML form, catches GitHub's redirect with a one-shot `nc` listener on `127.0.0.1` (fallback: paste the address), exchanges the code with `curl`, stores the values with `gh`. A stub-based Bash test covers it; `scripts/release.sh` keeps its pinned release and the documented download command current.

**Tech Stack:** Bash (compatible with macOS's Bash 3.2), `gh`, `git`, `jq`, `curl`, optional `nc`.

**Spec:** `docs/superpowers/specs/2026-12-05-setup-script-design.md`

## Global Constraints

- Conventions of AGENTS.md: `set -euo pipefail`, `[[ ]]`, `local` for function variables, variables quoted, JSON only through `jq`, English text, logs and prompts on stderr.
- The script must run under Bash 3.2 (macOS default `/bin/bash`): no `mapfile`/`readarray`, no `declare -A`, no `${var,,}`, no `wait -n`, no here-strings (`<<<`). Here-strings also write temp files in old Bash, so they are banned for secrets anyway.
- Secrets (private key, model token, conversion response) live in shell variables only and reach `gh secret set` and `jq` through pipes: never in a file, on a command line or in output.
- The listener binds to `127.0.0.1` only. `state` is 16 random bytes from `/dev/urandom` as hex and is checked.
- The script commits and pushes nothing. It changes nothing on GitHub besides creating the app and setting `MAINT_APP_CLIENT_ID`, `MAINT_APP_PRIVATE_KEY` and `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN` of the target repo.
- App names: `^[A-Za-z0-9][A-Za-z0-9-]*$`, at most 34 characters (GitHub's limit). Default `maintenance-agent-<owner>`, cut to 34 characters without a trailing dash.
- Manifest permissions: `contents`, `pull_requests`, `issues`, `workflows` on `write`; `actions`, `checks`, `statuses` on `read`. `public: false`, webhook `active: false`, `url` and webhook URL `https://thorsten.github.io/maintenance-agent/`.
- Wait for GitHub's redirect at most 600 seconds (`SETUP_TIMEOUT` overrides it, for the test).
- Commit messages: commitlint conventional, header and body lines at most 100 characters, trailer `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. The repo has no git identity in this environment: commit with `git -c user.name="Thorsten Rinne" -c user.email="thorsten@phpmyfaq.de" commit …`. Never `--no-verify`.
- Do not push. The docs (Task 2) name `?ref=v<VERSION>` of the current release, which does not contain the script yet; they may only reach `main` on GitHub together with the next release, which raises the ref (Task 3). Say so in the result.
- Never write files with `sed -i` on tracked scripts: it drops the executable bit on this filesystem. Use `cat "$tmp" >"$file"` or the Edit tool.

**Deviation from the spec, to confirm with the maintainer at review:** the generated workflow file carries `list-only: true` with a comment to remove it after the first check, so that the first scheduled run cannot cost money by surprise. The spec only said to print that step.

## Review Focus

1. A model token with spaces, `$`, quotes or backslashes must arrive in the secret byte for byte. Pinned in Task 1, case "special characters".
2. An org or user name long enough that the default app name exceeds 34 characters must be cut, not refused by GitHub later. Pinned in Task 1, case "long owner".
3. A redirect or pasted address whose `code` holds anything but letters and digits (path tricks like `../`) must not reach the URL of the exchange. Pinned in Task 1, case "bad code".
4. A pasted address with spaces around it (copied from a browser) must work. Pinned in Task 1, case "paste".
5. A run in a directory that is not a clone of a GitHub repo must stop before the browser opens. Pinned in Task 1, case "no repo".

## File structure

- Create `scripts/setup-github.sh`: the script. One file, as users download one file.
- Create `tests/setup.sh`: stub-based test.
- Create `tests/fixtures/setup/conversion.json`: sample answer of `POST /app-manifests/{code}/conversions`, written after GitHub's documentation.
- Modify `.github/workflows/ci.yml`, `AGENTS.md`: run and document the test (Task 1).
- Modify `README.md`, `site/index.html`, `site/style.css`, `docs/known-limitations.md`: docs (Task 2).
- Modify `scripts/release.sh`, `tests/release.sh`, `tests/site.sh`: keep the pinned release current (Task 3).

---

### Task 1: The setup script and its test

**Files:**
- Create: `scripts/setup-github.sh` (mode 755)
- Create: `tests/setup.sh`
- Create: `tests/fixtures/setup/conversion.json`
- Modify: `.github/workflows/ci.yml` (after the step "Site test")
- Modify: `AGENTS.md` (section "Checks")

**Interfaces:**
- Consumes: nothing from other tasks.
- Produces: the line `RELEASE=v<x.y.z>` (exactly this form, at the start of a line) in `scripts/setup-github.sh`, which Task 3 raises; the command name `scripts/setup-github.sh` that Task 2 documents.

- [ ] **Step 1: Write the fixture**

`tests/fixtures/setup/conversion.json`:

```json
{
  "id": 1234567,
  "slug": "maintenance-agent-acme",
  "node_id": "A_kwDOtest",
  "client_id": "Iv23litest",
  "owner": { "login": "acme", "id": 42, "type": "User" },
  "name": "maintenance-agent-acme",
  "description": null,
  "external_url": "https://thorsten.github.io/maintenance-agent/",
  "html_url": "https://github.com/apps/maintenance-agent-acme",
  "created_at": "2026-12-05T10:00:00Z",
  "updated_at": "2026-12-05T10:00:00Z",
  "permissions": { "contents": "write", "pull_requests": "write", "issues": "write", "workflows": "write", "actions": "read", "checks": "read", "statuses": "read", "metadata": "read" },
  "events": [],
  "client_secret": "client-secret-test",
  "webhook_secret": null,
  "pem": "-----BEGIN RSA PRIVATE KEY-----\nMIIfaketestkey\nline2\n-----END RSA PRIVATE KEY-----\n"
}
```

- [ ] **Step 2: Write the failing test**

`tests/setup.sh`:

```bash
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
  "repo view") [[ -z "${STUB_NO_REPO:-}" ]] || exit 1; echo "${STUB_REPO:-acme/app}" ;;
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
if [[ -f "$1" ]]; then cp "$1" "$STUB_OUT/form.html"; else echo "$1" >>"$STUB_OUT/opened"; fi
EOF
cp "$BIN/open" "$BIN/xdg-open"
chmod +x "$BIN"/*

# --- Running the script --------------------------------------------------------
# Variables a case may set in front of the call, e.g. STUB_NC=fail run ...
PASS=(STUB_GH_AUTH STUB_NO_REPO STUB_REPO STUB_VARS STUB_SECRETS STUB_SECRET_FAIL STUB_CURL_FAIL
  STUB_NC SETUP_TIMEOUT)

fresh() {
  rm -rf "$OUT" "$W" "$TMPD"
  mkdir -p "$OUT" "$TMPD"
  git init --quiet "$W"
  if [[ -n "${EXISTING_WORKFLOW:-}" ]]; then
    mkdir -p "$W/.github/workflows"
    printf '%s\n' "$EXISTING_WORKFLOW" >"$W/.github/workflows/maintenance-agent.yml"
  fi
}
environment() {
  local name
  ENV=(PATH="$BIN:$PATH" HOME="$T" TMPDIR="$TMPD" STUB_OUT="$OUT" STUB_FIXTURE="$FIXTURE")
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
# run_paste <address with STATE in it> [arguments...]: nc fails, the address is typed in once the
# browser has the form, so that it can carry the state of this run.
run_paste() {
  local address="$1" pid state status=0
  shift
  fresh
  STUB_NC=fail environment
  rm -f "$T/in"
  mkfifo "$T/in"
  (cd "$W" && env -i "${ENV[@]}" bash "$SCRIPT" "$@" <"$T/in" >"$OUT/stdout" 2>"$OUT/stderr") &
  pid=$!
  exec 3>"$T/in"
  printf '1\n%s\n' "$KEY" >&3
  for _ in $(seq 100); do [[ -s "$OUT/form.html" ]] && break; sleep 0.1; done
  state="$(form_state)"
  printf '%s\n' "${address//STATE/$state}" >&3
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
grep -qF 'list-only: true' "$wf" || fail "workflow: first run not list-only"
grep -qF 'app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}' "$wf" || fail "workflow: client ID"
grep -qx 'https://github.com/apps/maintenance-agent-acme/installations/new' "$OUT/opened" \
  || fail "installation page not opened"
no_leaks

# --- Subscription token, organisation, own name -----------------------------------
run "$(printf '2\ntok-123\n')" --org acme-org --name my-agent || fail "org run failed: $(cat "$OUT/stderr")"
[[ "$(cat "$OUT/secret.CLAUDE_CODE_OAUTH_TOKEN")" == "tok-123" ]] || fail "subscription token"
[[ ! -e "$OUT/secret.ANTHROPIC_API_KEY" ]] || fail "API key stored for a subscription"
grep -qF 'claude-code-oauth-token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' \
  "$W/.github/workflows/maintenance-agent.yml" || fail "workflow: subscription input"
[[ "$(form_action)" =~ ^https://github\.com/organizations/acme-org/settings/apps/new\?state= ]] \
  || fail "org form action: $(form_action)"
[[ "$(manifest | jq -r .name)" == "my-agent" ]] || fail "--name not in the manifest"

# --- Long owner: the default name is cut to GitHub's 34 characters -----------------
STUB_REPO=a-very-long-organisation-name-xyz/app run "$(printf '1\n%s\n' "$KEY")" \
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
STUB_CURL_FAIL=1 refused "exchange fails, org" "$(printf '1\n%s\n' "$KEY")" --org acme-org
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
```

- [ ] **Step 3: Run the test to see it fail**

Run: `bash tests/setup.sh`
Expected: FAIL, `sed: can't read …/scripts/setup-github.sh` or `no RELEASE=vX.Y.Z line in the script`.

- [ ] **Step 4: Write the script**

`scripts/setup-github.sh` (set `RELEASE` to `v` plus the content of `VERSION`; at the time of writing `v0.7.0`):

```bash
#!/usr/bin/env bash
# Sets up the Maintenance Agent GitHub Action for the repo in the current directory: creates a
# GitHub App from a manifest, stores its client ID and private key and the model access as a
# variable and secrets of the repo, writes the workflow file and opens the page that installs
# the app. It commits and pushes nothing.
#
# Usage: bash setup-github.sh [--org NAME] [--name APP-NAME] [--yes]
#   --org NAME       create the app under this organisation instead of your personal account
#   --name APP-NAME  name of the app, unique on all of GitHub; default maintenance-agent-<owner>
#   --yes            overwrite an existing variable or secret without asking
#
# Needs gh (logged in), git, jq and curl. Without nc you paste an address from the browser.
set -euo pipefail

# The release this script belongs to: the workflow file uses the action of this release.
# scripts/release.sh raises it.
RELEASE=v0.7.0
SITE=https://thorsten.github.io/maintenance-agent/
# Seconds to wait for GitHub's redirect.
TIMEOUT="${SETUP_TIMEOUT:-600}"

die() { echo "setup: $*" >&2; exit 1; }
say() { echo "$*" >&2; }

# --- Arguments ---------------------------------------------------------------
org=""
name=""
yes=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --org) [[ $# -ge 2 ]] || die "--org needs a name"; org="$2"; shift 2 ;;
    --name) [[ $# -ge 2 ]] || die "--name needs a name"; name="$2"; shift 2 ;;
    --yes) yes=1; shift ;;
    -h|--help) sed -n '2,12s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument '$1'" ;;
  esac
done
valid='^[A-Za-z0-9][A-Za-z0-9-]*$'
if [[ -n "$org" && ! "$org" =~ $valid ]]; then die "--org: '$org' is not a GitHub account name"; fi
if [[ -n "$name" && ! "$name" =~ $valid ]]; then die "--name: letters, digits and dashes only"; fi
if [[ ${#name} -gt 34 ]]; then die "--name: at most 34 characters, GitHub's limit for app names"; fi

# --- Checks ------------------------------------------------------------------
for cmd in gh git jq curl; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is needed but not installed"
done
gh auth status >/dev/null 2>&1 || die "gh is not logged in: run 'gh auth login' first"
repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || die "this directory is not a clone of a GitHub repo"
[[ "$repo" == */* ]] || die "gh names no repo for this directory"
top="$(git rev-parse --show-toplevel 2>/dev/null)" || die "this directory is not a git repo"
owner="${org:-${repo%%/*}}"
if [[ -z "$name" ]]; then
  name="maintenance-agent-$owner"
  name="${name:0:34}"
  name="${name%-}"
fi
if [[ -n "$org" ]]; then
  apps_page="https://github.com/organizations/$org/settings/apps"
  new_app="https://github.com/organizations/$org/settings/apps/new"
else
  apps_page="https://github.com/settings/apps"
  new_app="https://github.com/settings/apps/new"
fi

# --- Model access, asked before anything is created ----------------------------
say "Model access for the agent:"
say "  1) Anthropic API key (sk-ant-...)"
say "  2) Token of a Claude Pro or Max subscription, from 'claude setup-token'"
read -r -p "Choose 1 or 2: " choice || die "no answer"
case "$choice" in
  1) model_secret=ANTHROPIC_API_KEY; model_input=anthropic-api-key ;;
  2) model_secret=CLAUDE_CODE_OAUTH_TOKEN; model_input=claude-code-oauth-token ;;
  *) die "answer 1 or 2" ;;
esac
model_value=""
read -r -s -p "Value of $model_secret (not shown): " model_value || true
say ""
[[ -n "$model_value" ]] || die "$model_secret is empty"

# --- Existing values -----------------------------------------------------------
existing="$({
  gh variable list --repo "$repo" --json name --jq '.[].name'
  gh secret list --repo "$repo" --json name --jq '.[].name'
} 2>/dev/null)" || die "cannot read the variables and secrets of $repo: you need admin rights there"
taken=""
for wanted in MAINT_APP_CLIENT_ID MAINT_APP_PRIVATE_KEY "$model_secret"; do
  if printf '%s\n' "$existing" | grep -qx "$wanted"; then taken="$taken $wanted"; fi
done
if [[ -n "$taken" && "$yes" == "0" ]]; then
  answer=""
  read -r -p "$repo has$taken already. Overwrite? [y/N] " answer || true
  [[ "$answer" == [yY] ]] || die "stopped, nothing was created"
fi

# --- Manifest and form -----------------------------------------------------------
state="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
port=$((49152 + RANDOM % 16384))
dir="$(mktemp -d)"
chmod 700 "$dir"
listener_pid=""
cleanup() {
  if [[ -n "$listener_pid" ]]; then kill "$listener_pid" 2>/dev/null || true; fi
  rm -rf "$dir"
}
trap cleanup EXIT

manifest="$(jq -nc --arg name "$name" --arg url "$SITE" \
  --arg redirect "http://127.0.0.1:$port/callback" '{
    name: $name, url: $url, public: false,
    hook_attributes: {url: $url, active: false},
    redirect_url: $redirect,
    default_permissions: {contents: "write", pull_requests: "write", issues: "write",
      workflows: "write", actions: "read", checks: "read", statuses: "read"}
  }')"
html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
    -e 's/"/\&quot;/g' -e "s/'/\&#39;/g"
}
cat >"$dir/form.html" <<EOF
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Create the GitHub App</title></head>
<body>
<form id="create" method="post" action="$new_app?state=$state">
<input type="hidden" name="manifest" value="$(html_escape "$manifest")">
<p>Sending the manifest of the Maintenance Agent app to GitHub. If nothing happens, press the button.</p>
<button type="submit">Create the GitHub App on GitHub</button>
</form>
<script>document.getElementById("create").submit();</script>
</body></html>
EOF

page='<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Maintenance Agent</title></head><body><p>Done. Go back to the terminal.</p></body></html>'
printf 'HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
  "${#page}" "$page" >"$dir/response"
: >"$dir/request"

open_url() {
  if [[ "$(uname)" == "Darwin" ]] && command -v open >/dev/null 2>&1; then
    open "$1" || say "Open in a browser: $1"
  elif command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$1" >/dev/null 2>&1 || say "Open in a browser: $1"
  else
    say "Open in a browser: $1"
  fi
}

# --- Listener: one connection after the other until GitHub's redirect arrives --------
# Each connection gets the "Done" page. A connection without the redirect (a browser's
# preconnect) starts the next nc. nc ending with an error means it cannot listen here.
listen() {
  local nc_pid=""
  trap 'if [[ -n "$nc_pid" ]]; then kill "$nc_pid" 2>/dev/null; fi; exit 0' TERM
  while :; do
    nc -l 127.0.0.1 "$port" <"$dir/response" >>"$dir/request" 2>/dev/null &
    nc_pid=$!
    wait "$nc_pid" || exit 1
  done
}
if command -v nc >/dev/null 2>&1; then
  listen &
  listener_pid=$!
else
  say "nc is not installed. After 'Create GitHub App' the browser shows an error page:"
  say "copy its address, it holds the code for this setup."
fi

say ""
say "The browser opens GitHub's page for the new app '$name'. Press 'Create GitHub App' there."
open_url "$dir/form.html"

request_line() { grep -m 1 -E '^GET /callback\?' "$dir/request" 2>/dev/null || true; }
line=""
waited=0
while [[ -n "$listener_pid" ]]; do
  line="$(request_line)"
  if [[ -n "$line" ]]; then break; fi
  if ! kill -0 "$listener_pid" 2>/dev/null; then
    line="$(request_line)"
    listener_pid=""
    if [[ -z "$line" ]]; then
      say "nc cannot listen on 127.0.0.1:$port. After 'Create GitHub App' the browser shows an"
      say "error page: copy its address, it holds the code for this setup."
    fi
    break
  fi
  if [[ "$waited" -ge "$TIMEOUT" ]]; then
    die "no answer from GitHub within $TIMEOUT seconds. If the app was created all the same, delete it under $apps_page and start again"
  fi
  sleep 1
  waited=$((waited + 1))
done
if [[ -z "$line" ]]; then
  read -r -p "Address from the browser's address bar: " line || die "no address"
fi

re_code='[?&]code=([A-Za-z0-9]+)([&[:space:]]|$)'
re_state='[?&]state=([A-Za-z0-9]+)([&[:space:]]|$)'
code=""
got_state=""
if [[ "$line" =~ $re_code ]]; then code="${BASH_REMATCH[1]}"; fi
if [[ "$line" =~ $re_state ]]; then got_state="${BASH_REMATCH[1]}"; fi
[[ "$got_state" == "$state" ]] || die "the answer does not belong to this setup (state differs), nothing was stored. Delete the app under $apps_page if it was created"
[[ -n "$code" ]] || die "the answer holds no valid code, nothing was stored. Delete the app under $apps_page if it was created"

# --- Exchange and store -------------------------------------------------------------
app="$(curl -fsS -X POST -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/app-manifests/$code/conversions")" \
  || die "GitHub did not hand out the values of the app (the code works once, for one hour). The app exists: delete it under $apps_page and start again"
client_id="$(printf '%s' "$app" | jq -r '.client_id // empty')"
slug="$(printf '%s' "$app" | jq -r '.slug // empty')"
pem="$(printf '%s' "$app" | jq -r '.pem // empty')"
app=""
[[ -n "$client_id" && -n "$slug" && -n "$pem" ]] \
  || die "GitHub's answer lacks client_id, slug or pem: delete the app under $apps_page and start again"

stored=""
store_failed() {
  die "storing $1 in $repo failed. Stored so far:${stored:- nothing}. If MAINT_APP_PRIVATE_KEY is missing, generate a new private key under $apps_page/$slug and store it by hand"
}
gh variable set MAINT_APP_CLIENT_ID --repo "$repo" --body "$client_id" >/dev/null \
  || store_failed MAINT_APP_CLIENT_ID
stored="$stored MAINT_APP_CLIENT_ID"
printf '%s\n' "$pem" | gh secret set MAINT_APP_PRIVATE_KEY --repo "$repo" >/dev/null \
  || store_failed MAINT_APP_PRIVATE_KEY
stored="$stored MAINT_APP_PRIVATE_KEY"
pem=""
printf '%s' "$model_value" | gh secret set "$model_secret" --repo "$repo" >/dev/null \
  || store_failed "$model_secret"
stored="$stored $model_secret"
model_value=""
say "Stored in $repo:$stored"

# --- Workflow file ------------------------------------------------------------------
workflow="$top/.github/workflows/maintenance-agent.yml"
if [[ -e "$workflow" ]]; then
  say "Left $workflow as it is: check that it passes $model_input."
else
  mkdir -p "$top/.github/workflows"
  cat >"$workflow" <<EOF
name: Maintenance agent

on:
  schedule:
    # A few hours after Renovate or Dependabot, so the CI of the update PRs has finished.
    - cron: '17 4 * * *'
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: maintenance-agent
  cancel-in-progress: false

jobs:
  agent:
    runs-on: ubuntu-latest
    # The app token is valid for one hour; the run has to finish before that.
    timeout-minutes: 55
    steps:
      - uses: thorsten/maintenance-agent@$RELEASE
        with:
          app-client-id: \${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: \${{ secrets.MAINT_APP_PRIVATE_KEY }}
          $model_input: \${{ secrets.$model_secret }}
          # First check: lists the pull requests it would process, starts no agent, costs
          # nothing. Remove this line once the list looks right.
          list-only: true
EOF
  say "Wrote $workflow."
fi

# --- Installation --------------------------------------------------------------------
say ""
say "Last step in the browser: install the app and choose the repos the agent may work on."
open_url "https://github.com/apps/$slug/installations/new"
say ""
say "Then:"
say "  1. Commit and push .github/workflows/maintenance-agent.yml."
say "  2. Start the workflow 'Maintenance agent' by hand (Actions tab) and check the list."
say "  3. Remove 'list-only: true' from the workflow; from then on it runs every night."
```

Make it executable: `chmod 755 scripts/setup-github.sh`.

- [ ] **Step 5: Run the test**

Run: `bash tests/setup.sh`
Expected: `Setup test passed`. If a case fails, fix the script, not the case, unless the case contradicts the spec.

- [ ] **Step 6: Wire it into CI and AGENTS.md**

In `.github/workflows/ci.yml`, after the step "Site test":

```yaml

      - name: Setup test
        run: bash tests/setup.sh
```

In `AGENTS.md`, section "Checks", after the line of `tests/site.sh`:

```
bash tests/setup.sh                                  # must end with "Setup test passed"
```

and after "Every behaviour change in `scripts/action.sh` gets a case in `tests/action.sh`.":

```
Every behaviour change in `scripts/setup-github.sh` gets a case in `tests/setup.sh`. That script runs on the user's machine, often under macOS's Bash 3.2: the test refuses the constructs Bash 3.2 lacks. Its sample answer of GitHub (`tests/fixtures/setup/`) is written after the documentation, not recorded.
```

- [ ] **Step 7: Run all checks**

Run: `bash -n scripts/*.sh tests/*.sh && for t in setup site smoke adapters release image-tags action; do bash tests/$t.sh 2>&1 | tail -1; done`
Expected: every suite prints its "… passed" line. `shellcheck scripts/setup-github.sh tests/setup.sh` if installed (CI runs it).

- [ ] **Step 8: Commit**

```bash
git add scripts/setup-github.sh tests/setup.sh tests/fixtures/setup/conversion.json \
  .github/workflows/ci.yml AGENTS.md
git -c user.name="Thorsten Rinne" -c user.email="thorsten@phpmyfaq.de" commit -F - <<'EOF'
feat(setup): add a script that creates the GitHub App and stores its values

scripts/setup-github.sh creates the GitHub App from a manifest, catches GitHub's redirect on
127.0.0.1 (or takes the pasted address), stores client ID, private key and the model access in
the repo with gh and writes the workflow file, first with list-only. Secrets never touch a file.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

---

### Task 2: Documentation

**Files:**
- Modify: `README.md` (section "Setup", paragraph after `**GitHub**`; table "Layout")
- Modify: `site/index.html` (section `id="setup"`)
- Modify: `site/style.css` (style for `details`)
- Modify: `docs/known-limitations.md`

**Interfaces:**
- Consumes: `scripts/setup-github.sh` and its options `--org`, `--name`, `--yes` from Task 1.
- Produces: the command `…contents/scripts/setup-github.sh?ref=v<VERSION>'` in README and website, exactly in this form, which Task 3 raises and checks.

- [ ] **Step 1: README, setup**

Directly after the line `**GitHub**` in "Setup", insert:

````markdown
**Quickest way: the setup script.** In a clone of the repo that will run the agent, with the [GitHub CLI](https://cli.github.com) logged in:

```bash
gh api -H 'Accept: application/vnd.github.raw' \
  'repos/thorsten/maintenance-agent/contents/scripts/setup-github.sh?ref=v0.7.0' > setup-github.sh
bash setup-github.sh            # --org NAME for an organisation, --name for another app name
```

It asks for the model access (Anthropic API key or the token of a Claude subscription), opens GitHub's page for a new app with everything filled in, stores client ID, private key and the model access in the repo, writes `.github/workflows/maintenance-agent.yml` (first run with `list-only: true`) and opens the page that installs the app. It commits and pushes nothing. Read it before you run it; `nc` is optional. The steps below do the same by hand.
````

Use the content of `VERSION` for the ref, not a version of your own.

In the table "Layout", after the row of `action.yml`, add:

```markdown
| `scripts/setup-github.sh`, `tests/setup.sh` | Sets up the GitHub Action in a repo: app, values, workflow file; and its test with stubs |
```

- [ ] **Step 2: Website**

In `site/index.html`, replace the paragraph directly after `<h2 id="setup">Set it up on GitHub</h2>` up to and including the `<ol class="steps">` that follows, so the section starts like this (ref again from `VERSION`):

```html
      <h2 id="setup">Set it up on GitHub</h2>
      <p class="text">In a clone of the repository that will run the agent, with the <a href="https://cli.github.com">GitHub CLI</a> logged in, one script does the setup. It asks for the model access, opens GitHub's page for a new app with everything filled in, stores the values in the repository, writes the workflow file and opens the page that installs the app. It commits and pushes nothing, so read it before you run it:</p>
      <div class="command">
        <pre><code id="setup-script-command">gh api -H 'Accept: application/vnd.github.raw' \
  'repos/thorsten/maintenance-agent/contents/scripts/setup-github.sh?ref=v0.7.0' &gt; setup-github.sh
bash setup-github.sh</code></pre>
        <button type="button" class="copy" data-copy="setup-script-command" hidden>Copy</button>
        <span class="copy-status" role="status"></span>
      </div>
      <p class="text">For an organisation add <code>--org NAME</code>. The workflow file starts with <code>list-only: true</code>: start it once by hand, check the list, then remove that line.</p>
      <details class="manual">
        <summary>Set it up by hand instead</summary>
      <p class="text">The agent needs three values in the repository that runs it: the variable <code>MAINT_APP_CLIENT_ID</code> and the secrets <code>MAINT_APP_PRIVATE_KEY</code> and <code>ANTHROPIC_API_KEY</code>. The first two come from a GitHub App of your own, the third from Anthropic.</p>
      <ol class="steps">
```

Then close the `<details>` right after the `</div>` of the block `id="setup-command"` (the `gh variable set …` commands), before `<h2>Try it</h2>`:

```html
      </div>
      </details>

      <h2>Try it</h2>
```

In `site/style.css`, after the rules for `.text`:

```css
.manual { max-width: 46rem; margin: 1.5rem 0; }
.manual summary { cursor: pointer; font-weight: 600; }
.manual[open] summary { margin-bottom: 0.75rem; }
```

- [ ] **Step 3: Known limitations**

In `docs/known-limitations.md`, add as the last bullet:

```markdown
- **The setup script (`scripts/setup-github.sh`) has not run against GitHub yet.** Its test replaces `gh`, `curl` and `nc` with stubs. Open: whether GitHub accepts `http://127.0.0.1:<port>/callback` as the redirect of an app manifest, and whether `nc` on macOS and common Linux distributions answers the browser as expected. If the browser shows an error page instead of "Done", copy its address into the script when it asks.
```

- [ ] **Step 4: Check the site and look at it**

Run: `bash tests/site.sh` → `Site test passed`.
Serve `site/` (`cd site && python3 -m http.server 8765`) and look at the section in a browser, light and dark, wide and narrow: the command block, the closed `<details>`, and the manual steps when opened. Stop the server afterwards.

- [ ] **Step 5: Commit**

```bash
git add README.md site/index.html site/style.css docs/known-limitations.md
git -c user.name="Thorsten Rinne" -c user.email="thorsten@phpmyfaq.de" commit -F - <<'EOF'
docs: lead the GitHub setup with the setup script

README and website start the GitHub setup with the script; the manual steps stay below it, on
the website in a details element. The known limitations name what has not run for real yet.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

---

### Task 3: Keep the release of the script and its command current

**Files:**
- Modify: `scripts/release.sh` (block that raises `maintenance-agent@v…`, `git add` line, header comment)
- Modify: `tests/release.sh` (after the block "The workflow examples in README and website use the new version")
- Modify: `tests/site.sh` (after the check of the workflow examples; one `broken` case)
- Modify: `AGENTS.md` (sentence "Do not edit `VERSION`, …")

**Interfaces:**
- Consumes: `RELEASE=v…` line of Task 1; the command form `setup-github.sh?ref=v…` of Task 2.
- Produces: nothing for later tasks.

- [ ] **Step 1: Write the failing release test**

In `tests/release.sh`, after the loop that checks `maintenance-agent@v0.1.0` in README and website, add:

```bash
# The setup script names its release, and its download command the same one.
grep -qx 'RELEASE=v0.1.0' "$R/scripts/setup-github.sh" || fail "setup script: RELEASE not raised"
[[ -x "$R/scripts/setup-github.sh" ]] || fail "setup script: no longer executable"
for file in README.md site/index.html; do
  refs="$(grep -o 'setup-github.sh?ref=v[0-9][0-9.]*' "$R/$file" | sort -u)"
  [[ "$refs" == "setup-github.sh?ref=v0.1.0" ]] || fail "$file: setup command not raised: $refs"
done
g show --stat --format= HEAD | grep -q "scripts/setup-github.sh" || fail "setup script not in the release commit"
```

and after the line that checks `maintenance-agent@v0.1.0` for the second release:

```bash
grep -qx 'RELEASE=v0.1.1' "$R/scripts/setup-github.sh" || fail "setup script: second release not raised"
```

- [ ] **Step 2: Run it to see it fail**

Run: `bash tests/release.sh`
Expected: `FAILED: setup script: RELEASE not raised`.

- [ ] **Step 3: Raise them in the release script**

In `scripts/release.sh`, replace the block

```bash
for file in README.md "$SITE"; do
  sed -E "s/(maintenance-agent@v)[0-9]+\.[0-9]+\.[0-9]+/\1$version/g" "$file" >"$tmp"
  cat "$tmp" >"$file"
done

git add VERSION CHANGELOG.md README.md "$SITE"
```

with

```bash
for file in README.md "$SITE"; do
  sed -E -e "s/(maintenance-agent@v)[0-9]+\.[0-9]+\.[0-9]+/\1$version/g" \
    -e "s/(setup-github\.sh\?ref=v)[0-9]+\.[0-9]+\.[0-9]+/\1$version/g" "$file" >"$tmp"
  cat "$tmp" >"$file"
done

# The setup script writes workflow files with the action of its own release. "cat >" keeps the
# file's executable bit.
SETUP=scripts/setup-github.sh
sed -E "s/^RELEASE=v[0-9]+\.[0-9]+\.[0-9]+$/RELEASE=v$version/" "$SETUP" >"$tmp"
cat "$tmp" >"$SETUP"

git add VERSION CHANGELOG.md README.md "$SITE" "$SETUP"
```

In the header comment, replace "raises the version in the workflow examples of README and website," with "raises the version in the workflow examples and the setup command of README and website and in scripts/setup-github.sh,". Check that `scripts/release.sh --help` still prints the whole header (the `sed -n '2,8s…'` range in the script must cover it; widen it if the header grew).

- [ ] **Step 4: Run the release test**

Run: `bash tests/release.sh`
Expected: `Release test passed`.

- [ ] **Step 5: The site test checks the command**

In `tests/site.sh`, after the check of `maintenance-agent@v…` examples, add:

```bash
  grep -o 'setup-github.sh?ref=v[0-9][0-9.]*' "$dir/index.html" | grep -v "?ref=v$version\$" \
    | sed "s|^|index.html: setup command with another version: |" || true
```

and next to the `broken "old example version" …` case:

```bash
broken "old setup command" "setup command with another version" "s|setup-github.sh?ref=v$version|setup-github.sh?ref=v0.0.1|"
```

Run: `bash tests/site.sh` → `Site test passed`.

- [ ] **Step 6: AGENTS.md**

In the sentence that starts "Do not edit `VERSION`", replace "or the version in the workflow examples (`maintenance-agent@v…` in README and website) by hand" with "the version in the workflow examples (`maintenance-agent@v…`) and the setup command (`setup-github.sh?ref=v…`) in README and website, or `RELEASE=` in `scripts/setup-github.sh` by hand".

- [ ] **Step 7: Run all checks**

Run: `bash -n scripts/*.sh tests/*.sh && for t in setup site smoke adapters release image-tags action; do bash tests/$t.sh 2>&1 | tail -1; done`
Expected: every suite passes. `git diff --summary` shows no mode change.

- [ ] **Step 8: Commit**

```bash
git add scripts/release.sh tests/release.sh tests/site.sh AGENTS.md
git -c user.name="Thorsten Rinne" -c user.email="thorsten@phpmyfaq.de" commit -F - <<'EOF'
fix(release): raise the release of the setup script and its command

scripts/release.sh now also raises RELEASE in scripts/setup-github.sh and the ref in its
download command in README and website. The site test checks the command's version.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
EOF
```

---

## Done when

- All seven test suites pass and CI is green after the maintainer pushes.
- The result names what remains unverified: GitHub accepting `127.0.0.1` as `redirect_url`, real `nc` on macOS and Linux, the real conversion answer, Bash 3.2 at runtime (only checked statically).
- The result tells the maintainer that the docs must not reach `main` on GitHub before the next release (the `?ref=` names the current release, which lacks the script), and asks to confirm the deviation (`list-only: true` in the generated workflow).
