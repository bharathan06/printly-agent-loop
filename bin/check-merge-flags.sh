#!/usr/bin/env bash
# check-merge-flags.sh: fails when the loop could merge any way other than a merge commit.
# Scans bin/, lib/ and prompts/ (skipping .bak-* backups): every `gh pr merge` must pass --merge,
# and --squash / --rebase must not appear at all, except in the policy line that forbids them.
set -uo pipefail

LOOP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
POLICY='Never use --squash or --rebase'
status=0

mapfile -t files < <(find "$LOOP/bin" "$LOOP/lib" "$LOOP/prompts" -type f ! -name '*.bak-*' ! -name 'check-merge-flags.sh')

while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  echo "FAIL: gh pr merge without --merge: $hit"
  status=1
done < <(grep -nH 'gh pr merge' "${files[@]}" | grep -v -- '--merge')

while IFS= read -r hit; do
  [[ -z "$hit" ]] && continue
  echo "FAIL: --squash/--rebase found: $hit"
  status=1
done < <(grep -nHE -- '--squash|--rebase' "${files[@]}" | grep -vF -- "$POLICY")

((status == 0)) && echo "OK: every gh pr merge uses --merge; no --squash or --rebase."
exit $status
