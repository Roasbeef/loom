//// A developer preview of the Insights page, drawn from made-up data. It is the
//// one place that makes the page's HTML for a theme; `insights_preview_light` and
//// `insights_preview_dark` print it.
////
//// A page holds ten states: the seven states of the feed, a mark being saved, a
//// save that failed, and the feed after the first Useful mark was changed to Noise
//// and saved. That last one does what a host does, in order: the press, then the
//// saved mark put into the data the page is built from, and then the answer. Each
//// state is reached by sending
//// messages to the real `insights_view.update`, drawn by the real view from the
//// sample's real decoders and rules, and wrapped in a section whose `id` is
//// `<state>-<theme>`, such as `open-now-dark`. Open the page at `#open-now-dark`
//// to see that one state alone, or with no target to see them all.
////
//// ## Flow
////
//// `page` → `state_section` → `reached` → `apply`
////
//// 1. `page` is one complete document for a theme: the stylesheet the product
////    serves, a banner, and a section for each state.
//// 2. `state_section` wraps one state in its heading and a column that stands for
////    the navigation the product draws beside the page, so the page is as wide as
////    it will be there.
//// 3. `reached` sends the messages a person would cause and gives the state, and
////    the event the last one returned.
////
//// ## Why there are two pages, one for each theme
////
//// The stylesheet sets every token for a theme on the root element only
//// (`:root[data-theme="light"]` and the dark palette on `:root`). A section's own
//// `data-theme` matches neither rule, so it would set no token, and the states
//// would all be drawn in the root's theme. A page for each theme sets the theme on
//// the root, where the stylesheet reads it.
////
//// ## What is only here
////
//// The banner that says the data is made up, the note that nothing was saved, the
//// column that says where the navigation goes, and the sample's decoders, which
//// the tests use through `insights_fixture`. The product page says none of it. It
//// has no script, link, image or download and writes no file. It reads the sample
//// and the stylesheet, and tells the reader in words when the stylesheet is older
//// than the rules the page needs.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/element
import simplifile
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/view/insights_view as insights

/// The theme a page is drawn in.
pub type Theme {
  Light
  Dark
}

/// The states a page shows.
type Name {
  Feed

  /// The owner's own case: 25 saved sessions, one with cards and one that only
  /// needs the reader, the long workspace path of a deep checkout included.
  Owner

  /// Five sessions, as the approved mockup draws them.
  Mix

  /// One session of the five shown alone.
  Alone
  OpenNow
  CardOpen
  Filtered
  Confirm
  OtherOpen
  Empty
  MarkChanged
  Saving
  SaveFailed
}

/// What a state was reached with: the page it draws, the state and the event the
/// last message returned.
type Reached {
  Reached(
    page: insights.Page,
    state: insights.State,
    event: Option(insights.Event),
  )
}

/// The stylesheet the product serves, relative to the package, which is where
/// `gleam run` runs.
const stylesheet_path = "priv/static/web_client.css"

/// A rule that only the stylesheet built for this version has.
const newest_rule = "insights-marker-running"

/// One complete HTML page for a theme.
///
/// ## Examples
///
/// ```gleam
/// // insights_preview.page(insights_preview.Dark) is one HTML document
/// ```
pub fn page(theme: Theme) -> String {
  let built = read(stylesheet_path)

  "<!doctype html>\n"
  <> "<html lang=\"en\" data-theme=\""
  <> theme_word(theme)
  <> "\"><head><meta charset=\"utf-8\">"
  <> "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
  <> "<title>Insights preview</title><style>"
  <> built
  <> "</style><style>"
  <> preview_style
  <> "</style></head><body><p class=\"preview-banner\">Preview: made-up data. "
  <> theme_word(theme)
  <> " theme. Open a state alone with its #id, such as #open-now-"
  <> theme_word(theme)
  <> ".</p>"
  <> stylesheet_note(built)
  <> string.join(list.map(names(), fn(name) { state_section(name, theme) }), "")
  <> "</body></html>"
}

/// The states, in the order the page shows them.
fn names() -> List(Name) {
  [
    Feed,
    Owner,
    Mix,
    Alone,
    OpenNow,
    CardOpen,
    Filtered,
    Confirm,
    OtherOpen,
    Empty,
    MarkChanged,
    Saving,
    SaveFailed,
  ]
}

