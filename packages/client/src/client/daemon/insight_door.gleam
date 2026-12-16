//// The daemon's door for the Insights feed's reads and marks
//// (protocol-change/135, sections 7 and 8).
////
//// A head is one line of facts about one session's saved insights: whether
//// they are current, how many records are newer, how many cards are new to
//// this reader, and how many open rows wait. A row is that session's cards for
//// this reader. Both are built from what the catalogue holds, and never by
//// asking the session. A mark is the reader's own, on one card or on the point
//// a row offered. This module decides who may ask, how often a read may be
//// made, and how a request becomes a reply. It runs no tool, calls no model and
//// sends nothing off the machine.
////
//// `sessions.insight_heads`, `sessions.insight_cards`, `insights.mark`,
//// `insights.caught_up`, `insights.switch`, `insights.source` and
//// `insights.delete` are served here. Only `insights.budget` is not. `route` says
//// which other commands answer `unavailable` while the development flag is off
//// and which stay unknown commands.
////
//// ## Flow
////
//// `route` → `heads` / `cards` → `reserved` → `held` → `head_of` / `row_for`;
//// `route` → `set_mark` / `caught_up`; `route` → `source` → `reserved`; and
//// for the switch and the delete `route` → `switched` / `erased` → `owned`
////
//// 1. `route` decides, from the flag and the command's name alone, whether a
////    message is the daemon's to answer. A message that is not keeps the
////    answer `protocol.decode` gave it, so a daemon with the flag off is
////    unchanged except for the commands 135 says refuse as unavailable.
//// 2. The caller checks the epoch, and then calls `heads`, `cards`,
////    `set_mark` or `caught_up`.
//// 3. A read takes one of the credential's reads from the allowance
////    (`reserved`), keyed by the authenticated credential and by nothing in the
////    request, before any registry call. A command is not counted (135, section
////    7, and test 33).
//// 4. `held` asks the registry, for each named session and again for every
////    request, whether this credential holds it. A session it does not hold is
////    left out of a reply of many sessions, which is the answer for a session
////    that does not exist, and is refused as not found by `set_mark`.
//// 5. For heads the registry reads the copy columns and the reader's mark for
////    the held sessions, and `head_of` makes each head. A session with no copy,
////    and one whose stored cards column cannot be read, has no head, which the
////    app reads as "not read". A count made from fewer entries than the copy has
////    would say the reader is caught up, so a damaged column gives no count.
//// 6. For cards the registry reads one view at a time (`row_for`), and the
////    rows module builds each row before the next view is read.
//// 7. A mark reaches the catalogue only with the view token of the copy the
////    reader saw. A card that is set must also be in that view.
////
//// ## Who the reader is
////
//// The reader's id is the authenticated principal's. The request body has no
//// such member, and a `reader` member in it is not read: `decode_insight`
//// reads the members it names and no others.
////
//// ## The switch
////
//// `insights.switch` is the owner's, and writes the resident session's store.
//// `switched` checks the authority at that moment, and then hands the change
//// to the session, which checks the route, the recipient and the custody and
//// commits (`client/session_insight/switch`). Turning off needs no route and
//// works with the flag off; turning on does not.
////
//// ## The source and the delete
////
//// `insights.source` is a read: it spends one of the credential's reads, asks
//// `manager.session_authority` (a session not held is `not_found`, for an
//// observer too, who may read), and then asks the resident session for the
//// records behind one id. A session that is not running is `not_resident`.
//// `insights.delete` is the owner's, works with the flag off, and has two
//// halves. `erased` has the resident session remove its stored cells and
//// raise the generation (`client/session_insight/erase`), and then writes
//// the catalogue's stub of the next generation with `manager.insight_erase`,
//// which removes the copy's cards and view and every reader's marks. A session
//// that never switched insights on stores nothing and gets no stub.
////
//// ## What a refusal says
////
//// A fixed code and fixed words. Neither names a session. A press whose
//// recipient is not the route's carries the route's current recipient and its
//// sentence, so the owner can read it and press again: no read of a session's
//// recipient is served yet.

import client/daemon/attention_door.{type Refusal, Refusal}
import client/daemon/insight_allowance
import client/daemon/insight_rows
import client/daemon/manager
import client/daemon/protocol
import client/insight_recipient
import client/insights_settings.{type Development}
import client/session_insight/erase
import client/session_insight/sources
import client/session_insight/switch
import core/json.{type JsonValue}
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import host/bootstrap
import session_view/insight/card
import session_view/insight/copy
import session_view/insight/input
import session_view/insight/reply
import storage/access
import storage/insights
import weft/actor

/// The words of the refusal a daemon with the flag off gives.
pub const disabled_words = "insights are not enabled on this daemon"

/// The words of the refusal for a reader with no allowance left.
pub const busy_words = "Insights were read a moment ago; try again shortly."

/// The words of the refusal for a page that marked too often.
pub const marks_busy_words = "Marks were saved a moment ago; try again shortly."

/// The words for a read the catalogue could not answer.
pub const unreadable_words = "Insights could not be read."

/// The words for a deletion whose copy the catalogue could not replace. The
/// store's cells are gone, so pressing again finishes it.
const unstored_insight_words = "The saved copy could not be replaced; try again."

