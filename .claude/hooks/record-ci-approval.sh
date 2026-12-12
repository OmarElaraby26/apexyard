#!/bin/bash
# PostToolUse hook on AskUserQuestion. Writes a CI approval record when the operator selects
# "Approve CI run" for a question of the exact shape
#   Approve CI <action> for <owner>/<repo> <scope>?
#
# CLASS: the control is the human menu answer. The text-match guards that stop a model from
# writing the record directly are backstops (AgDR-0104, AgDR-0234). "Not yet" and every other
# answer write nothing. A timeout (afkTimeoutMs) writes nothing.
# #529, AgDR-0106.

INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0
[ "$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)" = "AskUserQuestion" ] || exit 0

if printf '%s' "$INPUT" | jq -e '
  def decoded: if type == "string" then (fromjson? // .) else . end;
  [., (.tool_response | decoded)] | any(.. | objects; has("afkTimeoutMs"))
' >/dev/null 2>&1; then
  exit 0
fi

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-ci-approval.sh"
# shellcheck source=/dev/null
. "$HOOK_DIR/_lib-menu-approval.sh"

QUESTIONS=$(printf '%s' "$INPUT" | jq -r '.tool_input.questions // [] | .[] | .question // empty' 2>/dev/null) || QUESTIONS=""
[ -n "$QUESTIONS" ] || exit 0

while IFS= read -r qtext; do
  [ -n "$qtext" ] || continue
  parsed=$(ci_approval_parse "$qtext") || continue
  action=$(printf '%s\n' "$parsed" | sed -n '1p')
  repo=$(printf '%s\n' "$parsed" | sed -n '2p')
  scope=$(printf '%s\n' "$parsed" | sed -n '3p')
  selected=$(menu_approval_selected "$qtext" "$INPUT")
  [ "$selected" = "$(ci_approval_label)" ] || continue
  if ! ci_approval_write "$action" "$repo" "$scope"; then
    echo "WARN: CI approval hook could not write the record for $action $repo $scope." >&2
  fi
done <<EOF
$QUESTIONS
EOF
exit 0
