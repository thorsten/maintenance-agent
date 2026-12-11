#!/usr/bin/env bash
# Sets up the Maintenance Agent for the GitLab project in the current directory: creates a group
# access token (or takes one you paste), stores it and the model access as masked CI/CD
# variables, adds the include of the template to .gitlab-ci.yml and creates the pipeline
# schedules. Only if you answer yes at the end, it commits and pushes .gitlab-ci.yml and starts a
# first run that only lists.
#
# Usage: bash setup-gitlab.sh [--yes]
#   --yes   overwrite existing CI/CD variables without asking
#
# Needs glab (logged in), git and jq.
set -euo pipefail

# The release this script belongs to: the include names the template of this release.
# scripts/release.sh raises it.
RELEASE=v0.12.0
TEMPLATE="https://raw.githubusercontent.com/thorsten/maintenance-agent/$RELEASE/gitlab/maintenance-agent.yml"
# Seconds to wait for the first run.
TIMEOUT="${SETUP_TIMEOUT:-1800}"
POLL="${SETUP_POLL:-10}"

die() { echo "setup: $*" >&2; exit 1; }
say() { echo "$*" >&2; }

yes=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes) yes=1; shift ;;
    -h|--help) sed -n '2,11s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown argument '$1'" ;;
  esac
done

# --- Checks ------------------------------------------------------------------
for cmd in glab git jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is needed but not installed"
done
glab auth status >/dev/null 2>&1 || die "glab is not logged in: run 'glab auth login' first"
top="$(git rev-parse --show-toplevel 2>/dev/null)" || die "this directory is not a git repo"
project="$(glab api 'projects/:id' 2>/dev/null)" || die "this directory is not a clone of a GitLab project"
id="$(printf '%s' "$project" | jq -r '.id // empty')"
path="$(printf '%s' "$project" | jq -r '.path_with_namespace // empty')"
web_url="$(printf '%s' "$project" | jq -r '.web_url // empty')"
default="$(printf '%s' "$project" | jq -r '.default_branch // empty')"
ns_kind="$(printf '%s' "$project" | jq -r '.namespace.kind // empty')"
ns_path="$(printf '%s' "$project" | jq -r '.namespace.full_path // empty')"
ns_id="$(printf '%s' "$project" | jq -r '.namespace.id // empty')"
[[ "$id" =~ ^[0-9]+$ && -n "$path" && -n "$web_url" ]] || die "GitLab's answer about this project is incomplete"
host="${web_url%"/$path"}"

open_url() {
  if [[ "$(uname)" == "Darwin" ]] && command -v open >/dev/null 2>&1; then
    open "$1" || say "Open in a browser: $1"
  elif command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$1" >/dev/null 2>&1 || say "Open in a browser: $1"
  else
    say "Open in a browser: $1"
  fi
}
# api <method> <endpoint>: JSON body on stdin, answer on stdout.
api() { glab api --method "$1" "$2" -H 'Content-Type: application/json' --input - 2>/dev/null; }

# --- Questions, asked before anything is created -------------------------------
say "Setting up the Maintenance Agent in $path."
say ""
say "Model access for the agent:"
say "  1) Anthropic API key (sk-ant-...)"
say "  2) Token of a Claude Pro or Max subscription, from 'claude setup-token'"
say "  3) Anthropic-compatible gateway"
read -r -p "Choose 1, 2 or 3: " choice || die "no answer"
model_mode=""
gateway_url=""
gateway_model=""
case "$choice" in
  1) model_mode=api; model_var=ANTHROPIC_API_KEY ;;
  2) model_mode=subscription; model_var=CLAUDE_CODE_OAUTH_TOKEN ;;
  3)
    model_mode=gateway
    read -r -p "Gateway base URL: " gateway_url || die "no gateway URL"
    [[ -n "$gateway_url" ]] || die "gateway URL is empty"
    read -r -p "Gateway model ID: " gateway_model || die "no gateway model ID"
    [[ -n "$gateway_model" ]] || die "gateway model ID is empty"
    say "Gateway credential:"
    say "  1) API key (x-api-key)"
    say "  2) Bearer token (Authorization: Bearer)"
    read -r -p "Choose 1 or 2: " credential_choice || die "no answer"
    case "$credential_choice" in
      1) model_var=ANTHROPIC_API_KEY ;;
      2) model_var=ANTHROPIC_AUTH_TOKEN ;;
      *) die "answer 1 or 2 for the gateway credential" ;;
    esac
    ;;
  *) die "answer 1, 2 or 3" ;;
esac
model_value=""
read -r -s -p "Value of $model_var (not shown): " model_value || true
say ""
[[ -n "$model_value" ]] || die "$model_var is empty"

