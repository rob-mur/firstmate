#!/usr/bin/env bash
# Tests for bin/fm-self-follow.sh: the opt-in, watcher-driven follower of the
# self-update source branch (config/self-update-source with "auto").
#
# The guarantees under test:
#   - A home without the file, or with it but without "auto", is untouched:
#     poll prints nothing, starts nothing, and writes no follower state.
#   - When the source branch moves, poll starts exactly one update run for that
#     commit, and the next poll after it finishes rings ONE wake naming the
#     primary's old..new commits and whether instructions changed.
#   - A commit is tried at most once: a refused target rings one wake with the
#     refusal reason and is never retried, while a later move of the branch is a
#     new target and is tried in turn.
#   - After a move, the restart list goes to the second mate restart command and
#     the nudge list gets the re-read steer, and every mate outcome lands in the
#     same single wake; a refusal restarts no one.
#   - An unusable opted-in file and an unreadable branch each report once.
#   - The watcher runs the poll on its check sweep only when the file exists.
# Real git repositories stand in for the fork; the update, restart, and send
# commands are logged wrappers or fakes through the script's documented
# FM_SELF_FOLLOW_*_BIN seams.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

FOLLOW="$ROOT/bin/fm-self-follow.sh"
fm_git_identity fmtest fmtest@example.com
TMP_ROOT=$(fm_test_tmproot fm-self-follow-tests)

# A world: a bare origin, a bare fork cloned from it, the firstmate primary
# cloned from origin with the fork added as remote "fork", a seed clone to push
# fork commits from, a home with state/ and config/, and logged fakes for the
# restart and send commands. Echoes the world dir.
new_world() {
  local w="$TMP_ROOT/$1"
  mkdir -p "$w/home/state" "$w/home/config" "$w/bin" "$w/log"
  git init -q --bare "$w/origin.git"
  git -C "$w/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$w/origin.git" "$w/seed" 2>/dev/null
  printf 'v1\n' > "$w/seed/AGENTS.md"
  printf 'r1\n' > "$w/seed/README.md"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm c1
  git -C "$w/seed" push -q origin main
  git clone -q --bare "$w/origin.git" "$w/fork.git"
  git clone -q "$w/origin.git" "$w/main"
  git -C "$w/main" remote add fork "$w/fork.git"
  git -C "$w/seed" remote add fork "$w/fork.git"

  cat > "$w/bin/restart" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$w/log/restart"
cat "$w/restart.out" 2>/dev/null
exit "\$(cat "$w/restart.rc" 2>/dev/null || echo 0)"
SH
  cat > "$w/bin/send" <<SH
#!/usr/bin/env bash
printf '%s|%s\n' "\$1" "\$2" >> "$w/log/send"
SH
  # The real update command, logged so the tests can count runs.
  cat > "$w/bin/update" <<SH
#!/usr/bin/env bash
printf 'run\n' >> "$w/log/update"
exec "$ROOT/bin/fm-update.sh" "\$@"
SH
  chmod +x "$w/bin/restart" "$w/bin/send" "$w/bin/update"
  printf '%s\n' "$w"
}

# Push one commit to the fork's main. mode=instr changes AGENTS.md; mode=readme
# changes only README.md. Echoes the new commit.
bump_fork() {
  local w=$1 mode=$2
  if [ "$mode" = instr ]; then
    printf 'v-%s\n' "$RANDOM" >> "$w/seed/AGENTS.md"
  else
    printf 'r-%s\n' "$RANDOM" >> "$w/seed/README.md"
  fi
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm "fork-$mode-$RANDOM"
  git -C "$w/seed" push -q -f fork HEAD:main
  git -C "$w/seed" rev-parse HEAD
}

source_line() {
  printf '%s\n' "$2" > "$1/home/config/self-update-source"
}

poll() {
  local w=$1
  FM_HOME="$w/home" FM_ROOT_OVERRIDE="$w/main" \
    FM_SELF_FOLLOW_UPDATE_BIN="${UPDATE_BIN:-$w/bin/update}" \
    FM_SELF_FOLLOW_RESTART_BIN="$w/bin/restart" \
    FM_SELF_FOLLOW_SEND_BIN="$w/bin/send" \
    FM_SELF_FOLLOW_LS_REMOTE_SECS=10 \
    "$FOLLOW" poll 2>/dev/null
}

