# protocol-change/155: a project's router and workers may ask for a machine

**Status**: PROPOSED 2026-12-28.
**Affects**: the remote node vocabulary of [078](078-distributed-runtime.md):
`Confinement` gains `WorkspaceOnly` and `remote/protocol` moves from 8 to 9, and the
untrusted link gains the word `workspace_only`. The router's tools gain
`request_machine`, and its pack becomes `loom-router-32`. No Part 1 interface
changes.
**Raised by**: the owner, who wants a project that runs in the cloud to be able to
reach their laptop.
**Builds on**: [148](148-session-confinement.md), [150](150-second-machine.md),
[153](153-machine-request.md).

## Problem

[150](150-second-machine.md) offers no second machine to a project's router or
workers, because their limits are enforced by the orchestrator's sandbox and the
other machine builds its own.

## What was considered

- **The owner's own tickets only, and no router.** Recommended to the owner, who
  chose to include the router.
- **Checking paths on the orchestrator before a call is sent.** A link on the
  other machine would walk past it. The limit belongs where the policy is built,
  as 148 found for the network.
- **Sending the whole policy.** Rejected in 148 for reasons that still hold.

## Decision

Who is offered a second machine:

| Session | Offered | What the other machine is told |
|---|---|---|
| Ordinary, or a project member | yes | `MachinePolicy` |
| Worker, the owner's own ticket | yes | as its `[tools]` table says, as in 148 |
| Worker, a ticket a rule opened | no | |
| Router | yes | `WorkspaceOnly` |

A worker whose ticket a rule opened is refused even when the rule grants
approvals: a stranger's message must not be able to make it ask for the owner's
machine.

`WorkspaceOnly` is no network, and a read scope of the attached workspace alone,
whatever the executor's `[workspaces]` table says. The orchestrator refuses a plane
that reports a network or reads the whole machine. Mounts the executor's owner
wrote down are kept, as they are for a router's own seat.

The router reads with `fs_read` and `grep`, the two of its tools that travel. It has
no tool that writes or runs a program, there or here. Its helpers hold the same two
tools and are not given `request_machine`.

Nothing is attached without the owner's yes, and only the owner can give it. The
question for a router says that it is the router and that it reads other people's
messages.

## What it costs

- A router reads strangers. A yes lets whatever steers it read that workspace,
  secrets in untracked files included. The replies' own rules against disclosing
  anything read are the guard, and they are instructions to a model, not a wall.
- Every executor must be upgraded with its orchestrators: an attach from version 9
  to version 8 is refused with `VersionMismatch`.
- A worker on another machine (149) is still offered no second one.
- What a worker changes on the second machine is not part of its ticket's commit.
- An existing router gets the tool when the new pack reseats it, and only on a
  daemon that has a second machine configured at that moment.
- No real model has asked yet, and no two real machines have been tried.
