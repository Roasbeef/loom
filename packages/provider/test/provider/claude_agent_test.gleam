//// A Claude agent target reaches only the installed bridge.
////
//// The bridge is the one part of this route that starts a program, so these
//// fixtures prove what the gateway hands it, that nothing goes to the public
//// transport, and that the login token cannot come back in a failure.

import core/accounting
import core/clock
import core/message
import core/usage_evidence
import gleam/bit_array
import gleam/erlang/process
import gleam/string
import provider/fixture
import provider/gateway
import provider/http
import provider/model
import provider/secret
import provider/stream

const token = "login-token-value"

const command = ["node", "/opt/agent/index.js"]

fn target() -> model.ResolvedModel {
  fixture.resolved("opus", "claude-opus-5-6")
}

fn reply() -> String {
  fixture.sse_event(
    "message_start",
    "{\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus-5-6\",\"usage\":{\"input_tokens\":10,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0,\"output_tokens\":0}}}",
  )
  <> fixture.sse_event(
    "message_delta",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}",
  )
  <> fixture.sse_event("message_stop", "{\"type\":\"message_stop\"}")
}

// The public transport reports every request it sees, so a test can show that
// none arrived.
fn configured(
  public: process.Subject(http.HttpRequest),
  secrets: List(#(String, String)),
) -> gateway.Gateway {
  let transport =
    fixture.routing_transport(fn(sent) {
      process.send(public, sent)
      fixture.ok_response(reply())
    })

  gateway.new(transport, secret.from_list(secrets), clock.fixed(123))
  |> gateway.add_provider(gateway.ClaudeAgentProvider(
    name: "opus",
    command:,
    token_secret: "CLAUDE_LOGIN",
  ))
  |> gateway.route(model.Main, [target()])
  |> gateway.with_attempt_timeout(2000)
}

fn failure_type(gateway: gateway.Gateway) -> String {
  let handle = gateway.request(gateway, fixture.request_for(target()))
  let assert Ok(#([], stream.Failed(error:, accounting: _))) =
    stream.await_terminal(handle, within: 2000)
    as "the attempt ends in one local failure"
  string.inspect(stream.underlying_error(error))
}

pub fn a_missing_bridge_fails_without_a_public_request_test() {
  let public = process.new_subject()

  assert string.contains(
    failure_type(configured(public, [#("CLAUDE_LOGIN", token)])),
    "claude_agent_unavailable",
  )
  assert process.receive(public, within: 0) == Error(Nil)
}

pub fn a_missing_token_names_the_secret_test() {
  assert string.contains(
    failure_type(configured(process.new_subject(), [])),
    "CLAUDE_LOGIN",
  )
}

pub fn the_bridge_gets_the_typed_request_and_the_reply_is_an_agents_test() {
  let public = process.new_subject()
  let seen = process.new_subject()
  let bridge =
    gateway.AgentTransport(prepare_streaming: fn(launch, model, asked, events) {
      process.send(seen, #(launch, model, asked))
      let http.Transport(prepare_streaming:) =
        fixture.transport(fixture.ok_response(reply()))
      prepare_streaming(http.HttpRequest("POST", "/agent", [], ""), events)
    })
  let handle =
    configured(public, [#("CLAUDE_LOGIN", token)])
    |> gateway.with_agent_transport(bridge)
    |> gateway.request(fixture.request_for(target()))

  let assert Ok(#([], stream.Settled(message: settled, accounting: report))) =
    stream.await_terminal(handle, within: 2000)
    as "the bridge's stream settles"
  let assert message.AssistantMessage(api:, usage:, ..) =
    stream.message(settled)
    as "a settled reply is an assistant message"
  let assert Ok(#(launch, model, asked)) = process.receive(seen, within: 1000)
    as "the bridge was asked once"

  assert launch == gateway.AgentLaunch(command:, token:)
  assert model == target()
  assert asked.messages == fixture.request_for(target()).messages
  assert process.receive(public, within: 0) == Error(Nil)

  // A plan's tokens must not be booked as ordinary API usage.
  assert api == "claude-agent"
  assert accounting.total(report).output == 4
  let assert usage_evidence.Remote(billing:, ..) = usage.evidence
    as "the reply reports remote usage"
  assert billing == usage_evidence.Other
}

pub fn a_failure_never_repeats_the_token_test() {
  let bridge =
    gateway.AgentTransport(prepare_streaming: fn(_, _, _, events) {
      let http.Transport(prepare_streaming:) =
        fixture.transport([
          http.ResponseStatus(status: 500, headers: []),
          http.ResponseChunk(chunk: bit_array.from_string(
            "{\"error\":{\"type\":\"agent\",\"message\":\"bad "
            <> token
            <> "\"}}",
          )),
          http.ResponseEnd,
        ])
      prepare_streaming(http.HttpRequest("POST", "/agent", [], ""), events)
    })
  let said =
    configured(process.new_subject(), [#("CLAUDE_LOGIN", token)])
    |> gateway.with_agent_transport(bridge)
    |> failure_type

  assert !string.contains(said, token)
}
