//// Reading a stored copy back into the cards' input (`insight/read`).
////
//// The writer's side of a copy, `read.view_of`, and the reader's side,
//// `read.input_of`, are run end to end over a table of stored sessions and the
//// result is compared with `assemble.assemble`: the cards, the covered point and
//// the brief number are equal for a reader with no mark, a rewound mark and a
//// valid mark. The tests do not read files or the environment, so they run on
//// both targets.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set.{type Set}
import insight_card_support as support
import insight_support as base
import session_view/insight/answer
import session_view/insight/assemble.{type Stored}
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/copy
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/progress
import session_view/insight/read
import session_view/insight/record
import session_view/insight/reply
import session_view/insight/state

// ---------------------------------------------------------------------------
// Fixtures
// ---------------------------------------------------------------------------

/// The entry id of the record at `seq`.
fn entry(seq: Int) -> String {
  "e" <> int.to_string(seq)
}

/// Stamps for the records 1 to 400: record `i` has sequence `i` and time
/// `1000 + i`, which is never a fact's own time.
fn stamps() -> List(assemble.Stamp) {
  list.map(base.upto(400), fn(i) { assemble.Stamp(entry(i), i, 1000 + i) })
}

/// The lineage of every record, less the records at `gone`.
fn lineage_without(gone: List(Int)) -> Set(String) {
  base.upto(400)
  |> list.filter(fn(i) { !list.contains(gone, i) })
  |> list.map(entry)
  |> set.from_list
}

/// A fact that cites the record at `seq`.
fn fact_at(
  n: Int,
  kind: fact.Kind,
  basis: fact.Basis,
  seq: Int,
  links: List(fact.Link),
) -> fact.Fact {
  base.stored(n, kind, basis, [entry(seq)], links)
}

/// What slice 1 stores for these facts, with no brief.
fn stored(facts: List(fact.Fact)) -> Stored {
  assemble.Stored(
    None,
    facts,
    [],
    [],
    [],
    state.Counts(0, 0),
    lineage_without([]),
    stamps(),
    record.known(set.from_list(["p0", "p1", "p2", "p3"])),
    dict.new(),
  )
}

/// A line item that cites the facts by number.
fn item(text: String, cites: List(Int)) -> answer.LineItem {
  answer.LineItem(text, list.map(cites, fn(n) { "f" <> int.to_string(n) }))
}

/// The brief a model writes at time 777 when `facts` are the facts, stamped as
/// brief 1 by the model "m". The facts are read on the whole lineage, so that
/// every line is written, and a test then rewinds the stored session.
fn written(
  facts: List(fact.Fact),
  where: List(answer.LineItem),
  open: List(answer.LineItem),
) -> brief.Brief {
  let derived = state.work_out(facts, lineage_without([]))
  let given = answer.Brief(where, [], [], open, [], 0)
  let raw = brief.check(given, derived, [], 777, 100).brief
  let assert Ok(done) = brief.stamp(raw, None, 1, "m")

  assert list.length(raw.where) == list.length(where)
  assert list.length(raw.open) == list.length(open)

  done
}

/// The reader of every test.
fn reader() -> input.Principal {
  support.reader()
}

/// The places a reader can stand: no mark, a rewound mark, and two valid marks.
fn places() -> List(mark.Place) {
  [
    mark.NoMark,
    mark.Rewound,
    mark.Marked(mark.Mark(11, 1)),
    mark.Marked(mark.Mark(400, 0)),
  ]
}

/// The input that `assemble` builds, which a test needs to be built.
fn assembled(one: Stored) -> input.Input {
  let assert Ok(got) = assemble.assemble(one)

  got
}

/// The copy of a stored session as the daemon would store it and read it back.
fn round_tripped(one: Stored) -> copy.View {
  let assert Ok(view) = read.view_of(one)
  let assert Ok(text) = copy.encode_view(view)
  let assert Ok(back) = copy.decode_view(text)

  back
}

