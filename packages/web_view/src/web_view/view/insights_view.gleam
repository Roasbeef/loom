//// Draws the Insights page: the sessions that have something to show as tinted
//// cards in columns, the sessions that do not as one section of reasons, and the
//// page's own controls (docs/design-notes/session-insights.md, section 9.1).
////
//// The page keeps a small state of its own: which session the filter shows, the
//// one card that is open, whether Open now is on, how much of each Open now list
//// is shown, the mark each card is being saved with, the cards whose save failed,
//// the confirmation that is asking and the folds that are open. `update` is a
//// pure function of the page, that state and one message. It sends nothing: it
//// returns a typed `Event` for what must leave the page, and nothing is stored
//// here. The host answers each mark event once with `SaveAnswered`. The page has
//// no control and no handler that sends that message. The tag at the start of
//// one of Loom's own Open now lines is `record_tag`, in the colour of the same tag
//// on a card.
////
//// ## Flow
////
//// `view` → `settled` → `header` → `strip_view` → `confirm_view` → `cards` →
//// `session_card` → `block_view` → `card_view` → `tab` → `tab_head`
////
//// 1. `settled` is the one function that makes a state fit a page. The filter of
////    a session that is gone is "All sessions", and an open card that is gone or
////    hidden is closed. `view` and `update` both use it, so what is drawn and what
////    a message acts on never differ.
//// 2. `header` is the title, the filter, the Open now button and "Mark all caught
////    up". `strip_view` is Open now, drawn only when it is on and no filter is
////    chosen.
//// 3. `cards` draws each session's own card through `session_card`: its head, what
////    needs the reader (Loom's own records, as text and links), and the row's
////    groups through `block_view`. `others` draws the sessions that have no card,
////    each with its reason.
//// 4. `card_view` draws one card. Opening it shows its sources and the three
////    marks. Nothing here decides anything: an ask's options are plain text, and
////    the only controls that leave the page are the two links, "Open the ask" and
////    "Open the session".
//// 5. `tab` is the session page's Insights tab. It draws the one session's card in
////    a column: `tab_head`, with its count and "Mark caught up to", then the same
////    asks, stops and groups without the links that leave the page, or `tab_empty`,
////    the sentence for why the session has no card.
////
//// ## What is session text
////
//// Names, workspaces, cards, quotes, asks and source records are session text.
//// Each is drawn as a text node, and none is an attribute, a class or a key. A
//// card's id and a session's id are checked ids, and are only ever a key or a
//// message's field.
////
//// ## Keys
////
//// Every list whose items have handlers or can change order is a keyed list. A
//// key is made only from fixed words, checked ids and places in a list, joined with
//// `/` (`card/<session>/<card>`, `group/people/<place>`, `filter/all`), so it never
//// holds a name, a principal or a tab. A key
//// need only be unique among its siblings. `element.to_string` does not show a
//// key, so the tests read the keys from the tree itself.

import core/json.{type JsonValue}
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import lustre/attribute.{type Attribute}
import lustre/element.{type Element}
import lustre/element/html
import lustre/element/keyed
import lustre/event
import lustre/server_component
import session_view/insight/open_now
import web_view/insights_feed.{type Card, type LineMark, type Row, type Sources}
import web_view/insights_rule as rule
import web_view/listing
import web_view/session_brief

/// Which sessions the page shows.
pub type Filter {
  AllSessions
  OneSession(session: String)
}

/// Whether the page's own links to an ask and to a session are drawn. The feed
/// across sessions draws them. A session's own tab is already on that session's
/// page, where the rail and the dock hold the ask and the approvals, so it draws
/// none: a link that went nowhere would be a control that did nothing.
pub type Links {
  Linked
  Unlinked
}

/// Whether the Open now strip is on. It starts off at every width.
pub type Now {
  NowOff
  NowOn
}

/// How much of a model-written Open now list is shown.
pub type Shown {
  FirstThree
  Every
}

/// Which Open now list a "Show all" opens.
pub type Which {
  WaitingList
  ProblemList
}

/// Whether the confirmation of "Mark all caught up" is open. It holds the list it
/// was opened with, so what is confirmed is what was shown, whatever data has
/// arrived since.
pub type Confirm {
  NotAsking
  Asking(offered: rule.Confirmation)
}

/// The page's own state.
pub type State {
  State(
    filter: Filter,
    /// The one session shown alone, full width, with its groups in columns. It
    /// wins over the filter while it is set, and `settled` clears it when the
    /// session no longer has a column to show.
    expanded: Option(String),
    /// The one open card, anywhere on the page.
    open_card: Option(rule.CardKey),
    /// The one open session of the row of others.
    open_other: Option(String),
    now: Now,
    waiting: Shown,
    problems: Shown,
    /// The mark each card is being saved with. A card has at most one, drawn at
    /// once and held until the host answers it, and a cleared mark is `None`,
    /// which hides the mark the daemon sent. An answer removes it, and so an old
    /// mark can never come back.
    marks: Dict(rule.CardKey, Option(LineMark)),
    /// The cards whose last save failed, until the next press on the card.
    failed: Set(rule.CardKey),
    confirm: Confirm,
    /// The sessions whose fold of older cards is open.
    folds: Set(String),
    /// The time the page reads its times against, in milliseconds. It decides
    /// whether a time says a weekday or a date.
    clock: Int,
    /// The words of each card whose records were asked for and refused, kept
    /// until the card closes so that the card says why it has no records and the
    /// next open asks again.
    refused: Dict(rule.CardKey, String),
  )
}

/// What the page draws from: the plan, and the source records that were read
/// for each card that was opened.
pub type Page {
  Page(plan: rule.Plan, sources: Dict(rule.CardKey, Sources))
}

/// Each thing a person can do on the page.
pub type Message {
  FilterChosen(Filter)

  /// The expand control of a session's column: the session fills the feed's area.
  SessionExpanded(String)

  /// The collapse control, or Escape: the feed shows its columns again.
  SessionCollapsed

  CardToggled(rule.CardKey)
  CardMarked(rule.CardKey, LineMark)

  /// The host's answer to the one save of a card. Only the host sends it. The
  /// page draws no control that makes it, and a browser has no handler to reach
  /// it, so the answer to a save cannot come from the page's own reader.
  SaveAnswered(rule.CardKey, Answer)
  NowToggled
  ListExpanded(Which)
  LineOpened(rule.CardKey)
  OtherToggled(String)
  FoldToggled(String)
  MarkAllAsked
  MarkAllCancelled
  MarkAllConfirmed(List(rule.Marking))

  /// The session tab's "Mark caught up to": it carries the marks it was drawn
  /// with and asks for no confirmation, because it marks the one session whose
  /// page it is on, up to the point the button names.
  CaughtUpPressed(List(rule.Marking))
  AskOpened(String)
  SessionOpened(String)

  /// The owner asks to turn insights on for this session. The page reads the
  /// recipient first and asks for approval; nothing is turned on yet.
  TurnOnAsked

  /// The owner approved the recipient the page showed. It carries nothing: the
  /// recipient is the one `Approving` holds.
  TurnOnApproved

  /// The owner backed out of the approval, or dismissed a refusal.
  TurnOnCancelled

  /// The owner turned insights off for this session from the header's menu.
  TurnOffPressed

  /// The owner chose "Delete insights…" from the header's menu. It opens the
  /// confirmation and deletes nothing.
  DeleteAsked

  /// The owner confirmed the deletion the confirmation described.
  DeleteConfirmed

  /// The owner backed out of the confirmation, or dismissed a refusal.
  DeleteCancelled
}

/// Whether the tab may switch insights for this session, and where a switch is.
/// Only the owner's page holds the capability, so every other page is `Unowned`
/// and draws none of the controls.
pub type Control {
  /// No capability: the page is not the owner's, or the daemon has the
  /// development flag off. The tab draws no switch control.
  Unowned

  /// The owner's tab with nothing in progress.
  Resting

  /// The recipient is being read.
  Reading

  /// The daemon named the recipient that insights would send this session's text
  /// to, in the words it wrote, and the owner has not approved it yet. The
  /// recipient is the daemon's own object, kept as it came so that approving
  /// returns it exactly.
  Approving(recipient: JsonValue, words: String, ask: Ask)

  /// A switch is waiting for the daemon's answer.
  Turning

  /// The daemon refused, or no model is routed, in these words.
  Stopped(words: String)

  /// The owner chose "Delete insights…" and the confirmation says what would be
  /// removed. Nothing is deleted until it is confirmed.
  Confirming

  /// The deletion was confirmed and waits for the daemon's answer.
  Deleting

  /// The daemon refused the deletion, in these words. Nothing was removed, or the
  /// owner may press again to finish what a refusal left.
  DeleteStopped(words: String)
}

/// Whether the approval is the first one shown or follows a route that changed
/// after the owner saw the first.
pub type Ask {
  FirstAsk
  AskedAgain
}

/// How a save of a card's mark ended. A reply that never came is `Failed`.
pub type Answer {
  Saved
  Failed
}

/// A reader's mark on one card, with the view of the row that the card came
/// from. A mark of `None` clears it.
pub type MarkChange {
  MarkChange(
    session: String,
    card: String,
    view: String,
    mark: Option(LineMark),
  )
}

/// What leaves the page. A press of "Mark all caught up" carries the marks and
/// views that were offered, a card's mark carries its row's view, and Open now's
/// setting is sent so that whoever hosts the page can remember it. In this slice
/// nothing is stored.
pub type Event {
  CaughtUp(marks: List(rule.Marking))
  CardMarkChanged(change: MarkChange)
  NowRemembered(now: Now)
  AskRequested(session: String)
  SessionRequested(session: String)
}

/// What a key press may mark: a plain one, one with a modifier held (Shift,
/// Control, Alt or Meta, and never Caps Lock), or one that is repeating.
pub type Modifier {
  NoModifier
  Modified
  Repeating
}

/// Where a key was pressed.
pub type Target {
  NotText
  InText
}

/// A key press, as far as the marks care.
pub type Press {
  Press(key: String, modifier: Modifier, target: Target)
}

/// Whether a control is on, for the attribute that says so.
type Mood {
  Chosen
  Unchosen
}

/// Where a card is on a page.
type Placed {
  InGroup
  InFold
  Absent
}

/// One choice of the filter: what it chooses, the word its key is made from, the
/// value its menu option sends, which is made only of a fixed word and a checked
/// id, and the words it says.
type Choice {
  Choice(
    filter: Filter,
    key: String,
    value: String,
    words: String,
    /// What a chip says in quiet words beside the name, or nothing.
    detail: String,
  )
}

/// The fields of a key press that the page asks the browser for. They are exactly
/// the ones `key_decoder` reads.
pub const key_fields = [
  "key",
  "shiftKey",
  "ctrlKey",
  "altKey",
  "metaKey",
  "repeat",
  "target.tagName",
]

/// The page when it opens: every session, no card open, Open now off, and times
/// read against no clock, so every time is a weekday.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.initial().now == insights_view.NowOff
/// ```
pub fn initial() -> State {
  State(
    filter: AllSessions,
    expanded: None,
    open_card: None,
    open_other: None,
    now: NowOff,
    waiting: FirstThree,
    problems: FirstThree,
    marks: dict.new(),
    failed: set.new(),
    confirm: NotAsking,
    folds: set.new(),
    clock: 0,
    refused: dict.new(),
  )
}

/// The page's first state when the host remembered Open now's setting and knows
/// the time.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.start(insights_view.NowOn, 0).now == insights_view.NowOn
/// ```
pub fn start(now: Now, clock: Int) -> State {
  State(..initial(), now:, clock:)
}

/// The source records read for cards, by card.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.sources_by_key([]) == dict.new()
/// ```
pub fn sources_by_key(read: List(Sources)) -> Dict(rule.CardKey, Sources) {
  dict.from_list(
    list.map(read, fn(sources) {
      #(rule.CardKey(sources.session, sources.id), sources)
    }),
  )
}

/// The reader's mark on a card, as it is drawn: the one being saved, which may be
/// a clear, else the one the data holds. The keys, the buttons and `update` all
/// read the mark through this function.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.mark_of(insights_view.initial(), key, None) == None
/// ```
pub fn mark_of(
  state: State,
  key: rule.CardKey,
  sent: Option(LineMark),
) -> Option(LineMark) {
  case dict.get(state.marks, key) {
    Ok(saving) -> saving
    Error(Nil) -> sent
  }
}

/// Whether a card's mark controls work: they do not while a save of its mark
/// waits for its answer. The view draws them disabled, the keys do nothing and
/// `update` changes nothing, all from this one answer.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.controls_work(insights_view.initial(), key)
/// ```
pub fn controls_work(state: State, key: rule.CardKey) -> Bool {
  !dict.has_key(state.marks, key)
}

// --- what a state may hold on a page ----------------------------------------

