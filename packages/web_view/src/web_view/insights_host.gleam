//// The Insights page's host: the state that holds the marks being saved and
//// answers each one exactly once.
////
//// The page (`view/insights_view`) draws a mark at once and sends one
//// `CardMarkChanged` event. It then waits for `SaveAnswered`, which only the
//// host may send. The page keeps no queue, no request id and no timer, so the
//// host owns everything that could make an answer late, double or wrong. This
//// module is that state and its transitions. It is pure: it performs no I/O,
//// owns no timer and reads no clock. The caller delivers every event, among
//// them the clock tick that ends a save, and carries out each `Effect` that
//// comes back.
////
//// ## Flow
////
//// 1. `new` makes an empty host.
//// 2. `update` takes one `Event` and returns the next host and the effects
////    the caller must carry out, in order.
//// 3. `pending` and `next_deadline` tell the caller whether a timer is needed.
////
//// ## One save for each card, one answer for each save
////
//// A `Pressed` event for a card with no save starts one. It remembers the
//// card's `Epoch` (the generation and lineage of the row's `view`) and a
//// deadline, and asks the caller to `Send` the change. Exactly one of these
//// ends it, and each removes it from the host:
////
//// - A `Replied` event for the card ends it with `Kept` or `Refusal`.
//// - A `Ticked` event at or after the deadline answers `TimedOut`.
//// - A `Rows` event whose view for the card's session has another generation
////   or lineage answers `Dropped`.
////
//// Because the save is removed when it is answered, a later reply, a second
//// tick or a repeated `Rows` finds no save and cannot answer again. A reply
//// that finds none changes nothing and asks only for a `Reread` of its
//// session, so a mark that did arrive late is read from the daemon and never
//// applied from here. A `Pressed` event for a card that already has a save
//// changes nothing and asks for nothing. The page never sends one, because its
//// buttons are disabled until the answer, and the first save's answer covers the
//// card either way.
////
//// ## Why a dropped save is not a failure
////
//// Card ids can be used again after a delete, and a new generation or lineage
//// has new cards. A failure drawn on the card of that id would be about
//// another card. So `view_answer` turns `Dropped` into the page's `Saved`,
//// which removes the mark that was being saved, draws the data's mark and says
//// nothing. The reply's mark is not stored for a dropped save. A save that
//// failed or timed out on the same lineage is `Failed`, and the page says so
//// only if the card is still on its page.
////
//// ## What the caller must do with an answer
////
//// For `Answered(key, Kept(mark))` the caller first puts `mark` into the data
//// it gives the page, then dispatches `SaveAnswered(key, view_answer(...))`. For
//// every other outcome it only dispatches the answer. This order is the
//// contract's: the page then draws the stored mark from its data as soon as the
//// save no longer hides it.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/string
import web_view/insights_feed as feed
import web_view/insights_rule as rule
import web_view/view/insights_view as insights

/// How long a save may wait for its reply, in milliseconds. A first value.
pub const save_timeout_ms = 10_000

/// The part of a row's `view` token that decides whether a save still means
/// what the reader pressed. The token is
/// `<generation>.<lineage>.<revision>.<nonce>` (protocol-change/135); a
/// revision change is an ordinary update and is not part of the epoch.
pub type Epoch {
  Epoch(generation: String, lineage: String)
}

/// One save in flight: the epoch it was pressed in and the time after which no
/// reply is a failure.
type Save {
  Save(epoch: Epoch, deadline: Int)
}

/// The saves in flight, at most one for each card.
pub opaque type Host {
  Host(saves: Dict(rule.CardKey, Save))
}

/// Why a reply says what it does.
pub type Reply {
  /// The daemon stored the mark, or cleared it with `None`. It is the mark
  /// the daemon returned (protocol-change/135).
  Stored(mark: Option(feed.Mark))

  /// The daemon refused the mark or the request failed.
  Refused
}

