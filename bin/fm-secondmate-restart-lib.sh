# shellcheck shell=bash disable=SC2034
# fm-secondmate-restart-lib.sh - the shared contract for restarting a second
# mate onto the current instruction surface and launch-time wiring. Source only.
#
# Two consumers, one owner:
#   - bin/fm-update.sh decides WHICH live mates belong in the restart set, so it
#     needs the capability test before it prints its action lines.
#   - bin/fm-secondmate-restart.sh performs the pass, so it needs the same test
#     again on its own argv rather than trusting a caller's list.
#
# The capability test is the pre-stop half of the control plane's own refusals
# (bin/fm-control-lib.sh owns those tables): a mate whose recorded backend has
# no recovery-grade agent-state classifier or cannot launch a replacement agent,
# or whose harness has no verified control mechanics, can never have "the old
# agent stopped and the replacement came up" proven for it. Asking here keeps
# that verdict on the side of the transaction where nothing has been touched
# yet, so an incapable mate is routed to the ordinary re-read nudge instead of
# being stopped for a launch that must be refused.
#
# Placement is resolved from the same remote_host= signal bin/fm-send.sh routes
# on, and it changes only the transport: the restart itself is bin/fm-control.sh
# <id> relaunch either way, run here for a local mate and run on the host over
# bin/fm-on.sh for a remote one.

_FM_SECONDMATE_RESTART_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-backend.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh disable=SC1091
. "$_FM_SECONDMATE_RESTART_LIB_DIR/fm-busy-lib.sh"

# The persist request the primary sends before it restarts anything. It is the
# open-record half of /stow and nothing more: a restart needs the state of work
# written down, not a memory curation pass, and bundling one would make every
# instruction update cost far more than the reload it is paying for.
# The mate answers through its parent channel, which is what resolves the
# parent-owned reply expectation fm-send arms for a marked request; that
# correlated answer, never the wall clock, is what releases the restart.
FM_SECONDMATE_PERSIST_REQUEST='Firstmate was updated and I am about to restart your agent so it comes up on the current instructions and launch-time settings, which drops your conversation but keeps every durable record. Before that, persist the open work you are holding only in this conversation, following the /stow skill'"'"'s "Open-record persistence" section and nothing else from that skill: file a task for each open record that exists only in this conversation, including any captain call you had formed but never registered, and correct any task whose status no longer reflects what you now know. Do NOT run the memory, learnings, or captain-preference sweeps. Then reply on your parent channel saying it is done, or saying what you deliberately left alone and why.'

# Resolve one mate's restart capability from its durable record alone.
# Publishes, on success:
#   FM_SECONDMATE_RESTART_PLACEMENT  local|remote
#   FM_SECONDMATE_RESTART_BACKEND    the backend whose classifier must prove the stop
#   FM_SECONDMATE_RESTART_HARNESS    the verified control adapter it runs on
#   FM_SECONDMATE_RESTART_HOST       the configured host (remote placement only)
# and on failure sets FM_SECONDMATE_RESTART_REASON to one operator-readable line.
FM_SECONDMATE_RESTART_PLACEMENT=""
FM_SECONDMATE_RESTART_BACKEND=""
FM_SECONDMATE_RESTART_HARNESS=""
FM_SECONDMATE_RESTART_HOST=""
FM_SECONDMATE_RESTART_REASON=""
fm_secondmate_restart_capable() {  # <meta-file>
  local meta=$1 kind window remote_host backend harness family
  FM_SECONDMATE_RESTART_PLACEMENT=""
  FM_SECONDMATE_RESTART_BACKEND=""
  FM_SECONDMATE_RESTART_HARNESS=""
  FM_SECONDMATE_RESTART_HOST=""
  FM_SECONDMATE_RESTART_REASON=""

  if [ ! -f "$meta" ] || [ -L "$meta" ]; then
    FM_SECONDMATE_RESTART_REASON="no durable record for this second mate in this home"
    return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  if [ "$kind" != secondmate ]; then
    FM_SECONDMATE_RESTART_REASON="the durable record is not a second mate's"
    return 1
  fi
  window=$(fm_meta_get "$meta" window)
  if [ -z "$window" ]; then
    FM_SECONDMATE_RESTART_REASON="the durable record names no endpoint, so there is no agent to replace"
    return 1
  fi
  harness=$(fm_meta_get "$meta" harness)
  remote_host=$(fm_meta_get "$meta" remote_host)
  if [ -n "$remote_host" ]; then
    FM_SECONDMATE_RESTART_PLACEMENT=remote
    FM_SECONDMATE_RESTART_HOST=$remote_host
    # A remote mate's endpoint record lives on its host; the parent's own record
    # names the backend that launch established there, and the remote route
    # accepts only herdr or rex.
    backend=$(fm_meta_get "$meta" remote_backend)
    [ -n "$backend" ] || backend=herdr
  else
    FM_SECONDMATE_RESTART_PLACEMENT=local
    backend=$(fm_backend_of_meta "$meta")
  fi
  FM_SECONDMATE_RESTART_BACKEND=$backend
  if ! fm_control_backend_state_verified "$backend"; then
    FM_SECONDMATE_RESTART_REASON="its runtime cannot prove an agent stopped and came back (backend $backend)"
    return 1
  fi
  if ! fm_control_backend_relaunch_supported "$backend"; then
    FM_SECONDMATE_RESTART_REASON="its runtime cannot launch a replacement agent (backend $backend)"
    return 1
  fi
  if ! family=$(fm_control_harness_family "$harness") \
    || ! fm_control_harness_supported "$family" \
    || ! fm_control_harness_supports_kind "$family" secondmate; then
    FM_SECONDMATE_RESTART_REASON="its worker runtime '${harness:-none}' has no verified restart mechanics for a second mate"
    return 1
  fi
  FM_SECONDMATE_RESTART_HARNESS=$family
  return 0
}

