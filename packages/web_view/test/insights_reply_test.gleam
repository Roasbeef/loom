//// The replies that `session_view/insight/reply` writes, read back by the
//// page's own decoders (`web_view/insights_feed`), and the golden files the
//// desktop decodes. Each reply of every kind, status, group, `by`, `left` and
//// `clipped` shape must decode with nothing unread and no damage, to the values
//// that were sent. The golden files are pinned byte for byte, so a change to an
//// encoder cannot reach the desktop without the files changing in the same
//// commit.

import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_reply_fixture as fixture
import qcheck
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/reply
import simplifile
import web_view/insights_feed

const golden_dir = "../session_view/test/golden/"

/// A reply decoded: the rows of `{"rows":[...]}`.
fn read_rows(value: JsonValue) -> insights_feed.Rows {
  let assert Ok(rows) = insights_feed.decode_rows(value) as "rows decode"

  rows
}

fn sent(result: Result(JsonValue, reply.Refusal)) -> JsonValue {
  let assert Ok(value) = result as "the reply is within its bounds"

  value
}

/// The cards of a row of these entries, as they are sent.
fn shown(entries: List(fixture.Entry)) -> List(reply.Shown) {
  list.map(entries, fn(entry) { reply.Shown(entry.card, entry.extras) })
}

/// What a page must read for these entries.
fn expected(entries: List(fixture.Entry)) -> List(insights_feed.Card) {
  list.map(entries, fn(entry) {
    fixture.expected_card(
      entry,
      fixture.id_of(entry.card),
      fixture.group(card.group(entry.card)),
      insights_feed.Known(card.kind(entry.card)),
      fixture.source(entry.card),
    )
  })
}

fn the_row(
  status: reply.Status,
  entries: List(fixture.Entry),
  left: List(reply.Left),
) -> reply.Row {
  reply.Row(
    session: "s-all",
    status:,
    view: "1.1.5.sample",
    covers_to: Some(reply.Stamp(500, 5000)),
    mark: Some(reply.Mark(300, 4, 3000)),
    mark_to: Some(reply.Mark(500, 6, 5000)),
    cards: shown(entries),
    left:,
    reset: None,
  )
}

pub fn every_kind_decodes_with_nothing_lost_test() {
  let entries = fixture.every_kind()
  let rows =
    read_rows(sent(reply.rows_json([the_row(reply.Behind, entries, [])])))
  let assert [row] = rows.rows

  assert rows.unread == 0
  assert row.damage == []
  assert row.completeness == insights_feed.Complete
  assert row.cards == expected(entries)
  assert list.length(row.cards) == 21

  // One kind is sent twice (a caveat line and an open caveat), so 21 cards
  // make the 20 kinds.
  assert list.length(
      list.unique(list.map(entries, fn(entry) { card.kind(entry.card) })),
    )
    == 20
}

pub fn every_status_decodes_test() {
  let entries = fixture.every_kind()

  list.each(fixture.statuses(), fn(status) {
    let rows = read_rows(sent(reply.rows_json([the_row(status, entries, [])])))
    let assert [row] = rows.rows

    assert row.status == fixture.status(status)
    assert row.damage == []
  })
}

// A row of a status the page does not read has no cards, whatever was sent.
pub fn a_row_that_is_not_read_has_no_cards_test() {
  let rows =
    read_rows(
      sent(reply.rows_json([the_row(reply.NotRead, fixture.every_kind(), [])])),
    )
  let assert [row] = rows.rows

  assert row.cards == []
  assert row.status == insights_feed.NotRead
}

pub fn the_marks_and_points_decode_test() {
  let rows = read_rows(sent(reply.rows_json([the_row(reply.Behind, [], [])])))
  let assert [row] = rows.rows

  assert row.view == "1.1.5.sample"
  assert row.covers_to == Some(insights_feed.Stamp(500, 5000))
  assert row.mark == Some(insights_feed.Mark(300, 4, 3000))
  assert row.mark_to == Some(insights_feed.Mark(500, 6, 5000))
}

