//// A whole conversation with a Claude agent, through the real gateway.
////
//// The agent here is a scripted program that speaks the same protocols as the
//// real one: ACP over its pipes, and the tool protocol over HTTP to the
//// bridge's own server. So these tests cover the process, the socket, the held
//// tool call and the adapter together, with no login and no network.
////
//// Set `LOOM_TEST_CLAUDE_AGENT` to a command line to run them against the real
//// agent program instead, pointed at a scripted model.

import client/claude_agent/desk
import core/clock
import core/json
import core/message
import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import provider/gateway
import provider/http
import provider/model
import provider/secret
import provider/stream
import simplifile

const token = "sk-ant-api03-not-a-key"

// EUnit's own timeout tuple. A real agent takes longer to start than the
// default allows. gleeunit multiplies the number by ten.
pub type EunitTimeout {
  Timeout(Int, fn() -> Nil)
}

fn limited(run: fn() -> Nil) -> EunitTimeout {
  Timeout(18, run)
}

// These need an agent that misbehaves when asked, which the real one won't.
fn scripted_only(run: fn() -> Nil) -> EunitTimeout {
  use <- limited
  case bootstrap.getenv("LOOM_TEST_CLAUDE_AGENT") {
    Ok(_) -> Nil
    Error(Nil) -> run()
  }
}

fn target() -> model.ResolvedModel {
  model.ResolvedModel(
    provider: "opus",
    model_id: "claude-opus-5-6",
    thinking: model.ThinkingHigh,
    context_window: 200_000,
    max_output_tokens: 8000,
  )
}

fn command() -> List(String) {
  case bootstrap.getenv("LOOM_TEST_CLAUDE_AGENT") {
    Ok(line) -> string.split(line, " ")
    Error(Nil) -> {
      let assert Ok(here) = simplifile.current_directory()
        as "the package directory is readable"
      ["perl", here <> "/test/fixtures/fake_claude_agent.pl"]
    }
  }
}

