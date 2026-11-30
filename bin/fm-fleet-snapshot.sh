#!/usr/bin/env bash
# fm-fleet-snapshot.sh - structured fleet snapshot with observational caching.
#
# Output contract: `--json` prints one object with schema
# `fm-fleet-snapshot.v1`.
# The command does not acquire the session lock, drain wakes, arm watchers,
# mutate backlog state, or write reports. Its default ledger collector may
# atomically refresh parent-side last-good copies of local and remote home
# summaries under state/secondmate-summary-cache, and it caches each local task's current-state
# read under state/crew-state-cache; those observational cache writes are its
# only fleet-state mutation.
#
# Top-level fields:
#   schema: stable schema id.
#   generated: UTC observation time for this fresh command execution.
#   fm_home: resolved operational home.
#   roots: resolved root/config/data/state/projects directories.
#   backlog: {path,present,records[]} where records are ordered as written in
#     data/backlog.md and cover In flight, Queued, and Done.
#     Canonical tasks-axi rows are structured; free-form non-empty lines in
#     those sections are preserved as unstructured records.
#     Structured rows preserve captain-hold metadata such as hold_kind,
#     hold_reason, and hold_until when tasks-axi emits it. They also carry
#     normalized current_role, requires_child_metadata, blocked_by_ids,
#     unresolved_blocker_ids, captain_actionable, hold_set, hold_reconciled
#     (the latest "Captain hold reconciled:" stamp in the body), hold_age_days,
#     and hold_bucket fields.
#     Repeated blocker tokens remain ordered; a blocker resolves only when its
#     structured record is Done, and missing ids stay open.
#     There is no separate decision type: any captain-held task is the same
#     primitive, whatever kind its row carries.
#     hold_bucket is the single classification for every captain hold, decided
#     only from structured fields - state, hold_kind, hold_until,
#     unresolved_blocker_ids, and the machine-written hold-set timestamp. No
#     hold reason or body prose is ever matched. The buckets are total and
#     mutually exclusive, so every captain hold lands in exactly one and none
#     can fall through: "blocked" when any blocker is unresolved, else "dated"
#     when hold_until is still in the future, else "aged" when an undated hold
#     is at least FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; legacy
#     unstamped holds fall back to `since`), else "live". A non-captain or Done
#     row carries null.
#     captain_actionable means "waiting on the captain now" and is exactly
#     hold_bucket == "live".
#     hold_age_days is the hold's age when computable, else null.
#     Aging is a projection safety net only: the durable deferral remains
#     re-holding with --until.
#     Renderers keep every non-live bucket out of the default Captain's Call,
#     project it as a Charted Next gate stating why, and disclose it in
#     omitted[]; --all-decisions reveals every captain hold available within the
#     bounded snapshot.
#   tasks[]: one row per task metadata record captured at snapshot start, sorted
#     by id. A record removed before capture is omitted. If a captured task's
#     generation changes while observations run, its selected metadata remains
#     but mutable current-state, status, report, and endpoint evidence is discarded
#     rather than attributed to the replacement generation.
#     Local current_state is parsed from bin/fm-crew-state.sh <id> and preserves
#     state, source, detail, and raw line separately. Remote secondmate rows use
#     an explicit unknown value because their endpoint liveness belongs to
#     supervision rather than this snapshot path.
#     paths.status_log.last_event is historical wake-event data only, never
#     current state. age_seconds is null when the emission time is unknown;
#     fm-classify-lib.sh owns the optional emission-time field, and only the
#     age derived from it is published here. A future event time leaves that age
#     unknown rather than clamped to zero.
#     hints.open_decisions is the keyed open-decision set returned by
#     fm-classify-lib.sh's authoritative status_open_decisions fold and reconciled
#     against current_state; hints.pending_decision and hints.blocked_event are
#     booleans derived from that set. A decision raised more than once under
#     its key since it last opened carries .earlier, the notes of its
#     superseded lines oldest first, so options only an earlier line spelled
#     out stay recoverable.
#     endpoint.exists is the cheap local backend endpoint-presence read.
#     endpoint.agent_alive is populated for local secondmates only, where it is
#     useful return-channel supervision data; remote secondmates use "unknown"
#     without a probe, and other tasks use "not_checked".
#   scout_reports[]: present data/<id>/report.md pointers.
#   captain_followups_uncarded[]: {id,step,status,title} for each Done work item
#     whose final status (live state/<id>.status, else the newest archived
#     data/<id>/status*.log) names a step only the captain can do, per
#     fm-classify-lib.sh's status_captain_next_step, while no open captain hold
#     is that item or names it as its origin or gate. Bearings shows each as a
#     "captain follow-up with no card" line so the step never stays chat-only.
#   main_inventory: {valid,reason,orphan_in_flight[],unstructured_current_count} -
#     main-home current-inventory checks shared with secondmate_home_summary_json
#     (orphan structured in-flight ids with no state/<id>.meta, and unstructured
#     current backlog rows). Does not invent live tasks; meta remains truth for
#     workers. Bearings maps failures into omitted[] disclosure (and a Charted
#     Next gate line) rather than silent empty Underway.
#   secondmate_current: {records[],total,shown,truncated} - bounded current summaries
#     for registered secondmates, selected from validated structured state inside
#     each home with explicit provenance, freshness, endpoint evidence, and unknown
#     failure reasons. Parent status and bounded terminal evidence are historical,
#     untrusted supplements only and never override readable structured-home facts.
#     parent_event carries age_seconds from the task's paths.status_log.last_event
#     above. An unreadable-home fallback reports freshness.age_seconds from the
#     observed status file's mtime instead: freshness is how fresh this snapshot's
#     own observation is, never when a worker emitted the event.
#     Each structured-home record carries active_children, in_flight_children,
#     decisions_open, holds, queued, landed, endpoints, counts, and omitted.
#     active_children lists only working children; in_flight_children lists
#     every owned in-flight child in whatever current state it is in, and is
#     null for a summary from an older producer that does not publish it. Each
#     in_flight_children row carries pr_url (its recorded PR, else a PR or MR URL
#     its latest status line names, else null) and last_event{state,note,raw}
#     (its latest status line, cut short) so a parent can name its wait in plain
#     words instead of a raw pane or source-less reading.
#     provenance.summary_source distinguishes "local-ledger", "remote-ledger",
#     "local-ledger-cache", and "remote-ledger-cache". Every usable ledger read,
#     local or remote, refreshes a last-good copy for its registered route under
#     FM_SNAPSHOT_CACHE_DIR. When a later read fails, times out, exceeds the byte
#     limit, finds the home missing or invalid, or finds the home state invalid,
#     that last-good copy is served instead so the home's rows never silently
#     vanish; freshness is then "cached" with read_failure naming why the live read
#     was not used. observed_at/age_seconds come from the selected summary's
#     generation. Every successfully sampled home also carries
#     reconcile_inventory independently of projection trust.
#     Actionable captain holds appear in decisions_open; every captain hold remains
#     in the bounded queued inventory with its structured classification metadata.
#     Generated captain-hold rows in decisions_open and queued carry the full
#     question for presentation, plus uncut title_full and reason_full
#     (queued rows: title_full and hold_reason_full); their overview summary,
#     reason, title, and hold_reason fields stay bounded. A decisions_open
#     captain-hold row also carries hold_set, hold_reconciled, and origin (null
#     when unrecorded), so a reader can tell when the hold was raised or re-held
#     and which task carries it. A status-raised decisions_open row likewise
#     carries its uncut text as question beside the bounded summary, so a
#     question past the summary cut still reaches the parent board. For a local
#     home, a status-raised row whose key the child's own status log has since
#     resolved is dropped at read time, so a summary published before the
#     resolution never keeps the call on the parent board.
#     Both captain-hold row shapes also carry choices (the options, links,
#     free_text, and no_link that bin/fm-captain-hold.sh recorded on the hold),
#     answers (each recorded resolution's at, mode, and first paragraph of
#     words), notes (the task body's other paragraphs, machine lines removed),
#     and report_path.
#     When a local home's summary predates those fields (a captain-hold row with
#     no choices), the reader fills only the absent fields from that home's own
#     backlog row, read-only and within the summary byte bound; remote homes are
#     never read beyond their summary.
#     Before that queued bound is applied, non-captain-actionable rows are selected
#     ahead of captain-actionable rows so separately projected live decisions cannot
#     crowd Charted-Next-eligible work out of the summary. Each group is ordered by
#     filed date newest first, with undated rows stable at the end.
#     A queued title, blocked_reason, or hold_reason crosses untruncated (whitespace
#     collapsed only), so the lavish board's Charted Next text survives the handoff
#     whole; the summary byte cap alone bounds those fields.
#     Structured-home input must declare the current home-summary and hold-classifier
#     schemas; a live ledger or cached copy missing either declaration or declaring
#     an unsupported version is unavailable even when it contains no captain holds.
#     These schemas also accept v1 summaries from older producers.
#   secondmate_landed: {records[],truncated[],unreadable[],partial[]} - the
#     compatibility landed-work roll-up derived from secondmate_current. Readable
#     structured homes are partial, not unreadable, when an unavailable child state
#     or a backlog-vs-metadata inventory mismatch makes their summary incomplete;
#     they retain independently trustworthy structured surfaces. An inventory
#     mismatch also keeps the home's own current classification, which only an
#     unavailable child state or an untrustworthy backlog collapses to unknown.
#     Which closed rows a home contributes is bin/fm-landed-lib.sh's rule, shared
#     with the bearings projection so one Recently Landed section has one owner.
#   contributions: cached owned-contribution coverage; fm-contributions.sh owns it.
#   secondmate_guidance: return-channel action note for renderers and bearings.
#
# --contribution-input prints only the canonical backlog/tasks ownership pair,
# without worker observations or cross-home collection, for the home-local poll.
# Compatibility: JSON is the primary machine-readable surface.
# Human views must render this output instead of parsing state files again.
set -u

JSON_TRANSPORT_DIR=
cleanup_json_files() {
  [ -n "$JSON_TRANSPORT_DIR" ] || return 0
  rm -rf -- "$JSON_TRANSPORT_DIR"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
BACKLOG="$DATA/backlog.md"
SNAPSHOT_NOW=${FM_SNAPSHOT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
if [ -n "${FM_SNAPSHOT_NOW_EPOCH:-}" ]; then
  SNAPSHOT_EPOCH=$FM_SNAPSHOT_NOW_EPOCH
else
  SNAPSHOT_EPOCH=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date -u -d "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date +%s)
fi
case "$SNAPSHOT_EPOCH" in ''|*[!0-9]*) SNAPSHOT_EPOCH=$(date +%s) ;; esac
# The observation date gates captain-hold deferral: a `hold-until` date still in
# the future keeps a captain hold out of captain_actionable until it is due
# (tasks-axi's own contract: the hold is inactive on and after that date).
SNAPSHOT_TODAY=${SNAPSHOT_NOW%%T*}
case "$SNAPSHOT_TODAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) SNAPSHOT_TODAY=$(date -u +%Y-%m-%d) ;;
esac

# Cross-home bounds are explicit so one broken or unexpectedly large home cannot
# hang or explode the parent snapshot.
FM_SNAPSHOT_SECONDMATES=${FM_SNAPSHOT_SECONDMATES:-20}
FM_SNAPSHOT_CREW_STATE_TIMEOUT=${FM_SNAPSHOT_CREW_STATE_TIMEOUT:-10}
FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=${FM_SNAPSHOT_LOCAL_READ_CONCURRENCY:-8}
FM_SNAPSHOT_BUDGET=${FM_SNAPSHOT_BUDGET:-5}
FM_SNAPSHOT_CACHE_DIR=${FM_SNAPSHOT_CACHE_DIR:-$STATE/secondmate-summary-cache}
FM_SNAPSHOT_SECONDMATE_MAX_BYTES=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
FM_SNAPSHOT_SECONDMATE_CHILDREN=${FM_SNAPSHOT_SECONDMATE_CHILDREN:-20}
FM_SNAPSHOT_SECONDMATE_QUEUED=${FM_SNAPSHOT_SECONDMATE_QUEUED:-20}
FM_SNAPSHOT_SECONDMATE_DECISIONS=${FM_SNAPSHOT_SECONDMATE_DECISIONS:-20}
FM_SNAPSHOT_TERMINAL_LINES=${FM_SNAPSHOT_TERMINAL_LINES:-8}
FM_SNAPSHOT_TERMINAL_BYTES=${FM_SNAPSHOT_TERMINAL_BYTES:-4096}
FM_SNAPSHOT_TERMINAL_TIMEOUT=${FM_SNAPSHOT_TERMINAL_TIMEOUT:-2}
FM_SNAPSHOT_PARENT_ACTIVITY_LINES=${FM_SNAPSHOT_PARENT_ACTIVITY_LINES:-256}
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=${FM_SNAPSHOT_PARENT_ACTIVITY_BYTES:-65536}
FM_SNAPSHOT_PARENT_ACTIVITIES=${FM_SNAPSHOT_PARENT_ACTIVITIES:-20}
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT=${FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT:-2}
FM_SNAPSHOT_REGISTRY_LINES=${FM_SNAPSHOT_REGISTRY_LINES:-256}
FM_SNAPSHOT_REGISTRY_BYTES=${FM_SNAPSHOT_REGISTRY_BYTES:-65536}
FM_SNAPSHOT_REGISTRY_RECORDS=${FM_SNAPSHOT_REGISTRY_RECORDS:-40}
FM_SNAPSHOT_REGISTRY_TIMEOUT=${FM_SNAPSHOT_REGISTRY_TIMEOUT:-2}
FM_SNAPSHOT_CREW_STATE_CACHE_TTL=${FM_SNAPSHOT_CREW_STATE_CACHE_TTL:-30}
FM_SNAPSHOT_CREW_STATE_CACHE_DIR=${FM_SNAPSHOT_CREW_STATE_CACHE_DIR:-$STATE/crew-state-cache}
validate_positive_bound() {  # <name> <value>
  case "$2" in
    ''|*[!0-9]*|0)
      printf 'fm-fleet-snapshot: %s must be a positive integer\n' "$1" >&2
      exit 2
      ;;
  esac
}
case "$FM_SNAPSHOT_SECONDMATES" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_SECONDMATES must be a non-negative integer" >&2
    exit 2
    ;;
esac
validate_positive_bound FM_SNAPSHOT_CREW_STATE_TIMEOUT "$FM_SNAPSHOT_CREW_STATE_TIMEOUT"
case "$FM_SNAPSHOT_CREW_STATE_CACHE_TTL" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_CREW_STATE_CACHE_TTL must be a non-negative integer" >&2
    exit 2
    ;;
esac
# The cache clock is the real wall clock, never FM_SNAPSHOT_NOW_EPOCH, so a
# pinned observation time cannot keep a cached read alive forever.
CREW_STATE_CACHE_NOW=$(date +%s)
validate_positive_bound FM_SNAPSHOT_LOCAL_READ_CONCURRENCY "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY"
validate_positive_bound FM_SNAPSHOT_BUDGET "$FM_SNAPSHOT_BUDGET"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_MAX_BYTES "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_CHILDREN "$FM_SNAPSHOT_SECONDMATE_CHILDREN"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_QUEUED "$FM_SNAPSHOT_SECONDMATE_QUEUED"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_DECISIONS "$FM_SNAPSHOT_SECONDMATE_DECISIONS"
validate_positive_bound FM_SNAPSHOT_TERMINAL_LINES "$FM_SNAPSHOT_TERMINAL_LINES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_BYTES "$FM_SNAPSHOT_TERMINAL_BYTES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_TIMEOUT "$FM_SNAPSHOT_TERMINAL_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_LINES "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_BYTES "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITIES "$FM_SNAPSHOT_PARENT_ACTIVITIES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_REGISTRY_LINES "$FM_SNAPSHOT_REGISTRY_LINES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_BYTES "$FM_SNAPSHOT_REGISTRY_BYTES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_RECORDS "$FM_SNAPSHOT_REGISTRY_RECORDS"
validate_positive_bound FM_SNAPSHOT_REGISTRY_TIMEOUT "$FM_SNAPSHOT_REGISTRY_TIMEOUT"
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=${FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS:-14}
case "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS must be a non-negative integer" >&2
    exit 2
    ;;
