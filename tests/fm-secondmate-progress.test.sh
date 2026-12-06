#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031 # each tick subshell sets its own home on purpose.
# Behavior of the parent watcher's secondmate progress check: a local mate that
# owes movement and leaves every movement record in its home unchanged wakes
# the parent once per no-movement episode, re-armed only by movement, while an
# idle routed mate, a moving mate, and a mate inside a declared wait stay quiet.
# The clock is faked by backdating the episode record's since= field and by
# writing status lines whose [at=] and until stamps sit relative to now.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-secondmate-progress)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

# A main home plus one firstmate-shaped secondmate home registered with
# <posture>.  Sets W_MAIN and W_SM.
new_world() {  # <name> <posture-or-empty>
  local w="$TMP_ROOT/$1" field=
  W_MAIN="$w/main"
  W_SM="$w/sm"
  mkdir -p "$W_MAIN/state" "$W_MAIN/data" "$W_MAIN/config" "$W_MAIN/projects" \
    "$W_SM/state" "$W_SM/data" "$W_SM/config" "$W_SM/projects"
  printf 'sm\n' > "$W_SM/.fm-secondmate-home"
  printf '# Backlog\n\n## Queued\n' > "$W_SM/data/backlog.md"
  [ -z "$2" ] || field="posture: $2; "
  printf -- '- sm - fixture mate (home: %s; scope: fixture work; projects: ; %sadded 2026-11-01)\n' \
    "$W_SM" "$field" > "$W_MAIN/data/secondmates.md"
  printf 'window=firstmate:fm-sm\nkind=secondmate\nhome=%s\n' "$W_SM" > "$W_MAIN/state/sm.meta"
}

# A worker in the mate home, with a real git worktree so HEAD moves count.
add_worker() {  # <task>
  local wt="$TMP_ROOT/wt-$1-$RANDOM"
  git init -q "$wt"
  git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m start
  printf 'window=fm-sm:%s\nkind=ship\nworktree=%s\n' "$1" "$wt" > "$W_SM/state/$1.meta"
  printf 'working: started\n' > "$W_SM/state/$1.status"
}

worker_wt() {  # <task>
  sed -n 's/^worktree=//p' "$W_SM/state/$1.meta"
}

utc_hhmm() {  # <epoch> -> HH:MM
  date -u -d "@$1" +%H:%M 2>/dev/null || date -u -r "$1" +%H:%M
}

utc_iso() {  # <epoch> -> YYYY-MM-DDTHH:MMZ
  date -u -d "@$1" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%MZ
}

# Move the current episode's start <seconds> into the past.
backdate() {  # <seconds-ago>
  local f="$W_MAIN/state/.secondmate-progress-sm" since
  [ -f "$f" ] || fail "no episode record to backdate"
  since=$(( $(date +%s) - $1 ))
  sed -i.bak "s/^since=.*/since=$since/" "$f" && rm -f "$f.bak"
}

# Run the parent watcher's progress tick in a subshell that sourced the watcher
# for the main home; prints each wake reason the tick raised.
watcher_tick() {
  (
    export FM_HOME="$W_MAIN" FM_STATE_OVERRIDE="$W_MAIN/state" FM_SECONDMATE_PROGRESS_TICK_SECS=0
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-watch.sh"
    # shellcheck disable=SC2329 # called by the sourced tick
    wake() { printf 'WAKE %s\n' "$1"; }
    secondmate_progress_tick || printf 'TICK FAILED\n'
  )
}

test_idle_routed_mate_never_wakes() {
  local out
  new_world idle routed
  out=$(watcher_tick)
  assert_equals "$out" "" "the first observation woke the parent"
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "an idle routed mate with nothing in flight woke the parent"
  pass "an idle routed mate never wakes the parent"
}

