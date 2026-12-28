//// The executor's half of the owner port: an `OwnerServices` whose every
//// function is a message to the orchestrator.
////
//// A workspace plane built on the executor asks its owner for a handful of
//// things while a tool runs: a decision on a policy refusal, a reserved fact,
//// a completion notice, a capability whose state lives with the
//// conversation. Locally those are direct calls (`owner_services.local`).
//// Here they are `OwnerMessage`s to the session's owner port, and the plane
//// cannot tell which it was given.
////
//// ## Waiting without trusting the other side to answer
////
//// Every request is a monitored call (`broker/internal/call.try_call`, never
//// `process.call`, which exits its caller when the callee is gone). If the
//// owner port dies, the node disconnects, or no reply comes inside the
//// budget, the function returns the in-band failure that fits its type, so the
//// tool run that asked reaches a terminal outcome instead of waiting on a
//// reply nobody will send:
////
//// | Function | When the owner is unavailable |
//// | --- | --- |
//// | `escalate` | `Settle`: the refusal stands, as with no escalation plane |
//// | fact operations | `Failed("owner unavailable")` |
//// | `capability` | a denial with code `owner_unavailable` |
//// | `holds` | `AgencyUnavailable` |
//// | `notify`, `strand_activity`, `wake` | an error naming the owner |
//// | `output` | the tail is dropped, as any lost tail is |
////
//// An escalation can legitimately wait the length of a human decision, so its
//// budget is the call's own remaining time, taken from the refusal's deadline
//// on this machine's clock, plus a small slack for the round trip. Only the
//// remaining duration crosses the wire, never the deadline itself, because the
//// two machines' clocks differ.
////
//// ## Waiting out a link cut
////
//// A background program's typed input loop (`cap/execution.serve`) ends on
//// the first failed receive, so a capability denied at the first `DOWN` would
//// end every such program on any link cut, however short. A few owner-bound
//// calls therefore wait for the link instead (`patience`). When the owner
//// port's node is not connected, a monitor of the port fires at once with
//// `noconnection`; for these calls that is a reason to poll again, every
//// 100 ms, re-reading the link's current port each time, until a send is
//// answered or the call's wait runs out. The executor never dials, so the link
//// comes back when the orchestrator reconnects. A `DOWN` for any other reason
//// is a port that is gone, and is denied at once.
////
//// | Call | Why a second send is safe | Wait | When the wait runs out |
//// | --- | --- | --- | --- |
//// | `execution.receive`, `execution.receive_enveloped` | keyed by the program's cursor | its own `within_ms`, at most the owner's 30 s | "no input yet" |
//// | `execution.ready`, `execution.progress`, `execution.delivery` | the same observation recorded again | 120 s | `owner_unavailable` |
////
//// Every other capability keeps the immediate denial, because a second send
//// of a spawn, a note write, a schedule or a peer message could act twice.
////
//// ## A link that can be re-pointed
////
//// A runtime incarnation that attaches again to a scope that stayed open has a
//// new owner port, and the workspace plane built for the first one must not be
//// rebuilt. So the plane holds a `Link`, a one-cell process that names the
//// current owner port, and `services` reads the cell on every call. Replacing
//// the cell changes where every later call goes. A call already waiting on the
//// old port ends through its monitor when that port dies, which it does with
//// the runtime that owned it.

import broker/framing.{type CapOutcome}
import broker/internal/call
import client/escalate
import client/owner_services.{
  type ExecutionTerms, type OwnerCapCall, type OwnerServices, OwnerServices,
}
import client/remote/protocol.{type OwnerMessage}
import codemode/internal/args
import codemode/satellite.{type CapDenial}
import core/clock.{type Clock}
import core/msgpack
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import runtime/effects
import tools/agent
import tools/tool
import weft/actor
import weft/poll

/// The cell that names the current owner port.
pub opaque type Link {
  Link(cell: Subject(Message))
}

type Message {
  Current(reply: Subject(Subject(OwnerMessage)))
  Replace(port: Subject(OwnerMessage))
  Stop
}

/// The sentence every unavailable fact operation carries.
pub const unavailable_text = "owner unavailable"

/// The code of the capability denial an unavailable owner produces.
pub const unavailable_code = "owner_unavailable"

