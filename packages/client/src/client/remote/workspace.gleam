//// The workspace half of a registered session, as the orchestrator holds it
//// (protocol-change/078, "One workspace plane, two placements").
////
//// A session registered on an executor has no checkout on this machine. Its
//// conversation half is assembled here exactly as a local session's is, and
//// this module supplies the other half: a `WorkspacePlane` of the same shape
//// a local start returns, whose functions are answered by the executor. The
//// assembly reads that plane and does not know which placement it holds.
////
//// ## Flow
////
//// `attach` → `try_in_order` → `attach_to` → `build` assembles the
//// remote workspace plane after placement and scope ownership are settled.
//// Runtime recovery then flows through `recover_by_placement` and
//// `settled_by_kind`, while `pending` and `live_jobs` expose outstanding work.
////
//// ## What an open does
////
//// `attach` runs once per session open, in this order, and each step is
//// there because the next one needs it.
////
//// 1. The candidates are chosen from the scope record in the session's own
////    store (`client/remote/scope`). A record that names an executor makes it
////    the only candidate, ever. With no record, a session on one executor has
////    that executor, and a session in a pool has the pool's executors in the
////    order the configuration lists them.
//// 2. The candidate's peer is connected, so a dead executor fails before any
////    state is touched. The failure keeps the `executor_unavailable:` prefix an
////    operator already greps for.
//// 3. The record is written, naming the executor and the incarnation chosen
////    from it (`scope.attach_at`). It is written before the attach is sent, so
////    an attach whose reply is lost leaves the orchestrator knowing which
////    machine may hold the scope. The next open goes back to that machine, and
////    the ledger's rebind makes the retry converge.
//// 4. The owner port starts over the same `OwnerServices` a local session
////    builds, because the executor's workspace calls back through it.
//// 5. The surface attaches with a fresh token. Every strand and every runtime
////    restart inside this open shares that one surface and token. An attach
////    with a new token would rotate it and make the executor refuse another
////    strand's live `Run`, so nothing below this module attaches with another;
////    orphaned calls are settled through the executor's per-key fence. The one
////    repeat is the surface's own, under the same token, when a restarted
////    executor has lost the scope's plane (`client/remote/surface`).
//// 6. The census the attach returned is compared with what the operator
////    declared for the executor. A contradiction closes the scope, which frees
////    its slot, and fails the open naming both values.
//// 7. The plane is built from the census, and the placement is told which
////    executor holds the session so the catalogue can show it. This happens
////    after every successful attach, because an earlier open whose reply was
////    lost may have named the executor in the record without the catalogue
////    hearing of it.
////
//// ## When another executor is tried
////
//// Only the first open of a session ever has more than one candidate, and it
//// goes to the next candidate in two cases, both of which prove no scope exists
//// anywhere: the connection to a candidate failed before the attach was sent,
//// or the executor answered that it already holds its limit of scopes. The
//// ledger refuses for capacity inside the attach transaction and before any
//// plane is built, so the checkout was never touched. The record is removed
//// again after such a refusal, so the next open starts from the same candidates.
////
//// Everything else fails the open and leaves the record naming its executor:
//// an attach that got no answer may have created the scope, a refusal for
//// another reason came from a machine that has or had the session, and a scope
//// that was created but whose plane failed to build is the session's. A
//// capacity refusal on a later open is the same failure, not a reason to move,
//// because the session's checkout exists only on the executor the record names.
////
//// ## Two clocks
////
//// The orchestrator and the executor do not agree on the time. The runner of
//// an imported hook, the goal check and the Git observations put an absolute
//// deadline into the `CallSpec` they send to the executor's broker, and the
//// broker compares it with its own clock. `Hands.clock` is this machine's
//// clock shifted by the difference the attach measured, so those callers read
//// the executor's timebase and a deadline means the same instant at both ends.
//// The skew is measured once and includes one half of the attach's round
//// trip; deadlines are seconds long, so that error does not matter.
////
//// ## Close
////
//// `Hands.plane.close` asks the executor to close the scope, records the
//// outcome the executor reports, and ends the owner port. A close the
//// executor does not answer leaves the record as it was: the scope is then
//// still open on the executor and the next open rebinds it, which is correct,
//// and failing the session's cleanup over an unreachable machine would only
//// keep the reservation held.

import broker/broker
import broker/policy
import client/clear_call
import client/distribution
import client/evolution/machine/remote as remote_machine
import client/executors
import client/git_identity
import client/jobs
import client/jobstate
import client/moved_calls
import client/owner_services.{type OwnerServices}
import client/pools
import client/remote/address.{type Address}
import client/remote/owner_port
import client/remote/protocol.{type HostMessage, type Key}
import client/remote/remote_census.{type RemoteCensus}
import client/remote/scope.{type Scope}
import client/remote/state_link
import client/remote/surface
import client/remote/untrusted_link
import client/session_states.{type SessionStates, SessionStates}
import client/state_object.{type State}
import client/tool_placement
import client/wiring
import client/workspace_plane.{type WorkspacePlane}
import core/clock.{type Clock}
import core/ids
import core/json.{type JsonValue}
import core/register
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import machine/operation
import runtime/effects.{type Recovery, type ToolRun}
import session/session.{type Session}
import storage/storage
import telemetry/field
import telemetry/log.{type Logger}
import tools/directory_access
import tools/tool
import weft/poll

/// How an orchestrator reaches one executor.
pub type Reach {
  Reach(
    /// The executor's host.
    address: Address(HostMessage(RemoteCensus)),
    /// Makes the connection to the executor, or says why it cannot. It is
    /// called before the attach and again whenever the surface repairs a
    /// dropped connection.
    connect: fn() -> Result(Nil, String),
    /// How long the attach keeps trying.
    attach_within_ms: Int,
  )
}

/// One executor an open may attach to: its configured row, which carries what
/// the operator declared about the machine, and how to reach it.
pub type Candidate {
  Candidate(
    /// The `[executors.<name>]` row.
    executor: executors.Executor,
    /// How to reach it.
    reach: Reach,
  )
}

/// Where a session's workspace may be placed, as an open asks about it.
///
/// Three questions, each a function so that the configuration, the membership
/// and the catalogue stay on the daemon's side of this module.
pub type Placement {
  Placement(
    /// The candidates for a session that has no scope record yet, in the order
    /// they are tried, or why there are none. It is asked only when the record
    /// is absent, so a session that already has an executor never consults a
    /// pool that has since changed.
    first: fn() -> Result(List(Candidate), String),
    /// The candidate for a configured executor by name, for a scope record that
    /// names one. The executor need not still be in the pool.
    named: fn(String) -> Result(Candidate, String),
    /// Told the name of the executor that holds the session after each attach
    /// that succeeded. The daemon writes it into the catalogue, which keeps the
    /// first one it is given.
    chosen: fn(String) -> Nil,
  )
}

/// Which of a session's workspaces an open attaches. A session has one of its
/// own, and may also work on a second machine its owner attached to it
/// (protocol-change/150).
pub type Role {
  /// The session's own workspace.
  Primary

  /// A workspace on the named executor, used beside the session's own. It
  /// keeps its own scope record, so attaching it never touches the record of
  /// the session's own workspace, and it gets none of the session's stored
  /// grants: an approval names paths and hosts of the machine it was asked on.
  Alongside(executor: String)
}

