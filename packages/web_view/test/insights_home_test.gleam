//// The Insights page in Home (protocol-change/051, the addendum on the Insights
//// pane): where it is drawn, what a page without the capability does, and how a
//// mark travels from a key press to the daemon and back.
////
//// The path tests are the layout half of the socket's rule. The daemon's socket
//// admits a click, a `keydown` and a `change` beneath `home.insights_path` for a
//// home that holds the capability, so these tests fail if the page moves, if a
//// handler of any other kind comes to sit beneath the path, or if a `keydown` or
//// a `change` is drawn anywhere else on the home.

import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import insights_fixture as fixture
import lustre/effect
import lustre/element.{type Element}
import web_view/brief_rule
import web_view/home
import web_view/insights_feed as feed
import web_view/insights_host as host
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/sessions.{type Entry, Entry, Live}
import web_view/signins
import web_view/view/insights_view as insights

@external(erlang, "page_events_ffi", "deep_handlers")
fn handlers(view: Element(message)) -> List(String)

@external(erlang, "page_events_ffi", "resolves")
fn resolves(view: Element(message), key: String) -> Bool

const gateway_f60 = rule.CardKey("s-gateway", "f60")

/// What the daemon was asked, in the order it was asked.
type Asked {
  Read
  Source(rule.CardKey)
  Mark(insights.MarkChange)
  CaughtUp(List(rule.Marking))
  Opened(String)
}

fn listing() -> List(Entry) {
  [
    Entry(
      id: "A",
      name: "web ui",
      workspace: "/src/loom",
      created_at: 100_000,
      residency: Live,
      subtitle: None,
      role: None,
      project: None,
      executor: None,
      standing: sessions.Ordinary,
    ),
  ]
}

// A capability that records what it is asked and answers at once: the context of
// the sample, no records, a stored mark and a caught-up that succeeds.
fn capability(asked: Subject(Asked)) -> insights_pane.Insights {
  insights_pane.Insights(
    read: fn(deliver) {
      process.send(asked, Read)
      deliver(fixture.context())
    },
    inbox: fn(_) { Nil },
    source: fn(key, _) { process.send(asked, Source(key)) },
    mark: fn(change, _) { process.send(asked, Mark(change)) },
    caught_up: fn(marks, deliver) {
      process.send(asked, CaughtUp(marks))
      deliver(Ok(Nil))
    },
  )
}

fn start(
  held: Option(insights_pane.Insights),
  ceiling: home.Ceiling,
  asked: Subject(Asked),
) -> home.Start {
  home.Start(
    name: "Alice",
    ceiling:,
    refresh_ms: 5,
    sessions: fn(deliver) { deliver(home.Listed(listing())) },
    open: fn(id) {
      process.send(asked, Opened(id))
      sessions.Declined(sessions.NotHeld)
    },
    resume: fn(_, _) { Nil },
    now: fn() { 7_400_000 },
    activity: fn(_, _) { Nil },
    rename: None,
    manage: None,
    thread_send: None,
    attention: None,
    create: None,
    folders: None,
    elsewhere: None,
    projects: None,
    profiles: [],
    models: [],
    signins: fn(deliver) { deliver(signins.Listed([])) },
    login: None,
    bookmark: None,
    sign_out: fn(_) { signins.Declined(signins.NotFound) },
    sign_out_all: fn() { signins.Revoked },
    device: None,
    admin: None,
    who: fn(deliver) { deliver(None) },
    rename_self: None,
    passkeys: None,
    visiting: None,
    orchestrators: None,
    insights: held,
    executors: [],
    pools: [],
    machine: "box",
    placements: fn(_) { Nil },
  )
}

