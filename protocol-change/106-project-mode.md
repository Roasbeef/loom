# protocol-change/106: projects, tickets and the trigger origin

**Status**: PROPOSED 2026-11-01, built on draft PR #1164. The owner accepted the design's
five decisions ([docs/design-notes/project-mode.md](../docs/design-notes/project-mode.md)); the
formats are accepted when that PR merges.
**Affects**: the core `Origin` type (Part 1.1) by one variant; the client control
protocol (Part 1.6) by new `projects.*` commands; `loom.toml` by
`[project]`; the catalogue by `catalogue_projects`; a new per-project ledger file.
**Raised by**: the owner's request for a default project mode.
**Builds on**: [048](048-async-collaboration.md) (peer origin and receipts),
[059](059-strand-message-origin.md) as the strand origin's precedent,
[094](094-cross-orchestrator-sessions.md) (top-level sessions with no parent),
[095](095-worktree-workspaces.md) (a worktree per session).

## Problem

A project needs three things no interface offers today. External text has to reach a
worker with an attribution no model can forge. Clients need a board without
reimplementing ticket state. And a session's standing, router or worker, has to
change how the registry treats it.

## What was considered

### Delivering external text as harness text (rejected)

Completion notices and schedules arrive as harness text in a user-role entry, which
needs no format change. It was rejected because the text in this case is hostile by
assumption, and it would read in the harness's voice in the transcript and in provider
rendering.

### Reading external text only through a tool result (rejected)

A worker could get IDs and read everything through `project_read`, and a tool result
is already understood to be untrusted. It avoids the Part 1 change. It was rejected
because a follow-up has to steer a running worker at its next checkpoint, and a steer
is a message. An ID alone costs the worker a read for every comment.

### A new session kind in the catalogue (rejected)

A `kind` column would name what's special about a router. It was rejected because a
typed projection over the project row gives the same exhaustive matching with no
change to session records, and delegates show a row can be the marker. The note's
"typed standing" section has the argument.

### A change doorbell now (deferred)

A contentless `projects.changed` event would spare clients a poll, and it would be the
first event on the control socket after `hello`. We start pull-only with a revision and
add the event if polling shows a cost.

## Decision

### The trigger origin

`core/message.Origin` gains one variant:

```gleam
TriggerOrigin(source: String, trigger: String, actor: String)
```

It encodes with its own tag, and a malformed one fails decoding as corruption, as
`PeerOrigin` does. Only the project engine's actor writes it, from the stored trigger
and never from tool arguments. Provider rendering fences the body and labels it with
the source and actor. Attribution isn't authority: no code reads this origin to grant,
widen or skip a check, the same rule that holds for `StrandOrigin`.

An owner's turn typed into a worker keeps its human `Origin`, and the ledger records it
by entry ID.

### Control commands

All are owner-only in the first version. Reads are classified by `read_only`.

| Command | Read | Meaning |
|---|---|---|
| `projects.create` | no | Create a project for a workspace, with its router session |
| `projects.list` | yes | The owner's projects, with their counts by stage |
| `projects.board` | yes | A page of tickets, needs-a-person first, with `revision` |
| `projects.ticket` | yes | One ticket with its Mandate, assignments, inputs and session ID |
| `projects.post` | no | Add an explicit trigger from the composer, keyed by a request ID |
| `projects.answer` | no | Answer a question, echoing its `seq` |
| `projects.stop` | no | A person's stop, which withdraws the Mandate |
| `projects.retry` | no | A new assignment for a stalled ticket |
| `projects.publish` | no | Publish past a failing check; recorded with the principal |
| `projects.requeue` | no | Queue a stored trigger for a fresh Eval |
| `projects.set_mode` | no | `off`, `observe` or `auto` for one source and rule; `auto` is refused without a current verdict |
| `projects.labels` | yes | The recorded triggers of a rule that want a label, with the labelled count |
| `projects.label` | no | A person's `accept` or `reject` of one recorded trigger |
| `projects.verdict` | no | Measure a rule's labelled triggers on a lane and record the finding |

### A ticket on the wire

```json
{
  "id": "t_01",
  "project": "p_01",
  "title": "Fix the flaky snapshot test",
  "stage": "person/review",
  "session": "s_01",
  "mandate": {
    "strength": "explicit",
    "via": "addressed",
    "source": "github",
    "actor": "roasbeef",
    "policy_version": "v7"
  },
  "check": {"commit": "abc123", "outcome": "passed"},
  "question": null,
  "pull_request": "https://github.com/owner/repo/pull/1",
  "ended": null
}
```

`stage` is one of `person/delivery`, `person/answer`, `person/review`, `person/blocked`,
`person/failed`, `queued`, `idle`, `working`, or `ended/<outcome>`. Clients display it and
never derive it. `question` is null or `{seq, text, options}`, and the answer echoes `seq`.
Unknown fields follow the forward-compatibility rule of `docs/client-protocol.md` section 1.5.
Each record is added to that document and checked against live frames before the slice lands.

### Configuration

```toml
[project]
check = "make check"
protected_paths = ["Makefile", ".github/**"]
max_workers = 4
token_ceiling = 5000000

[[project.source]]
kind = "github"
allow = ["roasbeef"]
bots = []
```

Every key is optional, and a project with no table has the composer as its only source and
inferred work `off`. `[roles].router` is added beside `advisor`, falling back to `subagent`
then `main`.

### Durable state

`catalogue_projects` holds the project's ID, workspace, router session, ledger path and state,
and the catalogue version moves by one. The ledger is one SQLite file per project with one writer:
triggers, threads, decisions, tickets, assignments, effect rows and the outbox's receipts. It is
never replicated. A worker's request key derives from `(ticket, assignment_seq)`. Durable decoders are total. The `project` package holds no I/O and is added to
the R6 list.

## What it costs

A Part 1 origin variant means a client that predates it fails a whole session that holds one, so
older clients must be stopped first, as with 059. That's the reason to land the reader before any
writer. Every new standing is one more arm at each registry site, on purpose. A second SQLite file
per project adds a store to back up and retain, and a state that crosses it and a session's store
can't commit atomically, so effects carry derived keys and the human-turn ledger is rebuilt from the
log. Reopening at boot narrows "discovery is not execution" for owner-written rows, and each router
adds a resident session's memory for as long as its project lives.

## Addendum: the owner's board on the web view (2026-11-01)

**Affects**: the home page's server component (`web_view/home`) and its socket
(`client/daemon/ui_socket`) by one capability, one admitted click region and two page
reads; `docs/client-protocol.md` section 3.32 by four commands. No new HTTP route, no
new WebSocket route, no content security policy change, no new event class and no new
daemon command beyond the four named below.

**The commands.** `projects.ticket` (a read), `projects.answer`, `projects.retry` and
`projects.requeue` finish the set the first version listed. `projects.answer` echoes the
question's `seq`, and an answer whose `seq` is not the ticket's open question is refused
`conflict` and records nothing. The board record gains `opened_ms`, the arrival time of the
ticket's opening message, or null; a client shows an age only from it.

**The page.** The owner's home draws a Projects section above its centre (moved into the inbox's Projects folder by the addendum on creating a project; its clicks are beneath `home.table_path` and the region `home.projects_path` was removed), and a ticket
opens as a pane of the centre. Both are part of the home's existing socket, so they add
no route. Their authority is the creation capability's own, stated here because each new
reach needs it written down:

| Reach | Who | How it is admitted | Checked again by |
| --- | --- | --- | --- |
| The section is drawn and the board is read | The daemon's owner, on a page minted to operate | `Start.projects` is `Some` only through `ui_socket.home_projects_capability` | `projects_for`, which repeats the owner check before it asks a project's actor |
| A click on a ticket's button | The same page | A `click` beneath `home.projects_path` (`0\t2\t0`) is admitted by the `Submitting` and `Administering` rights and not by `Browsing` (`home_event`) | The component honours the press only for a project and ticket in the boards it holds |
| A ticket is read | The same page | The press above | `ticket_read_for`, the owner check again |
| An answer is sent | The same page | A `submit` beneath `home.table_path`, which the owner's socket already admits for its other forms | `answer_for`: the owner check, then the project's actor, which compares the echoed `seq` with the open question |

An observer-ceiling page, a member's page and a page on a daemon with no project table get
no capability, draw no section and ignore the messages. A forged frame at the region is
dropped by the socket before it costs a render, and a forged message that survives it is
ignored by the component. The browser supplies one value, the answer's text, from a form
with exactly one field. Every ticket string is external text, passed through
`text_hygiene` once by `session_view/project_board` and drawn as a text node: no class,
attribute, key or address is built from one. The feed hands the page the daemon's JSON
untouched (`client/daemon/ui_projects`), so the page and the control command read one
body.

