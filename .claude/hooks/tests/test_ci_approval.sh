#!/bin/bash
# Tests for the CI approval records, the recorder, the command reader and E1, E2, E4 (#529).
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

# ---- records: write, find, reserve ---------------------------------------------------------
. "$L/_lib-ci-approval.sh"
grant rerun "$REPO" 111
ci_approval_find rerun "$REPO" 111 >/dev/null; RC=$?; ERR=""; expect "a valid record is found" 0
ci_approval_find rerun "$REPO" 222 >/dev/null; RC=$?; ERR=""; expect "wrong scope is not found" 1
ci_approval_find dispatch "$REPO" 111 >/dev/null; RC=$?; ERR=""; expect "wrong action is not found" 1
ci_approval_find rerun other/repo 111 >/dev/null; RC=$?; ERR=""; expect "wrong repo is not found" 1
ci_approval_reserve rerun "$REPO" 111; RC=$?; ERR=""; expect "a valid record is reserved once" 0
ci_approval_reserve rerun "$REPO" 111; RC=$?; ERR=""; expect "a used single-use record cannot be reserved again" 1

grant rerun "$REPO" 333
rec=$(ci_approval_find rerun "$REPO" 333)
sed -i 's/^expires_at=.*/expires_at=1/' "$rec"
ci_approval_find rerun "$REPO" 333 >/dev/null; RC=$?; ERR=""; expect "an expired record is not found" 1

grant workflow-change "$REPO" feat/x
ci_approval_reserve workflow-change "$REPO" feat/x; a=$?
ci_approval_reserve workflow-change "$REPO" feat/x; b=$?
RC=$((a + b)); ERR=""; expect "workflow-change is multi-use" 0
[ "$(grep -c 'use action=workflow-change' "$SB/.claude/session/ci-approvals.log")" -ge 2 ]; RC=$?; ERR=""; expect "every use of workflow-change is logged" 0
ci_approval_release_branch "$REPO" feat/x
ci_approval_find workflow-change "$REPO" feat/x >/dev/null; RC=$?; ERR=""; expect "workflow-change ends when the branch merges or is deleted" 1

ci_approval_write bogus-action "$REPO" x; RC=$?; ERR=""; expect "an unknown action cannot be written" 1
ci_approval_write rerun "$REPO" 'a b'; RC=$?; ERR=""; expect "a scope with a space cannot be written" 1

# ---- parse -------------------------------------------------------------------------------
ci_approval_parse "Approve CI rerun for $REPO 55?" >/dev/null; RC=$?; ERR=""; expect "the question shape parses" 0
ci_approval_parse "Approve CI rerun for $REPO 55 now?" >/dev/null; RC=$?; ERR=""; expect "extra words do not parse" 1
ci_approval_parse "Approve and merge $REPO#5 at $SHA1?" >/dev/null; RC=$?; ERR=""; expect "a merge menu question is not a CI question" 1

# ---- recorder: only the exact label writes ----------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
ask() { # <question> <answer>
  jq -n --arg q "$1" --arg a "$2" '{tool_name:"AskUserQuestion", tool_input:{questions:[{question:$q}]}, tool_response:{answers:{($q):$a}}}'
}
run record-ci-approval.sh "$(ask "Approve CI dispatch for $REPO ci.yml?" "Approve CI run")"
ci_approval_find dispatch "$REPO" ci.yml >/dev/null; RC=$?; ERR=""; expect "the recorder writes on the exact label" 0
run record-ci-approval.sh "$(ask "Approve CI dispatch for $REPO other.yml?" "Not yet")"
ci_approval_find dispatch "$REPO" other.yml >/dev/null; RC=$?; ERR=""; expect "Not yet writes nothing" 1
run record-ci-approval.sh "$(ask "Approve CI dispatch for $REPO third.yml?" "Approve CI run" | jq '.tool_response.afkTimeoutMs = 5')"
ci_approval_find dispatch "$REPO" third.yml >/dev/null; RC=$?; ERR=""; expect "a timeout writes nothing" 1
run record-ci-approval.sh "$(ask "Approve CI nonsense for $REPO x?" "Approve CI run")"
grep -rq 'action=nonsense' "$SB/.claude/session/ci-approvals" && RC=1 || RC=0; ERR=""; expect "an unknown action writes nothing" 0
run record-ci-approval.sh "$(jq -n '{tool_name:"Bash", tool_input:{command:"x"}}')"; expect "a non-menu tool is ignored" 0

