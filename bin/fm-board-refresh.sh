#!/usr/bin/env bash
# fm-board-refresh.sh - rebuild the bearings board once, now, in the foreground.
#
# Usage:
#   fm-board-refresh.sh [--include-prs] [--copy <overlay.json>]
#   fm-board-refresh.sh --force                 (the same as no option)
#   fm-board-refresh.sh --kick | --kick-decision <status-file> | --kick-due
#
# This is the board command that `/bearings lavish` runs. The board is pull
# only: it is rebuilt when this command runs, and at no other time. No fleet
# event, watcher poll, page, or answer starts a rebuild in the background, so
# an open board shows the fleet as it was at its last run until the command
# runs again.
#
# One run, in order:
#   1. runs the home's optional board verdicts command (below), so the bearings
#      Broken verdicts that build merges are current;
#   2. generates the payload (bin/fm-bearings-board-payload.sh, which applies
#      the captain's stored priority; --include-prs and --copy pass through);
#   3. builds the board (`bin/fm-bearings-board.sh build`), which publishes it,
#      reopens a session the captain ended, binds the answer source, and arms
#      its listener; build's output goes to stdout, so the session URL is there;
#   4. routes what the built board data says needs an owner's attention: card
#      faults to the homes that own them, and Captain's Call changes and build
#      failures to a routed board-keeper (below).
# It exits 0 when the board was built and non-zero otherwise. A rebuild never
# forces a reload of the open page or touches what the captain is typing; new
# board code reaches it once they stop working in it (bin/fm-bearings-board.sh
# owns how).
#
# --kick, --kick-decision and --kick-due do nothing and exit 0. They were the
# background triggers of an automatic refresh, and status commands already
# written into running workers' instructions still call --kick-decision.
#
# A board is built only by its own home's code. When $FM_HOME carries its own
# bin/fm-board-refresh.sh and that is not this file, this script runs that one
# in its place, before anything else, because Lavish reloads the board, and
# every page frame in it, each time the board page file changes.
#
# One run at a time: a mkdir lock under state/ (state/.board-refresh.lock)
# refuses a second run while one is under way. A lock older than
# FM_BOARD_REFRESH_LOCK_TTL seconds (default 300) is stale and reclaimed; a run
# touches its lock between stages so a long run is never reclaimed.
#
# lavish-axi: a caller whose PATH lacks lavish-axi uses the directory where an
# earlier run found it (recorded in state/.board-refresh.lavish-dir, which
# bin/fm-board-page.sh reply reads too); with neither, the run fails before
# building the payload.
#
# The board verdicts command (config/board-verdicts-command, docs/configuration.md
# "Board verdicts command") is one shell command line that computes the bearings
# Broken verdicts and rewrites state/board-broken.json. It runs with this home's
# FM_HOME and FM_STATE, no standard input, its output discarded, and at most
# FM_BOARD_REFRESH_VERDICTS_TIMEOUT seconds (default 60). Without the file, or
# with only blank and # lines in it, nothing runs. A command that fails or times
# out never changes the run or its exit status: the first failure of an episode
# logs one line naming its status and last stderr line (a repeat of the same
# failure logs nothing more, and the next success ends the episode, through
# state/.board-refresh.verdicts-failed).
#
# Every run logs to state/.board-refresh.log (last 20 lines kept): "rebuilt
# board" or the failure. A refused build's log line carries the build's reason,
# which for a payload that breaks the board contract names the first failing
# item and its fields, and the refused payload is kept, mode 0600, at
# state/.board-refresh.refused.json (replacing any older one) to diagnose.
# When data/secondmates.md routes a board-keeper secondmate, the first failed
# build of an episode (a payload that failed or a build that was refused) also
# sends board-keeper that log line through bin/fm-send.sh, bounded to
# FM_BOARD_REFRESH_NOTIFY_TIMEOUT seconds (default 20) with its outcome ignored.
# state/.board-refresh.failure-notified marks the episode as told; the next
# rebuilt board clears it, so the next failure is news again.
# Each rebuilt board also saves its Captain's Call set (the `key` of each
# `captains_call` card in the built board data, the `data:` file build prints,
# so a card build held back into cards to fix or dropped as landed never counts)
# in state/.board-refresh.calls-now, and tells a routed board-keeper, the same
# bounded way, when that set differs from the set it was last sent, saved in
# state/.board-refresh.calls: one message naming the net keys that joined and
# left since that send. A set that matches the last one sent sends nothing; with
# no sent set (the first rebuild) every key has joined. Because the set flaps, a
# send waits until at least FM_BOARD_REFRESH_CALL_WINDOW seconds (default 1800)
# have passed since the last one (the mtime of state/.board-refresh.calls), so a
# key that joins and leaves inside the window is never sent at all. A difference
# still waiting is never dropped: every run checks it again, including a run
# whose build failed, so it goes out on the first run after the window. The sent
# set is saved after the send is attempted, and both sets only while a
# board-keeper is routed.
# Each rebuilt board also sends every card fault build merged from the bearings
# Broken verdicts (bin/fm-bearings-board.sh, BROKEN VERDICTS FROM BEARINGS), and
# every card build itself held back into `cards_to_fix` or listed in
# `cards_flagged` for having no recommendation, by its `owner_home` (same
# header, EVERY CARD STATES ITS DECISION and CARDS WITH NO RECOMMENDATION),
# whose owning home is not main to that home, the same bounded way through this
# home's bin/fm-send.sh, once per card key and version: a send that succeeds is
# recorded as a `<key>\t<version>` line in state/.board-refresh.broken-sent
# (last 500 kept), so a later run does not send it again, and a failed one is
# logged and retried on the next run. A main-owned fault stays with
# board-keeper, which reads the board data's `cards_to_fix`. When build merged
# nothing because the verdicts file is stale or malformed, the "rebuilt board"
# log line carries its note.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
if [ -x "$FM_HOME/bin/fm-board-refresh.sh" ] && [ ! "$FM_HOME/bin/fm-board-refresh.sh" -ef "${BASH_SOURCE[0]}" ]; then
  exec "$FM_HOME/bin/fm-board-refresh.sh" "$@"
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOCK="$STATE/.board-refresh.lock"
LAVISH_DIR="$STATE/.board-refresh.lavish-dir"
LOG="$STATE/.board-refresh.log"
NOTIFIED="$STATE/.board-refresh.failure-notified"
CALLS="$STATE/.board-refresh.calls"
CALLS_NOW="$STATE/.board-refresh.calls-now"
BROKEN_SENT="$STATE/.board-refresh.broken-sent"
REFUSED="$STATE/.board-refresh.refused.json"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LOCK_TTL="${FM_BOARD_REFRESH_LOCK_TTL:-300}"
NOTIFY_TIMEOUT="${FM_BOARD_REFRESH_NOTIFY_TIMEOUT:-20}"
CALL_WINDOW="${FM_BOARD_REFRESH_CALL_WINDOW:-1800}"
VERDICTS_TIMEOUT="${FM_BOARD_REFRESH_VERDICTS_TIMEOUT:-60}"
VERDICTS_COMMAND="$CONFIG/board-verdicts-command"
VERDICTS_FAILED="$STATE/.board-refresh.verdicts-failed"
# FM_BOARD_REFRESH_SEND replaces the fm-send command (tests only).
SEND="${FM_BOARD_REFRESH_SEND:-$SCRIPT_DIR/fm-send.sh}"
# FM_BOARD_REFRESH_PAYLOAD replaces the payload command (tests only).
PAYLOAD="${FM_BOARD_REFRESH_PAYLOAD:-$SCRIPT_DIR/fm-bearings-board-payload.sh}"

