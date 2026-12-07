#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - row badges, the stat strip, the empty state - never on the
# template's source text.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# The board build reads the live state of each PR/MR a card links; keep it
# off the network.
export FM_BEARINGS_BOARD_PR_CHECK=0

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits, and records that
  # session in this home's own store. The listener resolves its server from that
  # store; the machine-wide default has no session for this board.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    # Other sessions a test says the server shows, one listing row per line.
    [ ! -s "$FM_HOME/lavish-sessions" ] || cat "$FM_HOME/lavish-sessions"
    ;;
  poll)
    # The build's listening sample can land before this process resolves a
    # session. Recording entry makes that gap observable: a claim that dies
    # without reaching poll is not a listener.
    printf 'entered\n' > "$FM_HOME/stub-poll"
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# The build treats a claimed runner as listening before that runner resolves a
# Lavish session. Wait until the stub poll is entered or the source is no longer
# live, and require both: a claim that dies in the gap is the flake.
require_listener_reached_poll() {  # <home>
  local home=$1 i=0 owner=''
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    owner=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      LAVISH_AXI_STATE_DIR="$home/lavish-state" \
      "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
      | awk 'NR > 1 { print $3; exit }')
    if [ -s "$home/stub-poll" ] && [ "$owner" = live ]; then
      return 0
    fi
    case "$owner" in
      none|orphaned)
        if [ -s "$home/stub-poll" ]; then
          fail "the board listener reached the Lavish poll and then exited (owner: $owner)"
        fi
        fail "the board listener exited before it reached the Lavish poll (owner: $owner)"
        ;;
    esac
    sleep 0.05
  done
  fail "the board listener did not reach the Lavish poll (owner: ${owner:-none})"
}

# Build the board from <underway-json> plus <charted-json> and return what the
# renderer produced.
render_board() {  # <home> <underway-json> <charted-json> [charted_more] [charted_warning_more] [calls-json]
  local home=$1 underway=$2 charted=$3 more=${4:-0} warning_more=${5:-0} data="$1/payload.json"
  jq -n --argjson underway "$underway" --argjson charted "$charted" \
    --argjson more "$more" --argjson warning_more "$warning_more" --argjson calls "${6:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:$calls, underway:$underway, landed:[],
    charted:$charted, charted_more:$more, charted_warning_more:$warning_more}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build the board from <charted-json> alone and return what the renderer produced.
render() {  # <home> <charted-json> [charted_more] [charted_warning_more]
  render_board "$1" '[]' "$2" "${3:-0}" "${4:-0}"
}

test_full_snapshot_question_reaches_the_rendered_decision() {
  local home a b reason snapshot calls out
  home=$(make_home full-decision-question)
  a='A: retain the existing workflow through the complete staged verification and preserve all current integrations until each dependency has reported its result.'
  b='B: defer the independent migration until the remaining review has finished, keeping the full fallback route and the final café / 東京 approval.'
  reason="Which route should proceed? $a $b"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] scope-call - Choose rollout scope (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)

## Done
EOF
  snapshot=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "the decision snapshot failed"
  # Composition consumes the complete recorded question directly. Options are
  # authored explicitly here, never inferred by parsing the stored prose.
  calls=$(printf '%s' "$snapshot" | jq '[.decisions_open[] | {
    key:.key,type:"decision",repo:"sample",title:"Rollout scope",decide:.question,
    options:[{value:"a",label:"Retain the workflow"},{value:"b",label:"Defer the migration"}], recommend_value:"a", no_link:true}]')
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls")
  printf '%s' "$out" | jq -e --arg question "Choose rollout scope: $reason" --arg a "$a" --arg b "$b" '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains($question) and contains($a) and contains($b))
  ' >/dev/null || fail "the rendered call lost its full question or final option: $out"
  pass "the complete snapshot question and options reach rendered decision text"
}

test_full_snapshot_question_reaches_the_rendered_decision

# Build a board with the given Captain's Call keys and run it under the drafts
# harness against a storage file shared across builds.
build_call_board() {  # <home> <keys-json> [charted-json] [underway-json]
  local home=$1 data="$1/payload.json"
  jq -n --argjson keys "$2" --argjson charted "${3:-[]}" --argjson underway "${4:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, underway:$underway, landed:[], charted:$charted, charted_more:0, charted_warning_more:0,
    captains_call:[$keys[] | {key:., type:"decision", title:("Card " + .), repo:"r",
      about:"a", decide:"Pick one?", allow_freeform:true, no_link:true,
      options:[{value:"a",label:"A"},{value:"b",label:"B"}], recommend_value:"a"}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
}

test_a_rebuild_keeps_in_progress_answers_and_drops_only_departed_cards() {
  local home out
  home=$(make_home drafts)
  build_call_board "$home" '["k1","k2"]'
  node "$ROOT/tests/assets/board-drafts-harness.mjs" "$home/.lavish/bearings-board.html" "$home/storage.json" type >/dev/null \
    || fail "the first board could not be filled in"
  build_call_board "$home" '["k1","k3"]'
  out=$(node "$ROOT/tests/assets/board-drafts-harness.mjs" "$home/.lavish/bearings-board.html" "$home/storage.json") \
    || fail "the rebuilt board could not be rendered"
  printf '%s' "$out" | jq -e '
    (.cards | map(.key)) == ["k1","k3"]
      and .cards[0].selection == "a" and .cards[0].note == "typed k1"
      and .cards[1].selection == "" and .cards[1].note == ""
      and ((.storage["fm-bearings-board.drafts.v1"] | fromjson | keys) == ["k1"])
  ' >/dev/null || fail "a rebuild lost or kept the wrong in-progress input: $out"
  pass "a rebuild keeps in-progress answers for surviving cards and drops departed ones"
}

# Run the built board under the browser harness: <home> <actions> [env...].
run_board() {  # <home> <actions>
  node "$ROOT/tests/assets/board-drafts-harness.mjs" "$1/.lavish/bearings-board.html" "$1/storage.json" "$2" \
    || fail "the board could not be exercised with: $2"
}

# Write the next payload (the current one through a jq filter) and print a
# command that rebuilds the board from it, for the harness's run action.
rebuild_command() {  # <home> <jq-filter>
  local home=$1
  jq "$2" "$home/payload.json" > "$home/next.json" || fail "the next payload could not be written"
  printf 'PATH=%q FM_HOME=%q FM_STATE_OVERRIDE=%q FM_DATA_OVERRIDE=%q FM_PROCEVENT_CLAIM_ROOT=%q LAVISH_AXI_STATE_DIR=%q %q build %q >/dev/null' \
    "$home/fakebin:$PATH" "$home" "$home/state" "$home/data" "$home/procevent-claims" \
    "$home/lavish-state" "$BOARD" "$home/next.json"
}

page_identity() {  # <home>
  local page="$1/.lavish/bearings-board.html"
  printf '%s %s' "$(stat -c %i "$page" 2>/dev/null || stat -f %i "$page")" "$(cksum < "$page")"
}

test_a_refresh_patches_changed_cards_without_reloading_or_touching_typed_text() {
  local home out before run
  home=$(make_home live-patch)
  build_call_board "$home" '["k1","k2","k3"]'
  before=$(page_identity "$home")
  run=$(rebuild_command "$home" '.captains_call |= (map(select(.key != "k3"))
    | map(if .key == "k2" then .title = "Card k2 reworded" else . end)
    + [.[0] | .key = "k4" | .title = "Card k4"] + [.[0] | .key = "k5" | .title = "Card k5"])')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,type:k1,focus:k1,run,poll")
  printf '%s' "$out" | jq -e '
    (.cards | map(.key)) == ["k1","k2","k4","k5"]
      and .cards[0].selection == "a" and .cards[0].note == "typed k1"
      and .cards[0].hidden == false
      and .cards[1].title == "Card k2 reworded" and .cards[2].title == "Card k4"
      and .cards[1].hidden and .cards[2].hidden
      and .order.list == ["k1","k2","k4","k5"] and .order.deckShown
      and .sub == "4 items wait on you, captain"
      and .reloads == [] and .polls == 1
  ' >/dev/null || fail "a refresh disturbed the open card or reloaded the page: $out"
  [ "$(page_identity "$home")" = "$before" ] \
    || fail "the rebuild rewrote the page file, which makes Lavish reload the open page"
  pass "a refresh patches only the changed cards and keeps typed text, the open card and the page"
}

test_a_refresh_leaves_a_card_alone_while_it_is_being_edited() {
  local home out run
  home=$(make_home live-busy)
  build_call_board "$home" '["k1","k2"]'
  run=$(rebuild_command "$home" '.captains_call |= map(.title += " reworded")')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,type:k1,focus:k2,run,poll")
  printf '%s' "$out" | jq -e '
    .cards[0].title == "Card k1" and .cards[0].note == "typed k1"
      and .cards[1].title == "Card k2" and .reloads == []
  ' >/dev/null || fail "a refresh replaced a card that was being edited: $out"
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,focus:k2,run,poll,blur,poll")
  printf '%s' "$out" | jq -e '
    .cards[0].title == "Card k1 reworded" and .cards[1].title == "Card k2 reworded"
      and .reloads == []
  ' >/dev/null || fail "a card left alone while focused never caught up once focus left: $out"
  pass "a refresh leaves a card alone while it is being edited and updates it once it is not"
}

# A decision that leaves the payload no longer waits on the captain, so the
# open page drops its card even while the captain is still in it: an answer
# sent and waiting in the queue, focus inside it, or typed text.
test_a_departed_card_leaves_the_board_even_while_it_is_busy() {
  local home out run actions
  for actions in "go,type:k1,submit:k1,focus:k1,run,poll" "go,type:k1,focus:k1,run,poll" "go,type:k1,blur,run,poll"; do
    home=$(make_home "live-departed-$(printf '%s' "$actions" | cksum | cut -d' ' -f1)")
    build_call_board "$home" '["k1","k2"]'
    run=$(rebuild_command "$home" '.captains_call |= map(select(.key != "k1"))')
    out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "$actions")
    printf '%s' "$out" | jq -e '
      (.cards | map(.key)) == ["k2"] and .order.list == ["k2"]
        and (.sub | startswith("1 item "))
        and .reloads == [] and .polls == 1
    ' >/dev/null || fail "a departed card stayed on the board after $actions: $out"
  done
  pass "a departed card leaves the board even while it is queued, focused or filled in"
}

# A refresh that leaves no decisions must not keep the last deck's counter:
# the old "card N of M · K answered" stays on screen otherwise.
test_a_refresh_to_no_decisions_clears_the_stack_counter() {
  local home out run
  home=$(make_home live-emptied)
  build_call_board "$home" '["k1","k2","k3"]'
  run=$(rebuild_command "$home" '.captains_call = []')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,type:k1,submit:k1,run,poll")
  printf '%s' "$out" | jq -e '
    .cards == [] and .stack.navHidden
      and (.stack.count | test("card|answered") | not)
      and .reloads == [] and .polls == 1
  ' >/dev/null || fail "a refresh to no decisions kept a stale counter or reloaded: $out"
  pass "a refresh that leaves no decisions shows no stale card counter or answered count"
}

# An open board whose data has not changed does no work: each poll reads only
# the stamp file, never the data, and builds nothing. A rebuild that changes
# only the build time reads the data once and updates only the provenance
# line; a real change still rebuilds its card.
test_an_unchanged_board_reads_only_its_stamp_and_builds_nothing() {
  local home out run
  home=$(make_home idle-unchanged)
  build_call_board "$home" '["k1","k2"]'
  out=$(NO_STORAGE=1 run_board "$home" "go,type:k1,mark,poll,poll,poll")
  printf '%s' "$out" | jq -e '
    .loads == {data: 0, stamp: 3} and .built == 0 and .reloads == [] and .polls == 1
      and .cards[0].note == "typed k1" and (.provenance | endswith("2026-08-26T00:00Z"))
  ' >/dev/null || fail "an unchanged board read its data or built elements on a poll: $out"
  run=$(rebuild_command "$home" '.generated = "2026-08-26T00:01Z"')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,type:k1,mark,run,poll,poll")
  printf '%s' "$out" | jq -e '
    .loads == {data: 1, stamp: 2} and .built == 0 and .reloads == []
      and .cards[0].note == "typed k1" and (.provenance | endswith("2026-08-26T00:01Z"))
  ' >/dev/null || fail "a rebuild that changed only the build time re-rendered the board: $out"
  run=$(rebuild_command "$home" '.captains_call |= map(if .key == "k2" then .title = "Card k2 reworded" else . end)')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,mark,run,poll")
  printf '%s' "$out" | jq -e '
    .loads == {data: 1, stamp: 1} and .built > 0 and .cards[1].title == "Card k2 reworded"
  ' >/dev/null || fail "a real change was not rendered after the stamp moved: $out"
  pass "an unchanged board polls only its stamp and builds nothing; a build-time-only change updates only the provenance"
}

