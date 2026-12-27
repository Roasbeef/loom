# protocol-change/149: a project's workers run on another machine

**Status**: PROPOSED 2026-12-27.
**Affects**: one more key of `projects.set_settings` and `projects.settings`,
`workers_on`, and so one more key a project's ledger may hold. A build that
predates it refuses a ledger that holds the key. No message between machines, no
control command and no Part 1 interface changes.
**Raised by**: the owner's request that a project's workers can run on other
machines, as a Claude project's threads do.
**Builds on**: [106](106-project-mode.md), [107](107-state-transport.md)
(bundles between state stores) and [148](148-session-confinement.md) (a session
tells its executor how much less it is allowed).

## Problem

Every worker of a project runs on the machine that owns the project. A project
with four workers runs four builds on one laptop, and a project whose code only
builds on Linux can't be run from a Mac.

A session can already have its tools on an executor. Two things keep a project
from using that. The worker's tree there starts at whatever the executor's checkout
holds and not at the commit the project gave the worker. And the commits it makes
stay there, while the host reads, checks and publishes only from its own
repository here.

## What was considered

**The worker pushes to a remote and the host fetches.** It needs a remote, a
credential on the other machine and a branch per ticket that everybody can see. A
project needs none of these today.

**The host reads the executor's repository directly.** An executor answers for its
sessions' tools and for repository states, and no message reads a file of its
checkout. A new one would be a second way out of a repository to defend.

**The bundles that seeded children already use (chosen).** A child on another
machine is given its parent's repository as a bundle and its commits come back as
one. The receiver compares each bundle with its description, unpacks it in a
sandbox with no network, and takes no history it was not promised.

**The whole worker on the other machine.** The model loop moves too, and with it
credentials and the conversation. That is a second kind of worker and a later
change. Here the loop, the conversation, the budget and the approvals stay with
the daemon that owns the project.

## Decision

**The setting.** `workers_on` is `here`, `<executor>/<workspace>` or
`pool:<pool>/<workspace>`. The names are tables of the owner's own `loom.toml` and
a workspace the executor registered, so the setting can't carry an address. It is
held per project and has no key in the file. The router can't propose it.

**The clone stays.** The host still cuts the assignment's clone on its own machine,
and no session works in it. It holds the commit the worker was given, and it is
where returned commits land. Intake, checks, publishing, landing and release go on
reading the same path.

**Out.** After the session's first open and before its first message, the clone's
whole history goes to the executor's store and is checked out in the session's own
worktree. The executor's workspace must be in worktree mode; a shared one is
refused with its reason.

**Back.** When the worker rests, the host asks for the commits made on top of the
given start, fetches them and moves the clone's `HEAD` to them. The branch stays at
the start, so a worker that amended a commit is read like any other. A second
question asks whether the tree holds anything that was not committed, which waits
for a person as it does here. Nothing that comes back is trusted: the intake
fetches the commit with object checks on, as it does from a local worker's clone.

**The project keeps answering.** Both crossings run in a task with fifteen minutes.
A failure is tried ten times over about eight minutes, and then the worker is
failed with the reason on the ticket. A session that was made for a ticket somebody
stopped meanwhile is stopped.

**A session's own place.** The host reads where a session runs from its
registration. Changing the setting moves later workers and none that exists.
A ticket's row on the board and in the ticket read carries `runs_on` when its
worker is elsewhere. A client that predates the field ignores it.

## What it costs

The first crossing sends the whole history, up to the store's limit for one
bundle, 256 MiB. A repository larger than that can't use this yet.

`setup` does not run on the other machine, so a worker there starts from a plain
checkout with whatever that machine has installed. The project's `check` still
runs on the owner's machine. A project whose check needs another operating system
is not served by this change.

The daemon must be able to reach the executor, because an orchestrator dials and an
executor never does. A daemon that sleeps pauses its workers: their tools are
elsewhere and their model loop is not. Work that must go on while a laptop is shut
needs the daemon on a machine that stays up, or whole workers on another machine.
