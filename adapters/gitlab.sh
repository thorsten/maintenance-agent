#!/usr/bin/env bash
# GitLab adapter (gitlab.com and self-hosted).
#
# Variables:
#   GITLAB_TOKEN   group/project access token or PAT (scopes: api, write_repository)
#   GITLAB_URL     optional, default https://gitlab.com
#   GITLAB_GROUP   optional, group (path or ID). Without it: all MRs visible to the token

GITLAB_URL="${GITLAB_URL:-https://gitlab.com}"
GITLAB_URL="${GITLAB_URL%/}"
_GL_API="$GITLAB_URL/api/v4"

adapter_check_env() { require_env GITLAB_TOKEN; }

adapter_git_basic() { basic_auth "oauth2:${GITLAB_TOKEN}"; }

_gl() { curl -fsS --retry 2 -H "PRIVATE-TOKEN: ${GITLAB_TOKEN}" "$@"; }

adapter_list() {
  local base="$_GL_API/merge_requests"
  if [[ -n "${GITLAB_GROUP:-}" ]]; then
    base="$_GL_API/groups/$(urlencode "$GITLAB_GROUP")/merge_requests"
  fi

  local mrs="" chunk prefixes page=1 mr pid iid detail project
  prefixes="$(branch_prefixes_json)"
  # A page that is not full is the last one.
  while :; do
    chunk="$(_gl "$base?state=opened&scope=all&per_page=100&page=$page")" || return 1
    mrs+="$(jq -c --argjson p "$prefixes" "$JQ_HAS_PREFIX"'
              .[]
              | select(.source_branch | has_prefix($p))
              | select(.source_project_id == .target_project_id)' <<<"$chunk")"$'\n' || return 1
    [[ "$(jq 'length' <<<"$chunk")" == "100" ]] || break
    more_pages "$page" || break
    page=$((page + 1))
  done

  while IFS= read -r mr; do
    [[ -n "$mr" ]] || continue
    pid="$(jq -r '.project_id' <<<"$mr")"
    iid="$(jq -r '.iid' <<<"$mr")"
    # Pipeline status and conflict flag are only reliable in the single-MR request. If it
    # fails, the MR is left out with a warning; the others are still listed.
    if ! detail="$(_gl "$_GL_API/projects/$pid/merge_requests/$iid")" \
       || ! project="$(_gl "$_GL_API/projects/$pid")"; then
      log "WARNING: project $pid, MR !$iid: details not readable, the MR is left out of this run"
      continue
    fi
    jq -c -n --argjson mr "$detail" --argjson proj "$project" '{
        id: "\($proj.path_with_namespace)!\($mr.iid)",
        repo: $proj.path_with_namespace,
        clone_url: $proj.http_url_to_repo,
        source: $mr.source_branch,
        target: $mr.target_branch,
        url: $mr.web_url,
        conflict: ($mr.has_conflicts // false),
        ci_failed: (($mr.head_pipeline.status // "") == "failed"),
        labels: ($mr.labels // []),
        project_id: $mr.project_id,
        iid: $mr.iid
      }'
  done <<<"$mrs"
  return 0
}

adapter_ci_log() {
  local pr="$1" lines="$3" pid iid pipeline jobs job id log
  pid="$(jq -r '.project_id' <<<"$pr")"
  iid="$(jq -r '.iid' <<<"$pr")"
  pipeline="$(_gl "$_GL_API/projects/$pid/merge_requests/$iid" | jq -r '.head_pipeline.id // empty')"
  [[ -n "$pipeline" ]] || return 0
  jobs="$(_gl "$_GL_API/projects/$pid/pipelines/$pipeline/jobs?scope%5B%5D=failed&per_page=20" \
          | jq -c '.[:3][] | {id, name, stage}')"
  while IFS= read -r job; do
    [[ -n "$job" ]] || continue
    id="$(jq -r '.id' <<<"$job")"
    printf 'Failed job: %s (stage %s)\n' "$(jq -r '.name' <<<"$job")" "$(jq -r '.stage' <<<"$job")"
    if log="$(_gl "$_GL_API/projects/$pid/jobs/$id/trace" 2>/dev/null)"; then
      tr -d '\r' <<<"$log" | log_excerpt "$lines"
    else
      printf '(job log not available)\n'
    fi
    printf '\n'
  done <<<"$jobs"
}

adapter_comment() {
  local pr="$1" file="$2" pid iid
  pid="$(jq -r '.project_id' <<<"$pr")"
  iid="$(jq -r '.iid' <<<"$pr")"
  _gl -X POST "$_GL_API/projects/$pid/merge_requests/$iid/notes" \
    --data-urlencode "body@${file}" >/dev/null
}

adapter_label() {
  local pr="$1" label="$2" pid iid
  pid="$(jq -r '.project_id' <<<"$pr")"
  iid="$(jq -r '.iid' <<<"$pr")"
  _gl -X PUT "$_GL_API/projects/$pid/merge_requests/$iid" \
    --data-urlencode "add_labels=${label}" >/dev/null
}
