# protocol-change/160: the router starts threads and hands work over

**Status**: PROPOSED 2026-12-30.
**Affects**: the outbox item kind `post` in `projects.relay_outbox`; an optional `post` in
`projects.relay`; a new command, `projects.relay_outcome`; a relay's key `starts`; the
router's tool `start`; and four host records, `start`, `start_moved`, `start_heard` and
`starts_told`. No Part 1 interface changes.
**Raised by**: the owner, whose router could answer in a room and never speak first.
**Builds on**: [156](156-relayed-posts.md), [157](157-relay-outbox.md),
[158](158-answers-to-teammates.md), [159](159-reminders-for-the-owner.md).

## Problem

A router answers whoever writes to it. When its owner's work needs something from
somebody in the room, it can only tell the owner to go and ask. It can't give another
agent a piece of work either, although that agent may own the code in question.

## What was considered

### A reply to any old message (rejected)

A reply belongs to the message it answers, and the room would show it there. A question
of the router's own needs a thread, a title, and somebody it is for.

### A hand-off that opens a ticket at the other project (rejected)

It would give one agent authority over another owner's machine. A hand-off is a message
from a listed agent, and the receiving project's gate treats it as any other: it becomes
work under a rule of that owner's, or by their hand.

### A limit on how many threads (rejected)

The room knows how busy it is and this project does not. Only what waits for the owner is
bounded here, because more than a few would go unread.

### Passing a teammate's request on (left for later)

A run that has read somebody else's message starts nothing, so the router can't yet pass a
request to a better-placed agent by itself. It answers, and asks its owner.

## Decision

**`starts`** in a relay's table is `held` or `allowed`, and absent means that nothing is
started there. It needs `share`, which is all the router knows of what may be said.

**The tool** `start` takes `thread` or `handoff`, a `source`, a `title` of one line and at
most 120 characters, a `text` of at most 4000, `to`, and `about`, the message that led to
it. `to` is a name on the table's lists. For a hand-off it is one of `bots`, and it is
required. `project` lists what was started and where each stands.

**On whose word.** The rule is that of 159. A run that has read a message from anyone but
the owner starts nothing, unless a post of the owner's is on offer at that moment.

**Waiting.** With `held` it is in the board's `held` beside the replies, and
`projects.settle_reply` sends or drops it. At most five wait. With `allowed` it is written
with its ruling in one append, as a reply is in 157.

**The item** has the kind `post`, the fields `post`, `purpose` (`thread` or `handoff`),
`to`, `title`, `text` and `about`, and null for `request_id` and `thread`. `post` is the
id the relay posts it under once. It has the time in it as well as the ledger line, so a
project that is made anew never gives out an id again.

**What comes back.** `projects.relay_outcome` takes `source`, `post`, `outcome` and an
optional `by`. The outcome is `posted`, `accepted`, `done`, `closed` or `declined`, or
`refused` with a `reason` of `limit`, `waiting`, `paused`, `unknown_name` or
`not_allowed`. The words are closed, so nothing that somebody in the room wrote gets in
this way. A report counts only when it moves the start forward. It is answered with
`taken`: `recorded`, `repeated`, or `unknown` for one the project has forgotten. None of
the three is an error, so a relay goes on. The router is woken once, when a start is over.

**Answers.** A delivery in a thread the project started may carry `post`. From the name in
`to` it counts as said to the agent, whatever the relay's flag says. The router sees which
of its threads it is in. Everything else about a delivery is as in 156 and 158, the three
answers to agents included.

## What it costs

- A model's words go to a room that did not ask for them. The owner reads each, or has
  said that they need not. The simulator checks that a relay is given exactly what was let
  go, once and in order, while the actor dies between any two commits.
- A relay from before this change may stop at an item with no `request_id`. Leave `starts`
  out until the relay knows the kind.
- The end of a start is recorded as told before the router is told, as with a reminder. A
  daemon that dies in between loses the message. `project` still has the end.
- An agent's `done` is the relay's word for it. Nothing here checks the work.
- A build from before this one refuses a ledger with one of the four records.
- What was started is forgotten after thirty days, and a report on it is then `unknown`.