# Wait for a detached run to finish: its running marker is gone and its lock is
# free.
wait_run() {
  local w=$1 i=0
  while [ -e "$w/home/state/.self-follow/running" ] || [ -e "$w/home/state/.self-follow.lock" ]; do
    i=$((i + 1))
    [ "$i" -lt 600 ] || fail "the detached update run did not finish"
    sleep 0.1
  done
}

count_lines() {
  if [ -f "$1" ]; then grep -c '' "$1"; else echo 0; fi
}

queued_follow_wakes() {
  grep -c 'check: self-follow:' "$1/home/state/.wake-queue" 2>/dev/null || echo 0
}

# --- S1: a home that has not opted in is untouched -----------------------------
test_not_opted_in_is_silent() {
  local w out
  w=$(new_world s1)
  bump_fork "$w" instr >/dev/null
  out=$(poll "$w")
  assert_equals "$out" "" "a home without the file must stay silent"
  source_line "$w" "fork main rebuilt"
  out=$(poll "$w")
  assert_equals "$out" "" "a home without the auto flag must stay silent"
  source_line "$w" "fork"
  out=$(poll "$w")
  assert_equals "$out" "" "an unusable file without auto is not the follower's to report"
  [ ! -e "$w/home/state/.self-follow" ] || fail "a home that has not opted in got follower state"
  assert_equals "$(count_lines "$w/log/update")" 0 "a home that has not opted in ran an update"
  pass "S1 a home without config/self-update-source auto is untouched"
}

# --- S2: a move runs once and rings one wake; a later move runs again ----------
test_moves_once_per_target() {
  local w out old new newer
  w=$(new_world s2)
  old=$(git -C "$w/main" rev-parse --short HEAD)
  source_line "$w" "fork main rebuilt auto"

  out=$(poll "$w")
  assert_equals "$out" "" "a branch on the primary's own commit must stay silent"
  assert_equals "$(count_lines "$w/log/update")" 0 "a branch on the primary's own commit started a run"

  new=$(bump_fork "$w" instr)
  out=$(poll "$w")
  assert_equals "$out" "" "the poll that starts a run stays silent"
  wait_run "$w"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$new" "the primary did not follow the fork"

  out=$(poll "$w")
  assert_contains "$out" "firstmate moved $old..$(git -C "$w/main" rev-parse --short "$new") to fork main" "the wake names old..new"
  assert_contains "$out" "instructions changed (AGENTS.md): re-read AGENTS.md" "the wake asks for a re-read"
  assert_contains "$out" "second mates: none live" "the wake states the mate outcome"
  assert_equals "$(queued_follow_wakes "$w")" 1 "the move must queue exactly one wake"

  out="$(poll "$w")$(poll "$w")"
  assert_equals "$out" "" "a handled target must not ring again"
  assert_equals "$(count_lines "$w/log/update")" 1 "a handled target must not run again"
  assert_equals "$(queued_follow_wakes "$w")" 1 "a handled target queued another wake"

  newer=$(bump_fork "$w" readme)
  poll "$w" >/dev/null
  wait_run "$w"
  out=$(poll "$w")
  assert_contains "$out" "instructions unchanged" "a README-only move says so"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$newer" "the next move was not followed"
  assert_equals "$(count_lines "$w/log/update")" 2 "the next move must run once"
  pass "S2 each new commit on the branch runs one update and rings one wake"
}

# --- S3: a refused target rings once with its reason and is never retried ------
test_refused_target_is_not_retried() {
  local w out before
  w=$(new_world s3)
  source_line "$w" "fork main rebuilt auto"
  printf 'home only\n' > "$w/main/home-only.txt"
  git -C "$w/main" add home-only.txt
  git -C "$w/main" commit -qm home-only-fix
  before=$(git -C "$w/main" rev-parse HEAD)
  printf 'restarted: sm1\n' > "$w/restart.out"

  bump_fork "$w" instr >/dev/null
  poll "$w" >/dev/null
  wait_run "$w"
  out=$(poll "$w")
  assert_contains "$out" "firstmate did not move to fork main" "a refusal must ring"
  assert_contains "$out" "home commit $(git -C "$w/main" rev-parse --short HEAD) home-only-fix is not in it by patch id or subject" "the refusal names its reason"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$before" "a refused target moved the primary"
  assert_equals "$(count_lines "$w/log/restart")" 0 "a refusal must restart no one"

  out="$(poll "$w")$(poll "$w")$(poll "$w")"
  assert_equals "$out" "" "a refused target must not ring again"
  assert_equals "$(count_lines "$w/log/update")" 1 "a refused target must not be retried"
  assert_equals "$(queued_follow_wakes "$w")" 1 "a refused target queued another wake"
  pass "S3 a refused target rings once with its reason and is never retried"
}

