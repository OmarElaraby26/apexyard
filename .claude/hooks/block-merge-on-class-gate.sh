#!/bin/bash
# P3. CLASS: CONTROL for managed repositories (AgDR-0104): it decides on structured state, the CI
# job results the forge reports for the PR head, judged by the BASE branch's policy data.
# PreToolUse merge gate, run by dispatch-bash.sh next to block-merge-on-red-ci.sh (#529, AgDR-0106).
#
# Why a separate script and not an edit of block-merge-on-red-ci.sh: that hook has more than twenty
# exit points. A second gate that shares the PR parser and fails closed adds the same protection
# with no change to the existing gate. The dispatcher runs it through run_merge_gate_hook.
#
# Blocks a merge unless every job the change class needs concluded success on the exact head.
# Never executes code from the reviewed repository. See _lib-ci-class-gate.sh.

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
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2

repo="" pr=""
while IFS='|' read -r kind r n; do
  [ "$kind" = pr-merge ] || continue
  repo=$r; pr=$n
  break
done < <(ci_events "$CMD" "$(ci_hook_cwd "$INPUT")")

if [ -z "$pr" ] || [ "$pr" = "?" ] || [ "$repo" = "?" ]; then
  if [ -r "$HOOK_DIR/_lib-extract-pr.sh" ]; then
    # shellcheck source=/dev/null
    . "$HOOK_DIR/_lib-extract-pr.sh"
    if declare -F is_merge_command >/dev/null 2>&1 && is_merge_command "$CMD"; then
      pr=$(extract_pr_number "$CMD" text-only 2>/dev/null) || pr=""
      repo=$(extract_explicit_repo_from_command "$CMD" 2>/dev/null) || repo=""
    fi
  fi
fi
# Not a merge, or no literal target: the other merge gates fail closed on that shape.
[[ "$pr" =~ ^[0-9]+$ ]] || exit 0
[ -n "$repo" ] && [ "$repo" != "?" ] || exit 0

ci_require_config

ci_class_gate_merge "$repo" "$pr"
case $? in
  0|3) exit 0 ;;
  *) exit 2 ;;
esac
