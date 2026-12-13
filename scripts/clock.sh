#!/usr/bin/env bash
# Sleep until WAKE_AT, dispatch the CodeRabbit review queue, make sure that run gets a job,
# and wait for it to end. After a failed queue run, dispatch this clock again in 15 minutes.
# Stop after 3 failed queue runs in a row, the same limit as the watchdog. This repo is
# public: print only times and run states, never the queue repo's name, a PR number or a run
# URL. gh's own errors can name the queue repo, so
# they are dropped and replaced with a plain message.
#
# Env: WAKE_AT (YYYY-MM-DDTHH:MM:SSZ), ATTEMPT (0-9), QUEUE_REPO, QUEUE_WORKFLOW,
#      QUEUE_TOKEN (Actions read and write on the queue repo only), GH_TOKEN (this repo's
#      GITHUB_TOKEN, to dispatch the clock again), GITHUB_REPOSITORY.
set -euo pipefail

MAX_SLEEP=$((3 * 3600 + 120))  # the queue keeps every wait under 3 hours
START_WAIT=${START_WAIT:-180}  # a dispatched queue run must have a job by then
POLL=${POLL:-20}
DONE_WAIT=${DONE_WAIT:-1200}   # a queue run takes 1-2 minutes; 20 is plenty
RETRY_AFTER=900
MAX_ATTEMPTS=3
ISO='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

die() { echo "::error::$*"; exit 1; }
now() { date -u +%s; }
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
q() { GH_TOKEN="$QUEUE_TOKEN" gh api "$@" 2>/dev/null; }

[[ -n ${QUEUE_TOKEN:-} ]] || die "the CR_QUEUE_DISPATCH_TOKEN secret is not set"
[[ -n ${QUEUE_REPO:-} ]] || die "the CR_QUEUE_REPO secret is not set"
[[ -n ${QUEUE_WORKFLOW:-} ]] || die "the CR_QUEUE_WORKFLOW variable is not set"
[[ ${WAKE_AT:-} =~ $ISO ]] || die "wake_at is not YYYY-MM-DDTHH:MM:SSZ"
ATTEMPT=${ATTEMPT:-0}
[[ $ATTEMPT =~ ^[0-9]$ ]] || die "attempt must be 0-9"

# The format check above accepts 2026-13-45T00:00:00Z. date then prints nothing, and the
# arithmetic becomes a negative delay, so the sleep is skipped. Reject that before sleeping.
wake_epoch=$(date -u -d "$WAKE_AT" +%s 2>/dev/null) || die "wake_at is not a real UTC time"
[[ $(iso "$wake_epoch") == "$WAKE_AT" ]] || die "wake_at is not a real UTC time"
delay=$(( wake_epoch - $(now) ))
if (( delay > MAX_SLEEP )); then
  echo "wake_at $WAKE_AT is more than 3 hours away; sleeping 3 hours"
  delay=$MAX_SLEEP
fi
if (( delay > 0 )); then
  echo "sleeping ${delay}s until $(iso $(( $(now) + delay )))"
  sleep "$delay"
fi

# Prints the id of the newest queue run created since $1 that has a job. Exit 1: none yet.
# Exit 2: the API call failed, which is not taken for "none".
started_run() {
  local ids id jobs
  ids=$(q -X GET "repos/$QUEUE_REPO/actions/workflows/$QUEUE_WORKFLOW/runs" -f "created=>=$1" -f per_page=5 \
        --jq '.workflow_runs[].id') || return 2
  for id in $ids; do
    jobs=$(q "repos/$QUEUE_REPO/actions/runs/$id/jobs" --jq '.total_count') || return 2
    if (( jobs > 0 )); then echo "$id"; return 0; fi
  done
  return 1
}

# GitHub sometimes records a dispatch and never gives it a job. Dispatch again then; the
# queue rebuilds its state on every run, so an extra run is safe.
run_id=''
for try in 1 2 3; do
  since=$(iso $(( $(now) - 5 )))
  q --silent -X POST "repos/$QUEUE_REPO/actions/workflows/$QUEUE_WORKFLOW/dispatches" -f ref=main \
    || die "dispatching the queue failed"
  echo "queue dispatched at $(iso "$(now)") (try $try)"
  deadline=$(( $(now) + START_WAIT ))
  while (( $(now) < deadline )); do
    sleep "$POLL"
    set +e; run_id=$(started_run "$since"); rc=$?; set -e
    case $rc in
      0) break 2 ;;
      1) ;;
      *) die "reading the queue runs failed" ;;
    esac
  done
  echo "the queue run has no job after ${START_WAIT}s"
done
[[ -n $run_id ]] || die "the queue run never started after 3 dispatches; the watchdog will try again"
echo "queue run started"

deadline=$(( $(now) + DONE_WAIT ))
while :; do
  state=$(q "repos/$QUEUE_REPO/actions/runs/$run_id" --jq '.status + " " + (.conclusion // "")') \
    || die "reading the queue run failed"
  [[ $state == completed* ]] && break
  (( $(now) < deadline )) || die "the queue run did not finish in ${DONE_WAIT}s"
  sleep "$POLL"
done
echo "queue run: $state"

# A queue run that named a next wake has dispatched a new clock run, which cancels this one.
# Ending here after a success means the queue is idle until the next enqueue.
[[ $state == "completed success" ]] && exit 0

next=$(( ATTEMPT + 1 ))
# attempt 0, 1, 2 are the three runs. attempt 2 must not schedule a fourth.
(( next < MAX_ATTEMPTS )) || die "the queue run failed $MAX_ATTEMPTS times in a row; stopping, tell Eric"
retry_at=$(iso $(( $(now) + RETRY_AFTER )))
gh api --silent -X POST "repos/$GITHUB_REPOSITORY/actions/workflows/clock.yml/dispatches" \
  -f ref=main -f "inputs[wake_at]=$retry_at" -f "inputs[attempt]=$next" \
  || die "the queue run failed, and dispatching the clock again failed too"
echo "queue run failed; clock retry $next of $MAX_ATTEMPTS at $retry_at"
