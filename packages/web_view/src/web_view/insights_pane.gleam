//// The Insights page as Home holds it: the page's state, the host that answers
//// each mark once, and the data the page draws from, in one value.
////
//// `view/insights_view` is the page and `insights_host` is the state of the
//// marks being saved. Both are pure and neither knows Home. This module joins
//// them so that Home keeps one `Pane` and needs three things from it: a view,
//// a way to apply one message or reply, and the actions the daemon must carry
//// out. Home performs no rule of the page, and the page's `SaveAnswered`
//// message is sent only from here, after the host has answered.
////
//// ## Flow
////
//// `open` → `update` → `happened` → `run` → `settle`, with `heard`, `sourced`,
//// `replied` and `ticked` for what arrives from the daemon and the clock
////
//// 1. `update` hands a message to the page. The page returns its next state and
////    at most one typed event.
//// 2. `happened` turns the event into actions. A mark goes to the host, which
////    starts a save or refuses a second one for the card.
//// 3. `run` carries out each host effect in order. A save becomes a `Save`
////    action, a reply to nothing becomes a `Read`, and an answer goes to
////    `settle`.
//// 4. `settle` stores a kept mark in the data and only then sends the page its
////    `SaveAnswered`, because the page draws the stored mark as soon as the save
////    no longer hides it.
////
//// ## Known gap
////
//// A late reply can be applied to a newer save of the same card. The host keeps
//// one save for each card but does not say which change a reply answers, so a
//// reply to an earlier save that arrives after the earlier save ended and a new
//// one began is read as the answer to the new one. The fix changes
//// `insights_host`'s `Save` to carry the change that was sent, or a sequence
//// number the reply echoes, and belongs to a follow-up.
////
//// ## What the daemon is asked
////
//// An `Action` is a request, never a result. Home passes each to the matching
//// closure of `Insights` and later gives the answer back through `heard`,
//// `sourced` or `replied`. A closure that never answers leaves the card's save
//// to the host's deadline, and leaves a source read unanswered, which the page
//// draws as no records.

import core/json.{type JsonValue}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import lustre/element.{type Element}
import web_view/insights_feed.{type Sources}
import web_view/insights_host as host
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

/// What the daemon lets the Insights page ask for. Each function returns at
/// once and answers from the daemon's own task, through the function it is
/// given, so the page's runtime never waits on a read. A page that is given
/// `None` draws no Insights page, admits none of its events and ignores its
/// messages. The daemon judges the page and its principal again whenever one of
/// these runs, whatever the page said.
pub type Insights {
  Insights(
    /// Reads the heads, the rows and what needs the reader, and delivers them as
    /// the context the page is planned from.
    read: fn(fn(rule.Context) -> Nil) -> Nil,
    /// Reads the same data for the inbox's threads and Updates rows, which keep
    /// their own state apart from the page's. It is its own closure so that the
    /// page's reads stay the page's: one that records the page's reads never
    /// sees the inbox's.
    inbox: fn(fn(rule.Context) -> Nil) -> Nil,
    /// Reads the records one card cites. `Error` is a read that failed, in the
    /// words the card says in place of its records.
    source: fn(rule.CardKey, fn(Result(Sources, String)) -> Nil) -> Nil,
    /// Stores one card's mark, or clears it, and delivers the daemon's reply.
    mark: fn(insights.MarkChange, fn(host.Reply) -> Nil) -> Nil,
    /// Marks every session in the list caught up, with the view of the row each
    /// was offered with. `Error` is a refusal or a read that failed.
    caught_up: fn(List(rule.Marking), fn(Result(Nil, Nil)) -> Nil) -> Nil,
  )
}

/// What a session's own page is handed for its Insights tab: the same four
/// requests as Home's, here for the one session the page is for, and the wall
/// clock the tab reads its times and its mark deadlines against. The transport's
/// clock is monotonic and says nothing of the weekday a card was written on.
pub type Local {
  Local(
    /// The owner's `insights.switch`, or none for any other page. It answers once.
    switch: Option(fn(Switch, fn(Switched) -> Nil) -> Nil),
    /// Reads this session's head, its row and what it needs, and delivers them as
    /// a context of that one session.
    reads: Insights,
    /// The wall clock, in Unix milliseconds.
    clock: fn() -> Int,
  )
}

