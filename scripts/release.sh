#!/usr/bin/env bash
# Cuts a release: runs the checks, sets VERSION, writes the section in CHANGELOG.md from the
# commit messages since the last tag, puts version and date on the website (site/index.html),
# raises the version in the workflow examples and the setup commands of README and website, in
# the setup scripts and in the pipeline templates for GitLab and Azure DevOps, commits and tags. It
# does not push.
#
# Usage: scripts/release.sh [--dry-run] <version>     e.g. scripts/release.sh 0.2.0
#   --dry-run   print the changelog section and change nothing
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

die() { echo "release: $*" >&2; exit 1; }

dry_run=0
version=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=1 ;;
    -h|--help) sed -n '2,9s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
    -*) die "unknown option '$arg'" ;;
    *) [[ -z "$version" ]] || die "more than one version given"; version="$arg" ;;
  esac
done

SITE=site/index.html
# The line of the website that shows the release. Only its version and date are replaced.
SITE_RELEASE='Version [0-9.]+, released on <time datetime="[^"]*">[^<]*</time>'

semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$version" =~ $semver ]] || die "usage: scripts/release.sh [--dry-run] <version>, e.g. 0.2.0"

current="$(head -n 1 VERSION)"
[[ "$current" =~ $semver ]] || die "VERSION does not hold a version: '$current'"

# newer <a> <b>: true if version a is higher than version b.
newer() {
  local a b i
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    if (( a[i] > b[i] )); then return 0; fi
    if (( a[i] < b[i] )); then return 1; fi
  done
  return 1
}
newer "$version" "$current" || die "$version is not higher than the current version $current"
if git rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
  die "tag v$version exists already"
fi

# changelog_section <version> <range>: prints the Markdown section for the commits in the range.
# Listed are feat, fix, perf and revert commits, and every commit marked as breaking.
changelog_section() {
  local version="$1" range="$2"
  local hash subject body type scope bang text entry breaking="" features="" fixes=""
  local re='^([a-z]+)(\(([^)]+)\))?(!)?: (.+)$'
  while IFS= read -r hash; do
    subject="$(git log -1 --format=%s "$hash")"
    body="$(git log -1 --format=%b "$hash")"
    [[ "$subject" =~ $re ]] || continue
    type="${BASH_REMATCH[1]}"
    scope="${BASH_REMATCH[3]}"
    bang="${BASH_REMATCH[4]}"
    text="${BASH_REMATCH[5]}"
    entry="- ${scope:+**$scope:** }$text ($(git rev-parse --short "$hash"))"$'\n'
    if [[ -n "$bang" || "$body" == *"BREAKING CHANGE:"* ]]; then
      breaking+="$entry"
    elif [[ "$type" == "feat" ]]; then
      features+="$entry"
    elif [[ "$type" == "fix" || "$type" == "perf" || "$type" == "revert" ]]; then
      fixes+="$entry"
    fi
  done < <(git rev-list --no-merges "$range")

  printf '## %s (%s)\n' "$version" "$today"
  if [[ -z "$breaking$features$fixes" ]]; then
    printf '\nNo user-facing changes.\n'
    return 0
  fi
  [[ -z "$breaking" ]] || printf '\n### Breaking changes\n\n%s' "$breaking"
  [[ -z "$features" ]] || printf '\n### Features\n\n%s' "$features"
  [[ -z "$fixes" ]] || printf '\n### Fixes\n\n%s' "$fixes"
}

today="$(date -u +%Y-%m-%d)"
last="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
section="$(changelog_section "$version" "${last:+$last..}HEAD")"

if [[ "$dry_run" == "1" ]]; then
  printf '%s\n' "$section"
  exit 0
fi

[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || die "releases are cut on main"
[[ -z "$(git status --porcelain)" ]] || die "the working tree is not clean"
grep -Eq "id=\"release\">$SITE_RELEASE" "$SITE" \
  || die "$SITE has no release line: <p ... id=\"release\">Version ..., released on <time ...>"

tmp="$(mktemp)"
section_file="$(mktemp)"
check_log="$(mktemp)"
trap 'rm -f "$tmp" "$section_file" "$check_log"' EXIT

echo "release: running the checks" >&2
bash -n bin/run.sh lib/common.sh adapters/*.sh || die "syntax check failed"
if ! bash tests/smoke.sh >"$check_log" 2>&1; then
  tail -n 20 "$check_log" >&2
  die "tests/smoke.sh failed, its last lines are above"
fi

printf '%s\n' "$version" >VERSION

# The new section goes above the newest one, or to the end if there is none yet.
printf '%s\n' "$section" >"$section_file"
awk -v file="$section_file" '
  function section(  line) { while ((getline line < file) > 0) print line }
  !placed && /^## / { section(); print ""; placed = 1 }
  { print }
  END { if (!placed) { print ""; section() } }' CHANGELOG.md >"$tmp"
cat "$tmp" >CHANGELOG.md

# The website shows the date in words, e.g. "3 December 2026".
months=(January February March April May June July August September October November December)
IFS=- read -r year month day <<<"$today"
awk -v pattern="$SITE_RELEASE" \
    -v line="Version $version, released on <time datetime=\"$today\">$((10#$day)) ${months[10#$month - 1]} $year</time>" '
  /id="release">/ { sub(pattern, line) }
  { print }' "$SITE" >"$tmp"
cat "$tmp" >"$SITE"

# The workflow examples in README and website name the action with a release tag, the include
# of the GitLab template names the tag in its address. A commit SHA in an example is left alone.
TEMPLATES=(gitlab/maintenance-agent.yml azure/maintenance-agent.yml)
for file in README.md "$SITE" "${TEMPLATES[@]}"; do
  sed -E -e "s/(maintenance-agent@v)[0-9]+\.[0-9]+\.[0-9]+/\1$version/g" \
    -e "s/(setup-github\.sh\?ref=v)[0-9]+\.[0-9]+\.[0-9]+/\1$version/g" \
    -e "s#(raw\.githubusercontent\.com/thorsten/maintenance-agent/v)[0-9]+\.[0-9]+\.[0-9]+/#\1$version/#g" \
    "$file" >"$tmp"
  cat "$tmp" >"$file"
done

# The pipeline templates run the published image of their own release.
for file in "${TEMPLATES[@]}"; do
  sed -E "s#(ghcr\.io/thorsten/maintenance-agent:)[0-9]+\.[0-9]+\.[0-9]+#\1$version#g" "$file" >"$tmp"
  cat "$tmp" >"$file"
done

# The setup scripts write workflow files and includes of their own release. "cat >" keeps the
# files' executable bit.
SETUPS=(scripts/setup-github.sh scripts/setup-gitlab.sh)
for file in "${SETUPS[@]}"; do
  sed -E "s/^RELEASE=v[0-9]+\.[0-9]+\.[0-9]+$/RELEASE=v$version/" "$file" >"$tmp"
  cat "$tmp" >"$file"
done

git add VERSION CHANGELOG.md README.md "$SITE" "${SETUPS[@]}" "${TEMPLATES[@]}"
git commit --quiet -m "chore(release): $version"
git tag -a "v$version" -m "v$version"

echo "release: $version committed and tagged, nothing pushed. To publish:" >&2
echo "  git push origin main v$version" >&2
