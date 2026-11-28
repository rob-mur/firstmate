#!/usr/bin/env bash
# fm-self-follow.sh - follow an opted-in self-update source branch without a
# manual /updatefirstmate run.
#
# Usage:
#   fm-self-follow.sh poll
#   fm-self-follow.sh run <commit>   (internal: started detached by poll)
#
# Opt-in only: nothing happens unless $FM_HOME/config/self-update-source carries
# the "auto" flag (docs/configuration.md "Self-update source" owns the format;
# bin/fm-self-update-source-lib.sh is its one reader). A home without it keeps
# the manual /updatefirstmate path exactly as before.
#
# poll is the light check bin/fm-watch.sh runs on every check sweep. It reads
# the source branch's current commit with one bounded `git ls-remote` (no
# objects are fetched) and starts at most one `run` per distinct commit:
#   - a commit equal to the last one it handled, or to the primary checkout's
#     own HEAD, is recorded as handled and stays silent;
#   - any other commit is recorded as handled BEFORE run starts, so a target
#     the run refuses is never retried; the next move of the branch is a new
#     target and is tried once in turn. A run that is still busy is left alone.
# run is detached (its own process group, nohup, stdio closed), because a second
# mate restart can wait many minutes, and it holds $STATE/.self-follow.lock while
# it works. It runs the /updatefirstmate mechanics end to end:
#   1. bin/fm-update.sh, which moves the primary and the local second mates
#      (with the "rebuilt" flag also to a branch that is not a fast-forward,
#      bin/fm-ff-lib.sh ff_rebuilt_move);
#   2. only when the primary moved, bin/fm-secondmate-restart.sh with the whole
#      restart-secondmates list, and the re-read steer through bin/fm-send.sh to
#      each mate on the nudge-secondmates list;
#   3. one report line in $STATE/.self-follow/report.
# The next poll turns that report into ONE wake, check: self-follow: <line>,
# naming the primary's old..new commits, whether AGENTS.md, bin/ or
# .agents/skills/ changed (then the running firstmate must re-read AGENTS.md),
# the backup branch of a rebuilt move, and each second mate's outcome. A refused
# move is the same single wake with the refusal reason, and no mate restarts.
# poll also reports, once each: an unusable config file that names "auto", a
# source branch that cannot be read for three polls in a row, and a run that
# stopped without writing its report.
# Every reported line is queued with fm_wake_append before it is printed, so
# the watcher only rings; a failed append keeps the report for the next poll.
#
# State lives in $STATE/.self-follow/: handled (the last commit started or
# skipped), running (the commit a run was started for), report, error (the
# last config error reported), and unreachable (the failed-poll count).
#
# Test seams: FM_SELF_FOLLOW_UPDATE_BIN, FM_SELF_FOLLOW_RESTART_BIN and
# FM_SELF_FOLLOW_SEND_BIN replace the three commands run calls;
# FM_SELF_FOLLOW_LS_REMOTE_SECS bounds the ls-remote (default 20).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
export FM_HOME

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-self-update-source-lib.sh
. "$SCRIPT_DIR/fm-self-update-source-lib.sh"

SOURCE_FILE="$FM_HOME/config/self-update-source"
DIR="$STATE/.self-follow"
LOCK="$STATE/.self-follow.lock"
UPDATE_BIN="${FM_SELF_FOLLOW_UPDATE_BIN:-$SCRIPT_DIR/fm-update.sh}"
RESTART_BIN="${FM_SELF_FOLLOW_RESTART_BIN:-$SCRIPT_DIR/fm-secondmate-restart.sh}"
SEND_BIN="${FM_SELF_FOLLOW_SEND_BIN:-$SCRIPT_DIR/fm-send.sh}"
LS_REMOTE_SECS="${FM_SELF_FOLLOW_LS_REMOTE_SECS:-20}"
UNREACHABLE_REPORT_AT=3
# A run takes its lock within moments of starting; a running marker with a free
# lock is only treated as a stopped run after this grace.
RUN_START_GRACE=120
REREAD_STEER='firstmate was updated to the latest - please re-read your AGENTS.md to pick up the new instructions.'

usage() { echo "usage: fm-self-follow.sh poll | run <commit>" >&2; }

state_dir() {
  [ -d "$DIR" ] || mkdir -p "$DIR"
}

read_file() {  # <path>
  [ -f "$1" ] || return 0
  head -1 "$1" 2>/dev/null || true
}