test_moving_drive_mate_never_wakes() {
  local out wt
  new_world moving drive
  add_worker t1
  watcher_tick >/dev/null
  backdate 4000
  printf 'working: halfway\n' >> "$W_SM/state/t1.status"
  out=$(watcher_tick)
  assert_equals "$out" "" "a status append did not count as movement"
  backdate 4000
  wt=$(worker_wt t1)
  git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m step
  out=$(watcher_tick)
  assert_equals "$out" "" "a worker commit did not count as movement"
  backdate 4000
  printf 'draft\n' > "$wt/file.txt"
  out=$(watcher_tick)
  assert_equals "$out" "" "a dirty worktree did not count as movement"
  backdate 4000
  printf -- '- [ ] new item\n' >> "$W_SM/data/backlog.md"
  out=$(watcher_tick)
  assert_equals "$out" "" "a backlog change did not count as movement"
  backdate 4000
  mkdir -p "$W_SM/state/t1.inbox/handled" && : > "$W_SM/state/t1.inbox/handled/1.msg"
  out=$(watcher_tick)
  assert_equals "$out" "" "an inbox acknowledgement did not count as movement"
  backdate 4000
  printf '{"branch":"x"}\n' >> "$W_SM/state/branch-outcomes.jsonl"
  out=$(watcher_tick)
  assert_equals "$out" "" "a branch-outcome row did not count as movement"
  pass "a drive mate that keeps moving never wakes the parent"
}

test_frozen_mate_wakes_once_per_episode() {
  local out
  new_world frozen drive
  add_worker t1
  watcher_tick >/dev/null
  backdate 600
  out=$(watcher_tick)
  assert_equals "$out" "" "the parent woke before the stall threshold"

  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress for 33m: 1 worker(s) in flight; latest t1: working: started" \
    "a frozen mate with a worker did not wake the parent with its evidence"
  assert_contains "$(cat "$W_MAIN/state/.wake-queue" 2>/dev/null)" "secondmate-progress-sm-" "the wake was not queued durably"

  out=$(watcher_tick)
  assert_equals "$out" "" "the same frozen episode woke the parent twice"
  backdate 9000
  out=$(watcher_tick)
  assert_equals "$out" "" "a longer freeze in the same episode woke the parent again"

  printf 'working: unstuck\n' >> "$W_SM/state/t1.status"
  out=$(watcher_tick)
  assert_equals "$out" "" "movement itself woke the parent"
  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress" "a second freeze after movement did not wake the parent"
  pass "a frozen mate wakes the parent once per episode and re-arms only after it moves"
}

test_drive_mate_with_nothing_in_flight() {
  local out now
  new_world drive-idle drive
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "drive posture with nothing in flight" "a quiet drive mate with no summary did not wake the parent"

  new_world drive-summary drive
  now=$(date +%s)
  printf '{"valid":true,"state":"no_active_work","generated_epoch":%s,"idle_since":%s}\n' "$now" "$now" \
    > "$W_SM/state/home-summary.json"
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_equals "$out" "" "a drive mate with a fresh summary was not left to the stopped check"

  new_world duty-idle duty
  watcher_tick >/dev/null
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "an idle duty mate with nothing in flight woke the parent"
  pass "a quiet drive mate wakes only when its summary cannot speak for it"
}

test_declared_wait_not_expired_is_healthy() {
  local out now
  new_world wait-open routed
  add_worker t1
  now=$(date +%s)
  printf 'paused [wait=job] [at=%s]: CI run until %s\n' "$((now - 3000))" "$(utc_iso $((now + 1800)))" \
    >> "$W_SM/state/t1.status"
  watcher_tick >/dev/null
  backdate 3000
  out=$(watcher_tick)
  assert_equals "$out" "" "a worker inside a dated wait woke the parent"

  printf 'paused [wait=review] [at=%s]: waiting on review\n' "$now" >> "$W_SM/state/t1.status"
  watcher_tick >/dev/null
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "a worker in an open-ended declared wait woke the parent"
  pass "a declared wait is healthy until its end passes"
}

test_expired_wait_with_no_movement_wakes() {
  local out now
  new_world wait-expired routed
  add_worker t1
  now=$(date +%s)
  printf 'paused [wait=job] [at=%s]: CI run until %s\n' "$((now - 3000))" "$(utc_iso $((now - 300)))" \
    >> "$W_SM/state/t1.status"
  watcher_tick >/dev/null
  backdate 3000
  out=$(watcher_tick)
  assert_equals "$out" "" "the parent woke inside the grace after the wait ended"

  sed -i.bak '$d' "$W_SM/state/t1.status" && rm -f "$W_SM/state/t1.status.bak"
  # A different line length, so the rewrite registers as movement and starts a new episode.
  printf 'paused [wait=job] [at=%s]: longer CI run until %s\n' "$((now - 3000))" "$(utc_iso $((now - 1200)))" \
    >> "$W_SM/state/t1.status"
  watcher_tick >/dev/null
  backdate 3000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress" "an expired wait with no movement did not wake the parent"
  assert_contains "$out" "declared wait ended $(utc_iso $((now - 1200)))" "the wake did not name when the wait ended"
  pass "an expired declared wait with no movement wakes the parent after the grace"
}

