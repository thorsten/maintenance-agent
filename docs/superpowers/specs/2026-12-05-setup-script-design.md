# A setup script that creates the GitHub App

Date: 2026-12-05
Status: design approved in conversation, awaiting review of this spec

## Goal

Setting up the GitHub Action today takes six manual steps on three pages: create a GitHub App,
copy its client ID, generate and download a private key, install the app, create an Anthropic key,
store three values, then write the workflow file. One command should do everything that does not
need a human decision:

```bash
gh api -H 'Accept: application/vnd.github.raw' \
  'repos/thorsten/maintenance-agent/contents/scripts/setup-github.sh?ref=v0.8.0' > setup-github.sh
bash setup-github.sh [--org NAME] [--name APP-NAME] [--yes]
```

It runs in a clone of the repo that will run the agent. What is left for the human: confirm the
app on GitHub, enter the model access, choose the repos when installing the app, commit the
workflow file.

Success means: after the script and a commit of the workflow file, a run with `list-only: true`
lists the update PRs of the repos the app was installed on, without any value copied by hand.

## Decisions taken with the maintainer

- The script lives in this repo (`scripts/setup-github.sh`) and is fetched with `gh` from a release
  tag, not piped from `curl` into `bash`. The reader can look at it before running it.
- The one-time code from GitHub comes back through a local listener on `127.0.0.1` (`nc`). If `nc`
  is missing or fails, the script asks for the address shown in the browser and takes the code from
  it.
- In scope: creating the app (personal account or `--org`), storing client ID and private key,
  asking for the model access (API key or subscription token), writing the workflow file, opening
  the installation page.

## Out of scope

- Checking that the app was installed. That needs a JWT signed with the private key, so `openssl`
  as a new dependency. The script points to the installation page and says what to check.
- Committing or pushing the workflow file.
- Renovate or Dependabot setup.
- A non-interactive mode. The browser step needs a human anyway.

## Facts from GitHub's documentation

- The manifest is sent with **POST**, as a JSON string in the form field `manifest`, to
  `https://github.com/settings/apps/new` or
  `https://github.com/organizations/ORG/settings/apps/new`, with `?state=…` in the action URL.
- After **Create GitHub App** GitHub redirects to `redirect_url` with `?code=…&state=…`.
- `POST /app-manifests/{code}/conversions` exchanges the code within one hour. The documented
  example sends no token. The response holds `id`, `slug`, `client_id`, `client_secret`, `pem`,
  `webhook_secret`, `html_url`, `owner`.
- Not documented: whether `redirect_url` may point to `127.0.0.1`. Probot does the same with
  `localhost`; the first real run has to confirm it.

## Flow

1. **Checks.** `gh auth status`; `gh repo view --json nameWithOwner` names the target repo; `jq` and
   `curl` are present. `--name` and `--org` match `^[A-Za-z0-9-]+$`. Anything missing: stop
   before anything is created.
2. **Model access.** A choice between an Anthropic API key and a subscription token from
   `claude setup-token`, the value read with `read -s` and kept in a shell variable until step 8.
   Asked first, so that every question comes before anything is created.
3. **Existing values.** `gh variable list` and `gh secret list` of the target repo. If
   `MAINT_APP_CLIENT_ID`, `MAINT_APP_PRIVATE_KEY` or the chosen model secret exists, ask before
   overwriting; with `--yes` overwrite without asking. A "no" stops the script with nothing
   created.
4. **Manifest**, built with `jq`:
   - `name`: `--name`, default `maintenance-agent-<owner>` (owner of the app: `--org` or the `gh`
     user)
   - `url`: `https://thorsten.github.io/maintenance-agent/`
   - `public: false`, `hook_attributes: {url: <url>, active: false}`
   - `redirect_url: http://127.0.0.1:<port>/callback`, port chosen at random between 49152 and
     65535
   - `default_permissions`: `contents`, `pull_requests`, `issues`, `workflows` on `write`;
     `actions`, `checks`, `statuses` on `read` (the same as the form link in the README)
5. **Browser.** A file `form.html` in a directory from `mktemp -d` (mode 700) holds a form that
   posts the manifest to GitHub, with the manifest HTML-escaped in a hidden `<input>` and a submit
   button, plus a one-line script that submits it on load. The script opens it with `open` (macOS)
   or `xdg-open`; without either it prints the path.
6. **Code.** `nc` listens on `127.0.0.1:<port>` for one request, answers with a short HTML page
   ("Done. Go back to the terminal.") and hands the request line to the script. The script takes
   `code` and `state` from it; a `state` that differs stops the script. After 10 minutes without a
   request it stops. Fallback, when `nc` is missing or exits with an error: the script asks for the
   address in the browser's address bar and takes `code` and `state` from that.
7. **Exchange.** `curl -fsS -X POST https://api.github.com/app-manifests/$code/conversions`.
   `client_id`, `slug`, `pem` and `html_url` are read with `jq`.
8. **Store.** `gh variable set MAINT_APP_CLIENT_ID --body "$client_id"`;
   `gh secret set MAINT_APP_PRIVATE_KEY` with the key on stdin; the model access from step 2 with
   `gh secret set` on stdin as `ANTHROPIC_API_KEY` or `CLAUDE_CODE_OAUTH_TOKEN`.