/// Makes a state fit a page. A filter for a session that is gone shows every
/// session, an open card that is not drawn is closed, and so is an open session
/// of the others that the filter hides or the page no longer has. A fold of a
/// session that is gone is forgotten. Data that arrives never moves anything the
/// reader is using.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.settled(page, state).filter is AllSessions for a gone session
/// ```
pub fn settled(page: Page, state: State) -> State {
  let known = known_sessions(page.plan)

  // A filter that names a session the page no longer lists shows every session.
  let filter = case state.filter {
    AllSessions -> AllSessions
    OneSession(session) ->
      case list.contains(known, session) {
        True -> state.filter
        False -> AllSessions
      }
  }

  // A session shown alone that no longer has a column falls back to the board,
  // and a fold of a session that is gone is forgotten.
  let state =
    State(
      ..state,
      filter:,
      expanded: case state.expanded {
        Some(session) ->
          case list.contains(column_ids(page.plan), session) {
            True -> Some(session)
            False -> None
          }
        None -> None
      },
      folds: set.filter(state.folds, fn(session) {
        list.contains(known, session)
      }),
    )
  let drawn = drawn_cards(page, state)

  State(
    ..state,
    open_card: case state.open_card {
      Some(key) ->
        case list.contains(drawn, key) {
          True -> Some(key)
          False -> None
        }
      None -> None
    },
    open_other: case state.open_other {
      Some(session) ->
        case list.contains(drawn_others(page, state), session) {
          True -> Some(session)
          False -> None
        }
      None -> None
    },
  )
}

/// Every session the page lists, with a card or without.
fn known_sessions(plan: rule.Plan) -> List(String) {
  list.append(
    list.map(plan.cards, fn(session) { session.known.session }),
    list.map(plan.others, fn(other) { other.known.session }),
  )
}

/// Whether the page shows a session now: the one that is expanded, when there is
/// one, and otherwise the sessions the filter shows.
fn shown(state: State, session: String) -> Bool {
  case state.expanded, state.filter {
    Some(only), _ -> only == session
    None, AllSessions -> True
    None, OneSession(only) -> only == session
  }
}

/// A session with a card whose body holds nothing to draw: it needs the reader or
/// stopped, and has no cards. It is a row of the other sessions, with its need
/// beside its name, and not a column.
fn quiet_card(session: rule.Session) -> Bool {
  case session.reading {
    rule.NoInsights(_) -> True
    rule.Cards(_) | rule.Loading | rule.ReadFailed -> False
  }
}

/// The sessions drawn as columns, in the plan's order.
fn columns(plan: rule.Plan) -> List(rule.Session) {
  list.filter(plan.cards, fn(session) { !quiet_card(session) })
}

/// The sessions that can be expanded: those with a column.
fn column_ids(plan: rule.Plan) -> List(String) {
  list.map(columns(plan), fn(session) { session.known.session })
}

/// One row of the strip of other sessions: a session with no card, or a card
/// with nothing to draw but what it needs.
type Quiet {
  Quiet(
    known: rule.Known,
    needs: rule.Needs,
    facts: rule.Facts,
    reason: rule.Reason,
  )
}

/// The rows of the strip: the sessions that need the reader first, then the
/// rest in the plan's order.
fn quiet_rows(plan: rule.Plan) -> List(Quiet) {
  let needy =
    plan.cards
    |> list.filter(quiet_card)
    |> list.map(fn(session) {
      Quiet(session.known, session.needs, session.facts, session.reason)
    })
  let rest =
    list.map(plan.others, fn(other) {
      Quiet(other.known, other.needs, other.facts, other.reason)
    })

  list.append(needy, rest)
}

/// The cards the page draws under this filter and these folds: the cards of each
/// shown session's groups, and those of its fold while the fold is open.
fn drawn_cards(page: Page, state: State) -> List(rule.CardKey) {
  list.flat_map(page.plan.cards, fn(session) {
    let id = session.known.session

    // A session the filter hides draws nothing, and one that shows no row draws
    // no card.
    case shown(state, id), session.reading {
      True, rule.Cards(row) -> {
        let layout = rule.layout(row)
        let grouped = list.flat_map(layout.blocks, fn(block) { block.cards })

        // The cards of a fold are drawn only while the fold is open.
        let folded = case set.contains(state.folds, id) {
          True -> layout.before
          False -> []
        }

        list.map(list.append(grouped, folded), fn(card) {
          rule.CardKey(id, card.id)
        })
      }
      True, rule.Loading
      | True, rule.ReadFailed
      | True, rule.NoInsights(_)
      | False, _
      -> []
    }
  })
}

/// The sessions of the row of others that the filter shows.
fn drawn_others(page: Page, state: State) -> List(String) {
  quiet_rows(page.plan)
  |> list.map(fn(row) { row.known.session })
  |> list.filter(shown(state, _))
}

/// Where a card is on the page, whatever the filter and the folds say.
fn placed(page: Page, key: rule.CardKey) -> Placed {
  let found =
    list.find(page.plan.cards, fn(session) {
      session.known.session == key.session
    })

  // Only a session that shows its row has cards on the page.
  case found {
    Ok(rule.Session(reading: rule.Cards(row), ..)) -> {
      let layout = rule.layout(row)
      let in_group =
        list.any(layout.blocks, fn(block) {
          list.any(block.cards, fn(card) { card.id == key.card })
        })

      // A card is in a group, or in the fold of cards from before the mark.
      case in_group, list.any(layout.before, fn(card) { card.id == key.card }) {
        True, _ -> InGroup
        False, True -> InFold
        False, False -> Absent
      }
    }
    Ok(_) | Error(Nil) -> Absent
  }
}

/// The row and the card that a mark is for, when the card is drawn, takes marks
/// and has a row with a view.
fn markable(
  page: Page,
  state: State,
  key: rule.CardKey,
) -> Result(#(Row, Card), Nil) {
  let session =
    list.find(page.plan.cards, fn(session) {
      session.known.session == key.session
    })

  // A mark needs a card that is drawn, whose row has a view, and that takes marks.
  case session, list.contains(drawn_cards(page, state), key) {
    Ok(rule.Session(reading: rule.Cards(row), ..)), True ->
      case list.find(row.cards, fn(card) { card.id == key.card }), row.view {
        Ok(card), view if view != "" ->
          case rule.takes_marks(card) {
            True -> Ok(#(row, card))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
}

// --- update -----------------------------------------------------------------

/// Moves the page by one message. A mark, a filter or a fold changes this state,
/// and the events that leave the page are typed. A confirmation returns the one
/// event that writes, and only while it is asking, and with the list it was
/// opened with.
///
/// ## Examples
///
/// ```gleam
/// let #(state, event) = insights_view.update(page, insights_view.initial(), insights_view.NowToggled)
/// assert state.now == insights_view.NowOn
/// ```
pub fn update(
  page: Page,
  state: State,
  message: Message,
) -> #(State, Option(Event)) {
  let #(next, event) = apply(page, settled(page, state), message)

  #(settled(page, next), event)
}

/// One message against a state that already fits the page.
fn apply(
  page: Page,
  state: State,
  message: Message,
) -> #(State, Option(Event)) {
  // Each message is one thing a person can do, and the events it returns are the
  // only things that leave the page.
  case message {
    FilterChosen(filter) -> filtered(page, state, filter)
    SessionExpanded(session) -> #(expand(page, state, session), None)
    SessionCollapsed -> #(State(..state, expanded: None), None)
    CardToggled(key) -> #(
      State(..state, open_card: toggled(state.open_card, key)),
      None,
    )
    CardMarked(key, mark) -> marked(page, state, key, mark)
    SaveAnswered(key, answer) -> answered(page, state, key, answer)
    NowToggled -> {
      let now = flipped(state.now)

      #(State(..state, now:), Some(NowRemembered(now)))
    }
    ListExpanded(WaitingList) -> #(State(..state, waiting: Every), None)
    ListExpanded(ProblemList) -> #(State(..state, problems: Every), None)
    LineOpened(key) -> opened(page, state, key)
    OtherToggled(session) -> #(
      State(..state, open_other: toggled(state.open_other, session)),
      None,
    )
    FoldToggled(session) -> #(
      State(..state, folds: folded(state.folds, session)),
      None,
    )
    MarkAllAsked -> asked(page, state)
    MarkAllCancelled -> #(State(..state, confirm: NotAsking), None)
    MarkAllConfirmed(marks) -> confirmed(state, marks)
    CaughtUpPressed(marks) -> pressed_caught_up(page, state, marks)
    AskOpened(session) -> #(state, Some(AskRequested(session)))
    SessionOpened(session) -> #(state, Some(SessionRequested(session)))

    // The switch messages change the pane's control, which `insights_pane` holds,
    // and never this state.
    TurnOnAsked
    | TurnOnApproved
    | TurnOnCancelled
    | TurnOffPressed
    | DeleteAsked
    | DeleteConfirmed
    | DeleteCancelled -> #(state, None)
  }
}

/// Shows one session alone. A session that has no column on the page changes
/// nothing, so a press made just before new data arrived never opens a session
/// that is not there. The card that was open stays open only if it is the
/// session's own.
fn expand(page: Page, state: State, session: String) -> State {
  case list.contains(column_ids(page.plan), session) {
    True -> State(..state, expanded: Some(session), open_other: None)
    False -> state
  }
}

/// An open item that is pressed again closes, and any other replaces it.
fn toggled(open: Option(a), item: a) -> Option(a) {
  case open == Some(item) {
    True -> None
    False -> Some(item)
  }
}

/// A filter chosen by a press or by the phone's menu. A session the page does not
/// list changes nothing, so a choice made just before new data arrived never
/// moves the reader somewhere else.
fn filtered(
  page: Page,
  state: State,
  filter: Filter,
) -> #(State, Option(Event)) {
  case filter {
    AllSessions -> #(
      State(..state, filter:, expanded: None, open_other: None),
      None,
    )
    OneSession(session) ->
      case list.contains(known_sessions(page.plan), session) {
        True -> #(
          State(..state, filter:, expanded: None, open_other: None),
          None,
        )
        False -> #(state, None)
      }
  }
}

/// A mark on a card that is drawn and takes marks. Pressing the mark that is held,
/// whether it came from this page or from the daemon, clears it. The mark is
/// drawn at once and held as the card's one save until the host answers. A card
/// that is gone, takes no marks, has no view or is saving a mark changes nothing
/// and sends nothing.
fn marked(
  page: Page,
  state: State,
  key: rule.CardKey,
  mark: LineMark,
) -> #(State, Option(Event)) {
  // A card that cannot be marked, or whose controls do not work, changes nothing.
  case markable(page, state, key), controls_work(state, key) {
    Error(Nil), _ | Ok(_), False -> #(state, None)
    Ok(#(row, card)), True -> {
      // The held mark pressed again is a clear, and any other press sets it.
      let next = case mark_of(state, key, card.mark) == Some(mark) {
        True -> None
        False -> Some(mark)
      }

      let change =
        MarkChange(
          session: key.session,
          card: key.card,
          view: row.view,
          mark: next,
        )

      #(
        State(
          ..state,
          marks: dict.insert(state.marks, key, next),
          failed: set.delete(state.failed, key),
        ),
        Some(CardMarkChanged(change)),
      )
    }
  }
}

/// The host's answer to a card's save. It removes the mark that was being saved,
/// so the card draws the data's mark again, and a failed save also leaves the
/// card saying so until the next press. A failure is said only when the
/// card is still on the page. An answer for a card with no save waiting does nothing.
fn answered(
  page: Page,
  state: State,
  key: rule.CardKey,
  answer: Answer,
) -> #(State, Option(Event)) {
  // An answer for a card with no save waiting changes nothing. Any other answer
  // removes that card's save.
  case controls_work(state, key) {
    True -> #(state, None)
    False -> {
      let marks = dict.delete(state.marks, key)

      // A failed save is said only on a card that is still on the page, because
      // a later card can have the same id.
      case answer, placed(page, key) {
        Saved, _ | Failed, Absent -> #(State(..state, marks:), None)
        Failed, InGroup | Failed, InFold -> #(
          State(..state, marks:, failed: set.insert(state.failed, key)),
          None,
        )
      }
    }
  }
}

/// Open now's other state.
fn flipped(now: Now) -> Now {
  case now {
    NowOff -> NowOn
    NowOn -> NowOff
  }
}

/// Opens a card from an Open now line, and opens its fold first when it is in one.
fn opened(
  page: Page,
  state: State,
  key: rule.CardKey,
) -> #(State, Option(Event)) {
  case placed(page, key) {
    InGroup -> #(State(..state, open_card: Some(key)), None)
    InFold -> #(
      State(
        ..state,
        open_card: Some(key),
        folds: set.insert(state.folds, key.session),
      ),
      None,
    )
    Absent -> #(state, None)
  }
}

