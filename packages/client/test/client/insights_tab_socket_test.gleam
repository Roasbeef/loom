//// The session socket's rule for the Insights tab, held to the paths a real page
//// draws. The sockets of a page that holds the capability admit a `click` and one
//// `keydown` beneath `component.insights_prefix`, at every role, and the sockets
//// of a page that does not admit neither. Every handler the page draws beneath the
//// prefix is turned into the frame a browser would send and put to the socket, so
//// the path format the socket expects and the one Lustre produces cannot drift
//// apart without a failure here.

import client/daemon/ui_socket
import core/json as wire
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/element.{type Element}
import session_view/snapshot
import simplifile
import web_view/component
import web_view/insights_feed as feed
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/operator_page
import web_view/session_brief
import web_view/sessions

@external(erlang, "client_insights_keys_ffi", "handlers")
fn handlers(view: Element(message)) -> List(String)

// The made-up feed of the web view's tests, read from its package.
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

fn local() -> insights_pane.Local {
  insights_pane.Local(
    reads: insights_pane.Insights(
      read: fn(deliver) { deliver(context()) },
      inbox: fn(_) { Nil },
      source: fn(_, _) { Nil },
      mark: fn(_, _) { Nil },
      caught_up: fn(_, _) { Nil },
    ),
    clock: fn() { 7_400_000 },
    switch: None,
  )
}

fn start(held: option.Option(insights_pane.Local)) {
  component.Start(
    completion_models: [],
    completion_profiles: [],
    session_id: "session",
    label: None,
    workspace_digest: "",
    expected: snapshot.Expected("session", "epoch", "incarnation"),
    standing: component.unplaced,
    transport: component.Transport(
      insights: held,
      connect: fn(_, _) { Nil },
      transmit: fn(wire, frame) { process.send(wire, frame) },
      shut: fn(_) { Nil },
      now: fn() { 0 },
      sessions: fn(deliver) { deliver([]) },
      activity: fn(_, _) { Nil },
      open: fn(_) { sessions.Declined(sessions.NotHeld) },
      resume: fn(_, _) { Nil },
      invite: None,
      home: None,
      rename: None,
      shareable: None,
      peers: None,
      attention: None,
      worktree: None,
      logins: None,
      manage: None,
    ),
  )
}

// A page that holds the capability and has heard the context.
fn showing() -> component.Model(process.Subject(String)) {
  let #(model, _) =
    component.update(
      component.new(start(Some(local()))),
      component.InsightsHeard(context()),
    )
  model
}

