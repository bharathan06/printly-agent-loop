#!/bin/bash
# Offline tests for bin/poll-bugs.sh: builds fixtures in tests/fixtures/, runs
# `poll-bugs.sh --dry-run --fixture <json>` for each and checks the decisions it prints.
# Nothing here touches GitHub, T3 or the real state/ (dry runs use state/dry-run-fixture/).
set -euo pipefail

LOOP=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIX="$LOOP/tests/fixtures"
OUT="$LOOP/tests/out"
mkdir -p "$FIX" "$OUT"
POLL="$LOOP/bin/poll-bugs.sh"

CONFIG='{"GH_USER":"tester","PROJECT_NUMBER":"7","STATUS_TODO":"Todo","STATUS_IN_PROGRESS":"In Progress","STATUS_DONE":"Done","STATUS_FAILED":"Blocked"}'
NOW="2026-12-04T10:00:00Z"

# item <id> <number> <title> <status> <type> <state> <createdAt> [labels csv] [repo]
item() {
  jq -nc --arg id "$1" --argjson n "$2" --arg title "$3" --arg status "$4" --arg type "$5" \
    --arg state "$6" --arg created "$7" --arg labels "${8:-}" --arg repo "${9:-tester/printly-admin-web}" '
    {id:$id, fieldValueByName:(if $status == "" then null else {name:$status} end),
     content:{__typename:"Issue", number:$n, title:$title,
       url:("https://github.com/" + $repo + "/issues/" + ($n|tostring)), state:$state, createdAt:$created,
       issueType:(if $type == "" then null else {name:$type} end),
       repository:{nameWithOwner:$repo},
       labels:{nodes:($labels | split(",") | map(select(. != "")) | map({name:.}))}}}'
}

ELIGIBLE_OLD=$(item I1 12 "Login button doesn't work on iOS Safari — after update!!" Todo Bug OPEN 2026-11-01T00:00:00Z effort:high)
ELIGIBLE_NEW=$(item I2 15 "Order total shows NaN" Todo Bug OPEN 2026-11-20T00:00:00Z effort:high)
NOISE=$(jq -sc . <<EOF
$(item I3 3 "Feature in Backlog" Backlog Feature OPEN 2026-10-01T00:00:00Z)
$(item I4 4 "Bug in Backlog" Backlog Bug OPEN 2026-10-01T00:00:00Z)
$(item I5 5 "Closed bug" Todo Bug CLOSED 2026-10-01T00:00:00Z)
$(item I6 6 "Bug already in progress" Todo Bug OPEN 2026-10-01T00:00:00Z agent:in-progress)
$(item I7 7 "Bug in the api repo" Todo Bug OPEN 2026-10-01T00:00:00Z "" tester/printly-admin-api)
$(item I8 8 "Bug with no status" "" Bug OPEN 2026-10-01T00:00:00Z)
$(item I9 9 "Untyped issue in Todo" Todo "" OPEN 2026-10-01T00:00:00Z)
{"id":"I10","fieldValueByName":{"name":"Todo"},"content":{"__typename":"DraftIssue"}}
{"id":"I11","fieldValueByName":{"name":"Todo"},"content":null}
EOF
)
ALL_ITEMS=$(jq -c --argjson a "$ELIGIBLE_NEW" --argjson b "$ELIGIBLE_OLD" '. + [$a, $b]' <<<"$NOISE")

CURRENT='{"n":12,"thread_id":"mcp:thread-12","branch":"bugfix/12-login-button-doesn-t-work","started_at":"2026-12-04T08:00:00Z","limited_since":null,"limited_total_s":0}'

thread() { # thread <status> [error]
  jq -nc --arg s "$1" --arg e "${2:-}" '{thread:{threadId:"mcp:thread-12", status:$s, title:"Bug #12: Login"},
    messages:[], error:(if $e == "" then null else $e end)}'
}

fixture() { # fixture <name> <jq object merged into the base>
  jq -n --argjson config "$CONFIG" --arg now "$NOW" --argjson extra "$2" \
    '({config:$config, now:$now, project_items:[], labels:{}, dirty:[]} + $extra) | .config = ($config + ($extra.config // {}))' >"$FIX/$1.json"
}

pass=0
fail=0
CTL_ARGS=()
# check <name> <expected exit> <grep -E pattern>...
check() {
  local name=$1 want_exit=$2
  shift 2
  local got_exit=0
  if [[ ${#CTL_ARGS[@]} -gt 0 ]]; then
    DRY_RUN=1 AGENTLOOP_FIXTURE="$FIX/$name.json" DRY_SANDBOX="$LOOP/state/dry-run-fixture" \
      "$LOOP/bin/agentctl.sh" "${CTL_ARGS[@]}" >"$OUT/$name.out" 2>&1 || got_exit=$?
  else
    DRY_SANDBOX="$LOOP/state/dry-run-fixture" "$POLL" --dry-run --fixture "$FIX/$name.json" >"$OUT/$name.out" 2>&1 || got_exit=$?
  fi
  local ok=1
  [[ $got_exit == "$want_exit" ]] || { echo "  exit $got_exit, wanted $want_exit"; ok=0; }
  local pat
  for pat in "$@"; do
    if [[ $pat == !* ]]; then
      grep -Eq -- "${pat:1}" "$OUT/$name.out" && { echo "  unexpected: ${pat:1}"; ok=0; }
    else
      grep -Eq -- "$pat" "$OUT/$name.out" || { echo "  missing: $pat"; ok=0; }
    fi
  done
  if [[ $ok == 1 ]]; then
    echo "PASS $name"
    pass=$((pass + 1))
  else
    echo "FAIL $name (output: $OUT/$name.out)"
    fail=$((fail + 1))
  fi
}

# --- pick logic, slug and branch naming --------------------------------------------------------
fixture pick-oldest "$(jq -nc --argjson i "$ALL_ITEMS" '{project_items:$i}')"
check pick-oldest 0 \
  "picked #12 \"Login button doesn't work on iOS Safari — after update!!\" -> branch bugfix/12-login-button-doesn-t-work$" \
  'would start thread "Bug #12: Login' \
  '--provider claudeAgent --model claude-opus-5-5 --json --option effort=high --title' \
  'effort high for #12 \(label effort:high, set by a human\)' \
  '^#12 "Login button doesn.t work on iOS Safari — after update!!" \(https://github.com/tester/printly-admin-web/issues/12\), repo tester/printly-admin-web\.$' \
  'use the SAME branch bugfix/12-login-button-doesn-t-work' 'create it from origin/develop' \
  'This is attempt 1 on this issue\. Your thinking effort is high\.$' 'None recorded: this is the first loop attempt' \
  "^Your effort level is fixed by the issue's effort:\\* label, set by a human\. Never change it, never ask for a different one, never switch mid-thread\.$" \
  'would write current.json, .*\(picked up · effort: high\)' 'would then check that thread really runs at effort high' \
  'agentctl.sh promote 12' '!Never open a PR to main' '!escalate' \
  '^@Bharathan06 this needs an action from you\. The agent can.t do it\.$' 'agentctl.sh handoff 12 ' \
  '!\{\{[A-Z_]+\}\}' '!picked #15' '!#15 "' '!picked #(3|4|5|6|7|8|9) '

fixture nothing-to-do "$(jq -nc --argjson i "$NOISE" '{project_items:$i}')"
check nothing-to-do 0 'DECISION: nothing to do' '!picked'

fixture slug-long "$(jq -nc --argjson i "[$(item I1 42 'Supercalifragilisticexpialidocious-and-even-longer-word in header' Todo Bug OPEN 2026-11-01T00:00:00Z effort:medium)]" '{project_items:$i}')"
check slug-long 0 'branch bugfix/42-supercalifragilisticexpialidocious-and-e$'

fixture slug-symbols "$(jq -nc --argjson i "[$(item I1 43 '!!! ??? ***' Todo Bug OPEN 2026-11-01T00:00:00Z effort:medium)]" '{project_items:$i}')"
check slug-symbols 0 'branch bugfix/43-issue$'

fixture slug-five-words "$(jq -nc --argjson i "[$(item I1 44 'Fix: The  Orders   page  crashes when the filter is empty' Todo Bug OPEN 2026-11-01T00:00:00Z effort:medium)]" '{project_items:$i}')"
check slug-five-words 0 'branch bugfix/44-fix-the-orders-page-crashes$'

fixture retry "$(jq -nc --argjson i "[$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z agent:failed,effort:high)]" '{project_items:$i}')"
check retry 0 'picked #12 .* \(retry\)'

# --- repo readiness ---------------------------------------------------------------------------
fixture dirty-repo "$(jq -nc --argjson i "$ALL_ITEMS" '{project_items:$i, dirty:["printly-admin-api"]}')"
check dirty-repo 0 'printly-admin-api has uncommitted changes; leaving #12 in Todo' '!would start'

# --- preflight -------------------------------------------------------------------------------
fixture t3-down "$(jq -nc --argjson i "$ALL_ITEMS" '{project_items:$i, t3_list_ok:false}')"
check t3-down 1 'preflight: T3 server not reachable' '!picked'

# --- one-at-a-time gate -------------------------------------------------------------------------
fixture busy "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" --argjson i "$ALL_ITEMS" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}}')"
check busy 0 'busy with #12 \(thread mcp:thread-12 running, active 120 min\)' '!picked' '!would start'