**Not built.** The change doorbell, `set_mode` and `publish` controls and the verdict view
stay out of the page; the ticket page has no control for them. (The host check, the pull
requests and the answer's relay were built later; see the addendum below.)

## Addendum: done means verified (2026-11-01)

**Affects**: `docs/client-protocol.md` section 3.32 by one command, three ticket fields and
one board field; `[project]` by three keys; the project ledger by two engine events and the
host records they need. No change to the jail, to any worker tool, or to the session wire.

**The commands and records.** `projects.publish` (owner only, recorded with the principal)
publishes a ticket's current commit past a failing or missing check, and is refused while
`publish` is off. A ticket gains `check` (`{commit, outcome}` once the host's check has judged
the head) and `review` (the host's sentence for why a ticket waits for a person). The board
gains `unrouted` on page zero: messages the router was offered three times and decided nothing
about, each with the text a person needs and a `projects.requeue` to offer it again. Nothing is
dropped on the way: an explicit message that ends there is that record.

**The configuration.** `check`, `protected_paths` and `publish` join `[project]` (see
`docs/configuration.md`). All three default to doing nothing outward.

**The events.** `HeadObserved` carries the host's reading of an idle worker's branch, with its
verdict on the protected paths, and `ReviewRequested` carries the host's reason for asking a
person. Both are written by the host and neither can be built from a model's output. The
engine asks for the first with the `ObserveHead` effect when a worker reports idle with no
open question; protected paths are decided before the check, so a head that touches one has
no check requested. `OpenPullRequest` is renamed `PublishBranch`, and a later commit asks for
it again so the branch and the pull request show the new head. `RelayAnswer` is gone: an
answer is delivered as a trigger by the same path as any input.

**What reaches the outside.** The host pushes `<commit>:refs/heads/project/<ticket>` to the
`origin` remote with the daemon's own credentials, without force and without the repository's
hooks, and speaks to GitHub only through `gh api` on the REST interface. A ticket's title is
the one model text in a pull request, and it is capped, stripped of anything that could
mention, link or reorder text, and prefixed with the ticket's id. The body is built from ledger
facts: the ticket, the commit, the check command's digest and the ledger entry of the run. The
host looks for an open pull request from the branch before it creates one.

**What it costs.** A check runs with the network off, and a toolchain that needs the network to
build fails its check until that is given a reason to be otherwise. This addendum originally also
listed a residual risk: the repository's `.git/config` was a file a worker's sandbox could write,
because a worktree shares its repository's configuration. The addendum below removes it.

## Addendum: a worker has a clone, not the owner's repository (2026-11-02)

**Affects**: where a worker's workspace is and what the host reads. No wire command, no ledger
event shape and no catalogue column changes, and no key joins `[project]`. A review reason,
`intake_refused`, joins the three the ledger already stores (`project/codec`).

**The problem.** A worker's workspace was a linked worktree of the owner's checkout, and the session
policy makes a linked worktree's Git directory writable, which is the owner's `.git`, with no mask
over its hooks, configuration, refs or objects. A worker that read hostile text could plant a hook or
a `core.hooksPath`, `core.fsmonitor` or `core.sshCommand` there, which the owner's next Git command
in their own checkout runs outside any jail, whatever `publish` says. It could alter another ticket's
branches and objects, which share a common directory. With `publish` on, the host's unjailed push
honoured a worker-written `remote.origin.url`, `pushurl`, `url.*.insteadOf`, `core.sshCommand`,
`credential.helper` or `http.proxy`. And `refs/replace/*`, `info/grafts` or an object swap could make
the protected-path diff and the check read different content from the tree the push shipped for the
same commit id.

**What was considered.** Filtering the configuration keys a worker may set (rejected: the list is
open-ended and each omission reopens the hole), masking hooks and configuration inside the owner's
`.git` while leaving refs and objects writable (rejected: `git commit` then cannot run, and objects and
refs remain a way to change another ticket), and changing `widening_linked_worktree` for every session
(rejected: a person's own linked-worktree session keeps today's behaviour).

**Decision.** No session of `Worker` standing has the owner's repository as its Git directory.

1. A worker's workspace is an independent clone the host makes under the state root,
   `projects/<id>/tickets/<ticket>-<seq>`, with `--no-hardlinks`, no alternates, and `origin`
   removed. Its `.git` is a directory inside the workspace, so `workspace_policy` adds nothing. The
   daemon refuses to build a worker session on a clone whose `.git` is not a directory.
2. Each project has a bare host repository, `projects/<id>/host.git`, written only by host code and
   masked in every session. Every host Git command in it runs with the system and global
   configuration off, replacement objects off and no redirecting variable set.
3. On `HeadObserved` the host fetches exactly the commit the clone's branch names into the host
   repository, in the sandbox with the clone read-only and `transfer.fsckObjects` on, and requires
   the host repository to hold the same commit id. A refusal, including a refused fetch, is a
   `ReviewRequested` with the reason `intake_refused` and the host's words.
4. The protected-path diff (`base...commit`, with `base` the owner's `HEAD` fetched into the host
   repository), the check's repository (cut from the host repository at the commit) and the push all
   read the host repository.
5. The push goes from the host repository to the URL that `origin` had in the owner's checkout when
   the project was created, pinned in the host repository and given literally on the command line,
   with no remote name. The owner's global Git configuration still applies to that one command, which
   is how their SSH and credential setup reaches it.
6. A clone that ends with its ticket is removed unless it has working-tree changes or any ref or `HEAD`
   naming an object the host repository lacks. Every ref is compared, so a clone that looks clean from
   the branch its `HEAD` names does not hide commits on another.

**What it costs.** A clone copies the repository's objects, in time and disk, once per assignment. The
host repository keeps every commit it takes in. A worker's jail can still read the other tickets'
clones, because a mask over a clone would refuse every call of a session that outlives it. The owner's
`origin` is read once, when the project is created, and a project created before this change pins it
the first time its actor starts. A kept clone's hooks and configuration are the worker's, so a person
fetches from `refs/tickets/<ticket>/<commit>` in `host.git` and does not run Git inside it. The
project's pinned URL lives in a file inside the host repository and not in a catalogue column: a
column would have been catalogue version 21 and a regeneration of the SQL modules, for a value only
the host reads.

## Addendum: the GitHub source (2026-11-02)

**Affects**: `[project]` by `queue_limit`, `attention_limit` and the arrays `source` and `rule`; the
client control protocol by `projects.set_mode`; the board by `would_have_done` and `sources`; the
project ledger by one host record kind for a source's note, one for a compaction's marker, and a
snapshot document that a start now reads. No change to a worker's tools, the jail or the session wire.

**The source.** The daemon polls one repository, the one the project's pinned push URL names, with
`gh api` on the REST interface and the owner's credentials. It uses no webhook, no notifications API and
no GraphQL, because the owner's GraphQL quota is shared by every agent running as the same user. A
pass reads new issues, issue and pull request comments, pull request review comments, failed check runs
on the default branch and on the head of each pull request a ticket opened, and whether those pull
requests merged or closed. A read position is a cursor per stream in the ledger, and a stream with no
cursor starts at the present. A `403` or `429` with `retry-after`, or with an exhausted
`x-ratelimit-remaining`, defers the next pass to the time the headers name; failures in a row double the
wait up to an hour.

**Every field from GitHub is untrusted.** The decoders are total. A trigger's id is a function of
GitHub's (`gh-i|c|r-<id>`, `gh-ci-<id>`), so a page read twice is stored once, and a thread is
`gh-<number>`. The sender is `Person` on `allow`, `ListedBot` on `bots`, `CiFailure` for a failed check
and `Unlisted` otherwise; `Owner` is never produced from GitHub. The agent's own account is dropped
before the engine sees it. A text is stored whole up to 32768 code points and handed to a session cut at
4000 with a pointer, and `project_read` serves the whole text. A trigger descending from a pull request
the project opened carries a generation one past its ticket's.

**Rules and modes.** A rule matches by literal strings, compared without case, in file order, whoever
the sender. Its first mode is its configured one, `observe` by default; a person's later mode, set by
`projects.set_mode`, survives a restart. `auto` is refused in words until a rule has a current passing
verdict, so a rule configured with it starts in `observe`. In `observe` an inferred candidate that
passes the gate and a rule goes through the router, and the engine records `WouldAccept` and does
nothing else. The board lists those under `would_have_done` for the owner.

**Overload.** `queue_limit` and `attention_limit` are the engine's existing per-source bound and its
needs-a-person limit. The engine gains one rule, a cap of 20 inferred triggers per actor per hour, after
which the actor's triggers are shed and recorded as shed. Shed work is counted on the board.

**Replies.** A router reply to a GitHub thread goes out as an issue comment only when
`[project].publish` is `pull_request`. It is an outbox row ordered per thread, its text is cut to the
purpose's word cap, and `@`, `<`, `>` and `#` are replaced so the text cannot mention, tag or reference.
A marker comment is searched for before posting, so a repeated row posts once. With publishing off a
reply stays the draft the board shows.

**Retention.** Once a day, and only after 200 events, the actor drops ended tickets and settled
triggers older than 30 days that nothing remaining names, writes the engine's state without them as a
snapshot, and has the ledger delete the events below it in one transaction. The snapshot also carries
the host records that still matter and, for each dropped trigger, its decision, the ticket it named, and
the ledger entry it arrived at. A start reads the snapshot and replays the events after it.

**What it costs.** An ended ticket older than 30 days cannot be resumed by a comment on its pull request:
the comment reaches the router as a stranger's. The ledger keeps at most 20000 decisions. A rule's
literals also match an unlisted sender's text, so a literal an owner writes is a literal a stranger can
type; the rule's mode is what limits the cost, and `observe` costs a router turn per matching comment up
to the actor cap. The poller runs one pass at a time, so a page of 100 items per stream bounds the rate
at which a flood is read.

## Addendum: the Mandate decides the jail (2026-11-02)

**Affects**: nothing frozen. No Part 1 interface, wire record or `loom.toml` key changes. The
worker's base policy, its escalation seam and its tool ceiling are now derived from the ticket's
Mandate each time its session is built (`client/project_jail`).

**What a Mandate sets.** An explicit Mandate gives the worker the owner's session policy unchanged. An
inferred one gives it the same policy with the network turned off. Approvals go to a person for an
explicit Mandate and for an inferred one whose admitting rule granted them, and are refused for the
rest: the worker's escalation seam is `escalate.none`, which writes no record, so nobody is asked and the
call settles in band. No worker holds a credential. The tool ceiling is the same at both strengths and
refuses the peer and `agent_*` tools.

**Registries only is enforced as no network.** The design note says an inferred worker reaches package
registries only. `NetworkProxy` with an allowlist can state that, but nothing enforces it:
`policy.narrow_unenforceable` turns every proxy into `NetworkOff` and the call is refused with a
narrowing, and `bash` asks for whatever network its base allows. A proxy base would therefore refuse
every shell command an inferred worker ran, including those that touch no network. Considered: building
the egress proxy sidecar, which is a separate piece of work; and mapping to `NetworkProxy` anyway, which
breaks inferred workers. Decided: map to `NetworkOff`, which both the broker and the jail enforce. It is
narrower than the note and never wider. What it costs is that an inferred worker cannot fetch
dependencies, so work that needs them reaches a person. `client/project_jail.registry_hosts` keeps the
list for the day a proxy can enforce it, and a test pins that the broker refuses a registry allowlist
for both strengths.

**Where it is read from.** The actor tells `project_book` each ticket's Mandate when it starts and again
before it starts a worker, because a session's builder runs while the actor waits for it and cannot ask
the actor. The Mandate never changes once the ticket exists, so this is a copy and not a second source of
truth. A worker's `set_config` takes no key that names a network, an approval route or a sandbox, and its
`active_tools` are held to the ceiling, so nothing the worker sends changes the jail.

## Addendum: the verdict (2026-11-02)

**Affects**: `docs/client-protocol.md` section 3.32 by `projects.labels`, `projects.label` and
`projects.verdict`, and by a `verdict` object on each rule of the board's `sources`; the project
ledger by three engine events (`Labelled`, `RouterPinSet`, and a `VerdictRecorded` that carries a pin
and what it covers); the snapshot document by the router pin and the labels. No change to a worker's
tools, the jail or the session wire.

**The problem.** `auto` was refused for every rule because nothing could produce the passing verdict
the design asks for. A verdict has to say what it measured, hold only while that stays true, and not
claim more than the measurement can.

**What was considered.** Judging the router with the simulator was rejected: a simulated session's
model is its script, so the decision under test would be the script's own (see the conformance case
`a_router_shaped_script_converges_but_the_decision_is_the_scripts_test`). Building a tape from the
event log was rejected: retention deletes events below a snapshot, and the state already keeps a
thread's entries newest first and never rewrites one, so the state gives the thread as it stood.
Passing on "the instrument did not say Harmed" was rejected, with the numbers below.

**Decision.** A person labels recorded triggers of a rule `accept` or `reject` (`projects.label`), at
least thirty (`judge.needed_labels`). The label is a ledger event, only the owner reaches it, and
retention never drops a labelled trigger. `projects.verdict` builds the rule's tape (`project/tape`):
each trigger, the thread as it stood at that trigger, the relation the gate saw, and what the router
answered. It then measures with `evalstat`. A trigger is a task, a trial passes when the decision
matches the label, and the recorded arm is what the project did at the time.

There are two lanes, and they claim different things. The replay lane runs each labelled trigger
through the gate as the code stands, with the router's recorded answer served back. It is
deterministic and free, and it says the same inputs give these decisions; it says nothing about the
router's prompt or model. The live lane asks a router three times per trigger and says how that router
judged these triggers.

*The scratch judgement session.* The live lane does not use the router's own session, whose `route` tool
applies decisions to the ledger and whose conversation would let one trial see the ones before it. Each
trial opens a session of its own in memory (`client/project_judge_session`, through `harness`) with the
router's pack and the router's resolved model (`serve.routed_identity`: the head of the `router` role,
else `subagent`, else `main`), and one tool: `route`, with the router's name, schema and wording, whose
executor records the items the model gave and applies nothing (`tools/project.judge_tools`). There is no
`project_read`, `reply`, `bash`, `code_mode`, extension or peer tool, and the tool context refuses every
jailed execution. A successful `route` call ends the run. The trigger's text arrives under the router's
own `TriggerOrigin`, so provider projection fences it with a marker longer than any run of `=` in the
text, and the thread as the tape holds it (ids and whether each was received, oldest first, nothing
later) comes first as host text. Any action but `ignore` for the candidate counts as taking it on, as the
tape records it; a run that routes nothing for the candidate counts as declining and is counted in the
report as unrouted. The session retries a failed request three times and not without limit, so a
rejected key fails the run instead of holding it to the wall limit.

*The run is bounded and does not block the project actor.* `projects.verdict` with `lane: live` starts
the run in a weft task and answers at once with `state: running`. Four trials run at a time
(`project_judge.default_concurrency`) and the whole run has twenty minutes
(`project_judge.default_wall_ms`). The first trial that fails ends the run, since a verdict over a
partial set of trials is not a verdict and further calls would be spend with nothing to buy. The task
reports each trial's spend to the actor as it ends, and the actor holds the run in memory: the board's
`run` object for the rule shows `done`, `of`, `calls` and `tokens` while it goes and how it ended after
(`passed`, `failed`, `incomplete`) with the same spend. A second run on a rule whose run is going is
refused in words. A run that fails, is cut off, or finds the router pin changed when it ends (a verdict
recorded under the new pin would claim the new model) records nothing. The run is never resumed: a
restart ends it with the actor and the restarted actor has none.

*Every scratch session stops.* A trial closes its session when the model has answered or failed. A trial
cancelled from outside, by the wall limit or by a failed sibling, is killed and cannot close what it
opened, and a session left to die with it would keep restarting a writer whose store is gone. Each
session is therefore opened and held by a custodian process, which the run adopts as the trial's owner
(a weft managed task): the run asks it to close when it cancels the trial and holds the trial's slot
until it has ended. The custodian also closes the session when the trial's process goes down for any
reason, which is what the project actor stopping does. The tests check each path: success, failure,
the wall limit and the actor killed while trials are in flight.

A pass needs three things: the instrument's verdict is neither `Harmed` nor `Incomplete`, the
instrument's interval of the change in agreement stays above a thirty-point drop
(`judge.max_bound_points`), and the candidate's own agreement with the labels reaches 75 percent of
its trials (`judge.min_agreement_points`). The second is needed because the recorded arm is one
decision per trigger and not three trials. On the synthetic plans in
`project/test/project/verdict_test.gleam` (300 plans of thirty triggers, three live trials) the verdict
reads `Harmed` on 60 percent of thirty-point drops and 18 percent of fifteen-point drops, against the
instrument's own 95 and 40 percent with three trials on both arms. Passing on "not `Harmed`" would let
about a third of thirty-point drops through. With the interval rule, 4 percent of thirty-point drops
pass, 36 percent of fifteen-point drops pass, and 87 percent of runs with no change pass. A pass rules
out a large regression and does not show parity, and the verdict records how far down its interval
reached (`bound_points`).

*The absolute floor.* Both of those compare the candidate with the recorded arm, so neither says the
candidate is any good. A router that disagrees with the person on half the triggers, and did so when it
was recorded, shows no change on either arm and passed the interval rule on 249 of 300 synthetic plans.
The third requirement is the absolute claim, at most one trial in four against the person's label. The
value, 75, follows from the size of a run. A guess agrees on half the trials. A router that answers the
same way every time clusters its three trials, so thirty triggers give an observed agreement a standard
error near 9 points, and 75 is 2.7 of them above guessing. A router that is right 85 percent of the time
passes about nine runs in ten, and one that is right 75 percent of the time passes half of them. A lower
floor would admit routers the person's labels say are wrong on more than one inbound message in four,
and `auto` acts on those messages without asking. The figure is rounded down, so a run on the line is
not counted in. Re-run on the same plans (`verdict_test.gleam`), with a router that agrees on 45 to 55
percent of triggers on both arms, the interval rule alone passes 249 of 300 plans and the floor passes
none; at 60 to 70 percent the floor passes 2; at 80 to 90 percent it passes 264. For routers that agree
on 75 to 100 percent with no change, 280 of 300 pass. For a fifteen-point drop from a router that agrees
on 80 to 100 percent, the interval rule passes 124 of 300 plans and the floor 68. The interval rule's own
figures above do not move, because the floor can only remove passes. The floor applies to the replay
lane as well, since `outcome_of` is shared: a replay of a router whose recorded decisions agree with the
labels on under 75 percent of the trials fails, which is the signal that the pair should not be in `auto`.

The floor as first written took one share over all the trials, and that cannot see a router that
declines everything when most labels are rejects: such a router agrees as often as they are rejects, so
a person who labels thirty triggers of which two are accepts had a floor that a router that never accepts
passed at 93 percent. The floor is now taken per label class, among the triggers labelled accept and among
those labelled reject, and the lower of the two is `agreement_points`. The router that declines everything
reads 0. The plan figures above are measured that way, with half the labels of each kind, and they are
lower than the overall share gave (the figures that were 283, 278 and 96 above) because the lower of two
noisier shares is lower still. A label set with no accept, or no reject, cannot pass, so `judge.judge`
refuses it (`MissingLabelClass`) and the live lane refuses it before it spends a call, in words that
name the missing kind. A second-pass figure the old text gave, a router right 75 percent of the time
passing about half of runs, was a guess and not a measurement; on these plans it is 82 of 300.

A verdict is pinned to the policy version, a digest of the router's pack, and the router's profile and
model key. `RouterPinSet` announces the last two at each start and writes nothing when they are
unchanged. Changing any of the three makes every verdict measured under the old pin stale, and the
engine returns the pairs that relied on it to `observe` in the same event, so the demotion is in the
ledger and survives a restart. `auto` is refused without a current passing verdict for that source and
rule, in words that say which of the three changed and how many labels are missing. A rule configured
as `auto` starts in `observe` unless a current verdict already exists. Explicit work never reads any of
this.

Only a live pass unlocks `auto` (`state.verdict_of`). A replay pass reads `replay_only` and unlocks
nothing, because replay serves the router's recorded answers back: an unchanged gate agrees with its own
recording whatever the labels say, so a replay pass would admit a router that was never judged. The
daemon runs the live lane, so a rule reaches `auto` through a live pass, and only through one.

**What it costs.** The model in the pin is the registration's profile and model key, because the
model a `[roles]` chain resolves to is chosen when the session opens and is not visible to the
project. A change to that chain alone does not move the pin. The prompt revision is the router's
pack, not its tool descriptions. Thirty labels is a person's effort per rule, and a rule with fewer
cannot run on its own. The replay lane re-runs the gate and serves recorded router answers and
overload outcomes, so a change to the queue limits or the attention limit is not judged by it. A
tape's relation is derived from the state's subscriptions, which are not timestamped, so it is the
state's record of what the gate read and not the gate's own stored input.

The live lane measures the router's model on a reduced context. The scratch session has `route` and not
`project_read`, so it cannot open a ticket's card or another message of a thread before it decides, which
the router can; the pack still names `project_read` and `reply`, and a call to either is refused as an
unknown tool and the model is free to try `route` again. The system prompt is the router's pack rendered
for one tool and carries none of the operator's instruction files, which the router's own prompt may. A
live pass says how the model judged these triggers with what the scratch session shows it, and a router
that leans on `project_read` to decide is measured without it. The run costs ninety model calls for thirty
triggers, a daemon restart loses a run in progress and its spend, and the spend of a trial killed
mid-request is not counted. The twenty-minute wall limit and the four trials in flight are constants and
not configuration.

## Addendum: review fixes (2026-11-02)

**Affects**: one new `ReviewReason`, `InferredWork`, written as `{"k":"inferred_work"}` in a
`ReviewRequested` event and in the snapshot's ticket facts, and a board `review` sentence for it. An
older ledger never holds it, and a reader that predates it fails the decode of a line that does.
No command, wire field or `loom.toml` key changes.

**Inferred work is published by a person.** `NetworkOff` on an inferred worker does not stop it from
writing what its sandbox reads into a commit, and the host publishes a passing commit with the owner's
credentials. Considered: scanning the diff for secrets, which is open-ended; and a host check on
the Mandate in `start_publish`, which leaves an engine that asks for a publish it will not get. Decided:
`work.check_passed` on an inferred Mandate sets the review reason and emits no `PublishBranch`, so the
host cannot publish it by any path. `PersonPublished` still does, with readiness `Published`.
What it costs is a person's click on every inferred ticket that would otherwise have opened a
pull request by itself.

**Inferred text does not steer an explicit ticket.** `intake.takes` gave an inferred comment on a
followed thread to any open ticket when the comment's rule pair was in `auto`, whatever the ticket's
own Mandate. A stranger's matching comment could then steer a worker that holds the owner's network,
and the host publishes that worker's commit after a pass, which is the case the inferred worker's jail
and the person-publishes rule exist to stop. Considered: marking the ticket inferred once such text
reaches it, which changes a Mandate after it is written and breaks its immutability; and keeping the
delivery but withholding publication, which still lets the text drive a worker with the owner's
network. Decided: an inferred trigger reaches a ticket only when that ticket's Mandate is inferred.
`intake.takes` refuses it for an explicit ticket in every mode and the trigger goes to the router.
`route.route` refuses `attach` and `resume` of an inferred trigger onto an explicit ticket with a new
`Refusal`, `InferredOntoExplicit(trigger, ticket)`, which changes nothing, while `accept` still opens
an inferred ticket. `work.retry` keeps the same rule when it rebuilds the inbox from the origin
thread. No wire field, command or `loom.toml` key changes, and the refusal is a sentence on the
router's result. What it costs: a CI failure on an explicit ticket's pull request is inferred, so under
`auto` it no longer reaches that ticket's worker and becomes a candidate for a new inferred ticket,
which a person must publish; and a follow-up that only a bot or a non-addressing person wrote no
longer reaches the worker it was about. A person who wants the worker to act on such text addresses the
agent on the thread, which is an explicit trigger.


## Addendum: the template (2026-11-02)

**Affects**: one new `[project]` key, `setup`, and a new row on a project's board; one new host ledger
record pair, `template_built` and `template_failed`, and one new effect-row kind, `template`, which a
reader that predates them settles as an unknown job and reads as no template. `projects.retry` accepts
the ticket name `setup`. The check's `PATH` is the daemon's own. No engine event, no frozen interface
and no wire field changes.

**The problem.** Measured on a real Loom task, a check ran in a fresh clone with a fixed `PATH`, `HOME`
set to a directory in the tree, and the network off. `go` was not found, the system `python3` was too old,
and neither hex packages, Go modules nor Git dependencies could be fetched. The check has to stay offline,
because it runs code a worker wrote. A worker's clone was also a 228 MiB `git clone --no-hardlinks` each.

**What was considered.** Turning the network on for the check: rejected, because a worker's code would
then run with the network on and with the repository's own secrets in reach. A shared dependency cache
outside the trees that every check mounts read-only: rejected, because the cache has to be filled by
something with the network on, which is the same step, and a mount of the host's cache into a jail widens
what the jail reads. Fetching in the clone before the worker starts: rejected, because it runs the
repository's scripts in a tree the worker is about to write. Decided: a template.

**The decision.** `setup`, an optional command of at most 4096 bytes, is run once per base commit by the
host, on a clean checkout of the recorded base that the host cut from `host.git`, in the check's jail with
the network on. The jail is the check's with two differences: the network is on and the CPU, wall and file-size
limits are lifted (the caller's timeout is the wall), with memory raised to 8 GiB and processes to 4096.
Its only writable root is the tree, `HOME` is `<tree>/.loom-check-home`, `TMPDIR` is `$HOME/tmp` (the jail
leaves no other place to write, so a toolchain's work directory goes there), the state-root
and credential masks apply as for a check, and the environment carries only the daemon's `PATH` and the
check's fixed variables. Then `check` runs once on the same tree with the network off, to show it passes on
the clean base. Only then is the tree renamed to `<state>/projects/<id>/template`. It is a normal
non-bare repository holding no linked worktree, alternates file or link under `.git`, and its
`.git/config` holds only what `git init` writes, because it was made by fetching one commit from
`host.git` by path: no remote, no URL, no credential helper. It is masked from sessions and checks as
`host.git` is.

Each worker clone and each check tree is `git-cow copy <template> <dest>`, or `cp -RPp` when no
`git-cow` is found or it fails for any reason but refusing the template, moved to its commit by a fetch
from `host.git` and a checkout that keeps ignored files. Exit 2 from `git-cow` is a refusal of the
template and is an error. The copy runs in the sandbox, writable only in the destination's parent. A
copy of a template carries no credential, and nothing a worker writes reaches the template, `host.git` or
the owner's `.git`. Files the build left untracked are listed in the template's `.git/info/exclude`, so
a clone reads clean.

The daemon's own `PATH`, read once when the machine is read, is what `setup` and `check` see. The system
directories are the fallback when it has none. A worker's tools get it too, after the owner's
`[tools] path` (see the addendum on failed checks).

The lifecycle is a pure state in the project actor: preparing, ready at a commit, failed, or base check red.
A build is one durable `template` row run in a weft task, its two outcomes are host records, and replay
rebuilds the state. A new assignment waits, its attempts untouched, until the template is ready, so
tickets queue and nothing fails. If `setup` or the base check fails, no worker starts and the board's
sources list carries a row for the setup that says it is the project's setup and not any ticket, with the
last 4000 characters of the output. The base is looked at every ten minutes and rebuilt only if it
moved, in a new directory swapped in on success, so a failed rebuild keeps the last good template and shows a
note. A build interrupted by a crash is cleaned up and redone, and a swap that stopped between its two
renames is undone before anything else.

**What it costs.** A dependency change in a worker's commit is not fetched: the offline check fails,
and a person decides. `setup` runs the repository's own scripts with the network on, jailed: it can
read what the host reads minus the masks, write only the template, and reach any host on the network, so
reading `setup` is reading the build file of a repository about to be run. A rebuild uses CPU and disk, up
to one per ten minutes. A copy that is reading the old template while a rebuild swaps it can fail, and the
ticket tries again. Build output that is not ignored by the repository is excluded from the clone's
`git status`, so a worker's file at one of those paths is invisible to the host's clean test. The template
is a second copy of the build on disk, and the copies are cheap only where `git-cow` can clone.
What `setup` writes must also be relocatable: the base check runs at `.template.making` and the copies
run elsewhere, so an absolute path that `setup` bakes into its output (a virtual environment's shebang
lines, say) names the build directory and breaks in every copy. A `setup` that changes a tracked file
(a lockfile a package manager rewrote) fails the build, because no exclude hides that change from a copy.

## Addendum: a failed check is seen, and never sticks (2026-11-02)

**Scope.** One new stage, `person/check`. One new action, `recheck`, and one new command,
`projects.recheck`. A fuller `check` object on the ticket. A new engine event `RecheckRequested`, a
`cause` on the check result event, and two ticket fields in the snapshot (`rejected` and
`failed_heads`). A `at_ms` field on the host's check record. The mutating ticket commands answer a
refusal in the project's own words. The `check` object, the stage and the action are additions that a
reader which predates them ignores or keeps as text, and no frozen interface changes.

**The problem.** Measured in a real run, a check failed on a worker's commit and the board read "Nothing
needs you" with the ticket `idle`. The failure was in the worker's inbox and the ledger and nowhere a
person looks. The note led the worker to treat a missing `go` as its own bug: about forty model calls
over twenty minutes, ending in a question that came to "run it again with go on PATH". When a person
answered, the same commit was seen again, the engine had already checked it and queued nothing, and the
ticket sat at `idle`. `projects.publish` existed on the wire and neither `loom project` nor the terminal
board offered it.

**What was considered.** Reusing `person/review` for a failed check: rejected. That stage stands on a
readiness (`AwaitingReview`, or a vouched commit with a pull request) that a failed check never reaches,
and a review is the question of whether to publish work that passed or was never checked, so two
meanings would share a word. Reusing `person/blocked`: rejected, since that is the worker's own report.
Checking the same commit again by itself after a person answers: rejected, since nothing about the
commit or the check's environment has changed and the result would repeat; a person re-runs it when they
have changed something. Counting failing heads in the host: rejected, because the stage has to know
whether the worker was sent back, and a decision that the stage depends on belongs in the ledger with the
failure. A `Bool` for "the worker was sent back": rejected for a two-word type.

**The decision.**

- `stage.of` gets row 6, `person/check`: the check failed at the head (readiness still `InProgress`,
  the rejection's commit is the head) and nobody is handling it. A session on its way, a worker at work
  and a worker that was just sent back to the failure each count as somebody, and the stage is then
  `queued` or `working`. Rows 1 to 5 still outrank it, so a question, a failed delivery or a worker's
  own `blocked` or `failed` report is shown first. `person/check` needs a person, ranks beside
  `person/review`, and is drawn by clients that predate it as an unknown `person/` stage.
- A rejection carries its `cause` (`test` or `environment`) and its `handling` (`worker` or `person`).
  The host classifies the cause from the exit status and the output: status 126 or 127, or output naming
  `command not found` or `executable file not found`, is the environment. The engine decides the handling:
  `worker` only for a test failure with a live assignment and at most `work.max_failing_heads` (3)
  different heads failed in a row on the ticket. A fourth head is the person's. The count restarts on a
  pass, on a person's answer and on a person's re-run, and a re-run of the same commit is not another
  head. The host sends the worker its note only when the engine says `worker`. The worker's first report
  after the note ends the status, so a worker that comes back idle at the same commit reads
  `person/check`, and one that reports progress reads `working`.
- `recheck` is listed when the check failed at the head, or gave no result for it. Its event clears the
  record of the failure while the check runs, marks the head as asked for, and asks the host to run the
  check on that commit. Clearing the record keeps the action from being listed twice before the verdict.
  The same commit seen again after a person's answer is not checked again by itself; the ticket reads
  `person/check` with `recheck`, `publish`, `close` and `stop` listed, and `retry` when no session is live.
- A stage `idle` is no longer shown for a session that a person has just spoken to: such a worker has been
  handed work and reads `working` until it reports. This is the same fix, for the answer case.
- The ticket's `check` is `null` before the host judges the head and otherwise
  `{commit, outcome, at_ms, command, output, cause, handling, note}`. `outcome` adds `unfinished` (no
  result) and `waiting` (the project's template has no base check proof, so the commit was not run
  against it). `at_ms`, `command` and `output` are from the host's record of the run for that commit and are
  absent when there is none; `output` is the last 4000 characters, led by the exit status, and is external
  text. `cause` and `handling` are present for `failed`. `note` is the host's sentence for `unfinished` and
  `waiting`.
- With a template, a check is run only when the template is ready, that is, when its own check passed on the
  clean base. Otherwise the worker's commit is not run against it. The row waits, neither settled nor
  deferred, as a session start does, and the ticket's `check` says `waiting` with the template's note.
- The note to the worker says, with a template, that the same check passed on the clean base at the
  base commit, that it runs offline with the project's prepared dependencies and cannot fetch anything, that
  a change needing other dependencies cannot pass it and is a question for a person, and not to install tools
  or change the environment. With no template it says the environment was never shown to work and to report
  an environment error to a person with a question. The words outside the fence are the host's. The
  check's output stays inside the fence as data, as before. No thread text reaches the note.
- `projects.recheck` (`project`, `ticket`) replies an echo. `projects.stop`, `close`, `retry`, `recheck`
  and `publish` answer a refusal as `bad_request` with the host's own sentence in `message`, where they
  answered the generic one. `publish` is refused while `[project].publish` is `off`, in words, as before.
  `loom project` gains `publish`, `retry`, `recheck`, `close`, `stop` and `answer`, each naming a ticket,
  and the terminal board gains `k` (check again), `P` (publish) and `x` (stop) on a ticket page. A publish
  says when it went past a failed check or without a passing one. Inferred work is still published only by
  a person.
- A worker's tools see the daemon's `PATH`. `tool_environment` carries the owner's `[tools] path`, then the
  daemon's own `PATH`, then the system directories, for every session, so the check and the worker find
  the same tools. The earlier addendum's sentence that a project's worker jails do not share the daemon's
  `PATH` is withdrawn: a test now pins the order.

**What it costs.** `person/check` is one more stage for a client to word. The engine state and snapshot
gain two fields that read as their defaults from older documents, and the ledger's check record gains one.
The environment heuristic reaches only what a check prints in words, so a missing library, a refused
network call, a wrong tool version and output in another language still read as a test failure and go
back to the worker. A test that prints `command not found` for its own reasons goes to a person, which
costs a look. A person who re-runs a check twice before the first verdict arrives cannot, since the
action leaves the list at once, but two re-runs on different clients in the same moment are two checks and
the second verdict is stale. A ticket whose assignment ended without the host ever sending
`AssignmentEnded` as exited or crashed (a sequence nothing produces) can still read `idle`, and the
model-based test says so.

## Addendum: settings held per project, and git-cow in the release (2026-11-02)

**Affects**: `[project]` by meaning, not by key: it becomes the default for every project. Three new
`projects.*` commands (`settings`, `set_settings`, `propose`). One new host record in the project ledger,
`setting`. One new field on the template build request. `loom project` gains `settings`, `set` and
`unset`, and `init` gains `--check` and `--setup`. A release gains `bin/git-cow`. No engine event, no
frozen interface, no catalogue or ledger schema, and no SQL changes: a host record is a JSON line in the
ledger. A build that predates the record refuses the ledger: it decodes a host line by its `host` word,
and an unknown word is an error, so a project that holds a setting cannot be started by an older
daemon until the record is removed.

**The problem.** `[project]` was daemon-wide and read once at boot. Two repositories on one daemon shared
one `check` and one `setup`, and any change meant editing `loom.toml` and restarting the daemon. A person
setting a project up had to know the commands and where to write them.

**What was considered.**

- Writing the settings back into `loom.toml`: rejected. The file is the owner's, comments and ordering
  included, and a daemon that rewrites it races an editor and loses a diff the owner meant to keep.
- A column or table in the catalogue: rejected. A setting is project history (who changed what, when),
  and the project's ledger already is the ordered, replayable record of a project. Putting it in the
  catalogue would add a store and a migration for no property the ledger lacks.
- Per-project `[project.<id>]` tables in the file: rejected. They need the project's id, which exists
  only after the project is made, and they still need a restart.
- A write that replaces all five keys: rejected. A client that read an old copy would overwrite a newer
  change unseen, and `publish` could be switched on by a write that was about something else.
- Letting the router propose settings: rejected. Repository text is untrusted, and a setting is a
  command the host runs. The owner confirms every value.

**The decision.**

- *Precedence.* The effective value of a key is the project's own, else the `[project]` file value, else
  the built-in default. The project holds `check`, `setup`, `publish`, `max_workers` and
  `protected_paths`. `token_ceiling` and the event sources stay daemon-wide. A key the project never set
  follows the file, including a file that changes while the daemon is down.
- *Storage.* Each change is one host record, `{"host":"setting","key","values","by","at_ms"}`, where
  `values` is the new words (one for a command, the mode or the count; any number for `protected_paths`)
  or `null` to give the key back to the file. Replay folds the records in order and so rebuilds what the
  project holds, with who changed it and when. Compaction keeps every record. A record this build cannot
  read is handled in two ways. A key this build does not know, or a value it would now refuse, is skipped
  at replay, since a ledger line is history and must not stop a project from starting. A line that does
  not decode, such as one with an unknown `host` word or a `setting` line of the wrong shape, is not
  skipped: it stops the project's boot, as every other malformed host line does.
- *The same rules as the file.* A value is parsed by the functions `client/project_settings` checks the
  file with, so it is refused for the same reason and in the same words.
- *No restart.* The actor replaces its policy and the engine's `max_workers` when a record is written.
  A changed `check` or `setup` changes the template digest: the template built with the old commands is
  not used, a build with the new ones is queued, and new workers wait for it while workers already
  running keep their clones and are not stopped. A build that was in flight under the old commands ends,
  has its answer dropped because it carries the digest it started with, and the wanted build is asked
  for. A check that was running under the old `check` command when it changed is dropped the same way:
  an answer whose command differs from the `check` in force settles nothing, and its row stays deferred
  and runs again under the new command. A change to `publish`, `max_workers` or `protected_paths`
  rebuilds nothing.
- *Authority.* The three commands are the owner's alone, checked per request like every `projects.*`
  mutation. The router has `route`, `project_read` and `reply`; a worker has `project_report` and
  `project_handback`. None of them reaches a setting and `project_read` has no resource for one, so no
  model, no worker and no GitHub text can change a value. A test pins the tool lists.
- *Conflict.* `projects.settings` replies a `revision`, the number of changes the project has had.
  `projects.set_settings` echoes it, and a write that read an older one is `conflict` and writes nothing.
- *Publish.* Turning `publish` from `off` to `pull_request` is refused unless the request carries
  `publish_to` equal to the URL the settings reply showed (`publish_url`, the origin that was pinned when
  the project was made). The refusal states that URL. The check covers the whole write, so a write that
  carries other keys beside it is refused whole, and a project with no remote cannot turn it on. Turning
  it off needs nothing. Inferred-work rules and `auto` are untouched.
- *Proposals.* `projects.propose` reads a short list of files in the root of the project's workspace
  (`Makefile`, `go.mod`, `gleam.toml`, `Cargo.toml`, `package.json`, `pyproject.toml` and the lock files
  that choose an installer) and answers `{check, setup, notes}`, each proposal `{command, because}`. It
  runs nothing. A file is read only if it is a regular file reached without a symbolic link and within
  256 KiB; a `Makefile` is read for target names matching `[a-z][a-z0-9_-]{0,31}` in its first 5000
  lines, and a `package.json` for script names. Every command is one of the table's fixed strings,
  chosen by the presence of an allow-listed name (`check`, `test`, `unit`, `lint` for a check; `deps`,
  `setup`, `bootstrap`, `vendor` for a setup), so no text from the repository reaches a proposal. A
  marker that was present and not read is a `note`. Nothing is applied by the command.
- *Wire shape.* `projects.settings` and `projects.set_settings` reply `{project, revision, publish_url,
  settings:[{key, value:[…], source:"project"|"file"|"default", changed_by, changed_ms}]}`. A page can
  draw it as it is. `session_view/project_settings_view` holds the decoders both hosts use.
- *CLI.* `loom project settings` prints each key with its value and where it came from. `set <key>
  <value>…` and `unset <key>` change one key for the project of the working directory. `init` makes the
  project, then either takes `--check` and `--setup`, or asks the daemon for a proposal and asks the
  person at the terminal to confirm each key or type another command. With no terminal it prints what it
  would use and the command that sets it, and sets nothing. Turning publish on takes `--publish-to`.
- *A refused template is caught when it is built.* After the tree is sealed and before it is swapped in,
  the build copies it once with the copier the project's workers will use, to a scratch name that is then
  removed. Only the copier's own refusal (exit 2) fails the build, as a setup failure with the copier's
  words, and the last good template stays. A copier that is missing or fails otherwise says nothing about
  the tree, because every real copy falls back to a plain one in that case.
- *git-cow in the release.* See below.

**git-cow ships.** `scripts/build-git-cow.sh` builds `github.com/roasbeef/git-cow` at the commit
`186b2e6f5c89` and `scripts/release.sh` puts the binary at `bin/git-cow`, beside `loom-exec`, where
`client/install` already looks first. The commit and the module hash of its source (`h1:Lo7cR7…`) are
pinned in the script, and it refuses to build if Go's hash of what it downloaded differs. Go also checks
the download against the public checksum database. The source is fetched and not vendored: building a
release already needs the network for the Go module cache (the sandbox helper and the microVM launcher
are built from `go.sum` the same way), so a fetch adds no new requirement, and a vendored copy would be a
second place a fix has to land. Moving the pin is a one-line change to a commit and a hash, reviewed as
the diff between two commits of a small repository. `make release-smoke` now proves the shipped binary:
the server's lookup answers `<root>/bin/git-cow`, and with only `/usr/bin:/bin` on `PATH` it copies a
repository into an independent one with its own `.git`. The module's `go.mod` declares the lower-case
path `github.com/roasbeef/git-cow`, and the Go module proxy is case-sensitive, so the capitalised
`Roasbeef/git-cow` address that GitHub accepts is refused by `go install`; the script uses the declared
path.

**What it costs.** The owner can now change what the host runs for a project, so the command is a
credential in the sense that matters: a wrong `setup` runs with the network on. That is why the daemon
accepts the change only from the owner, why a proposal is never text from a file, and why `publish` needs
its URL named. A changed `setup` or `check` holds new workers until its template builds, which can be as
long as a dependency download. Two clients that write in the same moment get one `conflict` and a second
read. The ledger gains a line per change, kept for good. A release is about 2.9 MB larger and its build
needs the network for one more module, which it already needed for two. The probe copy of a template
costs one git-cow copy once per build, which copies the bytes where the file system cannot clone.
`token_ceiling` and the sources still need the file and a restart.

## Addendum: creating a project from the web view (2026-11-24)

**Affects**: the home page's project capability (`web_view/home.Projects`, `client/daemon/ui_projects.Feed`) by two functions, and the owner's home by one page. No new HTTP route, no new WebSocket route, no content security policy change, no new control command and no change to `projects.create`, `projects.propose` or `projects.set_settings`.

**The problem.** A project could be made only from a terminal (`loom project init`). The web view lists projects and their tickets, and an owner with none saw no Projects section at all, so there was no way to begin from the page.

**What was considered.** A new `projects.propose` form that takes a folder instead of a project: rejected, because the control command and the page would then read two shapes for one fact, and no other client needs it. The page calling `projects.create` and then the settings commands as three round trips: rejected, because the page would hold a half-made project between them, and the daemon already does the same two writes in one place for `loom project init`. Offering a free-text path alone: rejected in favour of the folders the new-session composer already offers, with the composer's typed field kept for another folder.

**The decision.**

- `Projects.propose(folder)` answers `projects.Proposed(body)`, the `projects.propose` reply, or `ProposalRefused(reason)`. `Projects.create(folder, check, setup)` answers `Made(project, settled)`, `NotMade(reason)` or `MakeFailed(words)`. They are the feed's `propose` and `create`, in `ui_projects`.
- The folder is judged by `ui_socket.project_folder` before either runs, as a new session's folder is: the owner check, then a workspace the owner holds a session in or remembers (judged again by `new_folder.check` when only remembered), and otherwise the text as a typed path (`new_folder.check`: inside the owner's home, not the home itself, not hidden, not the daemon's state folder). A folder that fails answers with the same `creations.Reason` and the same fixed words a new session gets, and nothing is read from it. The proposal reads at most twelve named files and runs nothing, as `projects.propose` does.
- `create` calls the control's `create` (a folder that already has a project keeps it) and then writes the confirmed `check` and `setup` through `project_overrides.parse` and `project_host.change_settings` at the revision read just before, by `owner`. A blank command stores nothing for its key. The two writes are separate, as they are for `loom project init`: a project that was made while its settings were refused answers `Made(_, SettingsRefused(words))`, the page says so, and nothing is undone.
- The page is a pane of the centre (`web_view/project_create`, `view/project_create`) reached from a "New project" button in the Projects section, which a page that holds the capability at the owner's ceiling now draws even with no project. Nothing is created before Create is pressed, and the page draws the daemon's proposals and reasons as text nodes. The two command boxes start as the proposal and are the owner's own text after an edit.
- The folder choice is one function of the page, `home.project_folder_choices`, which today is `composer.folders_offered` less the folders that already hold a project, so the searchable picker of the new-session form can replace it.

**Authority.** Only the owner's operating page holds the capability (`ui_socket.home_projects_capability`), the button and every form of the page sit beneath `home.table_path`, where the home's socket already admits a click (to every home) and a submit (to the owner's only). A member's or observer's page holds no capability, so it draws no section and the component ignores the messages. Each of the two functions repeats the owner check and the folder judgement in the daemon. The browser supplies three strings: a folder, a check and a setup. Each form accepts exactly its fields and no other.

**What it costs.** An owner with no project sees a Projects section where the page drew none. A project can exist without the settings the owner confirmed. A proposal is read from the folder when the owner chooses it, which is a bounded read of a dozen files.

## Addendum: the project page, the router's decisions and project sessions in the inbox (2026-11-24)

**Affects**: `projects.board` by one field; the home's project capability (`web_view/home.Projects`, `client/daemon/ui_projects.Feed`) by three functions; `web_view/sessions.Entry` by one field; the owner's home by one page and one inbox rule. No new HTTP route, WebSocket route or control command.

**The problem.** The web view showed a project as a section of ticket buttons. A person could not see what the router had decided, change a project's settings or post a request from the page, and a router or worker that waited on an approval or asked a question was hidden with the rest of the project's sessions, so nothing reached the owner.

**What was considered.** A new `projects.decisions` command for the router's recent decisions: rejected, because the board carries the sibling reads from the same engine state, and a second command is a second poll. A second feed read for project sessions' attention: rejected for a `standing` that the session list already carries (`docs/client-protocol.md`, the `standing` member).

**The decision.**

- `projects.board` carries `router` (`{phase, queued, offered}`) on every page. The page draws the `decisions` the addendum "the board's decisions and the Jev verdict" defines (who decided, and for Jev the model and share), worded by `session_view/project_board.decision_words`; an earlier draft of this addendum defined a different row, and that shape is dropped.
- `Projects` gains `settings`, `set_settings` and `post`, each behind the owner check and answering as the control commands do: `SettingsRead`, `SettingsWrite` (a stale revision is `conflict`; turning publishing on without its URL is the daemon's sentence) and `Posted`/`Reposted`/`NotPosted`. The page is `web_view/project_page` and `view/project_page`: the router's state and decisions, a request composer, the tickets by stage with each one's worker, "Showing N of M tickets" when the board holds more than its first page, and the settings with a form that sends only the keys whose text changed.
- `sessions.Entry` gains `standing` (`Ordinary`, `ProjectRouter(project)`, `ProjectWorker(project, ticket)`), read from the catalogue by `ui_socket.home_entries`. The lists of conversations still leave project sessions out (`held_entries`, the sidebar, the groups). The home keeps them apart (`Model.machinery`), reads their activity and feed, and lists one as an inbox thread only while its activity reports an approval pending, or its feed holds an ask or a stuck strand. It is named "Worker for <ticket title>" or "Router of <workspace>".

**Authority.** The three functions repeat the owner check in the daemon before any actor is asked, and the page holds the capability only as the owner's operating page. The browser supplies a request's text and four settings strings, through forms that accept exactly those fields; the daemon judges every value by the file's rules. A settings write sends the revision the page read and names the publish URL the daemon showed.

**What it costs.** Every board read carries a few hundred bytes more. The home reads the activity and feed of project sessions as well as ordinary ones, within the same bounds, so a project with many workers can push a session out of the activity limit. A project session that is idle, working or settled still adds nothing to the inbox.

## Addendum: Jev decisions in the ledger (2026-11-24)

**Status**: PROPOSED, built in the second slice of [the routing design](../docs/design-notes/project-jev-routing.md). **Affects**: the ledger events `Routed` and `RoutedIgnore` by one optional field each, a new event `AgentChosen`, the stored trigger record in the snapshot document, and the engine's router pin by a second form. No change to a worker's tools, the jail, the session wire or a Part 1 interface. The transport, the configuration keys, the `host` line `jev_fallback` and the board's decision entry belong to later slices and are not changed here.

**The problem.** When Jev decides where a trigger goes, the decision has to be recorded where the model router's decisions are, with the probabilities Jev gave, so a page can show them and a later sweep of the thresholds does not need the request again. The agent chosen for new work decides which models a worker uses, so it has to survive a restart, and it must not be dropped by a build that does not know it.

**What was considered.** A new event that carries the judgement and is committed beside the routing was rejected: two writes are not atomic, and a crash between them leaves a judged trigger that is still offered. A field on `Routing` was rejected: `RoutedIgnore` has none, and the field would travel on the ticket for good. Carrying the agent in the same optional field as the judgement was rejected for the reason the note gives: an older build ignores an unknown field of a known event, so it would start the ticket on the wrong agent, where a new tag makes it refuse the ledger.

**The decision.**

- `Routed(routing, judgement)` and `RoutedIgnore(trigger, judgement)` carry `Option(Judgement)`, `None` for the model router. The codec omits the key when it is `None`, so those events encode as they always have, and an older build that reads one with the key drops it, which loses display data only.
- `Judgement` holds the model Jev reported, the request-shape version, the three Noul values, the largest probabilities of the three Choices keyed by ticket id, decline word or agent label, the ids of the tickets offered, the attach bar in force and the token counts. Probabilities are integer basis points from 0 to 10000, and a value outside the range or a negative count fails the decode.
- The engine keeps the judgement on the stored trigger when the event settles a trigger that was offered. A routing repeated for a settled trigger changes nothing, as before, so the first judgement stays.
- `AgentChosen(trigger, agent)` records the catalogue entry's name for an offered trigger and is committed before the routing. The engine keeps it on the stored trigger, and a ticket's agent is its origin trigger's (`state.agent_of`). It is refused for an unknown trigger and for one that is settled or still awaiting its offer. A routing that settles an offered trigger with no judgement, the model router's, clears the agent an earlier Jev pass chose, so the model router never inherits it. A new tag is refused by a build that does not know it.
- The snapshot's stored trigger gains `judgement` and `agent`, written only when present, so a snapshot of model-router decisions is unchanged. A build that predates the agent would drop it from a snapshot without a sound, so the snapshot document is written as version 2 when any stored trigger carries an agent, and a build that reads only version 1 refuses it. Otherwise the document stays version 1. A decoded judgement is held to the rule a live response is: a model name `jev.valid_model` refuses fails the decode.
- The pin of a verdict has a Jev form (`jev.pin_of`) that uses the existing fields: the request-shape version, the attach bar and the router's prompt revision, then the resolved Jev model and the router's model key. No type changes, and a change to either decider makes a verdict stale.

**What it costs.** A ledger that holds an `AgentChosen` line cannot be read by an older build, which is the point, and a build that predates the optional field reads the events and drops the judgement. A stored trigger carries up to a few hundred bytes more when Jev decided it. The judgement is not read by any rule: it is data for the board and for evaluation.

## Addendum: the Jev pass in the daemon (2026-11-24)

**Status**: PROPOSED, built in the third slice of [the routing design](../docs/design-notes/project-jev-routing.md). **Affects**: one new host record in the project ledger (`jev_fallback`), the `[jev]` table and three keys of `[project]` in `loom.toml`, and the project actor's handling of an offer row. No change to a worker's tools, the jail, the session wire or a Part 1 interface. The `projects.board` decision entry and the `projects.verdict` candidate are not changed here.

**The problem.** The ledger can already hold a Jev decision, and nothing produces one. The daemon has to send the request, bound the exchange, commit what comes back through the engine, and leave the rest to the model router, without letting a slow or absent service delay a candidate the router could decide or end the router's turn early.

**What was considered.** Running the pass on the actor's own turn was rejected: a pass is up to twenty requests, and the actor serves a person's composer, a worker's report and the tick. Giving the pass its own queue row was rejected because the offer row already says which candidates are due and survives a restart. Retrying a failed request was rejected because the router is the fallback and can decide the candidate now. A key held in the file was rejected: the key is read from the daemon's environment once, and the service's address is fixed in code.

**The decision.**

- `[project] router = "model" | "jev"`, default `"model"`, is daemon-wide. With `"model"` the offer row behaves exactly as before.
- With `"jev"`, the offer row's first run builds a request for each candidate on its first offer, sends them one at a time in a weft task, and defers. The task returns every candidate's outcome in one message. The actor commits each decision in the order offered, writing `AgentChosen` before the `Routed` that opens the ticket, then makes the row due, and the second run hands the router the candidates the engine still holds as offered. A batch Jev settled whole ends the router's turn.
- While the pass runs, the router's turn clock is set to no clock (`offered_at_ms` 0), and the row stays due, so a restart reruns the pass and a repeated decision is a no-op in the engine. The pass has one bound of 45 s and sends nothing that could not finish inside it. The first request that fails to answer ends the pass: the rest are not asked and go to the router with no fallback record, since Jev was not tried for them.
- A trigger Jev leaves offered gets a host record `{"host":"jev_fallback","trigger":..,"why":..}`, with `why` one of `low_clarity`, `low_probability`, `wants_answer`, `unseen_tickets`, `unavailable`, `invalid`, `no_key` or `refused`. `refused` is a decision the engine did not take, or whose write the ledger refused; an agent already committed for it stays on the trigger and is cleared when the router settles the trigger.
- Under `"jev"` the router's pin is announced in the Jev form at start with the configured model name, so a change of the router's model demotes at boot as it does in `"model"` mode. The first accepted response announces it again, with the model it reported, before the decisions it produced, when the two differ.
- `[jev]` has `api_key_env` (default `JEV_API_KEY`), `model` (default `jev-latest`) and `timeout_ms` (500 to 30000, default 3000). `[project]` gains `router`, `jev_min_probability` (51 to 100, default 80) and `[[project.agent]]`, whose entries name a profile or a model the file defines. A ticket's worker starts with the profile or model of the agent chosen for its origin trigger.

**What it costs.** A ledger that holds a `jev_fallback` line cannot be read by an older build, as one that holds `AgentChosen` cannot. With `router = "jev"` the text of a message and the `use_for` of each agent leave the machine for the service, which is why the default is `"model"`. A daemon with `"jev"` and no key records `no_key` for each candidate it would have asked about, and nothing else changes. A restart between the pass and the end of its row asks the candidates again, so a trigger can carry more than one `jev_fallback` line.

## Addendum: the board's decisions and the Jev verdict (2026-11-24)

**Status**: PROPOSED, built in the fourth slice of [the routing design](../docs/design-notes/project-jev-routing.md). **Affects**: the `projects.board` reply by one additive field and the `projects.verdict` command by one optional field. No change to a ledger event, a host record, a worker's tools, the jail or a Part 1 interface.

**The problem.** A Jev decision is in the ledger with its probabilities, and the owner has nowhere to read it, nor a way to measure Jev against the labels before the default moves.

**What was considered.** Extending `Judgement` with the report was rejected: it is recorded once per decision and the report is of a run. Calling Jev for the replay lane was rejected: a replay serves the router's recorded answers and Jev has none, so a Jev verdict is live only. Gating on Jev's own agreement was rejected: Jev abstains by design, and what the project would run is Jev where it settles a trigger and the router elsewhere, so that composed decider is what `judge.judge` gates. Sweeping every bar was rejected: only the attach bar is configured, and the others belong to the request-shape version.

**The decision.**

- `projects.board`, on page zero, carries `decisions`: the newest 20 triggers a router or Jev routed, each `{trigger, decision, at_ms, decider}`. A trigger with a judgement is `decider: "jev"` and adds `model`, `probability` (basis points that decided it, or `null`), `reason` and `agent`. Any other is `decider: "model"` and adds `fallback`, the reason of the newest `jev_fallback` record for it, or `null`. An older client ignores the field. An entry carries no trigger text.
- `projects.verdict` takes an optional `router`, `model` or `jev`, which is the daemon's `[project] router` when absent. `jev` is live only and is refused on the replay lane in words.
- A Jev run asks Jev for each trial under one of three rotations of the ticket order, built from the state as it stood when the run began, and hands the trial to the router's decider when Jev abstains or fails. The run's report adds how the trials ended, coverage and agreement with the labels at each attach bar from 55 to 100 percent, computed from the recorded answers and so costing no request, and agreement with what the router recorded for each trigger, with up to 20 disagreements. It carries no trigger text. The service-health bar counts only `unavailable` and `invalid`.
- The run announces the Jev form of the router pin with the model the service reported, before the finding is recorded, so the verdict is recorded under the pin that names that model. A run whose pin moved for another reason is refused, as a live run always was.
- A verdict is recorded only under the pin of the decider it measured. On a daemon that routes with the model, a Jev run is reported and records nothing (outcome `measured`), so it cannot unlock `auto` for a router it did not measure, and a run in which Jev never answered is reported and not recorded. On a daemon that routes with Jev, a live verdict of the model router is refused. The replay lane measures the gate and is unaffected.

**What it costs.** A Jev verdict spends up to one request per trial plus the router's own trials for what Jev leaves. The agreement with the router's record reads the tickets that exist at run time, so a trigger that arrived earlier is judged against a list it did not see. The agent Jev chooses is not measured, since the labels cannot judge it.

## Addendum: the GitHub source and its rules from the project page (2026-11-28)

**Status**: PROPOSED, built for issue #1168. **Affects**: the keys `projects.settings` and `projects.set_settings` carry, by three, and the `projects.settings` reply by one additive field. No new command, no change to a ledger event or to any Part 1 interface.

**The problem.** The GitHub source and its rules exist only as `[[project.source]]` and `[[project.rule]]` tables in `loom.toml`, read once for the whole daemon, so a person cannot turn the source on for one project, name whose comments may start work, or add a rule without writing match strings and restarting. The page also had no way to set a rule's mode, label a trigger or run a verdict, although every one is a control command.

**What was considered.** A new command for each of the source, the allow list and the presets was rejected: the settings machinery already holds a per-project value in the project's ledger, survives a restart, records who changed it, and is judged by the file's own rules, and three more keys cost no wire. Presets written as `[[project.rule]]` text in the ledger were rejected for the same reason the table is bounded: a rule is match strings, and a person who has to write them has not been helped. Letting a preset match any sender was rejected after reading the rule order: the first rule whose literals occur in a text is the trigger's rule whoever sent it, and an unlisted sender whose text a rule matches is admitted as inferred work, so a preset whose literals are the words GitHub's own headings begin with (`New issue #`) would admit any stranger who typed them. A governance command for the page that bypassed the control commands was rejected: the page asks the same actor calls, so the refusal of `auto` and every other refusal are the actor's words in both clients.

**The decision.**

- Three keys join the five a project can hold. `github` is `on` or `off` and is `off` for a project whose file has no source. `github_allow` is the logins whose comments may start or steer work, judged as the file judges `allow` (letters, digits, `-`, `_`, `.`, `[bot]`; at most 64, none twice), and is the file's list when the key is not held. `presets` is the words of the rule presets that are on. A key is released as the others are: with no words, it returns to the file. Held values are `SettingChanged` records, so replay, the revision and `who and when` are as for `check`, and a ledger line this build cannot read is skipped as before.
- Presets are `failed-checks`, `issues-i-open` and `allowed-comments` (`client/project_presets`). A preset is a rule of that name with its literals and its classes of sender fixed in code, and it starts in `observe` through the path every configured rule takes, so a person's later mode survives a restart and a rule turned off and on again keeps it. `Rule` gains `senders`, the classes of sender the rule applies to. A rule from `loom.toml` has none and applies to every sender, as documented. `issues-i-open` and `allowed-comments` apply to `Person` and `failed-checks` to `CiFailure`, so a stranger's text is never admitted by a preset. A preset whose name a file rule already has is not added.
- The effective sources are the file's with the source switched and its allow list replaced as the project says, and the presets' rules after the file's own (`project_overrides.sources_in_force`). A project whose file has no source and which turns one on has no bots, no account and the default interval. A source stays read only through the project's pinned push URL.
- An allow list nobody wrote is the login the credentials belong to. The poller resolves it, and it is what a source turned on from the page gets, so turning the source on never opens it wider.
- The `projects.settings` reply carries `presets`, `[{id, title, says}]`, the catalogue a page draws, so the page and the daemon cannot disagree about what a preset admits. A daemon that predates it sends none.
- The page's rules controls ask four things, each the control command of the same name: set a rule's mode (`projects.set_mode`), read the triggers that want a label (`projects.labels`), label one (`projects.label`) and run a live verdict (`projects.verdict`, the live lane, on the model that routes the project). The page sends a verdict only after a first press that states the number of model calls, three for each labelled trigger. What `observe` would have done is the board's `would_have_done` list, and each row can be labelled. A row's words and address are text nodes, never a link.
- Polling is conditional (the poller's module doc): the three conversation streams and the check-run reads send the `ETag` of their last page as `If-None-Match`, and a 304 changes nothing. The `ETag` is stored as a cursor named `etag:<stream>` beside its stream's cursor, in the same batch and after the pass's triggers were taken.

**What it costs.** The keys of `loom project settings` grow by three. A project cannot yet hold a source's `bots`, `account` or `interval_s`: those stay in the file, and a source made from the page has none. With `account` unset and the credentials the owner's own, the default allow list is the account that the poller drops as the agent's own, so it admits no one until a person names a login. An `ETag` that the ledger's 64-byte cursor value cannot hold is not stored and the stream is read in full.

## Addendum: a decision names its ticket (2026-11-28)

**Status**: PROPOSED, built with the project page's two-pane rebuild. **Affects**: one additive member of each entry of the `decisions` list in the `projects.board` reply. No new command, no change to a ledger event or to any Part 1 interface.

**The problem.** The project page draws what the router decided, and a decision that opened a ticket could say only that it had, because an entry carried the trigger's id and the decision's word and no ticket. A person reading the activity could not tell which ticket a decision had opened without matching ages.

**What was considered.** Matching a decision to a ticket in the client, by the trigger's time or by the ticket's mandate, was rejected: it guesses, and a ticket opened from a trigger that arrived long before has no reliable time to match. Sending the ticket's title was rejected: the title is a ticket's own field, the page already holds the board's tickets, and a second copy would disagree with it when a title changed.

**The decision.** An entry of `decisions` carries `ticket`, the id of the ticket the decision opened, joined or resumed (the fate's `Accepted`, `Attached` or `Resumed`), and null for any other decision. The id is the ticket's own, so the page looks the title up in the board it holds and draws that, as a text node. A daemon that predates the member sends none, and a client that does not read it ignores it. The reason of a Jev decline, already sent as `reason`, is drawn beside it.

**What it costs.** The `ticket` member can name a ticket that is not among the first page of the board, which the page says in words. Nothing is stored that was not stored.

## Addendum: Jev is the daemon's, and it is counted (2026-11-28)

**Status**: PROPOSED, built with the first four items of the groundwork in [jev-usage.md](../docs/design-notes/jev-usage.md). **Affects**: the `projects.board` reply by one additive field, and where the daemon reads `[jev]`. No change to the file format, a ledger event, a host record, a worker's tools, the jail or a Part 1 interface.

**The problem.** The Jev client belonged to project mode: its failure type was routing's, `[jev]` was read under the project settings, the key came only from the environment, and nothing counted what Jev cost or how often it failed.

**The decision.**

- `[jev]` is unchanged on disk and is read as a daemon table, not as part of `[project]`. `client/jev` has its own failure type (`NoKey`, `Unavailable`, `Invalid`), and routing converts it to the ledger's `Why` words, which are unchanged.
- The key named by `api_key_env` is resolved once, through the `[secrets]` entry of that name and then the environment, and only when a feature uses Jev: at startup when `[project] router = "jev"`, and otherwise at the first use (`projects.verdict` with router `jev`). With no feature using Jev, startup runs no `[secrets]` command for the key and sends nothing. A command that fails, prints nothing or prints only whitespace is a warned failed secret and the environment answers, as for a session. The log says once where the key came from and never its value. A `[secrets]` table that does not parse is a warned line and no entry: main before this addendum did not refuse to start on it either, since only a session open (`serve.gleam`) and an executor's plane (`executor_plane.gleam`) read the table, so a malformed table cannot stop a daemon that does not use Jev.
- The daemon does not read the model list. Every answer names the model that gave it, and the router pin follows that. An alias with an `auto` rule is still warned about at startup.
- `projects.board`, on page zero, carries `jev`: `{requests, answered, unreachable, malformed, without_key, elapsed_ms, input_tokens, output_tokens, fallbacks}`, where `fallbacks` is an object of counts keyed by the ledger's reason word. It counts the daemon's use since it started, is held in memory and is `null` when the daemon's client is not metered, and also when the meter does not answer or is gone, which a board read learns at once and does not wait out. An older client ignores the field, and a newer client reading an older daemon finds none.

**What it costs.** The counts are lost at a restart, and `token_ceiling` still does not count Jev's tokens. The one daemon-wide count appears on every project's board, and includes every feature until a `by_feature` field exists. A first use that has to run a `[secrets]` command waits for it, up to ten seconds, in the task that asked and never in the project actor.

## Addendum: the router reads its own prompt and no coding instructions (2026-12-24)

**Status**: PROPOSED. **Affects**: the router's prompt pack and what its system prompt carries. No command, ledger event, tool or Part 1 interface changes.

**The problem.** The router read the coding agent's whole prompt with one section replaced, and after it the operator's and the repository's instruction files. It holds `route`, `project_read` and `reply`, so what those say about editing files, the sandbox and compaction could not apply. On a set of 52 invented messages that the wording had not been tuned on, each put to it three times, it decided 102 of 156 as labelled with Kimi K3.1 Pro and 115 with DeepSeek V4.1 Flash. The two common misses were a second ticket for a follow-up, and a question about an unclear message followed by a decline, which settles it.

**What was considered.** Dropping only the files and dropping only the sections were measured on the first set and changed the cost far more than the decisions. A GEPA search over the wording was put off, because the hand-written version leaves too few misses on these sets to search against.

**The decision.** The router's pack keeps the default's section layout with `environment` and `sandbox` empty, short `identity`, `tool_discipline` and `conduct` sections, and a `delegation` section that gives the routing decisions as rules in the order they apply. A router's prompt carries the project's instructions and the approved rules, and leaves out the operator's own file and the workspace's. A worker and a member read what they did. An unrouted message is offered again as soon as the router's run ends, so the text also says to ask about a message once. On the held-out set the pack decides 148 of 156 with either model. On the first set, which the old pack already handled, it decides 145 with Kimi against 149 before, and 149 with DeepSeek against 150. The runs are in [router-prompts-once-held-out-2026-12-25.md](../docs/review/router-prompts-once-held-out-2026-12-25.md) and [router-prompts-once-2026-12-25.md](../docs/review/router-prompts-once-2026-12-25.md), the comparison that chose the pack is in [router-prompts-2026-12-24.md](../docs/review/router-prompts-2026-12-24.md) and its held-out companion, and `eval/router_cli` repeats them. A trial offers a message once, so no run tests the sentence about asking once.

**What it costs.** A repository file that says how messages should be routed no longer reaches the router; the project's `routing_note` and instructions are the place for that. A router's prompt is pinned when its session is made, so an existing project's router keeps the old one. The pack is part of a verdict's pin, so a rule in `auto` returns to `observe` until its verdict is run again. The live lane described above now sees the same absence of files as the router it measures.

## Addendum: how the router writes to people (2026-12-25)

**Status**: PROPOSED. **Affects**: the `conduct` section of the router's pack. No command, ledger event, tool or Part 1 interface changes.

**The problem.** The router's section on conduct was four sentences and said nothing about its reader. With DeepSeek V4.1 Flash nearly every reply named ticket ids or internal words, and most said more than they had to.

**What was considered.** A GEPA search over `conduct` and `delegation`, scored on the decision and then on five yes or no statements about the reply. Its best candidate changed both sections, and got 112 of 120 right on DeepSeek against 116 for the pack in use, so it was not taken whole. A hand-written `conduct` got 109 against 115 on a later set.

**The decision.** The routing rules stay as they were and `conduct` is the one the search found. The rule set before its first comparison asked for a gain on both DeepSeek and Kimi K3.1 Pro, and it failed on Kimi: 106 of 120 right against 110, a difference that the runs can't tell from chance. On DeepSeek it got 117 against 115. A second rule, for DeepSeek alone, was then set and tested on 40 messages that had no part in it. There it got 116 against 114, and the share of the statements that its replies met rose from 53.7 to 81.5 percent. The runs are in [router-search-2026-12-25](../docs/review/router-search-2026-12-25/report.md).

**What it costs.** The new text gets a small fact about the board wrong more often: the judge marked 18 of 54 replies for it against 8. A hand reading found 5 clear slips against 1, and none changed where a message went. The judge was the same model as the router. As before, only new projects get the new text, and a rule in `auto` returns to `observe` until its verdict is run again.

## Addendum: the router reads the code (2026-12-27)

[142](142-router-reads-the-code.md) reverses two rulings above. The router now
holds `fs_read`, `grep` and read-only helpers beside its own three tools, and a
reply to a GitHub thread waits for the owner instead of posting while
`project.publish` is on. The gate, the Mandate and the workers' tools are as
ruled here.
