#!/usr/bin/env bash
# Behavior tests for bin/fm-bot-pr-watch.sh, the opt-in watch of bot pull
# requests (config/bot-pr-watch), and its hook in the watcher's check sweep.
#
# The guarantees under test:
#   - A home without the config file is untouched: no output, no forge read, no
#     state.
#   - An open PR on a watched branch prefix wakes once when it is new and once
#     each time its head moves; other branches and repeat polls stay silent,
#     and the forge is read only on the slow cadence.
#   - A PR no open backlog item links and no hold reason names wakes once per
#     unhandled spell of unhandled-hours; a link or hold ends the spell, and a
#     done item or a URL in a title does not handle it.
#   - GitHub, GitLab, and Forgejo are each read through their CLI.
#   - An unreadable repository or backlog and an unusable config line each
#     report once, and a failed read keeps the previous observations.
#   - The watcher's check sweep rings the wake when the file exists.
# The forge CLIs and the backlog are fakes; nothing touches the network.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-bot-pr-watch-tests)
POLLER="$ROOT/bin/fm-bot-pr-watch.sh"
T0=1800000000
GH_URL=https://github.com/acme/app/pull

# A home with fake gh, glab, tea, and backlog commands. Each forge fake logs its
# arguments and prints $dir/<cli>.json, or fails when that file is absent. The
# backlog fake prints $dir/backlog.toon, or exits 2 when it is absent.
new_home() {  # <name> -> dir
  local dir="$TMP_ROOT/$1" cli
  mkdir -p "$dir/state" "$dir/config" "$dir/fakebin"
  for cli in gh glab tea; do
    cat > "$dir/fakebin/$cli" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/$cli.log"
if [ "$cli" = tea ] && [ "\$1 \$2" = "login list" ]; then
  printf '[{"name":"forge","url":"https://forge.example.org"}]\n'; exit 0
fi
[ -f "$dir/$cli.json" ] || exit 1
cat "$dir/$cli.json"
SH
  done
  cat > "$dir/fakebin/tasks" <<SH
#!/usr/bin/env bash
[ -f "$dir/backlog.toon" ] || exit 2
cat "$dir/backlog.toon"
SH
  chmod +x "$dir/fakebin/"*
  printf 'tasks[0]{id,state,kind,repo,title,links,hold_reason}:\n' > "$dir/backlog.toon"
  printf '%s\n' "$dir"
}

poll() {  # <dir> <epoch>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
    FM_BOT_PR_WATCH_TASKS_BIN="$1/fakebin/tasks" FM_BOT_PR_WATCH_NOW="$2" "$POLLER" poll
}

gh_prs() {  # <dir> <number:branch:sha>...
  local dir=$1 sep='' n b s
  shift
  {
    printf '['
    for spec in "$@"; do
      IFS=: read -r n b s <<< "$spec"
      printf '%s{"url":"%s/%s","headRefName":"%s","headRefOid":"%s"}' "$sep" "$GH_URL" "$n" "$b" "$s"
      sep=,
    done
    printf ']\n'
  } > "$dir/gh.json"
}

queued() {  # <dir> -> number of queued bot-pr wakes
  grep -c 'check: bot-pr:' "$1/state/.wake-queue" 2>/dev/null || true
}

calls() {  # <dir> <cli>
  [ -f "$1/$2.log" ] && wc -l < "$1/$2.log" | tr -d ' ' || echo 0
}

test_absent_config_is_silent() {
  local dir out
  dir=$(new_home absent)
  gh_prs "$dir" 1:renovate/a:aaaaaaa
  out=$(poll "$dir" "$T0") || fail "poll failed without the config file"
  assert_equals "" "$out" "a home without the file printed output"
  assert_equals 0 "$(calls "$dir" gh)" "a home without the file read the forge"
  [ ! -e "$dir/state/bot-pr-watch" ] || fail "a home without the file wrote state"
  [ ! -e "$dir/state/.wake-queue" ] || fail "a home without the file queued a wake"
  pass "a home without config/bot-pr-watch reads, writes, and prints nothing"
}

