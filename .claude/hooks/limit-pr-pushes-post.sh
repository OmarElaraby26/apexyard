#!/bin/bash
# PostToolUse hook on Bash. #529, AgDR-0106.
# Ends the workflow-change approval records of a branch when its PR has merged. Claude Code runs PostToolUse
# only after a tool call succeeds (https://code.claude.com/docs/en/hooks), so a merge that failed never
# reaches this hook. The review-round bookkeeping of E3 does not live here: a push that did not land is
# detected by limit-pr-pushes.sh from the PR head, because a failed push never reaches PostToolUse.

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
# No config file, no guard: skip at once, before any parsing (cheap on every Bash call). A config that git
# tracks but the working tree lacks counts as broken, not absent: deleting it must not turn the guards off.
[ -e "$HOOK_DIR/../ci-budget.json" ] \
  || git -C "$HOOK_DIR/../.." ls-files --error-unmatch .claude/ci-budget.json >/dev/null 2>&1 \
  || exit 0
INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0
CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
[ -n "$CMD" ] || exit 0
case "$CMD" in *merge*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 0
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 0
[ -e "$(ci_config_path)" ] || exit 0
CWD=$(ci_hook_cwd "$INPUT")

while IFS='|' read -r kind repo arg; do
  [ "$kind" = pr-merge ] || continue
  ci_repo_managed "$repo" 2>/dev/null || continue
  branch=$(gh pr view "$arg" --repo "$repo" --json headRefName --jq .headRefName 2>/dev/null) || continue
  ci_approval_release_branch "$repo" "$branch"
done < <(ci_events "$CMD" "$CWD")
exit 0