/// What an open needs to assemble the workspace half.
pub type Registered {
  Registered(
    /// Where the workspace may be placed.
    placement: Placement,
    /// Which of the session's workspaces this is.
    role: Role,
    /// The orchestrator's session id, which keys the executor's ledger.
    session: String,
    /// The workspace's registered name. It is carried to the executor and
    /// never opened here.
    workspace: String,
    /// The session's store, for the scope record, the stored authority and the
    /// settled calls.
    opened: Session,
    /// The session's owner services, which the owner port answers with.
    owner: OwnerServices,
    /// This machine's clock.
    clock: Clock,
    /// How often the owner port asks the executor which results it still
    /// holds.
    reconcile_every_ms: Int,
    /// The session's background-execution service, which the owner port
    /// serves to the executor's `code_mode` tool.
    executions: owner_port.Executions,
    /// The MCP servers the executor's code mode reaches: façades of the
    /// servers this orchestrator runs, and the names it expects the executor
    /// to run.
    mcp: protocol.McpPlan,
    /// The author the orchestrator resolved for the session's commits, which the
    /// owner port answers when the executor asks for it while building the
    /// scope's plane (protocol-change/107), or `None` when there is none.
    git_identity: Option(git_identity.Identity),
    /// How much less than the executor's own policy this session is allowed. A
    /// project's worker whose Mandate gives it no network carries that here,
    /// because the executor builds the policy its tools run under.
    confinement: protocol.Confinement,
    /// Where the open reports that the executor offers no evolution.
    logger: Logger,
  )
}

/// The workspace half of a session, attached.
pub type Hands {
  Hands(
    /// What the assembly reads of the workspace, with the same shape as a
    /// local plane.
    plane: WorkspacePlane,
    /// The workspace's tools in the executor's registration order.
    tools: List(tool.Described),
    /// This machine's clock shifted onto the executor's timebase. Pass it to
    /// every non-tool caller that builds an absolute deadline.
    clock: Clock,
    /// The incarnation this open attached at.
    incarnation: Int,
    /// `ToolSurface.recover` for the session. A workspace tool asks the
    /// executor; an owner tool is judged by its replay policy alone, as it is
    /// in a session with no recovery.
    recover: fn(ToolRun) -> Recovery,
    /// Unlinks the owner port from the process that started it. Custody calls
    /// this once it holds the cleanup, so the port outlives the builder.
    transfer: fn() -> Nil,
    /// Tells the executor that a background execution's record has closed: the
    /// launching operation and the execution's step. This is the session's
    /// execution service's abort for a workspace on an executor.
    stop_execution: fn(ids.OpId, String) -> Nil,
    /// Reads what the executor's ledger holds for a background execution, by
    /// its launching operation and step, waiting at most five seconds.
    /// Recovery reads it before it marks a live record lost.
    execution_lookup: fn(ids.OpId, String) -> Result(protocol.Lookup, String),
    /// How the MCP servers the session expected the executor to run fared.
    mcp: List(remote_census.McpStatus),
    /// What the executor's census says about evolution: the way to its
    /// evolution plane when it compiles candidates, and the reason it will not
    /// when it does not.
    evolution: EvolutionAccess,
    /// Puts a state the executor's store already holds into the scope's tree
    /// and answers the tip it checked out (protocol-change/107). Only a session
    /// move that has attached a scope for this alone asks it, before any turn.
    apply_state: fn(State) -> Result(String, ApplyFailure),
    /// How the session puts a state into its workspace and takes the commits
    /// out of it (protocol-change/107, slice 4b), over the surface this open
    /// attached.
    states: SessionStates,
  )
}

/// Why a state is not in the scope's tree.
pub type ApplyFailure {
  /// The executor answered and refused. The refusal is about the state or the
  /// tree, so asking again is refused again; a refusal that names the fence
  /// (`StaleToken`, `StaleIncarnation`) means the scope is no longer this
  /// open's.
  ApplyRefused(refusal: protocol.Refusal)

  /// The executor could not be reached in time, and the request may or may not
  /// have taken effect. The request is safe to send again: an apply that already
  /// happened answers the tip.
  ApplyUnanswered
}

/// Whether a session on this executor can use governed evolution.
pub type EvolutionAccess {
  /// The executor compiles candidates, and the session's evolution machine is
  /// built over this link.
  Reachable(link: remote_machine.Link)

  /// The executor cannot compile candidates. `reason` names the executor and
  /// says why, in words an operator or a model can read.
  Withheld(reason: String)
}

// How long a close waits for the executor, which retires the scope's helpers
// before it answers.
const close_within_ms = 60_000

// Why one candidate did not hold the session.
type Attempt {
  // The candidate provably created no scope, and the open may try the next one.
  // `reason` says why, with no executor prefix.
  Declined(executor: String, reason: String)

  // The open fails with this reason, already worded for the operator.
  Failed(reason: String)

  // The executor answered, and what it said will not change by asking again: the
  // scope is bound to another workspace, or the executor serves none by that
  // name. `reason` is worded for the operator.
  Refused(reason: String)
}

/// Why an attach did not give the session hands.
pub type AttachFailure {
  /// The executor's answer is final, so a caller that can give up should.
  AttachRefused(reason: String)

  /// The link, the fence, a plane still being built or any other condition
  /// that can pass.
  AttachUnfinished(reason: String)
}

/// Chooses an executor, attaches the session's scope to it and builds the
/// workspace half from the census.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(hands) = workspace.attach(registered)
/// ```
pub fn attach(registered: Registered) -> Result(Hands, String) {
  attach_classified(registered)
  |> result.map_error(fn(failure) { failure.reason })
}

/// `attach`, with a refusal that will not change told from a failure that may.
/// A move abandons on the first and stalls on the second.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(hands) = workspace.attach_classified(registered)
/// ```
pub fn attach_classified(
  registered: Registered,
) -> Result(Hands, AttachFailure) {
  use stored <- result.try(
    read_record(registered) |> result.map_error(AttachUnfinished),
  )

  // This match resolves scope.executor_of(stored) before the enclosing validation continues.
  use candidates <- result.try(
    case scope.executor_of(stored) {
      Some(name) ->
        registered.placement.named(name) |> result.map(fn(found) { [found] })
      None -> registered.placement.first()
    }
    |> result.map_error(AttachUnfinished),
  )

  try_in_order(registered, stored, candidates, [])
}

// Tries each candidate in the order given. Only a first open can have a
// candidate left over, because a record that names an executor is the only
// candidate there is.
/// Try in order keeps this client operation’s decoding or state decision in one place.
fn try_in_order(
  registered: Registered,
  stored: Option(Scope),
  candidates: List(Candidate),
  declined: List(Attempt),
) -> Result(Hands, AttachFailure) {
  // This match resolves candidates before the surrounding protocol step continues.
  // This match resolves candidates before the enclosing validation continues.
  case candidates {
    [] -> Error(AttachUnfinished(none_accepted(list.reverse(declined))))
    [candidate, ..rest] ->
      // This match resolves attach_to(registered, stored, candidate, MayHeal) before the surrounding protocol step continues.
      case attach_to(registered, stored, candidate, MayHeal) {
        Ok(hands) -> Ok(hands)
        Error(Failed(reason)) -> Error(AttachUnfinished(reason))
        Error(Refused(reason)) -> Error(AttachRefused(reason))
        Error(Declined(..) as attempt) ->
          try_in_order(registered, stored, rest, [attempt, ..declined])
      }
  }
}

// The reason an open ends when every candidate declined. One candidate keeps
// its own reason, which is the message a session on a named executor has always
// had.
/// None accepted keeps this client operation’s decoding or state decision in one place.
fn none_accepted(declined: List(Attempt)) -> String {
  // This match resolves declined before the surrounding protocol step continues.
  // This match resolves declined before the enclosing validation continues.
  case declined {
    [Declined(reason:, ..)] -> unavailable(reason)
    [] -> unavailable("no executor is available for this session")
    many ->
      unavailable(
        "no executor accepted the session: "
        <> string.join(
          list.map(many, fn(attempt) {
            // This match resolves attempt before the surrounding protocol step continues.
            case attempt {
              Declined(executor:, reason:) -> executor <> ": " <> reason
              Failed(reason:) | Refused(reason:) -> reason
            }
          }),
          "; ",
        ),
      )
  }
}

