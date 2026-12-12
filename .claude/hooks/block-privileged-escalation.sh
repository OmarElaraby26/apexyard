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
if printf '%s\n' "$COMMAND" | grep -Eq '(^|[^[:alnum:]_-])git([[:space:]]|$)'; then
  if printf '%s\n' "$COMMAND" | grep -Eq '(^|[;&|[:space:]])(export[[:space:]]+)?HUSKY=(0|false)([[:space:];&|]|$)|(^|[[:space:]])-c[[:space:]]+core\.hooksPath=|git[[:space:]]+config[[:space:]]+[^|;&]*core\.hooksPath'; then
    echo "BLOCKED: skipping the git hooks (HUSKY=0 or a core.hooksPath override) is not available to agents. The pre-push checks of #486 stay on. An operator emergency is the operator's to run outside the agent workflow, and the PR must log it." >&2
    exit 2
  fi
fi

exit 0
