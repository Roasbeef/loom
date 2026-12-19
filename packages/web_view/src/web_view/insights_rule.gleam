//// Which sessions the Insights page draws as cards, in what order, and what
//// each card and the page's own lines say (docs/design-notes/session-insights.md,
//// sections 4.7 and 9.1, and protocol-change/135, section 7), as version 6 of the
//// shared rules defines them.
////
//// The page reads three things: a head for each session, rows of cards for the
//// sessions it has loaded, and what it already knows about each session's needs.
//// This module turns them into one `Plan`. It performs no I/O and draws
//// nothing, so every rule is a function of plain values.
////
//// ## Flow
////
//// `plan` → `facts_of` → `classified` → `title_of`, and a plan's sessions →
//// `layout`, `strip`, `confirmation`
////
//// 1. `facts_of` is the one place that works out a session's status, mark,
////    count of new cards, whether it has cards and whether its head and row can
////    be trusted. Every other rule reads those facts and never the head's or the
////    row's own versions.
//// 2. `classified` gives each session a card or a reason. A session has its own
////    card when it needs the reader, is stopped, may be waiting, has new cards,
////    or has cards and no mark. Every other session is in the row of others,
////    with the reason it has no card. Cards are ordered by class, then by the
////    newest card, then by session id, so the order is total.
//// 3. `layout` groups one row's cards in the contract's order and sets aside the
////    cards from before the reader's mark, except open problems and gaps.
//// 4. `strip` lists Open now, and `confirmation` lists whom "Mark all caught
////    up" marks and whom it skips.
////
//// ## What this module decides
////
//// Words that `session_view/insight/card` already gives (group titles, kind
//// words, the word of a count or a gap) are not repeated here. A new count is
//// drawn only for a session that has a mark: with no mark the page says "Not
//// marked by you yet" and never 0, and a count that was missing or damaged says "New
//// count not known". A session that insights do not cover is never "Nothing
//// new".
////
//// Three small steps are named here because each is a rule of its own:
//// `known_count` turns a count of zero into "not known" while a new card may be
//// missing, `row_cards` says whether a row that kept no cards but left some out
//// has cards, and `people_key` is the key of a group of people from its place
//// among them.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/string
import session_view/insight/card
import session_view/insight/open_now
import session_view/insight/when
import web_view/insights_feed.{
  type Author, type Card, type Cut, type Head, type Mark, type Row, type Status,
}
import web_view/session_brief.{type Untrusted}

/// A session the page lists, as the page already knows it.
pub type Known {
  Known(session: String, name: Untrusted, workspace: Untrusted)
}

/// What a session is doing, from the page's activity read.
pub type Run {
  Running
  Idle
  Stopped
  Saved
}

/// Whether the page could read what needs the reader in a session.
pub type NeedsCheck {
  Checked
  NotChecked
}

/// An open ask, as the page already reads it. Its options are drawn as text
/// and are never controls.
pub type Ask {
  Ask(
    id: String,
    at: Int,
    head: Untrusted,
    options: List(Untrusted),
    recommended: Option(Untrusted),
  )
}

/// What needs the reader in one session, from Loom's own records.
pub type Needs {
  Needs(
    session: String,
    run: Run,
    /// When the session took its state, when Loom knows it. It is drawn only for
    /// an idle session.
    run_at: Option(Int),
    check: NeedsCheck,
    asks: List(Ask),
    approvals: Int,
    stuck: Int,
  )
}

/// Everything the page has when it draws: the sessions, what they need, the
/// heads, the rows loaded so far, and the sessions whose cards could not be
/// read.
pub type Context {
  Context(
    sessions: List(Known),
    needs: List(Needs),
    heads: List(Head),
    rows: List(Row),
    failed: List(String),
  )
}

/// How many cards are new in a session.
pub type NewCount {
  /// The session has no mark, so there is no count, and zero would say that the
  /// reader is caught up.
  Unmarked

  /// The session has a mark and its head's count is missing, damaged or not to be
  /// trusted.
  Uncounted

  /// The larger of the head's count and the new cards of the row.
  NewCards(count: Int)
}

/// Whether a session has cards. A session that is off or not read has none.
pub type Presence {
  HasCards
  NoCards
}

/// Whether a session's head and row can be believed whole.
pub type Trust {
  Trusted

  /// A card or an entry was lost, a list, the view or a mark was damaged, or the
  /// session has two heads or two rows.
  Doubted
}

/// Whether the page holds one head for a session or more than one. Replies are
/// joined into one context, so a head repeated in a later reply is seen here.
pub type Heads {
  OneHead
  RepeatedHead
}

/// Whether a row that left cards out of its reply may have left out a new one:
/// it has a mark, left some cards out and has no `mark_to`, which the daemon
/// sends only when no new card was left out.
pub type Unsent {
  MaybeUnsent
  NoneUnsent
}

/// What the page works out once about a session. The mark, the count, the status
/// and whether it has cards are decided here and nowhere else.
pub type Facts {
  Facts(
    /// The first head the session has, which is the one used for the order and
    /// for every figure except the count, which a repeated head does not give.
    head: Option(Head),
    /// The first row the session has, which is the one used.
    row: Option(Row),
    /// The head's status, the row's when there is no head, and, when they
    /// disagree, the first that the reasons list gives.
    status: Status,
    /// The row's mark when there is a row, and the head's when there is not.
    mark: Option(Mark),
    count: NewCount,
    cards: Presence,
    /// Whether a head, a row or a mark of the session cannot be believed whole.
    trust: Trust,
    /// Whether the session has a repeated head. This is about its place on the
    /// page and its cards, and is kept apart from `trust`.
    heads: Heads,
    unsent: Unsent,
  )
}

/// Why a session has no card of its own, or a note on one that has.
pub type Reason {
  NothingNew
  InsightsOff
  NotReadYet
  NeedsNotChecked

  /// Insights are on, but not showing cards.
  Unavailable(Status)

  /// An incomplete row, a repeated head or a repeated row.
  SomeUnread

  /// The page was told that the read of the cards failed.
  CardsFailed

  /// The cards have not been read.
  NotLoaded

  /// The session has no mark.
  NoMarkYet

  /// The session has no valid mark because it was rewound after the mark was
  /// made (`mark_reset: "rewind"`).
  RewoundSince

  /// The session has a mark and no known count.
  CountUnknown

  /// Nothing is new, and this many open problems are left.
  OpenProblems(count: Int)

  /// Nothing is new, and some records were not summarized.
  UnreadRecords

  /// Another count was missing or damaged.
  CountsUnread

  /// The session has its own card, no row and no cards, so there is nothing for
  /// "Mark all caught up" to mark.
  NothingToMark
}

/// What a card's row holds.
pub type Reading {
  /// The row of cards the daemon sent.
  Cards(row: Row)

  /// The row has not arrived yet.
  Loading

  /// The read of the row failed.
  ReadFailed

  /// Insights hold nothing to draw. The card is drawn for what needs the
  /// reader, with this reason.
  NoInsights(reason: Reason)
}

/// Which kind of session a card is, in drawing order.
pub type Class {
  NeedsReader
  StoppedRun
  MayWait
  HasNew
  Rest
}

/// A session with its own card.
pub type Session {
  Session(
    known: Known,
    head: Option(Head),
    needs: Needs,
    reading: Reading,
    class: Class,
    facts: Facts,
    /// Why no card of the session could be marked, in words, when it could not.
    reason: Reason,
    /// What the card says about its status and its cards, in order.
    notes: List(Reason),
  )
}

/// A session in the one row of others.
pub type Other {
  Other(
    known: Known,
    head: Option(Head),
    needs: Needs,
    reason: Reason,
    facts: Facts,
  )
}

/// What the page's title says.
pub type Title {
  /// No session has a mark.
  NotCaughtUp

  /// Every mark has this time, and every session that has cards has a mark.
  NewSince(count: Int, at: Int)

  /// The marks differ, or a session that has cards has none.
  NewSinceLast(count: Int)
}

/// The whole page.
pub type Plan {
  Plan(
    cards: List(Session),
    others: List(Other),
    title: Title,
    /// How many sessions that have cards have no mark, so their cards are not
    /// counted.
    not_counted: Int,
    /// How many sessions have a mark and no known count of new cards.
    count_unknown: Int,
    /// How many card sessions have not had their row read yet.
    unloaded: Int,
  )
}

/// The words of a stopped session. They name no cause and no time.
pub const stopped_words = "The last run failed"

/// Six days, in milliseconds. A time this recent is a weekday and a clock time.
const recent_ms = 518_400_000

/// The most graphemes in a session id the page lists.
const session_id_most = 128

/// Plans the page.
///
/// ## Examples
///
/// ```gleam
/// // rule.plan(Context(sessions: [], needs: [], heads: [], rows: [], failed: []))
/// ```
pub fn plan(context: Context) -> Plan {
  let all = list.map(unique(context.sessions), classified(context, _))
  let cards =
    list.sort(
      list.filter_map(all, fn(entry) {
        case entry {
          Ok(session) -> Ok(session)
          Error(_) -> Error(Nil)
        }
      }),
      by_order,
    )
  let others =
    list.sort(
      list.filter_map(all, fn(entry) {
        case entry {
          Ok(_) -> Error(Nil)
          Error(other) -> Ok(other)
        }
      }),
      fn(a, b) { string.compare(a.known.session, b.known.session) },
    )
  let facts =
    list.map(all, fn(entry) {
      case entry {
        Ok(session) -> session.facts
        Error(other) -> other.facts
      }
    })

  Plan(
    cards:,
    others:,
    title: title_of(facts),
    not_counted: list.count(facts, fn(one) {
      one.cards == HasCards && option.is_none(one.mark)
    }),
    count_unknown: list.count(facts, fn(one) {
      option.is_some(one.mark) && one.count == Uncounted
    }),
    unloaded: list.count(cards, fn(session) { session.reading == Loading }),
  )
}

