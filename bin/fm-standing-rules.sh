#!/usr/bin/env bash
# fm-standing-rules.sh - list the captain's recorded rules that may cover a card.
#
# Before a worker or firstmate raises a card (a captain hold through
# bin/fm-captain-hold.sh hold, or a worker `needs-decision` line), it looks up
# whether the captain already ruled on that action. This script is the lookup.
# It never decides coverage: it prints candidate rules, and the caller reads
# them. A rule covers the card only when it names that concrete action for that
# project; then the caller acts under the rule and reports the outcome instead
# of asking. A loose or partial match never skips a card, and merges,
# destructive, irreversible, and security-sensitive actions still need what
# AGENTS.md requires.
#
# Sources: data/captain-shared.md, then data/captain.md, under the active data
# directory (FM_DATA_OVERRIDE, else $FM_HOME/data). An absent file is skipped.
# A present path that is not a readable regular file is an error (exit 1).
#
# Rule entries: each file is cut into entries at headings, blank lines, and
# list items that start at column 0 (`- `, `* `, or `1. `); indented lines stay
# with the entry above them. Fenced code blocks and HTML comments are skipped.
# Each entry is matched together with its nearest `#`/`##`/`###` heading.
#
# Matching: the action text and each entry are cut into words, lower-cased,
# and reduced to a crude stem (common suffixes removed, at most 6 characters).
# Words shorter than 4 letters and common filler words are dropped. An entry's
# score is the count of distinct action stems it contains, plus 1 when it names
# --project as a whole word. An entry is a candidate when its score is at least
# 2 and the entry text itself (not only its heading) contains an action stem.
# Candidates print highest score first (file order breaks ties), at most
# FM_STANDING_RULES_LIMIT (default 8), as:
#
#   rule <file>:<line> score=<n> matched=<stem,stem,...>
#     heading: <heading>
#     <entry text, one line, at most 400 characters>
#
# Exit status: 0 when at least one candidate printed, 3 when none matched,
# 1 on an unreadable source, 2 on a usage error.
#
# Usage: fm-standing-rules.sh --action <text> [--project <name>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LIMIT="${FM_STANDING_RULES_LIMIT:-8}"

usage() {
  echo "usage: fm-standing-rules.sh --action <text> [--project <name>]"
}

action='' project=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    --action) shift; [ "$#" -gt 0 ] || { usage >&2; exit 2; }; action=$1 ;;
    --project) shift; [ "$#" -gt 0 ] || { usage >&2; exit 2; }; project=$1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
[ -n "$(printf '%s' "$action" | tr -d '[:space:]')" ] || { echo "error: --action must not be empty" >&2; exit 2; }
case "$LIMIT" in ''|*[!0-9]*|0) LIMIT=8 ;; esac

files=()
for f in "$DATA/captain-shared.md" "$DATA/captain.md"; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    echo "error: $f must be a readable regular file" >&2
    exit 1
  fi
  files+=("$f")
done
[ "${#files[@]}" -gt 0 ] || exit 3

out=$(ACTION="$action" PROJECT="$project" LIMIT="$LIMIT" awk '
function stem(w) {
  if (length(w) > 6) sub(/(ations|ation|ings|ing|ions|ion|ed|es)$/, "", w)
  else if (length(w) > 4) sub(/(ing|ed|es)$/, "", w)
  sub(/s$/, "", w)
  sub(/e$/, "", w)
  return substr(w, 1, 6)
}
function words(text, set,   n, i, parts, w) {
  n = split(tolower(text), parts, /[^a-z0-9]+/)
  for (i = 1; i <= n; i++) {
    w = parts[i]
    if (length(w) < 4 || (w in STOP)) continue
    set[stem(w)] = 1
  }
}
function names_project(text,   rest, at, before, after) {
  rest = text
  while ((at = index(rest, proj)) > 0) {
    before = substr(rest, at - 1, 1); after = substr(rest, at + length(proj), 1)
    if (before !~ /[a-z0-9_-]/ && after !~ /[a-z0-9_-]/) return 1
    rest = substr(rest, at + 1)
  }
  return 0
}
function flush(   s, own, k, matched, e) {
  if (entry == "") return
  delete es; delete eo
  words(head " " entry, es)
  words(entry, eo)
  s = 0; own = 0; matched = ""
  for (k in AS) if (k in es) { s++; own += (k in eo); matched = matched (matched == "" ? "" : ",") k }
  if (proj != "" && names_project(" " tolower(entry) " ")) {
    s++; matched = matched (matched == "" ? "" : ",") "project:" proj
  }
  if (s >= 2 && own >= 1) {
    e = entry; gsub(/[ \t]+/, " ", e); sub(/^ /, "", e)
    if (length(e) > 400) e = substr(e, 1, 397) "..."
    nc++
    SCORE[nc] = s; ORD[nc] = nc
    TEXT[nc] = sprintf("rule %s:%d score=%d matched=%s\n  heading: %s\n  %s", FILENAME_SAVED, start, s, matched, (head == "" ? "(none)" : head), e)
  }
  entry = ""
}
BEGIN {
  split("this that with from have will should would could into onto when what which their there them they your about before after then than also only just does done been being were more most some such each every other over under need needs here like make want captain firstmate card cards task tasks decision question please option options recommended still because through these those again without", sw, " ")
  for (i in sw) STOP[sw[i]] = 1
  words(ENVIRON["ACTION"], AS)
  proj = tolower(ENVIRON["PROJECT"])
  limit = ENVIRON["LIMIT"] + 0
}
FNR == 1 { flush(); FILENAME_SAVED = FILENAME; head = ""; fence = 0; comment = 0 }
{
  line = $0
  if (line ~ /^[ \t]*```/) { flush(); fence = !fence; next }
  if (fence) next
  if (comment) { if (index(line, "-->")) comment = 0; next }
  if (line ~ /^[ \t]*<!--/) { flush(); if (!index(line, "-->")) comment = 1; next }
  if (line ~ /^#+ /) { flush(); head = line; sub(/^#+ /, "", head); next }
  if (line ~ /^[ \t]*$/) { flush(); next }
  if (line ~ /^([-*]|[0-9]+\.) /) flush()
  if (entry == "") start = FNR
  entry = entry " " line
}
END {
  flush()
  # stable insertion sort by score, so file order breaks ties
  for (i = 2; i <= nc; i++) {
    t = ORD[i]; j = i - 1
    while (j >= 1 && SCORE[ORD[j]] < SCORE[t]) { ORD[j + 1] = ORD[j]; j-- }
    ORD[j + 1] = t
  }
  for (i = 1; i <= nc && i <= limit; i++) print TEXT[ORD[i]]
}
' "${files[@]}") || { echo "error: could not read the captain rule files" >&2; exit 1; }

[ -n "$out" ] || exit 3
printf '%s\n' "$out"
