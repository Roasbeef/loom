//// The Insights page, drawn from the sample and held to the contract: every
//// state, text drawn only as text, one open card at a time, Open now off by
//// default with a count that does not move, a confirmation that sends exactly
//// what it was given, and no option of an ask that can be pressed.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import insights_json as j
import lustre/element
import qcheck
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/view/insights_view as insights

fn page_of(context: rule.Context) -> insights.Page {
  insights.Page(
    plan: rule.plan(context),
    sources: insights.sources_by_key(fixture.sources()),
  )
}

fn sample() -> insights.Page {
  page_of(fixture.context())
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

const gateway_f60 = rule.CardKey("s-gateway", "f60")

const index_waiting = rule.CardKey("s-index", "f12")

// --- the page ---------------------------------------------------------------

pub fn the_page_says_its_title_and_how_many_sessions_were_not_counted_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "21 new since you last caught up")
  assert string.contains(html, "1 session was not counted")
}

pub fn the_product_view_never_says_it_is_a_preview_test() {
  let html = draw(sample(), insights.initial())

  assert !string.contains(html, "Preview")
  assert !string.contains(html, "made-up")
}

pub fn it_never_offers_to_open_the_transcript_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))

  assert !string.contains(draw(sample(), open), "Open in transcript")
}

pub fn each_session_card_has_its_head_line_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "gateway-retries")
  assert string.contains(html, "loom")
  assert string.contains(html, "Covers up to Tue 14:06 UTC")
  assert string.contains(html, "at least 14 newer records")
  assert string.contains(html, "3 newer records not covered")
  assert string.contains(html, "8 new")
}

pub fn a_session_with_no_mark_says_so_and_never_zero_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "Not marked by you yet")

  // The words are quiet text, not the count's pill, which read as a button.
  assert string.contains(html, "<span class=\"insights-unmarked\">Not marked")
  assert !string.contains(html, "insights-new-count\">Not marked")
  assert !string.contains(html, "null new")
  assert !string.contains(html, "0 new since")
}

pub fn a_rewound_session_says_why_it_is_not_caught_up_test() {
  let context = fixture.context()
  let rows =
    list.map(context.rows, fn(row) {
      insights_feed.Row(..row, mark: None, reset: Some(insights_feed.Rewound))
    })
  let html = draw(page_of(rule.Context(..context, rows:)), insights.initial())

  assert string.contains(html, "Not caught up yet: this session was rewound")
  assert !string.contains(draw(sample(), insights.initial()), "was rewound")
}

pub fn a_stopped_session_says_only_that_the_last_run_failed_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "The last run failed")
  assert string.contains(html, "Open the session")
}

pub fn the_other_sessions_are_one_row_with_their_reasons_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "docs-pass")
  assert string.contains(html, "Nothing new")
  assert string.contains(html, "Insights off")
  assert string.contains(html, "Not read yet")
  assert string.contains(html, "Needs not checked")
}

pub fn a_session_whose_needs_were_not_checked_says_so_on_its_card_test() {
  let html = draw(sample(), insights.initial())

  assert count_of(html, "Needs not checked") >= 2
}

pub fn a_session_that_needs_the_reader_but_has_no_insights_keeps_its_card_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "wallet-wallet-notes") == False
  assert string.contains(html, "wallet-notes")
}

pub fn the_empty_page_says_there_are_no_sessions_test() {
  let html = draw(page_of(fixture.context_of([])), insights.initial())

  assert string.contains(html, "There are no sessions to show.")
}

pub fn a_session_whose_cards_are_loading_says_so_test() {
  let context = fixture.context()
  let rows = list.filter(context.rows, fn(row) { row.session != "s-review" })
  let html = draw(page_of(rule.Context(..context, rows:)), insights.initial())

  assert string.contains(html, "The cards are loading")
  assert string.contains(html, "1 session is still loading")
}

pub fn a_session_whose_read_failed_says_so_test() {
  let context = fixture.context()
  let rows = list.filter(context.rows, fn(row) { row.session != "s-review" })
  let html =
    draw(
      page_of(rule.Context(..context, rows:, failed: ["s-review"])),
      insights.initial(),
    )

  assert string.contains(html, "The cards could not be read")
}