/// The words of a theme, as the stylesheet reads them.
fn theme_word(theme: Theme) -> String {
  case theme {
    Light -> "light"
    Dark -> "dark"
  }
}

/// A state's name for its heading and, in lower case with hyphens, for its id.
fn name_words(name: Name) -> #(String, String) {
  case name {
    Feed -> #("Feed", "feed")
    Owner -> #("Twenty-five sessions, one with cards", "owner")
    Mix -> #("Five sessions", "mix")
    Alone -> #("One session shown alone", "alone")
    OpenNow -> #("Open now", "open-now")
    CardOpen -> #("A card open", "card-open")
    Filtered -> #("Filtered to s-budget, Open now on", "filtered")
    Confirm -> #("Mark all caught up", "confirm")
    OtherOpen -> #("An other session open", "other-open")
    Empty -> #("No sessions", "empty")
    MarkChanged -> #("The first Useful mark changed to Noise", "mark-changed")
    Saving -> #("A mark being saved, a card open", "saving")
    SaveFailed -> #("A save that failed, a card open", "save-failed")
  }
}

/// One state in one theme: its heading, then a column for the navigation and the
/// real view beside it.
fn state_section(name: Name, theme: Theme) -> String {
  let #(heading, word) = name_words(name)
  let reached = reached(name)

  "<section class=\"preview-state\" id=\""
  <> word
  <> "-"
  <> theme_word(theme)
  <> "\"><h2 class=\"preview-heading\">"
  <> heading
  <> "</h2>"
  <> saved_note(name, reached)
  <> "<div class=\"preview-frame\"><div class=\"preview-nav\">Preview: navigation goes here</div><div class=\"preview-shell\"><main class=\"centre\">"
  <> element.to_string(insights.view(reached.page, reached.state))
  <> "</main></div></div></section>"
}

/// What a person's messages did to the page in a state.
fn reached(name: Name) -> Reached {
  let sample = sample()
  let clock = number(sample, "now")
  let full =
    insights.Page(
      plan: rule.plan(context_of(sample)),
      sources: insights.sources_by_key(sources_of(sample)),
    )
  let none =
    insights.Page(
      plan: rule.plan(
        rule.Context(sessions: [], needs: [], heads: [], rows: [], failed: []),
      ),
      sources: insights.sources_by_key([]),
    )
  let first = insights.start(insights.NowOff, clock)
  let gateway = rule.CardKey("s-gateway", "f60")
  let marked = rule.CardKey("s-gateway", "b1795529160000.r0")

  case name {
    Feed -> Reached(full, first, None)
    Owner -> Reached(owner_page(sample), first, None)
    Mix -> Reached(mix_page(sample), first, None)
    Alone ->
      apply(mix_page(sample), first, [insights.SessionExpanded("s-gateway")])
    Empty -> Reached(none, first, None)
    OpenNow -> apply(full, first, [insights.NowToggled])
    CardOpen -> apply(full, first, [insights.CardToggled(gateway)])
    Filtered ->
      apply(full, first, [
        insights.NowToggled,
        insights.FilterChosen(insights.OneSession("s-budget")),
      ])
    Confirm -> apply(full, first, [insights.MarkAllAsked])
    OtherOpen -> apply(full, first, [insights.OtherToggled("s-docs")])
    MarkChanged -> {
      // What a host does, in order: the press, then the saved mark put into the
      // data the page is built from, and then the answer.
      let pressed = press(full, first, marked)
      let stored = stored_page(sample, marked)
      let #(state, _) =
        insights.update(
          stored,
          pressed.state,
          insights.SaveAnswered(marked, insights.Saved),
        )

      Reached(stored, state, pressed.event)
    }
    Saving -> press(full, first, marked)
    SaveFailed -> {
      let pressed = press(full, first, marked)
      let #(state, _) =
        insights.update(
          pressed.page,
          pressed.state,
          insights.SaveAnswered(marked, insights.Failed),
        )

      Reached(pressed.page, state, pressed.event)
    }
  }
}