# A hidden tab runs no poll timer and reads nothing; showing it again reads the
# stamp at once, picks up what changed meanwhile, and restarts the timer.
test_a_hidden_board_stops_polling_and_catches_up_when_shown() {
  local home out run
  home=$(make_home idle-hidden)
  build_call_board "$home" '["k1","k2"]'
  run=$(rebuild_command "$home" '.captains_call |= map(if .key == "k2" then .title = "Card k2 reworded" else . end)')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,hide,run,poll,poll")
  printf '%s' "$out" | jq -e '
    .polls == 0 and .loads == {data: 0, stamp: 0} and .cards[1].title == "Card k2"
  ' >/dev/null || fail "a hidden board kept polling: $out"
  home=$(make_home idle-shown)
  build_call_board "$home" '["k1","k2"]'
  run=$(rebuild_command "$home" '.captains_call |= map(if .key == "k2" then .title = "Card k2 reworded" else . end)')
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "go,hide,run,poll,show")
  printf '%s' "$out" | jq -e '
    .polls == 1 and .loads == {data: 1, stamp: 1} and .cards[1].title == "Card k2 reworded"
      and .reloads == []
  ' >/dev/null || fail "a board shown again did not catch up at once and resume polling: $out"
  pass "a hidden board runs no poll and catches up the moment it is shown again"
}

test_a_refresh_patches_changed_cards_without_reloading_or_touching_typed_text
test_a_refresh_leaves_a_card_alone_while_it_is_being_edited
test_a_refresh_to_no_decisions_clears_the_stack_counter
test_a_departed_card_leaves_the_board_even_while_it_is_busy
test_an_unchanged_board_reads_only_its_stamp_and_builds_nothing
test_a_hidden_board_stops_polling_and_catches_up_when_shown

test_every_card_type_renders_its_links() {
  local home data out
  home=$(make_home card-links)
  data="$home/payload.json"
  jq -n '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, underway:[], landed:[], charted:[], charted_more:0, charted_warning_more:0,
    captains_call:[
      {key:"held-decision", type:"decision", title:"A held decision", question:"Take the held option?", repo:"r", about:"a",
       options:[], allow_freeform:true, free_text:true, pr_url:"https://example.test/o/r/pull/7",
       links:[{url:"https://example.test/o/r/issues/3", label:"Issue"}]},
      {key:"merge.some-task", type:"merge", title:"A merge", repo:"r", risk:"low",
       options:[{value:"merge",label:"Merge now"}], pr_url:"https://example.test/o/r/pull/9"},
      {key:"unheld-credential", type:"credential", title:"A credential", question:"Is the console login renewed?", repo:"r",
       options:[{value:"done",label:"Done"}],
       links:[{url:"https://example.test/console"},
              {url:"https://example.test/mr/3", label:"Merge request"}]}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") \
    || fail "the built board could not be rendered"
  printf '%s' "$out" | jq -e '
    (.call | map({key, hrefs: [.links[].href]}) | sort_by(.key)) == [
      {key:"held-decision", hrefs:["https://example.test/o/r/pull/7",
        "https://example.test/o/r/issues/3"]},
      {key:"merge.some-task", hrefs:["https://example.test/o/r/pull/9"]},
      {key:"unheld-credential", hrefs:["https://example.test/console","https://example.test/mr/3"]}]
    and (.call[] | select(.key == "held-decision") | .links[1].text) == "Issue - https://example.test/o/r/issues/3"
    and (.call[] | select(.key == "unheld-credential") | .links[1].text) == "Merge request - https://example.test/mr/3"
  ' >/dev/null || fail "a card type did not render its links: $out"
  pass "decision, merge, and credential cards each render their PR and extra links"
}

# Lavish annotate mode is on by default and lets native controls act, but it
# turns a click on a plain <a href> into an annotation note. Every card link must
# carry data-lavish-action so a click opens it while annotate mode stays on.
test_every_card_link_opens_in_annotate_mode() {
  local home data out
  home=$(make_home link-actions)
  data="$home/payload.json"
  jq -n '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, underway:[], landed:[], charted:[], charted_more:0, charted_warning_more:0,
    captains_call:[
      {key:"held-decision", type:"decision", title:"A held decision", question:"Take the held option?", repo:"r", about:"a",
       options:[], allow_freeform:true, free_text:true, pr_url:"https://example.test/o/r/pull/7",
       links:[{url:"https://example.test/console", label:"Console"}]}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") \
    || fail "the built board could not be rendered"
  printf '%s' "$out" | jq -e '
    ([.call[].links[]] | length) == 2 and all(.call[].links[]; .action == true)
  ' >/dev/null || fail "a card link would open an annotation note instead of the link: $out"
  pass "every card link carries data-lavish-action so it opens in annotate mode"
}

# Register <id> as a live board page whose file is served from the home's page
# folder, and print that file's real path.
register_page() {  # <home> <id> <title> [replaced-session-id...]
  local home=$1 dir="$1/.lavish/pages/$2" id=$2 title=$3
  shift 3
  mkdir -p "$dir" "$home/state/pages/$id"
  printf '<p>%s</p>\n' "$title" > "$dir/page.html"
  jq -n --arg id "$id" --arg title "$title" '{id:$id,title:$title,opened:"2026-08-26T00:00:00Z",state:"live",
    replaces:$ARGS.positional}' --args "$@" \
    > "$home/state/pages/$id/page.json"
  printf '%s/page.html\n' "$(cd "$dir" && pwd -P)"
}

# Build a board whose one card carries the links <links-jq> builds, then render it.
render_card_links() {  # <home> <links-jq> [options-jq]
  local home=$1 data="$1/payload.json" links options
  links=$(jq -n -c "$2") || fail "the card links could not be built"
  options=$(jq -n -c "${3:-[]}") || fail "the card options could not be built"
  jq -n --argjson links "$links" --argjson options "$options" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, underway:[], landed:[], charted:[], charted_more:0, charted_warning_more:0,
    captains_call:[{key:"mr-872", type:"decision", title:"MR 872", question:"Approve MR 872?", repo:"r", about:"a",
      options:$options, allow_freeform:true, free_text:(($options | length) == 0), pr_url:"https://example.test/o/r/merge_requests/872",
      links:$links} + (if ($options | length) > 1 then {recommend_value: $options[0].value} else {} end)]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# A Lavish page link on a card opens that page inside the board when the page is
# registered there, whether the page is served from the board's page folder or
# still runs from its own standalone folder, and never links out to Lavish.
test_a_registered_page_link_opens_in_the_board() {
  local home understand review standalone out
  home=$(make_home page-links)
  understand=$(register_page "$home" understand-mr-872 "Understand MR 872")
  review=$(register_page "$home" mr-review-mr-872 "Review MR 872")
  standalone="$home/scratch/understand-mr-872/page.html"
  mkdir -p "$(dirname "$standalone")" && : > "$standalone"
  {
    printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$understand"
    printf '  %s,user-ended,"http://127.0.0.1:4387/session/bbbb2222",0,none\n' "$review"
    printf '  %s,open,"http://127.0.0.1:4387/session/cccc3333",0,agent-listener\n' "$standalone"
  } > "$home/lavish-sessions"
  out=$(render_card_links "$home" '[
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"},
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/bbbb2222", label:"Review page"},
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/cccc3333", label:"Old understand page"},
    {page:"mr-review-mr-872", label:"Review again"}]')
  printf '%s' "$out" | jq -e '
    .error == "" and (.call | length) == 1
      and (.call[0].links | map(.href)) == ["https://example.test/o/r/merge_requests/872"]
      and .call[0].pages == [
        {page:"understand-mr-872", text:"Understand page"},
        {page:"mr-review-mr-872", text:"Review page"}]
      and .call[0].notes == []
  ' >/dev/null || fail "a registered page link did not become an in-place page button: $out"
  ! grep -q '4387' "$home/.lavish/bearings-board.data.js" \
    || fail "the board data still carries a Lavish session url"
  pass "a card link to a registered page opens that page in the board, never a Lavish url"
}

# A deep link opens one registered page in place. Lavish frames the board at
# the session address and keeps its query, so ?page=<id> reaches the board as
# the referrer; #page=<id> on the board's own address works the same way. An id
# the board does not have leaves the board on its home view.
test_a_deep_link_opens_its_page_in_the_board() {
  local home board session out
  home=$(make_home page-deep-link)
  register_page "$home" understand-mr-944 "Understand MR 944" >/dev/null
  register_page "$home" mr-review-mr944 "Review MR 944" >/dev/null
  render_card_links "$home" '[]' >/dev/null
  board="$home/.lavish/bearings-board.html"
  session="http://127.0.0.1:4387/session/0123456789abcdef"
  out=$(node "$HARNESS" "$board") || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '.error == "" and .page.title == ""' >/dev/null \
    || fail "the board opened a page with no deep link: $out"
  out=$(BOARD_REFERRER="$session?page=mr-review-mr944" node "$HARNESS" "$board") \
    || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '.error == "" and .page.shown and .page.title == "Review MR 944"' >/dev/null \
    || fail "a ?page= deep link did not open its page in the board: $out"
  out=$(BOARD_HASH="#page=understand-mr-944" node "$HARNESS" "$board") \
    || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '.error == "" and .page.shown and .page.title == "Understand MR 944"' >/dev/null \
    || fail "a #page= deep link did not open its page in the board: $out"
  out=$(BOARD_REFERRER="$session?page=not-on-board" node "$HARNESS" "$board") \
    || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '.error == "" and .page.title == ""' >/dev/null \
    || fail "a deep link to a page the board does not have opened something: $out"
  pass "a deep link to a registered page opens it in the board, and an unknown id does nothing"
}

# A Lavish page link whose page the board does not have says so in plain words.
test_an_unregistered_page_link_says_it_is_not_in_the_board() {
  local home out
  home=$(make_home page-notes)
  printf '  %s,open,"http://127.0.0.1:4387/session/dddd4444",0\n' "$home/elsewhere/understand-other/page.html" \
    > "$home/lavish-sessions"
  # Open the board first, so the server lists the board's own session.
  render_card_links "$home" '[]' >/dev/null
  out=$(render_card_links "$home" '[
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/dddd4444", label:"Understand page"},
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/eeee5555", label:"Review page"},
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/0123456789abcdef", label:"Board"},
    {page:"understand-gone"}]')
  printf '%s' "$out" | jq -e '
    .error == "" and .call[0].pages == []
      and (.call[0].links | map(.href)) == ["https://example.test/o/r/merge_requests/872"]
      and .call[0].notes == [
        "Understand page - not in the board yet",
        "Review page - not in the board yet",
        "Lavish page - not in the board yet"]
  ' >/dev/null || fail "an unregistered page link was not shown as a plain note: $out"
  ! grep -q '4387' "$home/.lavish/bearings-board.data.js" \
    || fail "the board data still carries a Lavish session url"
  pass "a card link to a page the board does not have says it is not in the board yet"
}

# A link to a standalone Lavish session that has since ended, so the server no
# longer lists it, still opens in the board when a registered page records that
# it replaces the session.
test_an_ended_session_link_opens_the_page_that_replaces_it() {
  local home out
  home=$(make_home page-replaces)
  register_page "$home" fos-round5 "Grilling round 5" 988b504d3271c0ea >/dev/null
  : > "$home/lavish-sessions"
  out=$(render_card_links "$home" '[
    {url:"http://dev-1.tailf848b0.ts.net:4387/session/988b504d3271c0ea", label:"Lavish page"}]')
  printf '%s' "$out" | jq -e '
    .error == "" and .call[0].pages == [{page:"fos-round5", text:"Lavish page"}]
      and .call[0].notes == []
  ' >/dev/null || fail "an ended session link did not open the page that replaces it: $out"
  ! grep -q 'replaces' "$home/.lavish/bearings-board.data.js" \
    || fail "the board data carries the page registry replaces list"
  pass "a link to an ended session opens the registered page that replaces it"
}

# A card offers every one of the decision's own options in full, and the
# reconcile choice the build adds renders apart from them, after them.
test_reconcile_renders_apart_from_the_full_options() {
  local home out long options
  home=$(make_home card-options)
  long="Take the third route, which keeps the published contract unchanged and moves the fix into the aegis client, where every caller already reads the new field"
  options=$(jq -nc --arg long "$long" '[
    {value:"option-a", label:"Keep the current contract"},
    {value:"option-b", label:"Change the contract now"},
    {value:"option-c", label:$long}]')
  out=$(render_card_links "$home" '[]' "$options")
  printf '%s' "$out" | jq -e --arg long "$long" '
    .error == "" and (.call[0].options | map(.value)) == ["option-a","option-b","option-c","reconcile"]
      and (.call[0].options | map(.aside)) == [false,false,false,true]
      and .call[0].options[2].label == $long
  ' >/dev/null || fail "the card did not show its full options with reconcile apart: $out"
  pass "a card shows every option in full and reconcile in its own group after them"
}

# A worker's keyed decision card always has a labelled answer box, under the
# decision's own options and above the reconcile choice, so the captain can
# answer the worker in words. The first card comes from the BCR grill worker's
# real line through the payload generator; the second is a worker decision
# answered on a page, which carries no choices and no free-text flag.
test_a_worker_decision_card_always_has_an_answer_box_above_reconcile() {
  local home snap p calls out line
  home=$(make_home worker-answer-box)
  line='needs-decision [key=grill-bcr-r1] [at=1794917099]: Q1 what does BCR ship on 10 Dec? rec A = dry-run beta, no writes anywhere, on in prod behind Beta (~6 tickets: flag+upload/parse [APP-5860 rewritten, dummy page dropped], match+notice dry run, outcome CSV, money rows, policy prompt, link prompt); B = A + Confirm in dev/stg (one-way doors, stretch); C = skeleton only. Facts: APP-5860 not built, all 12 Submitted/untagged, no release::2026-12-10 tag, prototype predates spec by 1 day. Assumed A1-A9 from priors. Full round: /home/rob/repos/firstmate/data/bcr-dec10-grill/round-1.md'
  snap="$home/snapshot.json"
  jq -n --arg r "${line#*: }" '{schema:"fm-bearings.v1", home:"/fixture/home", generated:"2026-11-06T07:34:00Z",
    prs:"unchecked", in_flight:[], charted:[], landed:[],
    decisions_open:[{id:"bcr-dec10-grill", key:"status.bcr-dec10-grill.grill-bcr-r1", verb:"needs-decision", source:"status",
      task:"bcr-dec10-grill", decision_key:"grill-bcr-r1", owner:"(main)", title:"bcr-dec10-grill", reason_full:$r}]}' > "$snap"
  p=$(FM_HOME="$home" "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot "$snap") || fail "the payload generator failed"
  calls=$(jq -c '.captains_call + [{key:"status.pruner.tiers", type:"decision", title:"pruner: grilling round ready", repo:null,
    question:"Which test tiers run?", options:[], allow_freeform:false, from_status:true,
    links:[{url:"https://example.test/o/r/issues/12", label:"Issue 12"}]}]' <<<"$p") || fail "the cards could not be built"
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls" 2>"$home/build.err")
  ! grep -q 'undecided-card' "$home/build.err" || fail "the build flagged a worker decision card: $(cat "$home/build.err")"
  printf '%s' "$out" | jq -e '
    (.call[] | select(.key == "status.bcr-dec10-grill.grill-bcr-r1")) as $c
    | .error == ""
      and ($c.options | map(.value)) == ["a","b","c","reconcile"]
      and ($c.options | map(.aside)) == [false,false,false,true]
      and $c.answer_box.tag == "textarea" and $c.answer_box.name == "note"
      and $c.answer_box.label == "Or answer in your own words" and $c.answer_box.before_aside
  ' >/dev/null || fail "the grill card did not show its A, B and C buttons with an answer box above reconcile: $out"
  printf '%s' "$out" | jq -e '
    (.call[] | select(.key == "status.pruner.tiers")) as $c
    | $c.answer_box.tag == "textarea" and $c.answer_box.label == "Your answer" and $c.answer_box.before_aside
  ' >/dev/null || fail "a worker decision card without a free-text flag had no answer box: $out"
  pass "a worker decision card always has an answer box under its options and above reconcile"
}

# A worker's keyed decision that numbers its options "(1, recommended) ...;
# (2) ...; (3) ..." after "Options:" renders a button per option and the
# recommendation, as the lettered form does. The card comes from a ralph
# worker's real line through the payload generator.
test_a_numbered_option_card_renders_its_buttons() {
  local home snap p out line
  home=$(make_home numbered-options)
  line='needs-decision [at=1794925270] [key=app-5750-mr883-undraft]: Should Draft MR https://gitlab.descartesunderwriting.com/descartes-underwriting/app/aegis/-/merge_requests/883 (APP-5750, test-only fix so test_concurrent_requests_no_cross_contamination can fail; head 98c2eee5, pipeline 544413 green, 0 unresolved threads, not behind main, no approvals) be marked ready for another human reviewer? Options: (1, recommended) you read the one-file diff, then I mark it ready - every ralph round is clean (review clean, QA 6/6 pass, break clean with all binder mutants killed), so only your look is left before it goes to a reviewer; (2) mark it ready now without your read; (3) keep it Draft and say what to change.'
  snap="$home/snapshot.json"
  jq -n --arg r "${line#*]: }" '{schema:"fm-bearings.v1", home:"/fixture/home", generated:"2026-11-06T07:34:00Z",
    prs:"unchecked", in_flight:[], charted:[], landed:[],
    decisions_open:[{id:"app-5750-ralph", key:"status.app-5750-ralph.app-5750-mr883-undraft", verb:"needs-decision", source:"status",
      task:"app-5750-ralph", decision_key:"app-5750-mr883-undraft", owner:"(main)", title:"app-5750-ralph", reason_full:$r}]}' > "$snap"
  # The line links a real MR; the live forge check is off so its later merge
  # does not drop the card.
  p=$(FM_HOME="$home" FM_BEARINGS_BOARD_PR_CHECK=0 "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot "$snap") || fail "the payload generator failed"
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -c .captains_call <<<"$p")" 2>"$home/build.err")
  ! grep -q 'undecided-card' "$home/build.err" || fail "the build flagged the numbered option card: $(cat "$home/build.err")"
  printf '%s' "$out" | jq -e '
    (.call[] | select(.key == "status.app-5750-ralph.app-5750-mr883-undraft")) as $c
    | .error == ""
      and ($c.options | map(.value)) == ["option-1","option-2","option-3","reconcile"]
      and ($c.options | map(.aside)) == [false,false,false,true]
      and $c.answer_box.before_aside
  ' >/dev/null || fail "the numbered option card did not show its 1, 2 and 3 buttons: $out"
  pass "a numbered (1, recommended) option card renders its buttons"
}

