#!/usr/bin/env bash
# Behaviour of bin/fm-ralph-steps.sh: a ralph-made MR is complete only when
# QA, break and /pr each have a recorded result, and a skipped or absent step
# is named.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-ralph-steps.sh"
TMP_ROOT=$(fm_test_tmproot fm-ralph-steps)

DESC_OK="$TMP_ROOT/desc-ok.md"
cat > "$DESC_OK" <<'EOF'
Closes https://example.invalid/issues/42

## Approach

The change goes through the export seam.

## QA checklist

- [ ] Export a report
EOF

DESC_BARE="$TMP_ROOT/desc-bare.md"
printf 'Closes https://example.invalid/issues/42\n\nAdds the export.\n' > "$DESC_BARE"

# run_check <expected-exit> <args>... ; leaves output in OUT.
run_check() {
  local want=$1 got
  shift
  OUT=$(bash "$CHECK" "$@" 2>&1)
  got=$?
  [ "$got" = "$want" ] || fail "exit $got, want $want for $*: $OUT"
}

expect_line() {
  printf '%s\n' "$OUT" | grep -Fxq -- "$1" || fail "missing line '$1' in: $OUT"
}

test_summary_records_every_step() {
  local sum="$TMP_ROOT/sum1.md"
  cat > "$sum" <<'EOF'
### PRs Ready for QA
- https://example.invalid/mr/130 (issue 42: Export) — review round: clean; QA round: all items pass; break round: clean, no advisories; declined: none; growth: 40->38 insertions
EOF
  run_check 0 --description "$DESC_OK" --evidence "$sum"
  expect_line 'qa: recorded'
  expect_line 'break: recorded'
  expect_line 'pr: recorded'
  expect_line 'complete'
  pass "a ralph summary with QA and break verdicts and a /pr description is complete"
}

test_mr_comment_headings_count_as_results() {
  local comments="$TMP_ROOT/comments.md"
  cat > "$comments" <<'EOF'
QA gap — checklist item: Export a report

Ran: curl ...

Advisory: pre-existing defect on main — no change needed in this MR
EOF
  run_check 0 --description "$DESC_OK" --evidence "$comments"
  expect_line 'qa: recorded'
  expect_line 'break: recorded'
  pass "QA gap and break comment headings on the MR count as results"
}

test_missing_steps_are_named() {
  local sum="$TMP_ROOT/sum2.md"
  printf -- '- https://example.invalid/mr/130 — review round: clean\n' > "$sum"
  run_check 1 --description "$DESC_BARE" --evidence "$sum"
  expect_line 'qa: missing'
  expect_line 'break: missing'
  expect_line 'pr: missing'
  expect_line 'incomplete: qa break pr'
  pass "an MR with no QA, break or /pr result names all three"
}

test_skipped_step_is_incomplete_with_reason() {
  local sum="$TMP_ROOT/sum3.md"
  cat > "$sum" <<'EOF'
- https://example.invalid/mr/131 — QA round: skipped: preview not available; break round: clean, no advisories
EOF
  run_check 1 --description "$DESC_OK" --evidence "$sum"
  expect_line 'qa: skipped: preview not available'
  expect_line 'break: recorded'
  expect_line 'incomplete: qa'
  pass "a skipped QA round is incomplete and keeps its reason"
}

test_skip_record_form_is_skipped() {
  local log="$TMP_ROOT/log.md"
  printf 'break skipped: preview not available\nQA round: 2 gaps raised and resolved\n' > "$log"
  run_check 1 --description "$DESC_OK" --evidence "$log"
  expect_line 'qa: recorded'
  expect_line 'break: skipped: preview not available'
  expect_line 'incomplete: break'
  pass "a 'break skipped:' record is skipped, not recorded"
}

test_qa_advisory_is_not_a_break_result() {
  local comments="$TMP_ROOT/qa-advisory.md"
  printf 'Advisory: outside the acceptance criteria\n\nQA round: all items pass\n' > "$comments"
  run_check 1 --description "$DESC_OK" --evidence "$comments"
  expect_line 'break: missing'
  pass "a QA advisory comment does not stand in for a break result"
}

test_usage_errors() {
  run_check 2
  run_check 2 --description "$TMP_ROOT/absent.md"
  run_check 2 --description "$DESC_OK" --bogus
  run_check 0 --help
  pass "missing or unreadable input is a usage error"
}

fm_test_run \
  test_summary_records_every_step \
  test_mr_comment_headings_count_as_results \
  test_missing_steps_are_named \
  test_skipped_step_is_incomplete_with_reason \
  test_skip_record_form_is_skipped \
  test_qa_advisory_is_not_a_break_result \
  test_usage_errors
