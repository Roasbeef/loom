//// What a pending approval wants, on the activity row (protocol-change/050,
//// the addendum "what a pending approval wants").
////
//// The resident composes one line from the oldest pending escalation
//// (`approval_evidence.wants`) and the daemon's decoder reads it back with its
//// own bound (`server.report_of`). These tests pin the words, the bound at both
//// ends, that nothing but the tool's name and fixed words reaches the line, and
//// that a row with nothing pending carries no member.

import client/approval_evidence
import client/daemon/server
import core/json.{type JsonValue}
import gleam/option.{None, Some}
import gleam/string
import runtime/escalation.{type Escalation}
import web_view/sessions

fn network(mode: String) -> JsonValue {
  json.Object([
    #("grant", json.String("network")),
    #("network", json.Object([#("mode", json.String(mode))])),
  ])
}

fn write_root() -> JsonValue {
  json.Object([
    #("grant", json.String("writable_root")),
    #("path", json.String("/work")),
  ])
}

fn denial(wanted: List(JsonValue)) -> JsonValue {
  json.Object([
    #("source", json.String("policy")),
    #("reason", json.String("denied")),
    #("wanted", json.Array(wanted)),
  ])
}

fn pending(id: String, tool: String, wanted: List(JsonValue)) -> Escalation {
  escalation.raised(
    id,
    denial(wanted),
    action: Some(escalation.Action(
      tool:,
      digest: "d",
      preview: "curl https://example.test",
    )),
    scope: None,
    at: 1,
  )
}

pub fn a_network_grant_is_worded_with_the_tool_test() {
  assert approval_evidence.wants([pending("a", "bash", [network("full")])])
    == Some("bash · wants a network grant")
  assert approval_evidence.wants([pending("a", "bash", [network("proxy")])])
    == Some("bash · wants a network grant")
}

pub fn a_write_grant_and_both_are_worded_test() {
  assert approval_evidence.wants([pending("a", "fs_write", [write_root()])])
    == Some("fs_write · wants a write grant")
  assert approval_evidence.wants([
      pending("a", "bash", [write_root(), network("full")]),
    ])
    == Some("bash · wants a write and a network grant")
}

// A line says only what it can say truly: no tool, or no grant it has words for
// (a loopback or off network, an environment variable), leaves the member out.
pub fn nothing_to_say_is_no_line_test() {
  assert approval_evidence.wants([]) == None
  assert approval_evidence.wants([pending("a", "", [network("full")])]) == None
  assert approval_evidence.wants([pending("a", "bash", [network("loopback")])])
    == None
  assert approval_evidence.wants([pending("a", "bash", [])]) == None
}

// The oldest pending record speaks, and one already decided does not.
pub fn the_oldest_pending_record_speaks_test() {
  let decided =
    escalation.Escalation(
      ..pending("a", "first", [network("full")]),
      status: escalation.Rejected,
    )
  assert approval_evidence.wants([
      pending("c", "third", [network("full")]),
      pending("b", "second", [write_root()]),
      decided,
    ])
    == Some("second · wants a write grant")
}

// The line is bounded at the resident, and the reader's bound is the same
// number, so neither end trusts the other.
pub fn the_line_is_bounded_and_the_two_bounds_agree_test() {
  assert approval_evidence.wants_bytes == sessions.wants_bytes

  let assert Some(line) =
    approval_evidence.wants([
      pending("a", string.repeat("t", 500), [network("full")]),
    ])
  assert string.byte_size(line) <= approval_evidence.wants_bytes
}

fn row(fields: List(#(String, JsonValue))) -> JsonValue {
  json.Object([
    #("session_id", json.String("S")),
    #("state", json.String("needs_you")),
    ..fields
  ])
}

fn wants_of_row(fields: List(#(String, JsonValue))) -> option.Option(String) {
  let assert Ok(#(_, report)) = server.report_of(row(fields))
  report.wants
}

// The daemon's decoder is total: a line over the bound, an empty one, one with
// a control character, and a member of another type are all no line, and a
// row from a resident that predates the member has none.
pub fn the_daemon_reads_the_line_with_its_own_bound_test() {
  assert wants_of_row([#("wants", json.String("bash · wants a network grant"))])
    == Some("bash · wants a network grant")
  assert wants_of_row([]) == None
  assert wants_of_row([#("wants", json.String(""))]) == None
  assert wants_of_row([#("wants", json.String("a\nb"))]) == None
  assert wants_of_row([#("wants", json.Int(3))]) == None
  assert wants_of_row([
      #("wants", json.String(string.repeat("x", sessions.wants_bytes + 1))),
    ])
    == None
  assert wants_of_row([
      #("wants", json.String(string.repeat("x", sessions.wants_bytes))),
    ])
    == Some(string.repeat("x", sessions.wants_bytes))
}
