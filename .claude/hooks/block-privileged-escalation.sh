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

if printf '%s\n' "$COMMAND" | grep -Eq '(^|[;&|])[[:space:]]*sudo([[:space:]]|$)|(^|[;&|])[[:space:]]*gh[[:space:]]+pr[[:space:]]+merge([[:space:]]|$)[^|;&]*([[:space:]])--admin([[:space:]]|$)|(^|[;&|])[[:space:]]*git[[:space:]]+push[^|;&]*([[:space:]]--force(-with-lease)?|[[:space:]]-f)([[:space:]]|$)|(^|[;&|])[[:space:]]*git[[:space:]]+[^|;&]*--no-verify([[:space:]]|$)|(^|[;&|])[[:space:]]*(aws[[:space:]]+sts[[:space:]]+assume-role|gcloud[[:space:]]+auth[[:space:]]+activate-service-account)([[:space:]]|$)'; then
  echo "BLOCKED: privilege escalation or verification bypass is not available to agents. Use the normal least-privileged path, or perform exceptional privileged work directly outside the agent workflow." >&2
  exit 2
fi

# #529 (E5): the git pre-push hook of #486 runs through Husky. HUSKY=0 skips it exactly like
# --no-verify does, and a core.hooksPath override points git at no hooks at all. Both are blocked
# for agents on any command that runs git. This is a text-match backstop (AgDR-0104).
# Quoted text is data, not a command: a commit message or a grep pattern that mentions HUSKY=0 is not a skip.
# Reading the setting (git config --get, --list) is not an override either.
CMD_UNQUOTED=$(printf '%s' "$COMMAND" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")
if printf '%s\n' "$CMD_UNQUOTED" | grep -Eq '(^|[^[:alnum:]_-])git([[:space:]]|$)'; then
  hook_skip=0
  if printf '%s\n' "$CMD_UNQUOTED" | grep -Eq '(^|[;&|[:space:]])(export[[:space:]]+)?HUSKY=(0|false)([[:space:];&|]|$)|(^|[[:space:]])-c[[:space:]]+core\.hooksPath='; then
    hook_skip=1
  else
    # Judge each simple command on its own: a read in one must not excuse a write in another.
    while IFS= read -r one; do
      printf '%s\n' "$one" | grep -Eq 'git[[:space:]]+config[[:space:]]+.*core\.hooksPath' || continue
      printf '%s\n' "$one" | grep -Eq 'git[[:space:]]+config[[:space:]]+(.*[[:space:]])?(--get|--get-all|--get-regexp|--list|-l)([[:space:]]|$)' || hook_skip=1
    done <<<"$(printf '%s' "$CMD_UNQUOTED" | tr ';&|' '\n\n\n')"
  fi
  if [ "$hook_skip" = 1 ]; then
    echo "BLOCKED: skipping the git hooks (HUSKY=0 or a core.hooksPath override) is not available to agents. The pre-push checks of #486 stay on. An operator emergency is the operator's to run outside the agent workflow, and the PR must log it." >&2
    exit 2
  fi
fi

exit 0
