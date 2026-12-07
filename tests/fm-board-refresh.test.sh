#!/usr/bin/env bash
# Behavior tests for bin/fm-board-refresh.sh: the bearings board is pull only.
# Each board run (/bearings lavish) rebuilds it with the current fleet, reopens
# an ended session, publishes card checks and routes their notices; no fleet
# event, wake, steer, worker status line or watcher poll rebuilds it; and every
# open captain hold shows on the board exactly once.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# The board build reads the live state of each PR/MR a card links; keep it
# off the network.
export FM_BEARINGS_BOARD_PR_CHECK=0

REFRESH="$ROOT/bin/fm-board-refresh.sh"
BOARD="$ROOT/bin/fm-bearings-board.sh"
PRIO="$ROOT/bin/fm-board-priority.sh"
TMP_ROOT=$(fm_test_tmproot fm-board-refresh)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# A home with a fake lavish-axi that reports the board's session as open and
# records every session open, so a rebuild is observable.
make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/lavish-calls"
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    # A captain-ended session stays ended until something reopens it.
    if [ -e "$FM_HOME/lavish-ended" ] && [ "${2-}" != --reopen ]; then
      printf 'session:\n  status: ended\n'
      exit 0
    fi
    [ "${2-}" != --reopen ] || rm -f "$FM_HOME/lavish-ended"
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,status:"open",url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

in_home() {  # <home> <command...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$@"
}

# One board run, the way /bearings lavish starts it, with its output dropped.
run_board() {  # <home> [refresh args...]
  local home=$1
  shift
  in_home "$home" "$REFRESH" "$@" >/dev/null
}

build_initial_board() {  # <home>
  local home=$1
  in_home "$home" "$ROOT/bin/fm-bearings-board-payload.sh" > "$home/payload.json" || fail "payload failed"
  in_home "$home" "$BOARD" build "$home/payload.json" >/dev/null || fail "the board did not build"
}

rebuilt_count() {  # <home>
  grep -c 'rebuilt board' "$1/state/.board-refresh.log" 2>/dev/null || true
}

add_task() {  # <home> <id>
  printf 'task=%s\nrepo=alpha\nkind=ship\nwindow=x\n' "$2" > "$1/state/$2.meta"
}

# The captain closes the board: Lavish records the session as ended and a plain
# open no longer revives it.
end_session() {  # <home>
  : > "$1/lavish-open"
  : > "$1/lavish-ended"
  jq '.sessions[].status = "ended"' "$1/lavish-state/state.json" > "$1/lavish-state/state.tmp" \
    && mv "$1/lavish-state/state.tmp" "$1/lavish-state/state.json"
}

# One board run with a payload command that counts each fleet snapshot.
counted_refresh() {  # <home> <refresh args...>
  local home=$1
  shift
  if [ ! -x "$home/counted-payload" ]; then
    printf '#!/usr/bin/env bash\necho run >> "%s/payload-runs"\nexec "%s" "$@"\n' \
      "$home" "$ROOT/bin/fm-bearings-board-payload.sh" > "$home/counted-payload"
    chmod +x "$home/counted-payload"
  fi
  FM_BOARD_REFRESH_PAYLOAD="$home/counted-payload" in_home "$home" "$REFRESH" "$@" >/dev/null
}

payload_runs() {  # <home>
  if [ -f "$1/payload-runs" ]; then wc -l < "$1/payload-runs" | tr -d ' '; else echo 0; fi
}

# The current PATH less every directory holding a lavish-axi, so neither the
# fake nor a real one can be reached through it.
path_without_lavish() {
  local dir out=
  local IFS=:
  for dir in $PATH; do
    [ -n "$dir" ] && [ ! -e "$dir/lavish-axi" ] && out="$out${out:+:}$dir"
  done
  printf '%s\n' "$out"
}

test_a_run_builds_the_board_and_prints_where_it_is() {
  local home out
  home=$(make_home first-run)
  add_task "$home" t1
  out=$(in_home "$home" "$REFRESH") || fail "the first board run failed: $(cat "$home/state/.board-refresh.log" 2>&1)"
  [ -f "$home/.lavish/bearings-board.html" ] || fail "the run did not build a board"
  grep -q 't1' "$home/.lavish/bearings-board.data.js" || fail "the built board does not show the fleet"
  grep -q '^data: ' <<<"$out" || fail "the run did not print the build output: $out"
  assert_equals "1" "$(rebuilt_count "$home")" "the run did not log one rebuild"
  [ ! -e "$home/state/.board-refresh.lock" ] || fail "the run left its lock behind"
  pass "a board run builds the board, even in a home that had none, and prints the build output"
}

test_every_run_rebuilds_the_board_with_the_current_fleet() {
  local home
  home=$(make_home every-run)
  build_initial_board "$home"
  run_board "$home" || fail "first run failed"
  run_board "$home" || fail "second run failed"
  [ "$(rebuilt_count "$home")" = 2 ] || fail "an unchanged fleet was not rebuilt on request"
  add_task "$home" t1
  ! grep -q 't1' "$home/.lavish/bearings-board.data.js" || fail "a new task reached the board with no board run"
  run_board "$home" || fail "third run failed"
  [ "$(rebuilt_count "$home")" = 3 ] || fail "a run after a new task did not rebuild the board"
  grep -q 't1' "$home/.lavish/bearings-board.data.js" || fail "the rebuilt board does not show the new task"
  pass "every board run rebuilds the board with the current fleet, and nothing else does"
}

test_a_priority_change_rebuilds_the_board() {
  local home
  home=$(make_home priority)
  add_task "$home" t1
  add_task "$home" t2
  build_initial_board "$home"
  run_board "$home" || fail "baseline refresh failed"
  in_home "$home" "$PRIO" set t2 t1 || fail "set failed"
  run_board "$home" || fail "refresh after a priority change failed"
  [ "$(rebuilt_count "$home")" = 2 ] || fail "a new priority did not rebuild the board"
  pass "a stored priority change rebuilds the board"
}

test_a_held_lock_refuses_a_second_run_and_a_stale_one_is_reclaimed() {
  local home err
  home=$(make_home lock)
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  : > "$home/state/.board-refresh.pending"
  mkdir "$home/state/.board-refresh.lock"
  err=$(in_home "$home" "$REFRESH" 2>&1 >/dev/null) && fail "a run went ahead while another held the lock"
  grep -q 'another board run is under way' <<<"$err" || fail "the refusal does not say why: $err"
  [ "$(rebuilt_count "$home")" = 1 ] || fail "a refused run rebuilt the board"
  [ -d "$home/state/.board-refresh.lock" ] || fail "a refused run removed the holder's lock"
  fm_touch_epoch $(($(date +%s) - 600)) "$home/state/.board-refresh.lock"
  FM_BOARD_REFRESH_LOCK_TTL=300 run_board "$home" || fail "a run did not reclaim a stale lock"
  [ "$(rebuilt_count "$home")" = 2 ] || fail "the run that reclaimed the lock did not rebuild"
  [ ! -e "$home/state/.board-refresh.lock" ] || fail "the run left its lock behind"
  [ ! -e "$home/state/.board-refresh.pending" ] || fail "a run kept a retired refresh request file"
  pass "a held lock refuses a second run, and a stale one is reclaimed"
}

# Workers' instructions written before the board went pull only still call
# --kick-decision; the old watcher and hooks called --kick and --kick-due.
test_the_old_kick_options_do_nothing() {
  local home opt
  home=$(make_home kicks)
  add_task "$home" t1
  build_initial_board "$home"
  printf 'needs-decision [at=1]: pick\n' > "$home/state/t1.status"
  for opt in --kick --kick-due "--kick-decision $home/state/t1.status"; do
    # shellcheck disable=SC2086 # Split the option from its argument.
    counted_refresh "$home" $opt || fail "$opt failed"
  done
  sleep 0.5
  assert_equals "0" "$(payload_runs "$home")" "an old kick option took a fleet snapshot"
  [ ! -e "$home/state/.board-refresh.log" ] || fail "an old kick option did work: $(cat "$home/state/.board-refresh.log")"
  [ ! -e "$home/state/.board-refresh.pending" ] || fail "an old kick option recorded a request"
  pass "the old kick options exit at once and do nothing"
}

