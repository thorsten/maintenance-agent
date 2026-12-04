# A GitHub Action that runs the Maintenance Agent

Date: 2026-12-04
Status: design approved in conversation, awaiting review of this spec

## Goal

Someone who wants the Maintenance Agent on GitHub should not have to copy this repo and keep the
copy up to date. One workflow file in a repo of their own is enough:

```yaml
on:
  schedule:
    - cron: '17 4 * * *'
  workflow_dispatch:

jobs:
  agent:
    runs-on: ubuntu-latest
    timeout-minutes: 55
    steps:
      - uses: thorsten/maintenance-agent@v0.6.0
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

Success means: that workflow, with a GitHub App set up as the README describes, processes the
update PRs of the owner's repos exactly as this repo's own nightly run does, using the image
published for the version of the action.

## Decisions taken with the maintainer

- The action covers the agent run only. Renovate or Dependabot stays the user's own setup.
- The form is a composite action (`action.yml` in the repo root), not a reusable workflow. The
  user keeps schedule, runner, timeout and further steps in their own hands.
- By default orchestrator and agent share one container, as in this repo's pipeline. The agent in a
  container of its own is an option (`isolated: true`). The isolated mode has not run on a Linux
  runner yet (README, "Known limitations"), so it is not the default.
- This repo's own `agent.yml` uses the action, so every nightly run exercises it.

## Out of scope

- Renovate.
- Outputs of the action.
- A listing in the GitHub Marketplace.
- A personal access token instead of a GitHub App.
- GitLab and Azure DevOps equivalents.

## Interface: `action.yml`

| Input | Default | Meaning |
|---|---|---|
| `app-client-id` | required | Client ID of the GitHub App |
| `app-private-key` | required | Private key of the GitHub App |
| `anthropic-api-key` | empty | Model access. Empty: the model access comes from `env`, see below |
| `owner` | owner of the calling repo | User or organisation whose repos are searched. Also the owner the app token is created for |
| `max-prs` | `5` | `MAX_PRS` |
| `dry-run` | `false` | `true`: `DRY_RUN=1` |
| `list-only` | `false` | `true`: `LIST_ONLY=1` |
| `only-pr` | empty | `ONLY_PR` |
| `isolated` | `false` | `true`: the orchestrator runs on the runner and starts the agent in a container of its own (`AGENT_IMAGE`) |
| `image` | the published image of the action's version | Image to use instead, e.g. one with another PHP version |
| `pass-env` | empty | Names of further environment variables to hand to the run, separated by commas or line breaks |

The boolean inputs accept `true` and `false`. An empty value counts as `false`, because the manual
inputs of a workflow are empty on a scheduled run. Anything else stops the step with an error, so a
typo does not silently turn a dry run into a real one.

A setting that has an input is set with the input only. If `DRY_RUN`, `LIST_ONLY`, `ONLY_PR`,
`MAX_PRS` or `GITHUB_OWNER` is set and not empty in the environment of the step, the step stops
with an error: otherwise the default of the input would win without a word and `DRY_RUN=1` would
become a real run.

The action has no outputs.

### Further settings

Every other setting of `bin/run.sh` is an environment variable. The user sets it with `env:` on
the step. In the shared mode the action hands a fixed list of names into the container, each only
if it is set:

`BRANCH_PREFIX`, `MAX_TURNS`, `CI_LOG_LINES`, `NEEDS_HUMAN_LABEL`, `AGENT_LABEL`, `REPORT_LANGUAGE`,
`ALLOWED_TOOLS`, `AGENT_NAME`, `AGENT_EMAIL`, `GITHUB_SEARCH_SCOPE`, `GITHUB_API`,
`GITHUB_GRAPHQL_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`,
`ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`.

`pass-env` adds names to that list, for model access through Bedrock, Vertex or Foundry. The
environment is never passed wholesale. Names in `pass-env` have to be valid variable names;
anything else stops the step.

In the isolated mode the orchestrator is a process on the runner and sees the step's environment
as it is. What reaches the agent container is governed by `AGENT_ENV`, as documented in the README;
the action changes nothing about that, and `bin/run.sh` keeps refusing platform tokens there.

### Which image

The action reads the `VERSION` file that is checked out with it (`$GITHUB_ACTION_PATH/VERSION`) and
uses `ghcr.io/thorsten/maintenance-agent:<version>`. This is right for a call by tag and for a call
pinned to a commit SHA, and it needs no change to `scripts/release.sh`. A call by `@main` between
two releases uses the image of the last release with the action code of `main`; the README says so
and recommends a tag.

The input `image` replaces that image in both modes.

## Structure

- **`action.yml`**: two steps and no logic.
  1. `actions/create-github-app-token`, pinned to the commit SHA `agent.yml` uses today, with
     `client-id`, `private-key` and `owner`.
  2. `scripts/action.sh`, with the inputs and the token handed over as environment variables. No
     input is interpolated into the script text.
- **`scripts/action.sh`**: the logic.
  - Checks the inputs.
  - Determines the image.
  - Shared mode: `docker run --rm` with the variables passed by name (`-e NAME`, never
    `-e NAME=value`, so no secret appears in a command line) and a directory for the summary.
  - Isolated mode: runs `bin/run.sh` from the action's checkout with `AGENT_IMAGE` set to the image.
  - Appends the run summary to `GITHUB_STEP_SUMMARY`, also when the run failed, and exits with the
    exit code of the run.
- **`tests/action.sh`**: checks the script with a `docker` stub and a stub of `bin/run.sh`. It
  joins the checks in `AGENTS.md` and in `ci.yml`.

`AGENTS.md` says that logic does not belong in the pipelines; an action file is the same kind of
place, hence the script.

## This repo's own run

`.github/workflows/agent.yml` keeps its schedule, its manual inputs, its permissions and its
concurrency group. Its steps become: checkout, build the image from the checkout, then
`uses: ./` with `image: maintenance-agent`, the manual inputs, `max-prs` from `vars.MAINT_MAX_PRS`
and `isolated` from `vars.MAINT_AGENT_ISOLATED`. The token step, the `docker run` block and the
summary step in the workflow are removed, because the action does them.

The run still matches the checked-out code, as decided for the published image. What changes: a
defect in the action now hits this repo's nightly run. That is the point of using it here, and the
first manual run after the merge is a dry run.

## Documentation

- **README, "Setup", GitHub**: the workflow above as the recommended way; copying or forking the
  repo remains described as the way to change the prompt, the adapters or the Renovate rules.
- **README, new section "GitHub Action"**: the input table, the list of passed variables,
  `pass-env`, the isolated mode, which image is used, and the note on `@main`.
- **README, "Releases"**: the inputs of the action and the list of passed variables join what
  counts as a breaking change.
- **README, "Layout"**: rows for `action.yml` and `scripts/action.sh`.
- **README, "Known limitations"**: the action has not run outside this repo.
- **Website**: the workflow as the way to run the agent nightly on GitHub. No inline style or
  script, no external resource. The release line is not touched.
- **AGENTS.md**: the new check, the test rule for `scripts/action.sh`, and the action's inputs as
  part of the public interface.

The examples name `@v0.6.0`. That version exists only after the next release. Until then the
example does not work; the release follows the merge.

## Security

- The platform token and the keys reach the script and the container through the environment
  only, never through a command line and never through the log.
- The fixed list and `pass-env` are the only way a variable gets into the shared container.
- No path beyond the summary directory is mounted in the shared mode. The Docker socket is not
  mounted in either mode.
- The security invariants of `AGENTS.md` are not touched: `bin/run.sh`, the adapters and the
  prompt do not change.

## Verification

- `tests/action.sh`, written first:
  - the image tag comes from `VERSION`; `image` overrides it;
  - no secret value appears in the arguments of `docker`;
  - a listed variable is passed only when set; an unlisted one is not passed; `pass-env` adds one;
    an invalid name in `pass-env` is refused;
  - the boolean inputs map to `1` and `0`, an empty one to `0`, and any other value is refused;
  - `only-pr` with spaces and shell characters arrives unchanged;
  - the isolated mode calls `bin/run.sh` with `AGENT_IMAGE` and does not call `docker run`;
  - the summary is appended also after a failed run, and the exit code of the run is returned.
- The existing checks still pass.
- Not verifiable before merge: `action.yml` on a real runner, the token step inside a composite
  action, `uses: ./` in `agent.yml`. The first proof is a manual start of this repo's "Maintenance
  agent" workflow with `dry_run`, by the maintainer.

## Risks

- **The nightly run of this repo depends on the action.** Mitigated by the dry run after the merge;
  the old steps are one `git revert` away.
- **An action input is hard to change later.** The inputs mirror existing options of `bin/run.sh`
  one to one, so they are as stable as those.
- **The app token is valid for one hour.** The example sets `timeout-minutes: 55`, as `agent.yml`
  does; the README section says why.