# A worker decision whose reason marks an option "(a, recommended)" renders that
# option with the recommendation pill and no other option with it, whether its
# later marks follow a full stop or run inline after words. The cards come from
# real lines: the aegis-879 review, the runner FUSE apply, and the ForgeArm
# design hold.
test_an_a_recommended_option_renders_as_the_recommendation() {
  local home snap p out mr fuse arm
  home=$(make_home a-recommended)
  mr='Review of https://gitlab.descartesunderwriting.com/descartes-underwriting/app/aegis/-/merge_requests/879 is done and nothing is posted (verdict: request changes, small; low danger, seed-only, prod never mounts the seed router; one blocker: the default 10-claim seed shows 8 of 16 status pairs, and the description claims code for claims 2-4 that the branch lacks). Which held comments do you want posted, numbered in data/aegis-879-review/report.md? (a, recommended) Post 1, 2, 3, 4, 6 with request changes (b) Post 1-4 and 6-10 (adds the test gaps) (c) Post all 12 (d) Post none. Firstmate: the inventory is this one call, please register it and attest completion.'
  fuse='May the two FUSE cluster changes be applied live now, before the FUSE PR opens? (a, recommended) the worker plans again and applies only if the plans are unchanged: infra/shared = 1 in-place change, adding node-pool label clusterautoscaler-nodetemplate-resources.squat.ai/fuse=10 with no node-pool replacement; infra/cluster = 1 add, the FUSE device-plugin DaemonSet (about 50m CPU and 20Mi). After that it opens the PR, and that PR'"'"'s FUSE job, started with the pool at zero, is the scale-from-zero check. (b) open the PR first and apply later: its FUSE job cannot be scheduled and blocks all cluster dispatch for up to 1 h. (c) apply only the DaemonSet now and hold the node label: FUSE jobs then run only while another job keeps a node up. No new spend in any option. Branch: https://forgejo.clarob.uk/rob/runner-image/src/branch/fm/runner-fuse-ship (via-helper)'
  arm='captain hold cd-forge-arm-lab: Which ForgeArm acceptance design should we build first? (a, recommended) a test that starts a throwaway Forgejo, runs the real arm on new, existing and already-armed repo shapes, and compares the result with a reviewed golden per shape, plus cheap static checks of the seeded files against the pipeline they call; about 60 s, so you review a diff instead of re-running the arm. (b) the static checks alone now, then decide after measuring what they miss. (c) shapes and goldens on today'"'"'s fake forge only, with no new infrastructure. (d) the full stack with a runner, on main only, with the highest upkeep. https://forgejo.clarob.uk/rob/continuous-delivery/issues/932'
  snap="$home/snapshot.json"
  jq -n --arg mr "$mr" --arg fuse "$fuse" --arg arm "$arm" '{schema:"fm-bearings.v1", home:"/fixture/home", generated:"2026-11-19T07:34:00Z",
    prs:"unchecked", in_flight:[], charted:[], landed:[],
    decisions_open:[
      {id:"aegis-879-review", key:"status.aegis-879-review.mr879-comments", verb:"needs-decision", source:"status",
       task:"aegis-879-review", decision_key:"mr879-comments", owner:"(main)", reason_full:$mr},
      {id:"runner-fuse", key:"status.runner-fuse.runner-fuse-apply", verb:"needs-decision", source:"status",
       task:"runner-fuse", decision_key:"runner-fuse-apply", owner:"(main)", reason_full:$fuse},
      {id:"cd-forge-arm", key:"status.cd-forge-arm.captain-hold-cd-forge-arm-lab-1", verb:"needs-decision", source:"status",
       task:"cd-forge-arm", decision_key:"captain-hold-cd-forge-arm-lab-1", owner:"(main)", reason_full:$arm}]}' > "$snap"
  # The lines link a real MR and issue; the live forge check is off so their
  # later state does not drop the cards.
  p=$(FM_HOME="$home" FM_BEARINGS_BOARD_PR_CHECK=0 "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot "$snap") || fail "the payload generator failed"
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -c .captains_call <<<"$p")" 2>"$home/build.err")
  ! grep -q 'undecided-card' "$home/build.err" || fail "the build flagged an (a, recommended) card: $(cat "$home/build.err")"
  printf '%s' "$out" | jq -e '
    def card($k): .call[] | select(.key == $k);
    def recs($k): [card($k).options[] | select(.rec) | .value];
    .error == ""
      and recs("status.aegis-879-review.mr879-comments") == ["a"]
      and recs("status.runner-fuse.runner-fuse-apply") == ["a"]
      and recs("status.cd-forge-arm.captain-hold-cd-forge-arm-lab-1") == ["a"]
      and ([card("status.aegis-879-review.mr879-comments").options[] | select(.aside | not) | .label]
           == ["Post 1, 2, 3, 4, 6 with request changes", "Post 1-4 and 6-10 (adds the test gaps)", "Post all 12", "Post none"])
  ' >/dev/null || fail "an (a, recommended) option did not render as the recommendation: $out"
  pass "an (a, recommended) option renders as the card recommendation"
}

# Clicking a card's page button shows that page inside the board's own tab.
test_a_card_page_button_shows_the_page_in_place() {
  local home page out
  home=$(make_home page-click)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  out=$(run_board "$home" "go,page:mr-872")
  printf '%s' "$out" | jq -e '
    .pageView.shown and .pageView.title == "Understand MR 872" and .opens == []
  ' >/dev/null || fail "the page button did not show the page inside the board: $out"
  pass "a card page button shows its page in place inside the board"
}

# A markdown-only page (page.md, no page.html) opens in place on its page.md.
test_a_markdown_only_page_shows_its_page_md_in_place() {
  local home page out
  home=$(make_home page-md)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  rm -f -- "$page"
  printf '# Understand MR 872\n' > "${page%/page.html}/page.md"
  render_card_links "$home" '[{page:"understand-mr-872", label:"Understand page"}]' >/dev/null
  out=$(run_board "$home" "go,page:mr-872,snap")
  printf '%s' "$out" | jq -e '
    .pageView.shown and .pageView.title == "Understand MR 872" and .opens == []
      and (.snaps[0] | length) == 1 and .snaps[0][0].src == "pages/understand-mr-872/page.md"
  ' >/dev/null || fail "the markdown-only page did not show its page.md in place: $out"
  pass "a markdown-only page shows its page.md in place inside the board"
}