# Nothing but the board command rebuilds the board: a wake, a wake drain, a
# steer, a worker's status line, a captain hold, or a secondmate's change each
# leave it as it was, and the next run shows them all.
test_no_fleet_event_rebuilds_the_board() {
  local home mate
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home no-event)
  add_steerable_task "$home" t1
  build_initial_board "$home"
  counted_refresh "$home" || fail "baseline run failed"
  # shellcheck disable=SC2016
  in_home "$home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal "signal: t1" "t1"' _ "$ROOT" \
    >/dev/null 2>&1 || fail "the wake append failed"
  in_home "$home" bash "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || true
  worker_appends "$home" t1 "needs-decision [key=pick-layout]" "Which layout should the board use, grid or list?"
  steer "$home" t1 "Carry on." || fail "the steer failed"
  captain "$home" hold board-call --title "Choose the board option" \
    --reason "Ship the board option?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "hold failed"
  mate=$(make_mate_home no-event-mate "$home")
  # shellcheck disable=SC2016
  in_home "$mate" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal "signal: m1" "m1"' _ "$ROOT" \
    >/dev/null 2>&1 || fail "the secondmate wake append failed"
  worker_appends "$mate" m1 "needs-decision [key=mate-pick]" "Which colour should the mate use, red or blue?"
  sleep 1
  assert_equals "1" "$(payload_runs "$home")" "a fleet event took a fleet snapshot"
  assert_equals "1" "$(rebuilt_count "$home")" "a fleet event rebuilt the board"
  [ ! -e "$mate/.lavish/bearings-board.html" ] || fail "a secondmate event built a board in its own home"
  ! grep -q 'board-call' "$home/.lavish/bearings-board.data.js" || fail "a hold reached the board with no board run"
  counted_refresh "$home" || fail "the next run failed"
  grep -q 'board-call' "$home/.lavish/bearings-board.data.js" || fail "the next run does not show the hold"
  assert_equals "status.t1.pick-layout" "$(board_call_keys "$home" pick-layout)" "the next run does not show the worker's question"
  pass "no fleet event rebuilds the board, and the next board run shows them all"
}

test_a_run_reopens_an_ended_session_and_url_reopens_without_a_rebuild() {
  local home
  home=$(make_home ended)
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  end_session "$home"
  add_task "$home" t1
  run_board "$home" || fail "a run for an ended session failed: $(tail -3 "$home/state/.board-refresh.log")"
  [ -s "$home/lavish-open" ] || fail "the run did not reopen the ended session"
  grep -q 't1' "$home/.lavish/bearings-board.data.js" || fail "the reopened board misses the change made while it was ended"
  assert_equals "2" "$(rebuilt_count "$home")" "the run for an ended session did not rebuild"
  end_session "$home"
  add_task "$home" t2
  in_home "$home" "$BOARD" url >/dev/null 2>"$home/url.err" || fail "url failed: $(cat "$home/url.err")"
  grep -q 'reopened: yes' "$home/url.err" || fail "url did not reopen the board: $(cat "$home/url.err")"
  sleep 0.5
  assert_equals "2" "$(rebuilt_count "$home")" "url rebuilt the board"
  ! grep -q 't2' "$home/.lavish/bearings-board.data.js" || fail "url rebuilt the board data"
  pass "a board run reopens an ended session with the current fleet, and url reopens it without a rebuild"
}

test_lavish_axi_is_found_without_it_on_path_or_retried_later() {
  local home bare
  home=$(make_home lavish-path)
  build_initial_board "$home"
  mkdir -p "$home/lavishbin"
  mv "$home/fakebin/lavish-axi" "$home/lavishbin/lavish-axi"
  bare=$(path_without_lavish)
  [ -n "$bare" ] || fail "could not build a PATH without lavish-axi"
  PATH="$home/lavishbin:$bare" counted_refresh "$home" || fail "refresh with lavish-axi on PATH failed"
  assert_equals "1" "$(rebuilt_count "$home")" "the baseline refresh did not rebuild"
  add_task "$home" t1
  PATH="$bare" counted_refresh "$home" || fail "a refresh started without lavish-axi on PATH failed"
  assert_equals "2" "$(rebuilt_count "$home")" "a refresh without lavish-axi on PATH did not find it where it was before"
  rm -f "$home/state/.board-refresh.lavish-dir"
  add_task "$home" t2
  PATH="$bare" counted_refresh "$home" && fail "a refresh with no lavish-axi reported success"
  assert_equals "2" "$(payload_runs "$home")" "a fleet snapshot was taken with no way to show it"
  grep -q 'lavish-axi is not on PATH' "$home/state/.board-refresh.log" || fail "the missing lavish-axi was not logged"
  PATH="$home/lavishbin:$bare" counted_refresh "$home" || fail "the run with lavish-axi back failed"
  assert_equals "3" "$(rebuilt_count "$home")" "the run with lavish-axi back did not rebuild"
  grep -q 't2' "$home/.lavish/bearings-board.data.js" || fail "the retried board misses the change"
  pass "lavish-axi is found where an earlier board run saw it, and a run without it can be run again later"
}

# A home on the tasks-axi backend, so captain holds go through the real owner.
make_hold_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_fake_exit0 "$home/fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

captain() {  # <home> <fm-captain-hold args...>
  local home=$1
  shift
  in_home "$home" env REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" "$@"
}

test_a_captain_hold_and_its_answer_show_on_the_next_run() {
  local home decision
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home hold-run)
  decision="$home/decision.txt"
  printf 'go\n' > "$decision"
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  captain "$home" hold board-call --title "Choose the board option" \
    --reason "Ship the board option?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "hold failed"
  run_board "$home" || fail "the run after the hold failed"
  grep -q 'board-call' "$home/.lavish/bearings-board.data.js" || fail "the new hold has no card"
  captain "$home" answer board-call --decision-file "$decision" >/dev/null || fail "answer failed"
  assert_equals "2" "$(rebuilt_count "$home")" "a hold or its answer rebuilt the board"
  run_board "$home" || fail "the run after the answer failed"
  assert_equals "" "$(board_call_keys "$home" board-call)" "an answered hold stayed on the board"
  pass "a captain hold and its answer each show on the next board run, and the answered card drops off"
}

test_every_open_captain_hold_has_exactly_one_board_row() {
  local home i keys
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home completeness)
  for i in 1 2 3; do
    captain "$home" hold "call-$i" --title "Question $i" --reason "Pick option $i?" --repo sample --option yes=Yes --option no=No --no-link \
      >/dev/null || fail "hold $i failed"
  done
  captain "$home" hold dated-call --title "A dated call" --reason "Decide the dated call?" \
    --repo sample --option yes=Yes --option no=No --no-link --until 2099-01-01 >/dev/null || fail "dated hold failed"
  in_home "$home" env FM_BEARINGS_DECISIONS=2 "$ROOT/bin/fm-bearings-board-payload.sh" \
    > "$home/payload.json" || fail "payload failed"
  keys=$(jq -r '[.captains_call[]? | .key | select(test("call"))] | sort | join(",")' "$home/payload.json")
  assert_equals "call-1,call-2,call-3" "$keys" "every open undated captain hold must show exactly once as a call"
  # A call the captain deferred to a date waits on that date: one Waiting row
  # naming it, never a call card and never charted (bin/fm-bearings-board-payload.sh).
  assert_equals "1" "$(jq '[.waiting[]? | select(.key == "dated-call")] | length' "$home/payload.json")" \
    "a dated captain hold must be one waiting row"
  jq -e '.waiting[] | select(.key == "dated-call") | .reason | test("until 2099-01-01")' "$home/payload.json" >/dev/null \
    || fail "the waiting dated hold does not show its date"
  assert_equals "0" "$(jq '[.charted[]? | select(.id | test("call"))] | length' "$home/payload.json")" \
    "a captain hold was charted as a gate instead of shown"
  assert_equals "0" "$(jq '[.waiting[]? | select(.key | test("^call-"))] | length' "$home/payload.json")" \
    "an undated captain hold waits instead of showing as a call"
  pass "every open captain hold has exactly one board row past the decision cap, a dated one waiting with its date"
}

test_a_failed_build_is_logged_and_the_next_run_tries_again() {
  local home
  home=$(make_home failing)
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  cp "$home/fakebin/lavish-axi" "$home/lavish-axi.good"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$home/fakebin/lavish-axi"
  run_board "$home" 2>/dev/null && fail "a refused build reported success"
  grep -q 'board build refused' "$home/state/.board-refresh.log" || fail "the refusal was not logged"
  run_board "$home" 2>/dev/null && fail "a second refused build reported success"
  assert_equals "2" "$(grep -c 'board build refused' "$home/state/.board-refresh.log")" \
    "the second run did not try the build again"
  cp "$home/lavish-axi.good" "$home/fakebin/lavish-axi"
  run_board "$home" || fail "the run after the fault cleared failed"
  assert_equals "2" "$(rebuilt_count "$home")" "the run after the fault cleared did not rebuild"
  pass "a failed build is logged and the next board run tries again"
}

