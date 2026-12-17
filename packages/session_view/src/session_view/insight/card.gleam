//// The cards of a session's insights, built from its stored view.
////
//// Both apps draw these cards, and the daemon sends them, so the apps cannot
//// group, order or count differently. Cards are not stored: a card's age
//// depends on the reader's mark, so `build` runs for each read. A saved fact
//// is not a card just because it exists. A card is one of six things (note
//// 4.7): a line of the brief, an open blocker or caveat that no line in "Open
//// or untested" cites, what a person said (a claim, or the answer to an ask),
//// a stretch of records that was not summarized, or a count the harness made.
////
//// The types leave out the states the note forbids. A claim card holds the
//// whole stored claim, so it always has its quote and its principal. A card
//// for an open row whose words were withheld (`WaitingCard`) has no field for
//// model text, only the quote and who wrote it. A count has no position and no
//// age. A fact is called a blocker or a caveat only on a card that is open.
//// Principals decide who a card is from, and a name is only drawn.
////
//// ## Flow
////
//// `build` → `line_card` / `row_card` / `claim_card` / `answer_card` → `tally`
////
//// 1. `build` makes each card from its stored item, with its age from the
////    reader's place (`age`), and names every sender once.
//// 2. It sorts them into the drawing order of note 4.7 by one key (`key_of`),
////    which reads the card and never the order of the input.
//// 3. `tally` counts the finished cards, so a count and the cards it counts
////    cannot disagree.
//// 4. `basis_of` and `count_new` give the feed's heads the same count from
////    stored cards, through the same `age`, so the heads and the cards cannot
////    disagree about which cards are new.
//// 5. `at_risk` picks, from a built view, the cards that a press of its
////    `mark_to` must not pass unless they were delivered, and `mark_to` says
////    what a press may mark from that set and the cards delivered. Both are
////    functions beside `build` and neither is a field of `Built`, so a caller
////    cannot pass a wrong at-risk list.
//// 6. The wording that both apps share follows the types: `group_title`,
////    `kind_words`, `settlement_words`, `count_words`, `gap_words` and
////    `ref_key`.
////
//// ## The reader's place
////
//// A reader has no mark, has a mark a rewind reset, or has a valid mark
//// (`mark.Place`). Only a valid mark makes a card new or old. A card is asked in
//// one of two ways, by its position alone (an open row, a claim, an answer, a
//// gap) or by its position and its `since` (a line the model wrote), and
//// `mark.is_new_by_position` and `mark.is_new_line` are the only functions that
//// ask. `age` is the one place that maps a place and a way of asking to an age.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/result
import gleam/set
import gleam/string
import session_view/insight/brief.{type Covers, type Section}
import session_view/insight/fact
import session_view/insight/input.{type Input, type Position, type Principal}
import session_view/insight/mark.{type Place}
import session_view/insight/progress.{type GapReason}

/// Whether a card is new, against the reader's mark.
pub type Age {
  /// The reader's mark is valid and the card is beyond it (`mark.is_new_line`
  /// for a line, `mark.is_new_by_position` for every other card).
  New

  /// The reader's mark is valid and the card is not beyond it.
  Before

  /// The reader has no valid mark, because they have none or a rewind reset it,
  /// so nothing is new or old.
  Unmarked
}

/// What a card's age is asked of, and so which of the two newness questions of
/// `mark` it is. Both the cards that `build` makes and the heads' stored cards
/// give one of these, so a card's age is worked out in one place.
pub type Basis {
  /// A claim, an answer, a gap or an open row: its position alone decides.
  OnlyPosition(seq: Int)

  /// A line the model wrote: its position and its `since` decide.
  PositionAndSince(seq: Int, since: Int)
}

/// How a person's drawn name is shared with other principals, so that two
/// groups are never drawn under one title. The apps choose the words; `group_title`
/// gives a default.
pub type Same {
  /// No other principal of the session is drawn under this name.
  Distinct

  /// `of` principals of the session are drawn under this name, the reader
  /// among them if the reader has a message, and this is number `number` of
  /// them in the order of their stored ids.
  Numbered(number: Int, of: Int)
}

/// Who sent the message a card is about.
pub type Sender {
  /// The reader.
  Reader

  /// Another person. The principal is who they are. The name is only the one
  /// drawn, the name on their newest message, and it never means the reader:
  /// whoever is the reader is `Reader`, whatever name they are drawn under.
  Person(principal: String, name: String, same: Same)
}

/// The groups of a session's cards, in drawing order.
pub type Group {
  WaitingOnYou
  WhereItStands
  ResultsAndCaveats
  AgentChoices
  CorrectionsAndChanges
  FromMessages(sender: Sender)
  CountedByLoom
}

/// The kind word of a card, in the note's words.
pub type Kind {
  /// A line of "Where it stands", or a mix of kinds.
  Status

  /// A decision the agent made.
  Decision

  /// A line of "Results", or a mix of kinds.
  Outcome

  /// A line of "What changed", or a mix of kinds.
  Change
  Milestone
  Event
  Progress

  /// Open. Only an open problem has this kind.
  Blocker

  /// Open. Only an open problem has this kind.
  Caveat

  /// A line under "Open or untested" whose facts have all closed since it was
  /// written. It stays visible, and it is not an open problem and counts as
  /// none.
  Settled
  Asked
  Chose
  Approved
  Limited
  RuledOut
  Corrected
  Answered
  NotSummarized
  Counted

  /// An open row whose words were withheld.
  MayBeWaiting
}

