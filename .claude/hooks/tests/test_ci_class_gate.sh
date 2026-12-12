#!/bin/bash
# Tests for the class gate library, P3 (block-merge-on-class-gate.sh), R1 (require-green-fast-tier.sh)
# and E3 (limit-pr-pushes.sh and limit-pr-pushes-post.sh) (#529).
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
L="$SB/.claude/hooks"
FIX="$SRC_ROOT/.claude/hooks/tests/fixtures/ci-policy"
POLICY="$FIX/ci-policy.json"
PR=7
TAB=$'\t'

ALL_FAST=("Lint" "Typecheck" "Unit tests" "Backend build" "Storefront unit tests" "Storefront build" "Panel build")
HEAVY=("Migration smoke test" "Integration tests (module CAS money-safety)" "Integration tests (workflow orchestration contract)" "Integration tests (OpenAPI contract)" "Built server boot smoke")
ALWAYS=("Classify changes" "CI policy test" "CI summary")

# jobs <state for always+fast> <state for heavy> : print "name<TAB>state" lines for the full class
jobs_full() {
  local n
  for n in "${ALWAYS[@]}" "${ALL_FAST[@]}"; do printf '%s\t%s\n' "$n" "$1"; done
  for n in "${HEAVY[@]}"; do printf '%s\t%s\n' "$n" "$2"; done
}

# scenario: sets the fake gh answers. Variables (defaults in brackets):
#   FILES [one backend file] DRAFT [false] CHANGED [count of F lines] JOBS [all success] RUN_SHA [SHA1]
#   BASE_POLICY_FILE [fixture] HEAD_POLICY_FILE [fixture] PR_VIEW_FAIL [0]
scenario() {
  : >"$SB/gh/routes"
  local files="${FILES-F${TAB}apps/backend/src/a.ts}" changed
  changed="${CHANGED-$(printf '%s\n' "$files" | grep -c '^F')}"
  if [ "${PR_VIEW_FAIL:-0}" = 1 ]; then
    route "pr view $PR --repo $REPO" pr.fail "HTTP 500"
  else
    route "pr view $PR --repo $REPO --json headRefOid,baseRefName" meta $'1111111111111111111111111111111111111111\nmain\n'"${DRAFT:-false}"$'\n'"$changed"$'\nfeat/x\n'
    route "pr view $PR --repo $REPO --json headRefOid --jq" head "$SHA1"
  fi
  route "pulls/$PR/files" files "$files"
  if [ -n "${HEAD_POLICY_FILE-}" ]; then route "contents/.github/ci-policy.json?ref=$SHA1" hpol "$(cat "$HEAD_POLICY_FILE")"; fi
  if [ "${BASE_POLICY_MODE:-ok}" = missing ]; then
    route "contents/.github/ci-policy.json?ref=main" bpol.fail "gh: Not Found (HTTP 404)"
  elif [ "${BASE_POLICY_MODE:-ok}" = broken ]; then
    route "contents/.github/ci-policy.json?ref=main" bpol "not json at all"
  else
    route "contents/.github/ci-policy.json?ref=main" bpol "$(cat "${BASE_POLICY_FILE:-$POLICY}")"
  fi
  route "contents/.github/ci-policy.json?ref=$SHA1" hpol2 "$(cat "${BASE_POLICY_FILE:-$POLICY}")"
  route "actions/runs?head_sha=$SHA1" runs "{\"workflow_runs\":[{\"id\":501,\"name\":\"CI\",\"run_number\":3,\"head_sha\":\"${RUN_SHA:-$SHA1}\"}]}"
  route "actions/runs/501/jobs" jobsout "$(printf '%s' "${JOBS-$(jobs_full success skipped | sed 's/skipped$/success/')}")"
  : >"$SB/gh/calls.log"
}
default_scn() { unset FILES DRAFT CHANGED JOBS RUN_SHA BASE_POLICY_FILE HEAD_POLICY_FILE PR_VIEW_FAIL BASE_POLICY_MODE; }
merge_json() { bash_json "gh pr merge $PR --repo $REPO --squash"; }