// Runs one message through the component and performs its effects the way
// Lustre's runtime would: a dispatched message is applied in its turn.
fn run(model: home.Model, message: home.Msg) -> home.Model {
  let #(model, effects) = home.update(model, message)
  let dispatched = process.new_subject()
  effect.perform(
    effects,
    fn(next) { process.send(dispatched, next) },
    fn(_, _) { Nil },
    fn(_) { Nil },
    fn() { panic as "no dynamic value" },
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
  settle(model, dispatched)
}

fn settle(model: home.Model, dispatched: Subject(home.Msg)) -> home.Model {
  case process.receive(dispatched, 0) {
    Ok(next) -> settle(run(model, next), dispatched)
    Error(Nil) -> model
  }
}

fn connected(start: home.Start) -> home.Model {
  let listed = run(home.new(start), home.ShowingList)
  run(listed, home.TimerReady(process.new_subject()))
}

fn showing(ceiling: home.Ceiling) -> #(home.Model, Subject(Asked)) {
  let asked = process.new_subject()
  let model = connected(start(Some(capability(asked)), ceiling, asked))
  #(run(model, home.InsightsOpened), asked)
}

fn drawn(model: home.Model) -> String {
  element.to_string(home.view(model))
}

fn beneath(keys: List(String)) -> List(String) {
  list.filter(keys, string.starts_with(_, home.insights_prefix))
}

fn events(keys: List(String)) -> List(String) {
  list.filter_map(keys, fn(key) {
    case string.split(key, "\n") {
      [_, event] -> Ok(event)
      _ -> Error(Nil)
    }
  })
}

fn next_asked(asked: Subject(Asked)) -> Result(Asked, Nil) {
  process.receive(asked, 0)
}

// --- where the page is --------------------------------------------------------

// The path is the centre's fourth child. The regions the other admissions pin
// are where they were, and the two hidden switch elements are still the last two
// children of the centre, whatever the page shows.
pub fn the_insights_region_is_the_centres_fourth_child_test() {
  assert home.insights_path == "0\t2\t3"
  assert home.table_path == "0\t2\t1"
  assert home.signins_path == "0\t2\t2"
  assert home.sidebar_path == "0\t1"
  let asked = process.new_subject()
  let plain = connected(start(None, home.OperatorCeiling, asked))
  let #(shown, _) = showing(home.OperatorCeiling)
  let tail =
    "<loom-switch hidden></loom-switch><loom-switcher></loom-switcher></main>"
  assert string.contains(drawn(plain), tail)
  assert string.contains(drawn(shown), tail)
}

// A home that holds no capability draws nothing at the path, whatever it is
// sent: it ignores the message that opens the page and every message the page
// sends, and its handlers are exactly what they were.
pub fn a_home_with_no_capability_draws_no_insights_page_and_ignores_it_test() {
  let asked = process.new_subject()
  let model = connected(start(None, home.OperatorCeiling, asked))
  let before = drawn(model)
  let model = run(model, home.InsightsOpened)
  let model = run(model, home.InsightsHeard(fixture.context()))
  let model = run(model, home.InsightsPressed(insights.NowToggled))
  assert drawn(model) == before
  assert beneath(handlers(home.view(model))) == []
  assert next_asked(asked) == Error(Nil)

  // The same check finds handlers on a home that holds the capability, so the
  // empty answer above is a finding and not a blind spot.
  let #(shown, _) = showing(home.OperatorCeiling)
  assert beneath(handlers(home.view(shown))) != []
}

// With the capability the page opens, asks once for its data, draws it in the
// region, and has handlers there and nowhere beside it for a key or a menu.
pub fn the_page_reads_its_data_once_and_draws_it_in_its_own_region_test() {
  let #(model, asked) = showing(home.OperatorCeiling)
  assert next_asked(asked) == Ok(Read)
  assert next_asked(asked) == Error(Nil)
  let html = drawn(model)
  assert string.contains(html, "Insights")

  let keys = handlers(home.view(model))
  let inside = events(beneath(keys))
  assert list.contains(inside, "keydown")
  assert list.contains(inside, "change")
  assert list.contains(inside, "click")
  assert list.all(inside, fn(event) {
    list.contains(["click", "keydown", "change"], event)
  })
}