/// What the harness counted.
pub type CountKind {
  FailedResponses
  ContinuesAfterFailure
}

/// A count and what it counts.
pub type Count {
  Count(which: CountKind, number: Int)
}

/// The texts of a card, for saying which were clipped.
pub type Text {
  LineText
  OpenText
  OpenWhy
  QuoteText
  ClaimText
  ProposalText
  QuestionText
  AnswerText
}

/// A card's stable identity. It is built from what the card is about, so it
/// does not change when other cards come or go, and a reader's mark on a card
/// can be joined to it. A line names the brief that wrote it, so a mark on a
/// line stays with that brief. `ref_key` is the string form.
pub type Ref {
  LineRef(brief: Int, section: Section, index: Int)
  FactRef(n: Int)
  ClaimRef(n: Int)
  AnswerRef(ask: String)
  GapRef(to_seq: Int)
  CountRef(which: CountKind)
}

/// What a dated card is made of.
pub type Content {
  /// A checked line of the brief. Its `kind` is the kind its cited facts share,
  /// or the name of its section when they differ. It is a blocker or a caveat
  /// only under "Open or untested".
  LineCard(
    kind: Kind,
    brief: Int,
    section: Section,
    index: Int,
    text: String,
    currency: input.Currency,
    /// The line's `since` (`input.Line.since`), kept so that the daemon can
    /// store it in the heads' column beside the position.
    since: Int,
  )

  /// An open blocker or caveat in the model's words, with the quote.
  OpenCard(
    fact: Int,
    problem: input.Problem,
    text: String,
    why: Option(String),
    quote: String,
    settlement: input.Settlement,
    /// Who wrote the quote, when it is known (`input.Row.author`). It is a name
    /// for display only, as on a `WaitingCard`.
    author: Option(fact.Author),
  )

  /// An open blocker or caveat whose words were withheld. It shows the quote and
  /// who wrote the record, and holds no text a model wrote. The author is a name
  /// for display only: an app must never draw it as "you", and the same words
  /// can be another person's.
  WaitingCard(
    fact: Int,
    problem: input.Problem,
    quote: String,
    author: fact.Author,
    settlement: input.Settlement,
  )

  /// A claim about a person. The claim holds the person's quote and principal.
  ClaimCard(sender: Sender, claim: fact.Claim)

  /// The answer to an ask, built by code from the stored ask.
  AnswerCard(sender: Sender, answer: input.Answer)

  /// A stretch of records that was not summarized.
  GapCard(from_seq: Int, to_seq: Int, reason: Option(GapReason))
}

/// One card.
pub type Card {
  /// A card about records, with a position and an age.
  Dated(
    position: Position,
    age: Age,
    content: Content,
    /// Which texts `fit` clipped, so the card can say so. `build` clips
    /// nothing.
    clipped: List(Text),
  )

  /// A count: it has no position and is never new.
  Tally(count: Count)
}

/// How many new cards there are, or that nobody knows.
pub type NewCount {
  /// The reader has no valid mark (none, or one a rewind reset), so there is no
  /// count, and zero would say that they are caught up.
  NotMarked

  /// The cards whose age is `New`.
  NewCards(count: Int)
}

/// The counts the heads and the header need. All of them are counted from the
/// cards that `build` made, in one pass.
pub type Counts {
  Counts(
    new: NewCount,
    /// Cards that are an open blocker or caveat: the rows, the waiting rows
    /// and the lines under "Open or untested" that still cite an open fact.
    open_problem_cards: Int,
    /// The rows among them, waiting rows included. This is what the feed's
    /// heads call open rows, and it is not `open_problem_cards`.
    open_rows: Int,
    /// The waiting rows among the rows.
    waiting: Int,
    gaps: Int,
    /// Facts newer than the brief that no card shows (`Input.newer`).
    newer_facts: Int,
  )
}

/// A session's cards and what they were built against.
pub type Built {
  Built(
    /// In drawing order. Empty groups have no cards.
    cards: List(Card),
    /// What the brief covers, or nothing before the first brief, or when its
    /// record is off the lineage.
    covers: Option(Covers),
    /// The number of the brief, or nothing before the first brief. With
    /// `covers` it is what a press may mark (`mark_to`).
    number: Option(Int),
    /// Where the reader stood when the cards were built. `at_risk` reads it, so
    /// the cards that a press must deliver are chosen from the same place that
    /// aged them.
    place: Place,
    counts: Counts,
  )
}

/// Builds the cards of one session for one reader. `reader` is the reader's
/// principal, which decides who a claim or an answer is from, and `place` is
/// where the reader stands: no mark, a mark a rewind reset, or a valid mark. A
/// name never decides who the reader is.
///
/// ## Examples
///
/// ```gleam
/// let empty = input.Input(None, [], [], [], [], state.Counts(0, 0), [])
/// let assert Ok(reader) = input.principal("p1")
/// assert card.build(empty, reader, mark.NoMark).cards == []
/// ```
pub fn build(given: Input, reader: Principal, place: Place) -> Built {
  let names = newest_names(given)
  let shared = same_table(names)
  let reader_id = input.principal_id(reader)
  let sender = fn(principal) { sender_of(principal, reader_id, names, shared) }

  // Lines exist only when a brief was written.
  let lines = case given.brief {
    Some(written) -> list.map(written.lines, line_card(written.at, _, place))
    None -> []
  }

  let rows = list.map(given.rows, row_card(_, place))
  let said =
    list.map(given.claims, fn(one) {
      claim_card(one, sender(one.claim.principal), place)
    })
  let answers =
    list.map(given.answers, fn(one) {
      answer_card(one, sender(one.principal), place)
    })
  let gaps = list.map(given.gaps, gap_card(_, place))

  // Every kind of card goes into one list and is put in drawing order once.
  let cards =
    list.flatten([lines, rows, said, answers, gaps, harness_cards(given)])
    |> in_order

  // The covered point is the brief's own, and nothing without a brief.
  let covers = case given.brief {
    Some(written) -> written.covers
    None -> None
  }

  // The brief's number goes with its covered point to `mark_to`.
  let number = option.map(given.brief, fn(written) { written.number })

  Built(cards, covers, number, place, tally(cards, given, place))
}

