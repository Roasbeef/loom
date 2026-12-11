# Protocol 136: persistent reasoning on Astra

**Status:** Proposed. **Affects:** strand configuration, provider routing and run-end policy.

## Problem

A fixed effort controls one request. An operator may instead want the model to
check its answer once, without creating an advisor-reviewed session goal.

## Decision

Store `persistent` in `strand.config` and carry it as `ThinkingPersistent`
through routing. Accept the setting for `gpt-6.3-astra` on `openai-responses`
and `codex-subscription`. Only at request encoding do we translate it to
`reasoning.effort: "disabled"`, following the [Codex request tests](https://github.com/openai/codex/blob/af624ee136ac4320981eed98df146bd1242ed202/codex-rs/core/tests/suite/remote_models.rs).
`off` still omits the field. Neither the wire value nor the request policy
belongs on an unsupported fallback model.

On `main`, an ordinary prompt can receive one automatic review after the
first normal assistant stop. A run-end hook takes precedence. The planner
commits the timestamped review and the next generation decision together.
The runtime checks the durable branch back to the operation boundary rather
than a process-local flag. If it cannot establish eligibility within 256
entries, it skips the review. The review can use one tool batch, subject to
the same clearance and cancellation paths as the original request.

## Alternatives and consequences

A new goal would start another run and require an advisor. A background timer
would need its own cancellation and recovery rules. Neither is necessary for
one immediate check. This deliberately differs from open-ended Codex wakeups.
Extra generations consume tokens and delay run completion. Existing values
retain their encodings. Older readers cannot decode `persistent`; do not open
stores that contain it with a pre-136 binary.
