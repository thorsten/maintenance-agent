#!/usr/bin/env bash
# shellcheck disable=SC2317  # the stub and its routes are only called from the sourced adapters
# Checks the adapters against sample API responses in tests/fixtures/<platform>/.
# `curl` is replaced by a function that answers from those files, so nothing leaves the machine.
# The samples are written after the API documentation of the platforms, not recorded from them.
# The adapters are sourced one after the other into this shell: each replaces the functions of
# the one before. Needs jq and bash.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$ROOT/tests/fixtures"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

# eq <actual> <expected> <what>
eq() {
  [[ "$1" == "$2" ]] || fail "$3: expected '$2', got '$1'"
}

# shellcheck disable=SC1090
source "$ROOT/lib/common.sh"

# --- Stub for curl -----------------------------------------------------------
# Logs "METHOD URL" to $T/calls and the arguments to $T/args, keeps the body of the last
# request that had one in $T/body and hands the URL to route_<platform>. An unknown URL
# fails like `curl -f` on a 404.
STUB=""
curl() {
  local arg url="" method="GET" prev="" stdin=0
  for arg in "$@"; do
    if [[ "$prev" == "-X" ]]; then method="$arg"; fi
    if [[ "$prev" == "-d" && "$arg" == "@-" ]]; then stdin=1; fi
    if [[ "$arg" == http://* || "$arg" == https://* ]]; then url="$arg"; fi
    prev="$arg"
  done
  [[ "$stdin" == "0" ]] || cat >"$T/body"
  printf '%s %s\n' "$method" "$url" >>"$T/calls"
  printf '%s\n' "$*" >>"$T/args"
  "route_$STUB" "$method" "$url" || { echo "stub: no answer for $method $url" >&2; return 22; }
}

reset() { : >"$T/calls"; : >"$T/args"; : >"$T/body"; }
calls() { grep -c -- "$1" "$T/calls" || true; }

# pad <file> <n> <jq path of the list> <jq filler>: the sample with its list filled up to
# <n> entries that match no prefix, i.e. a full page.
pad() {
  jq -c --argjson n "$2" "$3 |= (. + [range(\$n - length) | $4])" "$1"
}

# =============================================================================
# GitHub
# =============================================================================
route_github() {
  local method="$1" url="$2"
  case "$method $url" in
    "POST https://api.github.com/graphql")
      if [[ -n "${GH_ERRORS:-}" ]]; then
        cat "$FIX/github/search-errors.json"
      elif [[ "$(jq -r '.variables.after // ""' "$T/body")" == "" ]]; then
        if [[ -n "${GH_ONE_PAGE:-}" ]]; then
          jq '.data.search.pageInfo.hasNextPage = false' "$FIX/github/search-page1.json"
        else
          cat "$FIX/github/search-page1.json"
        fi
      elif [[ -n "${GH_ENDLESS:-}" ]]; then
        cat "$FIX/github/search-page1.json"
      else
        cat "$FIX/github/search-page2.json"
      fi ;;
    "GET https://api.github.com/repos/acme/shop/commits/"*"/check-runs?per_page=100")
      cat "$FIX/github/check-runs.json" ;;
    "GET https://api.github.com/repos/acme/shop/actions/jobs/9001/logs")
      [[ -z "${GH_NO_LOGS:-}" ]] || return 1
      cat "$FIX/github/job-9001.txt" ;;
    "GET https://api.github.com/repos/acme/shop/check-runs/"*"/annotations")
      cat "$FIX/github/annotations.json" ;;
    "POST https://api.github.com/repos/acme/shop/issues/12/comments") echo '{}' ;;
    "POST https://api.github.com/repos/acme/shop/issues/12/labels") echo '[]' ;;
    *) return 1 ;;
  esac
}

STUB=github
export GITHUB_TOKEN=gh-secret GITHUB_OWNER=acme BRANCH_PREFIX="renovate/,dependabot/"
# shellcheck disable=SC1090
source "$ROOT/adapters/github.sh"

eq "$(adapter_git_basic | base64 -d)" "x-access-token:gh-secret" "github: git auth"

