# ADR-024: a Claude agent stands as a model

**Status**: accepted · **Date**: 2026-12-31 · **Spec ref**: §1.5

## The question

Anthropic lets a Claude plan be used by its own agent program and by programs
that drive that agent, and not by a plain HTTP client of the Messages API. The
agent can be driven over the Agent Client Protocol (ACP). ACP is a protocol for
whole agents, though: the program has its own loop, its own tools and its own
instructions, and Loom has all three already. The question is where such a
program fits.

## What was considered

**A session whose agent is the program.** Loom would show its work and give it a
directory. Everything Loom does between a model and its tools would be gone:
the broker, approvals, the durable record of each call, code mode, subagents,
compaction and the choice of another model halfway through.

**A provider that is the program.** Loom keeps the loop. The program is asked for
one reply at a time, and its own tools are switched off.

## Decision

**The program is a provider, under the `claude-agent` dialect.** Loom's tools are
offered to it through a tool server on the loopback interface, which only holds
calls. When Claude calls a tool, the reply Loom is reading ends there, as it
would from the Messages API. Loom runs the call through its broker like any
other and sends the result in its next request, and the bridge gives that result
to the call that waits.

**The reply is the model's own stream.** The program can repeat every event of
the Messages API as it arrives. Those go to the existing Anthropic adapter, so
token counts, thinking and stop reasons are read and not rebuilt.

**Loom's record is the only record.** A running agent is used for a request only
if the whole conversation in the request is the one that agent holds. Otherwise
a new agent is started and given the conversation as text. No request ever
depends on an agent still being there.

[The architecture page](../architecture/claude-agent.md) has the mechanics.

## What it costs

- The program runs outside the jail, as the daemon's user. Its own tools,
  settings files, hooks and memory are off, and it refuses every permission
  request that is not for one of Loom's tools, so no model-written code runs in
  it. It is still a program the operator chooses to trust, and it needs a
  network path to Anthropic.
- An agent that is replaced starts again from text. Claude loses the thinking of
  its earlier replies, and the first request reads the conversation without the
  prompt cache.
- Each agent is a process of about 240 MB, and starts in about a second.
- The program adds a line that names itself, a short note on the machine and the
  date, and a request for a title.
- The bridge depends on extensions of one agent program, not only on ACP. A
  release that drops them breaks the dialect, and the end-to-end tests can be
  run against a real program to find out.