test_a_refused_payload_is_kept_and_its_reason_logged() {
  local home kept
  home=$(make_home refused-kept)
  build_initial_board "$home"
  run_board "$home" || fail "baseline refresh failed"
  # The real fleet snapshot plus a card without a type or repo.
  printf '#!/usr/bin/env bash
"%s" "$@" | jq -c %s
' "$ROOT/bin/fm-bearings-board-payload.sh" \
    "'.captains_call += [{\"key\":\"typeless-card\",\"title\":\"Typeless\",\"options\":[]}]'" \
    > "$home/broken-payload"
  chmod +x "$home/broken-payload"
  add_task "$home" t1
  FM_BOARD_REFRESH_PAYLOAD="$home/broken-payload" in_home "$home" "$REFRESH" \
    && fail "a refused build reported success"
  grep -q 'board build refused: .*captains_call\[[0-9]*\] (key "typeless-card"): missing required field "type"' \
    "$home/state/.board-refresh.log" || fail "the refusal log did not name the card and field: $(cat "$home/state/.board-refresh.log")"
  kept="$home/state/.board-refresh.refused.json"
  [ -f "$kept" ] || fail "the refused payload was not kept"
  [ "$(stat -c %a "$kept")" = 600 ] || fail "the refused payload is not mode 0600"
  jq -e '.captains_call[] | select(.key == "typeless-card")' "$kept" >/dev/null \
    || fail "the kept payload is not the refused one"

  # A later refusal replaces the older payload.
  add_task "$home" t2
  FM_BOARD_REFRESH_PAYLOAD="$home/broken-payload" in_home "$home" "$REFRESH" \
    && fail "a second refused build reported success"
  jq -e '[.. | strings | select(. == "t2")] | length > 0' "$kept" >/dev/null \
    || fail "a later refusal did not replace the kept payload"
  [ "$(stat -c %a "$kept")" = 600 ] || fail "the replaced payload is not mode 0600"
  [ "$(find "$home/state" -maxdepth 1 -name '.board-refresh.payload.*' | wc -l)" = 0 ] \
    || fail "a refused payload temp file was left behind"
  pass "a refused payload is kept privately and its reason logged"
}

card_keys() {  # <payload> <group> <pattern>
  jq -r --arg g "$2" --arg re "$3" '[.[$g][]? | (.key // .id) | select(test($re))] | join(",")' "$1"
}

payload() {  # <home> <out>
  in_home "$1" "$ROOT/bin/fm-bearings-board-payload.sh" > "$2" || fail "payload failed"
}

# A task whose terminal is a stubbed tmux pane, so fm-send can steer it.
add_steerable_task() {  # <home> <id>
  fm_write_meta "$1/state/$2.meta" "task=$2" "repo=alpha" "kind=ship" "window=sess:fm-$2" "harness=claude"
}

steer() {  # <home> <task> <text> [fm-send option...]
  local home=$1 task=$2 text=$3
  shift 3
  in_home "$home" env FM_SEND_SETTLE=0 "$ROOT/bin/fm-send.sh" "$task" "$@" "$text" >/dev/null 2>&1
}

test_a_marked_steer_that_hands_a_decision_to_its_worker_moves_the_card_to_waiting() {
  local home later
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home handed-steer)
  add_steerable_task "$home" t1
  captain "$home" hold board-call --title "Choose the board option" \
    --reason "Ship the board option?" --repo sample --option yes=Yes --option no=No --no-link --origin t1 >/dev/null || fail "hold failed"
  build_initial_board "$home"
  run_board "$home" || fail "baseline refresh failed"
  sleep 1.1
  steer "$home" t1 "Keep board-call held: the captain decides." --handoff-key board-call || fail "the wait steer failed"
  payload "$home" "$home/wait.json"
  assert_equals "board-call" "$(card_keys "$home/wait.json" captains_call board-call)" \
    "a steer telling the worker to wait for the captain took the card away"
  steer "$home" t1 "Relaying a page note on another thread; carry on." || fail "the unrelated steer failed"
  payload "$home" "$home/other.json"
  assert_equals "board-call" "$(card_keys "$home/other.json" captains_call board-call)" \
    "a steer that does not name the decision took the card away"
  steer "$home" t1 "The captain chose option two for board-call; go ahead and ship it." || fail "the unmarked steer failed"
  payload "$home" "$home/unmarked.json"
  assert_equals "board-call" "$(card_keys "$home/unmarked.json" captains_call board-call)" \
    "a steer that only names the decision without the hand-off marker took the card away"
  steer "$home" t1 "Go ahead and ship option two." --handoff-key board-call || fail "the answering steer failed"
  run_board "$home" || fail "the run after the steer failed"
  grep -q 'With t1 since' "$home/.lavish/bearings-board.data.js" || fail "the open board does not show the handed decision as waiting on t1"
  payload "$home" "$home/handed.json"
  assert_equals "" "$(card_keys "$home/handed.json" captains_call board-call)" "a decision handed to its worker stayed a Captain's Call card"
  assert_equals "board-call" "$(card_keys "$home/handed.json" waiting board-call)" "a decision handed to its worker is not shown waiting"
  later=$(( $(date +%s) + 5 ))
  printf 'needs-decision [at=%s]: board-call needs a fresh pick between the two layouts\n' "$later" >> "$home/state/t1.status"
  payload "$home" "$home/again.json"
  assert_equals "board-call" "$(card_keys "$home/again.json" captains_call '^board-call$')" \
    "a fresh question from the worker did not bring the decision back as a card"
  pass "a steer marked as handing a decision to its worker moves the card to waiting until the worker asks again"
}

test_a_board_reconcile_request_moves_the_card_to_waiting_at_once() {
  local home
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home reconcile)
  captain "$home" hold board-call --title "Choose the board option" \
    --reason "Ship the board option?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "hold failed"
  build_initial_board "$home"
  run_board "$home" || fail "baseline refresh failed"
  sleep 1.1
  captain "$home" bind board-src >/dev/null || fail "bind failed"
  printf 'board-call\n' | captain "$home" reconcile-requests --source-id board-src \
    --source "captured board result" >/dev/null || fail "the reconcile request failed"
  run_board "$home" || fail "the run after the reconcile request failed"
  grep -q 'Marked out of date on the board' "$home/.lavish/bearings-board.data.js" \
    || fail "the open board does not show the out-of-date decision as waiting"
  payload "$home" "$home/after.json"
  assert_equals "" "$(card_keys "$home/after.json" captains_call board-call)" "a card marked out of date stayed a Captain's Call card"
  pass "a reconcile request from the board moves the card to waiting on the next board run"
}

test_an_answered_hold_ranked_first_never_returns_as_a_card() {
  local home decision
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home answered-ranked)
  decision="$home/decision.txt"
  printf 'go\n' > "$decision"
  captain "$home" hold board-call --title "Choose the board option" \
    --reason "Ship the board option?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "hold failed"
  captain "$home" hold other-call --title "Choose the name" \
    --reason "Pick the public name?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "second hold failed"
  captain "$home" answer board-call --decision-file "$decision" >/dev/null || fail "answer failed"
  in_home "$home" "$PRIO" set board-call other-call >/dev/null || fail "set failed"
  payload "$home" "$home/after.json"
  assert_equals "" "$(card_keys "$home/after.json" captains_call board-call)" "an answered hold ranked first came back as a card"
  assert_equals "" "$(card_keys "$home/after.json" waiting board-call)" "an answered hold ranked first came back as a waiting row"
  assert_equals "other-call" "$(card_keys "$home/after.json" captains_call call)" "the open hold is not the only card"
  pass "an answered hold stays off the board even when the stored priority ranks it first"
}

# A held task closed straight to done (a reconcile close, not an answer) keeps
# its hold marker on the done line; the stored priority still naming it first
# must not bring it back as a card, on the payload or on the open board.
test_a_done_task_ranked_first_never_renders_as_a_card() {
  local home
  [ -n "$TASKS_AXI_BIN" ] || { pass "skip: tasks-axi not found"; return; }
  home=$(make_hold_home done-ranked)
  captain "$home" hold done-call --title "Post the held comments" \
    --reason "Post the held set?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "hold failed"
  captain "$home" hold other-call --title "Choose the name" \
    --reason "Pick the public name?" --repo sample --option yes=Yes --option no=No --no-link >/dev/null || fail "second hold failed"
  build_initial_board "$home"
  in_home "$home" env REAL_TASKS_AXI="$TASKS_AXI_BIN" "$ROOT/bin/fm-tasks-axi.sh" 'done' done-call >/dev/null \
    || fail "the held task could not be closed as done"
  grep -q '^- \[x\] done-call .*(hold: ' "$home/data/backlog.md" \
    || fail "the done task did not keep its hold marker, so this test no longer covers that case"
  in_home "$home" "$PRIO" set done-call other-call >/dev/null || fail "set failed"
  run_board "$home" || fail "the refresh failed"
  payload "$home" "$home/after.json"
  assert_equals "" "$(card_keys "$home/after.json" captains_call done-call)" "a done task ranked first came back as a card"
  assert_equals "" "$(card_keys "$home/after.json" waiting done-call)" "a done task ranked first came back as a waiting row"
  assert_equals "other-call" "$(card_keys "$home/after.json" captains_call call)" "the open hold is not the only card"
  grep -q 'other-call' "$home/.lavish/bearings-board.data.js" || fail "the open board lost the open hold"
  ! grep -q 'done-call' "$home/.lavish/bearings-board.data.js" || fail "the open board still carries the done task"
  pass "a done task stays off the board even when the stored priority ranks it first"
}

# A secondmate home has no board; its decisions show on the parent's board, so
# its record changes must refresh that board.
make_mate_home() {  # <name> <parent> [route]
  local mate
  mate=$(make_home "$1")
  if [ "${3:-local}" = local ]; then
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$2" > "$mate/.fm-secondmate-parent"
  else
    printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=box\n' > "$mate/.fm-secondmate-parent"
  fi
  printf '%s\n' "$mate"
}