fixture lingering-thread "$(jq -nc --argjson i "$ALL_ITEMS" '{project_items:$i, active_loop_threads:["mcp:old-thread"]}')"
check lingering-thread 0 'loop thread\(s\) still running \(mcp:old-thread\); not picking' '!picked'

fixture stale "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" --argjson i "$ALL_ITEMS" \
  '{current:($c | .started_at = "2026-12-04T03:00:00Z"), thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}}')"
check stale 0 'fail #12 \(final\): thread mcp:thread-12 ended/stalled' 'Could not complete' \
  'Attempt ran over 6 active hours without finishing \(thread mcp:thread-12\)' 'would move #12 .* -> .Blocked.' \
  'would add label agent:failed' 'would remove label agent:in-progress' "not picking this run" '!would start' \
  "would send STOP to thread mcp:thread-12 for #12: STOP: issue #12 was marked failed by the loop. Don.t commit, push, open or merge any PRs. Check out develop in both repos and end."

# 7h since start, but 3h of it Limited: only 4h active, so still busy.
fixture stale-minus-limited "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" \
  '{current:($c | .started_at = "2026-12-04T03:00:00Z" | .limited_total_s = 10800), thread:$t, labels:{"12":["agent:in-progress"]}}')"
check stale-minus-limited 0 'busy with #12 .*active 240 min' '!fail #12'

LIMIT_ERR='Claude usage limit reached. This turn is paused until the 5-hour limit resets in 2h 13m.'
fixture limited-first "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread failed "$LIMIT_ERR")" --argjson i "$ALL_ITEMS" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}}')"
check limited-first 0 '#12 is Limited \(usage limit\); resets at 2026-12-04T12:13:00.000Z \(text\)' \
  'Paused: usage limit, resumes at 04 Dec 2026, 17:43 IST' 'DECISION: paused #12' \
  '!would resume' '!fail #12' '!picked' '!set_status'

# Already announced, reset passed 20 min ago and still Limited: resume via thread send, once.
fixture limited-past-reset "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread failed "$LIMIT_ERR")" \
  '{current:($c | .limited_since = "2026-12-04T07:27:00Z" | .paused_for = "2026-12-04T09:40:00.000Z" | .pause_open = true),
    now:"2026-12-04T10:00:00Z", thread:$t, labels:{"12":["agent:in-progress"]}}')"
check limited-past-reset 0 'would resume thread mcp:thread-12 with: Your usage limit has reset. Continue issue #12 exactly where you left off, following your original instructions.' \
  'DECISION: paused #12' '!is Limited \(usage limit\)' '!fail #12'

# Limited but reset still ahead: no new announcement, no resume.
fixture limited-waiting "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread failed "$LIMIT_ERR")" \
  '{current:($c | .limited_since = "2026-12-04T09:30:00Z" | .paused_for = "2026-12-04T11:43:00.000Z" | .pause_open = true),
    thread:$t, labels:{"12":["agent:in-progress"]}}')"
check limited-waiting 0 'DECISION: paused #12' '!would resume' '!is Limited \(usage limit\)'

# Back to running after a pause: Limited span closed and announced as resumed.
fixture resumed-after-limit "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" \
  '{current:($c | .started_at = "2026-12-04T02:00:00Z" | .limited_since = "2026-12-04T05:00:00Z" | .paused_for = "x" | .pause_open = true),
    thread:$t, labels:{"12":["agent:in-progress"]}}')"
check resumed-after-limit 0 'resumed: Resumed after usage-limit reset' 'busy with #12 .*active 180 min' '!fail #12'

# With auto-recovery off (RECOVERY_ENABLED=0), an infrastructure error is final at once, as before.
fixture errored "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread failed 'Provider crashed: ECONNRESET')" --argjson i "[$ELIGIBLE_NEW]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, config:{RECOVERY_ENABLED:"0"}}')"
check errored 0 '!send STOP' 'fail #12 \(final\): thread mcp:thread-12 ended/stalled' 'Thread errored: Provider crashed' 'archived' 'picked #15 "Order total shows NaN" -> branch bugfix/15-order-total-shows-nan$'

fixture ended-in-progress "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread completed)" \
  '{current:$c, thread:$t, labels:{"12":["agent:in-progress"]}}')"
check ended-in-progress 0 '!send STOP' 'fail #12 \(final\): thread mcp:thread-12 ended/stalled' 'DECISION: nothing to do'

fixture ended-finalised "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread completed)" '{current:$c, thread:$t, labels:{"12":[]}}')"
check ended-finalised 0 'already finalised; clearing current' '!fail #12' 'DECISION: nothing to do'

# --- effort: ONLY the effort:<level> label --------------------------------------------------------
ONE_BUG=$(item I1 12 "Login broken" Todo Bug OPEN 2026-11-01T00:00:00Z effort:high)
for lvl in low medium high xhigh max; do
  fixture "effort-$lvl" "$(jq -nc --argjson i "[$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z "effort:$lvl")]" '{project_items:$i}')"
  check "effort-$lvl" 0 "effort $lvl for #12 \\(label effort:$lvl, set by a human\\)" "--option effort=$lvl --title" \
    "Your thinking effort is $lvl\\." "\\(picked up · effort: $lvl\\)" '!triage'
done

# No effort label, several, or an unknown level: no thread (and no triage call), agent:failed,
# Blocked, and the status comment says what to do.
NOT_STARTED='^\*\*Status:\*\* ❌ Not started: add exactly one effort label \(effort:low / medium / high / xhigh / max\), remove agent:failed, move back to Todo\.$'
for c in "none||none" "several|effort:high,effort:max|effort:high, effort:max" "unknown|effort:turbo|effort:turbo" "case|Effort:High|none"; do
  IFS='|' read -r name labels found <<<"$c"
  fixture "effort-$name" "$(jq -nc --argjson i "[$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z "$labels")]" \
    '{project_items:$i, triage:{spec_sufficient:true, missing:[]}}')"
  check "effort-$name" 0 "not starting #12: effort labels found: $found \\(needs exactly one of: effort:low effort:medium effort:high effort:xhigh effort:max\\)" \
    "$NOT_STARTED" "would move #12 .* -> .Blocked." 'would add label agent:failed to #12' 'Not started: needs exactly one effort label' \
    "#12 not started: effort labels found: $found" 'queue: #12 left Todo$' '!would start' '!--option effort' '!picked up'
done

# A Feature without an effort label is stopped before the spec check (no model call at all).
fixture effort-feature-none "$(jq -nc --argjson i "[$(item I20 20 'Add notes' Todo Feature OPEN 2026-11-25T00:00:00Z)]" \
  '{project_items:$i, triage:{spec_sufficient:false, missing:["x"]}}')"
check effort-feature-none 0 'not starting #20: effort labels found: none' "$NOT_STARTED" '^### 🤖 Macserver: feature agent$' \
  '!spec for #20' '!Spec needed' '!would start'

# --- no automatic retries: every failure is final, the effort is never changed ---------------------
# @SANDBOX@ is replaced with the dry-run sandbox when the fixture seeds state (keeps fixtures path-free).
SANDBOX_ISSUES="@SANDBOX@/issues"
BUSY_12=$(item I1 12 "Login broken" "In Progress" Bug OPEN 2026-11-01T00:00:00Z agent:in-progress,effort:high)
CUR_HIGH=$(jq -c '. + {title:"Login broken", url:"https://github.com/tester/printly-admin-web/issues/12", effort:"high", attempt:1}' <<<"$CURRENT")
STATE_HIGH='{"n":12,"timeline":[],"status":"working","thread_id":"mcp:thread-12","branch":"bugfix/12-login-button-doesn-t-work","effort":"high","attempt":1}'

# Ran over STALE_HOURS: Blocked + agent:failed, the thread is told to stop, nothing is retried.
fixture stale-final "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread running)" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12]" \
  '{current:($c | .started_at = "2026-12-04T03:00:00Z"), thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}}')"
check stale-final 0 'fail #12 \(final\)' 'Effort high: Could not complete: Attempt ran over 6 active hours' \
  "would move #12 .* -> .Blocked." 'would add label agent:failed' 'would send STOP to thread mcp:thread-12' \
  'not picking this run' '!escalat' '!Retrying' '!xhigh' '!would start'

# Ended without calling complete/fail: a process glitch, final.
fixture ended-glitch "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread completed)" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}}')"
check ended-glitch 0 'fail #12 \(final\)' "would move #12 .* -> .Blocked." '!escalating' '!retrying #12'

# A thread still sending the old `fail ... escalate`: treated as final, never a higher level.
fixture fail-escalate-arg "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}}')"
CTL_ARGS=(fail 12 "review gate rejected 3 times" escalate)
check fail-escalate-arg 0 "'escalate' is treated as final" 'Effort high: Could not complete: review gate rejected 3 times' \
  "would move #12 .* -> .Blocked." 'would add label agent:failed' 'current.json for #12 archived' '!escalating to' '!xhigh'
CTL_ARGS=(fail 12 "again")
check fail-escalate-arg 0 'would move #12' '!escalat'
CTL_ARGS=()