/// The page of five sessions: the three with cards that the mockup draws, the
/// one with nothing new and the one with insights off.
fn mix_page(sample: JsonValue) -> insights.Page {
  let context =
    only(context_of(sample), [
      "s-gateway", "s-index", "s-review", "s-docs", "s-play",
    ])

  insights.Page(
    plan: rule.plan(context),
    sources: insights.sources_by_key(sources_of(sample)),
  )
}

/// The owner's page: the gateway session, with a deep workspace, and one that
/// only has an approval waiting, among 23 saved sessions that have no head.
fn owner_page(sample: JsonValue) -> insights.Page {
  let context = only(context_of(sample), ["s-gateway", "s-hidden"])
  let deep =
    session_brief.untrusted("/Users/someone/code/src/github.com/org/project")
  let saved =
    list.map(numbers(23), fn(number) {
      let id = "saved-" <> int.to_string(number)

      #(
        rule.Known(
          session: id,
          name: session_brief.untrusted(
            "saved-session-" <> int.to_string(number),
          ),
          workspace: deep,
        ),
        rule.Needs(
          session: id,
          run: rule.Saved,
          run_at: None,
          check: rule.Checked,
          asks: [],
          approvals: 0,
          stuck: 0,
        ),
      )
    })
  let sessions =
    list.append(
      list.map(context.sessions, fn(known) {
        rule.Known(..known, workspace: deep)
      }),
      list.map(saved, fn(pair) { pair.0 }),
    )

  insights.Page(
    plan: rule.plan(
      rule.Context(
        ..context,
        sessions:,
        needs: list.append(context.needs, list.map(saved, fn(pair) { pair.1 })),
      ),
    ),
    sources: insights.sources_by_key(sources_of(sample)),
  )
}

/// The numbers from 1 to `last`.
fn numbers(last: Int) -> List(Int) {
  case last {
    0 -> []
    _ -> list.append(numbers(last - 1), [last])
  }
}

/// A context with only the named sessions.
fn only(context: rule.Context, keep: List(String)) -> rule.Context {
  rule.Context(
    sessions: list.filter(context.sessions, fn(known) {
      list.contains(keep, known.session)
    }),
    needs: list.filter(context.needs, fn(needs) {
      list.contains(keep, needs.session)
    }),
    heads: list.filter(context.heads, fn(head) {
      list.contains(keep, head.session)
    }),
    rows: list.filter(context.rows, fn(row) { list.contains(keep, row.session) }),
    failed: [],
  )
}

/// A card opened and its mark changed to Noise, through the real update. The event
/// is the one the press returned, which is what the host would be asked to save.
fn press(
  page: insights.Page,
  state: insights.State,
  key: rule.CardKey,
) -> Reached {
  apply(page, state, [
    insights.CardToggled(key),
    insights.CardMarked(key, insights_feed.Noise),
  ])
}

/// The page the host would build after it stored Noise as a card's mark: the
/// sample's rows with that one card's mark changed before the plan is made.
fn stored_page(sample: JsonValue, key: rule.CardKey) -> insights.Page {
  let context = context_of(sample)
  let rows =
    list.map(context.rows, fn(row) {
      case row.session == key.session {
        True ->
          insights_feed.Row(
            ..row,
            cards: list.map(row.cards, fn(card) {
              case card.id == key.card {
                True ->
                  insights_feed.Card(..card, mark: Some(insights_feed.Noise))
                False -> card
              }
            }),
          )
        False -> row
      }
    })

  insights.Page(
    plan: rule.plan(rule.Context(..context, rows:)),
    sources: insights.sources_by_key(sources_of(sample)),
  )
}

/// The state after a list of messages, through the real update, and the event the
/// last one returned.
fn apply(
  page: insights.Page,
  state: insights.State,
  messages: List(insights.Message),
) -> Reached {
  list.fold(messages, Reached(page, state, None), fn(reached, message) {
    let #(next, event) = insights.update(page, reached.state, message)

    Reached(page, next, event)
  })
}

