#!/usr/bin/env bash
# The run behind the GitHub Action (action.yml): turns the inputs of the action into the
# environment of bin/run.sh and starts it, in the image that belongs to this version.
#
# Inputs, set by action.yml as environment variables:
#   MA_TOKEN              token of the GitHub App
#   MA_OWNER              user or organisation whose repos are searched
#   MA_ANTHROPIC_API_KEY  optional; the model access can come from the environment instead
#   MA_CLAUDE_CODE_OAUTH_TOKEN  optional, token of a Claude subscription; not with the API key
#   MA_MAX_PRS, MA_ONLY_PR
#   MA_DRY_RUN, MA_LIST_ONLY, MA_ISOLATED    "true" or "false"; empty counts as "false"
#   MA_IMAGE              optional, instead of the published image of this version
#   MA_PASS_ENV           optional, comma-separated names of further variables for the run
#
# Shared mode (default): orchestrator and agent run in one container. It gets the variables in
# PASSED below and those named in MA_PASS_ENV, each only if it is set, and nothing else.
# Isolated mode: the orchestrator runs here and starts the agent in a container of its own
# (AGENT_IMAGE, see the README). AGENT_ENV decides what that container gets.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "maintenance-agent action: $*" >&2; exit 1; }

# flag <input> <value>: prints 1 for "true" and 0 for "false" or nothing. Anything else is an
# error, so that a typo does not turn a dry run into a real one.
flag() {
  case "$2" in
    true) echo 1 ;;
    false|'') echo 0 ;;
    *) die "input '$1' has to be true or false, not '$2'" ;;
  esac
}

PASSED=(
  PLATFORM GITHUB_TOKEN GITHUB_OWNER MAX_PRS DRY_RUN LIST_ONLY ONLY_PR
  BRANCH_PREFIX MAX_TURNS CI_LOG_LINES NEEDS_HUMAN_LABEL AGENT_LABEL REPORT_LANGUAGE
  ALLOWED_TOOLS AGENT_NAME AGENT_EMAIL GITHUB_SEARCH_SCOPE GITHUB_API GITHUB_GRAPHQL_URL
  ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL
  ANTHROPIC_MODEL MAINT_MODE
)

[[ -n "${MA_TOKEN:-}" ]] || die "no token: the step that creates the app token gave none"
[[ -n "${MA_OWNER:-}" ]] || die "input 'owner' is empty"
dry_run="$(flag dry-run "${MA_DRY_RUN:-}")"
list_only="$(flag list-only "${MA_LIST_ONLY:-}")"
isolated="$(flag isolated "${MA_ISOLATED:-}")"
if [[ -n "${MA_ANTHROPIC_API_KEY:-}" && -n "${MA_CLAUDE_CODE_OAUTH_TOKEN:-}" ]]; then
  die "set either 'anthropic-api-key' or 'claude-code-oauth-token', not both"
fi

# A setting that has an input is set with the input. From the environment it would lose against
# the default of the input without a word, and DRY_RUN=1 would become a real run.
for pair in DRY_RUN:dry-run LIST_ONLY:list-only ONLY_PR:only-pr MAX_PRS:max-prs GITHUB_OWNER:owner; do
  name="${pair%%:*}"
  [[ -z "${!name:-}" ]] || die "$name is set in the environment: set it with the input '${pair#*:}'"
done

# Names separated by commas or line breaks, with spaces around them.
pass_env="${MA_PASS_ENV:-}"
IFS=, read -r -d '' -a extra <<<"${pass_env//$'\n'/,}" || true
for name in ${extra[@]+"${extra[@]}"}; do
  name="${name#"${name%%[![:space:]]*}"}"
  name="${name%"${name##*[![:space:]]}"}"
  [[ -n "$name" ]] || continue
  [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
    || die "input 'pass-env': '$name' is not the name of a variable"
  PASSED+=("$name")
done

image="${MA_IMAGE:-}"
if [[ -z "$image" ]]; then
  [[ -f "$ROOT/VERSION" ]] || die "no VERSION file next to the action: $ROOT/VERSION"
  version="$(head -n 1 "$ROOT/VERSION")"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION does not hold a version: '$version'"
  image="ghcr.io/thorsten/maintenance-agent:$version"
fi

export PLATFORM=github
export GITHUB_TOKEN="$MA_TOKEN"
export GITHUB_OWNER="$MA_OWNER"
export MAX_PRS="${MA_MAX_PRS:-5}"
export DRY_RUN="$dry_run"
export LIST_ONLY="$list_only"
export ONLY_PR="${MA_ONLY_PR:-}"
if [[ -n "${MA_ANTHROPIC_API_KEY:-}" ]]; then
  export ANTHROPIC_API_KEY="$MA_ANTHROPIC_API_KEY"
fi
if [[ -n "${MA_CLAUDE_CODE_OAUTH_TOKEN:-}" ]]; then
  export CLAUDE_CODE_OAUTH_TOKEN="$MA_CLAUDE_CODE_OAUTH_TOKEN"
fi
# The runner names the API it belongs to, and GITHUB_GRAPHQL_URL comes from it as well. On
# GitHub Enterprise Server the REST API has to follow, or the two would point to different hosts.
if [[ -z "${GITHUB_API:-}" && -n "${GITHUB_API_URL:-}" ]]; then
  export GITHUB_API="$GITHUB_API_URL"
fi
# The secrets are in GITHUB_TOKEN, ANTHROPIC_API_KEY and CLAUDE_CODE_OAUTH_TOKEN now. Under their
# input names bin/run.sh would not know them as secrets.
unset MA_TOKEN MA_ANTHROPIC_API_KEY MA_CLAUDE_CODE_OAUTH_TOKEN

# The container runs as another user, so the directory for the summary is world-writable.
summary_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/maintenance-agent.XXXXXX")"
chmod 777 "$summary_dir"

status=0
if [[ "$isolated" == "1" ]]; then
  AGENT_IMAGE="$image" SUMMARY_FILE="$summary_dir/summary.md" "$ROOT/bin/run.sh" || status=$?
else
  # By name only: the values stay out of the command line.
  args=(run --rm -v "$summary_dir:/summary" -e SUMMARY_FILE=/summary/summary.md)
  for name in "${PASSED[@]}"; do
    if [[ -n "${!name+x}" ]]; then args+=(-e "$name"); fi
  done
  docker "${args[@]}" "$image" || status=$?
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" && -f "$summary_dir/summary.md" ]]; then
  cat "$summary_dir/summary.md" >>"$GITHUB_STEP_SUMMARY"
fi
rm -rf "$summary_dir" 2>/dev/null || true
exit "$status"
