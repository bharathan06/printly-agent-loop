#!/bin/bash
# Claude accounts (one Claude login each) for the agent loop and, later, other workflows: the
# registry (accounts.json), each account's login state, its T3 provider instance and its config
# folder. Sourced by bin/accounts.sh only; workflows call `bin/accounts.sh pick`, never this file.
#
# Every outside path and tool can be overridden, so tests never touch ~/.claude, ~/.t3, the real
# `claude` or GitHub:
#   ACCOUNTS_FILE               the registry (default: <loop>/accounts.json, machine-local, gitignored)
#   ACCOUNTS_HOME               where new accounts' config folders go (default ~/.claude-accounts)
#   ACCOUNTS_DEFAULT_CLAUDE_DIR Claude's default folder, main's (default ~/.claude; read only)
#   ACCOUNTS_T3_SETTINGS        T3's settings.json (default ~/.t3/userdata/settings.json)
#   ACCOUNTS_T3_CACHE_DIR       T3's provider status cache (default ~/.t3/caches)
#   ACCOUNTS_STATE_DIR          the loop's state/ (current.json says which account runs an issue)
#   ACCOUNTS_LOG_DIR            log folder (default <loop>/logs)
#   ACCOUNTS_CLAUDE_BIN, ACCOUNTS_GH_BIN   the claude and gh commands
#   ACCOUNTS_LABEL_REPO         owner/repo that gets the claude:<id> labels (default from config.env)
#   ACCOUNTS_NOW                pretend current time (tests)
#   ACCOUNTS_T3_WAIT            seconds login waits for T3 to re-check the instance (default 60)
#   ACCOUNTS_TEST_BEFORE_SWAP, ACCOUNTS_TEST_AFTER_SWAP   tests only: a shell command run just
#                               before / after T3's settings.json is replaced (a concurrent change)
set -euo pipefail

: "${LOOP_DIR:?lib/accounts.sh needs LOOP_DIR}"
ACCOUNTS_FILE=${ACCOUNTS_FILE:-$LOOP_DIR/accounts.json}
ACCOUNTS_HOME=${ACCOUNTS_HOME:-$HOME/.claude-accounts}
ACCOUNTS_DEFAULT_CLAUDE_DIR=${ACCOUNTS_DEFAULT_CLAUDE_DIR:-$HOME/.claude}
ACCOUNTS_T3_SETTINGS=${ACCOUNTS_T3_SETTINGS:-$HOME/.t3/userdata/settings.json}
ACCOUNTS_T3_CACHE_DIR=${ACCOUNTS_T3_CACHE_DIR:-$HOME/.t3/caches}
ACCOUNTS_STATE_DIR=${ACCOUNTS_STATE_DIR:-$LOOP_DIR/state}
ACCOUNTS_LOG_DIR=${ACCOUNTS_LOG_DIR:-$LOOP_DIR/logs}
ACCOUNTS_CLAUDE_BIN=${ACCOUNTS_CLAUDE_BIN:-claude}
ACCOUNTS_GH_BIN=${ACCOUNTS_GH_BIN:-gh}
ACCOUNTS_T3_WAIT=${ACCOUNTS_T3_WAIT:-60}
ACCOUNTS_BACKUP_DIR="$(dirname "$ACCOUNTS_FILE")/accounts-backups"

# The built-in account: the login already in Claude's default folder. Never edited or removed here.
MAIN_ID=main
MAIN_PROVIDER=claudeAgent
# Variables that would silently override the account's own login, so never pass them to claude.
OVERRIDE_VARS=(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR)

# Used by bin/accounts.sh: the warning window, labelled uses, and the exit codes it documents.
# shellcheck disable=SC2034
{
  LOGIN_WARN_DAYS=10          # a login that ends within this many days gets a warning
  LABEL_PREFIX="claude:"      # issue label claude:<id>
  LABELLED_USES="development" # uses whose accounts get a GitHub issue label
  E_ERROR=1 E_USAGE=2 E_NO_REGISTRY=3 E_INVALID=4 E_REFUSED=5 E_T3=6
  E_UNKNOWN_LABEL=10 E_SEVERAL=11 E_NOT_ALLOWED=12 E_DISABLED=13 E_SIGNED_OUT=14 E_UNASSIGNED=15
  E_UNKNOWN_USE=16 E_UNKNOWN_USER=17 E_WRONG_ACCOUNT=18 E_CHECK_FAILED=20
  USER_USES="model-hunt"      # user-mode uses: each person runs on their own account only
}

