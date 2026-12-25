# protocol-change/138: a project is a place to work, with a name, instructions and sessions

**Status**: PROPOSED 2026-12-24.
**Affects**: the control protocol's `projects.*` commands by six new commands and
new members on `projects.list` and `projects.create`; `sessions.create` by an
optional `project` member; the record of a listed session by an optional
`project` member; the catalogue, which moves to version 26 and gains two tables;
the default prompt pack by one instruction origin. No Part 1 interface changes,
and no ledger record changes.
**Raised by**: the owner's request that projects in Loom be first class, as good
as Claude's Projects, in the daemon and in the desktop app.
**Builds on**: [106](106-project-mode.md) (projects, routers and tickets),
[133](133-session-worktree.md) (an optional member of `sessions.create`).

## Problem

A project today is a router and its tickets, bound to one repository. That is
the part Claude's Projects lack. What a person expects of a project is missing:

- It has no name. The one given at creation is spent on the router session's
  label, and no reply returns it.
- It has no instructions of its own. Guidance comes from files in the
  repository, so what a person wants said in one project has to be committed.
- An ordinary session cannot belong to it. Only the router and the ticket
  workers do, so the conversations a person has about the work are elsewhere.
- It cannot be archived through any command, although the catalogue has the
  state, and a project whose actor is down vanishes from the list.

## What was considered

### Membership derived from the workspace (rejected)

Every session in the project's folder could count as a member. It needs no
table, and existing sessions would appear at once. It was rejected because a
person could not keep a session out, or bring one in from a second repository
that the same work touches, and because it would change the prompt of sessions
nobody put in a project.

### Details as ledger settings (rejected)

`projects.set_settings` already holds values per project with a revision. The
ledger is owned by the project's actor, and a worker's builder runs while that
actor waits for it, so a builder cannot read instructions from there. The
catalogue is readable in the registry's turn, and it still answers for a project
whose actor is down or archived.

### A second kind of project with no repository (deferred)

Claude's Projects need no folder. Here a project keeps its one workspace,
because the router, the check and the publish step all need one. Sessions may
join from any folder, which covers work that spans repositories.

## Decision

### The model

A project is a workspace, a router with its tickets, and now also:

| Part | Rule |
|---|---|
| `name` | One line, 1 to 256 bytes. A project that was never named reads as the last component of its workspace path. |
| `description` | At most 2048 bytes, for people. No model reads it. |
| `instructions` | At most 16384 bytes, on any number of lines. Carried in the prompt of every session of the project: members, workers and the router. |
| `revision` | Counts the changes to those three. A write echoes the one it read. |
| members | Ordinary sessions a person put in the project. A session is in at most one project, and may work in any folder. |
| `state` | `active` or `archived`. |

A session's prompt is pinned when the session first starts, so changed
instructions reach sessions started afterwards, and joining a project does not
rewrite the prompt of a session that has already run. Membership changes no
tool, jail, approval, model or memory scope.

### Commands

All are owner-only, as the rest of `projects.*` is.

| Command | Read | Body | Reply body |
|---|---|---|---|
| `projects.get` | yes | `project` | the project record |
| `projects.update` | no | `project`, `revision`, and any of `name`, `description`, `instructions` | the project record |
| `projects.archive` | no | `project` | the project record |
| `projects.restore` | no | `project` | the project record |
| `projects.add_session` | no | `project`, `session` | `{project, session}` |
| `projects.remove_session` | no | `project`, `session` | `{project, session}` |

The project record:

```json
{"id":"p-0123456789ab","name":"loom","description":"","instructions":"",
 "revision":0,"state":"active","running":true,"workspace":"/src/loom",
 "router_session":"0198...","created_ms":1767312000000,
 "session_count":1,"sessions":[{"session":"0198...","added_ms":1767312000000}]}
```

`sessions` holds the newest 200 members, newest first, and `session_count` counts
them all. The bounds keep the record inside the daemon's 60,000-byte reply frame. The router and the workers are not
in it: they are on the board. A client joins it with `sessions.list` for titles
and activity.

- `projects.update` with a `revision` that is not the current one is `conflict`
  and writes nothing. A member left out is unchanged. An empty `description` or
  `instructions` clears it, and an empty `name` is `bad_request`.
- `projects.archive` is `bad_request`, in words, while a ticket is still being
  worked. Otherwise it stops the project's actor and its router. Members are
  untouched. An archived project takes no posts and no new members, and its
  board answers `not_found`. A project whose actor is down is judged by its
  ledger; one whose ledger cannot be read, or whose actor cannot be started, is
  archived all the same. Archiving an archived project replies its record.
  `projects.restore` starts it again from its ledger.
- `projects.add_session` moves a session that is a member elsewhere. A router
  or a worker is `bad_request`: its place is the project's to decide. Adding a
  member again changes nothing. `projects.remove_session` of a session that is
  not a member of that project is `not_found`.

### Members on existing records

