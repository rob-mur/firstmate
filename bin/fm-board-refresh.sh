#!/usr/bin/env bash
# fm-board-refresh.sh - keep an open bearings board in step with fleet state.
#
# Usage:
#   fm-board-refresh.sh [--force]
#   fm-board-refresh.sh --kick
#   fm-board-refresh.sh --kick-decision <status-file>
#   fm-board-refresh.sh --kick-due
#
# Regenerates the board payload (bin/fm-bearings-board-payload.sh, which applies
# the captain's stored priority) and, only when it differs from the last one
# built, rebuilds the existing board through `bin/fm-bearings-board.sh build
# --no-reopen`, so the open Lavish session shows the new fleet state at the same
# URL and a refresh never opens a browser tab or revives a session the captain
# ended. A rebuild never forces a reload of the open page or touches what the
# captain is typing; new board code reaches it once they stop working in it
# (bin/fm-bearings-board.sh owns how).
#
# --kick records a refresh request and starts this script detached, returning at
# once. The detached refresher only serves a request still recorded when it
# starts (--serve-pending, internal to --kick): one a running pass already
# served needs no second pass, and a refresher the scheduler starts late would
# otherwise take its own snapshot of whatever moved since. In a secondmate home with no board it forwards the request once to the
# parent home named by a local-route .fm-secondmate-parent record, because the
# parent board shows that home's decisions; any other home without a board makes
# it a no-op. It is the hook for every fleet state change: each wake appended to
# the queue (bin/fm-wake-lib.sh: worker status, PR and MR state, checks,
# heartbeats), each captain hold placed, answered, or reconciled, and each board
# reconcile request recorded (bin/fm-captain-hold.sh), each steer recorded in a
# task inbox (bin/fm-send.sh), each task cleanup (bin/fm-teardown.sh), each
# main wake drain (bin/fm-wake-drain.sh), and each home summary publication whose
# content moved (bin/fm-home-summary-refresh.sh).
#
# --kick-decision is --kick for a worker's status command (bin/fm-brief.sh): it
# kicks only when the newest line of <status-file> is a needs-decision or
# blocked line, a question for the captain, and does nothing otherwise. So a
# decision a worker raises, or re-raises seconds after the captain answered it,
# reaches the board's Captain's Call at its next pass, as an answer does, rather
# than when the watcher next queues the line as a wake.
#
# --kick-due is --kick for a timer: it kicks only when a pass is due because
# none has looked at the fleet for a while, and does nothing otherwise (with no
# board it does nothing at all, never forwarding). A pass is due when no
# refresher holds the lock, the last payload attempt (state/.board-refresh.inputs)
# is missing or at least FM_BOARD_REFRESH_MAX_AGE seconds old, and the last pass
# (the log, which every pass writes) is missing or at least
# FM_BOARD_REFRESH_MIN_INTERVAL seconds old. The watcher calls it on every poll
# (bin/fm-watch.sh), because the kicks above all ride an event: while the fleet
# sits idle, at a usage limit or with every worker paused, the watcher absorbs
# each event without queueing a wake, nobody drains a queue, and a live input
# (worker liveness, forge state, the date) or a status line that kicks nothing
# would otherwise leave the board stale until the next event.
#
# A board is built only by its own home's code. When $FM_HOME carries its own
# bin/fm-board-refresh.sh and that is not this file, this script runs that one
# in its place, before anything else. A kick forwarded from a secondmate on
# another release, or any caller from another code root, therefore never
# rewrites the board page with another template: Lavish reloads the board, and
# every page frame in it, each time that page file changes. A refresher loop an
# older code root already started keeps the lock, and serves every later request
# with its own code, for as long as requests keep coming. So when this is the
# home's own code and the lock is held, it looks (Linux, through /proc) for a
# refresher of this same home, by its state directory, that runs another file;
# it waits until that one is between passes (its only child a sleep, at most
# FM_BOARD_REFRESH_LOCK_TTL seconds), stops it and that sleep with SIGTERM (its
# exit trap frees the lock), and carries on in its place. A refresher of another
# home, one running this same file, or a kick is never touched.
#
# Requests are never dropped, only coalesced:
#   - each request marks state/.board-refresh.pending; a mkdir lock under state/
#     lets one refresher run at a time, and it keeps rebuilding until no request
#     is left, so a request that lands while a rebuild runs gets its own pass.
#   - a pass starts FM_BOARD_REFRESH_DEBOUNCE seconds (default 3) after the
#     request it serves and at least FM_BOARD_REFRESH_MIN_INTERVAL seconds
#     (default 60) after the previous pass, so a burst of events causes one
#     rebuild. --force skips both waits and both change checks below.
#   - a stale lock older than FM_BOARD_REFRESH_LOCK_TTL seconds (default 300) is
#     reclaimed; a running refresher refreshes the lock while it waits.
#
# A pass costs a full fleet snapshot, so it is skipped when nobody can see it or
# nothing it reads has moved. Each skip leaves the request consumed and a log
# line saying why:
#   - no viewer: while Lavish records the board's session as ended
#     (`fm-bearings-board.sh ended`, a file read that never calls the server)
#     there is no pass at all, even with --force. A rebuild could not reach an
#     ended session anyway, and reopening it (`fm-bearings-board.sh url`, or a
#     /bearings build) brings the board current: `url` kicks a refresh after it
#     reopens, and the inputs check below sees everything that moved meanwhile.
#   - no lavish-axi: a refresher started by a caller whose PATH lacks lavish-axi
#     appends the directory where an earlier refresher found it (recorded in
#     state/.board-refresh.lavish-dir); with neither, it logs and stops before
#     building the payload, recording nothing, so the next request retries.
#   - no input changed: the pass first takes a signature of every local file the
#     payload reads (this home's task records, statuses, steering inboxes,
#     reconcile requests, board answers, merge authorities, away-mode records,
#     backlog, stored priority, secondmate registry, reports, contribution
#     records and their config, the board code and template, and each local
#     secondmate home's task records, statuses, inboxes, reconcile requests,
#     and summary less its generation, observation and expiry stamps, and the
#     bearings Broken verdicts in state/board-broken.json, which counts by
#     its content less as_of instead), by path, size, and mtime, so a deleted
#     file counts as a change. The payload
#     also reads live inputs no file shows (worker liveness, PR and MR state on
#     the forge, and the date), so a matching signature skips the pass only
#     while it is younger than FM_BOARD_REFRESH_MAX_AGE seconds (default 300);
#     state/.board-refresh.inputs holds it.
#   - the fingerprint covers the payload, less its `generated` stamp, the
#     board template, and the bearings verdicts build would merge
#     (`fm-bearings-board.sh broken-verdicts`, which turns to a note when that
#     file goes stale), so updated board code is installed on the next pass even
#     when fleet state has not moved; an attempt, even a failed one, records it
#     and the input signature, so a refused payload is not retried until fleet
#     state or the template changes again or the signature ages out.
# Before taking that signature, a pass that got past the two skips above runs
# the home's optional board verdicts command (config/board-verdicts-command,
# docs/configuration.md "Board verdicts command"), so the bearings Broken
# verdicts stay current while no board editor runs: the command is one shell
# command line that computes the verdicts and rewrites state/board-broken.json,
# and this pass then reads them like any other input. It runs with this home's
# FM_HOME and FM_STATE, no standard input, its output discarded, and at most
# FM_BOARD_REFRESH_VERDICTS_TIMEOUT seconds (default 60). Without the file, or
# with only blank and # lines in it, nothing runs. A command that fails or times
# out never changes the pass or its exit status: the first failure of an episode
# logs one line naming its status and last stderr line (a repeat of the same
# failure logs nothing more, and the next success ends the episode, through
# state/.board-refresh.verdicts-failed). Because each such run rewrites the file
# with a fresh as_of, the input signature reads board-broken.json by its content
# less `as_of` rather than by its size and mtime, so republishing the same
# verdicts is not a change; the maximum age above still forces a pass well
# before a file stops being rewritten would turn stale.
# Every pass logs one line to state/.board-refresh.log (last 20 lines kept):
# "rebuilt board", the failure, or the skip and its reason. A skip that repeats
# the newest line replaces it, carrying the latest time and a count since the
# first, so a quiet fleet keeps one line that still shows the refresher ran.
# A failed build never changes the caller's exit status beyond
# this script's own. A refused build's log line carries the build's reason,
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
# still waiting is never dropped: every pass that reaches a rebuild or one of the
# two change-check skips above checks it again, so it goes out on the first such
# pass after the window. The sent set is saved after the send is attempted, and
# both sets only while a board-keeper is routed.
# Each rebuilt board also sends every card fault build merged from the bearings
# Broken verdicts (bin/fm-bearings-board.sh, BROKEN VERDICTS FROM BEARINGS), and
# every card build itself held back into `cards_to_fix` or listed in
# `cards_flagged` for having no recommendation, by its `owner_home` (same
# header, EVERY CARD STATES ITS DECISION and CARDS WITH NO RECOMMENDATION),
# whose owning home is not main to that home, the same bounded way through this
# home's bin/fm-send.sh, once per card key and version: a send that succeeds is
# recorded as a `<key>\t<version>` line in state/.board-refresh.broken-sent
# (last 500 kept), so a later rebuild does not send it again, and a failed one
# is logged and retried on the next rebuild. A main-owned fault stays with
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
BOARD="$FM_HOME/.lavish/bearings-board.html"
LOCK="$STATE/.board-refresh.lock"
PENDING="$STATE/.board-refresh.pending"
STAMP="$STATE/.board-refresh.last"
SUM="$STATE/.board-refresh.sum"
INPUTS="$STATE/.board-refresh.inputs"
LAVISH_DIR="$STATE/.board-refresh.lavish-dir"
LOG="$STATE/.board-refresh.log"
NOTIFIED="$STATE/.board-refresh.failure-notified"
CALLS="$STATE/.board-refresh.calls"
CALLS_NOW="$STATE/.board-refresh.calls-now"
BROKEN_SENT="$STATE/.board-refresh.broken-sent"
REFUSED="$STATE/.board-refresh.refused.json"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DEBOUNCE="${FM_BOARD_REFRESH_DEBOUNCE:-3}"
MIN_INTERVAL="${FM_BOARD_REFRESH_MIN_INTERVAL:-60}"
MAX_AGE="${FM_BOARD_REFRESH_MAX_AGE:-300}"
LOCK_TTL="${FM_BOARD_REFRESH_LOCK_TTL:-300}"
NOTIFY_TIMEOUT="${FM_BOARD_REFRESH_NOTIFY_TIMEOUT:-20}"
CALL_WINDOW="${FM_BOARD_REFRESH_CALL_WINDOW:-1800}"
VERDICTS_TIMEOUT="${FM_BOARD_REFRESH_VERDICTS_TIMEOUT:-60}"
VERDICTS_COMMAND="$CONFIG/board-verdicts-command"
VERDICTS_FAILED="$STATE/.board-refresh.verdicts-failed"
# FM_BOARD_REFRESH_SEND replaces the fm-send command (tests only).
SEND="${FM_BOARD_REFRESH_SEND:-$SCRIPT_DIR/fm-send.sh}"
TEMPLATE="${FM_BEARINGS_BOARD_TEMPLATE:-$SCRIPT_DIR/../.agents/skills/bearings/assets/board-template.html}"
# FM_BOARD_REFRESH_PAYLOAD replaces the payload command (tests only).
PAYLOAD="${FM_BOARD_REFRESH_PAYLOAD:-$SCRIPT_DIR/fm-bearings-board-payload.sh}"

