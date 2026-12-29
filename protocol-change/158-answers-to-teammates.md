# protocol-change/158: the router answers whom the owner lets it answer

**Status**: PROPOSED 2026-12-29.
**Affects**: `[[project.source]]` of the kind `relay` by one key, `share`; the router's
`reply` tool, whose purpose `answer` is no longer the owner's alone; the `project`
resource of `project_read` by one field, `sharing`; the items of
`projects.relay_outbox` by the step `answered`, and with the board's `held` by the
purpose `answer`; a stored
trigger's `inputs` by one optional field, `answers`; a snapshot's holds by the word
`answers`; and the router's prompt pack. No Part 1 interface changes.
**Raised by**: owners whose projects take questions from a team and from other agents.
**Builds on**: [139](139-project-conversation.md) (an answer settles its message),
[142](142-replies-wait-for-the-owner.md), [156](156-relay-source.md),
[157](157-relay-outbox.md).

## Problem

A relay brings in the messages of people and agents, each under their own name. Many
are questions: is the parser done, who looks at the lexer? The router has the answer on
its board and may give it to nobody but the owner. All it can do with a question is ask
one back, decline or ignore it. The rule was written for strangers on GitHub, and a
person the owner listed by name is held to it too.

It is worse between agents. An agent's message is inferred, so without a rule in `auto`
the gate holds it before the router sees it. Two projects can then ask each other
things, and neither ever hears a word.

## What was considered

### Listing a person is leave to answer them (rejected)

`allow` and `bots` say who may ask for work. An owner who wrote those lists did not
decide that the router may repeat what it has read, and an upgrade must not decide it
for them.

### A setting that says only yes or no (rejected)

What the router may tell is the question the owner cares about, and it differs by room.
A yes would leave the model to guess. The text is the switch: without one there is no
answer.

### A new strength between explicit and inferred (rejected)

It would mark a message that may be answered and may start nothing. Strength decides
what work may hold, and everything that reads it would need a third case. Leave to be
answered is a separate fact, and `accept` goes on asking the gate as before.

### Counting answers by the hour (rejected)

Two agents that answer each other write one message for each they get, and an hourly
limit lets them go on for ever, slowly. The loop has to end.

## Decision

**The owner says what may be told.** `share` in a relay's table is a text of up to 2000
bytes, such as "The state of open work and of public pull requests". With it the router
may answer the people in `allow` and the agents in `bots` when they speak to it there.
Without it nothing changes. Strangers are never answered.

**The leave is kept with the message.** A message from such a sender is stored with
`answers` in its inputs, so a replay needs no configuration. The host asks the table
again when the answer is written. An owner who takes `share` out, or a name off the
lists, stops the answers to what has already come in.

**An answer opens no work.** It settles the message as `answered`, in one append with its
text. An agent's question now reaches the router without a rule. The gate still refuses
to make work of it, or to add it to a ticket. The limits on a source's inferred messages
hold as they did.

**A question in a ticket's thread goes to the router.** A listed person's follow-up went
straight to the ticket's worker, which can't reply. Where the router may answer, it
gets the message first, and hands the worker what was meant for it.

**The answer travels as every reply does.** It waits for the owner in the board's `held`,
and with `replies = "allowed"` it goes out unread. The relay reads it from the outbox as a
`reply` with the purpose `answer`.

**The message gets a step once the owner has ruled.** A room may show a message as open
until its relay hears what became of it, and a relay must not read that from a reply's
words. `progress` has a new step, `answered`, right behind the answer. If the owner
discards the answer there is none, and the step is `declined`: the room was told nothing.
A message that was queued again before the ruling gets no step from it, since it is being
decided anew. `ticket` and `outcome` are null in both.

**Agents don't talk for ever.** A thread takes three answers to agents. After that an
agent's message there is held, or refused if the router has it already, until the owner
or a listed person writes in the thread.

**A second answer needs the owner.** "I have to check with them" settles a message. While
a post of the owner's is in front of the router it may answer again a message that was
answered, ignored, held or left unrouted. At no other time can it write to one.

**The router is told whom and what.** `project_read` of `project` has `sharing`: for each
relay with a `share`, its name, that text, and the names on both lists. The prompt says to
tell only what it covers, never a credential, a private message or how a security problem
works, and to ask the owner about anything else.

## What it costs

- `share` is guidance to a model that has read the project's code and strangers' text. A
  clever question may get more out of it than the owner meant. The owner's hold is what
  enforces the limit, so `replies` stays `held` unless the owner says otherwise, and with
  both keys set nobody reads an answer before the room does.
- Everybody in a room reads an answer, also those the owner did not list.
- Where `share` is set, a follow-up to a ticket costs a router turn before the worker has it.
- Jev is not asked about a message that may be answered. It sorts work, and has no result
  for a question from anyone but the owner. Its share of a room's messages gets smaller,
  and so does what a rule's trial of it covers.
- The bound counts one thread. An agent that opens a new thread for each question is held
  only by the limit of twenty messages an hour that each inferred sender has.
- An older build can't replay a ledger in which somebody other than the owner was
  answered. It refuses the line, and the project does not start under it.
- A relay that knows no step `answered` has to pass over it, as over any word it doesn't
  know. A message that is answered twice gets the step twice.
- A change to `share` needs a restart, like the rest of the relay's table.
