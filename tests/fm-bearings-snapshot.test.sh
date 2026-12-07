#!/usr/bin/env bash
# Behavior tests for the bearings projection wrapper over fm-fleet-snapshot.sh.
# Covers the output/token bound, TOON/JSON parity, the local-only default (zero
# GitHub/network calls), the --include-prs opt-in path, graceful degradation on a
# partial PR-fetch failure, end-to-end unresolved-decision durability, and current
# report pointers.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$ROOT/bin/fm-tasks-axi-lib.sh"

BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TASKS_AXI_BIN=$(command -v tasks-axi || true)
TMP_ROOT=$(fm_test_tmproot fm-bearings)
# Keep disposable homes outside the snapshot's fixture repo boundary even when
# TMPDIR is inside an isolated source worktree.
FM_ROOT_OVERRIDE="$TMP_ROOT/fixture-root"
mkdir -p "$FM_ROOT_OVERRIDE"
export FM_ROOT_OVERRIDE

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# A fakebin that stubs the local tools the canonical snapshot may reach for, plus a
# gh/gh-axi that RECORDS every call to $NET_LOG so a test can prove the default path
# makes no network call. gh returns one fixture open PR keyed to the ship task.
make_fakebin() {  # <dir>
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_NM_SLEEP:-0}" = 1 ] && sleep 30
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) case "$*" in *dead-*) exit 1 ;; *) printf '%%1\n' ;; esac ;;
  list-windows)
    sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta 2>/dev/null \
      | grep -v 'dead-' || true
    exit 0 ;;
  capture-pane)
    case "$*" in
      *fm-domain-alpha*) printf 'stale terminal summary: Phase 7 started\n> \n' ;;
      *) printf 'all quiet\n> \n' ;;
    esac
    ;;
esac
exit 0
SH
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$NET_LOG"
if [ "${FAKE_GH_FAIL:-0}" = 1 ]; then exit 1; fi
if [ "${FAKE_GH_SLEEP:-0}" = 1 ]; then sleep 30; fi
if [ "${FAKE_GH_MANY:-0}" = 1 ]; then
  cat <<'JSON'
[{"number":1,"title":"One","url":"https://github.com/acme/repo/pull/1","headRefName":"fm/one","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]},{"number":2,"title":"Two","url":"https://github.com/acme/repo/pull/2","headRefName":"fm/two","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]},{"number":3,"title":"Three","url":"https://github.com/acme/repo/pull/3","headRefName":"fm/three","reviewDecision":"","mergeable":"MERGEABLE","statusCheckRollup":[]}]
JSON
  exit 0
fi
cat <<'JSON'
[{"number":9,"title":"Ship the thing","url":"https://github.com/kunchenguid/firstmate/pull/9","headRefName":"fm/ship-task","reviewDecision":"APPROVED","mergeable":"MERGEABLE","statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]}]
JSON
SH
  cat > "$fb/gh-axi" <<'SH'
#!/usr/bin/env bash
echo "gh-axi $*" >> "$NET_LOG"
[ "${FAKE_GH_FAIL:-0}" = 1 ] && exit 1
exit 0
SH
  cat > "$fb/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >> "$NET_LOG"
exit 1
SH
  # glab records every call too, so a test can prove the default path never
  # reaches GitLab. It serves four open MRs the captain authored: !870 (a task
  # records its URL), !880 (no task covers it), !8 (no task covers it; its URL
  # is a prefix of !870's and !880's, so only an exact match may cover it) and
  # keeper!1 (its project 619 is archived, so it is not really open). Project 7
  # answers 404, so its archived state is unknown and its MR stays. The captain
  # is user 393; with FAKE_GLAB_REVIEWER=1 they are a requested reviewer on !846
  # (someone else's MR) and on their own !880, otherwise on nothing.
  # FAKE_GLAB_REVIEW_STATE sets the captain's reviewer state on both, and
  # `fail` makes those reviewers reads fail; unset, they answer 404.
  cat > "$fb/glab" <<'SH'
#!/usr/bin/env bash
echo "glab $*" >> "$NET_LOG"
if [ "${1:-}" = api ]; then
  case "${FAKE_GLAB:-ok}" in
    fail) echo "glab: 401 Unauthorized" >&2; exit 1 ;;
    hang) sleep 30 ;;
  esac
fi
if [ "${1:-}" = config ]; then
  [ "${FAKE_GLAB_NOHOST:-0}" = 1 ] && exit 1
  printf 'gitlab.example.com\n'; exit 0
fi
path=${*: -1}
# FAKE_GLAB_MANY=<n> serves n uncovered MRs !901.. in project 42 instead, each
# with a passing pipeline and one approval; every detail call records how many
# detail calls were running at once so a test can prove the reads are bounded.
# FAKE_GLAB_PAD=<bytes> adds a field that long to every detail reply.
if [ -n "${FAKE_GLAB_MANY:-}" ]; then
  pad=""
  [ -z "${FAKE_GLAB_PAD:-}" ] || pad=",\"pad\":\"$(head -c "$FAKE_GLAB_PAD" /dev/zero | tr '\0' x)\""
  case "$path" in
    merge_requests\?*reviewer_id=393\&*) echo '[]'; exit 0 ;;
    merge_requests\?*)
      i=1; sep='['
      while [ "$i" -le "$FAKE_GLAB_MANY" ]; do
        n=$((900 + i))
        printf '%s{"iid":%s,"project_id":42,"title":"Change %s","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/%s","references":{"full":"grp/app/aegis!%s"},"draft":false,"detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-11T%02d:00:00Z"}' \
          "$sep" "$n" "$n" "$n" "$n" "$i"
        sep=','; i=$((i + 1))
      done
      echo ']'; exit 0 ;;
    projects/42/merge_requests/*)
      active="$NET_LOG.active"; mkdir -p "$active"; : > "$active/$$"
      sleep 0.3; ls "$active" | wc -l >> "$NET_LOG.concurrency"; rm -f "$active/$$"
      case "$path" in
        */approvals) echo "{\"approved\":true,\"approvals_left\":0,\"approved_by\":[{\"user\":{\"username\":\"ana\"}}]$pad}" ;;
        *) echo "{\"head_pipeline\":{\"status\":\"success\"}$pad}" ;;
      esac
      exit 0 ;;
  esac
fi
case "$path" in
  user) echo '{"id":393,"username":"captain"}' ;;
  merge_requests\?*reviewer_id=393\&*)
    if [ "${FAKE_GLAB_REVIEWER:-0}" != 1 ]; then echo '[]'; exit 0; fi
    cat <<'JSON'
[{"iid":846,"project_id":42,"title":"Teammate pricing change","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/846","references":{"full":"grp/app/aegis!846"},"author":{"id":501,"username":"boyd.ebsworthy"},"draft":false,"detailed_merge_status":"not_approved","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-11T10:00:00Z"},
 {"iid":880,"project_id":42,"title":"Bump the dependencies","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/880","references":{"full":"grp/app/aegis!880"},"author":{"id":393,"username":"captain"},"draft":false,"detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-11T08:30:00Z"}]
JSON
    ;;
  merge_requests\?*)
    cat <<'JSON'
[{"iid":870,"project_id":42,"title":"APP-5556 covered change","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/870","references":{"full":"grp/app/aegis!870"},"draft":false,"detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-10T09:00:00Z"},
 {"iid":880,"project_id":42,"title":"Bump the dependencies","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/880","references":{"full":"grp/app/aegis!880"},"draft":false,"detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-11T08:30:00Z"},
 {"iid":8,"project_id":7,"title":"Draft keycloak realm","web_url":"https://gitlab.example.com/grp/app/aegis/-/merge_requests/8","references":{"full":"grp/app/aegis!8"},"draft":true,"detailed_merge_status":"discussions_not_resolved","has_conflicts":false,"blocking_discussions_resolved":false,"updated_at":"2026-07-01T12:00:00Z"},
 {"iid":1,"project_id":619,"title":"Old keeper change","web_url":"https://gitlab.example.com/grp/app/keeper/-/merge_requests/1","references":{"full":"grp/app/keeper!1"},"draft":false,"detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"updated_at":"2026-07-11T17:00:00Z"}]
JSON
    ;;
  projects/42) echo '{"id":42,"archived":false}' ;;
  projects/42/merge_requests/846/reviewers|projects/42/merge_requests/880/reviewers)
    case "${FAKE_GLAB_REVIEW_STATE:-}" in
      '') echo "glab: 404 $path" >&2; exit 1 ;;
      fail) echo "glab: 500 Internal Server Error" >&2; exit 1 ;;
    esac
    printf '[{"user":{"id":502,"username":"ana"},"state":"approved"},{"user":{"id":393,"username":"captain"},"state":"%s"}]\n' \
      "$FAKE_GLAB_REVIEW_STATE" ;;
  projects/619) echo '{"id":619,"archived":true}' ;;
  projects/42/merge_requests/880) echo '{"iid":880,"head_pipeline":{"status":"success"}}' ;;
  projects/42/merge_requests/880/approvals) echo '{"approved":false,"approvals_left":1,"approved_by":[]}' ;;
  projects/7/merge_requests/8) echo '{"iid":8,"head_pipeline":null}' ;;
  projects/7/merge_requests/8/approvals) echo '{"approved":true,"approvals_left":0,"approved_by":[{"user":{"username":"ana"}}]}' ;;
  *) echo "glab: 404 $path" >&2; exit 1 ;;
esac
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/gh" "$fb/gh-axi" "$fb/curl" "$fb/glab"
  printf '%s\n' "$fb"
}

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  printf '%s\n' "$home"
}

record_claude_state() {  # <state-dir> <id> <busy|idle>
  local state=$1 id=$2 semantic_state=$3 gen event
  case "$semantic_state" in
    busy) event=user-prompt-submit ;;
    idle) event=stop ;;
    *) fail "unsupported semantic fixture state: $semantic_state" ;;
  esac
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" "$semantic_state" --gen "$gen" \
    --source claude-hook --event "$event"
}

fixture_mate_home() {  # <parent-home>
  printf '%s/%s-secondmate-home\n' "$TMP_ROOT" "$(basename "$1")"
}

# Standard fixture: a ship task with a recorded PR, a scout task with a report, a
# secondmate with a MASKED open decision (needs-decision then a later unrelated
# done), and a backlog with a superseded queued item.
write_fixture() {  # <home>
  local home=$1 mate
  mate=$(fixture_mate_home "$home")
  mkdir -p "$home/projects/ship-wt" "$home/data/scout-x" "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf -- '- mate - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-07-11)\n' \
    "$mate" > "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] ship-task - Ship the thing (repo: firstmate) (kind: ship) (since 2026-07-11)
- [ ] scout-x - Investigate the thing data/scout-x/report.md (repo: firstmate) (kind: scout) (since 2026-07-11)

## Queued
- [ ] live-gate - Real queued work blocked-by: ship-task (repo: firstmate) (kind: ship)
- [ ] dead-gate - Old conditional work (repo: firstmate) (kind: scout)
  NOT REQUIRED - superseded 2026-07-11; kept as reference only.

## Done
- [x] done-a - Landed thing https://github.com/kunchenguid/firstmate/pull/7 (repo: firstmate) (kind: ship) (merged 2026-07-10)
EOF
  printf '# Scout X\n' > "$home/data/scout-x/report.md"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "pr=https://github.com/kunchenguid/firstmate/pull/9"
  record_claude_state "$home/state" ship-task busy
  printf 'working: building the thing\n' > "$home/state/ship-task.status"
  fm_write_meta "$home/state/scout-x.meta" \
    "window=firstmate:fm-scout-x" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=scout" \
    "mode=scout"
  record_claude_state "$home/state" scout-x idle
  printf 'done: report ready\n' > "$home/state/scout-x.status"
  fm_write_meta "$home/state/mate.meta" \
    "window=firstmate:fm-mate" \
    "worktree=$mate" \
    "project=$mate" \
    "harness=codex" \
    "kind=secondmate" \
    "mode=secondmate" \
    "home=$mate" \
    "projects=firstmate"
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$home/state/mate.status"
  printf 'done: an unrelated subtask finished\n' >> "$home/state/mate.status"
  fm_write_meta "$home/state/external-wait.meta" \
    "window=firstmate:fm-external-wait" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes"
  record_claude_state "$home/state" external-wait idle
  printf 'paused: declared external-wait for upstream release\n' > "$home/state/external-wait.status"
  # The secondmate's OWN home backlog records a merge it managed. This lands in the
  # secondmate home, never the main backlog, so landed-work views only see it via the
  # bounded cross-home Done roll-up.
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] mate-decision-race - Choose subscription order (repo: firstmate) (kind: captain) (hold: captain choice pending) (hold-kind: captain)

## Done
- [x] mate-landed - Secondmate-managed fix https://github.com/kunchenguid/firstmate/pull/50 (repo: firstmate) (kind: ship) (merged 2026-07-11)
EOF
  mkdir -p "$mate/projects/mate"
  fm_write_meta "$mate/state/mate.meta" \
    "window=firstmate:fm-mate" "worktree=$mate/projects/mate" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" mate idle
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$mate/state/mate.status"
}

refresh_local_secondmate_ledgers() {  # <parent-home>
  local parent=$1 registry line mate refresh_path=$PATH
  registry="$parent/data/secondmates.md"
  [ -f "$registry" ] && [ -r "$registry" ] || return 0
  # Once this fixture's fake backend exists, ledger production must use it too;
  # otherwise child state depends on whether the CI host has a live tmux server.
  [ ! -x "$parent/fakebin/tmux" ] || refresh_path="$parent/fakebin:$refresh_path"
  while IFS= read -r line || [ -n "$line" ]; do
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
    mate=$SECONDMATE_REGISTRY_HOME
    [ -f "$mate/.fm-secondmate-home" ] && [ -f "$mate/AGENTS.md" ] \
      && [ -d "$mate/bin" ] && [ -d "$mate/data" ] && [ -d "$mate/state" ] || continue
    PATH="$refresh_path" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$mate" \
      FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z FM_SNAPSHOT_NOW_EPOCH=1783792800 \
      "$ROOT/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 || true
  done < "$registry"
}

run() {  # <home> <fakebin> <args...>
  local home=$1 fakebin=$2; shift 2
  case " $* " in
    *" --all-landed "*) PATH="$fakebin:$PATH" FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=0 refresh_local_secondmate_ledgers "$home" ;;
    *) PATH="$fakebin:$PATH" refresh_local_secondmate_ledgers "$home" ;;
  esac
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" "$BEARINGS" "$@"
}

run_captain() {  # <home> <fakebin> <command args...>
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
}

write_remote_home_summary() {  # <remote-home> <generated-epoch>
  local home=$1 epoch=$2
  mkdir -p "$home/state"
  jq -n --arg home "$home" --argjson epoch "$epoch" '{
    schema:"fm-secondmate-home-summary.v1",
    hold_classifier_schema:"fm-captain-hold-buckets.v1",
    generated:"2026-09-01T22:00:00Z",generated_epoch:$epoch,home:$home,
    valid:true,reason:null,invalidity:{kind:null,ids:[]},state:"captain_decision",
    active_children:[],
    decisions_open:[
      {id:"remote-parked",key:"remote-parked",verb:"captain-hold",summary:"Remote parked hold",reason:"parked",hold_until:null,hold_bucket:"live",hold_age_days:null,source:"backlog"},
      {id:"remote-aged",key:"remote-aged",verb:"captain-hold",summary:"Remote aged hold",reason:"choose a route",hold_until:null,hold_bucket:"aged",hold_age_days:40,source:"backlog"}
    ],holds:[],
    queued:[
      {id:"remote-parked",title:"Remote parked hold",blocked_by:null,blocked_by_ids:[],unresolved_blocker_ids:[],blocked_reason:null,hold_reason:"parked",hold_kind:"captain",hold_until:null,hold_bucket:"live",hold_age_days:null,captain_actionable:true,repo:"firstmate",kind:"captain"},
      {id:"remote-aged",title:"Remote aged hold",blocked_by:null,blocked_by_ids:[],unresolved_blocker_ids:[],blocked_reason:null,hold_reason:"choose a route",hold_kind:"captain",hold_until:null,hold_bucket:"aged",hold_age_days:40,captain_actionable:false,repo:"firstmate",kind:"captain"}
    ],landed:[],endpoints:[],
    counts:{active_children:0,decisions_open:2,holds:0,queued:2,landed:0,endpoints:0},omitted:[]
  }' > "$home/state/home-summary.json"
}

make_remote_ledger_fleet() {  # <parent-home> <count>
  local parent=$1 count=$2 i id remote_home
  mkdir -p "$parent/data" "$parent/state" "$parent/config" "$parent/projects"
  : > "$parent/data/backlog.md"
  : > "$parent/data/secondmates.md"
  i=1
  while [ "$i" -le "$count" ]; do
    id="ledger-$i"
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    mkdir -p "$remote_home/state"
    remote_home=$(cd "$remote_home" && pwd -P)
    printf -- '- %s - ledger fixture (host: host-%s; root: /remote/root; home: %s; scope: fixture; projects: sample; added 2026-09-01)\n' \
      "$id" "$i" "$remote_home" >> "$parent/data/secondmates.md"
    fm_write_meta "$parent/state/$id.meta" \
      "kind=secondmate" "mode=secondmate" "harness=pi" \
      "remote_host=host-$i" "remote_root=/remote/root" "home=$remote_home"
    write_remote_home_summary "$remote_home" 1000
    i=$((i + 1))
  done
}

make_remote_ledger_ssh() {  # <dir>
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
printf '%s\t%s\n' "$remote_home" "${args[0]:-}" >> "$FM_TEST_LEDGER_CALL_LOG"
if [ -f "$remote_home/state/slow-ledger-read" ]; then
  active_marker="$FM_TEST_LEDGER_ACTIVE_DIR/collector-$$"
  : > "$active_marker"
  trap 'rm -f "$active_marker"' EXIT
  while [ ! -f "$FM_TEST_LEDGER_ACTIVE_DIR/overlap-proved" ]; do
    set -- "$FM_TEST_LEDGER_ACTIVE_DIR"/collector-*
    if [ "$#" -ge 5 ] && [ -e "$1" ]; then
      : > "$FM_TEST_LEDGER_ACTIVE_DIR/overlap-proved"
      break
    fi
    sleep 0.05
  done
  sleep 30 &
  sleeper=$!
  printf '%s %s\n' "$$" "$sleeper" >> "$FM_TEST_LEDGER_PID_LOG"
  wait "$sleeper"
fi
case "${args[0]:-}" in
  fm-remote-file.sh)
    [ -f "$remote_home/state/home-summary.json" ] || exit 1
    if [ -f "$remote_home/state/unbounded-ledger-read" ]; then
      yes x
    else
      cat "$remote_home/state/home-summary.json"
    fi
    ;;
  *) exit 91 ;;
esac
SH
  chmod +x "$fb/fake-ssh"
  printf '%s\n' "$fb"
}

run_remote_ledger_bearings() {  # <parent-home> <fakebin> <epoch>
  local parent=$1 fakebin=$2 epoch=$3
  # Allow process startup on loaded hosts; the 30-second fake reads still
  # exceed this shared deadline and must be cancelled.
  FM_HOME="$parent" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_TEST_LEDGER_CALL_LOG="$parent/ledger-calls.log" \
    FM_TEST_LEDGER_PID_LOG="$parent/ledger-pids.log" \
    FM_TEST_LEDGER_ACTIVE_DIR="$parent/ledger-active" \
    FM_SNAPSHOT_CACHE_DIR="$parent/state/summary-cache" \
    FM_SNAPSHOT_BUDGET=15 FM_SNAPSHOT_NOW_EPOCH="$epoch" \
    FM_BEARINGS_NOW=2026-09-01T22:00:00Z "$BEARINGS" --json
}

# End-to-end Domain Alpha regression fixture.
# The parent event claims Phase 7 started, while the registered home has no child
# metadata, every sample-rollout item is Done, and only an external legal hold remains.
write_domain_alpha_fixture() {  # <parent-home> <secondmate-home>
  local home=$1 mate=$2 i
  mkdir -p "$mate/state" "$mate/data" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'domain-alpha\n' > "$mate/.fm-secondmate-home"
  printf -- '- domain-alpha - sample rollout (home: %s; scope: sample rollout and legal release; projects: sample; added 2026-07-13)\n' \
    "$mate" > "$home/data/secondmates.md"
  fm_write_secondmate_meta "$home/state/domain-alpha.meta" "$mate" "firstmate:fm-domain-alpha" sample
  printf 'working [key=phase7]: Phase 7 started\n' > "$home/state/domain-alpha.status"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] legal-release - Release approval blocked-by: external-legal - external legal dependency (repo: sample) (kind: ship)

## Done
EOF
  i=1
  while [ "$i" -le 7 ]; do
    printf -- '- [x] phase%s - Sample rollout Phase %s (repo: sample) (kind: ship) (done 2026-07-%02d)\n' \
      "$i" "$i" "$i" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  refresh_local_secondmate_ledgers "$home"
}

# This is the Domain Alpha failure shape exactly: the structured home says Phase 7 is Done
# and no child is active, so the stale parent event must never become Underway.
test_domain_alpha_stale_parent_event_does_not_become_current_work() {
  local home mate fakebin json canonical
  home=$(make_home domain-alpha-parent)
  mate="$TMP_ROOT/domain-alpha-home"
  write_domain_alpha_fixture "$home" "$mate"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GH_FAIL=1 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.[]; .id == "domain-alpha") | not)
      and (.secondmates | any(.[];
        .id == "domain-alpha"
          and .state == "externally_held"
          and .provenance == "structured-home"
          and .freshness == "fresh"
          and .contradiction == true))
      and (.gates | any(.[]; .id == "legal-release" and .owner == "domain-alpha"))
      and (.landed | any(.[]; .id == "phase7" and .owner == "domain-alpha"))
  ' >/dev/null || fail "stale parent Phase 7 event overrode authoritative Domain Alpha state: $json"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 FM_SNAPSHOT_TERMINAL_LINES=2 FM_SNAPSHOT_TERMINAL_BYTES=64 \
    NET_LOG="$home/net.log" FAKE_GH_FAIL=1 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .provenance.selected == "structured-home"
      and .freshness.status == "fresh"
      and .parent_event.age_seconds == null
      and (.parent_event | has("emitted_at_epoch") | not)
      and .terminal_evidence.provenance == "parent-direct-report-terminal"
      and .terminal_evidence.trust == "untrusted-supplement"
      and .terminal_evidence.captured == true
      and .terminal_evidence.lines == 2
      and .terminal_evidence.bytes <= 64
      and (.terminal_evidence | has("content") | not)
      and .terminal_evidence.event_note_seen == true
      and .terminal_evidence.contradiction == true
      and .contradiction == true
  ' >/dev/null || fail "bounded terminal contradiction evidence was not labeled and subordinate: $canonical"
  [ ! -s "$home/net.log" ] || fail "Domain Alpha structured-home read made a network call: $(cat "$home/net.log")"
  pass "Domain Alpha structured state overrides a stale parent Phase 7 event"
}

test_gnu_stat_uses_file_formats_without_bsd_fallback_pollution() {
  local home mate fakebin canonical stat_log
  home=$(make_home gnu-stat-parent)
  mate="$TMP_ROOT/gnu-stat-home"
  write_domain_alpha_fixture "$home" "$mate"
  fakebin=$(make_fakebin "$home")
  stat_log="$home/stat.log"
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf 'Linux\n'
SH
  cat > "$fakebin/stat" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STAT_LOG"
case "$1 $2" in
  '-c %a') printf '600\n' ;;
  '-c %Y') printf '1783792800\n' ;;
  '-c %s') LC_ALL=C wc -c < "$3" | tr -d ' ' ;;
  -f\ *)
    printf '  File: "%s"\nBlocks: Total: 1\n' "$2"
    exit 1
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$fakebin/uname" "$fakebin/stat"
  canonical=$(PATH="$fakebin:$PATH" STAT_LOG="$stat_log" FM_HOME="$home" \
    FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z FM_SNAPSHOT_NOW_EPOCH=1783792800 \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .provenance.selected == "structured-home"
      and .parent_event.activity_scan.available == true
  ' >/dev/null || fail "GNU stat fixture corrupted the authoritative secondmate summary: $canonical"
  assert_contains "$(cat "$stat_log")" '-c %a' "GNU registry mode must use stat -c"
  assert_contains "$(cat "$stat_log")" '-c %Y' "GNU status-observation mtime must use stat -c"
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .parent_event.age_seconds == null and (.parent_event | has("emitted_at_epoch") | not)
  ' >/dev/null || fail "legacy event acquired an age from GNU stat"
  assert_contains "$(cat "$stat_log")" '-c %s' "GNU parent-event size must use stat -c"
  if grep -q '^-f ' "$stat_log"; then
    fail "GNU snapshot invoked BSD stat -f before its GNU file reads: $(cat "$stat_log")"
  fi
  pass "GNU stat file reads select -c without BSD filesystem-report pollution"
}

test_parent_activity_evidence_is_bounded_and_disclosed() {
  local home mate fakebin canonical json i
  home=$(make_home bounded-parent-activity)
  mate="$TMP_ROOT/bounded-parent-activity-home"
  write_domain_alpha_fixture "$home" "$mate"
  : > "$home/state/domain-alpha.status"
  i=1
  while [ "$i" -le 6 ]; do
    printf 'working [key=phase%s]: Phase %s started\n' "$i" "$i" >> "$home/state/domain-alpha.status"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_PARENT_ACTIVITY_LINES=4 FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=4096 \
    FM_SNAPSHOT_PARENT_ACTIVITIES=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha")
    | .parent_event.activity_scan.available == true
      and .parent_event.activity_scan.input_truncated == true
      and .parent_event.activity_scan.retained_truncated == true
      and .parent_event.activity_scan.lines_in_window == 4
      and .parent_event.activity_scan.records_in_window == 4
      and .parent_event.activity_scan.reasons == ["line_limit", "activity_limit"]
      and (.parent_event.open_activities | map(.key)) == ["phase5", "phase6"]
  ' >/dev/null || fail "parent activity evidence was not bounded and disclosed: $canonical"
  json=$(FM_SNAPSHOT_PARENT_ACTIVITY_LINES=4 FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=4096 \
    FM_SNAPSHOT_PARENT_ACTIVITIES=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .omitted | any(.surface == "secondmate parent activity evidence truncated for 1 record(s)")
  ' >/dev/null || fail "bearings did not disclose bounded parent activity evidence: $json"
  pass "parent activity evidence is bounded and disclosed"
}

test_active_child_overrides_old_parent_event() {
  local home mate fakebin json canonical
  home=$(make_home active-child-parent)
  mate="$TMP_ROOT/active-child-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/phase8"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] phase8 - Sample rollout Phase 8 (repo: sample) (kind: ship) (since 2026-07-13)

## Queued

## Done
- [x] phase7 - Sample rollout Phase 7 (repo: sample) (kind: ship) (done 2026-07-12)
EOF
  # The child is busy past an unkeyed question, which a busy read clears. A keyed
  # question would stay open until its resolved line (tests/fm-fleet-snapshot-view).
  fm_write_meta "$mate/state/phase8.meta" \
    "window=firstmate:fm-phase8" "worktree=$mate/projects/phase8" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" phase8 busy
  printf 'working [key=phase8]: implementing Phase 8 parity\nneeds-decision: choose release A or B\n' \
    > "$mate/state/phase8.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "domain-alpha" and .state != "captain_decision"
      and (.doing | contains("release A or B") | not)))
      and (.decisions_open | any(.owner == "domain-alpha") | not)
  ' >/dev/null || fail "status-only child decision leaked into Bearings: $json"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "domain-alpha") | .endpoints[] | select(.id == "phase8")
    | .endpoint.status == "unknown"
      and .endpoint.exists == true
      and .endpoint.freshness == "fresh"
      and .endpoint.observed_at == "2026-07-11T18:00:00Z"
  ' >/dev/null || fail "child endpoint observation lacked bounded current freshness: $canonical"
  pass "Bearings excludes a status-only child decision"
}

test_structured_child_decision_reaches_captains_call() {
  local home mate fakebin json
  home=$(make_home child-decision-parent)
  mate="$TMP_ROOT/child-decision-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/phase8"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] phase8 - Sample rollout Phase 8 (repo: sample) (kind: ship) (since 2026-07-13)

## Queued
- [ ] phase8-decision-release - Choose sample release (repo: sample) (kind: captain) (hold: captain release choice pending) (hold-kind: captain)

## Done
- [x] phase7 - Sample rollout Phase 7 (repo: sample) (kind: ship) (done 2026-07-12)
EOF
  fm_write_meta "$mate/state/phase8.meta" \
    "window=firstmate:fm-phase8" "worktree=$mate/projects/phase8" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" phase8 idle
  printf 'needs-decision [key=release]: choose release A or B\n' > "$mate/state/phase8.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "domain-alpha" and .state == "captain_decision"))
      and (.decisions_open | any(.[]; .id == "domain-alpha/phase8-decision-release"
        and .key == "phase8-decision-release" and .verb == "captain-hold"))
      and (.in_flight | any(.[]; .id == "domain-alpha") | not)
  ' >/dev/null || fail "structured child captain hold did not reach Captain Call: $json"
  pass "a structured child captain hold reaches Captain's Call"
}

# Real shape (cd-965): a secondmate child's question that sits past the home
# summary's bounded cut still reaches the board whole, so its card can ask it.
test_a_child_question_past_the_summary_cut_reaches_the_board_whole() {
  local home mate fakebin json line
  home=$(make_home child-long-question)
  mate="$TMP_ROOT/child-long-question-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/phase8"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] phase8 - Sample rollout Phase 8 (repo: sample) (kind: ship) (since 2026-07-13)

## Queued

## Done
EOF
  fm_write_meta "$mate/state/phase8.meta" \
    "window=firstmate:fm-phase8" "worktree=$mate/projects/phase8" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" phase8 idle
  line="Pages service is up behind IAP (https://pages-413301784905.europe-west1.run.app/_probe-965/) but answers 502 until IAP has an OAuth client, which only the console can create (no org; Google shut the IAP OAuth API). Who does the one-time ~3-min console step? (a, recommended) the captain, following the 4 steps in data/phase8/iap-serving-report.md, then opens the probe; (b) I drive the captain's running Chrome via chrome-devtools-axi auto-connect; (c) drop IAP and choose another serving path."
  printf 'needs-decision [key=iap]: %s\n' "$line" > "$mate/state/phase8.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg line "$line" '
    .decisions_open | any(.[]; .key == "status.domain-alpha.phase8.iap" and .source == "status"
      and .mate == "domain-alpha" and .question == $line and .reason_full == $line)
  ' >/dev/null || fail "the child question was cut at the home summary bound: $json"
  pass "a child question past the summary cut reaches the board whole"
}


# Real shape (cd-636): a second mate's child raises a keyed question and the
# mate resolves it before its published home summary catches up. The web board
# must drop the card on the next build, the same as the terminal board, which
# never lists a key the status fold holds resolved. The parent's own log opens
# and resolves a key too, and an unresolved child key stays as the control.
test_a_resolved_child_key_leaves_both_boards_before_the_summary_catches_up() {
  local home mate fakebin json calls
  home=$(make_home child-resolved-key)
  mate="$TMP_ROOT/child-resolved-key-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/bump" "$mate/projects/open"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] bump - Renovate updates (repo: sample) (kind: ship) (since 2026-07-13)
- [ ] open - Still asking (repo: sample) (kind: ship) (since 2026-07-13)

## Queued