test_mate_waiting_on_parent_is_healthy() {
  local out
  new_world asks drive
  add_worker t1
  printf 'needs-decision [key=shape]: which layout?\n' > "$W_MAIN/state/sm.status"
  watcher_tick >/dev/null
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "a mate waiting on the parent's answer woke the parent"
  pass "a mate whose open report asks the parent stays quiet"
}

test_unreadable_or_remote_mates_are_skipped() {
  local out
  new_world remote drive
  printf 'remote_host=far\n' >> "$W_MAIN/state/sm.meta"
  watcher_tick >/dev/null
  assert_absent "$W_MAIN/state/.secondmate-progress-sm" "a remote mate got an episode record"
  new_world foreign drive
  printf 'other\n' > "$W_SM/.fm-secondmate-home"
  out=$(watcher_tick)
  assert_equals "$out" "" "a home with another identity woke the parent"
  assert_absent "$W_MAIN/state/.secondmate-progress-sm" "a home with another identity got an episode record"
  pass "remote mates and homes with another identity are skipped"
}

# The workload-pruner incident: a drive mate's worker declared a wait on a GPU
# run "until 15:41Z" (time only), the run finished, and nothing moved after.
test_incident_shape_wakes_after_the_grace() {
  local out now at until_epoch
  now=$(date +%s)
  at=$((now - 5400))
  new_world incident drive
  add_worker wp-wsp2-step2
  until_epoch=$(( (now - 600) / 60 * 60 ))
  printf 'paused [wait=job] [at=%s]: main GPU run https://forge.example/actions/runs/1063 (and upload 1064) on 3f71c365 until %sZ\n' \
    "$at" "$(utc_hhmm "$until_epoch")" >> "$W_SM/state/wp-wsp2-step2.status"
  watcher_tick >/dev/null
  backdate 5400
  out=$(watcher_tick)
  assert_equals "$out" "" "the parent woke inside the grace after a time-only wait ended"

  until_epoch=$(( (now - 1200) / 60 * 60 ))
  sed -i.bak '$d' "$W_SM/state/wp-wsp2-step2.status" && rm -f "$W_SM/state/wp-wsp2-step2.status.bak"
  # A different line length, so the rewrite registers as movement and starts a new episode.
  printf 'paused [wait=job] [at=%s]: the main GPU run https://forge.example/actions/runs/1063 (and upload 1064) on 3f71c365 until %sZ\n' \
    "$at" "$(utc_hhmm "$until_epoch")" >> "$W_SM/state/wp-wsp2-step2.status"
  watcher_tick >/dev/null
  backdate 5400
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress for 90m: 1 worker(s) in flight; latest wp-wsp2-step2: paused [wait=job]" \
    "the incident shape did not wake the parent"
  assert_contains "$out" "declared wait ended $(utc_iso "$until_epoch")" "the incident wake did not name when the wait ended"
  out=$(watcher_tick)
  assert_equals "$out" "" "the incident woke the parent twice"
  pass "the workload-pruner incident shape wakes the parent once, 15 minutes after the wait ended"
}

