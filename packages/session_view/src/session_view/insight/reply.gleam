//// The replies of the Insights reads, as the JSON both apps decode
//// (protocol-change/135, section 7 and the addendum of 2026-12-01).
////
//// The daemon builds typed values and this module is the only place that turns
//// them into reply text, so the web page, the desktop page and the daemon agree
//// on one shape. Nothing here reads a clock, a socket or a store. A value goes
//// in, JSON comes out, and the same value gives the same text on either target.
////
//// There are three replies. `sessions.insight_heads` is a list of `Head`s, one
//// line of facts for each session. `sessions.insight_cards` is a list of `Row`s,
//// one session's cards in drawing order with the point a press may mark and how
//// many cards were left out of each group. `insights.source` is the records
//// that a card cites.
////
//// ## Flow
////
//// `build_row` → `settle` → `assemble` → `row_json` → `shown_json`
////
//// 1. `build_row` takes the cards that `card.build` made and fits them to the
////    row's byte limit with `fit.fit`, using `measure`, which counts the bytes
////    that `shown_json` writes.
//// 2. `settle` repeats the fit with a smaller budget while the whole row, with
////    its left-out entries and its press point, is still over the limit,
////    because what is left out decides how long the entries are.
//// 3. `assemble` makes the row from what was delivered. `card.mark_to` decides
////    whether a press may mark, from the cards that were delivered, so a mark
////    never passes a card that was not sent.
//// 4. `row_json`, `heads_json` and `source_json` write the replies.
////
//// ## The bounds
////
//// Every bound of section 7 is here and nowhere else: a reply of heads names at
//// most 24 sessions, a reply of rows at most 8, a row is at most 7,000 encoded
//// bytes, a text of a card or a record at most 1,600 encoded bytes (a longer one
//// is cut and the card or record says so), a card carries at most 4 references,
//// and a reply of sources at most 5 records and 10,000 bytes. A list over its
//// bound is refused with `TooMany`, because the daemon bounds each request
//// before it reads and a longer list is a bug in the caller. A card or record
//// is never dropped to meet a byte limit without being counted: a card that
//// leaves a row is counted in that row's `left`.
////
//// ## What the encoders do not decide
////
//// They never choose whom a quote is by when the card does not say. A waiting
//// row, a claim and an answer name their author, an open row names it when its
//// copy records one, and `by_of` gives it. A line, a gap and a count name
//// nobody, and the caller supplies a `by` in the card's `Extras` if it has one.
//// A card with no `by` is drawn as "Another source".

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/insight/card.{type Card}
import session_view/insight/codec
import session_view/insight/fact
import session_view/insight/fit
import session_view/insight/input.{type Principal}

// ---------------------------------------------------------------------------
// The bounds
// ---------------------------------------------------------------------------

/// The most sessions a reply of heads names.
pub const heads_most = 24

/// The most rows a reply of cards holds.
pub const rows_most = 8

/// The most encoded bytes of one row.
pub const row_bytes = 7000

/// The most encoded bytes of one text of a card or a record.
pub const text_bytes = 1600

/// The most references one card carries.
pub const refs_most = 4

/// The most records a reply of sources holds: four cited records and the one
/// agent message that a claim accepts.
pub const records_most = 5

/// The most encoded bytes of a reply of sources.
pub const source_bytes = 10_000

/// The most bytes of the name drawn for a person (decision D9). The encoders do
/// not cut a name, because a cut name tells nothing. A card that a longer name
/// made too big for its row is left out and counted. The size proof relies on
/// this limit.
pub const name_bytes = 160

/// The most bytes of a principal's id (decision D9), used by the size proof for
/// the same reason as `name_bytes`.
pub const principal_bytes = 128

/// The name drawn for the reader's own messages.
const reader_name = "You"

// ---------------------------------------------------------------------------
// The types
// ---------------------------------------------------------------------------

/// Why a reply was not written.
pub type Refusal {
  /// A list is longer than the reply may hold. The limit is given.
  TooMany(limit: Int)
}

/// How fresh a session's insights are, or why they are not being kept.
pub type Status {
  Current
  Behind
  Working
  Off
  NoRoute
  Consent
  Budget
  Limit
  Failed
  TooLarge
  NotRead
}

