# protocol-change/168: publishing through a server's tool

**Status**: PROPOSED 2026-12-31.
**Affects**: `loom.toml` by one array of tables, `[[project.handover]]`. Nothing changes for a
project without one. No ledger record, wire message or Part 1 interface changes.
**Raised by**: an owner whose daemon runs in a cluster, reads what strangers write, and has nobody's
GitHub credentials.
**Builds on**: [106](106-project-mode.md) for publishing, [165](165-router-lookups.md) for a project's
use of an MCP server and [167](167-no-local-project-work.md) for a daemon that runs no project work.

## Problem

A ticket is published with `git push` and `gh`, with the credentials of the person whose machine the
daemon runs on. That suits a laptop. In a cluster there is no such person. Publishing there means
putting a key that can push to a repository next to the router and next to everything a stranger can
get the router to read.

Such an owner often runs a service that has the key already and can check what it pushes.

## What was considered

### A write key in the daemon's environment (rejected)

It can push any commit to any branch. Branch rules on the server narrow that and are easy to forget.

### A proxy that takes `git push` (rejected)

The service would have to speak Git's protocol, and it would receive the worker's own objects,
messages and authors.

### Letting the router call the tool (rejected)

A router acts on what strangers write. Publishing follows from a ticket's state, which the engine
decides, and no model is asked.

## Decision

```toml
[[project.handover]]
workspace = "/work/app"
server = "forge"               # an [mcp.<name>] of this file
tool = "open_draft_pull_request"
```

A ticket of that project is published by one call of that tool. When it is published is decided as
before: after a passing check with `[project].publish` on, or by a person. The host makes the call,
with these arguments:

| Argument | Meaning |
| --- | --- |
| `repository` | `owner/name`, from the URL pinned when the project was created. |
| `key` | The project and the ticket. The same for every publish of the ticket. |
| `base` | The commit the work starts from. |
| `tree` | The id of the tree that the work leads to. |
| `diff` | The change from `base`, with binary files and modes, for `git apply`. At most 200,000 bytes. |
| `title` | The ticket's title, cleaned as before. |
| `summary` | The body, built from the ledger as before. |

The tool answers `{"number": .., "url": ..}`. The server is expected to apply the diff to `base`, to
refuse when the result isn't `tree`, and to find its earlier pull request by `key`.

- **The commit isn't sent.** The server commits a tree that it built and named itself. No message,
  author or object of a worker's reaches it.
- **There is no way back to the daemon's own credentials.** When the tool fails, the ticket waits.
- **A failure to reach the server is tried again,** as a failed push is. A refusal goes to a person, with
  the server's reason cut to 300 bytes on one line.
- **The link people see is built from the number.** An answer that names another repository is refused.
- **The client is started for the call and stopped after it.** A publish belongs to no session, and the
  server's secret is read when it is needed.

## What it costs

- Several commits of a worker become one.
- A change that is larger than the limit, or in a file that is neither UTF-8 nor binary to Git, is
  left for a person to push.
- The daemon still reads GitHub through `gh` where it has it. Without it, reviews and check runs of the
  pull request don't come back to the ticket.
- With `local_work = "refused"` a project has no check, so a person publishes each ticket.

## Verification

`project_handover_test`: a real commit is taken apart and put together again in a clone that lacks it,
and the tree is the same; settings that shape a diff change nothing; a large change and a remote that
isn't on GitHub send nothing; answers that name another repository are refused; and the table's errors.
