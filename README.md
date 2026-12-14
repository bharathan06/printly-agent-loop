# printly-agent-loop

The autonomous issue-to-PR loop that runs on Macserver (an always-on Ubuntu box) for the
Printly Admin project. Every hour a systemd timer polls a GitHub Project board, picks one Bug or
Feature issue in **Todo**, and starts a Claude Code thread in [T3 Code](https://t3.codes) to fix
or build it, open PRs into `develop`, and promote them to `main` once CI is green.

## Layout

| Path | What |
|---|---|
| `bin/poll-bugs.sh` | Hourly entry point: picks the next Todo issue (FIFO), starts or tracks its T3 thread |
| `bin/agentctl.sh` | Commands the threads call: status, complete, fail, handoff (owner-action tasks), promote |
| `bin/check-merge-flags.sh` | Guard: every `gh pr merge` uses `--merge`, never squash |
| `bin/dev-token.sh` | Mints a local-only admin JWT for testing |
| `lib/common.sh` | Shared helpers (gh retries, board moves, attachments, effort labels) |
| `lib/t3-effort.mjs`, `lib/t3-limit.mjs` | Read T3's run records (actual effort, usage-limit reset time) |
| `lib/dev-env.sh` | Macserver workarounds (Node 24, no-AVX2 oxc wasm preload, Chromium libs) |
| `lib/fixture-stubs.sh`, `tests/` | Offline dry-run fixtures: `bash tests/run-fixtures.sh` |
| `prompts/` | Thread and triage prompt templates: bug fix, feature, spec gate |
| `types.json` | Per-issue-type settings (Bug, Feature): prompt, branch prefix, stale policy |
| `config.env` | Loop settings (repos, board, T3 command, effort levels, promotion) |
| `LOCAL_RUN.md` | How the threads run the API and web app locally |
| `setup/needs-sudo.sh` | Root-only machine setup (packages, gh, Playwright deps, no sleep, linger) |
| `macserver/` | Setup files that live outside this folder (see below) |

## Macserver setup files

`macserver/` holds copies of the machine config the loop depends on. Refresh them with
`bash macserver/sync.sh` before committing.

| File | Installed at |
|---|---|
| `systemd/bugloop.service`, `systemd/bugloop.timer` | `~/.config/systemd/user/` (hourly poller) |
| `systemd/t3code.service` | `~/.config/systemd/user/` (T3 Code server) |
| `bin/t3` | `~/.local/bin/t3` (CLI pinned to the server's T3 version) |
| `bin/start-t3.sh` | `~/start-t3.sh` (manual T3 serve on the Tailscale IP) |
| `bashrc-snippet.sh` | Appended to `~/.bashrc` (PATH for non-interactive shells) |
| `skills/printly-admin-issue/SKILL.md` | Claude skill that writes issues for this loop |

Restore on a fresh machine: copy the units, then
`systemctl --user daemon-reload && systemctl --user enable --now t3code.service bugloop.timer`,
run `sudo bash setup/needs-sudo.sh`, and `npm ci --prefix vendor`.

## Not in git

Runtime state (`state/`, `logs/`, `run/`, `tests/out/`), vendored third-party packages
(`vendor/node_modules/`, `vendor/chromium-libs/`) and the pre-git `*.bak-*` copies stay on disk
only. No secrets live in this repo: GitHub auth is `gh`'s own login, and app secrets stay in each
app repo's gitignored `configs/local.env`.