# A human re-queued a failed issue (agent:failed, a new effort label): the label's level, and the
# earlier attempt's notes.
fixture retry-with-notes "$(jq -nc --argjson s "$STATE_HIGH" --arg dir "$SANDBOX_ISSUES" \
  --argjson i "[$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z agent:failed,effort:xhigh)]" '
  {project_items:$i,
   issue_state:{"12":($s | .status = "failed"
     | .attempts = [{attempt:1, effort:"high", thread_id:"mcp:thread-12", t:"2026-12-04T09:00:00Z",
         kind:"final", reason:"review gate rejected 3 times", notes:($dir + "/12-attempt1-notes.md")}])},
   issue_notes:{"12-attempt1-notes.md":"Suspect: cache key ignores locale. Reviewer: fix only hides the NaN."}}')"
check retry-with-notes 0 'picked #12 .* \(retry\)' 'effort xhigh for #12 \(label effort:xhigh' '--option effort=xhigh --title' \
  'This is attempt 2 on this issue\. Your thinking effort is xhigh\.' \
  'Suspect: cache key ignores locale. Reviewer: fix only hides the NaN.' \
  'treat every earlier finding.*|Treat every earlier finding'

# Outage / system error with auto-recovery off: final at once.
fixture outage-final "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed 'Provider crashed: ECONNRESET')" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"0"}}')"
check outage-final 0 'fail #12 \(final\)' "would move #12 .* -> .Blocked." '!retrying #12' '!escalating'

# Auto-recovery on: a network or DNS error keeps its slot and waits for bin/recover.sh; nothing is
# picked, nothing goes to Blocked.
fixture outage-recovering "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed "API Error: Can't reach the API server — check your internet or DNS (EAI_AGAIN)")" --argjson s "$STATE_HIGH" --argjson i "[$ELIGIBLE_NEW]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"1"}}')"
check outage-recovering 0 '#12 is waiting for automatic recovery: network/DNS failure: EAI_AGAIN' \
  'Interrupted by an infrastructure failure \(network/DNS failure: EAI_AGAIN\)' '!fail #12' '!Blocked' '!picked #15' '!would send'
fixture api-529-recovering "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed 'API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}')" --argjson s "$STATE_HIGH" \
  '{current:$c, thread:$t, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"1"}}')"
check api-529-recovering 0 '#12 is waiting for automatic recovery: Claude API temporary error' '!fail #12'
# Not an infrastructure error (or not sure): final, exactly as before.
fixture unknown-error-final "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed 'Tool execution exploded')" --argjson s "$STATE_HIGH" \
  '{current:$c, thread:$t, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"1"}}')"
check unknown-error-final 0 'fail #12 \(final\)' 'not recoverable \(unrecognised error' '!waiting for automatic recovery'
fixture auth-error-final "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed 'API Error: 401 OAuth token has expired')" --argjson s "$STATE_HIGH" \
  '{current:$c, thread:$t, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"1"}}')"
check auth-error-final 0 'fail #12 \(final\)' 'sign-in or billing error' '!waiting for automatic recovery'
fixture interrupted-final "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread interrupted)" --argjson s "$STATE_HIGH" \
  '{current:$c, thread:$t, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, config:{RECOVERY_ENABLED:"1"}}')"
check interrupted-final 0 'fail #12 \(final\)' 'Thread was interrupted' '!waiting for automatic recovery'
# Already waiting for recovery: the poller holds the slot and doesn't pick.
fixture recovery-holds-slot "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread failed "API Error: Can't reach the API server (EAI_AGAIN)")" --argjson s "$STATE_HIGH" --argjson i "[$ELIGIBLE_NEW]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}, config:{RECOVERY_ENABLED:"1"},
    issue_state:{"12":($s | .status = "recovering" | .recovery = {state:"waiting", attempts:1, failed_run:"unknown", reason:"network/DNS failure: EAI_AGAIN", next_at:"2026-12-04T10:15:00Z"})}}')"
check recovery-holds-slot 0 '#12 is waiting for automatic recovery' '!picked #15' '!Interrupted by an infrastructure failure' '!fail #12'

# --- owner-action hand-off ----------------------------------------------------------------------
BODY="$FIX/handoff-body.md"
cat >"$BODY" <<'EOF'
@Bharathan06 this needs an action from you. The agent can't do it.

**Why:** The phone installs from http://localhost:5173 (Makefile:27), which Google can't reach.
**Follow-up from:** #12 (closed) · PRs: none: no code change needed

### Steps
1. **Where:** Android phone → Chrome → <your value: the Render URL, Render dashboard → printly-admin-web → URL>
   **Do:** Menu ⋮ → Install app
   - Key: none
   - Value: none
   - Applies to: the phone
   - Then: wait for the install notification

### How to check it worked
- chrome://webapks lists Printly Admin

### If something goes wrong
- Remove the icon and install again

### Done when
- [ ] Installed from the Render URL
- [ ] chrome://webapks lists Printly Admin

When finished, close this issue. If the original problem still happens, move #12 back to Todo.
EOF
TITLE_A="[Owner action] Install from the deployed address, for #12"
TASK_ITEM=$(item I101 101 "$TITLE_A" "" Task OPEN 2026-12-04T10:00:00Z owner-action)
TASK_ITEM40=$(item I40 40 "$TITLE_A" Todo Task OPEN 2026-12-04T09:00:00Z owner-action)
TASK40_BODY=$(cat "$BODY")

# Case A: the whole fix is an owner action. No PR, task created and put on the board as Todo, the
# bug closed as completed and Done, no escalation and no failure.
fixture handoff-a "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$BODY")
check handoff-a 0 'would create owner-action task "\[Owner action\] Install from the deployed address, for #12" assigned to Bharathan06, label owner-action' \
  'would set issue type Task on #101' 'would add #101 to project' "would move #101 .* -> .Todo." \
  '^\*\*Status:\*\* ➡️ Handed off: needs owner action\. See #101$' \
  '^\| Owner action \| #101 \[Owner action\] Install from the deployed address, for #12 \|$' \
  "would move #12 .* -> .Done." 'would close #12 as completed' 'would remove label agent:in-progress from #12' \
  'current.json for #12 archived' '#12 handed off to the owner: #101$' \
  '!escalat' '!agent:failed' '!Blocked' '!would update owner-action task'

# The fix needs action outside the repos (the old "fail final" path): with higher effort levels
# still left, the thread hands off instead of failing. A Task issue is created and the bug is closed
# as completed (Done), never Blocked or escalated.
EXT_BODY="$FIX/external-action-body.md"
cat >"$EXT_BODY" <<'EOF'
@Bharathan06 this needs an action from you. The agent can't do it.

**Why:** The phone installs from http://localhost:5173 over adb reverse (Makefile:27), a non-public origin, so Chrome can't mint a WebAPK and adds a badged shortcut. DECISIONS.md:17 plans a Render static site.
**Follow-up from:** #12 (closed) · PRs: none: no code change needed