# One page: one request.
reset
out="$(GH_ONE_PAGE=1 adapter_list)" || fail "github: adapter_list failed"
eq "$(calls graphql)" "1" "github: requests for a single page"
eq "$(jq -r '.variables.q' "$T/body")" "is:pr is:open archived:false user:acme" "github: search query"
eq "$(jq -r '.variables.after' "$T/body")" "null" "github: cursor of the first page"
eq "$(jq -r '.id' <<<"$out" | paste -sd' ' -)" "acme/shop#12 acme/shop#13" \
  "github: forks, other branches and empty nodes are left out"
eq "$(jq -c 'select(.number == 12)' <<<"$out")" \
  '{"id":"acme/shop#12","repo":"acme/shop","clone_url":"https://github.com/acme/shop.git","source":"renovate/lodash-5.x","target":"main","url":"https://github.com/acme/shop/pull/12","conflict":true,"ci_failed":true,"labels":["dependencies","renovate"],"number":12}' \
  "github: PR object"
eq "$(jq -c 'select(.number == 13) | [.target, .conflict, .ci_failed, .labels]' <<<"$out")" \
  '["develop",false,false,[]]' "github: green PR"
grep -q -- "Authorization: Bearer gh-secret" "$T/args" || fail "github: token header missing"

# Two pages: the second request carries the cursor of the first answer.
reset
out="$(adapter_list)" || fail "github: adapter_list failed on two pages"
eq "$(calls graphql)" "2" "github: requests for two pages"
eq "$(jq -r '.variables.after' "$T/body")" "Y3Vyc29yOjEwMA==" "github: cursor of the second page"
eq "$(jq -r '.id' <<<"$out" | paste -sd' ' -)" "acme/shop#12 acme/shop#13 acme/site#3 acme/site#4" \
  "github: PRs of both pages"
eq "$(jq -c 'select(.number == 3) | [.conflict, .ci_failed, .labels]' <<<"$out")" \
  '[false,false,["needs-human"]]' "github: PR without checks and with unknown mergeability"
eq "$(jq -c 'select(.number == 4) | .ci_failed' <<<"$out")" "true" "github: state ERROR counts as failed"

# An API that always reports a next page is cut off, loudly.
reset
out="$(GH_ENDLESS=1 ADAPTER_MAX_PAGES=3 adapter_list 2>"$T/err")" || fail "github: endless listing failed"
eq "$(calls graphql)" "3" "github: requests at the page limit"
grep -q "WARNING: stopped listing after 3 pages" "$T/err" || fail "github: page limit not reported"

# Only the prefixes asked for.
reset
out="$(BRANCH_PREFIX="dependabot/" GH_ONE_PAGE=1 adapter_list)" || fail "github: adapter_list failed with one prefix"
eq "$(jq -r '.id' <<<"$out")" "acme/shop#13" "github: BRANCH_PREFIX"

# GITHUB_SEARCH_SCOPE replaces the owner.
reset
GITHUB_SEARCH_SCOPE="repo:acme/shop repo:acme/site" GH_ONE_PAGE=1 adapter_list >/dev/null \
  || fail "github: adapter_list failed with a search scope"
eq "$(jq -r '.variables.q' "$T/body")" "is:pr is:open archived:false repo:acme/shop repo:acme/site" \
  "github: GITHUB_SEARCH_SCOPE"

# GraphQL errors arrive with status 200.
reset
if (GH_ERRORS=1 adapter_list >/dev/null 2>"$T/err"); then fail "github: GraphQL error did not fail"; fi
grep -q "Resource not accessible by integration" "$T/err" || fail "github: GraphQL error not shown"

