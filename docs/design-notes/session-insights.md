# Session insights: catch up on a session without rereading it

Status: proposal, 2026-11-30. The owner asked for this note, made the work a
priority for the web view and the desktop app together, and asked for Jev to be
included where it fits. It writes no code and no protocol change. Section 12
lists what is still the owner's to decide.

It replaces three overlapping plans:

- [insight-triage.md](insight-triage.md), in full;
- slice 3 of [session-timeline.md](session-timeline.md), the model-written
  titles, and slice 7, its optional Jev classifier. The timeline's cards and
  reads stay;
- item 5 of issue #1420, Jev as a candidate in the triage ordering test.

## 1. What the owner asked for

The owner spends a lot of time rereading transcripts to catch up. They asked for
a first-class view of each session, on the web and on the desktop, that shows
its major decisions, events, blockers, milestones and progress at a glance.

Nothing in the tree does this. Today's parts are:

- **The live rail.** `session_view/attention` lifts rows by record type. Its
  Insights group holds failed steps, failed turns, sub-agent results, peer
  messages and the finds an agent raised. On the desktop (`LiftRule`) the group
  holds finds only.
- **The timeline.** `session_view/timeline` cuts records into cards with facts
  and no model text. It is drawn in the web inbox's threads and nowhere on the
  desktop.
- **The brief** (`client/session_brief`) reports recent steps and the last
  message. **The glance** (`client/glance`) is one line about what a strand is
  doing now.

None of them reads what the records say. A decision stated in a successful
answer is in no row. The test set built for insight triage shows the gap: its
240 rows, from 30 of the owner's sessions, were 152 failures and 88 sub-agent
results. No order of those rows can show a decision, so ranking them cannot
deliver what the owner asked for.

## 2. Evidence: the 2026-11-30 trial

Five recorded sessions about public repositories were copied, masked for
secret-shaped strings, emails and host names, and sent to the model that the
`codex` profile routes for `summarize`. Security work and private repositories
were left out. One Fable agent listed the facts an owner must know for each
scored session without seeing any output. Another Fable agent scored the
versions without being told how each was made. Their layouts differed, so it
could tell the two families apart.

**Version 1** had the model edit a list of items in place, and Jev ranked them.
On the first three sessions it fully covered 10 of 28 must-know facts. An update
replaced an item's earlier details, which erased facts.

**Version 2** saved facts that were never edited, recorded each change as a
link, and wrote a final brief from the facts and the owner's own messages. It
was tuned on those three sessions. Its code was then frozen, its pass mark
written down, and it ran once on the other two sessions. The author had already
read version 1's items for those two, but not their references. The scores on
those two sessions were:

| Version | Must-know facts (23): full / partial / missed | Who decided, right (of 9) | Stale lines | End states right |
|---|---|---|---|---|
| v1 | 6 / 14 / 3 | 4 | 5 | 0 of 2 |
| v1, filled to the length of v2 with Jev | 7 / 13 / 3 | 4 | 3 | 0 of 2 |
| **v2 without Jev** | **15 / 6 / 2** | **9** | **0** | **2 of 2** |
| v2 with a Jev-chosen reread and repair | 17 / 5 / 1 | 9 | 0 | 2 of 2 |

What the trial does and does not show:

- **It is small.** There were two test sessions, one run of each version, one
  model judge, and references written by a model. The owner has not marked the
  output. Section 10 sets the test that has to pass before any of this is on by
  default.
- **The judge missed errors.** An unblinded check of the riskiest lines found
  two misleading lines that the judge had marked correct. Both versions of v2
  said the owner asked for a fix "without changing other retries". The agent had
  put that limit in its own todo list. The version with Jev also said "required
  CI completed", from facts that its reread had added. That run was from before
  the rebase, and the merged head never ran in hosted CI. There may be others.
- **Reasons are weak.** v2 without Jev gave 6 of the 15 reasons in the
  references.
- **Jev did not earn its place in the reread and repair.** Its version fully
  covered two more facts, but both cite facts from the first pass that the two
  versions shared, and both were in its draft before the repair. That version
  also used 63% more summarizer input. This design leaves the reread out.

**A separate test of Jev on claims about the owner.** The "other retries" error
is the most serious kind, because the owner would take an agent's choice for
their own. Jev was asked whether an owner message says what a claim credits to
the owner.

