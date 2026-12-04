# Publish Image Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every release tag publishes a multi-platform Docker image to `ghcr.io/thorsten/maintenance-agent`, and README and website lead with it.

**Architecture:** A new script `scripts/image-tags.sh` decides which image tags a release gets and refuses tags that are not releases; it is tested like `scripts/release.sh`. A new workflow `.github/workflows/publish.yml` calls it, builds the image on one native runner per architecture, pushes each by digest and joins the digests into one tagged manifest. The existing pipelines are not touched.

**Tech Stack:** Bash, git, GitHub Actions, `docker buildx` (plain CLI on the runner), GitHub Container Registry.

**Spec:** `docs/superpowers/specs/2026-12-04-publish-image-design.md`

## Global Constraints

- Image name: `ghcr.io/thorsten/maintenance-agent` (in the workflow: `ghcr.io/${{ github.repository }}`).
- Platforms: `linux/amd64` on `ubuntu-24.04`, `linux/arm64` on `ubuntu-24.04-arm`. No QEMU.
- Tags for release `X.Y.Z`: `X.Y.Z` always; `X.Y` only if no higher patch of that minor is tagged; `latest` only if no higher version is tagged. No major-only tag.
- The only action used is `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`, with `persist-credentials: false`. No new third-party action.
- Workflow permissions: `contents: read` at the top, `packages: write` only on the jobs that push.
- Values from the event (`inputs.tag`, `github.ref_name`) reach a shell only through `env:`, never by `${{ }}` inside `run:`.
- `scripts/release.sh`, `VERSION`, released sections of `CHANGELOG.md`, the line `id="release"` in `site/index.html`, `.github/workflows/agent.yml`, `.gitlab-ci.yml` and `azure/` are not edited.
- Bash conventions from `AGENTS.md`: `set -euo pipefail`, `[[ ]]`, quoted variables, English comments.
- Website: no inline style or script, no external resource.
- Commits: conventional commits, hook active (`git config core.hooksPath` returns `.githooks`), never `--no-verify`. End every message with `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`.
- Do not start the workflow, push a tag, or push the branch. Publishing is the maintainer's step.

## Review Focus

1. **Republishing an older release** (manual dispatch for `v0.4.0` after `v0.5.0` exists): `latest` and `0.4` must not move backwards. Test in Task 1.
2. **Version comparison is numeric**: with `v0.10.0` tagged, `v0.9.0` is not the newest. A text sort gets this wrong. Test in Task 1.
3. **Dispatch input that is not a release tag** (`main`, `v1.2`, `v1.0.0-rc1`, `v1.0.0; id`): refused before anything is built, and never interpreted by a shell. Test in Task 1; the `env:` rule is checked by review in Task 2.
4. **Publishing a tag from a newer checkout**: the dispatch runs the script from the default branch, whose `VERSION` is already higher. The version is read from the tag, not the working tree. Test in Task 1.
5. **One architecture fails**: no tag may be written. This is structural (`manifest` needs `build`, `fail-fast`), not testable locally. Check by review in Task 2.

## File Structure

| File | Responsibility |
|---|---|
| `scripts/image-tags.sh` (new) | Validate a release tag, print its image tags |
| `tests/image-tags.sh` (new) | Test of that script on a temporary repo |
| `.github/workflows/publish.yml` (new) | Build per architecture, push, manifest |
| `.github/workflows/ci.yml` | One more step: the new test |
| `.dockerignore` | Keep `docs` out of the image |
| `AGENTS.md` | New check, new script in the test rule, workflow under "Not without asking" |
| `README.md`, `site/index.html` | Lead with the published image |

---

### Task 1: `scripts/image-tags.sh`

**Files:**
- Create: `scripts/image-tags.sh`, `tests/image-tags.sh`
- Modify: `.github/workflows/ci.yml` (after the "Release test" step), `AGENTS.md` (section "Checks")

