//// Examples for the rules of note section 4.7 that the properties do not name
//// one by one: kind words, the mark and the new count, names that never decide,
//// groups with one name, and shared wording. The positions and states that
//// come from slice 1 are in `insight_assemble_test`.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import insight_card_support as support
import insight_support
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/fit
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/open_now
import session_view/insight/progress
import session_view/insight/state

fn nothing() -> input.Input {
  input.Input(None, [], [], [], [], state.Counts(0, 0), [])
}

fn line(
  section: brief.Section,
  index: Int,
  cites: List(input.Cite),
  seq: Int,
) -> input.Line {
  input.Line(section, index, "text", cites, support.at(seq), input.Current, 0)
}

fn with_lines(lines: List(input.Line)) -> input.Input {
  input.Input(..nothing(), brief: Some(input.Written(9, 1, None, lines)))
}

fn kinds(built: card.Built) -> List(card.Kind) {
  list.map(built.cards, card.kind)
}

fn said(n: Int, principal: String, name: String) -> input.Said {
  input.Said(
    fact.Claim(n, fact.Asked, "t", principal, name, "m", "quote", None, 1),
    support.at(n),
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
      support.reader(),
      mark.NoMark,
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
      card.Settled,
      card.Decision,
      card.Change,
    ]
}

// A line under "Open or untested" whose facts have all closed stays visible, is
// not called open, and is counted as no open problem. The card and the state
// agree.
pub fn a_settled_open_line_is_not_an_open_problem_test() {
  let built =
    card.build(
      with_lines([
        line(brief.Open, 1, [input.Cite(fact.Caveat, input.NotOpen)], 3),
      ]),
      support.reader(),
      mark.Marked(mark.Mark(0, 0)),
    )
  let strip =
    open_now.of_fitted(fit.fit(
      built.cards,
      fit.Measure(string.byte_size, fn(_) { 1 }),
      fit.Limits(100, 100),
    ))

  assert kinds(built) == [card.Settled]
  assert list.map(built.cards, card.pressing) == [card.Calm]
  assert built.counts.open_problem_cards == 0
  assert strip.problems == open_now.Listing([], 0, 0)
  assert card.kind_words(card.Settled) == "Settled"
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
  let built =
    card.build(
      input.Input(..with_lines([line(brief.Decisions, 1, [], 4)]), claims: [
        said(1, "p0", "Alice"),
      ]),
      support.reader(),
      mark.NoMark,
    )

  assert list.map(built.cards, card.group)
    == [card.AgentChoices, card.FromMessages(card.Reader)]
}

// The reader is the principal that matches, and never a name. Another
// principal drawn under the reader's name is another person, and a name such as
// "you" is only a name.
pub fn principals_decide_who_a_message_is_from_test() {
  let built =
    card.build(
      input.Input(..nothing(), claims: [
        said(1, "p0", "Alice"),
        said(2, "p9", "Alice"),
        said(3, "p8", "you"),
      ]),
      support.reader(),
      mark.NoMark,
    )

  assert list.map(built.cards, card.group)
    == [
      card.FromMessages(card.Reader),
      card.FromMessages(card.Person("p9", "Alice", card.Numbered(2, 2))),
      card.FromMessages(card.Person("p8", "you", card.Distinct)),
    ]
}

// Two principals drawn under one name get titles that tell them apart without
// showing an id as a name, and one name alone has no number.
pub fn the_same_name_gets_numbered_titles_test() {
  let built =
    card.build(
      input.Input(..nothing(), claims: [
        said(1, "p2", "Amy"),
        said(2, "p1", "Amy"),
        said(3, "p3", "Bea"),
      ]),
      support.reader(),
      mark.NoMark,
    )
  let titles =
    list.map(built.cards, card.group)
    |> list.map(card.group_title)

  assert titles
    == [
      "From Amy's messages (1 of 2)",
      "From Amy's messages (2 of 2)",
      "From Bea's messages",
    ]
}

// A person's drawn name is the name on their newest message, whatever the
// older messages said.
pub fn a_name_is_the_newest_name_test() {
  let early = said(1, "p1", "Old")
  let late = said(5, "p1", "New")
  let built =
    card.build(
      input.Input(..nothing(), claims: [late, early]),
      support.reader(),
      mark.NoMark,
    )

  assert list.map(built.cards, card.group)
    == [
      card.FromMessages(card.Person("p1", "New", card.Distinct)),
      card.FromMessages(card.Person("p1", "New", card.Distinct)),
    ]
}

// Names compare by code point on both targets, so the order of other people's
// groups is the same wherever it is built.
pub fn text_compares_by_code_point_test() {
  assert card.compare_text("a", "b") == order.Lt
  assert card.compare_text("b", "a") == order.Gt
  assert card.compare_text("ab", "a") == order.Gt
  assert card.compare_text("", "") == order.Eq
  assert card.compare_text("\u{E000}", "\u{1F600}") == order.Lt
}