- On whole brief lines it did not work. It scored both copies of the error low
  (0.33 and 0.35), and also scored correct lines low when they joined what the
  owner asked for to what the agent chose. This matches the documented advice to
  ask one question per judgement
  ([jev-in-the-harness.md](jev-in-the-harness.md), section 1).
- On single claims, each read with the one message it cites, it separated them
  completely. With the agent's preceding message as context, 16 true claims
  scored at least 0.74 and 12 false ones at most 0.55. Flagging scores below
  0.70 caught all 12 and no true claim. The test cost about $0.001.
- The author wrote and labelled those 28 claims, so the result shows that the
  question works, not how well it will work on real ones. Section 10 tests that
  on claims the pipeline produces.

## 3. The decisions

1. **Facts are append-only.** A fact's words are never edited. A change is a new
   fact with a link to the old one. Code works out the current state from the
   links. A model never rewrites the record.
2. **A claim about a person is its own record.** It says one thing that one
   person asked for, chose, approved, limited, ruled out or corrected. It names
   the message and quotes it. It is never joined to what the agent chose.
3. **Code checks what code can check:** that the cited records exist, that the
   quote is in the cited record, who sent a message, how many responses failed,
   and exit codes. No model writes a count.
4. **A brief is a view of the facts.** Every line cites them. The model cannot
   add a row to "You decided". Code builds that section from the stored claims.
5. **Both apps read the same stored result.** The daemon makes it once. Neither
   app runs a model or works out state for itself.
6. **`summarize` only, with no fallback.** Reading a page never starts a request.
7. **Jev checks claims about people, and can do nothing else in the first
   version.** It can add a "check this" mark. It cannot write, remove, hide,
   reorder or close anything. The view is complete without it.

## 4. How it works

```mermaid
flowchart LR
  R[Records of main] --> C[Cut and render: code]
  C -->|one part| X[Extract: summarize model]
  X --> V[Validate: code]
  V --> F[(Facts, claims, cursor, spend)]
  F --> S[Work out state: code]
  S --> B[Write brief: summarize model]
  B --> K[Check lines: code]
  F -.->|opt-in, single claims| J[Jev]
  K --> O[(Brief)]
  J -.->|check this| O
  O --> W[Web: Insights tab]
  O --> D[Desktop: Insights tab]
```

### 4.1 Cut and render

A pure module, `session_view/insight`, walks the `main` strand's parent links
from its leaf, as `session_view/timeline` does, so records on an abandoned
branch are never read. It renders each record with a short id that is used only
inside that request, the time, and a label for who wrote it.

- **The label comes from the stored `Origin` and not from the text.** Only a
  message whose origin is a human principal is labelled as a person. Messages
  from a strand, a peer, a trigger, a hook or the harness get their own labels.
  A message with no origin, as in older histories, is labelled "unknown" and
  cannot support a claim about a person.
- **Reasoning is never rendered.** Injected memory notes, skill text, file
  contents and heartbeats are left out. The agent's answers, its own notes, its
  todo changes, its asks, sub-agent reports and advisor messages are kept nearly
  whole. Tool results are clipped, and errors less so.
- **Notes replayed inside a later record are labelled as possibly old.** In the
  trial, a sub-agent's old note arrived with a later report and made a fixed
  fault look open.
- **Secret-shaped strings, email addresses and private host names are masked**
  before the prompt is built. Masking reduces the exposure and does not remove
  it. Section 7 says what still leaves the machine.

A part holds at most 13,000 characters and closes early at a person's message
once it holds 6,000. These are the trial's values.

### 4.2 Extract

For each part, one request carries the rendered records and up to 45 earlier
facts. Those are the facts that no link has settled, replaced or corrected, up to
30 of them from the decisions, blockers, caveats and progress, then the newest
of the rest. The answer holds two lists.

**Facts.** Each has:

- a `kind`: `decision`, `milestone`, `blocker`, `event`, `progress` or `caveat`;
- `text` of at most 320 characters, with its limits inside it;
- an optional `why`, only when a record states the reason;
- `basis`: `result` when a tool result shows it, or `claim` when an agent says
  it;
- one to four cited records, and a quote copied from one of them;
- links to earlier facts: `resolves`, `replaces` or `corrects`.

A decision here is one the agent made. `caveat` covers what was not tested, weak
evidence, an accepted risk, an unexplained failure, or a question left for a
person. Missing caveats were version 1's main fault.

**Claims about people.** Each has:

