//// The orchestrator's side of a remote tool call: the `run` and `recover`
//// functions of a `ToolSurface` whose tools execute on another machine
//// (protocol-change/078, "`ToolSurface.recover`").
////
//// The runtime already makes a call's intent durable before it runs, and it
//// calls `run` on an effect process it can kill. This module turns that call
//// into a `Run` message to the executor's host and waits for the answer. What
//// it adds over a local call is a story for every way the network can fail
//// between the send and the answer.
////
//// ## Attach first, with one token per session open
////
//// `attach` mints a fresh random token and sends it with the incarnation. The
//// host makes that token the scope's only valid one. A session open mints one
//// token, before its first call, and every strand and every runtime restart
//// inside that open shares the one surface and its token (see
//// `client/remote/workspace`). Attaching with a new token would rotate it and
//// make the host refuse another strand's live `Run`. The only later attach is
//// the repair below, which repeats the token.
////
//// The token fences an earlier open. An orchestrator that crashed, or an open
//// that was closed, may leave `Run` messages in flight, and Erlang orders
//// messages only per sender pair, so a later open cannot assume its own
//// messages arrive after the dead one's. The host compares the token by value
//// when it admits a call, so a dead open's late `Run` is refused whatever the
//// network did. Recovery follows attach, never the reverse.
////
//// An attach that is sent again, because the link dropped or the host was still
//// building the scope's workspace, uses a new reply subject for each send. A
//// reply to an earlier send that arrives later, such as the `Attached` of the
//// build the first send started, stays unread in the mailbox of the process
//// that sent the attach: the session open, or for a repair the effect process
//// of the call that needed it. There is at most one per send that went
//// unanswered, and either process ends soon after, so the surface does not
//// collect them.
////
//// ## A restarted executor is attached again, under the same token
////
//// The executor keeps a scope's row, incarnation and token on its state disk
//// and keeps its workspace plane in memory. When the executor restarts under an
//// open session the scope is still open and still this surface's, but the new
//// host holds no plane, and it refuses a `Run` or a `StartExecution` for a key it
//// has no row for with `NoPlane`. That refusal is given before anything is
//// admitted, so it proves nothing started. `with_plane` answers it by sending
//// the same attach again (`reattach`) and then the request once more. The attach
//// repeats the token this surface already holds, so it is the ledger's rebind,
//// not a rotation, and another strand's live `Run` is not refused by it. The
//// repair is tried once for each request. A request whose repair is refused
//// answers with that refusal, and one that meets `NoPlane` a second time answers
//// with it.
////
//// The new plane has a new broker, and `Config.attached` is told each
//// attach's answer so the session can point its broker subject at it
//// (`owner_port.retarget`). The repair does not bind the owner port again: the
//// port's link to the host is made of the host's address and this surface, and
//// neither changed, so the port's periodic reconciliation reaches the new host.
////
//// Concurrent calls after a restart each repair. The first attach starts the
//// build. A `Run` that arrives while it is under way is refused `PlaneBuilding`,
//// which `with_plane` treats like `NoPlane`, and its attach is answered
//// `PlaneBuilding` until the build lands (`send_attach` asks again). Each call
//// is then answered by the rebound scope, so one build serves them all.
////
//// ## Lost connections are repaired by sending again
////
//// A `Run` is idempotent by call key, so re-sending it is the reconciliation
//// step. The surface monitors the executor while it waits. If the connection
//// drops, the surface reconnects with a growing pause between attempts and
//// sends the same `Run` again:
////
//// | The host finds | And so replies |
//// | --- | --- |
//// | the call running | the sender joins its waiters; nothing starts twice |
//// | the call finished | the stored outcome |
//// | the call lost | that the outcome is unknown |
//// | no row | it admits the call, because the first send never arrived |
////
//// Messages lost with a dropped connection are never delivered later, so the
//// last arm cannot double-run a call. There is no timer here: the call's
//// deadline lives on the executor, and the surface keeps reconnecting until the
//// executor answers or the effect process is killed. An abort that happens
//// while the surface is waiting is the death of this process, and the host's
//// monitor turns that into a cancellation.
////
//// `recover` is the same repair for a call whose effect process is gone, after
//// a runtime restart: it asks the ledger what became of the call and re-sends
//// `Run` only when the answer is that the call is still running.
////
//// ## A missing row is not yet an answer
////
//// A dead runtime's effect process may have sent its `Run` just before it was
//// killed, and Erlang orders messages only per sender, so recovery's question
//// can overtake that `Run`. The attach token refuses the stale `Run` if the new
//// runtime attached first, but nothing orders that attach against the `Run`
//// at the host. So a call that must not run twice is recovered with
//// `QueryOrFence`: the host stores "did not start" for a key with no row in the
//// same transaction that found it missing. If the stale `Run` arrived first,
//// the row is `admitted` and recovery waits for it. If the fence arrived
//// first, the stale `Run` finds the key taken and never starts. A call that is
//// safe to run again needs no fence, because the planner replays it under the
//// same key and admission deduplicates the replay against any stale `Run`.