## Done
EOF
  local t
  for t in bump open; do
    fm_write_meta "$mate/state/$t.meta" \
      "window=firstmate:fm-$t" "worktree=$mate/projects/$t" "project=sample" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    record_claude_state "$mate/state" "$t" idle
  done
  printf 'needs-decision [key=bump-files]: which files does the bump touch?\n' > "$mate/state/bump.status"
  printf 'needs-decision [key=still-open]: keep the old pin?\n' > "$mate/state/open.status"
  printf 'needs-decision [key=parent-call]: approve the parent ask?\n' >> "$home/state/domain-alpha.status"
  fakebin=$(make_fakebin "$home")
  # Publish the mate summary while both child keys are open.
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .key == "status.domain-alpha.bump.bump-files"))
    and (.decisions_open | any(.[]; .key == "status.domain-alpha.open.still-open"))
  ' >/dev/null || fail "fixture: the open child keys did not reach the board: $json"
  jq -e '.decisions_open | any(.[]; .id == "bump" and .key == "bump-files")' \
    "$mate/state/home-summary.json" >/dev/null || fail "fixture: the published summary lacks the open key"
  # The mate resolves its child's key and the parent key; its summary stays stale.
  printf 'resolved [key=bump-files]: answered\n' >> "$mate/state/bump.status"
  printf 'resolved [key=parent-call]: answered\n' >> "$home/state/domain-alpha.status"
  jq -e '.decisions_open | any(.[]; .id == "bump" and .key == "bump-files")' \
    "$mate/state/home-summary.json" >/dev/null || fail "fixture: the summary was republished"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    NET_LOG="$home/net.log" "$BEARINGS" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .key == "status.domain-alpha.bump.bump-files") | not)
    and (.decisions_open | any(.[]; (.key // "") | test("parent-call")) | not)
    and (.decisions_open | any(.[]; .key == "status.domain-alpha.open.still-open"))
  ' >/dev/null || fail "the web board kept a resolved key or lost an open one: $json"
  [ -f "$home/data/backlog.md" ] || printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  calls=$(PATH="$fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_CAPTAIN_CALLS_PR_CHECK=0 \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-calls.sh") \
    || fail "fm-captain-calls failed: $calls"
  printf '%s' "$calls" | jq -e '
    [.calls[] | .key | strings | select(test("bump-files|parent-call"))] | length == 0
  ' >/dev/null || fail "the terminal board kept a resolved key: $calls"
  pass "a resolved child key leaves both boards before the summary catches up"
}
# Real shape: a second mate's child raised a keyed question, then closed before
# the mate republished its home summary. Teardown removed the child's record and
# may archive its status log, while a crew-state-cache entry for it stays behind.
# The board must not build a card for a closed child; a live child keeps its card.
test_a_closed_child_leaves_no_card_before_the_summary_catches_up() {
  local home mate fakebin json t
  home=$(make_home child-closed)
  mate="$TMP_ROOT/child-closed-home"
  write_domain_alpha_fixture "$home" "$mate"
  mkdir -p "$mate/projects/kept" "$mate/projects/archived" "$mate/projects/open"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] kept - Closed, log kept (repo: sample) (kind: ship) (since 2026-07-13)
- [ ] archived - Closed, log archived (repo: sample) (kind: ship) (since 2026-07-13)
- [ ] open - Still asking (repo: sample) (kind: ship) (since 2026-07-13)

## Queued

## Done
EOF
  for t in kept archived open; do
    fm_write_meta "$mate/state/$t.meta" \
      "window=firstmate:fm-$t" "worktree=$mate/projects/$t" "project=sample" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    record_claude_state "$mate/state" "$t" idle
    printf 'needs-decision [key=%s-call]: decide %s?\n' "$t" "$t" > "$mate/state/$t.status"
  done
  fakebin=$(make_fakebin "$home")
  # Publish the mate summary while every child is live and asking.
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .key == "status.domain-alpha.kept.kept-call"))
    and (.decisions_open | any(.[]; .key == "status.domain-alpha.archived.archived-call"))
    and (.decisions_open | any(.[]; .key == "status.domain-alpha.open.open-call"))
  ' >/dev/null || fail "fixture: the open child keys did not reach the board: $json"
  # Two children close: their records go, one log is archived, and a stale
  # crew-state-cache entry stays behind. The mate summary is not republished.
  mkdir -p "$mate/state/crew-state-cache"
  for t in kept archived; do
    printf 'stale\n0\nstate: blocked\nblocked\nstatus-log\n%s-call\n' "$t" > "$mate/state/crew-state-cache/$t"
    rm -f "$mate/state/$t.meta"
  done
  rm -f "$mate/state/archived.status"
  jq -e '[.decisions_open[] | select(.id == "kept" or .id == "archived")] | length == 2' \
    "$mate/state/home-summary.json" >/dev/null || fail "fixture: the summary was republished"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    NET_LOG="$home/net.log" "$BEARINGS" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; (.key // "") | test("kept-call|archived-call")) | not)
    and (.decisions_open | any(.[]; .key == "status.domain-alpha.open.open-call"))
  ' >/dev/null || fail "the board kept a closed child card or lost a live one: $json"
  pass "a closed child leaves no card before the summary catches up"
}

make_valid_secondmate_home() {  # <id> <home>
  local id=$1 home=$2
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin"
  printf '# Firstmate fixture\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
}

append_secondmate_registry() {  # <parent> <id> <home>
  printf -- '- %s - fixture domain (home: %s; scope: fixture; projects: sample; added 2026-07-13)\n' \
    "$2" "$3" >> "$1/data/secondmates.md"
}

append_landed_row() {  # <secondmate-home> <id> <title> <date>
  printf -- '- [x] %s - %s (repo: firstmate) (kind: ship) (merged %s)\n' \
    "$2" "$3" "$4" >> "$1/data/backlog.md"
}

make_landed_secondmate() {  # <parent> <id>
  local parent=$1 id=$2 mate
  mate="$TMP_ROOT/$(basename "$parent")-$id-home"
  make_valid_secondmate_home "$id" "$mate"
  append_secondmate_registry "$parent" "$id" "$mate"
  printf '%s\n' "$mate"
}

write_parent_secondmate_event() {  # <parent> <id> <home> <note>
  fm_write_secondmate_meta "$1/state/$2.meta" "$3" "firstmate:fm-$2" sample
  printf 'working [key=%s]: %s\n' "$2" "$4" > "$1/state/$2.status"
}

test_bad_secondmate_homes_never_revive_parent_work() {
  local home fakebin missing invalid unreadable malformed unknown_child wt json
  home=$(make_home bad-homes)
  : > "$home/data/secondmates.md"
  missing="$TMP_ROOT/missing-home"
  invalid="$TMP_ROOT/invalid-home"
  unreadable="$TMP_ROOT/unreadable-home"
  malformed="$TMP_ROOT/malformed-home"
  unknown_child="$TMP_ROOT/unknown-child-home"

  append_secondmate_registry "$home" missing "$missing"

  make_valid_secondmate_home invalid "$invalid"
  printf 'someone-else\n' > "$invalid/.fm-secondmate-home"
  append_secondmate_registry "$home" invalid "$invalid"
  write_parent_secondmate_event "$home" invalid "$invalid" "old invalid work"

  make_valid_secondmate_home unreadable "$unreadable"
  chmod 000 "$unreadable/data"
  append_secondmate_registry "$home" unreadable "$unreadable"
  write_parent_secondmate_event "$home" unreadable "$unreadable" "old unreadable work"

  make_valid_secondmate_home malformed "$malformed"
  printf '## In flight\nthis current row is not structured\n' > "$malformed/data/backlog.md"
  append_secondmate_registry "$home" malformed "$malformed"
  write_parent_secondmate_event "$home" malformed "$malformed" "old malformed work"

  make_valid_secondmate_home unknown-child "$unknown_child"
  wt="$unknown_child/projects/slow"
  fm_git_init_commit "$wt"
  git -C "$wt" checkout -q -b fm/slow
  printf '## In flight\n- [ ] slow - Slow child (repo: sample) (kind: ship) (since 2026-07-13)\n\n## Queued\n\n## Done\n' > "$unknown_child/data/backlog.md"
  fm_write_meta "$unknown_child/state/slow.meta" \
    "window=firstmate:fm-slow" "worktree=$wt" "project=sample" \
    "harness=codex" "kind=ship" "mode=no-mistakes"
  append_secondmate_registry "$home" unknown-child "$unknown_child"
  write_parent_secondmate_event "$home" unknown-child "$unknown_child" "old unknown work"

  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  chmod 700 "$unreadable/data"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .state == "unknown")
      and (.in_flight | map(.id) | all(. != "invalid" and . != "unreadable" and . != "malformed" and . != "unknown-child"))
      and (.secondmates | any(.[]; .id == "missing" and .provenance == "unknown"
        and .freshness == "unknown" and (.reason | contains("invalid home"))))
      and ([.secondmates[] | select(.id == "invalid" or .id == "unreadable" or .id == "malformed")]
        | all(.provenance == "parent-event-fallback" and .freshness == "historical-event"))
      and (.secondmates | any(.[]; .id == "unknown-child" and .provenance == "structured-home"
        and .freshness == "fresh"))
      and (.secondmates | any(.[]; .id == "invalid" and (.reason | contains("marked for"))))
      and (.secondmates | any(.[]; .id == "unreadable" and (.reason | test("invalid home|unreadable"))))
      and (.secondmates | any(.[]; .id == "malformed" and (.reason | contains("unstructured current backlog row"))))
      and (.secondmates | any(.[]; .id == "unknown-child" and (.reason | contains("child current state unavailable"))))
      and ([.secondmate_reconcile[].id] == ["malformed", "unknown-child"])
      and (.secondmate_reconcile[0].kind == "unstructured_current")
      and (.secondmate_reconcile[1].kind == "child_current_unavailable")
  ' >/dev/null || fail "bad home outcomes revived stale work or lacked provenance: $json"
  pass "missing, invalid, unreadable, malformed, and unavailable-child homes stay explicit unknowns"
}

test_oversized_secondmate_summary_stays_strict_unknown() {
  local home mate fakebin json i
  home=$(make_home oversized-home)
  mate="$TMP_ROOT/oversized-secondmate-home"
  make_valid_secondmate_home oversized "$mate"
  append_secondmate_registry "$home" oversized "$mate"
  fm_write_secondmate_meta "$home/state/oversized.meta" "$mate" "firstmate:fm-oversized" sample
  printf 'working [key=old]: stale parent activity\n' > "$home/state/oversized.status"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  i=1
  while [ "$i" -le 30 ]; do
    printf -- '- [x] landed-%02d - Bounded landed fixture %02d (repo: sample) (kind: ship) (done 2026-07-01)\n' \
      "$i" "$i" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(FM_SNAPSHOT_SECONDMATE_MAX_BYTES=512 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "oversized" and .state == "unknown"
      and .provenance == "parent-event-fallback"
      and (.reason | contains("exceeded byte limit"))))
      and (.in_flight | any(.id == "oversized") | not)
      and (.decisions_open | any(.owner == "oversized") | not)
      and (.landed | any(.owner == "oversized") | not)
  ' >/dev/null || fail "oversized summary revived or retained unvalidated surfaces: $json"
  pass "oversized ledgers stay strict unknown"
}

test_secondmate_and_child_bounds_are_disclosed() {
  local home fakebin id mate child json expanded canonical i
  home=$(make_home secondmate-bounds)
  : > "$home/data/secondmates.md"
  for id in a b c; do
    mate="$TMP_ROOT/bounds-$id"
    make_valid_secondmate_home "$id" "$mate"
    append_secondmate_registry "$home" "$id" "$mate"
  done
  mate="$TMP_ROOT/bounds-a"
  : > "$mate/data/backlog.md"
  printf '## In flight\n' >> "$mate/data/backlog.md"
  i=1
  while [ "$i" -le 3 ]; do
    child="child-$i"
    mkdir -p "$mate/projects/$child"
    printf -- '- [ ] %s - Active %s (repo: sample) (kind: ship) (since 2026-07-13)\n' "$child" "$child" >> "$mate/data/backlog.md"
    fm_write_meta "$mate/state/$child.meta" \
      "window=firstmate:fm-$child" "worktree=$mate/projects/$child" "project=sample" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    record_claude_state "$mate/state" "$child" busy
    printf 'working [key=%s]: active child %s\n' "$child" "$i" > "$mate/state/$child.status"
    i=$((i + 1))
  done
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  PATH="$fakebin:$PATH" FM_SNAPSHOT_SECONDMATE_CHILDREN=2 refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_SECONDMATES=2 FM_SNAPSHOT_SECONDMATE_CHILDREN=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.total_registered == 3
      and .secondmate_current.shown == 2
      and .secondmate_current.truncated == 1
      and (.secondmate_current.records[] | select(.id == "a")
        | .counts.active_children == 3 and (.active_children | length) == 2
          and (.omitted | any(.surface == "active_children" and .count == 1)))
      and (.secondmate_current.records | any(.id == "b" and .current.state == "no_active_work"))
  ' >/dev/null || fail "canonical secondmate or child bounds were not enforced: $canonical"
  json=$(FM_SNAPSHOT_SECONDMATES=2 FM_SNAPSHOT_SECONDMATE_CHILDREN=2 FM_BEARINGS_SECONDMATES=1 \
    run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 1
      and ([.in_flight[].id] | sort) == ["a/child-1", "a/child-2"]
      and ([.omitted[].surface] | any(test("secondmate a active children omitted by snapshot bound: 1")))
      and ([.omitted[].surface] | any(test("secondmates showing 1 of 2")))
      and ([.omitted[].surface] | any(test("registered secondmates omitted by snapshot bound: 1")))
  ' >/dev/null || fail "bearings secondmate or child bound was not disclosed: $json"
  expanded=$(FM_SNAPSHOT_SECONDMATE_CHILDREN=2 FM_BEARINGS_SECONDMATES=1 \
    run "$home" "$fakebin" --json --all-secondmates)
  printf '%s' "$expanded" | jq -e '
    (.secondmates | length) == 3
      and ([.omitted[].surface] | any(test("secondmates showing|registered secondmates omitted")) | not)
  ' >/dev/null || fail "--all-secondmates did not expand the canonical and bearings bounds: $expanded"
  pass "secondmate and per-home child counts are bounded, disclosed, and explicitly expandable"
}

test_parent_decision_is_untrusted_contradiction_only() {
  local home mate fakebin canonical json
  home=$(make_home parent-decision-only)
  mate="$TMP_ROOT/parent-decision-only-home"
  make_valid_secondmate_home authority "$mate"
  append_secondmate_registry "$home" authority "$mate"
  fm_write_secondmate_meta "$home/state/authority.meta" "$mate" "firstmate:fm-authority" sample
  printf 'needs-decision [key=stale]: old parent question\n' > "$home/state/authority.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "authority")
    | .current.state == "no_active_work"
      and .decisions_open == []
      and .contradiction == true
      and (.parent_event.open_decisions | any(.key == "stale" and .verb == "needs-decision"))
  ' >/dev/null || fail "parent decision crossed structured-home authority boundary: $canonical"
  # The home stays authoritative for its own state, but the open parent key is
  # not dropped: it stays listed, noted as one the idle home no longer carries,
  # until a resolved line closes it.
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "authority" and .state == "no_active_work" and .contradiction == true))
      and ([.decisions_open[] | select(.id == "authority")] | length) == 1
      and (.decisions_open | any(.[]; .id == "authority" and .key == "status.authority.stale"
        and .note == "authority reports no active work; key not resolved"))
  ' >/dev/null || fail "bearings dropped or misreported an open parent key: $json"
  pass "parent decisions stay contradiction evidence, and their open key stays listed with a note"
}

test_parent_evidence_reconciles_by_verb_and_key() {
  local home hold blocked decision fakebin canonical mate child
  home=$(make_home keyed-parent-evidence)
  hold="$TMP_ROOT/keyed-parent-hold-home"
  blocked="$TMP_ROOT/keyed-parent-blocked-home"
  decision="$TMP_ROOT/keyed-parent-decision-home"
  make_valid_secondmate_home hold "$hold"
  make_valid_secondmate_home blocked "$blocked"
  make_valid_secondmate_home decision "$decision"
  append_secondmate_registry "$home" hold "$hold"
  append_secondmate_registry "$home" blocked "$blocked"
  append_secondmate_registry "$home" decision "$decision"
  fm_write_secondmate_meta "$home/state/hold.meta" "$hold" "firstmate:fm-hold" sample
  fm_write_secondmate_meta "$home/state/blocked.meta" "$blocked" "firstmate:fm-blocked" sample
  fm_write_secondmate_meta "$home/state/decision.meta" "$decision" "firstmate:fm-decision" sample
  printf 'working [key=stale-work]: old work still running\n' > "$home/state/hold.status"
  printf 'paused [key=legal-release]: waiting for legal release\n' >> "$home/state/hold.status"
  printf 'paused: legacy pause without an identity\n' >> "$home/state/hold.status"
  printf 'blocked [key=vendor-release]: waiting for vendor release\n' > "$home/state/blocked.status"
  printf 'blocked: legacy block without an identity\n' >> "$home/state/blocked.status"
  printf 'needs-decision [key=stale-route]: choose the old route\n' > "$home/state/decision.status"
  printf 'working: legacy work without an identity\n' >> "$home/state/decision.status"
  cat > "$hold/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] legal-release - Legal release blocked-by: external-legal - legal review (repo: sample) (kind: ship)

## Done
EOF
  cat > "$blocked/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] vendor-release - Vendor release blocked-by: external-vendor - vendor review (repo: sample) (kind: ship)

## Done
EOF
  child='decision-child'
  mkdir -p "$decision/projects/$child"
  cat > "$decision/data/backlog.md" <<EOF
## In flight
- [ ] $child - Decision child (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$decision/state/$child.meta" \
    "window=firstmate:fm-$child" "worktree=$decision/projects/$child" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$decision/state" "$child" idle
  printf 'needs-decision [key=live-route]: choose the current route\n' > "$decision/state/$child.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    (.secondmate_current.records[] | select(.id == "hold")
      | .current.state == "externally_held"
        and .contradiction == true
        and .terminal_evidence.captured == false
        and (.parent_event.reconciliation.activities
          | any(.verb == "paused" and .key == "legal-release" and .verdict == "corroborates"))
        and (.parent_event.reconciliation.activities
          | any(.verb == "paused" and .key == "default" and .verdict == "inconclusive" and .matched == null))
        and (.parent_event.reconciliation.activities
          | any(.verb == "working" and .key == "stale-work" and .verdict == "contradicts")))
      and (.secondmate_current.records[] | select(.id == "blocked")
        | .current.state == "externally_held"
          and .contradiction == false
          and (.parent_event.reconciliation.decisions
            | any(.verb == "blocked" and .key == "vendor-release" and .verdict == "corroborates"))
          and (.parent_event.reconciliation.decisions
            | any(.verb == "blocked" and .key == "default" and .verdict == "inconclusive" and .matched == null)))
      and (.secondmate_current.records[] | select(.id == "decision")
        | .current.state == "captain_decision"
          and .contradiction == true
          and .terminal_evidence.captured == false
          and (.parent_event.reconciliation.activities
            | any(.verb == "working" and .key == "default" and .verdict == "inconclusive" and .matched == null))
          and (.parent_event.reconciliation.decisions
            | any(.verb == "needs-decision" and .key == "stale-route" and .verdict == "contradicts")))
  ' >/dev/null || fail "parent evidence was not reconciled by verb and key: $canonical"
  pass "parent evidence reconciliation distinguishes matching holds, blocks, and decisions"
}

test_nonprogressing_child_states_are_explicit() {
  local home mate fakebin canonical
  home=$(make_home child-state-classification)
  mate="$TMP_ROOT/child-state-classification-home"
  make_valid_secondmate_home states "$mate"
  append_secondmate_registry "$home" states "$mate"
  mkdir -p "$mate/projects/parked" "$mate/projects/done" "$mate/projects/failed"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] parked - Parked child (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$mate/state/parked.meta" \
    "window=firstmate:fm-parked" "worktree=$mate/projects/parked" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" parked idle
  printf 'needs-decision [key=parked]: choose a route\n' > "$mate/state/parked.status"
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "captain_decision"
      and .active_children == []
      and (.holds | any(.id == "parked" and .source == "child-state"))
  ' >/dev/null || fail "parked child was classified as active work: $canonical"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "captain_decision"
      and (.current.reason | contains("live child state has no in-flight backlog item"))
      and (.current.reason | contains("parked=parked"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"unowned_current",ids:["parked"]}
      and [.decisions_open[].key] == ["parked"]
  ' >/dev/null || fail "unowned held child lost its classification or decisions: $canonical"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
- [ ] done - Done child still in flight (repo: sample) (kind: ship) (since 2026-07-11)
- [ ] failed - Failed child still in flight (repo: sample) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fm_write_meta "$mate/state/done.meta" \
    "window=firstmate:fm-done" "worktree=$mate/projects/done" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$mate/state/failed.meta" \
    "window=firstmate:fm-failed" "worktree=$mate/projects/failed" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" "done" idle
  record_claude_state "$mate/state" failed idle
  printf 'done: complete\n' > "$mate/state/done.status"
  printf 'failed: stopped\n' > "$mate/state/failed.status"
  rm "$mate/state/parked.meta" "$mate/state/parked.status"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "states")
    | .current.state == "no_active_work"
      and (.current.reason | contains("terminal child state"))
      and (.current.reason | contains("done=done"))
      and (.current.reason | contains("failed=failed"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"terminal_in_flight",ids:["done","failed"]}
  ' >/dev/null || fail "terminal in-flight rows discarded the readable home: $canonical"
  pass "nonprogressing child states are explicit and inconsistent terminal rows invalidate"
}

test_registry_unavailability_and_bounds_are_explicit() {
  local home fakebin json canonical id mate boundary
  home=$(make_home registry-unavailable)
  mate="$TMP_ROOT/registry-hidden"
  make_valid_secondmate_home hidden "$mate"
  printf -- '- hidden - fixture (home: %s; scope: fixture; projects: sample; added 2026-07-11)\n' "$mate" > "$home/data/secondmates.md"
  fm_write_secondmate_meta "$home/state/hidden.meta" "$mate" "firstmate:fm-hidden" sample
  chmod 000 "$home/data/secondmates.md"
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  json=$(run "$home" "$fakebin" --json)
  chmod 600 "$home/data/secondmates.md"
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry.complete == false
      and (.secondmate_current.records[] | select(.id == "hidden")
        | .registered == null
          and (.current.reason | contains("registration is unknown")))
  ' >/dev/null || fail "unavailable registry produced false unregistered provenance: $canonical"
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "(registry)" and .state == "unknown"
      and .provenance == "registered-table" and .freshness == "unavailable"))
      and (.omitted | any(.surface | contains("secondmate registry unavailable")))
  ' >/dev/null || fail "unreadable registry disappeared from bearings: $json"
  home=$(make_home registry-bounds)
  : > "$home/data/secondmates.md"
  for id in one two three; do
    mate="$TMP_ROOT/registry-$id"
    make_valid_secondmate_home "$id" "$mate"
    append_secondmate_registry "$home" "$id" "$mate"
  done
  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_RECORDS=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .available == true and .provenance == "registered-table"
      and .freshness.status == "fresh" and .records_truncated == true
      and .records_in_window == 3 and (.records | length) == 2
      and (.reasons | index("record_limit") != null)
  ' >/dev/null || fail "registry record bound was not enforced or disclosed: $canonical"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_LINES=2 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and .records_truncated == false
      and .lines_in_window == 2 and (.records | length) == 2
      and .reasons == ["line_limit"]
  ' >/dev/null || fail "registry line bound was not enforced or disclosed: $canonical"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_BYTES=100 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and (.reasons | index("byte_limit") != null)
      and .records_in_window < 3
  ' >/dev/null || fail "registry byte bound was not enforced or disclosed: $canonical"
  boundary=$(LC_ALL=C head -n 1 "$home/data/secondmates.md" | wc -c | tr -d ' ')
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_BYTES="$((boundary - 1))" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry
    | .input_truncated == true and .complete == false
      and (.reasons | index("byte_limit") != null)
  ' >/dev/null || fail "registry newline byte boundary hid truncation: $canonical"
  json=$(FM_SNAPSHOT_REGISTRY_RECORDS=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .omitted | any(.surface == "secondmate registry records omitted by bounded read")
  ' >/dev/null || fail "bearings omitted registry truncation disclosure: $json"
  mate="$TMP_ROOT/registry-z-hidden"
  make_valid_secondmate_home z-hidden "$mate"
  append_secondmate_registry "$home" z-hidden "$mate"
  fm_write_secondmate_meta "$home/state/z-hidden.meta" "$mate" "firstmate:fm-z-hidden" sample
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_REGISTRY_RECORDS=3 "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.registry.complete == false
      and (.secondmate_current.records[] | select(.id == "z-hidden")
        | .registered == null
          and (.current.reason | contains("registration is unknown")))
  ' >/dev/null || fail "truncated registry produced false unregistered provenance: $canonical"
  pass "registry unavailability and bounded truncation remain explicit"
}

test_current_landed_baseline_is_repeatable_and_prior_report_independent() {
  local home fakebin one two
  home=$(make_home standalone-baseline); write_fixture "$home"
  cat > "$home/data/status-report-2026-07-10.md" <<'EOF'
# Misleading old report

## Recently Landed
- fake-old-item

## Underway
- Phase 7 started
EOF
  fakebin=$(make_fakebin "$home")
  one=$(run "$home" "$fakebin" --json)
  two=$(run "$home" "$fakebin" --json)
  [ "$(printf '%s' "$one" | jq -c '.landed')" = "$(printf '%s' "$two" | jq -c '.landed')" ] \
    || fail "the same structured state produced different recent-completion baselines"
  printf '%s' "$two" | jq -e '
    (.landed | any(.id == "done-a"))
      and (.landed | any(.id == "mate-landed"))
      and (.landed | any(.id == "fake-old-item") | not)
      and (.in_flight | any(.doing == "Phase 7 started") | not)
  ' >/dev/null || fail "prior status report influenced the standalone snapshot: $two"
  pass "repeated snapshots keep the same current landed baseline and ignore prior reports"
}

test_default_is_bounded_and_local_only() {
  local home fakebin toon json backlog
  home=$(make_home bounded); write_fixture "$home"
  backlog="$home/data/backlog.md"
  awk '{if ($0 ~ /^- \[ \] ship-task /) sub(/ \(repo: firstmate\)/, ""); print}' \
    "$backlog" > "$backlog.tmp" && mv "$backlog.tmp" "$backlog"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  toon=$(run "$home" "$fakebin")
  json=$(run "$home" "$fakebin" --json)
  # Bound: well under the ~50 KB tool-display limit.
  [ "${#toon}" -lt 50000 ] || fail "default TOON must stay under the display bound, got ${#toon}"
  # TOON is materially smaller than the canonical snapshot it projects.
  local canon; canon=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  [ "${#toon}" -lt "${#canon}" ] || fail "projection must be smaller than the canonical snapshot"
  # Local-only: no GitHub/network call on the default path.
  [ ! -s "$home/net.log" ] || fail "default run must make no gh/gh-axi/glab call, got: $(cat "$home/net.log")"
  assert_contains "$toon" "captain's open GitLab MRs,\"--include-mrs\"" "omitted must mark the dropped GitLab MR surface"
  printf '%s' "$json" | jq -e 'has("open_mrs") | not' >/dev/null || fail "default run must carry no open_mrs: $json"
  # Definitive not-requested PR state, never a silent omission.
  assert_contains "$toon" 'prs: "not_requested' "default must state PR checks were not requested"
  assert_contains "$toon" "live PR discovery + checks,\"--include-prs\"" "omitted must mark the dropped live-PR surface"
  # Valid JSON, correct schema.
  printf '%s' "$json" | jq -e '
    .schema == "fm-bearings.v1"
      and (.in_flight | any(.id == "ship-task" and .repo == "firstmate"))
  ' >/dev/null || fail "json schema or main Underway repository wrong: $json"
  pass "default output is bounded, local-only, and marks omitted surfaces"
}

test_toon_json_parity() {
  local home fakebin toon json keys k
  home=$(make_home parity); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  toon=$(run "$home" "$fakebin")
  json=$(run "$home" "$fakebin" --json)
  # Same top-level keys in both representations.
  keys=$(printf '%s' "$json" | jq -r 'keys_unsorted[]')
  for k in $keys; do
    if printf '%s' "$json" | jq -e --arg k "$k" '.[$k] | type == "array"' >/dev/null; then
      local n hdr
      n=$(printf '%s' "$json" | jq --arg k "$k" '.[$k] | length')
      if [ "$n" = 0 ]; then
        assert_contains "$toon" "$k: []" "empty array $k must render as 'key: []'"
      else
        # Header must declare the same count and the same field set.
        hdr=$(printf '%s' "$toon" | grep -E "^$k\[[0-9]+\]\{" || true)
        [ -n "$hdr" ] || fail "TOON missing tabular header for $k"
        assert_contains "$hdr" "[$n]" "TOON $k row count must equal JSON length $n"
        local jfields tfields
        jfields=$(printf '%s' "$json" | jq -r --arg k "$k" '.[$k][0] | keys_unsorted | join(",")')
        tfields=$(printf '%s' "$hdr" | sed -E 's/^[^{]*\{//; s/\}:.*$//; s/"//g')
        [ "$jfields" = "$tfields" ] || fail "TOON $k fields ($tfields) must equal JSON fields ($jfields)"
      fi
    else
      # Scalar: the key must appear as a "key: value" line.
      assert_contains "$toon" "$k: " "TOON must carry scalar field $k"
    fi
  done
  pass "TOON and JSON are parity representations of the same model"
}

test_open_decision_surfaces_end_to_end() {
  local home fakebin json
  home=$(make_home e2e-decision); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.[]; .id == "mate/mate-decision-race"
      and .key == "mate-decision-race" and .verb == "captain-hold")
  ' >/dev/null || fail "an authoritative captain hold must surface in decisions_open: $json"
  pass "an authoritative captain hold surfaces end-to-end"
}

