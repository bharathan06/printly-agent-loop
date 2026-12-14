// Reads why a T3 thread stopped and, for a usage limit, when the limit resets.
// Usage: node t3-limit.mjs <threadId> <errorText> <limitedSinceIso> <fallbackHours> [dbPath|-]
// Prints one JSON line: {"limited":bool,"resetAt":iso,"source":"db"|"text"|"fallback"}.
//
// `t3 thread show --json` (t3 0.1.13) reports a Limited thread only as status "failed" with the
// provider's message in `error`; the structured failure (class "usage_limit", resetAt) lives in
// T3's state DB, which this opens read-only. Any DB problem falls back to the message text.
import { DatabaseSync } from "node:sqlite";

const [threadId, errorText = "", limitedSince, fallbackHours = "5", dbPath = "-"] = process.argv.slice(2);
const since = Date.parse(limitedSince) || Date.now();

const LIMIT_TEXT = /usage limit|rate limit|hit your limit|limit reached|limit resets|try again at/i;

function fromDb() {
  if (dbPath === "-") return null;
  try {
    const db = new DatabaseSync(dbPath, { readOnly: true });
    const row = db
      .prepare(
        "select payload_json from orchestration_v2_projection_turn_items " +
          "where thread_id = ? and type = 'error' order by updated_at desc limit 1",
      )
      .get(threadId);
    db.close();
    if (!row) return null;
    const failure = JSON.parse(row.payload_json).failure ?? null;
    if (!failure) return null;
    return { limited: failure.class === "usage_limit", resetAt: failure.resetAt ?? null };
  } catch {
    return null;
  }
}

function fromText(text) {
  // "resets in 2h 13m", "try again in 47 minutes"
  const rel = text.match(/\bin\s+((?:\d+\s*(?:d|days?|h|hrs?|hours?|m|mins?|minutes?)\s*)+)/i);
  if (rel) {
    let ms = 0;
    for (const [, n, unit] of rel[1].matchAll(/(\d+)\s*(d|h|m)/gi)) {
      ms += Number(n) * { d: 864e5, h: 36e5, m: 6e4 }[unit.toLowerCase()];
    }
    if (ms > 0) return new Date(since + ms).toISOString();
  }
  // "try again at 5:12 PM", "resets 5pm", "resets at 17:00" (server clock, UTC on Macserver)
  const abs = text.match(/\b(?:at|resets)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\b/i);
  if (abs) {
    let hour = Number(abs[1]);
    const minute = Number(abs[2] ?? 0);
    const ampm = abs[3]?.toLowerCase();
    if (ampm === "pm" && hour < 12) hour += 12;
    if (ampm === "am" && hour === 12) hour = 0;
    if (hour < 24 && minute < 60) {
      const d = new Date(since);
      d.setHours(hour, minute, 0, 0);
      if (d.getTime() <= since) d.setDate(d.getDate() + 1);
      return d.toISOString();
    }
  }
  return null;
}

const db = fromDb();
const limited = db ? db.limited : LIMIT_TEXT.test(errorText);
let resetAt = db?.resetAt ?? null;
let source = resetAt ? "db" : null;
if (!resetAt) {
  resetAt = fromText(errorText);
  source = resetAt ? "text" : null;
}
if (!resetAt) {
  resetAt = new Date(since + Number(fallbackHours) * 36e5).toISOString();
  source = "fallback";
}
console.log(JSON.stringify({ limited, resetAt, source }));
