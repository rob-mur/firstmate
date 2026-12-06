#!/usr/bin/env bash
# Behavior tests for the finished-CI-run wake of a declared wait
# (bin/fm-paused-run-check.sh, bin/fm-paused-run-lib.sh, and the watcher's
# check sweep and stale recheck in bin/fm-watch.sh). The forge is a fake
# fm-ci-wait.sh, the pane is the fake tmux from make_case, and the home is a
# temp directory.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# shellcheck source=bin/fm-paused-run-lib.sh
. "$ROOT/bin/fm-paused-run-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-paused-run-check-tests)
CHECK="$ROOT/bin/fm-paused-run-check.sh"
RUN_URL=https://forgejo.clarob.uk/rob/workload-pruner/actions/runs/1063

# A fake fm-ci-wait.sh: logs its arguments, then answers as FM_FAKE_CI says -
# failed (exit 1), passed (exit 0), running (exit 3 with a pending line), or
# unreachable (exit 3 with only stderr noise).
write_fake_ci_wait() {  # <path>
  cat > "$1" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CI_LOG"
target=${!#}
case $FM_FAKE_CI in
  failed) printf 'failed: %s (1 of 3 checks failed)\nsome job log\n' "$target"; exit 1 ;;
  passed) printf 'passed: %s (3 checks passed)\n' "$target"; exit 0 ;;
  running) printf 'timeout: %s still pending after 0s\n' "$target"; exit 3 ;;
  *) printf 'dial tcp: connection refused\n' >&2; exit 3 ;;
esac
SH
  chmod +x "$1"
}