# A failed request fails the listing instead of ending it.
reset
if (GITHUB_GRAPHQL_URL=https://api.github.com/nowhere adapter_list >/dev/null 2>&1); then
  fail "github: failed request did not fail"
fi

# CI log: one entry per job name, the job log up to the error, annotations for other apps.
pr='{"id":"acme/shop#12","repo":"acme/shop","number":12}'
reset
out="$(adapter_ci_log "$pr" 1111111 3)" || fail "github: adapter_ci_log failed"
eq "$(grep -c '^Failed check: ' <<<"$out")" "2" "github: failed checks, duplicates merged"
grep -q '^Failed check: test$' <<<"$out" || fail "github: failed Actions job missing"
grep -q '^Failed check: ci/external$' <<<"$out" || fail "github: timed out check missing"
grep -q '^##\[error\]Process completed with exit code 1\.$' <<<"$out" || fail "github: error line missing"
grep -q '^FAIL src/cart.test.ts$' <<<"$out" || fail "github: colour codes or timestamps not removed"
! grep -q "Post job cleanup" <<<"$out" || fail "github: log goes on after the error"
! grep -q "Run npm test" <<<"$out" || fail "github: more log lines than asked for"
grep -q "^src/cart.ts:42: Property 'merge'" <<<"$out" || fail "github: annotations missing"
eq "$(calls /actions/jobs/)" "1" "github: job logs only for GitHub Actions"

# Without "Actions: Read" the log request fails: annotations instead.
reset
out="$(GH_NO_LOGS=1 adapter_ci_log "$pr" 1111111 3)" || fail "github: adapter_ci_log failed without logs"
eq "$(grep -c 'job log not available' <<<"$out")" "2" "github: fallback to annotations"

# Comment and label.
printf 'line one\nline "two"\n' >"$T/comment.md"
reset
adapter_comment "$pr" "$T/comment.md" || fail "adapter_comment failed"
eq "$(cat "$T/calls")" "POST https://api.github.com/repos/acme/shop/issues/12/comments" "github: comment request"
eq "$(jq -r '.body' "$T/body")" "$(printf 'line one\nline "two"\n')" "github: comment body"
reset
adapter_label "$pr" "needs-human" || fail "adapter_label failed"
eq "$(cat "$T/calls")" "POST https://api.github.com/repos/acme/shop/issues/12/labels" "github: label request"
eq "$(jq -c . "$T/body")" '{"labels":["needs-human"]}' "github: label body"

# =============================================================================
# GitLab
# =============================================================================
GL=https://gitlab.example.com/api/v4
GL_FILLER='{id: (20000 + .), iid: (1000 + .), project_id: 42, source_branch: "feature/filler-\(.)",
            target_branch: "main", source_project_id: 42, target_project_id: 42, labels: []}'

route_gitlab() {
  local method="$1" url="$2" id
  case "$method $url" in
    "GET $GL/merge_requests?"*"&page=1" | "GET $GL/groups/"*"/merge_requests?"*"&page=1")
      if [[ -n "${GL_TWO_PAGES:-}" ]]; then
        pad "$FIX/gitlab/merge_requests.json" 100 . "$GL_FILLER"
      else
        cat "$FIX/gitlab/merge_requests.json"
      fi ;;
    "GET $GL/merge_requests?"*"&page=2")
      cat "$FIX/gitlab/merge_requests-page2.json" ;;
    "GET $GL/projects/"*"/merge_requests/"*)
      [[ "$url" != "${GL_BROKEN:-none}" ]] || return 1
      id="${url#"$GL/projects/"}"
      cat "$FIX/gitlab/mr-${id%%/*}-${id##*/}.json" ;;
    "GET $GL/projects/42/pipelines/501/jobs?scope%5B%5D=failed&per_page=20")
      cat "$FIX/gitlab/jobs-501.json" ;;
    "GET $GL/projects/42/jobs/8101/trace") cat "$FIX/gitlab/trace-8101.txt" ;;
    "GET $GL/projects/42" | "GET $GL/projects/43")
      cat "$FIX/gitlab/project-${url##*/}.json" ;;
    "POST $GL/projects/42/merge_requests/7/notes") echo '{}' ;;
    "PUT $GL/projects/42/merge_requests/7") echo '{}' ;;
    *) return 1 ;;
  esac
}

STUB=gitlab
export GITLAB_TOKEN=gl-secret GITLAB_URL=https://gitlab.example.com/ BRANCH_PREFIX="renovate/,dependabot/"
# shellcheck disable=SC1090
source "$ROOT/adapters/gitlab.sh"

eq "$(adapter_git_basic | base64 -d)" "oauth2:gl-secret" "gitlab: git auth"

# One page that is not full: one list request.
reset
out="$(adapter_list)" || fail "gitlab: adapter_list failed"
eq "$(calls '/merge_requests?')" "1" "gitlab: list requests for a single page"
eq "$(head -n 1 "$T/calls")" "GET $GL/merge_requests?state=opened&scope=all&per_page=100&page=1" \
  "gitlab: list request"
eq "$(jq -r '.id' <<<"$out" | paste -sd' ' -)" "acme/shop!7 acme/site!2" \
  "gitlab: forks and other branches are left out"
