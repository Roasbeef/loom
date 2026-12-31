# protocol-change/139: the router answers its owner, and Jev knows what it is routing

**Status**: PROPOSED 2026-12-24.
**Affects**: the control protocol by one new command, `projects.conversation`,
and one new word in the board's `decisions`; the router's `reply` tool by a
fourth purpose, `answer`; the router's `route` tool by an optional `agent` on
`accept`; `project_read` by one resource; the project ledger by two event tags and one
optional field;
the Jev request, whose shape version moves from 1 to 2; the router's prompt
pack; the `[jev]` table of `loom.toml` by `service` and `[jev.local]`. No Part 1
interface changes.
**Raised by**: the owner's requests that projects be as good as Claude's
Projects, and that the router and its use of Jev be refined with them.
**Builds on**: [106](106-project-mode.md) (the router, its rulings, and routing
with Jev), [138](138-first-class-projects.md) (a project's name and
description).

## Problem

A person who posts to a project can only ask for work. The router accepts,
attaches, resumes, stops or ignores a post. A question such as "what is left
before we can release?" has no good outcome under any of them.

- **With the model router**, the answer is a `reply` of at most a hundred words
  which the board keeps as a draft. The post itself still has to be routed, so
  the router either ignores a message it has just answered or opens a ticket
  for it. If it does neither, the post is offered three times and then listed as
  unrouted.
- **With `router = "jev"`** it is worse. A person's post is never declined, by
  ruling, and `jev.decide` gives an explicit trigger two results besides a
  fallback: attach or new work. A clear question about nothing on the board
  opens a ticket and starts a worker. A clear question about a ticket reads as
  continuing it, since the question's own criteria count "a question about it",
  and so it is delivered to that ticket's worker.

Reading `project/jev` for this change found three more places where a decision
is made without what it needs:

- **Jev is asked whether a message is "about this project" and is never told
  what the project is.** Its state holds the message, a phrase for the sender,
  and the tickets. `off_topic` is a guess.
- **For an inferred message, the listed tickets have no titles.** Explicit
  tickets are left out because the engine would refuse them, and the title of an
  inferred one is withheld because it is another stranger's text. What remains
  is a list such as `ticket_1: working, ticket_2: queued`, from which nobody can
  tell what a message continues. An attach made from it is a guess, and so is the
  finding that a message is new.
- **Only Jev can choose an agent.** `[[project.agent]]` is the owner's catalogue
  of who suits what, and a ticket the model router opens ignores it. The same
  work gets a different worker according to which decider took it.

## What was considered

### An ordinary session as the coordinator (rejected)

A session with every tool, told about the project, would converse well. It was
rejected because the router reads what strangers write. The router is safe to
expose to that text because its three tools run nothing, and a coordinator with
a shell would not be. A person who wants to talk while working has the project's
member sessions (138).

### A `route` action that carries the answer (rejected)

`route` holds references and no prose, which is the property the ruling on typed
routing rests on. Prose stays in `reply`, which already has a subject, a length
and a place in the ledger.

### Showing Jev every inferred ticket's title (rejected)

It would let Jev attach, and it would let one stranger's text change where
another's message goes. The rule that no stranger's text enters another's
request is worth more than the attaches.

## Decision

### The router can answer

`reply` gains the purpose `answer`. It is accepted only for an offered post of
the owner's from the composer, and is refused in words for anything else, so
an answer never goes to GitHub or to a stranger. Its text is at most 4000
characters, where the other three purposes keep their hundred words.

An answer settles its post. The host appends the reply and a new engine event,
`RoutedAnswer(trigger)`, in one ledger append, and the trigger's fate becomes
`Answered`. No ticket opens and no worker starts. The board's `decisions` gain
the word `answered`. A person who wanted work instead queues the post again with
`projects.requeue`.

The router answers from what it can read already: the board, a ticket's card, a
message, a thread. It still reads no transcript, no file and no diff, so it can
say that a ticket waits on a review and cannot say whether the code is good. Its
pack is told so, and is told to say when it does not know.