**Interfaces:**
- Produces: `scripts/image-tags.sh <git-tag>`. Prints one image tag per line on stdout (`X.Y.Z`, then optionally `X.Y`, then optionally `latest`) and exits 0. On a tag that is not `vX.Y.Z`, does not exist, or whose `VERSION` file differs: message `image-tags: …` on stderr, nothing on stdout, exit 1. It works on the repo it lives in (`cd` to its own parent directory).

- [ ] **Step 1: Write the failing test**

Create `tests/image-tags.sh`, mode 755:

```bash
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

echo "Image tags test passed"
```

- [ ] **Step 2: Run the test to verify it fails**

Run: `bash tests/image-tags.sh`
Expected: fails with `cp: … scripts/image-tags.sh: No such file or directory`.

- [ ] **Step 3: Write the script**

Create `scripts/image-tags.sh`, mode 755:

```bash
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
```

- [ ] **Step 4: Run the test to verify it passes**

Run: `bash tests/image-tags.sh`
Expected: last line `Image tags test passed`.

Then: `bash -n scripts/image-tags.sh tests/image-tags.sh` (no output) and, if installed, `shellcheck scripts/image-tags.sh tests/image-tags.sh` (no output).

- [ ] **Step 5: Add the test to CI and to the checks in `AGENTS.md`**

In `.github/workflows/ci.yml`, after the step "Release test":

```yaml
      - name: Image tags test
        run: bash tests/image-tags.sh
```

In `AGENTS.md`, section "Checks", add to the code block after the `tests/release.sh` line:

```bash
bash tests/image-tags.sh                             # must end with "Image tags test passed"
```

and extend the paragraph that starts "Every behaviour change in `bin/run.sh` gets a case" with the sentence:

```
Every behaviour change in `scripts/image-tags.sh` gets a case in `tests/image-tags.sh`.
```

- [ ] **Step 6: Run all checks**

Run: `bash tests/smoke.sh && bash tests/adapters.sh && bash tests/release.sh && bash tests/image-tags.sh`
Expected: each ends with its "… passed" line. (`tests/release.sh` copies the working tree, so it also proves the new files do not disturb a release.)

- [ ] **Step 7: Commit**

```bash
git add scripts/image-tags.sh tests/image-tags.sh .github/workflows/ci.yml AGENTS.md
git commit -m "build: add the script that names the image tags of a release"
```

---

### Task 2: Workflow `publish.yml`

**Files:**
- Create: `.github/workflows/publish.yml`
- Modify: `.dockerignore`, `AGENTS.md` (section "Not without asking")

**Interfaces:**
- Consumes: `scripts/image-tags.sh <git-tag>` from Task 1 (one image tag per line, exit 1 on a tag that is no release).

- [ ] **Step 1: Write the workflow**

Create `.github/workflows/publish.yml`:

