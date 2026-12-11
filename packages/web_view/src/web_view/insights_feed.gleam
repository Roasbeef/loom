//// What the Insights page reads from the daemon: the replies of
//// `sessions.insight_heads` and `sessions.insight_cards`, and the records of
//// `insights.source` (protocol-change/135, section 7), as version 6 of the
//// shared rules reads them.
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
//// 2. A row that lost a card or a left-out entry, or whose lists, view or marks
////    were damaged, keeps what it has and names each damage in `Row.damage`.
////    It is `Incomplete`, and the page never marks it caught up, because a
////    press would cover a card that was never shown.
//// 3. A word the page does not know becomes the value the protocol names for
////    it: an unknown status is `NotRead`, and a row with that status has no
////    cards. A count that is missing or damaged is `None`, never zero.
////
//// ## What is session text
////
//// A card's words, its quote, a name and a source record's text were written by
//// a model, a tool or a person. They are wrapped in `session_brief.Untrusted`,
//// so a page must say `untrusted_text` to read one and draws it as a text node.
//// Ids, sessions and views are the daemon's own and are only ever sent back in
//// messages. A card id or a session id is checked by `checked_id`, so it holds
//// only letters, digits and `.`, `:` and `-`, and may be an element key.
////
//// ## Three drafts
////
//// 135 does not fix three shapes yet. Each has one small decoder here, `author_of`
//// (who wrote a quote), `left` (cards left out of a group) and `clipped` (which
//// texts were cut), so they are easy to change when 135 does.

import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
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

  /// The head sent no word, or a word that is neither "yes" nor "no". It is
  /// never read as "no".
  WaitUnknown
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
    /// How many cards are new, or nothing when it was missing or damaged.
    new_cards: Option(Int),
    newest_card_at: Option(Int),
    /// How many open rows there are, or nothing when it was missing or damaged.
    open_rows: Option(Int),
    may_wait: Wait,
    /// How many stretches could not be read, or nothing when it was missing or
    /// damaged.
    gaps: Option(Int),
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

/// Who wrote a quote (draft 1 of the three that 135 does not fix yet). The
/// principal tells people apart. It can be any text but the empty one, and it
/// is never drawn and never part of an element key.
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

/// What was cut short on a card (draft 3). Only a quote is drawn as a quote, and
/// every other text, known or not, is drawn as a text.
pub type Cut {
  QuoteCut
  TextCut
}

/// One card of a row.
pub type Card {
  Card(
    /// The card's identity, used in messages and keys only. It is a safe id.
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
    /// What was cut to fit, each kind at most once, the quote first.
    clipped: List(Cut),
  )
}

/// Cards left out of one group of a row (draft 2 of the three that 135 does not
/// fix yet). `by` is null except in the people groups.
pub type Left {
  Left(group: Group, by: Option(Author), cards: Int, open: Int)
}

/// Whether a row holds everything the daemon sent for it.
pub type Completeness {
  Complete

  /// Something was damaged. `Row.damage` says what.
  Incomplete
}

/// One way a row can be damaged.
pub type Damage {
  /// A card could not be read, or its id was not a safe id.
  LostCard

  /// A left-out entry could not be read, or said more open problems than cards.
  LostEntry
  NoCardList
  NoEntryList

  /// Two cards had one id. The second was dropped.
  RepeatedCard

  /// `mark` was present and could not be read.
  BadMark

  /// `mark_to` was present and could not be read.
  BadMarkTo

  /// `view` was missing or empty.
  NoView
}

/// Why a reader's mark does not apply to a row, as `mark_reset` says it.
pub type Reset {
  /// `mark_reset: "rewind"`: the mark was made before the session was rewound.
  Rewound
}