// Each test has a desk of its own, so one test's agents can't answer another.
fn with_gateway(run: fn(gateway.Gateway, String) -> Nil) -> Nil {
  let homes = "/tmp/loom-agents-" <> ids_suffix()
  let assert Ok(desk) = desk.start(homes) as "the desk starts"
  let refusing =
    http.Transport(prepare_streaming: fn(_request, _events) {
      panic as "an agent model must not reach the public transport"
    })
  gateway.new(refusing, secret.from_list([#("LOGIN", token)]), clock.fixed(123))
  |> gateway.add_provider(gateway.ClaudeAgentProvider(
    name: "opus",
    command: command(),
    token_secret: "LOGIN",
  ))
  |> gateway.route(model.Main, [target()])
  |> gateway.with_agent_transport(desk.transport(desk))
  |> gateway.with_attempt_timeout(120_000)
  |> run(homes)
}

fn ids_suffix() -> String {
  crypto.strong_random_bytes(8) |> bit_array.base16_encode
}

fn request(messages: List(message.AgentMessage)) -> model.ProviderRequest {
  model.ProviderRequest(
    target: model.ForResolved(target()),
    system: Some("You are a test."),
    messages:,
    tools: [
      model.ToolSpec(
        name: "code_mode",
        description: string.repeat("d", times: 20_000),
        input_schema: json.Object([
          #("type", json.String("object")),
          #(
            "properties",
            json.Object([
              #("program", json.Object([#("type", json.String("string"))])),
            ]),
          ),
        ]),
      ),
    ],
    max_output_tokens: Some(8000),
  )
}

fn person(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

fn tool_result(id: String, text: String) -> message.AgentMessage {
  message.ToolResultMessage(
    tool_call_id: id,
    tool_name: "code_mode",
    content: [message.ToolResultText(text:, text_signature: None)],
    details: None,
    usage: None,
    added_tool_names: None,
    is_error: False,
    timestamp: 0,
  )
}

fn send(
  gateway: gateway.Gateway,
  messages: List(message.AgentMessage),
) -> stream.StreamEvent {
  let handle = gateway.request(gateway, request(messages))

  // The watch starts first, because an owner that has already ended can no
  // longer say how.
  let watch = stream.watch_drain(handle)
  let assert Ok(#(_deltas, terminal)) =
    stream.await_terminal(handle, within: 120_000)
    as "the request ends"
  let assert stream.Drained = stream.await_drain(watch, within: 20_000)
    as "the request's owner proves that it stopped"
  terminal
}

fn reply(
  gateway: gateway.Gateway,
  messages: List(message.AgentMessage),
) -> message.AgentMessage {
  case send(gateway, messages) {
    stream.Settled(message:, ..) -> stream.message(message)
    other -> panic as { "expected a reply, got " <> string.inspect(other) }
  }
}

fn text(one: message.AgentMessage) -> String {
  let assert message.AssistantMessage(content:, ..) = one
    as "a reply is an assistant message"
  list.map(content, fn(block) {
    case block {
      message.AssistantText(text:, ..) -> text
      message.AssistantThinking(..) | message.AssistantToolCall(..) -> ""
    }
  })
  |> string.concat
}

fn calls(one: message.AgentMessage) -> List(message.ToolCall) {
  let assert message.AssistantMessage(content:, ..) = one
    as "a reply is an assistant message"
  list.filter_map(content, fn(block) {
    case block {
      message.AssistantToolCall(call:) -> Ok(call)
      message.AssistantText(..) | message.AssistantThinking(..) -> Error(Nil)
    }
  })
}

pub fn a_conversation_with_tools_keeps_one_agent_test_() -> EunitTimeout {
  use <- limited
  use gateway, homes <- with_gateway
  let first = [person("use tools")]
  let asked = reply(gateway, first)

  let assert [a, b] = calls(asked) as "both calls arrive in one reply"
  assert a.name == "code_mode"
  assert text(asked) == "Looking."
  let assert message.AssistantMessage(stop_reason:, usage:, api:, ..) = asked
    as "a reply is an assistant message"
  assert stop_reason == message.ToolUse
  assert api == "claude-agent"
  assert usage.input > 0

  // The answers arrive with a person's words, which the agent hears too.
  let second =
    list.append(first, [
      asked,
      tool_result(b.id, "second"),
      tool_result(a.id, "first"),
      person("also this"),
    ])
  let answered = reply(gateway, second)
  assert string.contains(text(answered), "first")
  assert string.contains(text(answered), "second")
  assert string.contains(text(answered), "also this")

  let third = list.append(second, [answered, person("and then?")])
  assert string.contains(text(reply(gateway, third)), "and then?")

  // One home means one agent served all three requests.
  let assert Ok([_only]) = simplifile.read_directory(homes)
    as "the agent's home is there while it rests"
  Nil
}

pub fn an_edited_conversation_starts_a_new_agent_test_() -> EunitTimeout {
  use <- limited
  use gateway, homes <- with_gateway
  let first = reply(gateway, [person("one")])
  let edited = reply(gateway, [person("changed"), first, person("two")])

  // The new agent is given the record as Loom holds it, not as the first agent
  // remembers it.
  assert string.contains(text(edited), "changed")
  assert string.contains(text(edited), "two")
  let assert Ok([_, _]) = simplifile.read_directory(homes)
    as "each conversation has its own agent"
  Nil
}

pub fn a_spent_plan_limit_is_a_refusal_test_() -> EunitTimeout {
  use <- limited
  use gateway, _homes <- with_gateway
  let assert stream.Failed(error:, ..) = send(gateway, [person("LIMIT")])
    as "a spent limit fails the request"
  let assert stream.HttpError(status: 429, ..) = stream.underlying_error(error)
    as "a spent limit is told apart from a broken agent"
  Nil
}

pub fn a_lost_agent_fails_the_request_test_() -> EunitTimeout {
  use <- scripted_only
  use gateway, homes <- with_gateway
  let assert stream.Failed(..) = send(gateway, [person("VANISH")])
    as "an agent that exits fails its request"
  let assert stream.Failed(error:, ..) = send(gateway, [person("IMPOSTOR")])
    as "another model's reply is refused"
  assert string.contains(string.inspect(error), "another model answered")
  assert_empty(homes, 50)
}

pub fn a_cancelled_request_closes_its_agent_test_() -> EunitTimeout {
  use <- scripted_only
  use gateway, homes <- with_gateway
  let handle = gateway.request(gateway, request([person("HANG")]))
  process.sleep(1500)
  let assert Ok([_]) = simplifile.read_directory(homes)
    as "the agent is running"

  stream.cancel(handle)
  let assert stream.Drained = stream.await_stopped(handle, within: 20_000)
    as "a cancelled request stops"
  assert_empty(homes, 50)
}

pub fn an_agent_sees_only_the_environment_it_is_given_test_() -> EunitTimeout {
  use <- scripted_only
  use gateway, _homes <- with_gateway
  let names =
    reply(gateway, [person("ENVIRONMENT")]) |> text |> string.split(" ")
  assert list.contains(names, "ANTHROPIC_API_KEY")
  assert list.contains(names, "LOOM_TOOLS_TOKEN")
  assert !list.contains(names, "USER")
  assert !list.contains(names, "ROOTDIR")
}

// A home is removed as its agent closes, a moment after the request has ended.
fn assert_empty(homes: String, tries: Int) -> Nil {
  case simplifile.read_directory(homes), tries {
    Ok([]), _ -> Nil
    left, 0 -> panic as { "agents were left behind: " <> string.inspect(left) }
    _, _ -> {
      process.sleep(100)
      assert_empty(homes, tries - 1)
    }
  }
}
