#!/bin/bash
# An absent .claude/ci-budget.json turns every CI guard hook into a no-op, so an adopter without the config
# is not guarded and unrelated commands are never blocked. A config that is present but not a JSON object
# fails closed: a guard with a broken config must not silently stop guarding (#529).
set -u
# Isolate from the live Claude Code session pin and cache.
# shellcheck source=_test-session-isolation.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/_test-session-isolation.sh"
# shellcheck source=_lib-ci-guard-test.sh
. "$(dirname "$0")/_lib-ci-guard-test.sh"
# RC and ERR carry each case result to expect() in the helper.
export RC=0 ERR=""
make_ci_sandbox
trap drop_ci_sandbox EXIT
CFG="$SB/.claude/ci-budget.json"
GOOD=$(cat "$CFG")
W="$SB/work"
mkdir -p "$W/.github/workflows"
echo old >"$W/.github/workflows/ci.yml"

SID=sess1
mkdir -p "$SB/.claude/session/active-reviewers/$SID"
: >"$SB/.claude/session/active-reviewers/$SID/OmarElaraby26__marketplace__7-rex"

edit_json() { jq -n --arg f "$1" --arg d "$W" '{tool_name:"Edit", tool_input:{file_path:$f, old_string:"old", new_string:"new"}, cwd:$d}'; }
agent_json() { jq -n --arg s "$SID" --arg p "Review $REPO#7" '{tool_name:"Agent", session_id:$s, tool_input:{subagent_type:"code-reviewer", prompt:$p}}'; }

# hook | payload (built lazily) | what valid config does (2 = blocks, 0 = passes)
cases=(
  "require-ci-approval.sh|gh run rerun 9 --repo $REPO|2"
  "require-draft-pr.sh|gh pr create --repo $REPO --title x --body b|2"
  "block-unreviewed-ready.sh|gh pr ready 4 --repo $REPO|2"
  "block-ci-budget.sh|git push origin feat/x|0"
  "limit-pr-pushes.sh|git push origin feat/x|0"
  "block-merge-on-class-gate.sh|gh pr merge 7 --repo $REPO --squash|2"
)
for c in "${cases[@]}"; do
  IFS='|' read -r hook cmd valid <<<"$c"
  printf '%s' "$GOOD" >"$CFG"
  # With a valid config the hook behaves as before. The fake gh has no routes, so a hook that needs the API blocks or warns.
  run "$hook" "$(bash_json "$cmd")"
  [ "$valid" = 2 ] && expect "$hook blocks with a valid config" 2 || { [ "$RC" = 0 ] || [ "$RC" = 2 ]; RC=$?; ERR=""; expect "$hook runs with a valid config" 0; }
  rm -f "$CFG"
  run "$hook" "$(bash_json "$cmd")"; expect "$hook is a no-op when the config is absent" 0
  [ -z "$ERR" ]; RC=$?; ERR="stderr: $ERR"; expect "$hook prints nothing when the config is absent" 0
  printf 'not json' >"$CFG"
  run "$hook" "$(bash_json "$cmd")"; expect "$hook fails closed on a malformed config" 2 "exists but cannot be read"
  printf '[1,2]' >"$CFG"
  run "$hook" "$(bash_json "$cmd")"; expect "$hook fails closed on a config that is not an object" 2 "exists but cannot be read"
  printf '' >"$CFG"
  run "$hook" "$(bash_json "$cmd")"; expect "$hook fails closed on an empty config" 2 "exists but cannot be read"
done

# R1 (Agent tool)
printf '%s' "$GOOD" >"$CFG"; rm -f "$CFG"
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 is a no-op when the config is absent" 0
printf 'not json' >"$CFG"
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 fails closed on a malformed config" 2 "exists but cannot be read"