# ---- the dispatcher text-match backstop for the writers ----------------------------------
run dispatch-bash.sh "$(bash_json "bash $L/record-ci-approval.sh")"; expect "a model call to the recorder is blocked" 2 "menu approval writers"
run dispatch-bash.sh "$(bash_json "echo x > $SB/.claude/session/ci-approvals/1.rec")"; expect "a model write into ci-approvals is blocked" 2 "menu approval writers"

# ---- command reader ----------------------------------------------------------------------
. "$L/_lib-ci-cmd.sh"
ev() { ci_events "$1" "$SB/work" | tr '\n' ' '; }
chk() { # <name> <command> <expected events text>
  local got
  got=$(ev "$2")
  [ "$got" = "$3" ]; RC=$?; ERR="got: $got"; expect "ci_events: $1" 0
}
chk "rerun" "gh run rerun 9 --repo $REPO --failed" "rerun|$REPO|9 "
chk "dispatch" "gh workflow run ci.yml -R $REPO" "dispatch|$REPO|ci.yml "
chk "dispatch REST" "gh api repos/$REPO/actions/workflows/ci.yml/dispatches -f ref=main" "dispatch|$REPO|ci.yml "
chk "rerun REST" "gh api -X POST repos/$REPO/actions/runs/77/rerun-failed-jobs" "rerun|$REPO|77 "
chk "job rerun REST" "gh api repos/$REPO/actions/jobs/88/rerun -X POST" "rerun|$REPO|88 "
chk "quoted prose is not a command" "echo 'gh run rerun 5' && true" ""
chk "a draft word inside the title is not --draft" "gh pr create --repo $REPO --title 'x --draft' --body b" "pr-create|$REPO|0 "
chk "pr create -d" "gh pr create --repo $REPO -d --title x" "pr-create|$REPO|1 "
chk "pr ready" "gh pr ready 4 --repo $REPO" "pr-ready|$REPO|4 "
chk "pr ready --undo is not a ready" "gh pr ready 4 --undo --repo $REPO" ""
chk "pr merge in a chain" "cd /x && gh pr merge 5 --repo $REPO --squash" "pr-merge|$REPO|5 "
chk "REST create without draft" "gh api repos/$REPO/pulls -f title=t -f head=h -f base=main" "pr-create|$REPO|0 "
chk "REST create with draft" "gh api repos/$REPO/pulls -f title=t -F draft=true -f head=h -f base=main" "pr-create|$REPO|1 "
chk "GraphQL create without isDraft" "gh api graphql -f query='mutation { createPullRequest(input:{repositoryId:\"x\"}) { pullRequest { id } } }'" "pr-create|OmarElaraby26/marketplace|0 "
chk "GraphQL ready" "gh api graphql -f query='mutation { markPullRequestReadyForReview(input:{pullRequestId:\"x\"}) { clientMutationId } }'" "pr-ready|OmarElaraby26/marketplace|? "
chk "REST ready" "gh api -X PATCH repos/$REPO/pulls/12 -F draft=false" "pr-ready|$REPO|12 "
chk "push to a branch" "git push -u origin feat/x" "push|$REPO|feat/x "
chk "push with refspec to a ci branch" "git push origin HEAD:refs/heads/ci/probe" "push|$REPO|ci/probe "
chk "push with -C" "git -C $SB/work push origin HEAD:ci/y" "push|$REPO|ci/y "
chk "env prefix before git" "FOO=1 git push origin HEAD:ci/z" "push|$REPO|ci/z "
chk "push --delete is ignored" "git push origin --delete ci/old" ""

