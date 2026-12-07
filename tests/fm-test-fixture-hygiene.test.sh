#!/usr/bin/env bash
# tests/fm-test-fixture-hygiene.test.sh - regression guard for the test
# library's own fixture hygiene.
#
# Test fixtures once started process-event runners they never swept. Each one
# reparented to init, outlived its suite, and kept running `lavish-axi poll`
# against the host's real lavish-axi, which kept starting the live board
# server on the shared port 4387. This guard pins the two library behaviors
# that stop that, by counting calls and live processes, never by timing:
#
#   1. Under tests/lib.sh a fixture that does not stub lavish-axi cannot reach
#      the host's real one, so it can never reach the live board server or the
#      captain's Lavish state.
#   2. A runner a fixture starts in a home it never registered for reaping is
#      still stopped by the library's cleanup, on a clean exit and on a failed
#      one.
#
# Each case runs a child suite that sources tests/lib.sh exactly as a test file
# does, with a temp directory of its own so the stand-in "host" lavish-axi sits
# outside it, as the real one does.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT=$(fm_test_tmproot fm-test-fixture-hygiene)

pass() { printf 'ok - %s\n' "$1"; }

# The stand-in for the host's installed lavish-axi: it only counts its calls.
HOST_BIN="$TMP_ROOT/host-bin"
HOST_CALLS="$TMP_ROOT/host-lavish.calls"
mkdir -p "$HOST_BIN"
: > "$HOST_CALLS"
cat > "$HOST_BIN/lavish-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$HOST_CALLS'
exit 0
SH
chmod +x "$HOST_BIN/lavish-axi"

# run_child <name> <body>: run <body> as a child suite that sources tests/lib.sh
# with the host stand-in on PATH and nothing else of this suite inherited.
run_child() {
  local name=$1 body=$2 dir="$TMP_ROOT/$1"
  mkdir -p "$dir/tmp"
  {
    printf '#!/usr/bin/env bash\nset -u\n'
    printf '. %q\n' "$ROOT/tests/lib.sh"
    printf '%s\n' "$body"
  } > "$dir/child.sh"
  env -u FM_TEST_LAVISH_REAL -u LAVISH_AXI_STATE_DIR \
    TMPDIR="$dir/tmp" PATH="$HOST_BIN:$PATH" \
    FM_TEST_SKIP_ORPHAN_REAP=1 FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_TEST_HYGIENE_OUT="$dir" \
    bash "$dir/child.sh" > "$dir/out" 2>&1
}

# --- 1. the host's real lavish-axi is out of reach --------------------------

run_child lavish-hidden '
if command -v lavish-axi >/dev/null 2>&1; then echo "resolved: $(command -v lavish-axi)"; fi
lavish-axi poll "$FM_TEST_HYGIENE_OUT/page.html" >/dev/null 2>&1 || true
printf "<html></html>\n" > "$FM_TEST_HYGIENE_OUT/page.html"
home=$(fm_test_tmproot fm-hygiene-home)
mkdir -p "$home/state" "$home/data"
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
  "$ROOT/bin/fm-procevent-lavish.sh" arm "$FM_TEST_HYGIENE_OUT/page.html" >/dev/null 2>&1 || true
printf "state=%s\n" "$LAVISH_AXI_STATE_DIR"
printf "real=%s\n" "$FM_TEST_LAVISH_REAL"
' || true
out=$(cat "$TMP_ROOT/lavish-hidden/out")
case "$out" in
  *resolved:*) fail "a fixture with no lavish-axi stub still resolves the host's: $out" ;;
esac
calls=$(grep -c . "$HOST_CALLS" || true)
[ "$calls" -eq 0 ] \
  || fail "a fixture with no lavish-axi stub reached the host's lavish-axi $calls time(s): $(cat "$HOST_CALLS")"
case "$out" in
  *"state=$TMP_ROOT/lavish-hidden/tmp/"?*) ;;
  *) fail "the child suite's Lavish state is not suite-private: $out" ;;
esac
case "$out" in
  *"real=$HOST_BIN/lavish-axi"*) ;;
  *) fail "the library lost track of the host lavish-axi a live guard needs: $out" ;;
esac
pass "a fixture without a lavish-axi stub never reaches the host's lavish-axi or its state"

run_child lavish-live-guard '
fm_test_real_lavish || { echo "no-real"; exit 0; }
printf "port=%s\n" "$LAVISH_AXI_PORT"
lavish-axi --version >/dev/null
' || true
out=$(cat "$TMP_ROOT/lavish-live-guard/out")
case "$out" in
  *port=4387*) fail "a live guard was handed the shared board port 4387: $out" ;;
  *port=[0-9]*) ;;
  *) fail "a live guard could not reach the host lavish-axi on a private port: $out" ;;
esac
[ "$(grep -c . "$HOST_CALLS" || true)" -eq 1 ] \
  || fail "a live guard's private lavish-axi did not reach the host binary exactly once: $(cat "$HOST_CALLS")"
pass "a live guard gets the host lavish-axi back on a private port, never 4387"

# --- 2. an unregistered runner does not outlive its suite ---------------------

# The listener lives outside the child's temp roots, so nothing but the home
# sweep can stop it; it is bounded on its own in case this guard fails.
STUB="$TMP_ROOT/listener.sh"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
exit 75
SH
chmod +x "$STUB"

# leak_case <name> <exit-command>: start one runner in a home the child never
# registers, record its pid, end the child with <exit-command>, then count what
# is left of that runner's process group.
leak_case() {
  local name=$1 exit_cmd=$2 runner_pid alive
  run_child "$name" '
home=$(fm_test_tmproot fm-hygiene-runner)/home
mkdir -p "$home/state"
FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" register lavish hygiene-src -- '"$(printf %q "$STUB")"' >/dev/null
FM_HOME="$home" "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null 2>&1
for _ in $(seq 1 100); do [ -s "$home/state/procevent/hygiene-src.runner" ] && break; sleep 0.1; done
[ -s "$home/state/procevent/hygiene-src.runner" ] || { echo "no-runner"; exit 3; }
printf "runner=%s\n" "$(cat "$home/state/procevent/hygiene-src.runner")"
'"$exit_cmd" || true
  runner_pid=$(sed -n 's/^runner=//p' "$TMP_ROOT/$name/out")
  [ -n "$runner_pid" ] || fail "the $name child never started its runner: $(cat "$TMP_ROOT/$name/out")"
  alive=$(ps -eo pgid= 2>/dev/null | tr -d ' ' | grep -cx "$runner_pid" || true)
  if [ "$alive" -ne 0 ]; then
    FM_STATE_OVERRIDE='' kill -KILL -- "-$runner_pid" 2>/dev/null || true
    fail "$alive process(es) of a fixture's runner outlived the suite that started it ($name)"
  fi
}

leak_case leak-clean-exit 'exit 0'
pass "a runner in an unregistered fixture home is stopped when its suite exits"
leak_case leak-failed-exit 'echo "not ok - simulated failure" >&2; exit 1'
pass "a runner in an unregistered fixture home is stopped when its suite fails"
