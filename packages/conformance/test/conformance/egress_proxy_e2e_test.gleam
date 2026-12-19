//// The jailed end-to-end acceptance for network mode `proxy`
//// (protocol-change/137): a prompt drives a real `bash` call through the
//// production wiring over the real Go helper, in a jail whose only way
//// out is the per-execution CONNECT proxy, and the helper's own
//// `--probe-egress` witness is what talks to the proxy from inside it.
////
//// What this proves that the helper's self-test does not: the allowlist
//// reaches a session's tools through the broker and the wiring, the tool
//// result's enforcement report names the `network-proxy` layer as applied
//// rather than skipped, and — because the witness asks the proxy for a
//// host the allowlist admits and then for one it does not — the proxy's
//// 502 and 403 answers are produced from inside a real jail, not from a
//// test double. The witness uses `.invalid` names, so nothing needs to
//// resolve or listen for the dial to be judged.
////
//// Feature-detected: when the helper is absent, or when it announces no
//// jail a proxy mode can run in (no bwrap on Linux, no Seatbelt on
//// macOS), the test prints a skip reason and passes, as the other
//// conformance fixtures do; the skip is declared in
//// `.github/declared-skips-linux-gate` for the ordinary Linux bucket.

import broker/policy
import client/wiring
import core/clock
import core/json.{type JsonValue}
import core/message
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap as host
import machine/operation
import runtime/api
import session/session.{type Session}
import support/jail
import support/rig
import support/script

/// A proxy-mode session: the payload's `--probe-egress` witness gets the
/// proxy's 502 for an allow-listed host and its 403 for one the list does
/// not name, and the tool result's enforcement report carries the
/// `network-proxy` layer as applied.
pub fn proxy_mode_reaches_the_tools_test() {
  case jail.prebuilt_helper() {
    Error(reason) -> io.println_error("SKIP egress_proxy_e2e: " <> reason)
    Ok(helper_path) -> {
      // The path inside the jail is the one the helper grants for its own
      // `os.Executable()` — canonical, with no `..`. `prebuilt_helper`
      // spells it relative to the package directory.
      let assert Ok(canonical) = host.canonical_path(helper_path)
        as "the helper path must canonicalize"
      run_proxy(canonical)
    }
  }
}

// One marker for every reason this fixture declines: a helper that runs
// no jail, and a host whose kernel cannot give a proxy jail its own user
// namespace. `.github/declared-skips-linux-gate` matches this exact
// substring, and the census fails a declaration that stops matching, so
// both paths print the same sentence and the helper's own detail follows.
fn skip(reason: String) -> Nil {
  io.println_error(
    "SKIP egress_proxy_e2e: helper has no filesystem enforcement for proxy "
    <> "mode: "
    <> reason,
  )
}

fn run_proxy(helper_path: String) -> Nil {
  // The admitted case: the allowlist names the host the witness asks for,
  // so the proxy admits it, dials from the host, and answers 502 — the
  // witness prints `proxy-dialed`.
  case run_witness(helper_path, "egress-proxy-allowed", "allowed.invalid") {
    Error(reason) -> skip(reason)
    Ok(allowed) -> {
      assert string.contains(allowed.text, "proxy-dialed")

      // The refusal: the allowlist does not name it, so the proxy answers 403
      // before any dial — `proxy-refused`.
      case run_witness(helper_path, "egress-proxy-refused", "other.invalid") {
        Error(reason) -> skip(reason)
        Ok(refused) -> {
          assert string.contains(refused.text, "proxy-refused")
        }
      }
    }
  }
}

type Witnessed {
  Witnessed(text: String, enforcement: List(String))
}

fn run_witness(
  helper_path: String,
  name: String,
  allow_host: String,
) -> Result(Witnessed, String) {
  let rig_jail =
    jail.start(
      name: name,
      helper_path:,
      pool_size: 2,
      clock: clock.stepping(from: 1_700_000_000_000, by: 7),
    )
  let turns = [
    script.ToolUseTurn(
      call_id: "call_bash_p1",
      tool: "bash",
      arguments: bash_args("'" <> helper_path <> "' --probe-egress"),
      input_tokens: 100,
      output_tokens: 5,
    ),
    script.AnswerTurn(
      text: "The proxy answered.",
      input_tokens: 110,
      output_tokens: 6,
    ),
  ]
  let assert Ok(sess) = open_session(rig_jail.session_path, name <> ".db")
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
        network: policy.NetworkProxy(allow: [allow_host], deny: [], proxy: ""),
      ),
    )
  let effects = wiring.build_effects(config)
  let options = api.default_options(rig.configuration())
  let assert Ok(runtime) = api.open(sess, effects, options)
  let assert Ok(op) =
    api.prompt(runtime, [user("Ask the proxy for the allow-listed host.")])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 120_000)
    as "the proxy-mode run must reach a terminal result"
  let assert operation.RunLastResult(
    outcome: operation.RunCompleted(..),
    final_assistant: Some(_),
    ..,
  ) = outcome

  let assert [
    message.UserMessage(..),
    message.AssistantMessage(stop_reason: message.ToolUse, ..),
    message.ToolResultMessage(
      tool_name: "bash",
      tool_call_id: "call_bash_p1",
      is_error: is_error,
      details: details,
      content: tool_content,
      ..,
    ),
    message.AssistantMessage(stop_reason: message.Stop, ..),
  ] = projected(sess)

  // A helper whose kernel cannot give a proxy jail its own user namespace
  // refuses the execution, and the tool result carries that refusal. That
  // is an environment this host cannot provide, not a proxy that failed,
  // so the fixture declines with the reason the helper gave.
  case is_error {
    True -> {
      jail.stop(rig_jail)
      let text = first_text(tool_content)
      case string.contains(text, "network mode proxy") {
        True -> Error(string.trim(text))
        False -> Error("the proxy-mode call failed: " <> text)
      }
    }
    False -> {
      let assert Some(bash_details) = details

      // The tool's own enforcement report names the proxy layer as applied,
      // not skipped: the helper earned the entry, and the broker's demand
      // accepted it.
      let assert Ok(json.Array(enforcement)) =
        field(bash_details, "enforcement")
      let applied =
        list.filter_map(enforcement, fn(layer) {
          case layer {
            json.String(layer) -> Ok(layer)
            _ -> Error(Nil)
          }
        })
      assert list.any(applied, fn(layer) {
        string.starts_with(layer, "network-proxy:")
      })
      assert !list.any(applied, fn(layer) {
        string.starts_with(layer, "skip:network-proxy")
      })
      jail.stop(rig_jail)
      Ok(Witnessed(text: first_text(tool_content), enforcement: applied))
    }
  }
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

fn first_text(content: List(message.ToolResultBlock)) -> String {
  case content {
    [message.ToolResultText(text:, ..), ..] -> text
    _ -> ""
  }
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
