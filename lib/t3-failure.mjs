// Reads how a T3 thread's latest run ended, for the recovery classifier (lib/recovery.sh).
// Usage: node t3-failure.mjs <threadId> [dbPath|-]
// Prints one JSON line:
//   {"source":"db"|"none","runId":..,"runOrdinal":n,"runStatus":"failed"|"interrupted"|..,
//    "runRequestedAt":iso,"runCompletedAt":iso,"failureClass":"provider_error"|"transport_error"|"usage_limit"|..,
//    "failureCode":..,"failureMessage":..,"retryable":bool|null,"failedAt":iso}
//
// `t3 thread show --json` (t3 0.1.13) reports a failed thread only as status "failed" with the
// provider's message in `error`; the structured failure (class, code, retryable) lives in T3's
// state DB, which this opens read-only. Any DB problem prints {"source":"none"}: the caller then
// falls back to the message text, and when unsure never resumes.
import { DatabaseSync } from "node:sqlite";

const [threadId, dbPath = "-"] = process.argv.slice(2);

function read() {
  if (!threadId || dbPath === "-") return { source: "none" };
  let db;
  try {
    db = new DatabaseSync(dbPath, { readOnly: true });
    const run = db
      .prepare(
        "select run_id, ordinal, status, requested_at, completed_at from orchestration_v2_projection_runs " +
          "where thread_id = ? order by ordinal desc limit 1",
      )
      .get(threadId);
    if (!run) return { source: "none" };
    // The run's terminal error item (a "Provider recovered" item has status completed: skip it).
    const item = db
      .prepare(
        "select payload_json from orchestration_v2_projection_turn_items " +
          "where thread_id = ? and run_id = ? and type = 'error' and status = 'failed' " +
          "order by updated_at desc limit 1",
      )
      .get(threadId, run.run_id);
    const p = item ? JSON.parse(item.payload_json) : {};
    const f = p.failure ?? {};
    return {
      source: "db",
      runId: run.run_id,
      runOrdinal: run.ordinal,
      runStatus: run.status,
      runRequestedAt: run.requested_at ?? null,
      runCompletedAt: run.completed_at ?? null,
      failureClass: f.class ?? null,
      failureCode: f.code ?? null,
      failureMessage: f.message ?? null,
      retryable: f.retryable ?? null,
      failedAt: p.completedAt ?? run.completed_at ?? null,
    };
  } catch {
    return { source: "none" };
  } finally {
    try {
      db?.close();
    } catch {}
  }
}

console.log(JSON.stringify(read()));