pub fn a_withheld_mark_to_decodes_as_none_test() {
  let row =
    reply.Row(..the_row(reply.Behind, [], []), mark_to: None, mark: None)
  let rows = read_rows(sent(reply.rows_json([row])))
  let assert [decoded] = rows.rows

  assert decoded.mark_to == None
  assert decoded.mark == None
  assert decoded.damage == []
}

fn reader_by() -> reply.By {
  reply.By(
    reply.FromReader,
    reply.PersonRole,
    Some("p-reader"),
    Some("You"),
    card.Distinct,
  )
}

fn alex_by() -> reply.By {
  reply.By(
    reply.FromOther,
    reply.PersonRole,
    Some("p-alex-1"),
    Some("Alex"),
    card.Numbered(1, 2),
  )
}

fn nameless_by() -> reply.By {
  reply.By(reply.FromOther, reply.PersonRole, None, None, card.Distinct)
}

// Every shape of `left`: a group, a person in `people` and the reader, the
// people with no principal, and entries with and without open problems.
pub fn every_left_shape_decodes_test() {
  let left = [
    reply.Left(card.WaitingOnYou, None, 2, 2),
    reply.Left(card.WhereItStands, None, 1, 0),
    reply.Left(card.ResultsAndCaveats, None, 3, 1),
    reply.Left(card.AgentChoices, None, 1, 0),
    reply.Left(card.CorrectionsAndChanges, None, 4, 0),
    reply.Left(card.FromMessages(card.Reader), Some(reader_by()), 1, 0),
    reply.Left(
      card.FromMessages(card.Person("p-alex-1", "Alex", card.Numbered(1, 2))),
      Some(alex_by()),
      2,
      0,
    ),
    reply.Left(
      card.FromMessages(card.Person("", "", card.Distinct)),
      Some(nameless_by()),
      5,
      0,
    ),
    reply.Left(card.CountedByLoom, None, 2, 0),
  ]
  let rows = read_rows(sent(reply.rows_json([the_row(reply.Behind, [], left)])))
  let assert [row] = rows.rows

  assert row.damage == []
  assert row.left
    == [
      insights_feed.Left(insights_feed.InWaiting, None, 2, 2),
      insights_feed.Left(insights_feed.InWhere, None, 1, 0),
      insights_feed.Left(insights_feed.InResults, None, 3, 1),
      insights_feed.Left(insights_feed.InChoices, None, 1, 0),
      insights_feed.Left(insights_feed.InChanges, None, 4, 0),
      insights_feed.Left(
        insights_feed.InPeople,
        Some(fixture.author(reader_by())),
        1,
        0,
      ),
      insights_feed.Left(
        insights_feed.InPeople,
        Some(fixture.author(alex_by())),
        2,
        0,
      ),
      insights_feed.Left(
        insights_feed.InPeople,
        Some(fixture.author(nameless_by())),
        5,
        0,
      ),
      insights_feed.Left(insights_feed.InCounted, None, 2, 0),
    ]
}

// Every role of a `by`, and a name or principal that is absent.
pub fn every_author_shape_decodes_test() {
  let roles = [
    reply.PersonRole,
    reply.AgentRole,
    reply.SubagentRole,
    reply.ToolRole,
    reply.AttachmentRole,
    reply.HarnessRole,
  ]
  let entries =
    list.map(fixture.every_kind(), fn(entry) { entry })
    |> list.take(1)
  let assert [base] = entries

  list.each(roles, fn(role) {
    let by = reply.By(reply.FromOther, role, None, None, card.Distinct)
    let entry = fixture.Entry(..base, extras: reply.Extras(Some(by), [], None))
    let rows =
      read_rows(sent(reply.rows_json([the_row(reply.Behind, [entry], [])])))
    let assert [row] = rows.rows
    let assert [decoded] = row.cards

    assert decoded.by == Some(fixture.author(by))
  })
}

pub fn every_line_mark_decodes_test() {
  let assert [base, ..] = fixture.every_kind()

  list.each([reply.Useful, reply.Noise, reply.Wrong], fn(mark) {
    let entry =
      fixture.Entry(..base, extras: reply.Extras(None, [], Some(mark)))
    let rows =
      read_rows(sent(reply.rows_json([the_row(reply.Behind, [entry], [])])))
    let assert [row] = rows.rows
    let assert [decoded] = row.cards

    assert decoded.mark == Some(fixture.line_mark(mark))
  })
}

