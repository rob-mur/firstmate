#!/usr/bin/env bash
# Behavior tests for bin/fm-mr-verdict.sh: the MR review prompt's verdict
# becomes one card line and an understand-page size with a question cap.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

VERDICT="$ROOT/bin/fm-mr-verdict.sh"
TMP_ROOT=$(fm_test_tmproot fm-mr-verdict)

verdict() {  # <mode> <json>
  printf '%s' "$2" | bash "$VERDICT" "$1" -
}

test_card_names_the_reviewer_need_and_complexity() {
  assert_equals "$(verdict card '{"verdict":"HUMAN_REVIEW_REQUIRED","repo_tier":"T2","complexity_score":4}')" \
    "Review verdict: second reviewer needed - complexity 4/5" "HUMAN_REVIEW_REQUIRED card line"
  assert_equals "$(verdict card '{"verdict":"AUTO_APPROVE","complexity_score":1}')" \
    "Review verdict: no second reviewer needed - complexity 1/5" "AUTO_APPROVE card line"
  assert_equals "$(verdict card '{"verdict":"NOT_READY","complexity_score":null}')" \
    "Review verdict: not ready for review - complexity unknown" "NOT_READY card line"
  pass "card prints the reviewer need and the complexity score"
}

test_size_follows_the_verdict_with_a_cap() {
  assert_equals "$(verdict size '{"verdict":"AUTO_APPROVE","complexity_score":2}')" \
    $'level: short\nquestions: 3\ncap: 8' "low complexity is a short page"
  assert_equals "$(verdict size '{"verdict":"HUMAN_REVIEW_REQUIRED","complexity_score":1}')" \
    $'level: medium\nquestions: 5\ncap: 15' "a second reviewer raises a short page to medium"
  assert_equals "$(verdict size '{"verdict":"AUTO_APPROVE","complexity_score":3}')" \
    $'level: medium\nquestions: 5\ncap: 15' "complexity 3 is a medium page"
  assert_equals "$(verdict size '{"verdict":"NOT_READY"}')" \
    $'level: medium\nquestions: 5\ncap: 15' "unknown complexity is a medium page"
  assert_equals "$(verdict size '{"verdict":"HUMAN_REVIEW_REQUIRED","complexity_score":5}')" \
    $'level: long\nquestions: 8\ncap: 25' "high complexity is a long page capped at 25"
  pass "size follows the verdict and caps the question count"
}

test_reads_a_file() {
  printf '%s\n' '{"verdict":"AUTO_APPROVE","complexity_score":2}' >"$TMP_ROOT/f1.json"
  assert_equals "$(bash "$VERDICT" card "$TMP_ROOT/f1.json")" \
    "Review verdict: no second reviewer needed - complexity 2/5" "card from a file"
  pass "the verdict JSON can come from a file"
}

test_refuses_input_that_is_not_a_verdict() {
  local bad rc
  for bad in 'nope' '[1]' '{"verdict":"MERGE","complexity_score":2}' \
    '{"verdict":"AUTO_APPROVE"}' '{"verdict":"AUTO_APPROVE","complexity_score":6}' \
    '{"verdict":"AUTO_APPROVE","complexity_score":2.5}' '{"verdict":"AUTO_APPROVE","complexity_score":"2"}'; do
    rc=0
    verdict card "$bad" >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" || rc=$?
    assert_equals "$rc" 2 "input $bad was not refused with exit 2"
    [ ! -s "$TMP_ROOT/out" ] || fail "input $bad printed a card line"
    assert_grep "fm-mr-verdict:" "$TMP_ROOT/err" "input $bad was refused without a reason"
  done
  rc=0
  bash "$VERDICT" card "$TMP_ROOT/missing.json" 2>/dev/null || rc=$?
  assert_equals "$rc" 2 "a missing file was not refused"
  rc=0
  bash "$VERDICT" approve - </dev/null 2>/dev/null || rc=$?
  assert_equals "$rc" 2 "an unknown mode was not refused"
  pass "input that is not a valid verdict object is refused"
}

fm_test_run \
  test_card_names_the_reviewer_need_and_complexity \
  test_size_follows_the_verdict_with_a_cap \
  test_reads_a_file \
  test_refuses_input_that_is_not_a_verdict
