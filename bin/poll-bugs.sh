#!/bin/bash
# Hourly entry point (bugloop.timer): picks at most ONE open issue of a registered type (types.json:
# Bug, Feature) in "Todo" on the board, first come first served by when it entered Todo, and starts
# one T3 thread for it at the effort its effort:<level> label sets (no label, several, or an
# unknown level: not started, Blocked), on the Claude account `accounts.sh pick development` gives
# for its claude:<id> label (none: the default account); while an issue is in flight, tracks its
# thread (busy / Limited / ended). One issue at a time across all types.
#
#   poll-bugs.sh                     normal run
#   poll-bugs.sh --dry-run           live reads, prints decisions, changes nothing
#   poll-bugs.sh --dry-run --fixture <json>   fully offline (see lib/fixture-stubs.sh)
set -euo pipefail

# This folder (the live install or a git worktree of it), from this script's own location.
LOOP_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DRY_RUN=0
FIXTURE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --fixture) FIXTURE=$(readlink -f "$2"); shift ;;
    *) echo "usage: $0 [--dry-run] [--fixture <json>]" >&2; exit 2 ;;
  esac
  shift
done
if [[ -n "$FIXTURE" ]]; then
  [[ $DRY_RUN == 1 ]] || { echo "--fixture needs --dry-run" >&2; exit 2; }
  export AGENTLOOP_FIXTURE=$FIXTURE
  export DRY_SANDBOX=${DRY_SANDBOX:-$LOOP_ROOT/state/dry-run-fixture}
fi
export DRY_RUN

# shellcheck source=../lib/common.sh
source "$LOOP_ROOT/lib/common.sh"
LOG_TAG="poll"
AGENTCTL="$LOOP/bin/agentctl.sh"

decide() { echo "DECISION: $*"; log "$*"; }

# ---------------------------------------------------------------------------------------------
# 1. Lock (the sandbox's own lock in fixture mode)
# ---------------------------------------------------------------------------------------------
LOCK_DIR="$STATE_DIR/run.lock"
[[ -n "$FIXTURE" ]] && LOCK_DIR="$WORK_STATE_DIR/run.lock"
clear_stale_lock "$LOCK_DIR"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "another poll run holds $LOCK_DIR; exiting"
  exit 0
fi
trap 'rmdir "$LOCK_DIR"' EXIT

# ---------------------------------------------------------------------------------------------
# 2. Preflight: any failure -> log and exit without touching GitHub
# ---------------------------------------------------------------------------------------------
preflight() {
  if placeholders_left; then
    log "preflight: config.env still has $PLACEHOLDER values (finish the GitHub setup)"
    return 1
  fi
  if [[ -z "$FIXTURE" ]] && ! gh auth status >/dev/null 2>&1; then
    log "preflight: gh auth status failed"
    return 1
  fi
  if ! t3_reachable; then
    log "preflight: T3 server not reachable (t3 thread list failed)"
    return 1
  fi
  local repo problems
  for repo in $REPOS; do
    [[ -d "$WORKSPACE/$repo/.git" ]] || { log "preflight: clone missing: $WORKSPACE/$repo"; return 1; }
  done
  if ! problems=$(types_check); then
    log "preflight: types.json: $(tr '\n' ';' <<<"$problems")"
    return 1
  fi
}
preflight || exit 1

# ---------------------------------------------------------------------------------------------
# 2b. The shared queue. GitHub doesn't record when Status changed, so every run notes the first
# time it sees each eligible item in Todo (state/todo_seen.json); the pick goes oldest-seen first.
# An item that leaves Todo loses its entry, and gets a new time when it comes back.
# ---------------------------------------------------------------------------------------------
TODO_SEEN_FILE="$WORK_STATE_DIR/todo_seen.json"
TYPES_JSON=$(registered_types)
ITEMS_OK=1
items=$(fetch_project_items) || ITEMS_OK=0