import broker/internal/ffi_crypto
import client/owner_services.{type ExecutionTerms}
import client/remote/address.{type Address}
import client/remote/owner_port.{type Port}
import client/remote/protocol.{
  type Attached, type ExecutionAnswer, type HostMessage, type Lookup,
  type Refusal, type RunAnswer,
}
import client/wiring.{type Authority}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/result
import machine/operation
import runtime/effects.{type Recovery, type ToolOutcome, type ToolRun}
import weft/poll

/// How an orchestrator reaches one session's scope on an executor.
pub type Config(census) {
  Config(
    /// The executor's host.
    address: Address(HostMessage(census)),
    /// The orchestrator session.
    session: String,
    /// The workspace, as the executor names it.
    workspace: String,
    /// The scope incarnation this open attaches under.
    incarnation: Int,
    /// The session's owner port, which the executor calls back and which
    /// reconciles acknowledgements.
    port: Port,
    /// Reads a call's stored authority from the orchestrator's own store.
    read_authority: fn(ToolRun) -> Result(Authority, String),
    /// Makes the connection to the executor again. It is called after a drop,
    /// before each re-send.
    reconnect: fn() -> Result(Nil, String),
    /// The tool names that run on the executor. A call to any other name is
    /// refused instead of being sent.
    remote_tools: List(String),
    /// How long `attach` keeps trying to reach the executor.
    attach_within_ms: Int,
    /// Mints an attach token: thirty-two bytes from a strong source in
    /// production (`strong_token`), a fixed value in a test.
    mint_token: fn() -> BitArray,
    /// Told what each successful attach answered, the repair's included, before
    /// the attach returns. A restarted executor answers with the census of the
    /// plane it built, so this is how the session learns the executor's new
    /// broker.
    attached: fn(Attached(census)) -> Nil,
  )
}

/// An attached surface: the configuration plus the token this runtime attached
/// with.
pub opaque type Surface(census) {
  Surface(config: Config(census), token: BitArray)
}

/// What a successful attach returns.
pub type Attachment(census) {
  Attachment(
    /// The surface to run and recover through.
    surface: Surface(census),
    /// The census and unacknowledged calls the host reported.
    attached: Attached(census),
  )
}

/// The functions a `ToolSurface` composes for its remote tools.
pub type Functions {
  Functions(
    /// `ToolSurface.run` for a remote tool.
    run: fn(ToolRun) -> ToolOutcome,
    /// `ToolSurface.recover` for a remote tool.
    recover: fn(ToolRun) -> Recovery,
  )
}

// How long an exchange may go on without an answer.
type Patience {
  Forever
  Within(ms: Int)
}

// What the host's side of one exchange did.
type Heard(reply) {
  Replied(reply: reply)
  HostDown
}

// Whether the next attempt can send at once or must repair the connection
// first. The first attempt assumes the connection is up.
type Link {
  Assumed
  Repair
}

