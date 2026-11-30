#!/usr/bin/env bash
# fm-afk-prompt-hook.sh - Claude UserPromptSubmit hook that reminds a primary
# session, at the moment the captain types, that away mode is still recorded.
#
# Away mode ends only when the session itself notices an unmarked captain
# message and runs bin/fm-afk-return.sh (the /afk skill's "Recognizing the
# return"). A session that loses that rule, for example across a context
# compaction, would leave the away record standing while the captain is back.
# This hook makes the check structural without deciding it: the captain may
# write "I'm still away but ..." and stay away, so the hook only asks.
#
# It prints one Claude UserPromptSubmit additionalContext object, or nothing.
# It speaks only when all of these hold:
#   - the hook runs in a genuine primary checkout (not a secondmate home or a
#     task worktree) and this session holds the home's session lock;
#   - state/.afk-contract exists and reads as away, both by its own mode
#     (bin/fm-afk-contract.sh) and by the daemon flag's mode (fm_afk_mode in
#     bin/fm-wake-lib.sh), so quiet mode never speaks;
#   - the prompt is an unmarked captain message: not a marked operational input
#     (FM_INJECT_MARK, which FM_OPERATIONAL_PREFIX begins with, or any input
#     bin/fm-operational-input.sh classifies), not a record-backed operational
#     doorbell whose record sits in this home's own inbox, not a turn Claude
#     started itself inside <task-notification>, and not a /afk re-invocation.
#
# It never ends away mode, never blocks or rewrites the prompt, and exits 0
# silently on a Grok or Cursor payload, a missing jq, an unreadable payload,
# or any other error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 0
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

case "${1:-}" in
  -h|--help)
    sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  "") ;;
  *) exit 0 ;;
esac

[ -z "${GROK_AGENT:-}${GROK_HOOK_EVENT:-}" ] || exit 0
[ ! -t 0 ] || exit 0
# Cheapest check first: no away record, no work.
[ -f "$STATE/.afk-contract" ] || { cat >/dev/null 2>&1; exit 0; }
command -v jq >/dev/null 2>&1 || exit 0

payload=$(cat 2>/dev/null) || exit 0
[ -n "$payload" ] || exit 0

# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh" 2>/dev/null || exit 0
! fm_hook_payload_is_foreign_host "$payload" || exit 0

prompt=$(jq -r 'if type == "object" and (.prompt | type) == "string" then .prompt else empty end' \
  <<<"$payload" 2>/dev/null) || exit 0
[ -n "$prompt" ] || exit 0

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh" 2>/dev/null || exit 0
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
! fm_root_is_secondmate_home "$FM_ROOT" || exit 0
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh" 2>/dev/null || exit 0
fm_session_lock_owned_by_self "$STATE" 2>/dev/null || exit 0

# The recorded mode: quiet by either reading stays silent.
[ "$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = away ] \
  || exit 0
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh" 2>/dev/null || exit 0
[ "$(fm_afk_mode "$STATE" 2>/dev/null)" = away ] || exit 0

# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh" 2>/dev/null || exit 0
case "$prompt" in
  "$FM_INJECT_MARK"*) exit 0 ;;
esac
# Output variable written by the classifiers below; only success matters.
kind=
! fm_operational_input_classify "$prompt" kind || exit 0
! fm_operational_doorbell_kind "$prompt" "$STATE" kind || exit 0
lead=${prompt#"${prompt%%[![:space:]]*}"}
case "$lead" in
  '<task-notification>'*) exit 0 ;;
  /afk|/afk[[:space:]]*) exit 0 ;;
esac

context="Away mode is still recorded for this home (state/.afk-contract), and this prompt is an unmarked captain message.
Decide now, before acting on it, whether the captain is back:
- Back: run bin/fm-afk-return.sh before acting on the message, then follow the /afk skill's return steps.
- Still away (for example \"I'm still away but ...\"): leave away mode in place and handle the message under the recorded away words.
This reminder only asks; it has not ended away mode."

jq -cn --arg c "$context" \
  '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}' 2>/dev/null || true
exit 0
