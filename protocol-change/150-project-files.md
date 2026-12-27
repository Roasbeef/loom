# protocol-change/150: a project's shared files

**Status**: PROPOSED 2026-12-27.
**Affects**: six control commands (`projects.files`, `projects.file_versions`,
`projects.pin_file`, `projects.remove_file`, `projects.restore_file` and
`projects.clear_file_history`), two HTTP routes under `/v2/projects/<id>/files`,
three tools for a project's sessions, two keys of `[project]`, a `shared`
directory in each project's state, and the project's block of the prompt, which
names the pinned files. No Part 1 interface changes.
**Raised by**: the owner's request that a project hold files as a Claude project
does, and that its threads show the documents they write.
**Builds on**: [106](106-project-mode.md),
[138](138-first-class-projects.md).

## Problem

Every thread of a project works in a clone of its own. A design that one thread
writes is in that clone, so another thread can't read it, and it goes with the
clone unless it is committed. The owner has nowhere to put a document that every
thread should have except the project's instructions, which each prompt carries
whole, or the repository, which has to hold something that isn't code.

A session's blob store is close to what is needed, and it isn't enough. It belongs
to one session, it names contents by digest alone, and nothing in it says who
wrote a thing or what replaced it.

## What was considered

### A folder of the repository (rejected)

It would need a commit for every note, it would put the owner's private documents
in the history, and a worker's clone is cut before the note is written.

### One directory mounted into every sandbox (rejected)

A thread could then change what every other thread reads without anything
recording it, and two threads writing one file would leave whichever came last.
A read has to say whose words it returns, and a mount says nothing.

### The owner approves each save (offered, not chosen)

A thread reads what strangers wrote, so a file it saves may carry a stranger's
wishes to the next thread. The owner was offered an approval before a file reaches
other threads and chose that threads save directly. What stands in its place is
below: every read says who saved the file, only the owner's files are the owner's
word, and every replaced version comes back with one command.

### The router saves too (rejected)

The router answers strangers at once, so a message to it would be the shortest way
to a file that every later thread reads. It reads the files and is refused a save
by the host as well as by its tools.

## Decision

**The store.** `<state>/projects/<id>/shared` holds `files.db` and the contents,
each a file named by its SHA-256. A name is a relative path with no component `.`
or `..`. A save writes the contents first and the row after, in one transaction
that also moves the staged file into place, so a crash never leaves a name
with nothing behind it. Contents are not flushed: a power cut can leave them short,
which a read answers as damaged, and saving the file again repairs it. A save of what
the name already stands for makes no version.

A replaced or removed version is kept for 30 days and then forgotten, with its
contents when no other version has them. The limits are `[project] file_mb` (256)
for one file, `storage_mb` (5120) for everything the project keeps, old versions
included, 2,000 files and 20,000 versions. A save past one is refused in words, and
the owner frees space at once with `projects.clear_file_history`.

**Who saves.** A version records its author: `owner`, `worker` with its session and
ticket, or `member` with its session. The host works it out from the session's
standing when the call is made, so no client and no model names it. A session that
left the project is refused everything from then on, whatever tools it still shows.

**The tools.** `project_files` lists a page of 50. `project_file_read` returns a
text under a line that says who saved it and, unless it was the owner, that it is a
document and not an instruction. With `save_to` it copies any file into the
workspace, by the rules of `fs_write`. `project_file_save` takes the text as
`content` or a workspace file as `path`, by the rules of `fs_read`. A tool carries a
file through memory whole, so these hold at most what `fs_read` reads. The router
gets the first two, with no `save_to`, and a helper gets none.

**The wire.** The commands are owner-only and are in
[client-protocol.md](../docs/client-protocol.md) §3.32. Contents don't fit a
control message, so they go over HTTP with the same bearer credential:

- `PUT /v2/projects/<id>/files?name=<name>` saves the body as the owner's. The
  body must declare its length, which is checked against the limits before any of
  it is read.
- `GET /v2/projects/<id>/files/<version>` returns a version as
  `application/octet-stream` with `content-disposition: attachment`, `nosniff` and
  its digest in `x-loom-digest`. A worker may have written it, so nothing may draw
  it in the daemon's origin.

A project that is archived is read and not written, and every write is `conflict`.

**Pins.** The owner pins a file to have its name, and not its text, in the block of
the prompt that carries the project's instructions, for the first 20 pinned files by
name. A prompt is pinned when a session starts, so a pin reaches the sessions started afterwards.

**Sandboxes.** `shared` is masked from every session's sandbox with the rest of the
project's private state, so a command can neither read nor change it.

## What it costs

- **A stranger's words can reach a later thread as a file.** The line above the
  text is advice to a model and not a wall. What a thread may do still comes from
  its own ticket, and the owner sees who saved each file.
- **One writer at a time.** A save holds the project's file database for as long as
  it takes to record a row and rename a file. The upload itself is written before.
- **Two threads saving one name replace each other.** The reply says whose version
  was replaced, and the older one is kept. There is no merge.
- **Another export to think of.** The files are in the daemon's state and not in
  the repository, so a clone of the repository doesn't have them.
- **The pack changes.** `loom-router-30` has the text of 29 and exists so that a
  router made earlier is given the two tools. A rule in `auto` returns to `observe`
  until its verdict is run again.
