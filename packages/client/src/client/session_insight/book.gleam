//// When the session-insights machine may start a request, as pure functions
//// of the book, what the machine sees and the time.
////
//// ## Flow
////
//// `decide` → `began` → `succeeded` or `failed`; `wake_at` says when to ask
//// again.
////
//// `client/session_insight` runs one machine per resident session
//// (protocol-change/135, section 9). Each wake of the machine asks `decide`
//// whether to start an extraction, start a brief, or wait, and `wake_at`
//// when to ask again. This module owns that answer and nothing else. It
//// reads no clock and sends nothing: the caller passes `Sight`, which holds
//// the time and the counts it read from the session's store, and gets a
//// `Verdict` back as data.
////
//// 1. `decide` starts at most one request. A session has one request out at
////    a time, which the book enforces by recording it (`began`), and the
////    daemon has at most `Pace.daemon_limit` requests out, a count the
////    caller passes because the book of one session cannot see the others.
//// 2. An extraction is due when a full part waits, or when at least
////    `Pace.short_part_chars` characters of a shorter last part wait and the
////    session has been quiet for `Pace.idle_ms`. A brief is due when the
////    session has been quiet for `Pace.idle_ms` and has a new fact, or has
////    at least `Pace.brief_facts` new facts and `Pace.refresh_ms` have
////    passed since `Sight.refresh_from_ms`. Two briefs are at least
////    `Pace.brief_gap_ms` apart. When both are due, the extraction goes
////    first, because a brief only reads facts that extraction has stored.
//// 3. The failure schedule is `client/insight_failure`'s, held here as a
////    `Health` value: `failed` records a failure and `succeeded` forgets
////    every failure. After a failure, `decide` waits for
////    `insight_failure.may_attempt`. That schedule never stops for good: its
////    waits grow from one minute to half an hour or six hours, and after a
////    run of failures that lasts seven full days and has failed on seven
////    separate days every class tries once a day, which is the longest wait.
////
//// # Time is an input
////
//// `Sight.now_ms` is the only clock. The quiet time and the brief gap are
//// measured from times the store holds, so a clock that goes back makes the
//// session look less quiet and a brief look more recent, and only delays an
//// attempt. The failure schedule treats a far step back as due, as
//// `insight_failure` explains, so no state of the book waits for good.

import client/insight_failure.{type Class, type Health}
import gleam/int
import gleam/option.{type Option, None, Some}

/// The two requests the machine makes.
pub type Kind {
  /// Read a part of the session and store the facts in it.
  Extract

  /// Write the brief from the stored facts.
  Brief
}

/// Whether this session has a request out.
pub type Flight {
  /// No request is out.
  Free

  /// A request of this kind has begun and has not ended.
  Out(kind: Kind)
}

/// The numbers the book paces by. `default_pace` in production.
pub type Pace {
  Pace(
    /// How long the session must be quiet before a short last part is read
    /// or a brief is written, in milliseconds.
    idle_ms: Int,
    /// How many characters a shorter last part must hold to be read.
    short_part_chars: Int,
    /// How many new facts a running session needs before a brief is written
    /// without waiting for quiet.
    brief_facts: Int,
    /// How long after `Sight.refresh_from_ms` such a brief may be written, in
    /// milliseconds.
    refresh_ms: Int,
    /// The least time between two briefs, in milliseconds.
    brief_gap_ms: Int,
    /// How many requests may be out in the whole daemon.
    daemon_limit: Int,
  )
}

/// The shipped pacing of the design (section 4.6): 60 seconds of quiet,
/// 1,500 characters, 10 new facts and 15 minutes for a running session, 10
/// minutes between briefs, and two requests for the daemon. The design
/// first said 60 and 30 minutes, which left an agent that runs for hours
/// with an hour-old brief; a brief costs about a third of a cent on a
/// summarize model, so four an hour on a busy session cost a few cents.
pub const default_pace =
  Pace(
    idle_ms: 60_000,
    short_part_chars: 1500,
    brief_facts: 10,
    refresh_ms: 900_000,
    brief_gap_ms: 600_000,
    daemon_limit: 2,
  )

