//// One wake of a session's insights machine: read the session, decide, make at
//// most one request, store what it answered and write the catalogue copy
//// (protocol-change/135, sections 2, 3 and 9, and the addendum of
//// 2026-12-03).
////
//// ## Flow
////
//// `run` → `switched` → `readable` → `followed` → `permitted` → `paced` →
//// `requested` → `extracted` / `briefed` → `publish`
////
//// 1. `run` reads the control cell. A session with none was never switched
////    on: nothing is read further, nothing is written and nothing is sent.
//// 2. `readable` reads the cells, builds the mask from the secret values and
////    reads the primary branch. Without a mask nothing is sent.
//// 3. `followed` moves the stored leaf to the branch's, and raises the lineage
////    counter when the stored leaf is no longer on it.
//// 4. `permitted` is the consent: a summarize route, and the approved
////    recipient and custody equal to the current ones.
//// 5. `paced` asks the pacing book whether a request is due.
//// 6. `requested` takes one of the daemon's two places, reads the control cell
////    again, sends, and writes the usage row before anything the answer made.
//// 7. `extracted` and `briefed` commit what the answer holds.
//// 8. `publish` sends the copy to the catalogue when the row would change.
////
//// # What bounds sending
////
//// There is no spending budget: the owner removed it. What is left is that a
//// session is off until its owner turns it on and approves the recipient, that
//// one request runs at a time in a session and two in the daemon, that a
//// request carries at most one part of the session or a bounded list of facts
//// and asks for at most the insights output cap, and that a failure waits
//// longer each time (`client/insight_failure`). Nothing caps the total.
////
//// # What survives a wake
////
//// `Memory` is held by the machine and not stored: the failure schedule, the
//// part whose answer could not be read once, the cap on the records of a part
//// whose answer was cut off, and the brief that was cut short. A restarted
//// machine forgets them, so it may make one attempt sooner than the schedule
//// would have, a part may get one more try before its gap, and a range that
//// was being split is cut again from its whole size, which costs the halving
//// requests that were already paid for and no more.
////
//// # A part whose answer is cut off
////
//// An answer that hits the output limit would be cut again if the same part
//// were asked again, but a part of fewer records asks for fewer facts. So
//// `extracted` does not give such a part up: it records a `Narrow`, a cap on
//// the records of the parts that start inside the cut range, set to half of
//// what was just asked, and the next wake takes the first records of the same
//// part up to that cap (`narrowed`). The records after them are cut by
//// the renderer as the next unread part, and meet the same cap. Each cut
//// answer at least halves the cap, so a part of n records takes at most
//// about log2(n) cut answers before an answer is kept, and only a part of a
//// single record that is still cut off becomes a gap (`message.Length` on
//// one record: `progress.CutOff`). A cut that is narrowed clears the failure
//// schedule, because the request worked; the gap of a single cut record goes
//// on it, as an unreadable answer does, so a model that cuts off every answer
//// is asked about the following records less and less often. Every kept fact
//// is validated against the records of the part it was asked about, which is
//// the narrowed part and not the whole one.
////
//// # A request that is billed and then lost
////
//// A crash after a request and before its commit leaves the part unread, so it
//// is requested again. Every failure after a send, a failed commit included,
//// goes on the failure schedule, so a fault that repeats is retried less and
//// less often and never in a tight loop.

import client/auxiliary
import client/catalog.{type Catalog}
import client/insight_failure
import client/insight_recipient.{type Recipient}
import client/insight_route.{type Route}
import client/insight_send
import client/session_insight/book.{type Book}
import client/session_insight/control.{type Control}
import client/session_insight/host.{type Host}
import client/session_insight/projection
import client/session_insight/store.{type At, type Cells}
import client/session_insight/survey.{type Branch}
import core/accounting
import core/attention
import core/message
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import provider/gateway as provider_gateway
import runtime/api
import session/session.{type Session}
import session_view/insight
import session_view/insight/answer
import session_view/insight/brief
import session_view/insight/coverage
import session_view/insight/drops
import session_view/insight/exact
import session_view/insight/mask
import session_view/insight/progress.{type Progress}
import session_view/insight/prompt
import session_view/insight/record
import session_view/insight/render.{type Part}
import session_view/insight/spend
import session_view/insight/state.{type Derived}
import session_view/insight/validate
import storage/insights
import telemetry/field
import telemetry/log.{type Logger}

/// The most facts a brief request carries, the newest first to be kept. Every
/// open problem still has its own card, which code builds from the facts, so a
/// fact left out of the request hides nothing.
pub const brief_facts_most = 300

/// How long a wake waits before asking again for one of the daemon's places,
/// in milliseconds.
pub const place_wait_ms = 5000

/// How long a wake waits before trying again after the store did not answer,
/// in milliseconds.
pub const store_wait_ms = 60_000