eq "$(jq -c 'select(.iid == 7)' <<<"$out")" \
  '{"id":"acme/shop!7","repo":"acme/shop","clone_url":"https://gitlab.example.com/acme/shop.git","source":"renovate/lodash-5.x","target":"main","url":"https://gitlab.example.com/acme/shop/-/merge_requests/7","conflict":true,"ci_failed":true,"labels":["dependencies","renovate"],"project_id":42,"iid":7}' \
  "gitlab: MR object"
eq "$(jq -c 'select(.iid == 2) | [.target, .conflict, .ci_failed, .labels]' <<<"$out")" \
  '["develop",false,false,[]]' "gitlab: MR without a pipeline"
grep -q -- "PRIVATE-TOKEN: gl-secret" "$T/args" || fail "gitlab: token header missing"

# A full page is followed by the next one.
reset
out="$(GL_TWO_PAGES=1 adapter_list)" || fail "gitlab: adapter_list failed on two pages"
eq "$(calls '/merge_requests?')" "2" "gitlab: list requests for two pages"
eq "$(jq -r '.id' <<<"$out" | paste -sd' ' -)" "acme/shop!7 acme/site!2 acme/site!3" \
  "gitlab: MRs of both pages"
eq "$(jq -c 'select(.iid == 3) | [.ci_failed, .labels]' <<<"$out")" '[false,["needs-human"]]' \
  "gitlab: MR with a green pipeline"

# An MR whose details cannot be read is left out, loudly, and does not fail the listing,
# whether it is the last one or not.
for broken in 42/merge_requests/7 43/merge_requests/2; do
  reset
  out="$(GL_BROKEN="$GL/projects/$broken" adapter_list 2>"$T/err")" \
    || fail "gitlab: one unreadable MR ($broken) failed the listing"
  eq "$(jq -s 'length' <<<"$out")" "1" "gitlab: MRs listed next to the unreadable $broken"
  grep -q "WARNING: project ${broken%%/*}, MR !${broken##*/}: details not readable" "$T/err" \
    || fail "gitlab: unreadable MR $broken not reported"
done

# The group is part of the path, encoded.
reset
GITLAB_GROUP="acme/web shop" adapter_list >/dev/null || fail "gitlab: adapter_list failed with a group"
eq "$(head -n 1 "$T/calls")" \
  "GET $GL/groups/acme%2Fweb%20shop/merge_requests?state=opened&scope=all&per_page=100&page=1" \
  "gitlab: group request"

# A failed request fails the listing instead of ending it.
reset
if (_GL_API=https://gitlab.example.com/nowhere adapter_list >/dev/null 2>&1); then
  fail "gitlab: failed request did not fail"
fi

# CI log: failed jobs of the head pipeline, a missing trace is not fatal.
pr='{"id":"acme/shop!7","repo":"acme/shop","project_id":42,"iid":7}'
reset
out="$(adapter_ci_log "$pr" 1111111 2)" || fail "gitlab: adapter_ci_log failed"
grep -q '^Failed job: phpunit (stage test)$' <<<"$out" || fail "gitlab: failed job missing"
grep -q '^ERROR: Job failed: exit code 1$' <<<"$out" || fail "gitlab: trace or carriage returns"
! grep -q "There was 1 failure" <<<"$out" || fail "gitlab: more log lines than asked for"
grep -q '^Failed job: phpstan (stage lint)$' <<<"$out" || fail "gitlab: second failed job missing"
grep -q '^(job log not available)$' <<<"$out" || fail "gitlab: missing trace not reported"

# No pipeline: nothing to say.
reset
out="$(adapter_ci_log '{"project_id":43,"iid":2}' 1111111 2)" || fail "gitlab: adapter_ci_log without pipeline"
eq "$out" "" "gitlab: CI log without a pipeline"

# Comment and label.
printf 'report\n' >"$T/comment.md"
reset
adapter_comment "$pr" "$T/comment.md" || fail "adapter_comment failed"
eq "$(cat "$T/calls")" "POST $GL/projects/42/merge_requests/7/notes" "gitlab: comment request"
grep -q -- "--data-urlencode body@$T/comment.md" "$T/args" || fail "gitlab: comment body"
reset
adapter_label "$pr" "needs-human" || fail "adapter_label failed"
eq "$(cat "$T/calls")" "PUT $GL/projects/42/merge_requests/7" "gitlab: label request"
grep -q -- "--data-urlencode add_labels=needs-human" "$T/args" || fail "gitlab: label body"

# =============================================================================
# Azure DevOps
# =============================================================================
AZ=https://dev.azure.com/acme
AZ_PROJ=bbbbbbbb-0000-0000-0000-000000000001
AZ_FILLER='{pullRequestId: (1000 + .), status: "active", sourceRefName: "refs/heads/feature/filler-\(.)",
            targetRefName: "refs/heads/main", mergeStatus: "succeeded",
            repository: {id: "r", name: "site", project: {id: "p", name: "My Project"}}}'