# A page frame loads its page only while that page is shown: a page not in
# view runs nothing, not even its own poll, until the captain opens it, and
# leaving it drops it to a blank page that opening it again reloads.
test_a_page_frame_loads_only_while_its_page_is_shown() {
  local home out
  home=$(make_home page-lazy)
  register_page "$home" understand-mr-872 "Understand MR 872" >/dev/null
  register_page "$home" grill-live "Grill live" >/dev/null
  render_card_links "$home" '[{page:"understand-mr-872", label:"Understand page"}]' >/dev/null
  out=$(run_board "$home" "snap,go,page:mr-872,snap,max,snap,home,snap,go,page:mr-872,snap")
  printf '%s' "$out" | jq -e '
    (.snaps | length) == 5 and (.snaps | all(length == 2))
      and (.snaps[0] | all(.src == null))
      and ([.snaps[1][] | .src] | sort) == [null, "pages/understand-mr-872/page.html"]
      and .snaps[2] == .snaps[1]
      and ([.snaps[3][] | .src] | sort) == [null, "about:blank"]
      and ([.snaps[4][] | .src] | sort) == [null, "pages/understand-mr-872/page.html"]
      and ([.snaps[] | map(.serial)] | unique | length) == 1
      and .reloads == []
  ' >/dev/null || fail "a page frame loaded while its page was not shown, or did not load when opened: $out"
  pass "a page frame loads only while its page is shown"
}

# Full screen maximises the page in place: the same frame, never re-created,
# moved or re-pointed, and the same button, Esc on the board, or Esc pressed
# inside the page leaves it.
test_full_screen_keeps_the_same_page_frame() {
  local home page out leave
  home=$(make_home page-max)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  out=$(run_board "$home" "go,page:mr-872,snap,max,snap")
  printf '%s' "$out" | jq -e '
    .pageView.shown and .pageView.max and .pageView.maxPressed == "true"
      and .reloads == [] and .opens == [] and (.snaps | length) == 2
      and (.snaps[0] | length) == 1 and .snaps[0][0].hidden == false
      and .snaps[0][0].src == "pages/understand-mr-872/page.html"
      and .snaps[1] == .snaps[0]
  ' >/dev/null || fail "full screen did not keep the same page frame: $out"
  for leave in max esc pageesc; do
    out=$(run_board "$home" "go,page:mr-872,snap,max,$leave,snap")
    printf '%s' "$out" | jq -e '
      .pageView.shown and (.pageView.max | not) and .pageView.maxPressed == "false"
        and .reloads == [] and .snaps[1] == .snaps[0]
    ' >/dev/null || fail "$leave did not leave full screen with the same page frame: $out"
  done
  pass "full screen keeps the same page frame, and the button or Esc leaves it"
}

# Lavish's annotate mode lives in the board alone, so the board tells every
# in-place page whether it is on, passes a page's annotation to that page's
# agent with the element it names, and toggles the mode on a page's hotkey.
test_annotate_mode_reaches_in_place_pages_and_their_notes_reach_the_page_agent() {
  local home page out
  home=$(make_home page-annotate)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  out=$(run_board "$home" "frameload:understand-mr-872,annotate:on,go,page:mr-872,annotation:understand-mr-872,stranger,pagetoggle:understand-mr-872,annotate:off")
  printf '%s' "$out" | jq -e '
    .framePosts["understand-mr-872"] == [
      {type:"fm-board-page:annotate", enabled:false},
      {type:"fm-board-page:annotate", enabled:true},
      {type:"fm-board-page:annotate", enabled:false}]
  ' >/dev/null || fail "the in-place page was not told when annotate mode changed: $out"
  printf '%s' "$out" | jq -e '
    [.calls[] | select(.tag == "page")] == [{
      key:"", anchor:.calls[0].anchor, prompt:"unclear", tag:"page",
      text:"Understand MR 872: Why this change",
      data:{schema:"fm-board-page.v1", page:"understand-mr-872", tag:"annotation", text:"Why this change",
        data:{selector:"p#why", id:"why", tag:"p", text:"Why this change"}}}]
      and (.calls[0].anchor | startswith("#bb-page-frame-"))
  ' >/dev/null || fail "an annotation inside the page did not reach the page agent with its element: $out"
  printf '%s' "$out" | jq -e '
    .keys == [{type:"keydown", key:"i", ctrlKey:true, metaKey:false}]
  ' >/dev/null || fail "the hotkey pressed inside the page did not toggle annotate mode: $out"
  pass "annotate mode reaches in-place pages and each page note reaches that page's agent"
}

# A decision answered on its Lavish page stays page-only when that page is in
# the board, and otherwise shows its question, why its choices are missing, and
# a free-text answer, so it is still answered from the board.
test_a_page_backed_decision_is_answered_on_the_board_when_its_page_is_not_there() {
  local home data understand out
  home=$(make_home off-board)
  data="$home/payload.json"
  understand=$(register_page "$home" grill-round "Grilling round")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$understand" > "$home/lavish-sessions"
  jq -n '
    def paged($key; $sid): {key:$key, type:"decision", title:("mate: " + $key), repo:null,
      options:[], allow_freeform:false, free_text:true,
      links:[{url:("http://dev-1.tailf848b0.ts.net:4387/session/" + $sid), label:"Lavish page"}],
      off_board:{question:("Which tiers for " + $key + "?"), about:"Fifteen questions.",
        allow_freeform:true, freeform_hint:"answer in your own words",
        malformed:"Its choices are on its Lavish page, which the board does not show; answer in your own words."}};
    {schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
     prs_live:false, underway:[], landed:[], charted:[], charted_more:0, charted_warning_more:0,
     captains_call:[paged("in-board"; "aaaa1111"), paged("off-board"; "eeee5555")]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "a payload with off-board fields did not build"
  require_listener_reached_poll "$home"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") || fail "the built board could not be rendered"
  printf '%s' "$out" | jq -e '
    .error == "" and (.call | length) == 2
      and .call[0].pages == [{page:"grill-round", text:"Lavish page"}]
      and (.captains_call[0] | (contains("Which tiers") or contains("options missing")) | not)
      and .call[1].notes == ["Lavish page - not in the board yet"]
      and (.captains_call[1] | contains("Which tiers for off-board?") and contains("options missing")
           and contains("which the board does not show"))
  ' >/dev/null || fail "a page-backed decision did not follow whether its page is in the board: $out"
  sed 's/^[^{]*//; s/;$//' "$home/.lavish/bearings-board.data.js" | jq -e '
    (.captains_call | map(has("off_board")) | any | not)
      and (.captains_call[0].allow_freeform == false)
      and (.captains_call[1] | .allow_freeform == true and .freeform_hint == "answer in your own words")
  ' >/dev/null || fail "the board data did not settle the off-board fields: $(cat "$home/.lavish/bearings-board.data.js")"
  pass "a page-backed decision is answered on the board when its page is not there, and on its page when it is"
}

test_a_rebuild_keeps_in_progress_answers_and_drops_only_departed_cards
test_every_card_type_renders_its_links
test_every_card_link_opens_in_annotate_mode
test_a_registered_page_link_opens_in_the_board
test_a_deep_link_opens_its_page_in_the_board
test_an_unregistered_page_link_says_it_is_not_in_the_board
test_an_ended_session_link_opens_the_page_that_replaces_it
test_a_page_backed_decision_is_answered_on_the_board_when_its_page_is_not_there
test_reconcile_renders_apart_from_the_full_options
test_a_worker_decision_card_always_has_an_answer_box_above_reconcile
test_a_numbered_option_card_renders_its_buttons
test_an_a_recommended_option_renders_as_the_recommendation
test_a_card_page_button_shows_the_page_in_place
test_a_markdown_only_page_shows_its_page_md_in_place
test_a_page_frame_loads_only_while_its_page_is_shown
test_full_screen_keeps_the_same_page_frame
test_annotate_mode_reaches_in_place_pages_and_their_notes_reach_the_page_agent

test_board_renders_only_the_captains_call() {
  local home out
  home=$(make_home only-call)
  out=$(render_board "$home" \
    '[{"id":"u1","name":"Underway one","repo":"r","state":"working","doing":"x","kind":"task"}]' \
    '[{"id":"c1","repo":"r","title":"Charted one","reason":"queued","dispatchable":true}]' 0 0 \
    '[{"key":"k1","type":"decision","title":"Decide","question":"Go ahead?","repo":"r","options":[],"allow_freeform":true,"free_text":true,"no_link":true}]')
  printf '%s' "$out" | jq -e '
    .error == "" and (.captains_call | length) == 1
      and .stats == [] and .underway == [] and .charted == []
  ' >/dev/null || fail "the board rendered more than the Captain's Call: $out"
  if grep -q 'Recently Landed\|Charted Next\|id="bb-underway"' "$home/.lavish/bearings-board.html"; then
    fail "the built board still carries a non-decision section"
  fi
  pass "the board renders only the Captain's Call decision box"
}

test_a_long_title_and_about_render_in_full() {
  local home out title about
  home=$(make_home long-text)
  title=$(printf 'T%.0s' $(seq 1 200))
  about=$(printf 'A%.0s' $(seq 1 400))
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -n --arg t "$title" --arg a "$about" \
    '[{key:"k1",type:"decision",title:$t,question:"Go ahead?",about:$a,repo:"r",options:[],allow_freeform:true,free_text:true,no_link:true}]')")
  printf '%s' "$out" | jq -e --arg t "$title" --arg a "$about" '
    .error == "" and (.captains_call[0] | contains($t) and contains($a))
  ' >/dev/null || fail "a long title or about was cut: $out"
  pass "a long decision title and about text render without a cut"
}

test_a_card_that_refers_to_unlisted_options_says_so() {
  local home out note
  home=$(make_home unlisted-options)
  note="This question refers to options A, B and C, which it does not list; answer in your own words."
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -n --arg m "$note" '[
    {key:"k1",type:"decision",title:"Stale gate stops",question:"Which of A/B/C?",repo:"r",options:[],allow_freeform:true,malformed:$m,free_text:true,no_link:true},
    {key:"k2",type:"decision",title:"Merge 836",question:"Merge it now?",repo:"r",
     options:[{value:"yes",label:"Yes"},{value:"no",label:"No"}],recommend_value:"yes",allow_freeform:true,no_link:true}]')")
  printf '%s' "$out" | jq -e --arg m "$note" '
    .error == "" and (.captains_call | length) == 2
      and (.captains_call[0] | contains("options missing") and contains($m))
      and (.captains_call[1] | contains("options missing") | not)
  ' >/dev/null || fail "a card referring to options it does not list was not marked, or a whole card was: $out"
  pass "a card that refers to options it does not list says so, and other cards do not"
}

test_a_card_the_build_holds_back_never_renders() {
  local home out
  home=$(make_home held-back-card)
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -n '[
    {key:"k1",type:"decision",title:"Runner image PR 63",question:"The image check is red on PR 63.",repo:"r",
     options:[],allow_freeform:true,free_text:true,no_link:true},
    {key:"k2",type:"decision",title:"Merge 836",question:"Merge it now?",repo:"r",
     options:[{value:"yes",label:"Yes"},{value:"no",label:"No"}],recommend_value:"yes",allow_freeform:true,no_link:true}]')")
  printf '%s' "$out" | jq -e '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains("Merge 836") and (contains("needs fixing") | not))
      and (tostring | contains("Runner image PR 63") | not)
  ' >/dev/null || fail "a card the build held back reached the page, or a sound card did not render: $out"
  pass "a card the build holds back never renders, and a sound card renders as before"
}

test_board_renders_only_the_captains_call
test_a_long_title_and_about_render_in_full
test_a_card_that_refers_to_unlisted_options_says_so
test_a_card_the_build_holds_back_never_renders

test_the_board_lists_every_decision_for_reordering_before_the_cards() {
  local home out
  home=$(make_home reorder)
  build_call_board "$home" '["k1","k2","k3"]'
  out=$(run_board "$home" "")
  printf '%s' "$out" | jq -e '
    .order.stepShown and (.order.deckShown | not)
      and .order.list == ["k1","k2","k3"]
      and .order.titles == ["Card k1","Card k2","Card k3"]
  ' >/dev/null || fail "the board did not open on the reorderable list: $out"
  out=$(run_board "$home" "down:k1,down:k1,down:k2,up:k2,go")
  printf '%s' "$out" | jq -e '
    (.order.stepShown | not) and .order.deckShown
      and .order.list == ["k2","k3","k1"]
      and (.cards | map(.key)) == ["k2","k3","k1"]
  ' >/dev/null || fail "the chosen order did not become the card order: $out"
  pass "the board opens on one reorderable list and deals the cards in the chosen order"
}

