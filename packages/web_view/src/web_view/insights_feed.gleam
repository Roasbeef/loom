//// What the Insights page reads from the daemon: the replies of
//// `sessions.insight_heads` and `sessions.insight_cards`, and the records of
//// `insights.source` (protocol-change/135, section 7).
////
//// A head is one line of facts about a session's insights. A row holds one
//// session's cards in drawing order, the point a press of "Mark all caught up"
//// would mark it up to, and how many cards were left out of each group to make
//// it fit. This module is the types and the total decoders. It draws nothing,
//// orders nothing and performs no I/O.
////
//// ## Flow
////
//// `decode_heads` → `head`, and `decode_rows` → `row` → `card_of`, `left`,
//// and `decode_sources` → `record`
////
//// 1. Each decoder reads one reply and keeps every item that reads. A damaged
////    item is skipped and counted in the reply's unread field, so its
////    neighbours still draw.
//// 2. A row that lost a card or a left-out entry, or whose lists were not
////    lists, is marked `Incomplete`. It still draws what it has, and the page
////    never marks it caught up, because a press would cover a card that was
////    never shown.
//// 3. A word the page does not know becomes the value the protocol names for
////    it: an unknown status is `NotRead`, and a row with that status has no
////    cards.
////
//// ## What is session text
////
//// A card's words, its quote, a name and a source record's text were written by
//// a model, a tool or a person. They are wrapped in `session_brief.Untrusted`,
//// so a page must say `untrusted_text` to read one and draws it as a text node.
//// Ids, sessions and views are the daemon's own and are only ever sent back in
//// messages. They are never drawn, and never an attribute or a key.
////
//// ## Two drafts
////
//// 135 does not fix two shapes yet. Each has one small decoder here, `author`
//// and `left`, so they are easy to change when 135 does.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import session_view/insight/card
import web_view/session_brief.{type Untrusted}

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

  /// Also what any status this page does not know becomes.
  NotRead
}

/// Whether a count of newer records is exact or a lower bound.
pub type Newer {
  Exact

  /// Also what any word this page does not know becomes.
  AtLeast
}

/// Whether some card may be waiting on the reader.
pub type Wait {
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
    /// The reader's mark. Without one there is no new count.
    mark: Option(Mark),
    new_cards: Option(Int),
    newest_card_at: Option(Int),
    open_rows: Int,
    may_wait: Wait,
    gaps: Int,
  )
}

/// The heads of a reply and how many items could not be read.
pub type Heads {
  Heads(heads: List(Head), unread: Int)
}

/// The groups of a row's cards, as the wire names them.
pub type Group {
  InWaiting
  InWhere
  InResults
  InChoices
  InChanges
  InPeople
  InCounted

  /// Also what any group this page does not know becomes.
  InOther
}

/// A card's kind: one of the shared words, or a note when the word is unknown.
pub type Kind {
  Known(card.Kind)
  Note
}

/// Where a card's words come from, which says what can be opened under it.
pub type Source {
  FromBrief
  FromFact
  FromClaim
  FromAnswer
  FromQuote
  FromGap
  FromHarness

  /// Also what any source this page does not know becomes: nothing to open.
  NoSource
}

/// Whether a quote was written by the reader. Only `FromReader` is ever drawn
/// as "you".
pub type Origin {
  FromReader

  /// Also what any word this page does not know becomes.
  FromOther
}

/// What wrote a quote.
pub type Role {
  PersonRole
  AgentRole
  SubagentRole
  ToolRole
  AttachmentRole
  HarnessRole

  /// Also what any role this page does not know becomes.
  UnknownRole
}

/// How two people drawn under one name are told apart.
pub type Same {
  Same(number: Int, of: Int)
}

/// Who wrote a quote (draft 1 of the two that 135 does not fix yet). The
/// principal tells people apart and is never drawn.
pub type Author {
  Author(
    from: Origin,
    role: Role,
    principal: Option(String),
    name: Option(Untrusted),
    same: Option(Same),
  )
}

