//// The home socket's rule for the Insights page, held to the paths a real home
//// draws. `ui_socket_test` pins the rule with frames written by hand. These
//// tests take every handler of a home that is showing the page, build the frame
//// a browser would send for it, and ask the socket, so the path format the
//// socket expects and the one Lustre produces cannot drift apart without a
//// failure here.

import client/daemon/ui_socket
import core/json as wire
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/effect
import lustre/element.{type Element}
import simplifile
import web_view/home
import web_view/insights_feed as feed
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/sessions.{type Entry, Entry, Live}
import web_view/signins

@external(erlang, "client_insights_keys_ffi", "handlers")
fn handlers(view: Element(message)) -> List(String)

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

// The made-up feed of the web view's tests, read from its package: the heads and
// the rows, with every session known and none needing the reader.
fn context() -> rule.Context {
  let assert Ok(text) =
    simplifile.read("../web_view/test/insights_feed_sample.json")
    as "the sample reads"
  let assert Ok(top) = wire.parse(text) as "the sample parses"
  let assert wire.Object(members) = top as "the sample is an object"
  let assert Ok(heads) = list.key_find(members, "heads") as "it has heads"
  let assert Ok(rows) = list.key_find(members, "cards") as "it has cards"
  let assert Ok(heads) = feed.decode_heads(heads) as "the heads decode"
  let assert Ok(rows) = feed.decode_rows(rows) as "the rows decode"

  rule.Context(
    sessions: list.map(heads.heads, fn(head) {
      rule.Known(
        session: head.session,
        name: session_brief.untrusted(head.session),
        workspace: session_brief.untrusted("space"),
      )
    }),
    needs: list.map(heads.heads, fn(head) {
      rule.Needs(
        session: head.session,
        run: rule.Idle,
        run_at: None,
        check: rule.Checked,
        asks: [],
        approvals: 0,
        stuck: 0,
      )
    }),
    heads: heads.heads,
    rows: rows.rows,
    failed: [],
  )
}

fn start(held: Option(insights_pane.Insights), ceiling: home.Ceiling) {
  home.Start(
    name: "Alice",
    ceiling:,
    refresh_ms: 5,
    sessions: fn(deliver) { deliver(home.Listed(listing())) },
    open: fn(_) { sessions.Declined(sessions.NotHeld) },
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

fn capability() -> insights_pane.Insights {
  insights_pane.Insights(
    read: fn(deliver) { deliver(context()) },
    inbox: fn(_) { Nil },
    source: fn(_, _) { Nil },
    mark: fn(_, _) { Nil },
    caught_up: fn(_, _) { Nil },
  )
}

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

fn showing(ceiling: home.Ceiling) -> home.Model {
  let listed =
    run(home.new(start(Some(capability()), ceiling)), home.ShowingList)
  let connected = run(listed, home.TimerReady(process.new_subject()))
  run(connected, home.InsightsOpened)
}

// The frame a browser sends for a handler: its path and its event's name, with
// an event of the shape the page asked for.
fn frame_of(key: String) -> String {
  let assert [path, name] = string.split(key, "\n")
    as "a key is a path and a name"
  let event = case name {
    "keydown" ->
      "{\"key\":\"u\",\"shiftKey\":false,\"ctrlKey\":false,\"altKey\":false,\"metaKey\":false,\"repeat\":false,\"target\":{\"tagName\":\"DIV\"}}"
    "change" -> "{\"target\":{\"value\":\"all\"}}"
    _ -> "{}"
  }

  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\""
  <> name
  <> "\",\"event\":"
  <> event
  <> "}"
}

fn event_of(key: String) -> String {
  let assert [_, name] = string.split(key, "\n") as "a key is a path and a name"
  name
}

fn inside(keys: List(String)) -> List(String) {
  list.filter(keys, string.starts_with(_, home.insights_prefix))
}

// Every handler the page draws, at the path the browser sends, is admitted by the
// socket of a home that holds the capability, at every right the home can hold.
// The page has all three kinds of handler, so the check is not vacuous.
pub fn the_socket_admits_every_handler_the_page_draws_test() {
  let keys = inside(handlers(home.view(showing(home.OperatorCeiling))))
  let events = list.map(keys, event_of)
  assert list.contains(events, "keydown")
  assert list.contains(events, "change")
  assert list.contains(events, "click")
  list.each(keys, fn(key) {
    assert ui_socket.home_accepts_with_insights(frame_of(key))
    assert ui_socket.home_owner_accepts_with_insights(frame_of(key))
    assert ui_socket.home_admin_accepts_with_insights(frame_of(key))
  })
}

// A home that does not hold the capability admits none of them.
pub fn the_socket_of_a_home_without_the_capability_admits_none_test() {
  let keys = inside(handlers(home.view(showing(home.OperatorCeiling))))
  assert keys != []
  list.each(keys, fn(key) {
    assert !ui_socket.home_accepts(frame_of(key))
    assert !ui_socket.home_owner_accepts(frame_of(key))
    assert !ui_socket.home_admin_accepts(frame_of(key))
  })
}

// An observer-ceiling home draws the page and its socket admits the same handlers.
pub fn an_observer_ceiling_home_is_admitted_the_same_handlers_test() {
  let keys = inside(handlers(home.view(showing(home.ObserverCeiling))))
  assert list.contains(list.map(keys, event_of), "keydown")
  list.each(keys, fn(key) {
    assert ui_socket.home_accepts_with_insights(frame_of(key))
  })
}

// The paths of the old format, a tab where Lustre puts a carriage return, are
// admitted by nothing, so the drift this test exists for is a failure.
pub fn the_old_tab_format_is_admitted_at_no_right_test() {
  let keys = inside(handlers(home.view(showing(home.OperatorCeiling))))

  // An empty page would pass the loop below without testing anything.
  assert keys != []

  list.each(keys, fn(key) {
    let tabbed =
      string.replace(key, home.insights_prefix, home.insights_path <> "\t")
    assert !ui_socket.home_accepts_with_insights(frame_of(tabbed))
    assert !ui_socket.home_owner_accepts_with_insights(frame_of(tabbed))
    assert !ui_socket.home_admin_accepts_with_insights(frame_of(tabbed))
  })
}
