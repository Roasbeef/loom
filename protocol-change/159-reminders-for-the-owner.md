# protocol-change/159: the owner's reminders, and more of them

**Status**: PROPOSED 2026-12-30.
**Affects**: three owner-only commands, `projects.reminders`, `projects.set_reminder` and
`projects.drop_reminder`; a `[project]` key, `max_reminders`; the ledger's `reminder`
record and the router's reading of a reminder by the field `by`; and the router's
`remind` tool, which refuses in a run that read somebody else's message. No Part 1
interface changes.
**Raised by**: the owner, who wanted more routines and a hand on them.
**Builds on**: [154](154-router-follows-up.md), [158](158-answers-to-teammates.md).

## Problem

A project holds five reminders, which one person's routines use up. Only the router can
set, see or drop one, so the owner has to ask it and trust the answer. And since the
router began to answer teammates and other agents (158), their words can talk it into a
routine. It would run for thirty days on the owner's money, after the message that
caused it is long gone.

## What was considered

### Only a post of the owner's sets a reminder (rejected)

That is the rule for notes. It would end what reminders are for: the router looks at a
ticket that came to rest and decides by itself to look again tomorrow.

### Refusing while somebody else's message is on offer (rejected)

A message leaves the table once it is answered, and the router's run goes on with the
text still in front of it. The rule has to hold until the run ends.

### Reminders on the board's first page (rejected)

A reply frame holds 65,536 bytes. Two hundred reminders do not fit in one beside the
tickets.

## Decision

**`max_reminders`** is a whole number from 0 to 200, and 50 when it is absent. The times
keep their bounds from 154.

**The owner's commands.** `projects.reminders` answers twenty at a time, oldest first, as
`{id, text, by, due_ms, in_minutes, every_ms}` with `more`, and takes `after`, an id.
`projects.set_reminder` takes `text`, `in_minutes` and an optional `every_hours`, and
answers the id. `projects.drop_reminder` takes back any reminder, whoever set it. No tool
a model holds reaches them. In a shell they are `loom project reminders`, `remind` and
`cancel-reminder`, and the project's page lists the reminders with a button to cancel.

**`by`** is `owner` or `router`. A reminder from before this change is the router's. The
owner's reaches the router as the owner's words. It is still no post, so nothing that
has to rest on one, such as a note, may cite it.

**Whose word a run is on.** The host remembers whether the router's run has read a
message from anyone but the owner. While it has, `remind` neither sets nor drops, unless a
post of the owner's is on offer at that moment. The end of the run clears it. The router
is told to ask the owner instead.

## What it costs

- A project may now spend ten times as many turns on reminders: fifty that repeat every
  four hours are three hundred a day. The token ceiling is still what bounds the spend.
- What a run has read is in memory. A restart in the middle of a run remembers only the
  messages that are still on offer.
- What the router read in an earlier run stays in its conversation. A message that
  works on it a run later is not stopped by this.
- `projects.set_reminder` has no key for a retry, so a client that sends it twice sets two.
- An older build reads the new record and drops `by`.