// Whether an attach may ask the executor how an unrecorded close ended and try
// once more. The second attempt of an open is `Healed`, so one open never loops.
type Healing {
  MayHeal
  Healed
}

/// Attach to keeps this client operation’s decoding or state decision in one place.
fn attach_to(
  registered: Registered,
  stored: Option(Scope),
  candidate: Candidate,
  healing: Healing,
) -> Result(Hands, Attempt) {
  let reach = candidate.reach
  let name = candidate.executor.name
  let first_open = option.is_none(stored)

  // This match resolves stored before the enclosing validation continues.
  let close_unrecorded = case stored {
    Some(scope.Scope(closed: None, ..)) -> True
    Some(scope.Scope(closed: Some(_), ..)) | None -> False
  }

  // A connection that fails has not sent the attach, so this candidate holds
  // nothing for the session. If it was the only candidate, as it is whenever
  // the record names an executor, the open ends with this reason.
  use Nil <- result.try(
    reach.connect()
    |> result.map_error(fn(reason) { Declined(name, reason) }),
  )

  // The record names the executor before the attach can reach it. If the reply
  // to the attach is lost, the next open finds this record and goes back to the
  // same machine.
  let incarnation = scope.attach_at(stored)
  use Nil <- result.try(
    write_record(registered, scope.Scope(incarnation, None, Some(name)))
    |> result.map_error(fn(reason) { Failed(unavailable(reason)) }),
  )
  use port <- result.try(
    owner_port.start(owner_port.Config(
      services: registered.owner,
      clock: registered.clock,
      settled: settled_by_kind(registered.opened, registered.executions),
      reconcile_every_ms: registered.reconcile_every_ms,
      executions: registered.executions,
      mcp: registered.mcp,
      git_identity: registered.git_identity,
      confinement: registered.confinement,
    ))
    |> result.map_error(fn(reason) { Failed(unavailable(reason)) }),
  )
  let attached =
    surface.attach(surface.Config(
      address: reach.address,
      session: registered.session,
      workspace: registered.workspace,
      incarnation:,
      port:,
      read_authority: authority_reader(registered),
      reconnect: reach.connect,
      remote_tools: tool_placement.runnable_workspace_names(),
      attach_within_ms: reach.attach_within_ms,
      mint_token: surface.strong_token,
      // The executor's broker is new after a restart, and the port forwards to
      // whichever one the latest attach named.
      attached: fn(answer) { owner_port.retarget(port, answer.census.broker) },
    ))
  let received = clock.read(registered.clock).0

  // This match resolves attached before the surrounding protocol step continues.
  // This match resolves attached before the enclosing validation continues.
  case attached {
    // The executor refused for capacity inside the attach transaction, before it
    // built a plane, so on a first open it holds nothing for this session and
    // the record that named it is withdrawn.
    Error(protocol.CapacityExhausted(..) as refusal) if first_open -> {
      owner_port.stop(port)

      // This match resolves clear_record(registered) before the surrounding protocol step continues.
      case clear_record(registered) {
        Ok(Nil) -> Error(Declined(name, protocol.describe(refusal)))
        Error(reason) -> Error(Failed(unavailable(reason)))
      }
    }

    // The executor says the scope is at the incarnation this open just
    // attached under, and the record never saw that incarnation's close. Only a
    // scope closed cleanly answers that way: an open scope at this incarnation
    // rebinds, a closing one answers `ScopeClosing`, and one closed with unknown
    // cleanup answers `UncleanClose`. So the close finished after the record
    // was last written, because the orchestrator died or its reply was lost, or
    // an operator released the scope. The record is brought up to date from the
    // executor, which answers a closed scope with its stored outcome, and the
    // open tries once more at the incarnation that outcome allows.
    Error(protocol.StaleIncarnation(stored: held))
      if healing == MayHeal && close_unrecorded && held == incarnation
    -> {
      owner_port.stop(port)
      learn_unrecorded_close(registered, candidate, held)
    }
    Error(refusal) -> {
      owner_port.stop(port)
      Error(refused_attempt(registered, candidate, incarnation, stored, refusal))
    }
    Ok(surface.Attachment(surface: joined, attached: reply)) ->
      case
        executors.contradiction(
          candidate.executor,
          remote_census.observed(reply.census),
        )
        |> result.try(fn(_nothing) {
          within_confinement(registered.confinement, reply.census)
        })
      {
        Error(contradiction) -> {
          // The scope exists and is idle. Closing it returns its slot to the
          // executor at once and records a clean close, so fixing the
          // declaration and opening again reattaches at the next incarnation.
          close_scope(registered, candidate, incarnation)
          owner_port.stop(port)
          Error(Failed(unavailable(contradiction)))
        }
        Ok(Nil) -> {
          // Told after every attach that succeeded, not only the first open's.
          // An earlier open whose reply was lost left the record naming this
          // executor without the catalogue ever hearing of it, and the
          // catalogue keeps only the first executor it is given.
          registered.placement.chosen(name)
          Ok(build(
            registered,
            candidate,
            port,
            incarnation,
            joined,
            reply,
            received,
          ))
        }
      }
  }
}

/// Refuses a plane whose policy is wider than the session's confinement.
///
/// The executor is told the limit while it builds the plane, and this reads the
/// policy it then reported. An executor that kept a plane from an earlier build,
/// or built this one without the limit, would otherwise run a stranger's worker
/// with a network and nothing here would say so. It checks a report, so it
/// catches a mistake and not an executor that lies.
///
/// ## Examples
///
/// ```gleam
/// // workspace.within_confinement(protocol.MachinePolicy, census) == Ok(Nil)
/// ```
@internal
pub fn within_confinement(
  confinement: protocol.Confinement,
  census: remote_census.RemoteCensus,
) -> Result(Nil, String) {
  let found = census.census.base_policy

  // A limited session has no network, and the narrowest one does not read the
  // whole machine either.
  case confinement, found.network {
    protocol.MachinePolicy, _ -> Ok(Nil)
    protocol.NoNetwork, policy.NetworkOff -> Ok(Nil)
    protocol.WorkspaceOnly, policy.NetworkOff ->
      case list.contains(found.readable_roots, "/") {
        True ->
          Error(
            "this session may read its workspace only, and the executor gave "
            <> "it the whole machine",
          )
        False -> Ok(Nil)
      }
    protocol.NoNetwork, policy.NetworkLoopback
    | protocol.NoNetwork, policy.NetworkProxy(..)
    | protocol.NoNetwork, policy.NetworkFull
    | protocol.WorkspaceOnly, policy.NetworkLoopback
    | protocol.WorkspaceOnly, policy.NetworkProxy(..)
    | protocol.WorkspaceOnly, policy.NetworkFull
    -> Error("this session must have no network, and the executor gave it one")
  }
}

// What an attach the executor refused means for the open. A scope bound to
// another workspace and a workspace the executor does not serve are answers that
// asking again does not change. The second leaves a scope that the attach opened
// and the plane could not be built for; the executor closes it, and it is closed
// here too and the close recorded, so that the next attach claims the next
// incarnation. That holds only when this attach opened the scope: a first open,
// or a reopen after a close the record shows. A record with no close means the
// scope may be a session's own, which an attach rebinds, and it is left alone.
// Every other refusal is worded as before and may pass.
/// Decides whether an executor's refusal of an attach is final, and tidies.
fn refused_attempt(
  registered: Registered,
  candidate: Candidate,
  incarnation: Int,
  stored: Option(Scope),
  refusal: protocol.Refusal,
) -> Attempt {
  // The two final answers are named; every other refusal may pass.
  case refusal {
    protocol.WorkspaceMismatch(stored: bound) -> Refused(mismatch_words(bound))
    protocol.NoPlane(reason:) ->
      case protocol.is_unserved_workspace(reason) {
        True -> {
          close_if_opened(registered, candidate, incarnation, stored)
          Refused(unavailable(protocol.describe(refusal)))
        }
        False -> Failed(refused(refusal, incarnation, registered.session))
      }
    other -> Failed(refused(other, incarnation, registered.session))
  }
}