# A secondmate hold records its choices on its own backlog row (the pdm-99 shape:
# options a and b and an issue link). The row must reach the board card with
# both options and the link, the same as a main hold.
test_a_secondmate_hold_carries_its_options_and_link_to_the_board() {
  local home mate fakebin json card issue=https://forge.example/rob/cd/issues/99
  home=$(make_home mate-hold-choices); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  cat > "$mate/data/backlog.md" <<EOF
## In flight
- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] mate-decision-race - How should cd --version show the commit (repo: firstmate) (kind: captain) (since 2026-07-11) (hold: pick the --version format) (hold-kind: captain)
  Captain hold set: 2026-07-11T16:22:36Z
  Captain hold option: omit=(a, recommended) Leave it out: cd (4f84552 2026-07-10).
  Captain hold option: commit=(b) Put the full commit there: cd 4f84552c (4f84552 2026-07-10).
  Captain hold link: $issue Issue #99

  Issue $issue. Notes on the task.

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg u "$issue" '
    [.decisions_open[] | select(.id == "mate/mate-decision-race")] | length == 1
      and (.[0].choices.options | map(.value) == ["omit","commit"])
      and (.[0].choices.links | map(.target) == [$u])
  ' >/dev/null || fail "a secondmate hold lost its recorded options or link in the snapshot: $json"
  card=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot - \
    | jq -c '[.captains_call[] | select(.key == "mate-decision-race")]')
  printf '%s' "$card" | jq -e --arg u "$issue" '
    length == 1
      and (.[0].options | map(.value) == ["omit","commit"])
      and (.[0].options[0].label | startswith("(a, recommended) Leave it out"))
      and (.[0].options[1].label | startswith("(b) Put the full commit there"))
      and ([.[0].links[]? | .url // .target // .href] | map(select(. == $u)) | length == 1)
  ' >/dev/null || fail "a secondmate hold card did not carry both options and the link: $card"
  pass "a secondmate hold carries its recorded options and link to its board card"
}

# A secondmate running older code publishes captain holds without choices,
# question, or reason_full, and with a reason cut short. Its own backlog row
# still records the options and "no link" (the token-economy shape: option lines,
# a no-link line, then a body paragraph). The card must read those from the
# backlog row, so it carries both options, no_link, and the full question.
test_an_old_shape_secondmate_hold_reads_its_choices_from_the_backlog() {
  local home mate fakebin json card summary reason
  reason='Report: /tmp/x/report.md. H1 trims the branch prompt in bin/fm-branch-prompt.sh, about +27M WU per 30 days for second-mate hosts and +14M for main. Ship it as a separate PR?'
  home=$(make_home mate-hold-old-shape); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  cat > "$mate/data/backlog.md" <<EOF
## In flight
- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] mate-h1-decide - Decide H1 branch-prompt trim (repo: firstmate) (kind: captain) (since 2026-07-11) (hold: $reason) (hold-kind: captain)
  Captain hold set: 2026-07-11T10:27:21Z
  Captain hold origin: secondmate-prefix
  Captain hold option: yes=Ship H1 as a separate PR
  Captain hold option: no=Do not ship H1
  Captain hold no link: yes

  Origin: secondmate-prefix

## Done
EOF
  fakebin=$(make_fakebin "$home")
  PATH="$fakebin:$PATH" refresh_local_secondmate_ledgers "$home"
  summary="$mate/state/home-summary.json"
  jq '(.decisions_open, .queued) |= map(
        if .id == "mate-h1-decide"
        then del(.choices, .question, .reason_full, .title_full, .hold_reason_full,
                 .origin, .answers, .notes, .hold_set, .hold_reconciled, .report_path)
        else . end)' "$summary" > "$summary.tmp" && mv "$summary.tmp" "$summary"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    NET_LOG="$home/net.log" "$BEARINGS" --json)
  printf '%s' "$json" | jq -e --arg q "Decide H1 branch-prompt trim: $reason" '
    [.decisions_open[] | select(.id == "mate/mate-h1-decide")] | length == 1
      and (.[0].choices.options | map(.value) == ["yes","no"])
      and .[0].choices.no_link == true
      and .[0].question == $q
  ' >/dev/null || fail "an old-shape secondmate hold lost its backlog options, no-link, or question: $json"
  card=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot -)
  printf '%s' "$card" | jq -e '
    ([.captains_call[] | select(.key == "mate-h1-decide")] | length == 1
      and (.[0].options | map(.value) == ["yes","no"]))
    and ([(.cards_to_fix // [])[] | tostring | select(test("mate-h1-decide"))] | length == 0)
  ' >/dev/null || fail "an old-shape secondmate hold card still needs fixing: $card"
  pass "an old-shape secondmate hold reads its options and no-link from its backlog"
}

test_report_pointers_surface() {
  local home fakebin json
  home=$(make_home reports); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg p "$home/data/scout-x/report.md" '
    .reports | any(.[]; .id == "scout-x" and .path == $p)
  ' >/dev/null || fail "current scout report pointer must surface: $json"
  pass "current report pointers surface"
}

test_queued_item_prose_never_hides_it() {
  local home fakebin json
  home=$(make_home superseded); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | any(.[]; .id == "live-gate")) and (.gates | any(.[]; .id == "dead-gate"))
  ' >/dev/null || fail "queued body prose must not hide a gate from the default board: $json"
  json=$(run "$home" "$fakebin" --json --all-queued)
  printf '%s' "$json" | jq -e '
    (.gates | any(.[]; .id == "dead-gate"))
      and (.omitted | any(.reveal == "--all-queued") | not)
  ' >/dev/null || fail "--all-queued must not advertise a suppression that no longer exists: $json"
  pass "queued body prose never hides an item from the board"
}

# The collapsed captain-call contract: any due, unblocked captain-held task is
# Captain's Call whatever its kind; a date-deferred hold is a dated gate until
# due; deferral wording in the reason changes nothing, because only structured
# fields classify; and Recently Landed applies the shared delivery selector to
# Done rows.
test_collapsed_captain_call_deferral_and_landed() {
  local home fakebin json
  home=$(make_home collapsed-call)
  mkdir -p "$home/data"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] work-gate - Captain-gated ship work (repo: firstmate) (kind: ship) (hold: captain go needed) (hold-kind: captain)
- [ ] later-call - Deferred captain call (repo: firstmate) (kind: captain) (hold: revisit with the captain) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] due-call - Due captain call (repo: firstmate) (kind: captain) (hold: overdue captain choice) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] parked-call - Prose-parked captain call (repo: firstmate) (kind: ship) (hold: DEFERRED by captain revisit later) (hold-kind: captain)
- [ ] external-gate - Externally held work (repo: firstmate) (kind: ship) (hold: upstream release pending) (hold-kind: external)

## Done
- [x] answered-call - Answered captain question (repo: firstmate) (kind: captain) (done 2026-07-10) (hold: captain choice pending) (hold-kind: captain)
- [x] shipped-work - Ordinary landed work (repo: firstmate) (kind: ship) (merged 2026-07-10)
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "work-gate"))
      and (.decisions_open | any(.[]; .id == "due-call"))
      and (.decisions_open | any(.[]; .id == "later-call") | not)
      and (.decisions_open | any(.[]; .id == "parked-call"))
      and (.decisions_open | any(.[]; .id == "external-gate") | not)
      and (.gates | any(.[]; .id == "later-call" and (.reason | startswith("until 2026-08-01"))))
      and (.gates | any(.[]; .id == "work-gate") | not)
      and (.gates | any(.[]; .id == "parked-call") | not)
      and (.gates | any(.[]; .id == "external-gate"))
      and (.landed | any(.[]; .id == "shipped-work"))
      and (.landed | any(.[]; .id == "answered-call") | not)
      and (.omitted | any(.[]; .surface | startswith("captain holds bucketed blocked, dated, or aged")))
  ' >/dev/null || fail "the collapsed captain-call projection is wrong: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions --all-queued)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "parked-call"))
      and (.gates | any(.[]; .id == "parked-call") | not)
  ' >/dev/null || fail "--all-decisions must reveal the prose-deferred call: $json"
  pass "captain-held tasks of any kind reach Captain's Call, deferral is honored, and landed excludes answered calls"
}

test_undated_hold_phrasing_and_aging_projection() {
  local home mate fakebin json
  home=$(make_home undated-aging-proj)
  mate=$(fixture_mate_home "$home")
  mkdir -p "$home/data" "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  printf '# Firstmate fixture\n' > "$mate/AGENTS.md"
  printf 'aging-mate\n' > "$mate/.fm-secondmate-home"
  printf -- '- aging-mate - hold aging fixture (home: %s; scope: captain holds; projects: firstmate; added 2026-07-11)\n' \
    "$mate" > "$home/data/secondmates.md"
  fm_write_meta "$home/state/aging-mate.meta" \
    "kind=secondmate" "mode=secondmate" "harness=pi" "home=$mate" "projects=firstmate"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] mate-parked - Remote parked call (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] mate-blocked-parked - Remote blocked parked call blocked-by: missing-remote-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] mate-future-parked - Remote parked call for later (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] mate-due-parked - Remote parked call now due (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] mate-due-not-required - Remote moot call now due (repo: firstmate) (kind: captain) (hold: choose a remote route) (hold-kind: captain) (hold-until: 2026-07-11)
  NOT REQUIRED - the remote decision is moot.
- [ ] mate-aged - Remote aged call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a remote route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z

## Done
EOF
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] parked-hold - Parked style call (repo: firstmate) (kind: ship) (since 2026-07-10) (hold: not urgent) (hold-kind: captain)
- [ ] blocked-parked - Blocked parked call blocked-by: missing-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] future-parked - Parked style call for later (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] due-parked - Parked style call now due (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] due-superseded - Superseded call now due (repo: firstmate) (kind: captain) (hold: SUPERSEDED) (hold-kind: captain) (hold-until: 2026-07-11)
- [ ] aged-call - Aged genuine call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a sample route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z
- [ ] recent-call - Recent genuine call (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: choose a sample route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-call - Context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: choose whether to pursue this queued opportunity) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
  This is not urgent context, but the captain decision is current.
- [ ] contextual-not-urgent - Leading context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent but choose the route now) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-comma - Comma context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent, choose the launch route now) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] metadata-context - Metadata-like context is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: not urgent, priority: decide P1 or P2) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-opportunity - Leading opportunity is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: queued opportunity: choose whether to proceed) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] contextual-gated - Leading gate is not a deferral (repo: firstmate) (kind: captain) (since 2026-07-10) (hold: captain-gated decision needs current approval) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] reheld-current-call - Re-held genuine call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a current sample route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
  Current decision prose lists route north or route south.
  Resolution recorded by fm-captain-hold.
  Decision digest: historical-sample
  Resolution mode: released
  Captain decision:
  Not urgent at the time of the previous call.
- [ ] legacy-old-hold - Legacy unstamped hold (repo: firstmate) (kind: ship) (since 2026-06-01) (hold: choose a sample route) (hold-kind: captain)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "recent-call"))
      and (.decisions_open | any(.[]; .id == "due-parked"))
      and (.decisions_open | any(.[]; .id == "parked-hold"))
      and (.decisions_open | any(.[]; .id == "due-superseded"))
      and (.decisions_open | any(.[]; .id == "future-parked") | not)
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-not-required"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-future-parked") | not)
      and (.decisions_open | any(.[]; .id == "contextual-call"))
      and (.decisions_open | any(.[]; .id == "contextual-not-urgent"))
      and (.decisions_open | any(.[]; .id == "contextual-comma" and .summary == "Comma context is not a deferral: not urgent, choose the launch route now"))
      and (.decisions_open | any(.[]; .id == "metadata-context" and .summary == "Metadata-like context is not a deferral: not urgent, priority: decide P1 or P2"))
      and (.decisions_open | any(.[]; .id == "contextual-opportunity"))
      and (.decisions_open | any(.[]; .id == "contextual-gated"))
      and (.decisions_open | any(.[]; .id == "reheld-current-call"))
      and (.decisions_open | any(.[]; .id == "legacy-old-hold") | not)
      and (.decisions_open | any(.[]; .id == "aged-call") | not)
      and (.decisions_open | any(.[]; .id == "blocked-parked") | not)
      and (.gates | any(.[]; .id == "parked-hold") | not)
      and (.gates | any(.[]; .id == "blocked-parked" and .blocked_by == "missing-blocker"
                        and (.reason | startswith("blocked-by missing-blocker"))))
      and (.gates | any(.[]; .id == "future-parked" and .reason == "until 2026-08-01: parked"))
      and (.gates | any(.[]; .id == "due-parked") | not)
      and (.gates | any(.[]; .id == "due-superseded") | not)
      and (.gates | any(.[]; .id == "aged-call" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "legacy-old-hold" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "mate-parked") | not)
      and (.gates | any(.[]; .id == "mate-blocked-parked" and .owner == "aging-mate"
                        and .blocked_by == "missing-remote-blocker"))
      and (.gates | any(.[]; .id == "mate-future-parked" and .owner == "aging-mate" and .reason == "until 2026-08-01: parked"))
      and (.gates | any(.[]; .id == "mate-due-parked" and .owner == "aging-mate") | not)
      and (.gates | any(.[]; .id == "mate-due-not-required" and .owner == "aging-mate") | not)
      and (.gates | any(.[]; .id == "mate-aged" and .owner == "aging-mate" and (.reason | startswith("held 40d"))))
      and (.gates | any(.[]; .id == "recent-call") | not)
      and ([.decisions_open[].id, .gates[].id]
           | contains(["due-parked", "due-superseded", "future-parked", "parked-hold", "blocked-parked", "aged-call",
                       "aging-mate/mate-due-parked", "aging-mate/mate-due-not-required", "mate-future-parked",
                       "aging-mate/mate-parked", "mate-blocked-parked", "mate-aged"]))
      and (.omitted | any(.[]; .surface == "captain holds bucketed blocked, dated, or aged: 7"))
  ' >/dev/null || fail "structured buckets must decide Captain's Call placement: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "parked-hold"))
      and (.decisions_open | any(.[]; .id == "aged-call"))
      and (.decisions_open | any(.[]; .id == "due-parked"))
      and (.decisions_open | any(.[]; .id == "due-superseded"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-aged"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-due-not-required"))
      and (.decisions_open | any(.[]; .id == "blocked-parked"))
      and (.decisions_open | any(.[]; .id == "future-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-blocked-parked"))
      and (.decisions_open | any(.[]; .id == "aging-mate/mate-future-parked"))
      and (.decisions_open | any(.[]; .id == "recent-call"))
      and (.decisions_open | any(.[]; .id == "contextual-call"))
      and (.decisions_open | any(.[]; .id == "contextual-not-urgent"))
      and (.decisions_open | any(.[]; .id == "contextual-comma" and .summary == "Comma context is not a deferral: not urgent, choose the launch route now"))
      and (.decisions_open | any(.[]; .id == "metadata-context" and .summary == "Metadata-like context is not a deferral: not urgent, priority: decide P1 or P2"))
      and (.decisions_open | any(.[]; .id == "contextual-opportunity"))
      and (.decisions_open | any(.[]; .id == "contextual-gated"))
      and (.decisions_open | any(.[]; .id == "reheld-current-call"))
      and (.decisions_open | any(.[]; .id == "legacy-old-hold"))
      and (.gates | any(.[]; .id == "parked-hold" or .id == "aged-call" or .id == "legacy-old-hold"
          or .id == "due-superseded" or .id == "future-parked" or .id == "blocked-parked"
          or .id == "mate-parked" or .id == "mate-aged" or .id == "mate-due-parked"
          or .id == "mate-due-not-required" or .id == "mate-future-parked"
          or .id == "mate-blocked-parked") | not)
  ' >/dev/null || fail "--all-decisions must reveal every captain hold without duplicating its gate: $json"
  json=$(FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=50 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "aged-call"))
      and (.gates | any(.[]; .id == "aged-call") | not)
  ' >/dev/null || fail "raising the age threshold must restore an undated hold to Captain's Call: $json"
  pass "structured hold buckets decide Captain's Call, Charted Next, and the reveal"
}

test_blocked_deferred_hold_has_concrete_disclosure() {
  local home fakebin json
  home=$(make_home blocked-deferred-disclosure)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] only-blocked-parked - Blocked parked call blocked-by: missing-blocker (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-07-11)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | any(.id == "only-blocked-parked" and .blocked_by == "missing-blocker"
                  and (.reason | startswith("blocked-by missing-blocker"))))
      and (.omitted | any(.surface == "captain holds bucketed blocked, dated, or aged: 1"))
  ' >/dev/null || fail "a lone blocked deferred hold lacked its concrete disclosure: $json"
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "only-blocked-parked" and .verb == "captain-hold"))
      and (.gates | any(.id == "only-blocked-parked") | not)
  ' >/dev/null || fail "--all-decisions did not reveal a blocked deferred hold whose date had arrived: $json"
  pass "a blocked deferred hold stays gated when its date arrives and is revealed by --all-decisions"
}

test_revealed_deferred_holds_show_their_deferral_reason() {
  local home fakebin json
  home=$(make_home revealed-deferral-reason)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] reveal-blocked - Blocked parked call blocked-by: missing-blocker-1234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain)
- [ ] reveal-future - 1234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: parked) (hold-kind: captain) (hold-until: 2026-12-01)
- [ ] reveal-aged - Aged undated call (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z
- [ ] reveal-live - 123456789012345678901234567890123456789012345678901234567890 (repo: firstmate) (kind: captain) (hold: choose A) (hold-kind: captain)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-blocked"
      and (.summary | contains("blocked-by missing-blocker-1234567890123456789012345678901234567890"))))
  ' >/dev/null || fail "a revealed blocked hold must show its complete blocked-by identity: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-future" and (.summary | contains("until 2026-12-01"))))
  ' >/dev/null || fail "a revealed date-deferred hold must show its until date: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-aged" and (.summary | contains("held ") and contains("d: "))))
  ' >/dev/null || fail "a revealed aged hold must show its age: $json"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "reveal-live"
       and .summary == "123456789012345678901234567890123456789012345678901234567890: choose A"
       and (.summary | contains("blocked-by") or contains("until ") or contains("held ") | not)))
  ' >/dev/null || fail "a long-titled live call must remain complete and unannotated: $json"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[].id] == ["reveal-live"])
      and (.decisions_open[0].summary == "123456789012345678901234567890123456789012345678901234567890: choose A")
      and (.gates | any(.id == "reveal-blocked"))
      and (.gates | any(.id == "reveal-future"))
      and (.gates | any(.id == "reveal-aged"))
  ' >/dev/null || fail "the default board must keep deferred holds gated and show only the live call: $json"
  pass "revealed deferred holds display their deferral reason while live calls stay unannotated"
}

test_include_prs_is_the_only_fetch_path() {
  local home fakebin json
  home=$(make_home prs); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(run "$home" "$fakebin" --include-prs --json)
  # Now gh WAS called, exactly for pr list.
  grep -q '^gh pr list ' "$home/net.log" || fail "--include-prs must call gh pr list"
  printf '%s' "$json" | jq -e '
    .prs | startswith("checked")
  ' >/dev/null || fail "--include-prs must report checked PR state"
  printf '%s' "$json" | jq -e '
    .candidate_prs | any(.[]; .num == "9" and .task == "ship-task" and .checks == "passing" and .review == "APPROVED")
  ' >/dev/null || fail "candidate_prs must carry the fetched PR cross-referenced to its task: $json"
  pass "--include-prs is the only path that fetches, and it enriches correctly"
}

test_include_prs_maps_custom_branch_prefix_to_task() {
  local home fakebin json
  home=$(make_home custom-prefix); write_fixture "$home"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" \
    "worktree=$home/projects/ship-wt" \
    "project=firstmate" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "branch=fix/ship-task" \
    "pr=https://github.com/kunchenguid/firstmate/pull/9"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$NET_LOG"
if [ "${FAKE_GH_FAIL:-0}" = 1 ]; then exit 1; fi
cat <<'JSON'
[{"number":9,"title":"Ship the thing","url":"https://github.com/kunchenguid/firstmate/pull/9","headRefName":"fix/ship-task","reviewDecision":"APPROVED","mergeable":"MERGEABLE","statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]}]
JSON
SH
  chmod +x "$fakebin/gh"
  json=$(run "$home" "$fakebin" --include-prs --json)
  printf '%s' "$json" | jq -e '
    .candidate_prs | any(.[]; .num == "9" and .task == "ship-task")
  ' >/dev/null || fail "a PR on a custom (non-fm/) branch prefix must still map to its recorded task, not fall to '-': $json"
  pass "--include-prs maps a custom branch-prefix PR back to its recorded task"
}

test_partial_github_failure_degrades() {
  local home fakebin json rc
  home=$(make_home partial); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(FAKE_GH_FAIL=1 run "$home" "$fakebin" --include-prs --json); rc=$?
  expect_code 0 "$rc" "a PR-fetch failure must not crash the view"
  printf '%s' "$json" | jq -e '
    .schema == "fm-bearings.v1"
      and (.candidate_prs | length) == 0
      and (.prs | test("unavailable"))
      and (.in_flight | length) > 0
  ' >/dev/null || fail "on gh failure the view must still emit, with an unavailable note: $json"
  pass "a partial GitHub failure degrades gracefully"
}

test_perl_fallback_bounds_github_call() {
  local home fakebin toolbin cmd json started elapsed
  home=$(make_home perl-timeout); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  toolbin="$home/toolbin"
  mkdir -p "$toolbin"
  for cmd in bash dirname basename jq date sed git grep tail cut tr head sort wc perl sleep cat find mktemp rm mkdir chmod mv cp awk uname xargs; do
    ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  for cmd in shasum sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || continue
    ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  started=$(date +%s)
  # A BASH_ENV startup file could put a real glab back on PATH; drop it.
  json=$(env -u BASH_ENV PATH="$fakebin:$toolbin" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    FM_BEARINGS_PR_TIMEOUT=1 NET_LOG="$home/net.log" FAKE_GH_SLEEP=1 "$BEARINGS" --include-prs --json)
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] || fail "Perl fallback did not bound a stalled gh call (${elapsed}s)"
  printf '%s' "$json" | jq -e '.prs | test("unavailable")' >/dev/null \
    || fail "timed-out gh call did not fail soft: $json"
  pass "Perl fallback bounds stalled GitHub calls without coreutils timeout"
}

# Every open MR the captain authored reaches the snapshot with its full URL and
# one plain state line, Draft included, whatever the board shows of it: a queued
# row or a decision card naming it does not hide it, since the card goes once
# its decision is answered and the MR is still open.
test_include_mrs_lists_every_authored_mr() {
  local home fakebin json err
  home=$(make_home mrs); write_fixture "$home"
  # A queued row names !870 by its full reference; a decision card links the Draft !8.
  sed -i '/^## Queued/a\
- [ ] mr-870-follow - Land grp/app/aegis!870 (repo: aegis) (kind: ship)' \
    "$home/data/backlog.md"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" "worktree=$home/projects/ship-wt" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example.com/grp/app/aegis/-/merge_requests/8"
  printf 'needs-decision [key=merge]: merge the draft now?\n' >> "$home/state/ship-task.status"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  err="$home/mrs.err"
  json=$(run "$home" "$fakebin" --include-mrs --json 2>"$err") || fail "--include-mrs run failed: $(cat "$err")"
  grep -q "merge_requests?scope=created_by_me&state=opened" "$home/net.log" \
    || fail "--include-mrs must list the captain's open MRs: $(cat "$home/net.log")"
  grep -q -- '--hostname gitlab.example.com' "$home/net.log" || fail "glab must target the configured host"
  [ "$(grep -c 'merge_requests?scope=created_by_me' "$home/net.log")" = 1 ] \
    && [ "$(grep -c 'merge_requests?scope=all&state=opened&reviewer_id=393&' "$home/net.log")" = 1 ] \
    && [ "$(grep -c 'merge_requests?' "$home/net.log")" = 2 ] \
    || fail "one authored and one review list call per build: $(cat "$home/net.log")"
  printf '%s' "$json" | jq -e '.decisions_open | any(.id == "ship-task")' >/dev/null \
    || fail "the fixture must put the Draft MR task on a decision card: $json"
  printf '%s' "$json" | jq -e '
    (.open_mrs | map(.url)) == ["https://gitlab.example.com/grp/app/aegis/-/merge_requests/880",
                                "https://gitlab.example.com/grp/app/aegis/-/merge_requests/870",
                                "https://gitlab.example.com/grp/app/aegis/-/merge_requests/8"]
    and (.open_mrs[0] | .key == "mr-42-880" and .repo == "aegis" and .title == "Bump the dependencies"
         and .state == "mergeable, CI passing, 0 approvals, threads resolved, last activity 2026-07-11")
    and (.open_mrs[2].state == "draft, no CI run, 1 approval, threads open, last activity 2026-07-01")
    and (.mrs | startswith("checked"))
  ' >/dev/null || fail "open_mrs must list every authored MR with its state: $json"
  pass "--include-mrs lists every authored MR, Draft included, even when a card or row names it"
}

# An MR awaiting the captain's review that a task shows stays with that task: a
# decision card linking the MR its task meta records, or a queued row naming
# its full reference, covers it. Coverage is an exact URL or reference match.
test_include_mrs_covers_by_task_meta_and_reference() {
  local home fakebin json
  home=$(make_home mrs-meta); write_fixture "$home"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" "worktree=$home/projects/ship-wt" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example.com/grp/app/aegis/-/merge_requests/846"
  printf 'needs-decision [key=merge]: approve it now?\n' >> "$home/state/ship-task.status"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --json 2>/dev/null)
  printf '%s' "$json" | jq -e '(.open_mrs | map(.key)) == ["mr-42-880", "mr-42-870", "mr-7-8"]' >/dev/null \
    || fail "task meta pr= on a decision card must cover a review MR: $json"
  ! grep -q 'projects/42/merge_requests/846$' "$home/net.log" || fail "a covered MR needs no detail call"
  home=$(make_home mrs-ref); write_fixture "$home"
  sed -i '/^## Queued/a\
- [ ] mr-846-review - Review grp/app/aegis!846 (repo: aegis) (kind: ship)' "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --json 2>/dev/null)
  printf '%s' "$json" | jq -e '(.open_mrs | map(.key)) == ["mr-42-880", "mr-42-870", "mr-7-8"]' >/dev/null \
    || fail "a full reference on a queued row must cover a review MR: $json"
  pass "a review MR a task shows by URL or full reference stays with that task"
}

# MRs awaiting the captain's review are the captain's open MRs too: the snapshot
# asks GitLab who the captain is and lists the MRs they review next to the ones
# they authored, once each.
test_include_mrs_lists_mrs_awaiting_the_captains_review() {
  local home fakebin json err
  home=$(make_home mrs-review); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  err="$home/mrs.err"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --json 2>"$err") \
    || fail "--include-mrs run failed: $(cat "$err")"
  grep -q 'api --hostname gitlab.example.com user$' "$home/net.log" \
    || fail "the captain's GitLab id must come from the user call: $(cat "$home/net.log")"
  grep -q 'merge_requests?scope=all&state=opened&reviewer_id=393&' "$home/net.log" \
    || fail "the review list must ask for the captain's id: $(cat "$home/net.log")"
  printf '%s' "$json" | jq -e '
    (.open_mrs | map(.key)) == ["mr-42-846", "mr-42-880", "mr-42-870", "mr-7-8"]
    and (.open_mrs[0] | .repo == "aegis" and .title == "Teammate pricing change"
         and .url == "https://gitlab.example.com/grp/app/aegis/-/merge_requests/846"
         and (.state | startswith("needs approval")))
  ' >/dev/null || fail "an MR awaiting the captain's review must be listed once, beside their own: $json"
  pass "--include-mrs lists the MRs awaiting the captain's review beside their own"
}

# Someone else's MR the captain already reviewed waits on its author, and its
# state line says so; an unreviewed (first or re-requested) review still waits
# on the captain, the captain's own MR never names a wait owner, and a failed
# reviewers read keeps the plain state line rather than guessing one.
test_include_mrs_names_who_a_reviewed_mr_waits_on() {
  local home fakebin json st want
  home=$(make_home mrs-wait-owner); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  for st in reviewed:"you reviewed" requested_changes:"you requested changes" approved:"you approved"; do
    want="waiting on boyd.ebsworthy (${st#*:}), needs approval, "
    : > "$home/net.log"
    json=$(FAKE_GLAB_REVIEWER=1 FAKE_GLAB_REVIEW_STATE="${st%%:*}" run "$home" "$fakebin" --include-mrs --json 2>/dev/null) \
      || fail "--include-mrs run failed for ${st%%:*}"
    grep -q 'projects/42/merge_requests/846/reviewers$' "$home/net.log" \
      || fail "the snapshot must read the MR's reviewers: $(cat "$home/net.log")"
    printf '%s' "$json" | jq -e --arg want "$want" '
      ([.open_mrs[] | select(.key == "mr-42-846") | .state | startswith($want)] == [true])
      and ([.open_mrs[] | select(.key == "mr-42-880") | .state | startswith("mergeable")] == [true])
      and ([.open_mrs[].state | select(test("waiting on captain|waiting on you"))] == [])
    ' >/dev/null || fail "a ${st%%:*} review must name the author as the wait owner: $json"
  done
  for st in unreviewed fail ""; do
    json=$(FAKE_GLAB_REVIEWER=1 FAKE_GLAB_REVIEW_STATE="$st" run "$home" "$fakebin" --include-mrs --json 2>/dev/null) \
      || fail "--include-mrs run failed for '$st'"
    printf '%s' "$json" | jq -e '
      [.open_mrs[] | select(.key == "mr-42-846") | .state | startswith("needs approval")] == [true]
      and ([.open_mrs[].state | select(test("waiting on"))] == [])
    ' >/dev/null || fail "an unreviewed review or a failed reviewers read must name no wait owner ('$st'): $json"
  done
  pass "--include-mrs names the author an already reviewed MR waits on, and no one otherwise"
}

# Coverage follows what the view shows. A Done record or the tail of a status
# line that the underway row cuts short names an MR the board never shows, so it
# must not hide that review MR from the open-MR rows.
test_include_mrs_ignores_records_the_view_does_not_show() {
  local home fakebin json
  home=$(make_home mrs-unshown); write_fixture "$home"
  printf -- '- [x] mr-846-decision - Decide https://gitlab.example.com/grp/app/aegis/-/merge_requests/846 (repo: aegis) (kind: captain) (merged 2026-07-10)\n' \
    >> "$home/data/backlog.md"
  fm_write_meta "$home/state/aegis-wait.meta" \
    "window=firstmate:fm-aegis-wait" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  printf 'working: waiting on the release pipeline, the staging smoke run and the reviewer before the follow-up grp/app/aegis!846\n' \
    > "$home/state/aegis-wait.status"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --all-in-flight --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '
    ([.in_flight[] | select(.id == "aegis-wait") | .doing | select(test("grp/app/aegis!846") | not)] | length) == 1
  ' >/dev/null || fail "the fixture must cut the !846 reference off the underway row: $json"
  printf '%s' "$json" | jq -e '(.open_mrs | map(.key)) == ["mr-42-846", "mr-42-880", "mr-42-870", "mr-7-8"]' >/dev/null \
    || fail "a Done record or a cut-off status tail must not hide an open MR: $json"
  pass "an MR named only where the view does not show it still gets its own row"
}

# An underway row names the MR its task records (pr_url and "MR !N" in its
# doing), so that row covers a review MR; the captain's own MR stays listed.
test_include_mrs_an_underway_row_names_its_recorded_mr() {
  local home fakebin json
  home=$(make_home mrs-unnamed); write_fixture "$home"
  fm_write_meta "$home/state/ship-task.meta" \
    "window=firstmate:fm-ship-task" "worktree=$home/projects/ship-wt" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example.com/grp/app/aegis/-/merge_requests/846"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --all-in-flight --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "ship-task")
     | .pr_url == "https://gitlab.example.com/grp/app/aegis/-/merge_requests/846"
       and (.doing | startswith("MR !846: "))] == [true]
  ' >/dev/null || fail "an underway row must name the MR its task records: $json"
  printf '%s' "$json" | jq -e '(.open_mrs | map(.key)) == ["mr-42-880", "mr-42-870", "mr-7-8"]' >/dev/null \
    || fail "an underway row naming its own review MR must cover it: $json"
  pass "an underway row names its recorded MR and covers it"
}

# A wait on another task's MR names that MR but says nothing of its state, so
# it does not hide the MR: the MR keeps its own open-MR row.
test_include_mrs_lists_an_mr_another_row_only_waits_on() {
  local home fakebin json
  home=$(make_home mrs-wait); write_fixture "$home"
  fm_write_meta "$home/state/aegis-wait.meta" \
    "window=firstmate:fm-aegis-wait" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example.com/grp/app/aegis/-/merge_requests/999"
  printf 'working: waiting on MR grp/app/aegis!846 (https://gitlab.example.com/grp/app/aegis/-/merge_requests/846)\n' \
    > "$home/state/aegis-wait.status"
  record_claude_state "$home/state" aegis-wait idle
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_REVIEWER=1 run "$home" "$fakebin" --include-mrs --all-in-flight --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "aegis-wait") | .doing | test("grp/app/aegis!846")] == [true]
  ' >/dev/null || fail "the fixture must name !846 on the waiting row: $json"
  printf '%s' "$json" | jq -e '
    (.open_mrs | map(.key)) == ["mr-42-846", "mr-42-880", "mr-42-870", "mr-7-8"]
    and ([.open_mrs[] | select(.key == "mr-42-846") | .state | startswith("needs approval")] == [true])
  ' >/dev/null || fail "an MR another row only waits on must keep its own row and state: $json"
  pass "an MR another underway row only waits on keeps its own open-MR row"
}