/// The first of each session id, in the order given. A session whose id is not
/// a safe id is left out, so an id is always fit to be a key.
fn unique(sessions: List(Known)) -> List(Known) {
  list.fold(sessions, [], fn(kept, known) {
    let fit = insights_feed.checked_id(known.session, session_id_most)

    // A session is kept once, and only when its id is a safe one.
    case
      fit,
      list.any(kept, fn(other: Known) { other.session == known.session })
    {
      Ok(_), False -> list.append(kept, [known])
      Ok(_), True | Error(Nil), _ -> kept
    }
  })
}

// --- facts ------------------------------------------------------------------

/// What the page works out about one session, once.
fn facts_of(context: Context, session: String) -> Facts {
  let heads = list.filter(context.heads, fn(head) { head.session == session })
  let rows = list.filter(context.rows, fn(row) { row.session == session })
  let head = option.from_result(list.first(heads))
  let row = option.from_result(list.first(rows))
  let mark = mark_of(head, row)
  let status = status_of(head, row)

  // Two heads are a repeated head, whichever replies they came from, because
  // the replies are joined into one context before this runs.
  let repeated = case heads {
    [_, _, ..] -> RepeatedHead
    [_] | [] -> OneHead
  }

  let unsent = unsent_of(row)

  Facts(
    head:,
    row:,
    status:,
    mark:,
    count: count_of(status, mark, head, row, repeated, unsent),
    cards: cards_of(status, head, row, repeated),
    trust: trust_of(repeated, rows, row),
    heads: repeated,
    unsent:,
  )
}

/// Whether a session's head and row can be believed whole: not when it has two
/// heads or two rows, or when its row lost something.
fn trust_of(heads: Heads, rows: List(Row), row: Option(Row)) -> Trust {
  case heads, rows {
    RepeatedHead, _ | OneHead, [_, _, ..] -> Doubted
    OneHead, [_] | OneHead, [] ->
      case damaged(row) {
        True -> Doubted
        False -> Trusted
      }
  }
}

/// Whether a row may have left out a new card. It has a mark and left cards out,
/// and has no `mark_to`, which the daemon sends only when no new card was left
/// out. This is the one place that says so, and every rule that asks whether a
/// session has new cards asks it here.
fn unsent_of(row: Option(Row)) -> Unsent {
  case row {
    None -> NoneUnsent
    Some(row) ->
      case
        row.mark,
        row.mark_to,
        list.any(row.left, fn(left) { left.cards > 0 })
      {
        Some(_), None, True -> MaybeUnsent
        Some(_), None, False | Some(_), Some(_), _ | None, _, _ -> NoneUnsent
      }
  }
}

/// Whether a row is incomplete.
fn damaged(row: Option(Row)) -> Bool {
  case row {
    Some(insights_feed.Row(completeness: insights_feed.Incomplete, ..)) -> True
    Some(insights_feed.Row(completeness: insights_feed.Complete, ..)) | None ->
      False
  }
}

/// The status of a session. When the head and the row both say one and differ,
/// the first in the contract's list of reasons is used.
fn status_of(head: Option(Head), row: Option(Row)) -> Status {
  case head, row {
    None, None -> insights_feed.NotRead
    Some(head), None -> head.status
    None, Some(row) -> row.status
    Some(head), Some(row) ->
      case int.compare(priority(row.status), priority(head.status)) {
        order.Lt -> row.status
        order.Eq | order.Gt -> head.status
      }
  }
}

/// The place of a status in the list of reasons. A lower number is used first.
fn priority(status: Status) -> Int {
  case status {
    insights_feed.Off -> 0
    insights_feed.NotRead -> 1
    insights_feed.NoRoute -> 2
    insights_feed.Consent -> 3
    insights_feed.Budget -> 4
    insights_feed.Limit -> 5
    insights_feed.Failed -> 6
    insights_feed.TooLarge -> 7
    insights_feed.Working -> 8
    insights_feed.Current | insights_feed.Behind -> 9
  }
}

/// The mark of a session: the row's when there is a row, and the head's when
/// there is not. A row whose own mark was damaged has no mark of its own to
/// say, so the head's stands.
fn mark_of(head: Option(Head), row: Option(Row)) -> Option(Mark) {
  let from_head = option.then(head, fn(head) { head.mark })

  // The row's mark stands unless the row could not read it.
  case row {
    Some(row) ->
      case list.contains(row.damage, insights_feed.BadMark) {
        True -> from_head
        False -> row.mark
      }
    None -> from_head
  }
}

/// How many cards of a session are new. With no mark there is no count. With one,
/// it is the larger of the head's count and the new cards of the row, and a count
/// that is missing, damaged or from a repeated head is not known. A session that
/// is not read has no count, and a count of zero is not known when the row may
/// have left out a new card.
fn count_of(
  status: Status,
  mark: Option(Mark),
  head: Option(Head),
  row: Option(Row),
  heads: Heads,
  unsent: Unsent,
) -> NewCount {
  use <- bool.guard(status == insights_feed.NotRead, Unmarked)

  // Without a mark there is no count. With one, a repeated head or a missing head
  // gives no known count, and a single head gives its own count or the row's.
  case mark, head, heads {
    None, _, _ -> Unmarked
    Some(_), _, RepeatedHead | Some(_), None, OneHead -> Uncounted
    Some(_), Some(head), OneHead ->
      case head.new_cards {
        Some(count) -> known_count(int.max(count, new_in(row)), unsent)
        None -> Uncounted
      }
  }
}

/// A count that was worked out. Zero is not known while a new card may be missing
/// from the row.
fn known_count(count: Int, unsent: Unsent) -> NewCount {
  case count, unsent {
    0, MaybeUnsent -> Uncounted
    _, MaybeUnsent | _, NoneUnsent -> NewCards(count)
  }
}

/// How many cards of a row are new.
fn new_in(row: Option(Row)) -> Int {
  case row {
    Some(row) -> list.count(row.cards, fn(card) { card.age == card.New })
    None -> 0
  }
}

/// Whether a session has cards. With a row it has some when the row kept some or
/// left some out. With none, its head says. A session that is not read has none,
/// and neither has an off session with no row. A repeated head with no row has
/// cards whatever its status says, because the head that was dropped may have
/// said otherwise.
fn cards_of(
  status: Status,
  head: Option(Head),
  row: Option(Row),
  heads: Heads,
) -> Presence {
  case row, heads {
    None, RepeatedHead -> HasCards
    None, OneHead -> head_cards(status, head)
    Some(row), RepeatedHead | Some(row), OneHead -> row_cards(status, row)
  }
}

/// Whether a session with no row has cards, from its head.
fn head_cards(status: Status, head: Option(Head)) -> Presence {
  case head {
    None -> NoCards
    Some(head) ->
      case status {
        insights_feed.NotRead | insights_feed.Off -> NoCards
        insights_feed.Current
        | insights_feed.Behind
        | insights_feed.Working
        | insights_feed.NoRoute
        | insights_feed.Consent
        | insights_feed.Budget
        | insights_feed.Limit
        | insights_feed.Failed
        | insights_feed.TooLarge -> head_has_cards(head)
      }
  }
}

/// Whether a row holds cards that were sent or left out. A row whose status is
/// not read has none to draw.
fn row_cards(status: Status, row: Row) -> Presence {
  case status == insights_feed.NotRead, row.cards, row.left {
    True, _, _ | False, [], [] -> NoCards
    False, [_, ..], _ | False, [], [_, ..] -> HasCards
  }
}

/// Whether a head says its session has cards: it has a newest card, a count
/// above zero or a card that may be waiting.
fn head_has_cards(head: Head) -> Presence {
  let counts = [head.new_cards, head.open_rows, head.gaps]

  // Any one of these signs is enough, and a count that is not known is not one.
  case
    option.is_some(head.newest_card_at)
    || list.any(counts, fn(count) { option.unwrap(count, 0) > 0 })
    || head.may_wait == insights_feed.WaitYes
  {
    True -> HasCards
    False -> NoCards
  }
}

/// How many open problems a session has: the larger of its head's known count
/// and the open problems among its row's cards plus those left out.
///
/// ## Examples
///
/// ```gleam
/// // rule.open_problems(facts) is 0 for a gap
/// ```
pub fn open_problems(facts: Facts) -> Int {
  let from_head =
    facts.head
    |> option.then(fn(head) { head.open_rows })
    |> option.unwrap(0)
  let from_row =
    facts.row
    |> option.map(fn(row) {
      list.count(row.cards, is_open_problem)
      + list.fold(row.left, 0, fn(sum, left) { sum + left.open })
    })
    |> option.unwrap(0)

  int.max(from_head, from_row)
}

/// How many stretches of records could not be read, by the head and the row's
/// gaps.
fn gaps_of(facts: Facts) -> Int {
  let from_head =
    facts.head
    |> option.then(fn(head) { head.gaps })
    |> option.unwrap(0)
  let from_row =
    facts.row
    |> option.map(fn(row) { list.count(row.cards, is_gap) })
    |> option.unwrap(0)

  int.max(from_head, from_row)
}

// --- classes and reasons ------------------------------------------------------

/// A session with a card, or the other it is.
fn classified(context: Context, known: Known) -> Result(Session, Other) {
  let facts = facts_of(context, known.session)
  let needs = needs_of(context, known.session)
  let reason = reason_of(context, facts, needs)

  // A session with a class has its own card, and any other is one of the others.
  case class_of(facts, needs) {
    Some(class) ->
      Ok(Session(
        known:,
        head: facts.head,
        needs:,
        reading: reading_of(context, known.session, facts, reason),
        class:,
        facts:,
        reason:,
        notes: notes_of(context, known.session, facts),
      ))
    None -> Error(Other(known:, head: facts.head, needs:, reason:, facts:))
  }
}

/// What the page knows of a session's needs. A session the page has no row for
/// has not had its needs checked.
fn needs_of(context: Context, session: String) -> Needs {
  // With no row for the session, nothing is known about what it needs.
  case list.find(context.needs, fn(needs) { needs.session == session }) {
    Ok(needs) -> needs
    Error(Nil) ->
      Needs(
        session:,
        run: Idle,
        run_at: None,
        check: NotChecked,
        asks: [],
        approvals: 0,
        stuck: 0,
      )
  }
}

