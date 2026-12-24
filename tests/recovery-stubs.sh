#!/bin/bash
# Sourced by lib/common.sh only when AGENTLOOP_TEST_ROOT and AGENTLOOP_TEST_STUBS are set
# (tests/test-recovery.sh): gh, T3, the network, the clock and the boot time come from files in
# $AGENTLOOP_TEST_ROOT/world/, and every outward action is appended to world/actions.log.
#
#   world/now, world/boot, world/t3start   ISO times (the pretend clock, last boot, T3 server start)
#   world/net        "up", or why it is down (DNS / the Claude API)
#   world/github     "up" or "down"
#   world/thread.json   `t3 thread show --json` output for the thread (absent: T3 not answering)
#   world/failure.json  lib/t3-failure.mjs output for it
#   world/on_send       jq filter applied to thread.json when a message is sent (default: running, new run)
#   world/active        loop thread ids T3 lists as running, one per line
#   world/labels/<n>, world/status/<n>   the issue's labels (one per line) and board Status
W="$AGENTLOOP_TEST_ROOT/world"
mkdir -p "$W/labels" "$W/status"
# shellcheck disable=SC2034 # read by lib/common.sh and lib/recovery.sh
T3_STATE_DB=/nonexistent/statev2.sqlite
RECOVERY_ENABLED=${STUB_RECOVERY_ENABLED:-$RECOVERY_ENABLED}
act() { echo "$*" >>"$W/actions.log"; }
gh_up() { [[ $(cat "$W/github" 2>/dev/null || echo up) == up ]]; }

now_iso() { cat "$W/now"; }
boot_epoch() { epoch "$(cat "$W/boot")"; }
t3_server_start_epoch() { epoch "$(cat "$W/t3start" 2>/dev/null || cat "$W/boot")"; }
recovery_sleep() { sleep "${STUB_SLEEP:-0}"; }

net_check() {
  local n
  n=$(cat "$W/net" 2>/dev/null || echo up)
  [[ $n == up ]] || { echo "$n"; return 1; }
  gh_up || { echo "GitHub doesn't answer (HTTP 000)"; return 1; }
}
github_ok() { gh_up; }

gh() {
  gh_up || { echo "error connecting to api.github.com" >&2; return 1; }
  case "$1 $2" in
    "auth status") return 0 ;;
    "issue edit")
      local n=$3 l
      shift 3
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --add-label) l=$2; grep -Fxq "$l" "$W/labels/$n" 2>/dev/null || echo "$l" >>"$W/labels/$n"; act "LABEL+ #$n $l" ;;
          --remove-label) l=$2; grep -Fxv "$l" "$W/labels/$n" >"$W/labels/$n.tmp" || true; mv "$W/labels/$n.tmp" "$W/labels/$n"; act "LABEL- #$n $l" ;;
        esac
        shift
      done
      ;;
    "api -X")
      local body=""
      while [[ $# -gt 0 ]]; do [[ $1 == -f ]] && body=${2#body=}; shift; done
      printf '%s\n' "$body" >"$W/comment.md"
      act "COMMENT edited"
      ;;
    "issue comment") printf '%s\n' "$*" >"$W/comment.md"; act "COMMENT created"; echo "https://github.com/x/y/issues/1#issuecomment-555" ;;
    "issue close") act "CLOSE $3" ;;
    *) act "GH $*" ;;
  esac
}
ids_cache() { :; }
ensure_label_exists() { :; }
issue_labels() { gh_up || return 1; cat "$W/labels/$1" 2>/dev/null || true; }
issue_gh_state() { gh_up || return 1; echo OPEN; }
find_status_comment() { echo 1; }
set_status() {
  gh_up || { log "set_status: GitHub unreachable"; return 1; }
  [[ $DRY_RUN == 1 ]] && { log "set_status: would move #$1 -> '$2'"; return 0; }
  [[ $(cat "$W/status/$1" 2>/dev/null) == "$2" ]] && return 0
  echo "$2" >"$W/status/$1"
  act "STATUS #$1 $2"
}

t3_reachable() { [[ -s "$W/thread.json" ]]; }
t3_thread_show() { [[ -s "$W/thread.json" ]] && cat "$W/thread.json"; }
t3_active_loop_threads() { cat "$W/active" 2>/dev/null || true; }
t3_failure() { cat "$W/failure.json" 2>/dev/null || echo '{"source":"none"}'; }
t3_send() {
  [[ -e "$W/send_fails" ]] && return 1
  act "SEND $1 :: $2"
  jq "$(cat "$W/on_send" 2>/dev/null || echo '.thread.status = "running" | .thread.latestRunId = (.thread.latestRunId + "+")')" \
    "$W/thread.json" >"$W/thread.json.tmp"
  mv "$W/thread.json.tmp" "$W/thread.json"
}
fetch_project_items() { echo '[]'; }
repo_dirty() { return 1; }