// How long a call may wait for the cell itself, which only answers a read.
const cell_wait_ms = 1000

// The round trip an escalation is given beyond the call's remaining time.
const escalate_slack_ms = 2000

// Budgets for requests that read or write one record or one strand.
const record_wait_ms = 15_000

/// How long the host waits for the owner's identity while it builds a scope's
/// plane, in milliseconds. The answer is one read of a value the owner already
/// holds, and it is optional, so the wait is much shorter than a record's.
pub const identity_wait_ms = 5000

// A capability can run a spawn or a note write on the owner, so it gets far
// longer than a record read.
const capability_wait_ms = 120_000

// How often a call that waits out a link cut looks for the link again.
const link_poll_ms = 100

/// The slack an interaction with a background execution is given beyond its
/// own wait, in milliseconds, for the owner's round trip.
pub const interaction_slack_ms = 2000

/// Starts a link naming `port`, linked to the caller.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(link) = owner_link.start(port)
/// ```
pub fn start(port: Subject(OwnerMessage)) -> Result(Link, String) {
  actor.new(port)
  |> actor.on_message(hold)
  |> actor.start
  |> result.map(fn(started) { Link(cell: started.data) })
  |> result.map_error(string.inspect)
}

/// Points every later call at a new owner port.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.replace(link, next_port)
/// ```
pub fn replace(link: Link, port: Subject(OwnerMessage)) -> Nil {
  process.send(link.cell, Replace(port))
}

/// Ends the link's process. Calls made afterwards find no owner.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.stop(link)
/// ```
pub fn stop(link: Link) -> Nil {
  process.send(link.cell, Stop)
}

/// The workspace's `OwnerServices`, backed by messages to whichever owner port
/// the link currently names.
///
/// `clock` is the executor's clock, the one the plane's budgets and the
/// refusals' deadlines are read from. Building the plane on any other clock
/// makes an escalation's remaining time meaningless.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.services(link, clock)
/// ```
pub fn services(link: Link, clock: Clock) -> OwnerServices {
  OwnerServices(
    escalate: fn(refused) { decide(link, clock, refused) },
    facts: owner_services.FactAccess(
      cell: fn(key) {
        ask(link, record_wait_ms, protocol.FactGet(key, _))
        |> fact_answer
      },
      put: fn(key, value, expected) {
        ask(link, record_wait_ms, protocol.FactPut(key, value, expected, _))
        |> fact_answer
      },
      put_blind: fn(key, value) {
        ask(link, record_wait_ms, protocol.FactPutBlind(key, value, _))
        |> fact_answer
      },
      delete: fn(key) {
        ask(link, record_wait_ms, protocol.FactDelete(key, _))
        |> fact_answer
      },
      list: fn(prefix) {
        ask(link, record_wait_ms, protocol.FactList(prefix, _))
        |> fact_answer
      },
    ),
    output: fn(run) { tail_to(link, run) },
    capability: fn(call) { capability(link, call) },
    holds: fn(caller, name) {
      ask(link, record_wait_ms, protocol.Holds(caller, name, _))
      |> result.lazy_unwrap(fn() { Error(agent.AgencyUnavailable) })
    },
    notify: fn(strand, work, text) {
      ask(link, record_wait_ms, protocol.Notify(strand, work, text, _))
      |> result.lazy_unwrap(fn() { Error(unavailable_text) })
    },
    strand_activity: fn(strand) {
      ask(link, record_wait_ms, protocol.StrandActivity(strand, _))
      |> result.lazy_unwrap(fn() { Error(unavailable_text) })
    },
    wake: fn(strand, text) {
      ask(link, record_wait_ms, protocol.Wake(strand, text, _))
      |> result.lazy_unwrap(fn() { Error(unavailable_text) })
    },
    launch_execution: fn(terms) {
      ask(link, record_wait_ms, protocol.LaunchExecution(terms, _))
      |> result.lazy_unwrap(fn() { Error(launch_unanswered(terms)) })
    },
    interact_execution: fn(strand, handle, interaction, within_ms) {
      ask(
        link,
        int.max(0, within_ms) + interaction_slack_ms,
        protocol.InteractExecution(strand, handle, interaction, within_ms, _),
      )
      |> result.lazy_unwrap(fn() { Error(unavailable_text) })
    },
  )
}

