#!/usr/bin/env bash
# fm-board-page.sh - show a page inside the open bearings board, in place.
#
# Usage:
#   fm-board-page.sh dir <page-id>
#   fm-board-page.sh where <page-id>
#   fm-board-page.sh open <page-id> --title <title> [--task <task-id>] [--replaces <session-url-or-id>]...
#   fm-board-page.sh wait <page-id> [--timeout-s <seconds>]
#   fm-board-page.sh reply <page-id> <text>
#   fm-board-page.sh end <page-id>
#   fm-board-page.sh list
#   fm-board-page.sh install [--bin-dir <dir>]
#   fm-board-page.sh route  < page-prompt lines   (the process-event runner's feed)
#   fm-board-page.sh routed < page-prompt lines   (the Lavish adapter's silence check)
#
# This is the ONE entry point for any page that wants to live in the captain's
# single board tab instead of a Lavish tab of its own, including pages built by
# skills that run from other repositories. A page registers here and nowhere
# else; nothing writes the paths below by hand.
#
# dir      Print the folder the page's files go in,
#          $FM_HOME/.lavish/pages/<page-id>/, as the only stdout line, and copy
#          the page relay into it. Write the page's entry file there as
#          page.html, with `<script src="lavish-relay.js"></script>` before the
#          page's own script, or as page.md alone (the understand skill's
#          markdown form, which the board shows as plain text), then run open.
#          dir registers nothing.
#          <page-id> is a slug: lowercase letters, digits and dashes, starting
#          with a letter or digit, at most 64 characters.
#          Exit 3 when this home has no board ($FM_HOME/.lavish/bearings-board.html)
#          and no parent board to use (below); the caller then runs its page
#          standalone.
# where    Print the folder of a registered page, $FM_HOME/.lavish/pages/<page-id>/,
#          as the only stdout line, with nothing created or copied. Exit 1 when
#          no page by that id is registered, and exit 3 when this home has no
#          board and no parent board to use (below). The folder need not hold
#          its entry file yet; a caller that needs the page checks for it there.
# open     Register the page and ask the board to refresh, which lists it and
#          shows it in place. Refused while the folder has no page.html and no
#          regular, non-symlink page.md (the board's own entry rule), because
#          the board loads the page as soon as the captain opens it. Prints the
#          folder like dir. Opening an already registered page keeps its folder
#          and answers, sets the new title, and makes it live again. Exit 3 when
#          this home has no board. Each --replaces names a standalone Lavish
#          session this page now stands in for (its /session/<id> URL or bare
#          id); the board then opens a card link to that old session as this
#          page, in place. Re-opening keeps the sessions already recorded.
#          --task names the backlog task the page is about; the board links
#          that task's Captain's Call card and context to this page, in place.
#          Re-opening without --task keeps the task already recorded.
# wait     Block until the page has something for its agent, then print
#            page: <page-id>
#            status: feedback | ended | timeout
#          followed, for feedback, by one JSON line per page action, oldest
#          first: {"key","page","tag","text","prompt","data"}, where tag, text
#          and data are what the page passed to window.lavish.queuePrompt and
#          prompt is the page's message with its data appended as Lavish would.
#          A note the captain makes in Lavish's annotate mode on an element of
#          the page arrives as an action with tag `annotation`: prompt is the
#          note, text is the selected text or else the element's text, and data
#          is {"selector","tag","text"} for the element (the selector built as
#          Lavish builds it), plus "id" when the element has one and
#          "selection" for a text selection. The relay takes these notes
#          itself, because Lavish's annotate mode cannot reach into a page
#          frame; it follows the board's mode, and Ctrl/Cmd+I in the page
#          toggles it.
#          A form the captain changes is queued by the relay itself, so a note
#          or Lavish's Send never leaves the form's answers behind: before any
#          send or end the page asks for, a second after the last change, and
#          when the pointer or focus leaves the page, it fires a submit event
#          at the form (no navigation) and the page's own submit handler
#          queues it under its own tag and queueKey. That handler must
#          therefore be safe to run again, and should queue with a queueKey so
#          a later run replaces the earlier action; a send or end it asks for
#          during the relay's run is dropped. A changed form whose handler
#          queues nothing, or that is not valid, is flagged in the page and on
#          the board instead.
#          Nothing wipes input the captain has not sent. The relay records a
#          changed form's input as a draft per question (data-lavish-question,
#          else the form's id, name or position) and each control's name, and
#          the board keeps the drafts in Lavish's own review state, so they
#          outlive the page drawing its form again, a page or board reload,
#          and a reload of the browser tab. A form with a draft gets it back,
#          with input and change events, whenever it appears in the page; a
#          draft not yet queued is queued again as above. A page that draws
#          its form again should therefore keep the same question and control
#          names. Reset drops a draft, and a draft Lavish has sent is dropped.
#          Printed actions are moved to the page's handled folder, so each is
#          delivered once. Actions already waiting are delivered before an
#          ended status. Without --timeout-s it waits until one arrives.
#          While it waits it keeps the board's listener running, so a page
#          action reaches its agent at once instead of on the next monitoring
#          cycle.
# reply    Post <text> to the board's Lavish chat, prefixed with the page title,
#          through `lavish-axi reply`; it never opens a tab. A caller whose
#          PATH lacks lavish-axi uses the directory a board refresh recorded
#          (bin/fm-lavish-path-lib.sh); with neither it exits 1 naming the
#          missing tool. A reply Lavish refuses exits 1 with Lavish's own error,
#          code, and suggested recovery on stderr.
# end      Mark the page ended; the board removes it on its next refresh, which
#          end requests at once. The page's folder and answers are kept. Ending
#          a page never ends the board or any other page.
# list     Print `<page-id><TAB><live|ended><TAB><title>` for every registered page.
# install  Write a `fm-board-page` command into <dir> (default
#          ${XDG_BIN_HOME:-$HOME/.local/bin}) that runs this script for this
#          home, so a skill can find the entry point with `command -v`.
#
# route and routed are the board side of the seam and are not for page agents.
# Each stdin line is one JSON object from `fm-procevent-lavish.sh pages`:
# {"key","page","tag","text","prompt","data"} for a page action, or
# {"app_ended":true} when the board's Lavish session ended.
# route    Deliver each action to its page's inbox, once (an already delivered
#          key is skipped and never rings again). Then, when the page's --task
#          names a live task in the page's home, steer that task through
#          bin/fm-send.sh with the page id, the action's words, and the wait
#          command that collects it, so an owner busy elsewhere still learns of
#          it, and record that the owner was told under rung/<key>. A task is
#          live when its record exists, bin/fm-crew-state.sh reads it as
#          working, parked, blocked or paused, and its local endpoint is not
#          positively gone. Tag `page-end` ends that page instead, and
#          app_ended ends every live page. Exit 1 if any line names no
#          registered page or cannot be read; every other line is still routed.
# routed   Exit 0 only when every line reached a page agent: each action sits
#          in its page's inbox or handled folder and its page's owning task was
#          told of it, each page-end page is ended, and app_ended left no live
#          page. The adapter stays silent about a board result only then, so an
#          action whose page has no task, or whose task is finished or gone,
#          still wakes firstmate; its copy stays in the page inbox.
#
# Where things live: the page's served files under $FM_HOME/.lavish/pages/<id>/
# (inside the board's Lavish artifact folder, so the board can frame them, and
# outside the board file Lavish watches, so writing them never reloads the
# board), and its record under state/pages/<id>/: page.json
# ({id,title,opened,state,replaces,task}) plus inbox/, inbox/handled/ and
# rung/ (one file per action key whose owning task route told, naming it).
#
# One refresh policy covers the whole board app: the board and each page poll
# their own data file and patch in place. The board loads a page frame only
# while the captain has that page open and blanks it when they leave, so a
# page reloads each time it is opened and never runs unseen. A page therefore
# follows the data-file pattern its own skill documents: page.html is written
# once and only its data file changes.
#
# A secondmate home has no board of its own. When it is bound to its parent
# home over a local route (.fm-secondmate-parent) and that home has a board,
# every command uses the parent home in place of FM_HOME, so a page a
# secondmate's worker opens shows on the board that carries its decisions.
# Each command then runs with the code of the home whose board it serves: when
# that home carries its own bin/fm-board-page.sh and it is not this file, this
# script runs that one in its place, so the parent's own relay goes beside the
# page and the parent's own refresh runs.
#
# FM_BOARD_PAGE_REFRESH overrides the refresh command (tests only); the default
# is a detached `bin/fm-board-refresh.sh --force`. FM_BOARD_PAGE_CREW_STATE
# overrides the task-state reader route asks (tests only); the default is
# bin/fm-crew-state.sh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
BOARD="$FM_HOME/.lavish/bearings-board.html"
SERVED="$FM_HOME/.lavish/pages"
RECORDS="$STATE/pages"
RELAY="$SCRIPT_DIR/../.agents/skills/bearings/assets/lavish-relay.js"