```yaml
name: Publish image

# Publishes the Docker image of a release to the GitHub Container Registry, for amd64 and arm64.
# Runs when a release tag is pushed (see "Releases" in the README). A manual run publishes a
# release that is tagged already, e.g. one from before this workflow or one whose run failed.
on:
  push:
    tags: ['v*.*.*']
  workflow_dispatch:
    inputs:
      tag:
        description: 'Release tag to publish, e.g. "v0.4.0"'
        type: string
        required: true

permissions:
  contents: read

concurrency:
  group: publish-${{ inputs.tag || github.ref_name }}
  cancel-in-progress: false

env:
  IMAGE: ghcr.io/${{ github.repository }}

jobs:
  check:
    name: Check the tag
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    outputs:
      tag: ${{ steps.tags.outputs.tag }}
      version: ${{ steps.tags.outputs.version }}
      tags: ${{ steps.tags.outputs.tags }}
    steps:
      # The checkout of the run, not of the tag: a manual run for an older release uses the
      # current script. All tags are needed to tell whether this release is the newest.
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false

      # Stops here unless the tag is a release tag whose VERSION file agrees with it. The later
      # jobs only use the outputs of this step, never the input itself.
      - name: Image tags
        id: tags
        env:
          TAG: ${{ inputs.tag || github.ref_name }}
        run: |
          tags="$(scripts/image-tags.sh "$TAG")"
          {
            echo "tag=$TAG"
            echo "version=${TAG#v}"
            echo "tags=$(tr '\n' ' ' <<<"$tags")"
          } >>"$GITHUB_OUTPUT"
          echo "Publishing $TAG as: $(tr '\n' ' ' <<<"$tags")"

  build:
    name: Build (${{ matrix.arch }})
    needs: check
    runs-on: ${{ matrix.runner }}
    timeout-minutes: 45
    permissions:
      contents: read
      packages: write
    strategy:
      fail-fast: true
      matrix:
        include:
          - arch: amd64
            runner: ubuntu-24.04
          - arch: arm64
            runner: ubuntu-24.04-arm
    # Each matrix job sets the output named after its architecture only.
    outputs:
      amd64: ${{ steps.push.outputs.amd64 }}
      arm64: ${{ steps.push.outputs.arm64 }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          ref: refs/tags/${{ needs.check.outputs.tag }}
          persist-credentials: false

      # Docker's default builder cannot push an image by digest; a container builder can.
      - name: Create a builder
        run: docker buildx create --use

      - name: Build and push
        id: push
        env:
          ARCH: ${{ matrix.arch }}
          VERSION: ${{ needs.check.outputs.version }}
          GITHUB_TOKEN: ${{ github.token }}
        run: |
          labels=(
            --label "org.opencontainers.image.source=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"
            --label "org.opencontainers.image.version=$VERSION"
            --label "org.opencontainers.image.revision=$(git rev-parse HEAD)"
            --label "org.opencontainers.image.licenses=MIT"
          )

          # Build into the local Docker first and start what the image is for, as image.yml does.
          docker buildx build "${labels[@]}" --load -t maintenance-agent:check .
          [[ "$(docker run --rm maintenance-agent:check --version)" == *"$VERSION"* ]]
          docker run --rm --entrypoint claude maintenance-agent:check --version
          docker run --rm --entrypoint composer maintenance-agent:check --version

          # The same build again, from the builder's cache, pushed without a tag. The manifest
          # job gives the tags, so a release that built on one architecture only gets none.
          docker login ghcr.io -u "$GITHUB_ACTOR" --password-stdin <<<"$GITHUB_TOKEN"
          docker buildx build "${labels[@]}" --provenance=false \
            --metadata-file "$RUNNER_TEMP/metadata.json" \
            --output "type=image,name=$IMAGE,push-by-digest=true,name-canonical=true,push=true" .
          digest="$(jq -r '."containerimage.digest"' "$RUNNER_TEMP/metadata.json")"
          [[ "$digest" == sha256:* ]] || { echo "no digest in the build metadata" >&2; exit 1; }
          echo "$ARCH=$digest" >>"$GITHUB_OUTPUT"

  manifest:
    name: Tag the image
    needs: [check, build]
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    permissions:
      packages: write
    steps:
      - name: Join the architectures and tag
        env:
          VERSION: ${{ needs.check.outputs.version }}
          TAGS: ${{ needs.check.outputs.tags }}
          AMD64: ${{ needs.build.outputs.amd64 }}
          ARM64: ${{ needs.build.outputs.arm64 }}
          GITHUB_TOKEN: ${{ github.token }}
        run: |
          [[ "$AMD64" == sha256:* && "$ARM64" == sha256:* ]] \
            || { echo "a digest is missing: amd64='$AMD64' arm64='$ARM64'" >&2; exit 1; }
          docker login ghcr.io -u "$GITHUB_ACTOR" --password-stdin <<<"$GITHUB_TOKEN"
          args=()
          for tag in $TAGS; do
            args+=(--tag "$IMAGE:$tag")
          done
          docker buildx imagetools create "${args[@]}" "$IMAGE@$AMD64" "$IMAGE@$ARM64"
          docker buildx imagetools inspect "$IMAGE:$VERSION"
          {
            echo "Published \`$IMAGE\` with the tags: \`${TAGS% }\`"
            echo
            echo "A new package is private at first. Make it public once in the package settings."
          } >>"$GITHUB_STEP_SUMMARY"
```

