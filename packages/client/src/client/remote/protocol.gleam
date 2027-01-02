//// The closed vocabulary two nodes speak when a session's tool calls run on
//// another machine (protocol-change/078, "Node vocabulary").
////
//// An orchestrator holds the conversation and an executor holds the checkout.
//// They are mutually trusted Erlang peers, but the messages between them are
//// still held to a narrow shape: every field is a string, an integer, a bit
//// array, a list, one of the plain-data runtime types (`ToolRun`,
//// `ToolOutcome`, `Authority`, the escalation `Refused` and `Decision`) or a
//// `Subject`. No function, port or handle to node-local storage crosses. That
//// is what lets each side change its internals without a wire change, and it is
//// why the executor's workspace is handed an `OwnerServices` made of messages
//// instead of a borrowed runtime (see `client/owner_services`).
////
//// ## Three conversations
////
//// - `HostMessage` goes from an orchestrator to the executor's node-level host
////   (`client/remote/host`). It attaches a runtime incarnation to its scope,
////   runs one tool call, asks what became of a call, acknowledges a result and
////   closes the scope.
//// - `OwnerMessage` goes from the executor's workspace back to the session's
////   owner port on the orchestrator (`client/remote/owner_port`). It is the
////   wire form of `OwnerServices`, one constructor per function.
//// - The replies are ordinary values sent to the `Subject` a request carries.
////
//// ## What a reply means
////
//// A request that was refused carries a `Refusal`, which says why nothing
//// happened. `RunLost` is different: the call was admitted and the executor
//// can no longer say how it ended, so the caller must not run it again. A
//// `Lookup` answers a query by call key from the executor's execution ledger,
//// and `Missing` is only trustworthy after an attach, because the attach token
//// is what stops a dead runtime's late request from creating the row. A call
//// that must never run twice is asked about with `QueryOrFence` instead, which
//// turns a missing row into a stored "did not start", so no late `Run` for the
//// same key can start the call after the answer was given.
////
//// There is no cancel message for a tool call. The executor monitors the
//// process that sent each `Run`, and the death of that process (an abort)
//// cancels the call.
////
//// ## Background executions
////
//// A background code-mode program on a remote session is a long-lived call
//// with a key of its own, `execution_key`: the launching operation, the step
//// `async/<id>` and source index 0. The orchestrator keeps the durable record
//// and starts the program with `StartExecution`, which the host admits by key
//// exactly as it admits a `Run`. `StopExecution` is the one stop message: it is
//// sent when the orchestrator's record has closed, and in one ledger
//// transaction it turns a running row lost or bars a key with no row, so a late
//// start from a dead worker never runs. The executor reaches the record back
//// through `LaunchExecution` and `InteractExecution`, and the program's inputs
//// and progress travel as ordinary owner-bound `Capability` calls.
////
//// ## MCP façades
////
//// The executor asks the owner port for the session's `McpPlan`
//// (`AskMcpPlan`) while it builds the scope's plane: the façades of the MCP
//// servers the orchestrator runs, which the executor compiles programs against
//// without holding a client, and the names of the servers the orchestrator
//// expects the executor to run from its own configuration. No command line and
//// no secret crosses. The plan is not a field of `Attach`, because `Attach`
//// keeps one shape across versions (see `version`).
////
//// ## Confinement
////
//// The executor builds a scope's sandbox policy from its own configuration, so
//// a session that must have less than that machine allows has to say so. It asks
//// the owner port for the session's `Confinement` (`AskConfinement`) at the same
//// point as the MCP plan. An owner that does not answer fails the build, because
//// the missing answer may be the one that says less. The answer can only narrow:
//// it names no address, path or permission, so nothing an orchestrator sends
//// widens what the machine's owner configured.
////
//// ## Git identity
////
//// The executor asks the owner port for the session's commit author
//// (`AskGitIdentity`) at the same point and for the same reason as the MCP plan.
//// The answer is optional: an owner with no identity to give, or one whose
//// identity does not pass `git_identity_of`, answers `None`, and the session
//// behaves as it did before the message existed. An identity is two bounded
//// lines of printable text, checked by the owner before it is sent and again by
//// the executor before it is used, because the executor is the machine that a
//// repository's hostile configuration and a planted home directory live on.
////
//// ## Flow
////
//// `key_of` → `coordinates_of` → `execution_key` → `execution_id` →
//// `git_identity_of` → `describe`
////
//// 1. `key_of`, `coordinates_of` and `execution_key` name a call: the identity
////    the ledger files it under, the coordinates an evolution request carries,
////    and the key of a background program.
//// 2. `execution_id` reads an execution's identity back out of a key.
//// 3. `git_identity_of` is the one check an author passes on either side of the
////    link, and `describe` is the sentence a refusal is read as.

import broker/framing.{type CapOutcome}
import client/escalate
import client/evolution/record
import client/extension/archive
import client/extension/hooks
import client/notice
import client/owner_services.{
  type ExecutionTerms, type FactFault, type OwnerCapCall,
}
import client/state_object
import client/state_transfer
import client/wiring.{type Authority}
import codemode/satellite.{type CapDenial}
import core/ids.{type OpId, type Seq}
import core/json.{type JsonValue}
import core/msgpack.{type MsgPackValue}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/string
import runtime/api
import runtime/effects.{type ToolOutcome, type ToolRun}
import tools/agent
import tools/codemode as codemode_tool
import tools/tool

