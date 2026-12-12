#!/bin/bash
# _lib-ci-approval.sh -- CI usage guard config and human-approval records (#529, AgDR-0106).
#
# Every exception to a CI guard hook goes through one record, written only by the PostToolUse
# recorder record-ci-approval.sh after the operator picks "Approve CI run" in an AskUserQuestion
# menu. No hook reads an environment variable or an inline assignment as an exception. A guard that
# blocks the model's own writes to the record directory is a text-match backstop (AgDR-0104,
# AgDR-0234). The record has the trust level of a typed marker.
#
# Question shape (the whole string, one line, no spaces inside the scope):
#   Approve CI <action> for <owner>/<repo> <scope>?
# Scopes: a branch (push-throwaway, workflow-change), a run id (rerun), a workflow (dispatch),
# #<PR> or #<PR>@<40-hex head sha> (PR actions), a comma list of config keys (budget-change).
#
# Sourced. Not executed.

[ -n "${_LIB_CI_APPROVAL_SOURCED:-}" ] && return 0
_LIB_CI_APPROVAL_SOURCED=1

_CI_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# The ops root is the directory that holds this hooks directory's .claude. Hooks run from the
# ops fork, so the path comes from the file location, never from the command being judged.
ci_ops_root() {
  (cd "$_CI_LIB_DIR/../.." && pwd -P)
}

ci_config_path() { printf '%s/.claude/ci-budget.json' "$(ci_ops_root)"; }

# ci_cfg <jq filter> : print the raw value, empty when absent. Fails when the file is unreadable.
ci_cfg() {
  local f
  f=$(ci_config_path)
  [ -r "$f" ] || return 1
  jq -r "$1 // empty" "$f" 2>/dev/null
}

# ci_require_config : the guard config decides whether a hook applies at all.
#   absent                       -> the hook is a no-op (exit 0): an adopter without the config is not guarded.
#                                   Exception: git tracks the file and it is missing, so it was deleted: block
#   present but not a JSON object -> block: a guard with a broken config must not silently stop guarding
#   valid                        -> return, the hook goes on
ci_require_config() {
  local f
  f=$(ci_config_path)
  if [ ! -e "$f" ]; then
    # Absent is a no-op, unless git tracks the file: a tracked config that is missing was deleted.
    git -C "$(ci_ops_root)" ls-files --error-unmatch .claude/ci-budget.json >/dev/null 2>&1 || exit 0
    ci_block config "the CI guard config .claude/ci-budget.json is tracked by git but missing from the working tree." "Restore it (git checkout -- .claude/ci-budget.json). Deleting the config does not turn the guards off."
  fi
  if [ ! -r "$f" ] || ! jq -e 'type == "object"' "$f" >/dev/null 2>&1; then
    ci_block config "the CI guard config .claude/ci-budget.json exists but cannot be read as a JSON object." "Fix the file. A guard whose config is broken fails closed. Removing the file turns the guards off."
  fi
  return 0
}

ci_cfg_has() { # <jq filter> : true when the value exists and is not null/false
  local f
  f=$(ci_config_path)
  [ -r "$f" ] || return 1
  jq -e "$1" "$f" >/dev/null 2>&1
}

ci_repo_managed() { # <owner/repo>
  local f
  f=$(ci_config_path)
  [ -r "$f" ] || return 1
  jq -e --arg r "$1" '(.repos // []) | index($r) != null' "$f" >/dev/null 2>&1
}

ci_approval_dir() { printf '%s/.claude/session/ci-approvals' "$(ci_ops_root)"; }
ci_approval_log() { printf '%s/.claude/session/ci-approvals.log' "$(ci_ops_root)"; }

ci_now() { date -u +%s; }

ci_approval_log_line() { # <message>
  local f
  f=$(ci_approval_log)
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >>"$f" 2>/dev/null || true
}

ci_approval_actions() { jq -r '.approvals.actions // {} | keys[]' "$(ci_config_path)" 2>/dev/null; }

ci_approval_valid_action() { ci_approval_actions | grep -qx -- "$1"; }

# ci_approval_parse <question> : print action, repo, scope on three lines. Return 1 on no match.
ci_approval_parse() {
  local q="$1" out
  [ -n "$q" ] || return 1
  case "$q" in *$'\n'*) return 1 ;; esac
  out=$(printf '%s\n' "$q" | sed -nE \
    's/^Approve CI ([a-z]+(-[a-z]+)*) for ([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+) ([^ ?]+)\?$/\1|\3|\4/p')
  [ -n "$out" ] || return 1
  printf '%s\n' "${out%%|*}"
  out=${out#*|}
  printf '%s\n%s\n' "${out%%|*}" "${out#*|}"
}

ci_approval_label() { printf '%s' "Approve CI run"; }

