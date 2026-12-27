# protocol-change/144: the router reads a ticket's conversation and its diff

**Status**: PROPOSED 2026-12-27.
**Affects**: the grammar of the router's `project_read` tool by three resources,
and the router's prompt pack. No control command, ledger record or Part 1
interface changes.
**Raised by**: the owner's request that the router be as capable as the
coordinator of a Claude project, with one session that reads everything.
**Builds on**: [142](142-router-reads-the-code.md), whose first step this
follows.

## Problem

The router can say that a ticket is working or waiting on a review. It can't say
what the worker found, why it chose one fix over another, or what the commit
changes, because all of that is in the worker's session and in a commit the
router never sees. An owner who asks "how is the retry fix going?" gets the
board's word for it, and opens the session to find out.

The router also has no way to list a directory. `fs_read` refuses one, so a file
is found by `grep` or not at all.

## What was considered

### Asking the running session (rejected)

The daemon already asks a resident session for its timeline and its spans. A
ticket that waits for a person has a session that is saved and not running, and
that is the ticket an owner most often asks about. Opening it to read it would
start a runtime and take a worker's place.

### Copying each conversation into the ledger (rejected)

The ledger would hold every worker's words twice, and retention would have to
clean both.

### Showing tool output (rejected for now)

What a command printed is the largest part of a session and the part most likely
to hold something private from the machine it ran on. A page says which command
ran and whether it failed.

## Decision

Three resources join `project_read`:

| Resource | What it answers |
|---|---|
| `conversation:ID`, `conversation:ID:N` | The newest page of the ticket's newest session, or the page before the place `N` that a page gave as `earlier`. |
| `diff:ID`, `diff:ID:PATH` | The files the ticket's commit changes with their line counts and the start of the patch, or the patch of one file. |
| `files`, `files:DIRECTORY` | The names in a directory of the owner's repository at its current commit. |

**A conversation** is the main strand's own branch: what a person or a message
said, what the worker said, and one line for each tool call with how it ended.
The model's reasoning, a tool's output and the frames the harness writes are left
out. A page is at most 24,000 bytes of words from at most 120 records, and one
message at most 4,000 characters. It is read from the session's file, with no
writer lease and with the file's identity checked against the catalogue's
(`sqlite.scan_strand_at`), so a saved session stays closed and a running one is
not held up.

**A diff** is read from the project's host repository, which holds only commits
the host took in, against the base it last fetched. The worker's clone is not
touched. A list holds 200 files and a patch 24,000 bytes, and both say what they
left out. No diff driver or text converter runs, and the path is matched as
written.

**A path** is relative to the repository. One that starts at the root or holds
`..` is refused when the call is parsed. What is left goes to Git as a literal
name inside a commit, and never to the filesystem.

None of the three runs in the project's actor. The actor finds the session or
the commit and hands the tool call a read to perform, so a slow Git command holds
up the router's turn and not the project.

## What it costs

- **More hostile text reaches the router.** A worker reads what strangers wrote
  and repeats it, and its conversation holds the messages it was given. Each page
  of a conversation or a diff says that it is evidence and no instruction. The
  note helps the model and is not the protection. That is what the tools allow:
  a ticket's authority comes from the message it was opened for, and nothing the
  router reads can widen it.
- **More private text is behind the router's replies.** With `github_replies` at
  its default the owner reads each reply before it is posted. An owner who sets
  it to `allowed` lets a router that has read every ticket answer the people on
  the allow list by itself, and that was already true of the code.
- **The pack changes again.** `loom-router-25` says when to read a ticket and that
  a worker's claim is only a claim. Like 24 it is unmeasured.
