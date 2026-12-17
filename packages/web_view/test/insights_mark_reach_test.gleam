//// What a press of the Insights tab's "Mark caught up" can clear
//// (protocol-change/135, section 8). A press marks only up to the brief's
//// coverage, so a new card above it stays new; the live drive showed "3 new"
//// beside a button that did nothing. These tests give the session cards newer
//// than the brief's coverage and read what the tab offers beside the count.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import lustre/element
import session_view/insight/card
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

// The sample's gateway session alone, with the sequence of each card `moved`
// names set above the brief's coverage.
fn gateway(moved: fn(insights_feed.Card) -> Bool) -> rule.Context {
  let all = fixture.context()
  let mine = fn(session: String) { session == "s-gateway" }

  rule.Context(
    sessions: list.filter(all.sessions, fn(known) { mine(known.session) }),
    needs: list.filter(all.needs, fn(needs) { mine(needs.session) }),
    heads: list.filter(all.heads, fn(head) { mine(head.session) }),
    rows: list.filter_map(all.rows, fn(row) {
      case mine(row.session) {
        True ->
          Ok(
            insights_feed.Row(
              ..row,
              cards: list.map(row.cards, fn(card) {
                case moved(card) {
                  True -> insights_feed.Card(..card, seq: Some(7400))
                  False -> card
                }
              }),
            ),
          )
        False -> Error(Nil)
      }
    }),
    failed: [],
  )
}

fn session_of(context: rule.Context) -> rule.Session {
  let assert [session] = rule.plan(context).cards
    as "the gateway session has a card"
  session
}

fn drawn(context: rule.Context) -> String {
  element.to_string(insights.tab(
    insights.Page(plan: rule.plan(context), sources: dict.new()),
    insights.start(insights.NowOff, 1_795_530_000_000),
    insights.Resting,
  ))
}

// Every card that is new moves above the coverage.
fn every_new(card: insights_feed.Card) -> Bool {
  card.age == card.New
}

fn the_first(card: insights_feed.Card) -> Bool {
  card.id == "f60"
}

fn none(_: insights_feed.Card) -> Bool {
  False
}

// With every new card at or below the coverage a press clears them all, so the
// button is offered and nothing is said to be left.
pub fn a_press_that_clears_every_new_card_is_offered_plain_test() {
  let context = gateway(none)

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 8, left: 0, up_to: 1_795_529_160_000)

  let html = drawn(context)
  assert string.contains(html, "Mark caught up to")
  assert !string.contains(html, "cannot be marked yet")
  assert !string.contains(html, "after the mark")
}

// Every new card above the coverage: a press would change nothing, so no button
// promises to, and the tab says why.
pub fn a_press_that_clears_nothing_is_not_offered_test() {
  let context = gateway(every_new)

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 0, left: 8, up_to: 1_795_529_160_000)

  let html = drawn(context)
  assert !string.contains(html, "Mark caught up to")
  assert string.contains(
    html,
    "8 new cards are newer than the brief (it covers up to Tue 14:06 UTC), so they cannot be marked yet.",
  )
}

// Some above and some below: the button stays, since it clears the others, and
// the tab says that the one above stays new after it.
pub fn a_press_that_clears_some_says_what_stays_new_test() {
  let context = gateway(the_first)

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 7, left: 1, up_to: 1_795_529_160_000)

  let html = drawn(context)
  assert string.contains(html, "Mark caught up to")
  assert string.contains(
    html,
    "1 of them is newer than Tue 14:06 UTC and stays new after the mark.",
  )
}

// A session with no `mark_to` offers no press.
pub fn no_mark_to_is_no_press_test() {
  let context = gateway(none)
  let bare =
    rule.Context(
      ..context,
      rows: list.map(context.rows, fn(row) {
        insights_feed.Row(..row, mark_to: None)
      }),
    )

  assert rule.mark_reach(session_of(bare)) == rule.NoPress
}