# ---- parity: the ApexYard class evaluator against the pinned copy of the shared cases -----------
. "$L/_lib-ci-class-gate.sh"
pol=$(cat "$POLICY")
n=$(jq '.cases | length' "$FIX/ci-policy.cases.json")
bad=""
for ((i = 0; i < n; i++)); do
  name=$(jq -r ".cases[$i].name" "$FIX/ci-policy.cases.json")
  got=$(jq -r ".cases[$i].files[]" "$FIX/ci-policy.cases.json" | ci_class_flags "$pol" | sort | tr '\n' ' ')
  want=$(jq -r ".cases[$i].expect | \"docs_only=\(.docs_only) full=\(.full) manifest=\(.manifest)\"" "$FIX/ci-policy.cases.json" | tr ' ' '\n' | sort | tr '\n' ' ')
  [ "$got" = "$want" ] || bad="$bad [$name: got $got want $want]"
done
[ -z "$bad" ]; RC=$?; ERR="$bad"; expect "parity: the ApexYard class evaluator agrees on all $n shared cases" 0

# ---- P3 ----------------------------------------------------------------------------------------
default_scn; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 allows a full-class PR when every needed job succeeded" 0

default_scn; FILES="F${TAB}docs/a.md"; JOBS=$(printf 'Classify changes\tsuccess\nCI policy test\tsuccess\nCI summary\tsuccess\nLint\tsuccess\nTypecheck\tskipped\n'); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 allows a docs-only PR with lint success and the rest skipped" 0

default_scn; JOBS=$(jobs_full success skipped); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a full-class PR with skipped heavy jobs" 2 "Migration smoke test: skipped"
default_scn; JOBS=$(jobs_full success success | sed 's/^Typecheck\tsuccess/Typecheck\tcancelled/'); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a cancelled job" 2 "Typecheck: cancelled"
default_scn; JOBS=$(jobs_full success success | grep -v '^Panel build'); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a missing job" 2 "Panel build: missing"
default_scn; JOBS=$(jobs_full success success | sed 's/^Lint\tsuccess/Lint\tfailure/'); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a failed job" 2 "Lint: failure"
default_scn; JOBS=$(jobs_full success success | sed 's/^Lint\tsuccess/Lint\tin_progress/'); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a pending job" 2 "Lint: in_progress"
default_scn; RUN_SHA="$SHA2"; JOBS=$(jobs_full success success); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks success on an older SHA only" 2 "belongs to"
default_scn; DRAFT=true; JOBS=$(jobs_full success success); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a draft PR" 2 "is a draft"
default_scn; BASE_POLICY_MODE=missing; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 is a no-op when the base has no policy file" 0
default_scn; BASE_POLICY_MODE=broken; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 fails closed on an unreadable policy file" 2 "unreadable or invalid"
default_scn; PR_VIEW_FAIL=1; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks when the PR cannot be read" 2 "cannot read PR"
default_scn; FILES="F${TAB}apps/backend/src/a.ts"; CHANGED=3; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a truncated file list" 2 "could not read all 3 changed files"
default_scn; FILES="F${TAB}apps/backend/src/a.ts"; CHANGED=3001; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a PR over the API file cap" 2 "3001"
default_scn; scenario
run block-merge-on-class-gate.sh "$(bash_json "gh pr merge $PR --repo other/repo --squash")"; expect "P3 ignores an unmanaged repository" 0 "not a managed repository"
run block-merge-on-class-gate.sh "$(bash_json "gh pr view $PR --repo $REPO")"; expect "P3 ignores a command that is not a merge" 0
mv "$SB/.claude/ci-budget.json" "$SB/cfg.bak"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 is a no-op when the config is absent (test_ci_config_presence.sh covers a malformed one)" 0
mv "$SB/cfg.bak" "$SB/.claude/ci-budget.json"

