# shellcheck shell=bash disable=SC2034 # SM_PROGRESS_* are output globals for the sourcing watcher.
# fm-secondmate-progress-lib.sh - read-only progress facts for one local
# secondmate home. Source only; bin/fm-watch.sh's secondmate_progress_tick owns
# the cadence, the per-mate episode record, and the wake.
#
# A quiet secondmate pane is healthy, so the parent cannot tell a stalled mate
# from an idle one by its endpoint. This library answers two questions from the
# mate home's durable records alone, without model tokens and without writing
# anything in that home:
#
#   fm_secondmate_progress_fingerprint <home> <parent-state> <id>
#     Prints one checksum line over the mate's movement signals: each child
#     status file's size (appends), the child meta set, each child worktree's
#     HEAD and dirty state, child steering-inbox acknowledgements, the mate's
#     backlog, its branch-outcome store, and, in the parent home, the mate's own
#     status file and its steering-inbox acknowledgements. Any agent action in
#     that home changes it; watcher bookkeeping files are deliberately excluded.
#
#   fm_secondmate_progress_expectation <home> <parent-state> <id> <posture> <now>
#     Decides whether the mate owes movement right now. Sets:
#       SM_PROGRESS_EXPECT      1 when the mate owes movement, else 0
#       SM_PROGRESS_WAIT_UNTIL  latest already-expired declared-wait epoch
#                               among its workers, or empty
#       SM_PROGRESS_EVIDENCE    one line naming what looks stuck
#     A mate owes movement when it has a live worker (any posture), or when it
#     is a drive mate with nothing in flight. It owes none while on an active
#     rest, while its own latest report to the parent is an open question or
#     blocker (the parent owns the next step), while that report is a pause
#     whose end has not passed, or while every worker sits in a declared wait
#     that is open-ended or whose end has not passed. A drive mate with nothing in flight
#     and a fresh, valid summary (published within 30 minutes) is left to
#     secondmate_stopped_tick, which reads that summary's own idle verdict, so
#     one stop never wakes the parent twice; only a drive mate whose summary is
#     missing or stale owes movement here. Routed, duty, and scheduled mates
#     with nothing in flight are idle by design.

fm_secondmate_progress_children() { # <home> -> child meta paths, one per line
  local meta kind
  for meta in "$1"/state/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    kind=$(sed -n 's/^kind=//p' "$meta" 2>/dev/null | head -1)
    [ "$kind" != secondmate ] || continue
    printf '%s\n' "$meta"
  done
}

fm_secondmate_progress_count() { # <dir> -> entry count, 0 when absent
  local d=$1 n=0 e
  [ -d "$d" ] && [ ! -L "$d" ] || { printf '0\n'; return 0; }
  for e in "$d"/* "$d"/.[!.]*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    n=$((n + 1))
  done
  printf '%s\n' "$n"
}

fm_secondmate_progress_size() { # <file> -> byte size, or "-" when absent
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    wc -c < "$1" 2>/dev/null | tr -d ' ' || printf -- '-\n'
  else
    printf -- '-\n'
  fi
}

fm_secondmate_progress_fingerprint() { # <home> <parent-state> <id>
  local home=$1 pstate=$2 id=$3 f meta name wt head dirty
  {
    for f in "$home"/state/*.status; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      printf 'status %s %s\n' "${f##*/}" "$(fm_secondmate_progress_size "$f")"
    done
    while IFS= read -r meta; do
      [ -n "$meta" ] || continue
      name=${meta##*/}
      name=${name%.meta}
      printf 'child %s\n' "$name"
      printf 'child-acks %s %s\n' "$name" "$(fm_secondmate_progress_count "$home/state/$name.inbox/handled")"
      wt=$(sed -n 's/^worktree=//p' "$meta" 2>/dev/null | head -1)
      if [ -n "$wt" ] && [ -d "$wt" ]; then
        head=$(git -C "$wt" rev-parse HEAD 2>/dev/null || printf 'none')
        dirty=$({ git -C "$wt" status --porcelain 2>/dev/null; git -C "$wt" diff --shortstat HEAD 2>/dev/null; } | cksum)
        printf 'worktree %s %s %s\n' "$name" "$head" "$dirty"
      fi
    done < <(fm_secondmate_progress_children "$home")
    if [ -f "$home/data/backlog.md" ]; then
      printf 'backlog %s\n' "$(cksum < "$home/data/backlog.md")"
    fi
    printf 'outcomes %s\n' "$(fm_secondmate_progress_size "$home/state/branch-outcomes.jsonl")"
    printf 'report %s\n' "$(fm_secondmate_progress_size "$pstate/$id.status")"
    printf 'acks %s\n' "$(fm_secondmate_progress_count "$pstate/$id.inbox/handled")"
  } | cksum | tr -s ' ' '-'
}

