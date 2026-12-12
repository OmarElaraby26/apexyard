---
name: approve-ci-run
description: Ask the operator to grant one CI usage exception (re-run, dispatch, throwaway push, push over budget, extra push round, ready without Rex, non-draft PR, workflow change, budget change, policy job change, review or merge while CI is down). Human-only.
disable-model-invocation: true
argument-hint: "<action> <owner/repo> <scope>"
effort: low
---

Writing: read docs/skills/shared/writing-rule.md before you write a durable artifact.

# /approve-ci-run: grant one CI exception

The CI usage guard hooks (#529, AgDR-0106) block spend that the operator has not approved. This skill is the only exception path. No hook reads an environment variable or an inline assignment as an exception.

## The one rule you must not break

Invoke only when the operator types this command. Never run it because a hook blocked you. Never write a record yourself: the record directory is protected, and the record has the trust level of a typed marker (AgDR-0234). The operator's menu selection is the approval. A plan-level "go" is not an approval.

## Actions and scopes

| Action | Scope | Single use | Blocks it lifts |
|--------|-------|------------|-----------------|
| `push-throwaway` | branch, for example `ci/x` | yes | E4: a push to a throwaway branch |
| `rerun` | run id | yes | E4: `gh run rerun` and the rerun endpoints |
| `dispatch` | workflow file or name | yes | E4: `gh workflow run` and the dispatch endpoint |
| `push-over-budget` | `#<PR>` or branch | yes | budget guard at or above `block_pct` |
| `push-extra-round` | `#<PR>` | yes | E3: a second push after a Rex verdict |
| `ready-without-rex` | `#<PR>@<head sha>` | yes | E2: mark ready without a Rex marker for the head |
| `create-non-draft` | branch | yes | E1: a PR that is not a draft |
| `workflow-change` | branch | no, until it expires, the PR merges or the branch is deleted | P2: edits to workflows, policy, classifier, policy tests |
| `budget-change` | comma list of config keys | yes | P2: an edit to `.claude/ci-budget.json` for those keys only |
| `policy-job-change` | `#<PR>@<head sha>` | yes | P3: a PR that touches a protected file or removes a required job |
| `review-without-ci` | `#<PR>@<head sha>` | yes | R1: a Rex spawn while the fast tier is not green |
| `merge-without-ci` | `#<PR>@<head sha>` | yes | P3: a merge while CI cannot reach success |

## Process

1. Parse `<action> <owner/repo> <scope>`. Stop and ask when any part is missing or the action is not in the table.
2. The scope has no spaces. For a PR action, read the live head SHA first (`gh pr view <N> --repo <owner/repo> --json headRefOid -q .headRefOid`) so the operator sees the exact head.
3. Ask one `AskUserQuestion` with exactly this question text and only these two options: `Approve CI run` and `Not yet`.

   `Approve CI <action> for <owner>/<repo> <scope>?`

4. Do nothing else. A PostToolUse hook writes the record when the operator selects `Approve CI run`. It expires after 4 hours (config `approvals`). Every grant and every use is logged in `.claude/session/ci-approvals.log`.
5. Tell the operator what was granted and that the next matching action spends it.

## Notes

- A record that an action spends is single-use. The hook reserves it before the action runs, so a failed action still costs the approval.
- A new push to a PR invalidates a record bound to the old head SHA.
- Rationale and the full list of guard hooks: `.claude/rules/ci-budget.md`.