/// The class of a session that has a card, or nothing for a session that does
/// not. A session that is not read has a card only when it needs the reader or is
/// stopped.
fn class_of(facts: Facts, needs: Needs) -> Option(Class) {
  case needs_reader(needs), needs.run {
    True, _ -> Some(NeedsReader)
    False, Stopped -> Some(StoppedRun)
    False, Running | False, Idle | False, Saved ->
      case facts.status {
        // Nothing of a session that is not read is drawn, unless its head was
        // repeated, because the head that was dropped may have said otherwise.
        insights_feed.NotRead ->
          case facts.heads {
            RepeatedHead -> insight_class(facts)
            OneHead -> None
          }
        insights_feed.Current
        | insights_feed.Behind
        | insights_feed.Working
        | insights_feed.Off
        | insights_feed.NoRoute
        | insights_feed.Consent
        | insights_feed.Budget
        | insights_feed.Limit
        | insights_feed.Failed
        | insights_feed.TooLarge -> insight_class(facts)
      }
  }
}

/// The class a session's insights give it, when they give one: it may be waiting,
/// it has new cards, or it has cards and no mark. A repeated head always gives
/// its session a card, so it is at least the last class.
fn insight_class(facts: Facts) -> Option(Class) {
  case waits(facts), has_new(facts), facts.cards, facts.mark, facts.heads {
    True, _, _, _, _ -> Some(MayWait)
    False, True, _, _, _ -> Some(HasNew)
    False, False, HasCards, None, _
    | False, False, HasCards, Some(_), RepeatedHead
    -> Some(Rest)
    False, False, HasCards, Some(_), OneHead | False, False, NoCards, _, _ ->
      None
  }
}

/// Whether a session may be waiting on the reader: its head says so, or a card
/// of its row is one that does.
fn waits(facts: Facts) -> Bool {
  let head_says =
    option.map(facts.head, fn(head) { head.may_wait == insights_feed.WaitYes })
  let row_says =
    option.map(facts.row, fn(row) { list.any(row.cards, is_waiting) })

  option.unwrap(head_says, False) || option.unwrap(row_says, False)
}

/// Whether a session has new cards: its count is above zero, or its row holds a
/// new card or may have left one out. A count that is not known still gives the
/// session its place in the order from the first head's own count.
fn has_new(facts: Facts) -> Bool {
  case facts.count {
    NewCards(count) if count > 0 -> True
    NewCards(_) | Unmarked -> False
    Uncounted ->
      new_in(facts.row) > 0
      || facts.unsent == MaybeUnsent
      || option.unwrap(option.then(facts.head, fn(head) { head.new_cards }), 0)
      > 0
  }
}

/// Whether a session has an open ask, an approval or a stuck strand.
fn needs_reader(needs: Needs) -> Bool {
  needs.asks != [] || needs.approvals > 0 || needs.stuck > 0
}

/// What a session's card holds.
fn reading_of(
  context: Context,
  session: String,
  facts: Facts,
  reason: Reason,
) -> Reading {
  case facts.status, facts.row, facts.cards {
    insights_feed.NotRead, _, _ -> NoInsights(NotReadYet)
    _, Some(row), _ -> Cards(row)
    _, None, NoCards -> NoInsights(reason)
    _, None, HasCards -> unloaded(context, session)
  }
}

/// What a card holds when no row has arrived: the cards are loading, or the read
/// of them failed.
fn unloaded(context: Context, session: String) -> Reading {
  // The page learns of a failed read from the list of sessions it names.
  case list.contains(context.failed, session) {
    True -> ReadFailed
    False -> Loading
  }
}

/// What a card says about its status and its cards, in the contract's order.
fn notes_of(context: Context, session: String, facts: Facts) -> List(Reason) {
  list.flatten([
    case facts.status {
      insights_feed.Current | insights_feed.Behind -> []
      insights_feed.Off -> [InsightsOff]
      insights_feed.NotRead -> [NotReadYet]
      insights_feed.Working
      | insights_feed.NoRoute
      | insights_feed.Consent
      | insights_feed.Budget
      | insights_feed.Limit
      | insights_feed.Failed
      | insights_feed.TooLarge -> [Unavailable(facts.status)]
    },
    case facts.trust {
      Doubted -> [SomeUnread]
      Trusted -> []
    },
    case facts.cards, facts.row {
      HasCards, None ->
        case list.contains(context.failed, session) {
          True -> [CardsFailed]
          False -> [NotLoaded]
        }
      HasCards, Some(_) | NoCards, _ -> []
    },
    rewound_note(facts),
  ])
}

/// The note of a card whose reader has no mark because the session was
/// rewound, so the card says why it is not counted. A session with a valid mark
/// has no such note, whatever its row says.
fn rewound_note(facts: Facts) -> List(Reason) {
  case facts.count, facts.row {
    Unmarked, Some(insights_feed.Row(reset: Some(insights_feed.Rewound), ..)) -> [
      RewoundSince,
    ]
    Unmarked, Some(_) | Unmarked, None | Uncounted, _ | NewCards(_), _ -> []
  }
}

/// Why a session has no card, or why its cards cannot be marked. The first that
/// is true is used.
fn reason_of(context: Context, facts: Facts, needs: Needs) -> Reason {
  case facts.status {
    insights_feed.Off -> InsightsOff
    insights_feed.NotRead -> NotReadYet
    insights_feed.Working
    | insights_feed.NoRoute
    | insights_feed.Consent
    | insights_feed.Budget
    | insights_feed.Limit
    | insights_feed.Failed
    | insights_feed.TooLarge -> Unavailable(facts.status)
    insights_feed.Current | insights_feed.Behind ->
      quiet_reason(context, facts, needs)
  }
}

/// The reason for a session whose status gives none: damage, a failed read,
/// unchecked needs, then the marks and counts.
fn quiet_reason(context: Context, facts: Facts, needs: Needs) -> Reason {
  let failed =
    option.is_none(facts.row) && list.contains(context.failed, needs.session)

  // Damage comes first, then a read that failed, then needs that were not checked.
  case facts.trust, failed, needs.check {
    Doubted, _, _ -> SomeUnread
    Trusted, True, _ -> CardsFailed
    Trusted, False, NotChecked -> NeedsNotChecked
    Trusted, False, Checked -> counted_reason(facts)
  }
}

/// The reason from a session's mark and counts.
fn counted_reason(facts: Facts) -> Reason {
  case facts.count {
    Unmarked -> unmarked_reason(facts)
    Uncounted -> CountUnknown
    NewCards(_) -> open_reason(facts)
  }
}

/// The reason for a session with no mark. A row that says a rewind reset the
/// reader's mark gives that reason, and any other session has not been marked.
fn unmarked_reason(facts: Facts) -> Reason {
  case facts.row {
    Some(insights_feed.Row(reset: Some(insights_feed.Rewound), ..)) ->
      RewoundSince
    Some(_) | None -> NoMarkYet
  }
}

/// The reason when the session has a mark and a count: its open problems, then
/// its gaps, then any other count that is not known.
fn open_reason(facts: Facts) -> Reason {
  let open = open_problems(facts)

  // Open problems come first, then gaps, then counts that were not known.
  case open > 0, gaps_of(facts) > 0, counts_known(facts) {
    True, _, _ -> OpenProblems(open)
    False, True, _ -> UnreadRecords
    False, False, False -> CountsUnread
    False, False, True -> NothingNew
  }
}

/// Whether every count of a head is known: its open rows, its gaps and whether a
/// card may be waiting. A session with no head knows none of them.
fn counts_known(facts: Facts) -> Bool {
  case facts.head {
    Some(insights_feed.Head(
      open_rows: Some(_),
      gaps: Some(_),
      may_wait: insights_feed.WaitYes,
      ..,
    ))
    | Some(insights_feed.Head(
        open_rows: Some(_),
        gaps: Some(_),
        may_wait: insights_feed.WaitNo,
        ..,
      )) -> True
    Some(_) | None -> False
  }
}

/// The order of two cards: class, then the newer card first with none last, then
/// the session id.
fn by_order(a: Session, b: Session) -> Order {
  order.break_tie(
    int.compare(rank(a.class), rank(b.class)),
    order.break_tie(
      newest_first(newest(a), newest(b)),
      string.compare(a.known.session, b.known.session),
    ),
  )
}

/// The place of a class in the order.
fn rank(class: Class) -> Int {
  case class {
    NeedsReader -> 0
    StoppedRun -> 1
    MayWait -> 2
    HasNew -> 3
    Rest -> 4
  }
}

/// The time of the newest card of a session.
fn newest(session: Session) -> Option(Int) {
  case session.head {
    Some(head) -> head.newest_card_at
    None -> None
  }
}

/// A later time sorts first, and no time sorts last.
fn newest_first(a: Option(Int), b: Option(Int)) -> Order {
  case a, b {
    Some(x), Some(y) -> int.compare(y, x)
    Some(_), None -> order.Lt
    None, Some(_) -> order.Gt
    None, None -> order.Eq
  }
}

/// The page's title from the facts of its sessions. Only a session with a mark
/// and a known count adds to the number.
fn title_of(facts: List(Facts)) -> Title {
  let marks =
    list.filter_map(facts, fn(one) { option.to_result(one.mark, Nil) })
  let count =
    list.fold(facts, 0, fn(sum, one) {
      case one.count {
        NewCards(count) -> sum + count
        Unmarked | Uncounted -> sum
      }
    })
  let times = list.unique(list.map(marks, fn(mark) { mark.at }))
  let unmarked =
    list.any(facts, fn(one) {
      one.cards == HasCards && option.is_none(one.mark)
    })

  // One shared mark time names it, and anything else is the general title.
  case times, unmarked {
    [], _ -> NotCaughtUp
    [at], False -> NewSince(count, at)
    _, _ -> NewSinceLast(count)
  }
}

// --- words ------------------------------------------------------------------

/// The page's title, in words. Its time says the weekday only, as a time that
/// is recent does.
///
/// ## Examples
///
/// ```gleam
/// assert rule.title_words(rule.NotCaughtUp) == "Not marked by you yet"
/// ```
pub fn title_words(title: Title) -> String {
  title_words_at(title, 0)
}