// The page reads again while it stays open, on the inbox's pace: a refresh
// inside the interval asks nothing, and one after it asks once. Without this the
// page read only when it opened, and its cards and counts stood still while the
// sessions it summarizes kept running.
pub fn the_open_page_reads_again_after_the_refresh_interval_test() {
  let asked = process.new_subject()
  let time = process.new_subject()
  process.send(time, 7_400_000)
  let begin =
    home.Start(
      ..start(Some(capability(asked)), home.OperatorCeiling, asked),
      now: fn() { held_time(time) },
    )
  let model = run(connected(begin), home.InsightsOpened)
  assert reads(asked) == 1

  let model = run(model, home.Ticked)
  assert reads(asked) == 0

  move_time(time, 7_400_000 + brief_rule.refresh_ms)
  let _ = run(model, home.Ticked)
  assert reads(asked) == 1
}

/// The time a test holds in `time`, left there for the next call.
fn held_time(time: Subject(Int)) -> Int {
  let assert Ok(at) = process.receive(time, 0) as "the test holds a time"
  process.send(time, at)
  at
}

/// Replaces the time a test holds.
fn move_time(time: Subject(Int), at: Int) -> Nil {
  let _ = process.receive(time, 0)
  process.send(time, at)
}

/// How many reads of the page's data were asked for since the last count.
fn reads(asked: Subject(Asked)) -> Int {
  case next_asked(asked) {
    Ok(Read) -> 1 + reads(asked)
    Ok(_) -> reads(asked)
    Error(Nil) -> 0
  }
}

// A key press and a menu choice are handled only at the page's region: every
// `keydown` and `change` on the home is beneath the path, and with the page not
// shown nothing at all is.
pub fn a_key_or_a_menu_is_handled_only_beneath_the_insights_path_test() {
  let #(model, _) = showing(home.OperatorCeiling)
  let keys = handlers(home.view(model))
  let outside =
    list.filter(keys, fn(key) { !string.starts_with(key, home.insights_prefix) })
  assert !list.contains(events(outside), "keydown")
  assert !list.contains(events(outside), "change")
  assert beneath(keys) != []

  // The page left, the region is empty and holds no handler, and the list pane
  // that takes its place has no key or menu handler anywhere.
  let left = run(model, home.ShowingList)
  let kept = handlers(home.view(left))
  assert beneath(kept) == []
  assert !list.contains(events(kept), "keydown")
  assert !list.contains(events(kept), "change")
}

// The path of every handler in the page is one the runtime resolves. Lustre
// ends a mapped node's own path and continues the subtree's with a carriage
// return, and the server component looks a browser's path up by splitting on it
// (`cache.handle`). A key in any other format finds no handler, so a path format
// that the browser does not send fails here and not in a browser.
pub fn every_handler_path_in_the_page_is_one_the_runtime_resolves_test() {
  assert home.insights_prefix == home.insights_path <> "\r"
  let #(model, _) = showing(home.OperatorCeiling)
  let keys = beneath(handlers(home.view(model)))
  assert keys != []
  assert list.all(keys, fn(key) { resolves(home.view(model), key) })

  // The old format, with a tab where the boundary is, resolves to nothing.
  let tabbed =
    list.map(keys, string.replace(
      _,
      home.insights_prefix,
      home.insights_path <> "\t",
    ))
  assert list.all(tabbed, fn(key) { !resolves(home.view(model), key) })
}

// Every ceiling that holds the capability draws the page: an observer's home
// reads what the owner's does. The capability, and not the ceiling, is what the
// socket's rule follows.
pub fn an_observer_ceiling_home_that_holds_the_capability_draws_the_page_test() {
  let #(model, _) = showing(home.ObserverCeiling)
  assert list.contains(events(beneath(handlers(home.view(model)))), "keydown")
}

// --- the way in ----------------------------------------------------------------

