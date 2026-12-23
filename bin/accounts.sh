#!/bin/bash
# Claude accounts for the agent loop and other workflows. Each account is one Claude login with its
# own config folder and T3 provider instance; a use (development = the bug and feature loops) says
# which accounts may run it. Registry: accounts.json in this folder (machine-local, gitignored).
#
#   accounts.sh add <id> "<Display name>"   config folder (700), shared setup, T3 instance, registry
#   accounts.sh login <id>                  interactive `claude auth login` for that account (a person
#                                           at a terminal), then check; rejects a login that is the
#                                           same Claude account as another registered one
#   accounts.sh check [<id>] [--json]       login, plan, login end, T3 instance; non-zero on problems
#   accounts.sh list [--json]               id, name, enabled, uses, login state, login end
#   accounts.sh allow <id> <use>            label-mode use (development also gets the claude:<id> label)
#   accounts.sh disallow <id> <use>         the label stays (old issues carry it); pick refuses it
#   accounts.sh set-default <id> <use>      the account for unlabelled issues of a label-mode use
#   accounts.sh assign <id> <use>           the one account of a fixed-mode use (replaces the old one)
#   accounts.sh map <id> <use> --user <user>
#                                           user-mode use (model-hunt): this person runs on this account
#                                           only. Asks for the Claude login email they should have and
#                                           refuses if the account is signed in as anyone else
#   accounts.sh unmap <use> --user <user>   that person no longer has an account for this use
#   accounts.sh enable <id> | disable <id>  also enables/disables its T3 instance (not main's)
#   accounts.sh remove <id>                 archives its config folder (never deleted), disables its T3
#                                           instance, drops it from the registry
#   accounts.sh sync-setup <id>             re-share CLAUDE.md, agents, skills and settings into its folder
#   accounts.sh pick <use> [--label <label>]... [--user <user>] [--json]
#                                           the ONLY way workflows get an account: id, name,
#                                           t3_provider, config_dir; never falls back to another account.
#                                           A user-mode use needs --user
#
# Refused while the account runs an issue, is a use's default or fixed account, or is mapped to a
# person: disable, disallow (its own use only), remove (and login, while it runs an issue). main's folder and T3 instance are never
# edited or removed here. Every command is safe to repeat.
#
# Exit codes: 0 ok · 1 error (check: problems found) · 2 usage · 3 no registry · 4 registry invalid
#   5 refused · 6 T3 settings problem
#   pick: 10 unknown label · 11 several labels · 12 not allowed for this use · 13 disabled
#         14 signed out · 15 use unassigned · 16 unknown use · 17 user has no account
#         18 signed in as someone else · 20 temporary check failure (timeout,
#         tool error: try again later; not the same as signed out)
set -euo pipefail

LOOP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# The loop's PATH puts ~/.local/bin first; appended here so a caller's own tools still win.
export PATH="$PATH:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
# shellcheck source=../config.env
source "$LOOP_DIR/config.env"
# shellcheck source=../lib/accounts.sh
source "$LOOP_DIR/lib/accounts.sh"

usage() { sed -n '2,/^set -euo/{/^#/p}' "$0" | sed 's/^# \{0,1\}//' >&2; exit "$E_USAGE"; }

JSON=0
args=()
for a in "$@"; do
  if [[ "$a" == --json ]]; then JSON=1; else args+=("$a"); fi
