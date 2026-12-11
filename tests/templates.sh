#!/usr/bin/env bash
# Checks the pipeline templates for other projects statically: they carry the Renovate rules of
# renovate/config.json, pin the same Renovate image as the pipelines of this repo and run the
# published image of the current version. Needs bash and jq. Renders and runs nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

GITLAB="$ROOT/gitlab/maintenance-agent.yml"
AZURE_AGENT="$ROOT/azure/maintenance-agent.yml"
AZURE_RENOVATE="$ROOT/azure/renovate.yml"
CONFIG="$ROOT/renovate/config.json"

# renovate_config <file>: prints the YAML block scalar after "RENOVATE_CONFIG: |", unindented.
renovate_config() {
  awk '
    /^[[:space:]]*RENOVATE_CONFIG: \|[[:space:]]*$/ { on = 1; indent = -1; next }
    on {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      match($0, /^[ ]*/)
      if (indent < 0) indent = RLENGTH
      if (RLENGTH < indent) exit
      print substr($0, indent + 1)
    }' "$1"
}

# same_config <file>: the RENOVATE_CONFIG of the file says what renovate/config.json says. The
# top-level description of config.json is a comment for this repo and stays out.
same_config() {
  local got want
  got="$(renovate_config "$1" | jq -S . 2>/dev/null)" || return 1
  [[ -n "$got" ]] || return 1
  want="$(jq -S 'del(.description)' "$CONFIG")"
  [[ "$got" == "$want" ]]
}

# top_level_ok <file>: every line that starts in the first column is a comment or a key. This is
# no YAML parser, but it catches a comment that lost its "#".
top_level_ok() {
  awk '!/^(#|[[:space:]]|$)/ && !/^[A-Za-z0-9_.-]+:/ { print FILENAME ":" NR ": " $0; bad = 1 }
       END { exit bad }' "$1" >&2
}
for file in "$GITLAB" "$AZURE_AGENT" "$AZURE_RENOVATE"; do
  top_level_ok "$file" || fail "${file#"$ROOT"/}: a line above starts in the first column and is no key"
done
sed '2s/^# //' "$GITLAB" >"$T/uncommented.yml"
if top_level_ok "$T/uncommented.yml" 2>/dev/null; then fail "check does not find a comment without #"; fi

# Both Azure pipelines map the gateway variables and pass them to Docker by name only.
azure_gateway_ok() {
  local file="$1" name
  for name in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL; do
    awk -v name="$name" '$0 == "      " name ": $(" name ")" { found = 1 }
                         END { exit !found }' "$file" || return 1
    grep -qF -- "-e $name" "$file" || return 1
  done
}
for file in "$AZURE_AGENT" "$ROOT/azure/agent.yml"; do
  azure_gateway_ok "$file" || fail "${file#"$ROOT"/}: gateway variables are not mapped and forwarded"
done
sed '/ANTHROPIC_AUTH_TOKEN: $(ANTHROPIC_AUTH_TOKEN)/d' "$AZURE_AGENT" >"$T/broken-azure-mapping.yml"
if azure_gateway_ok "$T/broken-azure-mapping.yml"; then fail "check does not find a missing Azure variable mapping"; fi
sed 's/-e ANTHROPIC_MODEL//g' "$ROOT/azure/agent.yml" >"$T/broken-azure-forwarding.yml"
if azure_gateway_ok "$T/broken-azure-forwarding.yml"; then fail "check does not find missing Azure Docker forwarding"; fi