// Each name of a clipped text, alone and together, reads as the page's cuts.
pub fn every_clipped_shape_decodes_test() {
  let assert [first, ..] = fixture.every_kind()
  let texts = [
    [],
    [card.QuoteText],
    [card.LineText],
    [card.OpenText, card.OpenWhy],
    [card.ClaimText, card.QuoteText, card.ProposalText],
    [card.QuestionText, card.AnswerText],
  ]

  list.each(texts, fn(names) {
    let one = case first.card {
      card.Dated(position:, age:, content:, ..) ->
        card.Dated(position, age, content, names)
      card.Tally(..) -> first.card
    }
    let entry = fixture.Entry(..first, card: one)
    let rows =
      read_rows(sent(reply.rows_json([the_row(reply.Behind, [entry], [])])))
    let assert [row] = rows.rows
    let assert [decoded] = row.cards

    assert decoded.clipped == fixture.cuts(names)
  })
}

// A row built by `build_row` from many large cards is decoded whole: its cuts,
// its left-out entries, and the withheld `mark_to`.
pub fn a_cut_row_decodes_and_withholds_mark_to_test() {
  let big = string.repeat("a", 1500)
  let cards =
    list.repeat(Nil, 12)
    |> list.index_map(fn(_, index) {
      let n = index + 1

      card.Dated(
        input.Position(100 + n, 1000 + n),
        card.New,
        card.LineCard(
          card.Milestone,
          4,
          brief.Results,
          n,
          big,
          input.Current,
          1,
        ),
        [],
      )
    })
  let built =
    card.Built(
      cards,
      Some(brief.Covers("e-cover", 500, 5000)),
      Some(6),
      mark.NoMark,
      card.Counts(card.NotMarked, 0, 0, 0, 0, 0),
    )
  let given =
    reply.Given(
      session: "s-cut",
      status: reply.Behind,
      view: "1.1.5.sample",
      mark: None,
      built:,
      reader: fixture.reader(),
      extras: fn(_) { reply.Extras(None, [], None) },
    )
  let row = reply.build_row(given)
  let rows = read_rows(sent(reply.rows_json([row])))
  let assert [decoded] = rows.rows

  assert decoded.damage == []
  assert list.length(decoded.cards) == list.length(row.cards)
  assert decoded.mark_to == None
  assert decoded.left
    == [
      insights_feed.Left(
        insights_feed.InResults,
        None,
        12 - list.length(row.cards),
        0,
      ),
    ]
}

pub fn heads_of_every_status_decode_test() {
  let heads =
    list.index_map(fixture.statuses(), fn(status, index) {
      reply.Head(
        "s-" <> int.to_string(index),
        status,
        Some(reply.Stamp(7312, 1_790_000_000_000)),
        14,
        reply.Exact,
        1_790_000_000_000,
        1_789_999_000_000,
        Some(reply.Mark(7204, 11, 1_789_990_000_000)),
        Some(3),
        Some(1_789_999_000_000),
        2,
        reply.WaitYes,
        1,
      )
    })
  let assert Ok(decoded) =
    insights_feed.decode_heads(sent(reply.heads_json(heads)))

  assert decoded.unread == 0
  assert list.map(decoded.heads, fn(head) { head.status })
    == list.map(fixture.statuses(), fixture.status)

  let assert [first, ..] = decoded.heads

  assert first.covers_to == Some(insights_feed.Stamp(7312, 1_790_000_000_000))
  assert first.newer == insights_feed.Exact
  assert first.newer_records == 14
  assert first.records_at == 1_790_000_000_000
  assert first.written_at == 1_789_999_000_000
  assert first.mark == Some(insights_feed.Mark(7204, 11, 1_789_990_000_000))
  assert first.new_cards == Some(3)
  assert first.newest_card_at == Some(1_789_999_000_000)
  assert first.open_rows == Some(2)
  assert first.may_wait == insights_feed.WaitYes
  assert first.gaps == Some(1)
}