/// The input read from the copy of a stored session.
fn read_of(one: Stored) -> input.Input {
  let assert Ok(got) = read.input_of(round_tripped(one))

  got
}

// ---------------------------------------------------------------------------
// The table of sessions
// ---------------------------------------------------------------------------

/// An open blocker and an open caveat, with a line under "Open or untested"
/// that cites the blocker, so the blocker is no row and the caveat is.
fn open_line_session() -> Stored {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Caveat, fact.FromClaim, 11, []),
  ]

  assemble.Stored(
    ..stored(facts),
    brief: Some(written(facts, [], [item("The blocker is open.", [1])])),
  )
}

/// A line under "Open or untested" written when its fact was open, which a tool
/// result has since closed. The line is settled and no row is built.
fn settled_line_session() -> Stored {
  let first = fact_at(1, fact.Blocker, fact.FromClaim, 10, [])
  let closer =
    fact_at(2, fact.Milestone, fact.FromResult, 20, [
      fact.Link(fact.Resolves, 1),
    ])

  assemble.Stored(
    ..stored([first, closer]),
    brief: Some(written([first], [], [item("The blocker is open.", [1])])),
  )
}

/// A line under "Where it stands" that cites an open caveat and a milestone, so
/// the caveat is a row as well, since no line under "Open or untested" cites it.
fn where_line_session() -> Stored {
  let facts = [
    fact_at(1, fact.Caveat, fact.FromClaim, 10, []),
    fact_at(2, fact.Milestone, fact.FromClaim, 11, []),
  ]
  let lines = [item("The caveat stands.", [1]), item("The work is done.", [2])]

  assemble.Stored(..stored(facts), brief: Some(written(facts, lines, [])))
}

/// A blocker that a result closed and a later correction reopened.
fn reopened_session() -> Stored {
  let facts = [
    fact_at(3, fact.Blocker, fact.FromClaim, 40, []),
    fact_at(5, fact.Milestone, fact.FromResult, 60, [
      fact.Link(fact.Resolves, 3),
    ]),
    fact_at(7, fact.Event, fact.FromClaim, 200, [fact.Link(fact.Corrects, 5)]),
  ]

  assemble.Stored(
    ..stored(facts),
    brief: Some(written(facts, [item("The blocker was reopened.", [3])], [])),
  )
}

/// Three lines of one section, then a rewind past the record that fact 2 cites.
/// The second line goes, and the third keeps only fact 3, so the stored indexes
/// are 1 and 3 and the gap is never closed up.
fn rewound_session() -> Stored {
  let facts = [
    fact_at(1, fact.Milestone, fact.FromClaim, 10, []),
    fact_at(2, fact.Milestone, fact.FromClaim, 11, []),
    fact_at(3, fact.Milestone, fact.FromClaim, 12, []),
  ]
  let lines = [
    item("The first part is done.", [1]),
    item("The second part is done.", [2]),
    item("The last parts are done.", [2, 3]),
  ]

  assemble.Stored(
    ..stored(facts),
    brief: Some(written(facts, lines, [])),
    lineage: lineage_without([11]),
  )
}

/// A caveat whose words were withheld and a blocker in the model's words, and
/// no brief.
fn withheld_session() -> Stored {
  let withheld =
    fact.Fact(
      ..fact_at(4, fact.Caveat, fact.FromClaim, 13, []),
      says: fact.Withheld(fact.ByPerson("Alice", "p1")),
    )

  assemble.Stored(
    ..stored([withheld, fact_at(6, fact.Blocker, fact.FromClaim, 14, [])]),
    harness: state.Counts(2, 1),
  )
}

/// A claim, an answer and a gap, and facts with no brief.
fn people_session() -> Stored {
  let claim =
    fact.Claim(1, fact.Asked, "Asked.", "p1", "Amy", entry(5), "go", None, 1005)
  let answered =
    assemble.Chosen("ask1", "p2", "Bo", "Which?", "This one.", entry(6))

  assemble.Stored(
    ..stored([fact_at(1, fact.Milestone, fact.FromClaim, 7, [])]),
    claims: [claim],
    answers: [answered],
    gaps: [progress.Gap(20, 30, entry(30), 1030, None)],
  )
}