# ---- E4: re-runs, dispatches, throwaway pushes --------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "E4 blocks a rerun without a record" 2 "needs an operator approval"
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --failed --repo $REPO")"; expect "E4 blocks rerun --failed" 2
run require-ci-approval.sh "$(bash_json "gh api -X POST repos/$REPO/actions/runs/9/rerun-failed-jobs")"; expect "E4 blocks the rerun-failed-jobs endpoint" 2
run require-ci-approval.sh "$(bash_json "gh api repos/$REPO/actions/jobs/9/rerun -X POST")"; expect "E4 blocks the job rerun endpoint" 2
run require-ci-approval.sh "$(bash_json "gh workflow run ci.yml --repo $REPO")"; expect "E4 blocks a workflow dispatch" 2
run require-ci-approval.sh "$(bash_json "gh api repos/$REPO/dispatches -f event_type=x")"; expect "E4 blocks repository_dispatch" 2
run require-ci-approval.sh "$(bash_json "git push origin HEAD:refs/heads/ci/probe")"; expect "E4 blocks a push to a throwaway branch" 2 "push-throwaway"
run require-ci-approval.sh "$(bash_json "git push origin feat/x")"; expect "E4 allows a normal branch" 0
run require-ci-approval.sh "$(bash_json "git push origin --delete ci/probe")"; expect "E4 allows deleting a throwaway branch" 0
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo other/repo")"; expect "E4 ignores an unmanaged repository" 0
run require-ci-approval.sh "$(bash_json "gh run rerun 9 && gh workflow run ci.yml --repo $REPO")"; expect "E4 blocks a command with two CI actions" 2 "2 CI actions"
run require-ci-approval.sh "$(bash_json 'gh run rerun $ID --repo '"$REPO")"; expect "E4 blocks a non-literal run id" 2 "cannot tell the target"
run require-ci-approval.sh "$(bash_json "echo 'gh run rerun 9'")"; expect "E4 ignores quoted prose" 0
grant rerun "$REPO" 9
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "E4 allows a rerun with a record" 0
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "E4 blocks the second rerun with the same record" 2
grant rerun "$REPO" 10
run require-ci-approval.sh "$(bash_json "gh run rerun 10 --repo $REPO && gh run rerun 10 --repo $REPO")"; expect "E4 blocks A && A with one record" 2
grant push-throwaway "$REPO" ci/probe
run require-ci-approval.sh "$(bash_json "git push origin HEAD:refs/heads/ci/probe")"; expect "E4 allows a throwaway push with a record" 0
grant push-throwaway "$REPO" ci/other
run require-ci-approval.sh "$(bash_json "git push origin HEAD:refs/heads/ci/probe")"; expect "E4 blocks a record for another branch" 2
mv "$SB/.claude/ci-budget.json" "$SB/cfg.bak"
run require-ci-approval.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "E4 is a no-op when the config is absent (test_ci_config_presence.sh covers a malformed one)" 0
mv "$SB/cfg.bak" "$SB/.claude/ci-budget.json"

# ---- E1: draft PRs ------------------------------------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --title 'ci(#1): x' --body b")"; expect "E1 blocks a bare gh pr create" 2 "open PRs as drafts"
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --title 'a --draft b' --body b")"; expect "E1 blocks --draft inside the title text" 2
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --draft --title x --body b")"; expect "E1 allows --draft" 0
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO -d --title x --body b")"; expect "E1 allows -d" 0
run require-draft-pr.sh "$(bash_json "gh api repos/$REPO/pulls -f title=t -f head=h -f base=main")"; expect "E1 blocks a REST create without draft" 2
run require-draft-pr.sh "$(bash_json "gh api repos/$REPO/pulls -f title=t -F draft=true -f head=h -f base=main")"; expect "E1 allows a REST create with draft" 0
run require-draft-pr.sh "$(bash_json "gh api graphql -f query='mutation { createPullRequest(input:{repositoryId:\"x\"}) { pullRequest { id } } }'")"; expect "E1 blocks a GraphQL create without isDraft" 2
run require-draft-pr.sh "$(bash_json "gh api graphql -f query='mutation { createPullRequest(input:{isDraft: true}) { pullRequest { id } } }'")"; expect "E1 allows a GraphQL create with isDraft" 0
run require-draft-pr.sh "$(bash_json "gh pr create --repo other/repo --title x --body b")"; expect "E1 ignores an unmanaged repository" 0
grant create-non-draft "$REPO" feat/x
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --title x --body b")"; expect "E1 allows a non-draft PR with a record" 0
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --title x --body b")"; expect "E1 spends the record once" 2
cfg '.enforce.draft_pr = false'
run require-draft-pr.sh "$(bash_json "gh pr create --repo $REPO --title x --body b")"; expect "E1 is off when enforce.draft_pr is false" 0
cfg '.enforce.draft_pr = true'