/// The words for a mark the catalogue could not store.
pub const unstored_words = "The mark could not be saved."

/// The words for a view that is no longer the session's current copy.
pub const stale_words = "These cards have changed; read them again."

/// What the daemon holds for the door: the flag, and the one process that
/// counts reads and the web page's marks.
pub opaque type Door {
  Door(
    development: Development,
    reserve: fn(Spend, String, Int) -> Verdict,
    clock: fn() -> Int,
    press: Press,
    erase: Erase,
    source: Source,
  )
}

/// The owner's press applied to a running session, by its id.
pub type Press =
  fn(String, switch.Change) -> Result(Nil, PressRefused)

/// The owner's deletion applied to a running session, by its id.
pub type Erase =
  fn(String) -> Result(erase.Outcome, Running(erase.Refusal))

/// The records behind a card of a running session, by its id and the card's.
pub type Source =
  fn(String, String) -> Result(List(reply.Record), Running(sources.Refusal))

/// Why a command did not reach a running session, or what it refused.
pub type Running(refusal) {
  /// The session is not running, so its store cannot be read or written.
  NotRunning

  /// The running session refused it.
  Declined(refusal)
}

/// What the daemon can ask of a running session by its id.
pub type Reach {
  Reach(press: Press, erase: Erase, source: Source)
}

/// Why a press did not reach a session or changed nothing.
pub type PressRefused {
  /// The session is not running, so its store cannot be written.
  NotResident

  /// The running session refused it.
  Refused(switch.Refusal)
}

/// A press's refusal with what the reply carries beside its fixed words.
pub type SwitchRefusal {
  SwitchRefusal(
    /// The code and words.
    refusal: Refusal,
    /// For a changed route, the current recipient and its sentence.
    detail: List(#(String, JsonValue)),
  )
}

/// Which book a place is taken from. The two are counted apart, so that marking
/// many cards never leaves a reader unable to read them.
type Spend {
  /// The reads of 135, section 7, from a socket or from the web page.
  ReadPlace

  /// The web page's two mark closures (protocol-change/051, the addendum on the
  /// Insights pane). A control socket's mark commands take nothing.
  PageMarkPlace
}

/// The two books, each with the one window of `insight_allowance`.
type Books {
  Books(reads: insight_allowance.Book, marks: insight_allowance.Book)
}

/// What the allowance said, as the door sees it.
type Verdict =
  insight_allowance.Verdict

/// What the daemon does with one control message that `protocol.decode`
/// refused.
pub type Route {
  /// `sessions.insight_heads`, decoded, with the flag on.
  ReadHeads(id: Int, sessions: List(String), epoch: String)

  /// `sessions.insight_cards`, decoded, with the flag on.
  ReadCards(id: Int, sessions: List(String), epoch: String)

  /// `insights.mark`, decoded, with the flag on.
  SetMark(
    id: Int,
    session: String,
    card: String,
    mark: protocol.InsightMarkKind,
    view: protocol.InsightView,
    epoch: String,
  )

  /// `insights.caught_up`, decoded, with the flag on.
  CatchUp(id: Int, marks: List(protocol.InsightCaughtUpMark), epoch: String)

  /// `insights.source`, decoded, with the flag on.
  ReadSource(id: Int, session: String, source: String, epoch: String)

  /// `insights.delete`, decoded, with the flag on or off.
  EraseInsights(id: Int, session: String, epoch: String)

  /// `insights.switch`, decoded: off in either mode, on only with the flag on.
  ChangeSwitch(
    id: Int,
    session: String,
    change: protocol.InsightSwitchChange,
    epoch: String,
  )

  /// An Insights command with the flag off: the answer is `unavailable`, once
  /// the epoch has been checked.
  Disabled(id: Int, epoch: String)

  /// An Insights command of the daemon's whose body is not valid.
  Malformed(fault: protocol.Fault)

  /// Not the door's: the answer is the one `decode` gave.
  Unsupported
}

/// A door for a daemon with the flag off. It counts nothing.
///
/// ## Examples
///
/// ```gleam
/// let door = insight_door.off()
/// ```
pub fn off() -> Door {
  Door(
    insights_settings.DevelopmentOff,
    fn(_, _, _) { insight_allowance.Admitted },
    bootstrap.system_time_ms,
    no_press,
    no_erase,
    no_source,
  )
}

/// A door with no running sessions answers every press as not running.
fn no_press(_: String, _: switch.Change) -> Result(Nil, PressRefused) {
  Error(NotResident)
}

/// A door with no running sessions answers every deletion as not running.
fn no_erase(_: String) -> Result(erase.Outcome, Running(erase.Refusal)) {
  Error(NotRunning)
}

/// A door with no running sessions answers every read as not running.
fn no_source(
  _: String,
  _: String,
) -> Result(List(reply.Record), Running(sources.Refusal)) {
  Error(NotRunning)
}

/// The door with the daemon's way to press a running session's switch. It is
/// given with the flag off too, because turning off works then.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.with_switch(insight_door.off(), press)
/// ```
pub fn with_switch(door: Door, press: Press) -> Door {
  Door(..door, press:)
}

/// The door with the daemon's way to reach a running session for all three
/// commands that need one: the switch, the deletion and the sources. It is
/// given with the flag off too, because turning off and deleting work then.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.with_seam(insight_door.off(), reach)
/// ```
pub fn with_seam(door: Door, reach: Reach) -> Door {
  Door(..door, press: reach.press, erase: reach.erase, source: reach.source)
}

/// Starts the process that counts reads and returns the door that spends from
/// it. The process is linked to the caller, which is the daemon's startup.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(door) = insight_door.start(insights_settings.DevelopmentOn)
/// ```
pub fn start(development: Development) -> Result(Door, actor.StartError) {
  start_clocked(development, bootstrap.system_time_ms)
}

/// `start` with the clock the allowance reads, in Unix milliseconds. A test
/// passes a fixed one, so that a slow machine cannot move a request out of its
/// window.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.start_clocked(insights_settings.DevelopmentOn, fn() { 0 })
/// ```
pub fn start_clocked(
  development: Development,
  clock: fn() -> Int,
) -> Result(Door, actor.StartError) {
  actor.new(Books(insight_allowance.new(), insight_allowance.new()))
  |> actor.on_message(count)
  |> actor.start
  |> result.map(fn(running) {
    let counter = running.data
    Door(
      development,
      fn(spend, reader, now_ms) { reserve(counter, spend, reader, now_ms) },
      clock,
      no_press,
      no_erase,
      no_source,
    )
  })
}

/// Whether the door serves anything: the development flag it was started with.
///
/// ## Examples
///
/// ```gleam
/// assert insight_door.development(insight_door.off())
///   == insights_settings.DevelopmentOff
/// ```
pub fn development(door: Door) -> Development {
  door.development
}

/// Takes one of the places the web page has for its marks, 12 in 4,000 ms for
/// each credential, apart from its reads. A socket's `insights.mark` and
/// `insights.caught_up` do not come here, since protocol-change/135 counts no
/// command.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.reserve_page_mark(door, digest) == Ok(Nil)
/// ```
pub fn reserve_page_mark(
  door: Door,
  digest: access.Digest,
) -> Result(Nil, Refusal) {
  case door.reserve(PageMarkPlace, access.fingerprint(digest), door.clock()) {
    insight_allowance.Admitted -> Ok(Nil)
    insight_allowance.Refused -> Error(Refusal("unavailable", marks_busy_words))
  }
}

/// One request for a place, answered from the books.
type Message {
  Reserve(spend: Spend, reader: String, now_ms: Int, reply: Subject(Verdict))
}

/// Applies one request to its book and answers it. The answer is sent before
/// the next message is read, so two requests are never counted together.
fn count(books: Books, message: Message) -> actor.Next(Books, Message) {
  let Reserve(spend:, reader:, now_ms:, reply:) = message

  // Each kind of place has its own book, and the other is left as it is.
  let #(next, verdict) = case spend {
    ReadPlace -> {
      let #(book, verdict) =
        insight_allowance.admit(books.reads, reader, now_ms)
      #(Books(..books, reads: book), verdict)
    }
    PageMarkPlace -> {
      let #(book, verdict) =
        insight_allowance.admit(books.marks, reader, now_ms)
      #(Books(..books, marks: book), verdict)
    }
  }

  process.send(reply, verdict)
  actor.continue(next)
}