/// The page's title, in words, as read at `clock`. A mark from more than six days
/// before it also says its date.
///
/// ## Examples
///
/// ```gleam
/// assert rule.title_words_at(rule.NewSince(5, 900), 900) == "5 new since Thu 00:00 UTC"
/// ```
pub fn title_words_at(title: Title, clock: Int) -> String {
  case title {
    NotCaughtUp -> "Not marked by you yet"
    NewSince(count:, at:) ->
      int.to_string(count) <> " new since " <> clock_words(clock, at)
    NewSinceLast(count:) ->
      int.to_string(count) <> " new since you last caught up"
  }
}

/// A time as the page says it at `clock`: the weekday and the time of day in UTC
/// when it is within the last six days, and the date and the time of day in UTC
/// when it is older. A time is a fact of the records, and the page states the
/// zone it uses.
///
/// ## Examples
///
/// ```gleam
/// assert rule.clock_words(0, 0) == "Thu 00:00 UTC"
/// ```
pub fn clock_words(clock: Int, at: Int) -> String {
  case clock - at <= recent_ms {
    True -> utc_words(at)
    False -> when.words(at) <> " UTC"
  }
}

/// A time as a weekday and the time of day in UTC, such as `Mon 18:00 UTC`.
///
/// ## Examples
///
/// ```gleam
/// assert rule.utc_words(0) == "Thu 00:00 UTC"
/// ```
pub fn utc_words(ms: Int) -> String {
  let seconds = int.max(0, ms) / 1000
  let days = seconds / 86_400
  let in_day = seconds % 86_400

  // The epoch was a Thursday, and Sunday is day zero of the week.
  let weekday = case { days + 4 } % 7 {
    0 -> "Sun"
    1 -> "Mon"
    2 -> "Tue"
    3 -> "Wed"
    4 -> "Thu"
    5 -> "Fri"
    _ -> "Sat"
  }

  weekday
  <> " "
  <> two(in_day / 3600)
  <> ":"
  <> two({ in_day % 3600 } / 60)
  <> " UTC"
}

/// A number of at least two digits.
fn two(number: Int) -> String {
  string.pad_start(int.to_string(number), 2, "0")
}

/// What a session's records cover, or nothing when it has no covered point.
///
/// ## Examples
///
/// ```gleam
/// // rule.covers_words(head) == Some("Covers up to Mon 18:00 UTC")
/// ```
pub fn covers_words(head: Head) -> Option(String) {
  covers_words_at(head, 0)
}

/// What a session's records cover, as read at `clock`.
///
/// ## Examples
///
/// ```gleam
/// // rule.covers_words_at(head, clock) == Some("Covers up to Nov 17 14:20 UTC")
/// ```
pub fn covers_words_at(head: Head, clock: Int) -> Option(String) {
  option.map(head.covers_to, fn(stamp) {
    "Covers up to " <> clock_words(clock, stamp.at)
  })
}

/// How many records are newer than the cards cover. An exact count is "not
/// covered" and a lower bound is "at least". The value that was sent is
/// followed, because 135 and the note may disagree about which belongs to a
/// stopped status. Zero with an exact count says "Covers everything" only for a
/// current or behind head that has a covered point, and zero with a lower bound
/// says nothing.
///
/// ## Examples
///
/// ```gleam
/// // 14 records, exact: Some("14 newer records not covered")
/// ```
pub fn newer_words(head: Head) -> Option(String) {
  // One record is singular, and any other count is plural.
  let records = case head.newer_records {
    1 -> "1 newer record"
    count -> int.to_string(count) <> " newer records"
  }

  // The kind of count decides the words, and zero is a case of its own.
  case head.newer, head.newer_records {
    insights_feed.Exact, 0 -> covers_everything(head)
    insights_feed.Exact, _ -> Some(records <> " not covered")
    insights_feed.AtLeast, 0 -> None
    insights_feed.AtLeast, _ -> Some("at least " <> records)
  }
}

/// "Covers everything", for a head whose status and covered point allow it.
fn covers_everything(head: Head) -> Option(String) {
  case head.covers_to, head.status {
    Some(_), insights_feed.Current | Some(_), insights_feed.Behind ->
      Some("Covers everything")
    Some(_), insights_feed.Working
    | Some(_), insights_feed.Off
    | Some(_), insights_feed.NoRoute
    | Some(_), insights_feed.Consent
    | Some(_), insights_feed.Budget
    | Some(_), insights_feed.Limit
    | Some(_), insights_feed.Failed
    | Some(_), insights_feed.TooLarge
    | Some(_), insights_feed.NotRead
    | None, _
    -> None
  }
}

/// A session's count of new cards, in words.
///
/// ## Examples
///
/// ```gleam
/// assert rule.count_words(facts) == "8 new"
/// ```
pub fn count_words(facts: Facts) -> String {
  count_text(facts.count)
}

/// A count of new cards, in words.
fn count_text(count: NewCount) -> String {
  case count {
    Unmarked -> "Not marked by you yet"
    Uncounted -> "New count not known"
    NewCards(count) -> int.to_string(count) <> " new"
  }
}

/// What a session the reader never marked says in place of a count: that it is
/// not marked, and, for a session whose cards were read whole and hold no point
/// a mark could reach, that it can be marked caught up once its first brief is
/// written. A mark goes up to the point the brief covers (protocol-change/135,
/// section 8), so before a brief there is nothing to press. A session whose
/// cards did not load, or could not be believed, says only that it is not
/// marked: its reason says why, and it may have a brief.
///
/// ## Examples
///
/// ```gleam
/// // a session with no mark and no brief yet:
/// // "Not marked by you yet. It can be marked caught up once its first brief
/// // is written."
/// ```
pub fn unmarked_words(session: Session) -> String {
  // Only a trusted row read whole with no point to mark to has no brief yet.
  case session.facts.trust, session.reading {
    Trusted, Cards(insights_feed.Row(mark_to: None, ..)) ->
      count_text(Unmarked)
      <> ". It can be marked caught up once its first brief is written."
    Trusted, Cards(_)
    | Trusted, NoInsights(_)
    | Trusted, Loading
    | Trusted, ReadFailed
    | Doubted, _
    -> count_text(Unmarked)
  }
}

/// The count of new cards of a head alone, or "Not marked by you yet" when the head has
/// no mark.
///
/// ## Examples
///
/// ```gleam
/// // a head with a mark and 8 new cards: "8 new"
/// ```
pub fn new_words(head: Head) -> String {
  count_text(count_of(
    head.status,
    head.mark,
    Some(head),
    None,
    OneHead,
    NoneUnsent,
  ))
}

/// A session's state.
///
/// ## Examples
///
/// ```gleam
/// assert rule.run_words(rule.Stopped) == "Stopped"
/// ```
pub fn run_words(run: Run) -> String {
  case run {
    Running -> "Running"
    Idle -> "Idle"
    Stopped -> "Stopped"
    Saved -> "Saved"
  }
}

/// A session's state for its head line. An idle session also says since when,
/// when that is known, as it does on the desktop. A failed run has no time.
///
/// ## Examples
///
/// ```gleam
/// // rule.state_words(clock, needs) == "Idle since Tue 12:20 UTC"
/// ```
pub fn state_words(clock: Int, needs: Needs) -> String {
  // Only an idle session's time is drawn.
  case needs.run, needs.run_at {
    Idle, Some(at) -> run_words(Idle) <> " since " <> clock_words(clock, at)
    Idle, None -> run_words(Idle)
    Running, _ | Stopped, _ | Saved, _ -> run_words(needs.run)
  }
}

/// The words for a session whose needs were not checked, and nothing for one
/// whose needs were.
///
/// ## Examples
///
/// ```gleam
/// // rule.needs_words(needs) == Some("Needs not checked")
/// ```
pub fn needs_words(needs: Needs) -> Option(String) {
  case needs.check {
    NotChecked -> Some("Needs not checked")
    Checked -> None
  }
}

/// A reason, in words.
///
/// ## Examples
///
/// ```gleam
/// assert rule.reason_words(rule.InsightsOff) == "Insights off"
/// ```
pub fn reason_words(reason: Reason) -> String {
  case reason {
    NothingNew -> "Nothing new"
    InsightsOff -> "Insights off"
    NotReadYet -> "Not read yet"
    NeedsNotChecked -> "Needs not checked"
    Unavailable(status) -> status_words(status)
    SomeUnread -> "Some cards could not be read"
    CardsFailed -> "The cards could not be read"
    NotLoaded -> "Its cards are not loaded"
    NoMarkYet -> "Not marked by you yet"
    RewoundSince -> "Not caught up yet: this session was rewound"
    CountUnknown -> "New count not known"
    OpenProblems(1) -> "No new cards, 1 open problem"
    OpenProblems(count) ->
      "No new cards, " <> int.to_string(count) <> " open problems"
    UnreadRecords -> "No new cards, some records were not summarized"
    CountsUnread -> "Some counts could not be read"
    NothingToMark -> "Nothing to mark yet"
  }
}

/// A status that is not showing cards, in plain words.
fn status_words(status: Status) -> String {
  case status {
    insights_feed.Working -> "Catching up"
    insights_feed.NoRoute -> "No summarize model is set"
    insights_feed.Consent -> "Needs approval again"
    insights_feed.Budget -> "Budget reached"
    insights_feed.Limit -> "Size limit reached"
    insights_feed.Failed -> "Insights could not be updated"
    insights_feed.TooLarge -> "Too large to show"
    insights_feed.Current | insights_feed.Behind -> "Insights are current"
    insights_feed.Off -> "Insights off"
    insights_feed.NotRead -> "Not read yet"
  }
}

/// A card's kind, in the shared words. A kind this page does not know is a
/// note.
///
/// ## Examples
///
/// ```gleam
/// assert rule.kind_words(insights_feed.Note) == "Note"
/// ```
pub fn kind_words(kind: insights_feed.Kind) -> String {
  case kind {
    insights_feed.Known(kind) -> card.kind_words(kind)
    insights_feed.Note -> "Note"
  }
}