// With no mark there is no new count. With a mark and nothing new the count is
// zero. The two are different values.
pub fn no_mark_is_not_a_zero_count_test() {
  let one =
    input.Input(..nothing(), gaps: [input.Gap(1, 5, support.at(5), None)])

  assert card.build(one, support.reader(), mark.NoMark).counts.new
    == card.NotMarked
  assert card.build(one, support.reader(), mark.Marked(mark.Mark(5, 0))).counts.new
    == card.NewCards(0)
  assert card.build(one, support.reader(), mark.Marked(mark.Mark(4, 0))).counts.new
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
      None,
    )
  let built =
    card.build(
      input.Input(..nothing(), rows: [row], gaps: [
        input.Gap(1, 2, support.at(2), None),
      ]),
      support.reader(),
      mark.Marked(mark.Mark(50, 0)),
    )

  assert list.map(built.cards, card.group)
    == [card.WaitingOnYou, card.CountedByLoom]
  assert list.map(built.cards, card.is_new) == [False, False]
  assert list.map(built.cards, card.pressing)
    == [card.OpenProblem, card.UnreadStretch]
}

// A card keeps its identity when other cards come and go, and a line names the
// brief that wrote it.
pub fn a_cards_identity_does_not_depend_on_other_cards_test() {
  let one = line(brief.Results, 2, [], 4)
  let alone = card.build(with_lines([one]), support.reader(), mark.NoMark)
  let crowded =
    card.build(
      with_lines([
        line(brief.Results, 1, [], 1),
        one,
        line(brief.Where, 1, [], 2),
      ]),
      support.reader(),
      mark.NoMark,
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

// A count has no position, no age and is never new, and a count of nothing makes
// no card.
pub fn a_count_has_no_position_and_zero_makes_no_card_test() {
  let some =
    card.build(
      input.Input(..nothing(), harness: state.Counts(12, 3)),
      support.reader(),
      mark.Marked(mark.Mark(0, 0)),
    )
  let none = card.build(nothing(), support.reader(), mark.NoMark)

  assert list.map(some.cards, card.position) == [None, None]
  assert list.map(some.cards, card.is_new) == [False, False]
  assert some.counts.new == card.NewCards(0)
  assert none.cards == []
  assert card.count_words(card.Count(card.FailedResponses, 12))
    == "12 model responses failed."
}

// An empty principal is not a principal.
pub fn an_empty_principal_is_refused_test() {
  assert input.principal("") == Error(Nil)
  assert result_id(input.principal("p1")) == Ok("p1")
}

fn result_id(found: Result(input.Principal, Nil)) -> Result(String, Nil) {
  case found {
    Ok(one) -> Ok(input.principal_id(one))
    Error(Nil) -> Error(Nil)
  }
}

// A session at the stored limits, 1,000 facts and 400 claims, builds, trims and
// lists in one pass each. This is a correctness check at that size, and it
// would not finish on JavaScript if any step used the stack in proportion to its
// input.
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
        None,
      )
    })
  let claims =
    list.map(insight_support.upto(400), fn(n) {
      input.Said(
        fact.Claim(n, fact.Asked, "t", "p1", "Amy", "m", "quote", None, n),
        support.at(2000 + n),
      )
    })
  let one = input.Input(..nothing(), rows:, claims:)
  let built = card.build(one, support.reader(), mark.Marked(mark.Mark(500, 0)))
  let fitted =
    fit.fit(
      built.cards,
      fit.Measure(string.byte_size, fn(_) { 100 }),
      fit.Limits(60_000, 1600),
    )
  let strip = open_now.of_fitted(fitted)

  assert list.length(built.cards) == 1400
  assert list.length(fitted.delivered) == 600
  assert list.length(fitted.left_out) == 800
  assert strip.problems.total == 1000
  assert int.sum([strip.problems.left_out, list.length(strip.problems.shown)])
    <= 1000
}

// The words that both apps share.
pub fn shared_words_test() {
  assert card.group_title(card.WaitingOnYou) == "May be waiting on you"
  assert card.group_title(card.CountedByLoom) == "Counted by Loom"
  assert card.settlement_words(input.AgentSaysSettled(5))
    == brief.claimed_settled_words(5)
  assert card.settlement_words(input.SettlementCorrected(2, 3))
    == brief.corrected_settlement_words(2, 3)
  assert card.settlement_words(input.Unsettled) == ""
  assert card.kind_words(card.NotSummarized) == "Not summarized"
}

// The words of a gap say what happened to the model's answer and that the
// transcript is unchanged, and a gap stored before reasons says only the
// first half.
pub fn gap_words_name_the_reason_and_the_transcript_test() {
  assert card.gap_words(4226, 4761, Some(progress.CutOff))
    == "Records 4226 to 4761 were not summarized: the model's answer was cut off. The transcript is unchanged."
  assert card.gap_words(1, 4, Some(progress.Unreadable))
    == "Records 1 to 4 were not summarized: the model's answer could not be read. The transcript is unchanged."
  assert card.gap_words(1, 4, None)
    == "Records 1 to 4 were not summarized. The transcript is unchanged."
}

// A line's words are cut to a short line with a mark.
pub fn open_now_words_are_short_test() {
  let long = string.repeat("w", 300)

  assert string.length(open_now.short(long)) == open_now.line_graphemes
  assert string.ends_with(open_now.short(long), "…")
  assert open_now.short("short") == "short"
}
