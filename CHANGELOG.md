# Changelog

Notable changes per release. `scripts/release.sh` writes the sections from the commit messages
([Conventional Commits](https://www.conventionalcommits.org)); versions follow
[Semantic Versioning](https://semver.org). What counts as a breaking change is listed in the
[README](README.md#releases).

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
