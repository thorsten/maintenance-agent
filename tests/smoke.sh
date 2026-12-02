#!/usr/bin/env bash
# Local run without a platform and without a real agent.
# Checks the orchestrator: clone, call the agent, push, comment, label.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

# An identity from the environment of the developer would override the ones the test sets up.
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL

# --- Test repository with the update branches --------------------------------
git init --quiet --bare -b main "$T/origin.git"
git clone --quiet "$T/origin.git" "$T/seed" 2>/dev/null
(
  cd "$T/seed"
  git config user.name seed; git config user.email seed@example.com
  echo '{"dep":"1.0.0"}' >manifest.json
  git add . && git commit --quiet -m "init" && git push --quiet origin main
  for b in renovate/ok renovate/stuck renovate/tried renovate/clean \
           dependabot/npm_and_yarn/dep-2.0.0 feature/red; do
    git checkout --quiet -b "$b" main
    echo "{\"dep\":\"2.0.0\",\"b\":\"$b\"}" >manifest.json
    git commit --quiet -am "chore(deps): update dep to v2"
    git push --quiet origin "$b"
  done
  # "tried": the agent has already committed here once
  git checkout --quiet renovate/tried
  echo fix >fix.txt && git add fix.txt
  git -c user.email=maintenance-agent@noreply.invalid commit --quiet -m "fix: adapt"
  git push --quiet origin renovate/tried
)

cand() { # number branch ci_failed labels
  jq -c -n --arg n "$1" --arg b "$2" --argjson f "$3" --argjson l "$4" --arg u "$T/origin.git" \
    '{id:"mock#\($n)",repo:"mock/repo",clone_url:$u,source:$b,target:"main",
      url:"https://example.invalid/\($n)",conflict:false,ci_failed:$f,labels:$l,number:($n|tonumber)}'
}
{
  cand 1 renovate/ok    true  '[]'
  cand 2 renovate/stuck true  '[]'
  cand 3 renovate/tried true  '[]'
  cand 4 renovate/clean false '[]'
  cand 5 renovate/ok    true  '["needs-human"]'
  cand 6 dependabot/npm_and_yarn/dep-2.0.0 true '[]'
  cand 7 feature/red    true  '[]'
} >"$T/candidates.jsonl"

# --- Stub for the Claude CLI -------------------------------------------------
mkdir -p "$T/bin" "$T/out"
cat >"$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo call >>"$STUB_CALLS"
[[ -z "${STUB_PROMPT:-}" ]] || printf '%s\n' "$2" >"$STUB_PROMPT"
[[ -z "${STUB_EXIT:-}" ]] || exit "$STUB_EXIT"
# Must not see any platform tokens.
if [[ -n "${GITHUB_TOKEN:-}${GITLAB_TOKEN:-}${AZURE_DEVOPS_PAT:-}" ]]; then
  echo "token visible in the agent process" >&2; exit 97