esac

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# The classifier also loads fm_run_timed; reuse that bounded-execution owner.
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-ff-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-ff-lib.sh"  # validate_secondmate_home: shared seeded-home boundary checks
# shellcheck source=bin/fm-landed-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-landed-lib.sh"  # FM_LANDED_JQ_DEFS: the shared landed selector
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-standing-mandate-lib.sh
. "$SCRIPT_DIR/fm-standing-mandate-lib.sh"  # mandate_rest: a mate's dated rest record

usage() {
  cat <<'EOF'
usage: fm-fleet-snapshot.sh --json
       fm-fleet-snapshot.sh --secondmate-home-summary

Print a structured snapshot of the firstmate fleet.
JSON is the stable machine-readable output contract. The default snapshot
refreshes only its parent-side remote-summary cache as an observational side effect.

--contribution-input emits the canonical local backlog/tasks ownership pair only,
without worker observations or cross-home collection.

--secondmate-home-summary emits the bounded structured summary used after a
validated registered-home handoff. It is local-only, skips nested secondmate
aggregation, includes generated_epoch for freshness arithmetic, and marks
inventory contradictions or unavailable child state invalid.
kind=secondmate meta records are not child inventory for unowned_current or
terminal_in_flight; they never have backlog rows.
Its invalidity object names the normalized failure kind and affected ids.
Actionable tasks-axi captain holds appear as decisions_open and stay visible in
queued with hold_reason, hold_kind, hold_until,
hold_bucket, hold_age_days, and plural blocker fields for downstream
projections. A captain hold is actionable only when every blocker is Done, any
hold-until date has arrived, and an undated hold remains below the aging threshold.
Cross-home collection uses FM_SNAPSHOT_SECONDMATES (default 20, 0 lifts the
count bound) and FM_SNAPSHOT_SECONDMATE_MAX_BYTES.
Every sampled remote home's state/home-summary.json is fetched concurrently
under one FM_SNAPSHOT_BUDGET (default 5 seconds). For local and remote homes
alike, a valid prior copy under FM_SNAPSHOT_CACHE_DIR is used when the live read
fails, is invalid, consumes the budget, or the home itself is missing or invalid. Every ledger and cached copy must declare the current hold-classifier
schema, even when it contains no captain holds; older summaries are rejected. A
home with neither a valid current ledger nor a valid current cached copy is
reported unreadable with the reason; collection never computes a summary in
that home.
Each local per-task current-state read is bounded by FM_SNAPSHOT_CREW_STATE_TIMEOUT
(default 10 seconds); a read that hits the bound reports state unknown. Local task
observations run in batches of up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY tasks
(default 8), each task's status-history fold and row composition running in its
own observation worker, and each batch waits for its slowest task before the next
batch starts. That fold and the bounded current-state read both scan the task's
whole status history, so collection time still grows with accumulated history.
A known current-state read is reused from FM_SNAPSHOT_CREW_STATE_CACHE_DIR
(default state/crew-state-cache) while the task's status log and metadata are
unchanged, for at most FM_SNAPSHOT_CREW_STATE_CACHE_TTL seconds (default 30;
0 disables the cache).
Remote secondmate endpoint liveness is not probed by this command.
Terminal contradiction evidence uses
FM_SNAPSHOT_TERMINAL_LINES, FM_SNAPSHOT_TERMINAL_BYTES, and
FM_SNAPSHOT_TERMINAL_TIMEOUT and never becomes canonical current state.
Parent activity evidence uses FM_SNAPSHOT_PARENT_ACTIVITY_LINES,
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES, FM_SNAPSHOT_PARENT_ACTIVITIES, and
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT, with truncation disclosed in the result.
The registered secondmate table uses FM_SNAPSHOT_REGISTRY_LINES,
FM_SNAPSHOT_REGISTRY_BYTES, FM_SNAPSHOT_REGISTRY_RECORDS, and
FM_SNAPSHOT_REGISTRY_TIMEOUT, with unavailability and truncation disclosed.
Every captain hold carries hold_bucket, decided only from structured fields and
never from hold reason or body prose: "blocked", "dated", "aged", or "live".
An undated hold ages once its hold-set timestamp is at least
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; 0 ages every hold with a
non-negative computed age); legacy holds without a stamp fall back to their
since date, and re-holding with --until remains the durable deferral.
EOF
}

OUTPUT_MODE=json
case "${1:---json}" in
  --json) ;;
  --secondmate-home-summary) OUTPUT_MODE=secondmate-home-summary ;;
  --contribution-input) OUTPUT_MODE=contribution-input ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-snapshot: jq not found" >&2; exit 1; }

bool_json() {
  if [ "$1" = 1 ]; then printf 'true'; else printf 'false'; fi
}

meta_value() {  # <meta-file> <key>
  fm_meta_get "$1" "$2"
}

last_nonempty_line() {  # <file>
  [ -f "$1" ] || return 1
  grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -1
}

# A local crew-state read is bounded so one slow child cannot extend this
# snapshot without limit. Remote secondmate endpoint liveness is never read here.
# A local read that hits the bound folds to state unknown. The result is a
# four-line record (raw, state, source, detail; each a single line) that
# task_json_lines turns into the current_state object inside its one jq call.
crew_state_record() {  # <id> [<captured-meta>] [<captured-status>]
  local id=$1 captured_meta=${2:-} captured_status=${3:-} raw rest state source detail sep
  raw=$(
    fm_run_timed "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" \
      env FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_HOME="$FM_HOME" \
      FM_STATE_OVERRIDE="$STATE" \
      FM_CREW_STATE_META_OVERRIDE="$captured_meta" \
      FM_CREW_STATE_STATUS_OVERRIDE="$captured_status" \
      FM_DATA_OVERRIDE="$DATA" \
      FM_PROJECTS_OVERRIDE="$PROJECTS" \
      FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null || true
  )
  raw=$(printf '%s\n' "$raw" | head -1)
  sep=' · '
  state=unknown
  source=none
  detail=
  case "$raw" in
    state:\ *"$sep"source:\ *)
      rest=${raw#state: }
      state=${rest%%"$sep"source: *}
      rest=${rest#*"$sep"source: }
      case "$rest" in
        *"$sep"*) source=${rest%%"$sep"*}; detail=${rest#*"$sep"} ;;
        *) source=$rest ;;
      esac
      ;;
  esac
  printf '%s\n%s\n%s\n%s\n' "$raw" "$state" "$source" "$detail"
}

# Identity of one live input file for the crew-state cache key: device, inode,
# mtime and size, or "absent". An append changes the size and an atomic rewrite
# changes the inode, so either invalidates the cached read.
crew_state_file_stamp() {  # <file>
  local stamp
  if [ "$(uname)" = Darwin ]; then
    stamp=$(/usr/bin/stat -f '%d:%i:%m:%z' "$1" 2>/dev/null) || stamp=absent
  else
    stamp=$(stat -c '%d:%i:%Y:%s' "$1" 2>/dev/null) || stamp=absent
  fi
  printf '%s' "$stamp"
}

# Per-task cache of the crew-state record. fm-crew-state.sh is the costliest
# per-task read, and most snapshots see the same status and meta as the last one.
# A cached record is reused only while the live state/<id>.status and
# state/<id>.meta keep the stamps they had when it was read, and only for
# FM_SNAPSHOT_CREW_STATE_CACHE_TTL seconds (default 30; 0 disables the cache).
# The TTL bounds how long a change in a source the stamps cannot see (a
# no-mistakes run step, a pane going idle, a forge merge) stays hidden.
# The caller takes the key before it captures the status log, so an append that
# lands after the capture leaves a stale key and the next snapshot reads again.
# An unknown read (a timeout, a missing helper) is never cached.
crew_state_cache_key() {  # <id>
  printf '%s/%s' "$(crew_state_file_stamp "$STATE/$1.status")" "$(crew_state_file_stamp "$STATE/$1.meta")"
}

crew_state_cached_record() {  # <id> <captured-meta> <captured-status> <cache-key>
  local id=$1 key=$4 cache tmp stored_key stored_at record
  if [ "$FM_SNAPSHOT_CREW_STATE_CACHE_TTL" = 0 ]; then
    crew_state_record "$id" "$2" "$3"
    return
  fi
  cache="$FM_SNAPSHOT_CREW_STATE_CACHE_DIR/$id"
  if [ -f "$cache" ] && { IFS= read -r stored_key && IFS= read -r stored_at; } < "$cache" \
    && [ "$stored_key" = "$key" ] \
    && case "$stored_at" in ''|*[!0-9]*) false ;; *) true ;; esac \
    && [ "$CREW_STATE_CACHE_NOW" -ge "$stored_at" ] \
    && [ $((CREW_STATE_CACHE_NOW - stored_at)) -lt "$FM_SNAPSHOT_CREW_STATE_CACHE_TTL" ]; then
    tail -n +3 "$cache"
    return
  fi
  record=$(crew_state_record "$id" "$2" "$3")
  printf '%s\n' "$record"
  case "$record" in $'\n'*|*$'\n'unknown$'\n'*) return 0 ;; esac
  mkdir -p "$FM_SNAPSHOT_CREW_STATE_CACHE_DIR" 2>/dev/null || return 0
  tmp="$cache.tmp.$$"
  if printf '%s\n%s\n%s\n' "$key" "$CREW_STATE_CACHE_NOW" "$record" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$cache" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
  return 0
}

crew_state_unknown_record() {  # <detail>
  printf '\nunknown\nnone\n%s\n' "$1"
}

first_pr_url_in_file() {  # <file>
  [ -f "$1" ] || return 1
  grep -Eo 'https?://[^[:space:])"]+/pull/[0-9]+' "$1" 2>/dev/null | head -1
}

