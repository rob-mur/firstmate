#!/usr/bin/env bash
# fm-bot-pr-watch.sh - wake a home when a bot pull request on a repository it
# owns is new, has changed, or has sat unhandled.
#
# Usage:
#   fm-bot-pr-watch.sh poll
#   fm-bot-pr-watch.sh --help
#
# Opt-in only: poll prints nothing, reads nothing, and writes nothing unless
# $FM_HOME/config/bot-pr-watch exists (docs/configuration.md "Bot pull request
# watch" owns the purpose). bin/fm-watch.sh runs poll on every check sweep, even
# while the home is busy; poll itself keeps the slow cadence.
#
# Config format, one entry per line; blank lines and lines starting with # are
# ignored:
#   <provider> <host>/<repository path> [branch-prefix]
#   poll-minutes=<n>       minutes between forge reads (default 60)
#   unhandled-hours=<n>    hours an open bot PR may stay unhandled (default 24)
# <provider> is github, gitlab, or forgejo, because a self-hosted host name does
# not say which forge it runs. github accepts github.com and the hosts listed in
# config/github-hosts; gitlab takes a group path of two or more segments;
# forgejo takes <owner>/<repo>. branch-prefix defaults to renovate/, and only
# open PRs whose head branch starts with it are watched.
#
# Each read is one bounded list call per repository: gh pr list for GitHub,
# glab api merge_requests?state=opened for GitLab, and tea api pulls?state=open
# through the one tea login registered for the host for Forgejo. Each read is
# bounded by FM_BOT_PR_WATCH_READ_SECS (default 8), so keep the list short
# enough to finish inside the watcher's check bound (FM_CHECK_TIMEOUT).
#
# One poll queues at most ONE wake, check: bot-pr: <events>, with these events
# joined by "; ":
#   new <url> (<branch>)        an open bot PR not seen before
#   changed <url> (<branch>)    a seen bot PR whose head commit moved
#   unhandled <n>h <url>        a bot PR unhandled for unhandled-hours in a row
#   unreadable <provider> <host>/<path>   a repository read started failing
#   backlog unreadable          the unhandled judgment could not run
#   config line <n> unusable: <line>      a config line poll cannot use
# A PR is handled while a queued, in-flight, or held backlog item links its
# exact URL (tasks-axi --pr <url>), or any item's hold reason names that exact
# URL. A done item does not handle it. The unhandled time counts from the
# first poll that saw the PR unhandled; it wakes once per unhandled spell, and
# a spell ends when the PR is handled. A failed repository read keeps that
# repository's previous observations, so a forge outage never reads as new
# PRs later. The three problem events wake once each when they start, and
# again only after they cleared.
# The wake is queued with fm_wake_append before it is printed, so the watcher
# only rings; a failed append keeps the previous observations, so the same
# events report on the next poll.
#
# State lives in $STATE/bot-pr-watch/: last-poll (epoch of the last forge read
# attempt), prs (spec, url, head, unhandled-since epoch, woken flag per open
# bot PR), and problems (the problem events currently in force).
#
# Test seams: FM_BOT_PR_WATCH_NOW sets the clock (epoch);
# FM_BOT_PR_WATCH_TASKS_BIN replaces bin/fm-tasks-axi.sh; the forge CLIs are
# found on PATH.
set -eu

case ${1-} in
  -h|--help) sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; exit 0 ;;
  poll) ;;
  *) echo "usage: fm-bot-pr-watch.sh poll | --help" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME

CONFIG_FILE="$CONFIG/bot-pr-watch"
[ -f "$CONFIG_FILE" ] || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

DIR="$STATE/bot-pr-watch"
TASKS_BIN="${FM_BOT_PR_WATCH_TASKS_BIN:-$SCRIPT_DIR/fm-tasks-axi.sh}"
READ_SECS="${FM_BOT_PR_WATCH_READ_SECS:-8}"
NOW="${FM_BOT_PR_WATCH_NOW:-$(date +%s)}"
TAB=$'\t'

write_file() {  # <path> <content>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  printf '%s' "$2" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$1" || { rm -f -- "$tmp"; return 1; }
}

positive_int() {  # <value>
  case ${1-} in
    ''|*[!0-9]*|0*) return 1 ;;
  esac
}

