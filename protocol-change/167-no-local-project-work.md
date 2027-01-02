# protocol-change/167: a daemon that runs no project work itself

**Status**: PROPOSED 2026-12-31.
**Affects**: `loom.toml` by one key, `[project] local_work`. `projects.set_settings` and the
router's `ticket` tool gain a refusal. Nothing changes for a daemon whose file leaves the key out.
No ledger record, message between machines or Part 1 interface changes.
**Raised by**: owners whose daemon holds credentials and whose project workers run on a separate,
untrusted machine.
**Builds on**: [109](109-untrusted-executors.md) for the untrusted executor and
[149](149-workers-on-a-machine.md) for `workers_on`.

## Problem

`workers_on` moves a project's workers to another machine, and with an untrusted executor that
machine holds none of the daemon's keys. It is a setting of one project, though, and it starts at
`here`. A new project runs its workers beside the keys until somebody sets it.

Setting it does not cover the rest either. The router may open one ticket with `runs: here`. The
check and the setup command run on the daemon's machine whatever `workers_on` says, and both run
code that a worker wrote or a repository holds. An approved routine is a program that runs there
too. Each is confined by the sandbox, and an owner who chose a second machine wanted more than that.

## What was considered

### A default for `workers_on` in the file (rejected)

It would fix the first gap and none of the others. A project could still move itself back.

### Telling the router never to choose `here` (rejected)

The router reads what strangers write. An instruction is not a boundary.

### Running the check on the executor (deferred)

It is the better end state, because a refused check leaves nobody to verify the work. It needs the
template and its caches to exist on the other machine, which 149 also left out. Until then an
owner who refuses local work has no check, and every finished ticket waits for a person.

## Decision

`local_work` is `allowed`, the default, or `refused`. With `refused`:

- A worker whose place is this machine is failed at once, with the reason on its ticket. It is not
  tried again, because the file does not change while the daemon runs.
- The router's `ticket` tool refuses `runs: here` before a ticket exists.
- `projects.set_settings` refuses to hold a `check`, a `setup` or `workers_on = here`. Giving a held
  value back is allowed. A value that a ledger already holds is not run.
- A file that says `refused` and also names a `check` or a `setup` is refused at start, so that
  nobody believes a check runs that does not.
- No session is built for a routine or a worker whose session is on this machine
  ([172](172-routines-on-another-machine.md) gives a routine a place elsewhere). This is
  judged where sessions are built, so a path that forgot to ask is refused there too.

The key is read from the file alone. No command, page or router can change it.

## What it costs

The daemon still runs Git here, in its sandbox: it cuts each clone, bundles it, and unpacks the
commits that come back with object checks on and hooks off. So its machine still needs a working
sandbox. The router and an ordinary session that the owner opens are not project work and are not
affected.
