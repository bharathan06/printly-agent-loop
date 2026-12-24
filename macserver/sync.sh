#!/bin/bash
# Copies the Macserver setup files that live outside agent-loop/ into this repo, so they're
# version-controlled with the loop. Run before committing: bash macserver/sync.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cp ~/.config/systemd/user/bugloop.service ~/.config/systemd/user/bugloop.timer \
   ~/.config/systemd/user/t3code.service ~/.config/systemd/user/agentloop-recovery.service \
   ~/.config/systemd/user/agentloop-recovery.timer "$HERE/systemd/"
cp ~/.config/systemd/user/t3code.service.d/claude-retry.conf "$HERE/systemd/t3code.service.d/"
cp ~/.local/bin/t3 "$HERE/bin/t3"
cp ~/start-t3.sh "$HERE/bin/start-t3.sh"
sed -n '/>>> agent-loop/,/<<< agent-loop/p' ~/.bashrc >"$HERE/bashrc-snippet.sh"
cp ~/.claude/skills/synced/*/printly-admin-issue/SKILL.md "$HERE/skills/printly-admin-issue/"
echo "synced into $HERE"
