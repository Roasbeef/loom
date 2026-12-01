//// The cards' input built from slice 1's own values: real facts through
//// `state.work_out`, briefs through `brief.check` (so they hold the rows that
//// code adds), `assemble.assemble` and `card.build`. The generated tests use an
//// oracle that closes the links by a plain fixed point and reads each fact from
//// the generated spec, and does not call the code under test.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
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

/// What slice 1 stores and derives, with nothing but facts.
fn stored(facts: List(fact.Fact)) -> assemble.Stored {
  assemble.Stored(
    None,
    state.work_out(facts, lineage()),
    [],
    [],
    [],
    state.Counts(0, 0),
    lineage(),
    stamps(),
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

/// A brief as `brief.check` stores it, so it holds the rows that code adds.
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

// A brief as slice 1 stores it holds a code-written row for every open fact the
// model did not cite. Those rows are not lines of the cards: the facts they stand
// for are rows, built from the current state, and a withheld one is a waiting
// row with no text.
pub fn code_written_lines_are_not_lines_test() {
  let facts = [
    fact_at(1, fact.Blocker, fact.FromClaim, 10, []),
    fact_at(2, fact.Caveat, fact.FromClaim, 11, []),
    fact.Fact(
      ..fact_at(3, fact.Caveat, fact.FromClaim, 12, []),
      says: fact.Withheld(fact.ByPerson("Alice")),
    ),
  ]
  let derived = state.work_out(facts, lineage())
  let written = checked(derived, [], [line_of(["f1"], "The blocker is open.")])

  // The stored brief holds the model's line and two code rows.
  assert list.map(written.open, fn(line) { line.from })
    == [brief.Model, brief.Code, brief.Code]

  let one = assemble.Stored(..stored(facts), brief: Some(written))
  let built = card.build(input_of(one), reader(), None)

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
      assert author == fact.ByPerson("Alice")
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
  let built = card.build(got, reader(), None)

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
  let at_mark = Some(mark.Mark(100))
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
      card.build(again, reader(), Some(mark.Mark(100))).cards,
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
  let built = card.build(got, reader(), Some(mark.Mark(150)))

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
  let rewound = assemble.Stored(..stored([]), brief: Some(written))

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
      gaps: [progress.Gap(1, 5, "e999", 0)],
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

// Records off the lineage take their cards with them, and an empty principal or
// a repeated reference is refused where it enters.
pub fn off_lineage_empty_and_repeated_items_test() {
  let claim =
    fact.Claim(1, fact.Asked, "t", "p1", "Amy", "e5", "quote", None, 1)
  let off =
    fact.Claim(2, fact.Asked, "t", "p1", "Amy", "gone", "quote", None, 1)
  let empty = fact.Claim(3, fact.Asked, "t", "", "Amy", "e6", "quote", None, 1)
  let chosen = assemble.Chosen("ask-1", "p1", "Amy", "q", "a", "e7")
  let gap = progress.Gap(1, 5, "e9", 0)
  let ok =
    assemble.Stored(
      ..stored([]),
      claims: [claim, off],
      answers: [chosen],
      gaps: [gap, progress.Gap(2, 6, "gone", 0)],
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

  assert assemble.assemble(bad)
    == Error([
      assemble.EmptyPrincipal(assemble.ForClaim(3)),
      assemble.Duplicate(assemble.ForClaim(1)),
      assemble.EmptyPrincipal(assemble.ForAnswer("ask-2")),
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
      assemble.Stored(..stored([]), facts: list.append(derived, derived)),
    )
    |> is_error
}

fn is_error(found: Result(a, b)) -> Bool {
  case found {
    Ok(_) -> False
    Error(_) -> True
  }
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
    qcheck.bounded_int(0, 30),
    Spec,
  )
}

fn specs_generator() -> qcheck.Generator(List(Spec)) {
  qcheck.generic_list(spec_generator(), qcheck.bounded_int(1, 14))
}

/// The facts of a spec list. Fact `n` links to earlier facts only.
fn facts_of(specs: List(Spec)) -> List(fact.Fact) {
  list.index_map(specs, fn(spec, index) {
    let n = index + 1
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
    let rel = case spec.rel {
      0 -> fact.Resolves
      1 -> fact.Replaces
      _ -> fact.Corrects
    }
    let links = case n > 1, spec.rel {
      True, 3 -> []
      True, _ -> [
        link(rel, 1 + spec.target % { n - 1 }),
        link(fact.Resolves, 1 + spec.second % { n - 1 }),
      ]
      False, _ -> []
    }
    let one = fact_at(n, kind, basis, spec.seq, links)

    // A fact of every fifth kind has its words withheld.
    case spec.kind == 1 {
      True -> fact.Fact(..one, says: fact.Withheld(fact.ByAgent))
      False -> one
    }
  })
}

/// The position of a fact's story, by a plain fixed point: start from the fact,
/// and keep adding the facts that link to one already in, until nothing is added.
fn oracle_story(facts: List(fact.Fact), n: Int) -> Int {
  let members = grow(facts, [n])
  let seqs =
    list.filter(facts, fn(one) { list.contains(members, one.n) })
    |> list.flat_map(fn(one) { one.cites })
    |> list.map(fn(id) {
      case int.parse(string.drop_start(id, 1)) {
        Ok(seq) -> seq
        Error(Nil) -> 0
      }
    })

  list.fold(seqs, 0, int.max)
}

fn grow(facts: List(fact.Fact), members: List(Int)) -> List(Int) {
  let more =
    list.filter(facts, fn(one) {
      !list.contains(members, one.n)
      && list.any(one.links, fn(l) {
        l.to < one.n && list.contains(members, l.to)
      })
    })

  case more {
    [] -> members
    [_, ..] ->
      grow(facts, list.append(list.map(more, fn(one) { one.n }), members))
  }
}

// Each row's position is the oracle's story position, and while the lineage only
// grows, a fact's position never moves to an older one, whatever later links
// arrive. This is the property of the review's second sequence over random
// facts, links of every kind and basis, and withheld words.
pub fn a_positions_never_move_back_as_the_lineage_grows_test() {
  qcheck.run(config(1), specs_generator(), fn(specs) {
    let facts = facts_of(specs)
    let prefixes =
      list.map(base.upto(list.length(facts)), fn(k) { list.take(facts, k) })
    let seen =
      list.map(prefixes, fn(prefix) {
        let got = input_of(stored(prefix))

        list.map(got.rows, fn(row) { #(row.fact, row.place.seq) })
      })

    // Every row has the oracle's position.
    list.each(list.zip(prefixes, seen), fn(pair) {
      list.each(pair.1, fn(row) {
        assert row.1 == oracle_story(pair.0, row.0)
      })
    })

    // A fact's position in a later prefix is not older than in an earlier one.
    list.each(list.index_map(seen, fn(rows, i) { #(i, rows) }), fn(early) {
      list.each(list.drop(seen, early.0 + 1), fn(late) {
        list.each(early.1, fn(row) {
          case list.key_find(late, row.0) {
            Ok(seq) -> {
              assert seq >= row.1
            }
            Error(Nil) -> Nil
          }
        })
      })
    })
  })
}

// Facts, links, withheld words and briefs written by `brief.check` go through
// `state.work_out`, `assemble` and `card.build`. Every open fact is covered
// exactly once, by a row or by a model line under "Open or untested", and never
// by a code-written line. The group, the kind, the settlement words, the author
// and the position of each card are the oracle's.
pub fn every_open_fact_is_covered_exactly_once_test() {
  qcheck.run(
    config(2),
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
      let built = card.build(got, reader(), None)
      let open = list.filter(derived, state.is_open)
      let model_open =
        list.filter(written.open, fn(l) { l.from == brief.Model })
      let covered = list.flat_map(model_open, fn(l) { l.cites })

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

      // No code row reached the cards as a line.
      assert case got.brief {
        Some(w) ->
          list.length(w.lines)
          == list.count(
            list.flatten([
              written.where,
              written.decisions,
              written.results,
              written.open,
              written.changes,
            ]),
            fn(l) { l.from == brief.Model },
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

// Facts, a reader's mark and cards: a card whose story holds a record above the
// mark is new, whatever its own records say.
pub fn a_row_is_new_when_its_story_passes_the_mark_test() {
  qcheck.run(
    config(3),
    qcheck.tuple2(specs_generator(), qcheck.bounded_int(0, 300)),
    fn(drawn) {
      let #(specs, at_mark) = drawn
      let facts = facts_of(specs)
      let got = input_of(stored(facts))
      let built = card.build(got, reader(), Some(mark.Mark(at_mark)))

      list.each(got.rows, fn(row) {
        let found =
          list.filter(built.cards, fn(c) {
            card.ref(c) == card.FactRef(row.fact)
          })

        assert list.map(found, card.is_new)
          == [oracle_story(facts, row.fact) > at_mark]
      })
    },
  )
}

// `dict` is used to keep the import honest across targets.
pub fn the_stamp_table_has_every_record_test() {
  let table =
    list.fold(stamps(), dict.new(), fn(t, s) { dict.insert(t, s.entry, s.seq) })

  assert dict.get(table, "e150") == Ok(150)
  assert dict.size(table) == 400
}
