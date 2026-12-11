#!/usr/bin/env bash
# Sets up the Maintenance Agent GitHub Action for the repo in the current directory: creates a
# GitHub App from a manifest, stores its client ID and private key and the model access as a
# variable and secrets of the repo, writes the workflow file and opens the page that installs
# the app. Only if you answer yes at the end, it commits and pushes the workflow file and starts a
# first run that only lists.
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
RELEASE=v0.12.0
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
    -h|--help) sed -n '2,13s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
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

# A private app can only be installed on the account that owns it, so it has to belong to the
# owner of the repo: the organisation, or the user gh is logged in as.
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
repo_owner="${repo%%/*}"
owner_type="$(gh api "users/$repo_owner" --jq .type 2>/dev/null)" \
  || die "cannot look up the owner of $repo"
if [[ "$owner_type" == "Organization" ]]; then
  if [[ -z "$org" ]]; then
    org="$repo_owner"
  elif [[ "$(lower "$org")" != "$(lower "$repo_owner")" ]]; then
    die "--org $org: $repo belongs to $repo_owner, and the app has to belong to the same account to be installed there"
  fi
else
  [[ -z "$org" ]] || die "--org: $repo belongs to the user $repo_owner, not to an organisation"
  me="$(gh api user --jq .login 2>/dev/null)" || die "cannot find out which user gh is logged in as"
  if [[ "$(lower "$me")" != "$(lower "$repo_owner")" ]]; then
    die "$repo belongs to $repo_owner, but gh is logged in as $me: a private app can only be installed on the account that owns it"
  fi
fi
owner="${org:-$repo_owner}"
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
say "  3) Anthropic-compatible gateway"
read -r -p "Choose 1, 2 or 3: " choice || die "no answer"
model_mode=""
gateway_url=""
gateway_model=""
case "$choice" in
  1) model_mode=api; model_secret=ANTHROPIC_API_KEY; model_input=anthropic-api-key ;;
  2) model_mode=subscription; model_secret=CLAUDE_CODE_OAUTH_TOKEN; model_input=claude-code-oauth-token ;;
  3)
    model_mode=gateway
    model_input=""
    read -r -p "Gateway base URL: " gateway_url || die "no gateway URL"
    [[ -n "$gateway_url" ]] || die "gateway URL is empty"
    read -r -p "Gateway model ID: " gateway_model || die "no gateway model ID"
    [[ -n "$gateway_model" ]] || die "gateway model ID is empty"
    say "Gateway credential:"
    say "  1) API key (x-api-key)"
    say "  2) Bearer token (Authorization: Bearer)"
    read -r -p "Choose 1 or 2: " credential_choice || die "no answer"
    case "$credential_choice" in
      1) model_secret=ANTHROPIC_API_KEY; model_input=anthropic-api-key ;;
      2) model_secret=ANTHROPIC_AUTH_TOKEN ;;
      *) die "answer 1 or 2 for the gateway credential" ;;
    esac
    ;;
  *) die "answer 1, 2 or 3" ;;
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
conflicts=""
for credential in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do
  if [[ "$credential" != "$model_secret" ]] \
     && printf '%s\n' "$existing" | grep -Fx -- "$credential" >/dev/null; then
    conflicts="$conflicts $credential"
  fi
done
if [[ -n "$conflicts" ]]; then
  die "existing model credential(s)$conflicts may conflict with $model_secret; remove or resolve them manually before running"
fi
wanted_names=(MAINT_APP_CLIENT_ID MAINT_APP_PRIVATE_KEY "$model_secret")
if [[ "$model_mode" == "gateway" ]]; then wanted_names+=(ANTHROPIC_BASE_URL ANTHROPIC_MODEL); fi
taken=""
for wanted in "${wanted_names[@]}"; do
  if printf '%s\n' "$existing" | grep -Fx -- "$wanted" >/dev/null; then taken="$taken $wanted"; fi
done
if [[ -n "$taken" && "$yes" == "0" ]]; then
  answer=""
  read -r -p "$repo has$taken already. Overwrite? [y/N] " answer || true
  [[ "$answer" == [yY] ]] || die "stopped, nothing was created"
