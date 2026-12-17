//// The cards' input built from slice 1's own values: real facts through
//// `state.work_out`, briefs through `brief.check` (so they hold the rows that
//// code adds), `assemble.assemble` and `card.build`. The generated tests use an
//// oracle that closes the links by a plain fixed point and reads each fact from
//// the generated spec, and does not call the code under test.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import insight_card_support as support
import insight_support as base
import qcheck
import session_view/insight/answer
import session_view/insight/assemble
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/progress
import session_view/insight/record
import session_view/insight/state

const sweep_seed = 20_261_204

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(sweep_seed + offset))
}

/// The entry id of the record at `seq`.
fn entry(seq: Int) -> String {
  "e" <> int.to_string(seq)
}

/// Stamps for the records 1 to 400: record `i` has sequence `i`.
fn stamps() -> List(assemble.Stamp) {
  list.map(base.upto(400), fn(i) { assemble.Stamp(entry(i), i, 1000 + i) })
}

/// The entry ids of the same lineage.
fn lineage() -> set.Set(String) {
  set.from_list(list.map(base.upto(400), entry))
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

fn link(rel: fact.Rel, to: Int) -> fact.Link {
  fact.Link(rel, to)
}

/// The principals the tests' daemon holds: every one the generated sessions
/// name, and the reader.
fn held() -> record.Known {
  record.known(set.from_list(["p0", "p1", "p2", "p3", "p4"]))
}

/// What slice 1 stores and derives, with nothing but facts.
fn stored(facts: List(fact.Fact)) -> assemble.Stored {
  assemble.Stored(
    None,
    facts,
    [],
    [],
    [],
    state.Counts(0, 0),
    lineage(),
    stamps(),
    held(),
    dict.new(),
  )
}

/// The input, or a failure that is not expected here.
fn input_of(stored: assemble.Stored) -> input.Input {
  case assemble.assemble(stored) {
    Ok(got) -> got
    Error(failures) -> {
      assert failures == []
      input.Input(None, [], [], [], [], state.Counts(0, 0), [])
    }
  }
}

fn reader() -> input.Principal {
  support.reader()
}

/// A brief as `brief.check` stores it: the model's checked lines and nothing else.
fn checked(
  facts: List(state.Derived),
  where: List(answer.LineItem),
  open: List(answer.LineItem),
) -> brief.Brief {
  brief.check(answer.Brief(where, [], [], open, [], 0), facts, [], 777, 100).brief
}

fn line_of(ids: List(String), text: String) -> answer.LineItem {
  answer.LineItem(text, ids)
}

// A brief as slice 1 stores it holds only the model's lines. Every open fact the
// model did not cite is a row, built from the current state, and a withheld one
// is a waiting row with no text.
pub fn every_open_problem_no_line_cites_is_a_row_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Caveat, fact.FromClaim, 11, []),
    fact.Fact(
      ..fact_at(3, fact.Caveat, fact.FromClaim, 12, []),
      says: fact.Withheld(fact.ByPerson("Alice", "p1")),
    ),
  ]
  let derived = state.work_out(facts, lineage())
  let written = checked(derived, [], [line_of(["f1"], "The blocker is open.")])

  // The stored brief holds the model's line and no row for the other two.
  assert list.map(written.open, fn(line) { line.cites }) == [[1]]

  let one = assemble.Stored(..stored(facts), brief: Some(written))
  let built = card.build(input_of(one), reader(), mark.NoMark)

  assert list.map(built.cards, fn(c) { #(card.group(c), card.kind(c)) })
    == [
      #(card.WaitingOnYou, card.MayBeWaiting),
      #(card.ResultsAndCaveats, card.Blocker),
      #(card.ResultsAndCaveats, card.Caveat),
    ]

  // The waiting row shows the quote and its author, and no model text.
  case built.cards {
    [
      card.Dated(
        content: card.WaitingCard(fact: 3, quote:, author:, problem:, ..),
        ..,
      ),
      ..
    ] -> {
      assert quote == "quote number 3"
      assert author == fact.ByPerson("Alice", "p1")
      assert problem == input.OpenCaveat
    }
    _ -> {
      assert built.cards == []
    }
  }

  assert built.counts.open_problem_cards == 3
  assert built.counts.open_rows == 2
  assert built.counts.waiting == 1
}

// The line limit cuts lines and stores nothing in their place. An open problem
// that a cut line cited is still shown, as a row, because `assemble` builds a
// row for every open fact no stored line cites.
pub fn a_problem_whose_line_was_cut_is_still_shown_test() {
  let facts =
    list.map(base.upto(20), fn(n) {
      fact_at(n, fact.Blocker, fact.FromClaim, n + 10, [])
    })
  let derived = state.work_out(facts, lineage())
  let items =
    list.map(base.upto(20), fn(n) {
      line_of(["f" <> int.to_string(n)], "Blocker " <> int.to_string(n))
    })
  let checked =
    brief.check(answer.Brief([], [], [], items, [], 0), derived, [], 777, 0)

  // The limit for a short session is 14 lines, so six were cut.
  assert checked.drops.line_cut == 6
  assert list.length(checked.brief.open) == 14

  let got =
    input_of(assemble.Stored(..stored(facts), brief: Some(checked.brief)))
  let shown = list.map(got.rows, fn(row) { row.fact })

  // Six rows, one for each cut line's fact: 15 to 20.
  assert shown == [15, 16, 17, 18, 19, 20]
  assert list.map(got.rows, fn(row) { row.problem })
    == list.repeat(input.OpenBlocker, 6)
}

// A row is rebuilt from the state as it is now. A brief written when a fact was
// open does not freeze the row's words: a later fact that only an agent says
// settles it gives "the agent says this is settled", and a settler that was
// corrected gives the reopened words.
pub fn rows_follow_the_current_state_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Caveat, fact.FromClaim, 12, []),
    fact_at(3, fact.Milestone, fact.FromClaim, 20, [link(fact.Resolves, 1)]),
    fact_at(4, fact.Milestone, fact.FromResult, 22, [link(fact.Resolves, 2)]),
    fact_at(5, fact.Event, fact.FromClaim, 30, [link(fact.Corrects, 4)]),
  ]
  let derived = state.work_out(facts, lineage())
  let written = checked(derived, [], [])
  let got = input_of(assemble.Stored(..stored(facts), brief: Some(written)))

  assert list.map(got.rows, fn(row) { #(row.fact, row.problem, row.settlement) })
    == [
      #(1, input.OpenBlocker, input.AgentSaysSettled(3)),
      #(2, input.OpenCaveat, input.SettlementCorrected(4, 5)),
    ]
  assert list.map(got.rows, fn(row) { card.settlement_words(row.settlement) })
    == [
      brief.claimed_settled_words(3),
      brief.corrected_settlement_words(4, 5),
    ]
}

// An open fact that only a tool result closes has no row, and a model line under
// "Open or untested" whose facts have all closed is settled and counted as no
// open problem.
pub fn a_closed_fact_has_no_row_and_its_line_is_settled_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Milestone, fact.FromResult, 20, [link(fact.Resolves, 1)]),
  ]
  let written =
    checked(
      state.work_out(
        [fact_at(1, fact.Blocker, fact.FromClaim, 10, [])],
        lineage(),
      ),
      [],
      [line_of(["f1"], "The blocker is open.")],
    )
  let got = input_of(assemble.Stored(..stored(facts), brief: Some(written)))
  let built = card.build(got, reader(), mark.NoMark)

  assert got.rows == []
  assert list.map(built.cards, card.kind) == [card.Settled]
  assert built.counts.open_problem_cards == 0
}

