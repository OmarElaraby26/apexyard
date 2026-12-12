#!/bin/bash
# Tests for the usage reading and the budget guard block-ci-budget.sh (#529).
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
START=$(date -u +%Y-%m-01T00:00:00Z)

# Two runs. Each has a 61 s job (2 billed minutes), a 30 s job (1) and a self-hosted job (not counted): 3 minutes a run.
route "actions/runs?created=" runs.txt $'101 completed 1\n102 completed 1\n'
route "actions/runs/101/jobs" jobs.txt $'61\tubuntu-latest\n30\tubuntu-latest\n600\tself-hosted\n'
route "actions/runs/102/jobs" jobs2.txt $'61\tubuntu-latest\n30\tubuntu-latest\n600\tself-hosted\n'

usage() { ( . "$L/_lib-ci-usage.sh"; ci_usage_minutes "$REPO"; echo " rc=$? note=${CI_USAGE_NOTE:-}" ) 2>&1; }
cache="$SB/.claude/session/ci-budget-cache.json"

out=$(usage)
case "$out" in "6.0000 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "usage rounds each job up and counts only weighted runners (6 minutes)" 0
[ -f "$cache" ]; RC=$?; ERR=""; expect "the reading is cached" 0
calls=$(wc -l <"$SB/gh/calls.log")
usage >/dev/null
[ "$(wc -l <"$SB/gh/calls.log")" = "$calls" ]; RC=$?; ERR=""; expect "a fresh cache makes no API call" 0

cfg '.round_up_per_job = false'
rm -f "$cache"
out=$(usage)
case "$out" in "3.03"*" rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "without round-up the minutes are exact (about 3.03)" 0
cfg '.round_up_per_job = true'

cfg '.runner_weights = {"ubuntu-latest": 2.0}'
rm -f "$cache"
out=$(usage)
case "$out" in "12.0000 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "a runner weight multiplies the minutes" 0
cfg '.runner_weights = {"ubuntu-latest": 1.0}'

# source failure: stale cache is used, then no reading
jq --argjson at "$(( $(date -u +%s) - 1000 ))" --arg s "$START" '.at = $at | .period_start = $s' "$cache" >"$cache.t" && mv "$cache.t" "$cache"
: >"$SB/gh/routes"; route "actions/runs?created=" runs.fail $'boom'
out=$(usage)
case "$out" in *"rc=0 note=the usage source failed, using a reading "*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "a failed source falls back to a cache younger than stale_max_age" 0
jq --argjson at "$(( $(date -u +%s) - 99999 ))" '.at = $at' "$cache" >"$cache.t" && mv "$cache.t" "$cache"
out=$(usage)
case "$out" in *"rc=1"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "a failed source with an old cache is unknown" 0

# manual source
cfg '.usage_source = "manual"'
printf '1500\n' >"$SB/.claude/session/ci-usage.txt"
rm -f "$cache"
out=$(usage)
case "$out" in "1500 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "the manual source reads the file" 0
cfg '.usage_source = "github-actions"'

# ---- a re-run keeps its run id: the new attempt's jobs are counted -------------------------------------
# Run 101 is cached as completed (attempt 1). It is re-run: still running as attempt 2, then completed with
# more jobs. The total must grow, never stay at the cached value.
: >"$SB/gh/routes"
route "actions/runs?created=" runsA $'101 completed 1\n'
route "actions/runs/101/jobs" jobsA $'61\tubuntu-latest\n'
rm -f "$cache"; rm -rf "$SB/.claude/session/ci-usage-runs"
out=$(usage); case "$out" in "2.0000 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "re-run: attempt 1 counts 2 minutes" 0
: >"$SB/gh/routes"
route "actions/runs?created=" runsB $'101 in_progress 2\n'
route "actions/runs/101/jobs" jobsB $'61\tubuntu-latest\n61\tubuntu-latest\n'
rm -f "$cache"
out=$(usage); case "$out" in "4.0000 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "re-run: the running attempt 2 is counted at once (4 minutes)" 0
: >"$SB/gh/routes"
route "actions/runs?created=" runsC $'101 completed 2\n'
route "actions/runs/101/jobs" jobsC $'61\tubuntu-latest\n61\tubuntu-latest\n61\tubuntu-latest\n'
rm -f "$cache"
out=$(usage); case "$out" in "6.0000 rc=0"*) RC=0 ;; *) RC=1 ;; esac; ERR="$out"; expect "re-run: the completed attempt 2 is fetched, not read from the attempt 1 cache (6 minutes)" 0
before=$(grep -c 'runs/101/jobs' "$SB/gh/calls.log")
rm -f "$cache"; usage >/dev/null
[ "$(grep -c 'runs/101/jobs' "$SB/gh/calls.log")" = "$before" ]; RC=$?; ERR="jobs calls before $before"; expect "a completed attempt is never fetched again" 0
: >"$SB/gh/routes"
route "actions/runs?created=" runs.txt $'101 completed 1\n102 completed 1\n'
route "actions/runs/101/jobs" jobs.txt $'61\tubuntu-latest\n30\tubuntu-latest\n600\tself-hosted\n'
route "actions/runs/102/jobs" jobs2.txt $'61\tubuntu-latest\n30\tubuntu-latest\n600\tself-hosted\n'
rm -f "$cache"; rm -rf "$SB/.claude/session/ci-usage-runs"

