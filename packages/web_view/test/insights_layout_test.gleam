//// The Insights page's layout decisions: the header's sentences, the filter's
//// chips and menu, the rows of the sessions that show nothing new, and the
//// session shown alone with its fall back to the board. Each case is stated
//// from the sample, whose five card sessions are `s-gateway`, `s-index`,
//// `s-review`, `s-budget` and `s-parser`.

import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import insights_json as j
import lustre/element
import web_view/insights_rule as rule
import web_view/session_brief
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

/// The numbers from 1 to `last`.
fn numbers(last: Int) -> List(Int) {
  int.range(from: last, to: 0, with: [], run: fn(all, n) { [n, ..all] })
}

@external(erlang, "page_events_ffi", "handlers")
fn handlers(view: element.Element(message)) -> List(String)

/// A page of sessions `s-1` to `s-count`, each with this many new cards.
fn many(count: Int, new: Int) -> insights.Page {
  let heads =
    list.map(numbers(count), fn(number) {
      j.head_json("s-" <> int.to_string(number), [#("new_cards", j.i(new))])
    })

  insights.Page(
    plan: rule.plan(fixture.context_of(j.heads_of(heads))),
    sources: insights.sources_by_key([]),
  )
}

// --- the header ---------------------------------------------------------------

pub fn the_headline_says_each_state_in_its_own_words_test() {
  assert rule.headline_words(rule.NotCaughtUp, 0) == "Nothing marked yet"
  assert rule.headline_words(rule.NewSinceLast(0), 0)
    == "Nothing new since you last caught up"
  assert rule.headline_words(rule.NewSince(0, 1_795_456_800_000), 0)
    == "Nothing new since " <> rule.clock_words(0, 1_795_456_800_000)
  assert rule.headline_words(rule.NewSince(5, 1_795_456_800_000), 0)
    == rule.title_words_at(rule.NewSince(5, 1_795_456_800_000), 0)
}

// The counts are one sentence, said over the sessions that have insights on,
// and not at all when none has anything new.
pub fn the_summary_counts_the_sessions_with_new_cards_test() {
  assert rule.summary_words(many(2, 3).plan)
    == "In 2 of 2 sessions. 2 sessions are still loading."
  assert rule.summary_words(many(2, 0).plan) == ""
}

// The reason a mark cannot be made is one plain sentence.
pub fn one_plain_reason_says_why_nothing_can_be_marked_test() {
  let empty = rule.plan(fixture.context_of([]))

  assert rule.mark_blocked_words(empty) == "No sessions are listed."
  assert rule.mark_blocked_words(many(2, 0).plan)
    == "You are already caught up."
  assert rule.mark_blocked_words(many(2, 3).plan)
    == "Nothing can be marked yet."
}

// Every session is marked and nothing is new, but one session's count is not
// known, so the reader is not known to be caught up.
pub fn an_unknown_count_is_not_already_caught_up_test() {
  let heads = [
    j.head_json("s-1", [#("new_cards", j.s("many"))]),
    j.head_json("s-2", [#("new_cards", j.i(0))]),
  ]
  let plan =
    rule.plan(
      rule.Context(
        ..j.one_session(heads, []),
        sessions: [fixture.named("s-1"), fixture.named("s-2")],
        needs: [fixture.quiet("s-1"), fixture.quiet("s-2")],
      ),
    )

  assert plan.count_unknown == 1
  assert rule.mark_blocked_words(plan) == "Nothing can be marked yet."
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

// Over the most chips, the chips are the sessions with new cards, six of them,
// and every other session is in the menu.
pub fn over_six_sessions_only_six_have_chips_test() {
  let plan = many(8, 2).plan
  let choices = rule.filter_choices(plan)

  assert list.length(choices.chips) == rule.chips_most
  assert list.length(choices.menu) == 2
}

// A session chosen from the menu takes a chip while it is chosen.
pub fn a_session_chosen_from_the_menu_keeps_a_chip_test() {
  let page = many(8, 2)
  let assert [chosen, ..] = rule.filter_choices(page.plan).menu
  let id = chosen.known.session
  let #(state, _) =
    insights.update(
      page,
      insights.initial(),
      insights.FilterChosen(insights.OneSession(id)),
    )

  assert !string.contains(draw(page, insights.initial()), "filter/" <> id)
  assert string.contains(draw(page, state), "filter/" <> id)
}

// --- the strip of other sessions ------------------------------------------------

// A row with a need is never folded away, however many rows there are.
pub fn rows_with_needs_stay_outside_the_fold_test() {
  let ids = list.map(numbers(20), fn(n) { "s-" <> int.to_string(n) })
  let needy = list.take(ids, 10)
  let context =
    rule.Context(
      sessions: list.map(ids, fixture.named),
      needs: list.map(ids, fn(id) {
        case list.contains(needy, id) {
          True -> rule.Needs(..fixture.quiet(id), approvals: 1)
          False -> fixture.quiet(id)
        }
      }),
      heads: [],
      rows: [],
      failed: [],
    )
  let html =
    draw(
      insights.Page(
        plan: rule.plan(context),
        sources: insights.sources_by_key([]),
      ),
      insights.initial(),
    )
  let assert Ok(#(open, folded)) =
    string.split_once(html, "insights-others-more")

  assert count_of(open, "1 approval waiting") == 10
  assert count_of(folded, "1 approval waiting") == 0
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

// Escape is read by the card's own key handler: it collapses, and a modified
// Escape is dropped like any modified key.
pub fn escape_in_a_card_collapses_and_a_modified_one_does_not_test() {
  let card = rule.CardKey("s-gateway", "f60")

  assert decode.run(key("Escape"), insights.key_decoder(card))
    == Ok(insights.SessionCollapsed)
  assert insights.key_message(
      card,
      insights.Press("Escape", insights.Modified, insights.NotText),
    )
    == None
}

// The page has no key handler of its own: the only `keydown` handlers are the
// cards' that take marks, so one key press is one handler and one frame.
pub fn the_page_has_no_keydown_handler_outside_the_cards_test() {
  let page = sample()
  let marking =
    list.count(
      list.flat_map(page.plan.cards, fn(session) {
        case session.reading {
          rule.Cards(row) ->
            list.flat_map(rule.layout(row).blocks, fn(block) { block.cards })
          _ -> []
        }
      }),
      rule.takes_marks,
    )
  let keydowns =
    list.count(handlers(insights.view(page, insights.initial())), fn(key) {
      string.ends_with(key, "\nkeydown")
    })

  assert marking > 0
  assert keydowns == marking
}

// While a session is shown alone, one line says what needs the reader in the
// others, and only then.
pub fn an_expanded_session_says_what_waits_elsewhere_test() {
  let page = sample()
  let state = step(insights.initial(), insights.SessionExpanded("s-gateway"))
  let assert Some(words) = rule.needs_elsewhere(page.plan, "s-gateway")

  assert string.ends_with(words, " elsewhere")
  assert string.contains(draw(page, state), words)
  assert !string.contains(draw(page, insights.initial()), "insights-elsewhere")
}

// The workspace is the short path, with the whole path as its title and nowhere
// else in the page's text.
pub fn the_workspace_is_the_short_path_test() {
  let deep = session_brief.untrusted("/Users/someone/code/org/project")
  let context =
    fixture.context_of(
      j.heads_of([j.head_json("s-1", [#("new_cards", j.i(1))])]),
    )
  let page =
    insights.Page(
      plan: rule.plan(
        rule.Context(..context, sessions: [
          rule.Known(..fixture.named("s-1"), workspace: deep),
        ]),
      ),
      sources: insights.sources_by_key([]),
    )
  let html = draw(page, insights.initial())

  assert string.contains(html, "workspace …/org/project")
  assert string.contains(html, "title=\"/Users/someone/code/org/project\"")
  assert !string.contains(html, ">/Users/someone")
  assert !string.contains(html, "workspace /Users")
}