# Pressing down on whichever decision is on top walks the list: the passed-over
# decisions shunt down together as a block, so the first one never flips back.
# Each sequence runs in one page on a fresh board, since a reload keeps only
# the order.
walk_board() {  # <name> <actions> [keys-json]
  local home keys=${3:-'["k1","k2","k3","k4"]'}
  home=$(make_home "reorder-walk-$1")
  build_call_board "$home" "$keys"
  run_board "$home" "$2"
}

test_repeated_down_on_the_top_decision_walks_the_list() {
  local out
  out=$(walk_board one "down:k1")
  printf '%s' "$out" | jq -e '.order.list == ["k2","k1","k3","k4"]' >/dev/null \
    || fail "one press on the top decision did not move it down one: $out"
  out=$(walk_board two "down:k1,down:k2")
  printf '%s' "$out" | jq -e '.order.list == ["k3","k1","k2","k4"]' >/dev/null \
    || fail "a second top press flipped the pair back instead of bringing up the next decision: $out"
  out=$(walk_board three "down:k1,down:k2,down:k3")
  printf '%s' "$out" | jq -e '.order.list == ["k4","k1","k2","k3"]' >/dev/null \
    || fail "a third top press did not bring up the last decision: $out"
  out=$(walk_board wrap "down:k1,down:k2,down:k3,down:k4,down:k1,go")
  printf '%s' "$out" | jq -e '
    .order.list == ["k2","k1","k3","k4"] and (.cards | map(.key)) == ["k2","k1","k3","k4"]
      and ([.calls[] | select(.data.schema == "fm-bearings-priority.v1") | .data.keys] | last) == ["k2","k1","k3","k4"]
  ' >/dev/null || fail "a full walk did not wrap to the original order and start over: $out"
  out=$(walk_board reset "down:k1,down:k3,down:k2")
  printf '%s' "$out" | jq -e '.order.list == ["k1","k2","k4","k3"]' >/dev/null \
    || fail "a move lower in the list did not start a new walk from the top: $out"
  pass "repeated down presses on the top decision walk the list, shunting the passed ones down as a block"
}

# The walk works from any row, leaving the rows above it where they are: after
# a top walk puts k4 first, repeated presses on the second row pull each lower
# decision up into that row in turn.
test_repeated_down_on_a_lower_decision_walks_the_rest_of_the_list() {
  local keys='["k1","k2","k3","k4","k5"]' out
  out=$(walk_board slot2-one "down:k1,down:k2,down:k3,down:k1" "$keys")
  printf '%s' "$out" | jq -e '.order.list == ["k4","k2","k1","k3","k5"]' >/dev/null \
    || fail "one press on the second decision did not move it down one: $out"
  out=$(walk_board slot2-two "down:k1,down:k2,down:k3,down:k1,down:k2" "$keys")
  printf '%s' "$out" | jq -e '.order.list == ["k4","k3","k1","k2","k5"]' >/dev/null \
    || fail "a second press on the second row flipped the pair back instead of bringing up the next decision: $out"
  out=$(walk_board slot2-three "down:k1,down:k2,down:k3,down:k1,down:k2,down:k3" "$keys")
  printf '%s' "$out" | jq -e '.order.list == ["k4","k5","k1","k2","k3"]' >/dev/null \
    || fail "a third press on the second row did not bring up the last decision: $out"
  out=$(walk_board slot2-wrap "down:k1,down:k2,down:k3,down:k1,down:k2,down:k3,down:k5" "$keys")
  printf '%s' "$out" | jq -e '.order.list == ["k4","k1","k2","k3","k5"]' >/dev/null \
    || fail "a full walk from the second row did not restore its starting order: $out"
  pass "repeated down presses on a lower decision walk the rest of the list, leaving the rows above alone"
}

test_the_chosen_order_travels_with_the_answers_and_survives_a_refresh() {
  local home out
  home=$(make_home reorder-answers)
  build_call_board "$home" '["k1","k2","k3"]'
  run_board "$home" "down:k1,down:k1,go,type" >/dev/null
  out=$(run_board "$home" "submit:k1,submit:k3,submit:k2")
  printf '%s' "$out" | jq -e '
    (.calls | map(select(.tag == "choice") | .data | {question, order, order_total}) | sort_by(.order)) == [
      {question:"k2", order:1, order_total:3},
      {question:"k3", order:2, order_total:3},
      {question:"k1", order:3, order_total:3}]
    and (.calls | map(select(.tag == "choice")) | all(.prompt | test("priority [123] of 3")))
    and (.calls | map(select(.tag == "choice")) | all(.data.schema == "fm-bearings-answer.v1"))
  ' >/dev/null || fail "answers did not carry the chosen order: $out"
  # A new tab keeps the order and goes straight to the cards.
  rm -f "$home/storage.json.session.json"
  out=$(run_board "$home" "load")
  printf '%s' "$out" | jq -e '
    (.cards | map(.key)) == ["k2","k3","k1"] and .order.deckShown and (.order.stepShown | not)
  ' >/dev/null || fail "the chosen order did not survive a refresh: $out"
  # A rebuild with an extra card puts the list back so the new card is placed.
  build_call_board "$home" '["k1","k2","k3","k4"]'
  out=$(run_board "$home" "")
  printf '%s' "$out" | jq -e '
    .order.stepShown and .order.list == ["k2","k3","k1","k4"]
  ' >/dev/null || fail "a new card was not offered for placement: $out"
  pass "answers carry their priority and the order survives a refresh and a rebuild"
}

test_the_order_survives_a_refresh_without_browser_storage() {
  local home out
  home=$(make_home reorder-nostorage)
  build_call_board "$home" '["k1","k2"]'
  NO_STORAGE=1 run_board "$home" "down:k1,go,load" >/dev/null
  out=$(NO_STORAGE=1 run_board "$home" "load")
  printf '%s' "$out" | jq -e '
    (.cards | map(.key)) == ["k2","k1"] and .order.deckShown
  ' >/dev/null || fail "a sandboxed refresh lost the chosen order: $out"
  pass "the chosen order is restored through Lavish's form state when storage is blocked"
}

# Answering never locks the list away: Reorder stays usable while an answer is
# queued and after it is sent, so the captain can always go back to the list,
# and the answers already given keep their payload.
test_reorder_stays_usable_after_answers_are_queued_and_sent() {
  local home out
  home=$(make_home reorder-after-answer)
  build_call_board "$home" '["k1","k2","k3"]'
  out=$(run_board "$home" "go,type:k1,submit:k1")
  printf '%s' "$out" | jq -e '
    (.cards[] | select(.key == "k1") | .queued) and (.order.reorderDisabled | not)
  ' >/dev/null || fail "Reorder was greyed out while an answer was queued: $out"
  home=$(make_home reorder-after-send)
  build_call_board "$home" '["k1","k2","k3"]'
  run_board "$home" "go,type:k1,submit:k1" >/dev/null
  out=$(run_board "$home" "load,send,reorder")
  printf '%s' "$out" | jq -e '
    (.cards[] | select(.key == "k1") | .state) == "sent"
      and .order.stepShown and (.order.deckShown | not) and (.order.reorderDisabled | not)
      and .reloads == [] and .opens == []
  ' >/dev/null || fail "Reorder did not return to the list after an answer was sent: $out"
  home=$(make_home reorder-after-answer-move)
  build_call_board "$home" '["k1","k2","k3"]'
  out=$(run_board "$home" "go,type:k1,submit:k1,reorder,down:k1,go")
  printf '%s' "$out" | jq -e '
    .order.list == ["k2","k1","k3"] and (.cards | map(.key)) == ["k2","k1","k3"]
      and ([.calls[] | select(.data.schema == "fm-bearings-priority.v1") | .data.keys] | last) == ["k2","k1","k3"]
      and ([.calls[] | select(.tag == "choice")] | length) == 1
      and ([.calls[] | select(.tag == "choice")][0].data | .schema == "fm-bearings-answer.v1" and .question == "k1" and .order == 1)
  ' >/dev/null || fail "a reorder after answering did not take or changed the answer already given: $out"
  pass "Reorder stays usable after answers are queued and sent and returns to the list"
}

test_the_board_lists_every_decision_for_reordering_before_the_cards
test_reorder_stays_usable_after_answers_are_queued_and_sent
test_repeated_down_on_the_top_decision_walks_the_list
test_repeated_down_on_a_lower_decision_walks_the_rest_of_the_list
test_the_chosen_order_travels_with_the_answers_and_survives_a_refresh
test_the_order_survives_a_refresh_without_browser_storage

# A task under way is not a decision, so Captain's Call never lists it, even
# alone on the board; a sent priority keeps its recorded rank after the
# decisions so the stored ranking does not lose it.
test_captains_call_lists_only_decisions_and_the_priority_keeps_task_ranks() {
  local home out
  home=$(make_home priority)
  build_call_board "$home" '[]' '[]' \
    '[{"repo":"r","name":"gcp-runner-cpu","id":"t0","state":"paused","doing":"-","kind":"ship"},
      {"repo":"r","name":"Build it","id":"t1","state":"working","doing":"tests","kind":"ship"}]'
  out=$(run_board "$home" "")
  printf '%s' "$out" | jq -e '
    .order.list == [] and (.order.stepShown | not) and .cards == [] and .rows == []
  ' >/dev/null || fail "a task under way was listed in Captain's Call: $out"

  build_call_board "$home" '["k1","k2"]' '[]' \
    '[{"repo":"r","name":"Build it","id":"t1","state":"working","doing":"tests","kind":"ship"}]'
  out=$(run_board "$home" "")
  printf '%s' "$out" | jq -e '
    .order.stepShown and .order.list == ["k1","k2"] and (.cards | map(.key)) == ["k1","k2"]
  ' >/dev/null || fail "Captain's Call listed something other than its decisions: $out"
  out=$(run_board "$home" "load,down:k1,go")
  printf '%s' "$out" | jq -e '
    .order.list == ["k2","k1"] and (.cards | map(.key)) == ["k2","k1"]
      and (.calls | map(select(.data.schema == "fm-bearings-priority.v1")) | length) == 1
      and (.calls | map(select(.data.schema == "fm-bearings-priority.v1"))[0].data.keys) == ["k2","k1","t1"]
  ' >/dev/null || fail "the priority was not sent with the chosen order and the task rank after it: $out"
  pass "Captain's Call lists only decisions and a sent priority keeps the tasks under way ranked after them"
}

test_captains_call_lists_only_decisions_and_the_priority_keeps_task_ranks

priority_calls='[.calls[] | select(.data.schema == "fm-bearings-priority.v1") | .data.keys]'

test_a_refresh_merges_the_restored_order_with_new_and_departed_decisions() {
  local home out
  home=$(make_home order-merge)
  build_call_board "$home" '["k1","k2","k3"]'
  NO_STORAGE=1 run_board "$home" "down:k1,go,load,send" >/dev/null
  build_call_board "$home" '["k1","k2","k3","k4"]'
  out=$(NO_STORAGE=1 run_board "$home" "load")
  printf '%s' "$out" | jq -e '.order.list == ["k2","k1","k3","k4"] and .order.stepShown' >/dev/null \
    || fail "a new decision reset the restored order instead of joining its end: $out"
  NO_STORAGE=1 run_board "$home" "load,down:k2,down:k2,go,send" >/dev/null
  build_call_board "$home" '["k2","k3","k4"]'
  out=$(NO_STORAGE=1 run_board "$home" "load")
  printf '%s' "$out" | jq -e '.order.list == ["k3","k2","k4"] and (.cards | map(.key)) == ["k3","k2","k4"]' >/dev/null \
    || fail "a departed decision reset the order of the others: $out"
  pass "a refresh keeps the restored order, adds new decisions at the end, and drops departed ones"
}

test_the_priority_is_sent_only_when_the_order_changes() {
  local home out
  home=$(make_home order-send)
  build_call_board "$home" '["k1","k2","k3"]'
  out=$(run_board "$home" "load,open:k2")
  printf '%s' "$out" | jq -e "($priority_calls | length) == 0 and (.cards | map(.key)) == [\"k1\",\"k2\",\"k3\"]" >/dev/null \
    || fail "opening a card with the order unchanged sent a priority: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "load,down:k1,open:k1")
  printf '%s' "$out" | jq -e "$priority_calls == [[\"k2\",\"k1\",\"k3\"]]" >/dev/null \
    || fail "opening a card after a reorder did not send the new order exactly once: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "load,down:k1,down:k1")
  printf '%s' "$out" | jq -e "$priority_calls == [[\"k2\",\"k3\",\"k1\"]]" >/dev/null \
    || fail "a reorder left on the list was not sent once after the pause: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "load,down:k1,up:k1,go")
  printf '%s' "$out" | jq -e "($priority_calls | length) == 0" >/dev/null \
    || fail "a reorder that ended on the recorded order still sent a priority: $out"
  pass "the priority is sent once per change, after a pause on the list, and never for an unchanged order"
}