# Scaffold a real brief for <task> in <home> and print its status command,
# filled the way a worker fills it, with <state> and <note> in place.
worker_status_command() {  # <home> <task> <state> <note>
  local cmd
  rm -rf "${1:?}/data/$2"
  in_home "$1" "$ROOT/bin/fm-brief.sh" "$2" alpha --mode local-only >/dev/null 2>&1 \
    || fail "brief scaffold failed"
  # shellcheck disable=SC2016 # Match literal backticks in the generated brief.
  cmd=$(sed -n '/`echo "{state}/s/.*`\(echo .*\)`.*/\1/p' "$1/data/$2/brief.md" | head -1)
  [ -n "$cmd" ] || fail "the brief carries no status command"
  cmd=${cmd//\{state\}/$3}
  cmd=${cmd//<epoch>/$(date +%s)}
  printf '%s\n' "${cmd//\{one short line\}/$4}"
}

# Run a worker's filled status command the way a worker does: a plain shell
# with no FM_HOME or state overrides, only this test's tool stubs.
worker_appends() {  # <home> <task> <state> <note>
  local cmd
  cmd=$(worker_status_command "$@")
  PATH="$1/fakebin:$PATH" LAVISH_AXI_STATE_DIR="$1/lavish-state" \
    FM_PROCEVENT_CLAIM_ROOT="$1/procevent-claims" \
    bash -c "$cmd" || fail "the worker status command failed"
}

# The Captain's Call keys on the open board, read from its data file.
board_call_keys() {  # <home> <pattern>
  sed -n 's/^[^{]*\({.*}\)[^}]*$/\1/p' "$1/.lavish/bearings-board.data.js" \
    | jq -r --arg re "$2" '[.captains_call[]? | (.key // .id) | select(test($re))] | join(",")'
}

test_a_decision_re_raised_after_its_answer_returns_on_the_next_run() {
  local home
  home=$(make_hold_home re-raise)
  add_steerable_task "$home" t1
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  worker_appends "$home" t1 "needs-decision [key=pick-layout]" "Which layout should the board use, grid or list?"
  run_board "$home" || fail "the run after the question failed"
  assert_equals "status.t1.pick-layout" "$(board_call_keys "$home" pick-layout)" "the worker's question is not on Captain's Call"
  steer "$home" t1 "The captain chose the grid layout." --resolve-key pick-layout || fail "the answering steer failed"
  run_board "$home" || fail "the run after the answer failed"
  assert_equals "" "$(board_call_keys "$home" pick-layout)" "the answered question stayed on Captain's Call"
  sleep 1.1
  worker_appends "$home" t1 "needs-decision [key=pick-layout]" "How many grid columns should the board use, two or three?"
  run_board "$home" || fail "the run after the re-raised question failed"
  assert_equals "status.t1.pick-layout" "$(board_call_keys "$home" pick-layout)" \
    "the re-raised question is missing from Captain's Call"
  grep -q 'grid columns' "$home/.lavish/bearings-board.data.js" \
    || fail "the board does not show the re-raised question's new text"
  pass "a decision a worker re-raises seconds after its answer is back on Captain's Call at the next board run"
}

test_new_board_code_is_installed_with_an_unchanged_fleet() {
  local home tmpl
  home=$(make_home new-code)
  build_initial_board "$home"
  run_board "$home" || fail "baseline run failed"
  cp "$home/.lavish/bearings-board.app.js" "$home/old-app.js"
  tmpl="$home/template.html"
  awk '{ print } $0 == "<script>" { print "/* a newer board code */" }' \
    "$ROOT/.agents/skills/bearings/assets/board-template.html" > "$tmpl"
  FM_BEARINGS_BOARD_TEMPLATE="$tmpl" run_board "$home" || fail "run with new board code failed"
  cmp -s "$home/old-app.js" "$home/.lavish/bearings-board.app.js" \
    && fail "the run did not install the new board code"
  pass "new board code is installed on the next board run even when the fleet has not moved"
}

# A home that carries its own Firstmate code, as the main home does, has its
# board built by that code alone. A board run started from another code root,
# such as an older or newer checkout, must not rewrite the board page with its own template: Lavish reloads the whole
# board, and every page frame in it, whenever that file changes.
make_code_home() {  # <name>
  local home
  home=$(make_home "$1")
  cp -R "$ROOT/bin" "$home/bin"
  mkdir -p "$home/.agents/skills"
  cp -R "$ROOT/.agents/skills/bearings" "$home/.agents/skills/bearings"
  awk '{ print } $0 == "<body>" { print "<!-- this home'"'"'s own board code -->" }' \
    "$ROOT/.agents/skills/bearings/assets/board-template.html" > "$home/template.tmp"
  mv "$home/template.tmp" "$home/.agents/skills/bearings/assets/board-template.html"
  printf '%s\n' "$home"
}

test_a_home_board_is_built_by_its_own_code_whoever_asks() {
  local parent
  parent=$(make_code_home code-parent)
  in_home "$parent" "$parent/bin/fm-bearings-board-payload.sh" > "$parent/payload.json" || fail "payload failed"
  in_home "$parent" "$parent/bin/fm-bearings-board.sh" build "$parent/payload.json" >/dev/null \
    || fail "the board did not build"
  grep -q "this home's own board code" "$parent/.lavish/bearings-board.html" \
    || fail "the fixture board does not carry its home's own markup"
  in_home "$parent" "$parent/bin/fm-board-refresh.sh" >/dev/null || fail "baseline run failed"
  cp "$parent/.lavish/bearings-board.html" "$parent/page-before.html"
  cp "$parent/.lavish/bearings-board.app.js" "$parent/app-before.js"
  add_task "$parent" t1
  run_board "$parent" || fail "a run from another code root failed"
  assert_equals "2" "$(rebuilt_count "$parent")" "a run from another code root did not rebuild the board"
  grep -q 't1' "$parent/.lavish/bearings-board.data.js" || fail "the run did not read the fleet"
  cmp -s "$parent/page-before.html" "$parent/.lavish/bearings-board.html" \
    || fail "a run from another code root rewrote the board page, which reloads every page in it"
  cmp -s "$parent/app-before.js" "$parent/.lavish/bearings-board.app.js" \
    || fail "a run from another code root replaced the board code"
  pass "a home's board is built by its own code, whichever code root runs the board command"
}

# The captain reads the board while away instead of chat, so an active away
# window must not freeze it. A chat bearings read still asks for the return first.
test_the_board_rebuilds_during_an_active_away_window() {
  local home rc=0
  home=$(make_home away)
  build_initial_board "$home"
  run_board "$home" || fail "baseline refresh failed"
  printf 'mode=away\n' > "$home/state/.afk"
  printf 'entered_epoch=1\n' > "$home/state/.afk-contract"
  add_task "$home" t1
  run_board "$home" || fail "the refresh failed during an active away window: $(tail -3 "$home/state/.board-refresh.log")"
  [ "$(rebuilt_count "$home")" = 2 ] || fail "the board was not rebuilt during an active away window"
  grep -q 't1' "$home/.lavish/bearings-board.data.js" || fail "the board built during the away window misses the new task"
  in_home "$home" "$ROOT/bin/fm-bearings-snapshot.sh" --json >/dev/null 2>&1 || rc=$?
  assert_equals "3" "$rc" "a chat bearings read did not still ask for the return first"
  pass "the board rebuilds during an active away window while a chat bearings read still refuses"
}

# A home whose payload fails while $home/payload-fail exists, carries the
# Captain's Call cards set_calls last named, and whose fm-send is a stub that
# records each message and exits with $home/send-status (0 if absent).
make_notify_home() {  # <name> <with-board-keeper: 0|1>
  local home
  home=$(make_home "$1")
  build_initial_board "$home"
  cat > "$home/flaky-payload" <<SH
#!/usr/bin/env bash
[ ! -e "$home/payload-fail" ] || exit 1
[ ! -e "$home/calls.json" ] || set -- --copy "$home/calls.json" "\$@"
FM_BEARINGS_BOARD_PR_CHECK=0 exec "$ROOT/bin/fm-bearings-board-payload.sh" "\$@"
SH
  cat > "$home/send-stub" <<SH
#!/usr/bin/env bash
{ printf 'FM_HOME=%s\\n' "\$FM_HOME"; printf '%s\\n' "\$@"; printf -- '--\\n'; } >> "$home/sends"
exit "\$(cat "$home/send-status" 2>/dev/null || echo 0)"
SH
  chmod +x "$home/flaky-payload" "$home/send-stub"
  if [ "$2" = 1 ]; then
    printf -- '- board-keeper - Keeps the bearings board healthy. (home: %s/keeper; scope: the board; projects: firstmate; added 2026-11-18)\n' \
      "$TMP_ROOT" > "$home/data/secondmates.md"
  fi
  printf '%s\n' "$home"
}

notify_refresh() {  # <home> -> the refresh exit status
  local home=$1
  FM_BOARD_REFRESH_PAYLOAD="$home/flaky-payload" FM_BOARD_REFRESH_SEND="$home/send-stub" \
    in_home "$home" "$REFRESH" >/dev/null
}

sends() {  # <home>
  if [ -f "$1/sends" ]; then grep -c '^--$' "$1/sends"; else echo 0; fi
}

failure_notices() {  # <home>
  if [ -f "$1/sends" ]; then grep -c '^The bearings board build is failing\.$' "$1/sends"; else echo 0; fi
}

# The board's Captain's Call becomes one merge card per <key>.
set_calls() {  # <home> <key...>
  local home=$1
  shift
  jq -n '{captains_call_extra: [$ARGS.positional[] | {key: ., type: "merge", repo: "widgets",
    title: ("Merge " + .), risk: "low", pr_url: "https://github.com/acme/widgets/pull/7",
    options: [{value: "merge", label: "Merge"}]}]}' --args "$@" > "$home/calls.json"
}