/// The Insights page as Home holds it.
pub type Pane {
  Pane(
    /// The page's own state: its filter, its open card and the marks being saved.
    state: insights.State,
    /// The saves in flight.
    host: host.Host,
    /// What the page is planned from. It is empty until the first read answers.
    context: rule.Context,
    /// The source records read for opened cards.
    sources: Dict(rule.CardKey, Sources),
    /// The cards whose records were asked for, so a card that stays open asks
    /// once. A card whose read was refused leaves it when it closes, so opening
    /// it again asks again. A reply is applied only for a card in it.
    asked: Set(rule.CardKey),
    /// The tab's switch: `Unowned` until the page is told it holds the capability.
    control: insights.Control,
  )
}

/// What the owner's tab asks of the daemon's `insights.switch`.
pub type Switch {
  /// Read the recipient the route would send to, to show it for approval.
  ReadRecipient

  /// Turn on for the recipient the owner approved, exactly as the daemon sent it.
  TurnOn(recipient: JsonValue)

  /// Turn off.
  TurnOff

  /// Delete this session's insights: the cards, the saved copy and every
  /// reader's marks. The transcript is not touched.
  Delete
}

/// How a switch ended, as the page needs to know it.
pub type Switched {
  /// The daemon turned insights on.
  SwitchedOn

  /// The daemon turned insights off.
  SwitchedOff

  /// The daemon deleted the session's insights, which are now off.
  Deleted

  /// The daemon named the recipient it would send to, with its sentence, and
  /// wants it approved.
  Approval(recipient: JsonValue, words: String)

  /// No `summarize` model is routed.
  NoSummarizeRoute

  /// The daemon refused, in these words.
  Declined(words: String)
}

/// What Home must ask the daemon for, in order.
pub type Action {
  /// Read the context again.
  Read

  /// Read the records one card cites.
  ReadSource(key: rule.CardKey)

  /// Store one card's mark.
  Save(change: insights.MarkChange)

  /// Mark these sessions caught up.
  MarkAll(marks: List(rule.Marking))

  /// Switch insights, through the owner's capability.
  Switch(change: Switch)

  /// Take the reader to a session's own page. An ask's link and a session's link
  /// both mean this, and the home already knows how to open a session.
  OpenSession(session: String)
}

/// A page that has read nothing. `clock` is the time its times are read
/// against, in milliseconds.
///
/// ## Examples
///
/// ```gleam
/// let pane = insights_pane.open(0)
/// assert insights_host.pending(pane.host) == 0
/// ```
pub fn open(clock: Int) -> Pane {
  Pane(
    state: insights.start(insights.NowOff, clock),
    host: host.new(),
    context: rule.Context(
      sessions: [],
      needs: [],
      heads: [],
      rows: [],
      failed: [],
    ),
    sources: dict.new(),
    asked: set.new(),
    control: insights.Unowned,
  )
}

/// What the page draws from: the plan of the context and the records read.
///
/// ## Examples
///
/// ```gleam
/// let page = insights_pane.page(insights_pane.open(0))
/// assert page.plan.cards == []
/// ```
pub fn page(pane: Pane) -> insights.Page {
  insights.Page(plan: rule.plan(pane.context), sources: pane.sources)
}

/// The page, drawn.
///
/// ## Examples
///
/// ```gleam
/// // insights_pane.view(insights_pane.open(0))
/// ```
pub fn view(pane: Pane) -> Element(insights.Message) {
  insights.view(page(pane), pane.state)
}

/// The session tab, drawn: the same cards as the page, in one column under a
/// head for the one session the context holds (`insights_view.tab`).
///
/// ## Examples
///
/// ```gleam
/// // insights_pane.tab_view(insights_pane.open(0))
/// ```
pub fn tab_view(pane: Pane) -> Element(insights.Message) {
  insights.tab(page(pane), pane.state, pane.control)
}

/// When the host needs the next `ticked`, in milliseconds on the caller's
/// clock, or `None` when no save waits.
///
/// ## Examples
///
/// ```gleam
/// assert insights_pane.deadline(insights_pane.open(0)) == None
/// ```
pub fn deadline(pane: Pane) -> Option(Int) {
  host.next_deadline(pane.host)
}

/// Applies one message of the page. A card that was opened asks for its records
/// once, and a mark asks the host to start a save.
///
/// ## Examples
///
/// ```gleam
/// let #(_, actions) = insights_pane.update(pane, insights_view.NowToggled, 0)
/// assert actions == []
/// ```
pub fn update(
  pane: Pane,
  message: insights.Message,
  now: Int,
) -> #(Pane, List(Action)) {
  case message {
    insights.TurnOnAsked
    | insights.TurnOnApproved
    | insights.TurnOnCancelled
    | insights.TurnOffPressed
    | insights.DeleteAsked
    | insights.DeleteConfirmed
    | insights.DeleteCancelled -> switching(pane, message)
    _ -> updated(pane, message, now)
  }
}

