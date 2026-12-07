#!/usr/bin/env bash
# Shared watcher marker identity. Source this library, then call window_key
# with one backend endpoint to obtain its filename suffix.
#
# Every per-window watcher marker consumes this ONE derivation. SHA-256 of the
# endpoint bytes with a `v3.` prefix bounds the suffix to 67 ASCII bytes, leaving
# room for marker prefixes within a 255-byte filename. The dot cannot occur in a
# legacy key; legacy and v2 evidence is ignored, never migrated or revived.
# Identity depends only on endpoint bytes, never on other recorded windows.
# docs/configuration.md's watcher-marker upgrade note owns the intentional
# one-time cache reset and its notification-only effects.
#
# Obsolete markers are not garbage-collected automatically. For optional cleanup,
# stop both the watcher and away daemon, then archive the obsolete files outside
# STATE (or remove the reviewed files). Limit this to per-endpoint marker families:
# .hash-, .count-, .stale-, .stale-since-, .churn-since-, .dead-reported-,
# .wedge-escalations-, .wedge-permanent-, .wedge-terminal-queued-,
# .wedge-rollback-failed-, .paused-, .paused-rechecked-, .paused-resurfaced-,
# .waiting-resurfaced-, .writing-since-, .writing-resurfaced-, .validating-since-,
# .validating-resurfaced-, .resume-rebase-, and .guard-deferrals-. Preserve
# every current filename containing -v3.; only legacy/v2 suffixes in those
# families are obsolete.
# Do not bulk-clear STATE: task records, wake queues, and task-keyed .subsuper-*
# markers are outside this cleanup. Leaving obsolete files in place is safe.
#
# A key depends only on endpoint bytes, so window_key_to remembers each key it
# derives for the life of the shell: a long-running caller such as the watcher
# pays for one digest per endpoint, not one per endpoint per poll. A child shell
# inherits every key its parent already holds. The memo holds at most
# WINDOW_KEY_MEMO_MAX endpoints and starts over when that fills.
WINDOW_KEY_MEMO_MAX=${WINDOW_KEY_MEMO_MAX:-256}
WINDOW_KEY_MEMO_NAMES=()
WINDOW_KEY_MEMO_VALUES=()

window_key_to() {  # <output-variable> <window>
  local _wk_i=0 _wk_n=${#WINDOW_KEY_MEMO_NAMES[@]} _wk_digest
  while [ "$_wk_i" -lt "$_wk_n" ]; do
    if [ "${WINDOW_KEY_MEMO_NAMES[$_wk_i]}" = "$2" ]; then
      printf -v "$1" '%s' "${WINDOW_KEY_MEMO_VALUES[$_wk_i]}"
      return 0
    fi
    _wk_i=$((_wk_i + 1))
  done
  if command -v shasum >/dev/null 2>&1; then
    _wk_digest=$(printf '%s' "$2" | shasum -a 256)
  else
    _wk_digest=$(printf '%s' "$2" | sha256sum)
  fi
  _wk_digest="v3.${_wk_digest%% *}"
  if [ "$_wk_n" -ge "$WINDOW_KEY_MEMO_MAX" ]; then
    WINDOW_KEY_MEMO_NAMES=()
    WINDOW_KEY_MEMO_VALUES=()
    _wk_n=0
  fi
  WINDOW_KEY_MEMO_NAMES[_wk_n]=$2
  WINDOW_KEY_MEMO_VALUES[_wk_n]=$_wk_digest
  printf -v "$1" '%s' "$_wk_digest"
}

window_key() {  # <window>
  local key
  window_key_to key "$1"
  printf '%s' "$key"
}
