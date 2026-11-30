#!/usr/bin/env bash
# tests/fm-captain-posture.test.sh - the captain's posture is published once as
# a home-level record that each second mate reads at its next wake, and a
# steer goes only to a mate whose current work the posture forbids, to a mate
# that cannot read the record, or to a mate named by --ring.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

POSTURE="$ROOT/bin/fm-captain-posture.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-captain-posture-tests)

mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# A parent home with one live mate per summary shape, and a fake fm-send that
# records each steer.
make_fleet() {
  local parent=$1 id
  mkdir -p "$parent/state" "$parent/data"
  for id in idle busy decision-with-worker invalid missing remote; do
    mkdir -p "$parent/mates/$id/state"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
      > "$parent/mates/$id/.fm-secondmate-parent"
    printf 'kind=secondmate\nhome=%s\nwindow=fm-%s\n' "$parent/mates/$id" "$id" > "$parent/state/$id.meta"
  done
  printf 'remote_host=far\n' >> "$parent/state/remote.meta"
  printf '{"valid":true,"state":"no_active_work","in_flight_children":[{"id":"a","state":"done"}],"active_children":[]}\n' \
    > "$parent/mates/idle/state/home-summary.json"
  printf '{"valid":true,"state":"active_child_work","in_flight_children":[],"active_children":[]}\n' \
    > "$parent/mates/busy/state/home-summary.json"
  printf '{"valid":true,"state":"captain_decision","in_flight_children":[{"id":"b","state":"working"}],"active_children":[]}\n' \
    > "$parent/mates/decision-with-worker/state/home-summary.json"
  printf '{"valid":false,"state":"no_active_work","in_flight_children":[],"active_children":[]}\n' \
    > "$parent/mates/invalid/state/home-summary.json"
  cat > "$parent/send" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$1" "$2" >> "$(dirname "$0")/sent"
SH
  chmod +x "$parent/send"
}

posture() {  # <parent> <args...>
  local parent=$1
  shift
  FM_HOME="$parent" FM_STATE_OVERRIDE="$parent/state" FM_DATA_OVERRIDE="$parent/data" \
    FM_CAPTAIN_POSTURE_SEND="$parent/send" "$POSTURE" "$@"
}

drain_mate() {  # <mate-home> [env...]
  local home=$1
  shift
  env "$@" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$DRAIN" 2>/dev/null
}

test_info_posture_rings_no_local_mate() {
  local parent="$TMP_ROOT/info" out
  make_fleet "$parent"
  out=$(posture "$parent" set info "The captain is winding down; keep working.") \
    || fail "set info failed: $out"
  [ "$(cut -f1 "$parent/sent" 2>/dev/null)" = remote ] \
    || fail "an info posture steered a mate other than the remote one: $(cat "$parent/sent" 2>/dev/null)"
  printf '%s\n' "$out" | grep -Fx 'skipped busy (reads the posture at its next wake)' >/dev/null \
    || fail "an info posture did not leave the busy mate to read the record: $out"
  grep -Fx 'kind=info' "$parent/state/captain-posture" >/dev/null || fail "no info record was written"
  pass "an info posture writes one record and steers only the mate that cannot read it"
}

test_restrict_posture_rings_only_busy_or_unknown_mates() {
  local parent="$TMP_ROOT/restrict" rang
  make_fleet "$parent"
  posture "$parent" set restrict --ring idle "Pause after the current task." >/dev/null \
    || fail "set restrict failed"
  rang=$(cut -f1 "$parent/sent" | sort | tr '\n' ' ')
  [ "$rang" = "busy decision-with-worker idle invalid missing remote " ] \
    || fail "a restrict posture rang the wrong mates: $rang"
  posture "$parent" set restrict "Pause after the current task." >/dev/null || fail "second set failed"
  if cut -f1 "$parent/sent" | tail -5 | grep -Fx idle >/dev/null; then
    fail "an idle mate not named by --ring was steered for a restrict posture"
  fi
  grep -F 'Captain posture changed (restrict): Pause after the current task.' "$parent/sent" >/dev/null \
    || fail "the steer did not carry the posture text: $(cat "$parent/sent")"
  pass "a restrict posture steers only busy, unknown, remote or --ring mates"
}

test_mate_drain_presents_posture_once_per_generation() {
  local parent="$TMP_ROOT/drain" mate out
  make_fleet "$parent"
  mate="$parent/mates/idle"
  out=$(drain_mate "$mate")
  if printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE' >/dev/null; then
    fail "the drain printed a posture with none set: $out"
  fi
  posture "$parent" set info "The captain is away until 09:00." >/dev/null || fail "set failed"
  out=$(drain_mate "$mate")
  printf '%s\n' "$out" | grep -E '^CAPTAIN POSTURE \(info, set [0-9TZ:-]+\): The captain is away until 09:00\.$' >/dev/null \
    || fail "the mate's drain did not present the parent's posture: $out"
  out=$(drain_mate "$mate")
  if printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE' >/dev/null; then
    fail "the drain presented the same posture twice: $out"
  fi
  out=$(drain_mate "$mate" FM_OPEN_DECISIONS_FULL=1)
  printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE (info' >/dev/null \
    || fail "a session-start drain did not present the posture in full: $out"
  sleep 1
  posture "$parent" set restrict "Pause after the current task." >/dev/null || fail "second set failed"
  out=$(drain_mate "$mate")
  printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE (restrict' >/dev/null \
    || fail "a new posture generation was not presented: $out"
  printf '%s\n' "$out" | grep -F 'limits work' >/dev/null || fail "a restrict posture did not say it limits work: $out"
  posture "$parent" clear >/dev/null || fail "clear failed"
  out=$(drain_mate "$mate")
  printf '%s\n' "$out" | grep -Fx 'CAPTAIN POSTURE: cleared - no posture is in force now.' >/dev/null \
    || fail "the drain did not say the posture was cleared: $out"
  out=$(drain_mate "$mate")
  if printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE' >/dev/null; then
    fail "the drain repeated the cleared notice: $out"
  fi
  pass "a mate's drain presents each posture once, in full at session start, and its clearing once"
}

test_branch_drain_leaves_posture_to_main() {
  local parent="$TMP_ROOT/branch" mate out
  make_fleet "$parent"
  mate="$parent/mates/idle"
  posture "$parent" set info "The captain is away." >/dev/null || fail "set failed"
  out=$(drain_mate "$mate" FM_SUPERVISION_ACTOR=branch)
  if printf '%s\n' "$out" | grep -F 'CAPTAIN POSTURE' >/dev/null; then
    fail "a branch drain presented the posture: $out"
  fi
  [ ! -e "$mate/state/.captain-posture-presented" ] || fail "a branch drain recorded the posture as presented"
  pass "only the home's main drain presents and records the posture"
}

test_info_posture_rings_no_local_mate
test_restrict_posture_rings_only_busy_or_unknown_mates
test_mate_drain_presents_posture_once_per_generation
test_branch_drain_leaves_posture_to_main