# a workflow edit needs a human record bound to the head SHA
default_scn; FILES="F${TAB}.github/workflows/ci.yml"; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a PR that touches a protected file without a record" 2 "protected CI files"
grant policy-job-change "$REPO" "#$PR@$SHA2"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a record bound to an older head" 2
grant policy-job-change "$REPO" "#8@$SHA1"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a record for another PR" 2
grant policy-job-change "$REPO" "#$PR@$SHA1"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 allows a protected-file PR with a record bound to the head" 0
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 spends the record once" 2
default_scn; FILES=$'F\tdocs/moved.md\nP\t.github/workflows/ci.yml'; CHANGED=1; scenario
rm -rf "$SB/.claude/session/ci-approvals"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 matches the previous path of a rename out of a protected file" 2 "protected CI files"
default_scn; FILES=$'F\t.github/workflows/ci.yml\nP\tdocs/old.md'; CHANGED=1; scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 matches a rename into a protected path" 2

# the head policy may only tighten
rm -rf "$SB/.claude/session/ci-approvals"
jq 'del(.jobs["boot-smoke"]) | .classes.full.jobs -= ["boot-smoke"]' "$POLICY" >"$SB/head-removed.json"
# In a real removal the head's workflow no longer has the job, so the check runs do not report it at all.
default_scn; JOBS=$(jobs_full success success | grep -v '^Built server boot smoke'); scenario; { printf 'contents/.github/ci-policy.json?ref=%s\thpol3\n' "$SHA1"; cat "$SB/gh/routes"; } >"$SB/gh/routes.new"; cp "$SB/head-removed.json" "$SB/gh/hpol3"; mv "$SB/gh/routes.new" "$SB/gh/routes"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks a PR whose policy drops a required job" 2 "no longer requires"
grant policy-job-change "$REPO" "#$PR@$SHA1"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 allows the removal with a record bound to the head" 0
jq '.jobs["extra-job"] = "Extra job" | .classes.full.jobs += ["extra-job"]' "$POLICY" >"$SB/head-added.json"
default_scn; scenario; { printf 'contents/.github/ci-policy.json?ref=%s\thpol4\n' "$SHA1"; cat "$SB/gh/routes"; } >"$SB/gh/routes.new"; cp "$SB/head-added.json" "$SB/gh/hpol4"; mv "$SB/gh/routes.new" "$SB/gh/routes"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 requires a job that the PR's policy adds" 2 "Extra job: missing"

# CI down
rm -rf "$SB/.claude/session/ci-approvals"
default_scn; JOBS=$(jobs_full cancelled cancelled); scenario
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks every merge while CI is down" 2 "merge-without-ci"
grant merge-without-ci "$REPO" "#$PR@$SHA1"
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 allows one merge with merge-without-ci" 0
run block-merge-on-class-gate.sh "$(merge_json)"; expect "merge-without-ci is single-use" 2
default_scn; JOBS=""; scenario
: >"$SB/gh/routes"; scenario; sed -i '/actions\/runs?head_sha/d' "$SB/gh/routes"; route "actions/runs?head_sha=$SHA1" runs0 '{"workflow_runs":[]}'
run block-merge-on-class-gate.sh "$(merge_json)"; expect "P3 blocks when no CI run exists for the head" 2 "no CI run exists"

# ---- R1 ----------------------------------------------------------------------------------------
SID=sess1
mk_marker() { mkdir -p "$SB/.claude/session/active-reviewers/$SID"; : >"$SB/.claude/session/active-reviewers/$SID/OmarElaraby26__marketplace__$1-rex"; }
rm_markers() { rm -rf "$SB/.claude/session/active-reviewers"; }
agent_json() { jq -n --arg t "${1:-code-reviewer}" --arg p "${2:-Review $REPO#$PR at the head}" --arg s "$SID" '{tool_name:"Agent", session_id:$s, tool_input:{subagent_type:$t, prompt:$p}}'; }
fast_only() { # <state for always+fast>
  local n; for n in "${ALWAYS[@]}" "${ALL_FAST[@]}"; do printf '%s\t%s\n' "$n" "$1"; done
}
rm -rf "$SB/.claude/session/ci-approvals"
default_scn; JOBS=$(fast_only success); scenario; rm_markers; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 allows a Rex spawn when every needed fast job succeeded" 0
default_scn; JOBS=$(fast_only success | sed 's/^Lint\tsuccess/Lint\tin_progress/'); scenario; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses a pending job" 2 "pending"
[ ! -e "$SB/.claude/session/active-reviewers/$SID/OmarElaraby26__marketplace__${PR}-rex" ]; RC=$?; ERR=""; expect "R1 removes the marker of a refused spawn" 0
for st in failure cancelled skipped; do
  default_scn; JOBS=$(fast_only success | sed "s/^Typecheck\tsuccess/Typecheck\t$st/"); scenario; rm_markers; mk_marker $PR
  run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses a $st job" 2 "not-green"
