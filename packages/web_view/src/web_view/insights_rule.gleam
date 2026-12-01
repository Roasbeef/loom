//// Which sessions the Insights page draws as cards, in what order, and what
//// each card and the page's own lines say (docs/design-notes/session-insights.md,
//// sections 4.7 and 9.1, and protocol-change/135, section 7).
////
//// The page reads three things: a head for each session, rows of cards for the
//// sessions it has loaded, and what it already knows about each session's needs.
//// This module turns them into one `Plan`. It performs no I/O and draws
//// nothing, so every rule is a function of plain values.
////
//// ## Flow
////
//// `plan` → `classified` → `title_of`, and a plan's rows → `layout`, `strip`,
//// `confirmation`
////
//// 1. `plan` gives each session a card or a reason. A session has its own card
////    when it needs the reader, is stopped, may be waiting, has new cards, or
////    has cards and no mark. Every other session is in the row of others, with
////    the reason it has no card. Cards are ordered by class, then by the
////    newest card, then by session id, so the order is total.
//// 2. `layout` groups one row's cards in the contract's order and sets aside the
////    cards from before the reader's mark, except open problems.
//// 3. `strip` lists Open now, and `confirmation` lists whom "Mark all caught
////    up" marks and whom it skips.
////
//// ## What this module decides
////
//// Words that `session_view/insight/card` already gives (group titles, kind
//// words) are not repeated here. A new count is drawn only for a head that has a
//// mark: with no mark the page says "Not caught up yet" and never 0. A session
//// that insights do not cover is never "Nothing new".

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order}
import gleam/string
import session_view/insight/card
import session_view/insight/open_now
import web_view/insights_feed.{
  type Author, type Card, type Head, type Mark, type Row, type Status,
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

/// Why a session has no card of its own.
pub type Reason {
  NothingNew
  InsightsOff
  NotReadYet
  NeedsNotChecked

  /// Something is open or unread, but nothing is new.
  OpenItems

  /// Insights cover the session and no card has been made yet.
  NoCards

  /// Insights are on, but not showing cards.
  Unavailable(Status)
}

/// What a session's card holds.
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
  )
}

/// A session in the one row of others.
pub type Other {
  Other(known: Known, head: Option(Head), needs: Needs, reason: Reason)
}

/// What the page's title says.
pub type Title {
  /// No session has a mark.
  NotCaughtUp

  /// Every mark has this time, and every session insights cover has a mark.
  NewSince(count: Int, at: Int)

  /// The marks differ, or a session insights cover has none.
  NewSinceLast(count: Int)
}

/// The whole page.
pub type Plan {
  Plan(
    cards: List(Session),
    others: List(Other),
    title: Title,
    /// How many sessions that insights cover have no mark, so their cards are
    /// not counted.
    not_counted: Int,
    /// How many card sessions have not had their row read yet.
    unloaded: Int,
  )
}

/// The words of a stopped session. They name no cause and no time.
pub const stopped_words = "The last run failed"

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
  let heads = list.filter_map(all, fn(entry) { head_of(entry) })

  Plan(
    cards:,
    others:,
    title: title_of(heads),
    not_counted: list.count(heads, fn(head) {
      covered(head) && option.is_none(head.mark)
    }),
    unloaded: list.count(cards, fn(session) { session.reading == Loading }),
  )
}

/// The first of each session id, in the order given.
fn unique(sessions: List(Known)) -> List(Known) {
  list.fold(sessions, [], fn(kept, known) {
    case list.any(kept, fn(other: Known) { other.session == known.session }) {
      True -> kept
      False -> list.append(kept, [known])
    }
  })
}

/// The head of a classified session, when it has one.
fn head_of(entry: Result(Session, Other)) -> Result(Head, Nil) {
  case entry {
    Ok(session) -> option.to_result(session.head, Nil)
    Error(other) -> option.to_result(other.head, Nil)
  }
}