/// What the machine sees at one wake. The counts come from the session's
/// store and are never negative; a negative one is read as zero.
pub type Sight {
  Sight(
    /// The time now, in Unix milliseconds.
    now_ms: Int,
    /// When the session last committed a record.
    last_activity_ms: Int,
    /// How many full parts wait to be read.
    full_parts: Int,
    /// How many characters the unread tail holds when it is shorter than a
    /// part.
    tail_chars: Int,
    /// How many facts are stored that no brief covers.
    new_facts: Int,
    /// The time of the last brief, when there is one.
    last_brief_ms: Option(Int),
    /// The time a running session's brief is counted from: the last brief, or
    /// the first fact when there is no brief.
    refresh_from_ms: Int,
    /// How many requests are out in the whole daemon, this session's
    /// included.
    daemon_in_flight: Int,
  )
}

/// What `decide` says to do.
pub type Verdict {
  /// Start this request now, and tell the book with `began`.
  Start(kind: Kind)

  /// Start nothing, for this reason.
  Wait(reason: Reason)
}

/// Why nothing starts.
pub type Reason {
  /// This session has a request out.
  Occupied

  /// The daemon has as many requests out as it may.
  DaemonFull

  /// Nothing is waiting to be read or written.
  NothingToDo

  /// Work is waiting, and quiet time or the gap between briefs has not
  /// passed.
  NotYet

  /// Work is due, and the failure schedule says to wait.
  BackingOff
}

/// One session's pacing: the failure schedule and the request out.
pub opaque type Book {
  Book(health: Health, flight: Flight)
}

/// A book for a session that has not failed and has nothing out.
///
/// ## Examples
///
/// ```gleam
/// assert book.flight(book.new()) == book.Free
/// ```
pub fn new() -> Book {
  Book(health: insight_failure.Healthy, flight: Free)
}

/// The failure schedule's state, for the status the owner sees.
///
/// ## Examples
///
/// ```gleam
/// assert book.health(book.new()) == insight_failure.Healthy
/// ```
pub fn health(book: Book) -> Health {
  book.health
}

/// The request this session has out.
///
/// ## Examples
///
/// ```gleam
/// assert book.flight(book.began(book.new(), book.Extract))
///   == book.Out(book.Extract)
/// ```
pub fn flight(book: Book) -> Flight {
  book.flight
}

/// Records that a request has begun. It is called with the kind `decide`
/// returned, so a second `decide` is answered `Occupied` until the request
/// ends.
///
/// ## Examples
///
/// ```gleam
/// let started = book.began(book.new(), book.Brief)
/// assert book.flight(started) == book.Out(book.Brief)
/// ```
pub fn began(book: Book, kind: Kind) -> Book {
  Book(..book, flight: Out(kind))
}

/// Records that the request settled. Every failure is forgotten: the
/// ladders, the first failure of the run and the count of failed days.
///
/// ## Examples
///
/// ```gleam
/// let started = book.began(book.new(), book.Extract)
/// assert book.succeeded(started) == book.new()
/// ```
pub fn succeeded(_book: Book) -> Book {
  new()
}

/// Records that the request failed, and fixes the time of the next attempt
/// from its class and the provider's advice, as
/// `insight_failure.failed` does.
///
/// ## Examples
///
/// ```gleam
/// let started = book.began(book.new(), book.Extract)
/// let failed = book.failed(started, 0, insight_failure.A, None)
/// assert insight_failure.next_at(book.health(failed)) == Some(60_000)
/// ```
pub fn failed(
  book: Book,
  now_ms: Int,
  class: Class,
  retry_after_ms: Option(Int),
) -> Book {
  Book(
    health: insight_failure.failed(book.health, now_ms, class, retry_after_ms),
    flight: Free,
  )
}

/// Says whether to start a request. The trigger is what woke the machine; it
/// matters only while failing, where a session open and the owner's "Try
/// again" start an attempt earlier than the timer, as
/// `insight_failure.may_attempt` says.
///
/// ## Examples
///
/// ```gleam
/// // A full part is waiting and nothing has failed.
/// let sight = book.Sight(..quiet_sight, full_parts: 1)
/// assert book.decide(book.new(), sight, insight_failure.Timer,
///   book.default_pace) == book.Start(book.Extract)
/// ```
pub fn decide(
  book: Book,
  sight: Sight,
  trigger: insight_failure.Trigger,
  pace: Pace,
) -> Verdict {
  let now = int.clamp(sight.now_ms, 0, insight_failure.max_time_ms)

  // A request out takes the session's one place, and the daemon's places
  // are counted by the caller across every session.
  case book.flight {
    Out(_) -> Wait(Occupied)
    Free ->
      case sight.daemon_in_flight >= pace.daemon_limit {
        True -> Wait(DaemonFull)
        False -> pick(book, sight, trigger, pace, now)
      }
  }
}

