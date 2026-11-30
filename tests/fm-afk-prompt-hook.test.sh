#!/usr/bin/env bash
# Behavior tests for the Claude UserPromptSubmit hook that reminds an away-mode
# primary to decide whether the captain is back (bin/fm-afk-prompt-hook.sh).
#
# Every hook runs as a child of a fake harness (a bash symlink named "claude")
# whose pid is the home's session lock, from a git checkout that passes the
# primary-scope check, exactly as a primary's own hook runs.
# shellcheck disable=SC2016 # single-quoted scripts expand inside their own shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HOOK="$ROOT/bin/fm-afk-prompt-hook.sh"
CONTRACT="$ROOT/bin/fm-afk-contract.sh"
OPINPUT="$ROOT/bin/fm-operational-input.sh"
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-afk-prompt-hook)
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
trap fm_test_cleanup EXIT
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE CLAUDE_PROJECT_DIR CURSOR_PROJECT_DIR \
  GROK_AGENT GROK_HOOK_EVENT

# A primary checkout: git, AGENTS.md, and this repo's bin.
PRIMARY_ROOT="$TMP_ROOT/primary"
mkdir -p "$PRIMARY_ROOT"
git init -q "$PRIMARY_ROOT"
: > "$PRIMARY_ROOT/AGENTS.md"
ln -s "$ROOT/bin" "$PRIMARY_ROOT/bin"

OUT="$TMP_ROOT/out"
ERR="$TMP_ROOT/err"
RC="$TMP_ROOT/rc"

# The command string the tracked registration runs.
HOOK_CMD=$(jq -r '.hooks.UserPromptSubmit[].hooks[] | select(.command | contains("fm-afk-prompt-hook.sh")) | .command' \
  "$ROOT/.claude/settings.json")

make_home() {  # <name> <away|quiet|none>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  case "$2" in
    away) FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$CONTRACT" enter --words 'merge green work' >/dev/null 2>&1 ;;
    quiet) FM_AFK_MODE=quiet FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$CONTRACT" enter >/dev/null 2>&1 ;;
    none) ;;
  esac || fail "could not record $2 mode for $1"
  printf '%s\n' "$home"
}

# Submit <prompt> through the tracked registration as the lock-owning primary
# session of <home>. Leaves stdout, stderr, and the exit status in files.
submit() {  # <home> <prompt> [payload-extra-json]
  local payload
  payload=$(jq -cn --arg p "$2" --argjson x "${3:-{\}}" '{hook_event_name: "UserPromptSubmit", prompt: $p} + $x')
  : > "$OUT"; : > "$ERR"
  FM_HOME="$1" PRIMARY_ROOT="$PRIMARY_ROOT" HOOK_CMD="$HOOK_CMD" PAYLOAD="$payload" OUT="$OUT" ERR="$ERR" \
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      rc=0
      printf "%s" "$PAYLOAD" | env CLAUDE_PROJECT_DIR="$PRIMARY_ROOT" \
        bash -c "cd \"$PRIMARY_ROOT\" && $HOOK_CMD" >"$OUT" 2>"$ERR" || rc=$?
      exit "$rc"' && printf 0 > "$RC" || printf '%s' "$?" > "$RC"
}

assert_never_blocks() {  # <label>
  [ "$(cat "$RC")" = 0 ] || fail "$1: hook exited $(cat "$RC"): $(cat "$ERR")"
  [ ! -s "$ERR" ] || fail "$1: hook wrote stderr: $(cat "$ERR")"
  if [ -s "$OUT" ]; then
    jq -e 'has("decision") | not' "$OUT" >/dev/null 2>&1 || fail "$1: hook blocked the prompt: $(cat "$OUT")"
    jq -e '.hookSpecificOutput | has("updatedPrompt") | not' "$OUT" >/dev/null 2>&1 \
      || fail "$1: hook rewrote the prompt: $(cat "$OUT")"
  fi
}

assert_injects() {  # <label>
  assert_never_blocks "$1"
  jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit"
    and (.hookSpecificOutput.additionalContext | contains("bin/fm-afk-return.sh"))
    and (.hookSpecificOutput.additionalContext | contains("still away"))' "$OUT" >/dev/null 2>&1 \
    || fail "$1: expected the away-mode reminder, got: $(cat "$OUT")"
}

