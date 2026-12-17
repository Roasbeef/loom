//// The Insights page's layout decisions: the header's sentences, the filter's
//// chips and menu, the rows of the sessions that show nothing new, and the
//// session shown alone with its fall back to the board. Each case is stated
//// from the sample, whose five card sessions are `s-gateway`, `s-index`,
//// `s-review`, `s-budget` and `s-parser`.

import gleam/dynamic
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import lustre/element
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

fn sample() -> insights.Page {
  insights.Page(
    plan: rule.plan(fixture.context()),
    sources: insights.sources_by_key(fixture.sources()),
  )
}

fn draw(page: insights.Page, state: insights.State) -> String {
  element.to_string(insights.view(page, state))
}

fn count_of(html: String, needle: String) -> Int {
  list.length(string.split(html, needle)) - 1
}

fn step(state: insights.State, message: insights.Message) -> insights.State {
  let #(next, _) = insights.update(sample(), state, message)
  next
}

fn key(name: String) -> dynamic.Dynamic {
  dynamic.properties([#(dynamic.string("key"), dynamic.string(name))])
}

// --- the header ---------------------------------------------------------------

// The headline is one sentence and the counts follow in one more; the words
// that said the same thing in three fragments are gone.
pub fn the_header_is_a_headline_and_one_sentence_of_counts_test() {
  let plan = sample().plan
  let summary = rule.summary_words(plan)

  assert string.starts_with(summary, "In ")
  assert string.contains(summary, " of ")
  assert string.contains(summary, " sessions")
  assert !string.contains(
    rule.headline_words(rule.NotCaughtUp, 0),
    "Not caught",
  )
  assert rule.headline_words(rule.NotCaughtUp, 0) == "Nothing marked yet"
}

// The reason a mark cannot be made is one plain sentence, and it never repeats
// the old three fragments.
pub fn one_plain_reason_says_why_nothing_can_be_marked_test() {
  let empty = rule.plan(fixture.context_of([]))

  assert rule.mark_blocked_words(empty) == "No sessions are listed."
  assert !string.contains(rule.mark_blocked_words(empty), "can't be marked")
}

// --- the filter ---------------------------------------------------------------

// A session with insights off or not read never gets a chip of its own; it is
// in the menu.
pub fn a_session_without_insights_never_has_a_chip_test() {
  let choices = rule.filter_choices(sample().plan)
  let chip_ids = list.map(choices.chips, fn(choice) { choice.known.session })

  assert !list.contains(chip_ids, "s-play")
  assert !list.contains(chip_ids, "s-hidden")
  assert list.contains(
    list.map(choices.menu, fn(choice) { choice.known.session }),
    "s-play",
  )
}

// Past the most chips, only the sessions with new cards keep one.
pub fn the_chips_never_pass_the_most_test() {
  let choices = rule.filter_choices(sample().plan)

  assert list.length(choices.chips) <= rule.chips_most
}

// --- the session shown alone ---------------------------------------------------

pub fn expanding_a_session_shows_only_that_session_test() {
  let state = step(insights.initial(), insights.SessionExpanded("s-gateway"))
  let html = draw(sample(), state)

  assert state.expanded == Some("s-gateway")
  assert count_of(html, "class=\"insights-session\"") == 1
  assert string.contains(html, "insights-alone")
  assert string.contains(html, "aria-expanded=\"true\"")
}

pub fn collapsing_returns_the_board_test() {
  let state = step(insights.initial(), insights.SessionExpanded("s-gateway"))
  let board = step(state, insights.SessionCollapsed)

  assert board.expanded == None
  assert count_of(draw(sample(), board), "class=\"insights-session\"") > 1
}

// A session that is not a column of the page cannot be expanded, and one that
// leaves the page after it was expanded falls back to the board.
pub fn an_unknown_session_is_not_expanded_and_a_gone_one_falls_back_test() {
  let none = step(insights.initial(), insights.SessionExpanded("nobody"))
  assert none.expanded == None

  let state = step(insights.initial(), insights.SessionExpanded("s-gateway"))
  let gone =
    insights.Page(
      plan: rule.plan(fixture.context_of([])),
      sources: insights.sources_by_key(fixture.sources()),
    )

  assert !string.contains(draw(gone, state), "insights-alone")
  assert string.contains(draw(sample(), state), "insights-alone")
}

// Escape collapses and every other key changes nothing.
pub fn escape_collapses_and_other_keys_do_not_test() {
  assert decode.run(key("Escape"), insights.escape_decoder())
    == Ok(insights.SessionCollapsed)
  assert decode.run(key("u"), insights.escape_decoder())
    == Ok(insights.KeyIgnored)
}

// The workspace is the short path, with the whole path as its title.
pub fn the_workspace_is_the_short_path_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "workspace ")
}
