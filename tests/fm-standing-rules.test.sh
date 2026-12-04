#!/usr/bin/env bash
# Tests for the standing-rule lookup before a card is raised:
# bin/fm-standing-rules.sh lists the captain's recorded rules that may cover a
# card, and bin/fm-captain-hold.sh hold refuses a new card until those rules
# are read.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOOKUP="$ROOT/bin/fm-standing-rules.sh"
TMP_ROOT=$(fm_test_tmproot fm-standing-rules)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

write_rules() {  # <data-dir>
  mkdir -p "$1"
  cat > "$1/captain-shared.md" <<'EOF'
# Shared captain preferences

<!-- Landing patches on local copies is a comment, never a rule. -->

## Standing authority before raising a card

- Deleting finished runner jobs on a personal project is reversible housekeeping: do it and report it.

```
- Landing patches inside a code fence is never a rule.
```
EOF
  cat > "$1/captain.md" <<'EOF'
# Captain preferences

## Landing patches (standing rule)

- Land every patch the captain asked for on local/patches once its tests pass.
  Never raise a landing card; report each landing as an outcome.
- The sample project uses the personal git address.

Plain paragraph about lunch preferences
that spans two lines.
EOF
}

lookup() {  # <data-dir> <args...>
  local data=$1
  shift
  FM_DATA_OVERRIDE="$data" "$LOOKUP" "$@"
}

test_lookup_lists_rules_that_name_the_action() {
  local data="$TMP_ROOT/lookup/data" out rc=0
  write_rules "$data"
  out=$(lookup "$data" --action "Land the board fix patches on local/patches?" --project sample) || rc=$?
  assert_equals "$rc" 0 "a covering rule was not reported as a candidate"
  assert_contains "$out" "rule $data/captain.md:5 score=" "the landing rule was not listed with its file and line: $out"
  assert_contains "$out" "heading: Landing patches (standing rule)" "the rule's heading was not shown: $out"
  assert_contains "$out" "Never raise a landing card" "a continuation line was not kept with its rule: $out"
  assert_not_contains "$out" "code fence" "a fenced line was read as a rule: $out"
  assert_not_contains "$out" "is a comment" "an HTML comment was read as a rule: $out"
  pass "the lookup lists a rule naming the action with its file, line, and heading"
}

test_lookup_needs_two_matches() {
  local data="$TMP_ROOT/single/data" out rc=0
  write_rules "$data"
  out=$(lookup "$data" --action "Choose a lunch venue?") || rc=$?
  assert_equals "$rc" 3 "a single shared word made a candidate: $out"
  assert_equals "$out" "" "no candidate should print anything"
  rc=0
  out=$(lookup "$data" --action "Choose a lunch venue?" --project sample) || rc=$?
  assert_equals "$rc" 3 "a project name alone made a candidate: $out"
  rc=0
  out=$(lookup "$data" --action "Delete the finished runner jobs?" --project sample) || rc=$?
  assert_equals "$rc" 0 "the housekeeping rule was not matched: $out"
  assert_contains "$out" "captain-shared.md:7 score=4 " "the stems were not matched across word forms: $out"
  assert_contains "$out" "delet" "deleting did not match delete: $out"
  pass "the lookup needs at least two matched terms, and stems match word forms"
}

test_lookup_ranks_project_rules_first() {
  local data="$TMP_ROOT/rank/data" out
  write_rules "$data"
  printf '%s\n' "- The sample project lands patches without asking." >> "$data/captain.md"
  out=$(lookup "$data" --action "Land the patches?" --project sample) || fail "no candidate printed"
  assert_contains "$(printf '%s\n' "$out" | head -1)" "captain.md:11 score=3 " \
    "the rule naming the project did not rank first: $out"
  assert_contains "$(printf '%s\n' "$out" | head -1)" "project:sample" "the project match was not shown: $out"
  out=$(FM_STANDING_RULES_LIMIT=1 lookup "$data" --action "Land the patches?" --project sample) || fail "no candidate printed"
  assert_equals "$(printf '%s\n' "$out" | grep -c '^rule ')" 1 "the candidate limit was not applied: $out"
  out=$(lookup "$data" --action "Land the patches?") || fail "no candidate printed"
  assert_not_contains "$out" "lunch" "a heading match alone made an entry a candidate: $out"
  pass "the lookup ranks a rule naming the project first and honours the limit"
}

