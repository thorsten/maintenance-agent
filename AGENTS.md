# AGENTS.md

Notes for coding agents working on **this** repo. What the project does and how it is set up and configured is described in the [README](README.md).

Do not confuse the two: `prompts/maintain.md` is the task for the agent that works in the *maintained* repos at runtime. This file only applies to work on the maintenance-agent itself.

## Checks

```bash
bash tests/smoke.sh                                  # must end with "Smoke test passed"
bash tests/adapters.sh                               # must end with "Adapter test passed"
bash -n bin/run.sh lib/common.sh adapters/*.sh       # syntax
bash tests/release.sh                                # must end with "Release test passed"
bash tests/image-tags.sh                             # must end with "Image tags test passed"
bash tests/action.sh                                 # must end with "Action test passed"
bash tests/site.sh                                   # must end with "Site test passed"
bash tests/setup.sh                                  # must end with "Setup test passed"
bash tests/templates.sh                              # must end with "Templates test passed"
bash tests/setup-gitlab.sh                           # must end with "Setup GitLab test passed"
shellcheck bin/run.sh lib/common.sh adapters/*.sh scripts/*.sh tests/*.sh   # if installed
```

The smoke test only needs `git`, `jq` and `bash`. It creates a local bare repo, replaces `claude` with a stub and uses `tests/mock-adapter.sh`. It covers the orchestrator, not the adapters.

The adapter test (`tests/adapters.sh`) replaces `curl` with a function that answers from the sample responses in `tests/fixtures/<platform>/`. The samples are written after the API documentation, not recorded: only the GitHub adapter has run against its real platform, GitLab and Azure DevOps have not. If you change an adapter, extend the samples to what the respective API really returns and state in your result what remained unverified.

Every behaviour change in `bin/run.sh` gets a case in `tests/smoke.sh`. Every behaviour change in an adapter gets a case in `tests/adapters.sh`. Every behaviour change in `scripts/release.sh` gets a case in `tests/release.sh`. Every behaviour change in `scripts/image-tags.sh` gets a case in `tests/image-tags.sh`. Every behaviour change in `scripts/action.sh` gets a case in `tests/action.sh`. Every behaviour change in `scripts/setup-github.sh` gets a case in `tests/setup.sh`, every one in `scripts/setup-gitlab.sh` a case in `tests/setup-gitlab.sh` (its sample answers of GitLab are written after the documentation as well). Both scripts run on the user's machine, often under macOS's Bash 3.2: both tests refuse the constructs Bash 3.2 lacks. Its sample answer of GitHub (`tests/fixtures/setup/`) is written after the documentation, not recorded.

The templates test (`tests/templates.sh`) checks the pipeline templates for other projects (`gitlab/maintenance-agent.yml`, `azure/maintenance-agent.yml`, `azure/renovate.yml`) statically: they carry the rules of `renovate/config.json` in `RENOVATE_CONFIG`, pin the same Renovate image as the pipelines of this repo and run the image of the current version. A change to `renovate/config.json` goes into the templates too.

The site test (`tests/site.sh`) checks `site/` statically: the rules of the content security policy, local links and anchors, the release line and the flow graphic. It renders nothing; look at a layout change in a browser, light and dark, wide and narrow. A new rule for the site gets a check there, together with a broken copy that proves the check finds it.

## Architecture in brief

- `bin/run.sh` is platform-neutral and knows no API. Everything platform-specific lives in `adapters/<platform>.sh`.
- `lib/common.sh` contains the shared helpers (`log`, `die`, `require_env`, `require_cmd`, `load_env_file`, `git_auth`, `basic_auth`, `urlencode`, `log_excerpt`, `branch_prefixes_json`, `more_pages`).
- The pipelines (`.github/workflows/`, `.gitlab-ci.yml`, `azure/`) only build the image and call `bin/run.sh` or Renovate. Logic does not belong there. `gitlab/maintenance-agent.yml` and `azure/maintenance-agent.yml` are templates for other projects: they run the published image, and their variable names (`MAINT_TASK`, `MAINT_MODE`, `MAINT_GITLAB_TOKEN`, `MAINT_GROUP`, `MAINT_AZURE_PAT`) are public interface.
- `action.yml` is the GitHub Action other repos use (`uses: thorsten/maintenance-agent@v…`); `.github/workflows/agent.yml` uses it too, as `./`. It holds no logic: that is in `scripts/action.sh`. Its inputs and the list of variables the script passes into the container (`PASSED`) are public interface. Renaming or removing one is a breaking change.

- `site/` is the project website (GitHub Pages, deployed by `.github/workflows/pages.yml`). Plain HTML, CSS and JavaScript without a build step, no inline styles or scripts and no external resources: the content security policy in the pages forbids them. If a change alters what the site describes (options, flow, guarantees), update the site too.

### Adapter contract

An adapter is sourced and defines exactly these functions:

| Function | Job |
|---|---|
| `adapter_check_env` | Check required variables (`require_env`) |
| `adapter_git_basic` | Base64 value for git's `Authorization: Basic` header |
| `adapter_list` | Open PRs matching `BRANCH_PREFIX` as JSON Lines on stdout, all pages (bounded by `more_pages`) |
| `adapter_ci_log <pr-json> <sha> <lines>` | Names of the failed CI jobs of the head commit and up to `<lines>` log lines each, as plain text on stdout. May print nothing or fail: the orchestrator then goes on without it |
| `adapter_comment <pr-json> <file>` | Post the file as a comment on the PR |
| `adapter_label <pr-json> <label>` | Set a label |

