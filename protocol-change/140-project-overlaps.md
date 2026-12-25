# protocol-change/140: the board says which tickets change the same files

**Status**: PROPOSED 2026-12-25.
**Affects**: the control protocol by one new field, `overlaps`, on page zero of
`projects.board`. No command is added, the project ledger gains nothing, and no
Part 1 interface changes.
**Raised by**: the owner's question whether an advisor could watch a project's
workers as a whole. This is that idea's first step, and has no model in it.
**Builds on**: [106](106-project-mode.md) (clones, the host repository, the
board).

## Problem

Each worker has a clone of its own and sees no other. Two of them can rewrite
one file, each pass the project's check, and each reach the owner as finished
work. The owner learns that they conflict when the second pull request refuses
to merge. A worker can't find out sooner, because its jail has no way to read
another clone, and the router reads no diff.

The daemon could always have told. It takes each ticket's commit into the
project's own `host.git` when the worker stops, so every commit it would need to
compare is already in one repository that it alone writes.

## What was considered

### Recording each ticket's changed paths in the ledger (rejected)

The host reads a commit's paths when it takes the commit in, and could keep
them. But a finding can be made again from the commits, so a record would only
save Git calls, and an older daemon would refuse a ledger that holds a tag it
does not know. It would also cover no ticket from before the change.

### Watching the clones while workers write (rejected)

It would tell sooner, and would read files that are half written in
repositories the workers control. A commit that `intake` accepted has been
through the object checks already.

### Telling the workers (rejected here)

A message to a worker is an effect, and a ruling of 106 is that a worker hears
from its own ticket only. The finding is for the owner, who may stop one ticket,
merge one first or do nothing.

## Decision

The project actor compares the latest commits of its open tickets whenever that
set of commits changes, and again after ten minutes when a ticket could not be
read. `project/overlap` decides both. The comparison runs in a task beside the
actor: one `git diff --name-only` for each commit, from where it left the base,
and one `git merge-tree --write-tree` for each pair that shares a path. It
compares at most 40 tickets, newest first, and tries at most 20 merges.

`projects.board` carries the result on page zero:

```json
{"overlaps":{
  "pairs":[{
    "tickets":[{"id":"t-b","title":"Rename the session table"},
               {"id":"t-a","title":"Fix the session sweep"}],
    "files":["src/session/store.gleam"],
    "file_count":1,
    "merge":"conflict"}],
  "total":1,
  "unread":0}}
```

- `pairs` holds at most ten, those that conflict first. `total` counts them all.
- `files` names at most three. Each is one line of at most 80 characters, cut
  from the front with `…`. `file_count` counts them all.
- `merge` is `clean`, `conflict` or `unknown`. `unknown` covers a merge that
  could not be tried, as with a Git older than 2.38.
- The host tries at most 20 merges in one comparison, for the pairs that share
  the most files. The merge of any other pair is `unknown`.
- `unread` counts the tickets whose commit was not compared: Git could not list
  its files, or more than 40 tickets were open. It is there so that no
  mention of a ticket is not read as a clean answer.

The field is `null` on later pages. It is held in memory and moves no ledger
sequence, so **`revision` does not change when it does**: a client takes
`overlaps` from every read, as it does `sources` and a rule's running verdict.

File names and titles are external text and are drawn as text.

## What it costs

A finding comes when a worker stops, not while it types. Two workers in one file
at this moment are not seen until both have committed and come to rest.

`merge-tree` writes the trees and files it merges into `host.git` as objects no
ref names. They are small, and Git's own clean-up may remove them.

The comparison uses the host's one sandboxed Git at a time, as intake does. In a
repository where a diff takes seconds, a commit may wait behind it for its turn.

A path in common is not always a problem: two tickets may each add a line to a
changelog. The board says whether Git can merge the pair, and draws only a
conflict as something to act on. It does not say whether two changes that merge
also work together.

## Compatibility

An older client ignores the field. An older daemon sends none, and a client
reads that as nothing to report. The ledger is untouched, so a project can move
between daemons with and without this in either direction.
