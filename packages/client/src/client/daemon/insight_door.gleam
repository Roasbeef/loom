//// The daemon's door for the Insights feed's heads (protocol-change/135,
//// section 7).
////
//// A head is one line of facts about one session's saved insights: whether
//// they are current, how many records are newer, how many cards are new to
//// this reader, and how many open rows wait. It is built from columns the
//// catalogue holds, and never from a session's own text. This module decides
//// who may ask, how often, and how a stored row becomes a reply. It runs no
//// tool, writes nothing, calls no model and sends nothing off the machine.
////
//// Only `sessions.insight_heads` is served here. Every other Insights command
//// has no handler yet, and `route` says which ones answer `unavailable` while
//// the development flag is off and which stay unknown commands.
////
//// ## Flow
////
//// `route` → `heads` → `reserved` → `held` → `head_of`
////
//// 1. `route` decides, from the flag and the command's name alone, whether a
////    message is the daemon's to answer. A message that is not keeps the
////    answer `protocol.decode` gave it, so a daemon with the flag off is
////    unchanged except for the commands 135 says refuse as unavailable.
//// 2. The caller checks the epoch, and then calls `heads`.
//// 3. `reserved` takes one of the credential's reads from the allowance
////    (the allowance module), keyed by the authenticated credential and by
////    nothing in the request. It runs before any registry call.
//// 4. `held` asks the registry, for each named session and again for every
////    request, whether this credential holds it. A session it does not hold
////    is left out, which is the answer for a session that does not exist.
//// 5. The registry reads the copy columns and the reader's mark for the held
////    sessions, and `head_of` makes each head. A session with no copy, and one
////    whose stored cards column cannot be read, has no head, which the app reads as
////    "not read". A count made from fewer entries than the copy has would say
////    the reader is caught up, so a damaged column gives no count at all.
////
//// ## Who the reader is
////
//// The reader's id is the authenticated principal's. The request body has no
//// such member, and a `reader` member in it is not read: `decode_insight`
//// reads the members it names and no others.
////
//// ## What a refusal says
////
//// A fixed code and fixed words. Neither names a session.

import client/daemon/attention_door.{type Refusal, Refusal}
import client/daemon/insight_allowance
import client/daemon/manager
import client/daemon/protocol
import client/insights_settings.{type Development}
import core/json.{type JsonValue}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import host/bootstrap
import session_view/insight/card
import session_view/insight/copy
import session_view/insight/mark
import session_view/insight/reply
import storage/access
import storage/insights
import weft/actor

/// The words of the refusal a daemon with the flag off gives.
pub const disabled_words = "insights are not enabled on this daemon"

/// The words of the refusal for a reader with no allowance left.
pub const busy_words = "Insights were read a moment ago; try again shortly."

/// The words for a read the catalogue could not answer.
pub const unreadable_words = "Insights could not be read."

/// What the daemon holds for the door: the flag, and the one process that
/// counts reads.
pub opaque type Door {
  Door(
    development: Development,
    reserve: fn(String, Int) -> Verdict,
    clock: fn() -> Int,
  )
}

/// What the allowance said, as the door sees it.
type Verdict =
  insight_allowance.Verdict

/// What the daemon does with one control message that `protocol.decode`
/// refused.
pub type Route {
  /// `sessions.insight_heads`, decoded, with the flag on.
  ReadHeads(id: Int, sessions: List(String), epoch: String)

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
    fn(_, _) { insight_allowance.Admitted },
    bootstrap.system_time_ms,
  )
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
  actor.new(insight_allowance.new())
  |> actor.on_message(count)
  |> actor.start
  |> result.map(fn(running) {
    let counter = running.data
    Door(
      development,
      fn(reader, now_ms) { reserve(counter, reader, now_ms) },
      clock,
    )
  })
}

/// One request for a place, answered from the book.
type Message {
  Reserve(reader: String, now_ms: Int, reply: Subject(Verdict))
}