# ---- E2: ready only after Rex approves the head -------------------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
route "pr view 4 --repo $REPO --json headRefOid" head4 "$SHA1"
marker="$SB/.claude/session/reviews/OmarElaraby26__marketplace__4-rex.approved"
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 blocks ready with no marker" 2 "not approved by Rex"
mkdir -p "$(dirname "$marker")"; printf '%s\n' "$SHA2" >"$marker"
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 blocks a marker for an older SHA" 2
printf '%s\n' "$SHA1" >"$marker"
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 allows a marker for the live head" 0
rm -f "$marker"
printf '%s\n' "$SHA1" >"$SB/.claude/session/reviews/OmarElaraby26__marketplace__5-rex.approved"
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 blocks a marker of another PR" 2
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --undo --repo $REPO")"; expect "E2 allows --undo" 0
run block-unreviewed-ready.sh "$(bash_json "gh api -X PATCH repos/$REPO/pulls/4 -F draft=false")"; expect "E2 blocks the REST ready shape" 2
run block-unreviewed-ready.sh "$(bash_json "gh api graphql -f query='mutation { markPullRequestReadyForReview(input:{pullRequestId:\"x\"}) { clientMutationId } }'")"; expect "E2 blocks the GraphQL ready shape" 2
grant ready-without-rex "$REPO" "#4@$SHA1"
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 allows ready with a bound record" 0
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo $REPO")"; expect "E2 spends the record once" 2
run block-unreviewed-ready.sh "$(bash_json "gh pr ready 4 --repo other/repo")"; expect "E2 ignores an unmanaged repository" 0

# ---- the skill is human-only ---------------------------------------------------------------
grep -q '^disable-model-invocation: true' "$SRC_ROOT/.claude/skills/approve-ci-run/SKILL.md"; RC=$?; ERR=""; expect "/approve-ci-run sets disable-model-invocation" 0

# ---- a leading cd sets the repository, as the merge gates read it ---------------------------------
rm -rf "$SB/.claude/session/ci-approvals"
ELSEWHERE=$(mktemp -d)
run require-ci-approval.sh "$(bash_json_at "cd $SB/work && gh run rerun 9" "$ELSEWHERE")"; expect "E4: cd <clone> && gh run rerun (no --repo) is gated" 2 "needs an operator approval"
run require-ci-approval.sh "$(bash_json_at "cd $SB/work && git push origin HEAD:refs/heads/ci/probe" "$ELSEWHERE")"; expect "E4: cd <clone> && git push to a throwaway branch is gated" 2 "push-throwaway"
run require-ci-approval.sh "$(bash_json_at "cd '$SB/work' && gh workflow run ci.yml" "$ELSEWHERE")"; expect "E4: a quoted cd target is followed" 2
run require-ci-approval.sh "$(bash_json_at "gh run rerun 9" "$ELSEWHERE")"; expect "E4: without the cd the repository is unknown and the rerun is gated too" 2
run require-ci-approval.sh "$(bash_json_at "cd $ELSEWHERE && gh run rerun 9" "$SB/work")"; expect "E4: a cd away from the clone leaves the repository (not a git repo, so unknown and gated)" 2
run require-draft-pr.sh "$(bash_json_at "cd $SB/work && gh pr create --title x --body b" "$ELSEWHERE")"; expect "E1: cd <clone> && gh pr create is gated" 2 "open PRs as drafts"
rm -rf "$ELSEWHERE"

finish
