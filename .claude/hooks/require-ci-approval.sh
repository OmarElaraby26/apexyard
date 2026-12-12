#!/bin/bash
# E4. CLASS: BACKSTOP (AgDR-0104). PreToolUse Bash hook. #529, AgDR-0106.
#
# The sole owner of three CI-spending actions: a push to a throwaway branch (config
# approval_required.throwaway_branch_globs), a workflow dispatch, and every re-run. Each needs a
# valid /approve-ci-run record at any usage. The record is reserved before the action runs, so one
# approval buys one action. The hook never reads usage. No environment variable or inline
# assignment is an exception.
#
# Applies only to repositories listed in .claude/ci-budget.json "repos". When the repository
# cannot be resolved ('?') the action counts as managed: a missing approval costs one menu answer.
# A command that holds more than one such action is blocked.

set -o pipefail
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
# Cheap prefilter: no CI-relevant word, no work.
case "$CMD" in *git*|*gh*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-approval.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2
ci_require_config

CWD=$(ci_hook_cwd "$INPUT")
GLOBS=$(ci_cfg '.approval_required.throwaway_branch_globs[]?' 2>/dev/null)

need=()
while IFS='|' read -r kind repo arg; do
  [ -n "$kind" ] || continue
  if [ "$repo" != "?" ] && ! ci_repo_managed "$repo"; then continue; fi
  case "$kind" in
    rerun) need+=("rerun|$repo|$arg") ;;
    dispatch) need+=("dispatch|$repo|$arg") ;;
    push)
      hit=0
      while IFS= read -r g; do
        [ -n "$g" ] || continue
        if ci_glob_match "$g" "$arg"; then hit=1; break; fi
      done <<<"$GLOBS"
      [ "$hit" = 1 ] && need+=("push-throwaway|$repo|$arg") ;;
  esac
done < <(ci_events "$CMD" "$CWD")

[ "${#need[@]}" -gt 0 ] || exit 0
if [ "${#need[@]}" -gt 1 ]; then
  ci_block e4 "this command holds ${#need[@]} CI actions that each need an approval." "Run them one at a time, each with its own /approve-ci-run record."
fi

IFS='|' read -r action repo scope <<<"${need[0]}"
case "$scope" in *'$'*|*'`'*) scope="?" ;; esac
if [ "$scope" = "?" ] || [ -z "$scope" ]; then
  ci_block e4 "cannot tell the target of this $action (run id, workflow or branch is not a literal)." "Use a literal value so the approval can be matched. $(ci_approval_hint "$action" "$repo" "<scope>")"
fi
if ci_approval_reserve "$action" "$repo" "$scope"; then
  exit 0
fi
ci_block e4 "$action of $scope in $repo needs an operator approval record." "$(ci_approval_hint "$action" "$repo" "$scope")"
