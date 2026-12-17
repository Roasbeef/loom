//// What the session tab says when it has nothing to show, and the owner's
//// controls for turning insights on and off (docs/design-notes/session-insights.md,
//// section 9.2). The states are made from one session's head and row, so each is
//// the page's own plan and not a string written for the test.

import core/json
import gleam/dict
import gleam/list
import gleam/string
import insights_fixture as fixture
import insights_json as j
import lustre/element
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/view/insights_view as insights

// The tab of one session with this head and row, drawn for this control.
fn drawn(
  head: List(#(String, json.JsonValue)),
  row: List(json.JsonValue),
  control: insights.Control,
) -> String {
  let context = j.one_session([j.head_json("s-1", head)], row)
  let page = insights.Page(plan: rule.plan(context), sources: dict.new())

  element.to_string(insights.tab(
    page,
    insights.start(insights.NowOff, 2000),
    control,
  ))
}

fn off(control: insights.Control) -> String {
  drawn([#("status", j.s("off"))], [], control)
}

// A session whose insights are off says so, in words that say nothing was sent.
pub fn an_off_session_says_nothing_was_sent_test() {
  let html = off(insights.Unowned)
  assert string.contains(html, "Insights off")
  assert string.contains(html, "nothing from it has been sent to a model")
  assert !string.contains(html, "Turn on insights")
}

// A session that was never read says so.
pub fn a_session_nothing_was_read_for_says_so_test() {
  let html = drawn([#("status", j.s("not_read"))], [], insights.Unowned)
  assert string.contains(html, "Not read yet")
  assert string.contains(html, "Nothing has been read for this session yet.")
}

// A rewind that reset the reader's mark says why the session is not caught up.
pub fn a_rewound_session_says_it_was_rewound_test() {
  let html =
    drawn(
      [],
      [
        j.row_json("s-1", "current", [], [
          #("mark", json.Null),
          #("mark_reset", j.s("rewind")),
        ]),
      ],
      insights.Unowned,
    )
  assert string.contains(html, "this session was rewound")
}

// The tab says it is a trial in its own header, and its own words are "Insights".
pub fn the_header_says_trial_test() {
  let html =
    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(fixture.context()), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Unowned,
    ))
  assert string.contains(html, "insights-trial")
  assert string.contains(html, ">Trial<")
}

// Only the owner's tab draws a switch control: an observer's and a member's tab
// are `Unowned`, and draw neither the offer nor the header's menu.
pub fn a_tab_that_is_not_the_owners_draws_no_switch_test() {
  let with_card =
    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(fixture.context()), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Unowned,
    ))
  assert !string.contains(with_card, "insights-menu")
  assert !string.contains(with_card, "Turn off for this session")
  assert !string.contains(off(insights.Unowned), "Turn on insights")
}

// The owner of an off session is offered turning on, and of a session with cards
// the menu that turns off.
pub fn the_owner_is_offered_the_switch_test() {
  assert string.contains(
    off(insights.Resting),
    "Turn on insights for this session",
  )

  let with_card =
    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(fixture.context()), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Resting,
    ))
  assert string.contains(with_card, "Turn off for this session")
}

// The approval names the recipient in the daemon's words, says nothing is sent
// yet, and offers approving and backing out.
pub fn the_approval_names_the_recipient_and_waits_test() {
  let words =
    "OpenAI-compatible API at https://inference.example/v1, model glm-5.2, using the key named EXAMPLE_KEY."
  let html =
    off(insights.Approving(recipient: json.Null, words:, ask: insights.FirstAsk))

  assert string.contains(html, "glm-5.2")
  assert string.contains(html, "Nothing is sent until you approve it.")
  assert string.contains(html, "Approve and turn on")
  assert string.contains(html, "Cancel")
  assert !string.contains(html, "route changed")

  let again =
    off(insights.Approving(
      recipient: json.Null,
      words:,
      ask: insights.AskedAgain,
    ))
  assert string.contains(again, "route changed")
}

// A refusal is shown in its own words, with a way to try again.
pub fn a_refusal_is_shown_with_a_way_to_try_again_test() {
  let html = off(insights.Stopped("Open the session first, then try again."))
  assert string.contains(html, "Open the session first")
  assert string.contains(html, "Try again")
}

