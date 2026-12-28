# protocol-change/154: the router follows up, recommends and places work

**Status**: PROPOSED 2026-12-28.
**Affects**: one router tool, `remind`; the `say`, `ticket` and `propose_setting`
tools by one argument or value each; the router's prompt pack
(`loom-router-31`); the project ledger by four host records, `reminder`,
`reminder_fired`, `reminder_dropped` and `kept_here`. A build that predates them
refuses the ledger. A `say` entry in the router's conversation gains
`recommended`, a proposal row may carry the setting `instructions`, and the
router's reading of the project gains `reminders` and `instructions`. No Part 1
interface changes.
**Raised by**: the owner's request that the router do what a Claude project's
coordinator does.
**Builds on**: [146](146-router-is-told.md), [147](147-router-remembers.md),
[149](149-workers-on-a-machine.md).

## Problem

The router wakes only when a message arrives or a ticket comes to rest, so it
cannot say "look again tomorrow". It asks the owner to choose without saying
which answer it would take. A project's `workers_on` sends every worker to the
other machine, though one ticket may need something only this machine has. And
when the instructions are what is wrong, it can only say so.

## What was considered

### A schedule in cron's words (rejected)

The project has no time zone, and the harness already declined cron for the same
reason. A delay in minutes and a repeat in hours is all a follow-up needs.

### Sending a reminder at least once (rejected)

A reminder that is sent twice can make the router say or do the same thing
twice. One that is lost when the daemon stops between the record and the send
costs a follow-up the router can set again.

### An effort for each ticket (rejected for now)

An agent choice already sets a worker's model and thinking through its profile,
and `ticket open` takes one. A second knob for the same thing would have to say
which of the two wins.

### The router naming any machine (rejected)

The router reads strangers. Which machines a project may use is the owner's
setting, so the router can only keep a ticket here rather than send it anywhere
new.

## Decision

**`remind`.** `set` takes a `text` of at most 500 characters, `in_minutes`
between 5 and 43,200, and optionally `every_hours` of at least 4. `drop` takes
the reminder's id. A project holds at most five. A repeating one ends after
thirty days. The host sends a due reminder on its tick, when the router is idle,
the project is under its ceiling and nothing else waits to be sent. It records
`reminder_fired` first, and the next time is counted from the firing, so a host
that was off sends one and not every one it missed. The text reaches the router
with the source `project` and says that no person wrote it.

**`recommended`.** A `say` of the purpose `question` may name one of its
`answers`. The entry carries the position.

**`instructions`.** `propose_setting` takes `instructions` with a text of at
most 4,000 characters. The proposal stores the text it was written over, and
approval is refused if the instructions have changed since. Only the owner
approves it, so 147's reason for not letting the router write them still holds:
nothing reaches a worker in the owner's name that the owner has not read.

**`runs`.** `ticket open` takes `default` or `here`. `here` records `kept_here`
and the ticket's worker runs on this machine whatever `workers_on` says.

## What it costs

A reminder costs a router turn each time it fires: at most five reminders, six
times a day each. A turn over a reminder is not one the engine tracks, so a run
that ends just as a message is delivered can offer that message again. The web
view and the desktop do not draw the recommended mark yet, and the desktop does
not show proposals. The new pack has not been measured, so an automatic routing
rule goes back to observing until it has been.
