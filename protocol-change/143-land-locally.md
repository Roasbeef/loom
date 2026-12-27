# protocol-change/143: finished work can be put on a branch of the owner's repository

**Status**: PROPOSED 2026-12-27.
**Affects**: the control protocol by one new command, `projects.land`; the
board's ticket record by `landed` and by one new word in `actions`; the project
ledger by one host record. No Part 1 interface changes.
**Raised by**: the owner's requests that a project not be centred on GitHub, and
that it work for a directory with no GitHub repository attached.
**Builds on**: [106](106-project-mode.md) ("Done means verified", and the rule
that a worker never writes the owner's repository).

## Problem

A ticket's work ends as a commit in the project's private host repository. The
one way out of there is `projects.publish`, which pushes to a GitHub remote and
opens a pull request. A project with no remote, a remote that is not GitHub or
no `gh` can have its work checked and vouched for, and its owner then has
nothing to merge. An owner who has all three and only wants to read the work
first has to publish it to do so.

## What was considered

### A third value for the `publish` setting (rejected for now)

`publish = "branch"` could put every verified commit on a local branch without
being asked. It writes the owner's repository at times the owner did not choose,
and it makes the two ways out exclude each other, when an owner may well land a
ticket, read it and then publish it. A setting can still be added over the
command.

### Merging into the branch the owner is on (rejected)

It is one step fewer, and it changes files under an owner who may be in the
middle of something. It can also conflict, and a conflict needs a person at a
working tree.

### Printing a `git fetch` command (rejected)

The host repository is masked from every session and its place is the daemon's
business. An owner on the web page has no shell beside it.

## Decision

1. `projects.land {project, ticket}` puts the ticket's current commit on the
   branch `project/<ticket>` of the owner's own repository, and replies
   `{ticket, branch, commit}`. It is the owner's command alone. No tool a model
   holds reaches it.
2. It asks nothing of the ticket but a commit the host has taken in. The check,
   the mandate, the ticket's end and the `publish` setting are not consulted,
   because nothing leaves the machine and a branch can be deleted. Every client
   says what the check had made of the commit.
3. **The checkout does not change.** Git refuses to fetch into a branch that is
   checked out in the main checkout or in any linked worktree, and that refusal
   is the answer. The owner's hooks do not run, no tag or `FETCH_HEAD` is
   written, and the sandbox may write the Git directory and no file beside it.
4. **Nothing of the owner's is lost.** The fetch is never forced. A branch that
   holds a commit the work does not build on is refused in words that say what to
   do. Landing the commit a branch is already at answers the same as the first
   time.
5. The ledger records `landed` with the ticket, commit, branch, principal and
   time, and the board's ticket carries the latest as `landed: {branch, commit,
   at_ms}`. `actions` lists `land` for a ticket with a commit. It is a word of the
   host's and not of the engine's, because it changes nothing the engine holds.

## What it costs

106 says the host reads the owner's repository and never writes it. It now writes
one ref and the objects under it, when the owner asks. `project_repo.land` is the
only place that does.

A landed ticket stays open. The host does not watch the owner's branches, so the
owner closes the ticket after merging.

The branch holds a worker's commit, and a check may not have passed on it.
Looking at it with `git log` or `git diff` runs nothing. Checking it out and
building it is as safe as doing so with any contributor's branch.
