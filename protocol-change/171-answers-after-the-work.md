# protocol-change/171: whoever asked for work hears what it came to

**Status**: PROPOSED 2027-01-01.
**Affects**: when `reply` with the purpose `answer` is taken; the router's text
(`loom-router-41`); a project snapshot's `news` by one field, `reported`, which reads as empty when
it is missing. No ledger event, wire message or Part 1 interface changes. An older build that reads
a ledger with such an answer refuses the line, as it does any event its rules do not allow.
**Raised by**: an owner who asked from a relay's room. The worker finished, the router was woken,
and nobody in the room heard of it.
**Builds on**: [146](146-router-is-told.md), which wakes the router when work comes to rest,
[158](158-answers-to-teammates.md), which lets it answer others, and
[169](169-limited-rules.md), under which an agent's message may become work.

## Problem

A message that becomes work can be acknowledged once. After that the router has no way to write to
whoever sent it. 158 left such a message to its ticket, and a ticket speaks only through a pull
request. Much work has none: a question that took an experiment, or a report that turned out false.

The router is told that the work came to rest. It could `say` so to the owner, in the project and
not in the room, or `start` a new thread beside the one that asked. Most owners hold what the router
starts, so that waited as well.

## Considered

### Let the router write to any earlier message (rejected)

158 rejects it with reason. A router that may write at any time can be talked into it by whatever
it reads.

### Have the host post the worker's last words (rejected)

They are the worker's, who knows nothing of who reads them. The router has the owner's `share` in
front of it, and its reply goes through the same checks as every other.

### Settle the message as answered (rejected)

Its link to the ticket would go with it, and with that what the thread is told when the ticket ends.

## Decision

A wake about a ticket opens the messages that asked for it. While that turn lasts, the router may
`reply` with `answer` to the newest such message of each thread, once. The text of the wake names
them by id. The message stays the ticket's.

What 158 asks of an answer holds here too: a listed sender who spoke to the agent, a source with a
`share`, the table in force at that moment, the length, and the owner's ruling where `replies` is
`held`.

## What it costs

- The bounds on wakes bound these answers: a minute apart, twenty an hour, and six for a ticket
  until a person speaks to it. They do not count toward the three answers a thread of agents takes,
  because each needs work that came to rest. An agent's message becomes work only under a rule that
  names the agent, a few times a day.
- The router reads a worker's conversation in such a turn, and the worker may have read anything.
  What it writes is bounded as before, by `share` and by who is listed, and not by a check of the
  words.
- A wake now waits until the router's last run has ended, and not only its turn. Otherwise a run that
  had read somebody else's message could give the answer that the wake opened.
- A turn that ends without the answer leaves it unsaid until the work moves again or somebody asks.