/// The version of this vocabulary. Every `Attach` carries the sender's, and the
/// host refuses any other value with `VersionMismatch`, so two builds that
/// disagree about the messages learn it at the first exchange and not from a
/// crash on a term one of them does not recognise. Change it whenever a
/// constructor or field of `HostMessage`, `OwnerMessage` or a reply changes.
///
/// Version 2 added `Attached.executor_now_ms`, the executor's clock read when
/// the reply is sent. Version 1 carried that reading inside the census, where
/// it was as old as the scope.
///
/// Version 3 added background executions (`StartExecution`, `StopExecution`,
/// `LaunchExecution`, `InteractExecution`, `Unacked.executions` and
/// `Lookup.Executed`) and the MCP plan the executor asks the owner for
/// (`AskMcpPlan`).
///
/// Version 4 added the refusal `WorktreeFailed` and the branch a worktree
/// session's census carries (`client/remote/remote_census`), for workspaces in
/// worktree mode (protocol-change/095). The step from 3 is a wire change of
/// two shapes, and every executor must upgrade with its orchestrators, because
/// the host refuses the other version at the first attach.
///
/// Version 5 added the remote evolution vocabulary of protocol-change/098: eight
/// `HostMessage` constructors (`EvolutionSnapshot`, `EvolutionEvaluate`,
/// `EvolutionStage`, `EvolutionRun`, `EvolutionHook`, `EvolutionTransition`,
/// `EvolutionRetire` and `EvolutionInventory`), the plain-data types they
/// carry (`Coordinates`, `Handle`, `Staged`, `Prepared`, `TransitionStep`,
/// `TransitionAnswer`, `Target`, `Activation` and `EvolutionRequest`), the four
/// refusals `UnknownHandle`, `AlreadyPublished`, `StaleGeneration` and
/// `NoEvolution`, and the census field `RemoteCensus.evolution`, which says
/// whether the executor can compile candidates and under which identity. The
/// step from 4 changes the shape of the census an `Attached` carries as well as
/// adding messages, so every executor must upgrade with its orchestrators.
/// Trials and core upgrades are not in this version; they come with the
/// changes that serve them, under their own bumps.
///
/// Version 6 added the repository state transport of protocol-change/107: five
/// `HostMessage` constructors (`StateCapture`, `StateChunk`, `StateStatus`,
/// `StateFetch` and `StateApply`), whose pieces and verdicts are
/// `client/state_transfer`'s, the
/// refusal `NoStates`, and the census field `RemoteCensus.states`, which says
/// whether the executor can capture and apply a state. It also added
/// `AskGitIdentity`, the `OwnerMessage` by which an executor asks the owner for
/// the author a session's commits carry, so that neither the executor's own Git
/// configuration nor the repository's chooses it. The orchestrator port
/// carries the same three piece messages in its own closed type
/// (`client/remote/orchestrator_port`), which has no version of its own and is
/// served by peers of the same build. The step from 5 changes the shape of the
/// census that an attach reply carries as well as adding messages, so every
/// executor must upgrade with its orchestrators.
///
/// Version 7 added `McpPlan.host`, the seam a session's host defined
/// (protocol-change/111), with the `HostPlan` it carries. A plan of version 6
/// has one field fewer, and an executor of either version reading the other's
/// would fail to match it, so every executor must upgrade with its
/// orchestrators.
///
/// Version 8 added `AskConfinement`, the `OwnerMessage` by which an executor asks
/// how much less than its own policy the session is allowed
/// (protocol-change/148). An executor of version 7 would build such a session on
/// its own policy and never ask, so the refusal of the older version is what
/// keeps a confined session off it.
///
/// Version 10 added `StateApply.ground`, by which a project's routine gets the
/// project's newest files and keeps its own (protocol-change/172).
///
/// Version 11 added `Detach`, the message by which an orchestrator that is
/// restarting leaves its running calls in place, and the refusal `Detached`
/// that a later `Close` of such a scope is answered with
/// (protocol-change/176).
///
/// `Attach` must keep the shape it had in version 2. It is the first
/// message a peer of any version sends, and the host matches the term it
/// receives against this module's constructors: an `Attach` of another arity
/// matches no arm, and the host, and with it the executor daemon, exits instead
/// of answering `VersionMismatch`. Anything a later version needs at attach
/// travels in a message sent after the version check has passed, as the MCP
/// plan does. Every other message may change shape, because a peer of another
/// version never gets past the attach to send it.
pub const version = 11

/// The name an execution's ledger row is admitted under, in the column a tool
/// call's row holds its tool name in. No tool is named this, so a row is known
/// to be an execution's without reading its step.
pub const execution_tool = "execution"

/// The prefix of the name an evolution call's ledger row is admitted under:
/// `evolution:test` for a candidate's check, `evolution:<tool>` for a promoted
/// tool and `evolution:program` for a program. No tool is named with the
/// prefix, so the row is known to be evolution's, and it is never an
/// execution's (`execution_tool`).
pub const evolution_tool_prefix = "evolution:"

/// The most bytes of Git's message a `WorktreeFailed` carries.
pub const max_worktree_reason = 512

/// The prefix of an execution's step: `async/<id>` is both the record's broker
/// step and the step of its ledger key.
pub const execution_step_prefix = "async/"

/// A tool call's identity: the one the orchestrator's planner already uses and
/// the executor's ledger keys its rows by.
pub type Key {
  Key(
    /// The orchestrator session that owns the call, and so its scope.
    session: String,
    /// The operation the call belongs to, as text.
    op: String,
    /// The step within the operation.
    step: String,
    /// The call's position among the step's tool calls.
    source_index: Int,
  )
}

/// How a scope's cleanup ended, as the workspace plane reported it. A lost
/// reply or a timeout is never a witness; only the plane's own retirement
/// result is.
pub type CloseOutcome {
  /// Every child of the scope is gone.
  AllRetired

  /// The plane could not prove that `count` children are gone. This scope gets
  /// no automatic successor.
  UnknownCleanup(count: Int)
}

