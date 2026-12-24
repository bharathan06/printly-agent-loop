#!/bin/bash
# Auto-recovery after infrastructure failures (DNS, Wi-Fi, Claude API 5xx/529/temporary 429, a
# reboot or T3 crash), shared by bin/poll-bugs.sh (the gate) and bin/recover.sh (every 5 min).
# Sourced by lib/common.sh. Never resumes a thread for a failure it can't classify.
#
# The recovery record lives in the issue's state file (state/issues/<n>.json, survives a reboot):
#   .recovery = {state: waiting | resuming | resumed | exhausted, kind: network | api | restart,
#                reason, failed_at, failed_run, attempts (resumes sent and counted), last_resume_at,
#                last_resume_run, pending_board}
# current.json stays in place while an issue waits for recovery, so the poller's one slot is held.

RECOVERY_ENABLED=${RECOVERY_ENABLED:-0}
RECOVERY_MAX_ATTEMPTS=${RECOVERY_MAX_ATTEMPTS:-3}
read -r -a RECOVERY_DELAYS_MIN <<<"${RECOVERY_DELAYS_MIN:-5 15 30}"
RECOVERY_BOOT_WAIT_MIN=${RECOVERY_BOOT_WAIT_MIN:-10}
RECOVERY_HEALTHY_MIN=${RECOVERY_HEALTHY_MIN:-30}
RECOVERY_LIMIT_GRACE_MIN=${RECOVERY_LIMIT_GRACE_MIN:-10}
# A run that ended this close to a machine boot or a T3 server start was cut off by it.
RECOVERY_RESTART_BEFORE_S=${RECOVERY_RESTART_BEFORE_S:-120}
RECOVERY_RESTART_AFTER_S=${RECOVERY_RESTART_AFTER_S:-900}
T3_RUNTIME_FILE=${T3_RUNTIME_FILE:-$HOME/.t3/userdata/server-runtime.json}

# shellcheck disable=SC2034 # sent by bin/recover.sh
RECOVERY_MESSAGE="You were interrupted by an infrastructure failure, not by a problem in your work. Continue where you left off. First re-read the issue, your status comment, the git status, branch, recent commits and any open PRs. Do not redo finished steps, and do not discard uncommitted work. Restart local servers if needed."

recovery_on() { [[ "$RECOVERY_ENABLED" == 1 ]]; }

# clear_stale_lock <dir>: a run.lock older than this boot was left by a power cut (no process
# survives a reboot); it is an empty directory, so rmdir it.
clear_stale_lock() {
  [[ -d "$1" ]] || return 0
  if (($(stat -c %Y "$1") < $(boot_epoch))); then
    rmdir "$1" 2>/dev/null && log "removed $1 left over from before the last boot"
  fi
  return 0
}

# ---------------------------------------------------------------------------------------------
# Machine and T3 reads (replaced by stubs in tests/test-recovery.sh)
# ---------------------------------------------------------------------------------------------
# t3_failure <thread id>: how the latest run ended, from T3's state DB (lib/t3-failure.mjs).
t3_failure() { node "$LOOP/lib/t3-failure.mjs" "$1" "$([[ -n "${AGENTLOOP_FIXTURE:-}" ]] && echo - || echo "$T3_STATE_DB")"; }

boot_epoch() { awk '/^btime /{print $2}' /proc/stat; }

t3_server_start_epoch() {
  local s
  s=$(jq -r '.startedAt // empty' "$T3_RUNTIME_FILE" 2>/dev/null) || true
  [[ -n "$s" ]] && epoch "$s" || echo 0
}

# net_check: DNS, the Claude API and GitHub answer (any HTTP reply counts), with short timeouts.
# Prints what failed, and whether the router still answers (evidence for the root cause).
net_check() {
  local host code gw
  for host in api.anthropic.com api.github.com; do
    if ! timeout 6 getent ahosts "$host" >/dev/null 2>&1; then
      gw=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
      echo "DNS can't resolve $host (router ${gw:-?} $(ping -c1 -W2 "${gw:-127.0.0.1}" >/dev/null 2>&1 && echo answers || echo "doesn't answer"))"
      return 1
    fi
  done
  code=$(curl -sS -o /dev/null -m 10 -w '%{http_code}' https://api.anthropic.com/v1/messages 2>/dev/null) || true
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]] || { echo "the Claude API doesn't answer (HTTP ${code:-none})"; return 1; }
  code=$(curl -sS -o /dev/null -m 10 -w '%{http_code}' https://api.github.com/zen 2>/dev/null) || true
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]] || { echo "GitHub doesn't answer (HTTP ${code:-none})"; return 1; }
}

