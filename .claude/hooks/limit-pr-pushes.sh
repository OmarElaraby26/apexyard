#!/bin/bash
# E3, simplest form. CLASS: BACKSTOP (AgDR-0104). PreToolUse Bash hook. #529, AgDR-0106.
#
# After the first Rex verdict on a PR, one push per review round. Before any verdict there is no
# limit (the local pre-push hook of #486 applies). Rex writes a review body file for every verdict
# (review_body_path, rex role). Its "Reviewed commit" footer SHA is the verdict SHA. State in
# .claude/session/ci-push-state.json maps repo#PR to consumed_verdict_sha.
#
#   no Rex body file for the PR            allow
#   verdict SHA differs from consumed      allow, and record it as consumed
#   verdict SHA equals consumed            block, unless the head has a fast-tier job that concluded
#                                          failure (allow, round not consumed), or a push-extra-round
#                                          record for #PR exists
#
# cancelled is not failure, so a self-issued run cancel gives no extra push. A push that did not land
# (rejected by the local pre-push hook or by the remote) gives the round back: the next call sees that the
# PR head did not move since the round was recorded. Config: enforce.one_push_per_round.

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
case "$CMD" in *push*) ;; *) exit 0 ;; esac

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-review-markers.sh" || exit 2
ci_require_config
CWD=$(ci_hook_cwd "$INPUT")

events=()
while IFS='|' read -r kind repo branch; do
  [ "$kind" = push ] || continue
  [ "$repo" != "?" ] && [ "$branch" != "?" ] || continue
  ci_repo_managed "$repo" || continue
  events+=("$repo|$branch")
done < <(ci_events "$CMD" "$CWD")
[ "${#events[@]}" -gt 0 ] || exit 0
[ "$(ci_cfg '.enforce.one_push_per_round')" = true ] || exit 0

STATE="$(ci_ops_root)/.claude/session/ci-push-state.json"

for ev in "${events[@]}"; do
  IFS='|' read -r repo branch <<<"$ev"
  pr=$(gh pr list --repo "$repo" --head "$branch" --state open --json number --jq '.[0].number // empty' 2>/dev/null) || pr=""
  [[ "$pr" =~ ^[0-9]+$ ]] || continue
  body=$(review_body_path "$repo" "$pr" rex "$(ci_ops_root)")
  [ -f "$body" ] || continue
  vsha=$(grep -F "Reviewed commit" "$body" | grep -oE '[0-9a-f]{40}' | head -1)
  [[ "$vsha" =~ ^[0-9a-f]{40}$ ]] || continue
  key="$repo#$pr"
  head=$(gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid 2>/dev/null) || head=""
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || head=""
  consumed=$(jq -r --arg k "$key" '.[$k].consumed_verdict_sha // empty' "$STATE" 2>/dev/null)

  # A round recorded by an earlier push of this PR is settled by what the forge shows now, never by an exit
  # code: Claude Code runs PostToolUse only after a tool call succeeds and PostToolUseFailure after it fails
  # (https://code.claude.com/docs/en/hooks), so a push that the local pre-push hook or the remote rejected
  # would never reach a PostToolUse hook. If the PR head is still the head that was seen before that push,
  # the push did not land and the round comes back. If the head moved, the push landed and the round stays spent.
  if [ "$(jq -r --arg k "$key" '.[$k].pending // false' "$STATE" 2>/dev/null)" = true ]; then
    before=$(jq -r --arg k "$key" '.[$k].head_before // empty' "$STATE")
    if [ -n "$head" ] && [ -n "$before" ]; then
      if [ "$head" = "$before" ]; then
        prev=$(jq -r --arg k "$key" '.[$k].previous // empty' "$STATE")
        jq --arg k "$key" --arg p "$prev" 'if $p == "" then del(.[$k]) else .[$k] = {consumed_verdict_sha: $p} end' "$STATE" >"$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
        consumed=$prev
      else
        jq --arg k "$key" '.[$k] |= {consumed_verdict_sha: .consumed_verdict_sha}' "$STATE" >"$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
      fi
    fi
  fi

  if [ "$consumed" != "$vsha" ]; then
    mkdir -p "$(dirname "$STATE")" 2>/dev/null
    cur=$(cat "$STATE" 2>/dev/null); [ -n "$cur" ] || cur='{}'
    printf '%s' "$cur" | jq --arg k "$key" --arg s "$vsha" --arg p "$consumed" --arg h "$head" \
      '.[$k] = {consumed_verdict_sha: $s, previous: $p, head_before: $h, pending: true}' >"$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE"
    continue
  fi
  # The round is spent. A red fast tier on the head allows a fix push without consuming anything.
  if [ -n "$head" ]; then
    if ci_fast_tier_state "$repo" "$pr" "$head" | sed 1d | grep -qE '=(failure|timed_out)$'; then continue; fi
  fi
  if ci_approval_reserve push-extra-round "$repo" "#$pr"; then continue; fi
  ci_block e3 "$key already had its one push after the Rex verdict on ${vsha:0:12}. A new verdict must exist before the next push." \
    "A red fast-tier job on the head would allow a fix push. Otherwise: $(ci_approval_hint push-extra-round "$repo" "#$pr")"
done
exit 0
