---
name: "printly-admin-issue"
description: "Use when the user says \"printly admin bug fix\" or \"printly admin feature\": write a paste-ready GitHub issue for the autonomous Printly Admin issue-to-PR loop."
---

# Printly Admin issue writer

The output goes into a GitHub issue in `printly-admin-web` (issues are raised only there, even for API fixes). An autonomous loop on Macserver (Ubuntu, systemd timer, hourly) picks issues of type Bug or Feature whose board Status is Todo, one at a time, and a T3 Code agent (Opus 5.5) fixes or builds them across `printly-admin-web` (Vite + React + TS PWA) and `printly-admin-api` (Go, Neon Postgres), merging to `develop`. The agent has the repos but NO chat history, so the issue must stand on its own. It rejects thin feature specs.

If the Printly Tech project docs are available, read `printly-admin/ISSUE-PLAYBOOK.md` and `decisions/ADMIN-APP.md` for the latest version and the locked decisions.

## Rules
- Do NOT clone or read the repos. The loop agent investigates the code.
- Never invent repro steps, error text, order IDs or evidence. Unknown essentials become `<fill: ...>`.
- Ask before drafting only when essentials are missing, all in one message with a suggested default for each.
- One problem per issue. A big feature becomes several standalone issues with "Depends on" and an order.
- No secrets, tokens, customer phone numbers or addresses. Use order IDs (PR-xxxx).
- Output: title line, issue type, the body in ONE markdown code block, then: create in printly-admin-web → set type and add to the Printly Admin board in Backlog → move to Todo when ready.

## Bug ("printly admin bug fix")
Title: `[Bug] <screen or area>: <what goes wrong>`

Body sections, in order:
- **Summary**: 1–2 sentences.
- **Where**: surface (PWA on phone / desktop browser / API / unsure), screen or flow, endpoint if known, production or local, device/browser, date and time IST, which admin.
- **Steps to reproduce**: numbered, starting from a concrete state.
- **Expected** and **Actual**: exact error text, toast, HTTP status or wrong value.
- **Frequency**: always / sometimes (~N in 10) / once.
- **Evidence**: order IDs, screenshot or recording, redacted request/response.
- **Suspected area (optional)**: web / api / both / unknown, marked as a guess.
- **Acceptance criteria** (checkboxes): repro no longer happens; related behaviour that must still hold; a regression test covers it; verified locally end to end (headless browser for UI, curl for API).
- **Must not change**: only the locked decisions near this area.
- **Out of scope**.
- **Notes for the agent**: fix the root cause, not the symptom; if something only the owner can do is needed (env var, OAuth, Render / Neon / cron-job.org / Google Cloud setting), ship the code part and open an owner-action Task.

## Feature ("printly admin feature")
Title: `[Feature] <area>: <capability>`. No fixed template, but super detailed: a developer with both repos and zero chat history must be able to build it without a single question. Ask one round of questions on anything undecided first. Cover:
- goal and why; the admin's current workaround
- user flow per screen, step by step
- UI: every new or changed element, placement on the locked mobile design, exact copy, loading / empty / error / disabled / success states
- data: tables, columns, types, defaults, constraints, migration of existing rows; money in whole rupees; dates in IST
- API: method, path, request, response, status codes, errors, auth, validation, Swagger
- business rules with worked examples
- edge cases: empty input, max lengths, case/space-insensitive duplicates, concurrent admins and the edit lock, sleeping server, network failure mid-save
- external services: calls, limits, failure behaviour, keys needed
- locked decisions touched: "unchanged" or an explicit override
- acceptance criteria as checkboxes; test plan (unit, API against local Postgres, headless-browser flows, edge cases)
- out of scope; owner actions expected; split and order if several issues