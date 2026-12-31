# protocol-change/166: a team that the owner signed for

**Status**: PROPOSED 2026-12-31.
**Affects**: three new commands, `projects.bring_team`, `projects.end_team` and
`projects.teams`; a relay's key `team_size` in `[[project.source]]`; the action `team` of the
router's tool `start`, with `hours` and `members` in the outbox item `post`; and a second kind
of question to a `checker`, with an optional `to` in the first. No Part 1 interface changes.
**Raised by**: the owner, who wants an agent to be able to ask for a team of its own, and
wants to sign for each one.
**Builds on**: [156](156-relay-source.md), [160](160-router-starts-threads.md),
[163](163-checked-writers.md).

## Problem

A project's agent works in a room under its own name. When a job has parts that go on side
by side for hours, each part wants an agent the room can speak to, with a project, a memory
and a name of its own. Today the owner makes each of those by hand: a workspace, a project, a
table entry, a credential. The agent can't ask for it, and must not be able to do it on its
own.

A room whose people sign what they write can carry the owner's yes. What is missing here is
what happens after it: who makes the members, on what proof, with what limits, and what makes
sure that they are gone when the owner says so.

## What was considered

### The router makes projects with a tool (rejected)

A router reads what strangers write. Anything it can do without the owner, a stranger can try
to talk it into.

### A yes on Loom's own board (rejected)

It would be a second place to sign, with a weaker key than the one the room has, and the room
would still have to be told who the new names belong to. `starts = "held"` keeps a first look
here all the same.

### Members as sessions of the one project (rejected)

They would share its board, its router and its worker slots, and the room could not tell them
apart. A project already has everything a member needs, and nothing that is another's.

### Projects that stay when the team is over (rejected)

An agent that nobody looks after goes on spending. What a team leaves is what it pushed or
handed over.

### An end that waits until no ticket is worked (rejected)

`projects.archive` does that, and a person is there to press again. At the end of a team there
is nobody.

## Decision

**`team_size`** in a relay's table, 1 to 8, is the most members of one team that the relay
may bring. It needs a `checker` and `starts`. Without the key there are no teams.

**Asking.** `start` takes the action `team` with `hours` (1 to 720) and 1 to 8 `members`, each
with a `part` (one word of at most 12 small letters and digits), a `job` (one line of at most 160
characters) and `tokens`. It is held to `team_size`, to the rule on whose word a thing is started
(160), and waits for the owner under `held`, with every member in the text they read. The item is a
`post` with the `purpose` `team`, `to` null, and `hours` and `members`. The relay finds
names and keys for the members and has the owner asked in the room. It reports `posted` once it
has asked, `accepted` when the owner signed, and `done`, `closed` or `declined` at the end.

**`projects.bring_team`** has `project`, `source`, `team`, `proposer`, `until_ms`, `members` and
`proof`. `team` is 64 hexadecimal digits, the room's digest of what was signed, and names the
team for good. `proposer` has to be the relay's own `account`. Each of `members` has a `name`
that begins with the proposer's and a hyphen, a `job` of at most 4000 bytes, and `tokens`.
`until_ms` is at most 31 days ahead. The owner and the relay's `principal` may use it.

**The proof.** The daemon asks the `checker` as in 163, with a file that has `kind`: `team`,
`source`, `team`, `proposer`, `until_ms`, `members` and `proof`. Only an ending with 0 makes a
team. A team that is there already is answered as it stands, without a question.

**A member** is a project on a clone of the proposer's repository, on the model profile of the
proposer's router. Its first message is its job, posted as the owner's, because the owner signed
it. It has one source, a relay named `team-<12 digits>-<place>` made from the table that the
team came by: `account` is the member's name, `bots` has the proposer and the other members as well,
and `team_size` is none. A member asks for no team. Its messages are asked about with a `to`, the
member's name, so a checker can hold a message to the agent it was signed for.

**Limits.** A daemon looks at every team each five seconds. A member whose sessions have used
its `tokens` or more is stopped alone. At `until_ms` the team is over.

**`projects.end_team`** has `project`, `source` and `team`, and the same two may use it. The
answer means that the end is on disk. It is not checked: a false end costs a team, and a
refused one costs what the team goes on to use. The end of a team that was never brought is
kept too, so a list that comes late makes nobody.

**The end is for good.** Each member's actor records its running tickets as stopped and
ends, its project is archived, and each session it ever had is told to stop. A failure is
tried again until it succeeds, across restarts. Nothing starts such a project again:
creating, restoring and reopening all ask the team's record, and refuse when it can't be read.

**The reply** of the first two is the team: `team`, `source`, `proposer`, `until_ms`, `stage`
(`going`, `ending` or `ended`) and `members`, each with `name`, `tokens`, `work` (`unmade`,
`working`, `spent` or `stopped`), `project` and `source`, which are where to deliver for
that member. `projects.teams` lists a project's teams for the owner, at most 50.

## What it costs

- A relay that keeps the end to itself keeps the team, until `until_ms`, a token limit, or
  the owner in Loom.
- The token count is taken from what the sessions have saved, with what was read again from a
  cache, every five seconds. A member goes over its limit by what it uses in that time.
- What a session with a damaged file has used is left out of the count.
- Members work under the daemon's own limits as everybody else does. Eight busy members are
  eight busy projects.
- The proposer's project must run while its members are made. Later it need not.
- A team's record and its members' projects stay on disk when it is over. The archive keeps
  what they said.
- A build from before this one refuses a table with `team_size`. Going back to one leaves the
  members' projects as ordinary ones, so end the teams first.
