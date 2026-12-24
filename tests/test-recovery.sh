#!/bin/bash
# Offline tests for the auto-recovery (bin/recover.sh, lib/recovery.sh and the poller's gate).
# Each scenario runs the real scripts against a throwaway state/ in tests/out/recovery/<name>/,
# with gh, T3, the network and the clock stubbed (tests/recovery-stubs.sh). Nothing here touches
# GitHub, T3, the real state/ or the network.
set -euo pipefail

LOOP=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASE="$LOOP/tests/out/recovery"
mkdir -p "$BASE"
export AGENTLOOP_TEST_STUBS="$LOOP/tests/recovery-stubs.sh"
TID="mcp:t78"
pass=0
fail=0

ok() { echo "PASS $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: $2 (world: $W)"; fail=$((fail + 1)); }

# new_world <name>: #78 in flight on thread mcp:t78 (run r1), working, board In Progress.
new_world() {
  export AGENTLOOP_TEST_ROOT="$BASE/$1"
  if [[ -e "$AGENTLOOP_TEST_ROOT" ]]; then mv "$AGENTLOOP_TEST_ROOT" "$BASE/.old-$1-$(date +%s%N)"; fi
  W="$AGENTLOOP_TEST_ROOT/world"
  S="$AGENTLOOP_TEST_ROOT/state"
  mkdir -p "$W/labels" "$W/status" "$S/issues" "$S/history"
  echo 2026-12-23T18:00:00Z >"$W/now"
  echo 2026-12-23T17:04:00Z >"$W/boot"
  echo up >"$W/net"
  echo up >"$W/github"
  printf '%s\n' agent:in-progress effort:high claude:third >"$W/labels/78"
  echo "In Progress" >"$W/status/78"
  : >"$W/actions.log"
  jq -n --arg t "$TID" '{n:78, type:"Feature", thread_id:$t, branch:"feature/78-x", title:"Quotes", url:"u",
    started_at:"2026-12-23T17:22:00Z", effort:"high", attempt:1, account:"third", account_name:"Third",
    limited_since:null, limited_total_s:0}' >"$S/current.json"
  jq -n --arg t "$TID" '{n:78, type:"Feature", status:"working", step:"Building", thread_id:$t, branch:"feature/78-x",
    effort:"high", account:"third", account_name:"Third", comment_id:1, attempt:1, timeline:[]}' >"$S/issues/78.json"
  thread running r1
}
# thread <status> <run id> [parent]
thread() {
  jq -n --arg t "$TID" --arg s "$1" --arg r "run:$2" --arg p "${3:-}" \
    '{thread:{threadId:$t, title:"Feature #78: Quotes", status:$s, latestRunId:$r,
      parentThreadId:(if $p == "" then null else $p end)}, error:null}' >"$W/thread.json"
}
# failed <run id> <class> <code> <message> <failed at>
failed() {
  thread failed "$1"
  jq -n --arg r "run:$1" --arg c "$2" --arg code "$3" --arg m "$4" --arg at "$5" \
    '{source:"db", runId:$r, runStatus:"failed", runCompletedAt:$at, failureClass:(if $c == "" then null else $c end),
      failureCode:(if $code == "" then null else $code end), failureMessage:$m, retryable:null, failedAt:$at}' >"$W/failure.json"
  jq --arg m "$4" '.error = $m' "$W/thread.json" >"$W/t.tmp" && mv "$W/t.tmp" "$W/thread.json"
}
dns_fail() { failed "$1" provider_error api_error "API Error: Can't reach the API server — check your internet or DNS (EAI_AGAIN)" "$2"; }
at() { echo "$1" >"$W/now"; }
recover() { bash "$LOOP/bin/recover.sh" "$@" >>"$AGENTLOOP_TEST_ROOT/out.txt" 2>&1; }
poll() { bash "$LOOP/bin/poll-bugs.sh" >>"$AGENTLOOP_TEST_ROOT/out.txt" 2>&1 || true; }
sends() { grep -c '^SEND ' "$W/actions.log" || true; }
rec() { jq -r ".recovery${1} // empty" "$S/issues/78.json"; }
status() { cat "$W/status/78"; }
has_label() { grep -Fxq "$1" "$W/labels/78"; }
# expect <name> <condition text> <command...>
expect() {
  local name=$1 what=$2
  shift 2
  if "$@"; then ok "$name"; else bad "$name" "$what"; fi
}
eq() { [[ "$1" == "$2" ]] || { echo "    got '$1', wanted '$2'" >&2; return 1; }; }

