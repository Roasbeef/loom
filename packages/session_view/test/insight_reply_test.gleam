//// The reply encoders: the words of each table, the exact text of a head, a
//// card and a source record, the bounds of protocol-change/135 section 7, and
//// the rule that a press never marks past a card that was not sent.

import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_reply_support as support
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/reply

fn text_of(value: json.JsonValue) -> String {
  json.to_string(value)
}

// The 20 kinds, each with the word of section 7 and the addendum.
pub fn kind_words_test() {
  let table = [
    #(card.Status, "status"),
    #(card.Decision, "decision"),
    #(card.Outcome, "result"),
    #(card.Change, "change"),
    #(card.Milestone, "milestone"),
    #(card.Event, "event"),
    #(card.Progress, "progress"),
    #(card.Blocker, "blocker"),
    #(card.Caveat, "caveat"),
    #(card.Settled, "settled"),
    #(card.Asked, "asked"),
    #(card.Chose, "chose"),
    #(card.Approved, "approved"),
    #(card.Limited, "limited"),
    #(card.RuledOut, "ruled_out"),
    #(card.Corrected, "corrected"),
    #(card.Answered, "answered"),
    #(card.CouldNotBeRead, "gap"),
    #(card.Counted, "count"),
    #(card.MayBeWaiting, "waiting"),
  ]

  assert list.length(table) == 20
  assert list.map(table, fn(pair) { reply.kind_word(pair.0) })
    == list.map(table, fn(pair) { pair.1 })
}

pub fn group_and_status_words_test() {
  assert reply.group_word(card.WaitingOnYou) == "waiting"
  assert reply.group_word(card.WhereItStands) == "where"
  assert reply.group_word(card.ResultsAndCaveats) == "results"
  assert reply.group_word(card.AgentChoices) == "choices"
  assert reply.group_word(card.CorrectionsAndChanges) == "changes"
  assert reply.group_word(card.FromMessages(card.Reader)) == "people"
  assert reply.group_word(card.CountedByLoom) == "counted"

  let statuses = [
    #(reply.Current, "current"),
    #(reply.Behind, "behind"),
    #(reply.Working, "working"),
    #(reply.Off, "off"),
    #(reply.NoRoute, "no_route"),
    #(reply.Consent, "consent"),
    #(reply.Budget, "budget"),
    #(reply.Limit, "limit"),
    #(reply.Failed, "failed"),
    #(reply.TooLarge, "too_large"),
    #(reply.NotRead, "not_read"),
  ]

  assert list.map(statuses, fn(pair) { reply.status_word(pair.0) })
    == list.map(statuses, fn(pair) { pair.1 })
}

pub fn head_text_test() {
  let head =
    reply.Head(
      "s1",
      reply.Behind,
      Some(reply.Stamp(7312, 1_790_000_000_000)),
      14,
      reply.Exact,
      1_790_000_000_000,
      1_790_000_000_000,
      Some(reply.Mark(7204, 11, 1_789_990_000_000)),
      Some(3),
      Some(1_789_999_000_000),
      2,
      reply.WaitYes,
      0,
    )

  assert text_of(reply.head_json(head))
    == "{\"session\":\"s1\",\"status\":\"behind\",\"covers_to\":{\"seq\":7312,\"at\":1790000000000},\"newer_records\":14,\"newer\":\"exact\",\"records_at\":1790000000000,\"written_at\":1790000000000,\"mark\":{\"seq\":7204,\"brief\":11,\"at\":1789990000000},\"new_cards\":3,\"newest_card_at\":1789999000000,\"open_rows\":2,\"may_wait\":\"yes\",\"gaps\":0}"
}

