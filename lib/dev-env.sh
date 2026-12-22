#!/bin/bash
# Source before running printly-admin-web's tooling on Macserver:
#   source /home/bharathan/projects/printly-admin/agent-loop/lib/dev-env.sh
# Local-only workarounds; none of this belongs in either repo.

VENDOR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/vendor"

# Node 24 from nvm, corepack's pnpm without the download prompt.
export NVM_DIR="$HOME/.nvm"
# shellcheck source=/dev/null
[[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh" >/dev/null 2>&1
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0

# This CPU (i5-3210M) has no AVX2, so oxc-parser's native binding (used by knip) crashes with
# "Illegal instruction". The preload swaps only that module for its WebAssembly build.
export NODE_PATH="$VENDOR/node_modules${NODE_PATH:+:$NODE_PATH}"
case " ${NODE_OPTIONS:-} " in
  *oxc-wasi-preload*) ;;
  *) export NODE_OPTIONS="--require $VENDOR/oxc-wasi-preload.cjs --disable-warning=ExperimentalWarning ${NODE_OPTIONS:-}" ;;
esac

# Headless Chromium's system libraries: until setup/needs-sudo.sh has run
# `playwright install-deps`, use the copies unpacked under vendor/chromium-libs.
if ! /sbin/ldconfig -p 2>/dev/null | grep -q 'libgbm\.so\.1'; then
  export LD_LIBRARY_PATH="$VENDOR/chromium-libs/root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