/// Closes the scope the failed attach opened, and leaves one it rebound.
fn close_if_opened(
  registered: Registered,
  candidate: Candidate,
  incarnation: Int,
  stored: Option(Scope),
) -> Nil {
  // Only a scope this attach created or reopened is closed from here.
  case opened_by_attach(stored) {
    True -> close_scope(registered, candidate, incarnation)
    False -> Nil
  }
}

// Whether an attach made under this record opens the scope: there is no record,
// or the record's last close was written, so the executor's scope was closed.
/// Whether the attach under this record creates or reopens the scope.
fn opened_by_attach(stored: Option(Scope)) -> Bool {
  case stored {
    None -> True
    Some(scope.Scope(closed: Some(_), ..)) -> True
    Some(scope.Scope(closed: None, ..)) -> False
  }
}

// The words for a scope bound to another workspace than the one named. The
// executor takes another workspace only for a scope that is closed cleanly and
// holds no tree, so this is shown for a scope that is open, that is closing, that
// was closed without proof that its children are gone, or that holds a tree. A
// closed scope with no tree never gets here: the executor rebinds it, and the
// source learns an unrecorded close from the executor first. The way out for an
// open scope is to name the bound workspace again, so that the move ends and
// closes the scope, and then to correct the name, which needs no second round.
/// The operator's words for a refusal of a scope bound to another workspace.
fn mismatch_words(bound: String) -> String {
  unavailable(
    "the executor's scope for this session is bound to the workspace `"
    <> bound
    <> "`, which an earlier move named. A scope keeps its workspace while it is open, "
    <> "is closing, was closed without proof that its children are gone, or holds a tree there. "
    <> "If it is open, set checkout_workspace back to `"
    <> bound
    <> "`, move again so that the move ends and closes the scope, then correct the name and move. "
    <> "A scope that still holds a tree after that close keeps its workspace for as long as the tree exists",
  )
}

// Asks the executor how the scope's close at `held` ended, records the answer,
// and attaches again from the updated record. The answer for a scope that is
// closed is its stored outcome, so a clean close reopens at the next
// incarnation and an unproven one is refused as an unclean close, which still
// needs an operator's release.
/// Learn unrecorded close keeps this client operation’s decoding or state decision in one place.
fn learn_unrecorded_close(
  registered: Registered,
  candidate: Candidate,
  held: Int,
) -> Result(Hands, Attempt) {
  let asked =
    request_close(
      registered.session,
      registered.workspace,
      candidate.reach,
      held,
      2,
    )

  // This match resolves asked before the surrounding protocol step continues.
  // This match resolves asked before the enclosing validation continues.
  case asked {
    Ok(outcome) -> record_learned_close(registered, candidate, held, outcome)

    // The executor judges a close by the workspace it names before it looks at
    // the scope. The attach that brought us here was told the scope is at this
    // incarnation, which for a workspace the scope is not bound to happens only
    // when the scope is closed cleanly and holds no tree (`workspace_for_attach`
    // would otherwise have refused the attach for its workspace). Such a scope
    // is one the host closed as empty, as it does for an attach for an unserved
    // name that a rebound attach cannot close from here. The same question under
    // the workspace the executor names is answered with the stored outcome, and
    // that lets the attach rebind to the corrected name. A close is not a read:
    // asked of an open scope it would close it. It is safe here because the
    // incarnation never goes down, so a scope seen closed at `held` can be open
    // again only at `held + 1`, and the executor then refuses the question as a
    // stale incarnation, so the source records nothing.
    Error(CloseRefused(refusal: protocol.WorkspaceMismatch(stored: bound))) ->
      case request_close(registered.session, bound, candidate.reach, held, 2) {
        Ok(outcome) ->
          record_learned_close(registered, candidate, held, outcome)
        Error(CloseRefused(protocol.WorkspaceMismatch(..))) ->
          Error(Refused(mismatch_words(bound)))
        Error(CloseRefused(..)) | Error(CloseUnanswered) ->
          Error(Failed(stale_words(held, registered)))
      }
    Error(CloseRefused(..)) | Error(CloseUnanswered) ->
      Error(Failed(stale_words(held, registered)))
  }
}

// Records the close the executor reported for the incarnation the record left
// open, and attaches again from the updated record.
/// Writes the learned close into the scope record and attaches once more.
fn record_learned_close(
  registered: Registered,
  candidate: Candidate,
  held: Int,
  outcome: protocol.CloseOutcome,
) -> Result(Hands, Attempt) {
  let updated = scope.Scope(held, Some(outcome), Some(candidate.executor.name))

  // This match resolves write_record(registered, updated) before the surrounding protocol step continues.
  case write_record(registered, updated) {
    Ok(Nil) -> attach_to(registered, Some(updated), candidate, Healed)
    Error(reason) -> Error(Failed(unavailable(reason)))
  }
}

/// The words for a stale incarnation whose close could not be learned.
fn stale_words(held: Int, registered: Registered) -> String {
  refused(protocol.StaleIncarnation(stored: held), held, registered.session)
}

/// Build keeps this client operation’s decoding or state decision in one place.
fn build(
  registered: Registered,
  candidate: Candidate,
  port: owner_port.Port,
  incarnation: Int,
  joined: surface.Surface(RemoteCensus),
  reply: protocol.Attached(RemoteCensus),
  received_at_ms: Int,
) -> Hands {
  let functions = surface.functions(joined)
  let session = registered.session
  let remote = reply.census

  // The reading comes from this reply and not from the census, because a
  // rebound attach is answered from a plane built before this open began.
  let executor_clock =
    rebased(
      registered.clock,
      executor_now_ms: reply.executor_now_ms,
      local_now_ms: received_at_ms,
    )
  let opened = registered.opened

  let placed_broker = broker.over(owner_port.broker(port), executor_clock)

  // On a trusted executor the relay broker is the plane's, and it answers the
  // call-clearing seam too. On an untrusted one it is the link's refusing
  // broker, so the seam goes through the link's tunnel instead, and imported
  // hooks stay refused (protocol-change/117).
  let #(clear, hooks) = case candidate.executor.trust {
    executors.Untrusted(..) -> #(
      untrusted_link.tunnel(candidate.executor.name, session),
      workspace_plane.HooksRefused,
    )
    executors.Trusted -> #(
      clear_call.over_broker(placed_broker),
      workspace_plane.HooksRun,
    )
  }

  // Every call the plane makes goes to the executor; nothing runs here.
  Hands(
    plane: workspace_plane.WorkspacePlane(
      // `run_placed` read this call's authority to route it, and the surface
      // reads it again to send it; the surface owns the send, so the copy
      // handed in here is not used.
      run: fn(run, _authority) { functions.run(run) },
      broker: placed_broker,
      clear_call: clear,
      hooks:,
      census: remote.census,
      prompt_facts: fn() { Ok(remote.prompt) },
      resolve_directory: fn(_requested, _mode) {
        Error(
          "operator directory additions are not supported for a workspace "
          <> "on an executor yet",
        )
      },
      live_jobs: fn(strand) { live_jobs(opened, strand, executor_clock) },
      // The surface is a stub that reconnects by itself, so a partition is
      // not a fault of the session and nothing here is a fatal root.
      fatal: [],
      close: fn() {
        close_scope(registered, candidate, incarnation)
        owner_port.stop(port)
      },
      leave: fn() { leave(registered, candidate, joined) },
    ),
    tools: remote.tools,
    clock: executor_clock,
    incarnation:,
    recover: recover_by_placement(functions, opened),
    transfer: fn() {
      // This match resolves process.subject_owner(owner_port.inbox(port)) before the surrounding protocol step continues.
      // This match resolves process.subject_owner(owner_port.inbox(port)) before the enclosing validation continues.
      case process.subject_owner(owner_port.inbox(port)) {
        Ok(pid) -> process.unlink(pid)
        Error(Nil) -> Nil
      }
    },
    stop_execution: fn(operation, step) {
      surface.stop_execution(joined, execution_key(session, operation, step))
    },
    execution_lookup: fn(operation, step) {
      surface.query(
        joined,
        execution_key(session, operation, step),
        execution_lookup_ms,
      )
    },
    mcp: remote.mcp,
    evolution: evolution_link(registered, candidate, joined, remote.evolution),
    apply_state: fn(state) { apply_in(joined, session, state) },
    states: states_over(
      registered.session,
      candidate.executor.name,
      candidate.reach.address,
      joined,
      remote,
    ),
  )
}