/// The reader's own mark on a line.
pub type LineMark {
  Useful
  Noise
  Wrong
}

/// One card of a row.
pub type Card {
  Card(
    /// The card's identity, used in messages only.
    id: String,
    group: Group,
    kind: Kind,
    seq: Option(Int),
    at: Option(Int),
    age: card.Age,
    source: Source,
    text: Untrusted,
    quote: Option(Untrusted),
    by: Option(Author),
    mark: Option(LineMark),
    /// The texts of the card that were cut to fit.
    clipped: List(card.Text),
  )
}

/// Cards left out of one group of a row (draft 2 of the two that 135 does not
/// fix yet).
pub type Left {
  Left(group: Group, principal: Option(String), cards: Int, open: Int)
}

/// Whether a row holds everything the daemon sent for it.
pub type Completeness {
  Complete

  /// A card or an entry could not be read, or a list was missing.
  Incomplete
}

/// One session's cards, from `sessions.insight_cards`.
pub type Row {
  Row(
    session: String,
    status: Status,
    /// The view the cards were built from, sent back with a press.
    view: String,
    covers_to: Option(Stamp),
    mark: Option(Mark),
    /// What a press would mark the session up to, when the reply holds every
    /// new card.
    mark_to: Option(Mark),
    cards: List(Card),
    left: List(Left),
    completeness: Completeness,
  )
}

/// The rows of a reply and how many rows could not be read.
pub type Rows {
  Rows(rows: List(Row), unread: Int)
}

/// Whether a source record's text was cut.
pub type ClipState {
  Clipped
  Whole
}

/// One cited record under a card, from `insights.source`.
pub type Record {
  Record(
    entry: String,
    seq: Int,
    at: Int,
    by: Role,
    name: Option(Untrusted),
    text: Untrusted,
    clipped: ClipState,
  )
}

/// The records cited by one card.
pub type Sources {
  Sources(session: String, id: String, records: List(Record), unread: Int)
}

/// The heads of a reply `{"heads": [...]}`, or nothing for a reply that is not
/// one. A head with no session or status is skipped and counted.
///
/// ## Examples
///
/// ```gleam
/// assert insights_feed.decode_heads(json.Null) == Error(Nil)
/// ```
pub fn decode_heads(value: JsonValue) -> Result(Heads, Nil) {
  use fields <- result.try(object(value))
  use raw <- result.try(array(fields, "heads"))
  let #(heads, unread) = keep(raw, head)

  Ok(Heads(heads:, unread:))
}

/// The rows of a reply `{"rows": [...]}`, or nothing for a reply that is not
/// one. A row with no session, status or view is skipped and counted.
///
/// ## Examples
///
/// ```gleam
/// assert insights_feed.decode_rows(json.Null) == Error(Nil)
/// ```
pub fn decode_rows(value: JsonValue) -> Result(Rows, Nil) {
  use fields <- result.try(object(value))
  use raw <- result.try(array(fields, "rows"))
  let #(rows, unread) = keep(raw, row)

  Ok(Rows(rows:, unread:))
}

/// The records of one `insights.source` reply, or nothing for a reply that is
/// not one. A damaged record is skipped and counted.
///
/// ## Examples
///
/// ```gleam
/// assert insights_feed.decode_sources(json.Null) == Error(Nil)
/// ```
pub fn decode_sources(value: JsonValue) -> Result(Sources, Nil) {
  use fields <- result.try(object(value))
  use session <- result.try(text(fields, "session"))
  use id <- result.try(text(fields, "id"))
  use raw <- result.try(array(fields, "records"))
  let #(records, unread) = keep(raw, record)

  Ok(Sources(session:, id:, records:, unread:))
}

// --- reading ----------------------------------------------------------------