/// A fold's other state.
fn folded(folds: Set(String), session: String) -> Set(String) {
  case set.contains(folds, session) {
    True -> set.delete(folds, session)
    False -> set.insert(folds, session)
  }
}

/// Opens the confirmation with the list the page offers now. When no session can
/// be marked there is nothing to confirm.
fn asked(page: Page, state: State) -> #(State, Option(Event)) {
  let offered = rule.confirmation(page.plan)

  // With no session to mark, the confirmation does not open.
  case offered.marks {
    [] -> #(state, None)
    [_, ..] -> #(State(..state, confirm: Asking(offered)), None)
  }
}

/// A confirmation that was asked for sends the marks it was opened with, once.
/// The buttons carry the list they were drawn with, and a list that is not the
/// one held sends nothing.
fn confirmed(
  state: State,
  marks: List(rule.Marking),
) -> #(State, Option(Event)) {
  case state.confirm {
    Asking(offered) ->
      case offered.marks == marks {
        True -> #(
          State(..state, confirm: NotAsking),
          Some(CaughtUp(offered.marks)),
        )
        False -> #(state, None)
      }
    NotAsking -> #(state, None)
  }
}

/// The tab's button sends the marks it was drawn with, once, and only while they
/// are the ones the page would offer now. A list that is not one of those sends
/// nothing, as a confirmation's buttons do.
fn pressed_caught_up(
  page: Page,
  state: State,
  marks: List(rule.Marking),
) -> #(State, Option(Event)) {
  case marks != [] && rule.confirmation(page.plan).marks == marks {
    True -> #(state, Some(CaughtUp(marks)))
    False -> #(state, None)
  }
}

// --- keys -------------------------------------------------------------------

/// What a key press does on a focused card: U, N and W mark it, unless a modifier
/// is held, the key is repeating or the press is in a text field. Caps Lock is
/// not a modifier, so a capital letter marks. Return and Space need no code: they
/// press the card's own button.
///
/// ## Examples
///
/// ```gleam
/// let press = insights_view.Press("u", insights_view.NoModifier, insights_view.NotText)
/// assert insights_view.key_message(key, press) == Some(insights_view.CardMarked(key, insights_feed.Useful))
/// ```
pub fn key_message(key: rule.CardKey, press: Press) -> Option(Message) {
  case press.modifier, press.target {
    Modified, _ | Repeating, _ | NoModifier, InText -> None
    NoModifier, NotText ->
      case string_lower(press.key) {
        "u" -> Some(CardMarked(key, insights_feed.Useful))
        "n" -> Some(CardMarked(key, insights_feed.Noise))
        "w" -> Some(CardMarked(key, insights_feed.Wrong))

        // Escape in a card collapses a session shown alone, and does nothing
        // when no session is. It rides the card's one handler, so a key press
        // is still one handler and one frame.
        "escape" -> Some(SessionCollapsed)
        _ -> None
      }
  }
}

/// A key in lower case.
fn string_lower(key: String) -> String {
  case key {
    "U" -> "u"
    "N" -> "n"
    "W" -> "w"
    "Escape" -> "escape"
    other -> other
  }
}

/// Reads a key press into a message for a card. The key is required. Each flag
/// and the target are read when they are there and are not held when they are
/// missing or null, and a value of another type is a refusal. A press that marks
/// nothing is a failure, so the event is dropped.
///
/// ## Examples
///
/// ```gleam
/// // decode.run(payload, insights_view.key_decoder(key)) is Ok(CardMarked(..)) for "u"
/// ```
pub fn key_decoder(key: rule.CardKey) -> decode.Decoder(Message) {
  use pressed <- decode.field("key", decode.string)
  use shift <- flag("shiftKey")
  use ctrl <- flag("ctrlKey")
  use alt <- flag("altKey")
  use meta <- flag("metaKey")
  use repeat <- flag("repeat")
  use tag <- decode.optional_field(
    "target",
    "",
    decode.at(["tagName"], decode.string),
  )

  let press =
    Press(
      key: pressed,
      modifier: case shift || ctrl || alt || meta, repeat {
        True, _ -> Modified
        False, True -> Repeating
        False, False -> NoModifier
      },
      target: case tag {
        "INPUT" | "TEXTAREA" | "SELECT" -> InText
        _ -> NotText
      },
    )

  // A key that marks nothing is dropped, so the event is not sent at all.
  case key_message(key, press) {
    Some(message) -> decode.success(message)
    None -> decode.failure(NowToggled, "a key that marks nothing")
  }
}

/// A flag of the event that is false when it is missing or null.
fn flag(
  name: String,
  next: fn(Bool) -> decode.Decoder(a),
) -> decode.Decoder(a) {
  use held <- decode.optional_field(name, None, decode.optional(decode.bool))

  next(option.unwrap(held, False))
}

/// The key handler of a card that takes marks: U, N and W, from the key and the
/// properties the press needs to be told from typing.
fn keys(key: rule.CardKey) -> Attribute(Message) {
  event.on("keydown", key_decoder(key))
  |> server_component.include(key_fields)
}

// --- the page ---------------------------------------------------------------

/// The page.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.view(Page(plan, dict.new()), insights_view.initial())
/// ```
pub fn view(page: Page, state: State) -> Element(Message) {
  let state = settled(page, state)
  let plan = page.plan
  let strip = rule.strip(plan)
  let confirmation = rule.confirmation(plan)

  html.section(
    [
      attribute.class("insights"),
      attribute.attribute("aria-labelledby", "insights-title"),
    ],
    [
      html.div([attribute.class("insights-body")], [
        header(plan, state, rule.strip_count(strip), confirmation.marks),
        strip_view(strip, state),
        confirm_view(state),
        cards(page, state),
        others(plan, state),
        empty(plan),
      ]),
    ],
  )
}

/// One session's insights as the session page's panel draws them
/// (docs/design-notes/session-insights.md, section 9.2): the same cards as the feed
/// in one column, under a head that says how fresh they are and offers "Mark caught
/// up to". The plan holds the one session the page is for. Its own card is drawn
/// when it has one, and otherwise the sentence for why it has none.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.tab(insights_view.Page(plan:, sources: dict.new()), insights_view.initial())
/// ```
pub fn tab(page: Page, state: State, control: Control) -> Element(Message) {
  let state = settled(page, state)

  // The session's own card when it has one, else the sentence for why it has none,
  // else a note that nothing was read.
  let body = case page.plan.cards, page.plan.others {
    [session, ..], _ -> tab_card(page, state, session, control)
    [], [other, ..] -> tab_empty(state, other, control)
    [], [] ->
      html.p([attribute.class("insights-note")], [
        html.text("This session's insights have not been read yet."),
      ])
  }

  // The section is the panel's pane: the node the page maps, so every handler
  // beneath it has the path `component.insights_prefix` names.
  html.section(
    [
      attribute.class("pane"),
      attribute.class("pane-insights"),
      attribute.class("insights"),
      attribute.class("insights-tab"),
      attribute.attribute("aria-label", "Insights"),
    ],
    [body],
  )
}

/// A session's own card in the tab: its head with the mark button, what needs the
/// reader from Loom's records, and the row's groups.
fn tab_card(
  page: Page,
  state: State,
  session: rule.Session,
  control: Control,
) -> Element(Message) {
  html.article([attribute.class("insights-session")], [
    tab_head(page, state, session, control),
    delete_view(control),
    needs_view(state, session.known, session.needs, Unlinked),
    stopped_view(session.known, session.needs, Unlinked),
    reading_view(page, state, session),
  ])
}

/// The tab's head: the state marker, name and workspace, then the state and
/// coverage, then the reasons, and last the count of new cards beside the button
/// that marks the session caught up.
fn tab_head(
  page: Page,
  state: State,
  session: rule.Session,
  control: Control,
) -> Element(Message) {
  let known = session.known

  html.header([attribute.class("insights-session-head")], [
    html.div([attribute.class("insights-session-title")], [
      marker(session.needs.run),
      html.h2([], [html.text(session_brief.untrusted_text(known.name))]),
      workspace_chip(known.workspace),
      html.span([attribute.class("insights-trial")], [html.text("Trial")]),
      menu_view(control),
    ]),
    parts_view(
      list.flatten([
        [Part(rule.state_words(state.clock, session.needs), StateWord)],
        coverage(state, session.facts),
      ]),
    ),
    notes_view(session),
    html.div([attribute.class("insights-tab-actions")], [
      count_view(session),
      since_view(state, session),
      catch_up_button(page, state),
      left_view(state, rule.mark_reach(session)),
    ]),
  ])
}

/// The workspace in the tab's head, as the session's own header writes it: the
/// last two directories behind an ellipsis (`listing.short_path`), with the whole
/// path as the title. The whole path is long enough to be cut to a few letters
/// beside the Trial chip and the menu button, which tells the reader nothing.
fn workspace_chip(workspace: session_brief.Untrusted) -> Element(Message) {
  let whole = session_brief.untrusted_text(workspace)

  html.span([attribute.class("insights-workspace"), attribute.title(whole)], [
    html.text("workspace " <> listing.short_path(whole)),
  ])
}

/// When the reader last caught up, drawn only for a session that has a mark.
fn since_view(state: State, session: rule.Session) -> Element(Message) {
  case session.facts.mark {
    Some(mark) ->
      html.span([attribute.class("insights-since")], [
        html.text("since " <> rule.clock_words(state.clock, mark.at)),
      ])
    None -> element.none()
  }
}

/// "Mark caught up to" the point the cards cover, or nothing when the session has
/// no point to mark to: it is already caught up, its cards were not all sent, or
/// every new card is newer than the point a press reaches, so a press would clear
/// none of them (`rule.confirmation` leaves such a session out of the marks).
fn catch_up_button(page: Page, state: State) -> Element(Message) {
  let marks = rule.confirmation(page.plan).marks

  // The button names the point the marks move to, and is absent when there is none.
  case marks {
    [one, ..] ->
      html.button(
        [
          attribute.class("insights-markall"),
          attribute.type_("button"),
          event.on_click(CaughtUpPressed(marks)),
        ],
        [
          html.text(
            "Mark caught up to "
            <> rule.clock_words(state.clock, one.mark_to.at),
          ),
        ],
      )
    [] -> element.none()
  }
}

/// What a press leaves new, in a sentence beside the count, when the brief has
/// not yet caught up with the newest cards.
fn left_view(state: State, reach: rule.MarkReach) -> Element(Message) {
  case rule.stays_new_words(state.clock, reach) {
    Some(words) ->
      html.p([attribute.class("insights-note insights-left")], [
        html.text(words),
      ])
    None -> element.none()
  }
}

/// A session with no card of its own: why it has none, in a sentence.
fn tab_empty(
  state: State,
  other: rule.Other,
  control: Control,
) -> Element(Message) {
  html.article([attribute.class("insights-session")], [
    html.header([attribute.class("insights-session-head")], [
      html.div([attribute.class("insights-session-title")], [
        marker(other.needs.run),
        html.h2([], [
          html.text(session_brief.untrusted_text(other.known.name)),
        ]),
      ]),
      other_detail(
        state,
        Quiet(other.known, other.needs, other.facts, other.reason),
        Unlinked,
        [Part(rule.state_words(state.clock, other.needs), StateWord)],
      ),
      empty_menu(other, control),
    ]),
    delete_view(control),
    html.section([attribute.class("insights-empty")], [
      html.h3([], [html.text(empty_heading(other))]),
      html.p([attribute.class("insights-note")], [
        html.text(reason_sentence(other)),
      ]),
      offer_view(other, control),
    ]),
  ])
}

/// The heading of a session with no card of its own. "Nothing new" says there
/// is nothing to read, which is untrue beside a count of newer records the cards
/// do not cover yet, so it says only that no new card has been written.
fn empty_heading(other: rule.Other) -> String {
  case other.reason, other.head {
    rule.NothingNew, Some(head) if head.newer_records > 0 -> "No new cards yet"
    _, _ -> rule.reason_words(other.reason)
  }
}

/// The menu of a session with no card. A session that is off or not read yet has
/// nothing to turn off, and its offer says how to turn it on; any other reason
/// is a session that is on, so the menu lets the owner turn it off.
fn empty_menu(other: rule.Other, control: Control) -> Element(Message) {
  case other.reason {
    rule.InsightsOff | rule.NotReadYet -> element.none()
    _ -> menu_view(control)
  }
}