/// For the states whose last press would have written something, the preview says
/// that nothing was saved. Nothing else ever says it. The confirmation is asked to
/// confirm, through the real update, and a card's mark is the event it returned.
fn saved_note(name: Name, reached: Reached) -> String {
  let event = case name {
    Confirm -> confirmed(reached)
    MarkChanged | Saving | SaveFailed -> reached.event
    Feed
    | Owner
    | Mix
    | Alone
    | OpenNow
    | CardOpen
    | Filtered
    | OtherOpen
    | Empty -> None
  }

  case event {
    Some(insights.CaughtUp(_)) | Some(insights.CardMarkChanged(_)) ->
      "<p class=\"preview-saved\">Preview: nothing was saved</p>"
    Some(insights.NowRemembered(_))
    | Some(insights.AskRequested(_))
    | Some(insights.SessionRequested(_))
    | None -> ""
  }
}

/// The event a press of Confirm would send on the page of a confirmation.
fn confirmed(reached: Reached) -> Option(insights.Event) {
  case reached.state.confirm {
    insights.Asking(offered) -> {
      let #(_, event) =
        insights.update(
          reached.page,
          reached.state,
          insights.MarkAllConfirmed(offered.marks),
        )

      event
    }
    insights.NotAsking -> None
  }
}

// --- the sample -------------------------------------------------------------

/// The sample, parsed. A dev module cannot import a test module, so the short
/// decoders of the sample's `sessions` and `needs`, which the page reads
/// elsewhere in the product, are written here as well as in
/// `test/insights_fixture`, which the tests keep as it is.
fn sample() -> JsonValue {
  case simplifile.read("test/insights_feed_sample.json") {
    Ok(text) ->
      case json.parse(text) {
        Ok(value) -> value
        Error(_) -> json.Null
      }
    Error(_) -> json.Null
  }
}

/// The context the whole sample makes. The `heads` and `cards` replies go through
/// the product decoders.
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
    run_at: case field(value, "state_at") {
      json.Int(at) -> Some(at)
      _ -> None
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
    recommended: case field(value, "recommended") {
      json.String(words) -> Some(session_brief.untrusted(words))
      _ -> None
    },
  )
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

// --- the stylesheet ---------------------------------------------------------

/// What only the preview needs: the page's base colours from the tokens, the
/// banner, a column on the left of each state on wide screens as wide as the
/// product's navigation, and the `:target` rule that shows one state alone.
const preview_style =
  "body{margin:0;background:var(--color-bg);color:var(--color-fg);font-family:var(--font-sans);}.preview-banner,.preview-warning,.preview-saved{margin:0;padding:6px 16px;border-bottom:1px solid var(--color-divider);background:var(--color-bg-sunk);color:var(--color-fg-quiet);font:12.5px/1.45 var(--font-sans);}.preview-warning{color:var(--color-fg);font-weight:600;}.preview-heading{margin:0;padding:12px 16px 4px;font:650 14px/1.4 var(--font-sans);color:var(--color-fg-quiet);}.preview-frame{display:block;}.preview-nav{display:none;}@media (min-width:1100px){.preview-frame{display:grid;grid-template-columns:184px minmax(0,1fr);}.preview-nav{display:block;box-sizing:border-box;padding:16px;border-right:1px solid var(--color-divider);color:var(--color-fg-quiet);font:12.5px/1.45 var(--font-sans);}}.preview-shell{display:flex;box-sizing:border-box;min-width:0;height:calc(100vh - 70px);}.preview-state{border-bottom:1px solid var(--color-divider);}body:has(.preview-state:target) .preview-state:not(:target){display:none;}"

/// The stylesheet's text, or nothing when it cannot be read.
fn read(path: String) -> String {
  case simplifile.read(path) {
    Ok(text) -> text
    Error(_) -> ""
  }
}

/// A plain sentence, on the page, when the stylesheet is missing or older than the
/// rules this page needs. The page is still drawn.
fn stylesheet_note(built: String) -> String {
  case built {
    "" ->
      "<p class=\"preview-warning\">The stylesheet could not be read, so this page has no styles. Run make gen-client in a place with a network, then run the preview again.</p>"
    _ ->
      case string.contains(built, newest_rule) {
        True -> ""
        False ->
          "<p class=\"preview-warning\">The built stylesheet is out of date: it was made before the Insights rules of this version, so the page below is drawn without them. Run make gen-client in a place with a network, then run the preview again.</p>"
      }
  }
}
