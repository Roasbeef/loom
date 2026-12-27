# protocol-change/146: the router is told when work comes to rest, and writes to the owner

**Status**: PROPOSED 2026-12-27.
**Affects**: the router's tools by one, `say`, and its prompt pack; the project
ledger by three events, `router_hears`, `router_told` and `router_said`, one
host record, `told`, and version 4 of the snapshot. A build that predates them
refuses the ledger. `projects.conversation` gains the entry kind `message`, the
board's `router` gains `asking`, and an open question counts in a project's
`needing`. No Part 1 interface changes.
**Raised by**: the owner's request that the router be as capable as a Claude
project's coordinator.
**Builds on**: [139](139-project-conversation.md),
[144](144-router-reads-tickets.md), [145](145-router-acts-on-tickets.md).

## Problem

The router runs only when a message comes in. A worker that stops with a
question, fails or finishes changes the board, and the router sees none of it
until somebody writes. So it can't pass one ticket's finding to another, answer
what the owner's words already settle, or sum up three tickets that were one
request.

It also has no way to speak first. `reply` answers a message, and an owner whose
post was settled an hour ago can only be told something by a card.

## What was considered

### Waking the router for every event (rejected)

A worker's commits, checks and publishes are many small events, and most need
nobody. Each would cost a turn of a model that then does nothing. What a person
is called for is a change of where the ticket stands, so the same change wakes
the router.

### Putting the news in the queue as a trigger (rejected)

A trigger is a candidate. It is gated, routed, settled and offered again when
undecided. News is none of these, and a rule for "a trigger that is not one"
would be in every step of that path.

### Sending the router's summary to the owner's devices (left for later)

A question already raises the project's count of things that need the owner,
which every client shows. What else should reach a phone is the owner's setting
and belongs with the other settings.

## Decision

**A wake.** When a ticket comes to rest, or a resting ticket's worker asks
something new, its id is kept in the project's state. What a person did, and what
the router itself did, is not news. When the router is idle and no message waits,
the host sends one message that names every kept ticket, at most twenty, with its
stage, its latest check and the worker's question. The words are made when it is
delivered. Its source is `project`, which nothing outside the daemon can carry.
The router's turn is then open as for an offer, so the owner's next post waits
for the run to end.

The limits are the engine's, so a replay finds the same ones:

- a minute between two wakes, and twenty in an hour;
- six for one ticket until a person speaks to it, so a router and a worker that
  answer each other stop;
- none while the project is over its token ceiling;
- none for a ticket whose check, head read or publish is still running, because
  it is about to stand somewhere else.

A wake is sent at most once. After a crash the board still says what the tickets
came to, and the next change wakes the router again.

**`say`.** The router writes to the owner with a `text` of at most 2,000
characters, a `purpose` and an optional `ticket`. An `update` is read when the
owner looks. A `question` may suggest up to four `options`, stands on the board as
`router.asking`, and adds one to `needing` until the owner's next post, which is
its answer. A new question takes the last one's place. Twelve messages an hour is
the most.

A suggested answer is only text. Choosing one writes a post like any other, so
the authority of what follows is that of the owner's post and never that of the
question.

## What it costs

- **Turns nobody asked for.** Each wake is a turn of the router's model. The
  limits above bound it at twenty an hour, and it counts against the project's
  tokens.
- **A stranger can have the router ask something.** The router has read what
  strangers wrote, so a question can be one a stranger wanted asked. The clients
  draw it as untrusted text under the router's name, and an answer gives nothing
  that the owner's words do not. An owner who picks "Yes" without reading has said
  yes, which is why the option's own words are what is posted.
- **An older client shows less.** It leaves out an entry of a kind it doesn't
  know, so it shows the raised count without the question.
- **The pack changes.** `loom-router-27` says what to do with a wake. It is
  unmeasured, and a rule in `auto` returns to `observe` until its verdict is run
  again.
