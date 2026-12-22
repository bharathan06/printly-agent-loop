#!/bin/bash
# Loaded by lib/common.sh only for `--dry-run --fixture <json>`: replaces every GitHub read with
# data from the fixture, so the pick logic, gate and comment rendering run fully offline.
#
# Fixture shape (all keys optional):
#   config         {"GH_USER": "...", "PROJECT_NUMBER": "1", "STATUS_TODO": "Todo", ...}
#   now            "2026-12-04T10:00:00Z"   pretend current time
#   project_items  [ProjectV2 item nodes exactly as the pick GraphQL query returns them]
#   current        content for state/current.json (issue in flight)
#   thread         `t3 thread show --json` output for current.thread_id
#   t3_list_ok     false to simulate an unreachable T3 server
#   active_loop_threads  ["<thread id>", ...]  earlier loop threads still running
#   labels         {"<n>": ["label", ...]}
#   issue_states   {"<n>": "OPEN" | "CLOSED"}
#   dirty          ["printly-admin-api", ...]  repos with uncommitted changes
#   triage         {"spec_sufficient": true, "missing": []} or "error" (absent = triage fails)
#   issue_state    {"<n>": {...}}   seeds state/issues/<n>.json (attempt history, effort, ...)
#   issue_notes    {"<file name>": "text"}   seeds RCA notes files in state/issues/
#   owner_tasks    [{"number": 40, "state": "OPEN", "title": "...", "body": "..."}]  existing owner-action issues
#   todo_seen      {"<n>": "<time it entered Todo>"}  seeds state/todo_seen.json
#   branch_commits {"<repo>": "<time of the newest commit on the current branch>"}
#   types          replaces types.json
#   next_issue_number  number a newly created issue gets (default 101)
#   task_type_exists   false to simulate a repo without the Task issue type
#   t3_effort      {"record": "high", "process": "high", "env": null, "instance": "claudeAgent",
#                   "configDir": "", "pid": 1}  what the thread runs at ("@SANDBOX@" allowed in configDir)
#   pr_states      {"<pr url>": "MERGED" | "OPEN" | "CLOSED"}  (default MERGED)
#   promote_diff   {"<repo>": "none" | "changes" | "error"}  develop vs main (default changes)
#   promote_open   {"<repo>": "<pr url>" | "error"}  the develop -> main PR (default .../pull/90)
#   workflows      {"<repo>": true | false}  (default: api true, web false)
#   auto_merge_allowed  true when `gh pr merge --auto --merge` succeeds (default false)
#   promote_status {"<pr url>": {"state":..,"mergeable":..,"checks":..,"failed":..}}  (default: open, pending)
#   accounts       the Claude account registry (accounts.json); absent = no registry on the machine.
#                  "@SANDBOX@" in it becomes the sandbox folder. accounts.sh runs for real against
#                  it, with sandbox folders and tests/fake-claude.sh, never ~/.claude or the real claude
#   claude_auth    {"<account id>": `claude auth status --json` output | "fail" | "signed_out"}
#                  (default: signed in, plan pro)
#   login_ends     {"<account id>": "<time its login ends>"}
#   started_thread "<thread id>": simulate a successful thread start, so the pickup, the status
#                  comment and the effort and account checks (t3_effort) run too
set -euo pipefail

FIXTURE_JSON=$(cat "$AGENTLOOP_FIXTURE")

# fx <jq filter> [jq args...]
fx() { jq -r "${@:2}" "$1" <<<"$FIXTURE_JSON"; }

# Config overrides (the real config.env still has placeholders before Phase C).
while IFS=$'\t' read -r key value; do
  [[ -n "$key" ]] && printf -v "$key" '%s' "$value"
done < <(fx '.config // {} | to_entries[] | [.key, (.value|tostring)] | @tsv')

placeholders_left() { return 1; }

# A fixture "types" object replaces the registry (to test a broken one).
if [[ $(fx '.types // empty') != "" ]]; then
  TYPES_FILE="$WORK_STATE_DIR/types.fixture.json"
  fx '.types' >"$TYPES_FILE"
fi

# The outermost dry-run process seeds the fresh sandbox with the fixture's issue in flight.
if [[ ${SANDBOX_FRESH:-0} == 1 && $(fx '.current // empty') != "" ]]; then
  fx '.current' >"$CURRENT_FILE"
fi