/// Asks the process for one place. A process that does not answer in a second
/// is a refusal, because a request that cannot be counted is not served.
fn reserve(
  subject: Subject(Message),
  spend: Spend,
  reader: String,
  now_ms: Int,
) -> Verdict {
  let reply = process.new_subject()
  process.send(subject, Reserve(spend, reader, now_ms, reply))

  // A verdict is the process's own answer. Silence is a refusal.
  case process.receive(reply, 1000) {
    Ok(verdict) -> verdict
    Error(Nil) -> insight_allowance.Refused
  }
}

/// Decides whether a message `protocol.decode` refused is the door's, from the
/// flag and the command's name.
///
/// With the flag on the heads, the cards, the source and the two mark commands
/// are the door's. With it off, the commands that 135 says answer `unavailable` are:
/// the reads, the two mark commands and the budget. `insights.switch` is routed
/// before this, by `switch_route`, and `insights.delete` by `delete_route`,
/// each with the flag on or off. A message whose body is not valid for a command
/// the door answers is `Malformed`, since 135 decodes before it checks the flag.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.route(door, frame) == insight_door.Unsupported
/// ```
pub fn route(door: Door, frame: String) -> Route {
  let name = protocol.command_name(frame)
  use <- bool.lazy_guard(name == Some("insights.switch"), fn() {
    switch_route(door.development, frame)
  })

  // Deleting never needs a route or the flag (135, section 7), so it is routed
  // before the flag is read.
  use <- bool.lazy_guard(name == Some("insights.delete"), fn() {
    delete_route(frame)
  })

  // A name the door does not answer under this flag keeps the unknown-command
  // refusal. One it does answer is decoded, so that a bad body is refused as
  // 135's order of checks says.
  case answers(door.development, name) {
    False -> Unsupported
    True ->
      case protocol.decode_insight(frame) {
        Error(fault) -> Malformed(fault)
        Ok(protocol.InsightRequest(id, command)) ->
          routed(door.development, id, command)
      }
  }
}