# A work-hours schedule line for mate sm in an Etc/GMT zone chosen so the local
# clock now reads about midday, so <from>-<to> local windows sit safely around now.
work_hours_line() {  # <days> <from-offset-minutes> <to-offset-minutes>
  local now h off zone cur
  now=$(date +%s)
  h=$((10#$(date -u -d "@$now" +%H 2>/dev/null || date -u -r "$now" +%H)))
  off=$((12 - h))
  if [ "$off" -ge 0 ]; then zone="Etc/GMT-$off"; else zone="Etc/GMT+$((-off))"; fi
  cur=$(( 10#$(TZ=$zone date -d "@$now" +%H 2>/dev/null || TZ=$zone date -r "$now" +%H) * 60 \
    + 10#$(TZ=$zone date -d "@$now" +%M 2>/dev/null || TZ=$zone date -r "$now" +%M) ))
  printf 'sm %s %02d:%02d-%02d:%02d %s\n' "$1" $(((cur + $2) / 60)) $(((cur + $2) % 60)) \
    $(((cur + $3) / 60)) $(((cur + $3) % 60)) "$zone"
}

# The intake incident: a duty mate whose only child meta is a stale record
# whose latest line is a done from 13 days earlier, checked on a Sunday evening.
test_stale_done_child_is_not_in_flight() {
  local out now
  now=$(date +%s)
  new_world intake 'duty offered-item-taken'
  add_worker pinocchio-litellm-mr
  printf 'done [at=%s]: ready in branch fm/pinocchio-litellm-mr\n' "$((now - 13 * 86400))" \
    >> "$W_SM/state/pinocchio-litellm-mr.status"
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_equals "$out" "" "a duty mate whose only worker reported done long ago woke the parent"

  new_world intake-hours 'duty offered-item-taken'
  add_worker pinocchio-litellm-mr
  printf 'done [at=%s]: ready in branch fm/pinocchio-litellm-mr\n' "$((now - 13 * 86400))" \
    >> "$W_SM/state/pinocchio-litellm-mr.status"
  work_hours_line Mon-Fri -180 -120 > "$W_MAIN/config/secondmate-work-hours"
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_equals "$out" "" "the intake shape outside work hours woke the parent"

  new_world done-and-live 'duty offered-item-taken'
  add_worker old
  printf 'done [at=%s]: finished\n' "$((now - 13 * 86400))" >> "$W_SM/state/old.status"
  printf 'resolved [at=%s]: landed\n' "$((now - 13 * 86400))" >> "$W_SM/state/old.status"
  add_worker live
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress for 33m: 1 worker(s) in flight; latest live: working: started" \
    "a stalled live worker beside a finished one did not wake the parent once"
  out=$(watcher_tick)
  assert_equals "$out" "" "the stalled live worker woke the parent twice"
  pass "a worker whose latest report is done is not in flight; a live one still wakes once"
}

test_work_hours_mate() {
  local out
  new_world hours-in 'duty offered-item-taken'
  add_worker t1
  work_hours_line daily -180 180 > "$W_MAIN/config/secondmate-work-hours"
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress for 33m" "a work-hours mate stalled inside its hours did not wake the parent"
  out=$(watcher_tick)
  assert_equals "$out" "" "a work-hours mate woke the parent twice in one episode"

  new_world hours-out 'duty offered-item-taken'
  add_worker t1
  work_hours_line daily 120 180 > "$W_MAIN/config/secondmate-work-hours"
  watcher_tick >/dev/null
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "a work-hours mate stalled outside its hours woke the parent"

  new_world hours-opened 'duty offered-item-taken'
  add_worker t1
  work_hours_line daily -10 180 > "$W_MAIN/config/secondmate-work-hours"
  watcher_tick >/dev/null
  backdate 100000
  out=$(watcher_tick)
  assert_equals "$out" "" "a stall counted time from before the work-hours window opened"

  new_world hours-other 'duty offered-item-taken'
  add_worker t1
  work_hours_line daily 120 180 | sed 's/^sm /other /' > "$W_MAIN/config/secondmate-work-hours"
  printf 'sm Mon-Fri 9:00-18:00\n' >> "$W_MAIN/config/secondmate-work-hours"
  watcher_tick >/dev/null
  backdate 2000
  out=$(watcher_tick)
  assert_contains "$out" "WAKE check: secondmate sm made no progress" \
    "a mate with no valid schedule line of its own was skipped"
  pass "a work-hours mate wakes once inside its hours, never outside, counting from the opening"
}

fm_test_run test_idle_routed_mate_never_wakes test_moving_drive_mate_never_wakes \
  test_frozen_mate_wakes_once_per_episode test_drive_mate_with_nothing_in_flight \
  test_declared_wait_not_expired_is_healthy test_expired_wait_with_no_movement_wakes \
  test_mate_waiting_on_parent_is_healthy test_unreadable_or_remote_mates_are_skipped \
  test_incident_shape_wakes_after_the_grace test_stale_done_child_is_not_in_flight \
  test_work_hours_mate