/// The calls of one session whose results the orchestrator has not
/// acknowledged. The orchestrator acknowledges the ones its own store already
/// holds, which is how a lost `Ack` stops leaking a ledger row.
pub type Unacked {
  Unacked(
    /// Calls with a stored result.
    terminal: List(Key),
    /// Calls whose outcome the executor lost.
    unknown: List(Key),
    /// Background executions still running. The orchestrator stops the ones
    /// whose record has closed.
    executions: List(Key),
  )
}

/// The reply to a successful attach. `census` is whatever the workspace plane
/// reported about its machine at startup, and the host does not look inside it.
pub type Attached(census) {
  Attached(
    /// The startup census of the scope's workspace plane.
    census: census,
    /// The executor's wall clock when this reply was sent, in Unix
    /// milliseconds. The host reads it for each reply, not once per scope, so a
    /// rebound attach to a scope built an hour ago still reports the executor's
    /// time now. The orchestrator compares it with its own clock at receipt to
    /// rebase the absolute deadlines its non-tool callers put into a
    /// `CallSpec`.
    executor_now_ms: Int,
    /// The scope's unacknowledged calls when the attach took effect.
    unacked: Unacked,
  )
}

/// Why a request changed nothing. The cases follow the ledger's rules, so the
/// text an operator reads names the rule that refused.
pub type Refusal {
  /// The request's attach token is not the scope's current one: a newer
  /// runtime incarnation attached, and this request is from a dead one.
  StaleToken

  /// The request's incarnation is not the scope's. `stored` is the scope's.
  StaleIncarnation(stored: Int)

  /// The scope is not open, so it admits no call.
  ScopeNotOpen

  /// The scope is mid-close.
  ScopeClosing

  /// The scope closed with unknown cleanup and has no automatic successor.
  UncleanClose(count: Int)

  /// The executor already holds `limit` scopes that are not cleanly closed.
  CapacityExhausted(limit: Int)

  /// The orchestrator detached from the scope with `running` calls or
  /// executions in it, so a `Close` changes nothing until it attaches again.
  Detached(running: Int)

  /// The call's result reservation would pass the ledger's byte budget.
  BudgetExhausted(limit: Int)

  /// The peer speaks another version of this vocabulary. `supported` is the
  /// host's own (`protocol.version`).
  VersionMismatch(supported: Int)

  /// The session's scope is for another workspace.
  WorkspaceMismatch(stored: String)

  /// The session has no scope on this executor.
  NoSuchScope

  /// The scope has no workspace plane, because building it failed or the
  /// executor restarted since it was built. The surface attaches again.
  NoPlane(reason: String)

  /// The session's workspace plane is still being built. Nothing changed; ask
  /// again shortly.
  PlaneBuilding

  /// The workspace is in worktree mode and the executor could not make or
  /// reopen the session's Git worktree. `reason` is Git's message, cut to
  /// `max_worktree_reason` printable bytes. Whatever the attempt began was
  /// undone, so the next attach starts clean.
  WorktreeFailed(reason: String)

  /// The generation handle names nothing the executor holds: it never issued
  /// it, or the executor restarted since, so the handle belongs to a previous
  /// boot.
  UnknownHandle

  /// The successor was already published, so it can no longer be aborted. The
  /// caller's generation is the new one.
  AlreadyPublished

  /// The executor already serves a generation of the selection that is newer
  /// than the one asked for, or one that was superseded. `serving` is the
  /// executor's.
  StaleGeneration(serving: Int)

  /// The scope has no evolution plane, so it can neither compile nor serve a
  /// candidate. `reason` says why, in the words the census carries.
  NoEvolution(reason: String)

  /// The executor holds no state store, or the scope's plane cannot capture a
  /// repository, so it can neither take part in a state transfer nor make one.
  /// `reason` says why, in the words the census carries.
  NoStates(reason: String)

  /// An argument was outside its domain.
  Invalid(reason: String)

  /// The executor could not complete the operation, such as a ledger fault.
  ExecutorFault(reason: String)

  /// The executor could not be reached. A host never sends this; the
  /// orchestrator's surface uses it for its own bounded waits.
  Unreachable(reason: String)
}

/// How a `Run` request ended.
pub type RunAnswer {
  /// The call ran to the end, and this is its outcome.
  RunFinished(outcome: ToolOutcome)

  /// The call was admitted and its outcome is lost: the executor restarted,
  /// cancelled it, or its worker died. It may have run. Do not run it again.
  RunLost

  /// The call was not admitted.
  RunRefused(refusal: Refusal)
}

/// What the ledger holds for one call key.
pub type Lookup {
  /// No row. After an attach, the call never reached the executor and cannot.
  Missing

  /// The call is running now.
  Admitted

  /// The call ended, and this is its stored outcome.
  Terminal(outcome: ToolOutcome)

  /// The call's outcome is lost.
  Unknown

  /// There was no row, and the host stored a "did not start" outcome for the
  /// key, so a late `Run` for it is answered with that outcome and never
  /// starts. Only `QueryOrFence` answers this; `Query` writes nothing and
  /// answers `Missing` instead, and `QueryOrFence` never answers `Missing`.
  Fenced

  /// A background execution ended, and this is the execution value it
  /// stored. A tool call's key never answers this.
  Executed(value: JsonValue)
}

/// How a `StartExecution` ended.
pub type ExecutionAnswer {
  /// The program ended, and this is the execution value of its run.
  ExecutionFinished(value: JsonValue)

  /// The execution was admitted and its outcome is lost: the executor
  /// restarted, the program was stopped, or its worker died. It may have run.
  ExecutionLost

  /// The execution was not admitted.
  ExecutionRefused(refusal: Refusal)
}

/// One generated MCP façade, as the orchestrator that runs the server sends
/// it: the `codegen.Generated` the server's listing produced, under the
/// server's name.
pub type Facade {
  Facade(
    /// The server's catalogue name, the `<name>` in `mcp.<name>`.
    server: String,
    /// The module a program imports, `cap/mcp/<name>`.
    module_name: String,
    /// The module's Gleam source, which the hermetic build compiles.
    source: String,
    /// The declaration surface the description and `cap://` reads render.
    surface: String,
  )
}

