#!/bin/bash

set -u

# Isolate from live Claude Code session pin/cache (me2resh/apexyard#1549).
# shellcheck disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/_test-session-isolation.sh"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$ROOT/hooks/block-privileged-escalation.sh"
PASS=0
FAIL=0

run_case() {
  local name="$1" expected="$2" command="$3" actual
  actual=$(printf '{"tool_input":{"command":%s}}' "$(printf '%s' "$command" | jq -Rs .)" | "$HOOK" >/tmp/privilege-guard.out 2>/tmp/privilege-guard.err; printf '%s' "$?")
  if [ "$actual" -eq "$expected" ]; then
    echo "PASS [$name]"
    PASS=$((PASS + 1))
  else
    echo "FAIL [$name] expected $expected got $actual" >&2
    FAIL=$((FAIL + 1))
  fi
}

run_case "normal merge" 0 "gh pr merge 12 --squash"
run_case "admin merge" 2 "gh pr merge 12 --squash --admin"
run_case "sudo" 2 "sudo launchctl print system"
run_case "sudo after separator" 2 "echo ready && sudo launchctl print system"
run_case "sudo in argument" 0 "grep sudo README.md"
run_case "force push" 2 "git push --force origin feature/example"
run_case "force-with-lease push" 2 "git push --force-with-lease origin feature/example"
run_case "git push in argument" 0 "echo git push --force"
run_case "no verify" 2 "git commit --no-verify -m fix"
run_case "no verify in argument" 0 "grep --no-verify README.md"
run_case "role assumption" 2 "aws sts assume-role --role-arn arn:example"
run_case "role assumption in argument" 0 "echo aws sts assume-role --role-arn arn:example"
run_case "merge in argument" 0 "echo gh pr merge 12 --admin"
run_case "normal test" 0 "bash .claude/hooks/tests/test_example.sh"
# #529 (E5): skipping the git hooks of #486.
run_case "HUSKY=0 before git push" 2 "HUSKY=0 git push origin feat/x"
run_case "HUSKY=0 after cd" 2 "cd repo && HUSKY=0 git push origin feat/x"
run_case "export HUSKY=0 then git" 2 "export HUSKY=0; git push origin feat/x"
run_case "env HUSKY=0 git" 2 "env HUSKY=0 git commit -m fix"
run_case "HUSKY=false before git" 2 "HUSKY=false git push origin feat/x"
run_case "core.hooksPath override with -c" 2 "git -c core.hooksPath=/dev/null push origin feat/x"
run_case "core.hooksPath through git config" 2 "git config core.hooksPath /tmp/none"
run_case "HUSKY=1 is not a skip" 0 "HUSKY=1 git push origin feat/x"
run_case "HUSKY=0 without git" 0 "HUSKY=0 pnpm install"
run_case "plain push" 0 "git push origin feat/x"
run_case "reading core.hooksPath is not an override" 0 "git config --get core.hooksPath"
run_case "listing the config is not an override" 0 "git config --list"
run_case "a commit message that mentions HUSKY=0" 0 "git commit -m 'document that HUSKY=0 skips the hook'"
run_case "a double-quoted message that mentions core.hooksPath" 0 'git commit -m "explain git config core.hooksPath"'
run_case "a grep for HUSKY=0 in the log" 0 "git log --grep='HUSKY=0'"
run_case "setting core.hooksPath after a quoted read" 2 "git config --get core.hooksPath && git config core.hooksPath /tmp/x"
run_case "HUSKY=0 outside the quotes still blocks" 2 "HUSKY=0 git commit -m 'x'"
# A10: a hook skip inside a nested shell is a command, not quoted data.
run_case "HUSKY=0 inside sh -c" 2 "sh -c 'HUSKY=0 git push origin feat/x'"
run_case "HUSKY=0 inside bash -c with double quotes" 2 'bash -c "HUSKY=0 git push origin feat/x"'
run_case "HUSKY=0 inside bash -lc" 2 "bash -lc 'export HUSKY=0; git push origin feat/x'"
run_case "core.hooksPath override inside sh -c" 2 "sh -c 'git -c core.hooksPath=/dev/null push origin feat/x'"
run_case "git config core.hooksPath inside bash -c" 2 "bash -c 'git config core.hooksPath /tmp/none'"
run_case "--no-verify inside bash -c" 2 "bash -c 'git commit --no-verify -m fix'"
run_case "--no-verify inside sh -c with a chain" 2 "sh -c 'echo ok && git push --no-verify origin feat/x'"
run_case "HUSKY=0 inside eval" 2 "eval 'HUSKY=0 git push origin feat/x'"
run_case "a nested shell that only reads the setting" 0 "bash -c 'git config --get core.hooksPath'"
run_case "a nested shell that runs a plain push" 0 "bash -c 'git push origin feat/x'"
run_case "a nested shell whose commit message mentions HUSKY=0" 0 "bash -c \"git commit -m 'about HUSKY=0'\""

echo "Privilege escalation guard tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