// The rail offers "Agent feed" only on a home that holds the capability. Its
// click is beneath the sidebar's path, which every home admits already, and the
// entry says it is the current one while the page is shown.
pub fn the_rail_offers_the_feed_only_to_a_home_with_the_capability_test() {
  let asked = process.new_subject()
  let plain = connected(start(None, home.OperatorCeiling, asked))
  assert !string.contains(drawn(plain), "Agent feed")

  let held =
    connected(start(Some(capability(asked)), home.ObserverCeiling, asked))
  assert string.contains(drawn(held), "Agent feed")
  assert string.contains(drawn(held), "aria-pressed=\"false\"")

  // The entry adds one handler, a click beneath the sidebar's path.
  let beneath_rail = fn(model: home.Model) {
    list.filter(handlers(home.view(model)), string.starts_with(
      _,
      home.sidebar_path <> "\t",
    ))
  }
  let added =
    list.filter(beneath_rail(held), fn(key) {
      !list.contains(beneath_rail(plain), key)
    })
  assert events(added) == ["click"]
  let shown = run(held, home.InsightsOpened)
  assert string.contains(
    drawn(shown),
    "class=\"folder feed-entry\" title=\"What the agents found and chose in your sessions\" type=\"button\"",
  )
}

// --- a mark's way to the daemon -------------------------------------------------

// A mark asks the daemon once with the card's own view, the page draws it at
// once, and a second press while the save waits asks nothing.
pub fn a_mark_asks_the_daemon_once_and_the_page_draws_it_at_once_test() {
  let #(model, asked) = showing(home.OperatorCeiling)
  let _ = next_asked(asked)
  let model =
    run(
      model,
      home.InsightsPressed(insights.CardMarked(gateway_f60, feed.Noise)),
    )
  assert next_asked(asked)
    == Ok(
      Mark(insights.MarkChange(
        session: "s-gateway",
        card: "f60",
        view: "1.1.5.sample",
        mark: Some(feed.Noise),
      )),
    )
  let again =
    run(
      model,
      home.InsightsPressed(insights.CardMarked(gateway_f60, feed.Wrong)),
    )
  assert next_asked(asked) == Error(Nil)
  assert drawn(again) == drawn(model)
}

// A reply for a page that has left the pane changes nothing: the page that
// would draw it is gone, and the daemon has stored the mark either way.
pub fn a_reply_after_the_page_was_left_changes_nothing_test() {
  let #(model, asked) = showing(home.OperatorCeiling)
  let _ = next_asked(asked)

  // A save is genuinely pending when the page is left.
  let pressed =
    run(
      model,
      home.InsightsPressed(insights.CardMarked(gateway_f60, feed.Noise)),
    )
  assert next_asked(asked) != Error(Nil)
  let left = run(pressed, home.ShowingList)
  let after =
    run(
      left,
      home.InsightsReplied(gateway_f60, host.Stored(Some(feed.Mark(1, 1, 1)))),
    )
  assert drawn(after) == drawn(left)
}

// "Mark all caught up" and an ask or a session link reach the daemon through the
// capability and the home's own open, and a caught-up answer reads the data again.
pub fn the_pages_other_events_reach_the_daemon_through_the_capability_test() {
  let #(model, asked) = showing(home.OperatorCeiling)
  let _ = next_asked(asked)
  let _ = run(model, home.InsightsPressed(insights.SessionOpened("A")))
  assert next_asked(asked) == Ok(Opened("A"))
  let _ = run(model, home.InsightsPressed(insights.AskOpened("A")))
  assert next_asked(asked) == Ok(Opened("A"))
  let _ = run(model, home.InsightsCaughtUp(Ok(Nil)))
  assert next_asked(asked) == Ok(Read)
}

// --- the pane alone -----------------------------------------------------------

fn loaded() -> insights_pane.Pane {
  let #(pane, actions) =
    insights_pane.heard(
      insights_pane.open(7_400_000),
      fixture.context(),
      7_400_000,
    )
  assert actions == []
  pane
}

fn card_mark(
  pane: insights_pane.Pane,
  key: rule.CardKey,
) -> Option(feed.LineMark) {
  let found =
    list.find(pane.context.rows, fn(row) { row.session == key.session })
  case found {
    Ok(row) ->
      case list.find(row.cards, fn(card) { card.id == key.card }) {
        Ok(card) -> card.mark
        Error(Nil) -> None
      }
    Error(Nil) -> None
  }
}