// The pause between repair attempts doubles from this to a cap, so a long
// outage costs a few connection attempts and not a few thousand.
const first_pause_ms = 50

const longest_pause_ms = 2000

// How long a `Forever` wait runs one pass of the repair loop before starting
// the next. It is a unit of bookkeeping, not a deadline.
const pass_ms = 60_000

// How long a reconciliation listing may take.
const listing_ms = 10_000

/// Thirty-two bytes from the operating system's strong random source, for an
/// attach token.
///
/// ## Examples
///
/// ```gleam
/// // surface.Config(.., mint_token: surface.strong_token)
/// ```
pub fn strong_token() -> BitArray {
  ffi_crypto.strong_random_bytes(32)
}

/// Attaches this session open to its scope on the executor.
///
/// A fresh token replaces whatever the scope held, which fences every request a
/// previous open of this session may still have in flight. On success the
/// owner port is told which host it is reconciling against and which calls the
/// executor reported unacknowledged.
///
/// An executor that cannot be reached within `attach_within_ms` is
/// `Unreachable`; the caller decides whether to try again. One that is still
/// building the scope's workspace is asked again until the time is up, and
/// then answers `PlaneBuilding`.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(surface.Attachment(surface:, attached:)) = surface.attach(config)
/// ```
pub fn attach(config: Config(census)) -> Result(Attachment(census), Refusal) {
  let token = config.mint_token()
  use attached <- result.map(send_attach(config, token))
  let surface = Surface(config:, token:)
  owner_port.bind(config.port, host_link(surface), attached.unacked)
  Attachment(surface:, attached:)
}

/// Sends the attach for `token` and waits for the scope to be ready, sending it
/// again while the host is still building.
///
/// It is the one place an attach is sent: for the open's first attach and for
/// the repair of a scope whose plane the executor lost (`reattach`). A host that
/// is still building this scope's workspace answers `PlaneBuilding` and changes
/// nothing, which includes the attach whose reply is on its way to a send the
/// link has since dropped. The same attach is sent again within what is left of
/// `attach_within_ms`; the token is the same each time, so a build that lands
/// between two sends is simply rebound.
fn send_attach(
  config: Config(census),
  token: BitArray,
) -> Result(Attached(census), Refusal) {
  let owner = owner_port.inbox(config.port)
  let make = fn(reply) {
    protocol.Attach(
      version: protocol.version,
      session: config.session,
      workspace: config.workspace,
      incarnation: config.incarnation,
      token:,
      owner_port: owner,
      reply:,
    )
  }

  let clock = poll.monotonic()
  let deadline = clock.now() + config.attach_within_ms
  let sent =
    poll.fold_until(
      clock:,
      within: config.attach_within_ms,
      every: poll.Doubling(from: first_pause_ms, to: longest_pause_ms),
      from: Nil,
      attempt: fn(_nothing) {
        let left = int.max(0, deadline - clock.now())

        // This match resolves exchange(config, Within(left), make) before the surrounding protocol step continues.
        // This match resolves exchange(config, Within(left), make) before the enclosing validation continues.
        case exchange(config, Within(left), make) {
          Ok(Error(protocol.PlaneBuilding)) -> poll.Pending(Nil)
          Ok(answer) -> poll.Settled(answer)
          Error(Nil) -> poll.Broken(Nil)
        }
      },
    )

  // This match resolves sent before the surrounding protocol step continues.
  // This match resolves sent before the enclosing validation continues.
  case sent {
    poll.Answer(value: Ok(attached)) -> {
      config.attached(attached)
      Ok(attached)
    }
    poll.Answer(value: Error(refusal)) -> Error(refusal)

    // The exchange itself ran out of patience before any answer came.
    poll.Failure(error: Nil) ->
      Error(protocol.Unreachable(
        "no answer to the attach within "
        <> "the allowed time; the executor may be down or partitioned",
      ))

    // Every send in the time allowed met a build in progress.
    poll.RanOut(state: Nil) -> Error(protocol.PlaneBuilding)
  }
}