/// The messages that are not the switch's: the state moves, and an event may
/// leave the page.
fn updated(
  pane: Pane,
  message: insights.Message,
  now: Int,
) -> #(Pane, List(Action)) {
  let #(state, event) = insights.update(page(pane), pane.state, message)
  let pane = Pane(..pane, state:)

  // An event leaves the page only when the message made one.
  let #(pane, actions) = case event {
    Some(event) -> happened(pane, event, now)
    None -> #(pane, [])
  }

  // A card that is open and has no records asked for yet asks now.
  let #(pane, wanted) = pane |> released |> sourcing
  #(pane, list.append(actions, wanted))
}

/// A card whose read was refused is forgotten once it is no longer the open
/// card, so that opening it again asks again, once. While it stays open it is
/// not asked for, so a refusal is never retried by a redraw.
fn released(pane: Pane) -> Pane {
  let closed =
    dict.keys(pane.state.refused)
    |> list.filter(fn(key) { pane.state.open_card != Some(key) })

  Pane(
    ..pane,
    asked: list.fold(closed, pane.asked, set.delete),
    state: insights.State(
      ..pane.state,
      refused: list.fold(closed, pane.state.refused, dict.delete),
    ),
  )
}

/// The open card's records are asked for once. Opening another card asks again,
/// and reopening this one does not.
fn sourcing(pane: Pane) -> #(Pane, List(Action)) {
  // Only an open card whose records were not asked for asks for them.
  case pane.state.open_card {
    Some(key) ->
      case set.contains(pane.asked, key) {
        True -> #(pane, [])
        False -> #(Pane(..pane, asked: set.insert(pane.asked, key)), [
          ReadSource(key),
        ])
      }
    None -> #(pane, [])
  }
}

/// What an event of the page asks for. Open now's setting is the page's own for
/// its life, so it asks for nothing.
fn happened(
  pane: Pane,
  event: insights.Event,
  now: Int,
) -> #(Pane, List(Action)) {
  case event {
    insights.CardMarkChanged(change) ->
      run(pane, host.update(pane.host, host.Pressed(change, now)))
    insights.CaughtUp(marks) -> #(pane, [MarkAll(marks)])
    insights.NowRemembered(_) -> #(pane, [])
    insights.AskRequested(session) | insights.SessionRequested(session) -> #(
      pane,
      [OpenSession(session)],
    )
  }
}