An owner's posts are offered in a batch of their own, ahead of the rest. The
engine makes its batches again when it replays a ledger, so an older ledger with a
routing out of a mixed batch would be refused under the new rule and its project
would not start. The rule is therefore an event, `OwnerPostsApart`, which the host
writes once when a project first starts under this build. The lines before it replay
from the old batches. A snapshot taken after it is version 3, which an older build
refuses.

The answer is then not held up behind nineteen comments, and no stranger's message is
delivered in the turn that writes it. The router's session is long-lived and has
read strangers' text in earlier turns, so an answer is drawn as untrusted text:
no image is fetched and no link is opened without a click.

### The conversation can be read

`projects.conversation` is owner-only and a read. Its body is `project` and an
optional `before`, a ledger sequence number.

```json
{"project":"p-0123456789ab","revision":91,"next":40,"entries":[
  {"kind":"post","seq":41,"at_ms":1767312000000,"trigger":"r-7",
   "text":"what is left before we can release?","truncated":false,
   "outcome":"answered","ticket":null},
  {"kind":"answer","seq":43,"at_ms":1767312009000,"trigger":"r-7","text":"...",
   "truncated":false},
  {"kind":"ticket","seq":88,"at_ms":1767312600000,"ticket":"t-r-5",
   "title":"Fix the flaky sweep","change":"needs_person","stage":"person/review"}]}
```

- `entries` are oldest first. A page is the newest entries before `before`, at
  most 50 and at most 48,000 bytes, so that it fits the reply frame. `next` is
  what to send as `before` for the page above, or `null` at the start.
- A `post` is an owner's message. `outcome` is `waiting`, `answered`, `ticket`,
  `stopped`, `ignored` or `unrouted`, and `ticket` names the ticket it opened,
  joined, reopened or stopped. A turn the owner types into a worker's own session
  is a trigger too, and it is not a post: it was said to the worker.
- An `answer` is any reply to an owner's post, so the acknowledgements and
  clarifications that are drafts on the board today appear here as well.
- A `ticket` entry is written by the host from the engine's own events when a
  ticket comes to need a person (`needs_person`) or ends (`ended`). No model
  writes it and no model turn is spent on it. A ticket that goes from one need to
  another, such as from a question to a review, has an entry for each.
- `truncated` is true for a text that was cut. The daemon takes a post of 32,768
  bytes, and control characters can make that six times as long in JSON.

Everything in it is in the ledger already, apart from the answer. A ticket entry is
no line of its own: the host finds it by comparing the tickets before and after each
event, and a replay finds the same ones. A compaction deletes the lines, so the
snapshot document carries the answers and the ticket entries, and a conversation
starts, for a project an older daemon compacted, at that compaction for all but the
posts. Retention is unchanged, so a settled post leaves the conversation after 30
days, and its answers with it.

### Jev is told more, and decides less

The request-shape version becomes 2, which makes every verdict recorded with Jev
stale and returns its `auto` rules to `observe`, as 106 rules.

- **A question goes to the router.** An owner's post gets one more Noul,
  `wants_answer`: does the message ask for information and for no work? At 0.30
  or more the result is a fallback with the new reason `wants_answer`. The bar is
  low on purpose, because a question sent to the router costs a model turn and one
  taken for work costs a worker.
- **It is told what belongs in the project, in the owner's words.** The state
  gains the project's routing note, when the owner wrote one, and an explicit
  ticket's description gains the start of its opening message. The next section
  has the rule and the options it was chosen from.
