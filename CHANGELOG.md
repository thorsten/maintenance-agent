# Changelog

Notable changes per release. `scripts/release.sh` writes the sections from the commit messages
([Conventional Commits](https://www.conventionalcommits.org)); versions follow
[Semantic Versioning](https://semver.org). What counts as a breaking change is listed in the
[README](README.md#releases).

## 0.12.0 (2026-12-08)

### Features

- **image:** add the rust toolchain (369e267)
- **renovate:** merge cargo dev dependencies up to minor without review (b8f9965)

## 0.11.0 (2026-12-05)

### Features

- **setup:** set up gitlab with one script (410bfd4)
- run renovate from the templates for gitlab and azure devops (909d581)

## 0.10.0 (2026-12-05)

### Features

- run on gitlab and azure devops without a copy of this repo (7ec6dbc)

### Fixes

- hide the pipeline tokens from the agent process (1378ea9)

## 0.9.0 (2026-12-05)

### Features

- **setup:** start the first run on request and take the mode from a variable (29fc566)
- **site:** bring in the colours of the icon (b69f81c)

## 0.8.0 (2026-12-05)

### Features

- **setup:** add a script that creates the GitHub App and stores its values (5a0b39c)

### Fixes

- **setup:** create the app where the repo lives and accept the address any time (7325d16)
- **release:** raise the release of the setup script and its command (62571ab)

## 0.7.0 (2026-12-05)

### Features

- **action:** accept the token of a Claude subscription as an input (a584301)
- **site:** explain the problem and show the flow as a graphic (ff06f05)

### Fixes

- **release:** raise the version in the workflow examples (563d835)

## 0.6.1 (2026-12-04)

No user-facing changes.

## 0.6.0 (2026-12-04)

### Features

- add a GitHub Action that runs the agent with the published image (b4333ae)

### Fixes

- stop the action when a setting with an input is set in the environment (0ab9d3f)

## 0.5.0 (2026-12-04)

### Features

- publish the Docker image for amd64 and arm64 with every release (641d4b1)

### Fixes

- name the image tags when they are written, not before the builds (8c557a0)
- write the name as Maintenance Agent in PR comments, run summary and website (08f845d)

## 0.4.0 (2026-12-03)

### Features

- run the agent in a container of its own with AGENT_IMAGE (b5cde2b)
- **site:** show the version and release date (9b67596)
- read all pages of open PRs (7723483)

### Fixes

- **prompt:** tell the agent that nothing is pushed after needs-human (3a9b95a)
- stop the run when the agent container cannot start (ffe71b2)
- name a PR that is left out because its details cannot be read (31b1c02)

## 0.3.0 (2026-12-03)

### Features

- **renovate:** hand RENOVATE_AUTODISCOVER_FILTER to Renovate on GitHub and Azure (996f1e5)
- hand the output of failed CI jobs to the agent (ceec807)

### Fixes

- round the cost of a run to cents (d9dc713)

## 0.2.0 (2026-12-02)

### Breaking changes

- write the label and status comment of the agent convention (165402d)

### Fixes

- **release:** show the smoke test output on failure (1629dca)
- keep the agent identity when the environment sets one (b2b68b6)

## 0.1.0 (2026-12-02)

### Features

- **release:** add versioning, changelog and release script (7e969c7)
- **site:** add project website for GitHub Pages (851a8d4)
- **cli:** add options, env file and doctor mode (1f0ca70)
- add single-PR runs, list-only preview and run summary (2b21b8d)