/// Asks the current owner port for the session's MCP plan, which the host
/// does once while it builds a scope's plane, after the attach's version check.
/// An owner that does not answer within the record budget fails the build, and
/// the orchestrator's next attach builds again.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(plan) = owner_link.mcp_plan(link)
/// ```
pub fn mcp_plan(link: Link) -> Result(protocol.McpPlan, String) {
  ask(link, record_wait_ms, protocol.AskMcpPlan)
  |> result.map_error(fn(fault) {
    // This match resolves fault before the surrounding protocol step continues.
    // This match resolves fault before the enclosing validation continues.
    case fault {
      call.NoReply -> "the session's owner did not send its MCP plan"
      call.CalleeGone -> "the session's owner is gone"
    }
  })
}

/// Asks the current owner port how much less than this machine's own policy the
/// session is allowed, which the host does once while it builds a scope's plane.
///
/// An owner that does not answer within the record budget fails the build, as a
/// missing MCP plan does. Building on this machine's policy instead would give a
/// session that must have no network whatever its neighbours have.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.confinement(link) == Ok(protocol.MachinePolicy)
/// ```
pub fn confinement(link: Link) -> Result(protocol.Confinement, String) {
  ask(link, record_wait_ms, protocol.AskConfinement)
  |> result.map_error(fn(fault) {
    // Both faults leave the limit unknown, and the build ends with either.
    case fault {
      call.NoReply -> "the session's owner did not send its limits"
      call.CalleeGone -> "the session's owner is gone"
    }
  })
  |> result.flatten
}

/// Asks the current owner port for the author the session's commits carry,
/// which the host does once while it builds a scope's plane, after the
/// attach's version check, as it asks for the MCP plan.
///
/// The answer is checked again here with `protocol.git_identity_of`, because the
/// executor is where a hostile repository and a planted home directory live and
/// a value the owner should have refused costs nothing to refuse twice. An owner
/// that does not answer within the record budget, is gone, has no identity or
/// sent one that fails the check is `None`, and the session behaves as it did
/// before the message existed. Unlike the MCP plan, the identity never fails the
/// build: a session can run without an author, and Git refuses its commits. The
/// wait is `within_ms`, which the host takes from `identity_wait_ms`, because an
/// owner that is present and slow should not hold a build for the whole record
/// budget over an optional answer.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.git_identity(link, owner_link.identity_wait_ms) == option.Some(protocol.GitIdentity("Ada", "ada@example.invalid"))
/// ```
pub fn git_identity(
  link: Link,
  within_ms: Int,
) -> Option(protocol.GitIdentity) {
  // An unanswered ask is no identity, and an identity that was answered is
  // judged again before anything uses it.
  case ask(link, within_ms, protocol.AskGitIdentity) {
    Ok(Some(protocol.GitIdentity(name:, email:))) ->
      protocol.git_identity_of(name, email)
    Ok(None) | Error(_) -> None
  }
}

/// The refusal a launch gets when the owner's answer never came. The launch
/// may still have been claimed: the request can have reached the owner and only
/// the reply been lost. The handle is a digest of the launching call's
/// coordinates, which the executor has, so the model is told the handle it can
/// check or cancel instead of waiting for a notice that may or may not come.
/// The untrusted link's proxy answers a launch the same way when its
/// orchestrator's connection drops.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.launch_unanswered(terms)
/// // -> "the session's owner did not answer the launch; ..."
/// ```
pub fn launch_unanswered(terms: ExecutionTerms) -> String {
  let handle =
    agent.call_site_digest(agent.Caller(
      strand: terms.strand,
      operation: terms.op_id,
      step_id: terms.launch_step,
      source_index: terms.source_index,
      minter: agent.ToolCall,
    ))
  "the session's owner did not answer the launch; the program may have been "
  <> "launched as execution "
  <> handle
  <> ", and `code_mode` with mode `check` or `cancel` and that handle will say"
}

// --- capabilities ----------------------------------------------------------------

// How long an owner-bound call waits for a cut link to come back, and what it
// answers when that wait runs out.
type Patience {
  // Denied at the first `DOWN`, as every capability was before the link-cut
  // rule: a second send could act twice.
  Immediate

  // Waits up to `ms` for the link. A receive that runs out answers that no
  // input arrived; any other call is denied.
  WaitsFor(ms: Int, exhausted: Exhausted)
}