# --- lib/t3-failure.mjs on a T3-shaped DB (the real #78 failure payload) ----------------------
DB="$BASE/t3.sqlite"
[[ -e "$DB" ]] && mv "$DB" "$BASE/.old-t3-$(date +%s%N).sqlite"
node --input-type=module - "$DB" <<'EOF'
import { DatabaseSync } from "node:sqlite";
const db = new DatabaseSync(process.argv[2]);
db.exec(`create table orchestration_v2_projection_runs (run_id text, thread_id text, ordinal int, status text, requested_at text, completed_at text);
create table orchestration_v2_projection_turn_items (thread_id text, run_id text, type text, status text, updated_at text, payload_json text);`);
db.prepare("insert into orchestration_v2_projection_runs values (?,?,?,?,?,?)").run("run:1", "mcp:t", 1, "failed", "2026-12-23T17:22:34Z", "2026-12-23T18:09:15.273Z");
db.prepare("insert into orchestration_v2_projection_turn_items values (?,?,?,?,?,?)").run("mcp:t", "run:1", "error", "failed", "2026-12-23T18:09:15.228Z",
  JSON.stringify({ completedAt: "2026-12-23T18:09:15.228Z", failure: { class: "provider_error", message: "API Error: Can't reach the API server — check your internet or DNS (EAI_AGAIN)", code: "api_error", retryable: null } }));
db.prepare("insert into orchestration_v2_projection_turn_items values (?,?,?,?,?,?)").run("mcp:t", "run:1", "error", "completed", "2026-12-23T18:05:00Z",
  JSON.stringify({ failure: { class: "transport_error", message: "Claude API unknown." } }));
EOF
got=$(node "$LOOP/lib/t3-failure.mjs" mcp:t "$DB")
expect t3-failure-reads-db "class, code, run and time from the DB" \
  eq "$(jq -c '[.runStatus, .failureClass, .failureCode, .failedAt, (.failureMessage | test("EAI_AGAIN"))]' <<<"$got")" \
  '["failed","provider_error","api_error","2026-12-23T18:09:15.228Z",true]'
expect t3-failure-no-db "no DB: source none" eq "$(node "$LOOP/lib/t3-failure.mjs" mcp:t /nonexistent/x.sqlite)" '{"source":"none"}'

# --- 1. DNS failure, then the network returns: resumed once, in the same thread ---------------
new_world dns-then-back
dns_fail r1 2026-12-23T18:09:15Z
echo "DNS can't resolve api.anthropic.com (router 192.168.0.1 answers)" >"$W/net"
at 2026-12-23T18:15:00Z; recover
expect dns-waiting-recorded "waiting, 0 attempts, no send" eq "$(rec .state)/$(rec .attempts)/$(sends)" "waiting/0/0"
expect dns-not-blocked "still In Progress, no agent:failed" eq "$(status)/$(has_label agent:failed && echo F || echo -)" "In Progress/-"
expect dns-comment-says-infra "status comment names the infra failure" grep -q '🔁 Interrupted by an infrastructure failure (network/DNS failure: EAI_AGAIN)' "$W/comment.md"
at 2026-12-23T18:25:00Z; recover
expect dns-down-no-send "network still down: nothing sent" eq "$(sends)/$(rec .attempts)" "0/0"
echo up >"$W/net"
at 2026-12-23T18:32:00Z; recover
expect dns-resumed-once "one message, to the same thread" eq "$(sends)/$(grep -c "^SEND $TID :: You were interrupted by an infrastructure failure" "$W/actions.log")" "1/1"
expect dns-resumed-state "resumed, attempt 1 recorded" eq "$(rec .state)/$(rec .attempts)" "resumed/1"
expect dns-comment-auto-resumed "comment: Auto-resumed ..., attempt 1 of 3" grep -q 'Auto-resumed after network/DNS failure: EAI_AGAIN, attempt 1 of 3' "$W/comment.md"
at 2026-12-23T18:37:00Z; recover; recover
expect dns-no-second-message "running: nothing more sent" eq "$(sends)" 1
expect dns-downtime-not-stale "outage time kept out of stale hours" eq "$(jq -r '.infra_down_s' "$S/current.json")" 1365
at 2026-12-23T19:03:00Z; recover
expect dns-count-reset "30 min healthy: retry count reset" eq "$(rec .state)" ""