/// The header's menu: "Turn off for this session" and "Delete insights…", for
/// the owner's tab. A button opens a list of items inside the `<loom-popover>`
/// that already toggles the home's account panel, so opening sends the server
/// nothing. The list is not marked `data-popover="panel"`, which is what makes
/// a press on an item close the list as well as send its message; Escape and a
/// press elsewhere close it too. Only an item sends a message, and only while
/// nothing else is in progress.
fn menu_view(control: Control) -> Element(Message) {
  case control {
    Unowned -> element.none()
    _ ->
      html.span([attribute.class("insights-menu")], [
        element.element("loom-popover", [], [
          html.button(
            [
              attribute.type_("button"),
              attribute.class("insights-menu-toggle"),
              attribute.attribute("data-popover", "toggle"),
              attribute.attribute("aria-haspopup", "true"),
              attribute.attribute("aria-expanded", "false"),
              attribute.attribute("aria-label", "Insights menu"),
            ],
            [html.text("Menu")],
          ),
          html.div([attribute.class("insights-menu-list")], [
            menu_item(control, "Turn off for this session", TurnOffPressed),
            menu_item(control, "Delete insights…", DeleteAsked),
          ]),
        ]),
      ])
  }
}

/// One item of the menu. It sends its message only from the resting control, so
/// a press during a switch or a deletion is a control that does nothing.
fn menu_item(
  control: Control,
  words: String,
  message: Message,
) -> Element(Message) {
  html.button(
    [
      attribute.type_("button"),
      attribute.class("insights-menu-item"),
      case control {
        Resting -> event.on_click(message)
        _ -> attribute.disabled(True)
      },
    ],
    [html.text(words)],
  )
}

/// What the owner sees of a deletion: the confirmation, which says what is
/// removed and what is not, then the wait, then the daemon's refusal in its own
/// words. Any other control draws nothing.
fn delete_view(control: Control) -> Element(Message) {
  case control {
    Confirming ->
      html.div(
        [
          attribute.class("insights-confirm"),
          attribute.attribute("role", "dialog"),
          attribute.attribute("aria-labelledby", "insights-delete-title"),
        ],
        [
          html.h2([attribute.id("insights-delete-title")], [
            html.text("Delete insights for this session?"),
          ]),
          html.p([], [html.text(delete_words)]),
          html.div([attribute.class("insights-actions")], [
            html.button(
              [
                attribute.type_("button"),
                attribute.class("insights-confirm-yes"),
                event.on_click(DeleteConfirmed),
              ],
              [html.text("Delete insights")],
            ),
            html.button(
              [
                attribute.type_("button"),
                attribute.class("insights-confirm-no"),
                event.on_click(DeleteCancelled),
              ],
              [html.text("Cancel")],
            ),
          ]),
        ],
      )
    Deleting ->
      html.div([attribute.class("insights-confirm")], [
        html.p([attribute.class("insights-note")], [html.text("Deleting.")]),
      ])
    DeleteStopped(words:) ->
      html.div([attribute.class("insights-confirm")], [
        html.p([attribute.class("insights-note insights-failed")], [
          html.text(words),
        ]),
        html.div([attribute.class("insights-actions")], [
          html.button(
            [
              attribute.type_("button"),
              attribute.class("insights-markall"),
              event.on_click(DeleteAsked),
            ],
            [html.text("Try again")],
          ),
          html.button(
            [
              attribute.type_("button"),
              attribute.class("insights-confirm-no"),
              event.on_click(DeleteCancelled),
            ],
            [html.text("Dismiss")],
          ),
        ]),
      ])
    Unowned | Resting | Reading | Approving(..) | Turning | Stopped(_) ->
      element.none()
  }
}

/// What the confirmation says is removed, and what is not.
pub const delete_words =
  "This removes the cards, the saved copy and every reader's marks for this session. The session's transcript is not changed. Insights stay off until the owner turns them on again."

/// What the owner may do about a session whose insights are not on: start the
/// offer, read the recipient, approve it, or read why the daemon refused. A
/// reason that is not "off", "not read yet" or "approve again" has no offer,
/// because turning on would not change why nothing is shown.
fn offer_view(other: rule.Other, control: Control) -> Element(Message) {
  // Only these three reasons are ones that turning insights on would change.
  let offered = case other.reason {
    rule.InsightsOff
    | rule.NotReadYet
    | rule.Unavailable(insights_feed.Consent) -> True
    _ -> False
  }

  // The switch is the owner's, and only an owner's tab holds a control.
  case offered, control {
    False, _ | _, Unowned -> element.none()
    True, Resting -> offer_button("Turn on insights for this session")
    True, Reading | True, Turning | True, Deleting ->
      html.p([attribute.class("insights-note")], [html.text("Working.")])

    // The deletion's own controls are drawn, and a turn-on would do nothing.
    True, Confirming | True, DeleteStopped(_) -> element.none()
    True, Approving(words:, ask:, ..) -> approval_view(words, ask)
    True, Stopped(words:) ->
      html.div([attribute.class("insights-offer")], [
        html.p([attribute.class("insights-note insights-failed")], [
          html.text(words),
        ]),
        offer_button("Try again"),
      ])
  }
}

/// The button that starts the offer.
fn offer_button(words: String) -> Element(Message) {
  html.button(
    [
      attribute.type_("button"),
      attribute.class("insights-markall"),
      event.on_click(TurnOnAsked),
    ],
    [html.text(words)],
  )
}

/// The approval: where this session's text would go, in the daemon's own words,
/// which name the recipient and the summarize model. Nothing is sent until the
/// owner presses the approving button.
fn approval_view(words: String, ask: Ask) -> Element(Message) {
  html.div([attribute.class("insights-offer")], [
    html.p([attribute.class("insights-note")], [
      html.text(case ask {
        FirstAsk -> "Insights would send this session's text to:"
        AskedAgain ->
          "The summarize route changed while you decided. Insights would now send this session's text to:"
      }),
    ]),
    html.p([attribute.class("insights-text")], [html.text(words)]),
    html.p([attribute.class("insights-note")], [
      html.text("Nothing is sent until you approve it."),
    ]),
    html.div([attribute.class("insights-actions")], [
      html.button(
        [
          attribute.type_("button"),
          attribute.class("insights-markall"),
          event.on_click(TurnOnApproved),
        ],
        [html.text("Approve and turn on")],
      ),
      html.button(
        [
          attribute.type_("button"),
          attribute.class("insights-confirm-no"),
          event.on_click(TurnOnCancelled),
        ],
        [html.text("Cancel")],
      ),
    ]),
  ])
}

/// What a reason means for the reader, in one sentence. Each is fixed text, and
/// none says why a model or a route refused beyond what the daemon reported.
fn reason_sentence(other: rule.Other) -> String {
  case other.reason {
    rule.InsightsOff ->
      "Insights are off for this session, so nothing from it has been sent to a model."
    rule.NotReadYet ->
      "Nothing has been read for this session yet. An old session that was never read has no insights."
    rule.Unavailable(insights_feed.NoRoute) ->
      "No summarize model is routed, so nothing is written for this session."
    rule.Unavailable(insights_feed.Consent) ->
      "This session's summarize route now goes to a recipient that was not approved for it. Nothing is sent until the owner approves it again."
    rule.Unavailable(insights_feed.TooLarge) ->
      "This session's insights are too large to show. The owner can delete the insights or read the transcript; opening the session does not help."
    rule.Unavailable(insights_feed.Working) -> catching_up_words(other)
    rule.Unavailable(insights_feed.Budget) ->
      "The limit set for this session was reached, so no more is written."
    rule.Unavailable(insights_feed.Limit) ->
      "The size limit for this session's insights was reached, so no more is written."
    rule.Unavailable(insights_feed.Failed) ->
      "The last attempt to write insights for this session failed."
    rule.CardsFailed ->
      "The cards could not be read. They are read again shortly."
    rule.RewoundSince ->
      "Not caught up yet: this session was rewound after you last caught up."
    _ -> ""
  }
}

/// The words for a session that is catching up: how many records are not yet
/// covered, when the head says.
fn catching_up_words(other: rule.Other) -> String {
  case other.head {
    Some(head) ->
      case head.newer_records {
        0 -> "Insights are being written for this session."
        count ->
          "Insights are being written. "
          <> plural(count, "record is", "records are")
          <> " not covered yet."
      }
    None -> "Insights are being written for this session."
  }
}

/// The headline and its sentence of counts, the block that says when the reader
/// last caught up and holds "Mark all caught up", and the filter row. The filter
/// row is not drawn while a session is shown alone, because the page then has no
/// board to filter.
fn header(
  plan: rule.Plan,
  state: State,
  lines: Int,
  marks: List(rule.Marking),
) -> Element(Message) {
  html.header([attribute.class("insights-head")], [
    html.div([attribute.class("insights-head-main")], [
      html.h1([attribute.id("insights-title")], [
        html.text(rule.headline_words(plan.title, state.clock)),
      ]),
      case rule.summary_words(plan) {
        "" -> element.none()
        words -> html.p([attribute.class("insights-sub")], [html.text(words)])
      },
    ]),
    caught_up(plan, state, marks),
    tools(plan, state, lines),
  ])
}

/// When the reader last caught up, and the button that moves the mark. With
/// nothing to mark the button is disabled, and one plain sentence beside it says
/// why. The sessions' own reasons are the button's title.
fn caught_up(
  plan: rule.Plan,
  state: State,
  marks: List(rule.Marking),
) -> Element(Message) {
  // With no mark in any session there is no time to show, and the box says so.
  let last = case rule.last_caught_up(plan) {
    Some(at) -> rule.clock_words(state.clock, at)
    None -> "Not yet"
  }

  html.div([attribute.class("insights-caught")], [
    html.div([attribute.class("insights-caught-last")], [
      html.p([attribute.class("insights-caught-label")], [
        html.text("Last caught up"),
      ]),
      html.p([attribute.class("insights-caught-time")], [html.text(last)]),
    ]),
    mark_all(plan, marks),
    why_nothing(plan, marks),
  ])
}

/// The filter and Open now, in one row.
fn tools(plan: rule.Plan, state: State, lines: Int) -> Element(Message) {
  case state.expanded {
    Some(_) -> element.none()
    None ->
      html.div([attribute.class("insights-tools")], [
        filter(plan, state),
        html.div([attribute.class("insights-main-controls")], [
          open_now_button(state, lines),
        ]),
      ])
  }
}

/// The words of the Open now button in each of its four states: off or on, with
/// every session shown or with a filter that hides the strip.
pub type OpenNowWords {
  OpenNowWords(
    /// The words drawn on the button. Only an open strip that a filter hides
    /// says so.
    visible: String,
    /// The button's help text.
    title: String,
    /// The button's name for a screen reader, with the number of lines.
    label: String,
  )
}

/// The one function that words the Open now button, so that what it shows, what
/// its help says and what a screen reader hears always match its state.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.open_now_words(insights_view.NowOff, insights_view.AllSessions, 9).visible == "Open now"
/// ```
pub fn open_now_words(now: Now, filter: Filter, lines: Int) -> OpenNowWords {
  // One line is singular, and any other number is plural.
  let how_many = case lines {
    1 -> "Open now, 1 line"
    _ -> "Open now, " <> int.to_string(lines) <> " lines"
  }

  // A filter hides the strip, so only a strip that is on can be hidden by one.
  case now, filter {
    NowOff, AllSessions ->
      OpenNowWords(
        visible: "Open now",
        title: "Shows what is open now, above the cards.",
        label: how_many <> ", off",
      )
    NowOn, AllSessions ->
      OpenNowWords(
        visible: "Open now",
        title: "Hides the Open now strip.",
        label: how_many <> ", on",
      )
    NowOff, OneSession(_) ->
      OpenNowWords(
        visible: "Open now",
        title: "Open now is off. It shows only for All sessions.",
        label: how_many <> ", off. It shows only for all sessions",
      )
    NowOn, OneSession(_) ->
      OpenNowWords(
        visible: "Open now, hidden by the filter",
        title: "A session filter is hiding Open now. Choose All sessions to see it.",
        label: how_many <> ", on, hidden by the filter",
      )
  }
}

/// The Open now button, worded by `open_now_words`.
fn open_now_button(state: State, lines: Int) -> Element(Message) {
  let words = open_now_words(state.now, state.filter, lines)

  html.button(
    [
      attribute.class("insights-now"),
      attribute.type_("button"),
      attribute.title(words.title),
      attribute.attribute("aria-label", words.label),
      pressed(case state.now {
        NowOn -> Chosen
        NowOff -> Unchosen
      }),
      event.on_click(NowToggled),
    ],
    [
      html.text(words.visible <> " "),
      html.span([attribute.class("insights-count")], [
        html.text(int.to_string(lines)),
      ]),
    ],
  )
}

/// "Mark all caught up", the page's main button. When no session can be marked it
/// is a plain disabled button whose title lists each session's reason, and the
/// sentence beside it (`why_nothing`) gives the one reason for all of them.
fn mark_all(plan: rule.Plan, marks: List(rule.Marking)) -> Element(Message) {
  case marks {
    [] ->
      html.button(
        [
          attribute.class("insights-markall"),
          attribute.type_("button"),
          attribute.disabled(True),
          attribute.title(rule.cannot_mark_words(plan)),
          attribute.attribute("aria-describedby", "insights-markall-why"),
        ],
        [html.text("Mark all caught up")],
      )
    [_, ..] ->
      html.button(
        [
          attribute.class("insights-markall"),
          attribute.type_("button"),
          event.on_click(MarkAllAsked),
        ],
        [html.text("Mark all caught up")],
      )
  }
}