/// What a wake needs of its session and daemon.
pub type Wiring {
  Wiring(
    /// The session store.
    session: Session,
    /// The reserved-fact writer.
    writer: store.Writer,
    /// The stored asks, whose answers become cards.
    asks: fn() -> Result(List(attention.Ask), String),
    /// The catalogue the gateway was built from.
    catalogue: Catalog,
    /// The gateway requests are sent through. It must carry no prompt profiles.
    gateway: provider_gateway.Gateway,
    /// The home directory the mask replaces.
    home: Option(String),
    /// The values of the secrets the daemon holds. It runs no command.
    secrets: fn() -> List(String),
    /// The daemon's calls.
    host: Host,
    /// The time now, in Unix milliseconds.
    clock: fn() -> Int,
    /// The pacing numbers.
    pace: book.Pace,
    /// How long one request may take, in milliseconds.
    timeout_ms: Int,
    /// Where failures are reported, by closed labels only.
    logger: Logger,
  )
}

/// What the machine remembers between wakes.
pub type Memory {
  Memory(
    /// The failure schedule and the request out.
    book: Book,
    /// The entry id ending a part whose answer could not be read once.
    unread: Option(String),
    /// The cap on the records of the parts inside a range whose answer was cut
    /// off, which only ever shrinks until the range is read.
    narrow: Option(Narrow),
    /// The newest fact of a brief the output limit cut short; no brief is asked
    /// for again until there is a newer one.
    stalled: Int,
    /// The last copy sent, which a copy that would say the same is not sent
    /// over, and which a switch off keeps the cards of.
    sent: Option(insights.Copy),
  )
}

/// A cap on how many records one extraction request carries, for the parts
/// that start at or before `through`.
pub type Narrow {
  Narrow(
    /// The sequence of the last record of the part whose answer was cut off.
    /// Parts that start after it are cut as the renderer made them.
    through: Int,
    /// The most records a part inside the range carries.
    records: Int,
  )
}

/// A machine that has just started.
///
/// ## Examples
///
/// ```gleam
/// assert cycle.fresh().unread == option.None
/// ```
pub fn fresh() -> Memory {
  Memory(book: book.new(), unread: None, narrow: None, stalled: 0, sent: None)
}

/// What a wake leaves.
pub type Report {
  Report(
    /// The memory for the next wake.
    memory: Memory,
    /// When to wake by the timer, in Unix milliseconds. `None` waits for a
    /// commit or a press.
    wake_at: Option(Int),
  )
}

/// The memory after a wake that crashed or was cut off. Whatever it sent may
/// have been billed, so it goes on the failure schedule.
///
/// ## Examples
///
/// ```gleam
/// // cycle.lost(memory, now)
/// ```
pub fn lost(memory: Memory, now: Int) -> Memory {
  Memory(..memory, book: book.failed(memory.book, now, insight_failure.B, None))
}

/// Everything read for one wake.
type Seen {
  Seen(
    cells: Cells,
    held: At(Control),
    asks: List(attention.Ask),
    mask: mask.Sending,
    branch: Branch,
  )
}

/// Runs one wake.
///
/// ## Examples
///
/// ```gleam
/// // cycle.run(wiring, cycle.fresh(), insight_failure.Opened)
/// ```
pub fn run(
  wiring: Wiring,
  memory: Memory,
  trigger: insight_failure.Trigger,
) -> Report {
  case store.control(wiring.session) {
    // A session never switched on is not read and not written.
    Ok(None) -> Report(memory, None)
    Ok(Some(held)) -> switched(wiring, memory, trigger, held)
    Error(_) -> unreadable(wiring, memory, "control")
  }
}

/// A wake of a session whose switch has been pressed at least once.
fn switched(
  wiring: Wiring,
  memory: Memory,
  trigger: insight_failure.Trigger,
  held: At(Control),
) -> Report {
  // A session that is off is not read: no branch is walked, nobody is asked
  // about and no mask is built.
  case held.value.switch {
    control.Off -> Report(shown_off(wiring, memory, held), None)
    control.Approved(..) -> reading(wiring, memory, trigger, held)
  }
}

/// A wake of a session that is on.
fn reading(
  wiring: Wiring,
  memory: Memory,
  trigger: insight_failure.Trigger,
  held: At(Control),
) -> Report {
  case readable(wiring, held) {
    Ok(seen) ->
      case seen.held.value.switch {
        // A press landed while the session was being read.
        control.Off -> Report(shown_off(wiring, memory, seen.held), None)
        control.Approved(recipient:, custody:) ->
          approved(wiring, memory, trigger, seen, recipient, custody)
      }
    Error(why) -> blocked(wiring, memory, why)
  }
}

/// Sends the copy that says a session is off, made without its branch.
fn shown_off(wiring: Wiring, memory: Memory, held: At(Control)) -> Memory {
  send_copy(
    wiring,
    memory,
    projection.off(held.value, memory.sent, wiring.clock()),
  )
}

/// Why a wake read no session.
type Blocked {
  /// The store or the daemon did not answer.
  Unanswered(part: String)

  /// The history has a missing parent or a loop.
  Incomplete

  /// The configured secrets cannot all be masked, or the session names more
  /// principals than one read may ask about, so nothing may be sent.
  Refused(cells: Cells, words: String, count: Int)
}

