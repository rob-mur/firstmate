#!/usr/bin/env bash
# fm-bearings-board.sh - build and arm the /bearings lavish fleet board.
#
# The board is the captain-facing interactive surface of /bearings lavish: the
# shipped template (.agents/skills/bearings/assets/board-template.html) plus one
# fm-bearings-board.v1 JSON payload in a data file beside it.
# bin/fm-bearings-board-payload.sh
# generates that payload from the fleet snapshot, so its shape is the same every
# session, and this script owns the mechanics so the invoking agent's per-run
# work stays "generate the JSON, run build" - the agent never authors board UI
# at invocation time.
#
# Usage:
#   fm-bearings-board.sh build [--no-reopen] <data.json>
#   fm-bearings-board.sh path
#   fm-bearings-board.sh url [--page <page-id>]
#   fm-bearings-board.sh ended
#   fm-bearings-board.sh broken-verdicts
#
# build      Validate the payload, drop the Captain's Call cards whose subject
#            already landed, give every surviving decision card the standard
#            reconcile choice, and write the result to the board data file
#            beside the stable board path, installing the shipped template's
#            code file and page beside it only when each differs (see A
#            REBUILD NEVER RELOADS THE OPEN PAGE below). Establish the Lavish
#            session on that board and PROVE it is live BEFORE binding and
#            arming its answer source, so a registered poll can never race a
#            session that does not exist or attach to one that has ended.
#            Bind to the keyed-answer intake (bin/fm-captain-hold.sh) ALWAYS
#            precedes arm, so the board can never produce an answer that has
#            nowhere to go (captain-hold-lifecycle's ordering rule, enforced
#            here rather than left to agent memory). Output starts with
#            `board: <path>` and `data: <path>`, then includes lavish-axi's
#            session output and
#            the remaining status:
#              session: live | reopened
#              served: <path>
#              bound: <source-id>
#              armed: <source-id>            (first registration)
#              already-armed: <source-id>    (registration already present)
#              listening: <owner>            (only when a replacement was needed)
#            Every dropped card is named on stderr as a `dropped-landed-card:`
#            line, so a rebuild states what it removed instead of quietly
#            shrinking Captain's Call.
#            With --no-reopen the board data is still rewritten, but a session
#            the captain ended is left ended and the build refuses instead of
#            reopening it, for a caller that must never open a browser tab
#            nobody asked for.
# path       Print the stable board path for this home.
# url        Print the board's current Lavish session URL as the only stdout
#            line, after making it reachable: the same serve sequence as build
#            (prove the session live, reopen it if it ended, bind, arm, prove a
#            listener) runs against the already-built board, without rebuilding
#            it and with LAVISH_AXI_NO_OPEN=1 so no browser is ever opened.
#            Prints `reopened: yes` on stderr when it had to reopen. The board is
#            shown as last built; only the board command
#            (bin/fm-board-refresh.sh) rebuilds it. Refuses when no board has
#            been built in this home yet.
#            --page <page-id> prints instead the deep link to one board page:
#            the session URL with ?page=<page-id> added, which opens the board
#            with that page shown in place, so the captain's comments on it
#            reach its worker. Lavish keeps the query when it frames the board,
#            and the board reads it from there. Refuses a page the built board
#            does not carry (register it with fm-board-page.sh open first).
# ended      Exit 0 only when Lavish's own saved state names this home's board
#            and every session it records for it has ended; exit 1 otherwise.
#            It reads $LAVISH_AXI_STATE_DIR/state.json (default
#            ~/.lavish-axi/state.json) and never calls the Lavish server, so it
#            costs nothing to ask. A missing,
#            unreadable, or unfamiliar state file, or no record of the board,
#            answers not ended, so the refresh keeps working if Lavish changes
#            that file. Verified against lavish-axi 0.1.96, whose session
#            statuses are open, feedback, ended, and user-ended.
# broken-verdicts
#            Print the bearings Broken verdicts build would merge into
#            `cards_to_fix` (see BROKEN VERDICTS FROM BEARINGS below).
#
# THE URL IS STABLE BUT NOT ALWAYS SERVED. Lavish names a session by the first
# 16 hex digits of sha256(realpath of the board file), so the stable board path
# yields the same /session/<id> through rebuilds, Lavish server restarts, and
# reopening after the captain ends the session; the host and port come from
# the server's link host (its Tailscale MagicDNS name when bound) and
# LAVISH_AXI_PORT. That bookmark only answers while the session is open: once
# the captain ends the last session the server stops, and Lavish offers no
# alias route that could reopen it. `url` is what brings the bookmark back.
#
# A LIVE SESSION IS PROVED, NEVER ASSUMED. `lavish-axi <file>` exits 0 even
# when it refuses to reopen a session the captain ended from the browser,
# reporting `status: user-ended` with the same session id, so exit status alone
# cannot tell a live board from a dead one. build requires the server's fresh
# session listing to show the canonical board open and refuses rather than
# arming an ended session. After a reopen it retires the pre-reopen source
# generation through the guarded adapter path, arms a fresh registration, and
# accepts only the replacement listener as live. A registered board with no
# live owner also gets a replacement before build returns, because
# `already-armed` is not the same fact as `listening`.
# Each Lavish session step retries a brief failure a bounded number of times
# before it refuses (see A LAVISH SESSION STEP SURVIVES AN INTERMITTENT FAILURE).
#
# CAPTAIN'S CALL HYGIENE. A decision card is dropped when its work item, PR, or
# structured artifact/version subject appears among the payload's own landed
# rows, or when `bin/fm-captain-hold.sh open` reports the task is no longer an
# open captain call. A newer published version also supersedes a version card.
# A task whose state cannot be established is kept, because a call wrongly
# hidden is worse than a card wrongly shown. Cleanup is therefore a normal
# rebuild effect rather than a committed migration or direct state mutation.
#
# THE RECONCILE CHOICE. Every decision card carries the standard `reconcile`
# option, injected here so the guarantee does not depend on the composer's
# memory, and the payload validator reserves that value across every card type.
# The board labels it "Already settled? Re-check and close it" and shows it
# apart from the decision's own choices. Because build always adds it, a
# page-backed decision card may arrive with no options and no free-text answer
# (a decision answered on its page shows only that page link).
#
# EVERY CARD STATES ITS DECISION. After the hygiene drop above and before the
# board is touched, build checks that each Captain's Call card says
# what the captain is deciding. The rule - a prompt that asks, a way to answer,
# recorded options, a link unless the card is exempt, each link listed once,
# and no link to a PR/MR already merged or closed in a card asking to review
# or merge it - and its exemptions
# are owned by bin/fm-bearings-card-check-lib.sh, the same check the watcher
# runs on a worker's needs-decision line to bounce it back (bin/fm-watch.sh).
# A card that fails is
# held back, never refused and never silently dropped: it is named on stderr as
# an `undecided-card: <key>: <problem>` line plus one summary
# line, and it moves out of `captains_call` into the payload's `cards_to_fix`
# as {key, task, title, problem}, `problem` being that <problem> text
# (the key is absent when no card was held back), so
# no consumer counts or shows it as the captain's while every other card still
# builds. The page does not render `cards_to_fix`. The build also publishes
# the list as `<task>\t<key>\t<problem>` lines, with a fourth `<home>` field
# for a card another builder judged (below), at <state>/board-cards-to-fix
# (removed when empty), which bin/fm-wake-drain.sh presents to main as CARDS
# TO FIX so the owner re-posts the card as a clean keyed decision.
# Each held-back row also carries `version`, a hash of the card's title,
# question, options and links with its problem, and `owner_home`, the
# `<home>/` prefix of its `context.task` when that is not main, so
# bin/fm-board-refresh.sh tells the owning secondmate home of its held-back
# card once per version; a main-owned row carries no owner_home and is not sent.
# `cards_to_fix`, `cards_to_fix_note`, and a card's `problem` are the build's
# own: authored ones are cleared.
#
# CARDS WITH NO RECOMMENDATION. After the duplicate marking below, build holds
# back each Captain's Call card bin/fm-bearings-card-check-lib.sh's
# fm_bearings_unrecommended_cards names (a decision card offering two or more
# options with no `recommend_value`) the same way as an undecided card: it moves
# out of `captains_call` into `cards_to_fix` as the same row, its problem the
# check's `no recommendation (...)` text, unless that key already has a row
# there. It therefore reaches board-cards-to-fix, and bin/fm-board-refresh.sh
# sends the row to its owning secondmate home once per version. A secondmate
# status card's row takes that home from its `status.<home>.<task>.<k>` key,
# since its `context.task` is the bare task. Build never picks a
# recommendation; once the owner marks one, the next build shows the card on
# Captain's Call again.
#
# BROKEN VERDICTS FROM BEARINGS. The bearings board, a separate project with
# card rules of its own, publishes the cards it files under Broken at
# <state>/board-broken.json as {"as_of": <ISO-8601 UTC>, "cards": [{"key",
# "reason", "owner_home_id", "version"}]}, replaced whole on each of its runs.
# Right after the hold-back above, build merges each entry into `cards_to_fix`
# as {key, task, problem, home, version} - task the key, problem the reason,
# home the owner_home_id - skipping a key the build already holds back, and a
# main-home key `bin/fm-captain-hold.sh open` reports is no longer an open
# captain call (done or unheld; an absent or unreadable one is kept), so the
# fault reaches main's CARDS TO FIX with its owning home, and
# bin/fm-board-refresh.sh sends one held by another home to that home. The card
# stays in `captains_call`, because bearings' keys are not the payload's and
# this script does not own bearings' rules. A missing file merges nothing. A
# file whose as_of is more than FM_BOARD_BROKEN_MAX_AGE seconds old (default
# 1800), or that is not that shape, merges nothing: build sets the payload's
# `cards_to_fix_note` to say so and prints it on stderr, so its verdicts are
# never dropped silently. `broken-verdicts` prints what build would merge, as
# {"cards": [...]} plus a "note" when it merges nothing for that reason; the
# refresher folds it into its fingerprint, so a new or stale file, or a call
# closing, rebuilds the board.
#
# DUPLICATE CARDS. After that merge, build keys every live card in
# `captains_call` and `cards_to_fix` by (home, decision id): a held-task card
# by its `context.task` (`<home>/<task>`, or a bare main task), so its id is
# the task; a status card by its `status.[<mate>.]<task>.<key>` key, its id the
# task for key `default` and otherwise the key; and a bearings verdict whose
# key, less its `<home>.` prefix, starts `captain-hold-` by that key with the
# prefix and a trailing `-N` stripped. Another bearings verdict names the card
# itself, not a second card, so it is not keyed. When two or more cards share
# a key, build keeps the held-task card, otherwise the first in build order
# (`captains_call`, then the build's own held-back cards, then the verdicts in
# file order; cards carry no time, so this stands for the oldest), and files
# each other one in `cards_to_fix` with problem "duplicate of <kept key>:
# answer there", taking it out of `captains_call`. Two exceptions apply when
# the kept card is the held-task card. A status card keyed by that home's
# `captain-hold-<task>-N` (the parent-channel line bin/fm-captain-hold.sh
# publishes for the hold) is that same call's echo, so build drops it silently
# instead of filing it. A bearings verdict keyed that way is bearings' fault
# report on the held card, not a second card, so build keeps it as that card's
# fault row, unchanged.
#
# The validator's reservation scope must equal the adapter's reconcile
# classification scope, which is all card types because the captured payload
# carries no card type. Its meaning, and the reason it can never reach the
# keyed-answer intake as a blind close, are owned by
# docs/captain-hold-lifecycle.md.
#
# Validation is fail-closed: the payload must be valid JSON with
# schema=fm-bearings-board.v1 and every renderer-consumed field must satisfy
# the fm-bearings-board.v1 types and item invariants below. Every fleet row and
# Captain's Call item explicitly carries `repo`; the payload generator fills it
# from the snapshot and task records wherever known, and uses null or an empty string
# only as the deliberate genuinely-no-repo marker. In that exceptional case
# the template may display the routing id. Anything else refuses before the
# existing board is touched. The refusal names the first failing item (its
# section, index, and key or id) with each missing or invalid field, and counts
# any further failing items.
#
# Every Underway row likewise carries a non-empty `name`: the durable task name
# when known, otherwise its durable identifier. It MAY carry `pr_url`, the https
# URL of the PR or MR its task records.
# A Charted Next row MAY carry `filed`, the durable filed date (YYYY-MM-DD, or
# that date with a UTC timestamp) the template orders the section by, newest
# first; a row with no comparable date keeps its payload order after every dated
# row. Anything else in that field refuses rather than sorting on garbage.
# A Charted Next row's `title` and `reason` are the full, untruncated text -
# the composer fills them from the snapshot's `--fields gate-text` columns -
# and the template wraps them rather than clipping either one.
#
# CAPTAIN'S CALL SHOWS EVERYTHING WAITING ON THE CAPTAIN, including items
# firstmate never held. Any card (decision, merge, credential) MAY carry `links`,
# up to 24 pointers to what the captain acts on: `{url, label}`,
# `{page, label}`, where page is a board page id (the slug bin/fm-board-page.sh
# registers), or `{path, label}`, an absolute file path the card cites, shown as
# text because the board cannot open a local file. A link url is https, or http only on the tailnet Lavish origin
# http://dev-1.tailf848b0.ts.net:4387 (exact host and port, then `/`, `?`, `#`
# or the end); every other http url refuses. A card whose key is not a captain-
# held task id is kept, because hygiene only drops a decision card it can
# positively show is landed or no longer an open captain call.
#
# A PAGE LINK OPENS IN PLACE, NEVER IN ANOTHER TAB. build rewrites every card
# link to a Lavish page before writing the board data, so the board never links
# out to a Lavish session. A Lavish-origin url resolves through the server's
# session listing to the file that session shows; when that file sits in a live
# registered page's folder ($FM_HOME/.lavish/pages/<id>/), or in a folder named
# for a live registered page id (a page skill's standalone folder), the link
# becomes `{page: <id>, label}` and the board opens that page in place. A
# `{page, label}` link naming a live page stays as it is. Any other Lavish-
# origin url or page link becomes `{label, not_in_board: true}`, which the board
# shows as a plain note; a link to the board's own session is dropped. A
# session the listing no longer shows (an ended standalone page) resolves only
# when a live page record names it in `replaces` (bin/fm-board-page.sh open
# --replaces), which maps that old session URL to the registered page.
# A card that links a live page does not also show its raw `page:<id>` token:
# the token in its question or about reads "the linked page", or the "<label>"
# page when the card links more than one.
# A live page also links itself to the work it is about: before the decision
# check, a card whose key or `context.task` the page record names in `task`
# (bin/fm-board-page.sh open --task), whose key is the page id, or whose text
# (title, question, about, context reason or notes) names the page id as a
# whole word, or names the page title whole when that title is 12 characters
# or more ("Architecture page: board tab 'Architecture: MR 887 net-only
# claims'"), gains a `{page, label}` link to it, and a Waiting or Charted row
# matched the same way gains `context.page` ({id, title}). A `context.report`
# that is a file in the folder of a live page ($FM_HOME/.lavish/pages/<id>/...) is
# that page: the item gains `context.page` for it in place of the file path,
# so an HTML page a worker reported by its path opens on the board where the
# comments of the captain reach that worker. A card whose task's
# own status log (state/<task>.status) names the page as `page:<id>` links it
# too when its text speaks of a "<word> page" whose word (4 letters or more)
# is a word of the page id or title ("open on the understand page" for
# understand-mr821). A card whose `context.answers` records an answer later
# than the page record's `opened` links that page only when its text names the
# page: the page served an earlier hold the captain already answered.
#
# EVERY BOARD ITEM MAY CARRY `context`, what it expands to show in place: an
# object of `task`, `reason` and `report` (strings), `answers` (an array of
# {at, mode, text}, each recorded captain answer with its date and words) and
# `notes` (an array of strings), plus `page` added by build as above.
# A decision card MAY carry `off_board`, an object of `question`, `about`,
# `freeform_hint`, `malformed` (strings) and `allow_freeform` (boolean): what
# the card shows when the page it is answered on is not in the board. When a
# card link resolves to a board page, build drops `off_board` so the page
# answers it; otherwise build merges those fields into the card, so the
# question still reaches the captain and the answer the asking home.
#
# The board path is stable - $FM_HOME/.lavish/bearings-board.html - so a
# re-invocation keeps the same Lavish session URL and the same canonical
# process-event source id.
#
# A REBUILD NEVER RELOADS THE OPEN PAGE. Lavish reloads the whole open page
# whenever the page file changes, and watches no other file, so a forced reload
# would wipe text the captain is typing. So build installs four files:
#   - bearings-board.data.js holds the payload as one
#     `window.FM_BEARINGS_BOARD_DATA = <json>;` assignment, stamped with
#     `board_code`, the checksum of the template that built it, and
#     `data_stamp`, the checksum of the payload itself. The data is the
#     compact JSON with every `<` escaped as the \u003c string escape, so a
#     payload string containing "</script>" stays inert.
#   - bearings-board.stamp.js holds only that data stamp, as
#     `window.FM_BEARINGS_BOARD_STAMP = "<stamp>";`, so the open page can poll
#     one short line and read the data only when it changed.
#   - bearings-board.app.js holds the template's one inline script, stamped
#     with the same checksum as window.FM_BEARINGS_BOARD_CODE.
#   - bearings-board.html, the page, is the template with that inline script
#     swapped for a load of the code file.
# The template must load the data file through exactly one
# `<script src="bearings-board.data.js"></script>` line, followed by exactly
# one `<script>` line and one `</script>` line around its code. Each file is
# rewritten only when its bytes change, so the page file changes only with the
# template's markup or styles, and that is the only rebuild that reloads the
# page at once. The open page re-reads the data file and patches only the cards
# that changed; when the data names a newer `board_code` than the code it is
# running, it reloads itself into the new code only once the reader is not
# working in it, and keeps the shown card across that reload (the template
# owns that test). Files are written code, then data, then stamp, then page,
# each replaced whole by a rename of a file staged beside it, so a reader never
# sees one missing or half written, a page that reloads finds code at least as
# new as the data that asked for it, and a stamp never names data that is not
# there yet. A fetch already under way can still be cut short
# by the rename, because Lavish streams a file by path, so the page treats a
# data load that fails or breaks as a reason to wait and re-read, never as a
# dead board (the template's waitForData).
#
# A HOME WITH ITS OWN CODE KEEPS ITS OWN TEMPLATE. When $FM_HOME carries its
# own bin/fm-bearings-board.sh and that is not this file, build installs only a
# template byte-identical to that home's own; otherwise it writes nothing (no
# page, code, or data, so the open page does not reload), logs the refusal,
# naming both roots, to state/.board-refresh.log, and exits non-zero. A home
# with no code of its own takes the build from whichever code root serves it.
#
# PAGES SHOWN IN PLACE. build adds `pages` to the board data: one
# {id, title, href} row per live page registered through bin/fm-board-page.sh
# (its header owns registration, the page folders, and the one refresh policy of
# the board app), read from state/pages/*/page.json at build time. The board
# lists them and shows each in place inside its own tab. A page folder with no
# record (a skill that drew its page straight into $FM_HOME/.lavish/pages/<id>/,
# as the understand skill's markdown form does) is listed too, after the
# registered pages, when a card links it as `{page: <id>}`; its title is that
# link's label. href is the page
# folder's page.html, or its page.md when the folder holds only that markdown
# page, which the frame shows as plain text. A payload never
# authors `pages`; the validator refuses one that does.
#
# FM_BEARINGS_BOARD_TEMPLATE overrides the shipped template path (tests only).
# FM_BEARINGS_BOARD_LAVISH_RETRY_DELAY sets the pause in seconds between Lavish session attempts (default 1; see A LAVISH SESSION STEP SURVIVES AN INTERMITTENT FAILURE).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-bearings-card-check-lib.sh
. "$SCRIPT_DIR/fm-bearings-card-check-lib.sh"  # the shared card check

