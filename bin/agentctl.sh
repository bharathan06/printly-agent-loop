#!/bin/bash
# The only way loop threads (bug-fix and feature) and the poller change an issue's loop status on GitHub.
#
#   agentctl.sh step     <n> "<text>"          Working on it + current step + timeline entry
#   agentctl.sh pr       <n> web|api <url>     record a PR url
#   agentctl.sh ci       <n> "<pending|green|no workflows|failed>"
#   agentctl.sh verified <n> "<summary>"       record local verification
#   agentctl.sh requirements <n> <passing> <total>   the Requirements row (features), e.g. 7 7
#   agentctl.sh event    <n> "<text>"          timeline entry only (called by the poller)
#   agentctl.sh paused   <n> "<reset time>"    usage-limit pause (called by the poller)
#   agentctl.sh resumed  <n> "<text>"          back to Working after a pause (called by the poller)
#   agentctl.sh notes    <n> <file>            save this attempt's RCA notes (read by the next attempt)
#   agentctl.sh promote  <n>                   after the develop PRs are merged: per touched repo, a PR
#                        develop -> main merged with a merge commit once CI is green. 0 done (or no
#                        difference), 75 still waiting: run it again, 1 failed: ❌ Blocked, end the run
#   agentctl.sh complete <n>                   ✅, board Done, close issue, clear current (needs promote
#                                              first when a PR was recorded)
#   agentctl.sh handoff  <n> "<task title>" <body file> [--after-merge | --keep-open [--status <name>]]
#                        create/update the owner-action task (type Task, assignee, label, board
#                        Todo), then close the issue like complete: ➡️ handed off, or with
#                        --after-merge ✅ completed + owner action required. --keep-open (the
#                        spec gate) keeps the issue open and moves it to --status (default
#                        Backlog): ➡️ waiting for spec
#   agentctl.sh fail     <n> "<reason>" [final]
#                        ❌, board Blocked, label agent:failed, clear current. Never retried at another
#                        effort (an old "escalate" argument is treated as final)
#   agentctl.sh pickup   <n> <thread> <branch> [retry|-] [<effort>]
#                        🟡 picked up · effort: <level> (called by the poller)
#   agentctl.sh notstarted <n> "<what was found>"
#                        ❌ not started: no/several/unknown effort labels; agent:failed, Blocked (poller)
#   agentctl.sh notstarted-account <n> "<reason>" "<valid labels>"
#                        ❌ not started: the claude:<id> account label can't be used; agent:failed,
#                        Blocked (poller)
#
# Every subcommand re-renders the single status comment and is safe to repeat.
set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"
LOG_TAG="agentctl"