type Exhausted {
  NoInputYet
  Unreachable
}

// The calls safe to send again after a lost reply, and how long each waits. A
// receive is keyed by the program's cursor, so a second send returns the same
// input; readiness, progress and a delivery record the same observation again.
// A receive waits no longer than the owner would let it wait with the link up:
// the owner refuses a longer one, so a longer wait here would only end at the
// satellite's call timeout with an error instead of "no input yet".
/// Patience keeps this client operation’s decoding or state decision in one place.
fn patience(call: OwnerCapCall) -> Patience {
  // This match resolves call.cap before the surrounding protocol step continues.
  // This match resolves call.cap before the enclosing validation continues.
  case call.cap {
    "execution.receive" | "execution.receive_enveloped" ->
      WaitsFor(
        ms: args.int(call.args, "within_ms")
          |> result.unwrap(0)
          |> int.clamp(min: 0, max: owner_services.max_receive_wait_ms),
        exhausted: NoInputYet,
      )
    "execution.ready" | "execution.progress" | "execution.delivery" ->
      WaitsFor(ms: capability_wait_ms, exhausted: Unreachable)
    _ -> Immediate
  }
}

/// How long an owner-bound call waits for a cut link, in milliseconds; zero for
/// a call that is denied at the first `DOWN`. A view of the patience table for
/// tests.
///
/// ## Examples
///
/// ```gleam
/// // owner_link.link_cut_wait_ms(call) == 30_000
/// ```
/// Link cut wait ms preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// link_cut_wait_ms(...)
/// ```
@internal
pub fn link_cut_wait_ms(call: OwnerCapCall) -> Int {
  // This match resolves patience(call) before the surrounding protocol step continues.
  // This match resolves patience(call) before the enclosing validation continues.
  case patience(call) {
    Immediate -> 0
    WaitsFor(ms:, exhausted: _) -> ms
  }
}

// One owner-bound capability call, waiting out a cut link when the call allows
// it (see "Waiting out a link cut" above).
/// Capability keeps this client operation’s decoding or state decision in one place.
fn capability(link: Link, call: OwnerCapCall) -> Result(CapOutcome, CapDenial) {
  // This match resolves patience(call) before the surrounding protocol step continues.
  // This match resolves patience(call) before the enclosing validation continues.
  case patience(call) {
    Immediate ->
      ask(link, capability_wait_ms, protocol.Capability(call, _))
      |> result.lazy_unwrap(fn() { Error(denial()) })
    WaitsFor(ms:, exhausted:) -> patiently(link, call, ms, exhausted)
  }
}

// The outcome of one send to the port the link names now.
type Sent(reply) {
  Answered(reply: reply)
  Disconnected
  Gone
}

/// Patiently keeps this client operation’s decoding or state decision in one place.
fn patiently(
  link: Link,
  call: OwnerCapCall,
  within: Int,
  exhausted: Exhausted,
) -> Result(CapOutcome, CapDenial) {
  // Each attempt reads the link afresh, because a rebound attach may have
  // pointed it at a new port while the old one's node was unreachable.
  let polled =
    poll.until(within:, every: link_poll_ms, attempt: fn() {
      // This match resolves current(link) before the surrounding protocol step continues.
      // This match resolves current(link) before the enclosing validation continues.
      case current(link) {
        Error(_cell_gone) -> poll.Fail(Nil)
        Ok(port) ->
          // This match resolves send_once(port, protocol.Capability(call, _)) before the surrounding protocol step continues.
          case send_once(port, protocol.Capability(call, _)) {
            Answered(reply:) -> poll.Done(reply)
            Disconnected -> poll.Retry
            Gone -> poll.Fail(Nil)
          }
      }
    })

  // This match resolves polled, exhausted before the surrounding protocol step continues.
  // This match resolves polled, exhausted before the enclosing validation continues.
  case polled, exhausted {
    poll.Answered(value:), _ -> value
    poll.Expired, NoInputYet -> Ok(framing.CapOk(msgpack.NilValue))
    poll.Expired, Unreachable | poll.Failed(error: Nil), _ -> Error(denial())
  }
}