// With no valid mark there is no count, and the head says null, never zero.
pub fn head_without_a_mark_has_null_counts_test() {
  let head =
    reply.Head(
      "s1",
      reply.NotRead,
      None,
      0,
      reply.AtLeast,
      0,
      0,
      None,
      None,
      None,
      0,
      reply.WaitNo,
      0,
    )
  let text = text_of(reply.head_json(head))

  assert string.contains(text, "\"mark\":null,\"new_cards\":null")
  assert string.contains(text, "\"newest_card_at\":null")
}

pub fn a_line_card_text_test() {
  let one =
    support.line(7290, brief.Results, 2, card.Milestone, "Tests passed.")
  let shown =
    reply.Shown(one, reply.Extras(None, [card.FactRef(41)], Some(reply.Useful)))

  assert text_of(reply.shown_json(shown))
    == "{\"id\":\"b4.r2\",\"group\":\"results\",\"kind\":\"milestone\",\"seq\":7290,\"at\":8290,\"age\":\"new\",\"source\":\"brief\",\"text\":\"Tests passed.\",\"quote\":null,\"by\":null,\"refs\":[\"f41\"],\"changed\":\"no\",\"my_mark\":\"useful\",\"clipped\":[]}"
}

// A withheld row sends no model text, and its author is never the reader.
pub fn a_waiting_card_has_no_text_and_no_reader_test() {
  let one =
    support.waiting(
      10,
      12,
      "wait for the owner",
      fact.ByPerson("You", "p-reader"),
    )
  let shown = reply.Shown(one, support.plain(one))
  let text = text_of(reply.shown_json(shown))

  assert string.contains(text, "\"text\":\"\"")
  assert string.contains(text, "\"quote\":\"wait for the owner\"")
  assert string.contains(text, "\"from\":\"other\"")
  assert string.contains(text, "\"source\":\"quote\"")
}

pub fn the_reader_is_the_reader_whatever_the_name_test() {
  let mine =
    support.claim(5, 3, fact.Limited, card.Reader, "limited it", "do 1")
  let theirs =
    support.claim(
      6,
      4,
      fact.Approved,
      card.Person("p-you", "You", card.Distinct),
      "approved it",
      "ok",
    )

  assert reply.by_of(mine, support.reader())
    == Some(reply.By(
      reply.FromReader,
      reply.PersonRole,
      Some("p-reader"),
      Some("You"),
      card.Distinct,
    ))
  assert reply.by_of(theirs, support.reader())
    == Some(reply.By(
      reply.FromOther,
      reply.PersonRole,
      Some("p-you"),
      Some("You"),
      card.Distinct,
    ))
}

pub fn only_cards_that_name_an_author_have_one_test() {
  let some_line = support.line(1, brief.Where, 0, card.Status, "x")
  let a_gap = support.gap(1, 2)
  let a_count = support.count(card.FailedResponses, 3)
  let open = support.open_row(3, 9, "x", "q")

  assert reply.by_of(some_line, support.reader()) == None
  assert reply.by_of(a_gap, support.reader()) == None
  assert reply.by_of(a_count, support.reader()) == None
  assert reply.by_of(open, support.reader()) == None
}

pub fn a_count_has_no_position_and_is_unmarked_test() {
  let one = support.count(card.FailedResponses, 12)
  let text = text_of(reply.shown_json(reply.Shown(one, support.plain(one))))

  assert string.contains(text, "\"id\":\"h:failed\"")
  assert string.contains(text, "\"seq\":null,\"at\":null,\"age\":\"unmarked\"")
  assert string.contains(text, "\"source\":\"harness\"")
  assert string.contains(text, "12 model responses failed.")
}

// A settled line is a result-group line of kind `settled`, from the brief, and
// it is not an open problem.
pub fn a_settled_line_test() {
  let one = support.line(10, brief.Open, 1, card.Settled, "Done now.")
  let text = text_of(reply.shown_json(reply.Shown(one, support.plain(one))))

  assert string.contains(text, "\"group\":\"results\",\"kind\":\"settled\"")
  assert string.contains(text, "\"source\":\"brief\"")
  assert card.pressing(one) == card.Calm
}