/// The route of `insights.switch`. Turning off is the door's with the flag on
/// or off; turning on with the flag off answers `unavailable`.
fn switch_route(development: Development, frame: String) -> Route {
  case protocol.decode_insight(frame) {
    Error(fault) -> Malformed(fault)
    Ok(protocol.InsightRequest(
      id,
      protocol.InsightSwitch(session:, change:, epoch:),
    )) ->
      case development, change {
        insights_settings.DevelopmentOn, _
        | insights_settings.DevelopmentOff, protocol.SwitchOff
        -> ChangeSwitch(id, session, change, epoch)
        insights_settings.DevelopmentOff, protocol.SwitchOn(..) ->
          Disabled(id, epoch)
      }
    Ok(_) -> Unsupported
  }
}

/// The route of `insights.delete`, which the door answers with the flag on or
/// off.
fn delete_route(frame: String) -> Route {
  case protocol.decode_insight(frame) {
    Error(fault) -> Malformed(fault)
    Ok(protocol.InsightRequest(id, protocol.InsightDelete(session:, epoch:))) ->
      EraseInsights(id, session, epoch)
    Ok(_) -> Unsupported
  }
}

/// Whether the door answers a command of this name under this flag.
fn answers(development: Development, name: Option(String)) -> Bool {
  case development, name {
    insights_settings.DevelopmentOn, Some(named) ->
      list.contains(served_names, named)
    insights_settings.DevelopmentOff, Some(named) ->
      list.contains(disabled_names, named)
    insights_settings.DevelopmentOn, None
    | insights_settings.DevelopmentOff, None
    -> False
  }
}

/// The commands the door answers while the flag is on.
const served_names = [
  "sessions.insight_heads", "sessions.insight_cards", "insights.source",
  "insights.mark", "insights.caught_up",
]

/// The commands that answer `unavailable` while the flag is off
/// (protocol-change/135, section 7, check 3).
const disabled_names = [
  "sessions.insight_heads", "sessions.insight_cards", "insights.source",
  "insights.mark", "insights.caught_up", "insights.budget",
]

/// The route of a decoded command the door answers.
fn routed(development: Development, id: Int, command: protocol.InsightCommand) {
  case development, command {
    insights_settings.DevelopmentOn, protocol.InsightHeads(sessions:, epoch:) ->
      ReadHeads(id, sessions, epoch)
    insights_settings.DevelopmentOn, protocol.InsightCards(sessions:, epoch:) ->
      ReadCards(id, sessions, epoch)
    insights_settings.DevelopmentOn,
      protocol.InsightMark(session:, card:, mark:, view:, epoch:)
    -> SetMark(id, session, card, mark, view, epoch)
    insights_settings.DevelopmentOn, protocol.InsightCaughtUp(marks:, epoch:) ->
      CatchUp(id, marks, epoch)
    insights_settings.DevelopmentOn,
      protocol.InsightSource(session:, id: source, epoch:)
    -> ReadSource(id, session, source, epoch)

    // The switch and the deletion are routed before the flag is read, and the
    // budget is not served.
    insights_settings.DevelopmentOn, protocol.InsightSwitch(..)
    | insights_settings.DevelopmentOn, protocol.InsightDelete(..)
    | insights_settings.DevelopmentOn, protocol.InsightBudget(..)
    -> Unsupported
    insights_settings.DevelopmentOff, command -> Disabled(id, epoch_of(command))
  }
}

/// The epoch a command carries.
fn epoch_of(command: protocol.InsightCommand) -> String {
  case command {
    protocol.InsightHeads(epoch:, ..)
    | protocol.InsightCards(epoch:, ..)
    | protocol.InsightSource(epoch:, ..)
    | protocol.InsightMark(epoch:, ..)
    | protocol.InsightCaughtUp(epoch:, ..)
    | protocol.InsightSwitch(epoch:, ..)
    | protocol.InsightDelete(epoch:, ..)
    | protocol.InsightBudget(epoch:, ..) -> epoch
  }
}

/// The refusal a daemon with the flag off gives.
///
/// ## Examples
///
/// ```gleam
/// assert insight_door.disabled().code == "unavailable"
/// ```
pub fn disabled() -> Refusal {
  Refusal("unavailable", disabled_words)
}

/// Reads the heads of the named sessions as the reply object
/// `{"heads": [...]}`, in request order.
///
/// The door's clock is used only for the allowance. The
/// sessions are the request's, at most 24 and distinct (`protocol`), and the
/// reader is the authenticated principal.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.heads(door, registry, digest, principal, sessions)
/// ```
pub fn heads(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  principal: access.Principal,
  sessions: List(String),
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(reserved(door, digest))
  let kept = held(registry, digest, sessions)

  // No held session means no registry call: the reply is the empty list.
  use rows <- result.try(case kept {
    [] -> Ok([])
    _ ->
      manager.insight_heads(registry, kept, reader_id: principal.id)
      |> result.replace_error(Refusal("unavailable", unreadable_words))
  })

  list.filter_map(rows, head_of)
  |> reply.heads_json
  |> result.replace_error(Refusal("unavailable", unreadable_words))
}