test_lookup_sources_and_errors() {
  local data="$TMP_ROOT/errors/data" rc=0 out
  mkdir -p "$data"
  out=$(lookup "$data" --action "Land the patches?") || rc=$?
  assert_equals "$rc" 3 "absent rule files did not mean no candidate"
  mkdir "$data/captain.md"
  rc=0
  out=$(lookup "$data" --action "Land the patches?" 2>&1) || rc=$?
  assert_equals "$rc" 1 "an unreadable rule file was not an error"
  assert_contains "$out" "must be a readable regular file" "the error did not name the problem: $out"
  rc=0
  out=$(lookup "$data" --action "  " 2>&1) || rc=$?
  assert_equals "$rc" 2 "an empty action was not a usage error"
  pass "absent sources match nothing, an unreadable source and an empty action are errors"
}

hold_tests() {
  command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; return 0; }
  [ -n "$TASKS_AXI_BIN" ] || { echo "skip: tasks-axi not found"; return 0; }
  # shellcheck source=tests/captain-hold-helpers.sh
  . "$(dirname "${BASH_SOURCE[0]}")/captain-hold-helpers.sh"
  test_hold_refuses_a_card_a_rule_may_cover
  test_hold_skips_the_lookup_where_the_card_is_settled
  test_hold_raises_the_card_when_the_lookup_cannot_run
}

test_hold_refuses_a_card_a_rule_may_cover() {
  local home out rc=0 show
  home=$(make_home hold-covered)
  write_rules "$home/data"
  out=$(run_captain "$home" hold sample-land --title "Land the sample patch" \
    --reason "Land the patch on local/patches?" --repo sample --option yes --no-link 2>&1) || rc=$?
  assert_equals "$rc" 4 "a card a rule may cover was not refused: $out"
  assert_contains "$out" "captain.md:5" "the refusal did not print the rule: $out"
  assert_contains "$out" "--rules-checked" "the refusal did not name the way past it: $out"
  show=$(tasks_in "$home" show sample-land --full 2>&1 || true)
  assert_not_contains "$show" "hold_kind: captain" "the refused card still reached the backlog: $show"
  run_captain "$home" hold sample-land --title "Land the sample patch" \
    --reason "Land the patch on local/patches?" --repo sample --option yes --no-link --rules-checked >/dev/null \
    || fail "--rules-checked did not raise the card"
  show=$(tasks_in "$home" show sample-land --full)
  assert_contains "$show" "hold_kind: captain" "the checked card was not held"
  out=$(run_captain "$home" hold sample-other --title "Pick a lunch venue" \
    --reason "Which venue?" --repo sample --free-text --no-link 2>&1) \
    || fail "a card no rule covers was refused: $out"
  pass "hold refuses a card a recorded rule may cover until the rules are read"
}

test_hold_skips_the_lookup_where_the_card_is_settled() {
  local home out
  home=$(make_home hold-settled)
  run_captain "$home" hold sample-land --title "Land the sample patch" \
    --reason "Land the patch on local/patches?" --repo sample --option yes --no-link >/dev/null \
    || fail "the first hold failed with no rules recorded"
  write_rules "$home/data"
  out=$(run_captain "$home" hold sample-land --reason "Land the patch on local/patches now?" 2>&1) \
    || fail "a re-hold of an active card was refused: $out"
  out=$(run_captain "$home" hold sample-later --title "Land the later patch" \
    --reason "Land the patch on local/patches?" --repo sample --until 2099-01-01 --option yes --no-link 2>&1) \
    || fail "a captain deferral was refused: $out"
  pass "hold skips the lookup for an active card and a captain deferral"
}

test_hold_raises_the_card_when_the_lookup_cannot_run() {
  local home out
  home=$(make_home hold-broken)
  mkdir -p "$home/data/captain.md"
  out=$(run_captain "$home" hold sample-land --title "Land the sample patch" \
    --reason "Land the patch on local/patches?" --repo sample --option yes --no-link 2>&1) \
    || fail "a lookup that could not run blocked the card: $out"
  assert_contains "$out" "raised unchecked" "the skipped lookup was not noted: $out"
  pass "hold raises the card and says so when the lookup cannot run"
}

test_lookup_lists_rules_that_name_the_action
test_lookup_needs_two_matches
test_lookup_ranks_project_rules_first
test_lookup_sources_and_errors
hold_tests