### Steps
1. **Where:** Render dashboard → New → Static Site → printly-admin-web ([docs](https://render.com/docs/static-sites))
   **Do:** Create the static site from the `main` branch
   - Key: Publish directory
   - Value: `dist`
   - Applies to: printly-admin-web
   - Then: wait for the first deploy to finish (a few minutes)
2. **Where:** Google Cloud console → APIs & Services → Credentials → <your value: the OAuth client ID in .env> ([docs](https://support.google.com/cloud/answer/6158849))
   **Do:** Add the Render URL to Authorized JavaScript origins
   - Key: Authorized JavaScript origins
   - Value: <your value: the Render URL from step 1>
   - Applies to: the web client used by VITE_GOOGLE_CLIENT_ID
   - Then: Save, wait 5 minutes

### How to check it worked
- On the phone, install from the Render URL; chrome://webapks lists Printly Admin

### If something goes wrong
- "origin_mismatch" on sign-in means step 2 isn't saved yet

### Done when
- [ ] Static site deployed
- [ ] Origin added
- [ ] chrome://webapks lists Printly Admin

When finished, close this issue. If the original problem still happens, move #12 back to Todo.
EOF
TITLE_EXT="[Owner action] Deploy the web app and allow its origin in Google sign-in, for #12"
fixture external-action "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}}')"
CTL_ARGS=(handoff 12 "$TITLE_EXT" "$EXT_BODY")
check external-action 0 'would create owner-action task "\[Owner action\] Deploy the web app and allow its origin in Google sign-in, for #12" assigned to Bharathan06, label owner-action' \
  'would set issue type Task on #101' "would move #101 .* -> .Todo." \
  '^\*\*Status:\*\* ➡️ Handed off: needs owner action\. See #101$' '^\| Owner action \| #101 ' \
  "would move #12 .* -> .Done." 'would close #12 as completed' 'current.json for #12 archived' \
  '!Blocked' '!agent:failed' '!Could not complete' '!escalat' '!Retrying at a higher effort'
CTL_ARGS=()

# Case B: code merged, then the task: ✅ with the owner-action note.
fixture handoff-b "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]},
    issue_state:{"12":($s | .web_pr = "https://github.com/tester/printly-admin-web/pull/50" | .ci = "green"
      | .promote = {web:{pr:"https://github.com/tester/printly-admin-web/pull/90", state:"merged"}})}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$BODY" --after-merge)
check handoff-b 0 'would create owner-action task' "would move #101 .* -> .Todo." \
  '^\*\*Status:\*\* ✅ Completed\. Owner action required to take effect: #101$' \
  '^\| Web PR → develop \| https://github.com/tester/printly-admin-web/pull/50 \|$' \
  '^\| Web PR → main \| https://github.com/tester/printly-admin-web/pull/90 \(merged\) \|$' '^\| Owner action \| #101 ' \
  "would move #12 .* -> .Done." 'would close #12 as completed' '#12 handed off to the owner: #101 \(after merge\)$' \
  '!Handed off: needs' '!escalat' '!Blocked'

# --after-merge before the promotion to main is refused (nothing changes).
fixture handoff-b-unpromoted "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" \
  '{current:$c, issue_state:{"12":($s | .web_pr = "https://github.com/tester/printly-admin-web/pull/50")}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$BODY" --after-merge)
check handoff-b-unpromoted 2 'promotion isn.t done for #12: run agentctl.sh promote 12 first' '!would create' '!would close'

# --after-merge with no PR recorded is refused (nothing changes).
fixture handoff-b-no-pr "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" '{current:$c, issue_state:{"12":$s}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$BODY" --after-merge)
check handoff-b-no-pr 2 'no PR recorded for #12' '!would create' '!would close'

# Re-run after a hand-off (task recorded in the state file): update #40, never a second task.
fixture handoff-rerun "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM40]" \
  '{current:$c, project_items:$i, labels:{"12":[]}, issue_states:{"12":"CLOSED","40":"OPEN"},
    issue_state:{"12":($s | .status = "handed_off" | .task_number = 40 | .task_title = "old")}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$BODY")
check handoff-rerun 0 'would update owner-action task #40' "set_status: #40 already 'Todo'" 'See #40$' \
  '!would create owner-action task' '!would close #12'

# Not in the state file, but an open owner-action issue follows up #12: found by search and reused
# (not #41, which follows up #120, nor the closed #39).
fixture handoff-search "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM40]" --arg b "$TASK40_BODY" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s},
    owner_tasks:[{number:41, state:"OPEN", body:($b | sub("#12 \\(closed\\)"; "#120 (closed)"))},
                 {number:39, state:"CLOSED", body:$b}, {number:40, state:"OPEN", body:$b}]}')"
check handoff-search 0 'would update owner-action task #40' '#12 owner-action task #40 updated' \
  '!would create owner-action task' '!task #41' '!task #39'

# No Task issue type in the repo: fall back to the type:task label.
fixture handoff-no-type "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12, $TASK_ITEM]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s}, task_type_exists:false}')"
check handoff-no-type 0 "issue type 'Task' not found" 'would add label type:task to #101'

# A body missing required sections is refused before anything is created or closed.
grep -v '### If something goes wrong' "$BODY" >"$FIX/handoff-body-bad.md"
fixture handoff-bad-body "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" '{current:$c, issue_state:{"12":$s}}')"
CTL_ARGS=(handoff 12 "$TITLE_A" "$FIX/handoff-body-bad.md")
check handoff-bad-body 2 'the body is missing: ### If something goes wrong' '!would create' '!would close'

# A fail after the hand-off can't undo it.
fixture handoff-then-fail "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" \
  '{current:$c, issue_state:{"12":($s | .status = "handed_off" | .task_number = 101)}}')"
CTL_ARGS=(fail 12 "something" escalate)
check handoff-then-fail 0 'already handed off to the owner; ignoring fail' '!Blocked' '!escalating'

# A plain complete: no owner-action row or status, nobody tagged.
fixture complete-plain "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" --argjson i "[$BUSY_12]" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]},
    issue_state:{"12":($s | .web_pr = "https://github.com/tester/printly-admin-web/pull/50"
      | .api_pr = "https://github.com/tester/printly-admin-api/pull/7"
      | .promote = {web:{pr:"https://github.com/tester/printly-admin-web/pull/90", state:"merged"},
                    api:{state:"skipped", note:"main already up to date with develop"}})}}')"
CTL_ARGS=(complete 12)
check complete-plain 0 '^\*\*Status:\*\* ✅ Completed$' "would move #12 .* -> .Done." 'would close #12 as completed' \
  '^\| Web PR → develop \| https://github.com/tester/printly-admin-web/pull/50 \|$' \
  '^\| Web PR → main \| https://github.com/tester/printly-admin-web/pull/90 \(merged\) \|$' \
  '^\| API PR → develop \| https://github.com/tester/printly-admin-api/pull/7 \|$' \
  '^\| API PR → main \| skipped: main already up to date with develop \|$' \
  '^\| Effort \| high \(label effort:high, set by a human\) \|$' \
  '!Owner action' '!owner-action' '!@' '!would create'

# complete before the promotion is refused: nothing is closed.
fixture complete-unpromoted "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" \
  '{current:$c, issue_state:{"12":($s | .web_pr = "https://github.com/tester/printly-admin-web/pull/50"
      | .promote = {web:{pr:"https://github.com/tester/printly-admin-web/pull/90", state:"pending"}})}}')"
CTL_ARGS=(complete 12)
check complete-unpromoted 2 'promotion isn.t done for #12: run agentctl.sh promote 12 first' '!would close' '!Done'
CTL_ARGS=()

# --- promotion develop -> main (agentctl.sh promote) --------------------------------------------
WEB_DEV=https://github.com/tester/printly-admin-web/pull/50
API_DEV=https://github.com/tester/printly-admin-api/pull/7
WEB_MAIN=https://github.com/tester/printly-admin-web/pull/90
API_MAIN=https://github.com/tester/printly-admin-api/pull/90
ST_WEB=$(jq -c --arg w "$WEB_DEV" '.web_pr = $w' <<<"$STATE_HIGH")
ST_API=$(jq -c --arg a "$API_DEV" '.api_pr = $a' <<<"$STATE_HIGH")
ST_BOTH=$(jq -c --arg a "$API_DEV" '.api_pr = $a' <<<"$ST_WEB")
merged() { jq -nc --arg u "$1" '{($u):{state:"MERGED", mergeable:"UNKNOWN", checks:"green", failed:""}}'; }

# Web has no workflows: PR opened (title, issue and develop PR in the body), merged straight away
# with a merge commit, then recorded as merged.
fixture promote-web "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_WEB" --argjson m "$(merged "$WEB_MAIN")" \
  '{current:$c, issue_state:{"12":$s}, promote_status:$m}')"
CTL_ARGS=(promote 12)
check promote-web 0 'would open PR develop -> main in printly-admin-web: "Promote develop → main for #12"' \
  'Issue: https://github.com/tester/printly-admin-web/issues/12' "develop PR: $WEB_DEV" 'merge commit \(never squash or rebase\)' \
  "would merge $WEB_MAIN with a merge commit" "Promotion PR merged: $WEB_MAIN" 'Promoted to main' \
  "^\\| Web PR → main \\| $WEB_MAIN \\(merged\\) \\|$" '!auto-merge' '!Blocked' '!--squash' '!--rebase'

# API has CI and the repo doesn't allow auto-merge: waits for CI (exit 75 means call again).
fixture promote-api-pending "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_API" '{current:$c, issue_state:{"12":$s}}')"
check promote-api-pending 75 'would open PR develop -> main in printly-admin-api' 'auto-merge is not allowed' \
  'merging .* \(merge commit\) once CI is green' "still waiting for $API_MAIN \(CI: pending\); run agentctl.sh promote 12 again" \
  "^\\| API PR → main \\| $API_MAIN \\(pending\\) \\|$" '!would merge' '!Blocked'

# A later call with the PR recorded and CI green: merged with a merge commit (no second PR).
ST_API_PENDING=$(jq -c --arg p "$API_MAIN" '.promote = {api:{pr:$p, state:"pending"}} | .promote_started = "2026-12-04T09:50:00Z"' <<<"$ST_API")
fixture promote-api-green "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_API_PENDING" --arg u "$API_MAIN" \
  '{current:$c, issue_state:{"12":$s}, promote_status:{($u):{state:"OPEN", mergeable:"MERGEABLE", checks:"green", failed:""}}}')"
check promote-api-green 75 "would merge $API_MAIN with a merge commit" '!would open PR'

# Auto-merge allowed: GitHub merges it (merge commit) when CI is green; we don't merge ourselves.
fixture promote-api-auto "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_API" --arg u "$API_MAIN" \
  '{current:$c, issue_state:{"12":$s}, auto_merge_allowed:true,
    promote_status:{($u):{state:"OPEN", mergeable:"MERGEABLE", checks:"green", failed:""}}}')"
check promote-api-auto 75 "would enable auto-merge \(merge commit\) on $API_MAIN" '!would merge'

# Both repos: api first, then web; both rows on the comment.
fixture promote-both "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_BOTH" --argjson m "$(jq -sc 'add' <(merged "$API_MAIN") <(merged "$WEB_MAIN"))" \
  '{current:$c, issue_state:{"12":$s}, promote_status:$m}')"
check promote-both 0 "Promotion PR merged: $API_MAIN" "Promotion PR merged: $WEB_MAIN" 'Promoted to main'
if [[ $(grep -n 'Promotion PR merged' "$OUT/promote-both.out" | head -1) == *printly-admin-api* ]]; then
  echo "PASS promote-both-order"; pass=$((pass + 1))
else
  echo "FAIL promote-both-order (web promoted before api)"; fail=$((fail + 1))
fi

