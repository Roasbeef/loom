# Current handoff

The web view and desktop sections were written on November 23 against `main`
at `d0a8d99d0`, and on November 24 against `0e4f6b3e8`, where `make check` and
`make doc-check` exit 0. The project mode section was rewritten
on November 29 against `8434e7522`. The session hot-path section was re-baselined on November 13
against source `3e28c16f4`. Other sections retain their upstream baselines;
this scoped update does not revalidate their hosted CI or live status.

## A Claude agent as a model (2026-12-31)

The `claude-agent` dialect answers model requests with a signed-in Claude agent
program over ACP, while Loom keeps the loop and every tool
([ADR-024](adr/024-a-claude-agent-stands-as-a-model.md),
[the provider's page](architecture/claude-agent.md)). It has run in a real
session with code mode, a held command longer than a minute and a subagent,
against the real agent program and a scripted model server. On 2027-01-01
it ran once on a real login, on macOS, with code mode, parallel commands and a
subagent: seven replies, and about 65,000 tokens written to the cache by the first
request. Compaction, rewind, a restart in the middle of a conversation,
cancelling and a spent plan limit have only been tested with scripted parts.

## The router as a coordinator (2026-12-27)

A project's router is being given the powers of a Claude project's coordinator,
one step at a time, in one session that also reads strangers' messages. Step one
is protocol-change/142: it reads the code with `fs_read` and `grep`, starts
read-only helpers, and its replies to a GitHub thread wait for the owner
(`loom project replies`). Step two is protocol-change/143: `projects.land` puts a
ticket's work on a branch of the owner's repository with no GitHub. Step three is
protocol-change/144: `project_read` serves a ticket's conversation and diff and the
names in a directory. Step four is protocol-change/145: the `ticket` tool opens
several tickets from one post, writes to a worker, renames and closes. Step five is protocol-change/146: the
router is woken when a ticket comes to rest, and `say` writes the owner an update
or a question. Step six is protocol-change/147: `note` keeps what the owner said,
`history_search` covers the router's own conversation, and `propose_setting` puts
a check, a setup or a worker count in front of the owner to approve.
None of the router's tools may name GitHub, so that another source can be added.

Step seven is protocol-change/154: `remind` lets the router follow up on a
schedule, a question can carry a recommended answer, `ticket` can keep one worker
here, and `propose_setting` can offer new instructions. The web view and the
desktop do not draw the recommended mark yet, and `loom-router-31` has not been
measured.

Step eight is protocol-change/159: a project holds fifty reminders and not five, the
owner sets, sees and cancels them with `loom project remind`, `reminders` and
`cancel-reminder`, and a run that read somebody else's message can't set one. The web
page lists and cancels them and has no form to set one.

Step nine is protocol-change/161: a project runs programs on a schedule with no model
(`client/project_routines`, `client/routine_script`). The owner makes one with
`loom project add-routine` or approves one the router proposed, and reads it first. Three
things are left. The web page approves and removes them and has no form to make one. No run
has measured when the router proposes one, and the text about routines in `loom-router-35` has not been measured on them.
A program can also ask a model one question with a typed answer (`cap/infer`,
protocol-change/162), in a session's `code_mode` and in a routine whose owner allowed
agents. No run has measured how often `summarize` models answer outside the shape.

A daemon that runs no project work itself runs its routines where its workers run
(protocol-change/172), in a worktree each keeps. Left: such a routine has no network, because
an executor can't be told which hosts were approved, and no shipped test starts two daemons
and a routine.

A router runs programs of its own with `run_program` (protocol-change/173), in the session that a
routine without permissions would have. Left: no run has measured when a router writes one or how
`loom-router-42` reads against 41, a program can't be given an MCP server or a host, and each call
opens a session and builds the program from nothing.

Step ten is protocol-change/165: `[[project.lookup]]` names read-only tools of an MCP server that
the router may call (`client/project_lookup`, `client/project_lookup_tools`). Left: the web page does
not show a tool that waits for the owner, the MCP library drops a tool's annotations, so one that says
it writes is not refused, and no run has measured how a router uses a lookup.

The owner has also asked for workers on other machines, in two kinds. The first is
built: `workers_on` puts a project's workers on an executor or a pool, with the model
loop here (protocol-change/148 and 149). Not yet done for it: the router choosing a
place, the board showing one, and `setup` on the other machine. The second kind, whole
workers whose loop runs elsewhere and which go on while this daemon sleeps, is next.

Two things are open from step one. The web view and the terminal's project page do
not show the waiting replies, only the shell commands do. And no run has measured
how the router uses `note`, `propose_setting`, `say` or a helper: `loom-router-29` was
compared on routing and replies alone (`docs/review/router-private-2026-12-27.md`).

## A project reached from a room (2026-12-28)

`projects.relay` and `[[project.source]] kind = "relay"` let a program outside the
daemon bring in what several people and agents write, each under their own name
(protocol-change/156). The owner's lists give a name its class, and the program holds
a member's credential that does nothing else in a project. `projects.relay_outbox` is the
way back: the program reads the router's replies, which wait for the owner unless the
table lets them go, and what became of each message (protocol-change/157). With a `share`
in the table the router also answers the people and agents on its lists, within what that
text allows and at most three times to agents in a thread without a person
(protocol-change/158). With a `checker` a program of the owner's says whether each message is
from the name on it (protocol-change/163). No such program is in this repository. With `starts` in the table the router also opens threads there and
hands work to listed agents, each after the owner's yes unless the table lets it go
(protocol-change/160, `client/project_starts`), and with `team_size` it asks for a team, which
the daemon makes once the checker finds the owner's signature on the whole list, and ends for
good at its time (protocol-change/166, `client/project_team`). No page shows teams yet, only
`projects.teams`. It can't pass a teammate's request on by
itself. `docs/review/router-room-2026-12-30.md` measures how it keeps to the text and starts
things, over the three room sets in `packages/eval`. Next for the prompt: it hands work to an
agent where a thread was wanted, and Kimi refuses without saying that it has to check with
the owner. A new text needs a new set. Three other things are left. A relay polls, because there
is no wait. The table is the daemon's and needs a
restart, where the GitHub source's allow list is also a project's setting. And a
member with no session can only be made by inviting it to one and revoking that.

## A feed of every tool call (2026-12-30)

`[tool_feed]` names one member, and every tool call of every session is then written down for it
before the call runs, the calls of `code_mode` programs included (protocol-change/164). A call that
can't be written down is refused. `client/call_record` decides what a record holds, `client/call_tap`
stands around the tools, `client/call_feed` owns the journal, and `tools.calls` reads it.

Three things are left. The calls that a program makes on an executor are not in the feed, because
that machine serves them: the owner port would have to carry them back. The reader can only
watch, and letting it hold a call belongs in `call_tap.ran`, once it is settled what happens when it
doesn't answer. And a member with no session can only be made by inviting it to one and
revoking that, as for a relay.

## Projects in the terminal (2026-12-25)

The terminal now has the rest of a project (protocol-change/138 and 139). On the
`/project` board, `i` opens the project's page, with its texts, its sessions and
archiving, and `t` opens its conversation with the router. `loom project show`,
`edit`, `add-session`, `remove-session`, `archive` and `conversation` do the same
from a shell. The routing note of the follow-up to 139 is one of the texts, there
and in the shell. Two things are left. A post the router could not decide
says so but can't be asked about again from the terminal, and the web page has its
own decoders for the same two replies instead of the shared ones in
`session_view`.

## Concurrent Code Mode searches

The [fixed replay](review/codemode-concurrent-replay.md) runs three real
jailed searches together and measures both publication and cleanup.
On December 11, median tool latency fell from 1428.5 to 902 ms on macOS.
The next live investigation should capture phase timings during a slow
window to identify why filesystem latency spiked.

## Checkpoint threshold hook

The [fixed replay](review/checkpoint-threshold-replay-2026-11-23.md) moves the
threshold hook to the running checkpoint passes that can consume its answer.
The held-assistant fixture returned the same planner action and used seven
SQLite queries for reload and plan, down from eight. The running-checkpoint
case retains its hook and still responds to a crossed threshold.

## Bounded inbox and snapshot read replay

The [fixed replay](review/bounded-read-replay-2026-11-23.md) follows three
paths from the November 23 profile. Crowded inbox rows fit newest prefixes
using exact encoded item sizes. Gateway escalations reuse each request's lookup
keys. Snapshot captures batch admitted payloads inside the existing SQLite
transaction. The replay preserves complete rows, missing IDs, snapshot cuts
and corruption faults. It records the measured latency and heap words,
including the gap between a 114-fold query reduction and a 1.86-fold speedup
for a complete 1,024-cell cut.

## Session insights: landed end to end (rewritten 2026-12-12)

Written against `insights/e2e-landing` at `4d04eb6ce` (base `main` at
`3487eac3b`). The owner wants to catch up on a session without rereading it, in
the web view and the desktop app. The design is
`design-notes/session-insights.md`, the contract is
[protocol-change/135](../protocol-change/135-session-insights.md) with its
addenda, and the page is named "Agent feed" in both clients.

**The previous edition was right about the plan and is now history.** The two
branches it named, `insights/e2e-maker` and `insights/e2e-reads`, are merged
into `insights/e2e-landing`, with `insights.switch` routed ahead of the other
commands in `client/daemon/insight_door.gleam`. The owner said yes on
2026-12-11 to changing the three tests the previous edition listed, and they
match 135 now. Its four "known gaps in the connection" are closed: a re-read
refused by the allowance keeps what the page showed (`insights_pane.kept`,
including the usual case where the heads themselves are refused); a rewound
row carries `mark_reset` and the page says "Not caught up yet: this session
was rewound"; `unavailable` is recorded as a skip reason in a 135 addendum of
2026-12-11; and `home.gleam` says when a home gets the page. The Agent feed
also scrolls now (it was cut off at the window's height).

### What works

With `[insights] development = "on"` and a `summarize` role, the owner turns a
session on with `insights.switch` (the first press answers `conflict` with the
recipient; the second, with that recipient copied, turns it on). The daemon
sends masked text to that model, cards appear under "May be waiting on you",
"Where it stands", "Results and caveats" and "From your messages", and "Mark
all caught up" survives a reload. A later task shows "N new since <mark>" with
the older cards folded under "Before you last caught up". Driven live on
2026-12-11 and 12-12 against an isolated daemon with GLM 5.3 Flash as both
main and `summarize` model (`~/loom-drives/ins-live`), in the web view and in
loom-desktop. The owner signed off on the pictures of both on 2026-12-12.

The first answer of the very first drive did not parse; the daemon retried once
and the retry worked, as 135 intends. After a second task the head reads
`behind` until the next brief, which 135 spaces 30 minutes apart.

**loom-desktop** reads the feed live on branch `insights/live-feed`: the four
commands, a sidebar entry and a Go menu command in release builds, and #1459's
author read from the reply card's `by`. Its decisions are a `LoomCore` value,
`InsightsFeed`, with a simulation model (rules G1 to G14), five blind-recall
patches, a host test, a contract test against this branch's `loomd`, and
headless UI scenarios. The desktop repository gained a `CLAUDE.md` that makes
that style the rule.

### Gates

- `make check` exit 0 at `364eb242d`; later runs at `4d04eb6ce` timed out only
  under other sessions' load (a storage property test passes alone, 19 of 19).
  The gated signoff on `4d04eb6ce` is the gate of record.
- `make doc-check` and `make client-check` exit 0 at `4d04eb6ce`.
- A report-only review of the whole landing found one high finding (the
  refused-heads re-read), fixed with a test that fails without it. Its
  low findings left open are listed below.

### Owner rulings, so that nobody asks again

- 135's eight accepted decisions of 2026-12-01 stand, except that there is no
  spending budget (2026-12-03).
- 2026-12-03: a count that was not sent, and a card above the covered point, do
  not hold back `mark_to` for a reader with no mark. A brief line above the
  covered point still does.
- 2026-12-03: during the trial only the socket command turns a session on; "Open
  now" is kept only while the page lives; the old triage code stays and new code
  is under `client/session_insight*`.
- 2026-12-03: store an author on each open problem (#1459).
- 2026-12-11: the three tests in `daemon_insight_door_test` and `gateway_test`
  change to match 135.
- 2026-12-12: loom-desktop features are written as a pure core with a
  simulation, not as shell classes.

### Next

1. Neither client can turn a session on: the switch is a socket command only
   (ruled for the trial). Giving the clients a switch is the next product step,
   and loom-desktop's control lane must first carry a refusal's whole body, so a
   `conflict`'s recipient reaches the app.
2. `insights.source` and `insights.delete` are served by the daemon (a saved
   session answers `not_resident` for both, per 135). Still open: the clients'
   source view; paged "Show all"; `insights.budget`; the terminal's lock state for a queued prompt; the sample.
3. The 135 verification tests not yet written (3, 4, 13, 16, 18, 23, 30, a
   door-level size test for 28 and the dialect matrix).
4. A per-card mark-read tick and a hide-read toggle, which the owner asked about
   and has not decided.
5. Review leftovers, all low: `cycle.reported` reads the whole branch after an
   off-press during a request (nothing is sent); the press-race cycle test does
   not assert the switch ended off; a kept head is never dropped for a listed
   session whose cards column is unreadable; 135 section 7 still calls `busy`
   "being deleted". Also from earlier reviews: the retry ladder is forgotten
   when a session is reopened, and the 60 second wake margin can lose an
   answered request.
6. loom-desktop's flag-on UI scenarios end `Unproven` on its dev cluster, which
   cannot produce a saved copy; proving them needs a way to start a session's
   Insights there.
7. Jev (#1420).

**A related bug.** The owner saw loom-desktop's transcript go blank during a
long live session. loom-desktop#22, a draft, moves the streaming reply into its
own region. It could not reproduce the hang, so it does not show that it fixes
it. It waits on the owner.

## The web view and the desktop app: the 2026-11-24 batch

This batch took items 1 to 3 and 6 of the November 23 list below, and step 1 of
the project-mode plan on #1167. Every loom PR here merged on local gates, each
checked by its own exit code, after a Fable review whose findings were fixed or
dispositioned on the PR. The gated signoff host was still unreachable.

**What landed in loom.**

- #1368: a steer refused because the parent's next-run queue is full
  (`NextRunFull`) now says so, instead of "no run open". The 119 addendum
  counts the 33rd held item and records a gap: an input held after the answer
  reached the strand and before its record settles waits for the strand's next
  run start, since settling does not wake the strand. `models.md` counts seven
  roles, with `router`.
- #1369: the terminal's ask read rests 15 s when the last read found no open
  ask (4 s otherwise), repaints when a stale card goes away, and is cancelled at
  quit. A `code_mode` ask, or a sub-strand's ask while another strand runs, ends
  no run, so it waits out the 15 s.
- #1370: 133 `///` blocks in `client/agency.gleam` and `client/advisor.gleam`
  that an earlier stanza sweep (a458c3931) left in reverse line order read top
  to bottom again.
- #1371: the project worker's question is drawn as Markdown, whole. The remote
  peek stays plain text: protocol-change/090 rules that a remote page is drawn
  as data, and the peek includes tool output. The Projects popover from the
  drive did not reproduce; no popover opens on a ticket click.
- #1372: on a stopped session page, the page's own session leaves the running
  group, so the count, the group heading and the rows agree; it reads "saved".
  The stopped notice takes its own row under the title, and the bar's controls
  stay on the title row.
- #1374: the admin page's folders go back to the inbox by history
  (`<loom-back>`). A session page opened from a bare `--session` link keeps its
  folders as text by design: an operating link grants one session, and giving
  it the owner's home was rejected (051 addendum, "the way back to the inbox").
  The facts the `.loom-inbox` frame hid show again; on a phone the role chip
  shrinks before the session name does.
- #1373: project settings (step 1 of #1167), rebased from 34 commits to 11. Per
  project `check`, `setup`, `publish` and the rest are held in the project's
  ledger and set with `loom project settings|set|unset|init` or the daemon
  commands `projects.settings`, `projects.set_settings` and `projects.propose`,
  all owner-only, with no restart. `propose` suggests a check and setup from
  named files in the repository and runs nothing. A check that finishes under a
  command the owner has since changed is not taken; the row reruns. Turning
  publish on by any write must name the URL. The 106 addendum has the shapes and
  refusals. git-cow ships in the release.

**What is open in loom-desktop.** Slices 3 and 5 of `docs/native-pass.md` are
built, reviewed and fixed, and held for one foreground UI run, since the screen
was locked for every run and 29 display-dependent scenarios were blocked:

- #8, slice 3: an Inbox menu (next and previous thread, open session, open in a
  new window, retry, close find, message session) with Allow and Deny moved
  into it, still enabled only while an armed approval card is in the focused
  window; context menus carry only actions that decide nothing, so no retry or
  close. Inbox threads are deduplicated across daemons.
- #9, slice 5: notifications for approvals, asks, stuck strands and failed runs
  only, with agent text labelled untrusted and escaped. A row posts only once
  its session was on the previous board and, for asks and stuck strands, once
  the feed had answered for it, so a daemon that connects late does not
  announce its backlog. Clicking opens the thread and decides nothing.

Merge both after `make uitest-foreground` passes with the screen unlocked; the
approval-menu scenario was not run on #8's final head. Slice 4 (native controls
in the reading pane) starts after #8 lands, since both touch the pane.
`archive_and_delete_ask_first` fails about one run in three on `main` and on
both branches, at the Stop Session step; it is a timing flake in that scenario.

**Next, in order.**

1. Merge loom-desktop #8 and #9 after a foreground UI run, then slice 4.
2. Project mode, step 2 of #1167: the web page slice (create a project by
   picking a workspace, a request composer, the ticket page with the diff, the
   check output and every action). Fix first: the bundled `erl` on the jail
   `PATH`, `loom project retry setup` returning `not_found`.
3. The fidelity pass against `design-notes/attention-inbox/final/mockup.html`,
   which is still the owner's first ask (below).
4. Session insights replaced insight triage on 2026-11-30. See the section
   "Session insights: the owner's priority" below. Nobody needs to mark the
   triage label sheet.

**Found in this batch and not done.**

- A session page's sidebar never shows "to review" for other sessions. Home
  computes it from its own worktree scan (`review_scan_rule.to_review`), which
  the session page does not run; giving every session page that scan is a new
  read capability and git reads per page. Decide whether the word is worth it.
- #1373 leaves three small items: a dropped stale check answer waits out the
  full deferral before its rerun, and the drop spends a retry attempt
  (`project_host.gleam`, `check_settled`); `loom project unset publish` cannot
  name the URL its refusal asks for, so the sentence should name the `set` form.
- loom-desktop: a session's composer still decides an approval with `/approve`
  by id prefix with no arming delay, and a card counts as armed while scrolled
  out of view.
- Plain text where Markdown may be meant, named by a review and not checked one
  by one: a ticket's messages and failure line in `projects.gleam`, ask prompts
  in `attention_thread.gleam`, held messages in `live.gleam`, memory notes.
- A pushed doorbell for asks would replace the terminal's poll;
  protocol-change/120 defers it.

## The web view and the desktop app: what is next (2026-11-23)

The owner's order, also posted on #1167: finish the web view's fidelity to the
attention-inbox mockup, then the desktop's Mac-native pass, then project mode
usable from the web. The work on the inbox itself is now built and has been
driven end to end. What is left is a list of fixes, and two pieces that wait on
the owner.

**Where the tree is.** `main` at `d0a8d99d0` (the merge of #1364). Every PR
below merged on 2026-11-23. The gated signoff host was unreachable all day, so
each landed on local gates, checked by exit code, plus a Fable review. Hex API
rate limits broke a `make check` run twice; that is environmental, and a rerun
passed.

**What landed.**

- *The inbox, before today.* The stack as #1316, then #1308, #1309, #1318 and
  #1322 as the queue #1328. #1330 stops a session that waits on the owner from
  also folding as quiet. #1331 admits any top-level navigation to
  `/ui/signin`. #1332 redesigns the first-run Home. The live-fixes branch
  fixed the blocked sidebar row, the strand dot touching the time, and the
  sidebar width (a `grip_rule` sidebar side, 180 to 480px, default 232px,
  saved under `loom.sidebar.width.v1`).
- *Asks.* #1348 draws an open ask as a card above the composer and draws the
  answer as readable text, not the wire record (protocol-change/130). #1350
  gives the ask a thread and a rail entry. #1355 holds wakes while an ask is
  open: they wait in `pending_next_run` (cap 32) and are placed after the
  answer (an addendum to protocol-change/119). #1357 adds the field hint.
  #1362 draws the ask card in the terminal (`Alt+a`, `Ctrl+s`), reading asks on
  its own connection. #1363 shows "asked" for other sessions in the sidebar:
  open asks are counted on the `sessions.activity` row (an addendum to
  protocol-change/050). The same PR marks a stopped page's rail out of date and
  offers "Go back".
- *Navigation and folders.* #1345 puts the inbox folders on every page that can
  draw them. #1353 is the folder picker in the web composer
  (protocol-change/132): the daemon lists directories below the owner's home
  for the owner's page alone, reads at most 1000 entries (a larger directory is
  refused, not cut), shows 200 rows, goes 8 levels deep, leaves out hidden names
  and `~/Library`, and refuses a link that leaves the home. The page sends an
  index or a depth, never a path, and the chosen folder reaches the daemon as
  the typed `~/` path that `new_folder.check` judges as before.
- *Stuck strands and the advisor.* #1351 dismisses a stuck strand
  (protocol-change/131). #1342 makes the advisor send one verdict per turn
  (`advise` returns `TerminateRun`). #1343 puts the model name in the stream head
  and one placement tag on it.
- *Insights.* #1352 is the insight triage design note. #1358 folds insights
  into Updates. #1359 adds the top-across-sessions band.
- *Sidebar timers and quotes.* #1361 wakes the sidebar for its own reads, so
  its timers stay live. #1364 draws inbox quotes as Markdown (`block_clip`,
  `markdown_view.quoted`; addenda to protocol-change/125 and 050), and
  `last_message` now keeps its newlines.
- *loom-desktop* (`Roasbeef/loom-desktop`): #1 to #4 are the inbox port,
  answering asks and native slice 1. #6 draws the ask card in the session
  screen, above the composer. #7 is native slice 2, the inbox as a split view
  with one selection.

**The drive.** A fresh daemon built from `main` at `d0a8d99d0`, with the fake
model scripted by `scripts/web_seed` (the harness commit on
`drive/inbox-e2e`). Features a to m all passed. Screenshots are in
`~/loom-drives/inbox-e2e/` and are not committed.

- a: Home lands on the threads, or on the new-session form when nothing waits.
- b: an approval thread shows its evidence and is decided from the session's
  dock.
- c: an ask with every answer kind; the typed values arrive as typed.
- d: a notice appears under Finds, in the live rail, and pinned in the review
  pane.
- e: the review pane shows worktree hunks; a verdict, a find action and a file
  comment go out in one Send, with a receipt.
- f: Queue and Steer from an Update thread; the held input is shown.
- g: the rail pins asks, approvals and stuck strands, folds insights, and jumps
  to the stream row.
- h: a stuck delegate's thread retries.
- i: a project ticket at `person/answer` has a thread with Answer, Close and
  Stop. A second drive reached `person/check` (now drawn raw) and pressed Retry
  on a ticket whose worker was stopped, which started a new worker.
- j: ask and notice work from a `code_mode` program.
- k: a restart keeps a pending approval counted.
- l: the phone viewport shows the inbox and the live sheet.
- m: an observer sees the threads and has no controls.

The drive checked behaviour, not pixels. The comparison against
`design-notes/attention-inbox/final/mockup.html` at desktop and phone widths
has not been repeated since these PRs, so the fidelity pass below is still
open. The one thing seen and not confirmed: the Projects folder popover may
stay drawn after a ticket thread is clicked.

**Next, in order.** Items 1 to 3 are done or held as the November 24 batch
above records; items 4 and 5 carry over to its list.

1. **Desktop native slices 3 to 5** (`docs/native-pass.md` in loom-desktop).
   Slice 3 is the quote's dashed border. Check the detail and digest views in
   `Attention.swift` now that `last_message` can hold newlines. Slice 2 is
   merged (#7).
2. **Web fixes the drive found**, each a small PR.
   - A session page's sidebar never shows "to review" for other sessions:
     `component.gleam` passes `NothingToRead` on every row.
   - The stopped notice overlaps the top bar's chips, and "N running" stays
     stale on a stopped page.
   - Flat text where Markdown is expected: the project worker's question
     (`projects.gleam`) and the remote's said text (`peek.gleam`).
   - The Projects popover that may stay open after a ticket click.
   - The admin page and a session page opened from a bare link cannot get back
     to the inbox, because neither can mint a home ticket. Their folders are
     still text.
   - Facts that the `.loom-inbox` CSS hides: `tag-code` on the admin page,
     the state headings, the session subtitle, and the role chip on a phone.
3. **Terminal asks.**
   - Poll less often when no ask is open: each attached terminal reconnects
     every 4 s.
   - Repaint when `ask_control` sees a session mismatch.
   - Cancel the Asks job at quit.
   - Watch `tui_e2e_test.the_real_tui_drives_the_real_server`. It failed once
     under full load and passed alone. Write the log to a file before a rerun.
4. **Project mode usable from the web** (the project mode section below, and
   the 2026-11-21 plan on #1167).
5. **Insight triage** was replaced on 2026-11-30 by session insights (the
   section below). Nothing is owed here.

**The fidelity pass is still the owner's first ask.** Their words: 100%
fidelity to the mockups, and do not feel attached to the earlier versions. The
method is a fresh daemon with sessions seeded in every state (running, idle,
needs-you, saved, blocked, failed start, moving, relayed), each page captured
at desktop and phone widths beside the mockup's frames, every difference
listed, and fixes in slices with before and after captures. The seed now
covers most of those states. Section 7 of the design note lists the deliberate
departures; argue each against the mockup, not against the code. The owner's
list from the 2026-11-23 release, as the PRs above answer it:

- Navigation, the ask card above the composer, the answer shown as JSON, the
  folder choice, the sidebar's width and blocked rows, and the stream's strand
  dot: fixed by #1345, #1348, #1353 and the live-fixes branch. Confirm each on
  the owner's next release; the drive covered the behaviour, not the layout.
- The ask thread's layout (the question drawn twice, an option's description
  placed inconsistently, "Other" as a radio beside a field, tracked capital
  headers, three button styles in one pane) was the subject of #1348 and #1350.
  No capture has compared the result with the mockup, so treat it as open.

**Smaller follow-ups the owner's passkey test raised.**

- A signal for whether a model is usable. Home cannot tell today.
- A banner on the owner's page that offers to add a passkey while the account
  has none.
- Phone widths for the pages other than Home and a session.
- Recheck that the top bar does not clip at narrow widths.

**Open PRs older than this work.** None is in `main`; each has commits
`main` lacks. #1243 (the epmd test fix) is mergeable. #1297 and #1158 are
mergeable drafts. The other twelve conflict with `main`: #395, #396, #397,
#433, #486, #508, #822, #1000, #1044, #1105, #1181 and #1183. Each needs a
rebase, or a close with a note saying what superseded it. Ask the owner before
closing any of them.

## Platform-selected JSON decoding

[The fixed compatibility and storage replay](review/platform-json-2026-11-09.md)
evaluates OTP callbacks against main `72b8aadd2`. `json_codec.Codec` exposes
immutable callbacks, with native parsing on Erlang and the reference parser on
JavaScript. Encoding stays portable after compact-object regressions in the
experimental native encoder. Storage, provider and client byte boundaries select
the codec; pure core and application schemas retain their existing boundaries.
[The package README](../packages/json_codec/README.md) maps the implementation.

The reviewed implementation `61b1f5b18` preserves 25,700 complete parser results,
1,789 encoder byte strings and the existing output-binary ownership. Five
semantic mutants are rejected, native/fallback call counts are witnessed and
the unchanged-candidate control fails specifically with `no_improvement`.
Fixed register/transcript decoding measures 3.04×/5.45× wall speedups and
74.74%/91.60% fewer heap words. The uncached SQLite fixture improves 2.69× with
87.61% fewer actor heap words; warm hits allocate identically. These are fixed
synthetic workloads, not installed daemon CPU, RSS or latency measurements.

Independent review found and closed exponent-only negative-zero sign loss:
zero-valued floats now use the original-input reference parse. The package's
FFI exception is confined by ADR-023; no pure-package external, cache policy,
wire shape, operator setting or live daemon change is part of the work. Final
end-to-end, static, hosted and signoff receipts are recorded separately in the
PR. A PR does not establish live rollout readiness.

## November 9 live profile and whitespace replay

The [fresh profile and fixed replay](review/live-profile-2026-11-09.md) pin both
the running daemon and source baseline to `661dca824`. SQLite reads remain
prominent in sampled stacks. A separate allocation trace identifies JSON work,
including 23.24 MB in whitespace scanning. The owner-approved inspector-only
loopback mapping preserves the existing TLS identity and authentication after
the machine's Tailscale address changed; no daemon or network configuration
was changed.

The private JSON whitespace match now binds a suffix only after a permitted
literal byte matches. A symmetric replay preserves 25,634 complete results,
rejects three semantic mutants and fails the candidate-as-baseline control.
Compact/padded fixture heap words fall 5.33% to 8.67%, with roughly flat reduction
counts; no installed CPU, RSS or latency saving is established. The proof names
its source and measurement limits. PR validation records end-to-end checks,
independent review and hosted outcomes separately.

## Code-mode configuration capture

`CodeMode.submit` now dispatches `Run` and `Launch` through one closure.
The handle-only `Background` still controls whether asynchronous modes are
advertised. The client capture test inspects the registered tool's actual
closure environments and pins one configuration copy, including payload
growth with sharing unfolded. Approval retries still submit `Run` once more
with appended grants; executor launches still go through owner admission.

Local `make check-tools` passes all 818 tests, and the 48 client escalation
tests pass. Client and tools lint have no errors. Full client and real-helper
E2E signoff belongs to CI: this nested macOS jail and deep checkout produce
helper-start and Unix-socket-path fixture failures. Historical figures in
`startup-and-memory.md` are not current installed RSS savings.

## Host-defined code-mode seams (protocol-change/111)

A host that embeds Loom can give a session its own code-mode seam:
`client/host_seam.HostSeam` narrows the `cap/*` imports, withholds named
capabilities, and adds a generated `cap/<name>` whose functions are the host's
own tools. [Protocol-change 111](../protocol-change/111-host-code-mode-seam.md)
is the design and the threat model; `docs/architecture/code-mode.md`, "A seam
the host defines", is the map. The consumer is aegis's `cap/aegis` on its
untrusted runner pod.

- **Built:** the generator target (`mcp/codegen.generate_host`), the arm that
  runs the host's tool after `tool_gate.holding`, the seam on executors through
  `McpPlan.host` (remote protocol version 7), owner-side admission
  (`host_seam.owner_admits`), and the untrusted link's rule that a host call
  names an in-flight `code_mode` call. `serve.Settings.code_mode_host` wires it.
- **Rulings not to reopen:** a host function is a host `tool.Tool`, not a
  handler closure, so a program call and a direct call share one `run`; host
  calls travel as owner-bound capabilities over 109's callbacks, not a route of
  their own; a host seam only narrows.
- **Not done:** background programs reach no host module over the untrusted
  link (the rule needs a foreground `run`). Aegis must still place its sessions'
  workspaces on the runner through Loom's `Reach` (its 068's L5) before it can
  use this. No live drive with a model has been run.

## Untrusted executors (issue #1196, protocol-change/109)

An `[executors.<name>]` row can now say `trust = "untrusted"`: the executor is
never a distribution peer, and the orchestrator reaches it over a TLS 1.3 link
with a pinned leaf on each side, carrying 078's vocabulary as JSON frames.
[Protocol-change 109](../protocol-change/109-untrusted-executors.md) is the
design and the threat model; `docs/architecture/distributed.md`, "Untrusted
executors", is the map. The consumer is aegis, whose review pod runs
attacker-influenced code and must not be a peer.

- **Built (slice 1):** the link (`client/remote/untrusted_link`) and the gateway
  (`untrusted_gateway`), the wire and its total codec, the bridge between them
  and 078's subject-carrying messages, `[executor_link]` and
  `[executor_listener]`, tool calls with recovery and cancel, owner callbacks
  checked per binding, and state transport (pulled, never pushed).
- **Built (slice 2, stacked on slice 1):** background code mode. `StartExecution`
  and `StopExecution` are requests, `LaunchExecution` and `InteractExecution`
  callbacks; a program's capability reaches the owner only while its start is
  outstanding, and a launch or an interaction only from a `code_mode` call in
  flight. The wire version is 2.
- **Rulings not to reopen:** the cut stays at `ToolSurface.run` (no per-file
  RPC, no path on the wire); the link stands where the host's address was, so
  the surface and owner port are unchanged; no Erlang term crosses; a callback
  that names a call must name one the link has in flight, and an escalation must
  match it exactly.
- **Not done:** remote evolution, and a broker tunnel for non-tool callers
  (project hooks, goal checks, Git observation, the worktree diff), which are
  refused on an untrusted executor (slices 3 and 4 of 109). The
  links and the gateway are not restarted by a supervisor. No live drive with a
  real model or a real aegis pod has been run.

## Strand register decoding replay

The [fixed replay](review/strand-poll-replay-2026-11-05.md) isolates the
remaining strand control-read cost on main `b103ddd28`. A private first-match
field walk in `machine/codec` removes lookup closures/callbacks while preserving
all four fresh reads, typed decoding and corruption refusal. Across real memory
and SQLite writers with held assistant/summary requests, VM reductions fall
5.14% to 8.14% and caller allocation falls 1.97% to 2.85%. End-to-end CPU/wall
timings are mixed; no elapsed-time or installed-memory saving is claimed.

Full poll answers/read traces match in 1,356 comparisons, with 1,272 additional
complete typed-value/corruption-record comparisons. Four isolated semantic
mutants are rejected, and the candidate-as-baseline control fails the combined
improvement guard. All 890 selected native tests, the new properties on Erlang
and Node, and house lint pass. The PR records independent review, hosted results
and current merge rules separately. No public interface, dependency, cache,
timer or live process changed. Raw evidence is under
`.notes/benchmarks/strand-poll/`.

## November 4 live profile

The [fresh CPU/memory profile](review/live-profile-2026-11-04.md) measures
installed daemon `be9d81d843`, including PR #1153. Uninstrumented windows use
7.06% and 13.13% of one core; closing RSS is 499.42 MiB and footprint 548 MB.
The sampled CPU candidate remains SQLite register/snapshot queries (92 of 153
active samples). In the separate selected allocation trace, strand runtime
accounts for 63.6% and JSON 10.4%, with 19.43 MB total over 15.355 seconds. A
node-wide cache probe records 2,350 reads and 86 decodes; these observations do
not justify another cache. Closing VM allocation is 478.58 MiB across 807
processes, with a largest process of 10.65 MiB and maximum mailbox length of
one. These are capacity and activity measurements, not a leak diagnosis or
a matched installed-savings percentage.

Next, replay strand wait/poll register reads at a fixed workload and separate
message copying from typed payload decoding, preserving fresh sequence checks
and corruption refusal. Raw artifacts and the validator are in this tree's
`.notes/profiles/2026-11-04/`. That profiling round made no production or implementation
change. The older sections retain their historical workload/build limits.

## Distributed runtime acceptance: #1137 closed (2026-11-24)

All four exit criteria of #1137 have been driven on two machines (a laptop and a
Linux box on the tailnet) with real models and keyless executors, and the issue
is closed. The [record](review/distributed-1137.md) has the numbers; its last
two sections, "Two-machine drive" and "Criterion 1: the laptop daemon frozen",
are the ones to read. Earlier statements in this file that criterion 1 was not
ticked, or that the drive's defects were unfixed, are out of date.