// How long an apply is waited for while the connection is being repaired. The
// apply itself has no bound of its own on the executor: it runs to its end, so a
// wait that ends here is a request that may still be finishing.
const apply_within_ms = 900_000

/// Asks the executor to check a held state out in the scope's tree.
///
/// The surface sends the scope's incarnation and token with the request, and
/// sends it again after a repair of the connection. That is safe because an
/// apply that already landed answers its tip and changes nothing.
fn apply_in(
  joined: surface.Surface(RemoteCensus),
  session: String,
  state: State,
) -> Result(String, ApplyFailure) {
  let incarnation = surface.incarnation(joined)
  let token = surface.token(joined)
  let asked =
    surface.ask_within(joined, apply_within_ms, fn(reply) {
      protocol.StateApply(
        session:,
        incarnation:,
        token:,
        state:,
        ground: state_object.CleanGround,
        reply:,
      )
    })

  // The answer of the executor, or the silence that ended the wait.
  case asked {
    Ok(Ok(tip)) -> Ok(tip)
    Ok(Error(refusal)) -> Error(ApplyRefused(refusal))
    Error(Nil) -> Error(ApplyUnanswered)
  }
}

// How long one question to the executor's state store waits for its answer.
const state_question_ms = 15_000

// How long the repair of a dropped connection is tried for a state request. The
// wait for the answer itself is not bounded by it: a checkout of a large
// repository can take minutes, and the host ends the wait when it dies.
const state_repair_ms = 60_000

/// The session's means of moving states, over the attached surface.
///
/// A state is sent to the executor's store over a link that needs no fence,
/// because the store is the node's and not the scope's. The two requests that
/// touch the scope's tree, the apply and the capture, carry the incarnation and
/// token this open attached under, so a request from a dead open is refused by
/// the host whatever the network did. `remote` is the census the attach returned,
/// from which the record learns whether the workspace takes a state.
///
/// ## Examples
///
/// ```gleam
/// // workspace.states_over(session, "runner", executor_address, attached_surface, census)
/// ```
pub fn states_over(
  session: String,
  executor: String,
  at: Address(HostMessage(RemoteCensus)),
  joined: surface.Surface(RemoteCensus),
  remote: RemoteCensus,
) -> SessionStates {
  // The two ways to put a state in differ in one field of the request.
  let applying = fn(state, ground) {
    surface.ask_within(joined, state_repair_ms, fn(reply) {
      protocol.StateApply(
        session:,
        incarnation: surface.incarnation(joined),
        token: surface.token(joined),
        state:,
        ground:,
        reply:,
      )
    })
    |> answered(executor)
  }

  SessionStates(
    executor:,
    branch: "loom/" <> session,
    link: state_link.via_host(at, state_question_ms),
    fit: state_fitness(executor, remote),
    apply: applying(_, state_object.CleanGround),
    renew: applying(_, state_object.KeptGround),
    capture: fn(basis, content) {
      surface.ask_within(joined, state_repair_ms, fn(reply) {
        protocol.StateCapture(
          session:,
          incarnation: surface.incarnation(joined),
          token: surface.token(joined),
          basis:,
          content:,
          reply:,
        )
      })
      |> answered(executor)
    },
  )
}

/// Reads an executor's answer to a state request: the answer itself, silence as
/// a reason to ask again, and a refusal as final only when it is about the
/// content or the workspace. A refusal that is about the session's fence or the
/// scope's condition (a token or incarnation that has moved on, a scope that is
/// closing or being built, a plane to attach again) is not about the state, and
/// asking again after the session is attached anew can succeed.
fn answered(
  heard: Result(Result(answer, protocol.Refusal), Nil),
  executor: String,
) -> Result(answer, session_states.Failure) {
  case heard {
    Ok(Ok(answer)) -> Ok(answer)
    Ok(Error(refusal)) -> Error(failed_by(refusal))
    Error(Nil) ->
      Error(session_states.Later(
        "the executor `" <> executor <> "` did not answer in time",
      ))
  }
}

/// Whether an executor's refusal is the workspace saying no to the state, which
/// asking again does not change, or the scope not being in a condition to say.
///
/// ## Examples
///
/// ```gleam
/// assert workspace.failed_by(protocol.StaleToken)
///   == session_states.Later("the executor holds a newer attachment for this session")
/// ```
pub fn failed_by(refusal: protocol.Refusal) -> session_states.Failure {
  let said = protocol.describe(refusal)

  // The workspace's refusal of the content is final, and a refusal about the
  // session's fence or the scope's condition is not about the state.
  case refusal {
    protocol.ExecutorFault(..)
    | protocol.NoStates(..)
    | protocol.Invalid(..)
    | protocol.WorkspaceMismatch(..) -> session_states.Final(said)
    protocol.StaleToken
    | protocol.StaleIncarnation(..)
    | protocol.ScopeNotOpen
    | protocol.ScopeClosing
    | protocol.UncleanClose(..)
    | protocol.Detached(..)
    | protocol.CapacityExhausted(..)
    | protocol.BudgetExhausted(..)
    | protocol.VersionMismatch(..)
    | protocol.NoSuchScope
    | protocol.NoPlane(..)
    | protocol.PlaneBuilding
    | protocol.WorktreeFailed(..)
    | protocol.UnknownHandle
    | protocol.AlreadyPublished
    | protocol.StaleGeneration(..)
    | protocol.NoEvolution(..)
    | protocol.Unreachable(..) -> session_states.Later(said)
  }
}

/// Whether the executor's workspace for this session takes a state, from the
/// census the attach returned. Only a workspace in worktree mode has a tree of
/// the session's own, which the census shows as a branch; a shared workspace has
/// none, and moving a branch there would move it under every other session.
fn state_fitness(
  executor: String,
  remote: RemoteCensus,
) -> Result(Nil, String) {
  case remote.states, remote.branch {
    remote_census.Stays(reason:), _ ->
      Error(
        "the executor `" <> executor <> "` cannot take a workspace: " <> reason,
      )
    remote_census.Moves, option.None ->
      Error(
        "the workspace on the executor `"
        <> executor
        <> "` has mode = \"shared\", and only mode = \"worktree\" takes a "
        <> "state: a shared workspace has no tree of its own for the child",
      )
    remote_census.Moves, option.Some(_) -> Ok(Nil)
  }
}

/// What the executor's census allows, and the notice when it allows nothing.
///
/// A census that says `Compiles` gives the session a link over the attached
/// surface. An `Uncompiled` census gives the reason, worded with the executor's
/// name, and logs `evolution.unavailable` with both, which is where an operator
/// learns why a session on that executor has no governed evolution.
///
/// `build` runs once for each open, so the notice is written once for each open.
fn evolution_link(
  registered: Registered,
  candidate: Candidate,
  joined: surface.Surface(RemoteCensus),
  census: remote_census.EvolutionCensus,
) -> EvolutionAccess {
  // Only an executor that says it compiles candidates can stage them.
  case census {
    remote_census.Compiles(identity:) ->
      Reachable(remote_machine.Link(
        session: registered.session,
        executor: candidate.executor.name,
        surface: joined,
        identity:,
        authority: fn() { standing(registered) },
        patience_ms: remote_machine.default_patience_ms,
        logger: registered.logger,
      ))

    remote_census.Uncompiled(reason:) -> {
      log.info(registered.logger, "evolution.unavailable", [
        field.text(key: "executor", value: candidate.executor.name),
        field.text(key: "reason", value: reason),
      ])
      Withheld(
        "the executor `"
        <> candidate.executor.name
        <> "` cannot compile evolution candidates: "
        <> reason,
      )
    }
  }
}

