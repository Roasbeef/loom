# protocol-change/174: a restart keeps running work

**Status**: PROPOSED 2027-01-02.
**Affects**: `HostMessage` gains `Detach` and `Refusal` gains `Detached`, so the version in `Attach`
goes from 10 to 11 and an orchestrator and its executors are updated together. A daemon that shuts
down no longer aborts the operations that are running. No ledger record, no stored format and no Part 1
interface changes.
**Raised by**: an owner whose upgrade waited for a worker to finish, because restarting would have
lost its work.
**Builds on**: [078](078-distributed-runtime.md) for the ledger and recovery.

## Problem

A daemon that is killed with `SIGKILL` loses nothing on an executor. The executor sees the
connection drop, lets the call run, and keeps its outcome until the next daemon asks for it.

A daemon stopped with `SIGTERM`, which is what an upgrade sends, lost more than a killed one did. Its
shutdown aborted every running operation. Closing each runtime then killed the processes waiting on
calls, which the executor reads as an abort, and closing each workspace cancelled whatever was left.
A command that had run for twenty minutes was gone, and so was the turn that asked for it. An ordinary
restart was therefore the worst way to restart.

## Considered

### Kill the daemon instead of stopping it (rejected)

It keeps the calls and gives up held input, the session leases and every orderly release.

### Disconnect the distribution link before the teardown (rejected)

The executor would read `noconnection` and keep the calls. The surface reconnects by itself and sends
the call again, so the disconnect races the teardown it is meant to precede.

### Send no `Close` and stop there (rejected)

The waiters still die with reason `kill`, which is an abort.

## Decision

A daemon's shutdown aborts nothing. An operation that is running stays open in the session's store, as
it already does when one session is stopped, and resumes when the session is next opened. A project
reopens its router and workers at boot, so a worker carries on with no person present. Any other
session carries on when somebody opens it.

Before the daemon closes a runtime it sends `Detach` for each workspace on a trusted executor, with
the scope's incarnation and attach token. If the session has calls or background executions running,
the executor remembers it as detached and answers their number. While it is detached, the death of a
waiter cancels nothing and a `Close` is refused `Detached`, which records nothing. The next `Attach`
clears the mark and rebinds the scope at the same incarnation, and recovery reads each call's row as it
does after a crash. A session with nothing running is answered zero and closes as before.

The detached set lives in the host's memory. A restarted executor has no running calls, so there is
nothing for it to remember.

## What it costs

- A person who wants a turn stopped has to abort it before stopping the daemon.
- A local session's running tool call still dies with the VM. The turn resumes and the model is told
  the call's outcome is unknown.
- A scope held this way counts against the executor's limit until its session is opened again.
- Nothing here helps when the executor itself is replaced, which ends every process on it. Those calls
  are lost, and the model is told so and carries on.
- A background program still ends as `Lost` when the next daemon recovers its record, and background
  jobs on an idle session still end with its close.
- An untrusted executor is not detached from.
