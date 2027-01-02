# protocol-change/173: a router runs programs of its own

**Status**: PROPOSED 2027-01-02.
**Affects**: a project's router gains one tool, `run_program`, and its prompt pack goes from
`loom-router-41` to `loom-router-42`. A project may have one more session, kept under the routine id
`program`. No command, ledger record, message between machines or Part 1 interface changes.
**Raised by**: owners who found that their router can read a hundred files and count nothing.
**Builds on**: [161](161-code-routines.md) for a session that runs a program with no model and
[172](172-routines-on-another-machine.md) for running it on another machine.

## Problem

A worker can write a program and read what it reports. A router can't. It answers a question that
takes counting or comparing by reading file after file, or opens a ticket for what is no work.

[142](142-router-reads-the-code.md), [161](161-code-routines.md) and
[165](165-router-lookups.md) each refused it `code_mode`, and the reason holds. A router reads what
strangers write. A program in its session would run beside the daemon's keys, and a capability that
no tool stands for, such as a call of an MCP server with any arguments, is let through.

Since 172 there is a place that has neither: a routine's session, which may be on another machine.

## Considered

### `code_mode` in the router's session with a narrower seam (rejected)

It needs a list of what to refuse, and each capability added later would have to be added to it. The
jail would also be on the machine that holds the keys, which `local_work = "refused"` exists to
prevent.

### The name `code_mode` for the new tool (rejected)

It was built first and a test found the fault. A session runs `code_mode` wherever its workspace is,
and it finds the tool by its name. A router that held the name ran its programs in its own session,
whatever was registered under it: one started a helper and asked a model a question. The ceiling that
keeps the name from a router stays as it is.

### A worker for each question (rejected)

It works today and costs a ticket, a worktree and a model's run.

### Showing the owner each program first, as for a routine (rejected)

A routine runs for months with nobody looking, and may be approved for hosts and agents. This program
runs once, has neither, and is written by what may already open a ticket whose worker writes and runs
programs.

## Decision

**The tool.** `run_program` takes a whole Gleam program and how long it may run: two minutes if
nothing is said, five at most. With `module` in place of a program it answers that module's
functions and runs nothing.

**Where it runs.** In a session of its own, as a run of a routine with no hosts and no agents, where
the project's routines run: here, or at `workers_on` when `local_work` is `refused`. It is refused
when there is no such place. None of the router's tools, its conversation, its keys and its lookups
are there, and there is no network. What it may do is what `project_standing.routine_tools` names.

**What comes back.** What a `code_mode` call would have shown, up to 16,000 characters, with the
compiler's words when it did not build. From the moment it asks, the router's run counts as one that
has read somebody else's words, as after a lookup (165).

**One directory.** The programs of a project share a session, a directory and a worktree, so one can
leave a file for the next. They run one at a time. The next waits until the session of the one before has
closed, because a session runs the program it was built with.

**Nothing is recorded in the ledger.** A restart ends the tool call that waits. The program, its
end and its report are in the conversation of the session that ran it and in the router's.

**Leaving it out.** `[tools] disabled = ["run_program"]` keeps it from every router of a daemon, and
taking the line out gives it back at the next start.

## What it costs

- What the router writes into a program goes to the machine that runs it, which may be the one the
  owner trusts less. The prompt tells it to write no private words there. Nothing enforces that, and
  the same is true of a ticket's text today.
- The program sees the project's files as of the owner's last commit when it runs elsewhere, and not the
  tickets, the board, the shared files or what a lookup answered.
- Somebody who can talk a router into something can talk it into a program. It reaches what a worker
  reaches, without the network. It can use the machine for five minutes, and leave a file that misleads a later program.
- Nothing cleans up the files that programs leave. What Loom builds for a program is removed when it
  ends. What the program wrote stays until another removes it or the disk is lost.
- Opening the session and building the program take time on every call, about as long as a
  routine's do.
- The new words in the prompt have not been measured against the old.

## Tests

`project_program_test` has the order of a late end, a stop and the next request.
`project_routine_host_test` drives the actor: the answer, one at a time, a caller that is gone, a
program that hangs and the refusals. `a_router_runs_programs_of_its_own_apart_from_itself_test` has a
scripted router run three real programs in real jails: one tries the project's files, an agent and a
model's answer and gets none, one reads what the first left, and one does not compile.