/// Whether a count of newer records is exact or a lower bound.
pub type Newer {
  Exact
  AtLeast
}

/// Whether some card may be waiting on the reader. A head always says one or the
/// other.
pub type MayWait {
  WaitYes
  WaitNo
}

/// A point in the session's records that the cards cover.
pub type Stamp {
  Stamp(seq: Int, at: Int)
}

/// A reader's mark, or the mark a press would store: the covered record, the
/// brief number and the time of that record.
pub type Mark {
  Mark(seq: Int, brief: Int, at: Int)
}

/// One session's line of facts, from `sessions.insight_heads`.
pub type Head {
  Head(
    session: String,
    status: Status,
    covers_to: Option(Stamp),
    newer_records: Int,
    newer: Newer,
    records_at: Int,
    written_at: Int,
    /// The reader's mark. Without one `new_cards` is null as well.
    mark: Option(Mark),
    new_cards: Option(Int),
    newest_card_at: Option(Int),
    open_rows: Int,
    may_wait: MayWait,
    gaps: Int,
  )
}

/// Whether a quote was written by the reader. Only `FromReader` is ever drawn
/// as "you".
pub type Origin {
  FromReader
  FromOther
}

/// What wrote a quote or a cited record.
pub type Role {
  PersonRole
  AgentRole
  SubagentRole
  ToolRole
  AttachmentRole
  HarnessRole
}

/// Who wrote a quote, as a card's `by` says it (addendum, rule 1).
pub type By {
  By(
    from: Origin,
    role: Role,
    /// Tells people apart. It is never drawn.
    principal: Option(String),
    /// The name drawn for a person.
    name: Option(String),
    /// How two people drawn under one name are told apart.
    same: card.Same,
  )
}

/// The reader's own mark on a brief line.
pub type LineMark {
  Useful
  Noise
  Wrong
}

/// Why a reader's stored mark does not apply to a row's copy, when it was made
/// on the same generation (protocol-change/135, "Marks after a rewind").
pub type Reset {
  /// The mark was made on another lineage of this generation, so a rewind
  /// replaced the history it counted.
  Rewind
}

/// What a card carries that `card.Card` does not hold.
pub type Extras {
  Extras(
    /// Who wrote the quote. `by_of` gives it for the cards that name an author.
    by: Option(By),
    /// The cards this card cites. Only the first `refs_most` are sent.
    refs: List(card.Ref),
    /// The reader's own mark on a line.
    mark: Option(LineMark),
  )
}

/// A card as a row delivers it: clipped, with what it carries besides.
pub type Shown {
  Shown(card: Card, extras: Extras)
}

/// Cards left out of one group of a row, and of one person in `people`.
pub type Left {
  Left(
    group: card.Group,
    /// Set only in `people`.
    by: Option(By),
    cards: Int,
    /// How many of them were open problems. It is never above `cards`.
    open: Int,
  )
}

/// One session's cards, from `sessions.insight_cards`.
pub type Row {
  Row(
    session: String,
    status: Status,
    view: String,
    covers_to: Option(Stamp),
    mark: Option(Mark),
    /// What a press may mark, or nothing when a card that a press would pass was
    /// not delivered.
    mark_to: Option(Mark),
    cards: List(Shown),
    left: List(Left),
    /// Why the reader has no valid mark, when a rewind is the reason. `build_row`
    /// leaves it empty, because only the caller reads the reader's stored mark.
    reset: Option(Reset),
  )
}

/// What `build_row` needs to make one row.
pub type Given {
  Given(
    session: String,
    status: Status,
    /// The view's token, sent back with a press.
    view: String,
    /// The reader's stored mark with its time, or nothing.
    mark: Option(Mark),
    /// The cards of the session, built for this reader.
    built: card.Built,
    /// The reader, who decides which `by` is the reader's.
    reader: Principal,
    /// What each card carries besides its own fields.
    extras: fn(Card) -> Extras,
  )
}

/// Whether a record's text was cut.
pub type Clip {
  Complete
  Cut
}

