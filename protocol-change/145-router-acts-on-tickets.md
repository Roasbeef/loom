# protocol-change/145: the router opens, briefs, renames and closes tickets

**Status**: PROPOSED 2026-12-27.
**Affects**: the router's tools by one, `ticket`, and its prompt pack; the
worker's prompt pack; the project ledger by four events, `router_opened`,
`router_wrote`, `router_renamed` and `router_closed`. A build that predates them
refuses the ledger. No control command and no Part 1 interface changes.
**Raised by**: the owner's report that a project "can't create new threads", and
the request that the router be as capable as a Claude project's coordinator.
**Builds on**: [106](106-project-mode.md) (Mandates, and what the router may do),
[144](144-router-reads-tickets.md).

## Problem

A post that says "fix the menu, fix the list, and look at the slow test" is one
ticket. The router can accept it once, and the worker gets all three. It can't
tell a worker what another one found, pass on what the owner has just said with
a word about what it changes, correct a title, or close a ticket whose work is
done.

106 withheld all of that on purpose: the router reads text from strangers, so it
carried references and wrote nothing a worker reads. The owner has chosen one
session that reads everything and has the powers, so the question here is what
bounds them.

## What was considered

### Letting the router accept a post several times (rejected)

Each ticket would hold the same post and no word on which part is its own. Two
workers would do all of it, twice.

### Letting the router quote the owner (rejected)

A router that a stranger's comment has turned could put words in the owner's
mouth. The host copies the post, word for word, under the router's text and
under a line that says where it begins.

### Holding each message for the owner, as replies are (rejected)

A reply to a stranger leaves the machine. A message to a worker reaches a
session that already has the ticket's authority and no more, in a sandbox, and
its work is checked before anything is published. Holding it would make the
owner the messenger, which is what the router is for.

## Decision

`ticket` has four actions.

- **`open`** opens a ticket for one piece of a post. It takes the `post`, a
  `title`, a `text` for the worker and an optional `agent`. The post must be the
  owner's, made to the project and shown to the router. The ticket's Mandate is
  the one that accepting the post would give. The first one settles the post,
  and one post opens at most eight.
- **`message`** sends `text` to a ticket's worker, and wakes one at rest. It may
  name a `post` of the owner's. A post the router was just shown is settled by
  it, and counts as the owner speaking. An ended ticket is reopened only by a
  message that names a post, and a stopped one never is. At most three messages
  reach a worker before it reports.
- **`rename`** changes the title.
- **`close`** ends an open ticket as the owner's `close` does. The Mandate stands,
  so it can be reopened. A stop is final, so it stays with `route` and still
  needs a person's explicit message.

What the router writes is a **note**: a trigger whose source is `router`, which
the gate admits for nothing. It can open no ticket by itself, stop none, and
counts as nobody's voice. Its text is a host record like any trigger's. The
worker reads it under the label of its source, as the router's words with the
owner's post under them, and the ticket's page lists it with the worker's other
messages. A retry gives a new worker the notes again.

A helper of the router's is refused the tool, as it is the other three.

## What it costs

- **Hostile text can reach a worker by way of the router.** 106 refuses an
  inferred message for a ticket with an explicit Mandate, whatever the mode. A
  router that a stranger has persuaded can now say the same thing in its own
  words. What stops it from mattering is what stopped it before: the worker's
  sandbox and network come from the Mandate, the check runs outside the worker's
  reach, protected paths go to a person, and pushing is the host's act under the
  owner's setting. The worker is told that a router's message gives no
  permission. An owner who publishes without reading relies on the check alone,
  and that is the setting to think about.
- **An old post can be cited again.** Its eight tickets are the bound. A post is
  forgotten with its tickets after thirty days.
- **Two packs change.** `loom-router-26` says when to split a post and when to
  write to a worker, and the worker's says what a message from `router` is. Both
  are unmeasured, and a rule in `auto` returns to `observe` until its verdict is
  run again.
- **The conversation page names one ticket for a post.** A post that opened
  several shows the first, and the board has the rest.