pub fn refs_are_cut_to_four_test() {
  let one = support.line(10, brief.Where, 0, card.Status, "x")
  let refs = [
    card.FactRef(1),
    card.FactRef(2),
    card.FactRef(3),
    card.FactRef(4),
    card.FactRef(5),
  ]
  let text =
    text_of(reply.shown_json(reply.Shown(one, reply.Extras(None, refs, None))))

  assert string.contains(text, "\"refs\":[\"f1\",\"f2\",\"f3\",\"f4\"]")
}

pub fn lists_over_their_bound_are_refused_test() {
  let head =
    reply.Head(
      "s1",
      reply.Off,
      None,
      0,
      reply.Exact,
      0,
      0,
      None,
      None,
      None,
      0,
      reply.WaitNo,
      0,
    )
  let row = reply.Row("s1", reply.Off, "v", None, None, None, [], [], None)
  let record =
    reply.Record("e1", None, None, reply.AgentRole, None, "x", reply.Complete)

  assert reply.heads_json(list.repeat(head, 25)) == Error(reply.TooMany(24))
  assert reply.rows_json(list.repeat(row, 9)) == Error(reply.TooMany(8))
  assert reply.source_json(reply.Sources("s1", "f1", list.repeat(record, 6)))
    == Error(reply.TooMany(5))

  let assert Ok(_) = reply.heads_json(list.repeat(head, 24))
  let assert Ok(_) = reply.rows_json(list.repeat(row, 8))
  let assert Ok(_) =
    reply.source_json(reply.Sources("s1", "f1", list.repeat(record, 5)))
}

// A record's text over 1,600 bytes is cut and says so, and one that fits keeps
// the word it came with.
pub fn a_source_text_is_cut_and_says_so_test() {
  let long =
    reply.Record(
      "e1",
      Some(1),
      Some(2),
      reply.ToolRole,
      None,
      support.long(2000),
      reply.Complete,
    )
  let kept =
    reply.Record("e2", None, None, reply.AgentRole, None, "short", reply.Cut)
  let assert Ok(json.Object(fields)) =
    reply.source_json(reply.Sources("s1", "f1", [long, kept]))
  let assert Ok(json.Array([first, second])) = list.key_find(fields, "records")
  let assert json.Object(first_fields) = first
  let assert Ok(json.String(words)) = list.key_find(first_fields, "text")

  assert reply.text_size(words) <= 1600
  assert string.ends_with(words, "…")
  assert list.key_find(first_fields, "clipped") == Ok(json.String("yes"))

  let assert json.Object(second_fields) = second

  assert list.key_find(second_fields, "text") == Ok(json.String("short"))
  assert list.key_find(second_fields, "clipped") == Ok(json.String("yes"))
}

pub fn text_size_counts_escapes_test() {
  assert reply.text_size("ab") == 2
  assert reply.text_size("a\nb") == 4
  assert reply.text_size("a\"b") == 4
  assert reply.text_size("é") == 2
}

// Everything fits: nothing is left out and a press may mark the covered point.
pub fn a_row_that_fits_has_mark_to_test() {
  let cards = [
    support.line(300, brief.Where, 0, card.Status, "Where."),
    support.claim(400, 1, fact.Asked, card.Reader, "asked", "go"),
  ]
  let row = reply.build_row(support.given(cards, mark.NoMark))

  assert list.length(row.cards) == 2
  assert row.left == []
  assert row.mark_to == Some(reply.Mark(500, 6, 5000))
  assert row.covers_to == Some(reply.Stamp(500, 5000))
}

// A view with no brief covers nothing, so nothing can be marked.
pub fn no_brief_means_no_mark_to_test() {
  let built =
    card.Built(..support.built([], mark.NoMark), covers: None, number: None)
  let given = reply.Given(..support.given([], mark.NoMark), built:)

  assert reply.build_row(given).mark_to == None
  assert reply.build_row(given).covers_to == None
}

