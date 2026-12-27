# protocol-change/147: the router keeps notes, searches its history and proposes settings

**Status**: PROPOSED 2026-12-27.
**Affects**: the router's tools by three (`note`, `propose_setting` and the
built-in `history_search`), and its prompt pack; the project ledger by four host
records, `note`, `note_dropped`, `proposed` and `proposal_settled`. A build that
predates them refuses the ledger. The commands `projects.drop_note` and
`projects.settle_proposal` are added, the board's first page gains `notes` and
`proposals`, and a waiting proposal counts in a project's `needing`. No Part 1
interface changes.
**Raised by**: the owner's request that the router be as capable as a Claude
project's coordinator.
**Builds on**: [106](106-project-mode.md),
[145](145-router-acts-on-tickets.md), [146](146-router-is-told.md).

## Problem

The router's context is compacted, and what the owner told it a week ago goes
with it. "Releases go out on Fridays" has to be said again, or the owner has to
write it into the routing note themselves. The router can't look it up either,
because it has no search over its own conversation.

It also sees what is wrong with a project's settings before the owner does. A
check that fails on every ticket for the same missing tool, or eight tickets
that queue behind two workers, is something it can only describe.

## What was considered

### Letting the router write the project's instructions (rejected)

The instructions go to every worker as the owner's own words. A router that has
read a stranger's message could then give every later worker that message's
wishes with the owner's name on them. A note is read by the router alone and is
labelled as the router's.

### A note that rests on nothing (rejected)

A note is read before every later decision. If one could be written over a
comment, a stranger would have a line in every turn from then on. Every note
therefore names a post of the owner's, by the rule that already governs a message
to a worker, and so does dropping one.

### The whole workspace's history (rejected)

`history_search` over a repository finds the owner's other sessions. The router
answers strangers, so it gets its own session's history and no other.

### Settings that take effect at once (rejected)

A check command is a program that runs on the owner's machine. Whoever chose its
text may not have been the owner, so the owner approves the exact value.

## Decision

**`note`.** `keep` takes the owner's `post` and a `text` of at most 500
characters. `drop` takes a `note` and the `post` that takes it back. The host
stores the owner's own words, up to 2,000 characters, beside the router's, so
either reader can see what a note rests on. A project keeps at most 40. The router
reads them in `project_read` of `project`. The owner sees them on the board's
first page and drops one with `projects.drop_note`, which needs no post.

**`history_search`.** The built-in tool, with its seam narrowed to the router's
own session whatever scope is asked for. A helper doesn't get it.

**`propose_setting`.** It takes a `setting`, a `value` and a `reason`. The setting
is `check`, `setup` or `max_workers`. What decides who is listened to, what leaves
the machine and what a worker may not touch is for the owner to think of, so
publishing, sources, allow lists, presets and protected paths are refused.

A proposal changes nothing. It stands on the board with the value in force beside
the one proposed, and adds one to `needing`, until the owner's
`projects.settle_proposal`. An approval goes through the same path as the owner's
own change, with its checks and its record in the owner's name. A new proposal for
a setting replaces the one that waits, and the replaced one's id can't be approved
any more, so an approval is always of the value that was shown. The last 20
declined values are remembered and refused when proposed again. A proposal whose
value came into force another way stops waiting.

## What it costs

- **A note can say more than the post did.** The router chooses the words, and it
  may have read a stranger's. The post beside each note is the check on that, for
  the router on every reading and for the owner on the settings page. A note gives
  no permission: what a ticket may do still comes from the message that opened it.
- **A proposal can be one a stranger wanted.** The clients show both values whole
  and as untrusted text, and an owner who approves without reading has approved.
- **Forty notes are read with every `project`.** At the limit that is about 20,000
  characters of notes and as much again or more of the owner's words, which is why
  the tool asks for what holds beyond one ticket.
- **An older build can't open the ledger** once one of the four records is in it.
- **The pack changes.** `loom-router-29` says when to use the three tools. Its
  routing and its replies are measured in `docs/review/router-private-2026-12-27.md`, and
  its use of the three tools isn't. A rule in `auto` returns to `observe` until its verdict is run
  again.