test_a_queued_priority_is_queued_again_with_the_order_after_a_rebuild() {
  local home out
  home=$(make_home order-requeue)
  build_call_board "$home" '["k1","k2","k3"]'
  NO_STORAGE=1 run_board "$home" "down:k1,go,load" >/dev/null
  build_call_board "$home" '["k1","k2","k3","k4"]'
  out=$(NO_STORAGE=1 run_board "$home" "load")
  printf '%s' "$out" | jq -e "$priority_calls == [[\"k2\",\"k1\",\"k3\",\"k4\"]] and (.queue | index(\"question:board-priority\")) != null" >/dev/null \
    || fail "a priority queued before the rebuild was not queued again with the merged order: $out"
  pass "a priority still queued at a rebuild is queued again with the merged order"
}

test_each_card_has_a_stable_id_so_its_queued_badge_stays_on_it() {
  local home out
  home=$(make_home card-ids)
  build_call_board "$home" '["k1","status.mate.x_y"]'
  NO_STORAGE=1 run_board "$home" "go,type,submit:status.mate.x_y,load" >/dev/null
  build_call_board "$home" '["k0","k1","status.mate.x_y"]'
  out=$(NO_STORAGE=1 run_board "$home" "load")
  printf '%s' "$out" | jq -e '
    (.ids | length) == 3 and (.ids | unique | length) == 3 and all(.ids[]; test("^[A-Za-z][A-Za-z0-9_-]*$"))
      and ([.cards[] | select(.queued) | .key] == ["status.mate.x_y"])
  ' >/dev/null || fail "a queued badge moved off its card when the deck changed: $out"
  pass "every card form has its own stable id, so a queued badge stays on its card after a rebuild"
}

# A newly stored ranking reaches a page that is already open, and the page never
# sends back an order the captain did not make. The page here last saw the
# cards unranked; firstmate then stored k3 and k2 first and left k1 unranked,
# so k1 is dealt last and opening a card sends no priority.
test_a_newly_stored_ranking_reaches_an_open_page_and_is_never_echoed_back() {
  local home out run
  home=$(make_home order-adopt-live)
  build_call_board "$home" '["k1","k2","k3"]'
  run=$(rebuild_command "$home" '.captains_call |= [.[2], .[1], .[0]]')
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "load,run,poll")
  printf '%s' "$out" | jq -e '.order.list == ["k3","k2","k1"] and .polls == 1' >/dev/null \
    || fail "an open page kept its old order instead of the newly stored ranking: $out"
  out=$(run_board "$home" "load,open:k2,send")
  printf '%s' "$out" | jq -e "($priority_calls | length) == 0 and (.cards | map(.key)) == [\"k3\",\"k2\",\"k1\"]" >/dev/null \
    || fail "opening a card sent a priority the captain did not make: $out"

  home=$(make_home order-adopt-reload)
  build_call_board "$home" '["k1","k2","k3"]'
  run_board "$home" "go" >/dev/null
  build_call_board "$home" '["k3","k2","k1"]'
  out=$(run_board "$home" "load,go,open:k1,send")
  printf '%s' "$out" | jq -e "
    .order.list == [\"k3\",\"k2\",\"k1\"] and (.cards | map(.key)) == [\"k3\",\"k2\",\"k1\"]
      and ($priority_calls | length) == 0
  " >/dev/null || fail "a reload dealt the order the browser kept instead of the stored ranking, or echoed it: $out"

  home=$(make_home order-adopt-nostorage)
  build_call_board "$home" '["k1","k2","k3"]'
  NO_STORAGE=1 run_board "$home" "go,load" >/dev/null
  build_call_board "$home" '["k3","k2","k1"]'
  out=$(NO_STORAGE=1 run_board "$home" "load,open:k1,send")
  printf '%s' "$out" | jq -e "
    .order.list == [\"k3\",\"k2\",\"k1\"] and ($priority_calls | length) == 0
  " >/dev/null || fail "a sandboxed reload restored the old order over the stored ranking, or echoed it: $out"
  pass "a newly stored ranking reaches an open or reloaded page, and the page never echoes an order back"
}

# The captain's own order stays on screen until firstmate records a ranking:
# then the recorded ranking wins, even when it differs from what was sent.
test_a_ranking_recorded_after_the_captains_send_replaces_the_sent_order() {
  local home out run
  home=$(make_home order-adopt-after-send)
  build_call_board "$home" '["k1","k2","k3"]'
  out=$(run_board "$home" "load,down:k1,go,send")
  printf '%s' "$out" | jq -e "$priority_calls == [[\"k2\",\"k1\",\"k3\"]]" >/dev/null \
    || fail "the captain's reorder was not sent: $out"
  build_call_board "$home" '["k1","k2","k3","k4"]'
  out=$(run_board "$home" "load,open:k3,send")
  printf '%s' "$out" | jq -e "
    .order.list == [\"k2\",\"k1\",\"k3\",\"k4\"] and ($priority_calls | length) == 0
  " >/dev/null || fail "the captain's sent order was lost before any ranking was recorded, or sent again: $out"
  run=$(rebuild_command "$home" '.captains_call |= [.[3], .[2], .[0], .[1]]')
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "load,run,poll,open:k2,send")
  printf '%s' "$out" | jq -e "
    .order.list == [\"k4\",\"k3\",\"k1\",\"k2\"] and ($priority_calls | length) == 0
  " >/dev/null || fail "a ranking recorded after the captain's send did not replace the sent order, or was echoed: $out"
  pass "the captain's sent order holds until a ranking is recorded, and the recorded ranking then wins"
}

test_a_refresh_merges_the_restored_order_with_new_and_departed_decisions
test_the_priority_is_sent_only_when_the_order_changes
test_a_queued_priority_is_queued_again_with_the_order_after_a_rebuild
test_a_newly_stored_ranking_reaches_an_open_page_and_is_never_echoed_back
test_a_ranking_recorded_after_the_captains_send_replaces_the_sent_order
test_each_card_has_a_stable_id_so_its_queued_badge_stays_on_it

# A data file that did not load (missing, or cut short by a fetch that raced a
# rebuild) leaves a page that says it is waiting and boots in place, with no
# reload, once the file reads whole again.
test_a_missing_or_broken_data_file_shows_a_wait_and_boots_in_place() {
  local home out data run
  home=$(make_home data-missing)
  build_call_board "$home" '["k1","k2"]'
  data="$home/.lavish/bearings-board.data.js"
  mv "$data" "$home/kept.data.js"
  run="mv $(printf %q "$home/kept.data.js") $(printf %q "$data")"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "poll")
  printf '%s' "$out" | jq -e '
    .boot.shown and (.boot.text | test("could not load") and test("missing") and test("keeps trying"))
      and .cards == [] and .reloads == []
  ' >/dev/null || fail "a missing data file did not show a visible wait: $out"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "poll,run,poll,type:k1,submit:k1")
  printf '%s' "$out" | jq -e '
    (.boot.shown | not) and (.cards | map(.key)) == ["k1","k2"] and .reloads == [] and .polls == 1
      and ([.calls[] | select(.tag == "choice")] | length) == 1 and .cards[0].queued
  ' >/dev/null || fail "the board did not boot in place once its data file arrived: $out"
  head -c 200 "$data" > "$home/cut.data.js"
  cp "$data" "$home/kept.data.js"
  mv "$home/cut.data.js" "$data"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "poll")
  printf '%s' "$out" | jq -e '.boot.shown and .cards == [] and .reloads == []' >/dev/null \
    || fail "a data file cut short did not show a visible wait: $out"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "poll,run,poll")
  printf '%s' "$out" | jq -e '(.boot.shown | not) and (.cards | map(.key)) == ["k1","k2"] and .reloads == [] and .polls == 1' \
    >/dev/null || fail "the board did not boot in place once a cut-short data file read whole: $out"
  pass "a missing or cut-short data file shows a visible wait and the board boots in place when it reads whole"
}

# An answer counts as queued only once Lavish lists it. Every other outcome
# shows an error beside the control, keeps the answer, and can be queued again.
test_a_failed_answer_shows_an_error_keeps_the_answer_and_can_be_queued_again() {
  local home out mode
  home=$(make_home submit-fail)
  build_call_board "$home" '["k1","k2"]'
  out=$(run_board "$home" "load,go,type:k1,submit:k1")
  printf '%s' "$out" | jq -e '
    .cards[0].queued and (.cards[0].error.shown | not) and .cards[0].hidden and (.cards[1].hidden | not)
  ' >/dev/null || fail "a confirmed answer was not queued with no error and the next card dealt: $out"
  for mode in gone throws drops; do
    rm -f "$home/storage.json" "$home/storage.json.session.json"
    out=$(CHROME_MODE=$mode run_board "$home" "load,go,type:k1,submit:k1,wait")
    printf '%s' "$out" | jq -e '
      (.cards[0] | (.queued | not) and .state == "" and .error.shown and (.error.text | test("Queue again"))
        and .note == "typed k1" and .selection == "a" and (.hidden | not))
      and .calls == []
    ' >/dev/null || fail "an answer Lavish did not queue ($mode) did not show an error and keep the answer: $out"
    case $mode in
      gone) printf '%s' "$out" | jq -e '.cards[0].error.text | test("not connected")' >/dev/null ;;
      throws) printf '%s' "$out" | jq -e '.cards[0].error.text | test("refused")' >/dev/null ;;
      drops) printf '%s' "$out" | jq -e '(.cards[0].error.text | test("did not confirm")) and .dropped == 1' >/dev/null ;;
    esac || fail "the error for an answer Lavish did not queue ($mode) did not say why: $out"
    rm -f "$home/storage.json" "$home/storage.json.session.json"
    out=$(CHROME_MODE=$mode run_board "$home" "load,go,type:k1,submit:k1,wait,chrome:ok,retry:k1")
    printf '%s' "$out" | jq -e '
      .cards[0].queued and (.cards[0].error.shown | not)
        and ([.calls[] | select(.tag == "choice") | .data.note] == ["typed k1"])
    ' >/dev/null || fail "Queue again did not queue the kept answer after a failure ($mode): $out"
  done
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(CHROME_MODE=gone run_board "$home" "load,down:k1,go")
  printf '%s' "$out" | jq -e '.errors.priority.shown and (.errors.priority.text | test("not queued"))' >/dev/null \
    || fail "a priority Lavish did not queue showed no error: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(CHROME_MODE=gone run_board "$home" "load,down:k1,go,chrome:ok,retry:priority")
  printf '%s' "$out" | jq -e '(.errors.priority.shown | not) and ([.calls[] | select(.tag == "priority")] | length) == 1' \
    >/dev/null || fail "Queue again did not queue the priority after a failure: $out"
  pass "an answer Lavish does not queue shows an error by its card, keeps the answer, and Queue again resends it"
}

test_a_failed_page_answer_shows_an_error_and_can_be_queued_again() {
  local home page out
  home=$(make_home page-submit-fail)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  out=$(CHROME_MODE=gone run_board "$home" "frameload:understand-mr-872,go,page:mr-872,annotation:understand-mr-872")
  printf '%s' "$out" | jq -e '
    .errors.page.shown and (.errors.page.text | test("Understand MR 872") and test("not queued")) and .calls == []
  ' >/dev/null || fail "a page answer Lavish did not queue showed no error: $out"
  out=$(CHROME_MODE=gone run_board "$home" "frameload:understand-mr-872,go,page:mr-872,annotation:understand-mr-872,chrome:ok,retry:page")
  printf '%s' "$out" | jq -e '
    (.errors.page.shown | not) and ([.calls[] | select(.tag == "page") | .prompt] == ["unclear"])
  ' >/dev/null || fail "Queue again did not resend the page answer: $out"
  pass "a page answer Lavish does not queue shows an error under the page and Queue again resends it"
}

