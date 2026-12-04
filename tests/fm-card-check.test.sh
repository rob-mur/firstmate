#!/usr/bin/env bash
# Behavior tests for bin/fm-card-check.sh: one pass over a home's open captain
# calls that re-sends a secondmate hold the parent no longer shows, re-raises a
# main hold whose card a board question back moved off the captain column,
# flags option answers, broken cards and duplicate cards, records each finding
# once in state/card-check.status, and writes nothing on a second pass with
# nothing new. Fixtures only: fake homes, a fake board outbox and a fake
# broken-verdicts file; no live board, pane or forge.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-card-check)
TASKS_AXI_BIN=$(command -v tasks-axi)
CHECK="$ROOT/bin/fm-card-check.sh"

# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-classify-lib.sh"
RAISED_AT=2026-12-04T12:00:00Z
RAISED=$(fm_utc_iso_to_epoch "$RAISED_AT")
ANSWERED_AT=2026-12-04T13:33:00Z
NOW=$((RAISED + 3 * 3600))

in_home() {  # <home> <command args...>
  local home=$1
  shift
  REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$@"
}

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

hold() {  # <home> <task-id> <hold args...>
  local home=$1 id=$2
  shift 2
  FM_CAPTAIN_HOLD_NOW=$RAISED_AT in_home "$home" "$ROOT/bin/fm-captain-hold.sh" hold "$id" \
    --title "Decide $id" --reason "Should $id go ahead?" \
    --option "yes=Go ahead" --option "no=Stop" "$@" >/dev/null 2>&1 \
    || fail "could not hold $id"
}

check() {  # <home> [args...]
  local home=$1
  shift
  FM_CARD_CHECK_NOW=$NOW in_home "$home" "$CHECK" "$@"
}

raised_at() {  # <home> <task-id>
  FM_CAPTAIN_CALLS_PR_CHECK=0 in_home "$1" "$ROOT/bin/fm-captain-calls.sh" \
    | jq -r --arg t "$2" '.calls[] | select(.task == $t) | .raised_at'
}

with_outbox() {  # <home>: point config/board-outbox at a fresh fake outbox
  local home=$1
  mkdir -p "$home/board"
  : > "$home/board/outbox.jsonl"
  printf '%s\n' "$home/board/outbox.jsonl" > "$home/config/board-outbox"
}

answer_on_board() {  # <home> <task-id> [option]
  local home=$1 task=$2 option=${3:-}
  jq -cn --arg at "$ANSWERED_AT" --arg key "$task" --arg task "$task" --arg opt "$option" \
    '{at: $at, kind: "answer", key: $key, home: "main", task: $task}
     + (if $opt == "" then {option: null, text: "What does this cost?"} else {option: $opt} end)' \
    >> "$home/board/outbox.jsonl"
}

test_question_back_on_a_main_hold_is_put_back_and_a_second_pass_is_silent() {
  local home out before after
  home=$(make_home question-back)
  hold "$home" gpu-runner-large-token
  with_outbox "$home"
  answer_on_board "$home" gpu-runner-large-token
  before=$(raised_at "$home" gpu-runner-large-token)
  out=$(check "$home") || fail "the card check failed: $out"
  assert_contains "$out" "card check: gpu-runner-large-token: still waiting on the captain but its card left the captain column on a board question back at $ANSWERED_AT, never handled; put back on the captain column (hold re-raised)" \
    "the question back was not flagged and put back: $out"
  after=$(raised_at "$home" gpu-runner-large-token)
  [ "$after" != "$before" ] || fail "the hold was not re-raised: still $after"
  grep -qF "card check: gpu-runner-large-token:" "$home/state/card-check.status" \
    || fail "the repair is not in the record"
  [ ! -e "$home/state/.card-check-seen" ] || fail "a repaired finding stayed in the ledger"

  cp "$home/state/card-check.status" "$TMP_ROOT/record-before"
  out=$(check "$home") || fail "the second pass failed: $out"
  assert_equals "" "$out" "the second pass reported something"
  cmp -s "$TMP_ROOT/record-before" "$home/state/card-check.status" || fail "the second pass changed the record"
  [ ! -e "$home/state/.card-check-seen" ] || fail "the second pass created a ledger"
  pass "a question back on a main hold is put back once and a second pass is silent"
}

test_option_answer_is_flagged_once_and_handled_is_named() {
  local home out
  home=$(make_home option-answer)
  hold "$home" pick-region
  with_outbox "$home"
  answer_on_board "$home" pick-region yes
  printf '{"key":"pick-region","at":"2026-12-04T13:40:00Z"}\n' > "$home/board/handled.jsonl"
  out=$(check "$home") || fail "the card check failed: $out"
  assert_contains "$out" "card check: pick-region: still waiting on the captain but its card left the captain column on a board answer (option yes) at $ANSWERED_AT, marked handled; flagged" \
    "the option answer was not flagged as handled: $out"
  grep -qx $'left\tpick-region\t'"$ANSWERED_AT" "$home/state/.card-check-seen" \
    || fail "the flagged finding is not in the ledger"
  out=$(check "$home") || fail "the second pass failed"
  assert_equals "" "$out" "a flagged finding was recorded twice"
  assert_equals 1 "$(wc -l < "$home/state/card-check.status" | tr -d ' ')" "the record holds more than one line"
  pass "an option answer is flagged once and says it was marked handled"
}