/// New data arrived. The host drops every save whose row changed generation or
/// lineage, and the page is planned from the new context from now on.
///
/// A read the daemon refused or could not decode arrives as a session with no
/// head, or one listed as failed. The page keeps what it last read for such a
/// session (see `kept`), so a session's cards change only when the daemon sends
/// newer ones.
///
/// ## Examples
///
/// ```gleam
/// let #(pane, actions) = insights_pane.heard(pane, context, 0)
/// assert actions == []
/// ```
pub fn heard(
  pane: Pane,
  context: rule.Context,
  now: Int,
) -> #(Pane, List(Action)) {
  let context = kept(pane.context, context)
  let views = list.map(context.rows, fn(row) { #(row.session, row.view) })
  let pane = Pane(..pane, context:)
  let #(next, actions) = run(pane, host.update(pane.host, host.Rows(views)))

  // The page reads its times against the clock of the moment the data arrived.
  #(Pane(..next, state: insights.State(..next.state, clock: now)), actions)
}

/// The fresh context with what the page last read put back for each listed
/// session that the fresh read did not deliver: a head missing from it, or a row
/// missing and either listed as failed or left without a fresh head.
///
/// The invariant is that a session's head and row are only ever replaced by
/// newer ones. The daemon's allowance of reads refuses a re-read whenever the
/// page has asked recently, and a refusal says nothing about the session, so
/// letting it erase the cards would turn a busy moment into "not read" or
/// "could not be read" for a session the page was showing. A session never
/// read has nothing to put back, and stays missing or failed.
///
/// The daemon reads heads first, so the usual refusal is of the heads. A
/// session with no head is not read, so the fresh read neither asks for its
/// cards nor lists it as failed; its old row must come back with its old head,
/// or the page would wait for cards that nobody is reading.
///
/// ## Examples
///
/// ```gleam
/// // insights_pane.kept(old, fresh) keeps the old row of a session the fresh
/// // read did not deliver.
/// ```
pub fn kept(previous: rule.Context, fresh: rule.Context) -> rule.Context {
  let listed = list.map(fresh.sessions, fn(known) { known.session })
  let headed = list.map(fresh.heads, fn(head) { head.session })
  let rowed = list.map(fresh.rows, fn(row) { row.session })

  // Only a listed session without a fresh head or row takes the old one.
  let old_heads =
    list.filter(previous.heads, fn(head) {
      list.contains(listed, head.session)
      && !list.contains(headed, head.session)
    })
  let old_rows =
    list.filter(previous.rows, fn(row) {
      list.contains(listed, row.session)
      && !list.contains(rowed, row.session)
      && {
        list.contains(fresh.failed, row.session)
        || !list.contains(headed, row.session)
      }
    })
  let restored = list.map(old_rows, fn(row) { row.session })

  rule.Context(
    ..fresh,
    heads: list.append(fresh.heads, old_heads),
    rows: list.append(fresh.rows, old_rows),
    failed: list.filter(fresh.failed, fn(session) {
      !list.contains(restored, session)
    }),
  )
}

/// The records of a card arrived. A failed read leaves the card without them
/// and keeps the words it failed with, for the card to say.
///
/// ## Examples
///
/// ```gleam
/// let pane = insights_pane.sourced(pane, key, Error("The read failed."))
/// ```
pub fn sourced(
  pane: Pane,
  key: rule.CardKey,
  read: Result(Sources, String),
) -> Pane {
  // A reply for a card nobody asked about, or one that was forgotten, is stale.
  case read, set.contains(pane.asked, key) {
    _, False -> pane
    Error(words), True ->
      case pane.state.open_card == Some(key) {
        True ->
          Pane(
            ..pane,
            state: insights.State(
              ..pane.state,
              refused: dict.insert(pane.state.refused, key, words),
            ),
          )

        // A card that closed before its refusal arrived has nothing to say it
        // on, so it is simply asked again when it opens.
        False -> Pane(..pane, asked: set.delete(pane.asked, key))
      }
    Ok(sources), True ->
      Pane(
        ..pane,
        sources: dict.insert(
          pane.sources,
          rule.CardKey(sources.session, sources.id),
          sources,
        ),
      )
  }
}

/// The daemon replied to the one save of a card.
///
/// ## Examples
///
/// ```gleam
/// let #(pane, actions) = insights_pane.replied(pane, key, host.Refused)
/// ```
pub fn replied(
  pane: Pane,
  key: rule.CardKey,
  reply: host.Reply,
) -> #(Pane, List(Action)) {
  run(pane, host.update(pane.host, host.Replied(key, reply)))
}

/// The clock reached the host's deadline or passed it.
///
/// ## Examples
///
/// ```gleam
/// let #(pane, actions) = insights_pane.ticked(pane, 20_000)
/// ```
pub fn ticked(pane: Pane, now: Int) -> #(Pane, List(Action)) {
  run(pane, host.update(pane.host, host.Ticked(now)))
}

/// Carries out the host's effects in the order it gave them.
fn run(
  pane: Pane,
  stepped: #(host.Host, List(host.Effect)),
) -> #(Pane, List(Action)) {
  let #(next, effects) = stepped

  list.fold(effects, #(Pane(..pane, host: next), []), fn(so_far, effect) {
    let #(pane, actions) = so_far

    // Each effect is one thing the host asks for, and the actions keep its order.
    case effect {
      host.Send(change) -> #(pane, list.append(actions, [Save(change)]))
      host.Reread(_) -> #(pane, list.append(actions, [Read]))
      host.Answered(key, outcome) -> #(settle(pane, key, outcome), actions)
    }
  })
}

/// A save ended. A kept mark goes into the data first and the answer reaches
/// the page after it, so the page draws the stored mark when the save stops
/// hiding it. Any other ending only answers.
fn settle(pane: Pane, key: rule.CardKey, outcome: host.Outcome) -> Pane {
  // Only a kept mark changes the data.
  let pane = case outcome {
    host.Kept(_) -> stored(pane, key)
    host.Refusal | host.TimedOut | host.Dropped -> pane
  }

  let #(state, _) =
    insights.update(
      page(pane),
      pane.state,
      insights.SaveAnswered(key, host.view_answer(outcome)),
    )

  Pane(..pane, state:)
}

