# protocol-change/174: a handover may publish what no check vouched for

**Status**: PROPOSED 2027-01-02.
**Affects**: `[[project.handover]]` by one key, `unchecked`, and the project's stored events by one,
`published_unchecked`. No wire message or Part 1 interface changes.
**Raised by**: an owner whose daemon reads what strangers write, runs no project work beside itself
and wants a finished fix to arrive as a draft.
**Builds on**: [167](167-no-local-project-work.md), [169](169-limited-rules.md) and
[170](170-publishing-through-a-server.md).

## Problem

With `local_work = "refused"` a project has no check, so every ticket waits for a person to publish it
(170). A handover's server opens a draft in a private repository, runs nothing and merges nothing.
The owner reads the draft anyway, and the wait before it exists adds a step and no reading.

## Considered

### Telling the host who may publish by naming a person (rejected)

The record would say that somebody published what nobody saw.

### A check that always passes (rejected)

The ledger would call the work verified.

## Decision

```toml
[[project.handover]]
workspace = "/work/app"
server = "forge"
tool = "open_draft_pull_request"
unchecked = "publish"          # the default is "hold"
```

When an idle worker's commit would be checked and the project names no check, the host records
`published_unchecked` and publishes it. The engine takes it only for a ticket in progress and for the
commit a check was asked of, so a change to a protected path still waits for a person. The ledger and
the pull request say that no check ran and no person published it. `[project].publish` still has to be
`pull_request`. A project with a check is unaffected.

## What it costs

- **Inferred work leaves the machine without a person**, against 106 and 169, for a project that says
  so. A worker that a stranger's words steered can put what it read, as code, on a branch of that
  repository. The server is what keeps that harmless: a private repository, a draft, no workflow run.
  Loom can't check any of the three.
- Every commit a worker rests at is handed over, work in progress included. The same key makes later
  ones update the same draft.
- A build from before this one refuses a ledger with the event in it, and a file with the key.

## Tests

`engine_test`: the publish, another commit, a protected path. `project_host_test`: the host hands the
commit over and the body says that nobody read it. `project_handover_test`: the key.
