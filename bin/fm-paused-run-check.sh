#!/usr/bin/env bash
# fm-paused-run-check.sh - find the declared waits whose CI run has finished.
#
# Usage:
#   fm-paused-run-check.sh
#   fm-paused-run-check.sh --help
#
# A worker that waits on a CI run declares `paused [wait=job] [at=<epoch>]:`
# naming it. The watcher's check sweep (bin/fm-watch.sh) runs this once per
# sweep for FM_HOME so its supervisor is woken when that run finishes rather
# than only at the declared `until` time or on the long recheck cadence.
#
# For each state/<task>.status whose declared wait line (status_declared_wait_line
# in bin/fm-classify-lib.sh) is a paused line and whose state/<task>.meta names
# a window, the run is read from the line by fm_paused_run_target
# (bin/fm-paused-run-lib.sh): a [run=<url>] marker, the first full
# https://<host>/<owner>/<repo>/actions/runs/<n> URL, or an elided
# ".../actions/runs/<n>" completed from the task clone's origin remote. A task
# whose state/.paused-run-<task> record already answers that exact line is
# skipped. Every other run gets one read-only, non-waiting read through
# bin/fm-ci-wait.sh --timeout 0, and a finished run prints one line
#   <task>\t<window>\t<passed|failed>\t<run-url>\t<verdict>
# where <verdict> is fm-ci-wait's first line. A run still going, a forge that
# cannot be read, and a run URL fm-ci-wait does not support print nothing and
# are read again on the next sweep, so an unreachable forge leaves the wait on
# its declared `until` time and recheck cadence without any extra wake.
#
# This script only reads: the watcher wakes the supervisor for each line, then
# records it through fm_paused_run_record, so a crash between the two repeats
# the wake rather than losing it.
#
# Supported runs are those fm-ci-wait.sh reads by run URL: Forgejo Actions runs
# on a host with exactly one tea login. GitHub Actions run URLs and GitLab
# pipeline URLs are not read and so never wake.
#
# Environment: FM_HOME (default this repository), FM_STATE_OVERRIDE, and
# FM_PAUSED_RUN_CI_WAIT (the fm-ci-wait.sh to call; tests point it at a fake).
#
# Exit 0 after a pass (findings or not), 2 on usage.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CI_WAIT="${FM_PAUSED_RUN_CI_WAIT:-$SCRIPT_DIR/fm-ci-wait.sh}"

# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-paused-run-lib.sh
. "$SCRIPT_DIR/fm-paused-run-lib.sh"

case $# in
  0) ;;
  *) case $1 in -h|--help) sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; exit 0 ;; esac
     sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0" >&2; exit 2 ;;
esac

for statusf in "$STATE"/*.status; do
  [ -f "$statusf" ] || continue
  task=${statusf##*/}
  task=${task%.status}
  meta="$STATE/$task.meta"
  [ -f "$meta" ] || continue
  window=$(_fm_paused_run_meta_get "$meta" window)
  [ -n "$window" ] || continue
  line=$(status_declared_wait_line "$statusf")
  status_is_paused "$line" || continue
  url=$(fm_paused_run_target "$line" "$meta") || continue
  ! fm_paused_run_recorded "$STATE" "$task" "$line" || continue
  verdict=$("$CI_WAIT" --timeout 0 --tail 0 "$url" 2>/dev/null) && rc=0 || rc=$?
  case $rc in
    0) result=passed ;;
    1) result=failed ;;
    *) continue ;;
  esac
  verdict=$(printf '%s\n' "$verdict" | head -n 1 | tr '\t' ' ')
  printf '%s\t%s\t%s\t%s\t%s\n' "$task" "$window" "$result" "$url" "$verdict"
done
exit 0