# The last message sent, less its trailing separator.
last_send() {  # <home>
  awk '/^--$/ { last = cur; cur = ""; next } { cur = cur $0 "\n" } END { printf "%s", last }' "$1/sends"
}

# Age the last Captain's Call send past the default window, as if the last
# message board-keeper was sent went out an hour ago.
age_last_call_send() {  # <home>
  fm_touch_epoch $(($(date +%s) - 3600)) "$1/state/.board-refresh.calls"
}

# The JSON the open board was last built from.
extract_board_data() {  # <home>
  sed -e '1s/^window\.FM_BEARINGS_BOARD_DATA = //' -e '$s/;$//' "$1/.lavish/bearings-board.data.js"
}

test_a_failure_episode_tells_board_keeper_once() {
  local home
  home=$(make_notify_home notify-once 1)
  : > "$home/payload-fail"
  notify_refresh "$home" && fail "a failed payload reported success"
  notify_refresh "$home" && fail "a second failed payload reported success"
  assert_equals "1" "$(failure_notices "$home")" "two failures in one episode did not send exactly one notice"
  grep -qx 'board-keeper' "$home/sends" || fail "the notice did not go to board-keeper: $(cat "$home/sends")"
  grep -qx "FM_HOME=$home" "$home/sends" || fail "the notice was not sent from this home"
  grep -q '^[0-9TZ:-]* payload generation failed$' "$home/sends" || fail "the notice lacks the failure line: $(cat "$home/sends")"
  grep -qx 'The bearings board build is failing.' "$home/sends" || fail "the notice lacks its sentence"
  rm -f "$home/payload-fail"
  notify_refresh "$home" || fail "the recovering build failed: $(tail -3 "$home/state/.board-refresh.log")"
  : > "$home/payload-fail"
  notify_refresh "$home" && fail "a failed payload after recovery reported success"
  assert_equals "2" "$(failure_notices "$home")" "a failure after a successful build did not send a new notice"
  pass "a failure episode tells board-keeper once, and a failure after a success is news again"
}

test_no_notice_without_a_board_keeper_route() {
  local home
  home=$(make_notify_home notify-none 0)
  : > "$home/payload-fail"
  notify_refresh "$home" && fail "a failed payload reported success"
  printf -- '- other-mate - Does other work. (home: %s/other; scope: other; projects: firstmate; added 2026-11-18)\n' \
    "$TMP_ROOT" > "$home/data/secondmates.md"
  notify_refresh "$home" && fail "a failed payload reported success"
  assert_equals "0" "$(sends "$home")" "a notice was sent with no board-keeper route"
  grep -q 'payload generation failed' "$home/state/.board-refresh.log" || fail "the failure was not logged"
  pass "no notice is sent without a board-keeper route"
}

test_a_failing_send_never_changes_the_build_result() {
  local home rc
  home=$(make_notify_home notify-send-fails 1)
  printf '7\n' > "$home/send-status"
  : > "$home/payload-fail"
  rc=0; notify_refresh "$home" || rc=$?
  assert_equals "1" "$rc" "a failing send changed the failed build's result"
  assert_equals "1" "$(sends "$home")" "the failing send was not attempted"
  rm -f "$home/payload-fail"
  rc=0; notify_refresh "$home" || rc=$?
  assert_equals "0" "$rc" "the build after a failing send did not succeed"
  pass "a failing send never changes the build result"
}

test_a_captain_call_change_tells_board_keeper_once() {
  local home msg
  home=$(make_notify_home calls-change 1)
  set_calls "$home" call-a call-b
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  assert_equals "1" "$(sends "$home")" "the first rebuild did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'board-keeper' <<<"$msg" || fail "the message did not go to board-keeper: $msg"
  grep -qx "FM_HOME=$home" <<<"$msg" || fail "the message was not sent from this home"
  grep -qx 'Joined: call-a call-b' <<<"$msg" || fail "the first message does not name every key as joined: $msg"
  grep -qx 'Left: none' <<<"$msg" || fail "the first message names keys that left: $msg"
  notify_refresh "$home" || fail "the unchanged rebuild failed"
  assert_equals "1" "$(sends "$home")" "an unchanged Captain's Call sent a message"
  set_calls "$home" call-b call-c
  age_last_call_send "$home"
  notify_refresh "$home" || fail "the changed rebuild failed"
  assert_equals "2" "$(sends "$home")" "a changed Captain's Call did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'Joined: call-c' <<<"$msg" || fail "the message does not name the key that joined: $msg"
  grep -qx 'Left: call-a' <<<"$msg" || fail "the message does not name the key that left: $msg"
  notify_refresh "$home" || fail "the second unchanged rebuild failed"
  assert_equals "2" "$(sends "$home")" "an unchanged Captain's Call after a change sent a message"
  pass "a rebuild tells board-keeper once when the Captain's Call changes and never when it does not"
}

test_a_call_flap_inside_the_window_sends_nothing() {
  local home
  home=$(make_notify_home calls-flap 1)
  set_calls "$home" call-a call-b
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  assert_equals "1" "$(sends "$home")" "the first rebuild did not send exactly one message"
  set_calls "$home" call-a call-b call-c
  notify_refresh "$home" || fail "the rebuild with call-c failed"
  assert_equals "1" "$(sends "$home")" "a change inside the window was sent at once"
  set_calls "$home" call-a call-b
  notify_refresh "$home" || fail "the rebuild without call-c failed"
  age_last_call_send "$home"
  notify_refresh "$home" || fail "the rebuild after the window failed"
  assert_equals "1" "$(sends "$home")" "a key that joined and left inside the window was sent"
  pass "a Captain's Call key that joins and leaves inside the window sends nothing"
}

test_a_net_call_change_after_the_window_sends_one_message_with_only_the_net_keys() {
  local home msg
  home=$(make_notify_home calls-net 1)
  set_calls "$home" call-a call-b
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  set_calls "$home" call-a call-c call-d
  notify_refresh "$home" || fail "the first changed rebuild failed"
  set_calls "$home" call-a call-c
  notify_refresh "$home" || fail "the second changed rebuild failed"
  assert_equals "1" "$(sends "$home")" "a change inside the window was sent at once"
  age_last_call_send "$home"
  notify_refresh "$home" || fail "the rebuild after the window failed"
  assert_equals "2" "$(sends "$home")" "the net change after the window did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'Joined: call-c' <<<"$msg" || fail "the message does not name only the net key that joined: $msg"
  grep -qx 'Left: call-b' <<<"$msg" || fail "the message does not name only the net key that left: $msg"
  notify_refresh "$home" || fail "the rebuild after the send failed"
  assert_equals "2" "$(sends "$home")" "a change already sent was sent again"
  pass "a net Captain's Call change after the window sends one message naming only the net keys"
}

# A change that waits for the window must still go out on a later board run,
# even one whose fleet has not moved since.
test_a_pending_call_change_survives_until_the_window_passes() {
  local home msg
  home=$(make_notify_home calls-pending 1)
  set_calls "$home" call-a
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  set_calls "$home" call-a call-b
  notify_refresh "$home" || fail "the changed rebuild failed"
  notify_refresh "$home" || fail "the rebuild inside the window failed"
  assert_equals "1" "$(sends "$home")" "a change inside the window was sent at once"
  age_last_call_send "$home"
  notify_refresh "$home" || fail "the run after the window failed"
  assert_equals "2" "$(sends "$home")" "the change waiting for the window was lost"
  msg=$(last_send "$home")
  grep -qx 'Joined: call-b' <<<"$msg" || fail "the waiting change does not name the key that joined: $msg"
  grep -qx 'Left: none' <<<"$msg" || fail "the waiting change names keys that left: $msg"
  pass "a Captain's Call change waiting for the window survives later passes and goes out after it"
}

# The real case: main held mr870-ali-fixes and aegis-app-4132 with their choices
# only in the reason text, so build moved both cards into cards to fix; the
# notice named them as joined although the captain could not answer them.
test_a_card_held_back_into_cards_to_fix_never_joins() {
  local home msg
  home=$(make_notify_home calls-to-fix 1)
  jq -n '{captains_call_extra: (
      [{key: "call-a", type: "merge", repo: "widgets", title: "Merge call-a", risk: "low",
        pr_url: "https://github.com/acme/widgets/pull/7", options: [{value: "merge", label: "Merge"}]}]
      + [ ("mr870-ali-fixes", "aegis-app-4132") as $k
          | {key: $k, type: "decision", repo: null, title: ("Decide " + $k),
             question: "May I discard the old local copy (a) or keep it (b)?",
             options: [{value: "a", label: "Discard"}, {value: "b", label: "Keep"}],
             options_inferred: true, no_link: true} ])}' > "$home/calls.json"
  notify_refresh "$home" || fail "the rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  grep -q $'\tmr870-ali-fixes\t' "$home/state/board-cards-to-fix" \
    || fail "the setup did not hold mr870-ali-fixes back into cards to fix"
  grep -q $'\taegis-app-4132\t' "$home/state/board-cards-to-fix" \
    || fail "the setup did not hold aegis-app-4132 back into cards to fix"
  assert_equals "1" "$(sends "$home")" "the rebuild did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'Joined: call-a' <<<"$msg" || fail "the notice counts cards held back into cards to fix: $msg"
  pass "a card held back into cards to fix never joins Captain's Call in the notice"
}