/// What was cut short on a card, in words, each once, the quote first.
///
/// ## Examples
///
/// ```gleam
/// assert rule.clip_words([insights_feed.TextCut]) == ["The text was cut short."]
/// ```
pub fn clip_words(clipped: List(Cut)) -> List(String) {
  list.map(clipped, fn(cut) {
    case cut {
      insights_feed.QuoteCut -> "The quote was cut short."
      insights_feed.TextCut -> "The text was cut short."
    }
  })
}

/// What wrote a record or a quote, as a label. A name is never part of it.
///
/// ## Examples
///
/// ```gleam
/// assert rule.role_words(insights_feed.AgentRole) == "The agent"
/// ```
pub fn role_words(role: insights_feed.Role) -> String {
  case role {
    insights_feed.PersonRole -> "A person"
    insights_feed.AgentRole -> "The agent"
    insights_feed.SubagentRole -> "A subagent"
    insights_feed.ToolRole -> "A tool"
    insights_feed.AttachmentRole -> "An attachment"
    insights_feed.HarnessRole -> "Loom's records"
    insights_feed.UnknownRole -> "Another source"
  }
}

/// A name as drawn: with the spaces at its ends taken off, and nothing when
/// nothing is left, because a name of only spaces is no name.
///
/// ## Examples
///
/// ```gleam
/// assert rule.name_of(Some(session_brief.untrusted("  "))) == None
/// ```
pub fn name_of(name: Option(Untrusted)) -> Option(String) {
  case
    option.map(name, fn(name) {
      string.trim(session_brief.untrusted_text(name))
    })
  {
    Some("") -> None
    named -> named
  }
}

/// A name another person goes by. "You" is only for the reader, so a person
/// named "You", in any capitals and ignoring spaces at its ends, is told apart.
///
/// ## Examples
///
/// ```gleam
/// assert rule.person_name("You") == "You (another person)"
/// ```
pub fn person_name(name: String) -> String {
  // Only the one word, in any capitals, is the reader's.
  case string.lowercase(string.trim(name)) {
    "you" -> name <> " (another person)"
    _ -> name
  }
}

/// The words above a quote. Only the reader is "You", and another person's name
/// is never drawn alone, so it can never read as the reader.
///
/// ## Examples
///
/// ```gleam
/// assert rule.author_words(None) == "Another source"
/// ```
pub fn author_words(by: Option(Author)) -> String {
  case by {
    None -> "Another source"
    Some(author) ->
      case author.from, author.role, name_of(author.name) {
        insights_feed.FromReader, _, _ -> "You wrote"
        insights_feed.FromOther, insights_feed.PersonRole, Some(name) ->
          name <> " (another person) wrote"
        insights_feed.FromOther, insights_feed.PersonRole, None ->
          "Another person wrote"
        insights_feed.FromOther, insights_feed.AgentRole, _ -> "The agent wrote"
        insights_feed.FromOther, insights_feed.SubagentRole, _ ->
          "A subagent wrote"
        insights_feed.FromOther, insights_feed.ToolRole, _ -> "A tool wrote"
        insights_feed.FromOther, insights_feed.AttachmentRole, _ ->
          "From an attachment"
        insights_feed.FromOther, insights_feed.HarnessRole, _ ->
          "Loom's records"
        insights_feed.FromOther, insights_feed.UnknownRole, _ ->
          "Another source"
      }
  }
}

// --- one row's cards --------------------------------------------------------

/// Which group of the page a card is in.
pub type GroupKey {
  KeyWaiting
  KeyWhere
  KeyResults
  KeyChoices
  KeyChanges

  /// The reader's own messages.
  KeyMine

  /// Another person's messages, told apart by a principal. It can be any text,
  /// and it is never drawn or part of an element key.
  KeyTheirs(principal: String)

  /// The messages of people with no principal, drawn as one group.
  KeyUnknownPerson

  /// What Loom counted: failed responses and unread stretches.
  KeyCounted
  KeyOther
}

/// How many cards a group lost to fit its row, and how many were open problems.
pub type LeftOut {
  LeftOut(cards: Int, open: Int)
}

/// One group of a session's cards.
pub type Block {
  Block(
    key: GroupKey,
    /// The group's title. It holds a person's drawn name, so it is drawn as a
    /// text node.
    title: String,
    cards: List(Card),
    left: Option(LeftOut),
  )
}

/// A row's cards as the page draws them.
pub type Layout {
  Layout(
    blocks: List(Block),
    /// The cards from before the reader's mark, which go in the fold "Before
    /// you last caught up".
    before: List(Card),
  )
}

/// Whether a card is a gap: a stretch of records that was not summarized. A gap
/// is not an open problem.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_gap(card) is true for a gap source
/// ```
pub fn is_gap(card: Card) -> Bool {
  case card.source, card.kind {
    insights_feed.FromGap, _ -> True
    _, insights_feed.Known(card.NotSummarized) -> True
    _, _ -> False
  }
}

/// Whether a card is a count the harness made.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_count(card) is true for a harness source
/// ```
pub fn is_count(card: Card) -> Bool {
  case card.source, card.kind {
    insights_feed.FromHarness, _ -> True
    _, insights_feed.Known(card.Counted) -> True
    _, _ -> False
  }
}

/// Whether a card takes Useful, Noise and Wrong: neither a gap nor a count.
///
/// ## Examples
///
/// ```gleam
/// // rule.takes_marks(card) is false for a gap
/// ```
pub fn takes_marks(card: Card) -> Bool {
  !is_gap(card) && !is_count(card)
}

/// Whether a card is an open problem: a fact or a quote, a line that is called a
/// blocker or a caveat, or any card that may be waiting on the reader. A gap is
/// never one, even when it is also a waiting card.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_open_problem(card) is true for a card with a fact source
/// ```
pub fn is_open_problem(card: Card) -> Bool {
  case is_gap(card) {
    True -> False
    False ->
      case card.source, card.kind {
        insights_feed.FromFact, _ | insights_feed.FromQuote, _ -> True
        _, insights_feed.Known(card.Blocker)
        | _, insights_feed.Known(card.Caveat)
        -> True
        _, _ -> is_waiting(card)
      }
  }
}

/// Whether a card is "May be waiting on you": a quote of what may be waiting,
/// never the model's words.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_waiting(card) is true for a quote source
/// ```
pub fn is_waiting(card: Card) -> Bool {
  case card.source, card.group, card.kind {
    insights_feed.FromQuote, _, _ -> True
    _, insights_feed.InWaiting, _ -> True
    _, _, insights_feed.Known(card.MayBeWaiting) -> True
    _, _, _ -> False
  }
}

/// Whether a card is drawn as new. With no mark on the row nothing is new.
///
/// ## Examples
///
/// ```gleam
/// // rule.shows_new(row, card.New) is false for a row with no mark
/// ```
pub fn shows_new(row: Row, age: card.Age) -> Bool {
  option.is_some(row.mark) && age == card.New
}