# --- config -----------------------------------------------------------------
POLL_MINUTES=60
UNHANDLED_HOURS=24
SPECS=()      # "<provider> <host>/<path>"
PREFIXES=()   # branch prefix per spec
PROBLEMS=()   # problem events found this poll
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line=${line%$'\r'}
  case $line in
    ''|'#'*) continue ;;
  esac
  clean=$(printf '%s' "$line" | fm_wake_clean_field)
  case $line in
    poll-minutes=*)
      if positive_int "${line#poll-minutes=}"; then POLL_MINUTES=${line#poll-minutes=}
      else PROBLEMS+=("config line $lineno unusable: $clean"); fi
      continue ;;
    unhandled-hours=*)
      if positive_int "${line#unhandled-hours=}"; then UNHANDLED_HOURS=${line#unhandled-hours=}
      else PROBLEMS+=("config line $lineno unusable: $clean"); fi
      continue ;;
  esac
  read -r provider repo prefix extra <<< "$line" || true
  prefix=${prefix:-renovate/}
  host=${repo%%/*}
  rpath=${repo#*/}
  ok=1
  [ -z "${extra:-}" ] && [ "$host" != "$repo" ] || ok=0
  case $prefix in
    *[!A-Za-z0-9._/-]*) ok=0 ;;
  esac
  if [ "$ok" = 1 ]; then
    case $provider in
      github)
        fm_github_host_allowed "$host" && [ "${rpath#*/}" != "$rpath" ] \
          && fm_pr_forgejo_segment_valid "${rpath%%/*}" && fm_pr_forgejo_segment_valid "${rpath#*/}" || ok=0 ;;
      gitlab)
        fm_pr_forge_host_valid "$host" && fm_pr_gitlab_path_valid "$rpath" || ok=0 ;;
      forgejo)
        fm_pr_forge_host_valid "$host" && [ "${rpath#*/}" != "$rpath" ] \
          && fm_pr_forgejo_segment_valid "${rpath%%/*}" && fm_pr_forgejo_segment_valid "${rpath#*/}" || ok=0 ;;
      *) ok=0 ;;
    esac
  fi
  if [ "$ok" = 1 ]; then
    SPECS+=("$provider $repo")
    PREFIXES+=("$prefix")
  else
    PROBLEMS+=("config line $lineno unusable: $clean")
  fi
done < "$CONFIG_FILE"

# --- cadence ----------------------------------------------------------------
mkdir -p "$DIR"
last=$(head -1 "$DIR/last-poll" 2>/dev/null || true)
case $last in ''|*[!0-9]*) last=0 ;; esac
[ $((NOW - last)) -ge $((POLL_MINUTES * 60)) ] || exit 0
write_file "$DIR/last-poll" "$NOW"$'\n' || exit 0

# --- forge reads ------------------------------------------------------------
# Prints "<url>\t<branch>\t<head>" per open PR, or returns 1 for an honest
# unknown. Rows with unexpected shapes are dropped rather than trusted.
list_open() {  # <provider> <host> <path>
  local provider=$1 host=$2 rpath=$3 json enc login
  command -v jq >/dev/null 2>&1 || return 1
  case $provider in
    github)
      command -v gh >/dev/null 2>&1 || return 1
      json=$(fm_pr_github_host_export "$host"
        fm_run_timed "$READ_SECS" gh pr list -R "$host/$rpath" --state open --limit 200 \
          --json url,headRefName,headRefOid 2>/dev/null) || return 1
      printf '%s' "$json" | jq -r 'if type == "array" then .[]
        | select((.url|type) == "string" and (.headRefName|type) == "string" and (.headRefOid|type) == "string")
        | [.url, .headRefName, .headRefOid] | @tsv else error("not a list") end' 2>/dev/null ;;
    gitlab)
      command -v glab >/dev/null 2>&1 || return 1
      enc=$(jq -rn --arg p "$rpath" '$p|@uri') || return 1
      json=$(GITLAB_HOST=$host fm_run_timed "$READ_SECS" glab api --hostname "$host" \
        "projects/$enc/merge_requests?state=opened&per_page=100" 2>/dev/null) || return 1
      printf '%s' "$json" | jq -r 'if type == "array" then .[]
        | select((.web_url|type) == "string" and (.source_branch|type) == "string" and (.sha|type) == "string")
        | [.web_url, .source_branch, .sha] | @tsv else error("not a list") end' 2>/dev/null ;;
    forgejo)
      login=$(fm_pr_forgejo_login "$host") && [ -n "$login" ] || return 1
      json=$(fm_run_timed "$READ_SECS" tea api --login "$login" --repo "$rpath" \
        "/repos/{owner}/{repo}/pulls?state=open&limit=50" 2>/dev/null) || return 1
      printf '%s' "$json" | jq -r 'if type == "array" then .[]
        | select((.html_url|type) == "string" and (.head.ref|type) == "string" and (.head.sha|type) == "string")
        | [.html_url, .head.ref, .head.sha] | @tsv else error("not a list") end' 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# --- backlog ----------------------------------------------------------------