alog() {
  mkdir -p "$ACCOUNTS_LOG_DIR"
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [accounts] $*" >>"$ACCOUNTS_LOG_DIR/$(date -u +%F).log"
}
fail() { local code=$1; shift; echo "accounts: $*" >&2; exit "$code"; }
now_epoch() { if [[ -n "${ACCOUNTS_NOW:-}" ]]; then date -u -d "$ACCOUNTS_NOW" +%s; else date -u +%s; fi; }
stamp() { date -u +%Y%m%dT%H%M%SZ; }

valid_id() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,30}$ ]]; }
# A person's id in the app (their admin id, never an email: @ is refused).
valid_user() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; }

# ---------------------------------------------------------------------------------------------
# The registry: validated on every read; written atomically, under a lock, with a backup
# ---------------------------------------------------------------------------------------------
# reg_problems <json>: prints each problem with the registry (nothing when it's valid).
reg_problems() {
  jq -r '
    def dupes: group_by(.) | map(select(length > 1)[0]) | .[];
    . as $root
    | if type != "object" then "the registry must be a JSON object" else
      (if .version != 1 then "version must be 1" else empty end),
      (if (.accounts | type) != "object" then "accounts must be an object" else
        (.accounts | to_entries[] | .key as $id | .value as $a
          | (if ($id | test("^[a-z][a-z0-9-]{0,30}$") | not) then "account id \"\($id)\" must be lowercase letters, digits and -, starting with a letter" else empty end),
            (if ($a | type) != "object" then "\($id): must be an object" else
              (if ($a.name | type) != "string" or ($a.name | length) == 0 then "\($id): name missing" else empty end),
              (if $a.auth != "subscription" then "\($id): auth \"\($a.auth)\" is not supported (only \"subscription\" for now)" else empty end),
              (if ($a.t3_provider | type) != "string" or ($a.t3_provider | test("^[a-zA-Z][a-zA-Z0-9_-]{0,63}$") | not)
                then "\($id): t3_provider must be a T3 provider instance id" else empty end),
              (if $a.config_dir == null then (if $id != "main" then "\($id): config_dir must be set (only main uses Claude default folder)" else empty end)
                elif ($a.config_dir | type) != "string" or ($a.config_dir | startswith("/") | not) then "\($id): config_dir must be an absolute path"
                else empty end),
              (if ($a.enabled | type) != "boolean" then "\($id): enabled must be true or false" else empty end)
            end)),
        (if .accounts.main == null then "the main account is missing"
          elif .accounts.main.config_dir != null or .accounts.main.t3_provider != "claudeAgent"
          then "main must keep config_dir null and t3_provider claudeAgent" else empty end),
        ([.accounts[] | .t3_provider?] | dupes | "t3_provider \"\(.)\" is used by more than one account"),
        ([.accounts[] | .config_dir? | select(. != null)] | dupes | "config_dir \"\(.)\" is used by more than one account")
      end),
      (if (.uses | type) != "object" then "uses must be an object" else
        (.uses | to_entries[] | .key as $u | .value as $v
          | if ($v | type) != "object" then "use \($u): must be an object"
            elif $v.mode == "label" then
              (if ($v.accounts | type) != "array" then "use \($u): accounts must be a list" else
                ($v.accounts[] | tostring as $x | select(($root.accounts | type) != "object" or ($root.accounts | has($x) | not))
                  | "use \($u): unknown account \"\(.)\""),
                ($v.accounts | dupes | "use \($u): account \"\(.)\" listed twice")
              end),
              (if $v.default != null and ((($v.accounts // []) | index($v.default)) == null)
                then "use \($u): default \"\($v.default)\" is not one of its accounts" else empty end)
            elif $v.mode == "fixed" then
              (if $v.account != null and (($root.accounts | type) != "object" or ($root.accounts | has($v.account | tostring) | not))
                then "use \($u): unknown account \"\($v.account)\"" else empty end)
            elif $v.mode == "user" then
              (if ($v.users | type) != "object" then "use \($u): users must be an object" else
                ($v.users | to_entries[] | .key as $p | .value as $m
                  | (if ($p | test("^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$") | not) then "use \($u): \"\($p)\" is not a valid user id" else empty end),
                    (if ($m | type) != "object" then "use \($u): user \($p) must be an object" else
                      (if ($root.accounts | type) != "object" or ($root.accounts | has($m.account | tostring) | not)
                        then "use \($u): user \($p) has unknown account \"\($m.account)\"" else empty end),
                      (if ($m.identity | type) != "string" or ($m.identity | test("^[0-9a-f]{64}$") | not)
                        then "use \($u): user \($p) has no identity" else empty end)
                    end)),
                ([$v.users[] | .account?] | dupes | "use \($u): account \"\(.)\" belongs to more than one user")
              end)
            else "use \($u): mode must be label, fixed or user" end)
      end)
    end' <<<"$1" 2>/dev/null || echo "the registry has the wrong shape"
}

# reg_read: prints the validated registry; exits E_NO_REGISTRY or E_INVALID.
reg_read() {
  local json problems
  [[ -e "$ACCOUNTS_FILE" ]] || fail "$E_NO_REGISTRY" "no registry at $ACCOUNTS_FILE (run: accounts.sh add <id> \"<Display name>\")"
  json=$(cat "$ACCOUNTS_FILE")
  jq -e . >/dev/null 2>&1 <<<"$json" || fail "$E_INVALID" "registry invalid: $ACCOUNTS_FILE is not valid JSON"
  problems=$(reg_problems "$json")
  [[ -z "$problems" ]] || fail "$E_INVALID" "registry invalid: $(tr '\n' ';' <<<"$problems" | sed 's/;$//; s/;/; /g')"
  echo "$json"
}

# A new registry: the main account, which keeps running development (the default, as before
# accounts existed), and the known uses. rate-analysis is unassigned; model-hunt has nobody yet.
reg_initial() {
  jq -n --arg main "$MAIN_ID" --arg p "$MAIN_PROVIDER" '{version:1,
    accounts:{($main):{name:"Main", auth:"subscription", t3_provider:$p, config_dir:null, enabled:true}},
    uses:{development:{mode:"label", accounts:[$main], default:$main}, "rate-analysis":{mode:"fixed", account:null},
      "model-hunt":{mode:"user", users:{}}}}'
}

# reg_lock: holds the registry lock until the process exits. Every command that changes anything
# (the registry, T3's settings, a config folder) takes it first, so they run one at a time.
REG_LOCKED=0
reg_lock() {
  ((REG_LOCKED == 0)) || return 0
  REG_LOCKED=1
  mkdir -p "$(dirname "$ACCOUNTS_FILE")"
  exec 7>"$ACCOUNTS_FILE.lock"
  flock -w 30 7 || fail "$E_ERROR" "another accounts.sh holds $ACCOUNTS_FILE.lock"
}

# reg_write <json>: validates, backs up the current file, then replaces it atomically.
reg_write() {
  local json=$1 problems tmp
  problems=$(reg_problems "$json")
  [[ -z "$problems" ]] || fail "$E_INVALID" "refusing to write an invalid registry: $(tr '\n' ';' <<<"$problems")"
  if [[ -e "$ACCOUNTS_FILE" ]]; then
    mkdir -p "$ACCOUNTS_BACKUP_DIR"
    cp -p "$ACCOUNTS_FILE" "$ACCOUNTS_BACKUP_DIR/accounts-$(stamp)-$$.json"
  fi
  tmp=$(mktemp "$ACCOUNTS_FILE.tmp.XXXXXX")
  jq . <<<"$json" >"$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$ACCOUNTS_FILE"
}

# reg_update <jq filter> [jq args...]: read, change and write the registry under the lock.
# Creates the registry (with main) when there is none.
reg_update() {
  local filter=$1 cur
  shift
  reg_lock
  if [[ -e "$ACCOUNTS_FILE" ]]; then cur=$(reg_read); else cur=$(reg_initial); fi
  reg_write "$(jq "$@" "$filter" <<<"$cur")"
}

acc_get() { jq -r --arg id "$2" --arg f "$3" '.accounts[$id][$f] | if . == null then "" else tostring end' <<<"$1"; }
acc_exists() { jq -e --arg id "$2" '.accounts | has($id)' >/dev/null <<<"$1"; }
use_mode() { jq -r --arg u "$2" '.uses[$u].mode // ""' <<<"$1"; }

# acc_dir <registry> <id>: the account's config folder (Claude's default folder for main).
acc_dir() {
  local d
  d=$(acc_get "$1" "$2" config_dir)
  echo "${d:-$ACCOUNTS_DEFAULT_CLAUDE_DIR}"
}

# acc_uses <registry> <id>: the uses this account serves, comma-separated.
acc_uses() {
  jq -r --arg id "$2" '[.uses | to_entries[] | select((.value.mode == "label" and ((.value.accounts // []) | index($id)) != null)
    or (.value.mode == "fixed" and .value.account == $id)
    or (.value.mode == "user" and any(.value.users[]; .account == $id)))
    | .key + (if .value.mode == "user" then " (user \(first(.value.users | to_entries[] | select(.value.account == $id) | .key)))" else "" end)
    + (if .value.default == $id then " (default)" else "" end)] | join(", ")' <<<"$1"
}