# The end of a declared wait as an epoch, through status_paused_until (dated
# "until YYYY-MM-DDTHH:MMZ", or a stamped line's time-of-day "until HH:MMZ").
# A pause with no readable end returns 1: it is an open external wait this
# check leaves alone.
fm_secondmate_progress_wait_until() { # <status-line> -> epoch
  local end
  end=$(status_paused_until "$1") && [ -n "$end" ] || return 1
  printf '%s\n' "$end"
}

# One status line, flattened and trimmed for a wake reason.
fm_secondmate_progress_clip() { # <text>
  local t=${1//$'\r'/ }
  t=${t//$'\n'/ }
  [ "${#t}" -le 160 ] || t="${t:0:157}..."
  printf '%s' "$t"
}

fm_secondmate_progress_expectation() { # <home> <parent-state> <id> <posture> <now>
  local home=$1 pstate=$2 id=$3 posture=$4 now=$5
  local report verb until meta name line wait n=0 waiting=0 latest=''
  SM_PROGRESS_EXPECT=0
  SM_PROGRESS_WAIT_UNTIL=
  SM_PROGRESS_EVIDENCE=
  fm_mandate_rest_active "$home/state" "$now" && return 0
  report=$(last_status_line "$pstate/$id.status")
  if [ -n "$report" ]; then
    verb=$(status_line_verb "$report")
    case "$verb" in needs-decision|blocked) return 0 ;; esac
    if until=$(fm_secondmate_progress_wait_until "$report") && [ "$until" -gt "$now" ]; then
      return 0
    fi
  fi
  while IFS= read -r meta; do
    [ -n "$meta" ] || continue
    name=${meta##*/}
    name=${name%.meta}
    n=$((n + 1))
    line=$(last_status_line "$home/state/$name.status")
    wait=$(status_declared_wait_line "$home/state/$name.status")
    if [ -n "$wait" ]; then
      if ! until=$(fm_secondmate_progress_wait_until "$wait") || [ "$until" -gt "$now" ]; then
        waiting=$((waiting + 1))
        continue
      fi
      if [ -z "$SM_PROGRESS_WAIT_UNTIL" ] || [ "$until" -gt "$SM_PROGRESS_WAIT_UNTIL" ]; then
        SM_PROGRESS_WAIT_UNTIL=$until
      fi
      line="$wait"
    fi
    [ -n "$latest" ] || latest="$name: ${line:-no status yet}"
  done < <(fm_secondmate_progress_children "$home")
  if [ "$n" -gt 0 ]; then
    [ "$waiting" -lt "$n" ] || return 0
    SM_PROGRESS_EXPECT=1
    SM_PROGRESS_EVIDENCE="$n worker(s) in flight; latest $(fm_secondmate_progress_clip "$latest")"
    if [ -n "$SM_PROGRESS_WAIT_UNTIL" ]; then
      SM_PROGRESS_EVIDENCE="$SM_PROGRESS_EVIDENCE; declared wait ended $(date -u -d "@$SM_PROGRESS_WAIT_UNTIL" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -r "$SM_PROGRESS_WAIT_UNTIL" +%Y-%m-%dT%H:%MZ)"
    fi
    return 0
  fi
  [ "$posture" = drive ] || return 0
  if [ -f "$home/state/home-summary.json" ] &&
    jq -e --argjson now "$now" '.valid == true
      and ((.generated_epoch // null) | type) == "number"
      and ($now - .generated_epoch) <= 1800' "$home/state/home-summary.json" >/dev/null 2>&1; then
    return 0
  fi
  SM_PROGRESS_EXPECT=1
  SM_PROGRESS_EVIDENCE="drive posture with nothing in flight and no fresh idle summary"
}