- `projects.list` rows gain `name`, `description`, `state`, `running`,
  `created_ms`, `session_count` and `needs_person`. `session_count` is always
  sent, zero included, so a client can take its presence as the sign that the
  daemon knows membership. `needs_person` is how many tickets wait on a person,
  counted by the engine's own rule (`stage.needs_person`), so a client groups
  projects by it and derives nothing from stage words. The list now includes an active project
  whose actor is down, with `running: false` and empty `counts`. Its body takes
  an optional `state`, `active` by default or `archived`.
- `projects.create` replies `state` beside its three members, `active` or
  `archived`. An archived project is answered as it is and not started, so a
  client that finds `archived` says so and names the way to restore it. A
  daemon from before this change sends no `state`. The `name` it already takes becomes the
  project's own when the call makes the project. Creating over a workspace that
  has one still answers the one it has, unchanged. A client that wants a
  description or instructions sends `projects.update` next.
- `sessions.create` gains an optional `project`. The session is a member before
  it first opens, so its first prompt carries the instructions. An unknown or
  archived project is `bad_request`, and no session is made. The reply carries
  the `project` member below when the session joined. An older daemon ignores
  the member it does not know, so the reply is how a client learns which it was.
- A listed session that is a member gains `project`, the project's id. It carries
  no `standing`. A third kind of `standing` was considered and rejected: a client
  leaves a session with a standing out of the list a person picks a conversation
  from, and the released terminal does so on the member's presence, so it would
  have hidden every session a person put in a project.

### The prompt

Instructions are rendered as one more `<instructions>` block,
`origin=project path=project:<id>`, after the operator's file and the
workspace's files and before the approved rules. The pack says what the marker
means: the operator wrote it for this project, it is standing guidance, and it
does not outrank what the pack says above it.

## Not in this change

**A conversation with the router.** A person can post to a project
(`projects.post`) and the router can answer in at most a hundred words, but the
answer is a draft on the board keyed by the message, and a question that needs
no work has no good outcome: the router accepts it as a ticket or ignores it.
Claude's Projects are a conversation with a coordinator that also starts work.
Bringing that here changes what the router is told and how its answers are kept,
under the rulings that stand: routing stays typed, no router text reaches a
worker, and the router holds no tool that runs anything. It is the next change,
with its own proposal, and it adds to this API without altering it.

**A time of last use on a listed project.** No stored value is honest. A
resident session renews its writer lease in its file, so the file's time says
that a session is open and not that anyone used it, and the router is always
resident. A client sorts by the activity it reads.

**Project files.** These are Claude's project knowledge, and follow the conversation. They need
a decision about how a jailed session reads them, and no name is reserved for
them here so that a client does not build on one.

## What it costs

A daemon older than catalogue version 26 refuses the catalogue, as with every
version. The default pack's version moves by one, so new sessions miss the
provider's prompt cache once. Deleting a session also deletes its membership row,
which is one more statement on that path.

## Addendum: a project's model profile (2026-12-25)

**Affects**: `projects.create` by one optional body field and one reply member, and the home's project
capability (`web_view/home.Projects`, `client/daemon/ui_projects.Feed`) by one argument of `create`.
No new command, no catalogue version and no Part 1 interface.

**The problem.** A session is created on a `[profiles.<name>]` table when its owner asks (076). A
project's router was always registered with none, so only `[roles]` decided a new project's models.

**What was considered.**

- *A `profile` column on the project.* Rejected: the router's registration already stores one, and
  `profile_set` (082) changes it, so a second copy would disagree after the first switch.
- *The router alone.* Rejected: a profile is a whole set of roles, with `router` for the router and
  `main` for its workers. A project made on `codex` whose tickets ran on the default roles would
  surprise the person who chose it. A person who wants only another router sets the `router` role
  of the profile.
- *A profile in `projects.update`.* Left out: `profile_set` on the router's session already does it.

**The decision.**

- `projects.create` takes `profile`, judged as `sessions.create` judges one, before anything is
  reserved: a malformed name is `bad_request`, an undefined one is `unknown_profile`, and a file that
  cannot be read is `unusable_configuration`. Absent is the `[roles]` default, as before.
- The reply gains `profile`, the name the project is on or `null`. Creating over a workspace that has
  a project still answers that project unchanged, so its `profile` may not be the one asked for. An
  older daemon ignores the field and sends no member.
- The project's profile is its router's. A worker starts on it unless its agent names a profile, and
  an agent that names only a model pins the worker's `main` role over it. A worker keeps the profile
  it was created with.
- Only the roles of the profile apply. Its sandbox, tools and approval ceiling are cleared for a
  router and a worker, as they already were.

**A fault this fixes.** Opening the router repeated its creation, and the registry refuses a repeat
that differs. After `/profile` in a router's session, or a rename of it, `projects.create` over its
workspace answered `bad_request`, and a boot or a restore left the router closed until its next offer.
A router that has run is now opened by its id. Its creation is repeated only while it is reserved, and
then with what the registration holds. A creation that was interrupted after it reserved the router is
taken over by the next one, on the profile that one names.

**What it costs.** A `/profile` in a router's session now also decides the models of workers started
afterwards, where they used `[roles]` before.
