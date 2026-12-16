//// The session page's Insights tab (protocol-change/135, the design note's
//// section 9.2): where the pane is drawn, what a page without the capability
//// draws, and how the tab's own button reaches the daemon.
////
//// The path tests are the layout half of the socket's rule. The daemon admits a
//// `click` and a `keydown` beneath `component.insights_prefix` for a page that
//// holds the capability, so these tests fail if the pane moves, if a handler of
//// any other kind comes to sit beneath the prefix, or if a `keydown` is drawn
//// anywhere else on the page.

import core/json
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import insights_json as j
import lustre/element.{type Element}
import page_fixture
import web_view/component
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/operator_page
import web_view/view/insights_view as insights

@external(erlang, "page_events_ffi", "deep_handlers")
fn handlers(view: Element(message)) -> List(String)

@external(erlang, "page_events_ffi", "resolves")
fn resolves(view: Element(message), key: String) -> Bool

/// What the daemon was asked.
type Asked {
  CaughtUp(List(rule.Marking))
  Switched(insights_pane.Switch)
}

// A capability that records what it is asked and answers at once.
fn local(asked: Subject(Asked)) -> insights_pane.Local {
  insights_pane.Local(
    reads: insights_pane.Insights(
      read: fn(deliver) { deliver(fixture.context()) },
      inbox: fn(_) { Nil },
      source: fn(_, _) { Nil },
      mark: fn(_, _) { Nil },
      caught_up: fn(marks, deliver) {
        process.send(asked, CaughtUp(marks))
        deliver(Ok(Nil))
      },
    ),
    clock: fn() { 7_400_000 },
    switch: None,
  )
}

// A page that holds the capability and has heard the sample's context.
fn offered(asked: Subject(Asked)) -> component.Model(page_fixture.Wire) {
  let start = page_fixture.start()
  let model =
    component.Start(
      ..start,
      transport: component.Transport(
        ..start.transport,
        insights: Some(local(asked)),
      ),
    )
    |> component.new

  page_fixture.run(model, component.update, [
    component.InsightsHeard(fixture.context()),
  ])
}

fn plain() -> component.Model(page_fixture.Wire) {
  component.new(page_fixture.start())
}

fn beneath(keys: List(String)) -> List(String) {
  list.filter(keys, string.starts_with(_, component.insights_prefix))
}

fn events(keys: List(String)) -> List(String) {
  list.filter_map(keys, fn(key) {
    case string.split(key, "\n") {
      [_, event] -> Ok(event)
      _ -> Error(Nil)
    }
  })
}

// The pane is the panel's eighth child, after the Evolution pane, so no path the
// socket admits moved.
pub fn the_insights_pane_is_the_panels_eighth_child_test() {
  assert component.insights_path == "0\t3\t7"
  assert component.insights_prefix == component.insights_path <> "\r"
  assert component.evolution_path == "0\t3\t6"
  assert component.notes_path == "0\t3\t5"
}

// A page that does not hold the capability draws no pane and no attribute, and
// registers nothing beneath the prefix: the panel is what it was.
pub fn a_page_without_the_capability_draws_no_tab_test() {
  let html = element.to_string(component.view(plain()))
  assert !string.contains(html, "pane-insights")
  assert !string.contains(html, "insights=\"trial\"")
  assert beneath(handlers(component.view(plain()))) == []
  assert beneath(handlers(operator_page.view(plain()))) == []
}

// A page that holds it names the tab to the shell and draws the pane.
pub fn a_page_with_the_capability_draws_the_tab_test() {
  let asked = process.new_subject()
  let html = element.to_string(component.view(offered(asked)))
  assert string.contains(html, "insights=\"trial\"")
  assert string.contains(html, "pane-insights")
}

// Only clicks and key presses are registered beneath the prefix, on both pages,
// and every path resolves in the handler table as the runtime reads it.
pub fn every_handler_beneath_the_prefix_is_a_click_or_a_key_test() {
  let asked = process.new_subject()
  let model = offered(asked)

  pinned(component.view(model))
  pinned(operator_page.view(model))
}

