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
| `bin/t3` | `~/.local/bin/t3` (CLI pinned to the server's T3 version) |
| `bin/start-t3.sh` | `~/start-t3.sh` (manual T3 serve on the Tailscale IP) |
| `bashrc-snippet.sh` | Appended to `~/.bashrc` (PATH for non-interactive shells) |
| `skills/printly-admin-issue/SKILL.md` | Claude skill that writes issues for this loop |

Restore on a fresh machine: copy the units, then
`systemctl --user daemon-reload && systemctl --user enable --now t3code.service bugloop.timer`,
run `sudo bash setup/needs-sudo.sh`, and `npm ci --prefix vendor`.

## Not in git

Runtime state (`state/`, `logs/`, `run/`, `tests/out/`), the account registry (`accounts.json`,
its lock and `accounts-backups/`), vendored third-party packages
(`vendor/node_modules/`, `vendor/chromium-libs/`) and the pre-git `*.bak-*` copies stay on disk
only. No secrets live in this repo: GitHub auth is `gh`'s own login, and app secrets stay in each
app repo's gitignored `configs/local.env`.
