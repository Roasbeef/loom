//// A developer preview of the Insights page, drawn from made-up data.
////
//// It prints one complete HTML page to standard output. The page is made by the
//// real decoders, the real rules, the real update function and the real view,
//// and it is the sample's sessions, needs, heads, cards and sources. Nothing is
//// drawn separately: each state is reached by sending messages to
//// `insights_view.update`. It writes no file, starts no server and has no
//// script, and the stylesheet is inlined so the page needs no network.
////
//// ## Choosing a state
////
//// `gleam run -m` reads no arguments without a dependency this package does not
//// have, so a state and a theme are chosen by the module that is run: the
//// modules under `dev/insights_preview/` are one line each, `<state>_<theme>`,
//// and every one calls `print`. The states are `feed`, `open_now`,
//// `card_open`, `filtered`, `confirm`, `other_open` and `empty`, and the themes
//// are `light` and `dark`. This module's own `main` prints the feed in the
//// light theme.
////
//// ## What is only here
////
//// The sample's `sessions` and `needs` stand in for what the page reads from
//// activity and attention, so their decoders live here and in the tests and
//// never in product code. The banner that says the data is made up is here too,
//// and the product page never says it.
////
//// ## The stylesheet
////
//// The built stylesheet in `priv/static` is what the app serves, and it holds
//// every token. When it was built before the Insights rules were written, this
//// module also inlines the Insights block of the stylesheet's source, which is
//// plain CSS over the same tokens, so the preview is complete either way.

import core/json.{type JsonValue}
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/element
import simplifile
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/page
import web_view/session_brief
import web_view/view/insights_view as insights

/// The states the preview can show.
pub type Name {
  Feed
  OpenNow
  CardOpen
  Filtered
  Confirm
  OtherOpen
  Empty
}

/// The theme the page is drawn in.
pub type Theme {
  Light
  Dark
}

/// Prints the feed in the light theme.
pub fn main() -> Nil {
  print(Feed, Light)
}

/// Prints one state in one theme, as one complete HTML page.
pub fn print(name: Name, theme: Theme) -> Nil {
  io.println(document(name, theme))
}

/// The page for a state: a doctype, the inlined stylesheet, a plain banner and
/// the real view.
pub fn document(name: Name, theme: Theme) -> String {
  let sample = read_sample()
  let context = case name {
    Empty ->
      rule.Context(sessions: [], needs: [], heads: [], rows: [], failed: [])
    Feed | OpenNow | CardOpen | Filtered | Confirm | OtherOpen ->
      context_of(sample)
  }
  let page =
    insights.Page(
      plan: rule.plan(context),
      sources: insights.sources_by_key(sources_of(sample)),
    )
  let state = reach(name)

  "<!doctype html>\n"
  <> "<html lang=\"en\" data-theme=\""
  <> theme_word(theme)
  <> "\"><head><meta charset=\"utf-8\">"
  <> "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
  <> "<title>Insights preview</title><style>"
  <> stylesheet()
  <> "</style><style>"
  <> preview_style
  <> "</style></head><body><p class=\"preview-banner\">Preview: made-up data"
  <> saved_note(name, page, state)
  <> "</p>"
  <> element.to_string(insights.view(page, state))
  <> "</body></html>"
}

/// The words of a theme, as the stylesheet reads them.
fn theme_word(theme: Theme) -> String {
  case theme {
    Light -> "light"
    Dark -> "dark"
  }
}

/// The page's state for each preview state, reached by sending the real update
/// function the messages a person would cause.
fn reach(name: Name) -> insights.State {
  let gateway = rule.CardKey("s-gateway", "f60")

  case name {
    Feed | Empty -> insights.initial()
    OpenNow -> apply([insights.NowToggled])
    CardOpen -> apply([insights.CardToggled(gateway)])
    Filtered ->
      apply([
        insights.NowToggled,
        insights.FilterChosen(insights.OneSession("s-index")),
      ])
    Confirm -> apply([insights.MarkAllAsked])
    OtherOpen -> apply([insights.OtherToggled("s-docs")])
  }
}

/// The state after a list of messages from the page's first state.
fn apply(messages: List(insights.Message)) -> insights.State {
  list.fold(messages, insights.initial(), fn(state, message) {
    let #(next, _) = insights.update(state, message)
    next
  })
}

/// For the confirmation, the real update function is asked to confirm, and the
/// preview says that nothing was saved. Nothing else ever says it.
fn saved_note(
  name: Name,
  page: insights.Page,
  state: insights.State,
) -> String {
  case name {
    Confirm -> {
      let marks = rule.confirmation(page.plan).marks
      let #(_, event) = insights.update(state, insights.MarkAllConfirmed(marks))

      case event {
        Some(insights.CaughtUp(_)) -> ". Preview: nothing was saved."
        Some(_) | None -> ""
      }
    }
    Feed | OpenNow | CardOpen | Filtered | OtherOpen | Empty -> ""
  }
}

