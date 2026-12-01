//// Examples for the rules of note section 4.7 that the properties do not name
//// one by one: kind words, positions with missing records, reopened problems,
//// the mark and the new count, names that never decide, and shared wording.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insight_card_support as support
import insight_support
import qcheck
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/fit
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/open_now
import session_view/insight/progress
import session_view/insight/state

const sweep_seed = 20_261_203

fn nothing() -> input.Input {
  input.Input(None, [], [], [], [], state.Counts(0, 0), [])
}

fn line(
  section: brief.Section,
  index: Int,
  cites: List(input.Cite),
  seq: Int,
) -> input.Line {
  input.Line(section, index, "text", cites, support.at(seq), input.Current)
}

fn with_lines(lines: List(input.Line)) -> input.Input {
  input.Input(..nothing(), brief: Some(input.Written(9, None, lines)))
}

fn kinds(built: card.Built) -> List(card.Kind) {
  list.map(built.cards, card.kind)
}

fn stamp(entry: String, seq: Int) -> input.Stamp {
  input.Stamp(entry, seq, 1000 + seq, fact.ByAgent)
}

fn fact_of(n: Int, kind: fact.Kind, cites: List(String)) -> fact.Fact {
  fact.Fact(
    n:,
    kind:,
    says: fact.Says("fact", None),
    basis: fact.FromClaim,
    cites:,
    quote: "q",
    links: [],
    at: 0,
  )
}

// A line is named by the kind its cited facts share, and by its section when
// they differ or when the kind is a blocker or a caveat outside "Open or
// untested". Nothing outside that section is called a blocker or a caveat.
pub fn a_line_is_named_by_its_facts_or_its_section_test() {
  let milestone = [input.Cite(fact.Milestone, input.NotOpen)]
  let mixed = [
    input.Cite(fact.Milestone, input.NotOpen),
    input.Cite(fact.Event, input.NotOpen),
  ]
  let blocker = [input.Cite(fact.Blocker, input.StillOpen)]
  let built =
    card.build(
      with_lines([
        line(brief.Results, 1, milestone, 1),
        line(brief.Results, 2, mixed, 2),
        line(brief.Results, 3, blocker, 3),
        line(brief.Where, 1, blocker, 4),
        line(brief.Decisions, 1, [], 5),
        line(brief.Changes, 1, [input.Cite(fact.Caveat, input.StillOpen)], 6),
        line(brief.Open, 1, blocker, 7),
        line(brief.Open, 2, [input.Cite(fact.Caveat, input.StillOpen)], 8),
        line(brief.Open, 3, [input.Cite(fact.Blocker, input.NotOpen)], 9),
      ]),
      "p0",
      None,
    )

  assert kinds(built)
    == [
      // Where it stands, then the results, then the open lines, then the
      // agent's choices, then the changes.
      card.Status,
      card.Milestone,
      card.Outcome,
      card.Outcome,
      card.Blocker,
      card.Caveat,
      card.Caveat,
      card.Decision,
      card.Change,
    ]
}

// A claim's kind is its act and an answer's is "Answered". No kind word is
// "You decided".
pub fn claims_use_their_act_and_answers_say_answered_test() {
  let words =
    list.map(
      [
        card.Asked,
        card.Chose,
        card.Approved,
        card.Limited,
        card.RuledOut,
        card.Corrected,
        card.Answered,
      ],
      card.kind_words,
    )

  assert words
    == [
      "Asked", "Chose", "Approved", "Limited", "Ruled out", "Corrected",
      "Answered",
    ]
  assert !list.any(words, string.contains(_, "decided"))
}

// A claim and an agent's choice are never one card and never one group.
pub fn a_claim_and_an_agents_choice_are_separate_cards_test() {
  let claim =
    input.Said(
      fact.Claim(1, fact.Limited, "limit", "p0", "Alice", "m1", "do 1", None, 5),
      support.at(5),
    )
  let built =
    card.build(
      input.Input(..with_lines([line(brief.Decisions, 1, [], 4)]), claims: [
        claim,
      ]),
      "p0",
      None,
    )

  assert list.map(built.cards, card.group)
    == [card.AgentChoices, card.FromMessages(card.Reader)]
}