/// Groups a row's cards in the contract's order. Empty groups are left out,
/// except a group that only has cards left out of it.
///
/// ## Examples
///
/// ```gleam
/// // rule.layout(row).blocks is empty for a row with no cards and nothing left out
/// ```
pub fn layout(row: Row) -> Layout {
  let #(before, shown) =
    list.partition(row.cards, fn(card) {
      card.age == card.Before && !is_open_problem(card) && !is_gap(card)
    })
  let lefts = list.map(row.left, fn(left) { #(left_key(left), left) })
  let keys =
    ordered_keys(list.append(
      list.map(shown, fn(card) { group_key(card) }),
      list.map(lefts, fn(pair) { pair.0 }),
    ))
  let blocks =
    list.map(keys, fn(key) {
      Block(
        key:,
        title: title_for(row, key),
        cards: list.filter(shown, fn(card) { group_key(card) == key }),
        left: left_for(lefts, key),
      )
    })

  Layout(blocks:, before:)
}

/// The group a card is drawn in.
fn group_key(card: Card) -> GroupKey {
  case card.group {
    insights_feed.InWaiting -> KeyWaiting
    insights_feed.InWhere -> KeyWhere
    insights_feed.InResults -> KeyResults
    insights_feed.InChoices -> KeyChoices
    insights_feed.InChanges -> KeyChanges
    insights_feed.InCounted -> KeyCounted
    insights_feed.InOther -> KeyOther
    insights_feed.InPeople -> person_group(card.by)
  }
}

/// The group of a person, whether a card or a left-out entry names them. The
/// reader's own group is chosen only by `from`, never by a name or a role, and
/// a person with no principal is in one group with every other such person.
fn person_group(by: Option(Author)) -> GroupKey {
  case by {
    None -> KeyUnknownPerson
    Some(author) ->
      case author.from, author.principal {
        insights_feed.FromReader, _ -> KeyMine
        insights_feed.FromOther, Some(principal) -> KeyTheirs(principal)
        insights_feed.FromOther, None -> KeyUnknownPerson
      }
  }
}

/// The group a left-out entry belongs to.
fn left_key(left: insights_feed.Left) -> GroupKey {
  case left.group {
    insights_feed.InWaiting -> KeyWaiting
    insights_feed.InWhere -> KeyWhere
    insights_feed.InResults -> KeyResults
    insights_feed.InChoices -> KeyChoices
    insights_feed.InChanges -> KeyChanges
    insights_feed.InCounted -> KeyCounted
    insights_feed.InOther -> KeyOther
    insights_feed.InPeople -> person_group(left.by)
  }
}

/// The keys of the groups present, in the contract's order. Other people's
/// groups come in the order the cards first name them, and the group of people
/// with no principal comes after them.
fn ordered_keys(present: List(GroupKey)) -> List(GroupKey) {
  let fixed_before = [
    KeyWaiting,
    KeyWhere,
    KeyResults,
    KeyChoices,
    KeyChanges,
    KeyMine,
  ]
  let theirs =
    list.unique(
      list.filter(present, fn(key) {
        case key {
          KeyTheirs(_) -> True
          KeyWaiting
          | KeyWhere
          | KeyResults
          | KeyChoices
          | KeyChanges
          | KeyMine
          | KeyUnknownPerson
          | KeyCounted
          | KeyOther -> False
        }
      }),
    )

  list.flatten([
    list.filter(fixed_before, fn(key) { list.contains(present, key) }),
    theirs,
    list.filter([KeyUnknownPerson, KeyCounted, KeyOther], fn(key) {
      list.contains(present, key)
    }),
  ])
}

/// What was left out of a group, summed over its entries.
fn left_for(
  lefts: List(#(GroupKey, insights_feed.Left)),
  key: GroupKey,
) -> Option(LeftOut) {
  case list.filter(lefts, fn(pair) { pair.0 == key }) {
    [] -> None
    found ->
      Some(LeftOut(
        cards: list.fold(found, 0, fn(sum, pair) { sum + { pair.1 }.cards }),
        open: list.fold(found, 0, fn(sum, pair) { sum + { pair.1 }.open }),
      ))
  }
}

/// The title of a group, from the shared words. Another person's name and the
/// number that tells two of one name apart come from their cards or from the
/// entries that name them.
fn title_for(row: Row, key: GroupKey) -> String {
  case key {
    KeyWaiting -> card.group_title(card.WaitingOnYou)
    KeyWhere -> card.group_title(card.WhereItStands)
    KeyResults -> card.group_title(card.ResultsAndCaveats)
    KeyChoices -> card.group_title(card.AgentChoices)
    KeyChanges -> card.group_title(card.CorrectionsAndChanges)
    KeyMine -> card.group_title(card.FromMessages(card.Reader))
    KeyCounted -> card.group_title(card.CountedByLoom)
    KeyOther -> "Other"
    KeyUnknownPerson ->
      card.group_title(
        card.FromMessages(card.Person(
          principal: "",
          name: "another person",
          same: card.Distinct,
        )),
      )
    KeyTheirs(principal:) ->
      card.group_title(card.FromMessages(person_of(row, principal)))
  }
}

/// Another person as the shared group title wants them: the first author of the
/// principal that a card or a left-out entry names.
fn person_of(row: Row, principal: String) -> card.Sender {
  let authors =
    list.flatten([
      list.filter_map(row.cards, fn(card) { option.to_result(card.by, Nil) }),
      list.filter_map(row.left, fn(left) { option.to_result(left.by, Nil) }),
    ])
  let named =
    list.filter(authors, fn(author) { author.principal == Some(principal) })

  // The first author of the principal names them, and a principal that only a
  // left-out entry names without an author is another person.
  case named {
    [author, ..] ->
      card.Person(
        principal:,
        name: option.unwrap(
          option.map(name_of(author.name), person_name),
          "another person",
        ),
        same: case author.same {
          Some(insights_feed.Same(number:, of:)) -> card.Numbered(number:, of:)
          None -> card.Distinct
        },
      )
    [] -> card.Person(principal:, name: "another person", same: card.Distinct)
  }
}

/// The element keys of a row's groups, in the groups' order. A group's key is a
/// fixed word, and a group of people is `people/` and its place among the row's
/// groups of people. A principal is never part of a key, and every key is unique
/// among its siblings.
///
/// ## Examples
///
/// ```gleam
/// assert rule.group_keys(rule.layout(row).blocks) == ["results", "people/0"]
/// ```
pub fn group_keys(blocks: List(Block)) -> List(String) {
  let #(_, keys) =
    list.fold(blocks, #(0, []), fn(state, block) {
      let #(people, kept) = state

      // A group of people is keyed by its place among them, and any other group
      // by its fixed word.
      case block.key {
        KeyMine | KeyTheirs(_) | KeyUnknownPerson -> #(people + 1, [
          people_key(people),
          ..kept
        ])
        KeyWaiting
        | KeyWhere
        | KeyResults
        | KeyChoices
        | KeyChanges
        | KeyCounted
        | KeyOther -> #(people, [fixed_key(block.key), ..kept])
      }
    })

  list.reverse(keys)
}

/// The key of a group of people, from its place among them.
fn people_key(place: Int) -> String {
  "people/" <> int.to_string(place)
}

/// The key of a group that is not people.
fn fixed_key(key: GroupKey) -> String {
  case key {
    KeyWaiting -> "waiting"
    KeyWhere -> "where"
    KeyResults -> "results"
    KeyChoices -> "choices"
    KeyChanges -> "changes"
    KeyCounted -> "counted"
    KeyOther -> "other"
    KeyMine | KeyTheirs(_) | KeyUnknownPerson -> "people"
  }
}

/// The words for what a group lost to fit its row.
///
/// ## Examples
///
/// ```gleam
/// assert rule.left_words(rule.LeftOut(2, 1)) == "2 cards were left out, 1 of them an open problem."
/// ```
pub fn left_words(left: LeftOut) -> String {
  // One card is singular, and any other count is plural.
  let cards = case left.cards {
    1 -> "1 card was left out"
    count -> int.to_string(count) <> " cards were left out"
  }

  // The open problems among them are said only when there are some.
  case left.open {
    0 -> cards <> "."
    1 ->
      case left.cards {
        1 -> "1 card was left out, and it is an open problem."
        _ -> cards <> ", 1 of them an open problem."
      }
    open -> cards <> ", " <> int.to_string(open) <> " of them open problems."
  }
}

/// What the fold of cards from before the mark says: how many items it holds and
/// the time of the newest one that has a time.
///
/// ## Examples
///
/// ```gleam
/// assert rule.fold_words(0, []) == "0 items"
/// ```
pub fn fold_words(clock: Int, before: List(Card)) -> String {
  // One item is singular, and any other number is plural.
  let items = case list.length(before) {
    1 -> "1 item"
    count -> int.to_string(count) <> " items"
  }

  // The newest time is the largest, and a card with no time has no say.
  let newest =
    list.fold(before, None, fn(found, card) {
      case found, card.at {
        Some(held), Some(at) -> Some(int.max(held, at))
        None, Some(at) -> Some(at)
        _, None -> found
      }
    })

  // A fold none of whose cards has a time says only how many it holds.
  case newest {
    Some(at) -> items <> ", " <> clock_words(clock, at)
    None -> items
  }
}

// --- Open now ---------------------------------------------------------------

/// A card of one session, named for a message and for nothing else.
pub type CardKey {
  CardKey(session: String, card: String)
}

/// A line of Loom's own records.
pub type RecordWhat {
  AskOpen(head: Untrusted)
  ApprovalsWaiting(count: Int)
  StrandsStuck(count: Int)
  RunStopped
}

/// A line from Loom's records, which are never cut.
pub type RecordLine {
  RecordLine(session: String, name: Untrusted, what: RecordWhat)
}

/// A short line that opens a card.
pub type Line {
  Line(
    key: CardKey,
    session: Untrusted,
    kind: insights_feed.Kind,
    words: Untrusted,
  )
}

/// The strip above the cards.
pub type Strip {
  Strip(
    records: List(RecordLine),
    waiting: List(Line),
    problems: List(Line),
    /// How many open problems are not shown: those the rows left out, and the
    /// known open rows of a session whose cards are not drawn.
    left_out: Int,
  )
}

/// The strip's lines. Each model-written line comes from a card that was
/// delivered, so it opens a card that is drawn. A waiting line says the quote
/// and never the model's words. Each model-written list is newest first by the
/// card's time, a card without one is last, and cards of one time stay in the
/// order they are drawn. A `seq` belongs to one session, so it is never used.
///
/// ## Examples
///
/// ```gleam
/// // rule.strip(rule.plan(context)).records lists Loom's own lines
/// ```
pub fn strip(plan: Plan) -> Strip {
  let found =
    list.flat_map(plan.cards, fn(session) {
      case session.reading {
        Cards(row) ->
          list.filter_map(row.cards, fn(card) { line_of(session, card) })
        Loading | ReadFailed | NoInsights(_) -> []
      }
    })
  let indexed = list.index_map(found, fn(entry, index) { #(index, entry) })
  let newest_first_lines =
    list.map(
      list.sort(indexed, fn(a, b) {
        order.break_tie(newest_first(a.1.0, b.1.0), int.compare(a.0, b.0))
      }),
      fn(pair) { pair.1.1 },
    )

  Strip(
    records: list.flat_map(plan.cards, record_lines),
    waiting: list.filter_map(newest_first_lines, fn(entry) {
      case entry.0 {
        Waiting -> Ok(entry.1)
        Problem -> Error(Nil)
      }
    }),
    problems: list.filter_map(newest_first_lines, fn(entry) {
      case entry.0 {
        Waiting -> Error(Nil)
        Problem -> Ok(entry.1)
      }
    }),
    left_out: left_out_of(plan),
  )
}

/// How many open problems the strip says were not shown. A session whose cards
/// are drawn counts what its row left out. A session whose cards are not drawn,
/// and a session in the row of others, counts the larger of its head's known
/// open rows and its row's open problems, once, so none is lost and none is
/// counted twice.
fn left_out_of(plan: Plan) -> Int {
  let own =
    list.fold(plan.cards, 0, fn(sum, session) {
      case session.reading {
        Cards(row) ->
          sum + list.fold(row.left, 0, fn(open, left) { open + left.open })
        Loading | ReadFailed | NoInsights(_) ->
          sum + open_problems(session.facts)
      }
    })

  list.fold(plan.others, own, fn(sum, other) {
    sum + open_problems(other.facts)
  })
}

/// Which list a model-written line is in.
type Which {
  Waiting
  Problem
}

/// A line for a card, when the card belongs in one of the lists. It comes with
/// the card's time, which orders the lists.
fn line_of(
  session: Session,
  card: Card,
) -> Result(#(Option(Int), #(Which, Line)), Nil) {
  let make = fn(which, words) {
    Ok(#(
      card.at,
      #(
        which,
        Line(
          key: CardKey(session.known.session, card.id),
          session: session.known.name,
          kind: card.kind,
          words: session_brief.untrusted(open_now.short(words)),
        ),
      ),
    ))
  }

  // A card that may be waiting says its quote and never the model's words. With
  // no quote it says its kind's words.
  let quote = case card.quote {
    Some(quote) -> session_brief.untrusted_text(quote)
    None -> kind_words(card.kind)
  }

  // A gap is no line, even when it is also a waiting card. Any other waiting
  // card is a waiting line, and any other open problem a problem line, so no
  // card is on both lists.
  case is_gap(card), is_waiting(card), is_open_problem(card) {
    True, _, _ -> Error(Nil)
    False, True, _ -> make(Waiting, quote)
    False, False, True -> make(Problem, session_brief.untrusted_text(card.text))
    False, False, False -> Error(Nil)
  }
}