/// The cells, the mask and the branch, or why there are none. A stored leaf is
/// followed here, so every later step reads one lineage.
fn readable(wiring: Wiring, held: At(Control)) -> Result(Seen, Blocked) {
  use cells <- result.try(
    store.cells(wiring.session)
    |> result.replace_error(Unanswered("cells")),
  )
  use asks <- result.try(
    wiring.asks() |> result.replace_error(Unanswered("asks")),
  )

  // The mask is made before anything of the session is rendered.
  use masking <- result.try(
    mask.sending([], wiring.home, wiring.secrets())
    |> result.map_error(unmaskable(cells, _)),
  )
  use branch <- result.try(
    survey.read(wiring.session, cells, asks, wiring.host.senders)
    |> result.map_error(fn(unread) {
      case unread {
        survey.Cut -> Incomplete
        survey.Failed -> Unanswered("branch")
        survey.Crowded(count:) -> Refused(cells, "too many senders", count)
      }
    }),
  )
  let held = option.unwrap(cells.control, held)

  followed(wiring, Seen(cells:, held:, asks:, mask: masking, branch:))
}

/// The refusal of the secret values as fixed words and a number, never a
/// value.
fn unmaskable(cells: Cells, refusal: exact.Refusal) -> Blocked {
  case refusal {
    exact.TooManyValues(count:) ->
      Refused(cells, "too many configured secrets", count)
    exact.ValueTooLong(bytes:) ->
      Refused(cells, "a configured secret is too long", bytes)
    exact.ValuesTooLong(bytes:) ->
      Refused(cells, "too many configured secrets", bytes)
  }
}

/// Reports a wake that read no session, and what it still writes.
fn blocked(wiring: Wiring, memory: Memory, why: Blocked) -> Report {
  case why {
    Unanswered(part:) -> unreadable(wiring, memory, part)

    // An incomplete history is not a lineage: nothing is extracted, written or
    // counted, and a later whole walk recovers by itself.
    Incomplete -> {
      log.warn(wiring.logger, "insight.history_incomplete", [])
      Report(memory, Some(wiring.clock() + store_wait_ms))
    }

    // Nothing of the session can be shown, so the copy says only that
    // insights failed.
    Refused(cells:, words:, count:) -> {
      log.warn(wiring.logger, "insight.read_refused", [
        field.ident(key: "reason", value: words),
        field.count("size", count),
      ])
      let blank = projection.empty(cells, insights.Failed, wiring.clock())
      Report(send_copy(wiring, memory, blank), None)
    }
  }
}

/// A wake whose reads were not answered tries again later.
fn unreadable(wiring: Wiring, memory: Memory, part: String) -> Report {
  log.warn(wiring.logger, "insight.read_failed", [
    field.ident(key: "part", value: part),
  ])
  Report(memory, Some(wiring.clock() + store_wait_ms))
}

/// Compares the stored leaf with the branch's (section 3). A leaf that only
/// extended is stored; any other move raises the lineage counter first.
fn followed(wiring: Wiring, seen: Seen) -> Result(Seen, Blocked) {
  let cell = seen.held.value
  let leaf = seen.branch.leaf

  // An unchanged leaf writes nothing, which is what ends the chain of wakes
  // this write's own commit hint would otherwise start.
  case cell.leaf == leaf {
    True -> Ok(seen)
    False -> {
      // A leaf the branch still passes through only extended it.
      let lineage = case
        cell.leaf == "" || set.contains(seen.branch.walked, cell.leaf)
      {
        True -> cell.lineage
        False -> cell.lineage + 1
      }

      stored_leaf(wiring, seen, control.Control(..cell, leaf:, lineage:))
    }
  }
}

/// Commits the new leaf and reads the cells again, so the control cell and its
/// sequence are current.
fn stored_leaf(
  wiring: Wiring,
  seen: Seen,
  cell: Control,
) -> Result(Seen, Blocked) {
  let committed =
    result.try(store.moved(seen.held, cell), store.commit(wiring.writer, _))
  use Nil <- result.try(committed |> result.replace_error(Unanswered("leaf")))
  use cells <- result.try(
    store.cells(wiring.session)
    |> result.replace_error(Unanswered("cells")),
  )
  use held <- result.map(option.to_result(cells.control, Unanswered("control")))

  Seen(..seen, cells:, held:)
}

/// A wake of a session that is switched on: the consent, and then the pacing.
fn approved(
  wiring: Wiring,
  memory: Memory,
  trigger: insight_failure.Trigger,
  seen: Seen,
  recipient: Recipient,
  custody: String,
) -> Report {
  case permitted(wiring, recipient, custody) {
    Ok(route) -> paced(wiring, memory, trigger, seen, route)

    // No route and no consent send nothing, and the copy says which.
    Error(status) -> Report(publish(wiring, memory, seen, status), None)
  }
}