/// Reads the rows of the named sessions as the reply object `{"rows": [...]}`,
/// one row for each session the credential holds, in request order. A session
/// with no copy is a row with the status `not_read`. The request names at most 8
/// distinct sessions (`protocol`), and one view is read and built at a time.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.cards(door, registry, digest, principal, sessions)
/// ```
pub fn cards(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  principal: access.Principal,
  sessions: List(String),
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(reserved(door, digest))
  use reader <- result.try(reader_of(principal))
  use rows <- result.try(
    list.try_map(held(registry, digest, sessions), row_for(registry, _, reader)),
  )

  reply.rows_json(rows)
  |> result.replace_error(Refusal("unavailable", unreadable_words))
}

/// One held session's row: its stored view and the reader's line marks.
fn row_for(
  registry: manager.Manager(instance),
  session: String,
  reader: input.Principal,
) -> Result(reply.Row, Refusal) {
  let unread = Refusal("unavailable", unreadable_words)
  let id = input.principal_id(reader)

  use stored <- result.try(
    manager.insight_view(registry, session, reader_id: id)
    |> result.replace_error(unread),
  )
  use marks <- result.map(
    manager.insight_marks(registry, session, reader_id: id)
    |> result.replace_error(unread),
  )

  insight_rows.row_of(session, stored, marks, reader)
}

/// The reader of a request, as the cards know one.
fn reader_of(principal: access.Principal) -> Result(input.Principal, Refusal) {
  input.principal(principal.id)
  |> result.replace_error(Refusal("unavailable", unreadable_words))
}

/// Sets, replaces or clears the reader's own mark on one card, and answers
/// `{"marked": {"card", "mark"}}`. The credential must hold the session at any
/// role, else `not_found`. The view token must name the copy as it is now, else
/// `stale_view`. A mark that is set needs the card in that view, else
/// `not_found`, and a clear needs none, so a stale mark can always be removed. A
/// command is not counted against the allowance of reads.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.set_mark(door, registry, digest, principal, session, "f41",
/// //   protocol.MarkUseful, view)
/// ```
pub fn set_mark(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  principal: access.Principal,
  session: String,
  card: String,
  kind: protocol.InsightMarkKind,
  view: protocol.InsightView,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(
    manager.session_authority(registry, digest, session)
    |> result.replace(Nil)
    |> result.replace_error(Refusal("not_found", "no such session")),
  )
  use reader <- result.try(reader_of(principal))
  use change <- result.try(change_of(
    registry,
    session,
    reader,
    card,
    kind,
    view,
  ))
  use done <- result.try(
    manager.insight_mark(
      registry,
      manager.InsightMark(
        session_id: session,
        reader_id: principal.id,
        generation: view.generation,
        lineage: view.lineage,
        nonce: view.nonce,
        change:,
        marked_at: door.clock(),
      ),
    )
    |> result.replace_error(Refusal("unavailable", unstored_words)),
  )

  marked(done, card, kind)
}

/// The change the catalogue is asked for. A set first proves that the card is in
/// the view the token names.
fn change_of(
  registry: manager.Manager(instance),
  session: String,
  reader: input.Principal,
  card: String,
  kind: protocol.InsightMarkKind,
  view: protocol.InsightView,
) -> Result(insights.MarkChange, Refusal) {
  case kind {
    protocol.MarkClear -> Ok(insights.Clear(card))
    protocol.MarkUseful ->
      put(registry, session, reader, card, view, insights.Useful)
    protocol.MarkNoise ->
      put(registry, session, reader, card, view, insights.Noise)
    protocol.MarkWrong ->
      put(registry, session, reader, card, view, insights.Wrong)
  }
}

/// A set of a card that is in the current copy. The registry judges the token
/// again when it writes, so a copy that changes between the two is refused.
fn put(
  registry: manager.Manager(instance),
  session: String,
  reader: input.Principal,
  card: String,
  view: protocol.InsightView,
  word: insights.Mark,
) -> Result(insights.MarkChange, Refusal) {
  use stored <- result.try(
    manager.insight_view(
      registry,
      session,
      reader_id: input.principal_id(reader),
    )
    |> result.replace_error(Refusal("unavailable", unreadable_words)),
  )
  use copied <- result.try(current(stored, view))

  // A copy whose view cannot be read holds no card that can be named.
  let ids = insight_rows.card_ids(copied.view, reader) |> result.unwrap([])

  // Only a card of the view may be set.
  case list.contains(ids, card) {
    True -> Ok(insights.Put(card, word))
    False -> Error(Refusal("not_found", "no such card in this view"))
  }
}

/// The stored copy when the token names it: the same generation, lineage and
/// nonce. The revision may be older.
fn current(
  stored: Option(insights.ViewRead),
  view: protocol.InsightView,
) -> Result(insights.ViewRead, Refusal) {
  let stale = Refusal("stale_view", stale_words)

  // No copy is no view, and a copy of another point or row is another view.
  case stored {
    Some(found)
      if found.row.generation == view.generation
      && found.row.lineage == view.lineage
      && found.row.nonce == view.nonce
    -> Ok(found)
    Some(_) | None -> Error(stale)
  }
}

