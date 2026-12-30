# protocol-change/164: one reader follows every tool call

**Status**: PROPOSED 2026-12-30.
**Affects**: the control protocol by one command, `tools.calls`, for one principal that the
configuration names; `loom.toml` by one table, `[tool_feed]`; the state root by one file,
`tool-calls.db`; and `SatelliteConfig` in `codemode` by one field, `settled`. Nothing changes
for a daemon whose file has no such table. No Part 1 interface changes.
**Raised by**: owners who let agents work unattended and want another program to watch what
they do.
**Builds on**: [156](156-relay-source.md) for a member's credential that does one thing.

## Problem

A program that watches agents has to see what they do as well as what they say. What they do
is in each session's store, and the ways to read it are for people: a member is invited to a
session, attaches, and reads a transcript. A session nobody invited the watcher to is
unseen, and so is every new one until somebody thinks of it. An owner can leave a session
out, or take the watcher out of it, and nothing says so.

Imported hooks see calls too. They are in the owner's own files, a hook that fails is passed
over, and a hook sees a `code_mode` program but not the calls the program makes.

## What was considered

### Reading the session stores (rejected)

They hold more than the calls, and none of it is masked. A call that was refused before it ran
is there only as a sentence. A session's store can also be deleted before the watcher has
read it.

### A log line for each call (rejected)

The log drops what it can't write. It has no numbers, so nobody could tell that a line is
missing.

### Sending the calls to an address (left for later)

The daemon would need an address, a credential and a place for what could not be sent. The
last of these is this change. A sender can be built on it.

### Recording after the call (rejected)

It is one write in place of two. A crash, a full disk or a call that ends the daemon would then
leave an action with no record, and those are the actions a watcher wants to see.

### Asking the reader before each call (left for later)

A reader that can say no is a gate and not a feed. It has to answer in time, and somebody has to
decide what happens when it does not. The place for it is the one this change makes.

## Decision

**A table names the reader.** `[tool_feed] principal = "<id>"` starts the feed for every
session of the daemon, those opened later included. No command starts, stops or narrows it, a
session's owner is not asked, and a session has no say. The table is read once, at the start. One
that can't be read stops the daemon.

**Written first, then run.** A call is recorded before it runs, and is refused if that fails. The
model reads that the record could not be written. Its end is recorded before the answer goes
back. If that fails it is logged and the answer still goes back, since the call has run. So a
beginning without an end means that nobody knows how the call ended, and no call runs without a
beginning.

**The calls.** There are two kinds. The model's own calls are taken at the outermost layer of the
session's tools, outside every hook, so a hook's refusal is recorded and the arguments are
those the tool got. A program that `code_mode` runs makes calls of its own, and each is taken in the worker that
serves it, under the program's place with its capability and a count.

**What a record holds.** The session, strand, operation, step, index and tool; for a beginning the
arguments; for an end how it ended (`ok`, `error`, `broke`, `lost`, `never_ran`) and the result;
for a refusal both the arguments and the reason. A text has its size and the SHA-256 of the
whole after masking. Up to 16 KiB of arguments and 8 KiB of a result are kept, as a beginning and an
end. Images are counted and not kept.

**What is taken out.** Before a record is written, in this order: every value under a key that names a
credential; every secret that the session's configuration names, by its exact value and in the
encodings it is known to turn up in; and anything shaped like a credential, by the rule of the
daemon's log. The second is done on the whole text, before it is cut. If there are too many secrets to look
for, the text is withheld and only its size is told.

**Numbers with no holes.** Records are numbered across the daemon in the order they were written.
The journal has a random name, made with the file. A reader that sees a number missing, or another name,
has lost something and knows it.

**Reading confirms.** `tools.calls` carries `feed` and `after`, the name and the last number that the
reader has stored. It gets what is after that, oldest first, and everything up to it is deleted. With
another name, or none, nothing is deleted and the page is the first one. A number past the last
record is refused, because new records would be passed over in silence.

**One reader.** Everybody else is answered `forbidden`, the owner too. An owner who could read could
also confirm, and so empty the feed before its reader came. The answer is the same whether
there is a feed or not.

## What it costs

- **Two synced writes for each call**, on one process for all sessions. That is some milliseconds
  for a call that takes seconds, and a queue if hundreds are made at once.
- **A daemon that can't write stops working.** With a full disk every call is refused. That is the
  purpose of the feed, and only a daemon that has the table pays for it.
- **The reader gets private data.** A secret the daemon doesn't know, under a harmless name and in
  an ordinary shape, is in the record. The reader has to be somebody who may see what the agents
  see.
- **Some harmless text is lost.** The rule for shapes also takes a full commit hash.
- **A reader that is away too long loses the oldest records.** 256 MiB wait for it. It sees the gap.
- **The owner of the machine can still end it**, by editing the file, by stopping the daemon or by
  running a changed one. The feed can't be turned off from inside. A deployment that wants more
  keeps the file where the owner can't write, and has the reader raise it when a daemon goes quiet.

## What is not in it

- The calls that a program makes on a machine that is reached as an executor. The program
  and its result are recorded and what it asks of that machine is not.
- A capability call that no router serves, or that is past the limits of its program. Nothing ran.
- What an installed extension's own code does while it serves a call. The call and its result
  are recorded.
- A command that a person types into a session. It isn't the agent's.
