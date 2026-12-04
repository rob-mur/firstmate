#!/usr/bin/env bash
# fm-card-check.sh - one deterministic pass over this home's captain-call cards.
#
# Usage:
#   fm-card-check.sh [--dry-run]
#   fm-card-check.sh --help
#
# Every open captain call should have exactly one live card the captain can
# act on, and that card should pass the board's page check. The watcher's
# check sweep (bin/fm-watch.sh) runs this once per sweep for FM_HOME. It reads
# the open calls from bin/fm-captain-calls.sh (no forge lookups) and finds:
#
#   missing   a secondmate home only: an active captain hold whose
#             `captain-hold-<task>-<n>` needs-decision key is not open on this
#             home's parent channel (bin/fm-parent-channel-lib.sh), so the
#             parent shows no card for it. Repair: `fm-captain-hold.sh
#             republish <task>`.
#   duplicate a home with config/board-verdicts-command: two or more open
#             calls for one task of one home. Flagged only.
#   broken    a home with config/board-verdicts-command: a card the board's
#             page check faults, as `fm-bearings-board.sh broken-verdicts`
#             reports it, or a note that those verdicts are stale or
#             unreadable. Flagged only: rewording a card needs judgment.
#   left      a home with config/board-outbox naming the board's outbox.jsonl
#             (docs/configuration.md "Board outbox"): an open call whose card
#             was answered on the board at or after the call was raised, more
#             than FM_CARD_CHECK_ANSWER_GRACE seconds ago (default 900), and
#             is still open. The answer moved the card off the captain's
#             column although the call still waits on the captain. Each
#             finding says whether handled.jsonl beside the outbox marks that
#             answer handled. Repair, for a question back (an answer with no
#             option) on a main-home hold: `fm-captain-hold.sh restamp
#             <task>`, which re-raises the card. An option answer, or a call
#             of another home, is flagged only.
#
# Each finding is recorded once, as
#   signal [at=<epoch>]: card check: <key>: <finding>; <repair or "flagged">
# appended to state/card-check.status, which wakes firstmate and, with
# config/fleet-ledger present, enters the fleet ledger. The finding set that is
# still unrepaired lives in state/.card-check-seen (one `<kind>\t<key>\t<id>`
# line each); a finding already listed there is not recorded again, a repair
# that succeeds leaves nothing listed, and the file is rewritten only when the
# set changes and never created for an empty set. A pass with nothing wrong
# and nothing changed therefore writes nothing. A failed repair is recorded
# with its failure and retried on later passes without being recorded again.
# --dry-run prints the lines a pass would record, repairs nothing, and writes
# nothing.
#
# Environment: FM_HOME (default this repository), FM_STATE_OVERRIDE,
# FM_CONFIG_OVERRIDE, FM_CARD_CHECK_NOW (epoch used as now), and
# FM_CARD_CHECK_ANSWER_GRACE.
#
# Exit 0 after a pass (findings or not), 1 when the open calls cannot be read,
# 2 on usage.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; }

DRY=0
case "${1:-}" in
  '') ;;
  --dry-run) DRY=1 ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { usage >&2; exit 2; }

NOW=${FM_CARD_CHECK_NOW:-$(date +%s)}
GRACE=${FM_CARD_CHECK_ANSWER_GRACE:-900}
case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac
case "$GRACE" in ''|*[!0-9]*) GRACE=900 ;; esac
LEDGER="$STATE/.card-check-seen"
RECORD="$STATE/card-check.status"

if ! calls=$(FM_CAPTAIN_CALLS_PR_CHECK=0 "$SCRIPT_DIR/fm-captain-calls.sh" 2>/dev/null) \
  || ! printf '%s' "$calls" | jq -e '.calls | type == "array"' >/dev/null 2>&1; then
  printf 'fm-card-check: the open captain calls could not be read\n' >&2
  exit 1
fi

# Findings, one per line: kind TAB key TAB id TAB repair TAB text.
# repair is "-" (flag only) or "<subcommand> <task>" for fm-captain-hold.sh.
findings=

# missing: a secondmate home's held call that its parent channel does not show.
dest=
if dest=$(fm_parent_channel_destination "$FM_HOME" "$STATE" 2>/dev/null); then
  open_keys=
  [ ! -f "$dest" ] || open_keys=$(status_open_decisions "$dest" secondmate 2>/dev/null | cut -f1)
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    if ! printf '%s\n' "$open_keys" | grep -q -- "^captain-hold-$task-[0-9][0-9]*\$"; then
      findings+="missing"$'\t'"$task"$'\t'"parent"$'\t'"republish $task"$'\t'"held for the captain here but the parent shows no card for it"$'\n'
    fi
  done < <(printf '%s' "$calls" | jq -r '.calls[] | select(.source == "main-hold") | .task')
fi