// How long recovery waits for the executor to say what it holds for one
// execution before it records the execution as lost.
const execution_lookup_ms = 5000

// The key of an execution named by its launching operation and its own step,
// `async/<id>`, which is how the execution service names it.
/// Execution key keeps this client operation’s decoding or state decision in one place.
fn execution_key(session: String, operation: ids.OpId, step: String) -> Key {
  protocol.Key(
    session:,
    op: ids.op_id_to_string(operation),
    step:,
    source_index: 0,
  )
}

/// This machine's clock shifted by the executor's reading at the attach.
///
/// ## Examples
///
/// ```gleam
/// // 10 s ahead: a local reading of 1_000 is 11_000 on the executor.
/// assert clock.read(workspace.rebased(clock.fixed(at: 1000), executor_now_ms: 15_000, local_now_ms: 5000)).0
///   == 11_000
/// ```
pub fn rebased(
  local: Clock,
  executor_now_ms executor_now_ms: Int,
  local_now_ms local_now_ms: Int,
) -> Clock {
  let offset = executor_now_ms - local_now_ms
  clock.from_function(fn() { clock.read(local).0 + offset })
}

/// Reads the executor for an `[executors.<name>]` of this daemon, or says why
/// it cannot be reached.
///
/// A name the daemon has not configured, or one whose node is not a peer the
/// daemon pinned, is refused with the `executor_unavailable:` prefix, as is a
/// daemon that never started distribution.
///
/// ## Examples
///
/// ```gleam
/// // workspace.reach(Some(membership), configured, "build-box")
/// ```
pub fn reach(
  membership: Option(distribution.Membership),
  configured: List(executors.Executor),
  name: String,
) -> Result(Reach, String) {
  candidate(membership, configured, name)
  |> result.map(fn(found) { found.reach })
}

/// The candidate for an `[executors.<name>]`: its row and the way to reach it.
/// It fails as `reach` does.
///
/// ## Examples
///
/// ```gleam
/// // workspace.candidate(Some(membership), configured, "build-box")
/// ```
pub fn candidate(
  membership: Option(distribution.Membership),
  configured: List(executors.Executor),
  name: String,
) -> Result(Candidate, String) {
  use executor <- result.try(
    executors.find(configured, name)
    |> result.map_error(fn(_missing) {
      unavailable("no executor named " <> name <> " is configured")
    }),
  )

  // An untrusted executor is reached through its link on this node, which
  // needs no distribution; a trusted one is a peer (protocol-change/109).
  case executor.trust {
    executors.Untrusted(..) -> Ok(untrusted_candidate(executor))
    executors.Trusted -> trusted_candidate(membership, executor)
  }
}

/// An untrusted executor's candidate: its address is the link's name on this
/// node, and reaching it means the link is running, because the link dials
/// and re-sends by itself.
fn untrusted_candidate(executor: executors.Executor) -> Candidate {
  let name = untrusted_link.name_for(executor.name)
  Candidate(
    executor:,
    reach: Reach(
      address: untrusted_link.address(name),
      connect: fn() { untrusted_link.running(name, executor.name) },
      attach_within_ms: executor.attach_within_s * 1000,
    ),
  )
}

/// A trusted executor's candidate: a distribution peer.
fn trusted_candidate(
  membership: Option(distribution.Membership),
  executor: executors.Executor,
) -> Result(Candidate, String) {
  use membership <- result.try(option.to_result(
    membership,
    unavailable("this daemon was not started with [distribution]"),
  ))
  use peer <- result.try(
    distribution.peer(membership, executor.node)
    |> result.map_error(fn(fault) { unavailable(distribution.describe(fault)) }),
  )
  Ok(Candidate(
    executor:,
    reach: Reach(
      address: address.Address(
        node: distribution.node(peer),
        name: address.default(),
      ),
      connect: fn() {
        distribution.connect(peer, connect_within_ms)
        |> result.map_error(distribution.describe)
      },
      attach_within_ms: executor.attach_within_s * 1000,
    ),
  ))
}

/// The placement of a session registered on one named executor. The name is
/// its only candidate, and `chosen` is told it after the first attach.
///
/// ## Examples
///
/// ```gleam
/// // workspace.fixed(Some(membership), configured, "build-box", fn(_name) { Nil })
/// ```
pub fn fixed(
  membership: Option(distribution.Membership),
  configured: List(executors.Executor),
  name: String,
  chosen: fn(String) -> Nil,
) -> Placement {
  Placement(
    first: fn() {
      candidate(membership, configured, name)
      |> result.map(fn(found) { [found] })
    },
    named: fn(each) { candidate(membership, configured, each) },
    chosen:,
  )
}

/// The placement of a session created in a pool: the pool's executors that
/// satisfy its requirements, ordered by how many open scopes this orchestrator
/// holds on each, fewest first, and by the configuration's order among equals
/// (`pools.spread`), with the executors that cannot be reached left to the open
/// to skip.
///
/// `claim` is how the open asks for its order. It is called once, when a first
/// open needs its candidates, with a chooser that takes the open scopes held on
/// each executor by name and returns the executors' names in the order to try
/// them. The daemon supplies the counts, adds those of sessions still being
/// built, runs the chooser and remembers its first choice for the session in one
/// step (`manager.claim_placement`), so that sessions opened together do not
/// all see an empty pool. A pool that is not configured, or that no executor
/// satisfies, is a reason the first open fails and never calls `claim`; a
/// session that already has a scope record never asks.
///
/// ## Examples
///
/// ```gleam
/// // workspace.pooled(Some(membership), configured, pools, "linux", claim, record_choice)
/// ```
pub fn pooled(
  membership: Option(distribution.Membership),
  configured: List(executors.Executor),
  available: List(pools.Pool),
  pool: String,
  claim: fn(fn(Dict(String, Int)) -> List(String)) -> List(String),
  chosen: fn(String) -> Nil,
) -> Placement {
  Placement(
    first: fn() {
      use found <- result.try(
        pools.find(available, pool)
        |> result.map_error(fn(_missing) {
          unavailable("no pool named " <> pool <> " is configured")
        }),
      )

      // This match resolves pools.candidates(found, configured) before the surrounding protocol step continues.
      // This match resolves pools.candidates(found, configured) before the enclosing validation continues.
      case pools.candidates(found, configured) {
        [] ->
          Error(unavailable(
            "no executor of pool "
            <> pool
            <> " satisfies its requirements ("
            <> pools.requirements(found)
            <> ")",
          ))
        admitted ->
          claim(fn(held) {
            pools.spread(admitted, held)
            |> list.map(fn(executor) { executor.name })
          })
          |> list.try_map(fn(name) {
            candidate(membership, configured, name)
            |> result.map(waiting_as_pool(_, found))
          })
      }
    },
    named: fn(each) {
      let found = candidate(membership, configured, each)

      // This match resolves pools.find(available, pool) before the surrounding protocol step continues.
      // This match resolves pools.find(available, pool) before the enclosing validation continues.
      case pools.find(available, pool) {
        Ok(listed) -> result.map(found, waiting_as_pool(_, listed))
        Error(Nil) -> found
      }
    },
    chosen:,
  )
}