test_a_page_answer_lavish_never_confirms_shows_an_error_and_can_be_queued_again() {
  local home page out frame=understand-mr-872
  home=$(make_home page-confirm)
  page=$(register_page "$home" "$frame" "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  # Lavish takes the call but never queues it, as its chrome does with a
  # message it does not accept: the page must not count the answer as queued.
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(CHROME_MODE=drops run_board "$home" "frameload:$frame,go,page:mr-872,pageform:$frame,wait")
  printf '%s' "$out" | jq -e '
    .dropped == 1 and .calls == [] and .errors.page.shown
      and (.errors.page.text | test("Understand MR 872") and test("did not confirm"))
  ' >/dev/null || fail "a page answer Lavish never confirmed showed no error: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(CHROME_MODE=drops run_board "$home" "frameload:$frame,go,page:mr-872,pageform:$frame,wait,chrome:ok,retry:page")
  printf '%s' "$out" | jq -e '
    (.errors.page.shown | not)
      and ([.calls[] | select(.tag == "page") | {key, tag: .data.tag, q1: .data.data.q1}]
        == [{key: "page:understand-mr-872:round", tag: "round-answers", q1: "a"}])
  ' >/dev/null || fail "Queue again did not resend the unconfirmed page answer: $out"
  pass "a page answer Lavish never confirms shows an error under the page and Queue again resends it"
}

test_a_page_form_and_note_both_queue_and_the_page_says_while_they_are_unsent() {
  local home page out frame=understand-mr-872
  home=$(make_home page-unsent)
  page=$(register_page "$home" "$frame" "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,pageform:$frame,annotation:$frame")
  printf '%s' "$out" | jq -e '
    ([.calls[] | select(.tag == "page") | .data.tag] == ["round-answers", "annotation"])
      and (.errors.page.shown | not) and .sends == 0
      and .pageUnsent.shown and (.pageUnsent.text | test("Understand MR 872") and test("not sent"))
  ' >/dev/null || fail "a queued page form and note did not both queue with an unsent notice: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,pageform:$frame,annotation:$frame,pagesend:$frame")
  printf '%s' "$out" | jq -e '.sends == 1 and .queue == [] and (.pageUnsent.shown | not) and (.errors.page.shown | not)' \
    >/dev/null || fail "sending from the page left the unsent notice up: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,pageform:$frame,unsentsend")
  printf '%s' "$out" | jq -e '.sends == 1 and .queue == [] and (.pageUnsent.shown | not)' \
    >/dev/null || fail "the unsent notice did not send the queued page answer: $out"
  pass "a page form and a note from the same page both queue, and the page says so until they are sent"
}

# A page's relay queues a form the captain changed through the page's own
# submit handler; a form whose handler queues nothing is reported instead, and
# the board says so on the page's tab and above the page, without a send button
# that could not deliver it.
test_a_page_form_its_relay_could_not_queue_is_flagged_on_the_board() {
  local home page out frame=understand-mr-872
  home=$(make_home page-form-unsent)
  page=$(register_page "$home" "$frame" "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,formsunsent:$frame:1")
  printf '%s' "$out" | jq -e '
    .pageTabs == {"Understand MR 872": true} and .pageUnsent.shown and (.pageUnsent.send | not)
      and (.pageUnsent.text | test("Understand MR 872") and test("form") and test("not queued"))
  ' >/dev/null || fail "a page form its relay could not queue was not flagged on the board: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,formsunsent:$frame:1,pageform:$frame")
  printf '%s' "$out" | jq -e '
    .pageTabs == {"Understand MR 872": true} and .pageUnsent.shown and .pageUnsent.send
      and (.pageUnsent.text | test("not queued") and test("not sent"))
  ' >/dev/null || fail "an unqueued form hid the notice of a queued page answer: $out"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "frameload:$frame,go,page:mr-872,formsunsent:$frame:1,formsunsent:$frame:0")
  printf '%s' "$out" | jq -e '.pageTabs == {"Understand MR 872": false} and (.pageUnsent.shown | not)' >/dev/null \
    || fail "the board kept flagging a form its page queued: $out"
  pass "a page form its relay could not queue is flagged on the page's tab and above the page"
}

test_a_missing_or_broken_data_file_shows_a_wait_and_boots_in_place
test_a_failed_answer_shows_an_error_keeps_the_answer_and_can_be_queued_again
test_a_failed_page_answer_shows_an_error_and_can_be_queued_again
test_a_page_answer_lavish_never_confirms_shows_an_error_and_can_be_queued_again
test_a_page_form_and_note_both_queue_and_the_page_says_while_they_are_unsent
test_a_page_form_its_relay_could_not_queue_is_flagged_on_the_board

test_waiting_holds_render_below_the_decisions_and_a_card_leads_with_its_question() {
  local home out data
  home=$(make_home waiting)
  build_call_board "$home" '["k1"]'
  data="$home/payload.json"
  jq '.captains_call[0] += {question: "Which route should proceed?"} | del(.captains_call[0].about)
      | .waiting = [{key:"w1", title:"Forge ops", reason:"Parked for the weekend; resume Monday", repo:null}]' \
    "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with a waiting group did not build"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '
    .error == "" and .waiting.shown
      and (.waiting.rows | length) == 1
      and (.waiting.rows[0] | contains("Forge ops") and contains("Parked for the weekend"))
      and (.captains_call | length) == 1
      and (.captains_call[0] | contains("Which route should proceed?") and contains("Card k1"))
      and (.captains_call[0] | contains("Parked for the weekend") | not)
  ' >/dev/null || fail "the waiting group or the question lead did not render: $out"
  out=$(render_board "$home" '[]' '[]' 0 0 '[]')
  printf '%s' "$out" | jq -e '.waiting.shown | not' >/dev/null || fail "an empty waiting group was shown: $out"
  pass "waiting holds render below the decisions and a decision card leads with its question"
}

test_waiting_holds_render_below_the_decisions_and_a_card_leads_with_its_question

# Every board item expands in place to its recorded context: the task, the hold
# reason, each captain answer with its date and exact words, the key notes, and
# its report - a board page about the item opens in place, never a new tab or a
# reload.
test_every_board_item_expands_in_place_to_its_recorded_context() {
  local home data out
  home=$(make_home item-context)
  register_page "$home" cd-grill "CD grill" >/dev/null
  build_call_board "$home" '["k1"]'
  data="$home/payload.json"
  jq '.captains_call[0] += {context:{task:"k1", reason:"Which route should proceed?",
        answers:[{at:"2026-11-02T10:00Z", mode:"answer", text:"Keep route A for now"}],
        notes:["Asked again after the outage"], report:"data/k1/report.md"}}
      | .waiting = [{key:"cd-grill", title:"CD grill", reason:"Parked", repo:null,
        context:{task:"cd-grill", reason:"Parked until the grill is read",
          answers:[{at:"2026-11-03T09:30Z", mode:"answer", text:"Hold it until I read the grill"}],
          notes:["Grill covers both dismissals"]}}]' \
    "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with item context did not build"
  out=$(run_board "$home" "go")
  printf '%s' "$out" | jq -e '
    (.rows | map(select(.key == "card-context:k1" or .key == "waiting:cd-grill"))
      | length == 2 and all(.expanded == "false" and .details == null))
  ' >/dev/null || fail "an item context was not collapsed in place at first: $out"
  out=$(run_board "$home" "go,expand:card-context:k1,expand:waiting:cd-grill")
  printf '%s' "$out" | jq -e '
    (.rows | map({key: .key, value: .}) | from_entries) as $r
    | ($r["card-context:k1"] | .expanded == "true" and (.details | contains("Which route should proceed?")
        and contains("2026-11-02T10:00Z") and contains("Keep route A for now")
        and contains("Asked again after the outage") and contains("data/k1/report.md")))
      and ($r["waiting:cd-grill"] | .expanded == "true" and (.details | contains("Parked until the grill is read")
        and contains("2026-11-03T09:30Z") and contains("Hold it until I read the grill")
        and contains("Grill covers both dismissals") and contains("CD grill")))
      and .reloads == [] and .opens == []
  ' >/dev/null || fail "an item did not show its recorded context in place: $out"
  out=$(run_board "$home" "go,expand:waiting:cd-grill,rowpage:waiting:cd-grill")
  printf '%s' "$out" | jq -e '
    .pageView.shown and .pageView.title == "CD grill" and .reloads == [] and .opens == []
  ' >/dev/null || fail "the waiting item did not open its board page in place: $out"
  pass "every board item expands in place to its recorded context and opens its page in place"
}

test_every_board_item_expands_in_place_to_its_recorded_context

# A board answer carries whether its card has defined options, so a note typed
# with no option picked reaches firstmate as a comment rather than an answer.
test_a_board_answer_says_whether_its_card_has_defined_options() {
  local home data out
  home=$(make_home answer-options)
  build_call_board "$home" '["k1","k2"]'
  data="$home/payload.json"
  jq '.captains_call[1] += {options:[], free_text:true} | del(.captains_call[1].recommend_value)' "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with a free-text card did not build"
  out=$(run_board "$home" "go,note:k1,submit:k1,note:k2,submit:k2")
  printf '%s' "$out" | jq -e '
    [.calls[] | select(.tag == "choice") | .data] as $d
    | ($d | length) == 2
      and ($d[0] | .has_options == true and (has("free_text") | not))
      and ($d[1] | .free_text == true and (has("has_options") | not))
  ' >/dev/null || fail "a board answer did not say whether its card has defined options: $out"
  pass "a board answer says whether its card has defined options or asks for free text"
}

test_a_board_answer_says_whether_its_card_has_defined_options

# The captain's open MRs no task covers render as information rows - title,
# one state line and the full URL - apart from Captain's Call, and the group
# hides when there are none.
test_open_mrs_render_as_information_rows_with_their_full_url() {
  local home out data url
  home=$(make_home openmrs)
  build_call_board "$home" '["k1"]'
  data="$home/payload.json"
  url="https://gitlab.example.com/grp/app/aegis/-/merge_requests/880"
  jq --arg url "$url" '.open_mrs = [{key:"mr-42-880", repo:"aegis", title:"Bump the dependencies", url:$url,
        state:"mergeable, CI passing, 0 approvals, threads resolved, last activity 2026-07-11"}]' \
    "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with open MRs did not build"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e --arg url "$url" '
    .error == "" and .open_mrs.shown
      and (.open_mrs.rows | length) == 1
      and (.open_mrs.rows[0].text | contains("aegis: Bump the dependencies")
           and contains("mergeable, CI passing, 0 approvals, threads resolved, last activity 2026-07-11"))
      and .open_mrs.rows[0].links == [{href:$url, text:$url}]
      and (.captains_call | length) == 1
      and (.captains_call[0] | contains("Bump the dependencies") | not)
  ' >/dev/null || fail "the open MRs did not render as information rows: $out"
  out=$(render_board "$home" '[]' '[]' 0 0 '[]')
  printf '%s' "$out" | jq -e '.open_mrs.shown | not' >/dev/null || fail "an empty open-MR group was shown: $out"
  pass "open MRs no task covers render as information rows with their full URL"
}

# A list the snapshot's row cap cut ends with one row that says how many MRs
# it left out, so none goes missing without a word; an uncut list has no such row.
test_open_mrs_cut_by_the_row_cap_say_how_many_are_left_out() {
  local home out data url
  home=$(make_home openmrs-cut)
  build_call_board "$home" '["k1"]'
  data="$home/payload.json"
  url="https://gitlab.example.com/grp/app/aegis/-/merge_requests/880"
  jq --arg url "$url" '.open_mrs = [{key:"mr-42-880", repo:"aegis", title:"Bump the dependencies", url:$url,
        state:"mergeable, CI passing, 0 approvals, threads resolved, last activity 2026-07-11"}]
      | .open_mrs_more = 3' "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with a cut open-MR list did not build"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '
    .error == "" and .open_mrs.shown
      and (.open_mrs.rows | length) == 2
      and (.open_mrs.rows[1].text | contains("Showing 1 of 4 open MRs") and contains("3 more not listed here"))
      and .open_mrs.rows[1].links == []
  ' >/dev/null || fail "a cut open-MR list did not say how many it left out: $out"
  jq '.open_mrs_more = 0' "$data" > "$data.new" && mv "$data.new" "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board with an uncut open-MR list did not build"
  out=$(node "$HARNESS" "$home/.lavish/bearings-board.html") || fail "the board could not be rendered"
  printf '%s' "$out" | jq -e '(.open_mrs.rows | length) == 1 and (.open_mrs.rows[0].text | contains("Showing") | not)' \
    >/dev/null || fail "an uncut open-MR list carried a cut row: $out"
  pass "an open-MR list cut by the row cap says how many MRs it left out"
}

test_open_mrs_render_as_information_rows_with_their_full_url
test_open_mrs_cut_by_the_row_cap_say_how_many_are_left_out