if [ -e "$CONFIG/board-verdicts-command" ]; then
  # duplicate: more than one open call for one task of one home.
  findings+=$(printf '%s' "$calls" | jq -r '
    [.calls[] | select(.task != null)] | group_by([.home, .task])[] | select(length > 1)
    | (map(.key) | join(", ")) as $keys | length as $n
    | .[] | ["duplicate", .key, ($keys | @base64), "-",
        "one of \($n) open cards for task \(.task) of home \(.home) (\($keys))"] | @tsv')
  [ -z "$findings" ] || findings+=$'\n'
  # broken: the board's page check faults the card.
  verdicts=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-bearings-board.sh" broken-verdicts 2>/dev/null) \
    || verdicts='{"cards":[],"note":"the broken card verdicts could not be read"}'
  findings+=$(printf '%s' "$verdicts" | jq -r '
    (.cards // [])[] | ["broken", .key, (.version // "-"), "-",
      "the board page check faults this card: \(.reason)"] | @tsv,
    (select(.note != null) | ["broken", "board", (.note | @base64), "-", .note] | @tsv)' 2>/dev/null)
  [ -z "$findings" ] || findings+=$'\n'
fi

# left: answered on the board, still open, so off the captain's column.
outbox=
if [ -f "$CONFIG/board-outbox" ]; then
  outbox=$(sed -n '1{s/[[:space:]]*$//;p;}' "$CONFIG/board-outbox")
  case "$outbox" in \~/*) outbox="$HOME/${outbox#\~/}" ;; esac
fi
if [ -n "$outbox" ] && [ -f "$outbox" ]; then
  handled="$(dirname "$outbox")/handled.jsonl"
  [ -f "$handled" ] || handled=/dev/null
  findings+=$(jq -nr --argjson now "$NOW" --argjson grace "$GRACE" \
    --argjson calls "$calls" \
    --slurpfile answers <(jq -cR 'fromjson? | select(type == "object" and .kind == "answer")' "$outbox") \
    --slurpfile handled <(jq -cR 'fromjson? | select(type == "object")' "$handled") '
    def epoch: if type == "string" then (try (sub("\\.[0-9]+"; "") | sub("(\\+00:?00)$"; "Z") | fromdateiso8601) catch null) else null end;
    $calls.calls[] | select(.raised_at != null) as $c
    | ($c.raised_at | epoch) as $raised
    | select($raised != null)
    | [$answers[] | select(.key == $c.key) | . + {e: (.at | epoch)}
        | select(.e != null and .e >= $raised)] | sort_by(.e) | last
    | select(. != null and ($now - .e) > $grace)
    | . as $a
    | ([$handled[] | select(.key == $c.key) | (.at | epoch)] | map(select(. != null and . >= $a.e)) | length > 0) as $done
    | ((.option // "") == "") as $question
    | ["left", $c.key, $a.at,
        (if $question and $c.source == "main-hold" then "restamp \($c.task)" else "-" end),
        "still waiting on the captain but its card left the captain column on a board "
        + (if $question then "question back" else "answer (option \(.option))" end)
        + " at \($a.at), " + (if $done then "marked handled" else "never handled" end)]
    | @tsv' 2>/dev/null)
  [ -z "$findings" ] || findings+=$'\n'
fi

seen=
[ ! -f "$LEDGER" ] || seen=$(cat -- "$LEDGER")
remaining=
lines=
while IFS=$'\t' read -r kind key id repair text; do
  [ -n "$kind" ] || continue
  fp="$kind"$'\t'"$key"$'\t'"$id"
  new=1
  printf '%s\n' "$seen" | grep -Fxq -- "$fp" && new=0
  outcome=flagged
  repaired=0
  if [ "$repair" != "-" ]; then
    if [ "$DRY" = 1 ]; then
      outcome="would run fm-captain-hold.sh $repair"
    elif err=$("$SCRIPT_DIR/fm-captain-hold.sh" "${repair%% *}" "${repair#* }" 2>&1 >/dev/null); then
      repaired=1
      case "${repair%% *}" in
        restamp) outcome="put back on the captain column (hold re-raised)" ;;
        republish) outcome="card re-sent to the parent" ;;
      esac
    else
      outcome="repair failed: $(printf '%s' "$err" | tr '\n' ' ' | cut -c1-200)"
    fi
  fi
  [ "$repaired" = 1 ] || remaining+="$fp"$'\n'
  [ "$new" = 1 ] || continue
  lines+="signal [at=$NOW]: card check: $key: $text; $outcome"$'\n'
done <<EOF
$findings
EOF

[ -z "$lines" ] || printf '%s' "$lines"
[ "$DRY" = 0 ] || exit 0

if [ -n "$lines" ]; then
  printf '%s' "$lines" >> "$RECORD" || { printf 'fm-card-check: cannot append %s\n' "$RECORD" >&2; exit 1; }
  if [ -e "$CONFIG/fleet-ledger" ] && [ -x "$SCRIPT_DIR/fm-fleet-ledger.sh" ]; then
    "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$CONFIG" "$RECORD" >/dev/null 2>&1 || true
  fi
fi
remaining=$(printf '%s' "$remaining" | sed '/^$/d' | sort -u)
seen_sorted=$(printf '%s\n' "$seen" | sed '/^$/d' | sort -u)
if [ "$remaining" != "$seen_sorted" ]; then
  if [ -z "$remaining" ] && [ ! -e "$LEDGER" ]; then
    :
  else
    tmp=$(mktemp "$STATE/.card-check-seen.XXXXXX") || exit 1
    [ -z "$remaining" ] || printf '%s\n' "$remaining" > "$tmp"
    mv -f -- "$tmp" "$LEDGER" || { rm -f -- "$tmp"; exit 1; }
  fi
fi
exit 0