usage() { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[[ $# -ge 2 ]] || usage
cmd=$1
n=$2
shift 2
[[ "$n" =~ ^[0-9]+$ ]] || { echo "issue number must be numeric: $n" >&2; exit 2; }
placeholders_left && [[ $DRY_RUN != 1 ]] && die "config.env still has $PLACEHOLDER values"

# Adds a timeline entry unless the latest one has the same text (keeps repeats idempotent).
TIMELINE='if (.timeline | last | .text) == $text then . else .timeline += [{t:$now, text:$text}] end'

do_step() {
  local text=$1
  issue_update "$n" ".status = \"working\" | .step = \$text | $TIMELINE" --arg text "$text"
  sync_comment "$n"
  log "#$n step: $text"
}

do_pr() {
  local which=$1 url=$2
  [[ "$which" == web || "$which" == api ]] || { echo "pr: expected web|api, got $which" >&2; exit 2; }
  [[ "$url" =~ ^https://github\.com/.+/pull/[0-9]+$ ]] || { echo "pr: not a PR url: $url" >&2; exit 2; }
  issue_update "$n" ".${which}_pr = \$url | (\"Opened \" + \$which + \" PR \" + \$url) as \$text | $TIMELINE" \
    --arg url "$url" --arg which "$which"
  sync_comment "$n"
  log "#$n $which PR: $url"
}

do_ci() {
  local ci=$1
  case "$ci" in pending | green | "no workflows" | failed) ;; *) echo "ci: unknown value '$ci'" >&2; exit 2 ;; esac
  issue_update "$n" ".ci = \$ci | (\"CI: \" + \$ci) as \$text | $TIMELINE" --arg ci "$ci"
  sync_comment "$n"
  log "#$n CI: $ci"
}

do_verified() {
  local summary=$1
  issue_update "$n" ".verified = \$s | (\"Verified locally: \" + \$s) as \$text | $TIMELINE" --arg s "$summary"
  sync_comment "$n"
  log "#$n verified: $summary"
}

do_requirements() {
  local passing=$1 total=$2
  [[ "$passing" =~ ^[0-9]+$ && "$total" =~ ^[0-9]+$ && $passing -le $total && $total -gt 0 ]] ||
    { echo "requirements: expected <passing> <total>, e.g. 7 7" >&2; exit 2; }
  issue_update "$n" '.requirements = ($p + "/" + $t + " passing") | ("Requirements: " + .requirements) as $text | '"$TIMELINE" \
    --arg p "$passing" --arg t "$total"
  sync_comment "$n"
  log "#$n requirements: $passing/$total passing"
}

do_event() {
  issue_update "$n" "$TIMELINE" --arg text "$1"
  sync_comment "$n"
  log "#$n event: $1"
}

do_paused() {
  local reset=$1 reset_iso
  reset_iso=$(date -u -d "$reset" +%Y-%m-%dT%H:%M:%SZ) || { echo "paused: bad time '$reset'" >&2; exit 2; }
  issue_update "$n" ".status = \"paused\" | .paused_until = \$r
      | (\"Paused: usage limit, resumes at \" + \$label) as \$text | $TIMELINE" \
    --arg r "$reset_iso" --arg label "$(ist "$reset_iso")"
  sync_comment "$n"
  log "#$n paused until $reset_iso"
}

do_resumed() {
  local text=${1:-Resumed after usage-limit reset}
  issue_update "$n" ".status = \"working\" | del(.paused_until) | $TIMELINE" --arg text "$text"
  sync_comment "$n"
  log "#$n resumed: $text"
}

do_pickup() {
  local thread=$1 branch=$2 retry=${3:-} effort=${4:-}
  [[ "$retry" == - ]] && retry=""
  local text="Picked up by Macserver"
  [[ -n "$retry" ]] && text="Retry: picked up by Macserver"
  [[ -n "$effort" ]] && text="$text · effort: $effort"
  issue_update "$n" '.status = "picked" | .step = "Picked up by Macserver" | .thread_id = $thread
      | .branch = $branch | del(.reason, .web_pr, .api_pr, .promote, .promote_started, .ci, .verified, .requirements,
          .paused_until, .escalating_to, .task_number, .task_title, .attempts_total, .effort_reason, .not_started_line,
          .recovery, .pending_sync, .stop_sent_at)
      | .attempt = (((.attempts // []) | length) + 1)
      | if $effort == "" then del(.effort) else .effort = $effort end
      | .timeline += [{t:$now, text:$text}]' \
    --arg thread "$thread" --arg branch "$branch" --arg text "$text" --arg effort "$effort"
  sync_comment "$n"
  log "#$n picked up (thread $thread, branch $branch${effort:+ · effort: $effort})"
}

# The effort gate: no thread was started. The owner fixes the labels and moves the issue back.
do_notstarted() {
  local what=$1
  issue_update "$n" '.status = "not_started" | .step = "Not started: needs exactly one effort label"
      | .thread_id = null | .branch = null
      | del(.reason, .web_pr, .api_pr, .promote, .promote_started, .ci, .verified, .requirements, .paused_until,
          .escalating_to, .task_number, .task_title, .effort, .attempts_total, .effort_reason, .not_started_line,
          .account, .account_name)
      | ("Not started: " + $found + ". Needs exactly one effort label.") as $text | '"$TIMELINE" \
    --arg found "$what"
  sync_comment "$n"
  set_status "$n" "$STATUS_FAILED" || log "#$n notstarted: board update failed"
  add_label "$n" "$LABEL_FAILED"
  remove_label "$n" "$LABEL_IN_PROGRESS"
  log "#$n not started: $what"
}

# The account gate: no thread was started. The owner fixes the claude:<id> label and moves it back.
do_notstarted_account() {
  local why=$1 valid=$2
  issue_update "$n" '.status = "not_started" | .step = "Not started: the Claude account label can\u0027t be used"
      | .not_started_line = ("❌ Not started: " + $why + ". Valid account labels: " + $valid
          + " (or none, for the default account). Fix the label, remove agent:failed, move back to Todo.")
      | .thread_id = null | .branch = null
      | del(.reason, .web_pr, .api_pr, .promote, .promote_started, .ci, .verified, .requirements, .paused_until,
          .escalating_to, .task_number, .task_title, .attempts_total, .effort_reason, .account, .account_name)
      | ("Not started: " + $why + ".") as $text | '"$TIMELINE" \
    --arg why "$why" --arg valid "$valid"
  sync_comment "$n"
  set_status "$n" "$STATUS_FAILED" || log "#$n notstarted-account: board update failed"
  add_label "$n" "$LABEL_FAILED"
  remove_label "$n" "$LABEL_IN_PROGRESS"
  log "#$n not started: $why"
}

# Copies the thread's RCA notes into state/issues/, one file per attempt (never overwritten by a
# later attempt), so a failed attempt's findings reach the next one.
do_notes() {
  local src=$1 attempt dest
  [[ -s "$src" ]] || { echo "notes: no such file or empty: $src" >&2; exit 2; }
  attempt=$(issue_state "$n" | jq -r '.attempt // 1')
  dest="$ISSUE_STATE_DIR/$n-attempt$attempt-$(issue_state "$n" | jq -r '.thread_id // "thread" | gsub("[^A-Za-z0-9-]"; "_")').md"
  cp "$src" "$dest"
  issue_update "$n" '.notes = $d' --arg d "$dest"
  log "#$n notes saved to $dest"
}

# A hand-off is terminal: nothing may turn it back into another outcome.
handed_off() { [[ "$(issue_state "$n" | jq -r '.status')" == handed_off ]]; }

# promoted: every repo with a recorded develop PR was promoted to main (merged, or skipped
# because main already had it). Without a recorded PR there is nothing to promote.
promoted() {
  issue_state "$n" | jq -e '[("web","api") as $w | select(.[$w + "_pr"])
    | (.promote[$w].state // "") | IN("merged","skipped")] | all' >/dev/null
}

do_complete() {
  if handed_off; then
    log "#$n was handed off to the owner; ignoring complete"
    return 0
  fi
  if ! promoted; then
    echo "complete: the develop -> $PROMOTE_BRANCH promotion isn't done for #$n: run agentctl.sh promote $n first" >&2
    exit 2
  fi
  issue_update "$n" ".status = \"completed\" | .step = \"Done\" | (\"Completed\") as \$text | $TIMELINE"
  sync_comment "$n"
  set_status "$n" "$STATUS_DONE" || log "#$n complete: board update failed"
  if [[ $(issue_gh_state "$n") != CLOSED ]]; then
    if [[ $DRY_RUN == 1 ]]; then
      log "would close #$n as completed"
    else
      gh issue close "$n" --repo "$(repo_slug)" --reason completed >/dev/null
      log "#$n closed as completed"
    fi
  fi
  remove_label "$n" "$LABEL_IN_PROGRESS"
  clear_current_if "$n"
  log "#$n complete"
}

# Records the ending attempt in .attempts (its findings feed the next prompt).
record_attempt() {
  local kind=$1 reason=$2
  issue_update "$n" '.attempts = ((.attempts // []) + [{attempt:(.attempt // 1), effort:(.effort // "unknown"),
      account:(.account // "main"), thread_id:(.thread_id // ""), t:$now, kind:$kind, reason:$reason,
      notes:(.notes // null)}]) | del(.notes)' \
    --arg kind "$kind" --arg reason "$reason"
}

do_fail() {
  local reason=$1 kind=${2:-final} label
  case "$kind" in
    final) ;;
    escalate) log "#$n fail: 'escalate' is treated as final (effort comes only from the label)"; kind=final ;;
    *) echo "fail: expected final, got $kind" >&2; exit 2 ;;
  esac
  if handed_off; then
    log "#$n was already handed off to the owner; ignoring fail: $reason"
    return 0
  fi
  if [[ "$(issue_state "$n" | jq -r '.status')" == failed ]]; then
    log "#$n has already failed; ignoring repeated fail: $reason"
    return 0
  fi
  label=$(issue_state "$n" | jq -r 'if .effort then "Effort \(.effort)" else "" end')
  record_attempt "$kind" "$reason"

  issue_update "$n" ".status = \"failed\" | .reason = \$reason | del(.escalating_to)
      | ((if \$label == \"\" then \"\" else \$label + \": \" end) + \"Could not complete: \" + \$reason) as \$text
      | $TIMELINE" --arg reason "$reason" --arg label "$label"
  sync_comment "$n"
  set_status "$n" "$STATUS_FAILED" || log "#$n fail: board update failed"
  add_label "$n" "$LABEL_FAILED"
  remove_label "$n" "$LABEL_IN_PROGRESS"
  clear_current_if "$n"
  log "#$n failed: $reason"
}

# promote_fail <reason>: the promotion can't finish. Nothing is forced: the develop merge stays,
# main is untouched. ❌ Blocked with the reason and PR link, and the thread's run ends.
promote_fail() {
  do_fail "Promotion $BASE_BRANCH → $PROMOTE_BRANCH failed: $1. The $BASE_BRANCH merge stays as it is." final
  echo "promote: failed: $1. #$n is now Blocked; end your run (don't call complete or fail)." >&2
  exit 1
}

# promote_set <web|api> <jq filter on that repo's .promote entry> [jq args...]
promote_set() {
  local which=$1 filter=$2
  shift 2
  issue_update "$n" ".promote[\$w] = ((.promote[\$w] // {}) | $filter)" --arg w "$which" "$@"
}

do_promote() {
  local state which repo dev pr st diff body started now checks
  if handed_off; then echo "promote: #$n was handed off; nothing to promote" >&2; exit 2; fi
  state=$(issue_state "$n")
  [[ $(jq -r .status <<<"$state") == failed ]] && { echo "promote: #$n has already failed" >&2; exit 1; }
  if [[ -z $(jq -r '.web_pr // .api_pr // empty' <<<"$state") ]]; then
    echo "promote: no PR recorded for #$n; nothing to promote"
    return 0
  fi
  now=$(now_iso)
  started=$(jq -r '.promote_started // empty' <<<"$state")
  [[ -n "$started" ]] || { started=$now; issue_update "$n" '.promote_started = $now'; }
  local call_end=$(($(epoch "$now") + ${PROMOTE_WAIT_MIN:-8} * 60))
  local all_end=$(($(epoch "$started") + ${PROMOTE_TIMEOUT_MIN:-90} * 60))

  # api first, then web: the same order as the develop merges.
  for which in api web; do
    state=$(issue_state "$n")
    dev=$(jq -r --arg w "$which" '.[$w + "_pr"] // empty' <<<"$state")
    [[ -n "$dev" ]] || continue
    st=$(jq -r --arg w "$which" '.promote[$w].state // empty' <<<"$state")
    [[ $st == merged || $st == skipped ]] && continue
    repo="printly-admin-$which"
    pr=$(jq -r --arg w "$which" '.promote[$w].pr // empty' <<<"$state")

    if [[ -z "$pr" ]]; then
      [[ $(pr_state "$dev") == MERGED ]] ||
        { echo "promote: $dev isn't merged into $BASE_BRANCH yet; merge it first" >&2; exit 2; }
      diff=$(promote_diff "$repo") || promote_fail "could not compare $BASE_BRANCH and $PROMOTE_BRANCH in $repo"
      if [[ $diff == none ]]; then
        promote_set "$which" '.state = "skipped" | .note = $note' --arg note "$PROMOTE_BRANCH already up to date with $BASE_BRANCH"
        issue_update "$n" "$TIMELINE" --arg text "$repo: $PROMOTE_BRANCH already up to date with $BASE_BRANCH; promotion skipped"
        sync_comment "$n"
        log "#$n $repo: nothing to promote"
        continue
      fi
      body="$ISSUE_STATE_DIR/$n-promote-$which.md"
      printf '%s\n' \
        "Promotes \`$BASE_BRANCH\` → \`$PROMOTE_BRANCH\` in $repo for $(repo_slug)#$n." "" \
        "- Issue: https://github.com/$(repo_slug)/issues/$n" \
        "- $BASE_BRANCH PR: $dev" "" \
        "Merged with a merge commit (never squash or rebase) so $BASE_BRANCH and $PROMOTE_BRANCH don't diverge. Opened by the Macserver agent loop." \
        >"$body"
      pr=$(promote_open "$repo" "Promote $BASE_BRANCH → $PROMOTE_BRANCH for #$n" "$body") ||
        promote_fail "could not open the $BASE_BRANCH → $PROMOTE_BRANCH PR in $repo"
      promote_set "$which" '.pr = $pr | .state = "pending"' --arg pr "$pr"
      issue_update "$n" "$TIMELINE" --arg text "Opened promotion PR $pr"
      if ! repo_has_workflows "$repo"; then
        promote_merge "$pr" || promote_fail "could not merge $pr"
        log "#$n $repo has no workflows: merging $pr now"
      elif promote_auto "$pr"; then
        promote_set "$which" '.auto = true'
        log "#$n auto-merge (merge commit) enabled on $pr"
      else
        log "#$n auto-merge isn't allowed in $repo; merging $pr (merge commit) once CI is green"
      fi
      sync_comment "$n"
    fi

    # Wait for the merge, at most until this call's end; a later call carries on from here.
    while :; do
      st=$(promote_status "$pr") || st='{}'
      case "$(jq -r '.state // "UNKNOWN"' <<<"$st")" in
        MERGED)
          promote_set "$which" '.state = "merged" | del(.ci)'
          issue_update "$n" "$TIMELINE" --arg text "Promotion PR merged: $pr"
          sync_comment "$n"
          log "#$n $repo promoted: $pr"
          break
          ;;
        CLOSED) promote_fail "$pr was closed without merging" ;;
      esac
      [[ $(jq -r .mergeable <<<"$st") == CONFLICTING ]] && promote_fail "$pr has merge conflicts"
      checks=$(jq -r '.checks // "unknown"' <<<"$st")
      [[ $checks == failed ]] && promote_fail "CI failed on $pr ($(jq -r .failed <<<"$st"))"
      # Merge it ourselves when GitHub won't (no auto-merge): green CI, or no workflows at all.
      if [[ $(jq -r .mergeable <<<"$st") == MERGEABLE &&
        $(jq -r --arg w "$which" '.promote[$w].auto // false' <<<"$(issue_state "$n")") != true ]] &&
        { [[ $checks == green ]] || { [[ $checks == none ]] && ! repo_has_workflows "$repo"; }; }; then
        promote_merge "$pr" || promote_fail "could not merge $pr"
        [[ $DRY_RUN == 1 ]] || continue
      fi
      now=$(epoch "$(now_iso)")
      ((now < all_end)) || promote_fail "$pr wasn't merged within ${PROMOTE_TIMEOUT_MIN:-90} min (CI: $checks)"
      if [[ $DRY_RUN == 1 ]] || ((now >= call_end)); then
        promote_set "$which" '.ci = $c' --arg c "$checks"
        sync_comment "$n"
        echo "promote: still waiting for $pr (CI: $checks); run agentctl.sh promote $n again"
        exit 75
      fi
      sleep 30
    done
  done
  issue_update "$n" "$TIMELINE" --arg text "Promoted to $PROMOTE_BRANCH"
  sync_comment "$n"
  log "#$n promotion to $PROMOTE_BRANCH done"
}

# Every section the owner-action task body must have (see prompts/bugfix-thread.md, feature-thread.md).
HANDOFF_SECTIONS=("@$OWNER_LOGIN" '**Why:**' '**Follow-up from:**' '### Steps' '**Where:**' '**Do:**'
  '### How to check it worked' '### If something goes wrong' '### Done when' '- [ ]')

do_handoff() {
  local title=$1 body=$2 after="" keep="" keep_status="$STATUS_BACKLOG" m="" sec missing=()
  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --after-merge) after=1 ;;
      --keep-open) keep=1 ;;
      --status) [[ $# -ge 2 ]] || usage; keep_status=$2; shift ;;
      *) usage ;;
    esac
    shift
  done
  [[ -n "$after" && -n "$keep" ]] && { echo "handoff: --after-merge and --keep-open don't go together" >&2; exit 2; }
  [[ -z "$keep" && "$keep_status" != "$STATUS_BACKLOG" ]] && { echo "handoff: --status needs --keep-open" >&2; exit 2; }
  [[ -s "$body" ]] || { echo "handoff: no such file or empty: $body" >&2; exit 2; }
  [[ "$title" == "[Owner action] "* ]] || { echo "handoff: title must start with '[Owner action] '" >&2; exit 2; }
  [[ "$(head -1 "$body")" == "@$OWNER_LOGIN "* ]] || { echo "handoff: the body's first line must tag @$OWNER_LOGIN" >&2; exit 2; }
  for sec in "${HANDOFF_SECTIONS[@]}"; do grep -qF -- "$sec" "$body" || missing+=("$sec"); done
  grep -qE "#$n([^0-9]|$)" "$body" || missing+=("#$n")
  if ((${#missing[@]})); then
    echo "handoff: the body is missing: ${missing[*]}" >&2
    exit 2
  fi
  if [[ -n "$after" && -z "$(issue_state "$n" | jq -r '.web_pr // .api_pr // empty')" ]]; then
    echo "handoff --after-merge: no PR recorded for #$n (agentctl.sh pr first), or drop --after-merge" >&2
    exit 2
  fi
  if [[ -n "$after" ]] && ! promoted; then
    echo "handoff --after-merge: the develop -> $PROMOTE_BRANCH promotion isn't done for #$n: run agentctl.sh promote $n first" >&2
    exit 2
  fi

  # One task per issue and kind (a "Spec needed" task, or an action): reuse the recorded one while
  # it's open and of the same kind, else an open one of that kind that follows up #n.
  local kind=action
  [[ "$title" == "[Owner action] Spec needed for #"* ]] && kind=spec
  m=$(issue_state "$n" | jq -r --arg kind "$kind" \
    'select(((.task_title // "") | startswith("[Owner action] Spec needed for #")) == ($kind == "spec")) | .task_number // empty')
  [[ -n "$m" && "$(issue_gh_state "$m")" != OPEN ]] && m=""
  [[ -n "$m" ]] || m=$(owner_task_search "$n" "$kind")
  ensure_label_exists "$LABEL_OWNER_ACTION" 0E8A16 "Needs an action only the repo owner can do"
  if [[ -n "$m" ]]; then
    owner_task_update "$m" "$title" "$body"
    log "#$n owner-action task #$m updated"
  else
    m=$(owner_task_create "$title" "$body")
    [[ "$m" =~ ^[0-9]+$ ]] || die "handoff: could not create the owner-action task"
    log "#$n owner-action task #$m created"
  fi
  if ! owner_task_set_type "$m"; then
    log "issue type '$TASK_ISSUE_TYPE' not found in $(repo_slug); labelling #$m type:task instead"
    add_label "$m" type:task
  fi
  add_label "$m" "$LABEL_OWNER_ACTION"
  project_add_issue "$m" || log "#$n handoff: could not add #$m to project #$PROJECT_NUMBER"
  set_status "$m" "$STATUS_TODO" || log "#$n handoff: could not set #$m to '$STATUS_TODO'"

  if [[ -n "$keep" ]]; then
    # The spec gate: the issue stays open and waits in $keep_status for the owner.
    issue_update "$n" '.status = "waiting_spec" | .step = "Waiting for spec" | .task_number = ($m|tonumber) | .task_title = $title
        | ("Waiting for spec: see #" + $m) as $text | '"$TIMELINE" \
      --arg m "$m" --arg title "$title"
    sync_comment "$n"
    set_status "$n" "$keep_status" || log "#$n handoff: could not move #$n to '$keep_status'"
    remove_label "$n" "$LABEL_IN_PROGRESS"
    clear_current_if "$n"
    log "#$n waits for the owner (kept open, $keep_status): #$m"
    return 0
  fi
  if [[ -n "$after" ]]; then
    issue_update "$n" '.status = "completed" | .step = "Done" | .task_number = ($m|tonumber) | .task_title = $title
        | ("Completed. Owner action required to take effect: #" + $m) as $text | '"$TIMELINE" \
      --arg m "$m" --arg title "$title"
  else
    issue_update "$n" '.status = "handed_off" | .step = "Handed off" | .task_number = ($m|tonumber) | .task_title = $title
        | ("Handed off: needs owner action. See #" + $m) as $text | '"$TIMELINE" \
      --arg m "$m" --arg title "$title"
  fi
  sync_comment "$n"
  set_status "$n" "$STATUS_DONE" || log "#$n handoff: board update failed"
  if [[ $(issue_gh_state "$n") != CLOSED ]]; then
    if [[ $DRY_RUN == 1 ]]; then
      log "would close #$n as completed"
    else
      gh issue close "$n" --repo "$(repo_slug)" --reason completed >/dev/null
      log "#$n closed as completed"
    fi
  fi
  remove_label "$n" "$LABEL_IN_PROGRESS"
  clear_current_if "$n"
  log "#$n handed off to the owner: #$m${after:+ (after merge)}"
}

run() {
  case "$cmd" in
    step) [[ $# -eq 1 ]] || usage; do_step "$1" ;;
    pr) [[ $# -eq 2 ]] || usage; do_pr "$1" "$2" ;;
    ci) [[ $# -eq 1 ]] || usage; do_ci "$1" ;;
    verified) [[ $# -eq 1 ]] || usage; do_verified "$1" ;;
    requirements) [[ $# -eq 2 ]] || usage; do_requirements "$1" "$2" ;;
    event) [[ $# -eq 1 ]] || usage; do_event "$1" ;;
    paused) [[ $# -eq 1 ]] || usage; do_paused "$1" ;;
    resumed) do_resumed "${1:-}" ;;
    pickup) [[ $# -ge 2 && $# -le 4 ]] || usage; do_pickup "$@" ;;
    notstarted) [[ $# -eq 1 ]] || usage; do_notstarted "$1" ;;
    notstarted-account) [[ $# -eq 2 ]] || usage; do_notstarted_account "$1" "$2" ;;
    promote) [[ $# -eq 0 ]] || usage; do_promote ;;
    notes) [[ $# -eq 1 ]] || usage; do_notes "$1" ;;
    complete) do_complete ;;
    handoff) [[ $# -ge 2 && $# -le 5 ]] || usage; do_handoff "$@" ;;
    fail) [[ $# -eq 1 || $# -eq 2 ]] || usage; do_fail "$@" ;;
    *) usage ;;
  esac
}

with_issue_lock "$n" run "$@"