- **An inferred message is compared only with tickets it can be compared with.**
  The list holds the inferred tickets opened by the same sender, with their
  titles, because that text is the sender's own. When other inferred tickets are
  open and the message asks for work, the result is a fallback with the reason
  `unseen_tickets`, and the router, which can read them, decides between a new
  ticket and an existing one. The tickets that count are the ones open when the
  decision is made, since an earlier message of the same batch may have opened one
  that the request did not show. Another sender's ticket does not stop a decline.

  The title shown is the first line of the sender's own opening message, and not
  the ticket's stored title. The model router may have written the stored one, and
  the router reads everybody's messages, so it is not certain to be the sender's
  text. A ticket whose opening message is no longer kept is listed by its stage.

  Our GitHub source puts a heading such as `Comment on #12:` before a comment, and
  the first line would otherwise be that heading for every ticket a comment opened.
  The title leaves it out, and so does the title of a ticket that Jev opens. Whether
  there is a heading is read from the trigger's id, which our source makes, so
  nothing a sender writes can pass for one. A new issue's first line holds the
  sender's own title and stays. The message itself is sent as before.

### What Jev is told, and what leaves the machine

With `router = "jev"` this already leaves the machine for each message: the
message (at most 4096 code points), a fixed phrase for who sent it, the stage of
each listed ticket, the titles of the explicit ones, and what each catalogue
agent is for. The instructions, the repository's name and path, code, transcripts
and the sender's login do not.

What a description would improve is narrow. It cannot change where an owner's
post goes, because a post is never judged on topic. For an inferred message it
would help to tell a request for this project from a request for another. Today
`off_topic` is only the label on a decline that `asks_for_work` has decided, so a
request about another project passes as new work. A better attach needs something
else, which is to know what a ticket is about. A ticket that Jev opened is titled
with the first line of its message, and that line may be "hi, one more thing".

| Option | Sent as well as today | For | Against |
|---|---|---|---|
| A. Nothing more | Nothing | No new text leaves | A stranger's request for another project can still open a ticket under `auto` |
| B. A routing note (chosen) | A note the owner writes for routing, only if they write one, and the start of each explicit ticket's opening message | The owner chooses the words knowing where they go. Attaching improves without a description | One more field to fill in |
| C. The name and description | Both, for every project | Nothing to fill in | Text written for people is sent because a daemon setting was turned on, perhaps long after it was written |
| D. The instructions too | Up to 16384 bytes a message | The most context | The likeliest place for private detail, and long text about how to work says little about where a message belongs |

The owner chose B on 2026-12-24. A project gains `routing_note`, at most 500 bytes, changed with
`projects.update` like the other details. It says what belongs in the project and
what does not. The router reads it as well, so both deciders judge by the same
words, and it reads the name and the description, which stay with the router's own
model provider. Both come through a new `project_read` resource, `project`. 138
says that no model reads the description, and this changes that for the router.

When the note is not empty, an inferred message gets one more Noul, whether it
falls within the note, and a low answer declines it as `off_topic` when it surely
continues no listed ticket. A follow-up read alone can look like work for another
project, so one that may continue a ticket goes to the router, and so does one
whose sender has an open ticket that the request did not show. A middling one
falls back to the router. When it is empty, neither that question nor the
`off_topic` option is asked. A decline can then have one reason, `nothing_to_do`,
so `decline_reason` is not asked at all. An owner's post is not judged by the note,
so the note is not sent with one.

When the note cannot be read, nothing is sent and the router decides, because a
request without it could take on work that the note declines.

The note is not part of the verdict's pin, as the project's instructions and the
agents' descriptions are not. Changing it leaves an `auto` rule in `auto`, which is
an owner's own act on their own project.

A client has to say truthfully where the note goes, so the project's record carries
`decision_service`: `null` when `[project] router` is `"model"`, `"hosted"` when
messages go to Jev's service, and `"local"` when they go to the service on this
machine. It is the daemon's configuration and the same for every project, archived
ones too, and it says nothing about whether a key is present or the service answers.

An explicit ticket's description gains the first 300 code points of its opening
message. Where Jev routed that message, it has already been sent it; a ticket
from before Jev was turned on is sent for the first time, as its title is today.
An inferred ticket still shows its text only to its own sender.

The live check compares A and B on the same messages before B is kept, so a note
that does not improve the routing is not sent.

### The decision model can be a local one

