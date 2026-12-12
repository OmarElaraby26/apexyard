#!/bin/bash
# Tests for P2, block-ci-policy-edits.sh (#529).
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
OPSREPO="OmarElaraby26/apexyard"
( cd "$SB" && git init -q -b main . && git remote add origin "https://github.com/$OPSREPO.git" )
W="$SB/work"
mkdir -p "$W/.github/workflows" "$W/.github/scripts/policy" "$W/.github/actions/setup" "$W/apps/backend/src"
for f in .github/workflows/ci.yml .github/ci-policy.json .github/ci-policy.cases.json .github/scripts/ci-classify.sh .github/scripts/policy/check.mjs .github/actions/setup/action.yml apps/backend/src/a.ts README.md; do echo old >"$W/$f"; done
cat >"$W/.github/ci-policy.json" <<'E'
{"protected_files": [".github/workflows/**", ".github/actions/**", ".github/ci-policy.json", ".github/ci-policy.cases.json", ".github/scripts/ci-classify.sh", ".github/scripts/policy/**"]}
E
CFG="$SB/.claude/ci-budget.json"

edit_json() { jq -n --arg f "$1" --arg d "$W" '{tool_name:"Edit", tool_input:{file_path:$f, old_string:"old", new_string:"new"}, cwd:$d}'; }
write_json() { jq -n --arg f "$1" --arg c "$2" --arg d "$W" '{tool_name:"Write", tool_input:{file_path:$f, content:$c}, cwd:$d}'; }
multi_json() { jq -n --arg f "$1" --arg d "$W" '{tool_name:"MultiEdit", tool_input:{file_path:$f, edits:[{old_string:"old", new_string:"new"}]}, cwd:$d}'; }

# ---- protected files of a managed repository ---------------------------------------------
for f in .github/workflows/ci.yml .github/ci-policy.json .github/ci-policy.cases.json .github/scripts/ci-classify.sh .github/scripts/policy/check.mjs .github/actions/setup/action.yml; do
  run block-ci-policy-edits.sh "$(edit_json "$W/$f")"; expect "P2 blocks an Edit of $f" 2 "protected CI file"
done
run block-ci-policy-edits.sh "$(write_json "$W/.github/workflows/ci.yml" "x")"; expect "P2 blocks a Write of a workflow" 2
run block-ci-policy-edits.sh "$(multi_json "$W/.github/workflows/ci.yml")"; expect "P2 blocks a MultiEdit of a workflow" 2
run block-ci-policy-edits.sh "$(write_json "$W/.github/workflows/new.yml" "x")"; expect "P2 blocks a new workflow file" 2
run block-ci-policy-edits.sh "$(edit_json "$W/apps/backend/src/a.ts")"; expect "P2 allows an unrelated file" 0
run block-ci-policy-edits.sh "$(edit_json "$W/README.md")"; expect "P2 allows a Markdown file" 0
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/../../README.md")"; expect "P2 resolves .. before it matches" 0
run block-ci-policy-edits.sh "$(edit_json "$W/apps/../.github/workflows/ci.yml")"; expect "P2 resolves .. into a protected file" 2

# Bash writes
for c in "echo x > $W/.github/workflows/ci.yml" "sed -i s/a/b/ $W/.github/workflows/ci.yml" "cp /tmp/x $W/.github/ci-policy.json" "tee $W/.github/scripts/ci-classify.sh <<< x" "mv /tmp/x $W/.github/scripts/policy/check.mjs"; do
  run block-ci-policy-edits.sh "$(bash_json "$c")"; expect "P2 blocks the Bash write: $c" 2
done
run block-ci-policy-edits.sh "$(bash_json "cat $W/.github/workflows/ci.yml")"; expect "P2 allows reading a workflow" 0
run block-ci-policy-edits.sh "$(bash_json "grep -n jobs $W/.github/workflows/ci.yml")"; expect "P2 allows grep of a workflow" 0
run block-ci-policy-edits.sh "$(bash_json "echo x > $W/README.md")"; expect "P2 allows a Bash write to an unrelated file" 0