/// The cards in drawing order. The key reads each card and nothing about where
/// it was in the list, so the order does not depend on the input's order.
fn in_order(cards: List(Card)) -> List(Card) {
  cards
  |> list.map(fn(one) { #(key_of(one), one) })
  |> list.sort(fn(a, b) { compare_keys(a.0, b.0) })
  |> list.map(fn(pair) { pair.1 })
}

/// The age of a card whose newness is asked as `basis`, for a reader at `place`.
/// This is the one place that turns the reader's three states into an age: a
/// reader with no valid mark (none, or one a rewind reset) ages every card
/// `Unmarked`, and a valid mark asks `mark.is_new_line` of a line and
/// `mark.is_new_by_position` of any other card. The feed's heads call it too
/// (`count_new`).
///
/// ## Examples
///
/// ```gleam
/// assert card.age(mark.NoMark, card.OnlyPosition(5)) == card.Unmarked
/// ```
///
/// ```gleam
/// let placed = mark.Marked(mark.Mark(5, 2))
/// assert card.age(placed, card.OnlyPosition(6)) == card.New
/// ```
pub fn age(place: Place, basis: Basis) -> Age {
  // Only a valid mark makes a card new or old, and both states without one age
  // every card the same way.
  case place {
    mark.NoMark | mark.Rewound -> Unmarked
    mark.Marked(mark: held) -> {
      // The way the card is asked picks which of the two functions decides.
      let new = case basis {
        OnlyPosition(seq:) -> mark.is_new_by_position(held, seq)
        PositionAndSince(seq:, since:) -> mark.is_new_line(held, seq, since)
      }

      // The answer is the card's age.
      case new {
        True -> New
        False -> Before
      }
    }
  }
}

/// A card for one line of the brief. A line is asked by its position and its
/// `since`.
fn line_card(brief: Int, line: input.Line, place: Place) -> Card {
  let basis = PositionAndSince(line.place.seq, line.since)

  Dated(
    line.place,
    age(place, basis),
    LineCard(
      line_kind(line.section, line.cites),
      brief,
      line.section,
      line.index,
      line.text,
      line.currency,
      line.since,
    ),
    [],
  )
}

/// The kind of a line: the kind its cited facts share, or the name of its
/// section when they differ or are unknown. Under "Open or untested" it is
/// blocker when a cited fact is an open blocker, caveat when a cited fact is
/// an open caveat, and settled when none is open any more. A blocker or caveat
/// outside that section takes its section's name, so nothing that is not open
/// is called a blocker or a caveat.
fn line_kind(section: Section, cites: List(input.Cite)) -> Kind {
  // Each section names its own kind, and the open section reads the facts' state.
  case section {
    brief.Open -> open_kind(cites)
    brief.Where -> shared_kind(cites, Status)
    brief.Decisions -> shared_kind(cites, Decision)
    brief.Results -> shared_kind(cites, Outcome)
    brief.Changes -> shared_kind(cites, Change)
  }
}

/// The kind of a line under "Open or untested".
fn open_kind(cites: List(input.Cite)) -> Kind {
  let open = list.filter(cites, fn(one) { one.openness == input.StillOpen })

  // A cited open blocker makes a blocker, and any other open fact a caveat.
  case list.any(open, fn(one) { one.kind == fact.Blocker }), open {
    True, _ -> Blocker
    False, [_, ..] -> Caveat
    False, [] -> Settled
  }
}

/// The kind that the cited facts share, or `named` when they differ, are not
/// known, or are blockers or caveats outside the open section.
fn shared_kind(cites: List(input.Cite), named: Kind) -> Kind {
  // The cited kinds decide only when they are all one kind.
  case cites {
    [] -> named
    [first, ..rest] ->
      case list.all(rest, fn(one) { one.kind == first.kind }), first.kind {
        True, fact.Decision -> Decision
        True, fact.Milestone -> Milestone
        True, fact.Event -> Event
        True, fact.Progress -> Progress

        // Mixed kinds, or a blocker or caveat outside the open section.
        True, fact.Blocker | True, fact.Caveat | False, _ -> named
      }
  }
}

/// A card for an open row: waiting when its words were withheld.
fn row_card(row: input.Row, place: Place) -> Card {
  // Withheld words leave a card with nothing a model wrote to show.
  let content = case row.says {
    fact.Says(text:, why:) ->
      OpenCard(
        row.fact,
        row.problem,
        text,
        why,
        row.quote,
        row.settlement,
        row.author,
      )
    fact.Withheld(author:) ->
      WaitingCard(row.fact, row.problem, row.quote, author, row.settlement)
  }

  Dated(row.place, by_position(place, row.place), content, [])
}

/// A card for a claim.
fn claim_card(one: input.Said, sender: Sender, place: Place) -> Card {
  Dated(
    one.place,
    by_position(place, one.place),
    ClaimCard(sender, one.claim),
    [],
  )
}

/// A card for an answer.
fn answer_card(one: input.Answer, sender: Sender, place: Place) -> Card {
  Dated(one.place, by_position(place, one.place), AnswerCard(sender, one), [])
}

/// A card for a gap.
fn gap_card(one: input.Gap, place: Place) -> Card {
  Dated(
    one.place,
    by_position(place, one.place),
    GapCard(one.from_seq, one.to_seq, one.reason),
    [],
  )
}

/// The age of a card that only its position decides: an open row, a claim, an
/// answer or a gap. None of them has a `since`, so a new brief cannot make one
/// new again.
fn by_position(place: Place, position: Position) -> Age {
  age(place, OnlyPosition(position.seq))
}

/// The counts the harness made. A count of nothing makes no card.
fn harness_cards(input: Input) -> List(Card) {
  [
    Count(FailedResponses, input.harness.failed_responses),
    Count(ContinuesAfterFailure, input.harness.continues_after_failure),
  ]
  |> list.filter(fn(one) { one.number > 0 })
  |> list.map(Tally)
}

/// The person each principal is drawn as: the name on their newest message,
/// and the larger name when two are the newest, so the answer does not depend
/// on the order of the input.
fn newest_names(input: Input) -> Dict(String, #(Int, String)) {
  let sightings =
    list.append(
      list.map(input.claims, fn(one) {
        #(one.claim.principal, one.place.seq, one.claim.name)
      }),
      list.map(input.answers, fn(one) {
        #(one.principal, one.place.seq, one.name)
      }),
    )

  list.fold(sightings, dict.new(), fn(table, sighting) {
    let #(principal, seq, name) = sighting

    // The newer message names the principal, and the larger name settles a tie.
    let newest = case dict.get(table, principal) {
      Ok(#(known_seq, known_name)) ->
        case int.compare(seq, known_seq) {
          order.Gt -> #(seq, name)
          order.Lt -> #(known_seq, known_name)
          order.Eq -> #(seq, larger(name, known_name))
        }
      Error(Nil) -> #(seq, name)
    }

    dict.insert(table, principal, newest)
  })
}

/// The greater of two strings, by code point.
fn larger(a: String, b: String) -> String {
  case compare_text(a, b) {
    order.Lt -> b
    order.Eq | order.Gt -> a
  }
}

/// Compares two strings by code point. This is the same answer on both targets,
/// where the standard comparison is by bytes on one and by UTF-16 units on the
/// other, so an order drawn from names does not depend on where it is built.
///
/// ## Examples
///
/// ```gleam
/// assert card.compare_text("a", "b") == order.Lt
/// ```
pub fn compare_text(a: String, b: String) -> Order {
  compare_points(string.to_utf_codepoints(a), string.to_utf_codepoints(b))
}

/// Compares two code point lists, the first difference deciding.
fn compare_points(a: List(UtfCodepoint), b: List(UtfCodepoint)) -> Order {
  // The shorter list is first when one is a prefix of the other.
  case a, b {
    [], [] -> order.Eq
    [], [_, ..] -> order.Lt
    [_, ..], [] -> order.Gt
    [x, ..xs], [y, ..ys] ->
      case
        int.compare(
          string.utf_codepoint_to_int(x),
          string.utf_codepoint_to_int(y),
        )
      {
        order.Eq -> compare_points(xs, ys)
        other -> other
      }
  }
}

/// For each principal with a message, whether its drawn name is shared with
/// another principal of the session, and which of them it is. The numbering
/// follows the order of the stored ids, so it does not depend on the input.
fn same_table(names: Dict(String, #(Int, String))) -> Dict(String, Same) {
  let by_name =
    list.fold(dict.to_list(names), dict.new(), fn(table, entry) {
      let #(principal, #(_, name)) = entry

      // The principals drawn under one name are listed together.
      dict.upsert(table, name, fn(found) {
        case found {
          Some(known) -> [principal, ..known]
          None -> [principal]
        }
      })
    })

  dict.fold(by_name, dict.new(), fn(table, _name, principals) {
    let sorted = list.sort(principals, compare_text)
    let total = list.length(sorted)

    list.index_fold(sorted, table, fn(table, principal, index) {
      // One principal under a name is distinct, and several are numbered.
      let same = case total {
        1 -> Distinct
        _ -> Numbered(index + 1, total)
      }

      dict.insert(table, principal, same)
    })
  })
}

/// Who a principal is: the reader, or another person under their drawn name.
/// Every principal here comes from the claims and answers that `names` was
/// built from, so its name and its sharing are found.
fn sender_of(
  principal: String,
  reader: String,
  names: Dict(String, #(Int, String)),
  shared: Dict(String, Same),
) -> Sender {
  let drawn = result.map(dict.get(names, principal), fn(found) { found.1 })
  let same = result.unwrap(dict.get(shared, principal), Distinct)

  // The principal decides who it is, and the name is drawn only.
  case principal == reader {
    True -> Reader
    False -> Person(principal, result.unwrap(drawn, principal), same)
  }
}

/// The counts of a finished list of cards, in one pass.
fn tally(cards: List(Card), input: Input, place: Place) -> Counts {
  // With no valid mark nothing is new and there is no count to give, and with
  // one the count starts at nothing and gathers the new cards.
  let start = case place {
    mark.NoMark | mark.Rewound -> NotMarked
    mark.Marked(..) -> NewCards(0)
  }

  list.fold(
    cards,
    Counts(start, 0, 0, 0, 0, list.length(input.newer)),
    add_card,
  )
}

/// Adds one card to the counts.
fn add_card(counts: Counts, one: Card) -> Counts {
  // A new card adds to the new count.
  let counts = case is_new(one) {
    True -> Counts(..counts, new: bump(counts.new))
    False -> counts
  }

  // Each kind of card adds to the counts that name it.
  case one {
    Tally(..) -> counts
    Dated(content: GapCard(..), ..) -> Counts(..counts, gaps: counts.gaps + 1)
    Dated(content: WaitingCard(..), ..) ->
      Counts(
        ..counts,
        open_problem_cards: counts.open_problem_cards + 1,
        open_rows: counts.open_rows + 1,
        waiting: counts.waiting + 1,
      )
    Dated(content: OpenCard(..), ..) ->
      Counts(
        ..counts,
        open_problem_cards: counts.open_problem_cards + 1,
        open_rows: counts.open_rows + 1,
      )
    Dated(content: LineCard(kind: Blocker, ..), ..)
    | Dated(content: LineCard(kind: Caveat, ..), ..) ->
      Counts(..counts, open_problem_cards: counts.open_problem_cards + 1)

    // Other lines, claims and answers count as nothing but new.
    Dated(content: LineCard(..), ..)
    | Dated(content: ClaimCard(..), ..)
    | Dated(content: AnswerCard(..), ..) -> counts
  }
}

/// One more new card.
fn bump(count: NewCount) -> NewCount {
  case count {
    NotMarked -> NotMarked
    NewCards(count:) -> NewCards(count + 1)
  }
}

/// Whether a card is new. A count never is.
///
/// ## Examples
///
/// ```gleam
/// assert !card.is_new(card.Tally(card.Count(card.FailedResponses, 3)))
/// ```
pub fn is_new(one: Card) -> Bool {
  case one {
    Dated(age: New, ..) -> True
    Dated(age: Before, ..) | Dated(age: Unmarked, ..) | Tally(..) -> False
  }
}

/// What a card's age is asked of, or nothing for a count, which has no position
/// and is never new. A line gives its position and `since`, and every other
/// card its position. The daemon stores these in the heads' `cards` column, and
/// reads them back as `Basis` values for `count_new`.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// assert card.basis_of(count) == None
/// ```
pub fn basis_of(one: Card) -> Option(Basis) {
  case one {
    Tally(..) -> None
    Dated(position:, content: LineCard(since:, ..), ..) ->
      Some(PositionAndSince(position.seq, since))
    Dated(position:, ..) -> Some(OnlyPosition(position.seq))
  }
}

/// The number of new cards among stored cards, for the feed's heads. It asks
/// each card's age through `age`, the function `build` uses, so the heads and
/// the cards cannot disagree about which cards are new. A reader with no valid
/// mark has no count, and zero would say that they are caught up.
///
/// ## Examples
///
/// ```gleam
/// assert card.count_new(mark.NoMark, [card.OnlyPosition(9)]) == card.NotMarked
/// ```
///
/// ```gleam
/// let placed = mark.Marked(mark.Mark(5, 2))
/// let stored = [card.OnlyPosition(5), card.PositionAndSince(5, 3)]
/// assert card.count_new(placed, stored) == card.NewCards(1)
/// ```
pub fn count_new(place: Place, stored: List(Basis)) -> NewCount {
  case place {
    mark.NoMark | mark.Rewound -> NotMarked
    mark.Marked(..) ->
      NewCards(list.count(stored, fn(basis) { age(place, basis) == New }))
  }
}

/// Whether a page of a read is the last one. A reply carries `mark_to` only on
/// the last page (protocol-change/135, section 8, rule 3).
pub type Page {
  LastPage
  EarlierPage
}

/// The cards that a press of this view's `mark_to` must not pass unless they
/// were delivered, in drawing order (protocol-change/135, section 8). With a
/// valid mark `(m, mb)` and the view's covered point `c` and brief number `b`, a
/// dated card is in the set when its position `p` has `m < p <= c`, and a line
/// is also in it when its `since` `s` has `mb < s <= b`, whatever its position.
/// Such a line can stay new by its position after the press, but the press
/// records brief `b` as sent, so its facts must have been. A count is never in
/// the set under a valid mark, because it has no position and is never new.
///
/// With no covered point or no brief number the set is empty, because no press
/// can mark such a view. A reader with no valid mark (none, or one a rewind
/// reset) has no `m` to compare with, so `unmarked_at_risk` chooses the cards:
/// every dated card at or below `c`, and every line of the brief.
///
/// This is not a third rule for whether a card is new. `mark.is_new_by_position`
/// and `mark.is_new_line` stay the only two, and they are what `age` asks. This
/// selection asks what a press must not pass, which is a different question: it
/// looks at the span the press would cover, and a line can be in it while it
/// is not new. Each card's position and `since` come from `basis_of`, so
/// neither is worked out a second time here.
///
/// ## Examples
///
/// ```gleam
/// let empty = input.Input(None, [], [], [], [], state.Counts(0, 0), [])
/// let assert Ok(reader) = input.principal("p1")
/// assert card.at_risk(card.build(empty, reader, mark.NoMark)) == []
/// ```
pub fn at_risk(view: Built) -> List(Card) {
  // Without both a covered point and a number no press can mark anything.
  case view.covers, view.number {
    Some(covers), Some(number) ->
      list.filter(view.cards, in_span(view.place, _, covers.seq, number))
    None, _ | _, None -> []
  }
}

/// Whether a press of `(covers, number)` must not pass a card, for a reader at
/// `place`.
fn in_span(place: Place, one: Card, covers: Int, number: Int) -> Bool {
  case place {
    mark.NoMark | mark.Rewound -> unmarked_at_risk(one, covers, number)

    // A card with no basis is a count, and a count is never new.
    mark.Marked(mark: held) ->
      case basis_of(one) {
        None -> False
        Some(OnlyPosition(seq:)) -> held.seq < seq && seq <= covers
        Some(PositionAndSince(seq:, since:)) ->
          { held.seq < seq && seq <= covers }
          || { held.brief < since && since <= number }
      }
  }
}

/// Whether a card is at risk for a reader with no valid mark
/// (protocol-change/135, section 8, the addendum of 2026-12-03). A count has no
/// position and is never new, so a count that was not sent holds nothing back.
/// A card above the covered point stays new after the press, because a press
/// stores at most that point, so it holds nothing back either. A line is also
/// at risk by its `since`, whatever its position: the press records the brief as
/// sent, so every fact that its lines cite must have been sent.
fn unmarked_at_risk(one: Card, covers: Int, number: Int) -> Bool {
  case basis_of(one) {
    None -> False
    Some(OnlyPosition(seq:)) -> seq <= covers
    Some(PositionAndSince(seq:, since:)) -> seq <= covers || since <= number
  }
}

/// What a press of "Mark caught up" may mark, as the covered sequence and the
/// brief number, or nothing. The time of the record at the sequence is the
/// brief's own `covers.at`, which `reply.build_row` pairs with the pair.
///
/// The pair is `(c(V), b(V))` of section 8: the point the brief covers and its
/// number. It is given only when all of these hold, and the whole pair is
/// withheld otherwise, so a mark never goes past a card that was not delivered:
///
/// 1. the view has a brief that covers a record on the lineage, so `c(V)` is
///    defined;
/// 2. every card of `at_risk(view)` is among the delivered ones, by its
///    reference. The caller passes the references of every card delivered by
///    this reply and the earlier pages of the same read, and cannot choose the
///    at-risk cards;
/// 3. this is the last page.
///
/// There is no fourth rule: the copy is complete, so a built view holds every
/// card, and a view that cannot be built fails whole in `assemble` and never
/// reaches this function.
///
/// ## Examples
///
/// ```gleam
/// let empty = input.Input(None, [], [], [], [], state.Counts(0, 0), [])
/// let assert Ok(reader) = input.principal("p1")
/// let view = card.build(empty, reader, mark.NoMark)
/// assert card.mark_to(view, [], card.LastPage) == None
/// ```
pub fn mark_to(
  view: Built,
  delivered: List(Ref),
  page: Page,
) -> Option(#(Int, Int)) {
  let sent = set.from_list(delivered)
  let all_sent =
    list.all(at_risk(view), fn(one) { set.contains(sent, ref(one)) })

  // Each rule withholds the whole pair, and the last page comes first because
  // an earlier page cannot know what the later ones deliver.
  case page, all_sent {
    EarlierPage, True | EarlierPage, False | LastPage, False -> None
    LastPage, True ->
      case view.covers, view.number {
        Some(covers), Some(number) -> Some(#(covers.seq, number))
        None, _ | _, None -> None
      }
  }
}

/// What presses on a reader: an open blocker or caveat, or a stretch of records
/// that was not summarized. These cards stay in their groups when they are no
/// longer new, and they leave a short reply last. This is the one place that
/// says which cards they are.
pub type Pressing {
  OpenProblem
  UnreadStretch
  Calm
}

/// What a card presses with.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// assert card.pressing(count) == card.Calm
/// ```
pub fn pressing(one: Card) -> Pressing {
  case one {
    Dated(content: WaitingCard(..), ..)
    | Dated(content: OpenCard(..), ..)
    | Dated(content: LineCard(kind: Blocker, ..), ..)
    | Dated(content: LineCard(kind: Caveat, ..), ..) -> OpenProblem
    Dated(content: GapCard(..), ..) -> UnreadStretch
    Dated(content: LineCard(..), ..)
    | Dated(content: ClaimCard(..), ..)
    | Dated(content: AnswerCard(..), ..)
    | Tally(..) -> Calm
  }
}

/// The group a card is drawn in.
///
/// ## Examples
///
/// ```gleam
/// assert card.group(card.Tally(card.Count(card.FailedResponses, 3))) == card.CountedByLoom
/// ```
pub fn group(one: Card) -> Group {
  case one {
    Tally(..) -> CountedByLoom
    Dated(content:, ..) -> content_group(content)
  }
}

/// The group of a card's content.
fn content_group(content: Content) -> Group {
  case content {
    WaitingCard(..) -> WaitingOnYou
    OpenCard(..) -> ResultsAndCaveats
    ClaimCard(sender:, ..) | AnswerCard(sender:, ..) -> FromMessages(sender)
    GapCard(..) -> CountedByLoom
    LineCard(section:, ..) ->
      case section {
        brief.Where -> WhereItStands
        brief.Decisions -> AgentChoices
        brief.Results | brief.Open -> ResultsAndCaveats
        brief.Changes -> CorrectionsAndChanges
      }
  }
}

/// The kind of a card.
///
/// ## Examples
///
/// ```gleam
/// assert card.kind(card.Tally(card.Count(card.FailedResponses, 3))) == card.Counted
/// ```
pub fn kind(one: Card) -> Kind {
  case one {
    Tally(..) -> Counted
    Dated(content:, ..) -> content_kind(content)
  }
}

/// The kind of a card's content.
fn content_kind(content: Content) -> Kind {
  case content {
    LineCard(kind:, ..) -> kind
    OpenCard(problem:, ..) -> problem_kind(problem)
    WaitingCard(..) -> MayBeWaiting
    ClaimCard(claim:, ..) -> act_kind(claim.act)
    AnswerCard(..) -> Answered
    GapCard(..) -> NotSummarized
  }
}

/// Blocker or caveat.
fn problem_kind(problem: input.Problem) -> Kind {
  case problem {
    input.OpenBlocker -> Blocker
    input.OpenCaveat -> Caveat
  }
}

/// A claim's act as a kind. The word is the act and never "decided".
fn act_kind(act: fact.Act) -> Kind {
  case act {
    fact.Asked -> Asked
    fact.Chose -> Chose
    fact.Approved -> Approved
    fact.Limited -> Limited
    fact.RuledOut -> RuledOut
    fact.Corrected -> Corrected
  }
}

/// A card's position, or nothing for a count.
///
/// ## Examples
///
/// ```gleam
/// assert card.position(card.Tally(card.Count(card.FailedResponses, 3))) == None
/// ```
pub fn position(one: Card) -> Option(Position) {
  case one {
    Tally(..) -> None
    Dated(position:, ..) -> Some(position)
  }
}

/// A card's stable identity.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// assert card.ref(count) == card.CountRef(card.FailedResponses)
/// ```
pub fn ref(one: Card) -> Ref {
  case one {
    Tally(count:) -> CountRef(count.which)
    Dated(content:, ..) -> content_ref(content)
  }
}

/// The identity of a card's content.
fn content_ref(content: Content) -> Ref {
  case content {
    LineCard(brief:, section:, index:, ..) -> LineRef(brief, section, index)
    OpenCard(fact:, ..) | WaitingCard(fact:, ..) -> FactRef(fact)
    ClaimCard(claim:, ..) -> ClaimRef(claim.n)
    AnswerCard(answer:, ..) -> AnswerRef(answer.ask)
    GapCard(to_seq:, ..) -> GapRef(to_seq)
  }
}

/// A ref as a string that is the same wherever it is written: `b<brief>.<w, d,
/// r, o or c><index>` for a line, `f<n>`, `c<n>`, `a:<ask>`, `g<seq>`,
/// `h:failed` and `h:continues`. A reader's mark on a card is joined to it by
/// this string.
///
/// ## Examples
///
/// ```gleam
/// assert card.ref_key(card.LineRef(9, brief.Open, 2)) == "b9.o2"
/// ```
pub fn ref_key(ref: Ref) -> String {
  case ref {
    LineRef(brief:, section:, index:) ->
      "b"
      <> int.to_string(brief)
      <> "."
      <> section_letter(section)
      <> int.to_string(index)
    FactRef(n:) -> "f" <> int.to_string(n)
    ClaimRef(n:) -> "c" <> int.to_string(n)
    AnswerRef(ask:) -> "a:" <> ask
    GapRef(to_seq:) -> "g" <> int.to_string(to_seq)
    CountRef(FailedResponses) -> "h:failed"
    CountRef(ContinuesAfterFailure) -> "h:continues"
  }
}

/// The letter of a brief section in a line's key.
fn section_letter(section: Section) -> String {
  case section {
    brief.Where -> "w"
    brief.Decisions -> "d"
    brief.Results -> "r"
    brief.Open -> "o"
    brief.Changes -> "c"
  }
}

// The sort key of a card. Each field breaks the tie of the one before it.
type Key {
  Key(
    rank: Int,
    name: String,
    principal: String,
    sub: Int,
    first: Int,
    second: Int,
    tie: String,
  )
}

/// The key of a card. The group ranks first. In "From your messages" and the
/// groups of other people the newest message comes first, and everywhere else
/// the brief's order stands: the line's index, then the open rows by fact.
fn key_of(one: Card) -> Key {
  let rank = group_rank(group(one))

  // Only other people's groups are ordered by who they are.
  let #(name, principal) = case group(one) {
    FromMessages(Person(principal:, name:, ..)) -> #(name, principal)
    _ -> #("", "")
  }

  // A count has its own order and a dated card the order of its content.
  let #(sub, first, second, tie) = case one {
    Tally(count:) -> #(1, count_order(count.which), 0, "")
    Dated(position:, content:, ..) -> content_order(content, position)
  }

  Key(rank, name, principal, sub, first, second, tie)
}

/// The order of a card's content within its group.
fn content_order(
  content: Content,
  position: Position,
) -> #(Int, Int, Int, String) {
  case content {
    LineCard(section: brief.Open, index:, ..) -> #(1, index, 0, "")
    LineCard(index:, ..) -> #(0, index, 0, "")
    OpenCard(fact:, ..) -> #(2, fact, 0, "")
    WaitingCard(fact:, ..) -> #(0, fact, 0, "")
    ClaimCard(claim:, ..) -> #(0, 0 - position.seq, 0 - claim.n, "")
    AnswerCard(answer:, ..) -> #(0, 0 - position.seq, 0, answer.ask)
    GapCard(from_seq:, to_seq:, ..) -> #(0, 0 - to_seq, 0 - from_seq, "")
  }
}

/// A count's place among the counts.
fn count_order(which: CountKind) -> Int {
  case which {
    FailedResponses -> 0
    ContinuesAfterFailure -> 1
  }
}

/// The rank of a group in the drawing order.
fn group_rank(group: Group) -> Int {
  case group {
    WaitingOnYou -> 0
    WhereItStands -> 1
    ResultsAndCaveats -> 2
    AgentChoices -> 3
    CorrectionsAndChanges -> 4
    FromMessages(Reader) -> 5
    FromMessages(Person(..)) -> 6
    CountedByLoom -> 7
  }
}

/// Compares two keys field by field.
fn compare_keys(a: Key, b: Key) -> Order {
  int.compare(a.rank, b.rank)
  |> order.lazy_break_tie(fn() { compare_text(a.name, b.name) })
  |> order.lazy_break_tie(fn() { compare_text(a.principal, b.principal) })
  |> order.lazy_break_tie(fn() { int.compare(a.sub, b.sub) })
  |> order.lazy_break_tie(fn() { int.compare(a.first, b.first) })
  |> order.lazy_break_tie(fn() { int.compare(a.second, b.second) })
  |> order.lazy_break_tie(fn() { compare_text(a.tie, b.tie) })
}

/// The title of a group, as the note words it.
///
/// ## Examples
///
/// ```gleam
/// assert card.group_title(card.WaitingOnYou) == "May be waiting on you"
/// ```
///
/// ```gleam
/// let alice = card.FromMessages(card.Person("p2", "Alice"))
/// assert card.group_title(alice) == "From Alice's messages"
/// ```
pub fn group_title(group: Group) -> String {
  case group {
    WaitingOnYou -> "May be waiting on you"
    WhereItStands -> "Where it stands"
    ResultsAndCaveats -> "Results and caveats"
    AgentChoices -> "The agent's choices"
    CorrectionsAndChanges -> "Corrections and changes"
    FromMessages(Reader) -> "From your messages"
    FromMessages(Person(name:, same: Distinct, ..)) ->
      "From " <> name <> "'s messages"
    FromMessages(Person(name:, same: Numbered(number:, of:), ..)) ->
      "From "
      <> name
      <> "'s messages ("
      <> int.to_string(number)
      <> " of "
      <> int.to_string(of)
      <> ")"
    CountedByLoom -> "Counted by Loom"
  }
}

/// The word a card's kind is drawn as. A claim is never "You decided", and
/// only an open problem is a blocker or a caveat.
///
/// ## Examples
///
/// ```gleam
/// assert card.kind_words(card.Answered) == "Answered"
/// ```
pub fn kind_words(kind: Kind) -> String {
  case kind {
    Status -> "Status"
    Decision -> "Decision by the agent"
    Outcome -> "Result"
    Change -> "Change"
    Milestone -> "Milestone"
    Event -> "Event"
    Progress -> "Progress"
    Blocker -> "Blocker"
    Caveat -> "Caveat"
    Settled -> "Settled"
    Asked -> "Asked"
    Chose -> "Chose"
    Approved -> "Approved"
    Limited -> "Limited"
    RuledOut -> "Ruled out"
    Corrected -> "Corrected"
    Answered -> "Answered"
    NotSummarized -> "Not summarized"
    Counted -> "Counted"
    MayBeWaiting -> "May be waiting"
  }
}

/// What to add to an open row's words about whether it was settled. Nothing is
/// added when nothing links to it.
///
/// ## Examples
///
/// ```gleam
/// assert card.settlement_words(input.Unsettled) == ""
/// ```
pub fn settlement_words(settlement: input.Settlement) -> String {
  case settlement {
    input.Unsettled -> ""
    input.AgentSaysSettled(by:) -> brief.claimed_settled_words(by)
    input.SettlementCorrected(by:, corrected_by:) ->
      brief.corrected_settlement_words(by, corrected_by)
  }
}

/// The sentence for a count. It names no one.
///
/// ## Examples
///
/// ```gleam
/// assert card.count_words(card.Count(card.FailedResponses, 12)) == "12 model responses failed."
/// ```
pub fn count_words(count: Count) -> String {
  let number = int.to_string(count.number)

  // Each count says what it counted, and neither names a person.
  case count.which {
    FailedResponses -> number <> " model responses failed."
    ContinuesAfterFailure ->
      "A message that only said to continue came straight after a failed response "
      <> number
      <> " times."
  }
}

/// The sentence for a stretch of records that was not summarized. The records
/// are in the transcript whatever the reason, and the sentence says so; a gap
/// stored before reasons were recorded gets the sentence without one.
///
/// ## Examples
///
/// ```gleam
/// assert card.gap_words(10, 20, option.None)
///   == "Records 10 to 20 were not summarized. The transcript is unchanged."
/// ```
pub fn gap_words(
  from_seq: Int,
  to_seq: Int,
  reason: Option(GapReason),
) -> String {
  let span =
    "Records " <> int.to_string(from_seq) <> " to " <> int.to_string(to_seq)

  // The reason names what happened to the model's answer, never the records.
  let why = case reason {
    Some(progress.CutOff) -> ": the model's answer was cut off."
    Some(progress.Unreadable) -> ": the model's answer could not be read."
    None -> "."
  }

  span <> " were not summarized" <> why <> " The transcript is unchanged."
}