fi

# --- Manifest and form -----------------------------------------------------------
state="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
port=$((49152 + RANDOM % 16384))
# Below HOME, not /tmp, and not hidden: browsers installed as snaps see neither /tmp nor dotfiles.
dir="$(mktemp -d "$HOME/maintenance-agent-setup.XXXXXX")" || die "cannot create a directory in $HOME"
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
fi

say ""
say "The browser opens GitHub's page for the new app '$name'. Press 'Create GitHub App' there."
say "If no browser opens, or it shows something else, open this file in one:"
say "  file://$dir/form.html"
open_url "$dir/form.html"
say ""
say "Waiting for GitHub, up to $TIMEOUT seconds. If the browser shows an error page instead of"
say "\"Done\" (no nc, a remote machine, a container), paste that page's address here and press Enter."

# Two ways in, whichever comes first: the redirect through nc, or the address typed in. A read
# that ends without input (timeout, or no more input) is followed by a pause, so that the loop
# never spins.
request_line() { grep -m 1 -E '^GET /callback\?[^ ]* HTTP/' "$dir/request" 2>/dev/null || true; }
line=""
start=$SECONDS
while :; do
  if [[ -n "$listener_pid" ]]; then
    line="$(request_line)"
    if [[ -n "$line" ]]; then break; fi
    if ! kill -0 "$listener_pid" 2>/dev/null; then
      listener_pid=""
      line="$(request_line)"
      if [[ -n "$line" ]]; then break; fi
    fi
  fi
  pasted=""
  if read -r -t 1 pasted; then
    if [[ -n "$pasted" ]]; then line="$pasted"; break; fi
  elif [[ -n "$pasted" ]]; then
    line="$pasted"
    break
  else
    sleep 1
  fi
  if [[ $((SECONDS - start)) -ge "$TIMEOUT" ]]; then
    die "no answer from GitHub within $TIMEOUT seconds. If the app was created all the same, delete it under $apps_page and start again"
  fi
done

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
if [[ "$model_mode" == "gateway" ]]; then
  gh variable set ANTHROPIC_BASE_URL --repo "$repo" --body "$gateway_url" >/dev/null \
    || store_failed ANTHROPIC_BASE_URL
  stored="$stored ANTHROPIC_BASE_URL"
  gh variable set ANTHROPIC_MODEL --repo "$repo" --body "$gateway_model" >/dev/null \
    || store_failed ANTHROPIC_MODEL
  stored="$stored ANTHROPIC_MODEL"
fi
say "Stored in $repo:$stored"

# --- Workflow file ------------------------------------------------------------------
workflow="$top/.github/workflows/maintenance-agent.yml"
wrote=0
workflow_model=""
if [[ -n "$model_input" ]]; then
  workflow_model="          $model_input: \${{ secrets.$model_secret }}"