# The live case: the bearings board filed runner-image's card under Broken
# because it names PR 91 without linking it, yet main's cards to fix stayed
# empty and runner-image, which owns the card, was never told.
BROKEN_KEY="runner-image.captain-hold-runner-nix-lock-denied-rollout-1"

write_broken() {  # <home> <as_of> <version>
  jq -n --arg at "$2" --arg v "$3" --arg k "$BROKEN_KEY" '{as_of: $at, cards: [
      {key: $k, reason: "no link for PR 91", owner_home_id: "runner-image", version: $v},
      {key: "main.captain-hold-own-card-1", reason: "raw report path in the text",
       owner_home_id: "main", version: "m1"}]}' > "$1/state/board-broken.json"
}

broken_notices() {  # <home>
  if [ -f "$1/sends" ]; then grep -c "^Card: $BROKEN_KEY " "$1/sends"; else echo 0; fi
}

test_a_broken_card_another_home_holds_reaches_cards_to_fix_and_that_home_once() {
  local home data msg
  home=$(make_notify_home broken-route 0)
  write_broken "$home" "$(date -u +%FT%TZ)" v1
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  data=$(extract_board_data "$home")
  jq -e --arg k "$BROKEN_KEY" '[.cards_to_fix[]? | select(.key == $k)]
      == [{key: $k, task: $k, problem: "no link for PR 91", home: "runner-image", version: "v1"}]' \
    <<<"$data" >/dev/null || fail "the broken card is not in the board's cards to fix with its reason and home: $(jq -c '.cards_to_fix' <<<"$data")"
  grep -qxF "$BROKEN_KEY"$'\t'"$BROKEN_KEY"$'\tno link for PR 91\trunner-image' "$home/state/board-cards-to-fix" \
    || fail "the home's cards-to-fix record does not name the card with its reason and home: $(cat "$home/state/board-cards-to-fix" 2>&1)"
  assert_equals "1" "$(broken_notices "$home")" "the first rebuild did not send exactly one notice"
  msg=$(last_send "$home")
  grep -qx 'runner-image' <<<"$msg" || fail "the notice did not go to runner-image: $msg"
  grep -qx "FM_HOME=$home" <<<"$msg" || fail "the notice was not sent through this home: $msg"
  grep -qx 'Fault: no link for PR 91' <<<"$msg" || fail "the notice does not carry the reason: $msg"
  if grep -qx 'main' "$home/sends"; then fail "a main-owned fault was sent as a home notice: $(cat "$home/sends")"; fi
  notify_refresh "$home" || fail "the second rebuild failed"
  assert_equals "2" "$(rebuilt_count "$home")" "the board was not rebuilt twice"
  assert_equals "1" "$(broken_notices "$home")" "a second rebuild sent the same card version again"
  write_broken "$home" "$(date -u +%FT%TZ)" v2
  notify_refresh "$home" || fail "the rebuild with a new card version failed"
  assert_equals "2" "$(broken_notices "$home")" "a new card version did not send exactly one more notice"
  write_broken "$home" "$(date -u -d '-31 minutes' +%FT%TZ 2>/dev/null || date -u -v-31M +%FT%TZ)" v3
  notify_refresh "$home" || fail "the rebuild with a stale verdicts file failed"
  data=$(extract_board_data "$home")
  jq -e '[.cards_to_fix[]? | select(.home != null)] == [] and (.cards_to_fix_note | test("stale"))' <<<"$data" >/dev/null \
    || fail "a stale verdicts file was merged or not noted: $(jq -c '{cards_to_fix, cards_to_fix_note}' <<<"$data")"
  if grep -qF "$BROKEN_KEY" "$home/state/board-cards-to-fix" 2>/dev/null; then
    fail "a stale verdict reached the home's cards-to-fix record: $(cat "$home/state/board-cards-to-fix")"
  fi
  grep -q 'rebuilt board; board-broken.json is stale' "$home/state/.board-refresh.log" \
    || fail "the stale verdicts file was not logged: $(tail -3 "$home/state/.board-refresh.log")"
  assert_equals "2" "$(broken_notices "$home")" "a stale verdicts file sent a notice"
  pass "a broken card another home holds reaches cards to fix with its reason and home, and that home hears once per version"
}

# The live case: runner-image held runner-lower-view-design, its held card sat
# on Captain's Call, and bearings filed it Broken as
# runner-image.captain-hold-runner-lower-view-design-1. Build folded that
# verdict away as the hold's own echo, so runner-image was never told. The
# verdict must reach cards to fix and the owning home once.
test_a_broken_verdict_on_a_held_card_on_captains_call_reaches_its_home_once() {
  local home data k=runner-image.captain-hold-runner-lower-view-design-1
  home=$(make_notify_home broken-held 0)
  jq -n '{captains_call_extra: [{key: "runner-lower-view-design", type: "decision", repo: "runner-image",
    title: "Pick the lower view?", decide: "Go with view A?",
    options: [{value: "a", label: "A"}, {value: "b", label: "B"}], recommend_value: "a",
    links: [{url: "https://example.org/runner-121", label: "Issue"}],
    context: {task: "runner-image/runner-lower-view-design"}}]}' > "$home/calls.json"
  jq -n --arg at "$(date -u +%FT%TZ)" --arg k "$k" '{as_of: $at, cards: [
      {key: $k, reason: "two options lists", owner_home_id: "runner-image", version: "f2d5a9a9842b"}]}' \
    > "$home/state/board-broken.json"
  notify_refresh "$home" || fail "the rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  data=$(extract_board_data "$home")
  jq -e --arg k "$k" '([.captains_call[] | select(.key == "runner-lower-view-design")] | length) == 1
      and [.cards_to_fix[]? | select(.key == $k)]
        == [{key: $k, task: $k, problem: "two options lists", home: "runner-image", version: "f2d5a9a9842b"}]' \
    <<<"$data" >/dev/null || fail "the verdict on the held card is not its fault row: $(jq -c '{call: [.captains_call[].key], fix: .cards_to_fix}' <<<"$data")"
  grep -qxF "$k"$'\t'"$k"$'\ttwo options lists\trunner-image' "$home/state/board-cards-to-fix" \
    || fail "the home's cards-to-fix record does not name the verdict: $(cat "$home/state/board-cards-to-fix" 2>&1)"
  assert_equals "1" "$(grep -c "^Card: $k (version f2d5a9a9842b)$" "$home/sends" 2>/dev/null || echo 0)" \
    "the owning home did not hear about the verdict exactly once"
  grep -qx 'runner-image' "$home/sends" || fail "the notice did not go to runner-image: $(cat "$home/sends")"
  notify_refresh "$home" || fail "the second rebuild failed"
  assert_equals "1" "$(grep -c "^Card: $k " "$home/sends")" "a second rebuild sent the same verdict version again"
  pass "a broken verdict on a held card on Captain's Call reaches cards to fix and its home once"
}

card_notices() {  # <home> <key>
  if [ -f "$1/sends" ]; then grep -c "^Card: $2 " "$1/sends"; else echo 0; fi
}

# The live case: cd held cd-1105-version-design with no options, so build held
# it back from Captain's Call, but only main's drain named it and cd, which
# owns the card, never heard.
held_back_calls() {  # <home> <question of cd's card>
  jq -n --arg q "$2" '{captains_call_extra: [
      {key: "cd-1105-version-design", type: "decision", repo: null, title: "Version design",
       question: $q, context: {task: "cd/cd-1105-version-design"}, no_link: true, options: []},
      {key: "main-own-card", type: "decision", repo: null, title: "Own card",
       question: "Should main keep its own card?", context: {task: "main-own-card"}, no_link: true, options: []}]}' \
    > "$1/calls.json"
}