fn frame_of(key: String) -> String {
  let assert [path, name] = string.split(key, "\n")
    as "a key is a path and a name"
  let event = case name {
    "keydown" ->
      "{\"key\":\"u\",\"shiftKey\":false,\"ctrlKey\":false,\"altKey\":false,\"metaKey\":false,\"repeat\":false,\"target\":{\"tagName\":\"DIV\"}}"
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
  list.filter(keys, string.starts_with(_, component.insights_prefix))
}

// Every handler the tab draws, at the path the browser sends, is admitted by the
// sockets of a page that holds the capability, at every role. The tab has both
// kinds of handler, so the check is not vacuous.
pub fn the_sockets_admit_every_handler_the_tab_draws_test() {
  let model = showing()
  let observed = inside(handlers(component.view(model)))
  let operated = inside(handlers(operator_page.view(model)))
  assert list.contains(list.map(observed, event_of), "keydown")
  assert list.contains(list.map(observed, event_of), "click")
  assert observed == operated

  list.each(observed, fn(key) {
    assert ui_socket.observer_accepts_with_insights(frame_of(key))
    assert ui_socket.operator_accepts_with_insights(frame_of(key))
    assert ui_socket.owner_accepts_with_insights(frame_of(key))
  })
}

// The sockets of a page that does not hold it admit no key press, and an
// observer's admits nothing at all. An operator's socket has always admitted a
// click anywhere, since Lustre drops one with no handler at its path.
pub fn the_sockets_of_a_page_without_the_capability_admit_no_key_test() {
  let keys = inside(handlers(component.view(showing())))
  assert keys != []

  list.each(keys, fn(key) {
    assert !ui_socket.observer_accepts(frame_of(key))
    case event_of(key) {
      "keydown" -> {
        assert !ui_socket.operator_accepts(frame_of(key))
        assert !ui_socket.owner_accepts(frame_of(key))
      }
      _ -> Nil
    }
  })
}

// A tab of the old format, with a tab where Lustre puts a carriage return, is
// admitted by nothing.
pub fn the_old_tab_format_is_admitted_at_no_role_test() {
  let keys = inside(handlers(component.view(showing())))
  assert keys != []

  list.each(keys, fn(key) {
    let tabbed =
      string.replace(
        key,
        component.insights_prefix,
        component.insights_path <> "\t",
      )
    assert !ui_socket.observer_accepts_with_insights(frame_of(tabbed))
  })
}

// Nothing else widens: a `keydown` anywhere else, a `submit` or a `change` in the
// tab, a second key press in a frame, and an observer's batch are all dropped.
pub fn the_tab_widens_nothing_else_test() {
  let inside_path = component.insights_prefix <> "0"
  let key = frame_of(inside_path <> "\nkeydown")
  let click = frame_of(inside_path <> "\nclick")

  assert !ui_socket.operator_accepts_with_insights(frame_of(
    component.older_path <> "\nkeydown",
  ))
  assert !ui_socket.operator_accepts(key)
  assert !ui_socket.operator_accepts_with_insights(frame_of(
    inside_path <> "\nchange",
  ))
  assert !ui_socket.observer_accepts_with_insights(frame_of(
    inside_path <> "\nsubmit",
  ))
  assert ui_socket.observer_accepts_with_insights(click)

  let two = "{\"kind\":3,\"messages\":[" <> key <> "," <> key <> "]}"
  let one = "{\"kind\":3,\"messages\":[" <> key <> "," <> click <> "]}"
  assert !ui_socket.operator_accepts_with_insights(two)
  assert ui_socket.operator_accepts_with_insights(one)
  assert !ui_socket.observer_accepts_with_insights(one)
}

// The sample's one session that is off, alone, as a session's own page has it.
fn only_off() -> rule.Context {
  let all = context()

  rule.Context(
    sessions: list.filter(all.sessions, fn(known) { known.session == "s-play" }),
    needs: list.filter(all.needs, fn(needs) { needs.session == "s-play" }),
    heads: list.filter(all.heads, fn(head) { head.session == "s-play" }),
    rows: list.filter(all.rows, fn(row) { row.session == "s-play" }),
    failed: [],
  )
}

fn off_page(
  switch: option.Option(
    fn(insights_pane.Switch, fn(insights_pane.Switched) -> Nil) -> Nil,
  ),
) -> component.Model(process.Subject(String)) {
  let held = insights_pane.Local(..local(), switch:)
  let #(model, _) =
    component.update(
      component.new(start(Some(held))),
      component.InsightsHeard(only_off()),
    )
  model
}

// The owner's off session draws the offer, and the click on it is admitted by
// every role's socket at the path Lustre gives it; a page without the switch, an
// observer's or a member's, draws no such handler, so there is nothing to send.
pub fn the_switch_controls_are_the_owners_and_admitted_as_clicks_test() {
  let owner = off_page(Some(fn(_, _) { Nil }))
  let others = off_page(None)

  let drawn = inside(handlers(component.view(owner)))
  assert drawn != []
  assert list.all(drawn, fn(key) { event_of(key) == "click" })
  assert string.contains(
    element.to_string(component.view(owner)),
    "Turn on insights for this session",
  )
  list.each(drawn, fn(key) {
    assert ui_socket.observer_accepts_with_insights(frame_of(key))
    assert ui_socket.operator_accepts_with_insights(frame_of(key))
    assert ui_socket.owner_accepts_with_insights(frame_of(key))
  })

  assert inside(handlers(component.view(others))) == []
  assert inside(handlers(operator_page.view(others))) == []
  assert !string.contains(
    element.to_string(component.view(others)),
    "Turn on insights",
  )
}

// A page that holds no capability at all, the flag being off, draws no tab.
pub fn a_page_with_the_flag_off_draws_no_tab_test() {
  let model = component.new(start(None))
  let html = element.to_string(component.view(model))
  assert !string.contains(html, "pane-insights")
  assert !string.contains(html, "Turn on insights")
}

// For every frame outside the tab's prefix, each socket that holds the capability
// answers as the same role's socket without it: the capability adds the tab's
// region and nothing else. The frames are the other regions' clicks and keys, the
// region's own path, a sibling that shares its digits, other events, a batch, and
// text that is no frame.
pub fn each_socket_with_the_tab_equals_its_base_outside_the_prefix_test() {
  let outside = [
    frame_of("0\t3\t0\nclick"),
    frame_of("0\t3\t7\nclick"),
    frame_of("0\t3\t70\nclick"),
    frame_of("0\t3\t7\nkeydown"),
    frame_of("0\t3\t6\r0\nclick"),
    frame_of("0\t3\t6\nkeydown"),
    frame_of("0\t1\nsubmit"),
    frame_of("0\t1\nchange"),
    frame_of("0\t2\ninput"),
    frame_of(component.older_path <> "\nclick"),
    "{\"kind\":3,\"messages\":[" <> frame_of("0\t3\t0\nclick") <> "]}",
    "{\"kind\":1,\"name\":\"submit\"}",
    "not a frame",
    "",
  ]
  let roles = [
    #(ui_socket.observer_accepts, ui_socket.observer_accepts_with_insights),
    #(ui_socket.operator_accepts, ui_socket.operator_accepts_with_insights),
    #(ui_socket.owner_accepts, ui_socket.owner_accepts_with_insights),
  ]

  list.each(roles, fn(role) {
    let #(base, with_tab) = role
    list.each(outside, fn(frame) {
      assert with_tab(frame) == base(frame)
    })
  })
}