fi
if [[ -e "$workflow" ]]; then
  if [[ "$model_mode" == "gateway" && "$model_secret" == "ANTHROPIC_AUTH_TOKEN" ]]; then
    say "Left $workflow as it is: add env references for ANTHROPIC_AUTH_TOKEN, ANTHROPIC_BASE_URL and ANTHROPIC_MODEL."
  elif [[ "$model_mode" == "gateway" ]]; then
    say "Left $workflow as it is: check $model_input and add env references for ANTHROPIC_BASE_URL and ANTHROPIC_MODEL."
  else
    say "Left $workflow as it is: check that it passes $model_input."
  fi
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
EOF
  if [[ "$model_mode" == "gateway" ]]; then
    {
      printf '        env:\n'
      if [[ "$model_secret" == "ANTHROPIC_AUTH_TOKEN" ]]; then
        # shellcheck disable=SC2016
        printf '          ANTHROPIC_AUTH_TOKEN: ${{ secrets.ANTHROPIC_AUTH_TOKEN }}\n'
      fi
      # shellcheck disable=SC2016
      printf '          ANTHROPIC_BASE_URL: ${{ vars.ANTHROPIC_BASE_URL }}\n'
      # shellcheck disable=SC2016
      printf '          ANTHROPIC_MODEL: ${{ vars.ANTHROPIC_MODEL }}\n'
    } >>"$workflow"
  fi
  cat >>"$workflow" <<EOF
        with:
          app-client-id: \${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: \${{ secrets.MAINT_APP_PRIVATE_KEY }}
$workflow_model
          # The repository variable MAINT_MODE decides what a run does:
          #   unset, or any other value: list the pull requests it would process, start no agent
          #   dry-run: let the agent work, but push, comment and label nothing
          #   live:    push, comment and label
          # Change it with: gh variable set MAINT_MODE --body live
          list-only: \${{ vars.MAINT_MODE != 'dry-run' && vars.MAINT_MODE != 'live' }}
          dry-run: \${{ vars.MAINT_MODE == 'dry-run' }}
EOF
  wrote=1
  say "Wrote $workflow."
fi

# --- Installation --------------------------------------------------------------------
say ""
say "Last step in the browser: install the app and choose the repos the agent may work on."
open_url "https://github.com/apps/$slug/installations/new"

# --- First run, only when asked ------------------------------------------------------
# Commits nothing but the workflow file, pushes it to the default branch (schedule and manual
# runs only see workflows there) and starts a run that only lists.
wf_rel=".github/workflows/maintenance-agent.yml"
first_run() {
  local id="" url="" found=""
  if ! { git -C "$top" add -- "$wf_rel" \
    && git -C "$top" commit -q -m "ci: add the maintenance agent" -- "$wf_rel"; }; then
    say "Committing $wf_rel failed: commit and push it yourself."
    return 1
  fi
  git -C "$top" push -q \
    || { say "Pushing failed: the commit is there, push it yourself."; return 1; }
  # GitHub needs a moment before it knows a workflow that was just pushed.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if gh workflow run maintenance-agent.yml --repo "$repo" >/dev/null 2>&1; then found=1; break; fi
    sleep 3
  done
  [[ -n "$found" ]] || { say "GitHub did not start the workflow: start it on the Actions tab."; return 1; }
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    found="$(gh run list --repo "$repo" --workflow maintenance-agent.yml --event workflow_dispatch \
      --limit 1 --json databaseId,url --jq '.[] | "\(.databaseId) \(.url)"' 2>/dev/null)" || found=""
    if [[ -n "$found" ]]; then break; fi
    sleep 3
  done
  [[ -n "$found" ]] || { say "The run started, but was not found: see the Actions tab."; return 1; }
  id="${found%% *}"
  url="${found#* }"
  say "First run: $url"
  if gh run watch "$id" --repo "$repo" --exit-status >&2; then
    say "The list is in the summary of the run."
  else
    say "The first run failed. Is the app installed on $repo? See the log of the run."
  fi
  open_url "$url"
}

started=0
if [[ "$wrote" == "1" ]]; then
  default="$(gh repo view "$repo" --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null)" || default=""
  branch="$(git -C "$top" symbolic-ref --short -q HEAD 2>/dev/null)" || branch=""
  say ""
  if [[ -n "$default" && "$branch" == "$default" ]]; then
    answer=""
    say "Once the app is installed: commit $wf_rel, push it to $default and start a first run that"
    say "only lists? It commits nothing else. [y/N]"
    read -r answer || true
    if [[ "$answer" == [yY] ]] && first_run; then started=1; fi
  else
    say "This clone is not on the default branch${default:+ $default}: commit and push $wf_rel there yourself."
  fi
fi

say ""
say "Then:"
if [[ "$started" == "0" ]]; then
  say "  - Commit and push $wf_rel to the default branch."
  say "  - Start the workflow 'Maintenance agent' by hand (Actions tab) and check the list."
fi
if [[ "$wrote" == "1" ]]; then
  say "  - Once the list looks right, let the agent work without writing anything:"
  say "      gh variable set MAINT_MODE --repo $repo --body dry-run"
  say "  - Once its results look right, from then on every night for real:"
  say "      gh variable set MAINT_MODE --repo $repo --body live"
fi