/// The items that read, and how many did not.
fn keep(
  raw: List(JsonValue),
  read: fn(List(#(String, JsonValue))) -> Result(item, Nil),
) -> #(List(item), Int) {
  let read_one = fn(value) { object(value) |> result.try(read) }
  let items = list.filter_map(raw, read_one)

  #(items, list.length(raw) - list.length(items))
}

/// One head.
fn head(fields: List(#(String, JsonValue))) -> Result(Head, Nil) {
  use session <- result.try(text(fields, "session"))
  use status <- result.map(text(fields, "status"))

  Head(
    session:,
    status: status_of(status),
    covers_to: stamp(fields, "covers_to"),
    newer_records: count(fields, "newer_records"),
    newer: case text(fields, "newer") {
      Ok("exact") -> Exact
      Ok(_) | Error(Nil) -> AtLeast
    },
    records_at: count(fields, "records_at"),
    written_at: count(fields, "written_at"),
    mark: mark(fields, "mark"),
    new_cards: option.from_result(whole(fields, "new_cards")),
    newest_card_at: option.from_result(whole(fields, "newest_card_at")),
    open_rows: count(fields, "open_rows"),
    may_wait: case text(fields, "may_wait") {
      Ok("yes") -> WaitYes
      Ok(_) | Error(Nil) -> WaitNo
    },
    gaps: count(fields, "gaps"),
  )
}

/// The status a word names. An unknown word is `NotRead`, as 135 says.
fn status_of(word: String) -> Status {
  case word {
    "current" -> Current
    "behind" -> Behind
    "working" -> Working
    "off" -> Off
    "no_route" -> NoRoute
    "consent" -> Consent
    "budget" -> Budget
    "limit" -> Limit
    "failed" -> Failed
    "too_large" -> TooLarge
    _ -> NotRead
  }
}

/// One row, with the cards of a row whose status is unknown left out.
fn row(fields: List(#(String, JsonValue))) -> Result(Row, Nil) {
  use session <- result.try(text(fields, "session"))
  use status <- result.try(text(fields, "status"))
  use view <- result.map(text(fields, "view"))
  let status = status_of(status)

  // A list that is missing or is not a list counts as one lost item, so the row
  // is incomplete and cannot be marked caught up.
  let #(cards, lost_cards) = case array(fields, "cards") {
    Ok(raw) -> keep(raw, card_of)
    Error(Nil) -> #([], 1)
  }

  // The left-out entries are read the same way, for the same reason.
  let #(left, lost_left) = case array(fields, "left") {
    Ok(raw) -> keep(raw, left)
    Error(Nil) -> #([], 1)
  }

  Row(
    session:,
    status:,
    view:,
    covers_to: stamp(fields, "covers_to"),
    mark: mark(fields, "mark"),
    mark_to: mark(fields, "mark_to"),
    cards: case status {
      NotRead -> []
      Current
      | Behind
      | Working
      | Off
      | NoRoute
      | Consent
      | Budget
      | Limit
      | Failed
      | TooLarge -> cards
    },
    left:,
    completeness: case lost_cards + lost_left {
      0 -> Complete
      _ -> Incomplete
    },
  )
}

/// One card. The words, the quote and the author are session text.
fn card_of(fields: List(#(String, JsonValue))) -> Result(Card, Nil) {
  use id <- result.try(text(fields, "id"))
  use group <- result.try(text(fields, "group"))
  use kind <- result.try(text(fields, "kind"))
  use age <- result.try(text(fields, "age"))
  use source <- result.try(text(fields, "source"))
  use words <- result.try(text(fields, "text"))
  use quote <- result.try(nullable_text(fields, "quote"))
  use by <- result.map(author_of(fields))

  Card(
    id:,
    group: group_of(group),
    kind: kind_of(kind),
    seq: option.from_result(whole(fields, "seq")),
    at: option.from_result(whole(fields, "at")),
    age: age_of(age),
    source: source_of(source),
    text: session_brief.untrusted(words),
    quote: option.map(quote, session_brief.untrusted),
    by:,
    mark: case text(fields, "my_mark") {
      Ok("useful") -> Some(Useful)
      Ok("noise") -> Some(Noise)
      Ok("wrong") -> Some(Wrong)
      Ok(_) | Error(Nil) -> None
    },
    clipped: clipped(fields),
  )
}

/// The group a word names. An unknown word is `InOther`, after the known ones.
fn group_of(word: String) -> Group {
  case word {
    "waiting" -> InWaiting
    "where" -> InWhere
    "results" -> InResults
    "choices" -> InChoices
    "changes" -> InChanges
    "people" -> InPeople
    "counted" -> InCounted
    _ -> InOther
  }
}

/// The kind a word names. An unknown word is a note.
fn kind_of(word: String) -> Kind {
  case word {
    "status" -> Known(card.Status)
    "decision" -> Known(card.Decision)
    "result" -> Known(card.Outcome)
    "change" -> Known(card.Change)
    "milestone" -> Known(card.Milestone)
    "blocker" -> Known(card.Blocker)
    "caveat" -> Known(card.Caveat)
    "event" -> Known(card.Event)
    "progress" -> Known(card.Progress)
    "asked" -> Known(card.Asked)
    "chose" -> Known(card.Chose)
    "approved" -> Known(card.Approved)
    "limited" -> Known(card.Limited)
    "ruled_out" -> Known(card.RuledOut)
    "corrected" -> Known(card.Corrected)
    "answered" -> Known(card.Answered)
    "gap" -> Known(card.CouldNotBeRead)
    "count" -> Known(card.Counted)
    "waiting" -> Known(card.MayBeWaiting)
    _ -> Note
  }
}

/// The age a word names. An unknown word is `Unmarked`.
fn age_of(word: String) -> card.Age {
  case word {
    "new" -> card.New
    "before" -> card.Before
    _ -> card.Unmarked
  }
}

/// The source a word names. An unknown word has no sources to open.
fn source_of(word: String) -> Source {
  case word {
    "brief" -> FromBrief
    "fact" -> FromFact
    "claim" -> FromClaim
    "answer" -> FromAnswer
    "quote" -> FromQuote
    "gap" -> FromGap
    "harness" -> FromHarness
    _ -> NoSource
  }
}

/// The texts of a card that were cut, leaving out words this page does not
/// know.
fn clipped(fields: List(#(String, JsonValue))) -> List(card.Text) {
  // A list that is missing or not a list says nothing was clipped.
  let words = case array(fields, "clipped") {
    Ok(raw) -> list.filter_map(raw, fn(value) { string(value) })
    Error(Nil) -> []
  }

  list.filter_map(words, fn(word) {
    case word {
      "line" -> Ok(card.LineText)
      "open_text" -> Ok(card.OpenText)
      "open_why" -> Ok(card.OpenWhy)
      "quote" -> Ok(card.QuoteText)
      "claim" -> Ok(card.ClaimText)
      "proposal" -> Ok(card.ProposalText)
      "question" -> Ok(card.QuestionText)
      "answer" -> Ok(card.AnswerText)
      _ -> Error(Nil)
    }
  })
}

/// Draft 1 of the two shapes 135 does not fix yet: who wrote a quote. A card
/// has no author when `by` is null or missing, and is damaged when `by` is
/// present and is not an object with a `from` and a `role`.
fn author_of(
  fields: List(#(String, JsonValue)),
) -> Result(Option(Author), Nil) {
  // Null and a missing member are no author. Anything else must read whole.
  case list.key_find(fields, "by") {
    Error(Nil) | Ok(json.Null) -> Ok(None)
    Ok(value) -> {
      use inner <- result.try(object(value))
      use from <- result.try(text(inner, "from"))
      use role <- result.try(text(inner, "role"))

      Ok(
        Some(Author(
          from: case from {
            "reader" -> FromReader
            _ -> FromOther
          },
          role: role_of(role),
          principal: option.from_result(text(inner, "principal")),
          name: option.map(
            option.from_result(text(inner, "name")),
            session_brief.untrusted,
          ),
          same: same(inner),
        )),
      )
    }
  }
}

/// The two numbers that tell people of one name apart, when both read.
fn same(fields: List(#(String, JsonValue))) -> Option(Same) {
  case list.key_find(fields, "same") {
    Ok(value) ->
      object(value)
      |> result.try(fn(inner) {
        use number <- result.try(whole(inner, "number"))
        use of <- result.map(whole(inner, "of"))
        Same(number:, of:)
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

/// The role a word names. An unknown word is `UnknownRole`, drawn as "Another
/// source".
fn role_of(word: String) -> Role {
  case word {
    "person" -> PersonRole
    "agent" -> AgentRole
    "subagent" -> SubagentRole
    "tool" -> ToolRole
    "attachment" -> AttachmentRole
    "harness" -> HarnessRole
    _ -> UnknownRole
  }
}

/// Draft 2 of the two shapes 135 does not fix yet: cards left out of a group.
/// The principal is null except in the people groups.
fn left(fields: List(#(String, JsonValue))) -> Result(Left, Nil) {
  use group <- result.try(text(fields, "group"))
  use cards <- result.try(whole(fields, "cards"))
  use open <- result.map(whole(fields, "open"))

  Left(
    group: group_of(group),
    principal: option.from_result(text(fields, "principal")),
    cards:,
    open:,
  )
}

/// One cited record.
fn record(fields: List(#(String, JsonValue))) -> Result(Record, Nil) {
  use entry <- result.try(text(fields, "entry"))
  use seq <- result.try(whole(fields, "seq"))
  use at <- result.try(whole(fields, "at"))
  use by <- result.try(text(fields, "by"))
  use words <- result.try(text(fields, "text"))
  use clip <- result.map(text(fields, "clipped"))

  Record(
    entry:,
    seq:,
    at:,
    by: role_of(by),
    name: option.map(
      option.from_result(text(fields, "name")),
      session_brief.untrusted,
    ),
    text: session_brief.untrusted(words),
    clipped: case clip {
      "yes" -> Clipped
      _ -> Whole
    },
  )
}

/// A covered point, or nothing when it is null, missing or damaged.
fn stamp(fields: List(#(String, JsonValue)), name: String) -> Option(Stamp) {
  case list.key_find(fields, name) {
    Ok(value) ->
      object(value)
      |> result.try(fn(inner) {
        use seq <- result.try(whole(inner, "seq"))
        use at <- result.map(whole(inner, "at"))
        Stamp(seq:, at:)
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

/// A mark, or nothing when it is null, missing or damaged.
fn mark(fields: List(#(String, JsonValue)), name: String) -> Option(Mark) {
  case list.key_find(fields, name) {
    Ok(value) ->
      object(value)
      |> result.try(fn(inner) {
        use seq <- result.try(whole(inner, "seq"))
        use brief <- result.try(whole(inner, "brief"))
        use at <- result.map(whole(inner, "at"))
        Mark(seq:, brief:, at:)
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

/// The fields of an object.
fn object(value: JsonValue) -> Result(List(#(String, JsonValue)), Nil) {
  case value {
    json.Object(fields) -> Ok(fields)
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// The items of a list member.
fn array(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(List(JsonValue), Nil) {
  case list.key_find(fields, name) {
    Ok(json.Array(items)) -> Ok(items)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// A string.
fn string(value: JsonValue) -> Result(String, Nil) {
  case value {
    json.String(words) -> Ok(words)
    json.Object(_)
    | json.Array(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// A string member.
fn text(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(String, Nil) {
  list.key_find(fields, name) |> result.try(string)
}

/// A member that is a string or null. A missing member is null.
fn nullable_text(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(Option(String), Nil) {
  case list.key_find(fields, name) {
    Error(Nil) | Ok(json.Null) -> Ok(None)
    Ok(json.String(words)) -> Ok(Some(words))
    Ok(_) -> Error(Nil)
  }
}

/// A whole non-negative number.
fn whole(fields: List(#(String, JsonValue)), name: String) -> Result(Int, Nil) {
  case list.key_find(fields, name) {
    Ok(json.Int(number)) if number >= 0 -> Ok(number)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// A count that is zero when it is missing or damaged.
fn count(fields: List(#(String, JsonValue)), name: String) -> Int {
  option.unwrap(option.from_result(whole(fields, name)), 0)
}