// The review's first sequence: the blocker's own record is old, and a later fact
// that only an agent says settles it. The card now says so, so it is new, and the
// mark does not cover a card the reader was never sent in that form.
pub fn a_claimed_settlement_makes_the_card_new_test() {
  let blocker = fact_at(3, fact.Blocker, fact.FromClaim, 40, [])
  let settler =
    fact_at(9, fact.Milestone, fact.FromClaim, 150, [link(fact.Resolves, 3)])
  let before = input_of(stored([blocker]))
  let after = input_of(stored([blocker, settler]))
  let at_mark = mark.Marked(mark.Mark(100, 0))
  let seen = card.build(before, reader(), at_mark)
  let now = card.build(after, reader(), at_mark)

  assert list.map(seen.cards, card.is_new) == [False]
  assert list.map(now.cards, card.is_new) == [True]
  assert list.map(after.rows, fn(row) { row.place.seq }) == [150]
}

// The review's second sequence. A reopened blocker is new, because its corrector
// is newer than the mark. A later fact that only an agent says settles it again,
// and it cites an OLDER record than the corrector, as a fact of the same part
// can. The old rule moved the position from 200 back to 150, or to the blocker's
// own 40. The position is the newest of the whole story, so it stays 200.
pub fn a_later_link_never_moves_a_position_back_test() {
  let blocker = fact_at(3, fact.Blocker, fact.FromClaim, 40, [])
  let settler =
    fact_at(5, fact.Milestone, fact.FromResult, 60, [link(fact.Resolves, 3)])
  let corrector =
    fact_at(7, fact.Event, fact.FromClaim, 200, [link(fact.Corrects, 5)])
  let later =
    fact_at(12, fact.Milestone, fact.FromClaim, 150, [link(fact.Resolves, 3)])
  let reopened = input_of(stored([blocker, settler, corrector]))
  let again = input_of(stored([blocker, settler, corrector, later]))

  assert list.map(reopened.rows, fn(row) { #(row.settlement, row.place.seq) })
    == [#(input.SettlementCorrected(5, 7), 200)]
  assert list.map(again.rows, fn(row) { #(row.settlement, row.place.seq) })
    == [#(input.AgentSaysSettled(12), 200)]
  assert list.map(
      card.build(again, reader(), mark.Marked(mark.Mark(100, 0))).cards,
      card.is_new,
    )
    == [True]
}

// A line that stands in for a fact takes the fact's whole story as its position,
// so a reopened fact under a line is new as well. Without it the line would be
// old while the same fact with no line would be new.
pub fn a_line_takes_the_story_of_the_facts_it_cites_test() {
  let blocker = fact_at(3, fact.Blocker, fact.FromClaim, 40, [])
  let settler =
    fact_at(5, fact.Milestone, fact.FromResult, 60, [link(fact.Resolves, 3)])
  let corrector =
    fact_at(7, fact.Event, fact.FromClaim, 200, [link(fact.Corrects, 5)])
  let early = state.work_out([blocker], lineage())
  let written = checked(early, [], [line_of(["f3"], "Blocked on the grant.")])
  let one =
    assemble.Stored(
      ..stored([blocker, settler, corrector]),
      brief: Some(written),
    )
  let got = input_of(one)
  let built = card.build(got, reader(), mark.Marked(mark.Mark(150, 0)))

  assert got.rows == []
  assert list.map(built.cards, fn(c) { #(card.kind(c), card.is_new(c)) })
    == [#(card.Blocker, True)]
  assert case got.brief {
    Some(written) ->
      list.map(written.lines, fn(l) { #(l.place.seq, l.currency) })
      == [#(200, input.ChangedSince)]
    None -> False
  }
}

// A line's cited facts are reduced as they stand now, and a line none of whose
// facts is on the lineage goes with them.
pub fn a_lines_cites_are_read_from_the_facts_as_they_stand_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Milestone, fact.FromClaim, 11, []),
    fact_at(3, fact.Caveat, fact.FromResult, 12, []),
  ]
  let derived = state.work_out(facts, lineage())
  let written =
    checked(
      derived,
      [line_of(["f1", "f2"], "mixed"), line_of(["f2"], "alone")],
      [],
    )
  let got = input_of(assemble.Stored(..stored(facts), brief: Some(written)))

  assert case got.brief {
    Some(w) ->
      list.map(w.lines, fn(l) { l.cites })
      == [
        [
          input.Cite(fact.Blocker, input.StillOpen),
          input.Cite(fact.Milestone, input.NotOpen),
        ],
        [input.Cite(fact.Milestone, input.NotOpen)],
      ]
    None -> False
  }

  // After a rewind none of the line's facts is on the lineage, so it goes.
  let rewound =
    assemble.Stored(..stored(facts), brief: Some(written), lineage: set.new())

  assert case input_of(rewound).brief {
    Some(w) -> w.lines == []
    None -> False
  }
}

// A record with no stamp fails the whole view and names every card it would have
// drawn. A card is never left out for it.
pub fn a_missing_stamp_fails_the_whole_view_test() {
  let facts = [fact_at(1, fact.Blocker, fact.FromClaim, 10, [])]
  let claim =
    fact.Claim(1, fact.Asked, "t", "p1", "Amy", "m1", "quote", None, 1)
  let one =
    assemble.Stored(
      ..stored(facts),
      claims: [claim],
      gaps: [progress.Gap(1, 5, "e999", 0, None)],
      stamps: list.filter(stamps(), fn(s) {
        s.entry != "e10" && s.entry != "m1"
      }),
      lineage: set.insert(set.insert(set.insert(lineage(), "m1"), "e999"), "x"),
    )

  assert assemble.assemble(one)
    == Error([
      assemble.NoStamp(assemble.ForRow(1), ["e10"]),
      assemble.NoStamp(assemble.ForClaim(1), ["m1"]),
      assemble.NoStamp(assemble.ForGap(5), ["e999"]),
    ])
}

// Records off the lineage take their cards with them, an empty principal is
// never known, and a repeated reference is refused where it enters.
pub fn off_lineage_empty_and_repeated_items_test() {
  let claim =
    fact.Claim(1, fact.Asked, "t", "p1", "Amy", "e5", "quote", None, 1)
  let off =
    fact.Claim(2, fact.Asked, "t", "p1", "Amy", "gone", "quote", None, 1)
  let empty = fact.Claim(3, fact.Asked, "t", "", "Amy", "e6", "quote", None, 1)
  let chosen = assemble.Chosen("ask-1", "p1", "Amy", "q", "a", "e7")
  let gap = progress.Gap(1, 5, "e9", 0, None)
  let ok =
    assemble.Stored(
      ..stored([]),
      claims: [claim, off],
      answers: [chosen],
      gaps: [gap, progress.Gap(2, 6, "gone", 0, None)],
    )

  assert case assemble.assemble(ok) {
    Ok(got) ->
      list.map(got.claims, fn(s) { s.claim.n }) == [1]
      && list.length(got.answers) == 1
      && list.length(got.gaps) == 1
    Error(_) -> False
  }

  let bad =
    assemble.Stored(
      ..stored([]),
      claims: [empty, claim, claim],
      answers: [
        chosen,
        chosen,
        assemble.Chosen("ask-2", "", "Amy", "q", "a", "e8"),
      ],
      gaps: [gap, gap],
    )

  // An empty principal is never known, so it leaves its card out and fails
  // nothing (`insight_known_test` covers who is shown).
  assert assemble.assemble(bad)
    == Error([
      assemble.Duplicate(assemble.ForClaim(1)),
      assemble.Duplicate(assemble.ForAnswer("ask-1")),
      assemble.Duplicate(assemble.ForGap(5)),
    ])
}

// `newer` is the facts above the brief's `through` that no card shows, with no
// duplicates. With no brief it is every fact that has no row.
pub fn newer_is_the_facts_above_the_brief_with_no_card_test() {
  let facts = [
    fact_at(1, fact.Milestone, fact.FromClaim, 10, []),
    fact_at(2, fact.Milestone, fact.FromClaim, 11, []),
    fact_at(3, fact.Milestone, fact.FromClaim, 12, []),
    fact_at(4, fact.Blocker, fact.FromClaim, 13, []),
    fact_at(5, fact.Event, fact.FromClaim, 14, []),
  ]
  let derived = state.work_out(facts, lineage())
  let written = brief.Brief(..checked(derived, [], []), through: 2)

  assert input_of(assemble.Stored(..stored(facts), brief: Some(written))).newer
    == [3, 5]
  assert input_of(stored(facts)).newer == [1, 2, 3, 5]
  assert assemble.assemble(
      assemble.Stored(..stored(facts), facts: list.append(facts, facts)),
    )
    |> is_error
}

fn is_error(found: Result(a, b)) -> Bool {
  case found {
    Ok(_) -> False
    Error(_) -> True
  }
}

// ------------------------------------------------------- the position rule

/// A fact of no importance, to fill a numbering.
fn filler(n: Int) -> fact.Fact {
  fact_at(n, fact.Milestone, fact.FromClaim, n, [])
}

/// The position of the row of fact `n`, or nothing.
fn row_seq(got: input.Input, n: Int) -> Result(Int, Nil) {
  list.find(got.rows, fn(row) { row.fact == n })
  |> result.map(fn(row) { row.place.seq })
}

// In a chain of `replaces` links f1 <- f2 <- f3 ... <- f9, f1 gets f2's
// position, and extending the chain beyond f2 does not change it. A `corrects`
// link to f2 does, and it reopens f1, which is new again.
pub fn a_chain_of_replaces_stops_at_the_first_link_test() {
  let first = fact_at(1, fact.Blocker, fact.FromClaim, 10, [])
  let chain =
    list.map(between(2, 9), fn(n) {
      fact_at(n, fact.Milestone, fact.FromClaim, 10 + 10 * n, [
        link(fact.Replaces, n - 1),
      ])
    })
  let two = input_of(stored([first, ..list.take(chain, 1)]))
  let nine = input_of(stored([first, ..chain]))

  assert row_seq(two, 1) == Ok(30)
  assert row_seq(nine, 1) == Ok(30)

  let corrector =
    fact_at(10, fact.Event, fact.FromClaim, 150, [
      link(fact.Corrects, 2),
    ])
  let reopened = input_of(stored([first, ..list.append(chain, [corrector])]))
  let built = card.build(reopened, reader(), mark.Marked(mark.Mark(100, 0)))

  assert row_seq(reopened, 1) == Ok(150)
  assert list.map(reopened.rows, fn(row) { row.settlement })
    == [input.SettlementCorrected(2, 10)]
  assert list.map(built.cards, card.is_new) == [True]
}

// A fact that replaces eleven others is a direct linker of each. A later link to
// that fact moves none of the eleven: it is a link to a linker, and only a
// `corrects` link to one is read.
pub fn a_link_to_a_linker_moves_nothing_test() {
  let blockers =
    list.map(between(10, 20), fn(n) {
      fact_at(n, fact.Blocker, fact.FromClaim, n, [])
    })
  let replacer =
    fact_at(
      50,
      fact.Milestone,
      fact.FromClaim,
      200,
      list.map(between(10, 20), fn(n) { link(fact.Replaces, n) }),
    )
  let later =
    fact_at(60, fact.Milestone, fact.FromResult, 300, [link(fact.Resolves, 50)])
  let base = list.map(between(1, 9), filler)
  let middle = list.map(between(21, 49), filler)
  let without = list.flatten([base, blockers, middle, [replacer]])
  let with = list.append(without, [later])
  let before = input_of(stored(without))
  let after = input_of(stored(with))

  assert list.map(between(10, 20), row_seq(before, _))
    == list.map(between(10, 20), fn(_) { Ok(200) })
  assert list.map(between(10, 20), row_seq(after, _))
    == list.map(between(10, 20), fn(_) { Ok(200) })
}

// A corrector still reopens a blocker and makes it new: the blocker was settled
// by a tool result, so it had no row, and the correction of its settler is a
// fact the reader has not seen.
pub fn a_corrector_reopens_a_blocker_and_makes_it_new_test() {
  let blocker = fact_at(1, fact.Blocker, fact.FromClaim, 40, [])
  let settler =
    fact_at(2, fact.Milestone, fact.FromResult, 60, [link(fact.Resolves, 1)])
  let corrector =
    fact_at(3, fact.Event, fact.FromClaim, 200, [link(fact.Corrects, 2)])
  let before = input_of(stored([blocker, settler]))
  let after = input_of(stored([blocker, settler, corrector]))
  let built = card.build(after, reader(), mark.Marked(mark.Mark(100, 0)))

  assert before.rows == []
  assert row_seq(after, 1) == Ok(200)
  assert list.map(built.cards, card.is_new) == [True]
}

// Every corrector counts, not only the latest. Two facts correct the settler,
// and the later one cites an older record, as a fact of one part can. The
// position is the newest of them all, so it cannot move back when the later
// corrector arrives.
pub fn every_corrector_counts_not_only_the_latest_test() {
  let blocker = fact_at(3, fact.Blocker, fact.FromClaim, 40, [])
  let settler =
    fact_at(5, fact.Milestone, fact.FromResult, 60, [link(fact.Resolves, 3)])
  let first =
    fact_at(7, fact.Event, fact.FromClaim, 200, [link(fact.Corrects, 5)])
  let second =
    fact_at(8, fact.Event, fact.FromClaim, 150, [link(fact.Corrects, 5)])
  let one = input_of(stored([blocker, settler, first]))
  let two = input_of(stored([blocker, settler, first, second]))

  assert row_seq(one, 3) == Ok(200)
  assert row_seq(two, 3) == Ok(200)
  assert list.map(two.rows, fn(row) { row.settlement })
    == [input.SettlementCorrected(5, 8)]
}

// ------------------------------------------------- cites and missing facts

/// A stored brief with lines written by hand.
fn brief_of(where: List(brief.Line), open: List(brief.Line)) -> brief.Brief {
  brief.Brief(777, 0, where, [], [], open, [], None, 0, "", [])
}

fn stored_line(cites: List(Int)) -> brief.Line {
  brief.Line("a line", cites, [])
}

// A fact number that a stored line cites and the caller did not give fails the
// view, and a line with no fact left on the lineage is checked before it is
// dropped.
pub fn a_cite_that_was_not_given_fails_the_view_test() {
  let facts = [fact_at(1, fact.Blocker, fact.FromClaim, 10, [])]
  let one =
    assemble.Stored(
      ..stored(facts),
      brief: Some(
        brief_of([stored_line([1, 9]), stored_line([7])], [stored_line([8])]),
      ),
    )

  assert assemble.assemble(one)
    == Error([
      assemble.NoSuchFact(assemble.ForLine(brief.Where, 1), 9),
      assemble.NoSuchFact(assemble.ForLine(brief.Where, 2), 7),
      assemble.NoSuchFact(assemble.ForLine(brief.Open, 1), 8),
    ])
}

// A fact that was given and is off the lineage is left out, and that is no
// failure, because it is normal after a rewind. A line that cites it and a fact
// on the lineage keeps only the one on the lineage, and a line that cites only
// facts off the lineage goes.
pub fn a_cite_off_the_lineage_is_left_out_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Blocker, fact.FromClaim, 500, []),
  ]
  let one =
    assemble.Stored(
      ..stored(facts),
      brief: Some(brief_of([stored_line([1, 2]), stored_line([2])], [])),
    )
  let got = input_of(one)

  assert case got.brief {
    Some(written) ->
      list.map(written.lines, fn(l) { #(l.index, l.cites) })
      == [#(1, [input.Cite(fact.Blocker, input.StillOpen)])]
    None -> False
  }
}

// A line that cites a fact on the lineage, a fact off it and a fact never given
// fails for the one never given and nothing else.
pub fn a_partly_present_line_names_only_the_missing_fact_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Blocker, fact.FromClaim, 500, []),
  ]
  let one =
    assemble.Stored(
      ..stored(facts),
      brief: Some(brief_of([stored_line([1, 2, 9])], [])),
    )

  assert assemble.assemble(one)
    == Error([assemble.NoSuchFact(assemble.ForLine(brief.Where, 1), 9)])
}

// ----------------------------------------------------------------- generated

/// One generated fact: what kind, which record, and what it links to.
type Spec {
  Spec(kind: Int, seq: Int, target: Int, rel: Int, basis: Int, second: Int)
}

fn spec_generator() -> qcheck.Generator(Spec) {
  qcheck.map6(
    qcheck.bounded_int(0, 5),
    qcheck.bounded_int(1, 300),
    qcheck.bounded_int(0, 30),
    qcheck.bounded_int(0, 3),
    qcheck.bounded_int(0, 2),
    qcheck.bounded_int(0, 89),
    Spec,
  )
}

fn specs_generator() -> qcheck.Generator(List(Spec)) {
  qcheck.generic_list(spec_generator(), qcheck.bounded_int(1, 14))
}

/// The relation a number names.
fn rel_of(n: Int) -> fact.Rel {
  case n % 3 {
    0 -> fact.Resolves
    1 -> fact.Replaces
    _ -> fact.Corrects
  }
}

/// The fact that a spec makes when it is number `n`. A fact links to earlier
/// facts only, with a link of any kind, and any basis.
fn fact_of(spec: Spec, n: Int) -> fact.Fact {
  let kind = case spec.kind {
    0 | 1 -> fact.Blocker
    2 -> fact.Caveat
    3 -> fact.Milestone
    4 -> fact.Event
    _ -> fact.Decision
  }
  let basis = case spec.basis {
    0 -> fact.FromResult
    _ -> fact.FromClaim
  }
  let links = case n > 1, spec.rel {
    True, 3 -> []
    True, _ -> [
      link(rel_of(spec.rel), 1 + spec.target % { n - 1 }),
      link(rel_of(spec.second / 30), 1 + spec.second % 30 % { n - 1 }),
    ]
    False, _ -> []
  }
  let one = fact_at(n, kind, basis, spec.seq, links)

  // A fact of one kind has its words withheld.
  case spec.kind == 1 {
    True -> fact.Fact(..one, says: fact.Withheld(fact.ByAgent))
    False -> one
  }
}

fn facts_of(specs: List(Spec)) -> List(fact.Fact) {
  list.index_map(specs, fn(spec, index) { fact_of(spec, index + 1) })
}

/// The sequence of the record an entry id names.
fn seq_of_entry(id: String) -> Int {
  case int.parse(string.drop_start(id, 1)) {
    Ok(seq) -> seq
    Error(Nil) -> 0
  }
}

/// The position of fact `n` by the rule, written out from the facts alone: the
/// newest record among its own cites, the cites of each fact with a link to it,
/// and the cites of each fact with a `corrects` link to one of those.
fn oracle_position(facts: List(fact.Fact), n: Int) -> Int {
  let own = list.filter(facts, fn(one) { one.n == n })
  let direct =
    list.filter(facts, fn(one) {
      list.any(one.links, fn(l) { l.to == n && l.to < one.n })
    })
  let direct_numbers = list.map(direct, fn(one) { one.n })
  let correctors =
    list.filter(facts, fn(one) {
      list.any(one.links, fn(l) {
        l.rel == fact.Corrects
        && l.to < one.n
        && list.contains(direct_numbers, l.to)
      })
    })

  list.flatten([own, direct, correctors])
  |> list.flat_map(fn(one) { one.cites })
  |> list.map(seq_of_entry)
  |> list.fold(0, int.max)
}

/// The lines of a brief written when `known` facts existed. Each cites a few of
/// them, in three sections.
fn brief_at(facts: List(fact.Fact), picks: List(Int)) -> brief.Brief {
  let derived = state.work_out(facts, lineage())
  let cited =
    list.map(picks, fn(pick) {
      "f" <> int.to_string(1 + pick % list.length(facts))
    })
    |> list.unique
  let item = line_of(cited, "A line.")

  brief.check(
    answer.Brief([item], [], [item], [item], [], 0),
    derived,
    [],
    777,
    100,
  ).brief
}

// Each row and each line has the position of the oracle's rule, and while the
// lineage only grows a position never moves to an older one, whatever later
// links of any kind and basis arrive. Lines are held to the same rule as rows.
pub fn positions_follow_the_rule_and_never_move_back_test() {
  qcheck.run(
    config(1),
    qcheck.tuple2(
      specs_generator(),
      qcheck.generic_list(qcheck.bounded_int(0, 40), qcheck.bounded_int(1, 4)),
    ),
    fn(drawn) {
      let #(specs, picks) = drawn
      let facts = facts_of(specs)
      let known = int.max(1, list.length(facts) / 2)
      let written = brief_at(list.take(facts, known), picks)
      let prefixes =
        list.map(between(known, list.length(facts)), fn(k) {
          list.take(facts, k)
        })
      let views =
        list.map(prefixes, fn(prefix) {
          let one = assemble.Stored(..stored(prefix), brief: Some(written))
          let got = input_of(one)
          let lines = case got.brief {
            Some(w) -> list.map(w.lines, fn(l) { #(#(l.section, l.index), l) })
            None -> []
          }

          #(prefix, got, lines)
        })

      // Every row and line has the oracle's position.
      list.each(views, fn(view) {
        let #(prefix, got, lines) = view

        list.each(got.rows, fn(row) {
          assert row.place.seq == oracle_position(prefix, row.fact)
        })
        list.each(lines, fn(pair) {
          let #(_, l) = pair
          let want =
            list.fold(
              list.filter(written_cites(written, l), fn(n) {
                n <= list.length(prefix)
              }),
              0,
              fn(best, n) { int.max(best, oracle_position(prefix, n)) },
            )

          assert l.place.seq == want
        })
      })

      // A position in a later prefix is not older than in an earlier one.
      list.each(list.index_map(views, fn(view, i) { #(i, view) }), fn(early) {
        list.each(list.drop(views, early.0 + 1), fn(late) {
          list.each(early.1.1.rows, fn(row) {
            case list.find({ late }.1.rows, fn(r) { r.fact == row.fact }) {
              Ok(found) -> {
                assert found.place.seq >= row.place.seq
              }
              Error(Nil) -> Nil
            }
          })
          list.each(early.1.2, fn(pair) {
            case list.key_find({ late }.2, pair.0) {
              Ok(found) -> {
                assert found.place.seq >= { pair.1 }.place.seq
              }
              Error(Nil) -> Nil
            }
          })
        })
      })
    },
  )
}

/// The fact numbers that the stored line of an assembled line cites.
fn written_cites(written: brief.Brief, one: input.Line) -> List(Int) {
  let lines = case one.section {
    brief.Where -> written.where
    brief.Decisions -> written.decisions
    brief.Results -> written.results
    brief.Open -> written.open
    brief.Changes -> written.changes
  }

  case list.drop(lines, one.index - 1) {
    [found, ..] -> found.cites
    [] -> []
  }
}

// When a fact is appended whose cites are all newer than every earlier record,
// any row or line whose settlement, kind or currency changes gets a higher
// position. The expected result is read from the cards built before and after,
// not from the index.
pub fn a_changed_card_gets_a_higher_position_test() {
  qcheck.run(
    config(2),
    qcheck.tuple3(
      specs_generator(),
      qcheck.generic_list(qcheck.bounded_int(0, 40), qcheck.bounded_int(1, 4)),
      qcheck.tuple4(
        qcheck.bounded_int(301, 400),
        qcheck.bounded_int(0, 40),
        qcheck.bounded_int(0, 2),
        qcheck.bounded_int(0, 1),
      ),
    ),
    fn(drawn) {
      let #(specs, picks, extra) = drawn
      let #(seq, target, rel, basis) = extra
      let facts = facts_of(specs)
      let n = list.length(facts) + 1
      let appended =
        fact_at(
          n,
          fact.Event,
          case basis {
            0 -> fact.FromResult
            _ -> fact.FromClaim
          },
          seq,
          [link(rel_of(rel), 1 + target % { n - 1 })],
        )
      let written = brief_at(facts, picks)
      let before =
        assemble.Stored(..stored(facts), brief: Some(written))
        |> input_of
        |> card.build(reader(), mark.Marked(mark.Mark(0, 0)))
      let after =
        assemble.Stored(
          ..stored(list.append(facts, [appended])),
          brief: Some(written),
        )
        |> input_of
        |> card.build(reader(), mark.Marked(mark.Mark(0, 0)))

      list.each(before.cards, fn(old) {
        case list.find(after.cards, fn(c) { card.ref(c) == card.ref(old) }) {
          Ok(new) ->
            case changed(old, new) {
              True -> {
                assert seq_of_card(new) > seq_of_card(old)
              }
              False -> Nil
            }
          Error(Nil) -> Nil
        }
      })
    },
  )
}

/// Whether a card's settlement, kind or currency differs between two builds.
fn changed(old: card.Card, new: card.Card) -> Bool {
  case old, new {
    card.Dated(content: card.OpenCard(settlement: a, ..), ..),
      card.Dated(content: card.OpenCard(settlement: b, ..), ..)
    | card.Dated(content: card.WaitingCard(settlement: a, ..), ..),
      card.Dated(content: card.WaitingCard(settlement: b, ..), ..)
    -> a != b
    card.Dated(content: card.LineCard(kind: k1, currency: c1, ..), ..),
      card.Dated(content: card.LineCard(kind: k2, currency: c2, ..), ..)
    -> k1 != k2 || c1 != c2
    _, _ -> False
  }
}

fn seq_of_card(one: card.Card) -> Int {
  case card.position(one) {
    Some(found) -> found.seq
    None -> 0
  }
}

// Facts, links, withheld words and briefs written by `brief.check` go through
// `assemble` and `card.build`. Every open fact is covered exactly once, by a row
// or by a model line under "Open or untested", and never by a code-written line.
// The kind, the settlement and the group of each card are the oracle's.
pub fn every_open_fact_is_covered_exactly_once_test() {
  qcheck.run(
    config(3),
    qcheck.tuple3(
      specs_generator(),
      qcheck.generic_list(qcheck.bounded_int(0, 40), qcheck.bounded_int(0, 4)),
      qcheck.bounded_int(0, 3),
    ),
    fn(drawn) {
      let #(specs, picks, section) = drawn
      let facts = facts_of(specs)
      let derived = state.work_out(facts, lineage())
      let cited =
        list.map(picks, fn(pick) {
          "f" <> int.to_string(1 + pick % list.length(facts))
        })
        |> list.unique
      let item = line_of(cited, "A line.")
      let given = case section {
        0 -> answer.Brief([], [], [], [item], [], 0)
        1 -> answer.Brief([item], [], [], [], [], 0)
        2 -> answer.Brief([], [], [item], [item], [], 0)
        _ -> answer.Brief([], [], [], [], [], 0)
      }
      let written = brief.check(given, derived, [], 777, 100).brief
      let one = assemble.Stored(..stored(facts), brief: Some(written))
      let got = input_of(one)
      let built = card.build(got, reader(), mark.NoMark)
      let open = list.filter(derived, state.is_open)
      let covered = list.flat_map(written.open, fn(l) { l.cites })

      // Rows are exactly the open facts no model line stands in for.
      assert list.map(got.rows, fn(row) { row.fact })
        == list.filter_map(open, fn(d) {
          case list.contains(covered, d.fact.n) {
            True -> Error(Nil)
            False -> Ok(d.fact.n)
          }
        })

      // Each open fact is covered exactly once.
      list.each(open, fn(d) {
        let by_row = list.count(got.rows, fn(row) { row.fact == d.fact.n })
        let by_line = list.count(covered, fn(n) { n == d.fact.n })

        assert by_row + int.min(by_line, 1) == 1
      })

      // Every stored line reached the cards as a line, and no other did.
      assert case got.brief {
        Some(w) ->
          list.length(w.lines)
          == list.length(
            list.flatten([
              written.where,
              written.decisions,
              written.results,
              written.open,
              written.changes,
            ]),
          )
        None -> False
      }

      // Each row's card is the oracle's, from the fact's own record.
      list.each(got.rows, fn(row) {
        let d = list.find(open, fn(d) { d.fact.n == row.fact })

        case d {
          Ok(d) -> {
            let want_kind = case d.fact.says {
              fact.Withheld(..) -> card.MayBeWaiting
              fact.Says(..) ->
                case d.fact.kind {
                  fact.Blocker -> card.Blocker
                  _ -> card.Caveat
                }
            }
            let found =
              list.filter(built.cards, fn(c) {
                card.ref(c) == card.FactRef(row.fact)
              })

            assert list.map(found, card.kind) == [want_kind]
            assert row.settlement
              == case d.standing {
                state.ClaimedClosed(by:, ..) -> input.AgentSaysSettled(by)
                state.Reopened(by:, corrected_by:, ..) ->
                  input.SettlementCorrected(by, corrected_by)
                _ -> input.Unsettled
              }
          }
          Error(Nil) -> panic as "a row of an open fact"
        }
      })
    },
  )
}

// A card is new when the newest record of its fact's position is above the mark,
// whatever its own records say.
pub fn a_row_is_new_when_its_position_passes_the_mark_test() {
  qcheck.run(
    config(4),
    qcheck.tuple2(specs_generator(), qcheck.bounded_int(0, 300)),
    fn(drawn) {
      let #(specs, at_mark) = drawn
      let facts = facts_of(specs)
      let got = input_of(stored(facts))
      let built = card.build(got, reader(), mark.Marked(mark.Mark(at_mark, 0)))

      list.each(got.rows, fn(row) {
        let found =
          list.filter(built.cards, fn(c) {
            card.ref(c) == card.FactRef(row.fact)
          })

        assert list.map(found, card.is_new)
          == [oracle_position(facts, row.fact) > at_mark]
      })
    },
  )
}

/// The numbers from `from` to `to`, both included.
fn between(from: Int, to: Int) -> List(Int) {
  list.map(base.upto(to - from + 1), fn(i) { from + i - 1 })
}