# CI fails on the main PR: nothing forced; agent:failed, Blocked, reason and PR link; exit 1.
fixture promote-ci-failed "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_API_PENDING" --argjson i "[$BUSY_12]" --arg u "$API_MAIN" \
  '{current:$c, project_items:$i, labels:{"12":["agent:in-progress"]}, issue_state:{"12":$s},
    promote_status:{($u):{state:"OPEN", mergeable:"MERGEABLE", checks:"failed", failed:"verify"}}}')"
check promote-ci-failed 1 "Promotion develop → main failed: CI failed on $API_MAIN \(verify\)\. The develop merge stays as it is\." \
  '^\*\*Status:\*\* ❌ Could not complete$' "^\\| Reason \\| .*$API_MAIN" "would move #12 .* -> .Blocked." \
  'would add label agent:failed to #12' 'end your run' '!would merge' '!would close'

# Conflicts: same failure path.
fixture promote-conflict "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_API_PENDING" --argjson i "[$BUSY_12]" --arg u "$API_MAIN" \
  '{current:$c, project_items:$i, issue_state:{"12":$s}, promote_status:{($u):{state:"OPEN", mergeable:"CONFLICTING", checks:"pending", failed:""}}}')"
check promote-conflict 1 "failed: $API_MAIN has merge conflicts" "would move #12 .* -> .Blocked." '!would merge'

# The PR can't be opened: same failure path.
fixture promote-open-error "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_WEB" \
  '{current:$c, issue_state:{"12":$s}, promote_open:{"printly-admin-web":"error"}}')"
check promote-open-error 1 'failed: could not open the develop → main PR in printly-admin-web' 'would add label agent:failed' '!would merge'

# main already has everything: skipped and noted, then complete is allowed.
fixture promote-no-diff "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_WEB" '{current:$c, issue_state:{"12":$s}, promote_diff:{"printly-admin-web":"none"}}')"
check promote-no-diff 0 'printly-admin-web: main already up to date with develop; promotion skipped' \
  '^\| Web PR → main \| skipped: main already up to date with develop \|$' '!would open PR' '!would merge'

# The develop PR isn't merged yet: refused, nothing opened.
fixture promote-dev-open "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$ST_WEB" --arg d "$WEB_DEV" \
  '{current:$c, issue_state:{"12":$s}, pr_states:{($d):"OPEN"}}')"
check promote-dev-open 2 "$WEB_DEV isn't merged into develop yet" '!would open PR' '!Blocked'
CTL_ARGS=()

# The poller only picks Bugs: an owner-action Task in Todo never starts a thread.
fixture task-not-picked "$(jq -nc --argjson i "[$TASK_ITEM40]" '{project_items:$i}')"
check task-not-picked 0 'DECISION: nothing to do' '!picked'

# --- Features: registry, shared FIFO queue, global slot, spec gate, stale extension -------------
SEEN_FILE="$LOOP/state/dry-run-fixture/todo_seen.json"
# check_seen <name> <jq boolean on state/todo_seen.json after the run>
check_seen() {
  if jq -e "$2" "$SEEN_FILE" >/dev/null 2>&1; then
    echo "PASS $1"
    pass=$((pass + 1))
  else
    echo "FAIL $1 (todo_seen.json: $(cat "$SEEN_FILE" 2>/dev/null))"
    fail=$((fail + 1))
  fi
}
FEAT_20=$(item I20 20 "Add customer notes field!" Todo Feature OPEN 2026-11-25T00:00:00Z effort:high)
SPEC_OK='{"spec_sufficient":true,"missing":[]}'
SPEC_BAD='{"spec_sufficient":false,"missing":["Say who can edit a note","Give the maximum note length"]}'

# Registry: a Feature maps to its own template, branch prefix and thread title.
fixture feature-registry "$(jq -nc --argjson i "[$FEAT_20]" --argjson t "$SPEC_OK" '{project_items:$i, triage:$t}')"
check feature-registry 0 'picked #20 "Add customer notes field!" -> branch feature/20-add-customer-notes-field$' \
  '#20 is a Feature, in Todo since 2026-12-04T10:00:00Z' 'spec for #20 is sufficient' \
  'would start thread "Feature #20: Add customer notes field!" \(Feature, prompts/feature-thread.md\)' \
  'effort high for #20 \(label effort:high, set by a human\)' \
  '^You are the Macserver feature agent\. You own exactly ONE GitHub issue' \
  'use the SAME branch feature/20-add-customer-notes-field' 'This is attempt 1 on this issue\. Your thinking effort is high\.' \
  "^Your effort level is fixed by the issue's effort:\\* label, set by a human\. Never change it" 'agentctl.sh promote 20' \
  'agentctl.sh handoff 20 "\[Owner action\] Spec needed for #20" <body file> --keep-open --status Backlog' \
  '!\{\{[A-Z_]+\}\}' '!bugfix/' '!Bug #20'

# Registry: a broken entry stops the run in preflight.
fixture registry-bad "$(jq -nc --argjson i "[$FEAT_20]" --slurpfile t "$LOOP/types.json" \
  '{project_items:$i, types:($t[0] | .Feature.stale_policy = "sometimes" | .Feature.branch_prefix = "Feature")}')"
check registry-bad 1 'preflight: types.json: Feature: branch_prefix must look like name/;Feature: stale_policy must be escalate or extend_once' '!picked'

# FIFO: the Feature entered Todo before the older (and lower-numbered) Bug, so it goes first.
fixture fifo-feature-first "$(jq -nc --argjson i "[$ONE_BUG, $FEAT_20]" --argjson t "$SPEC_OK" \
  '{project_items:$i, triage:$t, todo_seen:{"20":"2026-12-04T08:00:00Z", "12":"2026-12-04T09:00:00Z"}}')"
check fifo-feature-first 0 'picked #20 ' '#20 is a Feature, in Todo since 2026-12-04T08:00:00Z' '!picked #12'

# Leaving Todo drops the entry; re-entering gets a new time, so #12 (back in Todo now) waits
# behind #15 (in Todo since 09:00) although #12 was created first and was in Todo at 07:00 before.
fixture fifo-reentry "$(jq -nc --argjson a "$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z)" \
  --argjson b "$ELIGIBLE_NEW" --argjson c "$(item I20 20 'Notes' Backlog Feature OPEN 2026-11-25T00:00:00Z)" \
  '{project_items:[$a,$b,$c], todo_seen:{"15":"2026-12-04T09:00:00Z", "20":"2026-12-04T07:30:00Z"}}')"
check fifo-reentry 0 'queue: #12 entered Todo, #20 left Todo' 'picked #15 ' '!picked #12'
check_seen fifo-reentry-times '.["12"] == "2026-12-04T10:00:00Z" and .["15"] == "2026-12-04T09:00:00Z" and has("20") == false'

# Ties (first seen in the same run) go by issue number.
fixture fifo-tie "$(jq -nc --argjson i "[$FEAT_20, $ELIGIBLE_NEW]" '{project_items:$i}')"
check fifo-tie 0 'picked #15 ' '!picked #20'

# One slot for all types: a running Bug blocks a Feature, and a running Feature blocks a Bug.
fixture slot-bug-blocks-feature "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" --argjson i "[$FEAT_20]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"12":["agent:in-progress"]}}')"
check slot-bug-blocks-feature 0 'busy with #12 ' '!picked' '!would start'
CUR_FEAT=$(jq -nc '{n:20, type:"Feature", thread_id:"mcp:thread-12", branch:"feature/20-add-customer-notes-field",
  title:"Add customer notes field!", url:"https://github.com/tester/printly-admin-web/issues/20",
  started_at:"2026-12-04T08:00:00Z", effort:"high", attempt:1,
  limited_since:null, limited_total_s:0}')
STATE_FEAT='{"n":20,"type":"Feature","timeline":[{"t":"2026-12-03T09:00:00Z","text":"Building"}],"status":"working","thread_id":"mcp:thread-12","branch":"feature/20-add-customer-notes-field","effort":"high","attempt":1}'
fixture slot-feature-blocks-bug "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" --argjson i "[$ELIGIBLE_NEW]" \
  '{current:$c, thread:$t, project_items:$i, labels:{"20":["agent:in-progress"]}}')"
check slot-feature-blocks-bug 0 'busy with #20 ' '!picked' '!would start'

# Spec gate: an insufficient spec starts no thread; a Spec-needed task, #20 back to Backlog, open.
SPEC_TASK_ITEM=$(item I101 101 "[Owner action] Spec needed for #20" "" Task OPEN 2026-12-04T10:00:00Z owner-action)
fixture spec-gate "$(jq -nc --argjson i "[$FEAT_20, $SPEC_TASK_ITEM]" --argjson t "$SPEC_BAD" '{project_items:$i, triage:$t}')"
check spec-gate 0 "spec for #20 isn't sufficient \(Say who can edit a note; Give the maximum note length\): no thread" \
  'would create owner-action task "\[Owner action\] Spec needed for #20" assigned to Bharathan06, label owner-action' \
  'would set issue type Task on #101' "would move #101 .* -> .Todo." "would move #20 .* -> .Backlog." \
  '^### 🤖 Macserver: feature agent$' '^\*\*Status:\*\* ➡️ Waiting for spec: see #101$' \
  '^\| Owner action \| #101 \[Owner action\] Spec needed for #20 \|$' '^\| Requirements \| pending \|$' \
  '#20 waits for the owner \(kept open, Backlog\): #101' \
  '!would close #20' '!would start' '!agent:failed' '!Blocked' 'queue: #20 left Todo$'