test_new_and_changed_wake_once() {
  local dir out
  dir=$(new_home newchanged)
  printf 'github github.com/acme/app\n' > "$dir/config/bot-pr-watch"
  gh_prs "$dir" 1:renovate/a:aaaaaaa 2:feature/x:bbbbbbb
  out=$(poll "$dir" "$T0") || fail "first poll failed"
  assert_equals "new $GH_URL/1 (renovate/a)" "$out" "the first poll did not report exactly the bot PR"
  assert_equals 1 "$(queued "$dir")" "the first poll did not queue one wake"
  assert_contains "$(cat "$dir/gh.log")" "pr list -R github.com/acme/app --state open" "GitHub was not listed through gh"

  out=$(poll "$dir" $((T0 + 600))) || fail "poll inside the cadence failed"
  assert_equals "" "$out" "a poll inside the cadence printed output"
  assert_equals 1 "$(calls "$dir" gh)" "a poll inside the cadence read the forge"

  out=$(poll "$dir" $((T0 + 3600))) || fail "unchanged poll failed"
  assert_equals "" "$out" "an unchanged PR woke again"
  assert_equals 2 "$(calls "$dir" gh)" "the next cadence did not read the forge"

  gh_prs "$dir" 1:renovate/a:ccccccc 2:feature/x:ddddddd
  out=$(poll "$dir" $((T0 + 7200))) || fail "changed poll failed"
  assert_equals "changed $GH_URL/1 (renovate/a)" "$out" "a moved head did not report once as changed"
  out=$(poll "$dir" $((T0 + 10800))) || fail "repeat poll failed"
  assert_equals "" "$out" "a changed PR woke again without moving"
  assert_equals 2 "$(queued "$dir")" "expected one queued wake per event"
  pass "a bot PR wakes once when new and once per head move, on the slow cadence only"
}

test_unhandled_spell_wakes_once() {
  local dir out h=3600
  dir=$(new_home unhandled)
  printf 'github github.com/acme/app\nunhandled-hours=2\n' > "$dir/config/bot-pr-watch"
  gh_prs "$dir" 5:renovate/b:aaaaaaa
  # A URL in a title and a link on a done item do not handle the PR.
  cat > "$dir/backlog.toon" <<EOF
tasks[2]{id,state,kind,repo,title,links,hold_reason}:
  t1,queued,task,"-","about $GH_URL/5",none,"-"
  t2,done,task,"-",old,"pr:$GH_URL/5","-"
EOF
  out=$(poll "$dir" "$T0") || fail "first poll failed"
  assert_equals "new $GH_URL/5 (renovate/b)" "$out" "the first poll did not report the new PR"
  out=$(poll "$dir" $((T0 + h))) || fail "poll at one hour failed"
  assert_equals "" "$out" "an hour unhandled woke before unhandled-hours"
  out=$(poll "$dir" $((T0 + 2 * h))) || fail "poll at two hours failed"
  assert_equals "unhandled 2h $GH_URL/5" "$out" "two hours unhandled did not wake"
  out=$(poll "$dir" $((T0 + 3 * h))) || fail "poll at three hours failed"
  assert_equals "" "$out" "an unhandled spell woke twice"

  # A queued item linking the URL handles it and ends the spell.
  printf 'tasks[1]{id,state,kind,repo,title,links,hold_reason}:\n  t3,queued,task,"-",bump,"pr:%s/5","-"\n' "$GH_URL" > "$dir/backlog.toon"
  out=$(poll "$dir" $((T0 + 4 * h))) || fail "handled poll failed"
  assert_equals "" "$out" "a linked PR woke"
  # A hold reason naming the URL also handles it; a longer number does not match.
  printf 'tasks[1]{id,state,kind,repo,title,links,hold_reason}:\n  t4,held,task,"-",x,none,"waiting on %s/5, then \\"x\\""\n' "$GH_URL" > "$dir/backlog.toon"
  out=$(poll "$dir" $((T0 + 7 * h))) || fail "held poll failed"
  assert_equals "" "$out" "a PR named in a hold reason woke"
  printf 'tasks[1]{id,state,kind,repo,title,links,hold_reason}:\n  t4,held,task,"-",x,none,"waiting on %s/55"\n' "$GH_URL" > "$dir/backlog.toon"
  out=$(poll "$dir" $((T0 + 8 * h))) || fail "new spell poll failed"
  assert_equals "" "$out" "a new spell woke before unhandled-hours"
  out=$(poll "$dir" $((T0 + 10 * h))) || fail "second spell poll failed"
  assert_equals "unhandled 2h $GH_URL/5" "$out" "a second unhandled spell did not wake once"
  pass "an unhandled bot PR wakes once per spell, and a link or hold ends the spell"
}

