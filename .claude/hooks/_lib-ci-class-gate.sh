#!/bin/bash
# _lib-ci-class-gate.sh -- CI class gate for merges (P3) and review spawns (R1) (#529, AgDR-0106).
#
# The class rules are DATA in the repository's .github/ci-policy.json, read from the PR's BASE
# branch through the read-only API. This library evaluates the globs with ApexYard-owned code.
# It never runs a script from the repository under review (me2resh/apexyard AgDR-0173, AgDR-0115).
# Both functions act only on repositories listed in .claude/ci-budget.json "repos".
#
# Needs: gh, jq. Sourced. Not executed.
#
#   ci_class_gate_merge <owner/repo> <pr>
#       Return 0 allow, 3 not applicable (no-op), 1 block. Reasons go to stderr.
#   ci_fast_tier_state <owner/repo> <pr> <head sha>
#       Print "green", "pending", "not-green", "noop" or "error", then one "<job>=<state>" line per
#       needed fast job. Return 0 always.

[ -n "${_LIB_CI_CLASS_GATE_SOURCED:-}" ] && return 0
_LIB_CI_CLASS_GATE_SOURCED=1

_CI_CG_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$_CI_CG_DIR/_lib-ci-approval.sh"

_cg_err() { printf 'BLOCKED: %s\n' "$*" >&2; }