check_seen spec-gate-drops-entry 'has("20") == false'
if awk 'prev ~ /^\|/ && $0 == "" { getline nxt; if (nxt ~ /^\|/) bad = 1 } { prev = $0 } END { exit !bad }' "$OUT/spec-gate.out"; then
  echo "FAIL spec-gate-table (a blank line splits the status table)"
  fail=$((fail + 1))
else
  echo "PASS spec-gate-table"
  pass=$((pass + 1))
fi
SPEC_BODY_OUT="$LOOP/state/dry-run-fixture/issues/20-spec-needed.md"
if grep -q '^   - Say who can edit a note$' "$SPEC_BODY_OUT" &&
  grep -q '^\*\*Follow-up from:\*\* #20 (kept open, moved to Backlog)' "$SPEC_BODY_OUT"; then
  echo "PASS spec-gate-body"
  pass=$((pass + 1))
else
  echo "FAIL spec-gate-body ($SPEC_BODY_OUT)"
  fail=$((fail + 1))
fi

# Back in Todo with the spec still short: the same task is updated, never a second one.
fixture spec-gate-reentry "$(jq -nc --argjson i "[$FEAT_20]" --argjson t "$SPEC_BAD" \
  '{project_items:$i, triage:$t, issue_states:{"101":"OPEN"},
    issue_state:{"20":{n:20, type:"Feature", timeline:[], status:"waiting_spec", task_number:101,
      task_title:"[Owner action] Spec needed for #20"}}}')"
check spec-gate-reentry 0 'would update owner-action task #101' "would move #20 .* -> .Backlog." \
  '!would create owner-action task' '!would start'

# Found by search (state lost): the open Spec-needed task, not the open action task for #20.
SPEC_TASK_BODY=$(sed 's/#12/#20/g' "$BODY")
fixture spec-gate-search "$(jq -nc --argjson i "[$FEAT_20]" --argjson t "$SPEC_BAD" --arg b "$SPEC_TASK_BODY" \
  '{project_items:$i, triage:$t,
    owner_tasks:[{number:44, state:"OPEN", title:"[Owner action] Add a secret, for #20", body:$b},
                 {number:45, state:"OPEN", title:"[Owner action] Spec needed for #20", body:$b}]}')"
check spec-gate-search 0 'would update owner-action task #45' '!task #44' '!would create owner-action task'

# A later action hand-off for #20 never overwrites its open Spec-needed task.
fixture action-after-spec "$(jq -nc --argjson c "$CUR_FEAT" --argjson s "$STATE_FEAT" --arg b "$SPEC_TASK_BODY" \
  '{current:$c, issue_state:{"20":$s}, labels:{"20":["agent:in-progress"]},
    owner_tasks:[{number:45, state:"OPEN", title:"[Owner action] Spec needed for #20", body:$b}]}')"
CTL_ARGS=(handoff 20 "[Owner action] Install, for #20" "$FIX/action-after-spec-body.md")
sed 's/#12/#20/g' "$BODY" >"$FIX/action-after-spec-body.md"
check action-after-spec 0 'would create owner-action task "\[Owner action\] Install, for #20"' '!task #45' 'would close #20 as completed'

# The thread's own spec gate (after reading the code): same path, from a running attempt.
FEAT_20_BUSY=$(item I20 20 "Add customer notes field!" "In Progress" Feature OPEN 2026-11-25T00:00:00Z agent:in-progress)
fixture spec-gate-thread "$(jq -nc --argjson c "$CUR_FEAT" --argjson s "$STATE_FEAT" --argjson i "[$FEAT_20_BUSY]" \
  '{current:$c, project_items:$i, issue_state:{"20":$s}, labels:{"20":["agent:in-progress"]}}')"
CTL_ARGS=(handoff 20 "[Owner action] Spec needed for #20" "$FIX/action-after-spec-body.md" --keep-open --status Backlog)
check spec-gate-thread 0 'Waiting for spec: see #101' "would move #20 .* -> .Backlog." 'would remove label agent:in-progress from #20' \
  'current.json for #20 archived' '!would close #20' '!Blocked'

CTL_ARGS=(handoff 20 "[Owner action] Spec needed for #20" "$FIX/action-after-spec-body.md" --keep-open --after-merge)
check spec-gate-thread 2 "don't go together" '!would create'

# The Requirements row, and the feature agent's title.
fixture requirements-row "$(jq -nc --argjson c "$CUR_FEAT" --argjson s "$STATE_FEAT" '{current:$c, issue_state:{"20":$s}}')"
CTL_ARGS=(requirements 20 7 7)
check requirements-row 0 '^### 🤖 Macserver: feature agent$' '^\| Requirements \| 7/7 passing \|$'
CTL_ARGS=(requirements 20 8 7)
check requirements-row 2 'expected <passing> <total>'
CTL_ARGS=()
fixture bug-no-requirements-row "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" '{current:$c, issue_state:{"12":$s}}')"
CTL_ARGS=(step 12 "Fixing")
check bug-no-requirements-row 0 '^### 🤖 Macserver: bug-fix agent$' '!Requirements'
CTL_ARGS=()

# Feature stale policy: past 24 active hours with commits in the last 2 h: one 24 h extension.
fixture feature-extend "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" --argjson s "$STATE_FEAT" \
  '{current:($c | .started_at = "2026-12-03T09:00:00Z"), thread:$t, issue_state:{"20":$s}, labels:{"20":["agent:in-progress"]},
    branch_commits:{"printly-admin-api":"2026-12-04T09:10:00Z"}}')"
check feature-extend 0 '#20 is past 24 active hours but made progress \(new commits on feature/20-add-customer-notes-field in printly-admin-api\); extending its deadline by 24 h, once' \
  "would send to thread mcp:thread-12: You are past the 24 h mark. Continue issue #20 from where you are; don't restart finished steps." \
  'Past the 24 h mark with recent progress .*: deadline extended by 24 h \(once\)' '!fail #20' '!STOP' '!would start'

# Status comment updates count as progress too.
fixture feature-extend-comment "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" --argjson s "$STATE_FEAT" \
  '{current:($c | .started_at = "2026-12-03T09:00:00Z"), thread:$t, labels:{"20":["agent:in-progress"]},
    issue_state:{"20":($s | .timeline += [{t:"2026-12-04T09:30:00Z", text:"Testing"}])}}')"
check feature-extend-comment 0 'made progress \(status updates' '!fail #20'

# No progress in the last 2 h: fails like a bug (Blocked; never retried at another effort).
fixture feature-stale-no-progress "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" --argjson s "$STATE_FEAT" --argjson i "[$FEAT_20_BUSY]" \
  '{current:($c | .started_at = "2026-12-03T09:00:00Z"), thread:$t, project_items:$i, issue_state:{"20":$s}, labels:{"20":["agent:in-progress"]},
    branch_commits:{"printly-admin-web":"2026-12-04T06:00:00Z"}}')"
check feature-stale-no-progress 0 'fail #20 \(final\)' 'Attempt ran over 24 active hours without finishing' \
  "would move #20 .* -> .Blocked." 'would send STOP to thread mcp:thread-12 for #20' '!extending' '!escalat'

# Already extended once: fails at the extended deadline even with fresh commits.
fixture feature-stale-second "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" --argjson s "$STATE_FEAT" \
  '{current:($c | .started_at = "2026-12-02T09:00:00Z" | .extended = true | .extended_s = 86400), thread:$t,
    issue_state:{"20":$s}, labels:{"20":["agent:in-progress"]}, branch_commits:{"printly-admin-web":"2026-12-04T09:50:00Z"}}')"
check feature-stale-second 0 'fail #20 \(final\)' 'Attempt ran over 48 active hours without finishing' '!extending'

# Within the extension: still busy.
fixture feature-extended-busy "$(jq -nc --argjson c "$CUR_FEAT" --argjson t "$(thread running)" \
  '{current:($c | .started_at = "2026-12-03T00:00:00Z" | .extended = true | .extended_s = 86400), thread:$t, labels:{"20":["agent:in-progress"]}}')"
check feature-extended-busy 0 'busy with #20 .*active 2040 min' '!fail #20' '!extending'

# A Bug past its 6 h never gets the extension, even with fresh commits.
fixture bug-no-extension "$(jq -nc --argjson c "$CUR_HIGH" --argjson t "$(thread running)" --argjson s "$STATE_HIGH" \
  '{current:($c | .started_at = "2026-12-04T03:00:00Z"), thread:$t, issue_state:{"12":$s}, labels:{"12":["agent:in-progress"]},
    branch_commits:{"printly-admin-web":"2026-12-04T09:50:00Z"}}')"
check bug-no-extension 0 'fail #12 \(final\)' 'Attempt ran over 6 active hours' '!extending'

# A Feature re-queued by a human after a failure: the feature template, the label's effort.
fixture feature-retry "$(jq -nc --argjson s "$STATE_FEAT" --argjson t "$SPEC_OK" \
  --argjson i "[$(item I20 20 'Add customer notes field!' Todo Feature OPEN 2026-11-25T00:00:00Z agent:failed,effort:max)]" \
  '{project_items:$i, triage:$t, issue_state:{"20":($s | .status = "failed"
    | .attempts = [{attempt:1, effort:"high", thread_id:"mcp:thread-12", t:"2026-12-04T09:00:00Z", kind:"final", reason:"R3 still failing"}])}}')"