github_ok() { [[ "$(curl -sS -o /dev/null -m 10 -w '%{http_code}' https://api.github.com/zen 2>/dev/null)" =~ ^[1-4][0-9][0-9]$ ]]; }

recovery_sleep() { sleep "$1"; }

# ---------------------------------------------------------------------------------------------
# Classification: structured T3 data first, the message text only as a fallback.
# classify_stop <thread status> <thread id> <error text>
#   prints {"kind": infra|limit|manual|final|unknown, "cause": network|api|restart|auth|..,
#           "reason": "<for people>", "failed_at": iso|null, "run": "<run id>"|null}
# ---------------------------------------------------------------------------------------------
NEVER_TEXT='\b40[13]\b|authenticat|unauthori[sz]ed|oauth|token (has )?(expired|revoked)|(log|sign)(ged)? ?(in|out)\b|credit balance|billing|payment|invalid (api|x-api) key|forbidden|permission denied|account (is )?(on hold|disabled|suspended)'
NETWORK_TEXT="EAI_AGAIN|ENOTFOUND|ECONNREFUSED|ECONNRESET|ECONNABORTED|ETIMEDOUT|ENETUNREACH|ENETDOWN|EHOSTUNREACH|EHOSTDOWN|EPIPE|socket hang up|can.t reach the API server|connection (error|refused|reset|closed)|fetch failed|getaddrinfo|network (error|is unreachable)|no route to host|timed out"
API_TEXT='\b(500|502|503|504|529)\b|overloaded|internal server error|bad gateway|service unavailable|gateway time-?out'
TEMP_429_TEXT='\b429\b|rate.?limit'
REQUEST_ERROR_TEXT='invalid_request|\b(400|404|413|422)\b'

classify_stop() {
  local status=$1 tid=$2 err=$3 f msg cls code at run
  f=$(t3_failure "$tid" 2>/dev/null) || f='{}'
  jq -e . >/dev/null 2>&1 <<<"$f" || f='{}'
  cls=$(jq -r '.failureClass // ""' <<<"$f")
  code=$(jq -r '.failureCode // ""' <<<"$f")
  msg=$(jq -r --arg e "$err" '.failureMessage // $e' <<<"$f")
  at=$(jq -r '.failedAt // .runCompletedAt // empty' <<<"$f")
  run=$(jq -r '.runId // empty' <<<"$f")
  out() { jq -nc --arg k "$1" --arg c "$2" --arg r "$3" --arg at "$at" --arg run "$run" \
    '{kind:$k, cause:$c, reason:$r, failed_at:(if $at == "" then null else $at end), run:(if $run == "" then null else $run end)}'; }

  case "$status" in
    failed)
      if [[ $cls == usage_limit ]]; then out limit limit "Claude usage limit"; return; fi
      if grep -qiE "$NEVER_TEXT" <<<"$msg"; then out final auth "sign-in or billing error: ${msg:0:160}"; return; fi
      if [[ $cls == transport_error ]]; then out infra network "connection to the Claude API dropped (${msg:0:120})"; return; fi
      if [[ $code =~ ^api_error_(500|502|503|504|529)$ ]]; then out infra api "Claude API error ${code#api_error_}"; return; fi
      if [[ $code == api_error_429 ]]; then out infra api "Claude API temporary rate limit (429)"; return; fi
      if [[ -z $cls || $cls == provider_error ]]; then
        if grep -qiE "$NETWORK_TEXT" <<<"$msg"; then
          out infra network "network/DNS failure: $(grep -oE '\bE[A-Z_]{3,}\b' <<<"$msg" | head -1 | grep . || grep -oiE "$NETWORK_TEXT" <<<"$msg" | head -1)"
          return
        fi
        if grep -qiE "$REQUEST_ERROR_TEXT" <<<"$msg"; then out unknown request "request error: ${msg:0:160}"; return; fi
        if grep -qiE "$API_TEXT" <<<"$msg"; then out infra api "Claude API temporary error: ${msg:0:120}"; return; fi
        if grep -qiE "$TEMP_429_TEXT" <<<"$msg"; then out infra api "Claude API temporary rate limit: ${msg:0:120}"; return; fi
      fi
      out unknown unknown "unrecognised error: ${msg:0:160}"
      ;;
    interrupted | cancelled)
      # Only a run cut off by a machine boot or a T3 server (re)start is ours to resume; any other
      # stop is a person pressing Stop.
      local req end b s
      req=$(jq -r '.runRequestedAt // empty' <<<"$f")
      end=$(jq -r '.runCompletedAt // empty' <<<"$f")
      if [[ -n "$req" ]]; then
        req=$(epoch "$req")
        [[ -n "$end" ]] && end=$(epoch "$end")
        for b in "$(boot_epoch)" "$(t3_server_start_epoch)"; do
          if ! [[ "$b" =~ ^[0-9]+$ ]] || ((b == 0)); then continue; fi
          # Started before the restart, and ended by it: just before it, or when T3 came back up.
          if ((req < b)) && { [[ -z "$end" ]] || ((end >= b - RECOVERY_RESTART_BEFORE_S && end <= b + RECOVERY_RESTART_AFTER_S)); }; then
            s=$([[ $b == "$(boot_epoch)" ]] && echo "a reboot or power cut" || echo "a T3 Code restart")
            out infra restart "the thread was cut off by $s"
            return
          fi
        done
      fi
      out manual manual "the thread was stopped ($status)"
      ;;
    *) out unknown unknown "thread status $status" ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The recovery record