/// A brief that covers a record on the lineage, and a brief whose covered record
/// a rewind took off it.
fn covered_session(point: Int, gone: List(Int)) -> Stored {
  let facts = [fact_at(1, fact.Milestone, fact.FromClaim, 10, [])]
  let one =
    brief.covering(
      written(facts, [item("The work is done.", [1])], []),
      brief.Covers(entry(point), point, 1000 + point),
    )

  assemble.Stored(
    ..stored(facts),
    brief: Some(one),
    lineage: lineage_without(gone),
  )
}

/// Every session of the table, by name.
fn table() -> List(#(String, Stored)) {
  [
    #("an open line cites an open fact", open_line_session()),
    #("an open line whose facts all closed", settled_line_session()),
    #("a where line cites a caveat", where_line_session()),
    #("a reopened fact", reopened_session()),
    #("a rewind left a gap in the indexes", rewound_session()),
    #("a withheld row and no brief", withheld_session()),
    #("a claim, an answer and a gap", people_session()),
    #("the covered record is on the lineage", covered_session(50, [])),
    #("the covered record is off the lineage", covered_session(50, [50])),
    #("nothing at all", stored([])),
  ]
}

// ---------------------------------------------------------------------------
// The round trip
// ---------------------------------------------------------------------------

// Whatever the writer projects, the reader gives the cards that `assemble`
// gives, for every place a reader can stand. The inputs are equal but for the
// `newer` list, which a reply from a copy does not send.
pub fn a_stored_copy_reads_back_as_the_same_cards_test() {
  list.each(table(), fn(row) {
    let #(name, one) = row
    let want = assembled(one)
    let got = read_of(one)

    assert got == input.Input(..want, newer: []) as name

    list.each(places(), fn(place) {
      let before = card.build(want, reader(), place)
      let after = card.build(got, reader(), place)

      assert after.cards == before.cards as name
      assert after.covers == before.covers as name
      assert after.number == before.number as name
    })
  })
}

// The table holds what it says it holds, so the round trip above is not a trip
// over empty values.
pub fn the_table_has_the_sessions_it_names_test() {
  let kinds = fn(one: Stored) {
    card.build(assembled(one), reader(), mark.NoMark).cards
    |> list.map(card.kind)
  }

  assert kinds(open_line_session()) == [card.Blocker, card.Caveat]
  assert kinds(settled_line_session()) == [card.Settled]
  assert kinds(reopened_session()) == [card.Status, card.Blocker]
  assert list.length(assembled(withheld_session()).rows) == 2
  assert list.length(assembled(people_session()).claims) == 1
  assert assembled(people_session()).gaps != []

  let off = assembled(covered_session(50, [50]))

  assert option.map(off.brief, fn(one) { one.covers }) == Some(None)
}

// A rewind leaves the indexes with a gap, and a read never renumbers a line by
// its place in the list.
pub fn a_gap_in_the_indexes_stays_test() {
  let got = read_of(rewound_session())
  let assert Some(written) = got.brief

  assert list.map(written.lines, fn(line) { line.index }) == [1, 3]

  // The line that kept one of two facts cites the one that is left.
  let assert Ok(last) = list.last(written.lines)

  assert list.length(last.cites) == 1
  assert option.map(round_tripped(rewound_session()).brief, fn(one) {
      list.map(one.lines, fn(row) { row.id })
    })
    == Some(["b777.w1", "b777.w3"])
}

