//// The insights machine: one per resident session whose daemon has the
//// development flag on. It decides when to wake, and runs each wake in a task
//// of its own (protocol-change/135, section 9).
////
//// ## Flow
////
//// `start` → `handle` → `launch` → `relayed` → `finished` → `armed`
////
//// 1. `start` builds the machine, binds the address the writer sends commit
////    hints to, and wakes once for the session's open.
//// 2. `handle` takes one `Message`. Resting, a timer or a press starts a
////    wake, and a commit hint brings the next wake nearer. Working, both are
////    remembered and acted on when the wake ends.
//// 3. `launch` runs `client/session_insight/cycle.run` as a one-task weft run
////    under a deadline, relayed into a sink made for it.
//// 4. `relayed` holds the report until the run's last word, which proves the
////    task has exited.
//// 5. `finished` takes the report's memory, or counts a lost wake as a
////    failure, and `armed` sets the one timer.
////
//// # Why a task for each wake
////
//// A wake reads a whole branch and may hold a provider request for minutes.
//// In a task of its own, that memory goes when the wake ends, a crash costs
//// one wake and not the session's service tree, and the machine keeps
//// answering its mailbox. The phase is what makes one wake, and so one
//// request, at a time in a session.
////
//// # Hints are not work
////
//// A commit hint only says that something was written. It sets the next wake
//// `quiet_ms` away unless one is sooner, so a busy session is read a few
//// times a minute and not once a commit. A lost hint costs nothing that the
//// next one, or the session's next open, does not recover.

import client/insight_failure
import client/session_insight/book
import client/session_insight/cycle
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import runtime/writer
import weft
import weft/actor
import weft/registry as address
import weft/state_machine as sm

/// How long after a commit hint the machine wakes, in milliseconds.
pub const quiet_ms = 15_000

/// How long one request may take, in milliseconds.
pub const request_timeout_ms = 180_000

/// How much longer than its request a whole wake may take before it is cut
/// off, in milliseconds.
const wake_margin_ms = 60_000

/// The name of the one timer.
const timer = "wake"

/// What the machine is started with.
pub type Wiring {
  Wiring(
    /// What each wake runs over.
    cycle: cycle.Wiring,
    /// The address a press is cast to.
    name: address.Address(Message),
    /// The address the runtime writer sends commit hints to, bound by the
    /// initialiser, so a restart binds it again.
    commits: address.Address(writer.Event),
    /// How long after a commit hint to wake, `quiet_ms` in production.
    quiet_ms: Int,
  )
}

/// The machine's mailbox.
pub opaque type Message {
  /// The timer, or the first wake.
  Woke(trigger: insight_failure.Trigger)

  /// The writer committed.
  Committed

  /// The owner pressed the switch.
  Pressed

  /// The running wake said something.
  Relayed(pulled: weft.Pulled(cycle.Report, Nil))
}

type Phase {
  /// No wake is running.
  Resting

  /// One wake is running.
  Working
}

/// What arrived while a wake ran.
type Arrived {
  Nothing
  Hint
  Press
}

/// The running wake's sink and the report it has delivered, if any.
type Flight {
  Flight(
    sink: Subject(weft.Pulled(cycle.Report, Nil)),
    report: Option(cycle.Report),
  )
}

type Data {
  Data(
    wiring: Wiring,
    inbox: Subject(Message),
    commits: Subject(writer.Event),
    memory: cycle.Memory,
    /// When the armed timer fires, in the wiring's clock.
    due: Option(Int),
    arrived: Arrived,
    flight: Option(Flight),
  )
}

/// Starts the machine.
///
/// ## Examples
///
/// ```gleam
/// // session_insight.start(wiring)
/// ```
pub fn start(wiring: Wiring) -> actor.StartResult(Subject(Message)) {
  builder(wiring) |> sm.start
}

/// The machine as a supervision child for the restartable service tier. A
/// restart forgets the failure schedule and reads the session again, as an
/// open does.
///
/// ## Examples
///
/// ```gleam
/// // sup.add(builder, session_insight.supervised(wiring))
/// ```
pub fn supervised(wiring: Wiring) -> ChildSpecification(Subject(Message)) {
  sm.supervised(builder(wiring))
}

/// Tells the machine the owner pressed the switch, so it acts at once. A
/// session with no machine drops it.
///
/// ## Examples
///
/// ```gleam
/// // session_insight.pressed(name)
/// ```
pub fn pressed(name: address.Address(Message)) -> Nil {
  let _sent = address.send(name, Pressed)
  Nil
}

/// The machine's builder.
fn builder(
  wiring: Wiring,
) -> sm.Builder(Phase, Data, Message, Subject(Message)) {
  sm.new_with_initialiser(5000, fn(inbox) {
    use commits <- result.try(address.register_self(wiring.commits))
    let data =
      Data(
        wiring:,
        inbox:,
        commits:,
        memory: cycle.fresh(),
        due: None,
        arrived: Nothing,
        flight: None,
      )

    // The session's open is the first wake.
    process.send(inbox, Woke(insight_failure.Opened))

    sm.initialised(Resting, data)
    |> sm.selecting(selector(data))
    |> sm.returning(inbox)
    |> Ok
  })
  |> sm.addressed(wiring.name)
  |> sm.on_event(handle)
}

/// The inbox, the writer's hints and the running wake's sink.
fn selector(data: Data) -> process.Selector(Message) {
  let base =
    process.new_selector()
    |> process.select(data.inbox)
    |> process.select_map(data.commits, fn(_hint) { Committed })

  // A sink is selected only while a wake runs.
  case data.flight {
    None -> base
    Some(flight) -> process.select_map(base, flight.sink, Relayed)
  }
}

