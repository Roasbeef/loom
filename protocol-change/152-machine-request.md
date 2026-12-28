# 152 — an agent asks for a second machine

## The problem

A session's owner can attach a second machine with `/machine`
(protocol-change/150). The model cannot: its tools gain `on` whether or not
a machine is attached, and a call that names one is refused until the owner
has typed the command. A thread that finds it needs files or commands on the
owner's laptop can only say so in prose and wait to be understood.

## What was considered

- A grant on the approval path (a new `Grant` variant). The approval cards
  already exist, but a grant widens one sandbox policy for one call, and an
  attachment is a session setting that outlives the call. It would change a
  frozen vocabulary to carry something that is not a policy.
- Letting the model attach by itself. The machine is the owner's, and
  `/machine` is owner-only for that reason.
- An ask (protocol-change/119) that the daemon acts on.

## The decision

A session offered a second machine gets one more tool,
`request_machine {machine, workspace, why}`. It records an ordinary ask with
one yes-or-no question, routed to the owner, and ends the run as `ask` does.
The record's `content` gains an optional `machine` object,
`{executor, workspace}`. Every client already draws and answers an ask, so
none of them changes.

Only the owner may answer yes; an Operator member may still say no. A yes
writes the attachment cell in the same commit that marks the ask answered,
and the usual answer prompt tells the model, which then passes `on`.

## What it costs

`core/attention.Ask` gains a field, so every constructor of it changes. A
record without a request encodes as it did before. The model supplies the
workspace name and may guess it wrongly; the first routed call then fails
with the executor's words, and the model can ask again. A project's router
and workers are offered no second machine, so they get no tool.
