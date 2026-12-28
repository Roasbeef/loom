# protocol-change/148: a session tells its executor how much less it is allowed

**Status**: PROPOSED 2026-12-27.
**Affects**: the remote node vocabulary of [078](078-distributed-runtime.md) by one
owner message and its answer (`remote/protocol` version 7 to 8), and the untrusted
link's wire of [109](109-untrusted-executors.md) by one callback and one answer. No
Part 1 interface and no client control command changes.
**Raised by**: the owner's request that a project's workers can run on other
machines.
**Builds on**: [106](106-project-mode.md) (a worker's jail is derived from its
Mandate) and 078 (an executor builds the workspace plane from its own
configuration).

## Problem

A project's worker runs in a jail derived from its Mandate. A worker started by
somebody other than the owner has no network. That jail is a policy on the machine
that owns the project.

A session whose tools run on an executor does not use that policy. The executor
builds its own, from its own workspace and its own `[tools]` table, and that table's
network is on unless its owner turned it off. Nothing in the attach says that this
session must have less. If a worker ran there today, a stranger's message would get
it a shell with a network.

## What was considered

**A field on `Attach`.** `Attach` keeps one shape across versions, so that an older
host answers `VersionMismatch` and does not crash on a term it cannot match. The MCP
plan and the commit author already travel in messages sent after that check.

**The whole policy.** The orchestrator could send its `SandboxPolicy`. Its paths name
another machine, and an executor would have to decide which of them to believe. A
policy from outside is also something that can widen. The limit names no path and
cannot.

**A limit on each call.** `Authority` travels with every `Run`, but the language
servers, background programs and evolution read the plane's policy and not a call's.
The limit belongs where all of them get their policy.

## Decision

While it builds a scope's plane, after the version check, the executor asks the
session's owner port `AskConfinement`. The answer is one of two words:

| Answer | Meaning |
|---|---|
| `MachinePolicy` | The session runs under the executor's own policy, as every session did before. |
| `NoNetwork` | The session's tools reach no network, whatever the executor allows others. |

- **It only narrows.** Neither answer carries a value the executor adds to its policy.
- **Silence is a refusal.** An owner that does not answer, or whose link is lost,
  fails the build. The next attach asks again. An executor never picks the wider
  policy because it heard nothing.
- **It is fixed for the plane's life**, as a ticket's Mandate is fixed when it opens.
- **The orchestrator checks.** The census has always carried the plane's policy. A
  session that sent `NoNetwork` refuses an attach whose census shows a network, and
  closes the scope. This catches an executor that kept a plane from another build. It
  can't catch one that lies.
- **On the untrusted link** the callback is `confinement` and its answer is one of the
  words `machine_policy` and `no_network`, or an error. A word a build does not know is
  corruption.

A project's worker with no network and a project's router send `NoNetwork`. Every
other session sends `MachinePolicy`. The tools a worker may name, and where its
approval requests go, are enforced on the orchestrator and do not travel.

## Cost

Every executor must be upgraded with its orchestrators, as for each earlier version:
an attach from version 8 to version 7 is refused with `VersionMismatch`. That refusal
is also what keeps a confined session off an executor that would not ask.

One more round trip is added to each scope build.

## Verification

`executor_plane_test` builds two real planes on a machine whose network is on and
compares the policies each reports. `identity_wire_test` shows that an owner which
never sends the limits gets no plane. `untrusted_codec_test` covers the wire, and
`project_jail_test` which seats send which word.
