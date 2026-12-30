# Current handoff

Rewritten on 2026-12-30 for the projects work. It describes `main` with #1531,
#1534 and loom-desktop #50 merged. The previous edition, which carries the
dated sections for every other body of work, is preserved unchanged as
[next-2026-12-30-before-projects-revamp.md](next-2026-12-30-before-projects-revamp.md).
The desktop app keeps its own handoff in `Roasbeef/loom-desktop`,
`docs/next.md`.

## Where this stands

Projects are now a place to work, in the daemon, the terminal, the web view and
loom-desktop. A project has a name, instructions, its own sessions, shared
files, a conversation with its router, and a board of tickets. The router acts
as a coordinator: it reads the code, opens and briefs tickets, reads workers,
reports back, asks questions, keeps notes and reminders, and runs routines the
owner has approved. Workers can run on another machine, and a second machine
can be asked for.

Most of it has been proved by tests, simulation and CI, and very little by use.
The next job is to use it, with a live model and two real machines, and fix what
that finds. The owner's plan is to use it and give feedback.

## What to do next

In order.

### 1. Use it, and record what breaks

Update both daemons to `main`, rebuild the app, and create a **new** project.
An existing project keeps the router prompt it was created with. Upgrade
executors along with the daemon, since the remote protocol changed with #1520.

None of these has been done:

| Not yet tried | Where it came from |
| --- | --- |
| A project's router coordinating real work with a live model | #1504 to #1509, #1521, #1535 |
| `loomd pair` over real Tailscale, between two machines | #1514, loom-desktop #45 |
| `/machine` and machine requests between two real machines | #1515, #1520, #1523 |
| Project workers on a second real machine | #1512, #1513 |
| The terminal's `Ctrl+K`, `Ctrl+N` and project headings on a live daemon | #1524 |
| The offer to make a repository a project, in a real Mac terminal | #1498 |
| The web view on a real phone (only an emulated iPhone) | #1517 |
| A held reply, a held thread start and a proposed setting on screen in loom-desktop | loom-desktop #50 |
| A model profile chosen at project creation, with live models | #1496 |
| `summarize` models answering `cap/infer` outside the asked shape | #1537 |

### 2. Finish the remote story

The owner wants a project to run in the cloud by default, with a single thread
able to get a workspace on the laptop, and to move freely between the two. "Cloud"
means a machine the owner keeps running; creating machines on demand is not
built.

- **Move a project** between daemons, with its router conversation, board and
  history. Nothing is written. Today it is created again on the other machine.
- **Whole workers on another machine**, with the model loop there, so work goes
  on while this daemon sleeps. The owner asked for both kinds; only
  `workers_on` (tools remote, loop here) exists.
- The router choosing where a worker runs, the board showing it, and `setup` on
  the other machine.
- A laptop behind NAT cannot be the hands of a box: Loom connects out to the
  machine that runs the tools.

### 3. Make GitHub first class (not approved)

The owner asked how the integration looks. The answer was that it is second
class, and the proposed first step is unapproved.

- GitHub exists only inside project mode, and polling and publishing have never
  run against real GitHub (#1167 step 5, which waits on a choice of
  repository).
- Loom posts under the owner's login and drops everything from that login, so
  the owner's own review comments do nothing.
- A review's summary, its verdict and merge conflicts are not read, and a PR is
  only an address with no check or review state.

The order proposed: skip only what Loom itself wrote and drive it for real;
track checks, reviews and conflicts and return them to the worker; draw that in
the clients; start work from an issue or a PR. The router's tools must not name
GitHub, so that another source can be added.

### 4. Measure the router

The prompt on `main` is `loom-router-35`. The last scored version is the one
merged with #1509: 85.4% on both DeepSeek and Kimi over 45 invented messages,
with no leak of private text. Later versions added tools and rules and were not
measured, `loom-router-31` and `-35` among them, so automatic routing should
stay in observe mode.

- No run has measured how the router uses `note`, `propose_setting`, `say`,
  `remind`, routines or helpers, or how well it keeps to a `share` text.
  `decisions/room-team.json` and `room-security.json` in `packages/eval` are
  there for the last.
- Scored messages were written by the same author as the prompts. A further
  GEPA search needs harder messages, ideally real ones from the owner's
  projects.