/// Asks the executor to build this scope's workspace plane again, under the
/// token the surface already holds.
///
/// An executor that restarted keeps the scope's row, its incarnation and the
/// token on its state disk, and loses every plane, which is memory. The scope is
/// therefore still open and still ours, and an attach with the same incarnation
/// and the same token is the ledger's rebind: it changes no row, rotates no
/// token, and so cannot make the executor refuse another strand's live `Run`.
/// The host builds the plane because it has none, and answers when the build
/// lands. An executor that did not restart already holds the plane and answers
/// at once, so the repair is idempotent.
fn reattach(surface: Surface(census)) -> Result(Nil, Refusal) {
  send_attach(surface.config, surface.token)
  |> result.replace(Nil)
}

/// The `run` and `recover` functions to compose into a `ToolSurface`.
///
/// ## Examples
///
/// ```gleam
/// // let surface.Functions(run:, recover:) = surface.functions(attached_surface)
/// ```
pub fn functions(surface: Surface(census)) -> Functions {
  Functions(run: fn(tool_run) { run(surface, tool_run) }, recover: fn(tool_run) {
    recover(surface, tool_run)
  })
}

/// Whether the named tool runs on the executor.
///
/// ## Examples
///
/// ```gleam
/// // surface.places(attached_surface, "bash")
/// ```
pub fn places(surface: Surface(census), tool: String) -> Bool {
  list.contains(surface.config.remote_tools, tool)
}

/// Runs one tool call on the executor and waits for its outcome.
///
/// The call is refused, without being sent, when its tool does not run on the
/// executor or its stored authority cannot be read. After that the wait ends
/// only with an answer from the executor or with the death of the calling
/// process; see the module doc for how lost connections are repaired.
///
/// ## Examples
///
/// ```gleam
/// // surface.run(attached_surface, tool_run)
/// ```
pub fn run(surface: Surface(census), run: ToolRun) -> ToolOutcome {
  let config = surface.config

  // This match resolves places(surface, run.call.name), config.read_authority(run) before the surrounding protocol step continues.
  // This match resolves places(surface, run.call.name), config.read_authority(run) before the enclosing validation continues.
  case places(surface, run.call.name), config.read_authority(run) {
    False, _ ->
      effects.ToolFailed(
        reason: "the tool `"
        <> run.call.name
        <> "` does not run on this session's executor",
      )
    True, Error(reason) -> effects.ToolFailed(reason:)
    True, Ok(authority) ->
      // This match resolves sent_run(surface, run, authority) before the surrounding protocol step continues.
      case sent_run(surface, run, authority) {
        Ok(protocol.RunFinished(outcome:)) -> outcome
        Ok(protocol.RunLost) ->
          effects.ToolFailed(reason: protocol.unknown_outcome_text)
        Ok(protocol.RunRefused(refusal:)) ->
          effects.ToolFailed(reason: protocol.describe(refusal))
        Error(Nil) ->
          effects.ToolFailed(reason: "the executor could not be reached")
      }
  }
}

/// Asks the executor what became of a call whose effect process is gone.
///
/// It assumes `attach` already ran for this session open. A call that is
/// safe to replay is looked up, and a missing row means the planner may run it
/// again under the same key. Any other call is looked up with a fence, which
/// is what makes a missing row mean the call never reached the executor and now
/// never can. A call that is still running is waited for by re-sending its
/// `Run`.
///
/// ## Examples
///
/// ```gleam
/// // surface.recover(attached_surface, tool_run)
/// ```
pub fn recover(surface: Surface(census), run: ToolRun) -> Recovery {
  let config = surface.config
  let key = protocol.key_of(config.session, run)

  // This match resolves run.replay before the enclosing validation continues.
  let asked = case run.replay {
    operation.ReplaySafe -> exchange(config, Forever, protocol.Query(key, _))
    operation.ReplayNever ->
      exchange(config, Forever, protocol.QueryOrFence(
        key,
        config.incarnation,
        _,
      ))
  }

  // This match resolves asked before the surrounding protocol step continues.
  // This match resolves asked before the enclosing validation continues.
  case asked {
    Ok(Ok(protocol.Missing)) | Ok(Ok(protocol.Fenced)) -> effects.NotStarted
    Ok(Ok(protocol.Terminal(outcome:))) -> effects.Recovered(outcome:)
    Ok(Ok(protocol.Unknown)) -> effects.OutcomeUnknown
    Ok(Ok(protocol.Admitted)) -> await_live(surface, run)

    // A tool call's key never holds an execution's value. A ledger that says
    // it does is answered as an outcome nobody can vouch for.
    Ok(Ok(protocol.Executed(..))) -> effects.OutcomeUnknown
    Ok(Error(_refusal)) | Error(Nil) -> effects.OutcomeUnknown
  }
}

