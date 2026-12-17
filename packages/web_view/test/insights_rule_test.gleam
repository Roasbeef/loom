//// The rules of the Insights page, held to the contract: which sessions get a
//// card, in which order, why the others do not, what the title counts, how a
//// row's cards are grouped and folded, what Open now lists and whom "Mark all
//// caught up" includes. Every case is stated from the contract and the sample,
//// never from the code under test.

import core/json
import gleam/list
import gleam/option.{None, Some}
import insights_fixture as fixture
import insights_json as j
import session_view/insight/card
import web_view/insights_feed.{type Head}
import web_view/insights_rule as rule
import web_view/session_brief

fn names(cards: List(rule.Session)) -> List(String) {
  list.map(cards, fn(session) { session.known.session })
}

fn others(plan: rule.Plan) -> List(#(String, rule.Reason)) {
  list.map(plan.others, fn(other) { #(other.known.session, other.reason) })
}

fn text_of(words: session_brief.Untrusted) -> String {
  session_brief.untrusted_text(words)
}

/// Every order of a list.
fn permutations(items: List(a)) -> List(List(a)) {
  case items {
    [] -> [[]]
    _ ->
      list.flat_map(items, fn(chosen) {
        let rest = list.filter(items, fn(other) { other != chosen })
        list.map(permutations(rest), fn(tail) { [chosen, ..tail] })
      })
  }
}

// --- what the sample must give ------------------------------------------------

pub fn the_sample_orders_its_session_cards_test() {
  let plan = rule.plan(fixture.context())

  assert names(plan.cards)
    == ["s-gateway", "s-hidden", "s-index", "s-review", "s-budget", "s-parser"]
}

pub fn the_sample_gives_each_other_session_its_reason_test() {
  let plan = rule.plan(fixture.context())

  assert others(plan)
    == [
      #("s-docs", rule.NothingNew),
      #("s-play", rule.InsightsOff),
      #("s-saved", rule.NeedsNotChecked),
      #("s-unread", rule.NotReadYet),
    ]
  assert rule.reason_words(rule.NothingNew) == "Nothing new"
  assert rule.reason_words(rule.InsightsOff) == "Insights off"
  assert rule.reason_words(rule.NotReadYet) == "Not read yet"
  assert rule.reason_words(rule.NeedsNotChecked) == "Needs not checked"
}

pub fn the_sample_counts_sixteen_new_and_one_session_not_counted_test() {
  let plan = rule.plan(fixture.context())

  assert plan.title == rule.NewSinceLast(21)
  assert rule.title_words(plan.title) == "21 new since you last caught up"
  assert plan.not_counted == 1
}

pub fn the_hostile_text_is_kept_exactly_as_written_test() {
  let plan = rule.plan(fixture.context())
  let assert Ok(parser) =
    list.find(plan.cards, fn(session) { session.known.session == "s-parser" })
  let assert rule.Cards(row) = parser.reading
  let assert [hostile, ..] = row.cards

  assert text_of(hostile.text)
    == "<img src=x onerror=alert(1)> **This must be drawn as plain text**, [not a link](https://example.com)."
}

pub fn the_newer_daemons_card_is_a_note_under_other_without_sources_test() {
  let plan = rule.plan(fixture.context())
  let assert Ok(parser) =
    list.find(plan.cards, fn(session) { session.known.session == "s-parser" })
  let assert rule.Cards(row) = parser.reading
  let layout = rule.layout(row)
  let assert Ok(last) = list.last(layout.blocks)
  let assert [unknown] = last.cards

  assert last.key == rule.KeyOther
  assert last.title == "Other"
  assert unknown.kind == insights_feed.Note
  assert unknown.source == insights_feed.NoSource
}

// --- who gets a card ----------------------------------------------------------

fn plan_of(head: Head, needs: rule.Needs) -> rule.Plan {
  let context = fixture.context_of([head])
  rule.plan(fixture.with_needs(context, [needs]))
}

pub fn only_a_current_or_behind_marked_session_may_say_nothing_new_test() {
  let statuses = [
    #(insights_feed.Current, rule.NothingNew),
    #(insights_feed.Behind, rule.NothingNew),
    #(insights_feed.Off, rule.InsightsOff),
    #(insights_feed.NotRead, rule.NotReadYet),
    #(insights_feed.Working, rule.Unavailable(insights_feed.Working)),
    #(insights_feed.NoRoute, rule.Unavailable(insights_feed.NoRoute)),
    #(insights_feed.Consent, rule.Unavailable(insights_feed.Consent)),
    #(insights_feed.Budget, rule.Unavailable(insights_feed.Budget)),
    #(insights_feed.Limit, rule.Unavailable(insights_feed.Limit)),
    #(insights_feed.Failed, rule.Unavailable(insights_feed.Failed)),
    #(insights_feed.TooLarge, rule.Unavailable(insights_feed.TooLarge)),
  ]

  list.each(statuses, fn(pair) {
    let head = insights_feed.Head(..fixture.calm("s-1"), status: pair.0)
    let plan = plan_of(head, fixture.quiet("s-1"))

    assert others(plan) == [#("s-1", pair.1)]
    assert plan.cards == []
  })
}

pub fn no_other_reason_says_nothing_new_test() {
  let statuses = [
    insights_feed.Working,
    insights_feed.NoRoute,
    insights_feed.Consent,
    insights_feed.Budget,
    insights_feed.Limit,
    insights_feed.Failed,
    insights_feed.TooLarge,
  ]

  list.each(statuses, fn(status) {
    assert rule.reason_words(rule.Unavailable(status)) != "Nothing new"
    assert rule.reason_words(rule.Unavailable(status)) != ""
  })
}

pub fn a_session_whose_needs_were_not_checked_never_says_nothing_new_test() {
  let needs = rule.Needs(..fixture.quiet("s-1"), check: rule.NotChecked)
  let plan = plan_of(fixture.calm("s-1"), needs)

  assert others(plan) == [#("s-1", rule.NeedsNotChecked)]
}

pub fn open_rows_or_gaps_keep_a_session_from_saying_nothing_new_test() {
  let open = insights_feed.Head(..fixture.calm("s-1"), open_rows: Some(1))
  let gaps = insights_feed.Head(..fixture.calm("s-1"), gaps: Some(2))

  list.each([open, gaps], fn(head) {
    let plan = plan_of(head, fixture.quiet("s-1"))
    let assert [#("s-1", reason)] = others(plan)

    assert reason != rule.NothingNew
    assert rule.reason_words(reason) != "Nothing new"
  })
}

pub fn a_session_that_needs_the_reader_keeps_its_card_test() {
  let asking =
    rule.Needs(..fixture.quiet("s-1"), asks: [
      rule.Ask(
        id: "a1",
        at: 1,
        head: session_brief.untrusted("Which?"),
        options: [],
        recommended: None,
      ),
    ])
  let approving = rule.Needs(..fixture.quiet("s-1"), approvals: 1)
  let stuck = rule.Needs(..fixture.quiet("s-1"), stuck: 1)
  let off = insights_feed.Head(..fixture.calm("s-1"), status: insights_feed.Off)

  list.each([asking, approving, stuck], fn(needs) {
    let plan = plan_of(off, needs)
    let assert [session] = plan.cards

    assert plan.others == []
    assert session.class == rule.NeedsReader
    assert session.reading == rule.NoInsights(rule.InsightsOff)
  })
}

pub fn a_stopped_session_may_wait_or_new_cards_each_earn_a_card_test() {
  let stopped = rule.Needs(..fixture.quiet("s-1"), run: rule.Stopped)
  let waits =
    insights_feed.Head(..fixture.calm("s-1"), may_wait: insights_feed.WaitYes)
  let fresh = insights_feed.Head(..fixture.calm("s-1"), new_cards: Some(2))

  let assert [stopped_card] = plan_of(fixture.calm("s-1"), stopped).cards
  let assert [waiting_card] = plan_of(waits, fixture.quiet("s-1")).cards
  let assert [new_card] = plan_of(fresh, fixture.quiet("s-1")).cards

  assert stopped_card.class == rule.StoppedRun
  assert waiting_card.class == rule.MayWait
  assert new_card.class == rule.HasNew
}

pub fn a_session_with_cards_and_no_mark_keeps_its_card_test() {
  let head =
    insights_feed.Head(..fixture.calm("s-1"), mark: None, new_cards: None)
  let assert [session] = plan_of(head, fixture.quiet("s-1")).cards

  assert session.class == rule.Rest
}

pub fn a_session_with_new_cards_and_unchecked_needs_keeps_its_card_and_says_so_test() {
  let head = insights_feed.Head(..fixture.calm("s-1"), new_cards: Some(3))
  let needs = rule.Needs(..fixture.quiet("s-1"), check: rule.NotChecked)
  let assert [session] = plan_of(head, needs).cards

  assert rule.needs_words(session.needs) == Some("Needs not checked")
}

pub fn a_session_with_no_needs_row_is_not_checked_test() {
  let context = fixture.context_of([fixture.calm("s-1")])
  let plan = rule.plan(fixture.with_needs(context, []))

  assert others(plan) == [#("s-1", rule.NeedsNotChecked)]
}

pub fn a_session_with_no_head_is_not_read_yet_test() {
  let context =
    rule.Context(..fixture.context_of([]), sessions: [fixture.named("s-1")])

  assert others(rule.plan(context)) == [#("s-1", rule.NotReadYet)]
}

// --- the order ----------------------------------------------------------------

fn varied() -> List(Head) {
  let base = fixture.calm
  [
    insights_feed.Head(
      ..base("s-a"),
      new_cards: Some(1),
      newest_card_at: Some(10),
    ),
    insights_feed.Head(
      ..base("s-b"),
      new_cards: Some(1),
      newest_card_at: Some(10),
    ),
    insights_feed.Head(..base("s-c"), new_cards: Some(4), newest_card_at: None),
    insights_feed.Head(
      ..base("s-d"),
      may_wait: insights_feed.WaitYes,
      newest_card_at: Some(3),
    ),
  ]
}

pub fn the_order_is_total_and_does_not_depend_on_the_input_order_test() {
  let expected = ["s-d", "s-a", "s-b", "s-c"]

  list.each(permutations(varied()), fn(heads) {
    let plan = rule.plan(fixture.context_of(heads))

    assert names(plan.cards) == expected
  })
}

pub fn the_order_does_not_depend_on_the_order_of_the_sessions_test() {
  let context = fixture.context_of(varied())

  list.each(permutations(context.sessions), fn(sessions) {
    let plan = rule.plan(rule.Context(..context, sessions:))

    assert names(plan.cards) == ["s-d", "s-a", "s-b", "s-c"]
  })
}

pub fn each_class_comes_before_the_next_whatever_the_time_test() {
  let base = fixture.calm
  let heads = [
    insights_feed.Head(
      ..base("s-rest"),
      mark: None,
      new_cards: None,
      newest_card_at: Some(900),
    ),
    insights_feed.Head(
      ..base("s-new"),
      new_cards: Some(1),
      newest_card_at: Some(800),
    ),
    insights_feed.Head(
      ..base("s-wait"),
      may_wait: insights_feed.WaitYes,
      newest_card_at: Some(700),
    ),
    insights_feed.Head(..base("s-stop"), newest_card_at: Some(600)),
    insights_feed.Head(..base("s-need"), newest_card_at: Some(500)),
  ]
  let context = fixture.context_of(heads)
  let needs = [
    fixture.quiet("s-rest"),
    fixture.quiet("s-new"),
    fixture.quiet("s-wait"),
    rule.Needs(..fixture.quiet("s-stop"), run: rule.Stopped),
    rule.Needs(..fixture.quiet("s-need"), approvals: 1),
  ]
  let plan = rule.plan(fixture.with_needs(context, needs))

  assert names(plan.cards) == ["s-need", "s-stop", "s-wait", "s-new", "s-rest"]
}

pub fn the_other_sessions_are_in_id_order_test() {
  let heads = [
    fixture.calm("s-z"),
    fixture.calm("s-a"),
    fixture.calm("s-m"),
  ]

  list.each(permutations(heads), fn(heads) {
    let plan = rule.plan(fixture.context_of(heads))

    assert list.map(plan.others, fn(other) { other.known.session })
      == ["s-a", "s-m", "s-z"]
  })
}

pub fn a_repeated_session_is_listed_once_test() {
  let context = fixture.context_of([fixture.calm("s-1")])
  let plan =
    rule.plan(
      rule.Context(
        ..context,
        sessions: list.append(context.sessions, context.sessions),
      ),
    )

  assert list.length(plan.others) == 1
}

// --- the title and the counts -------------------------------------------------

pub fn the_title_names_one_time_when_every_mark_has_it_test() {
  let with_mark = fn(session, new) {
    insights_feed.Head(..fixture.calm(session), new_cards: Some(new))
  }
  let context = fixture.context_of([with_mark("s-1", 2), with_mark("s-2", 3)])
  let plan = rule.plan(context)

  assert plan.title == rule.NewSince(5, 900)
  assert rule.title_words(plan.title) == "5 new since Thu 00:00 UTC"
  assert plan.not_counted == 0
}

pub fn two_mark_times_make_the_general_title_test() {
  let late =
    insights_feed.Head(
      ..fixture.calm("s-2"),
      mark: Some(insights_feed.Mark(10, 1, 901)),
      new_cards: Some(1),
    )
  let plan = rule.plan(fixture.context_of([fixture.calm("s-1"), late]))

  assert plan.title == rule.NewSinceLast(1)
}

pub fn a_covered_session_without_a_mark_makes_the_general_title_and_is_not_counted_test() {
  let bare =
    insights_feed.Head(..fixture.calm("s-2"), mark: None, new_cards: None)
  let plan = rule.plan(fixture.context_of([fixture.calm("s-1"), bare]))

  assert plan.title == rule.NewSinceLast(0)
  assert plan.not_counted == 1
}

pub fn a_session_insights_do_not_cover_does_not_spoil_the_title_test() {
  let off =
    insights_feed.Head(
      ..fixture.calm("s-2"),
      status: insights_feed.Off,
      mark: None,
      new_cards: None,
    )
  let plan = rule.plan(fixture.context_of([fixture.calm("s-1"), off]))

  assert plan.title == rule.NewSince(0, 900)
  assert plan.not_counted == 0
}

pub fn no_mark_anywhere_is_not_caught_up_yet_test() {
  let bare = fn(session) {
    insights_feed.Head(..fixture.calm(session), mark: None, new_cards: None)
  }
  let plan = rule.plan(fixture.context_of([bare("s-1"), bare("s-2")]))

  assert plan.title == rule.NotCaughtUp
  assert rule.title_words(plan.title) == "Not marked by you yet"
}

pub fn nothing_new_is_counted_without_a_mark_test() {
  let inconsistent =
    insights_feed.Head(..fixture.calm("s-1"), mark: None, new_cards: Some(7))
  let plan = rule.plan(fixture.context_of([inconsistent]))
  let assert [session] = plan.cards

  assert plan.title == rule.NotCaughtUp
  assert rule.new_words(inconsistent) == "Not marked by you yet"
  assert session.class != rule.HasNew
}

pub fn a_head_with_a_mark_says_its_count_test() {
  let head = insights_feed.Head(..fixture.calm("s-1"), new_cards: Some(8))

  assert rule.new_words(head) == "8 new"
  assert rule.new_words(insights_feed.Head(..head, new_cards: Some(0)))
    == "0 new"
}

pub fn a_time_is_written_in_utc_with_its_weekday_test() {
  assert rule.utc_words(1_795_456_800_000) == "Mon 18:00 UTC"
  assert rule.utc_words(0) == "Thu 00:00 UTC"
  assert rule.utc_words(1_795_530_000_000) == "Tue 14:20 UTC"
}

// --- the head line ------------------------------------------------------------

fn newer(newer: insights_feed.Newer, count: Int) -> Head {
  insights_feed.Head(..fixture.calm("s-1"), newer:, newer_records: count)
}

pub fn exact_counts_say_not_covered_test() {
  assert rule.newer_words(newer(insights_feed.Exact, 14))
    == Some("14 newer records not covered")
  assert rule.newer_words(newer(insights_feed.Exact, 1))
    == Some("1 newer record not covered")
  assert rule.newer_words(newer(insights_feed.Exact, 0))
    == Some("Covers everything")
}

pub fn at_least_counts_say_at_least_test() {
  assert rule.newer_words(newer(insights_feed.AtLeast, 14))
    == Some("at least 14 newer records")
  assert rule.newer_words(newer(insights_feed.AtLeast, 1))
    == Some("at least 1 newer record")
  assert rule.newer_words(newer(insights_feed.AtLeast, 0)) == None
}

pub fn the_value_that_was_sent_is_followed_for_a_stopped_status_test() {
  // The note and 135 may disagree about which value goes with a stopped
  // status, so the line follows the one that arrived.
  let stopped =
    insights_feed.Head(
      ..newer(insights_feed.AtLeast, 3),
      status: insights_feed.Failed,
    )

  assert rule.newer_words(stopped) == Some("at least 3 newer records")
}

pub fn the_covers_line_names_the_time_when_there_is_one_test() {
  assert rule.covers_words(fixture.calm("s-1"))
    == Some("Covers up to Thu 00:00 UTC")
  assert rule.covers_words(
      insights_feed.Head(..fixture.calm("s-1"), covers_to: None),
    )
    == None
}

pub fn the_stopped_words_name_no_cause_and_no_time_test() {
  assert rule.stopped_words == "The last run failed"
}

// --- groups and folds ---------------------------------------------------------

fn row_of(session: String) -> insights_feed.Row {
  let assert Ok(row) =
    list.find(fixture.context().rows, fn(row) { row.session == session })
  row
}

fn titles(layout: rule.Layout) -> List(String) {
  list.map(layout.blocks, fn(block) { block.title })
}

pub fn groups_come_in_the_contract_order_and_empty_ones_are_left_out_test() {
  let layout = rule.layout(row_of("s-gateway"))

  assert titles(layout)
    == [
      "Where it stands",
      "Results and caveats",
      "The agent's choices",
      "Corrections and changes",
      "From your messages",
    ]
}

pub fn the_daemons_card_order_is_kept_inside_a_group_test() {
  let layout = rule.layout(row_of("s-gateway"))
  let assert Ok(results) =
    list.find(layout.blocks, fn(block) { block.key == rule.KeyResults })

  assert list.map(results.cards, fn(card) { card.id })
    == ["b1795529160000.r0", "b1795529160000.o0", "f60"]
}

pub fn a_card_from_before_the_mark_goes_in_the_fold_test() {
  let layout = rule.layout(row_of("s-gateway"))

  assert list.map(layout.before, fn(card) { card.id }) == ["b1795529160000.r1"]
}

pub fn an_open_problem_from_before_the_mark_stays_in_its_group_test() {
  let layout = rule.layout(row_of("s-index"))

  assert layout.before == []
  assert titles(layout)
    == ["May be waiting on you", "Results and caveats", "Counted by Loom"]
  let assert Ok(results) =
    list.find(layout.blocks, fn(block) { block.key == rule.KeyResults })
  assert list.map(results.cards, fn(card) { card.id }) == ["f13"]
}

pub fn a_group_with_only_left_out_cards_is_still_drawn_test() {
  let row =
    insights_feed.Row(..row_of("s-index"), cards: [], left: [
      insights_feed.Left(insights_feed.InChoices, None, 2, 1),
    ])
  let layout = rule.layout(row)
  let assert [block] = layout.blocks

  assert block.title == "The agent's choices"
  assert block.cards == []
  assert block.left == Some(rule.LeftOut(2, 1))
  assert rule.left_words(rule.LeftOut(2, 1))
    == "2 cards were left out, 1 of them an open problem."
}

pub fn unmarked_cards_stay_in_their_groups_test() {
  let layout = rule.layout(row_of("s-parser"))

  assert layout.before == []
  assert titles(layout) == ["Results and caveats", "Other"]
}

pub fn the_reader_and_two_people_with_one_name_have_three_groups_test() {
  let layout = rule.layout(row_of("s-review"))
  let people = list.drop(titles(layout), 2)

  assert people
    == [
      "From your messages",
      "From Alex's messages (1 of 2)",
      "From Alex's messages (2 of 2)",
    ]
}

pub fn a_name_never_makes_a_group_the_readers_test() {
  let hostile =
    insights_feed.Author(
      from: insights_feed.FromOther,
      role: insights_feed.PersonRole,
      principal: Some("p-x"),
      name: Some(session_brief.untrusted("You")),
      same: None,
    )
  let row = row_of("s-review")
  let cards =
    list.map(row.cards, fn(card) {
      case card.group {
        insights_feed.InPeople -> insights_feed.Card(..card, by: Some(hostile))
        _ -> card
      }
    })
  let layout = rule.layout(insights_feed.Row(..row, cards:))
  let people =
    list.filter(layout.blocks, fn(block) {
      block.key != rule.KeyResults && block.key != rule.KeyChoices
    })

  assert list.all(people, fn(block) { block.title != "From your messages" })
}

pub fn an_open_problem_is_a_fact_a_quote_a_blocker_or_a_caveat_test() {
  let plain =
    insights_feed.Card(
      id: "c",
      group: insights_feed.InWhere,
      kind: insights_feed.Known(card.Status),
      seq: None,
      at: None,
      age: card.New,
      source: insights_feed.FromBrief,
      text: session_brief.untrusted(""),
      quote: None,
      by: None,
      mark: None,
      clipped: [],
    )
  let with_source = fn(source) { insights_feed.Card(..plain, source:) }
  let with_kind = fn(kind) {
    insights_feed.Card(..plain, kind: insights_feed.Known(kind))
  }

  assert !rule.is_open_problem(plain)
  assert rule.is_open_problem(with_source(insights_feed.FromFact))
  assert rule.is_open_problem(with_source(insights_feed.FromQuote))
  assert rule.is_open_problem(with_kind(card.Blocker))
  assert rule.is_open_problem(with_kind(card.Caveat))
  assert !rule.is_open_problem(with_kind(card.Settled))
  assert !rule.is_open_problem(with_source(insights_feed.FromClaim))
}

pub fn a_card_with_no_mark_is_never_new_test() {
  let marked = row_of("s-gateway")
  let unmarked = row_of("s-parser")

  assert rule.shows_new(marked, card_age(marked)) == True
  assert rule.shows_new(unmarked, card.New) == False
}

fn card_age(row: insights_feed.Row) -> card.Age {
  let assert [first, ..] = row.cards
  first.age
}

// --- Open now -----------------------------------------------------------------

pub fn open_now_lists_loom_records_waiting_and_problems_test() {
  let strip = rule.strip(rule.plan(fixture.context()))

  assert list.map(strip.records, fn(line) { line.session })
    == ["s-gateway", "s-hidden", "s-index"]
  assert list.map(strip.waiting, fn(line) { line.key })
    == [rule.CardKey("s-index", "f12")]
  assert strip.left_out == 1
}

pub fn the_problem_lines_are_newest_first_test() {
  let strip = rule.strip(rule.plan(fixture.context()))

  assert list.map(strip.problems, fn(line) { line.key })
    == [
      rule.CardKey("s-gateway", "b1795529160000.o0"),
      rule.CardKey("s-review", "b1795529160000.o0"),
      rule.CardKey("s-gateway", "f60"),
      rule.CardKey("s-parser", "f5"),
      rule.CardKey("s-index", "f13"),
    ]
}

pub fn the_open_now_count_is_every_line_test() {
  let strip = rule.strip(rule.plan(fixture.context()))

  assert rule.strip_count(strip) == 9
}

pub fn a_waiting_line_says_the_quote_and_never_the_model_text_test() {
  let context = fixture.context()
  let assert [gateway, index, ..] = context.rows
  let fed =
    insights_feed.Row(
      ..index,
      cards: list.map(index.cards, fn(card) {
        case card.id {
          "f12" ->
            insights_feed.Card(
              ..card,
              text: session_brief.untrusted("Model words that must not show."),
            )
          _ -> card
        }
      }),
    )
  let plan = rule.plan(rule.Context(..context, rows: [gateway, fed]))
  let strip = rule.strip(plan)
  let assert [line] = strip.waiting

  assert text_of(line.words)
    == "blocked pending the owner's approval for the write grant"
}

pub fn a_line_is_cut_to_the_shared_length_test() {
  let long =
    list.repeat("word", 80)
    |> list.fold("", fn(all, word) { all <> word <> " " })
  let context = fixture.context()
  let assert [gateway, ..rest] = context.rows
  let long_cards =
    list.map(gateway.cards, fn(card) {
      case card.id {
        "f60" -> insights_feed.Card(..card, text: session_brief.untrusted(long))
        _ -> card
      }
    })
  let plan =
    rule.plan(
      rule.Context(..context, rows: [
        insights_feed.Row(..gateway, cards: long_cards),
        ..rest
      ]),
    )
  let strip = rule.strip(plan)
  let assert Ok(line) =
    list.find(strip.problems, fn(line) {
      line.key == rule.CardKey("s-gateway", "f60")
    })

  assert text_of(line.words) != long
}

// --- Mark all caught up -------------------------------------------------------

pub fn the_confirmation_includes_every_complete_row_with_a_mark_to_test() {
  let confirmation = rule.confirmation(rule.plan(fixture.context()))

  assert list.map(confirmation.marks, fn(marking) { marking.session })
    == ["s-gateway", "s-index", "s-review", "s-budget", "s-parser"]
  let assert [gateway, ..] = confirmation.marks
  assert gateway.mark_to == insights_feed.Mark(7312, 5, 1_795_529_160_000)
  assert gateway.view == "1.1.5.sample"
}

pub fn the_confirmation_lists_each_skipped_session_with_its_reason_test() {
  let confirmation = rule.confirmation(rule.plan(fixture.context()))

  assert list.map(confirmation.skipped, fn(skipped) {
      #(skipped.session, skipped.reason)
    })
    == [
      #("s-hidden", "Insights off"),
      #("s-docs", "Nothing new"),
      #("s-play", "Insights off"),
      #("s-saved", "Needs not checked"),
      #("s-unread", "Not read yet"),
    ]
}

pub fn a_row_that_lost_a_card_cannot_be_marked_test() {
  let context = fixture.context()
  let rows =
    list.map(context.rows, fn(row) {
      case row.session {
        "s-gateway" ->
          insights_feed.Row(..row, completeness: insights_feed.Incomplete)
        _ -> row
      }
    })
  let confirmation =
    rule.confirmation(rule.plan(rule.Context(..context, rows:)))

  assert !list.any(confirmation.marks, fn(marking) {
    marking.session == "s-gateway"
  })
  assert list.contains(
    list.map(confirmation.skipped, fn(skipped) {
      #(skipped.session, skipped.reason)
    }),
    #("s-gateway", "Some cards could not be read"),
  )
  assert list.map(confirmation.marks, fn(marking) { marking.session })
    == ["s-index", "s-review", "s-budget", "s-parser"]
}

pub fn a_row_with_no_mark_to_cannot_be_marked_test() {
  let context = fixture.context()
  let rows =
    list.map(context.rows, fn(row) {
      case row.session {
        "s-parser" -> insights_feed.Row(..row, mark_to: None)
        _ -> row
      }
    })
  let confirmation =
    rule.confirmation(rule.plan(rule.Context(..context, rows:)))

  assert !list.any(confirmation.marks, fn(marking) {
    marking.session == "s-parser"
  })
}

pub fn a_failed_read_is_skipped_with_its_reason_test() {
  let context = fixture.context()
  let confirmation =
    rule.confirmation(rule.plan(
      rule.Context(
        ..context,
        rows: list.filter(context.rows, fn(row) { row.session != "s-review" }),
        failed: ["s-review"],
      ),
    ))
  let reasons =
    list.map(confirmation.skipped, fn(skipped) {
      #(skipped.session, skipped.reason)
    })

  assert list.contains(reasons, #("s-review", "The cards could not be read"))
}

pub fn a_session_whose_cards_are_not_loaded_yet_is_loading_test() {
  let context = fixture.context()
  let plan =
    rule.plan(
      rule.Context(
        ..context,
        rows: list.filter(context.rows, fn(row) { row.session != "s-review" }),
      ),
    )
  let assert Ok(review) =
    list.find(plan.cards, fn(session) { session.known.session == "s-review" })

  assert review.reading == rule.Loading
  assert plan.unloaded == 1
}

// --- versions 4 and 5 ------------------------------------------------------

fn words_of(session: rule.Session) -> List(String) {
  list.map(session.notes, rule.reason_words)
}

pub fn a_repeated_head_with_no_row_has_its_own_card_and_cards_test() {
  let heads = [j.head_json("s-1", []), j.head_json("s-1", [])]
  let plan = rule.plan(j.one_session(heads, []))
  let assert [session] = plan.cards

  assert plan.others == []
  assert session.facts.cards == rule.HasCards
  assert rule.count_words(session.facts) == "New count not known"
  assert words_of(session)
    == ["Some cards could not be read", "Its cards are not loaded"]

  // It has a mark, so it is never in the line of sessions with no mark.
  assert plan.not_counted == 0
  assert rule.confirmation(plan).marks == []
}

pub fn a_repeated_head_that_is_not_read_still_has_its_own_card_test() {
  let not_read = j.head_json("s-1", [#("status", j.s("not_read"))])
  let plan = rule.plan(j.one_session([not_read, not_read], []))
  let assert [session] = plan.cards
  let words = words_of(session)

  assert list.contains(words, "Not read yet")
  assert list.contains(words, "Some cards could not be read")
  assert plan.others == []
}

pub fn a_repeated_heads_place_in_the_order_uses_the_first_heads_values_test() {
  let waits = j.head_json("s-1", [#("may_wait", j.s("yes"))])
  let plan = rule.plan(j.one_session([waits, j.head_json("s-1", [])], []))
  let assert [session] = plan.cards

  assert session.class == rule.MayWait
}

pub fn others_with_a_row_count_the_larger_open_number_test() {
  let open = fn(id) {
    j.card_json(id, [
      #("group", j.s("results")),
      #("kind", j.s("caveat")),
      #("source", j.s("fact")),
    ])
  }
  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [])], [
        j.row_json("s-1", "current", [open("a"), open("b")], []),
      ]),
    )

  assert others(plan) == [#("s-1", rule.OpenProblems(2))]
  assert rule.reason_words(rule.OpenProblems(2))
    == "No new cards, 2 open problems"
  assert rule.strip(plan).left_out == 2
}

pub fn a_row_that_may_have_left_out_a_new_card_is_never_nothing_new_test() {
  let left =
    j.o([
      #("group", j.s("where")),
      #("by", json.Null),
      #("cards", j.i(4)),
      #("open", j.i(0)),
    ])
  let row =
    j.row_json("s-1", "current", [j.card_json("c1", [])], [
      #("mark_to", json.Null),
      #("left", j.a([left])),
    ])
  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [#("new_cards", j.i(0))])], [row]),
    )
  let assert [session] = plan.cards

  assert plan.others == []
  assert session.class == rule.HasNew
  assert rule.count_words(session.facts) == "New count not known"
  assert plan.count_unknown == 1
}

pub fn a_row_that_kept_no_cards_and_left_some_out_has_cards_test() {
  let left =
    j.o([
      #("group", j.s("where")),
      #("by", json.Null),
      #("cards", j.i(2)),
      #("open", j.i(0)),
    ])
  let row = j.row_json("s-1", "current", [], [#("left", j.a([left]))])
  let plan = rule.plan(j.one_session([j.head_json("s-1", [])], [row]))
  let assert [other] = plan.others

  assert other.facts.cards == rule.HasCards
}

pub fn every_waiting_card_is_an_open_problem_and_stays_out_of_the_fold_test() {
  let cards = [
    j.card_json("w1", [#("group", j.s("waiting"))]),
    j.card_json("w2", [#("kind", j.s("waiting"))]),
    j.card_json("w3", [#("source", j.s("quote")), #("quote", j.s("q3"))]),
  ]
  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [])], [
        j.row_json("s-1", "current", cards, []),
      ]),
    )
  let assert [session] = plan.cards
  let assert rule.Cards(row) = session.reading
  let strip = rule.strip(plan)

  assert list.all(row.cards, rule.is_open_problem)
  assert rule.layout(row).before == []
  assert list.map(strip.waiting, fn(line) { line.key.card })
    == ["w1", "w2", "w3"]
  assert strip.problems == []
  assert rule.open_problems(session.facts) == 3

  // A waiting line with no quote says its kind's words.
  let assert [first, second, third] = strip.waiting

  assert text_of(first.words) == "Status"
  assert text_of(second.words) == "May be waiting"
  assert text_of(third.words) == "q3"
}

pub fn a_card_that_is_a_gap_and_waiting_is_not_a_line_or_an_open_problem_test() {
  let gap =
    j.card_json("g1", [
      #("kind", j.s("gap")),
      #("source", j.s("gap")),
      #("group", j.s("waiting")),
    ])
  let plan =
    rule.plan(
      j.needing(
        j.one_session([j.head_json("s-1", [])], [
          j.row_json("s-1", "current", [gap], []),
        ]),
      ),
    )
  let assert [session] = plan.cards
  let assert rule.Cards(row) = session.reading
  let assert [read] = row.cards
  let strip = rule.strip(plan)

  assert rule.is_gap(read)
  assert rule.is_waiting(read)
  assert !rule.is_open_problem(read)
  assert strip.waiting == []
  assert strip.problems == []
  assert rule.open_problems(session.facts) == 0
}

pub fn a_session_that_is_not_read_adds_nothing_to_the_title_test() {
  let read = insights_feed.Head(..fixture.calm("s-1"), new_cards: Some(2))
  let unread =
    insights_feed.Head(
      ..fixture.calm("s-2"),
      status: insights_feed.NotRead,
      new_cards: Some(5),
    )
  let plan = rule.plan(fixture.context_of([read, unread]))

  assert plan.title == rule.NewSince(2, 900)
}

pub fn an_own_card_with_no_row_and_no_cards_has_nothing_to_mark_yet_test() {
  let head = insights_feed.Head(..fixture.calm("s-1"), newest_card_at: None)
  let needs = rule.Needs(..fixture.quiet("s-1"), approvals: 1)
  let confirmation = rule.confirmation(plan_of(head, needs))

  assert list.map(confirmation.skipped, fn(skipped) {
      #(skipped.session, skipped.reason)
    })
    == [#("s-1", "Nothing to mark yet")]
}

pub fn the_words_for_nothing_to_mark_list_each_reason_once_in_order_test() {
  let off = insights_feed.Head(..fixture.calm("s-2"), status: insights_feed.Off)
  let plan =
    rule.plan(
      fixture.context_of([fixture.calm("s-1"), off, fixture.calm("s-3")]),
    )

  assert rule.cannot_mark_words(plan)
    == "No session can be marked caught up. Nothing new. Insights off."
  assert rule.cannot_mark_words(rule.plan(fixture.context_of([])))
    == "No sessions are listed, so none can be marked caught up."
}
