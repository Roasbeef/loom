//// The Insights page as a person uses it: the keys and what the decoder reads,
//// keyed lists, a page that changes under an open card, the confirmation that
//// is fixed when it opens, Open now's order and cut, the phone's menu, the
//// names a screen reader hears, and every word a source or a quote is drawn
//// with. Each case is stated from the contract and the sample.

import core/json
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json as gjson
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import insights_json as j
import lustre/dev/query
import lustre/dev/simulate
import lustre/effect
import lustre/element.{type Element}
import lustre/vdom/vnode
import web_view/insights_feed
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/view/insights_view as insights

const now = 1_795_530_000_000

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

fn step(
  page: insights.Page,
  state: insights.State,
  message: insights.Message,
) -> insights.State {
  let #(next, _) = insights.update(page, state, message)
  next
}

fn count_of(html: String, needle: String) -> Int {
  list.length(string.split(html, needle)) - 1
}

const gateway_f60 = rule.CardKey("s-gateway", "f60")

// --- times -----------------------------------------------------------------------

pub fn a_recent_time_is_a_weekday_and_an_older_one_has_a_date_test() {
  let day = 86_400_000

  assert rule.clock_words(now, 1_795_456_800_000) == "Mon 18:00 UTC"
  assert rule.clock_words(now, now - 6 * day) == "Wed 14:20 UTC"
  assert rule.clock_words(now, now - 6 * day - 1) == "Nov 18 14:19 UTC"
  assert rule.clock_words(now, now - 7 * day) == "Nov 17 14:20 UTC"
  assert rule.clock_words(0, now) == "Tue 14:20 UTC"
}

pub fn the_title_uses_the_clock_too_test() {
  let day = 86_400_000
  let title = rule.NewSince(2, now - 9 * day)

  assert rule.title_words_at(title, now) == "2 new since Nov 15 14:20 UTC"
  assert rule.title_words_at(rule.NewSince(5, 900), 900)
    == "5 new since Thu 00:00 UTC"
}

pub fn the_fold_says_how_many_items_and_when_the_newest_was_test() {
  let assert Ok(session) =
    list.find(sample().plan.cards, fn(session) {
      session.known.session == "s-gateway"
    })
  let assert rule.Cards(row) = session.reading
  let layout = rule.layout(row)

  assert rule.fold_words(now, layout.before) == "1 item, Mon 15:05 UTC"
  assert rule.fold_words(now, []) == "0 items"
  assert string.contains(
    draw(sample(), insights.start(insights.NowOff, now)),
    "1 item, Mon 15:05 UTC",
  )
}

// --- the keys ---------------------------------------------------------------------