usage() { awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; }

PAYLOAD_ARGS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) ;;
    --include-prs) PAYLOAD_ARGS+=(--include-prs) ;;
    --copy)
      [ "$#" -ge 2 ] || { echo "fm-board-refresh: --copy needs a file" >&2; exit 2; }
      PAYLOAD_ARGS+=(--copy "$2")
      shift
      ;;
    # The retired background triggers; see the header.
    --kick|--kick-due) exit 0 ;;
    --kick-decision) exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "fm-board-refresh: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || { echo "fm-board-refresh: jq is required" >&2; exit 1; }
mkdir -p "$STATE" || { echo "fm-board-refresh: cannot create $STATE" >&2; exit 1; }

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# 0 when <file> is missing or at least <seconds> old.
older_than() {  # <file> <seconds>
  [ -e "$1" ] || return 0
  [ $(($(date +%s) - $(mtime "$1"))) -ge "$2" ]
}

take_lock() {
  mkdir "$LOCK" 2>/dev/null && return 0
  [ $(($(date +%s) - $(mtime "$LOCK"))) -gt "$LOCK_TTL" ] || return 1
  rmdir "$LOCK" 2>/dev/null || return 1
  mkdir "$LOCK" 2>/dev/null
}

# Mark the lock as still in use, so a long run is never reclaimed as stale.
hold_lock() {
  touch "$LOCK" 2>/dev/null || true
}