/// The candidate with the pool's `attach_within_s` in place of its own, when
/// the pool names one. The pool is what the operator sized for the workspaces
/// its members serve, so it wins over a member's value.
///
/// ## Examples
///
/// ```gleam
/// // workspace.waiting_as_pool(candidate, pool).reach.attach_within_ms
/// ```
/// Waiting as pool preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// waiting_as_pool(...)
/// ```
@internal
pub fn waiting_as_pool(found: Candidate, pool: pools.Pool) -> Candidate {
  // This match resolves pool.attach_within_s before the surrounding protocol step continues.
  // This match resolves pool.attach_within_s before the enclosing validation continues.
  case pool.attach_within_s {
    None -> found
    Some(seconds) ->
      Candidate(
        ..found,
        reach: Reach(..found.reach, attach_within_ms: seconds * 1000),
      )
  }
}

const connect_within_ms = 10_000

/// Unavailable keeps this client operation’s decoding or state decision in one place.
fn unavailable(reason: String) -> String {
  "executor_unavailable: " <> reason
}

// An attach the executor refused. A stale incarnation means the record in this
// store and the executor's ledger disagree about how often the scope has been
// reopened; retrying cannot reconcile them, so the open fails and says both
// numbers. A scope that closed unproven, or was left closing, is not retried
// either: only the executor's operator can release it, so the message names the
// command and the session to give it.
/// Refused keeps this client operation’s decoding or state decision in one place.
fn refused(
  refusal: protocol.Refusal,
  attempted: Int,
  session: String,
) -> String {
  // This match resolves refusal before the surrounding protocol step continues.
  // This match resolves refusal before the enclosing validation continues.
  case refusal {
    protocol.UncleanClose(..) | protocol.ScopeClosing ->
      unavailable(
        protocol.describe(refusal)
        <> "; an operator on the executor can release it with `loomd executor"
        <> " release "
        <> session
        <> "` once the executor daemon is stopped",
      )
    protocol.StaleIncarnation(stored:) ->
      unavailable(
        "this session's record attaches at incarnation "
        <> int.to_string(attempted)
        <> " but the executor's scope is at incarnation "
        <> int.to_string(stored)
        <> "; the record is missing or out of step with the executor",
      )
    other -> unavailable(protocol.describe(other))
  }
}

// A workspace tool is recovered by the executor's ledger. An owner tool never
// reached the executor, so its answer is the one a session with no recovery
// gives: a call that is safe to repeat is offered for replay, and any other is
// unknown. A workspace call that was pending when the session moved here from a
// directory on another orchestrator is the same case: it ran there, under a
// local placement, and this executor's fence would say it did not run.
/// Routes an orphaned call to the executor that ran it, or to the answer a
/// session with no recovery gives when no executor did.
fn recover_by_placement(
  functions: surface.Functions,
  opened: Session,
) -> fn(ToolRun) -> Recovery {
  fn(run: ToolRun) {
    // Only a workspace call this session dispatched to an executor has a row
    // there that can say what it did.
    case tool_placement.placement(run.call.name) {
      Ok(tool_placement.WorkspaceSide) ->
        case moved_calls.listed(opened, run) {
          False -> functions.recover(run)
          True -> unrecorded(run)
        }
      Ok(tool_placement.OwnerSide) | Error(Nil) -> unrecorded(run)
    }
  }
}

// What a call no executor recorded is told as: a call that is safe to repeat is
// offered for replay, and any other has an unknown outcome.
/// The local surface's answer for an orphaned call, judged by its policy.
fn unrecorded(run: ToolRun) -> Recovery {
  // The policy persisted with the call decides.
  case run.replay {
    operation.ReplaySafe -> effects.NotStarted
    operation.ReplayNever -> effects.OutcomeUnknown
  }
}

// --- settled calls --------------------------------------------------------------

// The reconciler's settled rule for both kinds of row. A background
// execution's result is read by its record's worker, not staged by the planner,
// so its row is settled only once the record is closed; the tool call rule
// would call it settled at once, because no planner batch lists an `async/`
// step, and acknowledging it before the worker read it would leave a tombstone
// that answers the worker's re-send as lost.
/// Settled by kind preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// settled_by_kind(...)
/// ```
@internal
pub fn settled_by_kind(
  opened: Session,
  executions: owner_port.Executions,
) -> fn(Key) -> Bool {
  fn(key) {
    // This match resolves protocol.execution_id(key) before the surrounding protocol step continues.
    // This match resolves protocol.execution_id(key) before the enclosing validation continues.
    case protocol.execution_id(key) {
      Ok(_id) -> executions.standing(key) == owner_port.RecordClosed
      Error(Nil) -> settled(opened, key)
    }
  }
}

// Whether this session no longer holds the call pending, so the executor's row
// for it may go. A call is pending only while the operation's batch for that
// step still lists it as planned or running. Everything else is settled: its
// result is staged or placed, it was interrupted or aborted and the runtime
// staged that, or the operation is over and its state deleted. A key the store
// cannot answer is left alone.
/// Settled preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// settled(...)
/// ```
@internal
pub fn settled(opened: Session, key: Key) -> Bool {
  // This match resolves ids.parse_op_id(key.op) before the surrounding protocol step continues.
  // This match resolves ids.parse_op_id(key.op) before the enclosing validation continues.
  case ids.parse_op_id(key.op) {
    Error(_report) -> False
    Ok(operation) ->
      // This match resolves session.op_state(opened, operation) before the surrounding protocol step continues.
      case session.op_state(opened, operation) {
        Error(_error) -> False
        Ok(None) -> True
        Ok(Some(cell)) -> !pending(cell.value, key.step, key.source_index)
      }
  }
}

/// Pending preserves the client boundary contract for this value.
///
/// ## Examples
///
/// ```gleam
/// pending(...)
/// ```
@internal
pub fn pending(
  state: operation.OperationState,
  step: String,
  index: Int,
) -> Bool {
  // This match resolves state before the surrounding protocol step continues.
  // This match resolves state before the enclosing validation continues.
  case state {
    operation.RunState(phase: operation.Tools(batch:), ..)
      if batch.turn_id == step
    ->
      list.any(batch.calls, fn(call) {
        // This match resolves call before the surrounding protocol step continues.
        case call {
          operation.CallPlanned(source_index:, ..)
          | operation.CallEffectPending(source_index:, ..) ->
            source_index == index
          operation.CallOutcomeReady(..) | operation.CallCompleted(..) -> False
        }
      })
    _ -> False
  }
}

// --- jobs -----------------------------------------------------------------------

// The jobs actor runs beside the checkout, and every record it writes is also
// a `job/<id>` cell here, so the live board is read from the store instead of
// asked of the executor. A record that does not decode is skipped, as it would
// be by the actor's own sweep.
/// Live jobs keeps this client operation’s decoding or state decision in one place.
fn live_jobs(
  opened: Session,
  strand: String,
  executor_clock: Clock,
) -> Result(JsonValue, String) {
  use cells <- result.map(
    storage.list_registers(
      opened.store,
      register.FactCustom,
      Some(jobstate.key_prefix),
    )
    |> result.map_error(string.inspect),
  )
  let records =
    list.filter_map(cells, fn(cell) {
      let #(_key, held) = cell
      jobstate.decode(held.value.payload) |> result.replace_error(Nil)
    })
  jobs.live_board_of(records, strand, clock.read(executor_clock).0)
}

// --- close ----------------------------------------------------------------------

// An untrusted executor is reached through a link that lives in this VM and
// ends with it, and its vocabulary carries no detach, so its scope closes as it
// did before. The reply is waited for briefly: a daemon's whole drain is a few
// seconds, shared by every session it holds.
/// Asks a trusted executor to keep this session's running calls.
fn leave(
  registered: Registered,
  candidate: Candidate,
  joined: surface.Surface(RemoteCensus),
) -> Nil {
  case candidate.executor.trust {
    executors.Untrusted(..) -> Nil
    executors.Trusted ->
      case surface.detach(joined, detach_within_ms) {
        0 -> Nil
        running ->
          log.info(registered.logger, "workspace.left_running", [
            field.ident(key: "session", value: registered.session),
            field.text(key: "executor", value: candidate.executor.name),
            field.count(key: "calls", value: running),
          ])
      }
  }
}

