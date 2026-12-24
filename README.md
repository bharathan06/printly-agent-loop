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
| `bin/accounts.sh`, `lib/accounts.sh` | Claude accounts: which login runs an issue (see [Claude accounts](#claude-accounts)) |
| `accounts.example.json` | Shape of the machine-local account registry `accounts.json` (placeholders only) |
| `bin/recover.sh`, `lib/recovery.sh`, `lib/t3-failure.mjs` | Auto-recovery after infrastructure failures (see [Auto-recovery](#auto-recovery)) |
| `bin/check-merge-flags.sh` | Guard: every `gh pr merge` uses `--merge`, never squash |
| `bin/dev-token.sh` | Mints a local-only admin JWT for testing |
| `lib/common.sh` | Shared helpers (gh retries, board moves, attachments, effort labels) |
| `lib/t3-effort.mjs`, `lib/t3-limit.mjs` | Read T3's run records (actual effort, usage-limit reset time) |
| `lib/dev-env.sh` | Macserver workarounds (Node 24, no-AVX2 oxc wasm preload, Chromium libs) |
| `lib/fixture-stubs.sh`, `tests/` | Offline tests: `bash tests/run-fixtures.sh` (loop fixtures, plus `tests/test-accounts.sh`) |
| `prompts/` | Thread and triage prompt templates: bug fix, feature, spec gate |
| `types.json` | Per-issue-type settings (Bug, Feature): prompt, branch prefix, stale policy |
| `config.env` | Loop settings (repos, board, T3 command, effort levels, promotion) |
| `LOCAL_RUN.md` | How the threads run the API and web app locally |
| `setup/needs-sudo.sh` | Root-only machine setup (packages, gh, Playwright deps, no sleep, linger) |
| `macserver/` | Setup files that live outside this folder (see below) |

## Auto-recovery

An issue's thread that stops because of the machine or the network, not because of its work, is
resumed in **the same thread** (same model, effort and Claude account) by `bin/recover.sh`, which
`agentloop-recovery.timer` runs every 5 minutes and 3 minutes after boot. It is plain bash with no
model call, so it uses no tokens when there is nothing to recover.

| Why the thread stopped | What happens |
|---|---|
| DNS, Wi-Fi, timeout, connection dropped or refused, no route | Resumed; counts as a retry |
| Claude API 500, 502, 503, 504, 529, temporary 429 | Resumed; counts as a retry |
| Reboot, power cut, T3 Code crash (the run ended within 10 min before / 15 min after a boot or T3 start) | T3's "Continue threads after restarts" goes first (10 min after boot); if the thread is still stopped, resumed; counts as a retry |
| Claude usage limit | T3's "Resume after usage limits" resumes it. The issue stays In Progress with the reset time; the loop nudges the thread only if T3 hasn't 10 min after the reset. Not a retry |
| Failed tests or build, merge conflict, thin spec, missing label, owner action, sign-in or billing error, stopped by a person, anything unrecognised | Never resumed: Blocked as before |

The classification uses T3's structured failure (`failure.class`/`code` in its state DB, read by
`lib/t3-failure.mjs`); the message text is only a fallback, and when unsure nothing is resumed.

How a recovery runs:

1. The same lock as the poller (`state/run.lock`): only one of the two acts at a time.
2. The failure is recorded in `state/issues/<n>.json` (`.recovery`: reason, failed run, attempts),
   so it survives a reboot. The status comment says "🔁 Interrupted by an infrastructure failure
   (…): waiting for automatic recovery, attempt n of 3". The issue keeps the poller's single slot
   (`state/current.json` stays), so no other issue starts meanwhile.
3. Nothing is resumed until DNS, the Claude API and GitHub all answer (short timeouts). A long
   outage never uses up the retries.
4. Waits 5, 15, 30 min before attempts 1, 2, 3. Checks the thread is idle and still on the failed
   run (so T3 or a person hasn't resumed it), records the attempt, sets In Progress /
   `agent:in-progress` (no `agent:failed`), sends the resume message with `t3 thread send`,
   confirms a new run started, and notes "Auto-resumed after <reason>, attempt n of 3".
5. After the 3rd failed resume: Blocked + `agent:failed`, with the reason in the status comment.
   Nothing more until a human moves it.
6. 30 min of work after a resume without a new infrastructure error resets the count.
7. GitHub unreachable: board and comment changes are saved and applied on a later run.
8. A thread resumed by hand: the next check (≤ 5 min) puts the board back to In Progress, also when
   the issue had already gone Blocked.
9. Only the issue's own top-level thread is ever messaged (never a subagent's child thread, see
   T3 issue #62138).

Logs: `logs/<date>.log` lines tagged `[recover]` (only when something happens; "nothing to do"
goes to the journal: `journalctl --user -u agentloop-recovery`). Dry run (live reads, no changes):
`bin/recover.sh --dry-run`. Tests: `bash tests/test-recovery.sh`.

**Turn it off:** set `RECOVERY_ENABLED=0` in `config.env`. The timer then exits at once and the
poller sends infrastructure failures straight to Blocked, as before. To stop the timer as well:
`systemctl --user disable --now agentloop-recovery.timer`.

**Roll back:** `git revert <the recovery commit>` in this folder and push, then
`systemctl --user disable --now agentloop-recovery.timer`. Issue state files keep a harmless
`.recovery` key.

**Claude Code retries:** `macserver/systemd/t3code.service.d/claude-retry.conf` sets
`CLAUDE_CODE_RETRY_WATCHDOG=1` (max wait 30 min, usage-limit wait 1 min) for the Claude processes
T3 starts. In Claude Code 2.1.306 that only lengthens retries for HTTP 529 and 429; DNS and
connection errors (`EAI_AGAIN`, …) still stop after 10 tries (~4.5 min), and recovery covers them.
It takes effect after `systemctl --user daemon-reload && systemctl --user restart t3code.service`
(only while no thread is running).

## Claude accounts

An issue's `claude:<id>` label decides which Claude account (one Claude login) runs it, in both the
bug and the feature loop. No label: the default account. Everything else in the loop is unchanged.

- **Account**: one Claude login with its own config folder and T3 provider instance. `main` is the
  login in `~/.claude` (T3 instance `claudeAgent`); it is built in and `accounts.sh` never edits or
  removes its folder or instance. Every other account lives in `~/.claude-accounts/<id>` (mode 700)
  with T3 instance `claude_<id>`, whose `homePath` makes T3 start Claude with that
  `CLAUDE_CONFIG_DIR`.
- **Use**: what accounts are for. `development` (the loops) is *label* mode: any allowed account,
  picked by the issue's `claude:<id>` label, with a default for unlabelled issues. `rate-analysis`
  (future) is *fixed* mode: exactly one account, no labels. `model-hunt` (the app's model search) is
  *user* mode: each admin runs on their own account only, one account per admin. An account can
  serve several uses, e.g. `development` and `model-hunt`; they then share its usage limit.
- **Registry**: `accounts.json` in this folder, machine-local and gitignored (shape:
  `accounts.example.json`). No emails or secrets in it; a mapped admin has the sha256 of their
  Claude login email, so a wrong login is noticed. Validated on every read; written atomically
  under a lock, with a timestamped copy in `accounts-backups/`.

The poller asks `accounts.sh pick development` after the effort gate. A label that can't be used
(unknown, several, not allowed, disabled, signed out) starts nothing: `agent:failed`, Blocked, and
the status comment names the reason and the valid labels. A check that couldn't run (timeout, tool
error, broken registry) leaves the issue in Todo for the next run. The feature spec check runs on
the picked account, the account is recorded in `state/current.json`, the issue state and the
status comment's **Account** row, and after the start the poller checks T3's run record and the
live process's `CLAUDE_CONFIG_DIR` (a mismatch stops the thread and fails the issue). The account
never changes during an issue; a usage-limit pause resumes on the same account. Without
`accounts.json`, unlabelled issues run exactly as before and a `claude:*` label is refused.

### Commands

`bin/accounts.sh <command>` (`--json` where scripts read it; exit codes in the script's header):

| Command | What it does |
|---|---|
| `add <id> "<Display name>"` | Config folder, shared setup, T3 instance, registry entry; prints the `login` command. No use yet |
| `login <id>` | Interactive `claude auth login` for that account (a person at a terminal); then `check`. Rejects a login that is the same Claude account as another registered one |
| `check [<id>]` | Login state, plan, login end, T3 instance present and healthy; non-zero on problems, warns 10 days before a login ends |
| `list` | Id, name, enabled, uses, login state, login end |
| `allow <id> <use>` / `disallow <id> <use>` | Label-mode uses. For `development`, `allow` creates the `claude:<id>` label; `disallow` keeps it (old issues carry it) and `pick` refuses it |
| `set-default <id> <use>` | The account for unlabelled issues of a label-mode use |
| `assign <id> <use>` | The one account of a fixed-mode use (replaces the old one) |
| `map <id> <use> --user <admin id>` | User-mode uses: that admin runs on this account only. Asks for the admin's Claude login email and refuses if the account is signed in as anyone else, if the admin has another account, or if the account belongs to another admin |
| `unmap <use> --user <admin id>` | Takes the admin off; the account stays |
| `enable <id>` / `disable <id>` | Also switches its T3 instance on/off (not main's) |
| `remove <id>` | Archives its folder to `~/.claude-accounts/archive/` (never deleted), disables its T3 instance, drops it from the registry |
| `sync-setup <id>` | Re-shares `CLAUDE.md`, custom agents, hand-installed skills (links) and `settings.json` (copy without credential or endpoint variables). Never `skills/synced`, credentials, `.claude.json`, sessions, history or caches |
| `pick <use> [--label <l>]... [--user <admin id>] --json` | The only way a workflow gets an account: id, name, T3 instance, config folder, or a distinct refusal. Never falls back to another account |

`disable`, `disallow` and `remove` are refused while the account runs an issue or is a use's
default or fixed account, or is mapped to an admin (the message says what to change first); `login` is refused while it runs
an issue.

### Add an account and sign it in

```bash
cd /home/bharathan/projects/printly-admin/agent-loop
bin/accounts.sh add second "Second"     # folder, T3 instance (no T3 restart needed), registry
bin/accounts.sh login second            # in a terminal on Macserver: open the link in a private
                                        # browser window signed in to that account, paste the code
                                        # into the terminal (never into a chat)
bin/accounts.sh check second
bin/accounts.sh allow second development   # creates the claude:second label
```

Renew a login before it ends (`check` and the status comment warn 10 days ahead) with
`bin/accounts.sh login <id>`; for `main`, run plain `claude auth login`.

### Disable or remove an account

```bash
bin/accounts.sh set-default main development   # first, if it was the default
bin/accounts.sh disable second                 # pick refuses it; T3 instance off
bin/accounts.sh remove second                  # folder archived, never deleted
```

### Add the rate-analysis account later

```bash
cd /home/bharathan/projects/printly-admin/agent-loop
bin/accounts.sh add rates "Rates"
bin/accounts.sh login rates          # in a terminal on Macserver, as above
bin/accounts.sh check rates
bin/accounts.sh assign rates rate-analysis
bin/accounts.sh pick rate-analysis --json   # what the rate-analysis workflow will call
```

A fixed-mode account gets no GitHub label, and `pick development --label claude:rates` refuses it.

### Give an admin their own account for Model Hunt

The admin id is the one in the API's admins table, never an email. Steps 1 and 2 are only for a new
account; an account already used for development just needs step 3.

```bash
cd /home/bharathan/projects/printly-admin/agent-loop
bin/accounts.sh add vamshi "Vamshi"                        # 1
bin/accounts.sh login vamshi                               # 2: the admin signs in with their own account
bin/accounts.sh map vamshi model-hunt --user <admin id>    # 3: type the admin's Claude login email
bin/accounts.sh pick model-hunt --user <admin id> --json   # what a search will run
bin/accounts.sh allow vamshi development                   # optional: also for issues (claude:vamshi)
```

A search is refused, never moved to another account, when `pick` says: 17 the admin has no account,
14 signed out, 18 signed in as someone else, 13 disabled, 20 couldn't check (try again). `main` works
too: `map main model-hunt --user <admin id>`.

### Roll back

The loop code: `git revert <the accounts commits>` (or `git revert --no-edit <merge range>`) in this
folder and push; `accounts.json` can then stay, it is unused. To stop using a second account without
a code change: `bin/accounts.sh disallow <id> development` (or `disable <id>`).

## Macserver setup files

`macserver/` holds copies of the machine config the loop depends on. Refresh them with
`bash macserver/sync.sh` before committing.

| File | Installed at |
|---|---|
| `systemd/bugloop.service`, `systemd/bugloop.timer` | `~/.config/systemd/user/` (hourly poller) |
| `systemd/t3code.service` | `~/.config/systemd/user/` (T3 Code server) |
| `systemd/t3code.service.d/claude-retry.conf` | `~/.config/systemd/user/t3code.service.d/` (Claude Code retry watchdog) |
| `systemd/agentloop-recovery.service`, `.timer` | `~/.config/systemd/user/` (auto-recovery every 5 min) |
| `bin/t3` | `~/.local/bin/t3` (CLI pinned to the server's T3 version) |
| `bin/start-t3.sh` | `~/start-t3.sh` (manual T3 serve on the Tailscale IP) |
| `bashrc-snippet.sh` | Appended to `~/.bashrc` (PATH for non-interactive shells) |
| `skills/printly-admin-issue/SKILL.md` | Claude skill that writes issues for this loop |

Restore on a fresh machine: copy the units, then
`systemctl --user daemon-reload && systemctl --user enable --now t3code.service bugloop.timer agentloop-recovery.timer`,
run `sudo bash setup/needs-sudo.sh`, and `npm ci --prefix vendor`.

## Not in git

Runtime state (`state/`, `logs/`, `run/`, `tests/out/`), the account registry (`accounts.json`,
its lock and `accounts-backups/`), vendored third-party packages
(`vendor/node_modules/`, `vendor/chromium-libs/`) and the pre-git `*.bak-*` copies stay on disk
only. No secrets live in this repo: GitHub auth is `gh`'s own login, and app secrets stay in each
app repo's gitignored `configs/local.env`.