/// Loom's own lines for one session: each open ask, its approvals, its stuck
/// strands and a failed last run.
fn record_lines(session: Session) -> List(RecordLine) {
  let needs = session.needs
  let line = fn(what) {
    RecordLine(session: session.known.session, name: session.known.name, what:)
  }

  list.flatten([
    list.map(needs.asks, fn(ask) { line(AskOpen(ask.head)) }),
    case needs.approvals {
      0 -> []
      count -> [line(ApprovalsWaiting(count))]
    },
    case needs.stuck {
      0 -> []
      count -> [line(StrandsStuck(count))]
    },
    case needs.run {
      Stopped -> [line(RunStopped)]
      Running | Idle | Saved -> []
    },
  ])
}

/// How many lines the Open now button counts: every line of every list, whether
/// the strip is on or not.
///
/// ## Examples
///
/// ```gleam
/// // rule.strip_count(strip) == 9 for the sample
/// ```
pub fn strip_count(strip: Strip) -> Int {
  list.length(strip.records)
  + list.length(strip.waiting)
  + list.length(strip.problems)
}

// --- Mark all caught up -----------------------------------------------------

/// One session that "Mark all caught up" marks, with exactly the mark and view
/// its row sent.
pub type Marking {
  Marking(session: String, name: Untrusted, mark_to: Mark, view: String)
}

/// One session that it skips, and why.
pub type Skipped {
  Skipped(session: String, name: Untrusted, reason: String)
}

/// What the confirmation lists.
pub type Confirmation {
  Confirmation(marks: List(Marking), skipped: List(Skipped))
}

/// The sessions "Mark all caught up" marks and the ones it skips. It marks a
/// session only when it has its own card, its row was given to the page, is
/// complete, has a view and a point to mark to, and holds every card that was
/// sent. A filter does not matter, and a session in the row of others is never
/// marked.
///
/// ## Examples
///
/// ```gleam
/// // rule.confirmation(plan).marks lists the sessions that can be marked
/// ```
pub fn confirmation(plan: Plan) -> Confirmation {
  let from_cards = list.map(plan.cards, marking_of)
  let from_others =
    list.map(plan.others, fn(other) {
      Error(Skipped(
        session: other.known.session,
        name: other.known.name,
        reason: reason_words(other.reason),
      ))
    })
  let all = list.append(from_cards, from_others)

  Confirmation(
    marks: list.filter_map(all, fn(entry) {
      case entry {
        Ok(marking) -> Ok(marking)
        Error(_) -> Error(Nil)
      }
    }),
    skipped: list.filter_map(all, fn(entry) {
      case entry {
        Ok(_) -> Error(Nil)
        Error(skipped) -> Ok(skipped)
      }
    }),
  )
}

/// What a press of a session's "Mark caught up" does to the new cards the page
/// counts. A press marks only up to the row's `mark_to`, which is the brief's
/// coverage (protocol-change/135, section 8): a card above it stays new, so the
/// count beside the button can be larger than anything a press clears.
pub type MarkReach {
  /// The session has no press to offer: it has no `mark_to`, or its row cannot
  /// be believed whole.
  NoPress

  /// A press clears `cleared` new cards and leaves `left` new, the ones newer
  /// than `up_to`, the time of the record the mark reaches.
  Reach(cleared: Int, left: Int, up_to: Int)
}

/// How far a press of a session's mark reaches. `cleared` is the new cards the
/// row holds at or below `mark_to.seq`, the only number the row can vouch for.
/// `left` is the count the page draws minus `cleared`: the head's count can be
/// larger than the row's cards, and every card it counts beyond those the press
/// reaches stays new. A count that is unknown or absent leaves none known.
///
/// ## Examples
///
/// ```gleam
/// // a drawn count of 3, none of the row's new cards at or below mark_to:
/// // rule.mark_reach(session) == rule.Reach(cleared: 0, left: 3, up_to: at)
/// ```
pub fn mark_reach(session: Session) -> MarkReach {
  // Only a believed row that holds a `mark_to` has a press to reach with; every
  // other reading offers none.
  case session.facts.trust, session.reading {
    Trusted, Cards(insights_feed.Row(mark_to: Some(mark_to), cards:, ..)) -> {
      let cleared =
        list.count(cards, fn(card) {
          card.age == card.New
          && case card.seq {
            Some(seq) -> seq <= mark_to.seq
            None -> True
          }
        })

      // The drawn count is the only figure for cards the row did not deliver,
      // so an unknown count leaves none known.
      let left = case session.facts.count {
        NewCards(count) -> int.max(0, count - cleared)
        Unmarked | Uncounted -> 0
      }

      Reach(cleared:, left:, up_to: mark_to.at)
    }
    Doubted, _ | Trusted, _ -> NoPress
  }
}

/// The sentence that says what a press leaves new, or nothing when a press
/// clears every new card. It names the time the mark reaches, so the button's
/// words and the count beside it agree.
///
/// ## Examples
///
/// ```gleam
/// // rule.stays_new_words(clock, rule.Reach(cleared: 0, left: 1, up_to: at))
/// //   == Some("1 newer than the brief (it covers up to Thu 00:00 UTC) stays new.")
/// ```
pub fn stays_new_words(clock: Int, reach: MarkReach) -> Option(String) {
  case reach {
    NoPress | Reach(left: 0, ..) -> None
    Reach(left:, up_to:, ..) ->
      Some(
        int.to_string(left)
        <> " newer than the brief (it covers up to "
        <> clock_words(clock, up_to)
        <> ") "
        <> case left {
          1 -> "stays"
          _ -> "stay"
        }
        <> " new.",
      )
  }
}

/// Why a session with its own card, no row and no cards cannot be marked: the
/// status says so when it is not a calm one, and otherwise there is nothing to
/// mark yet.
fn nothing_reason(facts: Facts, reason: Reason) -> Reason {
  case facts.status {
    insights_feed.Current | insights_feed.Behind -> NothingToMark
    insights_feed.Working
    | insights_feed.Off
    | insights_feed.NoRoute
    | insights_feed.Consent
    | insights_feed.Budget
    | insights_feed.Limit
    | insights_feed.Failed
    | insights_feed.TooLarge
    | insights_feed.NotRead -> reason
  }
}

/// The words of the line under "Mark all caught up" when no session can be
/// marked: the reason of each skipped session, each said once, in the order the
/// sessions are skipped, or a sentence of its own when no session is listed.
///
/// ## Examples
///
/// ```gleam
/// assert rule.cannot_mark_words(rule.plan(empty_context)) == "No sessions are listed, so none can be marked caught up."
/// ```
pub fn cannot_mark_words(plan: Plan) -> String {
  // With no session at all there are no reasons to list, and the line says so.
  case plan.cards, plan.others {
    [], [] -> "No sessions are listed, so none can be marked caught up."
    _, _ -> {
      let reasons =
        list.unique(
          list.map(confirmation(plan).skipped, fn(skipped) { skipped.reason }),
        )

      "No session can be marked caught up. "
      <> string.join(reasons, ". ")
      <> "."
    }
  }
}

// --- the page's header and its filter ---------------------------------------

/// The page's headline. It is `title_words_at`, except that a page where no
/// session has a mark says so as a state ("Nothing marked yet") and not as a
/// count of zero, and a mark with no new cards says "Nothing new" and not "0
/// new".
///
/// ## Examples
///
/// ```gleam
/// assert rule.headline_words(rule.NotCaughtUp, 0) == "Nothing marked yet"
/// ```
pub fn headline_words(title: Title, clock: Int) -> String {
  case title {
    NotCaughtUp -> "Nothing marked yet"
    NewSince(count: 0, at:) -> "Nothing new since " <> clock_words(clock, at)
    NewSinceLast(count: 0) -> "Nothing new since you last caught up"
    NewSince(..) | NewSinceLast(_) -> title_words_at(title, clock)
  }
}

/// The time of the newest mark of any session, which is when the reader last
/// caught up, or nothing when no session has a mark.
///
/// ## Examples
///
/// ```gleam
/// // rule.last_caught_up(plan) == Some(1795456800000)
/// ```
pub fn last_caught_up(plan: Plan) -> Option(Int) {
  list.fold(all_facts(plan), None, fn(newest, facts) {
    case newest, facts.mark {
      Some(held), Some(mark) -> Some(int.max(held, mark.at))
      None, Some(mark) -> Some(mark.at)
      _, None -> newest
    }
  })
}

/// What a session needs from the reader, in a clause for a row that has no room
/// for the whole need: its open asks, approvals and stuck strands. A stopped run
/// is the row's state and is not repeated here.
///
/// ## Examples
///
/// ```gleam
/// // rule.needs_clause(needs) == Some("1 approval waiting")
/// ```
pub fn needs_clause(needs: Needs) -> Option(String) {
  let parts =
    list.flatten([
      counted(
        list.length(needs.asks),
        " open ask for you",
        " open asks for you",
      ),
      counted(needs.approvals, " approval waiting", " approvals waiting"),
      counted(needs.stuck, " stuck strand", " stuck strands"),
    ])

  // No part means nothing needs the reader, which is no clause at all.
  case parts {
    [] -> None
    _ -> Some(string.join(parts, ", "))
  }
}