/// The catalogue's answer to a mark as the reply or the refusal.
fn marked(
  done: insights.MarkResult,
  card: String,
  kind: protocol.InsightMarkKind,
) -> Result(JsonValue, Refusal) {
  case done {
    insights.Marked(..) | insights.Cleared ->
      Ok(
        json.Object([
          #(
            "marked",
            json.Object([
              #("card", json.String(card)),
              #("mark", json.String(kind_word(kind))),
            ]),
          ),
        ]),
      )
    insights.Refused(insights.MarkStaleView)
    | insights.Refused(insights.NoCopy) ->
      Error(Refusal("stale_view", stale_words))

    // Decoding refuses every value the table would, so this is a guard.
    insights.Refused(insights.BadMarkValue(_)) ->
      Error(Refusal("bad_request", "the mark has a value out of range"))
    insights.MarkFailed(_) -> Error(Refusal("unavailable", unstored_words))
  }
}

/// The word of a mark request.
fn kind_word(kind: protocol.InsightMarkKind) -> String {
  case kind {
    protocol.MarkUseful -> "useful"
    protocol.MarkNoise -> "noise"
    protocol.MarkWrong -> "wrong"
    protocol.MarkClear -> "clear"
  }
}

/// Marks the named sessions caught up to the point each row offered, and
/// answers `{"caught_up": {"stored": [...], "skipped": [...]}}`. A session the
/// credential does not hold is in neither list. Each session is judged alone, so
/// one refusal never fails the rest. A command is not counted against the
/// allowance of reads.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.caught_up(door, registry, digest, principal, marks)
/// ```
pub fn caught_up(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  principal: access.Principal,
  marks: List(protocol.InsightCaughtUpMark),
) -> Result(JsonValue, Refusal) {
  let kept = held(registry, digest, list.map(marks, fn(one) { one.session }))
  let wanted = list.filter(marks, fn(one) { list.contains(kept, one.session) })
  let now = door.clock()
  let presses = list.map(wanted, press_of(_, principal.id, now))

  // No held session means no registry call: both lists are empty.
  use results <- result.map(case presses {
    [] -> Ok([])
    _ ->
      manager.insight_press(registry, presses)
      |> result.replace_error(Refusal("unavailable", unstored_words))
  })

  caught_up_json(list.zip(wanted, results))
}

/// The catalogue's press for one requested mark. The three values of `mark_to`
/// are sent back whole, and the time of the press is the daemon's.
fn press_of(
  one: protocol.InsightCaughtUpMark,
  reader: String,
  now: Int,
) -> insights.Press {
  insights.Press(
    session_id: one.session,
    reader_id: reader,
    generation: one.view.generation,
    lineage: one.view.lineage,
    nonce: one.view.nonce,
    seq: one.mark_to.seq,
    brief: one.mark_to.brief,
    at: one.mark_to.at,
    pressed_at: now,
  )
}

/// The reply of a batch of presses, in request order.
fn caught_up_json(
  answered: List(#(protocol.InsightCaughtUpMark, insights.PressResult)),
) -> JsonValue {
  let #(stored, skipped) =
    list.fold(answered, #([], []), fn(lists, pair) {
      let #(stored, skipped) = lists

      // Each answer belongs to exactly one of the two lists.
      case entry_of({ pair.0 }.session, pair.1) {
        Ok(entry) -> #([entry, ..stored], skipped)
        Error(entry) -> #(stored, [entry, ..skipped])
      }
    })

  json.Object([
    #(
      "caught_up",
      json.Object([
        #("stored", json.Array(list.reverse(stored))),
        #("skipped", json.Array(list.reverse(skipped))),
      ]),
    ),
  ])
}