# The board's open issues of a registered type in Todo, in the issues repo.
todo_items() {
  jq -c --arg repo "$GH_USER/$ISSUES_REPO" --arg todo "$STATUS_TODO" --argjson types "$TYPES_JSON" '
    [ .[]
      | select(.content.__typename == "Issue")
      | select((.content.repository.nameWithOwner | ascii_downcase) == ($repo | ascii_downcase))
      | select(.content.state == "OPEN")
      | select((.content.issueType.name // "") as $t | $types | index($t))
      | select(.fieldValueByName.name == $todo)
    ]' <<<"$items"
}

update_todo_seen() {
  local prev next
  prev=$(cat "$TODO_SEEN_FILE" 2>/dev/null || true)
  jq -e 'type == "object"' <<<"${prev:-null}" >/dev/null 2>&1 || prev='{}'
  next=$(todo_items | jq -c --argjson prev "$prev" --arg now "$(now_iso)" \
    'map(.content.number | tostring) | map({(.): ($prev[.] // $now)}) | add // {}')
  [[ "$next" == "$(jq -c . <<<"$prev")" ]] && return 0
  log "queue: $(jq -r --argjson prev "$prev" --argjson next "$next" -n \
    '($next | keys - ($prev | keys) | map("#" + . + " entered Todo")) + ($prev | keys - ($next | keys) | map("#" + . + " left Todo"))
     | join(", ")')"
  printf '%s\n' "$next" >"$TODO_SEEN_FILE.tmp.$$"
  mv "$TODO_SEEN_FILE.tmp.$$" "$TODO_SEEN_FILE"
}
# todo_seen_drop <n>: the loop itself moved #n out of Todo (picked, or back to Backlog); a later
# return to Todo is a new entry with a new time.
todo_seen_drop() {
  [[ -s "$TODO_SEEN_FILE" ]] || return 0
  jq -c --arg n "$1" 'del(.[$n])' "$TODO_SEEN_FILE" >"$TODO_SEEN_FILE.tmp.$$"
  mv "$TODO_SEEN_FILE.tmp.$$" "$TODO_SEEN_FILE"
  log "queue: #$1 left Todo"
}
if [[ $ITEMS_OK == 1 ]]; then
  update_todo_seen
else
  log "could not read project #$PROJECT_NUMBER items; queue times not updated this run"
fi

# ---------------------------------------------------------------------------------------------
# 3. One-at-a-time gate
# ---------------------------------------------------------------------------------------------
cur_field() { jq -r "$1" "$CURRENT_FILE"; }

# fail_current <n> <thread> <final> [reason]   (the loop never retries at another effort)
fail_current() {
  local n=$1 tid=$2 kind=$3
  local reason=${4:-"Thread ended/stalled without finishing (thread $tid)"}
  decide "fail #$n ($kind): thread $tid ended/stalled without finishing"
  "$AGENTCTL" fail "$n" "$reason" "$kind"
}

# handle_limited (usage-limit pause and the nudge after the reset) lives in lib/recovery.sh.

# Closes an open Limited span: that time doesn't count toward the type's stale_hours.
close_limited_span() {
  local n=$1 since now
  since=$(cur_field '.limited_since // empty')
  [[ -n "$since" ]] || return 0
  now=$(now_iso)
  current_update '.limited_total_s = ((.limited_total_s // 0) + $d) | .limited_since = null' \
    --argjson d $(($(epoch "$now") - $(epoch "$since")))
  if [[ "$(cur_field '.pause_open // false')" == true ]]; then
    "$AGENTCTL" resumed "$n" "Resumed after usage-limit reset"
    current_update '.pause_open = false'
  fi
}

# recent_progress <n> <type>: true when the attempt made progress in the type's progress window:
# new commits on its branch in either repo, or status comment updates. Sets PROGRESS.
PROGRESS=""
recent_progress() {
  local n=$1 type=$2 window since repo t last branch
  window=$(type_get "$type" progress_window_hours)
  [[ -n "$window" ]] || window=2
  since=$(($(epoch "$(now_iso)") - window * 3600))
  branch=$(cur_field .branch)
  for repo in $REPOS; do
    t=$(branch_last_commit "$repo" "$branch")
    if ((t >= since)); then
      PROGRESS="new commits on $branch in $repo"
      return 0
    fi
  done
  last=$(issue_state "$n" | jq -r '[.timeline[]?.t] | max // empty')
  if [[ -n "$last" ]] && (($(epoch "$last") >= since)); then
    PROGRESS="status updates (last $last)"
    return 0
  fi
  return 1
}

# extend_current <n> <thread> <stale hours>: the one extension a stale_policy extend_once type gets.
extend_current() {
  local n=$1 tid=$2 hours=$3
  local msg="You are past the $hours h mark. Continue issue #$n from where you are; don't restart finished steps."
  decide "#$n is past $hours active hours but made progress ($PROGRESS); extending its deadline by $hours h, once"
  if [[ $DRY_RUN == 1 ]]; then
    decide "would send to thread $tid: $msg"
  elif ! t3_send "$tid" "$msg"; then
    log "could not send the continue message to thread $tid; extending anyway"
  fi
  current_update '.extended = true | .extended_s = $s' --argjson s $((hours * 3600))
  "$AGENTCTL" event "$n" "Past the $hours h mark with recent progress ($PROGRESS): deadline extended by $hours h (once)"
}

# gate_infra <n> <thread> <classification json>: an infrastructure failure (network, Claude API,
# a reboot or T3 crash). Not Blocked: the issue keeps its slot while bin/recover.sh resumes the
# same thread; after the last failed resume it is Blocked for good.
gate_infra() {
  local n=$1 tid=$2 cls=$3 r
  r=$(with_issue_lock "$n" recovery_note_failure "$n" "$cls")
  if [[ $r == exhausted ]]; then
    decide "fail #$n (final): $(rec_get "$n" .final_reason) (thread $tid)"
    recovery_exhaust "$n"
    [[ -s "$CURRENT_FILE" ]] && { decide "the final Blocked for #$n is saved for later; not picking"; exit 0; }
    return 0
  fi
  [[ $r == waiting ]] && with_issue_lock "$n" recovery_sync "$n"
  decide "#$n is waiting for automatic recovery: $(rec_get "$n" .reason) (thread $tid; next attempt from $(rec_get "$n" .next_at), $(rec_get "$n" .attempts) of $RECOVERY_MAX_ATTEMPTS resumes used); not picking"
  exit 0
}

gate() {
  [[ -s "$CURRENT_FILE" ]] || return 0
  local n tid show status err
  n=$(cur_field .n)
  tid=$(cur_field .thread_id)
  if ! show=$(t3_thread_show "$tid"); then
    decide "could not read thread $tid for #$n; trying again next run"
    exit 0
  fi
  status=$(jq -r '.thread.status' <<<"$show")
  err=$(jq -r '.error // ""' <<<"$show")

  case "$status" in
    preparing | queued | starting | running | waiting)
      close_limited_span "$n"
      local active stale type stale_h
      type=$(cur_field '.type // "Bug"')
      stale_h=$(type_get "$type" stale_hours)
      [[ -n "$stale_h" ]] || stale_h=6
      recovery_on && with_issue_lock "$n" recovery_back_running "$n" "$show"
      # Usage-limit pauses and infrastructure outages don't count toward the type's stale_hours.
      active=$(($(epoch "$(now_iso)") - $(epoch "$(cur_field .started_at)") - $(cur_field '.limited_total_s // 0') - $(cur_field '.infra_down_s // 0')))
      stale=$((stale_h * 3600 + $(cur_field '.extended_s // 0')))
      if ((active > stale)); then
        if [[ $(type_get "$type" stale_policy) == extend_once && $(cur_field '.extended // false') != true ]] &&
          recent_progress "$n" "$type"; then
          extend_current "$n" "$tid" "$stale_h"
          exit 0
        fi
        fail_current "$n" "$tid" final "Attempt ran over $((stale / 3600)) active hours without finishing (thread $tid)"
        stop_thread "$tid" "$n"
        decide "not picking this run: the stalled thread may still be running"
        exit 0
      fi
      decide "busy with #$n (thread $tid $status, active $((active / 60)) min)"
      exit 0
      ;;
    failed)
      local kind
      kind=$(node "$LOOP/lib/t3-limit.mjs" "$tid" "$err" "$(now_iso)" 5 \
        "$([[ -n "$FIXTURE" ]] && echo - || echo "$T3_STATE_DB")" | jq -r .limited)
      if [[ "$kind" == true ]]; then
        handle_limited "$n" "$tid" "$err"
        exit 0
      fi
      if recovery_on; then
        local cls
        cls=$(classify_stop failed "$tid" "$err")
        if [[ $(jq -r .kind <<<"$cls") == limit ]]; then
          handle_limited "$n" "$tid" "$err"
          exit 0
        fi
        [[ $(jq -r .kind <<<"$cls") == infra ]] && gate_infra "$n" "$tid" "$cls"
        [[ -s "$CURRENT_FILE" ]] || return 0
        log "thread $tid failed, not recoverable ($(jq -r .reason <<<"$cls"))"
      fi
      log "thread $tid failed: ${err:0:300}"
      fail_current "$n" "$tid" final "Thread errored: ${err:0:200} (thread $tid)"
      ;;
    interrupted | cancelled | rolled_back)
      log "thread $tid is $status"
      if recovery_on; then
        local cls
        cls=$(classify_stop "$status" "$tid" "$err")
        [[ $(jq -r .kind <<<"$cls") == infra ]] && gate_infra "$n" "$tid" "$cls"
        [[ -s "$CURRENT_FILE" ]] || return 0
      fi
      fail_current "$n" "$tid" final "Thread was $status (thread $tid)"
      ;;
    completed | idle)
      if has_label "$n" "$LABEL_IN_PROGRESS"; then
        fail_current "$n" "$tid" final "Thread ended without calling complete or fail (thread $tid)"
      else
        decide "#$n thread $tid finished and the issue is already finalised; clearing current"
        clear_current_if "$n"
      fi
      ;;
    *)
      decide "thread $tid has unknown status '$status'; leaving #$n alone this run"
      exit 0
      ;;
  esac
}
gate