# --- 2. A 6-hour outage uses no retries -------------------------------------------------------
new_world long-outage
dns_fail r1 2026-12-23T18:09:15Z
echo "the Claude API doesn't answer (HTTP none)" >"$W/net"
for t in 18:15 18:30 19:00 20:00 21:00 22:00 23:00; do at "2026-12-23T$t:00Z"; recover; done
at 2026-12-24T00:10:00Z; recover
expect outage-no-retries "6 h down: 0 attempts, 0 sends" eq "$(rec .attempts)/$(sends)/$(status)" "0/0/In Progress"
echo up >"$W/net"
at 2026-12-24T00:15:00Z; recover
expect outage-then-resume "back: resumed as attempt 1" eq "$(rec .attempts)/$(sends)" "1/1"

# --- 3. Three failed resumes: final Blocked, no fourth attempt; waits 5, 15, 30 min ------------
new_world three-fails
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:12:00Z; recover
expect backoff-5min "no resume before 5 min" eq "$(sends)" 0
at 2026-12-23T18:15:00Z; recover
expect attempt-1 "attempt 1 after 5 min" eq "$(sends)/$(rec .attempts)" "1/1"
dns_fail r2 2026-12-23T18:20:00Z
at 2026-12-23T18:30:00Z; recover
expect backoff-15min "attempt 2 waits 15 min" eq "$(sends)" 1
at 2026-12-23T18:36:00Z; recover
expect attempt-2 "attempt 2" eq "$(sends)/$(rec .attempts)" "2/2"
dns_fail r3 2026-12-23T18:40:00Z
at 2026-12-23T19:05:00Z; recover
expect backoff-30min "attempt 3 waits 30 min" eq "$(sends)" 2
at 2026-12-23T19:11:00Z; recover
expect attempt-3 "attempt 3" eq "$(sends)/$(rec .attempts)" "3/3"
dns_fail r4 2026-12-23T19:15:00Z
at 2026-12-23T19:20:00Z; recover
expect final-blocked "Blocked + agent:failed after the 3rd failed resume" \
  eq "$(status)/$(has_label agent:failed && echo F)/$(has_label agent:in-progress && echo P || echo -)" "Blocked/F/-"
expect final-reason "reason in the status comment" grep -q 'Auto-resumed 3 times and it failed again' "$W/comment.md"
expect final-slot-freed "current.json archived" test ! -e "$S/current.json"
for t in 19:30 20:30 23:00; do at "2026-12-23T$t:00Z"; recover; done
expect no-fourth "no fourth attempt" eq "$(sends)" 3

