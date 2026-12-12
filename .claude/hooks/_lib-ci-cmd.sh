#!/bin/bash
# _lib-ci-cmd.sh -- read the CI-relevant actions out of one Bash command (#529, AgDR-0106).
#
# Used by the guard hooks E1 to E4 and the budget guard. It splits the command into simple
# commands (quote aware, heredoc bodies removed), reads the leading words of each, and prints one
# event per CI-relevant action:
#
#   push|<repo>|<branch>             git push to <branch> ('?' when the branch cannot be resolved)
#   rerun|<repo>|<run id>            gh run rerun, or a rerun REST endpoint
#   dispatch|<repo>|<workflow>       gh workflow run, or a dispatch REST endpoint
#   pr-create|<repo>|<draft 0|1>     gh pr create, or a REST or GraphQL create
#   pr-ready|<repo>|<PR or ?>        gh pr ready (not --undo), or a REST or GraphQL ready
#   pr-reopen|<repo>|<PR or ?>       gh pr reopen
#   pr-merge|<repo>|<PR or ?>        gh pr merge
#
# The repository comes from --repo or -R, from a gh api path, or from git itself (the remote of
# the working directory). The text of the command never names a repository by prose (AgDR-0173).
# The scan reads command text, so it is a backstop for Claude Code Bash calls (AgDR-0104).
#
# Sourced. Not executed.

[ -n "${_LIB_CI_CMD_SOURCED:-}" ] && return 0
_LIB_CI_CMD_SOURCED=1

_CI_CMD_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
[ -r "$_CI_CMD_DIR/_lib-strip-heredoc.sh" ] && . "$_CI_CMD_DIR/_lib-strip-heredoc.sh"
# shellcheck source=/dev/null
[ -r "$_CI_CMD_DIR/_lib-pr-repo.sh" ] && . "$_CI_CMD_DIR/_lib-pr-repo.sh"

# ci_segments <command> : one simple command per line. Quote aware. A quoted newline becomes a space.
ci_segments() {
  local cmd="$1"
  if declare -F strip_heredoc_bodies >/dev/null 2>&1; then
    cmd=$(strip_heredoc_bodies "$cmd" quoted 2>/dev/null) || cmd="$1"
  fi
  printf '%s\n' "$cmd" | awk '
    BEGIN { q = ""; seg = "" }
    {
      line = $0
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (q != "") {
          if (c == q) q = ""
          seg = seg c
          continue
        }
        if (c == "\"" || c == "\047") { q = c; seg = seg c; continue }
        if (c == "\\") { seg = seg c substr(line, i + 1, 1); i++; continue }
        if (c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "{" || c == "}") {
          if (seg ~ /[^ \t]/) print seg
          seg = ""
          continue
        }
        seg = seg c
      }
      if (q != "") { seg = seg " "; next }
      if (seg ~ /[^ \t]/) print seg
      seg = ""
    }
    END { if (seg ~ /[^ \t]/) print seg }
  '
}

# ci_words <segment> : print each word on its own line, leading env assignments and wrapper
# commands skipped. A quoted word is printed with the prefix @Q@, so quoted prose such as a PR
# title can never be read as a flag. Callers strip the prefix where they read a value.
ci_words() {
  local seg="$1" w started=0
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    if [ "$started" = 0 ]; then
      case "$w" in
        [A-Za-z_]*=*|env|command|time|nice|nohup|exec|builtin) continue ;;
      esac
      started=1
    fi
    printf '%s\n' "$w"
  done <<<"$(printf '%s' "$seg" | awk '
    BEGIN { q = ""; w = ""; inw = 0; quoted = 0 }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (q != "") { if (c == q) { q = "" } else { w = w c }; continue }
        if (c == "\"" || c == "\047") { q = c; inw = 1; quoted = 1; continue }
        if (c == " " || c == "\t") {
          if (inw) { print (quoted ? "@Q@" : "") w; w = ""; inw = 0; quoted = 0 }
          continue
        }
        w = w c; inw = 1
      }
      if (q != "") w = w " "
    }
    END { if (inw) print (quoted ? "@Q@" : "") w }
  ')"
}

_ci_unq() { printf '%s' "${1#@Q@}"; }

