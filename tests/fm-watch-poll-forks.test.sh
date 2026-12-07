#!/usr/bin/env bash
# tests/fm-watch-poll-forks.test.sh - the helper-exec budget of one idle
# bin/fm-watch.sh poll.
#
# The real watcher runs in a temp home with every helper it calls (jq, stat,
# shasum, herdr and so on) behind a logging shim on PATH. Its polls are split on
# the per-poll liveness touch, and a complete idle poll must stay within the
# budget below. The test counts calls, not wall time, so it is deterministic on
# a loaded machine.
#
# Herdr is a logging stub; no Herdr server, pane or workspace is touched.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-poll-forks)

# Helpers the watcher may exec on a poll. Each one gets a shim that logs its
# name and then runs the real binary. `touch` logs a poll boundary instead when
# it writes the liveness beacon.
SHIMMED_HELPERS="awk basename cat cksum cut date dirname find grep head jq ln ls md5sum mkdir mktemp mv ps readlink rm rmdir sed sha256sum shasum sleep sort stat tail tr uname wc"

make_fixture() {  # <name> -> prints the fixture dir with home/ and fakebin/
  local dir="$TMP_ROOT/$1" fakebin name real
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/tmp"
  fakebin=$(fm_fakebin "$dir")
  for name in $SHIMMED_HELPERS touch; do
    real=$(command -v "$name" 2>/dev/null) || continue
    case "$real" in /*) ;; *) continue ;; esac
    if [ "$name" = touch ]; then
      cat > "$fakebin/touch" <<SH
#!/bin/sh
case "\$*" in
  *.last-watcher-beat*) printf '%s\n' '--poll--' >> "\$FM_POLL_EXEC_LOG" ;;
  *) printf '%s\n' touch >> "\$FM_POLL_EXEC_LOG" ;;
esac
exec '$real' "\$@"
SH
    else
      cat > "$fakebin/$name" <<SH
#!/bin/sh
printf '%s\n' '$name' >> "\$FM_POLL_EXEC_LOG"
exec '$real' "\$@"
SH
    fi
    chmod +x "$fakebin/$name"
  done
  cat > "$fakebin/herdr" <<'SH'
#!/bin/sh
printf '%s\n' herdr >> "$FM_POLL_EXEC_LOG"
case "$*" in
  *status*) printf '%s\n' '{"client":{"version":"0.9.0","protocol":5},"server":{"running":true,"compatible":true,"version":"0.9.0","protocol":5}}' ;;
  *"pane read"*) printf 'some pane text\n' ;;
  *"agent get"*) printf '%s\n' '{"result":{"type":"agent","agent":{"agent":"claude","agent_status":"working"}}}' ;;
  *"pane get"*) printf '%s\n' '{"result":{"type":"pane","pane":{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1","cwd":"/tmp"}}}' ;;
  *) printf '%s\n' '{"result":{}}' ;;
esac
SH
  chmod +x "$fakebin/herdr"
  printf '%s\n' "$dir"
}

# add_herdr_task <fixture> <n>: a live Herdr ship whose status is already seen,
# so the poll has nothing new to report.
add_herdr_task() {
  local dir=$1 n=$2 home="$1/home"
  printf 'window=default:w1:p%s\nbackend=herdr\nkind=ship\nworktree=%s\n' "$n" "$dir/tmp" > "$home/state/t$n.meta"
  printf 'working [at=1]: going\n' > "$home/state/t$n.status"
  (
    export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-watch.sh"
    fm_wake_status_mark_current "$home/state" "$home/state/t$n.status"
  ) || fail "could not mark t$n's status seen"
}

# run_polls <fixture> <polls>: run the real watcher until it has started
# <polls> polls after its first, then stop it. The exec log is <fixture>/exec.log.
run_polls() {
  local dir=$1 want=$2 home="$1/home" log="$1/exec.log" pid tries=0 got
  : > "$log"
  fm_test_track_watcher_state "$home/state"
  env PATH="$dir/fakebin:$PATH" TMPDIR="$dir/tmp" FM_POLL_EXEC_LOG="$log" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_POLL=1 FM_IDLE_POLL_MAX=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  pid=$!
  while :; do
    got=$(grep -c -- '^--poll--$' "$log" 2>/dev/null || true)
    [ "${got:-0}" -lt $((want + 1)) ] || break
    kill -0 "$pid" 2>/dev/null || fail "the watcher exited early: $(tail -5 "$dir/watch.out")"
    tries=$((tries + 1))
    [ "$tries" -lt 600 ] || { kill "$pid" 2>/dev/null; fail "the watcher did not reach $want polls"; }
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# poll_counts <fixture>: prints, for each complete poll after the first, a line
# "total name=count ...". The first poll warms caches and is not idle.
poll_counts() {
  awk '
    $0 == "--poll--" { if (seg >= 2) emit(); seg++; delete c; total = 0; next }
    seg >= 1 { c[$0]++; total++ }
    function emit(  n, line) { line = total; for (n in c) line = line " " n "=" c[n]; print line }
  ' "$1/exec.log"
}

# assert_budget <fixture> <label> <max-total> [<helper> <max>]...
assert_budget() {
  local dir=$1 label=$2 max_total=$3 line total helper max count polls=0
  shift 3
  while IFS= read -r line; do
    polls=$((polls + 1))
    total=${line%% *}
    [ "$total" -le "$max_total" ] ||
      fail "$label: an idle poll ran $total helpers, over the budget of $max_total: $line"
    local i=1 args=("$@")
    while [ "$i" -lt "${#args[@]}" ]; do
      helper=${args[$((i - 1))]} max=${args[$i]}
      count=0
      case " $line " in *" $helper="*) count=${line#* "$helper"=}; count=${count%% *} ;; esac
      [ "$count" -le "$max" ] ||
        fail "$label: an idle poll ran $helper $count times, over the budget of $max: $line"
      i=$((i + 2))
    done
  done < <(poll_counts "$dir")
  [ "$polls" -ge 2 ] || fail "$label: fewer than two complete idle polls were measured"
}

test_plain_idle_poll_stays_within_budget() {
  local dir
  dir=$(make_fixture plain)
  run_polls "$dir" 4
  assert_budget "$dir" "plain home" 8 jq 0 shasum 0 sha256sum 0 date 0 cat 0 stat 2
  pass "an idle poll of a home with no work runs at most 8 helpers"
}

test_herdr_idle_poll_stays_within_budget() {
  local dir
  dir=$(make_fixture herdr)
  add_herdr_task "$dir" 1
  add_herdr_task "$dir" 2
  run_polls "$dir" 4
  assert_budget "$dir" "two Herdr ships" 48 herdr 8 jq 6 shasum 0 sha256sum 0 date 0 cat 0
  pass "an idle poll with two Herdr ships runs at most 48 helpers, 8 of them herdr"
}

fm_test_run test_plain_idle_poll_stays_within_budget \
  test_herdr_idle_poll_stays_within_budget
