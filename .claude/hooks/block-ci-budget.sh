#!/bin/bash
# M4 budget guard. CLASS: BACKSTOP (AgDR-0104). PreToolUse Bash hook. #529, AgDR-0106.
#
# Gates the ROUTINE actions that spend CI minutes by usage: a git push to a normal branch, gh pr
# create, ready, reopen and merge. At or above warn_pct it prints a warning with the reading. At or
# above block_pct it blocks, unless a single-use /approve-ci-run push-over-budget record names the
# branch (a push) or #<PR> (a PR action). Re-runs, dispatches and throwaway pushes belong to E4
# (require-ci-approval.sh), which never reads usage. Unknown usage (source error and no fresh cache)
# warns and lets routine actions through: the provider's own limit is the hard stop.
# It covers Claude Code Bash commands only. No environment variable is an exception.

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
case "$CMD" in *git*|*gh*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-usage.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2
ci_require_config
CWD=$(ci_hook_cwd "$INPUT")
GLOBS=$(ci_cfg '.approval_required.throwaway_branch_globs[]?' 2>/dev/null)

events=()
while IFS='|' read -r kind repo arg; do
  [ -n "$kind" ] || continue
  [ "$repo" != "?" ] || continue
  ci_repo_managed "$repo" || continue
  case "$kind" in
    push)
      skip=0
      while IFS= read -r g; do [ -n "$g" ] && ci_glob_match "$g" "$arg" && skip=1; done <<<"$GLOBS"
      [ "$skip" = 1 ] || events+=("push|$repo|$arg") ;;
    pr-create) events+=("pr-create|$repo|#new") ;;
    pr-ready|pr-reopen|pr-merge) events+=("$kind|$repo|#$arg") ;;
  esac
done < <(ci_events "$CMD" "$CWD")
[ "${#events[@]}" -gt 0 ] || exit 0

ci_require_config

IFS='|' read -r kind repo scope <<<"${events[0]}"
budget=$(ci_cfg '.budget_minutes'); warn=$(ci_cfg '.warn_pct'); blockpct=$(ci_cfg '.block_pct')
if ! [[ "$budget" =~ ^[0-9]+$ ]] || ! [[ "$warn" =~ ^[0-9]+$ ]] || ! [[ "$blockpct" =~ ^[0-9]+$ ]] || [ "$budget" -eq 0 ]; then
  ci_block budget "the CI guard config has an invalid budget_minutes, warn_pct or block_pct." "Fix .claude/ci-budget.json (a budget-change approval is needed to edit it)."
fi

if ! ci_usage_minutes "$repo" >/dev/null; then
  echo "WARN: CI usage for $repo is unknown (source error, no fresh reading). Routine actions continue. The provider limit is the hard stop." >&2
  exit 0
fi
used=$CI_USAGE_VALUE
pct=$(awk -v u="$used" -v b="$budget" 'BEGIN { printf "%.1f", u * 100 / b }')
over_block=$(awk -v u="$used" -v b="$budget" -v t="$blockpct" 'BEGIN { print (u * 100 / b >= t) ? 1 : 0 }')
over_warn=$(awk -v u="$used" -v b="$budget" -v t="$warn" 'BEGIN { print (u * 100 / b >= t) ? 1 : 0 }')
note=${CI_USAGE_NOTE:+" ($CI_USAGE_NOTE)"}

if [ "$over_block" = 1 ]; then
  if ci_approval_reserve push-over-budget "$repo" "$scope"; then
    echo "WARN: CI usage is ${pct}% of the ${budget} minute budget. Spending an approved push-over-budget record for $scope.$note" >&2
    exit 0
  fi
  ci_block budget "CI usage for $repo is ${used} of ${budget} minutes (${pct}%), at or above the ${blockpct}% block line.${note}" \
    "Routine CI-spending actions stop here. $(ci_approval_hint push-over-budget "$repo" "$scope")"
fi
if [ "$over_warn" = 1 ]; then
  echo "WARN: CI usage for $repo is ${used} of ${budget} minutes (${pct}%), at or above the ${warn}% warning line.${note}" >&2
fi
exit 0