// --- the stylesheet ---------------------------------------------------------

/// What only the preview's own banner needs.
const preview_style =
  "body{margin:0;background:var(--color-bg);color:var(--color-fg);font-family:var(--font-sans);}.preview-banner{margin:0;padding:6px 16px;border-bottom:1px solid var(--color-divider);background:var(--color-bg-sunk);color:var(--color-fg-quiet);font:12.5px/1.45 var(--font-sans);}"

/// The built stylesheet, then the Insights block of the source stylesheet.
fn stylesheet() -> String {
  let built = case page.static_file(page.stylesheet_asset) {
    Ok(path) -> read(path)
    Error(Nil) -> ""
  }
  let source = read("../web_client/src/web_client.css")

  built <> insights_block(source)
}

/// The Insights rules of the source stylesheet, which are plain CSS.
fn insights_block(source: String) -> String {
  case string.split_once(source, "/* The Insights page") {
    Ok(#(_, rest)) -> "/* The Insights page" <> rest
    Error(Nil) -> ""
  }
}

/// A file's text, or nothing when it cannot be read.
fn read(path: String) -> String {
  case simplifile.read(path) {
    Ok(text) -> text
    Error(_) -> ""
  }
}

// --- the sample -------------------------------------------------------------

/// The sample, parsed. The path is relative to the package, which is where
/// `gleam run` runs.
fn read_sample() -> JsonValue {
  case simplifile.read("test/insights_feed_sample.json") {
    Ok(text) ->
      case json.parse(text) {
        Ok(value) -> value
        Error(_) -> json.Null
      }
    Error(_) -> json.Null
  }
}

/// The context the whole sample makes. The `heads` and `cards` replies go
/// through the product decoders, and `sessions` and `needs`, which the page
/// reads elsewhere, through the decoders below.
fn context_of(sample: JsonValue) -> rule.Context {
  let heads = case insights_feed.decode_heads(field(sample, "heads")) {
    Ok(heads) -> heads.heads
    Error(Nil) -> []
  }
  let rows = case insights_feed.decode_rows(field(sample, "cards")) {
    Ok(rows) -> rows.rows
    Error(Nil) -> []
  }

  rule.Context(
    sessions: list.map(items(field(sample, "sessions")), known),
    needs: list.map(items(field(sample, "needs")), needs),
    heads:,
    rows:,
    failed: [],
  )
}

/// The records read for each opened card, through the product decoder.
fn sources_of(sample: JsonValue) -> List(insights_feed.Sources) {
  list.filter_map(items(field(sample, "sources")), insights_feed.decode_sources)
}

/// One session as the page already knows it.
fn known(value: JsonValue) -> rule.Known {
  rule.Known(
    session: text(value, "session"),
    name: session_brief.untrusted(text(value, "name")),
    workspace: session_brief.untrusted(text(value, "workspace")),
  )
}

/// What the page already reads about one session's needs.
fn needs(value: JsonValue) -> rule.Needs {
  rule.Needs(
    session: text(value, "session"),
    run: case text(value, "state") {
      "running" -> rule.Running
      "stopped" -> rule.Stopped
      "saved" -> rule.Saved
      _ -> rule.Idle
    },
    check: case text(value, "needs") {
      "checked" -> rule.Checked
      _ -> rule.NotChecked
    },
    asks: list.map(items(field(value, "asks")), ask),
    approvals: number(value, "approvals"),
    stuck: number(value, "stuck"),
  )
}

/// One open ask.
fn ask(value: JsonValue) -> rule.Ask {
  rule.Ask(
    id: text(value, "id"),
    at: number(value, "at"),
    head: session_brief.untrusted(text(value, "head")),
    options: list.map(items(field(value, "options")), fn(option) {
      case option {
        json.String(words) -> session_brief.untrusted(words)
        _ -> session_brief.untrusted("")
      }
    }),
    recommended: recommended(field(value, "recommended")),
  )
}

/// The recommended option, when the ask names one.
fn recommended(value: JsonValue) -> Option(session_brief.Untrusted) {
  case value {
    json.String(words) -> Some(session_brief.untrusted(words))
    _ -> None
  }
}

/// A member of an object, or null.
fn field(value: JsonValue, name: String) -> JsonValue {
  case value {
    json.Object(fields) ->
      case list.key_find(fields, name) {
        Ok(found) -> found
        Error(Nil) -> json.Null
      }
    _ -> json.Null
  }
}

/// The items of an array, or none.
fn items(value: JsonValue) -> List(JsonValue) {
  case value {
    json.Array(found) -> found
    _ -> []
  }
}

/// A string member, or the empty string.
fn text(value: JsonValue, name: String) -> String {
  case field(value, name) {
    json.String(found) -> found
    _ -> ""
  }
}

/// A whole-number member, or zero.
fn number(value: JsonValue, name: String) -> Int {
  case field(value, name) {
    json.Int(found) -> found
    _ -> 0
  }
}