done
default_scn; JOBS=$(fast_only success | grep -v '^Panel build'); scenario; rm_markers; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses a missing job" 2 "Panel build=missing"
default_scn; RUN_SHA="$SHA2"; JOBS=$(fast_only success); scenario; rm_markers; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses green on an older SHA only" 2
default_scn; FILES="F${TAB}docs/a.md"; JOBS=$(printf 'Classify changes\tsuccess\nCI policy test\tsuccess\nCI summary\tsuccess\nLint\tsuccess\n'); scenario; rm_markers; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 needs only lint and the policy test for a docs-only PR" 0
default_scn; scenario; rm_markers
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses a spawn for a managed repository with no marker" 2 "matched 0"
mk_marker 7; mk_marker 8
default_scn; JOBS=$(fast_only success); scenario
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 picks the marker that the prompt names when the session holds two" 0
run require-green-fast-tier.sh "$(agent_json code-reviewer "Review $REPO#9")"; expect "R1 refuses two markers when the prompt names neither" 2 "matched 0"
run require-green-fast-tier.sh "$(agent_json code-reviewer "Review $REPO#7 and $REPO#8")"; expect "R1 refuses a prompt that names two markers" 2 "matched 2"
rm_markers; mk_marker 8
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses a prompt that disagrees with the marker" 2 "matched 0"
rm_markers; mk_marker $PR
run require-green-fast-tier.sh "$(agent_json code-reviewer "Review the PR please")"; expect "R1 refuses a prompt with no reference" 2
rm_markers; mk_marker $PR
default_scn; JOBS=$(fast_only success); scenario
run require-green-fast-tier.sh "$(agent_json code-reviewer "Compare $REPO#$PR with the ticket $REPO#9")"; expect "R1 ignores a reference that matches no marker (a ticket)" 0
rm_markers
for u in me2resh/apexyard other/repo OmarElaraby26/apexyard; do
  mkdir -p "$SB/.claude/session/active-reviewers/$SID"
  : >"$SB/.claude/session/active-reviewers/$SID/$(printf '%s' "$u" | sed 's#/#__#')__1-rex"; : >"$SB/.claude/session/active-reviewers/$SID/$(printf '%s' "$u" | sed 's#/#__#')__2-rex"
  run require-green-fast-tier.sh "$(agent_json code-reviewer "Review $u#1")"; expect "R1 never blocks an unmanaged repository ($u) with two markers" 0
  run require-green-fast-tier.sh "$(agent_json code-reviewer "Review $u#3 with no marker")"; expect "R1 never blocks an unmanaged repository ($u) with no marker" 0