log() {
  LOG_LINE="$(date -u +%FT%TZ) $*"
  printf '%s\n' "$LOG_LINE" >>"$LOG"
  tail -n 20 "$LOG" >"$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
}

# Whether data/secondmates.md routes a board-keeper secondmate.
board_keeper_routed() {
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh" 2>/dev/null || return 1
  secondmate_registry_line_for_id "$DATA/secondmates.md" board-keeper >/dev/null 2>&1
}

# Send secondmate <id> <message> through this home's fm-send, bounded.
tell_home() {  # <id> <message>
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh" 2>/dev/null || return 1
  FM_HOME="$FM_HOME" fm_run_timed "$NOTIFY_TIMEOUT" "$SEND" "$1" "$2" \
    </dev/null >/dev/null 2>&1
}

# Send board-keeper <message>, with its outcome ignored.
tell_board_keeper() {  # <message>
  tell_home board-keeper "$1" || true
}

# The payload inside a built board data file.
built_board_data() {  # <built board data file>
  local data
  data=$(cat -- "$1") || return 1
  data=${data#"window.FM_BEARINGS_BOARD_DATA = "}
  printf '%s\n' "${data%;}"
}

# A failed build: log it and, once per episode, tell board-keeper (see header).
log_failure() {
  log "$@"
  [ ! -e "$NOTIFIED" ] || return 0
  board_keeper_routed || return 0
  : >"$NOTIFIED" 2>/dev/null || return 0
  tell_board_keeper "$LOG_LINE
The bearings board build is failing."
}

# After a rebuild, save its Captain's Call keys and tell board-keeper what changed
# (see header). It reads the built board data, not the payload, because build
# moves a card that does not state its decision out of Captain's Call into cards
# to fix, which the captain cannot answer.
notify_call_change() {  # <built board data file>
  local keys data
  board_keeper_routed || return 0
  [ -f "$1" ] || return 0
  data=$(built_board_data "$1") || return 0
  keys=$(printf '%s\n' "$data" | jq -r '.captains_call[]?.key // empty' 2>/dev/null | LC_ALL=C sort -u) \
    || return 0
  if ! { printf '%s\n' "$keys" >"$CALLS_NOW.tmp" && mv "$CALLS_NOW.tmp" "$CALLS_NOW"; } 2>/dev/null; then
    rm -f "$CALLS_NOW.tmp"
    return 0
  fi
  flush_call_change
}

# Tell board-keeper the net Captain's Call change since the last set it was sent,
# once the window since that send has passed (see header).
flush_call_change() {
  local keys old joined left
  [ -f "$CALLS_NOW" ] || return 0
  board_keeper_routed || return 0
  keys=$(cat "$CALLS_NOW" 2>/dev/null) || return 0
  if [ -f "$CALLS" ]; then
    old=$(cat "$CALLS" 2>/dev/null) || return 0
    [ "$old" != "$keys" ] || return 0
    older_than "$CALLS" "$CALL_WINDOW" || return 0
  else
    old=
  fi
  joined=$(LC_ALL=C comm -13 <(printf '%s\n' "$old" | sed '/^$/d') <(printf '%s\n' "$keys" | sed '/^$/d') | paste -sd ' ' -)
  left=$(LC_ALL=C comm -23 <(printf '%s\n' "$old" | sed '/^$/d') <(printf '%s\n' "$keys" | sed '/^$/d') | paste -sd ' ' -)
  tell_board_keeper "The bearings board was rebuilt and its Captain's Call changed.
Joined: ${joined:-none}
Left: ${left:-none}"
  if ! { printf '%s\n' "$keys" >"$CALLS.tmp" && mv "$CALLS.tmp" "$CALLS"; } 2>/dev/null; then
    rm -f "$CALLS.tmp"
  fi
}

# After a rebuild, send each card fault owned by a home other than main to that
# home, once per card key and version (see header): a bearings Broken verdict
# by its `home`, and a card the build held back (`cards_to_fix`) or flagged
# (`cards_flagged`) by its `owner_home`.
notify_broken_owners() {  # <built board data file>
  local rows kind home key version problem sent=0 msg
  [ -f "$1" ] || return 0
  rows=$(built_board_data "$1" | jq -r '(.cards_to_fix[]?, (.cards_flagged[]? | . + {flagged: true}))
      | ( if (.home | type) == "string" then {kind: "broken", home}
          elif (.owner_home | type) == "string" then {kind: (if .flagged == true then "flagged" else "held" end), home: .owner_home}
          else empty end ) as $o
      | select($o.home != "main" and (.version | type) == "string")
      | [$o.kind, $o.home, .key, .version, .problem] | map(gsub("[[:cntrl:]]"; " ")) | join("\t")' 2>/dev/null) \
    || return 0
  while IFS=$'\t' read -r kind home key version problem; do
    [[ "$home" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
    ! grep -qxF -- "$key"$'\t'"$version" "$BROKEN_SENT" 2>/dev/null || continue
    case "$kind" in
      held) msg="The board build held back a decision card this home owns from Captain's Call, so it is not reaching the captain as it stands.
Card: $key (version $version)
Fault: $problem
Fix the card and re-post it as a clean keyed decision; the next board build shows it once it passes." ;;
      flagged) msg="The board build flagged a decision card this home owns; it is still on Captain's Call but needs a fix.
Card: $key (version $version)
Fault: $problem
Re-post it as a keyed decision with the recommended option marked; the board stops flagging it once it passes." ;;
      *) msg="The bearings board filed a decision card this home owns as Broken, so it is not reaching the captain as it stands.
Card: $key (version $version)
Fault: $problem
Fix the card's text and re-post it as a clean keyed decision; the board drops it from its cards to fix once bearings passes it." ;;
    esac
    if tell_home "$home" "$msg"; then
      printf '%s\t%s\n' "$key" "$version" >>"$BROKEN_SENT" 2>/dev/null && sent=1
    else
      log "could not tell $home about its card to fix $key (version $version); retrying on the next rebuild"
    fi
  done <<<"$rows"
  [ "$sent" = 1 ] || return 0
  tail -n 500 "$BROKEN_SENT" >"$BROKEN_SENT.tmp" 2>/dev/null && mv "$BROKEN_SENT.tmp" "$BROKEN_SENT"
}

# Make lavish-axi reachable for the build, or say it is not. A caller whose
# PATH lacks the tool may run this, such as an agent shell.
# shellcheck source=bin/fm-lavish-path-lib.sh
. "$SCRIPT_DIR/fm-lavish-path-lib.sh"
lavish_reachable() { fm_lavish_reachable "$LAVISH_DIR"; }

# Run the configured board verdicts command, if any; see the header. Its
# outcome never fails the pass.
publish_verdicts() {
  local cmd err rc last
  [ -f "$VERDICTS_COMMAND" ] || return 0
  cmd=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$VERDICTS_COMMAND" 2>/dev/null)
  [ -n "$cmd" ] || return 0
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh" 2>/dev/null || return 0
  err=$(mktemp "$STATE/.board-refresh.verdicts.XXXXXX") || return 0
  FM_HOME="$FM_HOME" FM_STATE="$STATE" fm_run_timed "$VERDICTS_TIMEOUT" \
    bash -c "$cmd" </dev/null >/dev/null 2>"$err"
  rc=$?
  if [ "$rc" = 0 ]; then
    rm -f "$err" "$VERDICTS_FAILED"
    return 0
  fi
  last=$(grep -v '^[[:space:]]*$' "$err" 2>/dev/null | tail -n 1)
  rm -f "$err"
  if [ "$rc" = 124 ]; then
    last="board verdicts command timed out after ${VERDICTS_TIMEOUT}s"
  else
    last="board verdicts command failed (status $rc)${last:+: $last}"
  fi
  if [ ! -f "$VERDICTS_FAILED" ] || [ "$(cat "$VERDICTS_FAILED")" != "$last" ]; then
    printf '%s\n' "$last" >"$VERDICTS_FAILED"
    log "$last"
  fi
  return 0
}


# The run itself; see the header.
refresh_once() {
  local tmp out built note
  if ! lavish_reachable; then
    log_failure "board not built: lavish-axi is not on PATH and no earlier run recorded where it is"
    echo "fm-board-refresh: lavish-axi is not on PATH and no earlier run recorded where it is; add its directory to PATH (\`npm prefix -g\`/bin) and run it again" >&2
    return 1
  fi
  publish_verdicts
  hold_lock
  tmp=$(mktemp "$STATE/.board-refresh.payload.XXXXXX") || return 1
  if ! "$PAYLOAD" ${PAYLOAD_ARGS[@]+"${PAYLOAD_ARGS[@]}"} >"$tmp"; then
    rm -f "$tmp"
    log_failure "payload generation failed"
    echo "fm-board-refresh: payload generation failed" >&2
    return 1
  fi
  hold_lock
  if out=$("$SCRIPT_DIR/fm-bearings-board.sh" build "$tmp" 2>&1); then
    rm -f "$NOTIFIED"
    printf '%s\n' "$out"
    built=$(printf '%s\n' "$out" | sed -n 's/^data: //p' | head -n 1)
    note=$( { [ -f "$built" ] && built_board_data "$built" | jq -r '.cards_to_fix_note // empty'; } 2>/dev/null)
    log "rebuilt board${note:+; $note}"
    notify_call_change "$built"
    notify_broken_owners "$built"
    rm -f "$tmp"
    return 0
  fi
  printf '%s\n' "$out" >&2
  if ! { chmod 600 "$tmp" && mv -f "$tmp" "$REFUSED"; } 2>/dev/null; then
    rm -f "$tmp"
  fi
  log_failure "board build refused: $(printf '%s' "$out" | tail -n 1)"
  return 1
}

if ! take_lock; then
  echo "fm-board-refresh: another board run is under way in this home; run it again when it finishes" >&2
  exit 1
fi
trap 'rmdir "$LOCK" 2>/dev/null' EXIT
# Marks the retired automatic refresh kept; nothing reads them now.
rm -f "$STATE/.board-refresh.pending" "$STATE/.board-refresh.last" \
  "$STATE/.board-refresh.sum" "$STATE/.board-refresh.inputs"
rc=0
refresh_once || rc=1
flush_call_change
exit "$rc"