- **Criteria 2, 3 and 4** passed on 2026-11-19 and 20 at `4850c2274`: a move
  to the box, eight children on eight executors (106 s, 103 tests OK), and page
  parity with a dropped link that recovered in 6 s.
- **Criterion 1** passed at `a8f5dc379` with the laptop daemon frozen by
  SIGSTOP for ten minutes while five child commits landed on the box; the link
  came back unaided, and the parent joined, merged and pushed. A real lid close
  with a child running is still not shown. What a freeze leaves out (a new
  network address and a clock jump after wake) was covered only by the one real
  sleep of 2026-11-20, where the link returned four minutes after the wake.
- **The drive's defects are fixed**: #1325 (move refusal and provisioned rows,
  the relayed page and moved sessions, an unstated `context` refused under
  protocol-change/129, the snapshot merge advice) and #1347 (home and admin keys
  of another page). #1346 added archiving of a moved-away stub and documented
  the `from_node` and Rows custody trust limits.
- **Left open on purpose**, each with its own issue: #1042 (the laptop sees only
  a child's first run; needs a ruling on a box-to-laptop run report), #1136
  (offer the operator's models to a session on another orchestrator), #1340
  (cross-node session messaging and presence), #1341 (orchestrator failover),
  and protocol-change/118 phase 1, chunked move transfer (draft PR #1297; no
  criterion depends on transfer speed).
- **Not driven:** criterion 3 on a pool of untrusted microVM guests. The tier
  it needs is complete (#85, closed 2026-11-19, with seeded children on guests
  through `loom vm up --workspace-mode worktree`), so this is a drive still to
  run, not a blocker.
- **Building the web assets on macOS** no longer needs a hand re-sign of
  Tailwind: `scripts/web_assets.sh` re-signs the downloaded binary ad hoc and
  retries when its signature does not verify (#1381).

## TLS launch preflight (issue #1137)

The owner approved this slice for code and isolated tests, not a live upgrade.
[Protocol 106](../protocol-change/106-launch-preflight.md) records the private
launch witness, read-only staged validation and fenced replacement.
The [review record](review/launch-preflight-1137.md) and
[PR #1146](https://github.com/Roasbeef/loom/pull/1146) separate the focused,
installed-update and full-gate evidence. At `074b22c6c`, both affected shards,
raw hosted checks, strict skip censuses and Linux signoff passed. The current
integration also includes merged #1148; that combined head requires fresh
validation before merge. No live upgrade is authorized.
Repository handoff, child custody, movement and page relay have since been
driven on two machines; the section above says what remains open under #1137.

## Owned memory sessions (PR #1171)

Embedders outside Loom's supervision tree can use
`session.open_memory_owned` to obtain a session and a separate retirement
callback. The owner drains runtime work and readers before invoking it. The
callback seals the store, requests an orderly stop, and waits for the storage
actor to exit. Ordinary `open_memory` and `close` retain their seal-only
lifetime.

Retirement installs its monitor without a separate liveness check. A `noproc`
notification means the actor is already absent and cleanup is complete; other
observed abnormal exits remain faults. Sequential and concurrent retirement
are covered in the storage tests. The concurrent test exercises competing
callers but does not force the original check-to-monitor scheduling window.

## Project mode (#1167): steps 1 to 4 merged, 2026-11-29

This section was rewritten on November 29 against `main` at `8434e7522`.
Every PR below merged on local gates, each checked by its own exit code,
after a Fable review whose findings were fixed. The signoff host was still
unreachable. Read [docs/architecture/project-mode.md](architecture/project-mode.md)
first; its Known gaps section lists what is open in the code.

**What landed since #1164.**

- #1383, #1386 and #1409: the project page in the web view. You can create a
  project, ask it for work, and open tickets with their diff and check output.
  The page is drawn from the daemon's `projects.*` commands.
- #1388, #1394, #1396, #1403 and #1405: Jev routing. With `[project] router =
  "jev"`, Jev reads each incoming project message first and the key comes
  from `JEV_API_KEY`. `[[project.agent]]` is optional: a catalogue of worker
  models Jev may pick from, not the router itself.
- #1410: a project's actor restarts. The `project_book` table process
  restarts a failed project at most 3 times in 300 s and then gives up with a
  log line. The seat resolves its handle on every call, so it never holds a
  dead one. The router pin is applied at boot.
- #1414: the GitHub source and rule presets on the page. The poller sends
  `If-None-Match` and treats a 304 as unchanged. GitHub's tags are 68 bytes
  and a ledger cursor holds 64, so only the opaque part is stored. A blank
  allow list admits no one, because Loom posts as the owner's own login and
  drops its own comments.
- #1415: the project page is two panes, like the inbox. The right pane is the
  one ticket view (`ticket_thread.pane`); the old ticket page is gone, so the
  inbox and the project page can no longer disagree about what a ticket
  offers. A ticket whose check failed carries Recheck, drawn only when the
  daemon lists `recheck` and owner-checked by `recheck_ticket_for`. A Sonnet
  council chose this layout over two others; its dissent was that a 388 px
  left pane may be cramped.
- #1417: the attention-fidelity list is closed. Approvals are titled by what
  they want. An option press stages the answer (K5). The rail says how many
  running sessions it read. The headline count includes project sessions.
- #1416: `make gen-client` provisions the pinned Tailwind 4.3.5 again, so a
  fresh worktree builds the stylesheet without hand-copying a binary.

**Rulings not to reopen.** Typed routing with no free text for a worker.
`auto` per source and rule, and only after a passing live verdict. The host
runs the check, the push and the pull request. A person's turn is recorded
with explicit strength. Inferred text never reaches an explicit worker, and
inferred work is published only by a person. A replay pass unlocks nothing.
An inferred worker has no network. The project page is two panes with one
ticket view (#1415).

**Not verified live.** Every model account the drives use was out of credit
on November 28 and 29: Baseten answered 402, and Gemini 429 at its monthly
cap. So the #1415 and #1417 captures are partly renders of the real view
code over test fixtures, and the PRs say which. These were never seen
against a live model:

- the failed-check ticket before and after Recheck;
- an option pick surviving a submit in a real browser (K5).

The #1414 capture drive's router never turned requests into tickets. Its
daemon log has `glance.unusable ... provider returned http 402`, so the
likely cause is the same empty account, not project mode. Confirm it with a
funded key before treating it as explained.

**Never run.** Linux jail enforcement of a worker, publishing against real
GitHub, posted replies, remote workers.

**Next, in order.** #1167's body carries the same list, kept current.

1. Fund a model account and re-drive the two unverified items above, then
   confirm the #1414 router failure was the 402.
2. Step 5 on #1167: a real GitHub poll and publish. It waits on the owner's
   choice of repository; on November 29 the owner said to wait.
3. Step 6: a final drive of two real tasks, Loom and magi, from the page
   alone, at 1440 and 390 px, ending in an opened pull request.
4. Publish is drawn on the ticket pane, behind one confirm click, when the
   daemon lists it, which it does only for a project that lets the host push
   (protocol-change/051, the addendum "a ticket's pane draws Publish"). It
   has not been pressed against real GitHub; that is step 5.
5. Add `scripts/web_assets.sh` and `packages/web_client/gleam.toml` to the
   stylesheet's digest inputs, so a Tailwind bump stales the gate.
6. A Linux drive of a worker's jail.

**Still open from before.** A session that dies before it is bound to an
assignment is not noticed. `token_ceiling` is parsed and nothing consumes
it. One worker read `worker_failed` after a graceful restart, with no cause
found. magi's `make unit` is red in the jail and green on the host.

**Turning Jev on.** Put `[project] router = "jev"` in `loom.toml`, export
`JEV_API_KEY`, and restart the daemon. A daemon built before #1403 refuses
the key. After the restart, read the daemon log for a missing-key warning.

**How the captures were made.** Each PR in this batch carries captures at
1440 px light and dark, and 390 px light, on an `assets/<branch>` ref,
because the owner reviews UI changes from them. With a funded model, a
drive is an isolated daemon (its own state dir, port and `HOME`) driven
through `agent-browser` and Chrome for Testing. Keep the drive's workspace
under that `HOME`, because the folder picker only searches there. Without a
model, the captures for #1417 drove `home.update` through the messages the
tests use, rendered `home.view` to HTML with `element.to_string`, and served
it with the built stylesheet and `web_client.mjs`. Wait out the rail's 180 ms
width transition before a shot after any viewport change; an early shot
caught a half-width rail and looked like a layout bug.

## MicroVM executor tier (issue #85)

Two branches carry the tier. `microvm/libkrun-launcher` (PR #1154) is the
first slice: the `loom-vm` launcher, the Landlock libkrunfw, the guest root,
the executor-in-a-guest link and the node credential mask.
`microvm/dev-experience`, cut from its tip, is the developer path recorded in
ADR-022's "developer path" addendum. Neither has a hosted CI run.

- **One flag (owner, 2026-11-13):** `loom --vm` in any repository sets the
  artifacts up if needed, boots or resumes that workspace's guest and opens
  the session with its tools in it; `loom run -p ... --vm` does the same
  headless. Each workspace has its own guest, named by
  `vm_spec.guest_name_for`, run by `loomd vm ensure` (`vm_cli.ensure`,
  `vm_spec.ensure_step`) and found again from the directory alone. Guests stay
  standing `loom-vm run` processes outside the daemon; no daemon-owned guest
  and no pool driver was chosen. `ensure` refuses a guest an older loom made
  over distribution, naming `loom vm sync`, `loom vm rm --yes` and `loom vm
  up`; the launcher's `daemon=required` retry (`tui/vm_ensure`) was deleted on
  2026-11-18, since no guest joins a deployment. Not done: the web
  new-session form; stopping idle guests; reattaching a session after a guest
  restart (`remote/reattach-after-executor-restart`). Progress is live on the
  interactive launch (standard error to `/dev/tty` through `/bin/sh`) and shown
  at the end for `loom run --vm`. The live check passed on a real release build:
  cold, warm, a second and a third workspace, and the daemon-required retry,
  all before guests moved to the untrusted link (below); it has not been
  repeated since.
- **What a developer runs (the long form):** `loom-vm setup --release TAG` (or
  `make vmm-install-dev` from a checkout), then `loom vm up --workspace DIR`,
  then `loom --executor vm --workspace NAME`. `loom vm down` stops the guest and
  `loom vm status` reports it. A second `up` resumes the guest's checkout and
  its state disk; `--fresh` starts both again. `--github gh|env|off` (default
  `gh`) chooses the token the credential proxy injects, and a resume keeps the
  choice recorded in `<vm home>/<name>/github`; the guest only ever holds a
  placeholder.
- **Verified on an Apple Silicon Mac:** `daemon_shipped_microvm_test` drives
  `loom vm up`. An orchestrator on the host runs a scripted turn whose
  jailed `bash` call shows the Landlock guest kernel and loom-exec, cannot
  read the node's cookie, and sees only the placeholder token. With
  `LOOM_VM_GITHUB_LIVE=1`, GitHub answers `/zen` with 200 and the injected
  fake token with 401 on `/user`. A host-side grep finds the fake token
  nowhere under the guest's directory. After `down` and `up`, a new session
  reads a file the first one wrote. A cold `up` takes about 7 s and a resume
  about 4 s.
- **Fixed on the way:** an executor's distribution key and cookie, and then
  the standing guest's deployment and the home's `.erlang.cookie`, were
  readable from host jails; all are masked now. Formatting the state disk in
  the guest shortened its image by 64 KiB, which refused the next boot;
  `loom-vm` restores the size. A symlinked guest root was booted in place of
  a private copy.
- **Ruled (owner, 2026-11-01):** a standing guest run by `loom vm`, separate
  from the daemon; the local daemon as a loopback-bound distribution member
  (protocol-change/106); prebuilt artifacts on GHCR and the release; the
  agent pushes from the guest through the credential proxy, superseding
  #214's no-injection line and #1137's owner-pushes ruling for this tier; a
  persistent state disk per guest. `loom vm sync` is #1155.
- **Several guests, one deployment (2026-11-02; superseded for new guests on
  2026-11-17, bring-up deleted 2026-11-18, `rm` teardown kept for old guests):**
  `loom vm up` minted in ledger mode and sealed the authority key under
  `<vm home>/authority/<id>/`. A `loom.toml` that held a ledger deployment got
  a new guest enrolled through the running daemon (`ledger_cli.enroll_member`);
  `rm` revokes it (`ledger_cli.revoke_member`, `vm_spec.deployment_state`) and
  removes the minting guest last. A static deployment is refused, and so is a
  join with the daemon down or the key elsewhere. The live test joins a second
  guest and places a session on each. A guest is reached only from the
  orchestrators of its host; executor-to-executor placement is #1137. Not done:
  a join whose entry was signed but whose bundle could not be written has to be
  finished with `loom distribution renew`. A join the daemon did not take
  fails with the bundle kept, and `up` resumes from it after the operator's
  `loom distribution import`; that path is covered by pure tests and has no
  live step.
- **Linux x86_64 booted (2026-11-13, branch `vmm/linux-host`):** on an Ubuntu
  24.04 box with two cores, `loom-vm probe` is usable, a native build gives
  libkrun v1.19.7, a 6.12.91-loom-landlock `libkrunfw.so.5` (10 minutes) and a
  guest root, `loom vm up/down/up/list/rm` work, and
  `daemon_shipped_microvm_test` passes (207 s, no live GitHub steps). Found on
  the way and fixed: the firmware script's x86_64 refusal is now a check that
  the kernel matches the library; the guest init renumbers the loom user to the
  host user's ids when a rootless runner cannot chown; the image drops setuid
  bits; `Start` raises the open-file limit and refuses a hard limit under
  65,536; the runner path is symlink-resolved so `down` stops it. Read
  "A Linux host" in microvm.md before trusting it: rootless Linux gives the
  loom user every file in the guest root, `--provision` with packages is not
  expected to work there, and the box's runs needed a raised hard open-file
  limit, a git built from source for `vm sync` and crun for podman.
- **Unverified:** `.github/workflows/vmm-release.yml` has never run; the GHCR
  package must be made public once by hand after the first publish;
  `setup --release` has never downloaded a real release; no real push with a
  real token has been made; a privileged Linux runner, Linux arm64, and the
  live GitHub steps on Linux have not run.
- **Open:** a pool driver and a guest per session; the remaining #214 pieces
  (proxy as the only egress path, per-call allowlists, an enforcement-report
  entry, a self-test probe) before `narrow_unenforceable` stops downgrading
  for guests; whether the proxy should refuse private address ranges, which
  would break a GitHub Enterprise allowlist; a node key installed by `loom
  distribution install` outside the state root is still unmasked for host
  sessions (the cookie is masked); a Linux runner download, which needs a
  `vmm-release.yml` job for the runner and `libkrunfw-landlock-linux-x86_64.so.5`,
  a libkrun asset (the runner links it and Ubuntu has none), a `releaseAssets`
  entry for linux/x86_64 and a place for `setup` to put libkrun; Firecracker.
- **The untrusted link is the default (owner, 2026-11-13; built 2026-11-17,
  branch `vm/untrusted-default`):** `loom vm up`, `loom vm ensure` and so
  `loom --vm` reach every guest over protocol-change/109's TLS link, with no
  flag (`vm_link.settle`). `--link untrusted` is accepted as a no-op for one
  release and no longer advertised; `--link distribution` is refused. A guest
  an older loom made over distribution is refused before anything is written,
  naming `loom vm sync`, `loom vm rm --yes` and `loom vm up`; `status` and
  `list` show its link, and `rm` keeps its distribution teardown. A running
  daemon learns of a new guest through `executors.reload`
  (protocol-change/116), and the broker tunnel (protocol-change/117, wire
  version 5) carries goal checks, the Changes tab with the peer view, and the
  session's Git baseline; imported hooks and remote evolution stay refused.
  ADR-022's addendum of 2026-11-17 records the ruling. `daemon_shipped_microvm_test`
  now runs every step on guests made with no flag, plus a migration step over
  fabricated distribution traces; that rewrite has not yet run against a built
  guest image.
- **The distribution bring-up is deleted from `loom vm` (2026-11-18, branch
  `vm/delete-distribution-up`):** design note slice 5, first part. `bring_up`
  calls `bring_up_linked` directly. Gone: `deployment`, `begin`, `join`, the
  ledger staging and authority sealing, `enroll`, `install`, `stage`,
  `stage_node`, `boot`, `on_link`, `vm_spec.deployment_plan`, the join
  decisions, `with_loopback_listener`, and the `NeedsDaemon` ending (status 75,
  `daemon=required`) with the launcher's retry in `tui/vm_ensure`. Kept for old
  guests: the classifier and the refusal (`vm_link`), `status`, `list`, `logs`,
  `down` and `sync`, and the whole `rm` teardown (`plan_teardown`, the cookie
  state, the sealed-key removal and the forced revoke). Kept for the untrusted
  path: the daemon observation and the stop-or-name fallback for a daemon that
  cannot reload. Next: the second part of slice 5, deleting the `rm` teardown
  once an old guest cannot exist; hooks over the tunnel once a trust command
  exists and 117's preconditions are built; remote evolution on a guest with
  109's slice 4.

## Correction: a Blue-tier entry must name its cyber access program

**Superseded on 2026-12-21.** The comparison this section says was never made
has been made, and it shows the opposite: on `codex-subscription`, omitting the
program is served `daybreak_blue` and naming it is served `standard`
(`docs/codex-subscription.md`, "Observe the served model and access program").
Subscription entries should drop `cyber_access`.

A `codex-subscription` session against `gpt-daybreak-blue-latest` began failing
with `provider stream error (cyber_policy)` at `seq=3` after several days of
working. The failing session's header read `codex-daybreak-blue`, and
`[profiles.codex-blue]` routes `main` to that entry. The session store is a
protected path, so this is header and catalogue evidence rather than a read
transcript.

That model is Blue-tier: it gets Daybreak Blue only when the program is
selected, and otherwise falls back to Standard safeguards
(`AccessProgramsParam.cyber`). Standard safeguards refuse ordinary
defensive-security work, and `cyber_policy` is a permanent code, so the attempt
is terminal: never retried, never walked to another target. The entry named no
`cyber_access`, so it requested Standard guards by omission.

The trigger was not a Loom commit. `6a2d8f4b4` dropped `access_programs` from
subscription bodies, but only an entry that configures `cyber_access` ever
attaches a selection, and this entry configured none: its wire bytes were
identical before and after that commit. The change is in how the endpoint
resolves an omitted program, which is consistent with the same week's Codex
work making Daybreak an explicit opt-in. That reading stays a hypothesis: no
comparison request was made, and nothing here dates the server change.

`6a2d8f4b4` was still a real and separate hazard. It silently discarded a
selection from any entry that did configure one, such as `codex-sol-6-blue`,
and its rationale inverted the contract. Subscription bodies forward the
operator's selection again, and both regression tests assert the forwarded
program. Entries that configure no selection still omit, which is correct for
a model without a Cyber tier and wrong for a Blue-tier one.

So the fix has two halves and only this tree carries one. A `codex-subscription`
entry for a Blue-tier model must also name its program, as
`cyber_access = "daybreak_blue"`. That is per-user configuration in
`loom.toml`, outside this workspace, and is recorded here rather than applied.

## JSON string cursor allocation

The [profile follow-up](review/json-cursor-2026-10-30.md) keeps one origin cursor
through simple JSON escapes and reconstructs exact source positions only at a
closing quote, Unicode escape or refusal. Against main `c06d33430`, the fixed
transcript fixture uses 28.6% fewer heap words and 20.1% less median VM CPU;
dense escapes use about 51% fewer words. Grammar, full corruption reports,
portable source and output-binary ownership remain unchanged. No installed
memory or whole-daemon CPU savings are claimed.

All 169 native core tests and 23,004 complete baseline/candidate comparisons
pass. Four semantic mutants are rejected and the unchanged-candidate control
fails the allocation guard. Independent Astra review found no actionable
issues. The branch PR records broad native/E2E, hosted and exact-head Linux
readiness; focused measurements alone do not complete those gates. The full
supplemental JavaScript core suite retains the same nine baseline failures,
with all new cursor properties passing on both implementations. No assertion,
test, dependency, public interface or live process policy changed.

## Mermaid failure diagnostics

`codex/mermaid-error-details` adds a bounded exception message above the open
source fallback. The [verification record](review/mermaid-error-details-2026-10-30.md)
records the screenshot reproducer, failing-before regression, 1,678 focused
Gleam tests, five FFI checks, all 28 real-browser checks and independent review.
The [protocol 091 addendum](../protocol-change/091-isolated-mermaid-diagrams.md#addendum-failure-diagnostics-2026-10-30)
keeps the diagnostic as bounded text under the existing frame identity,
revision, sandbox and content-policy checks. Integration with main preserved
the catalogue/profile handoff below; exact-head hosted and Linux validation
are being repeated on that integration. No live update was performed.

## Current local CPU and memory profile

Baseline `ccb795759` on October 30, 2026. The [current profile](review/live-profile-2026-10-30.md)
confirms the installed daemon includes the evolution and catalogue repairs,
superseding the older installed-version observations below. The quiet OS window
used 6.54% of one core at about 345 to 360 MiB RSS; a later uninstrumented active
window used 63.51% at about 413 to 441 MiB RSS. Pickglass's active sample ranks
register/snapshot SQLite work first, with web rendering secondary. The active
allocation trace counts 356.28 MiB over 17.165 seconds, at least 65.6% in JSON;
2,311 register-cache reads required only 104 decode calls. The closing VM census
is 348.28 MiB allocated across 503 processes. These are changing workloads,
not matched savings or proof of a leak.

Next, reproduce register/snapshot polling and subscribed-view work in a fixed
replay before changing caching or serialization. Captures and the validator
are in this worktree's `.notes/profiles/2026-10-30/`. No production process was
upgraded, restarted, collected or retired during this round. The historical
sections below retain their recorded scope; unrelated CI readiness was not
revalidated for this observation-only work.

## Session hot-path scoped bulk reads

The previous edition left scoped multi-key design open after measuring the
point-read regression. That is now settled by owner-approved
[protocol 114](../protocol-change/114-bounded-register-reads.md). Both storage
backends implement exact-key reads bounded to 128 raw occurrences, with an
explicit refusal and one per-call snapshot. Runtime admission and the driver
deduplicate and chunk their complete captured pending set; missing/corrupt
referenced payloads still fail, and unrelated payloads are not decoded.

The [November 13 record](review/bulk-register-reads-2026-11-13.md) pins source
`3e28c16f4` on `perf/session-hot-paths`, rebased onto upstream `fb6024e4b`. Two
full scan/point/bulk invocations exited 0 and retain all 1,008 samples. At 128
owned SQLite keys and no unrelated backlog, scan/point/bulk medians were
25/94/30 ms in the first run and 76/158/35 ms in the independent rerun, per
50 loads. With 1,000 unrelated keys they were 267/98/34 and 249/107/37 ms.
Bulk reads improve on points here but do not uniformly beat scans. Fixed order,
identical payloads, warm-cache carryover and loaded-host variation remain limits.

Primary storage/runtime/session/conformance gates passed, reporting
383/232/73/116 passed entries. Real-helper and LSP conformance fixtures reported
existing nested-jail prerequisite skips, not exercised signoff. The broader
client gate is not green; its failed receipt and fixture triage are recorded
in the dated follow-up. Three new semantic controls rejected over-limit admission,
truncated SQL selection and skipped chunks. Independent source/test review
found no actionable correctness, simplification or nearby-variant finding.

Next, use the final PR's hosted full-gate and real-helper receipts as the
acceptance evidence for lanes this jail cannot exercise. Do not infer installed
savings or live rollout readiness from the local read benchmark. Actual runtime
ownership/commit prevalence remains unmeasured in #1150/#1151/#1152; general
typed control polling is unchanged, and production group commit remains
deferred. No new cache, dependency, FFI, durability policy or daemon update
is part of this series. The [November 4 record](review/session-hotpaths-2026-11-04.md)
remains historical evidence for the original point-read and commit evaluations.

## Catalogue source-read performance

The [catalogue hot-path record](review/catalogue-hot-paths-2026-10-29.md) tracks
the bounded joined source read and ASCII profile validation follow-up to the
live profile. Fresh registration and domain validation remain on each page;
the manager projects paths in the same owner turn. Preliminary matched results
show fewer queries, CPU work and caller allocation. Candidate storage and all
53 daemon-manager tests pass, with eight runtime mutation controls rejected.
Independent review found no actionable issues. [PR #1148](https://github.com/Roasbeef/loom/pull/1148)
carries full-gate, later benchmark and exact-head hosted/Linux receipts; use
those current receipts for readiness. No live process was upgraded or retired.

## October 29 CPU and memory baseline

The [October 29 profile](review/live-profile-2026-10-29.md) captures the unchanged
running daemon at `fcbc7d9b`, the older native client, and native descendants.
The largest RSS owner is `gopls` (about 2.04 GiB), while the daemon is about
1.06 GiB and six MCP servers add about 409 MiB. Eighteen old test daemons
remain a separate 1.45 GiB summed-RSS cleanup opportunity. No process was
restarted, collected or retired.

The active CPU sample and focused counters identify repeated history-source
catalogue lookups and session register/JSON reads. The catalogue follow-up
above supplies the fixed offline benchmark and implementation while preserving
fresh membership and path checks. That historical process predates #1138. The
October 30 profile above now measures a newer installed daemon, while a matched
replay is still needed to isolate the repairs from changes in process age and workload.

## Versioned peer compatibility (issue #1137)

The owner approved the stable peer exchange and TLS launch preflight for code
and isolated tests. The compatibility slice implements [protocol 105](../protocol-change/105-versioned-peer-exchange.md): page calls negotiate exact revisions
and serving epoch, then dispatch through the same stable endpoint. Missing
support, replacement and unavailable replies retain their distinct meanings.
The existing receiver still enforces spawner policy and approval ceilings.

The [verification record](review/peer-compatibility-1137.md) gives 107 primary
focused checks plus the shipped TLS regression, both manual mixed-version
directions and their precise limits. One independent pass and its native-test
delta check found no actionable issues. Full static gates pass; broad and
exact-head hosted/Linux validation remain required. TLS launch preflight is
the current slice above; no live upgrade is authorized.

## TLS launch and loopback listener (issue #1137, branch `dist/launcher-optfile`)

Two edges of distributed startup are closed by
[protocol 106](../protocol-change/106-distribution-launch-and-listen-address.md).
A daemon that `loom` starts no longer needs `LOOM_DISTRIBUTION_OPTFILE`: when its
configuration has a `[distribution]` table the client renders the options file into
the state root at every start and sets the variable for the child, and an
explicit variable still wins (`tui/distribution_launch`). A daemon started by hand
through `bin/loomd` still needs the variable; that was a ruling, not an omission,
and the reasons are in the architecture document ("Booting a distributed VM").
`[distribution] listen_address` binds the listener to an IPv4 loopback address,
for an orchestrator nobody dials; it is not in the options file, so the boot
comparison is unchanged. The live check (isolated home, static two-node plan, a
daemon started by `loom sessions list`) showed the node in `epmd -names` and its
listener on `*:14471`, then on `127.0.0.1:14471` with the key set.

Left open: `loom distribution install` treats a table with an extra
`listen_address` as a different table and refuses without `--force`, which drops
the key; plans and bundles do not carry it. In the client suite on macOS,
`start_without_an_epmd_reports_the_port_not_credentials_test` fails when the whole
`client@distribution_test` module runs and passes alone, with or without this
branch.

## Distributed runtime experience (issue #1137)

The first slice fixes the signed-out page's rejected `loom ui --device`
command. The [acceptance record](review/distributed-1137.md) gives the
failing regression and browser proof; independent review found no actionable
issues. Linux hosted gates passed; local census and macOS advisory results
remain unresolved, with exact receipts on PR #1143. The owner selected an
always-on trusted brain or gateway for model
access, with remote executors remaining keyless. Repository handoff, per-spawn
workspace custody, movement and the full page relay (#1135,
[protocol-change/108](../protocol-change/108-live-session-relay.md)) were open
when this slice landed; the two-machine drive above has since exercised them.

The next slice makes distributed observations honest: remote refusals reach the
card, post-dispatch relay uncertainty survives later failures, and failed reads
retain the last complete page with its age. Failed resident overviews no longer
become idle rows. The same acceptance record distinguishes the modeled race
witnesses and component browser proof from live distributed acceptance. All 489
primary focused tests pass; actual hub/SQLite/registry witnesses also cover
uncertain Stop/Archive/Resolve replies and false idle success. The existing wire
error channels retain those facts. Independent review found and verified the
remaining child-send admission and asynchronous stop wording fixes. The primary
also ran all 211 agency tests and 17 web state tests with no skips after helper
preparation; the agency additions use the memory backend. Formatting, lint,
documentation and generated-artifact gates pass. At head 1dcb19505, both affected
client shards pass all 5,500 tests and their selected lanes/strict skip censuses.
Exact-head hosted and Linux signoff readiness is recorded with PR #1144.

## Running-version profile and native fixture ownership

PR #1138 was rebased on `fcbc7d9b` and merged at `da27f068` under the
owner's explicit force-merge authorization. Its rebased checks were pending;
the prior head's green checks do not cover that rebase. The installed daemon
was preserved on `fcbc7d9b` for the requested repeat profile.

The [repeat profile](review/running-memory-2026-10-28.md) distinguishes process
allocation, OS footprint and sampled allocation. It establishes no further
production retention bug beyond #1138. It does identify eighteen old native
test daemons, totaling about 1.45 GiB RSS. The follow-up gives the headless
and ACP fixtures explicit native ownership: a bounded managed body followed
by birth-fenced retirement outside its deadline. Existing saved-session and
shared-resident assertions remain inside the body. Existing orphaned daemons
were left alone; only fresh reproduction children were retired.

The rebase also restored an obsolete Darwin verifier-skip declaration after
main had replaced those skips with explicit production-refusal checks. The
follow-up restores main's declaration policy. A portable census regression
accepts refusal coverage and rejects the historical verifier skip; it fails
with the obsolete waiver. Linux still executes the enforced verifier proofs.
The earlier waiver record below describes the pre-rebase test arrangement.

Validation for this follow-up is still in progress. Do not infer installed
RSS savings or hosted readiness from the profiling baseline.

## Responses failure diagnostics and retry advice

Follow-up to merged PR #1140, integrated onto main `da27f068d` (October 28, 2026).
The [comparison and proof record](review/responses-failure-recovery.md) traces
Codex's error parser, HTTP bridge, retry loop, cleanup and tool settlement at
a pinned source revision. Two recorded generic failures prevented automatic
recovery, but their original upstream causes were not retained.

Nested and flat errors now retain safe structural context. Unclassified
Responses failures use the existing durable three-generation ceiling;
recognized permanent labels win over transient evidence. Owner-approved
[protocol 104](../protocol-change/104-streamed-failure-retry-advice.md) adds
optional `StreamError.retry_after_ms`, preserving HTTP/event advice through
scrubbing and durable backoff. Other named transient classes retain configured
retry policy. Strict terminal validation and transport drain remain unchanged.

Before integration, full provider/runtime/machine/harness/conformance gates
and all 5,468 local client tests pass, with shipped-daemon fixtures left to
hosted/signoff execution.
Eight semantic mutation checks pass and independent review found no actionable
findings. Require final-head hosted CI and Linux signoff before readiness;
their current outcomes belong in the PR verification record.
No deployment, restart or live model call was made.

### In-stream capacity errors

An HTTP 200 Responses stream can still fail with `server_is_overloaded` or
`policy_capacity_unavailable`. Loom ends the run on either code unless the
failure event carries valid retry advice. A direct `error` event can carry
advice under `error.headers` or, as a fallback, at the event level. A
`response.failed` event uses `response.error.headers`. The enclosing HTTP
200 headers do not authorize a retry. Other failures keep their prior policy.

The durable retry scheduler waits at least as long as the advice and permits
at most five retries, subject to any lower configured budget. The gateway
does not switch models before that wait. This follows Codex's decision to
require advice for streamed capacity errors, while retaining Loom's numeric
header parser and local backoff floor.

## Responses completion and returned identity (issue #1139)

Source baseline: `6a2d8f4b4` on `codex/responses-done-arguments`, over main
`e4fb0b5e5` (October 27, 2026). The [validation record](review/responses-1139.md)
documents the reproduction, native parser comparison and remaining gates.

Function-argument done snapshots may supply the whole payload or extend the
streamed prefix. Only the missing suffix is emitted; conflicts still fail and
canonical item/terminal closure remains required. Subscription requests forward
`access_programs` as API-key requests do; the original omission was reverted.
Served-model headers and bounded

The final provider gate passed all 343 tests, the Responses suite passed 62,
and the catalogue suite passed 137. Eight semantic mutants were killed, and
independent review found no actionable issues. The macOS follow-up replaces
the historical mining fixture's `/proc/self/environ` lookup with the existing
portable home-directory boundary. With owner approval, all 22 real eval
verifier proofs remain on Linux; macOS runs explicit production-refusal
checks because its lifecycle enforcement cannot admit a verifier jail.
Pure checks still run on both hosts. The shipped remote-subagent fixture
also resizes its final transcript peek to 120 by 40 so the loaded page's
header and footer fit together; at 80 by 24 its header assertion raced the
transient loading frame. No assertion, deadline or production enforcement
rule was weakened. Before merge, require the
exact final head's hosted checks and configured Linux signoff. Live OAuth
endpoint behavior remains unverified by this patch's deterministic fixtures.

The directory follow-up preserves a local lookup-hint coverage request while
its creation is still assembling. The census returns its existing transient
error until active local reservations confirm; failed, inactive and remote
reservations do not block it. A barrier-controlled regression fails before
the fix and proves publication after confirmation without a second request.

The macOS package jobs run without optional package caches: the measured
537 MB restore consumed 12m49s, while the full check finished cold. This is
part of the PR workflow so its merge-commit checks exercise the setting.

The earlier handoff sections below retain their previous work records. Their
external CI and deployment claims were not revalidated for this scoped fix.

## Memory profiling CI follow-up

PR #1138 also fixes the macOS miner fixture's procfs assumption through the
existing portable home lookup. The historical before/after mining experiment
passes without a skip. A TUI stream profile found duplicate JSON parsing across
`session_wire` and `protocol`; package-internal value dispatch removes it while
preserving text APIs, frame admission, event checks and the 2,000/sec drain floor.
A reductions regression fails the old double parse and passes the shared-value
path. `docs/review/evolution-memory-2026-10-27.md` records the matched work and
throughput measurements. Exact-head review, hosted results and signoff for these
additions are recorded on the PR; earlier f1121f22c signoff covers only the memory
capture changes.

The final macOS census exposed 22 existing eval-verifier refusals for missing
address-space and process-lifecycle enforcement (ADR-006). The Darwin-only
declaration matches their complete reason. Production refusal is preserved;
Linux eval and signoff execute the matching tests. This records a macOS coverage
gap rather than claiming those verifier experiments ran there.

The test-only TLS verdict collector also waits for asynchronous trace delivery
before answering a read. A queued-message regression reproduces the former
empty-verdict result without weakening the real pin and allow-list assertions.


The runtime idle-poll fixture creates its real timer before synchronously
recording the arm. A regression suspends only its own recorder and requires the
37 ms wake within the existing 200 ms window. Recording first fails this test
because the observed timer does not yet exist. Existing polling assertions and
deadlines are unchanged; the PR preserves the earlier hosted failures and final
validation results without claiming their complete cause from partial logs.


The protocol stdin fixture also acknowledges the first read before its writer
sends valid UTF-8. The former fixed one-second pause let a slow-starting VM read
both byte chunks together; delaying startup reproduces the hosted exit 7 and
wrong bytes. A private FIFO and bounded wait synchronize the existing assertions.
Production decoding and test deadlines are unchanged. The delayed-reader
regression and final hosted evidence are recorded with the other CI follow-up.
Unexpected TLS spike failures print their full stack to stderr so a truncated
EUnit error still identifies the failing scenario step.

The compiled Gleam cache selects `build/dev`, `build/prod` and `build/packages`
instead of whole package build roots. A macOS shard passed every test but hit
the unchanged 50-minute job limit during cache save; its restored archive took
over eleven minutes to extract. Whole roots include prior session databases,
unique fixtures and exported runtimes. The archive regression preserves the
compiler artifacts and rejects those transient paths. New cache paths also
isolate the old archives through the cache action's version. A separate virtual
TUI WebSocket timeout passed five targeted and five full-module local repeats;
its cause is unproven. The PR retains these failed hosted outcomes and records
the replacement head's full checks and executed censuses before readiness.

## Evolution callback memory

`fix/evolution-captures` repairs a live profile that found fifteen evolution
actors holding 226.69 MiB of process allocation. Capability doors and generation
owners captured sibling machine operations repeatedly; notification runners
copied that configuration during startup to read only its clock.
[The evidence record](review/evolution-memory-2026-10-27.md) distinguishes live
measurements, isolated copy-cost regressions and unverified installed savings.

The two new regressions failed before the repair and pass afterward; all 185
focused evolution tests pass. The PR records the remaining local, independent
review, hosted and Linux signoff results. No live update or restart occurred.


## Agent Client Protocol server (issue #1026)

`loom acp` makes Loom an ACP agent on standard input and output, on branch `acp/agent-server`. It is a client of the daemon like `loom run -p`; the effect plane is untouched. [The architecture page](architecture/acp.md) is the reference: the method mapping, the `_meta.loom` keys, the workspace gate, and the compatibility table for Harbor's generic ACP runner, which was driven unmodified against it over a real pipe.

Open, in the order they matter:

- **Per-session MCP servers** (`session/new.mcpServers`) are refused with `invalid_params`. They need a daemon command that registers direct tools for one session, cleared by the broker and torn down with it, and so a `protocol-change/NNN.md`. aegis's typed `submit_*` tools depend on this.
- **The guidance opt-out** (`_meta.loom.project_instructions=false`) is refused for the same reason: the daemon assembles `AGENTS.md` and `CLAUDE.md` at session start with no per-session switch. The canary-`AGENTS.md` acceptance test cannot be written until the daemon can honour it; the refusal is tested instead.
- **Loom as an ACP client** (a strand whose model is `codex-acp` or `claude-code-acp`, under the broker's clearance and budget) is the second direction in the issue and has no design note yet.
- Sessions are not stopped on SIGKILL or an early SIGTERM (no signal handler); see the lifetime section of the architecture page.
- `session/load` replays the retained window (the newest 100 records), not the whole history.
- The stdio path was verified by hand against SDK 0.12.1; the automated end-to-end drives the same `server.serve` through a pair of subjects. A subprocess-level test belongs with the release smoke.

## Responses recovery integration

[PR #1130](https://github.com/Roasbeef/loom/pull/1130) adds extended Responses reasoning and bounded recovery for missing streamed-part closures. It is rebased onto main `f4a7991c9` for the owner's requested immediate merge. All implementation commits applied cleanly; this handoff was the only Git conflict. The evaluation handoff below is preserved.

Main introduced protocol 100 and reserved 101 while this PR was open. This PR's proposals are now [102, extended thinking levels](../protocol-change/102-extended-thinking-levels.md) and [103, bounded Responses recovery](../protocol-change/103-bounded-responses-recovery.md). Only their identifiers and references changed.

Full hosted checks, raw macOS whole-check logs, executed strict skip censuses, independent review and Linux signoff passed on pre-rebase head `2259f628b`. The [final verification record](https://github.com/Roasbeef/loom/pull/1130#issuecomment-6427364166) preserves both the initial throughput failure and the unchanged passing retest. Those results are not a new full signoff of this rebased head. See the [source validation report](review/responses-stream-recovery-2026-10-26.md) for the implementation proof and limitations.

The recovery ceiling is three total generation attempts, with stricter existing bounds preserved. Stream validation remains strict; no partial response or tool call is accepted. Diagnostics retain only structural metadata, not content. `xhigh` and `max` reach both Responses builders; other adapters retain their prior high-equivalent wire mapping.

No production installation or daemon restart is authorized or performed. After a separately authorized update, apply the desired personal profile settings and verify a live request. If the stream error recurs, obtain the structural diagnostic and a redacted minimal event reproducer before changing validation; bounded recovery does not establish the upstream cause.

## Evaluation instrument handoff

This is the evaluation instrument for #236, on the `eval/*` stack of pull
requests over main `9b8621641`. The [previous
handoff](next-2026-10-25-before-eval-instrument.md) is preserved exactly. Its
two bodies of work, remote evolution slice 3 (closed) and the post-merge CI
repair (still open on draft PR #1112), are unchanged by anything here.
The evolution operator UI handoff from October 24 is preserved
as [its own file](next-2026-10-24-evolution-ui.md); the architecture pages it
describes are current.

Start with [ADR-021](adr/021-evaluation-instrument-beside-governed-evolution.md)
for the decisions, [the architecture page](architecture/evaluation.md) for
how a run works and which module owns each step, and [the design
note](design-notes/eval-instrument.md) for the argument; its §15 lists what
review changed. [protocol-change/100](../protocol-change/100-task-set-v2-and-sampled-verdict.md)
records the governed-path change.

## What landed

Two packages and a change to the governed plane.

- `packages/evalstat` holds the statistics and the decision rule, and is
  held to the R6 portable set. It provides a task-level paired effect with
  a clustered interval, an exact sign test on task signs with a direction
  check, and a cluster bootstrap. It reports the minimum detectable effect
  first and returns Underpowered with a reason, and futility can only
  under-claim. Seeded A/A and planted-degradation properties run on both
  targets.
- `packages/eval` is the developer instrument; it never ships and never
  promotes. It holds:
  - content-addressed tasks with logical repository names, and a miner
    over Loom's own fix commits;
  - a jailed prover (gold one, null zero) and a hardened hidden verifier;
  - a runner and paired report;
  - the replay lane;
  - ATIF, Harbor and transcript exports;
  - holdout-sealed v2 admission and the production join;
  - the first task set (`tasks/loom-history-v1`, 21 proved tasks);
  - operator plans in `plans/`.
- `packages/gepa` is the prompt search as a stdlib-only library, held to
  R6 so a project that is not Loom can embed it: a pure state machine the
  host drives with `next`/`apply`, whose log replays exactly, with the
  front and draws, the budget holds, the reflection prompt and a default
  acceptance rule inside it. `eval/search` is now the adapter (Loom's rows
  and JSON codec unchanged on disk), `eval/reflect` builds Loom's records
  over `gepa/prompt`, and `eval/optimize` keeps the effectful driver and
  asks the library for every decision. An embedder resumes with
  `gepa.replay_checked`, which holds every row to the request `next` made
  before it; the log is printable ASCII by code point so both targets
  write and read the same line, and `scripts/check.sh` now runs gepa's and
  evalstat's suites on JavaScript too. Its README's host loop is a compiled
  test; the module doc of `gepa` names where N-proposal reflection,
  further dispositions, a richer reply and merge lineage would go.
- The governed `evolution.compare` now decides with evalstat over the
  plan's rows, and takes K samples. The door's turn ceiling is 100 and its
  wall 480 s, kept under the code-mode call timeout. The dollar and token
  ceilings are unchanged. The evaluator identity moved to `rollout-2`, so
  evidence judged under the old rule cannot approve.

Every slice was implemented by a worker, reviewed independently, and fixed
before it landed. The verifier's adversarial review found four ways to
forge a pass or escape the copy; all four were closed and re-probed.

## What this environment could not prove

The container had no model API keys and no cgroup v2. Under bwrap the
jail enforced 10 of 11 self-test layers; only the pids limit was missing.
Strict platform enforcement refuses every jailed exec here, so the prover
and the jailed tests ran best-effort. That mode tolerates only a missing
cgroup-v2 layer, and `prove.jsonl` records the posture on every line.
Not yet run anywhere:

1. The live plans in `packages/eval/plans/`:
   - `smoke-record-live` (measures a trial's dollars and records tapes);
   - `aa-live` (must not be Improved or Harmed);
   - `degrade-live` (should be Harmed if powered; at 21 tasks and K = 3
     the detectable effect is about 0.25).

   Their stamped commit and the `no-tests` arm's target are placeholders
   to re-mint; `plans/README.md` says how.
2. `evolution_prompt_acceptance_test` under full enforcement. It is now a
   powered seven-task plan whose arithmetic is proven by a unit test.
3. Harbor: the trajectory validator over an exported ATIF file, and a
   Docker build of an exported task.
4. The failure taxonomy (`docs/review/eval-failure-taxonomy-2026-10.md`)
   is a protocol with an empty results table. Labelling needs real
   sessions.

## Next, in order

1. Run the smoke pair, then `aa-live` and `degrade-live`, and write the
   verdicts and dollars into `plans/README.md`. If A/A is not quiet, the
   instrument is wrong. Debug it before trusting anything else.
2. Export real sessions with `transcripts_cli`, label the sample, and add
   hand-written tasks for every category that is at least 5% of failures.
3. Mine `client`, `tui` and `session_view` once a per-module verifier cost
   is measured (`client`'s full suite is 630 s; mined tasks scope
   pass-to-pass to the touched modules).
4. Then GEPA (#236 phase 5). The candidate is `Arm.components`, and the
   actionable side information is `Grade.side_info`. Acceptance is
   evalstat on the validate split; the holdout gap guards against
   memorisation.

## Deferred, with homes

- Per-role profiles: protocol-change/101 (reserved).
- A `Settings` field for prompt packs. Today `PromptPack` arms are refused
  by name, because the pack reaches a session only through
  `LOOM_PROMPT_PACK`.
- A refusal variant on `core/message.StopReason`. Today `trial.is_refusal`
  matches the adapters' fixed refusal text, pinned by tests.
- Program verifiers in governed comparisons. That needs the jailed
  verifier reachable from `client`; protocol-change/100 says why.
- Refunding the unused per-attempt reservation. Until then, large-window
  targets are always Inconclusive through the door (protocol-change/100).
- Journaling the entry id in `evolution/attempt/*` facts, which would make
  the production join exact.
- The governed door's default program deadline (`within_ms`, 300 s) is
  shorter than its compare wall (480 s), so a program that keeps the default
  can lose up to the dollar cap to trials whose evidence it never sees. Never
  a false Passed. Clamp `wall_ms` to the execution's remaining deadline.
- `loom run -p` and the Harbor agent adapter (#492). `eval/trial` is the
  headless runner it should wrap.

## Watch

Once, under three concurrent builds and a full client run on four cores,
`scripts/test.sh eval` failed one test whose name was lost. 60 loaded
reruns of the cassette suite and every later full run passed. The likeliest
cause is the cassette's 5 s actor waits being starved. If it recurs, write
the log to a file before rerunning so the test name survives, and do not
retry it away.
