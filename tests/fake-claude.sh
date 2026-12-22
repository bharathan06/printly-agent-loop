#!/bin/bash
# Fake `claude` for the offline tests (accounts.sh and the loop fixtures); never the real one.
# The login state of a folder is <folder>/fake-auth.json, where <folder> is CLAUDE_CONFIG_DIR, or
# ACCOUNTS_DEFAULT_CLAUDE_DIR when it is unset (main). It holds what `claude auth status --json`
# prints; {"_fail": true} makes the status call fail (a temporary check failure). No file: signed out.
# Every call is appended to $FAKE_CLAUDE_LOG: the folder, whether an override variable got through,
# and the arguments.
set -uo pipefail
dir=${CLAUDE_CONFIG_DIR:-${ACCOUNTS_DEFAULT_CLAUDE_DIR:?fake claude needs ACCOUNTS_DEFAULT_CLAUDE_DIR}}
leak=""
for v in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN; do [[ -n "${!v+x}" ]] && leak+=" $v"; done
echo "CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR-<unset>} leaked=[${leak# }] args=$*" >>"${FAKE_CLAUDE_LOG:-/dev/null}"
f="$dir/fake-auth.json"
case "${1:-} ${2:-}" in
  "auth status")
    if [[ ! -f "$f" ]]; then echo '{"loggedIn":false,"authMethod":"none"}'; exit 1; fi
    if jq -e '._fail // false' "$f" >/dev/null 2>&1; then echo "fake claude: network error" >&2; exit 1; fi
    cat "$f"
    ;;
  "auth login")
    jq -n --arg e "${FAKE_LOGIN_EMAIL:-new@example.test}" \
      '{loggedIn:true, authMethod:"claude.ai", email:$e, subscriptionType:"pro"}' >"$f"
    ;;
  "auth logout")
    echo '{"loggedIn":false,"authMethod":"none"}' >"$f"
    ;;
  *)
    # `claude -p` and anything else: a canned spec-check answer.
    echo '{"structured_output":{"spec_sufficient":true,"missing":[]}}'
    ;;
esac