write_file() {  # <path> <line>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  printf '%s\n' "$2" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$1" || { rm -f -- "$tmp"; return 1; }
}

file_age() {  # <path>
  local now mtime
  now=$(date +%s)
  mtime=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo "$now")
  echo $(( now - mtime ))
}

# Queue the wake, then print it for the watcher. Returns 1 when it could not be
# queued, so the caller keeps whatever would report it again.
report() {  # <line>
  fm_wake_append check self-follow "check: self-follow: $1" || return 1
  printf '%s\n' "$1"
}

primary_head() {
  git -C "$FM_ROOT" rev-parse --verify --quiet HEAD 2>/dev/null || true
}

short() {  # <commit>
  git -C "$FM_ROOT" rev-parse --short "$1" 2>/dev/null || printf '%s\n' "${1:0:7}"
}

remote_commit() {
  local out commit
  out=$(GIT_TERMINAL_PROMPT=0 fm_run_timed "$LS_REMOTE_SECS" \
    git -C "$FM_ROOT" ls-remote -- "$SELF_UPDATE_SOURCE" "refs/heads/$SELF_UPDATE_BRANCH" \
    </dev/null 2>/dev/null) || return 1
  commit=${out%%[[:space:]]*}
  case "$commit" in
    ''|*[!0-9a-f]*) return 1 ;;
  esac
  printf '%s\n' "$commit"
}