done
set -- "${args[@]+"${args[@]}"}"
[[ $# -ge 1 ]] || usage
cmd=$1
shift

need_id() { valid_id "${1:-}" || fail "$E_USAGE" "account id must be lowercase letters, digits and -, starting with a letter: '${1:-}'"; }
need_account() { acc_exists "$1" "$2" || fail "$E_USAGE" "no account '$2' (see: accounts.sh list)"; }
need_use() {
  local mode
  mode=$(use_mode "$1" "$2")
  [[ -n "$mode" ]] || fail "$E_USAGE" "unknown use '$2' (known: $(jq -r '.uses | keys | join(", ")' <<<"$1"))"
  [[ "$mode" != user ]] || fail "$E_USAGE" "use '$2' is user-mode; use: accounts.sh map <id> $2 --user <user>"
  [[ "$mode" == "$3" ]] || fail "$E_USAGE" "use '$2' is $mode-mode; $4"
}

# ---------------------------------------------------------------------------------------------
cmd_add() {
  [[ $# -eq 2 ]] || usage
  reg_lock
  local id=$1 name=$2 dir inst reg=""
  need_id "$id"
  [[ "$id" != "$MAIN_ID" ]] || fail "$E_REFUSED" "main is built in (Claude's default folder, T3 instance $MAIN_PROVIDER); it is always registered"
  [[ -n "${name// /}" && ${#name} -le 60 ]] || fail "$E_USAGE" "display name must be 1-60 characters"
  [[ -e "$ACCOUNTS_FILE" ]] && reg=$(reg_read)
  if [[ -n "$reg" ]] && acc_exists "$reg" "$id"; then
    [[ "$(acc_get "$reg" "$id" name)" == "$name" ]] ||
      fail "$E_REFUSED" "account '$id' already exists as \"$(acc_get "$reg" "$id" name)\""
  fi
  dir="$ACCOUNTS_HOME/$id"
  inst="claude_${id//-/_}"
  mkdir -p "$dir"
  chmod 700 "$ACCOUNTS_HOME" "$dir"
  sync_setup_into "$dir"
  t3_settings_update "$inst" '. + {driver:"claudeAgent", displayName:$name, enabled:true} | .config = ((.config // {}) + {homePath:$dir})' \
    --arg name "$name" --arg dir "$dir"
  reg_update '.accounts[$id] = ((.accounts[$id] // {enabled:true}) + {name:$name, auth:"subscription", t3_provider:$inst, config_dir:$dir})' \
    --arg id "$id" --arg name "$name" --arg inst "$inst" --arg dir "$dir"
  alog "add $id \"$name\" (folder $dir, T3 instance $inst)"
  echo "Account $id (\"$name\") is set up: folder $dir, T3 instance $inst. It has no use yet (allow or assign)."
  echo "Next, sign in, in a terminal on this machine:"
  echo "  $LOOP_DIR/bin/accounts.sh login $id"
}

cmd_login() {
  [[ $# -eq 1 ]] || usage
  local id=$1 reg dir st other ost me
  reg=$(reg_read)
  need_account "$reg" "$id"
  [[ "$id" != "$MAIN_ID" ]] || fail "$E_REFUSED" "main uses Claude's default folder, which accounts.sh never edits: sign it in with plain \`claude auth login\`"
  [[ "$(acc_running)" != "$id" ]] || fail "$E_REFUSED" "$id is running issue #$(jq -r .n "$ACCOUNTS_STATE_DIR/current.json"); log in after it ends"
  [[ -t 0 ]] || fail "$E_USAGE" "login is interactive: run it in a terminal"
  dir=$(acc_dir "$reg" "$id")
  echo "Signing in account $id (\"$(acc_get "$reg" "$id" name)\") with CLAUDE_CONFIG_DIR=$dir"
  claude_on "$dir" auth login --claudeai || fail "$E_ERROR" "claude auth login failed"
  st=$(acc_status "$reg" "$id")
  [[ $(jq -r .login <<<"$st") == signed_in ]] || fail "$E_ERROR" "$id is not signed in after login: $(jq -r .message <<<"$st")"
  me=$(jq -r '.identity // empty' <<<"$st")
  for other in $(jq -r --arg id "$id" '.accounts | keys[] | select(. != $id)' <<<"$reg"); do
    ost=$(acc_status "$reg" "$other")
    if [[ -z "$me" || $(jq -r .login <<<"$ost") == unknown ]]; then
      claude_on "$dir" auth logout >/dev/null 2>&1 || true
      alog "login $id: couldn't compare with $other; signed out again"
      fail "$E_ERROR" "couldn't check that this is a different Claude account from $other (its check failed), so $id was signed out again. Run: accounts.sh login $id again later"
    fi
    if [[ -n "$me" && "$(jq -r '.identity // empty' <<<"$ost")" == "$me" ]]; then
      claude_on "$dir" auth logout >/dev/null 2>&1 || true
      alog "login $id rejected: same Claude account as $other; signed out again"
      fail "$E_REFUSED" "that is the same Claude account as '$other'. Signed $id out again. Run login again and sign in with a different account (a private browser window helps)"
    fi
  done
  if [[ -n "$(identity_problem "$reg" "$id" "$me")" ]]; then
    claude_on "$dir" auth logout >/dev/null 2>&1 || true
    alog "login $id rejected: not the mapped person's Claude account; signed out again"
    fail "$E_REFUSED" "$id is $(identity_problem "$reg" "$id" "$me"). Signed $id out again. Sign in with the right one, or unmap it first"
  fi
  alog "login $id: signed in"
  # T3 re-checks the instance by itself a few seconds after a login; wait for it before checking.
  local waited=0
  while [[ -n "$(t3_instance_problems "$reg" "$id")" ]] && ((waited < ACCOUNTS_T3_WAIT)); do
    ((waited == 0)) && echo "Waiting up to ${ACCOUNTS_T3_WAIT}s for T3 to re-check instance $(acc_get "$reg" "$id" t3_provider)..."
    sleep 2
    waited=$((waited + 2))
  done
  cmd_check "$id"
}

# check_one <registry> <id>: prints a JSON report; problems only count for enabled accounts.
check_one() {
  local reg=$1 id=$2 st problems warn="" enabled
  st=$(acc_status "$reg" "$id")
  enabled=$(acc_get "$reg" "$id" enabled)
  problems=$(t3_instance_problems "$reg" "$id")
  if [[ "$enabled" == true && $(jq -r .login <<<"$st") != signed_in ]]; then
    problems=$(printf '%s\n%s' "login: $(jq -r .message <<<"$st")" "$problems")
  elif [[ "$enabled" == true ]]; then
    problems=$(printf '%s\n%s' "$(identity_problem "$reg" "$id" "$(jq -r '.identity // empty' <<<"$st")")" "$problems")
  fi
  if [[ $(jq -r '.days_left // empty' <<<"$st") != "" ]] && (($(jq -r .days_left <<<"$st") <= LOGIN_WARN_DAYS)) &&
    [[ $(jq -r .login <<<"$st") == signed_in ]]; then
    warn="login ends $(jq -r .login_end <<<"$st") (in $(jq -r .days_left <<<"$st") days): run $( [[ $id == "$MAIN_ID" ]] && echo 'claude auth login' || echo "accounts.sh login $id")"
  fi
  [[ "$enabled" == true ]] || problems=""
  jq -c --arg id "$id" --arg name "$(acc_get "$reg" "$id" name)" --argjson enabled "$enabled" \
    --arg inst "$(acc_get "$reg" "$id" t3_provider)" --arg problems "$problems" --arg warn "$warn" \
    '{id:$id, name:$name, enabled:$enabled, t3_provider:$inst, login, plan, login_end, days_left, message,
      problems:($problems | split("\n") | map(select(. != ""))), warning:(if $warn == "" then null else $warn end)}' <<<"$st"
}

cmd_check() {
  [[ $# -le 1 ]] || usage
  local reg ids id out="" r bad=0
  reg=$(reg_read)
  if [[ $# -eq 1 ]]; then need_account "$reg" "$1"; ids=$1; else ids=$(jq -r '.accounts | keys[]' <<<"$reg"); fi
  for id in $ids; do
    r=$(check_one "$reg" "$id")
    out+="$r"$'\n'
    [[ $(jq '.problems | length' <<<"$r") == 0 ]] || bad=1
  done
  if [[ $JSON == 1 ]]; then
    jq -sc . <<<"$out"
  else
    jq -r '"\(.id) (\(.name)): \(if .enabled then "" else "disabled, " end)\(.message)\(if .plan then ", plan " + .plan else "" end), login ends \(.login_end // "unknown"), T3 instance \(.t3_provider)"
      + (if (.problems | length) > 0 then "\n  PROBLEM: " + (.problems | join("\n  PROBLEM: ")) else "" end)
      + (if .warning then "\n  WARNING: " + .warning else "" end)' <<<"$out"
  fi
  return $bad
}

cmd_list() {
  [[ $# -eq 0 ]] || usage
  local reg id st out=""
  reg=$(reg_read)
  for id in $(jq -r '.accounts | keys[]' <<<"$reg"); do
    st=$(acc_status "$reg" "$id")
    out+=$(jq -c --arg id "$id" --arg name "$(acc_get "$reg" "$id" name)" --argjson en "$(acc_get "$reg" "$id" enabled)" \
      --arg uses "$(acc_uses "$reg" "$id")" '{id:$id, name:$name, enabled:$en, uses:$uses, login, login_end}' <<<"$st")$'\n'
  done
  if [[ $JSON == 1 ]]; then
    jq -sc . <<<"$out"
  else
    { echo -e "ID\tNAME\tENABLED\tUSES\tLOGIN\tLOGIN ENDS"
      jq -r '[.id, .name, (if .enabled then "yes" else "no" end), (if .uses == "" then "-" else .uses end), .login, (.login_end // "unknown")] | @tsv' <<<"$out"
    } | column -t -s $'\t'
  fi
}

cmd_allow() {
  [[ $# -eq 2 ]] || usage
  reg_lock
  local id=$1 use=$2 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  need_use "$reg" "$use" label "use: accounts.sh assign $id $use"
  if [[ " $LABELLED_USES " == *" $use "* ]]; then
    ensure_account_label "$id" "$(acc_get "$reg" "$id" name)"
  fi
  reg_update '.uses[$u].accounts = ((.uses[$u].accounts // []) + [$id] | unique)' --arg u "$use" --arg id "$id"
  alog "allow $id for $use"
  echo "$id may now run $use$([[ " $LABELLED_USES " == *" $use "* ]] && echo " (issue label $LABEL_PREFIX$id)")."
}

cmd_disallow() {
  [[ $# -eq 2 ]] || usage
  reg_lock
  local id=$1 use=$2 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  need_use "$reg" "$use" label "use: accounts.sh assign <another id> $use"
  [[ "$(acc_running)" != "$id" ]] || fail "$E_REFUSED" "can't disallow $id: it is running issue #$(jq -r .n "$ACCOUNTS_STATE_DIR/current.json"). Wait until that issue ends."
  [[ "$(jq -r --arg u "$use" '.uses[$u].default // ""' <<<"$reg")" != "$id" ]] ||
    fail "$E_REFUSED" "can't disallow $id: it is the default for $use (set another with: accounts.sh set-default <id> $use)"
  reg_update '.uses[$u].accounts -= [$id]' --arg u "$use" --arg id "$id"
  alog "disallow $id for $use"
  echo "$id may no longer run $use. The label $LABEL_PREFIX$id stays on GitHub; issues carrying it are refused."
}

cmd_set_default() {
  [[ $# -eq 2 ]] || usage
  reg_lock
  local id=$1 use=$2 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  need_use "$reg" "$use" label "use: accounts.sh assign $id $use"
  jq -e --arg u "$use" --arg id "$id" '.uses[$u].accounts | index($id)' >/dev/null <<<"$reg" ||
    fail "$E_REFUSED" "$id isn't allowed for $use yet (run: accounts.sh allow $id $use)"
  [[ "$(acc_get "$reg" "$id" enabled)" == true ]] || fail "$E_REFUSED" "$id is disabled (run: accounts.sh enable $id)"
  reg_update '.uses[$u].default = $id' --arg u "$use" --arg id "$id"
  alog "set-default $id for $use"
  echo "$id is now the default for $use (unlabelled issues)."
}

cmd_assign() {
  [[ $# -eq 2 ]] || usage
  reg_lock
  local id=$1 use=$2 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  need_use "$reg" "$use" fixed "use: accounts.sh allow $id $use"
  [[ "$(acc_get "$reg" "$id" enabled)" == true ]] || fail "$E_REFUSED" "$id is disabled (run: accounts.sh enable $id)"
  reg_update '.uses[$u].account = $id' --arg u "$use" --arg id "$id"
  alog "assign $id to $use"
  echo "$id is now the account for $use."
}

# user_args <args...>: takes --user <user> out of the arguments: PERSON, and the rest in REST.
user_args() {
  PERSON="" REST=()
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == --user ]]; then
      [[ $# -ge 2 && -z "$PERSON" ]] || usage
      PERSON=$2
      shift
    else
      REST+=("$1")
    fi
    shift
  done
  [[ -n "$PERSON" ]] || usage
  valid_user "$PERSON" || fail "$E_USAGE" "user must be the person's id in the app (letters, digits, . _ -), never an email"
}

cmd_map() {
  user_args "$@"
  [[ ${#REST[@]} -eq 2 ]] || usage
  reg_lock
  local id=${REST[0]} use=${REST[1]} reg mode st want other
  reg=$(reg_read)
  need_account "$reg" "$id"
  mode=$(use_mode "$reg" "$use")
  # A registry from before user-mode uses existed gets the use with its first person.
  [[ -n "$mode" || " $USER_USES " == *" $use "* ]] || fail "$E_USAGE" "unknown use '$use'"
  [[ "${mode:-user}" == user ]] || fail "$E_USAGE" "use '$use' is $mode-mode; map is only for user-mode uses ($USER_USES)"
  [[ "$(acc_get "$reg" "$id" enabled)" == true ]] || fail "$E_REFUSED" "$id is disabled (run: accounts.sh enable $id)"
  other=$(jq -r --arg u "$use" --arg p "$PERSON" '.uses[$u].users[$p].account // ""' <<<"$reg")
  [[ -z "$other" || "$other" == "$id" ]] ||
    fail "$E_REFUSED" "user $PERSON already has account $other for $use (run: accounts.sh unmap $use --user $PERSON)"
  other=$(jq -r --arg u "$use" --arg p "$PERSON" --arg id "$id" 'first((.uses[$u].users // {}) | to_entries[] | select(.value.account == $id and .key != $p) | .key) // ""' <<<"$reg")
  [[ -z "$other" ]] || fail "$E_REFUSED" "account $id already belongs to user $other for $use: one account per person"
  st=$(acc_status "$reg" "$id")
  case "$(jq -r .login <<<"$st")" in
    signed_in) ;;
    signed_out) fail "$E_SIGNED_OUT" "$id is not signed in: $(jq -r .message <<<"$st") (run: $( [[ $id == "$MAIN_ID" ]] && echo 'claude auth login' || echo "accounts.sh login $id"))" ;;
    *) fail "$E_CHECK_FAILED" "couldn't check $id: $(jq -r .message <<<"$st"); try again later" ;;
  esac
  [[ ! -t 0 ]] || printf 'Claude login email of user %s (compared, not saved): ' "$PERSON" >&2
  IFS= read -r want || [[ -n "$want" ]] || fail "$E_USAGE" "no email given"
  want=$(tr -d '[:space:]' <<<"${want,,}")
  [[ "$want" == ?*@?* ]] || fail "$E_USAGE" "that is not an email address"
  want=$(printf '%s' "$want" | sha256sum | cut -d' ' -f1)
  [[ "$(jq -r '.identity // empty' <<<"$st")" == "$want" ]] ||
    fail "$E_REFUSED" "account $id is signed in to a different Claude account than that email. Nothing was mapped"
  reg_update '.uses[$u] = ((.uses[$u] // {mode:"user", users:{}}) | .users[$p] = {account:$id, identity:$h})' \
    --arg u "$use" --arg p "$PERSON" --arg id "$id" --arg h "$want"
  alog "map $id to $use user $PERSON"
  echo "User $PERSON now runs $use on account $id only."
}

cmd_unmap() {
  user_args "$@"
  [[ ${#REST[@]} -eq 1 ]] || usage
  reg_lock
  local use=${REST[0]} reg
  reg=$(reg_read)
  [[ "$(use_mode "$reg" "$use")" == user ]] || fail "$E_USAGE" "'$use' is not a user-mode use"
  jq -e --arg u "$use" --arg p "$PERSON" '.uses[$u].users | has($p)' >/dev/null <<<"$reg" ||
    fail "$E_USAGE" "user $PERSON has no account for $use"
  reg_update 'del(.uses[$u].users[$p])' --arg u "$use" --arg p "$PERSON"
  alog "unmap $use user $PERSON"
  echo "User $PERSON has no account for $use any more. The account itself is unchanged."
}

cmd_enable() {
  [[ $# -eq 1 ]] || usage
  reg_lock
  local id=$1 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  if [[ "$id" != "$MAIN_ID" ]]; then
    t3_has_instance "$(acc_get "$reg" "$id" t3_provider)" ||
      fail "$E_T3" "T3 instance $(acc_get "$reg" "$id" t3_provider) is missing (run: accounts.sh add $id \"$(acc_get "$reg" "$id" name)\")"
    t3_settings_update "$(acc_get "$reg" "$id" t3_provider)" '.enabled = true'
  fi
  reg_update '.accounts[$id].enabled = true' --arg id "$id"
  alog "enable $id"
  echo "$id is enabled."
}

cmd_disable() {
  [[ $# -eq 1 ]] || usage
  reg_lock
  local id=$1 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  refuse_if_in_use "$reg" "$id" disable
  reg_update '.accounts[$id].enabled = false' --arg id "$id"
  if [[ "$id" != "$MAIN_ID" ]] && t3_has_instance "$(acc_get "$reg" "$id" t3_provider)"; then
    t3_settings_update "$(acc_get "$reg" "$id" t3_provider)" '.enabled = false'
  fi
  alog "disable $id"
  echo "$id is disabled (pick refuses it; its T3 instance is off)."
}

cmd_remove() {
  [[ $# -eq 1 ]] || usage
  reg_lock
  local id=$1 reg dir arch
  reg=$(reg_read)
  need_account "$reg" "$id"
  [[ "$id" != "$MAIN_ID" ]] || fail "$E_REFUSED" "main (Claude's default folder, T3 instance $MAIN_PROVIDER) can never be removed"
  refuse_if_in_use "$reg" "$id" remove
  dir=$(acc_dir "$reg" "$id")
  if t3_has_instance "$(acc_get "$reg" "$id" t3_provider)"; then
    t3_settings_update "$(acc_get "$reg" "$id" t3_provider)" '.enabled = false'
  fi
  reg_update 'del(.accounts[$id]) | .uses |= map_values(if .mode == "label" then .accounts -= [$id] else . end)' --arg id "$id"
  if [[ -d "$dir" ]]; then
    arch="$ACCOUNTS_HOME/archive/$id-$(stamp)"
    mkdir -p "$ACCOUNTS_HOME/archive"
    chmod 700 "$ACCOUNTS_HOME/archive"
    mv "$dir" "$arch"
    echo "Archived $dir to $arch (never deleted)."
  fi
  alog "remove $id${arch:+ (folder archived to $arch)}"
  echo "$id is removed. Its T3 instance stays in settings.json, disabled, so old threads still show; its label stays on GitHub."
}

cmd_sync_setup() {
  [[ $# -eq 1 ]] || usage
  reg_lock
  local id=$1 reg
  reg=$(reg_read)
  need_account "$reg" "$id"
  [[ "$id" != "$MAIN_ID" ]] || fail "$E_REFUSED" "main uses Claude's default folder itself; nothing to share"
  sync_setup_into "$(acc_dir "$reg" "$id")"
  alog "sync-setup $id"
  echo "Shared setup synced into $(acc_dir "$reg" "$id")."
}

# ---------------------------------------------------------------------------------------------
# pick: one account for one run of a use, or a distinct refusal. Never another account instead.
# ---------------------------------------------------------------------------------------------
pick_out() { # pick_out <exit code> <json>
  if [[ $JSON == 1 ]]; then
    echo "$2"
  elif [[ $1 == 0 ]]; then
    jq -r '"\(.id) (\(.name)): T3 instance \(.t3_provider), config folder \(.config_dir // "Claude default")"' <<<"$2"
  else
    jq -r '"refused (\(.reason)): \(.message)"' <<<"$2" >&2
  fi
  exit "$1"
}

pick_fail() { # pick_fail <code> <reason> <message> [registry] [use]
  local valid='[]'
  [[ -n "${4:-}" && -n "${5:-}" ]] && valid=$(valid_labels "$4" "$5")
  pick_out "$1" "$(jq -nc --arg r "$2" --arg m "$3" --argjson v "$valid" '{ok:false, reason:$r, message:$m, valid_labels:$v}')"
}

# valid_labels <registry> <use>: the labels pick accepts for a label-mode use (enabled, allowed).
valid_labels() {
  jq -c --arg u "$2" --arg p "$LABEL_PREFIX" '. as $r | if .uses[$u].mode == "label"
    then [.uses[$u].accounts[] | select($r.accounts[.].enabled) | $p + .] else [] end' <<<"$1"
}

cmd_pick() {
  local use="" user="" reg mode id label st warnings mine
  local -a labels=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --label) [[ $# -ge 2 ]] || usage; labels+=("$2"); shift ;;
      --user) [[ $# -ge 2 && -z "$user" ]] || usage; user=$2; shift ;;
      -*) usage ;;
      *) [[ -z "$use" ]] || usage; use=$1 ;;
    esac
    shift
  done
  [[ -n "$use" ]] || usage
  [[ -e "$ACCOUNTS_FILE" ]] || pick_fail "$E_NO_REGISTRY" no_registry "no account registry on this machine ($ACCOUNTS_FILE)"
  reg=$(reg_read 2>&1) || pick_fail "$E_INVALID" registry_invalid "${reg#accounts: }"
  mode=$(use_mode "$reg" "$use")
  [[ -n "$mode" ]] || pick_fail "$E_UNKNOWN_USE" unknown_use "unknown use '$use'"
  if [[ $mode == user ]]; then
    ((${#labels[@]} == 0)) || fail "$E_USAGE" "$use is picked by --user, not by --label"
    [[ -n "$user" ]] || fail "$E_USAGE" "$use needs --user <user>"
  else
    [[ -z "$user" ]] || fail "$E_USAGE" "$use is $mode-mode: it takes no --user"
  fi
  if ((${#labels[@]} > 1)); then
    pick_fail "$E_SEVERAL" several_labels "several account labels: ${labels[*]}; use at most one" "$reg" "$use"
  fi
  if [[ $mode == user ]]; then
    id=$(jq -r --arg u "$use" --arg p "$user" '.uses[$u].users | if has($p) then .[$p].account else "" end' <<<"$reg")
    [[ -n "$id" ]] || pick_fail "$E_UNKNOWN_USER" unknown_user "this user has no account for $use (run: accounts.sh map <id> $use --user <user>)"
  elif ((${#labels[@]} == 1)); then
    label=${labels[0]}
    id=${label#"$LABEL_PREFIX"}
    if [[ "$label" != "$LABEL_PREFIX"* ]] || ! acc_exists "$reg" "$id"; then
      pick_fail "$E_UNKNOWN_LABEL" unknown_label "unknown account label $label" "$reg" "$use"
    fi
    if [[ $mode == label ]]; then
      jq -e --arg u "$use" --arg id "$id" '.uses[$u].accounts | index($id)' >/dev/null <<<"$reg" ||
        pick_fail "$E_NOT_ALLOWED" not_allowed "account $id isn't allowed for $use" "$reg" "$use"
    elif [[ "$(jq -r --arg u "$use" '.uses[$u].account // ""' <<<"$reg")" != "$id" ]]; then
      pick_fail "$E_NOT_ALLOWED" not_allowed "account $id isn't the account for $use" "$reg" "$use"
    fi
  elif [[ $mode == label ]]; then
    id=$(jq -r --arg u "$use" '.uses[$u].default // ""' <<<"$reg")
    [[ -n "$id" ]] || pick_fail "$E_UNASSIGNED" use_unassigned "$use has no default account (run: accounts.sh set-default <id> $use)" "$reg" "$use"
  else
    id=$(jq -r --arg u "$use" '.uses[$u].account // ""' <<<"$reg")
    [[ -n "$id" ]] || pick_fail "$E_UNASSIGNED" use_unassigned "$use has no account (run: accounts.sh assign <id> $use)"
  fi
  [[ "$(acc_get "$reg" "$id" enabled)" == true ]] || pick_fail "$E_DISABLED" disabled "account $id is disabled" "$reg" "$use"
  st=$(acc_status "$reg" "$id")
  case "$(jq -r .login <<<"$st")" in
    signed_in) ;;
    signed_out) pick_fail "$E_SIGNED_OUT" signed_out "account $id is signed out ($(jq -r .message <<<"$st"))" "$reg" "$use" ;;
    *) pick_fail "$E_CHECK_FAILED" check_failed "couldn't check account $id: $(jq -r .message <<<"$st"); try again later" "$reg" "$use" ;;
  esac
  if [[ $mode == user ]]; then
    mine=$(jq -r --arg u "$use" --arg p "$user" '.uses[$u].users[$p].identity' <<<"$reg")
    [[ "$(jq -r '.identity // empty' <<<"$st")" == "$mine" ]] ||
      pick_fail "$E_WRONG_ACCOUNT" wrong_account "account $id is signed in to a different Claude account than this user's"
  fi
  # Logins of this use's accounts that end soon (read from the folders; no extra claude call).
  warnings=$(for a in $(jq -r --arg u "$use" --arg id "$id" '.uses[$u] | if .mode == "label" then .accounts[] elif .mode == "user" then $id else (.account // empty) end' <<<"$reg"); do
    local end days
    end=$(login_end "$(acc_dir "$reg" "$a")")
    [[ -n "$end" ]] || continue
    days=$(login_days_left "$end")
    ((days <= LOGIN_WARN_DAYS)) || continue
    jq -nc --arg id "$a" --arg name "$(acc_get "$reg" "$a" name)" --arg end "$end" --argjson d "$days" \
      --arg fix "$([[ $a == "$MAIN_ID" ]] && echo 'claude auth login' || echo "accounts.sh login $a")" \
      '{id:$id, name:$name, login_end:$end, days_left:$d, fix:$fix}'
  done | jq -sc .)
  pick_out 0 "$(jq -c --arg id "$id" --argjson w "$warnings" '.accounts[$id] as $a
    | {ok:true, id:$id, name:$a.name, t3_provider:$a.t3_provider, config_dir:$a.config_dir, warnings:$w}' <<<"$reg")"
}

case "$cmd" in
  add) cmd_add "$@" ;;
  login) cmd_login "$@" ;;
  check) cmd_check "$@" ;;
  list) cmd_list "$@" ;;
  allow) cmd_allow "$@" ;;
  disallow) cmd_disallow "$@" ;;
  set-default) cmd_set_default "$@" ;;
  assign) cmd_assign "$@" ;;
  map) cmd_map "$@" ;;
  unmap) cmd_unmap "$@" ;;
  enable) cmd_enable "$@" ;;
  disable) cmd_disable "$@" ;;
  remove) cmd_remove "$@" ;;
  sync-setup) cmd_sync_setup "$@" ;;
  pick) cmd_pick "$@" ;;
  -h | --help | help) usage ;;
  *) usage ;;
esac