done
rm_markers; mk_marker $PR
rm_markers; mk_marker $PR
: >"$SB/gh/calls.log"
run require-green-fast-tier.sh "$(agent_json general-purpose "anything")"; expect "R1 ignores a non-review agent" 0
[ ! -s "$SB/gh/calls.log" ]; RC=$?; ERR=""; expect "R1 makes no API call for a non-review agent" 0
run require-green-fast-tier.sh "$(jq -n '{tool_name:"Bash", tool_input:{command:"ls"}}')"; expect "R1 ignores other tools" 0
rm_markers; mk_marker $PR
default_scn; BASE_POLICY_MODE=missing; scenario
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 is a no-op when the base has no policy file" 0
rm_markers; mkdir -p "$SB/.claude/session/active-reviewers/$SID"; : >"$SB/.claude/session/active-reviewers/$SID/other__repo__$PR-rex"
run require-green-fast-tier.sh "$(agent_json code-reviewer "Review other/repo#$PR")"; expect "R1 ignores an unmanaged repository" 0
rm_markers; mk_marker $PR
default_scn; JOBS=$(fast_only cancelled); scenario
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses while CI is down" 2 "review-without-ci"
mk_marker $PR; grant review-without-ci "$REPO" "#$PR@$SHA1"
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 allows one spawn with review-without-ci" 0
mk_marker $PR
run require-green-fast-tier.sh "$(agent_json)"; expect "review-without-ci is single-use" 2
rm_markers; mk_marker $PR
default_scn; PR_VIEW_FAIL=1; scenario
run require-green-fast-tier.sh "$(agent_json)"; expect "R1 refuses on an API failure" 2 "cannot read the head SHA"

# ---- E3 ----------------------------------------------------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals" "$SB/.claude/session/ci-push-state.json"
BODY="$SB/.claude/session/reviews/bodies/OmarElaraby26__marketplace__${PR}-rex.md"
verdict() { mkdir -p "$(dirname "$BODY")"; printf '### Verdict\n\n**CHANGES REQUESTED**\n\n---\n📌 Reviewed commit: `%s`\n' "$1" >"$BODY"; }
push_json() { bash_json "git push origin feat/x"; }
e3_scn() {
  default_scn; JOBS="$1"; scenario; route "pr list --repo $REPO --head feat/x" prlist "$PR"
  # the same CI run answers for the second head, so the fast-tier lookup works after a push landed
  route "actions/runs?head_sha=$SHA2" runs2 "{\"workflow_runs\":[{\"id\":501,\"name\":\"CI\",\"run_number\":3,\"head_sha\":\"$SHA2\"}]}"
}
# a push that landed moves the PR head to the other of the two heads
flip_head() { if [ "$(cat "$SB/gh/head")" = "$SHA1" ]; then printf '%s' "$SHA2" >"$SB/gh/head"; else printf '%s' "$SHA1" >"$SB/gh/head"; fi; }
e3_scn "$(fast_only success)"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows pushes before any Rex verdict" 0
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows a second push before any verdict" 0
A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
verdict $A
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows the first push after a verdict" 0
flip_head
run limit-pr-pushes.sh "$(push_json)"; expect "E3 blocks the second push after the same verdict" 2 "one push after the Rex verdict|already had its one push"
verdict $B
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows one push after a new verdict" 0
flip_head
run limit-pr-pushes.sh "$(push_json)"; expect "E3 blocks the next one" 2
e3_scn "$(fast_only success | sed 's/^Typecheck\tsuccess/Typecheck\tfailure/')"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows a fix push when a fast job failed on the head" 0
run limit-pr-pushes.sh "$(push_json)"; expect "E3 does not consume the round for a fix push" 0
e3_scn "$(fast_only success | sed 's/^Typecheck\tsuccess/Typecheck\tin_progress/')"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 blocks while the fast tier is pending" 2
e3_scn "$(fast_only cancelled)"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 blocks when the fast tier is cancelled (a self-issued cancel gives no push)" 2
e3_scn "$(fast_only success)"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 blocks when the fast tier is green" 2
grant push-extra-round "$REPO" "#$PR"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 allows a push with a push-extra-round record" 0
run limit-pr-pushes.sh "$(push_json)"; expect "E3 spends the extra-round record once" 2
# A push that did not land gives the round back. Claude Code runs PostToolUse only after a tool call
# succeeds, so a push that the local pre-push hook or the remote rejected never reaches a post hook. E3 reads
# the PR head instead: unchanged since the round was recorded means the push did not land.
verdict $A; rm -f "$SB/.claude/session/ci-push-state.json"
printf '%s' "$SHA1" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 consumes the round on the first push (head $SHA1)" 0
run limit-pr-pushes.sh "$(push_json)"; expect "E3: the head did not move, so the rejected push gave the round back" 0
printf '%s' "$SHA2" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3: the head moved, so the push landed and the round stays spent" 2
printf '%s' "$SHA1" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3: a head that moved back is still a different head from the one recorded for the settled push" 2

