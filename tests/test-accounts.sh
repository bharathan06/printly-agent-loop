#!/bin/bash
# Offline tests for bin/accounts.sh: every command and refusal, both use modes, a broken registry,
# and broken or concurrently changed T3 settings. Everything runs in a temporary folder under
# tests/out/ with tests/fake-claude.sh and a fake gh; never ~/.claude, ~/.t3, the real claude or GitHub.
# Called by tests/run-fixtures.sh; prints "accounts: passed N, failed M".
set -uo pipefail

LOOP=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
A="$LOOP/bin/accounts.sh"
mkdir -p "$LOOP/tests/out"
T=$(mktemp -d "$LOOP/tests/out/accounts-XXXXXX")
OUT="$T/out"
mkdir -p "$OUT" "$T/claude-main/agents" "$T/claude-main/skills/my-skill" "$T/claude-main/skills/synced/bucket" \
  "$T/claude-main/sessions" "$T/t3/caches" "$T/state" "$T/bin"

# Claude's default folder (main), with things that must and must not be shared.
echo '# shared instructions' >"$T/claude-main/CLAUDE.md"
echo 'agent' >"$T/claude-main/agents/reviewer.md"
echo 'skill' >"$T/claude-main/skills/my-skill/SKILL.md"
echo 'synced' >"$T/claude-main/skills/synced/bucket/SKILL.md"
echo 'secret' >"$T/claude-main/history.jsonl"
echo 'session' >"$T/claude-main/sessions/s.json"
jq -n '{theme:"dark", skipDangerousModePermissionPrompt:true, apiKeyHelper:"/bin/key",
  env:{ANTHROPIC_API_KEY:"x", ANTHROPIC_BASE_URL:"https://proxy", CLAUDE_CODE_OAUTH_TOKEN:"t", FOO:"1"}}' >"$T/claude-main/settings.json"
jq -n '{loggedIn:true, authMethod:"claude.ai", email:"main@example.test", subscriptionType:"max"}' >"$T/claude-main/fake-auth.json"
# main's login ends in 30 days from ACCOUNTS_NOW.
jq -n '{claudeAiOauth:{accessToken:"SECRET-ACCESS", refreshToken:"SECRET-REFRESH", refreshTokenExpiresAt:1800489600000}}' >"$T/claude-main/.credentials.json"
# T3 settings with other keys that must stay untouched.
jq -n '{idleCompaction:"onReturn", providerInstances:{codex:{driver:"codex", enabled:true, config:{binaryPath:"codex"}}}, autoResumeLimitedThreads:true}' >"$T/t3/settings.json"
cp "$T/t3/settings.json" "$T/t3-original.json"
jq -n '{status:"ready", auth:{status:"authenticated"}}' >"$T/t3/caches/claudeAgent.json"

# Fake gh: label list/create against a file; every call logged.
cat >"$T/bin/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >>"$FAKE_GH_LOG"
[[ -n "${FAKE_GH_FAIL:-}" ]] && { echo "gh: network error" >&2; exit 1; }
case "$1 $2" in
  "label list") cat "$FAKE_GH_LABELS" 2>/dev/null || true ;;
  "label create") echo "$3" >>"$FAKE_GH_LABELS" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"

export ACCOUNTS_FILE="$T/loop/accounts.json" ACCOUNTS_HOME="$T/home" ACCOUNTS_DEFAULT_CLAUDE_DIR="$T/claude-main" \
  ACCOUNTS_T3_SETTINGS="$T/t3/settings.json" ACCOUNTS_T3_CACHE_DIR="$T/t3/caches" ACCOUNTS_STATE_DIR="$T/state" \
  ACCOUNTS_LOG_DIR="$T/logs" ACCOUNTS_CLAUDE_BIN="$LOOP/tests/fake-claude.sh" ACCOUNTS_GH_BIN="$T/bin/gh" \
  ACCOUNTS_LABEL_REPO="tester/printly-admin-web" ACCOUNTS_NOW="2026-12-22T00:00:00Z" \
  FAKE_CLAUDE_LOG="$T/claude.log" FAKE_GH_LOG="$T/gh.log" FAKE_GH_LABELS="$T/labels.txt"
mkdir -p "$T/loop"