# ---- the guard ------------------------------------------------------------------------------
set_usage() { # <minutes> : seed a fresh cache
  jq -n --arg r "$REPO" --arg s "$START" --argjson at "$(date -u +%s)" --argjson m "$1" '{repo:$r, period_start:$s, at:$at, minutes:$m, source:"x"}' >"$cache"
}
push="git push origin feat/x"
set_usage 100; run block-ci-budget.sh "$(bash_json "$push")"; expect "a push under warn_pct passes silently" 0
[ -z "$ERR" ]; RC=$?; ERR="$ERR"; expect "no warning under warn_pct" 0
set_usage 1600; run block-ci-budget.sh "$(bash_json "$push")"; expect "a push at warn_pct passes with a warning" 0 "80% warning line|warning line"
set_usage 1799; run block-ci-budget.sh "$(bash_json "$push")"; expect "a push just under block_pct passes" 0
set_usage 1800; run block-ci-budget.sh "$(bash_json "$push")"; expect "a push at block_pct is blocked" 2 "90% block line"
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr create --repo $REPO --draft --title x --body b")"; expect "a PR create at block_pct is blocked" 2
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr ready 5 --repo $REPO")"; expect "a PR ready at block_pct is blocked" 2
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr reopen 5 --repo $REPO")"; expect "a PR reopen at block_pct is blocked" 2
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr merge 5 --repo $REPO --squash")"; expect "a merge at block_pct is blocked" 2
set_usage 1800; run block-ci-budget.sh "$(bash_json "git push origin HEAD:refs/heads/ci/probe")"; expect "the budget guard leaves throwaway pushes to E4" 0
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh run rerun 9 --repo $REPO")"; expect "the budget guard leaves reruns to E4" 0
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr merge 5 --repo other/repo")"; expect "an unmanaged repository is ignored" 0
set_usage 1800; run block-ci-budget.sh "$(bash_json "echo 'git push origin feat/x'")"; expect "quoted prose is ignored" 0
grant push-over-budget "$REPO" feat/x
set_usage 1800; run block-ci-budget.sh "$(bash_json "$push")"; expect "a push-over-budget record lets one push through" 0 "Spending an approved"
set_usage 1800; run block-ci-budget.sh "$(bash_json "$push")"; expect "the record is single-use" 2
grant push-over-budget "$REPO" "#5"
set_usage 1800; run block-ci-budget.sh "$(bash_json "gh pr merge 5 --repo $REPO")"; expect "a record bound to the PR lets the merge through" 0
set_usage 2500; run block-ci-budget.sh "$(bash_json "$push")"; expect "over 100% is blocked too" 2

# unknown usage: warn and pass
rm -f "$cache"; : >"$SB/gh/routes"; route "actions/runs?created=" runs.fail $'boom'
run block-ci-budget.sh "$(bash_json "$push")"; expect "unknown usage warns and lets routine actions through" 0 "unknown"

# the config is read as data and fails closed when broken
set_usage 100
cfg '.budget_minutes = 0'
run block-ci-budget.sh "$(bash_json "$push")"; expect "an invalid budget fails closed" 2 "invalid budget"
cfg '.budget_minutes = 2000'
mv "$SB/.claude/ci-budget.json" "$SB/cfg.bak"
run block-ci-budget.sh "$(bash_json "$push")"; expect "an absent config is a no-op (test_ci_config_presence.sh covers a malformed one)" 0
mv "$SB/cfg.bak" "$SB/.claude/ci-budget.json"

# No environment variable is an exception.
set_usage 1800
ERR=$(CI_BUDGET_OVERRIDE=1 APEXYARD_CI_OVERRIDE=1 "$L/block-ci-budget.sh" <<<"$(bash_json "$push")" 2>&1 >/dev/null); RC=$?
expect "no environment variable lifts the block" 2
run block-ci-budget.sh "$(bash_json "CI_BUDGET_OVERRIDE=1 $push")"; expect "an inline assignment lifts nothing" 2

# ---- a leading cd sets the repository --------------------------------------------------------------
ELSEWHERE=$(mktemp -d)
set_usage 1800
run block-ci-budget.sh "$(bash_json_at "cd $SB/work && git push origin feat/x" "$ELSEWHERE")"; expect "budget: cd <clone> && git push is gated" 2 "90% block line"
run block-ci-budget.sh "$(bash_json_at "cd $SB/work && gh pr merge 5 --squash" "$ELSEWHERE")"; expect "budget: cd <clone> && gh pr merge is gated" 2 "90% block line"
run block-ci-budget.sh "$(bash_json_at "git push origin feat/x" "$ELSEWHERE")"; expect "budget: a push from outside any clone is not gated (no repository)" 0
rm -rf "$ELSEWHERE"

# ---- the read is bounded: a slow source yields unknown usage, never a hang -------------------------------
rm -f "$cache"; rm -rf "$SB/.claude/session/ci-usage-runs"
cfg '.usage_deadline_seconds = 2'
: >"$SB/gh/routes"
route "actions/runs?created=" runsmany $'1 completed\n2 completed\n3 completed\n4 completed\n'
cat >"$SB/bin/gh" <<EOS
#!/bin/bash
echo "\$*" >>"$SB/gh/calls.log"
case "\$*" in
  *"actions/runs?created="*) cat "$SB/gh/runsmany"; exit 0 ;;
  *"/jobs?"*) sleep 30; exit 0 ;;
esac
exit 1
EOS
chmod +x "$SB/bin/gh"
s0=$(date +%s)
run block-ci-budget.sh "$(bash_json "git push origin feat/x")"
took=$(( $(date +%s) - s0 ))
expect "a slow usage source lets the routine push through with a warning" 0 "unknown"
[ "$took" -le 8 ]; RC=$?; ERR="took ${took}s"; expect "the slow source is cut off by the deadline (took ${took}s, limit 8s)" 0

finish