/// The MCP servers a session's code mode reaches, as the owner port answers
/// `AskMcpPlan`.
pub type McpPlan {
  McpPlan(
    /// The façades of the servers the orchestrator runs. Calls to them are
    /// sent back over the owner port.
    served: List(Facade),
    /// The names of the servers the orchestrator expects the executor to run
    /// from the executor's own configuration.
    expected: List(String),
    /// The seam the session's host defined, or `None` for Loom's own seams
    /// (protocol-change/111). It rides on the plan because it is the same kind
    /// of thing: what the executor compiles and vets programs against, with
    /// the calls that need the owner sent back to it.
    host: Option(HostPlan),
  )
}

/// A host-defined code-mode seam as the owner sends it to an executor: the
/// narrowing and the generated module, never the host's tools, which stay on
/// the owner and answer every `host.<module>` call there.
pub type HostPlan {
  HostPlan(
    /// The `cap/*` modules a program may import.
    imports: List(String),
    /// The capability names refused although their module is admitted.
    withheld: List(String),
    /// The host's module, its `server` the module's name, or `None` for a seam
    /// that only narrows.
    module: Option(Facade),
  )
}

/// The plan of a session whose code mode reaches no MCP server the owner runs,
/// expects none on the executor, and has no host seam.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.empty_mcp_plan().served == []
/// ```
pub fn empty_mcp_plan() -> McpPlan {
  McpPlan(served: [], expected: [], host: option.None)
}

/// How much less than its own policy an executor may give a session. It is fixed
/// for the scope's life, as the authority it is derived from is fixed when a
/// project's ticket opens.
pub type Confinement {
  /// The session runs under the policy the executor's owner configured.
  MachinePolicy

  /// The session's tools reach no network, whatever the executor's
  /// configuration allows its other sessions.
  NoNetwork

  /// No network, and reads limited to the workspace, whatever the executor's
  /// owner lets their own sessions read. A project's router reads strangers'
  /// messages, so this is all it gets of another machine (protocol-change/155).
  WorkspaceOnly
}

/// The most bytes of an author's name or email a `GitIdentity` carries.
pub const max_identity_bytes = 256

/// The author a session's commits carry, as the owner sends it to the executor
/// that runs the session's tools. Both values have passed `git_identity_of`:
/// they are trimmed, non-empty, at most `max_identity_bytes` long and free of
/// control characters, so neither can end a line of Git configuration, a shell
/// word or an environment entry.
pub type GitIdentity {
  GitIdentity(
    /// The author's name, as `user.name` would hold it.
    name: String,
    /// The author's email, as `user.email` would hold it.
    email: String,
  )
}

/// Accepts a name and an email as a `GitIdentity`, or answers `None`.
///
/// This is the one check an identity passes on either side of the link. Both
/// values are trimmed first, then each must be non-empty, at most
/// `max_identity_bytes` bytes, and contain no control character: no NUL, no line
/// break, no tab and nothing else below the space or at DEL. A value that fails
/// any of these makes the whole identity `None`, never a repaired one, because a
/// half-valid author is a guess about whose commits these are.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.git_identity_of(" Ada ", "ada@example.invalid")
///   == option.Some(protocol.GitIdentity("Ada", "ada@example.invalid"))
/// ```
pub fn git_identity_of(name: String, email: String) -> Option(GitIdentity) {
  let name = string.trim(name)
  let email = string.trim(email)

  // Each value is judged on its own, and one that fails fails the pair.
  case identity_line(name), identity_line(email) {
    True, True -> option.Some(GitIdentity(name:, email:))
    _, _ -> option.None
  }
}

/// Whether one identity value is acceptable: present, bounded and printable.
fn identity_line(value: String) -> Bool {
  value != ""
  && string.byte_size(value) <= max_identity_bytes
  && !list.any(string.to_utf_codepoints(value), fn(point) {
    let code = string.utf_codepoint_to_int(point)
    code < 0x20 || code == 0x7f
  })
}

/// What a tool call's door knows about the call, as far as the executor needs
/// it to run evolution work on the session's behalf. It is the `Key` the
/// ledger files the call under, the strand that dispatched it, and the stored
/// `Authority` (directory additions and standing grants) the executor
/// revalidates against its own filesystem before widening the call's policy.
/// The authority is the only carrier of grants.
/// Nothing machine-local crosses: the executor supplies its own workspace,
/// base policy, environment and clock when it rebuilds the context.
/// `coordinates_of` is the one place the two are related.
pub type Coordinates {
  Coordinates(
    /// The call's ledger key: session, operation, step and source index.
    key: Key,
    /// The strand whose driver dispatched the call.
    strand: String,
    /// The directory additions and standing grants the call runs under.
    authority: Authority,
  )
}

/// Names one generation the executor staged. `boot` is sixteen strong random
/// bytes drawn each time the scope's evolution actor starts, so a handle that
/// outlives an executor restart can never name a generation of the next boot;
/// `ordinal` counts the actor's stages. A handle is an opaque token the
/// orchestrator stores and sends back, and it is never reused.
pub type Handle {
  Handle(boot: BitArray, ordinal: Int)
}

/// How a staged generation takes over from its predecessor. The orchestrator
/// builds the matching `live.Generation` mode from it, because a plain
/// extension sent through the stateful path would be refused by the executor.
pub type Activation {
  /// The predecessor is retired and the successor staged from nothing.
  Replacement

  /// The generation's live contract opts in to `Prepare`, `Publish` and
  /// `Abort`: a compatible successor can take over its state in place.
  InPlace
}

