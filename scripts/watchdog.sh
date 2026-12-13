#!/usr/bin/env bash
# Restart a broken clock chain. Dispatches the CodeRabbit review queue when no clock run is
# alive and the newest queue run expected a next wake (or failed) more than 15 minutes ago,
# or when a queue run or clock run has stayed queued with no job for 10 minutes (a stuck
# clock run skips the 15 minutes; an idle queue still stays idle). Stops (red) after 3
# failed queue runs in a row instead of dispatching more. Prints only times and states.
#
# Env: QUEUE_REPO, QUEUE_WORKFLOW, QUEUE_TOKEN (Actions read and write on the queue repo
#      only), GH_TOKEN (this repo's GITHUB_TOKEN, Actions read), GITHUB_REPOSITORY.
set -euo pipefail

STUCK_AFTER=600
QUIET_AFTER=900

die() { echo "::error::$*"; exit 1; }
now() { date -u +%s; }
age() { echo $(( $(now) - $(date -u -d "$1" +%s) )); }
q() { GH_TOKEN="$QUEUE_TOKEN" gh api "$@" 2>/dev/null; }

if [[ -z ${QUEUE_TOKEN:-} || -z ${QUEUE_REPO:-} || -z ${QUEUE_WORKFLOW:-} ]]; then
  echo "::notice::the CR_QUEUE_DISPATCH_TOKEN or CR_QUEUE_REPO secret, or the CR_QUEUE_WORKFLOW variable, is not set; nothing to watch"
  exit 0
fi

dispatch() {
  q --silent -X POST "repos/$QUEUE_REPO/actions/workflows/$QUEUE_WORKFLOW/dispatches" -f ref=main \
    || die "dispatching the queue failed"
  echo "queue dispatched: $1"
  exit 0
}

# A run with status queued and no job after STUCK_AFTER is a dropped dispatch: it will never
# start, so it does not count as alive.
clock_runs=$(gh api -X GET "repos/$GITHUB_REPOSITORY/actions/workflows/clock.yml/runs" -f per_page=20 \
  --jq '.workflow_runs[] | select(.status != "completed") | [.id, .status, .created_at] | @tsv' 2>/dev/null) \
  || die "reading the clock runs failed"
stuck_clock=''
while IFS=$'\t' read -r id status created; do
  [[ -n $id ]] || continue
  if [[ $status == in_progress ]]; then echo "a clock run is in progress; nothing to do"; exit 0; fi
  jobs=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$id/jobs" --jq '.total_count' 2>/dev/null) \
    || die "reading a clock run's jobs failed"
  if (( jobs > 0 || $(age "$created") < STUCK_AFTER )); then
    echo "a clock run is $status; nothing to do"
    exit 0
  fi
  echo "a clock run has been $status with no job since $created; ignoring it"
  stuck_clock=$created
done <<<"$clock_runs"

runs=$(q -X GET "repos/$QUEUE_REPO/actions/workflows/$QUEUE_WORKFLOW/runs" -f per_page=3 \
  --jq '.workflow_runs[] | [.id, .status, (.conclusion // "-"), .created_at, .updated_at] | @tsv') \
  || die "reading the queue runs failed"
[[ -n $runs ]] || dispatch "the queue has no runs"
IFS=$'\t' read -r id status conclusion created updated <<<"${runs%%$'\n'*}"

if [[ $status != completed ]]; then
  jobs=$(q "repos/$QUEUE_REPO/actions/runs/$id/jobs" --jq '.total_count') || die "reading the queue run's jobs failed"
  if (( jobs == 0 && $(age "$created") >= STUCK_AFTER )); then
    dispatch "the newest queue run has been $status with no job since $created"
  fi
  echo "the newest queue run is $status; nothing to do"
  exit 0
fi

if [[ $conclusion == success ]]; then
  wake=$(q "repos/$QUEUE_REPO/actions/runs/$id/jobs" \
    --jq '[.jobs[].steps[] | select(.name == "Arrange next wake") | .conclusion] | first // "missing"') \
    || die "reading the queue run's steps failed"
  if [[ $wake == skipped ]]; then echo "the queue is idle; nothing to do"; exit 0; fi
else
  failed=$(awk -F'\t' '$2 == "completed" && $3 != "success"' <<<"$runs" | wc -l)
  (( failed < 3 )) || die "the last 3 queue runs failed; not dispatching again, tell Eric"
fi

# The quiet period only waits for a clock run that may still arrive. A dropped one never will.
if [[ -n $stuck_clock ]]; then
  dispatch "the newest queue run ended at $updated ($conclusion) and its clock run never started"
fi
if (( $(age "$updated") < QUIET_AFTER )); then
  echo "the newest queue run ended at $updated ($conclusion); waiting for its clock run"
  exit 0
fi
dispatch "the newest queue run ended at $updated ($conclusion) and no clock run is alive"