# The workload-pruner incident shape: a ship's declared wait names run 1063
# (and upload run 1064) by an elided URL, and the task clone's origin is the
# Forgejo SSH remote the run URL is completed from.
run_fixture() {  # <name> <status-age-secs> -> case dir
  local name=$1 age=$2 dir state statusf window key back at until proj
  dir=$(make_case "$name"); state="$dir/state"
  mkdir -p "$dir/config"
  proj="$dir/projects/workload-pruner"
  git init -q "$proj"
  git -C "$proj" remote add origin ssh://forgejo@forgejo.clarob.uk:2222/rob/workload-pruner.git
  window="test:fm-run"
  statusf="$state/wp-wsp2-step2.status"
  printf 'working on the GPU step\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nproject=%s\n' "$window" "$proj" > "$state/wp-wsp2-step2.meta"
  at=$(( $(date +%s) - age ))
  until=$(( $(date +%s) + 3600 ))
  printf 'paused [wait=job] [at=%s]: main GPU run .../actions/runs/1063 (and upload 1064) on 3f71c365 until %s\n' \
    "$at" "$(iso_utc_at "$until")" > "$statusf"
  back=$(( $(date +%s) - age ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-wp-wsp2-step2_status"
  key=$(watch_window_key "$window")
  printf '%s' "$(hash_text 'working on the GPU step')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_fake_ci_wait "$dir/fakebin/fm-ci-wait.sh"
  printf '%s\n' "$dir"
}

run_watch() {  # <dir> <ci-answer> -> pid in RUN_PID
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_FAKE_TMUX_WINDOW=test:fm-run FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSED_RUN_CI_WAIT="$dir/fakebin/fm-ci-wait.sh" FM_FAKE_CI="$2" FM_FAKE_CI_LOG="$dir/ci.log" \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 &
  RUN_PID=$!
}

stale_wakes() {  # <state>
  grep -c 'stale' "$1/.wake-queue" 2>/dev/null || true
}

test_run_target_reads_marker_url_and_elided_url() {
  local dir meta
  dir="$TMP_ROOT/targets"; mkdir -p "$dir"
  meta="$dir/t.meta"
  [ "$(fm_paused_run_target "paused [wait=job] [run=$RUN_URL]: GPU run until 15:41Z")" = "$RUN_URL" ] \
    || fail "the [run=] marker was not read"
  [ "$(fm_paused_run_target "paused [wait=job]: GPU run $RUN_URL/ and https://x.test/o/r/actions/runs/9")" = "$RUN_URL" ] \
    || fail "the first full run URL was not read"
  git init -q "$dir/clone"
  git -C "$dir/clone" remote add origin git@Forgejo.Clarob.UK:rob/workload-pruner.git
  printf 'project=%s\n' "$dir/clone" > "$meta"
  [ "$(fm_paused_run_target "paused [wait=job]: run .../actions/runs/1063" "$meta")" = "$RUN_URL" ] \
    || fail "an elided run was not completed from an scp-style origin"
  fm_paused_run_target "paused [wait=job]: run .../actions/runs/1063" && fail "an elided run resolved with no meta"
  fm_paused_run_target "paused [wait=job]: waiting for the nightly import" "$meta" \
    && fail "a line with no run resolved to a run"
  pass "the run is read from a [run=] marker, a full run URL, or an elided URL and the clone's origin"
}

# Incident shape, run 1063 finished: one wake before the declared time, naming
# the worker and the result.
test_finished_run_wakes_once_before_the_deadline() {
  local dir state
  dir=$(run_fixture finished 60); state="$dir/state"
  run_watch "$dir" failed
  wait_for_exit "$RUN_PID" 100 || { reap "$RUN_PID"; fail "a finished CI run did not wake the supervisor: $(cat "$dir/watch.out")"; }
  grep -F 'stale: test:fm-run (worker wp-wsp2-step2: the CI run its paused wait names has finished: failed:' "$dir/watch.out" >/dev/null \
    || fail "the wake did not name the worker and the failed result: $(cat "$dir/watch.out")"
  grep -F "$RUN_URL" "$dir/watch.out" >/dev/null || fail "the wake did not name run 1063: $(cat "$dir/watch.out")"
  [ "$(stale_wakes "$state")" = 1 ] || fail "expected exactly one queued wake, got: $(cat "$state/.wake-queue")"
  grep -F -- "--timeout 0" "$dir/ci.log" >/dev/null || fail "the run was not read without waiting: $(cat "$dir/ci.log")"
  pass "a declared wait whose CI run finished wakes the supervisor once, before its declared time"
}

test_running_run_does_not_wake() {
  local dir state
  dir=$(run_fixture running 60); state="$dir/state"
  run_watch "$dir" running
  if ! wait_poll_cycle "$state" "$RUN_PID" || ! wait_poll_cycle "$state" "$RUN_PID"; then
    reap "$RUN_PID"; fail "a CI run still going woke the supervisor: $(cat "$dir/watch.out")"
  fi
  reap "$RUN_PID"
  [ ! -s "$state/.wake-queue" ] || fail "a CI run still going queued a wake: $(cat "$state/.wake-queue")"
  [ -s "$dir/ci.log" ] || fail "the sweep never read the run"
  [ ! -e "$state/.paused-run-wp-wsp2-step2" ] || fail "a CI run still going was recorded as finished"
  pass "a CI run still going does not wake the supervisor"
}

# After the wake: a new watcher with the same declaration and the same finished
# run does not wake again, from the sweep or from the stale-pane recheck once
# the status has aged past the cadence.
test_second_sweep_after_the_wake_does_not_repeat() {
  local dir state statusf back
  dir=$(run_fixture repeat 60); state="$dir/state"; statusf="$state/wp-wsp2-step2.status"
  run_watch "$dir" failed
  wait_for_exit "$RUN_PID" 100 || { reap "$RUN_PID"; fail "the first sweep did not wake: $(cat "$dir/watch.out")"; }
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the finished-run wake"
  : > "$dir/ci.log"
  back=$(( $(date +%s) - 2000 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-wp-wsp2-step2_status"
  run_watch "$dir" failed
  if ! wait_poll_cycle "$state" "$RUN_PID" || ! wait_poll_cycle "$state" "$RUN_PID"; then
    reap "$RUN_PID"; fail "the finished run woke the supervisor a second time: $(cat "$dir/watch.out")"
  fi
  reap "$RUN_PID"
  [ ! -s "$dir/ci.log" ] || fail "the sweep read an already-answered run again: $(cat "$dir/ci.log")"
  grep -F 'CI run finished' "$state/.watch-triage.log" >/dev/null \
    || fail "the stale recheck did not hold the cadence for the answered run: $(cat "$state/.watch-triage.log")"
  pass "a second sweep after the wake does not repeat it"
}

test_unreachable_forge_is_quiet() {
  local dir state
  dir=$(run_fixture unreachable 60); state="$dir/state"
  run_watch "$dir" unreachable
  if ! wait_poll_cycle "$state" "$RUN_PID" || ! wait_poll_cycle "$state" "$RUN_PID" || ! wait_poll_cycle "$state" "$RUN_PID"; then
    reap "$RUN_PID"; fail "an unreachable forge woke the supervisor: $(cat "$dir/watch.out")"
  fi
  reap "$RUN_PID"
  [ ! -s "$state/.wake-queue" ] || fail "an unreachable forge queued a wake: $(cat "$state/.wake-queue")"
  [ ! -s "$dir/watch.out" ] || fail "an unreachable forge printed output: $(cat "$dir/watch.out")"
  grep -F 'paused-run' "$state/.watch-triage.log" >/dev/null 2>&1 \
    && fail "an unreachable forge logged paused-run lines: $(cat "$state/.watch-triage.log")"
  pass "an unreachable forge gives no wake and no error output"
}

test_scan_reports_a_passed_run_and_skips_an_answered_line() {
  local dir state out line
  dir=$(run_fixture scan 60); state="$dir/state"
  out=$(FM_STATE_OVERRIDE="$state" FM_PAUSED_RUN_CI_WAIT="$dir/fakebin/fm-ci-wait.sh" \
    FM_FAKE_CI=passed FM_FAKE_CI_LOG="$dir/ci.log" "$CHECK") || fail "the scan failed"
  [ "$out" = "$(printf 'wp-wsp2-step2\ttest:fm-run\tpassed\t%s\tpassed: %s (3 checks passed)' "$RUN_URL" "$RUN_URL")" ] \
    || fail "unexpected scan line: $out"
  line=$(status_declared_wait_line "$state/wp-wsp2-step2.status")
  fm_paused_run_record "$state" wp-wsp2-step2 "$line" passed "$RUN_URL"
  out=$(FM_STATE_OVERRIDE="$state" FM_PAUSED_RUN_CI_WAIT="$dir/fakebin/fm-ci-wait.sh" \
    FM_FAKE_CI=passed FM_FAKE_CI_LOG="$dir/ci.log" "$CHECK") || fail "the second scan failed"
  [ -z "$out" ] || fail "the scan reported an answered line again: $out"
  printf 'paused [wait=job]: rerun [run=%s] until 2099-01-01T00:00:00Z\n' "${RUN_URL%1063}1070" >> "$state/wp-wsp2-step2.status"
  out=$(FM_STATE_OVERRIDE="$state" FM_PAUSED_RUN_CI_WAIT="$dir/fakebin/fm-ci-wait.sh" \
    FM_FAKE_CI=passed FM_FAKE_CI_LOG="$dir/ci.log" "$CHECK") || fail "the third scan failed"
  case $out in *"/actions/runs/1070"*) ;; *) fail "a new declaration was not read again: $out" ;; esac
  pass "the scan reports a passed run, skips an answered line, and reads a new declaration"
}

fm_test_run \
  test_run_target_reads_marker_url_and_elided_url \
  test_finished_run_wakes_once_before_the_deadline \
  test_running_run_does_not_wake \
  test_second_sweep_after_the_wake_does_not_repeat \
  test_unreachable_forge_is_quiet \
  test_scan_reports_a_passed_run_and_skips_an_answered_line
