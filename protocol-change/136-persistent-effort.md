# Protocol 136: persistent reasoning on Astra

**Status:** Proposed. **Affects:** strand configuration, provider routing,
run checkpoints, tool materialization and optional operation limits.

## Problem

Fixed effort describes one inference. A task that needs several attempts or
must wait for another process needs a time budget and a way to suspend work
without holding a helper. Automatically resampling after a final answer
would create an extra request even when the task is done.

## Decision

Store `persistent` in `strand.config` and carry `ThinkingPersistent` through
routing for `gpt-6.3-astra`. For Codex subscription, translate to `disabled`
at the [wire boundary](https://github.com/openai/codex/blob/24f95b8ce11b58453b2fc93c0c27e16b8a881034/codex-rs/protocol/src/openai_models/reasoning_effort.rs).
The main strand supplies time and a rolling 86,400-second planning window.
At the next inference after 43,200 seconds, renew from now. This follows
[Codex's model catalogue](https://github.com/openai/codex/blob/24f95b8ce11b58453b2fc93c0c27e16b8a881034/codex-rs/models-manager/models.json).
Request-local timing hints never become operator messages.

On [public Responses](https://developers.openai.com/api/docs/guides/persistent-reasoning),
omit effort, request `reasoning.experimental.persistent.deadline = "24h"`
and include the hosted clock. Keep timing items with the response for replay.
`off` still omits the reasoning field. Never send the subscription's local
clock definitions to a fallback that doesn't support them.

A successful sole `clock_sleep` call stages a result with its timestamp.
The planner waits until the timestamp plus `duration_ms` (1 to 43,200,000),
steering or cancellation. Recovery uses the same absolute wake time. A
persistent response with explicit `end_turn: false` can request another
generation without tools. A normal final answer takes the existing run-end
path. No review message, new operation, goal or schedule is synthesized.

## Alternatives and costs

A blocking sleep would hold execution capacity and restart its delay on
replay. A forced review would change the meaning of a final answer. We
reuse the planner's wait and generation checkpoints instead. Additional
inferences cost tokens. Optional `[persistent]` limits control wall seconds
and reported token usage independently of the renewable planning deadline.
Older readers cannot decode `persistent`; don't downgrade a store with that
setting to a pre-136 binary.
