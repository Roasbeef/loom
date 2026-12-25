//// A project's record as a client reads it (protocol-change/138): what is needed,
//// what has a meaning when it is absent, and what a person is told before and
//// after a write.

import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/project_place as place

fn record(extra: List(#(String, json.JsonValue))) -> json.JsonValue {
  json.Object(
    list.append(extra, [
      #("id", json.String("p-1")),
      #("name", json.String("loom")),
      #("revision", json.Int(4)),
    ]),
  )
}

fn read(extra: List(#(String, json.JsonValue))) -> place.Place {
  let assert Ok(found) = place.decode(record(extra)) as "the record decodes"
  found
}

pub fn a_full_record_decodes_test() {
  let found =
    read([
      #("description", json.String("the harness")),
      #("instructions", json.String("run make check\nthen push")),
      #("routing_note", json.String("anything about the TUI")),
      #("decision_service", json.String("hosted")),
      #("state", json.String("archived")),
      #("workspace", json.String("/work/loom")),
      #("session_count", json.Int(300)),
      #(
        "sessions",
        json.Array([
          json.Object([
            #("session", json.String("s-1")),
            #("added_ms", json.Int(90)),
          ]),
          json.Object([#("added_ms", json.Int(80))]),
          json.String("not a row"),
        ]),
      ),
    ])

  assert found.instructions == "run make check\nthen push"
  assert found.standing == place.Archived
  assert found.decision_service == place.Hosted
  assert found.workspace == "/work/loom"
  assert found.revision == 4

  // A row that names no session is left out, and the count is the daemon's.
  assert found.members == [place.Member("s-1", Some(90))]
  assert found.member_count == 300
}

pub fn a_record_without_what_a_write_needs_is_refused_test() {
  assert place.decode(json.Null) == Error("the project was not an object")
  assert place.decode(json.Object([#("id", json.String("p-1"))]))
    == Error("the project had no name")
  assert place.decode(
      json.Object([#("id", json.String("p-1")), #("name", json.String("a"))]),
    )
    == Error("the project had no revision")
}

// A daemon that has no routing note would ignore one that was sent, so it is not
// offered.
pub fn a_routing_note_is_editable_only_when_the_daemon_sends_one_test() {
  let older = read([])
  assert older.routing_note == None
  assert older.decision_service == place.RouterOnly
  assert place.editable(older)
    == [place.Name, place.Description, place.Instructions]

  let newer = read([#("routing_note", json.String(""))])
  assert list.contains(place.editable(newer), place.RoutingNote)
  assert place.text_of(newer, place.RoutingNote) == ""
}

// An editor that started from a cleaned text would write the cleaning back.
pub fn the_texts_are_kept_as_they_were_sent_test() {
  let sent = "a\u{202e}b\tc"
  assert read([#("instructions", json.String(sent))]).instructions == sent
}

pub fn a_long_text_and_an_empty_name_are_refused_before_a_write_test() {
  assert place.acceptable(place.Name, " \n") == Error("A project needs a name.")
  assert place.acceptable(place.Instructions, "") == Ok(Nil)

  // The limit is in bytes, and é is two.
  assert place.acceptable(place.RoutingNote, string.repeat("é", 250)) == Ok(Nil)
  assert place.acceptable(place.RoutingNote, string.repeat("é", 251))
    == Error("Routing note can be at most 500 bytes, and this is 502.")
}

pub fn who_reads_a_routing_note_depends_on_the_decision_service_test() {
  let words = place.reader_words(place.RoutingNote, _)
  assert string.contains(words(place.RouterOnly), "Only its router")
  assert string.contains(words(place.Hosted), "sent to Jev")
  assert string.contains(words(place.Local), "daemon's machine")
  assert string.contains(words(place.UnknownService("x")), "decision service")
}

pub fn a_refusal_keeps_the_daemons_sentence_test() {
  assert place.refusal_words("bad_request", "a ticket is being worked")
    == "a ticket is being worked"
  assert string.contains(place.refusal_words("conflict", "x"), "somewhere else")
  assert place.refusal_words("odd", "") == "The daemon refused that (odd)."
}
