#!/usr/bin/env bash
# fm-paused-run-lib.sh - the CI run a worker's declared wait names, and the
# per-task record of the run result its supervisor was already woken for.
# Sourced by bin/fm-paused-run-check.sh (the scan) and bin/fm-watch.sh (the
# wake and the stale-pane cadence); bin/fm-paused-run-check.sh's header owns
# the contract.
#
# The record is state/.paused-run-<task>, one line
#   <declared-line-cksum>\t<passed|failed>\t<run-url>
# and binds the result to the exact declared wait line it answered, so a new
# declaration is checked again and the same one is never woken twice.

# The run URL a paused line names, as https://<host>/<owner>/<repo>/actions/runs/<n>:
# a [run=<url>] marker, else the first full run URL in the line, else an elided
# ".../actions/runs/<n>" completed from the task's clone origin remote (meta
# project=, then worktree=; a read-only `git remote get-url`). Returns 1 when
# the line names no run that resolves.
fm_paused_run_target() {  # <status-line> [<meta-file>]
  local line=$1 meta=${2-} full_re repo n dir origin base
  full_re='https://[A-Za-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/actions/runs/[0-9]+'
  if [[ $line =~ \[run=($full_re)/?\] ]] || [[ $line =~ ($full_re) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  [[ $line =~ actions/runs/([0-9]+) ]] || return 1
  n=${BASH_REMATCH[1]}
  [ -n "$meta" ] && [ -f "$meta" ] || return 1
  for dir in "$(_fm_paused_run_meta_get "$meta" project)" "$(_fm_paused_run_meta_get "$meta" worktree)"; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    origin=$(git -C "$dir" remote get-url origin 2>/dev/null) || continue
    base=$(_fm_paused_run_remote_https "$origin") || continue
    repo=$base
    break
  done
  [ -n "${repo-}" ] || return 1
  printf '%s/actions/runs/%s\n' "$repo" "$n"
}

# 0 when state/.paused-run-<task> already answers <status-line>.
fm_paused_run_recorded() {  # <state-dir> <task> <status-line>
  local rec
  rec=$(head -n 1 "$1/.paused-run-$2" 2>/dev/null) || return 1
  [ "${rec%%$'\t'*}" = "$(_fm_paused_run_line_sum "$3")" ]
}

fm_paused_run_record() {  # <state-dir> <task> <status-line> <passed|failed> <run-url>
  printf '%s\t%s\t%s\n' "$(_fm_paused_run_line_sum "$3")" "$4" "$5" > "$1/.paused-run-$2"
}

_fm_paused_run_line_sum() {  # <status-line>
  printf '%s' "$1" | cksum | awk '{ print $1 }'
}

_fm_paused_run_meta_get() {  # <meta-file> <key>: the last value
  local line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in "$2="*) value=${line#*=} ;; esac
  done < "$1"
  printf '%s' "$value"
}

# https://<host>/<owner>/<repo> for a scheme://[user@]host[:port]/owner/repo or
# scp-style [user@]host:owner/repo remote; returns 1 for anything else.
_fm_paused_run_remote_https() {  # <remote-url>
  local url=$1 rest host path
  case $url in
    *://*) rest=${url#*://}; host=${rest%%/*}; path=${rest#*/} ;;
    *:*) host=${url%%:*}; path=${url#*:} ;;
    *) return 1 ;;
  esac
  host=${host#*@}
  host=${host%%:*}
  path=${path%/}
  path=${path%.git}
  [[ $host =~ ^[A-Za-z0-9.-]+$ ]] && [[ $path =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
  printf 'https://%s/%s\n' "$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')" "$path"
}