/// Why nothing can be marked, in one sentence beside the button. It is drawn only
/// when no session can be marked.
fn why_nothing(plan: rule.Plan, marks: List(rule.Marking)) -> Element(Message) {
  case marks {
    [] ->
      html.p(
        [
          attribute.id("insights-markall-why"),
          attribute.class("insights-why"),
        ],
        [
          html.text(rule.mark_blocked_words(plan)),
          html.span([attribute.class("insights-sr")], [
            html.text(" " <> rule.cannot_mark_words(plan)),
          ]),
        ],
      )
    [_, ..] -> element.none()
  }
}

/// The empty element that moves the focus into the confirmation and back, and
/// brings an opened card into view (`web_client/insight_focus`). It holds no
/// text and no attribute but `hidden`, and sends the server nothing.
fn focus_marker() -> Element(Message) {
  element.element("loom-insight-focus", [attribute.hidden(True)], [])
}

/// The choices of the filter: "All sessions" first, then every session, cards and
/// others.
fn choices(plan: rule.Plan) -> List(Choice) {
  let known =
    list.append(
      list.map(plan.cards, fn(session) { session.known }),
      list.map(plan.others, fn(other) { other.known }),
    )

  [
    Choice(
      filter: AllSessions,
      key: "all",
      value: all_value,
      words: "All sessions",
      detail: "",
    ),
    ..list.map(known, fn(known) {
      Choice(
        filter: OneSession(known.session),
        key: known.session,
        value: session_value <> known.session,
        words: session_brief.untrusted_text(known.name),
        detail: "",
      )
    })
  ]
}

/// The menu value of "All sessions", a fixed word.
const all_value = "all"

/// What a menu value for one session starts with, followed by its checked id.
const session_value = "session/"

/// The filter a menu value names, when the page has that choice. A value made of
/// a position, an unknown id or nothing at all names no choice, so the page
/// ignores it.
///
/// ## Examples
///
/// ```gleam
/// assert insights_view.menu_choice(plan, "all") == Some(insights_view.AllSessions)
/// ```
pub fn menu_choice(plan: rule.Plan, value: String) -> Option(Filter) {
  choices(plan)
  |> list.find(fn(choice) { choice.value == value })
  |> result.map(fn(choice) { choice.filter })
  |> option.from_result
}

/// The filter: "By session", then a chip for "All sessions" and one for each
/// session that has insights on, with its count, and a menu for the sessions that
/// have none or that did not fit. A session chosen from the menu takes a chip of
/// its own, so the choice is always in view. On a phone the chips and the small
/// menu give way to one menu of every session. All are drawn and the stylesheet
/// shows the ones that fit.
fn filter(plan: rule.Plan, state: State) -> Element(Message) {
  let all = choices(plan)
  let offered = rule.filter_choices(plan)

  // A session chosen from the menu is shown as a chip while it is chosen.
  let #(chipped, menu) = case state.filter {
    AllSessions -> #(offered.chips, offered.menu)
    OneSession(session) ->
      case
        list.partition(offered.menu, fn(choice) {
          choice.known.session == session
        })
      {
        #(chosen, rest) -> #(list.append(offered.chips, chosen), rest)
      }
  }

  let chips = [
    Choice(
      filter: AllSessions,
      key: "all",
      value: all_value,
      words: "All sessions",
      detail: "",
    ),
    ..list.map(chipped, fn(choice) {
      Choice(
        filter: OneSession(choice.known.session),
        key: choice.known.session,
        value: session_value <> choice.known.session,
        words: session_brief.untrusted_text(choice.known.name),
        detail: string.lowercase(choice.words),
      )
    })
  ]

  html.div([attribute.class("insights-filters")], [
    html.span([attribute.class("insights-filter-label")], [
      html.text("By session"),
    ]),
    keyed.div(
      [
        attribute.class("insights-filter"),
        attribute.attribute("role", "group"),
        attribute.attribute("aria-label", "Filter by session"),
      ],
      list.map(chips, fn(choice) {
        #(
          "filter/" <> choice.key,
          filter_button(choice, mood(state.filter, choice.filter)),
        )
      }),
    ),
    html.div(
      [
        attribute.class("insights-filter-menu"),
        case menu {
          [] -> attribute.class("insights-filter-menu-spare")
          [_, ..] -> attribute.none()
        },
      ],
      [
        html.label([attribute.for("insights-filter-menu")], [
          html.text("Show session"),
        ]),
        keyed.element(
          "select",
          [
            attribute.id("insights-filter-menu"),
            event.on("change", menu_decoder(plan))
              |> server_component.include(["target.value"]),
          ],
          list.map(menu_options(all, menu), fn(choice) {
            #(
              "option/" <> choice.key,
              html.option(
                [
                  attribute.value(choice.value),
                  attribute.selected(state.filter == choice.filter),
                ],
                choice.words,
              ),
            )
          }),
        ),
      ],
    ),
  ])
}

/// The menu's options. With sessions that have no chip, the first option, which
/// shows every session, says how many more the menu holds, so the menu reads as
/// the way to the rest and not as a second "All sessions".
fn menu_options(all: List(Choice), menu: List(rule.Choice)) -> List(Choice) {
  case menu, all {
    [], _ | _, [] -> all
    [_, ..], [first, ..rest] -> [
      Choice(
        ..first,
        words: "All sessions · " <> int.to_string(list.length(menu)) <> " more",
      ),
      ..rest
    ]
  }
}

/// Reads the menu's change event. It reads only `target.value`, and a value the
/// page has no choice for is a failure, so the event is dropped and nothing
/// changes.
fn menu_decoder(plan: rule.Plan) -> decode.Decoder(Message) {
  use value <- decode.subfield(["target", "value"], decode.string)

  // A value the page has a choice for becomes that choice, and any other is not
  // an event.
  case menu_choice(plan, value) {
    Some(filter) -> decode.success(FilterChosen(filter))
    None -> decode.failure(NowToggled, "a menu value the page does not have")
  }
}

/// One filter button.
fn filter_button(choice: Choice, state: Mood) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-filter-button"),
      attribute.type_("button"),
      pressed(state),
      event.on_click(FilterChosen(choice.filter)),
    ],
    case choice.detail {
      "" -> [html.text(choice.words)]
      detail -> [
        html.span([attribute.class("insights-chip-name")], [
          html.text(choice.words),
        ]),
        html.span([attribute.class("insights-chip-words")], [
          html.text(detail),
        ]),
      ]
    },
  )
}

/// `Chosen` when two values are equal.
fn mood(a: a, b: a) -> Mood {
  case a == b {
    True -> Chosen
    False -> Unchosen
  }
}

/// The attribute that says a toggle is on.
fn pressed(state: Mood) -> Attribute(Message) {
  attribute.attribute("aria-pressed", case state {
    Chosen -> "true"
    Unchosen -> "false"
  })
}

/// The attribute that says a disclosure is open.
fn expanded(state: Mood) -> Attribute(Message) {
  attribute.attribute("aria-expanded", case state {
    Chosen -> "true"
    Unchosen -> "false"
  })
}

// --- Open now ---------------------------------------------------------------

/// The strip, only when it is on and no filter is chosen. Its three lists sit
/// side by side when they fit.
fn strip_view(strip: rule.Strip, state: State) -> Element(Message) {
  case state.now, state.filter, state.expanded {
    NowOn, AllSessions, None ->
      html.section(
        [
          attribute.class("insights-strip"),
          attribute.attribute("aria-label", "Open now"),
        ],
        [
          html.h2([], [html.text("Open now")]),
          html.div(
            [attribute.class("insights-strip-lists")],
            list.flatten([
              records_list(strip.records),
              lines_list(
                "May be waiting on you",
                ", may be waiting on you",
                strip.waiting,
                state.waiting,
                WaitingList,
                element.none(),
              ),

              // The open problems that were left out are said under the list of
              // open blockers and caveats, where they would have been.
              lines_list(
                "Open blockers and caveats",
                ", open blockers and caveats",
                strip.problems,
                state.problems,
                ProblemList,
                left_out_note(strip.left_out),
              ),
            ]),
          ),
        ],
      )
    NowOff, _, _ | NowOn, OneSession(_), _ | NowOn, _, Some(_) -> element.none()
  }
}

/// Loom's own lines, never cut.
fn records_list(records: List(rule.RecordLine)) -> List(Element(Message)) {
  case records {
    [] -> []
    _ -> [
      html.div([attribute.class("insights-strip-list")], [
        html.h3([], [html.text("Loom's records")]),
        keyed.ul(
          [attribute.class("insights-list")],
          list.index_map(records, fn(line, index) {
            #(
              "record/" <> line.session <> "/" <> int.to_string(index),
              record_line(line),
            )
          }),
        ),
      ]),
    ]
  }
}

/// One of Loom's own lines and its link.
fn record_line(line: rule.RecordLine) -> Element(Message) {
  let name = session_brief.untrusted_text(line.name)

  // Each of Loom's lines has its tag, in the colour of the same tag on a card.
  html.li([attribute.class("insights-line")], case line.what {
    rule.AskOpen(head) -> [
      record_tag("insights-tag", "Needs you"),
      html.span([attribute.class("insights-line-text")], [
        html.text(name <> ": " <> session_brief.untrusted_text(head)),
      ]),
      link("Open the ask", AskOpened(line.session)),
    ]
    rule.ApprovalsWaiting(count) -> [
      record_tag("insights-tag", "Needs you"),
      html.span([attribute.class("insights-line-text")], [
        html.text(
          name
          <> ": "
          <> plural(count, "approval is", "approvals are")
          <> " waiting",
        ),
      ]),
      link("Open the session", SessionOpened(line.session)),
    ]
    rule.StrandsStuck(count) -> [
      record_tag("insights-tag", "Needs you"),
      html.span([attribute.class("insights-line-text")], [
        html.text(
          name <> ": " <> plural(count, "strand is", "strands are") <> " stuck",
        ),
      ]),
      link("Open the session", SessionOpened(line.session)),
    ]
    rule.RunStopped -> [
      record_tag("insights-tag insights-tag-stopped", "Stopped"),
      html.span([attribute.class("insights-line-text")], [
        html.text(name <> ": " <> rule.stopped_words),
      ]),
      link("Open the session", SessionOpened(line.session)),
    ]
  })
}

/// The tag at the start of one of Loom's own lines.
fn record_tag(tag_class: String, tag: String) -> Element(Message) {
  html.span([attribute.class(tag_class)], [html.text(tag)])
}

/// A count and its noun.
fn plural(count: Int, one: String, many: String) -> String {
  case count {
    1 -> "1 " <> one
    _ -> int.to_string(count) <> " " <> many
  }
}

/// A model-written list: three lines, then "Show all". The button's name says
/// which list it opens, so two of them are never named alike.
fn lines_list(
  title: String,
  spoken: String,
  lines: List(rule.Line),
  shown: Shown,
  which: Which,
  after: Element(Message),
) -> List(Element(Message)) {
  // An empty list draws no heading, so the strip has no empty section, unless a
  // note about it has to be said.
  case lines {
    [] ->
      case after == element.none() {
        True -> []
        False -> [
          html.div([attribute.class("insights-strip-list")], [
            html.h3([], [html.text(title)]),
            after,
          ]),
        ]
      }
    _ -> {
      // The shared limit decides how many model-written lines show at first.
      let cut = case shown {
        FirstThree -> list.take(lines, open_now.shown_most)
        Every -> lines
      }

      [
        html.div([attribute.class("insights-strip-list")], [
          html.h3([], [html.text(title)]),
          keyed.ul(
            [attribute.class("insights-list")],
            list.map(cut, fn(line) {
              #(
                "line/" <> line.key.session <> "/" <> line.key.card,
                html.li([], [line_button(line)]),
              )
            }),
          ),
          show_all(lines, cut, spoken, which),
          after,
        ]),
      ]
    }
  }
}

/// One line of a model-written list. Pressing it opens its card.
fn line_button(line: rule.Line) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-line"),
      attribute.type_("button"),
      event.on_click(LineOpened(line.key)),
    ],
    [
      html.span([attribute.class("insights-line-text")], [
        html.text(session_brief.untrusted_text(line.words)),
      ]),
      html.span([attribute.class("insights-line-session")], [
        html.text(session_brief.untrusted_text(line.session)),
      ]),
    ],
  )
}

