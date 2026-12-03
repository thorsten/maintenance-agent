#!/usr/bin/env bash
# Shared helpers for the orchestrator and the adapters.

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# Dies with the names of all missing variables, not only the first one.
require_env() {
  local v missing=()
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || missing+=("$v")
  done
  [[ ${#missing[@]} -eq 0 ]] || die "missing variables: ${missing[*]}"
}

# load_env_file <file>: reads KEY=VALUE lines (optional "export", optional quotes
# around the value, no expansion, no inline comments). Variables that are already
# set win, so the environment and the command line override the file.
load_env_file() {
  local file="$1" line key value n=0 count=0
  [[ -r "$file" ]] || die "env file $file is not readable"
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ ! "$line" =~ ^[[:space:]]*(#.*)?$ ]] || continue
    # The line itself is not logged: it may contain a secret.
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] \
      || die "env file $file, line $n: expected KEY=VALUE"
    key="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    value="${value%"${value##*[![:space:]]}"}"
    if [[ ${#value} -ge 2 && ( "$value" == \"*\" || "$value" == \'*\' ) ]]; then
      value="${value:1:${#value}-2}"
    fi
    [[ -z "${!key+x}" ]] || continue
    export "$key=$value"
    count=$((count + 1))
  done <"$file"
  log "Env file $file: $count variables set"
}

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "program $c is missing"
  done
}

basic_auth() { printf '%s' "$1" | base64 | tr -d '\n'; }

urlencode() { jq -rn --arg v "$1" '$v|@uri'; }

# BRANCH_PREFIX is a comma-separated list (e.g. "renovate/,dependabot/").
# Prints it as a JSON array for use with jq --argjson.
branch_prefixes_json() {
  jq -cn --arg p "${BRANCH_PREFIX:-}" \
    '$p | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))'
}

# jq helper for the adapters: `select(.branch | has_prefix($p))`.
# The $-names are jq variables, not shell ones.
# shellcheck disable=SC2034,SC2016
JQ_HAS_PREFIX='def has_prefix($ps): . as $b | any($ps[]; . as $x | $b | startswith($x));'

# adapter_list reads the open PRs page by page. This bounds the number of pages, as a guard
# against an API that never reports the last one.
ADAPTER_MAX_PAGES=50

# more_pages <page>: true while adapter_list may read another page after page <page>.
more_pages() {
  (( $1 < ADAPTER_MAX_PAGES )) && return 0
  log "WARNING: stopped listing after $1 pages, further open PRs are not considered"
  return 1
}

# log_excerpt <lines> [marker]: reads a CI log on stdin and prints its last <lines> lines.
# With a marker (awk regex) the excerpt ends at the last line matching it: after the error,
# CI logs go on with clean-up steps that say nothing about the failure. Leading timestamps
# and colour codes are removed.
log_excerpt() {
  local lines="$1" marker="${2:-}"
  awk -v n="$lines" -v marker="$marker" '
    {
      gsub(/\033\[[0-9;]*[A-Za-z]/, "")
      sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z /, "")
      line[NR] = $0
      if (marker != "" && $0 ~ marker) last = NR
    }
    END {
      if (!last) last = NR
      start = last - n + 1
      if (start < 1) start = 1
      for (i = start; i <= last; i++) print line[i]
    }'
}

# Call git with an auth header. This keeps the token out of .git/config and
# out of the remote URL, so the agent cannot find it in the working directory.
git_auth() {
  GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0=http.extraHeader \
  GIT_CONFIG_VALUE_0="Authorization: Basic $(adapter_git_basic)" \
  GIT_TERMINAL_PROMPT=0 \
    git "$@"
}