TEMPLATE="${FM_BEARINGS_BOARD_TEMPLATE:-$SCRIPT_DIR/../.agents/skills/bearings/assets/board-template.html}"
DATA_SCRIPT='<script src="bearings-board.data.js"></script>'
DATA_PREFIX='window.FM_BEARINGS_BOARD_DATA = '
BOARD_SCHEMA=fm-bearings-board.v1

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-bearings-board: %s\n' "$*" >&2
  exit 1
}

board_path() { printf '%s/.lavish/bearings-board.html\n' "$FM_HOME"; }
board_data_path() { printf '%s.data.js\n' "${1%.html}"; }
board_app_path() { printf '%s.app.js\n' "${1%.html}"; }
board_stamp_path() { printf '%s.stamp.js\n' "${1%.html}"; }
APP_SCRIPT='<script src="bearings-board.app.js"></script>'

# Render the installed page and code file from the template into <page> and
# <app>; the template must carry exactly one inline <script> line and one
# </script> line, after its data-file load.
render_board_files() {  # <code> <page> <app>
  awk -v code="$1" -v page="$2" -v app="$3" -v data="$DATA_SCRIPT" -v appload="$APP_SCRIPT" '
    $0 == data { seen_data = 1 }
    $0 == "<script>" { if (!seen_data || opened) bad = 1; opened++; in_app = 1
                       print appload > page
                       printf "window.FM_BEARINGS_BOARD_CODE = \"%s\";\n", code > app
                       next }
    $0 == "</script>" { if (!in_app) bad = 1; closed++; in_app = 0; next }
    in_app { print > app; next }
    { print > page }
    END { exit (bad || opened != 1 || closed != 1) ? 1 : 0 }
  ' "$TEMPLATE"
}

