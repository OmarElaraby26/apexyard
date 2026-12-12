#!/bin/bash
# _lib-ci-guard-test.sh -- shared sandbox helpers for the CI usage guard tests (#529).
#
# make_ci_sandbox builds a throwaway "ops root": the hooks and the config copied under
# <sb>/.claude, a git repo at <sb>/work whose origin is OmarElaraby26/marketplace, and a fake `gh`
# on PATH. The fake reads canned answers from <sb>/gh/routes (one "substring<TAB>file" line per
# route, first match wins). A file named *.fail makes the call exit 1 and print the file to stderr.

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../../.." && pwd)"
PASS=0
FAIL=0
FAILED_CASES=""
REPO="OmarElaraby26/marketplace"
export SHA1="1111111111111111111111111111111111111111"
export SHA2="2222222222222222222222222222222222222222"

make_ci_sandbox() {
  SB=$(mktemp -d)
  mkdir -p "$SB/.claude/hooks" "$SB/.claude/session" "$SB/gh" "$SB/bin" "$SB/work"
  cp "$SRC_ROOT"/.claude/hooks/*.sh "$SB/.claude/hooks/"
  cp "$SRC_ROOT/.claude/ci-budget.json" "$SB/.claude/ci-budget.json"
  : >"$SB/gh/routes"
  : >"$SB/gh/calls.log"
  cat >"$SB/bin/gh" <<EOF
#!/bin/bash
echo "\$*" >>"$SB/gh/calls.log"
args="\$*"
while IFS=\$'\t' read -r key file; do
  [ -n "\$key" ] || continue
  case "\$args" in
    *"\$key"*)
      case "\$file" in
        *.fail) cat "$SB/gh/\$file" >&2; exit 1 ;;
        *) cat "$SB/gh/\$file"; exit 0 ;;
      esac ;;
  esac
done <"$SB/gh/routes"
echo "fake gh: no route for: \$args" >&2
exit 1
EOF
  chmod +x "$SB/bin/gh"
  ( cd "$SB/work" && git init -q -b main . && git remote add origin "https://github.com/$REPO.git" \
      && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && git checkout -q -b feat/x )
  PATH_ORIG=$PATH
  export PATH="$SB/bin:$PATH"
}

drop_ci_sandbox() { export PATH="$PATH_ORIG"; rm -rf "$SB"; }

# route <substring> <file name> <content>
route() { printf '%s' "$3" >"$SB/gh/$2"; printf '%s\t%s\n' "$1" "$2" >>"$SB/gh/routes"; }

# cfg <jq filter> : change the sandbox config
cfg() { jq "$1" "$SB/.claude/ci-budget.json" >"$SB/cfg.tmp" && mv "$SB/cfg.tmp" "$SB/.claude/ci-budget.json"; }

# grant <action> <repo> <scope> : write an approval record through the library
grant() { ( . "$SB/.claude/hooks/_lib-ci-approval.sh" && ci_approval_write "$1" "$2" "$3" ); }

# bash_json <command> : a PreToolUse payload for a Bash call made from the sandbox repo
bash_json() { jq -n --arg c "$1" --arg d "$SB/work" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}'; }

# bash_json_at <command> <cwd> : a payload whose working directory is elsewhere (a sub-agent shell resets it)
bash_json_at() { jq -n --arg c "$1" --arg d "$2" '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d}'; }

# run <hook> <json> : sets RC and ERR
run() {
  ERR=$("$SB/.claude/hooks/$1" <<<"$2" 2>&1 >/dev/null)
  RC=$?
}

# expect <name> <rc> <stderr regex or ''>
expect() {
  local name="$1" want="$2" re="${3:-}"
  if [ "$RC" = "$want" ] && { [ -z "$re" ] || printf '%s' "$ERR" | grep -Eq -- "$re"; }; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    FAILED_CASES="$FAILED_CASES\n  - $name (rc=$RC want=$want; stderr: $(printf '%s' "$ERR" | head -c 240 | tr '\n' ' '))"
  fi
}

finish() {
  echo "PASS: $PASS  FAIL: $FAIL"
  if [ "$FAIL" -gt 0 ]; then printf 'Failed cases:%b\n' "$FAILED_CASES"; exit 1; fi
  exit 0
}