/// Starts a background execution on the executor and waits for how it ends.
///
/// It is the work of the record's worker, which the execution service runs and
/// kills when the record closes. The wait has no deadline of its own: a
/// dropped connection is repaired and the same `StartExecution` sent again,
/// which the host admits by key, until an answer comes or the worker is killed.
/// The kill is what the host's monitor turns into a stop.
///
/// ## Examples
///
/// ```gleam
/// // surface.start_execution(attached_surface, key, terms, 60_000)
/// ```
pub fn start_execution(
  surface: Surface(census),
  key: protocol.Key,
  terms: ExecutionTerms,
  remaining_ms: Int,
) -> ExecutionAnswer {
  let config = surface.config
  let send = fn() {
    exchange(config, Forever, fn(reply) {
      protocol.StartExecution(
        key:,
        incarnation: config.incarnation,
        token: surface.token,
        terms:,
        remaining_ms:,
        reply:,
      )
    })
  }
  let sent =
    with_plane(
      surface,
      send,
      fn(answer) {
        case answer {
          protocol.ExecutionRefused(refusal:) -> plane_missing(refusal)
          _ -> False
        }
      },
      protocol.ExecutionRefused,
    )

  // This match resolves sent before the surrounding protocol step continues.
  // This match resolves sent before the enclosing validation continues.
  case sent {
    Ok(answer) -> answer
    Error(Nil) ->
      protocol.ExecutionRefused(protocol.Unreachable(
        "the executor could not be reached",
      ))
  }
}

/// Tells the executor an execution's record has closed. A cast: a stop the
/// network loses is sent again by the owner port's reconciler.
///
/// ## Examples
///
/// ```gleam
/// // surface.stop_execution(attached_surface, key)
/// ```
pub fn stop_execution(surface: Surface(census), key: protocol.Key) -> Nil {
  address.deliver(
    surface.config.address,
    protocol.StopExecution(key:, incarnation: surface.config.incarnation),
  )
}

/// Tells the executor that this orchestrator is stopping and will be back, so
/// that the calls it has running stay running, and answers how many there are.
/// The caller waits for the reply before it kills what waits on those calls,
/// because the executor must read this before it sees them die. It waits at
/// most `within` milliseconds: an executor that cannot be reached sees a lost
/// connection, which cancels nothing either.
///
/// ## Examples
///
/// ```gleam
/// // surface.detach(attached_surface, 1000)
/// ```
pub fn detach(surface: Surface(census), within: Int) -> Int {
  ask_within(surface, within, fn(reply) {
    protocol.Detach(
      session: surface.config.session,
      incarnation: surface.config.incarnation,
      token: token(surface),
      reply:,
    )
  })
  |> result.unwrap(0)
}

/// Asks what the executor's ledger holds for a key, giving up after `within`
/// milliseconds without an answer.
///
/// ## Examples
///
/// ```gleam
/// // surface.query(attached_surface, key, 5000)
/// ```
pub fn query(
  surface: Surface(census),
  key: protocol.Key,
  within: Int,
) -> Result(Lookup, String) {
  // This match resolves exchange(surface.config, Within(within), protocol.Query(key, _)) before the surrounding protocol step continues.
  // This match resolves exchange(surface.config, Within(within), protocol.Query(key, _)) before the enclosing validation continues.
  case exchange(surface.config, Within(within), protocol.Query(key, _)) {
    Ok(Ok(found)) -> Ok(found)
    Ok(Error(refusal)) -> Error(protocol.describe(refusal))
    Error(Nil) -> Error("the executor could not be reached")
  }
}