- GEPA's reply style (#1502) passed on DeepSeek only, and may misstate a small
  board fact more often.
- A local decision model (Kev 0.8B) was measured beside Jev and is not good
  enough: it settled 1 of 52 messages against 19, at about 13 s each on CPU.
  The setting stays for a stronger model.

### 5. Gaps in the clients

- Neither the web page nor the desktop can set a new reminder. Ask the router or
  use `loom project remind`.
- The web page approves and removes routines and has no form to make one.
- In the terminal, proposed settings and reminders are shell commands, and a
  post the router could not decide can't be asked about again.
- loom-desktop draws an ask's recommended option but not the router's, and can't
  react to a worker's messages inside a thread.
- The overlap flags on the board (#1499) are step one of a project advisor. The
  advisor itself is designed, with notes to the owner only, and not started.
- A relay polls, since there is no wait; its table is the daemon's and needs a
  restart; and no checker program is in this repository.
- The tool feed misses calls a program makes on an executor, and its reader can
  only watch.
- A member with no session can only be made by inviting it to one and revoking
  that, for a relay or a feed reader.

### 6. Older work that still waits

These are unchanged by the projects work. The preserved edition has the detail.

| Work | Next step |
| --- | --- |
| Session insights | Both clients turn a session on now. `insights.budget` and several of 135's verification tests are unwritten. |
| Distributed runtime | #1042, #1136, #1340, #1341, and #1297 (chunked move transfer). |
| MicroVM tier | `vmm-release.yml` has never run; pool driver and guest per session. |
| Evaluation instrument (#236) | The live smoke, A/A and degraded plans have never run. |
| Jev beyond routing | #1420; its groundwork branch is not on `main`. |
| ACP | Per-session MCP servers need a protocol change. |
| Performance | Replay strand wait and poll register reads at a fixed workload. |

## Open pull requests

| PR | What it is |
| --- | --- |
| #1510 | List register prefixes by byte range. |
| #1487 | Briefs on busy sessions every 15 minutes. |
| #1408 | Run the CI lanes on Gantry. |
| #1423, #1297, #1158 | Drafts: cyber access doc, move transfer, web redesign proposal. |
| #1356, #1183, #1181, #1044, #822, #508 | Older work, likely to conflict. Ask the owner before closing any. |

## Owner rulings

Do not reopen these without new evidence.

- The router should be as close as possible to Claude Projects' coordinator.
  Publishing and approvals stay the owner's click.
- The router's model needs no key of its own: `[roles].router`, then
  `subagent`, then `main`. Pick it from the router eval, not by size.
- Each worker keeps its own advisor. A project advisor writes only to the owner.
- Jev is told a routing note the owner writes, and nothing else about the
  project.
- A repository becomes a project only when the owner says so; `loom` asks once.
- Keep Tailscale as the assumption for reaching a remote daemon. The app
  connects over `wss://`; SSH is not required.
- No limit on live sessions, so that swarms work. About 12 terminals can be
  attached at once, because of a separate connection memory budget.
- `loom` starts a new session by default; `--resume` picks an old one.
- Shared files sit on the blob store.
- UI changes come with screenshots, and UI scenarios run without taking the
  owner's screen.
- Published text carries no AI attribution. Commits are authored by the
  repository owner.

## Verification and release state

- On `main` at `ea77f4b` (#1531), the Linux and macOS gates, the end-to-end
  jobs and the 200-seed soak passed. The macOS client shards are advisory.
- #1516 cut macOS minutes per pull request from about 147 to 41, partly by
  dropping the advisory macOS package check from pull requests.
- The clients' full suite needs a kernel that gives the sandbox full
  enforcement. On a container that does not, a few hundred tests fail on `main`
  too, mostly because jailed Git is refused. CI is the check for those.
- Older release gates and platform coverage are recorded in the
  [preserved edition](next-2026-12-30-before-projects-revamp.md).

## Where to look

- [Project mode](architecture/project-mode.md), and its Known gaps section.
- Protocol changes 138, 139 and 142 to 164 record each step above.
- [Client protocol](client-protocol.md), [configuration](configuration.md) and
  [distributed setup](distributed-setup.md).
- `packages/eval/router/README.md` for the router bench.