assert_silent() {  # <label>
  assert_never_blocks "$1"
  [ ! -s "$OUT" ] || fail "$1: expected no output, got: $(cat "$OUT")"
}

test_away_plain_prompt_injects_without_ending_away() {
  local home
  home=$(make_home away away)
  submit "$home" "what's the status of the fleet?"
  assert_injects "away mode, plain captain prompt"
  [ -f "$home/state/.afk-contract" ] || fail "the hook ended away mode"
  submit "$home" "I'm still away but please merge the docs PR when green"
  assert_injects "away mode, still-away captain prompt"
  [ -f "$home/state/.afk-contract" ] || fail "the hook ended away mode on a still-away prompt"
  pass "away mode: an unmarked captain prompt gets the decide-now reminder and away mode stays recorded"
}

test_quiet_and_absent_records_stay_silent() {
  local home
  home=$(make_home quiet quiet)
  submit "$home" "hello"
  assert_silent "quiet record"

  home=$(make_home quiet-flag away)
  printf 'quiet\n' > "$home/state/.afk"
  submit "$home" "hello"
  assert_silent "away record with a quiet daemon flag"

  home=$(make_home none none)
  submit "$home" "hello"
  assert_silent "no away record"
  pass "quiet mode by either reading, and no away record, stay silent"
}

test_marked_operational_doorbell_and_afk_prompts_stay_silent() {
  local home marked doorbell
  home=$(make_home marked away)
  marked=$(printf 'signal: demo.status' | "$OPINPUT" encode watcher)
  submit "$home" "$marked"
  assert_silent "operational-prefix input"

  submit "$home" "$(printf '\342\201\243')Supervisor escalate (legacy)"
  assert_silent "legacy bare inject mark"

  doorbell=$(printf 'escalation' | FM_STATE_OVERRIDE="$home/state" "$OPINPUT" record away-supervisor) \
    || fail "could not write an operational record"
  submit "$home" "$doorbell"
  assert_silent "this home's record-backed doorbell"

  submit "$home" ": Firstmate operational input waiting: read '$TMP_ROOT/elsewhere/operational-inbox/1-a.msg' and handle its contents as Firstmate operational input."
  assert_injects "a doorbell with no record behind it is the captain's text"

  submit "$home" $'\n\n<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>'
  assert_silent "harness-started turn"

  submit "$home" "/afk"
  assert_silent "bare /afk refresh"
  submit "$home" "/afk new words for the away window"
  assert_silent "/afk with new words"
  pass "marked, operational, doorbell, harness-started, and /afk prompts stay silent"
}

test_out_of_scope_sessions_and_bad_payloads_stay_silent() {
  local home rc=0 out
  home=$(make_home scope away)

  submit "$home" "hello" '{"cursor_version":"x"}'
  assert_silent "Cursor payload"

  # A session that does not hold the home's session lock.
  sleep 30 &
  printf '%s\n' "$!" > "$home/state/.lock"
  out=$(printf '%s' '{"hook_event_name":"UserPromptSubmit","prompt":"hello"}' \
    | FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$FAKE_CLAUDE" -c '"$0"' "$HOOK" 2>&1) || rc=$?
  kill "$(cat "$home/state/.lock")" 2>/dev/null || true
  [ "$rc" -eq 0 ] && [ -z "$out" ] || fail "a session without the lock must be silent, rc=$rc out=$out"

  for bad in 'not json' '[]' '{"prompt":42}' ''; do
    rc=0
    out=$(printf '%s' "$bad" | FM_HOME="$home" FM_ROOT_OVERRIDE="$PRIMARY_ROOT" "$HOOK" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] && [ -z "$out" ] || fail "bad payload '$bad' must exit 0 silently, rc=$rc out=$out"
  done
  [ -f "$home/state/.afk-contract" ] || fail "an out-of-scope call ended away mode"
  pass "Cursor payloads, sessions without the lock, and malformed payloads exit 0 silently"
}

[ -n "$HOOK_CMD" ] || fail "the tracked Claude settings do not register fm-afk-prompt-hook.sh under UserPromptSubmit"
test_away_plain_prompt_injects_without_ending_away
test_quiet_and_absent_records_stay_silent
test_marked_operational_doorbell_and_afk_prompts_stay_silent
test_out_of_scope_sessions_and_bad_payloads_stay_silent
