#!/bin/bash
# Block agent attempts to escalate privileges or bypass required verification.
# The operator may perform exceptional privileged work directly outside the
# agent workflow. This hook never grants an escape hatch.

set -u

INPUT=$(cat)
COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)

if [ -z "$COMMAND" ]; then
  exit 0
fi

ESC_RE='(^|[;&|])[[:space:]]*sudo([[:space:]]|$)|(^|[;&|])[[:space:]]*gh[[:space:]]+pr[[:space:]]+merge([[:space:]]|$)[^|;&]*([[:space:]])--admin([[:space:]]|$)|(^|[;&|])[[:space:]]*git[[:space:]]+push[^|;&]*([[:space:]]--force(-with-lease)?|[[:space:]]-f)([[:space:]]|$)|(^|[;&|])[[:space:]]*git[[:space:]]+[^|;&]*--no-verify([[:space:]]|$)|(^|[;&|])[[:space:]]*(aws[[:space:]]+sts[[:space:]]+assume-role|gcloud[[:space:]]+auth[[:space:]]+activate-service-account)([[:space:]]|$)'
# Bodies of nested shells ('sh -c "..."', 'bash -c ...', 'eval ...') are commands, so they are scanned too.
NESTED=$(printf '%s' "$COMMAND" | sed -nE "s/.*(^|[^[:alnum:]_\/-])((ba|da|z)?sh[[:space:]]+-[A-Za-z]*c[A-Za-z]*|eval)[[:space:]]+'([^']*)'.*/\4/p; s/.*(^|[^[:alnum:]_\/-])((ba|da|z)?sh[[:space:]]+-[A-Za-z]*c[A-Za-z]*|eval)[[:space:]]+\"([^\"]*)\".*/\4/p")
if printf '%s\n' "$COMMAND" | grep -Eq "$ESC_RE" || { [ -n "$NESTED" ] && printf '%s\n' "$NESTED" | grep -Eq "$ESC_RE"; }; then
  echo "BLOCKED: privilege escalation or verification bypass is not available to agents. Use the normal least-privileged path, or perform exceptional privileged work directly outside the agent workflow." >&2
  exit 2
fi

# #529 (E5): the git pre-push hook of #486 runs through Husky. HUSKY=0 skips it exactly like
# --no-verify does, and a core.hooksPath override points git at no hooks at all. Both are blocked
# for agents on any command that runs git. This is a text-match backstop (AgDR-0104).
# Quoted text is data, not a command: a commit message or a grep pattern that mentions HUSKY=0 is not a skip.
# Reading the setting (git config --get, --list) is not an override either.
# e5_skips <text>: true when the text (quotes removed) sets a hook skip, judged one simple command at a time.
e5_skips() {
  local text one
  text=$(printf '%s' "$1" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")
  printf '%s\n' "$text" | grep -Eq '(^|[^[:alnum:]_-])git([[:space:]]|$)' || return 1
  if printf '%s\n' "$text" | grep -Eq '(^|[;&|[:space:]])(export[[:space:]]+)?HUSKY=(0|false)([[:space:];&|]|$)|(^|[[:space:]])-c[[:space:]]+core\.hooksPath='; then
    return 0
  fi
  while IFS= read -r one; do
    printf '%s\n' "$one" | grep -Eq 'git[[:space:]]+config[[:space:]]+.*core\.hooksPath' || continue
    printf '%s\n' "$one" | grep -Eq 'git[[:space:]]+config[[:space:]]+(.*[[:space:]])?(--get|--get-all|--get-regexp|--list|-l)([[:space:]]|$)' || return 0
  done <<<"$(printf '%s' "$text" | tr ';&|' '\n\n\n')"
  return 1
}
if e5_skips "$COMMAND" || { [ -n "$NESTED" ] && e5_skips "$NESTED"; }; then
  echo "BLOCKED: skipping the git hooks (HUSKY=0 or a core.hooksPath override) is not available to agents. The pre-push checks of #486 stay on. An operator emergency is the operator's to run outside the agent workflow, and the PR must log it." >&2
  exit 2
fi

exit 0