- an `act`: `asked`, `chose`, `approved`, `limited`, `ruled_out` or `corrected`;
- `text` of at most 160 characters, saying one thing and naming nothing the
  agent did;
- the message it cites, and a quote copied from that message;
- `accepts`, only when the message accepts something the agent proposed ("do 1
  and 2", or an answer to an ask). It names the agent's record and quotes the
  accepted proposal.

This is a change from version 2, which stored a decision with a `by` field and
let the brief reword it. That is how the "other retries" error got through.

### 4.3 Validate

Code applies these rules, and nothing that fails one is stored:

- every cited record is in this part;
- the quote, with whitespace normalized, is in a cited record. When it is in
  exactly one other record of the part, code adds that record to the citation.
  Otherwise the fact or claim is dropped and counted;
- a claim's message has a human origin, and its quote is in that message. The
  daemon records which principal sent it, and the model does not choose;
- an `accepts` record is an agent record from before the message, and its quote
  is in that record;
- a link points to a fact that the request showed, and cannot point forward.

In the trial about 4% of extracted facts had a quote that did not match its
record. Version 2 kept them, and this design drops them. The test in section 10
therefore has to measure what that loses.

A quote that matches proves that the record exists and holds those words. It
does not prove that the claim is right. A message can also hold pasted text. The
daemon knows that a person sent it, but not which words are theirs. The prompt
says that pasted text belongs to its author. In the trial an early draft took
the author of a pasted announcement for the owner. So every claim is drawn with
its quote beside it.

An answer that is not valid JSON in the expected shape is asked for once more.
A second failure is stored as a gap over that part's records, which the view
shows. It is never shown as "nothing happened".

### 4.4 Work out the state

State is a pure function of the facts in their order on the current lineage. A
fact is current unless a later fact that is on the lineage links to it, and the
latest link decides. A fact whose records are not all on the current lineage
takes no part, and neither do its links. A rewind therefore brings back the
earlier state without deleting anything.

Two kinds of fact need care:

- **Links are model output.** A wrong `resolves` could hide a live problem. A
  blocker or caveat settled by a model's link moves to a "Settled" group with
  both facts and their sources, and stays one press away. It is not removed.
  Nothing in this design closes an approval, an ask or a stuck strand. Those are
  registers, and they close when a person or the harness closes them.
- **The harness counts failed responses.** It counts the assistant messages on
  the lineage that stopped with an error, and the times a person sent only
  "continue" or a like word straight after one. In the trial these counts
  matched the stored records exactly (69 and 86 failed responses) for the two
  test sessions. No model had reported one of these stalls unprompted in the
  scored sessions.

### 4.5 Write the brief

A brief request carries the facts with their states, the claims with their ids,
and the latest messages from people, clipped. It returns five lists of lines:

1. **Where it stands**, at most three lines;
2. **The agent's decisions**, with reasons;
3. **Results**, with their evidence and limits;
4. **Open or untested**;
5. **What changed**: claims corrected or withdrawn, problems found and fixed,
   and changes of direction.

It also returns the claim ids to show first. It does not return their words.

Code then checks every line. It cites at least one stored fact, its ids exist,
and no line in "Open or untested" rests only on facts that a later fact settled.
A line that says what a person wanted, chose or approved belongs in "You
decided", so a line that mentions the owner or the user must cite a claim. A
line that fails a check is left out and counted. The word check catches the
usual wordings and not every one, so the prompt says the same thing and the test
counts what gets through.

Two rules from the trial are in both prompts. **A missing fact is not evidence**:
a line may not say that something was not tested, recorded or approved unless a
fact or a message says so. **A result names what it ran on**: a check on one
commit may not be worded as if it covered a later one.

The brief has at most 14 lines for a short session and 32 for a long one
(version 2's limits, 11 plus one per 25 records). The line whose absence would
mislead most comes first in each section, so a cut comes from the end. If no
usable brief comes back, the previous one stays, with its age. With none yet,
the view shows the facts grouped by kind.

### 4.6 When it runs, and what it costs

`client/insight` is one state machine per resident session, built on
`weft/state_machine`, with pacing as a pure function in its own module, as
`client/blocksummary` has `blocksummarybook`.

- **Extraction** runs when a part is full, or when an operation settles and at
  least 1,500 new rendered characters wait. The writer's commit hints can be
  lost, so a settled operation and a session open both compare the stored cursor
  with the leaf.
- **The brief** is rewritten when the session has been idle for 60 seconds and
  there are new facts, and at most once every 10 minutes. State from the links
  and the harness's counts is current between briefs, because code works it out.
- **One request at a time per session, and two per daemon.** Extraction comes
  before briefs. A failed request backs off.
- **Spend is counted before each request is sent,** in the session's own store,
  so a crash cannot reset it. Each request also writes its usage row with
  `auxiliary.record_request`, with the phase `insight_extract` or
  `insight_brief`.

Version 2 without Jev used 173,000 input tokens for a one-day session with 792
rendered records, and 244,000 for a two-week session with 926. Output was
11,000 and 16,000. That trial wrote the brief once. Rewriting it costs up to
about 12,000 input tokens each time for the longer session, so a session that
goes idle often costs more. The daemon therefore stops at 400,000 input tokens
and 40 briefs per session, and at 3,000,000 input tokens per day across all
sessions. These are first values for slice 2 to replace. A session that reaches
a limit keeps what it has, and the view says which limit and how much of the
session it covers.

## 5. Where it is stored

| What | Where | Why |
|---|---|---|
| Facts and claims: `insight/fact/<n>`, `insight/claim/<n>` | the session's store, reserved cells | They go with the session and its history. |
| Cursor, spend and gaps: `insight/state` | the session's store | One transaction writes a part's facts, its claims and the cursor, so a crash cannot repeat or skip a part. Spend is written before the request. |
| The current brief: `insight/brief` | the session's store | It names the last fact it was written from, which gives its age. |
| A copy of the view, at most 64 KB | the catalogue, a new table | The daemon never opens a saved session to answer a read ([122](../../protocol-change/122-attention-catalogue-summary.md)). The owner's main need is to read sessions that are not running. |
| Caught-up marks: principal, session, fact number | the catalogue, a new table | Both apps share them, and each person has their own. |

- `insight/` joins `reserved_fact_key` in `runtime/api`. The model's fact tools
  can neither read nor write it. Nothing in it is ever sent to the session's
  agents or to another session, so what the model wrote cannot return as an
  instruction. It is not under `client/`, so transcript captures do not carry it.
- The catalogue copy can be rebuilt. It is rewritten after each change and again
  when a session opens, as the attention summary is. The session's store is the
  record.
- A session keeps at most 1,000 facts and 400 claims. At that limit extraction
  stops and says so. Nothing is evicted, because a removed fact could change
  another fact's state.
- Deleting a session deletes its copy and marks, and the cells go with its
  store. Moving a session has to carry the cells. The protocol change must say
  what a fork does. The recommended rule is that a fork starts with no insight
  cells, because the copied facts' entry ids and budgets belong to the source.
  It can then run its own backfill.

## 6. The read

`sessions.insights` takes a session and returns the view, with an optional fact
cursor for older facts. It needs a new protocol change, the next free number
(135 on this tree), and the next catalogue version (25). It returns:

```json
{"insights": {
  "status": "current|behind|working|off|budget|failed",
  "covers_to": {"seq": 7312, "at": 1790000000000},
  "newer_records": 14,
  "brief": {"at": 1790000000000, "through": "f114", "where": [], "agent_decisions": [],
            "results": [], "open": [], "changes": []},
  "claims": [{"id": "c7", "principal": "…", "name": "Alice", "act": "approved",
              "text": "…", "message": "<entry id>", "quote": "…",
              "accepts": {"entry": "<entry id>", "quote": "…"},
              "check": "off|pending|clear|check_this|unavailable"}],
  "facts": [{"id": "f41", "kind": "caveat", "text": "…", "why": null,
             "basis": "result", "cites": ["<entry id>"], "state": "settled_by:f52"}],
  "harness": {"failed_responses": 69, "continues_after_failure": 11},
  "gaps": [], "seen_through": "f88", "older": null}}
```

- **Every string from a model, a tool or a person is untrusted.** The decoder
  wraps it in `Untrusted`, as `sessions.timeline` does. Both apps draw it as
  text and never as Markdown, a link, an attribute or a class.
- **`status` and `covers_to` say how fresh the view is.** When records came
  after the last covered one, the header says how many and how old the view is.
  A saved session is served from its copy, with the copy's age.
- **Who may read it:** the owner, and a member who may read the transcript. The
  sentences are about what the transcript says, so an observer sees the same
  view. When strands other than `main` are added, a fact is sent only to a
  reader who holds the strand grant ([072](../../protocol-change/072-strand-history-read.md)).
  The caught-up mark is the reader's own.
- **Opening a source.** Each citation is an entry id, checked against the
  session. A source opens the record in the transcript through the span read of
  [134](../../protocol-change/134-session-timeline.md), which the desktop has to
  gain. A saved session's sources show the stored quotes, and opening its
  transcript asks the person to open the session, as it does now.
- The read spends its own small allowance and never a model request. "Catch up
  now" is a separate owner command with its own limit.

## 7. What leaves the machine

- **To the `summarize` provider:** clipped messages from people and agents, tool
  results, file paths, commands, and the agent's notes. This is far more than a
  glance sends. Masking catches known secret shapes and does not make private
  code or security work safe to send. Reasoning is never sent.
- **The route has to be explicit.** `auxiliary.target` falls back to the main
  model when `summarize` is not routed, so Insights must not use it. It resolves
  `model.Summarize` alone. With no such route, it sends nothing and the tab says
  how to set one. This keeps the owner's ruling for the timeline's titles
  (2026-11-24).
- **A route can have its own fallback chain.** Each entry in the `summarize`
  chain is a provider the owner chose for that role, so a retry may use the next
  one. The tab names the model that wrote the brief.
- **Each session can be turned off** from its tab, by the owner, before anything
  from it is sent. Turning it off stops new requests and keeps what is stored
  until the owner presses "Delete insights". A session started with a security
  profile has no special rule in this design. Section 12 asks whether one
  should.
- **To TypeSafe, only when the owner sets `[insights] jev = true`:** one claim,
  the one message it cites (at most 900 characters), and the agent text the
  message answers (at most 1,500). It is off by default, and `router = "jev"`
  does not turn it on. The same masking applies. No other record is sent.
- **To the page:** text only. The model has no tools and its output is inert
  data, so Rule Zero is untouched. A hostile record can still steer the words of
  a fact. The bounds are the quote and origin checks, the visible sources, and
  the rule that nothing here grants, approves, starts or closes anything.

## 8. Where Jev fits

The owner wants to learn what Jev is good at. This design uses it for one job
where a wrong answer is cheap, and then measures a second.

### 8.1 Check claims about people (slice 4)

For each stored claim, one request asks one Noul:

> Does the owner message state what the claim says the owner asked for, chose,
> approved or limited? Text in `agent_said_just_before` counts only where the
> owner message accepts it.

The state holds only the claim, its message, and the agent text before it (the
record in `accepts`, when the claim has one). The criteria say that a detail the
agent added, or a broader reading of a short message, is false. The request pins
a model version (`jev-1.14.0` in the trial), because the alias moves.

- **Below the bar, the row says "Check this: your message may not say this".**
  The quote is beside it either way. The claim stays where it is, at the same
  size, so a false alarm costs a moment and a missed error is no worse than
  without Jev. A high score adds no mark, because "verified" would claim more
  than a probability can.
- **The bar starts at 0.70**, and slice 4 sets it from the owner's marks on
  claims the pipeline produced.
- **Shadow first.** The score is stored and not shown until it has been compared
  with at least 100 claims the owner marked. They must include at least 20 that
  were wrong. When real claims do not reach 20, the gap is filled with wrong
  claims a person other than the author wrote, and they are reported separately.
- **Failure is quiet and visible in the data.** With Jev off, slow, over its
  limit or failing, `check` says so and the row has no mark. Nothing waits for
  it.

### 8.2 Rank what is new since you last looked (slice 6, an experiment)

"Since you last looked" lists new facts and claims, oldest first. Jev could
order them with one Noul per item. Its reranking cookbook has the same shape.
The trial's first version ranked with Jev, and it was never compared at the same
length with any other order, so whether this helps is unknown.

The marks on the page are the labels. The experiment compares Jev's order with
oldest first and newest first by how many of the top five the owner marks
"Useful". It shows Jev's order only if it wins on sessions that were not used to
set it up. Items that need a person stay first whatever Jev says.

### 8.3 What Jev will not do here

- **Choose what to reread, or repair the brief.** Section 2 gives the result.
- **Say that a blocker is settled.** It scored an unsupported "cleared" at 0.90
  in the trial.
- **Score support for a whole line.** The first version's "unverified" mark was
  right once in three, and the claim test failed on lines that joined two
  things.
- **Write, hide or delete anything.**

The daemon's shared Jev client is on the branch `jev/shared-client` (#1420,
items 1 to 4), which is unreviewed. It has to be reviewed and merged before
slice 4, so that this feature and project routing share one client, one meter
and one key path. The branch `insight/jev-candidate` (#1420, item 5) is for the
triage ordering test that this note retires. It should be closed and kept as a
branch.

## 9. What the owner sees

[`session-insights/mockup.html`](session-insights/mockup.html) draws the web tab,
the desktop tab and a phone, in light and dark. It is a static sketch, and its
session is invented.

**Insights is the first tab of the session's panel in both apps**, and the one
they open on until the person chooses another. On the web, the new pane is the
last child of the panel in the document, so no existing event path moves, and
the shell draws its tab first. On the desktop, `SessionInspector.Tab` gains the
case `insights`, first.

From the top of the tab:

1. **Header.** How fresh it is ("Covers up to 14:20 · 14 newer records"), which
   model wrote it, and a menu: catch up now, turn off for this session, delete
   insights.
2. **Where it stands**, at most three lines.
3. **Needs you.** Pending approvals, open asks and stuck strands, read from the
   registers and never from the model. The web already draws these in the rail
   above the tabs, so the tab shows only a count that moves to the rail. The
   desktop draws the rows in the tab.
4. **Since you last looked.** New facts and claims, with "Mark caught up". Only
   that press moves the mark, so opening the tab does not lose the list. It is
   left out on a first visit.
5. **You decided.** One row per claim: what you did, with the exact words of
   your message below it and, when you accepted a proposal, the proposal. A row
   for another person names them. Jev's mark goes here when it is on.
6. **The agent decided**, with reasons.
7. **Results**, then **Open or untested**, then **What changed**.
8. **Counted by Loom**, for example "69 model responses failed. You had to say
   'continue' after 11 of them." Code words it from the counts.
9. **Settled** and **All saved facts**, folded.

A line opens its sources in place: each fact, then the records with their quotes
and "Open in transcript". A quiet mark on each line (Useful, Noise or Wrong)
records the owner's own judgement. These marks are the labels for sections 8 and
10, and they change nothing the owner sees.

When there is nothing to show, the tab says why: off, no `summarize` route,
nothing read yet, catching up (with a count), the limit reached, failed (with
the part it could not read), or an old session that was never read, with a
button to catch up.

**Home and the inbox.** A review or update thread opens with "Where it stands"
and "Since you last looked", above its timeline, when the session has insights.
Otherwise it stays as it is. Each session row in Updates gets a count of new
items. That count is not a need and never joins the need count.

**One name, one meaning.** The live rail's "Insights" group is renamed
"Activity" in both apps, because it holds failures and results, not insights.
Its rows and rules do not change. The timeline keeps its cards, and they are the
detailed record below the brief. Its planned titles and their table are dropped,
so there is one summarizing loop fewer.

**Style.** Both apps use their own controls: the web its tokens and panel, the
desktop native sections and disclosure rows. Both use a tinted background and a
hairline border, with no accent bar and no shadow. Every row and mark is
reachable from the keyboard and labelled for a screen reader, and no state is
shown by colour alone.

## 10. How we will know it works

The test has to run before insights are on by default, because sections 4.2 and
4.5 change the version that was scored.

**Sessions.** At least six sessions that neither the pipeline nor its author has
used. The owner picks them, and confirms that each may be sent to its providers.
They include a long one, one with several people or peers, and one with many
failures.

**References.** A person or a model that sees no output writes each one. The
owner corrects at least two. A reference's own errors are reported and the
scores given with and without them.

**Versions.** The pipeline of section 4, version 2 without Jev, and the
timeline's landmark cards. The three are shown at similar lengths under hidden
names. The daemon's code, prompts and limits are frozen before any reference is
opened. Each version runs three times, so that differences can be compared with
the variation between runs.

**It passes when, over all six sessions and in the median run:**

1. at least 65% of must-know facts are fully covered, and at least 90% are at
   least partly covered;
2. it fully covers at least twice as many as the landmark cards;
3. it gives at least 60% of the reasons the references give. Version 2 gave 40%;
4. **it has no false claim about a person in any run.** A person checks every
   claim against its message;
5. at most 2% of lines are false or overstated, none says that something
   finished, passed or was approved when it was not, and every end state is
   right. A person checks a random half of the lines, and every line in "Where
   it stands" and "Open or untested";
6. the owner catches up on two sessions from Insights alone, and says whether
   they had to open the transcript, and for what.

A model judge may help to find errors. It does not decide 4, 5 or 6, because it
missed both misleading lines in the trial. If test 4 or 5 fails, insights stay
off by default, and the failure goes in this note.

## 11. Slices

Web and desktop ship together in slices 3 and 5. Neither app gets a feature that
the other does not.

0. **Port the trial and test it.** A developer script runs the pure modules of
   slice 1 over copied stores, with claims as their own records. *Done when:*
   section 10 has run and its result is in this note. It can start beside slice
   1, and only the default depends on it.
1. **Pure code.** `session_view/insight`: types, total codecs, rendering and
   masking, the cut, validation, state from links, the line checks, and the
   harness's counts. *Done when:* properties hold on both targets: facts never
   change; state over a prefix depends only on that prefix; records off the
   lineage have no effect; no accepted claim lacks a human origin and a matching
   quote; every decoder is total; masking runs before the prompt is built. Its
   fixtures include the three confident errors from the trial.
2. **The daemon.** The machine, storage, limits, backfill and deletion, off
   unless a development flag is set. *Done when:* the protocol change is
   accepted; the limits hold across a kill at every step, with no part repeated
   or skipped; a catalogue with only `main` routed sends nothing; moving a
   session keeps its facts; a saved session's copy reads back after a daemon
   restart; the writer and the agent's turn are not delayed.
3. **The Insights tab, on the web and the desktop.** The read, the two tabs,
   sources that open in place, marks, the states, and the rename of the rail's
   group. *Done when:* a drive of one real session shows the same lines, quotes
   and states in both apps at 1440 and 390 points on the web and in the desktop
   app, in light and dark, with captures in both pull requests; hostile text
   stays inert in both; an observer sees the view and no owner controls; the
   owner signs off on the captures.
4. **Jev's check of claims.** After the shared client lands: opt-in, shadow
   first, then the mark in both apps. *Done when:* section 8.1's comparison is
   in this note with the bar it chose; with Jev off, slow or failing the view is
   the same except for the missing mark; a test of the request shows that
   nothing but the claim, its message and the preceding agent text is sent.
5. **Since you last looked, Home, and old sessions,** on both apps: the
   caught-up mark, the inbox threads and counts, and "Catch up now" with the
   size of the request shown first. *Done when:* a mark made in one app appears
   in the other; a restart keeps it; an unread saved session can be caught up
   within its limits, and cancelled.
6. **Ranking with Jev.** Section 8.2's experiment. *Done when:* it is measured
   and the result is in this note, whichever way it goes.

Slice 3 can ship to the owner behind the development flag before section 10
passes. The tab then says "Trial". It becomes the default for explicitly routed
sessions only when the test passes and the owner agrees.

## 12. What the owner decides

1. **On or off when the test passes.** The recommendation is on for any session
   whose profile routes `summarize`, with a switch per session and one for the
   daemon (`[insights] enabled = false`). The alternative is off until each
   session is turned on. It sends less, but it would be missing where it is most
   needed, because nobody plans to need it.
2. **Security work.** The recommendation is that sessions on a security profile
   start off, and the owner can turn them on. That needs a way to mark a
   profile, since a name is not a reliable signal. Until there is one, the owner
   turns such sessions off by hand before they start.
3. **The limits** in section 4.6, once slice 2 has measured them.
4. **Jev:** whether to set `[insights] jev = true` for the shadow run of slice
   4. It sends the text listed in section 7 to TypeSafe.
5. **The six sessions** for section 10.

Already settled by the owner: the summarizer is whichever model is configured;
insights cover both the web and the desktop; this is a priority; and Jev is
included where it fits.

## 13. What is left out

- Strands other than `main`. Sub-agent results reach `main` as messages, and
  those are read. Separate coverage needs the strand grant first.
- A digest across sessions, and search over facts. The first design has to be
  good for one session.
- Feeding insights to agents, memory or the advisor. A wrong insight would
  become an input to work.
- Editing a fact. A person can mark a line wrong. A corrected record is a later
  design.
- Automatic closing, approval or any other action. Insights only report.
- Relayed sessions on another orchestrator. Their insights stay where the
  session lives, and reading them through the relay is a later slice.
