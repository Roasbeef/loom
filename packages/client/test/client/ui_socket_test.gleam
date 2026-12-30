//// The page socket starts the component its admitted role calls for, and
//// passes on only the browser messages that component attaches handlers for
//// (protocol-change/051, the operator addendum and the addendum on history
//// paging and on strand focus). An observer's page takes one kind of browser
//// message, a click, at the "Load older" button's fixed path or beneath the
//// agent strip's chip list, and has no composer; an operator's takes a click
//// and a submit and nothing else.

import client/daemon/manager
import client/daemon/root
import client/daemon/ui_relay
import client/daemon/ui_sessions
import client/daemon/ui_socket
import client/project_standing
import gleam/erlang/process
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import lustre
import lustre/effect
import lustre/element
import session_view/snapshot
import storage/access
import storage/catalogue
import web_view/admin
import web_view/component
import web_view/home
import web_view/image
import web_view/invites
import web_view/remembered
import web_view/sessions

// A page whose transport never opens: what is under test is which
// component starts and what reaches it, not the session.
fn start() -> component.Start(ui_relay.Relay) {
  component.Start(
    completion_models: [],
    completion_profiles: [],
    session_id: "A",
    label: None,
    workspace_digest: "",
    expected: snapshot.Expected("A", "epoch", "incarnation"),
    standing: component.unplaced,
    transport: component.Transport(
      insights: None,
      connect: fn(_, _) { Nil },
      transmit: ui_relay.transmit,
      shut: ui_relay.shut,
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

// How long a wait for something that will arrive lasts, in milliseconds. A
// started page, a read task and a reply each end the wait when they arrive, so
// the bound only has to outlast the slowest scheduling the parallel client run
// produces, and a passing test never spends it.
const patience_ms = 30_000

// The first thing a started page sends its browser is the mount: the whole
// rendered tree.
fn mounted(page: ui_socket.Page) -> String {
  let assert Ok(mount) = process.selector_receive(page.frames, patience_ms)
    as "the page sends its mount"
  json.to_string(mount)
}

pub fn an_observer_gets_the_observers_page_test() {
  let assert Ok(page) = ui_socket.start_page(ui_socket.Observing, start())
    as "the observer's page starts"
  let tree = mounted(page)
  assert string.contains(tree, "observer-bar")
  assert !string.contains(tree, "composer")
  assert !string.contains(tree, "textarea")

  // A forged submit is dropped by the socket before the component sees it,
  // so nothing is redrawn.
  page.forward(
    "{\"kind\":1,\"path\":\"0\",\"name\":\"submit\",\"event\":{\"detail\":{\"formData\":[[\"draft\",\"hi\"]]}}}",
  )
  assert process.selector_receive(page.frames, 200) == Error(Nil)
  page.shutdown()
}

// A blocked initializer must end within Lustre's existing start budget, and
// its component must be gone before a fresh admission can own that transport.
// The startup log records the fixed timeout category, never the callback data.
// The page's own application connects its transport after it has started, so
// nothing a transport does can hold its start. The start is held here by an
// application whose `init` blocks, through the function every page starts by.
pub fn a_timed_out_component_retires_its_initializer_test() {
  let reached = process.new_subject()
  let blocked =
    lustre.application(
      fn(_start: Nil) {
        let gate = process.new_subject()
        process.send(reached, process.self())
        let _ = process.receive(gate, patience_ms)
        #(Nil, effect.none())
      },
      fn(model: Nil, _message: Nil) { #(model, effect.none()) },
      fn(_model: Nil) { element.none() },
    )
  let assert Error(Nil) = ui_socket.launch(blocked, Nil, fn(_frame) { False })
    as "the component keeps its bounded initializer"
  let assert Ok(pid) = process.receive(reached, patience_ms)
    as "the component reached the deliberately blocked initializer"
  let watch = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(patience_ms)
    as "the timed-out component is reaped"
  assert !process.is_alive(pid)
}

pub fn an_operator_gets_the_operators_page_test() {
  list.each([ui_socket.Operating, ui_socket.Owning], fn(role) {
    let assert Ok(page) = ui_socket.start_page(role, start())
      as "the operator's page starts"
    let tree = mounted(page)
    assert string.contains(tree, "composer")
    assert !string.contains(tree, "observer-bar")

    // The page's only handlers are the cards' clicks and the composer's
    // submit. No key handler exists, so no keystroke can decide a card.
    assert string.contains(tree, "\"submit\"")
    assert !string.contains(tree, "keydown")
    assert !string.contains(tree, "keyup")
    assert !string.contains(tree, "keypress")
    page.shutdown()
  })
}

// Protocol-change/051, the addendum on history paging: an observer's socket
// admits one event, the "Load older" click at its fixed path, and drops
// every other frame: a submit, a click anywhere else, a forged event name
// at the button's path, a batch, a frame of another kind and a malformed
// one.
pub fn an_observer_socket_accepts_only_the_older_click_test() {
  let path = json.to_string(json.string(component.older_path))
  let at = fn(name) {
    "{\"kind\":1,\"path\":"
    <> path
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  assert ui_socket.observer_accepts(at("click"))
  list.each(
    [
      at("submit"),
      at("keydown"),
      at("clicked"),
      "{\"kind\":1,\"path\":\"0\\t4\\t0\",\"name\":\"submit\",\"event\":{}}",
      "{\"kind\":1,\"path\":\"0\\t3\\t1\",\"name\":\"click\",\"event\":{}}",
      "{\"kind\":1,\"name\":\"click\"}",
      "{\"kind\":3,\"messages\":[" <> at("click") <> "]}",
      "{\"kind\":0,\"name\":\"route\",\"value\":\"/elsewhere\"}",
      "{\"kind\":2,\"name\":\"value\"}",
      "not json",
      "",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Protocol-change/051, the addendum on strand focus: an observer's socket
// also admits a click beneath the agent strip's chip list, where each handler
// is a chip's button, and nothing else beside that list or the older button.
pub fn an_observer_socket_accepts_a_chip_click_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let chip = component.strip_path <> "\t2\t1"
  assert ui_socket.observer_accepts(click_at(chip, "click"))
  list.each(
    [
      // The list itself, a sibling of it whose path shares the digits, and
      // the panel's title and its parents.
      click_at(component.strip_path, "click"),
      click_at(component.strip_path <> "0\t2", "click"),
      click_at("0\t3\t1\t1\t0", "click"),
      click_at("0\t3\t0", "click"),
      click_at("0\t3\t1", "click"),
      click_at("0\t3", "click"),

      // Another event at a chip's path.
      click_at(chip, "submit"),
      click_at(chip, "keydown"),
      click_at(chip, "input"),

      // A batch, even of chip clicks, is not admitted.
      "{\"kind\":3,\"messages\":[" <> click_at(chip, "click") <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Protocol-change/070: an observer's socket admits a click at the divider of a
// settled turn's work, at its exact path, and not at its neighbours: another
// place in the row, a key that is not a work's, a forged number, another event
// at the divider's path, or a batch.
pub fn an_observer_socket_accepts_a_divider_click_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let divider = "0\t2\t1\t1\twork:12.0\t1\t0\t0"
  assert ui_socket.observer_accepts(click_at(divider, "click"))
  assert ui_socket.observer_accepts(click_at(
    "0\t2\t1\t1\twork:window-start\t1\t0\t0",
    "click",
  ))
  list.each(
    [
      // The row, its body, the work's element and a step beneath it.
      click_at("0\t2\t1\t1\twork:12.0", "click"),
      click_at("0\t2\t1\t1\twork:12.0\t1", "click"),
      click_at("0\t2\t1\t1\twork:12.0\t1\t0", "click"),
      click_at(divider <> "\t0", "click"),
      click_at("0\t2\t1\t1\twork:12.0\t1\t0\t1", "click"),

      // A piece that is not a turn's work, and keys that are not a work's.
      click_at("0\t2\t1\t1\t12.0\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\tlive\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\twork:12\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\twork:-1.0\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\twork:012.0\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\twork:12.0.1\t1\t0\t0", "click"),
      click_at("0\t2\t1\t1\twork:\t1\t0\t0", "click"),

      // The lane's other children and the older button's neighbours.
      click_at("0\t2\t1\t0\twork:12.0\t1\t0\t0", "click"),
      click_at("0\t2\t0\t1\twork:12.0\t1\t0\t0", "click"),

      // Another event at the divider's path, and a batch.
      click_at(divider, "submit"),
      click_at(divider, "keydown"),
      "{\"kind\":3,\"messages\":[" <> click_at(divider, "click") <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Protocol-change/065, the second pull request: an observer's socket admits one
// more click, at the "Home" button's exact path, and not its neighbours in the
// top bar, anything beneath it, another event at it, or the path inside a
// batch.
pub fn an_observer_socket_accepts_the_home_click_at_its_exact_path_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  assert ui_socket.observer_accepts(click_at(component.home_path, "click"))
  list.each(
    [
      click_at(component.home_path, "submit"),
      click_at(component.home_path, "keydown"),
      click_at(component.home_path <> "\t0", "click"),
      click_at("0\t0", "click"),
      click_at("0\t0\t0", "click"),
      click_at("0\t0\t2", "click"),
      click_at("0\t0\t11", "click"),
      "{\"kind\":3,\"messages\":["
        <> click_at(component.home_path, "click")
        <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Protocol-change/075: an observer's socket admits a click at the context
// breakdown's Refresh button and not at its sibling, Compact now, which only
// the operator's page draws, nor beneath the figure, nor another event.
pub fn an_observer_socket_accepts_the_context_refresh_click_only_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let refresh = component.context_refresh_path
  assert ui_socket.observer_accepts(click_at(refresh, "click"))
  list.each(
    [
      click_at(refresh, "submit"),
      click_at(refresh <> "\t0", "click"),
      click_at(string.drop_end(refresh, 1) <> "1", "click"),
      click_at("0\t0\t5\t0", "click"),
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Only a page opened from a home is handed the capability to go home: a page
// a link for one session opened is not, so it draws no button and cannot call.
pub fn only_a_workspace_page_is_handed_the_way_home_test() {
  let ask = fn() { sessions.Declined(sessions.NoHome) }
  assert ui_socket.home_capability(ui_sessions.OneSession, ask) == None
  let assert Some(_) = ui_socket.home_capability(ui_sessions.Workspace, ask)
}

// Protocol-change/065, the second pull request: the home's socket admits a
// click beneath the sessions table's section or the sidebar's column, where a
// running session's row is, and nothing else.
pub fn the_home_socket_admits_only_a_click_on_a_row_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let table_row = home.table_path <> "\t1\t2\t0\t0\t0"
  let sidebar_row = home.sidebar_path <> "\t1\t1\t0\t0"
  assert ui_socket.home_accepts(click_at(table_row, "click"))
  assert ui_socket.home_accepts(click_at(sidebar_row, "click"))
  assert ui_socket.home_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_at(table_row, "click")
    <> ","
    <> click_at(sidebar_row, "click")
    <> "]}",
  )
  list.each(
    [
      // The regions themselves and a sibling that shares their digits.
      click_at(home.table_path, "click"),
      click_at(home.sidebar_path, "click"),
      click_at(home.table_path <> "0\t1", "click"),
      click_at(home.sidebar_path <> "0\t1", "click"),

      // The frame's other children, the top bar's and the centre's others.
      click_at("0\t0\t1", "click"),
      click_at("0\t2\t0", "click"),
      click_at("0\t2\t2", "click"),
      click_at("0\t3", "click"),
      click_at("0", "click"),

      // Another event at a row, or none at all.
      click_at(table_row, "submit"),
      click_at(table_row, "keydown"),
      click_at(sidebar_row, "input"),
      "{\"kind\":1,\"name\":\"click\"}",

      // A batch with one message outside a row, an empty one and other kinds.
      "{\"kind\":3,\"messages\":["
        <> click_at(table_row, "click")
        <> ","
        <> click_at("0\t0\t1", "click")
        <> "]}",
      "{\"kind\":3,\"messages\":[]}",
      "{\"kind\":0,\"name\":\"route\",\"value\":\"/elsewhere\"}",
      "{\"kind\":2,\"name\":\"value\"}",
      "not json",
      "",
    ],
    fn(frame) {
      assert !ui_socket.home_accepts(frame)
    },
  )
}

// Protocol-change/051, the addendum on the marker relay: the transcript's dots
// and tags, the breadcrumb's link and a strand view's back link carry a marker
// and no handler, and the socket admits a click at none of them. A click at a
// path in the lane's rows, in the centre before the lane, or in the panel
// after the list is dropped, so a forged click at a marker's place asks for
// nothing, and the cards the shell presses in their place are the only clicks
// that focus a strand.
pub fn an_observer_socket_drops_a_click_on_a_marker_test() {
  let click_at = fn(path) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\"click\",\"event\":{}}"
  }
  list.each(
    [
      // A dot, and a tag inside a spawn card, under the lane's rows.
      "0\t2\t1\t1\t2.0/0\t0",
      "0\t2\t1\t1\t2.0/0\t1\t0\t0\t1",

      // The breadcrumb's link (its child 4; child 5 is the key hint), before
      // the lane in the centre.
      "0\t2\t0\t4",

      // A strand view's back link, after the list in the Strands pane, and a
      // path in the panes after it.
      "0\t3\t0\t2\t0",
      "0\t3\t1\t3\t0",
      "0\t3\t2\t1",
    ],
    fn(path) {
      assert !ui_socket.observer_accepts(click_at(path))
    },
  )

  // What the shell presses instead is a card, which is admitted.
  assert ui_socket.observer_accepts(click_at(component.strip_path <> "\t3\t0"))
}

// The live rail's one handler is an insight's button, whole or folded,, at the exact
// path `component.rail_click` names (protocol-change/051, the addendum on the
// live rail). An observer's socket admits a click there and nothing else new:
// not the rail's own path, not any other path beneath it (the pinned group's,
// the title's, the list's), not a path with a different shape or a number that
// is not a position, its neighbours in the Strands pane, another event, or a
// batch. The operator's admits the click as it admits any click that is not an
// owner's control.
pub fn the_rail_admits_an_insights_click_and_nothing_else_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let insight = component.rail_path <> "\t1\t1\t1\t2\t0"
  assert component.rail_click(insight)
  assert ui_socket.observer_accepts(click_at(insight, "click"))
  assert ui_socket.operator_accepts(click_at(insight, "click"))
  assert ui_socket.owner_accepts(click_at(insight, "click"))

  list.each(
    [
      click_at(component.rail_path, "click"),
      click_at(component.rail_path <> "\t1", "click"),
      click_at(component.rail_path <> "\t1\t0\t1\t2\t0", "click"),
      click_at(component.rail_path <> "\t0", "click"),
      click_at(component.rail_path <> "\t1\t1\t1\t2", "click"),
      click_at(component.rail_path <> "\t1\t1\t1\t2\t0\t0", "click"),
      click_at(component.rail_path <> "\t1\t1\t1\t-1\t0", "click"),
      click_at(component.rail_path <> "\t1\t1\t1\tx\t0", "click"),
      click_at(component.rail_path <> "\t1\t1\t1\t02\t0", "click"),
      click_at(component.rail_path <> "0\t1\t1\t1\t2\t0", "click"),
      click_at("0\t3\t0\t3\t0", "click"),
      click_at("0\t3\t0\t5\t0", "click"),
      click_at(insight, "submit"),
      click_at(insight, "keydown"),
      click_at(insight, "input"),
      "{\"kind\":3,\"messages\":[" <> click_at(insight, "click") <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

pub fn an_operator_socket_accepts_only_its_two_events_test() {
  assert ui_socket.operator_accepts("{\"kind\":1,\"name\":\"click\"}")
  assert ui_socket.operator_accepts("{\"kind\":1,\"name\":\"submit\"}")
  assert ui_socket.operator_accepts(
    "{\"kind\":3,\"messages\":[{\"kind\":1,\"name\":\"click\"},{\"kind\":1,\"name\":\"submit\"}]}",
  )
  list.each(
    [
      "{\"kind\":1,\"name\":\"keydown\"}",
      "{\"kind\":1,\"name\":\"input\"}",
      "{\"kind\":0,\"name\":\"route\",\"value\":\"/elsewhere\"}",
      "{\"kind\":2,\"name\":\"value\"}",
      "{\"kind\":4,\"key\":\"k\"}",
      "{\"kind\":3,\"messages\":[]}",
      "{\"kind\":3,\"messages\":[{\"kind\":1,\"name\":\"click\"},{\"kind\":1,\"name\":\"keydown\"}]}",
      "{\"kind\":1}",
      "not json",
    ],
    fn(frame) {
      assert !ui_socket.operator_accepts(frame)
    },
  )
}

// A click at `path` on the page.
fn click_on(path: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"click\",\"event\":{}}"
}

// Protocol-change/051, the addendum on inviting from the session page: only
// an owner's socket admits a click at or beneath the invitation control's
// path. A member operator's socket drops it, alone or inside a batch, and
// still admits the same click anywhere else, so the sidebar's buttons and the
// approval cards are unaffected.
pub fn only_an_owners_socket_admits_the_invitation_click_test() {
  let at = component.invite_path
  let beneath = at <> "\t1"
  list.each([at, beneath, at <> "\t2\t0"], fn(path) {
    assert ui_socket.owner_accepts(click_on(path))
    assert !ui_socket.operator_accepts(click_on(path))
    assert !ui_socket.observer_accepts(click_on(path))
    assert !ui_socket.operator_accepts(
      "{\"kind\":3,\"messages\":["
      <> click_on(component.sidebar_path <> "\t0")
      <> ","
      <> click_on(path)
      <> "]}",
    )
    assert ui_socket.owner_accepts(
      "{\"kind\":3,\"messages\":["
      <> click_on(component.sidebar_path <> "\t0")
      <> ","
      <> click_on(path)
      <> "]}",
    )
  })

  // Neighbours of the path are not the control: the pane's title, its list, a
  // sibling pane and a path that only begins with the same digits.
  list.each(
    [
      "0\t3\t2\t0",
      "0\t3\t2\t1",
      "0\t3\t1\t2",
      "0\t3\t2\t20",
      component.sidebar_path <> "\t2",
    ],
    fn(path) {
      assert ui_socket.operator_accepts(click_on(path))
    },
  )
}

// The owner's socket takes the same two events and no more: a key, an input
// or a frame of another kind is dropped there too.
pub fn an_owners_socket_takes_no_more_than_the_operators_events_test() {
  assert ui_socket.owner_accepts("{\"kind\":1,\"name\":\"click\"}")
  assert ui_socket.owner_accepts("{\"kind\":1,\"name\":\"submit\"}")
  list.each(
    [
      "{\"kind\":1,\"name\":\"keydown\"}",
      "{\"kind\":1,\"name\":\"input\"}",
      "{\"kind\":3,\"messages\":[]}",
      "{\"kind\":2,\"name\":\"value\"}",
      "not json",
    ],
    fn(frame) {
      assert !ui_socket.owner_accepts(frame)
    },
  )
}

// A forged click at the control's path on a member operator's page is dropped
// before the component sees it, so nothing is redrawn.
pub fn a_member_operators_page_drops_the_invitation_click_test() {
  let assert Ok(page) = ui_socket.start_page(ui_socket.Operating, start())
    as "the member operator's page starts"
  let _ = mounted(page)
  page.forward(
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(component.invite_path <> "\t0"))
    <> ",\"name\":\"click\",\"event\":{}}",
  )
  assert process.selector_receive(page.frames, 200) == Error(Nil)
  page.shutdown()
}

// An owner control's region is closed to a member operator's socket whether the
// path continues with a tab or, inside a mapped subtree, with the subtree
// separator. The owner's socket admits both.
pub fn a_member_operators_socket_drops_a_mapped_owner_region_test() {
  list.each(
    [
      component.invite_path,
      component.invite_path <> "\t0",
      component.invite_path <> "\r0\t1",
      component.rename_path <> "\r0",
      component.peers_path <> "\r0\t2",
    ],
    fn(path) {
      assert !ui_socket.operator_accepts(click_on(path))
      assert ui_socket.owner_accepts(click_on(path))
    },
  )

  // A path that merely begins with the same digits is not the region.
  assert ui_socket.operator_accepts(click_on(component.invite_path <> "0"))
}

// The session controls sit beneath their own path in the Session pane, which
// is not the invitation's: a member operator's socket admits a click or a
// submit there, and an observer's admits neither.
pub fn the_session_controls_are_admitted_for_an_operator_not_an_observer_test() {
  let beneath = component.session_controls_path <> "\t1\t0\t0"
  assert ui_socket.operator_accepts(click_on(beneath))
  assert ui_socket.owner_accepts(click_on(beneath))
  assert !ui_socket.observer_accepts(click_on(beneath))
  assert !string.starts_with(
    component.session_controls_path,
    component.invite_path,
  )
}

fn view(status: manager.Status) -> manager.View {
  manager.View(
    registration: catalogue.Registration(
      id: "0192-abcd",
      path: "/private/db/secret.sqlite",
      workspace: "/src/loom",
      name: "web ui",
      configuration: "config-ref",
      created_at: 1_790_000_000_000,
      request_key: "request-key",
      state: catalogue.Saved,
      profile: option.None,
      model: option.None,
      executor: "",
      pool: "",
      subtitle: option.None,
    ),
    status:,
  )
}

// A project's router and workers carry their standing into the entries the home
// reads, and a session the catalogue gives no standing is ordinary. The home's
// lists keep only the ordinary entries and its inbox reads the others, listing
// one only while it waits on an approval, an ask or a stuck strand.
pub fn a_project_session_carries_its_standing_into_the_home_entries_test() {
  let named = fn(id) {
    manager.View(
      ..view(manager.Saved),
      registration: catalogue.Registration(
        ..view(manager.Saved).registration,
        id:,
      ),
    )
  }
  let entries =
    ui_socket.entries_with_standings(
      [named("own"), named("router"), named("worker")],
      [
        #("router", project_standing.Router("p-1")),
        #("worker", project_standing.Worker("p-1", "t-a", 2)),
      ],
    )

  assert list.map(entries, fn(entry) { entry.standing })
    == [
      sessions.Ordinary,
      sessions.ProjectRouter("p-1"),
      sessions.ProjectWorker("p-1", "t-a"),
    ]
  assert list.filter(entries, fn(entry) { entry.standing == sessions.Ordinary })
    |> list.map(fn(entry) { entry.id })
    == ["own"]
}

// The sidebar's entry carries what a reader is shown and nothing of the
// registration's path, request key or configuration reference: the entry type
// has no field for them.
pub fn a_listed_entry_names_the_session_and_nothing_private_test() {
  let entry = ui_socket.listed_entry(view(manager.Saved))
  assert entry
    == sessions.Entry(
      id: "0192-abcd",
      name: "web ui",
      workspace: "/src/loom",
      created_at: 1_790_000_000_000,
      residency: sessions.Saved,
      subtitle: option.None,
      role: option.None,
      project: None,
      executor: None,
      standing: sessions.Ordinary,
    )
  assert !string.contains(string.inspect(entry), "secret.sqlite")
  assert !string.contains(string.inspect(entry), "request-key")
  assert !string.contains(string.inspect(entry), "config-ref")
}

// A session on an executor (protocol-change/078) carries the executor beside
// its registered name, and a local session carries none. Its name is not a
// directory, so no project is looked up for it: a repository that happens to
// have the same name relative to the daemon's working directory is not its
// project.
pub fn a_listed_entry_names_the_executor_of_a_remote_session_test() {
  let remote =
    manager.View(
      registration: catalogue.Registration(
        ..view(manager.Saved).registration,
        workspace: "app",
        executor: "build-box",
        pool: "",
      ),
      status: manager.Saved,
    )
  let entry = ui_socket.listed_entry(remote)
  assert entry.executor == Some("build-box")
  assert entry.workspace == "app"
  assert ui_socket.listed_entry(view(manager.Saved)).executor == None
  assert ui_socket.with_projects([entry]) == [entry]
}

// A session the daemon runs, opens or closes is live; one it holds no process
// for is saved, and one whose creation was never reconciled or whose recovery
// stopped is blocked, which a page may not ask the daemon to resume.
pub fn a_running_session_is_live_and_the_rest_are_saved_or_blocked_test() {
  list.each(
    [
      manager.Resident("incarnation"),
      manager.Opening("operation"),
      manager.Stopping("operation"),
    ],
    fn(status) {
      assert ui_socket.listed_entry(view(status)).residency == sessions.Live
    },
  )
  assert ui_socket.listed_entry(view(manager.Saved)).residency == sessions.Saved
  list.each(
    [manager.Reserved, manager.RecoveryBlocked("proof lost")],
    fn(status) {
      assert ui_socket.listed_entry(view(status)).residency == sessions.Blocked
    },
  )

  // A reservation whose start failed is a blocked row that also says why
  // (protocol-change/093).
  assert ui_socket.listed_entry(view(manager.FailedStart("no census", 5))).residency
    == sessions.FailedStart("no census")
}

// An observer's page is supplied no list, and the read is never made: a
// stolen observer link does not widen to the principal's project list. An
// operator's page is supplied what the read returns.
pub fn only_an_operators_page_is_listed_sessions_test() {
  let entry =
    sessions.Entry(
      id: "a",
      name: "web ui",
      workspace: "/src/loom",
      created_at: 1,
      residency: sessions.Live,
      subtitle: option.None,
      role: option.None,
      project: None,
      executor: None,
      standing: sessions.Ordinary,
    )
  let asked = process.new_subject()
  let read = fn() {
    process.send(asked, Nil)
    [entry]
  }
  assert ui_socket.listed_for(ui_socket.Observing, read) == []
  assert process.receive(asked, 0) == Error(Nil)
  assert ui_socket.listed_for(ui_socket.Operating, read) == [entry]
  assert process.receive(asked, 0) == Ok(Nil)
}

// The sidebar's read runs off the page's runtime: `listed_task` returns
// before the read has answered, and the answer arrives through `deliver`
// from the task once the read does. A read that blocks as a registry call
// at its timeout would, here a read that sleeps for a while, holds the
// task and nothing else. An observer's page is answered at once, with no
// read made and no task started.
pub fn the_sidebar_read_runs_off_the_runtime_test() {
  let delivered = process.new_subject()
  let entry =
    sessions.Entry(
      id: "a",
      name: "web ui",
      workspace: "/src/loom",
      created_at: 1,
      residency: sessions.Live,
      subtitle: option.None,
      role: option.None,
      project: option.None,
      executor: None,
      standing: sessions.Ordinary,
    )

  // The read holds at a gate the test opens, so that it is still waiting
  // when `listed_task` has returned however long the test process was
  // descheduled in between. A fixed sleep inside the read raced the test's
  // own quiet window.
  let reached = process.new_subject()
  let read = fn() {
    let gate = process.new_subject()
    process.send(reached, gate)
    let assert Ok(Nil) = process.receive(gate, patience_ms)
      as "the test opens the read's gate"
    [entry]
  }
  let deliver = fn(entries) { process.send(delivered, entries) }

  // The call returns while the read is still waiting, and the answer lands
  // once the read does.
  ui_socket.listed_task(ui_socket.Operating, read, deliver)
  let assert Ok(gate) = process.receive(reached, patience_ms)
    as "the read starts"
  assert process.receive(delivered, 0) == Error(Nil)
  process.send(gate, Nil)
  assert process.receive(delivered, patience_ms) == Ok([entry])

  // An observer's page: the empty list, now, and the read never runs.
  ui_socket.listed_task(ui_socket.Observing, read, deliver)
  assert process.receive(delivered, 0) == Ok([])
}

// Protocol-change/051, the addendum on switching sessions: the sessions
// sidebar is the frame's second child, so its buttons are at paths beneath
// `component.sidebar_path`. An observer's page has no sidebar, and its socket
// drops a click at any of those paths, at the sidebar's own path and at a path
// that only shares its digits, so a forged click asks for no switch.
pub fn an_observer_socket_drops_a_click_beneath_the_sidebar_test() {
  let click_at = fn(path) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\"click\",\"event\":{}}"
  }
  list.each(
    [
      component.sidebar_path,
      component.sidebar_path <> "\t1\t1\t0\t0",
      component.sidebar_path <> "\t2\t1\t3\t0",
      component.sidebar_path <> "0",
    ],
    fn(path) {
      assert !ui_socket.observer_accepts(click_at(path))
    },
  )
}

// The operator's socket admits a click at a session button like any other
// click, and only as a click: Lustre dispatches it only to a handler the page
// drew there.
pub fn an_operator_socket_admits_a_session_button_click_test() {
  let at = fn(name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(component.sidebar_path <> "\t1\t1\t0\t0"))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  assert ui_socket.operator_accepts(at("click"))
  assert !ui_socket.operator_accepts(at("keydown"))
}

// An observer's page asks for no ticket even if a request reached the daemon:
// the third layer refuses without asking, so no ticket is minted. An
// operator's page is given what the daemon decides.
pub fn only_an_operators_page_may_ask_for_a_ticket_test() {
  let asked = process.new_subject()
  let ask = fn() {
    process.send(asked, Nil)
    sessions.Ticketed("/ui/sessions/x?ticket=y")
  }
  assert ui_socket.opened_for(ui_socket.Observing, ask)
    == sessions.Declined(sessions.NotHeld)
  assert process.receive(asked, 0) == Error(Nil)
  assert ui_socket.opened_for(ui_socket.Operating, ask)
    == sessions.Ticketed("/ui/sessions/x?ticket=y")
  assert process.receive(asked, 0) == Ok(Nil)
}

// Protocol-change/051, the addendum on images: each page's socket holds the
// one way its images are read, a question sent to its own component from the
// daemon's side. Both roles' components answer it, and a lane that drew
// nothing answers that it drew nothing, at once and not after the wait.
pub fn both_roles_answer_for_an_image_the_page_never_drew_test() {
  list.each(
    [ui_socket.Observing, ui_socket.Operating, ui_socket.Owning],
    fn(role) {
      let assert Ok(page) = ui_socket.start_page(role, start())
        as "the page starts"
      let _ = mounted(page)
      let before = bootstrap.monotonic_time_ms()
      assert page.images("1.0", 0) == Error(Nil)
      assert page.images("", -1) == Error(Nil)
      assert bootstrap.monotonic_time_ms() - before < ui_socket.image_wait_ms
      page.shutdown()
    },
  )
}

// A socket that has ended answers no request, and does not make the asking
// handler wait for a component that is gone.
pub fn a_reader_answers_nothing_once_its_socket_has_ended_test() {
  let started = process.new_subject()
  let owner =
    process.spawn(fn() {
      let assert Ok(page) = ui_socket.start_page(ui_socket.Observing, start())
        as "the page starts"
      let ended = process.new_subject()
      process.send(started, #(page.images, ended))
      let assert Ok(Nil) = process.receive(ended, 5000) as "told to end"
      Nil
    })
  let monitor = process.monitor(owner)
  let assert Ok(#(images, ended)) = process.receive(started, patience_ms)
    as "the reader and the way to end its owner"
  assert images("1.0", 0) == Error(Nil)
  process.send(ended, Nil)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(patience_ms)
    as "the owner ends"
  let before = bootstrap.monotonic_time_ms()
  assert images("1.0", 0) == Error(Nil)
  assert bootstrap.monotonic_time_ms() - before < ui_socket.image_wait_ms
}

// Protocol-change/051, the addendum on images: an operator's frame holds the
// largest submit the page allows, a full draft with the images `admit` takes
// at their base64 size, and is still under the terminal's limit and the class
// the permit is charged for. An observer's frame limit is unchanged.
pub fn an_operators_frame_holds_a_full_prompt_of_images_test() {
  let encoded = image.max_attached_bytes / 3 * 4 + 4
  let quoting = image.max_attached * 4
  assert encoded + quoting + component.prompt_limit + 4096
    < ui_socket.operator_frame_limit
  assert ui_socket.operator_frame_limit < root.message_limit(root.Operator)
  assert ui_socket.operator_frame_limit == root.message_limit(root.PageOperator)
  assert root.message_limit(root.Observer) == 65_536
}

// The operator class is charged for the peak of one submit of a full frame:
// the frame, the event string, the parsed images, the decoded bytes and the
// re-encoding, five copies. The other classes keep their own charge.
pub fn an_operators_charge_covers_a_submits_peak_test() {
  assert root.charge(root.PageOperator) >= 5 * ui_socket.operator_frame_limit
  assert root.charge(root.PageOperator) == root.operator_peak
  assert root.charge(root.Observer) == 65_536 + 8_388_608
  assert root.charge(root.Operator) == 33_554_432 + 8_388_608
  assert root.charge(root.Control) == 65_536
}

// Layer 4 alone: with a member's principal, an open page and no known address,
// `may_invite` says `NotOwner`. Without its principal check it would fall
// through to the address and say `Unavailable`. Neither the allowance nor the
// manager is reachable from it.
pub fn the_principal_check_refuses_a_member_on_its_own_test() {
  let member =
    access.Principal(
      id: "guest",
      display_name: "Guest",
      kind: access.MemberPrincipal,
    )
  let owner =
    access.Principal(
      id: "o",
      display_name: "Owner",
      kind: access.OwnerPrincipal,
    )
  assert ui_socket.may_invite(fn() { Ok(0) }, member, Error(Nil))
    == Error(invites.NotOwner)
  assert ui_socket.may_invite(fn() { Ok(0) }, owner, Error(Nil))
    == Error(invites.Unavailable)
  assert ui_socket.may_invite(fn() { Ok(0) }, owner, Ok("ws://a"))
    == Ok("ws://a")
  assert ui_socket.may_invite(fn() { Error(Nil) }, owner, Ok("ws://a"))
    == Error(invites.NotOwner)
}

// The capability is handed to an owner's page and to no other.
pub fn only_an_owning_page_is_handed_the_capability_test() {
  let ask = fn(_) { invites.Declined(invites.Unavailable) }
  let fresh = ui_sessions.Fresh
  assert ui_socket.invite_capability(ui_socket.Observing, fresh, ask) == None
  assert ui_socket.invite_capability(ui_socket.Operating, fresh, ask) == None
  let assert Some(_) = ui_socket.invite_capability(ui_socket.Owning, fresh, ask)

  // A page a bookmark opened is handed none, whoever its principal is.
  assert ui_socket.invite_capability(ui_socket.Owning, ui_sessions.Resumed, ask)
    == None
}

// Making a session shareable has the invitation control's rule: an owner's page
// is handed it, and a member's page and a read-only page are not.
pub fn only_an_owning_page_is_handed_make_shareable_test() {
  let ask = fn(_deliver) { Nil }
  let fresh = ui_sessions.Fresh
  assert ui_socket.shareable_capability(ui_socket.Observing, fresh, ask) == None
  assert ui_socket.shareable_capability(ui_socket.Operating, fresh, ask) == None
  let assert Some(_) =
    ui_socket.shareable_capability(ui_socket.Owning, fresh, ask)

  // A page a bookmark opened mints no access: an owner's page gets none.
  assert ui_socket.shareable_capability(
      ui_socket.Owning,
      ui_sessions.Resumed,
      ask,
    )
    == None
}

// A page whose transport hands it the capability to go home that
// `home_capability` gives a page of `reach`, and whose `ask` reports each
// press on `asked` before it answers with a ticket. What is under test is the
// daemon's glue, not the component: the reach decides whether the page draws a
// Home button, and the button's press arrives at the asker.
fn going_home(
  reach: ui_sessions.Reach,
  asked: process.Subject(Nil),
) -> component.Start(ui_relay.Relay) {
  let ask = fn() {
    process.send(asked, Nil)
    sessions.Ticketed("/ui/exchange?ticket=home-ticket")
  }
  let start = start()
  component.Start(
    ..start,
    transport: component.Transport(
      ..start.transport,
      home: ui_socket.home_capability(reach, ask),
    ),
  )
}

// The frame a browser sends for a click at `path`.
fn click_at(path: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"click\",\"event\":{}}"
}

// Reads frames until one contains `text`, or the page goes quiet.
fn frames_contain(page: ui_socket.Page, text: String) -> Bool {
  case process.selector_receive(page.frames, patience_ms) {
    Error(Nil) -> False
    Ok(frame) ->
      case string.contains(json.to_string(frame), text) {
        True -> True
        False -> frames_contain(page, text)
      }
  }
}

// A page opened from a home (`Workspace` reach) draws the Home button, and a
// click at its path reaches the daemon's asker and navigates to its ticket,
// for an observer's and an operator's page alike. A page a link for one
// session opened (`OneSession`) draws no button, and the same frame asks
// nothing.
pub fn a_workspace_page_goes_home_and_a_one_session_page_cannot_test() {
  list.each([ui_socket.Observing, ui_socket.Operating], fn(role) {
    let asked = process.new_subject()
    let assert Ok(page) =
      ui_socket.start_page(role, going_home(ui_sessions.Workspace, asked))
      as "the workspace page starts"
    assert string.contains(mounted(page), "home-link")
    page.forward(click_at(component.home_path))
    assert process.receive(asked, patience_ms) == Ok(Nil)
    assert frames_contain(page, "home-ticket")
    page.shutdown()

    let asked = process.new_subject()
    let assert Ok(page) =
      ui_socket.start_page(role, going_home(ui_sessions.OneSession, asked))
      as "the one-session page starts"
    assert !string.contains(mounted(page), "home-link")
    page.forward(click_at(component.home_path))
    assert process.receive(asked, 300) == Error(Nil)
    page.shutdown()
  })
}

// A submit at `path` on the page.
fn submit_on(path: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"submit\",\"event\":{}}"
}

fn change_on(path: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"change\",\"event\":{}}"
}

// Protocol-change/051, the addendum on the answer form's `change`: only an
// owner's home admits the event, and only beneath the table, where the inbox's
// ask form is. A member's or observer-ceiling home, the other regions of the
// home, the session page's operator and observer sockets, a batch with one in
// it, and every other event name still drop it.
pub fn only_an_owners_home_admits_change_beneath_the_table_test() {
  let radio = home.table_path <> "\t1\t0\t2\t1\t0\t0"
  assert ui_socket.home_owner_accepts(change_on(radio))
  assert ui_socket.home_admin_accepts(change_on(radio))
  assert ui_socket.home_owner_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(radio)
    <> ","
    <> change_on(radio)
    <> "]}",
  )

  // Not a home that is not the owner's operating page.
  assert !ui_socket.home_accepts(change_on(radio))
  assert !ui_socket.home_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(radio)
    <> ","
    <> change_on(radio)
    <> "]}",
  )

  // Not outside the table: not the sidebar, the account panel, the bar, the
  // region's own path or a sibling that shares its digits.
  list.each(
    [
      home.sidebar_path <> "\t1\t0",
      home.signins_path <> "\t1\t0",
      home.admin_path,
      home.table_path,
      home.table_path <> "0",
      "0\t0\t0",
    ],
    fn(path) {
      assert !ui_socket.home_owner_accepts(change_on(path))
      assert !ui_socket.home_admin_accepts(change_on(path))
    },
  )

  // Not a session page's socket, operator's or observer's.
  assert !ui_socket.operator_accepts(change_on(radio))
  assert !ui_socket.operator_accepts(change_on(component.rail_path <> "\t1"))
  assert !ui_socket.observer_accepts(change_on(radio))
}

// Protocol-change/066: only an owner's socket admits an event at or beneath the
// rename control's path, whether a submit or a click. A member operator's socket
// drops it, alone or inside a batch, and an observer's drops it as it drops
// every submit; the same events anywhere else are unaffected for a member.
pub fn only_an_owners_socket_admits_the_rename_submit_test() {
  let at = component.rename_path
  let beneath = at <> "\trename-0\t0"
  list.each([at, beneath, at <> "\t1"], fn(path) {
    assert ui_socket.owner_accepts(submit_on(path))
    assert ui_socket.owner_accepts(click_on(path))
    assert !ui_socket.operator_accepts(submit_on(path))
    assert !ui_socket.operator_accepts(click_on(path))
    assert !ui_socket.observer_accepts(submit_on(path))
    assert !ui_socket.observer_accepts(click_on(path))
    let batch =
      "{\"kind\":3,\"messages\":["
      <> click_on(component.sidebar_path <> "\t0")
      <> ","
      <> submit_on(path)
      <> "]}"
    assert !ui_socket.operator_accepts(batch)
    assert ui_socket.owner_accepts(batch)
  })

  // Neighbours of the path are not the control: the invitation's, the session
  // controls', the pane's sibling and a path that only begins with the same
  // digits. A member's socket admits a submit at each, as it did before.
  list.each(
    [
      component.session_controls_path,
      component.session_controls_path <> "\t1\t0\t0",
      "0\t3\t2\t3",
      "0\t3\t2\t40",
      "0\t3\t1\t4",
      "0\t2\t4",
    ],
    fn(path) {
      assert ui_socket.operator_accepts(submit_on(path))
    },
  )
}

// The paths the socket pins are exactly these: no admitted path moved when the
// rename control was added after the others.
pub fn the_pinned_event_paths_have_not_moved_test() {
  assert component.strip_path == "0\t3\t0\t1\t0"
  assert component.invite_path == "0\t3\t2\t2"
  assert component.session_controls_path == "0\t3\t2\t3"
  assert component.older_path == "0\t2\t1\t0\t0"
  assert component.sidebar_path == "0\t1"
  assert component.home_path == "0\t0\t1"
  assert home.table_path == "0\t2\t1"
  assert home.sidebar_path == "0\t1"
  assert component.rename_path == "0\t3\t2\t4"

  // The new path is the pane's next child, after the invitation's and the
  // controls', and begins with neither.
  assert !string.starts_with(component.rename_path, component.invite_path)
  assert !string.starts_with(
    component.rename_path,
    component.session_controls_path,
  )
}

// Only an owner's page is handed the capability to rename, so any other page
// draws no control and has nothing to call.
pub fn only_an_owners_page_is_handed_the_capability_to_rename_test() {
  let ask = fn(_name, _deliver) { Nil }
  assert ui_socket.rename_capability(ui_socket.Observing, ask) == None
  assert ui_socket.rename_capability(ui_socket.Operating, ask) == None
  let assert Some(_) = ui_socket.rename_capability(ui_socket.Owning, ask)
}

fn home_principal(kind: access.PrincipalKind) -> access.Principal {
  access.Principal(id: "p", display_name: "P", kind:)
}

// The home's capability to rename is the owner's on a page minted to operate:
// a member's home, an observer-ceiling owner's home and every other combination
// have none, and the socket for each admits the submit only where the
// capability is.
pub fn only_an_owners_operating_home_may_rename_test() {
  let ask = fn(_session, _name, _deliver) { Nil }
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_rename_capability(owner, access.Operator, ask)
  assert ui_socket.home_rename_capability(owner, access.Observer, ask) == None
  assert ui_socket.home_rename_capability(member, access.Operator, ask) == None
  assert ui_socket.home_rename_capability(member, access.Observer, ask) == None
}

// The home's socket admits a submit only beneath the sessions list's section,
// where a row's rename form and a workspace's form that creates a session are
// (protocol-change/067 and 065), and only for an owner's home. It admits both
// forms by path alone, as it admits a click, and which form a submit belongs to
// is decided by the component. A member's home
// still admits clicks on a row and drops every submit; the owner's admits a
// submit beneath the list and nowhere else, not the sidebar, not the regions'
// own paths and not a sibling that shares their digits, and it takes no other
// event.
pub fn the_home_socket_admits_a_rename_submit_only_for_an_owner_test() {
  let row = home.table_path <> "\t1\t2\t0\t0\t0"
  let form = home.table_path <> "\t1\t2\t0\t0"
  let sidebar_row = home.sidebar_path <> "\t1\t1\t0\t0"
  let creation_form = home.table_path <> "\t1\t0\t3"
  assert ui_socket.home_owner_accepts(submit_on(form))
  assert ui_socket.home_owner_accepts(submit_on(creation_form))
  assert ui_socket.home_owner_accepts(submit_on(row))
  assert ui_socket.home_owner_accepts(click_on(row))
  assert ui_socket.home_owner_accepts(click_on(sidebar_row))
  assert ui_socket.home_owner_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(row)
    <> ","
    <> submit_on(form)
    <> "]}",
  )

  // Not a member's home, whatever path it names.
  assert !ui_socket.home_accepts(submit_on(form))
  assert !ui_socket.home_accepts(submit_on(creation_form))
  assert !ui_socket.home_accepts(submit_on(row))
  assert ui_socket.home_accepts(click_on(row))
  assert !ui_socket.home_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(row)
    <> ","
    <> submit_on(form)
    <> "]}",
  )

  // And not an owner's home outside the list.
  list.each(
    [
      submit_on(home.table_path),
      submit_on(home.sidebar_path),
      submit_on(sidebar_row),
      submit_on(home.table_path <> "0\t1"),
      submit_on("0\t0\t1"),
      submit_on("0\t2\t0"),
      submit_on("0\t2\t2"),
      submit_on("0"),
      "{\"kind\":1,\"name\":\"submit\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t1\",\"name\":\"keydown\"}",
      "{\"kind\":3,\"messages\":[]}",
      "{\"kind\":2,\"name\":\"value\"}",
      "not json",
    ],
    fn(frame) {
      assert !ui_socket.home_owner_accepts(frame)
    },
  )
}

// The creation panel's cards (protocol-change/085) add buttons and no event
// class. A click on a card's Choose button is a click beneath the sessions
// list's section, where the home already admits a click, and the owner's home
// admits it as the member's does, since the page draws the panel only for an
// owner and the component refuses the message from any other page. What the
// panel could not use stays dropped: the page names its placement itself, so no
// input event from a field is admitted for it, and a click outside the section
// is no more welcome than it was. (A `change` is admitted beneath the table
// since protocol-change/051's addendum on the answer form, for the inbox's
// option radios, and the panel has no handler for it.)
pub fn a_card_needs_no_new_event_class_test() {
  let card_button = home.table_path <> "\t2\t1\t2\t0\t1"
  assert ui_socket.home_owner_accepts(click_on(card_button))
  assert ui_socket.home_accepts(click_on(card_button))
  list.each(["input", "keydown", "focus"], fn(name) {
    assert !ui_socket.home_owner_accepts(
      "{\"kind\":1,\"path\":\""
      <> card_button
      <> "\",\"name\":\""
      <> name
      <> "\"}",
    )
  })
  assert !ui_socket.home_owner_accepts(click_on("0\t0\t0"))
}

// The home's capability to create a session is the owner's on a page minted to
// operate, as the rename capability is, and the two are separate: each is given
// by its own function and neither implies the other.
pub fn only_an_owners_operating_home_may_create_test() {
  let ask = fn(
    _place,
    _name,
    _sharing,
    _profile,
    _agency,
    _worktree,
    _prompt,
    _deliver,
  ) {
    Nil
  }
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_create_capability(owner, access.Operator, ask)
  assert ui_socket.home_create_capability(owner, access.Observer, ask) == None
  assert ui_socket.home_create_capability(member, access.Operator, ask) == None
  assert ui_socket.home_create_capability(member, access.Observer, ask) == None
}

// Only the owner's operating home is handed the capability to send a message to
// a session from the inbox (protocol-change/118), built as the creation
// capability is: a member's home at either ceiling and the owner's at the
// observer's draw no message field.
pub fn only_an_owners_operating_home_is_handed_the_thread_send_capability_test() {
  let ask = fn(_session, _text, _delivery, _deliver) { Nil }
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_thread_send_capability(owner, access.Operator, ask)
  assert ui_socket.home_thread_send_capability(owner, access.Observer, ask)
    == None
  assert ui_socket.home_thread_send_capability(member, access.Operator, ask)
    == None
  assert ui_socket.home_thread_send_capability(member, access.Observer, ask)
    == None
}

// The inbox's message form and its "Inbox" control are admitted by the rules
// that already exist (protocol-change/118, "no admission rule changes"). The
// form submits beneath the table's region, so a browsing home's socket refuses
// the submit and a submitting (owner's operating) home's accepts it; the
// control is a click beneath the same region, which every home's socket admits.
// Neither is admitted outside the region.
pub fn the_inbox_message_form_needs_no_new_admission_test() {
  let form = home.table_path <> "\t1\t0\t2\t0\t3\t0"
  let control = home.table_path <> "\t1\t0\t1"

  // A browsing home (a member's, or one whose capability is withheld) refuses
  // the submit, and accepts the click.
  assert !ui_socket.home_accepts(submit_on(form))
  assert ui_socket.home_accepts(click_on(control))

  // A submitting home accepts both.
  assert ui_socket.home_owner_accepts(submit_on(form))
  assert ui_socket.home_owner_accepts(click_on(control))

  // Neither reaches outside the table's region, whichever rights the home has.
  list.each(
    [
      home.table_path,
      home.sidebar_path <> "\t1\t0\t2",
      "0\t0\t1",
    ],
    fn(path) {
      assert !ui_socket.home_accepts(submit_on(path))
      assert !ui_socket.home_owner_accepts(submit_on(path))
    },
  )
}

// The attention feed's reads belong to every page, since the daemon answers
// only for the sessions a credential holds, and its acts (answer, close, retry
// and a message to a strand) to the owner's operating page alone
// (protocol-change/120): a member's home at either ceiling and the owner's at
// the observer's keep the reads and have no act.
pub fn only_an_owners_operating_home_may_act_on_attention_test() {
  let reads =
    home.Attention(
      feed: fn(_, _) { Nil },
      saved: fn(_, _) { Nil },
      record: fn(_, _, _) { Nil },
      approvals: fn(_, _) { Nil },
      review: None,
      review_pause_ms: 0,
      act: None,
      brief: fn(_, _, _) { Nil },
      timeline: fn(_, _, _, _) { Nil },
      span: fn(_, _, _, _, _) { Nil },
    )
  let act =
    home.Act(
      answer: fn(_, _, _, _, _) { Nil },
      close: fn(_, _, _, _, _) { Nil },
      dismiss_stuck: fn(_, _, _, _) { Nil },
      strand: fn(_, _, _, _, _) { Nil },
    )
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_attention_capability(owner, access.Operator, reads, act).act
  assert ui_socket.home_attention_capability(owner, access.Observer, reads, act).act
    == None
  assert ui_socket.home_attention_capability(
      member,
      access.Operator,
      reads,
      act,
    ).act
    == None
  assert ui_socket.home_attention_capability(
      member,
      access.Observer,
      reads,
      act,
    ).act
    == None
}

// The attention threads add a click for each row and for Close, Retry, Send and
// Clear, and a submit for the ask's form and the note's, and all of them sit
// beneath the table's region: a browsing home (a member's, an observer's)
// admits the clicks and refuses the submits, a submitting home admits both, and
// neither is admitted outside the region (protocol-change/051, the addendum
// "the attention threads"). Observers can therefore read a thread and never
// stage or send from it.
pub fn the_attention_forms_need_no_new_admission_test() {
  let ask_form = home.table_path <> "\t1\t0\t2\t0\t3\t1\t2\t0"
  let note_form = home.table_path <> "\t1\t0\t2\t0\t3\t2"
  let send = home.table_path <> "\t1\t0\t2\t0\t3\t3\t2\t0"

  list.each([ask_form, note_form], fn(form) {
    assert !ui_socket.home_accepts(submit_on(form))
    assert ui_socket.home_owner_accepts(submit_on(form))
  })
  assert ui_socket.home_accepts(click_on(send))
  assert ui_socket.home_owner_accepts(click_on(send))

  // Neither a submit nor a click is admitted outside the table's region for a
  // browsing home, and a submit is not for a submitting one either.
  list.each([home.sidebar_path <> "\t1\t0\t2", "0\t0\t1"], fn(path) {
    assert !ui_socket.home_accepts(submit_on(path))
    assert !ui_socket.home_owner_accepts(submit_on(path))
  })
}

// The live rail's answer is an operator's page's alone (protocol-change/051,
// the addendum "the live rail, answered"). The form's submit is at the exact path
// `component.rail_submit` names. An operator's and an owner's socket admit it, an
// observer's socket refuses it whatever its shape and admits only the insight's
// click it always admitted, and the capability to answer is handed to an
// observer's page never.
pub fn only_an_operators_rail_answers_an_ask_test() {
  let form = component.rail_path <> "\t1\t0\t1\t0\t1\task-0123456789"
  let press = component.rail_path <> "\t1\t1\t1\t0\t0"

  // The path is the one the predicate names, and a click's path is not it.
  assert component.rail_submit(form)
  assert !component.rail_submit(press)
  assert component.rail_click(press)

  // An operator's page and the owner's admit the submit.
  assert ui_socket.operator_accepts(submit_on(form))
  assert ui_socket.owner_accepts(submit_on(form))

  // An observer's refuses it, at the form's path and at every other beneath the
  // rail, and still admits the insight's press.
  assert !ui_socket.observer_accepts(submit_on(form))
  assert !ui_socket.observer_accepts(submit_on(component.rail_path))
  assert !ui_socket.observer_accepts(click_on(form))
  assert ui_socket.observer_accepts(click_on(press))

  // The capability itself is withheld from an observer.
  assert ui_socket.rail_answer_capability(ui_socket.Observing, 1) == None
  assert ui_socket.rail_answer_capability(ui_socket.Operating, 1) == Some(1)
  assert ui_socket.rail_answer_capability(ui_socket.Owning, 1) == Some(1)
}

// The live rail's actions are an operator's page's alone (protocol-change/051,
// the addendum "the live rail's actions"). Retry is at `component.rail_retry`'s
// path, Dismiss on a stuck card at `component.rail_dismiss`'s (protocol-change/131)
// and File issue and Dismiss on a find at `component.rail_close`'s. An operator's
// and an owner's socket admit a click at each. An observer's socket refuses it
// at each, alone and inside a batch, and at every neighbouring path, so its
// list of admitted places is the one it had, and the capability to act is
// handed to an observer's page never.
pub fn only_an_operators_rail_retries_and_closes_test() {
  let retry = component.rail_path <> "\t1\t0\t1\t1\t2\t0"
  let file = component.rail_path <> "\t1\t1\t1\t0\t2\t0"
  let dismiss = component.rail_path <> "\t1\t1\t1\t0\t2\t1"
  let dismiss_stuck = component.rail_path <> "\t1\t0\t1\t1\t2\t1"

  // The paths are the ones the predicates name, and none is an insight's press.
  assert component.rail_retry(retry)
  assert component.rail_close(file)
  assert component.rail_close(dismiss)
  assert component.rail_dismiss(dismiss_stuck)
  assert !component.rail_click(retry)
  assert !component.rail_click(file)
  assert !component.rail_click(dismiss)
  assert !component.rail_click(dismiss_stuck)

  list.each([retry, file, dismiss, dismiss_stuck], fn(path) {
    // An operator's page and the owner's admit the click.
    assert ui_socket.operator_accepts(click_on(path))
    assert ui_socket.owner_accepts(click_on(path))

    // An observer's refuses it, as a click, as any other event and in a batch.
    assert !ui_socket.observer_accepts(click_on(path))
    assert !ui_socket.observer_accepts(submit_on(path))
    assert !ui_socket.observer_accepts(
      "{\"kind\":3,\"messages\":[" <> click_on(path) <> "]}",
    )
    assert !ui_socket.observer_accepts(
      "{\"kind\":3,\"messages\":["
      <> click_on(component.rail_path <> "\t1\t1\t1\t0\t0")
      <> ","
      <> click_on(path)
      <> "]}",
    )
  })

  // Nor does an observer's socket admit a neighbour of either shape: the
  // button's place beyond the second, the card's other children, a path that
  // is deeper or shorter, or a position that is not a counter.
  list.each(
    [
      component.rail_path <> "\t1\t1\t1\t0\t2\t2",
      component.rail_path <> "\t1\t1\t1\t0\t2",
      component.rail_path <> "\t1\t1\t1\t0\t1",
      component.rail_path <> "\t1\t1\t1\t0\t2\t0\t0",
      component.rail_path <> "\t1\t0\t1\t1\t2",
      component.rail_path <> "\t1\t0\t1\t1\t2\t2",
      component.rail_path <> "\t1\t1\t1\tx\t2\t0",
      component.rail_path <> "\t1\t2\t1\t0\t2\t0",
    ],
    fn(path) {
      assert !ui_socket.observer_accepts(click_on(path))
    },
  )

  // The capability itself is withheld from an observer.
  assert ui_socket.rail_act_capability(ui_socket.Observing, 1) == None
  assert ui_socket.rail_act_capability(ui_socket.Operating, 1) == Some(1)
  assert ui_socket.rail_act_capability(ui_socket.Owning, 1) == Some(1)
}

// Only the owner's operating home is handed the recent-folders capability.
pub fn only_an_owners_operating_home_is_handed_the_folders_capability_test() {
  let folders =
    home.Folders(
      recent: fn(_) { Nil },
      forget: fn(_, _) { Nil },
      browse: fn(_, _) { Nil },
      index: fn(_, _) { Nil },
    )
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_folders_capability(owner, access.Operator, folders)
  assert ui_socket.home_folders_capability(owner, access.Observer, folders)
    == None
  assert ui_socket.home_folders_capability(member, access.Operator, folders)
    == None
  assert ui_socket.home_folders_capability(member, access.Observer, folders)
    == None
}

// The home's capability to stop, archive and delete is the owner's, on a page
// minted to operate and opened by a fresh `loom ui` exchange, as the admin
// page's is: a member's home, a read-only link, a home a bookmark resumed and a
// page reached for one session have none.
pub fn only_an_owners_fresh_operating_home_may_manage_sessions_test() {
  let ask = fn(_action, _session, _deliver) { Nil }
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let home = ui_sessions.Workspace
  let assert Some(_) =
    ui_socket.home_manage_capability(
      owner,
      access.Operator,
      home,
      ui_sessions.Fresh,
      ask,
    )
  assert ui_socket.home_manage_capability(
      owner,
      access.Observer,
      home,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_manage_capability(
      owner,
      access.Operator,
      home,
      ui_sessions.Resumed,
      ask,
    )
    == None
  assert ui_socket.home_manage_capability(
      owner,
      access.Operator,
      ui_sessions.OneSession,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_manage_capability(
      member,
      access.Operator,
      home,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_manage_capability(
      member,
      access.Observer,
      home,
      ui_sessions.Fresh,
      ask,
    )
    == None
}

// A row's Stop, Archive and Delete are clicks beneath the sessions list's own
// path, so no home's socket admits anything new for them: the owner's and a
// member's both admit the click, and the component, which holds the capability
// or does not, is what ignores it. The same buttons beside the sidebar's rows do
// not exist, and a click at a path that only shares the list's digits is dropped.
pub fn the_row_actions_need_no_new_admission_test() {
  let stop = home.table_path <> "\t1\t2\t0\t1\t0"
  let archive = home.table_path <> "\t1\t2\t0\t1\t1"
  let delete = home.table_path <> "\t1\t2\t0\t1\t2"
  let confirm = home.table_path <> "\t1\t2\t0\t0\t1\t0"
  list.each([stop, archive, delete, confirm], fn(path) {
    assert ui_socket.home_accepts(click_on(path))
    assert ui_socket.home_owner_accepts(click_on(path))
    assert ui_socket.home_admin_accepts(click_on(path))
  })
  assert !ui_socket.home_accepts(click_on("0\t2\t1"))
  assert !ui_socket.home_accepts(click_on("0\t2\t10\t1"))
  assert !ui_socket.home_accepts(click_on("0\t0\t1\t0"))
}

// --- the admin page (protocol-change/065, the fifth pull request) -------------

// The home's capability to open the admin page is the owner's, on a page minted
// to operate and opened by a fresh `loom ui` exchange. A member's home, an owner's
// observer-ceiling home and every other combination have none, and no combination
// of the other two capabilities implies it.
pub fn only_an_owners_fresh_operating_home_may_open_the_admin_page_test() {
  let ask = fn(_deliver) { Nil }
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let reach = ui_sessions.Workspace
  let assert Some(_) =
    ui_socket.home_admin_capability(
      owner,
      access.Operator,
      reach,
      ui_sessions.Fresh,
      ask,
    )
  assert ui_socket.home_admin_capability(
      owner,
      access.Observer,
      reach,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_admin_capability(
      member,
      access.Operator,
      reach,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_admin_capability(
      member,
      access.Observer,
      reach,
      ui_sessions.Fresh,
      ask,
    )
    == None
}

// A home is fresh when a `loom ui` exchange or a device link opened it, and not
// when the bookmark's resume did (protocol-change/065, the eighth pull request).
// The rule is one function of the reach and the origin, and a page minted for one
// session is no home, so it is not fresh, which also keeps the capability from
// following any other reach. A home the bookmark resumed is handed no Admin
// button, even the owner's, operating.
pub fn the_freshness_of_a_home_is_one_function_test() {
  assert ui_socket.fresh_home(ui_sessions.Workspace, ui_sessions.Fresh)
    == Ok(Nil)
  assert ui_socket.fresh_home(ui_sessions.Workspace, ui_sessions.Resumed)
    == Error(Nil)
  assert ui_socket.fresh_home(ui_sessions.OneSession, ui_sessions.Fresh)
    == Error(Nil)
  assert ui_socket.fresh_home(ui_sessions.OneSession, ui_sessions.Resumed)
    == Error(Nil)
  let ask = fn(_deliver) { Nil }
  let owner = home_principal(access.OwnerPrincipal)
  assert ui_socket.home_admin_capability(
      owner,
      access.Operator,
      ui_sessions.OneSession,
      ui_sessions.Fresh,
      ask,
    )
    == None
  assert ui_socket.home_admin_capability(
      owner,
      access.Operator,
      ui_sessions.Workspace,
      ui_sessions.Resumed,
      ask,
    )
    == None
}

// The home's socket admits the click on the "Admin" button only for a home that
// may open the admin page, at exactly the button's path and for a click alone. A
// plain home and the owner's other socket drop it, and the admin socket keeps
// every other event dropped.
pub fn the_home_socket_admits_the_admin_click_only_for_a_home_that_may_open_it_test() {
  let button = home.admin_path
  let row = home.table_path <> "\t1\t2\t0\t0\t0"
  assert ui_socket.home_admin_accepts(click_on(button))

  // The same home still takes what the owner's home takes, and no more.
  assert ui_socket.home_admin_accepts(click_on(row))
  assert ui_socket.home_admin_accepts(submit_on(home.table_path <> "\t1\t0\t3"))
  assert ui_socket.home_admin_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(row)
    <> ","
    <> click_on(button)
    <> "]}",
  )

  // No other home admits it, whatever frame names the path.
  assert !ui_socket.home_accepts(click_on(button))
  assert !ui_socket.home_owner_accepts(click_on(button))
  assert !ui_socket.home_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(row)
    <> ","
    <> click_on(button)
    <> "]}",
  )

  // And the admitted path is the button's and nothing near it.
  list.each(
    [
      submit_on(button),
      click_on("0\t0"),
      click_on("0\t0\t4"),
      click_on("0\t0\t5\t0"),
      click_on("0\t0\t50"),
      click_on("0\t0\t6"),
      click_on("0\t0\t2"),
      "{\"kind\":1,\"path\":\"0\\t0\\t5\",\"name\":\"keydown\"}",
      "{\"kind\":1,\"path\":\"0\\t0\\t5\",\"name\":\"input\"}",
      "{\"kind\":1,\"name\":\"click\"}",
      "{\"kind\":3,\"messages\":[]}",
      "not json",
    ],
    fn(frame) {
      assert !ui_socket.home_admin_accepts(frame)
    },
  )
}

// The admin socket admits a click or a submit beneath the page's body, where
// every control is, and a click beneath the sidebar, where the pills are, alone or
// batched, and drops every other frame: the bar, the
// notice's place, the body's own path, a sibling that shares its digits, a path
// of another page, other events, and any batch with one of them in it.
pub fn the_admin_socket_admits_only_events_beneath_the_pages_body_test() {
  let inside = admin.body_path <> "\t1\t0\t3"
  assert ui_socket.admin_accepts(click_on(inside))
  assert ui_socket.admin_accepts(submit_on(inside))
  assert ui_socket.admin_accepts(click_on(admin.body_path <> "\t0"))
  assert ui_socket.admin_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(inside)
    <> ","
    <> submit_on(inside)
    <> "]}",
  )
  list.each(
    [
      click_on(admin.body_path),
      submit_on(admin.body_path),
      click_on(admin.body_path <> "0"),
      click_on("0\t2\t10"),
      click_on("0\t2\t0"),
      click_on("0\t2"),
      click_on("0\t2\t2"),
      click_on("0\t0\t5"),
      click_on("0\t0"),
      click_on("0\t3\t0"),
      click_on(""),
      "{\"kind\":1,\"name\":\"click\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t0\",\"name\":\"keydown\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t0\",\"name\":\"input\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t0\",\"name\":\"change\"}",
      "{\"kind\":3,\"messages\":[]}",
      "{\"kind\":3,\"messages\":["
        <> click_on(inside)
        <> ","
        <> click_on("0\t0\t5")
        <> "]}",
      "{\"kind\":2,\"name\":\"value\"}",
      "not json",
    ],
    fn(frame) {
      assert !ui_socket.admin_accepts(frame)
    },
  )
}

// The machines section adds a row's button, a tab's button and Close, which are
// clicks beneath the body, and the socket admits them as it admits the rest and
// nothing beyond: not a submit-less sibling of the body, not the bar, and not
// another event on a row.
pub fn the_admin_socket_admits_the_machine_rows_and_tabs_and_nothing_more_test() {
  // A row in the table (the section is the body's fourth child, the table its
  // third) and a tab and Close in the machine's page under it.
  let row = admin.body_path <> "\t3\t2\t0\t1\t2\t0\t0"
  let tab = admin.body_path <> "\t3\t3\t1\t2"
  let close = admin.body_path <> "\t3\t3\t0\t0\t2"
  assert ui_socket.admin_accepts(click_on(row))
  assert ui_socket.admin_accepts(click_on(tab))
  assert ui_socket.admin_accepts(click_on(close))
  assert ui_socket.admin_accepts(
    "{\"kind\":3,\"messages\":["
    <> click_on(row)
    <> ","
    <> click_on(tab)
    <> "]}",
  )
  list.each(
    [
      "{\"kind\":1,\"path\":\""
        <> "0\\t2\\t1\\t3\\t2"
        <> "\",\"name\":\"keydown\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t3\\t2\\t0\\t0\",\"name\":\"mouseover\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t3\\t3\\t1\\t2\",\"name\":\"input\"}",
      click_on("0\t2\t10\t3\t2"),
      click_on("0\t0\t3\t2\t0"),
      "{\"kind\":3,\"messages\":["
        <> click_on(row)
        <> ","
        <> click_on("0\t0\t5")
        <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.admin_accepts(frame)
    },
  )
}

// The paths the admin page adds are pinned beside the others: the button is the
// bar's last child and the body is the centre's second, and none of the paths
// pinned before moved.
pub fn the_admin_pages_event_paths_are_pinned_test() {
  assert home.admin_path == "0\t0\t5"
  assert admin.body_path == "0\t2\t1"

  // The body is the home's table's place in the centre, and the button is
  // beneath neither the table's region nor the sidebar's, so no earlier
  // admission covers it.
  assert admin.body_path == home.table_path
  assert !string.starts_with(home.admin_path, home.table_path)
  assert !string.starts_with(home.admin_path, home.sidebar_path)
  assert component.home_path == "0\t0\t1"
  assert !ui_socket.home_owner_accepts(click_on(home.admin_path))
}

// The address a person without `loom` opens to claim in a browser is made from
// the command's own address: the same host and port, `http`, and `/ui/claim`. It
// carries no token and no path of the control socket.
pub fn the_browser_claim_address_is_made_from_the_commands_address_test() {
  assert ui_socket.browser_claim_address("ws://127.0.0.1:4000/v2/control")
    == "http://127.0.0.1:4000/ui/claim"
  assert ui_socket.browser_claim_address("ws://[::1]:53599/v2/control")
    == "http://[::1]:53599/ui/claim"
}

// Every admitted loopback name that is not an IP literal is written as
// 127.0.0.1 with its port, because `loom claim` refuses a `ws` address that is
// not a literal loopback one. A `.localhost` page therefore gets a usable
// claim address, and with it invitations.
pub fn every_admitted_loopback_name_gets_a_literal_claim_address_test() {
  let at = fn(host) {
    request.new()
    |> request.set_header("host", host)
    |> ui_socket.claim_address
  }
  let literal = Ok("ws://127.0.0.1:7440/v2/control")
  assert at("127.0.0.1:7440") == literal
  assert at("localhost:7440") == literal
  assert at("LocalHost:7440") == literal
  assert at("loom.localhost:7440") == literal
  assert at("a.b.localhost:7440") == literal
  assert at("[::1]:7440") == Ok("ws://[::1]:7440/v2/control")
  assert at("loom.localhost") == Ok("ws://127.0.0.1/v2/control")
  assert at("evil.example:7440") == Error(Nil)
}

// The role a row says comes from the daemon's membership rows and from nothing a
// page sends: it is matched by session identity, a session with no row keeps
// none (the owner's case), and a role is the membership's own.
pub fn a_row_says_the_role_the_membership_holds_test() {
  let entry = ui_socket.listed_entry(view(manager.Saved))
  assert entry.role == None

  let roles = [#("0192-abcd", access.Observer), #("other", access.Operator)]
  assert ui_socket.with_roles([entry], roles)
    == [sessions.Entry(..entry, role: Some(sessions.Observes))]
  assert ui_socket.with_roles([sessions.Entry(..entry, id: "other")], roles)
    == [sessions.Entry(..entry, id: "other", role: Some(sessions.Operates))]

  // A session with no membership row, and the owner's empty answer, leave the
  // row without a role.
  assert ui_socket.with_roles([sessions.Entry(..entry, id: "x")], roles)
    == [sessions.Entry(..entry, id: "x")]
  assert ui_socket.with_roles([entry], []) == [entry]
}

// A move applies to the rows by session identity. A session this catalogue is
// handing away becomes a `Moving` row naming the destination, one it has handed
// over is left out because its new owner lists it, and a resident session, an
// imported one and one with no custody pair keep their rows.
pub fn a_move_marks_a_row_and_a_tombstone_is_left_out_test() {
  let entry = ui_socket.listed_entry(view(manager.Saved))
  let row = fn(id) { sessions.Entry(..entry, id:) }
  let custodies = [
    #("going", catalogue.Moving(op: "a", to: "bravo")),
    #("gone", catalogue.Moved(op: "b", to: "bravo")),
    #("here", catalogue.Resident),
    #("arrived", catalogue.Imported(op: "c", from: "bravo")),
  ]
  assert ui_socket.with_moves(
      [row("going"), row("gone"), row("here"), row("arrived"), row("unread")],
      custodies,
    )
    == [
      sessions.Entry(..row("going"), residency: sessions.Moving("bravo")),
      row("here"),
      row("arrived"),
      row("unread"),
    ]
  assert ui_socket.with_moves([entry], []) == [entry]
}

// Protocol-change/065, the tenth pull request: the home's "Your name" form is
// beneath the account panel, so every home's socket admits a submit there, alone
// or in a batch, and only there. The panel's own path, a sibling that shares its
// digits, the table's and the sidebar's paths for a home that may not submit
// there, and every other event stay dropped, so the new admission is one region
// and one event.
pub fn every_home_socket_admits_a_submit_beneath_the_account_panel_test() {
  let form = home.signins_path <> "\t0\t1\t0"
  let batch =
    "{\"kind\":3,\"messages\":["
    <> click_on(home.signins_path <> "\t3\t0\t0")
    <> ","
    <> submit_on(form)
    <> "]}"
  list.each(
    [
      ui_socket.home_accepts,
      ui_socket.home_owner_accepts,
      ui_socket.home_admin_accepts,
    ],
    fn(accepts) {
      assert accepts(submit_on(form))
      assert accepts(submit_on(home.signins_path <> "\t1"))
      assert accepts(batch)
      list.each(
        [
          // The region itself and a sibling that shares its digits.
          submit_on(home.signins_path),
          submit_on(home.signins_path <> "0\t1"),
          submit_on("0\t2\t3"),
          submit_on("0\t2\t2" <> "0"),

          // Another event at the form.
          "{\"kind\":1,\"path\":\"0\\t2\\t2\\t0\\t1\\t0\",\"name\":\"keydown\"}",
          "{\"kind\":1,\"path\":\"0\\t2\\t2\\t0\\t1\\t0\",\"name\":\"input\"}",
          "{\"kind\":1,\"path\":\"0\\t2\\t2\\t0\\t1\\t0\",\"name\":\"change\"}",

          // A batch with one message outside the panel.
          "{\"kind\":3,\"messages\":["
            <> submit_on(form)
            <> ","
            <> submit_on("0\t0\t1\t0")
            <> "]}",
        ],
        fn(frame) {
          assert !accepts(frame)
        },
      )
    },
  )

  // Beneath the table and the sidebar a member's home still admits no submit.
  assert !ui_socket.home_accepts(submit_on(home.table_path <> "\t1\t2\t0\t0"))
  assert !ui_socket.home_accepts(submit_on(home.sidebar_path <> "\t1\t1\t0\t0"))
}

// The capability to rename oneself is the page's ceiling and nothing else: a
// page minted to operate has it whoever its principal is, and a read-only link
// has none.
pub fn only_an_operating_home_may_rename_itself_test() {
  let ask = fn(_name, _deliver) { Nil }
  let assert Some(_) =
    ui_socket.home_rename_self_capability(access.Operator, ask)
  assert ui_socket.home_rename_self_capability(access.Observer, ask) == None
}

// The session page's sidebar asks the activity read only for a page that lists
// sessions. An operator's page runs it, the answer arriving from the task, and
// an observer's, which lists none, asks nothing, so a watcher's link learns
// nothing of the principal's other sessions.
pub fn the_sidebars_activity_read_is_an_operators_alone_test() {
  let answers = process.new_subject()
  let ask = fn(ids) {
    list.map(ids, fn(id) { #(id, sessions.Watch(sessions.Working, 0)) })
  }
  ui_socket.activity_for(ui_socket.Observing, ask, ["a"], fn(rows) {
    process.send(answers, rows)
  })
  assert process.receive(answers, 200) == Error(Nil)
  ui_socket.activity_for(ui_socket.Operating, ask, ["a"], fn(rows) {
    process.send(answers, rows)
  })
  assert process.receive(answers, patience_ms)
    == Ok([#("a", sessions.Watch(sessions.Working, 0))])
}

// Protocol-change/073: a member operator's socket admits the remembered
// permissions' Forget buttons as it admits an approval card's, because anyone
// who may approve may forget. An observer's socket admits none, and its page
// draws none.
pub fn the_remembered_list_is_an_operators_and_never_an_observers_test() {
  let beneath = component.remembered_path <> "\t1\t0\t1\t1\t0"
  assert ui_socket.operator_accepts(click_on(beneath))
  assert ui_socket.owner_accepts(click_on(beneath))
  assert !ui_socket.observer_accepts(click_on(beneath))
  assert !ui_socket.observer_accepts(click_on(component.remembered_path))
}

fn signin(fingerprint: String) -> access.Signin {
  access.Signin(
    fingerprint:,
    issued_at_ms: 0,
    last_resumed_ms: None,
    expires_at_ms: None,
    issued_by: None,
  )
}

// A login is ended only when the registry answered for its principal and the
// principal's active list did not hold it; a principal the page may not read,
// a failed read and a list longer than a page are left out, so the page notes
// only what the daemon could say.
pub fn a_login_is_judged_ended_only_when_the_registry_could_say_so_test() {
  let alice = remembered.Login("alice", "aaaaaaaaaaaaaaaa")
  let gone = remembered.Login("alice", "bbbbbbbbbbbbbbbb")
  let bob = remembered.Login("bob", "cccccccccccccccc")
  let open = fn() { Ok(1) }

  // The page's own principal is read as `None`, another's as `Some`.
  let signins = fn(target) {
    case target {
      None ->
        Ok(access.SigninPage([signin("aaaaaaaaaaaaaaaa")], access.Exhausted))
      Some("bob") -> Error(Nil)
      Some(_) -> Error(Nil)
    }
  }
  assert ui_socket.ended_logins("alice", open, signins, [alice, gone, bob])
    == [gone]

  // A list that ran past one page proves nothing about a login not on it.
  let long = fn(_) {
    Ok(access.SigninPage([signin("aaaaaaaaaaaaaaaa")], access.Remaining))
  }
  assert ui_socket.ended_logins("alice", open, long, [alice, gone]) == []

  // A page that has itself ended judges nothing.
  assert ui_socket.ended_logins("alice", fn() { Error(Nil) }, signins, [gone])
    == []
}

// Only the owner's page, the one that draws the list, is handed the means to
// ask which sign-ins have ended, so a member's or an observer's page holds no
// way to learn who else signed in.
pub fn an_observers_page_is_handed_no_way_to_judge_sign_ins_test() {
  let ask = fn(_logins, _deliver) { Nil }
  assert ui_socket.logins_capability(ui_socket.Observing, ask) == None
  assert ui_socket.logins_capability(ui_socket.Operating, ask) == None
  assert option.is_some(ui_socket.logins_capability(ui_socket.Owning, ask))
}

// Protocol-change/077: only an owner's socket admits an event at or beneath the
// peer-link section's path, whether a click or the Link form's submit. A member
// operator's socket drops it, alone or inside a batch, and an observer's drops
// it as it drops every submit and every click but its own.
pub fn only_an_owners_socket_admits_the_peer_link_controls_test() {
  let at = component.peers_path
  list.each([at, at <> "\t0\t1\t0", at <> "\t1"], fn(path) {
    assert ui_socket.owner_accepts(submit_on(path))
    assert ui_socket.owner_accepts(click_on(path))
    assert !ui_socket.operator_accepts(submit_on(path))
    assert !ui_socket.operator_accepts(click_on(path))
    assert !ui_socket.observer_accepts(click_on(path))
    let batch =
      "{\"kind\":3,\"messages\":["
      <> click_on(component.sidebar_path <> "\t0")
      <> ","
      <> click_on(path)
      <> "]}"
    assert !ui_socket.operator_accepts(batch)
    assert ui_socket.owner_accepts(batch)
  })

  // The path is the pane's seventh child, after the others, and a path that
  // only begins with the same numbers is not the section.
  assert component.peers_path == "0\t3\t2\t6"
  assert ui_socket.operator_accepts(click_on("0\t3\t2\t60"))
  assert ui_socket.operator_accepts(click_on(component.remembered_path))

  // Protocol-change/086: the owner's proposals review section is likewise
  // admitted only on an owner's socket and dropped on a member operator's.
  let proposals_at = component.proposals_path
  list.each(
    [proposals_at, proposals_at <> "\t0\t1", proposals_at <> "\t1"],
    fn(path) {
      assert ui_socket.owner_accepts(submit_on(path))
      assert ui_socket.owner_accepts(click_on(path))
      assert !ui_socket.operator_accepts(submit_on(path))
      assert !ui_socket.operator_accepts(click_on(path))
      assert !ui_socket.observer_accepts(click_on(path))
    },
  )
  assert component.proposals_path == "0\t3\t2\t7"
  assert ui_socket.operator_accepts(click_on("0\t3\t2\t70"))
}

// Protocol-change/099: the Evolution tab's buttons and its question's form are
// admitted on an operator's socket, a member's as well as the owner's, because
// the daemon is the gate on what a member may change and the page offers a
// member this session's rows only. An observer's socket drops every event at
// or beneath the pane's path, a click and a submit alike.
pub fn the_evolution_pane_is_admitted_to_operators_and_dropped_for_observers_test() {
  let at = component.evolution_path
  assert at == "0\t3\t6"
  list.each([at, at <> "\t1\t0\t0", at <> "\t3\t0\t1\t0"], fn(path) {
    assert ui_socket.owner_accepts(click_on(path))
    assert ui_socket.owner_accepts(submit_on(path))
    assert ui_socket.operator_accepts(click_on(path))
    assert ui_socket.operator_accepts(submit_on(path))
    assert !ui_socket.observer_accepts(click_on(path))
    assert !ui_socket.observer_accepts(submit_on(path))
  })
}

// Only an owner's page is handed the capability to read and change peer links.
pub fn only_an_owners_page_is_handed_the_peer_link_capability_test() {
  let ask = fn(_request, _deliver) { Nil }
  assert ui_socket.peer_links_capability(ui_socket.Observing, ask) == None
  assert ui_socket.peer_links_capability(ui_socket.Operating, ask) == None
  let assert Some(_) = ui_socket.peer_links_capability(ui_socket.Owning, ask)
}

// Protocol-change/070, the addendum on messages: an observer's socket admits a
// click at the button after a shortened message, at its two exact paths, and
// not at a work's key, a neighbouring child, another event, or a batch.
pub fn an_observer_socket_accepts_a_message_button_click_test() {
  let click_at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":\""
    <> name
    <> "\",\"event\":{}}"
  }
  let own = "0\t2\t1\t1\t7.0\t1\t0\t0\t1"
  let attributed = "0\t2\t1\t1\t7.0\t1\t0\t1\t0\t1"
  assert ui_socket.observer_accepts(click_at(own, "click"))
  assert ui_socket.observer_accepts(click_at(attributed, "click"))
  list.each(
    [
      click_at("0\t2\t1\t1\twork:7.0\t1\t0\t0\t1", "click"),
      click_at("0\t2\t1\t1\t7\t1\t0\t0\t1", "click"),
      click_at("0\t2\t1\t1\t07.0\t1\t0\t0\t1", "click"),
      click_at("0\t2\t1\t1\t7.0\t1\t0\t0\t0", "click"),
      click_at(own <> "\t0", "click"),
      click_at(own, "submit"),
      "{\"kind\":3,\"messages\":[" <> click_at(own, "click") <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.observer_accepts(frame)
    },
  )
}

// Returning to the live endpoint is read-only. Admission stays exact: neither
// adjacent paths, nested paths nor non-click events gain access.
pub fn an_observer_can_return_from_history_at_only_the_return_path_test() {
  let at = fn(path, name) {
    "{\"kind\":1,\"path\":"
    <> json.to_string(json.string(path))
    <> ",\"name\":"
    <> json.to_string(json.string(name))
    <> ",\"event\":{}}"
  }
  assert ui_socket.observer_accepts(at(component.latest_path, "click"))
  assert !ui_socket.observer_accepts(at(component.latest_path, "submit"))
  assert !ui_socket.observer_accepts(at(component.latest_path <> "\t0", "click"))
  assert !ui_socket.observer_accepts(at("0\t2\t1\t0\t2", "click"))
}

pub fn notes_observer_events_are_confined_to_read_only_pane_test() {
  let click = fn(path) {
    "{\"kind\":1,\"name\":\"click\",\"path\":\""
    <> string.replace(path, "\t", "\\t")
    <> "\"}"
  }
  let input = fn(path) {
    "{\"kind\":1,\"name\":\"input\",\"path\":\""
    <> string.replace(path, "\t", "\\t")
    <> "\"}"
  }
  let refresh = component.notes_path <> "\t0\t1"
  assert ui_socket.observer_accepts(click(refresh))
  assert ui_socket.observer_accepts(input(component.notes_search_path))
  assert ui_socket.owner_accepts(input(component.notes_search_path))
  assert ui_socket.operator_accepts(input(component.notes_search_path))
  assert !ui_socket.observer_accepts(input(refresh))
  assert !ui_socket.observer_accepts(input(component.notes_search_path <> "\t0"))
  assert !ui_socket.observer_accepts(click(component.notes_path))
  assert !ui_socket.observer_accepts(click(component.notes_path <> "0\t0"))
  assert !ui_socket.observer_accepts(input(component.rename_path))
}

// Only the owner's operating home is handed the capability to read the other
// orchestrators.
pub fn only_an_owners_operating_home_is_handed_the_elsewhere_capability_test() {
  let reads = home.Elsewhere(groups: fn(_) { Nil }, next: fn(_, _, _) { Nil })
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_elsewhere_capability(owner, access.Operator, reads)
  assert ui_socket.home_elsewhere_capability(owner, access.Observer, reads)
    == None
  assert ui_socket.home_elsewhere_capability(member, access.Operator, reads)
    == None
  assert ui_socket.home_elsewhere_capability(member, access.Observer, reads)
    == None
}

// "Where" and "Show more" are clicks beneath the sessions' region, which every
// home admits, so the socket admits nothing new for them. A near miss is
// dropped: another event class at the same path, a click on the bar, and a
// path that only shares the region's digits.
pub fn the_other_orchestrators_need_no_new_admission_test() {
  let where_button = home.table_path <> "\t6\t1\t0\t0\t2"
  let show_more = home.table_path <> "\t6\t1\t1"
  list.each([where_button, show_more], fn(path) {
    assert ui_socket.home_accepts(click_on(path))
    assert ui_socket.home_owner_accepts(click_on(path))
    list.each(["change", "input", "keydown", "focus", "submit"], fn(name) {
      assert !ui_socket.home_accepts(
        "{\"kind\":1,\"path\":\"" <> path <> "\",\"name\":\"" <> name <> "\"}",
      )
    })
  })
  assert !ui_socket.home_accepts(click_on("0\t0\t0"))
  assert !ui_socket.home_accepts(click_on(home.table_path <> "9"))
  assert !ui_socket.home_accepts(click_on("0\t3\t1\t6\t1\t1"))
}

fn input_on(path: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"input\",\"event\":{\"target\":{\"value\":\"x\"}}}"
}

// The composer's code picker narrows its rows as the owner types, so the owner's
// home admits an `input` event beneath the sessions region, where the composer is,
// and nowhere else: not the region's own path, not the sidebar, not the sign-ins,
// not a sibling that shares its digits. A member's or an observer-ceiling home
// admits none, since the composer is never drawn there, and the admin socket
// admits none either. A batch with one forbidden event is dropped whole.
pub fn the_owners_home_admits_a_typed_search_only_beneath_the_composer_test() {
  let search = home.table_path <> "\t0\t1\t0\t1\t0"
  assert ui_socket.home_owner_accepts(input_on(search))
  assert ui_socket.home_admin_accepts(input_on(search))
  assert ui_socket.home_owner_accepts(
    "{\"kind\":3,\"messages\":["
    <> input_on(search)
    <> ","
    <> click_on(search)
    <> "]}",
  )

  list.each(
    [
      input_on(home.table_path),
      input_on(home.table_path <> "0"),
      input_on(home.sidebar_path <> "\t1\t0"),
      input_on(home.signins_path <> "\t0"),
      input_on("0\t0\t5"),
      input_on(""),
      "{\"kind\":1,\"name\":\"input\"}",
      // A `change` is admitted beneath the table since protocol-change/051's
      // addendum on the answer form, so this one names a path outside it.
      "{\"kind\":1,\"path\":\"0\\t0\\t5\",\"name\":\"change\"}",
      "{\"kind\":1,\"path\":\"0\\t2\\t1\\t0\",\"name\":\"keydown\"}",
      "{\"kind\":3,\"messages\":["
        <> input_on(search)
        <> ","
        <> input_on(home.sidebar_path <> "\t1")
        <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.home_owner_accepts(frame)
      assert !ui_socket.home_admin_accepts(frame)
    },
  )

  // A member's home, and the admin page, take no typed text at all.
  assert !ui_socket.home_accepts(input_on(search))
  assert !ui_socket.admin_accepts(input_on(search))
  assert !ui_socket.admin_accepts(input_on(admin.body_path <> "\t0"))
}

// The admin page's sidebar has pills, which are clicks, so its socket admits a
// click beneath the sidebar's region and nothing else there: not a submit, not a
// typed input, not the region's own path.
pub fn the_admin_socket_admits_only_clicks_beneath_the_sidebar_test() {
  let pill = admin.sidebar_path <> "\t1\t0\t1"
  assert ui_socket.admin_accepts(click_on(pill))
  assert ui_socket.admin_accepts(
    "{\"kind\":3,\"messages\":[" <> click_on(pill) <> "]}",
  )

  list.each(
    [
      submit_on(pill),
      input_on(pill),
      click_on(admin.sidebar_path),
      click_on(admin.sidebar_path <> "0"),
      "{\"kind\":3,\"messages\":["
        <> click_on(pill)
        <> ","
        <> submit_on(pill)
        <> "]}",
    ],
    fn(frame) {
      assert !ui_socket.admin_accepts(frame)
    },
  )
}

// Protocol-change/106, the addendum on the web view: only the owner's operating
// home is handed the capability to read the projects and answer a ticket, so a
// member's home and a read-only page get no project data and no section.
pub fn only_an_owners_operating_home_is_handed_the_projects_capability_test() {
  let projects =
    home.Projects(
      place: home.Place(
        conversation: fn(_, _, _) { Nil },
        record: fn(_, _) { Nil },
        edit: fn(_, _, _, _) { Nil },
        archive: fn(_, _) { Nil },
        react: fn(_, _, _, _, _) { Nil },
        files: fn(_, _) { Nil },
        file: fn(_, _, _) { Nil },
        pin: fn(_, _, _, _) { Nil },
        remove: fn(_, _, _) { Nil },
      ),
      propose: fn(_, _) { Nil },
      settings: fn(_, _) { Nil },
      govern: fn(_, _, _) { Nil },
      set_settings: fn(_, _, _, _, _) { Nil },
      post: fn(_, _, _, _) { Nil },
      create: fn(_, _, _, _, _) { Nil },
      boards: fn(_) { Nil },
      ticket: fn(_, _, _) { Nil },
      answer: fn(_, _, _, _, _) { Nil },
      close: fn(_, _, _) { Nil },
      stop: fn(_, _, _) { Nil },
      retry: fn(_, _, _) { Nil },
      recheck: fn(_, _, _) { Nil },
      publish: fn(_, _, _) { Nil },
      land: fn(_, _, _) { Nil },
    )
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)
  let assert Some(_) =
    ui_socket.home_projects_capability(owner, access.Operator, projects)
  assert ui_socket.home_projects_capability(owner, access.Observer, projects)
    == None
  assert ui_socket.home_projects_capability(member, access.Operator, projects)
    == None
  assert ui_socket.home_projects_capability(member, access.Observer, projects)
    == None
}

// The review read is an operating page's, owner's or member's, and an
// observer's ceiling is handed none: the daemon refuses an observer the tree's
// bytes, so the page never asks (protocol-change/051, the addendum "the review
// pane"). The acts that follow a review stay the owner's alone.
pub fn only_an_operating_page_is_handed_the_review_read_test() {
  let reads =
    home.Attention(
      feed: fn(_, _) { Nil },
      saved: fn(_, _) { Nil },
      record: fn(_, _, _) { Nil },
      approvals: fn(_, _) { Nil },
      review: Some(fn(_, _) { Nil }),
      review_pause_ms: 0,
      act: None,
      brief: fn(_, _, _) { Nil },
      timeline: fn(_, _, _, _) { Nil },
      span: fn(_, _, _, _, _) { Nil },
    )
  let act =
    home.Act(
      answer: fn(_, _, _, _, _) { Nil },
      close: fn(_, _, _, _, _) { Nil },
      dismiss_stuck: fn(_, _, _, _) { Nil },
      strand: fn(_, _, _, _, _) { Nil },
    )
  let owner = home_principal(access.OwnerPrincipal)
  let member = home_principal(access.MemberPrincipal)

  let assert Some(_) =
    ui_socket.home_attention_capability(owner, access.Operator, reads, act).review
  let assert Some(_) =
    ui_socket.home_attention_capability(member, access.Operator, reads, act).review
  assert ui_socket.home_attention_capability(owner, access.Observer, reads, act).review
    == None
  assert ui_socket.home_attention_capability(
      member,
      access.Observer,
      reads,
      act,
    ).review
    == None

  // A member at the Operator ceiling reads and may not act.
  assert ui_socket.home_attention_capability(
      member,
      access.Operator,
      reads,
      act,
    ).act
    == None
}

// The review pane adds a click for the verdict, Send and Clear, and a submit
// for each file's comment and each find's form, all beneath the table's region:
// a browsing home (a member's, an observer's) admits the clicks and refuses the
// submits, a submitting home admits both, and neither is admitted outside the
// region (protocol-change/051, the addendum "the review pane").
pub fn the_review_forms_need_no_new_admission_test() {
  let comment_form = home.table_path <> "\t1\t0\t2\t0\t4\t0\t1\t0\t0\t2"
  let find_form = home.table_path <> "\t1\t0\t2\t0\t4\t0\t1\t0\t0\t1\t0"
  let verdict = home.table_path <> "\t1\t0\t2\t0\t4\t0\t1\t0\t0\t0\t1"
  let send = home.table_path <> "\t1\t0\t2\t0\t4\t0\t1\t0\t0\t3\t2\t0"

  list.each([comment_form, find_form], fn(form) {
    assert !ui_socket.home_accepts(submit_on(form))
    assert ui_socket.home_owner_accepts(submit_on(form))
  })
  list.each([verdict, send], fn(path) {
    assert ui_socket.home_accepts(click_on(path))
    assert ui_socket.home_owner_accepts(click_on(path))
  })

  // A submit is admitted nowhere outside the table's region.
  list.each([home.sidebar_path <> "\t1\t0\t2", "0\t0\t1"], fn(path) {
    assert !ui_socket.home_accepts(submit_on(path))
    assert !ui_socket.home_owner_accepts(submit_on(path))
  })
}

// A project ticket's thread on Home adds no admission (protocol-change/051, the
// addendum "project tickets on Home"). Its row, its Close, Retry, Stop, Confirm
// and Keep buttons are clicks beneath the table's region, which every home's
// socket admits, and its answer form is a submit beneath it, which only the
// owner's socket admits. The page acts only where it holds the projects
// capability, which is the owner's operating page's alone, so a member's or an
// observer's home admits the clicks and does nothing with them. A click beneath
// the projects section's region is admitted by the owner's socket alone, and a
// submit there by none.
pub fn a_ticket_thread_needs_no_new_admission_test() {
  let answer = home.table_path <> "\t1\t0\t4\t0\t2\t1"
  let control = home.table_path <> "\t1\t0\t4\t0\t3\t0"

  assert !ui_socket.home_accepts(submit_on(answer))
  assert ui_socket.home_owner_accepts(submit_on(answer))
  assert ui_socket.home_accepts(click_on(control))
  assert ui_socket.home_owner_accepts(click_on(control))

  // Outside the table's region a submit is admitted by no socket.
  list.each([home.sidebar_path <> "\t1\t0\t2", "0\t0\t1"], fn(path) {
    assert !ui_socket.home_accepts(submit_on(path))
    assert !ui_socket.home_owner_accepts(submit_on(path))
  })
}

// --- the Insights page (protocol-change/051, the addendum on the Insights pane) --

fn insights_key_at(path: String, event: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"keydown\",\"event\":"
  <> event
  <> "}"
}

fn insights_menu_at(path: String, event: String) -> String {
  "{\"kind\":1,\"path\":"
  <> json.to_string(json.string(path))
  <> ",\"name\":\"change\",\"event\":"
  <> event
  <> "}"
}

// The seven properties the page asks the browser for, as a browser sends them.
fn key_event(pressed: String, tag: String) -> String {
  "{\"key\":"
  <> json.to_string(json.string(pressed))
  <> ",\"shiftKey\":false,\"ctrlKey\":false,\"altKey\":false"
  <> ",\"metaKey\":false,\"repeat\":false,\"target\":{\"tagName\":"
  <> json.to_string(json.string(tag))
  <> "}}"
}

fn menu_event(value: String) -> String {
  "{\"target\":{\"value\":" <> json.to_string(json.string(value)) <> "}}"
}

// Every way a home can hold the capability: a member's or observer's home, the
// owner's, and the owner's that may open the admin page.
fn with_insights() -> List(fn(String) -> Bool) {
  [
    ui_socket.home_accepts_with_insights,
    ui_socket.home_owner_accepts_with_insights,
    ui_socket.home_admin_accepts_with_insights,
  ]
}

// Every home that does not hold it.
fn without_insights() -> List(fn(String) -> Bool) {
  [
    ui_socket.home_accepts,
    ui_socket.home_owner_accepts,
    ui_socket.home_admin_accepts,
  ]
}

// A card's button as the browser sends its path: the region's own path, then the
// subtree separator Lustre puts at the page's `Map` boundary (a carriage
// return), then the path inside the page (`insights_socket_test` takes the same
// shape from a drawn home).
fn card() -> String {
  home.insights_path <> "\r0\t2\t1\tcard/s-gateway/f60"
}

// A home that holds the capability admits one key press and one menu choice
// beneath the Insights path, with the shapes the page sends, and a click there.
// A member's and an observer's home admit them too, since any reader marks.
pub fn a_home_that_holds_the_insights_page_admits_its_key_menu_and_click_test() {
  list.each(with_insights(), fn(admits) {
    assert admits(insights_key_at(card(), key_event("u", "BUTTON")))
    assert admits(insights_menu_at(card(), menu_event("session/s-gateway")))
    assert admits(click_on(card()))
  })
}

// A home that does not hold it admits none of the three at the path, whatever the
// rights of the home: its page draws nothing there.
pub fn a_home_without_the_insights_page_drops_its_events_test() {
  list.each(without_insights(), fn(admits) {
    assert !admits(insights_key_at(card(), key_event("u", "BUTTON")))
    assert !admits(insights_menu_at(card(), menu_event("all")))
    assert !admits(click_on(card()))
  })
}

// Only the Insights path: not its own root, not a sibling that shares its digits,
// not the regions the home admits other things beneath, not the bar.
pub fn the_insights_events_are_admitted_at_no_other_path_test() {
  let neighbours = [
    home.insights_path,
    home.insights_path <> "\t0",
    home.insights_path <> "\t0\t2\t1\tcard/s-gateway/f60",
    home.insights_path <> "0",
    "0\t2\t30\t1",
    "0\t2\t4\t1",
    home.table_path <> "\t0",
    home.signins_path <> "\t0",
    home.sidebar_path <> "\t1\t0",
    home.admin_path,
    "0\t0\t0",
    "",
  ]
  list.each(with_insights(), fn(admits) {
    list.each(neighbours, fn(path) {
      assert !admits(insights_key_at(path, key_event("u", "BUTTON")))
    })
    list.each(
      [home.insights_path, home.insights_path <> "0", "0\t2\t4\t1", ""],
      fn(path) {
        assert !admits(insights_menu_at(path, menu_event("all")))
        assert !admits(click_on(path))
      },
    )
  })

  // The keyboard reaches the table's controls nowhere, as before.
  assert !ui_socket.home_owner_accepts(insights_key_at(
    home.table_path <> "\t0",
    key_event("u", "BUTTON"),
  ))
}

// The table's own change event, which carries no data, still works for the
// owner's table and still does not work at the Insights path.
pub fn the_tables_change_and_the_insights_change_do_not_overlap_test() {
  let radio = home.table_path <> "\t1\t0\t2\t1\t0\t0"
  assert ui_socket.home_owner_accepts_with_insights(change_on(radio))
  assert !ui_socket.home_owner_accepts_with_insights(change_on(card()))
  assert !ui_socket.home_accepts_with_insights(change_on(radio))
}

// A key press holds exactly the seven properties, each of its type. A missing
// one, an extra one, one of another type and an extra member anywhere refuse the
// frame.
pub fn a_key_press_is_exactly_the_seven_properties_test() {
  let tag = "\"target\":{\"tagName\":\"BUTTON\"}"
  let flags = "\"shiftKey\":false,\"ctrlKey\":false,\"altKey\":false"
  let meta = "\"metaKey\":false,\"repeat\":false"
  let bad = [
    // A missing property, each in turn.
    "{\"shiftKey\":false,\"ctrlKey\":false,\"altKey\":false,\"metaKey\":false,\"repeat\":false,"
      <> tag
      <> "}",
    "{\"key\":\"u\",\"ctrlKey\":false,\"altKey\":false,\"metaKey\":false,\"repeat\":false,"
      <> tag
      <> "}",
    "{\"key\":\"u\"," <> flags <> "," <> meta <> "}",
    "{\"key\":\"u\"," <> flags <> "," <> meta <> ",\"target\":{}}",
    "{}",
    // An extra property of the event, and of the target.
    "{\"key\":\"u\","
      <> flags
      <> ","
      <> meta
      <> ",\"code\":\"KeyU\","
      <> tag
      <> "}",
    "{\"key\":\"u\","
      <> flags
      <> ","
      <> meta
      <> ",\"target\":{\"tagName\":\"BUTTON\",\"id\":\"x\"}}",
    // A property of another type, or null.
    "{\"key\":7," <> flags <> "," <> meta <> "," <> tag <> "}",
    "{\"key\":\"u\",\"shiftKey\":\"false\",\"ctrlKey\":false,\"altKey\":false,"
      <> meta
      <> ","
      <> tag
      <> "}",
    "{\"key\":\"u\",\"shiftKey\":null,\"ctrlKey\":false,\"altKey\":false,"
      <> meta
      <> ","
      <> tag
      <> "}",
    "{\"key\":\"u\"," <> flags <> "," <> meta <> ",\"target\":{\"tagName\":3}}",
    "[]",
    "null",
  ]
  list.each(with_insights(), fn(admits) {
    list.each(bad, fn(event) {
      assert !admits(insights_key_at(card(), event))
    })

    // An extra member of the frame itself, and no event at all.
    assert !admits(
      "{\"kind\":1,\"path\":"
      <> json.to_string(json.string(card()))
      <> ",\"name\":\"keydown\",\"extra\":1,\"event\":"
      <> key_event("u", "BUTTON")
      <> "}",
    )
    assert !admits(
      "{\"kind\":1,\"path\":"
      <> json.to_string(json.string(card()))
      <> ",\"name\":\"keydown\"}",
    )
  })
}

// A menu choice holds exactly `target.value`, a string.
pub fn a_menu_choice_is_exactly_the_targets_value_test() {
  let bad = [
    "{}",
    "{\"target\":{}}",
    "{\"target\":{\"value\":3}}",
    "{\"target\":{\"value\":null}}",
    "{\"target\":{\"value\":\"all\",\"selectedIndex\":1}}",
    "{\"target\":{\"value\":\"all\"},\"type\":\"change\"}",
    "{\"value\":\"all\"}",
    "[]",
  ]
  list.each(with_insights(), fn(admits) {
    list.each(bad, fn(event) {
      assert !admits(insights_menu_at(card(), event))
    })
    assert !admits(
      "{\"kind\":1,\"path\":"
      <> json.to_string(json.string(card()))
      <> ",\"name\":\"change\",\"extra\":0,\"event\":"
      <> menu_event("all")
      <> "}",
    )
    assert !admits(
      "{\"kind\":1,\"path\":"
      <> json.to_string(json.string(card()))
      <> ",\"name\":\"change\"}",
    )
  })
}

// Values are bounded: a key's name and a tag's name at 32 bytes, a menu value at
// 136, which is `session/` and a session id of 128 characters. One byte more is
// refused, and the bound is in bytes, not characters.
pub fn the_insights_values_are_bounded_test() {
  let at_name = string.repeat("k", 32)
  let at_value = "session/" <> string.repeat("s", 128)
  list.each(with_insights(), fn(admits) {
    assert admits(insights_key_at(card(), key_event(at_name, "BUTTON")))
    assert admits(insights_key_at(card(), key_event("u", at_name)))
    assert !admits(insights_key_at(card(), key_event(at_name <> "k", "BUTTON")))
    assert !admits(insights_key_at(card(), key_event("u", at_name <> "k")))
    assert !admits(insights_key_at(
      card(),
      key_event(string.repeat("é", 17), "B"),
    ))
    assert admits(insights_menu_at(card(), menu_event(at_value)))
    assert !admits(insights_menu_at(card(), menu_event(at_value <> "s")))
    assert !admits(insights_menu_at(
      card(),
      menu_event(string.repeat("x", 60_000)),
    ))
  })
}

// A frame carries at most one key press and one menu choice, however it is
// batched. A key press and a menu choice together are one of each. Clicks are
// not counted. A batch with an event the home does not admit is dropped whole.
pub fn a_repeated_insights_event_is_dropped_test() {
  let key = insights_key_at(card(), key_event("u", "BUTTON"))
  let menu = insights_menu_at(card(), menu_event("all"))
  let click = click_on(card())
  let batch = fn(messages: List(String)) {
    "{\"kind\":3,\"messages\":[" <> string.join(messages, ",") <> "]}"
  }
  list.each(with_insights(), fn(admits) {
    assert admits(batch([key]))
    assert admits(batch([key, menu]))
    assert admits(batch([key, click, click]))
    assert !admits(batch([key, key]))
    assert !admits(batch([menu, menu]))
    assert !admits(batch([key, click, menu, key]))
    assert !admits(batch([batch([key]), key]))
    assert !admits(
      batch([key, insights_key_at("0\t2\t4", key_event("u", "B"))]),
    )
    assert !admits(batch([]))
  })
}

// Other events at the path are not the page's: it draws no form and no field.
pub fn the_insights_path_admits_no_other_event_test() {
  list.each(with_insights(), fn(admits) {
    list.each(
      ["submit", "input", "focus", "keyup", "keypress", "blur"],
      fn(name) {
        assert !admits(
          "{\"kind\":1,\"path\":"
          <> json.to_string(json.string(card()))
          <> ",\"name\":\""
          <> name
          <> "\",\"event\":"
          <> key_event("u", "BUTTON")
          <> "}",
        )
      },
    )
  })
}

// The session page's sockets admit neither event at those paths: they have no
// Insights page, whatever the frame says.
pub fn the_session_pages_sockets_do_not_admit_the_insights_events_test() {
  let key = insights_key_at(card(), key_event("u", "BUTTON"))
  let menu = insights_menu_at(card(), menu_event("all"))
  assert !ui_socket.observer_accepts(key)
  assert !ui_socket.observer_accepts(menu)
  assert !ui_socket.operator_accepts(key)
  assert !ui_socket.admin_accepts(key)
  assert !ui_socket.admin_accepts(menu)
}

// The socket is chosen from the capability alone: a home with none admits none,
// and a home with one admits the page's events at every right the home holds.
pub fn the_admission_follows_the_capability_alone_test() {
  let key = insights_key_at(card(), key_event("u", "BUTTON"))
  let held = Some(Nil)
  let none: option.Option(Nil) = None
  assert !ui_socket.home_admission(none, none, none, none)(key)
  assert !ui_socket.home_admission(held, none, none, none)(key)
  assert !ui_socket.home_admission(none, none, held, none)(key)
  assert ui_socket.home_admission(none, none, none, held)(key)
  assert ui_socket.home_admission(held, none, none, held)(key)
  assert ui_socket.home_admission(none, held, none, held)(key)
  assert ui_socket.home_admission(none, none, held, held)(key)
}
