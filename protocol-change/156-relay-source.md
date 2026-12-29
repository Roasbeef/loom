# protocol-change/156: a relay names who wrote each message

**Status**: PROPOSED 2026-12-28.
**Affects**: `loom.toml` by a second kind of `[[project.source]]`, `relay`, and by
`[[project.rule]] source`, which may name one; the control protocol by one
command, `projects.relay`, which is the first project command a member may be
allowed. The ledger's events, records and snapshot do not change. No Part 1
interface changes.
**Raised by**: an owner who wants a project reachable from a room where several
people and agents write.
**Builds on**: [106](106-project-mode.md).

## Problem

A project's engine knows five classes of sender: the owner, a listed person, a
listed bot, a failed check and everybody else. Only the GitHub source uses the
last four. The other way in, `projects.post`, records everything as the owner's,
because it was built for the owner's own client.

A program that carries messages from a chat channel or a forum has only that
way. It must hold the owner's credential, and whatever anybody writes in the room
arrives as the owner's word: explicit work, admitted in every mode, with no name
on it. A worker can't tell who asked, and the owner can't say that one person may
start work and another may not.

## What was considered

### A sender field on `projects.post` (rejected)

It is the smallest change, and it leaves the program holding a credential that
can post as the owner by leaving the field out. The command would also mean two
things, one of them the owner speaking.

### One source for each service (rejected)

GitHub's source polls, because the daemon can hold GitHub's credentials and read
its pages. Every chat service would need its own client, credentials and format
in the daemon. A relay outside it needs one command, and the daemon learns
nothing about where the message was written.

### Each person in the room a member of the daemon (left for later)

A member has a credential, so the daemon would know the writer and would not
have to believe anyone. It asks every person and agent in a room to enrol, and
the messages still arrive through one program. A relay does not stand in the way
of it.

### Letting the relay say the class (rejected)

The relay would send `person` or `bot` with the name. Then the owner's lists live
in the relay's configuration, and a fault there makes a stranger a person. The
relay sends a name, and the owner's file says what the name is worth.

## Decision

**A table.** `[[project.source]]` with `kind = "relay"` has a `name`, the
`workspace` of the one project it delivers to, the lists `allow` and `bots`, the
agent's own `account` there, and optionally `principal`, the one member that may
deliver. The name is 1 to 24 lowercase letters, digits and hyphens, and may not
be one the project writes under itself. There may be eight. A project sees only
the relays bound to its workspace, and only their rules.

**A command.** `projects.relay` carries `project`, `source`, `request_id`,
`thread`, `sender`, `addressed` and `text`, all required. It replies
`{"trigger","repeated"}` as `projects.post` does.

**The class comes from the lists.** A name in `allow` is a person, one in `bots`
is a bot, and any other is unlisted: recorded, and delivered to nobody unless a
rule admits it. `account` is dropped. Names are compared exactly. The rest is the
gate that GitHub's messages pass: a person who addressed the agent is explicit,
and inferred work needs a rule in `auto` with a current verdict. The class is
never the owner, also when the owner's credential delivers, and `owner` is not a
name a sender may have.

**A relay stays in its own names.** A message is the trigger
`r~<source>~<request_id>` on the thread `r~<source>~<thread>`. No other source
writes a `~` there, so a relay cannot take a post's id or write into the thread of
a GitHub issue that a ticket follows.

**A name belongs to a source.** `bob` in a room need not be GitHub's `bob`. The
engine already read a name that way when it compared tickets, and did not when it
asked whether a message follows up on the sender's own ticket. A ticket opened
from a room also follows the thread of its pull request, so that question now
compares the source too.

**Who may deliver.** The owner's credential may, and the one member that the
table's `principal` names. That member needs no session, and every other project
command still refuses it. A member that may not deliver is answered `forbidden`
whether or not the project or the relay exists. The owner is told what is wrong.

**Sending again is safe.** A relay sends a message until it is answered. One the
project has is `repeated`, writes nothing and keeps its first text. The project
remembers a decided message's id after its text is dropped, for the newest 20000.
`unavailable` means to send it again, and `bad_request` means not to.

## What it costs

- The daemon believes the relay about the writer, the thread and `addressed`. A
  relay that lies can speak as anyone on its own lists, and as nobody else. The
  owner limits this by whom they list.
- An agent belongs in `bots`. One in `allow` can give explicit work, so a text it
  was tricked into writing could too.
- Nothing travels back. The router's reply to a relayed message is a draft on the
  board, as for every thread that is not GitHub's. A relay that can carry replies
  is a change of its own, because it sends text out of the machine
  ([157](157-relay-outbox.md)).
- `workspace` must equal the project's own path. A path that names it another way
  binds the relay to no project, and the owner's delivery is told so.
- A change to the table needs a restart, as for the GitHub source. A project's own
  settings do not cover it.
- A listed person who follows up without addressing the agent, on another source
  than the one their ticket was opened from, is now inferred there.
- A ticket's id carries `~` escaped, so the branch of relayed work has a long name.