# --- 4. Reboot mid-run ------------------------------------------------------------------------
# a) T3 Code resumes the thread itself: no message from us, ever.
new_world reboot-t3-resumes
echo 2026-12-23T18:40:00Z >"$W/boot"
thread interrupted r1
jq -n '{source:"db", runId:"run:r1", runStatus:"interrupted", runRequestedAt:"2026-12-23T18:20:00Z", runCompletedAt:"2026-12-23T18:39:50Z"}' >"$W/failure.json"
at 2026-12-23T18:45:00Z; recover
expect reboot-waits-for-t3 "within 10 min of boot: nothing" eq "$(sends)/$(rec .state)" "0/"
thread running r2
at 2026-12-23T18:52:00Z; recover; at 2026-12-23T18:57:00Z; recover
expect reboot-no-double "T3 resumed it: no message" eq "$(sends)" 0
# b) T3 didn't resume it: one message after the boot wait.
new_world reboot-t3-missed
echo 2026-12-23T18:40:00Z >"$W/boot"
thread interrupted r1
jq -n '{source:"db", runId:"run:r1", runStatus:"interrupted", runRequestedAt:"2026-12-23T18:20:00Z", runCompletedAt:"2026-12-23T18:39:50Z"}' >"$W/failure.json"
at 2026-12-23T18:51:00Z; recover
expect reboot-resumed "cut off by the reboot: resumed once" eq "$(sends)/$(rec .kind)" "1/restart"
# c) A stop far from any restart is a person pressing Stop: never resumed (the poller fails it).
new_world manual-stop
thread interrupted r1
jq -n '{source:"db", runId:"run:r1", runStatus:"interrupted", runRequestedAt:"2026-12-23T17:30:00Z", runCompletedAt:"2026-12-23T17:50:00Z"}' >"$W/failure.json"
at 2026-12-23T18:20:00Z; recover
expect manual-stop-never "manual stop: no message, no recovery" eq "$(sends)/$(rec .state)" "0/"
poll
expect manual-stop-poller-final "the poller fails it as before" eq "$(status)" "Blocked"

# --- 5. Usage limit: not Blocked, no retry used, resumed after the reset ----------------------
new_world usage-limit
failed r1 usage_limit api_error_429 "Claude AI usage limit reached, resets in 2h" 2026-12-23T18:10:00Z
at 2026-12-23T18:15:00Z; recover
expect limit-paused "paused, In Progress, reset time shown" eq "$(status)/$(jq -r .status "$S/issues/78.json")" "In Progress/paused"
expect limit-reset-shown "comment shows the reset time" grep -q 'Paused: usage limit, resumes at 24 Dec 2026, 01:45 IST' "$W/comment.md"
at 2026-12-23T20:20:00Z; recover
expect limit-t3-first "within 10 min after the reset: T3's turn" eq "$(sends)" 0
at 2026-12-23T20:26:00Z; recover
expect limit-nudged "10 min after the reset: one nudge" eq "$(sends)/$(grep -c 'Your usage limit has reset' "$W/actions.log")" "1/1"
expect limit-no-retry-used "no recovery attempt counted" eq "$(rec .attempts)" ""
at 2026-12-23T20:31:00Z; recover
expect limit-nudge-once "no second nudge" eq "$(sends)" 1

# --- 6. Never resumed: test failure, merge conflict, sign-in, unknown error -------------------
for c in "tests:Tests failed: 3 failing in orders.test.ts" "merge:CONFLICT (content): merge conflict in src/app.tsx" \
  "auth:API Error: 401 OAuth token has expired. Please run /login" "billing:Your credit balance is too low" "unknown:Something odd happened"; do
  name=${c%%:*}
  new_world "never-$name"
  failed r1 provider_error api_error "${c#*:}" 2026-12-23T18:09:00Z
  at 2026-12-23T18:30:00Z; recover
  expect "never-resume-$name" "no message, no recovery record" eq "$(sends)/$(rec .state)" "0/"
done
poll
expect never-poller-final "the poller makes it final as before" eq "$(status)" "Blocked"