# An Under way row names the MR its task works on and what it waits on in plain
# words; it never shows a raw current-state reading ("harness busy", "no
# current-state source available"). The MR comes from meta pr=, the backlog
# links, or the GitLab MR URL its status log names; a dated pause keeps its
# deadline. A captain-held task whose decision card has gone keeps its row.
test_underway_rows_name_the_mr_and_wait_in_plain_words() {
  local home fakebin json
  home=$(make_home underway-plain); write_fixture "$home"
  sed -i '/^## In flight/a\
- [ ] gl-busy - BCR flags (repo: aegis) (kind: ship) (since 2026-07-11)\
- [ ] gl-quiet - Review image (repo: aegis) (kind: ship) (since 2026-07-11)\
- [ ] gl-gone - Relay (repo: aegis) (kind: ship) (since 2026-07-11)\
- [ ] gl-review - Review https://gitlab.example.com/grp/app/aegis/-/merge_requests/821 (repo: aegis) (kind: scout) (since 2026-07-11) (hold: review answered, waiting on the author) (hold-kind: captain)' \
    "$home/data/backlog.md"
  fm_write_meta "$home/state/gl-busy.meta" \
    "window=firstmate:fm-gl-busy" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$home/state" gl-busy busy
  printf '%s\n' \
    'working: opened MR https://gitlab.example.com/grp/app/aegis/-/merge_requests/900' \
    'paused [at=2026-07-11T17:00:00Z] until 15:33Z: 13 review fixes pushed, waiting on CI' \
    > "$home/state/gl-busy.status"
  fm_write_meta "$home/state/gl-quiet.meta" \
    "window=firstmate:fm-gl-quiet" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$home/state/gl-gone.meta" \
    "window=firstmate:dead-gl-gone" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example.com/grp/app/aegis/-/merge_requests/878"
  printf 'paused: MR left under review\n' > "$home/state/gl-gone.status"
  fm_write_meta "$home/state/gl-review.meta" \
    "window=firstmate:fm-gl-review" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=scout" "mode=scout"
  record_claude_state "$home/state" gl-review idle
  printf 'paused: review posted, waiting on the author\n' > "$home/state/gl-review.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json) || fail "bearings run failed"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "gl-busy")
     | .pr_url == "https://gitlab.example.com/grp/app/aegis/-/merge_requests/900"
       and .doing == "MR !900: paused until 15:33Z: 13 review fixes pushed, waiting on CI"] == [true]
  ' >/dev/null || fail "a busy task must name its status-log MR and its dated wait: $json"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "gl-quiet") | .doing == "no update yet"] == [true]
  ' >/dev/null || fail "a task with no current-state source must say so in plain words: $json"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "gl-review")
     | .pr_url == "https://gitlab.example.com/grp/app/aegis/-/merge_requests/821"
       and (.doing | startswith("MR !821: paused - review posted"))] == [true]
  ' >/dev/null || fail "a captain-held review task with no card must keep its row naming its MR: $json"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "gl-gone")
     | .doing | startswith("MR !878: worker stopped; waits on a relaunch or cleanup (firstmate:dead-gl-gone) (last: ")]
    == [true]
  ' >/dev/null || fail "a task whose worker is gone must name its MR and the wait it leaves: $json"
  printf '%s' "$json" | jq -e '
    [.in_flight[].doing | select(test("harness busy|current-state source|state unknown|target gone"))] == []
  ' >/dev/null || fail "an Under way row must never show a raw current-state reading: $json"
  printf '%s' "$json" | jq -e '
    [.in_flight[] | select(.id == "gl-busy" or .id == "gl-gone") | {id, endpoint_live}] | sort_by(.id)
    == [{id: "gl-busy", endpoint_live: true}, {id: "gl-gone", endpoint_live: false}]
  ' >/dev/null || fail "an Under way row must say whether its endpoint is live: $json"
  pass "Under way rows name their MR and wait in plain words, never a raw current-state reading"
}

# The board payload built live (no --snapshot) asks the snapshot for the
# captain's open MRs, so the board shows them; FM_BEARINGS_BOARD_MR_CHECK=0
# turns that one GitLab call off.
test_live_board_payload_carries_the_open_mrs() {
  local home fakebin out
  home=$(make_home mrs-payload); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    FM_BEARINGS_BOARD_MR_CHECK=1 "$ROOT/bin/fm-bearings-board-payload.sh" 2>/dev/null) \
    || fail "the live payload failed"
  printf '%s' "$out" | jq -e '
    (.open_mrs | map(.url)) == ["https://gitlab.example.com/grp/app/aegis/-/merge_requests/880",
                                "https://gitlab.example.com/grp/app/aegis/-/merge_requests/870",
                                "https://gitlab.example.com/grp/app/aegis/-/merge_requests/8"]
    and (.open_mrs[0] | keys) == ["key","repo","state","title","url"]
    and ([.captains_call[] | select((.pr_url // "") | test("merge_requests"))] | length) == 0
  ' >/dev/null || fail "the live payload must list the open MRs as information rows: $out"
  : > "$home/net.log"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    FM_BEARINGS_BOARD_MR_CHECK=0 "$ROOT/bin/fm-bearings-board-payload.sh" 2>/dev/null) \
    || fail "the payload without the MR check failed"
  ! grep -q glab "$home/net.log" || fail "FM_BEARINGS_BOARD_MR_CHECK=0 must make no GitLab call: $(cat "$home/net.log")"
  printf '%s' "$out" | jq -e 'has("open_mrs") | not' >/dev/null || fail "no MR check, no open_mrs: $out"
  pass "a live board payload carries the open MRs unless the check is off"
}

# A live payload whose open-MR list the row cap cut carries how many it left
# out, so the board can say so; an uncut list carries 0.
test_live_board_payload_counts_open_mrs_past_the_cap() {
  local home fakebin out
  home=$(make_home mrs-payload-cut); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    FAKE_GLAB_MANY=13 FM_BEARINGS_MRS=11 FM_BEARINGS_BOARD_MR_CHECK=1 "$ROOT/bin/fm-bearings-board-payload.sh" 2>/dev/null) \
    || fail "the live payload failed"
  printf '%s' "$out" | jq -e '(.open_mrs | length) == 11 and .open_mrs_more == 2' >/dev/null \
    || fail "a cut list must carry the count it left out: $out"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    FAKE_GLAB_MANY=13 FM_BEARINGS_BOARD_MR_CHECK=1 "$ROOT/bin/fm-bearings-board-payload.sh" 2>/dev/null) \
    || fail "the live payload failed"
  printf '%s' "$out" | jq -e '(.open_mrs | length) == 13 and .open_mrs_more == 0' >/dev/null \
    || fail "an uncut list must carry 0 left out: $out"
  pass "a live board payload counts the open MRs the row cap left out"
}

# GitLab keeps an MR "opened" after its project is archived, and the list
# filter for that is not honoured everywhere, so the snapshot asks the project
# API once per project and drops an MR whose project is archived. A project it
# cannot read keeps its MRs: a failed check never hides a real MR.
test_include_mrs_drops_archived_project_mrs() {
  local home fakebin json
  home=$(make_home mrs-archived); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(run "$home" "$fakebin" --include-mrs --json 2>/dev/null) || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '
    ([.open_mrs[].url] | index("https://gitlab.example.com/grp/app/keeper/-/merge_requests/1")) == null
    and ([.open_mrs[].key] | index("mr-7-8")) != null
  ' >/dev/null || fail "an archived project's MR must be dropped and an unreadable project's kept: $json"
  [ "$(grep -c 'projects/619$' "$home/net.log")" = 1 ] || fail "one project call per project: $(cat "$home/net.log")"
  [ "$(grep -c 'projects/42$' "$home/net.log")" = 1 ] || fail "one project call per project: $(cat "$home/net.log")"
  ! grep -q 'projects/619/merge_requests' "$home/net.log" || fail "an archived project's MR needs no detail call"
  pass "an MR whose project is archived is dropped; an unreadable project keeps its MRs"
}

# Every MR the list shows gets its CI and approvals read, however many there
# are, while the reads stay bounded in parallelism.
test_include_mrs_reads_detail_for_every_listed_mr() {
  local home fakebin json max
  home=$(make_home mrs-many); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_MANY=13 FM_BEARINGS_MR_DETAIL_PARALLEL=3 run "$home" "$fakebin" --include-mrs --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '
    (.open_mrs | length) == 13
    and all(.open_mrs[]; .state | (contains("CI passing") and contains("1 approval")))
  ' >/dev/null || fail "every listed MR must carry its CI and approvals: $json"
  [ "$(grep -c 'projects/42/merge_requests/9[0-9]*$' "$home/net.log")" = 13 ] \
    && [ "$(grep -c 'projects/42/merge_requests/9[0-9]*/approvals$' "$home/net.log")" = 13 ] \
    || fail "one detail and one approvals call per listed MR: $(cat "$home/net.log")"
  max=$(sort -n "$home/net.log.concurrency" | tail -n 1)
  [ "$max" -gt 1 ] || fail "detail reads must run in parallel (max $max at once)"
  [ "$max" -le 9 ] || fail "at most 3 MRs (9 calls) may be read at once, saw $max"
  # A list longer than the kept rows reads only the rows it keeps.
  : > "$home/net.log"
  json=$(FAKE_GLAB_MANY=13 FM_BEARINGS_MRS=11 run "$home" "$fakebin" --include-mrs --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '(.open_mrs | length) == 11 and all(.open_mrs[]; .state | contains("CI passing"))' >/dev/null \
    || fail "every kept MR must carry its CI: $json"
  printf '%s' "$json" | jq -e '.open_mrs_total == 13 and (.mrs | contains("showing 11 of 13 open MR(s)"))' >/dev/null \
    || fail "a cut list must count the MRs it left out: $json"
  [ "$(grep -c 'projects/42/merge_requests/9[0-9]*$' "$home/net.log")" = 11 ] \
    || fail "only the kept MRs need a detail call: $(cat "$home/net.log")"
  pass "--include-mrs reads CI and approvals for every listed MR, a few at a time"
}

# The default row cap keeps more than 20 MRs, so a list of 23 (the count that
# once lost three MRs off the board) is shown whole and counted as uncut.
test_include_mrs_default_cap_keeps_23_mrs() {
  local home fakebin json
  home=$(make_home mrs-23); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FAKE_GLAB_MANY=23 run "$home" "$fakebin" --include-mrs --json 2>/dev/null) \
    || fail "--include-mrs run failed"
  printf '%s' "$json" | jq -e '(.open_mrs | length) == 23 and .open_mrs_total == 23 and (.mrs | contains("showing") | not)' \
    >/dev/null || fail "the default cap must keep all 23 MRs: $json"
  pass "--include-mrs keeps 23 MRs under the default row cap"
}

# Detail replies carry whole MR objects, so the map of every listed MR's detail
# can outgrow the kernel's limit on one command-line argument (128 KiB on
# Linux); the snapshot must still project it.
test_include_mrs_projects_a_detail_map_past_the_argument_limit() {
  local home fakebin json err
  home=$(make_home mrs-huge); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"; err="$home/err"
  json=$(FAKE_GLAB_MANY=13 FAKE_GLAB_PAD=20000 FM_BEARINGS_MR_DETAIL_PARALLEL=13 \
    run "$home" "$fakebin" --include-mrs --json 2>"$err") \
    || fail "--include-mrs run with a large detail map failed: $(cat "$err")"
  printf '%s' "$json" | jq -e '
    (.open_mrs | length) == 13
    and all(.open_mrs[]; .state | (contains("CI passing") and contains("1 approval")))
  ' >/dev/null || fail "every listed MR must carry its CI and approvals: $json"
  pass "--include-mrs projects a detail map larger than one command-line argument may be"
}

# A glab failure, a hang, a missing glab or no host never breaks the snapshot: the
# section is left out and one line says why.
test_include_mrs_failure_degrades() {
  local home fakebin toolbin cmd json err rc mode started
  home=$(make_home mrs-fail); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  err="$home/mrs.err"
  for mode in fail hang nohost; do
    : > "$home/net.log"; rc=0; started=$(date +%s)
    case "$mode" in
      nohost) json=$(FAKE_GLAB_NOHOST=1 run "$home" "$fakebin" --include-mrs --json 2>"$err") || rc=$? ;;
      *) json=$(FAKE_GLAB=$mode FM_BEARINGS_MR_TIMEOUT=1 run "$home" "$fakebin" --include-mrs --json 2>"$err") || rc=$? ;;
    esac
    [ "$rc" = 0 ] || fail "glab $mode must not fail the snapshot (rc=$rc): $(cat "$err")"
    [ $(( $(date +%s) - started )) -lt 20 ] || fail "glab $mode was not bounded"
    printf '%s' "$json" | jq -e '(has("open_mrs") | not) and (.mrs | startswith("unavailable"))' >/dev/null \
      || fail "glab $mode must leave open_mrs out: $json"
    [ "$(grep -c 'GitLab MRs unavailable' "$err")" = 1 ] || fail "glab $mode must log one line: $(cat "$err")"
  done
  # Without glab anywhere on PATH: only the tools the snapshot needs.
  rm "$fakebin/glab"
  toolbin="$home/toolbin"; mkdir -p "$toolbin"
  for cmd in bash dirname basename jq date sed git grep tail cut tr head sort wc perl sleep cat find mktemp rm mkdir chmod mv cp awk uname xargs timeout shasum sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || continue
    ln -s "$(command -v "$cmd")" "$toolbin/$cmd"
  done
  # A BASH_ENV startup file could put a real glab back on PATH; drop it.
  json=$(env -u BASH_ENV PATH="$fakebin:$toolbin" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    "$BEARINGS" --include-mrs --json 2>"$err") || fail "a missing glab must not fail the snapshot: $(cat "$err")"
  printf '%s' "$json" | jq -e '(has("open_mrs") | not) and (.mrs | test("glab not found"))' >/dev/null \
    || fail "a missing glab must leave open_mrs out: $json"
  pass "a glab failure, hang, missing host or missing glab leaves the MR section out"
}

write_large_fixture() {  # <home> <count>
  local home=$1 count=$2 i id
  : > "$home/data/backlog.md"
  printf '## Queued\n' >> "$home/data/backlog.md"
  i=1
  while [ "$i" -le "$count" ]; do
    id="dead-$i"
    mkdir -p "$home/projects/$id" "$home/data/$id"
    printf '# Report\n' > "$home/data/$id/report.md"
    printf -- '- [ ] gate-%s - Gate %s blocked-by: task-%s (repo: repo-%s) (kind: ship)\n' "$i" "$i" "$i" "$i" >> "$home/data/backlog.md"
    printf -- '- [ ] decision-%s - Decision %s (repo: repo-%s) (kind: captain) (hold: captain choice pending) (hold-kind: captain)\n' "$i" "$i" "$i" >> "$home/data/backlog.md"
    fm_write_meta "$home/state/$id.meta" \
      "window=firstmate:fm-$id" \
      "worktree=$home/projects/$id" \
      "project=repo-$i" \
      "harness=codex" \
      "kind=scout" \
      "mode=scout" \
      "pr=https://github.com/acme/repo-$i/pull/$i"
    printf 'needs-decision [key=q%s]: choose %s\n' "$i" "$i" > "$home/state/$id.status"
    i=$((i + 1))
  done
}

test_section_caps_and_expansion_flags() {
  local home fakebin json expanded
  home=$(make_home caps); write_large_fixture "$home" 5
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_IN_FLIGHT=2 FM_BEARINGS_DECISIONS=2 FM_BEARINGS_GATES=2 \
    FM_BEARINGS_REPORTS=2 FM_BEARINGS_RECORDED_PRS=2 FM_BEARINGS_UNHEALTHY=2 \
    run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight|length) == 2 and (.decisions_open|length) == 2 and (.gates|length) == 2
    and (.reports|length) == 2 and (.recorded_prs|length) == 2 and (.unhealthy_endpoints|length) == 2
    and ([.omitted[].surface] | index("in_flight showing 2 of 5") != null)
    and ([.omitted[].surface] | index("decisions_open showing 2 of 10") != null)
    and ([.omitted[].surface] | index("gates showing 2 of 5") != null)
    and ([.omitted[].surface] | index("reports showing 2 of 5") != null)
    and ([.omitted[].surface] | index("recorded_prs showing 2 of 5") != null)
    and ([.omitted[].surface] | index("unhealthy_endpoints showing 2 of 5") != null)
  ' >/dev/null || fail "section caps or counted omissions are wrong: $json"
  expanded=$(FM_BEARINGS_IN_FLIGHT=2 FM_BEARINGS_DECISIONS=2 FM_BEARINGS_GATES=2 \
    FM_BEARINGS_REPORTS=2 FM_BEARINGS_RECORDED_PRS=2 FM_BEARINGS_UNHEALTHY=2 \
    run "$home" "$fakebin" --json --all-in-flight --all-decisions --all-queued \
      --all-reports --all-recorded-prs --all-unhealthy)
  printf '%s' "$expanded" | jq -e '
    (.in_flight|length) == 5 and (.decisions_open|length) == 10 and (.gates|length) == 5
    and (.reports|length) == 5 and (.recorded_prs|length) == 5 and (.unhealthy_endpoints|length) == 5
  ' >/dev/null || fail "section expansion flags did not reveal full sets: $expanded"
  pass "all fleet-sized sections are capped with counted opt-in expansion"
}

# A held gate (an outside wait or a future date) is the only row naming what
# its task waits on, so --all-decisions never cuts it at the gate bound, and
# every gate carries its hold fields for the board. An in-flight row carries
# the PR or MR it works on, so the board can tell when it has merged.
test_held_gates_survive_the_bound_and_rows_carry_their_pr() {
  local home fakebin json
  home=$(make_home held-gate-bound)
  cat > "$home/data/backlog.md" <<'EOB'
## In flight

## Queued
- [ ] plain-1 - Plain one (repo: firstmate) (kind: ship)
- [ ] plain-2 - Plain two (repo: firstmate) (kind: ship)
- [ ] plain-3 - Plain three (repo: firstmate) (kind: ship)
- [ ] outside-wait - Outside wait (repo: firstmate) (kind: ship) (hold: blocked on DevOps: new CI service) (hold-kind: external)
- [ ] soak-gate - Soak gate (repo: firstmate) (kind: ship) (hold: soak gate) (hold-kind: external) (hold-until: 2026-11-26)

## Done
EOB
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_GATES=1 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '(.gates | length) == 1' >/dev/null \
    || fail "the default gate bound did not cut the gates: $json"
  json=$(FM_BEARINGS_GATES=1 run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$json" | jq -e '
    (.gates | any(.id == "outside-wait" and .hold_kind == "external"))
    and (.gates | any(.id == "soak-gate" and .hold_until == "2026-11-26"))
    and ([.gates[] | select((.hold_kind // "") == "" and (.hold_until // "") == "")] | length) == 1
    and ([.omitted[].surface] | index("gates showing 3 of 5") != null)
  ' >/dev/null || fail "--all-decisions cut a held gate or lost its hold fields: $json"
  home=$(make_home in-flight-pr-url); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "ship-task" and .pr_url == "https://github.com/kunchenguid/firstmate/pull/9"))
    and (.in_flight | any(.id == "scout-x" and .pr_url == null))
  ' >/dev/null || fail "an in-flight row did not carry its PR: $json"
  pass "held gates survive the gate bound and in-flight rows carry their PR"
}

test_pr_repository_cap_and_expansion() {
  local home fakebin json expanded
  home=$(make_home repo-caps); write_large_fixture "$home" 5
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(FM_BEARINGS_PR_REPOS=2 run "$home" "$fakebin" --include-prs --json)
  [ "$(grep -c '^gh pr list ' "$home/net.log")" = 2 ] || fail "default PR repository cap was not enforced"
  printf '%s' "$json" | jq -e '
    [.omitted[] | select(.surface == "PR repositories showing 2 of 5" and .reveal == "--all-pr-repos")] | length == 1
  ' >/dev/null || fail "PR repository truncation was not recorded: $json"
  : > "$home/net.log"
  expanded=$(FM_BEARINGS_PR_REPOS=2 run "$home" "$fakebin" --include-prs --all-pr-repos --json)
  [ "$(grep -c '^gh pr list ' "$home/net.log")" = 5 ] || fail "--all-pr-repos did not reveal every repository"
  printf '%s' "$expanded" | jq -e '.candidate_prs | length == 5' >/dev/null \
    || fail "expanded PR repository set did not enrich every repository: $expanded"
  pass "live PR enrichment caps repositories with counted expansion"
}

test_per_repository_pr_cap_is_disclosed() {
  local home fakebin json toon
  home=$(make_home pr-row-cap); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_PR_LIMIT=2 FAKE_GH_MANY=1 run "$home" "$fakebin" --include-prs --json)
  toon=$(FM_BEARINGS_PR_LIMIT=2 FAKE_GH_MANY=1 run "$home" "$fakebin" --include-prs)
  printf '%s' "$json" | jq -e '
    (.candidate_prs | length) == 2
    and (.prs | test("2 shown, at least 3 open; capped in 1 repo"))
    and ([.omitted[] | select(.surface == "candidate_prs showing 2 of at least 3; capped in 1 repo(s)" and .reveal == "raise FM_BEARINGS_PR_LIMIT")] | length) == 1
  ' >/dev/null || fail "per-repository PR truncation was not disclosed: $json"
  assert_contains "$toon" 'candidate_prs showing 2 of at least 3' "TOON did not preserve PR truncation disclosure"
  pass "per-repository open-PR caps are disclosed with an expansion knob"
}

install_failing_jq() {  # <fakebin> <model|toon>
  local fakebin=$1 phase=$2 real
  real=$(command -v jq)
  cat > "$fakebin/jq" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'def trunc'*) [ "$phase" = model ] && exit 9 ;;
  *'def q:'*) [ "$phase" = toon ] && exit 9 ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$fakebin/jq"
}

test_projection_and_toon_fail_closed() {
  local home fakebin out err rc
  home=$(make_home fail-closed); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  install_failing_jq "$fakebin" model
  err="$home/model.err"
  out=$(run "$home" "$fakebin" --json 2> "$err"); rc=$?
  [ "$rc" -ne 0 ] || fail "projection failure exited successfully"
  [ -z "$out" ] || fail "projection failure emitted output"
  grep -F 'projection failed' "$err" >/dev/null || fail "projection failure lacked a diagnostic"
  install_failing_jq "$fakebin" toon
  err="$home/toon.err"
  out=$(run "$home" "$fakebin" 2> "$err"); rc=$?
  [ "$rc" -ne 0 ] || fail "TOON rendering failure exited successfully"
  [ -z "$out" ] || fail "TOON rendering failure emitted output"
  grep -F 'TOON rendering failed' "$err" >/dev/null || fail "TOON failure lacked a diagnostic"
  pass "projection and TOON rendering failures exit nonzero with diagnostics"
}

# The Lavish-103 defect, end to end: a COMPLETED scout that raised a decision and
# then finished (done), whose report body reads like that decision, must surface as
# a report POINTER only - never in decisions_open. Report prose must never open or
# reopen a pending decision; only the keyed durable state does.
test_completed_scout_report_not_pending() {
  local home fakebin json
  home=$(make_home completed-scout); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  mkdir -p "$home/projects/lav-wt" "$home/data/lavish-103"
  fm_write_meta "$home/state/lavish-103.meta" \
    "window=firstmate:fm-lavish-103" \
    "worktree=$home/projects/lav-wt" \
    "project=firstmate" \
    "harness=codex" \
    "kind=scout" \
    "mode=scout"
  printf 'needs-decision: adopt approach A or B for Lavish issue 103\n' > "$home/state/lavish-103.status"
  printf 'done: report ready at data/lavish-103/report.md\n' >> "$home/state/lavish-103.status"
  printf '# Lavish 103\nThe open question is whether to adopt approach A or B; this needs a captain decision.\n' > "$home/data/lavish-103/report.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "lavish-103") | not)
      and (.reports | any(.[]; .id == "lavish-103"))
  ' >/dev/null || fail "completed scout must be a report pointer, never a pending decision: $json"
  pass "a completed scout with decision-like report prose is a pointer, not pending"
}

# Recently Landed must include merges a secondmate managed. Those completion records
# live in the secondmate home's OWN backlog, not the main one, so the projection must
# roll them up. Local, deterministic, no GitHub call.
test_landed_includes_secondmate_home_merges() {
  local home fakebin json
  home=$(make_home mate-landed); write_fixture "$home"
  fakebin=$(make_fakebin "$home"); : > "$home/net.log"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.landed | any(.[]; .id == "mate-landed" and (.artifact | test("/pull/50"))))
      and (.landed | any(.[]; .id == "done-a"))
  ' >/dev/null || fail "landed must merge secondmate-home Done with main-home Done: $json"
  # Still zero network on this default path.
  [ ! -s "$home/net.log" ] || fail "landed roll-up must make no gh/gh-axi call, got: $(cat "$home/net.log")"
  pass "landed includes secondmate-managed merges alongside main-home merges"
}

# Recently Landed accepts only the artifact owned by a row's task kind and
# completion path. Answered captain questions are the negative boundary.
test_landed_accepts_only_kind_owned_delivery_artifacts() {
  local home fakebin json main_backlog report_path report_pr
  local keyword_report shipping_report fleet_json created_kind failures=''
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the landed-selector regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real backlog mutations this regression needs are refused"
    return 0
  }
  home=$(make_home kind-owned-landed)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  main_backlog="$home/data/backlog.md"

  "$TASKS_AXI_BIN" add answered-question \
    "Decide whether https://github.com/o/r/pull/7 may merge" --kind ship \
    --repo firstmate --file "$main_backlog" >/dev/null \
    || fail "could not create the answered captain question"
  run_captain "$home" "$fakebin" hold answered-question \
    --reason "captain route choice pending" >/dev/null \
    || fail "could not hold the answered captain question"
  printf 'Choose route north.\n' > "$home/question-answer.txt"
  run_captain "$home" "$fakebin" answer answered-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the answered captain question"

  run_captain "$home" "$fakebin" hold created-local-question \
    --title "Choose local main" --reason "captain local route pending" >/dev/null \
    || fail "could not create the local-only captain question"
  created_kind=$("$TASKS_AXI_BIN" show created-local-question --full --file "$main_backlog" \
    | sed -n 's/^  kind: *//p' | head -1)
  run_captain "$home" "$fakebin" answer created-local-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the local-only captain question"

  "$TASKS_AXI_BIN" add legacy-local-question "Choose local main" \
    --repo firstmate --file "$main_backlog" >/dev/null \
    || fail "could not create the legacy kindless captain question"
  run_captain "$home" "$fakebin" hold legacy-local-question \
    --reason "captain legacy local route pending" >/dev/null \
    || fail "could not hold the legacy kindless captain question"
  run_captain "$home" "$fakebin" answer legacy-local-question \
    --decision-file "$home/question-answer.txt" >/dev/null \
    || fail "could not close the legacy kindless captain question"

  keyword_report="data/keyword-scout/report.md"
  shipping_report="data/shipping-scout/report.md"
  mkdir -p "$home/data/keyword-scout" "$home/data/shipping-scout"
  printf '# Keyword scout\n' > "$home/$keyword_report"
  printf '# Shipping scout\n' > "$home/$shipping_report"
  "$TASKS_AXI_BIN" add keyword-scout "SCOUT parser keywords" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the canonical keyword scout"
  "$TASKS_AXI_BIN" 'done' keyword-scout --report "$keyword_report" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the canonical keyword scout"
  "$TASKS_AXI_BIN" add keyword-local "SHIP keyword local main" --kind ship \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the canonical keyword local delivery"
  "$TASKS_AXI_BIN" 'done' keyword-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the canonical keyword local delivery"
  "$TASKS_AXI_BIN" add noted-local "Land the local-only change" --kind ship \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the recorded-note local delivery"
  "$TASKS_AXI_BIN" 'done' noted-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the recorded-note local delivery"
  "$TASKS_AXI_BIN" add legacy-noted-local "Complete the legacy work" \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the kindless local delivery"
  "$TASKS_AXI_BIN" 'done' legacy-noted-local --note "local main" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the kindless local delivery"
  "$TASKS_AXI_BIN" add shipping-scout "SHIPPING parser boundary" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the longer-word scout"
  "$TASKS_AXI_BIN" 'done' shipping-scout --report "$shipping_report" \
    --file "$main_backlog" >/dev/null \
    || fail "could not complete the longer-word scout"
  "$TASKS_AXI_BIN" add discarded-scout "Discarded investigation" --kind scout \
    --repo firstmate --start --file "$main_backlog" >/dev/null \
    || fail "could not create the discarded scout"
  "$TASKS_AXI_BIN" 'done' discarded-scout --note "discarded" \
    --file "$main_backlog" >/dev/null \
    || fail "could not record the discarded scout outcome"

  report_path="data/reported-scout/report.md"
  report_pr="https://github.com/o/r/pull/8"
  mkdir -p "$home/data/reported-scout"
  printf '# Reported scout\n' > "$home/$report_path"
  cat >> "$main_backlog" <<EOF
- [x] done-pr-nondelivery - Closed without merge https://github.com/o/r/pull/5 (repo: firstmate) (kind: ship) (done 2026-07-12)
- [x] scout-pr-no-report - Scout without report https://github.com/o/r/pull/6 (repo: firstmate) (kind: scout) (merged 2026-07-12)
- [x] ship-reported-path - Ship naming data/ship-reported-path/report.md (repo: firstmate) (kind: ship) (reported 2026-07-12)
- [x] reported-scout - Report with $report_pr context $report_path (repo: firstmate) (kind: scout) (reported 2026-07-12)
- [x] local-delivery - Local with https://github.com/o/r/pull/9 context local main (repo: firstmate) (kind: ship) (done 2026-07-12)
EOF

  : > "$home/net.log"
  fleet_json=$(PATH="$fakebin:$PATH" FM_HOME="$home" \
    FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "Fleet snapshot failed for canonical kind keywords"
  printf '%s' "$fleet_json" | jq -e '
    (.backlog.records | any(.id == "keyword-scout" and .kind == "scout"))
      and (.backlog.records | any(.id == "keyword-local" and .kind == "ship"))
      and (.backlog.records | any(.id == "shipping-scout" and .kind == "scout"))
  ' >/dev/null || failures="${failures}canonical or explicit task kind was lost; "
  json=$(run "$home" "$fakebin" --json --all-landed) \
    || fail "Bearings failed for captain-approved deliveries"
  [ "$created_kind" = captain ] \
    || failures="${failures}wrapper-created call kind was ${created_kind:-absent}; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "answered-question") | not' >/dev/null \
    || failures="${failures}PR-naming captain answer was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "created-local-question") | not' >/dev/null \
    || failures="${failures}wrapper-created local answer was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "legacy-local-question") | not' >/dev/null \
    || failures="${failures}legacy kindless local answer was listed; "
  # At the base commit the generic Done-row selector publishes this PR-naming
  # row, so this exclusion assertion fails when the selector fix is absent.
  printf '%s' "$json" | jq -e '.landed | any(.id == "done-pr-nondelivery") | not' >/dev/null \
    || failures="${failures}non-merged PR row was listed; "
  # At the base commit a scout can fall through to its pull request, so this
  # exclusion assertion fails when report ownership is not enforced.
  printf '%s' "$json" | jq -e '.landed | any(.id == "scout-pr-no-report") | not' >/dev/null \
    || failures="${failures}reportless scout PR was listed; "
  printf '%s' "$json" | jq -e '.landed | any(.id == "discarded-scout") | not' >/dev/null \
    || failures="${failures}discarded scout was listed as delivered; "
  "$TASKS_AXI_BIN" show discarded-scout --full --file "$main_backlog" \
    | grep -Fxq '  body: discarded' \
    || failures="${failures}discarded scout note was not retained in backlog; "
  # At the base commit a ship can fall through to a report path, so this
  # exclusion assertion fails when artifact-kind ownership is not enforced.
  printf '%s' "$json" | jq -e '.landed | any(.id == "ship-reported-path") | not' >/dev/null \
    || failures="${failures}reported ship row was listed; "
  # At the base commit pull-request links render ahead of report links, so this
  # artifact assertion fails by receiving report_pr instead of report_path.
  printf '%s' "$json" | jq -e --arg report_path "$report_path" \
    '.landed | any(.id == "reported-scout" and .artifact == $report_path)' >/dev/null \
    || failures="${failures}reported scout artifact was missing; "
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "local-delivery" and .artifact == "local main")' >/dev/null \
    || failures="${failures}local-only artifact was missing; "
  printf '%s' "$json" | jq -e --arg report "$keyword_report" \
    '.landed | any(.id == "keyword-scout" and .artifact == $report)' >/dev/null \
    || failures="${failures}canonical keyword scout was missing; "
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "keyword-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}canonical keyword local delivery was missing; "
  # tasks-axi records `done --note` as an indented body line, so this artifact
  # assertion fails whenever the note is read from the row title alone.
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "noted-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}recorded-note local delivery artifact was missing; "
  # A kindless row records the same landing, so reading the note from the body
  # must not cost it the section it reached while that note went unparsed.
  printf '%s' "$json" | jq -e \
    '.landed | any(.id == "legacy-noted-local" and .artifact == "local main")' >/dev/null \
    || failures="${failures}kindless local delivery was missing; "
  printf '%s' "$json" | jq -e --arg report "$shipping_report" \
    '.landed | any(.id == "shipping-scout" and .artifact == $report)' >/dev/null \
    || failures="${failures}longer-word explicit scout kind was lost; "
  [ -z "$failures" ] || fail "$failures$json"
  [ ! -s "$home/net.log" ] \
    || fail "kind-owned landed selection made a network call: $(cat "$home/net.log")"
  pass "landed accepts only kind-owned delivery artifacts while answered questions stay out"
}