/// The "Show all" button of a list that has more lines than it shows, and
/// nothing for a list that shows them all.
fn show_all(
  lines: List(rule.Line),
  cut: List(rule.Line),
  spoken: String,
  which: Which,
) -> Element(Message) {
  // The button is offered only while some line is still cut.
  case list.length(lines) > list.length(cut) {
    True ->
      html.button(
        [
          attribute.class("insights-showall"),
          attribute.type_("button"),
          event.on_click(ListExpanded(which)),
        ],
        [
          html.text("Show all "),
          html.span([attribute.class("insights-showall-count")], [
            html.text(int.to_string(list.length(lines))),
          ]),
          html.span([attribute.class("insights-sr")], [html.text(spoken)]),
        ],
      )
    False -> element.none()
  }
}

/// How many open problems the replies left out.
fn left_out_note(count: Int) -> Element(Message) {
  case count {
    0 -> element.none()
    1 ->
      html.p([attribute.class("insights-note")], [
        html.text("1 open problem was left out."),
      ])
    _ ->
      html.p([attribute.class("insights-note")], [
        html.text(int.to_string(count) <> " open problems were left out."),
      ])
  }
}

// --- Mark all caught up -----------------------------------------------------

/// The confirmation: each session and the point it would be marked up to, and
/// each skipped session with its reason, as they were when it opened. It never
/// depends on the filter.
fn confirm_view(state: State) -> Element(Message) {
  // The confirmation is drawn only while the reader has asked for it.
  case state.confirm {
    NotAsking -> element.none()
    Asking(offered) ->
      html.div(
        [
          attribute.class("insights-confirm"),
          attribute.attribute("role", "dialog"),
          attribute.attribute("aria-modal", "true"),
          attribute.attribute("aria-labelledby", "insights-confirm-title"),
        ],
        [
          html.h2([attribute.id("insights-confirm-title")], [
            html.text("Mark all caught up"),
          ]),
          html.p([], [
            html.text(
              "Each session below is marked as caught up to the point shown. A skipped session is not changed.",
            ),
          ]),
          keyed.ul(
            [attribute.class("insights-list")],
            list.map(offered.marks, fn(marking) {
              #(
                "mark/" <> marking.session,
                html.li([], [
                  html.text(
                    session_brief.untrusted_text(marking.name)
                    <> ": up to "
                    <> rule.clock_words(state.clock, marking.mark_to.at),
                  ),
                ]),
              )
            }),
          ),
          skipped_list(offered.skipped),
          confirm_buttons(offered),
          focus_marker(),
        ],
      )
  }
}

/// The skipped sessions, when there are some.
fn skipped_list(skipped: List(rule.Skipped)) -> Element(Message) {
  case skipped {
    [] -> element.none()
    _ ->
      html.div([], [
        html.h3([], [html.text("Skipped")]),
        keyed.ul(
          [attribute.class("insights-list")],
          list.map(skipped, fn(one) {
            #(
              "skip/" <> one.session,
              html.li([], [
                html.text(
                  session_brief.untrusted_text(one.name) <> ": " <> one.reason,
                ),
              ]),
            )
          }),
        ),
      ])
  }
}

/// Confirm and Cancel. Confirm sends the list the dialog was drawn with.
fn confirm_buttons(offered: rule.Confirmation) -> Element(Message) {
  html.div([attribute.class("insights-actions")], [
    html.button(
      [
        attribute.class("insights-confirm-yes"),
        attribute.type_("button"),
        event.on_click(MarkAllConfirmed(offered.marks)),
      ],
      [html.text("Mark these caught up")],
    ),
    html.button(
      [
        attribute.class("insights-confirm-no"),
        attribute.type_("button"),
        event.on_click(MarkAllCancelled),
      ],
      [html.text("Cancel")],
    ),
  ])
}

// --- the cards --------------------------------------------------------------

/// The session columns the page shows: every column the filter allows, as many
/// as fit side by side, or the one session shown alone. A column is keyed by its
/// session, so expanding it keeps its element and the focus on its control.
fn cards(page: Page, state: State) -> Element(Message) {
  let drawn =
    list.filter(columns(page.plan), fn(session) {
      shown(state, session.known.session)
    })

  keyed.div(
    [
      attribute.class("insights-grid"),
      case state.expanded, drawn {
        Some(_), _ -> attribute.class("insights-alone")

        // A lone column has the width to itself, so it lays its groups out in
        // columns as an expanded one does, and has nothing to expand into.
        None, [_] -> attribute.class("insights-alone insights-lone")
        None, _ -> attribute.none()
      },
    ],
    list.map(drawn, fn(session) {
      #("session/" <> session.known.session, session_card(page, state, session))
    }),
  )
}

/// One session's card: one tinted card, with a hairline between its sections.
fn session_card(
  page: Page,
  state: State,
  session: rule.Session,
) -> Element(Message) {
  html.article([attribute.class("insights-session")], [
    session_head(page.plan, state, session),
    needs_view(state, session.known, session.needs, Linked),
    stopped_view(session.known, session.needs, Linked),
    reading_view(page, state, session),
  ])
}

/// The session's state marker and name with the number of new cards, then its
/// workspace, state, coverage and newer records, then its reasons.
fn session_head(
  plan: rule.Plan,
  state: State,
  session: rule.Session,
) -> Element(Message) {
  let known = session.known

  html.header([attribute.class("insights-session-head")], [
    html.div([attribute.class("insights-session-title")], [
      marker(session.needs.run),
      html.h2([], [html.text(session_brief.untrusted_text(known.name))]),
      count_view(session),
      expand_button(state, known),
    ]),
    parts_view(
      list.flatten([
        [
          Part(session_brief.untrusted_text(known.workspace), Where),
          Part(rule.state_words(state.clock, session.needs), StateWord),
        ],
        coverage(state, session.facts),
      ]),
    ),
    notes_view(session),
    elsewhere_view(plan, state, known),
  ])
}

/// While a session is shown alone, one line says what needs the reader in the
/// other sessions, so the sheet that covers the page on a phone does not hide it.
fn elsewhere_view(
  plan: rule.Plan,
  state: State,
  known: rule.Known,
) -> Element(Message) {
  case state.expanded, rule.needs_elsewhere(plan, known.session) {
    Some(_), Some(words) ->
      html.p([attribute.class("insights-elsewhere")], [html.text(words)])
    _, _ -> element.none()
  }
}

/// How a part of a head line is drawn: in plain words, as the state, which is in
/// medium weight, or as records that are not covered, in the warning colour.
type Tone {
  Plain
  StateWord
  Uncovered

  /// A workspace, drawn as its last two directories with the whole path as its
  /// title.
  Where
}

/// One part of a head line.
type Part {
  Part(words: String, tone: Tone)
}

/// The parts of a head line, drawn as the desktop does: separated by dots, with
/// no dot at the start or the end of a line.
///
/// Each part draws its own dot in its left padding, and the container is moved
/// left by the width of that padding inside a wrapper that clips. A part that
/// starts a line therefore has its dot outside the wrapper, where it is clipped,
/// and a part that follows another on the same line has its dot between the two.
/// A dot is never at the end of a line, because a dot comes before its part. A
/// part breaks inside only when it alone is too wide for a line. The dots are
/// hidden from a screen reader.
fn parts_view(parts: List(Part)) -> Element(message) {
  html.div([attribute.class("insights-meta")], [
    html.div(
      [attribute.class("insights-parts")],
      list.map(parts, fn(part) {
        html.span(
          case part.tone {
            Plain -> [attribute.class("insights-part")]
            StateWord -> [attribute.class("insights-part insights-state")]
            Uncovered -> [attribute.class("insights-part insights-uncovered")]
            Where -> [
              attribute.class("insights-part"),
              attribute.title(part.words),
            ]
          },
          [
            html.span(
              [
                attribute.class("insights-dot"),
                attribute.attribute("aria-hidden", "true"),
              ],
              [html.text("·")],
            ),
            html.span([attribute.class("insights-part-text")], [
              html.text(case part.tone {
                Where -> "workspace " <> listing.short_path(part.words)
                Plain | StateWord | Uncovered -> part.words
              }),
            ]),
          ],
        )
      }),
    ),
  ])
}

/// What the head says of its coverage: when its cards cover to and how many
/// records are newer, which are in the warning colour when some are not covered.
/// A session that is off or not read, and has no cards, says neither.
fn coverage(state: State, facts: rule.Facts) -> List(Part) {
  case facts.head, facts.cards {
    Some(head), rule.HasCards ->
      list.flatten([
        list.map(
          option.values([rule.covers_words_at(head, state.clock)]),
          fn(words) { Part(words, Plain) },
        ),
        list.map(option.values([rule.newer_words(head)]), fn(words) {
          Part(words, case head.newer_records {
            0 -> Plain
            _ -> Uncovered
          })
        }),
      ])
    Some(_), rule.NoCards | None, _ -> []
  }
}

/// The control that shows a session's column alone, and, while it is alone, the
/// one that brings the columns back. It is one button in one place, so the focus
/// stays on it when it is pressed.
fn expand_button(state: State, known: rule.Known) -> Element(Message) {
  let name = session_brief.untrusted_text(known.name)

  // The control of the one session shown alone collapses it, and the control of
  // a column expands it.
  case state.expanded {
    Some(_) ->
      html.button(
        [
          attribute.class("insights-expand"),
          attribute.type_("button"),
          expanded(Chosen),
          attribute.attribute("aria-label", "Collapse " <> name),
          attribute.title(
            "Back to all sessions. Escape, from a card, does the same.",
          ),
          event.on_click(SessionCollapsed),
        ],
        [html.text("Collapse")],
      )
    None ->
      html.button(
        [
          attribute.class("insights-expand"),
          attribute.type_("button"),
          expanded(Unchosen),
          attribute.attribute("aria-label", "Expand " <> name),
          attribute.title("Show this session alone, as wide as the page."),
          event.on_click(SessionExpanded(known.session)),
        ],
        [html.text("Expand")],
      )
  }
}

/// The state marker: a shape for each state, with the state's name for a screen
/// reader, so the state is never shown by colour alone.
fn marker(run: rule.Run) -> Element(Message) {
  html.span(
    [
      attribute.class("insights-marker"),
      marker_class(run),
      attribute.attribute("role", "img"),
      attribute.attribute("aria-label", rule.run_words(run)),
    ],
    [],
  )
}

/// The class of a state marker's shape.
fn marker_class(run: rule.Run) -> Attribute(Message) {
  case run {
    rule.Running -> attribute.class("insights-marker-running")
    rule.Idle -> attribute.class("insights-marker-idle")
    rule.Stopped -> attribute.class("insights-marker-stopped")
    rule.Saved -> attribute.class("insights-marker-saved")
  }
}

/// The number of new cards, or what says there is none to give. A session that
/// is off or not read and has no cards shows neither: only its reason.
fn count_view(session: rule.Session) -> Element(message) {
  case session.facts.cards, session.facts.status, session.facts.count {
    rule.NoCards, insights_feed.Off, _
    | rule.NoCards, insights_feed.NotRead, _
    -> element.none()

    // A session the reader never marked has no count, so it is drawn as quiet
    // words and not as the count's pill, which read as a button. It says when
    // marking it caught up becomes possible, because until a brief is written
    // there is no point for that mark to reach. The cards' own marks work
    // either way.
    _, _, rule.Unmarked ->
      html.span([attribute.class("insights-unmarked")], [
        html.text(rule.unmarked_words(session)),
      ])
    _, _, rule.Uncounted | _, _, rule.NewCards(_) ->
      html.span([attribute.class("insights-new-count")], [
        html.text(rule.count_words(session.facts)),
      ])
  }
}

/// The reasons a card says: its status, unread cards, a read that did not
/// finish, and needs that were not checked.
fn notes_view(session: rule.Session) -> Element(Message) {
  let words =
    list.append(
      list.map(session.notes, rule.reason_words),
      option.values([rule.needs_words(session.needs)]),
    )

  // A card with nothing to say about itself draws no list.
  case words {
    [] -> element.none()
    _ ->
      html.ul(
        [attribute.class("insights-reasons")],
        list.map(words, fn(word) { html.li([], [html.text(word)]) }),
      )
  }
}

/// What needs the reader, from Loom's own records: asks as text with a link,
/// approvals and stuck strands with a link. It is its own section, and a session
/// that needs nothing draws none.
fn needs_view(
  state: State,
  known: rule.Known,
  needs: rule.Needs,
  links: Links,
) -> Element(Message) {
  let id = known.session
  let pieces =
    list.flatten([
      list.map(needs.asks, fn(ask) { ask_view(state, id, ask, links) }),
      count_view_of(
        needs.approvals,
        "approval is",
        "approvals are",
        "waiting",
        id,
        links,
      ),
      count_view_of(needs.stuck, "strand is", "strands are", "stuck", id, links),
    ])

  // A session that needs nothing draws no section, so nothing says it needs
  // nothing.
  case pieces {
    [] -> element.none()
    _ ->
      html.section(
        [
          attribute.class("insights-needs"),
          attribute.attribute("aria-label", "Needs you"),
        ],
        [source_head("insights-tag", "Needs you"), ..pieces],
      )
  }
}