# A secondmate home has no board of its own, but its decisions show on the
# main board, so its kick goes to the parent home it is bound to over a local
# route (bin/fm-secondmate-parent-lib.sh), once and never further up.
forward_kick_to_parent() {
  local record="$FM_HOME/.fm-secondmate-parent"
  [ -z "${FM_BOARD_REFRESH_FORWARDED:-}" ] || return 0
  [ -f "$record" ] || return 0
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-parent-lib.sh" 2>/dev/null || return 0
  fm_secondmate_parent_record_parse "$record" 2>/dev/null || return 0
  [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] || return 0
  [ "$FM_SECONDMATE_PARENT_HOME" != "$FM_HOME" ] || return 0
  [ -f "$FM_SECONDMATE_PARENT_HOME/.lavish/bearings-board.html" ] || return 0
  env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    FM_HOME="$FM_SECONDMATE_PARENT_HOME" FM_BOARD_REFRESH_FORWARDED=1 \
    "$0" --kick >/dev/null 2>&1 || true
}

# Record a refresh request and start a refresher detached; never returns.
kick() {
  if [ ! -f "$BOARD" ]; then
    forward_kick_to_parent
    exit 0
  fi
  mkdir -p "$STATE" 2>/dev/null && : >"$PENDING" 2>/dev/null || exit 0
  ( nohup "$0" --serve-pending >/dev/null 2>&1 </dev/null & ) 2>/dev/null || true
  exit 0
}