test_kind_fallback_matches_tasks_axi_word_boundaries() {
  local home fakebin id title kind producer_kind fleet_json json
  [ -n "$TASKS_AXI_BIN" ] || fail "tasks-axi is required for the kind-boundary regression"
  fm_tasks_axi_compatible || {
    echo "skip: installed tasks-axi predates ${FM_TASKS_AXI_MIN}, so the real backlog mutations this regression needs are refused"
    return 0
  }
  home=$(make_home kind-word-boundaries)
  fakebin=$(make_fakebin "$home")
  : > "$home/net.log"
  : > "$home/expected.jsonl"
  while IFS='|' read -r id title kind; do
    "$TASKS_AXI_BIN" add "$id" "$title" --start --file "$home/data/backlog.md" >/dev/null \
      || fail "could not create keyword fixture $id"
    "$TASKS_AXI_BIN" 'done' "$id" --report "data/$id/report.md" \
      --file "$home/data/backlog.md" >/dev/null || fail "could not complete keyword fixture $id"
    producer_kind=$("$TASKS_AXI_BIN" show "$id" --full --file "$home/data/backlog.md" \
      | sed -n 's/^  kind: *//p' | head -1)
    [ "$producer_kind" = "${kind/-/task}" ] || fail "tasks-axi kind differs for $title: $producer_kind"
    jq -cn --arg id "$id" --arg kind "$kind" \
      '{id:$id,kind:(if $kind == "-" then null else $kind end)}' >> "$home/expected.jsonl"
  done <<'EOF'
scout-colon|SCOUT: investigate regression|scout
scout-unicode|SCOUTé investigate|scout
scout-longer|SCOUTING investigate|-
scout-underscore|SCOUT_investigate|-
scout-digit|SCOUT7 investigate|-
scout-lowercase|scout: investigate|-
scout-nonleading|Investigate SCOUT: regression|-
ship-colon|SHIP: implement|ship
ship-unicode|SHIPé implement|ship
ship-longer|SHIPPING implement|-
EOF
  fleet_json=$(PATH="$fakebin:$PATH" FM_HOME="$home" NET_LOG="$home/net.log" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "keyword fleet snapshot failed"
  printf '%s' "$fleet_json" | jq -e --slurpfile expected "$home/expected.jsonl" \
    '(.backlog.records | length) == ($expected | length)' >/dev/null \
    || fail "producer fixture rows were archived before comparison"
  printf '%s' "$fleet_json" | jq -e --slurpfile expected "$home/expected.jsonl" '
    (.backlog.records | map({id,kind}) | sort_by(.id)) == ($expected | sort_by(.id))
  ' >/dev/null || fail "snapshot kinds differ from tasks-axi word boundaries: $fleet_json"
  json=$(run "$home" "$fakebin" --json --all-landed) || fail "keyword bearings failed"
  printf '%s' "$json" | jq -e --slurpfile expected "$home/expected.jsonl" '
    (.landed | map({id,artifact}) | sort_by(.id)) ==
      ($expected | map(select(.kind == "scout") | {id,artifact:("data/" + .id + "/report.md")}) | sort_by(.id))
  ' >/dev/null || fail "keyword scout deliveries differ from producer kinds: $json"
  [ ! -s "$home/net.log" ] || fail "keyword projection made a network call"
  pass "kind fallback matches tasks-axi word boundaries and preserves scout deliveries"
}

test_landed_preserves_kindless_v1_summary_reports() {
  local parent fakebin remote_home json freshness epoch=1100
  parent=$(make_home kindless-v1-reports)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  jq '
    .landed = [
      {id:"legacy-report",title:"Scout report",report_path:"data/scout/report.md",completion:{verb:"reported",date:"2026-09-01"}},
      {id:"legacy-pr",title:"Merged change",report_path:"data/scout/report.md",pr_url:"https://github.com/o/r/pull/1",completion:{verb:"merged",date:"2026-09-01"}},
      {id:"legacy-local",title:"Local delivery",report_path:"data/scout/report.md",local_note:"local main",completion:{verb:"done",date:"2026-09-01"}}
    ] | .counts.landed = (.landed | length)
  ' "$remote_home/state/home-summary.json" > "$remote_home/state/legacy-summary.json"
  mv "$remote_home/state/legacy-summary.json" "$remote_home/state/home-summary.json"
  for freshness in fresh cached; do
    json=$(run_remote_ledger_bearings "$parent" "$fakebin" "$epoch") \
      || fail "kindless v1 summary bearings failed"
    printf '%s' "$json" | jq -e --arg freshness "$freshness" '
      (.secondmates | any(.id == "ledger-1" and .freshness == $freshness))
      and (.landed | map({id,artifact,owner}) | sort_by(.id)) == [
        {id:"legacy-local",artifact:"local main",owner:"ledger-1"},
        {id:"legacy-pr",artifact:"https://github.com/o/r/pull/1",owner:"ledger-1"},
        {id:"legacy-report",artifact:"data/scout/report.md",owner:"ledger-1"}
      ]
    ' >/dev/null || fail "kindless v1 $freshness artifacts were lost: $json"
    rm -f "$remote_home/state/home-summary.json"
    epoch=1200
  done
  pass "kindless v1 summaries retain report artifacts from fresh and cached ledgers"
}

test_landed_default_balances_dominant_and_sparse_homes() {
  local home dominant sparse_a sparse_b sparse_c fakebin json i actual expected
  home=$(make_home landed-balanced-default)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  dominant=$(make_landed_secondmate "$home" dominant)
  sparse_a=$(make_landed_secondmate "$home" sparse-a)
  sparse_b=$(make_landed_secondmate "$home" sparse-b)
  sparse_c=$(make_landed_secondmate "$home" sparse-c)
  i=1
  while [ "$i" -le 12 ]; do
    append_landed_row "$dominant" "$(printf 'dominant-landed-%02d' "$i")" \
      "$(printf 'Dominant landed %02d' "$i")" "$(printf '2026-07-%02d' "$((31 - i))")"
    i=$((i + 1))
  done
  i=1
  while [ "$i" -le 2 ]; do
    append_landed_row "$sparse_a" "$(printf 'sparse-a-landed-%02d' "$i")" \
      "$(printf 'Sparse A landed %02d' "$i")" "$(printf '2026-07-%02d' "$((12 - i))")"
    append_landed_row "$sparse_b" "$(printf 'sparse-b-landed-%02d' "$i")" \
      "$(printf 'Sparse B landed %02d' "$i")" "$(printf '2026-07-%02d' "$((10 - i))")"
    append_landed_row "$sparse_c" "$(printf 'sparse-c-landed-%02d' "$i")" \
      "$(printf 'Sparse C landed %02d' "$i")" "$(printf '2026-07-%02d' "$((8 - i))")"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='dominant/dominant-landed-01
sparse-a/sparse-a-landed-01
sparse-b/sparse-b-landed-01
sparse-c/sparse-c-landed-01
dominant/dominant-landed-02
sparse-a/sparse-a-landed-02'
  [ "$actual" = "$expected" ] || fail "default landed selection was not balanced across homes: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 6
      and ([.landed[].owner] | unique | length) == 4
      and ([.omitted[].surface] | any(test("landed showing 6 of 12")))
  ' >/dev/null || fail "balanced landed default did not preserve cap disclosure: $json"
  pass "default landed selection balances one dominant home with sparse homes"
}

test_landed_default_refills_capacity_after_sparse_homes_exhaust() {
  local home dominant sparse fakebin json actual expected i
  home=$(make_home landed-sparse-refill)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  dominant=$(make_landed_secondmate "$home" dominant)
  sparse=$(make_landed_secondmate "$home" sparse)
  i=1
  while [ "$i" -le 5 ]; do
    append_landed_row "$dominant" "$(printf 'dominant-landed-%02d' "$i")" \
      "$(printf 'Dominant landed %02d' "$i")" "$(printf '2026-07-%02d' "$((20 - i))")"
    i=$((i + 1))
  done
  append_landed_row "$sparse" sparse-landed-01 "Sparse landed 01" 2026-07-01
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='dominant/dominant-landed-01
sparse/sparse-landed-01
dominant/dominant-landed-02
dominant/dominant-landed-03
dominant/dominant-landed-04
dominant/dominant-landed-05'
  [ "$actual" = "$expected" ] || fail "sparse homes wasted landed capacity: $actual"
  pass "landed selection refills capacity after sparse homes exhaust"
}

test_landed_default_uses_deterministic_home_order_when_homes_exceed_cap() {
  local home mate fakebin json actual expected i id
  home=$(make_home landed-home-order)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 8 ]; do
    id=$(printf 'home-%02d' "$i")
    mate=$(make_landed_secondmate "$home" "$id")
    append_landed_row "$mate" "$id-landed-01" "$id landed 01" 2026-07-10
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='home-01/home-01-landed-01
home-02/home-02-landed-01
home-03/home-03-landed-01
home-04/home-04-landed-01
home-05/home-05-landed-01
home-06/home-06-landed-01'
  [ "$actual" = "$expected" ] || fail "landed home-order tie was not deterministic: $actual"
  printf '%s' "$json" | jq -e '
    ([.omitted[].surface] | any(test("landed showing 6 of 8")))
  ' >/dev/null || fail "more-homes-than-cap omission was not disclosed: $json"
  pass "landed selection uses deterministic home order when homes exceed the cap"
}

test_landed_default_preserves_internal_order_for_ties() {
  local home tie_a tie_b fakebin json actual expected
  home=$(make_home landed-ties)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  tie_a=$(make_landed_secondmate "$home" tie-a)
  tie_b=$(make_landed_secondmate "$home" tie-b)
  append_landed_row "$tie_b" tie-b-a "Tie B A" 2026-07-10
  append_landed_row "$tie_b" tie-b-z "Tie B Z" 2026-07-10
  append_landed_row "$tie_a" tie-a-a "Tie A A" 2026-07-10
  append_landed_row "$tie_a" tie-a-z "Tie A Z" 2026-07-10
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='tie-a/tie-a-z
tie-b/tie-b-z
tie-a/tie-a-a
tie-b/tie-b-a'
  [ "$actual" = "$expected" ] || fail "landed tie ordering changed: $actual"
  pass "landed selection preserves deterministic home and internal tie ordering"
}

test_landed_default_handles_no_landed_items() {
  local home fakebin json
  home=$(make_home landed-empty)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.landed | length) == 0
      and ([.omitted[].surface] | any(test("landed")) | not)
  ' >/dev/null || fail "empty landed set was not handled cleanly: $json"
  pass "landed selection handles no landed items"
}

test_all_landed_keeps_complete_global_order() {
  local home alpha beta fakebin json actual expected
  home=$(make_home landed-all-order)
  : > "$home/data/secondmates.md"
  printf '## Done\n' > "$home/data/backlog.md"
  alpha=$(make_landed_secondmate "$home" alpha)
  beta=$(make_landed_secondmate "$home" beta)
  append_landed_row "$alpha" alpha-old "Alpha old" 2026-07-01
  append_landed_row "$alpha" alpha-new "Alpha new" 2026-07-09
  append_landed_row "$beta" beta-new "Beta new" 2026-07-10
  append_landed_row "$beta" beta-mid "Beta mid" 2026-07-05
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_LANDED=1 run "$home" "$fakebin" --json --all-landed)
  actual=$(printf '%s' "$json" | jq -r '.landed[] | "\(.owner)/\(.id)"')
  expected='beta/beta-new
alpha/alpha-new
beta/beta-mid
alpha/alpha-old'
  [ "$actual" = "$expected" ] || fail "--all-landed global order changed: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 4
      and ([.omitted[].surface] | any(test("landed|snapshot layer")) | not)
  ' >/dev/null || fail "--all-landed no longer revealed the complete landed set: $json"
  pass "--all-landed keeps the complete global landed output"
}

# The roll-up stays bounded: a per-home cap and an overall cap, both disclosed in
# omitted[], with --all-landed as the counted expansion knob. This also covers the
# previously-silent main-home landed truncation.
test_landed_bounded_and_disclosed() {
  local home mate fakebin json i expected actual
  home=$(make_home mate-landed-caps); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  {
    printf '## In flight\n'
    printf '%s\n\n' '- [ ] mate - Decide subscription order (repo: firstmate) (kind: ship) (since 2026-07-11)'
    printf '## Done\n'
  } > "$mate/data/backlog.md"
  i=1
  while [ "$i" -le 12 ]; do
    printf -- '- [x] mate-landed-%02d - Secondmate fix %02d (repo: firstmate) (kind: ship) (merged 2026-06-%02d)\n' \
      "$i" "$i" "$((13 - i))" >> "$mate/data/backlog.md"
    i=$((i + 1))
  done
  fakebin=$(make_fakebin "$home")
  json=$(FM_BEARINGS_LANDED=20 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.landed[].id | select(startswith("mate-landed-"))] | length) == 10
      and ([.omitted[].surface] | any(test("snapshot layer")))
  ' >/dev/null || fail "default landed path must retain and disclose the snapshot per-home cap: $json"
  json=$(FM_BEARINGS_LANDED=1 run "$home" "$fakebin" --json --all-landed)
  expected=done-a
  i=1
  while [ "$i" -le 12 ]; do
    expected="$expected
$(printf 'mate-landed-%02d' "$i")"
    i=$((i + 1))
  done
  expected=$(printf '%s\n' "$expected" | LC_ALL=C sort)
  actual=$(printf '%s' "$json" | jq -r '.landed[].id' | LC_ALL=C sort)
  [ "$actual" = "$expected" ] || fail "--all-landed returned wrong identities: $actual"
  printf '%s' "$json" | jq -e '
    (.landed | length) == 13
      and ([.omitted[].surface] | any(test("landed|snapshot layer")) | not)
  ' >/dev/null || fail "--all-landed must reveal the exact full landed set: $json"
  pass "landed stays bounded with per-home + overall caps and omitted[] disclosure"
}

# Bearings projects authoritative structured state rather than inventing return
# policy. A live blocked child remains a live in-flight record with state=blocked
# and an open blocker; it must never be converted into a queued `gates` record.
# The return-catch-up owner prevents this state from reaching ordinary rendering
# during an away return, while this test pins Bearings' own projection boundary.
test_live_blocker_is_not_charted_queue_work() {
  local home fakebin json
  home=$(make_home live-blocker); write_fixture "$home"
  printf 'blocked [key=synthetic-dependency]: firstmate can refresh the synthetic token\n' > "$home/state/ship-task.status"
  record_claude_state "$home/state" ship-task idle
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.[]; .id == "ship-task" and .state == "blocked"))
      and (.decisions_open | any(.[]; .id == "ship-task" and .source == "status" and .verb == "blocked"))
      and (.gates | any(.[]; .id == "ship-task") | not)
  ' >/dev/null || fail "live blocked work was projected as queued/deferred work: $json"
  pass "Bearings keeps a live blocker in structured live state and never converts it to Charted Next queue work"
}

# Captain's Call is populated only from the durable keyed open-decision set. The
# anti-leak guard: action-free highlights - a working task, a completed scout,
# queued/gated items, landed work - must never surface as an open decision, so they
# cannot leak into Captain's Call. The standard fixture has exactly one genuine open
# decision (the secondmate's structured captain hold).
test_captains_call_anti_leak() {
  local home fakebin json canonical
  home=$(make_home anti-leak); write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  jq -n -e --argjson bearings "$json" --argjson canonical "$canonical" '
    (([$bearings.decisions_open[].id] | sort) == ["mate/mate", "mate/mate-decision-race"])
      and ($canonical.secondmate_current.records[] | select(.id == "mate")
        | (.decisions_open | any(.source == "status"))
          and (.decisions_open | any(.source == "backlog")))
      and ([$bearings.decisions_open[].id] | index("ship-task") | not)
      and ([$bearings.decisions_open[].id] | index("scout-x") | not)
      and ([$bearings.decisions_open[].id] | index("external-wait") | not)
      and ([$bearings.decisions_open[].id] | index("done-a") | not)
      and ([$bearings.decisions_open[].id] | index("mate-landed") | not)
      and ([$bearings.decisions_open[].id] | index("live-gate") | not)
      and ([$bearings.decisions_open[].id] | index("dead-gate") | not)
  ' >/dev/null || fail "only genuine open decisions may feed Captain's Call: $json"
  pass "action-free items (working/done/queued/landed) do not leak into Captain's Call"
}

# R1: main-home orphan in-flight and unstructured current rows must not vanish
# silently. Meta remains the sole live-work inventory; disclosure is via
# main_inventory + omitted[] + a Charted Next gate line, never fake Underway.
test_main_orphan_in_flight_is_disclosed_not_invented() {
  local home fakebin json canonical
  home=$(make_home main-orphan)
  : > "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] only-orphan - Structured in flight without meta (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued

## Done
EOF
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .main_inventory.valid == false
      and .main_inventory.reason == "in-flight backlog item has no child metadata"
      and (.main_inventory.orphan_in_flight == ["only-orphan"])
      and .main_inventory.unstructured_current_count == 0
      and (.tasks | length) == 0
  ' >/dev/null || fail "canonical main inventory missed orphan: $canonical"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | length) == 0
      and ([.in_flight[].id] | index("only-orphan") | not)
      and ([.decisions_open[].id] | index("only-orphan") | not)
      and (.gates | any(.id == "(main-inventory)"
        and (.title | contains("in-flight backlog item has no child metadata"))))
      and (.omitted | any(.surface == "main in-flight backlog item(s) have no child metadata: 1"))
  ' >/dev/null || fail "orphan in-flight was invented or not disclosed: $json"
  pass "main orphan in-flight stays out of Underway and is disclosed in omitted/gates"
}

test_main_unstructured_current_is_disclosed_with_structured_sibling() {
  local home fakebin json canonical
  home=$(make_home main-unstructured)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/structured-ship"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
this current row is not structured
- [ ] structured-ship - Visible structured sibling (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
another free-form note without checkbox
- [ ] structured-queued - Structured queued (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/structured-ship.meta" \
    "window=firstmate:fm-structured-ship" \
    "worktree=$home/projects/structured-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: structured sibling still projects\n' > "$home/state/structured-ship.status"
  fakebin=$(make_fakebin "$home")
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .main_inventory.valid == false
      and .main_inventory.reason == "unstructured current backlog row"
      and .main_inventory.unstructured_current_count == 2
      and (.main_inventory.orphan_in_flight | length) == 0
  ' >/dev/null || fail "canonical main inventory missed unstructured current: $canonical"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] == ["structured-ship"])
      and ([.gates[].id] | index("structured-queued") != null)
      and (.gates | any(.id == "(main-inventory)"
        and (.title | contains("unstructured current backlog row"))))
      and (.omitted | any(.surface == "main unstructured current backlog row(s): 2"))
      and ([.decisions_open[].id] | index("(main-inventory)") | not)
  ' >/dev/null || fail "unstructured current not disclosed or structured sibling lost: $json"
  pass "main unstructured current is disclosed while structured siblings still project"
}

test_main_orphan_counterfactual_meta_clears_inventory_warning() {
  local home fakebin json_before json_after
  home=$(make_home main-orphan-counterfactual)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/orphan-ship"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] orphan-ship - Gains meta in counterfactual (repo: firstmate) (kind: ship) (since 2026-07-11)
- [ ] visible-ship - Already live (repo: firstmate) (kind: ship) (since 2026-07-11)

## Queued
- [ ] queued-ship - Ordinary queue (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/visible-ship.meta" \
    "window=firstmate:fm-visible-ship" \
    "worktree=$home/projects/orphan-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: visible sibling\n' > "$home/state/visible-ship.status"
  fakebin=$(make_fakebin "$home")
  json_before=$(run "$home" "$fakebin" --json)
  printf '%s' "$json_before" | jq -e '
    ([.in_flight[].id] == ["visible-ship"])
      and ([.in_flight[].id] | index("orphan-ship") | not)
      and (.omitted | any(.surface == "main in-flight backlog item(s) have no child metadata: 1"))
      and (.gates | any(.id == "(main-inventory)"))
      and ([.gates[].id] | index("queued-ship") != null)
  ' >/dev/null || fail "pre-meta orphan fixture failed: $json_before"
  fm_write_meta "$home/state/orphan-ship.meta" \
    "window=firstmate:fm-orphan-ship" \
    "worktree=$home/projects/orphan-ship" \
    "project=firstmate" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes"
  printf 'working: orphan now has meta\n' > "$home/state/orphan-ship.status"
  json_after=$(run "$home" "$fakebin" --json)
  printf '%s' "$json_after" | jq -e '
    ([.in_flight[].id] | sort) == ["orphan-ship", "visible-ship"]
      and ([.omitted[].surface] | any(test("main in-flight backlog item")) | not)
      and ([.gates[].id] | index("(main-inventory)") | not)
      and ([.decisions_open[].id] | index("orphan-ship") | not)
  ' >/dev/null || fail "adding meta did not clear inventory warning or project orphan: $json_after"
  pass "counterfactual meta clears main inventory warning and projects the live task"
}

# The dotfiles DNS rollout: the ship's PR merged, cleanup closed its work item,
# and its captain-only enablement steps reached only chat, so the board never
# showed them. A Done item whose final status names a step only the captain can
# do, with no open captain hold carrying it, shows on the board as a captain
# follow-up with no card; a hold linked to it clears the line, and a step the
# landing itself discharged (the captain reviews the PR) is never flagged.
test_done_captain_follow_up_without_a_card_is_flagged() {
  local home fakebin json payload
  home=$(make_home captain-follow-up)
  : > "$home/data/secondmates.md"
  cat > "$home/data/backlog.md" <<'EOF2'
## In flight

## Queued

## Done
- [x] dns-encrypt-rollout-ship - Encrypt DNS on every host (repo: dotfiles) (kind: ship) (done 2026-07-11)
- [x] reviewed-ship - Ordinary landed change (repo: dotfiles) (kind: ship) (done 2026-07-11)
EOF2
  mkdir -p "$home/data/dns-encrypt-rollout-ship"
  printf '%s\n' 'working: wiring DoT into the resolver' \
    'done [at=1795600000]: PR ready https://github.com/example/dotfiles/pull/62 - next: captain runs snrs per host, work-laptop sudo activate, Android Private DNS manual steps - all in PR body' \
    > "$home/data/dns-encrypt-rollout-ship/status.log"
  printf '%s\n' 'done [at=1795600000]: PR ready https://github.com/example/dotfiles/pull/63 - next: captain reviews https://github.com/example/dotfiles/pull/63' \
    > "$home/state/reviewed-ship.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | any(.id == "(captain-followup-dns-encrypt-rollout-ship)"
        and (.title | contains("captain follow-up with no card"))
        and (.reason | contains("captain runs snrs per host"))))
      and ([.gates[].id] | any(contains("reviewed-ship")) | not)
  ' >/dev/null || fail "the captain-only follow-up with no card is not flagged: $json"
  payload=$(printf '%s' "$json" | FM_HOME="$home" "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot -) \
    || fail "the board payload refused the flagged snapshot: $payload"
  printf '%s' "$payload" | jq -e '
    [.. | objects | select(.id? == "captain-followup-dns-encrypt-rollout-ship")]
    | length > 0 and all(.kind == "warning" and .dispatchable == false
        and (.title | contains("captain follow-up with no card")))
  ' >/dev/null || fail "the board does not render the captain follow-up with no card: $payload"

  cat > "$home/data/backlog.md" <<'EOF2'
## In flight

## Queued
- [ ] dns-encrypt-rollout-ship-captain - Captain follow-up: dns-encrypt-rollout-ship (repo: dotfiles) (kind: captain) (hold: run snrs per host) (hold-kind: captain)
  Captain hold origin: dns-encrypt-rollout-ship

## Done
- [x] dns-encrypt-rollout-ship - Encrypt DNS on every host (repo: dotfiles) (kind: ship) (done 2026-07-11)
- [x] reviewed-ship - Ordinary landed change (repo: dotfiles) (kind: ship) (done 2026-07-11)
EOF2
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '[.gates[].id] | any(startswith("(captain-followup-")) | not' >/dev/null \
    || fail "an open captain hold carrying the follow-up did not clear the flag: $json"
  pass "a Done captain-only follow-up with no open captain hold shows on the board until a hold carries it"
}

seed_working_child() {  # <mate-home> <id> <doing> [repo]
  local mate=$1 id=$2 doing=$3 repo=${4-sample} repo_field=
  mkdir -p "$mate/projects/$id"
  [ -z "$repo" ] || repo_field=" (repo: $repo)"
  printf -- '- [ ] %s - %s%s (kind: ship) (since 2026-07-13)\n' \
    "$id" "$doing" "$repo_field" >> "$mate/data/backlog.md"
  fm_write_meta "$mate/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$mate/projects/$id" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" "$id" busy
  printf 'working: %s\n' "$doing" > "$mate/state/$id.status"
}

test_working_captain_holds_keep_their_bucket_surfaces() {
  local home mate fakebin id summary json expanded
  home=$(make_home working-hold-buckets)
  mate="$TMP_ROOT/working-hold-buckets-mate"
  : > "$home/data/secondmates.md"
  make_valid_secondmate_home working-mate "$mate"
  append_secondmate_registry "$home" working-mate "$mate"

  for home in "$home" "$mate"; do
    cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] working-live - Working live call (repo: sample) (kind: captain) (hold: choose release route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-live-two - Second working live call (repo: sample) (kind: captain) (hold: choose backup route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-blocked - Working blocked call blocked-by: blocker-alpha-123456789012345678901234567890 blocked-by: blocker-beta-123456789012345678901234567890 (repo: sample) (kind: captain) (hold: choose blocked route) (hold-kind: captain)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-dated - Working dated call (repo: sample) (kind: captain) (hold: choose dated route) (hold-kind: captain) (hold-until: 2026-08-01)
  Captain hold set: 2026-07-10T00:00:00Z
- [ ] working-aged - Working aged call (repo: sample) (kind: captain) (hold: choose aged route) (hold-kind: captain)
  Captain hold set: 2026-06-01T00:00:00Z

## Queued

## Done
EOF
    for id in working-live working-live-two working-blocked working-dated working-aged; do
      mkdir -p "$home/projects/$id"
      fm_write_meta "$home/state/$id.meta" \
        "window=firstmate:fm-$id" "worktree=$home/projects/$id" "project=sample" \
        "harness=claude" "kind=ship" "mode=no-mistakes"
      record_claude_state "$home/state" "$id" busy
      printf 'working: active held work\n' > "$home/state/$id.status"
    done
  done
  home=$(make_home working-hold-buckets)
  fakebin=$(make_fakebin "$home")

  summary=$(PATH="$fakebin:$PATH" FM_HOME="$mate" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_SECONDMATE_DECISIONS=1 \
    "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary)
  printf '%s' "$summary" | jq -e '
    ([.decisions_open[].id] == ["working-live"])
      and ([.queued[].id] | contains(["working-live", "working-live-two", "working-blocked", "working-dated", "working-aged"]))
      and ([.queued[] | select(.hold_bucket != null)] | length) == 5
  ' >/dev/null || fail "working captain holds were filtered from the secondmate summary: $summary"

  json=$(FM_SNAPSHOT_SECONDMATE_DECISIONS=1 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | contains([
      "working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
      "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
      "working-mate/working-dated", "working-mate/working-aged"]))
      and (.decisions_open | any(.id == "working-live"))
      and (.decisions_open | any(.id == "working-live-two"))
      and (.decisions_open | any(.id == "working-mate/working-live"))
      and (.decisions_open | any(.id == "working-mate/working-live-two") | not)
      and ([.decisions_open[] | select(.id == "working-blocked" or .id == "working-dated" or .id == "working-aged"
          or .id == "working-mate/working-blocked" or .id == "working-mate/working-dated"
          or .id == "working-mate/working-aged")] | length) == 0
      and ([.gates[] | select(.id == "working-live" or .id == "working-live-two")] | length) == 0
      and ([.gates[] | select(.id == "working-blocked" and .owner == "(main)"
          and .blocked_by == "blocker-alpha-123456789012345678901234567890,blocker-beta-123456789012345678901234567890")] | length) == 1
      and ([.gates[] | select(.id == "working-dated" and .owner == "(main)" and (.reason | startswith("until 2026-08-01")))] | length) == 1
      and ([.gates[] | select(.id == "working-aged" and .owner == "(main)" and (.reason | startswith("held 40d")))] | length) == 1
      and ([.gates[] | select(.id == "working-blocked" and .owner == "working-mate")] | length) == 1
      and ([.gates[] | select(.id == "working-dated" and .owner == "working-mate")] | length) == 1
      and ([.gates[] | select(.id == "working-aged" and .owner == "working-mate")] | length) == 1
  ' >/dev/null || fail "working captain holds did not surface in Underway and exactly one default decision bucket: $json"

  expanded=$(FM_SNAPSHOT_SECONDMATE_DECISIONS=1 run "$home" "$fakebin" --json --all-decisions --all-queued)
  printf '%s' "$expanded" | jq -e '
    ([.in_flight[].id] | contains([
      "working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
      "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
      "working-mate/working-dated", "working-mate/working-aged"]))
      and ([.decisions_open[].id]
        | contains(["working-live", "working-live-two", "working-blocked", "working-dated", "working-aged",
                    "working-mate/working-live", "working-mate/working-live-two", "working-mate/working-blocked",
                    "working-mate/working-dated", "working-mate/working-aged"]))
      and ([.decisions_open[] | select(.id == "working-mate/working-live")] | length) == 1
      and ([.decisions_open[] | select(.id == "working-mate/working-live-two")] | length) == 1
      and ([.decisions_open[] | select(
          (.id == "working-blocked" or .id == "working-mate/working-blocked")
          and (.summary | contains("blocked-by blocker-alpha-123456789012345678901234567890 +1 more"))
          and (.summary | length) <= 90)] | length) == 2
      and ([.gates[] | select(.id == "working-live" or .id == "working-live-two" or .id == "working-blocked"
          or .id == "working-dated" or .id == "working-aged")] | length) == 0
  ' >/dev/null || fail "--all-decisions did not keep working holds Underway and reveal each gate-free: $expanded"
  pass "working captain holds retain main and secondmate bucket surfaces"
}

test_active_children_project_independent_of_home_captain_hold() {
  local home mate fakebin json
  home=$(make_home underway-hold-parent)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/underway-hold-home"
  make_valid_secondmate_home busy-hold "$mate"
  append_secondmate_registry "$home" busy-hold "$mate"
  fakebin=$(make_fakebin "$home")

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
EOF
  seed_working_child "$mate" child-a "first live child" ""
  seed_working_child "$mate" child-b "second live child"
  cat >> "$mate/data/backlog.md" <<'EOF'

## Queued
- [ ] release-call - Choose release route (repo: sample) (kind: captain) (hold: pick route A or B) (hold-kind: captain)

## Done
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["busy-hold/child-a", "busy-hold/child-b"]
      and ([.in_flight[].state] | unique) == ["working"]
      and ([.in_flight[].repo] | unique) == ["sample"]
      and ([.in_flight[].endpoint_live] | unique) == [true]
      and ([.in_flight[] | select(.id == "busy-hold")] | length) == 0
      and ([.decisions_open[] | select(.id == "busy-hold/release-call"
        and .verb == "captain-hold")] | length) == 1
      and (.secondmates | any(.id == "busy-hold" and .state == "captain_decision"))
  ' >/dev/null || fail "a captain hold hid active children from Underway: $json"

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] release-call - Choose release route (repo: sample) (kind: captain) (hold: pick route A or B) (hold-kind: captain)

## Done
EOF
  rm -f "$mate/state/child-a.meta" "$mate/state/child-a.status" \
    "$mate/state/child-b.meta" "$mate/state/child-b.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[] | select(.id | startswith("busy-hold/"))] | length) == 0
      and ([.decisions_open[] | select(.id == "busy-hold/release-call")] | length) == 1
      and (.secondmates | any(.id == "busy-hold" and .state == "captain_decision"))
  ' >/dev/null || fail "a hold-only home invented Underway rows: $json"

  cat > "$mate/data/backlog.md" <<'EOF'
## In flight
EOF
  seed_working_child "$mate" child-a "first live child"
  seed_working_child "$mate" child-b "second live child"
  cat >> "$mate/data/backlog.md" <<'EOF'

## Queued

## Done
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["busy-hold/child-a", "busy-hold/child-b"]
      and ([.decisions_open[] | select(.owner == "busy-hold")] | length) == 0
      and (.secondmates | any(.id == "busy-hold" and .state == "active_child_work"))
  ' >/dev/null || fail "active-children-only Underway projection changed: $json"
  pass "active children reach Underway independently of a home captain hold"
}


seed_held_child() {  # <mate-home> <id> <title> <status-line>
  local mate=$1 id=$2 title=$3 line=$4
  mkdir -p "$mate/projects/$id"
  printf -- '- [ ] %s - %s (repo: sample) (kind: ship) (since 2026-07-13)\n' \
    "$id" "$title" >> "$mate/data/backlog.md"
  fm_write_meta "$mate/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$mate/projects/$id" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" "$id" idle
  printf '%s\n' "$line" > "$mate/state/$id.status"
}

# Reproduces the 2026-11-18 board: a child that paused or blocked left Under
# way, because only working children reached the home ledger's active rows.
test_paused_and_blocked_children_stay_under_way() {
  local home mate fakebin json underway
  home=$(make_home held-children-underway)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/held-children-underway-home"
  make_valid_secondmate_home crew "$mate"
  append_secondmate_registry "$home" crew "$mate"
  fakebin=$(make_fakebin "$home")
  printf '## In flight\n' > "$mate/data/backlog.md"
  seed_working_child "$mate" child-run "running child"
  seed_held_child "$mate" child-park "parked child" 'paused: waiting for the vendor build'
  seed_held_child "$mate" child-block "blocked child" 'blocked [key=gpu-runner]: no GPU runner is free'
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.in_flight[] | select(.id | startswith("crew/")) | .id] | sort)
        == ["crew/child-block", "crew/child-park", "crew/child-run"]
      and (.in_flight | any(.[]; .id == "crew/child-park" and .state == "paused"
        and .name == "parked child" and .repo == "sample" and (.doing | contains("vendor build"))))
      and (.in_flight | any(.[]; .id == "crew/child-block" and .state == "blocked"
        and (.doing | contains("GPU runner"))))
      and (.in_flight | any(.[]; .id == "crew/child-run" and .state == "working"))
      and (.decisions_open | any(.[]; .owner == "crew" and .decision_key == "gpu-runner"))
  ' >/dev/null || fail "a paused or blocked child left Under way: $json"
  underway=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot - \
    | jq -c '[.underway[] | select(.id | startswith("crew/")) | .id] | sort')
  [ "$underway" = '["crew/child-block","crew/child-park","crew/child-run"]' ] \
    || fail "the board dropped a paused or blocked child from Under way: $underway"
  pass "paused and blocked secondmate children stay in Under way with their own state"
}