// --- groups, quotes and folds -------------------------------------------------

pub fn groups_are_titled_and_two_people_of_one_name_are_numbered_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "Results and caveats")
  assert string.contains(html, "May be waiting on you")
  assert string.contains(html, "From your messages")
  assert string.contains(html, "(1 of 2)")
  assert string.contains(html, "(2 of 2)")
}

pub fn a_group_with_cards_left_out_says_how_many_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(
    html,
    "3 cards were left out, 1 of them an open problem.",
  )
}

pub fn the_fold_for_cards_from_before_the_mark_is_closed_until_pressed_test() {
  let closed = draw(sample(), insights.initial())
  let open =
    draw(sample(), step(insights.initial(), insights.FoldToggled("s-gateway")))

  assert string.contains(closed, "Before you last caught up")
  assert !string.contains(closed, "reproduced with a scripted 429 reply")
  assert string.contains(open, "reproduced with a scripted 429 reply")
}

pub fn a_waiting_card_draws_its_quote_and_never_the_model_text_test() {
  let context = fixture.context()
  let rows =
    list.map(context.rows, fn(row) {
      insights_feed.Row(
        ..row,
        cards: list.map(row.cards, fn(card) {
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
    })
  let html = draw(page_of(rule.Context(..context, rows:)), insights.initial())

  assert string.contains(
    html,
    "blocked pending the owner&#39;s approval for the write grant",
  )
  assert !string.contains(html, "Model words that must not show.")
}

pub fn a_quote_says_who_wrote_it_and_only_the_reader_is_you_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "You")
  assert string.contains(html, "The agent")
}

pub fn a_name_of_another_person_is_never_drawn_as_you_test() {
  let context = fixture.context()
  let hostile =
    insights_feed.Author(
      from: insights_feed.FromOther,
      role: insights_feed.PersonRole,
      principal: Some("p-x"),
      name: Some(session_brief.untrusted("You")),
      same: None,
    )
  let rows =
    list.map(context.rows, fn(row) {
      insights_feed.Row(
        ..row,
        cards: list.map(row.cards, fn(card) {
          case card.id {
            "f12" -> insights_feed.Card(..card, by: Some(hostile))
            _ -> card
          }
        }),
      )
    })
  let html = draw(page_of(rule.Context(..context, rows:)), insights.initial())

  assert string.contains(html, "You (another person)")
}

pub fn an_answer_keeps_its_leading_spaces_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "\n   Yes")
}

pub fn a_clipped_text_says_it_was_clipped_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "The text was cut short.")
  assert !string.contains(html, "The quote was cut short.")
}

pub fn a_row_that_lost_a_card_says_so_test() {
  let context = fixture.context()
  let rows =
    list.map(context.rows, fn(row) {
      insights_feed.Row(..row, completeness: insights_feed.Incomplete)
    })
  let html = draw(page_of(rule.Context(..context, rows:)), insights.initial())

  assert string.contains(html, "Some cards could not be read")
}

pub fn a_card_with_no_mark_on_its_row_is_never_marked_new_test() {
  let context = fixture.context()
  let html = draw(page_of(context), insights.initial())
  let parser_only =
    draw(
      page_of(
        rule.Context(
          ..context,
          sessions: list.filter(context.sessions, fn(known) {
            known.session == "s-parser"
          }),
        ),
      ),
      insights.initial(),
    )

  assert string.contains(html, "New")
  assert !string.contains(parser_only, ">New<")
}

// --- hostile text ------------------------------------------------------------

pub fn hostile_text_is_drawn_escaped_and_exactly_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(
    html,
    "&lt;img src=x onerror=alert(1)&gt; **This must be drawn as plain text**, [not a link](https://example.com).",
  )
  assert !string.contains(html, "<img")
  assert !string.contains(html, "<a href")
}

pub fn no_text_a_session_wrote_is_ever_markup_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(100)
    |> qcheck.with_seed(qcheck.seed(20_261_201))

  qcheck.run(config, qcheck.string(), fn(words) {
    let hostile = words <> "<script>alert(1)</script>"
    let context = fixture.context()
    let rows =
      list.map(context.rows, fn(row) {
        insights_feed.Row(
          ..row,
          cards: list.map(row.cards, fn(card) {
            insights_feed.Card(
              ..card,
              text: session_brief.untrusted(hostile),
              quote: Some(session_brief.untrusted(hostile)),
            )
          }),
        )
      })
    let open =
      insights.State(..insights.initial(), open_card: Some(gateway_f60))
    let html = draw(page_of(rule.Context(..context, rows:)), open)

    assert !string.contains(html, "<script")
  })
}

