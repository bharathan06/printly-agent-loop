#!/bin/bash
# Root-only setup for the Printly bug-fix loop on Macserver (sudo needed a password, so the
# setup run collected these here instead). Safe to re-run: every step is idempotent.
#
#   sudo bash /home/bharathan/projects/printly-admin/agent-loop/setup/needs-sudo.sh
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with: sudo bash $0" >&2; exit 1; }

USER_NAME=bharathan
USER_HOME=/home/bharathan
WEB=/home/bharathan/projects/printly-admin/printly-admin-web
NODE_BIN=$USER_HOME/.nvm/versions/node/v24.19.0/bin

step() { printf '\n==> %s\n' "$*"; }

# 1. Package lists (they're stale: the current libgbm1/libasound2 builds 404 without this).
step "apt-get update"
apt-get update

# 2. jq (already installed; kept so the script is complete) and shellcheck (lints the loop).
step "jq, shellcheck"
DEBIAN_FRONTEND=noninteractive apt-get install -y jq shellcheck

# 3. GitHub CLI from GitHub's official apt repository (https://cli.github.com/packages).
#    A manually installed gh also exists in ~/.local/bin; the loop prefers /usr/bin/gh.
step "gh from cli.github.com"
install -d -m 0755 /etc/apt/keyrings
if [[ ! -s /etc/apt/keyrings/githubcli-archive-keyring.gpg ]]; then
  tmp=$(mktemp)
  wget -nv -O "$tmp" https://cli.github.com/packages/githubcli-archive-keyring.gpg
  install -m 0644 "$tmp" /etc/apt/keyrings/githubcli-archive-keyring.gpg
  rm -f "$tmp"
fi
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
  >/etc/apt/sources.list.d/github-cli.list
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y gh

# 4. Headless Chromium's OS libraries (= `npx playwright install --with-deps chromium`; the
#    browser itself is already downloaded to ~/.cache/ms-playwright as the normal user).
step "Playwright Chromium OS dependencies"
(cd "$WEB" && PATH="$NODE_BIN:$PATH" "$WEB/node_modules/.bin/playwright" install-deps chromium)

# 5. Never sleep: this is an always-on server.
step "mask sleep targets"
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

# 6. Linger (user services and timers run without a login). Already "yes" at setup time.
step "linger"
if [[ $(loginctl show-user "$USER_NAME" -p Linger --value 2>/dev/null) != yes ]]; then
  loginctl enable-linger "$USER_NAME"
fi
loginctl show-user "$USER_NAME" -p Linger

step "done"
gh --version | head -1
shellcheck --version | sed -n 2p