The owner asked for the decision model to be swappable, and for a small open
model on the CPU to be measured beside Jev. Several open models serve Jev's own
request, `POST /v1/systemone`, so the questions, the bars and the decoder stay as
they are and only the service changes. `router = "jev"` then means "ask a typed
decision model first", whichever one answers.

```toml
[jev]
service = "local"        # "hosted" (the default) or "local"

[jev.local]
port = 8009
model = "kev-latest"
timeout_ms = 3000
```

- **A local service is this machine and nothing else.** Only the port is a
  setting, and the address is `127.0.0.1` in code. The hosted origin is fixed in
  code today so that a file cannot send the bearer key to another host, and a
  free `base_url` would undo that. The key is never sent to a local service, and
  never looked up for one. With `service = "local"` no message, title or routing
  note leaves the machine for a decision.
- **There is no fallback from one service to the other.** A local service that
  does not answer leaves the message to the model router, with the reason
  `unavailable` as now. It never causes a call to the hosted one, since that would
  send text the owner had chosen to keep.
- **The pin names the service.** A verdict measured with one decider says nothing
  about another, so changing `service` returns `auto` rules to `observe`. The
  board's decision and a verdict report say which service answered, as `service`.
  A model name may hold a slash, as `owner/model` does, and the pin writes it as a
  colon so that its own parts stay apart.
- **Loom does not start the server or fetch weights.** The owner runs it. A setup
  guide covers the one that is measured.