/// The stopped run, in its own section with its own label. It says only that the
/// last run failed.
fn stopped_view(
  known: rule.Known,
  needs: rule.Needs,
  links: Links,
) -> Element(Message) {
  case needs.run {
    rule.Stopped ->
      html.section(
        [
          attribute.class("insights-stopped"),
          attribute.attribute("aria-label", "Stopped"),
        ],
        [
          source_head("insights-tag insights-tag-stopped", "Stopped"),
          html.div([attribute.class("insights-need")], [
            html.p([], [html.text(rule.stopped_words)]),
            ..linked(links, "Open the session", SessionOpened(known.session))
          ]),
        ],
      )
    rule.Running | rule.Idle | rule.Saved -> element.none()
  }
}

/// The head of a section that comes from Loom's own records: its tag, then where
/// the section comes from.
fn source_head(tag_class: String, tag: String) -> Element(Message) {
  html.div([attribute.class("insights-source-head")], [
    html.span([attribute.class(tag_class)], [html.text(tag)]),
    html.span([attribute.class("insights-source")], [
      html.text("Loom's records"),
    ]),
  ])
}

/// An open ask, with how long it has waited. Its options are plain text in small
/// raised pills with a hairline border, never buttons, because the feed decides nothing, and the
/// recommended one says so. The link is below them, at the right.
fn ask_view(
  state: State,
  session: String,
  ask: rule.Ask,
  links: Links,
) -> Element(Message) {
  html.div([attribute.class("insights-need")], [
    html.p([attribute.class("insights-ask")], [
      html.text(session_brief.untrusted_text(ask.head)),
    ]),
    html.p([attribute.class("insights-waiting")], [
      html.text("Waiting since " <> rule.clock_words(state.clock, ask.at)),
    ]),
    options_view(ask),
    ..linked(links, "Open the ask", AskOpened(session))
  ])
}

/// The link a page draws, or nothing where the page draws none.
fn linked(
  links: Links,
  words: String,
  message: Message,
) -> List(Element(Message)) {
  case links {
    Linked -> [link(words, message)]
    Unlinked -> []
  }
}

/// The options of an ask. The recommended one says so beside it, and one that is
/// not among the options is listed as well.
fn options_view(ask: rule.Ask) -> Element(Message) {
  let words = list.map(ask.options, session_brief.untrusted_text)
  let recommended = option.map(ask.recommended, session_brief.untrusted_text)

  // A recommended option that is not among the options is listed after them.
  let all = case recommended {
    Some(found) ->
      case list.contains(words, found) {
        True -> words
        False -> list.append(words, [found])
      }
    None -> words
  }

  // An ask with no option draws no list.
  case all {
    [] -> element.none()
    _ ->
      html.ul(
        [attribute.class("insights-options")],
        list.map(all, fn(one) {
          html.li([], case Some(one) == recommended {
            True -> [
              html.text(one),
              html.span([attribute.class("insights-rec")], [
                html.text(" recommended"),
              ]),
            ]
            False -> [html.text(one)]
          })
        }),
      )
  }
}

/// A count of approvals or stuck strands, with its link, or nothing for none.
fn count_view_of(
  count: Int,
  one: String,
  many: String,
  what: String,
  session: String,
  links: Links,
) -> List(Element(Message)) {
  case count {
    0 -> []
    _ -> [
      html.div([attribute.class("insights-need")], [
        html.p([], [html.text(plural(count, one, many) <> " " <> what)]),
        ..linked(links, "Open the session", SessionOpened(session))
      ]),
    ]
  }
}

/// The only control that leaves the feed: a link to where the decision is made.
fn link(words: String, message: Message) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-link"),
      attribute.type_("button"),
      event.on_click(message),
    ],
    [html.text(words)],
  )
}

/// What a card's row holds. The reasons a card could not show its cards are in its
/// head, so a read that failed or insights that are off draw nothing here.
fn reading_view(
  page: Page,
  state: State,
  session: rule.Session,
) -> Element(Message) {
  case session.reading {
    rule.Cards(row) -> row_view(page, state, session.known.session, row)
    rule.Loading ->
      html.p([attribute.class("insights-note")], [
        html.text("The cards are loading."),
      ])
    rule.ReadFailed | rule.NoInsights(_) -> element.none()
  }
}

/// A row's groups and its fold, in one keyed list.
fn row_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
) -> Element(Message) {
  let layout = rule.layout(row)
  let groups =
    list.map2(rule.group_keys(layout.blocks), layout.blocks, fn(word, block) {
      #("group/" <> word, block_view(page, state, session, row, block))
    })

  // A row with nothing from before the mark has no fold.
  let fold = case layout.before {
    [] -> []
    before -> [
      #("fold/" <> session, fold_view(page, state, session, row, before)),
    ]
  }

  keyed.div([attribute.class("insights-row")], list.append(groups, fold))
}

/// One group: its title, its cards and how many it lost to fit.
fn block_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  block: rule.Block,
) -> Element(Message) {
  html.section([attribute.class("insights-group")], [
    html.h3([], [html.text(block.title)]),
    card_list(page, state, session, row, block.cards),
    case block.left {
      Some(left) ->
        html.p([attribute.class("insights-note")], [
          html.text(rule.left_words(left)),
        ])
      None -> element.none()
    },
  ])
}

/// A keyed list of cards. Each card is keyed by its session and its id.
fn card_list(
  page: Page,
  state: State,
  session: String,
  row: Row,
  cards: List(Card),
) -> Element(Message) {
  keyed.ul(
    [attribute.class("insights-cards")],
    list.map(cards, fn(one) {
      #(
        "card/" <> session <> "/" <> one.id,
        html.li([], [card_view(page, state, session, row, one)]),
      )
    }),
  )
}

/// The fold of cards from before the reader's mark. It is closed until pressed,
/// and says how many items it holds and when the newest was.
fn fold_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  before: List(Card),
) -> Element(Message) {
  let open = set.contains(state.folds, session)

  html.section([attribute.class("insights-group")], [
    html.button(
      [
        attribute.class("insights-fold"),
        attribute.type_("button"),
        expanded(case open {
          True -> Chosen
          False -> Unchosen
        }),
        event.on_click(FoldToggled(session)),
      ],
      [
        html.span([attribute.class("insights-arrow")], []),
        html.text("Before you last caught up"),
        html.span([attribute.class("insights-fold-words")], [
          html.text(rule.fold_words(state.clock, before)),
        ]),
      ],
    ),
    case open {
      True -> card_list(page, state, session, row, before)
      False -> element.none()
    },
  ])
}

/// One card. Its head is the control that opens it, and holds its words, so its
/// name for a screen reader says what it says. Opening shows its sources. The
/// marks are below it, open or not. A card that takes marks answers U, N and W.
fn card_view(
  page: Page,
  state: State,
  session: String,
  row: Row,
  one: Card,
) -> Element(Message) {
  let key = rule.CardKey(session, one.id)
  let open = mood(state.open_card, Some(key))

  html.article(
    case rule.takes_marks(one) {
      True -> [attribute.class("insights-card"), keys(key)]
      False -> [attribute.class("insights-card")]
    },
    list.flatten([
      [
        card_head(state, row, key, one, open),

        // The marker keeps its place when the card closes, so nothing below it
        // is rebuilt and an open card is brought into view once.
        case open {
          Chosen -> focus_marker()
          Unchosen -> element.none()
        },
      ],
      failed_note(state, key),

      // The marks are drawn on a closed card too: behind the arrow nobody found
      // them, and a mark needs nothing that opening the card shows.
      case open {
        Chosen -> open_view(page, state, key, one)
        Unchosen -> marks_view(state, key, one)
      },
    ]),
  )
}

/// The card's head: one button holding, on its first line, an arrow, its time, its
/// kind, "Summary" and "New", then its text and its quote.
fn card_head(
  state: State,
  row: Row,
  key: rule.CardKey,
  one: Card,
  open: Mood,
) -> Element(Message) {
  html.button(
    [
      attribute.class("insights-card-head"),
      attribute.type_("button"),
      expanded(open),
      event.on_click(CardToggled(key)),
    ],
    list.flatten([
      [card_meta(state, row, key, one)],
      card_body(one),
    ]),
  )
}

/// The first line of a card: its arrow, time, kind, "Summary", "New" and the mark
/// it carries.
fn card_meta(
  state: State,
  row: Row,
  key: rule.CardKey,
  one: Card,
) -> Element(message) {
  let mark = mark_of(state, key, one.mark)

  html.span(
    [attribute.class("insights-card-meta")],
    list.flatten([
      [html.span([attribute.class("insights-arrow")], [])],
      case one.at, rule.is_count(one) {
        Some(at), False -> [
          html.span([attribute.class("insights-time")], [
            html.text(rule.clock_words(state.clock, at)),
          ]),
        ]
        Some(_), True | None, _ -> []
      },
      [
        html.span([attribute.class("insights-kind")], [
          html.text(rule.kind_words(one.kind)),
        ]),
      ],
      // "New" comes right after the kind, as on the desktop, and "Summary" after
      // it.
      case rule.shows_new(row, one.age) {
        True -> [
          html.span([attribute.class("insights-new")], [html.text("New")]),
        ]
        False -> []
      },
      case one.source {
        insights_feed.FromBrief -> [
          html.span([attribute.class("insights-summary")], [
            html.text("Summary"),
          ]),
        ]
        insights_feed.FromFact
        | insights_feed.FromClaim
        | insights_feed.FromAnswer
        | insights_feed.FromQuote
        | insights_feed.FromGap
        | insights_feed.FromHarness
        | insights_feed.NoSource -> []
      },
      case mark {
        Some(mark) -> [
          html.span([attribute.class("insights-mark")], [
            html.text("Marked: " <> mark_words(mark)),
          ]),
        ]
        None -> []
      },
    ]),
  )
}

/// The word of a line mark.
fn mark_words(mark: LineMark) -> String {
  case mark {
    insights_feed.Useful -> "Useful"
    insights_feed.Noise -> "Noise"
    insights_feed.Wrong -> "Wrong"
  }
}

/// The card's words, then its quote and who wrote it. A card that may be waiting
/// on the reader draws only its quote, never the model's text. Each is a block
/// inside the head's button, so the button's name holds them.
fn card_body(one: Card) -> List(Element(message)) {
  // A waiting card has no words of its own to draw, only its quote.
  let words = case rule.is_waiting(one) {
    True -> []
    False -> [
      html.span([attribute.class("insights-text")], [
        html.text(session_brief.untrusted_text(one.text)),
      ]),
    ]
  }

  list.flatten([
    words,
    cut_note(one, insights_feed.TextCut),
    quote_view(one),
  ])
}

/// The note that says a text or a quote was cut short, when it was.
fn cut_note(one: Card, which: insights_feed.Cut) -> List(Element(message)) {
  case list.contains(one.clipped, which) {
    True ->
      list.map(rule.clip_words([which]), fn(words) {
        html.span([attribute.class("insights-note")], [html.text(words)])
      })
    False -> []
  }
}

/// The quote of a fact, claim, answer or quote card, with who wrote it, and a
/// note when the quote was cut short.
fn quote_view(one: Card) -> List(Element(message)) {
  // Only a fact, a claim, an answer or a quote carries words of a person or a
  // record worth quoting.
  let quoted = case one.source {
    insights_feed.FromFact
    | insights_feed.FromClaim
    | insights_feed.FromAnswer
    | insights_feed.FromQuote -> True
    insights_feed.FromBrief
    | insights_feed.FromGap
    | insights_feed.FromHarness
    | insights_feed.NoSource -> False
  }

  // A quote is drawn only for such a card, and only when the card has one.
  case quoted, one.quote {
    True, Some(quote) -> [
      html.span(
        [attribute.class("insights-quote")],
        list.flatten([
          [
            html.span([attribute.class("insights-who")], [
              html.text(rule.author_words(one.by)),
            ]),
            html.span([attribute.class("insights-quote-text")], [
              html.text("“" <> session_brief.untrusted_text(quote) <> "”"),
            ]),
          ],
          cut_note(one, insights_feed.QuoteCut),
        ]),
      ),
    ]
    _, _ -> []
  }
}

/// What opening a card shows: its sources when there are any, and the marks.
fn open_view(
  page: Page,
  state: State,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  list.append(sources_view(page, state, key, one), marks_view(state, key, one))
}

