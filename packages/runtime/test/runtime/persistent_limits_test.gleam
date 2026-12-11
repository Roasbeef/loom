//// Exercise budget admission through the supervised runtime and real ledger.

import core/clock
import gleam/option.{None, Some}
import machine/operation
import machine/strand
import runtime/api
import runtime/effects
import runtime/persistent
import session/session
import support/fake
import support/harness
import support/recorder

pub fn no_generation_after_token_limit_test() {
  run(persistent.Limits(max_tokens: Some(7), max_seconds: None), 25, 7)
}

pub fn expired_operation_test() {
  run(persistent.Limits(max_tokens: None, max_seconds: Some(1)), 2000, 0)
}

fn run(limits: persistent.Limits, step: Int, expected: Int) {
  let rec = recorder.start()
  let assert Ok(sess) =
    session.open_memory(clock.stepping(from: 1_000_000, by: 7))
    as "open memory session"
  let eff =
    fake.effects(
      rec,
      clock.stepping(from: 2_000_000, by: step),
      [#("approved", operation.ReplaySafe)],
      fn(spec) {
        case fake.turn(spec) {
          0 -> fake.Reply(fake.tool_use("work", [#("one", "approved")], 7))
          _ -> fake.Reply(fake.answer("unexpected", 10))
        }
      },
      fn(_) {
        fake.ToolReply(text: "unused", is_error: False, terminate: False)
      },
    )

  // Even asking for clearance can spend an approval.
  let clear = eff.tools.clear
  let eff =
    effects.Effects(
      ..eff,
      tools: effects.ToolSurface(..eff.tools, clear: fn(query) {
        let _ = recorder.bump(rec, "clearance")
        clear(query)
      }),
    )
  let config =
    strand.StrandConfiguration(
      ..harness.configuration(),
      thinking_level: strand.ThinkingPersistent,
    )
  let options =
    api.Options(..api.default_options(config), persistent_limits: limits)
  let assert Ok(rt) = api.open(sess, eff, options) as "boot runtime"
  let assert Ok(op) = api.accept_quietly(rt, [fake.user("work")])
    as "accept prompt"
  api.nudge(rt)
  let assert Ok(last) = api.await_result(rt, op, within_ms: 3500)
    as "budget must terminate run"
  harness.assert_aborted(last)
  assert harness.ledger_total(sess) == expected
  assert recorder.read(rec, "clearance") == 0
  let _ = api.close(rt)
}