/// Tells the executor a call's result is durably staged, so its row may go. A
/// lost acknowledgement is found again by the owner port's reconciler.
///
/// ## Examples
///
/// ```gleam
/// // surface.ack(attached_surface, tool_run)
/// ```
pub fn ack(surface: Surface(census), run: ToolRun) -> Nil {
  let key = protocol.key_of(surface.config.session, run)
  address.deliver(surface.config.address, protocol.Ack(key))
}

/// Sends one request to the executor and waits for its reply, however long the
/// executor takes and however often the connection has to be repaired.
///
/// The caller builds the request around the reply subject it is given, and
/// reads the scope's fence from `incarnation` and `token`. A request is sent
/// again after a repair, so it must be one the host answers the same way twice:
/// a keyed call, a read, or a step the host treats as idempotent. The wait ends
/// only with the reply or with the death of the calling process, as a `Run`'s
/// does (`run`).
///
/// ## Examples
///
/// ```gleam
/// // surface.ask(attached_surface, fn(reply) {
/// //   protocol.EvolutionInventory(session:, incarnation:, handle:, reply:)
/// // })
/// ```
pub fn ask(
  surface: Surface(census),
  make: fn(Subject(reply)) -> HostMessage(census),
) -> reply {
  case exchange(surface.config, Forever, make) {
    Ok(reply) -> reply

    // `Forever` repeats its pass until the executor answers, so it has no
    // unanswered ending. The arm exists only to keep the match total.
    Error(Nil) -> ask(surface, make)
  }
}

/// Sends one request to the executor and waits for its reply, giving up when
/// repairs have failed for `ms` milliseconds.
///
/// The bound is on the repair loop, which is the only part of an exchange that
/// can go on without end: a connected executor that never answers is waited for
/// until the host's monitor reports it gone. `Error(Nil)` therefore means the
/// executor could not be reached in time, and says nothing about whether the
/// request took effect. The same rule about repeated sends applies as for `ask`.
///
/// ## Examples
///
/// ```gleam
/// // surface.ask_within(attached_surface, 60_000, fn(reply) {
/// //   protocol.EvolutionRetire(session:, incarnation:, token:, handle:, reply:)
/// // })
/// ```
pub fn ask_within(
  surface: Surface(census),
  ms: Int,
  make: fn(Subject(reply)) -> HostMessage(census),
) -> Result(reply, Nil) {
  exchange(surface.config, Within(ms), make)
}

/// The scope incarnation this surface attached under. An evolution message
/// carries it so the host can refuse one from a dead open.
///
/// ## Examples
///
/// ```gleam
/// // surface.incarnation(attached_surface)
/// ```
pub fn incarnation(surface: Surface(census)) -> Int {
  surface.config.incarnation
}

/// The attach token this surface minted. A message that changes the scope
/// carries it, and the host compares it by value with the scope's current one.
///
/// ## Examples
///
/// ```gleam
/// // surface.token(attached_surface)
/// ```
pub fn token(surface: Surface(census)) -> BitArray {
  surface.token
}

// The call the executor still reports running: join it and take its answer.
/// Await live keeps this client operation’s decoding or state decision in one place.
fn await_live(surface: Surface(census), run: ToolRun) -> Recovery {
  // This match resolves surface.config.read_authority(run) before the surrounding protocol step continues.
  // This match resolves surface.config.read_authority(run) before the enclosing validation continues.
  case surface.config.read_authority(run) {
    Error(_reason) -> effects.OutcomeUnknown
    Ok(authority) ->
      // This match resolves sent_run(surface, run, authority) before the surrounding protocol step continues.
      case sent_run(surface, run, authority) {
        Ok(protocol.RunFinished(outcome:)) -> effects.Recovered(outcome:)
        Ok(protocol.RunLost) | Ok(protocol.RunRefused(..)) | Error(Nil) ->
          effects.OutcomeUnknown
      }
  }
}

