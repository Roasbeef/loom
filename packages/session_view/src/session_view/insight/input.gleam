//// What the cards are built from: a typed, pure view of stored insights.
////
//// The daemon builds an `Input` from stored data: the facts, claims and
//// states of slice 1, the brief, the harness's counts and the stored ask
//// records. Nothing in it comes from a model at card time, and the module
//// reads no clock and no store. The types are shaped so that a state the cards
//// cannot show cannot be written down: a card that cites a record always has
//// that record's position, and a brief line cannot exist without a brief.
////
//// ## What the daemon must give
////
//// - **A position for every record a card cites.** `Position` has no unknown
////   case. `place_of` and `row_of` return an error for a card whose cited
////   record has no stamp. The daemon repairs that, or leaves the card out and
////   says so, before it builds an `Input`. A card with no position could look
////   older than it is, so no `Input` can hold one.
//// - **Ask answers already chosen.** An answer is the newest matching message
////   of the same list of messages the claims come from: the human-origin
////   messages on the lineage that begin with the ask's answer lead. This
////   module never chooses between two messages. The question and answer words
////   are built by code from the stored ask record, never from the message.
//// - **Open rows that no line under "Open or untested" cites.** A line in
////   another section does not count as citing one (note 4.5), so a fact that
////   only such a line cites still has its row here.
//// - **Only records on the current lineage.** A fact whose records are off the
////   lineage takes no part (`state.work_out`).
//// - **A complete view.** The saved copy leaves nothing out, so there is no
////   "trimmed" input. A reply that has to fit a byte limit trims the finished
////   cards in `fit`.
////
//// ## Flow
////
//// `stamps` → `place_of` → `row_of`, with `cite` and `gap_of` beside them
////
//// 1. `stamps` indexes the cited records by entry id.
//// 2. `place_of` finds the position of a card as the newest record it cites.
//// 3. `cite`, `row_of` and `gap_of` reduce slice 1's values to what a card
////    needs.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/order
import gleam/result
import session_view/insight/brief.{type Covers, type Section}
import session_view/insight/fact
import session_view/insight/progress
import session_view/insight/state

/// Where a card sits in the session: the store sequence of the newest record
/// its facts cite, and that record's time in Unix milliseconds.
pub type Position {
  Position(seq: Int, at: Int)
}

/// One record a card cites, as the store holds it.
pub type Stamp {
  Stamp(
    entry: String,
    seq: Int,
    at: Int,
    /// Who wrote the record. The cards do not read it. It is here so that the
    /// daemon's reads of a card's sources use the same table.
    by: fact.Author,
  )
}

/// Cited records that have no stamp. The list is empty when the card cites
/// nothing at all.
pub type Missing {
  Missing(entries: List(String))
}

/// Why a derived fact has no row.
pub type RowError {
  /// The fact is not a blocker or caveat, or something closed it.
  NotAnOpenProblem

  /// A record it cites has no stamp.
  Unplaced(Missing)

  /// The fact that reopened it is not among the facts given.
  NoSuchFact(n: Int)
}

/// Whether a fact is an open blocker or caveat.
pub type Openness {
  StillOpen
  NotOpen
}

/// What a brief line needs of one fact it cites.
pub type Cite {
  Cite(kind: fact.Kind, openness: Openness)
}

/// Whether the facts a line cites have moved on since it was written
/// (`brief.changed`).
pub type Currency {
  Current
  ChangedSince
}

/// One checked line of the model's brief.
pub type Line {
  Line(
    section: Section,
    /// The line's place in its section, from 1. The cards keep the brief's
    /// order by this number, so the order of the list does not matter.
    index: Int,
    text: String,
    /// The facts the line cites, reduced. An empty list means that the facts
    /// are not known, and the line is named by its section.
    cites: List(Cite),
    place: Position,
    currency: Currency,
  )
}

/// A brief that was written, with its checked lines.
pub type Written {
  Written(
    /// When it was written, in Unix milliseconds. It names the brief, so a mark
    /// on a line stays with the brief that was marked.
    at: Int,
    /// The point it covers, or nothing when that record is off the lineage.
    covers: Option(Covers),
    lines: List(Line),
  )
}