# Reproduces the dropped wp-cd-gpu-runner key: the home finished its last child
# and reported no active work, and the parent-log question it never resolved
# vanished from every board section.
test_open_parent_key_survives_a_home_with_no_active_work() {
  local home mate fakebin json card
  home=$(make_home open-key-idle-home)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/open-key-idle-home-mate"
  make_valid_secondmate_home pruner "$mate"
  append_secondmate_registry "$home" pruner "$mate"
  fm_write_secondmate_meta "$home/state/pruner.meta" "$mate" "firstmate:fm-pruner" sample
  printf 'blocked [key=gpu-runner]: CI needs a GPU runner before the next round\nworking [key=round-1]: round 1 under way\n' \
    > "$home/state/pruner.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "pruner" and .state == "no_active_work"))
      and (.decisions_open | any(.[]; .key == "status.pruner.gpu-runner" and .verb == "blocked"
        and .owner == "pruner" and (.note | contains("no active work"))))
  ' >/dev/null || fail "an unresolved parent-log key vanished for a home with no active work: $json"
  card=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot - \
    | jq -c '[.captains_call[], .waiting[] | select(.key == "status.pruner.gpu-runner")] | length')
  [ "$card" = 1 ] || fail "the unresolved parent-log key is not on the board: $card"
  printf 'resolved [key=gpu-runner]: runner added\n' >> "$home/state/pruner.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '.decisions_open | any(.[]; .key == "status.pruner.gpu-runner") | not' \
    >/dev/null || fail "a resolved parent-log key stayed on the board: $json"
  pass "an open parent-log key stays on the board until a resolved line closes it"
}

# Reproduces a child home read failure: once the home ledger cannot be read,
# its rows stay on the board from the last good read, marked stale.
test_unreadable_child_home_keeps_its_last_rows_marked_stale() {
  local home mate fakebin json payload
  home=$(make_home stale-child-home)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/stale-child-home-mate"
  make_valid_secondmate_home cd "$mate"
  append_secondmate_registry "$home" cd "$mate"
  fakebin=$(make_fakebin "$home")
  printf '## In flight\n' > "$mate/data/backlog.md"
  seed_working_child "$mate" child-run "coverage names"
  seed_held_child "$mate" child-block "cache layer" 'blocked [key=quota]: needs a larger quota'
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "cd" and .freshness == "fresh" and (.stale_note // null) == null))
      and ([.in_flight[] | select(.id | startswith("cd/"))] | length) == 2
  ' >/dev/null || fail "the healthy first read did not show the child rows: $json"

  printf 'not a ledger\n' > "$mate/state/home-summary.json"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    NET_LOG="$home/net.log" "$BEARINGS" --json)
  printf '%s' "$json" | jq -e '
    ("could not read cd, last seen 2026-07-11T18:00:00Z") as $note
    | (.secondmates | any(.[]; .id == "cd" and .freshness == "cached" and .stale_note == $note))
      and ([.in_flight[] | select(.id | startswith("cd/")) | .id] | sort) == ["cd/child-block", "cd/child-run"]
      and all(.in_flight[] | select(.id | startswith("cd/")); .doing | startswith($note))
      and (.decisions_open | any(.[]; .owner == "cd" and .decision_key == "quota" and .note == $note))
      and (.omitted | any(.[]; .surface | contains("secondmate cd served from cached home ledger")))
  ' >/dev/null || fail "an unreadable child home dropped or hid its last rows: $json"
  payload=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot -)
  printf '%s' "$payload" | jq -e '
    ("could not read cd, last seen 2026-07-11T18:00:00Z") as $note
    | ([.underway[] | select(.id | startswith("cd/"))] | length) == 2
      and (.charted | any(.[]; .id == "stale-cd" and .kind == "warning" and .title == $note
        and .dispatchable == false))
      and (.captains_call | any(.[]; (.key | contains("quota")) and .detail == $note))
  ' >/dev/null || fail "the board did not mark the stale child home: $payload"

  rm -rf "$mate"
  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    NET_LOG="$home/net.log" "$BEARINGS" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.[]; .id == "cd" and .freshness == "cached"))
      and ([.in_flight[] | select(.id | startswith("cd/"))] | length) == 2
      and (.decisions_open | any(.[]; .owner == "cd" and .decision_key == "quota"))
  ' >/dev/null || fail "a missing child home dropped its last rows: $json"
  pass "an unreadable or missing child home keeps its last rows, marked stale"
}

test_nameless_legacy_summary_uses_its_durable_identifier() {
  local parent remote_home fakebin json
  parent=$(make_home nameless-legacy-summary)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  jq '
    .active_children = [
      {id:"legacy-child",kind:"ship",state:"working",repo:null,
       source:"remote-ledger",doing:"running review"},
      {id:"blank-name-child",kind:"ship",state:"working",repo:null,name:" \t ",
       source:"remote-ledger",doing:"running tests"}
    ]
    | .counts.active_children = 2
    | .state = "active_child_work"
  ' "$remote_home/state/home-summary.json" > "$remote_home/state/legacy-summary.json"
  mv "$remote_home/state/legacy-summary.json" "$remote_home/state/home-summary.json"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100) \
    || fail "nameless legacy summary bearings failed"
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "ledger-1/legacy-child"
      and .name == "ledger-1/legacy-child"
      and .doing == "running review"
      and .name != .doing))
    and (.in_flight | any(.id == "ledger-1/blank-name-child"
      and .name == "ledger-1/blank-name-child"
      and .doing == "running tests"
      and .name != .doing))
  ' >/dev/null || fail "a blank legacy child name was not replaced by its id: $json"
  pass "blank legacy summary names use their durable identifier"
}

test_newest_filed_gates_are_selected_before_snapshot_bounds() {
  local home mate fakebin json i
  home=$(make_home newest-before-bounds)
  : > "$home/data/secondmates.md"
  printf '## In flight\n\n## Queued\n' > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 20 ]; do
    printf -- '- [ ] old-%02d - Older gate %02d (repo: sample) (kind: ship) (since 2026-06-%02d)\n' \
      "$i" "$i" "$i" >> "$home/data/backlog.md"
    i=$((i + 1))
  done
  printf -- '- [ ] newest - Newest gate (repo: sample) (kind: ship) (since 2026-07-01)\n\n## Done\n' \
    >> "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.gates | length) == 20 and .gates[0].id == "newest"
      and (.gates | any(.id == "old-01") | not)
  ' >/dev/null || fail "the bearings gate bound dropped the newest filed row: $json"

  mate="$TMP_ROOT/newest-before-bounds-mate"
  make_valid_secondmate_home bounded-mate "$mate"
  : > "$home/data/backlog.md"
  append_secondmate_registry "$home" bounded-mate "$mate"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] mate-eligible - Eligible remote gate (repo: sample) (kind: ship) (since 2026-07-08)
- [ ] mate-call-one - Newer captain call (repo: sample) (kind: captain) (hold: choose one) (hold-kind: captain) (since 2026-07-10)
- [ ] mate-call-two - Newest captain call (repo: sample) (kind: captain) (hold: choose two) (hold-kind: captain) (since 2026-07-11)

## Done
EOF
  json=$(FM_SNAPSHOT_SECONDMATE_QUEUED=2 run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.gates[].id] == ["mate-eligible"]
      and (.decisions_open | any(.id == "bounded-mate/mate-call-one"))
      and (.decisions_open | any(.id == "bounded-mate/mate-call-two"))
  ' >/dev/null || fail "captain calls crowded eligible Charted work out of the bound: $json"
  pass "newest filed gates are selected before snapshot bounds"
}

# A captain scanning Underway must be able to tell WHICH task a row is, and the
# board orders Charted Next by the durable filed date, so both facts have to come
# out of fleet state rather than being invented at render time.
test_underway_and_gate_rows_carry_the_durable_name_and_filed_date() {
  local home mate fakebin json
  home=$(make_home durable-name-filed)
  : > "$home/data/secondmates.md"
  mate="$TMP_ROOT/durable-name-home"
  make_valid_secondmate_home named-mate "$mate"
  append_secondmate_registry "$home" named-mate "$mate"
  mkdir -p "$home/projects/main-wt"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] main-ship - Rename the fleet board rows (repo: firstmate) (kind: ship) (since 2026-07-09)

## Queued
- [ ] newer-gate - Filed later (repo: firstmate) (kind: ship) (since 2026-07-10)
- [ ] older-gate - Filed earlier (repo: firstmate) (kind: ship) (since 2026-07-01)
- [ ] undated-gate - Filed before dates were recorded (repo: firstmate) (kind: ship)

## Done
EOF
  fm_write_meta "$home/state/main-ship.meta" \
    "window=firstmate:fm-main-ship" "worktree=$home/projects/main-wt" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$home/state" main-ship busy
  printf 'working: no-mistakes review round 2\n' > "$home/state/main-ship.status"

  printf '## In flight\n' > "$mate/data/backlog.md"
  printf -- '- [ ] mate-child - Tighten the ledger contract (repo: sample) (kind: ship) (since 2026-07-08)\n' \
    >> "$mate/data/backlog.md"
  printf '\n## Queued\n\n## Done\n' >> "$mate/data/backlog.md"
  mkdir -p "$mate/projects/mate-child"
  fm_write_meta "$mate/state/mate-child.meta" \
    "window=firstmate:fm-mate-child" "worktree=$mate/projects/mate-child" "project=sample" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$mate/state" mate-child busy
  printf 'working: waiting on the pipeline\n' > "$mate/state/mate-child.status"

  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "main-ship"
      and .name == "Rename the fleet board rows"
      and (.doing | type == "string") and (.doing | length) > 0
      and .doing != .name))
      and (.in_flight | any(.id == "named-mate/mate-child"
        and .name == "Tighten the ledger contract"
        and (.doing | type == "string") and (.doing | length) > 0
        and .doing != .name))
      and (.gates | any(.id == "newer-gate" and .filed == "2026-07-10"))
      and (.gates | any(.id == "older-gate" and .filed == "2026-07-01"))
      and (.gates | any(.id == "undated-gate" and .filed == null))
  ' >/dev/null || fail "durable Underway names or gate filed dates are missing: $json"
  pass "Underway rows carry the durable task name and gates carry their filed date"
}

test_gate_text_carries_the_full_gate_title_and_reason() {
  local home mate fakebin json full_json toon long_title blockers mate_title mate_reason
  home=$(make_home gate-text)
  : > "$home/data/secondmates.md"
  long_title="Make the Already packed with serial pack-screen warning readable on the smallest handheld scanner"
  blockers="blocker-alpha-123456789012345678901234567890,blocker-beta-123456789012345678901234567890,blocker-gamma-123456789012345678901234567890"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] long-gate - $long_title (repo: firstmate) (kind: ship) (since 2026-07-10)
- [ ] long-hold - Choose the scanner warning route blocked-by: $blockers (repo: firstmate) (kind: captain) (hold: waiting on the scanner vendor to confirm which firmware ships next quarter) (hold-kind: captain)

## Done
EOF
  # A secondmate's queued text crosses its home-summary handoff before the
  # projection sees it, so it must arrive just as whole as a main-home gate.
  mate="$TMP_ROOT/gate-text-home"
  make_valid_secondmate_home text-mate "$mate"
  append_secondmate_registry "$home" text-mate "$mate"
  mate_title="Amend the DC app guardrail to permit agent builds and runs inside the isolated simulator lane on every supported handheld scanner model"
  mate_reason="waiting on the scanner vendor to confirm which firmware ships next quarter and whether the simulator lane image can be redistributed to every agent home before the next release window opens"
  mate_title="$mate_title, then repeat the same guardrail amendment for the warehouse tablet lane, the receiving dock kiosk lane, the returns bench lane, the cycle count lane, and the outbound staging lane so that every agent build and run path stays inside an isolated simulator with no access to production devices, production credentials, the shared signing keys, or the release notarization accounts that the captain alone controls"
  mate_reason="$mate_reason, and until legal confirms that the redistributed image may include the vendor debugging symbols, the proprietary scanner driver bundle, the calibration fixtures, and the firmware update tooling that the simulator lane needs to reproduce field failures faithfully on every handheld scanner model the warehouse fleet still runs"
  cat > "$mate/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] mate-long-hold - $mate_title (repo: sample) (kind: captain) (hold: $mate_reason) (hold-kind: captain) (hold-until: 2026-08-01) (since 2026-07-09)

## Done
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg title "$long_title" '
    (.gates | any(.id == "long-gate" and (.title | endswith("…"))
      and (.title | length) < ($title | length)))
      and (.gates | any(.id == "long-hold" and (.reason | endswith("…"))))
      and all(.gates[]; has("title_full") | not)
      and all(.gates[]; has("reason_full") | not)
      and (.omitted | any(.reveal == "--fields gate-text"))
  ' >/dev/null || fail "the default digest gates lost their compact bounds: $json"

  full_json=$(run "$home" "$fakebin" --json --fields gate-text)
  printf '%s' "$full_json" | jq -e --arg title "$long_title" --arg blockers "$blockers" '
    (.gates | any(.id == "long-gate" and .title_full == $title
      and (.title | endswith("…"))))
      and (.gates | any(.id == "long-hold"
        and .reason_full == ("blocked-by " + $blockers
          + ": waiting on the scanner vendor to confirm which firmware ships next quarter")))
      and (.omitted | any(.reveal == "--fields gate-text") | not)
  ' >/dev/null || fail "--fields gate-text did not carry the full gate title and reason: $full_json"
  printf '%s' "$full_json" | jq -e --arg title "$mate_title" --arg reason "$mate_reason" '
    ($title | length) > 500 and ($reason | length) > 500
      and (.gates | any(.id == "mate-long-hold" and .owner == "text-mate"
        and .title_full == $title
        and .reason_full == ("until 2026-08-01: " + $reason)))
  ' >/dev/null || fail "a secondmate gate lost its full title or reason: $full_json"
  toon=$(run "$home" "$fakebin" --fields gate-text)
  assert_contains "$toon" "$long_title" "TOON did not carry the full gate title"
  pass "--fields gate-text carries each gate's full title and reason while the digest stays bounded"
}

test_mixed_secondmate_roles_partial_state_and_captain_readiness() {
  local home fakebin hibit wheel sshhip ha canonical json
  home=$(make_home mixed-domain-regressions)
  : > "$home/data/secondmates.md"
  hibit="$TMP_ROOT/mixed-hibit-home"
  wheel="$TMP_ROOT/mixed-wheel-home"
  sshhip="$TMP_ROOT/mixed-sshhip-home"
  ha="$TMP_ROOT/mixed-ha-home"
  make_valid_secondmate_home hibit "$hibit"
  make_valid_secondmate_home wheel "$wheel"
  make_valid_secondmate_home sshhip "$sshhip"
  make_valid_secondmate_home home-assistant "$ha"
  append_secondmate_registry "$home" hibit "$hibit"
  append_secondmate_registry "$home" wheel "$wheel"
  append_secondmate_registry "$home" sshhip "$sshhip"
  append_secondmate_registry "$home" home-assistant "$ha"

  mkdir -p "$hibit/projects/worker" "$wheel/projects/worker" "$sshhip/projects/child" "$ha/projects/prep"
  cat > "$hibit/data/backlog.md" <<'EOF'
## In flight
- [ ] dogfood-program - Long-lived dogfood program (repo: hibit) (kind: program)
- [ ] hibit-worker - Finalize progress (repo: hibit) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$hibit/state/hibit-worker.meta" \
    "window=firstmate:fm-hibit-worker" "worktree=$hibit/projects/worker" "project=hibit" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$hibit/state" hibit-worker busy
  printf 'working: finalizing progress\n' > "$hibit/state/hibit-worker.status"

  cat > "$wheel/data/backlog.md" <<'EOF'
## In flight
- [ ] production-observation - Observe production (repo: wheelhouse) (kind: scout) (hold: documented no live worker) (hold-kind: external)
- [ ] wheel-worker - Initial triage (repo: wheelhouse) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$wheel/state/wheel-worker.meta" \
    "window=firstmate:fm-wheel-worker" "worktree=$wheel/projects/worker" "project=wheelhouse" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$wheel/state" wheel-worker busy
  printf 'working: active validation\n' > "$wheel/state/wheel-worker.status"

  cat > "$sshhip/data/backlog.md" <<'EOF'
## In flight
- [ ] unreadable-child - Submit App Store build (repo: sshhip) (kind: ship)

## Queued
- [ ] reviewer-decision - Choose reviewer remediation (repo: sshhip) (kind: captain) (hold: choose reviewer remediation A or B) (hold-kind: captain)

## Done
- [x] prior-release - Prior release (repo: sshhip) (kind: ship) (done 2026-07-21)
EOF
  fm_write_meta "$sshhip/state/unreadable-child.meta" \
    "window=firstmate:dead-sshhip-child" "worktree=$sshhip/projects/child" "project=sshhip" \
    "harness=codex" "kind=ship" "mode=no-mistakes"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight
- [ ] prep - Prepare canary (repo: home-assistant) (kind: ship)

## Queued
- [ ] security - Security review (repo: home-assistant) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
EOF
  fm_write_meta "$ha/state/prep.meta" \
    "window=firstmate:fm-prep" "worktree=$ha/projects/prep" "project=home-assistant" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$ha/state" prep busy
  printf 'working: preparing canary\n' > "$ha/state/prep.status"

  fakebin=$(make_fakebin "$home")
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    (.secondmate_current.records[] | select(.id == "hibit")
      | .current.state == "active_child_work"
        and [.active_children[].id] == ["hibit-worker"]
        and ([.endpoints[].id] | index("dogfood-program") | not))
      and (.secondmate_current.records[] | select(.id == "wheel")
        | .current.state == "active_child_work"
          and [.active_children[].id] == ["wheel-worker"]
          and [.queued[].id] == ["production-observation"]
          and [.holds[].id] == ["production-observation"])
      and (.secondmate_current.records[] | select(.id == "sshhip")
        | .current.state == "unknown"
          and (.current.reason | contains("child current state unavailable: unreadable-child"))
          and .provenance.selected == "structured-home"
          and .provenance.summary_valid == false
          and .provenance.trust == "partial-structured"
          and .invalidity == {kind:"child_current_unavailable",ids:["unreadable-child"]}
          and [.decisions_open[].id] == ["reviewer-decision"]
          and [.holds[].id] == ["reviewer-decision"]
          and [.queued[].id] == ["reviewer-decision"]
          and [.landed[].id] == ["prior-release"]
          and [.endpoints[].id] == ["unreadable-child"]
          and .counts.decisions_open == 1
          and .counts.holds == 1
          and .counts.queued == 1
          and .counts.landed == 1
          and .counts.endpoints == 1)
      and (.secondmate_landed.partial | length) == 1
      and (.secondmate_landed.partial[0] | endswith("/mixed-sshhip-home"))
      and (.secondmate_landed.unreadable | length) == 0
      and (.secondmate_current.records[] | select(.id == "home-assistant")
        | .current.state == "active_child_work"
          and .decisions_open == []
          and [.active_children[].id] == ["prep"]
          and (.queued[] | select(.id == "captain-run")
            | .blocked_by_ids == ["prep", "security"]
              and .unresolved_blocker_ids == ["prep", "security"]
              and .captain_actionable == false))
  ' >/dev/null || fail "canonical mixed-domain classification was wrong: $canonical"
  json=$(run "$home" "$fakebin" --json --fields bodies --all-landed)
  printf '%s' "$json" | jq -e '
    ([.in_flight[].id] | sort) == ["hibit/hibit-worker", "home-assistant/prep", "sshhip/unreadable-child", "wheel/wheel-worker"]
      and (.in_flight | any(.id == "sshhip/unreadable-child" and .state == "unknown"
        and (.doing | contains("dead-sshhip-child"))))
      and (.decisions_open | any(.id == "sshhip/reviewer-decision"))
      and (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "production-observation" and .owner == "wheel"
        and .reason == "documented no live worker"))
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant"
        and .blocked_by == "prep,security"))
      and (.secondmates | any(.id == "sshhip" and .state == "unknown"
        and (.reason | contains("unreadable-child"))))
  ' >/dev/null || fail "end-to-end mixed-domain projection was wrong: $json"

  sed '/unreadable-child/a\
- [ ] ordinary-orphan - Unowned release task (repo: sshhip) (kind: ship)' \
    "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "sshhip")
    | .current.state == "unknown"
      and (.current.reason | contains("in-flight backlog item has no child metadata: ordinary-orphan"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"orphan_in_flight",ids:["ordinary-orphan"]}
      and [.decisions_open[].id] == ["reviewer-decision"]
      and [.holds[].id] == ["reviewer-decision"]
      and [.queued[].id] == ["reviewer-decision"]
      and [.landed[].id] == ["prior-release"]
      and [.endpoints[].id] == ["unreadable-child"]
  ' >/dev/null || fail "an ordinary orphan discarded a readable home alongside an unknown child: $canonical"
  sed '/ordinary-orphan/d' "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"

  sed '/unreadable-child/d' "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "sshhip")
    | .current.state == "unknown"
      and (.current.reason | contains("live child state has no in-flight backlog item: unreadable-child=unknown"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"unowned_current",ids:["unreadable-child"]}
      and [.decisions_open[].id] == ["reviewer-decision"]
      and [.holds[].id] == ["reviewer-decision"]
      and [.queued[].id] == ["reviewer-decision"]
      and [.landed[].id] == ["prior-release"]
  ' >/dev/null || fail "an unowned unknown child discarded the readable home: $canonical"
  sed '/## In flight/a\
- [ ] unreadable-child - Submit App Store build (repo: sshhip) (kind: ship)' \
    "$sshhip/data/backlog.md" > "$sshhip/data/backlog.next"
  mv "$sshhip/data/backlog.next" "$sshhip/data/backlog.md"

  fm_write_meta "$wheel/state/production-observation.meta" \
    "window=firstmate:fm-production-observation" "worktree=$wheel/projects/worker" "project=wheelhouse" \
    "harness=claude" "kind=scout" "mode=scout"
  record_claude_state "$wheel/state" production-observation idle
  printf 'paused: observation is deliberately held\n' > "$wheel/state/production-observation.status"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "wheel")
    | ([.queued[] | select(.id == "production-observation")] | length) == 1
      and ([.holds[] | select(.id == "production-observation")] | length) == 1
      and ([.endpoints[] | select(.id == "production-observation")] | length) == 1
  ' >/dev/null || fail "held metadata plus a real child duplicated or discarded the record: $canonical"

  fm_write_meta "$sshhip/state/unreadable-child.meta" \
    "window=firstmate:fm-unreadable-child" "worktree=$sshhip/projects/child" "project=sshhip" \
    "harness=claude" "kind=ship" "mode=no-mistakes"
  record_claude_state "$sshhip/state" unreadable-child busy
  printf 'working: app store submission restored\n' > "$sshhip/state/unreadable-child.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "sshhip" and .state == "captain_decision" and .reason == "-"))
      and ([.decisions_open[] | select(.id == "sshhip/reviewer-decision")] | length) == 1
  ' >/dev/null || fail "restoring the SSHHIP child did not clear only its narrow warning: $json"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] security - Security review (repo: home-assistant) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: home-assistant) (kind: ship) (done 2026-07-22)
EOF
  rm "$ha/state/prep.meta" "$ha/state/prep.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant" and .blocked_by == "security"))
  ' >/dev/null || fail "one remaining Home Assistant blocker became actionable: $json"

  cat > "$ha/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: security (repo: home-assistant) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: home-assistant) (kind: ship) (done 2026-07-22)
- [x] security - Security review (repo: home-assistant) (kind: ship) (done 2026-07-22)
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[] | select(.id == "home-assistant/captain-run")] | length) == 1
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant") | not)
  ' >/dev/null || fail "zero Home Assistant blockers did not yield exactly one captain action: $json"

  sed 's/blocked-by: security/blocked-by: missing/' "$ha/data/backlog.md" > "$ha/data/backlog.next"
  mv "$ha/data/backlog.next" "$ha/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "home-assistant/captain-run") | not)
      and (.gates | any(.id == "captain-run" and .owner == "home-assistant" and .blocked_by == "missing"))
  ' >/dev/null || fail "a missing Home Assistant blocker was treated as Done: $json"

  sed 's/(kind: program)/(kind: mystery)/' "$hibit/data/backlog.md" > "$hibit/data/backlog.next"
  mv "$hibit/data/backlog.next" "$hibit/data/backlog.md"
  refresh_local_secondmate_ledgers "$home"
  canonical=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json)
  printf '%s' "$canonical" | jq -e '
    .secondmate_current.records[] | select(.id == "hibit")
    | .current.state == "active_child_work"
      and (.current.reason | contains("in-flight backlog item has no child metadata: dogfood-program"))
      and .provenance.selected == "structured-home"
      and .provenance.trust == "partial-structured"
      and .invalidity == {kind:"orphan_in_flight",ids:["dogfood-program"]}
      and [.active_children[].id] == ["hibit-worker"]
      and [.endpoints[].id] == ["hibit-worker"]
  ' >/dev/null || fail "an unrecognized worker kind hid the home's live work: $canonical"
  pass "mixed secondmate roles, partial state, and captain readiness project independently"
}

test_main_captain_readiness_matches_secondmate_projection() {
  local home fakebin json
  home=$(make_home main-captain-readiness)
  : > "$home/data/secondmates.md"
  mkdir -p "$home/projects/prep" "$home/projects/observation"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] observation - Held observation (repo: firstmate) (kind: scout) (hold: watch production) (hold-kind: external)
- [ ] prep - Prepare canary (repo: firstmate) (kind: ship)

## Queued
- [ ] review - Security review (repo: firstmate) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
EOF
  fm_write_meta "$home/state/prep.meta" \
    "window=firstmate:fm-prep" "worktree=$home/projects/prep" "project=firstmate" \
    "harness=codex" "kind=ship" "mode=no-mistakes"
  printf 'working: preparing main canary\n' > "$home/state/prep.status"
  fm_write_meta "$home/state/observation.meta" \
    "window=firstmate:fm-observation" "worktree=$home/projects/observation" "project=firstmate" \
    "harness=codex" "kind=scout" "mode=scout"
  printf 'paused: observation is deliberately held\n' > "$home/state/observation.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.in_flight | any(.id == "prep"))
      and (.in_flight | any(.id == "observation") | not)
      and ([.gates[] | select(.id == "observation" and .reason == "watch production")] | length) == 1
      and (.decisions_open | any(.id == "captain-run") | not)
      and (.gates | any(.id == "captain-run" and .blocked_by == "prep,review"))
  ' >/dev/null || fail "main blocked captain action or held-child projection was wrong: $json"

  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] review - Security review (repo: firstmate) (kind: ship)
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: firstmate) (kind: ship) (done 2026-07-22)
EOF
  rm "$home/state/prep.meta" "$home/state/prep.status" \
    "$home/state/observation.meta" "$home/state/observation.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "captain-run") | not)
      and (.gates | any(.id == "captain-run" and .blocked_by == "review"))
  ' >/dev/null || fail "main one-blocker captain action became premature: $json"

  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] captain-run - Run captain canary blocked-by: prep blocked-by: review (repo: firstmate) (kind: captain) (hold: captain runs canary) (hold-kind: captain)

