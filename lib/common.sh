#!/bin/bash
# Shared code for the Printly agent loop (Bugs and Features): environment, config, the type registry,
# logging, gh/GraphQL helpers, per-issue state and the single status comment. Sourced by bin/poll-bugs.sh and bin/agentctl.sh.
set -euo pipefail

# This folder (the live install or a git worktree of it), from this file's own location.
LOOP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# ---------------------------------------------------------------------------------------------
# Environment: systemd and T3 threads give a bare or different environment, so set it up here.
# ---------------------------------------------------------------------------------------------
export HOME=/home/bharathan
export NVM_DIR="$HOME/.nvm"
if [[ -s "$NVM_DIR/nvm.sh" ]]; then
  set +eu
  # shellcheck source=/dev/null
  source "$NVM_DIR/nvm.sh" >/dev/null 2>&1
  set -eu
fi
NODE_BIN_DIR="$HOME/.nvm/versions/node/v24.19.0/bin"
if command -v node >/dev/null 2>&1; then NODE_BIN_DIR=$(dirname "$(command -v node)"); fi
# gh: ~/.local/bin (manual install) or /usr/bin (apt); git, jq, go, docker: /usr/bin.
export PATH="$HOME/.local/bin:$NODE_BIN_DIR:/usr/local/go/bin:$HOME/go/bin:/usr/local/bin:/usr/bin:/bin"
export TZ_DISPLAY="Asia/Kolkata"

# shellcheck source=../config.env
source "$LOOP_DIR/config.env"

DRY_RUN=${DRY_RUN:-0}

# ---------------------------------------------------------------------------------------------
# Type registry (types.json): per issue type prompt, branch prefix, stale timeout and policy
# ---------------------------------------------------------------------------------------------
TYPES_FILE="$LOOP/types.json"

# registered_types: the registered GitHub issue types, as a JSON array.
registered_types() { jq -c '[keys[] | select(startswith("_") | not)]' "$TYPES_FILE"; }

# type_get <type> <field>: one registry value as text ("" when unset).
type_get() { jq -r --arg t "$1" --arg f "$2" '.[$t][$f] | if . == null then "" else tostring end' "$TYPES_FILE"; }