say ""
say "Renovate opens the update merge requests the agent repairs. Run it from this project as well?"
say "Say no if Renovate already runs elsewhere, or you get every update twice. [y/N]"
renovate=""
read -r renovate || true
if [[ "$renovate" == [yY] ]]; then renovate=1; else renovate=0; fi

existing_vars='[]'
page=1
while :; do
  page_response="$(glab api "projects/$id/variables?per_page=100&page=$page" 2>/dev/null)" \
    || die "cannot read the CI/CD variables of $path (page $page): you need the Maintainer role there"
  if ! printf '%s' "$page_response" | jq -e 'type == "array"' >/dev/null 2>&1; then
    die "GitLab returned invalid CI/CD variables for $path (page $page)"
  fi
  if ! page_meta="$(printf '%s' "$page_response" | jq '[.[] | {
      key: .key,
      environment_scope: (.environment_scope // "*"),
      variable_type: (.variable_type // "env_var"),
      masked: (.masked // false),
      hidden: (.hidden // false),
      masked_and_hidden: (.masked_and_hidden // false),
      protected: (.protected // false),
      raw: (.raw // true)
    }]')"; then
    die "GitLab returned invalid CI/CD variables for $path (page $page)"
  fi
  existing_vars="$(jq -cn --argjson before "$existing_vars" --argjson page "$page_meta" '$before + $page')" \
    || die "cannot read the CI/CD variables of $path (page $page)"
  page_count="$(printf '%s' "$page_meta" | jq 'length')"
  page_response=""
  page_meta=""
  [[ "$page_count" == "100" ]] || break
  page=$((page + 1))
done

conflicts=""
for credential in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do
  if [[ "$credential" != "$model_var" ]]; then
    scopes="$(printf '%s' "$existing_vars" | jq -r --arg key "$credential" \
      '[.[] | select(.key == $key) | .environment_scope] | unique | join(", ")')"
    [[ -z "$scopes" ]] || conflicts="$conflicts $credential [$scopes]"
  fi
done
if [[ -n "$conflicts" ]]; then
  die "existing model credential(s)$conflicts may conflict with $model_var; remove or resolve them manually before running"
fi
scoped_settings=""
for setting in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL; do
  scopes="$(printf '%s' "$existing_vars" | jq -r --arg key "$setting" \
    '[.[] | select(.key == $key and .environment_scope != "*") | .environment_scope] | unique | join(", ")')"
  [[ -z "$scopes" ]] || scoped_settings="$scoped_settings $setting [$scopes]"
done
if [[ -n "$scoped_settings" ]]; then
  die "scope-specific model settings$scoped_settings can override the default configuration; resolve them manually before setup"
fi

wanted_names=(MAINT_GITLAB_TOKEN "$model_var")
if [[ "$ns_kind" == "group" ]]; then wanted_names+=(MAINT_GROUP); fi
if [[ "$model_mode" == "gateway" ]]; then wanted_names+=(ANTHROPIC_BASE_URL ANTHROPIC_MODEL); fi
file_variables=""
taken=""
for wanted in "${wanted_names[@]}"; do
  scopes="$(printf '%s' "$existing_vars" | jq -r --arg key "$wanted" \
    '[.[] | select(.key == $key) | .environment_scope] | unique | join(", ")')"
  if [[ -n "$scopes" ]]; then taken="$taken $wanted [$scopes]"; fi
  file_scope="$(printf '%s' "$existing_vars" | jq -r --arg key "$wanted" \
    '[.[] | select(.key == $key and .environment_scope == "*" and .variable_type == "file")] | length')"
  if [[ "$file_scope" != "0" ]]; then file_variables="$file_variables $wanted"; fi
done
if [[ -n "$file_variables" ]]; then
  die "existing file-type CI/CD variables$file_variables cannot be reused as environment variables; resolve them manually"
fi
scoped_other="$(printf '%s' "$existing_vars" | jq -r \
  '[.[] | select(.environment_scope != "*") | .key] | unique | join(", ")')"
say "Project variables were checked across all returned pages and environment scopes; this check is not exhaustive."
say "Group, schedule, instance and other effective variables may not be visible. Check them manually for model credentials and overrides."
if [[ -n "$scoped_other" ]]; then
  say "Non-default scoped project variables remain unchanged: $scoped_other. Check their effective settings manually."
fi
if [[ -n "$taken" && "$yes" == "0" ]]; then
  answer=""
  say "$path has$taken already. Continue with the default-scope values? Non-default scopes remain unchanged. [y/N]"
  read -r answer || true
  [[ "$answer" == [yY] ]] || die "stopped, nothing was created"
fi

# --- Token -----------------------------------------------------------------------
# A group access token acts as a bot of its own and sees the projects of the group. Creating it
# needs the Owner role in the group and, on gitlab.com, the Premium tier; otherwise you paste one.
expires="$(date -u -d '+364 days' +%Y-%m-%d 2>/dev/null || date -u -v+364d +%Y-%m-%d)"
token=""
created=0
if [[ "$ns_kind" == "group" ]]; then
  token="$(jq -n --arg expires "$expires" '{name: "maintenance-agent", scopes: ["api", "write_repository"],
      access_level: 30, expires_at: $expires}' | api POST "groups/$ns_id/access_tokens" | jq -r '.token // empty')" \
    || token=""
  if [[ -n "$token" ]]; then
    created=1
    say "Created a group access token for $ns_path, valid until $expires."
  else
    say "Could not create a group access token for $ns_path (it needs the Owner role, on gitlab.com Premium)."
  fi
fi
if [[ -z "$token" ]]; then
  say "Create a token with the scopes api and write_repository, e.g. a personal one here:"
  say "  $host/-/user_settings/personal_access_tokens?name=maintenance-agent&scopes=api,write_repository"
  say "The agent then comments and pushes in the name of that token's user."
  read -r -s -p "Token (not shown): " token || true
  say ""
  if [[ -z "$token" ]]; then
    if [[ "$ns_kind" == "group" ]]; then
      die "no token, nothing was stored. If GitLab created a group token despite the failed response, inspect the group access tokens and revoke any unused token before retrying"
    fi
    die "no token, nothing was stored"
  fi
fi

# --- CI/CD variables -------------------------------------------------------------------
stored=""
# store <key> <masked true|false> <value>: the value reaches jq and glab on stdin (printf is a
# builtin), so it shows up in no command line.
store() {
  local key="$1" masked="$2" body method=POST endpoint="projects/$id/variables"
  local mask_value="$masked" default_exists existing_masked scope_filter
  default_exists="$(printf '%s' "$existing_vars" | jq -r --arg key "$key" \
    'any(.[]; .key == $key and .environment_scope == "*")')"
  if [[ "$default_exists" == "true" ]]; then
    method=PUT
    scope_filter="$(printf '*' | jq -sRr @uri)"
    endpoint="$endpoint/$key?filter%5Benvironment_scope%5D=$scope_filter"
    existing_masked="$(printf '%s' "$existing_vars" | jq -r --arg key "$key" \
      '[.[] | select(.key == $key and .environment_scope == "*")][0].masked // false')"
    if [[ "$masked" == "false" && "$existing_masked" == "true" ]]; then mask_value=true; fi
  fi
  # Omit protected and hidden flags on updates: preserve the operator's existing restrictions.
  body="$(printf '%s' "$3" | jq -Rs --arg key "$key" --argjson masked "$mask_value" \
    '{key: $key, value: ., masked: $masked, raw: true, variable_type: "env_var", environment_scope: "*"}')"
  printf '%s' "$body" | api "$method" "$endpoint" >/dev/null \
    || die "storing $key in $path failed (a masked value needs 8 characters or more). Stored so far:${stored:- nothing}"
  stored="$stored $key"
}
store MAINT_GITLAB_TOKEN true "$token"
token=""
store "$model_var" true "$model_value"
model_value=""
if [[ "$model_mode" == "gateway" ]]; then
  store ANTHROPIC_BASE_URL false "$gateway_url"
  store ANTHROPIC_MODEL false "$gateway_model"
fi
if [[ "$ns_kind" == "group" ]]; then store MAINT_GROUP false "$ns_path"; fi
say "Stored in $path:$stored"

# --- .gitlab-ci.yml -----------------------------------------------------------------------
ci_file="$top/.gitlab-ci.yml"
wrote=0
if [[ -f "$ci_file" ]] && grep -qF "gitlab/maintenance-agent.yml" "$ci_file"; then
  say "Left .gitlab-ci.yml as it is: it includes the template already."
elif [[ -f "$ci_file" ]] && grep -q '^include:' "$ci_file"; then
  say "Add this line under 'include:' in .gitlab-ci.yml:"
  say "  - remote: '$TEMPLATE'"
else
  if [[ -s "$ci_file" ]]; then printf '\n' >>"$ci_file"; fi
  {
    printf '# Maintenance Agent: see the header of the included file for its variables.\n'
    printf 'include:\n'
    printf "  - remote: '%s'\n" "$TEMPLATE"
  } >>"$ci_file"
  wrote=1
  say "Added the include of the template to .gitlab-ci.yml."
fi

# --- Pipeline schedules -------------------------------------------------------------------
schedules="$(glab api "projects/$id/pipeline_schedules?per_page=100" 2>/dev/null)" \
  || die "cannot read the pipeline schedules of $path"
# schedule <description> <cron> <task>: prints the id of the schedule, creating it if needed.
schedule() {
  local sid
  sid="$(printf '%s' "$schedules" | jq -r --arg d "$1" '[.[] | select(.description == $d)][0].id // empty')"
  if [[ -n "$sid" ]]; then
    say "Schedule '$1' exists already."
  else
    sid="$(jq -n --arg d "$1" --arg c "$2" --arg r "$default" \
        '{description: $d, cron: $c, ref: $r, cron_timezone: "UTC", active: true}' \
      | api POST "projects/$id/pipeline_schedules" | jq -r '.id // empty')" || sid=""
    [[ -n "$sid" ]] || die "creating the schedule '$1' failed"
    jq -n --arg t "$3" '{key: "MAINT_TASK", value: $t}' \
      | api POST "projects/$id/pipeline_schedules/$sid/variables" >/dev/null \
      || die "the schedule '$1' has no variable MAINT_TASK: add MAINT_TASK=$3 under CI/CD, Schedules"
    say "Created the schedule '$1' ($2 UTC)."
  fi
  printf '%s' "$sid"
}
if [[ "$renovate" == "1" ]]; then schedule "Maintenance agent: Renovate" "17 1 * * *" renovate >/dev/null; fi
agent_schedule="$(schedule "Maintenance agent" "17 4 * * *" agent)"

# --- First run, only when asked -------------------------------------------------------
first_run() {
  local last="" status="" url="" start before
  if ! { git -C "$top" add -- .gitlab-ci.yml \
    && git -C "$top" commit -q -m "ci: add the maintenance agent" -- .gitlab-ci.yml; }; then
    say "Committing .gitlab-ci.yml failed: commit and push it yourself."
    return 1
  fi
  git -C "$top" push -q || { say "Pushing failed: the commit is there, push it yourself."; return 1; }
  before="$(glab api "projects/$id/pipeline_schedules/$agent_schedule" 2>/dev/null | jq -r '.last_pipeline.id // empty')" || before=""
  printf '{}' | api POST "projects/$id/pipeline_schedules/$agent_schedule/play" >/dev/null \
    || { say "GitLab did not start the schedule: start it under CI/CD, Schedules."; return 1; }
  start=$SECONDS
  while :; do
    last="$(glab api "projects/$id/pipeline_schedules/$agent_schedule" 2>/dev/null)" || last=""
    if [[ -n "$last" && "$(printf '%s' "$last" | jq -r '.last_pipeline.id // empty')" != "$before" ]]; then
      status="$(printf '%s' "$last" | jq -r '.last_pipeline.status // empty')"
      url="$(printf '%s' "$last" | jq -r '.last_pipeline.web_url // empty')"
      case "$status" in success|failed|canceled|skipped) break ;; esac
    fi
    if [[ $((SECONDS - start)) -ge "$TIMEOUT" ]]; then
      say "The first run has not finished after $TIMEOUT seconds${url:+: $url}"
      return 1
    fi
    sleep "$POLL"
  done
  if [[ "$status" == "success" ]]; then
    say "First run: $url. The list is in the log of the job maintenance-agent."
  else
    say "The first run ended with '$status': $url. See the log of the job maintenance-agent."
  fi
  open_url "$url"
}

started=0
if [[ "$wrote" == "1" ]]; then
  branch="$(git -C "$top" symbolic-ref --short -q HEAD 2>/dev/null)" || branch=""
  say ""
  if [[ -n "$default" && "$branch" == "$default" ]]; then
    answer=""
    say "Commit .gitlab-ci.yml, push it to $default and start a first run that only lists?"
    say "It commits nothing else. [y/N]"
    read -r answer || true
    if [[ "$answer" == [yY] ]] && first_run; then started=1; fi
  else
    say "This clone is not on the default branch${default:+ $default}: commit and push .gitlab-ci.yml there yourself."
  fi
fi

say ""
say "Then:"
if [[ "$started" == "0" ]]; then
  say "  - Commit and push .gitlab-ci.yml to the default branch."
  say "  - Start the schedule 'Maintenance agent' under CI/CD, Schedules, and check the list in its log."
fi
say "  - Once the list looks right, let the agent work without writing anything:"
say "      glab variable set MAINT_MODE dry-run"
say "  - Once its results look right, from then on every night for real:"
say "      glab variable update MAINT_MODE live"
if [[ "$created" == "1" ]]; then
  say "  - The token expires on $expires at the latest: renew it before, and MAINT_GITLAB_TOKEN with it."
fi
