//// The made-up feed sample and small builders for the Insights tests.
////
//// `insights_feed_sample.json` stands in for what the page reads from the
//// daemon (`heads`, `cards`, `sources`) and from what it already holds
//// (`sessions`, `needs`). The contract keeps the decoders for the last two out
//// of product code, so they are written here, once, for the tests, and again
//// in the developer preview. The path is relative to the package, which is the
//// directory `gleam test` runs in.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import simplifile
import web_view/insights_feed
import web_view/insights_rule.{type Context, type Needs}
import web_view/session_brief

/// The whole sample, parsed.
pub fn sample() -> JsonValue {
  let assert Ok(text) = simplifile.read("test/insights_feed_sample.json")
    as "the sample reads"
  let assert Ok(value) = json.parse(text) as "the sample parses"
  value
}

/// A member of an object, or null.
pub fn field(value: JsonValue, name: String) -> JsonValue {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, name) {
        Ok(found) -> found
        Error(Nil) -> json.Null
      }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> json.Null
  }
}

/// The items of an array, or none.
pub fn items(value: JsonValue) -> List(JsonValue) {
  case value {
    json.Array(found) -> found
    _ -> []
  }
}

/// A string member, or the empty string.
pub fn text(value: JsonValue, name: String) -> String {
  case field(value, name) {
    json.String(found) -> found
    _ -> ""
  }
}

/// A whole-number member, or zero.
pub fn number(value: JsonValue, name: String) -> Int {
  case field(value, name) {
    json.Int(found) -> found
    _ -> 0
  }
}

/// The context the whole sample makes: every session, every needs row, every
/// head and every row of cards, and no failed read.
pub fn context() -> Context {
  let top = sample()
  let assert Ok(heads) = insights_feed.decode_heads(field(top, "heads"))
    as "the sample's heads decode"
  let assert Ok(rows) = insights_feed.decode_rows(field(top, "cards"))
    as "the sample's rows decode"

  insights_rule.Context(
    sessions: list.map(items(field(top, "sessions")), known),
    needs: list.map(items(field(top, "needs")), needs),
    heads: heads.heads,
    rows: rows.rows,
    failed: [],
  )
}

/// One session as the page already holds it.
fn known(value: JsonValue) -> insights_rule.Known {
  insights_rule.Known(
    session: text(value, "session"),
    name: session_brief.untrusted(text(value, "name")),
    workspace: session_brief.untrusted(text(value, "workspace")),
  )
}

/// What the page already reads about a session's needs.
fn needs(value: JsonValue) -> Needs {
  insights_rule.Needs(
    session: text(value, "session"),
    run: case text(value, "state") {
      "running" -> insights_rule.Running
      "stopped" -> insights_rule.Stopped
      "saved" -> insights_rule.Saved
      _ -> insights_rule.Idle
    },
    run_at: case field(value, "state_at") {
      json.Int(at) -> Some(at)
      _ -> None
    },
    check: case text(value, "needs") {
      "checked" -> insights_rule.Checked
      _ -> insights_rule.NotChecked
    },
    asks: list.map(items(field(value, "asks")), ask),
    approvals: number(value, "approvals"),
    stuck: number(value, "stuck"),
  )
}

/// One open ask.
fn ask(value: JsonValue) -> insights_rule.Ask {
  insights_rule.Ask(
    id: text(value, "id"),
    at: number(value, "at"),
    head: session_brief.untrusted(text(value, "head")),
    options: list.map(items(field(value, "options")), fn(option) {
      case option {
        json.String(words) -> session_brief.untrusted(words)
        _ -> session_brief.untrusted("")
      }
    }),
    recommended: case field(value, "recommended") {
      json.String(words) -> Some(session_brief.untrusted(words))
      _ -> None
    },
  )
}

/// The sample's decoded source records, one `Sources` for each entry.
pub fn sources() -> List(insights_feed.Sources) {
  list.filter_map(items(field(sample(), "sources")), fn(value) {
    insights_feed.decode_sources(value)
  })
}

/// A session that needs nothing, on a head with the given fields, for the
/// tests that change one thing at a time.
pub fn quiet(session: String) -> Needs {
  insights_rule.Needs(
    session:,
    run: insights_rule.Idle,
    run_at: None,
    check: insights_rule.Checked,
    asks: [],
    approvals: 0,
    stuck: 0,
  )
}

/// A head that is current, marked and has nothing new, open or waiting.
pub fn calm(session: String) -> insights_feed.Head {
  insights_feed.Head(
    session:,
    status: insights_feed.Current,
    covers_to: Some(insights_feed.Stamp(10, 1000)),
    newer_records: 0,
    newer: insights_feed.AtLeast,
    records_at: 1000,
    written_at: 1000,
    mark: Some(insights_feed.Mark(10, 1, 900)),
    new_cards: Some(0),
    newest_card_at: Some(500),
    open_rows: Some(0),
    may_wait: insights_feed.WaitNo,
    gaps: Some(0),
  )
}

/// A session by name, for a context built by hand.
pub fn named(session: String) -> insights_rule.Known {
  insights_rule.Known(
    session:,
    name: session_brief.untrusted(session),
    workspace: session_brief.untrusted("space"),
  )
}

/// A context of the given heads, each with a quiet idle session and no rows.
pub fn context_of(heads: List(insights_feed.Head)) -> Context {
  insights_rule.Context(
    sessions: list.map(heads, fn(head) { named(head.session) }),
    needs: list.map(heads, fn(head) { quiet(head.session) }),
    heads:,
    rows: [],
    failed: [],
  )
}

/// A context with its needs replaced.
pub fn with_needs(context: Context, replaced: List(Needs)) -> Context {
  insights_rule.Context(..context, needs: replaced)
}

/// An option's value or a default, spelled out for readability.
pub fn or(value: Option(a), default: a) -> a {
  option.unwrap(value, default)
}