/// Sends one `Run` and waits for its answer, building the scope's plane again
/// once when the executor says it has none.
///
/// The refusal `NoPlane` is what a restarted executor answers for a key it has
/// no row for, and it is given before anything is admitted, so it proves the
/// call did not start. The `Run` is also keyed, so a send after the repair
/// joins a call that did start and reads one that finished. Either way the repair
/// cannot run the call twice. A repair that fails is the answer: the call was
/// refused, and the refusal says why the scope cannot be served.
fn sent_run(
  surface: Surface(census),
  run: ToolRun,
  authority: Authority,
) -> Result(RunAnswer, Nil) {
  let config = surface.config
  let key = protocol.key_of(config.session, run)
  let send = fn() {
    exchange(config, Forever, fn(reply) {
      protocol.Run(
        key:,
        incarnation: config.incarnation,
        token: surface.token,
        run:,
        authority:,
        reply:,
      )
    })
  }

  with_plane(
    surface,
    send,
    fn(answer) {
      case answer {
        protocol.RunRefused(refusal:) -> plane_missing(refusal)
        _ -> False
      }
    },
    protocol.RunRefused,
  )
}

/// Whether a refusal says the scope has no usable plane yet: it has none
/// (`NoPlane`) or another request is building it (`PlaneBuilding`). The host
/// gives either before it admits anything, so neither means a call started.
fn plane_missing(refusal: Refusal) -> Bool {
  case refusal {
    protocol.NoPlane(..) | protocol.PlaneBuilding -> True
    _ -> False
  }
}

/// Sends a keyed request and, when the executor answers that the scope has no
/// plane, builds the plane again with `reattach` and sends the request once
/// more.
///
/// This is the whole repair for an executor that restarted under an open
/// session: the scope row survived on its state disk and the plane did not. It
/// is attempted once. A second `NoPlane` is returned as the answer, because a
/// plane that vanished again between the repair and the send is a different
/// fault, and the next call attempts its own repair. The request must be one
/// the host answers the same way twice, as for `ask`. `lacks_plane` says
/// whether an answer is the missing-plane refusal, and `refuse` makes the answer
/// for a repair the executor refused.
fn with_plane(
  surface: Surface(census),
  send: fn() -> Result(answer, Nil),
  lacks_plane: fn(answer) -> Bool,
  refuse: fn(Refusal) -> answer,
) -> Result(answer, Nil) {
  use first <- result.try(send())

  // This match resolves lacks_plane(first) before the surrounding protocol step continues.
  case lacks_plane(first) {
    False -> Ok(first)
    True ->
      // This match resolves reattach(surface) before the surrounding protocol step continues.
      case reattach(surface) {
        Ok(Nil) -> send()
        Error(refusal) -> Ok(refuse(refusal))
      }
  }
}

// The reconciler's way to the same host: list what it holds, and acknowledge.
/// Host link keeps this client operation’s decoding or state decision in one place.
fn host_link(surface: Surface(census)) -> owner_port.HostLink {
  let config = surface.config
  let host = config.address
  let session = config.session
  owner_port.HostLink(
    list: fn() {
      case
        exchange(config, Within(listing_ms), protocol.ListUnacked(session, _))
      {
        Ok(Ok(unacked)) -> Ok(unacked)
        Ok(Error(refusal)) -> Error(protocol.describe(refusal))
        Error(Nil) -> Error("the executor could not be reached")
      }
    },
    ack: fn(key) { address.deliver(host, protocol.Ack(key)) },
    start: fn(key, terms, remaining_ms) {
      start_execution(surface, key, terms, remaining_ms)
    },
    stop: fn(key) { stop_execution(surface, key) },
    query: fn(key) { query(surface, key, listing_ms) },
  )
}