test_gitlab_and_forgejo_reads() {
  local dir out
  dir=$(new_home forges)
  printf 'gitlab gitlab.example.org/grp/sub/proj deps/\nforgejo forge.example.org/rob/tool\n' > "$dir/config/bot-pr-watch"
  printf '[{"web_url":"https://gitlab.example.org/grp/sub/proj/-/merge_requests/7","source_branch":"deps/x","sha":"abcdef1"},{"web_url":"https://gitlab.example.org/grp/sub/proj/-/merge_requests/8","source_branch":"renovate/y","sha":"abcdef2"}]\n' > "$dir/glab.json"
  printf '[{"html_url":"https://forge.example.org/rob/tool/pulls/3","head":{"ref":"renovate/z","sha":"1234567"}}]\n' > "$dir/tea.json"
  out=$(poll "$dir" "$T0") || fail "poll failed"
  assert_equals "new https://gitlab.example.org/grp/sub/proj/-/merge_requests/7 (deps/x); new https://forge.example.org/rob/tool/pulls/3 (renovate/z)" \
    "$out" "the GitLab and Forgejo bot PRs were not reported"
  assert_contains "$(cat "$dir/glab.log")" "api --hostname gitlab.example.org projects/grp%2Fsub%2Fproj/merge_requests?state=opened" "GitLab was not listed through glab api"
  assert_contains "$(cat "$dir/tea.log")" "api --login forge --repo rob/tool /repos/{owner}/{repo}/pulls?state=open" "Forgejo was not listed through tea api"
  pass "GitLab and Forgejo bot PRs are read through glab and tea"
}

test_problems_report_once_and_keep_observations() {
  local dir out
  dir=$(new_home problems)
  printf 'github github.com/acme/app\nsvn example.org/x\n' > "$dir/config/bot-pr-watch"
  gh_prs "$dir" 1:renovate/a:aaaaaaa
  out=$(poll "$dir" "$T0") || fail "first poll failed"
  assert_contains "$out" "config line 2 unusable: svn example.org/x" "an unusable config line was not reported"
  assert_contains "$out" "new $GH_URL/1 (renovate/a)" "a usable line was not read next to an unusable one"

  mv "$dir/gh.json" "$dir/gh.json.off"
  rm "$dir/backlog.toon"
  out=$(poll "$dir" $((T0 + 3600))) || fail "unreadable poll failed"
  assert_equals "backlog unreadable; unreadable github github.com/acme/app" \
    "$out" "the new problems were not reported once each, alone"
  out=$(poll "$dir" $((T0 + 7200))) || fail "repeat unreadable poll failed"
  assert_equals "" "$out" "problems in force reported again"

  mv "$dir/gh.json.off" "$dir/gh.json"
  out=$(poll "$dir" $((T0 + 200000))) || fail "recovered poll failed"
  assert_equals "" "$out" "a known PR read again after an outage woke as new, or the unreadable backlog judged it"
  pass "problems report once each, and a failed read keeps the previous observations"
}

test_watcher_rings_the_wake() {
  local dir state pid
  dir=$(make_case watcher); state="$dir/state"
  mkdir -p "$dir/config"
  printf 'github github.com/acme/app\n' > "$dir/config/bot-pr-watch"
  cat > "$dir/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/gh.log"
printf '[{"url":"$GH_URL/9","headRefName":"renovate/w","headRefOid":"aaaaaaa"}]\n'
SH
  printf '#!/usr/bin/env bash\nprintf "tasks[0]{id,state,kind,repo,title,links,hold_reason}:\\n"\n' > "$dir/fakebin/tasks"
  chmod +x "$dir/fakebin/gh" "$dir/fakebin/tasks"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_BOT_PR_WATCH_TASKS_BIN="$dir/fakebin/tasks" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$WATCH" > "$dir/watch.out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the check sweep did not ring the bot PR wake: $(cat "$dir/watch.out")"; }
  assert_contains "$(cat "$dir/watch.out")" "check: bot-pr: new $GH_URL/9 (renovate/w)" "the watcher did not ring the bot PR wake"
  assert_equals 1 "$(grep -c 'check: bot-pr:' "$state/.wake-queue")" "the wake was not queued exactly once"
  pass "the watcher's check sweep rings the bot PR wake when the file exists"
}

fm_test_run \
  test_absent_config_is_silent \
  test_new_and_changed_wake_once \
  test_unhandled_spell_wakes_once \
  test_gitlab_and_forgejo_reads \
  test_problems_report_once_and_keep_observations \
  test_watcher_rings_the_wake
