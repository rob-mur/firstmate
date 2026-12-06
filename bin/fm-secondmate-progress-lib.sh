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
#     is a drive mate with nothing in flight. A worker whose own latest event is
#     done has finished and is not in flight, however old that line is. It owes none while on an active
#     rest, while its own latest report to the parent is an open question or
#     blocker (the parent owns the next step), while that report is a pause
#     whose end has not passed, or while every worker sits in a declared wait
#     that is open-ended or whose end has not passed. A drive mate with nothing in flight
#     and a fresh, valid summary (published within 30 minutes) is left to
#     secondmate_stopped_tick, which reads that summary's own idle verdict, so
#     one stop never wakes the parent twice; only a drive mate whose summary is
#     missing or stale owes movement here. Routed, duty, and scheduled mates
#     with nothing in flight are idle by design.
#
#   fm_secondmate_progress_work_window <schedule-file> <id> <now>
#     Applies the parent's optional work-hours schedule for one mate. Returns 1
#     when the schedule names the mate and <now> is outside every window it
#     lists; otherwise returns 0 and prints the epoch the current window opened,
#     or nothing when the mate has no schedule. The watcher counts a stall only
#     from that opening, so time outside work hours never counts toward one.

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
    line=$(last_crew_status_line "$home/state/$name.status")
    [ "$(status_line_verb "$line")" != "done" ] || continue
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

# A weekday name as its ISO number, or 1 for anything else.
fm_secondmate_progress_day() { # <Mon..Sun> -> 1..7
  case "$1" in
    Mon) printf '1\n' ;; Tue) printf '2\n' ;; Wed) printf '3\n' ;; Thu) printf '4\n' ;;
    Fri) printf '5\n' ;; Sat) printf '6\n' ;; Sun) printf '7\n' ;;
    *) return 1 ;;
  esac
}

# Day-of-week set as ISO numbers (1=Mon .. 7=Sun) on one line, or 1 when the
# spec is not daily, a day name, a Mon-Fri range, or a comma list of those.
fm_secondmate_progress_days() { # <spec> -> "1 2 3 4 5"
  local spec=$1 part a b i out='' d
  [ "$spec" != daily ] || { printf '1 2 3 4 5 6 7\n'; return 0; }
  [ -n "$spec" ] || return 1
  local IFS=,
  for part in $spec; do
    case "$part" in
      *-*)
        a=$(fm_secondmate_progress_day "${part%%-*}") || return 1
        b=$(fm_secondmate_progress_day "${part#*-}") || return 1
        [ "$a" -le "$b" ] || return 1
        for ((i = a; i <= b; i++)); do out="$out $i"; done
        ;;
      *) d=$(fm_secondmate_progress_day "$part") || return 1; out="$out $d" ;;
    esac
  done
  printf '%s\n' "${out# }"
}

# Minutes since midnight for HH:MM (00:00 to 24:00), or 1 when malformed.
fm_secondmate_progress_minutes() { # <HH:MM>
  local h m
  case "$1" in [0-2][0-9]:[0-5][0-9]) ;; *) return 1 ;; esac
  h=$((10#${1%%:*}))
  m=$((10#${1#*:}))
  [ $((h * 60 + m)) -le 1440 ] || return 1
  printf '%s\n' $((h * 60 + m))
}

fm_secondmate_progress_work_window() { # <schedule-file> <id> <now>
  local file=$1 id=$2 now=$3 mate days span tz extra set start end clock dow hh mm ss cur named=0
  [ -f "$file" ] && [ -r "$file" ] || return 0
  while read -r mate days span tz extra; do
    [ "$mate" = "$id" ] || continue
    # A malformed line is ignored, so it can only leave a stall check on.
    [ -z "$extra" ] || continue
    set=$(fm_secondmate_progress_days "$days") || continue
    start=$(fm_secondmate_progress_minutes "${span%%-*}") || continue
    end=$(fm_secondmate_progress_minutes "${span#*-}") || continue
    [ "$start" -lt "$end" ] || continue
    case "$tz" in *[!A-Za-z0-9/_+-]*) continue ;; esac
    if [ -n "$tz" ]; then
      clock=$(TZ=$tz date -d "@$now" '+%u %H %M %S' 2>/dev/null || TZ=$tz date -r "$now" '+%u %H %M %S' 2>/dev/null) || continue
    else
      clock=$(date -d "@$now" '+%u %H %M %S' 2>/dev/null || date -r "$now" '+%u %H %M %S' 2>/dev/null) || continue
    fi
    read -r dow hh mm ss <<< "$clock"
    named=1
    case " $set " in *" $dow "*) ;; *) continue ;; esac
    cur=$((10#$hh * 60 + 10#$mm))
    if [ "$cur" -ge "$start" ] && [ "$cur" -lt "$end" ]; then
      printf '%s\n' $((now - (cur - start) * 60 - 10#$ss))
      return 0
    fi
  done < "$file"
  [ "$named" = 0 ]
}