pass=0
fail=0
# tc <name> <want exit> <pattern>... -- <accounts.sh args...>   (patterns: grep -E; "!" negates)
tc() {
  local name=$1 want=$2 got=0 ok=1 p
  shift 2
  local -a pats=()
  while [[ $# -gt 0 && "$1" != -- ]]; do pats+=("$1"); shift; done
  shift
  "$A" "$@" >"$OUT/$name.out" 2>&1 </dev/null || got=$?
  [[ $got == "$want" ]] || { echo "  exit $got, wanted $want"; ok=0; }
  for p in "${pats[@]}"; do
    if [[ $p == !* ]]; then
      grep -Eq -- "${p:1}" "$OUT/$name.out" && { echo "  unexpected: ${p:1}"; ok=0; }
    else
      grep -Eq -- "$p" "$OUT/$name.out" || { echo "  missing: $p"; ok=0; }
    fi
  done
  result "$name" "$ok"
}
# assert <name> <command...>: passes when the command succeeds.
assert() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then result "$name" 1; else result "$name" 0; fi
}
result() {
  if [[ $2 == 1 ]]; then echo "PASS accounts/$1"; pass=$((pass + 1)); else echo "FAIL accounts/$1 (output: $OUT/$1.out)"; fail=$((fail + 1)); fi
}
reg() { jq -e "$@" "$ACCOUNTS_FILE"; }
t3s() { jq -e "$@" "$ACCOUNTS_T3_SETTINGS"; }
cache_ok() { jq -n '{status:"ready", auth:{status:"authenticated"}}' >"$T/t3/caches/$1.json"; }
SECOND="$T/home/second"

# --- no registry ---------------------------------------------------------------------------------
tc no-registry-list 3 'no registry at' -- list
tc no-registry-pick 3 '"reason":"no_registry"' -- pick development --json

# --- add -----------------------------------------------------------------------------------------
tc add 0 'Account second \("Second"\) is set up' 'T3 instance claude_second' 'It has no use yet' \
  "^  $LOOP/bin/accounts.sh login second$" -- add second "Second"
assert add-registry reg '.accounts.main == {name:"Main", auth:"subscription", t3_provider:"claudeAgent", config_dir:null, enabled:true}
  and .accounts.second.t3_provider == "claude_second" and .accounts.second.enabled == true
  and .uses.development == {mode:"label", accounts:["main"], default:"main"} and .uses["rate-analysis"] == {mode:"fixed", account:null} and .uses["model-hunt"] == {mode:"user", users:{}}'
# A registry made only by add keeps unlabelled development on main, as before accounts existed.
tc add-only-pick 0 '"ok":true,"id":"main"' -- pick development --json
tc add-only-second-unallowed 12 '"reason":"not_allowed"' '"valid_labels":\["claude:main"\]' -- pick development --label claude:second --json
assert add-folder-700 test "$(stat -c %a "$SECOND")" = 700
assert add-t3-entry t3s --arg d "$SECOND" '.providerInstances.claude_second == {driver:"claudeAgent", displayName:"Second", enabled:true, config:{homePath:$d}}'
assert add-t3-rest-intact t3s --slurpfile o "$T/t3-original.json" 'del(.providerInstances.claude_second) == $o[0]'
assert add-t3-backup compgen -G "$T/t3/settings.json.bak-accounts-*"
assert add-links test "$(readlink "$SECOND/CLAUDE.md")" = "$T/claude-main/CLAUDE.md" -a \
  "$(readlink "$SECOND/agents/reviewer.md")" = "$T/claude-main/agents/reviewer.md" -a \
  "$(readlink "$SECOND/skills/my-skill")" = "$T/claude-main/skills/my-skill"
assert add-no-synced test ! -e "$SECOND/skills/synced"
assert add-no-private bash -c "[[ ! -e '$SECOND/.credentials.json' && ! -e '$SECOND/history.jsonl' && ! -e '$SECOND/sessions' && ! -e '$SECOND/.claude.json' ]]"
assert add-settings-filtered jq -e '. == {theme:"dark", skipDangerousModePermissionPrompt:true, env:{FOO:"1"}}' "$SECOND/settings.json"
backups_before=$(compgen -G "$T/t3/settings.json.bak-accounts-*" | wc -l)
tc add-repeat 0 'is set up' -- add second "Second"
assert add-repeat-no-t3-write test "$(compgen -G "$T/t3/settings.json.bak-accounts-*" | wc -l)" = "$backups_before"
tc add-other-name 5 'already exists as "Second"' -- add second "Other"
tc add-main 5 'main is built in' -- add main "Main"
tc add-bad-id 2 'account id must be' -- add Bad_Id "Bad"
assert registry-backups compgen -G "$T/loop/accounts-backups/accounts-*.json"

# T3 settings that aren't valid JSON are never touched.
cp "$ACCOUNTS_T3_SETTINGS" "$T/t3-good.json"
echo '{"broken":' >"$ACCOUNTS_T3_SETTINGS"
tc add-t3-broken 6 'is not valid JSON; not touching it' -- add third "Third"
assert add-t3-broken-untouched test "$(cat "$ACCOUNTS_T3_SETTINGS")" = '{"broken":'
assert add-t3-broken-unregistered reg '.accounts.third == null'
cp "$T/t3-good.json" "$ACCOUNTS_T3_SETTINGS"
# Changed by someone else between read and write: nothing written.
ACCOUNTS_TEST_BEFORE_SWAP="jq '.idleCompaction = \"off\"' '$ACCOUNTS_T3_SETTINGS' >'$T/x' && mv '$T/x' '$ACCOUNTS_T3_SETTINGS'" \
  tc add-t3-concurrent 6 'changed while it was being edited; nothing written' -- add third "Third"
assert add-t3-concurrent-kept t3s '.idleCompaction == "off" and .providerInstances.claude_third == null'
cp "$T/t3-good.json" "$ACCOUNTS_T3_SETTINGS"
# The written file doesn't verify (another key lost): the backup is restored.
ACCOUNTS_TEST_AFTER_SWAP="jq 'del(.providerInstances.codex)' '$ACCOUNTS_T3_SETTINGS' >'$T/x' && mv '$T/x' '$ACCOUNTS_T3_SETTINGS'" \
  tc add-t3-verify 6 "didn.t verify after the write; restored" -- add third "Third"
assert add-t3-verify-restored bash -c "diff <(jq -S . '$ACCOUNTS_T3_SETTINGS') <(jq -S . '$T/t3-good.json')"

# Two adds at once: the lock keeps both.
"$A" add third "Third" >"$OUT/par1.out" 2>&1 &
"$A" add rater "Rater" >"$OUT/par2.out" 2>&1 &
wait
assert add-concurrent reg '.accounts.third.name == "Third" and .accounts.rater.name == "Rater" and .accounts.second.name == "Second"'
assert add-concurrent-t3 t3s '.providerInstances.claude_third.enabled and .providerInstances.claude_rater.enabled and .providerInstances.claude_second.enabled'

# --- allow / set-default (label mode) -------------------------------------------------------------
FAKE_GH_FAIL=1 tc allow-gh-down 1 'could not list the labels of tester/printly-admin-web' -- allow second development
assert allow-gh-down-unchanged reg '.uses.development.accounts == ["main"]'
tc allow 0 'second may now run development \(issue label claude:second\)' -- allow second development
assert allow-label grep -q 'label create claude:second --repo tester/printly-admin-web --color 5319E7 --description Run this issue on the Claude account "Second"' "$T/gh.log"
tc allow-repeat 0 'may now run' -- allow second development
assert allow-label-once test "$(grep -c 'label create claude:second' "$T/gh.log")" = 1 -a "$(grep -c '^claude:second$' "$FAKE_GH_LABELS")" = 1
assert allow-registry reg '.uses.development.accounts == ["main","second"]'
tc allow-fixed-use 2 "use 'rate-analysis' is fixed-mode" -- allow second rate-analysis
tc allow-unknown-use 2 "unknown use 'deploy'" -- allow second deploy
tc allow-unknown-account 2 "no account 'nobody'" -- allow nobody development
tc set-default-not-allowed 5 "third isn't allowed for development yet" -- set-default third development
tc allow-main 0 'main may now run development' -- allow main development
tc set-default 0 'main is now the default for development' -- set-default main development

# --- pick (label mode) -----------------------------------------------------------------------------
cache_ok claude_second
for a in second rater; do
  jq -n --arg e "$a@example.test" '{loggedIn:true, authMethod:"claude.ai", email:$e, subscriptionType:"pro"}' >"$T/home/$a/fake-auth.json"
done
tc pick-default 0 '^\{"ok":true,"id":"main","name":"Main","t3_provider":"claudeAgent","config_dir":null,"warnings":\[\]\}$' -- pick development --json
tc pick-second 0 "\"id\":\"second\",\"name\":\"Second\",\"t3_provider\":\"claude_second\",\"config_dir\":\"$SECOND\"" -- pick development --label claude:second --json
tc pick-human 0 '^second \(Second\): T3 instance claude_second, config folder ' -- pick development --label claude:second
tc pick-unknown 10 '"reason":"unknown_label"' '"valid_labels":\["claude:main","claude:second"\]' -- pick development --label claude:nobody --json
tc pick-case 10 '"reason":"unknown_label"' -- pick development --label Claude:Second --json
tc pick-other-prefix 10 '"reason":"unknown_label"' -- pick development --label effort:high --json
tc pick-several 11 '"reason":"several_labels"' -- pick development --label claude:main --label claude:second --json
tc pick-not-allowed 12 '"reason":"not_allowed"' "account third isn't allowed for development" -- pick development --label claude:third --json
tc pick-unknown-use 16 '"reason":"unknown_use"' -- pick deploy --json
tc pick-usage 2 'usage|accounts.sh add' -- pick
# Signed out vs a check that couldn't run.
mv "$SECOND/fake-auth.json" "$T/second-auth.json" 2>/dev/null || true
tc pick-signed-out 14 '"reason":"signed_out"' -- pick development --label claude:second --json
echo '{"_fail":true}' >"$SECOND/fake-auth.json"
tc pick-check-failed 20 '"reason":"check_failed"' 'could not read the login state' -- pick development --label claude:second --json
jq -n '{loggedIn:true, authMethod:"api-key", email:"second@example.test"}' >"$SECOND/fake-auth.json"
tc pick-wrong-auth 14 'not a Claude subscription' -- pick development --label claude:second --json
jq -n '{loggedIn:true, authMethod:"claude.ai", email:"second@example.test", subscriptionType:"pro"}' >"$SECOND/fake-auth.json"
jq -n '{claudeAiOauth:{refreshTokenExpiresAt:1766275200000}}' >"$SECOND/.credentials.json"  # ended 2025-12-21
tc pick-login-ended 14 'the login ended on 2025-12-21' -- pick development --label claude:second --json
jq -n '{claudeAiOauth:{refreshTokenExpiresAt:1766880000000}}' >"$SECOND/.credentials.json"  # 2025-12-28
ACCOUNTS_NOW=2025-12-22T00:00:00Z tc pick-warning 0 '"warnings":\[\{"id":"second","name":"Second","login_end":"2025-12-28T00:00:00Z","days_left":6,"fix":"accounts.sh login second"\}\]' \
  -- pick development --json
# Ended 12 hours ago: signed out at once (not "0 days left").
jq -n '{claudeAiOauth:{refreshTokenExpiresAt:1766361600000}}' >"$SECOND/.credentials.json"  # 2025-12-22T00:00Z
ACCOUNTS_NOW=2025-12-22T12:00:00Z tc pick-login-just-ended 14 'the login ended on 2025-12-22' -- pick development --label claude:second --json
rm -f "$SECOND/.credentials.json"
# The overriding variables never reach claude.
: >"$FAKE_CLAUDE_LOG"
ANTHROPIC_API_KEY=x CLAUDE_CODE_OAUTH_TOKEN=y CLAUDE_CONFIG_DIR=/wrong tc pick-no-overrides 0 '"id":"main"' -- pick development --json
assert pick-no-overrides-log grep -q '^CLAUDE_CONFIG_DIR=<unset> leaked=\[\] args=auth status --json$' "$FAKE_CLAUDE_LOG"

# --- assign / fixed mode (the future rate-analysis use) -------------------------------------------
tc pick-fixed-unassigned 15 '"reason":"use_unassigned"' 'run: accounts.sh assign <id> rate-analysis' -- pick rate-analysis --json
cache_ok claude_rater
tc assign 0 'rater is now the account for rate-analysis' -- assign rater rate-analysis
tc pick-fixed 0 '"id":"rater","name":"Rater","t3_provider":"claude_rater"' -- pick rate-analysis --json
tc pick-fixed-other-label 12 '"reason":"not_allowed"' -- pick rate-analysis --label claude:second --json
tc pick-rater-for-dev 12 "account rater isn't allowed for development" -- pick development --label claude:rater --json
assert rater-no-label bash -c "! grep -q 'claude:rater' '$T/gh.log'"
tc assign-replaces 0 'second is now the account for rate-analysis' -- assign second rate-analysis
assert assign-one reg '.uses["rate-analysis"] == {mode:"fixed", account:"second"}'
tc assign-label-use 2 "use 'development' is label-mode" -- assign rater development
tc assign-back 0 'rater is now the account' -- assign rater rate-analysis

# --- map / user mode (model-hunt: one person, one account) -------------------------------------------
# tcin <name> <want exit> <stdin> <pattern>... -- <args>: tc with something typed in.
tcin() {
  local name=$1 want=$2 typed=$3 got=0 ok=1 p
  shift 3
  local -a pats=()
  while [[ $1 != -- ]]; do pats+=("$1"); shift; done
  shift
  printf '%s\n' "$typed" | "$A" "$@" >"$OUT/$name.out" 2>&1 || got=$?
  [[ $got == "$want" ]] || { echo "  exit $got, wanted $want"; ok=0; }
  for p in "${pats[@]}"; do
    if [[ $p == !* ]]; then grep -Eq -- "${p:1}" "$OUT/$name.out" && { echo "  unexpected: ${p:1}"; ok=0; }
    else grep -Eq -- "$p" "$OUT/$name.out" || { echo "  missing: $p"; ok=0; }; fi
  done
  result "$name" "$ok"
}
tc pick-user-none 17 '"reason":"unknown_user"' '!nobody-1' -- pick model-hunt --user nobody-1 --json
tcin map-wrong-email 5 'third@example.test' 'signed in to a different Claude account than that email. Nothing was mapped' '!example.test' -- map second model-hunt --user admin-2
assert map-wrong-email-unchanged reg '.uses["model-hunt"].users == {}'
tcin map 0 ' Second@Example.test ' '^User admin-2 now runs model-hunt on account second only' '!example.test' -- map second model-hunt --user admin-2
assert map-registry reg '.uses["model-hunt"].users | keys == ["admin-2"] and .["admin-2"].account == "second" and (.["admin-2"].identity | length) == 64'
tcin map-repeat 0 'second@example.test' 'now runs' -- map second model-hunt --user admin-2
tcin map-main 0 'main@example.test' 'on account main only' -- map main model-hunt --user admin-1
tcin map-user-twice 5 'rater@example.test' 'user admin-2 already has account second' -- map rater model-hunt --user admin-2
tcin map-account-twice 5 'second@example.test' 'account second already belongs to user admin-2 for model-hunt: one account per person' -- map second model-hunt --user admin-3
tcin map-email-as-user 2 'x' 'never an email' -- map rater model-hunt --user rater@example.org
tcin map-not-an-email 2 'hello' 'not an email address' -- map rater model-hunt --user admin-3
tc map-no-email 2 'no email given' -- map rater model-hunt --user admin-3
tc map-usage 2 'accounts.sh map' -- map rater model-hunt
tcin map-dev 2 'x@y' "use 'development' is label-mode" -- map rater development --user admin-3
tcin map-unknown-use 2 'x@y' "unknown use 'deploy'" -- map rater deploy --user admin-3
tc allow-user-use 2 'use: accounts.sh map <id> model-hunt --user' -- allow rater model-hunt
tc assign-user-use 2 'use: accounts.sh map <id> model-hunt --user' -- assign rater model-hunt
tc pick-user 0 "\"ok\":true,\"id\":\"second\".*\"config_dir\":\"$SECOND\"" -- pick model-hunt --user admin-2 --json
tc pick-user-main 0 '"id":"main".*"config_dir":null' -- pick model-hunt --user admin-1 --json
tc pick-user-missing 2 'model-hunt needs --user' -- pick model-hunt --json
tc pick-user-label 2 'picked by --user, not by --label' -- pick model-hunt --label claude:second --user admin-2
tc pick-user-on-dev 2 'takes no --user' -- pick development --user admin-2
# The same account can also do development, chosen by label; an account mapped only here can't.
tc pick-both-uses 0 '"id":"second"' -- pick development --label claude:second --json
assert map-no-label bash -c "! grep -q 'claude:rater' '$T/gh.log'"
tc list-user 0 '^main +Main +yes +development \(default\), model-hunt \(user admin-1\)' '^second +Second +yes +development, model-hunt \(user admin-2\)' '!example.test' -- list
# Signed out, unreadable, or signed in as someone else: refused, never another account.
cp "$SECOND/fake-auth.json" "$T/second-ok.json"
echo '{"loggedIn":false}' >"$SECOND/fake-auth.json"
tc pick-user-signed-out 14 '"reason":"signed_out"' '!"id":"main"' -- pick model-hunt --user admin-2 --json
echo '{"_fail":true}' >"$SECOND/fake-auth.json"
tc pick-user-check-failed 20 '"reason":"check_failed"' -- pick model-hunt --user admin-2 --json
jq '.email = "someone.else@example.test"' "$T/second-ok.json" >"$SECOND/fake-auth.json"
tc pick-user-wrong 18 '"reason":"wrong_account"' '!example.test' -- pick model-hunt --user admin-2 --json
tc check-wrong-person 1 'PROBLEM: signed in to a different Claude account than the one mapped to model-hunt user admin-2' -- check second
cp "$T/second-ok.json" "$SECOND/fake-auth.json"
jq -n '{claudeAiOauth:{refreshTokenExpiresAt:1766880000000}}' >"$SECOND/.credentials.json"  # 2025-12-28
ACCOUNTS_NOW=2025-12-22T00:00:00Z tc pick-user-warning 0 '"id":"second".*"days_left":6' -- pick model-hunt --user admin-2 --json
ACCOUNTS_NOW=2025-12-22T00:00:00Z tc pick-user-warning-own 0 '"id":"main".*"warnings":\[\]' -- pick model-hunt --user admin-1 --json
rm -f "$SECOND/.credentials.json"
# A mapped account signs in again only as the same person.
FAKE_LOGIN_EMAIL=someone.else@example.test script -qec "$A login second" /dev/null >"$OUT/login-wrong-person.out" 2>&1
assert login-wrong-person grep -q 'Signed second out again. Sign in with the right one' "$OUT/login-wrong-person.out"
assert login-wrong-person-out jq -e '.loggedIn == false' "$SECOND/fake-auth.json"
cp "$T/second-ok.json" "$SECOND/fake-auth.json"
tc disable-mapped 5 "can't disable second: it is the model-hunt account of user admin-2 \(remove that first: accounts.sh unmap model-hunt --user admin-2\)" -- disable second
tc remove-mapped 5 'the model-hunt account of user admin-2' -- remove second
tc unmap 0 'User admin-2 has no account for model-hunt any more' -- unmap model-hunt --user admin-2
tc unmap-repeat 2 'has no account for model-hunt' -- unmap model-hunt --user admin-2
tc pick-unmapped 17 '"reason":"unknown_user"' -- pick model-hunt --user admin-2 --json
# A registry from before user-mode uses gets the use with its first person; the rest is unchanged.
jq 'del(.uses["model-hunt"])' "$ACCOUNTS_FILE" >"$T/x" && mv "$T/x" "$ACCOUNTS_FILE"
cp "$ACCOUNTS_FILE" "$T/old-registry.json"
tc old-registry-dev 0 '"id":"main"' -- pick development --json
tc old-registry-pick 16 '"reason":"unknown_use"' -- pick model-hunt --user admin-1 --json
tcin old-registry-map 0 'second@example.test' 'now runs' -- map second model-hunt --user admin-2
assert old-registry-rest reg --slurpfile o "$T/old-registry.json" 'del(.uses["model-hunt"]) == $o[0]'
tc unmap-again 0 'any more' -- unmap model-hunt --user admin-2

# --- refusals: running an issue, a use's default, a use's fixed account ----------------------------
echo '{"n":7,"account":"second"}' >"$T/state/current.json"
tc disable-running 5 "can't disable second: it is running issue #7" -- disable second
tc disallow-running 5 "can't disallow second: it is running issue #7" -- disallow second development
tc remove-running 5 "can't remove second: it is running issue #7" -- remove second
tc login-running 5 'second is running issue #7; log in after it ends' -- login second
# An old current.json without an account means main.
echo '{"n":8}' >"$T/state/current.json"
tc old-current-is-main 5 "can't disallow main: it is running issue #8" -- disallow main development
mv "$T/state/current.json" "$T/state/current.done.json"
tc disable-default 5 "can't disable main: it is the default for development \(set another with: accounts.sh set-default <id> development\)" -- disable main
tc disallow-default 5 "it is the default for development" -- disallow main development
tc disable-fixed 5 "can't disable rater: it is the account for rate-analysis \(assign another with: accounts.sh assign <id> rate-analysis\)" -- disable rater
tc remove-fixed 5 'it is the account for rate-analysis' -- remove rater
tc remove-main 5 'main .* can never be removed' -- remove main
tc login-main 5 'sign it in with plain `claude auth login`' -- login main

# --- disallow / disable / enable ---------------------------------------------------------------------
tc disallow 0 'second may no longer run development. The label claude:second stays' -- disallow second development
assert disallow-keeps-label bash -c "! grep -q 'label delete' '$T/gh.log'"
tc pick-disallowed 12 '"reason":"not_allowed"' '"valid_labels":\["claude:main"\]' -- pick development --label claude:second --json
tc allow-again 0 'may now run' -- allow second development
tc disable 0 'second is disabled' -- disable second
assert disable-t3 t3s '.providerInstances.claude_second.enabled == false and .providerInstances.claude_third.enabled == true'
tc pick-disabled 13 '"reason":"disabled"' '"valid_labels":\["claude:main"\]' -- pick development --label claude:second --json
tc set-default-disabled 5 'second is disabled' -- set-default second development
tc enable 0 'second is enabled' -- enable second
assert enable-t3 t3s '.providerInstances.claude_second.enabled == true'
tc pick-enabled 0 '"id":"second"' -- pick development --label claude:second --json

# --- login (interactive; `script` gives it a terminal) -------------------------------------------------
tc login-no-tty 2 'login is interactive' -- login second
logintty() { # logintty <name> <want exit> <email> <pattern>...
  local name=$1 want=$2 email=$3 got=0 ok=1 p
  shift 3
  FAKE_LOGIN_EMAIL=$email script -qec "$A login third" /dev/null >"$OUT/$name.out" 2>&1 || got=$?
  [[ $got == "$want" ]] || { echo "  exit $got, wanted $want"; ok=0; }
  for p in "$@"; do
    if [[ $p == !* ]]; then grep -Eq -- "${p:1}" "$OUT/$name.out" && { echo "  unexpected: ${p:1}"; ok=0; }
    else grep -Eq -- "$p" "$OUT/$name.out" || { echo "  missing: $p"; ok=0; }; fi
  done
  result "$name" "$ok"
}
cache_ok claude_third
# Another account's check fails, so the new login can't be compared: signed out again.
mv "$T/claude-main/fake-auth.json" "$T/main-auth.json" && echo '{"_fail":true}' >"$T/claude-main/fake-auth.json"
logintty login-cant-compare 1 "couldn.t check that this is a different Claude account from main" '!example.test'
assert login-cant-compare-signed-out jq -e '.loggedIn == false' "$T/home/third/fake-auth.json"
mv "$T/main-auth.json" "$T/claude-main/fake-auth.json"
logintty login-same-as-main 5 'MAIN@example.test' "that is the same Claude account as 'main'. Signed third out again" '!example.test'
assert login-same-signed-out jq -e '.loggedIn == false' "$T/home/third/fake-auth.json"
logintty login 0 'third@example.test' "Signing in account third \(\"Third\"\) with CLAUDE_CONFIG_DIR=$T/home/third" \
  'third \(Third\): signed in, plan pro' '!PROBLEM' '!example.test'
assert login-log grep -q "^CLAUDE_CONFIG_DIR=$T/home/third leaked=\\[\\] args=auth login --claudeai$" "$FAKE_CLAUDE_LOG"
# T3 still shows the instance signed out right after the login: login waits for T3's re-check...
echo '{"status":"error","auth":{"status":"unauthenticated"}}' >"$T/t3/caches/claude_third.json"
(sleep 3 && cache_ok claude_third) &
ACCOUNTS_T3_WAIT=20 logintty login-waits-for-t3 0 'third@example.test' 'Waiting up to 20s for T3 to re-check instance claude_third' \
  'third \(Third\): signed in, plan pro' '!PROBLEM'
wait
# ...and reports it when T3 doesn't re-check in time.
echo '{"status":"error","auth":{"status":"unauthenticated"}}' >"$T/t3/caches/claude_third.json"
ACCOUNTS_T3_WAIT=2 logintty login-t3-not-rechecked 1 'third@example.test' 'PROBLEM: T3 reports instance claude_third auth as unauthenticated'
cache_ok claude_third

# --- check / list ---------------------------------------------------------------------------------------
cache_ok claude_rater
tc check 0 '^main \(Main\): signed in, plan max, login ends 2027-01-21T00:00:00Z, T3 instance claudeAgent$' \
  '^second \(Second\): signed in, plan pro, login ends unknown, T3 instance claude_second$' '!PROBLEM' '!example.test' -- check
tc check-json 0 '"id":"main"' '"login":"signed_in"' '!example.test' '!identity' -- check --json
ACCOUNTS_NOW=2027-01-15T00:00:00Z tc check-warning 0 'WARNING: login ends 2027-01-21T00:00:00Z \(in 6 days\): run claude auth login' -- check main
mv "$SECOND/fake-auth.json" "$T/second-auth2.json"
tc check-signed-out 1 'PROBLEM: login: signed out' -- check second
mv "$T/second-auth2.json" "$SECOND/fake-auth.json"
mv "$T/t3/caches/claude_second.json" "$T/claude_second-cache.json"
tc check-no-t3-cache 1 "PROBLEM: T3 hasn't checked instance claude_second yet" -- check second
jq -n '{status:"error", auth:{status:"unauthenticated"}}' >"$T/t3/caches/claude_second.json"
tc check-t3-unhealthy 1 'PROBLEM: T3 reports instance claude_second as error' 'auth as unauthenticated' -- check second
cache_ok claude_second
jq '.providerInstances.claude_second.config.homePath = "/elsewhere"' "$ACCOUNTS_T3_SETTINGS" >"$T/x" && mv "$T/x" "$ACCOUNTS_T3_SETTINGS"
tc check-t3-wrong-home 1 'PROBLEM: T3 instance claude_second: homePath is not' -- check second
tc add-repairs-t3 0 'is set up' -- add second "Second"
tc check-repaired 0 '!PROBLEM' -- check second
tc list 0 '^ID +NAME +ENABLED +USES +LOGIN +LOGIN ENDS$' '^main +Main +yes +development \(default\) +signed_in +2027-01-21T00:00:00Z$' \
  '^rater +Rater +yes +rate-analysis +signed_in' '!example.test' -- list
tc list-json 0 '"id":"second","name":"Second","enabled":true,"uses":"development"' '!example.test' -- list --json

# --- sync-setup -------------------------------------------------------------------------------------------
echo 'local edit' >"$T/home/third/CLAUDE.md.tmp" && rm "$T/home/third/CLAUDE.md" && mv "$T/home/third/CLAUDE.md.tmp" "$T/home/third/CLAUDE.md"
echo '{"theme":"light","localOnly":1}' >"$T/home/third/settings.json"
tc sync-setup 0 'Shared setup synced into' -- sync-setup third
assert sync-setup-relinked test "$(readlink "$T/home/third/CLAUDE.md")" = "$T/claude-main/CLAUDE.md"
assert sync-setup-backup compgen -G "$T/home/third/.setup-backups/*/CLAUDE.md"
assert sync-setup-settings jq -e '.theme == "dark" and .localOnly == 1 and (.env | has("ANTHROPIC_API_KEY") | not)' "$T/home/third/settings.json"
tc sync-setup-repeat 0 'synced' -- sync-setup third
tc sync-setup-main 5 'nothing to share' -- sync-setup main

# --- remove ---------------------------------------------------------------------------------------------
tc remove 0 "Archived $T/home/third to $T/home/archive/third-" 'third is removed' -- remove third
assert remove-archived bash -c "compgen -G '$T/home/archive/third-*/settings.json' && [[ ! -e '$T/home/third' ]]"
assert remove-registry reg '.accounts.third == null'
assert remove-t3-disabled t3s '.providerInstances.claude_third.enabled == false'
tc remove-repeat 2 "no account 'third'" -- remove third

# --- broken registry --------------------------------------------------------------------------------------
cp "$ACCOUNTS_FILE" "$T/good-registry.json"
echo '{"version":1,' >"$ACCOUNTS_FILE"
tc registry-not-json 4 'registry invalid: .* is not valid JSON' -- list
tc registry-not-json-pick 4 '"reason":"registry_invalid"' -- pick development --json
tc registry-not-json-allow 4 'registry invalid' -- allow second development
jq '.accounts.second.auth = "api_key"' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-api-key 4 'second: auth "api_key" is not supported \(only "subscription" for now\)' -- check
jq '.accounts.main.config_dir = "/x"' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-main-edited 4 'main must keep config_dir null and t3_provider claudeAgent' -- list
jq '.uses.development.default = "nobody"' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-bad-default 4 'default \\"nobody\\" is not one of its accounts' -- pick development --json
jq '.accounts.rater.config_dir = .accounts.second.config_dir' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-dup-dir 4 'is used by more than one account' -- list
jq '.uses.development.mode = "round-robin"' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-bad-mode 4 'mode must be label, fixed or user' -- list
jq '.uses["model-hunt"].users = {a:{account:"second",identity:("a"*64)}, b:{account:"second",identity:("b"*64)}}' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-shared-person 4 'account "second" belongs to more than one user' -- list
jq '.uses["model-hunt"].users = {a:{account:"nobody",identity:"x"}}' "$T/good-registry.json" >"$ACCOUNTS_FILE"
tc registry-bad-person 4 'user a has unknown account "nobody"' 'user a has no identity' -- list
echo '[]' >"$ACCOUNTS_FILE"
tc registry-array 4 'must be a JSON object' -- list
cp "$T/good-registry.json" "$ACCOUNTS_FILE"
tc registry-restored 0 'main' -- list

# --- nothing secret in any output ------------------------------------------------------------------------
assert no-emails-anywhere bash -c "! grep -rl 'example.test' '$OUT' '$T/logs' '$ACCOUNTS_FILE'"
assert no-tokens-anywhere bash -c "! grep -rlE 'SECRET-(ACCESS|REFRESH)' '$OUT' '$T/logs' '$ACCOUNTS_FILE' '$T/home'"

echo "accounts: passed $pass, failed $fail"
[[ $fail == 0 ]]
