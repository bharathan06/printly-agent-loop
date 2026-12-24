#!/bin/bash
# Every 5 min (agentloop-recovery.timer): resumes the issue in flight in its OWN T3 thread after an
# infrastructure failure (DNS or Wi-Fi drop, Claude API 5xx/529/temporary 429, a reboot or T3
# crash), at most RECOVERY_MAX_ATTEMPTS times with growing waits, and keeps the board honest:
# never Blocked while the thread runs, never a second "continue" to a thread that is working.
# Usage limits are T3's job ("Resume after usage limits"); this only nudges 10 min after the reset.
# Deterministic bash: no model call, so no tokens when there is nothing to recover.
#
#   recover.sh            normal run
#   recover.sh --dry-run  live reads, prints decisions, changes nothing (state/dry-run/ sandbox)
#
# Off switch: RECOVERY_ENABLED=0 in config.env (the poller then fails these as before).
set -euo pipefail

LOOP_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DRY_RUN=0
case "${1:-}" in
  --dry-run) DRY_RUN=1 ;;
  "") ;;
  *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac
export DRY_RUN

# shellcheck source=../lib/common.sh
source "$LOOP_ROOT/lib/common.sh"
LOG_TAG="recover"

decide() { echo "DECISION: $*"; log "$*"; }
# quiet <text>: nothing to do; to the journal only, so the log folder isn't filled every 5 min.
quiet() { echo "recover: $*"; }

recovery_on || { quiet "off (RECOVERY_ENABLED=0 in config.env)"; exit 0; }

# The poller's lock: only one of the two acts at a time.
LOCK_DIR="$STATE_DIR/run.lock"
clear_stale_lock "$LOCK_DIR"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  quiet "the poller (or another recovery run) holds $LOCK_DIR; exiting"
  exit 0
fi
trap 'rmdir "$LOCK_DIR"' EXIT

cur_field() { jq -r "$1" "$CURRENT_FILE"; }

# Loop threads only: the issue's own top-level thread, never a subagent's child thread (T3 issue
# #62138: usage-limit recovery can also resume subagent threads).
own_thread() {
  local tid=$1 show=$2 prefixes
  [[ "$tid" != thread:subagent:* ]] || return 1
  [[ $(jq -r '.thread.threadId // ""' <<<"$show") == "$tid" ]] || return 1
  [[ $(jq -r '.thread.parentThreadId // ""' <<<"$show") == "" ]] || return 1
  prefixes=$(jq -c '[to_entries[] | select(.key | startswith("_") | not) | .value.thread_prefix]' "$TYPES_FILE")
  jq -e --argjson p "$prefixes" '.thread.title as $t | any($p[]; . as $x | $t | startswith($x))' <<<"$show" >/dev/null
}

is_active() { [[ "$1" =~ ^(preparing|queued|starting|running|waiting)$ ]]; }