// What the prefix holds on one page's view.
fn pinned(view: Element(message)) -> Nil {
  let keys = beneath(handlers(view))
  assert keys != []
  assert list.all(events(keys), fn(event) {
    list.contains(["click", "keydown"], event)
  })
  assert list.all(keys, fn(key) { resolves(view, key) })

  // No key press is registered outside the pane.
  let outside =
    list.filter(handlers(view), fn(key) {
      !string.starts_with(key, component.insights_prefix)
    })
  assert !list.contains(events(outside), "keydown")
}

// "Mark caught up to" sends the marks it was drawn with to the daemon, once.
pub fn the_mark_button_reaches_the_daemon_test() {
  let asked = process.new_subject()
  let model = offered(asked)
  let marks = rule.confirmation(rule.plan(fixture.context())).marks
  assert marks != []

  let _ =
    page_fixture.run(model, component.update, [
      component.InsightsPressed(insights.CaughtUpPressed(marks)),
    ])
  assert process.receive(asked, 0) == Ok(CaughtUp(marks))
  assert process.receive(asked, 0) == Error(Nil)
}

// A list of marks the page would not offer now sends nothing.
pub fn a_stale_mark_list_sends_nothing_test() {
  let asked = process.new_subject()
  let _ =
    page_fixture.run(offered(asked), component.update, [
      component.InsightsPressed(insights.CaughtUpPressed([])),
    ])
  assert process.receive(asked, 0) == Error(Nil)
}

// A page with no capability ignores the pane's messages.
pub fn a_page_without_the_capability_ignores_the_panes_messages_test() {
  let model = plain()
  let after =
    page_fixture.run(model, component.update, [
      component.InsightsHeard(fixture.context()),
    ])
  assert element.to_string(component.view(after))
    == element.to_string(component.view(model))
}

// A page of an off session, for an owner (which holds a switch) or for anyone
// else (which does not).
fn off_page(
  asked: Subject(Asked),
  owner: Bool,
) -> component.Model(page_fixture.Wire) {
  let start = page_fixture.start()
  let held = local(asked)
  let held = case owner {
    True ->
      insights_pane.Local(
        ..held,
        switch: Some(fn(change, _) { process.send(asked, Switched(change)) }),
      )
    False -> held
  }
  let context =
    j.one_session([j.head_json("s-1", [#("status", j.s("off"))])], [])

  component.Start(
    ..start,
    transport: component.Transport(..start.transport, insights: Some(held)),
  )
  |> component.new
  |> page_fixture.run(component.update, [component.InsightsHeard(context)])
}

// The owner's page offers turning on, and the press reads the recipient from the
// daemon through the switch; the daemon's answer shows the approval.
pub fn the_owners_page_offers_turning_on_and_asks_for_the_recipient_test() {
  let asked = process.new_subject()
  let model = off_page(asked, True)
  assert string.contains(
    element.to_string(component.view(model)),
    "Turn on insights for this session",
  )

  let pressed =
    page_fixture.run(model, component.update, [
      component.InsightsPressed(insights.TurnOnAsked),
    ])
  assert process.receive(asked, 0) == Ok(Switched(insights_pane.ReadRecipient))

  let offered =
    page_fixture.run(pressed, component.update, [
      component.InsightsSwitched(insights_pane.Approval(
        recipient: json.Object([]),
        words: "model glm-5.2 at the example host",
      )),
    ])
  let html = element.to_string(component.view(offered))
  assert string.contains(html, "glm-5.2")
  assert string.contains(html, "Approve and turn on")

  let _ =
    page_fixture.run(offered, component.update, [
      component.InsightsPressed(insights.TurnOnApproved),
    ])
  assert process.receive(asked, 0)
    == Ok(Switched(insights_pane.TurnOn(json.Object([]))))
}

// A page that is not the owner's draws no control and sends nothing for a press,
// and the sockets' predicates see no handler for the switch there.
pub fn a_page_that_is_not_the_owners_neither_draws_nor_sends_the_switch_test() {
  let asked = process.new_subject()
  let model = off_page(asked, False)
  let html = element.to_string(component.view(model))
  assert !string.contains(html, "Turn on insights")
  assert !string.contains(html, "insights-menu")
  assert beneath(handlers(component.view(model))) == []

  let _ =
    page_fixture.run(model, component.update, [
      component.InsightsPressed(insights.TurnOnAsked),
      component.InsightsPressed(insights.TurnOffPressed),
    ])
  assert process.receive(asked, 0) == Error(Nil)
}
