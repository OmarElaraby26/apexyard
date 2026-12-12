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

# Sum one repository's minutes from the Actions API, within a hard time limit.
# Completed runs are cached permanently, one file per run id, so a later read fetches only runs it has
# not seen and the runs that were still running. The jobs of the missing runs are fetched in parallel.
# When the deadline (config usage_deadline_seconds) ends the fetch before every run has a result, the
# progress stays on disk and the reading is unknown (return 1): routine actions then continue with a
# warning (design M4), and a later call finishes the job. A cold read of a busy month takes a few calls.
_ci_usage_github_actions() { # <repo> <period start>
  local repo="$1" start="$2" weights rounding deadline parallel slug key dir list line id st total missing=0
  weights=$(ci_cfg '.runner_weights | tojson') || return 1
  # ci_cfg cannot return false (jq's // treats it as empty), so ask for it explicitly.
  rounding=true
  ci_cfg_has '.round_up_per_job == false' && rounding=false
  deadline=$(ci_cfg '.usage_deadline_seconds'); deadline=${deadline:-20}
  parallel=$(ci_cfg '.usage_parallel'); parallel=${parallel:-6}
  slug=$(printf '%s' "$repo" | tr '/' '_')
  key=$(printf '%s%s' "$weights" "$rounding" | cksum | cut -d' ' -f1)
  dir="$(ci_ops_root)/.claude/session/ci-usage-runs/${slug}-${start%%T*}-$key"
  mkdir -p "$dir" 2>/dev/null || return 1
  rm -f "$dir"/*.live "$dir"/*.tmp.* 2>/dev/null

  # One time budget for the whole read: the run list and the job fetches share it.
  local t0=$SECONDS left
  list=$(timeout -k 1 "$deadline" gh api --paginate "repos/$repo/actions/runs?created=%3E%3D$start&per_page=100" \
    --jq '.workflow_runs[] | "\(.id) \(.status) \(.run_attempt // 1)"' 2>/dev/null) || return 1
  [ -n "$list" ] || { printf '0'; return 0; }

  # Runs with no cached result, and runs that are not completed (their minutes can still grow).
  # A re-run keeps its run id and raises run_attempt, so a result is keyed by id and attempt. The jobs of a
  # run are fetched with filter=all, which returns every attempt, so the newest attempt's file counts them all.
  local todo="" att
  while read -r id st att; do
    [ -n "$id" ] || continue
    att=${att:-1}
    if [ "$st" != completed ] || [ ! -f "$dir/$id-$att" ]; then todo="$todo$id $st $att"$'\n'; fi
  done <<<"$list"
  left=$((deadline - (SECONDS - t0)))
  [ "$left" -ge 1 ] || left=1
  if [ -n "$todo" ]; then
    printf '%s' "$todo" | CI_REPO="$repo" CI_DIR="$dir" CI_WEIGHTS="$weights" CI_ROUND="$rounding" \
      timeout -k 1 "$left" xargs -P "$parallel" -n 3 bash "$_CI_US_DIR/_ci-usage-run.sh" >/dev/null 2>&1
  fi

  total=0
  while read -r id st att; do
    [ -n "$id" ] || continue
    att=${att:-1}
    if [ "$st" = completed ] && [ -f "$dir/$id-$att" ]; then line=$(cat "$dir/$id-$att")
    elif [ -f "$dir/$id-$att.live" ]; then line=$(cat "$dir/$id-$att.live")
    else missing=$((missing + 1)); continue; fi
    total=$(awk -v a="$total" -v b="$line" 'BEGIN { printf "%.4f", a + b }')
  done <<<"$list"
  [ "$missing" -eq 0 ] || return 1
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