pub fn a_session_name_is_only_ever_a_text_node_test() {
  let context = fixture.context()
  let sessions =
    list.map(context.sessions, fn(known) {
      rule.Known(
        ..known,
        name: session_brief.untrusted("<b onclick=x>name</b>"),
      )
    })
  let html =
    draw(page_of(rule.Context(..context, sessions:)), insights.initial())

  assert !string.contains(html, "<b onclick")
  assert string.contains(html, "&lt;b onclick=x&gt;name&lt;/b&gt;")
}

// --- one open card ----------------------------------------------------------

pub fn opening_a_card_shows_its_sources_and_the_three_marks_test() {
  let open = step(insights.initial(), insights.CardToggled(gateway_f60))
  let html = draw(sample(), open)

  assert string.contains(
    html,
    "the scripted provider returns 429 twice, then succeeds",
  )
  assert string.contains(html, "Useful")
  assert string.contains(html, "Noise")
  assert string.contains(html, "Wrong")
}

pub fn a_card_with_no_sources_loaded_says_so_test() {
  let key = rule.CardKey("s-gateway", "b1795529160000.w0")
  let html = draw(sample(), step(insights.initial(), insights.CardToggled(key)))

  assert string.contains(html, "No sources are loaded")
}

pub fn a_card_from_a_newer_daemon_has_no_sources_to_open_test() {
  let key = rule.CardKey("s-parser", "x9")
  let html = draw(sample(), step(insights.initial(), insights.CardToggled(key)))

  assert !string.contains(html, "No sources are loaded")
}

// A gap and a count take no mark, open or closed. The marks are drawn on every
// card that takes them, so opening a gap or a count adds no mark to the page,
// and the page still draws marks, so the count is not of nothing.
pub fn a_gap_or_a_count_has_no_marks_test() {
  let gap = rule.CardKey("s-index", "g2050")
  let count = rule.CardKey("s-index", "h:failed")
  let closed = draw(sample(), insights.initial())
  let useful = count_of(closed, ">Useful<")

  assert useful > 0
  list.each([gap, count], fn(key) {
    let html =
      draw(sample(), step(insights.initial(), insights.CardToggled(key)))

    // The card did open, so the page changed and the count is of an open card.
    assert html != closed
    assert count_of(html, ">Useful<") == useful
  })
}

pub fn only_one_card_is_open_at_a_time_test() {
  let first = step(insights.initial(), insights.CardToggled(gateway_f60))
  let second = step(first, insights.CardToggled(index_waiting))

  assert first.open_card == Some(gateway_f60)
  assert second.open_card == Some(index_waiting)
  assert count_of(draw(sample(), second), "aria-expanded=\"true\"") == 1
  assert step(second, insights.CardToggled(index_waiting)).open_card == None
}

pub fn a_closed_card_shows_a_mark_only_when_one_is_set_test() {
  let before = draw(sample(), insights.initial())
  let marked =
    step(
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Wrong),
    )
  let after = draw(sample(), marked)

  assert count_of(before, "Marked: ") == 1
  assert string.contains(before, "Marked: Useful")
  assert count_of(after, "Marked: ") == 2
  assert string.contains(after, "Marked: Wrong")
}