const detach_within_ms = 1000

// Asks the executor to close the scope and records what it reports. An answer
// that is a refusal, or no answer, records nothing, and says so in the log: a
// close lost while the executor was stopping leaves its scope open with no one
// to close it, and the log is the only trace of which session and executor.
/// Asks the executor to close the scope, records its answer, and logs a close
/// that got none.
fn close_scope(
  registered: Registered,
  candidate: Candidate,
  incarnation: Int,
) -> Nil {
  // Two attempts: a host that went away first is reconnected and asked again.
  case
    request_close(
      registered.session,
      registered.workspace,
      candidate.reach,
      incarnation,
      2,
    )
  {
    Ok(closed) -> {
      let _written =
        write_record(
          registered,
          scope.Scope(incarnation, Some(closed), Some(candidate.executor.name)),
        )
      Nil
    }

    // This daemon detached first, so the scope stays open on purpose and the
    // next open rebinds it. Nothing is recorded, as for any open scope.
    Error(CloseRefused(protocol.Detached(..))) -> Nil

    // Nothing is recorded, so the scope may stay open on the executor. The
    // warning names everything an operator needs to find it.
    Error(failure) ->
      log.warn(registered.logger, "workspace.close_lost", [
        field.ident(key: "session", value: registered.session),
        field.text(key: "executor", value: candidate.executor.name),
        field.count(key: "incarnation", value: incarnation),
        field.text(key: "reason", value: close_failure_words(failure)),
      ])
  }
}

/// The words for a close that produced no outcome.
fn close_failure_words(failure: CloseFailure) -> String {
  case failure {
    CloseRefused(refusal:) -> protocol.describe(refusal)
    CloseUnanswered -> "the executor did not answer the close"
  }
}

/// Why a close that no session is running produced no outcome.
pub type CloseFailure {
  /// The executor answered and refused. Nothing it holds changed, and asking
  /// again would be refused again.
  CloseRefused(refusal: protocol.Refusal)

  /// The executor did not answer: it is unreachable, went away mid-close, or
  /// took longer than the close is allowed. The scope may or may not have
  /// closed, and the same question can be asked again.
  CloseUnanswered
}

/// Asks the executor to close the scope of a session that is not running, and
/// answers how the close ended.
///
/// A session move uses this when the last close was never recorded: the
/// orchestrator died, or the executor did not answer, before the session's own
/// cleanup could write what happened. A scope that already ended at this
/// incarnation answers the outcome it stored (`host`), so asking again after a
/// lost reply is how the move learns the cleanup finished. The call connects,
/// asks once, and reconnects and asks once more if the host went away first.
///
/// ## Examples
///
/// ```gleam
/// // workspace.close_stopped(reach, "0198c0de", "repo", 3)
/// ```
pub fn close_stopped(
  reach: Reach,
  session: String,
  workspace: String,
  incarnation: Int,
) -> Result(protocol.CloseOutcome, CloseFailure) {
  // This match resolves reach.connect() before the surrounding protocol step continues.
  // This match resolves reach.connect() before the enclosing validation continues.
  case reach.connect() {
    Ok(Nil) -> request_close(session, workspace, reach, incarnation, 2)
    Error(_) -> Error(CloseUnanswered)
  }
}

/// Asks for the close, and asks again while the executor is building the
/// scope's plane.
///
/// A scope is `Building` after an executor restart, while the surface of a
/// running session builds the plane again. The host refuses the close
/// `PlaneBuilding` and changes nothing, so a close that lands then would
/// record no outcome. The same question is asked again on a doubling pause
/// until the build lands or `close_within_ms` is spent, and every other answer
/// is the close's.
fn request_close(
  session: String,
  workspace: String,
  reach: Reach,
  incarnation: Int,
  attempts: Int,
) -> Result(protocol.CloseOutcome, CloseFailure) {
  let settled =
    poll.fold_until(
      clock: poll.monotonic(),
      within: close_within_ms,
      every: poll.Doubling(from: 50, to: 1000),
      from: Nil,
      attempt: fn(_nothing) {
        case send_close(session, workspace, reach, incarnation, attempts) {
          Error(CloseRefused(protocol.PlaneBuilding)) -> poll.Pending(Nil)
          answer -> poll.Settled(answer)
        }
      },
    )

  // A close that was answered, however it ended, is the close's outcome. One
  // that only ever met a build in progress is reported as that refusal.
  case settled {
    poll.Answer(value:) -> value
    poll.Failure(error: Nil) | poll.RanOut(state: Nil) ->
      Error(CloseRefused(protocol.PlaneBuilding))
  }
}

/// One close request, with a reconnect and one more ask when the host goes
/// away first.
fn send_close(
  session: String,
  workspace: String,
  reach: Reach,
  incarnation: Int,
  attempts: Int,
) -> Result(protocol.CloseOutcome, CloseFailure) {
  let reply = process.new_subject()
  let watch = address.watch(reach.address)
  address.deliver(
    reach.address,
    protocol.Close(session:, workspace:, incarnation:, reply:),
  )
  let heard =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(watch, fn(_down) { Error(Nil) })
    |> process.selector_receive(close_within_ms)
  process.demonitor_process(watch)

  // This match resolves heard before the surrounding protocol step continues.
  // This match resolves heard before the enclosing validation continues.
  case heard {
    Ok(Ok(Ok(closed))) -> Ok(closed)
    Ok(Ok(Error(refusal))) -> Error(CloseRefused(refusal))

    // The host went away first. One reconnect and one more ask: a close that
    // already landed answers with its stored outcome, which is how a lost reply
    // is learned.
    Ok(Error(Nil)) ->
      // This match resolves attempts > 1, reach.connect() before the surrounding protocol step continues.
      case attempts > 1, reach.connect() {
        True, Ok(Nil) ->
          send_close(session, workspace, reach, incarnation, attempts - 1)
        _, _ -> Error(CloseUnanswered)
      }
    Error(Nil) -> Error(CloseUnanswered)
  }
}

// The reserved cell that holds this workspace's scope record.
fn record_key(role: Role) -> String {
  case role {
    Primary -> scope.key
    Alongside(executor:) -> scope.key <> "/alongside/" <> executor
  }
}

fn read_record(registered: Registered) -> Result(Option(Scope), String) {
  scope.read_under(registered.opened, record_key(registered.role))
}

fn write_record(
  registered: Registered,
  record: scope.Scope,
) -> Result(Nil, String) {
  scope.write_under(registered.opened, record_key(registered.role), record)
}

fn clear_record(registered: Registered) -> Result(Nil, String) {
  scope.clear_under(registered.opened, record_key(registered.role))
}

// What a call may do beyond the executor's own policy. The stored grants were
// approved for the session's own machine, so a second machine is given none.
/// The authority a call on this workspace is sent with.
fn authority_reader(
  registered: Registered,
) -> fn(ToolRun) -> Result(wiring.Authority, String) {
  case registered.role {
    Primary -> fn(run) { wiring.read_authority(registered.opened, run) }
    Alongside(..) -> fn(_run) {
      Ok(wiring.Authority(access: directory_access.none(), standing: []))
    }
  }
}

// The standing authority a capture or an apply works under, by the same rule as
// a call's.
/// The standing authority of this workspace.
fn standing(registered: Registered) -> Result(wiring.Authority, String) {
  case registered.role {
    Primary -> wiring.read_standing(registered.opened)
    Alongside(..) ->
      Ok(wiring.Authority(access: directory_access.none(), standing: []))
  }
}