# The header brand returns to the board's home view in place from every view:
# the cards, a shown page, and full screen. Home is the priority list whenever a
# decision waits, even a single one. It is a native button, which Lavish
# annotate mode lets act, never a link that reloads the frame.
test_the_bearings_header_returns_to_the_board_home() {
  local home page out
  home=$(make_home headerlink)
  build_call_board "$home" '["k1","k2"]'
  page="$home/.lavish/bearings-board.html"
  [ -f "$page" ] || fail "the board page was not built"
  tr '\n' ' ' < "$page" | grep -Eq '<header[^>]*>[[:space:]]*<div[^>]*>[[:space:]]*<button type="button" [^>]*id="bb-brand"[^>]*>.*<span class="bb-brand__wm">bearings</span>[[:space:]]*</button>' \
    || fail "the bearings header is not a native button"
  if grep -Eq '<a [^>]*class="bb-brand"' "$page"; then fail "the bearings header is still a link"; fi
  out=$(run_board "$home" "go,type:k1,submit:k1,home")
  printf '%s' "$out" | jq -e '
    .order.stepShown and (.order.deckShown | not) and (.pageView.shown | not)
      and .reloads == [] and .opens == []
  ' >/dev/null || fail "the bearings header did not return from the cards to the list: $out"

  home=$(make_home headerlink-page)
  page=$(register_page "$home" understand-mr-872 "Understand MR 872")
  printf '  %s,open,"http://127.0.0.1:4387/session/aaaa1111",0\n' "$page" > "$home/lavish-sessions"
  render_card_links "$home" '[{url:"http://dev-1.tailf848b0.ts.net:4387/session/aaaa1111", label:"Understand page"}]' >/dev/null
  for via in "" ",max"; do
    out=$(run_board "$home" "go,page:mr-872$via,home")
    printf '%s' "$out" | jq -e '
      (.pageView.shown | not) and (.pageView.max | not)
        and .order.stepShown and (.order.deckShown | not)
        and .reloads == [] and .opens == []
    ' >/dev/null || fail "the bearings header did not return from a shown page${via:+ in full screen} to the list of one decision: $out"
  done
  jq '.captains_call += [.captains_call[0] | .key = "mr-873" | .title = "MR 873" | .links = []]' \
    "$home/payload.json" > "$home/payload.next" && mv "$home/payload.next" "$home/payload.json"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$home/payload.json" >/dev/null || fail "the two-card board did not build"
  rm -f "$home/storage.json" "$home/storage.json.session.json"
  out=$(run_board "$home" "go,page:mr-872,max,home")
  printf '%s' "$out" | jq -e '
    (.pageView.shown | not) and (.pageView.max | not)
      and .order.stepShown and (.order.deckShown | not)
      and .reloads == [] and .opens == []
  ' >/dev/null || fail "the bearings header did not return from a full-screen page to the list: $out"
  pass "the bearings header returns to the board home from the cards, a page, and full screen"
}

test_the_bearings_header_returns_to_the_board_home

test_card_links_wrap_and_the_about_text_is_readable_and_unclipped() {
  local home page css
  home=$(make_home cardlayout)
  build_call_board "$home" '["k1"]'
  page="$home/.lavish/bearings-board.html"
  [ -f "$page" ] || fail "the board page was not built"
  css=$(cat "$page")
  # Each card link sits on its own line and wraps; a long URL breaks rather
  # than being clipped.
  printf '%s' "$css" | grep -E '^\.bb-decision__link ' | grep -Eq 'display: *block' \
    || fail "a card link is not its own block"
  if printf '%s' "$css" | grep -E '^\.bb-decision__link ' | grep -Eq 'nowrap|ellipsis|overflow: *hidden'; then
    fail "a card link is still clipped"
  fi
  printf '%s' "$css" | grep -E '^\.bb-decision__link ' | grep -Eq 'overflow-wrap: *anywhere' \
    || fail "a long card link does not break"
  # The about text is shown in full and is not smaller than the card title is large.
  if printf '%s' "$css" | grep -E '^\.bb-ctx__v ' | grep -Eq 'ellipsis|line-clamp|nowrap|overflow: *hidden'; then
    fail "the about text is clipped"
  fi
  printf '%s' "$css" | grep -E '^\.bb-ctx__v ' | grep -Eq 'font-size: *var\(--fs-base\)' \
    || fail "the about text is not base size"
  printf '%s' "$css" | grep -E '^\.bb-decision__title ' | grep -Eq 'font-size: *var\(--fs-base\)' \
    || fail "the card title is still oversized"
  pass "card links wrap one per line and the about text is full and readable"
}

test_card_links_wrap_and_the_about_text_is_readable_and_unclipped

# A template variant: <code> changes the board's script, <markup> its styles.
variant_template() {  # <home> <code|markup>
  local out="$1/template-$2.html" tmpl="$ROOT/.agents/skills/bearings/assets/board-template.html"
  if [ "$2" = code ]; then
    awk '{ print } $0 == "<script>" { print "/* a newer board code */" }' "$tmpl" > "$out"
  else
    awk '{ print } $0 == "<style>" { print "/* a newer board style */" }' "$tmpl" > "$out"
  fi
  cmp -s "$tmpl" "$out" && fail "the $2 template variant did not change the template"
  printf '%s\n' "$out"
}

board_code_of() {  # <home>
  sed -n 's/.*"board_code":"\([^"]*\)".*/\1/p' "$1/.lavish/bearings-board.data.js"
}

# New board code reaches an open page without the page file changing, so Lavish
# never forces a reload; the page reloads itself only while the reader is idle,
# keeps the card on screen, and never loops on code it could not get.
test_new_board_code_reaches_the_open_page_only_while_the_reader_is_idle() {
  local home out before run old_code new_code app="" actions
  for actions in "go,type:k2,run,poll" "open:k2,focus:k2,run,poll"; do
    home=$(make_home "code-busy-$(printf '%s' "$actions" | cksum | cut -d' ' -f1)")
    build_call_board "$home" '["k1","k2","k3"]'
    run="FM_BEARINGS_BOARD_TEMPLATE=$(printf '%q' "$(variant_template "$home" code)") $(rebuild_command "$home" '.captains_call[0].title = "Card k1 reworded"')"
    out=$(FM_HARNESS_RUN="$run" run_board "$home" "$actions")
    printf '%s' "$out" | jq -e '.reloads == [] and .cards[0].title == "Card k1 reworded"' >/dev/null \
      || fail "new code reloaded a page the reader was working in ($actions): $out"
  done

  home=$(make_home code-idle)
  build_call_board "$home" '["k1","k2","k3"]'
  old_code=$(board_code_of "$home")
  cp "$home/.lavish/bearings-board.app.js" "$home/old-app.js"
  before=$(page_identity "$home")
  run="FM_BEARINGS_BOARD_TEMPLATE=$(printf '%q' "$(variant_template "$home" code)") $(rebuild_command "$home" '.')"
  out=$(NO_STORAGE=1 FM_HARNESS_RUN="$run" run_board "$home" "open:k2,run,poll")
  printf '%s' "$out" | jq -e '.reloads == []' >/dev/null \
    || fail "a page with no storage to keep its view reloaded itself: $out"
  # The open page still runs the code it loaded before that rebuild.
  cp "$home/old-app.js" "$home/.lavish/bearings-board.app.js"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "open:k2,run,poll")
  new_code=$(board_code_of "$home")
  [ -n "$old_code" ] && [ -n "$new_code" ] && [ "$old_code" != "$new_code" ] \
    || fail "a code change did not restamp the board data ($old_code -> $new_code)"
  [ "$(page_identity "$home")" = "$before" ] \
    || fail "a code-only rebuild rewrote the page file, which makes Lavish force a reload"
  cmp -s "$home/old-app.js" "$home/.lavish/bearings-board.app.js" \
    && fail "a code-only rebuild did not install the new code"
  printf '%s' "$out" | jq -e --arg to "$new_code" '
    .reloads == ["location.reload"]
      and (.storage["fm-bearings-board.view.v1"] | fromjson | .card == "k2" and .to == $to)
  ' >/dev/null || fail "an idle page did not reload into the new code keeping its card: $out"

  # The reload runs the new code, shows the same card, and settles.
  out=$(run_board "$home" "poll")
  printf '%s' "$out" | jq -e '
    .reloads == [] and (.storage | has("fm-bearings-board.view.v1") | not)
      and ([.cards[] | select(.hidden | not) | .key] == ["k2"])
  ' >/dev/null || fail "the reloaded page lost its card or reloaded again: $out"

  # A reload that came back on the old code (a stale cache) never retries.
  app="$home/.lavish/bearings-board.app.js"
  cp "$home/old-app.js" "$app"
  out=$(run_board "$home" "poll")
  printf '%s' "$out" | jq -e '.reloads == ["location.reload"]' >/dev/null \
    || fail "the old code did not ask for the new code: $out"
  out=$(run_board "$home" "poll,poll")
  printf '%s' "$out" | jq -e '.reloads == []' >/dev/null \
    || fail "a page that came back on the old code reloaded again: $out"
  pass "new board code reaches the open page without rewriting it, only while the reader is idle"
}

# A click on the bearings header leaves focus on that button, as a browser
# click does, so a board brought home by its header must still count as idle
# and take new board code rather than keep the old code until the next click.
test_the_header_click_does_not_keep_new_board_code_out() {
  local home out run
  home=$(make_home code-home)
  build_call_board "$home" '["k1","k2","k3"]'
  run="FM_BEARINGS_BOARD_TEMPLATE=$(printf '%q' "$(variant_template "$home" code)") $(rebuild_command "$home" '.')"
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "open:k2,home,run,poll")
  printf '%s' "$out" | jq -e '.order.stepShown and .reloads == ["location.reload"]' >/dev/null \
    || fail "a board brought home by its header did not take new board code: $out"
  pass "a board brought home by its header still takes new board code"
}

test_a_markup_change_rewrites_the_page() {
  local home before
  home=$(make_home markup)
  build_call_board "$home" '["k1"]'
  before=$(page_identity "$home")
  FM_BEARINGS_BOARD_TEMPLATE="$(variant_template "$home" markup)" build_call_board "$home" '["k1"]'
  [ "$(page_identity "$home")" != "$before" ] || fail "a style change did not reach the page file"
  pass "a change to the board's markup or styles rewrites the page"
}

# A tap on a touch screen reaches a native button as a click, so one click
# path covers both; the rows are native buttons for Lavish's annotate mode.
test_a_click_or_tap_on_a_waiting_row_expands_it_in_place() {
  local home out run base waiting
  home=$(make_home expand)
  build_call_board "$home" '["k1"]' '[]' \
    '[{"id":"t1","name":"Task one","repo":"r","state":"working","doing":"doing the thing","kind":"ship"}]'
  waiting='.waiting = [{key:"w1", title:"Forge ops", reason:"Parked for the weekend", repo:"forge", pr_url:"https://example.com/o/r/pull/7"},
    {key:"w2", title:"Docs", reason:"Waiting on review", repo:"docs"}]'
  run=$(rebuild_command "$home" "$waiting")
  FM_HARNESS_RUN="$run" run_board "$home" "run" >/dev/null
  base=$(run_board "$home" "")
  printf '%s' "$base" | jq -e '
    (.rows | map(.key)) == ["waiting:w1","waiting:w2"]
      and all(.rows[]; .expanded == "false" and .details == null)
  ' >/dev/null || fail "the waiting rows did not render as collapsed rows that can expand: $base"

  out=$(run_board "$home" "expand:waiting:w1")
  printf '%s' "$out" | jq -e --argjson base "$base" '
    (.rows | map({key, expanded})) == [{key:"waiting:w1",expanded:"true"},{key:"waiting:w2",expanded:"false"}]
      and (.rows[0].details | contains("forge") and contains("https://example.com/o/r/pull/7"))
      and .calls == $base.calls
      and .reloads == [] and .opens == [] and .pageView == $base.pageView
  ' >/dev/null || fail "a click did not expand the row in place, or it moved or opened something: $out"

  out=$(run_board "$home" "expand:waiting:w1,expand:waiting:w1")
  printf '%s' "$out" | jq -e '.rows[0].expanded == "false" and .rows[0].details == null' >/dev/null \
    || fail "a second click did not collapse the row: $out"

  run=$(rebuild_command "$home" "$waiting"' | .waiting[0].reason = "Parked until Monday"')
  out=$(FM_HARNESS_RUN="$run" run_board "$home" "expand:waiting:w1,run,poll")
  printf '%s' "$out" | jq -e '
    (.rows[] | select(.key == "waiting:w1") | .expanded == "true" and (.details != null))
      and .reloads == []
  ' >/dev/null || fail "a live update collapsed an expanded row or reloaded the page: $out"
  pass "a click or tap on a waiting row expands it in place and a second one collapses it"
}

test_new_board_code_reaches_the_open_page_only_while_the_reader_is_idle
test_the_header_click_does_not_keep_new_board_code_out
test_a_markup_change_rewrites_the_page
test_a_click_or_tap_on_a_waiting_row_expands_it_in_place