/// What needs the reader in the sessions other than this one, as a clause that
/// ends "elsewhere", or nothing when nothing does. A session shown alone says it
/// so the reader is not unaware of an approval waiting in another.
///
/// ## Examples
///
/// ```gleam
/// // rule.needs_elsewhere(plan, "s-gateway") == Some("1 approval waiting elsewhere")
/// ```
pub fn needs_elsewhere(plan: Plan, session: String) -> Option(String) {
  let others =
    list.append(
      list.map(plan.cards, fn(card) { card.needs }),
      list.map(plan.others, fn(other) { other.needs }),
    )
    |> list.filter(fn(needs) { needs.session != session })
  let parts =
    list.flatten([
      counted(
        list.fold(others, 0, fn(sum, needs) { sum + list.length(needs.asks) }),
        " open ask for you",
        " open asks for you",
      ),
      counted(
        list.fold(others, 0, fn(sum, needs) { sum + needs.approvals }),
        " approval waiting",
        " approvals waiting",
      ),
      counted(
        list.fold(others, 0, fn(sum, needs) { sum + needs.stuck }),
        " stuck strand",
        " stuck strands",
      ),
    ])

  // Nothing elsewhere is no clause, so the sheet's head stays as it was.
  case parts {
    [] -> None
    _ -> Some(string.join(parts, ", ") <> " elsewhere")
  }
}

/// Whether insights are on for a session, so it can have chips of its own: its
/// status is neither off nor unread.
fn insights_on(facts: Facts) -> Bool {
  case facts.status {
    insights_feed.Off | insights_feed.NotRead -> False
    insights_feed.Current
    | insights_feed.Behind
    | insights_feed.Working
    | insights_feed.NoRoute
    | insights_feed.Consent
    | insights_feed.Budget
    | insights_feed.Limit
    | insights_feed.Failed
    | insights_feed.TooLarge -> True
  }
}

/// Whether a session has cards the reader has not seen: some are new, or it has
/// cards and no mark to tell new ones from old.
fn unread_cards(facts: Facts) -> Bool {
  has_new(facts) || { facts.cards == HasCards && option.is_none(facts.mark) }
}

/// The facts of every listed session, cards first.
fn all_facts(plan: Plan) -> List(Facts) {
  list.append(
    list.map(plan.cards, fn(session) { session.facts }),
    list.map(plan.others, fn(other) { other.facts }),
  )
}

/// The sentence of counts under the headline: how many of the sessions that
/// have insights have new cards, then what needs the reader, then anything the
/// counts leave out. It is a sentence or two, never a list of fragments.
///
/// ## Examples
///
/// ```gleam
/// // rule.summary_words(plan) == "In 3 of 5 sessions. 1 open ask for you, 1 stopped session."
/// ```
pub fn summary_words(plan: Plan) -> String {
  let facts = all_facts(plan)
  let on = list.count(facts, insights_on)
  let with_new = list.count(facts, fn(one) { insights_on(one) && has_new(one) })

  // The first sentence is how many of the sessions with insights on have new
  // cards. It is left out when none has, because the headline says so, and when
  // no session has a mark to count from.
  let scope = case plan.title, on, with_new {
    _, 0, _ -> ["No session has insights on."]
    NotCaughtUp, _, _ -> [
      "No session has a mark yet, so nothing is counted as new.",
    ]
    _, _, 0 -> []
    NewSince(..), _, _ | NewSinceLast(_), _, _ -> [
      "In "
      <> int.to_string(with_new)
      <> " of "
      <> int.to_string(on)
      <> plural_words(on, " session", " sessions")
      <> ".",
    ]
  }

  string.join(
    list.flatten([
      scope,
      needs_sentence(plan),
      uncounted_sentence(plan),
      unknown_sentence(plan),
    ]),
    " ",
  )
}

/// A noun for a count: the singular for one, the plural for any other number.
fn plural_words(count: Int, one: String, many: String) -> String {
  case count {
    1 -> one
    _ -> many
  }
}

/// What needs the reader, as one sentence, or nothing when nothing does.
fn needs_sentence(plan: Plan) -> List(String) {
  let needs =
    list.append(
      list.map(plan.cards, fn(session) { session.needs }),
      list.map(plan.others, fn(other) { other.needs }),
    )
  let asks = list.fold(needs, 0, fn(sum, one) { sum + list.length(one.asks) })
  let approvals = list.fold(needs, 0, fn(sum, one) { sum + one.approvals })
  let stuck = list.fold(needs, 0, fn(sum, one) { sum + one.stuck })
  let stopped = list.count(needs, fn(one) { one.run == Stopped })
  let parts =
    list.flatten([
      counted(asks, " open ask for you", " open asks for you"),
      counted(approvals, " approval waiting", " approvals waiting"),
      counted(stuck, " stuck strand", " stuck strands"),
      counted(stopped, " stopped session", " stopped sessions"),
    ])

  // No part means nothing needs the reader, which is no sentence at all.
  case parts {
    [] -> []
    _ -> [string.join(parts, ", ") <> "."]
  }
}

/// One clause of a count, or nothing for zero.
fn counted(count: Int, one: String, many: String) -> List(String) {
  case count {
    0 -> []
    _ -> [int.to_string(count) <> plural_words(count, one, many)]
  }
}

/// The sessions the counts leave out because they have no mark, or nothing.
fn uncounted_sentence(plan: Plan) -> List(String) {
  case plan.not_counted {
    0 -> []
    1 -> ["1 session was not counted because it has no mark."]
    count -> [
      int.to_string(count)
      <> " sessions were not counted because they have no mark.",
    ]
  }
}

/// What the counts leave out: new counts that are not known and cards still
/// loading.
fn unknown_sentence(plan: Plan) -> List(String) {
  // Sessions whose new count could not be worked out are said apart from the
  // ones still loading, because the first is a lasting gap and the second is
  // not.
  let unknown = case plan.count_unknown {
    0 -> []
    1 -> ["1 session's new count is not known."]
    count -> [int.to_string(count) <> " sessions' new counts are not known."]
  }

  // Sessions still loading are named by count, one or many.
  let loading = case plan.unloaded {
    0 -> []
    1 -> ["1 session is still loading."]
    count -> [int.to_string(count) <> " sessions are still loading."]
  }

  list.append(unknown, loading)
}

/// The one plain reason "Mark all caught up" is disabled, in a sentence. The
/// reason of each skipped session, which `cannot_mark_words` lists, is the
/// button's title.
///
/// ## Examples
///
/// ```gleam
/// assert rule.mark_blocked_words(rule.plan(empty_context)) == "No sessions are listed."
/// ```
pub fn mark_blocked_words(plan: Plan) -> String {
  let facts = all_facts(plan)

  // The reasons run from the plainest cause to the general one.
  case facts, list.filter(facts, insights_on) {
    [], _ -> "No sessions are listed."
    [_, ..], [] -> "No session has insights on."
    [_, ..], on ->
      case
        list.all(on, fn(one) { !has_new(one) && option.is_some(one.mark) })
        && plan.count_unknown == 0
        && plan.unloaded == 0
      {
        True -> "You are already caught up."
        False -> "Nothing can be marked yet."
      }
  }
}

/// One choice of the page's session filter: a session and what it says beside
/// its name.
pub type Choice {
  Choice(known: Known, words: String)
}

/// The filter's choices. A chip is drawn for a session that has insights on, and
/// the rest are in a menu. A session with insights off or not read never has a
/// chip of its own.
pub type Choices {
  Choices(chips: List(Choice), menu: List(Choice))
}

/// The most chips of sessions drawn before the page keeps only the sessions
/// with new cards: a row of more than this does not fit one line of the page at
/// 1440 pixels.
pub const chips_most = 6

/// The chips and the menu of the filter. With up to `chips_most` sessions that
/// have insights on, each has a chip. With more, only the ones with new cards
/// do, up to `chips_most`, and the others, with every session that has no
/// insights, are in the menu.
///
/// ## Examples
///
/// ```gleam
/// // rule.filter_choices(plan).chips lists the sessions that have insights on
/// ```
pub fn filter_choices(plan: Plan) -> Choices {
  let entries =
    list.append(
      list.map(plan.cards, fn(session) {
        #(Choice(session.known, count_words(session.facts)), session.facts)
      }),
      list.map(plan.others, fn(other) {
        #(Choice(other.known, reason_words(other.reason)), other.facts)
      }),
    )
  let on = list.filter(entries, fn(entry) { insights_on(entry.1) })

  // Few enough sessions all get a chip, and otherwise the ones with new cards do.
  let chipped = case list.length(on) <= chips_most {
    True -> on
    False ->
      on
      |> list.filter(fn(entry) { unread_cards(entry.1) })
      |> list.take(chips_most)
  }

  Choices(
    chips: list.map(chipped, fn(entry) { entry.0 }),
    menu: entries
      |> list.filter(fn(entry) { !list.contains(chipped, entry) })
      |> list.map(fn(entry) { entry.0 }),
  )
}

/// A session with a card is marked or skipped with its reason. The reasons come
/// in the contract's order: damage, the status when there are no cards, the
/// cards that could not be read or are not loaded, and a missing point.
fn marking_of(session: Session) -> Result(Marking, Skipped) {
  let skip = fn(reason) {
    Error(Skipped(
      session: session.known.session,
      name: session.known.name,
      reason: reason_words(reason),
    ))
  }

  // Damage, a session with no row and no cards, a read that did not finish and a
  // missing point each skip the session, and only a complete row with a point is
  // marked.
  case session.facts.trust, session.reading {
    Doubted, _ -> skip(SomeUnread)
    Trusted, NoInsights(reason) -> skip(nothing_reason(session.facts, reason))
    Trusted, Loading -> skip(NotLoaded)
    Trusted, ReadFailed -> skip(CardsFailed)
    Trusted, Cards(row) ->
      case row.mark_to, mark_reach(session) {
        // A press that would clear none of the new cards is no mark: the count
        // beside it would not change, so the session is skipped and says why.
        Some(_), Reach(cleared: 0, left:, ..) if left > 0 ->
          Error(Skipped(
            session: session.known.session,
            name: session.known.name,
            reason: "Its new cards are newer than the brief",
          ))
        Some(mark_to), _ ->
          Ok(Marking(
            session: session.known.session,
            name: session.known.name,
            mark_to:,
            view: row.view,
          ))
        None, _ ->
          Error(Skipped(
            session: session.known.session,
            name: session.known.name,
            reason: "It can't be marked yet",
          ))
      }
  }
}
