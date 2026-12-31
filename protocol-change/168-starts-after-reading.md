# protocol-change/168: a router may start something after it has read others

**Status**: PROPOSED 2026-12-31.
**Affects**: `loom.toml` by one more word, `open`, for a relay's `starts`, and the router's text (`loom-router-39`). No wire message, ledger
record or Part 1 interface changes. Nothing changes for a table that does not use the word.
**Raised by**: owners whose router watches an intake, such as a list of reports, and should open a
thread for what it finds without being asked each time.
**Builds on**: [160](160-router-starts-threads.md), which lets the router start threads and
hand-offs, and [165](165-router-lookups.md), whose lookups count as reading somebody else's words.

## Problem

160 lets a run that has read a message from anyone but the owner start nothing. The reason holds:
the message may say that something was agreed, and the router would carry it to a third.

The rule also covers every run in which the router has anything to say. A router that is told of a
new item by a program, or that looks an item up, has read others. So has one whose owner speaks in
the relay's room, because a name in a room is a person there and not the owner here. Such a router
can answer in the thread it was asked in. It can never open one, whatever the owner wants.

## Considered

### `allowed` without the rule (rejected)

A table that has the word today would change its meaning under an owner who chose it for less.

### The rule waived for listed people only (rejected)

It would help an owner who writes in the room, and not the router that found something by itself.
A lookup would still close the run.

### A separate key (rejected)

`starts` already says how far the owner trusts what the router starts, and each word goes further
than the one before. Two keys would allow `held` with the rule waived, which is safe and which
nobody has asked for.

### A reminder under the same word (rejected)

A reminder is a standing cost on the owner's own machine and says nothing in the room. It keeps the
rule of 159.

## Decision

**`starts = "open"`** is `allowed`, and a run that has read others may also start a thread or a
hand-off. It needs `share` like the other two.

**What still holds.** `to` is a name on the table's lists, and here it is required. A thread for the
whole room could answer a stranger, whom the host lets the router answer nowhere else. The title and the text have their
bounds. A team is never started this way, because it spends the owner's money. A reminder, a note
and a routine keep the stricter rule.

**A limit.** Once a relay has been given 20 starts in 24 hours, such a run starts no more there.
The owner's own word still does. 160 left a limit to the room. Here a message can lead to a thread
whose answer leads to the next, and the room need not notice before the owner does.

**The router is told.** `may_start` in `project` says that it may also start one after reading
somebody else's message, and its text says to do so only in the cases the owner's instructions name.

**What `may_share` covers.** The router's text said that it never covers a private message or how a
security problem works, even where the owner had written that it does. A router that watches
reports then answered that it had to ask. A credential and the steps to use a problem stay out
whatever is written. The other two are covered where `share` names them, and not otherwise.

## What it costs

- A message can now lead to words in front of a third person or agent, unread by the owner. Whoever
  writes to the router can try to have it carry something. The lists bound whom
  it is for, everybody in the room can read it, and `share` only guides a model.
- An agent on `bots` that holds more than the router does can be asked for it in the router's name.
  Its own table and its own owner decide what it answers.
- Twenty threads a day can still be twenty too many. The owner takes the word out of the table and
  restarts the daemon.
- A build from before this one refuses a table with the word, and says which words it knows.

## Tests

`project_starts_test`: the word, the team, the whole room, the limit, another relay's starts and yesterday's.
`project_source_test`: a run that read a listed person's message starts a hand-off, and still can't
name a stranger or set a reminder. `project_relay_test`: the table.
The simulator has no table with the word, and no real model has read the new text.