/// One cited record, from `insights.source`.
pub type Record {
  Record(
    entry: String,
    seq: Option(Int),
    at: Option(Int),
    by: Role,
    name: Option(String),
    text: String,
    clipped: Clip,
  )
}

/// The records cited by one card.
pub type Sources {
  Sources(session: String, id: String, records: List(Record))
}

// ---------------------------------------------------------------------------
// Building a row
// ---------------------------------------------------------------------------

/// Makes one row: fits the cards to `row_bytes` and says what a press may mark.
/// Cards leave in the order of `fit`, and each group's loss is counted in
/// `left`. `mark_to` is withheld whenever a card that a press would pass was not
/// delivered (`card.mark_to`). One row's cards are one page, so it is the last.
///
/// ## Examples
///
/// ```gleam
/// let empty = input.Input(None, [], [], [], [], state.Counts(0, 0), [])
/// let assert Ok(reader) = input.principal("p1")
/// let built = card.build(empty, reader, mark.NoMark)
/// let given = reply.Given("s1", reply.Current, "1.1.1.n", None, built, reader, fn(_) { reply.Extras(None, [], None) })
/// assert reply.build_row(given).cards == []
/// ```
pub fn build_row(given: Given) -> Row {
  let ceiling = assemble(given, fit.fit([], measure(given), limits(0)))

  // The fixed fields are written whatever is delivered, and a `mark_to` that is
  // sent is as long as the longest one that the view could give.
  let fixed = row_size(Row(..ceiling, mark_to: widest_mark_to(given)))

  settle(given, row_bytes - fixed)
}

/// Fits with `budget` bytes for the cards, and fits again with less while the
/// whole row, `left` and `mark_to` included, is still over `row_bytes`. The
/// budget falls by at least one byte each time and a row with no cards cannot
/// fall further, so this ends. A row of no cards whose `left` alone is over the
/// limit is returned as it is, since nothing more can leave it.
fn settle(given: Given, budget: Int) -> Row {
  let row =
    assemble(given, fit.fit(given.built.cards, measure(given), limits(budget)))
  let over = row_size(row) - row_bytes

  // Only a positive budget can still shrink, because at zero every card has
  // already left.
  case over > 0 && budget > 0 {
    True -> settle(given, budget - over)
    False -> row
  }
}

/// The limits of one fit: the cards share `budget` bytes, and a text is cut at
/// `text_bytes`.
fn limits(budget: Int) -> fit.Limits {
  fit.Limits(row_bytes: budget, text_bytes:)
}

/// The row that a fit gives: the delivered cards with what each carries, what
/// was left out of each group, and what a press may mark.
fn assemble(given: Given, fitted: fit.Fitted) -> Row {
  let delivered = list.map(fitted.delivered, card.ref)
  let reader = input.principal_id(given.reader)

  Row(
    session: given.session,
    status: given.status,
    view: given.view,
    covers_to: option.map(given.built.covers, fn(covers) {
      Stamp(covers.seq, covers.at)
    }),
    mark: given.mark,
    mark_to: marked_to(given.built, delivered),
    cards: list.map(fitted.delivered, fn(one) { Shown(one, given.extras(one)) }),
    left: list.map(fitted.omitted, left_of(_, reader)),
    reset: None,
  )
}