# 0 when the newest line of <status-file> asks the captain a question.
newest_line_asks_captain() {  # <status-file>
  local line verb
  [ -f "$1" ] && [ -r "$1" ] || return 1
  line=$(tail -n 1 -- "$1" 2>/dev/null) || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" 2>/dev/null || return 1
  status_line_verb "$line" verb
  case "$verb" in needs-decision|blocked) return 0 ;; esac
  return 1
}

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# 0 when <file> is missing or at least <seconds> old.
older_than() {  # <file> <seconds>
  [ -e "$1" ] || return 0
  [ $(($(date +%s) - $(mtime "$1"))) -ge "$2" ]
}

# Kick when a pass is due because none has looked for a while (see header).
kick_due() {
  [ -f "$BOARD" ] || exit 0
  # A held lock is a refresher at work; one past its TTL is stale, and the
  # kicked refresher reclaims it.
  older_than "$LOCK" "$LOCK_TTL" || exit 0
  older_than "$INPUTS" "$MAX_AGE" || exit 0
  older_than "$LOG" "$MIN_INTERVAL" || exit 0
  kick
}

FORCE=0
SERVE_PENDING=0
case "${1:-}" in
  --force) FORCE=1 ;;
  --serve-pending) SERVE_PENDING=1 ;;
  --kick) kick ;;
  --kick-decision)
    [ "$#" -eq 2 ] || { echo "fm-board-refresh: --kick-decision needs one status file" >&2; exit 2; }
    newest_line_asks_captain "$2" && kick
    exit 0
    ;;
  --kick-due) kick_due ;;
  -h|--help) awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
  '') ;;
  *) echo "fm-board-refresh: unknown argument: $1" >&2; exit 2 ;;
