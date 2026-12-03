#!/usr/bin/env bash
# Azure DevOps adapter (Services and Server).
#
# Variables:
#   AZURE_DEVOPS_PAT      PAT of a service account (Code: Read & Write, PR Threads: Read & Write).
#                         "Build: Read" is needed for the logs of failed builds; without it
#                         the agent works without them.
#   AZURE_DEVOPS_ORG      organisation, or instead:
#   AZURE_DEVOPS_URL      full collection URL, e.g. https://dev.azure.com/my-org
#   AZURE_DEVOPS_PROJECT  optional, restrict to one project

if [[ -z "${AZURE_DEVOPS_URL:-}" && -n "${AZURE_DEVOPS_ORG:-}" ]]; then
  AZURE_DEVOPS_URL="https://dev.azure.com/${AZURE_DEVOPS_ORG}"
fi
AZURE_DEVOPS_URL="${AZURE_DEVOPS_URL:-}"
AZURE_DEVOPS_URL="${AZURE_DEVOPS_URL%/}"
_AZ_V="api-version=7.1"

adapter_check_env() { require_env AZURE_DEVOPS_PAT AZURE_DEVOPS_URL; }

adapter_git_basic() { basic_auth ":${AZURE_DEVOPS_PAT}"; }

_az() {
  curl -fsS --retry 2 -u ":${AZURE_DEVOPS_PAT}" \
    -H "Content-Type: application/json" "$@"
}

adapter_list() {
  local base="$AZURE_DEVOPS_URL"
  if [[ -n "${AZURE_DEVOPS_PROJECT:-}" ]]; then
    base="$AZURE_DEVOPS_URL/$(urlencode "$AZURE_DEVOPS_PROJECT")"
  fi

  local prs="" chunk prefixes page=1 pr proj_id repo_id id labels evals
  prefixes="$(branch_prefixes_json)"
  # A page that is not full is the last one.
  while :; do
    chunk="$(_az "$base/_apis/git/pullrequests?searchCriteria.status=active&\$top=200&\$skip=$(( (page - 1) * 200 ))&$_AZ_V")" \
      || return 1
    prs+="$(jq -c --argjson p "$prefixes" "$JQ_HAS_PREFIX"'
              .value[]
              | select(.sourceRefName | sub("^refs/heads/"; "") | has_prefix($p))
              | select(.forkSource == null)' <<<"$chunk")"$'\n' || return 1
    [[ "$(jq '.value | length' <<<"$chunk")" == "200" ]] || break
    more_pages "$page" || break
    page=$((page + 1))
  done

  while IFS= read -r pr; do
    [[ -n "$pr" ]] || continue
    proj_id="$(jq -r '.repository.project.id' <<<"$pr")"
    repo_id="$(jq -r '.repository.id' <<<"$pr")"
    id="$(jq -r '.pullRequestId' <<<"$pr")"

    # Without its labels a PR is left out with a warning, the others are still listed: taking
    # it for unlabelled could start the agent on a PR that carries the handover label.
    if ! labels="$(_az "$AZURE_DEVOPS_URL/$proj_id/_apis/git/repositories/$repo_id/pullRequests/$id/labels?$_AZ_V")"; then
      log "WARNING: PR $id in $(jq -r '.repository.name' <<<"$pr"): labels not readable, the PR is left out of this run"
      continue
    fi
    # Build validation runs through branch policies; "rejected" means the build is red.
    evals="$(_az "$AZURE_DEVOPS_URL/$proj_id/_apis/policy/evaluations?artifactId=vstfs:///CodeReview/CodeReviewId/$proj_id/$id&api-version=7.1-preview.1" \
             || echo '{"value":[]}')"

    jq -c -n --argjson pr "$pr" --argjson labels "$labels" --argjson evals "$evals" \
       --arg base "$AZURE_DEVOPS_URL" '
      ($pr.repository.project.name) as $proj
      | ($pr.repository.name) as $repo
      | {
          id: "\($proj)/\($repo)!\($pr.pullRequestId)",
          repo: "\($proj)/\($repo)",
          clone_url: "\($base)/\($proj | @uri)/_git/\($repo | @uri)",
          source: ($pr.sourceRefName | sub("^refs/heads/"; "")),
          target: ($pr.targetRefName | sub("^refs/heads/"; "")),
          url: "\($base)/\($proj | @uri)/_git/\($repo | @uri)/pullrequest/\($pr.pullRequestId)",
          conflict: ($pr.mergeStatus == "conflicts"),
          ci_failed: ([$evals.value[]?
                       | select((.configuration.type.displayName // "") == "Build")
                       | select(.status == "rejected")] | length > 0),
          labels: [$labels.value[]?.name],
          project_id: $pr.repository.project.id,
          repo_id: $pr.repository.id,
          pr_id: $pr.pullRequestId
        }'
  done <<<"$prs"
  return 0
}

_az_pr_url() {
  local pr="$1"
  printf '%s/%s/_apis/git/repositories/%s/pullRequests/%s' \
    "$AZURE_DEVOPS_URL" \
    "$(jq -r '.project_id' <<<"$pr")" \
    "$(jq -r '.repo_id' <<<"$pr")" \
    "$(jq -r '.pr_id' <<<"$pr")"
}

adapter_ci_log() {
  local pr="$1" lines="$3" proj_id id builds build tasks task log
  proj_id="$(jq -r '.project_id' <<<"$pr")"
  id="$(jq -r '.pr_id' <<<"$pr")"
  builds="$(_az "$AZURE_DEVOPS_URL/$proj_id/_apis/policy/evaluations?artifactId=vstfs:///CodeReview/CodeReviewId/$proj_id/$id&api-version=7.1-preview.1" \
            | jq -r '[.value[]?
                      | select((.configuration.type.displayName // "") == "Build")
                      | select(.status == "rejected")
                      | .context.buildId // empty] | unique | .[:2][]')"
  while IFS= read -r build; do
    [[ -n "$build" ]] || continue
    tasks="$(_az "$AZURE_DEVOPS_URL/$proj_id/_apis/build/builds/$build/timeline?$_AZ_V" \
             | jq -c '[.records[] | select(.type == "Task" and .result == "failed" and .log.id != null)]
                      | .[:3][] | {name, log: .log.id}')"
    while IFS= read -r task; do
      [[ -n "$task" ]] || continue
      printf 'Failed task: %s (build %s)\n' "$(jq -r '.name' <<<"$task")" "$build"
      if log="$(_az -H "Accept: text/plain" \
                  "$AZURE_DEVOPS_URL/$proj_id/_apis/build/builds/$build/logs/$(jq -r '.log' <<<"$task")?$_AZ_V" 2>/dev/null)"; then
        tr -d '\r' <<<"$log" | log_excerpt "$lines" '##[[]error[]]'
      else
        printf '(task log not available)\n'
      fi
      printf '\n'
    done <<<"$tasks"
  done <<<"$builds"
}

adapter_comment() {
  local pr="$1" file="$2"
  jq -Rs '{comments: [{parentCommentId: 0, content: ., commentType: 1}], status: 1}' <"$file" \
    | _az -X POST "$(_az_pr_url "$pr")/threads?$_AZ_V" -d @- >/dev/null
}

adapter_label() {
  local pr="$1" label="$2"
  jq -n --arg l "$label" '{name: $l}' \
    | _az -X POST "$(_az_pr_url "$pr")/labels?$_AZ_V" -d @- >/dev/null
}