/// Puts the mark the page pressed into its card in the data. The mark the host
/// keeps in `Kept` is a position of the session and not a card's mark, so the
/// card's mark is the one that was sent, which is the one the daemon stored.
fn stored(pane: Pane, key: rule.CardKey) -> Pane {
  // The mark that was sent is the one the page still holds for the card.
  case dict.get(pane.state.marks, key) {
    Ok(mark) -> {
      let rows =
        list.map(pane.context.rows, fn(row) {
          case row.session == key.session {
            True ->
              insights_feed.Row(
                ..row,
                cards: list.map(row.cards, fn(card) {
                  case card.id == key.card {
                    True -> insights_feed.Card(..card, mark:)
                    False -> card
                  }
                }),
              )
            False -> row
          }
        })

      Pane(..pane, context: rule.Context(..pane.context, rows:))
    }
    Error(Nil) -> pane
  }
}

/// Tells the pane its page holds the owner's switch, so the tab draws the
/// controls. A pane is told once, when the page opens.
///
/// ## Examples
///
/// ```gleam
/// // insights_pane.owned(insights_pane.open(0))
/// ```
pub fn owned(pane: Pane) -> Pane {
  Pane(..pane, control: insights.Resting)
}

/// One of the owner's switch presses. Each moves the control only from the
/// state that offers it, so a press that arrives out of turn, after the answer
/// or on a page that holds no switch, changes nothing.
fn switching(pane: Pane, message: insights.Message) -> #(Pane, List(Action)) {
  // The state the press is for decides what it does.
  case pane.control, message {
    insights.Resting, insights.TurnOnAsked
    | insights.Stopped(_), insights.TurnOnAsked
    -> #(Pane(..pane, control: insights.Reading), [Switch(ReadRecipient)])

    insights.Approving(recipient:, ..), insights.TurnOnApproved -> #(
      Pane(..pane, control: insights.Turning),
      [Switch(TurnOn(recipient))],
    )

    insights.Approving(..), insights.TurnOnCancelled
    | insights.Stopped(_), insights.TurnOnCancelled
    -> #(Pane(..pane, control: insights.Resting), [])

    insights.Resting, insights.TurnOffPressed -> #(
      Pane(..pane, control: insights.Turning),
      [Switch(TurnOff)],
    )

    // Deleting asks twice: the menu opens the confirmation, and only the
    // confirmation's own button sends the request.
    insights.Resting, insights.DeleteAsked
    | insights.DeleteStopped(_), insights.DeleteAsked
    -> #(Pane(..pane, control: insights.Confirming), [])

    insights.Confirming, insights.DeleteConfirmed -> #(
      Pane(..pane, control: insights.Deleting),
      [Switch(Delete)],
    )

    insights.Confirming, insights.DeleteCancelled
    | insights.DeleteStopped(_), insights.DeleteCancelled
    -> #(Pane(..pane, control: insights.Resting), [])

    _, _ -> #(pane, [])
  }
}

/// The daemon's answer to a switch. A switch that took effect reads the data
/// again, so the tab shows the new state; a recipient that came back after the
/// owner had approved one means the route changed, and is asked for again.
///
/// ## Examples
///
/// ```gleam
/// // insights_pane.switched(pane, insights_pane.SwitchedOff)
/// ```
pub fn switched(pane: Pane, answer: Switched) -> #(Pane, List(Action)) {
  // A page that holds no switch asked for none, so any answer is ignored.
  case pane.control {
    insights.Unowned -> #(pane, [])
    control -> {
      let resting = Pane(..pane, control: insights.Resting)

      // The answer names what the control becomes.
      case answer {
        SwitchedOn | SwitchedOff -> #(resting, [Read])
        Deleted -> #(forgotten(resting), [Read])
        Approval(recipient:, words:) -> #(
          Pane(
            ..pane,
            control: insights.Approving(recipient:, words:, ask: case control {
              insights.Turning -> insights.AskedAgain
              _ -> insights.FirstAsk
            }),
          ),
          [],
        )
        NoSummarizeRoute -> #(
          Pane(
            ..pane,
            control: insights.Stopped(
              "No summarize model is routed, so insights cannot be turned on. Route one, then try again.",
            ),
          ),
          [],
        )
        Declined(words:) -> #(
          Pane(..pane, control: case control {
            insights.Deleting -> insights.DeleteStopped(words:)
            _ -> insights.Stopped(words:)
          }),
          [],
        )
      }
    }
  }
}

/// The pane after its insights were deleted: no card is open, and no record,
/// head or row that was read is kept, because the cards they belonged to are
/// gone and a follow-up read that is refused must not draw them again.
fn forgotten(pane: Pane) -> Pane {
  Pane(
    ..pane,
    context: rule.Context(..pane.context, heads: [], rows: [], failed: []),
    sources: dict.new(),
    asked: set.new(),
    state: insights.State(..pane.state, open_card: None, refused: dict.new()),
  )
}
