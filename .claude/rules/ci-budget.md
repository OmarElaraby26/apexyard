# CI usage guard

<!-- When this template creates an artifact, use the controlled technical writing profile in .claude/rules/writing-standard.md. -->

Load this rule when a hook blocks a CI-spending action in a managed repository (#529, AgDR-0106 of OmarElaraby26/marketplace). It explains the blocks. It adds no obligation that a hook does not enforce.

Config: `.claude/ci-budget.json`. The list of managed repositories is its `repos` key. The budget is 2,000 minutes a month on the GitHub Free plan ($12 included, $0.006 a Linux minute; calendar month in UTC; each job rounds up to a whole minute). GitHub blocks usage once the included amount is used. A payment method without a budget limit removes that stop.

| Hook | Blocks | Exception (human only) |
|------|--------|------------------------|
| `block-ci-budget.sh` | A push, PR create, ready, reopen or merge at or above `block_pct` (90). It warns at `warn_pct` (80). | `/approve-ci-run push-over-budget` |
| `require-ci-approval.sh` (E4) | A re-run, a workflow dispatch, a push to a `ci/*` branch | `rerun`, `dispatch`, `push-throwaway` |
| `require-draft-pr.sh` (E1) | A PR that is not a draft | `create-non-draft` |
| `block-unreviewed-ready.sh` (E2) | Mark ready without a Rex marker for the head SHA | `ready-without-rex` |
| `limit-pr-pushes.sh` (E3) | A second push after a Rex verdict, before a new verdict | `push-extra-round` |
| `block-ci-policy-edits.sh` (P2) | Edits to workflows, the policy file, the classifier, the policy tests, local actions, and `.claude/ci-budget.json` | `workflow-change`, `budget-change` |
| `block-merge-on-class-gate.sh` (P3) | A merge when a job the change class needs is not `success` on the head, or the PR touches a protected file | `merge-without-ci`, `policy-job-change` |
| `require-green-fast-tier.sh` (R1) | A Rex spawn while the fast tier is not green on the head | `review-without-ci` |
| `block-privileged-escalation.sh` | `--no-verify`, `HUSKY=0`, a `core.hooksPath` override on a git command | none for agents |

Rules for agents:

- Open PRs as drafts. Mark them ready after Rex approves.
- Run lint, typecheck and unit tests locally first (the pre-push hook of #486 does it).
- Push once per meaningful step. Never push throwaway branches or re-run CI without an operator approval.
- Never write an approval record. The operator grants one through `/approve-ci-run`. No environment variable or inline assignment is an exception.

The config decides whether the guards apply:

- No `.claude/ci-budget.json` means no guard: every hook is a no-op, so an adopter without the file is never blocked. Deleting the file in a fork where git does not track it turns the guards off.
- In a fork where git tracks the file, a missing file counts as broken and the hooks block until it is restored. A file that exists but is not a JSON object fails closed too.
- Editing the config needs a single-use `budget-change` record for exactly the changed keys. A Bash write to it is blocked.

The usage read has a hard time limit (`usage_deadline_seconds`, 20 by default), far below the dispatcher's 75 seconds. Completed runs are cached for good, one file per run, so only new and running runs are fetched. A read that the limit cuts off counts as unknown usage: routine actions continue with a warning, and the next call continues the read. Only runner labels listed in `runner_weights` count, which here is GitHub-hosted `ubuntu-latest`. Self-hosted jobs (Avrea) are not billed by GitHub and are not counted.

These hooks read the text of Claude Code Bash commands. Terminal pushes, the web UI and MCP tools are not covered (AgDR-0104). The provider limit is the final stop.
