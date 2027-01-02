# protocol-change/169: a named sender may start a few workers a day

**Status**: PROPOSED 2027-01-01.
**Affects**: `[[project.rule]]` by one more `mode`, `limited`, and one key, `from`;
`projects.set_mode` by the same word; the stored event `mode_set` and a snapshot's modes by it, and
a snapshot's holds by the word `enough_today`; the router's text (`loom-router-40`), and when its
`acknowledge` is taken. No Part 1 interface changes.
**Raised by**: owners whose project listens to a program that reports what came in, such as failed
jobs or incoming reports, and who want a worker on the ones that deserve it.
**Builds on**: [106](106-project-mode.md), whose modes and verdicts these are,
[158](158-answers-to-teammates.md) and [168](168-starts-after-reading.md).

## Problem

A message from an agent is inferred work. It becomes a ticket only under a rule in `auto`, and `auto`
needs a verdict over thirty triggers that the owner labelled. That is right for a stream of
comments. An owner whose program reports a few things a week would label for months.

The only other way is to list the program in `allow`. Then it is a person: its work is explicit, its
worker has the owner's network policy and may ask for approvals, what it makes may be published, and
nothing bounds how much it asks for.

## Considered

### `auto` with the verdict waived (rejected)

It removes the measurement and puts nothing in its place. Whoever can make the program speak could
start workers without end.

### The program as a person, with a limit (rejected)

The limit is the smaller half. Inferred work is what keeps a worker that reads a stranger's words
from the network, from approvals and from publishing.

### The limit as a number in the table (left for later)

A fixed one can't be set to a hundred by mistake. If five is wrong for somebody, the key can come.

## Decision

**`mode = "limited"`** lets the router accept what the rule matches, with no verdict. In the 24
hours before a message, at most five of the rule's messages may have reached a worker, whether they
opened a ticket, joined one or reopened one, by when each came. The engine counts them from its own record by the
host's clock, so a restart or a replay does not start the day again. Past five the message can
still be answered, and the owner can still ask for the work.

**`from`** names the senders a rule is for, exactly as the source names them. A rule may have it in any
mode, and `limited` is refused without it, in the file and through `projects.set_mode`. A rule whose names are taken out of the file returns to
`observe`, or its ledger's `limited` would be for everybody. As with every mode, one
that the ledger has is kept whatever the file's `mode` says now, `off` included: change it with
`loom project mode`, or take the rule out of the file.

**The work stays inferred.** Its worker has no network and no approvals unless the rule grants them, it can't
join a ticket a person asked for, and a person publishes what it makes.

**The work has an allowance.** All workers of such a ticket together may use 3,000,000 tokens and be
at work for an hour. Ten tokens read from the provider's cache count as one: each call reads all
that came before it, so a run of a hundred calls read 16 million from the cache and had half a
million of its own. The host looks every ten seconds at what each
session's own file says was used. Past either bound the worker fails with the reason, its session is
stopped, and the ticket waits for a person. Neither a retry nor a message of the sender's or the
router's starts another. A message of somebody who may ask for work lifts the allowance, because
somebody has asked for the work then. It holds for every inferred ticket of a rule that never had a
verdict, also after the rule is turned off.

**A team's members don't get the rule.** Each would have a day of its own. For the same reason a
member's relay has `allowed` where its proposer's has `open` (168).

**The sender hears of it.** `acknowledge` was refused for all inferred work, because nobody had
asked by name. It is now taken for a message that the owner lets the router answer and that became
a ticket, once for each while the host
remembers its reply (the newest hundred), under any mode. An answer would settle the message and leave no work.

**A retry gives a new worker only what the last one could have had.** On an inferred ticket it used
to get every message of the thread from a listed sender, those that were held back included.

## What it costs

- The router decides which messages deserve a worker, and a stranger's words may be behind the
  message. The count, the jail and the missing publish bound what a wrong decision does. They
  don't make it right.
- A worker can pass its tokens by what its agents use in ten seconds and the request that each is in.
- The time starts again with the daemon. The tokens don't. A request that fails may not say what it
  used, and only the time bounds those. A session whose use can't be read is
  stopped.
- The router reads what it is sent before any of this, and nothing here bounds that.
- A flood uses up the day, and a real message after it waits for the owner.
- A build from before this one refuses a ledger with the mode in it, and a file with the key.

## Tests

`engine_test` and `tables_test`: the fifth, the sixth, the next day and the gate's table. The
model-based test draws the mode with the others. `project_relay_test`: the table.
`project_source_test`: a named agent, another agent and a stranger say the same words.
`project_team_test`: a member gets neither.