/// A session with a card, or the other it is.
fn classified(context: Context, known: Known) -> Result(Session, Other) {
  let head =
    option.from_result(
      list.find(context.heads, fn(head) { head.session == known.session }),
    )
  let needs = needs_of(context, known.session)
  let row =
    option.from_result(
      list.find(context.rows, fn(row) { row.session == known.session }),
    )

  // A session with a class has its own card, and any other is one of the others.
  case class_of(head, needs, row) {
    Some(class) ->
      Ok(Session(
        known:,
        head:,
        needs:,
        reading: reading_of(context, known.session, head, row),
        class:,
      ))
    None -> Error(Other(known:, head:, needs:, reason: reason_of(head, needs)))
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
/// not.
fn class_of(
  head: Option(Head),
  needs: Needs,
  row: Option(Row),
) -> Option(Class) {
  // A head with a newest card, or a row with cards, says the session has cards.
  let has_cards = case head, row {
    Some(head), _ if head.newest_card_at != None -> True
    _, Some(row) -> row.cards != []
    _, _ -> False
  }

  // A new count means something only beside a mark, and without one it is zero.
  let new_cards = case head {
    Some(insights_feed.Head(mark: Some(_), new_cards: Some(count), ..)) -> count
    _ -> 0
  }

  // A session with no head has no mark to be missing.
  let unmarked = case head {
    Some(head) -> option.is_none(head.mark)
    None -> False
  }

  // The first condition that holds is the class, in the contract's order.
  case
    needs_reader(needs),
    needs.run == Stopped,
    waits(head),
    new_cards > 0,
    has_cards && unmarked
  {
    True, _, _, _, _ -> Some(NeedsReader)
    _, True, _, _, _ -> Some(StoppedRun)
    _, _, True, _, _ -> Some(MayWait)
    _, _, _, True, _ -> Some(HasNew)
    _, _, _, _, True -> Some(Rest)
    _, _, _, _, _ -> None
  }
}

/// Whether a session has an open ask, an approval or a stuck strand.
fn needs_reader(needs: Needs) -> Bool {
  needs.asks != [] || needs.approvals > 0 || needs.stuck > 0
}

/// Whether the head says a card may be waiting on the reader.
fn waits(head: Option(Head)) -> Bool {
  case head {
    Some(insights_feed.Head(may_wait: insights_feed.WaitYes, ..)) -> True
    _ -> False
  }
}

/// What a session's card holds.
fn reading_of(
  context: Context,
  session: String,
  head: Option(Head),
  row: Option(Row),
) -> Reading {
  // A session with no head has never been read.
  let status = case head {
    Some(head) -> head.status
    None -> insights_feed.NotRead
  }

  // A held row wins, so a later failed read does not hide cards already read.
  case status, row {
    insights_feed.Off, _ -> NoInsights(InsightsOff)
    insights_feed.NotRead, None -> NoInsights(NotReadYet)
    _, Some(row) -> Cards(row)
    _, None -> unloaded(context, session)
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

/// Why a session has no card. A session that insights do not cover is never
/// "Nothing new", and neither is one whose needs were not checked.
fn reason_of(head: Option(Head), needs: Needs) -> Reason {
  case head {
    None -> NotReadYet
    Some(head) ->
      case head.status {
        insights_feed.Off -> InsightsOff
        insights_feed.NotRead -> NotReadYet
        insights_feed.Current | insights_feed.Behind ->
          quiet_reason(head, needs)
        insights_feed.Working
        | insights_feed.NoRoute
        | insights_feed.Consent
        | insights_feed.Budget
        | insights_feed.Limit
        | insights_feed.Failed
        | insights_feed.TooLarge -> Unavailable(head.status)
      }
  }
}

/// The reason for a session that insights cover and that has no card.
fn quiet_reason(head: Head, needs: Needs) -> Reason {
  case needs.check, head.mark, head.open_rows + head.gaps {
    NotChecked, _, _ -> NeedsNotChecked
    Checked, None, _ -> NoCards
    Checked, Some(_), 0 -> NothingNew
    Checked, Some(_), _ -> OpenItems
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

/// Whether insights cover the session.
fn covered(head: Head) -> Bool {
  case head.status {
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

/// The page's title from the heads of its sessions. Only a head with a mark has
/// a count that is added.
fn title_of(heads: List(Head)) -> Title {
  let marked = list.filter(heads, fn(head) { option.is_some(head.mark) })
  let count =
    list.fold(marked, 0, fn(sum, head) {
      sum + option.unwrap(head.new_cards, 0)
    })
  let times =
    list.unique(
      list.filter_map(marked, fn(head) {
        option.to_result(head.mark, Nil) |> result_map_at
      }),
    )
  let unmarked =
    list.any(heads, fn(head) { covered(head) && option.is_none(head.mark) })

  // One shared mark time names it, and anything else is the general title.
  case times, unmarked {
    [], _ -> NotCaughtUp
    [at], False -> NewSince(count, at)
    _, _ -> NewSinceLast(count)
  }
}

/// The time of a mark.
fn result_map_at(mark: Result(Mark, Nil)) -> Result(Int, Nil) {
  case mark {
    Ok(mark) -> Ok(mark.at)
    Error(Nil) -> Error(Nil)
  }
}

// --- words ------------------------------------------------------------------

/// The page's title, in words.
///
/// ## Examples
///
/// ```gleam
/// assert rule.title_words(rule.NotCaughtUp) == "Not caught up yet"
/// ```
pub fn title_words(title: Title) -> String {
  case title {
    NotCaughtUp -> "Not caught up yet"
    NewSince(count:, at:) ->
      int.to_string(count) <> " new since " <> utc_words(at)
    NewSinceLast(count:) ->
      int.to_string(count) <> " new since you last caught up"
  }
}

/// A time as a weekday and the time of day in UTC, such as `Mon 18:00 UTC`. A
/// time is a fact of the records, and the page states the zone it uses.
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
  option.map(head.covers_to, fn(stamp) {
    "Covers up to " <> utc_words(stamp.at)
  })
}

/// How many records are newer than the cards cover. An exact count is "not
/// covered" and a lower bound is "at least". The value that was sent is
/// followed, because 135 and the note may disagree about which belongs to a
/// stopped status.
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
    insights_feed.Exact, 0 -> Some("Covers everything")
    insights_feed.Exact, _ -> Some(records <> " not covered")
    insights_feed.AtLeast, 0 -> None
    insights_feed.AtLeast, _ -> Some("at least " <> records)
  }
}

/// The count of new cards, or "Not caught up yet" when the head has no mark.
///
/// ## Examples
///
/// ```gleam
/// // a head with a mark and 8 new cards: "8 new"
/// ```
pub fn new_words(head: Head) -> String {
  case head.mark, head.new_cards {
    Some(_), Some(count) -> int.to_string(count) <> " new"
    _, _ -> "Not caught up yet"
  }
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

/// The reason a session has no card of its own, in words.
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
    OpenItems -> "Open items, none new"
    NoCards -> "No cards yet"
    Unavailable(status) -> status_words(status)
  }
}

/// A status that is not showing cards, in plain words.
fn status_words(status: Status) -> String {
  case status {
    insights_feed.Working -> "Insights are being written"
    insights_feed.NoRoute -> "No model is routed for insights"
    insights_feed.Consent -> "Insights need approval again"
    insights_feed.Budget -> "The insights budget is used up"
    insights_feed.Limit -> "The insights limit was reached"
    insights_feed.Failed -> "Insights failed"
    insights_feed.TooLarge -> "Too large to show"
    insights_feed.Current | insights_feed.Behind -> "Insights are current"
    insights_feed.Off -> "Insights off"
    insights_feed.NotRead -> "Not read yet"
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

  /// Another person's messages, told apart by principal.
  KeyTheirs(principal: String)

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

/// Whether a card is an open problem: a fact or a quote, or a line that is
/// called a blocker or a caveat.
///
/// ## Examples
///
/// ```gleam
/// // rule.is_open_problem(card) is true for a card with a fact source
/// ```
pub fn is_open_problem(card: Card) -> Bool {
  case card.source, card.kind {
    insights_feed.FromFact, _ | insights_feed.FromQuote, _ -> True
    _, insights_feed.Known(card.Blocker)
    | _, insights_feed.Known(card.Caveat)
    -> True
    _, _ -> False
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
      card.age == card.Before && !is_open_problem(card)
    })
  let lefts = list.map(row.left, fn(left) { #(left_key(row, left), left) })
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
    insights_feed.InPeople ->
      case card.by {
        Some(author) ->
          case author.from {
            insights_feed.FromReader -> KeyMine
            insights_feed.FromOther -> KeyTheirs(identity(author))
          }
        None -> KeyOther
      }
  }
}

/// What tells two people apart. It is never drawn.
fn identity(author: Author) -> String {
  case author.principal, author.name {
    Some(principal), _ -> principal
    None, Some(name) -> "name:" <> session_brief.untrusted_text(name)
    None, None -> "none"
  }
}

/// The group a left-out entry belongs to. A people entry names a principal, and
/// the reader's own principal is the reader's group.
fn left_key(row: Row, left: insights_feed.Left) -> GroupKey {
  case left.group, left.principal {
    insights_feed.InWaiting, _ -> KeyWaiting
    insights_feed.InWhere, _ -> KeyWhere
    insights_feed.InResults, _ -> KeyResults
    insights_feed.InChoices, _ -> KeyChoices
    insights_feed.InChanges, _ -> KeyChanges
    insights_feed.InCounted, _ -> KeyCounted
    insights_feed.InOther, _ -> KeyOther
    insights_feed.InPeople, None -> KeyMine
    insights_feed.InPeople, Some(principal) ->
      case reader_principal(row, principal) {
        True -> KeyMine
        False -> KeyTheirs(principal)
      }
  }
}

/// Whether a principal wrote one of the row's cards as the reader.
fn reader_principal(row: Row, principal: String) -> Bool {
  list.any(row.cards, fn(card) {
    case card.by {
      Some(insights_feed.Author(
        from: insights_feed.FromReader,
        principal: Some(found),
        ..,
      )) -> found == principal
      _ -> False
    }
  })
}

/// The keys of the groups present, in the contract's order. Other people's
/// groups come in the order the cards first name them.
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
    list.filter([KeyCounted, KeyOther], fn(key) { list.contains(present, key) }),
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
/// number that tells two of one name apart come from their cards.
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
    KeyTheirs(principal:) ->
      card.group_title(card.FromMessages(person_of(row, principal)))
  }
}

/// Another person as the shared group title wants them.
fn person_of(row: Row, principal: String) -> card.Sender {
  let authors =
    list.filter_map(row.cards, fn(card) {
      case card.by {
        Some(author) ->
          case identity(author) == principal {
            True -> Ok(author)
            False -> Error(Nil)
          }
        None -> Error(Nil)
      }
    })

  // The first card of the principal names them, and a left-out entry alone
  // does not, so such a group is titled by a plain word.
  case authors {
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
    1 -> cards <> ", 1 of them an open problem."
    open -> cards <> ", " <> int.to_string(open) <> " of them open problems."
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
    /// How many open problems the replies left out, from the rows' left-out
    /// entries.
    left_out: Int,
  )
}

/// The strip's lines. Each model-written line comes from a card that was
/// delivered, so it opens a card that is drawn. A waiting line says the quote
/// and never the model's words. Newer lines come first.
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
    left_out: list.fold(plan.cards, 0, fn(sum, session) {
      case session.reading {
        Cards(row) ->
          sum + list.fold(row.left, 0, fn(open, left) { open + left.open })
        Loading | ReadFailed | NoInsights(_) -> sum
      }
    }),
  )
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

/// The sessions "Mark all caught up" marks and the ones it skips. It covers
/// every complete row with a `mark_to`, whether a filter shows it or not. A row
/// that lost a card or an entry is skipped, because a press would cover
/// something that was never shown.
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
        reason: other_skip(other.reason),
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

/// A session with a card is marked or skipped with its reason.
fn marking_of(session: Session) -> Result(Marking, Skipped) {
  let skip = fn(reason) {
    Error(Skipped(
      session: session.known.session,
      name: session.known.name,
      reason:,
    ))
  }

  // Only a complete row with a point to mark to is marked. Any other reading is
  // skipped, and its reason says why.
  case session.reading {
    NoInsights(reason) -> skip(reason_words(reason))
    Loading -> skip("Cards were not loaded")
    ReadFailed -> skip("The cards could not be read")
    Cards(row) ->
      case row.completeness, row.mark_to {
        insights_feed.Incomplete, _ -> skip("Some cards could not be read")
        insights_feed.Complete, None -> skip("Nothing can be marked yet")
        insights_feed.Complete, Some(mark_to) ->
          Ok(Marking(
            session: session.known.session,
            name: session.known.name,
            mark_to:,
            view: row.view,
          ))
      }
  }
}

/// Why a session in the row of others is skipped. Their cards are never loaded.
fn other_skip(reason: Reason) -> String {
  case reason {
    InsightsOff | NotReadYet | Unavailable(_) -> reason_words(reason)
    NothingNew | NeedsNotChecked | OpenItems | NoCards ->
      "Cards were not loaded"
  }
}