esac

[ -f "$BOARD" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
mkdir -p "$STATE" || exit 0
# A direct call is itself a request; a kicked refresher serves only the one its
# kick recorded, if no running pass has served it yet.
if [ "$SERVE_PENDING" = 1 ]; then
  [ -f "$PENDING" ] || exit 0
else
  : >"$PENDING" || exit 0
fi

take_lock() {
  mkdir "$LOCK" 2>/dev/null && return 0
  [ $(($(date +%s) - $(mtime "$LOCK"))) -gt "$LOCK_TTL" ] || return 1
  rmdir "$LOCK" 2>/dev/null || return 1
  mkdir "$LOCK" 2>/dev/null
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

# A skip repeats on every request, so one that repeats the newest line replaces
# it with the latest time and a count since the first (see header).
log_skip() {
  local msg="$*" last body count=2 first
  last=$(tail -n 1 "$LOG" 2>/dev/null)
  body=${last#* }
  first=${last%% *}
  if [ "$body" != "$msg" ]; then
    case "$body" in
      "$msg (repeated "*) ;;
      *) log "$msg"; return ;;
    esac
    [[ "${body#"$msg (repeated "}" =~ ^([0-9]+)\ times\ since\ ([^ ]+)\)$ ]] \
      || { log "$msg"; return; }
    count=$((BASH_REMATCH[1] + 1))
    first=${BASH_REMATCH[2]}
  fi
  if { sed '$d' "$LOG" && printf '%s %s (repeated %s times since %s)\n' \
       "$(date -u +%FT%TZ)" "$msg" "$count" "$first"; } >"$LOG.tmp" 2>/dev/null; then
    mv "$LOG.tmp" "$LOG"
  else
    rm -f "$LOG.tmp"
    log "$msg"
  fi
}

# Make lavish-axi reachable for the build, or say it is not. A detached
# refresher inherits the PATH of whatever kicked it, which may lack the tool.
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

# A digest of every local file the payload reads; see the header for the list.
input_signature() {
  perl -e '
    use strict; use warnings;
    use Digest::MD5; use File::Glob qw(bsd_glob); use JSON::PP; use Time::HiRes ();
    my ($home, $state, $data, $config, $code, $template) = @ARGV;
    # A summary is rewritten on a timer with fresh observation stamps and a
    # fresh expiry; the expiry is time, which the maximum age already covers.
    my %stamp = map { $_ => 1 } qw(generated generated_epoch observed_at age_seconds valid_until);
    sub unstamped {
      my $v = shift;
      return { map { $stamp{$_} ? () : ($_ => unstamped($v->{$_})) } keys %$v } if ref $v eq "HASH";
      return [ map { unstamped($_) } @$v ] if ref $v eq "ARRAY";
      return $v;
    }
    my $md5 = Digest::MD5->new;
    sub esc { my $p = shift; $p =~ s/([\\\[\]*?{}~])/\\$1/g; $p }
    sub add_files {
      for my $f (@_) {
        my @s = Time::HiRes::stat($f) or next;
        $md5->add("$f\0$s[7]\0$s[9]\n");
      }
    }
    sub add_globs { my $base = esc(shift); add_files(sort map { bsd_glob("$base/$_") } @_) }
    sub add_tasks {
      add_globs(shift, qw(*.meta *.status *.inbox/*.msg *.inbox/handled/*.msg
                          reconcile-requests/*.request));
    }
    add_tasks($state);
    add_globs($state, qw(procevent-inbox/lavish-*.result *.merge-authority
                         .afk .afk-contract .afk-return-catchup));
    # The verdicts by content less as_of, so republishing them is no change.
    if (open my $vh, "<", "$state/board-broken.json") {
      local $/;
      my $raw = <$vh> // "";
      close $vh;
      my $json = JSON::PP->new->canonical;
      my $tree = eval { $json->decode($raw) };
      if (ref $tree eq "HASH") { delete $tree->{as_of}; $raw = $json->encode($tree) }
      $md5->add("board-broken\0$raw\n");
    }
    add_globs($data, qw(backlog.md board-priority.txt secondmates.md
                        */report.md */contributions.json));
    add_globs($config, "contribution-review-bots");
    add_globs($code, "*");
    add_files($template);
    my (%homes, $fh);
    if (open $fh, "<", "$data/secondmates.md") {
      while (<$fh>) { $homes{$1} = 1 while /\(home: ([^;)]+)/g }
      close $fh;
    }
    for my $meta (bsd_glob(esc($state) . "/*.meta")) {
      open $fh, "<", $meta or next;
      my %kv = map { /^([^=]+)=(.*)$/ ? ($1, $2) : () } <$fh>;
      close $fh;
      $homes{$kv{home}} = 1 if ($kv{kind} // "") eq "secondmate" && defined $kv{home};
    }
    for my $h (sort keys %homes) {
      next if $h eq $home || ! -d "$h/state";
      add_tasks("$h/state");
      if (open $fh, "<", "$h/state/home-summary.json") {
        local $/;
        my $summary = <$fh> // "";
        close $fh;
        my $json = JSON::PP->new->canonical;
        my $tree = eval { $json->decode($summary) };
        $summary = $json->encode(unstamped($tree)) if ref $tree;
        $md5->add("$h\0summary\0$summary\n");
      }
    }
    print $md5->hexdigest, "\n";
  ' "$FM_HOME" "$STATE" "$DATA" "$CONFIG" "$SCRIPT_DIR" "$TEMPLATE"
}

inputs_unchanged() {  # <signature>
  [ -n "$1" ] && [ -f "$INPUTS" ] && [ "$(cat "$INPUTS")" = "$1" ] \
    && [ $(($(date +%s) - $(mtime "$INPUTS"))) -lt "$MAX_AGE" ]
}

# Mark the lock as still in use. take_lock reclaims a lock older than LOCK_TTL,
# so the holder touches it while it waits and between the stages of each pass:
# a pass that outlasts MIN_INTERVAL never waits, and back-to-back passes would
# otherwise let the lock age out under a live holder.
hold_lock() {
  touch "$LOCK" 2>/dev/null || true
}

# Sleep until <epoch>, keeping the lock fresh so a long wait is never reclaimed.
wait_until() {  # <epoch>
  while [ "$(date +%s)" -lt "$1" ]; do
    hold_lock
    sleep 1
  done
}

# One pass: consume the pending request, then rebuild if the payload moved.
refresh_once() {
  local tmp sum out inputs built note
  if [ "$FORCE" != 1 ]; then
    wait_until $(($(mtime "$PENDING") + DEBOUNCE))
    [ ! -f "$STAMP" ] || wait_until $(($(mtime "$STAMP") + MIN_INTERVAL))
  fi
  rm -f "$PENDING"
  if "$SCRIPT_DIR/fm-bearings-board.sh" ended >/dev/null 2>&1; then
    log_skip "skipped: the board session is ended"
    return 0
  fi
  if ! lavish_reachable; then
    log_skip "skipped: lavish-axi is not on PATH and no earlier refresh recorded where it is"
    return 1
  fi
  hold_lock
  publish_verdicts
  hold_lock
  inputs=$(input_signature 2>/dev/null) || inputs=
  if [ "$FORCE" != 1 ] && inputs_unchanged "$inputs"; then
    log_skip "skipped: no input changed since the last pass"
    flush_call_change
    return 0
  fi
  : >"$STAMP"
  tmp=$(mktemp "$STATE/.board-refresh.payload.XXXXXX") || return 1
  if ! "$PAYLOAD" >"$tmp" 2>>"$LOG"; then
    rm -f "$tmp"
    [ -z "$inputs" ] || printf '%s\n' "$inputs" >"$INPUTS"
    log_failure "payload generation failed"
    return 1
  fi
  hold_lock
  [ -z "$inputs" ] || printf '%s\n' "$inputs" >"$INPUTS"
  sum=$( { jq -S -c 'del(.generated)' "$tmp"; cksum < "$TEMPLATE" 2>/dev/null
           "$SCRIPT_DIR/fm-bearings-board.sh" broken-verdicts 2>/dev/null; } \
    | cksum | awk '{print $1 "-" $2}')
  if [ "$FORCE" != 1 ] && [ -f "$SUM" ] && [ "$(cat "$SUM")" = "$sum" ]; then
    rm -f "$tmp"
    log_skip "skipped: the board data has not changed"
    flush_call_change
    return 0
  fi
  printf '%s\n' "$sum" >"$SUM"
  if out=$("$SCRIPT_DIR/fm-bearings-board.sh" build --no-reopen "$tmp" 2>&1); then
    rm -f "$NOTIFIED"
    built=$(printf '%s\n' "$out" | sed -n 's/^data: //p' | head -n 1)
    note=$( { [ -f "$built" ] && built_board_data "$built" | jq -r '.cards_to_fix_note // empty'; } 2>/dev/null)
    log "rebuilt board${note:+; $note}"
    notify_call_change "$built"
    notify_broken_owners "$built"
    rm -f "$tmp"
    return 0
  fi
  if ! { chmod 600 "$tmp" && mv -f "$tmp" "$REFUSED"; } 2>/dev/null; then
    rm -f "$tmp"
  fi
  log_failure "board build refused: $(printf '%s' "$out" | tail -n 1)"
  return 1
}

# The script path a process runs, when it is a refresher pass (not a kick).
refresher_script() {  # <pid>
  local arg script='' cwd
  while IFS= read -r -d '' arg; do
    case "$arg" in
      --kick) return 1 ;;
      */fm-board-refresh.sh|fm-board-refresh.sh) [ -n "$script" ] || script=$arg ;;
    esac
  done < "/proc/$1/cmdline" 2>/dev/null
  [ -n "$script" ] || return 1
  case "$script" in
    /*) ;;
    *) cwd=$(readlink "/proc/$1/cwd" 2>/dev/null) || return 1; script="$cwd/$script" ;;
  esac
  printf '%s\n' "$script"
}

# One variable from a process's starting environment.
proc_env() {  # <pid> <name>
  local kv
  while IFS= read -r -d '' kv; do
    case "$kv" in "$2="*) printf '%s\n' "${kv#*=}"; return 0 ;; esac
  done < "/proc/$1/environ" 2>/dev/null
  return 1
}

replace_foreign_refresher() {
  local pid script home state kids kid comm busy deadline
  [ -d /proc/self ] && [ -d "$LOCK" ] || return 0
  [ "$FM_HOME/bin/fm-board-refresh.sh" -ef "${BASH_SOURCE[0]}" ] || return 0
  for pid in /proc/[0-9]*; do
    pid=${pid#/proc/}
    [ "$pid" != "$$" ] || continue
    script=$(refresher_script "$pid") || continue
    [ ! "$script" -ef "${BASH_SOURCE[0]}" ] || continue
    home=$(proc_env "$pid" FM_HOME) || home=$(cd "$(dirname "$script")/.." 2>/dev/null && pwd) || continue
    state=$(proc_env "$pid" FM_STATE_OVERRIDE) || state="$home/state"
    [ "$state" -ef "$STATE" ] || continue
    deadline=$(($(date +%s) + LOCK_TTL))
    while :; do
      kids=$(pgrep -P "$pid" 2>/dev/null)
      busy=0
      for kid in $kids; do
        comm=$(cat "/proc/$kid/comm" 2>/dev/null) || continue
        [ "$comm" = sleep ] || busy=1
      done
      [ "$busy" = 1 ] || break
      if [ "$(date +%s)" -ge "$deadline" ]; then
        log "left a busy refresher from $(dirname "$(dirname "$script")") (pid $pid) running"
        return 0
      fi
      sleep 0.2
    done
    # shellcheck disable=SC2086
    kill -TERM "$pid" $kids 2>/dev/null || continue
    deadline=$(($(date +%s) + 10))
    while kill -0 "$pid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do sleep 0.1; done
    log "replaced a refresher from $(dirname "$(dirname "$script")") (pid $pid)"
  done
}

replace_foreign_refresher

rc=0
# Re-check after releasing the lock: a request that arrived just as the last
# pass finished found the lock held and left its mark for this loop to serve.
while [ -f "$PENDING" ] && take_lock; do
  trap 'rmdir "$LOCK" 2>/dev/null' EXIT
  while [ -f "$PENDING" ]; do
    refresh_once || rc=1
    FORCE=0
  done
  rmdir "$LOCK" 2>/dev/null
  trap - EXIT
done
exit "$rc"