- [ ] **Step 2: Check the workflow as far as it can be checked here**

Run, whichever is available (try in this order, the first that exists is enough):

```bash
actionlint .github/workflows/publish.yml
ruby -ryaml -e 'YAML.load_file(".github/workflows/publish.yml"); puts "ok"'
python3 -c 'import sys,yaml; yaml.safe_load(open(".github/workflows/publish.yml")); print("ok")'
```

Expected: no finding, or `ok`.

Then check the rules by reading the file:

```bash
grep -n 'run:' -A30 .github/workflows/publish.yml | grep -n '\${{' || echo "no expression inside a run block"
grep -n 'uses:' .github/workflows/publish.yml
```

Expected: `no expression inside a run block`, and every `uses:` line is `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1`.

Also run the `check` job's shell by hand against this repo, which has the tags `v0.1.0` to `v0.4.0`:

```bash
TAG=v0.4.0; tags="$(scripts/image-tags.sh "$TAG")"; echo "tags=$(tr '\n' ' ' <<<"$tags")"
TAG=v0.3.0; tags="$(scripts/image-tags.sh "$TAG")"; echo "tags=$(tr '\n' ' ' <<<"$tags")"
```

Expected: `tags=0.4.0 0.4 latest ` and `tags=0.3.0 0.3 `.

The build, the login, the push by digest, the arm64 runner and the manifest step cannot run here. Say so in the result; do not start the workflow.

- [ ] **Step 3: Keep `docs` out of the image**

`.dockerignore` becomes:

```
.env
site
docs
```

- [ ] **Step 4: Name the workflow in `AGENTS.md`**

In the section "Not without asking", replace the line

```
- Cutting a release (`scripts/release.sh` without `--dry-run`) or pushing a tag.
```

with

```
- Cutting a release (`scripts/release.sh` without `--dry-run`), pushing a tag or starting `.github/workflows/publish.yml`: a pushed release tag publishes the Docker image to the GitHub Container Registry.
```

- [ ] **Step 5: Run the checks**

Run: `bash tests/smoke.sh && bash tests/release.sh && bash tests/image-tags.sh`
Expected: each ends with its "… passed" line.

- [ ] **Step 6: Commit**

```bash
git add .github/workflows/publish.yml .dockerignore AGENTS.md
git commit -m "feat: publish the Docker image for amd64 and arm64 with every release"
```

---

### Task 3: README and website

**Files:**
- Modify: `README.md` (sections "Setup", "Agent in a container of its own", "Known limitations", "Testing locally", "Releases"), `site/index.html` (section "Try it")

**Interfaces:**
- Consumes: the image name and tag rules from Global Constraints.

The commands in the docs use the image without a tag (Docker then takes `latest`), so no version number in the docs goes stale with a release.

- [ ] **Step 1: README, "Setup"**

Directly under the heading `## Setup`, before `**GitHub**`, insert:

````markdown
**Image.** Every release is published as a Docker image for amd64 and arm64: `ghcr.io/thorsten/maintenance-agent`. It holds the orchestrator, the Claude Code CLI and the toolchains, so a setup can be checked without cloning this repo. Put the variables from [`.env.example`](.env.example) into a file `.env`, then:

```bash
docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent --doctor
```

