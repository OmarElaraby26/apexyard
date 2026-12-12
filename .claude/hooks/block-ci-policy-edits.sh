#!/bin/bash
# P2. CLASS: BACKSTOP for Bash (text match), CONTROL for Edit, Write and MultiEdit (AgDR-0104).
# PreToolUse hook on Edit|Write|MultiEdit and on Bash. #529, AgDR-0106.
#
# 1. Workflow and policy files of a managed repository. The protected globs are the
#    "protected_files" list of that repository's own .github/ci-policy.json (read from the working
#    tree, as data), so the ops fork keeps no second list that could drift. Without a policy file the
#    built-in defaults below apply. An edit needs a /approve-ci-run workflow-change record for the
#    repository and the branch of the working tree. The record is multi-use until it expires, the PR
#    merges or the branch is deleted, and every use is logged.
# 2. The guard config .claude/ci-budget.json. An Edit or Write needs a single-use budget-change
#    record whose scope is the sorted, comma-separated list of the top-level keys the edit changes.
#    A Bash write to the config is blocked: use Edit so the changed keys can be compared. A
#    workflow-change record never unlocks the config.

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
# No config file, no guard: skip at once, before any parsing (cheap on every Bash call). A config that git
# tracks but the working tree lacks counts as broken, not absent: deleting it must not turn the guards off.
[ -e "$HOOK_DIR/../ci-budget.json" ] \
  || git -C "$HOOK_DIR/../.." ls-files --error-unmatch .claude/ci-budget.json >/dev/null 2>&1 \
  || exit 0
INPUT=$(cat)
# Without jq the payload cannot be parsed. Fail closed on a payload that names a protected file, by a
# text match, and let everything else through (block-protected-target-writes.sh does the same).
if ! command -v jq >/dev/null 2>&1; then
  if printf '%s' "$INPUT" | grep -qE 'ci-budget\.json|\.github/(workflows|actions|ci-policy|scripts)'; then
    echo "BLOCKED: jq is missing, so this edit of a protected CI file or the CI guard config cannot be judged. Restore jq and retry." >&2
    exit 2
  fi
  exit 0
fi
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-class-gate.sh" || exit 2
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-cmd.sh" || exit 2

DEFAULT_GLOBS=(".github/workflows/**" ".github/actions/**" ".github/ci-policy.json" ".github/ci-policy.cases.json" ".github/scripts/ci-classify.sh" ".github/scripts/policy/**")
TOOL=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty')
CWD=$(ci_hook_cwd "$INPUT")

_toplevel() { # <path> : nearest ancestor holding .git
  local d
  d=$(dirname "$1")
  while [ -n "$d" ] && [ "$d" != / ]; do
    if [ -e "$d/.git" ]; then printf '%s' "$d"; return 0; fi
    d=$(dirname "$d")
  done
  return 1
}

_is_config() { case "$1" in */.claude/ci-budget.json|.claude/ci-budget.json) return 0 ;; esac; return 1; }

_repo_of() { # <toplevel> -> owner/repo
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  url=${url%.git}
  case "$url" in *github.com[:/]*) url=${url##*github.com[:/]} ;; *) return 1 ;; esac
  printf '%s' "$url"
}

_changed_keys() { # <old json> <new json> -> sorted comma list, or return 1 when not valid JSON
  local old="$1" new="$2"
  printf '%s' "$new" | jq -e 'type == "object"' >/dev/null 2>&1 || return 1
  printf '%s' "$old" | jq -e 'type == "object"' >/dev/null 2>&1 || old='{}'
  jq -rn --argjson o "$old" --argjson n "$new" '[($o | keys[]), ($n | keys[])] | unique | map(select($o[.] != $n[.])) | sort | join(",")'
}

_check_config_edit() { # <path> <new content or ""> ; exits via ci_block when not allowed
  local path="$1" new="$2" old keys top repo
  old=$(cat "$path" 2>/dev/null || echo '{}')
  keys=$(_changed_keys "$old" "$new") || ci_block p2 "the edit would leave $path as invalid JSON." "Fix the edit so the guard config stays valid."
  [ -n "$keys" ] || return 0
  top=$(_toplevel "$path") || top=$(ci_ops_root)
  repo=$(_repo_of "$top") || repo="?"
  if ci_approval_reserve budget-change "$repo" "$keys"; then
    ci_approval_log_line "budget-change applied keys=$keys path=$path"
    return 0
  fi
  ci_block p2 "editing the CI guard config changes: $keys. That needs a single-use approval." "$(ci_approval_hint budget-change "$repo" "$keys")"
}

