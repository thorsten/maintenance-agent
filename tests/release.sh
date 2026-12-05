#!/usr/bin/env bash
# Checks scripts/release.sh on a copy of this repo with a history of its own.
# Needs git and bash. Changes nothing in the real repo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

# --- Copy of the working tree with its own history ---------------------------
R="$T/repo"
mkdir -p "$R"
(cd "$ROOT" && git ls-files -co --exclude-standard -z | tar --null -T - -cf -) | tar -xf - -C "$R"
printf '0.0.0\n' >"$R/VERSION"
sed -n '1,/^## /p' "$ROOT/CHANGELOG.md" | sed '/^## /d' >"$R/CHANGELOG.md"

g() { git -C "$R" "$@"; }
commit() { g commit --quiet --allow-empty "$@"; }
git init --quiet -b main "$R"
g config user.name test
g config user.email test@example.com
g add -A
commit -m "feat: first version"
commit -m "fix(github): handle empty label list"
commit -m "feat(cli)!: rename an option"
commit -m "refactor: tidy the adapters" -m "BREAKING CHANGE: the adapter contract has a new field"
commit -m "chore: update the hook"
commit -m "docs: explain the setup"
release() { "$R/scripts/release.sh" "$@"; }
head_before="$(g rev-parse HEAD)"

# --- Refusals ----------------------------------------------------------------
if release 1.2 2>/dev/null; then fail "incomplete version accepted"; fi
if release 0.0.0 2>/dev/null; then fail "version that is not higher accepted"; fi
if release --nonsense 0.1.0 2>/dev/null; then fail "unknown option accepted"; fi
echo x >"$R/untracked"
if release 0.1.0 2>/dev/null; then fail "release from a dirty tree"; fi
rm "$R/untracked"
g checkout --quiet -b other
if release 0.1.0 2>/dev/null; then fail "release from another branch"; fi
g checkout --quiet main

# A failing smoke test stops the release and shows why.
printf '%s\n' '#!/usr/bin/env bash' 'echo "FAILED: boom" >&2; exit 1' >"$R/tests/smoke.sh"
g commit --quiet -am "test: break the smoke test"
if release 0.1.0 2>"$T/broken.log"; then fail "release despite a failing smoke test"; fi
grep -q "FAILED: boom" "$T/broken.log" || fail "output of the failing smoke test not shown"
[[ -z "$(g tag)" && "$(cat "$R/VERSION")" == "0.0.0" ]] || fail "failed release left traces"
g reset --quiet --hard HEAD~1

# Without the release line on the website there is nothing to update: refused, no traces.
sed -i.bak 's/ id="release"//' "$R/site/index.html" && rm "$R/site/index.html.bak"
g commit --quiet -am "feat(site): drop the release line"
if release 0.1.0 2>"$T/site.log"; then fail "release without a release line on the website"; fi
grep -q "has no release line" "$T/site.log" || fail "missing release line not named"
[[ -z "$(g tag)" && "$(cat "$R/VERSION")" == "0.0.0" && -z "$(g status --porcelain)" ]] \
  || fail "refused release left traces"
g reset --quiet --hard HEAD~1

# --- Dry run -----------------------------------------------------------------
release --dry-run 0.1.0 >"$T/dry.md"
grep -q "^## 0.1.0 (" "$T/dry.md" || fail "dry run: no section"
[[ "$(g rev-parse HEAD)" == "$head_before" ]] || fail "dry run: commit created"
[[ -z "$(g status --porcelain)" ]] || fail "dry run: files changed"
[[ -z "$(g tag)" ]] || fail "dry run: tag created"

# --- Release -----------------------------------------------------------------
release 0.1.0 2>/dev/null
[[ "$(cat "$R/VERSION")" == "0.1.0" ]] || fail "VERSION not set"
[[ "$(g log -1 --format=%s)" == "chore(release): 0.1.0" ]] || fail "release commit missing"
[[ "$(g rev-parse 'v0.1.0^{commit}')" == "$(g rev-parse HEAD)" ]] || fail "tag not on the release commit"
[[ -z "$(g status --porcelain)" ]] || fail "tree not clean after the release"
[[ "$("$R/bin/run.sh" --version)" == "maintenance-agent 0.1.0" ]] || fail "--version does not show the release"

# The website shows the version and the date, once, and the rest of the line is kept.
today="$(date -u +%Y-%m-%d)"
site_line="$(grep 'id="release"' "$R/site/index.html")"
[[ "$(grep -c 'id="release"' "$R/site/index.html")" == "1" ]] || fail "website: release line count"
[[ "$site_line" == *">Version 0.1.0, released on <time datetime=\"$today\">"* ]] \
  || fail "website: version or date not set: $site_line"
[[ "$site_line" =~ \>[1-9][0-9]?\ [A-Z][a-z]+\ ${today%%-*}\</time\>\.\ \<a\ href= ]] \
  || fail "website: date in words or rest of the line: $site_line"
g show --stat --format= HEAD | grep -q "site/index.html" || fail "website not part of the release commit"

# The workflow examples in README and website use the new version, all of them.
for file in README.md site/index.html; do
  uses="$(grep -o 'maintenance-agent@v[0-9][0-9.]*' "$R/$file" | sort -u)"
  [[ -n "$uses" ]] || fail "$file: no workflow example with a version in the copy"
  [[ "$uses" == "maintenance-agent@v0.1.0" ]] || fail "$file: example versions not raised: $uses"