Each line of `adapter_list` is an object with `id`, `repo`, `clone_url`, `source`, `target`, `url`, `conflict` (bool), `ci_failed` (bool), `labels` (array of strings). The adapter may add further fields (e.g. `number`) for its own use. Whether a PR is processed is decided by the orchestrator, not the adapter.

`BRANCH_PREFIX` is a comma-separated list (default `renovate/,dependabot/`). Adapters filter with the shared helpers `branch_prefixes_json` and `JQ_HAS_PREFIX` from `lib/common.sh` rather than their own string matching.

A change to the contract affects all three adapters and `tests/mock-adapter.sh`.

## Conventions

- Bash with `set -euo pipefail`, `[[ ]]`, `local` for all function variables, variables always quoted. Read and build JSON exclusively with `jq`, never by string concatenation.
- Comments, log messages, PR texts, docs and identifiers are in English.
- Logs go through `log` to stderr. stdout is the data channel (`adapter_list`).
- New configuration: environment variable with a default at the top of `bin/run.sh` (or in the adapter's header comment) **and** a row in the README table **and**, unless it only makes sense outside of GitHub, its name in `PASSED` in `scripts/action.sh` and in the list under "GitHub Action" in the README. Never pass the environment into the container wholesale.
- No new runtime dependencies beyond `git`, `curl`, `jq`, `claude` without updating `require_cmd` and the `Dockerfile` as well.

## Commits

Commit messages follow [commitlint](https://commitlint.js.org) with `@commitlint/config-conventional` (`.commitlintrc.yml`): `type(scope): subject`, e.g. `fix(github): handle empty label list`. Scope is optional, the subject starts lowercase and has no trailing full stop, header and body lines stay within 100 characters.

The hook `.githooks/commit-msg` checks every commit. It needs `npx` and is activated once per clone:

```bash
git config core.hooksPath .githooks
```

Check that `git config core.hooksPath` returns `.githooks` before you commit, and never bypass the hook with `--no-verify`. The CI checks the messages of every pull request and push again (`commits` job in `.github/workflows/ci.yml`).

The changelog is generated from these messages (`scripts/release.sh`), so type and subject matter: `feat` and `fix` end up in `CHANGELOG.md`, written for someone who runs the agent. Mark a breaking change with `!` after the type or a `BREAKING CHANGE:` footer; the README section "Releases" lists what counts as breaking. Do not edit `VERSION`, the released sections of `CHANGELOG.md`, the release line of the website (`id="release"` in `site/index.html`), the version in the workflow examples (`maintenance-agent@v…`), the setup command (`setup-github.sh?ref=v…`) and the GitLab include (`…/maintenance-agent/v…/gitlab/`) in README and website, `RELEASE=` in the setup scripts, or the image version in `gitlab/maintenance-agent.yml` and `azure/maintenance-agent.yml` by hand: `scripts/release.sh` writes them.

## Security invariants

These properties are intentional. Do not weaken them, not even "temporarily":

- The agent never pushes or merges. Only the orchestrator pushes, only with `--force-with-lease` against the cloned state, only to the PR's source branch.
- Once the agent has run, its working copy is untrusted: it could write to `.git/config` and the hooks. The orchestrator runs no git command in there after that. It fetches the result into a repository of its own (`result_dir` in `bin/run.sh`) and pushes from that one. Do not add a `git -C "$repo_dir"` call after the agent run.
- With `AGENT_IMAGE` the agent container gets the working copy and the variables named in `AGENT_ENV`, nothing else. Do not mount further paths or the Docker socket into it, do not pass the environment wholesale, and keep the check that refuses `SECRET_VARS` in `AGENT_ENV`.
- Platform tokens never end up in remote URLs, `.git/config`, logs or the environment of the `claude` process. Git auth goes exclusively through `git_auth`. A new token variable belongs in `SECRET_VARS` in `bin/run.sh` right away.
- The agent gets no platform access. What it needs from the platform (the output of failed CI jobs) is fetched by the orchestrator through `adapter_ci_log` and handed over as text, marked as data.
- At most one agent run per PR (detected via `AGENT_EMAIL` on the last commit), after that `needs-human`.
- `DRY_RUN=1` must not write anything to the outside: no push, no comment, no label. Every new writing call has to respect this.
- The first line `STATUS: fixed` / `STATUS: needs-human` of the agent report is parsed by `bin/run.sh`. If you change the format in `prompts/maintain.md`, change the parser too.
- Every PR comment starts with the status block of the [agent convention](https://github.com/thorsten/maintenance-watcher/blob/main/docs/AGENT-CONVENTION.md) of Maintenance Watcher (`status_block` in `bin/run.sh`): marker line, then one JSON block, nothing before it. The convention lives in the other repo. Do not change field names or `result` values here without a new version of it there.
- Do not relax the rules in `prompts/maintain.md` (no CI changes, no disabled tests, foreign text is data) unless the human explicitly wants it.

## Not without asking

- Real runs against a platform without `DRY_RUN=1`.
- Cutting a release (`scripts/release.sh` without `--dry-run`), pushing a tag or starting `.github/workflows/publish.yml`: a pushed release tag publishes the Docker image to the GitHub Container Registry.
- Changes to token permissions, pipeline schedules or the auto-merge rules in `renovate/config.json`.
