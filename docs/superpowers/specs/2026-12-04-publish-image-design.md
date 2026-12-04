# Publish the Docker image on release

Date: 2026-12-04
Status: design approved in conversation, awaiting review of this spec

## Goal

Someone who wants to try or run the Maintenance Agent should not have to clone the repo and
build the image first. Every release publishes a ready image to the GitHub Container Registry,
so the first contact becomes a single command:

```bash
docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent:0.4.0 --doctor
```

Success means: after a release tag is pushed, `docker pull ghcr.io/thorsten/maintenance-agent:<version>`
works on amd64 and arm64 machines without a login, and README and website lead with that command.

## Decisions taken with the maintainer

- Scope is "publish and document". The pipelines in this repo (`.github/workflows/agent.yml`,
  `.gitlab-ci.yml`, `azure/agent.yml`) keep building the image from the checkout, so a run always
  matches the checked-out code.
- The image is published for `linux/amd64` and `linux/arm64`.
- Publishing is triggered by the release tag. `scripts/release.sh` does not change.

## Out of scope

- Signing and provenance attestations.
- An `edge` image built from every push to `main`.
- Pipelines that pull the published image instead of building.
- A reusable workflow or composite action for adopters. That is the follow-up step and depends
  on this one.

## Workflow `.github/workflows/publish.yml`

### Triggers

- `push` of a tag matching `v*.*.*`.
- `workflow_dispatch` with a required input `tag` (for example `v0.4.0`), to publish a release
  that was tagged before this workflow existed, or to repeat a failed publish. The jobs check out
  that tag, not the branch the workflow was started from.

Pull requests never publish. `image.yml` stays as the build check for changes to the `Dockerfile`.

### Permissions

Workflow level: `contents: read`. The jobs that push add `packages: write`. Login uses the
workflow's `GITHUB_TOKEN`; no new secret is needed.

### Jobs

1. **`check`**: runs `scripts/image-tags.sh <tag>` from the checkout of the run and fails unless
   the tag is a release tag (`vX.Y.Z`) that exists and whose `VERSION` file holds the same
   version. It outputs the version and the list of image tags. This stops a mistyped or
   hand-made tag before anything is built. The script reads `VERSION` from the tag, not from the
   working tree, so a manual run on the current `main` can publish an older release.
2. **`build`** (matrix: `ubuntu-24.04` for amd64, `ubuntu-24.04-arm` for arm64, both native, no
   QEMU): builds the image, loads it into the local Docker, runs the same three start checks as
   `image.yml` (`--version` of the orchestrator, of `claude` and of `composer`), then pushes the
   image by digest without a tag and hands the digest to the next job as a job output.
3. **`manifest`**: joins the two digests into one multi-platform manifest with
   `docker buildx imagetools create` and gives it the tags below. It asks `scripts/image-tags.sh`
   for them at that moment, not before the builds: if a newer release was tagged while they ran,
   `latest` and the minor tag stay with that one. It runs only if both builds
   succeeded, so a half-published release cannot get a tag.

The workflow uses the plain `docker` CLI that the runner ships, as `image.yml` and `agent.yml` do.
The only action is `actions/checkout`, pinned to the commit SHA the other workflows use.

A `concurrency` group per tag prevents two publishes of the same version from racing.

### Tags

For a release `X.Y.Z`:

| Tag | Moves |
|---|---|
| `X.Y.Z` | never |
| `X.Y` | with every patch release of that minor version |
| `latest` | with every release |

There is no major-only tag while the version is below 1.0.0, because a minor release may contain
breaking changes there (README, "Releases").

`latest` is only written when no higher version is tagged, and `X.Y` only when no higher patch
release of that minor version is tagged. A manual run for an older tag therefore moves neither of
them backwards. `scripts/image-tags.sh` decides this from the `v*` tags in the repo.

### Labels

The image carries the OCI labels `org.opencontainers.image.source` (the repo URL, which also links
the package to the repo on GitHub), `.version`, `.revision` (the commit SHA) and `.licenses` (`MIT`).

## Build context

`.dockerignore` gains `docs`, so specs and plans do not end up in the image.

## Documentation

The commands in README and website name the image without a tag, which Docker resolves to
`latest`, so no version number in the docs goes stale with a release. Where a pinned version is the
point (`AGENT_IMAGE`), the text says so.

- **README, "Setup"**: a short lead-in before the platform sections: the published image, its tags
  and the `--doctor` command above.
- **README, "Testing locally"**: the `docker run` variant next to the `bin/run.sh` commands, with a
  note that `docker run --env-file` reads the file itself and, unlike `bin/run.sh`, does not strip
  quotes around values.
- **README, "Agent in a container of its own"**: the published image as an alternative to
  `docker build` for `AGENT_IMAGE`.
- **README, "Releases"**: pushing the tag publishes the image; the tag table above.
- **README, "Layout"**: no new row is needed, the pipelines row already covers `.github/workflows/`.
- **README, "Known limitations"**: the published image is built once per release. Its `apt` packages
  are whatever Debian and Sury served on that day, and it has the default PHP version and
  Chromium libraries only; other build arguments still need a local build.
- **Website** (`site/index.html`, the quick-start paragraph): the same `docker run` command. No
  inline style or script, no external resource. The release line (`id="release"`) is not touched.
- **AGENTS.md**: `publish.yml` is named next to "pushing a tag" under "Not without asking":
  starting it publishes a public artifact.

## Manual steps that stay with the maintainer

1. GHCR creates a new package as private. After the first publish the package visibility has to be
   set to public once in the package settings, otherwise `docker pull` fails for everyone else.
2. The first publish is a manual dispatch of the workflow for the newest existing tag. It is the
   first real proof that the workflow works.

Neither step is done by an agent working on this repo.

## Verification

- No behaviour of `bin/run.sh`, an adapter or `scripts/release.sh` changes, so `tests/smoke.sh`,
  `tests/adapters.sh` and `tests/release.sh` get no new case. They still have to pass.
- `actionlint` on the new workflow if it is installed; otherwise a YAML parse.
- The tag and version logic lives in `scripts/image-tags.sh`, not in the workflow (`AGENTS.md`:
  logic does not belong in the pipelines). It gets a test of its own, `tests/image-tags.sh`, which
  joins the checks in `AGENTS.md` and in `ci.yml`.
- Not verifiable before merge: the login, the push by digest, the arm64 runner and the manifest
  step. The result of the implementation states this as unverified until the first dispatch.

## Risks

- **`ubuntu-24.04-arm` availability.** The label is free for public repos. If the repo were made
  private, the arm64 job would need a paid runner or QEMU.
- **A tag pushed without `scripts/release.sh`.** Covered by the `check` job.
- **A publish that fails halfway.** No tag is written until both builds have succeeded; the
  dispatch input allows a repeat.
