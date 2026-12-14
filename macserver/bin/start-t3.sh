#!/bin/bash
export NVM_DIR="$HOME/.nvm"
. "$NVM_DIR/nvm.sh"
export PATH="$HOME/.local/bin:$PATH"
npx t3 serve --host "$(tailscale ip -4)"