/// The route a request may take now, or the status that says why none may.
fn permitted(
  wiring: Wiring,
  recipient: Recipient,
  custody: String,
) -> Result(Route, insights.Status) {
  use route <- result.try(
    insight_route.resolve(wiring.catalogue, None)
    |> result.replace_error(insights.NoRoute),
  )
  use current <- result.try(
    wiring.host.custody() |> result.replace_error(insights.Consent),
  )

  // The recipient is compared field by field and the custody token whole.
  case insight_recipient.same(recipient, route.recipient), custody == current {
    True, True -> Ok(route)
    True, False | False, _ -> Error(insights.Consent)
  }
}

/// The work a wake could do.
type Work {
  Work(
    /// The unread parts, oldest first.
    parts: List(Part),
    /// Every fact on the lineage with its standing, in fact order.
    facts: List(Derived),
    /// The coverage state.
    state: At(Progress),
    /// The record the stored parts cover to, when there is one.
    covered: Option(record.Record),
    /// Whether extraction is stopped at a limit of section 1.
    room: Room,
  )
}

/// Whether another part may be extracted.
type Room {
  Open

  /// Facts, claims or part ends are at the limit.
  Full
}

/// What the cells and the branch leave to do.
fn work_of(seen: Seen, state: At(Progress)) -> Work {
  let facts = state.work_out(seen.cells.facts, seen.branch.walked)
  let covered =
    coverage.covered_through(
      seen.branch.records,
      progress.all_ends(state.value),
    )

  Work(
    parts: coverage.unread_parts(seen.branch.records, state.value, seen.mask),
    facts:,
    state:,
    covered: option.then(covered, fn(seq) {
      list.find(seen.branch.records, fn(one) { one.seq == seq })
      |> option.from_result
    }),
    room: room_of(seen.cells, state.value),
  )
}

/// Extraction stops before a request that could pass a limit.
fn room_of(cells: Cells, state: Progress) -> Room {
  let facts =
    list.length(cells.facts) > insight.facts_most - insight.part_facts_most
  let claims =
    list.length(cells.claims) > insight.claims_most - insight.part_claims_most

  // Any one limit stops extraction.
  case facts || claims || progress.parts_stored(state) >= insight.ends_most {
    True -> Full
    False -> Open
  }
}

/// What the pacing book is told.
fn sight_of(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
) -> book.Sight {
  // A session at a limit reports no unread work to the book.
  let #(full, tail) = case work.room {
    Open -> waiting(work.parts)
    Full -> #(0, 0)
  }

  // The last record's time is the session's last activity.
  let last = case list.last(seen.branch.records) {
    Ok(one) -> one.ts
    Error(Nil) -> 0
  }

  let last_brief = option.map(seen.cells.brief, fn(at) { at.value.at })

  book.Sight(
    now_ms: wiring.clock(),
    last_activity_ms: last,
    full_parts: full,
    tail_chars: tail,
    new_facts: new_facts(memory, seen, work),
    last_brief_ms: last_brief,
    refresh_from_ms: option.lazy_unwrap(last_brief, fn() { first_fact(work) }),
    daemon_in_flight: 0,
  )
}

/// How many parts are full, and how many characters the short last one holds.
fn waiting(parts: List(Part)) -> #(Int, Int) {
  list.fold(parts, #(0, 0), fn(found, part) {
    case part.fill {
      render.Closed -> #(found.0 + 1, found.1)
      render.Trailing -> #(found.0, found.1 + part.chars)
    }
  })
}

/// The facts no brief was written from. With no covered record there is no
/// point a brief could cover, so none is new.
fn new_facts(memory: Memory, seen: Seen, work: Work) -> Int {
  let after = int.max(brief_through(seen), memory.stalled)

  // Only facts a brief could cover count.
  case work.covered {
    None -> 0
    Some(_) -> list.count(work.facts, fn(one) { one.fact.n > after })
  }
}

/// The number of the newest fact the stored brief was written from, or 0 for a
/// session with no brief, which has every fact new.
fn brief_through(seen: Seen) -> Int {
  case seen.cells.brief {
    Some(at) -> at.value.through
    None -> 0
  }
}

/// The time of the first fact on the lineage, which the first brief of a busy
/// session is counted from.
fn first_fact(work: Work) -> Int {
  case work.facts {
    [first, ..] -> first.fact.at
    [] -> 0
  }
}

/// Asks the book what is due, and does it.
fn paced(
  wiring: Wiring,
  memory: Memory,
  trigger: insight_failure.Trigger,
  seen: Seen,
  route: Route,
) -> Report {
  // A press of Try again asks for a cut brief once more: the press is the
  // reader's word that the facts alone did not need to change, and a second cut
  // stalls it again, so a press costs one request and never starts a loop.
  let memory = case trigger {
    insight_failure.TryAgain -> Memory(..memory, stalled: 0)
    insight_failure.Timer | insight_failure.Opened -> memory
  }

  // A session's progress cell says how far it was read, and the book decides
  // from it what is due.
  case seen.cells.progress {
    // Turning on creates the state, so a session without one is damaged.
    None -> Report(publish(wiring, memory, seen, insights.Failed), None)
    Some(state) -> {
      let work = work_of(seen, state)
      let sight = sight_of(wiring, memory, seen, work)

      // The book says whether a request is due now.
      case book.decide(memory.book, sight, trigger, wiring.pace) {
        book.Start(kind) ->
          requested(wiring, memory, seen, work, route, kind, sight)
        book.Wait(reason) -> rested(wiring, memory, seen, work, sight, reason)
      }
    }
  }
}