route_azure() {
  local method="$1" url="$2" id
  case "$method $url" in
    "GET $AZ/_apis/git/pullrequests?"*"\$skip=0&"* | "GET $AZ/My%20Project/_apis/git/pullrequests?"*"\$skip=0&"*)
      if [[ -n "${AZ_TWO_PAGES:-}" ]]; then
        pad "$FIX/azure/pullrequests.json" 200 .value "$AZ_FILLER"
      else
        cat "$FIX/azure/pullrequests.json"
      fi ;;
    "GET $AZ/_apis/git/pullrequests?"*"\$skip=200&"*)
      cat "$FIX/azure/pullrequests-page2.json" ;;
    "GET $AZ/$AZ_PROJ/_apis/git/repositories/"*"/pullRequests/"*"/labels?api-version=7.1")
      id="${url%/labels*}"
      [[ "${id##*/}" != "${AZ_BROKEN:-none}" ]] || return 1
      cat "$FIX/azure/labels-${id##*/}.json" ;;
    "GET $AZ/$AZ_PROJ/_apis/policy/evaluations?artifactId=vstfs:///CodeReview/CodeReviewId/$AZ_PROJ/"*)
      id="${url#*CodeReviewId/"$AZ_PROJ"/}"
      # PR 34 has no sample: the request fails, as it does without the permission.
      cat "$FIX/azure/evaluations-${id%%&*}.json" 2>/dev/null ;;
    "GET $AZ/$AZ_PROJ/_apis/build/builds/7001/timeline?api-version=7.1")
      cat "$FIX/azure/timeline-7001.json" ;;
    "GET $AZ/$AZ_PROJ/_apis/build/builds/7001/logs/13?api-version=7.1")
      cat "$FIX/azure/log-7001-13.txt" ;;
    "POST $AZ/$AZ_PROJ/_apis/git/repositories/"*"/pullRequests/31/threads?api-version=7.1") echo '{}' ;;
    "POST $AZ/$AZ_PROJ/_apis/git/repositories/"*"/pullRequests/31/labels?api-version=7.1") echo '{}' ;;
    *) return 1 ;;
  esac
}

STUB=azure
export AZURE_DEVOPS_PAT=az-secret AZURE_DEVOPS_ORG=acme BRANCH_PREFIX="renovate/,dependabot/"
# shellcheck disable=SC1090
source "$ROOT/adapters/azure.sh"

eq "$AZURE_DEVOPS_URL" "$AZ" "azure: URL from the organisation"
eq "$(adapter_git_basic | base64 -d)" ":az-secret" "azure: git auth"

# One page that is not full: one list request.
reset
out="$(adapter_list 2>/dev/null)" || fail "azure: adapter_list failed"
eq "$(calls '/pullrequests?')" "1" "azure: list requests for a single page"
eq "$(head -n 1 "$T/calls")" \
  "GET $AZ/_apis/git/pullrequests?searchCriteria.status=active&\$top=200&\$skip=0&api-version=7.1" \
  "azure: list request"
eq "$(jq -r '.id' <<<"$out" | paste -sd' ' -)" "My Project/shop api!31 My Project/site!34" \
  "azure: forks and other branches are left out"
eq "$(jq -c 'select(.pr_id == 31)' <<<"$out")" \
  '{"id":"My Project/shop api!31","repo":"My Project/shop api","clone_url":"https://dev.azure.com/acme/My%20Project/_git/shop%20api","source":"renovate/lodash-5.x","target":"main","url":"https://dev.azure.com/acme/My%20Project/_git/shop%20api/pullrequest/31","conflict":true,"ci_failed":true,"labels":["dependencies","renovate"],"project_id":"bbbbbbbb-0000-0000-0000-000000000001","repo_id":"aaaaaaaa-0000-0000-0000-000000000001","pr_id":31}' \
  "azure: PR object"
