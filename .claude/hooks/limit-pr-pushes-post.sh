#!/bin/bash
# E3 companion. PostToolUse hook on Bash. #529, AgDR-0106.
# A failed push must not consume the review round. limit-pr-pushes.sh recorded the consumption
# before the push ran, with the previous value. When the harness reports a non-zero exit status, restore it.
# It also ends workflow-change records when a PR merges or a branch is deleted.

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
case "$CMD" in *push*|*merge*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 0
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 0
[ -e "$(ci_config_path)" ] || exit 0
CWD=$(ci_hook_cwd "$INPUT")
# The exit status the harness reports for the command. Never the command's own output: a command can print
# "error:" after a push that worked and so get its review round back.
STATUS=$(printf '%s' "$INPUT" | jq -r '.tool_response | if type == "object" then (.exit_code // .exitCode // .returncode // empty) else empty end' 2>/dev/null)
STATE="$(ci_ops_root)/.claude/session/ci-push-state.json"

failed=0
case "$STATUS" in ''|0) ;; *[!0-9]*) ;; *) failed=1 ;; esac

while IFS='|' read -r kind repo arg; do
  ci_repo_managed "$repo" 2>/dev/null || continue
  case "$kind" in
    push)
      [ -r "$STATE" ] || continue
      pr=$(gh pr list --repo "$repo" --head "$arg" --state open --json number --jq '.[0].number // empty' 2>/dev/null) || continue
      [[ "$pr" =~ ^[0-9]+$ ]] || continue
      key="$repo#$pr"
      [ "$(jq -r --arg k "$key" '.[$k].pending // false' "$STATE")" = true ] || continue
      prev=$(jq -r --arg k "$key" '.[$k].previous // empty' "$STATE")
      if [ "$failed" = 1 ]; then
        # The push failed: give the round back.
        jq --arg k "$key" --arg p "$prev" 'if $p == "" then del(.[$k]) else .[$k] = {consumed_verdict_sha: $p} end' "$STATE" >"$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
      else
        jq --arg k "$key" '.[$k] |= {consumed_verdict_sha: .consumed_verdict_sha}' "$STATE" >"$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
      fi ;;
    pr-merge)
      [ "$failed" = 0 ] || continue
      branch=$(gh pr view "$arg" --repo "$repo" --json headRefName --jq .headRefName 2>/dev/null) || continue
      ci_approval_release_branch "$repo" "$branch" ;;
  esac
done < <(ci_events "$CMD" "$CWD")
exit 0