pub fn a_head_with_no_mark_decodes_with_no_counts_test() {
  let head =
    reply.Head(
      "s-1",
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
  let assert Ok(decoded) =
    insights_feed.decode_heads(sent(reply.heads_json([head])))
  let assert [one] = decoded.heads

  assert one.mark == None
  assert one.new_cards == None
  assert one.newest_card_at == None
  assert one.covers_to == None
  assert one.newer == insights_feed.AtLeast
  assert one.may_wait == insights_feed.WaitNo
}

pub fn sources_decode_test() {
  let records = [
    reply.Record(
      "e-1",
      Some(7120),
      Some(1_795_518_900_000),
      reply.AgentRole,
      None,
      "the scripted provider returns 429 twice",
      reply.Complete,
    ),
    reply.Record(
      "e-2",
      None,
      None,
      reply.PersonRole,
      Some("Alex"),
      "ok",
      reply.Cut,
    ),
  ]
  let value = sent(reply.source_json(reply.Sources("s-1", "f60", records)))
  let assert Ok(decoded) = insights_feed.decode_sources(value)

  assert decoded.unread == 0
  assert decoded.session == "s-1"
  assert decoded.id == "f60"
  assert list.map(decoded.records, fn(record) { record.clipped })
    == [insights_feed.Whole, insights_feed.Clipped]
  assert list.map(decoded.records, fn(record) { record.by })
    == [insights_feed.AgentRole, insights_feed.PersonRole]
  assert list.map(decoded.records, fn(record) { record.seq })
    == [Some(7120), None]
}

// ---------------------------------------------------------------------------
// The properties
// ---------------------------------------------------------------------------

const seed = 20_261_202

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(200)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

// Any choice of the fixture's cards, in any order and any number, with any
// status and any marks, decodes with nothing unread and no damage, to the
// values sent.
pub fn any_row_decodes_to_what_was_sent_test() {
  let entries = fixture.every_kind()
  let count = list.length(entries)

  qcheck.run(
    config(1),
    qcheck.tuple3(
      qcheck.generic_list(
        qcheck.bounded_int(0, count - 1),
        qcheck.bounded_int(0, 20),
      ),
      qcheck.bounded_int(0, 10),
      qcheck.bounded_int(0, 3),
    ),
    fn(input) {
      let #(picks, status_pick, marks) = input
      let chosen = pick_entries(entries, picks)
      let status = pick(fixture.statuses(), status_pick, reply.Behind)
      let row =
        reply.Row(
          ..the_row(status, chosen, []),
          mark: case marks {
            0 -> None
            _ -> Some(reply.Mark(marks, marks + 1, marks * 10))
          },
          mark_to: case marks {
            3 -> None
            _ -> Some(reply.Mark(500, 6, 5000))
          },
        )
      let rows = read_rows(sent(reply.rows_json([row])))
      let assert [decoded] = rows.rows
      let seen = unique_ids(chosen)

      // Two cards of one id are one card to the page, so only the first stays.
      assert rows.unread == 0
      assert list.map(decoded.cards, fn(one) { one.id })
        == case status {
          reply.NotRead -> []
          _ -> list.map(seen, fn(entry) { fixture.id_of(entry.card) })
        }
      assert decoded.mark
        == row.mark
        |> option.map(fn(m) { insights_feed.Mark(m.seq, m.brief, m.at) })
      assert decoded.mark_to
        == row.mark_to
        |> option.map(fn(m) { insights_feed.Mark(m.seq, m.brief, m.at) })
    },
  )
}

fn pick_entries(
  entries: List(fixture.Entry),
  picks: List(Int),
) -> List(fixture.Entry) {
  list.filter_map(picks, fn(index) { list.drop(entries, index) |> list.first })
}

fn pick(items: List(a), index: Int, fallback: a) -> a {
  case list.drop(items, index) |> list.first {
    Ok(found) -> found
    Error(Nil) -> fallback
  }
}

fn unique_ids(entries: List(fixture.Entry)) -> List(fixture.Entry) {
  list.fold(entries, [], fn(kept, entry) {
    case
      list.any(kept, fn(other: fixture.Entry) {
        fixture.id_of(other.card) == fixture.id_of(entry.card)
      })
    {
      True -> kept
      False -> list.append(kept, [entry])
    }
  })
}

// ---------------------------------------------------------------------------
// The golden files
// ---------------------------------------------------------------------------

/// The heads the desktop decodes: one of every status.
pub fn golden_heads() -> JsonValue {
  let heads =
    list.index_map(fixture.statuses(), fn(status, index) {
      reply.Head(
        "s-" <> int.to_string(index),
        status,
        Some(reply.Stamp(7312, 1_795_529_160_000)),
        14,
        case index % 2 {
          0 -> reply.Exact
          _ -> reply.AtLeast
        },
        1_795_530_000_000,
        1_795_530_000_000,
        case index % 3 {
          0 -> None
          _ -> Some(reply.Mark(7000, 4, 1_795_456_800_000))
        },
        case index % 3 {
          0 -> None
          _ -> Some(index)
        },
        Some(1_795_528_860_000),
        index,
        case index % 2 {
          0 -> reply.WaitNo
          _ -> reply.WaitYes
        },
        index % 4,
      )
    })

  sent(reply.heads_json(heads))
}

/// The rows the desktop decodes: every kind, every shape of `left`, a row
/// whose press is withheld, and a row of a status that has no cards.
pub fn golden_rows() -> JsonValue {
  let left = [
    reply.Left(card.ResultsAndCaveats, None, 3, 1),
    reply.Left(card.FromMessages(card.Reader), Some(reader_by()), 1, 0),
    reply.Left(
      card.FromMessages(card.Person("p-alex-1", "Alex", card.Numbered(1, 2))),
      Some(alex_by()),
      2,
      0,
    ),
    reply.Left(
      card.FromMessages(card.Person("", "", card.Distinct)),
      Some(nameless_by()),
      1,
      0,
    ),
  ]

  sent(
    reply.rows_json([
      the_row(reply.Behind, fixture.every_kind(), []),
      reply.Row(
        ..the_row(reply.Failed, list.take(fixture.every_kind(), 4), left),
        session: "s-left",
        mark_to: None,
      ),
      reply.Row(
        ..the_row(reply.NotRead, [], []),
        session: "s-unread",
        covers_to: None,
        mark: None,
        mark_to: None,
      ),
    ]),
  )
}

/// The sources the desktop decodes.
pub fn golden_source() -> JsonValue {
  sent(
    reply.source_json(
      reply.Sources("s-gateway", "f60", [
        reply.Record(
          "e-sample-1",
          Some(7120),
          Some(1_795_518_900_000),
          reply.AgentRole,
          None,
          "the scripted provider returns 429 twice, then succeeds",
          reply.Complete,
        ),
        reply.Record(
          "e-sample-2",
          Some(7121),
          Some(1_795_518_960_000),
          reply.PersonRole,
          Some("Alex"),
          "do 1 and 2",
          reply.Cut,
        ),
      ]),
    ),
  )
}

fn pinned(name: String, value: JsonValue) {
  let assert Ok(file) = simplifile.read(golden_dir <> name)
    as "the golden file reads"

  assert file == json.to_string(value) <> "\n"
}

pub fn the_heads_golden_file_is_pinned_test() {
  pinned("insights_heads.json", golden_heads())
}

pub fn the_rows_golden_file_is_pinned_test() {
  pinned("insights_rows.json", golden_rows())
}

pub fn the_source_golden_file_is_pinned_test() {
  pinned("insights_source.json", golden_source())
}

// The files decode through the page's own decoders with nothing lost.
pub fn the_golden_files_decode_clean_test() {
  let assert Ok(heads) = insights_feed.decode_heads(golden_heads())
  let rows = read_rows(golden_rows())
  let assert Ok(sources) = insights_feed.decode_sources(golden_source())

  assert heads.unread == 0
  assert list.length(heads.heads) == 11
  assert rows.unread == 0
  assert list.all(rows.rows, fn(row) { row.damage == [] })
  assert sources.unread == 0
}