# ---------------------------------------------------------------------------------------------
# No issue in flight: a thread resumed by hand after the issue went Blocked gets its board fixed.
# ---------------------------------------------------------------------------------------------
reconcile_orphans() {
  local tids tid show n st hist open
  mapfile -t tids < <(t3_active_loop_threads || true)
  ((${#tids[@]})) || { quiet "nothing to recover"; return 0; }
  if ((${#tids[@]} > 1)); then
    log "WARNING: several loop threads are running (${tids[*]}) and no issue is in flight; not touching any"
    return 0
  fi
  tid=${tids[0]}
  show=$(t3_thread_show "$tid") || return 0
  own_thread "$tid" "$show" || return 0
  n=$(jq -r '.thread.title' <<<"$show" | grep -oE '#[0-9]+' | head -1 | tr -d '#')
  [[ -n "$n" ]] || return 0
  st=$(issue_state "$n")
  [[ $(jq -r '.thread_id // ""' <<<"$st") == "$tid" && $(jq -r .status <<<"$st") == failed ]] || return 0
  # Only a run started after the fail (and after any STOP the loop sent) is a resume by hand; the
  # agent's own turn finishing after `agentctl fail`, or the STOP's turn, is not.
  local fail_t stop_t req
  fail_t=$(jq -r '(.attempts // [])[-1].t // empty' <<<"$st")
  stop_t=$(jq -r '.stop_sent_at // empty' <<<"$st")
  req=$(t3_failure "$tid" | jq -r '.runRequestedAt // empty')
  [[ -n "$fail_t" && -n "$req" ]] || return 0
  (($(epoch "$req") > $(epoch "$fail_t") + 30)) || return 0
  if [[ -n "$stop_t" ]] && (($(epoch "$stop_t") >= $(epoch "$fail_t"))) && (($(epoch "$req") <= $(epoch "$stop_t") + 60)); then return 0; fi
  github_ok || { quiet "#$n's thread runs again but GitHub is unreachable; fixing the board later"; return 0; }
  open=$(issue_gh_state "$n") || return 0
  [[ $open == OPEN ]] || return 0
  hist=$(for f in "$HISTORY_DIR/$n"-*.json; do
    [[ -s "$f" && $(jq -r '.thread_id' "$f") == "$tid" ]] && echo "$f"
  done | sort | tail -1)
  [[ -n "$hist" ]] || { log "#$n's thread $tid runs again but there is no saved current.json for it; not touching it"; return 0; }
  decide "#$n's thread $tid is running again although the issue is Blocked (resumed by hand): back to In Progress"
  [[ $DRY_RUN == 1 ]] && { decide "would restore current.json from $hist, move #$n to $STATUS_IN_PROGRESS, add $LABEL_IN_PROGRESS, remove $LABEL_FAILED"; return 0; }
  local down
  down=$(($(epoch "$(now_iso)") - $(epoch "$(jq -r '(.attempts // [])[-1].t // empty' <<<"$st" | grep . || now_iso)")))
  jq --argjson d "$down" '.infra_down_s = ((.infra_down_s // 0) + $d)' "$hist" >"$CURRENT_FILE.tmp.$$"
  mv "$CURRENT_FILE.tmp.$$" "$CURRENT_FILE"
  # shellcheck disable=SC2329 # run through with_issue_lock
  fix() {
    issue_update "$n" '.status = "working" | del(.reason, .recovery)
      | .superseded_failures = ((.superseded_failures // []) + [(.attempts // [])[-1] | select(.thread_id == $tid)])
      | .attempts = ((.attempts // []) | if (last.thread_id // "") == $tid then .[:-1] else . end)
      | .timeline += [{t:$now, text:"Thread resumed (by hand) in the same thread; board corrected from Blocked to In Progress"}]' \
      --arg tid "$tid"
    recovery_board "$n" in_progress || true
    recovery_sync "$n"
  }
  with_issue_lock "$n" fix
}

if [[ ! -s "$CURRENT_FILE" ]]; then
  reconcile_orphans
  exit 0
fi

N=$(cur_field .n)
TID=$(cur_field .thread_id)

# T3 Code's own restart recovery goes first after a boot or a T3 restart.
since_boot=$(($(epoch "$(now_iso)") - $(boot_epoch)))
since_t3=$(($(epoch "$(now_iso)") - $(t3_server_start_epoch)))
if ((since_boot < RECOVERY_BOOT_WAIT_MIN * 60 || since_t3 < RECOVERY_BOOT_WAIT_MIN * 60)); then
  quiet "machine or T3 Code (re)started less than $RECOVERY_BOOT_WAIT_MIN min ago; T3's restart recovery goes first"
  exit 0
fi

if ! SHOW=$(t3_thread_show "$TID"); then
  quiet "could not read thread $TID for #$N (T3 not answering); trying again later"
  exit 0
fi
if ! own_thread "$TID" "$SHOW"; then
  log "WARNING: current.json's thread $TID for #$N is not a top-level loop thread; not touching it"
  exit 0
fi
STATUS=$(jq -r '.thread.status' <<<"$SHOW")
ERR=$(jq -r '.error // ""' <<<"$SHOW")

if is_active "$STATUS"; then
  # Working: only board corrections (a resume by hand) and the retry-count reset. Never a message.
  with_issue_lock "$N" recovery_back_running "$N" "$SHOW"
  quiet "#$N is working (thread $STATUS)"
  exit 0
fi

case "$STATUS" in
  failed)
    if [[ $(node "$LOOP/lib/t3-limit.mjs" "$TID" "$ERR" "$(now_iso)" 5 "$T3_STATE_DB" | jq -r .limited) == true ]]; then
      handle_limited "$N" "$TID" "$ERR"
      exit 0
    fi
    CLS=$(classify_stop failed "$TID" "$ERR")
    ;;
  interrupted | cancelled) CLS=$(classify_stop "$STATUS" "$TID" "$ERR") ;;
  *)
    quiet "#$N thread is $STATUS: the poller handles it"
    exit 0
    ;;
esac

if [[ $(jq -r .kind <<<"$CLS") != infra ]]; then
  quiet "#$N stopped for a reason that is never auto-resumed ($(jq -r .reason <<<"$CLS")): left for the poller, as before"
  exit 0
fi

recovery_flush "$N"
R=$(with_issue_lock "$N" recovery_note_failure "$N" "$CLS")
case "$R" in
  exhausted)
    decide "#$N: $(rec_get "$N" .final_reason)"
    if [[ $DRY_RUN == 1 ]]; then
      decide "would set Blocked and $LABEL_FAILED on #$N"
    else
      with_issue_lock "$N" recovery_exhaust "$N"
    fi
    exit 0
    ;;
  waiting) recovery_sync "$N" ;;
esac
[[ $(rec_get "$N" .state) == waiting ]] || { quiet "#$N: last resume still starting"; exit 0; }

ATTEMPTS=$(rec_get "$N" .attempts)
ATTEMPTS=${ATTEMPTS:-0}
NEXT=$(rec_get "$N" .next_at)
if [[ -n "$NEXT" ]] && (($(epoch "$(now_iso)") < $(epoch "$NEXT"))); then
  quiet "#$N waits for recovery: attempt $((ATTEMPTS + 1)) of $RECOVERY_MAX_ATTEMPTS from $NEXT"
  exit 0
fi

# A long outage must never use up the retries: no resume until everything answers.
if ! WHY=$(net_check); then
  log "#$N waits for recovery: $WHY; no retry used"
  exit 0
fi

# Idle and still on the failed run: nothing else (T3, a person) resumed it meanwhile.
SHOW=$(t3_thread_show "$TID") || exit 0
STATUS=$(jq -r '.thread.status' <<<"$SHOW")
FAILED_RUN=$(rec_get "$N" .failed_run)
if is_active "$STATUS" || { [[ $FAILED_RUN != unknown ]] && [[ $(jq -r '.thread.latestRunId // ""' <<<"$SHOW") != "$FAILED_RUN" ]]; }; then
  quiet "#$N's thread changed since the failure ($STATUS); not sending anything"
  exit 0
fi

ATTEMPT=$((ATTEMPTS + 1))
REASON=$(rec_get "$N" .reason)
decide "auto-resuming #$N in its own thread $TID after $REASON (attempt $ATTEMPT of $RECOVERY_MAX_ATTEMPTS)"
if [[ $DRY_RUN == 1 ]]; then
  decide "would record the attempt, set $STATUS_IN_PROGRESS + $LABEL_IN_PROGRESS (no $LABEL_FAILED), and send: $RECOVERY_MESSAGE"
  exit 0
fi

# 1. The attempt is on disk before anything else happens.
with_issue_lock "$N" issue_update "$N" '.recovery.state = "resuming" | .recovery.attempts = ($a|tonumber)
  | .recovery.last_resume_at = $now | .recovery.last_resume_run = .recovery.failed_run' --arg a "$ATTEMPT"
# 2. Board: In Progress, never Blocked while it runs (saved for later if GitHub drops now).
with_issue_lock "$N" recovery_board "$N" in_progress || true
# 3. The same thread, so its model, effort and Claude account stay as they are. Re-read it first:
# a resume by hand during the board update must not get a second message.
SHOW=$(t3_thread_show "$TID") || SHOW='{}'
if is_active "$(jq -r '.thread.status // ""' <<<"$SHOW")" || { [[ $FAILED_RUN != unknown ]] && [[ $(jq -r '.thread.latestRunId // ""' <<<"$SHOW") != "$FAILED_RUN" ]]; }; then
  with_issue_lock "$N" issue_update "$N" '.recovery.state = "waiting" | .recovery.attempts = ($a|tonumber)' --arg a "$ATTEMPTS"
  quiet "#$N's thread started meanwhile; nothing sent, attempt not counted"
  exit 0
fi
if ! t3_send "$TID" "$RECOVERY_MESSAGE"; then
  log "#$N: could not send the resume message to $TID; the attempt counts, next try after the wait"
  exit 0
fi
# 4. Confirm it really started a new run.
started=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  recovery_sleep 5
  SHOW=$(t3_thread_show "$TID") || continue
  STATUS=$(jq -r '.thread.status' <<<"$SHOW")
  if is_active "$STATUS" || { [[ $FAILED_RUN != unknown ]] && [[ $(jq -r '.thread.latestRunId // ""' <<<"$SHOW") != "$FAILED_RUN" ]]; }; then
    started=1
    break
  fi
done
if [[ $started == 0 ]]; then
  log "#$N: thread $TID didn't start within a minute of the resume message; checking again next run"
  exit 0
fi
resumed() {
  current_update '.infra_down_s = ((.infra_down_s // 0) + $d)' \
    --argjson d $(($(epoch "$(now_iso)") - $(epoch "$(rec_get "$N" .failed_at)")))
  issue_update "$N" '.status = "working" | .recovery.state = "resumed" | .recovery.last_resume_run = $run
    | .timeline += [{t:$now, text:("Auto-resumed after " + $r + ", attempt " + $a + " of " + $m)}]' \
    --arg run "$(jq -r '.thread.latestRunId // ""' <<<"$SHOW")" --arg r "$REASON" --arg a "$ATTEMPT" --arg m "$RECOVERY_MAX_ATTEMPTS"
  recovery_sync "$N"
}
with_issue_lock "$N" resumed
log "#$N auto-resumed in thread $TID (attempt $ATTEMPT of $RECOVERY_MAX_ATTEMPTS, after $REASON)"