# A secondmate home has no board, so its pages go on the board of the parent
# home it is bound to over a local route (bin/fm-secondmate-parent-lib.sh), the
# board that shows its decisions. Every command then works on that home, and
# the refresh it asks for runs there too.
if [ ! -f "$BOARD" ] && [ -f "$FM_HOME/.fm-secondmate-parent" ]; then
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  if . "$SCRIPT_DIR/fm-secondmate-parent-lib.sh" 2>/dev/null \
    && fm_secondmate_parent_record_parse "$FM_HOME/.fm-secondmate-parent" 2>/dev/null \
    && [ "$FM_SECONDMATE_PARENT_ROUTE" = local ] \
    && [ "$FM_SECONDMATE_PARENT_HOME" != "$FM_HOME" ] \
    && [ -f "$FM_SECONDMATE_PARENT_HOME/.lavish/bearings-board.html" ]; then
    export FM_HOME="$FM_SECONDMATE_PARENT_HOME"
    unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
    STATE="$FM_HOME/state"
    BOARD="$FM_HOME/.lavish/bearings-board.html"
    SERVED="$FM_HOME/.lavish/pages"
    RECORDS="$STATE/pages"
  fi
fi
if [ -x "$FM_HOME/bin/fm-board-page.sh" ] && [ ! "$FM_HOME/bin/fm-board-page.sh" -ef "${BASH_SOURCE[0]}" ]; then
  exec "$FM_HOME/bin/fm-board-page.sh" "$@"