# Decide whether a mate's conversation provably holds nothing the persist
# request could save, so the restart may skip that model turn. All of these must
# hold, each read from a durable record rather than the agent:
#   - the mate is local, so its home's state is readable from here;
#   - its home records no task (no state/*.meta), so no worker, scout, or ship
#     lives in its conversation;
#   - its busy record for the current incarnation says idle, so no turn is
#     forming anything right now;
#   - no steer has reached it since that incarnation was armed (no inbox
#     message, handled or not, newer than state/<id>.busy-gen), so the only
#     turns it has run are its launch and its own crewless wakes, whose actions
#     are already durable.
# Anything unreadable or unproven is a no, so the mate gets the ordinary persist
# request. On a no, FM_SECONDMATE_RESTART_QUIET_REASON names the first failing
# condition; on a yes it carries the one-line answer reported for the mate.
FM_SECONDMATE_RESTART_QUIET_REASON=""
fm_secondmate_restart_quiet() {  # <state-dir> <id>
  local state=$1 id=$2 meta home busy gen_file f
  meta="$state/$id.meta"
  FM_SECONDMATE_RESTART_QUIET_REASON=""
  if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    FM_SECONDMATE_RESTART_QUIET_REASON="remote home"
    return 1
  fi
  home=$(fm_meta_get "$meta" home)
  if [ -z "$home" ] || [ ! -d "$home/state" ]; then
    FM_SECONDMATE_RESTART_QUIET_REASON="its home state is not readable"
    return 1
  fi
  for f in "$home/state"/*.meta; do
    if [ -e "$f" ] || [ -L "$f" ]; then
      FM_SECONDMATE_RESTART_QUIET_REASON="its home has work under way"
      return 1
    fi
  done
  if ! busy=$(fm_busy_record_read "$state" "$id"); then
    FM_SECONDMATE_RESTART_QUIET_REASON="its idle state is not proven ($busy)"
    return 1
  fi
  case "$busy" in
    "idle "*) ;;
    *) FM_SECONDMATE_RESTART_QUIET_REASON="it is not idle"; return 1 ;;
  esac
  gen_file=$(fm_busy_gen_path "$state" "$id")
  for f in "$state/$id.inbox"/*.msg "$state/$id.inbox/handled"/*.msg; do
    [ -e "$f" ] || continue
    if [ ! "$f" -ot "$gen_file" ]; then
      FM_SECONDMATE_RESTART_QUIET_REASON="it has been sent a message since it launched"
      return 1
    fi
  done
  FM_SECONDMATE_RESTART_QUIET_REASON="no open work to write down: its home has nothing under way and it has had no message since launch"
  return 0
}