/// A wake that starts nothing: the status, and when to ask again.
fn rested(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  sight: book.Sight,
  reason: book.Reason,
) -> Report {
  // A brief the output limit cut short is not asked for again until a newer
  // fact arrives, so a session left with nothing it will read would otherwise
  // say its insights are current, or behind over a tail too short to read,
  // while no brief covers its facts, and the reader could never mark it caught
  // up nor learn why.
  let cut_brief = memory.stalled > brief_through(seen)

  // Why nothing started decides what the reader is told.
  let status = case reason, work.room, work.parts {
    book.BackingOff, _, _ -> insights.Failed
    book.Occupied, _, _ -> insights.Working
    book.DaemonFull, _, _ -> insights.Behind
    book.NotYet, Full, [_, ..] | book.NothingToDo, Full, [_, ..] ->
      insights.Limit
    book.NotYet, _, _ -> insights.Behind
    book.NothingToDo, _, _ if cut_brief -> insights.Failed
    book.NothingToDo, _, [_, ..] -> insights.Behind
    book.NothingToDo, _, [] -> insights.Current
  }

  Report(
    publish(wiring, memory, seen, status),
    book.wake_at(memory.book, sight, wiring.pace),
  )
}

/// Makes the one request the book started, under one of the daemon's places.
fn requested(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  route: Route,
  kind: book.Kind,
  sight: book.Sight,
) -> Report {
  case wiring.host.acquire(process.self()) {
    // Both places are taken by other sessions.
    Error(Nil) ->
      Report(
        publish(wiring, memory, seen, insights.Behind),
        Some(wiring.clock() + place_wait_ms),
      )
    Ok(release) -> {
      let memory = publish(wiring, memory, seen, insights.Working)
      let memory = Memory(..memory, book: book.began(memory.book, kind))

      // The kind the book started says which request is made.
      let after = case kind, work.parts {
        book.Extract, [part, ..] ->
          extracted(wiring, memory, seen, work, route, part)
        book.Extract, [] -> Stopped(memory)
        book.Brief, _ -> briefed(wiring, memory, seen, work, route)
      }

      release()
      reported(wiring, after, seen, sight)
    }
  }
}

/// How a request left the machine.
type After {
  /// An answer was stored; whatever else is due is asked for at once.
  Stored(Memory)

  /// Something failed and the book holds when to try again.
  Waiting(Memory)

  /// Nothing was sent: the switch, the recipient or the custody changed
  /// between the decision and the send.
  Stopped(Memory)
}

/// The copy and next wake after a request, from the cells as they are now.
fn reported(
  wiring: Wiring,
  after: After,
  before: Seen,
  sight: book.Sight,
) -> Report {
  let now = wiring.clock()

  // How the request ended decides the status and the next wake.
  let #(memory, status, wake) = case after {
    Stored(memory) -> #(memory, insights.Behind, Some(now))
    Waiting(memory) -> #(
      memory,
      insights.Failed,
      book.wake_at(memory.book, sight, wiring.pace),
    )
    Stopped(memory) -> #(
      Memory(..memory, book: book.succeeded(memory.book)),
      insights.Behind,
      Some(now),
    )
  }

  // A press that landed during the request is shown as it is now.
  case store.control(wiring.session) {
    Ok(Some(held)) ->
      case readable(wiring, held) {
        Ok(seen) ->
          Report(publish(wiring, memory, seen, shown(seen, status)), wake)
        Error(why) -> blocked(wiring, memory, why)
      }
    Ok(None) | Error(_) -> Report(publish(wiring, memory, before, status), wake)
  }
}

/// A session switched off during a request is shown as off.
fn shown(seen: Seen, status: insights.Status) -> insights.Status {
  case seen.held.value.switch {
    control.Off -> insights.Off
    control.Approved(..) -> status
  }
}

/// Whether the cell still permits the request about to be sent. It is read
/// again just before the send, so a press that landed since the wake began is
/// honoured (section 2, "R re-reads control").
fn still_permitted(wiring: Wiring, seen: Seen) -> Result(Nil, Nil) {
  use found <- result.try(
    store.control(wiring.session) |> result.replace_error(Nil),
  )
  use held <- result.try(option.to_result(found, Nil))
  let cell = held.value

  // The cell must be the one the wake approved, and still permitted.
  case
    cell.switch == seen.held.value.switch,
    cell.generation == seen.held.value.generation,
    cell.switch
  {
    True, True, control.Approved(recipient:, custody:) ->
      permitted(wiring, recipient, custody)
      |> result.replace(Nil)
      |> result.replace_error(Nil)
    _, _, control.Off | False, _, _ | _, False, _ -> Error(Nil)
  }
}