/// The cited records of a card. A card that cannot have sources draws none.
fn sources_view(
  page: Page,
  state: State,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  case one.source {
    insights_feed.FromGap
    | insights_feed.FromHarness
    | insights_feed.NoSource -> []
    insights_feed.FromBrief
    | insights_feed.FromFact
    | insights_feed.FromClaim
    | insights_feed.FromAnswer
    | insights_feed.FromQuote ->
      case dict.get(page.sources, key), dict.get(state.refused, key) {
        Ok(sources), _ -> sources_list(state, sources)
        Error(Nil), Ok(words) -> [
          html.p([attribute.class("insights-note insights-failed")], [
            html.text(words),
          ]),
        ]
        Error(Nil), Error(Nil) -> [
          html.p([attribute.class("insights-note")], [
            html.text("No sources are loaded."),
          ]),
        ]
      }
  }
}

/// The records one card cites, under the heading "Sources". A card whose reply
/// held no record draws no heading, so there is nothing to head.
fn sources_list(state: State, sources: Sources) -> List(Element(Message)) {
  // A card whose reply held no record has nothing to head.
  let heading = case sources.records {
    [] -> element.none()
    _ ->
      html.h4([attribute.class("insights-sources-head")], [
        html.text("Sources"),
      ])
  }

  [
    heading,
    keyed.ul(
      [attribute.class("insights-sources")],
      list.index_map(sources.records, fn(record, index) {
        #("source/" <> int.to_string(index), record_view(state, record))
      }),
    ),
  ]
}

/// One cited record, with its role, its name when it has one, and its time when
/// it has one. A record shows its role before any name, so a name that says
/// "You" is never the whole label.
fn record_view(state: State, record: insights_feed.Record) -> Element(Message) {
  let who =
    rule.role_words(record.by)
    <> case rule.name_of(record.name), record.by {
      Some(name), insights_feed.PersonRole -> ", " <> rule.person_name(name)
      Some(name), _ -> ", " <> name
      None, _ -> ""
    }
    <> case record.at {
      Some(at) -> ", " <> rule.clock_words(state.clock, at)
      None -> ""
    }

  html.li([attribute.class("insights-record")], [
    html.span([attribute.class("insights-who")], [html.text(who)]),
    html.p([attribute.class("insights-text")], [
      html.text(session_brief.untrusted_text(record.text)),
    ]),
    case record.clipped {
      insights_feed.Clipped ->
        html.p([attribute.class("insights-note")], [
          html.text("This record was cut short."),
        ])
      insights_feed.Whole -> element.none()
    },
  ])
}

/// Useful, Noise and Wrong, on a card that is neither a gap nor a count.
fn marks_view(
  state: State,
  key: rule.CardKey,
  one: Card,
) -> List(Element(Message)) {
  // A gap and a count are drawn by Loom and not read by a person, so they take no
  // mark.
  case rule.takes_marks(one) {
    False -> []
    True -> {
      let current = mark_of(state, key, one.mark)
      let working = controls_work(state, key)

      // While a save waits for its answer the buttons are disabled, and each says
      // why to a screen reader through the note below them.
      let saving = case working {
        True -> []
        False -> [attribute.attribute("aria-describedby", saving_id)]
      }

      [
        keyed.div(
          [
            attribute.class("insights-marks"),
            attribute.attribute("role", "group"),
            attribute.attribute("aria-label", "Mark this card"),
          ],
          list.map(
            [insights_feed.Useful, insights_feed.Noise, insights_feed.Wrong],
            fn(mark) {
              #(
                "mark/" <> mark_words(mark),
                html.button(
                  list.append(saving, [
                    attribute.class("insights-mark-button"),
                    attribute.type_("button"),
                    attribute.disabled(!working),
                    pressed(mood(current, Some(mark))),
                    event.on_click(CardMarked(key, mark)),
                  ]),
                  [html.text(mark_words(mark))],
                ),
              )
            },
          ),
        ),
        case working {
          True -> element.none()
          False ->
            html.p(
              [
                attribute.id(saving_id),
                attribute.class("insights-note"),
                attribute.attribute("role", "status"),
              ],
              [
                html.span([attribute.attribute("aria-hidden", "true")], [
                  html.text("Saving…"),
                ]),
                html.span([attribute.class("insights-sr")], [
                  html.text("The mark is being saved."),
                ]),
              ],
            )
        },
      ]
    }
  }
}

/// The id of the note that says a mark is being saved. Every card draws its
/// marks, so two cards saved at once draw the note twice and both buttons name
/// the first; the note's words are the same, so a screen reader hears the right
/// thing. (The developer preview draws the page many times, so there it is not
/// once either.)
const saving_id = "insights-saving"

/// The line under a card whose last save failed, until the next press on it.
fn failed_note(state: State, key: rule.CardKey) -> List(Element(Message)) {
  case set.contains(state.failed, key) {
    True -> [
      html.p(
        [
          attribute.class("insights-note insights-failed"),
          attribute.attribute("role", "status"),
        ],
        [html.text("The mark was not saved.")],
      ),
    ]
    False -> []
  }
}

// --- the other sessions -----------------------------------------------------

/// The most calm rows of other sessions drawn before the rest are behind a native
/// disclosure: the rows are one line each, and a page with many saved sessions
/// should not end in a long list nobody asked for.
const others_shown = 8

/// The sessions with nothing to draw as a column, in one strip: a row for each,
/// with its name, its state in one line and a chevron that opens it. A session
/// that needs the reader says so in its row. One row opens in place at a time.
fn others(plan: rule.Plan, state: State) -> Element(Message) {
  let drawn =
    list.filter(quiet_rows(plan), fn(row) { shown(state, row.known.session) })

  // A row that has a need or a stopped run is never folded away: the fold holds
  // only calm rows, so something that needs the reader is always in view.
  let #(loud, calm) = list.partition(drawn, calls_for_attention)

  // With no other session in view, the section and its heading are not drawn.
  case drawn {
    [] -> element.none()
    _ ->
      html.section(
        [
          attribute.class("insights-others"),
          attribute.attribute("aria-label", "Other sessions"),
        ],
        [
          html.h2([], [html.text("Other sessions")]),
          other_list(state, list.append(loud, list.take(calm, others_shown))),
          case list.drop(calm, others_shown) {
            [] -> element.none()
            rest ->
              html.details([attribute.class("insights-others-more")], [
                html.summary([], [
                  html.text(plural(
                    list.length(rest),
                    "more session",
                    "more sessions",
                  )),
                ]),
                other_list(state, rest),
              ])
          },
        ],
      )
  }
}

/// Whether a row of the strip has something the reader should see: a need, or a
/// stopped run.
fn calls_for_attention(row: Quiet) -> Bool {
  case rule.needs_clause(row.needs), row.needs.run {
    Some(_), _ | None, rule.Stopped -> True
    None, _ -> False
  }
}

/// A list of rows of the strip.
fn other_list(state: State, rows: List(Quiet)) -> Element(Message) {
  keyed.ul(
    [attribute.class("insights-other-list")],
    list.map(rows, fn(row) {
      #("other/" <> row.known.session, other_view(state, row))
    }),
  )
}

/// One row of the strip: the state's shape, the name, then one line of what the
/// session is doing, what it needs and why it has no column.
fn other_view(state: State, row: Quiet) -> Element(Message) {
  let id = row.known.session
  let open = state.open_other == Some(id)
  let need = rule.needs_clause(row.needs)

  html.li([attribute.class("insights-other")], [
    html.button(
      [
        attribute.class("insights-other-head"),
        attribute.type_("button"),
        expanded(case open {
          True -> Chosen
          False -> Unchosen
        }),
        event.on_click(OtherToggled(id)),
      ],
      [
        marker(row.needs.run),
        html.span([attribute.class("insights-other-main")], [
          html.span([attribute.class("insights-other-name")], [
            html.text(session_brief.untrusted_text(row.known.name)),
          ]),
          html.span([attribute.class("insights-reason")], [
            html.text(rule.state_words(state.clock, row.needs)),
            case need {
              Some(words) ->
                html.span([attribute.class("insights-other-need")], [
                  html.text(" · " <> words),
                ])
              None -> element.none()
            },
            html.text(" · " <> rule.reason_words(row.reason)),
          ]),
        ]),
        html.span([attribute.class("insights-arrow")], []),
      ],
    ),
    case open {
      True -> other_detail(state, row, Linked, [])
      False -> element.none()
    },
  ])
}

/// What an open row says: its workspace, state and coverage, and, for a session
/// that needs the reader, the need itself with the links to answer it.
fn other_detail(
  state: State,
  row: Quiet,
  links: Links,
  stated: List(Part),
) -> Element(Message) {
  html.div([attribute.class("insights-detail")], [
    parts_view(
      list.flatten([
        [Part(session_brief.untrusted_text(row.known.workspace), Where)],
        stated,
        coverage(state, row.facts),
        list.map(option.values([rule.needs_words(row.needs)]), fn(words) {
          Part(words, Plain)
        }),
      ]),
    ),
    needs_view(state, row.known, row.needs, links),
    stopped_view(row.known, row.needs, links),
  ])
}

/// What an empty page says.
fn empty(plan: rule.Plan) -> Element(Message) {
  case plan.cards, plan.others {
    [], [] ->
      html.p([attribute.class("insights-note")], [
        html.text("There are no sessions to show."),
      ])
    _, _ -> element.none()
  }
}

// --- one session's insights in an inbox thread -----------------------------

/// A session's insights as the inbox's reading pane draws them
/// (docs/design-notes/session-insights.md, section 9.3): how fresh they are and
/// how many cards are new, then the groups of the layout, "Where it stands"
/// first, with the new cards and the open problems and without the fold of
/// older cards. The cards use the feed's own markup, so the words, the quotes
/// and the untrusted text are the feed's.
///
/// The cards are not controls. A card here has no handler, so the pane adds
/// nothing the socket must admit; opening a card, its sources and its marks
/// stay on the Agent feed. It draws nothing for a session whose plan has no
/// row, or whose row has no group to show, so a thread without insights is
/// unchanged.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.thread(rule.plan(context), "s1", 0) == None for a context
/// // that holds no row of "s1".
/// ```
pub fn thread(
  plan: rule.Plan,
  session: String,
  clock: Int,
) -> Option(Element(message)) {
  let found = list.find(plan.cards, fn(each) { each.known.session == session })

  // Only a session whose row arrived and has something to show draws.
  case found {
    Ok(rule.Session(reading: rule.Cards(row), facts:, ..) as each) ->
      case rule.layout(row).blocks {
        [] -> None
        blocks -> Some(thread_section(each, facts, row, blocks, clock))
      }
    Ok(_) | Error(Nil) -> None
  }
}

/// The count of new cards a session's row in Updates says, or nothing. A count
/// that is zero, unknown or absent says nothing, so the row never shows a
/// number the page cannot stand behind. It is never added to a need.
///
/// ## Examples
///
/// ```gleam
/// // insights_view.new_cards(rule.plan(context), "s1") == None for no row.
/// ```
pub fn new_cards(plan: rule.Plan, session: String) -> Option(Int) {
  let found = list.find(plan.cards, fn(each) { each.known.session == session })

  // Only a count above zero is a number the row can say.
  case found {
    Ok(each) ->
      case each.facts.count {
        rule.NewCards(count) if count > 0 -> Some(count)
        rule.NewCards(_) | rule.Unmarked | rule.Uncounted -> None
      }
    Error(Nil) -> None
  }
}

/// The thread's section: the head line and the groups.
fn thread_section(
  session: rule.Session,
  facts: rule.Facts,
  row: Row,
  blocks: List(rule.Block),
  clock: Int,
) -> Element(message) {
  let state = start(NowOff, clock)

  html.div([attribute.class("insights-thread")], [
    html.div([attribute.class("insights-session-title")], [
      count_view(session),
      parts_view(coverage(state, facts)),
    ]),
    keyed.div(
      [attribute.class("insights-row")],
      list.map2(rule.group_keys(blocks), blocks, fn(word, block) {
        #("group/" <> word, thread_block(state, row, session, block))
      }),
    ),
  ])
}

/// One group of the thread: its title and its cards, each drawn closed.
fn thread_block(
  state: State,
  row: Row,
  session: rule.Session,
  block: rule.Block,
) -> Element(message) {
  html.section([attribute.class("insights-group")], [
    html.h3([], [html.text(block.title)]),
    keyed.ul(
      [attribute.class("insights-cards")],
      list.map(block.cards, fn(one) {
        let key = rule.CardKey(session.known.session, one.id)

        #(
          "card/" <> one.id,
          html.li([], [
            html.article([attribute.class("insights-card")], [
              html.div(
                [attribute.class("insights-card-head")],
                list.flatten([
                  [card_meta(state, row, key, one)],
                  card_body(one),
                ]),
              ),
            ]),
          ]),
        )
      }),
    ),
    case block.left {
      Some(left) ->
        html.p([attribute.class("insights-note")], [
          html.text(rule.left_words(left)),
        ])
      None -> element.none()
    },
  ])
}