run_start() {  # <commit>
  ( set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-self-follow.sh" run "$1" </dev/null >/dev/null 2>&1 & )
}

run_busy() {
  fm_lock_try_acquire "$LOCK" || return 0
  fm_lock_release "$LOCK" || true
  return 1
}

cmd_poll() {
  [ -e "$SOURCE_FILE" ] || [ -L "$SOURCE_FILE" ] || return 0
  local reported err count commit handled running head
  if ! fm_self_update_source_read "$SOURCE_FILE" "$FM_ROOT"; then
    # Only a file that asks to be followed is this command's business.
    grep -qw auto "$SOURCE_FILE" 2>/dev/null || return 0
    state_dir
    err="config/self-update-source is unusable, so this home does not follow it: $SELF_UPDATE_ERROR"
    reported=$(read_file "$DIR/error")
    [ "$reported" != "$err" ] || return 0
    report "$err" || return 0
    write_file "$DIR/error" "$err" || true
    return 0
  fi
  rm -f -- "$DIR/error"
  [ "$SELF_UPDATE_AUTO" = yes ] || return 0
  state_dir

  run_busy && return 0
  if [ -f "$DIR/report" ]; then
    report "$(read_file "$DIR/report")" || return 0
    rm -f -- "$DIR/report" "$DIR/running"
    return 0
  fi
  running=$(read_file "$DIR/running")
  if [ -n "$running" ]; then
    [ "$(file_age "$DIR/running")" -ge "$RUN_START_GRACE" ] || return 0
    report "the update to $SELF_UPDATE_SOURCE $SELF_UPDATE_BRANCH $(short "$running") stopped before it reported; run /updatefirstmate to see where it stands" || return 0
    rm -f -- "$DIR/running"
    return 0
  fi

  if ! commit=$(remote_commit); then
    count=$(read_file "$DIR/unreachable")
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    count=$(( count + 1 ))
    write_file "$DIR/unreachable" "$count" || true
    [ "$count" -eq "$UNREACHABLE_REPORT_AT" ] || return 0
    report "cannot read $SELF_UPDATE_SOURCE $SELF_UPDATE_BRANCH for $count checks in a row, so this home is not following it" || return 0
    return 0
  fi
  rm -f -- "$DIR/unreachable"

  handled=$(read_file "$DIR/handled")
  [ "$commit" != "$handled" ] || return 0
  head=$(primary_head)
  if [ "$commit" = "$head" ]; then
    write_file "$DIR/handled" "$commit" || true
    return 0
  fi
  # Record the target before anything runs, so it is started at most once.
  write_file "$DIR/handled" "$commit" || return 0
  write_file "$DIR/running" "$commit" || return 0
  run_start "$commit"
}

# --- run -------------------------------------------------------------------

list_ids() {  # <action line value>
  local v=$1
  v=${v# }
  [ "$v" != none ] || v=""
  printf '%s\n' "$v"
}

field() {  # <output> <prefix>
  printf '%s\n' "$1" | sed -n "s/^$2//p" | head -1
}

cmd_run() {
  local target=${1:-} old new out rc=0 primary restart_list nudge_list reread
  local line instr backup outcome mates="" id restart_out restart_rc fetched
  [ -n "$target" ] || { usage; exit 1; }
  state_dir
  fm_lock_try_acquire "$LOCK" || exit 0
  trap 'fm_lock_release "$LOCK" || true' EXIT
  old=$(primary_head)

  out=$(FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" "$UPDATE_BIN" 2>&1) || rc=$?
  new=$(primary_head)
  if fm_self_update_source_read "$SOURCE_FILE" "$FM_ROOT" \
    && fetched=$(git -C "$FM_ROOT" rev-parse --verify --quiet "$SELF_UPDATE_REF^{commit}" 2>/dev/null); then
    # The branch may have moved again since poll; that commit is handled too.
    [ -z "$fetched" ] || write_file "$DIR/handled" "$fetched" || true
  fi
  local where="${SELF_UPDATE_SOURCE:-the self-update source} ${SELF_UPDATE_BRANCH:-}"
  where=${where% }

  if [ "$rc" -ne 0 ]; then
    line=$(printf '%s\n' "$out" | grep -m1 '^error:' || printf '%s\n' "$out" | head -1)
    outcome="firstmate did not move to $where $(short "$target"): the update stopped: ${line:-exit $rc}"
  else
    primary=$(field "$out" 'firstmate: ')
    if [ "$old" = "$new" ]; then
      case "$primary" in
        "already current"*) outcome="" ;;
        "skipped: "*) outcome="firstmate did not move to $where $(short "$target"): ${primary#skipped: }" ;;
        *) outcome="firstmate did not move to $where $(short "$target"): ${primary:-the update printed no outcome}" ;;
      esac
    else
      instr=$(printf '%s\n' "$primary" | sed -n 's/.*(instructions changed: \([^)]*\)).*/\1/p')
      backup=$(printf '%s\n' "$primary" | sed -n 's/.*; old tip saved as \(.*\)$/\1/p')
      outcome="firstmate moved $(short "$old")..$(short "$new") to $where"
      [ -z "$backup" ] || outcome="$outcome (old tip saved as $backup)"
      if [ -n "$instr" ]; then
        outcome="$outcome; instructions changed ($instr): re-read AGENTS.md"
      else
        outcome="$outcome; instructions unchanged"
      fi
      reread=$(field "$out" 'reread-firstmate: ')
      [ "$reread" != yes ] || [ -n "$instr" ] || outcome="$outcome; re-read AGENTS.md"

      restart_list=$(list_ids "$(field "$out" 'restart-secondmates:')")
      nudge_list=$(list_ids "$(field "$out" 'nudge-secondmates:')")
      if [ -n "$restart_list" ]; then
        restart_rc=0
        # shellcheck disable=SC2086 # the list is space-separated ids
        restart_out=$(FM_HOME="$FM_HOME" "$RESTART_BIN" $restart_list 2>&1) || restart_rc=$?
        while IFS= read -r line; do
          case "$line" in
            restarted:*|nudged:*|unreached:*) mates="$mates${mates:+; }$line" ;;
          esac
        done <<EOF
$restart_out
EOF
        if [ -z "$mates" ] && [ "$restart_rc" -ne 0 ]; then
          mates="restart failed (exit $restart_rc): $(printf '%s\n' "$restart_out" | head -1)"
        fi
      fi
      for id in $nudge_list; do
        if FM_HOME="$FM_HOME" "$SEND_BIN" "$id" "$REREAD_STEER" >/dev/null 2>&1; then
          mates="$mates${mates:+; }re-read message sent: $id"
        else
          mates="$mates${mates:+; }re-read message failed: $id"
        fi
      done
      while IFS= read -r line; do
        case "$line" in
          "secondmate "*": skipped: "*) mates="$mates${mates:+; }left as-is: ${line#secondmate }" ;;
        esac
      done <<EOF
$out
EOF
      outcome="$outcome; second mates: ${mates:-none live}"
    fi
  fi

  if [ -n "$outcome" ]; then
    write_file "$DIR/report" "$outcome" || true
  fi
  rm -f -- "$DIR/running"
}

case "${1:-}" in
  poll) [ $# -eq 1 ] || { usage; exit 1; }; cmd_poll ;;
  run) [ $# -eq 2 ] || { usage; exit 1; }; cmd_run "$2" ;;
  -h|--help) usage; exit 0 ;;
  *) usage; exit 1 ;;
esac