/// What a press of this row's `mark_to` may mark: the covered point and the
/// brief number that `card.mark_to` allows, with the time of the covered record.
fn marked_to(built: card.Built, delivered: List(card.Ref)) -> Option(Mark) {
  case card.mark_to(built, delivered, card.LastPage), built.covers {
    Some(#(seq, number)), Some(covers) -> Some(Mark(seq, number, covers.at))
    Some(_), None | None, _ -> None
  }
}

/// The `mark_to` that a view could give if every card were delivered. It stands
/// in for the real one when the fixed fields are measured.
fn widest_mark_to(given: Given) -> Option(Mark) {
  case given.built.covers, given.built.number {
    Some(covers), Some(number) -> Some(Mark(covers.seq, number, covers.at))
    Some(_), None | None, _ -> None
  }
}

/// One group's loss, with the person it is about when it is a person's group.
fn left_of(omitted: fit.Omitted, reader: String) -> Left {
  // Only a person's group names a person, and every other group names nobody.
  let by = case omitted.group {
    card.FromMessages(sender) -> Some(sender_by(sender, reader))
    card.WaitingOnYou
    | card.WhereItStands
    | card.ResultsAndCaveats
    | card.AgentChoices
    | card.CorrectionsAndChanges
    | card.CountedByLoom -> None
  }

  Left(omitted.group, by, omitted.cards, omitted.problems)
}

/// The byte measure that `fit` uses: the bytes of a string as `string_json`
/// writes it, and the bytes of a card as `shown_json` writes it with a comma.
/// The same text is measured and written, so a row that fits by this measure is
/// at most that long.
pub fn measure(given: Given) -> fit.Measure {
  fit.Measure(text: text_size, card: fn(one) {
    size_of(shown_json(Shown(one, given.extras(one)))) + 1
  })
}

/// The encoded bytes of a text's content, without its two quotes. A newline is
/// two bytes and a control character six, so this is what the limit of a text
/// counts.
///
/// ## Examples
///
/// ```gleam
/// assert reply.text_size("ab\n") == 4
/// ```
pub fn text_size(words: String) -> Int {
  size_of(json.String(words)) - 2
}

/// The encoded bytes of a value.
fn size_of(value: JsonValue) -> Int {
  string.byte_size(json.to_string(value))
}

/// The encoded bytes of a row.
///
/// ## Examples
///
/// ```gleam
/// let row = reply.Row("s1", reply.Off, "v", None, None, None, [], [], None)
/// assert reply.row_size(row) == string.byte_size(json.to_string(reply.row_json(row)))
/// ```
pub fn row_size(row: Row) -> Int {
  size_of(row_json(row))
}

// ---------------------------------------------------------------------------
// Who wrote a quote
// ---------------------------------------------------------------------------

/// The author that a card names itself: a waiting row's author, an open row's
/// recorded author if it has one, and the sender of a claim or an answer. A
/// line, a gap and a count name nobody.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// let assert Ok(reader) = input.principal("p1")
/// assert reply.by_of(count, reader) == None
/// ```
pub fn by_of(one: Card, reader: Principal) -> Option(By) {
  let id = input.principal_id(reader)

  // The cards that name their author give it, and the others leave it to the
  // caller.
  case one {
    card.Dated(content: card.WaitingCard(author:, ..), ..) ->
      Some(author_by(author))
    card.Dated(content: card.ClaimCard(sender:, ..), ..)
    | card.Dated(content: card.AnswerCard(sender:, ..), ..) ->
      Some(sender_by(sender, id))
    card.Dated(content: card.OpenCard(author:, ..), ..) ->
      option.map(author, author_by)
    card.Dated(content: card.LineCard(..), ..)
    | card.Dated(content: card.GapCard(..), ..)
    | card.Tally(..) -> None
  }
}

/// The author of a person's message, from who sent it. The reader is the reader
/// whatever name is drawn, and no other person ever is.
fn sender_by(sender: card.Sender, reader: String) -> By {
  case sender {
    card.Reader ->
      By(FromReader, PersonRole, Some(reader), Some(reader_name), card.Distinct)
    card.Person(principal:, name:, same:) ->
      By(FromOther, PersonRole, some_text(principal), some_text(name), same)
  }
}

/// The author a row's quoted record names. Nobody here is the reader, because
/// a name for display never decides that.
fn author_by(author: fact.Author) -> By {
  case author {
    fact.ByAgent -> by_role(AgentRole)
    fact.BySubagent -> by_role(SubagentRole)
    fact.ByTool(..) -> by_role(ToolRole)
    fact.ByAttachment -> by_role(AttachmentRole)
    fact.ByOther(..) -> by_role(HarnessRole)
    fact.ByPerson(name:, principal:) ->
      By(
        FromOther,
        PersonRole,
        some_text(principal),
        some_text(name),
        card.Distinct,
      )
  }
}

/// An author that is a role and nobody in particular.
fn by_role(role: Role) -> By {
  By(FromOther, role, None, None, card.Distinct)
}

/// A text, or nothing when it is empty or only spaces.
fn some_text(words: String) -> Option(String) {
  case string.trim(words) {
    "" -> None
    _ -> Some(words)
  }
}

// ---------------------------------------------------------------------------
// The heads
// ---------------------------------------------------------------------------

/// The reply of `sessions.insight_heads`: `{"heads":[...]}`. At most
/// `heads_most` heads.
///
/// ## Examples
///
/// ```gleam
/// assert reply.heads_json([]) == Ok(json.Object([#("heads", json.Array([]))]))
/// ```
pub fn heads_json(heads: List(Head)) -> Result(JsonValue, Refusal) {
  case list.length(heads) > heads_most {
    True -> Error(TooMany(heads_most))
    False ->
      Ok(json.Object([#("heads", json.Array(list.map(heads, head_json)))]))
  }
}

/// One head. A row is at most 600 bytes, since a session id is at most 128
/// bytes and every other member is a word or a number.
///
/// ## Examples
///
/// ```gleam
/// let head = reply.Head("s1", reply.Off, None, 0, reply.Exact, 1, 1, None, None, None, 0, reply.WaitNo, 0)
/// assert reply.head_json(head) == reply.head_json(head)
/// ```
pub fn head_json(head: Head) -> JsonValue {
  json.Object([
    #("session", json.String(head.session)),
    #("status", json.String(status_word(head.status))),
    #("covers_to", stamp_json(head.covers_to)),
    #("newer_records", json.Int(head.newer_records)),
    #("newer", json.String(newer_word(head.newer))),
    #("records_at", json.Int(head.records_at)),
    #("written_at", json.Int(head.written_at)),
    #("mark", mark_json(head.mark)),
    #("new_cards", nullable_int(head.new_cards)),
    #("newest_card_at", nullable_int(head.newest_card_at)),
    #("open_rows", json.Int(head.open_rows)),
    #("may_wait", json.String(wait_word(head.may_wait))),
    #("gaps", json.Int(head.gaps)),
  ])
}

/// The word of a status.
///
/// ## Examples
///
/// ```gleam
/// assert reply.status_word(reply.NoRoute) == "no_route"
/// ```
pub fn status_word(status: Status) -> String {
  case status {
    Current -> "current"
    Behind -> "behind"
    Working -> "working"
    Off -> "off"
    NoRoute -> "no_route"
    Consent -> "consent"
    Budget -> "budget"
    Limit -> "limit"
    Failed -> "failed"
    TooLarge -> "too_large"
    NotRead -> "not_read"
  }
}

/// The word of a count of newer records.
fn newer_word(newer: Newer) -> String {
  case newer {
    Exact -> "exact"
    AtLeast -> "at_least"
  }
}

/// The word of a head's `may_wait`.
fn wait_word(wait: MayWait) -> String {
  case wait {
    WaitYes -> "yes"
    WaitNo -> "no"
  }
}

/// A covered point, or null.
fn stamp_json(stamp: Option(Stamp)) -> JsonValue {
  case stamp {
    Some(Stamp(seq:, at:)) ->
      json.Object([#("seq", json.Int(seq)), #("at", json.Int(at))])
    None -> json.Null
  }
}

/// A mark, or null.
fn mark_json(mark: Option(Mark)) -> JsonValue {
  case mark {
    Some(Mark(seq:, brief:, at:)) ->
      json.Object([
        #("seq", json.Int(seq)),
        #("brief", json.Int(brief)),
        #("at", json.Int(at)),
      ])
    None -> json.Null
  }
}

/// A number, or null.
fn nullable_int(number: Option(Int)) -> JsonValue {
  case number {
    Some(found) -> json.Int(found)
    None -> json.Null
  }
}

// ---------------------------------------------------------------------------
// The rows
// ---------------------------------------------------------------------------

/// The reply of `sessions.insight_cards`: `{"rows":[...]}`. At most `rows_most`
/// rows.
///
/// ## Examples
///
/// ```gleam
/// assert reply.rows_json([]) == Ok(json.Object([#("rows", json.Array([]))]))
/// ```
pub fn rows_json(rows: List(Row)) -> Result(JsonValue, Refusal) {
  case list.length(rows) > rows_most {
    True -> Error(TooMany(rows_most))
    False -> Ok(json.Object([#("rows", json.Array(list.map(rows, row_json)))]))
  }
}

/// One row.
///
/// ## Examples
///
/// ```gleam
/// let row = reply.Row("s1", reply.Off, "v", None, None, None, [], [], None)
/// assert reply.row_json(row) == reply.row_json(row)
/// ```
pub fn row_json(row: Row) -> JsonValue {
  json.Object(list.append(
    [
      #("session", json.String(row.session)),
      #("status", json.String(status_word(row.status))),
      #("view", json.String(row.view)),
      #("covers_to", stamp_json(row.covers_to)),
      #("mark", mark_json(row.mark)),
      #("mark_to", mark_json(row.mark_to)),
      #("cards", json.Array(list.map(row.cards, shown_json))),
      #("left", json.Array(list.map(row.left, left_json))),
    ],
    reset_json(row.reset),
  ))
}

/// The `mark_reset` member of a row, which is absent unless a rewind reset the
/// reader's mark (protocol-change/135, section 7).
fn reset_json(reset: Option(Reset)) -> List(#(String, JsonValue)) {
  case reset {
    Some(Rewind) -> [#("mark_reset", json.String("rewind"))]
    None -> []
  }
}

/// One entry of `left` (addendum, rule 2).
fn left_json(entry: Left) -> JsonValue {
  json.Object([
    #("group", json.String(group_word(entry.group))),
    #("by", by_json(entry.by)),
    #("cards", json.Int(entry.cards)),
    #("open", json.Int(entry.open)),
  ])
}

/// One card of a row. The members follow section 7, in that order. A waiting
/// row sends no model text, whatever the card holds.
///
/// ## Examples
///
/// ```gleam
/// let count = card.Tally(card.Count(card.FailedResponses, 3))
/// let json = reply.shown_json(reply.Shown(count, reply.Extras(None, [], None)))
/// assert json == reply.shown_json(reply.Shown(count, reply.Extras(None, [], None)))
/// ```
pub fn shown_json(shown: Shown) -> JsonValue {
  let one = shown.card
  let place = card.position(one)

  json.Object([
    #("id", json.String(card.ref_key(card.ref(one)))),
    #("group", json.String(group_word(card.group(one)))),
    #("kind", json.String(kind_word(card.kind(one)))),
    #("seq", nullable_int(option.map(place, fn(at) { at.seq }))),
    #("at", nullable_int(option.map(place, fn(at) { at.at }))),
    #("age", json.String(age_word(one))),
    #("source", json.String(source_word(one))),
    #("text", json.String(text_of(one))),
    #("quote", codec.optional_text(quote_of(one))),
    #("by", by_json(shown.extras.by)),
    #("refs", refs_json(shown.extras.refs)),
    #("changed", json.String(changed_word(one))),
    #("my_mark", mark_word(shown.extras.mark)),
    #("clipped", clipped_json(one)),
  ])
}

/// The group's word.
///
/// ## Examples
///
/// ```gleam
/// assert reply.group_word(card.CountedByLoom) == "counted"
/// ```
pub fn group_word(group: card.Group) -> String {
  case group {
    card.WaitingOnYou -> "waiting"
    card.WhereItStands -> "where"
    card.ResultsAndCaveats -> "results"
    card.AgentChoices -> "choices"
    card.CorrectionsAndChanges -> "changes"
    card.FromMessages(..) -> "people"
    card.CountedByLoom -> "counted"
  }
}

/// The kind's word. Section 7 lists 19, and the addendum adds `settled`.
///
/// ## Examples
///
/// ```gleam
/// assert reply.kind_word(card.Settled) == "settled"
/// ```
pub fn kind_word(kind: card.Kind) -> String {
  case kind {
    card.Status -> "status"
    card.Decision -> "decision"
    card.Outcome -> "result"
    card.Change -> "change"
    card.Milestone -> "milestone"
    card.Event -> "event"
    card.Progress -> "progress"
    card.Blocker -> "blocker"
    card.Caveat -> "caveat"
    card.Settled -> "settled"
    card.Asked -> "asked"
    card.Chose -> "chose"
    card.Approved -> "approved"
    card.Limited -> "limited"
    card.RuledOut -> "ruled_out"
    card.Corrected -> "corrected"
    card.Answered -> "answered"
    card.NotSummarized -> "gap"
    card.Counted -> "count"
    card.MayBeWaiting -> "waiting"
  }
}

/// The word of a card's age. A count has no age, so it is `unmarked`.
fn age_word(one: Card) -> String {
  case one {
    card.Dated(age: card.New, ..) -> "new"
    card.Dated(age: card.Before, ..) -> "before"
    card.Dated(age: card.Unmarked, ..) | card.Tally(..) -> "unmarked"
  }
}

/// The word of what a card's words come from, which says what can be opened
/// under it.
fn source_word(one: Card) -> String {
  case one {
    card.Dated(content: card.LineCard(..), ..) -> "brief"
    card.Dated(content: card.OpenCard(..), ..) -> "fact"
    card.Dated(content: card.WaitingCard(..), ..) -> "quote"
    card.Dated(content: card.ClaimCard(..), ..) -> "claim"
    card.Dated(content: card.AnswerCard(..), ..) -> "answer"
    card.Dated(content: card.GapCard(..), ..) -> "gap"
    card.Tally(..) -> "harness"
  }
}

/// The words of a card. A waiting row has none, because it holds no text that a
/// model wrote. An open row's reason and its settlement follow its words, each
/// on a line of its own. An answer is its questions and then its answers.
fn text_of(one: Card) -> String {
  case one {
    card.Tally(count:) -> card.count_words(count)
    card.Dated(content:, ..) -> content_text(content)
  }
}

/// The words of a dated card's content.
fn content_text(content: card.Content) -> String {
  case content {
    card.LineCard(text:, ..) -> text
    card.WaitingCard(..) -> ""
    card.ClaimCard(claim:, ..) -> claim.text
    card.AnswerCard(answer:, ..) -> answer.question <> "\n" <> answer.answer
    card.GapCard(from_seq:, to_seq:, reason:) ->
      card.gap_words(from_seq, to_seq, reason)
    card.OpenCard(text:, why:, settlement:, ..) ->
      [Some(text), why, some_text(card.settlement_words(settlement))]
      |> option.values
      |> string.join("\n")
  }
}

/// The quote under a card, or nothing.
fn quote_of(one: Card) -> Option(String) {
  case one {
    card.Dated(content: card.OpenCard(quote:, ..), ..)
    | card.Dated(content: card.WaitingCard(quote:, ..), ..) -> Some(quote)
    card.Dated(content: card.ClaimCard(claim:, ..), ..) -> Some(claim.quote)
    card.Dated(content: card.LineCard(..), ..)
    | card.Dated(content: card.AnswerCard(..), ..)
    | card.Dated(content: card.GapCard(..), ..)
    | card.Tally(..) -> None
  }
}

/// Whether a line's facts moved on since it was written, as the copy words it.
/// Only a line can have.
fn changed_word(one: Card) -> String {
  case one {
    card.Dated(content: card.LineCard(currency: input.ChangedSince, ..), ..) ->
      "yes"
    card.Dated(content: card.LineCard(currency: input.Current, ..), ..)
    | card.Dated(content: card.OpenCard(..), ..)
    | card.Dated(content: card.WaitingCard(..), ..)
    | card.Dated(content: card.ClaimCard(..), ..)
    | card.Dated(content: card.AnswerCard(..), ..)
    | card.Dated(content: card.GapCard(..), ..)
    | card.Tally(..) -> "no"
  }
}

/// The reader's own mark on a line, or null.
fn mark_word(mark: Option(LineMark)) -> JsonValue {
  case mark {
    Some(Useful) -> json.String("useful")
    Some(Noise) -> json.String("noise")
    Some(Wrong) -> json.String("wrong")
    None -> json.Null
  }
}

/// The references of a card: the first `refs_most`, as their keys.
fn refs_json(refs: List(card.Ref)) -> JsonValue {
  json.Array(
    list.take(refs, refs_most)
    |> list.map(fn(ref) { json.String(card.ref_key(ref)) }),
  )
}

/// The names of the texts that were cut (addendum, rule 3).
fn clipped_json(one: Card) -> JsonValue {
  case one {
    card.Dated(clipped:, ..) ->
      json.Array(list.map(clipped, fn(text) { json.String(text_word(text)) }))
    card.Tally(..) -> json.Array([])
  }
}

/// The name of a text of a card.
///
/// ## Examples
///
/// ```gleam
/// assert reply.text_word(card.QuoteText) == "quote_text"
/// ```
pub fn text_word(text: card.Text) -> String {
  case text {
    card.LineText -> "line_text"
    card.OpenText -> "open_text"
    card.OpenWhy -> "open_why"
    card.QuoteText -> "quote_text"
    card.ClaimText -> "claim_text"
    card.ProposalText -> "proposal_text"
    card.QuestionText -> "question_text"
    card.AnswerText -> "answer_text"
  }
}

/// A card's `by`, or null (addendum, rule 1).
fn by_json(by: Option(By)) -> JsonValue {
  case by {
    Some(found) ->
      json.Object([
        #("from", json.String(origin_word(found.from))),
        #("role", json.String(role_word(found.role))),
        #("principal", codec.optional_text(found.principal)),
        #("name", codec.optional_text(found.name)),
        #("same", same_json(found.same)),
      ])
    None -> json.Null
  }
}

/// The word of an origin.
fn origin_word(origin: Origin) -> String {
  case origin {
    FromReader -> "reader"
    FromOther -> "other"
  }
}

/// The word of a role.
fn role_word(role: Role) -> String {
  case role {
    PersonRole -> "person"
    AgentRole -> "agent"
    SubagentRole -> "subagent"
    ToolRole -> "tool"
    AttachmentRole -> "attachment"
    HarnessRole -> "harness"
  }
}

/// How people of one name are told apart, or null.
fn same_json(same: card.Same) -> JsonValue {
  case same {
    card.Distinct -> json.Null
    card.Numbered(number:, of:) ->
      json.Object([#("number", json.Int(number)), #("of", json.Int(of))])
  }
}

// ---------------------------------------------------------------------------
// The sources
// ---------------------------------------------------------------------------

/// The reply of `insights.source`: `{"session","id","records":[...]}`. At most
/// `records_most` records, each text cut to `text_bytes` with the record saying
/// so. The whole reply is at most `source_bytes`, because five records of two
/// texts of 1,600 bytes at the most and a name of 160 are about 9,200.
///
/// ## Examples
///
/// ```gleam
/// let none = reply.Sources("s1", "f1", [])
/// assert reply.source_json(none) == reply.source_json(none)
/// ```
pub fn source_json(sources: Sources) -> Result(JsonValue, Refusal) {
  case list.length(sources.records) > records_most {
    True -> Error(TooMany(records_most))
    False ->
      Ok(
        json.Object([
          #("session", json.String(sources.session)),
          #("id", json.String(sources.id)),
          #("records", json.Array(list.map(sources.records, record_json))),
        ]),
      )
  }
}

/// One record, with its text cut to `text_bytes` when it is longer.
fn record_json(record: Record) -> JsonValue {
  let #(words, cut) = cut_record(record)

  json.Object([
    #("entry", json.String(record.entry)),
    #("seq", nullable_int(record.seq)),
    #("at", nullable_int(record.at)),
    #("by", json.String(role_word(record.by))),
    #("name", codec.optional_text(record.name)),
    #("text", json.String(words)),
    #("clipped", json.String(clip_word(cut))),
  ])
}

/// A record's text as it is sent, and whether it was cut here or before.
fn cut_record(record: Record) -> #(String, Clip) {
  let measure = fit.Measure(text: text_size, card: fn(_) { 0 })

  // A text that had to be cut here is cut, and one that fits keeps the word it
  // came with, since an earlier step may already have cut it.
  case fit.clip_words(record.text, measure, text_bytes) {
    Some(shorter) -> #(shorter, Cut)
    None -> #(record.text, record.clipped)
  }
}

/// The word of whether a record was cut. The pages read `no` as whole and any
/// other word as cut.
fn clip_word(clip: Clip) -> String {
  case clip {
    Complete -> "no"
    Cut -> "yes"
  }
}
