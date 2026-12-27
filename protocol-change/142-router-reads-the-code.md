# protocol-change/142: the router reads the code, and its words to strangers wait

**Status**: PROPOSED 2026-12-27.
**Affects**: the tools, sandbox and prompt pack of a project's router; the
control protocol by one new command, `projects.settle_reply`, and one additive
field of `projects.board`, `held`; what the host does with a router's reply to a
GitHub thread. No ledger event, ledger record or Part 1 interface changes.
**Raised by**: the owner's request that the router be as capable as the
coordinator of a Claude project, and their choice that one session have the
powers and read strangers' messages too.
**Builds on**: [106](106-project-mode.md) (the router and its rulings),
[138](138-first-class-projects.md) and [139](139-project-conversation.md) (the
router answers its owner).

## Problem

A router holds `route`, `project_read` and `reply`. It can say that a ticket
waits on a review. It can't say how the retry loop works, or which part of the
repository a bug report is about, because it has never seen the repository. An
owner who asks gets "I can't see the code", and the only way to an answer is a
ticket and a worker.

106 kept it that way on purpose. The router reads text from anyone who can
comment on the repository, and it could reply to them with nobody in between. A
session that reads private data, reads hostile text and can speak outward will
leak the data as soon as somebody asks it well. 106 removed the private data.

This is the first of six steps. The later ones give the router briefs, messages
to workers, a turn when a worker reports, and memory. Each has a proposal of its
own.

## What was considered

### Two sessions, one that reads code and one that reads strangers (rejected by the owner)

A coordinator the owner talks to would hold the powers, and today's router would
go on reading strangers. Nothing hostile would reach the session that knows the
code. The owner chose one session, because two would each know half of the
project, and knew that hostile text would then reach it.

### Keep posting replies, and filter them (rejected)

A filter would look for code in the router's words before they are posted. It
would have to recognise a secret written backwards, or spelled as a poem.

### Giving the router `bash` in a read-only jail (rejected)

It could run `git log` and the project's own tools. A `bash` that reads hostile
text is a much larger thing to be sure of than two tools that open files, and
`codemode/tool_gate` lets a capability with no matching tool proceed, so the
same argument keeps `code_mode` out.

## Decision

### Four built-in tools

A router keeps `fs_read`, `grep`, `agent_spawn` and `agent_wait` from its
session's registry, beside its three project tools
(`project_standing.router_builtins`). The seven are its ceiling, which no
`set_config` can pass. `bash`, `code_mode`, every tool that writes and every
extension stay unregistered. An extension's tool that has taken a built-in's name is
not used in its place.

It reads its own workspace and nothing else. An owner's session reads the whole
host by default, and a router's base policy is narrowed to the workspace with
no network (`serve.router_sandbox`). A refused read is refused in band: a
router's refusals ask nobody, so a stranger's message can't make it put an
approval in front of the owner.

A **helper** is a child strand that answers one question. It holds `fs_read` and
`grep`. The router's own tools are withheld from it
(`agency.Config.withheld`), so it routes nothing, replies to nobody and starts no
helper. A router runs at most four at once, one deep, and never on another
orchestrator.

### A reply to a stranger waits for the owner

A reply to a GitHub thread is still written to the ledger and its queue, and the
queue row is held at a time no scan reaches. The board's first page lists it:

```json
{"held":[{"key":"000000000007:gh-c-201","to":"#12","purpose":"clarify",
  "text":"Which one?","queued_ms":1767312000000}]}
```

`projects.settle_reply` takes `project`, `key` and `ruling`, which is `send` or
`discard`. It is the owner's alone, and no tool reaches it. `send` makes the row
due, and the post goes out through the path that existed, with its marker and
its retries. It is refused while the project's `publish` is `off`, and the reply
goes on waiting. A key that no longer waits is refused, so asking twice posts
once. A post that fails five times waits for the owner again.

The row's own time is the state, so a restart changes nothing and there is no
new ledger record. Every reply waits, and not only one written after the router
opened a file, because the router's session is long-lived and what it read last
week is still in it.

`loom project replies`, `send` and `discard` are the terminal's way to them, and
`loom project board` says when any wait. The project pages of the terminal and
the web view follow with the next step.

### An existing router is brought up to date

A session's prompt and tools are written when it is first opened, so before this
a project kept the router it was made with. When a router's session opens and its
pinned pack is not `project_packs.router_version`, the host gives the strand the
registered tools and drops the pinned prompt in one write, and the render that
follows pins the new one (`serve.renew_router`). A router whose prompt an
operator fixed keeps it. Every later change to the pack reaches existing projects
the same way, so it must change the version.

### The turn may be longer

A router's turn now holds the reading. Its deadline moves from two minutes to
fifteen, which is longer than a helper's ten. The end of the router's run still
ends the turn at once. The end of a helper's run, and an end that the Agency
turned into "wait for your helper", no longer do.

## What it costs

- **A clarifying question reaches a stranger when the owner sends it.** With
  `publish` on, it used to go out by itself.
- **Hostile text shares a session with the code.** What it can do with it is
  bounded by the tools: it can choose what the router reads, where a message
  goes, and what the owner is told. It can't reach a network, a file outside the
  repository, an approval, or a stranger's thread. Two texts of the router's do
  leave when a worker's work is published: the ticket's title, which is the pull
  request's and is short, and nothing else.
- **The pack is unmeasured.** `loom-router-24` keeps the routing rules of 23 and
  adds what the router may read. It has not been run through
  `packages/eval/router`, which needs model keys. It is part of a verdict's pin,
  so a rule in `auto` returns to `observe` until its verdict is run again.
- **A question costs more.** Reading files and helpers are model tokens, spent
  where a refusal used to be.

## Addendum: replies to people on the allow list

Every reply waits for the owner, and a project whose owner answers ten colleagues
a day clicks Send ten times. A ninth key a project holds, `github_replies`, says
what happens. `held` is the default and is the rule above. `allowed` posts a reply
to somebody on the project's allow list without waiting, and holds the rest.

Four conditions are read when the reply is written: the key is `allowed`,
publishing is on, the sender is a person and not a program, and their login is in
the allow list in force at that moment. An empty list names nobody. So taking a
login off the list holds the next reply to them, even one that answers a message
from before.

The list says who may ask, and not who is watching. A reply goes to a thread that
others may read, and the router that wrote it has read the project's code and
strangers' messages. That is why the key is off until the owner sets it, why the
web page says it beside the button, and why `loom.toml` has no such key: one line
in a file would open every project on the machine.

`projects.settle_reply` had no client. The terminal's project page now shows each
waiting reply whole on a page of its own (`w`, then `y`, `d` or `s`), and the web
page has a section above the tickets.