check feature-retry 0 'picked #20 .* \(retry\)' '--option effort=max --title' 'This is attempt 2 on this issue\. Your thinking effort is max\.' \
  'would start thread "Feature #20: Add customer notes field!" \(Feature, prompts/feature-thread.md\)' \
  'use the SAME branch feature/20-add-customer-notes-field' '^You are the Macserver feature agent'

# --- Claude accounts: the claude:<id> label picks the account (accounts.sh pick development) ------
# The registry: main (Claude's default folder), second, and rater (assigned only to rate-analysis).
REG=$(jq -nc '{version:1, accounts:{
    main:{name:"Main", auth:"subscription", t3_provider:"claudeAgent", config_dir:null, enabled:true},
    second:{name:"Second", auth:"subscription", t3_provider:"claude_second", config_dir:"@SANDBOX@/fx-accounts/second", enabled:true},
    rater:{name:"Rater", auth:"subscription", t3_provider:"claude_rater", config_dir:"@SANDBOX@/fx-accounts/rater", enabled:true}},
  uses:{development:{mode:"label", accounts:["main","second"], default:"main"}, "rate-analysis":{mode:"fixed", account:"rater"}}}')
SANDBOX="$LOOP/state/dry-run-fixture"
bug12() { item I1 12 "Login broken" Todo Bug OPEN 2026-11-01T00:00:00Z "effort:high${1:+,$1}"; }
MAIN_FLAGS='--provider claudeAgent --model claude-opus-5-5 --json --option effort=high --title'
SECOND_FLAGS='--provider claude_second --model claude-opus-5-5 --json --option effort=high --title'
ACCT_NOT_STARTED='would move #12 .* -> .Blocked.'

# No label: the development default (main), with exactly the start command used before accounts.
fixture acct-none "$(jq -nc --argjson i "[$(bug12)]" --argjson r "$REG" '{project_items:$i, accounts:$r}')"
check acct-none 0 'account main \(Main, T3 instance claudeAgent\) for #12 \(no account label: the default\)' \
  "$MAIN_FLAGS" 'post the status comment \(picked up · effort: high\), account Main' '!claude_second' '!agent:failed'

fixture acct-main "$(jq -nc --argjson i "[$(bug12 claude:main)]" --argjson r "$REG" '{project_items:$i, accounts:$r}')"
check acct-main 0 'account main \(Main, T3 instance claudeAgent\) for #12 \(label claude:main\)' "$MAIN_FLAGS" '!claude_second'

fixture acct-second-bug "$(jq -nc --argjson i "[$(bug12 claude:second)]" --argjson r "$REG" '{project_items:$i, accounts:$r}')"
check acct-second-bug 0 'account second \(Second, T3 instance claude_second\) for #12 \(label claude:second\)' "$SECOND_FLAGS" \
  'would start thread "Bug #12: Login broken"' 'would then check that thread really runs at effort high on account second' \
  '!--provider claudeAgent' '!agent:failed'

# A Feature on second: the spec check (claude -p) runs on second's folder, then the thread on its instance.
FEAT_20_SECOND=$(item I20 20 "Add customer notes field!" Todo Feature OPEN 2026-11-25T00:00:00Z effort:high,claude:second)
fixture acct-second-feature "$(jq -nc --argjson i "[$FEAT_20_SECOND]" --argjson r "$REG" --argjson t "$SPEC_OK" \
  '{project_items:$i, accounts:$r, triage:$t}')"
check acct-second-feature 0 'account second \(Second, T3 instance claude_second\) for #20 \(label claude:second\)' \
  "fixture: spec check ran on account second: CLAUDE_CONFIG_DIR=$SANDBOX/fx-accounts/second leaked=\\[\\] args=-p" \
  'spec for #20 is sufficient' 'would start thread "Feature #20: Add customer notes field!"' "$SECOND_FLAGS" '!--provider claudeAgent'
# ... and an unlabelled Feature's spec check runs on main, with CLAUDE_CONFIG_DIR unset as before.
fixture acct-main-feature "$(jq -nc --argjson i "[$FEAT_20]" --argjson r "$REG" --argjson t "$SPEC_OK" '{project_items:$i, accounts:$r, triage:$t}')"
check acct-main-feature 0 'fixture: spec check ran on account main: CLAUDE_CONFIG_DIR=<unset> leaked=\[\] args=-p' "$MAIN_FLAGS"

# Labels that can't be used: no thread, agent:failed, Blocked; the comment names the reason and the valid labels.
VALID='Valid account labels: claude:main, claude:second \(or none, for the default account\)\. Fix the label, remove agent:failed, move back to Todo\.$'
for c in "unknown|claude:third|unknown account label claude:third" \
  "several|claude:main,claude:second|several account labels: claude:main claude:second; use at most one" \
  "not-allowed|claude:rater|account rater isn.t allowed for development" \
  "case|Claude:Second|unknown account label Claude:Second"; do
  IFS='|' read -r name labels why <<<"$c"
  fixture "acct-$name" "$(jq -nc --argjson i "[$(bug12 "$labels")]" --argjson r "$REG" '{project_items:$i, accounts:$r}')"
  check "acct-$name" 0 "not starting #12: $why \\(valid account labels: claude:main, claude:second; or no label for the default account\\)" \
    "^\\*\\*Status:\\*\\* ❌ Not started: $why\\. $VALID" "$ACCT_NOT_STARTED" 'would add label agent:failed to #12' \
    'queue: #12 left Todo$' '!would start' '!--provider'
done

# Disabled: refused (and no longer a valid label).
fixture acct-disabled "$(jq -nc --argjson i "[$(bug12 claude:second)]" --argjson r "$REG" \
  '{project_items:$i, accounts:($r | .accounts.second.enabled = false)}')"
check acct-disabled 0 'not starting #12: account second is disabled \(valid account labels: claude:main;' \
  '❌ Not started: account second is disabled\. Valid account labels: claude:main \(or none' "$ACCT_NOT_STARTED" '!would start'

# Signed out: refused like a bad label.
fixture acct-signed-out "$(jq -nc --argjson i "[$(bug12 claude:second)]" --argjson r "$REG" \
  '{project_items:$i, accounts:$r, claude_auth:{second:"signed_out"}}')"
check acct-signed-out 0 'not starting #12: account second is signed out \(signed out\)' "$ACCT_NOT_STARTED" \
  'would add label agent:failed to #12' '!would start'

# The check itself failed (timeout, tool error): not "signed out". Nothing changes; #12 stays in Todo.
fixture acct-check-failed "$(jq -nc --argjson i "[$(bug12 claude:second)]" --argjson r "$REG" \
  '{project_items:$i, accounts:$r, claude_auth:{second:"fail"}}')"
check acct-check-failed 0 'could not pick a Claude account for #12 \(couldn.t check account second: could not read the login state.*accounts.sh exit 20\): leaving it in Todo for the next run' \
  '!agent:failed' '!Blocked' '!would start' '!left Todo'
check_seen acct-check-failed-keeps-queue 'has("12")'

# A broken registry: also a temporary stop (nothing on GitHub changes), never another account.
fixture acct-registry-invalid "$(jq -nc --argjson i "[$(bug12)]" --argjson r "$REG" \
  '{project_items:$i, accounts:($r | .accounts.second.auth = "api_key")}')"
check acct-registry-invalid 1 'ERROR: could not pick a Claude account for #12 \(registry invalid: second: auth "api_key" is not supported .*exit 4\): fix it with accounts.sh check / list; leaving #12 in Todo' \
  '!would start' '!agent:failed'
# No default for development: the same visible stop, never another account.
fixture acct-unassigned "$(jq -nc --argjson i "[$(bug12)]" --argjson r "$REG" '{project_items:$i, accounts:($r | .uses.development.default = null)}')"
check acct-unassigned 1 'ERROR: could not pick a Claude account for #12 \(development has no default account .*exit 15\)' '!would start' '!agent:failed'
check_seen acct-unassigned-keeps-queue 'has("12")'
# A registry made only by `accounts.sh add` (main allowed and the default): unlabelled runs on main.
fixture acct-add-only "$(jq -nc --argjson i "[$(bug12)]" '{project_items:$i, accounts:{version:1,
  accounts:{main:{name:"Main", auth:"subscription", t3_provider:"claudeAgent", config_dir:null, enabled:true},
    second:{name:"Second", auth:"subscription", t3_provider:"claude_second", config_dir:"@SANDBOX@/fx-accounts/second", enabled:true}},
  uses:{development:{mode:"label", accounts:["main"], default:"main"}, "rate-analysis":{mode:"fixed", account:null}}}}')"
check acct-add-only 0 'account main \(Main, T3 instance claudeAgent\) for #12 \(no account label: the default\)' "$MAIN_FLAGS"

# No accounts.json on the machine: unlabelled runs exactly as before; a claude:* label is refused.
fixture acct-no-registry "$(jq -nc --argjson i "[$(bug12)]" '{project_items:$i}')"
check acct-no-registry 0 "no account registry on this machine: #12 runs on Claude's default login, as before" "$MAIN_FLAGS" '!agent:failed'
fixture acct-no-registry-label "$(jq -nc --argjson i "[$(bug12 claude:second)]" '{project_items:$i}')"
check acct-no-registry-label 0 'not starting #12: there is no Claude account registry \(accounts.json\) on Macserver, so claude:second can.t be used \(valid account labels: none;' \
  "$ACCT_NOT_STARTED" '!would start'

