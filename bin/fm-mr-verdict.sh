#!/usr/bin/env bash
# fm-mr-verdict.sh - turn the MR review prompt's verdict into a card line and
# an understand-page size.
#
# Usage:
#   fm-mr-verdict.sh card <verdict-json-file|->
#   fm-mr-verdict.sh size <verdict-json-file|->
#
# Input is the section F1 JSON object that the ralph-skills `mr-risk` skill
# reports for one GitLab MR. This script reads only `verdict`
# (AUTO_APPROVE, HUMAN_REVIEW_REQUIRED or NOT_READY) and `complexity_score`
# (an integer 1-5, or null when the verdict is NOT_READY). It never runs the
# skill and never talks to GitLab: an agent runs mr-risk, saves the JSON, and
# passes it here. Like mr-risk, it only reports; nothing here approves,
# comments on or merges an MR.
#
# card  Print one line for the MR's review or understand card, for the hold
#       reason (bin/fm-captain-hold.sh notes a GitLab MR link whose reason
#       lacks it):
#         Review verdict: second reviewer needed - complexity 4/5
#       The reviewer part is "second reviewer needed" (HUMAN_REVIEW_REQUIRED),
#       "no second reviewer needed" (AUTO_APPROVE) or "not ready for review"
#       (NOT_READY); a null complexity prints "complexity unknown".
# size  Print the understand page's size, three lines:
#         level: short | medium | long
#         questions: <why-questions to open the page with>
#         cap: <most questions the page may hold, all drills included>
#       Complexity 1-2 is short (3 questions, cap 8), 3 or unknown is medium
#       (5, cap 15), 4-5 is long (8, cap 25). A second reviewer being needed
#       raises short to medium. No size exceeds a cap of 25.
#
# Exit 0 on success, 2 on usage error or input that is not a valid verdict
# object (the reason goes to stderr).
set -euo pipefail

usage() {
  sed -n '5,7p' "$0" | sed 's/^# //'
}

die() {
  printf 'fm-mr-verdict: %s\n' "$1" >&2
  exit 2
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
[ "$#" -eq 2 ] || { usage >&2; exit 2; }
mode=$1
src=$2
case "$mode" in
  card|size) : ;;
  *) usage >&2; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || die "jq is required"

if [ "$src" = - ]; then
  json=$(cat)
else
  [ -f "$src" ] || die "no such file: $src"
  json=$(cat -- "$src")
fi

# One tab-separated line: verdict, complexity (or "null"); refuses anything else.
fields=$(printf '%s' "$json" | jq -er '
  if type != "object" then error("not a JSON object") else . end
  | .verdict as $v
  | (.complexity_score // null) as $c
  | if ($v | IN("AUTO_APPROVE", "HUMAN_REVIEW_REQUIRED", "NOT_READY") | not)
      then error("verdict must be AUTO_APPROVE, HUMAN_REVIEW_REQUIRED or NOT_READY")
    elif $c == null and $v != "NOT_READY"
      then error("complexity_score is missing; only a NOT_READY verdict may omit it")
    elif $c != null and (($c | type) != "number" or $c != ($c | floor) or $c < 1 or $c > 5)
      then error("complexity_score must be an integer from 1 to 5")
    else "\($v)\t\($c // "null")" end
' 2>&1) || die "${fields:-input is not valid JSON}"
verdict=${fields%%$'\t'*}
complexity=${fields#*$'\t'}

if [ "$mode" = card ]; then
  case "$verdict" in
    AUTO_APPROVE) who="no second reviewer needed" ;;
    HUMAN_REVIEW_REQUIRED) who="second reviewer needed" ;;
    NOT_READY) who="not ready for review" ;;
  esac
  if [ "$complexity" = null ]; then
    how="complexity unknown"
  else
    how="complexity $complexity/5"
  fi
  printf 'Review verdict: %s - %s\n' "$who" "$how"
  exit 0
fi

case "$complexity" in
  1|2) level=short ;;
  4|5) level=long ;;
  *) level=medium ;;
esac
if [ "$level" = short ] && [ "$verdict" = HUMAN_REVIEW_REQUIRED ]; then
  level=medium
fi
case "$level" in
  short) questions=3 cap=8 ;;
  medium) questions=5 cap=15 ;;
  long) questions=8 cap=25 ;;
esac
printf 'level: %s\nquestions: %s\ncap: %s\n' "$level" "$questions" "$cap"