if [[ ${SANDBOX_FRESH:-0} == 1 ]]; then
  if [[ $(fx '.todo_seen // empty') != "" ]]; then fx '.todo_seen' >"$WORK_STATE_DIR/todo_seen.json"; fi
  while read -r key; do
    [[ -n "$key" ]] && fx '.issue_state[$k] | tojson | gsub("@SANDBOX@"; $s) | fromjson' --arg k "$key" --arg s "$WORK_STATE_DIR" >"$ISSUE_STATE_DIR/$key.json"
  done < <(fx '.issue_state // {} | keys[]')
  while read -r key; do
    [[ -n "$key" ]] && fx '.issue_notes[$k]' --arg k "$key" >"$ISSUE_STATE_DIR/$key"
  done < <(fx '.issue_notes // {} | keys[]')
fi

if [[ $(fx '.now // empty') != "" ]]; then
  now_iso() { fx '.now'; }
fi

# Claude accounts: accounts.sh (a child process) gets only sandbox paths and the fake claude.
export ACCOUNTS_FILE="$WORK_STATE_DIR/accounts.fixture.json" ACCOUNTS_HOME="$WORK_STATE_DIR/fx-accounts" \
  ACCOUNTS_DEFAULT_CLAUDE_DIR="$WORK_STATE_DIR/fx-claude-main" ACCOUNTS_T3_SETTINGS="$WORK_STATE_DIR/fx-t3-settings.json" \
  ACCOUNTS_T3_CACHE_DIR="$WORK_STATE_DIR/fx-t3-caches" ACCOUNTS_STATE_DIR="$WORK_STATE_DIR" \
  ACCOUNTS_LOG_DIR="$WORK_STATE_DIR/fx-logs" ACCOUNTS_CLAUDE_BIN="$LOOP_DIR/tests/fake-claude.sh" \
  ACCOUNTS_GH_BIN=false FAKE_CLAUDE_LOG="$WORK_STATE_DIR/fake-claude.log"
ACCOUNTS_NOW=$(now_iso)
export ACCOUNTS_NOW
if [[ ${SANDBOX_FRESH:-0} == 1 ]]; then
  old_accounts="$HISTORY_DIR/accounts-$(date -u +%Y%m%dT%H%M%S%N)"
  for f in "$ACCOUNTS_FILE" "$ACCOUNTS_HOME" "$ACCOUNTS_DEFAULT_CLAUDE_DIR" "$FAKE_CLAUDE_LOG"; do
    [[ -e "$f" ]] || continue
    mkdir -p "$old_accounts"
    mv "$f" "$old_accounts/"
  done
  mkdir -p "$ACCOUNTS_DEFAULT_CLAUDE_DIR"
  if [[ $(fx '.accounts // empty') != "" ]]; then
    fx '.accounts | tojson | gsub("@SANDBOX@"; $s) | fromjson' --arg s "$WORK_STATE_DIR" >"$ACCOUNTS_FILE"
    while IFS=$'\t' read -r id dir; do
      [[ -n "$id" ]] || continue
      [[ -n "$dir" ]] || dir=$ACCOUNTS_DEFAULT_CLAUDE_DIR
      mkdir -p "$dir"
      fx '.claude_auth[$id] // "signed_in"
        | if . == "signed_in" then {loggedIn:true, authMethod:"claude.ai", email:($id + "@example.test"), subscriptionType:"pro"}
          elif . == "fail" then {_fail:true}
          elif . == "signed_out" then {loggedIn:false, authMethod:"none"} else . end' --arg id "$id" >"$dir/fake-auth.json"
      if [[ $(fx '.login_ends[$id] // empty' --arg id "$id") != "" ]]; then
        jq -n --argjson ms "$(($(epoch "$(fx '.login_ends[$id]' --arg id "$id")") * 1000))" \
          '{claudeAiOauth:{refreshTokenExpiresAt:$ms}}' >"$dir/.credentials.json"
      fi
    done < <(jq -r '.accounts | to_entries[] | [.key, (.value.config_dir // "")] | @tsv' "$ACCOUNTS_FILE")
  fi
fi

simulated_start() { fx '.started_thread // empty' | grep . || return 1; }

gh() { log "fixture: blocked gh $*"; return 1; }

ids_cache() {
  jq -nc '{project_id:"PVT_fixture", status_field_id:"PVTSSF_fixture",
    options:{Todo:"o1","In Progress":"o2",Done:"o3",Blocked:"o4",Backlog:"o5"}}' >"$IDS_FILE"
}

