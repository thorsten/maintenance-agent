# GitHub Action Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Other repos run the Maintenance Agent with one workflow step, `uses: thorsten/maintenance-agent@v0.6.0`, and this repo's own nightly run uses the same action.

**Architecture:** `action.yml` in the repo root is a composite action with two steps and no logic: create the GitHub App token, then call `scripts/action.sh`. The script checks the inputs, picks the image from the `VERSION` file checked out with the action, and starts either `docker run` (shared mode) or `bin/run.sh` with `AGENT_IMAGE` (isolated mode). It is tested with stubs for `docker` and `bin/run.sh`.

**Tech Stack:** Bash, GitHub Actions (composite action), Docker CLI.

**Spec:** `docs/superpowers/specs/2026-12-04-github-action-design.md`

## Global Constraints

- Default image: `ghcr.io/thorsten/maintenance-agent:<first line of VERSION>`.
- The script gets its inputs as environment variables with the prefix `MA_`: `MA_TOKEN`, `MA_OWNER`, `MA_ANTHROPIC_API_KEY`, `MA_MAX_PRS`, `MA_DRY_RUN`, `MA_LIST_ONLY`, `MA_ONLY_PR`, `MA_ISOLATED`, `MA_IMAGE`, `MA_PASS_ENV`.
- Boolean inputs: `true` is on, `false` and empty are off, anything else is an error. (Empty has to be off: on a scheduled run a workflow's `inputs.*` are empty.)
- Variables reach `docker` by name only (`-e NAME`), never as `-e NAME=value`, except `SUMMARY_FILE`, which is no secret.
- Fixed list of passed variables, in this order: `PLATFORM`, `GITHUB_TOKEN`, `GITHUB_OWNER`, `MAX_PRS`, `DRY_RUN`, `LIST_ONLY`, `ONLY_PR`, `BRANCH_PREFIX`, `MAX_TURNS`, `CI_LOG_LINES`, `NEEDS_HUMAN_LABEL`, `AGENT_LABEL`, `REPORT_LANGUAGE`, `ALLOWED_TOOLS`, `AGENT_NAME`, `AGENT_EMAIL`, `GITHUB_SEARCH_SCOPE`, `GITHUB_API`, `GITHUB_GRAPHQL_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`. A variable is passed if it is set, also when it is empty (`AGENT_LABEL=` means "no label").
- The only mount in the shared mode is the summary directory. Never the Docker socket.
- Actions are pinned to commit SHAs: `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`, `actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0`. No other action.
- No `${{ }}` inside a `run:` block.
- Not edited: `bin/run.sh`, `lib/`, `adapters/`, `prompts/`, `scripts/release.sh`, `VERSION`, released sections of `CHANGELOG.md`, the line `id="release"` in `site/index.html`, the schedule, permissions and concurrency group of `agent.yml`.
- Bash conventions from `AGENTS.md`. Website: no inline style or script, no external resource.
- Commits: conventional commits, hook active, never `--no-verify`, each message ends with `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`.
- Do not push, do not start a workflow, do not cut a release.

## Review Focus

1. **Scheduled run**: the manual inputs of `agent.yml` are empty then. Empty boolean inputs must mean "off", not stop the nightly run. Test in Task 1.
2. **Secrets in a command line**: the token and the API key must not appear in the arguments of `docker`. Test in Task 1.
3. **A variable that is set but empty** (`AGENT_LABEL=`) has a meaning of its own and must reach the container; an unset one must not be passed as empty. Test in Task 1.
4. **A failed run**: the summary still reaches the job summary and the step fails with the run's exit code. Test in Task 1.
5. **`pass-env` as people type it**: spaces after commas, a trailing comma, a name that is not set, a value that is not a name. Test in Task 1.

## File Structure

| File | Responsibility |
|---|---|
| `scripts/action.sh` (new) | Inputs to environment, image choice, start of the run, summary |
| `tests/action.sh` (new) | Test of that script with stubs |
| `action.yml` (new) | Interface of the action; token step and script call |
| `.github/workflows/agent.yml` | Uses the action instead of its own steps |
| `.github/workflows/ci.yml`, `AGENTS.md` | New check, new rules |
| `README.md`, `site/index.html` | The action as the recommended way on GitHub |

---

### Task 1: `scripts/action.sh`

**Files:**
- Create: `scripts/action.sh`, `tests/action.sh`
- Modify: `.github/workflows/ci.yml`, `AGENTS.md` (section "Checks")

**Interfaces:**
- Produces: `scripts/action.sh`, no arguments. Reads the `MA_*` variables from Global Constraints, `RUNNER_TEMP` and `GITHUB_STEP_SUMMARY`. Takes the repo root from its own location. Exit code: that of the run; 1 with a message `maintenance-agent action: …` on stderr for a refused input, before anything is started.

- [ ] **Step 1: Write the failing test**

Create `tests/action.sh`, mode 755:

```bash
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
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bash tests/action.sh`
Expected: fails with `cp: … scripts/action.sh: No such file or directory`.

- [ ] **Step 3: Write the script**

Create `scripts/action.sh`, mode 755:

```bash
#!/usr/bin/env bash
# The run behind the GitHub Action (action.yml): turns the inputs of the action into the
# environment of bin/run.sh and starts it, in the image that belongs to this version.
#
# Inputs, set by action.yml as environment variables:
#   MA_TOKEN              token of the GitHub App
#   MA_OWNER              user or organisation whose repos are searched
#   MA_ANTHROPIC_API_KEY  optional; the model access can come from the environment instead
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
  ANTHROPIC_MODEL
)

[[ -n "${MA_TOKEN:-}" ]] || die "no token: the step that creates the app token gave none"
[[ -n "${MA_OWNER:-}" ]] || die "input 'owner' is empty"
dry_run="$(flag dry-run "${MA_DRY_RUN:-}")"
list_only="$(flag list-only "${MA_LIST_ONLY:-}")"
isolated="$(flag isolated "${MA_ISOLATED:-}")"

IFS=, read -r -a extra <<<"${MA_PASS_ENV:-}"
for name in ${extra[@]+"${extra[@]}"}; do
  name="${name//[[:space:]]/}"
  [[ -n "$name" ]] || continue
  [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
    || die "input 'pass-env': '$name' is not the name of a variable"
  PASSED+=("$name")
done

image="${MA_IMAGE:-}"
if [[ -z "$image" ]]; then
  version="$(head -n 1 "$ROOT/VERSION")"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION does not hold a version: '$version'"
  image="ghcr.io/thorsten/maintenance-agent:$version"
fi

export PLATFORM=github
export GITHUB_TOKEN="$MA_TOKEN"
export GITHUB_OWNER="$MA_OWNER"
export MAX_PRS="${MA_MAX_PRS:-5}"
[[ -n "$MAX_PRS" ]] || MAX_PRS=5
export DRY_RUN="$dry_run"
export LIST_ONLY="$list_only"
export ONLY_PR="${MA_ONLY_PR:-}"
if [[ -n "${MA_ANTHROPIC_API_KEY:-}" ]]; then
  export ANTHROPIC_API_KEY="$MA_ANTHROPIC_API_KEY"
fi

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
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bash tests/action.sh`
Expected: last line `Action test passed`.

Then: `bash -n scripts/action.sh tests/action.sh` (no output) and, if installed, `shellcheck scripts/action.sh tests/action.sh`.

- [ ] **Step 5: Add the test to CI and to the checks in `AGENTS.md`**

In `.github/workflows/ci.yml`, after the step "Image tags test":

```yaml
      - name: Action test
        run: bash tests/action.sh
```

In `AGENTS.md`, section "Checks", add to the code block after the `tests/image-tags.sh` line:

```bash
bash tests/action.sh                                 # must end with "Action test passed"
```

and append to the paragraph that starts "Every behaviour change in `bin/run.sh` gets a case" the sentence:

```
Every behaviour change in `scripts/action.sh` gets a case in `tests/action.sh`.
```

- [ ] **Step 6: Run all checks**

Run: `for t in smoke adapters release image-tags action; do bash tests/$t.sh 2>&1 | tail -1; done`
Expected: five "… passed" lines.

- [ ] **Step 7: Commit**

```bash
git add scripts/action.sh tests/action.sh .github/workflows/ci.yml AGENTS.md
git commit -m "build: add the script that runs the agent for the GitHub Action"
```

---

### Task 2: `action.yml` and this repo's own run

**Files:**
- Create: `action.yml`
- Modify: `.github/workflows/agent.yml` (the `steps:` of the job `agent`), `AGENTS.md` (sections "Architecture in brief", "Conventions")

**Interfaces:**
- Consumes: `scripts/action.sh` and its `MA_*` variables from Task 1.
- Produces: the action's inputs `app-client-id`, `app-private-key`, `anthropic-api-key`, `owner`, `max-prs`, `dry-run`, `list-only`, `only-pr`, `isolated`, `image`, `pass-env`.

- [ ] **Step 1: Write `action.yml`**

```yaml
name: Maintenance Agent
description: >-
  Makes Renovate and Dependabot pull requests mergeable: a Claude Code agent fixes merge
  conflicts and red CI, a human reviews and merges.

# The interface for other repos. The logic is in scripts/action.sh; further settings are
# environment variables on the step, see "GitHub Action" in the README.
inputs:
  app-client-id:
    description: Client ID of the GitHub App (not the App ID)
    required: true
  app-private-key:
    description: Private key of the GitHub App
    required: true
  anthropic-api-key:
    description: Anthropic API key. Leave empty if the model access comes from the environment of the step
    required: false
    default: ''
  owner:
    description: User or organisation whose repos are searched. Default is the owner of the calling repo
    required: false
    default: ''
  max-prs:
    description: Upper limit of pull requests per run
    required: false
    default: '5'
  dry-run:
    description: '"true": do not push, comment or label'
    required: false
    default: 'false'
  list-only:
    description: '"true": only list what would be processed, start no agent'
    required: false
    default: 'false'
  only-pr:
    description: Process only this pull request, "owner/repo#123" or its URL
    required: false
    default: ''
  isolated:
    description: '"true": run the agent in a container of its own that gets no platform token'
    required: false
    default: 'false'
  image:
    description: Docker image to use instead of the published image of this version
    required: false
    default: ''
  pass-env:
    description: Comma-separated names of further environment variables to hand to the run
    required: false
    default: ''

runs:
  using: composite
  steps:
    - uses: actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0
      id: token
      with:
        client-id: ${{ inputs.app-client-id }}
        private-key: ${{ inputs.app-private-key }}
        owner: ${{ inputs.owner || github.repository_owner }}

    - name: Maintenance Agent
      shell: bash
      env:
        MA_TOKEN: ${{ steps.token.outputs.token }}
        MA_OWNER: ${{ inputs.owner || github.repository_owner }}
        MA_ANTHROPIC_API_KEY: ${{ inputs.anthropic-api-key }}
        MA_MAX_PRS: ${{ inputs.max-prs }}
        MA_DRY_RUN: ${{ inputs.dry-run }}
        MA_LIST_ONLY: ${{ inputs.list-only }}
        MA_ONLY_PR: ${{ inputs.only-pr }}
        MA_ISOLATED: ${{ inputs.isolated }}
        MA_IMAGE: ${{ inputs.image }}
        MA_PASS_ENV: ${{ inputs.pass-env }}
      run: '"$GITHUB_ACTION_PATH/scripts/action.sh"'
```

- [ ] **Step 2: Let `agent.yml` use the action**

In `.github/workflows/agent.yml`, replace everything from the line `      - uses: actions/create-github-app-token@…` to the end of the file with:

```yaml
      # The action of this repo, with the image built above instead of the published one, so
      # the run matches the checkout. Every run exercises what other repos use.
      - name: Agent
        uses: ./
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
          max-prs: ${{ vars.MAINT_MAX_PRS || '5' }}
          dry-run: ${{ inputs.dry_run }}
          list-only: ${{ inputs.list_only }}
          only-pr: ${{ inputs.only_pr }}
          # Repository variable MAINT_AGENT_ISOLATED=1: the orchestrator runs on the runner and
          # starts the agent in a container of its own, which gets no platform token.
          isolated: ${{ vars.MAINT_AGENT_ISOLATED == '1' }}
          image: maintenance-agent
```

The lines above it (name, `on:`, permissions, concurrency, `runs-on`, the timeout with its comment, the checkout and "Build image") stay exactly as they are.

- [ ] **Step 3: Check both files as far as that is possible here**

```bash
grep -c "$(printf '\t')" action.yml .github/workflows/agent.yml          # 0 and 0
awk '{ match($0,/^ */); if (RLENGTH%2) print FILENAME ": odd indent " NR }' action.yml .github/workflows/agent.yml
grep -n 'uses:' action.yml .github/workflows/agent.yml
grep -n 'run:' action.yml .github/workflows/agent.yml
git diff main -- .github/workflows/agent.yml | grep '^[-+]' | grep -n 'cron\|permissions\|concurrency\|timeout' || echo "schedule, permissions, concurrency, timeout untouched"
```

Expected: no tab, no odd indent; `uses:` only `actions/checkout@3d3c42e…`, `actions/create-github-app-token@f418cff…` and `./`; the `run:` lines hold no `${{`; the last command prints the "untouched" line.

Check that every input of `action.yml` reaches the script and every `MA_*` name is one the script reads:

```bash
diff <(grep -o 'MA_[A-Z_]*' action.yml | sort -u) <(grep -o 'MA_[A-Z_]*' scripts/action.sh | sort -u) && echo "names agree"
diff <(sed -n '/^inputs:/,/^runs:/p' action.yml | grep -E '^  [a-z-]+:$' | tr -d ' :' | sort) \
     <(grep -o 'inputs\.[a-z-]*' action.yml | sed 's/inputs\.//' | sort -u) && echo "every input is used"
```

Expected: `names agree` and `every input is used`.

A YAML parser or `actionlint` is used if installed; neither may be downloaded. Without them, say in the result that both files were checked as text only.

- [ ] **Step 4: `AGENTS.md`**

In "Architecture in brief", after the bullet that starts "The pipelines (`.github/workflows/`, `.gitlab-ci.yml`, `azure/`) only build the image", insert the bullet:

```
- `action.yml` is the GitHub Action other repos use (`uses: thorsten/maintenance-agent@v…`); `.github/workflows/agent.yml` uses it too, as `./`. It holds no logic: that is in `scripts/action.sh`. Its inputs and the list of variables the script passes into the container (`PASSED`) are public interface. Renaming or removing one is a breaking change.
```

In "Conventions", replace the bullet

```
- New configuration: environment variable with a default at the top of `bin/run.sh` (or in the adapter's header comment) **and** a row in the README table.
```

with

```
- New configuration: environment variable with a default at the top of `bin/run.sh` (or in the adapter's header comment) **and** a row in the README table **and**, unless it only makes sense outside of GitHub, its name in `PASSED` in `scripts/action.sh` and in the list under "GitHub Action" in the README. Never pass the environment into the container wholesale.
```

- [ ] **Step 5: Run the checks**

Run: `for t in smoke adapters release image-tags action; do bash tests/$t.sh 2>&1 | tail -1; done`
Expected: five "… passed" lines.

- [ ] **Step 6: Commit**

```bash
git add action.yml .github/workflows/agent.yml AGENTS.md
git commit -m "feat: add a GitHub Action that runs the agent with the published image"
```

---

### Task 3: README and website

**Files:**
- Modify: `README.md` (sections "Layout", "Setup", new section "GitHub Action" before "Agent in a container of its own", "Known limitations", "Releases"), `site/index.html` (section "Try it")

**Interfaces:**
- Consumes: the inputs of `action.yml` and the list `PASSED` from Tasks 1 and 2.

- [ ] **Step 1: README, "Layout"**

After the row for `bin/run.sh`, insert:

```markdown
| `action.yml`, `scripts/action.sh` | GitHub Action for other repos and the run behind it |
```

After the row for `tests/adapters.sh`, insert:

```markdown
| `tests/action.sh` | Checks the run behind the action with a stub of Docker |
```

- [ ] **Step 2: README, "Setup", GitHub**

Replace the bullet

```markdown
- In this repo: variable `MAINT_APP_CLIENT_ID` (the Client ID of the app, not the App ID), secrets `MAINT_APP_PRIVATE_KEY` and `ANTHROPIC_API_KEY`.
```

with

```markdown
- In the repo that runs the agent: variable `MAINT_APP_CLIENT_ID` (the Client ID of the app, not the App ID), secrets `MAINT_APP_PRIVATE_KEY` and `ANTHROPIC_API_KEY`.
- That repo needs one workflow that uses the [GitHub Action](#github-action). A copy of this repo is only needed to change the prompt or the adapters, or to run Renovate with the rules in `renovate/config.js`; its workflows then use the same variable and secrets.
```

- [ ] **Step 3: README, new section "GitHub Action"**

Directly before the heading `## Agent in a container of its own`, insert:

````markdown
## GitHub Action

On GitHub the agent runs from any repo with one workflow, without a copy of this repo:

```yaml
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
      - uses: thorsten/maintenance-agent@v0.6.0
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

The action creates the token of the GitHub App, pulls the Docker image published for its own version and runs the agent in it. Use a release tag, or a commit SHA that Renovate or Dependabot raises for you. With `@main` the action code of `main` runs in the image of the last release.

| Input | Default | Meaning |
|---|---|---|
| `app-client-id` | required | Client ID of the GitHub App |
| `app-private-key` | required | Private key of the GitHub App |
| `anthropic-api-key` | – | Anthropic API key. Empty: the model access comes from the environment, see below |
| `owner` | owner of the calling repo | User or organisation whose repos are searched |
| `max-prs` | `5` | `MAX_PRS` |
| `dry-run` | `false` | `true`: `DRY_RUN=1` |
| `list-only` | `false` | `true`: `LIST_ONLY=1` |
| `only-pr` | – | `ONLY_PR` |
| `isolated` | `false` | `true`: the agent runs in a [container of its own](#agent-in-a-container-of-its-own) |
| `image` | the published image of this version | Another image, e.g. one of your own with another PHP version |
| `pass-env` | – | Comma-separated names of further variables for the run |

`dry-run`, `list-only` and `isolated` take `true` or `false`; an empty value counts as `false`, anything else stops the step.

**Further settings.** Every other [setting](#configuration) is an environment variable on the step:

```yaml
      - uses: thorsten/maintenance-agent@v0.6.0
        env:
          REPORT_LANGUAGE: German
          MAX_TURNS: '60'
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

The container does not get the environment of the job. It gets these variables, each only if it is set: `BRANCH_PREFIX`, `MAX_TURNS`, `CI_LOG_LINES`, `NEEDS_HUMAN_LABEL`, `AGENT_LABEL`, `REPORT_LANGUAGE`, `ALLOWED_TOOLS`, `AGENT_NAME`, `AGENT_EMAIL`, `GITHUB_SEARCH_SCOPE`, `GITHUB_API`, `GITHUB_GRAPHQL_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_BASE_URL` and `ANTHROPIC_MODEL`, plus what the inputs set. A variable that is set to nothing is passed as empty, which for `AGENT_LABEL` means "no label". For anything else, such as the variables Claude Code needs for Bedrock, Vertex or Foundry, name the variables in `pass-env`.

**Isolated.** With `isolated: true` the orchestrator runs on the runner and starts the agent in a container of its own, which gets the model access and no platform token. `AGENT_ENV` and `AGENT_NETWORK` apply as described in the next section; `pass-env` plays no part there.

**Run summary.** The table of the run (PR, outcome, turns, cost) appears as the job summary.
````

- [ ] **Step 4: README, "Known limitations" and "Releases"**

Add as the last bullet of "Known limitations":

```markdown
- **The GitHub Action has only run in this repo,** where the nightly workflow uses it with an image built from the checkout. With the published image, and with `isolated: true`, it has not run on a runner yet. Do the first run with `dry-run: true`.
```

In "Releases", in the sentence that starts "A breaking change is one that requires action", replace

```
a renamed or removed environment variable or option, a changed default,
```

with

```
a renamed or removed environment variable or option, a renamed or removed input of the GitHub Action or a variable it no longer passes on, a changed default,
```

- [ ] **Step 5: Website**

In `site/index.html`, replace the paragraph

```html
      <p class="text">For the nightly runs, the <a href="https://github.com/thorsten/maintenance-agent#setup">setup guide</a> lists the tokens and pipeline schedules for each platform.</p>
```

with

```html
      <p class="text">For the nightly runs on GitHub, one step in a scheduled workflow of your own is enough. The action creates the token of your GitHub App and runs the agent in the published image:</p>
      <div class="command">
        <pre><code id="action-command">- uses: thorsten/maintenance-agent@v0.6.0
  with:
    app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
    app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
    anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}</code></pre>
        <button type="button" class="copy" data-copy="action-command" hidden>Copy</button>
        <span class="copy-status" role="status"></span>
      </div>
      <p class="text">The <a href="https://github.com/thorsten/maintenance-agent#github-action">README</a> has the complete workflow and every input. For GitLab and Azure DevOps, the <a href="https://github.com/thorsten/maintenance-agent#setup">setup guide</a> lists the tokens and pipeline schedules.</p>
```

- [ ] **Step 6: Check**

```bash
grep -c 'id="action-command"' site/index.html                 # 1
git diff main -- site/index.html | grep '^+' | grep -n 'style=\|<script\|onclick=\|src="http' || echo "nothing inline or external added"
git diff main -- site/index.html | grep 'id="release"' || echo "release line untouched"
# every input of action.yml has a row in the README table
for i in $(sed -n '/^inputs:/,/^runs:/p' action.yml | grep -E '^  [a-z-]+:$' | tr -d ' :'); do grep -q "^| \`$i\` " README.md || echo "missing in README: $i"; done
# every passed variable that is not set by an input is named in the README section
for v in BRANCH_PREFIX MAX_TURNS CI_LOG_LINES NEEDS_HUMAN_LABEL AGENT_LABEL REPORT_LANGUAGE ALLOWED_TOOLS AGENT_NAME AGENT_EMAIL GITHUB_SEARCH_SCOPE GITHUB_API GITHUB_GRAPHQL_URL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL; do
  sed -n '/^## GitHub Action/,/^## Agent in a container/p' README.md | grep -q "\`$v\`" || echo "missing in README: $v"
done
for t in smoke adapters release image-tags action; do bash tests/$t.sh 2>&1 | tail -1; done
```

Expected: `1`, the two "nothing…" and "untouched" lines, no "missing" line, five "… passed" lines.

- [ ] **Step 7: Commit**

```bash
git add README.md site/index.html
git commit -m "docs: describe the GitHub Action as the way to run the agent on GitHub"
```

---

## After the last task

Report to the maintainer:

1. What was verified locally (the five test scripts, the text checks) and what was not (`action.yml` on a runner, the token step inside the action, `uses: ./`).
2. The first proof after the merge: start the workflow "Maintenance agent" by hand with `dry_run` ticked, then with `list_only`.
3. The examples name `v0.6.0`, which does not exist until the next release.
