//// What the cards are built from: a typed, pure view of stored insights.
////
//// These are the types of `card.build`'s input. They are built in one place,
//// `assemble.assemble`, from slice 1's own values (the stored brief, the
//// derived facts and their states, the claims, the gaps and the harness's
//// counts). The daemon does not choose which lines become `Line`s, which open
//// facts need a `Row`, any position, any cited state or the `newer` list: a
//// wrong choice there is the daemon's wrong choice, so it is not left to the
//// daemon. A hand-built `Input` is for tests.
////
//// The types leave out the states the cards cannot show. A card that cites a
//// record always has that record's position, a brief line cannot exist
//// without a brief, and a principal that is the reader is a `Principal`, which
//// is never empty.
////
//// ## What the types do not enforce
////
//// `assemble` establishes these and `insight_assemble_test` checks them:
////
//// - `Row.fact` and `claim.n` are unique, `Answer.ask` is unique and
////   `Gap.to_seq` is unique. Otherwise two cards would share a reference and the
////   order would depend on the input. (`Line.index` is the line's place in its
////   section, so it is unique by construction.)
//// - `Said.place` is the position of `claim.message`, and a claim's or an
////   answer's principal is not empty.
//// - Rows are exactly the open facts that no line written by the model under
////   "Open or untested" cites.
//// - `newer` has no duplicates (see `Input.newer`).

import gleam/option.{type Option}
import session_view/insight/brief.{type Covers, type Section}
import session_view/insight/fact
import session_view/insight/progress.{type GapReason}
import session_view/insight/state

/// Where a card sits in the session: the store sequence of the newest record
/// its facts cite, and that record's time in Unix milliseconds.
pub type Position {
  Position(seq: Int, at: Int)
}

/// A principal's stored id, which is never empty. Only a principal decides who
/// a message is from. A name is for drawing and never decides anything.
pub opaque type Principal {
  Principal(id: String)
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

/// One checked line of the model's brief. The open problems no line stands in
/// for are built from the current facts as `Row`s.
pub type Line {
  Line(
    section: Section,
    /// The line's place in its section, from 1. The cards keep the brief's
    /// order by this number, so the order of the list does not matter.
    index: Int,
    text: String,
    /// The facts the line cites that are on the lineage, as they stand now.
    cites: List(Cite),
    /// The newest of the cited facts' positions (`assemble.fact_place`).
    place: Position,
    currency: Currency,
    /// The largest `since` among the facts the line cites, from
    /// `brief.line_since`. It is above a reader's marked brief number exactly
    /// when the line uses a fact the marked brief did not cite, one that left
    /// and came back, or one whose standing changed. Only a line the model wrote
    /// has one: a `Row` is built from the facts, cites no line, and has no field
    /// for it, so no open row can be made new by a brief number.
    since: Int,
  )
}

/// A brief that was written, with its checked lines.
pub type Written {
  Written(
    /// When it was written, in Unix milliseconds. It names the brief, so a mark
    /// on a line stays with the brief that was marked.
    at: Int,
    /// The brief's number (`Brief.number`), which the daemon stores with the
    /// brief and which a reader's mark names. Every line's `since` is at most
    /// this number.
    number: Int,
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

/// An open blocker or caveat that no line under "Open or untested" stands in
/// for. It is built from the facts and cites no line, so it has no `since` and
/// no brief number, and it is new by its position alone (`mark.is_new_by_position`).
pub type Row {
  Row(
    /// The fact's number.
    fact: Int,
    problem: Problem,
    /// The model's words, or the author of a record whose words were withheld.
    /// An author is a name for display, and an app must never draw it as "you".
    says: fact.Says,
    /// Words copied from a cited record.
    quote: String,
    settlement: Settlement,
    /// The fact's position (`assemble.fact_place`): the newest record among its
    /// own cites, those of the facts that link to it and those of their
    /// correctors.
    place: Position,
    /// For a row with words, who wrote its quote, when every record the fact
    /// cites shares one author (`copy.shared_author`). A withheld row's
    /// author is in `says`, and this is `None` for it.
    author: Option(fact.Author),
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
    /// The principal that answered. It is never empty.
    principal: String,
    /// The name drawn for the principal.
    name: String,
    /// The ask's questions, together.
    question: String,
    /// The chosen answers, together.
    answer: String,
    /// The answering message's position.
    place: Position,
  )
}

/// A stretch of records that was not summarized.
pub type Gap {
  Gap(
    from_seq: Int,
    to_seq: Int,
    /// The position of its last record.
    place: Position,
    /// Why it was not summarized, or `None` when the stored gap predates
    /// reasons.
    reason: Option(GapReason),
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
    /// The numbers of the facts that no card shows and that came after the
    /// brief, without duplicates. With a brief, a fact is in it when its number
    /// is above the brief's `through` and it has no `Row`. With no brief, every
    /// fact that has no `Row` is in it, since nothing has summarized any of
    /// them yet.
    newer: List(Int),
  )
}

/// A principal from its stored id, or nothing for an empty id.
///
/// ## Examples
///
/// ```gleam
/// assert input.principal("") == Error(Nil)
/// ```
pub fn principal(id: String) -> Result(Principal, Nil) {
  case id {
    "" -> Error(Nil)
    _ -> Ok(Principal(id))
  }
}

/// The stored id of a principal.
///
/// ## Examples
///
/// ```gleam
/// assert input.principal("p1") |> result.map(input.principal_id) == Ok("p1")
/// ```
pub fn principal_id(one: Principal) -> String {
  one.id
}
