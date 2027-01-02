# protocol-change/172: routines run on another machine

**Status**: PROPOSED 2027-01-01.
**Affects**: `StateApply` between machines gains a field, `ground`, and the version in `Attach` goes
from 9 to 10, so an orchestrator and its executors are updated together. A routine's session may be
on an executor. `projects.create_routine`, `projects.settle_routine` and the router's `routine` tool
gain a refusal. Nothing changes for a daemon whose file leaves `local_work` out, and no ledger record
or Part 1 interface changes.
**Raised by**: owners whose daemon runs no project work itself and who want routines all the same.
**Builds on**: [161](161-code-routines.md) for routines, [149](149-workers-on-a-machine.md) for
`workers_on` and [167](167-no-local-project-work.md) for `local_work`.

## Problem

With `local_work = "refused"` a routine cannot run at all. The owner approves a program, every run
of it fails, and after five it is stopped. 167 refused it because the program would run beside the
daemon's keys. The machine the workers use has no keys, and until now nothing sent a routine there.

Such a routine still has to keep what it saves. A program that reads its last result from a file is
worth little if the file is gone by the next run, or after either machine restarts.

## Considered

### Running a routine on the daemon's machine as an exception (rejected)

An approved program reads what strangers wrote. That is what 167 keeps away from the keys.

### A new tree for every run (rejected)

It is the simplest and it loses the routine's files. Copying them back to the daemon after a run
would be a second store with limits and failures of its own.

### A directory outside the repository on the executor (rejected)

An executor gives a session one of its registered workspaces and nothing else, which is what keeps an
untrusted link small. A second kind of place would need its own grant, cleanup and masks.

### Approved hosts on the executor (deferred)

An attach tells the executor to give a session its whole network or none
([148](148-seat-network.md)). The whole network is more than the owner approved.

## Decision

**Where a routine runs.** Here, as before, while `local_work` is `allowed`. When it is `refused`, at
the project's `workers_on`. The place is fixed by the first run, because the routine's files are
there. Another value of `workers_on` moves the routines that have not run yet.

**One tree for its whole life.** The routine has one session and one worktree there. The tree is both
the routine's directory and the project's folder, so `project` in `run.json` is `.`. The
session is opened for a run and stopped after it. The tree stays on the executor's disk, so a restart of
either machine changes nothing.

**The project's commits.** Before each run the tree is set to the commit that the owner's checkout is
at. Only what came after the last commit sent is sent, because a store of states keeps each for seven
days and holds 1 GiB. The daemon notes that commit beside the directory a routine here would have.
The whole history goes when there is no note, when the checkout moved back, when the
tree has commits of its own, and when the executor no longer has the earlier one.

**`ground`.** `StateApply` has refused a tree with changes in it, which is right for a worker's first turn.
`clean` is that rule. `kept` leaves the files the session added and sets the repository's own files
to the commit's. Only a routine asks for it, and the executor holds it to the session's own branch.

**`run.json`.** The daemon cannot write on the executor. The facts are in the message that
starts the run, and the strand saves them with an `fs_write` call before it runs the program.
A run whose facts cannot be saved ends as failed.

**No network.** A routine there has none, whatever its machine allows other sessions. A routine that
names hosts is refused when it is proposed and when it is approved, and so is any routine of a
project that has no `workers_on`. The refusal says which.

## What it costs

- The two ends must be the same build. One of version 9 and one of version 10 refuse each other at
  the attach and name both versions.
- A file the program commits in its tree goes with that commit at the next run. The files it only
  writes stay. So does one that the repository ignores.
- A file that the program adds is replaced when the project gains one of the same name.
- An edit to one of the repository's own files stays until the project's next commit, because a run
  with nothing new to send does not touch the tree.
- A routine that needs a host cannot run for such a project.
- Whoever holds the executor's machine can change a routine's files and its result. What a routine
  says is somebody else's words to the router already.
- Losing the executor's disk loses what the routine saved. The next run starts from a
  new tree with no files of its own.

## Tests

`state_apply_test` for the two kinds of ground, `project_remote_test` for a tree that follows the
project over a real executor host, `routine_script_test` for the order of the two calls,
`project_routine_host_test` for the place and the refusals, and `state_wire_test` and
`untrusted_codec_test` for the message. No shipped test starts two daemons and a routine.