/// One session's entry: `Ok` for the stored list and `Error` for the skipped.
fn entry_of(
  session: String,
  result: insights.PressResult,
) -> Result(JsonValue, JsonValue) {
  let named = #("session", json.String(session))

  // A stored press says what was stored, and every other says why not.
  case result {
    insights.Stored(seq:, brief:, at:, capping:) ->
      Ok(
        json.Object([
          named,
          #("seq", json.Int(seq)),
          #("brief", json.Int(brief)),
          #("at", json.Int(at)),
          #("limited", json.String(limited_word(capping))),
        ]),
      )
    insights.Skipped(reason:) ->
      Error(json.Object([named, ..skip_members(reason)]))

    // The catalogue could not complete this one press. The addendum of
    // 2026-12-11 to protocol 135 records `unavailable` for it, because a
    // storage failure is not a value the reader sent, and an app treats it as a
    // failure.
    insights.PressFailed(_) ->
      Error(json.Object([named, #("reason", json.String("unavailable"))]))
  }
}

/// Whether the catalogue lowered what the press asked for.
fn limited_word(capping: insights.Capping) -> String {
  case capping {
    insights.AsRequested -> "no"
    insights.Lowered -> "yes"
  }
}

/// The reason of a skip, with the field of a value the table would refuse.
fn skip_members(reason: insights.PressSkip) -> List(#(String, JsonValue)) {
  let word = fn(text) { [#("reason", json.String(text))] }

  // Each skip is one of the words section 7 lists.
  case reason {
    insights.StaleView -> word("stale_view")
    insights.NoBrief -> word("no_brief")
    insights.NoChange -> word("no_change")
    insights.Unknown -> word("unknown")
    insights.BadPressValue(field:) ->
      list.append(word("bad_value"), [
        #("field", json.String(field_word(field))),
      ])
  }
}

/// The name of a refused value, as the request's members name it.
fn field_word(field: insights.Field) -> String {
  case field {
    insights.Generation -> "generation"
    insights.Lineage -> "lineage"
    insights.Seq -> "seq"
    insights.Brief -> "brief"
    insights.NewerRecords -> "newer_records"
    insights.Model -> "model"
    insights.CardId -> "card"
    insights.Nonce -> "nonce"
    insights.Time -> "at"
  }
}

/// Reads the records behind one card of a running session as the reply object
/// `{"session", "id", "records": [...]}`. Any role that holds the session may
/// read it, and one that does not is refused as for an unknown session. A saved
/// session is `not_resident`: the app shows the quotes its cards carry. A read
/// takes one of the credential's reads from the allowance.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.source(door, registry, digest, session, "f41")
/// ```
pub fn source(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
  card: String,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(reserved(door, digest))
  use Nil <- result.try(
    manager.session_authority(registry, digest, session)
    |> result.replace(Nil)
    |> result.replace_error(Refusal("not_found", "no such session")),
  )
  use records <- result.try(
    door.source(session, card) |> result.map_error(source_refusal),
  )

  reply.source_json(reply.Sources(session:, id: card, records:))
  |> result.replace_error(Refusal("unavailable", unreadable_words))
}

/// The wire refusal of each way a read of sources fails.
fn source_refusal(refused: Running(sources.Refusal)) -> Refusal {
  case refused {
    NotRunning -> Refusal("not_resident", "open the session first")
    Declined(sources.NotFound) -> Refusal("not_found", "no such source")
    Declined(sources.Unreadable) -> Refusal("unavailable", unreadable_words)
  }
}

/// Deletes a running session's insights and answers the reply object
/// `{"insights_delete": {"session", "generation"}}`. The store's half runs
/// first, then the catalogue's: a stub copy of the new generation that says
/// insights are off, and the removal of every reader's marks. A second call
/// answers the same, and a session that was never switched on has nothing to
/// delete.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.erased(door, registry, digest, session)
/// ```
pub fn erased(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
) -> Result(JsonValue, SwitchRefusal) {
  use Nil <- result.try(owned(registry, digest, session))
  use done <- result.try(door.erase(session) |> result.map_error(erase_refusal))

  // Only a session whose control cell was rewritten has a generation, and so a
  // copy to replace.
  use generation <- result.map(case done {
    erase.NothingStored | erase.Cleared -> Ok(0)
    erase.Erased(generation:, lineage:) ->
      stubbed(registry, session, generation, lineage, door.clock())
  })

  json.Object([
    #(
      "insights_delete",
      json.Object([
        #("session", json.String(session)),
        #("generation", json.Int(generation)),
      ]),
    ),
  ])
}

/// Replaces the session's copy with the stub of its new generation, and
/// answers that generation.
fn stubbed(
  registry: manager.Manager(instance),
  session: String,
  generation: Int,
  lineage: Int,
  now: Int,
) -> Result(Int, SwitchRefusal) {
  let stub = insights.Stub(generation:, lineage:, at: now)

  // Each catalogue outcome is either done, a session that is not here, or a
  // failure the owner may try again.
  case manager.insight_erase(registry, session, stub) {
    // A copy at a newer point means the cleanup was already done.
    Ok(insights.Erased(..)) | Ok(insights.Superseded) -> Ok(generation)
    Ok(insights.EraseNoSuchSession) ->
      Error(plain("not_found", "no such session"))
    Ok(insights.EraseMovedAway) ->
      Error(plain("conflict", "the session has moved away"))
    Ok(insights.EraseInvalid(_)) | Ok(insights.EraseFailed(_)) | Error(_) ->
      Error(plain("unavailable", unstored_insight_words))
  }
}

/// The wire refusal of each way a deletion fails.
fn erase_refusal(refused: Running(erase.Refusal)) -> SwitchRefusal {
  case refused {
    NotRunning -> plain("not_resident", "open the session first")
    Declined(erase.Busy) -> plain("busy", "insights could not be deleted")
    Declined(erase.Contended) ->
      plain("conflict", "insights changed while they were deleted")
  }
}

/// Applies the owner's press to a running session and answers the reply
/// object `{"insights_switch": {"session", "switch"}}`.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.switched(door, registry, digest, session, protocol.SwitchOff)
/// ```
pub fn switched(
  door: Door,
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
  change: protocol.InsightSwitchChange,
) -> Result(JsonValue, SwitchRefusal) {
  use Nil <- result.try(owned(registry, digest, session))

  // Each change names its reply word and the press it becomes.
  let #(word, press) = case change {
    protocol.SwitchOn(recipient:) -> #("on", switch.TurnOn(recipient))
    protocol.SwitchOff -> #("off", switch.TurnOff)
  }

  use Nil <- result.map(
    door.press(session, press) |> result.map_error(press_refusal),
  )

  json.Object([
    #(
      "insights_switch",
      json.Object([
        #("session", json.String(session)),
        #("switch", json.String(word)),
      ]),
    ),
  ])
}

/// The caller must own the session. One it does not hold is refused as an
/// unknown one is.
fn owned(
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
) -> Result(Nil, SwitchRefusal) {
  use held <- result.try(
    manager.session_authority(registry, digest, session)
    |> result.map_error(fn(_) { plain("not_found", "no such session") }),
  )

  // Only the owner decides where a session's text may go.
  case held.1 {
    access.Owner -> Ok(Nil)
    access.Participant(_) ->
      Error(plain("forbidden", "only the owner switches insights"))
  }
}

/// A refusal with nothing beside its words.
fn plain(code: String, message: String) -> SwitchRefusal {
  SwitchRefusal(Refusal(code, message), [])
}

/// The words of the conflict that says no summarize model is routed. The web
/// page tells this conflict from the other two by them.
pub const no_route_words = "no summarize model is routed"

/// The words of the conflict that says the session has moved away.
pub const moved_away_words = "the session has moved away"

/// The wire refusal of each way a press fails (section 7).
fn press_refusal(refused: PressRefused) -> SwitchRefusal {
  case refused {
    NotResident -> plain("not_resident", "open the session first")
    Refused(switch.Unavailable) ->
      plain("unavailable", "insights cannot run for this session")
    Refused(switch.NoRoute) -> plain("conflict", no_route_words)
    Refused(switch.RouteChanged(current:, words:)) ->
      SwitchRefusal(Refusal("conflict", "the route changed; read it again"), [
        #("recipient", insight_recipient.to_json(current)),
        #("words", json.String(words)),
      ])
    Refused(switch.MovedAway) -> plain("conflict", moved_away_words)
    Refused(switch.TooLong) ->
      plain("conflict", "the route is too long to record")
    Refused(switch.Busy) -> plain("busy", "insights could not be written")
  }
}

/// Takes one of the credential's reads, or refuses with fixed words. The place
/// is not given back.
fn reserved(door: Door, digest: access.Digest) -> Result(Nil, Refusal) {
  case door.reserve(ReadPlace, access.fingerprint(digest), door.clock()) {
    insight_allowance.Admitted -> Ok(Nil)
    insight_allowance.Refused -> Error(Refusal("unavailable", busy_words))
  }
}

/// The sessions among `ids` the credential holds, at any role, in their order.
/// A session it does not hold, and one that does not exist, are both dropped.
fn held(
  registry: manager.Manager(instance),
  digest: access.Digest,
  ids: List(String),
) -> List(String) {
  list.filter(ids, fn(id) {
    manager.session_authority(registry, digest, id) |> result.is_ok
  })
}

/// One session's head from its stored columns, or nothing when the `cards`
/// column cannot be read.
fn head_of(stored: insights.Head) -> Result(reply.Head, Nil) {
  let row = stored.row

  // The catalogue writes an empty `cards` for the stubs it makes itself (too
  // large, failed, off). That is no cards, and the status says why. Text that
  // is not empty and does not decode is damage, and the session has no head.
  use entries <- result.map(entries_of(stored.cards))

  let valid = insight_rows.valid_mark(row, stored.caught_up)
  let place = insight_rows.place_of(row, stored.caught_up)

  let new = card.count_new(place, copy.bases(entries))

  reply.Head(
    session: stored.session_id,
    status: insight_rows.status_of(row.status),
    covers_to: option.map(row.covers, fn(covers) {
      reply.Stamp(covers.seq, covers.at)
    }),
    newer_records: row.newer_records,
    newer: newer_of(row.status),
    records_at: row.records_at,
    written_at: row.written_at,
    mark: option.map(valid, fn(held) {
      reply.Mark(held.seq, held.brief, held.at)
    }),
    new_cards: case new {
      card.NewCards(count:) -> Some(count)
      card.NotMarked -> None
    },
    newest_card_at: newest_at(entries),
    open_rows: count_kinds(entries, [copy.OpenEntry, copy.WaitingEntry]),
    may_wait: case count_kinds(entries, [copy.WaitingEntry]) {
      0 -> reply.WaitNo
      _ -> reply.WaitYes
    },
    gaps: count_kinds(entries, [copy.GapEntry]),
  )
}

/// The entries of a stored `cards` column, where an empty column is no entries.
fn entries_of(cards: String) -> Result(List(copy.Entry), Nil) {
  case cards {
    "" -> Ok([])
    text -> copy.decode_cards(text) |> result.replace_error(Nil)
  }
}

/// How many entries are of one of the kinds.
fn count_kinds(entries: List(copy.Entry), kinds: List(copy.EntryKind)) -> Int {
  list.count(entries, fn(entry) { list.contains(kinds, entry.kind) })
}

/// The time of the newest card, or nothing for a copy with none.
fn newest_at(entries: List(copy.Entry)) -> Option(Int) {
  list.fold(entries, None, fn(newest, entry) {
    case newest {
      Some(at) if at >= entry.at -> newest
      Some(_) | None -> Some(entry.at)
    }
  })
}

/// Whether a count of newer records is exact: it is for the statuses in which
/// nothing more is being read, and a lower bound otherwise.
fn newer_of(status: insights.Status) -> reply.Newer {
  case status {
    insights.Off
    | insights.NoRoute
    | insights.Consent
    | insights.Budget
    | insights.Limit
    | insights.Failed
    | insights.TooLarge -> reply.Exact
    insights.Current | insights.Behind | insights.Working | insights.NotRead ->
      reply.AtLeast
  }
}
