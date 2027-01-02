# protocol-change/165: a router looks things up at an MCP server

**Status**: PROPOSED 2026-12-31.
**Affects**: `loom.toml` by one array of tables, `[[project.lookup]]`; the control protocol by two
owner-only commands, `projects.lookups` and `projects.accept_lookup`; and a project's ledger by two
host records, `lookup_seen` and `lookup_accepted`. A build from before this one refuses a ledger that
holds one of them. Nothing changes for a daemon whose file has no such table. No Part 1 interface
changes.
**Raised by**: owners whose router coordinates work that is kept in another system, such as a
tracker, and who want to ask it what waits there.
**Builds on**: [106](106-project-mode.md) for the router's fixed tools, and
[161](161-code-routines.md) for a routine, which can carry facts to the router on a schedule.

## Problem

A router has a fixed set of tools and no `code_mode`, and an MCP server's tools reach a model only
through code mode. So a router can't ask a tracker how many items wait. It can be told on a schedule:
a routine reads the tracker and says something, or a person writes a file into the project. Both
are as old as the last run, and neither answers a question nobody thought of beforehand.

The set is fixed for a reason. A router reads strangers' messages, and it reads files, starts work
and answers people. A tool that takes any text is a way to send what it has read to somebody else.
A tool whose description its server can change is a way to give the router instructions.

## What was considered

### Code mode for the router (rejected)

A program can call any tool of a server, with any arguments, and can put one server's answer into a
call to another. The router would have in one step what the fixed set keeps from it.

### Every tool of a server the owner names (rejected)

A server adds tools without asking. The owner would have approved ones that did not exist.

### Trusting `readOnlyHint` (rejected)

It is the server's own word. The protocol library also drops it today, so it can't even be used to
refuse a tool that says it writes. Whether a tool only reads is for the owner to know when they
name it, and the documentation says so.

### A form pinned in `loom.toml` (rejected)

The owner would copy a digest for every tool before the first start, and would copy it without
reading. A form that is trusted on first sight and pinned after costs nothing until it changes,
and that is the moment that needs a reader.

## Decision

**The owner names each tool, for one project.**

```toml
[[project.lookup]]
workspace = "/work/project"
server = "tracker"
tools = ["list_waiting", "find_item"]
```

`server` is an `[mcp.<name>]` of the file. The router gets `tracker_list_waiting` and
`tracker_find_item`, and no other tool of that server. A project has at most sixteen, which was eight at first. Workers, helpers and
routines get none. The router's session starts the servers named for it and no others, and needs no
code-mode toolchain for that.

**An argument can't carry much.** A tool is refused unless each of its arguments is a number, a
boolean, a choice from a list, or a text with a stated limit of at most 200 characters. A tool
whose arguments are combined or referred to, with `$ref` or `anyOf` for one, is refused too. The router sees a schema
that Loom wrote from what it read, and a call is checked against the same reading before it is sent.
This narrows what a call can carry and does not end it. Two hundred characters are enough for a
short secret, so a server should be one the owner would tell what the router knows.

**The form is pinned.** A form is the name, the description, and each argument with its description.
The first one that a project sees is written to its ledger and used. When the server shows another,
the router goes without the tool, the log says so, and `projects.lookups` shows both. The owner accepts
the new one by its digest, `loom project accept-lookup <tool> <digest>`, so what they accept is what
they read, and the router has the tool from the daemon's next start.

**An answer is somebody else's words.** It says so on its first line, and a run that asked is treated
like one that read a stranger's message: it can't set a reminder, propose a routine or start work until
it ends, unless the owner's own message is in front of it. This holds from the moment of the call,
whatever comes back. Only text is kept, up to 16 KiB. When a server can't be reached
or refuses the call, the router reads Loom's words for that. A tool that ran and failed has given an answer,
which is marked and cut like any other.

**A run asks a little.** Eight calls in one run, one at a time, ten seconds each. The project's actor
counts, so a session that is opened again in the middle of a run has no new eight. If the actor itself
starts again, the run counts as one that asked.

**One that can't be had is left out.** A server that does not start, a tool that is missing, or a name
the router already has costs that tool, and a line in the log says which and why. The session opens
without it.

## What it costs

- **A process for each named server**, for as long as the router's session is open.
- **The first form is trusted.** A server that was hostile when it was first named has its say in the
  router's list of tools. The owner chose the server.
- **Whether a tool only reads is on the owner.** Loom can't check it. A tool that writes, named here, writes
  whenever the router calls it, and a stranger's message can lead the router to call it.
- **A strict first run.** After any start of the daemon, the router's first run in a project that has used a lookup
  counts as one that asked.
- **A restart to accept a change**, and one to add a tool.
- **An answer stays in the router's conversation** and in the session's store, as any tool result does.

## What is not in it

- Tools that write. They would need the owner's word for each call.
- A lookup for a worker, a helper or a routine. A routine has `code_mode` and its own approval.
- A page in the web view for a tool that waits. The shell commands show it.
