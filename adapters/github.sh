#!/usr/bin/env bash
# GitHub adapter (github.com and Enterprise Server).
#
# Variables:
#   GITHUB_TOKEN         GitHub App token (recommended) or PAT. "Actions: Read" is needed
#                        for the logs of failed jobs; without it the agent only gets the
#                        names and annotations of the failed checks.
#   GITHUB_OWNER         user or organisation whose repos are searched
#   GITHUB_SEARCH_SCOPE  optional, instead of GITHUB_OWNER, e.g. "repo:a/b repo:a/c"
#   GITHUB_API           optional, default https://api.github.com
#   GITHUB_GRAPHQL_URL   optional, default $GITHUB_API/graphql

GITHUB_API="${GITHUB_API:-https://api.github.com}"
GITHUB_GRAPHQL_URL="${GITHUB_GRAPHQL_URL:-$GITHUB_API/graphql}"

adapter_check_env() {
  require_env GITHUB_TOKEN
  [[ -n "${GITHUB_SEARCH_SCOPE:-}" ]] || require_env GITHUB_OWNER
}

adapter_git_basic() { basic_auth "x-access-token:${GITHUB_TOKEN}"; }

_gh() {
  curl -fsS --retry 2 \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "$@"
}

adapter_list() {
  local scope="${GITHUB_SEARCH_SCOPE:-user:${GITHUB_OWNER}}"
  # The $-names are GraphQL variables, not shell ones.
  # shellcheck disable=SC2016
  local query='query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){
    pageInfo{hasNextPage endCursor}
    nodes{... on PullRequest{
    number url headRefName baseRefName mergeable isCrossRepository
    labels(first:30){nodes{name}}
    repository{nameWithOwner url}
    commits(last:1){nodes{commit{statusCheckRollup{state}}}}}}}}'
  local resp prefixes after="" page=1
  prefixes="$(branch_prefixes_json)"
  # GitHub's search ends after 1000 results, however many pages are asked for.
  while :; do
    resp="$(jq -n --arg query "$query" --arg q "is:pr is:open archived:false ${scope}" \
              --arg after "$after" \
              '{query:$query,variables:{q:$q,after:(if $after == "" then null else $after end)}}' \
            | _gh -X POST "$GITHUB_GRAPHQL_URL" -d @-)" || return 1
    if jq -e '.errors' <<<"$resp" >/dev/null; then
      die "GitHub GraphQL: $(jq -c '.errors' <<<"$resp")"
    fi
    jq -c --argjson p "$prefixes" "$JQ_HAS_PREFIX"'
      .data.search.nodes[]
      | select(.number != null and (.isCrossRepository | not))
      | select(.headRefName | has_prefix($p))
      | {
          id: "\(.repository.nameWithOwner)#\(.number)",
          repo: .repository.nameWithOwner,
          clone_url: "\(.repository.url).git",
          source: .headRefName,
          target: .baseRefName,
          url: .url,
          conflict: (.mergeable == "CONFLICTING"),
          ci_failed: ((.commits.nodes[0].commit.statusCheckRollup.state // "") | IN("FAILURE", "ERROR")),
          labels: [.labels.nodes[].name],
          number: .number
        }' <<<"$resp" || return 1
    after="$(jq -r '.data.search.pageInfo | select(.hasNextPage) | .endCursor // empty' <<<"$resp")"
    [[ -n "$after" ]] || break
    more_pages "$page" || break
    page=$((page + 1))
  done
}

adapter_ci_log() {
  local pr="$1" sha="$2" lines="$3" repo runs run id name log
  repo="$(jq -r '.repo' <<<"$pr")"
  # The same job often fails twice, for the push and for the pull_request event.
  runs="$(_gh "$GITHUB_API/repos/$repo/commits/$sha/check-runs?per_page=100" \
          | jq -c '[.check_runs[] | select(.conclusion | IN("failure", "timed_out"))]
                   | unique_by(.name) | .[:3][] | {id, name, app: .app.slug}')"
  while IFS= read -r run; do
    [[ -n "$run" ]] || continue
    id="$(jq -r '.id' <<<"$run")"
    name="$(jq -r '.name' <<<"$run")"
    printf 'Failed check: %s\n' "$name"
    # For GitHub Actions the id of the check run is the id of the job.
    if [[ "$(jq -r '.app' <<<"$run")" == "github-actions" ]] \
       && log="$(_gh -L "$GITHUB_API/repos/$repo/actions/jobs/$id/logs" 2>/dev/null)"; then
      log_excerpt "$lines" '##[[]error[]]' <<<"$log"
    else
      printf '(job log not available, annotations only)\n'
      _gh "$GITHUB_API/repos/$repo/check-runs/$id/annotations" \
        | jq -r '.[:20][] | "\(.path):\(.start_line): \(.message)"' || true
    fi
    printf '\n'
  done <<<"$runs"
}

adapter_comment() {
  local pr="$1" file="$2" repo number
  repo="$(jq -r '.repo' <<<"$pr")"
  number="$(jq -r '.number' <<<"$pr")"
  jq -Rs '{body: .}' <"$file" \
    | _gh -X POST "$GITHUB_API/repos/$repo/issues/$number/comments" -d @- >/dev/null
}

adapter_label() {
  local pr="$1" label="$2" repo number
  repo="$(jq -r '.repo' <<<"$pr")"
  number="$(jq -r '.number' <<<"$pr")"
  jq -n --arg l "$label" '{labels: [$l]}' \
    | _gh -X POST "$GITHUB_API/repos/$repo/issues/$number/labels" -d @- >/dev/null
}
