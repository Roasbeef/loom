# 150 — A second machine beside a session's workspace

## The problem

A session has one workspace, chosen when it starts. An owner whose daemon
runs on a cloud box wants a thread there to also read files and run commands on
their laptop, without moving the conversation or giving up the cloud checkout.
Moving the session or starting another one answers neither.

## What was considered

- **A helper session on the laptop** that the thread asks. It reuses what
  exists, but the thread never sees the laptop's files and every request costs a
  second model turn.
- **Separate tools** (`mac_bash`, `mac_fs_read`). Routing is trivial, and the
  tool list grows with every machine.
- **An argument on the existing tools.** Chosen.

## The decision

The owner attaches one configured executor and one of its workspaces to a
session, with `set_config` `{"machine": {"executor", "workspace"}}` and detaches
it with `{"machine": null}`. The terminal and web command is
`/machine <executor> <workspace>` and `/machine off`. Only the session's owner
may set it.

`bash`, `grep`, `fs_read`, `fs_write` and `fs_edit` take an optional `on`
argument naming a configured executor. A call without it is unchanged. A call
with it runs through the executor protocol of 078 and 109, against a scope of
its own whose record is kept under
`client/remote/scope/alongside/<executor>`. `bash` there always runs in the
foreground. The scope is opened by the first call and closed with the session.

Nothing approved on the session's own machine carries over. The stored grants
and directory additions are not sent, and a refusal that would raise an
approval is settled as refused.

`on` is offered only to a session that works on the daemon's own machine, on a
daemon with at least one executor configured, and never to a project's router
or workers.

## What it costs

- The five tool schemas gain a property on such daemons, so their prompts
  differ from a daemon with no executor.
- A call on the second machine that needs more than the executor's own policy
  fails; there is no way to approve it yet.
- A background job, `code_mode` and `working_directory` cannot run there.
- A session moved to another orchestrator keeps the attachment cell. The
  receiver refuses the call if it has no executor of that name.