done
g show --stat --format= HEAD | grep -q "README.md" || fail "README not part of the release commit"

# The setup script names its release, and its download command the same one.
grep -qx 'RELEASE=v0.1.0' "$R/scripts/setup-github.sh" || fail "setup script: RELEASE not raised"
[[ -x "$R/scripts/setup-github.sh" ]] || fail "setup script: no longer executable"
for file in README.md site/index.html; do
  refs="$(grep -o 'setup-github.sh?ref=v[0-9][0-9.]*' "$R/$file" | sort -u)"
  [[ "$refs" == "setup-github.sh?ref=v0.1.0" ]] || fail "$file: setup command not raised: $refs"
done
g show --stat --format= HEAD | grep -q "scripts/setup-github.sh" || fail "setup script not in the release commit"
grep -qx 'RELEASE=v0.1.0' "$R/scripts/setup-gitlab.sh" || fail "GitLab setup script: RELEASE not raised"
[[ -x "$R/scripts/setup-gitlab.sh" ]] || fail "GitLab setup script: no longer executable"
g show --stat --format= HEAD | grep -q "scripts/setup-gitlab.sh" || fail "GitLab setup script not in the release commit"
for file in README.md site/index.html; do
  refs="$(grep -o 'maintenance-agent/v[0-9][0-9.]*/scripts/setup-gitlab.sh' "$R/$file" | sort -u)"
  [[ "$refs" == "maintenance-agent/v0.1.0/scripts/setup-gitlab.sh" ]] || fail "$file: GitLab setup command not raised: $refs"
done

# The pipeline templates run the image of the new release, and the include names its tag.
for file in gitlab/maintenance-agent.yml azure/maintenance-agent.yml; do
  images="$(grep -o 'ghcr.io/thorsten/maintenance-agent:[0-9][0-9.]*' "$R/$file" | sort -u)"
  [[ "$images" == "ghcr.io/thorsten/maintenance-agent:0.1.0" ]] || fail "$file: image not raised: $images"
  g show --stat --format= HEAD | grep -q "$file" || fail "$file not in the release commit"
done
for file in README.md site/index.html gitlab/maintenance-agent.yml; do
  includes="$(grep -o 'thorsten/maintenance-agent/v[0-9][0-9.]*/gitlab/' "$R/$file" | sort -u)"
  [[ "$includes" == "thorsten/maintenance-agent/v0.1.0/gitlab/" ]] || fail "$file: include not raised: $includes"
done

section() { # heading: prints the entries below it
  awk -v h="### $1" '$0 == h { on = 1; next } /^##/ { on = 0 } on' "$R/CHANGELOG.md"
}
head -n 1 "$R/CHANGELOG.md" | grep -q "^# Changelog" || fail "changelog header lost"
grep -q "^## 0.1.0 (" "$R/CHANGELOG.md" || fail "changelog: no section"
section "Breaking changes" | grep -q '^- \*\*cli:\*\* rename an option (' || fail "changelog: breaking change by '!'"
section "Breaking changes" | grep -q "tidy the adapters" || fail "changelog: breaking change by footer"
section "Features" | grep -q "^- first version (" || fail "changelog: feature"
section "Features" | grep -q "rename an option" && fail "changelog: breaking change listed twice"
section "Fixes" | grep -q '^- \*\*github:\*\* handle empty label list (' || fail "changelog: fix"
grep -q "update the hook\|explain the setup" "$R/CHANGELOG.md" && fail "changelog: chore or docs listed"

# --- Next release: only the commits since the last tag, newest section on top -
if release 0.1.0 2>/dev/null; then fail "same version released twice"; fi
commit -m "fix: second round"
commit -m "chore: nothing to see"
release 0.1.1 2>/dev/null
[[ "$(grep -n '^## ' "$R/CHANGELOG.md" | head -n 1)" == *"## 0.1.1 ("* ]] || fail "newest section not on top"
grep -q 'id="release">Version 0.1.1, released on ' "$R/site/index.html" || fail "website: second release not shown"
grep -q 'maintenance-agent@v0.1.0' "$R/README.md" "$R/site/index.html" && fail "examples: second release not raised"
grep -qx 'RELEASE=v0.1.1' "$R/scripts/setup-github.sh" || fail "setup script: second release not raised"
grep -qx 'RELEASE=v0.1.1' "$R/scripts/setup-gitlab.sh" || fail "GitLab setup script: second release not raised"
grep -q 'maintenance-agent:0.1.0\|maintenance-agent/v0.1.0/' "$R/gitlab/maintenance-agent.yml" \
  "$R/azure/maintenance-agent.yml" "$R/README.md" && fail "templates: second release not raised"
[[ "$(grep -c '^## ' "$R/CHANGELOG.md")" == "2" ]] || fail "changelog: section count"
[[ "$(grep -c "first version" "$R/CHANGELOG.md")" == "1" ]] || fail "changelog: old commits listed again"
[[ "$(grep -c "chore(release)" "$R/CHANGELOG.md")" == "0" ]] || fail "changelog: release commit listed"
grep -q "^- second round (" "$R/CHANGELOG.md" || fail "changelog: new fix missing"

# A release without feat or fix says so.
commit -m "chore: only housekeeping"
release --dry-run 0.1.2 | grep -q "No user-facing changes." || fail "empty release not marked"

echo "Release test passed"