# types_check: prints each problem with the registry; fails if there is any.
types_check() {
  local problems t f path
  problems=$(jq -r 'to_entries[] | select(.key | startswith("_") | not) | .key as $t | .value
    | (if (.prompt|type) != "string" then "\($t): prompt missing" else empty end),
      (if (.branch_prefix|type) != "string" or (.branch_prefix | tostring | test("^[a-z][a-z0-9-]*/$") | not)
        then "\($t): branch_prefix must look like name/" else empty end),
      (if (.thread_prefix|type) != "string" or .thread_prefix == "" then "\($t): thread_prefix missing" else empty end),
      (if (.agent_name|type) != "string" then "\($t): agent_name missing" else empty end),
      (if (.stale_hours|type) != "number" or .stale_hours <= 0 or (.stale_hours | floor) != .stale_hours
        then "\($t): stale_hours must be a positive whole number" else empty end),
      (if (.stale_policy | IN("escalate","extend_once")) | not then "\($t): stale_policy must be escalate or extend_once" else empty end),
      (if .spec_gate == true and (.triage_prompt|type) != "string" then "\($t): spec_gate needs a triage_prompt" else empty end)' \
    "$TYPES_FILE" 2>&1) || problems="types.json is not valid JSON: $problems"
  if [[ -z "$problems" ]]; then
    for t in $(registered_types | jq -r '.[]'); do
      for f in prompt triage_prompt; do
        path=$(type_get "$t" "$f")
        [[ -z "$path" || -s "$LOOP/$path" ]] || problems+="$t: $f file not found: $path"$'\n'
      done
    done
  fi
  problems=$(sed '/^$/d' <<<"$problems")
  [[ -z "$problems" ]] && return 0
  echo "$problems"
  return 1
}

STATE_DIR="$LOOP/state"
LOG_DIR="$LOOP/logs"
# tests/test-recovery.sh: a throwaway state/ and logs/, with gh, T3 and the network stubbed.
if [[ -n "${AGENTLOOP_TEST_ROOT:-}" ]]; then
  STATE_DIR="$AGENTLOOP_TEST_ROOT/state"
  LOG_DIR="$AGENTLOOP_TEST_ROOT/logs"
fi
# A dry run works on a sandbox copy of state/ (state/dry-run/), so all state logic runs for real
# while the real state, GitHub and T3 stay untouched.
WORK_STATE_DIR="$STATE_DIR"
if [[ $DRY_RUN == 1 ]]; then
  WORK_STATE_DIR="${DRY_SANDBOX:-$STATE_DIR/dry-run}"
  mkdir -p "$WORK_STATE_DIR/issues" "$WORK_STATE_DIR/history"
  # Only the outermost dry-run process (not agentctl calls it makes) resets the sandbox.
  if [[ -z "${AGENTLOOP_SANDBOX_READY:-}" ]]; then
    export AGENTLOOP_SANDBOX_READY=1
    SANDBOX_FRESH=1
    old="$WORK_STATE_DIR/history/previous-$(date -u +%Y%m%dT%H%M%S%N)"
    for f in "$WORK_STATE_DIR"/current.json "$WORK_STATE_DIR"/ids.json "$WORK_STATE_DIR"/todo_seen.json "$WORK_STATE_DIR"/issues/*; do
      [[ -e "$f" ]] || continue
      mkdir -p "$old"
      mv "$f" "$old/"
    done
    if [[ -z "${AGENTLOOP_FIXTURE:-}" ]]; then
      for f in "$STATE_DIR"/issues/*.json "$STATE_DIR"/current.json "$STATE_DIR"/ids.json "$STATE_DIR"/todo_seen.json; do
        [[ -e "$f" ]] || continue
        case "$f" in
          */issues/*) cp "$f" "$WORK_STATE_DIR/issues/" ;;
          *) cp "$f" "$WORK_STATE_DIR/" ;;
        esac
      done
    fi
  fi
fi
ISSUE_STATE_DIR="$WORK_STATE_DIR/issues"
HISTORY_DIR="$WORK_STATE_DIR/history"
CURRENT_FILE="$WORK_STATE_DIR/current.json"
IDS_FILE="$WORK_STATE_DIR/ids.json"
PLACEHOLDER="__FILL_AFTER_GH_LOGIN__"
STATUS_MARKER="<!-- agent-loop:status -->"
LABEL_IN_PROGRESS="agent:in-progress"
LABEL_FAILED="agent:failed"
NOT_STARTED_LINE="❌ Not started: add exactly one effort label (effort:low / medium / high / xhigh / max), remove agent:failed, move back to Todo."
PROMOTE_BRANCH=${PROMOTE_BRANCH:-main}
mkdir -p "$ISSUE_STATE_DIR" "$HISTORY_DIR" "$LOG_DIR"

read -r -a T3 <<<"$T3_CMD"

# Prefer the apt-managed gh (cli.github.com packages) when installed; both share ~/.config/gh.
GH_BIN=$(command -v gh || true)
[[ -x /usr/bin/gh ]] && GH_BIN=/usr/bin/gh
# Macserver is on Wi-Fi that sometimes drops packets: retry only failures to *connect* (the
# request never reached GitHub, so a retry can't duplicate a write), up to 4 tries.
gh() {
  local attempt=1 rc errf
  errf=$(mktemp)
  while :; do
    if "$GH_BIN" "$@" 2>"$errf"; then
      rm -f "$errf"
      return 0
    fi
    rc=$?
    if ((attempt < 4)) && grep -qiE 'error connecting to|dial tcp|TLS handshake timeout' "$errf"; then
      log "gh: cannot reach GitHub (attempt $attempt), retrying in $((attempt * 15))s"
      sleep $((attempt * 15))
      attempt=$((attempt + 1))
      continue
    fi
    cat "$errf" >&2
    rm -f "$errf"
    return "$rc"
  done
}

# ---------------------------------------------------------------------------------------------
# Logging and time
# ---------------------------------------------------------------------------------------------
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

log() {
  local line
  line="[$(date -u +%Y-%m-%dT%H:%M:%SZ)]${LOG_TAG:+ [$LOG_TAG]}$([[ $DRY_RUN == 1 ]] && echo ' [dry-run]' || true) $*"
  echo "$line" >>"$LOG_DIR/$(date -u +%F).log"
  echo "$line" >&2
}

die() { log "ERROR: $*"; exit 1; }

# ISO-8601 (UTC) -> "04 Dec 2026, 09:15 IST"
ist() { TZ="$TZ_DISPLAY" date -d "$1" '+%d %b %Y, %H:%M IST'; }

epoch() { date -u -d "$1" +%s; }

placeholders_left() { grep -Eq "^[A-Z_]+=.*$PLACEHOLDER" "$LOOP_DIR/config.env"; }

# ---------------------------------------------------------------------------------------------
# GitHub helpers
# ---------------------------------------------------------------------------------------------
repo_slug() { echo "$GH_USER/$ISSUES_REPO"; }

# gh_graphql <query> [gh api -F/-f args...]
gh_graphql() {
  local query=$1
  shift
  gh api graphql -H "GraphQL-Features: issue_types" -f query="$query" "$@"
}

# Resolves and caches the project node id, Status field id and option ids in state/ids.json.
# Re-resolves when config.env changes (project number or status names).
ids_cache() {
  local want
  want=$(jq -nc --arg user "$GH_USER" --arg num "$PROJECT_NUMBER" \
    --arg todo "$STATUS_TODO" --arg prog "$STATUS_IN_PROGRESS" \
    --arg "done" "$STATUS_DONE" --arg failed "$STATUS_FAILED" --arg backlog "$STATUS_BACKLOG" \
    '{user:$user, number:$num, statuses:[$todo,$prog,$done,$failed,$backlog]}')
  if [[ -s "$IDS_FILE" ]] && [[ $(jq -c '.key' "$IDS_FILE") == "$want" ]]; then
    return 0
  fi
  local data
  data=$(gh_graphql 'query($login:String!,$number:Int!){user(login:$login){projectV2(number:$number){
      id title field(name:"Status"){... on ProjectV2SingleSelectField{id options{id name}}}}}}' \
    -f login="$GH_USER" -F number="$PROJECT_NUMBER") || die "ids_cache: GraphQL query failed"
  local resolved
  resolved=$(jq -c --argjson key "$want" '
      .data.user.projectV2 as $p
      | {key:$key, project_id:$p.id, project_title:$p.title, status_field_id:$p.field.id,
         options:($p.field.options | map({(.name):.id}) | add)}' <<<"$data")
  local missing
  missing=$(jq -r '.key.statuses[] as $s | select(.options[$s] == null) | $s' <<<"$resolved")
  [[ -z "$missing" ]] || die "ids_cache: Status options missing on the board: $missing"
  [[ $(jq -r '.project_id' <<<"$resolved") != null ]] || die "ids_cache: project $PROJECT_NUMBER not found"
  echo "$resolved" >"$IDS_FILE"
  log "ids_cache: cached ids for project #$PROJECT_NUMBER ($(jq -r .project_title <<<"$resolved"))"
}

ids_get() { jq -r "$1" "$IDS_FILE"; }

# project_item <issue_number>: prints "<item id>\t<current status name>" for the issue on the board.
project_item() {
  local n=$1 data pid
  pid=$(ids_get .project_id)
  data=$(gh_graphql 'query($owner:String!,$repo:String!,$n:Int!){repository(owner:$owner,name:$repo){
      issue(number:$n){projectItems(first:50){nodes{id project{id}
        fieldValueByName(name:"Status"){... on ProjectV2ItemFieldSingleSelectValue{name}}}}}}}' \
    -f owner="$GH_USER" -f repo="$ISSUES_REPO" -F n="$n")
  jq -r --arg pid "$pid" '.data.repository.issue.projectItems.nodes[]
      | select(.project.id == $pid) | [.id, (.fieldValueByName.name // "")] | @tsv' <<<"$data" | head -1
}

# set_status <issue_number> <option name>
set_status() {
  local n=$1 option=$2 item current option_id
  ids_cache
  IFS=$'\t' read -r item current < <(project_item "$n") || true
  [[ -n "${item:-}" ]] || { log "set_status: #$n is not on project #$PROJECT_NUMBER"; return 1; }
  if [[ "$current" == "$option" ]]; then
    log "set_status: #$n already '$option'"
    return 0
  fi
  option_id=$(ids_get ".options[\"$option\"]")
  [[ -n "$option_id" && "$option_id" != null ]] || die "set_status: no option id for '$option'"
  if [[ $DRY_RUN == 1 ]]; then
    log "set_status: would move #$n '$current' -> '$option'"
    return 0
  fi
  gh project item-edit --id "$item" --project-id "$(ids_get .project_id)" \
    --field-id "$(ids_get .status_field_id)" --single-select-option-id "$option_id" >/dev/null
  log "set_status: #$n '$current' -> '$option'"
}

issue_labels() { gh issue view "$1" --repo "$(repo_slug)" --json labels --jq '.labels[].name'; }

issue_gh_state() { gh issue view "$1" --repo "$(repo_slug)" --json state --jq .state; }

has_label() { issue_labels "$1" | grep -Fxq "$2"; }

ensure_label_exists() {
  local name=$1 color=$2 desc=$3
  if gh label list --repo "$(repo_slug)" --limit 200 --json name --jq '.[].name' | grep -Fxq "$name"; then
    return 0
  fi
  [[ $DRY_RUN == 1 ]] && { log "would create label $name"; return 0; }
  gh label create "$name" --repo "$(repo_slug)" --color "$color" --description "$desc" >/dev/null
  log "created label $name"
}

add_label() {
  local n=$1 label=$2
  if has_label "$n" "$label"; then return 0; fi
  [[ $DRY_RUN == 1 ]] && { log "would add label $label to #$n"; return 0; }
  case "$label" in
    "$LABEL_IN_PROGRESS") ensure_label_exists "$label" FBCA04 "The Macserver bug-fix agent is working on this" ;;
    "$LABEL_FAILED") ensure_label_exists "$label" D73A4A "The Macserver bug-fix agent could not complete this" ;;
    "$LABEL_OWNER_ACTION") ensure_label_exists "$label" 0E8A16 "Needs an action only the repo owner can do" ;;
    type:task) ensure_label_exists "$label" C5DEF5 "Task (the repo has no Task issue type)" ;;
  esac
  gh issue edit "$n" --repo "$(repo_slug)" --add-label "$label" >/dev/null
  log "label: added $label to #$n"
}

remove_label() {
  local n=$1 label=$2
  if ! has_label "$n" "$label"; then return 0; fi
  [[ $DRY_RUN == 1 ]] && { log "would remove label $label from #$n"; return 0; }
  gh issue edit "$n" --repo "$(repo_slug)" --remove-label "$label" >/dev/null
  log "label: removed $label from #$n"
}

# ---------------------------------------------------------------------------------------------
# Owner-action task issues (agentctl.sh handoff); replaced by fixture stubs in offline tests
# ---------------------------------------------------------------------------------------------
# owner_task_search <issue> <spec|action>: the open owner-action task of that kind (a "Spec needed"
# task, or any other) that follows up this issue, if any.
owner_task_search() {
  gh issue list --repo "$(repo_slug)" --label "$LABEL_OWNER_ACTION" --state open --limit 100 \
    --json number,title,body | jq -r --arg n "$1" --arg kind "$2" '[.[]
      | select(.body | test("Follow-up from:\\*\\* #" + $n + "\\b"))
      | select((.title | startswith("[Owner action] Spec needed for #")) == ($kind == "spec"))][0].number // empty'
}

# owner_task_create <title> <body file>: prints the new issue's number.
owner_task_create() {
  if [[ $DRY_RUN == 1 ]]; then
    log "would create owner-action task \"$1\" assigned to $OWNER_LOGIN"
    echo 0
    return 0
  fi
  local url
  url=$(gh issue create --repo "$(repo_slug)" --title "$1" --body-file "$2" \
    --assignee "$OWNER_LOGIN" --label "$LABEL_OWNER_ACTION")
  echo "${url##*/}"
}

