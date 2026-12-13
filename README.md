# cr-queue-clock

A timer for Metolius's CodeRabbit review queue. The queue lives in a private repo, which pays
for every Actions minute, and GitHub's schedule creates few runs for it. Each queue run names
the time its next run must start. This repo waits until then, on a free public runner, and
starts the queue again.

Nothing here reads pull requests or CodeRabbit. All queue logic stays in the private repo.

## How it works

1. A queue run ends with a next wake time (at most 3 hours ahead). It dispatches
   `clock.yml` here with `wake_at`.
2. `clock.yml` sleeps until `wake_at` and dispatches the queue. It checks that the queue run
   gets a job within 3 minutes. If not, it dispatches again, up to 3 times (GitHub sometimes
   records a dispatch and never starts it).
3. It waits for the queue run to end:
   - The queue run named a next wake: it has dispatched a new clock run, which cancels this
     one (concurrency group `cr-clock`).
   - The queue run succeeded with nothing labeled: the queue is idle. The next enqueue wakes
     it.
   - The queue run failed: the clock dispatches itself for 15 minutes later
     (`attempt` + 1). After 3 failures in a row it stops and fails red.
4. `watchdog.yml` runs at minutes 17 and 47 of every hour. It dispatches the queue when one
   of these is true:
   - No clock run is alive, and the newest queue run expected a next wake (or failed) more
     than 15 minutes ago.
   - A queue run or clock run has stayed queued with no job for 10 minutes.

   After 3 failed queue runs in a row it fails red instead of dispatching again.

Every dispatch is safe to repeat. The queue rebuilds its whole state on each run, and it never
posts a review request inside CodeRabbit's hour.

## Setup (Eric, in the GitHub UI)

| Item | Kind | Value |
|---|---|---|
| `CR_QUEUE_DISPATCH_TOKEN` | Actions secret | Fine-grained PAT, only the queue repo: Actions read and write |
| `CR_QUEUE_REPO` | Actions secret | The queue repo, `owner/name`. A secret so that logs mask it: step logs print variable values |
| `CR_QUEUE_WORKFLOW` | Actions variable | `coderabbit-review-queue.yml` |

In the queue repo, save `CR_CLOCK_TOKEN` (fine-grained PAT, only this repo: Actions read and
write). Save it before you add the secret above, because the watchdog reads a queue run whose
wake step only logged "CR_CLOCK_TOKEN is not set" as a broken chain.

Repo settings:
- Actions > General > Workflow permissions: read repository contents (default token).
- Actions > General: do not run workflows from fork pull requests. No workflow here runs on
  `pull_request` events.
- Actions > General > Actions permissions: allow only actions created by GitHub (this repo
  uses only `actions/checkout`, pinned).

## Public by design

Run logs, run names and inputs are public. The scripts print only times and run states. They
never print the queue repo's name, a PR number or a run URL. gh's own error text is dropped,
because it can name the queue repo, which is kept in a secret so that logs mask it. The only
credential, `CR_QUEUE_DISPATCH_TOKEN`, can only start the queue. No workflow runs code from a
pull request.

## Cost

Standard GitHub-hosted runners are free in public repos, so the sleeps and the watchdog bill
no minutes. GitHub turns off a public repo's scheduled workflow after 60 days without a
commit. That stops only the watchdog: the clock runs on dispatch. Commit a trivial change, or
enable the watchdog again on the Actions page, to keep it on.

## Run by hand

Actions > Clock > Run workflow, with `wake_at` in UTC (for example `2026-12-14T15:00:00Z`).
A time in the past dispatches the queue at once.