fn crowd(count: Int) -> List(card.Card) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) {
    let n = index + 1

    support.line(100 + n, brief.Results, n, card.Milestone, support.long(1500))
  })
}

// Cards that do not fit leave the row, each is counted in `left`, and the row
// stays within its limit.
pub fn a_row_is_cut_at_seven_thousand_bytes_test() {
  let cards = crowd(12)
  let row = reply.build_row(support.given(cards, mark.NoMark))

  assert reply.row_size(row) <= 7000
  assert list.length(row.cards) < 12
  assert list.length(row.cards) >= 1

  let counted = list.fold(row.left, 0, fn(sum, entry) { sum + entry.cards })

  assert list.length(row.cards) + counted == 12
}

// A press must not pass a card that was not sent: with no valid mark every line
// of the brief is at risk, so a line that left withholds `mark_to`.
pub fn mark_to_is_withheld_when_a_card_was_left_out_test() {
  let row = reply.build_row(support.given(crowd(12), mark.NoMark))

  assert row.mark_to == None
  assert row.covers_to == Some(reply.Stamp(500, 5000))
}

// With a valid mark, a card the mark already passed may leave without
// withholding it. Only cards in the span the press covers are at risk.
pub fn an_old_card_may_leave_without_withholding_mark_to_test() {
  let old =
    list.repeat(Nil, 12)
    |> list.index_map(fn(_, index) {
      let n = index + 1

      support.dated(
        10 + n,
        card.Before,
        card.LineCard(
          card.Milestone,
          4,
          brief.Results,
          n,
          support.long(1500),
          support.current(),
          1,
        ),
      )
    })
  let newer = [support.claim(400, 1, fact.Asked, card.Reader, "asked", "go")]
  let place = mark.Marked(mark.Mark(300, 6))
  let row = reply.build_row(support.given(list.append(old, newer), place))

  assert list.length(row.cards) < 13
  assert row.mark_to == Some(reply.Mark(500, 6, 5000))
}

// Cards left out are counted for each group, and for each person in `people`,
// and an open problem is counted among them; a gap and a settled line are not.
pub fn left_counts_each_group_and_person_test() {
  let big = support.long(1500)
  let cards = [
    support.waiting(10, 1, big, fact.ByAgent),
    support.line(20, brief.Where, 0, card.Status, big),
    support.open_row(30, 2, big, big),
    support.line(40, brief.Open, 1, card.Settled, big),
    support.claim(50, 1, fact.Asked, card.Reader, big, big),
    support.claim(60, 2, fact.Approved, support.alex(1, 2), big, big),
    support.claim(70, 3, fact.Approved, support.alex(2, 2), big, big),
    support.gap(1, 80),
  ]
  let row = reply.build_row(support.given(cards, mark.NoMark))
  // Every group lost something, since the cards are far past the limit.
  assert list.length(row.cards)
    + list.fold(row.left, 0, fn(s, e) { s + e.cards })
    == 8
  assert list.all(row.left, fn(e) { e.open <= e.cards })

  // The people groups name their person, and the others name nobody.
  assert list.all(row.left, fn(e) {
    case e.group {
      card.FromMessages(..) -> option.is_some(e.by)
      card.WaitingOnYou
      | card.WhereItStands
      | card.ResultsAndCaveats
      | card.AgentChoices
      | card.CorrectionsAndChanges
      | card.CountedByLoom -> option.is_none(e.by)
    }
  })

  // One entry for each group that lost cards, and for each person.
  assert list.length(list.unique(list.map(row.left, fn(e) { e.group })))
    == list.length(row.left)
}