// A re-read that the daemon refused arrives with no heads and every wanted
// session failed. The page keeps what it last read, and a session it never read
// stays failed.
pub fn a_refused_reread_keeps_what_the_page_last_read_test() {
  let full = fixture.context()
  let pane = loaded()
  let refused =
    rule.Context(
      ..full,
      heads: [],
      rows: [],
      failed: list.map(full.rows, fn(row) { row.session }),
    )
  let #(again, _) = insights_pane.heard(pane, refused, 7_400_001)

  assert again.context.heads == full.heads
  assert again.context.rows == full.rows
  assert again.context.failed == []

  // A session the page never read has nothing to keep.
  let #(fresh, _) =
    insights_pane.heard(insights_pane.open(7_400_000), refused, 7_400_001)
  assert fresh.context.rows == []
  assert fresh.context.heads == []
  assert fresh.context.failed == refused.failed
}

// A re-read whose heads the daemon refused has no heads, and so asks for no
// cards and lists no session as failed. The page keeps each session's head and
// row, rather than drawing cards that load forever.
pub fn a_reread_with_refused_heads_keeps_the_rows_test() {
  let full = fixture.context()
  let pane = loaded()
  let refused = rule.Context(..full, heads: [], rows: [], failed: [])
  let #(again, _) = insights_pane.heard(pane, refused, 7_400_001)

  assert again.context.heads == full.heads
  assert again.context.rows == full.rows
  assert again.context.failed == []
}

// A kept mark is in the data before the page is told the save is over, so the
// page draws the stored mark, and no save is left.
pub fn a_kept_mark_is_stored_before_the_page_hears_of_it_test() {
  let #(pane, actions) =
    insights_pane.update(
      loaded(),
      insights.CardMarked(gateway_f60, feed.Noise),
      7_400_000,
    )
  assert list.length(actions) == 1
  let #(pane, actions) =
    insights_pane.replied(
      pane,
      gateway_f60,
      host.Stored(Some(feed.Mark(1, 1, 1))),
    )
  assert actions == []
  assert card_mark(pane, gateway_f60) == Some(feed.Noise)
  assert pane.state.marks == insights.initial().marks
  assert insights_pane.deadline(pane) == None
}

// A refused mark leaves the data as it was and the page says the save failed.
pub fn a_refused_mark_leaves_the_data_alone_test() {
  let before = card_mark(loaded(), gateway_f60)
  let #(pane, _) =
    insights_pane.update(
      loaded(),
      insights.CardMarked(gateway_f60, feed.Noise),
      7_400_000,
    )
  let #(pane, _) = insights_pane.replied(pane, gateway_f60, host.Refused)
  assert card_mark(pane, gateway_f60) == before
  assert insights_pane.deadline(pane) == None
}

// A save the daemon never answers ends at its deadline as a failure, and the
// deadline is what the host says it is.
pub fn a_save_nobody_answers_ends_at_its_deadline_test() {
  let #(pane, _) =
    insights_pane.update(
      loaded(),
      insights.CardMarked(gateway_f60, feed.Noise),
      7_400_000,
    )
  assert insights_pane.deadline(pane) == Some(7_400_000 + host.save_timeout_ms)
  let #(pane, _) = insights_pane.ticked(pane, 7_400_000 + host.save_timeout_ms)
  assert insights_pane.deadline(pane) == None
  assert card_mark(pane, gateway_f60) == card_mark(loaded(), gateway_f60)
}

// An open card asks for its records once, however often the page is touched.
pub fn an_open_card_asks_for_its_records_once_test() {
  let #(pane, first) =
    insights_pane.update(loaded(), insights.CardToggled(gateway_f60), 7_400_000)
  assert first == [insights_pane.ReadSource(gateway_f60)]
  let #(pane, second) =
    insights_pane.update(pane, insights.NowToggled, 7_400_000)
  assert second == []
  let #(_, third) = insights_pane.update(pane, insights.NowToggled, 7_400_000)
  assert third == []
}