# P2
rm -f "$CFG"
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 is a no-op when the config is absent" 0
run block-ci-policy-edits.sh "$(jq -n --arg f "$CFG" --arg d "$SB" '{tool_name:"Write", tool_input:{file_path:$f, content:"{}"}, cwd:$d}')"; expect "P2 lets the config be created when it is absent" 0
run block-ci-policy-edits.sh "$(bash_json "echo x > $W/.github/workflows/ci.yml")"; expect "P2 is a no-op for a Bash write when the config is absent" 0
printf 'not json' >"$CFG"
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 fails closed on a protected file when the config is malformed" 2 "exists but cannot be read"
run block-ci-policy-edits.sh "$(bash_json "echo x > $W/.github/workflows/ci.yml")"; expect "P2 fails closed on a Bash write when the config is malformed" 2 "exists but cannot be read"
run block-ci-policy-edits.sh "$(edit_json "$W/README.md")"; expect "P2 does not block unrelated edits when the config is malformed" 0
run block-ci-policy-edits.sh "$(bash_json "ls -la")"; expect "P2 does not block unrelated commands when the config is malformed" 0

# E3 post hook
rm -f "$CFG"
run limit-pr-pushes-post.sh "$(jq -n --arg d "$W" '{tool_name:"Bash", tool_input:{command:"git push origin feat/x"}, cwd:$d, tool_response:{stdout:"", stderr:"error: failed to push"}}')"; expect "the E3 post hook is a no-op when the config is absent" 0

# The dispatcher: unrelated commands pass with no config.
rm -f "$CFG"
for c in "git status" "echo hello" "gh pr view 3" "git push origin feat/x"; do
  run block-ci-policy-edits.sh "$(bash_json "$c")"; expect "no config: '$c' is not blocked by P2" 0
done

# ---- deleting a tracked config does not turn the guards off -------------------------------------------
# The hooks live in <ops root>/.claude/hooks, so the sandbox itself is the ops root: track the config there.
printf '%s' "$GOOD" >"$CFG"
git -C "$SB" init -q -b main . 2>/dev/null
git -C "$SB" add .claude/ci-budget.json
git -C "$SB" -c user.email=t@t -c user.name=t commit -q -m config
rm -f "$CFG"
for c in "${cases[@]}"; do
  IFS='|' read -r hook cmd _ <<<"$c"
  run "$hook" "$(bash_json "$cmd")"; expect "$hook blocks when git tracks the config and it is missing" 2 "tracked by git but missing"
done
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 blocks a protected edit when the tracked config is missing" 2 "tracked by git but missing"
run block-ci-policy-edits.sh "$(jq -n --arg f "$CFG" --arg d "$SB" '{tool_name:"Write", tool_input:{file_path:$f, content:"{}"}, cwd:$d}')"; expect "P2 lets the tracked config be restored" 0
run block-ci-policy-edits.sh "$(bash_json "git -C $SB rm -q --cached .claude/ci-budget.json")"; expect "unrelated git commands are not blocked by P2" 0
git -C "$SB" rm -q --cached .claude/ci-budget.json
git -C "$SB" -c user.email=t@t -c user.name=t commit -q -m untrack
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "an untracked absent config is a no-op again" 0

# ---- P2 without jq ----------------------------------------------------------------------------------
printf '%s' "$GOOD" >"$CFG"
NOJQ=$(mktemp -d)
for b in bash cat grep dirname env git sed tr cut head; do ln -sf "$(command -v $b)" "$NOJQ/$b" 2>/dev/null; done
ERR=$(PATH="$NOJQ" "$SB/.claude/hooks/block-ci-policy-edits.sh" <<<"$(edit_json "$W/.github/workflows/ci.yml")" 2>&1 >/dev/null); RC=$?
expect "P2 blocks an edit of a protected file when jq is missing" 2 "jq is missing"
ERR=$(PATH="$NOJQ" "$SB/.claude/hooks/block-ci-policy-edits.sh" <<<"$(edit_json "$CFG")" 2>&1 >/dev/null); RC=$?
expect "P2 blocks an edit of the guard config when jq is missing" 2 "jq is missing"
ERR=$(PATH="$NOJQ" "$SB/.claude/hooks/block-ci-policy-edits.sh" <<<"$(edit_json "$W/README.md")" 2>&1 >/dev/null); RC=$?
expect "P2 passes an unrelated edit when jq is missing" 0
rm -rf "$NOJQ"

finish