test_a_card_the_build_holds_back_reaches_its_owning_home_once_per_version() {
  local home data msg
  home=$(make_notify_home held-route 0)
  held_back_calls "$home" "Which version design should cd ship?"
  notify_refresh "$home" || fail "the first rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  data=$(extract_board_data "$home")
  jq -e '[.captains_call[]?.key | select(. == "cd-1105-version-design" or . == "main-own-card")] == []' \
    <<<"$data" >/dev/null || fail "the build no longer holds both cards back: $(jq -c '[.captains_call[]?.key]' <<<"$data")"
  jq -e '[.cards_to_fix[] | select(.key == "cd-1105-version-design")][0]
      | .owner_home == "cd" and (.version | type) == "string" and (has("home") | not)' \
    <<<"$data" >/dev/null || fail "the held-back card does not carry its owning home and a version: $(jq -c '.cards_to_fix' <<<"$data")"
  jq -e '[.cards_to_fix[] | select(.key == "main-own-card")][0] | has("owner_home") | not' \
    <<<"$data" >/dev/null || fail "a main-owned held-back card carries an owning home: $(jq -c '.cards_to_fix' <<<"$data")"
  assert_equals "1" "$(sends "$home")" "the first rebuild did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'cd' <<<"$msg" || fail "the notice did not go to cd: $msg"
  grep -qx "FM_HOME=$home" <<<"$msg" || fail "the notice was not sent through this home: $msg"
  grep -q '^Card: cd-1105-version-design (version ' <<<"$msg" || fail "the notice does not name the card: $msg"
  grep -qx 'Fault: missing options (no options and no free-text answer)' <<<"$msg" || fail "the notice does not carry the fault: $msg"
  grep -q 'held back a decision card this home owns' <<<"$msg" || fail "the notice does not say the card was held back: $msg"
  assert_equals "0" "$(card_notices "$home" main-own-card)" "a main-owned held-back card was sent"
  notify_refresh "$home" || fail "the second rebuild failed"
  assert_equals "1" "$(card_notices "$home" cd-1105-version-design)" "a second rebuild sent the same card version again"
  held_back_calls "$home" "Which version design should cd ship first?"
  notify_refresh "$home" || fail "the rebuild with a changed card failed"
  assert_equals "2" "$(card_notices "$home" cd-1105-version-design)" "a changed card did not send exactly one more notice"
  notify_refresh "$home" || fail "the rebuild after the changed card failed"
  assert_equals "2" "$(card_notices "$home" cd-1105-version-design)" "the changed card was sent again"
  assert_equals "0" "$(card_notices "$home" main-own-card)" "a main-owned held-back card was sent"
  pass "a card the build holds back reaches its owning home once per version, and a main-owned one stays unsent"
}

# The live case: a mate posted a two-option card with no recommended option;
# it reached Captain's Call and nothing told the mate to mark one. The build
# now holds such a card back until its owner marks a recommendation.
unrecommended_calls() {  # <home>
  jq -n '{captains_call_extra: [
      {key: "cd-2-pick", type: "decision", repo: null, title: "Pick a design",
       question: "Which design should cd build?", context: {task: "cd/cd-2-pick"}, no_link: true,
       options: [{value: "a", label: "Design A"}, {value: "b", label: "Design B"}]},
      {key: "cd-3-pick", type: "decision", repo: null, title: "Pick a store",
       question: "Which store should cd use?", context: {task: "cd/cd-3-pick"}, no_link: true,
       options: [{value: "a", label: "Store A"}, {value: "b", label: "Store B"}], recommend_value: "a"},
      {key: "cd-4-go", type: "decision", repo: null, title: "Go ahead",
       question: "May cd go ahead?", context: {task: "cd/cd-4-go"}, no_link: true,
       options: [{value: "yes", label: "Yes"}]},
      {key: "main-pick", type: "decision", repo: null, title: "Pick a name",
       question: "Which name should main use?", context: {task: "main-pick"}, no_link: true,
       options: [{value: "a", label: "Name A"}, {value: "b", label: "Name B"}]}]}' > "$1/calls.json"
}

test_a_card_with_no_recommendation_is_held_back_until_marked_and_its_owner_hears_once() {
  local home data msg
  home=$(make_notify_home unrecommended-route 0)
  unrecommended_calls "$home"
  notify_refresh "$home" || fail "the rebuild failed: $(tail -3 "$home/state/.board-refresh.log")"
  data=$(extract_board_data "$home")
  jq -e '[.captains_call[]?.key] as $k
      | ($k | index("cd-2-pick") | not) and ($k | index("main-pick") | not)
        and all(("cd-3-pick", "cd-4-go"); . as $x | $k | index($x))' \
    <<<"$data" >/dev/null || fail "the cards with no recommendation were not the only ones held back: $(jq -c '[.captains_call[]?.key]' <<<"$data")"
  jq -e '([.cards_to_fix[]? | select(.key == "cd-2-pick")][0]
        | .owner_home == "cd" and (.version | type) == "string" and (.problem | startswith("no recommendation")))
      and ([.cards_to_fix[]? | select(.key == "main-pick")][0] | has("owner_home") | not)
      and ([.cards_to_fix[]?.key | select(. == "cd-3-pick" or . == "cd-4-go")] == [])
      and (has("cards_flagged") | not)' \
    <<<"$data" >/dev/null || fail "the cards with no recommendation are not held back with their owning home: $(jq -c '.cards_to_fix' <<<"$data")"
  jq -e '[.cards_to_fix[] | select(.key == "cd-2-pick")][0] | has("recommend_value") | not' \
    <<<"$data" >/dev/null || fail "the build picked a recommendation: $(jq -c '.cards_to_fix' <<<"$data")"
  grep -q $'\tcd-2-pick\tno recommendation' "$home/state/board-cards-to-fix" 2>/dev/null \
    || fail "the held-back card did not reach main's cards to fix: $(cat "$home/state/board-cards-to-fix" 2>/dev/null)"
  assert_equals "1" "$(sends "$home")" "the rebuild did not send exactly one message"
  msg=$(last_send "$home")
  grep -qx 'cd' <<<"$msg" || fail "the notice did not go to cd: $msg"
  grep -q '^Card: cd-2-pick (version ' <<<"$msg" || fail "the notice does not name the card: $msg"
  grep -q '^Fault: no recommendation' <<<"$msg" || fail "the notice does not carry the fault: $msg"
  grep -q 'held back a decision card' <<<"$msg" || fail "the notice does not say the card is held back: $msg"
  assert_equals "0" "$(card_notices "$home" main-pick)" "a main-owned card with no recommendation was sent"
  notify_refresh "$home" || fail "the second rebuild failed"
  assert_equals "1" "$(sends "$home")" "a second rebuild sent the same card version again"
  jq '.captains_call_extra |= map(if .key == "cd-2-pick" then .recommend_value = "a" else . end)' \
    "$home/calls.json" > "$home/calls.json.tmp" && mv "$home/calls.json.tmp" "$home/calls.json"
  notify_refresh "$home" || fail "the rebuild after marking a recommendation failed"
  data=$(extract_board_data "$home")
  jq -e '([.captains_call[]?.key] | index("cd-2-pick")) and ([.cards_to_fix[]?.key] | index("cd-2-pick") | not)' \
    <<<"$data" >/dev/null || fail "the marked card did not return to Captain's Call: $(jq -c '{call: [.captains_call[]?.key], fix: [.cards_to_fix[]?.key]}' <<<"$data")"
  pass "a card with no recommendation is held back until marked, and its owning home hears once"
}

# A stand-in for the bearings board's run: with --verdicts it only publishes
# the Broken verdicts to $FM_STATE/board-broken.json with a fresh as_of; any
# other mode stands for the full run that records the captain's saved answers
# and signals firstmate, so it leaves a trace in full-runs.
verdicts_home() {  # <name> <command line, or empty for no config>
  local home
  home=$(make_notify_home "$1" 0)
  cat > "$home/bearings-run" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$home/verdicts-calls"
if [ "\${1-}" != --verdicts ]; then printf 'full run\\n' >> "$home/full-runs"; exit 0; fi
[ ! -e "$home/verdicts-fail" ] || { echo "lint crashed" >&2; exit 3; }
jq -n --arg at "\$(date -u +%FT%TZ)" --arg k "$BROKEN_KEY" '{as_of: \$at, cards: [
    {key: \$k, reason: "no link for PR 91", owner_home_id: "runner-image", version: "v1"}]}' \\
  > "\$FM_STATE/board-broken.json.tmp" && mv "\$FM_STATE/board-broken.json.tmp" "\$FM_STATE/board-broken.json"
SH
  chmod +x "$home/bearings-run"
  if [ -n "$2" ]; then
    mkdir -p "$home/config"
    printf '# The bearings Broken verdicts.\n\n%s\n' "$2" > "$home/config/board-verdicts-command"
  fi
  printf '%s\n' "$home"
}

verdicts_calls() {  # <home>
  if [ -f "$1/verdicts-calls" ]; then grep -c '' "$1/verdicts-calls"; else echo 0; fi
}

