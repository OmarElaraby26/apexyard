#!/bin/bash
# E2. CLASS: BACKSTOP for the command text, CONTROL for the state it reads (AgDR-0104).
# PreToolUse Bash hook. #529, AgDR-0106.
#
# Blocks marking a PR ready for review (gh pr ready without --undo, a GraphQL
# markPullRequestReadyForReview, a REST call that sets draft to false) in a managed repository
# unless the Rex approval marker for that PR holds the PR's live head SHA. A marker for an older
# SHA, or for another PR, does not count. Exception: a single-use /approve-ci-run
# ready-without-rex record bound to PR and head SHA. Config: enforce.ready_requires_rex.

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
case "$CMD" in *ready*|*Ready*|*draft*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-approval.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-review-markers.sh" || exit 2
CWD=$(ci_hook_cwd "$INPUT")

repo="" pr=""
while IFS='|' read -r kind r n; do
  [ "$kind" = pr-ready ] || continue
  repo=$r; pr=$n
  break
done < <(ci_events "$CMD" "$CWD")
[ -n "$repo" ] || exit 0

ci_require_config
[ "$(ci_cfg '.enforce.ready_requires_rex')" = true ] || exit 0
if [ "$repo" != "?" ] && ! ci_repo_managed "$repo"; then exit 0; fi
[ "$repo" != "?" ] || ci_block e2 "cannot tell which repository this ready call targets." "Pass --repo <owner/repo> so the Rex marker can be matched."

if [ "$pr" = "?" ] || [ -z "$pr" ]; then
  pr=$(cd "$CWD" 2>/dev/null && gh pr view --repo "$repo" --json number --jq .number 2>/dev/null) || pr=""
fi
[[ "$pr" =~ ^[0-9]+$ ]] || ci_block e2 "cannot tell which PR of $repo this ready call targets." "Name the PR number."

head=$(gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid 2>/dev/null) || head=""
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || ci_block e2 "cannot read the head SHA of $repo#$pr." "Retry once the forge answers."

marker=$(review_marker_path "$repo" "$pr" rex "$(ci_ops_root)")
if [ -f "$marker" ] && [ "$(head -n1 "$marker" | tr -d '[:space:]')" = "$head" ]; then exit 0; fi
if ci_approval_reserve ready-without-rex "$repo" "#$pr@$head"; then exit 0; fi
ci_block e2 "$repo#$pr is not approved by Rex at its current head ${head:0:12}. Mark it ready only after the approval." \
  "Exception: $(ci_approval_hint ready-without-rex "$repo" "#$pr@$head")"