/// One session's cards, from `sessions.insight_cards`.
pub type Row {
  Row(
    session: String,
    status: Status,
    /// The view the cards were built from, sent back with a press. It is empty
    /// when the daemon sent none, and then the row is damaged.
    view: String,
    covers_to: Option(Stamp),
    mark: Option(Mark),
    /// What a press would mark the session up to, when the reply holds every
    /// new card.
    mark_to: Option(Mark),
    cards: List(Card),
    left: List(Left),
    completeness: Completeness,
    /// Each way the row was damaged, once, in the order they were found.
    damage: List(Damage),
    /// Why the reader has no valid mark, when the daemon says so. Any word but
    /// "rewind", and a member that is not text, is read as no reason: the page
    /// then says only that the reader has not caught up.
    reset: Option(Reset),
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
    seq: Option(Int),
    at: Option(Int),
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

/// The most characters of a card id.
const card_id_most = 64

/// The most characters of a session id.
const session_id_most = 128

/// An id that may be an element key: one to `most` letters, digits, `.`, `:` or
/// `-`, and nothing else. A name, a path or a piece of text is not one.
///
/// ## Examples
///
/// ```gleam
/// assert insights_feed.checked_id("h:failed", 64) == Ok("h:failed")
/// assert insights_feed.checked_id("a b", 64) == Error(Nil)
/// ```
pub fn checked_id(words: String, most: Int) -> Result(String, Nil) {
  let points =
    list.map(string.to_utf_codepoints(words), string.utf_codepoint_to_int)

  // An id is not empty, not too long and made only of safe characters.
  case points != [] && list.drop(points, most) == [] && list.all(points, safe) {
    True -> Ok(words)
    False -> Error(Nil)
  }
}

/// Whether a code point may be in an id.
fn safe(point: Int) -> Bool {
  { point >= 48 && point <= 57 }
  || { point >= 65 && point <= 90 }
  || { point >= 97 && point <= 122 }
  || point == 46
  || point == 58
  || point == 45
}

/// The heads of a reply `{"heads": [...]}`, or nothing for a reply that is not
/// one. A head with no safe session id is skipped and counted. A head with no
/// status, or one of the wrong type, is kept as `NotRead`.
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
/// one. A row with no safe session id is skipped and counted. A row with no
/// status, or one of the wrong type, is kept as `NotRead` and has no cards.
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
  use session <- result.try(id_member(fields, "session", session_id_most))
  use id <- result.try(id_member(fields, "id", card_id_most))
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
  use session <- result.map(id_member(fields, "session", session_id_most))

  // A count of newer records that is missing or damaged is read as a lower
  // bound, so it can never say "Covers everything".
  let newer = case text(fields, "newer"), whole(fields, "newer_records") {
    Ok("exact"), Ok(_) -> Exact
    Ok(_), _ | Error(Nil), _ -> AtLeast
  }

  Head(
    session:,
    status: status_in(fields),
    covers_to: stamp(fields, "covers_to"),
    newer_records: count(fields, "newer_records"),
    newer:,
    records_at: count(fields, "records_at"),
    written_at: count(fields, "written_at"),
    mark: marking(fields, "mark", BadMark).0,
    new_cards: option.from_result(whole(fields, "new_cards")),
    newest_card_at: option.from_result(whole(fields, "newest_card_at")),
    open_rows: option.from_result(whole(fields, "open_rows")),
    may_wait: case text(fields, "may_wait") {
      Ok("yes") -> WaitYes
      Ok("no") -> WaitNo
      Ok(_) | Error(Nil) -> WaitUnknown
    },
    gaps: option.from_result(whole(fields, "gaps")),
  )
}

/// The status of a head or a row. A status that is missing or is not a string
/// is `NotRead`, the same as one this page does not know, so the item is kept
/// and its session is never shown as read.
fn status_in(fields: List(#(String, JsonValue))) -> Status {
  case text(fields, "status") {
    Ok(word) -> status_of(word)
    Error(Nil) -> NotRead
  }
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

/// One row, with the cards of a row whose status is unknown left out. Every way
/// the row is damaged is named, so the page decides what it may do in one place.
fn row(fields: List(#(String, JsonValue))) -> Result(Row, Nil) {
  use session <- result.map(id_member(fields, "session", session_id_most))
  let status = status_in(fields)

  // Each part of the row is read on its own and brings its own damage.
  let #(cards, card_damage) = card_list(fields)
  let #(left, entry_damage) = left_list(fields)
  let #(view, view_damage) = view_of(fields)

  // The marks are read the same way.
  let #(mark, mark_damage) = marking(fields, "mark", BadMark)
  let #(mark_to, to_damage) = marking(fields, "mark_to", BadMarkTo)

  // The row is damaged by anything any of its parts says.
  let damage =
    list.flatten([
      card_damage,
      entry_damage,
      view_damage,
      mark_damage,
      to_damage,
    ])

  Row(
    session:,
    status:,
    view:,
    covers_to: stamp(fields, "covers_to"),
    mark:,
    mark_to:,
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
    completeness: case damage {
      [] -> Complete
      [_, ..] -> Incomplete
    },
    damage:,
    reset: case text(fields, "mark_reset") {
      Ok("rewind") -> Some(Rewound)
      Ok(_) | Error(Nil) -> None
    },
  )
}

/// The cards of a row. A list that is missing or is not a list is one damage, a
/// card that cannot be read is another, and a second card with one id is a
/// third and is dropped.
fn card_list(
  fields: List(#(String, JsonValue)),
) -> #(List(Card), List(Damage)) {
  // A list that is missing is one damage, and the cards of one that is there are
  // read one by one.
  case array(fields, "cards") {
    Error(Nil) -> #([], [NoCardList])
    Ok(raw) -> {
      let #(read, lost) = keep(raw, card_of)
      let kept = first_of_each(read)

      #(
        kept,
        list.flatten([
          case lost {
            0 -> []
            _ -> [LostCard]
          },
          case list.length(read) - list.length(kept) {
            0 -> []
            _ -> [RepeatedCard]
          },
        ]),
      )
    }
  }
}

/// The cards with the second and later card of any id dropped.
fn first_of_each(cards: List(Card)) -> List(Card) {
  list.fold(cards, [], fn(kept, one) {
    case list.any(kept, fn(other: Card) { other.id == one.id }) {
      True -> kept
      False -> list.append(kept, [one])
    }
  })
}

/// The left-out entries of a row, read the same way and for the same reason.
fn left_list(
  fields: List(#(String, JsonValue)),
) -> #(List(Left), List(Damage)) {
  // A list that is missing is one damage, and the entries of one that is there
  // are read one by one.
  case array(fields, "left") {
    Error(Nil) -> #([], [NoEntryList])
    Ok(raw) -> {
      let #(read, lost) = keep(raw, left)

      #(read, case lost {
        0 -> []
        _ -> [LostEntry]
      })
    }
  }
}

/// The view of a row. A view that is missing or empty is damage.
fn view_of(fields: List(#(String, JsonValue))) -> #(String, List(Damage)) {
  case text(fields, "view") {
    Ok("") | Error(Nil) -> #("", [NoView])
    Ok(view) -> #(view, [])
  }
}

/// One card. The words, the quote and the author are session text.
fn card_of(fields: List(#(String, JsonValue))) -> Result(Card, Nil) {
  use id <- result.try(id_member(fields, "id", card_id_most))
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

/// The kind a word names. An unknown word is a note. "settled" is a kind of
/// its own (protocol-change/135, addendum of 2026-12-01): a line whose facts
/// have all closed, which is no open problem.
fn kind_of(word: String) -> Kind {
  case word {
    "status" -> Known(card.Status)
    "decision" -> Known(card.Decision)
    "result" -> Known(card.Outcome)
    "change" -> Known(card.Change)
    "milestone" -> Known(card.Milestone)
    "blocker" -> Known(card.Blocker)
    "caveat" -> Known(card.Caveat)
    "settled" -> Known(card.Settled)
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

/// Draft 3 of the three shapes 135 does not fix yet: the texts of a card that
/// were cut. `quote_text` is a quote, and every other name, known or not, is
/// some other text. A list that is missing or not a list says nothing was cut.
fn clipped(fields: List(#(String, JsonValue))) -> List(Cut) {
  // A list that is missing or not a list names nothing.
  let words = case array(fields, "clipped") {
    Ok(raw) -> list.filter_map(raw, fn(value) { string(value) })
    Error(Nil) -> []
  }

  list.flatten([
    case list.contains(words, "quote_text") {
      True -> [QuoteCut]
      False -> []
    },
    case list.any(words, fn(word) { word != "quote_text" }) {
      True -> [TextCut]
      False -> []
    },
  ])
}

/// Draft 1 of the three shapes 135 does not fix yet: who wrote a quote. A card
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
          principal: principal(inner),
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

/// What tells two people apart. It can be any text but the empty one, and it is
/// never drawn and never part of a key.
fn principal(fields: List(#(String, JsonValue))) -> Option(String) {
  case text(fields, "principal") {
    Ok("") | Error(Nil) -> None
    Ok(found) -> Some(found)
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

/// Draft 2 of the three shapes 135 does not fix yet: cards left out of a group.
/// An entry that says more open problems than cards is damaged, and so is one
/// whose `by` is present and cannot be read.
fn left(fields: List(#(String, JsonValue))) -> Result(Left, Nil) {
  use group <- result.try(text(fields, "group"))
  use cards <- result.try(whole(fields, "cards"))
  use open <- result.try(whole(fields, "open"))
  use by <- result.try(author_of(fields))

  // An entry cannot leave out more open problems than it left out cards.
  case open > cards {
    True -> Error(Nil)
    False -> Ok(Left(group: group_of(group), by:, cards:, open:))
  }
}

/// One cited record. A record's `seq` and `at` may be missing, and one whose
/// `clipped` is anything but "no" says it was cut short.
fn record(fields: List(#(String, JsonValue))) -> Result(Record, Nil) {
  use entry <- result.try(text(fields, "entry"))
  use by <- result.try(text(fields, "by"))
  use words <- result.map(text(fields, "text"))

  Record(
    entry:,
    seq: option.from_result(whole(fields, "seq")),
    at: option.from_result(whole(fields, "at")),
    by: role_of(by),
    name: option.map(
      option.from_result(text(fields, "name")),
      session_brief.untrusted,
    ),
    text: session_brief.untrusted(words),
    clipped: case text(fields, "clipped") {
      Ok("no") -> Whole
      Ok(_) | Error(Nil) -> Clipped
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

/// A mark, and the damage to name when it was present and could not be read. A
/// mark that is null or missing is no mark and no damage. A brief number is at
/// least 1.
fn marking(
  fields: List(#(String, JsonValue)),
  name: String,
  damaged: Damage,
) -> #(Option(Mark), List(Damage)) {
  case list.key_find(fields, name) {
    Error(Nil) | Ok(json.Null) -> #(None, [])
    Ok(value) ->
      case read_mark(value) {
        Ok(mark) -> #(Some(mark), [])
        Error(Nil) -> #(None, [damaged])
      }
  }
}

/// A mark object.
fn read_mark(value: JsonValue) -> Result(Mark, Nil) {
  use inner <- result.try(object(value))
  use seq <- result.try(whole(inner, "seq"))
  use brief <- result.try(whole(inner, "brief"))
  use at <- result.try(whole(inner, "at"))

  // A mark names a brief, and brief numbers start at 1, so a mark with brief 0
  // is damaged and is no mark.
  case brief >= 1 {
    True -> Ok(Mark(seq:, brief:, at:))
    False -> Error(Nil)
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

/// A string member that is a safe id.
fn id_member(
  fields: List(#(String, JsonValue)),
  name: String,
  most: Int,
) -> Result(String, Nil) {
  text(fields, name) |> result.try(checked_id(_, most))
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

/// A count that is zero when it is missing or damaged. It is used only for the
/// head's figures that no rule reads as a count of cards.
fn count(fields: List(#(String, JsonValue)), name: String) -> Int {
  option.unwrap(option.from_result(whole(fields, name)), 0)
}
