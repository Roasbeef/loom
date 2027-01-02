# protocol-change/175: notes of what others said, and reading along

**Status**: PROPOSED 2027-01-02.
**Affects**: the ledger by one host record, `note_heard`, and two values of a
trigger's `answers`, `overheard` and `chime_in`. A build that predates them
refuses the ledger. A relay's table gains the key `overheard`. A note on the
board may carry `from` and `they_said` in place of `owner_said`. The router's
pack is `loom-router-43`. No Part 1 interface changes.
**Raised by**: the owner: an agent reached from a forum or a chat should be able
to read a message, do what it calls for, keep a note and not reply.
**Builds on**: [147](147-router-remembers.md),
[156](156-relay-source.md),
[158](158-answers-to-teammates.md).

## Problem

The router could already leave a message unanswered with `ignore`. Two things
were missing.

A note rested on a post of the owner's and nothing else. What a relay brings is
never the owner's, so an agent that lives in a room could keep nothing of what
it heard there.

A message that was not addressed to the agent is inferred work, and without a
rule it is held before any model reads it. So an agent could not follow a
conversation at all, only be spoken to.

## What was considered

### Keeping others' words with the owner's notes (rejected)

147 refused this for a reason that still holds: a note is read before every
later decision. One that read like the owner's would give a teammate, or a text
a teammate was tricked into posting, the owner's weight in every later turn.

### The `remember` tool (rejected)

Its index is injected into every run over the workspace, workers included. A
note caused by somebody else's message belongs to the router alone.

### A rule that admits every message of a room (rejected)

A rule makes inferred work possible. Reading along asks for less than that, and
should not be able to open a ticket.

## Decision

**Notes of what others said.** `note` with `keep` also takes a message that a
relay brought from a listed person or agent and that the router has been shown.
It is stored as `note_heard`, with the sender's name and up to 500 characters of
their words. It is read and shown as theirs. A project keeps 20 of them, apart
from the owner's 40, and a new one takes the oldest one's place. The owner's
note is dropped only on a post of the owner's. A GitHub comment is ground for no
note, as before.

**Reading along.** A relay's table may set `overheard = "read"` (the default is
`"ignored"`). A message from a name in `allow` that is not addressed to the
agent is then offered to the router, headed by a line that says it was not said
to it. It is admitted at the same strength as before, so it opens no work that a
rule would not have opened. A turn that says nothing about it settles it as
ignored: it is not offered again and waits for no person. With a `share`, the
router may also reply to it, under `replies` as any other reply. The load checks
that hold inferred work back apply, so a sender costs at most 20 turns an hour.

An agent's unaddressed message is not read along. Two agents that read and
answered each other would go on for ever.

## What it costs

- **A teammate's words reach later turns.** The note says whose they are, the
  pack says they are no instruction and no approval, and the owner drops one from
  the board. The router chooses the wording and may be persuaded by what it read.
- **One sender can push the others' notes out.** The 20 are shared. The owner's
  notes are not touched.
- **What was said in private can be noted.** A note is covered by `share` like
  anything else the router knows, which guides a model and does not bind it.
- **Reading along costs a model turn** for each batch of messages.
- **An older build can't open the ledger** once it holds either addition.
- **The pack changes.** `loom-router-43` has not been measured. A rule in `auto`
  returns to `observe` until its verdict is run again.