_ci_repo_from_remote() { # <dir> <remote>
  local url
  url=$(git -C "${1:-.}" remote get-url "${2:-origin}" 2>/dev/null) || return 1
  url=${url%.git}
  case "$url" in
    *github.com[:/]*) url=${url##*github.com[:/]} ;;
    *) return 1 ;;
  esac
  printf '%s' "$url" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' || return 1
  printf '%s' "$url"
}

_ci_current_branch() { git -C "${1:-.}" rev-parse --abbrev-ref HEAD 2>/dev/null; }

_ci_repo_flag() { # words... : print the value of --repo or -R
  local i=0 w
  local -a a=("$@")
  while [ "$i" -lt "${#a[@]}" ]; do
    w=${a[$i]}
    case "$w" in
      --repo|-R) _ci_unq "${a[$((i + 1))]:-}"; return 0 ;;
      --repo=*) _ci_unq "${w#--repo=}"; return 0 ;;
    esac
    i=$((i + 1))
  done
  return 1
}

_ci_emit_push() { # <cwd> words...
  local cwd="$1"; shift
  local -a a=("$@")
  local -a positional=()
  local i=1 w remote="" repo dest branch delete=0
  while [ "$i" -lt "${#a[@]}" ]; do
    w=${a[$i]}
    case "$w" in
      -C) cwd=$(_ci_unq "${a[$((i + 1))]:-$cwd}"); i=$((i + 2)); continue ;;
      -c|--git-dir|--work-tree|--namespace) i=$((i + 2)); continue ;;
      -*) i=$((i + 1)); continue ;;
    esac
    break
  done
  [ "${a[$i]:-}" = push ] || return 0
  i=$((i + 1))
  while [ "$i" -lt "${#a[@]}" ]; do
    w=${a[$i]}
    case "$w" in
      -o|--push-option|--repo|--receive-pack|--exec) i=$((i + 2)); continue ;;
      -d|--delete) delete=1 ;;
      -*) ;;
      *) positional+=("$(_ci_unq "$w")") ;;
    esac
    i=$((i + 1))
  done
  [ "$delete" = 0 ] || return 0
  remote=${positional[0]:-origin}
  repo=$(_ci_repo_from_remote "$cwd" "$remote") || repo="?"
  if [ "${#positional[@]}" -le 1 ]; then
    branch=$(_ci_current_branch "$cwd") || branch="?"
    printf 'push|%s|%s\n' "$repo" "${branch:-?}"
    return 0
  fi
  local n=${#positional[@]} k
  for ((k = 1; k < n; k++)); do
    dest=${positional[$k]}
    dest=${dest#+}
    case "$dest" in
      *:*) dest=${dest#*:} ;;
    esac
    [ -n "$dest" ] || continue
    dest=${dest#refs/heads/}
    if [ "$dest" = HEAD ]; then dest=$(_ci_current_branch "$cwd") || dest="?"; fi
    printf 'push|%s|%s\n' "$repo" "${dest:-?}"
  done
}

_ci_emit_gh() { # <cwd> <segment text> words...
  local cwd="$1" text="$2"; shift 2
  local -a a=("$@")
  local sub verb repo flagrepo w undo=0 draft=0 path="" rid
  sub=$(_ci_unq "${a[1]:-}")
  verb=$(_ci_unq "${a[2]:-}")
  flagrepo=$(_ci_repo_flag "${a[@]}") || flagrepo=""
  repo=$flagrepo
  [ -n "$repo" ] || repo=$(_ci_repo_from_remote "$cwd" origin) || repo="?"
  # first positional word from index $1, skipping flags and the values of flags that take one
  _ci_first_pos() {
    local j v
    for ((j = $1; j < ${#a[@]}; j++)); do
      v=${a[$j]}
      case "$v" in
        --repo|-R|--ref|-f|-F|--field|--raw-field|-X|--method|-H|--header|--json|-t|--title|-b|--body|--base|--head|--jq|-q) j=$((j + 1)); continue ;;
        -*) continue ;;
      esac
      _ci_unq "$v"
      return 0
    done
    return 1
  }
  case "$sub $verb" in
    "run rerun") printf 'rerun|%s|%s\n' "$repo" "$(_ci_first_pos 3 || echo '?')" ;;
    "workflow run") printf 'dispatch|%s|%s\n' "$repo" "$(_ci_first_pos 3 || echo '?')" ;;
    "pr create")
      for w in "${a[@]}"; do case "$w" in --draft|-d) draft=1 ;; esac; done
      printf 'pr-create|%s|%s\n' "$repo" "$draft" ;;
    "pr ready")
      for w in "${a[@]}"; do [ "$w" = --undo ] && undo=1; done
      [ "$undo" = 1 ] || printf 'pr-ready|%s|%s\n' "$repo" "$(_ci_first_pos 3 || echo '?')" ;;
    "pr reopen") printf 'pr-reopen|%s|%s\n' "$repo" "$(_ci_first_pos 3 || echo '?')" ;;
    "pr merge") printf 'pr-merge|%s|%s\n' "$repo" "$(_ci_first_pos 3 || echo '?')" ;;
  esac
  if [ "$sub" = api ]; then
    path=$(_ci_first_pos 2 || true)
    path=${path#/}
    if [ -z "$flagrepo" ]; then
      case "$path" in
        repos/*/*/*) repo=$(printf '%s' "$path" | cut -d/ -f2,3) ;;
      esac
    fi
    case "$path" in
      */jobs/*/rerun|*/rerun|*/rerun-failed-jobs)
        rid=$(printf '%s' "$path" | sed -nE 's#.*/(runs|jobs)/([0-9]+)/.*#\2#p')
        printf 'rerun|%s|%s\n' "$repo" "${rid:-?}" ;;
      */workflows/*/dispatches)
        printf 'dispatch|%s|%s\n' "$repo" "$(printf '%s' "$path" | sed -nE 's#.*/workflows/([^/]+)/dispatches#\1#p')" ;;
      repos/*/*/dispatches) printf 'dispatch|%s|repository_dispatch\n' "$repo" ;;
      repos/*/*/pulls)
        case "$text" in
          *" -X GET"*|*"--method GET"*) ;;
          *"draft=true"*|*"draft:true"*) printf 'pr-create|%s|1\n' "$repo" ;;
          *) printf 'pr-create|%s|0\n' "$repo" ;;
        esac ;;
      repos/*/*/pulls/[0-9]*)
        case "$text" in
          *"draft=false"*|*"draft:false"*) printf 'pr-ready|%s|%s\n' "$repo" "${path##*/}" ;;
        esac ;;
      graphql)
        case "$text" in
          *createPullRequest*)
            case "$text" in
              *"isDraft: true"*|*"isDraft:true"*) printf 'pr-create|%s|1\n' "$repo" ;;
              *) printf 'pr-create|%s|0\n' "$repo" ;;
            esac ;;
        esac
        case "$text" in *markPullRequestReadyForReview*) printf 'pr-ready|%s|?\n' "$repo" ;; esac ;;
    esac
  fi
}

