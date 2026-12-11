//// The owner's switch of one resident session: turning insights on for the
//// recipient the owner saw, and turning them off (protocol-change/135,
//// sections 7 and 9).
////
//// ## Flow
////
//// `apply` → `turned_on` / `turned_off` → `approving` → `written`
////
//// 1. `apply` dispatches the change.
//// 2. `turned_on` needs a daemon that can make insights, an explicit
////    summarize route now, and the recipient of the press equal field by
////    field to the route's. It then stores the approval and the custody
////    token (commit **E** or **C**).
//// 3. `turned_off` stores off. It needs no route and no daemon call, so it
////    works with the development flag off.
//// 4. `written` retries a commit that met a cell the machine had just moved,
////    up to three times: an owner's press is rare and the machine's own
////    control write is short.
////
//// Nothing here sends anything. Approving a recipient is what permits the
//// machine to send, and the machine compares the stored recipient and custody
//// with the current ones again before every request.

import client/catalog.{type Catalog}
import client/insight_recipient.{type Recipient}
import client/insight_route
import client/session_insight/control
import client/session_insight/host.{type Host}
import client/session_insight/store
import core/ids
import gleam/option.{type Option, None, Some}
import gleam/result
import runtime/api
import session/session.{type Session}

/// How many times a commit that met a moved cell is built again.
const attempts = 3

/// What the owner asked for.
pub type Change {
  /// Turn on, for the recipient the owner was shown.
  TurnOn(recipient: Recipient)

  /// Turn off.
  TurnOff
}

/// Why a press changed nothing.
pub type Refusal {
  /// This host cannot make insights: no daemon, the development flag off, or
  /// a session that runs no side work.
  Unavailable

  /// No `summarize` role is routed to a usable entry.
  NoRoute

  /// The recipient of the press is not the one the route names now. The
  /// current one and the sentence that describes it are given so the owner can
  /// read it and press again.
  RouteChanged(current: Recipient, words: String)

  /// The session has moved away, so it has no custody to record.
  MovedAway

  /// The route's recipient is too long for the control cell.
  TooLong

  /// The store could not be read or written, or kept moving.
  Busy
}

/// What a press needs of one session.
pub type Deps {
  Deps(
    /// The session store, read directly.
    session: Session,
    /// The reserved-fact writer.
    writer: store.Writer,
    /// The catalogue this session routes by, which is the one its gateway was
    /// built from.
    catalogue: Catalog,
    /// The daemon's calls, present when insights can be made here.
    host: Option(Host),
    /// Told after a press changed the cell, so the machine acts at once.
    pressed: fn() -> Nil,
  )
}

/// Applies the owner's press.
///
/// ## Examples
///
/// ```gleam
/// // switch.apply(deps, switch.TurnOff) == Ok(Nil)
/// ```
pub fn apply(deps: Deps, change: Change) -> Result(Nil, Refusal) {
  // Turning on is checked against the route and the daemon; off is not.
  let applied = case change {
    TurnOn(recipient:) -> turned_on(deps, recipient)
    TurnOff -> turned_off(deps)
  }

  // Only a press that was stored is told to the machine.
  use Nil <- result.map(applied)

  deps.pressed()
}

/// Approves the recipient, after every check of section 9 that a press makes.
fn turned_on(deps: Deps, recipient: Recipient) -> Result(Nil, Refusal) {
  use host <- result.try(option.to_result(deps.host, Unavailable))
  use route <- result.try(
    insight_route.resolve(deps.catalogue, None)
    |> result.replace_error(NoRoute),
  )

  // The owner approves one recipient, compared field by field with the one the
  // text would go to now.
  use Nil <- result.try(approving(recipient, route))
  use custody <- result.try(host.custody() |> result.replace_error(MovedAway))
  let approval = control.Approved(recipient: route.recipient, custody:)

  written(attempts, deps, fn() {
    use held <- result.try(store.cells(deps.session))
    use leaf <- result.try(leaf_of(deps.session))
    store.switched_on(held, approval, leaf)
  })
}

/// Whether the recipient of the press is the one the route names now.
fn approving(
  recipient: Recipient,
  route: insight_route.Route,
) -> Result(Nil, Refusal) {
  case insight_recipient.same(recipient, route.recipient) {
    True -> Ok(Nil)
    False -> Error(RouteChanged(route.recipient, insight_route.words(route)))
  }
}

/// Stores off, reading only the control cell, so a damaged fact cannot keep
/// insights on.
fn turned_off(deps: Deps) -> Result(Nil, Refusal) {
  written(attempts, deps, fn() {
    use held <- result.try(store.control(deps.session))
    store.switched_off(held)
  })
}

/// The primary strand's leaf as text, or `""` for a strand with no entry.
fn leaf_of(session: Session) -> Result(String, store.Fault) {
  use found <- result.map(
    session.strand_leaf(session, "main")
    |> result.replace_error(store.Unavailable),
  )

  // A strand with no entry is recorded as no leaf.
  case option.then(found, fn(cell) { cell.value }) {
    Some(id) -> ids.entry_id_to_string(id)
    None -> ""
  }
}

/// Builds the edits and commits them, building again when a cell moved.
fn written(
  left: Int,
  deps: Deps,
  build: fn() -> Result(List(api.ReservedFactEdit), store.Fault),
) -> Result(Nil, Refusal) {
  let outcome = result.try(build(), store.commit(deps.writer, _))

  // A moved cell is read again; any other fault is the caller's to hear.
  case outcome {
    Ok(Nil) -> Ok(Nil)
    Error(store.Moved) if left > 1 -> written(left - 1, deps, build)
    Error(store.Unwritable(_)) -> Error(TooLong)
    Error(store.Moved)
    | Error(store.Unavailable)
    | Error(store.Damaged(_))
    | Error(store.CommitFailed(_)) -> Error(Busy)
  }
}
