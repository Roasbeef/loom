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
import insights_json as j
import lustre/element
import session_view/insight/card
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

// The sample's gateway session alone. Each card `moved` names is given the
// sequence it returns, and the head's count of new cards is `counted` when that
// is given, so a test can place cards at, below or above the brief's coverage.
fn gateway(
  moved: fn(insights_feed.Card) -> option.Option(Int),
  counted: option.Option(Int),
) -> rule.Context {
  let all = fixture.context()
  let mine = fn(session: String) { session == "s-gateway" }

  rule.Context(
    sessions: list.filter(all.sessions, fn(known) { mine(known.session) }),
    needs: list.filter(all.needs, fn(needs) { mine(needs.session) }),
    heads: list.filter_map(all.heads, fn(head) {
      case mine(head.session), counted {
        True, Some(count) ->
          Ok(insights_feed.Head(..head, new_cards: Some(count)))
        True, None -> Ok(head)
        False, _ -> Error(Nil)
      }
    }),
    rows: list.filter_map(all.rows, fn(row) {
      case mine(row.session) {
        True ->
          Ok(
            insights_feed.Row(
              ..row,
              cards: list.map(row.cards, fn(card) {
                case moved(card) {
                  Some(seq) -> insights_feed.Card(..card, seq: Some(seq))
                  None -> card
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

// The sample's brief covers up to this sequence.
const covered = 7312

const covers_at = 1_795_529_160_000

// Every card that is new moves above the coverage.
fn every_new(card: insights_feed.Card) -> option.Option(Int) {
  case card.age == card.New {
    True -> Some(covered + 88)
    False -> None
  }
}

// One card moves to exactly the coverage, which a press reaches.
fn the_first_at_the_edge(card: insights_feed.Card) -> option.Option(Int) {
  case card.id == "f60" {
    True -> Some(covered)
    False -> None
  }
}

// One card moves just above the coverage, which a press does not reach.
fn the_first_above(card: insights_feed.Card) -> option.Option(Int) {
  case card.id == "f60" {
    True -> Some(covered + 1)
    False -> None
  }
}

fn none(_: insights_feed.Card) -> option.Option(Int) {
  None
}

fn the_sentence(left: String, verb: String) -> String {
  left
  <> " newer than the brief (it covers up to Tue 14:06 UTC) "
  <> verb
  <> " new."
}

// With every new card at or below the coverage a press clears them all, so the
// button is offered and nothing is said to be left.
pub fn a_press_that_clears_every_new_card_is_offered_plain_test() {
  let context = gateway(none, None)

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 8, left: 0, up_to: covers_at)

  let html = drawn(context)
  assert string.contains(html, "Mark caught up to")
  assert !string.contains(html, "newer than the brief")
}

// A card exactly at the coverage is cleared by a press, so a `>` that became a
// `>=` in the rule would count it as left.
pub fn a_card_at_the_coverage_is_cleared_and_one_above_is_left_test() {
  assert rule.mark_reach(session_of(gateway(the_first_at_the_edge, None)))
    == rule.Reach(cleared: 8, left: 0, up_to: covers_at)

  let above = gateway(the_first_above, None)

  assert rule.mark_reach(session_of(above))
    == rule.Reach(cleared: 7, left: 1, up_to: covers_at)

  let html = drawn(above)
  assert string.contains(html, "Mark caught up to")
  assert string.contains(html, the_sentence("1", "stays"))
}

// Every new card above the coverage: a press would change nothing, so no button
// promises to, and the tab says how many stay new.
pub fn a_press_that_clears_nothing_is_not_offered_test() {
  let context = gateway(every_new, None)

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 0, left: 8, up_to: covers_at)

  let html = drawn(context)
  assert !string.contains(html, "Mark caught up to")
  assert string.contains(html, the_sentence("8", "stay"))
}

// The head can count more new cards than the row delivered. The count drawn is
// the larger, and a press clears only what the row holds at or below the
// coverage, so none here: no button, and the whole drawn count stays new.
pub fn a_head_count_above_the_rows_is_left_after_a_press_test() {
  let context = gateway(every_new, Some(12))

  assert rule.mark_reach(session_of(context))
    == rule.Reach(cleared: 0, left: 12, up_to: covers_at)

  let html = drawn(context)
  assert string.contains(html, "12 new")
  assert !string.contains(html, "Mark caught up to")
  assert string.contains(html, the_sentence("12", "stay"))
}

// "Mark all caught up" and the tab agree: the session whose press clears nothing
// is skipped, with the reason in words.
pub fn the_confirmation_skips_a_press_that_clears_nothing_test() {
  let plan = rule.plan(gateway(every_new, None))
  let confirmation = rule.confirmation(plan)

  assert confirmation.marks == []
  assert list.map(confirmation.skipped, fn(skipped) { skipped.reason })
    == ["Its new cards are newer than the brief"]

  let partial = rule.confirmation(rule.plan(gateway(the_first_above, None)))
  assert list.length(partial.marks) == 1
}

// A session whose row was damaged is not marked, so the tab says nothing about
// what a press would leave.
pub fn a_doubted_session_draws_no_sentence_test() {
  let context = gateway(every_new, None)
  let doubted =
    rule.Context(
      ..context,
      rows: list.map(context.rows, fn(row) {
        insights_feed.Row(..row, completeness: insights_feed.Incomplete)
      }),
    )

  assert rule.mark_reach(session_of(doubted)) == rule.NoPress

  let html = drawn(doubted)
  assert !string.contains(html, "Mark caught up to")
  assert !string.contains(html, "newer than the brief")
}

// A session with no `mark_to` offers no press.
pub fn no_mark_to_is_no_press_test() {
  let context = gateway(none, None)
  let bare =
    rule.Context(
      ..context,
      rows: list.map(context.rows, fn(row) {
        insights_feed.Row(..row, mark_to: None)
      }),
    )

  assert rule.mark_reach(session_of(bare)) == rule.NoPress
}

// A session with cards, none new, and records the cards do not cover yet says
// that no new card has been written, not that there is nothing new.
pub fn the_empty_heading_waits_for_the_newer_records_test() {
  let tab = fn(records: Int) {
    let context =
      j.one_session(
        [
          j.head_json("s-1", [
            #("newer_records", j.i(records)),
            #("newer", j.s("at_least")),
          ]),
        ],
        [j.row_json("s-1", "current", [j.card_json("c1", [])], [])],
      )

    element.to_string(insights.tab(
      insights.Page(plan: rule.plan(context), sources: dict.new()),
      insights.start(insights.NowOff, 2000),
      insights.Resting,
    ))
  }

  assert string.contains(tab(5), "No new cards yet")
  assert !string.contains(tab(5), "Nothing new")
  assert string.contains(tab(0), "Nothing new")
}

// A session the reader never marked says when it can be marked caught up, but
// only when its cards were read whole and hold no point a mark could reach: no
// brief yet. Every other unmarked session says only that it is not marked.
// Both kinds are drawn, so neither branch is checked against nothing.
pub fn an_unmarked_session_says_when_it_can_be_marked_test() {
  // The sample's rows all have a brief, so the same rows with none give the
  // other kind.
  let all = fixture.context()
  let unbriefed =
    rule.Context(
      ..all,
      rows: list.map(all.rows, fn(row) {
        insights_feed.Row(..row, mark_to: None)
      }),
    )
  let sessions = list.append(rule.plan(all).cards, rule.plan(unbriefed).cards)
  let no_brief = fn(session: rule.Session) {
    case session.facts.trust, session.reading {
      rule.Trusted, rule.Cards(insights_feed.Row(mark_to: None, ..)) -> True
      _, _ -> False
    }
  }
  let none_yet = list.filter(sessions, no_brief)
  let others = list.filter(sessions, fn(session) { !no_brief(session) })

  assert none_yet != []
  assert others != []
  list.each(none_yet, fn(session) {
    assert rule.unmarked_words(session)
      == "Not marked by you yet. It can be marked caught up once its first brief is written."
  })
  list.each(others, fn(session) {
    assert rule.unmarked_words(session) == "Not marked by you yet"
  })
}