_ci_rec_field() { # <file> <key>
  local line
  line=$(grep -E "^$2=" "$1" 2>/dev/null | head -1) || true
  printf '%s' "${line#"$2="}"
}

# ci_approval_write <action> <repo> <scope> : create a record. Used by the recorder only.
ci_approval_write() {
  local action="$1" repo="$2" scope="$3" dir id now hours expires single
  ci_approval_valid_action "$action" || return 1
  printf '%s' "$scope" | grep -Eq '^[A-Za-z0-9_.,#@/:-]+$' || return 1
  dir=$(ci_approval_dir)
  mkdir -p "$dir" || return 1
  now=$(ci_now)
  hours=$(ci_cfg ".approvals.actions[\"$action\"].expiry_hours // .approvals.default_expiry_hours // 4") || hours=4
  expires=$((now + hours * 3600))
  single=1
  if ci_cfg_has ".approvals.actions[\"$action\"].single_use == false"; then single=0; fi
  id="$now-$$-$RANDOM"
  {
    printf 'action=%s\n' "$action"
    printf 'repo=%s\n' "$repo"
    printf 'scope=%s\n' "$scope"
    printf 'created_at=%s\n' "$now"
    printf 'expires_at=%s\n' "$expires"
    printf 'single_use=%s\n' "$single"
    printf 'used=0\n'
    printf 'uses=0\n'
    printf 'approved_by=user\n'
    printf 'approval_channel=menu\n'
  } >"$dir/$id.rec" || return 1
  ci_approval_log_line "grant action=$action repo=$repo scope=$scope expires_at=$expires id=$id"
  return 0
}

# ci_approval_find <action> <repo> <scope> : print the path of a valid record. Return 1 when none.
# Valid: same action, repo and scope, not expired, and (not single-use, or not yet used).
ci_approval_find() {
  local action="$1" repo="$2" scope="$3" dir f now
  dir=$(ci_approval_dir)
  [ -d "$dir" ] || return 1
  now=$(ci_now)
  for f in "$dir"/*.rec; do
    [ -f "$f" ] || continue
    [ "$(_ci_rec_field "$f" approval_channel)" = menu ] || continue
    [ "$(_ci_rec_field "$f" action)" = "$action" ] || continue
    [ "$(_ci_rec_field "$f" repo)" = "$repo" ] || continue
    [ "$(_ci_rec_field "$f" scope)" = "$scope" ] || continue
    [ "$(_ci_rec_field "$f" expires_at)" -gt "$now" ] 2>/dev/null || continue
    if [ "$(_ci_rec_field "$f" single_use)" = 1 ] && [ "$(_ci_rec_field "$f" used)" != 0 ]; then continue; fi
    printf '%s' "$f"
    return 0
  done
  return 1
}

# ci_approval_reserve <action> <repo> <scope> : find a record and spend it before the action runs.
# A lock directory makes the spend atomic, so `A && A` cannot use one record twice.
ci_approval_reserve() {
  local f lock uses
  f=$(ci_approval_find "$1" "$2" "$3") || return 1
  lock="$f.lock"
  mkdir "$lock" 2>/dev/null || return 1
  # Re-check under the lock.
  if [ "$(_ci_rec_field "$f" single_use)" = 1 ] && [ "$(_ci_rec_field "$f" used)" != 0 ]; then
    rmdir "$lock" 2>/dev/null
    return 1
  fi
  uses=$(_ci_rec_field "$f" uses)
  uses=$((uses + 1))
  sed -e "s/^used=.*/used=1/" -e "s/^uses=.*/uses=$uses/" "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  rmdir "$lock" 2>/dev/null
  ci_approval_log_line "use action=$1 repo=$2 scope=$3 uses=$uses"
  return 0
}

# ci_approval_release_branch <repo> <branch> : end every workflow-change record for a merged PR
# or a deleted branch.
ci_approval_release_branch() {
  local repo="$1" branch="$2" dir f n=0
  dir=$(ci_approval_dir)
  [ -d "$dir" ] || return 0
  for f in "$dir"/*.rec; do
    [ -f "$f" ] || continue
    [ "$(_ci_rec_field "$f" action)" = workflow-change ] || continue
    [ "$(_ci_rec_field "$f" repo)" = "$repo" ] || continue
    [ "$(_ci_rec_field "$f" scope)" = "$branch" ] || continue
    rm -f "$f" && n=$((n + 1))
  done
  [ "$n" -eq 0 ] || ci_approval_log_line "end action=workflow-change repo=$repo scope=$branch removed=$n"
  return 0
}

# ci_block <hook> <message> <hint> : print a block message and exit 2.
ci_block() {
  printf 'BLOCKED: %s\n%s\n' "$2" "${3:-}" >&2
  exit 2
}

ci_approval_hint() { # <action> <repo> <scope>
  printf 'Only the operator can grant this. Ask them to run: /approve-ci-run %s %s %s\n' "$1" "$2" "$3"
}