# owner_task_update <m> <title> <body file>
owner_task_update() {
  if [[ $DRY_RUN == 1 ]]; then
    log "would update owner-action task #$1 (title, body, assignee $OWNER_LOGIN)"
    return 0
  fi
  gh issue edit "$1" --repo "$(repo_slug)" --title "$2" --body-file "$3" --add-assignee "$OWNER_LOGIN" >/dev/null
}

# owner_task_set_type <m>: sets the TASK_ISSUE_TYPE issue type; fails if the repo has no such type.
owner_task_set_type() {
  local type_id issue_id
  type_id=$(gh_graphql 'query($o:String!,$r:String!){repository(owner:$o,name:$r){issueTypes(first:50){nodes{id name isEnabled}}}}' \
    -f o="$GH_USER" -f r="$ISSUES_REPO" | jq -r --arg t "$TASK_ISSUE_TYPE" \
    '[.data.repository.issueTypes.nodes[]? | select(.name == $t and .isEnabled)][0].id // empty')
  [[ -n "$type_id" ]] || return 1
  if [[ $DRY_RUN == 1 ]]; then
    log "would set issue type $TASK_ISSUE_TYPE on #$1"
    return 0
  fi
  issue_id=$(gh issue view "$1" --repo "$(repo_slug)" --json id --jq .id)
  gh_graphql 'mutation($i:ID!,$t:ID!){updateIssueIssueType(input:{issueId:$i,issueTypeId:$t}){issue{number}}}' \
    -f i="$issue_id" -f t="$type_id" >/dev/null
}