# acc_running: the account of the issue the loop is running, if any (old state without one: main).
acc_running() {
  local f="$ACCOUNTS_STATE_DIR/current.json"
  [[ -s "$f" ]] || return 0
  jq -r '.account // "main"' "$f" 2>/dev/null || echo main
}

# identity_problem <registry> <id> <signed-in identity>: says so when the account belongs to a person
# but is signed in as someone else; nothing when it's right or belongs to nobody.
identity_problem() {
  jq -r --arg id "$2" --arg me "$3" 'first(.uses | to_entries[] | select(.value.mode == "user") | .key as $u
    | .value.users | to_entries[] | select(.value.account == $id and .value.identity != $me)
    | "signed in to a different Claude account than the one mapped to \($u) user \(.key)") // empty' <<<"$1"
}

# refuse_if_in_use <registry> <id> <what>: busy running an issue, a use's default or fixed account,
# or someone's own account.
refuse_if_in_use() {
  local reg=$1 id=$2 what=$3 roles
  if [[ "$(acc_running)" == "$id" ]]; then
    fail "$E_REFUSED" "can't $what $id: it is running issue #$(jq -r .n "$ACCOUNTS_STATE_DIR/current.json"). Wait until that issue ends."
  fi
  roles=$(jq -r --arg id "$id" '[.uses | to_entries[]
    | select((.value.mode == "label" and .value.default == $id) or (.value.mode == "fixed" and .value.account == $id)
        or (.value.mode == "user" and any(.value.users[]; .account == $id)))
    | if .value.mode == "user" then .key as $u | first(.value.users | to_entries[] | select(.value.account == $id) | .key)
        | "the \($u) account of user \(.) (remove that first: accounts.sh unmap \($u) --user \(.))"
      elif .value.mode == "label" then "the default for \(.key) (set another with: accounts.sh set-default <id> \(.key))"
      else "the account for \(.key) (assign another with: accounts.sh assign <id> \(.key))" end] | join("; ")' <<<"$reg")
  [[ -z "$roles" ]] || fail "$E_REFUSED" "can't $what $id: it is $roles"
}