_check_protected_path() { # <abs path>
  local path="$1" top repo branch rel globs policy g
  top=$(_toplevel "$path") || return 0
  repo=$(_repo_of "$top") || return 0
  ci_repo_managed "$repo" || return 0
  rel=${path#"$top"/}
  globs=()
  if [ -r "$top/.github/ci-policy.json" ]; then
    policy=$(cat "$top/.github/ci-policy.json")
    while IFS= read -r g; do [ -n "$g" ] && globs+=("$g"); done < <(printf '%s' "$policy" | jq -r '.protected_files[]?' 2>/dev/null)
  fi
  [ "${#globs[@]}" -gt 0 ] || globs=("${DEFAULT_GLOBS[@]}")
  ci_path_matches "$rel" "${globs[@]}" || return 0
  branch=$(git -C "$top" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch="?"
  if [ "$branch" != "?" ] && ci_approval_reserve workflow-change "$repo" "$branch"; then return 0; fi
  ci_block p2 "$rel is a protected CI file of $repo (workflow, policy, classifier or policy test)." \
    "Editing it needs an operator approval for the branch. $(ci_approval_hint workflow-change "$repo" "$branch")"
}

# An absent config turns the guard off (no-op). A present but broken config blocks edits of protected
# CI files (ci_require_config). Repairing the config itself stays possible: its own edit path below is
# judged by the budget-change record and does not need a valid old file.
case "$TOOL" in
  Edit|Write|MultiEdit)
    file=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty')
    [ -n "$file" ] || exit 0
    case "$file" in /*) ;; *) file="$CWD/$file" ;; esac
    file=$(realpath -m "$file" 2>/dev/null || printf '%s' "$file")
    if _is_config "$file"; then
      [ -e "$file" ] || exit 0
      cur=$(cat "$file" 2>/dev/null || echo '{}')
      case "$TOOL" in
        Write) new=$(printf '%s' "$INPUT" | jq -r '.tool_input.content // empty') ;;
        Edit)
          o=$(printf '%s' "$INPUT" | jq -r '.tool_input.old_string // empty'); n=$(printf '%s' "$INPUT" | jq -r '.tool_input.new_string // empty')
          all=$(printf '%s' "$INPUT" | jq -r '.tool_input.replace_all // false')
          if [ "$all" = true ]; then new=${cur//"$o"/"$n"}; else new=${cur/"$o"/"$n"}; fi ;;
        MultiEdit)
          new=$cur
          while IFS=$'\t' read -r o n; do
            o=$(printf '%s' "$o" | jq -r .); n=$(printf '%s' "$n" | jq -r .)
            new=${new/"$o"/"$n"}
          done < <(printf '%s' "$INPUT" | jq -r '.tool_input.edits[]? | [(.old_string | tojson), (.new_string | tojson)] | @tsv') ;;
      esac
      _check_config_edit "$file" "$new"
      exit 0
    fi
    case "$file" in */.github/*) ci_require_config ;; esac
    _check_protected_path "$file"
    exit 0
    ;;
  Bash)
    CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty')
    [ -n "$CMD" ] || exit 0
    case "$CMD" in *.github*|*ci-budget*) ;; *) exit 0 ;; esac
    if [ ! -r "$HOOK_DIR/_lib-detect-bash-write.sh" ]; then
      case "$CMD" in *ci-budget.json*) ci_block p2 "the write detector is missing and the command names the CI guard config." "" ;; esac
      exit 0
    fi
    # shellcheck source=/dev/null
    . "$HOOK_DIR/_lib-detect-bash-write.sh" || exit 2
    bash_command_appears_to_write "$CMD" || exit 0
    ci_require_config
    targets=$(bash_extract_write_targets "$CMD" 2>/dev/null) || targets=""
    found=0
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      t=${t#\"}; t=${t%\"}; t=${t#\'}; t=${t%\'}
      case "$t" in /*) ;; *) t="$CWD/$t" ;; esac
      t=$(realpath -m "$t" 2>/dev/null || printf '%s' "$t")
      found=1
      if _is_config "$t"; then
        ci_block p2 "a Bash write to the CI guard config is blocked." "Use the Edit tool, so the changed keys can be compared with a budget-change approval."
      fi
      _check_protected_path "$t"
    done <<<"$targets"
    if [ "$found" = 0 ]; then
      # The extractor found no target. Scan the text for the protected names.
      case "$CMD" in
        *ci-budget.json*) ci_block p2 "this write names the CI guard config and its target cannot be extracted." "Use the Edit tool." ;;
        *.github/workflows*|*ci-policy*|*ci-classify*|*.github/scripts/policy*|*.github/actions*)
          top=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || exit 0
          repo=$(_repo_of "$top") || exit 0
          ci_repo_managed "$repo" || exit 0
          branch=$(git -C "$top" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch="?"
          if [ "$branch" != "?" ] && ci_approval_reserve workflow-change "$repo" "$branch"; then exit 0; fi
          ci_block p2 "this write names a protected CI file and its target cannot be extracted." "$(ci_approval_hint workflow-change "$repo" "$branch")" ;;
      esac
    fi
    exit 0
    ;;
esac
exit 0