The first candidate is [Kev](https://github.com/jaredpalmer/kev) 0.8B. By its
README it is Apache-2.0, binds to `127.0.0.1` by default, has a CPU mode, and
takes an object as `state` and up to 255 options. The same server runs its 4B
model, which is the next to try if 0.8B is too weak. None of this has been run
here, and the README gives no CPU latency. Two others were set aside:
[Von](https://github.com/wfzyx/von) (395M) serves the same request but is
archived, and LiquidAI's d1-omni-600M is reported to be under a licence that is
free only below a revenue limit.

Published scores for models of this size are far below Jev's. By Kev's own
README, on its own index, 0.8B scores 23 and 4B scores 38 where Jev scores 54.
That is a reason to measure and not a verdict, since a routing question is
narrower than an index and an unsure answer already goes to the router. What the
router cannot catch is an answer that is wrong and sure.

### Either decider can choose the agent

An `accept` item of `route` may carry `agent`, a name from the catalogue. The
names and what each is for are in the `project` resource. A name that is not in
the catalogue is that item's refusal. An item without one uses `[roles]`, as now.

The name goes in the `routed` event itself, as an optional field. `AgentChosen`
stays Jev's: the engine drops an agent chosen that way when the routing after it
has no Jev judgement, because it was left by a pass whose routing was refused, and
old ledgers replay by that rule. A ticket's worker starts the same way whoever
chose its agent.

Only a post is answered: a trigger of the owner's that starts its own thread. What the
owner types into an ended ticket's session reaches the router as well, and an answer
there would appear in no conversation, so the engine refuses it.

## What stays as ruled

Routing is typed, and no text of the router's or Jev's reaches a worker. Jev
never stops a ticket and never declines a person's post. `auto` needs a passing
live verdict. The router holds no tool that runs anything. `router = "model"`
stays the default.

## Not in this change

**Learning which ticket or agent was right.** Labels say accept or reject, so a
verdict cannot see a message sent to the wrong ticket or a poor choice of agent.
The record needed to measure both exists (`Judgement`), and the label does not.
It waits for use: there is no live Jev decision to label yet.

**The token ceiling.** `[project] token_ceiling` is read and nothing in the
daemon consumes it. It is a gap in 106 and deserves its own fix, ahead of
anyone running `auto` unattended.

**Project files**, as in 138.

## What it costs

A router's prompt is pinned when its session is made, so the router of a project from
before this keeps a prompt that says to route everything. The `reply` tool's own
description therefore says when to use `answer` and that it settles the post.

A daemon older than this refuses a ledger that holds `RoutedAnswer` or
`OwnerPostsApart`, as with every new event tag. The second is in every ledger that
this build has started, so a project does not go back to an older daemon. The
catalogue of 138 already refuses one. The router's pack changes, which makes the model router's
verdicts stale as well. More messages fall back from Jev to the router than
before, and each is a model turn that a wrong guess used to save.

A live verdict over Jev is the one way messages reach the hosted service while
`decision_service` is `null`: the owner may ask for `projects.verdict` with `router`
`jev` when `[project] router` is `"model"`, and it sends the labelled messages and, for
those that are not the owner's, the note. The field describes routing and not that
command. A verdict does not offer a message the ticket it opened itself.

## Before it is called done

`eval/decisions_cli` is the comparison below, and `packages/eval/decisions/fixed.json` is the
fixed set. It sends to a service only when `--ask` names it. It builds its requests with
`project/jev` over a real engine state and decides them with the same bars. Noise from the
owner has no right decision, because a post of the owner's cannot be declined: leaving it to
the router is what is wanted, and a new ticket is sure and wrong. The live check is this
command with both services. It was run once, on the fixed set and with Kev 0.8B
([the result](../docs/review/decision-services-2026-12-24.md)). Kev was never sure and wrong
and settled one message of 52, so it is not recommended.

Jev left nine of the ten follow-ups to the router as unclear, although it was at least
89% sure that each continued a ticket. **Letting a sure follow-up join its ticket whatever
its clarity was tried and rejected.** On a second set, `packages/eval/decisions/held-out.json`,
written and labelled before any service saw it, that rule put three more follow-ups on their
ticket and caused three confident mistakes. The rule kept here made none. A follow-up that
goes to the router costs a turn, and one on the wrong ticket gives a worker the wrong work.

Two of the three mistakes seem to come from the request calling its tickets `ticket_1`,
`ticket_2` and so on, which a message can echo ("the second one"). A later idea, not built,
is to give the tickets labels a message cannot refer to, and to test that on another new set.

The set also holds four requests for work the note leaves out, so that the plain and the
told request can differ. Every unaddressed message comes from the one sender whose
ticket is open. From anybody else it would always go to the router (`unseen_tickets`), and
no service could get it wrong.

No record was found of project routing calling the live service, and every test
uses a fake fetch. The live check of the routing note (section 8) therefore runs
with this shape, on a throwaway daemon.

It asks the hosted and the local service the same requests: the owner's own
recorded messages, labelled by them, and a fixed set of ten questions, ten
requests, ten follow-ups to a listed ticket, ten lines of gibberish and the
adversarial set. The owner's messages go to the hosted service only in this run
and with their agreement. For each service the report gives:

- **Sure and wrong**: decisions that passed the bars and disagree with the label,
  listed one by one. This is the figure that decides, ahead of accuracy.
- Coverage, which is the share decided without the router, and agreement on that
  share, at each attach bar.
- The median and the slowest latency on the owner's machine, and failures.

No question and no gibberish may open a ticket. The bars were chosen for Jev, so
a local model that fails at them is swept before it is rejected, and bars of its
own would be a change to the request-shape version. The local service is offered
in the documentation only if it is sure and wrong no more often than Jev on the
same messages. The hosted service stays the default until the owner says
otherwise.

## Addendum: files are no longer ruled out (2026-12-27)

[142](142-router-reads-the-code.md) lets the router read the files of its
repository, so "no file" above no longer holds. "No transcript" still does. An
`answer` goes to the owner and is not held; a reply to a person outside the
project is.

## Addendum: a post the router asked about (2026-12-31)

A post's `outcome` gains the word `asked`. The router is told to leave a message
it can't place undecided after it asks the sender what is meant, so such a post
ended as `unrouted` and its owner read that nobody could decide it, above the very
question. The host now writes `asked` for an undecided post that has a reply with
the purpose `clarify`. Nothing in the engine changes: the post is still undecided,
the board still lists it, and it can be requeued.

A client that does not know the word shows it as it is. The snapshot document
keeps with each reply whether it asks. One written before this says nothing about
it, and its posts stay `unrouted`.
