#!/usr/bin/env bash
# fm-captain-posture.sh - publish the captain's fleet-wide posture once, as one
# home-level record, instead of steering every second mate with it.
#
# Usage:
#   fm-captain-posture.sh set <info|restrict> [--ring <secondmate-id>]... <text...>
#   fm-captain-posture.sh clear
#   fm-captain-posture.sh show
#
# The record is state/captain-posture in this home:
#   schema=fm-captain-posture.v1
#   generation=<unique token, new on every set>
#   set_epoch=<epoch seconds>
#   kind=info|restrict
#   text=<one line>
# Each second mate bound to this home over a local route reads it at its next
# wake: bin/fm-wake-drain.sh prints a CAPTAIN POSTURE section once per
# generation (and in full at session start), and once more when it is cleared.
#
# Kinds:
#   info      the posture changes nothing a mate is doing (the captain is away
#             or winding down, a usage limit cleared). No mate is steered.
#   restrict  the posture forbids work (a pause). A mate is steered only when
#             its published state/home-summary.json shows work in progress -
#             state=active_child_work, a nonempty active_children, or an
#             in-flight child in state working - or when that summary is
#             missing, unreadable or marked invalid, so an unknown mate is
#             always told. An idle mate reads the posture at its next wake.
# Every kind steers each remote-route mate (it cannot read this home's record)
# and each mate named by --ring, for example a mate stopped on a usage limit
# that needs a doorbell to resume.
#
# Live mates come from this home's state/*.meta records with kind=secondmate
# (live_secondmate_meta_records in bin/fm-ff-lib.sh). Each steer goes through
# bin/fm-send.sh and is reported as `rang <id> (<reason>)`; each mate left to
# read the record is reported as `skipped <id> (<reason>)`. A failed steer is
# reported and makes the command exit 1 after every mate was tried.
# FM_CAPTAIN_POSTURE_SEND replaces the fm-send command (tests only).
set -u

usage() { sed -n '2,/^set -u$/p' "$0" | sed 's/^# \{0,1\}//; $d'; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
RECORD="$STATE/captain-posture"
SEND="${FM_CAPTAIN_POSTURE_SEND:-$SCRIPT_DIR/fm-send.sh}"

# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"

die() { printf 'fm-captain-posture: %s\n' "$*" >&2; exit 2; }

# 0 when the mate's published summary shows work in progress or cannot be
# trusted to show that it has none.
mate_is_busy() {
  local summary="$1/state/home-summary.json"
  [ -f "$summary" ] || return 0
  jq -e '
    (.valid != true)
    or (.state == "active_child_work")
    or (((.active_children // []) | length) > 0)
    or any((.in_flight_children // [])[]; .state == "working")
  ' "$summary" >/dev/null 2>&1 && return 0
  # jq exits 1 for false and >1 for unreadable JSON; only a clean false is idle.
  jq -e . "$summary" >/dev/null 2>&1 || return 0
  return 1
}

cmd_set() {
  local kind="${1:-}" text id home meta remote reason msg tmp rc=0 generation
  local -a ring=()
  case "$kind" in info|restrict) shift ;; *) die "set needs a kind: info or restrict" ;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --ring) [ -n "${2:-}" ] || die "--ring needs a second mate id"; ring+=("$2"); shift 2 ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  text=$(printf '%s' "$*" | tr '\n\r\t' '   ')
  [ -n "${text// /}" ] || die "set needs the posture text"
  mkdir -p "$STATE" || exit 1
  generation="$(date +%s).$$"
  tmp=$(mktemp "$STATE/.captain-posture.XXXXXX") || exit 1
  if ! printf 'schema=fm-captain-posture.v1\ngeneration=%s\nset_epoch=%s\nkind=%s\ntext=%s\n' \
      "$generation" "$(date +%s)" "$kind" "$text" > "$tmp" || ! mv -f -- "$tmp" "$RECORD"; then
    rm -f -- "$tmp"
    printf 'fm-captain-posture: could not write %s\n' "$RECORD" >&2
    exit 1
  fi
  printf 'posture %s set (%s): %s\n' "$generation" "$kind" "$text"

  msg="Captain posture changed ($kind): $text"
  while IFS='|' read -r id home _window meta; do
    [ -n "$id" ] || continue
    remote=$(grep '^remote_host=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    reason=
    if printf '%s\n' "${ring[@]+"${ring[@]}"}" | grep -Fxq -- "$id"; then
      reason="named by --ring"
    elif [ -n "$remote" ] || [ -z "$home" ]; then
      reason="no local route to the posture record"
    elif [ "$kind" = restrict ] && mate_is_busy "$home"; then
      reason="work in progress or unknown"
    fi
    if [ -z "$reason" ]; then
      printf 'skipped %s (reads the posture at its next wake)\n' "$id"
    elif FM_HOME="$FM_HOME" "$SEND" "$id" "$msg" >/dev/null 2>&1; then
      printf 'rang %s (%s)\n' "$id" "$reason"
    else
      printf 'failed %s (%s): the steer did not send\n' "$id" "$reason"
      rc=1
    fi
  done < <(live_secondmate_meta_records "$STATE" "$DATA/secondmates.md")
  return "$rc"
}

case "${1:-}" in
  set) shift; cmd_set "$@"; exit $? ;;
  clear)
    rm -f -- "$RECORD" || exit 1
    printf 'posture cleared\n'
    ;;
  show)
    if [ -f "$RECORD" ]; then cat "$RECORD"; else printf 'no posture in force\n'; fi
    ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