# Also never start a second thread while an earlier loop thread is still working.
mapfile -t still_active < <(t3_active_loop_threads || true)
if [[ ${#still_active[@]} -gt 0 ]]; then
  decide "loop thread(s) still running (${still_active[*]}); not picking"
  exit 0
fi

repos_clean_for() {
  local repo
  for repo in $REPOS; do
    if repo_dirty "$repo"; then
      decide "$repo has uncommitted changes; $1"
      return 1
    fi
  done
}

# ---------------------------------------------------------------------------------------------
# start_attempt: render the prompt and start ONE thread at the label's effort
#   start_attempt <type> <n> <title> <url> <branch> <effort> <attempt> [retry]
# ---------------------------------------------------------------------------------------------
start_attempt() {
  local TYPE=$1
  shift
  local N=$1 TITLE=$2 URL=$3 BRANCH=$4 EFFORT=$5 ATTEMPT=$6 RETRY=${7:-}
  local PROMPT FINDINGS THREAD_TITLE PROMPT_TEMPLATE
  PROMPT_TEMPLATE="$LOOP/$(type_get "$TYPE" prompt)"
  # Findings go in last, with "{{" defused, so their text can't fake or hide a placeholder.
  FINDINGS=$(previous_findings "$N" | sed 's/{{/{ {/g')
  PROMPT=$(jq -Rrs --arg N "$N" --arg TITLE "$TITLE" --arg URL "$URL" --arg BRANCH "$BRANCH" \
    --arg GH_USER "$GH_USER" --arg WORKSPACE "$WORKSPACE" --arg BASE_BRANCH "$BASE_BRANCH" \
    --arg EFFORT "$EFFORT" --arg ATTEMPT "$ATTEMPT" --arg OWNER "$OWNER_LOGIN" '
    gsub("\\{\\{N\\}\\}"; $N) | gsub("\\{\\{TITLE\\}\\}"; $TITLE) | gsub("\\{\\{URL\\}\\}"; $URL)
    | gsub("\\{\\{BRANCH\\}\\}"; $BRANCH) | gsub("\\{\\{GH_USER\\}\\}"; $GH_USER)
    | gsub("\\{\\{WORKSPACE\\}\\}"; $WORKSPACE) | gsub("\\{\\{BASE_BRANCH\\}\\}"; $BASE_BRANCH)
    | gsub("\\{\\{EFFORT\\}\\}"; $EFFORT) | gsub("\\{\\{ATTEMPT\\}\\}"; $ATTEMPT)
    | gsub("\\{\\{OWNER\\}\\}"; $OWNER)' \
    "$PROMPT_TEMPLATE")
  if grep -v '{{PREVIOUS_FINDINGS}}' <<<"$PROMPT" | grep -q '{{[A-Z_]*}}'; then
    die "prompt still has unfilled placeholders: $(grep -o '{{[A-Z_]*}}' <<<"$PROMPT" | sort -u | tr '\n' ' ')"
  fi
  PROMPT=$(jq -Rrs --arg F "$FINDINGS" 'gsub("\\{\\{PREVIOUS_FINDINGS\\}\\}"; $F)' <<<"$PROMPT")
  THREAD_TITLE="$(type_get "$TYPE" thread_prefix)${N}: ${TITLE}"
  THREAD_TITLE=${THREAD_TITLE:0:100}

  local -a START_FLAGS
  read -r -a START_FLAGS <<<"$T3_START_FLAGS"
  set_provider_flag "$ACCOUNT_PROVIDER"
  START_FLAGS+=(--option "effort=$EFFORT")
  if [[ $DRY_RUN == 1 ]]; then
    decide "would start thread \"$THREAD_TITLE\" ($TYPE, $(type_get "$TYPE" prompt)): $T3_CMD thread start ${START_FLAGS[*]} --title <title> $WORKSPACE - (prompt on stdin, $(wc -c <<<"$PROMPT") bytes)"
    printf '%s\n' "----- rendered prompt -----" "$PROMPT" "----- end prompt -----"
    decide "would write current.json, add $LABEL_IN_PROGRESS, set Status '$STATUS_IN_PROGRESS', post the status comment (picked up · effort: $EFFORT), account $ACCOUNT_NAME"
    decide "would then check that thread really runs at effort $EFFORT on account $ACCOUNT_ID (T3 run record and the live claude process)"
    simulated_start >/dev/null || exit 0
  fi

  # Hold the issue lock from before the start until the pickup is recorded (see with_issue_lock).
  exec 8>"$ISSUE_STATE_DIR/$N.lock"
  flock -w 600 8 || die "could not lock issue #$N state"
  # shellcheck disable=SC2031 # with_issue_lock's own export stays in its subshell
  export AGENTLOOP_LOCK_HELD=$N

  local start_out="" start_err="$WORK_STATE_DIR/last-start.err" TID=""
  if [[ $DRY_RUN == 1 ]]; then
    TID=$(simulated_start)
  elif start_out=$(t3 thread start "${START_FLAGS[@]}" --title "$THREAD_TITLE" "$WORKSPACE" - <<<"$PROMPT" 2>"$start_err"); then
    TID=$(jq -r '.threadId // empty' <<<"$start_out" 2>/dev/null || true)
  fi
  if [[ -z "$TID" ]] || ! t3_thread_show "$TID" >/dev/null; then
    # On failure: change nothing on GitHub. The pick stays in Todo and is retried next hour.
    log "thread start for #$N failed: ${start_out:0:300} $(head -c 500 "$start_err")"
    exit 1
  fi

  # On success only
  jq -n --argjson n "$N" --arg tid "$TID" --arg branch "$BRANCH" --arg now "$(now_iso)" \
    --arg title "$TITLE" --arg url "$URL" --arg effort "$EFFORT" --arg type "$TYPE" \
    --argjson attempt "$ATTEMPT" --arg account "$ACCOUNT_ID" --arg account_name "$ACCOUNT_NAME" \
    '{n:$n, type:$type, thread_id:$tid, branch:$branch, title:$title, url:$url, started_at:$now,
      effort:$effort, attempt:$attempt, account:$account, account_name:$account_name,
      limited_since:null, limited_total_s:0}' >"$CURRENT_FILE"
  add_label "$N" "$LABEL_IN_PROGRESS" || log "could not add $LABEL_IN_PROGRESS to #$N"
  [[ -n "$RETRY" ]] && { remove_label "$N" "$LABEL_FAILED" || log "could not remove $LABEL_FAILED from #$N"; }
  set_status "$N" "$STATUS_IN_PROGRESS" || log "could not move #$N to '$STATUS_IN_PROGRESS'"
  todo_seen_drop "$N"
  issue_update "$N" '.type = $t | .account = $a | .account_name = $an' --arg t "$TYPE" --arg a "$ACCOUNT_ID" --arg an "$ACCOUNT_NAME"
  "$AGENTCTL" pickup "$N" "$TID" "$BRANCH" "${RETRY:--}" "$EFFORT" ||
    log "could not post the status comment on #$N"
  login_warnings_event "$N"
  flock -u 8
  unset AGENTLOOP_LOCK_HELD
  log "started thread $TID for #$N \"$TITLE\" on $BRANCH · effort: $EFFORT (label effort:$EFFORT) · account: $ACCOUNT_ID${RETRY:+ (retry)}"
  if verify_effort "$N" "$TID" "$EFFORT"; then verify_account "$N" "$TID" || true; fi
}

# set_provider_flag <instance>: the start flags' --provider becomes the picked account's T3 instance
# (for main it is claudeAgent, so the command is the same as before accounts existed).
set_provider_flag() {
  local i
  for i in "${!START_FLAGS[@]}"; do
    if [[ "${START_FLAGS[$i]}" == --provider ]]; then
      START_FLAGS[i + 1]=$1
      return 0
    fi
  done
  START_FLAGS+=(--provider "$1")
}

# login_warnings_event <n>: logins of the development accounts that end within 10 days, noted on
# the picked issue's status comment once per issue and login.
login_warnings_event() {
  local key text
  while IFS=$'\t' read -r key text; do
    [[ -n "$key" ]] || continue
    issue_state "$1" | jq -e --arg k "$key" '(.login_warned // []) | index($k)' >/dev/null && continue
    issue_update "$1" '.login_warned = ((.login_warned // []) + [$k])' --arg k "$key"
    "$AGENTCTL" event "$1" "⚠️ $text" || log "could not add the login warning to #$1"
  done < <(jq -r '.warnings[]? | [.id + "@" + .login_end,
    "The Claude login of account \(.name) ends on \(.login_end[0:10]) (in \(.days_left) days): renew it on Macserver with `\(.fix)`."] | @tsv' <<<"$ACCOUNT")
}

# verify_effort <n> <thread> <effort>: don't trust the flag; read what the thread really runs at
# (T3's run record and the live claude process's --effort). A mismatch stops the thread and fails
# the issue; nothing is retried at another level.
RUN_INFO='{}'
verify_effort() {
  local n=$1 tid=$2 want=$3 got rec proc env
  got=$(t3_effort "$tid") || got='{}'
  RUN_INFO=$got
  rec=$(jq -r '.record // "unknown"' <<<"$got")
  proc=$(jq -r '.process // "unknown"' <<<"$got")
  env=$(jq -r '.env // empty' <<<"$got")
  local wrong=0
  [[ $rec != unknown && $rec != "$want" ]] && wrong=1
  [[ $proc != unknown && $proc != "$want" ]] && wrong=1
  [[ -n $env && $env != "$want" ]] && wrong=1
  if [[ $wrong == 0 && $rec == "$want" && $proc == "$want" ]]; then
    log "#$n thread $tid verified at effort $want (T3 run record: $rec; claude pid $(jq -r .pid <<<"$got") --effort $proc)"
    "$AGENTCTL" event "$n" "Effort verified: $want (T3 run record and the running model process)" || true
  elif [[ $wrong == 0 ]]; then
    # Nothing contradicts the label, but a value couldn't be read (e.g. the process ended fast).
    log "WARNING: #$n thread $tid effort could not be fully verified (wanted $want; T3 run record: $rec; process: $proc)"
    "$AGENTCTL" event "$n" "Effort set to $want; could not be fully verified (run record: $rec, process: $proc)" || true
  else
    decide "fail #$n: thread $tid runs at effort $proc (run record $rec${env:+, CLAUDE_CODE_EFFORT_LEVEL=$env}), but the label says $want"
    stop_thread "$tid" "$n"
    "$AGENTCTL" fail "$n" "Thread $tid started at the wrong effort (process: $proc, run record: $rec${env:+, env: $env}; label: effort:$want). Stopped; not retried." final
    return 1
  fi
}

# verify_account <n> <thread>: like verify_effort, for the picked Claude account. T3's run record
# must name the account's provider instance, and the live claude process must have its
# CLAUDE_CONFIG_DIR (none for Claude's default folder). A mismatch stops the thread and fails the
# issue; the loop never switches accounts. Uses RUN_INFO from verify_effort.
verify_account() {
  local n=$1 tid=$2 inst dir want_dir wrong=0
  inst=$(jq -r '.instance // "unknown"' <<<"$RUN_INFO")
  dir=$(jq -r 'if .configDir == null then "unknown" elif .configDir == "" then "unset" else .configDir end' <<<"$RUN_INFO")
  [[ $dir == unknown || $dir == unset ]] || dir=$(realpath -m "$dir")
  want_dir="unset"
  [[ -n "$ACCOUNT_DIR" ]] && want_dir=$(realpath -m "$ACCOUNT_DIR")
  # Claude's default folder named explicitly is still the default folder.
  [[ $want_dir == unset && $dir == "$(realpath -m "${ACCOUNTS_DEFAULT_CLAUDE_DIR:-$HOME/.claude}")" ]] && dir="unset"
  [[ $inst != unknown && $inst != "$ACCOUNT_PROVIDER" ]] && wrong=1
  [[ $dir != unknown && $dir != "$want_dir" ]] && wrong=1
  if [[ $wrong == 0 && $inst != unknown && $dir != unknown ]]; then
    log "#$n thread $tid verified on account $ACCOUNT_ID (T3 instance: $inst; claude pid $(jq -r .pid <<<"$RUN_INFO") CLAUDE_CONFIG_DIR: $dir)"
    "$AGENTCTL" event "$n" "Account verified: $ACCOUNT_NAME (T3 run record and the running model process)" || true
  elif [[ $wrong == 0 ]]; then
    log "WARNING: #$n thread $tid account could not be fully verified (wanted $ACCOUNT_ID: $ACCOUNT_PROVIDER, CLAUDE_CONFIG_DIR $want_dir; T3 instance: $inst; process: $dir)"
    "$AGENTCTL" event "$n" "Account set to $ACCOUNT_NAME; could not be fully verified (T3 instance: $inst)" || true
  else
    decide "fail #$n: thread $tid runs on T3 instance $inst with CLAUDE_CONFIG_DIR $dir, but account $ACCOUNT_ID needs $ACCOUNT_PROVIDER with $want_dir"
    stop_thread "$tid" "$n"
    "$AGENTCTL" fail "$n" "Thread $tid started on the wrong Claude account (T3 instance: $inst, config folder $([[ $dir == "$want_dir" ]] && echo matches || echo "doesn't match"); wanted account $ACCOUNT_NAME, instance $ACCOUNT_PROVIDER). Stopped; not retried." final
    return 1
  fi
}

# account_not_started <why> <valid labels json>: the issue's account label can't be used, so no
# thread: agent:failed, Blocked, and the status comment names the reason and the valid labels.
account_not_started() {
  local hint
  hint=$(jq -r 'if length == 0 then "none" else join(", ") end' <<<"$2")
  issue_update "$N" '.type = $t' --arg t "$TYPE"
  decide "not starting #$N: $1 (valid account labels: $hint; or no label for the default account); adding $LABEL_FAILED, moving to $STATUS_FAILED"
  "$AGENTCTL" notstarted-account "$N" "$1" "$hint"
  todo_seen_drop "$N"
  exit 0
}

# ---------------------------------------------------------------------------------------------
# The spec gate: a spec_gate type whose description isn't a sufficient spec starts no thread. The
# owner gets a "Spec needed" task listing what's missing, and the issue goes back to Backlog, open.
#   spec_handoff <n> <title> <type> <triage json>
# ---------------------------------------------------------------------------------------------
spec_handoff() {
  local n=$1 title=$2 type=$3 tri=$4 body missing
  body="$ISSUE_STATE_DIR/$n-spec-needed.md"
  ids_cache
  local board_url="https://github.com/users/$GH_USER/projects/$PROJECT_NUMBER" board_name
  board_name=$(ids_get '.project_title // "the project board"')
  missing=$(jq -r '(.missing // []) | if length == 0 then ["Say what the feature does in detail and give an overview of the approach"] else . end
    | map("   - " + gsub("\n"; " ")) | join("\n")' <<<"$tri")
  cat >"$body" <<EOF
@$OWNER_LOGIN this needs an action from you. The agent can't do it.

**Why:** The $(type_get "$type" agent_name) builds a ${type,,} only from its issue description, and the description of #$n ("$title") isn't a full spec yet: it needs detailed feature behaviour and a detailed overview of the approach. Only you can decide what the ${type,,} should do.
**Follow-up from:** #$n (kept open, moved to $STATUS_BACKLOG) · PRs: none: no code change yet

### Steps
1. **Where:** GitHub → $(repo_slug) → issue #$n → the ⋯ menu at the top right of the description → Edit ([docs](https://docs.github.com/en/issues/tracking-your-work-with-issues/using-issues/editing-an-issue))
   **Do:** Add these to the description itself (not as a comment):
$missing
   - Applies to: the description of #$n
   - Then: click Save
2. **Where:** $board_url ($board_name) → the board view → the #$n card ([docs](https://docs.github.com/en/issues/planning-and-tracking-with-projects/customizing-views-in-your-project/customizing-the-board-layout))
   **Do:** Drag the card from $STATUS_BACKLOG to $STATUS_TODO (this sets its Status to $STATUS_TODO)
   - Applies to: #$n only
   - Then: wait for the next hourly run of the loop (at most about an hour)

### How to check it worked
- After the next hourly run, #$n is in $STATUS_IN_PROGRESS and its status comment shows "🟡 Picked up".
- If the spec still misses something, #$n goes back to $STATUS_BACKLOG and this task is updated with the new list: repeat the steps.

### If something goes wrong
- #$n stays in $STATUS_TODO for hours: another issue is in progress (the loop works on one at a time) and #$n waits its turn.

### Done when
- [ ] The description of #$n covers every point in step 1
- [ ] #$n is in $STATUS_TODO
- [ ] #$n has been picked up (status comment "🟡 Picked up")

When finished, close this issue.
EOF
  issue_update "$n" '.type = $t' --arg t "$type"
  decide "spec for #$n isn't sufficient ($(jq -r '(.missing // []) | join("; ")' <<<"$tri")): no thread; handing off a Spec-needed task and moving #$n to $STATUS_BACKLOG"
  "$AGENTCTL" handoff "$n" "[Owner action] Spec needed for #$n" "$body" --keep-open --status "$STATUS_BACKLOG"
  todo_seen_drop "$n"
}

# ---------------------------------------------------------------------------------------------
# 4. Pick exactly one
# ---------------------------------------------------------------------------------------------
if [[ $ITEMS_OK != 1 ]]; then
  log "could not read project #$PROJECT_NUMBER items"
  exit 1
fi
# An empty or broken todo_seen.json (seen holding a bare newline) counts as {}.
seen=$(cat "$TODO_SEEN_FILE" 2>/dev/null || true)
jq -e 'type == "object"' <<<"${seen:-null}" >/dev/null 2>&1 || seen='{}'
pick=$(todo_items | jq -c --argjson seen "$seen" --arg busy "$LABEL_IN_PROGRESS" '
  [ .[] | select([.content.labels.nodes[].name] | index($busy) | not) ]
  | sort_by([($seen[.content.number | tostring] // "9999"), .content.number]) | first // empty')
if [[ -z "$pick" ]]; then
  decide "nothing to do"
  exit 0
fi

N=$(jq -r .content.number <<<"$pick")
TITLE=$(jq -r .content.title <<<"$pick")
URL=$(jq -r .content.url <<<"$pick")
TYPE=$(jq -r .content.issueType.name <<<"$pick")

# ---------------------------------------------------------------------------------------------
# 5. Repo readiness: never stash or discard anything
# ---------------------------------------------------------------------------------------------
repos_clean_for "leaving #$N in Todo" || exit 0

# ---------------------------------------------------------------------------------------------
# 6. Values
# ---------------------------------------------------------------------------------------------
slugify() {
  local s
  s=$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  s=$(cut -d- -f1-5 <<<"$s")
  s=${s:0:40}
  s=$(sed -E 's/-+$//' <<<"$s")
  echo "${s:-issue}"
}
SLUG=$(slugify "$TITLE")
BRANCH="$(type_get "$TYPE" branch_prefix)$N-$SLUG"
RETRY=""
if jq -e --arg l "$LABEL_FAILED" '[.content.labels.nodes[].name] | index($l)' <<<"$pick" >/dev/null; then
  RETRY=retry
fi
decide "picked #$N \"$TITLE\" -> branch $BRANCH${RETRY:+ (retry)}"
decide "#$N is a $TYPE, in $STATUS_TODO since $(jq -r --arg n "$N" '.[$n] // "?"' "$TODO_SEEN_FILE") (first come, first served)"

# ---------------------------------------------------------------------------------------------
# 7. Effort: ONLY the issue's effort:<level> label, set by a human. No label, several, or an
# unknown level: no thread (deterministic, no model call); agent:failed, Blocked, status comment.
# ---------------------------------------------------------------------------------------------
if ! EFFORT=$(effort_from_labels "$(jq -r '.content.labels.nodes[].name' <<<"$pick")"); then
  issue_update "$N" '.type = $t' --arg t "$TYPE"
  decide "not starting #$N: effort labels found: $EFFORT (needs exactly one of: ${EFFORTS[*]/#/effort:}); adding $LABEL_FAILED, moving to $STATUS_FAILED"
  "$AGENTCTL" notstarted "$N" "effort labels found: $EFFORT"
  todo_seen_drop "$N"
  exit 0
fi
decide "effort $EFFORT for #$N (label effort:$EFFORT, set by a human)"

# ---------------------------------------------------------------------------------------------
# 7b. Claude account: ONLY `accounts.sh pick development`, from the issue's claude:<id> label (none:
# the development default). It is fixed for the whole issue. A label that can't be used (unknown,
# several, not allowed, disabled, signed out) starts nothing: agent:failed, Blocked. A check that
# couldn't run (timeout, tool error, broken registry) leaves the issue in Todo for the next run.
# With no accounts.json on this machine, an unlabelled issue runs on Claude's default login as before.
# ---------------------------------------------------------------------------------------------
mapfile -t ACCOUNT_LABELS < <(jq -r '.content.labels.nodes[].name | select(ascii_downcase | startswith("claude:"))' <<<"$pick")
account_args=(pick development --json)
for l in "${ACCOUNT_LABELS[@]}"; do account_args+=(--label "$l"); done
account_rc=0
if [[ ! -e "${ACCOUNTS_FILE:-$LOOP/accounts.json}" && ${#ACCOUNT_LABELS[@]} == 0 ]]; then
  account_rc=3 # no registry and no label: the path from before accounts existed, without accounts.sh
else
  ACCOUNT=$("$LOOP/bin/accounts.sh" "${account_args[@]}" 2>>"$LOG_DIR/$(date -u +%F).log") || account_rc=$?
fi
case $account_rc in
  0) ;;
  3)
    if ((${#ACCOUNT_LABELS[@]} > 0)); then
      account_not_started "there is no Claude account registry (accounts.json) on Macserver, so ${ACCOUNT_LABELS[*]} can't be used" '[]'
    fi
    read -r -a flags <<<"$T3_START_FLAGS"
    for i in "${!flags[@]}"; do [[ "${flags[$i]}" == --provider ]] && fallback_provider=${flags[i + 1]:-}; done
    ACCOUNT=$(jq -nc --arg p "${fallback_provider:-claudeAgent}" '{ok:true, id:"main", name:"Main", t3_provider:$p, config_dir:null, warnings:[]}')
    decide "no account registry on this machine: #$N runs on Claude's default login, as before"
    ;;
  10 | 11 | 12 | 13 | 14)
    account_not_started "$(jq -r .message <<<"$ACCOUNT")" "$(jq -c '.valid_labels // []' <<<"$ACCOUNT")"
    ;;
  20)
    decide "could not pick a Claude account for #$N ($(jq -r '.message // empty' <<<"$ACCOUNT" 2>/dev/null || true); accounts.sh exit $account_rc): leaving it in $STATUS_TODO for the next run"
    exit 0
    ;;
  *)
    # Not the issue's fault and not temporary (broken registry, no default, accounts.sh failing):
    # nothing changes on GitHub, and the run fails visibly (exit 1, like a failed preflight).
    decide "ERROR: could not pick a Claude account for #$N ($(jq -r '.message // empty' <<<"${ACCOUNT:-}" 2>/dev/null || true); accounts.sh exit $account_rc): fix it with accounts.sh check / list; leaving #$N in $STATUS_TODO"
    exit 1
    ;;
esac
ACCOUNT_ID=$(jq -r .id <<<"$ACCOUNT")
ACCOUNT_NAME=$(jq -r .name <<<"$ACCOUNT")
ACCOUNT_PROVIDER=$(jq -r .t3_provider <<<"$ACCOUNT")
ACCOUNT_DIR=$(jq -r '.config_dir // empty' <<<"$ACCOUNT")
decide "account $ACCOUNT_ID ($ACCOUNT_NAME, T3 instance $ACCOUNT_PROVIDER) for #$N ($( ((${#ACCOUNT_LABELS[@]})) && echo "label ${ACCOUNT_LABELS[0]}" || echo "no account label: the default"))"
while IFS= read -r w; do
  if [[ -n "$w" ]]; then log "WARNING: $w"; fi
done < <(jq -r '.warnings[]? | "the Claude login of account \(.id) ends \(.login_end) (in \(.days_left) days): run \(.fix)"' <<<"$ACCOUNT")

# The spec gate (spec_gate types only): one triage call checks the description; it never sets effort.
if [[ $(type_get "$TYPE" spec_gate) == true ]]; then
  if ! tri=$(triage_issue "$N" "$TITLE" "$TYPE"); then
    log "#$N: triage failed, so the spec wasn't checked here; the thread checks it at its first step"
  elif [[ $(jq -r .spec_sufficient <<<"$tri") == false ]]; then
    spec_handoff "$N" "$TITLE" "$TYPE" "$tri"
    exit 0
  else
    decide "spec for #$N is sufficient"
  fi
fi
# Attempts on this issue so far (earlier failed runs a human sent back to Todo), for the prompt.
ATTEMPT=$(($(issue_state "$N" | jq '(.attempts // []) | length') + 1))

# ---------------------------------------------------------------------------------------------
# 8. Start ONE thread
# ---------------------------------------------------------------------------------------------
start_attempt "$TYPE" "$N" "$TITLE" "$URL" "$BRANCH" "$EFFORT" "$ATTEMPT" "$RETRY"