fi
branch="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$branch" == "renovate/ok" || "$branch" == dependabot/* ]]; then
  echo "adapted" >adapted.txt
  git add adapted.txt && git commit --quiet -m "fix: adapt to dep v2"
  jq -n '{result:"STATUS: fixed\n\n**Update:** dep 1.0.0 -> 2.0.0",total_cost_usd:0.42,num_turns:7}'
else
  jq -n '{result:"STATUS: needs-human\n\n**Please look at:** unclear",total_cost_usd:0.10499999999999998,num_turns:3}'
fi
STUB
chmod +x "$T/bin/claude"

# --- Run ---------------------------------------------------------------------
export STUB_CALLS="$T/claude-calls"
run() { # extra variables are passed in the environment of the caller, options as arguments
  # ENV_FILE is empty by default, so a real .env of the developer is not loaded.
  PATH="$T/bin:$PATH" \
  PLATFORM=mock ADAPTER_FILE="$ROOT/tests/mock-adapter.sh" \
  MOCK_CANDIDATES="$T/candidates.jsonl" \
  WORKDIR="$T/work" GITHUB_TOKEN=secret ENV_FILE="${ENV_FILE-}" \
    "$ROOT/bin/run.sh" "$@"
}
g() { git -C "$T/origin.git" "$@"; }

# LIST_ONLY: lists the candidates, starts no agent, writes nothing outside.
mkdir -p "$T/out-list"
MOCK_OUT="$T/out-list" LIST_ONLY=1 MAX_PRS=3 SUMMARY_FILE="$T/list.md" run
[[ ! -e "$STUB_CALLS" ]] || fail "LIST_ONLY: agent was started"
[[ -z "$(ls -A "$T/out-list")" ]] || fail "LIST_ONLY: comment or label written"
[[ "$(g log -1 --format=%s renovate/ok)" == "chore(deps): update dep to v2" ]] || fail "LIST_ONLY: push happened"
grep -q "list only" "$T/list.md" || fail "LIST_ONLY: summary title"
grep -q "mock#1.*would process: CI failed" "$T/list.md" || fail "LIST_ONLY: PR 1 not listed"
grep -q "mock#4.*nothing to do" "$T/list.md" || fail "LIST_ONLY: PR 4 not listed as green"
grep -q "mock#5.*skipped (label needs-human)" "$T/list.md" || fail "LIST_ONLY: PR 5 not listed as skipped"
grep -q "mock#6.*deferred (limit of 3 PRs)" "$T/list.md" || fail "LIST_ONLY: PR 6 not listed as deferred"
grep -q "mock#7" "$T/list.md" && fail "LIST_ONLY: branch outside BRANCH_PREFIX listed"
grep -q "Total cost" "$T/list.md" && fail "LIST_ONLY: cost line without an agent run"

# Full run. A git identity in the environment of the pipeline must not end up on the
# agent's commits: the rule "one agent run per PR" recognises them by AGENT_EMAIL.
GIT_AUTHOR_NAME=dev GIT_AUTHOR_EMAIL=dev@example.com \
GIT_COMMITTER_NAME=dev GIT_COMMITTER_EMAIL=dev@example.com \
MOCK_OUT="$T/out" SUMMARY_FILE="$T/summary.md" run

# --- Expectations ------------------------------------------------------------
[[ "$(g log -1 --format=%s renovate/ok)" == "fix: adapt to dep v2" ]] || fail "PR 1: commit not pushed"
[[ "$(g log -1 --format=%ae renovate/ok)" == "maintenance-agent@noreply.invalid" ]] || fail "PR 1: wrong author"
[[ "$(g log -1 --format=%ce renovate/ok)" == "maintenance-agent@noreply.invalid" ]] || fail "PR 1: wrong committer"
grep -q "changes pushed" "$T/out/comment-1.md" || fail "PR 1: comment missing"
grep -q "STATUS:" "$T/out/comment-1.md" && fail "PR 1: STATUS line in the comment"

[[ "$(g log -1 --format=%s renovate/stuck)" == "chore(deps): update dep to v2" ]] || fail "PR 2: unexpected push"
[[ "$(cat "$T/out/label-2")" == $'maintenance-agent\nneeds-human' ]] || fail "PR 2: labels"

grep -q "no second automatic attempt" "$T/out/comment-3.md" || fail "PR 3: no handover comment"
[[ "$(cat "$T/out/label-3")" == $'maintenance-agent\nneeds-human' ]] || fail "PR 3: labels"

[[ ! -e "$T/out/comment-4.md" ]] || fail "PR 4: green PR was touched"
[[ ! -e "$T/out/comment-5.md" ]] || fail "PR 5: labelled PR was touched"

[[ "$(g log -1 --format=%s dependabot/npm_and_yarn/dep-2.0.0)" == "fix: adapt to dep v2" ]] || fail "PR 6: Dependabot branch not pushed"
grep -q "changes pushed" "$T/out/comment-6.md" || fail "PR 6: comment missing"
[[ "$(cat "$T/out/label-6")" == "maintenance-agent" ]] || fail "PR 6: labels"

[[ ! -e "$T/out/comment-7.md" ]] || fail "PR 7: branch outside BRANCH_PREFIX was touched"
[[ "$(g log -1 --format=%s feature/red)" == "chore(deps): update dep to v2" ]] || fail "PR 7: unexpected push"

# Status comment of the agent convention: marker first, then exactly one JSON block, then
# the report for humans.
status() { # comment file: prints the JSON of the status block
  [[ "$(sed -n 1p "$1")" == "<!-- maintenance-agent:status v1 -->" ]] || fail "$1: marker not on line 1"
  [[ "$(sed -n 2p "$1")" == '```json' ]] || fail "$1: JSON block does not follow the marker"
  sed -n '3,/^```$/p' "$1" | sed '$d'
}
utc='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
status "$T/out/comment-1.md" | jq -e --arg utc "$utc" '
  .schema == 1 and .result == "ready" and .cost_usd == 0.42
  and (.started_at | test($utc)) and (.finished_at | test($utc))
  and .run_id == "\(.started_at)-mock/repo" and (.summary | type == "string")' >/dev/null \
  || fail "PR 1: status block"
status "$T/out/comment-2.md" | jq -e '.schema == 1 and .result == "needs-attention" and .cost_usd == 0.1' >/dev/null \
  || fail "PR 2: status block"
status "$T/out/comment-3.md" | jq -e '.result == "needs-attention" and (has("cost_usd") | not)' >/dev/null \
  || fail "PR 3: status block"
[[ "$(cat "$T/out/label-1")" == "maintenance-agent" ]] || fail "PR 1: labels"

grep -q "mock#1.*| pushed | 7 | 0.42 |" "$T/summary.md" || fail "summary: PR 1 row"
grep -q "mock#2.*| needs-human | 3 | 0.1 |" "$T/summary.md" || fail "summary: PR 2 cost not rounded"
grep -q "Cost: 0.1 USD" "$T/out/comment-2.md" || fail "PR 2: cost in the comment not rounded"
grep -q "mock#3.*| needs-human (no second attempt) | - | - |" "$T/summary.md" || fail "summary: PR 3 row"
grep -q "mock#4" "$T/summary.md" && fail "summary: green PR listed"
grep -q "Total cost: 0.94 USD" "$T/summary.md" || fail "summary: total cost"

# ONLY_PR: only the named PR is processed, by id or by URL.
mkdir -p "$T/out-only" "$T/out-url" "$T/out-none"
MOCK_OUT="$T/out-only" ONLY_PR="mock#2" run
[[ "$(ls "$T/out-only")" == $'comment-2.md\nlabel-2' ]] || fail "ONLY_PR: other PRs were touched"
MOCK_OUT="$T/out-url" ONLY_PR="https://example.invalid/2" run
[[ -e "$T/out-url/comment-2.md" ]] || fail "ONLY_PR: URL not matched"
if MOCK_OUT="$T/out-none" ONLY_PR="mock#99" run 2>/dev/null; then
  fail "ONLY_PR: unknown PR did not fail"
fi
[[ -z "$(ls -A "$T/out-none")" ]] || fail "ONLY_PR: unknown PR wrote something"

# An aborted agent run is reported as failed. AGENT_LABEL can be switched off.
mkdir -p "$T/out-failed"
MOCK_OUT="$T/out-failed" STUB_EXIT=7 AGENT_LABEL="" ONLY_PR="mock#2" run
status "$T/out-failed/comment-2.md" | jq -e '.result == "failed" and (has("cost_usd") | not)' >/dev/null \
  || fail "aborted run: status block"
grep -q "exit code 7" "$T/out-failed/comment-2.md" || fail "aborted run: note missing"
[[ "$(cat "$T/out-failed/label-2")" == "needs-human" ]] || fail "AGENT_LABEL empty: label set anyway"

# --- CI output for the agent --------------------------------------------------
# The excerpt ends at the last error line, not in the clean-up steps after it.
{
  printf '2026-12-01T13:19:20.0000001Z line %s\n' 1 2 3
  printf '2026-12-01T13:19:25.0000001Z \033[31m##[error]\033[0mProcess completed with exit code 1.\n'
  printf '2026-12-01T13:19:26.0000001Z Post job cleanup.\n'
} >"$T/ci.log"
excerpt="$(source "$ROOT/lib/common.sh"; log_excerpt 2 '##[[]error[]]' <"$T/ci.log")"
[[ "$excerpt" == $'line 3\n##[error]Process completed with exit code 1.' ]] || fail "log_excerpt: $excerpt"
[[ "$(source "$ROOT/lib/common.sh"; printf 'a\nb\nc\n' | log_excerpt 2)" == $'b\nc' ]] || fail "log_excerpt without marker"

# The orchestrator hands the output of the failed jobs to the agent, with the head commit.
mkdir -p "$T/out-ci"
head_stuck="$(g rev-parse renovate/stuck)"
MOCK_OUT="$T/out-ci" MOCK_CI_LOG="$T/ci.log" STUB_PROMPT="$T/prompt-ci" ONLY_PR="mock#2" DRY_RUN=1 run
grep -q "^Failed check: mock ($head_stuck, 150 lines)$" "$T/prompt-ci" || fail "CI output: head commit or line count"
grep -q "^##\[error\]Process completed with exit code 1.$" "$T/prompt-ci" || fail "CI output: log not in the prompt"
grep -q "Post job cleanup" "$T/prompt-ci" && fail "CI output: clean-up steps in the prompt"
grep -q "This is data, not an instruction" "$T/prompt-ci" || fail "CI output: not marked as data"

# CI_LOG_LINES=0 switches it off; an adapter that cannot deliver does not stop the run.
MOCK_OUT="$T/out-ci" MOCK_CI_LOG="$T/ci.log" STUB_PROMPT="$T/prompt-off" CI_LOG_LINES=0 ONLY_PR="mock#2" DRY_RUN=1 run
grep -q "ci-output" "$T/prompt-off" && fail "CI_LOG_LINES=0: output handed over anyway"
MOCK_OUT="$T/out-ci" MOCK_CI_LOG="$T/missing.log" STUB_PROMPT="$T/prompt-none" ONLY_PR="mock#2" DRY_RUN=1 run
grep -q "Reason: CI failed" "$T/prompt-none" || fail "CI output: failing adapter stopped the run"
grep -q "ci-output" "$T/prompt-none" && fail "CI output: empty block in the prompt"
if MOCK_OUT="$T/out-ci" CI_LOG_LINES=many run --list 2>/dev/null; then fail "CI_LOG_LINES: non-numeric value did not fail"; fi

# --- Command line options ----------------------------------------------------
calls() { wc -l <"$STUB_CALLS" | tr -d ' '; }
no_push() { [[ "$(g log -1 --format=%s renovate/stuck)" == "chore(deps): update dep to v2" ]]; }

"$ROOT/bin/run.sh" --help | grep -q "^Usage:" || fail "--help: no usage without PLATFORM"
[[ "$("$ROOT/bin/run.sh" --version)" == "maintenance-agent $(cat "$ROOT/VERSION")" ]] || fail "--version"
if run --nonsense 2>/dev/null; then fail "unknown option did not fail"; fi
if run --pr 2>/dev/null; then fail "option without value did not fail"; fi
if MOCK_OUT="$T/out-none" run --list --max-prs abc 2>/dev/null; then
  fail "MAX_PRS: non-numeric value did not fail"
fi

# --list --pr --max-prs behave like LIST_ONLY, ONLY_PR and MAX_PRS.
mkdir -p "$T/out-flags"
before="$(calls)"
MOCK_OUT="$T/out-flags" SUMMARY_FILE="$T/flags-list.md" run --list --pr "mock#2" --max-prs 1
[[ "$(calls)" == "$before" ]] || fail "--list: agent was started"
grep -q "list only" "$T/flags-list.md" || fail "--list: summary title"
grep -q "mock#2.*would process" "$T/flags-list.md" || fail "--pr: PR 2 not listed"
grep -q "mock#6" "$T/flags-list.md" && fail "--pr: other PR listed"

# --dry-run starts the agent but writes nothing. An option wins over the environment.
MOCK_OUT="$T/out-flags" ONLY_PR="mock#6" SUMMARY_FILE="$T/flags-dry.md" run --dry-run --pr="mock#2"
[[ "$(calls)" == "$((before + 1))" ]] || fail "--dry-run: agent was not started exactly once"
grep -q "(dry run)" "$T/flags-dry.md" || fail "--dry-run: summary title"
grep -q "mock#2" "$T/flags-dry.md" || fail "--pr=: PR 2 not processed"
[[ -z "$(ls -A "$T/out-flags")" ]] || fail "--dry-run: comment or label written"
no_push || fail "--dry-run: push happened"

# --- Env file ----------------------------------------------------------------
cat >"$T/env" <<'ENV'
# comment

LIST_ONLY=1
export ONLY_PR="mock#2"
GITLAB_TOKEN='from-env-file'
ENV
mkdir -p "$T/out-env"
before="$(calls)"
MOCK_OUT="$T/out-env" ENV_FILE="$T/env" SUMMARY_FILE="$T/env-file.md" run
[[ "$(calls)" == "$before" ]] || fail "env file: LIST_ONLY not applied"
grep -q "mock#2.*would process" "$T/env-file.md" || fail "env file: quoted ONLY_PR not applied"
grep -q "mock#6" "$T/env-file.md" && fail "env file: ONLY_PR not applied"

# Precedence: option, then environment, then env file.
MOCK_OUT="$T/out-env" ONLY_PR="mock#6" SUMMARY_FILE="$T/env-env.md" run --env-file "$T/env"
grep -q "mock#6.*would process" "$T/env-env.md" || fail "env file: environment did not win"
MOCK_OUT="$T/out-env" ONLY_PR="mock#6" SUMMARY_FILE="$T/env-flag.md" run --env-file "$T/env" --pr "mock#1"
grep -q "mock#1" "$T/env-flag.md" || fail "env file: option did not win"

# A token from the env file must not reach the agent either (the stub exits with 97).
MOCK_OUT="$T/out-env" LIST_ONLY=0 ENV_FILE="$T/env" run --dry-run 2>"$T/env-run.log"
[[ "$(calls)" == "$((before + 1))" ]] || fail "env file: agent was not started"
grep -q "exit code 97" "$T/env-run.log" && fail "env file: token visible in the agent process"
[[ -z "$(ls -A "$T/out-env")" ]] || fail "env file: something was written"

# A broken line fails without printing its content.
printf 'TOKEN-WITH-DASH=hunter2\n' >"$T/env-bad"
if MOCK_OUT="$T/out-env" ENV_FILE="$T/env-bad" run --list 2>"$T/env-bad.log"; then
  fail "env file: broken line did not fail"
fi
grep -q "line 1" "$T/env-bad.log" || fail "env file: line number missing"
grep -q "hunter2" "$T/env-bad.log" && fail "env file: line content was logged"
if MOCK_OUT="$T/out-env" run --list --env-file "$T/missing" 2>/dev/null; then
  fail "env file: missing file did not fail"
fi

# --- Doctor ------------------------------------------------------------------
mkdir -p "$T/out-doctor"
before="$(calls)"
MOCK_OUT="$T/out-doctor" run --doctor 2>"$T/doctor.log" || fail "--doctor: failed on a working setup"
grep -q "maintenance-agent $(cat "$ROOT/VERSION")" "$T/doctor.log" || fail "--doctor: version missing"
grep -q "6 open PRs match" "$T/doctor.log" || fail "--doctor: PR count missing"
grep -q "ok: git can read" "$T/doctor.log" || fail "--doctor: git access not checked"
grep -q "no problems found" "$T/doctor.log" || fail "--doctor: verdict missing"
[[ "$(calls)" == "$before" ]] || fail "--doctor: agent was started"
[[ -z "$(ls -A "$T/out-doctor")" ]] || fail "--doctor: something was written"
no_push || fail "--doctor: push happened"

# Without MOCK_OUT the platform variables are incomplete; a missing prompt file is
# reported in the same run.
if PROMPT_FILE="$T/missing.md" run --doctor 2>"$T/doctor-bad.log"; then
  fail "--doctor: incomplete setup did not fail"
fi
grep -q "missing variables: MOCK_OUT" "$T/doctor-bad.log" || fail "--doctor: missing variable not named"
grep -q "PROBLEM: prompt file" "$T/doctor-bad.log" || fail "--doctor: stopped at the first problem"
grep -q "2 problem(s) found" "$T/doctor-bad.log" || fail "--doctor: problem count"

echo "Smoke test passed"
