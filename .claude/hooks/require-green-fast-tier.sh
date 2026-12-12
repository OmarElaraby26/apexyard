#!/bin/bash
# R1. CLASS: BACKSTOP (AgDR-0104). PreToolUse hook on the Agent tool (also Task, the older name).
# #529, AgDR-0106 (design M9).
#
# Rex must not spend a review on a head whose fast CI tier is red, pending or missing. Refuses to
# spawn a review agent unless every fast-tier job the PR's class needs concluded success on the
# exact head SHA. Pending, failed, cancelled, skipped and missing all refuse.
#
# The PR comes from the session's active-reviewer marker (written by /code-review). The spawn
# prompt must carry one qualified reference owner/repo#N that matches the marker. The head SHA comes
# from the API, never from the prompt. Registered repositories only, no repository code runs.
# Exception: a single-use /approve-ci-run review-without-ci record bound to PR and head SHA.
# A refused spawn removes the marker it matched, so a stale marker cannot hide later warnings.
# The only cost of a bypass (another agent type, a hand review) is one review.

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
# No config file, no guard: skip at once, before any parsing (cheap on every Bash call). A config that git
# tracks but the working tree lacks counts as broken, not absent: deleting it must not turn the guards off.
[ -e "$HOOK_DIR/../ci-budget.json" ] \
  || git -C "$HOOK_DIR/../.." ls-files --error-unmatch .claude/ci-budget.json >/dev/null 2>&1 \
  || exit 0
INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0
case "$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)" in Agent|Task) ;; *) exit 0 ;; esac
TYPE=$(printf '%s' "$INPUT" | jq -r '.tool_input.subagent_type // empty' 2>/dev/null)
[ -n "$TYPE" ] || exit 0

# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-review-markers.sh" || exit 2

# Exit before any API call when the type is not a gated review agent.
agents=$(ci_cfg '.review_gate.agents[]?' 2>/dev/null)
gated=0
if [ -n "$agents" ]; then
  while IFS= read -r a; do [ "$a" = "$TYPE" ] && gated=1; done <<<"$agents"
else
  review_agent_slug_match "$TYPE" && gated=1
fi
[ "$gated" = 1 ] || exit 0
ci_require_config

OPS=$(ci_ops_root)
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
PROMPT=$(printf '%s' "$INPUT" | jq -r '.tool_input.prompt // empty' 2>/dev/null)
refs=$(printf '%s\n' "$PROMPT" | grep -oE '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+' | sort -u)
markers=$(active_reviewer_marker_files "$OPS" "${SID:-${CLAUDE_CODE_SESSION_ID:-}}" | grep -E -- '-rex$' || true)

# marker file -> owner/repo#PR
marker_key() {
  local b
  b=$(basename "$1"); b=${b%-rex}
  printf '%s#%s' "$(printf '%s' "${b%__*}" | sed 's#__#/#')" "${b##*__}"
}

# Only managed repositories are gated. When neither a marker nor a prompt reference names one, a
# review of any other repository (this ops fork included) is never blocked.
managed_any=0
while IFS= read -r m; do
  [ -n "$m" ] || continue
  k=$(marker_key "$m"); ci_repo_managed "${k%#*}" && managed_any=1
done <<<"$markers"
while IFS= read -r r; do
  [ -n "$r" ] || continue
  ci_repo_managed "${r%#*}" && managed_any=1
done <<<"$refs"
[ "$managed_any" = 1 ] || exit 0

# The marker the prompt names. A session may hold several (concurrent or stale reviews): the prompt
# reference picks one, and any other reference in the prompt (a ticket, say) is ignored.
mfile=""; nmatch=0
while IFS= read -r m; do
  [ -n "$m" ] || continue
  k=$(marker_key "$m")
  if printf '%s\n' "$refs" | grep -qxF -- "$k"; then mfile=$m; nmatch=$((nmatch + 1)); fi
done <<<"$markers"
if [ "$nmatch" -ne 1 ]; then
  ci_block r1 "a Rex spawn for a managed repository must name exactly one PR that has an active rex review marker in this session (matched $nmatch; prompt references: ${refs:-none})." \
    "Start the review with /code-review so it writes the marker, and qualify the PR in the prompt as owner/repo#N."
fi
key=$(marker_key "$mfile")
repo=${key%#*}
pr=${key##*#}
[[ "$pr" =~ ^[0-9]+$ ]] || { rm -f "$mfile"; ci_block r1 "the active reviewer marker for $key has no PR number." "Rewrite it with /code-review."; }
ci_repo_managed "$repo" || exit 0

head=$(gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid 2>/dev/null) || head=""
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || { rm -f "$mfile"; ci_block r1 "cannot read the head SHA of $repo#$pr." "Retry once the forge answers."; }

state=$(ci_fast_tier_state "$repo" "$pr" "$head")
verdict=$(printf '%s\n' "$state" | sed -n 1p)
case "$verdict" in
  green|noop) exit 0 ;;
esac
if ci_approval_reserve review-without-ci "$repo" "#$pr@$head"; then exit 0; fi
rm -f "$mfile"
detail=$(printf '%s\n' "$state" | sed 1d | grep -v '=success$' | tr '\n' ' ')
ci_block r1 "the fast CI tier of $repo#$pr at ${head:0:12} is $verdict. Rex reviews only a green head. ${detail}" \
  "Wait for the fast tier (/code-review runs a Monitor on it) or return the PR to the author. While CI is down: $(ci_approval_hint review-without-ci "$repo" "#$pr@$head")"