/// Sends one prompt and writes its usage row, or says why there is no answer.
fn asked(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  route: Route,
  share: spend.Share,
  text: String,
) -> Result(auxiliary.Answer, After) {
  // A prompt the spend module refuses can never be sent as it is.
  use prepared <- result.try(
    insight_send.prepare(share, route, text)
    |> result.map_error(fn(_) {
      Waiting(failed(wiring, memory, insight_failure.Terminal, None))
    }),
  )
  use Nil <- result.try(
    still_permitted(wiring, seen) |> result.replace_error(Stopped(memory)),
  )

  // An answer is accounted before it is read; a failure is classified.
  case insight_send.send(wiring.gateway, prepared, wiring.timeout_ms) {
    Ok(answered) ->
      accounted(wiring, memory, answered.accounting, share)
      |> result.replace(answered)
    Error(typed) -> Error(refused(wiring, memory, typed, share))
  }
}

/// The usage row of one request, written before anything its answer made.
fn accounted(
  wiring: Wiring,
  memory: Memory,
  report: accounting.RequestAccounting,
  share: spend.Share,
) -> Result(Nil, After) {
  auxiliary.record_request(wiring.session, report, phase(share))
  |> result.map_error(fn(_) {
    log.warn(wiring.logger, "insight.usage_unwritten", [])
    Waiting(failed(wiring, memory, insight_failure.B, None))
  })
}

/// The usage ledger's name for a request.
fn phase(share: spend.Share) -> String {
  case share {
    spend.Extraction -> "insight_extract"
    spend.Briefs -> "insight_brief"
  }
}

/// A failed request: its usage row, a closed label in the log, and the failure
/// schedule. The provider's own words are never logged.
fn refused(
  wiring: Wiring,
  memory: Memory,
  typed: auxiliary.Typed,
  share: spend.Share,
) -> After {
  let report = typed.failure.accounting
  let assessment = insight_failure.assess(typed.error, report)
  log.warn(wiring.logger, "insight.request_failed", [
    field.ident(key: "phase", value: phase(share)),
    field.text(key: "error", value: auxiliary.error_label(typed.error)),
  ])
  let advice = option.then(typed.error, insight_failure.advice_of)

  // A usage row that cannot be written is its own failure.
  case accounted(wiring, memory, report, share) {
    Ok(Nil) -> Waiting(failed(wiring, memory, assessment.class, advice))
    Error(after) -> after
  }
}

/// The memory with one more failure on the schedule.
fn failed(
  wiring: Wiring,
  memory: Memory,
  class: insight_failure.Class,
  advice: Option(Int),
) -> Memory {
  Memory(
    ..memory,
    book: book.failed(memory.book, wiring.clock(), class, advice),
  )
}

/// The memory after a request that settled.
fn settled(memory: Memory) -> Memory {
  Memory(..memory, book: book.succeeded(memory.book))
}

/// Extracts one part.
fn extracted(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  route: Route,
  whole: Part,
) -> After {
  let #(part, through) = narrowed(memory, whole)
  let earlier = state.shown_for_request(work.facts)
  let text = prompt.extraction(part, earlier, seen.mask)

  // No answer ends the request as it was classified.
  case asked(wiring, memory, seen, route, spend.Extraction, text) {
    Error(after) -> after
    Ok(answered) ->
      case answered.stop_reason {
        // A cut answer would be cut again for the same part, so a part of more
        // than one record is asked about in smaller pieces.
        message.Length -> cut_off(wiring, memory, work, part, through)
        message.Stop
        | message.Pending
        | message.ToolUse
        | message.Errored
        | message.Aborted
        | message.Deferred ->
          parsed(wiring, memory, seen, work, part, earlier, answered.text)
      }
  }
}

/// The records of the next part that fit the cap, and the sequence of the last
/// record of the range the cap was set for. A part that starts after that
/// range is not capped.
fn narrowed(memory: Memory, whole: Part) -> #(Part, Int) {
  // A part with no cap ends the range at its own last record.
  let last = case list.last(whole.records) {
    Ok(one) -> one.seq
    Error(Nil) -> 0
  }

  // The cap covers the part's records up to the end of the cut range, so a
  // part cut by the renderer past that end is only taken in pieces up to it.
  case memory.narrow, whole.records {
    Some(Narrow(through:, records:)), [first, ..] if first.seq <= through -> {
      let kept =
        whole.records
        |> list.take_while(fn(one) { one.seq <= through })
        |> list.take(records)

      #(render.Part(..whole, records: kept), through)
    }
    Some(_), _ | None, _ -> #(whole, last)
  }
}