/// What a successful stage tells the orchestrator, which is everything it needs
/// to build a `live.Generation` over messages.
pub type Staged {
  Staged(
    /// The generation's handle, sent back with every later message about it.
    handle: Handle,
    /// The extension's manifest name. Every hook refusal is attributed to it.
    name: String,
    /// The tools the generation serves, as declarations. The run closures are
    /// built on the orchestrator and send `EvolutionRun`.
    tools: List(tool.Described),
    /// The hook events the manifest declared. The orchestrator's bus skips an
    /// undeclared event before any message is sent.
    hooks: List(String),
    /// Whether the generation admits an in-place successor.
    activation: Activation,
    /// The handles of generations this stage superseded. They are already
    /// stopped; the orchestrator retires each so a failed stop is retried
    /// under custody.
    superseded: List(Handle),
  )
}

/// What a successful `Prepare` tells the orchestrator: the successor's handle
/// and the declarations of the tools it will serve once published.
pub type Prepared {
  Prepared(successor: Handle, tools: List(tool.Described))
}

/// One step of an in-place upgrade. `Prepare` builds the successor beside the
/// serving generation; `Publish` makes it the serving one; `Abort` discards it.
pub type TransitionStep {
  /// Builds `candidate` as the successor of `handle`, under `selection`.
  Prepare(
    handle: Handle,
    selection: record.Selection,
    candidate: record.Candidate,
  )

  /// Makes `successor` the serving generation in place of `handle`.
  Publish(handle: Handle, successor: Handle)

  /// Discards the unpublished `successor` of `handle`.
  Abort(handle: Handle, successor: Handle)
}

/// How the executor answered a `TransitionStep`.
pub type TransitionAnswer {
  /// The successor is built and waits to be published or aborted.
  TransitionPrepared(prepared: Prepared)

  /// The successor now serves. Answered again for a repeated `Publish`.
  TransitionPublished

  /// The successor is discarded, or never existed.
  TransitionAborted
}

/// What an `EvolutionRun` runs.
pub type Target {
  /// A tool of a staged generation, by name.
  Promoted(handle: Handle, tool: String)

  /// A program candidate, which is compiled for each call and never staged.
  Program(candidate: record.Candidate)
}

/// The six evolution requests that change no call row, as the host hands them
/// to the plane once the scope's fence has passed. Each carries the message's
/// fields without the fence (incarnation and token) and the subject its answer
/// goes to. `EvolutionEvaluate` and `EvolutionRun` are not here: they are
/// keyed calls, and the host admits them as it admits a `Run`.
pub type EvolutionRequest {
  /// Captures a candidate's source from `directory` of the workspace.
  SnapshotRequest(
    coordinates: Coordinates,
    directory: String,
    reply: Subject(Result(archive.Tree, Refusal)),
  )

  /// Builds and starts one approved selection.
  StageRequest(
    selection: record.Selection,
    candidate: record.Candidate,
    reply: Subject(Result(Staged, Refusal)),
  )

  /// Delivers one hook event to a generation's extension.
  HookRequest(
    handle: Handle,
    event: String,
    payload: MsgPackValue,
    within_ms: Int,
    reply: Subject(Result(MsgPackValue, hooks.HookFailure)),
  )

  /// Moves an in-place upgrade one step.
  TransitionRequest(
    step: TransitionStep,
    reply: Subject(Result(TransitionAnswer, Refusal)),
  )

  /// Stops and removes one generation.
  RetireRequest(handle: Handle, reply: Subject(Result(CloseOutcome, Refusal)))

  /// Asks a generation for its helper census.
  InventoryRequest(handle: Handle, reply: Subject(Result(JsonValue, Refusal)))
}

