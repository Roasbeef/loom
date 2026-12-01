//// Which sessions the Insights page draws as cards, in what order, and what
//// each card and the page's own lines say (docs/design-notes/session-insights.md,
//// sections 4.7 and 9.1, and protocol-change/135, section 7), as version 3 of the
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
//// caught up yet" and never 0, and a count that was missing or damaged says "New
//// count not known". A session that insights do not cover is never "Nothing
//// new".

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

/// What the page works out once about a session. The mark, the count, the status
/// and whether it has cards are decided here and nowhere else.
pub type Facts {
  Facts(
    /// The first head the session has, which is the one used.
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
    trust: Trust,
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

  /// The session has a mark and no known count.
  CountUnknown

  /// Nothing is new, and this many open problems are left.
  OpenProblems(count: Int)

  /// Nothing is new, and some records could not be read.
  UnreadRecords

  /// Another count was missing or damaged.
  CountsUnread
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

  Facts(
    head:,
    row:,
    status:,
    mark:,
    count: count_of(mark, head, row, list.length(heads)),
    cards: cards_of(status, head, row),
    trust: case
      list.length(heads) > 1 || list.length(rows) > 1 || damaged(row)
    {
      True -> Doubted
      False -> Trusted
    },
  )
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
/// that is missing, damaged or from a repeated head is not known.
fn count_of(
  mark: Option(Mark),
  head: Option(Head),
  row: Option(Row),
  heads: Int,
) -> NewCount {
  case mark, head {
    None, _ -> Unmarked
    Some(_), Some(head) if heads == 1 ->
      case head.new_cards {
        Some(count) -> NewCards(int.max(count, new_in(row)))
        None -> Uncounted
      }
    Some(_), Some(_) | Some(_), None -> Uncounted
  }
}

/// How many cards of a row are new.
fn new_in(row: Option(Row)) -> Int {
  case row {
    Some(row) -> list.count(row.cards, fn(card) { card.age == card.New })
    None -> 0
  }
}

/// Whether a session has cards. With a row it has some when the row does. With
/// none, its head says: a newest card, a count above zero or a card that may be
/// waiting. A session that is not read has none, and neither has an off session
/// with no row.
fn cards_of(status: Status, head: Option(Head), row: Option(Row)) -> Presence {
  case status, row {
    insights_feed.NotRead, _ -> NoCards
    _, Some(row) ->
      case row.cards {
        [] -> NoCards
        [_, ..] -> HasCards
      }
    insights_feed.Off, None -> NoCards
    _, None ->
      case head {
        Some(head) -> head_has_cards(head)
        None -> NoCards
      }
  }
}

/// Whether a head says its session has cards.
fn head_has_cards(head: Head) -> Presence {
  let counts = [head.new_cards, head.open_rows, head.gaps]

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
        insights_feed.NotRead -> None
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
/// it has new cards, or it has cards and no mark.
fn insight_class(facts: Facts) -> Option(Class) {
  case waits(facts), has_new(facts), facts.cards, facts.mark {
    True, _, _, _ -> Some(MayWait)
    False, True, _, _ -> Some(HasNew)
    False, False, HasCards, None -> Some(Rest)
    False, False, HasCards, Some(_) | False, False, NoCards, _ -> None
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
/// new card and the session has a mark.
fn has_new(facts: Facts) -> Bool {
  case facts.count {
    NewCards(count) if count > 0 -> True
    NewCards(_) | Unmarked -> False
    Uncounted -> new_in(facts.row) > 0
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
  ])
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
    Unmarked -> NoMarkYet
    Uncounted -> CountUnknown
    NewCards(_) -> open_reason(facts)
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
/// assert rule.title_words(rule.NotCaughtUp) == "Not caught up yet"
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
    NotCaughtUp -> "Not caught up yet"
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
    Unmarked -> "Not caught up yet"
    Uncounted -> "New count not known"
    NewCards(count) -> int.to_string(count) <> " new"
  }
}

/// The count of new cards of a head alone, or "Not caught up yet" when the head
/// has no mark.
///
/// ## Examples
///
/// ```gleam
/// // a head with a mark and 8 new cards: "8 new"
/// ```
pub fn new_words(head: Head) -> String {
  count_text(count_of(head.mark, Some(head), None, 1))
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
    NoMarkYet -> "Not caught up yet"
    CountUnknown -> "New count not known"
    OpenProblems(1) -> "No new cards, 1 open problem"
    OpenProblems(count) ->
      "No new cards, " <> int.to_string(count) <> " open problems"
    UnreadRecords -> "No new cards, some records could not be read"
    CountsUnread -> "Some counts could not be read"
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
      case author.from, author.role, author.name {
        insights_feed.FromReader, _, _ -> "You wrote"
        insights_feed.FromOther, insights_feed.PersonRole, Some(name) ->
          session_brief.untrusted_text(name) <> " (another person) wrote"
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

  /// Another person's messages, told apart by a principal that is a safe id.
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

/// Whether a card is a gap: a stretch of records that could not be read. A gap is
/// not an open problem.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_gap(card) is true for a gap source
/// ```
pub fn is_gap(card: Card) -> Bool {
  case card.source, card.kind {
    insights_feed.FromGap, _ -> True
    _, insights_feed.Known(card.CouldNotBeRead) -> True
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

/// Whether a card is an open problem: a fact or a quote, or a line that is
/// called a blocker or a caveat. A gap is never one.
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
        _, _ -> False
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
          _ -> False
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
        name: case author.name {
          Some(name) -> session_brief.untrusted_text(name)
          None -> "another person"
        },
        same: case author.same {
          Some(insights_feed.Same(number:, of:)) -> card.Numbered(number:, of:)
          None -> card.Distinct
        },
      )
    [] -> card.Person(principal:, name: "another person", same: card.Distinct)
  }
}

/// A group's key as a fixed word, or a word and a principal that is a safe id,
/// so it may be an element key.
///
/// ## Examples
///
/// ```gleam
/// assert rule.group_word(rule.KeyMine) == "mine"
/// ```
pub fn group_word(key: GroupKey) -> String {
  case key {
    KeyWaiting -> "waiting"
    KeyWhere -> "where"
    KeyResults -> "results"
    KeyChoices -> "choices"
    KeyChanges -> "changes"
    KeyMine -> "mine"
    KeyTheirs(principal:) -> "from/" <> principal
    KeyUnknownPerson -> "from-other"
    KeyCounted -> "counted"
    KeyOther -> "other"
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
/// and a session in the row of others, counts its head's known open rows, once.
fn left_out_of(plan: Plan) -> Int {
  let own =
    list.fold(plan.cards, 0, fn(sum, session) {
      case session.reading {
        Cards(row) ->
          sum + list.fold(row.left, 0, fn(open, left) { open + left.open })
        Loading | ReadFailed | NoInsights(_) -> sum + head_open(session.head)
      }
    })

  list.fold(plan.others, own, fn(sum, other) { sum + head_open(other.head) })
}

/// The open rows a head says, when it says them.
fn head_open(head: Option(Head)) -> Int {
  case head {
    Some(head) -> option.unwrap(head.open_rows, 0)
    None -> 0
  }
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

  // A card that may be waiting says its quote and never the model's words.
  let quote = case card.quote {
    Some(quote) -> session_brief.untrusted_text(quote)
    None -> "The words were withheld"
  }

  // A waiting card is a waiting line, and any other open problem a problem line.
  case is_waiting(card), is_open_problem(card) {
    True, _ -> make(Waiting, quote)
    False, True -> make(Problem, session_brief.untrusted_text(card.text))
    False, False -> Error(Nil)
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

  // Damage, a status with no cards, a read that did not finish and a missing
  // point each skip the session, and only a complete row with a point is marked.
  case session.facts.trust, session.facts.cards, session.reading {
    Doubted, _, _ -> skip(SomeUnread)
    Trusted, NoCards, _ -> skip(session.reason)
    Trusted, HasCards, Loading -> skip(NotLoaded)
    Trusted, HasCards, ReadFailed -> skip(CardsFailed)
    Trusted, HasCards, NoInsights(reason) -> skip(reason)
    Trusted, HasCards, Cards(row) ->
      case row.mark_to {
        Some(mark_to) ->
          Ok(Marking(
            session: session.known.session,
            name: session.known.name,
            mark_to:,
            view: row.view,
          ))
        None ->
          Error(Skipped(
            session: session.known.session,
            name: session.known.name,
            reason: "It can't be marked yet",
          ))
      }
  }
}