# project_add_issue <m>: puts the issue on the board (a no-op when it's already there).
project_add_issue() {
  if [[ $DRY_RUN == 1 ]]; then
    log "would add #$1 to project #$PROJECT_NUMBER"
    return 0
  fi
  gh project item-add "$PROJECT_NUMBER" --owner "$GH_USER" \
    --url "https://github.com/$(repo_slug)/issues/$1" >/dev/null
}

# ---------------------------------------------------------------------------------------------
# Per-issue state (state/issues/<n>.json), guarded by a per-issue flock
# ---------------------------------------------------------------------------------------------
issue_file() { echo "$ISSUE_STATE_DIR/$1.json"; }

issue_state() {
  local f
  f=$(issue_file "$1")
  if [[ -s "$f" ]]; then cat "$f"; else jq -nc --argjson n "$1" '{n:$n, timeline:[]}'; fi
}

# issue_update <n> <jq filter> [jq args...]: applies the filter to the state file, atomically.
issue_update() {
  local n=$1 filter=$2
  shift 2
  local f tmp
  f=$(issue_file "$n")
  tmp="$f.tmp.$$"
  issue_state "$n" | jq "$@" --arg now "$(now_iso)" "$filter" >"$tmp"
  mv "$tmp" "$f"
}

# Serialises everything that touches one issue. The poller holds this lock from thread start until
# its pickup updates are done (AGENTLOOP_LOCK_HELD=<n> for its own agentctl calls), so a fast
# thread's agentctl calls wait their turn instead of interleaving.
with_issue_lock() {
  local n=$1
  shift
  if [[ "${AGENTLOOP_LOCK_HELD:-}" == "$n" ]]; then
    "$@"
    return
  fi
  (
    flock -w 1800 9 || die "could not lock issue #$n state"
    # Nested agentctl calls (e.g. the recovery's final fail) run under this same lock.
    # shellcheck disable=SC2030 # on purpose: only inside this locked subshell
    export AGENTLOOP_LOCK_HELD=$n
    "$@"
  ) 9>"$ISSUE_STATE_DIR/$n.lock"
}

# ---------------------------------------------------------------------------------------------
# The single status comment
# ---------------------------------------------------------------------------------------------
render_comment() {
  local state=$1 status_line type agent_name
  type=$(jq -r '.type // "Bug"' <<<"$state")
  agent_name=$(type_get "$type" agent_name)
  status_line=$(jq -r '.status // "picked"' <<<"$state")
  case "$status_line" in
    picked) status_line="🟡 Picked up$(jq -r 'if .effort then " · effort: " + .effort else "" end' <<<"$state")" ;;
    working) status_line="🔵 Working on it" ;;
    paused) status_line="⏸️ Paused: usage limit, resumes at $(ist "$(jq -r .paused_until <<<"$state")")" ;;
    recovering) status_line=$(jq -r --arg m "${RECOVERY_MAX_ATTEMPTS:-3}" '"🔁 Interrupted by an infrastructure failure (\(.recovery.reason // "unknown")): waiting for automatic recovery, attempt \((.recovery.attempts // 0) + 1) of \($m)"' <<<"$state")
      status_line+=" from $(ist "$(jq -r '.recovery.next_at // .recovery.failed_at' <<<"$state")") once the network answers" ;;
    handed_off) status_line="➡️ Handed off: needs owner action. See #$(jq -r .task_number <<<"$state")" ;;
    waiting_spec) status_line="➡️ Waiting for spec: see #$(jq -r .task_number <<<"$state")" ;;
    completed)
      status_line="✅ Completed"
      [[ -n $(jq -r '.task_number // empty' <<<"$state") ]] &&
        status_line="✅ Completed. Owner action required to take effect: #$(jq -r .task_number <<<"$state")"
      ;;
    failed) status_line="❌ Could not complete" ;;
    not_started) status_line=$(jq -r --arg d "$NOT_STARTED_LINE" '.not_started_line // $d' <<<"$state") ;;
  esac
  local owner_row=""
  if [[ -n $(jq -r '.task_number // empty' <<<"$state") ]]; then
    owner_row=$(jq -r '"| Owner action | #\(.task_number) \(.task_title // "" | gsub("\\|"; "/")) |"' <<<"$state")
  fi
  local timeline
  timeline=$(jq -r '.timeline[] | "\(.t)\t\(.text)"' <<<"$state" | while IFS=$'\t' read -r t text; do
    printf -- '- %s %s\n' "$(ist "$t")" "$text"
  done)
  local effort_row=""
  if [[ -n $(jq -r '.effort // empty' <<<"$state") ]]; then
    effort_row=$(jq -r '"| Effort | \(.effort) (label effort:\(.effort), set by a human) |"' <<<"$state")
  fi
  # The account that runs the issue; state from before accounts existed means main.
  local account_row=""
  if [[ -n $(jq -r '.account_name // .thread_id // empty' <<<"$state") ]]; then
    account_row=$(jq -r '"| Account | \(.account_name // "Main" | gsub("\\|"; "/")) |"' <<<"$state")
  fi
  local requirements_row=""
  if [[ $(type_get "$type" requirements_row) == true ]]; then
    requirements_row="| Requirements | $(jq -r '.requirements // "pending"' <<<"$state") |"
  fi
  local reason_row=""
  if [[ $(jq -r '.status' <<<"$state") == failed ]]; then
    reason_row="| Reason | $(jq -r '.reason // "—"' <<<"$state" | tr '\n' ' ') |"
  fi
  # Optional rows that are empty leave blank lines, which would split the table: drop those.
  awk '{ l[NR] = $0 } END { last = ""; for (i = 1; i <= NR; i++) {
      if (l[i] == "") { j = i; while (j <= NR && l[j] == "") j++; if (last ~ /^\|/ && l[j] ~ /^\|/) { i = j - 1; continue } }
      print l[i]; last = l[i] } }' <<EOF