test_a_configured_verdicts_command_publishes_current_verdicts_without_an_editor() {
  local home data as_of age
  home=$(verdicts_home verdicts-publish "$TMP_ROOT/verdicts-publish/bearings-run --verdicts")
  [ ! -e "$home/state/board-broken.json" ] || fail "the home started with a verdicts file"
  notify_refresh "$home" || fail "the refresh failed: $(tail -3 "$home/state/.board-refresh.log")"
  assert_equals "--verdicts" "$(cat "$home/verdicts-calls" 2>/dev/null)" "the refresh did not run the verdicts command once in verdicts mode"
  [ ! -e "$home/full-runs" ] || fail "the refresh ran the full bearings run, which records answers and signals firstmate"
  as_of=$(jq -r '.as_of' "$home/state/board-broken.json" 2>/dev/null) || fail "the refresh wrote no verdicts file"
  age=$(( $(date -u +%s) - $(date -u -d "$as_of" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$as_of" +%s) ))
  [ "$age" -lt 120 ] || fail "the verdicts file is not current: as_of $as_of"
  data=$(extract_board_data "$home")
  jq -e --arg k "$BROKEN_KEY" '[.cards_to_fix[]? | select(.key == $k) | .problem] == ["no link for PR 91"]' \
    <<<"$data" >/dev/null || fail "the published verdict did not reach the board's cards to fix: $(jq -c '{cards_to_fix, cards_to_fix_note}' <<<"$data")"
  [ ! -e "$home/state/.wake-queue" ] || fail "the refresh queued a firstmate wake: $(cat "$home/state/.wake-queue")"
  if compgen -G "$home/state/*.status" >/dev/null; then fail "the refresh appended a status: $(ls "$home/state"/*.status)"; fi
  notify_refresh "$home" || fail "the second run failed"
  assert_equals "2" "$(verdicts_calls "$home")" "the second run did not run the verdicts command again"
  [ ! -e "$home/full-runs" ] || fail "a later refresh ran the full bearings run"
  pass "a configured verdicts command publishes current Broken verdicts with no editor, records no answers and signals nothing"
}

test_no_verdicts_command_runs_without_its_config() {
  local home
  home=$(verdicts_home verdicts-unset "")
  notify_refresh "$home" || fail "the refresh failed"
  mkdir -p "$home/config"
  printf '# off for now\n\n' > "$home/config/board-verdicts-command"
  notify_refresh "$home" || fail "the refresh with a comment-only config failed"
  assert_equals "0" "$(verdicts_calls "$home")" "a verdicts command ran with no command configured"
  [ ! -e "$home/state/board-broken.json" ] || fail "a verdicts file appeared with no command configured"
  pass "no verdicts command runs without a configured command line"
}

test_a_failing_verdicts_command_never_fails_the_refresh_and_logs_once() {
  local home rc
  home=$(verdicts_home verdicts-fail "$TMP_ROOT/verdicts-fail/bearings-run --verdicts")
  : > "$home/verdicts-fail"
  rc=0; notify_refresh "$home" || rc=$?
  assert_equals "0" "$rc" "a failing verdicts command failed the refresh"
  assert_equals "1" "$(rebuilt_count "$home")" "a failing verdicts command stopped the rebuild"
  notify_refresh "$home" || fail "the second refresh with a failing command failed"
  assert_equals "1" "$(grep -c 'board verdicts command failed (status 3): lint crashed' "$home/state/.board-refresh.log")" \
    "the same failure was not logged exactly once: $(cat "$home/state/.board-refresh.log")"
  rm -f "$home/verdicts-fail"
  notify_refresh "$home" || fail "the refresh after the command recovered failed"
  : > "$home/verdicts-fail"
  notify_refresh "$home" || fail "the refresh with a new failure failed"
  assert_equals "2" "$(grep -c 'board verdicts command failed' "$home/state/.board-refresh.log")" \
    "a failure after a success was not logged as a new episode: $(cat "$home/state/.board-refresh.log")"
  printf 'sleep 30\n' > "$home/config/board-verdicts-command"
  rc=0; FM_BOARD_REFRESH_VERDICTS_TIMEOUT=1 notify_refresh "$home" || rc=$?
  assert_equals "0" "$rc" "a verdicts command that timed out failed the refresh"
  grep -q 'board verdicts command timed out after 1s' "$home/state/.board-refresh.log" \
    || fail "a timed-out verdicts command was not logged: $(tail -3 "$home/state/.board-refresh.log")"
  pass "a failing or timed-out verdicts command never fails the refresh and logs each episode once"
}

test_no_call_change_message_without_a_board_keeper_route() {
  local home
  home=$(make_notify_home calls-none 0)
  set_calls "$home" call-a
  notify_refresh "$home" || fail "the rebuild failed"
  set_calls "$home" call-b
  notify_refresh "$home" || fail "the changed rebuild failed"
  assert_equals "2" "$(rebuilt_count "$home")" "the board was not rebuilt twice"
  assert_equals "0" "$(sends "$home")" "a message was sent with no board-keeper route"
  pass "no Captain's Call message is sent without a board-keeper route"
}

test_a_failing_call_change_send_never_fails_the_rebuild() {
  local home rc
  home=$(make_notify_home calls-send-fails 1)
  printf '7\n' > "$home/send-status"
  set_calls "$home" call-a
  rc=0; notify_refresh "$home" || rc=$?
  assert_equals "0" "$rc" "a failing send failed the rebuild"
  assert_equals "1" "$(sends "$home")" "the failing send was not attempted"
  pass "a failing Captain's Call send never fails the rebuild"
}

# A live input the payload reads but no file the input check covers shows,
# such as a worker's liveness or a PR's forge state: the payload wrapper puts
# the content of live-probe, outside every signed path, into the board data.
live_payload() {  # <home>
  local home=$1
  cat > "$home/live-payload" <<SH
#!/usr/bin/env bash
set -o pipefail
"$ROOT/bin/fm-bearings-board-payload.sh" "\$@" | jq -c --arg v "\$(cat "$home/live-probe")" '.live_probe = \$v'
SH
  chmod +x "$home/live-payload"
}

reap_watcher() {  # <pid> <state-dir>
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
  FM_HOME="$(dirname "$2")" FM_STATE_OVERRIDE="$2" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

# The board is pull only: the watcher's poll never rebuilds it, however long it
# runs and whatever moves, and the next board run shows what moved.
test_the_watcher_never_rebuilds_the_board() {
  local home pid i
  home=$(make_home live-idle)
  add_task "$home" t1
  printf 'first\n' > "$home/live-probe"
  live_payload "$home"
  build_initial_board "$home"
  FM_BOARD_REFRESH_PAYLOAD="$home/live-payload" run_board "$home" || fail "baseline run failed"
  fm_test_track_watcher_state "$home/state"
  FM_BOARD_REFRESH_PAYLOAD="$home/live-payload" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    in_home "$home" "$ROOT/bin/fm-watch.sh" > "$home/watch.out" 2>&1 &
  pid=$!
  i=0
  while [ ! -e "$home/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$home/state/.last-watcher-beat" ] || { reap_watcher "$pid" "$home/state"; fail "the watcher never polled: $(cat "$home/watch.out")"; }
  printf 'second\n' > "$home/live-probe"
  add_task "$home" t2
  sleep 4
  kill -0 "$pid" 2>/dev/null || { reap_watcher "$pid" "$home/state"; fail "the watcher exited: $(cat "$home/watch.out")"; }
  reap_watcher "$pid" "$home/state"
  assert_equals "1" "$(rebuilt_count "$home")" "the watcher rebuilt the board: $(cat "$home/state/.board-refresh.log")"
  FM_BOARD_REFRESH_PAYLOAD="$home/live-payload" run_board "$home" || fail "the next run failed"
  grep -q '"live_probe":"second"' "$home/.lavish/bearings-board.data.js" \
    || fail "the next run does not show the changed live input"
  pass "the watcher never rebuilds the board, and the next board run shows what moved"
}

fm_test_run \
  test_a_run_builds_the_board_and_prints_where_it_is \
  test_every_run_rebuilds_the_board_with_the_current_fleet \
  test_a_priority_change_rebuilds_the_board \
  test_a_held_lock_refuses_a_second_run_and_a_stale_one_is_reclaimed \
  test_the_old_kick_options_do_nothing \
  test_no_fleet_event_rebuilds_the_board \
  test_a_run_reopens_an_ended_session_and_url_reopens_without_a_rebuild \
  test_lavish_axi_is_found_without_it_on_path_or_retried_later \
  test_a_captain_hold_and_its_answer_show_on_the_next_run \
  test_every_open_captain_hold_has_exactly_one_board_row \
  test_a_failed_build_is_logged_and_the_next_run_tries_again \
  test_a_refused_payload_is_kept_and_its_reason_logged \
  test_a_marked_steer_that_hands_a_decision_to_its_worker_moves_the_card_to_waiting \
  test_a_board_reconcile_request_moves_the_card_to_waiting_at_once \
  test_an_answered_hold_ranked_first_never_returns_as_a_card \
  test_a_done_task_ranked_first_never_renders_as_a_card \
  test_a_decision_re_raised_after_its_answer_returns_on_the_next_run \
  test_new_board_code_is_installed_with_an_unchanged_fleet \
  test_a_home_board_is_built_by_its_own_code_whoever_asks \
  test_the_board_rebuilds_during_an_active_away_window \
  test_a_failure_episode_tells_board_keeper_once \
  test_no_notice_without_a_board_keeper_route \
  test_a_failing_send_never_changes_the_build_result \
  test_a_captain_call_change_tells_board_keeper_once \
  test_a_call_flap_inside_the_window_sends_nothing \
  test_a_net_call_change_after_the_window_sends_one_message_with_only_the_net_keys \
  test_a_pending_call_change_survives_until_the_window_passes \
  test_a_card_held_back_into_cards_to_fix_never_joins \
  test_a_broken_card_another_home_holds_reaches_cards_to_fix_and_that_home_once \
  test_a_broken_verdict_on_a_held_card_on_captains_call_reaches_its_home_once \
  test_a_card_the_build_holds_back_reaches_its_owning_home_once_per_version \
  test_a_card_with_no_recommendation_is_held_back_until_marked_and_its_owner_hears_once \
  test_a_configured_verdicts_command_publishes_current_verdicts_without_an_editor \
  test_no_verdicts_command_runs_without_its_config \
  test_a_failing_verdicts_command_never_fails_the_refresh_and_logs_once \
  test_no_call_change_message_without_a_board_keeper_route \
  test_a_failing_call_change_send_never_fails_the_rebuild \
  test_the_watcher_never_rebuilds_the_board
