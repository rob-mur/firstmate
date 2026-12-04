#!/usr/bin/env bash
# Behavior tests for the watcher's usage-limit stale deferral, its one reset
# steer, and the early clear once the login has headroom (bin/fm-watch.sh
# usage_limit_stale_gate and usage_limit_autoclear, bin/fm-usage-limit-lib.sh).
# Every pane, fm-control, fm-send and cswap here is a fake.
# Shared fixtures live in tests/watch-triage-helpers.sh.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# shellcheck source=bin/fm-usage-limit-lib.sh
. "$ROOT/bin/fm-usage-limit-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-usage-limit-tests)
WINDOW="test:fm-wedge"
VERDICT='state: working · source: pane · idle'

# A wall-clock time <secs> from now as the harness renders it, in UTC.
clock_at() {  # <offset-secs>
  local e=$(( $(date +%s) + $1 ))
  { date -u -d "@$e" '+%-I:%M%P' 2>/dev/null || date -u -r "$e" '+%-I:%M%p' | tr 'APM' 'apm'; } \
    | sed 's/^0//'
}

# A worker lane stuck on <pane>. <surfaced> 1 pre-arms the stale suppressor as
# if a supervision turn already handled this exact pane; 0 leaves it unsurfaced.
# A fake fm-send records every call it receives in <case>/sends, a fake
# fm-control every call in <case>/controls (and, when <case>/cleared-pane
# exists, swaps it in as the pane, the way Esc clears the prompt), and a fake
# cswap every call in <case>/cswap-calls, printing <case>/cswap.json or failing
# when that file is absent.
limit_fixture() {  # <name> <pane-text> <surfaced>
  local dir state key
  dir=$(wedge_threshold_fixture "$1" 'working: implementing the parser' 0)
  state="$dir/state"; key=$(watch_window_key "$WINDOW")
  printf '%s' "$2" > "$dir/pane.txt"
  printf '%s' "$(hash_text "$2")" > "$state/.hash-$key"
  if [ "$3" = 1 ]; then
    printf '%s' "$(hash_text "$2")" > "$state/.stale-$key"
  else
    rm -f "$state/.stale-$key"
  fi
  cat > "$dir/fake-send.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/sends"
SH
  cat > "$dir/fake-control.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/controls"
[ ! -e "$dir/cleared-pane" ] || cp "$dir/cleared-pane" "$dir/pane.txt"
SH
  cat > "$dir/fake-cswap.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/cswap-calls"
[ -e "$dir/cswap.json" ] || exit 1
cat "$dir/cswap.json"
SH
  chmod +x "$dir/fake-send.sh" "$dir/fake-control.sh" "$dir/fake-cswap.sh"
  : > "$dir/sends"; : > "$dir/controls"; : > "$dir/cswap-calls"
  printf '%s\n' "$dir"
}

# Make <dir>'s lane a Claude <kind> lane (the fixture's default is a grok ship).
limit_claude() {  # <dir> [kind]
  sed -i "s/^harness=.*/harness=claude/; s/^kind=.*/kind=${2:-ship}/" "$1/state/wedge.meta"
}

# The fake cswap reports account <n> as the login in use, with <pct> used on
# its 5-hour window.
cswap_active() {  # <dir> <n> <pct>
  printf '{"schemaVersion":1,"active":{"number":%s,"usageStatus":"ok","usage":{"fiveHour":{"pct":%s},"sevenDay":{"pct":40.0}}}}\n' \
    "$2" "$3" > "$1/cswap.json"
}

lines() { wc -l < "$1" | tr -d ' '; }

limit_round() {  # <dir> <exit|absorb>
  local dir=$1
  FM_USAGE_LIMIT_SEND_BIN="$dir/fake-send.sh" FM_USAGE_LIMIT_CONTROL_BIN="$dir/fake-control.sh" \
    FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" FM_USAGE_LIMIT_HEADROOM_TTL_SECS=0 \
    FM_TEST_PANE_COMMAND="${FM_TEST_PANE_COMMAND-grok}" wedge_threshold_round "$dir/state" "$dir/fakebin" \
    "$dir/watch.out" "$dir/pane.txt" "$WINDOW" "$VERDICT" "$2"
}

