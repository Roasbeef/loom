//// Exercise run-end review through real planner commits and provider requests.

import core/clock
import core/message
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import machine/operation
import machine/planner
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
  run_with(script, tool, fn(eff) { eff })
}

fn run_with(
  script: fn(effects.RequestSpec) -> fake.ProviderResult,
  tool: fake.ToolResult,
  customize: fn(effects.Effects) -> effects.Effects,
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
  let defaults = api.default_options(config)
  let settings =
    operation.RunSettings(
      ..defaults.settings,
      compaction: operation.CompactionSettings(True, 0, 0),
    )
  let assert Ok(rt) =
    api.open(sess, customize(eff), api.Options(..defaults, settings:))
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

pub fn compaction_preserves_review_limit_test() {
  let counts =
    run_with(
      fn(spec) {
        let assert effects.GenerationRequest(configuration:, context:, ..) =
          spec
          as "Expected a generation."
        case list.last(context) {
          Ok(message.ToolResultMessage(..)) -> {
            assert configuration.active_tool_names == []
            assert fake.turn(spec) == 0
            answer()
          }
          _ ->
            case fake.turn(spec) {
              0 -> answer()
              _ -> fake.Reply(fake.tool_use("verify", [#("one", "check")], 1))
            }
        }
      },
      fake.ToolReply("ok", False, False),
      fn(eff) {
        let hooks =
          effects.Hooks(
            ..eff.hooks,
            threshold: fn(query: effects.ThresholdQuery) {
              case list.last(query.messages), query.previous_summary {
                Ok(message.ToolResultMessage(..) as msg), None ->
                  planner.ThresholdExceeded(
                    planner.Prepared(operation.CompactionPreparation(
                      messages_to_summarize: list.take(
                        query.messages,
                        list.length(query.messages) - 1,
                      ),
                      turn_prefix_messages: [],
                      retained_tail: [msg],
                      is_split_turn: False,
                      tokens_before: 100,
                      previous_summary: None,
                      file_ops: operation.FileOperations([], [], []),
                      settings: operation.CompactionSettings(True, 0, 0),
                    )),
                  )
                _, _ -> planner.ThresholdNotExceeded
              }
            },
            structural_decision: fn(_, _) {
              planner.VerdictSupplied("compacted", None)
            },
          )
        effects.Effects(..eff, hooks:)
      },
    )
  assert counts == #(3, 1)
}

pub fn long_pre_final_loop_keeps_tools_test() {
  let counts =
    run(
      fn(spec) {
        let assert effects.GenerationRequest(configuration:, ..) = spec
          as "Expected a generation."
        assert configuration.active_tool_names == ["check"]
        case fake.turn(spec) {
          n if n < 130 ->
            fake.Reply(fake.tool_use("step", [#(int.to_string(n), "check")], 1))
          _ -> answer()
        }
      },
      fake.ToolReply("ok", False, False),
    )
  assert counts == #(131, 130)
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
