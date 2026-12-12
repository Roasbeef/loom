//// What `<loom-insight-focus>` does in each place the Insights page draws it.

import web_client/insight_focus_rule as rule

pub fn a_dialog_takes_the_focus_even_inside_a_card_test() {
  assert rule.purpose(Ok("dialog"), Ok("card")) == rule.Confirming("dialog")
  assert rule.purpose(Ok("dialog"), Error(Nil)) == rule.Confirming("dialog")
}

pub fn a_card_alone_is_brought_into_view_test() {
  assert rule.purpose(Error(Nil), Ok("card")) == rule.Showing("card")
}

pub fn an_element_in_neither_place_does_nothing_test() {
  assert rule.purpose(Error(Nil), Error(Nil)) == rule.Idle
}

// The focus goes to the button that changes nothing, so a key pressed by habit
// does not mark a session.
pub fn the_focus_goes_to_cancel_and_returns_to_the_main_button_test() {
  assert rule.cancel_selector == ".insights-confirm-no"
  assert rule.return_selector == ".insights-markall"
}