# --- 7. Poller and recovery at the same time: only one acts ----------------------------------
new_world lock-held
dns_fail r1 2026-12-23T18:09:15Z
mkdir "$S/run.lock"
at 2026-12-23T18:30:00Z; recover
expect lock-held-no-action "poller holds the lock: recovery does nothing" eq "$(sends)/$(rec .state)" "0/"
rmdir "$S/run.lock"
new_world race
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:30:00Z
STUB_SLEEP=1 recover & STUB_SLEEP=1 recover & STUB_SLEEP=1 poll & wait
expect race-one-acts "two recoveries and a poll at once: one message" eq "$(sends)" 1
expect race-poller-waited "the poller found the lock or the issue busy" grep -qE 'another poll run holds|busy with #78|waiting for automatic recovery' "$AGENTLOOP_TEST_ROOT/out.txt"

# --- 8. GitHub down while the Claude API is up ------------------------------------------------
new_world github-down
dns_fail r1 2026-12-23T18:09:15Z
echo down >"$W/github"
at 2026-12-23T18:30:00Z; recover
expect gh-down-no-resume "no resume, no retry used, comment saved for later" \
  eq "$(sends)/$(rec .attempts)/$(jq -r '.pending_sync // false' "$S/issues/78.json")" "0/0/true"
echo up >"$W/github"
at 2026-12-23T18:35:00Z; recover
expect gh-back-resumes "GitHub back: resumed and comment updated" eq "$(sends)/$(jq -r '.pending_sync // false' "$S/issues/78.json")" "1/false"
# The final Blocked while GitHub is down is saved and applied later; the slot stays held.
new_world github-down-final
jq '.recovery = {state:"resumed", attempts:3, failed_run:"run:r3", last_resume_at:"2026-12-23T19:00:00Z", last_resume_run:"run:r4"}' \
  "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
dns_fail r4 2026-12-23T19:15:00Z
echo down >"$W/github"
at 2026-12-23T19:20:00Z; recover
expect gh-down-final-saved "Blocked saved, slot held" eq "$(rec .pending_board)/$(test -e "$S/current.json" && echo held)/$(status)" "fail/held/In Progress"
echo up >"$W/github"
at 2026-12-23T19:25:00Z; recover
expect gh-down-final-applied "applied once GitHub answers" eq "$(status)/$(test -e "$S/current.json" && echo held || echo freed)" "Blocked/freed"

# Resumed by hand before GitHub came back: the saved Blocked is dropped, the board stays In Progress.
new_world github-down-final-hand
jq '.recovery = {state:"resumed", attempts:3, failed_run:"run:r3", last_resume_at:"2026-12-23T19:00:00Z", last_resume_run:"run:r4"}' \
  "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
dns_fail r4 2026-12-23T19:15:00Z
echo down >"$W/github"
at 2026-12-23T19:20:00Z; recover
thread running r5
echo up >"$W/github"
at 2026-12-23T19:25:00Z; recover
expect gh-down-final-then-hand "running again: not Blocked, slot held" \
  eq "$(status)/$(test -e "$S/current.json" && echo held)/$(rec .pending_board)/$(rec .state)" "In Progress/held//resumed"

# --- 9. The retry count survives a reboot -----------------------------------------------------
new_world count-survives
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:15:00Z; recover
dns_fail r2 2026-12-23T18:20:00Z
echo 2026-12-23T18:25:00Z >"$W/boot"
at 2026-12-23T18:40:00Z; recover
expect count-after-reboot "attempt 2 after the reboot, not 1 again" eq "$(rec .attempts)/$(sends)" "2/2"

# --- 10. Hand resumes and the board --------------------------------------------------------------
# a) Waiting for recovery, then resumed by hand: board fixed, nothing sent.
new_world hand-while-waiting
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:12:00Z; recover
thread running r2
at 2026-12-23T18:20:00Z; recover
expect hand-waiting-fixed "resumed by hand: In Progress, no send, not counted" eq "$(status)/$(sends)/$(rec .state)/$(rec .attempts)" "In Progress/0/resumed/0"
# b) Already Blocked by the old loop (like #78 on 23 Dec), then resumed by hand.
new_world hand-after-blocked
mv "$S/current.json" "$S/history/78-20261223T190048Z.json"
jq '.status = "failed" | .reason = "Thread errored" | .attempts = [{attempt:1, thread_id:"mcp:t78", t:"2026-12-23T19:00:39Z", kind:"final", reason:"Thread errored"}]' \
  "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
