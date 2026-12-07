# bearings: Lavish board mode, board wakes, and the merge-click ruling

## Lavish board mode

`/bearings lavish` adds one deliverable beside the unchanged chat digest: the interactive fleet board, a myfirstmate-styled Lavish page where the captain answers Captain's Call items directly instead of replying in chat.
`bin/fm-bearings-board.sh` owns every board mechanic - the stable board path, fm-bearings-board.v1 payload validation, the board data file beside the page, live Lavish session verification and ended-session reopening, the any-origin answer binding, and listener registration - so the per-invocation work is running the board command, `bin/fm-board-refresh.sh`, which generates the payload and runs that `build`.

`bin/fm-bearings-board-payload.sh` owns the payload's shape, so the board is identical every session.
It maps the fleet snapshot to the fm-bearings-board.v1 payload deterministically: one decision card per captain-held task id (keyed by the task id, titled and described from the held task's own record), every non-done in-flight row as Underway with its projected `name`, landed rows, and the gates and warnings as Charted Next with `kind`, `dispatchable`, `filed`, `repo` and the omitted-row counts derived from structured fields.
Run `bin/fm-board-refresh.sh` (add `--include-prs` when the digest used live PRs); it prints build's output, including the board data path, and its header owns the run: the board verdicts command, the payload, the build, and routing each card fault to the home that owns it.
Add nothing for a plain board.
The payload built this way also asks GitLab, read-only and bounded, for the captain's open MRs - authored or awaiting their review - that the rest of the board does not show by URL or full reference, and the board lists them below Captain's Call as information rows - title, one state line and the full URL - never as decision cards; when GitLab cannot be read the group is simply absent.
The board opens on step 1, one priority list of every Captain's Call decision, which the captain reorders (drag or arrows), most important first.
Repeated down presses on any row walk the list below it, leaving the rows above alone: each brings up the next decision into that row while the ones already passed over drop just below it as a block in their original order, and a press after the last decision restores the original order.
Clicking a decision row opens its card; "Start answering" deals the cards in the list's order.
A task under way is not a decision, so the board never lists it unless it is blocked or needs a decision, in which case it is a question card; a sent priority carries the tasks under way after the decisions in their recorded order, so their stored rank survives.
"Reorder" returns from the cards to the list at any time, including after answers are queued or sent.
The "bearings" header returns to the board's home view in place from anywhere on the board - a shown page, full screen, or the cards - and to the priority list whenever a decision waits, even one left after a rebuild.
The list's order survives a refresh and rebuild like a queued answer, and a row added since asks to be placed again.
`bin/fm-bearings-board-payload.sh` already sorts cards and tasks by the stored priority, so a rebuilt board starts in the captain's order.
Every question card carries real default answer choices derived from its question, and the standard reconcile choice stays secondary.
A yes/no question gets yes and no, numbered sub-questions become one choice each, a plain two-way "A or B" question gets both sides, a request that the captain do something in person (dismiss, merge, run, re-run, log in) gets done and not done (say why), and any other request gets approve and decline.
Authored overlay options still replace the derived ones.
`bin/fm-bearings-question-lib.sh` owns that derivation and the question-versus-wait rule for the payload and the snapshot.
URLs in a question lift into the card's links (https or a Lavish page, at most eight), each labelled by what it points at (`PR 837`, `MR 872`, `Understand page`, `Review page`), and the question text shows that label in place of the URL; everything else stays escaped text.

Every question the wake drain lists as an open decision reaches the board without `--all-decisions`.
That covers a needs-decision or blocked status on a task under way and on a secondmate's task, and a captain hold whose reason asks a question even when the snapshot buckets it as blocked or aged.
Each becomes a card, or a waiting row when it is a wait; a resolved key never shows.
Only open calls stay cards: a hold deferred to a later date, from any home, is charted next with its date; a card whose PR or MR merged or closed, read live from the forge and kept when the read fails, drops; a round a newer round of the same work superseded drops; and a status line that only announces a page or PR is live folds its link into that work's card, or drops when there is none.
The generator's header owns those rules.
Status-sourced cards carry the key `status.[<mate>.]<task>.<key>`, and the snapshot row keeps `task`, `decision_key` and `mate`.
The board's keyed-answer intake announces such a key as skipped, because no main-backlog hold owns it.
Route the answer from the skipped row: run `FM_HOME=<home of the mate, or this home for a main task> bin/fm-send.sh <task> --resolve-key <decision_key> '<answer>'`, so the answer closes the question on the worker's side as well.
A secondmate question the parent's own status log shows is read from the parent task, so it reaches the board even when the mate's home summary is invalid or empty; it is skipped only when the home already lists the same key.
Its row has `mate: null` and `task` set to the mate id, so run that send under this home with the mate id as the task.
Only a resolved line closes such a key: a mate that reports no active work keeps it listed with a note saying the key is not resolved.
A mate whose home cannot be read keeps its last-read rows, each marked "could not read <mate>, last seen <time>", plus a warning row naming the read failure.
A finished task whose last event names a live review page (a `/session/<id>` link) becomes a `review.<task>` card with the verb `review-ready` and the choices "Reviewed, carry on" and "Not yet, keep it on the board".
The tailnet review-page origin lifts into card links alongside https URLs.
Card links each sit on their own line and wrap instead of clipping, and the card title and about text are base size and never truncated.

Decision cards otherwise arrive with those choices and a freeform box; the optional `--copy <overlay.json>` carries only the judgment the snapshot cannot supply, and the generator's header owns its schema:

- A card's authored options, `recommend_value`, `decide` and `about` copy, and a `close: "release"` when the card's task is a captain-gated WORK item (the answer should free it to proceed rather than complete it); question-shaped items omit it.
- A merge or credential card under `captains_call_extra`: a merge card's key is `merge.<task-id>`, carries `risk`, and puts the one PR it waits on in `pr_url`.
- Captain's Call shows everything waiting on the captain, including items firstmate never held. Add each such item under `captains_call_extra` with a slug `key` of its own (it need not be a task id); `build` keeps a card whose key is not an open captain-held task.
- A hold whose reason is a wait or park on a condition or date, not a question, goes to the payload's `waiting` group, shown below the decisions as a row with nothing to answer.
- A released hold, one marked `held: no` or dated today or earlier, is dropped from the payload and never shown as a card or a waiting row.
- The generator tells a wait from a question this way: a reason whose first sentence records that the captain parked, deferred, or paused it is a wait, otherwise a reason with a question mark is a question, a hold with an until date or a reason that parks, pauses, resumes, holds until, waits for or on, or says until or re-runs is a wait, and anything else is a question.
- Each decision card leads with its hold reason as `question` and shows the task title as the subject line.
- A status question is titled from its decision, never the bare home name, and a status question about a captain-held task in the same home merges into that one card with every choice kept.
- Any card may carry `links`, one or more `{url, label}`, `{page, label}` or `{path, label}` pointers to what the captain acts on, such as a Lavish page, a board page id, a merge request, a credential console, or a file the question cites. A link is https, or http only on the tailnet Lavish origin the board contract names; the validator refuses every other http link. A path is absolute and shows as text, since the board cannot open a local file.
- A hold whose subject has already landed is dropped by `build` when its task or PR appears among the payload's landed rows; for a published version put the artifact and numeric three-part version in the card's structured `subject`, and verify any subject without one of these identities against current reality before carding it.
- Every decision and credential card must state its decision: a `question`, `decide`, or title that asks with a `?` (an in-person action card with `done` and `not-done` options may be imperative), plus its own options or a free-text answer.
  Merge cards and cards answered on their Lavish page are exempt.
  `build` holds back any other card, naming its key and missing field on stderr, and moves it out of Captain's Call into the payload's unrendered `cards_to_fix` list while the rest of the board still builds, so a card that needs fixing never reaches the captain (`bin/fm-bearings-board.sh` header, EVERY CARD STATES ITS DECISION; the rule itself is `bin/fm-bearings-card-check-lib.sh`'s).
  The wake drain names each held-back card under CARDS TO FIX by owning task and key, so re-post it as a clean keyed decision through the hold reason or a `--copy` overlay.
  `build` also merges each card the bearings board filed under Broken, read from `state/board-broken.json`, into `cards_to_fix` with its reason and owning home, and notes rather than merges a stale or malformed file (BROKEN VERDICTS FROM BEARINGS in the same header).
  The drain names such a card's owning home, and `bin/fm-board-refresh.sh` tells a secondmate home about its own broken card once per card version, while a main-owned card stays with board-keeper.
  A held decision card also needs its recorded option values (or a declared free-text answer) and a link (or a declared `--no-link`), recorded on the hold through `bin/fm-captain-hold.sh hold`; a hold that names a live board page, or a page registered with `bin/fm-board-page.sh open --task`, gets that page link automatically and opens it in place.
  The generator gives the cards it makes itself, contribution and review-page cards, a question of their own, so only authored text can be held back.
- Every Captain's Call card and waiting row expands in place to its recorded context - task, full reason, the captain's recorded answers with their dates, task notes, and report - built only from structured backlog and hold data (`bin/fm-bearings-board-payload.sh` header, Mapping).
- Never author a `reconcile` option: `build` gives every decision card that standard choice and the generator refuses it.
- The dispatch picker's key `dispatch.charted` comes from the template; a payload never authors it.

Run `build` once per board.
Its serve-first sequence publishes the board, establishes and verifies its Lavish session with `lavish-axi`, reopens an ended session when necessary, and only then binds the answer source and proves a live polling listener; use the session URL it prints in the chat digest.
Never bind or arm the board before its session is listed open.
When the captain asks for the board link, run `bin/fm-bearings-board.sh url` and send the one link it prints; that link is stable, and the command reopens and re-arms a board the captain closed without rebuilding it or opening a browser.
When you hand the captain an HTML page to review or comment on, send the link `bin/fm-bearings-board.sh url --page <page-id>` prints, which opens that board page in place so the captain's comments reach its worker, and never the page's file path or file URL.
When the captain's message is an "on my phone" signal (the phrase list is in `bin/fm-phone-channel.sh` "THE BOARD LINK"), also run `bin/fm-phone-channel.sh board-link --signal '<the captain's message>'`, which sends that link to the phone channel.
Never run `lavish-axi poll` for the board yourself: the armed source's supervised runner owns the blocking poll, and both the build and the watcher's ordinary reconcile repair a missing listener, so no conversational turn ever blocks on the board.

### Handling a board wake

A board answer arrives as an ordinary `procevent lavish <source-id> <sequence>` check wake. Identify it by comparing the wake source id with `bin/fm-procevent-lavish.sh source-id "$(bin/fm-bearings-board.sh path)"`, regardless of which answer kinds the result contains; then load `process-event-sources` and follow its contract for the result read, adapter classification, and the handled acknowledgement.
Decision answers need no routing from you: the runner feeds the board's binding into `bin/fm-captain-hold.sh`'s one keyed-answer intake, which closes or releases each answered captain-held task at answer time; reconcile any `skipped:` key yourself with a direct `answer`, and when the captain's answer is "later", record it as a deferral with `bin/fm-captain-hold.sh hold <id> --reason "<reason>" --until <date>` instead of a closure.
A current structured Reconcile selection closes nothing: the versioned board context carries its exact selected option separately from any typed note, and the adapter routes that selection only into a durable re-check request while preserving the note as provenance.
The rollout-compatible old context still feeds ordinary non-reconcile answers, but its bare or separator-annotated reconcile values and every structurally uncertain choice feed neither intake and remain announced for deliberate handling.
Verify the call's latest state, then retire the request through `bin/fm-captain-hold.sh reconcile close <id> --evidence-file <path>` when it turns out to be moot, or `reconcile note <id> --note-file <path>` when it is genuinely still open.
Both outcomes refuse without that pending board-created request, and `bin/fm-captain-hold.sh reconcile list` names every request still outstanding.
A remote-secondmate card whose task is absent from the main backlog remains on the board unchanged, but its reconcile request is refused in the main home until the separately tracked owner-aware routing follow-up can query and mutate the authoritative secondmate home; handle the announced capture without claiming that a request or reconciliation succeeded.
`captain-hold-lifecycle` owns why a reconcile may never be recorded as the captain's answer.
A `priority` annotation (context schema `fm-bearings-priority.v1`, `keys` highest first, tasks by their id and decisions by their card key) is the captain's durable task priority and needs no answer routing.
The process-to-event runner records it as soon as it captures the board's result, once per result and only from the board's own session, and drops ids whose task or decision has closed; do not record it by hand (the `bin/fm-board-priority.sh` header owns the store, `data/board-priority.txt`, and those rules).
Echo the recorded order from `bin/fm-board-priority.sh show` in chat.
The session digest and wake drain print the ranking as CAPTAIN PRIORITY; read it with `bin/fm-board-priority.sh show` whenever you choose which queued task to dispatch, which wake to handle, or which decision to raise or answer next: a higher-ranked task goes first unless a dependency, blocker, time gate or capacity limit makes it unsafe, and say so when you skip one.
The board is pull only: it is rebuilt only when the captain runs `/bearings lavish` again, and nothing rebuilds it in the background - no wake, hold, answer, steer, cleanup, page, or watcher poll - so an open board shows the fleet as of its last run.
Do not rebuild it on your own; the captain's next `/bearings lavish` is the refresh.
Answers, page actions, and comments still reach their owners at once without a rebuild, because the process-event runner routes them from the board's Lavish session.
The stored priority carries the captain's ranking across each rebuild; the board's own order store keeps only a reorder the captain made that is not yet recorded, and a newly stored ranking replaces it on an open page.
A rebuild never reloads the captain's open page: the page patches only the cards that changed and leaves alone a card the captain is answering.

### Pages shown in place

The board is the captain's one Lavish tab.
Any other page - an understand page, an MR review page, or a page a skill from another repository builds - registers through `bin/fm-board-page.sh`, the one entry point whose header owns the page contract and paths, and shows inside the board instead of opening a tab.
When a board answer asks for an understand page, route it as the understand skill's markdown form (`page.md`, never a Lavish HTML page): the worker registers it with `bin/fm-board-page.sh`, and its card links it as `page:<id>`.
A skill from another repository finds it as the `fm-board-page` command that `bin/fm-board-page.sh install` writes, and runs its page standalone until that command exists.
Each live page gets a tab in the board header; the captain opens it in place and returns with "Back to board" or the bearings header.
"Full screen" fills the window below the board header with the open page without reloading it, and the same button or Esc leaves it.
A card link to a Lavish page opens the matching registered page in place too, and a card whose page is not registered says it is not in the board yet; the board never links out to a Lavish session, and the `build` header owns how a link finds its page.
A decision answered on a page the board does not have shows its question, says its choices are on that page, and takes a free-text answer, so it is still answered from the board; the `build` header owns that fallback.
"End this page" ends only that page; ending the board's Lavish session ends every page.
One refresh policy covers the whole app: the board and each page poll their own data file and patch in place, and the board loads a page only while the captain has it open, so a page not in view runs nothing and reloads when opened again.
A page's actions ride the board's Lavish session as rows tagged `page`, and the process-event runner routes them to that page's agent before publishing the result, so a board result holding only routed page actions raises no wake.
Lavish keeps a queued page action only in the browser tab that queued it until the captain sends it, so the board shows a page action Lavish did not confirm as an error with "Queue again", and one still unsent as a notice with "Send to agent" and a mark on the page's tab.
The page relay queues a form the captain changed before anything is sent, and the board flags a changed form it could not queue with the same notice and tab mark; the `wait` text in `bin/fm-board-page.sh` owns that contract.
Input the captain has not sent outlives a page drawing its form again and any reload of a page, the board or the browser tab, because the relay keeps it as a draft per question that the board stores in Lavish's review state; the same `wait` text owns that contract.
A page registered or ended since the last board run shows or leaves on the next one.
A board is built only by its own home's code, so another home's code never rewrites the board file and makes Lavish reload it; the `bin/fm-board-refresh.sh` header owns that rule.
A board wake that still lists `page` rows means their page was not registered, the route failed, or no live task owns the page (the action then waits in the page inbox, and the `route` header in `bin/fm-board-page.sh` owns what counts as live): check `bin/fm-board-page.sh list`, get the action to whoever owns the page, and never answer a page's action as a board decision.
Each answer carries the captain's priority, as `[priority N of M]` in its label and as `order` and `order_total` in its context data.
When a result holds several answers, handle them lowest `order` first, and echo that sequence in chat.
Route the non-decision keys yourself:

- `merge.<task-id>` is the captain's explicit merge order; follow the merge ruling below.
- `dispatch.charted` carries comma-separated task ids the captain picked to start now; verify each id against the current backlog - still queued, blocker and time gate actually clear - then dispatch through the normal lifecycle, and report any id that no longer qualifies instead of forcing it.

After handling, echo every action taken in chat so the board and chat never diverge silently; acted-on items leave Captain's Call on the captain's next `/bearings lavish`.

### The merge-click ruling (captain-decided)

A board "Merge now" answer IS the captain's explicit merge word for that one exact PR; ask no second confirmation.
The safeguards are mandatory, not optional: resolve the PR from the task's own `state/<task-id>.meta` `pr=` record, never from board bytes; re-verify at wake time that the PR is still open and CI-green; refuse and report a red or changed PR rather than merging it; record the exact `merge` answer through `bin/fm-captain-hold.sh answer <task-id> --decision-file <file> --release` before invoking the merge; proceed only when that release succeeds; merge only through `bin/fm-pr-merge.sh`; and echo every merge in chat with the full PR URL.
Only the exact answer value `merge` authorizes a merge; an answer carrying a freeform note is the captain's instruction text to read and act on with judgment, never an auto-merge.
