# protocol-change/152: emoji reactions on a project's messages

**Status**: PROPOSED 2026-12-28.
**Affects**: the control protocol by one new command, `projects.react`, and new optional
fields on `projects.conversation` and `projects.ticket`; the project tools by `react`, held by
the router and by workers; the project ledger by one host record, `reacted`; the router's prompt
pack, now `loom-router-31`. No Part 1 interface changes.
**Raised by**: the owner's request for reactions as in Claude's Projects, including that the
model can reply with one.
**Builds on**: [106](106-project-mode.md), [139](139-project-conversation.md) and
[146](146-router-is-told.md).

## Problem

An acknowledgement costs a message. The router that has seen a post and will be a while can only
write a reply or say nothing, and an owner who agrees with an answer can only post, which is
offered to the router as a new request.

## What was considered

**A reaction as a trigger** (rejected). A reaction that reached the router as a post would spend
a model turn and could open a ticket. The mark is a thing to see, so no engine event is
committed for it.

**Reactions in the session store** (rejected for now). A register beside each session's records
would cover every session, not only projects. It would also touch the session protocol, the
gateway and `session_view` for a feature asked of projects. The project ledger already is the
owner's record of the conversation.

**The client keeping its own** (rejected). The agents could not react, and a second machine
would not see them.

## Decision

A reaction is `(target, actor, emoji)`. The target is `line:<seq>`, a ledger line that made a
post, an answer or a router message, or `thread:<ticket>:<seq>`, a record of a worker's
session. The actor is `owner`, `router`, or a ticket id for its worker. It is written as the
host record `reacted`, whose `added` says whether it adds or takes back, and folds into a table
(`client/project_reactions`) that the conversation and the ticket reads carry.

- `projects.react` is owner-only. It refuses a target that names no message, a text that is not
  one emoji grapheme, and a thirteenth distinct emoji on a message.
- `react {emoji, trigger?, remove?}` is the agents' tool. The router must name a post of the
  owner's. A worker may name one on its own ticket, and without a name means the owner's newest
  there. Who is acting comes from the calling session, not from the arguments.
- An entry with no reaction carries no new field, so an older client reads a conversation as
  before.
- A compaction writes the table's marks back as records and drops those whose message it
  dropped.

## What it costs

- A ledger line for each change. Repeats write none.
- A daemon older than this one cannot read a ledger that holds a `reacted` line, as with every
  new host record, so the project does not start on a downgrade.
- The router's pack version moves, so each existing router is reseated once.
- The models do not read the owner's reactions. A thumbs-up on a question does not answer it.
