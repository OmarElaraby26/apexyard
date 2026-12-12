#!/bin/bash
# _lib-ci-usage.sh -- CI minutes used this billing period, from a pluggable source (#529, AgDR-0106).
#
# Sources (config usage_source):
#   github-actions  Sum the job times from the Actions API for runs created in the period. Each
#                   job rounds up to a whole minute when round_up_per_job is true (GitHub bills
#                   that way: https://docs.github.com/en/billing/reference/actions-minute-multipliers).
#                   Only jobs whose runner label is a key of runner_weights count, times the weight.
#   manual          One number in the file named by sources.manual.file (relative to the ops root).
# Period (config period): calendar-month-utc, the period GitHub documents for included usage
#   (https://docs.github.com/en/billing/concepts/billing-cycles). Other periods are not implemented.
#
# The reading is cached for cache_ttl_seconds in .claude/session/ci-budget-cache.json. A source
# error uses the last reading while it is younger than stale_max_age_seconds. Sourced.

[ -n "${_LIB_CI_USAGE_SOURCED:-}" ] && return 0
_LIB_CI_USAGE_SOURCED=1

_CI_US_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_CI_US_DIR/_lib-ci-approval.sh"

ci_usage_cache_path() { printf '%s/.claude/session/ci-budget-cache.json' "$(ci_ops_root)"; }

ci_period_start() { # print the period start as an ISO UTC timestamp
  case "$(ci_cfg '.period')" in
    calendar-month-utc|"") date -u +%Y-%m-01T00:00:00Z ;;
    *) return 1 ;;
  esac
}

# Sum one repository's minutes from the Actions API.
_ci_usage_github_actions() { # <repo> <period start>
  local repo="$1" start="$2" weights rounding ids id total=0 jobs
  weights=$(ci_cfg '.runner_weights | tojson') || return 1
  rounding=$(ci_cfg '.round_up_per_job')
  ids=$(gh api --paginate "repos/$repo/actions/runs?created=%3E%3D$start&per_page=100" --jq '.workflow_runs[].id' 2>/dev/null) || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    jobs=$(gh api --paginate "repos/$repo/actions/runs/$id/jobs?filter=all&per_page=100" \
      --jq '.jobs[] | select(.started_at != null and .completed_at != null) | [((.completed_at | fromdateiso8601) - (.started_at | fromdateiso8601)), (.labels | join(","))] | @tsv' 2>/dev/null) || return 1
    total=$(printf '%s\n' "$jobs" | awk -F'\t' -v w="$weights" -v round="$rounding" -v t="$total" '
      BEGIN { gsub(/[{}"]/, "", w); n = split(w, kv, ","); for (i = 1; i <= n; i++) { split(kv[i], p, ":"); gsub(/ /, "", p[1]); gsub(/ /, "", p[2]); wt[p[1]] = p[2] } }
      NF >= 2 {
        weight = ""; m = split($2, labels, ",")
        for (j = 1; j <= m; j++) if (labels[j] in wt) { weight = wt[labels[j]]; break }
        if (weight == "") next
        sec = $1 + 0; if (sec < 0) sec = 0
        mins = sec / 60
        if (round == "true") { mi = int(mins); if (mins > mi) mi = mi + 1; mins = mi }
        t += mins * weight
      }
      END { printf "%.4f", t }')
  done <<<"$ids"
  printf '%s' "$total"
}

_ci_usage_manual() {
  local f
  f=$(ci_cfg '.sources.manual.file') || return 1
  case "$f" in /*) ;; *) f="$(ci_ops_root)/$f" ;; esac
  [ -r "$f" ] || return 1
  head -n1 "$f" | grep -Eo '^[0-9]+(\.[0-9]+)?' || return 1
}

# ci_usage_minutes <repo> : print the used minutes and set CI_USAGE_VALUE (call it without a command
# substitution to keep CI_USAGE_NOTE). Return 1 when unknown (no source answer and no
# usable cache). Sets CI_USAGE_NOTE to a short text about the reading's age or source problem.
ci_usage_minutes() {
  local repo="$1" cache now at val ttl stale age src start
  export CI_USAGE_NOTE=""
  export CI_USAGE_VALUE=""
  cache=$(ci_usage_cache_path)
  now=$(ci_now)
  ttl=$(ci_cfg '.cache_ttl_seconds'); ttl=${ttl:-600}
  stale=$(ci_cfg '.stale_max_age_seconds'); stale=${stale:-3600}
  start=$(ci_period_start) || return 1
  if [ -r "$cache" ]; then
    at=$(jq -r --arg r "$repo" --arg s "$start" 'select(.repo == $r and .period_start == $s) | .at // empty' "$cache" 2>/dev/null)
    val=$(jq -r --arg r "$repo" --arg s "$start" 'select(.repo == $r and .period_start == $s) | .minutes // empty' "$cache" 2>/dev/null)
    if [ -n "$at" ] && [ -n "$val" ] && [ $((now - at)) -lt "$ttl" ]; then export CI_USAGE_VALUE="$val"; printf '%s' "$val"; return 0; fi
  fi
  src=$(ci_cfg '.usage_source')
  case "${src:-github-actions}" in
    github-actions) val=$(_ci_usage_github_actions "$repo" "$start") || val="" ;;
    manual) val=$(_ci_usage_manual) || val="" ;;
    *) val="" ;;
  esac
  if [ -n "$val" ]; then
    mkdir -p "$(dirname "$cache")" 2>/dev/null
    jq -n --arg r "$repo" --arg s "$start" --argjson at "$now" --argjson m "$val" --arg src "${src:-github-actions}" \
      '{repo:$r, period_start:$s, at:$at, minutes:$m, source:$src}' >"$cache" 2>/dev/null || true
    export CI_USAGE_VALUE="$val"
    printf '%s' "$val"
    return 0
  fi
  if [ -r "$cache" ]; then
    at=$(jq -r --arg r "$repo" --arg s "$start" 'select(.repo == $r and .period_start == $s) | .at // empty' "$cache" 2>/dev/null)
    val=$(jq -r --arg r "$repo" --arg s "$start" 'select(.repo == $r and .period_start == $s) | .minutes // empty' "$cache" 2>/dev/null)
    if [ -n "$at" ] && [ -n "$val" ] && [ $((now - at)) -lt "$stale" ]; then
      age=$((now - at))
      export CI_USAGE_NOTE="the usage source failed, using a reading ${age}s old"
      export CI_USAGE_VALUE="$val"
      printf '%s' "$val"
      return 0
    fi
  fi
  return 1
}
