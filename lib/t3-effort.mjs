// Reads the thinking effort a T3 thread really runs at, so the poller can check it against the
// issue's effort:<level> label instead of trusting the --option flag it passed.
// Usage: node t3-effort.mjs <threadId> <dbPath> [timeoutSeconds]
// Prints one JSON line: {"record":..,"process":..,"env":..,"sessionId":..,"pid":..}
//   record  the effort in T3's record of the thread's latest run (what T3 hands the provider);
//           "default" when the run carries no effort option
//   process the --effort flag of the live `claude` process for that run (found through the run's
//           native session id, which T3 passes as --session-id/--resume); "default" when the
//           process has no --effort flag
//   env     CLAUDE_CODE_EFFORT_LEVEL in that process's environment, which overrides the flag
// A value is null when it couldn't be read before the timeout (the DB is opened read-only).
import { DatabaseSync } from "node:sqlite";
import { readdirSync, readFileSync } from "node:fs";

const [threadId, dbPath, timeoutArg = "90"] = process.argv.slice(2);
const deadline = Date.now() + Number(timeoutArg) * 1000;
const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

function effortOf(modelSelection) {
  const opt = (modelSelection?.options ?? []).find((o) => o.id === "effort");
  return opt ? String(opt.value) : "default";
}

function fromDb() {
  try {
    const db = new DatabaseSync(dbPath, { readOnly: true });
    const run = db
      .prepare(
        "select payload_json from orchestration_v2_projection_runs where thread_id = ? order by ordinal desc limit 1",
      )
      .get(threadId);
    const pt = db
      .prepare(
        "select payload_json from orchestration_v2_projection_provider_threads where thread_id = ? order by rowid desc limit 1",
      )
      .get(threadId);
    db.close();
    return {
      record: run ? effortOf(JSON.parse(run.payload_json).modelSelection) : null,
      sessionId: pt ? (JSON.parse(pt.payload_json).nativeThreadRef?.nativeId ?? null) : null,
    };
  } catch {
    return { record: null, sessionId: null };
  }
}

function flag(args, name) {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === name) return args[i + 1] ?? null;
    if (args[i].startsWith(name + "=")) return args[i].slice(name.length + 1);
  }
  return null;
}

function fromProcess(sessionId) {
  if (!sessionId) return null;
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    let args;
    try {
      args = readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").filter(Boolean);
    } catch {
      continue;
    }
    if (!/(^|\/)claude$/.test(args[0] ?? "")) continue;
    if (flag(args, "--session-id") !== sessionId && flag(args, "--resume") !== sessionId) continue;
    let env = null;
    try {
      const line = readFileSync(`/proc/${pid}/environ`, "utf8")
        .split("\0")
        .find((e) => e.startsWith("CLAUDE_CODE_EFFORT_LEVEL="));
      env = line ? line.split("=")[1] : null;
    } catch {}
    return { pid: Number(pid), process: flag(args, "--effort") ?? "default", env };
  }
  return null;
}

let out = { record: null, process: null, env: null, sessionId: null, pid: null };
for (;;) {
  const db = fromDb();
  const proc = fromProcess(db.sessionId);
  out = { record: db.record, process: proc?.process ?? null, env: proc?.env ?? null, sessionId: db.sessionId, pid: proc?.pid ?? null };
  if ((out.record !== null && out.process !== null) || Date.now() >= deadline) break;
  sleep(2000);
}
console.log(JSON.stringify(out));