# approvals
grant workflow-change "$REPO" feat/x
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 allows a protected edit with a workflow-change record" 0
run block-ci-policy-edits.sh "$(edit_json "$W/.github/ci-policy.json")"; expect "P2 allows a second protected edit under the same record" 0
run block-ci-policy-edits.sh "$(bash_json "echo x > $W/.github/workflows/ci.yml")"; expect "P2 allows a Bash write under the same record" 0
( cd "$W" && git checkout -q -b feat/other )
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 blocks a record for another branch" 2
( cd "$W" && git checkout -q feat/x )
rec=$(. "$SB/.claude/hooks/_lib-ci-approval.sh"; ci_approval_find workflow-change "$REPO" feat/x)
sed -i 's/^expires_at=.*/expires_at=1/' "$rec"
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 blocks an expired record" 2
rm -rf "$SB/.claude/session/ci-approvals"
grant workflow-change other/repo feat/x
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 blocks a record for another repository" 2
( cd "$W" && git remote set-url origin https://github.com/other/repo.git )
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 ignores an unmanaged repository" 0
( cd "$W" && git remote set-url origin "https://github.com/$REPO.git" )
rm "$W/.github/ci-policy.json"
run block-ci-policy-edits.sh "$(edit_json "$W/.github/workflows/ci.yml")"; expect "P2 falls back to the default globs when the repository has no policy file" 2

# ---- the guard config ----------------------------------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
cfg_edit() { jq -n --arg f "$CFG" --arg o "$1" --arg n "$2" --arg d "$SB" '{tool_name:"Edit", tool_input:{file_path:$f, old_string:$o, new_string:$n}, cwd:$d}'; }
run block-ci-policy-edits.sh "$(cfg_edit '"budget_minutes": 2000' '"budget_minutes": 9999')"; expect "P2 blocks a budget edit without a record" 2 "budget_minutes"
grant workflow-change "$OPSREPO" budget_minutes
run block-ci-policy-edits.sh "$(cfg_edit '"budget_minutes": 2000' '"budget_minutes": 9999')"; expect "P2: a workflow-change record never unlocks the guard config" 2
grant budget-change "$OPSREPO" warn_pct
run block-ci-policy-edits.sh "$(cfg_edit '"budget_minutes": 2000' '"budget_minutes": 9999')"; expect "P2 blocks a budget edit under a record for another key" 2
grant budget-change "$OPSREPO" budget_minutes
run block-ci-policy-edits.sh "$(cfg_edit '"budget_minutes": 2000' '"budget_minutes": 9999')"; expect "P2 allows the edit under a record for exactly that key" 0
run block-ci-policy-edits.sh "$(cfg_edit '"budget_minutes": 2000' '"budget_minutes": 9999')"; expect "P2 spends the budget-change record once" 2
grant budget-change "$OPSREPO" block_pct,warn_pct
run block-ci-policy-edits.sh "$(jq -n --arg f "$CFG" --arg d "$SB" '{tool_name:"Edit", tool_input:{file_path:$f, old_string:"\"warn_pct\": 80,\n  \"block_pct\": 90", new_string:"\"warn_pct\": 70,\n  \"block_pct\": 95"}, cwd:$d}')"; expect "P2 allows an edit of two keys under a record that lists both" 0
run block-ci-policy-edits.sh "$(cfg_edit '"round_up_per_job": true' '"round_up_per_job": true,')"; expect "P2 blocks an edit that leaves invalid JSON" 2 "invalid JSON"
run block-ci-policy-edits.sh "$(write_json "$CFG" "not json")"; expect "P2 blocks a Write of invalid JSON" 2
run block-ci-policy-edits.sh "$(write_json "$CFG" "$(cat "$CFG")")"; expect "P2 allows a Write that changes no key" 0
run block-ci-policy-edits.sh "$(bash_json "echo '{}' > $CFG")"; expect "P2 blocks a Bash write to the guard config" 2 "Use the Edit tool"
run block-ci-policy-edits.sh "$(bash_json "rm $CFG")"; expect "P2 blocks deleting the guard config" 2
run block-ci-policy-edits.sh "$(bash_json "sed -i s/2000/1/ $CFG")"; expect "P2 blocks sed -i on the guard config" 2
run block-ci-policy-edits.sh "$(bash_json "cat $CFG")"; expect "P2 allows reading the guard config" 0

finish
