# protocol-change/157: a relay reads the project's replies and progress

**Status**: PROPOSED 2026-12-28.
**Affects**: the control protocol by one command, `projects.relay_outbox`, which a
relay's member may use, and by relayed replies in the board's `held`, which
`projects.settle_reply` takes; `[[project.source]]` of the kind `relay` by one key,
`replies`; the project ledger by two host records, `relay_reply` and `relay_read`; and
the snapshot document by one optional field, `outbox`. The engine's events and state do
not change. No Part 1 interface changes.
**Raised by**: owners of rooms whose messages reach a project
([156](156-relay-source.md)) and whose writers hear nothing back.
**Builds on**: [142](142-replies-wait-for-the-owner.md),
[156](156-relay-source.md).

## Problem

A person asks for work in a chat channel, and the relay delivers it. The router asks a
question back, and the question is a draft on a board that the person never sees. Nor
do they hear that the work began, was declined or was merged. The relay could post all
of this and has no way to learn it: its credential delivers and does nothing else.

## What was considered

### The daemon calls the relay (rejected)

It would need an address, a credential and a retry policy for a program it knows nothing
about, and a relay behind a firewall could not be called. A relay already holds a
connection to the daemon.

### A subscription that pushes items (left for later)

It saves the poll. It still needs a cursor and a receipt for what was pushed while the
relay was down, which is all of this change.

### Confirming each item by its key (rejected)

A relay could confirm out of order, and both sides would keep a set. One cursor says the
same for a relay that stores items in the order it reads them, and a relay has to store
its place anyway to post an item once after a restart.

### The router says what became of a message (rejected)

It would need a tool, spend turns, and sometimes be wrong or silent. The engine knows
whether a ticket opened and how it ended.

## Decision

**One command.** `projects.relay_outbox` carries `project`, `source` and `after`, and
replies `{"items","more"}`. Whoever may deliver for the relay may read for it, and a
member that may not is answered `forbidden` as in 156. `after` is the last item the
relay stored, or the empty text. It gets the items after that one, oldest first, and the
project forgets those up to it.

**Two kinds of item.** Each has an `id`, `at_ms`, and the relay's own `request_id` and
`thread` for the message it is about. `reply` has the router's `purpose` and `text`.
`progress` has a `step`: `opened`, `joined`, `declined`, `stopped`, `ended` with the
`outcome` `done` or `closed`, or `reopened`. The host finds a step by comparing the
engine's state before and after an event. It reports messages that were said to the
agent and those that opened a ticket, because a room is full of talk that asked for
nothing.

**An id is a place in the ledger.** It is the line that made the item and a place within
the line. A reply is made when it is released and not when it is written. The owner may
send one after the relay has read much else, and it has to come after all of that.

**A reply waits for the owner.** The rule of 142 holds: the router has read strangers'
text and the project's code. A draft is in the board's `held`, with `room/thread` as its
`to`, and `projects.settle_reply` sends or drops it. `replies = "allowed"` in the relay's
table lets a reply go unread when its sender is a person or a bot on the table's lists,
at arrival and still. A stranger's always waits. `publish` has no say, because it is about
the repository. Progress does not wait, because no model wrote it.

**Everything is a line.** A ruling is the record `relay_reply` and a receipt is
`relay_read`. The outbox is a fold over the ledger, so a restart finds the items under
the ids they had. A reply that need not wait is written with its ruling in one append.
The snapshot carries what is unread through a compaction.

**A cursor from elsewhere is refused.** An `after` beyond the ledger's last line means
that the project was made anew or restored from an older copy. New items would be passed
over in silence, so the relay is answered `bad_request` and somebody looks.

## What it costs

- Text leaves the machine through a relay, to wherever it posts. The owner holds each
  reply or has said that listed senders need not wait. A ticket's id is in progress, and
  its title is not, because a model wrote it.
- A relay polls. A poll with nothing new reads memory and writes nothing.
- What nobody reads for thirty days is dropped at the next compaction, as is all but the
  newest 1000 items of a relay. A relay is not told that there was more.
- A build from before this one refuses a ledger that holds either record, and says so.
  Once a compaction has folded them into the snapshot, it would start and drop the
  unread items.
- A message that the owner queues again after it was declined is reported on again, so
  a room can read `declined` and later `opened`.
- A reply longer than 16384 bytes as JSON is refused to the router. Its tool allows a
  hundred words, so only a text without spaces gets there.