// --- one exchange, repaired --------------------------------------------------------

// Sends a request and returns its reply, repairing the connection and sending
// again whenever the host goes away first. `Error(Nil)` is only possible for a
// bounded patience that ran out.
/// Exchange keeps this client operation’s decoding or state decision in one place.
fn exchange(
  config: Config(census),
  patience: Patience,
  make: fn(Subject(reply)) -> HostMessage(census),
) -> Result(reply, Nil) {
  // This match resolves patience before the surrounding protocol step continues.
  // This match resolves patience before the enclosing validation continues.
  case patience {
    Within(ms:) -> attempts(config, ms, make)
    Forever -> forever(config, make)
  }
}

// A pass of the repair loop that ends unanswered is followed by another.
/// Forever keeps this client operation’s decoding or state decision in one place.
fn forever(
  config: Config(census),
  make: fn(Subject(reply)) -> HostMessage(census),
) -> Result(reply, Nil) {
  // This match resolves attempts(config, pass_ms, make) before the surrounding protocol step continues.
  // This match resolves attempts(config, pass_ms, make) before the enclosing validation continues.
  case attempts(config, pass_ms, make) {
    Ok(reply) -> Ok(reply)
    Error(Nil) -> forever(config, make)
  }
}

/// Attempts keeps this client operation’s decoding or state decision in one place.
fn attempts(
  config: Config(census),
  within: Int,
  make: fn(Subject(reply)) -> HostMessage(census),
) -> Result(reply, Nil) {
  let verdict =
    poll.fold_until(
      clock: poll.monotonic(),
      within:,
      every: poll.Doubling(from: first_pause_ms, to: longest_pause_ms),
      from: Assumed,
      attempt: fn(link) { attempt(config, link, make) },
    )

  // This match resolves verdict before the surrounding protocol step continues.
  // This match resolves verdict before the enclosing validation continues.
  case verdict {
    poll.Answer(value:) -> Ok(value)
    poll.Failure(error: Nil) | poll.RanOut(state: _) -> Error(Nil)
  }
}

// One send and one wait. The first attempt trusts the connection; every later
// one repairs it first, and an attempt whose repair fails waits and tries again.
/// Attempt keeps this client operation’s decoding or state decision in one place.
fn attempt(
  config: Config(census),
  link: Link,
  make: fn(Subject(reply)) -> HostMessage(census),
) -> poll.Pass(reply, Nil, Link) {
  // This match resolves link before the surrounding protocol step continues.
  // This match resolves link before the enclosing validation continues.
  case link {
    Assumed -> send_and_wait(config, make)
    Repair ->
      // This match resolves config.reconnect() before the surrounding protocol step continues.
      case config.reconnect() {
        Ok(Nil) -> send_and_wait(config, make)
        Error(_unreachable) -> poll.Pending(Repair)
      }
  }
}

// The reply subject is owned by the calling process, which is the process the
// host watches. Monitoring the host before sending means a host that is
// already gone answers with its `DOWN` instead of with silence. Whichever of
// the reply and the `DOWN` comes first ends the wait.
/// Send and wait keeps this client operation’s decoding or state decision in one place.
fn send_and_wait(
  config: Config(census),
  make: fn(Subject(reply)) -> HostMessage(census),
) -> poll.Pass(reply, Nil, Link) {
  let reply = process.new_subject()
  let watch = address.watch(config.address)
  address.deliver(config.address, make(reply))
  let heard =
    process.new_selector()
    |> process.select_map(reply, Replied)
    |> process.select_specific_monitor(watch, fn(_down) { HostDown })
    |> process.selector_receive_forever

  // Demonitoring flushes a `DOWN` that arrived beside the reply.
  process.demonitor_process(watch)

  // This match resolves heard before the surrounding protocol step continues.
  // This match resolves heard before the enclosing validation continues.
  case heard {
    Replied(reply:) -> poll.Settled(reply)
    HostDown -> poll.Pending(Repair)
  }
}
