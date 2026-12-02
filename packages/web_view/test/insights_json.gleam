//// Small builders of feed JSON for the Insights tests that change one thing at
//// a time. Each builder gives a good value and takes the fields a test
//// replaces, so a test names only what it damages. They are helpers and hold no
//// test of their own.

import core/json.{type JsonValue}
import gleam/list
import insights_fixture as fixture
import web_view/insights_feed
import web_view/insights_rule as rule

/// A string.
pub fn s(text: String) -> JsonValue {
  json.String(text)
}

/// A whole number.
pub fn i(number: Int) -> JsonValue {
  json.Int(number)
}

/// An object.
pub fn o(fields: List(#(String, JsonValue))) -> JsonValue {
  json.Object(fields)
}

/// A list.
pub fn a(items: List(JsonValue)) -> JsonValue {
  json.Array(items)
}

/// A list of members with the given ones replacing or added to the base ones.
pub fn with(
  base: List(#(String, JsonValue)),
  changes: List(#(String, JsonValue)),
) -> List(#(String, JsonValue)) {
  list.append(
    changes,
    list.filter(base, fn(pair) {
      !list.any(changes, fn(change) { change.0 == pair.0 })
    }),
  )
}

/// A list of members without one name.
pub fn without(
  fields: List(#(String, JsonValue)),
  name: String,
) -> List(#(String, JsonValue)) {
  list.filter(fields, fn(pair) { pair.0 != name })
}

/// The members of an object.
pub fn fields_of(value: JsonValue) -> List(#(String, JsonValue)) {
  case value {
    json.Object(fields) -> fields
    _ -> []
  }
}

/// A good card, with the members a test changes replaced.
pub fn card_json(id: String, changes: List(#(String, JsonValue))) -> JsonValue {
  o(with(
    [
      #("id", s(id)),
      #("group", s("where")),
      #("kind", s("status")),
      #("seq", i(5)),
      #("at", i(50)),
      #("age", s("before")),
      #("source", s("brief")),
      #("text", s("Words.")),
      #("quote", json.Null),
      #("by", json.Null),
      #("refs", a([])),
      #("changed", s("no")),
      #("my_mark", json.Null),
      #("clipped", a([])),
    ],
    changes,
  ))
}

/// A good row of a session, with its mark and the members a test changes.
pub fn row_json(
  session: String,
  status: String,
  cards: List(JsonValue),
  changes: List(#(String, JsonValue)),
) -> JsonValue {
  o(with(
    [
      #("session", s(session)),
      #("status", s(status)),
      #("view", s("1.1.1.n")),
      #("covers_to", o([#("seq", i(9)), #("at", i(90))])),
      #("mark", o([#("seq", i(10)), #("brief", i(1)), #("at", i(900))])),
      #("mark_to", o([#("seq", i(12)), #("brief", i(2)), #("at", i(990))])),
      #("cards", a(cards)),
      #("left", a([])),
    ],
    changes,
  ))
}

/// A good head, with the members a test changes. It is current, marked at 900
/// and has nothing new, open or waiting.
pub fn head_json(
  session: String,
  changes: List(#(String, JsonValue)),
) -> JsonValue {
  o(with(
    [
      #("session", s(session)),
      #("status", s("current")),
      #("covers_to", o([#("seq", i(10)), #("at", i(1000))])),
      #("newer_records", i(0)),
      #("newer", s("at_least")),
      #("records_at", i(1000)),
      #("written_at", i(1000)),
      #("mark", o([#("seq", i(10)), #("brief", i(1)), #("at", i(900))])),
      #("new_cards", i(0)),
      #("newest_card_at", i(500)),
      #("open_rows", i(0)),
      #("may_wait", s("no")),
      #("gaps", i(0)),
    ],
    changes,
  ))
}

/// The heads of a list of head objects, through the product decoder.
pub fn heads_of(heads: List(JsonValue)) -> List(insights_feed.Head) {
  let assert Ok(decoded) = insights_feed.decode_heads(o([#("heads", a(heads))]))
    as "the heads decode"
  decoded.heads
}

/// The rows of a list of row objects, through the product decoder.
pub fn rows_of(rows: List(JsonValue)) -> List(insights_feed.Row) {
  let assert Ok(decoded) = insights_feed.decode_rows(o([#("rows", a(rows))]))
    as "the rows decode"
  decoded.rows
}

/// The context of one session `s-1` that is idle and has nothing that needs the
/// reader, with the given heads and rows.
pub fn one_session(
  heads: List(JsonValue),
  rows: List(JsonValue),
) -> rule.Context {
  rule.Context(
    sessions: [fixture.named("s-1")],
    needs: [fixture.quiet("s-1")],
    heads: heads_of(heads),
    rows: rows_of(rows),
    failed: [],
  )
}

/// The same context with the session needing the reader, so that it has a card
/// of its own whatever its status.
pub fn needing(context: rule.Context) -> rule.Context {
  rule.Context(..context, needs: [
    rule.Needs(..fixture.quiet("s-1"), approvals: 1),
  ])
}

/// The sample's rows as JSON, in the sample's order.
pub fn sample_rows() -> List(JsonValue) {
  fixture.items(fixture.field(fixture.field(fixture.sample(), "cards"), "rows"))
}

/// The sample's heads as JSON, in the sample's order.
pub fn sample_heads() -> List(JsonValue) {
  fixture.items(fixture.field(fixture.field(fixture.sample(), "heads"), "heads"))
}

/// The sample's context with its rows replaced by the decoding of `rows`.
pub fn sample_with_rows(rows: List(JsonValue)) -> rule.Context {
  rule.Context(..fixture.context(), rows: rows_of(rows))
}

/// The sample's context with its heads replaced by the decoding of `heads`.
pub fn sample_with_heads(heads: List(JsonValue)) -> rule.Context {
  rule.Context(..fixture.context(), heads: heads_of(heads))
}

/// The sample's rows with the members of `s-gateway`'s row changed by `change`.
pub fn gateway_changed(
  change: fn(List(#(String, JsonValue))) -> List(#(String, JsonValue)),
) -> List(JsonValue) {
  list.map(sample_rows(), fn(row) {
    case fixture.text(row, "session") {
      "s-gateway" -> o(change(fields_of(row)))
      _ -> row
    }
  })
}