printf '%s\n' effort:high claude:third agent:failed >"$W/labels/78"; echo Blocked >"$W/status/78"
echo "$TID" >"$W/active"
jq -n '{source:"db", runId:"run:r2", runStatus:"running", runRequestedAt:"2026-12-24T01:22:16Z"}' >"$W/failure.json"
thread running r2
at 2026-12-24T01:30:00Z; recover
expect hand-blocked-fixed "Blocked -> In Progress, labels swapped, slot restored" \
  eq "$(status)/$(has_label agent:in-progress && echo P)/$(has_label agent:failed && echo F || echo -)/$(jq -r .n "$S/current.json")/$(sends)" "In Progress/P/-/78/0"
expect hand-blocked-attempt-moved "the infra failure no longer counts as an attempt" eq "$(jq '.attempts | length' "$S/issues/78.json")" 0

# --- 11. Never a subagent thread (T3 #62138) --------------------------------------------------
new_world subagent
dns_fail r1 2026-12-23T18:09:15Z
jq '.thread.parentThreadId = "mcp:other"' "$W/thread.json" >"$W/t" && mv "$W/t" "$W/thread.json"
at 2026-12-23T18:30:00Z; recover
expect subagent-never "child thread: nothing sent" eq "$(sends)" 0

# --- 12. Off switch and dry run ---------------------------------------------------------------
new_world off-switch
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:30:00Z
STUB_RECOVERY_ENABLED=0 recover; STUB_RECOVERY_ENABLED=0 poll
expect off-switch-old-behaviour "off: no recovery, Blocked as before" eq "$(sends)/$(status)" "0/Blocked"
new_world dry-run
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:30:00Z; recover --dry-run
expect dry-run-changes-nothing "dry run: no send, real state untouched" eq "$(sends)/$(rec .state)/$(status)" "0//In Progress"
expect dry-run-says "dry run prints the decision" grep -q 'would record the attempt' "$AGENTLOOP_TEST_ROOT/out.txt"

# --- 13. Nothing to recover: no actions, no log lines -----------------------------------------
new_world idle
mv "$S/current.json" "$S/history/78-done.json"
at 2026-12-23T18:30:00Z; recover
expect idle-quiet "nothing to recover: no actions, nothing logged" \
  eq "$(wc -l <"$W/actions.log")/$(cat "$AGENTLOOP_TEST_ROOT"/logs/*.log 2>/dev/null | wc -l)" "0/0"

# --- 14. Review findings -----------------------------------------------------------------------
# H1: the agent called fail but its turn is still running (or it is the loop's STOP turn): not a hand resume.
new_world agent-fail-turn
mv "$S/current.json" "$S/history/78-20261223T190000Z.json"
jq '.status = "failed" | .reason = "Tests failed" | .attempts = [{attempt:1, thread_id:"mcp:t78", t:"2026-12-23T19:00:00Z", kind:"final", reason:"Tests failed"}]' \
  "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