// A recipient answer turns Asking into the approval, an approval pressed sends the
// daemon the recipient exactly as it came, and a route that changed asks again.
pub fn the_switch_runs_in_the_order_the_daemon_answers_test() {
  let recipient = json.Object([#("host", json.String("h"))])
  let pane = insights_pane.owned(insights_pane.open(0))

  let #(asking, actions) = insights_pane.update(pane, insights.TurnOnAsked, 0)
  assert actions == [insights_pane.Switch(insights_pane.ReadRecipient)]
  assert asking.control == insights.Reading

  let #(offered, _) =
    insights_pane.switched(
      asking,
      insights_pane.Approval(recipient:, words: "w"),
    )
  assert offered.control
    == insights.Approving(recipient:, words: "w", ask: insights.FirstAsk)

  let #(turning, sent) =
    insights_pane.update(offered, insights.TurnOnApproved, 0)
  assert sent == [insights_pane.Switch(insights_pane.TurnOn(recipient))]
  assert turning.control == insights.Turning

  let #(again, _) =
    insights_pane.switched(
      turning,
      insights_pane.Approval(recipient:, words: "new"),
    )
  assert again.control
    == insights.Approving(recipient:, words: "new", ask: insights.AskedAgain)

  let #(done, read) = insights_pane.switched(turning, insights_pane.SwitchedOn)
  assert done.control == insights.Resting
  assert read == [insights_pane.Read]
}

// A page that is not the owner's holds no control, so a press moves nothing and
// asks nothing, whatever message arrives.
pub fn a_pane_that_is_not_the_owners_ignores_every_switch_press_test() {
  let pane = insights_pane.open(0)
  assert pane.control == insights.Unowned

  list.each(
    [
      insights.TurnOnAsked,
      insights.TurnOnApproved,
      insights.TurnOnCancelled,
      insights.TurnOffPressed,
    ],
    fn(message) {
      let #(next, actions) = insights_pane.update(pane, message, 0)
      assert next.control == insights.Unowned
      assert actions == []
    },
  )

  let #(next, actions) = insights_pane.switched(pane, insights_pane.SwitchedOn)
  assert next.control == insights.Unowned
  assert actions == []
}

// A session that is on but shows no card still has the header's menu, so the
// owner who has just turned it on can turn it off; an off session has none,
// because it offers turning on.
pub fn an_empty_session_that_is_on_can_be_turned_off_test() {
  let rewound =
    drawn(
      [],
      [
        j.row_json("s-1", "current", [], [
          #("mark", json.Null),
          #("mark_reset", j.s("rewind")),
        ]),
      ],
      insights.Resting,
    )
  assert string.contains(rewound, "Turn off for this session")

  assert !string.contains(off(insights.Resting), "Turn off for this session")
  assert string.contains(off(insights.Resting), "Turn on insights")
}

// The live drive drew both items at the same absolute position, so one hid the
// other, and the native disclosure stayed open under the confirmation. The menu
// is now a toggle and one list inside the `<loom-popover>` that closes on a
// press outside its `panel` mark, which an item must not carry.
pub fn the_menu_lists_its_items_in_one_closing_popover_test() {
  let html =
    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(fixture.context()), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Resting,
    ))

  assert string.contains(html, "<loom-popover>")
  assert string.contains(html, "data-popover=\"toggle\"")
  assert string.contains(html, "class=\"insights-menu-list\"")
  assert !string.contains(html, "<details class=\"insights-menu\"")
  assert !string.contains(html, "data-popover=\"panel\"")
}

// A workspace is a long absolute path, and the head has room for a few letters
// of it beside the Trial chip and the menu. It reads as the session's own header
// writes it, the last two directories, and the whole path is the title.
pub fn the_head_shortens_a_long_workspace_and_keeps_the_path_as_title_test() {
  let path = "/private/tmp/claude-501/s/ins-live/ws"
  let all = fixture.context()
  let context =
    rule.Context(
      ..all,
      sessions: list.map(all.sessions, fn(known) {
        rule.Known(..known, workspace: session_brief.untrusted(path))
      }),
    )
  let html =
    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(context), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Resting,
    ))

  assert string.contains(html, "workspace …/ins-live/ws")
  assert string.contains(html, "title=\"" <> path <> "\"")
  assert !string.contains(html, "workspace /private")
}
