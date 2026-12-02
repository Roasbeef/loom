//// The decoders of the Insights feed, held to the contract: a value they do not
//// know is a named default, one damaged card or entry never costs its
//// neighbours, and a row that lost something says so and cannot be marked.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{None, Some}
import insights_fixture as fixture
import session_view/insight/card
import web_view/insights_feed.{type Card, type Row}
import web_view/insights_rule as rule
import web_view/session_brief

fn s(text: String) -> JsonValue {
  json.String(text)
}

fn i(number: Int) -> JsonValue {
  json.Int(number)
}

fn o(fields: List(#(String, JsonValue))) -> JsonValue {
  json.Object(fields)
}

fn a(items: List(JsonValue)) -> JsonValue {
  json.Array(items)
}

/// A good card, with the fields a test changes replaced.
fn card_json(changes: List(#(String, JsonValue))) -> JsonValue {
  let base = [
    #("id", s("c1")),
    #("group", s("where")),
    #("kind", s("status")),
    #("seq", i(5)),
    #("at", i(50)),
    #("age", s("new")),
    #("source", s("brief")),
    #("text", s("Words.")),
    #("quote", json.Null),
    #("by", json.Null),
    #("refs", a([])),
    #("changed", s("no")),
    #("my_mark", json.Null),
    #("clipped", a([])),
  ]
  o(list.append(
    changes,
    list.filter(base, fn(pair) {
      !list.any(changes, fn(change) { change.0 == pair.0 })
    }),
  ))
}

fn row_json(
  cards: List(JsonValue),
  left: List(JsonValue),
  status: String,
) -> JsonValue {
  o([
    #("session", s("s-1")),
    #("status", s(status)),
    #("view", s("1.1.1.n")),
    #("covers_to", o([#("seq", i(9)), #("at", i(90))])),
    #("mark", json.Null),
    #("mark_to", o([#("seq", i(9)), #("brief", i(2)), #("at", i(90))])),
    #("cards", a(cards)),
    #("left", a(left)),
  ])
}

fn rows_of(rows: List(JsonValue)) -> insights_feed.Rows {
  let assert Ok(rows) = insights_feed.decode_rows(o([#("rows", a(rows))]))
  rows
}

fn only_row(value: JsonValue) -> Row {
  let assert [row] = rows_of([value]).rows
  row
}

fn card_of(changes: List(#(String, JsonValue))) -> Card {
  let assert [card] =
    only_row(row_json([card_json(changes)], [], "current")).cards
  card
}

pub fn the_sample_decodes_every_head_and_row_test() {
  let context = fixture.context()

  assert list.length(context.heads) == 10
  assert list.length(context.rows) == 5
  let assert [gateway, index, review, budget, parser] = context.rows
  assert list.map([gateway, index, review, budget, parser], fn(row) {
      list.length(row.cards)
    })
    == [9, 4, 6, 5, 3]
  assert list.all(context.rows, fn(row) {
    row.completeness == insights_feed.Complete
  })
  assert index.left == [insights_feed.Left(insights_feed.InResults, None, 3, 1)]
  let assert [entry] = budget.left
  assert entry.group == insights_feed.InPeople
  assert entry.cards == 1
  assert entry.open == 0
  let assert Some(by) = entry.by
  assert by.from == insights_feed.FromReader
}

pub fn a_reply_that_is_not_the_shape_is_an_error_test() {
  assert insights_feed.decode_heads(json.Null) == Error(Nil)
  assert insights_feed.decode_rows(a([])) == Error(Nil)
  assert insights_feed.decode_rows(o([#("rows", s("x"))])) == Error(Nil)
}

pub fn an_unknown_status_is_not_read_and_has_no_cards_test() {
  let row = only_row(row_json([card_json([])], [], "a-later-status"))

  assert row.status == insights_feed.NotRead
  assert row.cards == []
}

pub fn every_known_status_is_read_test() {
  let words = [
    #("current", insights_feed.Current),
    #("behind", insights_feed.Behind),
    #("working", insights_feed.Working),
    #("off", insights_feed.Off),
    #("no_route", insights_feed.NoRoute),
    #("consent", insights_feed.Consent),
    #("budget", insights_feed.Budget),
    #("limit", insights_feed.Limit),
    #("failed", insights_feed.Failed),
    #("too_large", insights_feed.TooLarge),
    #("not_read", insights_feed.NotRead),
  ]

  list.each(words, fn(pair) {
    assert only_row(row_json([], [], pair.0)).status == pair.1
  })
}

pub fn an_unknown_group_is_other_test() {
  assert card_of([#("group", s("a-later-group"))]).group
    == insights_feed.InOther
  assert card_of([#("group", s("people"))]).group == insights_feed.InPeople
}

pub fn an_unknown_kind_is_a_note_test() {
  assert card_of([#("kind", s("a-later-kind"))]).kind == insights_feed.Note
  assert card_of([#("kind", s("ruled_out"))]).kind
    == insights_feed.Known(card.RuledOut)
  assert card_of([#("kind", s("gap"))]).kind
    == insights_feed.Known(card.CouldNotBeRead)
  assert card_of([#("kind", s("count"))]).kind
    == insights_feed.Known(card.Counted)
  assert card_of([#("kind", s("waiting"))]).kind
    == insights_feed.Known(card.MayBeWaiting)
}

pub fn an_unknown_source_has_no_sources_to_open_test() {
  assert card_of([#("source", s("a-later-source"))]).source
    == insights_feed.NoSource
  assert card_of([#("source", s("quote"))]).source == insights_feed.FromQuote
}

pub fn an_unknown_age_is_unmarked_test() {
  assert card_of([#("age", s("a-later-age"))]).age == card.Unmarked
  assert card_of([#("age", s("before"))]).age == card.Before
}

pub fn an_unknown_author_is_another_source_test() {
  let by = fn(from, role) {
    o([
      #("from", s(from)),
      #("role", s(role)),
      #("principal", json.Null),
      #("name", json.Null),
      #("same", json.Null),
    ])
  }
  let author = fn(from, role) {
    let assert Some(author) = card_of([#("by", by(from, role))]).by
    author
  }

  assert author("a-later-from", "person").from == insights_feed.FromOther
  assert author("reader", "person").from == insights_feed.FromReader
  assert author("other", "a-later-role").role == insights_feed.UnknownRole
  assert author("other", "subagent").role == insights_feed.SubagentRole
}

pub fn the_authors_name_and_number_are_kept_test() {
  let by =
    o([
      #("from", s("other")),
      #("role", s("person")),
      #("principal", s("p-1")),
      #("name", s("Alex")),
      #("same", o([#("number", i(1)), #("of", i(2))])),
    ])
  let assert Some(author) = card_of([#("by", by)]).by

  assert author.principal == Some("p-1")
  assert author.same == Some(insights_feed.Same(1, 2))
  let assert Some(name) = author.name
  assert session_brief.untrusted_text(name) == "Alex"
}

pub fn a_line_mark_is_read_and_an_unknown_one_is_none_test() {
  assert card_of([#("my_mark", s("useful"))]).mark == Some(insights_feed.Useful)
  assert card_of([#("my_mark", s("wrong"))]).mark == Some(insights_feed.Wrong)
  assert card_of([#("my_mark", s("a-later-mark"))]).mark == None
}

pub fn clipped_texts_are_kept_and_unknown_ones_are_dropped_test() {
  let drawn = fn(names) {
    rule.clip_words(card_of([#("clipped", a(names))]).clipped)
  }

  assert drawn([s("open_text"), s("a-later-text")])
    == ["The text was cut short."]
  assert drawn([s("quote_text")]) == ["The quote was cut short."]
  assert drawn([s("quote_text"), s("line_text"), s("zzz")])
    == ["The quote was cut short.", "The text was cut short."]
}

pub fn an_unknown_newer_is_at_least_and_a_stopped_head_keeps_its_word_test() {
  let head = fn(newer) {
    let assert Ok(heads) =
      insights_feed.decode_heads(
        o([
          #(
            "heads",
            a([
              o([
                #("session", s("s-1")),
                #("status", s("failed")),
                #("newer", s(newer)),
                #("newer_records", i(3)),
              ]),
            ]),
          ),
        ]),
      )
    let assert [head] = heads.heads
    head
  }

  assert head("a-later-newer").newer == insights_feed.AtLeast
  assert head("exact").newer == insights_feed.Exact
  assert head("at_least").newer == insights_feed.AtLeast
}

pub fn text_is_untrusted_and_unchanged_test() {
  let context = fixture.context()
  let assert [_, _, _, _, parser] = context.rows
  let assert [hostile, ..] = parser.cards

  assert session_brief.untrusted_text(hostile.text)
    == "<img src=x onerror=alert(1)> **This must be drawn as plain text**, [not a link](https://example.com)."
}

pub fn an_answer_keeps_its_leading_spaces_test() {
  let context = fixture.context()
  let assert [gateway, ..] = context.rows
  let assert Ok(answer) =
    list.find(gateway.cards, fn(card) { card.id == "a:ask-sample-01" })

  assert session_brief.untrusted_text(answer.text)
    == "1. Should the fix cover streaming replies too?\n   Yes"
}

pub fn a_damaged_card_is_skipped_and_its_neighbours_kept_test() {
  let row =
    only_row(row_json(
      [
        card_json([#("id", s("first"))]),
        card_json([#("text", i(4))]),
        card_json([#("id", s("last"))]),
      ],
      [],
      "current",
    ))

  assert list.map(row.cards, fn(card) { card.id }) == ["first", "last"]
  assert row.completeness == insights_feed.Incomplete
}

pub fn a_card_without_an_id_is_damaged_test() {
  let row =
    only_row(row_json([o([#("text", s("x"))]), card_json([])], [], "current"))

  assert list.length(row.cards) == 1
  assert row.completeness == insights_feed.Incomplete
}

pub fn a_damaged_left_entry_makes_the_row_incomplete_and_keeps_the_others_test() {
  let good =
    o([
      #("group", s("results")),
      #("by", json.Null),
      #("cards", i(2)),
      #("open", i(1)),
    ])
  let bad = o([#("group", s("results")), #("cards", s("two"))])
  let row = only_row(row_json([card_json([])], [bad, good, bad], "current"))

  assert row.left == [insights_feed.Left(insights_feed.InResults, None, 2, 1)]
  assert row.completeness == insights_feed.Incomplete
}

pub fn a_row_with_no_left_list_is_incomplete_test() {
  let value =
    o([
      #("session", s("s-1")),
      #("status", s("current")),
      #("view", s("v")),
      #("cards", a([card_json([])])),
    ])

  assert only_row(value).completeness == insights_feed.Incomplete
}

pub fn a_row_whose_cards_are_not_a_list_is_incomplete_test() {
  let value =
    o([
      #("session", s("s-1")),
      #("status", s("current")),
      #("view", s("v")),
      #("cards", s("nope")),
      #("left", a([])),
    ])
  let row = only_row(value)

  assert row.cards == []
  assert row.completeness == insights_feed.Incomplete
}

pub fn a_damaged_row_is_skipped_and_counted_test() {
  let good = row_json([card_json([])], [], "current")
  let rows = rows_of([o([#("status", s("current"))]), good, i(3)])

  assert list.length(rows.rows) == 1
  assert rows.unread == 2
}

pub fn a_row_that_lost_a_card_still_has_its_head_new_count_test() {
  let assert Ok(heads) =
    insights_feed.decode_heads(
      o([
        #(
          "heads",
          a([
            o([
              #("session", s("s-1")),
              #("status", s("current")),
              #("new_cards", i(4)),
              #("mark", o([#("seq", i(1)), #("brief", i(1)), #("at", i(5))])),
            ]),
            o([#("status", s("current"))]),
          ]),
        ),
      ]),
    )

  assert heads.unread == 1
  let assert [head] = heads.heads
  assert head.new_cards == Some(4)
}

pub fn a_missing_or_wrong_type_status_is_kept_as_not_read_test() {
  let heads = [
    o([#("session", s("s-1"))]),
    o([#("session", s("s-1")), #("status", i(3))]),
  ]
  let assert Ok(read) = insights_feed.decode_heads(o([#("heads", a(heads))]))

  assert read.unread == 0
  assert list.map(read.heads, fn(head) { head.status })
    == [insights_feed.NotRead, insights_feed.NotRead]

  // A row is kept the same way, and has no cards.
  let row = fn(status) {
    o(
      list.append(status, [
        #("session", s("s-1")),
        #("view", s("v")),
        #("cards", a([card_json([])])),
        #("left", a([])),
      ]),
    )
  }
  let rows = rows_of([row([]), row([#("status", i(3))])])

  assert rows.unread == 0
  assert list.map(rows.rows, fn(row) { #(row.status, row.cards) })
    == [#(insights_feed.NotRead, []), #(insights_feed.NotRead, [])]
}

pub fn a_row_with_a_mark_to_keeps_it_whole_test() {
  let row = only_row(row_json([], [], "current"))

  assert row.mark_to == Some(insights_feed.Mark(9, 2, 90))
  assert row.mark == None
  assert row.view == "1.1.1.n"
}

pub fn source_records_decode_with_their_authors_test() {
  let assert [gateway, index] = fixture.sources()

  assert gateway.session == "s-gateway"
  assert gateway.id == "f60"
  let assert [record] = gateway.records
  assert record.by == insights_feed.AgentRole
  assert record.seq == Some(7120)
  assert record.clipped == insights_feed.Whole
  assert session_brief.untrusted_text(record.text)
    == "the scripted provider returns 429 twice, then succeeds"
  let assert [other] = index.records
  assert other.by == insights_feed.AgentRole
  assert other.name == None
}

pub fn a_damaged_source_record_is_skipped_test() {
  let good =
    o([
      #("entry", s("e1")),
      #("seq", i(1)),
      #("at", i(2)),
      #("by", s("a-later-role")),
      #("name", json.Null),
      #("text", s("t")),
      #("clipped", s("yes")),
    ])
  let assert Ok(sources) =
    insights_feed.decode_sources(
      o([
        #("session", s("s-1")),
        #("id", s("f1")),
        #("records", a([o([#("entry", s("e0"))]), good])),
      ]),
    )
  let assert [record] = sources.records

  assert record.by == insights_feed.UnknownRole
  assert record.clipped == insights_feed.Clipped
  assert sources.unread == 1
}