fn payload(entries: List(#(String, dynamic.Dynamic))) -> dynamic.Dynamic {
  dynamic.properties(
    list.map(entries, fn(entry) { #(dynamic.string(entry.0), entry.1) }),
  )
}

fn read(
  entries: List(#(String, dynamic.Dynamic)),
) -> Result(insights.Message, List(decode.DecodeError)) {
  decode.run(payload(entries), insights.key_decoder(gateway_f60))
}

pub fn the_include_list_is_exactly_what_the_decoder_reads_test() {
  assert insights.key_fields
    == [
      "key",
      "shiftKey",
      "ctrlKey",
      "altKey",
      "metaKey",
      "repeat",
      "target.tagName",
    ]
}

pub fn a_payload_with_only_a_key_marks_test() {
  assert read([#("key", dynamic.string("u"))])
    == Ok(insights.CardMarked(gateway_f60, insights_feed.Useful))
  assert read([#("key", dynamic.string("n"))])
    == Ok(insights.CardMarked(gateway_f60, insights_feed.Noise))
  assert read([#("key", dynamic.string("w"))])
    == Ok(insights.CardMarked(gateway_f60, insights_feed.Wrong))
}

pub fn a_payload_with_every_field_marks_when_nothing_blocks_it_test() {
  let every = [
    #("key", dynamic.string("U")),
    #("shiftKey", dynamic.bool(False)),
    #("ctrlKey", dynamic.bool(False)),
    #("altKey", dynamic.bool(False)),
    #("metaKey", dynamic.bool(False)),
    #("repeat", dynamic.bool(False)),
    #("target", payload([#("tagName", dynamic.string("BUTTON"))])),
  ]

  // Caps Lock gives an upper-case letter and no modifier, so it marks.
  assert read(every)
    == Ok(insights.CardMarked(gateway_f60, insights_feed.Useful))
}

pub fn a_modifier_a_repeat_or_typing_sends_nothing_test() {
  let with = fn(name, value) {
    read([#("key", dynamic.string("u")), #(name, value)])
  }

  assert result_is_error(with("shiftKey", dynamic.bool(True)))
  assert result_is_error(with("ctrlKey", dynamic.bool(True)))
  assert result_is_error(with("altKey", dynamic.bool(True)))
  assert result_is_error(with("metaKey", dynamic.bool(True)))
  assert result_is_error(with("repeat", dynamic.bool(True)))
  assert result_is_error(with(
    "target",
    payload([#("tagName", dynamic.string("TEXTAREA"))]),
  ))
  assert result_is_error(with(
    "target",
    payload([#("tagName", dynamic.string("INPUT"))]),
  ))
  assert result_is_error(with(
    "target",
    payload([#("tagName", dynamic.string("SELECT"))]),
  ))
}

pub fn missing_fields_are_treated_as_not_held_and_a_missing_key_is_nothing_test() {
  assert result_is_error(read([]))
  assert result_is_error(read([#("key", dynamic.string("x"))]))
  assert result_is_error(read([#("key", dynamic.bool(True))]))
  assert read([#("key", dynamic.string("u")), #("shiftKey", dynamic.nil())])
    == Ok(insights.CardMarked(gateway_f60, insights_feed.Useful))
}

fn result_is_error(found: Result(a, b)) -> Bool {
  case found {
    Ok(_) -> False
    Error(_) -> True
  }
}

// --- a handler on a card that can take marks only ---------------------------------

fn simulated(page: insights.Page) {
  simulate.application(
    init: fn(_) { #(insights.initial(), effect.none()) },
    update: fn(state, message) {
      let #(next, _) = insights.update(page, state, message)
      #(next, effect.none())
    },
    view: fn(state) { insights.view(page, state) },
  )
  |> simulate.start(Nil)
}

fn single(card: json.JsonValue) -> insights.Page {
  page_of(
    j.one_session([j.head_json("s-1", [#("new_cards", j.i(1))])], [
      j.row_json("s-1", "current", [card], []),
    ]),
  )
}

fn pressed_u(page: insights.Page) -> insights.State {
  simulated(page)
  |> simulate.event(
    on: query.element(query.class("insights-card")),
    name: "keydown",
    data: [#("key", gjson.string("u"))],
  )
  |> simulate.model
}

pub fn u_marks_a_card_that_takes_marks_test() {
  let state = pressed_u(single(j.card_json("c1", [#("age", j.s("new"))])))

  assert state.marks
    == dict.from_list([
      #(rule.CardKey("s-1", "c1"), Some(insights_feed.Useful)),
    ])
}

pub fn u_does_nothing_on_a_gap_or_a_count_test() {
  let gap =
    j.card_json("g2050", [
      #("kind", j.s("gap")),
      #("source", j.s("gap")),
      #("age", j.s("new")),
    ])
  let count =
    j.card_json("h:failed", [
      #("kind", j.s("count")),
      #("source", j.s("harness")),
      #("age", j.s("new")),
    ])

  assert pressed_u(single(gap)).marks == dict.new()
  assert pressed_u(single(count)).marks == dict.new()
}

pub fn the_update_refuses_a_mark_on_a_gap_or_a_count_even_if_sent_test() {
  let sent = [
    rule.CardKey("s-index", "g2050"),
    rule.CardKey("s-index", "h:failed"),
  ]

  list.each(sent, fn(key) {
    let #(state, event) =
      insights.update(
        sample(),
        insights.initial(),
        insights.CardMarked(key, insights_feed.Useful),
      )

    assert event == None
    assert state == insights.initial()
  })
}

pub fn a_card_with_no_view_cannot_be_marked_test() {
  let rows = j.gateway_changed(fn(fields) { j.without(fields, "view") })
  let page = page_of(j.sample_with_rows(rows))
  let #(state, event) =
    insights.update(
      page,
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Useful),
    )

  assert event == None
  assert state == insights.initial()
}

pub fn a_mark_that_came_from_the_daemon_is_cleared_by_pressing_it_test() {
  // The sample's first s-gateway card comes with the mark Useful from the
  // daemon. Pressing the held mark again clears it.
  let key = rule.CardKey("s-gateway", "b1795529160000.r0")
  let #(state, event) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(key, insights_feed.Useful),
    )

  assert insights.mark_of(state, key, Some(insights_feed.Useful)) == None
  assert event
    == Some(
      insights.CardMarkChanged(insights.MarkChange(
        session: "s-gateway",
        card: "b1795529160000.r0",
        view: "1.1.5.sample",
        mark: None,
      )),
    )

  // A second press before the answer sends nothing.
  let #(again, second) =
    insights.update(
      sample(),
      state,
      insights.CardMarked(key, insights_feed.Useful),
    )

  assert again == state
  assert second == None
}

// --- keyed lists ------------------------------------------------------------------

fn keys_of(tree: Element(message)) -> List(String) {
  case tree {
    vnode.Element(key:, children:, ..) ->
      list.append(own_key(key), list.flat_map(children, keys_of))
    vnode.Fragment(key:, children:, ..) ->
      list.append(own_key(key), list.flat_map(children, keys_of))
    _ -> []
  }
}

fn own_key(key: String) -> List(String) {
  case key {
    "" -> []
    _ -> [key]
  }
}

fn siblings_are_unique(tree: Element(message)) -> Bool {
  case tree {
    vnode.Element(children:, ..) | vnode.Fragment(children:, ..) -> {
      let keyed =
        list.flat_map(children, fn(child) {
          case child {
            vnode.Element(key:, ..) | vnode.Fragment(key:, ..) -> own_key(key)
            _ -> []
          }
        })

      list.length(list.unique(keyed)) == list.length(keyed)
      && list.all(children, siblings_are_unique)
    }
    _ -> True
  }
}

fn safe_key(key: String) -> Bool {
  list.all(string.to_graphemes(key), fn(one) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/.:_-",
      one,
    )
  })
}

pub fn every_list_with_handlers_is_keyed_by_checked_ids_and_fixed_words_test() {
  let open =
    insights.State(
      ..insights.start(insights.NowOn, now),
      open_card: Some(gateway_f60),
    )
  let confirming = step(sample(), open, insights.MarkAllAsked)
  let keys = keys_of(insights.view(sample(), confirming))

  list.each(
    [
      "session/s-gateway",
      "other/s-docs",
      "card/s-gateway/f60",
      "group/results",
      "fold/s-gateway",
      "filter/all",
      "filter/s-gateway",
      "option/all",
      "line/s-gateway/f60",
      "mark/s-gateway",
      "skip/s-docs",
      "source/0",
    ],
    fn(expected) {
      assert list.contains(keys, expected)
    },
  )
  assert list.all(keys, safe_key)
  assert siblings_are_unique(insights.view(sample(), confirming))
}

pub fn a_hostile_name_or_text_never_reaches_a_key_test() {
  let sessions =
    list.map(fixture.context().sessions, fn(known) {
      rule.Known(
        ..known,
        name: session_brief.untrusted("a\tb\r\nc/d"),
        workspace: session_brief.untrusted("w\tx"),
      )
    })
  let page = page_of(rule.Context(..fixture.context(), sessions:))
  let open =
    insights.State(
      ..insights.start(insights.NowOn, now),
      open_card: Some(gateway_f60),
    )
  let confirming = step(page, open, insights.MarkAllAsked)
  let keys = keys_of(insights.view(page, confirming))

  assert list.all(keys, safe_key)
  assert siblings_are_unique(insights.view(page, confirming))
}

pub fn a_card_keeps_its_key_when_another_is_inserted_above_it_test() {
  let first = keys_of(insights.view(sample(), insights.initial()))
  let extra =
    j.card_json("zz1", [#("age", j.s("new")), #("group", j.s("where"))])
  let rows =
    j.gateway_changed(fn(fields) {
      let assert Ok(cards) = list.key_find(fields, "cards")

      j.with(fields, [
        #("cards", j.a([extra, ..fixture.items(cards)])),
      ])
    })
  let second =
    keys_of(insights.view(page_of(j.sample_with_rows(rows)), insights.initial()))

  assert list.contains(first, "card/s-gateway/f60")
  assert list.contains(second, "card/s-gateway/f60")
  assert list.contains(second, "card/s-gateway/zz1")
  assert !list.contains(first, "card/s-gateway/zz1")

  let after = page_of(j.sample_with_rows(rows))
  let #(marked, event) =
    insights.update(
      after,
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
  assert marked.marks
    == dict.from_list([#(gateway_f60, Some(insights_feed.Noise))])
}

pub fn a_mark_sent_for_a_card_that_is_gone_reaches_nothing_test() {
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
  let #(state, event) =
    insights.update(
      gone,
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )

  assert event == None
  assert state == insights.initial()
}

// --- a page that changes under the reader -----------------------------------------

pub fn a_filter_for_a_session_that_is_gone_shows_every_session_test() {
  let rows = j.sample_rows()
  let heads =
    list.filter(j.sample_heads(), fn(head) {
      fixture.text(head, "session") != "s-index"
    })
  let sessions =
    list.filter(fixture.context().sessions, fn(known) {
      known.session != "s-index"
    })
  let gone =
    page_of(
      rule.Context(
        ..j.sample_with_heads(heads),
        rows: j.rows_of(
          list.filter(rows, fn(row) {
            fixture.text(row, "session") != "s-index"
          }),
        ),
        sessions:,
      ),
    )
  let state =
    insights.State(..insights.initial(), filter: insights.OneSession("s-index"))
  let html = draw(gone, state)

  assert insights.settled(gone, state).filter == insights.AllSessions
  assert string.contains(html, "Keep the backoff in the gateway")
  // One filter is pressed. A marked card's own pressed mark, drawn on every
  // card and named by its "Marked:" tag, is not a filter.
  assert count_of(html, "aria-pressed=\"true\"") - count_of(html, ">Marked: ")
    == 1
  assert step(gone, state, insights.NowToggled).filter == insights.AllSessions
}

pub fn an_open_card_that_is_gone_is_closed_test() {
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
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))

  assert insights.settled(gone, open).open_card == None
  assert count_of(draw(gone, open), "aria-expanded=\"true\"") == 0
}

pub fn closing_a_fold_closes_a_card_inside_it_test() {
  let folded = rule.CardKey("s-gateway", "b1795529160000.r1")
  let open =
    insights.State(
      ..insights.initial(),
      open_card: Some(folded),
      folds: set_of("s-gateway"),
    )

  assert insights.settled(sample(), open).open_card == Some(folded)
  assert step(sample(), open, insights.FoldToggled("s-gateway")).open_card
    == None
}

fn set_of(session: String) {
  step(sample(), insights.initial(), insights.FoldToggled(session)).folds
}

pub fn a_card_in_a_closed_fold_is_not_open_test() {
  let folded = rule.CardKey("s-gateway", "b1795529160000.r1")
  let open = insights.State(..insights.initial(), open_card: Some(folded))

  assert insights.settled(sample(), open).open_card == None
}

pub fn filtering_to_another_session_closes_a_card_it_hides_test() {
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let #(state, _) =
    insights.update(
      sample(),
      open,
      insights.FilterChosen(insights.OneSession("s-index")),
    )

  assert state.open_card == None
  assert state.filter == insights.OneSession("s-index")
}

pub fn pressing_a_line_in_a_fold_opens_the_fold_first_test() {
  let folded = rule.CardKey("s-gateway", "b1795529160000.r1")
  let #(state, _) =
    insights.update(sample(), insights.initial(), insights.LineOpened(folded))

  assert state.open_card == Some(folded)
  assert state.folds == set_of("s-gateway")
}

// --- Open now ---------------------------------------------------------------------

pub fn open_now_setting_is_sent_and_the_first_state_takes_it_test() {
  let #(on, event) =
    insights.update(sample(), insights.initial(), insights.NowToggled)

  assert on.now == insights.NowOn
  assert event == Some(insights.NowRemembered(insights.NowOn))
  assert insights.start(insights.NowOn, now).now == insights.NowOn
  assert insights.start(insights.NowOff, now).now == insights.NowOff
  assert string.contains(
    draw(sample(), insights.start(insights.NowOn, now)),
    "insights-strip",
  )
}

fn problem(id: String, at: json.JsonValue, seq: Int) -> json.JsonValue {
  j.card_json(id, [
    #("group", j.s("results")),
    #("kind", j.s("caveat")),
    #("source", j.s("fact")),
    #("age", j.s("new")),
    #("at", at),
    #("seq", j.i(seq)),
  ])
}

pub fn each_open_now_list_is_newest_first_by_time_and_never_by_seq_test() {
  // The seq order would be f1, f4, f3, f2, and the time order is not.
  let cards = [
    problem("f1", j.i(10), 100),
    problem("f2", j.i(20), 50),
    problem("f3", json.Null, 70),
    problem("f4", j.i(20), 60),
  ]
  let plan =
    rule.plan(
      j.one_session([j.head_json("s-1", [#("new_cards", j.i(4))])], [
        j.row_json("s-1", "current", cards, []),
      ]),
    )
  let strip = rule.strip(plan)

  assert list.map(strip.problems, fn(line) { line.key.card })
    == ["f2", "f4", "f1", "f3"]
}

fn long_words(graphemes: Int) -> String {
  // A letter with a combining accent is one grapheme of two code points.
  let accented = string.repeat("e\u{0301}", 100)
  let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"

  accented <> string.repeat(family, graphemes - 100)
}

pub fn a_line_is_cut_to_120_graphemes_and_ends_in_an_ellipsis_test() {
  let line = fn(words) {
    let plan =
      rule.plan(
        j.one_session([j.head_json("s-1", [#("new_cards", j.i(1))])], [
          j.row_json(
            "s-1",
            "current",
            [problem("f1", j.i(1), 1) |> text_of(words)],
            [],
          ),
        ]),
      )
    let assert [line] = rule.strip(plan).problems

    session_brief.untrusted_text(line.words)
  }

  let exact = long_words(120)
  let over = long_words(130)

  assert line(exact) == exact
  assert string.length(line(over)) == 120
  assert list.last(string.to_graphemes(line(over))) == Ok("…")
  assert string.length(line(long_words(121))) == 120
}

fn text_of(card: json.JsonValue, words: String) -> json.JsonValue {
  j.o(j.with(j.fields_of(card), [#("text", j.s(words))]))
}

fn crowded() -> insights.Page {
  let waiting = fn(id) {
    j.card_json(id, [
      #("group", j.s("waiting")),
      #("kind", j.s("waiting")),
      #("source", j.s("quote")),
      #("age", j.s("new")),
      #("quote", j.s("quote " <> id)),
    ])
  }
  let cards =
    list.flatten([
      list.map(["w1", "w2", "w3", "w4"], waiting),
      list.map(["p1", "p2", "p3", "p4"], fn(id) { problem(id, j.i(5), 5) }),
    ])

  page_of(
    j.one_session([j.head_json("s-1", [#("new_cards", j.i(8))])], [
      j.row_json("s-1", "current", cards, []),
    ]),
  )
}

pub fn the_two_show_all_buttons_have_different_names_test() {
  let html = draw(crowded(), insights.start(insights.NowOn, now))
  let waiting =
    "Show all <span class=\"insights-showall-count\">4</span><span class=\"insights-sr\">, may be waiting on you</span>"
  let problems =
    "Show all <span class=\"insights-showall-count\">4</span><span class=\"insights-sr\">, open blockers and caveats</span>"

  assert count_of(html, "class=\"insights-showall\"") == 2
  assert count_of(html, waiting) == 1
  assert count_of(html, problems) == 1
  assert waiting != problems
}

// --- the confirmation --------------------------------------------------------------

pub fn the_confirmation_is_fixed_when_it_opens_and_sends_that_list_test() {
  let first = rule.confirmation(sample().plan).marks
  let asking = step(sample(), insights.initial(), insights.MarkAllAsked)

  // Newer data: s-gateway's mark_to moved on and s-review is gone.
  let rows =
    list.filter(
      j.gateway_changed(fn(fields) {
        j.with(fields, [
          #(
            "mark_to",
            j.o([
              #("seq", j.i(7400)),
              #("brief", j.i(6)),
              #("at", j.i(1_795_529_160_000)),
            ]),
          ),
        ])
      }),
      fn(row) { fixture.text(row, "session") != "s-review" },
    )
  let newer = page_of(j.sample_with_rows(rows))
  let newer_marks = rule.confirmation(newer.plan).marks

  assert list.length(first) == 5
  assert list.map(first, fn(marking) { marking.session })
    == ["s-gateway", "s-index", "s-review", "s-budget", "s-parser"]
  assert newer_marks != first

  // The page still draws and sends what was offered.
  let html = draw(newer, asking)
  assert string.contains(html, "btc-review")

  let #(state, event) =
    insights.update(newer, asking, insights.MarkAllConfirmed(first))
  let assert Some(insights.CaughtUp([gateway, ..] as sent)) = event

  assert sent == first
  assert gateway.mark_to == insights_feed.Mark(7312, 5, 1_795_529_160_000)
  assert state.confirm == insights.NotAsking

  // A list the buttons were not drawn with sends nothing.
  let #(_, stale) =
    insights.update(newer, asking, insights.MarkAllConfirmed(newer_marks))
  assert stale == None
}

pub fn the_dialog_is_labelled_test() {
  let asking = step(sample(), insights.initial(), insights.MarkAllAsked)
  let html = draw(sample(), asking)

  assert string.contains(html, "role=\"dialog\"")
  assert string.contains(html, "aria-modal=\"true\"")
  assert string.contains(html, "aria-labelledby=\"insights-confirm-title\"")
  assert string.contains(html, "id=\"insights-confirm-title\"")
}

pub fn the_button_is_disabled_and_says_why_when_nothing_can_be_marked_test() {
  let page = page_of(j.one_session([j.head_json("s-1", [])], []))
  let html = draw(page, insights.initial())

  assert string.contains(html, "disabled")
  assert string.contains(
    html,
    "No session can be marked caught up. Nothing new.",
  )
  assert step(page, insights.initial(), insights.MarkAllAsked)
    == insights.initial()
  assert count_of(html, "id=\"insights-markall-why\"") == 1
  assert string.contains(html, "aria-describedby=\"insights-markall-why\"")
}

// --- the filter on a phone --------------------------------------------------------

pub fn the_phone_has_a_labelled_menu_with_every_session_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "for=\"insights-filter-menu\"")
  assert string.contains(html, "id=\"insights-filter-menu\"")
  assert string.contains(html, "<select")
  assert count_of(html, "<option") == 11
  assert string.contains(html, "aria-label=\"Filter by session\"")
}

// --- the words of a quote and a source ---------------------------------------------

fn author(
  from: insights_feed.Origin,
  role: insights_feed.Role,
  name: option.Option(String),
) -> option.Option(insights_feed.Author) {
  Some(insights_feed.Author(
    from:,
    role:,
    principal: None,
    name: option.map(name, session_brief.untrusted),
    same: None,
  ))
}

pub fn every_kind_of_writer_has_its_words_above_a_quote_test() {
  let table = [
    #(
      author(insights_feed.FromReader, insights_feed.PersonRole, None),
      "You wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.PersonRole, Some("Alex")),
      "Alex (another person) wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.PersonRole, None),
      "Another person wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.AgentRole, None),
      "The agent wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.SubagentRole, None),
      "A subagent wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.ToolRole, None),
      "A tool wrote",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.AttachmentRole, None),
      "From an attachment",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.HarnessRole, None),
      "Loom's records",
    ),
    #(
      author(insights_feed.FromOther, insights_feed.UnknownRole, None),
      "Another source",
    ),
    #(None, "Another source"),
  ]

  list.each(table, fn(entry) {
    assert rule.author_words(entry.0) == entry.1
  })
}

pub fn a_name_never_makes_another_person_the_reader_test() {
  let named_you =
    author(insights_feed.FromOther, insights_feed.PersonRole, Some("You"))

  assert rule.author_words(named_you) == "You (another person) wrote"
  assert rule.author_words(named_you) != "You wrote"
}

pub fn every_source_has_its_label_test() {
  let table = [
    #(insights_feed.PersonRole, "A person"),
    #(insights_feed.AgentRole, "The agent"),
    #(insights_feed.SubagentRole, "A subagent"),
    #(insights_feed.ToolRole, "A tool"),
    #(insights_feed.AttachmentRole, "An attachment"),
    #(insights_feed.HarnessRole, "Loom's records"),
    #(insights_feed.UnknownRole, "Another source"),
  ]

  list.each(table, fn(entry) {
    assert rule.role_words(entry.0) == entry.1
  })
}

fn sources_with(
  record: insights_feed.Record,
) -> dict.Dict(rule.CardKey, insights_feed.Sources) {
  insights.sources_by_key([
    insights_feed.Sources(
      session: "s-gateway",
      id: "f60",
      records: [record],
      unread: 0,
    ),
  ])
}

fn record(
  by: insights_feed.Role,
  name: option.Option(String),
  at: option.Option(Int),
  clipped: insights_feed.ClipState,
) -> insights_feed.Record {
  insights_feed.Record(
    entry: "e1",
    seq: None,
    at:,
    by:,
    name: option.map(name, session_brief.untrusted),
    text: session_brief.untrusted("the record words"),
    clipped:,
  )
}

pub fn a_record_shows_its_role_before_its_name_and_its_time_test() {
  let page =
    insights.Page(
      ..sample(),
      sources: sources_with(record(
        insights_feed.PersonRole,
        Some("You"),
        Some(1_795_456_800_000),
        insights_feed.Whole,
      )),
    )
  let open =
    insights.State(
      ..insights.start(insights.NowOff, now),
      open_card: Some(gateway_f60),
    )
  let html = draw(page, open)

  assert string.contains(html, "A person, You (another person), Mon 18:00 UTC")
  assert !string.contains(html, "A person You,")
  assert !string.contains(html, ">You<")
}

pub fn a_record_may_lack_a_position_and_a_time_and_says_when_cut_short_test() {
  let page =
    insights.Page(
      ..sample(),
      sources: sources_with(record(
        insights_feed.HarnessRole,
        None,
        None,
        insights_feed.Clipped,
      )),
    )
  let open = insights.State(..insights.initial(), open_card: Some(gateway_f60))
  let html = draw(page, open)

  assert string.contains(html, "Loom&#39;s records")
  assert string.contains(html, "This record was cut short.")
}

pub fn a_source_record_with_clipped_anything_but_no_is_cut_short_test() {
  let assert Ok(sources) =
    insights_feed.decode_sources(
      j.o([
        #("session", j.s("s-1")),
        #("id", j.s("f1")),
        #(
          "records",
          j.a([
            j.o([
              #("entry", j.s("e1")),
              #("by", j.s("agent")),
              #("text", j.s("t")),
              #("clipped", j.s("no")),
            ]),
            j.o([
              #("entry", j.s("e2")),
              #("by", j.s("agent")),
              #("text", j.s("t")),
              #("clipped", j.s("maybe")),
            ]),
            j.o([
              #("entry", j.s("e3")),
              #("by", j.s("agent")),
              #("text", j.s("t")),
            ]),
          ]),
        ),
      ]),
    )

  assert list.map(sources.records, fn(record) { record.clipped })
    == [insights_feed.Whole, insights_feed.Clipped, insights_feed.Clipped]
  assert list.all(sources.records, fn(record) {
    record.seq == None && record.at == None
  })
}

// --- the visible words -------------------------------------------------------------

pub fn a_new_card_says_new_in_plain_small_text_test() {
  let html = draw(sample(), insights.initial())

  assert string.contains(html, "<span class=\"insights-new\">New</span>")
}

pub fn s_budget_draws_its_reason_and_its_five_labels_test() {
  let only_budget =
    insights.State(
      ..insights.initial(),
      filter: insights.OneSession("s-budget"),
    )
  let html = draw(sample(), only_budget)

  assert string.contains(html, "Budget reached")
  list.each(["Result", "Event", "Progress", "Chose", "Corrected"], fn(word) {
    assert count_of(html, "<span class=\"insights-kind\">" <> word <> "</span>")
      == 1
  })
  assert count_of(html, "class=\"insights-kind\"") == 5
}

pub fn s_hidden_says_insights_off_and_neither_of_the_others_test() {
  // The filter leaves only s-hidden's card, so the other cards' words are not
  // on the page. The title does not depend on the filter.
  let only_hidden =
    insights.State(
      ..insights.initial(),
      filter: insights.OneSession("s-hidden"),
    )
  let html = draw(sample(), only_hidden)

  assert string.contains(html, "wallet-notes")
  assert string.contains(html, "Insights off")
  assert !string.contains(html, "Covers everything")
  assert !string.contains(html, "Not marked by you yet")

  assert count_of(draw(sample(), insights.initial()), "Not marked by you yet")
    == 1
  assert !string.contains(
    draw(sample(), insights.initial()),
    "Covers everything",
  )
}

fn button_insides(html: String) -> List(String) {
  list.map(list.drop(string.split(html, "<button"), 1), fn(rest) {
    case string.split(rest, "</button>") {
      [inside, ..] -> inside
      [] -> ""
    }
  })
}

pub fn a_cards_name_includes_its_text_or_its_quote_test() {
  let insides = button_insides(draw(sample(), insights.initial()))

  assert list.any(insides, fn(inside) {
    string.contains(inside, "Keep the backoff in the gateway")
  })
  assert list.any(insides, fn(inside) {
    string.contains(
      inside,
      "blocked pending the owner&#39;s approval for the write grant",
    )
  })
}

pub fn the_open_problems_not_shown_count_a_head_when_the_row_is_missing_test() {
  let rows =
    list.filter(j.sample_rows(), fn(row) {
      fixture.text(row, "session") != "s-index"
    })
  let plan = rule.plan(j.sample_with_rows(rows))

  // s-index's cards are not drawn, so its head says two open rows are left out.
  assert rule.strip(plan).left_out == 2
}

// --- versions 4 and 5 ---------------------------------------------------------

pub fn a_people_groups_key_is_its_place_and_never_a_principal_test() {
  let keys = keys_of(insights.view(sample(), insights.initial()))

  // s-review has the reader's group and two people of one name.
  assert list.contains(keys, "group/people/0")
  assert list.contains(keys, "group/people/1")
  assert list.contains(keys, "group/people/2")
  assert !list.any(keys, fn(key) { string.contains(key, "p-") })
  assert !list.any(keys, fn(key) { string.contains(key, "from/") })
  assert siblings_are_unique(insights.view(sample(), insights.initial()))
}

pub fn the_phone_menu_sends_a_key_checked_against_the_pages_sessions_test() {
  let html = draw(sample(), insights.initial())
  let plan = sample().plan

  assert string.contains(html, "value=\"all\"")
  assert string.contains(html, "value=\"session/s-index\"")
  assert !string.contains(html, "value=\"0\"")
  assert insights.menu_choice(plan, "all") == Some(insights.AllSessions)
  assert insights.menu_choice(plan, "session/s-index")
    == Some(insights.OneSession("s-index"))
  assert insights.menu_choice(plan, "session/s-docs")
    == Some(insights.OneSession("s-docs"))

  // A value that is not there, or the old position, names nothing.
  assert insights.menu_choice(plan, "session/s-gone") == None
  assert insights.menu_choice(plan, "2") == None
  assert insights.menu_choice(plan, "") == None
  assert insights.menu_choice(plan, "session/") == None
}

pub fn a_filter_for_a_session_the_page_does_not_have_changes_nothing_test() {
  let #(state, event) =
    insights.update(
      sample(),
      insights.initial(),
      insights.FilterChosen(insights.OneSession("s-gone")),
    )

  assert state == insights.initial()
  assert event == None
}

pub fn choosing_in_the_phone_menu_filters_to_that_session_test() {
  let model =
    simulated(sample())
    |> simulate.event(
      on: query.element(query.id("insights-filter-menu")),
      name: "change",
      data: [
        #("target", gjson.object([#("value", gjson.string("session/s-index"))])),
      ],
    )
    |> simulate.model

  assert model.filter == insights.OneSession("s-index")
}

pub fn a_name_of_only_spaces_is_no_name_test() {
  let blank =
    author(insights_feed.FromOther, insights_feed.PersonRole, Some("   "))

  assert rule.author_words(blank) == "Another person wrote"
}

pub fn a_group_of_a_person_whose_name_is_only_spaces_is_another_persons_test() {
  let card =
    j.card_json("c1", [
      #("group", j.s("people")),
      #("source", j.s("claim")),
      #("age", j.s("new")),
      #(
        "by",
        j.o([
          #("from", j.s("other")),
          #("role", j.s("person")),
          #("principal", j.s("p-x")),
          #("name", j.s("   ")),
          #("same", json.Null),
        ]),
      ),
    ])
  let assert [row] = j.rows_of([j.row_json("s-1", "current", [card], [])])
  let layout = rule.layout(row)

  assert list.map(layout.blocks, fn(block) { block.title })
    == ["From another person's messages"]
}

pub fn new_comes_after_the_kind_and_before_summary_test() {
  let html =
    draw(single(j.card_json("c1", [#("age", j.s("new"))])), insights.initial())
  let assert Ok(#(_, after_kind)) = string.split_once(html, "insights-kind")
  let assert Ok(#(between, _)) =
    string.split_once(after_kind, "insights-summary")

  assert string.contains(between, "insights-new")
}

pub fn a_failed_save_on_a_card_the_filter_hides_is_said_when_it_shows_test() {
  let #(saving, _) =
    insights.update(
      sample(),
      insights.initial(),
      insights.CardMarked(gateway_f60, insights_feed.Noise),
    )
  let hidden =
    step(
      sample(),
      saving,
      insights.FilterChosen(insights.OneSession("s-index")),
    )
  let answered =
    step(sample(), hidden, insights.SaveAnswered(gateway_f60, insights.Failed))
  let back =
    step(sample(), answered, insights.FilterChosen(insights.AllSessions))

  assert !string.contains(draw(sample(), answered), "The mark was not saved.")
  assert count_of(draw(sample(), back), "The mark was not saved.") == 1
}

pub fn an_idle_session_says_since_when_test() {
  let html = draw(sample(), insights.start(insights.NowOff, now))
  let idle = rule.Needs(..fixture.quiet("s-1"), run_at: Some(now))
  let running = rule.Needs(..idle, run: rule.Running)

  assert count_of(html, "Idle since Tue 12:20 UTC") == 1
  assert count_of(html, "Idle since Tue 08:40 UTC") == 1
  assert count_of(html, "Idle since Tue 09:30 UTC") == 1
  assert rule.state_words(now, idle) == "Idle since Tue 14:20 UTC"
  assert rule.state_words(now, rule.Needs(..idle, run_at: None)) == "Idle"
  assert rule.state_words(now, running) == "Running"

  let other =
    step(
      sample(),
      insights.start(insights.NowOff, now),
      insights.OtherToggled("s-unread"),
    )
  assert count_of(draw(sample(), other), "Idle since Sun 09:00 UTC") == 1
}