project_item() {
  fx '.project_items[]? | select(.content.number == ($n|tonumber)) | [.id, (.fieldValueByName.name // "")] | @tsv' \
    --arg n "$1" | head -1
}

issue_labels() { fx '.labels[$n][]?' --arg n "$1"; }

issue_gh_state() { fx '.issue_states[$n] // "OPEN"' --arg n "$1"; }

ensure_label_exists() { log "fixture: label $1 assumed to exist"; }

find_status_comment() { echo ""; }

t3_reachable() { [[ $(fx 'if has("t3_list_ok") then .t3_list_ok else true end') == true ]]; }

t3_thread_show() { fx '.thread // empty' | grep . || return 1; }

t3_active_loop_threads() { fx '.active_loop_threads[]?'; }

t3_send() { log "fixture: would send to thread $1: $2"; }

branch_last_commit() {
  local t
  t=$(fx '.branch_commits[$r] // empty' --arg r "$1")
  if [[ -n "$t" ]]; then epoch "$t"; else echo 0; fi
}

repo_dirty() { [[ $(fx '(.dirty // []) | index($r) != null' --arg r "$1") == true ]]; }

fetch_project_items() { fx '.project_items // [] | tojson'; }

triage_issue() {
  # The real account_cmd runs the (fake) claude, so the log shows which account the check used.
  account_cmd "$ACCOUNTS_CLAUDE_BIN" -p --model "$TRIAGE_MODEL" --effort "$TRIAGE_EFFORT" --tools "" >/dev/null
  log "fixture: spec check ran on account ${ACCOUNT_ID:-main}: $(tail -1 "$FAKE_CLAUDE_LOG")"
  [[ $(fx '.triage | type') == object ]] || return 1
  fx '.triage | tojson'
}

owner_task_search() {
  fx '[.owner_tasks[]? | select(.state == "OPEN" and (.body | test("Follow-up from:\\*\\* #" + $n + "\\b")))
      | select(((.title // "") | startswith("[Owner action] Spec needed for #")) == ($kind == "spec"))][0].number // empty' \
    --arg n "$1" --arg kind "$2"
}

owner_task_create() {
  log "fixture: would create owner-action task \"$1\" assigned to $OWNER_LOGIN, label $LABEL_OWNER_ACTION"
  fx '.next_issue_number // 101'
}

owner_task_update() { log "fixture: would update owner-action task #$1 to \"$2\""; }

owner_task_set_type() {
  [[ $(fx 'if has("task_type_exists") then .task_type_exists else true end') == true ]] || return 1
  log "fixture: would set issue type $TASK_ISSUE_TYPE on #$1"
}

project_add_issue() { log "fixture: would add #$1 to project #$PROJECT_NUMBER"; }

t3_effort() { fx '.t3_effort // {} | tojson | gsub("@SANDBOX@"; $s)' --arg s "$WORK_STATE_DIR"; }

pr_state() { fx '.pr_states[$u] // "MERGED"' --arg u "$1"; }

promote_diff() {
  local d
  d=$(fx '.promote_diff[$r] // "changes"' --arg r "$1")
  [[ $d != error ]] || return 1
  echo "$d"
}

promote_open() {
  local u
  u=$(fx '.promote_open[$r] // ("https://github.com/tester/" + $r + "/pull/90")' --arg r "$1")
  [[ $u != error ]] || return 1
  log "fixture: would open PR $BASE_BRANCH -> $PROMOTE_BRANCH in $1: \"$2\" ($(tr '\n' ' ' <"$3"))"
  echo "$u"
}

repo_has_workflows() {
  [[ $(fx 'if (.workflows // {}) | has($r) then .workflows[$r] else ($r | endswith("-api")) end' --arg r "$1") == true ]]
}

promote_auto() {
  [[ $(fx '.auto_merge_allowed // false') == true ]] || { log "fixture: auto-merge is not allowed for this repository"; return 1; }
  log "fixture: would enable auto-merge (merge commit) on $1"
}

promote_merge() { log "fixture: would merge $1 with a merge commit"; }

promote_status() {
  fx '.promote_status[$u] // {state:"OPEN", mergeable:"MERGEABLE", checks:"pending", failed:""} | tojson' --arg u "$1"
}