$STATUS_MARKER
### 🤖 Macserver: ${agent_name:-bug-fix agent}
**Status:** $status_line
**Current step:** $(jq -r '.step // "Picked up by Macserver"' <<<"$state")

| | |
|---|---|
| T3 thread | $(jq -r '.thread_id // "—"' <<<"$state") |
${effort_row}
${account_row}
| Branch | \`$(jq -r '.branch // "—"' <<<"$state")\` |
| Web PR → $BASE_BRANCH | $(jq -r '.web_pr // "—"' <<<"$state") |
| Web PR → $PROMOTE_BRANCH | $(promote_cell web "$state") |
| API PR → $BASE_BRANCH | $(jq -r '.api_pr // "—"' <<<"$state") |
| API PR → $PROMOTE_BRANCH | $(promote_cell api "$state") |
| CI | $(jq -r '.ci // "pending"' <<<"$state") |
| Local verification | $(jq -r 'if .verified then "passed: \(.verified)" else "pending" end' <<<"$state") |
${requirements_row}
${owner_row}
${reason_row}

<details><summary>Timeline</summary>

${timeline}
</details>

_Last updated: $(ist "$(now_iso)")_
EOF
}

# promote_cell <web|api> <state json>: the develop -> main promotion of that repo, for the comment.
promote_cell() {
  jq -r --arg w "$1" '.promote[$w] // null
    | if . == null then "—"
      elif .state == "skipped" then "skipped: \(.note // "no difference")"
      else "\(.pr // "—") (\(.state))" end' <<<"$2"
}

# Finds this loop's status comment on the issue by its hidden marker; prints its id or nothing.
find_status_comment() {
  local n=$1
  gh api "repos/$(repo_slug)/issues/$n/comments" --paginate \
    --jq "[.[] | select(.user.login == \"$GH_USER\" and (.body | startswith(\"$STATUS_MARKER\")))][0].id // empty" |
    head -1
}

# sync_comment <n>: creates the status comment once, then always edits it in place.
sync_comment() {
  local n=$1 state body cid
  state=$(issue_state "$n")
  body=$(render_comment "$state")
  if [[ $DRY_RUN == 1 ]]; then
    log "would update the status comment on #$n:"
    printf '%s\n' "$body" >&2
    return 0
  fi
  cid=$(jq -r '.comment_id // empty' <<<"$state")
  if [[ -z "$cid" ]]; then
    cid=$(find_status_comment "$n")
    [[ -n "$cid" ]] && issue_update "$n" '.comment_id = ($cid|tonumber)' --arg cid "$cid"
  fi
  if [[ -n "$cid" ]]; then
    gh api -X PATCH "repos/$(repo_slug)/issues/comments/$cid" -f body="$body" >/dev/null
    log "comment: edited $cid on #$n"
  else
    local url
    url=$(gh issue comment "$n" --repo "$(repo_slug)" --body "$body")
    cid=${url##*issuecomment-}
    [[ "$cid" =~ ^[0-9]+$ ]] || cid=$(find_status_comment "$n")
    issue_update "$n" '.comment_id = ($cid|tonumber)' --arg cid "$cid"
    log "comment: created $cid on #$n"
  fi
}

# ---------------------------------------------------------------------------------------------
# current.json: the one issue in flight. "Clearing" archives it to state/history/ (no deletes).
# ---------------------------------------------------------------------------------------------
current_n() { [[ -s "$CURRENT_FILE" ]] && jq -r '.n' "$CURRENT_FILE" || true; }

clear_current_if() {
  local n=$1
  [[ -s "$CURRENT_FILE" ]] || return 0
  if [[ "$(current_n)" != "$n" ]]; then
    log "current.json belongs to #$(current_n), not #$n; leaving it"
    return 0
  fi
  mv "$CURRENT_FILE" "$HISTORY_DIR/$n-$(date -u +%Y%m%dT%H%M%SZ).json"
  log "current.json for #$n archived to $HISTORY_DIR/"
}

current_update() {
  local filter=$1
  shift
  local tmp="$CURRENT_FILE.tmp.$$"
  jq "$@" --arg now "$(now_iso)" "$filter" "$CURRENT_FILE" >"$tmp"
  mv "$tmp" "$CURRENT_FILE"
}

# ---------------------------------------------------------------------------------------------
# Thinking effort (only from the issue's effort:<level> label), the spec gate check, and earlier
# attempts' findings
# ---------------------------------------------------------------------------------------------
read -r -a EFFORTS <<<"${EFFORT_LEVELS:-low medium high xhigh max}"

effort_valid() { local e; for e in "${EFFORTS[@]}"; do [[ "$e" == "$1" ]] && return 0; done; return 1; }

# effort_from_labels <labels, one per line>: prints the level when there is exactly one effort:*
# label and its level is known; otherwise prints what was found ("none", or the labels) and fails.
effort_from_labels() {
  local -a found
  mapfile -t found < <(grep -E '^effort:' <<<"$1" || true)
  if ((${#found[@]} == 1)) && effort_valid "${found[0]#effort:}"; then
    echo "${found[0]#effort:}"
    return 0
  fi
  local joined
  joined=$(IFS=,; echo "${found[*]}")
  if ((${#found[@]} == 0)); then echo "none"; else echo "${joined//,/, }"; fi
  return 1
}

# t3_effort <thread id>: what the started thread really runs at. Prints
# {"record":..,"process":..,"env":..,"instance":..,"configDir":..,"sessionId":..} from T3's run record
# and the live model process (effort, provider instance, CLAUDE_CONFIG_DIR).
t3_effort() { node "$LOOP/lib/t3-effort.mjs" "$1" "$T3_STATE_DB" "${2:-90}"; }

# fetch_attachments <n> <body>: downloads the files attached to the issue description (GitHub
# user-attachments links) into $ISSUE_STATE_DIR/<n>-attachments/ and extracts any .zip there.
# Best effort: a failed download is logged and skipped. Prints the folder.
fetch_attachments() {
  local n=$1 body=$2 dir url name
  dir="$ISSUE_STATE_DIR/$n-attachments"
  mkdir -p "$dir"
  while read -r url; do
    [[ -n "$url" ]] || continue
    name=$(basename "${url%%\?*}")
    [[ -s "$dir/$name" ]] && continue
    if curl -fsSL --retry 4 --retry-all-errors --max-time 120 -H "Authorization: token $(gh auth token)" \
      -o "$dir/$name.part" "$url"; then
      mv "$dir/$name.part" "$dir/$name"
      if [[ "$name" == *.zip ]]; then
        python3 -I -m zipfile -e "$dir/$name" "$dir/${name%.zip}" || log "#$n: couldn't extract $name"
      fi
      log "#$n: attachment $name downloaded"
    else
      rm -f "$dir/$name.part"
      log "#$n: couldn't download attachment $url"
    fi
  done < <(grep -oE 'https://(github\.com/user-attachments/(files|assets)|private-user-images\.githubusercontent\.com|user-images\.githubusercontent\.com)/[^ )">]+' <<<"$body" | sort -u)
  echo "$dir"
}

# attachments_text <dir>: the text files in it, inlined (capped), and the other files listed.
attachments_text() {
  local dir=$1 f rel total=0 size
  [[ -d "$dir" ]] || return 0
  while IFS= read -r -d '' f; do
    rel=${f#"$dir"/}
    if [[ "$f" == *.zip ]]; then continue; fi
    if [[ "$f" =~ \.(md|markdown|txt|html?|css|js|jsx|ts|tsx|json|ya?ml|csv|sql|svg)$ ]] && ((total < 400000)); then
      size=$(wc -c <"$f")
      echo "===== Attached file: $rel ($size bytes) ====="
      head -c 150000 "$f"
      ((size > 150000)) && echo "[... truncated ...]"
      echo
      total=$((total + size))
    else
      echo "===== Attached file: $rel (binary or not inlined; the feature thread can open it) ====="
    fi
  done < <(find "$dir" -type f ! -name '*.part' -print0 | sort -z)
}

# triage_issue <n> <title> <type>: the spec gate check for a spec_gate type: one tool-less
# `claude -p` call with the type's triage_prompt; prints {"spec_sufficient":bool,"missing":[...]}
# or fails. It never decides effort. Files attached to the description count as part of the spec.
triage_issue() {
  local n=$1 title=$2 type=$3 tpl issue files prompt out schema att
  tpl=$(type_get "$type" triage_prompt)
  [[ -n "$tpl" ]] || return 1
  issue=$(gh issue view "$n" --repo "$(repo_slug)" --json body,labels     --jq '"Labels: " + ([.labels[].name] | join(", ")) + "\n\n" + .body') || return 1
  att=$(attachments_text "$(fetch_attachments "$n" "$issue")" | sed 's/{{/{ {/g')
  [[ -n "$att" ]] || att="(none)"
  files=$(for r in $REPOS; do git -C "$WORKSPACE/$r" ls-files | sed "s|^|$r/|"; done |
    grep -vE '(^|/)(node_modules|dist|vendor)/|\.(png|jpe?g|svg|ico|webp)$|pnpm-lock\.yaml$|go\.sum$' | head -1500)
  prompt=$(jq -Rrs --arg N "$n" --arg TITLE "$title" --arg FILES "$files" --arg ISSUE "$issue" '
    gsub("\\{\\{N\\}\\}"; $N) | gsub("\\{\\{TITLE\\}\\}"; $TITLE) | gsub("\\{\\{FILES\\}\\}"; $FILES)
    | gsub("\\{\\{ISSUE\\}\\}"; $ISSUE)' "$LOOP/$tpl")
  # Attachments go in last, with "{{" defused, so their text can't fake a placeholder.
  prompt=$(jq -Rrs --arg A "$att" 'gsub("\\{\\{ATTACHMENTS\\}\\}"; $A)' <<<"$prompt")
  schema='{"type":"object","properties":{"spec_sufficient":{"type":"boolean"},"missing":{"type":"array","items":{"type":"string"}}},"required":["spec_sufficient","missing"],"additionalProperties":false}'
  out=$(cd "$WORK_STATE_DIR" && account_cmd timeout 600 "$TRIAGE_CMD" -p --model "$TRIAGE_MODEL" --effort "$TRIAGE_EFFORT" \
    --tools "" --strict-mcp-config --no-session-persistence --output-format json --json-schema "$schema" \
    <<<"$prompt" 2>/dev/null) || return 1
  jq -ec '.structured_output | select(.spec_sufficient | type == "boolean") | {spec_sufficient, missing:(.missing // [])}' <<<"$out"
}

# account_cmd <command...>: runs it on the issue's Claude account (ACCOUNT_DIR, set by the poller from
# `accounts.sh pick`). Claude's default folder (main) runs it exactly as before; any other account
# gets its CLAUDE_CONFIG_DIR, with the variables that would override that login removed.
account_cmd() {
  if [[ -z "${ACCOUNT_DIR:-}" ]]; then
    "$@"
  else
    env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR="$ACCOUNT_DIR" "$@"
  fi
}

# previous_findings <n>: earlier attempts' outcomes and saved RCA notes, for the next prompt.
previous_findings() {
  local n=$1 state count i notes
  state=$(issue_state "$n")
  count=$(jq '(.attempts // []) | length' <<<"$state")
  if ((count == 0)); then
    echo "None recorded: this is the first loop attempt (step 1 still checks for earlier PRs)."
    return 0
  fi
  for ((i = 0; i < count; i++)); do
    jq -r --argjson i "$i" '.attempts[$i] | "--- Earlier attempt \(.attempt) (effort \(.effort), thread \(.thread_id), \(.t)): \(.kind) failure: \(.reason)"' <<<"$state"
    notes=$(jq -r --argjson i "$i" '.attempts[$i].notes // empty' <<<"$state")
    if [[ -n "$notes" && -s "$notes" ]]; then
      echo "RCA notes from that attempt:"
      head -c 12000 "$notes"
      echo
    else
      echo "(no RCA notes were saved)"
    fi
  done
}

# ---------------------------------------------------------------------------------------------
# T3, git and project reads (replaced by fixture stubs in offline tests)
# ---------------------------------------------------------------------------------------------
t3() { (cd "$WORKSPACE" && timeout 180 "${T3[@]}" "$@"); }

t3_reachable() { t3 thread list --json --project "$WORKSPACE" >/dev/null 2>&1; }

t3_thread_show() { t3 thread show "$1" --json --messages 0 2>/dev/null; }

# Loop threads (title "<thread_prefix>..." of any registered type) in the workspace project that are
# still doing work.
t3_active_loop_threads() {
  local prefixes
  prefixes=$(jq -c '[to_entries[] | select(.key | startswith("_") | not) | .value.thread_prefix]' "$TYPES_FILE")
  t3 thread list --json --project "$WORKSPACE" 2>/dev/null | jq -r --argjson p "$prefixes" '.[]
    | select((.title as $t | any($p[]; . as $x | $t | startswith($x)))
        and (.status | IN("preparing","queued","starting","running","waiting")))
    | .threadId'
}

t3_send() { t3 thread send "$1" "$2" >/dev/null; }

# simulated_start: offline tests only (fixture-stubs.sh) print the thread id of a pretend start, so
# the pickup and the effort and account checks run too. A real run never simulates.
simulated_start() { return 1; }

# stop_thread <thread id> <n>: the CLI has no interrupt, so tell a stalled thread to stand down.
# Only for threads still running: a message to a finished thread would start a new turn.
stop_thread() {
  local tid=$1 n=$2
  local msg="STOP: issue #$n was marked failed by the loop. Don't commit, push, open or merge any PRs. Check out $BASE_BRANCH in both repos and end."
  if [[ $DRY_RUN == 1 ]]; then
    log "would send STOP to thread $tid for #$n: $msg"
  elif t3_send "$tid" "$msg"; then
    # The STOP starts a turn: recover.sh must not take it for a resume by hand.
    issue_update "$n" '.stop_sent_at = $now'
    log "sent STOP to thread $tid for #$n"
  else
    log "could not send STOP to thread $tid for #$n"
  fi
}

repo_dirty() { [[ -n "$(git -C "$WORKSPACE/$1" status --porcelain)" ]]; }

# branch_last_commit <repo> <branch>: epoch of the newest commit on the local or remote-tracking
# branch (0 if neither exists). No fetch: the thread works in this same workspace.
branch_last_commit() {
  local ref t max=0
  for ref in "$2" "origin/$2"; do
    t=$(git -C "$WORKSPACE/$1" log -1 --format=%ct "$ref" -- 2>/dev/null) || continue
    if [[ "$t" =~ ^[0-9]+$ ]] && ((t > max)); then max=$t; fi
  done
  echo "$max"
}

# All items of the board, every page, as one JSON array of item nodes.
fetch_project_items() {
  local cursor="" page items="[]"
  while :; do
    local args=(-f login="$GH_USER" -F number="$PROJECT_NUMBER")
    [[ -n "$cursor" ]] && args+=(-f cursor="$cursor")
    page=$(gh_graphql 'query($login:String!,$number:Int!,$cursor:String){user(login:$login){
        projectV2(number:$number){items(first:100,after:$cursor){pageInfo{hasNextPage endCursor}
          nodes{id fieldValueByName(name:"Status"){... on ProjectV2ItemFieldSingleSelectValue{name}}
            content{__typename ... on Issue{number title url state createdAt issueType{name}
              repository{nameWithOwner} labels(first:50){nodes{name}}}}}}}}}' "${args[@]}") || return 1
    items=$(jq -c --argjson acc "$items" '$acc + .data.user.projectV2.items.nodes' <<<"$page")
    [[ $(jq -r '.data.user.projectV2.items.pageInfo.hasNextPage' <<<"$page") == true ]] || break
    cursor=$(jq -r '.data.user.projectV2.items.pageInfo.endCursor' <<<"$page")
  done
  echo "$items"
}

# ---------------------------------------------------------------------------------------------
# Promotion develop -> main (agentctl.sh promote); replaced by fixture stubs in offline tests
# ---------------------------------------------------------------------------------------------
pr_slug_of() { sed -E 's|^https://github.com/([^/]+/[^/]+)/pull/.*|\1|' <<<"$1"; }

# pr_state <pr url>: OPEN | CLOSED | MERGED
pr_state() { gh pr view "$1" --repo "$(pr_slug_of "$1")" --json state --jq .state; }

# promote_diff <repo>: "none" when $PROMOTE_BRANCH already has everything on $BASE_BRANCH (no
# commits to bring over, or identical trees), else "changes". Fetches only remote-tracking refs.
promote_diff() {
  local dir="$WORKSPACE/$1"
  git -C "$dir" fetch -q origin "$BASE_BRANCH" "$PROMOTE_BRANCH" || return 1
  if [[ $(git -C "$dir" rev-list --count "origin/$PROMOTE_BRANCH..origin/$BASE_BRANCH") == 0 ]] ||
    git -C "$dir" diff --quiet "origin/$PROMOTE_BRANCH" "origin/$BASE_BRANCH"; then
    echo none
  else
    echo changes
  fi
}

# promote_open <repo> <title> <body file>: prints the url of the open $BASE_BRANCH -> $PROMOTE_BRANCH
# PR, reusing one that's already open.
promote_open() {
  local slug="$GH_USER/$1" url
  url=$(gh pr list --repo "$slug" --base "$PROMOTE_BRANCH" --head "$BASE_BRANCH" --state open \
    --json url --jq '.[0].url // empty') || return 1
  if [[ -z "$url" ]]; then
    url=$(gh pr create --repo "$slug" --base "$PROMOTE_BRANCH" --head "$BASE_BRANCH" --title "$2" --body-file "$3") || return 1
  fi
  [[ "$url" =~ ^https://github\.com/.+/pull/[0-9]+$ ]] || return 1
  echo "$url"
}

# repo_has_workflows <repo>: true when the repo has at least one GitHub Actions workflow.
repo_has_workflows() {
  local count
  count=$(gh api "repos/$GH_USER/$1/actions/workflows" --jq .total_count) || return 0
  ((count > 0))
}

# promote_auto <pr url>: asks GitHub to merge (merge commit) once CI is green; fails when the repo
# doesn't allow auto-merge.
promote_auto() { gh pr merge "$1" --repo "$(pr_slug_of "$1")" --auto --merge >/dev/null; }

# promote_merge <pr url>: merges now, with a merge commit (never squash or rebase).
promote_merge() { gh pr merge "$1" --repo "$(pr_slug_of "$1")" --merge >/dev/null; }

# promote_status <pr url>: {"state":OPEN|CLOSED|MERGED,"mergeable":MERGEABLE|CONFLICTING|UNKNOWN,
# "checks":"none|pending|green|failed","failed":"<names>"}
promote_status() {
  gh pr view "$1" --repo "$(pr_slug_of "$1")" --json state,mergeable,statusCheckRollup | jq -c '
    [.statusCheckRollup[]? | {name:(.name // .context // "check"),
       s:(if .__typename == "StatusContext" then (.state // "PENDING")
          elif (.status // "") != "COMPLETED" then "PENDING" else (.conclusion // "PENDING") end)}] as $c
    | {state, mergeable,
       checks:(if ($c | length) == 0 then "none"
               elif any($c[]; .s | IN("FAILURE","ERROR","CANCELLED","TIMED_OUT","ACTION_REQUIRED","STARTUP_FAILURE")) then "failed"
               elif all($c[]; .s | IN("SUCCESS","NEUTRAL","SKIPPED")) then "green" else "pending" end),
       failed:([$c[] | select(.s | IN("FAILURE","ERROR","CANCELLED","TIMED_OUT","ACTION_REQUIRED","STARTUP_FAILURE")) | .name] | join(", "))}'
}

# shellcheck source=recovery.sh
source "$LOOP_DIR/lib/recovery.sh"

# Offline tests: `--dry-run --fixture <json>` replaces every GitHub read with fixture data.
if [[ $DRY_RUN == 1 && -n "${AGENTLOOP_FIXTURE:-}" ]]; then
  # shellcheck source=fixture-stubs.sh
  source "$LOOP_DIR/lib/fixture-stubs.sh"
fi
# tests/test-recovery.sh: stubs for gh, T3, the network and the clock (never in a real run).
if [[ -n "${AGENTLOOP_TEST_ROOT:-}" && -n "${AGENTLOOP_TEST_STUBS:-}" ]]; then
  # shellcheck source=/dev/null
  source "$AGENTLOOP_TEST_STUBS"
fi