# Publish <staged> at <dest> unless <dest> already has the same bytes.
publish_if_changed() {  # <staged> <dest> <what>
  if cmp -s -- "$1" "$2"; then rm -f -- "$1"; return 0; fi
  if ! { chmod 0600 "$1" && mv -f -- "$1" "$2"; }; then
    rm -f -- "$1"
    printf 'fm-bearings-board: cannot publish the %s\n' "$3" >&2
    return 1
  fi
}

# A home that carries its own board code (its own bin/fm-bearings-board.sh) has
# its board installed only from its own template. A build from another code
# root whose template differs stops here, before writing anything, and says so
# in the home's refresh log.
refuse_foreign_template() {
  local own="$FM_HOME/bin/fm-bearings-board.sh" own_template code_root msg
  [ -f "$own" ] || return 0
  [ ! "$own" -ef "${BASH_SOURCE[0]}" ] || return 0
  own_template="$FM_HOME/.agents/skills/bearings/assets/board-template.html"
  ! cmp -s -- "$TEMPLATE" "$own_template" || return 0
  code_root=$(cd "$SCRIPT_DIR/.." && pwd)
  msg="refused a board build from code root $code_root: home $FM_HOME carries its own board code and its template differs, so the installed board is left unchanged"
  if [ -d "$STATE" ]; then
    printf '%s %s\n' "$(date -u +%FT%TZ)" "$msg" >>"$STATE/.board-refresh.log"
    tail -n 20 "$STATE/.board-refresh.log" >"$STATE/.board-refresh.log.tmp" 2>/dev/null \
      && mv "$STATE/.board-refresh.log.tmp" "$STATE/.board-refresh.log"
  fi
  fail "$msg"
}

# Print one line per payload item, or for the payload itself, that breaks
# fm-bearings-board.v1, naming the item (its section index, and its key or id)
# and every missing or invalid field; print nothing for a valid payload.
payload_errors() {  # <data.json>
  jq -r --arg schema "$BOARD_SCHEMA" '
    def nonempty_string: type == "string" and length > 0;
    def slug($max): type == "string" and test("^[A-Za-z0-9._-]{1," + ($max | tostring) + "}$");
    def valid_filed:
      . as $filed
      | type == "string"
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?$")
      and (if test("T")
        then try ((fromdateiso8601 | strftime("%Y-%m-%dT%H:%M:%SZ")) == $filed) catch false
        else try (((. + "T00:00:00Z") | fromdateiso8601 | strftime("%Y-%m-%d")) == $filed) catch false
        end);
    def optional_string($name): (has($name) | not) or (.[$name] | type == "string");
    def https_url:
      type == "string"
      and test("^https://[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?(?::[0-9]{1,5})?(?:[/?#][^[:space:]]*)?$");
    def link_url:
      https_url or (type == "string"
        and test("^http://dev-1\\.tailf848b0\\.ts\\.net:4387(?:[/?#][^[:space:]]*)?$"));
    def page_id: type == "string" and test("^[a-z0-9][a-z0-9-]{0,63}$");
    def opt_str: . == null or type == "string";
    def count: type == "number" and . >= 0 and (floor == .);
    def context:
      type == "object"
        and optional_string("task") and optional_string("reason") and optional_string("report")
        and ((has("answers") | not)
          or (.answers | type == "array"
            and ([.[] | type == "object" and (.at | opt_str) and (.mode | opt_str)
                  and (.text | type == "string")] | all)))
        and ((has("notes") | not) or (.notes | type == "array" and all(.[]; type == "string")))
        and ((has("page") | not)
          or (.page | type == "object" and (.id | page_id) and (.title | type == "string")));
    def links:
      type == "array"
        and length <= 24
        and ([.[]
          | type == "object"
            and ((((keys - ["url", "label"]) | length == 0) and (.url | link_url))
              or (((keys - ["page", "label"]) | length == 0) and (.page | page_id))
              or (((keys - ["path", "label"]) | length == 0)
                and (.path | type == "string" and test("^/[^[:space:]]+$"))))
            and optional_string("label")] | all);
    def version: type == "string" and test("^(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})$");
    def subject:
      type == "object"
        and (keys | sort) == ["artifact", "version"]
        and (.artifact | slug(128))
        and (.version | version);
    def options:
      type == "array"
        and ([.[]
          | type == "object"
            and (.value | slug(128))
            and (.label | nonempty_string)
            and optional_string("hint")] | all);
    def off_board:
      type == "object"
        and ((keys - ["question", "about", "freeform_hint", "malformed", "allow_freeform"]) | length == 0)
        and optional_string("question") and optional_string("about")
        and optional_string("freeform_hint") and optional_string("malformed")
        and ((has("allow_freeform") | not) or (.allow_freeform | type == "boolean"));
    # Each rule is one check that yields its failure message, or nothing.
    def holds(f): [try (if f then true else false end) catch false] | length > 0 and all;
    def rule(f; $msg): if holds(f) then empty else $msg end;
    def req($name; f):
      if has($name) | not then "missing required field \"\($name)\""
      else rule(.[$name] | f; "invalid field \"\($name)\"") end;
    def opt($name; f): if has($name) then req($name; f) else empty end;
    def repo_marker: req("repo"; . == null or type == "string");
    def call_item:
      req("key"; slug(128)),
      req("type"; . == "decision" or . == "merge" or . == "credential"),
      repo_marker,
      req("title"; nonempty_string),
      req("options"; options),

      (("about", "question", "malformed", "problem", "decide", "detail", "freeform_hint") as $f
        | opt($f; type == "string")),
      opt("pr_url"; https_url),
      opt("links"; links),
      opt("subject"; subject),
      (select(holds(.type == "merge" or .type == "credential") and has("subject"))
        | "field \"subject\" on a card that is not a decision"),
      (("free_text", "no_link", "options_inferred", "from_status", "allow_freeform") as $f
        | opt($f; type == "boolean")),
      opt("context"; context),
      opt("close"; . == "done" or . == "release"),
      opt("recommend_value"; slug(128)),
      # Rules across fields speak only once the fields they read are valid,
      # since the field rule above already refuses the card.
      (select(holds(.options | options))
        | rule((.options | length) > 0 or .allow_freeform == true or .type == "decision";
            "empty options on a card that is not a decision and does not allow free text"),
          rule((has("recommend_value") | not)
            or (.recommend_value as $recommend | [.options[].value] | index($recommend) != null);
            "field \"recommend_value\" names no option"),
          rule([.options[].value] | index("reconcile") == null;
            "option value \"reconcile\" is reserved")),
      opt("off_board"; off_board),
      (if .type == "merge" then req("risk"; nonempty_string) else empty end);
    def underway_item:
      repo_marker, req("name"; nonempty_string),
      (("id", "state", "doing", "kind") as $f | req($f; nonempty_string)),
      opt("pr_url"; https_url);
    def landed_item:
      repo_marker,
      (("id", "what", "owner") as $f | req($f; nonempty_string)),
      opt("pr_url"; https_url),
      opt("subject"; subject);
    def waiting_item:
      repo_marker, req("key"; slug(128)),
      req("title"; nonempty_string), req("reason"; type == "string"),
      opt("context"; context);
    def open_mr_item:
      ((keys - ["key", "repo", "title", "url", "state"])[] | "unexpected field \"\(.)\""),
      repo_marker, req("key"; slug(128)),
      req("title"; nonempty_string), req("state"; nonempty_string),
      req("url"; https_url);
    def charted_item:
      repo_marker, req("id"; slug(128)),
      req("title"; nonempty_string), req("reason"; type == "string"),
      req("dispatchable"; type == "boolean"),
      opt("kind"; . == "queued" or . == "warning"),
      opt("filed"; . == null or valid_filed),
      opt("context"; context),
      rule(if .kind == "warning" then .dispatchable == false else true end;
        "a warning row with \"dispatchable\" not false");
    def name_of:
      if type == "object" and (.key | type) == "string" then " (key \"\(.key)\")"
      elif type == "object" and (.id | type) == "string" then " (id \"\(.id)\")"
      else "" end;
    def section($name; item):
      if (.[$name] | type) == "array" then
        .[$name] | to_entries[] | .key as $index | .value
        | [if type == "object" then item else "not an object" end] as $failed
        | select($failed | length > 0)
        | "\($name)[\($index)]\(name_of): \($failed | join("; "))"
      else empty end;
    if type != "object" then "the payload is not a JSON object"
    else
      ([req("schema"; . == $schema),
        req("home"; nonempty_string),
        req("generated"; nonempty_string),
        req("prs_live"; type == "boolean"),
        (("captains_call", "underway", "landed", "charted") as $f | req($f; type == "array")),
        (("waiting", "open_mrs") as $f | opt($f; type == "array")),
        (("charted_more", "charted_warning_more", "open_mrs_more") as $f | opt($f; count)),
        rule(has("pages") | not; "field \"pages\", which only build may write")]
        | select(length > 0) | "payload: \(join("; "))"),
      section("captains_call"; call_item),
      section("underway"; underway_item),
      section("waiting"; waiting_item),
      section("open_mrs"; open_mr_item),
      section("landed"; landed_item),
      section("charted"; charted_item)
    end
  ' "$1"
}