# The URLs that count as handled, one per line: the links of every item not
# done, and every URL a hold reason names. Returns 1 when the backlog cannot be
# read. The TOON table is split per its header so a URL in a title never counts.
handled_urls() {
  local toon
  toon=$(fm_run_timed "$READ_SECS" "$TASKS_BIN" list --limit 1000000 --fields links,hold_reason 2>/dev/null) || return 1
  printf '%s\n' "$toon" | awk '
    function split_row(s, out,    n, i, c, cur, q) {
      n = 0; cur = ""; q = 0
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q) {
          if (c == "\\") { i++; cur = cur substr(s, i, 1) }
          else if (c == "\"") q = 0
          else cur = cur c
        } else if (c == "\"") q = 1
        else if (c == ",") { out[++n] = cur; cur = "" }
        else cur = cur c
      }
      out[++n] = cur
      return n
    }
    function urls(s,    t) {
      while (match(s, /https:\/\/[^ \t",;<>()]+/)) {
        t = substr(s, RSTART, RLENGTH); sub(/[.:]+$/, "", t); print t
        s = substr(s, RSTART + RLENGTH)
      }
    }
    !hdr && /^tasks\[[0-9]+\]\{/ {
      h = $0; sub(/^[^{]*\{/, "", h); sub(/\}.*$/, "", h)
      nh = split(h, names, ","); for (i = 1; i <= nh; i++) col[names[i]] = i
      if (!col["state"] || !col["links"] || !col["hold_reason"]) exit 2
      hdr = 1; next
    }
    hdr && /^  / {
      row = substr($0, 3); split_row(row, f)
      if (f[col["state"]] != "done") urls(f[col["links"]])
      urls(f[col["hold_reason"]])
    }
    END { if (!hdr) exit 2 }'
}

# --- poll -------------------------------------------------------------------
OLD_ROWS=$(cat "$DIR/prs" 2>/dev/null || true)
# The saved row for <url>, "<spec>\t<url>\t<head>\t<since>\t<woke>", or nothing.
old_row() {  # <url>
  printf '%s\n' "$OLD_ROWS" | awk -F '\t' -v u="$1" '$2 == u { print; exit }'
}

HANDLED=
backlog_ok=1
if [ "${#SPECS[@]}" -gt 0 ]; then
  HANDLED=$(handled_urls) || { backlog_ok=0; PROBLEMS+=("backlog unreadable"); }
fi
is_handled() {  # <url>
  printf '%s\n' "$HANDLED" | grep -Fqx -- "$1"
}

EVENTS=()
NEW_ROWS=
i=0
while [ "$i" -lt "${#SPECS[@]}" ]; do
  spec=${SPECS[$i]}; prefix=${PREFIXES[$i]}; i=$((i + 1))
  provider=${spec%% *}; repo=${spec#* }; host=${repo%%/*}; rpath=${repo#*/}
  if ! rows=$(list_open "$provider" "$host" "$rpath"); then
    PROBLEMS+=("unreadable $spec")
    kept=$(printf '%s\n' "$OLD_ROWS" | awk -F '\t' -v s="$spec" '$1 == s')
    [ -z "$kept" ] || NEW_ROWS+="$kept"$'\n'
    continue
  fi
  while IFS="$TAB" read -r url branch head; do
    [ -n "$url" ] || continue
    case $url in "https://$host/"*) ;; *) continue ;; esac
    case $url$branch$head in *[!A-Za-z0-9._/:%~+-]*) continue ;; esac
    [[ $branch == "$prefix"* ]] || continue
    row=$(old_row "$url")
    IFS="$TAB" read -r _ _ o_head since woke <<< "$row" || true
    case ${since:-} in ''|*[!0-9]*) since=0 ;; esac
    [ "${woke:-}" = 1 ] || woke=0
    if [ -z "$row" ]; then
      EVENTS+=("new $url ($branch)")
    elif [ "$o_head" != "$head" ]; then
      EVENTS+=("changed $url ($branch)")
    fi
    if [ "$backlog_ok" = 1 ] && is_handled "$url"; then
      since=0; woke=0
    else
      [ "$since" != 0 ] || since=$NOW
      if [ "$backlog_ok" = 1 ] && [ "$woke" = 0 ] && [ $((NOW - since)) -ge $((UNHANDLED_HOURS * 3600)) ]; then
        EVENTS+=("unhandled $(( (NOW - since) / 3600 ))h $url")
        woke=1
      fi
    fi
    NEW_ROWS+="$spec$TAB$url$TAB$head$TAB$since$TAB$woke"$'\n'
  done <<< "$rows"
done

# Problems wake once when they start; the ones still in force are kept.
NEW_PROBLEMS=
for p in "${PROBLEMS[@]+"${PROBLEMS[@]}"}"; do
  NEW_PROBLEMS+="$p"$'\n'
  grep -Fqx -- "$p" "$DIR/problems" 2>/dev/null || EVENTS+=("$p")
done

if [ "${#EVENTS[@]}" -gt 0 ]; then
  summary=$(printf '%s\n' "${EVENTS[@]}" | paste -sd ';' - | sed 's/;/; /g')
  fm_wake_append check bot-pr "check: bot-pr: $summary" || exit 0
fi
write_file "$DIR/prs" "$NEW_ROWS" || true
write_file "$DIR/problems" "$NEW_PROBLEMS" || true
[ "${#EVENTS[@]}" -eq 0 ] || printf '%s\n' "$summary"