/// One event.
fn handle(
  phase: Phase,
  data: Data,
  message: Message,
) -> sm.Next(Phase, Data, Message) {
  case phase, message {
    Resting, Woke(trigger:) -> launch(data, trigger)
    Resting, Pressed -> launch(data, insight_failure.TryAgain)
    Resting, Committed -> hinted(data)

    // A timer that fired as a wake started, or a hint during one, is a hint.
    Working, Woke(..) | Working, Committed ->
      sm.keep(Data(..data, arrived: noted(data.arrived, Hint)))
    Working, Pressed ->
      sm.keep(Data(..data, arrived: noted(data.arrived, Press)))
    Working, Relayed(pulled:) -> relayed(data, pulled)

    // No sink is selected while resting, so this is totality.
    Resting, Relayed(..) -> sm.keep(data)
  }
}

/// A press outranks a hint.
fn noted(held: Arrived, new: Arrived) -> Arrived {
  case held, new {
    Press, _ | _, Press -> Press
    _, Hint | Hint, Nothing -> Hint
    Nothing, Nothing -> Nothing
  }
}

/// Brings the next wake no further away than `quiet_ms`.
fn hinted(data: Data) -> sm.Next(Phase, Data, Message) {
  let now = data.wiring.cycle.clock()
  let target = now + data.wiring.quiet_ms

  // A wake already sooner than this one is left armed.
  case data.due {
    Some(due) if due <= target -> sm.keep(data)
    Some(_) | None ->
      sm.keep(Data(..data, due: Some(target)))
      |> sm.with_named_timeout(
        name: timer,
        after: data.wiring.quiet_ms,
        sending: Woke(insight_failure.Timer),
      )
  }
}

/// Runs one wake.
fn launch(
  data: Data,
  trigger: insight_failure.Trigger,
) -> sm.Next(Phase, Data, Message) {
  let sink = process.new_subject()
  let wiring = data.wiring.cycle
  let memory = data.memory
  let _relay =
    weft.new([fn() { Ok(cycle.run(wiring, memory, trigger)) }])
    |> weft.deadline(wiring.timeout_ms + wake_margin_ms)
    |> weft.start_relayed(to: sink)
  let data =
    Data(..data, due: None, arrived: Nothing, flight: Some(Flight(sink, None)))

  sm.transition(to: Working, data:)
  |> sm.cancel_timeout(name: timer)
  |> sm.with_selector(selector(data))
}

/// Holds a wake's report until its run ends.
fn relayed(
  data: Data,
  pulled: weft.Pulled(cycle.Report, Nil),
) -> sm.Next(Phase, Data, Message) {
  case pulled {
    weft.PulledOutcome(outcome:) ->
      sm.keep(
        Data(
          ..data,
          flight: option.map(data.flight, fn(flight) {
            Flight(..flight, report: report_of(outcome))
          }),
        ),
      )
    weft.NotYet -> sm.keep(data)
    weft.AllDelivered | weft.RunLost(..) -> finished(data)
  }
}

/// The report of a completed wake. Every other ending lost it. All seven
/// outcomes are written out (`docs/weft.md`, rule 9).
fn report_of(outcome: weft.Outcome(cycle.Report, Nil)) -> Option(cycle.Report) {
  case outcome {
    weft.Completed(value:, ..) -> Some(value)
    weft.Failed(..)
    | weft.Crashed(..)
    | weft.Abandoned(..)
    | weft.NeverStarted(..)
    | weft.DrainProofLost(..)
    | weft.CancellationUnconfirmed(..) -> None
  }
}

/// Ends a wake and arms the next one.
fn finished(data: Data) -> sm.Next(Phase, Data, Message) {
  let now = data.wiring.cycle.clock()

  // A run that delivered no report lost its wake.
  let report = case option.then(data.flight, fn(flight) { flight.report }) {
    Some(report) -> report
    None -> lost(data.memory, now)
  }

  // A press during the wake is acted on at once; a hint brings the next wake
  // no further away than the quiet time.
  let wake = case data.arrived, report.wake_at {
    Press, _ -> {
      process.send(data.inbox, Pressed)
      report.wake_at
    }
    Hint, Some(at) -> Some(int.min(at, now + data.wiring.quiet_ms))
    Hint, None -> Some(now + data.wiring.quiet_ms)
    Nothing, at -> at
  }

  let data =
    Data(
      ..data,
      memory: report.memory,
      due: wake,
      arrived: Nothing,
      flight: None,
    )

  armed(sm.transition(to: Resting, data:), wake, now)
  |> sm.with_selector(selector(data))
}

/// The report of a wake that crashed or was cut off: its request may have
/// been billed, so it goes on the failure schedule, which says when to wake.
fn lost(memory: cycle.Memory, now: Int) -> cycle.Report {
  let memory = cycle.lost(memory, now)

  cycle.Report(memory, insight_failure.next_at(book.health(memory.book)))
}

/// A step with the timer armed for `wake`, when there is one.
fn armed(
  step: sm.Step(Phase, Data, Message, postponing),
  wake: Option(Int),
  now: Int,
) -> sm.Step(Phase, Data, Message, postponing) {
  case wake {
    None -> step
    Some(at) ->
      sm.with_named_timeout(
        step,
        name: timer,
        after: int.max(at - now, 0),
        sending: Woke(insight_failure.Timer),
      )
  }
}