# the head cannot be read: the round stays spent (fail closed)
verdict $B; rm -f "$SB/.claude/session/ci-push-state.json"
printf '%s' "$SHA1" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 consumes a new round" 0
printf '%s' "not a sha" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3: an unreadable head keeps the round spent" 2
printf '%s' "$SHA1" >"$SB/gh/head"

# the real PostToolUse payload shape (a succeeded Bash call has no exit status) changes no round
verdict $A; rm -f "$SB/.claude/session/ci-push-state.json"
run limit-pr-pushes.sh "$(push_json)"; expect "E3 consumes the round" 0
run limit-pr-pushes-post.sh "$(jq -n --arg d "$SB/work" '{hook_event_name:"PostToolUse", tool_name:"Bash", tool_input:{command:"git push origin feat/x"}, cwd:$d, tool_response:{stdout:"error: fatal: text printed by the command", stderr:"", interrupted:false, isImage:false, noOutputExpected:false}}')"; expect "the post hook ignores a push" 0
printf '%s' "$SHA2" >"$SB/gh/head"
run limit-pr-pushes.sh "$(push_json)"; expect "E3: a push whose output says error: still counts when the head moved" 2
printf '%s' "$SHA1" >"$SB/gh/head"

# the post hook ends workflow-change records when the PR merges
route "pr view 5 --repo $REPO --json headRefName" headname "feat/x"
grant workflow-change "$REPO" feat/x
ci_approval_find workflow-change "$REPO" feat/x >/dev/null; RC=$?; ERR=""; expect "a workflow-change record exists before the merge" 0
run limit-pr-pushes-post.sh "$(jq -n --arg d "$SB/work" '{hook_event_name:"PostToolUse", tool_name:"Bash", tool_input:{command:"gh pr merge 5 --repo OmarElaraby26/marketplace --squash"}, cwd:$d, tool_response:{stdout:"", stderr:""}}')"; expect "the post hook runs on a merge" 0
ci_approval_find workflow-change "$REPO" feat/x >/dev/null; RC=$?; ERR=""; expect "the workflow-change record ends when the PR merges" 1
run limit-pr-pushes.sh "$(bash_json "git push origin other-branch")"; expect "E3 ignores a branch that has no open PR" 0
cfg '.enforce.one_push_per_round = false'
run limit-pr-pushes.sh "$(push_json)"; expect "E3 is off when enforce.one_push_per_round is false" 0

# ---- a leading cd sets the repository (P3 and E3) ---------------------------------------------------
ELSEWHERE=$(mktemp -d)
default_scn; JOBS=$(jobs_full success skipped); scenario
run block-merge-on-class-gate.sh "$(bash_json_at "cd $SB/work && gh pr merge $PR --squash" "$ELSEWHERE")"; expect "P3: cd <clone> && gh pr merge (no --repo) is judged" 2 "Migration smoke test: skipped"
run block-merge-on-class-gate.sh "$(bash_json_at "gh pr merge $PR --squash" "$ELSEWHERE")"; expect "P3: a merge with no repository to resolve is left to the other merge gates" 0
rm -rf "$SB/.claude/session/ci-approvals" "$SB/.claude/session/ci-push-state.json"
cfg '.enforce.one_push_per_round = true'
e3_scn "$(fast_only success)"
verdict $B
run limit-pr-pushes.sh "$(bash_json_at "cd $SB/work && git push origin feat/x" "$ELSEWHERE")"; expect "E3: cd <clone> && git push is the first push after a verdict" 0
flip_head
run limit-pr-pushes.sh "$(bash_json_at "cd $SB/work && git push origin feat/x" "$ELSEWHERE")"; expect "E3: cd <clone> && git push is gated on the second push" 2
rm -rf "$ELSEWHERE"

finish