# The evaluations of PR 34 cannot be read: the PR is listed, without a red build.
eq "$(jq -c 'select(.pr_id == 34) | [.target, .conflict, .ci_failed, .labels]' <<<"$out")" \
  '["develop",false,false,[]]' "azure: PR without readable policy evaluations"
grep -q -- "-u :az-secret" "$T/args" || fail "azure: credentials missing"

# A full page is followed by the next one.
reset
out="$(AZ_TWO_PAGES=1 adapter_list 2>/dev/null)" || fail "azure: adapter_list failed on two pages"
eq "$(calls '/pullrequests?')" "2" "azure: list requests for two pages"
eq "$(jq -r '.pr_id' <<<"$out" | paste -sd' ' -)" "31 34 35" "azure: PRs of both pages"
eq "$(jq -c 'select(.pr_id == 35) | [.ci_failed, .labels]' <<<"$out")" '[false,["needs-human"]]' \
  "azure: PR with a green build"

# A PR whose labels cannot be read is left out, loudly, and does not fail the listing,
# whether it is the last one or not.
for broken in 31 34; do
  reset
  listed="$(AZ_BROKEN="$broken" adapter_list 2>"$T/err")" \
    || fail "azure: one PR without readable labels ($broken) failed the listing"
  eq "$(jq -s 'length' <<<"$listed")" "1" "azure: PRs listed next to the unreadable $broken"
  grep -q "WARNING: PR $broken in .*: labels not readable" "$T/err" \
    || fail "azure: PR $broken without readable labels not reported"
done

# The project is part of the path, encoded.
reset
AZURE_DEVOPS_PROJECT="My Project" adapter_list >/dev/null 2>&1 \
  || fail "azure: adapter_list failed with a project"
eq "$(head -n 1 "$T/calls")" \
  "GET $AZ/My%20Project/_apis/git/pullrequests?searchCriteria.status=active&\$top=200&\$skip=0&api-version=7.1" \
  "azure: project request"

# A failed request fails the listing instead of ending it.
reset
if (AZURE_DEVOPS_URL=https://dev.azure.com/nowhere adapter_list >/dev/null 2>&1); then
  fail "azure: failed request did not fail"
fi

# CI log: failed tasks of the rejected build only.
pr="$(jq -c 'select(.pr_id == 31)' <<<"$out")"
reset
out="$(adapter_ci_log "$pr" 1111111 2)" || fail "azure: adapter_ci_log failed"
eq "$(grep -c '^Failed task: ' <<<"$out")" "1" "azure: failed tasks"
grep -q '^Failed task: npm test (build 7001)$' <<<"$out" || fail "azure: failed task missing"
grep -q '^##\[error\]Bash exited with code 1\.$' <<<"$out" || fail "azure: error line or carriage returns"
grep -q '^TypeError: _.merge is not a function$' <<<"$out" || fail "azure: timestamps not removed"
! grep -q "Finishing: npm test" <<<"$out" || fail "azure: log goes on after the error"
! grep -q "shop@1.0.0 test" <<<"$out" || fail "azure: more log lines than asked for"
eq "$(calls /timeline)" "1" "azure: timelines only for rejected builds"

# Comment and label.
printf 'report\n' >"$T/comment.md"
reset
adapter_comment "$pr" "$T/comment.md" || fail "adapter_comment failed"
eq "$(cat "$T/calls")" \
  "POST $AZ/$AZ_PROJ/_apis/git/repositories/aaaaaaaa-0000-0000-0000-000000000001/pullRequests/31/threads?api-version=7.1" \
  "azure: comment request"
eq "$(jq -c . "$T/body")" '{"comments":[{"parentCommentId":0,"content":"report\n","commentType":1}],"status":1}' \
  "azure: comment body"
reset
adapter_label "$pr" "needs-human" || fail "adapter_label failed"
eq "$(cat "$T/calls")" \
  "POST $AZ/$AZ_PROJ/_apis/git/repositories/aaaaaaaa-0000-0000-0000-000000000001/pullRequests/31/labels?api-version=7.1" \
  "azure: label request"
eq "$(jq -c . "$T/body")" '{"name":"needs-human"}' "azure: label body"

echo "Adapter test passed"