/// A part whose answer hit the output limit. A part of several records is
/// asked about again with half as many, which the next wake does; a part of one
/// record cannot be made smaller, so it becomes a gap.
fn cut_off(
  wiring: Wiring,
  memory: Memory,
  work: Work,
  part: Part,
  through: Int,
) -> After {
  // Whether the part can be made smaller decides between the cap and the gap.
  case part.records {
    [_, _, ..] -> {
      log.warn(wiring.logger, "insight.answer_cut_off", [
        field.count("records", list.length(part.records)),
      ])
      let half = list.length(part.records) / 2

      // No answer was stored, but the cap is, so the next request is smaller.
      // The request itself worked, so the failure schedule is cleared.
      Stored(
        Memory(..settled(memory), narrow: Some(Narrow(through:, records: half))),
      )
    }

    // A record that is cut off alone is given up, and the schedule slows the
    // next one, as for an unreadable answer: a model that cuts off every
    // answer is asked less and less often, not once for every record.
    _ ->
      gapped(
        wiring,
        failed(wiring, memory, insight_failure.B, None),
        work,
        part,
        progress.CutOff,
      )
  }
}

/// Reads an extraction answer, and stores it or counts the failure.
fn parsed(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  part: Part,
  earlier: List(Derived),
  text: String,
) -> After {
  let end = part_end(part)

  // An answer is read totally: facts, or a failure to count.
  case answer.parse_extract(text), end {
    _, Error(Nil) -> Waiting(failed(wiring, memory, insight_failure.B, None))
    Ok(given), Ok(end) -> {
      let context = context_of(seen, earlier)
      let checked = validate.extract(given, part, context)
      stored_part(wiring, memory, seen, work, earlier, end, checked)
    }

    // The first unreadable answer is tried once more; the second makes the
    // part a gap, so one part cannot hold up the rest. Both stay on the
    // failure schedule, so a model that never answers readably is asked about
    // the following parts less and less often rather than about all of them
    // at once.
    Error(_), Ok(end) -> {
      log.warn(wiring.logger, "insight.answer_unreadable", [])
      let slowed = failed(wiring, memory, insight_failure.B, None)

      // Only the second unreadable answer for a part gives it up.
      case memory.unread == Some(end.through) {
        True -> gapped(wiring, slowed, work, part, progress.Unreadable)
        False -> Waiting(Memory(..slowed, unread: Some(end.through)))
      }
    }
  }
}

/// Where a part ends: its last record.
fn part_end(part: Part) -> Result(progress.End, Nil) {
  list.last(part.records)
  |> result.map(fn(one) {
    progress.End(through: one.id, seq: one.seq, at: one.ts)
  })
}

/// What validation knows of the session.
fn context_of(seen: Seen, earlier: List(Derived)) -> validate.Context {
  let next_fact =
    list.fold(seen.cells.facts, 0, fn(most, one) { int.max(most, one.n) }) + 1
  let next_claim =
    list.fold(seen.cells.claims, 0, fn(most, one) { int.max(most, one.n) }) + 1
  let names =
    list.filter_map(seen.branch.records, fn(one) {
      case one.body {
        record.Said(source: record.Human(name:, ..), ..) -> Ok(name)
        record.Said(..)
        | record.Responded(..)
        | record.Returned(..)
        | record.Compacted -> Error(Nil)
      }
    })

  validate.Context(
    next_fact:,
    next_claim:,
    shown: set.from_list(list.map(earlier, fn(one) { one.fact.n })),
    names: list.unique(names),
  )
}

/// Commits a read part (commit **P**).
fn stored_part(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  earlier: List(Derived),
  end: progress.End,
  checked: validate.Validated,
) -> After {
  let before = work.state.value
  let last_shown =
    list.fold(progress.all_ends(before), 0, fn(newest, one) {
      int.max(newest, one.at)
    })
  let edits = {
    use after <- result.try(
      progress.add_end(before, end)
      |> result.replace_error(store.Unwritable("insight/state")),
    )
    let after =
      progress.Progress(
        ..after,
        drops: drops.merge(before.drops, checked.drops),
        unseen: state.not_rechecked(
          work.facts,
          earlier,
          before.unseen,
          last_shown,
        ),
        harness: state.counts(seen.branch.records),
      )
    store.part(checked.facts, checked.claims, after, work.state.seq)
  }

  committed(wiring, Memory(..settled(memory), unread: None), edits)
}

/// Commits a part that was given up, with the reason (commit **F**).
fn gapped(
  wiring: Wiring,
  memory: Memory,
  work: Work,
  part: Part,
  reason: progress.GapReason,
) -> After {
  let edits = {
    use first <- result.try(
      list.first(part.records)
      |> result.replace_error(store.Unwritable("insight/state")),
    )
    use end <- result.try(
      part_end(part)
      |> result.replace_error(store.Unwritable("insight/state")),
    )
    use after <- result.try(
      progress.add_gap(
        work.state.value,
        progress.Gap(
          first.seq,
          end.seq,
          end.through,
          wiring.clock(),
          Some(reason),
        ),
      )
      |> result.replace_error(store.Unwritable("insight/state")),
    )
    store.gap(after, work.state.seq)
  }

  committed(wiring, Memory(..memory, unread: None), edits)
}