test_answer_inside_grace_or_before_the_raise_is_not_a_finding() {
  local home out
  home=$(make_home grace)
  hold "$home" fresh-answer
  with_outbox "$home"
  answer_on_board "$home" fresh-answer
  out=$(FM_CARD_CHECK_ANSWER_GRACE=$((4 * 3600)) in_home "$home" env FM_CARD_CHECK_NOW="$NOW" "$CHECK") \
    || fail "the card check failed"
  assert_equals "" "$out" "an answer inside the grace window was flagged"
  jq -cn '{at: "2026-12-04T11:00:00Z", kind: "answer", key: "fresh-answer", option: "yes"}' > "$home/board/outbox.jsonl"
  out=$(check "$home") || fail "the card check failed"
  assert_equals "" "$out" "an answer from before the call was raised was flagged"
  [ ! -e "$home/state/card-check.status" ] || fail "a record was written with nothing wrong"
  pass "an answer inside the grace window or before the raise is not a finding"
}

test_dry_run_writes_nothing() {
  local home out before
  home=$(make_home dry-run)
  hold "$home" dry-task
  with_outbox "$home"
  answer_on_board "$home" dry-task
  before=$(raised_at "$home" dry-task)
  out=$(check "$home" --dry-run) || fail "the dry run failed"
  assert_contains "$out" "would run fm-captain-hold.sh restamp dry-task" "the dry run did not name its repair: $out"
  assert_equals "$before" "$(raised_at "$home" dry-task)" "the dry run re-raised the hold"
  [ ! -e "$home/state/card-check.status" ] && [ ! -e "$home/state/.card-check-seen" ] \
    || fail "the dry run wrote a record"
  pass "a dry run names its repairs and writes nothing"
}

test_secondmate_hold_the_parent_no_longer_shows_is_resent() {
  local parent mate out
  parent=$(make_home parent)
  mate=$(make_home mate)
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$mate/.fm-secondmate-parent"
  hold "$mate" cd-933-rollout
  grep -qF 'key=captain-hold-cd-933-rollout-1' "$parent/state/mate.status" \
    || fail "the hold did not reach the parent: $(cat "$parent/state/mate.status" 2>/dev/null)"
  out=$(check "$mate") || fail "the card check failed"
  assert_equals "" "$out" "a shown hold was flagged"

  : > "$parent/state/mate.status"
  out=$(check "$mate") || fail "the card check failed: $out"
  assert_contains "$out" "card check: cd-933-rollout: held for the captain here but the parent shows no card for it; card re-sent to the parent" \
    "the missing card was not re-sent: $out"
  grep -qF 'needs-decision [key=captain-hold-cd-933-rollout-1]' "$parent/state/mate.status" \
    || fail "the parent still shows no card: $(cat "$parent/state/mate.status")"
  out=$(check "$mate") || fail "the second pass failed"
  assert_equals "" "$out" "the second pass reported something"
  pass "a secondmate hold the parent no longer shows is re-sent"
}

test_broken_and_duplicate_cards_are_flagged() {
  local home out
  home=$(make_home broken)
  printf 'needs-decision [key=q-one] [at=%s]: First question?\nneeds-decision [key=q-two] [at=%s]: Second question?\n' \
    "$RAISED" "$RAISED" > "$home/state/twin.status"
  : > "$home/state/twin.meta"
  printf '/bin/false\n' > "$home/config/board-verdicts-command"
  jq -n --arg at "$(date -u +%FT%TZ)" '{as_of: $at, cards: [
      {key: "twin.q-one", reason: "no link for PR 91", owner_home_id: "main", version: "v1"}]}' \
    > "$home/state/board-broken.json"
  out=$(check "$home") || fail "the card check failed: $out"
  assert_contains "$out" "card check: twin.q-one: the board page check faults this card: no link for PR 91; flagged" \
    "the broken card was not flagged: $out"
  assert_contains "$out" "card check: twin.q-two: one of 2 open cards for task twin of home main" \
    "the duplicate card was not flagged: $out"
  out=$(check "$home") || fail "the second pass failed"
  assert_equals "" "$out" "flagged findings were recorded again"
  pass "broken and duplicate cards are flagged once"
}

test_usage() {
  local rc
  "$CHECK" --help | grep -q 'fm-card-check.sh \[--dry-run\]' || fail "help does not show usage"
  set +e; "$CHECK" --bogus >/dev/null 2>&1; rc=$?; set -e
  assert_equals 2 "$rc" "an unknown flag did not exit 2"
  pass "usage"
}

fm_test_run \
  test_question_back_on_a_main_hold_is_put_back_and_a_second_pass_is_silent \
  test_option_answer_is_flagged_once_and_handled_is_named \
  test_answer_inside_grace_or_before_the_raise_is_not_a_finding \
  test_dry_run_writes_nothing \
  test_secondmate_hold_the_parent_no_longer_shows_is_resent \
  test_broken_and_duplicate_cards_are_flagged \
  test_usage