fi

die() { printf 'fm-board-page: %s\n' "$1" >&2; exit "${2:-1}"; }
usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit "${1:-2}"; }

command -v jq >/dev/null 2>&1 || die "jq is required"

valid_id() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; }
need_id() { [ -n "${1-}" ] || usage; valid_id "$1" || die "invalid page id: $1"; }
record() { printf '%s/%s/page.json\n' "$RECORDS" "$1"; }
inbox() { printf '%s/%s/inbox\n' "$RECORDS" "$1"; }
field() { jq -r --arg f "$2" '.[$f] // empty' "$(record "$1")" 2>/dev/null; }

write_json() {  # <path> <jq-filter> [jq args...] - atomic rewrite of a record
  local path=$1 filter=$2 tmp
  shift 2
  tmp=$(mktemp "$path.XXXXXX") || return 1
  if [ -f "$path" ]; then
    jq "$@" "$filter" "$path" >"$tmp"
  else
    jq -n "$@" "$filter" >"$tmp"
  fi || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$path"
}

refresh_board() {
  if [ -n "${FM_BOARD_PAGE_REFRESH:-}" ]; then
    $FM_BOARD_PAGE_REFRESH >/dev/null 2>&1 </dev/null || true
    return 0
  fi
  ( nohup "$SCRIPT_DIR/fm-board-refresh.sh" --force >/dev/null 2>&1 </dev/null & ) 2>/dev/null || true
}

set_state() {  # <page-id> <live|ended>
  # shellcheck disable=SC2016 # jq program text, not shell expansion.
  write_json "$(record "$1")" '.state = $s' --arg s "$2"
}

page_dir() {  # <page-id> - make the served folder, install the relay, print the folder
  local dir="$SERVED/$1"
  [ -f "$BOARD" ] || die "no bearings board in this home; open the board first or run the page standalone" 3
  [ -f "$RELAY" ] || die "the page relay is missing: $RELAY"
  mkdir -p "$dir" || die "cannot create the page folder for $1"
  cp -f "$RELAY" "$dir/lavish-relay.js" || die "cannot install the page relay for $1"
  printf '%s\n' "$dir"
}