/// What an orchestrator says to the executor's host.
///
/// `census` is the type of the workspace plane's startup census, which only the
/// two ends of an integration need to agree on.
pub type HostMessage(census) {
  /// Sent once by each session open, before its first run or recovery.
  /// `version` is the sender's `protocol.version`. It starts or adopts the
  /// scope at `incarnation` and makes `token` its only
  /// valid attach token, which is the fence against an earlier open's in-flight
  /// `Run`. `owner_port` is where the scope's workspace calls back. Its shape
  /// is fixed across versions; see `version`.
  Attach(
    version: Int,
    session: String,
    workspace: String,
    incarnation: Int,
    token: BitArray,
    owner_port: Subject(OwnerMessage),
    reply: Subject(Result(Attached(census), Refusal)),
  )

  /// Runs one tool call, idempotently by `key`. It is admitted only if
  /// `incarnation` and `token` equal the scope's. The host monitors the
  /// process that owns `reply`: its death other than `noconnection` cancels
  /// the call.
  Run(
    key: Key,
    incarnation: Int,
    token: BitArray,
    run: ToolRun,
    authority: Authority,
    reply: Subject(RunAnswer),
  )

  /// Asks what the ledger holds for `key`, in any scope state.
  Query(key: Key, reply: Subject(Result(Lookup, Refusal)))

  /// Asks what the ledger holds for `key`, and when it holds nothing stores a
  /// "did not start" outcome for the key in the same transaction (`Fenced`).
  /// `incarnation` is the asking runtime's, checked against the scope's. This
  /// is the recovery question for a call whose replay is not safe: the answer
  /// stays true whichever order a dead runtime's late `Run` and this request
  /// reach the host in.
  QueryOrFence(
    key: Key,
    incarnation: Int,
    reply: Subject(Result(Lookup, Refusal)),
  )

  /// Asks for the session's unacknowledged calls without attaching.
  ListUnacked(session: String, reply: Subject(Result(Unacked, Refusal)))

  /// The orchestrator durably staged this call's result; the row may go. No
  /// reply: a lost `Ack` is found again by `ListUnacked`.
  Ack(key: Key)

  /// Runs one background program, idempotently by `key`
  /// (`execution_key`). It is admitted only if `incarnation` and `token` equal
  /// the scope's, as a `Run` is, and the host watches the process that owns
  /// `reply` the same way. `remaining_ms` is the time left before the
  /// orchestrator's record expires, read on the orchestrator's clock when the
  /// message is sent; the executor builds the program's deadline from it on
  /// its own clock when it admits the key, and a re-send's smaller value is
  /// ignored.
  StartExecution(
    key: Key,
    incarnation: Int,
    token: BitArray,
    terms: ExecutionTerms,
    remaining_ms: Int,
    reply: Subject(ExecutionAnswer),
  )

  /// The orchestrator's record of this execution has closed. A running program
  /// is stopped and its row turned lost; a key with no row is barred, so a
  /// late `StartExecution` never starts. No reply: a lost stop is sent again by
  /// the orchestrator's reconciler, which reads `Unacked.executions`.
  StopExecution(key: Key, incarnation: Int)

  /// The orchestrator is about to stop and will be back. The scope's calls and
  /// background executions that are still running stay running although the
  /// processes waiting on them are about to die, and a `Close` is refused
  /// `Detached` until the next `Attach`. The reply is the number of calls and
  /// executions left running; zero changes nothing, so the orchestrator closes
  /// the scope as usual. A request from a dead runtime is answered zero.
  Detach(
    session: String,
    incarnation: Int,
    token: BitArray,
    reply: Subject(Int),
  )

  /// Closes the scope and reports how the cleanup ended.
  Close(
    session: String,
    workspace: String,
    incarnation: Int,
    reply: Subject(Result(CloseOutcome, Refusal)),
  )

  /// Captures a candidate's source from `directory`, read-only and repeatable.
  /// The scope's `incarnation` and `token` are checked before the plane is
  /// asked. The orchestrator checks only the shape of `directory`; the
  /// executor resolves it under its own workspace.
  EvolutionSnapshot(
    incarnation: Int,
    token: BitArray,
    coordinates: Coordinates,
    directory: String,
    reply: Subject(Result(archive.Tree, Refusal)),
  )

  /// Runs a candidate's author tests. A keyed call: admitted by
  /// `coordinates.key` as a background execution is, so a re-send joins the
  /// live check or reads the stored report, which is a JSON value.
  EvolutionEvaluate(
    incarnation: Int,
    token: BitArray,
    coordinates: Coordinates,
    candidate: record.Candidate,
    reply: Subject(ExecutionAnswer),
  )

  /// Builds and starts the approved `selection`.
  EvolutionStage(
    session: String,
    incarnation: Int,
    token: BitArray,
    selection: record.Selection,
    candidate: record.Candidate,
    reply: Subject(Result(Staged, Refusal)),
  )

  /// Runs a promoted tool or a program. A keyed call: admitted by
  /// `coordinates.key` as a `Run` is, and answered with the tool's outcome.
  EvolutionRun(
    incarnation: Int,
    token: BitArray,
    coordinates: Coordinates,
    target: Target,
    args: JsonValue,
    reply: Subject(RunAnswer),
  )

  /// Delivers a hook event to a generation's extension, within `within_ms`.
  EvolutionHook(
    session: String,
    incarnation: Int,
    token: BitArray,
    handle: Handle,
    event: String,
    payload: MsgPackValue,
    within_ms: Int,
    reply: Subject(Result(MsgPackValue, hooks.HookFailure)),
  )

  /// Moves an in-place upgrade one step.
  EvolutionTransition(
    session: String,
    incarnation: Int,
    token: BitArray,
    step: TransitionStep,
    reply: Subject(Result(TransitionAnswer, Refusal)),
  )

  /// Stops and removes a generation. Retiring a handle the executor does not
  /// hold answers `AllRetired`, so a retry after a lost reply is safe.
  EvolutionRetire(
    session: String,
    incarnation: Int,
    token: BitArray,
    handle: Handle,
    reply: Subject(Result(CloseOutcome, Refusal)),
  )

  /// Asks a generation for its helper census. It changes nothing, so it has no
  /// token: the scope must be open at `incarnation`, and no more.
  EvolutionInventory(
    session: String,
    incarnation: Int,
    handle: Handle,
    reply: Subject(Result(JsonValue, Refusal)),
  )

  /// Captures the session's workspace into a state in the executor's store
  /// (protocol-change/107). It writes into the store and reads the workspace, so
  /// it is held to the scope's incarnation and token as a write is. `basis` is
  /// what the capture bundles against: `Full`, or `Thin` against a commit the
  /// receiver reported holding. `content` is what goes on top of the history:
  /// `WithWorkingTree` makes a snapshot commit of uncommitted work, and
  /// `CommittedOnly` reads no working tree, so only commits travel and a child's
  /// uncommitted edits stay where they are. The caller must have drained the
  /// session's effects first, because capture cannot check that the workspace is
  /// quiet. The answer is the description of the state now in the store, or why
  /// the workspace was refused, which resending does not change. It is `None`
  /// only for `CommittedOnly` against a `Thin` basis that is the workspace's own
  /// `HEAD`: there is nothing beyond it to deliver.
  StateCapture(
    session: String,
    incarnation: Int,
    token: BitArray,
    basis: state_object.Basis,
    content: state_object.Content,
    reply: Subject(Result(Option(state_object.State), Refusal)),
  )

  /// Puts a state that is already in the executor's store into the session's
  /// workspace (protocol-change/107). The state arrives first, by `StateChunk`
  /// and `StateStatus`, and this names it by its description. It changes the
  /// workspace, so it is held to the scope's incarnation and token exactly as
  /// `StateCapture` is. The executor unpacks the state into the workspace's
  /// repository under `refs/loom/in/<hash8>` and checks out the session's branch
  /// `loom/<session>` at the tip, in the scope's tree. Only a worktree-mode
  /// workspace takes one. On `CleanGround` the tree must be one the session has
  /// not written yet, because the apply replaces its checkout, so the
  /// orchestrator asks before the session's first turn. On `KeptGround` the files
  /// the session added stay (protocol-change/172). A dirty state's snapshot commit is checked out as
  /// it is. The answer is the commit the tree has checked out, which is the
  /// state's own tip, or why the workspace refused the state (a workspace in
  /// `shared` mode, a state the store lacks, a tree that holds changes), which
  /// resending does not change. A request repeated after it was applied is
  /// answered with the tip again and changes nothing. The run is not cancelled
  /// when the requester goes away, so a request whose orchestrator vanished
  /// mid-apply still finishes and the resend finds the tip in place.
  StateApply(
    session: String,
    incarnation: Int,
    token: BitArray,
    state: state_object.State,
    ground: state_object.Ground,
    reply: Subject(Result(String, Refusal)),
  )

  /// One piece of a state this executor is receiving. The store is the node's,
  /// not a scope's, so no fence applies: a piece is judged by its hash and by
  /// the store's limits, and it cannot reach a session. The verdict says how many
  /// bytes the store now holds, so a repeat is harmless.
  StateChunk(
    piece: state_transfer.Piece,
    reply: Subject(state_transfer.Verdict),
  )

  /// How far a state has got in this executor's store, for a sender that
  /// resumes after a dropped connection. `Error` is a store that could not say,
  /// which is never `Absent`.
  StateStatus(
    hash: String,
    reply: Subject(Result(state_transfer.Stage, String)),
  )

  /// Asks for the piece at `offset` of a state this executor holds, so the
  /// orchestrator can relay what the executor captured.
  StateFetch(hash: String, offset: Int, reply: Subject(state_transfer.Fetched))
}