// The proof of 135 section 7 for a row, redone for `by`. The largest card is an
// open row of three texts of 1,600 bytes with a settlement sentence, written by
// a person with a name of 160 bytes and a principal of 128, with four
// references. It is under 5,800 bytes, and with a row's fixed fields (302 bytes
// with the widest marks) it is under 7,000, so one card always fits and no card
// is dropped for its own size.
pub fn the_largest_card_fits_a_row_test() {
  let name = string.repeat("n", reply.name_bytes)
  let principal = string.repeat("p", reply.principal_bytes)
  let by =
    reply.By(
      reply.FromOther,
      reply.PersonRole,
      Some(principal),
      Some(name),
      card.Numbered(12, 12),
    )
  let one =
    support.dated(
      400,
      card.New,
      card.OpenCard(
        900_000,
        input.OpenCaveat,
        support.long(1600),
        Some(support.long(1600)),
        support.long(1600),
        input.SettlementCorrected(900_001, 900_002),
        None,
      ),
    )
  let refs = [
    card.FactRef(900_001),
    card.FactRef(900_002),
    card.FactRef(900_003),
    card.FactRef(900_004),
  ]
  let extras = reply.Extras(Some(by), refs, None)
  let given =
    reply.Given(..support.given([one], mark.NoMark), extras: fn(_) { extras })
  let row = reply.build_row(given)
  let card_bytes =
    string.byte_size(text_of(reply.shown_json(reply.Shown(one, extras))))

  assert list.length(row.cards) == 1
  assert row.left == []
  assert card_bytes < 5800
  assert reply.row_size(row) <= 7000
  assert reply.row_size(row) - card_bytes < 800
}

// A name longer than the limit is not cut. A card it makes too big for its row
// is left out and counted, so nothing is hidden.
pub fn a_card_too_big_for_its_row_is_counted_test() {
  let name = string.repeat("n", 9000)
  let one =
    support.claim(
      400,
      1,
      fact.Asked,
      card.Person("p-big", name, card.Distinct),
      "asked",
      "go",
    )
  let row = reply.build_row(support.given([one], mark.NoMark))

  assert row.cards == []
  assert list.length(row.left) == 1
}

// The sizes of every reply, from the limits of 135: a head is under 600 bytes,
// 24 heads under 14,400; 8 full rows are under 56,000 plus an envelope of 300;
// a reply of sources is under 10,000.
pub fn the_size_table_test() {
  let id = string.repeat("s", 64)
  let head =
    reply.Head(
      id,
      reply.TooLarge,
      Some(reply.Stamp(9_999_999_999, 1_790_000_000_000)),
      9_999_999_999,
      reply.AtLeast,
      1_790_000_000_000,
      1_790_000_000_000,
      Some(reply.Mark(9_999_999_999, 99_999, 1_790_000_000_000)),
      Some(99_999),
      Some(1_790_000_000_000),
      99_999,
      reply.WaitYes,
      99_999,
    )
  let one_head = string.byte_size(text_of(reply.head_json(head)))

  assert one_head <= 600
  assert one_head * 24 <= 14_400

  let record =
    reply.Record(
      string.repeat("e", 64),
      Some(9_999_999_999),
      Some(1_790_000_000_000),
      reply.SubagentRole,
      Some(string.repeat("n", 160)),
      support.long(1600),
      reply.Cut,
    )
  let source = reply.Sources(id, string.repeat("f", 64), list.repeat(record, 5))
  let assert Ok(value) = reply.source_json(source)

  assert string.byte_size(text_of(value)) <= 10_000
}

// A row carries `mark_reset` only when a rewind reset the reader's mark, and
// the member is absent otherwise (protocol-change/135, section 7).
pub fn mark_reset_is_written_only_for_a_rewind_test() {
  let plain = reply.Row("s1", reply.Off, "v", None, None, None, [], [], None)
  let rewound = reply.Row(..plain, reset: Some(reply.Rewind))

  assert !string.contains(json.to_string(reply.row_json(plain)), "mark_reset")
  assert string.contains(
    json.to_string(reply.row_json(rewound)),
    "\"mark_reset\":\"rewind\"",
  )
}