cmd_dir() {
  need_id "${1-}"
  [ $# -eq 1 ] || usage
  page_dir "$1"
}

cmd_where() {
  need_id "${1-}"
  [ $# -eq 1 ] || usage
  [ -f "$BOARD" ] || die "no bearings board in this home" 3
  [ -f "$(record "$1")" ] || die "no registered page: $1"
  printf '%s/%s\n' "$SERVED" "$1"
}

cmd_open() {
  local id=${1-} title='' task='' dir sid replaces=()
  need_id "$id"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --title) [ $# -ge 2 ] || usage; title=$2; shift 2 ;;
      --task)
        [ $# -ge 2 ] || usage
        [[ $2 =~ ^[A-Za-z0-9._-]{1,128}$ ]] || die "--task needs a task id, not '$2'"
        task=$2
        shift 2 ;;
      --replaces)
        [ $# -ge 2 ] || usage
        sid=$2
        [[ $sid =~ /session/([A-Za-z0-9]+)([/?#]|$) ]] && sid=${BASH_REMATCH[1]}
        [[ $sid =~ ^[A-Za-z0-9]{1,128}$ ]] || die "--replaces needs a Lavish session URL or id, not '$2'"
        replaces+=("$sid")
        shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$title" ] || die "open needs --title"
  dir=$(page_dir "$id") || exit
  [ -f "$dir/page.html" ] || { [ ! -e "$dir/page.html" ] && [ -f "$dir/page.md" ] && [ ! -L "$dir/page.md" ]; } \
    || die "write $dir/page.html or page.md before open; the board loads it as soon as the captain opens it"
  mkdir -p "$(inbox "$id")/handled" || die "cannot create the inbox for $id"
  # shellcheck disable=SC2016 # jq program text, not shell expansion.
  write_json "$(record "$id")" \
    '{id: $id, title: $title, opened: (.opened // $now), state: "live",
      replaces: (((.replaces // []) | arrays | map(strings)) + $rep | unique)}
     + (if $task != "" then {task: $task}
        elif (.task | type) == "string" then {task: .task} else {} end)' \
    --arg id "$id" --arg title "$title" --arg task "$task" --arg now "$(date -u +%FT%TZ)" \
    --argjson rep "$(jq -nc '$ARGS.positional' --args ${replaces[@]+"${replaces[@]}"})" \
    || die "cannot record page $id"
  refresh_board
  printf '%s\n' "$dir"
}

pending() {  # <page-id> - undelivered action files, oldest first
  find "$(inbox "$1")" -maxdepth 1 -type f -name '*.json' 2>/dev/null | sort -V
}

cmd_wait() {
  local id=${1-} timeout='' deadline=0 files f sid listened=0
  need_id "$id"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --timeout-s) [ $# -ge 2 ] || usage; timeout=$2; shift 2 ;;
      *) usage ;;
    esac
  done
  case "$timeout" in ''|*[!0-9]*) [ -z "$timeout" ] || die "--timeout-s needs whole seconds" ;; esac
  [ -f "$(record "$id")" ] || die "no registered page: $id"
  [ -z "$timeout" ] || deadline=$(( $(date +%s) + timeout ))
  sid=$("$SCRIPT_DIR/fm-procevent-lavish.sh" source-id "$BOARD" 2>/dev/null) || sid=
  while :; do
    if [ -n "$sid" ] && [ $(( $(date +%s) - listened )) -ge 5 ]; then
      "$SCRIPT_DIR/fm-procevent.sh" ensure-listening "$sid" >/dev/null 2>&1 || true
      listened=$(date +%s)
    fi
    files=$(pending "$id")
    if [ -n "$files" ]; then
      printf 'page: %s\nstatus: feedback\n' "$id"
      while IFS= read -r f; do
        jq -c . "$f" && mv -f "$f" "$(inbox "$id")/handled/"
      done <<<"$files"
      return 0
    fi
    if [ "$(field "$id" state)" = ended ]; then
      printf 'page: %s\nstatus: ended\n' "$id"
      return 0
    fi
    if [ -n "$timeout" ] && [ "$(date +%s)" -ge "$deadline" ]; then
      printf 'page: %s\nstatus: timeout\n' "$id"
      return 0
    fi
    sleep 1
  done
}

cmd_reply() {
  local id=${1-} text=${2-} title out
  need_id "$id"
  [ -n "$text" ] || usage
  [ -f "$(record "$id")" ] || die "no registered page: $id"
  [ -f "$BOARD" ] || die "no bearings board in this home"
  title=$(field "$id" title)
  # shellcheck source=bin/fm-lavish-path-lib.sh
  . "$SCRIPT_DIR/fm-lavish-path-lib.sh"
  fm_lavish_reachable "$STATE/.board-refresh.lavish-dir" \
    || die "cannot reply to page $id: lavish-axi is not on PATH and no board refresh recorded where it is; add its directory to PATH (\`npm prefix -g\`/bin) and run the reply again"
  out=$(lavish-axi reply "$BOARD" --agent-reply "$title: $text" 2>&1) \
    || die "Lavish did not accept the reply for page $id:
$out"
}

cmd_end() {
  local id=${1-}
  need_id "$id"
  [ -f "$(record "$id")" ] || die "no registered page: $id"
  set_state "$id" ended || die "cannot end page $id"
  refresh_board
}

cmd_list() {
  local f
  for f in "$RECORDS"/*/page.json; do
    [ -f "$f" ] || continue
    jq -r '[.id, .state, .title] | @tsv' "$f" 2>/dev/null
  done
}

cmd_install() {
  local bin_dir="${XDG_BIN_HOME:-$HOME/.local/bin}" home self
  while [ $# -gt 0 ]; do
    case "$1" in
      --bin-dir) [ $# -ge 2 ] || usage; bin_dir=$2; shift 2 ;;
      *) usage ;;
    esac
  done
  home=$(cd "$FM_HOME" && pwd -P) || die "cannot resolve FM_HOME: $FM_HOME"
  self="$(cd "$SCRIPT_DIR" && pwd -P)/fm-board-page.sh"
  mkdir -p "$bin_dir" || die "cannot create $bin_dir"
  if ! { printf '#!/usr/bin/env bash\n# Written by fm-board-page.sh install; shows pages inside the bearings board of this home.\nexec env FM_HOME=%q %q "$@"\n' \
            "$home" "$self" >"$bin_dir/fm-board-page.tmp" \
          && chmod +x "$bin_dir/fm-board-page.tmp" \
          && mv -f "$bin_dir/fm-board-page.tmp" "$bin_dir/fm-board-page"; }; then
    die "cannot write $bin_dir/fm-board-page"
  fi
  printf '%s\n' "$bin_dir/fm-board-page"
}

# One stdin line -> kind, page, key and tag joined by the unit separator (a
# non-blank IFS character, so an empty field is never skipped), or nothing when
# the line is unreadable.
US=$'\037'
line_fields() {
  jq -r 'if .app_ended == true then ["app_ended", "", "", ""]
         else ["action", (.page // "" | tostring), (.key // "" | tostring), (.tag // "" | tostring)] end
         | map(gsub("[\u0000-\u001f]"; "")) | join("\u001f")' 2>/dev/null <<<"$1"
}

delivered() {  # <page-id> <key>
  [ -f "$(inbox "$1")/$2.json" ] || [ -f "$(inbox "$1")/handled/$2.json" ]
}

# Whether <task> is a live owner in this page's home: its record exists, the
# current-state owner reads it as still under way, and a local endpoint is not
# positively gone (a run still reported running cannot hear a steer once its
# worker's endpoint is gone). An endpoint that merely fails to answer is not
# proof of death, as in bin/fm-crew-state.sh.
owner_live() {  # <task-id>
  local task=$1 meta verdict
  [[ $task =~ ^[A-Za-z0-9._-]{1,128}$ ]] || return 1
  meta="$STATE/$task.meta"
  [ -f "$meta" ] || return 1
  verdict=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CREW_STATE_NO_FORGE=1 \
    "${FM_BOARD_PAGE_CREW_STATE:-$SCRIPT_DIR/fm-crew-state.sh}" "$task" 2>/dev/null </dev/null) || return 1
  case "$verdict" in
    'state: working '*|'state: parked '*|'state: blocked '*|'state: paused '*) ;;
    *) return 1 ;;
  esac
  # shellcheck disable=SC2016 # program text for the child bash, not expansion here.
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash -c '
    . "$1/fm-tmux-lib.sh" && . "$1/fm-backend.sh" || exit 0
    [ -z "$(fm_meta_get "$2" remote_host)" ] || exit 0
    case "$(fm_backend_agent_state "$(fm_backend_of_meta "$2")" "$(fm_backend_target_of_meta "$2")")" in
      dead|missing) exit 1 ;;
    esac' _ "$SCRIPT_DIR" "$meta" </dev/null >/dev/null 2>&1
}

# Tell the page's owning task about a newly delivered action, once, and record
# that it was told. Returns nonzero, recording nothing, when the page has no
# live owner or the steer was not recorded; routed then wakes firstmate.
ring_owner() {  # <page-id> <key> <line>
  local page=$1 key=$2 line=$3 task words msg
  task=$(field "$page" task)
  [ -n "$task" ] && owner_live "$task" || return 1
  words=$(jq -r '(.prompt // .text // "") | tostring' 2>/dev/null <<<"$line") || words=
  [ "${#words}" -le 2000 ] || words="${words:0:2000}
[cut short; the whole action is in the page inbox]"
  msg="New action on board page $page ($(field "$page" title)), tag $(jq -r '.tag // "" | tostring' 2>/dev/null <<<"$line"):
$words

Read it from your page inbox and answer on the page: FM_HOME=$(printf '%q' "$FM_HOME") $(printf '%q' "$SCRIPT_DIR/fm-board-page.sh") wait $page --timeout-s 0"
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$task" "$msg" \
    >/dev/null 2>&1 </dev/null || return 1
  mkdir -p "$RECORDS/$page/rung" && printf '%s\n' "$task" >"$RECORDS/$page/rung/$key"
}

rung() {  # <page-id> <key>
  [ -f "$RECORDS/$1/rung/$2" ]
}

live_pages() {
  local f
  for f in "$RECORDS"/*/page.json; do
    [ -f "$f" ] || continue
    jq -r 'select(.state == "live") | .id' "$f" 2>/dev/null
  done
}

cmd_route() {
  local line kind page key tag rc=0 changed=0 tmp p
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    IFS=$US read -r kind page key tag <<<"$(line_fields "$line")"
    if [ "$kind" = app_ended ]; then
      for p in $(live_pages); do set_state "$p" ended && changed=1; done
      continue
    fi
    if [ "$kind" != action ] || ! valid_id "$page" || [ ! -f "$(record "$page")" ]; then
      printf 'fm-board-page: no registered page for: %s\n' "$line" >&2
      rc=1
      continue
    fi
    if [ "$tag" = page-end ]; then
      [ "$(field "$page" state)" = ended ] || { set_state "$page" ended && changed=1; }
      continue
    fi
    [[ "$key" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || { printf 'fm-board-page: bad action key: %s\n' "$line" >&2; rc=1; continue; }
    delivered "$page" "$key" && continue
    mkdir -p "$(inbox "$page")/handled"
    tmp=$(mktemp "$(inbox "$page")/.$key.XXXXXX") || { rc=1; continue; }
    if jq -c . <<<"$line" >"$tmp" && mv -f "$tmp" "$(inbox "$page")/$key.json"; then
      ring_owner "$page" "$key" "$line" || true
    else
      rm -f "$tmp"
      rc=1
    fi
  done
  [ "$changed" -eq 0 ] || refresh_board
  return "$rc"
}

cmd_routed() {
  local line kind page key tag
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    IFS=$US read -r kind page key tag <<<"$(line_fields "$line")"
    case "$kind" in
      app_ended) [ -z "$(live_pages)" ] || return 1 ;;
      action)
        valid_id "$page" && [ -f "$(record "$page")" ] || return 1
        if [ "$tag" = page-end ]; then
          [ "$(field "$page" state)" = ended ] || return 1
        else
          [[ "$key" =~ ^[A-Za-z0-9._-]{1,128}$ ]] && delivered "$page" "$key" && rung "$page" "$key" || return 1
        fi
        ;;
      *) return 1 ;;
    esac
  done
  return 0
}

case "${1-}" in
  dir)     shift; cmd_dir "$@" ;;
  where)   shift; cmd_where "$@" ;;
  open)    shift; cmd_open "$@" ;;
  wait)    shift; cmd_wait "$@" ;;
  reply)   shift; cmd_reply "$@" ;;
  end)     shift; cmd_end "$@" ;;
  list)    shift; cmd_list ;;
  install) shift; cmd_install "$@" ;;
  route)   shift; cmd_route ;;
  routed)  shift; cmd_routed ;;
  -h|--help|help) usage 0 ;;
  *) usage ;;
esac