/// What the executor's workspace says to the session's owner port. One
/// constructor per `OwnerServices` function, with the reply a `Subject`.
pub type OwnerMessage {
  /// Decides a policy refusal. `remaining_ms` is how long the call may still
  /// wait. The executor sends a remaining duration, never a deadline, because
  /// the two machines' clocks differ.
  Escalate(
    refused: escalate.Refused,
    remaining_ms: Int,
    reply: Subject(escalate.Decision),
  )

  /// `FactAccess.cell`.
  FactGet(key: String, reply: Subject(Result(Option(api.FactCell), FactFault)))

  /// `FactAccess.put`, the compare-and-set.
  FactPut(
    key: String,
    value: JsonValue,
    expected: Option(Seq),
    reply: Subject(Result(Seq, FactFault)),
  )

  /// `FactAccess.put_blind`.
  FactPutBlind(
    key: String,
    value: JsonValue,
    reply: Subject(Result(Nil, FactFault)),
  )

  /// `FactAccess.delete`.
  FactDelete(key: String, reply: Subject(Result(Nil, FactFault)))

  /// `FactAccess.list`.
  FactList(
    prefix: String,
    reply: Subject(Result(List(#(String, JsonValue)), FactFault)),
  )

  /// A background job's completion notice for a strand.
  Notify(
    strand: String,
    work: notice.Work,
    text: String,
    reply: Subject(Result(notice.Delivered, String)),
  )

  /// Whether a strand has an open run.
  StrandActivity(
    strand: String,
    reply: Subject(Result(notice.Activity, String)),
  )

  /// The idle heartbeat's wake of a strand.
  Wake(strand: String, text: String, reply: Subject(Result(Nil, String)))

  /// Whether a strand's active tool list holds a tool.
  Holds(
    caller: agent.Caller,
    tool: String,
    reply: Subject(Result(Nil, agent.Refusal)),
  )

  /// A running tool's rolling output tail. A cast: a dropped tail costs a
  /// terminal one frame.
  Tail(run: ToolRun, tail: tool.OutputTail)

  /// An owner-bound code-mode capability call.
  Capability(call: OwnerCapCall, reply: Subject(Result(CapOutcome, CapDenial)))

  /// The executor's `code_mode` tool was asked to launch a background
  /// program. The owner claims the record and answers the handle.
  LaunchExecution(
    terms: ExecutionTerms,
    reply: Subject(Result(JsonValue, String)),
  )

  /// The executor's `code_mode` tool was asked to check, join, cancel or send
  /// to a background execution the strand owns.
  InteractExecution(
    strand: String,
    handle: String,
    interaction: codemode_tool.Interaction,
    within_ms: Int,
    reply: Subject(Result(JsonValue, String)),
  )

  /// The executor is building the scope's plane and asks which MCP servers
  /// its code mode reaches. Sent once per build, after the attach's version
  /// check passed, so both ends speak this version.
  AskMcpPlan(reply: Subject(McpPlan))

  /// The executor is building the scope's plane and asks the author the
  /// session's commits carry. Sent once per build, after the attach's version
  /// check passed, as `AskMcpPlan` is. The answer is `None` when the owner has no
  /// identity to give or its identity does not pass `git_identity_of`, and a
  /// session on an executor that heard `None` behaves as it did before.
  AskGitIdentity(reply: Subject(Option(GitIdentity)))

  /// The executor is building the scope's plane and asks how much less than its
  /// own policy the session is allowed. Sent once per build, after the attach's
  /// version check passed, as `AskMcpPlan` is. The error is for a link that lost the
  /// owner: it fails the build, as no answer does.
  AskConfinement(reply: Subject(Result(Confinement, String)))
}

/// The key of one call of a session's tool run.
///
/// ## Examples
///
/// ```gleam
/// // protocol.key_of("session-1", run)
/// ```
pub fn key_of(session: String, run: ToolRun) -> Key {
  Key(
    session:,
    op: ids.op_id_to_string(run.operation),
    step: run.step_id,
    source_index: run.source_index,
  )
}

/// The coordinates of one door call: its key, strand and the authority it runs
/// under, and nothing else. The context's closures and its machine-local
/// fields (workspace, base policy, environment, clock, blob root) stay on the
/// orchestrator, because the executor rebuilds them from its own machine and
/// revalidates the authority against its own filesystem.
///
/// `authority` is the door call's stored authority, read from the session's
/// store as `surface` reads it for a `Run` (`read_authority`), and not derived
/// from `ctx`. The context holds only the grants of consumed escalation
/// approvals, because the standing network grants were folded into its base
/// policy, which does not cross; building the authority from the context would
/// drop them from a remote check.
///
/// ## Examples
///
/// ```gleam
/// // protocol.coordinates_of("session-1", ctx, authority).key.step
/// //   == ctx.step_id
/// ```
pub fn coordinates_of(
  session: String,
  ctx: tool.Ctx,
  authority: Authority,
) -> Coordinates {
  Coordinates(
    key: Key(
      session:,
      op: ids.op_id_to_string(ctx.op_id),
      step: ctx.step_id,
      source_index: ctx.source_index,
    ),
    strand: ctx.strand,
    authority:,
  )
}

/// The ledger key of a background execution: the launching operation, the
/// execution's own step `async/<id>`, and source index 0, since the step alone
/// names one execution.
///
/// ## Examples
///
/// ```gleam
/// // protocol.execution_key("session-1", op, "a1b2").step == "async/a1b2"
/// ```
pub fn execution_key(session: String, op: OpId, id: String) -> Key {
  Key(
    session:,
    op: ids.op_id_to_string(op),
    step: execution_step_prefix <> id,
    source_index: 0,
  )
}

/// The execution identity in a key whose step is an execution's, or
/// `Error(Nil)` for a tool call's key.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.execution_id(protocol.Key("s", "op", "async/ab", 0))
///   == Ok("ab")
/// assert protocol.execution_id(protocol.Key("s", "op", "turn-1", 0))
///   == Error(Nil)
/// ```
pub fn execution_id(key: Key) -> Result(String, Nil) {
  case string.starts_with(key.step, execution_step_prefix) {
    True ->
      Ok(string.drop_start(key.step, string.length(execution_step_prefix)))
    False -> Error(Nil)
  }
}

/// The start of the reason an executor gives for a workspace name it does not
/// serve. It is the one reason of `NoPlane` that asking again cannot change, so
/// a caller that must tell it from a plane that failed to build looks for it.
pub const unserved_workspace = "this executor serves no workspace named"

/// Whether a `NoPlane` reason says the executor serves no such workspace.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.is_unserved_workspace(protocol.unserved_workspace <> " `x`")
/// ```
pub fn is_unserved_workspace(reason: String) -> Bool {
  string.starts_with(reason, unserved_workspace)
}

/// The sentence a model or an operator reads for a refusal.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.describe(protocol.StaleToken)
///   == "the executor holds a newer attachment for this session"
/// ```
pub fn describe(refusal: Refusal) -> String {
  case refusal {
    StaleToken -> "the executor holds a newer attachment for this session"
    StaleIncarnation(stored:) ->
      "the executor's scope is at incarnation " <> int.to_string(stored)
    ScopeNotOpen -> "the executor's scope for this session is not open"
    ScopeClosing -> "the executor's scope for this session is closing"
    UncleanClose(count:) ->
      "the executor could not prove "
      <> int.to_string(count)
      <> " children of the closed scope are gone"
    Detached(running:) ->
      "the executor is keeping "
      <> int.to_string(running)
      <> " running calls for an orchestrator that is restarting"
    CapacityExhausted(limit:) ->
      "the executor already holds "
      <> int.to_string(limit)
      <> " scopes that are not cleanly closed"
    BudgetExhausted(limit:) ->
      "the executor's ledger is full at "
      <> int.to_string(limit)
      <> " bytes of unacknowledged results"
    VersionMismatch(supported:) ->
      "the executor speaks protocol version "
      <> int.to_string(supported)
      <> " and this orchestrator does not"
    WorkspaceMismatch(stored:) ->
      "the executor's scope for this session is for the workspace " <> stored
    NoSuchScope ->
      "the executor has no scope for this session; close the session and "
      <> "open it again"
    NoPlane(reason:) ->
      "the executor has no workspace for this session: " <> reason
    PlaneBuilding ->
      "the executor is still preparing this session's workspace; try again shortly"
    WorktreeFailed(reason:) ->
      "the executor could not make this session's Git worktree: " <> reason
    UnknownHandle -> "the executor holds no generation with that handle"
    AlreadyPublished ->
      "the executor already published that successor, so it cannot be aborted"
    StaleGeneration(serving:) ->
      "the executor already serves generation "
      <> int.to_string(serving)
      <> " of this selection"
    NoEvolution(reason:) ->
      "the executor cannot build evolution candidates for this session: "
      <> reason
    NoStates(reason:) ->
      "the executor cannot move repository states for this session: " <> reason
    Invalid(reason:) -> "the executor refused the request: " <> reason
    ExecutorFault(reason:) -> "the executor failed: " <> reason
    Unreachable(reason:) -> "the executor could not be reached: " <> reason
  }
}

/// The outcome text of a call that never started. The host stores it when it
/// fences a key, and the runtime stages the same sentence when recovery says a
/// call was not started, so the model reads one wording for both.
pub const did_not_run_text =
  "the call never reached the executor and did not run"

/// The text a model reads when a remote call's outcome is lost. It says
/// plainly that the call may have run, because the model's next move depends
/// on it.
pub const unknown_outcome_text =
  "the execution may have run, and its outcome is unknown: the executor restarted or abandoned the call before it finished"