# ---------------------------------------------------------------------------------------------
# Claude login state. Identities are never printed. The registry holds one only for a mapped person
# (user-mode uses), as a sha256, so pick can tell that the right person is signed in.
# ---------------------------------------------------------------------------------------------
# claude_on [--timeout <s>] <config dir|""> <claude args...>: runs claude on that account, with the
# overriding variables removed. "" is Claude's default folder (CLAUDE_CONFIG_DIR stays unset).
claude_on() {
  local -a pre=() unset_args=()
  local v
  if [[ "$1" == --timeout ]]; then pre=(timeout -k 5 "$2"); shift 2; fi
  local dir=$1
  shift
  for v in "${OVERRIDE_VARS[@]}"; do unset_args+=(-u "$v"); done
  if [[ -n "$dir" ]]; then
    env "${unset_args[@]}" CLAUDE_CONFIG_DIR="$dir" "${pre[@]}" "$ACCOUNTS_CLAUDE_BIN" "$@"
  else
    env "${unset_args[@]}" "${pre[@]}" "$ACCOUNTS_CLAUDE_BIN" "$@"
  fi
}

# login_end <folder>: the login's end (refresh token expiry) as ISO time, or nothing. Reads only
# that one field of .credentials.json.
login_end() {
  local f="$1/.credentials.json" ms
  [[ -r "$f" ]] || return 0
  ms=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // empty' "$f" 2>/dev/null) || return 0
  [[ "$ms" =~ ^[0-9]+$ ]] || return 0
  date -u -d "@$((ms / 1000))" +%Y-%m-%dT%H:%M:%SZ
}