# ci_events <command> [cwd] : print one event per CI-relevant action in the command.
ci_events() {
  local cmd="$1" cwd="${2:-.}" seg first w cdt
  local -a words
  # A leading `cd <dir> &&` sets the directory the command runs in, exactly as the merge gates read it
  # (pr_cmd_cd_target). Sub-agent shells reset their directory on every call, so this is the usual shape.
  if declare -F pr_cmd_cd_target >/dev/null 2>&1; then
    cdt=$(pr_cmd_cd_target "$cmd")
    if [ -n "$cdt" ]; then
      case "$cdt" in /*) cwd=$cdt ;; *) cwd="$cwd/$cdt" ;; esac
    fi
  fi
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    words=()
    while IFS= read -r w; do [ -n "$w" ] && words+=("$w"); done <<<"$(ci_words "$seg")"
    [ "${#words[@]}" -gt 0 ] || continue
    first=$(_ci_unq "${words[0]}")
    first=${first##*/}
    case "$first" in
      git) _ci_emit_push "$cwd" "${words[@]}" ;;
      gh) _ci_emit_gh "$cwd" "$seg" "${words[@]}" ;;
    esac
  done <<<"$(ci_segments "$cmd")"
}

# ci_glob_match <glob> <string> : '*' matches any characters (a branch glob such as ci/*).
ci_glob_match() {
  # shellcheck disable=SC2254
  case "$2" in $1) return 0 ;; esac
  return 1
}

ci_hook_cwd() { # <hook stdin json>
  local c
  c=$(printf '%s' "$1" | jq -r '.cwd // .tool_input.cwd // empty' 2>/dev/null)
  printf '%s' "${c:-$PWD}"
}