/// Applies one request to the book and answers it. The answer is sent before
/// the next message is read, so two requests are never counted together.
fn count(
  book: insight_allowance.Book,
  message: Message,
) -> actor.Next(insight_allowance.Book, Message) {
  let Reserve(reader:, now_ms:, reply:) = message
  let #(next, verdict) = insight_allowance.admit(book, reader, now_ms)
  process.send(reply, verdict)
  actor.continue(next)
}

/// Asks the process for one place. A process that does not answer in a second
/// is a refusal, because a read that cannot be counted is not served.
fn reserve(subject: Subject(Message), reader: String, now_ms: Int) -> Verdict {
  let reply = process.new_subject()
  process.send(subject, Reserve(reader, now_ms, reply))

  // A verdict is the process's own answer. Silence is a refusal.
  case process.receive(reply, 1000) {
    Ok(verdict) -> verdict
    Error(Nil) -> insight_allowance.Refused
  }
}

/// Decides whether a message `protocol.decode` refused is the door's, from the
/// flag and the command's name.
///
/// With the flag on only `sessions.insight_heads` is the door's. With it off,
/// the commands that 135 says answer `unavailable` are: the reads, the two mark
/// commands and the budget. `insights.switch` and `insights.delete` are not
/// served yet and stay unknown. A message whose body is not valid for a command
/// the door answers is `Malformed`, since 135 decodes before it checks the flag.
///
/// ## Examples
///
/// ```gleam
/// // insight_door.route(door, frame) == insight_door.Unsupported
/// ```
pub fn route(door: Door, frame: String) -> Route {
  let name = protocol.command_name(frame)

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

/// Whether the door answers a command of this name under this flag.
fn answers(development: Development, name: Option(String)) -> Bool {
  case development, name {
    insights_settings.DevelopmentOn, Some("sessions.insight_heads") -> True
    insights_settings.DevelopmentOff, Some(named) ->
      list.contains(disabled_names, named)
    insights_settings.DevelopmentOn, _
    | insights_settings.DevelopmentOff, None
    -> False
  }
}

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
    insights_settings.DevelopmentOn, _ -> Unsupported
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

/// Takes one of the credential's reads, or refuses with fixed words. The place
/// is not given back.
fn reserved(door: Door, digest: access.Digest) -> Result(Nil, Refusal) {
  case door.reserve(access.fingerprint(digest), door.clock()) {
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

  // A mark applies only to the generation and lineage it was made on; any
  // other is a mark the reader no longer has.
  let valid = case stored.caught_up {
    Some(held)
      if held.generation == row.generation && held.lineage == row.lineage
    -> Some(held)
    Some(_) | None -> None
  }

  // A stored mark of another lineage was reset by a rewind. A reader with no
  // mark at all never pressed. Neither has a count.
  let place = case valid {
    Some(held) -> mark.Marked(mark.Mark(held.seq, held.brief))
    None -> placed_without_mark(stored.caught_up)
  }

  let new = card.count_new(place, copy.bases(entries))

  reply.Head(
    session: stored.session_id,
    status: status_of(row.status),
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

/// The place of a reader with no valid mark: one with a stored mark of another
/// lineage was reset by a rewind, and one with none never marked.
fn placed_without_mark(stored: Option(insights.CaughtUp)) -> mark.Place {
  case stored {
    Some(_) -> mark.Rewound
    None -> mark.NoMark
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

/// The catalogue's status as the reply's.
fn status_of(status: insights.Status) -> reply.Status {
  case status {
    insights.Current -> reply.Current
    insights.Behind -> reply.Behind
    insights.Working -> reply.Working
    insights.Off -> reply.Off
    insights.NoRoute -> reply.NoRoute
    insights.Consent -> reply.Consent
    insights.Budget -> reply.Budget
    insights.Limit -> reply.Limit
    insights.Failed -> reply.Failed
    insights.TooLarge -> reply.TooLarge
    insights.NotRead -> reply.NotRead
  }
}