# login_days_left <ISO time>: whole days until then, rounded down (an ended login is negative).
login_days_left() {
  local secs=$(($(date -u -d "$1" +%s) - $(now_epoch)))
  if ((secs >= 0)); then echo $((secs / 86400)); else echo $((-((-secs + 86399) / 86400))); fi
}

# acc_status <registry> <id>: {"login": signed_in|signed_out|unknown, "plan", "login_end",
# "days_left", "message", "identity"(sha256, internal)}. "unknown" means the check itself failed
# (timeout, tool error), which is not the same as signed out.
acc_status() {
  local reg=$1 id=$2 cfg dir out rc=0 end days=""
  cfg=$(acc_get "$reg" "$id" config_dir)
  dir=$(acc_dir "$reg" "$id")
  end=$(login_end "$dir")
  [[ -n "$end" ]] && days=$(login_days_left "$end")
  # The status call can hang on a bad network: capped, and then reported as "unknown".
  out=$(claude_on --timeout 45 "$cfg" auth status --json </dev/null 2>/dev/null) || rc=$?
  jq -n --arg out "$out" --argjson rc "$rc" --arg end "$end" --arg days "$days" '
    ($out | try fromjson catch null) as $s
    | (if $end == "" then null else $end end) as $end
    | (if $days == "" then null else ($days | tonumber) end) as $days
    | if ($s | type) != "object" or ($s.loggedIn | type) != "boolean" then
        {login:"unknown", message:"could not read the login state (claude auth status failed or timed out)"}
      elif $s.loggedIn | not then {login:"signed_out", message:"signed out"}
      elif $s.authMethod != "claude.ai" then {login:"signed_out", message:"signed in with \($s.authMethod // "?"), not a Claude subscription"}
      elif $days != null and $days < 0 then {login:"signed_out", message:"the login ended on \($end)"}
      else {login:"signed_in", plan:($s.subscriptionType // null), message:"signed in"} end
    | . + {login_end:$end, days_left:$days,
           identity:(if ($s | type) == "object" and ($s.email | type) == "string" then ($s.email | ascii_downcase) else null end)}' |
    hash_identity
}
# Replaces the identity with its sha256, so no email is ever held in output.
hash_identity() {
  local j id
  j=$(cat)
  id=$(jq -r '.identity // empty' <<<"$j")
  if [[ -n "$id" ]]; then
    jq -c --arg h "$(printf '%s' "$id" | sha256sum | cut -d' ' -f1)" '.identity = $h' <<<"$j"
  else
    jq -c '.identity = null' <<<"$j"
  fi
}

# ---------------------------------------------------------------------------------------------
# T3 provider instances (settings.json under providerInstances); main's built-in instance is
# never written
# ---------------------------------------------------------------------------------------------
# t3_settings_update <instance id> <jq filter on that instance's entry> [jq args...]: backup, temp
# file in the same folder, JSON check, unchanged-since-read check, rename; then verifies that
# everything else is intact and restores the backup if not.
t3_settings_update() {
  local inst=$1 filter=$2 f=$ACCOUNTS_T3_SETTINGS orig new tmp backup after
  shift 2
  [[ "$inst" != "$MAIN_PROVIDER" ]] || fail "$E_REFUSED" "the $MAIN_PROVIDER instance (main) is never edited by accounts.sh"
  [[ -s "$f" ]] || fail "$E_T3" "T3 settings not found: $f"
  orig=$(cat "$f")
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$orig" || fail "$E_T3" "$f is not valid JSON; not touching it"
  new=$(jq --arg id "$inst" "$@" ".providerInstances = ((.providerInstances // {}) | .[\$id] = ((.[\$id] // {}) | $filter))" <<<"$orig") ||
    fail "$E_T3" "could not build the new T3 settings"
  if [[ "$(jq -S . <<<"$new")" == "$(jq -S . <<<"$orig")" ]]; then
    return 0
  fi
  backup="$f.bak-accounts-$(stamp)-$$"
  cp -p "$f" "$backup"
  tmp=$(mktemp "$(dirname "$f")/.settings.json.accounts.XXXXXX")
  jq . <<<"$new" >"$tmp"
  chmod --reference="$f" "$tmp"
  if ! jq -e 'type == "object"' "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    fail "$E_T3" "the new T3 settings are not valid JSON; nothing written"
  fi
  [[ -z "${ACCOUNTS_TEST_BEFORE_SWAP:-}" ]] || bash -c "$ACCOUNTS_TEST_BEFORE_SWAP"
  if [[ "$(cat "$f")" != "$orig" ]]; then
    rm -f "$tmp"
    fail "$E_T3" "$f changed while it was being edited; nothing written. Run the command again."
  fi
  mv "$tmp" "$f"
  [[ -z "${ACCOUNTS_TEST_AFTER_SWAP:-}" ]] || bash -c "$ACCOUNTS_TEST_AFTER_SWAP"
  after=$(cat "$f" 2>/dev/null || true)
  if ! jq -e --argjson o "$orig" --argjson n "$new" --arg id "$inst" \
    '(del(.providerInstances[$id]) == ($o | del(.providerInstances[$id]))) and (.providerInstances[$id] == $n.providerInstances[$id])' \
    >/dev/null 2>&1 <<<"$after"; then
    tmp=$(mktemp "$(dirname "$f")/.settings.json.accounts.XXXXXX")
    cp -p "$backup" "$tmp"
    mv "$tmp" "$f"
    fail "$E_T3" "T3 settings didn't verify after the write; restored $backup. If T3 changed settings.json at that moment, redo that change, then run this command again"
  fi
  alog "T3 instance $inst updated (backup $backup)"
}

# t3_has_instance <instance id>: true when T3's settings have that instance.
t3_has_instance() { jq -e --arg i "$1" '.providerInstances[$i] != null' "$ACCOUNTS_T3_SETTINGS" >/dev/null 2>&1; }

# t3_instance_problems <registry> <id>: prints each problem with the account's T3 instance.
t3_instance_problems() {
  local reg=$1 id=$2 inst cfg enabled entry cache
  inst=$(acc_get "$reg" "$id" t3_provider)
  cfg=$(acc_get "$reg" "$id" config_dir)
  enabled=$(acc_get "$reg" "$id" enabled)
  if [[ ! -s "$ACCOUNTS_T3_SETTINGS" ]] || ! entry=$(jq -c --arg i "$inst" '.providerInstances[$i] // null' "$ACCOUNTS_T3_SETTINGS" 2>/dev/null); then
    echo "T3 settings unreadable: $ACCOUNTS_T3_SETTINGS"
    return 0
  fi
  if [[ "$inst" == "$MAIN_PROVIDER" ]]; then
    [[ $(jq -r '.enabled // true' <<<"$entry") == true ]] || echo "T3 instance $inst is disabled in T3"
  elif [[ "$entry" == null ]]; then
    echo "T3 instance $inst is missing (run: accounts.sh add $id \"<Display name>\")"
    return 0
  else
    [[ $(jq -r .driver <<<"$entry") == claudeAgent ]] || echo "T3 instance $inst: driver is not claudeAgent"
    [[ $(jq -r '.config.homePath // ""' <<<"$entry") == "$cfg" ]] || echo "T3 instance $inst: homePath is not $cfg"
    [[ $(jq -r '.enabled // true' <<<"$entry") == "$enabled" ]] || echo "T3 instance $inst: enabled in T3 doesn't match the registry ($enabled)"
  fi
  [[ "$enabled" == true ]] || return 0
  cache="$ACCOUNTS_T3_CACHE_DIR/$inst.json"
  if [[ ! -s "$cache" ]]; then
    echo "T3 hasn't checked instance $inst yet (no $cache)"
  else
    jq -r --arg i "$inst" '(if .status != "ready" then "T3 reports instance \($i) as \(.status // "unknown")" else empty end),
      (if (.auth.status // "") != "authenticated" then "T3 reports instance \($i) auth as \(.auth.status // "unknown")" else empty end)' "$cache" 2>/dev/null ||
      echo "T3 status cache unreadable: $cache"
  fi
}

# ---------------------------------------------------------------------------------------------
# Shared setup: what loop threads rely on from Claude's default folder, given to a new folder.
# Links: CLAUDE.md, custom agents, hand-installed skills (never skills/synced: each account syncs
# its own). A filtered copy: settings.json without credential or endpoint variables. Never copied:
# credentials, .claude.json, sessions, history, caches.
# ---------------------------------------------------------------------------------------------
# link_into <source> <target>: makes target a symlink to source; anything else already there is
# moved to the folder's .setup-backups/ first.
link_into() {
  local src=$1 dst=$2 bdir
  [[ -L "$dst" && "$(readlink "$dst")" == "$src" ]] && return 0
  if [[ -e "$dst" || -L "$dst" ]]; then
    bdir="$(dirname "$dst")/.setup-backups/$(stamp)"
    mkdir -p "$bdir"
    mv "$dst" "$bdir/"
  fi
  ln -s "$src" "$dst"
}

sync_setup_into() {
  local dir=$1 src=$ACCOUNTS_DEFAULT_CLAUDE_DIR f name cur new
  [[ -d "$src" ]] || fail "$E_ERROR" "Claude's default folder not found: $src"
  [[ -f "$src/CLAUDE.md" ]] && link_into "$src/CLAUDE.md" "$dir/CLAUDE.md"
  if [[ -d "$src/agents" ]]; then
    mkdir -p "$dir/agents"
    for f in "$src"/agents/*; do [[ -e "$f" ]] && link_into "$f" "$dir/agents/$(basename "$f")"; done
  fi
  if [[ -d "$src/skills" ]]; then
    mkdir -p "$dir/skills"
    for f in "$src"/skills/*; do
      name=$(basename "$f")
      [[ -d "$f" && "$name" != synced && "$name" != .* ]] || continue
      link_into "$f" "$dir/skills/$name"
    done
  fi
  if [[ -f "$src/settings.json" ]]; then
    new=$(jq 'del(.apiKeyHelper, .awsAuthRefresh, .awsCredentialExport, .otelHeadersHelper)
      | if (.env | type) == "object" then .env |= with_entries(select(.key
          | test("^(ANTHROPIC_|CLAUDE_CODE_OAUTH|CLAUDE_CONFIG_DIR$|CLAUDE_CODE_USE_(BEDROCK|VERTEX)|AWS_|GOOGLE_|VERTEX_)|(_API_KEY|_TOKEN|_SECRET|_BASE_URL|_ENDPOINT)$") | not)) else . end' \
      "$src/settings.json") || fail "$E_ERROR" "$src/settings.json is not valid JSON"
    cur='{}'
    [[ -f "$dir/settings.json" ]] && cur=$(cat "$dir/settings.json")
    new=$(jq -n --argjson cur "$cur" --argjson src "$new" '$cur * $src')
    if [[ "$(jq -S . <<<"$new")" != "$(jq -S . <<<"$cur")" ]]; then
      if [[ -f "$dir/settings.json" ]]; then
        mkdir -p "$dir/.setup-backups/$(stamp)"
        cp -p "$dir/settings.json" "$dir/.setup-backups/$(stamp)/"
      fi
      jq . <<<"$new" >"$dir/settings.json.tmp.$$"
      mv "$dir/settings.json.tmp.$$" "$dir/settings.json"
    fi
  fi
}

# ---------------------------------------------------------------------------------------------
# GitHub labels for labelled uses
# ---------------------------------------------------------------------------------------------
label_repo() { echo "${ACCOUNTS_LABEL_REPO:-$GH_USER/$ISSUES_REPO}"; }

ensure_account_label() {
  local id=$1 name=$2 label="$LABEL_PREFIX$1" desc
  desc="Run this issue on the Claude account \"$name\""
  local existing
  existing=$("$ACCOUNTS_GH_BIN" label list --repo "$(label_repo)" --limit 300 --json name --jq '.[].name') ||
    fail "$E_ERROR" "could not list the labels of $(label_repo) (GitHub unreachable?); try again"
  grep -Fxq "$label" <<<"$existing" && return 0
  "$ACCOUNTS_GH_BIN" label create "$label" --repo "$(label_repo)" --color 5319E7 --description "${desc:0:100}" >/dev/null ||
    fail "$E_ERROR" "could not create the label $label in $(label_repo)"
  alog "created label $label in $(label_repo)"
}