/// What the caller tells the host.
pub type Event {
  /// The page sent `CardMarkChanged`. `now` is the caller's clock in
  /// milliseconds.
  Pressed(change: insights.MarkChange, now: Int)

  /// A reply for the one save of a card arrived.
  Replied(key: rule.CardKey, reply: Reply)

  /// New rows arrived, as each row's session and `view`.
  Rows(views: List(#(String, String)))

  /// The clock moved to `now`. The caller delivers it at `next_deadline`.
  Ticked(now: Int)
}

/// How a save ended. Each save ends once.
pub type Outcome {
  /// The daemon stored the mark.
  Kept(mark: Option(feed.Mark))

  /// The daemon refused it.
  Refusal

  /// No reply came before the deadline.
  TimedOut

  /// The row's generation or lineage changed, so the save is not about a card
  /// of the new data.
  Dropped
}

/// What the caller carries out, in the order given.
pub type Effect {
  /// Send this change to the daemon.
  Send(change: insights.MarkChange)

  /// A save ended. For `Kept` the mark goes into the page's data first.
  Answered(key: rule.CardKey, outcome: Outcome)

  /// Read the session's cards again: a reply came when no save waited for it.
  Reread(session: String)
}

/// A host with no save in flight.
///
/// ## Examples
///
/// ```gleam
/// pending(new())
/// // -> 0
/// ```
pub fn new() -> Host {
  Host(saves: dict.new())
}

/// How many saves are in flight.
///
/// ## Examples
///
/// ```gleam
/// pending(new())
/// // -> 0
/// ```
pub fn pending(host: Host) -> Int {
  dict.size(host.saves)
}

/// The earliest deadline of any save in flight, which is when the caller
/// should deliver a `Ticked` event. `None` means no timer is needed.
///
/// ## Examples
///
/// ```gleam
/// next_deadline(new())
/// // -> None
/// ```
pub fn next_deadline(host: Host) -> Option(Int) {
  dict.values(host.saves)
  |> list.map(fn(save) { save.deadline })
  |> list.reduce(int.min)
  |> option.from_result
}

/// The epoch of a `view` token, or an error when the token is not four
/// non-empty parts joined by dots.
///
/// ## Examples
///
/// ```gleam
/// epoch_of("3.5.12.ab01")
/// // -> Ok(Epoch("3", "5"))
/// epoch_of("")
/// // -> Error(Nil)
/// ```
pub fn epoch_of(view: String) -> Result(Epoch, Nil) {
  let parts = string.split(view, ".")

  // A token is four parts, none empty. Only the first two are kept.
  case parts, list.contains(parts, "") {
    [generation, lineage, _, _], False -> Ok(Epoch(generation:, lineage:))
    _, _ -> Error(Nil)
  }
}

/// The page's answer for an outcome. A dropped save is `Saved`, which removes
/// the mark that was being saved and says nothing, because a card of the same
/// id in the new data is another card.
///
/// ## Examples
///
/// ```gleam
/// view_answer(TimedOut)
/// // -> insights.Failed
/// ```
pub fn view_answer(outcome: Outcome) -> insights.Answer {
  case outcome {
    Kept(_) | Dropped -> insights.Saved
    Refusal | TimedOut -> insights.Failed
  }
}

/// Takes one event and returns the next host and what to carry out.
///
/// ## Examples
///
/// ```gleam
/// let #(host, effects) = update(new(), Ticked(now: 0))
/// // host has no save, and effects is []
/// ```
pub fn update(host: Host, event: Event) -> #(Host, List(Effect)) {
  case event {
    Pressed(change, now) -> pressed(host, change, now)
    Replied(key, reply) -> replied(host, key, reply)
    Rows(views) -> rows(host, views)
    Ticked(now) -> ticked(host, now)
  }
}

/// A press starts a save when the card has none and its view is readable. A
/// view that cannot be read cannot be compared later, so the press is answered
/// at once and nothing is sent.
fn pressed(
  host: Host,
  change: insights.MarkChange,
  now: Int,
) -> #(Host, List(Effect)) {
  let key = rule.CardKey(change.session, change.card)

  // A card that already has a save keeps it, so the answer that comes can only
  // be for that press. Otherwise the view decides whether a save can start.
  case dict.has_key(host.saves, key), epoch_of(change.view) {
    True, _ -> #(host, [])
    False, Error(Nil) -> #(host, [Answered(key, Refusal)])
    False, Ok(epoch) -> {
      let save = Save(epoch:, deadline: now + save_timeout_ms)
      #(Host(saves: dict.insert(host.saves, key, save)), [Send(change)])
    }
  }
}

/// A reply ends the card's save. With no save to end, it is the late or
/// repeated reply that must not move anything, and the session is read again.
fn replied(
  host: Host,
  key: rule.CardKey,
  reply: Reply,
) -> #(Host, List(Effect)) {
  // The save is removed in the same step that answers it, so no second reply
  // can find it.
  case dict.has_key(host.saves, key) {
    False -> #(host, [Reread(key.session)])
    True -> {
      let outcome = outcome_of(reply)

      #(Host(saves: dict.delete(host.saves, key)), [Answered(key, outcome)])
    }
  }
}

/// What a reply says, as the outcome of the save it ends.
fn outcome_of(reply: Reply) -> Outcome {
  // Each reply is one of the daemon's two answers.
  case reply {
    Stored(mark) -> Kept(mark)
    Refused -> Refusal
  }
}

/// New rows drop every save whose session now has a view with another epoch.
/// A session with no row in the list keeps its saves, because a card that left
/// the page does not change what its save means.
fn rows(host: Host, views: List(#(String, String))) -> #(Host, List(Effect)) {
  let changed = fn(key: rule.CardKey, save: Save) {
    list.any(views, fn(row) {
      row.0 == key.session && epoch_of(row.1) != Ok(save.epoch)
    })
  }

  ended(host, changed, Dropped)
}

/// A tick times out every save whose deadline has come.
fn ticked(host: Host, now: Int) -> #(Host, List(Effect)) {
  ended(host, fn(_, save: Save) { save.deadline <= now }, TimedOut)
}

/// Ends the saves that `chosen` picks with one outcome, in the order of their
/// keys, so the same events always give the same effects.
fn ended(
  host: Host,
  chosen: fn(rule.CardKey, Save) -> Bool,
  outcome: Outcome,
) -> #(Host, List(Effect)) {
  let #(gone, kept) =
    dict.to_list(host.saves)
    |> list.partition(fn(entry) { chosen(entry.0, entry.1) })

  let keys =
    list.map(gone, fn(entry) { entry.0 })
    |> list.sort(fn(a, b) {
      string.compare(a.session <> "/" <> a.card, b.session <> "/" <> b.card)
    })

  #(
    Host(saves: dict.from_list(kept)),
    list.map(keys, fn(key) { Answered(key, outcome) }),
  )
}