/// The request that is due now, if the failure schedule allows one.
fn pick(
  book: Book,
  sight: Sight,
  trigger: insight_failure.Trigger,
  pace: Pace,
  now: Int,
) -> Verdict {
  let extract = extract_at(sight, pace)
  let brief = brief_at(sight, pace)

  // Extraction goes first when both are due, since a brief reads the facts
  // that extraction stores.
  case due(extract, now), due(brief, now) {
    True, _ -> gate(book, Extract, trigger, now)
    False, True -> gate(book, Brief, trigger, now)
    False, False ->
      case extract, brief {
        None, None -> Wait(NothingToDo)
        _, _ -> Wait(NotYet)
      }
  }
}

/// Whether a due time has been reached; no time at all is never due.
fn due(at: Option(Int), now: Int) -> Bool {
  case at {
    Some(time) -> time <= now
    None -> False
  }
}

/// Starts the request unless the failure schedule says to wait.
fn gate(
  book: Book,
  kind: Kind,
  trigger: insight_failure.Trigger,
  now: Int,
) -> Verdict {
  case insight_failure.may_attempt(book.health, trigger, now) {
    True -> Start(kind)
    False -> Wait(BackingOff)
  }
}

/// The earliest time an extraction is due by its own rules, when anything
/// waits to be read. A full part is due at once, which is time 0.
fn extract_at(sight: Sight, pace: Pace) -> Option(Int) {
  case sight.full_parts > 0, sight.tail_chars >= pace.short_part_chars {
    True, _ -> Some(0)
    False, True -> Some(sight.last_activity_ms + pace.idle_ms)
    False, False -> None
  }
}

/// The earliest time a brief is due by its own rules, when any fact is new:
/// after quiet, or after the refresh time when there are enough facts, and
/// never within the gap after the last brief.
fn brief_at(sight: Sight, pace: Pace) -> Option(Int) {
  let quiet = sight.last_activity_ms + pace.idle_ms
  let refresh = sight.refresh_from_ms + pace.refresh_ms

  // No earlier brief means no gap to wait out.
  let gap = case sight.last_brief_ms {
    Some(last) -> last + pace.brief_gap_ms
    None -> 0
  }

  // Enough facts make the brief due at the earlier of quiet and the refresh
  // time; fewer wait for quiet; none leave nothing to write. The gap after
  // the last brief holds for all of them.
  case sight.new_facts >= pace.brief_facts, sight.new_facts > 0 {
    True, _ -> Some(int.max(int.min(quiet, refresh), gap))
    False, True -> Some(int.max(quiet, gap))
    False, False -> None
  }
}

/// The earliest time `decide` can start a request on the timer, if the
/// session and the daemon are free and the sight does not change: when the
/// work is due, and not before the failure schedule's next attempt. `None`
/// when nothing is waiting or a request is out, because the end of that
/// request wakes the machine. The time may be in the past, which means now.
///
/// ## Examples
///
/// ```gleam
/// // A shorter last part of 2,000 characters, last written at 10_000.
/// assert book.wake_at(book.new(), sight, book.default_pace) == Some(70_000)
/// ```
pub fn wake_at(book: Book, sight: Sight, pace: Pace) -> Option(Int) {
  case book.flight {
    Out(_) -> None
    Free ->
      case extract_at(sight, pace), brief_at(sight, pace) {
        None, None -> None
        Some(extract), None -> Some(after_failure(book, extract))
        None, Some(brief) -> Some(after_failure(book, brief))
        Some(extract), Some(brief) ->
          Some(after_failure(book, int.min(extract, brief)))
      }
  }
}

/// A time moved no earlier than the failure schedule's next attempt.
fn after_failure(book: Book, at: Int) -> Int {
  case insight_failure.next_at(book.health) {
    Some(next) -> int.max(at, next)
    None -> at
  }
}
