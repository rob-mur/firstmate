#!/usr/bin/env bash
# fm-ralph-steps.sh - does a ralph-made MR have a result for QA, break and /pr?
#
# Usage:
#   fm-ralph-steps.sh --description <file> [--evidence <file>]...
#
# A worker runs this before it reports a PR or MR that the ralph loop made as
# ready or for review (the worker contract in bin/fm-brief.sh names it). It
# reads only the files it is given and never calls a forge: the worker saves
# the MR description, the MR comments and the ralph run summary first.
#
#   --description <file>  the MR description as posted (required)
#   --evidence <file>     more text to search: MR comments, the ralph run
#                         summary, or both (repeatable)
#
# Output, one line per step, then one verdict line:
#   qa: recorded | skipped: <reason> | missing
#   break: recorded | skipped: <reason> | missing
#   pr: recorded | missing
#   complete                      exit 0, every step has a result
#   incomplete: <steps>           exit 1, the steps to run or name on the card
# Exit 2 is a usage or read error.
#
# A skipped step has no result: it counts as incomplete, and its reason is
# printed so the worker can name it on the card.
#
# What counts as a result. The headings and summary fields below are the
# contracts of the ralph skills (ralph, ralph-qa, ralph-break, ralph-code),
# which live outside this repository. A clean QA or break run posts nothing on
# the MR, so its result is only in the ralph run summary.
#   qa     a "QA gap" comment heading, or a "QA round: <verdict>" summary field
#          ("qa skipped: <reason>" or a "skipped" verdict is skipped)
#   break  a "Break: introduced defect" or "Advisory: pre-existing defect" or
#          "Advisory: trim candidate" comment heading, or a
#          "break round: <verdict>" summary field ("break skipped: <reason>"
#          or a "skipped" verdict is skipped)
#   pr     the description has the "## Approach" section of the ralph-code
#          MR description template, which the /pr step writes
set -u

usage() {
  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  printf 'fm-ralph-steps: %s\n' "$1" >&2
  exit 2
}

DESCRIPTION=
EVIDENCE=()
while [ $# -gt 0 ]; do
  case $1 in
    --description)
      [ $# -ge 2 ] || die "--description needs a file"
      DESCRIPTION=$2
      shift 2
      ;;
    --evidence)
      [ $# -ge 2 ] || die "--evidence needs a file"
      EVIDENCE+=("$2")
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

[ -n "$DESCRIPTION" ] || die "--description is required (see --help)"
for f in "$DESCRIPTION" ${EVIDENCE[@]+"${EVIDENCE[@]}"}; do
  [ -f "$f" ] && [ -r "$f" ] || die "cannot read: $f"
done

ALL=$(cat "$DESCRIPTION" ${EVIDENCE[@]+"${EVIDENCE[@]}"}) || die "cannot read the input files"

# step_state <text> <comment-heading-ere> <summary-field> <skip-record>
# Prints "recorded", "skipped: <reason>" or "missing".
step_state() {
  local text=$1 heading=$2 field=$3 skip=$4 verdict reason=
  if printf '%s\n' "$text" | grep -Eiq "^[[:space:]>*_#-]*($heading)"; then
    echo recorded
    return
  fi
  # A summary field runs to the next ";" on its line.
  verdict=$(printf '%s\n' "$text" | grep -Eio "$field:[^;]*" | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+$//')
  while IFS= read -r v; do
    case $v in
      '') ;;
      [Ss]kipped*) [ -n "$reason" ] || reason=$(printf '%s' "$v" | sed -E 's/^[Ss]kipped:?[[:space:]]*//') ;;
      *) echo recorded; return ;;
    esac
  done <<<"$verdict"
  if [ -z "$reason" ]; then
    reason=$(printf '%s\n' "$text" | grep -Eio "$skip:.*" | head -n 1 | sed -E 's/^[^:]*:[[:space:]]*//')
  fi
  if [ -z "$reason" ] && printf '%s\n' "$text" | grep -Eiq "$skip|$field:[[:space:]]*skipped"; then
    reason='no reason given'
  fi
  if [ -n "$reason" ]; then
    printf 'skipped: %s\n' "$reason"
  else
    echo missing
  fi
}

QA=$(step_state "$ALL" 'QA gap' 'QA round' 'qa skipped')
BREAK=$(step_state "$ALL" 'Break: introduced defect|Advisory: pre-existing defect|Advisory: trim candidate' 'break round' 'break skipped')
if grep -Eq '^##[[:space:]]+Approach[[:space:]]*$' "$DESCRIPTION"; then
  PR=recorded
else
  PR=missing
fi

printf 'qa: %s\nbreak: %s\npr: %s\n' "$QA" "$BREAK" "$PR"

MISSING=
[ "$QA" = recorded ] || MISSING="$MISSING qa"
[ "$BREAK" = recorded ] || MISSING="$MISSING break"
[ "$PR" = recorded ] || MISSING="$MISSING pr"
if [ -z "$MISSING" ]; then
  echo complete
  exit 0
fi
printf 'incomplete:%s\n' "$MISSING"
exit 1
