# protocol-change/163: the owner's program checks who wrote a relayed message

**Status**: PROPOSED 2026-12-30.
**Affects**: a relay's key `checker` in `[[project.source]]`, and an optional `proof` in
`projects.relay`. No Part 1 interface changes.
**Raised by**: the owner, who wants an instruction to an agent to be hard to fake.
**Builds on**: [156](156-relay-source.md), [160](160-router-starts-threads.md).

## Problem

A relay names the writer of each message and the daemon believes it (156). Whoever controls
the relay can therefore start work under the name of anybody in `allow`. Some rooms can do
better, because their people sign what they write with keys the relay never has.

## What was considered

### Signatures that Loom checks itself (rejected)

Loom would have to know each room's message format, its keys and how a person changes
them. Each room has its own, and a change in one would need a new Loom.

### A relay that is trusted because it checks (rejected)

It is the state of things today. The program that reads a room from the network is the one
most likely to be broken into, and it would be judging itself.

### A checker that stays running (left for later)

One start for each message is slow for a busy room. A project takes a few messages a
minute, and a program that starts once and ends holds nothing over from one message to the
next.

### Refusing a message that is not shown to be its writer's (rejected)

The relay would drop it, and the owner would never learn that somebody had tried.

## Decision

**`checker`** in a relay's table is a list of 1 to 16 strings: an absolute path and its
arguments. The path may not be under the project's workspace, where a worker could replace
the program. Without the key nothing changes.

**`proof`** in `projects.relay` is a string of at most 49152 bytes. Loom does not read it.
A signature that quantum computers can't forge takes some 3300 bytes, and a proof may need one
for each key on the way to the one that signed.

**The question.** For each delivery from a caller that may deliver, and whose names are
plain, the daemon writes a file that only its own user can read, and runs the command with
the file's path after the arguments. The file is one JSON object: `v` (1), `source`,
`request_id`, `thread`, `sender`, `addressed`, `text`, `post` and `proof`, the last two null
when absent. The program has ten seconds, and the file is deleted when it ends.

**The answer** is how the program ends. 0 means that the message is from `sender`. 3 means
that this is not shown. Any other ending, and none in time, is no answer. A crash ends many
programs with 1, so 1 is not a no.

**What follows.** After a 0 the delivery goes on as in 156. After a 3 it is kept under the
sender's name with a `?` before it. No list and no delivery can hold that name, so the
message has the class of a stranger's: it starts nothing, gets no answer, and is not taken
for the answer to a thread the project began (160). With no answer the message is not
taken, the relay is told `unavailable` and sends it again, and the reason is in the
daemon's log as `project.checker_failed`.

**A change of the table.** An answer counts only for the command that gave it. One that was
given before the table changed is no answer.

## What it costs

- The checker believes its own arguments, so the keys it starts from have to be named there
  or in a file that no worker can write. Loom checks only the program's own path, and a
  link that leads back into the workspace is not seen.
- It runs as the daemon's user, outside every sandbox, with the daemon's environment. It is
  the owner's program, as `gh` is.
- A checked name is still a name on `allow`. The message has a person's weight and never the
  owner's own.
- `addressed`, `thread` and `post` are in the file, so a program can hold them to the proof
  as well. One that doesn't leaves them the relay's word.
- A checker that always fails stops the relay at its first message. That is meant: the other
  choice is to take messages unchecked.
- A build from before this one refuses a table with `checker`, and ignores `proof`.