// The reader is the principal that matches, and never a name. Another
// principal with the reader's name is another person.
pub fn principals_decide_who_a_message_is_from_test() {
  let said = fn(n, principal, name) {
    input.Said(
      fact.Claim(n, fact.Asked, "t", principal, name, "m", "quote", None, 1),
      support.at(n),
    )
  }
  let built =
    card.build(
      input.Input(..nothing(), claims: [
        said(1, "p0", "Alice"),
        said(2, "p9", "Alice"),
      ]),
      "p0",
      None,
    )

  assert list.map(built.cards, card.group)
    == [
      card.FromMessages(card.Reader),
      card.FromMessages(card.Person("p9", "Alice")),
    ]
  assert card.group_title(card.FromMessages(card.Person("p9", "Alice")))
    == "From Alice's messages"
}

// With no mark there is no new count. With a mark and nothing new the count is
// zero. The two are different values.
pub fn no_mark_is_not_a_zero_count_test() {
  let one = input.Input(..nothing(), gaps: [input.Gap(1, 5, support.at(5))])

  assert card.build(one, "p0", None).counts.new == card.NotMarked
  assert card.build(one, "p0", Some(mark.Mark(5))).counts.new
    == card.NewCards(0)
  assert card.build(one, "p0", Some(mark.Mark(4))).counts.new
    == card.NewCards(1)
}

// An open problem stays in its group when it is no longer new, and a gap does
// too. Age is a field and does not move a card.
pub fn open_problems_stay_in_their_groups_when_not_new_test() {
  let row =
    input.Row(
      1,
      input.OpenBlocker,
      fact.Withheld(fact.ByAgent),
      "blocked pending approval",
      input.Unsettled,
      support.at(3),
    )
  let built =
    card.build(
      input.Input(..nothing(), rows: [row], gaps: [
        input.Gap(1, 2, support.at(2)),
      ]),
      "p0",
      Some(mark.Mark(50)),
    )

  assert list.map(built.cards, card.group)
    == [card.WaitingOnYou, card.CountedByLoom]
  assert list.map(built.cards, card.is_new) == [False, False]
  assert list.all(built.cards, card.is_pressing)
}

// A card keeps its identity when other cards come and go, and a line names the
// brief that wrote it.
pub fn a_cards_identity_does_not_depend_on_other_cards_test() {
  let one = line(brief.Results, 2, [], 4)
  let alone = card.build(with_lines([one]), "p0", None)
  let crowded =
    card.build(
      with_lines([
        line(brief.Results, 1, [], 1),
        one,
        line(brief.Where, 1, [], 2),
      ]),
      "p0",
      None,
    )
  let find = fn(built: card.Built) {
    list.find(built.cards, fn(c) {
      card.ref(c) == card.LineRef(9, brief.Results, 2)
    })
  }

  assert find(alone) == find(crowded)
  assert card.ref_key(card.LineRef(9, brief.Results, 2)) == "b9.r2"
  assert card.ref_key(card.FactRef(41)) == "f41"
  assert card.ref_key(card.ClaimRef(7)) == "c7"
  assert card.ref_key(card.AnswerRef("ask-0123456789")) == "a:ask-0123456789"
  assert card.ref_key(card.GapRef(7100)) == "g7100"
  assert card.ref_key(card.CountRef(card.ContinuesAfterFailure))
    == "h:continues"
}

// A count has no position, no age and is never new, and a count of nothing
// makes no card.
pub fn a_count_has_no_position_and_zero_makes_no_card_test() {
  let some =
    card.build(
      input.Input(..nothing(), harness: state.Counts(12, 3)),
      "p0",
      Some(mark.Mark(0)),
    )
  let none = card.build(nothing(), "p0", None)

  assert list.map(some.cards, card.position) == [None, None]
  assert list.map(some.cards, card.is_new) == [False, False]
  assert some.counts.new == card.NewCards(0)
  assert none.cards == []
  assert card.count_words(card.Count(card.FailedResponses, 12))
    == "12 model responses failed."
}