limit_pane() {  # <limit-line>
  printf '%s\n' '● Running the parser tests' "  ⎿  $1" '' '>' '  ? for shortcuts'
}

test_usage_limit_read_parses_the_recorded_forms() {
  local now got
  now=$(TZ=UTC date -d '2026-11-27 13:00' +%s 2>/dev/null) || now=1795784400
  got=$(fm_usage_limit_read "$(limit_pane "You've hit your 5-hour limit · resets 3:40pm (UTC)")" "$now")
  [ "$got" = "limited $(( now + 9600 ))" ] || fail "a 5-hour limit read as '$got'"
  got=$(fm_usage_limit_read "$(limit_pane "You've hit your 5-hour limit · resets 2pm (Europe/Paris)")" "$now")
  [ "$got" = "limited $now" ] || [ "$got" = "reset $now" ] || fail "a zoned limit read as '$got'"
  got=$(fm_usage_limit_read "$(limit_pane "You've hit your weekly limit · resets Nov 28, 3pm (UTC)")" "$now")
  [ "$got" = "limited $(( now + 86400 + 7200 ))" ] || fail "a dated weekly limit read as '$got'"
  # Past midnight the nearest occurrence of the time is tomorrow, not today.
  got=$(fm_usage_limit_read "$(limit_pane "You've hit your 5-hour limit · resets 1am (UTC)")" "$(( now + 36000 ))")
  [ "$got" = "limited $(( now + 43200 ))" ] || fail "a reset after midnight read as '$got'"
  got=$(fm_usage_limit_read "$(limit_pane 'Usage limit reached · continuing automatically at 2:30pm (UTC) · esc to cancel')" "$now")
  [ "$got" = "limited $(( now + 5400 ))" ] || fail "an auto-continue wait read as '$got'"
  got=$(fm_usage_limit_read "$(limit_pane "You've hit your 5-hour limit · resets 12:30pm (UTC)")" "$now")
  [ "$got" = "reset $(( now - 1800 ))" ] || fail "a passed reset read as '$got'"
  got=$(fm_usage_limit_read "$(limit_pane 'Usage limit has reset · Press enter to continue')" "$now")
  [ "$got" = "reset 0" ] || fail "a reset banner read as '$got'"
  fm_usage_limit_read "$(limit_pane "You've hit your 5-hour limit · resets soon")" "$now" >/dev/null \
    && fail "an unparseable reset was read as a limit"
  fm_usage_limit_read "$(printf "You've hit your 5-hour limit · resets 3pm (UTC)\n%s" "$(seq 1 30)")" "$now" >/dev/null \
    && fail "limit wording far above the pane bottom was read as a live limit"
  fm_usage_limit_read "$(limit_pane 'all tests green')" "$now" >/dev/null \
    && fail "an ordinary pane was read as a limit"
  pass "the limit reader parses zoned, dated, rollover, auto-continue and reset forms and ignores the rest"
}

test_first_sight_wakes_once_then_defers_to_the_reset() {
  local dir state out key pane n
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture first-sight "$pane" 0)
  state="$dir/state"; out="$dir/watch.out"; key=$(watch_window_key "$WINDOW")
  limit_round "$dir" exit || fail "the first sight of a usage-limit wait did not wake: $(cat "$out")"
  grep -F 'usage-limit wait until' "$out" >/dev/null || fail "the first wake did not name the limit: $(cat "$out")"
  grep -F 'demand-deep-inspection' "$out" >/dev/null || fail "the first wake lost its deep-inspection clause: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first sight"
  n=1
  while [ "$n" -le 3 ]; do
    limit_round "$dir" absorb || fail "a deferred usage-limit round $n failed: $(cat "$out")"
    n=$((n + 1))
  done
  [ "$(wedge_stale_wakes "$state" "$WINDOW")" -eq 0 ] \
    || fail "a usage-limit wait was re-woken before its reset: $(cat "$state/.wake-queue")"
  grep -F 'possible wedge' "$out" >/dev/null && fail "a usage-limit wait escalated as a wedge"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a usage-limit wait counted wedge escalations"
  [ ! -s "$dir/sends" ] || fail "a steer was sent before the reset: $(cat "$dir/sends")"
  pass "a usage-limit wait wakes once with deep inspection, then stays silent until its reset"
}

test_reset_sends_exactly_one_continue_steer() {
  local dir state out
  dir=$(limit_fixture reset-banner "$(limit_pane 'Usage limit has reset · Press enter to continue')" 1)
  state="$dir/state"; out="$dir/watch.out"
  # The steer goes out on the first stale poll; a pane that has not moved by the
  # next poll is back on the ordinary ladder, which wakes at its threshold.
  limit_round "$dir" exit || fail "a pane still stuck after the reset steer never woke: $(cat "$out")"
  [ "$(wc -l < "$dir/sends" | tr -d ' ')" -eq 1 ] || fail "the reset sent $(wc -l < "$dir/sends") steers"
  grep -F 'wedge The usage limit has reset. Continue where you stopped' "$dir/sends" >/dev/null \
    || fail "the steer did not go to the task through fm-send: $(cat "$dir/sends")"
  grep -F 'possible wedge' "$out" >/dev/null \
    || fail "a worker still stuck after the steer did not reach the ordinary ladder: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge the post-steer escalation"
  limit_round "$dir" exit || fail "the ordinary ladder stopped after the steer: $(cat "$out")"
  [ "$(wc -l < "$dir/sends" | tr -d ' ')" -eq 1 ] || fail "the reset steer repeated: $(cat "$dir/sends")"

  dir=$(limit_fixture reset-passed \
    "$(limit_pane "You've hit your 5-hour limit · resets $(clock_at -600) (UTC)")" 1)
  limit_round "$dir" exit || fail "a passed reset never reached the ordinary ladder: $(cat "$dir/watch.out")"
  [ "$(wc -l < "$dir/sends" | tr -d ' ')" -eq 1 ] \
    || fail "a reset time that has passed sent $(wc -l < "$dir/sends") steers"
  pass "at the reset one continue steer goes through fm-send, then the ordinary ladder owns the pane"
}

test_reset_with_the_limit_menu_open_sends_nothing() {
  local dir pane
  pane=$(printf '%s\n' "You've hit your 5-hour limit · resets $(clock_at -600) (UTC)" \
    'What do you want to do?' '❯ 1. Stop and wait for limit to reset' \
    "  2. Wait here, then continue automatically at $(clock_at -600) (UTC)")
  dir=$(limit_fixture menu-open "$pane" 1)
  limit_round "$dir" exit || fail "a reset with the limit menu open left the ordinary ladder: $(cat "$dir/watch.out")"
  [ ! -s "$dir/sends" ] || fail "typed text was sent into the open limit menu: $(cat "$dir/sends")"
  pass "a reset with the limit menu open sends no steer"
}

test_headroom_reader_reads_only_the_active_login() {
  local dir got
  dir=$(limit_fixture headroom-reader 'x' 0)
  cswap_active "$dir" 3 12.5
  got=$(FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" fm_usage_limit_headroom) \
    || fail "a login with headroom read as none"
  [ "$got" = 3 ] || fail "the login in use read as '$got'"
  grep -Fx 'status --json' "$dir/cswap-calls" >/dev/null || fail "cswap was not asked read-only: $(cat "$dir/cswap-calls")"
  cswap_active "$dir" 1 100.0
  FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" fm_usage_limit_headroom >/dev/null \
    && fail "a full 5-hour window read as headroom"
  printf '{"active":{"number":1,"usageStatus":"ok","usage":{"sevenDay":{"pct":100.0},"rejected":{}}}}' > "$dir/cswap.json"
  FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" fm_usage_limit_headroom >/dev/null \
    && fail "a rejected login read as headroom"
  printf '{"active":{"number":1,"usageStatus":"ok","usage":{}}}' > "$dir/cswap.json"
  FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" fm_usage_limit_headroom >/dev/null \
    && fail "a login with no usage windows read as headroom"
  rm -f "$dir/cswap.json"
  FM_USAGE_LIMIT_CSWAP_BIN="$dir/fake-cswap.sh" fm_usage_limit_headroom >/dev/null \
    && fail "a failing cswap read as headroom"
  FM_USAGE_LIMIT_CSWAP_BIN="$dir/no-such-cswap" fm_usage_limit_headroom >/dev/null \
    && fail "a missing cswap read as headroom"
  pass "the headroom reader names the login in use only when its windows have room"
}

test_headroom_clears_the_prompt_once() {
  local dir pane out
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture clear-on-headroom "$pane" 0)
  out="$dir/watch.out"
  limit_claude "$dir"
  cswap_active "$dir" 3 10.0
  printf '%s\n' '● Running the parser tests' '  ⎿  continuing' > "$dir/cleared-pane"
  FM_TEST_PANE_COMMAND=claude FM_TEST_STALE_ESCALATE=999 limit_round "$dir" absorb \
    || fail "a cleared prompt still woke supervision: $(cat "$out")"
  [ "$(lines "$dir/controls")" -eq 1 ] || fail "headroom sent $(lines "$dir/controls") interrupts: $(cat "$dir/controls")"
  grep -Fx 'wedge interrupt' "$dir/controls" >/dev/null || fail "the clear was not an fm-control interrupt: $(cat "$dir/controls")"
  [ "$(lines "$dir/sends")" -eq 1 ] || fail "headroom sent $(lines "$dir/sends") steers: $(cat "$dir/sends")"
  grep -F 'wedge Your usage-limit prompt was cleared' "$dir/sends" >/dev/null \
    || fail "the continue steer did not go through fm-send: $(cat "$dir/sends")"
  [ "$(wedge_stale_wakes "$dir/state" "$WINDOW")" -eq 0 ] || fail "a cleared prompt was woken about"
  grep -F 'usage-limit clear: interrupted and sent one continue steer on login 3' "$dir/state/.watch-triage.log" >/dev/null \
    || fail "the clear was not logged: $(cat "$dir/state/.watch-triage.log" 2>/dev/null)"
  pass "once the login has headroom, a Claude limit prompt gets one interrupt and one continue steer"
}

test_no_headroom_waits_for_the_reset() {
  local dir pane out
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture no-headroom "$pane" 0)
  out="$dir/watch.out"
  limit_claude "$dir"
  cswap_active "$dir" 1 100.0
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" exit || fail "a full login did not take the first-sight wake: $(cat "$out")"
  grep -F 'usage-limit wait until' "$out" >/dev/null || fail "the first wake did not name the limit: $(cat "$out")"
  ack_stopped_cycle "$dir/state" || fail "could not acknowledge the first sight"
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" absorb || fail "a full login was re-woken before the reset: $(cat "$out")"
  [ ! -s "$dir/controls" ] || fail "a full login was interrupted: $(cat "$dir/controls")"
  [ ! -s "$dir/sends" ] || fail "a full login was steered: $(cat "$dir/sends")"
  [ -s "$dir/cswap-calls" ] || fail "the headroom signal was never read"
  pass "without headroom a Claude limit prompt is left for the reset"
}

test_a_returning_prompt_is_not_cleared_again_on_the_same_login() {
  local dir pane out
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture prompt-returns "$pane" 0)
  out="$dir/watch.out"
  limit_claude "$dir"
  cswap_active "$dir" 3 10.0
  # The fake interrupt leaves the pane as it was: the prompt came straight back.
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" exit \
    || fail "a prompt that came back after the clear never took the first-sight wake: $(cat "$out")"
  grep -F 'usage-limit wait until' "$out" >/dev/null || fail "the returning prompt did not name the limit: $(cat "$out")"
  ack_stopped_cycle "$dir/state" || fail "could not acknowledge the first sight"
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" absorb || fail "a returning prompt was re-woken: $(cat "$out")"
  [ "$(lines "$dir/controls")" -eq 1 ] || fail "a returning prompt was interrupted $(lines "$dir/controls") times"
  [ "$(lines "$dir/sends")" -eq 1 ] || fail "a returning prompt was steered $(lines "$dir/sends") times"
  grep -F 'already cleared once on login 3' "$dir/state/.watch-triage.log" >/dev/null \
    || fail "the skipped clear was not logged: $(cat "$dir/state/.watch-triage.log" 2>/dev/null)"
  cswap_active "$dir" 4 10.0
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" absorb || fail "a clear after a login change woke supervision: $(cat "$out")"
  [ "$(lines "$dir/controls")" -eq 2 ] || fail "a login change gave $(lines "$dir/controls") interrupts in total, not 2"
  pass "a prompt that comes back is not cleared again until the login changes"
}

test_a_non_claude_pane_keeps_todays_behaviour() {
  local dir pane out
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture non-claude "$pane" 0)
  out="$dir/watch.out"
  cswap_active "$dir" 3 10.0
  limit_round "$dir" exit || fail "a grok limit did not take the first-sight wake: $(cat "$out")"
  grep -F 'usage-limit wait until' "$out" >/dev/null || fail "the grok wake did not name the limit: $(cat "$out")"
  [ ! -s "$dir/controls" ] || fail "a grok pane was interrupted: $(cat "$dir/controls")"
  [ ! -s "$dir/sends" ] || fail "a grok pane was steered: $(cat "$dir/sends")"
  [ ! -s "$dir/cswap-calls" ] || fail "a grok pane read the Claude headroom signal"
  pass "a non-Claude limit prompt keeps the first-sight wake and is never cleared"
}

test_a_claude_second_mate_prompt_is_cleared_once() {
  local dir pane out
  pane=$(limit_pane "You've hit your 5-hour limit · resets $(clock_at 7200) (UTC)")
  dir=$(limit_fixture mate-clear "$pane" 0)
  out="$dir/watch.out"
  limit_claude "$dir" secondmate
  cswap_active "$dir" 3 10.0
  FM_TEST_PANE_COMMAND=claude limit_round "$dir" absorb || fail "a mate's limit prompt woke supervision: $(cat "$out")"
  [ "$(lines "$dir/controls")" -eq 1 ] || fail "a mate got $(lines "$dir/controls") interrupts: $(cat "$dir/controls")"
  [ "$(lines "$dir/sends")" -eq 1 ] || fail "a mate got $(lines "$dir/sends") steers: $(cat "$dir/sends")"
  sed -i 's/^harness=.*/harness=codex/' "$dir/state/wedge.meta"
  rm -f "$dir/state/.usage-limit-clear-"*
  FM_TEST_PANE_COMMAND=codex limit_round "$dir" absorb || fail "a codex mate's limit prompt woke supervision: $(cat "$out")"
  [ "$(lines "$dir/controls")" -eq 1 ] || fail "a codex mate was interrupted"
  pass "a Claude second mate's limit prompt is cleared once; other mates are left alone"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit 0
fi

fm_test_run \
  test_usage_limit_read_parses_the_recorded_forms \
  test_first_sight_wakes_once_then_defers_to_the_reset \
  test_reset_sends_exactly_one_continue_steer \
  test_reset_with_the_limit_menu_open_sends_nothing \
  test_headroom_reader_reads_only_the_active_login \
  test_headroom_clears_the_prompt_once \
  test_no_headroom_waits_for_the_reset \
  test_a_returning_prompt_is_not_cleared_again_on_the_same_login \
  test_a_non_claude_pane_keeps_todays_behaviour \
  test_a_claude_second_mate_prompt_is_cleared_once