9. **Workflow file.** `.github/workflows/maintenance-agent.yml` in the working tree: the workflow
   from the README section "GitHub Action", pinned to the release the script was fetched from (a
   constant in the script that `scripts/release.sh` raises), with `anthropic-api-key` or
   `claude-code-oauth-token` as chosen. An existing file is left as it is and the script says so.
10. **Install.** Open `https://github.com/apps/<slug>/installations/new` (for `--org` the same page
    offers the organisation). Print the next steps: choose the repos, commit and push the workflow
    file, start it once with `list-only: true`.

## Security

- The code unlocks the private key for an hour. It stays on the machine: the listener binds to
  `127.0.0.1` only, `state` is an unguessable random value (`/dev/urandom`) and is checked.
- The private key and the model token live in shell variables only and reach `gh secret set` on
  stdin. Never in a file, on a command line (visible in `ps`) or in the output.
- The temporary directory holds only the manifest and `state`; a `trap` removes it on every exit.
- `--name` and `--org` are checked against a pattern before use and reach the manifest through
  `jq --arg`, the HTML form through an escaping function.
- The script never commits, pushes or changes anything on GitHub besides creating the app and
  setting the variable and the two secrets of the target repo.

## Errors

| Situation | Behaviour |
|---|---|
| `gh` missing or not logged in, no GitHub repo, `jq`/`curl` missing, bad `--name`/`--org` | Stop before anything is created |
| Existing values and the answer "no" | Stop before the app is created |
| No request on the listener within 10 minutes | Stop; nothing was created on GitHub unless the user pressed "Create" after that |
| `state` differs | Stop, the code is not used |
| Exchange fails (404, 422, code expired) | The app may exist already: name the app settings page (`https://github.com/settings/apps`, or the organisation's) and how to delete the app or continue by hand |
| `gh secret set` or `gh variable set` fails after the exchange | Say which values are stored; do not print the key, advise generating a new key on the app page |

## Testing: `tests/setup.sh`

Bash only, like `tests/action.sh`, with stubs on `PATH`:

- `gh`: answers `auth status`, `repo view`, `variable list`, `secret list`; records `variable set`
  and `secret set` with their stdin; `api` is not called.
- `curl`: answers the conversion with `tests/fixtures/setup/conversion.json` (written after the
  documentation, not recorded) or with HTTP 422.
- `nc`: prints a request line `GET /callback?code=…&state=…`, taking `state` from the form file
  the `open` stub saved; variants with a wrong `state` and with a failing `nc` (paste path).
- `open`/`xdg-open`: save the form file for the test.

Cases:

- Normal run with an API key and with a subscription token: variable and secrets set with the
  right values, workflow file written, pinned to the release, with the matching input.
- Manifest: permissions, `public: false`, webhook off, `redirect_url` on `127.0.0.1`, `--org`
  posts to the organisation URL, `--name` reaches the manifest.
- Wrong `state`, expired code: stop, nothing stored, the app settings page named in the second case.
- Bad `--name`/`--org`: stop before anything else.
- Existing secrets without `--yes`: nothing overwritten. Existing workflow file: left as it is.
- No secret in the arguments of any stub, in the output or in leftover files; the temporary
  directory is gone afterwards.

Not covered by the test: a real `nc` against a real browser and GitHub's redirect to
`127.0.0.1`. That needs a real run, and `docs/known-limitations.md` says so until then.

## Integration

- CI: a step "Setup test" in `.github/workflows/ci.yml`. ShellCheck covers `scripts/*.sh` already.
- AGENTS.md: the check in the list, and "Every behaviour change in `scripts/setup-github.sh` gets a
  case in `tests/setup.sh`".
- `scripts/release.sh` raises the release in the download command (`?ref=vX.Y.Z`) in README and
  website and the release constant in the script, with a case in `tests/release.sh`.
  `tests/site.sh` checks the version of the command on the website.

## Documentation

- README, section "Setup": the script as the first way for the GitHub Action, the manual steps
  stay as the alternative.
- Website, section "Set it up on GitHub": starts with the command; the manual steps move into a
  `<details>` element.
- `docs/known-limitations.md`: the script has not run against GitHub yet.

## Commits

1. `feat(setup): add a script that creates the GitHub App and stores its values` (script, test,
   fixture, CI, AGENTS.md)
2. `fix(release): raise the release in the setup command` or folded into 1 if small
3. `docs: lead the GitHub setup with the setup script` (README, website, known limitations)

## Risks

- GitHub may refuse `127.0.0.1` as `redirect_url`. Then the fallback (paste the address) does not
  help either, as there is no redirect. Way out: a page on the project website that shows the code,
  which the maintainer did not choose because the code would leave the machine.
- `nc` flavours differ (BSD on macOS, OpenBSD and traditional on Linux). The script uses only
  `nc -l <port>` with `127.0.0.1` where the flavour allows it, and falls back to pasting otherwise.
- The conversion endpoint is rate limited; a second attempt within a short time may get 422.