// A row's position is the time of the record at its sequence, never the time
// the fact carries, and a claim, an answer and a gap keep theirs.
pub fn positions_are_the_stamps_test() {
  let view = round_tripped(open_line_session())

  assert list.map(view.open, fn(one) { #(one.n, one.pos, one.at) })
    == [#(1, 10, 1010), #(2, 11, 1011)]

  let got = read_of(open_line_session())

  assert list.map(got.rows, fn(row) { row.place }) == [input.Position(11, 1011)]
  assert list.map(open_line_session().facts, fn(one) { one.at }) != [1010, 1011]

  let people = read_of(people_session())

  assert list.map(people.claims, fn(said) { said.place })
    == [input.Position(5, 1005)]
  assert list.map(people.answers, fn(one) { one.place })
    == [input.Position(6, 1006)]
  assert list.map(people.gaps, fn(one) { one.place })
    == [input.Position(30, 1030)]
}

// ---------------------------------------------------------------------------
// The decisions
// ---------------------------------------------------------------------------

// Rows come from the open entries that no line under "Open or untested" cites,
// and an open entry that a line cites is still stored, so the reader can tell.
pub fn a_covered_open_entry_is_stored_and_makes_no_row_test() {
  let view = round_tripped(open_line_session())

  assert list.map(view.open, fn(one) { one.n }) == [1, 2]
  assert list.map(read_of(open_line_session()).rows, fn(row) { row.fact })
    == [2]
}

// The stored kind of a line is not read: the cards work it out from the cites,
// so a blocker that closed makes its line settled whatever kind was stored.
pub fn the_stored_line_kind_is_not_used_test() {
  let view = round_tripped(settled_line_session())
  let wrong = case view.brief {
    Some(one) ->
      Some(
        copy.BriefView(
          ..one,
          lines: list.map(one.lines, fn(row) {
            copy.LineRow(..row, kind: copy.Decision)
          }),
        ),
      )
    None -> None
  }
  let assert Ok(got) = read.input_of(copy.View(..view, brief: wrong))

  assert got == read_of(settled_line_session())
  assert list.map(card.build(got, reader(), mark.NoMark).cards, card.kind)
    == [card.Settled]
}

// A cite takes its kind from the problem when it is open and from the cited
// entry when it is not.
pub fn a_cite_is_read_from_its_list_test() {
  let got = read_of(where_line_session())
  let assert Some(written) = got.brief

  assert list.map(written.lines, fn(line) { line.cites })
    == [
      [input.Cite(fact.Caveat, input.StillOpen)],
      [input.Cite(fact.Milestone, input.NotOpen)],
    ]
  assert list.map(got.rows, fn(row) { row.fact }) == [1]
}

// An open row has no author on the read path, and a waiting row keeps the
// author of its quote.
pub fn only_a_waiting_row_names_its_author_test() {
  let got = read_of(withheld_session())
  let built = card.build(got, reader(), mark.NoMark)
  let by = fn(one) { reply.by_of(one, reader()) }
  let rows =
    list.filter(built.cards, fn(one) {
      case card.ref(one) {
        card.FactRef(..) -> True
        card.LineRef(..)
        | card.ClaimRef(..)
        | card.AnswerRef(..)
        | card.GapRef(..)
        | card.CountRef(..) -> False
      }
    })

  assert list.map(rows, by)
    == [
      Some(reply.By(
        reply.FromOther,
        reply.PersonRole,
        Some("p1"),
        Some("Alice"),
        card.Distinct,
      )),
      None,
    ]
}

// A reply from a copy sends no `newer` list, though the facts have one.
pub fn newer_is_empty_though_the_facts_have_newer_ones_test() {
  let one = settled_line_session()

  assert assembled(one).newer == [2]
  assert read_of(one).newer == []
}

// A press may mark the covered point and the brief's number, with the time of
// the covered record, which `reply` takes from the brief's own `covers`.
pub fn mark_to_carries_the_time_of_the_covered_record_test() {
  let got = read_of(covered_session(50, []))
  let built = card.build(got, reader(), mark.NoMark)
  let row =
    reply.build_row(
      reply.Given("s1", reply.Current, "1.1.1.n", None, built, reader(), fn(_) {
        reply.Extras(None, [], None)
      }),
    )
  let assert Some(covers) = built.covers

  assert covers.at == 1050
  assert row.mark_to == Some(reply.Mark(covers.seq, 1, covers.at))
  assert row.mark_to == Some(reply.Mark(50, 1, 1050))
}

// A brief whose covered record is off the lineage covers nothing, and a press
// marks nothing.
pub fn an_off_lineage_covered_record_gives_no_mark_to_test() {
  let built =
    card.build(read_of(covered_session(50, [50])), reader(), mark.NoMark)

  assert built.covers == None
  assert card.mark_to(built, list.map(built.cards, card.ref), card.LastPage)
    == None
}

// The entries of the cards column that the writer stores come from the same
// cards as the reader's, so a head's count agrees with the row it opens.
pub fn the_heads_count_what_the_row_shows_test() {
  list.each(table(), fn(row) {
    let #(name, one) = row

    list.each(places(), fn(place) {
      let before = card.build(assembled(one), reader(), place)
      let after = card.build(read_of(one), reader(), place)
      let entries =
        list.filter_map(after.cards, fn(c) {
          option.to_result(copy.entry_of_card(c), Nil)
        })

      assert entries
        == list.filter_map(before.cards, fn(c) {
          option.to_result(copy.entry_of_card(c), Nil)
        })
        as name
      assert card.count_new(place, copy.bases(entries)) == after.counts.new
        as name
    })
  })
}

// ---------------------------------------------------------------------------
// The damage
// ---------------------------------------------------------------------------

/// The copy of the first session with its first line changed.
fn with_line(change: fn(copy.LineRow) -> copy.LineRow) -> copy.View {
  let view = round_tripped(open_line_session())

  case view.brief {
    Some(one) ->
      copy.View(
        ..view,
        brief: Some(copy.BriefView(..one, lines: list.map(one.lines, change))),
      )
    None -> view
  }
}

// A cite that is in neither list is damage, and it names the line and the fact.
pub fn a_cite_in_neither_list_is_damage_test() {
  let view = with_line(fn(row) { copy.LineRow(..row, cites: [1, 99]) })

  assert read.input_of(view) == Error([read.UnknownCite("b777.o1", 99)])
}

// A cite that is in both lists is damage, and no list is preferred.
pub fn a_cite_in_both_lists_is_damage_test() {
  let view = with_line(fn(row) { row })
  let both = copy.View(..view, cited: [copy.Cited(1, fact.Blocker, "quote")])

  assert read.input_of(both) == Error([read.BothLists("b777.o1", 1)])
}

// An id must be exactly what `card.ref_key` writes for the line.
pub fn an_id_that_is_not_the_ref_key_is_damage_test() {
  let ids = [
    // The wrong letter for the section, and the wrong brief.
    "b777.w1",
    "b778.o1",
    // Not the number `ref_key` writes.
    "b777.o01",
    "b777.o+1",
    "b777.o0",
    "b777.o-1",
    "b777.o",
    "b777.o1x",
    // Not an id at all.
    "o1",
    "",
  ]

  list.each(ids, fn(id) {
    let view = with_line(fn(row) { copy.LineRow(..row, id:) })

    assert read.input_of(view) == Error([read.BadLineId(id)]) as id
  })
}

// Two open entries with one number are damage.
pub fn a_repeated_open_number_is_damage_test() {
  let view = round_tripped(open_line_session())
  let twice = copy.View(..view, open: list.append(view.open, view.open))

  assert read.input_of(twice)
    == Error([read.RepeatedOpen(1), read.RepeatedOpen(2)])
}

// Every damage is reported, so the first is not the only one a reader sees.
pub fn every_damage_is_reported_test() {
  let view =
    with_line(fn(row) { copy.LineRow(..row, id: "b9.o1", cites: [1, 7, 8]) })

  assert read.input_of(view)
    == Error([
      read.BadLineId("b9.o1"),
      read.UnknownCite("b9.o1", 7),
      read.UnknownCite("b9.o1", 8),
    ])
}