# --- S4: mate restarts, nudges, and skips all land in the one wake -------------
test_mate_outcomes_in_one_wake() {
  local w out
  w=$(new_world s4)
  source_line "$w" "fork main auto"
  cat > "$w/bin/fake-update" <<SH
#!/usr/bin/env bash
printf 'run\n' >> "$w/log/update"
git -C "$w/main" fetch -q fork main
git -C "$w/main" merge -q --ff-only fork/main
echo "firstmate: updated a..b (instructions changed: AGENTS.md)"
echo "secondmate sm3: skipped: dirty working tree"
echo "reread-firstmate: yes"
echo "restart-secondmates: fm-sm1 fm-sm2"
echo "nudge-secondmates: fm-sm4"
SH
  chmod +x "$w/bin/fake-update"
  printf 'restarted: sm1\nunreached: sm2: no answer\nsummary: 1 restarted\n' > "$w/restart.out"
  printf '3\n' > "$w/restart.rc"

  bump_fork "$w" instr >/dev/null
  UPDATE_BIN="$w/bin/fake-update" poll "$w" >/dev/null
  wait_run "$w"
  out=$(UPDATE_BIN="$w/bin/fake-update" poll "$w")

  assert_equals "$(printf '%s\n' "$out" | grep -c '')" 1 "the outcome must be one line"
  assert_contains "$out" "restarted: sm1" "a restarted mate is reported"
  assert_contains "$out" "unreached: sm2: no answer" "an unreached mate is reported"
  assert_contains "$out" "re-read message sent: fm-sm4" "a nudged mate is reported"
  assert_contains "$out" "left as-is: sm3: skipped: dirty working tree" "a skipped mate is reported"
  assert_equals "$(cat "$w/log/restart")" "fm-sm1 fm-sm2" "the restart list must go to the restart command"
  assert_contains "$(cat "$w/log/send")" "fm-sm4|firstmate was updated to the latest - please re-read your AGENTS.md" "the nudge list gets the re-read steer"
  assert_equals "$(queued_follow_wakes "$w")" 1 "the move must queue exactly one wake"
  pass "S4 every second mate outcome lands in the one wake"
}

# --- S5: an unusable opted-in file and an unreadable branch report once --------
test_problems_report_once() {
  local w out
  w=$(new_world s5)
  source_line "$w" "nosuchremote main auto"
  out=$(poll "$w")
  assert_contains "$out" "config/self-update-source is unusable" "an unusable opted-in file must ring"
  out=$(poll "$w")
  assert_equals "$out" "" "an unchanged config error must not ring again"

  source_line "$w" "$w/missing.git main auto"
  out="$(poll "$w")$(poll "$w")"
  assert_equals "$out" "" "a short outage must stay silent"
  out=$(poll "$w")
  assert_contains "$out" "cannot read $w/missing.git main for 3 checks in a row" "a lasting outage must ring"
  out=$(poll "$w")
  assert_equals "$out" "" "a lasting outage must ring once"
  assert_equals "$(count_lines "$w/log/update")" 0 "no update may run without a readable branch"
  pass "S5 an unusable opted-in file and an unreadable branch each report once"
}

# --- S6: the watcher runs the poll on its check sweep, gated by the file ----------
# shellcheck disable=SC2016 # the expected text is literal watcher source
test_watcher_hook() {
  local body
  body=$(sed -n '/Opt-in following of the self-update source branch/,/^    fi$/p' "$ROOT/bin/fm-watch.sh")
  assert_contains "$body" 'if [ -e "$FM_HOME/config/self-update-source" ]; then' "the hook must be gated by the file"
  assert_contains "$body" '"$SCRIPT_DIR/fm-self-follow.sh" poll' "the hook must run the poll"
  assert_contains "$body" 'reason="check: self-follow: ' "the hook must ring a self-follow wake"
  pass "S6 the watcher runs the follower poll only when the file exists"
}

test_not_opted_in_is_silent
test_moves_once_per_target
test_refused_target_is_not_retried
test_mate_outcomes_in_one_wake
test_problems_report_once
test_watcher_hook

echo "# all fm-self-follow tests passed"