# Isolate this read-only projection from the fleet collector's shell state.
backlog_json() (  # [<backlog-path>] - defaults to this home's $BACKLOG
  local backlog=${1:-$BACKLOG}
  if [ ! -f "$backlog" ]; then
    jq -n --arg path "$backlog" '{path:$path,present:false,records:[]}'
    return 0
  fi

  set -o pipefail
  # shellcheck disable=SC2094
  jq -Rn --arg path "$backlog" --arg today "$SNAPSHOT_TODAY" --arg now "$SNAPSHOT_NOW" \
    --argjson age_days "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" '
    def trim: gsub("^[[:space:]]+|[[:space:]]+$"; "");
    def timestamp_epoch($d):
      if ($d | type) != "string" then null
      elif ($d | test("T")) then try ($d | fromdateiso8601) catch null
      else try (($d + "T00:00:00Z") | fromdateiso8601) catch null end;
    def days_between($from; $to):
      (timestamp_epoch($from)) as $a
      | (timestamp_epoch($to)) as $b
      | if $a == null or $b == null then null
        else (($b - $a) / 86400 | floor) end;
    def section_state:
      if . == "In flight" then "in_flight"
      elif . == "Queued" then "queued"
      elif . == "Done" then "done"
      else null end;
    def cap($rest; $re):
      (((($rest | capture($re)?) // {}) | .v) // null) as $v
      | if $v == null then null else ($v | trim) end;
    def metadata($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + ":[[:space:]]*(?<v>[^,)]*)");
    # LOAD-BEARING, do not remove as a duplicate definition of the kind field.
    # tasks-axi 0.2.5 omits the (kind: ...) metadata when a title starts with
    # uppercase SCOUT or SHIP at a JavaScript word boundary (ASCII letters,
    # digits, and underscore are word characters), so those rows carry no
    # explicit kind to read. Without this fallback a scout whose title starts
    # with SCOUT reports kind null, its
    # recorded report stops counting as a delivery, and it drops out of Recently
    # Landed - the defect this selector exists to fix. Pinned by
    # the producer word-boundary regression in tests/fm-bearings-snapshot.test.sh.
    def kind_of($rest):
      metadata($rest; "kind") as $kind
      | if $kind != null then $kind
        elif ($rest | test("^SCOUT(?![A-Za-z0-9_])")) then "scout"
        elif ($rest | test("^SHIP(?![A-Za-z0-9_])")) then "ship"
        else null end;
    def hold_metadata($rest):
      cap($rest; ".*\\(hold:[[:space:]]*(?<v>[^)]*)");
    def metadata_word($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + "[[:space:]]+(?<v>[^,)]*)");
    def url_pattern: "https?://[^[:space:])\"<>]+";
    def wrapped_url_pattern: "<?" + url_pattern + ">?";
    def links($rest): [$rest | scan(url_pattern)];
    def strip_trailing_metadata:
      reduce range(0; 20) as $_ (.;
        sub("[[:space:]]*\\([[:space:]]*(?:(?:repo|kind|priority|hold|hold-kind|hold-until):[[:space:]]*[^)]*|(?:since|merged|reported|done)[[:space:]]+[^)]*)[[:space:]]*\\)[[:space:]]*$"; ""));
    def strip_title_artifacts:
      sub("[[:space:]]+-[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+-[[:space:]]+local main$"; "")
      | sub("[[:space:]]+local main$"; "")
      | sub("[[:space:]]+-[[:space:]]*$"; "");
    def clean_title:
      strip_trailing_metadata
      | strip_title_artifacts
      | gsub("[[:space:]]+"; " ")
      | trim;
    def title_of($rest):
      $rest
      | gsub(wrapped_url_pattern; "")
      | sub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:])]+[[:space:]]+-[[:space:]]+.*$"; "")
      | gsub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:]]+"; "")
      | clean_title;
    def blocked_by_ids($rest):
      [ $rest | scan("blocked-by:[[:space:]]+(?<id>[^[:space:])]+)") | .[0] ]
      | reduce .[] as $id ([]; if index($id) == null then . + [$id] else . end);
    def blocked_reason($rest):
      cap($rest; ".*blocked-by:[[:space:]]*[^[:space:])]+[[:space:]]+-[[:space:]]*(?<v>.*)$") as $reason
      | if $reason == null then null
        else ($reason | clean_title | if . == "" then null else . end)
        end;
    def local_note($rest):
      cap(($rest | strip_trailing_metadata); ".*(?:^|[[:space:]]+-[[:space:]]+|[[:space:]])(?<v>local main)$");
    def completion($rest):
      (metadata_word($rest; "merged")) as $merged
      | (metadata_word($rest; "reported")) as $reported
      | (metadata_word($rest; "done")) as $done
      | if $merged != null then {verb:"merged",date:$merged}
        elif $reported != null then {verb:"reported",date:$reported}
        elif $done != null then {verb:"done",date:$done}
        else {verb:null,date:null} end;
    # The structured header of a hold is the paragraph that opens with the hold-set
    # stamp; bin/fm-captain-hold.sh owns the line format.
    def stamp_line: test("^Captain hold set:[[:space:]]*[0-9]{4}-[0-9]{2}-[0-9]{2}");
    def machine_line:
      stamp_line
      or test("^Captain hold (origin|option|free text|link|no link):[[:space:]]");
    def resolution_head: test("^Resolution recorded by fm-(captain|decision)-hold\\.$");
    def hold_choices($paras):
      (if ($paras | length) > 0 and ($paras[0][0] | stamp_line) then $paras[0][1:] else [] end) as $header
      | {options:[$header[]
           | capture("^Captain hold option:[[:space:]]*(?<v>[^=[:space:]]+)(?:=(?<l>.+))?$")?
           | {value:.v,label:((.l // .v) | trim | .[:200])}][:12],
         links:[$header[]
           | capture("^Captain hold link:[[:space:]]*(?<t>[^[:space:]]+)(?:[[:space:]]+(?<l>.*))?$")?
           | {target:.t,label:((.l // "") | trim | .[:200])}][:8],
         free_text:any($header[]; test("^Captain hold free text:[[:space:]]*yes$")),
         no_link:any($header[]; test("^Captain hold no link:[[:space:]]*yes$"))};
    # Each resolution record is a machine paragraph followed by the paragraph
    # holding the recorded words; only that first paragraph is shown.
    def hold_answers($paras):
      [range(0; ($paras | length)) as $i
       | $paras[$i] as $p
       | select(($p[0] | resolution_head))
       | ($paras[$i + 1] // []) as $words
       | select(($words[0] // "") | test("^(Captain decision|Reconciliation evidence):$"))
       | {at:([$p[] | capture("^Resolved at:[[:space:]]*(?<v>.+)$")? | .v][0] // null),
          mode:([$p[] | capture("^Resolution mode:[[:space:]]*(?<v>.+)$")? | .v][0] // null),
          text:($words[1:] | join("\n") | .[:2000])}][:12];
    def body_notes($paras):
      [range(0; ($paras | length)) as $i
       | $paras[$i] as $p
       | select(($p[0] | resolution_head) | not)
       | select($i == 0 or (($paras[$i - 1][0] | resolution_head) | not))
       | [$p[] | select(machine_line | not)]
       | select(length > 0)
       | join("\n") | .[:1000]][:12];
    def row_match($line):
      (($line | capture("^[-*][[:space:]]+\\[(?<check>[ xX])\\][[:space:]]+(?<id>[^[:space:]]+)[[:space:]]+-[[:space:]]+(?<rest>.*)$")?) //
       (($line | capture("^[-*][[:space:]]+\\*\\*(?<id>[^*]+)\\*\\*[[:space:]]+-[[:space:]]+(?<rest>.*)$")?)
        | if . == null then null else . + {check:" "} end));
    def structured_row($line):
      ($line | test("^[-*][[:space:]]+\\[[ xX]\\][[:space:]]+[^[:space:]]+[[:space:]]+-[[:space:]]+"))
      or ($line | test("^[-*][[:space:]]+\\*\\*[^*]+\\*\\*[[:space:]]+-[[:space:]]+"));
    def parse_row($line; $section; $order):
      row_match($line) as $m
      | if $m == null then
          {order:$order,state:$section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}
        else
          ($m.rest) as $rest
          | {order:$order,
             state:$section,
             structured:true,
             id:($m.id | trim),
             checked:($m.check | test("[xX]")),
             title:title_of($rest),
             repo:metadata($rest; "repo"),
             kind:kind_of($rest),
             priority:metadata($rest; "priority"),
             hold_reason:hold_metadata($rest),
             hold_kind:metadata($rest; "hold-kind"),
             hold_until:metadata($rest; "hold-until"),
             hold_set:null,
             hold_reconciled:null,
             blocked_by:cap($rest; ".*blocked-by:[[:space:]]*(?<v>[^[:space:])]+).*"),
             blocked_by_ids:blocked_by_ids($rest),
             blocked_reason:blocked_reason($rest),
             since:metadata_word($rest; "since"),
             merged:metadata_word($rest; "merged"),
             reported:metadata_word($rest; "reported"),
             done:metadata_word($rest; "done"),
             completion:completion($rest),
             links:links($rest),
             pr_url:((links($rest) | map(select(test("/pull/[0-9]+"))) | .[0]) // null),
             report_path:cap($rest; ".*(?<v>data/[^[:space:])]+/report\\.md).*"),
             local_note:local_note($rest),
             raw:$line,
             body_lines:[],
             body_excerpt:null}
        end;
    reduce inputs as $line
      ({path:$path,present:true,records:[],section:null,order:0};
       if ($line | test("^##[[:space:]]+")) then
         .section = (($line | sub("^##[[:space:]]+";"") | trim) | section_state)
       elif ($line | trim) == "" then
         if .section != null and (.records | length) > 0 and (.records[-1].structured == true)
         then .records[-1].body_gap = true else . end
       elif .section == null then
         .
       elif structured_row($line) then
         .order += 1
         | .records += [parse_row($line; .section; .order)]
       elif ((.records | length) > 0 and (.records[-1].structured == true) and ($line | test("^[[:space:]]+"))) then
         ($line | trim) as $body
         | .records[-1].body_lines += [$body]
         | if (.records[-1].body_gap // false) or ((.records[-1].body_paras // []) | length) == 0
           then .records[-1].body_paras = ((.records[-1].body_paras // []) + [[$body]])
             | .records[-1].body_gap = false
           else .records[-1].body_paras[-1] += [$body] end
       else
         .order += 1
         | .records += [{order:.order,state:.section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}]
       end)
    | .records |= map(
        if (.body_lines | length) > 0 then
          .hold_set = cap(.body_lines[0]; "^Captain hold set:[[:space:]]*(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
          | .hold_reconciled = ([.body_lines[]
              | capture("^Captain hold reconciled:[[:space:]]*(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$")?
              | .v] | max)
          | .local_note = (.local_note
              // (if any(.body_lines[];
                    test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))
                  then null
                  else cap(.body_lines[-1]; "^(?<v>local main)$")
                  end))
          | .body_excerpt = ((.body_lines | join(" "))[:240])
          | (.body_paras // []) as $paras
          | .hold_choices = hold_choices($paras)
          | .hold_answers = hold_answers($paras)
          | .body_notes = body_notes($paras)
        else . end
        | del(.body_paras, .body_gap))
    | .records as $records
    | (reduce ($records[] | select(.structured)) as $record ({};
         .[$record.id] = ((.[$record.id] // true) and ($record.state == "done")))) as $resolved_ids
    | .records |= map(
        if .structured then
          . as $record
          | .unresolved_blocker_ids = [
              $record.blocked_by_ids[] as $blocker
              | select($resolved_ids[$blocker] != true)
              | $blocker
            ]
          | .current_role =
              (if .state == "in_flight" and .hold_reason != null and .hold_kind != null then "held"
               elif .state == "in_flight" and .kind == "program" then "program"
               elif .state == "in_flight" then "worker"
               elif .state == "queued" then "queued"
               else "done" end)
          | .requires_child_metadata = (.current_role == "worker")
          | .hold_age_days = days_between((.hold_set // .since); $now)
          | .hold_bucket =
              (if .hold_kind != "captain" or .hold_reason == null or .state == "done" then null
               elif (.unresolved_blocker_ids | length) > 0 then "blocked"
               elif .hold_until != null and .hold_until > $today then "dated"
               elif .hold_until == null and .hold_age_days != null
                    and .hold_age_days >= $age_days then "aged"
               else "live" end)
          | .captain_actionable = (.hold_bucket == "live")
        else . end)
    | del(.section,.order)
  ' < "$backlog" | fm_hold_reason_decode_stream json
)

SNAPSHOT_TASK_DIR=
SNAPSHOT_TASK_METAS=()
SNAPSHOT_TASK_META_COUNT=0

snapshot_task_cleanup() {
  [ -z "$SNAPSHOT_TASK_DIR" ] || rm -rf -- "$SNAPSHOT_TASK_DIR"
  SNAPSHOT_TASK_DIR=
  SNAPSHOT_TASK_METAS=()
  SNAPSHOT_TASK_META_COUNT=0
}

snapshot_wait_current_reads() {  # <pid>...
  local pid rc=0
  for pid in "$@"; do
    wait "$pid" || rc=1
  done
  return "$rc"
}

snapshot_capture_optional() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  cp -p -- "$source" "$destination" && return 0
  # Teardown may remove an optional observation after the existence check.
  if [ ! -e "$source" ]; then
    rm -f -- "$destination"
    return 0
  fi
  return 1
}

snapshot_mark_optional_present() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  : > "$destination"
}

snapshot_task_generation_is_current() {  # <captured-meta> <id>
  local captured_meta=$1 id=$2 current_meta captured_gen current_gen captured_contents current_contents
  current_meta="$STATE/$id.meta"
  [ -f "$current_meta" ] || return 1
  captured_gen=$(meta_value "$captured_meta" spawn_gen)
  if [ -n "$captured_gen" ]; then
    current_gen=$(meta_value "$current_meta" spawn_gen)
    [ "$current_gen" = "$captured_gen" ]
  else
    # Legacy metadata has no generation token. Exact equality is the strongest
    # available identity check and still detects ordinary teardown/relaunches.
    captured_contents=$(<"$captured_meta") || return 1
    current_contents=$(<"$current_meta") || return 1
    [ "$current_contents" = "$captured_contents" ]
  fi
}

prefetch_task_observations() {  # <meta> <id>
  local meta=$1 id=$2 remote_host current_file endpoint_file current_pid='' current_rc=0
  local status_log status_capture report_path report_capture open_file crew_key=''
  local kind backend target endpoint_exists=null agent_alive=not_checked generation_current=1
  remote_host=$(meta_value "$meta" remote_host)
  current_file="$SNAPSHOT_TASK_DIR/$id.crew"
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  open_file="$SNAPSHOT_TASK_DIR/$id.open-decisions"
  status_log="$STATE/$id.status"
  status_capture="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$DATA/$id/report.md"
  report_capture="$SNAPSHOT_TASK_DIR/$id.report"
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship

  snapshot_task_generation_is_current "$meta" "$id" || generation_current=0
  if [ "$generation_current" = 1 ]; then
    [ "$FM_SNAPSHOT_CREW_STATE_CACHE_TTL" = 0 ] || crew_key=$(crew_state_cache_key "$id")
    snapshot_capture_optional "$status_log" "$status_capture" || current_rc=1
    snapshot_mark_optional_present "$report_path" "$report_capture" || current_rc=1
  fi

  if [ -n "$remote_host" ]; then
    crew_state_unknown_record "remote endpoint liveness not collected by fleet snapshot" \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  elif [ "$generation_current" = 1 ]; then
    crew_state_cached_record "$id" "$meta" "$status_capture" "$crew_key" > "$current_file" &
    current_pid=$!
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
    if [ -n "$target" ]; then
      if fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
        endpoint_exists=true
      else
        endpoint_exists=false
      fi
      if [ "$kind" = secondmate ]; then
        agent_alive=$(fm_backend_agent_alive "$backend" "$target" 2>/dev/null || printf unknown)
      fi
    fi
  else
    crew_state_unknown_record "task generation changed during snapshot" \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  fi

  # The whole-stream open-decision fold costs time proportional to the task's
  # status history, so it runs here while the bounded current-state read is
  # still outstanding rather than after every read has finished.
  status_open_decisions "$status_capture" "$kind" > "$open_file" || current_rc=1
  [ -z "$current_pid" ] || wait "$current_pid" || current_rc=1
  # All mutable observations must belong to the metadata generation captured in
  # the manifest. If teardown/relaunch raced any read, discard the whole sample.
  if ! snapshot_task_generation_is_current "$meta" "$id"; then
    rm -f -- "$status_capture" "$report_capture"
    : > "$open_file" || current_rc=1
    crew_state_unknown_record "task generation changed during snapshot" \
      > "$current_file" || current_rc=1
    endpoint_exists=null
    agent_alive=unknown
  fi
  printf 'endpoint_exists=%s\nagent_alive=%s\n' "$endpoint_exists" "$agent_alive" > "$endpoint_file" || current_rc=1
  [ "$current_rc" -eq 0 ] || return "$current_rc"
  task_json_row "$meta" "$id" > "$SNAPSHOT_TASK_DIR/$id.row"
}

# Each task's observations and row composition are independent of every other
# task's. Start each task's current-state and endpoint reads together, fold its
# status history while they run, and compose its row in the same worker. Workers
# run in batches of up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY tasks and each batch
# waits for its slowest task, so a fleet pays its slowest task once per batch
# rather than every task's no-mistakes response window and status history in
# series, while every command bound remains owned by fm-timeout-lib.sh. The fold
# still scans each task's whole history, so a batch's cost grows with its longest
# accumulated history.
prefetch_task_current_states() {
  local meta captured_meta id active=0 index=0 rc=0
  local -a pids=()
  snapshot_task_cleanup
  SNAPSHOT_TASK_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-tasks.XXXXXX") || return 1
  # Keep the metadata generation that selected each task beside its observations.
  # Publishers replace metadata atomically, so copying before workers start gives
  # composition one coherent task manifest even if publication or teardown races it.
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    id=$(basename "$meta" .meta)
    captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
    if ! cp -- "$meta" "$captured_meta" 2>"$captured_meta.copy-error"; then
      # Teardown may unlink a task after the glob selected it but before cp opens
      # it. That task is no longer in the inventory; other copy failures remain
      # fatal rather than silently producing a partial snapshot.
      if [ ! -e "$meta" ]; then
        rm -f -- "$captured_meta" "$captured_meta.copy-error"
        continue
      fi
      cat "$captured_meta.copy-error" >&2
      snapshot_task_cleanup
      return 1
    fi
    rm -f -- "$captured_meta.copy-error"
    SNAPSHOT_TASK_METAS[SNAPSHOT_TASK_META_COUNT]=$captured_meta
    SNAPSHOT_TASK_META_COUNT=$((SNAPSHOT_TASK_META_COUNT + 1))
  done
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    id=$(basename "$meta" .meta)
    prefetch_task_observations "$meta" "$id" &
    pids[active]=$!
    active=$((active + 1))
    index=$((index + 1))
    if [ "$active" -ge "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY" ]; then
      snapshot_wait_current_reads "${pids[@]}" || rc=1
      pids=()
      active=0
    fi
  done
  if [ "$active" -gt 0 ]; then
    snapshot_wait_current_reads "${pids[@]}" || rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    snapshot_task_cleanup
    return 1
  fi
}

# Compose one task row from the observations its own worker captured.
task_json_row() {  # <captured-meta> <id>
  local meta=$1 id=$2 original_meta kind harness mode yolo project worktree home projects spawn_gen branch backend target status_log report_path
  local remote_host remote_root current_file endpoint_file observation_line
  local pr pr_source endpoint_exists agent_alive
  local last_event_raw last_event_verb last_event_note last_event_age last_event_epoch status_present
  local current_raw current_state current_source current_detail report_present=0 pr_from_status
  local meta_present report_path_present worktree_present home_present open_decisions_tsv open_decisions_history

  original_meta="$STATE/$id.meta"
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship
  harness=$(meta_value "$meta" harness)
  mode=$(meta_value "$meta" mode)
  yolo=$(meta_value "$meta" yolo)
  project=$(meta_value "$meta" project)
  worktree=$(meta_value "$meta" worktree)
  home=$(meta_value "$meta" home)
  projects=$(meta_value "$meta" projects)
  spawn_gen=$(meta_value "$meta" spawn_gen)
  branch=$(meta_value "$meta" branch)
  remote_host=$(meta_value "$meta" remote_host)
  remote_root=$(meta_value "$meta" remote_root)
  if [ -n "$remote_host" ]; then
    backend=$(meta_value "$meta" remote_backend)
    [ -n "$backend" ] || backend=unknown
    target=$(meta_value "$meta" remote_target)
  else
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
  fi
  status_log="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$SNAPSHOT_TASK_DIR/$id.report"
  pr=$(meta_value "$meta" pr)
  pr_source=meta
  if [ -z "$pr" ]; then
    pr_from_status=$(first_pr_url_in_file "$status_log" || true)
    pr=$pr_from_status
    pr_source=status_event
  fi
  if [ -z "$pr" ]; then
    pr_source=absent
  fi

  # Every per-task field is gathered in the shell and composed by the one jq
  # call at the end of this function, so a task costs one jq process.
  current_file="$SNAPSHOT_TASK_DIR/$id.crew"
  [ -f "$current_file" ] || return 1
  {
    IFS= read -r current_raw || true
    IFS= read -r current_state || true
    IFS= read -r current_source || true
    IFS= read -r current_detail || true
  } < "$current_file"
  # The status log's newest event, observed from the captured copy.
  status_present=0
  last_event_raw=''
  last_event_verb=''
  last_event_note=''
  last_event_age=null
  if [ -f "$status_log" ]; then
    status_present=1
    last_event_raw=$(last_nonempty_line "$status_log" || true)
    last_event_verb=$(status_line_verb "$last_event_raw")
    last_event_note=$(status_line_note "$last_event_raw")
    last_event_epoch=$(status_line_at_epoch "$last_event_raw") || last_event_epoch=null
    if [ "$last_event_epoch" != null ] && [ "$last_event_epoch" -le "$SNAPSHOT_EPOCH" ]; then
      last_event_age=$((SNAPSHOT_EPOCH - last_event_epoch))
    fi
  fi

  # Durable keyed open-decision set: the worker folded the WHOLE status stream
  # (fm-classify-lib.sh's status_open_decisions) so a later unrelated event can
  # never mask a still-open captain decision. The set is derived purely from the
  # keyed fold - never from report bodies or decision-like prose - and then
  # reconciled against the crew LIFECYCLE, which only clears a stale decision the
  # crew has provably moved past. Two lifecycle signals clear it, neither of which
  # reads any report content:
  #   - a live activity read that says working, so a crew that resumed past a
  #     gate is not still reported as parked. A run-step read clears every open
  #     decision. A busy pane read clears only an unkeyed one: a pane is busy
  #     for any short turn, such as a parked worker woken for seconds by its own
  #     background wait, and a keyed decision stays open until a resolved line
  #     with its key lands, so a busy pane never drops it; and
  #   - a TERMINAL done/failed state on a single-owner task (scout or ship), whose
  #     deliverable is its report or PR, so a COMPLETED scout surfaces only as a
  #     report POINTER, never as a reopened pending decision.
  # Secondmates are excluded from lifecycle clearing: they are persistent and
  # multiplex many concerns onto one stream, so activity on one concern must
  # never clear another concern's keyed decision. A parked/blocked state, an
  # unknown read from any source, or a non-authoritative status-log/none read on
  # a still-live task, keeps the fold's open decision surfacing.
  open_decisions_tsv=$(<"$SNAPSHOT_TASK_DIR/$id.open-decisions") || return 1
  if [ "$kind" != secondmate ] && [ -n "$open_decisions_tsv" ]; then
    case "$current_state:$current_source" in
      done:*|failed:*|working:run-step) open_decisions_tsv="" ;;
      working:pane)
        # The fold names an unkeyed decision "default" (_fm_decision_key), the
        # same name an explicit [key=default] gets; only the unkeyed one drops.
        status_decision_opened_keyed "$status_log" default \
          || open_decisions_tsv=$(printf '%s\n' "$open_decisions_tsv" \
            | awk -F '\t' '$1 != "default"') || open_decisions_tsv="" ;;
    esac
  fi
  # A decision the captain already answered on its captain call is not still
  # waiting on the captain, so it never surfaces as one (owner of the match:
  # status_open_decisions_tag_answered in fm-classify-lib.sh).
  if [ -n "$open_decisions_tsv" ]; then
    open_decisions_tsv=$(printf '%s\n' "$open_decisions_tsv" \
      | status_open_decisions_unanswered "$id" "$status_log")
  fi
  # A decision raised again under the same key keeps only its newest line in
  # the fold; the notes of its earlier lines ride along as .earlier so a
  # reader can recover what the current line only refers to (owner of the
  # walk: status_open_decision_history in fm-classify-lib.sh). The final jq
  # parses both sets.
  open_decisions_history=''
  if [ -n "$open_decisions_tsv" ]; then
    open_decisions_history=$(status_open_decision_history "$status_log" "$kind")
  fi

  endpoint_exists=null
  agent_alive=not_checked
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  while IFS= read -r observation_line || [ -n "$observation_line" ]; do
    case "$observation_line" in
      endpoint_exists=*) endpoint_exists=${observation_line#*=} ;;
      agent_alive=*) agent_alive=${observation_line#*=} ;;
    esac
  done < "$endpoint_file" || return 1
  [ -f "$report_path" ] && report_present=1 || report_present=0
  [ -e "$meta" ] && meta_present=true || meta_present=false
  [ -e "$report_path" ] && report_path_present=true || report_path_present=false
  worktree_present=false
  [ -z "$worktree" ] || [ ! -e "$worktree" ] || worktree_present=true
  home_present=false
  if [ -n "$home" ] && [ -n "$remote_host" ]; then
    home_present=null
  elif [ -n "$home" ] && [ -e "$home" ]; then
    home_present=true
  fi

  jq -n \
    --arg id "$id" \
    --arg kind "$kind" \
    --arg harness "$harness" \
    --arg mode "$mode" \
    --arg yolo "$yolo" \
    --arg branch "$branch" \
    --arg project "$project" \
    --arg worktree "$worktree" \
    --arg home "$home" \
    --arg projects "$projects" \
    --arg spawn_gen "$spawn_gen" \
    --arg backend "$backend" \
    --arg target "$target" \
    --arg remote_host "$remote_host" \
    --arg remote_root "$remote_root" \
    --arg pr "$pr" \
    --arg pr_source "$pr_source" \
    --arg pr_head "$(meta_value "$meta" pr_head)" \
    --arg agent_alive "$agent_alive" \
    --arg observed_at "$SNAPSHOT_NOW" \
    --arg last_event_raw "$last_event_raw" \
    --arg last_event_verb "$last_event_verb" \
    --arg last_event_note "$last_event_note" \
    --argjson last_event_age "$last_event_age" \
    --arg current_raw "$current_raw" \
    --arg current_state "$current_state" \
    --arg current_source "$current_source" \
    --arg current_detail "$current_detail" \
    --arg meta_contract_path "$original_meta" \
    --argjson meta_present "$meta_present" \
    --arg status_contract_path "$STATE/$id.status" \
    --argjson status_present "$(bool_json "$status_present")" \
    --arg report_contract_path "$DATA/$id/report.md" \
    --argjson report_path_present "$report_path_present" \
    --argjson worktree_present "$worktree_present" \
    --argjson home_present "$home_present" \
    --argjson endpoint_exists "$endpoint_exists" \
    --arg open_decisions_tsv "$open_decisions_tsv" \
    --arg open_decisions_history "$open_decisions_history" \
    --argjson report_present "$(bool_json "$report_present")" \
    '( [ $open_decisions_tsv | splits("\n") | select(length > 0)
         | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
         | select(. != null) ] ) as $open
    | ( [ $open_decisions_history | splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<note>.*)$")?) | select(. != null) ]
        | group_by(.key) | map({key: .[0].key, value: ([.[].note] | .[:-1])})
        | from_entries ) as $hist
    | ( $open | map(. as $d | ($hist[$d.key] // []) as $e
          | if ($e | length) > 0 then . + {earlier: $e} else . end) ) as $open_decisions
    | any($open_decisions[]; .verb == "needs-decision") as $pending_decision
    | any($open_decisions[]; .verb == "blocked") as $blocked_event
    | {state:$current_state,source:$current_source,detail:$current_detail,raw:$current_raw} as $current_state
    | {path:$meta_contract_path,present:$meta_present} as $meta_path
    | {path:$status_contract_path,present:$status_present,kind:"event_history",
       last_event:{state:$last_event_verb,note:$last_event_note,raw:$last_event_raw,age_seconds:$last_event_age}} as $status_log
    | {path:$report_contract_path,present:$report_path_present} as $report
    | {path:($worktree | if . == "" then null else . end),present:$worktree_present} as $worktree_path
    | {path:($home | if . == "" then null else . end),present:$home_present} as $home_path
    | {
      id:$id,
      kind:$kind,
      harness:($harness // ""),
      mode:($mode // ""),
      yolo:($yolo // ""),
      branch:($branch | if . == "" then null else . end),
      project:($project // ""),
      spawn_gen:($spawn_gen | if . == "" then null else . end),
      backend:$backend,
      remote:(if $remote_host == "" then null else {host:$remote_host,root:$remote_root} end),
      paths:{
        meta:$meta_path,
        status_log:$status_log,
        worktree:$worktree_path,
        home:$home_path,
        report:$report
      },
      secondmate_projects:($projects | if . == "" then [] else split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(. != "")) end),
      current_state:($current_state + {observed_at:$observed_at,freshness:"fresh"}),
      endpoint:{target:($target | if . == "" then null else . end),exists:$endpoint_exists,agent_alive:$agent_alive,
        status:(if $endpoint_exists == false then "absent"
                elif $agent_alive == "alive" or $agent_alive == "dead" then $agent_alive
                else "unknown" end),
        observed_at:$observed_at,freshness:"fresh"},
      pr:{url:($pr | if . == "" then null else . end),source:$pr_source,head:($pr_head | if . == "" then null else . end)},
      hints:{
        pending_decision:$pending_decision,
        blocked_event:$blocked_event,
        open_decisions:$open_decisions,
        scout_report_present:$report_present,
        last_event_text:$last_event_raw
      },
      actions:(
        if $kind == "secondmate" then
          {send:"bin/fm-send.sh fm-\($id) \u0027<request>\u0027",
           watch:"read status/doc return channel; do not routinely fm-peek a secondmate for answers",
           return_channel_note:"Secondmate answers come back through status/doc paths after a marked fm-send request."}
        else
          {watch:"bin/fm-peek.sh fm-\($id)",
           steer:"bin/fm-send.sh fm-\($id) \u0027<instruction>\u0027",
           return_channel_note:null}
        end)
    }'
}

task_json_lines() {
  local index=0
  local -a row_files=()
  [ "$SNAPSHOT_TASK_META_COUNT" -gt 0 ] || { jq -n '[]'; return; }
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    row_files[index]="$SNAPSHOT_TASK_DIR/$(basename "${SNAPSHOT_TASK_METAS[index]}" .meta).row"
    index=$((index + 1))
  done
  jq -s 'sort_by(.id)' "${row_files[@]}"
}

# Main-home current-inventory validity: same orphan / unstructured-current checks
# used by secondmate_home_summary_json, without inventing live task rows.
# Meta inventory remains the sole source of live workers; this object only
# discloses backlog↔task inconsistency for renderers (Bearings omitted/gates).
main_inventory_json() {  # <backlog-json-file> <tasks-json-file>
  jq -n \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" '
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]?
         | select(.state == "in_flight" and .structured and .requires_child_metadata) ]) as $owned_in_flight
    | ([ $owned_in_flight[]
         | select(.id as $id | [$tasks[].id] | index($id) | not)
         | .id ]) as $orphan_in_flight
    | (($unstructured_current | length) == 0
       and ($orphan_in_flight | length) == 0) as $valid
    | (if ($unstructured_current | length) > 0 then "unstructured current backlog row"
       elif ($orphan_in_flight | length) > 0 then "in-flight backlog item has no child metadata"
       else null end) as $reason
    | {
        valid:$valid,
        reason:$reason,
        orphan_in_flight:$orphan_in_flight,
        unstructured_current_count:($unstructured_current | length)
      }'
}

# Project one home's canonical structured inventory into the bounded shape a
# validated parent read needs.
# This mode never reads parent events or terminal text and never aggregates
# nested secondmates.
# The first epoch this home's published summary showed no_active_work, kept by
# bin/fm-home-summary-refresh.sh in state/.idle-since; `null` when absent.
home_idle_since_marker() {
  local v=
  [ -r "$STATE/.idle-since" ] && IFS= read -r v < "$STATE/.idle-since"
  case "$v" in ''|*[!0-9]*) printf 'null\n' ;; *) printf '%s\n' "$v" ;; esac
}

secondmate_home_summary_json() {  # <backlog-json-file> <tasks-json-file>
  jq -n \
    --arg generated "$SNAPSHOT_NOW" \
    --argjson generated_epoch "$SNAPSHOT_EPOCH" \
    --arg home "$FM_HOME" \
    --argjson child_n "$FM_SNAPSHOT_SECONDMATE_CHILDREN" \
    --argjson queued_n "$FM_SNAPSHOT_SECONDMATE_QUEUED" \
    --argjson decisions_n "$FM_SNAPSHOT_SECONDMATE_DECISIONS" \
    --argjson landed_n "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" \
    --argjson mandate_rest "$(fm_mandate_rest_json "$STATE" "$SNAPSHOT_EPOCH")" \
    --argjson idle_marker "$(home_idle_since_marker)" \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" "$FM_LANDED_JQ_DEFS"'
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | def trunc($n):
      tostring | gsub("\\s+"; " ")
      | if length > $n then .[:$n] + "…" else . end;
    def filed_epoch:
      (.since // null) as $filed
      | if ($filed | type) != "string" then null
        elif ($filed | test("T")) then try ($filed | fromdateiso8601) catch null
        else try (($filed + "T00:00:00Z") | fromdateiso8601) catch null end;
    def newest_filed_first:
      to_entries
      | sort_by((.value | filed_epoch) as $epoch
          | if $epoch == null then [1, 0, .key] else [0, -$epoch, .key] end)
      | map(.value);
    ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]? | select(.state == "in_flight" and .structured) ]) as $owned_in_flight
    | ([ $backlog.records[]?
         | select(.structured and
             (.hold_bucket != null or .state == "queued" or
              (.state == "in_flight" and .current_role == "held"
               and (.id as $id
                    | any($tasks[]; .id == $id and .current_state.state == "working") | not)))) ]) as $queued_all
    | ([ $queued_all[]
         | select(.captain_actionable == true)
         | {id,key:.id,verb:"captain-hold",summary:(.title | trunc(160)),
            reason:(.hold_reason | trunc(160)),
            title_full:.title,reason_full:.hold_reason,
             question:(.title + ": " + .hold_reason),
            hold_until:(.hold_until // null),
            hold_bucket:(.hold_bucket // null),
            hold_age_days:(.hold_age_days // null),
            hold_set:(.hold_set // null),
            hold_reconciled:(.hold_reconciled // null),
            origin:([(.body_lines // [])[]
                     | capture("^Captain hold origin:[[:space:]]*(?<v>[^[:space:]]+)")?
                     | .v][0] // null),
            choices:(.hold_choices // {options:[],links:[],free_text:false,no_link:false}),
            answers:(.hold_answers // []),notes:(.body_notes // []),
            report_path:(.report_path // null),source:"backlog"} ]) as $captain_holds_all
    | ([ $backlog.records[]? | select(landed_record)
         | {id:(.id | trunc(120)),title:(.title | trunc(120)),
            kind:((.kind // null) | if . == null then null else trunc(40) end),
            hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
            pr_url:((.pr_url // null) | if . == null then null else trunc(500) end),
            report_path:((.report_path // null) | if . == null then null else trunc(500) end),
            local_note:((.local_note // null) | if . == null then null else trunc(120) end),completion} ]
       | sort_by([(.completion.date // ""), .id]) | reverse) as $landed_all
    | ([ $tasks[] | select(.current_state.state == "unknown") ]) as $unknown_children
    | ([ $owned_in_flight[]
         | select(.requires_child_metadata)
         | select(.id as $id | [$tasks[].id] | index($id) | not) ]) as $orphan_in_flight
    | ([ $tasks[]
         | select(.kind != "secondmate")
         | select(.id as $id | [$owned_in_flight[].id] | index($id) | not)
         | {id,state:.current_state.state} ]) as $unowned_children
    | ([ $owned_in_flight[] as $work
         | $tasks[]
         | select(.kind != "secondmate")
         | select(.id == $work.id and (.current_state.state == "done" or .current_state.state == "failed"))
         | {id,state:.current_state.state} ]) as $terminal_in_flight
    | ([if $backlog.present != true then
          {kind:"missing_backlog",ids:[],reason:"missing structured backlog"}
        else empty end,
        if ($unstructured_current | length) > 0 then
          {kind:"unstructured_current",ids:[],reason:"unstructured current backlog row"}
        else empty end,
        if ($orphan_in_flight | length) > 0 then
          {kind:"orphan_in_flight",ids:($orphan_in_flight | map(.id)),
           reason:("in-flight backlog item has no child metadata: " + ($orphan_in_flight | map(.id) | join(", ")))}
        else empty end,
        if ($unowned_children | length) > 0 then
          {kind:"unowned_current",ids:($unowned_children | map(.id)),
           reason:("live child state has no in-flight backlog item: " +
                   ($unowned_children | map(.id + "=" + .state) | join(", ")))}
        else empty end,
        if ($terminal_in_flight | length) > 0 then
          {kind:"terminal_in_flight",ids:($terminal_in_flight | map(.id)),
           reason:("in-flight backlog item has terminal child state: " +
                   ($terminal_in_flight | map(.id + "=" + .state) | join(", ")))}
        else empty end]) as $strict_invalidities
    | ([ $owned_in_flight[] as $work
         | select($work.current_role != "program")
         | $tasks[]
         | select(.id == $work.id and .current_state.state == "working")
         | {id,kind,state:.current_state.state,
            repo:(($work.repo // .project // null) | if . == null then null else trunc(120) end),
            name:(($work.title // null) | if . == null then null else trunc(70) end),
            source:.current_state.source,
            doing:((.current_state.detail // "") | trunc(120))} ]) as $active_all
    | ([ $owned_in_flight[] as $work
         | select($work.current_role != "program")
         | $tasks[]
         | select(.id == $work.id)
         | {id,kind,state:.current_state.state,
            repo:(($work.repo // .project // null) | if . == null then null else trunc(120) end),
            name:(($work.title // null) | if . == null then null else trunc(70) end),
            source:.current_state.source,
            doing:((.current_state.detail // .current_state.state // "") | trunc(120)),
            pr_url:(.pr.url
                    // ([(.paths.status_log.last_event.raw // "")
                         | match("https://[^\\s)\"<>]+/(-/merge_requests|pulls?)/[0-9]+"; "g") | .string][0])
                    // null),
            last_event:((.paths.status_log.last_event // {})
                        | {state:(.state // null), note:((.note // null) | if . == null then null else trunc(200) end),
                           raw:((.raw // null) | if . == null then null else trunc(240) end)})} ]) as $in_flight_all
    | ($captain_holds_all
       + ([ $tasks[] as $t | ($t.hints.open_decisions // [])[]
            | {id:$t.id,key,verb,summary:(.summary | trunc(160)),reason:null,source:"status",
               question:(.summary | if . == null then null else tostring | gsub("\\s+"; " ") end)} ])) as $decisions_all
    | ([ $queued_all[]
         | select((.unresolved_blocker_ids | length) > 0 or (.hold_reason != null and .hold_kind != null))
         | {id:(.id | trunc(120)),title:(.title | trunc(90)),
            blocked_by:((.unresolved_blocker_ids | join(",")) | if . == "" then null else trunc(120) end),
            blocked_by_ids:(.blocked_by_ids | map(trunc(120))),
            unresolved_blocker_ids:(.unresolved_blocker_ids | map(trunc(120))),
            reason:((.hold_reason // .blocked_reason // "blocked") | trunc(120)),source:"backlog"} ]
       + [ $owned_in_flight[] as $work
           | $tasks[]
           | select(.id == $work.id and (.current_state.state == "parked" or .current_state.state == "paused" or .current_state.state == "blocked"))
           | select(($work.hold_reason != null and $work.hold_kind != null) | not)
           | {id,title:((.backlog.title // .id) | trunc(90)),blocked_by:null,
              blocked_by_ids:[],unresolved_blocker_ids:[],
              reason:((.current_state.detail // .current_state.state) | trunc(120)),source:"child-state"} ]) as $holds_all
    | ($backlog.present == true
       and ($unstructured_current | length) == 0
       and ($unknown_children | length) == 0
       and ($orphan_in_flight | length) == 0
       and ($unowned_children | length) == 0
       and ($terminal_in_flight | length) == 0) as $valid
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0].reason
       elif ($unknown_children | length) > 0 then
         "child current state unavailable: " + ($unknown_children | map(.id) | join(", "))
       else null end) as $reason
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0] | del(.reason)
       elif ($unknown_children | length) > 0 then {kind:"child_current_unavailable",ids:($unknown_children | map(.id))}
       else {kind:null,ids:[]} end) as $invalidity
    | (if ($valid | not)
          and (($unknown_children | length) > 0
               or (["orphan_in_flight","unowned_current","terminal_in_flight"]
                   | index($invalidity.kind) | not))
       then "unknown"
       elif any($decisions_all[]; .verb == "needs-decision" or .verb == "captain-hold") then "captain_decision"
       elif ($active_all | length) > 0 then "active_child_work"
       elif ($holds_all | length) > 0 then "externally_held"
       else "no_active_work" end) as $state
    | {
        schema:"fm-secondmate-home-summary.v1",
        hold_classifier_schema:"fm-captain-hold-buckets.v1",
        contributions:$contributions[0],
        generated:$generated,
        generated_epoch:$generated_epoch,
        home:$home,
        valid:$valid,
        reason:$reason,
        invalidity:$invalidity,
        state:$state,
        mandate_rest:$mandate_rest,
        idle_since:(if $state == "no_active_work" then ($idle_marker // $generated_epoch) else null end),
        active_children:$active_all[:$child_n],
        in_flight_children:$in_flight_all[:$child_n],
        decisions_open:$decisions_all[:$decisions_n],
        holds:$holds_all[:$queued_n],
        queued:([$queued_all[] | {id:(.id | trunc(120)),title:(.title | tostring | gsub("\\s+"; " ")),
          question:(if .hold_kind == "captain" then (.title + ": " + .hold_reason) else null end),
          blocked_by:((.blocked_by // null) | if . == null then null else trunc(120) end),
          blocked_by_ids:((.blocked_by_ids // []) | map(trunc(120))),
          unresolved_blocker_ids:((.unresolved_blocker_ids // []) | map(trunc(120))),
          blocked_reason:((.blocked_reason // null) | if . == null then null else tostring | gsub("\\s+"; " ") end),
          hold_reason:((.hold_reason // null) | if . == null then null else tostring | gsub("\\s+"; " ") end),
          hold_reason_full:(.hold_reason // null),title_full:.title,
          choices:(.hold_choices // {options:[],links:[],free_text:false,no_link:false}),
          answers:(.hold_answers // []),notes:(.body_notes // []),
          report_path:(.report_path // null),
          hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
          hold_until:((.hold_until // null) | if . == null then null else trunc(40) end),
          hold_bucket:(.hold_bucket // null),
          hold_age_days:(.hold_age_days // null),
          captain_actionable:(.captain_actionable // false),
          repo:((.repo // null) | if . == null then null else trunc(120) end),
          kind:((.kind // null) | if . == null then null else trunc(40) end),
          since:((.since // null) | if . == null then null else trunc(40) end)}]
          | ((map(select(.captain_actionable != true)) | newest_filed_first)
             + (map(select(.captain_actionable == true)) | newest_filed_first))
          | .[:$queued_n]),
        landed:(if $landed_n == 0 then $landed_all else $landed_all[:$landed_n] end),
        endpoints:([$tasks[] | {id,state:.current_state.state,source:.current_state.source,
          endpoint:(.endpoint + {target:((.endpoint.target // null) | if . == null then null else trunc(240) end)})}][:$child_n]),
        counts:{
          active_children:($active_all | length),
          in_flight_children:($in_flight_all | length),
          decisions_open:($decisions_all | length),
          holds:($holds_all | length),
          queued:($queued_all | length),
          landed:($landed_all | length),
          endpoints:($tasks | length)
        },
        omitted:[
          (if ($active_all | length) > $child_n then {surface:"active_children",count:(($active_all | length) - $child_n)} else empty end),
          (if ($in_flight_all | length) > $child_n then {surface:"in_flight_children",count:(($in_flight_all | length) - $child_n)} else empty end),
          (if ($decisions_all | length) > $decisions_n then {surface:"decisions_open",count:(($decisions_all | length) - $decisions_n)} else empty end),
          (if ($queued_all | length) > $queued_n then {surface:"queued",count:(($queued_all | length) - $queued_n)} else empty end),
          (if ($tasks | length) > $child_n then {surface:"endpoints",count:(($tasks | length) - $child_n)} else empty end),
          (if $landed_n > 0 and ($landed_all | length) > $landed_n then {surface:"landed",count:(($landed_all | length) - $landed_n)} else empty end)
        ]
      }'
}

# Current registered-secondmate aggregation.
# The validated home summary is canonical.
# Parent status and bounded terminal capture remain untrusted supplemental evidence
# with explicit provenance, and can only produce a contradiction or unknown fallback.
FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=${FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME:-10}
case "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" in ''|*[!0-9]*) FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=10 ;; esac

# GNU stat treats -f as a filesystem-report command, so a BSD-first fallback can
# pollute arithmetic input before failing. Select the platform syntax once.
if [ "$(uname 2>/dev/null || true)" = Darwin ]; then
  SNAPSHOT_STAT_STYLE=bsd
  file_mtime_epoch() { /usr/bin/stat -f '%m' "$1" 2>/dev/null || true; }
  file_mode_octal() { /usr/bin/stat -f '%Lp' "$1" 2>/dev/null || true; }
else
  SNAPSHOT_STAT_STYLE=gnu
  file_mtime_epoch() { stat -c '%Y' "$1" 2>/dev/null || true; }
  file_mode_octal() { stat -c '%a' "$1" 2>/dev/null || true; }
fi

registry_secondmates_json() {
  local reg="$DATA/secondmates.md" out rc reason mode script parse_filter output_filter
  if [ ! -f "$reg" ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      '{present:false,available:true,complete:true,reason:null,provenance:"registered-table",path:$path,freshness:{status:"fresh",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  mode=$(file_mode_octal "$reg")
  if [ -z "$mode" ] || [ $((8#$mode & 0444)) -eq 0 ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      --arg reason "registered secondmate table is unreadable" \
      '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    f=$1
    max_lines=$2
    max_bytes=$3
    max_records=$4
    path=$5
    observed=$6
    parse_filter=$7
    output_filter=$8
    content=$(LC_ALL=C head -c "$((max_bytes + 1))" "$f" || exit 3; printf "\036") || exit 3
    content=${content%$'\036'}
    bytes=$(printf "%s" "$content" | LC_ALL=C wc -c | tr -d " ")
    byte_truncated=false
    if [ "$bytes" -gt "$max_bytes" ]; then
      byte_truncated=true
      content=$(printf "%s" "$content" | LC_ALL=C head -c "$max_bytes")
      complete=${content%$'\n'*}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines=0
    fi
    line_truncated=false
    if [ "$lines" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C head -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | jq -Rn "$parse_filter") || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    records_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then records_truncated=true; fi
    printf "%s" "$records" | jq \
      --arg path "$path" --arg observed "$observed" \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson records_truncated "$records_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" "$output_filter"
BASH
  )
  parse_filter=$(cat <<'JQ'
      [ inputs
        | select(startswith("- "))
        | (capture("^- (?<id>[^[:space:]]+)")?) as $id
        | select($id != null)
        | ([capture("^.*\\(host:[[:space:]]*(?<host>[^;)]*);[[:space:]]*root:[[:space:]]*(?<root>[^;)]*);[[:space:]]*home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*(?:;[[:space:]]*posture:[[:space:]]*(?<posture>[^;)]*))?;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $remote
        | ([capture("^.*\\(home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*(?:;[[:space:]]*posture:[[:space:]]*(?<posture>[^;)]*))?;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $local
        | ($local // $remote) as $route
        | (($local == null) and ($remote != null)) as $is_remote
        | {id:$id.id,home:($route.home // null),host:(if $is_remote then $remote.host else null end),root:(if $is_remote then $remote.root else null end),
           remote:$is_remote,registered:true,
           posture:(($route.posture // "") | gsub("[[:space:]]+"; " ") | sub("^ "; "") | sub(" $"; "")
                    | if . == "" then "routed" else . end),
           registry_error:(if $route == null or ($route.home | length) == 0 then "registry entry has no home" else null end)} ]
      | group_by(.id)
      | map(if length > 1 then .[0] + {registry_error:"duplicate secondmate id in registry"} else .[0] end)
JQ
  )
  output_filter=$(cat <<'JQ'
      {present:true,available:true,reason:null,provenance:"registered-table",path:$path,
       freshness:{status:"fresh",observed_at:$observed},
       records:(if length > $max_records then .[:$max_records] else . end),
       input_truncated:($byte_truncated or $line_truncated),records_truncated:$records_truncated,
       complete:(($byte_truncated or $line_truncated or $records_truncated) | not),
       reasons:[
         (if $byte_truncated then "byte_limit" else empty end),
         (if $line_truncated then "line_limit" else empty end),
         (if $records_truncated then "record_limit" else empty end)
       ],lines_in_window:$lines_in_window,records_in_window:$records_in_window}
JQ
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_REGISTRY_TIMEOUT" bash -c "$script" \
    fm-secondmate-registry "$reg" "$FM_SNAPSHOT_REGISTRY_LINES" \
    "$FM_SNAPSHOT_REGISTRY_BYTES" "$FM_SNAPSHOT_REGISTRY_RECORDS" "$reg" "$SNAPSHOT_NOW" \
    "$parse_filter" "$output_filter" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    .available == true and (.records | type) == "array"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="registered secondmate table read timed out" \
    || reason="registered secondmate table is unreadable"
  jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
    '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

# The remote ledger collector is the one cross-home read path used by the
# default snapshot. It writes every remote result to a private file, launches
# all sampled homes together, and places the whole collector process group under
# fm-timeout-lib's single fleet-wide deadline. A timed-out child therefore cannot
# survive the snapshot and convoy a later read.
SNAPSHOT_COLLECT_DIR=
SNAPSHOT_SUMMARY_FILTER=
SNAPSHOT_CACHE_AVAILABLE=0
SNAPSHOT_COLLECTION_TIMED_OUT=0

summary_file_read() {  # <file> <expected-home> <output-file>
  local file=$1 home=$2 output=$3 captured bytes rc
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  captured=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.selected-summary.XXXXXX") || return 1
  if ! LC_ALL=C head -c "$((FM_SNAPSHOT_SECONDMATE_MAX_BYTES + 1))" "$file" > "$captured"; then
    rm -f -- "$captured"
    return 1
  fi
  bytes=$(LC_ALL=C wc -c < "$captured" | tr -d ' ')
  case "$bytes" in
    ''|*[!0-9]*) rm -f -- "$captured"; return 1 ;;
  esac
  if [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ] \
    || ! jq -e -s --arg home "$home" -f "$SNAPSHOT_SUMMARY_FILTER" "$captured" >/dev/null 2>&1; then
    rm -f -- "$captured"
    return 1
  fi
  jq -c -s '.[0]' "$captured" > "$output"
  rc=$?
  rm -f -- "$captured"
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$output"
    return "$rc"
  fi
  return 0
}


# A local secondmate whose code root predates the hold choices publishes captain
# holds without choices, question, or the uncut reason, so its board card would
# show no options and a cut-short question. Fill only those absent fields from the
# home's own backlog row, read-only and within the summary byte bound, into the
# private selected copy; rows the summary already carries stay as published.
summary_backfill_local_holds() {  # <summary-file> <home>
  local summary=$1 backlog="$2/data/backlog.md" records filled
  [ -f "$backlog" ] && [ ! -L "$backlog" ] && [ -r "$backlog" ] || return 0
  jq -e 'any((.decisions_open // [])[], (.queued // [])[];
           (.verb == "captain-hold" or .hold_kind == "captain") and (has("choices") | not))' \
    "$summary" >/dev/null 2>&1 || return 0
  summary_file_oversized "$backlog" && return 0
  records=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.backfill-records.XXXXXX") || return 0
  filled=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.backfill-summary.XXXXXX") || { rm -f -- "$records"; return 0; }
  if backlog_json "$backlog" > "$records" 2>/dev/null \
    && jq -c --slurpfile b "$records" '
      ([$b[0].records[]? | select(.structured and .hold_kind == "captain" and .id != null)
        | {key:.id,value:.}] | from_entries) as $rows
      | def empty_choices: {options:[],links:[],free_text:false,no_link:false};
        def question($r): if $r.hold_reason == null then null else $r.title + ": " + $r.hold_reason end;
        def common($r):
          (if has("choices") then . else .choices = ($r.hold_choices // empty_choices) end)
          | (if has("question") then . else .question = question($r) end)
          | (if has("title_full") then . else .title_full = $r.title end)
          | (if has("answers") then . else .answers = ($r.hold_answers // []) end)
          | (if has("notes") then . else .notes = ($r.body_notes // []) end)
          | (if has("report_path") then . else .report_path = ($r.report_path // null) end);
      .decisions_open |= (if type == "array" then map(
          if .verb == "captain-hold" and (has("choices") | not) and $rows[.id] != null
          then $rows[.id] as $r | common($r)
            | (if has("reason_full") then . else .reason_full = $r.hold_reason end)
            | (if has("hold_set") then . else .hold_set = ($r.hold_set // null) end)
            | (if has("origin") then . else .origin = ([($r.body_lines // [])[]
                | capture("^Captain hold origin:[[:space:]]*(?<v>[^[:space:]]+)")? | .v][0] // null) end)
          else . end) else . end)
      | .queued |= (if type == "array" then map(
          if .hold_kind == "captain" and (has("choices") | not) and $rows[.id] != null
          then $rows[.id] as $r | common($r)
            | (if has("hold_reason_full") then . else .hold_reason_full = $r.hold_reason end)
          else . end) else . end)
    ' "$summary" > "$filled" 2>/dev/null && [ -s "$filled" ]; then
    mv -f -- "$filled" "$summary" || rm -f -- "$filled"
  else
    rm -f -- "$filled"
  fi
  rm -f -- "$records"
  return 0
}

# A local secondmate publishes its summary on its own cadence, so a decision its
# child task raised can still be listed after the mate resolved its key. Each
# status-raised decisions_open row is re-checked against the child's own status
# log in that home with the same status_open_decisions fold the parent status
# log uses, and a row whose key that fold no longer holds open is dropped from
# the private selected copy (counts.decisions_open follows). A row whose child
# has no live state/<id>.meta in a readable home has closed since the summary was
# published (teardown removes the record and may archive the log), so it holds
# nothing open and is dropped too. A row of a live child whose log is missing or
# unreadable stays as published; nothing is ever added.
summary_drop_resolved_local_decisions() {  # <summary-file> <home>
  local summary=$1 home=$2 ids id log open_json='{}' keys filled
  ids=$(jq -r '[(.decisions_open // [])[] | select(.source == "status") | .id | strings]
               | unique[]' "$summary" 2>/dev/null) || return 0
  [ -n "$ids" ] || return 0
  while IFS= read -r id; do
    case "$id" in ''|.*|*/*) continue ;; esac
    if [ -d "$home/state" ] && [ ! -f "$home/state/$id.meta" ] && [ ! -L "$home/state/$id.meta" ]; then
      open_json=$(jq -c --arg id "$id" '. + {($id): []}' <<<"$open_json") || return 0
      continue
    fi
    log="$home/state/$id.status"
    [ -f "$log" ] && [ ! -L "$log" ] && [ -r "$log" ] || continue
    summary_file_oversized "$log" && continue
    keys=$(status_open_decisions "$log" | cut -f1 | jq -R . | jq -s -c .) || continue
    open_json=$(jq -c --arg id "$id" --argjson keys "$keys" '. + {($id): $keys}' <<<"$open_json") || return 0
  done <<<"$ids"
  filled=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.resolved-summary.XXXXXX") || return 0
  if jq -c --argjson open "$open_json" '
      (.decisions_open | length) as $before
      | .decisions_open |= map(select(.source != "status" or $open[.id] == null
                                      or ((.key // "default") as $k | $open[.id] | index($k)) != null))
      | ($before - (.decisions_open | length)) as $dropped
      | if $dropped > 0 and (.counts.decisions_open | type) == "number"
        then .counts.decisions_open -= $dropped else . end
    ' "$summary" > "$filled" 2>/dev/null && [ -s "$filled" ]; then
    mv -f -- "$filled" "$summary" || rm -f -- "$filled"
  else
    rm -f -- "$filled"
  fi
  return 0
}

summary_file_oversized() {  # <file>
  local bytes
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$1" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ]
}

snapshot_cache_prepare() {
  local mode
  SNAPSHOT_CACHE_AVAILABLE=0
  if [ -e "$FM_SNAPSHOT_CACHE_DIR" ] || [ -L "$FM_SNAPSHOT_CACHE_DIR" ]; then
    [ -d "$FM_SNAPSHOT_CACHE_DIR" ] && [ ! -L "$FM_SNAPSHOT_CACHE_DIR" ] || return 1
    mode=$(file_mode_octal "$FM_SNAPSHOT_CACHE_DIR")
    case "$mode" in ''|*[!0-7]*) return 1 ;; esac
    [ $((8#$mode & 077)) -eq 0 ] || return 1
  else
    [ -d "$(dirname "$FM_SNAPSHOT_CACHE_DIR")" ] || return 1
    (umask 077; mkdir "$FM_SNAPSHOT_CACHE_DIR") 2>/dev/null || return 1
  fi
  SNAPSHOT_CACHE_AVAILABLE=1
}

snapshot_route_cache_path() {  # <id> <host> <home>
  local id=$1 host=$2 home=$3 key
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if command -v shasum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | shasum -a 256 | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | sha256sum | awk '{print $1}') || return 1
  else
    return 1
  fi
  case "$key" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  [ "${#key}" -eq 64 ] || return 1
  printf '%s/%s.json\n' "$FM_SNAPSHOT_CACHE_DIR" "$key"
}

snapshot_cache_store() {  # <summary-json-file> <destination>
  local summary_file=$1 destination=$2 tmp
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$destination" in "$FM_SNAPSHOT_CACHE_DIR"/*) ;; *) return 1 ;; esac
  [ ! -L "$destination" ] || return 1
  tmp=$(umask 077; mktemp "$FM_SNAPSHOT_CACHE_DIR/.summary.XXXXXX") || return 1
  if cp -- "$summary_file" "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$destination"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

prepare_remote_summary_collection() {  # <sampled-row-json-lines>
  local rows=$1 manifest collector row id home host cache_path remote_rows rc slot=0
  SNAPSHOT_COLLECT_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-ledgers.XXXXXX") || return 1
  SNAPSHOT_SUMMARY_FILTER="$SNAPSHOT_COLLECT_DIR/summary-filter.jq"
  cat > "$SNAPSHOT_SUMMARY_FILTER" <<'JQ'
length == 1 and (.[0] |
  .schema == "fm-secondmate-home-summary.v1"
  and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
  and .home == $home
  and (.generated | type) == "string"
  and (.generated_epoch | type) == "number" and .generated_epoch >= 0 and (.generated_epoch | floor) == .generated_epoch
  and (.valid | type) == "boolean" and (.state | type) == "string"
  and (.invalidity | type) == "object" and (.invalidity.ids | type) == "array"
  and (.active_children | type) == "array" and (.decisions_open | type) == "array"
  and (.holds | type) == "array" and (.queued | type) == "array"
  and (.landed | type) == "array" and (.endpoints | type) == "array"
  and (.counts | type) == "object" and (.omitted | type) == "array"
)
JQ
  snapshot_cache_prepare || true
  manifest="$SNAPSHOT_COLLECT_DIR/manifest.jsonl"
  : > "$manifest"
  remote_rows=$(printf '%s\n' "$rows" | jq -c '
    select(.registered == true and .remote == true and (.registry_error // "") == "")
    | select((.id | type) == "string" and (.id | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")))
    | select((.host | type) == "string" and (.host | length) > 0 and (.host | test("[[:cntrl:]]") | not))
    | select((.home | type) == "string" and (.home | startswith("/")) and (.home | test("[[:cntrl:]]") | not))') || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home')
    host=$(printf '%s' "$row" | jq -r '.host')
    cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
    slot=$((slot + 1))
    jq -cn --arg id "$id" --arg home "$home" --arg cache "$cache_path" --argjson slot "$slot" \
      '{id:$id,home:$home,cache:$cache,slot:$slot}' >> "$manifest" || return 1
  done <<EOF
$remote_rows
EOF
  [ -s "$manifest" ] || return 0

  collector="$SNAPSHOT_COLLECT_DIR/collect.sh"
  cat > "$collector" <<'BASH'
#!/usr/bin/env bash
set -u
script_dir=$1
manifest=$2
out_dir=$3
filter=$4
max_bytes=$5

valid_summary() {  # <file> <home>
  local file=$1 home=$2 bytes
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$file" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 1
  jq -e -s --arg home "$home" -f "$filter" "$file" >/dev/null 2>&1
}

bounded_collect() {  # <output> <error> <command...>
  local output=$1 error=$2 producer_rc bytes
  shift 2
  "$@" 2> "$error" | LC_ALL=C head -c "$((max_bytes + 1))" > "$output"
  producer_rc=${PIPESTATUS[0]}
  bytes=$(LC_ALL=C wc -c < "$output" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 75
  return "$producer_rc"
}

collect_one() {  # <manifest-row>
  local row=$1 id home cache slot fetch status
  id=$(printf '%s' "$row" | jq -r '.id') || return
  home=$(printf '%s' "$row" | jq -r '.home') || return
  cache=$(printf '%s' "$row" | jq -r '.cache') || return
  slot=$(printf '%s' "$row" | jq -r '.slot') || return
  fetch="$out_dir/$slot.fetch"
  status="$out_dir/$slot.status"
  if bounded_collect "$fetch" "$out_dir/$slot.fetch.err" \
      "$script_dir/fm-on.sh" "$id" fm-remote-file.sh get state/home-summary.json "$max_bytes" \
      && valid_summary "$fetch" "$home"; then
    printf 'fresh\n' > "$status"
    return
  fi
  if [ -n "$cache" ] && valid_summary "$cache" "$home"; then
    printf 'cached\n' > "$status"
    return
  fi
  printf 'failed\n' > "$status"
}

while IFS= read -r row; do
  [ -n "$row" ] || continue
  collect_one "$row" &
done < "$manifest"
wait
BASH
  chmod 700 "$collector"
  SNAPSHOT_COLLECTION_TIMED_OUT=0
  if fm_run_timed "$FM_SNAPSHOT_BUDGET" bash "$collector" \
      "$SCRIPT_DIR" "$manifest" "$SNAPSHOT_COLLECT_DIR" "$SNAPSHOT_SUMMARY_FILTER" \
      "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"; then
    :
  else
    rc=$?
    [ "$rc" -eq 124 ] && SNAPSHOT_COLLECTION_TIMED_OUT=1
  fi
  return 0
}

snapshot_summary_age() {  # <summary-json-file>
  local generated age
  generated=$(jq -r '.generated_epoch' "$1" 2>/dev/null || true)
  case "$generated" in ''|*[!0-9]*) printf 'null\n'; return ;; esac
  age=$((SNAPSHOT_EPOCH - generated))
  [ "$age" -lt 0 ] && age=0
  printf '%s\n' "$age"
}

snapshot_collection_cleanup() {
  [ -z "$SNAPSHOT_COLLECT_DIR" ] || rm -rf -- "$SNAPSHOT_COLLECT_DIR"
  SNAPSHOT_COLLECT_DIR=
  SNAPSHOT_SUMMARY_FILTER=
}
snapshot_cleanup() {
  snapshot_task_cleanup
  snapshot_collection_cleanup
  cleanup_json_files
}
trap snapshot_cleanup EXIT

bounded_parent_activities_json() {  # <status-file>
  local f=$1 out rc reason script
  if [ ! -f "$f" ]; then
    jq -n '{records:[],available:true,input_truncated:false,retained_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    classify=$1
    f=$2
    max_lines=$3
    max_bytes=$4
    max_records=$5
    stat_style=$6
    . "$classify"
    if [ "$stat_style" = bsd ]; then
      size=$(/usr/bin/stat -f "%z" "$f" 2>/dev/null) || exit 3
    else
      size=$(stat -c "%s" "$f" 2>/dev/null) || exit 3
    fi
    content=$(LC_ALL=C tail -c "$max_bytes" "$f") || exit 3
    byte_truncated=false
    if [ "$size" -gt "$max_bytes" ]; then
      byte_truncated=true
      complete=${content#*$'\n'}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines_in_chunk=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines_in_chunk=0
    fi
    line_truncated=false
    if [ "$lines_in_chunk" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C tail -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | status_open_activities - \
      | jq -R -s '[splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null)]') || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    retained_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then retained_truncated=true; fi
    printf "%s" "$records" | jq \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson retained_truncated "$retained_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" '
        {records:(if length > $max_records then .[-$max_records:] else . end),
         available:true,
         input_truncated:($byte_truncated or $line_truncated),
         retained_truncated:$retained_truncated,
         reasons:[
           (if $byte_truncated then "byte_limit" else empty end),
           (if $line_truncated then "line_limit" else empty end),
           (if $retained_truncated then "activity_limit" else empty end)
         ],
         lines_in_window:$lines_in_window,
         records_in_window:$records_in_window}'
BASH
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT" bash -c "$script" \
    fm-parent-activities "$SCRIPT_DIR/fm-classify-lib.sh" "$f" \
    "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES" "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES" \
    "$FM_SNAPSHOT_PARENT_ACTIVITIES" "$SNAPSHOT_STAT_STYLE" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    (.records | type) == "array" and (.available | type) == "boolean"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="timeout" || reason="read_failed"
  jq -n --arg reason "$reason" \
    '{records:[],available:false,input_truncated:false,retained_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

terminal_evidence_json() {  # <parent-task-json> <event-note> <evidence-contradicts>
  local task=$1 note=$2 evidence_contradicts=$3 backend target exists expected out rc clean bytes lines seen=false contradiction=false reason='' remote_host id captured_meta
  backend=$(printf '%s' "$task" | jq -r '.backend // ""')
  target=$(printf '%s' "$task" | jq -r '.endpoint.target // ""')
  exists=$(printf '%s' "$task" | jq -r '.endpoint.exists // "unknown"')
  remote_host=$(printf '%s' "$task" | jq -r '.remote.host // ""')
  id=$(printf '%s' "$task" | jq -r '.id // ""')
  if [ -n "$remote_host" ]; then
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "remote terminal evidence is not collected by the primary" \
      '{provenance:"remote-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  expected="fm-$id"
  if [ -z "$target" ] || [ "$exists" = false ]; then
    [ "$exists" = false ] && reason="recorded endpoint is absent" || reason="no recorded endpoint"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
  if [ ! -f "$captured_meta" ] || ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  # shellcheck disable=SC2016 # Positional parameters expand inside the child bash, not here.
  out=$(fm_run_timed "$FM_SNAPSHOT_TERMINAL_TIMEOUT" bash -c \
    '. "$1"; fm_backend_capture "$2" "$3" "$4" "$5" | LC_ALL=C head -c "$6"; rc=${PIPESTATUS[0]}; [ "$rc" -eq 141 ] && rc=0; exit "$rc"' \
    fm-terminal-capture "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$FM_SNAPSHOT_TERMINAL_LINES" "$expected" "$FM_SNAPSHOT_TERMINAL_BYTES" 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && reason="terminal capture timed out" || reason="terminal capture unavailable"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  if ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  clean=$(printf '%s' "$out" | tail -n "$FM_SNAPSHOT_TERMINAL_LINES" | LC_ALL=C head -c "$FM_SNAPSHOT_TERMINAL_BYTES")
  if command -v perl >/dev/null 2>&1; then
    clean=$(printf '%s' "$clean" | perl -pe 's/\e\[[0-?]*[ -\/]*[@-~]//g; s/[^\x09\x0A\x0D\x20-\x7E]//g')
  else
    clean=$(printf '%s' "$clean" | LC_ALL=C tr -cd '\11\12\15\40-\176')
  fi
  bytes=$(printf '%s' "$clean" | LC_ALL=C wc -c | tr -d ' ')
  if [ -n "$clean" ]; then
    lines=$(printf '%s\n' "$clean" | wc -l | tr -d ' ')
  else
    lines=0
  fi
  if [ -n "$note" ]; then
    case "$clean" in *"$note"*) seen=true ;; esac
  fi
  if [ "$seen" = true ] && [ "$evidence_contradicts" = true ]; then contradiction=true; fi
  jq -n \
    --arg observed "$SNAPSHOT_NOW" \
    --argjson lines "$lines" \
    --argjson bytes "$bytes" \
    --argjson seen "$seen" \
    --argjson contradiction "$contradiction" \
    '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:true,observed_at:$observed,freshness:"fresh",reason:null,lines:$lines,bytes:$bytes,event_note_seen:$seen,contradiction:$contradiction}'
}

parent_evidence_reconciliation_json() {  # <summary-json-file> <activities-json> <decisions-json>
  jq -n --slurpfile summary "$1" --argjson activities "$2" --argjson decisions "$3" '
    ($summary[0]) as $summary
    |
    def keyed: . != null and . != "" and . != "default";
    def result($e; $matches; $complete; $surface):
      $e + {
        verdict:(if ($e.key | keyed | not) then "inconclusive"
                 elif ($matches | length) > 0 then "corroborates"
                 elif $complete then "contradicts"
                 else "inconclusive" end),
        compared_to:$surface,
        matched:(if ($e.key | keyed) then ($matches[0] // null) else null end)
      };
    ([ $activities[] as $e
       | if $e.verb == "working" then
           ([ $summary.active_children[]
              | select(if ($e.key | keyed) then .id == $e.key else true end)
              | {surface:"active_children",id,key:null,verb:"working"}]) as $matches
           | result($e; $matches;
               $summary.counts.active_children == ($summary.active_children | length);
               "active_children")
         elif $e.verb == "paused" then
           ([ $summary.holds[]
              | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
              | {surface:"holds",id,key:(.blocked_by // null),verb:"paused"}]) as $matches
           | result($e; $matches;
               $summary.counts.holds == ($summary.holds | length);
               "holds")
         else
           $e + {verdict:"inconclusive",compared_to:null,matched:null}
         end ]) as $activity_results
    | ([ $decisions[] as $e
         | if $e.verb == "needs-decision" then
             ([ $summary.decisions_open[]
                | select(.verb == "needs-decision")
                | select(if ($e.key | keyed) then .key == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]) as $matches
             | result($e; $matches;
                 $summary.counts.decisions_open == ($summary.decisions_open | length);
                 "decisions_open")
           elif $e.verb == "blocked" then
             ([ $summary.decisions_open[]
                | select(.verb == "blocked")
                | select(if ($e.key | keyed) then .key == $e.key or .id == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]
              + [ $summary.holds[]
                  | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
                  | {surface:"holds",id,key:(.blocked_by // null),verb:"blocked"}]) as $matches
             | result($e; $matches;
                 ($summary.counts.decisions_open == ($summary.decisions_open | length)
                  and $summary.counts.holds == ($summary.holds | length));
                 "decisions_open_or_holds")
           else
             $e + {verdict:"inconclusive",compared_to:null,matched:null}
           end ]) as $decision_results
    | {provenance:"parent-status-keyed-fold",trust:"untrusted-supplement",
       activities:$activity_results,decisions:$decision_results,
       contradiction:any(($activity_results + $decision_results)[]; .verdict == "contradicts"),
       inconclusive:any(($activity_results + $decision_results)[]; .verdict == "inconclusive")}'
}

secondmate_current_json() {  # <parent-tasks-json-file> <output-file>
  local tasks_file=$1 output_file=$2 registry_file union_file records_file rows total_registered total shown truncated
  local row id home host remote registered registry_error task sampled_spawn_gen status_file status_observation_file event_raw event_note event_age observed_epoch observed_age
  local activity_scan activities decisions reconciliation provenance freshness reason summary_file summary_sampled summary_valid summary_invalidity state terminal terminal_contradiction contradiction
  local summary_source summary_age summary_observed summary_freshness cache_path collection_status collection_slot summary_index=0
  local cache_eligible cache_home read_failure
  local seen_homes=''
  registry_file="$JSON_TRANSPORT_DIR/secondmate-registry.json"
  union_file="$JSON_TRANSPORT_DIR/secondmate-union.json"
  records_file="$JSON_TRANSPORT_DIR/secondmate-records.jsonl"
  registry_secondmates_json > "$registry_file" || return 1
  jq -n --slurpfile registry "$registry_file" --slurpfile tasks "$tasks_file" '
    ($registry[0]) as $registry
    |
    ($tasks[0]) as $tasks
    |
    ($registry.records // []) as $registered
    | (($registered | map(.id)) // []) as $registered_ids
    | ([ $registered[] as $r
         | $r + {parent_task:([$tasks[] | select(.id == $r.id)][0] // null)} ]
       + [ $tasks[] | select(.kind == "secondmate") as $t
           | select(($registered_ids | index($t.id)) == null)
           | {id:$t.id,home:($t.paths.home.path // null),
              registered:(if $registry.complete == true then false else null end),
              registry_error:(if $registry.complete == true
                              then "secondmate metadata is not registered"
                              else "secondmate registration is unknown because the registry read is incomplete or unavailable" end),
              parent_task:$t} ])
    | sort_by(.id)
    | {registry:$registry,records:.}' > "$union_file" || return 1
  total_registered=$(jq '[.records[] | select(.registered)] | length' "$union_file")
  total=$(jq '.records | length' "$union_file")
  rows=$(jq -c --argjson cap "$FM_SNAPSHOT_SECONDMATES" '(if $cap == 0 then .records else .records[:$cap] end)[]' "$union_file")
  shown=$(printf '%s\n' "$rows" | grep -c . || true)
  truncated=$((total - shown))
  : > "$records_file"
  if [ -n "$rows" ]; then
    prepare_remote_summary_collection "$rows" || return 1
  fi

  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home // ""')
    host=$(printf '%s' "$row" | jq -r '.host // ""')
    remote=$(printf '%s' "$row" | jq -r '.remote // false')
    registered=$(printf '%s' "$row" | jq -r '.registered')
    registry_error=$(printf '%s' "$row" | jq -r '.registry_error // ""')
    task=$(printf '%s' "$row" | jq -c '.parent_task // {}')
    sampled_spawn_gen=$(printf '%s' "$task" | jq -r '.spawn_gen // ""')
    status_file=$(printf '%s' "$task" | jq -r '.paths.status_log.path // ""')
    status_observation_file=
    if [ -n "$status_file" ]; then status_observation_file="$SNAPSHOT_TASK_DIR/$id.status"; fi
    event_raw=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.raw // ""')
    event_note=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.note // ""')
    activity_scan=$(bounded_parent_activities_json "$status_observation_file")
    activities=$(printf '%s' "$activity_scan" | jq -c '.records')
    decisions=$(printf '%s' "$task" | jq -c '.hints.open_decisions // []')
    event_age=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.age_seconds // "null"')
    observed_epoch=$(file_mtime_epoch "$status_observation_file")
    observed_age=null
    if [ -n "$observed_epoch" ]; then
      observed_age=$((SNAPSHOT_EPOCH - observed_epoch))
      [ "$observed_age" -lt 0 ] && observed_age=0
    fi

    reason=$registry_error
    summary_index=$((summary_index + 1))
    summary_file="$SNAPSHOT_COLLECT_DIR/selected-summary-$summary_index.json"
    printf '{}\n' > "$summary_file" || return 1
    summary_sampled=false
    summary_valid=false
    if [ -z "$reason" ] && [ -z "$home" ]; then reason="no recorded secondmate home"; fi
    if [ -z "$reason" ]; then
      case "$home" in
        /*) : ;;
        *) reason="invalid home: registered path is not absolute" ;;
      esac
    fi
    # The last-good route cache is keyed by the registered route, so a home that
    # later fails validation or disappears still finds its own last rows.
    cache_path=
    cache_eligible=false
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
      else
        cache_path=$(snapshot_route_cache_path "$id" "" "$home" 2>/dev/null || true)
      fi
      [ -z "$cache_path" ] || cache_eligible=true
    fi
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        [ -n "$host" ] || { reason="invalid remote route: missing SSH host"; cache_eligible=false; }
        case " $seen_homes " in
          *" $host:$home "*) reason="invalid home: duplicate resolved remote route"; cache_eligible=false ;;
          *) seen_homes="$seen_homes $host:$home" ;;
        esac
      elif ! validate_secondmate_home "$id" "$home" 2>/dev/null; then
        reason="invalid home: $VALIDATION_ERROR"
      else
        home=$VALIDATED_HOME
        case " $seen_homes " in
          *" local:$home "*) reason="invalid home: duplicate resolved home route"; cache_eligible=false ;;
          *) seen_homes="$seen_homes local:$home" ;;
        esac
      fi
    fi
    summary_source=
    summary_age=0
    summary_observed=$SNAPSHOT_NOW
    summary_freshness=fresh
    read_failure=
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        collection_slot=$(jq -r --arg id "$id" 'select(.id == $id) | .slot' "$SNAPSHOT_COLLECT_DIR/manifest.jsonl" 2>/dev/null | head -1)
        collection_status=$(cat "$SNAPSHOT_COLLECT_DIR/$collection_slot.status" 2>/dev/null || true)
        if summary_file_read "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch" "$home" "$summary_file"; then
          summary_source='remote-ledger'
        elif summary_file_oversized "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch"; then
          reason="structured home ledger exceeded byte limit"
        elif [ "$SNAPSHOT_COLLECTION_TIMED_OUT" -eq 1 ] && [ -z "$collection_status" ]; then
          reason="structured home ledger collection timed out"
        else
          reason="structured home ledger is missing, unreadable, or invalid"
        fi
      elif summary_file_read "$home/state/home-summary.json" "$home" "$summary_file"; then
        summary_source='local-ledger'
      elif summary_file_oversized "$home/state/home-summary.json"; then
        reason="structured home ledger exceeded byte limit"
      else
        reason="structured home ledger is missing, unreadable, or invalid"
      fi
    fi
    if [ -z "$reason" ]; then
      summary_valid=$(jq -r '.valid' "$summary_file")
      if [ "$summary_valid" != true ]; then
        summary_invalidity=$(jq -r '.invalidity.kind // "unknown"' "$summary_file")
        case "$summary_invalidity" in
          child_current_unavailable|orphan_in_flight|unowned_current|terminal_in_flight) : ;;
          *) reason="structured home state invalid" ;;
        esac
      fi
    fi
    if [ -z "$reason" ]; then
      [ -z "$cache_path" ] || snapshot_cache_store "$summary_file" "$cache_path" || true
    elif [ "$cache_eligible" = true ]; then
      # A home that was readable before keeps its last good rows, served as
      # cached with the failure that forced the fallback.
      # A local home that failed validation has no canonical path this run, so
      # the cached copy's own recorded home identifies it.
      cache_home=$home
      case "$remote:$reason" in
        false:"invalid home: "*) cache_home=$(jq -r '.home // ""' "$cache_path" 2>/dev/null || true) ;;
      esac
      if [ -n "$cache_home" ] && summary_file_read "$cache_path" "$cache_home" "$summary_file"; then
        read_failure=$reason
        reason=
        home=$cache_home
        summary_freshness=cached
        if [ "$remote" = true ]; then summary_source='remote-ledger-cache'; else summary_source='local-ledger-cache'; fi
      fi
    fi
    if [ "$remote" = true ]; then
      case "$reason" in
        "structured home ledger"*) reason="$reason and no valid cached copy is available" ;;
      esac
    fi
    if [ "$reason" = "structured home state invalid" ]; then summary_sampled=true; fi
    if [ -z "$reason" ]; then
      summary_age=$(snapshot_summary_age "$summary_file")
      summary_observed=$(jq -r '.generated' "$summary_file")
      summary_sampled=true
      summary_valid=$(jq -r '.valid' "$summary_file")
    fi

    if [ -z "$reason" ]; then
      if [ "$remote" != true ]; then
        summary_backfill_local_holds "$summary_file" "$home"
        summary_drop_resolved_local_decisions "$summary_file" "$home"
      fi
      state=$(jq -r '.state' "$summary_file")
      reconciliation=$(parent_evidence_reconciliation_json "$summary_file" "$activities" "$decisions")
      contradiction=$(printf '%s' "$reconciliation" | jq -r '.contradiction')
      terminal_contradiction=$(printf '%s' "$reconciliation" | jq -r --arg note "$event_note" '
        any(.activities[]; .verdict == "contradicts" and .summary == $note)')
      if [ "$terminal_contradiction" = true ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" true)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no useful contradiction check",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      if printf '%s' "$terminal" | jq -e '.contradiction == true' >/dev/null; then contradiction=true; fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg state "$state" --arg observed "$summary_observed" \
        --arg summary_source "$summary_source" --arg summary_freshness "$summary_freshness" --argjson summary_age "$summary_age" \
        --arg read_failure "$read_failure" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --argjson registered "$registered" --slurpfile summary "$summary_file" --argjson summary_valid "$summary_valid" --argjson decisions "$decisions" \
        --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson reconciliation "$reconciliation" --argjson terminal "$terminal" --argjson contradiction "$contradiction" \
        --arg event_raw "$event_raw" --arg event_note "$event_note" --argjson event_age "$event_age" '
        ($summary[0]) as $summary
        |
        {id:$id,home:$home,host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:$state,reason:(if $summary_valid then null else "structured home state invalid: " + ($summary.reason // "unknown reason") end)},invalidity:$summary.invalidity,
         reconcile_inventory:$summary.invalidity,
         provenance:{selected:"structured-home",structured_home:$home,summary_source:$summary_source,summary_valid:$summary_valid,
           trust:(if $summary_valid then "complete" else "partial-structured" end),parent_event_role:"historical-only"},
         freshness:({status:$summary_freshness,observed_at:$observed,age_seconds:$summary_age}
           + (if $read_failure == "" then {} else {read_failure:$read_failure} end)),
         active_children:$summary.active_children,
         in_flight_children:($summary.in_flight_children // null),
         decisions_open:$summary.decisions_open,holds:$summary.holds,queued:$summary.queued,
         contributions:($summary.contributions // null),
         mandate_rest:($summary.mandate_rest // null),
         idle_since:($summary.idle_since // null),summary_generated_epoch:($summary.generated_epoch // null),
         landed:$summary.landed,endpoints:$summary.endpoints,counts:$summary.counts,omitted:$summary.omitted,
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan,reconciliation:$reconciliation},
         terminal_evidence:$terminal,contradiction:$contradiction}' >> "$records_file" || return 1
    else
      if [ -n "$event_raw" ]; then
        provenance='parent-event-fallback'
        freshness=historical-event
      else
        provenance=unknown
        freshness=unknown
      fi
      if [ -n "$event_raw" ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" false)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no parent event to compare",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg reason "$reason" --arg observed "$SNAPSHOT_NOW" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --arg provenance "$provenance" --arg freshness "$freshness" --arg event_raw "$event_raw" --arg event_note "$event_note" \
        --argjson registered "$registered" --argjson event_age "$event_age" --argjson observed_age "$observed_age" --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson decisions "$decisions" --argjson terminal "$terminal" --slurpfile summary "$summary_file" --argjson summary_sampled "$summary_sampled" '
        ($summary[0]) as $summary
        |
        {id:$id,home:($home | if . == "" then null else . end),host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:"unknown",reason:(if $summary_sampled then "structured home state invalid: " + ($summary.reason // "unknown reason") else $reason end)},invalidity:null,
         reconcile_inventory:(if $summary_sampled then $summary.invalidity else null end),
         provenance:{selected:$provenance,structured_home:($home | if . == "" then null else . end),parent_event_role:"fallback-only-not-current"},
         freshness:{status:$freshness,observed_at:$observed,age_seconds:$observed_age},
         active_children:[],in_flight_children:[],decisions_open:[],holds:[],queued:[],landed:[],endpoints:[],counts:{active_children:0,decisions_open:0,holds:0,queued:0,landed:0,endpoints:0},omitted:[],
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan},
         terminal_evidence:$terminal,contradiction:false}' >> "$records_file" || return 1
    fi
  done <<EOF
$rows
EOF
  snapshot_collection_cleanup
  jq -s \
    --slurpfile registry "$registry_file" \
    --argjson total_registered "$total_registered" \
    --argjson total "$total" \
    --argjson shown "$shown" \
    --argjson truncated "$truncated" \
    '($registry[0].records // [] | map({key:.id, value:(.posture // "routed")}) | from_entries) as $postures
     | {registry:$registry[0],
        records:map(. + {posture:($postures[.id] // "routed")}),
        total_registered:$total_registered,total:$total,shown:$shown,truncated:$truncated}' \
    "$records_file" > "$output_file"
}

secondmate_landed_from_current_json() {  # <secondmate-current-json-file> <output-file>
  jq -n --slurpfile current "$1" '
    ($current[0]) as $current
    |
    {records:[ $current.records[]
      | select(.provenance.selected == "structured-home") as $mate
      | $mate.landed[]
      | . + {home:$mate.home,home_id:$mate.id}],
     truncated:[ $current.records[]
       | select(.provenance.selected == "structured-home" and (.counts.landed > (.landed | length)))
       | .home],
     unreadable:[ $current.records[]
       | select(.current.state == "unknown" and .provenance.selected != "structured-home")
       | .home // ("<" + .id + ": unavailable>")],
     partial:[ $current.records[]
       | select(.provenance.selected == "structured-home" and .provenance.trust == "partial-structured")
       | .home // ("<" + .id + ": partial>")]}
    | .records |= sort_by([(.completion.date // ""), .id]) | .records |= reverse' > "$2"
}

scout_report_lines() {
  local report id
  if [ ! -d "$DATA" ]; then
    jq -n '[]'
    return 0
  fi
  LC_ALL=C find "$DATA" -mindepth 2 -maxdepth 2 -type f -name report.md -print \
    | sort \
    | while IFS= read -r report; do
      id=$(basename "$(dirname "$report")")
      jq -n --arg id "$id" --arg path "$report" '{id:$id,path:$path}'
    done \
    | jq -s 'sort_by(.id)'
}

# A Done work item whose final status names a step only the captain can do
# ("next: captain runs snrs per host") must still have an open captain hold, or
# the step reaches only chat. Each recently Done item's final status is its live
# state/<id>.status when cleanup has not retired it, else its newest archived
# data/<id>/status*.log; fm-classify-lib.sh's status_captain_next_step names the
# step. The open-hold check runs in the final assembly, against the backlog.
captain_followup_lines() {  # <backlog-json-file>
  local id source step n
  jq -r '.records[]? | select(.structured == true and .state == "done" and .kind != "captain") | .id' "$1" \
    | while IFS= read -r id; do
      case "$id" in ''|.|..|*[!A-Za-z0-9._-]*) continue ;; esac
      source="$STATE/$id.status"
      if [ ! -f "$source" ] || [ -L "$source" ]; then
        [ -d "$DATA/$id" ] && [ ! -L "$DATA/$id" ] || continue
        # Reused ids archive as status.log, then status.1.log, status.2.log...
        n=0
        source="$DATA/$id/status.log"
        while [ -f "$DATA/$id/status.$((n + 1)).log" ]; do
          n=$((n + 1))
          source="$DATA/$id/status.$n.log"
        done
        [ -f "$source" ] && [ ! -L "$source" ] || continue
      fi
      step=$(status_captain_next_step "$source") || continue
      jq -n --arg id "$id" --arg step "$step" --arg source "$source" '{id:$id,step:$step,status:$source}'
    done \
    | jq -s 'sort_by(.id)'
}

BACKLOG_JSON=$(backlog_json) || { echo "fm-fleet-snapshot: backlog read failed" >&2; exit 1; }
contribution_tasks_json() {
  local meta id merge_authority
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=$(basename "$meta" .meta)
    merge_authority=unknown
    if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$meta" "$id"; then
      merge_authority=$FM_MERGE_AUTHORITY
    fi
    jq -n --arg id "$id" --arg kind "$(meta_value "$meta" kind)" \
      --arg url "$(meta_value "$meta" pr)" --arg head "$(meta_value "$meta" pr_head)" \
      --arg merge_authority "$merge_authority" '{id:$id,kind:$kind,pr:{url:$url,head:$head},merge_authority:$merge_authority}'
  done | jq -s .
}

if [ "$OUTPUT_MODE" = contribution-input ]; then
  # Reuse the canonical backlog parser, without observing workers or other homes.
  # The backlog JSON can exceed Linux MAX_ARG_STRLEN (128 KiB) as one --argjson
  # argument, so both documents ride temp files via --slurpfile instead of argv.
  contribution_tasks=$(contribution_tasks_json) || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
  contribution_input_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.contrib.XXXXXX") || { echo "fm-fleet-snapshot: contribution temp dir failed" >&2; exit 1; }
  # shellcheck disable=SC2064  # The trap resolves this invocation's directory at exit.
  trap 'rm -rf -- "$contribution_input_dir"' EXIT
  printf '%s' "$BACKLOG_JSON" > "$contribution_input_dir/backlog.json" || { echo "fm-fleet-snapshot: contribution backlog write failed" >&2; exit 1; }
  printf '%s' "$contribution_tasks" > "$contribution_input_dir/tasks.json" || { echo "fm-fleet-snapshot: contribution tasks write failed" >&2; exit 1; }
  jq -n --slurpfile backlog "$contribution_input_dir/backlog.json" --slurpfile tasks "$contribution_input_dir/tasks.json" '{backlog:$backlog[0],tasks:$tasks[0]}' || { echo "fm-fleet-snapshot: contribution input assembly failed" >&2; exit 1; }
  exit 0
fi
prefetch_task_current_states || { echo "fm-fleet-snapshot: task observation failed" >&2; exit 1; }
TASKS_JSON=$(task_json_lines) || { echo "fm-fleet-snapshot: task snapshot failed" >&2; exit 1; }

JSON_TRANSPORT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.XXXXXX") \
  || { echo "fm-fleet-snapshot: temporary transport directory creation failed" >&2; exit 1; }
BACKLOG_JSON_FILE="$JSON_TRANSPORT_DIR/backlog.json"
TASKS_JSON_FILE="$JSON_TRANSPORT_DIR/tasks.json"
MAIN_INVENTORY_JSON_FILE="$JSON_TRANSPORT_DIR/main-inventory.json"
SCOUT_REPORTS_JSON_FILE="$JSON_TRANSPORT_DIR/scout-reports.json"
SECONDMATE_CURRENT_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-current.json"
SECONDMATE_LANDED_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-landed.json"
printf '%s\n' "$BACKLOG_JSON" > "$BACKLOG_JSON_FILE" \
  || { echo "fm-fleet-snapshot: temporary backlog file write failed" >&2; exit 1; }
printf '%s\n' "$TASKS_JSON" > "$TASKS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: temporary task file write failed" >&2; exit 1; }

CONTRIBUTIONS_JSON_FILE="$JSON_TRANSPORT_DIR/contributions.json"
CONTRIBUTION_TASKS_JSON=$(contribution_tasks_json) \
  || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
printf '%s\n' "$CONTRIBUTION_TASKS_JSON" > "$JSON_TRANSPORT_DIR/contribution-tasks.json" \
  || { echo "fm-fleet-snapshot: contribution task staging failed" >&2; exit 1; }
jq -n --slurpfile backlog "$BACKLOG_JSON_FILE" --slurpfile tasks "$JSON_TRANSPORT_DIR/contribution-tasks.json" \
  '{backlog:$backlog[0],tasks:$tasks[0]}' > "$JSON_TRANSPORT_DIR/contribution-input.json"
FM_CONTRIBUTIONS_NOW="$SNAPSHOT_NOW" "$SCRIPT_DIR/fm-contributions.sh" snapshot \
  "$JSON_TRANSPORT_DIR/contribution-input.json" > "$CONTRIBUTIONS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: contribution coverage unavailable" >&2; exit 1; }

if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
  secondmate_home_summary_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" \
    || { echo "fm-fleet-snapshot: secondmate home summary failed" >&2; exit 1; }
  exit 0
fi

scout_report_lines > "$SCOUT_REPORTS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: scout report snapshot failed" >&2; exit 1; }
CAPTAIN_FOLLOWUPS_JSON_FILE="$JSON_TRANSPORT_DIR/captain-followups.json"
captain_followup_lines "$BACKLOG_JSON_FILE" > "$CAPTAIN_FOLLOWUPS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: captain follow-up scan failed" >&2; exit 1; }
main_inventory_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" > "$MAIN_INVENTORY_JSON_FILE" \
  || { echo "fm-fleet-snapshot: main inventory summary failed" >&2; exit 1; }
secondmate_current_json "$TASKS_JSON_FILE" "$SECONDMATE_CURRENT_JSON_FILE" \
  || { echo "fm-fleet-snapshot: registered secondmate aggregation failed" >&2; exit 1; }
secondmate_landed_from_current_json "$SECONDMATE_CURRENT_JSON_FILE" "$SECONDMATE_LANDED_JSON_FILE" \
  || { echo "fm-fleet-snapshot: secondmate landed projection failed" >&2; exit 1; }

jq -n \
  --arg generated "$SNAPSHOT_NOW" \
  --arg fm_home "$FM_HOME" \
  --arg fm_root "$FM_ROOT" \
  --arg state "$STATE" \
  --arg data "$DATA" \
  --arg config "$CONFIG" \
  --arg projects "$PROJECTS" \
  --slurpfile backlog "$BACKLOG_JSON_FILE" \
  --slurpfile tasks "$TASKS_JSON_FILE" \
  --slurpfile main_inventory "$MAIN_INVENTORY_JSON_FILE" \
  --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" \
  --slurpfile scout_reports "$SCOUT_REPORTS_JSON_FILE" \
  --slurpfile captain_followups "$CAPTAIN_FOLLOWUPS_JSON_FILE" \
  --slurpfile secondmate_current "$SECONDMATE_CURRENT_JSON_FILE" \
  --slurpfile secondmate_landed "$SECONDMATE_LANDED_JSON_FILE" \
  '($backlog[0]) as $backlog
   | ($tasks[0]) as $tasks
   | ($main_inventory[0]) as $main_inventory
   | ($scout_reports[0]) as $scout_reports
   | ($secondmate_current[0]) as $secondmate_current
   | ($secondmate_landed[0]) as $secondmate_landed
   | def backlog_by_id($id): ($backlog.records[]? | select(.structured == true and .id == $id) | .) // null;
   def task_by_id($id): ($tasks[]? | select(.id == $id) | .) // null;
   def report_kind($id): (task_by_id($id).kind // backlog_by_id($id).kind // "scout");
   def hold_covers($id):
     any($backlog.records[]?; .structured == true and .state != "done" and .hold_kind == "captain"
       and (.id == $id or any((.body_lines // [])[];
         (capture("^Captain hold (origin|gates):[[:space:]]*(?<v>[^[:space:]]+)")?.v) == $id)));
   {
     schema:"fm-fleet-snapshot.v1",
     generated:$generated,
     fm_home:$fm_home,
     roots:{fm_root:$fm_root,state:$state,data:$data,config:$config,projects:$projects},
     backlog:$backlog,
     tasks:($tasks | map(. + {backlog:backlog_by_id(.id)})),
     main_inventory:$main_inventory,
     contributions:$contributions[0],
     scout_reports:($scout_reports | map(. + {kind:report_kind(.id)})),
     captain_followups_uncarded:([$captain_followups[0][] | select(hold_covers(.id) | not)
       | . + {title:(backlog_by_id(.id).title // null)}]),
     secondmate_current:$secondmate_current,
     secondmate_landed:$secondmate_landed,
     secondmate_guidance:{
       note:"For kind=secondmate, bearings selects validated structured state from that registered home; parent events and bounded terminal evidence are fallback-only supplements and never current-state authority."
     }
   }'
