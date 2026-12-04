#!/usr/bin/env bash
# Checks scripts/image-tags.sh on a temporary repo with tags of its own.
# Needs git and bash. Changes nothing in the real repo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

R="$T/repo"
mkdir -p "$R/scripts"
cp "$ROOT/scripts/image-tags.sh" "$R/scripts/"
g() { git -C "$R" "$@"; }
git init --quiet -b main "$R"
g config user.name test
g config user.email test@example.com

# release <version>: a commit with that VERSION and an annotated tag on it, as scripts/release.sh
# makes them.
release() {
  printf '%s\n' "$1" >"$R/VERSION"
  g add -A
  g commit --quiet -m "chore(release): $1"
  g tag -a "v$1" -m "v$1"
}
tags() { "$R/scripts/image-tags.sh" "$@"; }
# expect <git-tag> <image tags separated by spaces>
expect() {
  local got
  got="$(tags "$1" | tr '\n' ' ')"
  [[ "$got" == "$2 " ]] || fail "$1: expected '$2', got '${got% }'"
}
# refuse <description> <arguments...>: the call has to fail and print nothing on stdout.
refuse() {
  local what="$1" out
  shift
  if out="$(tags "$@" 2>/dev/null)"; then fail "$what accepted"; fi
  [[ -z "$out" ]] || fail "$what: output despite the refusal"
}

release 0.1.0

# --- The only release gets every tag -----------------------------------------
expect v0.1.0 "0.1.0 0.1 latest"

# --- Refusals ----------------------------------------------------------------
refuse "no argument"
refuse "two arguments" v0.1.0 v0.1.0
refuse "version without v" 0.1.0
refuse "incomplete version" v0.1
refuse "leading zero" v0.01.0
refuse "pre-release" v0.1.0-rc1
refuse "branch name" main
refuse "shell syntax" 'v0.1.0; touch injected'
[[ ! -e "$R/injected" && ! -e injected ]] || fail "argument was executed"
refuse "tag that does not exist" v9.9.9

# A tag made by hand on a commit whose VERSION says something else.
g tag -a v0.1.5 -m v0.1.5
tags v0.1.5 >/dev/null 2>"$T/mismatch.log" && fail "tag that contradicts VERSION accepted"
grep -q "VERSION in v0.1.5 holds '0.1.0'" "$T/mismatch.log" || fail "mismatch not explained"
g tag -d v0.1.5 >/dev/null

# --- A newer patch takes over the minor tag and latest ------------------------
release 0.1.1
expect v0.1.1 "0.1.1 0.1 latest"
expect v0.1.0 "0.1.0"

# --- A newer minor takes over latest, not the older minor tag ----------------
release 0.2.0
expect v0.2.0 "0.2.0 0.2 latest"
expect v0.1.1 "0.1.1 0.1"
expect v0.1.0 "0.1.0"

# --- Versions compare as numbers ---------------------------------------------
release 0.9.0
release 0.10.0
expect v0.10.0 "0.10.0 0.10 latest"
expect v0.9.0 "0.9.0 0.9"
release 0.10.9
release 0.10.10
expect v0.10.9 "0.10.9"
expect v0.10.10 "0.10.10 0.10 latest"

# --- Tags that are no releases do not count ----------------------------------
g tag v99.0.0-rc1
g tag vnext
g tag nightly
expect v0.10.10 "0.10.10 0.10 latest"

# --- The version comes from the tag, not from the working tree ---------------
# The checkout is at 0.10.10 here; v0.2.0 is published from it all the same.
[[ "$(cat "$R/VERSION")" == "0.10.10" ]] || fail "test setup: unexpected VERSION"
expect v0.2.0 "0.2.0 0.2"
# And from another directory.
(cd "$T" && [[ "$("$R/scripts/image-tags.sh" v0.2.0 | head -n 1)" == "0.2.0" ]]) \
  || fail "call from another directory"

# --- The major version counts in every comparison ----------------------------
release 1.2.3
release 1.2.4
release 2.0.0
release 2.2.9
expect v2.2.9 "2.2.9 2.2 latest"
expect v2.0.0 "2.0.0 2.0"
# v2.2.9 has the same minor number and a higher patch, but is another major version.
expect v1.2.4 "1.2.4 1.2"
expect v1.2.3 "1.2.3"
expect v0.10.10 "0.10.10 0.10"

echo "Image tags test passed"
