#!/usr/bin/env bash
# Prints the tags the Docker image of a release gets, one per line: the version, then the minor
# version and "latest" where this release is the newest one they can point to. Publishing an
# older release again therefore moves neither of them backwards.
# Used by .github/workflows/publish.yml.
#
# Usage: scripts/image-tags.sh <git-tag>     e.g. scripts/image-tags.sh v0.4.0
#
# The tag has to exist, and the VERSION file in it has to hold the same version. That file is
# read from the tag, not from the working tree, so a newer checkout can publish an older release.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

die() { echo "image-tags: $*" >&2; exit 1; }

[[ $# -eq 1 ]] || die "usage: scripts/image-tags.sh <git-tag>, e.g. v0.4.0"
tag="$1"

# No leading zeros, so the parts are safe to compare as numbers.
semver='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$tag" =~ $semver ]] || die "'$tag' is not a release tag of the form v1.2.3"
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
patch="${BASH_REMATCH[3]}"
version="${tag#v}"

git rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "tag $tag does not exist"
in_tag="$(git show "refs/tags/$tag:VERSION" 2>/dev/null | head -n 1 || true)"
[[ "$in_tag" == "$version" ]] || die "VERSION in $tag holds '$in_tag', not $version"

newest=1
newest_in_minor=1
while IFS= read -r other; do
  [[ "$other" =~ $semver ]] || continue
  a="${BASH_REMATCH[1]}"
  b="${BASH_REMATCH[2]}"
  c="${BASH_REMATCH[3]}"
  if (( a == major && b == minor )); then
    if (( c > patch )); then newest=0; newest_in_minor=0; fi
  elif (( a > major || (a == major && b > minor) )); then
    newest=0
  fi
done < <(git tag --list 'v*')

printf '%s\n' "$version"
if [[ "$newest_in_minor" == "1" ]]; then printf '%s.%s\n' "$major" "$minor"; fi
if [[ "$newest" == "1" ]]; then printf 'latest\n'; fi