printf '%s\n' effort:high agent:failed >"$W/labels/78"; echo Blocked >"$W/status/78"
echo "$TID" >"$W/active"
jq -n '{source:"db", runId:"run:r1", runStatus:"running", runRequestedAt:"2026-12-23T17:22:00Z"}' >"$W/failure.json"
at 2026-12-23T19:03:00Z; recover
expect agent-fail-not-undone "fail during a running turn stays Blocked" eq "$(status)/$(jq -r .reason "$S/issues/78.json")" "Blocked/Tests failed"
jq '.stop_sent_at = "2026-12-23T19:00:05Z"' "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
jq -n '{source:"db", runId:"run:r2", runStatus:"running", runRequestedAt:"2026-12-23T19:00:06Z"}' >"$W/failure.json"
at 2026-12-23T19:05:00Z; recover
expect stop-turn-not-undone "the loop's STOP turn is not a hand resume" eq "$(status)" "Blocked"
# H2: a new pickup starts with no recovery record.
new_world pickup-clears
jq '.recovery = {state:"exhausted", attempts:3} | .pending_sync = true' "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
bash "$LOOP/bin/agentctl.sh" pickup 78 mcp:t79 feature/78-x - high >>"$AGENTLOOP_TEST_ROOT/out.txt" 2>&1
expect pickup-clears-recovery "pickup drops .recovery and .pending_sync" eq "$(jq -c '[.recovery, .pending_sync]' "$S/issues/78.json")" "[null,null]"
# M2: Stop pressed after a T3 restart (the run started after it): never resumed.
new_world stop-after-restart
echo 2026-12-23T18:00:00Z >"$W/t3start"
thread interrupted r2
jq -n '{source:"db", runId:"run:r2", runStatus:"interrupted", runRequestedAt:"2026-12-23T18:02:00Z", runCompletedAt:"2026-12-23T18:08:00Z"}' >"$W/failure.json"
at 2026-12-23T18:30:00Z; recover
expect stop-after-restart-never "Stop after a restart: no resume" eq "$(sends)/$(rec .state)" "0/"
# M3: T3 restarted 5 min ago: its own restart recovery goes first.
new_world t3-restart-wait
echo 2026-12-23T18:25:00Z >"$W/t3start"
thread interrupted r1
jq -n '{source:"db", runId:"run:r1", runStatus:"interrupted", runRequestedAt:"2026-12-23T18:00:00Z", runCompletedAt:"2026-12-23T18:25:30Z"}' >"$W/failure.json"
at 2026-12-23T18:30:00Z; recover
expect t3-restart-waits "within 10 min of a T3 restart: nothing" eq "$(sends)" 0
at 2026-12-23T18:36:00Z; recover
expect t3-restart-resumed "after the wait: resumed once" eq "$(sends)/$(rec .kind)" "1/restart"
# M4: the resumed run dies within 10 min while the network is down again: the try is refunded.
new_world flaky-refund
dns_fail r1 2026-12-23T18:09:15Z
at 2026-12-23T18:15:00Z; recover
dns_fail r2 2026-12-23T18:17:00Z
echo "DNS can't resolve api.anthropic.com" >"$W/net"
at 2026-12-23T18:20:00Z; recover
expect flaky-refunded "attempt refunded" eq "$(rec .attempts)" 0
# H3: agentctl recorded the fail but GitHub dropped before the board: finished on a later run.
new_world half-fail
jq '.status = "failed" | .recovery = {state:"exhausted", attempts:3, failed_run:"run:r4", pending_board:"fail", final_reason:"Infrastructure failure: x"}' \
  "$S/issues/78.json" >"$S/x" && mv "$S/x" "$S/issues/78.json"
dns_fail r4 2026-12-23T19:15:00Z
at 2026-12-23T19:30:00Z; recover
expect half-fail-finished "Blocked and slot freed" eq "$(status)/$(test -e "$S/current.json" && echo held || echo freed)" "Blocked/freed"
# M6: a run.lock left by a power cut (older than the boot) doesn't block forever.
new_world stale-lock
dns_fail r1 2026-12-23T18:09:15Z
mkdir "$S/run.lock"; touch -d 2026-12-23T17:00:00Z "$S/run.lock"
at 2026-12-23T18:30:00Z; recover
expect stale-lock-cleared "stale lock removed, recovery ran" eq "$(sends)" 1
# L2: a deterministic request error is never resumed.
new_world request-error
failed r1 provider_error api_error 'API Error: 400 {"type":"invalid_request_error","message":"prompt is too long: 500000 tokens"}' 2026-12-23T18:09:00Z
at 2026-12-23T18:30:00Z; recover
expect request-error-never "400 invalid_request: no resume" eq "$(sends)/$(rec .state)" "0/"

echo
echo "recovery: passed $pass, failed $fail"
[[ $fail == 0 ]]