## Done
- [x] prep - Prepare canary (repo: firstmate) (kind: ship) (done 2026-07-22)
- [x] review - Security review (repo: firstmate) (kind: ship) (done 2026-07-22)
EOF
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    ([.decisions_open[] | select(.id == "captain-run")] | length) == 1
      and (.gates | any(.id == "captain-run") | not)
  ' >/dev/null || fail "main zero-blocker captain action was not projected exactly once: $json"
  pass "main and secondmate captain actionability use the same blocker readiness"
}

test_task_teardown_during_metadata_capture_does_not_abort_snapshot() {
  local home fakebin real_cp output snapshot_pid i
  home=$(make_home metadata-teardown-race)
  fakebin=$(make_fakebin "$home")
  real_cp=$(command -v cp)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] a-hold - Stable local worker (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/a-hold.meta" \
    "window=fixture:a-hold" "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes"
  fm_write_meta "$home/state/z-gone.meta" \
    "window=fixture:z-gone" "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes"
  printf 'working: stable fixture\n' > "$home/state/a-hold.status"
  cat > "$fakebin/cp" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */a-hold.meta)
      : > "$FAKE_CP_STARTED"
      while [ ! -e "$FAKE_CP_RELEASE" ]; do sleep 0.01; done
      break
      ;;
  esac
done
exec "$REAL_CP" "$@"
SH
  chmod +x "$fakebin/cp"

  REAL_CP="$real_cp" FAKE_CP_STARTED="$home/cp-started" FAKE_CP_RELEASE="$home/cp-release" \
    run "$home" "$fakebin" --json > "$home/snapshot.json" &
  snapshot_pid=$!
  i=0
  while [ ! -e "$home/cp-started" ] && [ "$i" -lt 500 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if [ ! -e "$home/cp-started" ]; then
    kill "$snapshot_pid" 2>/dev/null || true
    wait "$snapshot_pid" 2>/dev/null || true
    fail "snapshot never entered metadata capture"
  fi
  rm -f "$home/state/z-gone.meta"
  : > "$home/cp-release"
  wait "$snapshot_pid" || fail "task teardown aborted the public Bearings snapshot"
  output=$(<"$home/snapshot.json")
  printf '%s' "$output" | jq -e '
    .schema == "fm-bearings.v1"
      and ([.in_flight[].id] | sort) == ["a-hold"]
  ' >/dev/null || fail "snapshot after concurrent teardown was not usable: $output"
  pass "task teardown during metadata capture is omitted without aborting the snapshot"
}

test_current_state_uses_captured_status_observation() {
  local home fakebin real_cp worktree json
  home=$(make_home captured-status-race)
  fakebin=$(make_fakebin "$home")
  real_cp=$(command -v cp)
  worktree="$home/projects/captured-status"
  mkdir -p "$worktree"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] captured-status - Captured status fixture (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/captured-status.meta" \
    "window=fixture:captured-status" "worktree=$worktree" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "spawn_gen=stable-generation"
  printf 'working: captured state\n' > "$home/state/captured-status.status"
  record_claude_state "$home/state" captured-status idle
  cat > "$fakebin/cp" <<'SH'
#!/usr/bin/env bash
"$REAL_CP" "$@" || exit
for arg in "$@"; do
  if [ "$arg" = "$RACE_STATUS" ] && mkdir "$RACE_ONCE" 2>/dev/null; then
    printf 'needs-decision[new]: appended after capture\n' >> "$RACE_STATUS"
    break
  fi
done
SH
  chmod +x "$fakebin/cp"

  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 NET_LOG="$home/net.log" REAL_CP="$real_cp" \
    RACE_ONCE="$home/status-race-once" RACE_STATUS="$home/state/captured-status.status" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "fleet snapshot failed during captured status race"
  printf '%s' "$json" | jq -e '
    .tasks[] | select(.id == "captured-status")
    | .current_state.state == "working"
      and .current_state.source == "status-log"
      and .paths.status_log.last_event.raw == "working: captured state"
      and .hints.pending_decision == false
      and .hints.open_decisions == []
  ' >/dev/null || fail "current state escaped the captured status observation: $json"
  [ "$(tail -n 1 "$home/state/captured-status.status")" = \
      "needs-decision[new]: appended after capture" ] \
    || fail "captured status race fixture did not append the live decision"
  pass "current state and decision hints share one captured status observation"
}

test_relaunched_task_does_not_inherit_reused_endpoint_state() {
  local home fakebin worktree json
  home=$(make_home endpoint-generation-race)
  worktree="$home/projects/generation-race-not-created"
  fakebin=$(make_fakebin "$home")
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] generation-race - Generation identity fixture (repo: firstmate) (kind: ship)

## Queued

## Done
EOF
  fm_write_meta "$home/state/generation-race.meta" \
    "window=fixture:fm-generation-race" "worktree=$worktree" "project=firstmate" \
    "harness=claude" "kind=ship" "mode=no-mistakes" "spawn_gen=old-generation"
  printf 'working: old generation\n' > "$home/state/generation-race.status"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = list-windows ]; then
  if mkdir "$RACE_ONCE" 2>/dev/null; then
    tmp="$RACE_META.tmp.$$"
    cat > "$tmp" <<EOF
window=fixture:fm-generation-race
worktree=$RACE_WORKTREE
project=firstmate
harness=claude
kind=ship
mode=no-mistakes
spawn_gen=new-generation
EOF
    mv "$tmp" "$RACE_META"
    printf 'needs-decision[replacement]: replacement-only decision https://github.com/acme/firstmate/pull/999\n' > "$RACE_STATUS"
    mkdir -p "$(dirname "$RACE_REPORT")"
    printf 'replacement-only report\n' > "$RACE_REPORT"
  fi
  # The old endpoint disappeared while a replacement reused the same target.
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/tmux"

  json=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW_EPOCH=1783792800 NET_LOG="$home/net.log" \
    RACE_ONCE="$home/relaunch-once" RACE_META="$home/state/generation-race.meta" \
    RACE_STATUS="$home/state/generation-race.status" \
    RACE_REPORT="$home/data/generation-race/report.md" RACE_WORKTREE="$worktree" \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) \
    || fail "fleet snapshot failed during endpoint generation race"
  printf '%s' "$json" | jq -e '
    .tasks[] | select(.id == "generation-race")
    | .spawn_gen == "old-generation"
      and .current_state.state == "unknown"
      and .endpoint.exists == null
      and .endpoint.agent_alive == "unknown"
      and .endpoint.status == "unknown"
      and .pr.url == null
      and .paths.status_log.present == false
      and .paths.report.present == false
      and .hints.pending_decision == false
      and .hints.open_decisions == []
      and .hints.scout_report_present == false
      and .hints.last_event_text == ""
  ' >/dev/null || fail "replacement live state crossed task generations: $json"
  pass "reused live state is discarded when task generation changes"
}

test_large_local_snapshot_overlaps_local_reads_without_projection_drift() {
  local home fakebin worktree serial parallel parallel_file snapshot_pid i
  local serial_started serial_elapsed parallel_started parallel_elapsed saved
  home=$(make_home large-local-snapshot)
  worktree="$home/projects/shared-worktree"
  fm_git_init_commit "$worktree"
  git -C "$worktree" checkout -qb fm/synthetic-large-local
  fakebin=$(make_fakebin "$home")
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "axi status" ] && [ "${FAKE_NM_DELAY:-0}" = 1 ]; then
  [ -z "${FAKE_NM_SIGNAL:-}" ] || : > "$FAKE_NM_SIGNAL"
  sleep 1
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"

  {
    printf '## In flight\n'
    i=1
    while [ "$i" -le 5 ]; do
      printf -- '- [ ] local-%s - Synthetic local worker %s (repo: firstmate) (kind: ship)\n' "$i" "$i"
      i=$((i + 1))
    done
    printf '\n## Queued\n\n## Done\n'
    i=1
    while [ "$i" -le 300 ]; do
      printf -- '- [x] history-%s - Historical completed item %s https://github.com/acme/firstmate/pull/%s (repo: firstmate) (kind: ship) (done 2026-01-01)\n' "$i" "$i" "$i"
      i=$((i + 1))
    done
  } > "$home/data/backlog.md"
  i=1
  while [ "$i" -le 5 ]; do
    fm_write_meta "$home/state/local-$i.meta" \
      "window=fixture:local-$i" "worktree=$worktree" "project=firstmate" \
      "harness=claude" "kind=ship" "mode=no-mistakes"
    printf 'working: synthetic fixture\n' > "$home/state/local-$i.status"
    i=$((i + 1))
  done

  serial=$(FAKE_NM_DELAY=0 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=1 run "$home" "$fakebin" --json)

  # Serialized reads pay every worker's delay end to end while concurrent reads
  # overlap them. Time both runs and compare, because the two pay the same
  # composition overhead: the difference isolates the overlap this change
  # delivers, where an absolute wall-clock budget would instead measure how
  # loaded the host happens to be and flake on a busy runner.
  serial_started=$(date +%s)
  FAKE_NM_DELAY=1 FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=1 \
    run "$home" "$fakebin" --json >/dev/null \
    || fail "serialized local snapshot failed"
  serial_elapsed=$(( $(date +%s) - serial_started ))

  parallel_started=$(date +%s)
  parallel_file="$home/parallel-snapshot.json"
  FAKE_NM_DELAY=1 FAKE_NM_SIGNAL="$home/nm-started" \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=8 \
    run "$home" "$fakebin" --json > "$parallel_file" &
  snapshot_pid=$!
  i=0
  while [ ! -e "$home/nm-started" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$home/nm-started" ]; then
    kill "$snapshot_pid" 2>/dev/null || true
    wait "$snapshot_pid" 2>/dev/null || true
    fail "concurrent local snapshot never began a current-state read"
  fi
  wait "$snapshot_pid" || fail "concurrent local snapshot failed"
  parallel=$(<"$parallel_file")
  parallel_elapsed=$(( $(date +%s) - parallel_started ))
  # Five one-second reads serialize into five seconds and overlap into about
  # one, so at least two of those four seconds must show up as real savings.
  # Serializing the reads again collapses that difference to roughly zero.
  saved=$(( serial_elapsed - parallel_elapsed ))
  [ "$saved" -ge 2 ] \
    || fail "concurrent local reads saved no measurable time (serial ${serial_elapsed}s vs concurrent ${parallel_elapsed}s)"
  [ "$parallel" = "$serial" ] \
    || fail "concurrent local observation changed the fm-bearings.v1 projection"
  printf '%s' "$parallel" | jq -e '
    .schema == "fm-bearings.v1"
      and (.in_flight | length) == 5
      and ([.in_flight[].id] | sort) == ["local-1","local-2","local-3","local-4","local-5"]
      and ([.in_flight[] | select(.id == "local-1" and .kind == "ship")] | length) == 1
  ' >/dev/null || fail "large local snapshot lost a worker row: $parallel"
  pass "large local snapshot overlaps local reads with byte-identical serial and concurrent projections"
}