/// An open fact is a blocker or a caveat, and nothing else.
pub type Problem {
  OpenBlocker
  OpenCaveat
}

/// What the facts say about whether an open problem was settled.
pub type Settlement {
  /// Nothing links to it.
  Unsettled

  /// Fact `by` says it is settled, and no tool result shows it.
  AgentSaysSettled(by: Int)

  /// Fact `by` settled it, and fact `corrected_by` corrected that.
  SettlementCorrected(by: Int, corrected_by: Int)
}

/// An open blocker or caveat that no line under "Open or untested" cites.
pub type Row {
  Row(
    /// The fact's number.
    fact: Int,
    problem: Problem,
    /// The model's words, or the author of a record whose words were withheld.
    says: fact.Says,
    /// Words copied from a cited record.
    quote: String,
    settlement: Settlement,
    /// The newest cited record. A reopened problem also takes the position of
    /// the fact that reopened it, so it is new again.
    place: Position,
  )
}

/// A claim about a person, and where its message sits.
pub type Said {
  Said(claim: fact.Claim, place: Position)
}

/// An answer to an ask, built by code from the stored ask record.
pub type Answer {
  Answer(
    /// The ask's id.
    ask: String,
    /// The principal that answered. Principals decide, and the name is only
    /// for display.
    principal: String,
    name: String,
    /// The ask's questions, together.
    question: String,
    /// The chosen answers, together.
    answer: String,
    /// The answering message's position.
    place: Position,
  )
}

/// A stretch of records that could not be read.
pub type Gap {
  Gap(
    from_seq: Int,
    to_seq: Int,
    /// The position of its last record.
    place: Position,
  )
}

/// Everything a session's cards are built from.
pub type Input {
  Input(
    /// `None` until a brief has been written.
    brief: Option(Written),
    rows: List(Row),
    claims: List(Said),
    answers: List(Answer),
    gaps: List(Gap),
    harness: state.Counts,
    /// The numbers of the facts newer than the brief.
    newer: List(Int),
  )
}

/// The cited records, by entry id.
///
/// ## Examples
///
/// ```gleam
/// assert input.stamps([]) == dict.new()
/// ```
pub fn stamps(found: List(Stamp)) -> Dict(String, Stamp) {
  list.fold(found, dict.new(), fn(table, one) {
    dict.insert(table, one.entry, one)
  })
}