# Old current.json (from before accounts) without an account: the gate works as before.
fixture acct-old-current "$(jq -nc --argjson c "$CURRENT" --argjson t "$(thread running)" --argjson i "[$(bug12 claude:second)]" --argjson r "$REG" \
  '{current:$c, thread:$t, project_items:$i, accounts:$r, labels:{"12":["agent:in-progress"]}}')"
check acct-old-current 0 'busy with #12 \(thread mcp:thread-12 running' '!picked' '!account '
CTL_ARGS=(step 12 "Fixing")
fixture acct-old-state "$(jq -nc --argjson c "$CUR_HIGH" --argjson s "$STATE_HIGH" '{current:$c, issue_state:{"12":$s}}')"
check acct-old-state 0 '^\| Effort \| high' '^\| Account \| Main \|$'
CTL_ARGS=()
# The effort gate refusing a re-queued issue drops the old attempt's Account row.
fixture acct-effort-clears "$(jq -nc --argjson i "[$(item I1 12 'Login broken' Todo Bug OPEN 2026-11-01T00:00:00Z claude:second)]" --argjson r "$REG" \
  --argjson s "$(jq -c '. + {account:"second", account_name:"Second", status:"failed"}' <<<"$STATE_HIGH")" '{project_items:$i, accounts:$r, issue_state:{"12":$s}}')"
check acct-effort-clears 0 'not starting #12: effort labels found: none' '!\| Account \|' '!account second \('

# A usage-limit pause on second resumes the same thread (same account); nothing is picked or started.
CUR_SECOND=$(jq -c '. + {account:"second", account_name:"Second"}' <<<"$CUR_HIGH")
fixture acct-limit-second "$(jq -nc --argjson c "$CUR_SECOND" --argjson t "$(thread failed "$LIMIT_ERR")" --argjson r "$REG" \
  --argjson s "$(jq -c '. + {account:"second", account_name:"Second"}' <<<"$STATE_HIGH")" \
  '{current:($c | .limited_since = "2026-12-04T07:27:00Z" | .paused_for = "2026-12-04T09:40:00.000Z" | .pause_open = true),
    thread:$t, accounts:$r, issue_state:{"12":$s}, labels:{"12":["agent:in-progress"]}}')"
check acct-limit-second 0 'would resume thread mcp:thread-12 with: Your usage limit has reset' 'DECISION: paused #12' \
  '!would start' '!account second \(' '!--provider'
fixture acct-limit-second-first "$(jq -nc --argjson c "$CUR_SECOND" --argjson t "$(thread failed "$LIMIT_ERR")" --argjson r "$REG" \
  --argjson s "$(jq -c '. + {account:"second", account_name:"Second"}' <<<"$STATE_HIGH")" \
  '{current:$c, thread:$t, accounts:$r, issue_state:{"12":$s}, labels:{"12":["agent:in-progress"]}}')"
check acct-limit-second-first 0 'Paused: usage limit, resumes at' '^\| Account \| Second \|$' '!would start'
if jq -e '.account == "second"' "$SANDBOX/current.json" >/dev/null 2>&1; then
  echo "PASS acct-limit-keeps-account"; pass=$((pass + 1))
else
  echo "FAIL acct-limit-keeps-account ($(cat "$SANDBOX/current.json" 2>/dev/null))"; fail=$((fail + 1))
fi

# After a (simulated) start: the pickup records the account, the comment shows it, and the thread
# is checked against it (T3's run record and the live process).
RUN_MAIN='{"record":"high","process":"high","env":null,"instance":"claudeAgent","configDir":"","pid":42}'
RUN_SECOND='{"record":"high","process":"high","env":null,"instance":"claude_second","configDir":"@SANDBOX@/fx-accounts/second","pid":43}'
started() { # started <label> <t3_effort json> [extra jq object]
  local extra=${3:-'{}'}
  jq -nc --argjson i "[$(bug12 "$1")]" --argjson r "$REG" --argjson t "$(thread running)" --argjson e "$2" --argjson x "$extra" \
    '{project_items:$i, accounts:$r, started_thread:"mcp:thread-12", thread:$t, t3_effort:$e} + $x'
}
fixture acct-started-second "$(started claude:second "$RUN_SECOND")"
check acct-started-second 0 '^\| Account \| Second \|$' 'started thread mcp:thread-12 for #12 .* account: second' \
  '#12 thread mcp:thread-12 verified at effort high' '#12 thread mcp:thread-12 verified on account second \(T3 instance: claude_second' \
  'Account verified: Second \(T3 run record and the running model process\)' '!send STOP' '!-> .Blocked.'
if jq -e '.account == "second" and .account_name == "Second"' "$SANDBOX/current.json" >/dev/null 2>&1 &&
  jq -e '.account == "second"' "$SANDBOX/issues/12.json" >/dev/null 2>&1; then
  echo "PASS acct-started-records-account"; pass=$((pass + 1))
else
  echo "FAIL acct-started-records-account"; fail=$((fail + 1))
fi
fixture acct-started-main "$(started "" "$RUN_MAIN")"
check acct-started-main 0 '^\| Account \| Main \|$' 'verified on account main \(T3 instance: claudeAgent; claude pid 42 CLAUDE_CONFIG_DIR: unset\)' '!send STOP'
# main's process with Claude's default folder named explicitly is still main.
fixture acct-started-main-explicit "$(started "" "$(jq -c '.configDir = "@SANDBOX@/fx-claude-main/"' <<<"$RUN_MAIN")")"
check acct-started-main-explicit 0 'verified on account main' '!send STOP'

# Mismatch: the thread came up on main's instance and folder, but the label says second: stopped, failed.
fixture acct-mismatch "$(started claude:second "$RUN_MAIN")"
check acct-mismatch 0 'fail #12: thread mcp:thread-12 runs on T3 instance claudeAgent with CLAUDE_CONFIG_DIR unset, but account second needs claude_second' \
  'would send STOP to thread mcp:thread-12 for #12' 'Thread mcp:thread-12 started on the wrong Claude account \(T3 instance: claudeAgent, config folder doesn.t match; wanted account Second, instance claude_second\)' \
  "would move #12 .* -> .Blocked." '!Account verified'
# Right instance, wrong folder in the live process: also a mismatch.
fixture acct-mismatch-dir "$(started claude:second "$(jq -c '.configDir = "/elsewhere"' <<<"$RUN_SECOND")")"
check acct-mismatch-dir 0 'runs on T3 instance claude_second with CLAUDE_CONFIG_DIR /elsewhere, but account second needs' 'would send STOP' '!Account verified'
# The process ended before it could be read: a warning, not a failure.
fixture acct-unverified "$(started claude:second '{"record":"high","process":null,"env":null,"instance":"claude_second","configDir":null}')"
check acct-unverified 0 'Account set to Second; could not be fully verified \(T3 instance: claude_second\)' '!send STOP' '!-> .Blocked.'

# A login that ends within 10 days: a warning in the log, and once on the picked issue's comment.
fixture acct-login-warning "$(started claude:second "$RUN_SECOND" '{"login_ends":{"second":"2026-12-10T12:00:00Z","main":"2027-03-01T00:00:00Z"}}')"
check acct-login-warning 0 'WARNING: the Claude login of account second ends 2026-12-10T12:00:00Z \(in 6 days\): run accounts.sh login second' \
  '⚠️ The Claude login of account Second ends on 2026-12-10 \(in 6 days\): renew it on Macserver with `accounts.sh login second`\.' \
  '!login of account Main'
if [[ $(grep -c '⚠️ The Claude login of account Second' "$SANDBOX/issues/12.json") == 1 ]]; then
  echo "PASS acct-login-warning-once"; pass=$((pass + 1))
else
  echo "FAIL acct-login-warning-once"; fail=$((fail + 1))
fi
# Already warned on this issue about this login (an earlier pickup): not added again.
fixture acct-login-warned "$(started claude:second "$RUN_SECOND" "$(jq -nc --argjson s "$STATE_HIGH" '{login_ends:{second:"2026-12-10T12:00:00Z"},
  issue_state:{"12":($s | .status = "failed" | .login_warned = ["second@2026-12-10T12:00:00Z"])}}')")"
check acct-login-warned 0 'WARNING: the Claude login of account second ends' '!⚠️ The Claude login'

# --- accounts.sh itself (temporary folders, fake claude, fake gh) --------------------------------
acct_out=$(bash "$LOOP/tests/test-accounts.sh" 2>&1) || true
echo "$acct_out"
acct_pass=$(sed -nE 's/^accounts: passed ([0-9]+), failed ([0-9]+)$/\1/p' <<<"$acct_out")
acct_fail=$(sed -nE 's/^accounts: passed ([0-9]+), failed ([0-9]+)$/\2/p' <<<"$acct_out")
[[ -n "$acct_pass" ]] || { echo "FAIL test-accounts.sh did not finish"; acct_pass=0; acct_fail=1; }
pass=$((pass + acct_pass))
fail=$((fail + acct_fail))

echo
echo "passed $pass, failed $fail"
[[ $fail == 0 ]]
