// Macserver's CPU (Intel i5-3210M, no AVX2) dies with "Illegal instruction" in oxc-parser's
// native binding, which knip uses. This preload switches only that one module to its WebAssembly
// build (installed next to this file), leaving rolldown, oxc-resolver etc. native.
// Enabled via: NODE_OPTIONS="--require <this file>" NODE_PATH=<this dir>/node_modules
// Local workaround only; never needed in CI.
"use strict";
const { registerHooks } = require("node:module");

const target = /[\\/]oxc-parser[\\/]src-js[\\/]bindings\.js$/;

registerHooks({
  load(url, context, nextLoad) {
    const result = nextLoad(url, context);
    if (!target.test(url) || result.source == null) return result;
    // Make this one loader take its strict-WASI path; the env var itself stays unset.
    const source = String(result.source).replaceAll("process.env.NAPI_RS_FORCE_WASI", "'error'");
    return { ...result, source };
  },
});
