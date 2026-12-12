#!/bin/bash
# _ci-usage-run.sh <run id> <run status> <run attempt> -- weighted CI minutes of ONE workflow run (#529, AgDR-0106).
# Helper of _lib-ci-usage.sh, started in parallel by xargs. Environment: CI_REPO, CI_DIR, CI_WEIGHTS
# (JSON object of runner label to weight), CI_ROUND (true or false).
#
# A completed attempt never changes, so its minutes are cached permanently in $CI_DIR/<id>-<attempt>. An
# attempt that is still running is written to $CI_DIR/<id>-<attempt>.live and read again next time. A failed fetch writes nothing.
id="$1"
status="$2"
attempt="$3"
case "$attempt" in *[!0-9]*|'') exit 1 ;; esac
case "$id" in *[!0-9]*|'') exit 1 ;; esac
: "${CI_REPO:?}" "${CI_DIR:?}" "${CI_WEIGHTS:?}"

jobs=$(gh api --paginate "repos/$CI_REPO/actions/runs/$id/jobs?filter=all&per_page=100" \
  --jq '.jobs[] | select(.started_at != null and .completed_at != null) | [((.completed_at | fromdateiso8601) - (.started_at | fromdateiso8601)), (.labels | join(","))] | @tsv' 2>/dev/null) || exit 1

minutes=$(printf '%s\n' "$jobs" | awk -F'\t' -v w="$CI_WEIGHTS" -v round="$CI_ROUND" '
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
  END { printf "%.4f", t + 0 }')
[ -n "$minutes" ] || exit 1

target="$CI_DIR/$id-$attempt"
[ "$status" = completed ] || target="$CI_DIR/$id-$attempt.live"
printf '%s' "$minutes" >"$target.tmp.$$" && mv "$target.tmp.$$" "$target"
