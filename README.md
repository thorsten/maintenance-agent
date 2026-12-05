# maintenance-agent

Website: <https://thorsten.github.io/maintenance-agent/>

A central repo that makes dependency updates mergeable across any number of projects. Renovate or Dependabot creates the update PRs, a Claude Code agent fixes merge conflicts and red CI, a human reviews and merges. Runs on GitHub, GitLab and Azure DevOps with the same core.

With Renovate, the maintained repos do not need a file of their own. Dependabot is configured per repo, see [Dependabot](#dependabot).

## How it works

1. **Renovate** runs at night, uses `autodiscover` to find all repos the token has access to (narrowed down by `RENOVATE_AUTODISCOVER_FILTER`, see [Configuration](#configuration)), and opens update PRs. It merges patches and dev dependencies itself when CI is green.
2. **The agent** runs a few hours later. `bin/run.sh` uses the platform adapter to fetch all open PRs whose branch starts with `renovate/` or `dependabot/` and that have a conflict or a red CI.
3. Per PR: clone, fetch the output of the failed CI jobs, start Claude Code headless with `prompts/maintain.md`. The agent rebases, regenerates lockfiles, adapts code and runs the checks that the repo's CI prescribes.
4. The orchestrator fetches the agent's commits into a repository of its own, pushes them from there and posts its report as a comment on the PR. If the agent gets stuck, the PR gets the label `needs-human` instead of a push. Every PR the agent worked on gets the label `maintenance-agent`.

Every run ends with a summary table (PR, outcome, turns, cost) in the log; on GitHub it also appears as the job summary. `ONLY_PR` targets a single PR, for example via the inputs of a manual workflow run. It does not override the other rules: a PR with the label `needs-human` or without conflict and red CI is still skipped.

There is at most one agent run per PR: if the last commit is already from the agent and CI is still red, the PR is only labelled.

## Layout

| Path | Purpose |
|---|---|
| `bin/run.sh` | Orchestrator, platform-neutral |
| `action.yml`, `scripts/action.sh` | GitHub Action for other repos and the run behind it |
| `prompts/maintain.md` | Generic task for the agent |
| `adapters/{github,gitlab,azure}.sh` | List PRs, comment, label, Git auth |
| `renovate/config.js` | Shared Renovate rules |
| `Dockerfile` | Core image with CLI and toolchains |
| `.github/workflows/`, `.gitlab-ci.yml`, `azure/` | Scheduled pipelines per platform |
| `tests/smoke.sh` | Local run without a platform and without a real agent |
| `tests/adapters.sh`, `tests/fixtures/` | Checks the adapters against sample API responses |
| `tests/action.sh` | Checks the run behind the action with a stub of Docker |
| `VERSION`, `CHANGELOG.md` | Current version and the changes per release |
| `scripts/release.sh` | Cuts a release: checks, version, changelog, commit, tag |
| `tests/release.sh` | Checks the release script on a copy of the repo |
| `site/` | Project website, published to GitHub Pages by `.github/workflows/pages.yml` |

## Setup

**Image.** Every release is published as a Docker image for amd64 and arm64: `ghcr.io/thorsten/maintenance-agent`. It holds the orchestrator, the Claude Code CLI and the toolchains, so a setup can be checked without cloning this repo. Put the variables from [`.env.example`](.env.example) into a file `.env`, then:

```bash
docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent --doctor
```

Every [option](#command-line) works the same way, e.g. `--list` instead of `--doctor`. The tags are listed under [Releases](#releases). The pipelines below do not use the published image: they build it from their checkout, so a run always matches the checked-out state.

**GitHub**

The [GitHub Action](#github-action) needs three values in the repo that runs it: a variable `MAINT_APP_CLIENT_ID` and the secrets `MAINT_APP_PRIVATE_KEY` and `ANTHROPIC_API_KEY`. The first two come from a GitHub App of your own, the third from Anthropic.

1. **Create the GitHub App.** This link opens GitHub's form with the name, the permissions and the switched-off webhook filled in:

   <https://github.com/settings/apps/new?name=maintenance-agent-CHANGE-ME&url=https%3A%2F%2Fgithub.com%2Fthorsten%2Fmaintenance-agent&public=false&webhook_active=false&contents=write&pull_requests=write&issues=write&workflows=write&actions=read&checks=read&statuses=read>

   For an organisation, replace `github.com/settings/apps/new` with `github.com/organizations/YOUR-ORG/settings/apps/new`. The name has to be unique on all of GitHub, so change it, then press **Create GitHub App**. Without the link: Settings → Developer settings → GitHub Apps → New GitHub App, any homepage URL, webhook **Active** unticked, and under *Repository permissions* Contents, Pull requests, Issues and Workflows on *Read and write*, Actions, Checks and Commit statuses on *Read-only*.
2. **Client ID.** The page you land on shows it under *About*. It starts with `Iv`; it is not the numeric App ID. This is the value of `MAINT_APP_CLIENT_ID`.
3. **Private key.** On the same page, under *Private keys*, press **Generate a private key**. The browser downloads a `.pem` file. Its whole content, including the `BEGIN` and `END` lines, is the value of `MAINT_APP_PRIVATE_KEY`.
4. **Install the app.** In the left menu of the app, **Install App** → **Install** next to your account → choose the repos the agent may work on. The agent only sees PRs in repos the app is installed on.
5. **Anthropic API key.** Create one at <https://console.anthropic.com/settings/keys>. It starts with `sk-ant-`. This is the value of `ANTHROPIC_API_KEY`. For other ways to reach the model, see [GitHub Action](#github-action).
6. **Store the three values** in the repo that will run the agent, under Settings → Secrets and variables → Actions (the client ID on the tab *Variables*, the other two on the tab *Secrets*), or with the [GitHub CLI](https://cli.github.com) from a clone of that repo:

   ```bash
   gh variable set MAINT_APP_CLIENT_ID --body 'Iv23…'
   gh secret set MAINT_APP_PRIVATE_KEY < ~/Downloads/your-app.private-key.pem
   gh secret set ANTHROPIC_API_KEY        # asks for the value
   ```

   Delete the `.pem` file afterwards.
7. **Add the workflow** from [GitHub Action](#github-action) to that repo. Do the first run with `list-only: true`: it creates the app token, lists the PRs that would be processed, starts no agent and costs nothing.

A copy of this repo is only needed to change the prompt or the adapters, or to run Renovate with the rules in `renovate/config.js`; its workflows then use the same variable and secrets.

**GitLab**
- Group access token (role Developer, scopes `api`, `write_repository`) as the masked variable `MAINT_GITLAB_TOKEN`, plus `ANTHROPIC_API_KEY` and optionally `MAINT_GROUP`.
- Two pipeline schedules with `TASK=renovate` and `TASK=agent`.

**Azure DevOps**
- Service account with a PAT (Code: Read & Write, Pull Request Threads: Read & Write, Build: Read) as the secret variable `MAINT_AZURE_PAT`, plus `ANTHROPIC_API_KEY`.
- Create one pipeline each from `azure/renovate.yml` and `azure/agent.yml`.

Everywhere: the account gets no merge permission on protected branches, and branch protection enforces a review.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `PLATFORM` | – | `github`, `gitlab` or `azure` |
| `BRANCH_PREFIX` | `renovate/,dependabot/` | Comma-separated branch prefixes of the PRs the agent touches |
| `MAX_PRS` | `5` | Upper limit per run |
| `MAX_TURNS` | `80` | Upper limit per agent run |
| `CI_LOG_LINES` | `150` | Lines of log per failed CI job that are handed to the agent. `0`: none |
| `NEEDS_HUMAN_LABEL` | `needs-human` | Label for the handover |
| `AGENT_LABEL` | `maintenance-agent` | Label for every PR the agent worked on. Empty: no label |
| `REPORT_LANGUAGE` | `English` | Language of the PR comment |
| `ALLOWED_TOOLS` | `Read,Edit,Write,Glob,Grep,Bash,WebFetch` | The agent's tools |
| `DRY_RUN` | `0` | `1`: do not push, comment or label |
| `LIST_ONLY` | `0` | `1`: only list what would be processed. No clone, no agent run, no cost |
| `ONLY_PR` | – | Process only this PR, given by its id (`owner/repo#123`, GitLab and Azure: `group/project!123`) or its URL |
| `DOCTOR` | `0` | `1`: only check programs, variables and platform access, see [Command line](#command-line) |
| `ENV_FILE` | `.env` next to `bin/` | File with `KEY=VALUE` lines that is loaded at start. Empty: load none |
| `SUMMARY_FILE` | – | File the Markdown summary of the run (PR, outcome, turns, cost) is appended to |
| `AGENT_NAME`, `AGENT_EMAIL` | `maintenance-agent`, `…@noreply.invalid` | Commit identity |
| `AGENT_IMAGE` | – | Docker image the agent runs in, as a container of its own, see [Agent in a container of its own](#agent-in-a-container-of-its-own). Empty: the agent is a process of the orchestrator |
| `AGENT_NETWORK` | – | Docker network of the agent container. Empty: Docker's default network |
| `AGENT_ENV` | `ANTHROPIC_API_KEY,` `ANTHROPIC_AUTH_TOKEN,` `CLAUDE_CODE_OAUTH_TOKEN,` `ANTHROPIC_BASE_URL,` `ANTHROPIC_MODEL` | Comma-separated names of the variables the agent container gets. Nothing else of the environment reaches it, and a platform token cannot be named here |

`MAX_PRS` has to be a number.

**Which repos Renovate visits.** By default Renovate opens PRs in every repo its token can see, except archived ones. To narrow that down, set `RENOVATE_AUTODISCOVER_FILTER` to a comma-separated list of patterns matched against the full repo name, e.g. `my-org/app-*,my-org/site`: as a repository variable on GitHub, a CI/CD variable on GitLab, a non-secret pipeline variable on Azure DevOps. Unset means no filter. The variable only limits Renovate: PRs that are already open stay open, and the agent still picks them up. The pattern syntax is Renovate's, see [`autodiscoverFilter`](https://docs.renovatebot.com/self-hosted-configuration/#autodiscoverfilter).

**CI output.** The agent has no access to the platform, so the orchestrator fetches what the failed CI jobs printed and adds it to the task: at most three failed jobs per PR, `CI_LOG_LINES` lines each, ending at the last error line. This needs read access to the logs: `Actions: Read` for the GitHub App, `Build: Read` for the Azure PAT; on GitLab the `api` scope covers it. Without it the agent gets the names of the failed checks at most and has to find the failure by running the checks itself.

Model access: `ANTHROPIC_API_KEY`, or pass the usual Claude Code variables for Bedrock, Vertex or Foundry through to the container. Platform-specific variables are listed at the top of the respective adapter file.

Repo specifics belong in a `CLAUDE.md` in the respective repo. The agent reads it but does not need it.

## GitHub Action

On GitHub the agent runs from any repo with one workflow, without a copy of this repo:

```yaml
name: Maintenance agent

on:
  schedule:
    # A few hours after Renovate or Dependabot, so the CI of the update PRs has finished.
    - cron: '17 4 * * *'
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: maintenance-agent
  cancel-in-progress: false

jobs:
  agent:
    runs-on: ubuntu-latest
    # The app token is valid for one hour; the run has to finish before that.
    timeout-minutes: 55
    steps:
      - uses: thorsten/maintenance-agent@v0.6.1
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

The action creates the token of the GitHub App, pulls the Docker image published for its own version and runs the agent in it. Use a release tag, or a commit SHA that Renovate or Dependabot raises for you. With `@main` the action code of `main` runs in the image of the last release.

| Input | Default | Meaning |
|---|---|---|
| `app-client-id` | required | Client ID of the GitHub App |
| `app-private-key` | required | Private key of the GitHub App |
| `anthropic-api-key` | – | Anthropic API key. Empty: the model access comes from the environment, see below |
| `owner` | owner of the calling repo | User or organisation whose repos are searched. The app token is created for this owner, so the app has to be installed there |
| `max-prs` | `5` | `MAX_PRS` |
| `dry-run` | `false` | `true`: `DRY_RUN=1` |
| `list-only` | `false` | `true`: `LIST_ONLY=1` |
| `only-pr` | – | `ONLY_PR` |
| `isolated` | `false` | `true`: the agent runs in a [container of its own](#agent-in-a-container-of-its-own) |
| `image` | the published image of this version | Another image, e.g. one of your own with another PHP version |
| `pass-env` | – | Names of further variables for the run, separated by commas or line breaks |

`dry-run`, `list-only` and `isolated` take `true` or `false`; an empty value counts as `false`, anything else stops the step. What has an input is set with the input: if `DRY_RUN`, `LIST_ONLY`, `ONLY_PR`, `MAX_PRS` or `GITHUB_OWNER` is set in the environment of the step, the step stops instead of ignoring it.

**Further settings.** Every other [setting](#configuration) is an environment variable on the step:

```yaml
      - uses: thorsten/maintenance-agent@v0.6.1
        env:
          REPORT_LANGUAGE: German
          MAX_TURNS: '60'
        with:
          app-client-id: ${{ vars.MAINT_APP_CLIENT_ID }}
          app-private-key: ${{ secrets.MAINT_APP_PRIVATE_KEY }}
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

The container does not get the environment of the job. It gets these variables, each only if it is set: `BRANCH_PREFIX`, `MAX_TURNS`, `CI_LOG_LINES`, `NEEDS_HUMAN_LABEL`, `AGENT_LABEL`, `REPORT_LANGUAGE`, `ALLOWED_TOOLS`, `AGENT_NAME`, `AGENT_EMAIL`, `GITHUB_SEARCH_SCOPE`, `GITHUB_API`, `GITHUB_GRAPHQL_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_BASE_URL` and `ANTHROPIC_MODEL`, plus what the inputs set. A variable that is set to nothing is passed as empty, which for `AGENT_LABEL` means "no label". For anything else, such as the variables Claude Code needs for Bedrock, Vertex or Foundry, name the variables in `pass-env`.

On GitHub Enterprise Server the runner sets `GITHUB_GRAPHQL_URL` to the server's API, and the action sets `GITHUB_API` to match unless you set it yourself. That path has not run against an Enterprise Server.

**Isolated.** With `isolated: true` the orchestrator runs on the runner and starts the agent in a container of its own, which gets the model access and no platform token. `AGENT_ENV` and `AGENT_NETWORK` apply as described in the next section; `pass-env` plays no part there.

**Run summary.** The table of the run (PR, outcome, turns, cost) appears as the job summary.

## Agent in a container of its own

By default the orchestrator starts Claude Code as a process next to itself. The platform token is removed from that process's environment, but both run as the same user on the same file system: an agent that is talked into it by a malicious package could still look for the token.

With `AGENT_IMAGE` the orchestrator starts the agent with `docker run` instead, in a container that gets

- the working copy of the one PR, mounted at `/workspace`,
- the variables named in `AGENT_ENV`, by default the model access only,
- and nothing else: no platform token, no other variable, no file and no process of the orchestrator.

The container runs as the user of the orchestrator (so both can work on the files), without Linux capabilities and with `no-new-privileges`. The image needs the Claude Code CLI on its `PATH`; the image built from this repo's `Dockerfile` has it.

```bash
docker build -t maintenance-agent .
AGENT_IMAGE=maintenance-agent bin/run.sh --dry-run --pr 'owner/repo#123'
```

The published image works as well: `AGENT_IMAGE=ghcr.io/thorsten/maintenance-agent:0.4.0`. Name a version there, so the agent's tools only change when you raise it.

An image that is not present locally is pulled once before the first PR; if that fails, the run stops with an error. If Docker cannot start the container for a PR (exit codes 125 to 127), that PR counts as an error of the run: it gets no comment and no label and is tried again next time.

For this the orchestrator itself must run where it can call `docker`: on the pipeline's machine, not inside the image. It then needs `git`, `curl`, `jq` and `docker` there, but no Claude Code CLI.

- **GitHub:** set the repository variable `MAINT_AGENT_ISOLATED` to `1`. The workflow then runs `bin/run.sh` on the runner with `AGENT_IMAGE` set.
- **Azure DevOps:** replace the `docker run … maintenance-agent` step in `azure/agent.yml` with `AGENT_IMAGE=maintenance-agent bin/run.sh`.
- **GitLab:** the job runs inside the image and has no Docker of its own. It needs a runner with Docker access (Docker-in-Docker or a shell runner) before `AGENT_IMAGE` can be used.

**Network.** The agent needs the model API and the package registries, and it reads changelogs with `WebFetch`, so the container has network access. To limit where it can connect to, create a Docker network that only reaches a filtering proxy and name it in `AGENT_NETWORK`. The proxy and its allowlist are yours to set up; this repo does not ship one.

Model access through Bedrock, Vertex or Foundry: add the variables Claude Code needs for it to `AGENT_ENV`.

## Command line

The most common settings are also available as options of `bin/run.sh`, and of the image, whose entrypoint it is:

| Option | Same as |
|---|---|
| `--platform NAME` | `PLATFORM` |
| `--list` | `LIST_ONLY=1` |
| `--dry-run` | `DRY_RUN=1` |
| `--pr ID\|URL` | `ONLY_PR` |
| `--max-prs N` | `MAX_PRS` |
| `--env-file FILE` | `ENV_FILE` |
| `--doctor` | `DOCTOR=1` |
| `--version` | – |
| `-h`, `--help` | – |

**Env file.** Copy `.env.example` to `.env` and fill in the tokens; `bin/run.sh` loads the file at start. Precedence: option, then environment, then env file, then default. The file is parsed, not executed: `KEY=VALUE` per line, optional `export`, optional quotes around the value, no variable expansion, no inline comments. `.env` is excluded from git and from the Docker build context. Platform tokens from the file are hidden from the agent process like those from the environment.

**Doctor.** `bin/run.sh --doctor` checks the setup and reports every problem instead of stopping at the first: required programs, the prompt file, the platform variables, a read call to the platform API and a `git ls-remote` on the first update PR. It starts no agent, costs nothing and writes nothing. Not covered: model access and write permissions (push, comment, label).

## Maintenance Watcher

[Maintenance Watcher](https://thorsten.github.io/maintenance-watcher/) is a macOS menu bar app that lists the open update PRs. The agent follows its [agent convention](https://github.com/thorsten/maintenance-watcher/blob/main/docs/AGENT-CONVENTION.md), version 1, so the app can show what the agent did:

- **Label.** Every PR the agent worked on carries `AGENT_LABEL` (`maintenance-agent`).
- **Status comment.** Every comment of the agent starts with the marker `<!-- maintenance-agent:status v1 -->` and a JSON block with `schema`, `run_id`, `result`, `started_at`, `finished_at`, `cost_usd` and `summary`. The report for humans follows below it.

| Outcome of the run | `result` |
|---|---|
| Changes pushed | `ready` |
| `needs-human`, including "no second attempt" | `needs-attention` |
| The agent run aborted (turn limit, API error) | `failed` |

The agent posts a new comment per run instead of updating one; the convention then reads the newest. `supersedes` is not written, because the agent repairs existing PRs and replaces none.

Maintenance Watcher reads a status comment only if its author also opened the PR. That holds for Renovate PRs when Renovate and the agent use the same token, as in the pipelines of this repo. It does not hold for Dependabot PRs: there the app sees the label, but not the status.

## Dependabot

The agent handles Dependabot PRs the same way as Renovate PRs: it picks up every open PR whose branch starts with `dependabot/`. Only the creation of the PRs differs.

- Dependabot is GitHub's own service and is switched on per repo with a `.github/dependabot.yml`. There is no central configuration, so `renovate/config.js` and the Renovate pipelines play no part. If you only use Dependabot, leave the Renovate schedule disabled.
- Do not let both tools update the same ecosystem in the same repo, or you get two PRs per update.
- To restrict the agent to one tool, set `BRANCH_PREFIX=dependabot/` or `BRANCH_PREFIX=renovate/`.
- Once the agent has pushed to a Dependabot branch, Dependabot stops rebasing and updating that PR. This is intended, as with Renovate. To get a fresh PR, comment `@dependabot recreate`; that discards the agent's commits.
- Workflows triggered by Dependabot itself run with a read-only `GITHUB_TOKEN` and only see Dependabot secrets. A CI that is red only for that reason cannot be fixed in the code: the agent finds nothing to change and the PR ends up as `needs-human`.

## Security

- The agent never merges and does not push itself. The orchestrator does the pushing, with `--force-with-lease` against exactly the state that was cloned.
- The push does not start from the working copy the agent wrote to. The orchestrator fetches the agent's commits into a repository of its own and pushes from there, so hooks and settings the agent left in `.git` play no part while the token is in use.
- The platform token is neither in the remote URL nor in `.git/config` and is removed from the environment of the agent process. Without `AGENT_IMAGE` this is hygiene, not a sandbox: agent and orchestrator run as the same user on the same file system. With `AGENT_IMAGE` the agent runs in a [container of its own](#agent-in-a-container-of-its-own) that gets neither the token nor anything else of the orchestrator.
- The agent installs packages and runs their scripts. The job must therefore not see any deploy or production secrets.
- Changelogs and package contents are foreign text. The prompt treats them as data; the review remains mandatory nonetheless. Pay particular attention there to changes to tests and CI files.

## Known limitations

- **The container mode (`AGENT_IMAGE`) has run three times for real:** a dry run on one PR with Docker Desktop on macOS, and twice on a Linux runner of GitHub Actions through the action with `isolated: true`, once as a dry run on one PR and once without `dry-run`. That last run commented and set `needs-human`; it has not pushed a result yet; the tests replace `docker` with a stub. Try it with `--dry-run` on one PR first. Tools in the container that look up the current user by name (the user id of the orchestrator has no entry in the image) may complain.
- **Only GitHub has run for real.** The GitLab and Azure DevOps adapters have been checked against sample API responses, not against the platforms themselves. Please do the first run there with `DRY_RUN=1`.
- Renovate no longer updates a branch automatically once a foreign commit sits on it. This is intended here, so that the agent's work is preserved. If a newer version arrives later, have Renovate recreate the PR via its rebase checkbox.
- GitHub computes `mergeable` with a delay. A fresh conflict is sometimes only detected in the next run.
- The open PRs are read page by page. GitHub's search ends after 1000 open PRs in the searched scope; on GitLab and Azure DevOps the listing stops after 50 pages (5000 and 10000 PRs) with a warning in the log.
- The agent's environment has no GPU. End-to-end tests that need WebGL can fail there although nothing is wrong with the update; such a PR ends as `needs-human`. Seen in one run with `AGENT_IMAGE`, not investigated further.
- The image ships Node, PHP 8.5 (build argument `PHP_VERSION`) and the system libraries for headless Chromium, so that end-to-end tests can run (build argument `PLAYWRIGHT_BROWSERS`, e.g. `chromium firefox webkit`). Add other runtimes in the `Dockerfile`.
- The Renovate image is pinned to a version and digest, the GitHub actions to commit SHAs. Renovate raises the action SHAs and the image in `.gitlab-ci.yml` when it covers this repo. No manager of Renovate reads the image inside the `docker run` lines of `.github/workflows/renovate.yml` and `azure/renovate.yml`; a custom manager in `renovate.json` finds it there, and a group puts all three into one PR. If you change those lines, keep the form `image:version@sha256:digest`, or the custom manager no longer matches. The `Dockerfile` pins the base image and Composer to a version and digest and the npm packages (Claude Code, Corepack, Playwright) to a version; `renovate.json` lets Renovate raise those too. Not pinned are the Debian and PHP packages installed with `apt-get` and the runner images of the pipelines.
- **The workflow that publishes the image has run twice:** once started by hand for 0.4.0, once by the pushed tag of 0.5.0. In the first run the registry refused the push of one architecture with `denied`, apparently because both architectures pushed while the package was still being created. Expect the same on the first publish from a fork and run the failed job again. The image is built once per release with the defaults of the `Dockerfile` (PHP 8.5, Chromium libraries). Another PHP version, other browsers or further runtimes still need an image of your own, built from the `Dockerfile` or on top of the published one. The Debian and PHP packages in it are the ones the package servers offered on the day of the release.
- **The GitHub Action has run four times on a runner:** version 0.6.1 from another repo on `ubuntu-latest`, with the published image. One run with `list-only: true`, one dry run on one PR, one dry run on one PR with `isolated: true`, and one run without `dry-run` with `isolated: true`. All four finished green. The run without `dry-run` commented and set the label `needs-human`; with the published image no run has pushed a fix yet. This repo's nightly workflow uses the action with an image built from the checkout. Do the first run with `dry-run: true`.

## Testing locally

```bash
bash tests/smoke.sh

# Once: put PLATFORM, the platform token and ANTHROPIC_API_KEY into .env
cp .env.example .env

# Is everything in place? Free, writes nothing.
bin/run.sh --doctor

# Free preview: which PRs would be processed?
bin/run.sh --list

# Real dry run (starts the agent and costs money, but writes nothing)
bin/run.sh --dry-run --max-prs 1

# The same without an env file
PLATFORM=github GITHUB_TOKEN=… GITHUB_OWNER=… LIST_ONLY=1 bin/run.sh

# The same with the published image instead of a clone
docker run --rm --env-file .env ghcr.io/thorsten/maintenance-agent --list
```

`docker run --env-file` reads the file itself and is stricter than `bin/run.sh`: it takes everything after the `=` literally, so write the values without quotes and without `export`.

## Releases

Versions follow [Semantic Versioning](https://semver.org) and are git tags of the form `v1.2.3`. `bin/run.sh --version` shows the version; every run logs it. The changes per release are in the [changelog](CHANGELOG.md). To stay on a known state, let your pipeline check out a tag instead of `main`.

Pushing a release tag also publishes the Docker image `ghcr.io/thorsten/maintenance-agent` for amd64 and arm64 (`.github/workflows/publish.yml`):

| Image tag | Points to |
|---|---|
| `1.2.3` | Exactly that release, never moved |
| `1.2` | The newest patch release of that minor version |
| `latest` | The newest release |

There is no tag for the major version alone while the version is below 1.0.0. A release from before this workflow, or one whose publishing failed, is published by starting the workflow by hand with its tag.

A breaking change is one that requires action from someone who runs the agent or reads its output: a renamed or removed environment variable or option, a renamed or removed input of the GitHub Action or a variable it no longer passes on, a changed default, a change to the adapter contract, to the label `needs-human` or to the format of the PR comment and its `STATUS:` line. While the version is below 1.0.0, a breaking change raises the minor version.

```bash
scripts/release.sh --dry-run 0.2.0   # show the changelog section, change nothing
scripts/release.sh 0.2.0             # checks, VERSION, CHANGELOG.md, website, commit, tag
git push origin main v0.2.0          # a manual step; the pushed tag publishes the image
```

The changelog section is built from the commit messages since the last tag: `feat` becomes a feature, `fix`, `perf` and `revert` a fix, and a `!` after the type or a `BREAKING CHANGE:` footer a breaking change. Other types are left out.

## License

[MIT](LICENSE)