# Execute the actual inline Azure scripts with a Docker stub. This proves matching unresolved
# macros are omitted, while resolved and explicitly empty values retain their semantics.
azure_run_block() {
  awk '
    index($0, "  - script: |") == 1 { capturing = 1; script = ""; found = 0; next }
    capturing && substr($0, 1, 6) == "      " {
      line = substr($0, 7)
      script = script line "\n"
      if (line ~ /docker run --rm/) found = 1
      next
    }
    capturing && found { printf "%s", script; emitted = 1; exit }
    capturing { capturing = 0; script = ""; found = 0 }
    END { if (capturing && found && !emitted) printf "%s", script }
  ' "$1"
}
cat >"$T/docker" <<'AZURE_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$AZURE_ARGS"
: >"$AZURE_CONTAINER_ENV"
while (( $# > 0 )); do
  if [[ "$1" == "-e" ]]; then
    name="$2"
    shift 2
    if [[ "$name" == *=* ]]; then
      printf '%s\n' "$name" >>"$AZURE_CONTAINER_ENV"
    elif [[ -n "${!name+x}" ]]; then
      printf '%s=%s\n' "$name" "${!name}" >>"$AZURE_CONTAINER_ENV"
    fi
  else
    shift
  fi
done
AZURE_DOCKER
chmod +x "$T/docker"
run_azure_case() {
  local file="$1"
  shift
  azure_run_block "$file" >"$T/azure-run.sh"
  [[ -s "$T/azure-run.sh" ]] || fail "${file#"$ROOT"/}: Azure Docker script not found"
  env -i PATH="$T:$PATH" AZURE_ARGS="$T/azure-args" \
    AZURE_CONTAINER_ENV="$T/azure-container-env" "$@" bash "$T/azure-run.sh"
}
for file in "$AZURE_AGENT" "$ROOT/azure/agent.yml"; do
  run_azure_case "$file" 'ANTHROPIC_API_KEY=$(ANTHROPIC_API_KEY)' 'ANTHROPIC_AUTH_TOKEN=$(ANTHROPIC_AUTH_TOKEN)' 'ANTHROPIC_BASE_URL=$(ANTHROPIC_BASE_URL)' 'ANTHROPIC_MODEL=$(ANTHROPIC_MODEL)'
  for name in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL; do
    if grep -qF -- "$name=" "$T/azure-container-env"; then
      fail "${file#"$ROOT"/}: unresolved $name macro reached Docker"
    fi
  done

  run_azure_case "$file" ANTHROPIC_API_KEY=api-secret ANTHROPIC_AUTH_TOKEN=bearer-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model
  for expected in ANTHROPIC_API_KEY=api-secret ANTHROPIC_AUTH_TOKEN=bearer-secret ANTHROPIC_BASE_URL=https://gateway.example ANTHROPIC_MODEL=team/model; do
    grep -qxF -- "$expected" "$T/azure-container-env" || fail "${file#"$ROOT"/}: resolved setting $expected did not reach Docker"
  done
  if grep -qF 'api-secret' "$T/azure-args" || grep -qF 'bearer-secret' "$T/azure-args" || grep -qF 'gateway.example' "$T/azure-args" || grep -qF 'team/model' "$T/azure-args"; then
    fail "${file#"$ROOT"/}: setting value appeared in Docker arguments"
  fi

  run_azure_case "$file" ANTHROPIC_API_KEY= ANTHROPIC_AUTH_TOKEN= ANTHROPIC_BASE_URL= ANTHROPIC_MODEL=
  for name in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL; do
    grep -qxF -- "$name=" "$T/azure-container-env" || fail "${file#"$ROOT"/}: explicitly empty $name was not preserved"
  done

  run_azure_case "$file" 'ANTHROPIC_MODEL=$(ANOTHER_VARIABLE)'
  grep -qxF -- 'ANTHROPIC_MODEL=$(ANOTHER_VARIABLE)' "$T/azure-container-env" || fail "${file#"$ROOT"/}: a non-matching macro was unexpectedly removed"
done

jq -e . "$CONFIG" >/dev/null || fail "renovate/config.json is not JSON"
# GitLab expands $NAME in the value of a variable: the config must not hold a dollar sign.
if grep -q '\$' "$CONFIG"; then fail "renovate/config.json holds a \$, GitLab would expand it"; fi

for file in "$GITLAB" "$AZURE_RENOVATE"; do
  same_config "$file" || fail "${file#"$ROOT"/}: RENOVATE_CONFIG differs from renovate/config.json"
done

# A broken copy proves that the check finds a difference.
sed 's/"prConcurrentLimit": 5/"prConcurrentLimit": 6/' "$GITLAB" >"$T/broken.yml"
if same_config "$T/broken.yml"; then fail "check does not find a changed rule"; fi
sed '/RENOVATE_CONFIG: |/,$d' "$GITLAB" >"$T/none.yml"
if same_config "$T/none.yml"; then fail "check does not find a missing RENOVATE_CONFIG"; fi

# One Renovate image, pinned to version and digest, everywhere.
renovate_images="$(grep -ho 'ghcr.io/renovatebot/renovate:[^ ]*' "$GITLAB" "$AZURE_RENOVATE" \
  "$ROOT/.gitlab-ci.yml" "$ROOT/.github/workflows/renovate.yml" | sort -u)"
[[ "$(printf '%s\n' "$renovate_images" | wc -l | tr -d ' ')" == "1" ]] \
  || fail "the pipelines pin different Renovate images: $renovate_images"
[[ "$renovate_images" =~ ^ghcr\.io/renovatebot/renovate:[0-9]+\.[0-9]+\.[0-9]+@sha256:[a-f0-9]{64}$ ]] \
  || fail "Renovate image not pinned to version and digest: $renovate_images"

# The agent runs the published image of the current version.
version="$(head -n 1 "$ROOT/VERSION")"
for file in "$GITLAB" "$AZURE_AGENT"; do
  images="$(grep -o 'ghcr.io/thorsten/maintenance-agent:[^ ]*' "$file" | sort -u)"
  [[ "$images" == "ghcr.io/thorsten/maintenance-agent:$version" ]] \
    || fail "${file#"$ROOT"/}: image is not the one of version $version: $images"
done
includes="$(grep -o 'thorsten/maintenance-agent/v[0-9.]*/gitlab/' "$GITLAB" | sort -u)"
[[ "$includes" == "thorsten/maintenance-agent/v$version/gitlab/" ]] \
  || fail "gitlab template: include address is not the one of version $version: $includes"

# The jobs list or repair the merge requests, they do not work on the checkout.
[[ "$(grep -c 'GIT_STRATEGY: none' "$GITLAB")" == "2" ]] || fail "gitlab template: a job clones the project"
grep -q -- '- checkout: none' "$AZURE_AGENT" || fail "azure agent: checks out the repo"
grep -q -- '- checkout: none' "$AZURE_RENOVATE" || fail "azure renovate: checks out the repo"
# Without MAINT_MODE the templates only list. The ${...} is meant literally.
# shellcheck disable=SC2016
grep -qF 'MAINT_MODE="${MAINT_MODE:-list}"' "$GITLAB" || fail "gitlab template: MAINT_MODE has no default list"
# shellcheck disable=SC2016
grep -qF 'MAINT_MODE="${MAINT_MODE:-list}"' "$AZURE_AGENT" || fail "azure agent: MAINT_MODE has no default list"

echo "Templates test passed"