Every [option](#command-line) works the same way, e.g. `--list` instead of `--doctor`. The tags are listed under [Releases](#releases). The pipelines below do not use the published image: they build it from their checkout, so a run always matches the checked-out state.
````

- [ ] **Step 2: README, "Agent in a container of its own"**

After the code block that ends with `AGENT_IMAGE=maintenance-agent bin/run.sh --dry-run --pr 'owner/repo#123'`, insert:

```markdown
The published image works as well: `AGENT_IMAGE=ghcr.io/thorsten/maintenance-agent:0.4.0`. Name a version there, so the agent's tools only change when you raise it.
```

Do not use a version higher than the one in `VERSION` at the time of writing; read `VERSION` and use that value.

- [ ] **Step 3: README, "Testing locally"**

At the end of the code block of that section, after the line `PLATFORM=github GITHUB_TOKEN=… GITHUB_OWNER=… LIST_ONLY=1 bin/run.sh`, add:

```bash

# The same with the published image instead of a clone
docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent --list
```

and after the code block the paragraph:

```markdown
`docker run --env-file` reads the file itself and is stricter than `bin/run.sh`: it takes everything after the `=` literally, so write the values without quotes and without `export`.
```

- [ ] **Step 4: README, "Releases"**

After the paragraph that ends with "let your pipeline check out a tag instead of `main`.", insert:

```markdown
Pushing a release tag also publishes the Docker image `ghcr.io/thorsten/maintenance-agent` for amd64 and arm64 (`.github/workflows/publish.yml`):

| Image tag | Points to |
|---|---|
| `1.2.3` | Exactly that release, never moved |
| `1.2` | The newest patch release of that minor version |
| `latest` | The newest release |

There is no tag for the major version alone while the version is below 1.0.0. A release from before this workflow, or one whose publishing failed, is published by starting the workflow by hand with its tag.
```

In the code block of that section, change the comment of the last line from

```
git push origin main v0.2.0          # publishing stays a manual step
```

to

```
git push origin main v0.2.0          # a manual step; the pushed tag publishes the image
```

- [ ] **Step 5: README, "Known limitations"**

Add as the last bullet of that section:

```markdown
- **The published image has not been pulled by anyone but its workflow yet.** It is built once per release with the defaults of the `Dockerfile` (PHP 8.5, Chromium libraries). Another PHP version, other browsers or further runtimes still need an image of your own, built from the `Dockerfile` or on top of the published one. The Debian and PHP packages in it are the ones the package servers offered on the day of the release.
```

- [ ] **Step 6: Website, "Try it"**

In `site/index.html`, replace the paragraph that starts with `<p class="text">It needs <code>git</code>, <code>curl</code>, <code>jq</code> and the Claude Code CLI, or the Docker image from the repository.` (one line) with:

```html
      <p class="text">These commands need <code>git</code>, <code>curl</code>, <code>jq</code> and the Claude Code CLI. The published Docker image brings them along and needs no clone, only the <code>.env</code> file. The same check with it:</p>
      <div class="command">
        <pre><code id="image-command">docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent --doctor</code></pre>
        <button type="button" class="copy" data-copy="image-command" hidden>Copy</button>
        <span class="copy-status" role="status"></span>
      </div>
      <p class="text">For the nightly runs, the <a href="https://github.com/thorsten/maintenance-agent#setup">setup guide</a> lists the tokens and pipeline schedules for each platform.</p>
```

- [ ] **Step 7: Check**

```bash
grep -c 'id="image-command"' site/index.html          # 1
grep -c 'data-copy="image-command"' site/index.html   # 1
grep -n 'style=\|<script>\|onclick=' site/index.html  # no new hit compared with: git diff main -- site/index.html
git diff main -- site/index.html | grep 'id="release"' || echo "release line untouched"
grep -c 'ghcr.io/thorsten/maintenance-agent' README.md  # at least 5
bash tests/release.sh                                   # "Release test passed": the release line still matches
```

Expected as in the comments.

- [ ] **Step 8: Commit**

```bash
git add README.md site/index.html
git commit -m "docs: lead the setup with the published image"
```

---

## After the last task

Report to the maintainer, in this order:

1. What was verified locally (the four test scripts, the YAML check) and what was not (everything in `publish.yml` from the build on).
2. The two manual steps: start "Publish image" by hand with the newest existing tag after the merge; then set the package `maintenance-agent` to public once in its settings on GitHub.
3. Until both are done, the `docker run` commands in README and website fail with a pull error.
