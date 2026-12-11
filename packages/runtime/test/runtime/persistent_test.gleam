//// Exercise run-end review through real planner commits and provider requests.

import core/clock
import core/message
import gleam/list
import gleam/option.{None}
import gleam/string
import machine/operation
import machine/strand
import runtime/api
import runtime/effects
import session/session
import support/fake
import support/recorder

fn answer() {
  let assert message.AssistantMessage(..) as reply = fake.answer("done", 2)
    as "Expected a settled response."
  fake.Reply(
    message.AssistantMessage(
      ..reply,
      model: "gpt-6.3-astra",
      api: "openai-responses",
    ),
  )
}

fn run(
  script: fn(effects.RequestSpec) -> fake.ProviderResult,
  tool: fake.ToolResult,
) {
  let rec = recorder.start()
  let assert Ok(sess) =
    session.open_memory(clock.stepping(from: 1_000_000, by: 7))
    as "Session must open."
  let eff =
    fake.effects(
      rec,
      clock.stepping(from: 2_000_000, by: 25),
      [#("check", operation.ReplaySafe)],
      script,
      fn(_) {
        let _ = recorder.bump(rec, "executed")
        tool
      },
    )
  let config =
    strand.StrandConfiguration(
      strand.ModelIdentity("acme", "gpt-6.3-astra"),
      strand.ThinkingPersistent,
      ["check"],
    )
  let assert Ok(rt) = api.open(sess, eff, api.default_options(config))
    as "Runtime must boot."
  let assert Ok(op) = api.prompt(rt, [fake.user("verify")])
    as "Must accept prompt."
  let assert Ok(operation.RunLastResult(outcome: operation.RunCompleted(..), ..)) =
    api.await_result(rt, op, within_ms: 5000)
    as "Run must terminate."
  let assert Ok(_) = api.close(rt) as "Runtime must close."
  #(recorder.read(rec, "provider"), recorder.read(rec, "executed"))
}

pub fn review_once_test() {
  let counts =
    run(
      fn(spec) {
        case fake.turn(spec) {
          0 -> answer()
          1 -> {
            let assert effects.GenerationRequest(context:, ..) = spec
              as "Review must be a generation."
            let assert Ok(message.UserMessage(
              [message.UserText(text, None)],
              now,
              None,
            )) = list.last(context)
              as "Must append a review."
            assert now >= 2_000_000
            assert string.contains(text, "no new authorization")
            answer()
          }
          _ -> fake.Reply(fake.answer("too many", 1))
        }
      },
      fake.ToolHang,
    )
  assert counts == #(2, 0)
}

pub fn review_one_batch_test() {
  let counts =
    run(
      fn(spec) {
        case fake.turn(spec) {
          0 -> answer()
          1 -> fake.Reply(fake.tool_use("verify", [#("one", "check")], 1))
          2 -> {
            let assert effects.GenerationRequest(configuration:, ..) = spec
              as "Expected synthesis."
            assert configuration.active_tool_names == []
            fake.Reply(fake.tool_use("again", [#("two", "check")], 1))
          }
          _ -> answer()
        }
      },
      fake.ToolReply("ok", False, False),
    )
  assert counts == #(3, 1)
}

pub fn terminated_tools_excluded_test() {
  assert run(
      fn(_) { fake.Reply(fake.tool_use("ask", [#("ask", "check")], 1)) },
      fake.ToolReply("asked", False, True),
    )
    == #(1, 1)
}

pub fn unsupported_response_excluded_test() {
  assert run(fn(_) { fake.Reply(fake.answer("done", 2)) }, fake.ToolHang)
    == #(1, 0)
}
