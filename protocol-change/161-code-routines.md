# protocol-change/161: code routines

**Status**: PROPOSED 2026-12-30.
**Affects**: five owner-only commands, `projects.routines`, `projects.routine`,
`projects.create_routine`, `projects.settle_routine` and `projects.drop_routine`; the
router's tool `routine`; a session standing `Routine`; six host records, `routine`,
`routine_approved`, `routine_dropped`, `routine_started`, `routine_ended` and
`routine_told`; and a field `routines` in a ledger snapshot. No Part 1 interface changes.
**Raised by**: the owner, who wants a schedule to run a program and not a prompt.
**Builds on**: [106](106-project-mode.md), [159](159-reminders-for-the-owner.md).

## Problem

A reminder is the only thing a project repeats, and each firing is a turn of the router's
model. Most of what is worth repeating is mechanical: fetch a list, compare it with the last
one, stop if nothing changed. That costs a model run each time, gives a different answer
each time, and the router can't do it anyway, because it has no `code_mode` and no `bash`.

Loom already runs a model's programs in a jail, and such a program can start agents. What is
missing is a program that runs without a model asking for it.

## What was considered

### `code_mode` for the router (rejected)

The router reads what strangers write and may not run anything
(`project_standing.tool_ceiling`). A schedule would not change that.

### The program run by the project's actor, outside any session (rejected)

A check runs that way (`run_check`). A program is more than a command: its agents need a
strand to be children of, its notes need a store, and its budget, its abort and its recovery
after a crash all hang on an operation. Each would be a second copy of what a session has.

### A session whose model is told to run the program (rejected)

It pays for a model on every firing, and the model could run something else.

### Approval by the router, or approval of a file's name (rejected)

A file can change after it was read. What is approved is the text itself.

## Decision

**A routine** has a name, a program, a gap of 15 minutes to 30 days between runs, a limit of
1 to 15 minutes for one run, the hosts its jail may reach and whether it may start agents.
None of the six ever changes. Another program is another routine and needs its own approval.

**Who may make one.** The owner makes one with `projects.create_routine`, and that is the
approval. The router's tool `routine` only proposes: nothing runs until the owner has
answered with `projects.settle_routine`. The rule of 159 holds, so a run that has read
somebody else's message proposes nothing. At most five proposals wait, and a project has at
most twenty routines. A program that does not parse, or that names foreign code, is refused
before anybody has to read it. So is one with a tab, a carriage return or an invisible character,
because the page that shows a program removes those and would not show what runs.
`projects.routine` gives the owner the program they are about to approve.

**A run** takes place in a session of the routine's own, whose workspace is a directory that
the daemon makes for it. The first is at once, so the owner sees it work, and the gap is
counted from the start of one run to the start of the next. A run that is due while the last
one still goes, while its session is being stopped, or while what it said has not reached
the router, waits. Two
routines of a project run at the same time and no more. While the router's token ceiling is
reached none starts.

**No model.** The routine's own strand has no model. Where a session asks its provider for
the next answer, this one is given the approved program as a single `code_mode` call, and
after its result an end. So the program is vetted, built, jailed, budgeted, recorded and
aborted as any program is, and there is no request to a provider. Only the project's own
message starts it: words from anywhere else are answered with one fixed line.

**The jail.** It writes to its own directory and reads that and the project's folder. It has
no network but the hosts that were approved, and none at all where `[tools] network` is
`off`. A refused call asks nobody, because nobody is there. Without permission to start
agents the strand has none of the `agent_*` tools that do, so `cap/strand` is refused.

**State.** The directory and the session's notes (`cap/notes`) stay from one run to the
next. Before each run the daemon writes `run.json` there: `project` (the folder), `run` (a
number that grows), `now_ms` and `last_ms`, which is null the first time.

**What it says.** A program that ends with nothing, with an empty text or with `null` said
nothing, and nobody is told. A program that ends with a text, or with an object whose `tell`
is one, wakes the router with it, cut at 4000 characters. Any other value is a failure. The text is recorded first and is
sent when the router is free, once. It arrives under the source `routine` and is somebody
else's words, since a program may pass on what a stranger wrote: the router's run that reads
it may not set a reminder, start a thread or propose anything.

**When it goes wrong.** A run that is refused, does not build, fails, or runs past its limit
is a failure. Five in a row stop the routine, and the router is told once so that the owner
hears of it. `projects.settle_routine` with `approve` starts it again. A run that a restart
or a full daemon cut short is `lost`, which is not the program's fault and does not count.
The routine runs again when it is next due.

## What it costs

- A session per routine, open only while the program runs. It counts against the daemon's
  sessions, and a run that finds no place is `lost`.
- Nothing counts the tokens a routine's agents use. `[project] token_ceiling` is read and
  has no consumer yet, so the owner's guards are the flag for agents, the gap and the limit.
- The owner approves a program by reading it. What it does with an approved host, and what
  the agents it starts do, is theirs to judge. Agents run on the owner's models.
- A program may use the MCP servers the owner configured, which are outside the jail, and may
  read what `cap/peer` serves. The imports at its head name both.
- A daemon that stops after a message was recorded as told and before it was sent loses it,
  as with a reminder.
- A build from before this one refuses a ledger with one of the records.
- A program's text is in the ledger and in the session's transcript, so it should hold no
  secret.