/// The position of a card that cites these records: the newest of them, by
/// sequence, with that record's time. A record with no stamp makes the whole
/// answer an error, because the newest cited record could be the missing one.
///
/// ## Examples
///
/// ```gleam
/// assert input.place_of(["e1"], dict.new()) == Error(input.Missing(["e1"]))
/// ```
pub fn place_of(
  cites: List(String),
  table: Dict(String, Stamp),
) -> Result(Position, Missing) {
  let looked = list.map(cites, fn(entry) { #(entry, dict.get(table, entry)) })
  let missing =
    list.filter_map(looked, fn(one) {
      case one.1 {
        Error(Nil) -> Ok(one.0)
        Ok(_) -> Error(Nil)
      }
    })
  let stamped = list.filter_map(looked, fn(one) { one.1 })

  // Nothing cited, or something missing, gives no position.
  case missing, stamped {
    [], [first, ..rest] ->
      Ok(
        list.fold(rest, Position(first.seq, first.at), fn(newest, one) {
          newer(newest, Position(one.seq, one.at))
        }),
      )
    _, _ -> Error(Missing(missing))
  }
}

/// The later of two positions, by sequence. On a tie the first stands.
///
/// ## Examples
///
/// ```gleam
/// assert input.newer(input.Position(1, 5), input.Position(2, 3)) == input.Position(2, 3)
/// ```
pub fn newer(a: Position, b: Position) -> Position {
  case int.compare(a.seq, b.seq) {
    order.Lt -> b
    order.Eq | order.Gt -> a
  }
}

/// What a line needs of a derived fact it cites.
///
/// ## Examples
///
/// ```gleam
/// let fact = fact.Fact(1, fact.Blocker, fact.Withheld(fact.ByAgent), fact.FromClaim, ["e1"], "q", [], 0)
/// assert input.cite(state.Derived(fact, state.Current)) == input.Cite(fact.Blocker, input.StillOpen)
/// ```
pub fn cite(derived: state.Derived) -> Cite {
  // A fact is open when it is a live blocker or caveat.
  let openness = case state.is_open(derived) {
    True -> StillOpen
    False -> NotOpen
  }

  Cite(derived.fact.kind, openness)
}

/// The row for one open blocker or caveat. `facts` holds every fact on the
/// lineage by number, so a reopened row can take the position of the fact that
/// reopened it and be new again.
///
/// ## Examples
///
/// ```gleam
/// let fact = fact.Fact(1, fact.Milestone, fact.Withheld(fact.ByAgent), fact.FromClaim, ["e1"], "q", [], 0)
/// let got = input.row_of(state.Derived(fact, state.Current), dict.new(), dict.new())
/// assert got == Error(input.NotAnOpenProblem)
/// ```
pub fn row_of(
  derived: state.Derived,
  facts: Dict(Int, fact.Fact),
  table: Dict(String, Stamp),
) -> Result(Row, RowError) {
  let one = derived.fact

  // Only a blocker or a caveat can be an open problem.
  let problem = case one.kind {
    fact.Blocker -> Ok(OpenBlocker)
    fact.Caveat -> Ok(OpenCaveat)
    fact.Decision | fact.Milestone | fact.Event | fact.Progress -> Error(Nil)
  }

  // Closed facts and kinds that cannot be open have no row.
  case problem, state.is_open(derived) {
    Ok(which), True -> row_standing(derived, which, facts, table)
    _, _ -> Error(NotAnOpenProblem)
  }
}

/// Builds the row once the fact is known to be an open blocker or caveat.
fn row_standing(
  derived: state.Derived,
  problem: Problem,
  facts: Dict(Int, fact.Fact),
  table: Dict(String, Stamp),
) -> Result(Row, RowError) {
  let one = derived.fact
  let own = place_of(one.cites, table) |> result.map_error(Unplaced)

  // The standing says what else the row must name, and whose position it takes.
  use #(settlement, place) <- result.try(case derived.standing {
    state.Reopened(by:, corrected_by:, ..) ->
      reopened(own, by, corrected_by, facts, table)
    state.ClaimedClosed(by:, ..) ->
      result.map(own, fn(at) { #(AgentSaysSettled(by), at) })
    state.Current | state.Closed(..) ->
      result.map(own, fn(at) { #(Unsettled, at) })
  })

  Ok(Row(one.n, problem, one.says, one.quote, settlement, place))
}

/// A reopened row takes the newer of its own position and its corrector's.
fn reopened(
  own: Result(Position, RowError),
  by: Int,
  corrected_by: Int,
  facts: Dict(Int, fact.Fact),
  table: Dict(String, Stamp),
) -> Result(#(Settlement, Position), RowError) {
  use mine <- result.try(own)

  // The fact that reopened it must be among the facts given.
  use corrector <- result.try(case dict.get(facts, corrected_by) {
    Ok(found) -> Ok(found)
    Error(Nil) -> Error(NoSuchFact(corrected_by))
  })

  use theirs <- result.try(
    place_of(corrector.cites, table) |> result.map_error(Unplaced),
  )

  Ok(#(SettlementCorrected(by, corrected_by), newer(mine, theirs)))
}

/// The position of a gap, from its last record. When that record has no stamp
/// the gap's own sequence and the time of the failed second answer stand in:
/// the sequence is exact, and the time is not earlier than the record's.
///
/// ## Examples
///
/// ```gleam
/// let gap = progress.Gap(1, 9, "e9", 50)
/// assert input.gap_of(gap, dict.new()) == input.Gap(1, 9, input.Position(9, 50))
/// ```
pub fn gap_of(gap: progress.Gap, table: Dict(String, Stamp)) -> Gap {
  // The sequence comes from the gap and the time from the stamp when there is one.
  case dict.get(table, gap.through) {
    Ok(stamp) -> Gap(gap.from_seq, gap.to_seq, Position(stamp.seq, stamp.at))
    Error(Nil) -> Gap(gap.from_seq, gap.to_seq, Position(gap.to_seq, gap.at))
  }
}