# Print one `<key>: <problem>` line per Captain's Call card that does
# not state its decision (see EVERY CARD STATES ITS DECISION above;
# the check is bin/fm-bearings-card-check-lib.sh's, shared with the watcher).
# Only the build reads its cards' PR/MR links live and its linked pages' age,
# so a card naming one that already merged or closed, or a page not rebuilt
# since its worker last reported, is held back here and not by the watcher.
undecided_cards() {  # <data.json>
  local states links pages rc=0
  states=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-bearings-links.XXXXXX") || return 1
  links=$(fm_bearings_card_link_states "$1") && [ -n "$links" ] || links='{}'
  pages=$(fm_bearings_card_page_states "$1" "$STATE" "$FM_HOME/.lavish/pages") && [ -n "$pages" ] || pages='{}'
  # shellcheck disable=SC2016  # jq program text.
  jq -n -c --argjson l "$links" --argjson p "$pages" '$l + $p' > "$states" 2>/dev/null \
    || echo '{}' > "$states"
  fm_bearings_undecided_cards "$1" "$states" || rc=$?
  rm -f -- "$states"
  return "$rc"
}

# The jq definitions every build-made `cards_to_fix` row shares:
# owner_home is the `<home>/` prefix of the card's `context.task` (none when
# the task has no prefix or the prefix is `main`, so a main-owned row stays
# unsent), and fault_version(problem) hashes the card's title, question,
# options and links together with the fault, so a re-held card whose text or
# fault changed carries a new version and its owner hears of it once more.
# shellcheck disable=SC2016  # jq program text.
CARD_FAULT_JQ='
  def owner_home:
    (.context.task // "") | tostring
    | if test("^[A-Za-z0-9][A-Za-z0-9._-]*/.") then split("/")[0] else null end
    | if . == "main" then null else . end;
  def fault_hash($m; $p): reduce explode[] as $c (0; (. * $m + $c) % $p);
  def fault_version($problem):
    ([.title, .question, .decide, .options, .links, .pr_url, $problem] | tojson) as $s
    | "\($s | fault_hash(31; 2147483647))-\($s | fault_hash(131; 1000000007))";
  def fault_row($problem):
    {key, task: (.context.task // .key), title, problem: $problem}
    + (owner_home as $h | if $h == null then {} else {owner_home: $h} end)
    + {version: fault_version($problem)};
'

# Move each undecided card out of Captain's Call into `cards_to_fix` as
# {key, task, title, problem, owner_home?, version}, its `problem` the card's
# problem text, its task the card's owning task, and owner_home and version as
# CARD_FAULT_JQ defines them, so bin/fm-board-refresh.sh tells a mate home of
# its held-back card once per version. Leave `cards_to_fix` out when none was.
# Any other `problem` and any authored `cards_to_fix` are cleared: both are the
# build's own, never authored.
hold_back_undecided() {  # <undecided-lines>  (payload on stdin)
  jq -c --arg lines "$1" "$CARD_FAULT_JQ"'
    ( [ $lines | split("\n")[] | select(length > 0) | index(": ") as $i
        | {key: .[:$i], value: .[($i + 2):]} ] | from_entries ) as $why
    | .cards_to_fix = [ .captains_call[] | select($why[.key] != null)
        | fault_row($why[.key]) ]
    | .captains_call |= map(select($why[.key] == null) | del(.problem))
    | if .cards_to_fix == [] then del(.cards_to_fix) else . end'
}

# The verdicts board-broken.json carries, as {"cards": [...]} plus a "note"
# when a present file is stale or not the agreed shape.
broken_verdicts_file() {
  local file="$STATE/board-broken.json" max="${FM_BOARD_BROKEN_MAX_AGE:-1800}"
  if [ ! -e "$file" ]; then
    printf '{"cards":[]}\n'
    return 0
  fi
  case "$max" in ''|*[!0-9]*) max=1800 ;; esac
  jq -c --argjson now "$(date +%s)" --argjson max "$max" '
    def field: type == "string" and length > 0;
    def entry: type == "object" and ([.key, .reason, .owner_home_id, .version] | all(field));
    def epoch: try (sub("\\.[0-9]+"; "") | sub("(\\+00:?00)$"; "Z") | fromdateiso8601) catch null;
    if type == "object" and (.cards | type) == "array" and (.cards | all(entry))
        and (.as_of | type) == "string" and (.as_of | epoch) != null then
      if $now - (.as_of | epoch) > $max then
        {cards: [], note: "board-broken.json is stale (as_of \(.as_of), more than \($max) seconds old), so its \(.cards | length) broken card verdict(s) were not merged"}
      else {cards: [.cards[] | {key, reason, owner_home_id, version}]} end
    else {cards: [], note: "board-broken.json is not the agreed {as_of, cards: [{key, reason, owner_home_id, version}]} shape, so its broken card verdicts were not merged"} end
  ' "$file" 2>/dev/null \
    || printf '{"cards":[],"note":"board-broken.json is not readable JSON, so its broken card verdicts were not merged"}\n'
}

# The bearings verdicts build merges (see BROKEN VERDICTS FROM BEARINGS in the
# header): the file's verdicts less any for a main-home task that
# `bin/fm-captain-hold.sh open` reports is no longer an open captain call.
broken_verdicts() {
  local verdicts key closed='' rc
  verdicts=$(broken_verdicts_file)
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    rc=0
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$key" --distinguish-absent >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 1 ] || closed=$closed$key$'\n'
  done < <(printf '%s\n' "$verdicts" | jq -r '.cards[] | select(.owner_home_id == "main") | .key')
  [ -n "$closed" ] || { printf '%s\n' "$verdicts"; return 0; }
  printf '%s\n' "$verdicts" | jq -c --arg closed "$closed" '
    ($closed | split("\n") | map(select(length > 0))) as $c
    | .cards |= map(select(.owner_home_id != "main" or (.key as $k | $c | index($k) | not)))'
}

# Merge <verdicts> (broken_verdicts output) into `cards_to_fix`, once per key
# and never over a card the build itself held back, and set or clear
# `cards_to_fix_note`.
merge_broken_verdicts() {  # <verdicts-json>  (payload on stdin)
  jq -c --argjson v "$1" '
    [.cards_to_fix[]?.key] as $own
    | ( reduce ($v.cards[] | select(.key as $k | $own | index($k) | not)) as $c ([];
          if any(.[]; .key == $c.key) then .
          else . + [{key: $c.key, task: $c.key, problem: $c.reason,
                     home: $c.owner_home_id, version: $c.version}] end) ) as $external
    | .cards_to_fix = ((.cards_to_fix // []) + $external)
    | if .cards_to_fix == [] then del(.cards_to_fix) else . end
    | if $v.note then .cards_to_fix_note = $v.note else del(.cards_to_fix_note) end'
}

# Mark every live card past the first for one decision as a duplicate (see
# DUPLICATE CARDS in the header).
mark_duplicate_cards() {  # (payload on stdin)
  jq -c '
    def hold_id: if startswith("captain-hold-") then ltrimstr("captain-hold-") | sub("-[0-9]+$"; "") else . end;
    def task_ref: index("/") as $i
      | if $i == null then {home: "main", id: .} else {home: .[:$i], id: .[($i + 1):]} end;
    def status_ref($task): .key | ltrimstr("status.") as $r
      | ( if ($r | startswith($task + ".")) then {home: "main", dk: $r[(($task | length) + 1):]}
          else ($r | index("." + $task + ".")) as $i
            | if $i == null then null else {home: $r[:$i], dk: $r[($i + ($task | length) + 2):]} end end )
      | if . == null then null
        else {home, id: (if .dk == "default" then $task else (.dk | hold_id) end),
              hold: (.dk | startswith("captain-hold-"))} end;
    def ref: if .home != null then
        .home as $h | .key
        | (if $h != "main" and startswith($h + ".") then .[(($h | length) + 1):] else . end)
        | if startswith("captain-hold-") then {home: $h, id: hold_id, hold: true} else null end
      elif (.key | startswith("status.")) then status_ref(.task | tostring | sub("^.*/"; ""))
      else .task | tostring | task_ref end;
    ( [ (.captains_call // [] | to_entries[]
         | {where: "call", i: .key, key: .value.key, task: (.value.context.task // .value.key),
            held: (.value.from_status != true and (.value.key | startswith("status.") | not))}),
        (.cards_to_fix // [] | to_entries[]
         | {where: "fix", i: .key, key: .value.key, task: .value.task, home: .value.home,
            held: (.value.home == null and (.value.key | startswith("status.") | not))}) ]
      | map(. + {ref: ref} | select(.ref != null))
      | group_by([.ref.home, .ref.id]) | map(select(length > 1))
      | map(sort_by([.where == "fix", .i]) | (map(select(.held))[0] // .[0]) as $kept
            | .[] | select(. != $kept)
            | select(($kept.held and .ref.hold == true and .home != null) | not)
            | {where, key, kept: $kept.key, echo: ($kept.held and .ref.hold == true)}) ) as $dups
    | ($dups | map(select(.echo)) | map({(.where + "\t" + .key): true}) | add // {}) as $echo
    | ($dups | map(select(.echo | not)) | map(select(.where == "call")) | map({(.key): .kept}) | add // {}) as $call
    | ($dups | map(select(.echo | not)) | map(select(.where == "fix")) | map({(.key): .kept}) | add // {}) as $fix
    | .cards_to_fix = ( (.cards_to_fix // [] | map(select($echo["fix\t" + .key] | not))
          | map(if $fix[.key] then .problem = "duplicate of \($fix[.key]): answer there" else . end))
        + [ .captains_call // [] | .[] | select($call[.key] != null)
            | {key, task: (.context.task // .key), title, problem: "duplicate of \($call[.key]): answer there"} ] )
    | .captains_call |= map(select($call[.key] == null and ($echo["call\t" + .key] | not)))
    | if .cards_to_fix == [] then del(.cards_to_fix) else . end'
}

# Move each Captain's Call card <lines> (fm_bearings_unrecommended_cards
# output) names into `cards_to_fix` as {key, task, title, problem, owner_home?,
# version}, adding no row for a key that already has one, and leave
# `cards_to_fix` out when it ends up empty (see CARDS WITH NO RECOMMENDATION in
# the header).
hold_back_unrecommended() {  # <unrecommended-lines>  (payload on stdin)
  jq -c --arg lines "$1" "$CARD_FAULT_JQ"'
    ( [ $lines | split("\n")[] | select(length > 0) | index(": ") as $i
        | {key: .[:$i], value: .[($i + 2):]} ] | from_entries ) as $why
    | [.cards_to_fix[]?.key] as $own
    # A secondmate status card (key status.<home>.<task>.<k>, bare task in
    # context.task) names its home in its key, not its task.
    | def status_home:
        (.context.task // "" | tostring | gsub("[^A-Za-z0-9._-]"; "-")) as $t
        | (.key | tostring | ltrimstr("status.")) as $r
        | if (.key | tostring | startswith("status.")) and $t != "" and ($r | startswith($t + ".") | not)
          then ($r | index("." + $t + ".")) as $i | if $i == null or $i == 0 then null else $r[:$i] end
          else null end;
    .cards_to_fix = ((.cards_to_fix // []) + [ .captains_call[]?
          | select($why[.key] != null and (.key as $k | $own | index($k) | not))
          | fault_row($why[.key])
            + (status_home | if . == null or . == "main" then {} else {owner_home: .} end) ])
    | .captains_call |= map(select($why[.key] == null))
    | if .cards_to_fix == [] then del(.cards_to_fix) else . end'
}

# Publish the held-back cards as `<task>\t<key>\t<problem>[\t<home>]` lines at
# <state>/board-cards-to-fix, which bin/fm-wake-drain.sh presents to main as
# CARDS TO FIX, or remove that file when no card was held back.
publish_cards_to_fix() {  # <state-dir>  (payload on stdin)
  local dest="$1/board-cards-to-fix" tmp lines
  lines=$(jq -r '.cards_to_fix[]? | [.task, .key, .problem] + (if .home then [.home] else [] end)
    | map(gsub("[[:cntrl:]]"; " ")) | join("\t")') \
    || return 1
  if [ -z "$lines" ]; then
    rm -f -- "$dest"
    return
  fi
  mkdir -p -- "$1" || return 1
  tmp=$(umask 077; mktemp "$1/.board-cards-to-fix.XXXXXX") || return 1
  if ! { printf '%s\n' "$lines" > "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Every live page registered through bin/fm-board-page.sh, oldest first, as the
# board data's `pages` array, then every unregistered page folder a card of the
# effective payload links as `{page: <id>}` (PAGES SHOWN IN PLACE). A record
# that does not parse or carries a bad id is left out rather than failing the
# build; href follows PAGES SHOWN IN PLACE.
live_pages_json() {  # <effective-payload>
  local f folder entry id registered
  registered=$(for f in "$STATE"/pages/*/page.json; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    folder="${f%/page.json}"
    folder="$FM_HOME/.lavish/pages/${folder##*/}"
    entry=page.html
    if [ ! -e "$folder/page.html" ] && [ -f "$folder/page.md" ]; then
      entry=page.md
    fi
    jq -c --arg entry "$entry" 'select(type == "object" and .state == "live"
             and (.id | type == "string" and test("^[a-z0-9][a-z0-9-]{0,63}$"))
             and (.title | type == "string" and length > 0))
           | {id, title, opened: (.opened // ""), href: ("pages/" + .id + "/" + $entry),
              replaces: ([.replaces // [] | arrays | .[] | strings]),
              task: (.task | if type == "string" and length > 0 then . else null end)}' "$f" 2>/dev/null
  done | jq -s -c 'sort_by(.opened, .id)') || registered='[]'
  jq -r '[.captains_call[]?.links[]? | objects | .page | strings
          | select(test("^[a-z0-9][a-z0-9-]{0,63}$"))] | unique[]' "$1" 2>/dev/null \
    | while IFS= read -r id; do
        [ ! -e "$STATE/pages/$id/page.json" ] && [ ! -L "$STATE/pages/$id/page.json" ] || continue
        folder="$FM_HOME/.lavish/pages/$id"
        [ -d "$folder" ] && [ ! -L "$folder" ] || continue
        if [ -f "$folder/page.html" ] && [ ! -L "$folder/page.html" ]; then entry=page.html
        elif [ -f "$folder/page.md" ] && [ ! -L "$folder/page.md" ]; then entry=page.md
        else continue; fi
        jq -n -c --arg id "$id" --arg entry "$entry" \
          '{id: $id, href: ("pages/" + $id + "/" + $entry), replaces: [], task: null}'
      done | jq -s -c --argjson registered "$registered" --slurpfile payload "$1" '
        [$payload[0].captains_call[]?.links[]? | objects | select(.page | type == "string")] as $links
        | $registered + map(.id as $id
            | {id, title: ([$links[] | select(.page == $id) | .label | strings | select(length > 0)][0] // $id)} + .)' \
    | pages_named_by_status
}

# Add `named_by` to each page in the pages JSON on stdin: the task ids whose own
# status file ($STATE/<task>.status) names the page as a whole `page:<id>` token.
pages_named_by_status() {
  local pages id named
  pages=$(cat)
  for id in $(printf '%s\n' "$pages" | jq -r '.[].id'); do
    named=$(grep -lE "(^|[^[:alnum:]-])page:$id([^[:alnum:]-]|\$)" "$STATE"/*.status 2>/dev/null \
              | sed 's#^.*/##; s#\.status$##' | jq -R -s -c 'split("\n") | map(select(length > 0))') \
      || named='[]'
    pages=$(printf '%s\n' "$pages" | jq -c --arg id "$id" --argjson named "${named:-[]}" \
              'map(if .id == $id then .named_by = $named else . end)')
  done
  printf '%s\n' "$pages"
}

# Every Lavish session the server lists, as {"<session-id>": "<page-id>"} for a
# session showing a live registered page (its file in that page's served folder,
# or in a folder named for that page id) or "" for the board's own session. A
# session showing anything else is left out, and so is everything when the
# listing cannot be read: a link nothing resolves becomes a note, never a link
# out of the board. A row is `<file>,<status>,"<url>",<pending>`, optionally
# followed by a `,<listener>` column.
lavish_session_pages() {  # <pages-json>
  local pages=$1 listing served board
  command -v lavish-axi >/dev/null 2>&1 || { printf '{}\n'; return 0; }
  listing=$(lavish-axi 2>/dev/null) || { printf '{}\n'; return 0; }
  served=$(board_realpath "$FM_HOME/.lavish/pages" || printf '%s' "$FM_HOME/.lavish/pages")
  board=$(board_realpath "$(board_path)" || board_path)
  printf '%s\n' "$listing" \
    | sed -n 's/^[[:space:]]*\(.*\),[A-Za-z-]*,"\(https\{0,1\}:[^"]*\)",[^"]*$/\1\t\2/p' \
    | jq -R -s -c --argjson pages "$pages" --arg served "$served/" --arg board "$board" '
        ([$pages[].id]) as $live
        | [ split("\n")[] | select(length > 0) | split("\t")
            | select(length == 2)
            | (.[1] | capture("/session/(?<s>[A-Za-z0-9]+)").s // empty) as $sid
            | .[0] as $file
            | (if $file == $board then ""
               elif ($file | startswith($served)) then ($file | ltrimstr($served) | split("/")[0])
               else ($file | split("/") | .[-2] // "") end) as $id
            | select($id == "" and $file == $board or ($live | index([$id])))
            | {key: $sid, value: $id} ]
        | from_entries'
}

# Link each card, Waiting row and Charted row to the live page about its work
# (see A PAGE LINK OPENS IN PLACE above). Reads the effective payload on stdin.
attach_page_links() {  # <pages-json>
  jq -c --argjson pages "$1" '
    def names($id): type == "string" and test("(^|[^a-z0-9-])" + $id + "($|[^a-z0-9-])"; "i");
    def names_title($t):
      type == "string" and ($t | type == "string" and length >= 12)
      and (ascii_downcase | contains($t | ascii_downcase));
    def task_ids($i): [$i.key, $i.id, ($i.context.task // null)] | map(strings | ., (split("/") | last)) | unique;
    def texts($i): ($i.title, $i.question, $i.about, $i.reason, $i.context.reason, ($i.context.notes // [])[]);
    def page_words($p): [($p.id, $p.title) | ascii_downcase | scan("[a-z]{4,}")] | unique;
    def names_kind($p):
      type == "string"
      and ([ascii_downcase | scan("([a-z]{4,}) page\\b") | .[0]] as $k | page_words($p) as $w
           | any($k[]; . as $x | $w | index([$x])));
    def about_page($i; $p):
      (task_ids($i) as $t
         | ($t | index([$p.id])) or ($p.task != null and ($t | index([$p.task])))
           or (any(($p.named_by // [])[]; . as $n | $t | index([$n])) and any(texts($i); names_kind($p))))
      or any(texts($i); names($p.id) or names_title($p.title));
    def pages_for($i): [ $pages[] | select(about_page($i; .)) ];
    # A page opened before the latest answer the card records served a hold
    # the captain already answered: only the card text naming it links it.
    def answered_since($i; $p):
      ($p.opened // "") as $o
      | $o != "" and any(($i.context.answers // [])[]; ((.at // "") | tostring) > $o);
    def card_pages($c):
      [ pages_for($c)[] | . as $p
        | select((answered_since($c; $p) | not)
                 or any(texts($c); names($p.id) or names_title($p.title))) ];
    # A context report that is a file in a live page folder is that page.
    def report_page:
      ((.context.report // null) | if type == "string"
        then (capture("/[.]lavish/pages/(?<id>[a-z0-9][a-z0-9-]{0,63})/[^/]+$").id // null) else null end) as $id
      | ([$pages[] | select($id != null and .id == $id)][0] // null) as $p
      | if $p != null then .context.page = {id: $p.id, title: $p.title} | del(.context.report) else . end;
    .captains_call |= map(
      report_page
      | . as $c
      | [ card_pages($c)[] | {page: .id, label: .title} ] as $auto
      | if ($auto | length) == 0 then .
        else .links = ( [ (.links // [])[] | select(has("page")) ] + $auto + [ (.links // [])[] | select(has("page") | not) ]
                        | def link_key: .url // (if has("page") then "page:" + .page else "path:" + (.path // "") end);
                          reduce .[] as $l ([]; ($l | link_key) as $k
                                                | if any(.[]; link_key == $k) then . else . + [$l] end)
                        | .[:24] ) end)
    | def with_page: report_page | . as $r | (pages_for($r)[0] // null) as $p
        | if $p != null and has("context") and (.context.page == null)
          then .context.page = {id: $p.id, title: $p.title} else . end;
      (if has("waiting") then .waiting |= map(with_page) else . end)
    | .charted |= map(with_page)'
}

# Rewrite every card link to a Lavish page as described under A PAGE LINK OPENS
# IN PLACE in the header. Reads the effective payload on stdin.
resolve_page_links() {  # <pages-json> <sessions-json>
  jq -c --argjson pages "$1" --argjson sessions "$2" '
    ([$pages[].id]) as $live
    | def lavish: type == "string" and test("^http://dev-1\\.tailf848b0\\.ts\\.net:4387(?:[/?#]|$)");
      def label_of: if (.label // "") != "" then {label} else {label: "Lavish page"} end;
      def resolve:
        if has("page") then
          (.page as $p | if ($live | index([$p])) then . else label_of + {not_in_board: true} end)
        elif (.url | lavish) then
          ((.url | capture("/session/(?<s>[A-Za-z0-9]+)").s // null) as $sid
           | ($sid | if . == null then null
                     else ($sessions[.] // ([$pages[] | select(.replaces | index([$sid])) | .id][0])) end) as $id
           | if $id == "" then empty
             elif $id != null and ($live | index([$id])) then label_of + {page: $id}
             else label_of + {not_in_board: true} end)
        else . end;
    . + {pages: ($pages | map(del(.replaces, .task, .named_by, .opened)))}
    | .captains_call |= map(
        (if has("links") then .links |= map(resolve) else . end)
        | if has("off_board") then
            (if any((.links // [])[]; has("page")) then . else . + .off_board end) | del(.off_board)
          else . end
        | [ (.links // [])[] | select(has("page")) ] as $pl
        | reduce $pl[] as $l (.;
            (if ($pl | length) == 1 then "the linked page" else "the \"" + $l.label + "\" page" end) as $say
            | reduce ("question", "about") as $f (.;
                if (.[$f] | type) == "string"
                then .[$f] |= gsub("(?<![[:alnum:]-])page:" + $l.page + "(?![[:alnum:]-])"; $say)
                else . end)))'
}

# --- Lavish session liveness -------------------------------------------------
# Verified against lavish-axi 0.1.61. `lavish-axi <file>` EXITS 0 even when it
# refuses to reopen a session the captain ended from the browser, reporting
# `status: user-ended` and the same session id, so an exit-code check alone
# cannot tell a live board from a dead one. The establish status is an initial
# signal only; the server's fresh session listing must also show the canonical
# board open before the build may bind or arm its source.

board_realpath() {  # <board>
  perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1" 2>/dev/null
}

lavish_status_field() {  # <lavish-axi output>
  printf '%s\n' "$1" | sed -n 's/^[[:space:]]*status:[[:space:]]*//p' | head -1 | tr -d '"'
}

# The server's own listing, keyed on the canonical artifact path. Rows are
# `<file>,<status>,"<url>",<pending>`, and only a live session is listed `open`.
lavish_session_listed_open() {  # <canonical-board-path>
  local listing
  listing=$(lavish-axi 2>/dev/null) || return 1
  printf '%s\n' "$listing" | awk -v path="$1" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    index(line, path ",") == 1 {
      rest = substr(line, length(path) + 2)
      split(rest, field, ",")
      if (field[1] == "open") { found = 1 }
    }
    END { exit found ? 0 : 1 }
  '
}

lavish_board_live() {  # <establish output> <canonical-board-path>
  lavish_session_listed_open "$2"
}

# A LAVISH SESSION STEP SURVIVES AN INTERMITTENT FAILURE. lavish-axi can fail
# for a moment (a server restarting, a listing that lags a reopen), so each
# session step below - establish, reopen, and the proof that a reopen went live
# - gets up to LAVISH_SESSION_ATTEMPTS attempts with a short pause between them,
# saying on stderr when it retries. After the last attempt the step fails with
# the same message it always had. A missing lavish-axi is refused before any
# step runs (serve_board) and is never retried.
LAVISH_SESSION_ATTEMPTS=3

lavish_retry_pause() {  # <what failed> <next attempt>
  printf 'fm-bearings-board: %s; retrying (attempt %s of %s)\n' "$1" "$2" "$LAVISH_SESSION_ATTEMPTS" >&2
  sleep "${FM_BEARINGS_BOARD_LAVISH_RETRY_DELAY:-1}" 2>/dev/null || :
}

# Establish the board session and PROVE it is live before anything arms a poll
# on it. A session the captain ended is reopened - the captain asked for
# this board, which is exactly the attention `--reopen` exists for - and a
# session that is still not live after the bounded reopen attempts refuses the
# build rather than arming a poll that can never attach.
establish_board_session() {  # <board> <reopen-0-or-1>
  local board=$1 reopen=$2 real out status version attempt
  BOARD_SESSION_REOPENED=0
  real=$(board_realpath "$board") || fail "cannot resolve the board path: $board"
  # --no-open: a rebuild must never open another browser tab. A window that is
  # already connected re-reads the board data file itself.
  attempt=1
  until out=$(lavish-axi "$board" --no-open); do
    [ "$attempt" -lt "$LAVISH_SESSION_ATTEMPTS" ] || fail "cannot establish the board Lavish session"
    attempt=$((attempt + 1))
    lavish_retry_pause "cannot establish the board Lavish session" "$attempt"
  done
  printf '%s\n' "$out"
  if lavish_board_live "$out" "$real"; then
    printf 'session: live\n'
    return 0
  fi
  [ "$reopen" = 1 ] \
    || fail "the board Lavish session is not live and --no-reopen leaves an ended session ended; the rewritten board shows on the next /bearings"
  attempt=1
  while :; do
    if out=$(lavish-axi "$board" --reopen); then
      printf '%s\n' "$out"
      if lavish_board_live "$out" "$real"; then
        BOARD_SESSION_REOPENED=1
        printf 'session: reopened\n'
        return 0
      fi
      [ "$attempt" -lt "$LAVISH_SESSION_ATTEMPTS" ] || break
      attempt=$((attempt + 1))
      lavish_retry_pause "the board Lavish session is not live after reopening it" "$attempt"
      # The listing can lag a reopen that worked; check it again before
      # reopening again, so a slow listing never opens a second tab.
      if lavish_board_live "$out" "$real"; then
        BOARD_SESSION_REOPENED=1
        printf 'session: reopened\n'
        return 0
      fi
    else
      [ "$attempt" -lt "$LAVISH_SESSION_ATTEMPTS" ] || fail "cannot reopen the ended board Lavish session"
      attempt=$((attempt + 1))
      lavish_retry_pause "cannot reopen the ended board Lavish session" "$attempt"
    fi
  done
  status=$(lavish_status_field "$out")
  version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
  fail "the board Lavish session is not live after reopening it (lavish-axi ${version:-version-unknown} reported status ${status:-none}); refusing to arm a poll on an ended session"
}

# --- Captain's Call hygiene ---------------------------------------------------
# A held decision whose subject already shipped is not a live call, so it is
# dropped here instead of being carded again. All checks use exact structured
# identities; unknown subject state keeps the card.

decision_card_is_stale() {  # <task-id> <landed-0-or-1> <home>
  local task=$1 landed=$2 home=$3 rc=0
  if [ "$landed" = 1 ]; then
    printf 'structured subject already landed\n'
    return 0
  fi
  # This home's backlog answers only for this home's cards: another home's
  # card shares no task with a main task that happens to carry its id.
  [ "$home" = "(main)" ] || return 1
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$task" --distinguish-absent >/dev/null 2>&1 || rc=$?
  # 1 is a definite "no longer an open captain call". 2 is "cannot tell", 3 is
  # absent from this backlog, and a call wrongly hidden is worse than a card
  # wrongly shown, so both uncertain and absent cards stay.
  if [ "$rc" -eq 1 ]; then
    printf 'no longer an open captain call\n'
    return 0
  fi
  return 1
}

# Drop every stale decision card, then give every surviving decision card the
# standard reconcile choice. Injecting it here is what makes "every decision
# card offers reconcile" a property of the board rather than of the composer's
# memory; the validator prevents duplicate decision options.
# A card is landed by task only when its own home's task with that id landed:
# a card's home is the `<home>/` prefix of its `context.task` (main when there
# is none, as owner_home reads it), a landed row's home is its `owner`, and
# cards are dropped by position, so a main task closing never hides another
# home's card that shares its id.
effective_payload() {  # <data.json> <dest.json>
  local data=$1 dest=$2 cards index key home landed reason drop=''
  cards=$(jq -r '
    def version_parts: split(".") | map(tonumber);
    def home_of: if . == null or . == "" or . == "main" then "(main)" else . end;
    def card_home:
      (.context.task // "") | tostring
      | if test("^[A-Za-z0-9][A-Za-z0-9._-]*/.") then split("/")[0] else null end
      | home_of;
    . as $payload
    | .captains_call | to_entries[]
    | select(.value.type == "decision")
    | .key as $index | .value as $card
    | ($card | card_home) as $home
    | (($payload.landed | any(.id == $card.key and (.owner | home_of) == $home))
        or (($card.pr_url? != null) and ($payload.landed | any(.pr_url? == $card.pr_url)))
        or (($card.subject? != null) and ($payload.landed | any(
          (.subject? != null)
          and (.subject.artifact == $card.subject.artifact)
          and ((.subject.version | version_parts) >= ($card.subject.version | version_parts)))))) as $landed
    | [$index, $card.key, $home, (if $landed then 1 else 0 end)] | map(tostring) | join("\t")
  ' "$data") || return 1
  while IFS=$'\t' read -r index key home landed; do
    [ -n "$index" ] || continue
    reason=$(decision_card_is_stale "$key" "$landed" "$home") || continue
    printf 'dropped-landed-card: %s (%s)\n' "$key" "$reason" >&2
    drop=$drop$index,
  done <<< "$cards"
  jq --argjson dropped "[${drop%,}]" '
    .captains_call = [
      .captains_call | to_entries[]
      | .key as $index
      | select(.value.type != "decision" or (($dropped | index($index)) == null))
      | .value
      | if .type == "decision"
        then .options += [{
          value: "reconcile",
          label: "Already settled? Re-check and close it",
          hint: "Re-check the latest state, then close this with evidence or keep it open with a note"
        }]
        else . end
    ]' "$data" > "$dest" || return 1
}

# The OWNER column bin/fm-procevent.sh already publishes: live, none,
# orphaned, or uncertain. Empty means the source is not registered at all.
source_owner() {  # <source-id>
  "$SCRIPT_DIR/fm-procevent.sh" list 2>/dev/null \
    | awk -v id="$1" 'NR > 1 && $1 == id { print $3 }'
}

# A replacement listener is started detached, so it claims the source shortly
# after reconcile returns. Wait for that claim rather than reporting the race.
await_source_owner() {  # <source-id>
  local owner i=0
  while [ "$i" -lt 50 ]; do
    owner=$(source_owner "$1")
    [ "$owner" != live ] || { printf '%s\n' "$owner"; return 0; }
    sleep 0.1
    i=$((i + 1))
  done
  printf '%s\n' "${owner:-none}"
}

command_build() {
  local data board board_data board_app board_stamp json tmp extracted effective pages code stamp stage undecided unrecommended verdicts note errors more reopen=1
  if [ "${1-}" = --no-reopen ]; then reopen=0; shift; fi
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  data=$1
  command -v jq >/dev/null 2>&1 || fail "jq is required"
  [ -f "$data" ] || fail "board data does not exist: $data"
  jq empty "$data" 2>/dev/null || fail "board data is not valid JSON: $data"
  errors=$(payload_errors "$data") || fail "board data does not satisfy $BOARD_SCHEMA: $data"
  if [ -n "$errors" ]; then
    more=$(printf '%s\n' "$errors" | sed 1d | wc -l | tr -d ' ')
    case $more in
      0) more= ;;
      1) more=" (and 1 more failing item)" ;;
      *) more=" (and $more more failing items)" ;;
    esac
    fail "board data does not satisfy $BOARD_SCHEMA: $data: $(printf '%s\n' "$errors" | head -n 1)$more"
  fi
  [ -f "$TEMPLATE" ] && [ ! -L "$TEMPLATE" ] || fail "board template is missing: $TEMPLATE"
  [ "$(grep -cxF "$DATA_SCRIPT" "$TEMPLATE")" -eq 1 ] \
    || fail "board template does not load the board data file exactly once: $TEMPLATE"
  refuse_foreign_template
  code=$(cksum < "$TEMPLATE" | awk '{print $1 "-" $2}')
  stage=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-bearings-board.XXXXXX") \
    || fail "cannot stage the board page"
  if ! render_board_files "$code" "$stage/page.html" "$stage/app.js"; then
    rm -rf -- "$stage"
    fail "board template must carry exactly one inline <script> line and one </script> line after its data-file load: $TEMPLATE"
  fi

  effective=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-bearings-payload.XXXXXX") \
    || fail "cannot stage the board payload"
  if ! effective_payload "$data" "$effective"; then
    rm -f -- "$effective"
    fail "cannot reconcile the board payload against landed work"
  fi
  pages=$(live_pages_json "$effective")
  if ! json=$(attach_page_links "$pages" < "$effective") || ! printf '%s\n' "$json" > "$effective"; then
    rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot link the board pages: $data"
  fi
  undecided=$(undecided_cards "$effective") \
    || { rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot check the Captain's Call cards: $data"; }
  if [ -n "$undecided" ]; then
    printf '%s\n' "$undecided" | sed 's/^/undecided-card: /' >&2
    printf 'fm-bearings-board: held back Captain'"'"'s Call cards with no explicit decision - %s: %s\n' \
      "$(printf '%s' "$undecided" | paste -sd ';' - | sed 's/;/; /g')" "$data" >&2
  fi
  if ! json=$(hold_back_undecided "$undecided" < "$effective") || ! printf '%s\n' "$json" > "$effective"; then
    rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot hold back the Captain's Call cards: $data"
  fi
  verdicts=$(broken_verdicts)
  note=$(printf '%s\n' "$verdicts" | jq -r '.note // empty')
  [ -z "$note" ] || printf 'fm-bearings-board: %s\n' "$note" >&2
  if ! json=$(merge_broken_verdicts "$verdicts" < "$effective") || ! printf '%s\n' "$json" > "$effective"; then
    rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot merge the bearings broken card verdicts: $data"
  fi
  if ! json=$(mark_duplicate_cards < "$effective") || ! printf '%s\n' "$json" > "$effective"; then
    rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot mark the duplicate cards: $data"
  fi
  unrecommended=$(fm_bearings_unrecommended_cards "$effective") \
    || { rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot check the Captain's Call recommendations: $data"; }
  if ! json=$(hold_back_unrecommended "$unrecommended" < "$effective") || ! printf '%s\n' "$json" > "$effective"; then
    rm -f -- "$effective"; rm -rf -- "$stage"; fail "cannot hold back the cards with no recommendation: $data"
  fi
  # Only a card that links a Lavish page needs the server's session listing.
  sessions='{}'
  if jq -e '[.captains_call[]?.links[]?.url | strings
             | test("^http://dev-1\\.tailf848b0\\.ts\\.net:4387(?:[/?#]|$)")] | any' \
      "$effective" >/dev/null 2>&1; then
    sessions=$(lavish_session_pages "$pages")
  fi
  json=$(resolve_page_links "$pages" "$sessions" < "$effective") \
    || { rm -f -- "$effective"; fail "cannot compact the board data"; }
  rm -f -- "$effective"
  json=$(printf '%s\n' "$json" | jq -c --arg code "$code" '. + {board_code: $code}') \
    || { rm -rf -- "$stage"; fail "cannot stamp the board data"; }
  stamp=$(printf '%s\n' "$json" | cksum | awk '{print $1 "-" $2}')
  json=$(printf '%s\n' "$json" | jq -c --arg stamp "$stamp" '. + {data_stamp: $stamp}') \
    || { rm -rf -- "$stage"; fail "cannot stamp the board data"; }
  # `<` never appears in JSON syntax outside strings, so escaping every
  # occurrence keeps the payload valid JSON while making </script> inert.
  json=${json//</\\u003c}

  board=$(board_path)
  board_data=$(board_data_path "$board")
  board_app=$(board_app_path "$board")
  board_stamp=$(board_stamp_path "$board")
  (umask 077; mkdir -p "${board%/*}") || { rm -rf -- "$stage"; fail "cannot create ${board%/*}"; }
  # The code file goes first, so the data that names its stamp never reaches
  # an open page before the code it asks that page to reload into.
  tmp=$(umask 077; mktemp "${board%/*}/.board-app.XXXXXX") \
    || { rm -rf -- "$stage"; fail "cannot stage the board code"; }
  cp -- "$stage/app.js" "$tmp" || { rm -f -- "$tmp"; rm -rf -- "$stage"; fail "cannot write the board code"; }
  publish_if_changed "$tmp" "$board_app" "board code" || { rm -rf -- "$stage"; exit 1; }
  tmp=$(umask 077; mktemp "${board%/*}/.board-data.XXXXXX") \
    || { rm -rf -- "$stage"; fail "cannot stage the board data"; }
  if ! printf '%s%s;\n' "$DATA_PREFIX" "$json" > "$tmp"; then
    rm -f -- "$tmp"; rm -rf -- "$stage"
    fail "cannot write the board data"
  fi
  # Round-trip the payload back out of the data file, so a board that would
  # fail to parse in the browser fails here instead.
  extracted=$(cat -- "$tmp")
  extracted=${extracted#"$DATA_PREFIX"}
  extracted=${extracted%;}
  if ! printf '%s\n' "$extracted" | jq -e --arg schema "$BOARD_SCHEMA" '.schema == $schema' >/dev/null 2>&1; then
    rm -f -- "$tmp"; rm -rf -- "$stage"
    fail "the built board data does not carry a readable $BOARD_SCHEMA payload"
  fi
  if ! { chmod 0600 "$tmp" && mv -f -- "$tmp" "$board_data"; }; then
    rm -f -- "$tmp"; rm -rf -- "$stage"
    fail "cannot publish the board data"
  fi
  tmp=$(umask 077; mktemp "${board%/*}/.board-stamp.XXXXXX") \
    || { rm -rf -- "$stage"; fail "cannot stage the board data stamp"; }
  if ! printf 'window.FM_BEARINGS_BOARD_STAMP = "%s";\n' "$stamp" > "$tmp"; then
    rm -f -- "$tmp"; rm -rf -- "$stage"
    fail "cannot write the board data stamp"
  fi
  publish_if_changed "$tmp" "$board_stamp" "board data stamp" || { rm -rf -- "$stage"; exit 1; }
  printf '%s\n' "$json" | publish_cards_to_fix "$STATE" \
    || { rm -rf -- "$stage"; fail "cannot publish the cards to fix to $STATE"; }
  # The page file changes only when the template's markup or styles do,
  # because any change to it makes Lavish reload the captain's open page.
  tmp=$(umask 077; mktemp "${board%/*}/.board.XXXXXX") \
    || { rm -rf -- "$stage"; fail "cannot stage the board"; }
  cp -- "$stage/page.html" "$tmp" || { rm -f -- "$tmp"; rm -rf -- "$stage"; fail "cannot write the board"; }
  rm -rf -- "$stage"
  publish_if_changed "$tmp" "$board" "board" || exit 1
  printf 'board: %s\n' "$board"
  printf 'data: %s\n' "$board_data"
  serve_board "$board" "$reopen"
}

# Serve the board and keep its answer source listening: establish and prove the
# Lavish session (reopening an ended one), then bind before arm, then prove a
# live listener. Shared by build and url so a reopened board can never come
# back without somewhere for its answers to go.
serve_board() {  # <board> <reopen-0-or-1>
  local board=$1 reopen=$2 sid owner version pre_reopen_owner
  command -v lavish-axi >/dev/null 2>&1 || fail "lavish-axi is not installed"
  sid=$("$SCRIPT_DIR/fm-procevent-lavish.sh" source-id "$board") \
    || fail "cannot derive the board source id"
  pre_reopen_owner=$(source_owner "$sid")
  establish_board_session "$board" "$reopen"
  if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
    "$SCRIPT_DIR/fm-procevent-lavish.sh" retire "$board" >/dev/null \
      || fail "cannot retire the pre-reopen source generation (observed owner: ${pre_reopen_owner:-none})"
  fi
  if ! lavish_session_listed_open "$(board_realpath "$board")"; then
    version=$(lavish-axi --version 2>/dev/null | tr -d '[:space:]')
    fail "the board Lavish session is not listed open immediately before arming (lavish-axi ${version:-version-unknown}); refusing to arm a poll on observed state not-open"
  fi
  printf 'served: %s\n' "$board"

  "$SCRIPT_DIR/fm-captain-hold.sh" bind "$sid" >/dev/null \
    || fail "cannot bind the board source to the keyed-answer intake"
  printf 'bound: %s\n' "$sid"

  owner=$(source_owner "$sid")
  if [ "$BOARD_SESSION_REOPENED" = 1 ]; then
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm a fresh board source after reopening"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  elif [ -n "$owner" ]; then
    printf 'already-armed: %s\n' "$sid"
  else
    "$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$board" >/dev/null \
      || fail "cannot arm the board as a process-event source"
    printf 'armed: %s\n' "$sid"
    owner=$(source_owner "$sid")
  fi
  # Registered is not listening. A board whose source has no live owner gets a
  # replacement started now rather than at the next supervision cycle, which is
  # what keeps a rebuilt board from sitting silent behind `already-armed`.
  if [ "$owner" != live ]; then
    "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
    owner=$(await_source_owner "$sid")
    if [ "$owner" != live ]; then
      fail "source $sid is not listening after reconcile (observed owner: ${owner:-none})"
    fi
    printf 'listening: live\n'
  fi
}

# The board URL as the server's own listing reports it for the canonical path.
lavish_listed_url() {  # <canonical-board-path>
  local listing
  listing=$(lavish-axi 2>/dev/null) || return 1
  printf '%s\n' "$listing" | awk -v path="$1" '
    { line = $0; sub(/^[[:space:]]+/, "", line) }
    index(line, path ",open,\"") == 1 {
      rest = substr(line, length(path) + 8)
      url = substr(rest, 1, index(rest, "\"") - 1)
      if (url != "") { print url; found = 1; exit }
    }
    END { exit found ? 0 : 1 }
  '
}

command_url() {
  local board out url page="" data
  case "$#:${1:-}" in
    0:) ;;
    2:--page) page=$2 ;;
    *) usage >&2; exit 2 ;;
  esac
  board=$(board_path)
  [ -f "$board" ] || fail "no board has been built in this home yet: $board (run /bearings lavish first)"
  if [ -n "$page" ]; then
    [[ "$page" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || fail "not a board page id: $page"
    data=$(head -n 1 "$(board_data_path "$board")" 2>/dev/null) || data=""
    data=${data#"$DATA_PREFIX"}
    printf '%s' "${data%;}" | jq -e --arg id "$page" 'any(.pages[]?; .id == $id)' >/dev/null 2>&1 \
      || fail "page $page is not on the board: open it with fm-board-page.sh open $page --title <title> --task <task>, then ask again"
  fi
  # Asking for the link is the captain asking for the board, so an ended
  # session is reopened here exactly as build would; no browser is ever opened.
  out=$(LAVISH_AXI_NO_OPEN=1 serve_board "$board" 1) || exit 1
  url=$(lavish_listed_url "$(board_realpath "$board")") \
    || fail "the board is live but the Lavish listing carries no URL for it"
  case "$out" in
    *"session: reopened"*)
      printf 'reopened: yes\n' >&2
      ;;
  esac
  if [ -n "$page" ]; then
    case "$url" in
      *\?*) url="$url&page=$page" ;;
      *) url="$url?page=$page" ;;
    esac
  fi
  printf '%s\n' "$url"
}

# Lavish's saved session record, read from disk; see `ended` in the header.
command_ended() {
  local board real state
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  board=$(board_path)
  real=$(board_realpath "$board") || return 1
  state="${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}/state.json"
  [ -r "$state" ] || return 1
  jq -e --arg file "$real" '
    [.sessions | objects | .[] | objects | select(.file == $file) | .status]
    | length > 0 and all(.[]; . == "ended" or . == "user-ended")
  ' "$state" >/dev/null 2>&1
}

# Whether a failed build attempt failed because a binary was missing: exit 127,
# or its stderr names a command not found, a path bash could not execute, or
# the jq build requires.
missing_binary_failure() {  # <rc> <stderr-file>
  [ "$1" -ne 127 ] || return 0
  grep -Eq ': command not found$|bad interpreter: No such file or directory|^.*: line [0-9]+: [^:]+: No such file or directory$|^fm-bearings-board: jq is required$' "$2" 2>/dev/null
}

# A BUILD SURVIVES A BINARY THAT BRIEFLY VANISHES. A profile switch can take a
# binary such as jq off PATH for a fraction of a second. build runs as a child
# attempt; when that attempt fails because a binary was missing
# (missing_binary_failure), it waits about a second and runs one more attempt,
# whose result is final. Any other failure is final at once. Each attempt's
# stderr reaches the caller, plus one line saying the build is retrying.
# bin/fm-board-refresh.sh rebuilds through build, so it gets the same retry.
build_retrying_once() {  # <build args...>
  local err rc=0
  if ! err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-bearings-board.err.XXXXXX" 2>/dev/null); then
    command_build "$@"
    return
  fi
  FM_BEARINGS_BOARD_BUILD_ATTEMPT=1 "${BASH_SOURCE[0]}" build "$@" 2>"$err" || rc=$?
  [ ! -s "$err" ] || printf '%s\n' "$(<"$err")" >&2
  if [ "$rc" -ne 0 ] && missing_binary_failure "$rc" "$err"; then
    rm -f -- "$err"
    printf 'fm-bearings-board: a binary was missing during the build; retrying once\n' >&2
    sleep 1 2>/dev/null || :
    rc=0
    FM_BEARINGS_BOARD_BUILD_ATTEMPT=1 "${BASH_SOURCE[0]}" build "$@" || rc=$?
    return "$rc"
  fi
  rm -f -- "$err"
  return "$rc"
}

case "${1-}" in
  build)
    shift
    if [ "${FM_BEARINGS_BOARD_BUILD_ATTEMPT:-}" = 1 ]; then unset FM_BEARINGS_BOARD_BUILD_ATTEMPT; command_build "$@"
    else build_retrying_once "$@"; fi ;;
  path) board_path ;;
  url) shift; command_url "$@" ;;
  ended) shift; command_ended "$@" ;;
  broken-verdicts) broken_verdicts ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