test_remote_ledgers_share_one_concurrent_budget_and_fall_back_to_cache() {
  local parent fakebin json i remote_home pid collector_pid sleeper_pid duplicate_base cache_file candidate tmp approved_pr
  parent=$(make_home concurrent-remote-ledgers)
  make_remote_ledger_fleet "$parent" 5
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  mkdir -p "$parent/ledger-active"
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "a healthy snapshot did not issue exactly one remote file read per home"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .freshness == "fresh" and .age_seconds == 100)
      and (.decisions_open | any(.id == "ledger-1/remote-parked" and .owner == "ledger-1"))
      and (.gates | all(.id != "remote-parked"))
      and (.gates | any(.id == "remote-aged" and .owner == "ledger-1" and (.reason | startswith("held 40d"))))
  ' >/dev/null || fail "healthy remote ledgers did not project their generated-epoch ages and bucketed holds: $json"

  cache_file=
  remote_home=$(cd "$TMP_ROOT/remote-ledger-home-1" && pwd -P)
  for candidate in "$parent/state/summary-cache"/*.json; do
    if jq -e --arg home "$remote_home" '.home == $home' "$candidate" >/dev/null 2>&1; then
      cache_file=$candidate
      break
    fi
  done
  [ -n "$cache_file" ] || fail "healthy remote read did not populate its summary cache"
  approved_pr="https://github.com/acme/remote/pull/1368"
  mkdir -p "$remote_home/data"
  cat > "$remote_home/data/backlog.md" <<EOF
## In flight

## Queued

## Done
- [x] remote-approved - Captain-approved delivery $approved_pr (repo: firstmate) (kind: ship) (hold-kind: captain) (merged 2026-09-03)
EOF
  write_remote_home_summary "$remote_home" 1000
  tmp="$cache_file.tmp"
  jq 'del(.hold_classifier_schema)' \
    "$cache_file" > "$tmp" && mv "$tmp" "$cache_file"
  tmp="$remote_home/state/home-summary.json.tmp"
  jq 'del(.hold_classifier_schema)' \
    "$remote_home/state/home-summary.json" > "$tmp" && mv "$tmp" "$remote_home/state/home-summary.json"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .state == "unknown"
      and .provenance == "unknown" and (.reason | contains("no valid cached copy"))))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "a hold-bearing pre-classifier live and cached summary was not invalidated and disclosed: $json"

  tmp="$cache_file.tmp"
  jq '.decisions_open = [] | .queued = []' "$cache_file" > "$tmp" && mv "$tmp" "$cache_file"
  tmp="$remote_home/state/home-summary.json.tmp"
  jq '.decisions_open = [] | .queued = []' \
    "$remote_home/state/home-summary.json" > "$tmp" && mv "$tmp" "$remote_home/state/home-summary.json"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .state == "unknown"
      and .provenance == "unknown" and (.reason | contains("no valid cached copy"))))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "an empty pre-classifier live and cached summary was not invalidated and disclosed: $json"

  write_remote_home_summary "$remote_home" 1000
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | any(.id == "ledger-1" and .freshness == "fresh"))
      and (.decisions_open | any(.id == "ledger-1/remote-parked" and .owner == "ledger-1"))
      and (.gates | any(.id == "remote-aged" and .owner == "ledger-1"))
  ' >/dev/null || fail "a refreshed current-schema summary did not restore bucketed remote holds: $json"

  duplicate_base="$TMP_ROOT/remote-ledger-home-1/state/home-summary.single"
  cp "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json" "$duplicate_base"
  cat "$duplicate_base" "$duplicate_base" > "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json"
  : > "$parent/ledger-calls.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached" and .age_seconds == 100)] | length) == 1
      and ([.secondmates[] | select(.id != "ledger-1" and .freshness == "fresh")] | length) == 4
  ' >/dev/null || fail "a multi-document live ledger bypassed the valid cache: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "rejecting a multi-document live ledger added remote reads"
  mv "$duplicate_base" "$TMP_ROOT/remote-ledger-home-1/state/home-summary.json"

  : > "$TMP_ROOT/remote-ledger-home-1/state/unbounded-ledger-read"
  : > "$parent/ledger-calls.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached")] | length) == 1
      and ([.secondmates[] | select(.id != "ledger-1" and .freshness == "fresh")] | length) == 4
  ' >/dev/null || fail "an unbounded primary ledger stream consumed the shared collector budget: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "bounding one faulty primary ledger added remote reads"
  rm -f "$TMP_ROOT/remote-ledger-home-1/state/unbounded-ledger-read"

  i=1
  while [ "$i" -le 5 ]; do
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    : > "$remote_home/state/slow-ledger-read"
    i=$((i + 1))
  done
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"
  rm -f "$parent/ledger-active/overlap-proved" "$parent/ledger-active"/collector-*
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 2000)
  [ -f "$parent/ledger-active/overlap-proved" ] \
    || fail "five wedged remote reads never overlapped within the shared fifteen-second budget"
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 5
      and all(.secondmates[]; .freshness == "cached" and .age_seconds == 1000
        and .provenance == "structured-home-cache")
      and ([.omitted[] | select(.surface | contains("served from cached home ledger"))] | length) == 5
  ' >/dev/null || fail "wedged homes did not use and disclose age-labeled cache rows: $json"
  sleep 0.3
  while read -r collector_pid sleeper_pid; do
    for pid in "$collector_pid" "$sleeper_pid"; do
      [ -n "$pid" ] || continue
      if kill -0 "$pid" 2>/dev/null; then
        fail "a cancelled remote ledger collector process survived the total budget (pid $pid)"
      fi
    done
  done < "$parent/ledger-pids.log"

  i=1
  while [ "$i" -le 5 ]; do
    remote_home="$TMP_ROOT/remote-ledger-home-$i"
    remote_home=$(cd "$remote_home" && pwd -P)
    rm -f "$remote_home/state/slow-ledger-read"
    write_remote_home_summary "$remote_home" 1990
    i=$((i + 1))
  done
  : > "$TMP_ROOT/remote-ledger-home-1/state/slow-ledger-read"
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"
  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 2000)
  printf '%s' "$json" | jq -e '
    ([.secondmates[] | select(.freshness == "fresh" and .age_seconds == 10)] | length) == 4
      and ([.secondmates[] | select(.id == "ledger-1" and .freshness == "cached"
        and .age_seconds == 1000 and .provenance == "structured-home-cache")] | length) == 1
      and ([.omitted[] | select(.surface | startswith("secondmate ledger-1 served from cached home ledger"))] | length) == 1
  ' >/dev/null || fail "one slow home prevented four fresh rows or hid its cache disclosure: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 5 ] \
    || fail "the mixed-speed snapshot made more than one remote read per ledger home"
  pass "remote ledgers collect concurrently under one budget, reuse aged cache, and cancel wedged collectors"
}

test_a_remote_home_without_any_ledger_is_explicitly_unreadable_without_remote_compute() {
  local parent fakebin remote_home json
  parent=$(make_home remote-ledger-missing)
  make_remote_ledger_fleet "$parent" 1
  remote_home="$TMP_ROOT/remote-ledger-home-1"
  rm -f "$remote_home/state/home-summary.json" "$remote_home/state/slow-ledger-read"
  fakebin=$(make_remote_ledger_ssh "$parent/remote-ssh")
  : > "$parent/ledger-calls.log"
  : > "$parent/ledger-pids.log"

  json=$(run_remote_ledger_bearings "$parent" "$fakebin" 1100)
  printf '%s' "$json" | jq -e '
    (.secondmates | length) == 1
      and .secondmates[0].state == "unknown"
      and .secondmates[0].provenance == "unknown"
      and (.secondmates[0].reason | contains("home ledger is missing, unreadable, or invalid"))
      and (.omitted | any(.surface == "secondmate home(s) with unreadable structured state: 1"))
  ' >/dev/null || fail "a no-ledger remote home was not explicitly disclosed as unreadable: $json"
  [ "$(wc -l < "$parent/ledger-calls.log" | tr -d ' ')" -eq 1 ] \
    || fail "a no-ledger remote home issued more than its single ledger read"
  [ "$(awk -F '\t' 'NR == 1 { print $2 }' "$parent/ledger-calls.log")" = "fm-remote-file.sh" ] \
    || fail "a no-ledger remote home triggered remote summary computation: $(cat "$parent/ledger-calls.log")"
  pass "a missing remote ledger stays explicitly unreadable without remote summary computation"
}

test_full_captain_questions_survive_local_and_secondmate_projection() {
  local home mate fakebin title reason json expanded summary toon target
  home=$(make_home full-captain-questions)
  mate="$TMP_ROOT/full-question-mate"
  make_valid_secondmate_home questions "$mate"
  append_secondmate_registry "$home" questions "$mate"
  title='Choose the rollout scope for the next release while preserving the complete operator question and every explicitly recorded alternative'
  reason='Which route should proceed? A: retain the existing workflow until the staged verification has finished and every downstream dependency has reported its result. B: start the separate migration after the remaining review, preserving the fallback and the complete audit record. C: defer until the final café / 東京 review. D: keep both routes running side by side for a full observation period, compare the recorded outcomes of each against the agreed acceptance list, and only then retire the slower route once the captain has confirmed the comparison in writing. END-OF-HOLD-REASON'
  for target in "$home" "$mate"; do
    cat > "$target/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] full-call - $title (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)
- [ ] dated-call - $title (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain) (hold-until: 2026-08-01)
- [ ] report-call - Review the proposal (repo: sample) (kind: captain) (hold: data/proposal/report.md) (hold-kind: captain)

## Done
- [x] answered-call - Answered choice (repo: sample) (kind: captain) (done 2026-07-10)
EOF
  done
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg question "$title: $reason" '
    [.decisions_open[] | select(.id == "full-call" or .id == "questions/full-call")]
    | length == 2 and all(.[]; .question == $question and (.summary | length) <= 91)
  ' >/dev/null || fail "full local/secondmate question was lost: $json"
  printf '%s' "$json" | jq -e --arg title "$title" --arg reason "$reason" '
    ($reason | length) > 500
    and ([.decisions_open[] | select(.id == "full-call" or .id == "questions/full-call")]
      | length == 2 and all(.[]; .title_full == $title and .reason_full == $reason))
  ' >/dev/null || fail "local or secondmate decision lost its uncut title or reason: $json"
  printf '%s' "$json" | jq -e '
    [.decisions_open[].id] == ["full-call", "report-call", "questions/full-call", "questions/report-call"]
    and ([.decisions_open[] | select(.id | endswith("report-call")) | .question]
      == ["Review the proposal: data/proposal/report.md", "Review the proposal: data/proposal/report.md"])
  ' >/dev/null || fail "question transport changed placement or report-only text: $json"
  summary=$(PATH="$fakebin:$PATH" FM_HOME="$mate" FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary)
  printf '%s' "$summary" | jq -e --arg question "$title: $reason" --arg title "$title" --arg reason "$reason" '
    (.decisions_open | any(.id == "full-call" and .question == $question
      and (.summary | length) <= 161 and (.reason | length) <= 161))
    and (.queued | any(.id == "dated-call" and .question == $question
      and .title == $title and .hold_reason == $reason))
  ' >/dev/null || fail "secondmate transport discarded the full question, expanded compact decision fields, or truncated queued text: $summary"
  expanded=$(run "$home" "$fakebin" --json --all-decisions)
  printf '%s' "$expanded" | jq -e --arg question "$title: $reason" --arg reason "$reason" '
    [.decisions_open[] | select(.id == "dated-call" or .id == "questions/dated-call")]
    | length == 2 and all(.[]; .question == $question and .reason_full == $reason)
  ' >/dev/null || fail "revealed deferred questions were lost: $expanded"
  toon=$(run "$home" "$fakebin" --all-decisions)
  printf '%s' "$toon" | grep -F "$title: $reason" >/dev/null \
    || fail "TOON decision presentation lost the full question: $toon"
  pass "full captain questions survive local and generated secondmate projections"
}

test_supplied_secondmate_questions_and_legacy_optional_fields() {
  local home remote fakebin reason json
  home=$(make_home supplied-question-parent)
  make_remote_ledger_fleet "$home" 1
  remote="$TMP_ROOT/remote-ledger-home-1"
  reason='A: keep all currently supported workflows and their existing contracts while the release verification runs to completion. B: wait for the independent migration and retain the rollback route through its full observation period. C: choose the final Unicode option café / 東京.'
  jq --arg reason "$reason" '
    .decisions_open = [
      {id:"supplied",key:"supplied",verb:"captain-hold",source:"backlog",hold_bucket:"live",
       summary:"Supplied question",reason:$reason},
      {id:"minimal",verb:"captain-hold",source:"backlog",hold_bucket:"live"},
      {id:"report",key:"report",verb:"captain-hold",source:"backlog",hold_bucket:"live",
       summary:"Review report",reason:"data/supplied/report.md"}]
    | .queued = [{id:"queued-only",title:"Deferred supplied question",hold_kind:"captain",
        hold_bucket:"dated",hold_until:"2026-10-01",hold_reason:$reason}]
    | .counts.decisions_open = 3 | .counts.queued = 1
  ' "$remote/state/home-summary.json" > "$remote/state/full-summary.json"
  mv "$remote/state/full-summary.json" "$remote/state/home-summary.json"
  fakebin=$(make_remote_ledger_ssh "$home")
  json=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$fakebin/fake-ssh" \
    FM_TEST_LEDGER_CALL_LOG="$home/ledger-calls.log" FM_SNAPSHOT_NOW_EPOCH=1000 \
    "$BEARINGS" --json --all-decisions)
  printf '%s' "$json" | jq -e --arg reason "$reason" '
    [.decisions_open[].id] == ["ledger-1/supplied", "ledger-1/minimal", "ledger-1/report", "ledger-1/queued-only"]
    and (.decisions_open | any(.id == "ledger-1/supplied" and .question == ("Supplied question: " + $reason)))
    and (.decisions_open | any(.id == "ledger-1/minimal" and .question == "minimal: captain decision pending"))
    and (.decisions_open | any(.id == "ledger-1/report" and .question == "Review report: data/supplied/report.md"))
    and (.decisions_open | any(.id == "ledger-1/queued-only" and .question == ("Deferred supplied question: " + $reason)))
  ' >/dev/null || fail "supplied secondmate question or legacy fallback was lost: $json"
  pass "supplied secondmate questions preserve text with missing optional fields"
}

# A blocked or needs-decision status on a task under way, or on a task in a
# secondmate home, is a question for the captain: it reaches decisions_open as a
# status-sourced row with a unique board key and the routing fields an answer needs.
# Keys reserved for relays and hold mirrors never become cards.
# A worker parked at a keyed question can run a short turn, such as its own
# background wait waking it, and a board build that reads it then sees a busy
# pane. Its card stays on Captain's Call through that turn.
test_busy_keyed_question_stays_on_captains_call() {
  local home fakebin json
  home=$(make_home busy-keyed-question); write_fixture "$home"
  record_claude_state "$home/state" ship-task busy
  printf 'needs-decision [key=board-review]: is the plan on the board page the plan?\n' \
    > "$home/state/ship-task.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.[]; .key == "status.ship-task.board-review" and .source == "status")
  ' >/dev/null || fail "a busy worker's keyed question left Captain's Call: $json"
  pass "a busy worker's keyed question stays on Captain's Call"
}

# A question raised with an explicit [key=default] is keyed too, even though
# the fold gives an unkeyed question the same name. A Firstmate steer that
# wakes its worker must not take it off Captain's Call.
test_busy_explicit_default_key_stays_on_captains_call() {
  local home fakebin json
  home=$(make_home busy-default-question); write_fixture "$home"
  record_claude_state "$home/state" ship-task busy
  printf '%s\n' \
    'needs-decision: pick the comments on the page' \
    'resolved [key=default]: carried by its board card' \
    'needs-decision [key=default]: post these texts now? (a) yes (b) change them' \
    > "$home/state/ship-task.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.[]; .source == "status" and .task == "ship-task"
                              and .decision_key == "default" and (.handed_at == null))
  ' >/dev/null || fail "a busy worker's [key=default] question left Captain's Call: $json"
  pass "a busy worker's [key=default] question stays on Captain's Call"
}

test_status_questions_reach_decisions_open_with_routing_fields() {
  local home fakebin json
  home=$(make_home status-questions); write_fixture "$home"
  printf 'blocked [key=synthetic-dependency]: Options: A) wait. B) skip it.\nblocked [key=synthetic-dependency]: Slack MCP tools are missing\n' > "$home/state/ship-task.status"
  printf 'needs-decision [key=captain-hold-mirror]: mirror of a hold\nneeds-decision [key=pending-reply-abc]: relay\n' > "$home/state/scout-x.status"
  record_claude_state "$home/state" ship-task idle
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .key == "status.ship-task.synthetic-dependency" and .source == "status"
        and .task == "ship-task" and .decision_key == "synthetic-dependency" and .mate == null
        and .owner == "(main)" and .question == "Slack MCP tools are missing"
        and .reason_earlier == ["Options: A) wait. B) skip it."]))
      and (.decisions_open | any(.[]; .key == "status.mate.mate.race" and .source == "status"
        and .task == "mate" and .decision_key == "race" and .mate == "mate" and .owner == "mate"
        and (has("reason_earlier") | not)))
      and (.decisions_open | any(.[]; (.key | test("captain-hold-mirror|pending-reply")) ) | not)
      and (.gates | any(.[]; .id == "ship-task") | not)
  ' >/dev/null || fail "status questions did not reach decisions_open with routing fields: $json"
  pass "blocked and needs-decision status questions reach decisions_open with their earlier text, reserved relay keys excluded"
}

test_a_resolved_status_question_is_not_a_board_row() {
  local home mate fakebin json
  home=$(make_home status-resolved); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  printf 'needs-decision [key=race]: pick subscribe order\nresolved [key=race]: answered: A\n' > "$mate/state/mate.status"
  printf 'needs-decision [key=race]: pick subscribe order\nresolved [key=race]: answered: A\n' > "$home/state/mate.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .source == "status" and .decision_key == "race") | not)
  ' >/dev/null || fail "a resolved status question stayed on the board: $json"
  pass "a resolved status question is absent from decisions_open"
}

# A hold whose reason asks a question is a real question wherever the bucketing
# put it: it reaches decisions_open without --all-decisions and leaves the gates,
# while a non-question aged hold stays bucketed.
test_a_question_hold_in_a_hidden_bucket_still_reaches_the_board() {
  local home fakebin json
  home=$(make_home bucketed-question); write_fixture "$home"
  sed -i '/^## Queued/a\
- [ ] aged-question - Aged real question (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: should we ship the aged migration?) (hold-kind: captain)\
  Captain hold set: 2026-06-01T00:00:00Z\
- [ ] aged-plain - Aged plain hold (repo: firstmate) (kind: captain) (since 2026-06-01) (hold: choose a sample route) (hold-kind: captain)\
  Captain hold set: 2026-06-01T00:00:00Z' "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "aged-question" and .verb == "captain-hold"))
      and (.gates | any(.[]; .id == "aged-question") | not)
      and (.decisions_open | any(.[]; .id == "aged-plain") | not)
      and (.gates | any(.[]; .id == "aged-plain"))
  ' >/dev/null || fail "a bucketed question hold did not reach the board while the plain one stayed gated: $json"
  pass "a question hold in the aged bucket reaches decisions_open without --all-decisions"
}

# Real shape (round 2): the questions the wake drain lists for a secondmate live
# in the parent's own status log for that secondmate, whatever its home summary
# says. They reach the board even when the home is unreadable.
test_secondmate_questions_from_the_parent_log_survive_an_invalid_home() {
  local home mate fakebin json
  home=$(make_home mate-parent-log); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  printf 'needs-decision [key=round5]: Grilling round 5 is on http://dev-1.tailf848b0.ts.net:4387/session/988b504d3271c0ea - (1) run the baseline (2) pick models\nneeds-decision [key=captain-hold-mirror-1]: mirror of a hold\nneeds-decision [key=default]: pick one\nresolved [key=default]: answered\n' \
    > "$home/state/mate.status"
  rm -rf "$mate"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .key == "status.mate.round5" and .source == "status"
        and .task == "mate" and .decision_key == "round5" and .owner == "mate"))
      and (.decisions_open | any(.[]; (.key | test("captain-hold-mirror")) or .decision_key == "default") | not)
  ' >/dev/null || fail "a secondmate question from the parent log did not reach the board: $json"
  pass "secondmate questions from the parent status log reach decisions_open even with an unreadable home"
}

# Real shape: a secondmate child asks under its own key (board-review) and the
# secondmate relays the same question to the parent log keyed by that child task.
# It is one decision, so it is one row and one Captain's Call card.
test_a_relayed_child_question_is_one_board_card() {
  local home mate fakebin json cards
  home=$(make_home relayed-child-question); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  printf 'needs-decision [key=board-review]: CPU fixes page live - approve or skip each fix\n' > "$mate/state/mate.status"
  printf 'needs-decision [key=mate]: CPU fixes page live, listener armed - approve or skip each fix\n' > "$home/state/mate.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    [.decisions_open[] | select(.key | startswith("status.mate.")) | .key] == ["status.mate.mate.board-review"]
  ' >/dev/null || fail "a relayed child question was not exactly one row: $json"
  cards=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot - \
    | jq -c '[.captains_call[] | select(.key | startswith("status.mate.")) | .key]')
  [ "$cards" = '["status.mate.mate.board-review"]' ] \
    || fail "a relayed child question was not exactly one card: $cards"
  pass "a child question and its parent-log relay keyed by the child task are one row and one card"
}

# Real shape: a secondmate holds a captain call, then re-holds it with --until,
# so the parent log carries the hold mirror key twice, undated and then dated.
# The home's hold_until decides the card: a future date is a Charted Next wait,
# an undated hold is a card today, and a date that has come is a card again.
test_a_secondmate_hold_re_raised_with_until_waits_for_its_date() {
  local home mate fakebin json payload
  home=$(make_home mate-hold-until); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  sed -i '/^## Queued/a\
- [ ] later-ack - Dismiss the later review? (repo: firstmate) (kind: captain) (hold: dismiss the later review once CI is green?) (hold-kind: captain) (hold-until: 2026-07-12)\
- [ ] now-ack - Dismiss the current review? (repo: firstmate) (kind: captain) (hold: dismiss the current review?) (hold-kind: captain)\
- [ ] due-ack - Dismiss the due review? (repo: firstmate) (kind: captain) (hold: dismiss the due review?) (hold-kind: captain) (hold-until: 2026-07-11)' \
    "$mate/data/backlog.md"
  cat >> "$home/state/mate.status" <<'EOF'
needs-decision [key=captain-hold-later-ack-1] [at=1783790000]: captain hold later-ack: dismiss the later review?
needs-decision [key=captain-hold-later-ack-1] [until=2026-07-12] [at=1783790100]: captain hold later-ack: dismiss the later review once CI is green?
needs-decision [key=captain-hold-now-ack-1] [at=1783790200]: captain hold now-ack: dismiss the current review?
needs-decision [key=captain-hold-due-ack-1] [at=1783790300]: captain hold due-ack: dismiss the due review?
needs-decision [key=captain-hold-due-ack-1] [until=2026-07-11] [at=1783790400]: captain hold due-ack: dismiss the due review?
EOF
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.[]; .id == "mate/later-ack") | not)
      and (.gates | any(.[]; .id == "later-ack" and .owner == "mate" and .hold_until == "2026-07-12"))
      and (.decisions_open | any(.[]; .id == "mate/now-ack" and .hold_bucket == "live"))
      and (.decisions_open | any(.[]; .id == "mate/due-ack" and .hold_bucket == "live"))
  ' >/dev/null || fail "a re-held secondmate hold did not follow its home hold_until: $json"
  payload=$(printf '%s' "$json" | "$ROOT/bin/fm-bearings-board-payload.sh" --snapshot -) \
    || fail "the board payload failed"
  [ "$(jq -r '[.captains_call[].key | select(test("(later|now|due)-ack$"))] | sort | join(",")' <<<"$payload")" = "due-ack,now-ack" ] \
    || fail "only the undated and due holds belong on Captain's Call: $payload"
  [ "$(jq '[.waiting[] | select(.key == "mate-later-ack")] | length' <<<"$payload")" = 1 ] \
    || fail "the hold deferred to a later date did not wait in Charted Next: $payload"
  pass "a secondmate hold re-raised with until waits for its date, and undated or due holds stay cards"
}

# A finished task whose last event names a live review page is a card.
test_a_ready_review_page_is_a_board_row() {
  local home fakebin json
  home=$(make_home review-page); write_fixture "$home"
  printf 'done [at=1794236580]: report at data/scout-x/report.md; understand board live at http://dev-1.tailf848b0.ts.net:4387/session/5e96b7b8f3b4f9db. ask devops first.\n' \
    > "$home/state/scout-x.status"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.[]; .key == "review.scout-x" and .source == "review-page" and .verb == "review-ready"
      and (.reason_full | contains("/session/5e96b7b8f3b4f9db")))
  ' >/dev/null || fail "a ready review page did not become a row: $json"
  printf 'done [at=1794236580]: report at data/scout-x/report.md\n' > "$home/state/scout-x.status"
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '.decisions_open | any(.[]; .key == "review.scout-x") | not' >/dev/null \
    || fail "a done task without a page became a row: $json"
  pass "a done task naming a live review page is a board row, one without a page is not"
}

# A captured board result (sanitized from a real Lavish feedback result): one
# answer line per card, the Context data JSON escaped inside a CSV cell.
write_board_result() {  # <home> <name> <epoch> <key:selection:note>...
  local home=$1 name=$2 epoch=$3 file entry key sel note n=0
  shift 3
  mkdir -p "$home/state/procevent-inbox"
  file="$home/state/procevent-inbox/lavish-$name.result"
  {
    printf 'session:\n  file: %s/.lavish/bearings-board.html\n  status: feedback\n' "$home"
    printf 'prompts[%s]{uid,prompt,selector,tag,text}:\n' "$#"
    for entry in "$@"; do
      n=$((n + 1))
      key=${entry%%:*}; sel=${entry#*:}; note=${sel#*:}; sel=${sel%%:*}
      printf '  "%s","Captain'"'"'s Call answer - %s: %s\\n\\nContext data:\\n{\\n  \\"schema\\": \\"fm-bearings-answer.v1\\",\\n  \\"question\\": \\"%s\\",\\n  \\"selection\\": \\"%s\\",\\n  \\"note\\": \\"%s\\",\\n  \\"order\\": %s\\n}",form#bb-card-x,choice,"%s -> %s"\n' \
        "$n" "$key" "$sel" "$key" "$sel" "$note" "$n" "$key" "$sel"
    done
  } > "$file"
  touch -d "@$epoch" "$file"
}

# Fixture rows for the board-answer tests: a main captain hold, a main status
# question, and a ready review page, each raised at 1794236000.
write_board_answer_fixture() {  # <home>
  local home=$1
  write_fixture "$home"
  sed -i '/^## Queued/a\
- [ ] board-call - Choose the board option (repo: firstmate) (kind: captain) (since 2026-11-01) (hold: ship the board option?) (hold-kind: captain)\
  Captain hold set: 2026-11-09T14:53:20Z' "$home/data/backlog.md"
  printf 'needs-decision [key=pick] [at=1794236000]: pick layout A or B?\n' > "$home/state/ship-task.status"
  record_claude_state "$home/state" ship-task idle
  printf 'done [at=1794236000]: report at data/scout-x/report.md; review page live at http://example.invalid:4000/session/5e96b7b8f3b4f9db\n' \
    > "$home/state/scout-x.status"
}

handed_by_board() {  # <json> -> sorted keys of rows handed off on the board
  printf '%s' "$1" | jq -r '[.decisions_open[] | select(.handed_via == "board") | .key] | sort | join(",")'
}

test_a_board_answer_hands_off_every_kind_of_card_until_it_is_raised_again() {
  local home fakebin json
  home=$(make_home board-answer); write_board_answer_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e '[.decisions_open[] | select(.key == "board-call" or .key == "status.ship-task.pick"
      or .key == "review.scout-x") | select(.handed_via == null)] | length == 3' >/dev/null \
    || fail "the fixture does not raise the three cards unanswered: $json"
  # An answer older than the question, "later" on a review, and an empty answer say nothing.
  write_board_result "$home" old 1794235000 "board-call:go:"
  write_board_result "$home" new 1794237000 "review.scout-x:later:" "status.ship-task.pick::"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "" "$(handed_by_board "$json")" "an old, deferred, or empty board answer handed a card off"
  write_board_result "$home" answered 1794238000 "board-call:go:" "status.ship-task.pick:B:" "review.scout-x:reconcile:already read"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "board-call,review.scout-x,status.ship-task.pick" "$(handed_by_board "$json")" \
    "a card the captain answered on the board still asks"
  printf '%s' "$json" | jq -e '.decisions_open[] | select(.key == "board-call")
      | .handed_task == "firstmate" and (.handed_at | test("^2026-"))' >/dev/null \
    || fail "a board hand-off does not say when or to whom: $json"
  # The worker asks again, the hold is re-raised, and the review task finishes again.
  printf 'needs-decision [key=pick] [at=1794239000]: pick layout A or B after the rework?\n' >> "$home/state/ship-task.status"
  printf 'captain-held [at=1794239000]: board-call raised again with a new option\n' >> "$home/state/scout-x.status"
  printf 'done [at=1794239000]: review page live at http://example.invalid:4000/session/5e96b7b8f3b4f9db\n' >> "$home/state/scout-x.status"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "" "$(handed_by_board "$json")" "a re-raised card stayed handed off by an older board answer"
  pass "a board answer hands off a hold, a status question, and a review page until each is raised again"
}

test_a_board_answer_from_another_page_is_ignored() {
  local home fakebin json
  home=$(make_home board-answer-other); write_board_answer_fixture "$home"
  write_board_result "$home" other 1794238000 "board-call:go:"
  sed -i 's#/\.lavish/bearings-board\.html#/.lavish/some-review.html#' "$home/state/procevent-inbox/lavish-other.result"
  touch -d @1794238000 "$home/state/procevent-inbox/lavish-other.result"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  assert_equals "" "$(handed_by_board "$json")" "an answer captured from another page handed a board card off"
  pass "only answers captured from the bearings board hand a card off"
}

# The captain sends a card back with "reconcile"; firstmate re-checks and keeps
# the call open with a reconcile note. The hold-set stamp keeps its first date,
# so only the reconciled stamp says the call was raised again.
test_a_reconciled_re_hold_raises_the_card_again() {
  local home fakebin json
  home=$(make_home board-reconciled); write_board_answer_fixture "$home"
  write_board_result "$home" reconcile 1794238000 "board-call:reconcile:the links are missing"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  assert_equals "board-call" "$(handed_by_board "$json")" "a reconcile answer did not send the card back"
  printf '%s\n' '' '  Captain hold reconciled: 2026-11-09T15:10:00Z' \
    '  Reconcile request: 2026-11-09T15:00:00Z | an older capture | note digest: 0' \
    '  Re-checked before the answer.' > "$home/older-note"
  sed -i '/^  Captain hold set: 2026-11-09T14:53:20Z$/r '"$home/older-note" "$home/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "board-call" "$(handed_by_board "$json")" "a re-hold older than the board answer raised the card"
  printf '%s\n' '' '  Captain hold reconciled: 2026-11-09T15:43:20Z' \
    '  Reconcile request: 2026-11-09T15:26:39Z | the captured board answer | note digest: 0' \
    '  Re-held with the missing links.' > "$home/newer-note"
  sed -i '/^  Re-checked before the answer\.$/r '"$home/newer-note" "$home/data/backlog.md"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "" "$(handed_by_board "$json")" "a re-hold newer than the board answer stayed answered"
  printf '%s' "$json" | jq -e '.decisions_open[] | select(.key == "board-call") | .handed_at == null' >/dev/null \
    || fail "a reconciled re-hold still reads as handed off: $json"
  pass "a reconciled re-hold newer than the captain's board answer raises the card again"
}

# A main->mate steer in the documented inbox record format. The keys become
# handoff-key headers, the explicit marker fm-send.sh --handoff-key writes.
write_steer_record() {  # <state-dir> <task> <seq> <at> <handoff-keys> <body>
  local dir=$1/$2.inbox/handled key
  mkdir -p "$dir"
  {
    printf 'schema=fm-task-inbox.v1\nat=%s\nbody-terminator=1\n' "$4"
    for key in $5; do printf 'handoff-key=%s\n' "$key"; done
    printf -- '--\n%s\n' "$6"
  } > "$dir/$3.msg"
}

# The defect's card-hygiene steers name the very keys that must stay in front of
# the captain, so each row must stay on Captain's Call.
DEFECT_HOLDS="cd-810-infra-home cd-870-version-file cd-882-mr-run cd-882-name cd-908-runner-rerun cd-915-stable-lag gke-cp-lockdown-rollout runner-fuse-rollout"

write_defect_steer_fixture() {  # <home>
  local home=$1 mate id
  write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  for id in $DEFECT_HOLDS; do
    sed -i '/^## Queued/a\
- [ ] '"$id"' - Decide '"$id"' (repo: firstmate) (kind: captain) (since 2026-11-16) (hold: '"$id"' needs a captain call) (hold-kind: captain)\
  Captain hold set: 2026-11-16T10:00:00Z' "$mate/data/backlog.md"
  done
  write_steer_record "$home/state" mate 337 2026-11-16T15:02:18Z "" \
    "Your own card cd-870-version-file already asks the real question"
  write_steer_record "$home/state" mate 352 2026-11-17T09:40:18Z "" \
    "Keep the captain hold only and resolve key cd-810-infra-home as a duplicate"
  write_steer_record "$home/state" mate 363 2026-11-17T13:47:23Z "" \
    "You re-raised #882 as cd-882-name and cd-882-mr-run ... close the old ones"
  write_steer_record "$home/state" mate 382 2026-11-17T20:18:57Z "" \
    "cards cd-908-runner-rerun and cd-915-stable-lag are held off the board ... re-raise it as a clean keyed needs-decision"
  write_steer_record "$home/state" mate 009 2026-11-17T09:40:22Z "" \
    "gke-cp-lockdown-rollout is both a plain keyed needs-decision and captain-hold-... Keep the captain hold"
  # The mate closes the plain duplicate key that shares the hold's id.
  printf 'resolved [key=runner-fuse-rollout] [at=%s]: duplicate of the captain hold\n' \
    "$(date -u -d 2026-11-17T09:40:30Z +%s)" | tee -a "$home/state/mate.status" >> "$mate/state/mate.status"
}

handed_defect_holds() {  # <json> -> sorted ids of the defect holds that read as handed off
  printf '%s' "$1" | jq -r --arg ids "$DEFECT_HOLDS" '($ids | split(" ")) as $ids
    | [.decisions_open[] | select(.verb == "captain-hold" and (.key as $k | $ids | index($k)))
       | select(.handed_at != null) | .key] | sort | join(",")'
}

test_a_steer_that_only_names_a_key_never_hands_its_card_off() {
  local home fakebin json
  home=$(make_home handoff-prose); write_defect_steer_fixture "$home"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  printf '%s' "$json" | jq -e --arg ids "$DEFECT_HOLDS" '($ids | split(" ")) as $ids
      | [.decisions_open[] | select(.verb == "captain-hold" and (.key as $k | $ids | index($k)))] | length == 8' >/dev/null \
    || fail "the fixture does not raise the eight defect holds: $json"
  assert_equals "" "$(handed_defect_holds "$json")" \
    "a steer that only names a key, or a plain-key resolved line, handed a captain call off"
  pass "a card-hygiene steer that names a key and a plain-key resolved line keep the call on Captain's Call"
}

test_only_a_marked_steer_or_the_hold_mirror_hands_a_card_off() {
  local home fakebin json mate
  home=$(make_home handoff-marker); write_defect_steer_fixture "$home"
  mate=$(fixture_mate_home "$home")
  fakebin=$(make_fakebin "$home")
  # A marked steer that still tells the worker to wait for the captain hands nothing off.
  write_steer_record "$home/state" mate 400 2026-11-18T08:00:00Z "cd-810-infra-home" \
    "Keep the hold held: the captain decides cd-810-infra-home."
  json=$(run "$home" "$fakebin" --json)
  assert_equals "" "$(handed_defect_holds "$json")" "a marked steer with wait-for-the-captain wording handed a call off"
  # The marker hands off only the key it names, whatever the body says.
  write_steer_record "$home/state" mate 401 2026-11-18T09:00:00Z "cd-810-infra-home cd-882-name" \
    "The captain chose option two; go ahead and ship it."
  # The hold's answered or released mirror line closes that hold.
  printf 'resolved [key=captain-hold-gke-cp-lockdown-rollout-1] [at=%s]: answered\n' \
    "$(date -u -d 2026-11-18T09:30:00Z +%s)" >> "$home/state/mate.status"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "cd-810-infra-home,cd-882-name,gke-cp-lockdown-rollout" "$(handed_defect_holds "$json")" \
    "only a marked steer and the hold mirror should hand a call off"
  printf '%s' "$json" | jq -e '.decisions_open[] | select(.key == "cd-810-infra-home")
      | .handed_via == "steer" and .handed_task == "mate" and .handed_at == "2026-11-18T09:00:00Z"' >/dev/null \
    || fail "a marked steer does not say when or to whom it handed the call: $json"
  printf '%s' "$json" | jq -e '.decisions_open[] | select(.key == "gke-cp-lockdown-rollout") | .handed_via == "resolved"' >/dev/null \
    || fail "the hold mirror resolved line did not hand the call off: $json"
  pass "only a steer marked with the key, never wait wording, or the hold mirror hands a call off"
}

test_a_steer_that_moves_while_it_is_read_is_skipped_quietly() {
  local home fakebin json err real_find
  home=$(make_home handoff-vanish); write_defect_steer_fixture "$home"
  fakebin=$(make_fakebin "$home")
  write_steer_record "$home/state" mate 401 2026-11-18T09:00:00Z "cd-810-infra-home" \
    "The captain chose option two; go ahead and ship it."
  # The worker takes a steer between the listing and the read: the listing
  # names a message that is gone, ahead of every file that is still there.
  real_find=$(command -v find)
  cat > "$fakebin/find" <<SH
#!/usr/bin/env bash
case "\$*" in
  *'.inbox/*.msg'*) printf '%s\0' "\$1/mate.inbox/566.msg" ;;
esac
exec "$real_find" "\$@"
SH
  chmod +x "$fakebin/find"
  err="$home/vanish.err"
  json=$(run "$home" "$fakebin" --json 2>"$err") || fail "the snapshot failed when a listed steer vanished: $(cat "$err")"
  ! grep -q 'awk' "$err" || fail "a vanished steer made awk complain: $(cat "$err")"
  assert_equals "cd-810-infra-home" "$(handed_defect_holds "$json")" \
    "the steers after a vanished one were not read"
  pass "a steer that moves away between listing and reading is skipped without awk noise"
}

test_a_hold_gains_the_pr_link_its_home_recorded() {
  local home fakebin json
  home=$(make_home hold-pr-link); write_fixture "$home"
  sed -i '/^## Queued/a\
- [ ] merge-call - Merge the ship (repo: firstmate) (kind: captain) (hold: should PR 9 merge now?) (hold-kind: captain)\
- [ ] other-call - Merge another (repo: firstmate) (kind: captain) (hold: should PR 12 merge now?) (hold-kind: captain)' "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  assert_equals "https://github.com/kunchenguid/firstmate/pull/9" \
    "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.key == "merge-call") | .pr_url')" \
    "a hold naming a PR its home recorded did not gain its link"
  assert_equals "null" "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.key == "other-call") | .pr_url')" \
    "a hold naming a PR no record has gained a link"
  pass "a hold that names a PR its home recorded gains that PR's link, and no other"
}

# A hold recorded with no link asks about something its origin's PR does not
# cover, so it never takes that PR as its own link.
test_a_no_link_hold_does_not_take_its_origins_pr() {
  local home fakebin json
  home=$(make_home hold-no-link); write_fixture "$home"
  sed -i '/^## Queued/a\
- [ ] linked-call - Clean up after the ship (repo: firstmate) (kind: captain) (hold: delete the old jobs?) (hold-kind: captain)\
  Captain hold set: 2026-11-09T14:53:20Z\
  Captain hold origin: ship-task\
- [ ] bare-call - Clean up after the ship (repo: firstmate) (kind: captain) (hold: delete the old jobs?) (hold-kind: captain)\
  Captain hold set: 2026-11-09T14:53:20Z\
  Captain hold origin: ship-task\
  Captain hold no link: yes' "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  assert_equals "https://github.com/kunchenguid/firstmate/pull/9" \
    "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.key == "linked-call") | .pr_url')" \
    "a hold did not gain the PR its origin recorded"
  assert_equals "null" "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.key == "bare-call") | .pr_url')" \
    "a no-link hold took its origin's PR"
  pass "a hold recorded with no link does not take its origin's PR"
}

# A secondmate's question raised in main's own log (owner the mate, no mate
# field) takes its link from the PRs that mate's home recorded, never from
# main's. A bare "#N" names a PR only in the repository of a link the reason
# already carries: "#881" beside a forgejo issue link never means a GitLab MR
# !881 that some other task recorded.
test_a_mate_question_takes_only_its_own_repos_pr_link() {
  local home mate fakebin json
  home=$(make_home mate-question-pr-link); write_fixture "$home"
  mate=$(fixture_mate_home "$home")
  printf '%s\n' 'needs-decision [key=mate-882-decisions]: May I build #882? See https://forgejo.example/rob/continuous-delivery/issues/882 - the #881 spike (PR 895) and the follow-up #883 cover it' \
    > "$home/state/mate.status"
  fm_write_meta "$home/state/aegis-relock.meta" \
    "window=firstmate:fm-aegis-relock" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example/work/app/aegis/-/merge_requests/881"
  printf 'working: relocking\n' > "$home/state/aegis-relock.status"
  fm_write_meta "$mate/state/cd-follow-up.meta" \
    "window=firstmate:fm-cd-follow-up" "worktree=$mate/projects/mate" "project=continuous-delivery" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://forgejo.example/rob/continuous-delivery/pulls/883"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  assert_equals "https://forgejo.example/rob/continuous-delivery/pulls/883" \
    "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.decision_key == "mate-882-decisions") | .pr_url')" \
    "a mate's question did not take the same-repo PR its own home recorded"
  # The same question without the same-repo PR names nothing it can link.
  rm -f "$mate/state/cd-follow-up.meta"
  json=$(run "$home" "$fakebin" --json)
  assert_equals "null" \
    "$(printf '%s' "$json" | jq -r '.decisions_open[] | select(.decision_key == "mate-882-decisions") | .pr_url')" \
    "a mate's question took a PR from another home or repository"
  pass "a mate's question takes only a PR its own home recorded in the linked repository"
}

# A bare "#N" in main's own hold matches only a recorded PR in the repository of
# a link the reason carries; with no link it matches nothing. "PR N", "MR N"
# and "!N" keep matching any PR the home recorded with that number.
test_a_bare_number_names_a_pr_only_in_a_linked_repo() {
  local home fakebin json
  home=$(make_home bare-number-pr-link); write_fixture "$home"
  fm_write_meta "$home/state/aegis-relock.meta" \
    "window=firstmate:fm-aegis-relock" "worktree=$home/projects/ship-wt" "project=aegis" \
    "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://gitlab.example/work/app/aegis/-/merge_requests/881"
  printf 'working: relocking\n' > "$home/state/aegis-relock.status"
  sed -i '/^## Queued/a\
- [ ] cross-call - Build it (repo: cd) (kind: captain) (hold: see https://forgejo.example/rob/continuous-delivery/issues/882 and the #881 spike) (hold-kind: captain)\
- [ ] nolink-call - Merge it (repo: firstmate) (kind: captain) (hold: does #9 merge now?) (hold-kind: captain)\
- [ ] samerepo-call - Merge it (repo: firstmate) (kind: captain) (hold: per https://github.com/kunchenguid/firstmate/issues/3 does #9 merge now?) (hold-kind: captain)\
- [ ] bang-call - Relock it (repo: aegis) (kind: captain) (hold: should !881 merge now?) (hold-kind: captain)\
- [ ] mr-call - Relock it (repo: aegis) (kind: captain) (hold: should MR 881 merge now?) (hold-kind: captain)' "$home/data/backlog.md"
  fakebin=$(make_fakebin "$home")
  json=$(run "$home" "$fakebin" --json)
  pr_of() { printf '%s' "$json" | jq -r --arg k "$1" '.decisions_open[] | select(.key == $k) | .pr_url'; }
  assert_equals "null" "$(pr_of cross-call)" "a bare #N matched a PR in another repository"
  assert_equals "null" "$(pr_of nolink-call)" "a bare #N with no link in the reason matched a PR"
  assert_equals "https://github.com/kunchenguid/firstmate/pull/9" "$(pr_of samerepo-call)" \
    "a bare #N did not match the PR in the repository the reason links"
  assert_equals "https://gitlab.example/work/app/aegis/-/merge_requests/881" "$(pr_of bang-call)" \
    "an explicit !N no longer matches"
  assert_equals "https://gitlab.example/work/app/aegis/-/merge_requests/881" "$(pr_of mr-call)" \
    "an explicit MR N no longer matches"
  pass "a bare #N names a PR only in a repository the reason links; explicit forms still match"
}

fm_test_run \
  test_done_captain_follow_up_without_a_card_is_flagged \
  test_full_captain_questions_survive_local_and_secondmate_projection \
  test_supplied_secondmate_questions_and_legacy_optional_fields \
  test_task_teardown_during_metadata_capture_does_not_abort_snapshot \
  test_current_state_uses_captured_status_observation \
  test_relaunched_task_does_not_inherit_reused_endpoint_state \
  test_large_local_snapshot_overlaps_local_reads_without_projection_drift \
  test_remote_ledgers_share_one_concurrent_budget_and_fall_back_to_cache \
  test_a_remote_home_without_any_ledger_is_explicitly_unreadable_without_remote_compute \
  test_domain_alpha_stale_parent_event_does_not_become_current_work \
  test_gnu_stat_uses_file_formats_without_bsd_fallback_pollution \
  test_parent_activity_evidence_is_bounded_and_disclosed \
  test_active_child_overrides_old_parent_event \
  test_structured_child_decision_reaches_captains_call \
  test_a_child_question_past_the_summary_cut_reaches_the_board_whole \
  test_a_resolved_child_key_leaves_both_boards_before_the_summary_catches_up \
  test_a_closed_child_leaves_no_card_before_the_summary_catches_up \
  test_bad_secondmate_homes_never_revive_parent_work \
  test_oversized_secondmate_summary_stays_strict_unknown \
  test_secondmate_and_child_bounds_are_disclosed \
  test_parent_decision_is_untrusted_contradiction_only \
  test_parent_evidence_reconciles_by_verb_and_key \
  test_nonprogressing_child_states_are_explicit \
  test_registry_unavailability_and_bounds_are_explicit \
  test_current_landed_baseline_is_repeatable_and_prior_report_independent \
  test_default_is_bounded_and_local_only \
  test_toon_json_parity \
  test_landed_includes_secondmate_home_merges \
  test_landed_accepts_only_kind_owned_delivery_artifacts \
  test_kind_fallback_matches_tasks_axi_word_boundaries \
  test_landed_preserves_kindless_v1_summary_reports \
  test_landed_default_balances_dominant_and_sparse_homes \
  test_landed_default_refills_capacity_after_sparse_homes_exhaust \
  test_landed_default_uses_deterministic_home_order_when_homes_exceed_cap \
  test_landed_default_preserves_internal_order_for_ties \
  test_landed_default_handles_no_landed_items \
  test_all_landed_keeps_complete_global_order \
  test_landed_bounded_and_disclosed \
  test_live_blocker_is_not_charted_queue_work \
  test_captains_call_anti_leak \
  test_main_orphan_in_flight_is_disclosed_not_invented \
  test_main_unstructured_current_is_disclosed_with_structured_sibling \
  test_main_orphan_counterfactual_meta_clears_inventory_warning \
  test_working_captain_holds_keep_their_bucket_surfaces \
  test_active_children_project_independent_of_home_captain_hold \
  test_paused_and_blocked_children_stay_under_way \
  test_open_parent_key_survives_a_home_with_no_active_work \
  test_unreadable_child_home_keeps_its_last_rows_marked_stale \
  test_nameless_legacy_summary_uses_its_durable_identifier \
  test_newest_filed_gates_are_selected_before_snapshot_bounds \
  test_underway_and_gate_rows_carry_the_durable_name_and_filed_date \
  test_gate_text_carries_the_full_gate_title_and_reason \
  test_mixed_secondmate_roles_partial_state_and_captain_readiness \
  test_main_captain_readiness_matches_secondmate_projection \
  test_completed_scout_report_not_pending \
  test_open_decision_surfaces_end_to_end \
  test_a_secondmate_hold_carries_its_options_and_link_to_the_board \
  test_an_old_shape_secondmate_hold_reads_its_choices_from_the_backlog \
  test_report_pointers_surface \
  test_queued_item_prose_never_hides_it \
  test_include_prs_is_the_only_fetch_path \
  test_include_mrs_lists_every_authored_mr \
  test_include_mrs_covers_by_task_meta_and_reference \
  test_include_mrs_lists_mrs_awaiting_the_captains_review \
  test_include_mrs_names_who_a_reviewed_mr_waits_on \
  test_include_mrs_ignores_records_the_view_does_not_show \
  test_include_mrs_drops_archived_project_mrs \
  test_include_mrs_reads_detail_for_every_listed_mr \
  test_include_mrs_default_cap_keeps_23_mrs \
  test_include_mrs_projects_a_detail_map_past_the_argument_limit \
  test_include_mrs_failure_degrades \
  test_include_mrs_an_underway_row_names_its_recorded_mr \
  test_include_mrs_lists_an_mr_another_row_only_waits_on \
  test_underway_rows_name_the_mr_and_wait_in_plain_words \
  test_live_board_payload_carries_the_open_mrs \
  test_live_board_payload_counts_open_mrs_past_the_cap \
  test_include_prs_maps_custom_branch_prefix_to_task \
  test_partial_github_failure_degrades \
  test_perl_fallback_bounds_github_call \
  test_section_caps_and_expansion_flags \
  test_held_gates_survive_the_bound_and_rows_carry_their_pr \
  test_collapsed_captain_call_deferral_and_landed \
  test_undated_hold_phrasing_and_aging_projection \
  test_blocked_deferred_hold_has_concrete_disclosure \
  test_revealed_deferred_holds_show_their_deferral_reason \
  test_pr_repository_cap_and_expansion \
  test_per_repository_pr_cap_is_disclosed \
  test_projection_and_toon_fail_closed \
  test_status_questions_reach_decisions_open_with_routing_fields \
  test_busy_keyed_question_stays_on_captains_call \
  test_busy_explicit_default_key_stays_on_captains_call \
  test_secondmate_questions_from_the_parent_log_survive_an_invalid_home \
  test_a_relayed_child_question_is_one_board_card \
  test_a_secondmate_hold_re_raised_with_until_waits_for_its_date \
  test_a_ready_review_page_is_a_board_row \
  test_a_resolved_status_question_is_not_a_board_row \
  test_a_question_hold_in_a_hidden_bucket_still_reaches_the_board \
  test_a_board_answer_hands_off_every_kind_of_card_until_it_is_raised_again \
  test_a_board_answer_from_another_page_is_ignored \
  test_a_reconciled_re_hold_raises_the_card_again \
  test_a_steer_that_only_names_a_key_never_hands_its_card_off \
  test_only_a_marked_steer_or_the_hold_mirror_hands_a_card_off \
  test_a_steer_that_moves_while_it_is_read_is_skipped_quietly \
  test_a_hold_gains_the_pr_link_its_home_recorded \
  test_a_no_link_hold_does_not_take_its_origins_pr \
  test_a_mate_question_takes_only_its_own_repos_pr_link \
  test_a_bare_number_names_a_pr_only_in_a_linked_repo