pub fn marking_changes_the_pages_state_and_sends_one_event_test() {
  let #(state, event) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )

  assert event
    == Some(
      insights.CardMarkChanged(insights.MarkChange(
        session: "s-gateway",
        card: "f60",
        view: "1.1.5.sample",
        mark: Some(insights_feed.Noise),
      )),
    )
  assert insights.mark_of(state, gateway_f60, None) == Some(insights_feed.Noise)
  assert state.marks
    == dict.from_list([#(gateway_f60, Some(insights_feed.Noise))])
  assert state.open_card == None
  assert state.confirm == insights.NotAsking
}

/// The sample, as the daemon would send it after it stored `mark` on f60.
fn page_with_f60_mark(mark: String) -> insights.Page {
  let rows =
    j.gateway_changed(fn(fields) {
      let assert Ok(cards) = list.key_find(fields, "cards")
      let changed =
        list.map(fixture.items(cards), fn(card) {
          case fixture.text(card, "id") {
            "f60" -> j.o(j.with(j.fields_of(card), [#("my_mark", j.s(mark))]))
            _ -> card
          }
        })

      j.with(fields, [#("cards", j.a(changed))])
    })

  page_of(j.sample_with_rows(rows))
}

fn gateway_change(
  mark: option.Option(insights_feed.LineMark),
) -> insights.Event {
  insights.CardMarkChanged(insights.MarkChange(
    session: "s-gateway",
    card: "f60",
    view: "1.1.5.sample",
    mark:,
  ))
}

pub fn pressing_the_same_mark_again_clears_it_test() {
  let noise = insights.CardMarked(gateway_f60, insights_feed.Noise)
  let #(once, first) = insights.update(sample(), insights.initial(), noise)

  // The press draws the mark at once and sends the one event.
  assert insights.mark_of(once, gateway_f60, None) == Some(insights_feed.Noise)
  assert first == Some(gateway_change(Some(insights_feed.Noise)))

  // A second press before the answer changes nothing and sends nothing.
  let #(again, second) = insights.update(sample(), once, noise)

  assert again == once
  assert second == None

  // The host puts the saved mark into the data, and then answers "saved".
  let saved = page_with_f60_mark("noise")
  let #(answered, none) =
    insights.update(
      saved,
      once,
      insights.SaveAnswered(gateway_f60, insights.Saved),
    )

  assert none == None
  assert answered.marks == dict.new()
  assert insights.mark_of(answered, gateway_f60, Some(insights_feed.Noise))
    == Some(insights_feed.Noise)
  assert insights.controls_work(answered, gateway_f60)

  // Now the same mark is the held one, so pressing it clears it.
  let #(cleared, third) = insights.update(saved, answered, noise)

  assert insights.mark_of(cleared, gateway_f60, Some(insights_feed.Noise))
    == None
  assert third == Some(gateway_change(None))
}

pub fn a_saved_answer_removes_the_pending_mark_and_the_datas_is_drawn_test() {
  let wrong = insights.CardMarked(gateway_f60, insights_feed.Wrong)
  let #(saving, _) = insights.update(sample(), insights.initial(), wrong)
  let #(answered, _) =
    insights.update(
      sample(),
      saving,
      insights.SaveAnswered(gateway_f60, insights.Saved),
    )

  assert saving.marks
    == dict.from_list([#(gateway_f60, Some(insights_feed.Wrong))])
  assert answered == insights.initial()
  assert !string.contains(draw(sample(), answered), "Marked: Wrong")
}

pub fn a_failed_answer_says_so_until_the_next_press_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let noise = insights.CardMarked(gateway_f60, insights_feed.Noise)
  let #(saving, _) = insights.update(sample(), open, noise)
  let #(failed, none) =
    insights.update(
      sample(),
      saving,
      insights.SaveAnswered(gateway_f60, insights.Failed),
    )

  assert none == None
  assert failed.marks == dict.new()
  assert insights.controls_work(failed, gateway_f60)
  assert count_of(draw(sample(), failed), "The mark was not saved.") == 1
  assert !string.contains(draw(sample(), failed), "Marked: Noise")

  // The next press clears the words and sends one event.
  let #(next, event) = insights.update(sample(), failed, noise)

  assert event == Some(gateway_change(Some(insights_feed.Noise)))
  assert !string.contains(draw(sample(), next), "The mark was not saved.")
}

pub fn while_a_mark_is_saving_the_keys_and_the_buttons_do_nothing_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let before = draw(sample(), open)
  let #(saving, _) =
    insights.update(
      sample(),
      open,
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let html = draw(sample(), saving)

  assert !insights.controls_work(saving, gateway_f60)
  assert count_of(before, "disabled") == 0
  assert count_of(html, "disabled") == 3
  assert string.contains(html, "The mark is being saved.")

  // Each of U, N and W, and each of the three buttons, is the same message.
  list.each(
    [insights_feed.Useful, insights_feed.Noise, insights_feed.Wrong],
    fn(mark) {
      let #(state, event) =
        insights.update(
          sample(),
          saving,
          insights.CardMarked(gateway_f60, mark),
        )

      assert state == saving
      assert event == None
    },
  )
}

pub fn new_data_during_a_save_does_not_change_the_mark_being_drawn_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let #(saving, _) =
    insights.update(
      sample(),
      open,
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let newer = page_with_f60_mark("wrong")
  let html = draw(newer, saving)

  assert insights.settled(newer, saving).marks == saving.marks
  assert string.contains(html, "Marked: Noise")
  assert !string.contains(html, "Marked: Wrong")

  // The data is updated first, and then "saved" arrives.
  let #(answered, _) =
    insights.update(
      newer,
      saving,
      insights.SaveAnswered(gateway_f60, insights.Saved),
    )

  assert answered.marks == dict.new()
  assert string.contains(draw(newer, answered), "Marked: Wrong")
}

pub fn an_answer_for_a_card_that_left_still_removes_its_save_test() {
  let rows =
    j.gateway_changed(fn(fields) {
      let assert Ok(cards) = list.key_find(fields, "cards")
      let kept =
        list.filter(fixture.items(cards), fn(card) {
          fixture.text(card, "id") != "f60"
        })

      j.with(fields, [#("cards", j.a(kept))])
    })
  let gone = page_of(j.sample_with_rows(rows))
  let #(saving, _) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )

  // The save outlives the card, and the card draws it again if it returns.
  let away = insights.settled(gone, saving)

  assert away.marks == saving.marks
  assert string.contains(draw(sample(), away), "Marked: Noise")

  let #(answered, event) =
    insights.update(
      gone,
      saving,
      insights.SaveAnswered(gateway_f60, insights.Saved),
    )

  assert event == None
  assert answered == insights.initial()
}

pub fn an_answer_with_no_save_waiting_or_a_second_answer_does_nothing_test() {
  let answer = fn(key, how) { insights.SaveAnswered(key, how) }
  let #(none, event) =
    insights.update(
      sample(),
      insights.initial(),
      answer(gateway_f60, insights.Failed),
    )

  assert none == insights.initial()
  assert event == None

  let #(saving, _) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let #(answered, _) =
    insights.update(sample(), saving, answer(gateway_f60, insights.Saved))
  let #(second, again) =
    insights.update(sample(), answered, answer(gateway_f60, insights.Failed))

  assert second == answered
  assert again == None
}

pub fn two_cards_saving_at_once_end_each_on_its_own_answer_test() {
  let other = rule.CardKey("s-gateway", "b1795529160000.r0")
  let #(first, _) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let #(both, _) =
    insights.update(
      sample(),
      first,
      insights.CardMarked(other, insights_feed.Wrong),
    )
  let #(one_left, _) =
    insights.update(
      sample(),
      both,
      insights.SaveAnswered(gateway_f60, insights.Saved),
    )

  assert both.marks
    == dict.from_list([
      #(gateway_f60, Some(insights_feed.Noise)),
      #(other, Some(insights_feed.Wrong)),
    ])
  assert one_left.marks == dict.from_list([#(other, Some(insights_feed.Wrong))])

  let #(none_left, _) =
    insights.update(
      sample(),
      one_left,
      insights.SaveAnswered(other, insights.Failed),
    )

  assert none_left.marks == dict.new()
  assert count_of(draw(sample(), none_left), "The mark was not saved.") == 1
}

// --- the Open now button and what nothing can be marked says ---------------

pub fn the_open_now_button_has_its_words_in_each_of_the_four_cases_test() {
  let filtered = insights.OneSession("s-index")
  let table = [
    #(
      insights.NowOff,
      insights.AllSessions,
      "Open now",
      "Shows what is open now, above the cards.",
      "Open now, 9 lines, off",
    ),
    #(
      insights.NowOn,
      insights.AllSessions,
      "Open now",
      "Hides the Open now strip.",
      "Open now, 9 lines, on",
    ),
    #(
      insights.NowOff,
      filtered,
      "Open now",
      "Open now is off. It shows only for All sessions.",
      "Open now, 9 lines, off. It shows only for all sessions",
    ),
    #(
      insights.NowOn,
      filtered,
      "Open now, hidden by the filter",
      "A session filter is hiding Open now. Choose All sessions to see it.",
      "Open now, 9 lines, on, hidden by the filter",
    ),
  ]

  list.each(table, fn(row) {
    let #(now, filter, visible, title, label) = row
    let words = insights.open_now_words(now, filter, 9)

    assert words.visible == visible
    assert words.title == title
    assert words.label == label
  })
}

pub fn only_an_open_filtered_strip_says_it_is_hidden_by_the_filter_test() {
  let on = step(insights.initial(), insights.NowToggled)
  let hidden = step(on, insights.FilterChosen(insights.OneSession("s-index")))
  let off_filtered =
    step(
      insights.initial(),
      insights.FilterChosen(insights.OneSession("s-index")),
    )

  assert !string.contains(draw(sample(), on), "Open now, hidden by the filter")
  assert !string.contains(
    draw(sample(), insights.initial()),
    "Open now, hidden by the filter",
  )
  assert !string.contains(
    draw(sample(), off_filtered),
    "Open now, hidden by the filter",
  )
  assert string.contains(
    draw(sample(), hidden),
    "Open now, hidden by the filter",
  )
  assert string.contains(
    draw(sample(), hidden),
    "title=\"A session filter is hiding Open now. Choose All sessions to see it.\"",
  )
  assert string.contains(
    draw(sample(), off_filtered),
    "aria-label=\"Open now, 9 lines, off. It shows only for all sessions\"",
  )
}

pub fn why_nothing_can_be_marked_is_a_line_of_its_own_below_the_controls_test() {
  let page = page_of(j.one_session([j.head_json("s-1", [])], []))
  let html = draw(page, insights.initial())
  let assert Ok(#(controls, below)) =
    string.split_once(html, "class=\"insights-why\"")

  assert string.contains(controls, "Mark all caught up")
  assert string.contains(controls, "aria-describedby=\"insights-markall-why\"")
  assert string.contains(
    below,
    "No session can be marked caught up. Nothing new.",
  )
  assert !string.contains(draw(sample(), insights.initial()), "insights-why")
}

pub fn with_no_sessions_the_words_say_none_are_listed_test() {
  let html = draw(page_of(fixture.context_of([])), insights.initial())

  assert string.contains(
    html,
    "No sessions are listed, so none can be marked caught up.",
  )
}

pub fn each_open_now_show_all_says_how_many_lines_it_holds_test() {
  let html = draw(sample(), step(insights.initial(), insights.NowToggled))

  assert count_of(html, "insights-showall-count\">5<") == 1
}

// --- the keys -----------------------------------------------------------------

fn press(key: String) -> insights.Press {
  insights.Press(key:, modifier: insights.NoModifier, target: insights.NotText)
}

pub fn u_n_and_w_mark_the_focused_card_test() {
  assert insights.key_message(gateway_f60, press("u"))
    == Some(insights.CardMarked(gateway_f60, insights_feed.Useful))
  assert insights.key_message(gateway_f60, press("N"))
    == Some(insights.CardMarked(gateway_f60, insights_feed.Noise))
  assert insights.key_message(gateway_f60, press("w"))
    == Some(insights.CardMarked(gateway_f60, insights_feed.Wrong))
  assert insights.key_message(gateway_f60, press("x")) == None
}

pub fn a_modifier_or_a_text_field_stops_the_keys_test() {
  let held = insights.Press(..press("u"), modifier: insights.Modified)
  let typing = insights.Press(..press("u"), target: insights.InText)

  assert insights.key_message(gateway_f60, held) == None
  assert insights.key_message(gateway_f60, typing) == None
}

// --- Open now -----------------------------------------------------------------

pub fn open_now_is_off_by_default_and_its_button_shows_the_count_test() {
  let html = draw(sample(), insights.initial())

  assert insights.initial().now == insights.NowOff
  assert !string.contains(html, "insights-strip")
  assert string.contains(html, "insights-count\">9<")
}

pub fn turning_it_on_shows_the_strip_and_does_not_move_the_count_test() {
  let on = step(insights.initial(), insights.NowToggled)
  let html = draw(sample(), on)

  assert string.contains(html, "insights-strip")
  assert string.contains(html, "insights-count\">9<")
  assert insights.initial().now == insights.NowOff
  assert on.now == insights.NowOn
  assert step(on, insights.NowToggled).now == insights.NowOff
}

pub fn each_model_list_shows_three_lines_then_show_all_test() {
  let on = step(insights.initial(), insights.NowToggled)
  let html = draw(sample(), on)

  // Three of Loom's records, the one waiting line and three of five problems.
  assert count_of(html, "insights-line\"") == 7
  assert count_of(html, "Show all") == 1
  assert string.contains(html, "1 open problem was left out")

  let all = step(on, insights.ListExpanded(insights.ProblemList))
  let expanded = draw(sample(), all)

  assert count_of(expanded, "insights-line\"") == 9
  assert count_of(expanded, "Show all") == 0
}

pub fn pressing_a_line_opens_its_card_test() {
  let #(state, event) =
    insights.update(
      sample(),
      step(insights.initial(), insights.NowToggled),
      insights.LineOpened(gateway_f60),
    )

  assert state.open_card == Some(gateway_f60)
  assert event == None
}

pub fn a_filter_hides_the_strip_but_not_the_count_test() {
  let on = step(insights.initial(), insights.NowToggled)
  let filtered = step(on, insights.FilterChosen(insights.OneSession("s-index")))
  let html = draw(sample(), filtered)

  assert !string.contains(html, "insights-strip")
  assert string.contains(html, "insights-count\">9<")
  assert filtered.now == insights.NowOn
  assert string.contains(html, "21 new since you last caught up")
}

pub fn turning_it_off_hides_nothing_that_needs_the_reader_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "Open the ask")
  assert string.contains(html, "Which retry limit should the gateway use?")
}

// --- the filter ---------------------------------------------------------------

pub fn the_filter_lists_every_session_with_all_sessions_first_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "aria-label=\"Filter by session\"")
  assert string.contains(html, "All sessions")
  list.each(
    [
      "gateway-retries",
      "wallet-notes",
      "playground",
      "old-import",
      "first-look",
    ],
    fn(name) {
      assert string.contains(html, name)
    },
  )
}

pub fn filtering_to_one_session_draws_only_that_card_test() {
  let html =
    draw(
      sample(),
      step(
        insights.initial(),
        insights.FilterChosen(insights.OneSession("s-index")),
      ),
    )

  assert string.contains(
    html,
    "The index repair cannot finish without the write grant.",
  )
  assert !string.contains(html, "Keep the backoff in the gateway")
  assert string.contains(html, "aria-pressed=\"true\"")
}

pub fn filtering_to_an_other_session_draws_its_reason_test() {
  let html =
    draw(
      sample(),
      step(
        insights.initial(),
        insights.FilterChosen(insights.OneSession("s-docs")),
      ),
    )

  assert string.contains(html, "Nothing new")
  assert !string.contains(html, "Keep the backoff in the gateway")
}

pub fn all_sessions_goes_back_test() {
  let one =
    step(
      insights.initial(),
      insights.FilterChosen(insights.OneSession("s-index")),
    )

  assert step(one, insights.FilterChosen(insights.AllSessions)).filter
    == insights.AllSessions
}

pub fn an_other_session_opens_in_place_one_at_a_time_test() {
  let first = step(insights.initial(), insights.OtherToggled("s-docs"))
  let second = step(first, insights.OtherToggled("s-play"))

  assert second.open_other == Some("s-play")
  assert count_of(draw(sample(), second), "aria-expanded=\"true\"") == 1
  assert step(second, insights.OtherToggled("s-play")).open_other == None
}

// --- asks are text ------------------------------------------------------------

pub fn the_options_of_an_ask_are_plain_text_and_never_buttons_test() {
  let html = draw(sample(), insights.initial())
  let buttons =
    list.map(list.drop(string.split(html, "<button"), 1), fn(rest) {
      case string.split(rest, "</button>") {
        [inside, ..] -> inside
        [] -> ""
      }
    })

  assert string.contains(html, "The provider&#39;s advice")
  assert list.all(buttons, fn(inside) {
    !string.contains(inside, "The provider")
    && !string.contains(inside, "retry limit")
  })
  assert list.any(buttons, fn(inside) {
    string.contains(inside, "Open the ask")
  })
}

// --- Mark all caught up --------------------------------------------------------

pub fn the_confirmation_lists_each_session_with_its_point_and_each_skip_test() {
  let asking = step(insights.initial(), insights.MarkAllAsked)
  let html = draw(sample(), asking)

  assert string.contains(html, "Mark all caught up")
  assert string.contains(html, "Tue 14:06 UTC")
  assert string.contains(html, "Insights off")
  assert string.contains(html, "Not read yet")
}

pub fn the_confirmation_includes_sessions_a_filter_hides_test() {
  let asking =
    step(
      step(
        insights.initial(),
        insights.FilterChosen(insights.OneSession("s-docs")),
      ),
      insights.MarkAllAsked,
    )
  let html = draw(sample(), asking)

  assert string.contains(html, "gateway-retries")
  assert string.contains(html, "btc-review")
}

pub fn confirming_sends_exactly_the_mark_to_and_view_it_was_given_test() {
  let confirmation = rule.confirmation(sample().plan)
  let asking = step(insights.initial(), insights.MarkAllAsked)
  let #(state, event) =
    insights.update(
      sample(),
      asking,
      insights.MarkAllConfirmed(confirmation.marks),
    )

  assert event == Some(insights.CaughtUp(confirmation.marks))
  assert state.confirm == insights.NotAsking
  let assert Some(insights.CaughtUp([gateway, ..])) = event
  assert gateway.mark_to == insights_feed.Mark(7312, 5, 1_795_529_160_000)
  assert gateway.view == "1.1.5.sample"
}

pub fn a_confirmation_that_was_not_asked_for_sends_nothing_test() {
  let confirmation = rule.confirmation(sample().plan)
  let #(state, event) =
    insights.update(
      sample(),
      insights.initial(),
      insights.MarkAllConfirmed(confirmation.marks),
    )

  assert event == None
  assert state == insights.initial()
}

pub fn cancelling_closes_the_confirmation_and_sends_nothing_test() {
  let asking = step(insights.initial(), insights.MarkAllAsked)
  let #(state, event) =
    insights.update(sample(), asking, insights.MarkAllCancelled)

  assert event == None
  assert state.confirm == insights.NotAsking
}

pub fn the_two_links_send_their_own_events_and_leave_the_page_alone_test() {
  let #(state, ask) =
    insights.update(
      sample(),
      insights.initial(),
      insights.AskOpened("s-gateway"),
    )
  let #(_, session) =
    insights.update(
      sample(),
      insights.initial(),
      insights.SessionOpened("s-index"),
    )

  assert ask == Some(insights.AskRequested("s-gateway"))
  assert session == Some(insights.SessionRequested("s-index"))
  assert state == insights.initial()
}

pub fn an_open_card_that_is_saving_says_saving_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let #(saving, _) =
    insights.update(
      sample(),
      open,
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let html = draw(sample(), saving)

  assert !string.contains(draw(sample(), open), "Saving…")
  assert count_of(html, "<span aria-hidden=\"true\">Saving…</span>") == 1
  assert count_of(
      html,
      "<span class=\"insights-sr\">The mark is being saved.</span>",
    )
    == 1
  assert count_of(html, "aria-describedby=\"insights-saving\"") == 3
  assert count_of(html, "id=\"insights-saving\"") == 1
}

pub fn a_failed_answer_for_a_card_that_is_gone_says_nothing_later_test() {
  let rows =
    j.gateway_changed(fn(fields) {
      let assert Ok(cards) = list.key_find(fields, "cards")
      let kept =
        list.filter(fixture.items(cards), fn(card) {
          fixture.text(card, "id") != "f60"
        })

      j.with(fields, [#("cards", j.a(kept))])
    })
  let gone = page_of(j.sample_with_rows(rows))
  let #(saving, _) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let #(answered, event) =
    insights.update(
      gone,
      saving,
      insights.SaveAnswered(gateway_f60, insights.Failed),
    )

  assert event == None
  assert answered == insights.initial()
  assert !string.contains(draw(sample(), answered), "The mark was not saved.")
}