// One monitored send to `port`, telling a node that is not connected apart from
// a port that is gone. A reply that takes longer than the capability budget is
// treated as a port that is gone: the owner is connected and did not answer.
/// Send once keeps this client operation’s decoding or state decision in one place.
fn send_once(
  port: Subject(OwnerMessage),
  sending: fn(Subject(reply)) -> OwnerMessage,
) -> Sent(reply) {
  // This match resolves call.try_call_watching(port, waiting: capability_wait_ms, sending:) before the surrounding protocol step continues.
  // This match resolves call.try_call_watching(port, waiting: capability_wait_ms, sending:) before the enclosing validation continues.
  case call.try_call_watching(port, waiting: capability_wait_ms, sending:) {
    Ok(reply) -> Answered(reply)
    Error(call.CalleeDown(reason:)) ->
      // This match resolves call.is_disconnection(reason) before the surrounding protocol step continues.
      case call.is_disconnection(reason) {
        True -> Disconnected
        False -> Gone
      }
    Error(call.TimedOut) | Error(call.NoCallee) -> Gone
  }
}

// Asks the owner to decide a refusal, giving it the call's remaining time.
/// Decide keeps this client operation’s decoding or state decision in one place.
fn decide(
  link: Link,
  clock: Clock,
  refused: escalate.Refused,
) -> escalate.Decision {
  let #(now, _clock) = clock.read(clock)
  let remaining = int.max(0, refused.deadline_ms - now)

  // A decision arriving after the call's own deadline cannot be used, since the
  // re-clearance would be refused by the budget, so the wait ends with it.
  ask(link, remaining + escalate_slack_ms, protocol.Escalate(
    refused,
    remaining,
    _,
  ))
  |> result.lazy_unwrap(fn() { escalate.Settle })
}

// The tail observer for one run. The owner port is read once, as
// `OwnerServices.output` documents, and a tail is a cast that a dead port or a
// dropped connection loses without a word.
/// Tail to keeps this client operation’s decoding or state decision in one place.
fn tail_to(link: Link, run: effects.ToolRun) -> fn(tool.OutputTail) -> Nil {
  // This match resolves current(link) before the surrounding protocol step continues.
  // This match resolves current(link) before the enclosing validation continues.
  case current(link) {
    Ok(port) -> fn(tail) { process.send(port, protocol.Tail(run, tail)) }
    Error(call.CalleeGone) | Error(call.NoReply) -> fn(_tail) { Nil }
  }
}

/// Denial keeps this client operation’s decoding or state decision in one place.
fn denial() -> satellite.CapDenial {
  satellite.CapDenial(
    code: unavailable_code,
    message: "the session's owner could not be reached for this capability",
  )
}

// A fact operation's answer, or the fault an unreachable owner stands for.
/// Fact answer keeps this client operation’s decoding or state decision in one place.
fn fact_answer(
  asked: Result(Result(a, owner_services.FactFault), call.CallFault),
) -> Result(a, owner_services.FactFault) {
  result.lazy_unwrap(asked, fn() {
    Error(owner_services.Failed(detail: unavailable_text))
  })
}

// One monitored request to the current owner port.
/// Ask keeps this client operation’s decoding or state decision in one place.
fn ask(
  link: Link,
  waiting: Int,
  sending: fn(Subject(reply)) -> OwnerMessage,
) -> Result(reply, call.CallFault) {
  use port <- result.try(current(link))
  call.try_call(port, waiting:, sending:)
}

/// Current keeps this client operation’s decoding or state decision in one place.
fn current(link: Link) -> Result(Subject(OwnerMessage), call.CallFault) {
  call.try_call(link.cell, waiting: cell_wait_ms, sending: Current)
}

/// Hold keeps this client operation’s decoding or state decision in one place.
fn hold(
  port: Subject(OwnerMessage),
  message: Message,
) -> actor.Next(Subject(OwnerMessage), Message) {
  // This match resolves message before the surrounding protocol step continues.
  // This match resolves message before the enclosing validation continues.
  case message {
    Current(reply:) -> {
      process.send(reply, port)
      actor.continue(port)
    }
    Replace(port: next) -> actor.continue(next)
    Stop -> actor.stop()
  }
}