# ---------------------------------------------------------------------------------------------
rec_get() { issue_state "$1" | jq -r ".recovery${2} // empty"; }

# recovery_delay_s <attempts so far>: wait before the next resume (5, 15, 30 min).
recovery_delay_s() {
  local i=$1
  ((i < ${#RECOVERY_DELAYS_MIN[@]})) || i=$((${#RECOVERY_DELAYS_MIN[@]} - 1))
  echo $((RECOVERY_DELAYS_MIN[i] * 60))
}

# recovery_sync <n>: re-render the status comment; when GitHub can't be reached, remember to do it
# later (recovery_flush applies it).
recovery_sync() {
  # sync_comment can't report a failed gh call when run inside an `if` (set -e is off there), so
  # GitHub is checked first.
  if { [[ $DRY_RUN == 1 ]] || github_ok; } && sync_comment "$1"; then
    issue_update "$1" 'del(.pending_sync)'
  else
    issue_update "$1" '.pending_sync = true'
    log "#$1: GitHub unreachable; the status comment will be updated later"
  fi
}

# recovery_board <n> in_progress|fail: the board change for a resumed issue (In Progress,
# agent:in-progress, no agent:failed), or the final Blocked. Saved and retried later when GitHub
# can't be reached.
recovery_board() {
  local n=$1 want=$2 ok=1
  # The label helpers can't tell "GitHub unreachable" from "label not there", so check first.
  if [[ $DRY_RUN != 1 ]] && ! github_ok; then
    ok=0
  elif [[ $want == in_progress ]]; then
    remove_label "$n" "$LABEL_FAILED" 2>/dev/null || ok=0
    add_label "$n" "$LABEL_IN_PROGRESS" 2>/dev/null || ok=0
    set_status "$n" "$STATUS_IN_PROGRESS" 2>/dev/null || ok=0
  else
    # An earlier try stopped part-way (GitHub dropped): agentctl already recorded the fail and
    # ignores a repeated one, so finish the board, labels and slot here instead.
    if [[ $(issue_state "$n" | jq -r .status) != failed ]]; then
      "$LOOP/bin/agentctl.sh" fail "$n" "$(rec_get "$n" .final_reason)" final 2>/dev/null || ok=0
    fi
    if [[ $(issue_state "$n" | jq -r .status) == failed ]] && github_ok; then
      { set_status "$n" "$STATUS_FAILED" && add_label "$n" "$LABEL_FAILED" &&
        remove_label "$n" "$LABEL_IN_PROGRESS" && sync_comment "$n"; } 2>/dev/null || ok=0
      [[ $ok == 1 ]] && clear_current_if "$n"
    fi
    # Done only when the slot is free.
    [[ $DRY_RUN == 1 || ! -s "$CURRENT_FILE" || "$(current_n)" != "$n" ]] || ok=0
  fi
  if [[ $ok == 1 ]]; then
    issue_update "$n" 'del(.recovery.pending_board)'
  else
    issue_update "$n" '.recovery.pending_board = $w' --arg w "$want"
    log "#$n: GitHub unreachable; board change '$want' saved, applied on a later run"
    return 1
  fi
}

# recovery_flush <n>: apply a saved board change and comment update once GitHub answers again.
recovery_flush() {
  local n=$1 want
  want=$(rec_get "$n" .pending_board)
  [[ -n "$want" || $(issue_state "$n" | jq -r '.pending_sync // false') == true ]] || return 0
  github_ok || return 0
  [[ -n "$want" ]] && { recovery_board "$n" "$want" || return 0; log "#$n: saved board change '$want' applied"; }
  [[ $(issue_state "$n" | jq -r '.pending_sync // false') == true ]] && recovery_sync "$n"
  return 0
}

# recovery_note_failure <n> <classification json>: records an infrastructure failure of the
# current run. Prints "known" (already recorded), "waiting" or "exhausted" (3 resumes used: the
# caller makes it final). Only local state changes; the comment update may be deferred.
recovery_note_failure() {
  local n=$1 cls=$2 run attempts state at reason now
  run=$(jq -r '.run // "unknown"' <<<"$cls")
  now=$(now_iso)
  at=$(jq -r --arg now "$now" '.failed_at // $now' <<<"$cls")
  reason=$(jq -r .reason <<<"$cls")
  state=$(rec_get "$n" .state)
  attempts=$(rec_get "$n" .attempts)
  attempts=${attempts:-0}
  if [[ $(rec_get "$n" .failed_run) == "$run" && $state =~ ^(waiting|exhausted)$ ]]; then
    # Already recorded: "known" (nothing new to show); an exhausted one still needs its Blocked.
    [[ $state == exhausted ]] && echo exhausted || echo known
    return 0
  fi
  if [[ $state == resuming && $(rec_get "$n" .last_resume_run) == "$run" ]]; then
    # Our resume message never started a new run; give it 10 min, then count it as a failed try.
    if (($(epoch "$now") - $(epoch "$(rec_get "$n" .last_resume_at)") < 600)); then
      echo known
      return 0
    fi
    at=$(rec_get "$n" .last_resume_at)
    reason="$reason (the last resume didn't start)"
  fi
  # The resumed run died of the network again within 10 min and the network is still down: the
  # check passed in a good moment of a flaky link. That try doesn't count.
  local refund=""
  if [[ $state == resumed && $(jq -r .cause <<<"$cls") != restart ]] && ((attempts > 0)) &&
    (($(epoch "$at") - $(epoch "$(rec_get "$n" .last_resume_at)") < 600)) && ! net_check >/dev/null; then
    attempts=$((attempts - 1))
    refund=" (the last resume died within 10 min while the network was still down: not counted)"
  fi
  reason="$reason$refund"
  if ((attempts >= RECOVERY_MAX_ATTEMPTS)); then
    issue_update "$n" '.recovery.state = "exhausted" | .recovery.failed_run = $run | .recovery.failed_at = $at
      | .recovery.final_reason = ("Infrastructure failure: " + $r + ". Auto-resumed " + $m + " times and it failed again; not retried until a human moves it back.")' \
      --arg run "$run" --arg at "$at" --arg r "$reason" --arg m "$RECOVERY_MAX_ATTEMPTS"
    echo exhausted
    return 0
  fi
  local next
  next=$(date -u -d "@$(($(epoch "$at") + $(recovery_delay_s "$attempts")))" +%Y-%m-%dT%H:%M:%SZ)
  issue_update "$n" '.status = "recovering"
    | .recovery = ((.recovery // {}) + {state:"waiting", kind:$kind, reason:$r, failed_at:$at, failed_run:$run,
        attempts:($a|tonumber), next_at:$next})
    | .timeline += [{t:$now, text:("Interrupted by an infrastructure failure (" + $r + "), not by a problem in the work. Waiting for automatic recovery: attempt " + (($a|tonumber) + 1 | tostring) + " of " + $m + " once the network and the Claude API answer.")}]' \
    --arg kind "$(jq -r .cause <<<"$cls")" --arg r "$reason" --arg at "$at" --arg run "$run" \
    --arg a "$attempts" --arg next "$next" --arg m "$RECOVERY_MAX_ATTEMPTS"
  echo waiting
}

# recovery_exhaust <n>: the final Blocked after the last failed resume (saved when GitHub is down).
recovery_exhaust() {
  local n=$1
  log "#$n: $(rec_get "$n" .final_reason)"
  recovery_board "$n" fail || return 0
}

# recovery_back_running <n> <thread show json>: the thread runs again. If it was waiting for
# recovery (a person or T3 resumed it), the board says so; 30 min after a resume without a new
# infrastructure error the retry count resets.
recovery_back_running() {
  local n=$1 show=$2 state now last
  # It runs, so a saved final Blocked (from while GitHub was down) no longer applies.
  [[ $(rec_get "$n" .pending_board) != fail ]] || issue_update "$n" 'del(.recovery.pending_board)'
  recovery_flush "$n"
  state=$(rec_get "$n" .state)
  [[ -n "$state" ]] || return 0
  now=$(now_iso)
  case "$state" in
    waiting | exhausted)
      issue_update "$n" '.status = "working" | .recovery.state = "resumed" | .recovery.last_resume_at = $now
        | .recovery.last_resume_run = $run
        | .timeline += [{t:$now, text:"Thread resumed (by hand or by T3 Code) after the infrastructure failure; board corrected to In Progress"}]' \
        --arg run "$(jq -r '.thread.latestRunId // ""' <<<"$show")"
      current_update '.infra_down_s = ((.infra_down_s // 0) + $d)' \
        --argjson d $(($(epoch "$now") - $(epoch "$(rec_get "$n" .failed_at)")))
      log "#$n: thread running again (resumed by hand or by T3); correcting the board"
      recovery_board "$n" in_progress || true
      recovery_sync "$n"
      ;;
    resuming)
      issue_update "$n" '.status = "working" | .recovery.state = "resumed" | .recovery.last_resume_run = $run' \
        --arg run "$(jq -r '.thread.latestRunId // ""' <<<"$show")"
      current_update '.infra_down_s = ((.infra_down_s // 0) + $d)' \
        --argjson d $(($(epoch "$(rec_get "$n" .last_resume_at)") - $(epoch "$(rec_get "$n" .failed_at)")))
      ;;
    resumed)
      last=$(rec_get "$n" .last_resume_at)
      if [[ -n "$last" ]] && (($(epoch "$now") - $(epoch "$last") >= RECOVERY_HEALTHY_MIN * 60)); then
        issue_update "$n" 'del(.recovery) | .timeline += [{t:$now, text:("Working for " + $m + " min since the resume without an infrastructure error: retry count reset")}]' \
          --arg m "$RECOVERY_HEALTHY_MIN"
        log "#$n: healthy for $RECOVERY_HEALTHY_MIN min after the resume; retry count reset"
        recovery_sync "$n"
      fi
      ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# Usage limits: T3's "Resume after usage limits" resumes the thread. The loop keeps the issue out
# of Blocked, shows the reset time, and steps in only when T3 hasn't resumed it 10 min after the
# reset. Never counts as a retry. Needs: decide, cur_field (callers define them).
# handle_limited <n> <thread> <error text>
# ---------------------------------------------------------------------------------------------
handle_limited() {
  local n=$1 tid=$2 err=$3 now since lim reset
  now=$(now_iso)
  since=$(cur_field '.limited_since // empty')
  if [[ -z "$since" ]]; then
    since=$now
    current_update '.limited_since = $now'
  fi
  lim=$(node "$LOOP/lib/t3-limit.mjs" "$tid" "$err" "$since" "${LIMIT_FALLBACK_HOURS:-5}" \
    "$([[ -n "${AGENTLOOP_FIXTURE:-}" ]] && echo - || echo "$T3_STATE_DB")")
  reset=$(jq -r .resetAt <<<"$lim")
  current_update '.reset_at = $r | .reset_source = $s' --arg r "$reset" --arg s "$(jq -r .source <<<"$lim")"

  # Announce each pause once (a new reset time means a new pause).
  if [[ "$(cur_field '.paused_for // empty')" != "$reset" ]]; then
    decide "#$n is Limited (usage limit); resets at $reset ($(jq -r .source <<<"$lim"))"
    "$LOOP/bin/agentctl.sh" paused "$n" "$reset"
    current_update '.paused_for = $r | .pause_open = true' --arg r "$reset"
  fi

  # T3's autoResumeLimitedThreads should resume it; nudge it ourselves 10 min after the reset.
  if (($(epoch "$now") > $(epoch "$reset") + RECOVERY_LIMIT_GRACE_MIN * 60)) && [[ "$(cur_field '.resumed_for // empty')" != "$reset" ]]; then
    local msg="Your usage limit has reset. Continue issue #$n exactly where you left off, following your original instructions." why
    if [[ $DRY_RUN == 1 ]]; then
      decide "would resume thread $tid with: $msg"
    elif [[ -z "${AGENTLOOP_FIXTURE:-}" ]] && ! why=$(net_check); then
      log "usage limit of #$n has reset but $why; not resuming yet"
    elif t3_send "$tid" "$msg"; then
      log "resumed thread $tid for #$n after the usage-limit reset"
      "$LOOP/bin/agentctl.sh" resumed "$n" "Resumed after usage-limit reset"
      current_update '.resumed_for = $r | .pause_open = false' --arg r "$reset"
    else
      log "could not resume thread $tid; will retry next run"
    fi
  fi
  decide "paused #$n"
}