/// Writes the brief.
fn briefed(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  route: Route,
) -> After {
  let facts = newest(work.facts)
  let limit = brief.line_limit(list.length(seen.branch.records))
  let text = prompt.brief(facts, limit, seen.mask)

  // No answer ends the request as it was classified.
  case asked(wiring, memory, seen, route, spend.Briefs, text) {
    Error(after) -> after
    Ok(answered) ->
      case answered.stop_reason {
        // A cut brief would be cut again until the facts change.
        message.Length -> {
          log.warn(wiring.logger, "insight.brief_cut_short", [])
          Waiting(Memory(..settled(memory), stalled: newest_number(facts)))
        }
        message.Stop
        | message.Pending
        | message.ToolUse
        | message.Errored
        | message.Aborted
        | message.Deferred ->
          case answer.parse_brief(answered.text) {
            Ok(given) ->
              stored_brief(wiring, memory, seen, work, route, facts, given)
            Error(_) -> {
              log.warn(wiring.logger, "insight.answer_unreadable", [])
              Waiting(failed(wiring, memory, insight_failure.B, None))
            }
          }
      }
  }
}

/// The newest facts a brief request carries, still in fact order.
fn newest(facts: List(Derived)) -> List(Derived) {
  facts |> list.reverse |> list.take(brief_facts_most) |> list.reverse
}

/// The number of the last of the facts.
fn newest_number(facts: List(Derived)) -> Int {
  list.fold(facts, 0, fn(most, one) { int.max(most, one.fact.n) })
}

/// Checks a brief and commits it (commit **B**).
fn stored_brief(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  work: Work,
  route: Route,
  facts: List(Derived),
  given: answer.Brief,
) -> After {
  let before = work.state.value
  let names = context_of(seen, []).names
  let checked =
    brief.check(
      given,
      facts,
      names,
      wiring.clock(),
      list.length(seen.branch.records),
    )
  let edits = {
    use covered <- result.try(option.to_result(
      work.covered,
      store.Unwritable("insight/brief"),
    ))
    let point = brief.Covers(covered.id, covered.seq, covered.ts)
    use stamped <- result.try(
      brief.stamp(
        brief.covering(checked.brief, point),
        option.map(seen.cells.brief, fn(at) { at.value }),
        progress.next_brief(before),
        route.resolved.model_id,
      )
      |> result.replace_error(store.Unwritable("insight/brief")),
    )
    let counted =
      progress.with_brief(
        progress.Progress(
          ..before,
          drops: drops.merge(before.drops, checked.drops),
        ),
      )
    store.briefed(
      stamped,
      option.map(seen.cells.brief, fn(at) { at.seq }),
      counted,
      work.state.seq,
    )
  }

  committed(wiring, settled(memory), edits)
}

/// Commits what an answer made. A commit that fails puts the request on the
/// failure schedule, because the part it paid for is still unread.
fn committed(
  wiring: Wiring,
  memory: Memory,
  edits: Result(List(api.ReservedFactEdit), store.Fault),
) -> After {
  // A commit that lands ends the request; any other end is a failure.
  case result.try(edits, store.commit(wiring.writer, _)) {
    Ok(Nil) -> Stored(memory)
    Error(fault) -> {
      log.warn(wiring.logger, "insight.commit_failed", [
        field.ident(key: "fault", value: fault_word(fault)),
      ])

      // A value that cannot be written will not be writable a minute later.
      let class = case fault {
        store.Unwritable(_) -> insight_failure.Terminal
        store.Moved
        | store.Unavailable
        | store.Damaged(_)
        | store.CommitFailed(_) -> insight_failure.B
      }

      Waiting(failed(wiring, memory, class, None))
    }
  }
}

/// A fixed word for a fault, which carries nothing from a cell.
fn fault_word(fault: store.Fault) -> String {
  case fault {
    store.Unavailable -> "unavailable"
    store.Damaged(_) -> "damaged"
    store.Moved -> "moved"
    store.Unwritable(_) -> "unwritable"
    store.CommitFailed(_) -> "failed"
  }
}

/// Sends the copy of the session at a status, when the row would change.
fn publish(
  wiring: Wiring,
  memory: Memory,
  seen: Seen,
  status: insights.Status,
) -> Memory {
  let copy =
    projection.copy_of(
      projection.Of(
        cells: seen.cells,
        branch: seen.branch,
        asks: seen.asks,
        mask: seen.mask,
        now: wiring.clock(),
      ),
      status,
    )

  send_copy(wiring, memory, copy)
}

/// Sends a copy unless it says what the last one said.
fn send_copy(wiring: Wiring, memory: Memory, copy: insights.Copy) -> Memory {
  let same =
    option.map(memory.sent, projection.signature)
    == Some(projection.signature(copy))

  // An unchanged row is not written again.
  case same {
    True -> memory
    False -> {
      wiring.host.write_copy(copy)
      Memory(..memory, sent: Some(copy))
    }
  }
}
