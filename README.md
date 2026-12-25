# Kapi Action

A GitHub Action that runs [kapi](https://github.com/neokapi/neokapi) commands that bring a project's content and its translations up to date, gate content quality and plan the cost of a change. It reports what changed to a delivery step you own (a commit or a pull request), and can post a report on the pull request that caused the work.

## Prerequisites

This action requires the `kapi` CLI to be installed. Use [`neokapi/setup-kapi@v1`](https://github.com/neokapi/setup-kapi) to install it (the bowrain plugin is included by default), or add it to `PATH` yourself.

## Usage

### Bring translations up to date

`kapi up` runs the kapi loop, and is the Action's default. It needs kapi 1.2.0 or later, which `neokapi/setup-kapi@v1` installs by default. In a server-connected project, one whose `kapi.yaml` has a `server:` block, it pushes, catches up on the Bowrain server, and pulls the produced targets back; give setup-kapi the server token. With no server it runs the same loop locally and needs an AI provider key, such as `ANTHROPIC_API_KEY`.

```yaml
name: Translations
on:
  schedule:
    - cron: "0 6 * * 1-5" # weekdays at 06:00 UTC
  workflow_dispatch:

permissions:
  contents: write

jobs:
  up:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6

      - uses: neokapi/setup-kapi@v1
        with:
          # A project whose kapi.yaml has a server: block runs the loop on the server.
          auth-token: ${{ secrets.KAPI_SERVER_TOKEN }}

      - uses: neokapi/kapi-action@v1
        env:
          # A project with no server translates locally with your provider key.
          ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}

      # The action reports; delivery is your step. Any commit action works,
      # or plain git. See "Delivering the changes" for the PR-based recipe.
      - uses: stefanzweifel/git-auto-commit-action@v5
        with:
          commit_message: "chore: update translations via kapi"
```

### Outcomes

A `kapi up` run ends in one of these states, and the Action treats them differently:

| Run state | What it means | What the Action does |
|---|---|---|
| **converged** | Every gated scope cleared its ship gate — the project is up to date | Reports the produced translations (`has-changes`, `changed-files`) for your delivery step |
| **parked** | Work remains that the loop could not carry to the gate (a failing check, an unreachable gate) | Reports what it *did* catch up, and annotates the run with the parked locales. This is normal pending work, not a failure |
| **still running** | On a server-connected project, kapi stopped watching the server run before it ended: at its `--timeout` (15 minutes by default), or when the event stream was lost. The run goes on at the server | Reports what had landed by the pull, as `outcome: still_running`, and annotates the run with the stage it was in. The run did not park, so `fail-on-parked` does not fail it |
| **failed / canceled** | The run broke (a provider outage, a server error, a cancel) | `kapi up` exits non-zero, the step fails, **`has-changes` never reports** — a broken run must not hand your delivery step partial work |

Parked is the interesting one: partial progress is real progress, so the default is to report it and warn rather than throw it away. To block instead:

```yaml
- uses: neokapi/kapi-action@v1
  with:
    fail-on-parked: "true"
```

A run that is still going is a third case. The next scheduled run picks up what it writes. To fail the step instead, so that a delivery never holds part of a run:

```yaml
- uses: neokapi/kapi-action@v1
  with:
    fail-on-still-running: "true"
```

On a server-connected project, kapi also lists the translations the pull could not write into their files. Every other translation was written. The job summary shows how many there were and the first 50, and the `unwritten-count` output holds the count.

The run id, stage, file names, block names and reasons in these reports come from the server. The Action replaces each control character and backtick in them with a space and keeps the first 200 characters, so a value cannot add a line to an output or the log, or start a workflow command.

### How the loop works

`kapi up` treats `kapi.yaml` as the desired state — the languages the project targets, and the ship gates that define *shippable* — and reconciles the content toward it. Each pass, for every language behind its gate:

1. **Reuse**: exact content-memory matches fill first, for free.
2. **Translate**: the configured AI provider fills what remains, with the project's terminology and voice context.
3. **Check**: deterministic checks run over what was produced (placeholder integrity, inline tags, do-not-translate terms, untranslated text). A unit with a failing finding still counts as *translated*, and the finding holds its locale out of shipping until it is fixed.

Passes repeat until every language clears its gate, a pass makes no progress, or the pass cap is reached.

```mermaid
flowchart LR
    S[source changes] --> U[kapi up]
    subgraph PASS ["each pass, per language behind its gate"]
        MEM["1 · reuse<br/>content memory exact matches"] --> AI["2 · translate<br/>AI + terminology"] --> CK["3 · check<br/>placeholders · terms · tags"]
    end
    U --> PASS
    CK -->|every gate met| CV["up to date<br/>changes ready to deliver"]
    CK -->|needs a person| PK["parked<br/>the review queue"]
    PK --> RV["review & approve<br/>recorded in the project's context"]
    RV -.->|next run sees it| U
```

**Parked work is the review queue, not an error.** What the machine couldn't decide waits for a person: review the wording, approve or fix it, and the approval is recorded in the project's context (with `kapi apply` or the Review page of Kapi Desktop), or the connected server records it. Share it with `kapi context sync`, and a run with `context-sync` takes it in. Approvals raise the `established` coverage the ship gate measures, so the next run and the next gate see them. `kapi check --ship` (see [Gate pull requests](#gate-pull-requests-on-content-quality)) is what enforces the bar at release time.

The kapi up report (outcome, passes, parked locales, unwritten translations, and the stage of a run that is still going) is always written to the job summary. Under the hood the Action runs `kapi up --json`, an NDJSON stream: one convergence event per line, closed by a single `{"type":"result", ...}` record. That record is the contract; the events are the log. It becomes the `outcome`, `passes`, `parked-locales`, `stage` and `unwritten-count` outputs.

### Delivering the changes

The action never commits, pushes, or opens PRs. It leaves the produced
translations in the working tree and reports them (`has-changes`,
`changed-files`), so delivery is a step you own — which also means the token,
the authorship, and the review policy are yours, stated in your workflow
instead of hidden in ours.

Straight commit to the current branch:

```yaml
- uses: neokapi/kapi-action@v1
  id: kapi

- uses: stefanzweifel/git-auto-commit-action@v5
  if: steps.kapi.outputs.has-changes == 'true'
  with:
    commit_message: "chore: update translations via kapi"
```

As a pull request — the reviewable unit, and the shape that respects the
"machine proposes, a person decides" model:

```yaml
- uses: neokapi/kapi-action@v1
  id: kapi

- uses: peter-evans/create-pull-request@v7
  if: steps.kapi.outputs.has-changes == 'true'
  with:
    commit-message: "chore: update translations via kapi"
    title: "Translations: kapi up"
    branch: kapi/up
```

**One GitHub behavior to know:** anything pushed with the workflow-provided
`GITHUB_TOKEN` triggers **no workflows** — no CI on the commit, no checks on
the created PR, no deploy when it lands on main. That is GitHub loop
prevention, not a kapi limitation. If CI or deploys should react to the
delivered translations, give the delivery step a fine-grained PAT or a GitHub
App token instead (both delivery actions above accept a `token:` input).

### Plan mode: the cost of a change, on its PR

`plan: "true"` dry-runs the kapi loop and reports pending work, content-memory leverage and a token estimate, with no writes and no provider calls (so it needs no API keys). With `pr-comment: "true"` on a pull-request event, the plan lands as one sticky comment that re-runs update in place:

```yaml
name: Translation plan
on:
  pull_request:
    paths: ["src/locales/en/**", "content/**"]

permissions:
  pull-requests: write

jobs:
  plan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6
      - uses: neokapi/setup-kapi@v1
      - uses: neokapi/kapi-action@v1
        with:
          plan: "true"
          pr-comment: "true"
```

> "This change leaves **42 unit(s)** of pending translation work: 30 recoverable from content memory, 12 for AI (~450 tokens estimated)."

The Action reads the plan kapi 1.2, 1.3 and 1.4 print. When kapi's plan does not report a count under any name the Action knows, the report says "not reported" in its place, the Action prints a warning, and the count's output is empty rather than 0.

### Gate pull requests on content quality

`command: check` with `--ship` is the release bar: the project's bound gates (voice, terminology, rule-based checks) plus its ship and source coverage gates. An unmet gate exits `3`, which the Action surfaces as a distinct **"gate unmet"** annotation (not a generic failure), as `gate: fail` and as `result: failed`:

```yaml
name: Ship gate
on:
  pull_request:
    paths: ["content/**", "src/locales/**"]

permissions:
  pull-requests: write

jobs:
  ship-gate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6
      - uses: neokapi/setup-kapi@v1
      - uses: neokapi/kapi-action@v1
        with:
          command: check
          args: "--ship"
          pr-comment: "true"
```

Ordinary builds never fail on target-language drift — a locale that is behind is pending work, not an error. `check --ship` is the explicit, opt-in enforcement point.

A failing gate still reports: `status` is `failed`, `has-changes` is set, and with `pr-comment` the sticky comment shows the result. The step keeps the gate's exit code, so the job fails.

#### When a check does not run

A check can also end without a verdict. kapi exits `4` when the check did not run: it checked no content, or it could not show that its checkers are able to fail. The Action fails the step and reports this as its own result: `result` is `did_not_run`, `gate` stays empty, `status` is `failed`, and `did-not-run-cause` carries the cause kapi named. The step's error annotation, the job summary and, with `pr-comment`, the sticky PR comment state the cause in words.

| `did-not-run-cause` | What it means |
|---|---|
| `checker_invalid` | A checker failed its canary, so the run's result cannot be trusted. Read it as neither a pass nor a gate failure, and fix or report the checker. |
| `nothing_to_check` | There was nothing in scope to check. |
| `content_not_checked` | Content in scope was not checked, for example a gate named with `--gate` that has nothing bound in `kapi.yaml`, or a changed file whose blocks could not be located. |
| `unknown` | kapi's output named no cause. |

| `rules_not_read` | `require-rules` is set, and the project's rules were not read from Bowrain. |

The Action reads the cause from the report kapi printed, in whichever format `args` asks for (text, `--json`, or `--output-format yaml`), and passes your command line through unchanged. kapi releases that predate the did-not-run verdict never exit `4`; with them the step behaves as before, and `result` is `passed`, `failed`, or `error`.

#### The rules your team keeps in Bowrain

A project connected to Bowrain keeps its terms, voice and decisions on the server. A runner starts without them, so text that breaks one of them would pass. Give setup-kapi the server token, and the Action reads them before the check:

```yaml
      - uses: neokapi/setup-kapi@v1
        with:
          auth-token: ${{ secrets.KAPI_SERVER_TOKEN }}
      - uses: neokapi/kapi-action@v1
        with:
          command: check
          args: "--ship"
          require-rules: "true"
```

The Action shares nothing back, and it needs kapi 1.5.0 or later. Earlier releases could send the token to any server that `kapi.yaml` names, and in a pull request anyone can write that file.

When the rules could not be read, for example in a pull request from a fork, the check still runs. The report then says "pass, without the rules your team keeps in Bowrain", and the `rules-read` output is `false`. Set `require-rules: "true"` to fail instead. When the server can't be reached, nothing is checked and the step fails.

### Run any other kapi command

`command` takes any kapi subcommand, so the Action stays a general runner. The loop outputs (`outcome`, `passes`, `parked-locales`, `stage`, `unwritten-count`) are only populated for `up`.

```yaml
- uses: neokapi/kapi-action@v1
  with:
    command: run
    args: "translate"
    project: "kapi.yaml"
    paths: "src/locales/"
```

This runs `kapi run -p kapi.yaml translate`.

### Share the project's context

A project can keep its terms, voice profiles, approved wording and decisions in
the repository's own git data instead of on a server:

```yaml
context:
  backend: git        # the context lives on refs/kapi/context in this repository
```

`context-sync: pull` reads what the team shared before the command runs, with
`kapi context sync --no-push`. `true` also shares what the run recorded after
it, with `kapi context sync`.

```yaml
permissions:
  contents: write     # push the context ref
steps:
  - uses: actions/checkout@v5
  - uses: neokapi/setup-kapi@v1
  - uses: neokapi/kapi-action@v1
    with:
      command: up
      context-sync: true
```

A pull request from a fork can pull and cannot push, so use `context-sync: pull`
there. A run that cannot reach the backend exits with status 5 and
changes nothing.

### Settle suggestions after a merge

A suggestion recorded in the project's context becomes an established rule once a person's signal backs it, and a change reaching the default branch is one: a person reviewed and merged it. Run `kapi context sync --merged` on a push to the default branch to record that evidence and establish what it backs. The same range records the same evidence, so a rerun changes nothing.

The evidence lands in kapi's workspace on the runner, so keep the data directory between runs:

```yaml
on:
  push:
    branches: [main]

jobs:
  settle:
    runs-on: ubuntu-latest
    env:
      KAPI_DATA_DIR: ${{ runner.temp }}/kapi-data
    steps:
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0
      - uses: actions/cache@v4
        with:
          path: ${{ runner.temp }}/kapi-data
          key: kapi-data-${{ github.run_id }}
          restore-keys: kapi-data-
      - uses: neokapi/setup-kapi@v1
      - uses: neokapi/kapi-action@v1
        with:
          command: context
          args: "sync --merged ${{ github.event.before }}..${{ github.sha }} --merger ${{ github.actor }}"
```

The pull request is read from the merge commit's subject (`(#412)` or `Merge pull request #412`); pass `--pr` in `args` when it is not there.

Keep the data directory outside the checkout: it holds kapi's workspace and
must never be committed. When `KAPI_DATA_DIR` names a directory inside the
repository, the Action leaves it out of `has-changes` and `changed-files` and
prints a warning.

A project with a context backend, or one connected to Bowrain, can leave out the
cache and the data directory: the command reads the context, settles, and
shares the rules it established.

### Caching

`neokapi/setup-kapi@v1` keeps kapi's parse cache between runs, so a later run replays files it already parsed and this Action needs no cache step of its own. Its `parse-cache` input is on by default for a project with a `kapi.yaml`. Older setup-kapi releases name the input `cache-tm`, and newer ones still accept that name with a deprecation warning. Set setup-kapi's `project-dir` when `kapi.yaml` is not at the repository root. To carry the cache yourself, set `KAPI_PARSE_CACHE_DIR` to a fixed absolute directory outside the repository, let kapi create it, and cache that directory; kapi stops with an error when the directory is inside the repository, is a link, belongs to another user, or gives group or other users any access (kapi 1.3 and earlier keep the parse cache in the checkout, at `.kapi/work/cache/docs`).

Cache nothing else of kapi's state. The project store holds the targets a run produced, and a restored copy changes what `kapi status`, `kapi check --ship` and `kapi up` report.

## Inputs

| Input | Default | Description |
|---|---|---|
| `command` | `up` | Kapi subcommand to execute |
| `args` | | Additional arguments |
| `project` | | Path to `kapi.yaml` (`-p` flag) |
| `plan` | `false` | With `command: up`: a dry run reporting pending work, content-memory leverage and a token estimate; no writes, no provider calls |
| `fail-on-parked` | `false` | With `command: up`, fail the workflow when the run parks instead of reporting partial progress |
| `fail-on-still-running` | `false` | With `command: up`, fail the workflow when kapi stopped watching the server run before it ended, instead of reporting what had landed |
| `pr-comment` | `false` | Sticky report comment on pull-request events, including for a failed gate or a check that did not run |
| `token` | `${{ github.token }}` | Token for the sticky PR comment |
| `paths` | | Space-separated paths to scan for changes (whole working tree if empty) |
| `context-sync` | `auto` | `auto` reads the project's rules from Bowrain before `command: check` (kapi 1.5 and later). `pull` reads the project's context before any command; `true` also shares what the run recorded after it, except in plan mode (kapi 1.3 and later). `false` does neither |
| `require-rules` | `false` | With `command: check`: fail with exit 4 unless the project's rules were read from Bowrain |

## Outputs

| Output | Description |
|---|---|
| `status` | `success`, `no-changes`, or `failed` (with `command: check`: a failed gate or a check that did not run) |
| `outcome` | With `command: up`: `converged`, `parked`, or `still_running` (a failed run fails the step, so it never reaches an output) |
| `passes` | With `command: up`: how many reconciliation passes the run took |
| `parked-locales` | With `command: up`: comma-separated locales still short of their gate, each percent-encoded (a locale tag reads as itself) |
| `stage` | With `command: up`, when `outcome` is `still_running`: the loop stage the run was in, such as `ai_translate` (empty when kapi named none) |
| `unwritten-count` | With `command: up`: how many translations the pull could not write into their files |
| `gate` | With `command: check`: `pass` or `fail` (empty when the check did not run or errored) |
| `result` | With `command: check`: `passed` (exit 0), `failed` (exit 3), `did_not_run` (exit 4), or `error` (any other exit code) |
| `did-not-run-cause` | With `command: check`, when `result` is `did_not_run`: `checker_invalid`, `nothing_to_check`, `content_not_checked`, `rules_not_read`, or `unknown` |
| `rules-read` | Whether the project's rules were read from where the team keeps them: `true`, `false`, or `none` when the project keeps them nowhere else |
| `plan-missing` / `plan-memory-exact` / `plan-ai-remaining` / `plan-token-estimate` | With `plan: true`: the plan totals; `plan-memory-exact` counts the units recoverable from exact content-memory matches. Empty when kapi's plan did not report the count |
| `plan-tm-exact` | Deprecated: use `plan-memory-exact`, which holds the same value |
| `has-changes` | Whether the run left changes in the working tree for your delivery step (kapi's data directory excluded) |
| `changed-files` | Newline-separated paths the run changed |

## Permissions

The action itself needs no write permissions, except that `context-sync: true` with a `git` backend pushes the context ref and needs `contents: write`. Your delivery step needs `contents: write` (plus `pull-requests: write` for PR delivery); `pr-comment` needs `pull-requests: write`.

## License

Apache-2.0 - see [LICENSE](LICENSE).