// The position of a card is the newest record its facts cite, and a record with
// no stamp is an error, never a guess: a missing record could be the newest.
pub fn place_of_takes_the_newest_record_or_names_whats_missing_test() {
  let table = input.stamps([stamp("e1", 10), stamp("e2", 30), stamp("e3", 20)])

  assert input.place_of(["e1", "e3"], table) == Ok(support.at(20))
  assert input.place_of(["e2", "e1", "e3"], table) == Ok(support.at(30))
  assert input.place_of(["e1", "e9", "e8"], table)
    == Error(input.Missing(["e9", "e8"]))
  assert input.place_of([], table) == Error(input.Missing([]))
}

// The same, over generated tables and citations, against an oracle that
// filters and compares directly.
pub fn place_of_matches_an_oracle_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))

  qcheck.run(
    config,
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 9), qcheck.bounded_int(0, 6)),
      qcheck.generic_list(qcheck.bounded_int(0, 9), qcheck.bounded_int(0, 8)),
    ),
    fn(drawn) {
      let #(known, cited) = drawn
      let table =
        input.stamps(
          list.map(list.unique(known), fn(n) { stamp(entry(n), n * 7 + 1) }),
        )
      let missing =
        list.filter(cited, fn(n) { !list.contains(known, n) })
        |> list.map(entry)
      let got = input.place_of(list.map(cited, entry), table)

      case cited, missing {
        [], _ -> {
          assert got == Error(input.Missing([]))
        }
        _, [_, ..] -> {
          assert got == Error(input.Missing(missing))
        }
        _, [] -> {
          let newest =
            list.fold(cited, 0, fn(best, n) { int.max(best, n * 7 + 1) })

          assert got == Ok(support.at(newest))
        }
      }
    },
  )
}

fn entry(n: Int) -> String {
  "e" <> int.to_string(n)
}

