#!/bin/bash
# E1. CLASS: BACKSTOP (AgDR-0104). PreToolUse Bash hook. #529, AgDR-0106.
#
# PRs open as drafts. Blocks a PR create that is not a draft, in a managed repository: the gh
# pr create command without --draft or -d, a REST POST to .../pulls without draft=true, and a
# GraphQL createPullRequest without isDraft: true. Exception: a single-use /approve-ci-run
# create-non-draft record for the branch. Config: enforce.draft_pr.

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
case "$CMD" in *pr*create*|*api*|*graphql*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-approval.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2
CWD=$(ci_hook_cwd "$INPUT")

hit=""
while IFS='|' read -r kind repo draft; do
  [ "$kind" = pr-create ] || continue
  [ "$draft" = 0 ] || continue
  hit="$repo"
  break
done < <(ci_events "$CMD" "$CWD")
[ -n "$hit" ] || exit 0

ci_require_config
[ "$(ci_cfg '.enforce.draft_pr')" = true ] || exit 0
if [ "$hit" != "?" ] && ! ci_repo_managed "$hit"; then exit 0; fi

# The branch the PR is opened from: --head, otherwise the current branch of the working directory.
branch=$(printf '%s' "$CMD" | sed -nE 's/.*--head[= ]+["'"'"']?([A-Za-z0-9._\/-]+).*/\1/p' | head -1)
[ -n "$branch" ] || branch=$(git -C "$CWD" rev-parse --abbrev-ref HEAD 2>/dev/null)
[ -n "$branch" ] || branch="?"
if [ "$branch" != "?" ] && ci_approval_reserve create-non-draft "$hit" "$branch"; then exit 0; fi
ci_block e1 "open PRs as drafts (config enforce.draft_pr). A draft runs the fast CI tier only." \
  "Add --draft (or -d). Mark it ready after Rex approves. Exception: $(ci_approval_hint create-non-draft "$hit" "$branch")"
