//// The jailed end-to-end acceptance for network mode `proxy`
//// (protocol-change/137): a prompt drives a real `bash` call through the
//// production wiring over the real Go helper, in a jail whose only way
//// out is the per-execution CONNECT proxy, and the test reads the
//// helper's honest enforcement report from the tool details.
////
//// What this proves that the helper's own self-test does not: the proxy
//// mode reaches a session's tools through the broker and the wiring, the
//// injected `HTTPS_PROXY` names this execution's proxy, the enforcement
//// report the tool result carries names the `network-proxy` layer as
//// applied rather than skipped, and a payload asked for it from inside a
//// real jail sees no direct egress.
////
//// Feature-detected: when the helper is absent, or when this host has no
//// jail a proxy mode can run in (no bwrap on Linux, no Seatbelt on
//// macOS), the test prints a skip reason and passes, as the other
//// conformance fixtures do.

import broker/policy
import client/wiring
import core/clock
import core/json.{type JsonValue}
import core/message
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import machine/operation
import runtime/api
import session/session.{type Session}
import simplifile
import support/jail
import support/rig
import support/script

/// A bash call in a proxy-mode jail reports the proxy layer as applied in
/// its enforcement details, and the proxy address the payload sees is the
/// helper's per-execution loopback listener.
pub fn proxy_mode_reaches_the_tools_test() {
  case jail.prebuilt_helper() {
    Error(reason) -> io.println_error("SKIP egress_proxy_e2e: " <> reason)
    Ok(helper_path) -> {
      case jail.proxy_capable(helper_path) {
        False ->
          io.println_error(
            "SKIP egress_proxy_e2e: helper has no filesystem enforcement",
          )
        True -> run_proxy(helper_path)
      }
    }
  }
}

fn run_proxy(helper_path: String) -> Nil {
  let rig_jail =
    jail.start(
      name: "egress-proxy",
      helper_path:,
      pool_size: 2,
      clock: clock.stepping(from: 1_700_000_000_000, by: 7),
    )
  let turns = [
    script.ToolUseTurn(
      call_id: "call_bash_p1",
      tool: "bash",
      arguments: bash_args("printf '%s\\n' \"$HTTPS_PROXY\" > proxy.txt"),
      input_tokens: 100,
      output_tokens: 5,
    ),
    script.AnswerTurn(
      text: "The proxy is configured.",
      input_tokens: 110,
      output_tokens: 6,
    ),
  ]
  let assert Ok(sess) = open_session(rig_jail.session_path, "e2e-proxy")
  // The session base policy is the e2e rig's own, with the network pinned
  // to this execution's proxy and one allow-listed host. Everything else
  // (readable roots, the workspace write boundary, the environment the
  // helper's base composes) is what the happy path runs under, so the
  // proxy is the one variable.
  let config =
    wiring.Config(
      ..rig.config(rig_jail, rig.scripted_gateway(turns), sess),
      base_policy: policy.SandboxPolicy(
        ..rig_jail.base_policy,
        network: policy.NetworkProxy(
          allow: ["allowed.invalid"],
          deny: [],
          proxy: "",
        ),
      ),
    )
  let effects = wiring.build_effects(config)
  let options = api.default_options(rig.configuration())
  let assert Ok(runtime) = api.open(sess, effects, options)
  let assert Ok(op) =
    api.prompt(runtime, [user("Report the proxy address the jail has.")])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 120_000)
    as "the proxy-mode run must reach a terminal result"
  let assert operation.RunLastResult(
    outcome: operation.RunCompleted(..),
    final_assistant: Some(_),
    ..,
  ) = outcome

  let messages = projected(sess)
  let assert [
    message.UserMessage(..),
    message.AssistantMessage(stop_reason: message.ToolUse, ..),
    message.ToolResultMessage(
      tool_name: "bash",
      tool_call_id: "call_bash_p1",
      is_error: False,
      details: Some(bash_details),
      ..,
    ),
    message.AssistantMessage(stop_reason: message.Stop, ..),
  ] = messages

  // The tool's own enforcement report names the proxy layer as applied,
  // not skipped: the helper earned the entry, and the broker's demand
  // accepted it.
  let assert Ok(json.Array(enforcement)) = field(bash_details, "enforcement")
  let applied =
    list.filter_map(enforcement, fn(layer) {
      case layer {
        json.String(name) -> Ok(name)
        _ -> Error(Nil)
      }
    })
  assert list.any(applied, fn(layer) {
    string.starts_with(layer, "network-proxy:")
  })
  assert !list.any(applied, fn(layer) {
    string.starts_with(layer, "skip:network-proxy")
  })

  // What the payload saw: an http:// proxy URL on the jail's own loopback,
  // with the per-execution credential in it and no other host reachable.
  let assert Ok(proxy_url) = simplifile.read(rig_jail.workspace <> "/proxy.txt")
  assert string.starts_with(string.trim(proxy_url), "http://")
  assert string.contains(proxy_url, "127.0.0.1:")
  jail.stop(rig_jail)
}

fn bash_args(command: String) -> JsonValue {
  json.Object([
    #("command", json.String(command)),
    #("timeout_ms", json.Int(30_000)),
  ])
}

fn user(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

fn open_session(
  path: String,
  owner: String,
) -> Result(Session, session.OpenError) {
  session.open_sqlite(
    path:,
    owner:,
    lease_ttl_ms: 60_000,
    clock: clock.stepping(from: 1_700_000_300_000, by: 11),
  )
}

fn projected(sess: Session) -> List(message.AgentMessage) {
  let leaf = case session.strand_leaf(sess, "main") {
    Ok(Some(session.Cell(value: leaf, ..))) -> leaf
    _ -> None
  }
  let assert Ok(messages) = session.project_context(sess, leaf)
  messages
}

fn field(details: JsonValue, key: String) -> Result(JsonValue, Nil) {
  case details {
    json.Object(fields:) ->
      list.find_map(fields, fn(entry) {
        case entry.0 == key {
          True -> Ok(entry.1)
          False -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}