# glob -> anchored extended regex. Same subset as .github/scripts/ci-classify.sh in the repository.
ci_glob_regex() {
  local g="$1"
  g=$(printf '%s' "$g" | sed -e 's/[.+?(){}^$|\\]/\\&/g' -e 's/\[/\\[/g' -e 's/\]/\\]/g')
  g=${g//\*\*\//@@DIR@@}
  g=${g//\*\*/@@ANY@@}
  g=${g//\*/[^/]*}
  g=${g//@@DIR@@/(.*/)?}
  g=${g//@@ANY@@/.*}
  printf '^%s$' "$g"
}

# ci_path_matches <path> <glob>...
ci_path_matches() {
  local path="$1" g re
  shift
  for g in "$@"; do
    re=$(ci_glob_regex "$g")
    [[ "$path" =~ $re ]] && return 0
  done
  return 1
}

# ci_policy_read <repo> <ref> : print the policy file. Return 3 when the file does not exist, 1 on
# any other failure or when it is not valid JSON.
ci_policy_read() {
  local repo="$1" ref="$2" path out err rc
  path=$(ci_cfg '.ci_class_gate.policy_path') || return 1
  [ -n "$path" ] || path=".github/ci-policy.json"
  err=$(mktemp 2>/dev/null) || return 1
  out=$(gh api -H 'Accept: application/vnd.github.raw+json' "repos/$repo/contents/$path?ref=$ref" 2>"$err")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -qE 'HTTP 404|Not Found' "$err"; then rm -f "$err"; return 3; fi
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  printf '%s' "$out" | jq -e 'type == "object" and (.classes | type == "object") and (.jobs | type == "object")' >/dev/null 2>&1 || return 1
  printf '%s' "$out"
}

# ci_pr_files <repo> <pr> <changed_files> : print every touched path (new and previous), one per
# line. Read every page. Return 1 when the API fails or fewer files come back than the PR reports.
ci_pr_files() {
  local repo="$1" pr="$2" want="$3" out n
  out=$(gh api --paginate "repos/$repo/pulls/$pr/files?per_page=100" \
    --jq '.[] | "F\t" + .filename, (if .previous_filename then "P\t" + .previous_filename else empty end)' 2>/dev/null) || return 1
  n=$(printf '%s\n' "$out" | grep -c '^F	' || true)
  if [ "$n" -lt "$want" ] 2>/dev/null; then return 1; fi
  printf '%s\n' "$out" | cut -f2-
}

# ci_class_flags <policy json> <files on stdin> : print full=, manifest=, docs_only= lines.
ci_class_flags() {
  local policy="$1" path total=0 non_docs=0 manifest=false g
  local -a docs=() man=() notdocs=()
  while IFS= read -r g; do [ -n "$g" ] && docs+=("$g"); done <<<"$(printf '%s' "$policy" | jq -r '.classes["docs-only"].globs[]?')"
  # not_globs: Markdown files that unit tests read. They match a docs-only glob but are full.
  while IFS= read -r g; do [ -n "$g" ] && notdocs+=("$g"); done <<<"$(printf '%s' "$policy" | jq -r '.classes["docs-only"].not_globs[]?')"
  while IFS= read -r g; do [ -n "$g" ] && man+=("$g"); done <<<"$(printf '%s' "$policy" | jq -r '.classes.manifest.globs[]?')"
  while IFS= read -r path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    total=$((total + 1))
    if [ "${#docs[@]}" -eq 0 ] || ! ci_path_matches "$path" "${docs[@]}" \
      || { [ "${#notdocs[@]}" -gt 0 ] && ci_path_matches "$path" "${notdocs[@]}"; }; then
      non_docs=$((non_docs + 1))
    fi
    if [ "${#man[@]}" -gt 0 ] && ci_path_matches "$path" "${man[@]}"; then manifest=true; fi
  done
  if [ "$total" -eq 0 ] || [ "$non_docs" -gt 0 ]; then printf 'full=true\ndocs_only=false\n'; else printf 'full=false\ndocs_only=true\n'; fi
  printf 'manifest=%s\n' "$manifest"
}

# ci_needed_jobs <policy json> <flags text> : print the needed job ids, one per line.
ci_needed_jobs() {
  local policy="$1" flags="$2"
  {
    printf '%s' "$policy" | jq -r '.always_jobs[]?'
    if printf '%s\n' "$flags" | grep -q '^docs_only=true'; then printf '%s' "$policy" | jq -r '.classes["docs-only"].jobs[]?'; fi
    if printf '%s\n' "$flags" | grep -q '^full=true'; then printf '%s' "$policy" | jq -r '.classes.full.jobs[]?'; fi
    if printf '%s\n' "$flags" | grep -q '^manifest=true'; then printf '%s' "$policy" | jq -r '.classes.manifest.jobs[]?'; fi
  } | sort -u
}

# ci_job_names <policy json> <ids on stdin> : map job ids to display names (an unknown id maps to itself).
ci_job_names() {
  local policy="$1" id
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    printf '%s' "$policy" | jq -r --arg i "$id" '.jobs[$i] // $i'
  done
}

# ci_ci_run_jobs <repo> <head sha> : print "<job name>\t<state>" for the latest attempt of the latest
# workflow run for the head (event pull_request). The first line is "RUN\t<run head sha>".
# state: the conclusion when the job completed, otherwise its status. Return 1 on an API failure,
# 4 when no run exists.
ci_ci_run_jobs() {
  local repo="$1" sha="$2" wf run_id run_sha runs
  wf=$(ci_cfg '.ci_class_gate.workflow_name') || return 1
  [ -n "$wf" ] || wf=CI
  runs=$(gh api "repos/$repo/actions/runs?head_sha=$sha&event=pull_request&per_page=100" 2>/dev/null) || return 1
  run_id=$(printf '%s' "$runs" | jq -r --arg w "$wf" '[.workflow_runs[]? | select(.name == $w)] | sort_by(.run_number) | last | .id // empty') || return 1
  [ -n "$run_id" ] || return 4
  run_sha=$(printf '%s' "$runs" | jq -r --arg id "$run_id" '.workflow_runs[] | select((.id | tostring) == $id) | .head_sha')
  printf 'RUN\t%s\n' "$run_sha"
  gh api "repos/$repo/actions/runs/$run_id/jobs?filter=latest&per_page=100" \
    --jq '.jobs[] | .name + "\t" + (if .status == "completed" then (.conclusion // "unknown") else .status end)' 2>/dev/null || return 1
}

ci_pr_meta() { # <repo> <pr> : print headRefOid, baseRefName, isDraft, changedFiles, headRefName (5 lines)
  gh pr view "$2" --repo "$1" --json headRefOid,baseRefName,isDraft,changedFiles,headRefName \
    --jq '.headRefOid, .baseRefName, (.isDraft | tostring), (.changedFiles | tostring), .headRefName' 2>/dev/null
}

# ci_class_gate_merge <repo> <pr>
ci_class_gate_merge() {
  local repo="$1" pr="$2" meta head base draft changed bpol hpol rc files flags
  local needed required removed added names rjobs r_sha line name st
  local need_policy_rec=0 need_ci_rec=0 problems=""
  if ! ci_repo_managed "$repo"; then
    printf 'WARN: CI class gate skipped: %s is not a managed repository.\n' "$repo" >&2
    return 3
  fi
  meta=$(ci_pr_meta "$repo" "$pr") || { _cg_err "CI class gate cannot read PR $repo#$pr."; return 1; }
  head=$(printf '%s\n' "$meta" | sed -n 1p); base=$(printf '%s\n' "$meta" | sed -n 2p)
  draft=$(printf '%s\n' "$meta" | sed -n 3p); changed=$(printf '%s\n' "$meta" | sed -n 4p)
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] && [ -n "$base" ] && [[ "$changed" =~ ^[0-9]+$ ]] \
    || { _cg_err "CI class gate got an unreadable PR record for $repo#$pr."; return 1; }
  bpol=$(ci_policy_read "$repo" "$base"); rc=$?
  if [ "$rc" -eq 3 ]; then return 3; fi
  if [ "$rc" -ne 0 ]; then _cg_err "the CI policy file on $base of $repo is unreadable or invalid. The class gate fails closed."; return 1; fi
  if [ "$draft" = true ]; then _cg_err "PR $repo#$pr is a draft. Mark it ready and let the full set run on the final head."; return 1; fi
  files=$(ci_pr_files "$repo" "$pr" "$changed") || { _cg_err "CI class gate could not read all $changed changed files of $repo#$pr (API failure, or the list is truncated)."; return 1; }
  flags=$(printf '%s\n' "$files" | ci_class_flags "$bpol")
  needed=$(ci_needed_jobs "$bpol" "$flags")

  # The head policy may only add requirements. A base job the head drops needs a record.
  removed=""
  hpol=$(ci_policy_read "$repo" "$head") || hpol=""
  if [ -n "$hpol" ]; then
    local hneeded
    hneeded=$(ci_needed_jobs "$hpol" "$flags")
    added=$(comm -13 <(printf '%s\n' "$needed") <(printf '%s\n' "$hneeded"))
    removed=$(comm -23 <(printf '%s\n' "$needed") <(printf '%s\n' "$hneeded"))
    required=$(printf '%s\n%s\n' "$needed" "$added" | grep -v '^$' | sort -u)
    names=$(printf '%s\n' "$required" | ci_job_names "$bpol")
    # a job id that only the head policy defines takes its name from the head policy
    local extra
    extra=$(printf '%s\n' "$added" | grep -v '^$' | ci_job_names "$hpol")
    names=$(printf '%s\n%s\n' "$names" "$extra" | grep -v '^$' | sort -u)
    if [ -n "$(printf '%s' "$removed" | tr -d '[:space:]')" ]; then
      need_policy_rec=1
      problems="$problems"$'\n'"- the PR's policy no longer requires: $(printf '%s' "$removed" | tr '\n' ' ')"
      # With a record bound to this head, the removed jobs are excused: the head's workflow no longer has
      # them, so the check runs cannot report them. Without the record the merge is blocked below.
      if ci_approval_find policy-job-change "$repo" "#$pr@$head" >/dev/null; then
        local removed_names kept="" n
        removed_names=$(printf '%s\n' "$removed" | ci_job_names "$bpol")
        while IFS= read -r n; do
          [ -n "$n" ] || continue
          case $'\n'"$removed_names"$'\n' in *$'\n'"$n"$'\n'*) ;; *) kept="$kept$n"$'\n' ;; esac
        done <<<"$names"
        names=$kept
      fi
    fi
  else
    names=$(printf '%s\n' "$needed" | ci_job_names "$bpol")
  fi

  # Protected files: workflows, policy, classifier, policy tests, local actions.
  local -a prot=()
  while IFS= read -r line; do [ -n "$line" ] && prot+=("$line"); done <<<"$(printf '%s' "$bpol" | jq -r '.protected_files[]?')"
  if [ "${#prot[@]}" -gt 0 ]; then
    local hits="" f
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if ci_path_matches "$f" "${prot[@]}"; then hits="$hits $f"; fi
    done <<<"$files"
    if [ -n "$hits" ]; then
      need_policy_rec=1
      problems="$problems"$'\n'"- the PR touches protected CI files:$hits"
    fi
  fi

  # CI results for the head.
  rjobs=$(ci_ci_run_jobs "$repo" "$head"); rc=$?
  local ci_bad=""
  if [ "$rc" -eq 4 ]; then
    ci_bad="no CI run exists for head ${head:0:12}"
  elif [ "$rc" -ne 0 ]; then
    _cg_err "CI class gate could not read the CI run for head ${head:0:12} of $repo#$pr."
    return 1
  else
    r_sha=$(printf '%s\n' "$rjobs" | sed -n '1s/^RUN\t//p')
    if [ "$r_sha" != "$head" ]; then ci_bad="the CI run belongs to $r_sha, not to head $head"; fi
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      st=$(printf '%s\n' "$rjobs" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }')
      if [ "$st" != success ]; then ci_bad="$ci_bad"$'\n'"  $name: ${st:-missing}"; fi
    done <<<"$names"
  fi
  if [ -n "$ci_bad" ]; then need_ci_rec=1; problems="$problems"$'\n'"- jobs the class needs are not success:$ci_bad"; fi

  [ -n "$problems" ] || return 0
  local blocked=0
  if [ "$need_ci_rec" = 1 ]; then
    if ! ci_approval_find merge-without-ci "$repo" "#$pr@$head" >/dev/null; then blocked=1; fi
  fi
  if [ "$need_policy_rec" = 1 ]; then
    if ! ci_approval_find policy-job-change "$repo" "#$pr@$head" >/dev/null; then blocked=1; fi
  fi
  if [ "$blocked" = 1 ]; then
    _cg_err "CI class gate: $repo#$pr at ${head:0:12} cannot merge.$problems"
    [ "$need_ci_rec" = 0 ] || printf '%s\n' "$(ci_approval_hint merge-without-ci "$repo" "#$pr@$head")" >&2
    [ "$need_policy_rec" = 0 ] || printf '%s\n' "$(ci_approval_hint policy-job-change "$repo" "#$pr@$head")" >&2
    return 1
  fi
  [ "$need_ci_rec" = 0 ] || ci_approval_reserve merge-without-ci "$repo" "#$pr@$head" || return 1
  [ "$need_policy_rec" = 0 ] || ci_approval_reserve policy-job-change "$repo" "#$pr@$head" || return 1
  return 0
}

# ci_fast_tier_state <repo> <pr> <head sha>
ci_fast_tier_state() {
  local repo="$1" pr="$2" sha="$3" meta base changed bpol rc files flags fastids needed names rjobs r_sha
  local name st verdict=green out=""
  if ! ci_repo_managed "$repo"; then echo noop; return 0; fi
  meta=$(ci_pr_meta "$repo" "$pr") || { echo error; echo "pr=unreadable"; return 0; }
  base=$(printf '%s\n' "$meta" | sed -n 2p); changed=$(printf '%s\n' "$meta" | sed -n 4p)
  bpol=$(ci_policy_read "$repo" "$base"); rc=$?
  if [ "$rc" -eq 3 ]; then echo noop; return 0; fi
  if [ "$rc" -ne 0 ]; then echo error; echo "policy=unreadable"; return 0; fi
  files=$(ci_pr_files "$repo" "$pr" "$changed") || { echo error; echo "files=truncated-or-unreadable"; return 0; }
  flags=$(printf '%s\n' "$files" | ci_class_flags "$bpol")
  needed=$(ci_needed_jobs "$bpol" "$flags")
  fastids=$(printf '%s' "$bpol" | jq -r '.tiers.fast[]?')
  # needed fast jobs: the fast list intersected with the class jobs, plus the always jobs that are fast-tier checks
  names=$(comm -12 <(printf '%s\n' "$needed") <(printf '%s\n' "$fastids" | sort -u) | ci_job_names "$bpol")
  names=$(printf '%s\n%s\n' "$names" "$(printf '%s' "$bpol" | jq -r '.jobs["ci-policy"] // empty')" | grep -v '^$' | sort -u)
  rjobs=$(ci_ci_run_jobs "$repo" "$sha"); rc=$?
  if [ "$rc" -eq 4 ]; then echo pending; echo "run=none-yet"; return 0; fi
  if [ "$rc" -ne 0 ]; then echo error; echo "run=unreadable"; return 0; fi
  r_sha=$(printf '%s\n' "$rjobs" | sed -n '1s/^RUN\t//p')
  if [ "$r_sha" != "$sha" ]; then echo not-green; echo "run=other-head"; return 0; fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    st=$(printf '%s\n' "$rjobs" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }')
    st=${st:-missing}
    out="$out$name=$st"$'\n'
    case "$st" in
      success) ;;
      queued|in_progress|waiting|pending|requested) [ "$verdict" = not-green ] || verdict=pending ;;
      *) verdict=not-green ;;
    esac
  done <<<"$names"
  printf '%s\n%s' "$verdict" "$out"
}