// A reopened blocker or caveat takes the newer of its own records and the fact
// that reopened it, so it is new again even when the reader's mark is above its
// own records. A settled-by-the-agent row keeps its own position.
pub fn a_reopened_problem_is_new_again_test() {
  let blocker = fact_of(1, fact.Blocker, ["e1"])
  let settler = fact_of(2, fact.Milestone, ["e2"])
  let corrector = fact_of(3, fact.Event, ["e3"])
  let table = input.stamps([stamp("e1", 10), stamp("e2", 20), stamp("e3", 40)])
  let facts = dict.from_list([#(1, blocker), #(2, settler), #(3, corrector)])
  let reopened =
    input.row_of(
      state.Derived(blocker, state.Reopened(fact.Resolves, 2, 3)),
      facts,
      table,
    )
  let claimed =
    input.row_of(
      state.Derived(blocker, state.ClaimedClosed(fact.Resolves, 2)),
      facts,
      table,
    )

  assert reopened
    == Ok(input.Row(
      1,
      input.OpenBlocker,
      fact.Says("fact", None),
      "q",
      input.SettlementCorrected(2, 3),
      support.at(40),
    ))
  assert result_place(claimed) == Ok(support.at(10))

  let built =
    card.build(
      input.Input(..nothing(), rows: list.filter_map([reopened], fn(r) { r })),
      "p0",
      Some(mark.Mark(30)),
    )

  assert list.map(built.cards, card.is_new) == [True]
  assert built.counts.new == card.NewCards(1)
}

fn result_place(
  got: Result(input.Row, input.RowError),
) -> Result(input.Position, Nil) {
  case got {
    Ok(row) -> Ok(row.place)
    Error(_) -> Error(Nil)
  }
}

// A fact that is not an open blocker or caveat has no row, and a missing record
// or a missing corrector is an error.
pub fn row_of_refuses_what_is_not_open_or_not_placed_test() {
  let milestone = fact_of(1, fact.Milestone, ["e1"])
  let blocker = fact_of(2, fact.Blocker, ["e1"])
  let table = input.stamps([stamp("e1", 10)])
  let none = dict.new()

  assert input.row_of(state.Derived(milestone, state.Current), none, table)
    == Error(input.NotAnOpenProblem)
  assert input.row_of(
      state.Derived(blocker, state.Closed(fact.Resolves, 3)),
      none,
      table,
    )
    == Error(input.NotAnOpenProblem)
  assert input.row_of(state.Derived(blocker, state.Current), none, dict.new())
    == Error(input.Unplaced(input.Missing(["e1"])))
  assert input.row_of(
      state.Derived(blocker, state.Reopened(fact.Resolves, 4, 5)),
      none,
      table,
    )
    == Error(input.NoSuchFact(5))
}

// A gap's position is its last record, and when that record has no stamp the
// gap's own last sequence stands in.
pub fn gap_of_uses_its_last_record_test() {
  let gap = progress.Gap(10, 20, "e20", 999)

  assert input.gap_of(gap, input.stamps([stamp("e20", 20)]))
    == input.Gap(10, 20, support.at(20))
  assert input.gap_of(gap, dict.new())
    == input.Gap(10, 20, input.Position(20, 999))
}

// The strip has a place for Loom's lines that holds nothing here, and the app
// fills it with its own type.
pub fn the_strip_has_a_typed_place_for_loom_lines_test() {
  let strip: open_now.OpenNow(Nil) = open_now.of_cards([])
  let filled = open_now.with_loom(strip, ["an approval", "an ask"])

  assert strip.loom == []
  assert filled.loom == ["an approval", "an ask"]
  assert filled.waiting == open_now.Listing([], 0)
}

// A line's words are cut to a short line with a mark.
pub fn open_now_words_are_short_test() {
  let long = string.repeat("w", 300)

  assert string.length(open_now.short(long)) == open_now.line_graphemes
  assert string.ends_with(open_now.short(long), "…")
  assert open_now.short("short") == "short"
}

// The words that both apps share.
pub fn shared_words_test() {
  assert card.group_title(card.WaitingOnYou) == "May be waiting on you"
  assert card.group_title(card.CountedByLoom) == "Counted by Loom"
  assert card.settlement_words(input.AgentSaysSettled(5))
    == "The agent says this is settled (f5), which no tool result shows."
  assert card.settlement_words(input.SettlementCorrected(2, 3))
    == "It was marked settled by f2, and that was later corrected by f3."
  assert card.kind_words(card.CouldNotBeRead) == "Could not be read"
  assert card.gap_words(1, 4) == "Records 1 to 4 could not be read."
}

// A session at the stored limits, 1,000 facts and 400 claims, builds, trims and
// lists in one pass each. This is a correctness check at that size, and it would
// not finish on JavaScript if any step used the stack in proportion to its input.
pub fn a_session_at_the_stored_limits_builds_test() {
  let rows =
    list.map(insight_support.upto(1000), fn(n) {
      input.Row(
        n,
        input.OpenCaveat,
        fact.Says("row", None),
        "quote",
        input.Unsettled,
        support.at(n),
      )
    })
  let claims =
    list.map(insight_support.upto(400), fn(n) {
      input.Said(
        fact.Claim(n, fact.Asked, "t", "p1", "Amy", "m", "quote", None, n),
        support.at(2000 + n),
      )
    })
  let one =
    input.Input(
      ..nothing(),
      rows:,
      claims:,
      newer: list.map(insight_support.upto(2000), fn(n) { n }),
    )
  let built = card.build(one, "p0", Some(mark.Mark(500)))
  let fitted =
    fit.fit(
      built.cards,
      fit.Measure(string.byte_size, fn(_) { 100 }),
      fit.Limits(60_000, 1600),
    )

  assert list.length(built.cards) == 1400
  assert built.counts.newer_facts == 1000
  assert list.length(fitted.delivered) == 600
  assert list.length(fitted.left_out) == 800
  assert open_now.of_cards(built.cards).problems.total == 1000
}
