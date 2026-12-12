//// The session's language-server manager: the one process that knows which
//// server is running, and the `lsp/query.Door` every surface asks through
//// (ADR-015 §§1, 3–6).
////
//// # Why the work is split the way it is
////
//// ADR-015 §1 records that the jailed exec path has no backpressure: the
//// relay forwards every stdout chunk as a message and stdin is a cast. So
//// nothing that owns a mailbox on that path may block, and the manager is
//// built around that rule rather than around convenience.
////
//// - **The manager actor** (`Manager`) holds only small state: which
////   server is running (or starting), the callers waiting for a start,
////   and the paths the running server holds open, so a restart can re-open
////   them. It never reads disk, never talks to a server, and never waits.
//// - **A keeper** is one short-lived-then-long-lived process per server
////   start. It waits for the previous server's keeper to finish stopping,
////   runs the enforcement probe, starts the `lsp/client` actor — whose
////   owner it therefore is — re-opens the documents the dead server held,
////   and reports. Then it holds the client until told to release it, or
////   until the client dies. A start takes seconds; it takes them here,
////   where nobody's mailbox is waiting, and every caller who asked in the
////   meantime is a waiter in the manager's state, answered at once when
////   the keeper reports. One start, however many callers.
//// - **The door's closures run in the caller's process.** They ask the
////   manager for the live client, then do the disk reads, the pull-resync,
////   the requests and the conversion to `Site`s themselves. A slow query
////   holds up only the caller who asked it.
////
//// # Warm roots
////
//// The session reserves three helpers for other work. At most three of
//// the remaining helpers serve warm roots. A door call pins its client
//// through the last protocol exchange, including SQL snapshot validation.
//// We evict only an idle keeper, least recently acquired first. If none
//// can move, the caller waits under the existing acquisition deadline.
////
//// # The server's view is kept honest in the caller
////
//// Before every query the caller re-reads every document the server holds
//// open and sends a full-text `didChange` for each whose text moved and a
//// `didClose` for each that vanished (ADR-015 §3, "Pull"); the client holds
//// at most 64 open. After a write, `after_write` pushes the new text and
//// waits, bounded, for settled diagnostics.
////
//// # What a server names is gated before the harness reads it
////
//// The jail bounds what a server can read, never which paths it can put in
//// an answer, and the door's reads run in the caller, unjailed. So every
//// path out of an answer — a definition, a reference, a call edge, a
//// published diagnostic, a rename's `WorkspaceEdit` — becomes a `Named`
//// through one gate (`resolve.admit`): `Admitted` when its real location
//// lies under the server's root and under no protected path, `Withheld`
//// otherwise. A withheld file is shown at the server's coordinates with no
//// line text, is never opened on the server (`resync` gates again, being
//// the one place a document is opened), and refuses a rename whole. Without
//// it a hostile project's server could name `~/.loom/owner.token` and have
//// the harness print its first line, or have `references` send any
//// harness-readable file into the jail.
////
//// # The query that starts a server waits for its load
////
//// A server may answer while it loads its project, and `rust-analyzer`
//// does, with empty results rather than errors: a `definition` of `[]`, a
//// rename that edits one file of two. So the query that paid for a start
//// asks the client whether the server is `ready` — whether its work-done
//// progress has gone quiet for `Timing.quiet_ms`, a window that exists
//// because a server may not have begun reporting yet when `initialized`
//// is sent. A server still busy at `Timing.ready_ms` is answered
//// `Unavailable`, worded as a server still loading, and left running.
////
//// A warm query never waits. The measured empty answers were a load-time
//// problem; a warm server re-indexing after an edit answers from its
//// previous state, which is what every editor's client sees too. And a
//// server that begins a token and never ends it would otherwise stall
//// every query for the whole deadline: this way it costs the one "still
//// loading" answer at start, and the next query, warm, proceeds.
//// Diagnostics never wait either: settlement has its own rules and bound,
//// and reports an unsettled block honestly.
////
//// # A silent server costs one deadline, not one per request
////
//// Resolving a bare name asks `definition` once per search hit, and
//// `references` asks `documentSymbol` once per referenced file. The first
//// request of such a batch that times out, or finds the server gone, ends
//// it: the bare name answers `Unavailable`, and the remaining references
//// keep no container.
////
//// # Enforcement is proven before a server starts
////
//// The production backend (`jailed`) clears a trivial probe under exactly
//// the server's policy and the session's enforcement demand before it
//// clears the server itself, and starts the server only if the probe
//// settles undegraded (ADR-015 §1). A server lives for hours; the helper
//// reports what it enforced only in an exit report, and a lease must not
//// learn that it ran unjailed at the end of its life.
////
//// ## Flow
////
//// The file is ordered the way a query travels. The types come first, then
//// the actor, then the keeper, then the door, then the helpers the door's
//// closures call, and the production backend last, because it is a plug-in
//// the config carries rather than part of the path.
////
//// ```text
//// start / supervised → builder → handle        (the manager actor)
//// door → definition | references → target_references | hover | outline | calls
////      | diagnostics | prepare_rename | after_write
//// a path-scoped query:
////   session_for → owned → acquire → ask(Acquire) → handle
////     → dispatch → start_keeper → keep_server → begin_server
////     → backend.connect (jailed: connect_jailed → jail_for → probe)
////     → lsp.start → KeeperReady → settle_start → dispatch
////   → resync (pull) → readied (cold query only) → the request
////   → sites / named_uri / gate → the door's answer
//// a bare name: target → anywhere → searched → backend.search
////   → resync → readied → definitions → defined_at → coalesce_in_file
//// an observation seed: collect_references → resolve_observed_target
////   → observed_references
//// a write: after_write → pushed → lsp.sync → lsp.settle → from_settlement
//// session end: stop → ask(Shutdown) → handle
//// ```
////
//// ## Transitions of the manager
////
//// The manager stays responsive while each slot changes phase. `Acquire`
//// queues a monitored ticket. `dispatch` shares a start or running client
//// per root. `Done` and caller death return the ticket. A dead slot keeps
//// its open paths for a lazy restart until another root needs its place.
////
//// <!-- transitions: manager.Phase -->
////
//// | `Phase` | `Acquire` | `KeeperReady` | `KeeperDown` | `Done` | `Shutdown` |
//// | ------- | --------- | ------------- | ------------ | ------ | ---------- |
//// | `Serving` | dispatch or wait | settle start | forget dead owner | dispatch | release all keepers and stop |
////
//// ## Transitions of a keeper
////
//// `KeeperPhase` is a keeper's state. The start itself runs inside
//// `Beginning`'s `Begin` handler, so a keeper that is starting serves
//// nobody; a `Release` that arrives meanwhile is postponed and replays
//// once the keeper is `Holding`.
////
//// <!-- transitions: manager.KeeperPhase -->
////
//// | `KeeperPhase`      | `Begin` | `PreviousGone` | `Release` | `ClientDown` | `ManagerDown` |
//// | ------------------ | ------- | -------------- | --------- | ------------ | ------------- |
//// | `AwaitingPrevious` | stays; arms the `previous_ms` timer | `Beginning`, then handles `Begin` | postponed | ignored | stopped |
//// | `Beginning`        | `Holding` on a started client, stopped after reporting the refusal | ignored | postponed | ignored | stopped |
//// | `Holding`          | ignored | ignored | stops the client gracefully, then stopped | stopped | stops the client gracefully, then stopped |
////
//// ## The two timing rules that are easy to misread
////
//// **Readiness** is asked only by the query that paid for the start
//// (`readied`), and only about work-done progress: `lsp.ready` answers
//// `Quiet` once no token has been active for `Timing.quiet_ms` (300 ms in
//// production) and `StillBusy` if `Timing.ready_ms` (a minute) lapses first.
//// The quiet window is what stops a server that has not yet begun reporting
//// from looking ready. `StillBusy` becomes `Unavailable`, the server stays
//// running, and the next query is warm and does not wait, so a progress
//// token that never ends costs one "still loading" answer, not one per
//// query.
////
//// **Settled diagnostics** are decided by `lsp/client.settle`, which this
//// module calls with `Timing.settle_ms` and never reimplements. Settlement
//// holds when a barrier request sent after the change has answered, and,
//// for a server that versions its publications, when every changed
//// document has a publication at least as new as the version last sent.
//// If the deadline lapses first the result is `query.Unsettled`, which
//// carries what arrived and never claims the code is clean.

import broker/broker.{type CallEvent, type CallSpec}
import broker/budget
import broker/exec
import broker/policy.{type SandboxPolicy}
import client/codemode.{type Toolchain}
import client/host_git
import client/lsp/dependency_state
import client/lsp/jail
import client/lsp/leases
import client/lsp/preparation
import client/lsp/profile.{type LspServer, type Places}
import client/lsp/resolve.{type Identity, type Owned, type Symbol}
import core/clock.{type Clock}
import core/ids.{type OpId}
import filepath
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/supervision
import gleam/result
import gleam/string
import lsp/call
import lsp/client as lsp
import lsp/observation
import lsp/protocol.{type Location}
import lsp/query.{
  type Diagnostics, type QueryError, type Served, type Site, type SymbolQuery,
  type Warmth, Served,
}
import lsp/range.{type Position, type TextEdit}
import lsp/text
import lsp/transport.{type Transport}
import simplifile
import tools/blob
import tools/fs
import tools/grep
import tools/tool.{type RunningCall}
import weft
import weft/registry as address
import weft/state_machine as sm

// --- configuration ---------------------------------------------------------

/// Every bound the manager and its door keep, in milliseconds.
pub type Timing {
  Timing(
    /// The budget for one server start: the whole `initialize` round
    /// trip, which includes a project load (`gopls` answered its first
    /// query 1.8 s cold; `gleam lsp` compiles the project).
    start_ms: Int,
    /// The deadline of one request to the server.
    request_ms: Int,
    /// ADR-015 §3's bound on settled diagnostics.
    settle_ms: Int,
    /// The shutdown grace an evicted or released server gets.
    stop_grace_ms: Int,
    /// How long a new keeper waits for the previous one to finish
    /// stopping before it starts anyway.
    previous_ms: Int,
    /// The bound on the enforcement probe and on one symbol search, each
    /// from clearance to settlement.
    exec_ms: Int,
    /// The longest the query that started a server waits for its
    /// work-done progress to go quiet (`lsp/client.ready`) before it is
    /// answered `Unavailable`. A cold `rust-analyzer` went quiet 3.75 s
    /// after its handshake on a two-file crate, jailed; a real workspace
    /// loads for far longer. Warm queries never wait.
    ready_ms: Int,
    /// The quiet window that query waits, with no progress active, before
    /// it asks: a server may begin reporting its load only after
    /// `initialized` is sent.
    quiet_ms: Int,
  )
}

/// One bounded word search for an identifier, over one directory, limited
/// to one server's file extensions (ADR-015 §5, a bare symbol).
pub type Search {
  Search(
    /// The server whose extensions and jail the search uses.
    server: LspServer,
    /// The absolute directory searched.
    root: String,
    /// The identifier, matched as a whole word, literally.
    identifier: String,
  )
}

/// One line a search matched.
pub type Hit {
  Hit(
    /// The absolute path of the file.
    path: String,
    /// The 1-based line number.
    line: Int,
  )
}

/// The most hits a search keeps, and the most distinct files they may
/// fall in. Each kept hit costs one `definition` request, so these bound
/// the door's worst case to a few hundred warm-server milliseconds.
pub const max_search_hits = 200

/// See `max_search_hits`.
pub const max_search_files = 50

/// The effects the manager cannot perform itself — starting a server's
/// transport and searching a tree — and the session's protected paths,
/// which travel with them because they are the session base policy's, and
/// that policy is what the production backend is built from. Closures, so
/// a test drives the manager with a fake language server and an
/// in-process search, and production supplies `jailed`.
pub type Backend {
  Backend(
    /// Builds the transport one server is started over. Runs in the
    /// keeper, so it may block — the production one clears the
    /// enforcement probe first. The `Error` is the refusal's wording.
    connect: fn(Identity) -> Result(Transport, String),
    /// Runs one bounded word search, answering the matched lines.
    search: fn(Search) -> Result(List(Hit), String),
    /// The session base policy's `protected` list, absolute. No path a
    /// server names is read under one of these (`resolve.admit`).
    protected: List(String),
    /// Existing session read/write roots for dependency metadata inspection.
    metadata_roots: List(String),
  )
}

/// Everything one manager needs.
///
/// Constructor invariants: `workspace` is absolute; `servers` is the
/// catalogue's `[lsp.<name>]` list, whose extensions no two servers
/// share.
pub type Config {
  Config(
    /// The session's workspace root.
    workspace: String,
    /// The configured servers.
    servers: List(LspServer),
    /// The effects.
    backend: Backend,
    /// The bounds.
    timing: Timing,
  )
}

// --- the manager's state, and the keeper's -------------------------------------

/// A handle on a manager. Sendable; the door's closures carry it.
///
/// It reaches the manager through `reach` rather than holding one subject,
/// because the session runs its manager as a supervised child under a
/// reclaimable address (`supervised`): a replacement answers on a fresh
/// inbox, and a handle that had captured the first one would talk to a
/// corpse for the rest of the session. `start` answers a handle whose
/// `reach` is that one incarnation's subject, which is what a test wants.
pub opaque type Manager {
  Manager(
    reach: fn() -> Result(Subject(Msg), Nil),
    workspace: String,
    servers: List(LspServer),
    search: fn(Search) -> Result(List(Hit), String),
    protected: List(String),
    metadata_roots: List(String),
    timing: Timing,
    workspaces: List(String),
    ticket: Subject(Nil),
  )
}

/// What a caller is handed for one query: the live client, and whether
/// this query paid for starting it.
type Granted {
  Granted(client: lsp.Client, warmth: Warmth)
}

/// What the manager knows without waiting: the server it last ran, and
/// its client if it is serving now.
type Peeked {
  Peeked(identity: Option(Identity), client: Option(lsp.Client))
}

/// The manager's message set. Opaque: only this module sends it, and it is
/// public only so a host can mint the `weft/registry` address a supervised
/// manager binds (`supervised`).
pub opaque type Msg {
  // A caller wants the server for `identity`, started if need be.
  Acquire(
    identity: Identity,
    stamp: String,
    ticket: Subject(Nil),
    reply: Subject(Result(Granted, QueryError)),
  )

  // A caller wants to know what is running, without starting anything.
  Peek(reply: Subject(Peeked))

  // Writes pin an existing owner without paying for a start.
  Pin(identity: Identity, ticket: Subject(Nil), reply: Subject(Peeked))

  // One door invocation, whether granted, failed or timed out.
  Done(ticket: Subject(Nil))

  // A caller opened these documents on the server for `identity`.
  Opened(identity: Identity, paths: List(String))

  // A keeper's start finished.
  KeeperReady(keeper: Pid, outcome: Result(Started, String))

  // A monitored keeper exited.
  KeeperDown(pid: Pid, reason: process.ExitReason)

  // A port monitor fired; the manager monitors none, so this is noise.
  StrayDown

  // The session is ending. The reply names the keeper still stopping a
  // server, if any, so `stop` can wait for its exit in the caller.
  Shutdown(reply: Subject(List(Pid)))
}

// A successful start records dependency metadata after setup populated it.
type Started {
  Started(client: lsp.Client, stamp: String)
}

// A running keeper: its pid for the monitor, its subject for `Release`.
type Keeper {
  Keeper(pid: Pid, subject: Subject(KeeperMsg))
}

type Phase {
  Serving
}

type Borrower {
  Borrower(ticket: Subject(Nil), owner: Pid, watch: process.Monitor)
}

type Waiter {
  Waiter(
    identity: Identity,
    stamp: String,
    borrower: Borrower,
    reply: Subject(Result(Granted, QueryError)),
  )
}

type Status {
  Dormant
  Starting(keeper: Keeper)
  Running(keeper: Keeper, client: lsp.Client, stamp: String)
}

type Slot {
  Slot(
    identity: Identity,
    status: Status,
    opened: List(String),
    users: List(Borrower),
  )
}

type Data {
  Data(
    config: Config,
    capacity: Int,
    self: Subject(Msg),
    waiters: List(Waiter),
    slots: List(Slot),
    retiring: List(#(Identity, Pid)),
  )
}

type KeeperMsg {
  Begin
  PreviousGone
  Release
  ClientDown
  ManagerDown
}

// A keeper's life. The start runs inside the `Begin` handler of
// `Beginning`: the keeper serves nobody while it starts, and a `Release`
// that arrives meanwhile simply waits in its mailbox.
type KeeperPhase {
  // Waiting for the evicted server's keeper to exit.
  AwaitingPrevious

  // About to start the server.
  Beginning

  // Holding the running client.
  Holding(client: lsp.Client)
}

// A keeper's data. Nothing in it changes after the keeper starts: the
// identity it serves and the documents to re-open are fixed by the manager
// at `begin`, and the phase carries the only thing that moves, the client.
type Keeping {
  Keeping(
    config: Config,
    identity: Identity,
    // The documents the previous server of this identity held open.
    reopen: List(String),
    // Where the keeper reports `KeeperReady`.
    manager: Subject(Msg),
    // The keeper's own subject, re-selected when the client is held.
    commands: Subject(KeeperMsg),
    // The monitor on the manager, kept so the later selector can reuse it.
    manager_watch: process.Monitor,
  )
}

// --- the manager actor -------------------------------------------------------

/// The production bounds: a minute to start, five seconds a request, the
/// ADR's 1.5 s settlement, two seconds of shutdown grace, ten seconds for
/// the probe and for a search, a minute for a server to finish loading,
/// and a 300 ms quiet window after a start.
///
/// ## Examples
///
/// ```gleam
/// assert manager.default_timing().settle_ms == 1500
/// ```
///
pub fn default_timing() -> Timing {
  Timing(
    start_ms: 60_000,
    request_ms: 5000,
    settle_ms: 1500,
    stop_grace_ms: 2000,
    previous_ms: 2000 + lsp.retire_ms + 2000,
    exec_ms: 10_000,
    ready_ms: 60_000,
    quiet_ms: 300,
  )
}

/// Starts a manager over `config`. The manager is linked to the caller,
/// and the handle reaches exactly this incarnation.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(manager) = manager.start(config)
/// // let door = manager.door(manager)
/// ```
///
pub fn start(config: Config) -> Result(Manager, String) {
  start_pooled(config, helper_pool_size: 4)
}

/// Starts a standalone manager sized for its backing helper pool.
///
/// ## Examples
///
/// ```gleam
/// // manager.start_pooled(config, helper_pool_size: 5)
/// ```
pub fn start_pooled(
  config: Config,
  helper_pool_size size: Int,
) -> Result(Manager, String) {
  builder(config, size)
  |> sm.start
  |> result.map(fn(started) {
    let subject = started.data
    handle_for(fn() { Ok(subject) }, config)
  })
  |> result.map_error(fn(error) {
    "the language-server manager would not start: " <> string.inspect(error)
  })
}

/// The manager as a child of the session's service supervisor, bound to
/// `name` so the handle `addressed` builds reaches whichever incarnation
/// is current.
///
/// Transient: a manager that crashes is replaced, while one that `stop`
/// ended is not. A replacement starts empty with no record of what the
/// dead one ran. That costs nothing a query cannot rebuild: the dead
/// manager's keepers saw it go and stopped their servers (a keeper
/// monitors its manager), and the next query starts a server again, cold.
///
/// ## Examples
///
/// ```gleam
/// // let name = address.new_address(namespace)
/// // sup.add(tree, manager.supervised(name, config))
/// // let door = manager.door(manager.addressed(name, config))
/// ```
///
pub fn supervised(
  name: address.Address(Msg),
  config: Config,
) -> supervision.ChildSpecification(Subject(Msg)) {
  supervised_pooled(name, config, helper_pool_size: 4)
}

/// Sizes the session's warm set without changing the broker lease ceiling.
///
/// ## Examples
///
/// ```gleam
/// // manager.supervised_pooled(name, config, helper_pool_size: 6)
/// ```
pub fn supervised_pooled(
  name: address.Address(Msg),
  config: Config,
  helper_pool_size size: Int,
) -> supervision.ChildSpecification(Subject(Msg)) {
  builder(config, size)
  |> sm.addressed(name)
  |> sm.supervised
  |> supervision.restart(supervision.Transient)
}

/// The handle on the manager `supervised` binds to `name`. It may be built
/// before the manager starts: every exchange resolves the address when it
/// is made, and a manager that is not running answers `Unavailable`.
///
/// ## Examples
///
/// ```gleam
/// // let door = manager.door(manager.addressed(name, config))
/// ```
///
pub fn addressed(name: address.Address(Msg), config: Config) -> Manager {
  handle_for(fn() { address.lookup(name) }, config)
}

// The handle both `start` and `addressed` build. `workspaces` holds the
// workspace as written and as its real path resolves, so `shown` can strip
// either spelling when it renders a path for the model.
/// Coordinates the handle for result while preserving this module’s validation boundary.
fn handle_for(
  reach: fn() -> Result(Subject(Msg), Nil),
  config: Config,
) -> Manager {
  // Query callers resolve, search and check answers. Only the manager's
  // keeper starts a transport, so the sendable handle excludes connect and
  // its broker configuration before the door copies it into eight closures.
  Manager(
    reach:,
    ticket: process.new_subject(),
    workspace: config.workspace,
    servers: config.servers,
    search: config.backend.search,
    protected: config.backend.protected,
    metadata_roots: config.backend.metadata_roots,
    timing: config.timing,
    workspaces: list.unique([
      resolve.workspace_real(config.workspace),
      config.workspace,
    ]),
  )
}

// The one builder `start` and `supervised` share, so a supervised manager
// is exactly the machine a test starts.
/// Builds the builder result while preserving this module’s validation boundary.
fn builder(
  config: Config,
  size: Int,
) -> sm.Builder(Phase, Data, Msg, Subject(Msg)) {
  sm.new_with_initialiser(1000, fn(commands) {
    // A selector merges several sources into one mailbox read: the
    // manager's own subject and every monitor it takes. Keepers are
    // monitored as they are started, so one arm for every process DOWN
    // covers all of them. A port DOWN cannot occur, because the manager
    // monitors no port, and `StrayDown` exists so the selector is total.
    let selector =
      process.new_selector()
      |> process.select(commands)
      |> process.select_monitors(fn(down) {
        case down {
          process.ProcessDown(pid:, reason:, monitor: _) ->
            KeeperDown(pid:, reason:)
          process.PortDown(..) -> StrayDown
        }
      })
    sm.initialised(
      Serving,
      Data(
        config:,
        capacity: int.max(1, int.min(3, leases.cap_for(size))),
        self: commands,
        waiters: [],
        slots: [],
        retiring: [],
      ),
    )
    |> sm.selecting(selector)
    |> sm.returning(commands)
    |> Ok
  })
  |> sm.on_event(handle)
}

/// Stops the manager and the server it runs, and waits — bounded by
/// `Timing.previous_ms`, the same bound an evicting keeper waits for its
/// predecessor — for the server's keeper to finish stopping it
/// gracefully: `shutdown`, `exit`, stdin EOF, and the relay's release of
/// the helper lease once the broker settles the execution. The wait runs
/// here in the caller, never in the manager. The language servers'
/// operation abort at session end is the backstop for a server that
/// outlives the bound (ADR-015 §1). A manager that is not running is
/// already stopped.
///
/// ## Examples
///
/// ```gleam
/// // manager.stop(manager)
/// ```
///
pub fn stop(manager: Manager) -> Nil {
  // stop handles the ask(manager, waiting: 5000, sending: Shutdown) outcomes here before continuing.
  case ask(manager, waiting: 5000, sending: Shutdown) {
    Ok(keepers) ->
      list.each(keepers, fn(keeper) {
        let watch = process.monitor(keeper)
        let _gone =
          process.new_selector()
          |> process.select_specific_monitor(watch, fn(_down) { Nil })
          |> process.selector_receive(manager.timing.previous_ms)
        process.demonitor_process(watch)
      })
    Error(_fault) -> Nil
  }
}

/// The addressed handle resolves the current incarnation for every call.
fn ask(
  manager: Manager,
  waiting waiting: Int,
  sending make: fn(Subject(reply)) -> Msg,
) -> Result(reply, call.CallFault) {
  case manager.reach() {
    Ok(subject) -> call.try_call(subject, waiting:, sending: make)
    Error(Nil) -> Error(call.CalleeGone)
  }
}

// A cast to the current incarnation; lost, harmlessly, if there is none.
fn tell(manager: Manager, message: Msg) -> Nil {
  case manager.reach() {
    Ok(subject) -> process.send(subject, message)
    Error(Nil) -> Nil
  }
}

/// Keep the manager responsive while each keeper owns startup and shutdown.
fn handle(_phase: Phase, data: Data, msg: Msg) -> sm.Next(Phase, Data, Msg) {
  // Keep all slot and ticket changes in the same mailbox turn.
  case msg {
    Acquire(identity:, stamp:, ticket:, reply:) -> {
      let waiter = Waiter(identity, stamp, borrow(ticket), reply)
      sm.keep(dispatch(data, waiter))
    }
    Done(ticket) ->
      sm.keep(drain(drop_users(data, fn(user) { user.ticket == ticket })))
    KeeperDown(pid, reason) -> {
      let data = drop_users(data, fn(user) { user.owner == pid })
      let data =
        Data(
          ..data,
          retiring: list.filter(data.retiring, fn(pair) { pair.1 != pid }),
        )
      let failed =
        query.Unavailable(
          reason: "the language server's keeper died: "
          <> string.inspect(reason),
        )
      sm.keep(drain(settle_start(data, pid, Error(failed))))
    }
    KeeperReady(pid, outcome) -> {
      let result =
        result.map_error(outcome, fn(reason) { query.NoServer(reason:) })
      sm.keep(drain(settle_start(data, pid, result)))
    }
    Peek(reply) -> {
      process.send(reply, peek_slot(list.first(data.slots)))
      sm.keep(data)
    }
    Pin(identity, ticket, reply) -> {
      let found = lookup(data, identity)
      process.send(reply, peek_slot(found))

      // A cold write must not start a server or displace a warm root.
      case found {
        Ok(Slot(status: Running(..), ..) as slot) ->
          sm.keep(touch(
            data,
            Slot(..slot, users: [borrow(ticket), ..slot.users]),
          ))
        _ -> sm.keep(data)
      }
    }
    Opened(identity, paths) -> {
      let slots =
        list.map(data.slots, fn(slot) {
          case resolve.same(slot.identity, identity) {
            True ->
              Slot(
                ..slot,
                opened: list.append(paths, slot.opened)
                  |> list.unique
                  |> list.take(lsp.max_open_documents),
              )
            False -> slot
          }
        })
      sm.keep(Data(..data, slots:))
    }
    StrayDown -> sm.keep(data)
    Shutdown(reply) -> {
      let keepers =
        list.filter_map(data.slots, fn(slot) {
          release(slot.status) |> option.to_result(Nil)
        })
      list.each(data.waiters, fn(w) {
        process.send(
          w.reply,
          Error(query.Unavailable(reason: "the session is ending")),
        )
      })
      process.send(
        reply,
        list.append(keepers, list.map(data.retiring, fn(pair) { pair.1 })),
      )
      sm.stop()
    }
  }
}

/// Only the manager constructs tickets, always with a process-owned subject.
fn borrow(ticket: Subject(Nil)) -> Borrower {
  let owner = process.subject_owner(ticket) |> result.lazy_unwrap(process.self)
  Borrower(ticket, owner, process.monitor(owner))
}

/// A timeout can race the grant, so cancellation checks both lists.
fn drop_users(data: Data, matches: fn(Borrower) -> Bool) -> Data {
  let retain = fn(user) {
    // Cancellation removes the monitor even if the start has not finished.
    case matches(user) {
      True -> {
        process.demonitor_process(user.watch)
        False
      }
      False -> True
    }
  }
  let slots =
    list.map(data.slots, fn(slot) {
      Slot(..slot, users: list.filter(slot.users, retain))
    })
  Data(
    ..data,
    slots:,
    waiters: list.filter(data.waiters, fn(w) { retain(w.borrower) }),
  )
}

/// A stopped root remains a candidate for bare-name searches.
fn peek_slot(found: Result(Slot, Nil)) -> Peeked {
  case found {
    Ok(Slot(identity:, status: Running(client:, ..), ..)) ->
      Peeked(Some(identity), Some(client))
    Ok(slot) -> Peeked(Some(slot.identity), None)
    Error(Nil) -> Peeked(None, None)
  }
}

fn lookup(data: Data, identity: Identity) -> Result(Slot, Nil) {
  list.find(data.slots, fn(slot) { resolve.same(slot.identity, identity) })
}

/// Most recent first, including a fresh start before its first grant.
fn touch(data: Data, slot: Slot) -> Data {
  let rest =
    list.filter(data.slots, fn(other) {
      !resolve.same(other.identity, slot.identity)
    })
  Data(..data, slots: [slot, ..rest])
}

/// Reconsider blocked callers in arrival order without blocking the manager.
fn drain(data: Data) -> Data {
  list.fold(list.reverse(data.waiters), Data(..data, waiters: []), dispatch)
}

/// A changed dependency stamp must wait for the old users of that root,
/// even when another slot is free. Two keepers must never prepare one root.
fn dispatch(data: Data, w: Waiter) -> Data {
  // An evicted root can be requested again through a different slot before
  // its keeper has released the shared scratch directory.
  case list.any(data.retiring, fn(pair) { resolve.same(pair.0, w.identity) }) {
    True -> queue(data, w)
    False -> dispatch_available(data, w)
  }
}

/// Only callers with matching dependency inputs can share a running client.
fn dispatch_available(data: Data, w: Waiter) -> Data {
  case lookup(data, w.identity) {
    Ok(Slot(status: Running(client:, stamp:, ..), ..) as slot)
      if stamp == w.stamp
    -> grant(data, slot, w, client, query.Warm)
    Ok(Slot(status: Starting(..), ..)) -> queue(data, w)
    Ok(Slot(users: [_, ..], ..)) -> queue(data, w)
    Ok(slot) -> begin(data, w, Some(slot), slot.opened)
    Error(Nil) -> allocate(data, w)
  }
}

/// Reuse dead slots before replacing the least recently used idle server.
fn allocate(data: Data, w: Waiter) -> Data {
  let oldest = list.reverse(data.slots)
  let idle = fn(slot) {
    case slot {
      Slot(status: Running(..), users: [], ..) -> True
      _ -> False
    }
  }

  // Prefer free capacity to evicting even an idle server.
  case
    list.find(oldest, fn(slot) { slot.status == Dormant }),
    list.length(oldest) < data.capacity
  {
    Ok(dead), _ -> begin(data, w, Some(dead), [])
    Error(Nil), True -> begin(data, w, None, [])
    Error(Nil), False ->
      case list.find(oldest, idle) {
        Ok(slot) -> begin(data, w, Some(slot), [])
        Error(Nil) -> queue(data, w)
      }
  }
}

fn queue(data: Data, w: Waiter) -> Data {
  Data(..data, waiters: [w, ..data.waiters])
}

/// Register the borrow in the same manager event as the reply.
fn grant(
  data: Data,
  slot: Slot,
  w: Waiter,
  client: lsp.Client,
  warmth: Warmth,
) -> Data {
  process.send(w.reply, Ok(Granted(client:, warmth:)))
  touch(data, Slot(..slot, users: [w.borrower, ..slot.users]))
}

/// The replacement keeper waits for this pid before preparing dependencies.
fn release(status: Status) -> Option(Pid) {
  // A dormant slot retains paths but owns no process.
  case status {
    Dormant -> None
    Running(keeper:, ..) | Starting(keeper:) -> {
      process.send(keeper.subject, Release)
      Some(keeper.pid)
    }
  }
}

/// The new keeper inherits open paths only on a restart of the same root.
fn begin(
  data: Data,
  w: Waiter,
  victim: Option(Slot),
  reopen: List(String),
) -> Data {
  let previous = option.then(victim, fn(slot) { release(slot.status) })
  let slots = list.filter(data.slots, fn(slot) { Some(slot) != victim })

  // Retain the old identity independently of the slot until its DOWN.
  let retiring = case victim, previous {
    Some(old), Some(pid) -> [#(old.identity, pid), ..data.retiring]
    _, _ -> data.retiring
  }

  let data = Data(..data, slots:, retiring:)

  // A failed spawn owns no slot and must not strand the caller.
  case start_keeper(data.config, data.self, w.identity, previous, reopen) {
    Ok(keeper) -> {
      process.monitor(keeper.pid)
      touch(queue(data, w), Slot(w.identity, Starting(keeper), reopen, []))
    }
    Error(reason) -> {
      process.demonitor_process(w.borrower.watch)
      process.send(w.reply, Error(query.NoServer(reason:)))
      data
    }
  }
}

/// Match by keeper pid, never by root: stale exits from eviction must not
/// clear a replacement. A prepared server may have refreshed its own stamp.
fn settle_start(
  data: Data,
  pid: Pid,
  outcome: Result(Started, QueryError),
) -> Data {
  let slot =
    list.find(data.slots, fn(slot) {
      case slot.status {
        Dormant -> False
        Starting(k) | Running(k, _, _) -> k.pid == pid
      }
    })

  // A failed or dead server leaves the reopen list but no active pins.
  case slot {
    Error(Nil) -> data
    Ok(Slot(status: Starting(k), ..) as slot) -> {
      let #(joined, rest) =
        list.partition(data.waiters, fn(w) {
          resolve.same(w.identity, slot.identity)
        })
      let data = Data(..data, waiters: rest)
      finish_start(data, slot, k, joined, outcome)
    }
    Ok(slot) -> {
      list.each(slot.users, fn(user) { process.demonitor_process(user.watch) })
      replace(data, Slot(..slot, status: Dormant, users: []))
    }
  }
}

/// Completion order must not replace the most recently requested root.
fn replace(data: Data, slot: Slot) -> Data {
  Data(
    ..data,
    slots: list.map(data.slots, fn(old) {
      case resolve.same(old.identity, slot.identity) {
        True -> slot
        False -> old
      }
    }),
  )
}

/// Coalesced callers all paid for the same start and observe its readiness.
fn finish_start(
  data: Data,
  slot: Slot,
  keeper: Keeper,
  joined: List(Waiter),
  outcome: Result(Started, QueryError),
) -> Data {
  // Transfer all waiting monitors to the slot or release them on failure.
  case outcome {
    Ok(Started(client:, stamp:)) -> {
      let users =
        list.map(joined, fn(w) {
          process.send(
            w.reply,
            Ok(Granted(client, query.Started(server: slot.identity.server.name))),
          )
          w.borrower
        })
      replace(
        data,
        Slot(..slot, status: Running(keeper, client, stamp), users:),
      )
    }
    Error(reason) -> {
      list.each(joined, fn(w) {
        process.demonitor_process(w.borrower.watch)
        process.send(w.reply, Error(reason))
      })
      replace(data, Slot(..slot, status: Dormant))
    }
  }
}

// --- the keeper --------------------------------------------------------------

// Spawns the keeper for one server start. The keeper is `unlinked` from
// the manager: it learns of the manager's death through its monitor and
// stops its server gracefully, which a crash propagated along a link could
// cut short. The state machine starts in `AwaitingPrevious` when an
// evicted server's keeper is still stopping, and `Beginning` otherwise;
// `sm.continuing(Begin)` queues the first message for itself so the start
// happens in the keeper's own handler, never in the manager's.
/// Coordinates the start keeper result while preserving this module’s validation boundary.
fn start_keeper(
  config: Config,
  manager: Subject(Msg),
  identity: Identity,
  previous: Option(Pid),
  reopen: List(String),
) -> Result(Keeper, String) {
  let manager_pid = process.self()
  sm.new_with_initialiser(1000, fn(commands) {
    let manager_watch = process.monitor(manager_pid)
    let selector =
      process.new_selector()
      |> process.select(commands)
      |> process.select_specific_monitor(manager_watch, fn(_down) {
        ManagerDown
      })

    // start_keeper handles the the selected value outcomes here before continuing.
    let #(phase, selector) = case previous {
      Some(pid) -> #(
        AwaitingPrevious,
        process.select_specific_monitor(selector, process.monitor(pid), fn(_) {
          PreviousGone
        }),
      )
      None -> #(Beginning, selector)
    }

    let keeping =
      Keeping(config:, identity:, reopen:, manager:, commands:, manager_watch:)
    sm.initialised(phase, keeping)
    |> sm.selecting(selector)
    |> sm.returning(commands)
    |> sm.continuing(Begin)
    |> Ok
  })
  |> sm.on_event(keep_server)
  |> sm.unlinked
  |> sm.start
  |> result.map(fn(started) { Keeper(pid: started.pid, subject: started.data) })
  |> result.map_error(fn(error) {
    "the language server's keeper would not start: " <> string.inspect(error)
  })
}

// The keeper's handler, one arm per cell of the keeper's transition table.
// The arms marked unreachable are listed rather than collapsed into a
// wildcard, so a future message or phase must be placed deliberately.
/// Coordinates the keep server result while preserving this module’s validation boundary.
fn keep_server(
  phase: KeeperPhase,
  keeping: Keeping,
  msg: KeeperMsg,
) -> sm.Next(KeeperPhase, Keeping, KeeperMsg) {
  case phase, msg {
    // The previous server gets a bounded while to stop; past it the start
    // goes ahead and the lease cap is what refuses an overlap.
    AwaitingPrevious, Begin ->
      sm.keep(keeping)
      |> sm.with_state_timeout(
        after: keeping.config.timing.previous_ms,
        sending: PreviousGone,
      )
    AwaitingPrevious, PreviousGone ->
      sm.transition(to: Beginning, data: keeping) |> sm.then_handle(Begin)
    AwaitingPrevious, Release | Beginning, Release ->
      sm.keep(keeping) |> sm.postpone
    AwaitingPrevious, ManagerDown | Beginning, ManagerDown -> sm.stop()

    Beginning, Begin -> started(keeping, begin_server(keeping))

    // Unreachable: the previous keeper's monitor belongs to
    // `AwaitingPrevious`, and no client exists before `Holding`.
    Beginning, PreviousGone
    | AwaitingPrevious, ClientDown
    | Beginning, ClientDown
    -> sm.keep(keeping)

    Holding(client:), Release | Holding(client:), ManagerDown -> {
      let _report = lsp.stop(client, keeping.config.timing.stop_grace_ms)
      sm.stop()
    }

    // The client died: its server exited or its transport faulted. The
    // keeper's exit is how the manager learns it.
    Holding(_), ClientDown -> sm.stop()
    Holding(_), Begin | Holding(_), PreviousGone -> sm.keep(keeping)
  }
}

// Reports the start and moves to holding the client, now watched.
/// Coordinates the started result while preserving this module’s validation boundary.
fn started(
  keeping: Keeping,
  outcome: Result(Started, String),
) -> sm.Next(KeeperPhase, Keeping, KeeperMsg) {
  process.send(keeping.manager, KeeperReady(keeper: process.self(), outcome:))

  // started handles the outcome outcomes here before continuing.
  case outcome {
    Error(_reason) -> sm.stop()
    Ok(Started(client:, stamp: _)) -> {
      let selector =
        process.new_selector()
        |> process.select(keeping.commands)
        |> process.select_specific_monitor(keeping.manager_watch, fn(_) {
          ManagerDown
        })
        |> process.select_specific_monitor(
          process.monitor(lsp.pid(client)),
          fn(_) { ClientDown },
        )
      sm.transition(to: Holding(client:), data: keeping)
      |> sm.with_selector(selector)
    }
  }
}

// The start itself: the backend's transport (the probe runs in there),
// the client's handshake, then the documents the dead server held.
/// Coordinates the begin server result while preserving this module’s validation boundary.
fn begin_server(keeping: Keeping) -> Result(Started, String) {
  let identity = keeping.identity
  let config = keeping.config
  use transport <- result.try(config.backend.connect(identity))
  let options =
    lsp.Options(
      ..lsp.options(
        server: identity.server.name,
        root: identity.root,
        language_id: identity.server.language_id,
      ),
      initialize_ms: config.timing.start_ms,
      request_ms: config.timing.request_ms,
    )
  use client <- result.try(
    lsp.start(transport, options) |> result.map_error(start_error_text),
  )

  // A restart re-sends what the dead server held, read now. A document
  // that has vanished is simply not re-opened.
  let reopened =
    list.filter_map(keeping.reopen, fn(path) {
      resolve.read_text(path)
      |> result.map(lsp.Change(path:, text: _))
      |> result.replace_error(Nil)
    })

  // begin_server handles the the selected value outcomes here before continuing.
  let _ = case reopened {
    [] -> Ok(Nil)
    ops -> lsp.sync(client, ops)
  }

  // begin_server handles the the selected value outcomes here before continuing.
  case
    dependency_stamp(
      config.workspace,
      config.backend.protected,
      config.backend.metadata_roots,
      identity,
    )
  {
    Ok(stamp) -> Ok(Started(client:, stamp:))
    Error(reason) -> {
      let _report = lsp.stop(client, config.timing.stop_grace_ms)
      Error(reason)
    }
  }
}

// Reuse requires the dependency inputs to match the prepared start.
// Profiles without automatic setup keep the previous no-read behavior.
/// Coordinates the dependency stamp result while preserving this module’s validation boundary.
fn dependency_stamp(
  workspace: String,
  protected: List(String),
  metadata_roots: List(String),
  identity: Identity,
) -> Result(String, String) {
  case identity.server.preparation {
    profile.AlreadyPrepared -> Ok("")
    profile.GleamDependencies ->
      dependency_state.fingerprint(
        workspace,
        protected,
        metadata_roots,
        identity.root,
      )
  }
}

/// Coordinates the start error text result while preserving this module’s validation boundary.
fn start_error_text(error: lsp.StartError) -> String {
  case error {
    lsp.BadRoot(root:) -> "the project root " <> root <> " is not absolute"
    lsp.TransportRefused(reason:) -> reason
    lsp.HandshakeFailed(error:) -> handshake_text(error)
    lsp.EncodingUnsupported(encoding:) ->
      "the server chose position encoding "
      <> encoding
      <> ", and only UTF-16 is supported"
  }
}

/// Coordinates the handshake text result while preserving this module’s validation boundary.
fn handshake_text(error: lsp.RequestError) -> String {
  "the server's initialize handshake failed: "
  <> case error {
    lsp.Unavailable(reason:) -> reason
    lsp.TimedOut(after_ms:) ->
      "no answer within " <> int.to_string(after_ms) <> " ms"
    lsp.ServerError(code: _, message:) -> message
    lsp.Malformed(reason:) -> reason
    lsp.Unsupported(feature:) -> lsp.feature_method(feature)
    lsp.InvalidPath(path:) -> path
    lsp.EditRefused(kind:, uri:) -> kind <> " " <> uri
  }
}

// --- the door ----------------------------------------------------------------

/// The door every surface asks through, over this manager. Every closure
/// runs in its caller's process and is bounded by the manager's `Timing`.
///
/// `after_write` never starts a server. An edit's result must not wait
/// out a handshake and a full compile, and an edit in one project must not
/// evict the server another project's queries are using; so a write to a
/// file whose server is not the one running answers `None`, exactly as a
/// file no server owns does, and the next query about it starts the
/// server — which then reads the file from disk as it stands.
///
/// ## Examples
///
/// ```gleam
/// // let door = manager.door(manager)
/// // door.definition(query.SymbolQuery("greet", None, None))
/// ```
///
pub fn door(manager: Manager) -> query.Door {
  query.Door(
    definition: fn(q) {
      use m <- scoped(manager)
      definition(m, q)
    },
    references: fn(q) {
      use m <- scoped(manager)
      references(m, q)
    },
    hover: fn(q) {
      use m <- scoped(manager)
      hover(m, q)
    },
    outline: fn(path) {
      use m <- scoped(manager)
      outline(m, path)
    },
    calls: fn(q, direction) {
      use m <- scoped(manager)
      calls(m, q, direction)
    },
    diagnostics: fn(path) {
      use m <- scoped(manager)
      diagnostics(m, path)
    },
    prepare_rename: fn(q, name) {
      use m <- scoped(manager)
      prepare_rename(m, q, name)
    },
    after_write: fn(path) {
      use m <- scoped(manager)
      after_write(m, path)
    },
  )
}

/// Hold the ticket through all requests, including conversions and errors.
/// If the caller dies instead, its monitor releases the same ticket.
fn scoped(manager: Manager, run: fn(Manager) -> a) -> a {
  let ticket = process.new_subject()
  let answer = run(Manager(..manager, ticket:))
  tell(manager, Done(ticket))
  answer
}

type Session {
  Session(
    manager: Manager,
    client: lsp.Client,
    identity: Identity,
    warmth: Warmth,
  )
}

// A resolved question: the file, the primary position the server is asked at,
// and any coalesced companion positions (such as a same-name constructor).
type Target {
  Target(
    session: Session,
    path: String,
    at: Position,
    companions: List(Position),
  )
}

// Every door query below has the same shape, which is the one to learn
// first: resolve the question to a position (`target`), which acquires the
// server, pulls the disk into it and, on a cold start, waits for its load;
// ask the server inside the caller's process with the manager's deadline;
// then turn each location the server named into a `Site` through the gate.
// `use ... <- result.try(...)` makes each fallible step return its `Error`
// early, so the happy path reads top to bottom.
/// Coordinates the definition result while preserving this module’s validation boundary.
fn definition(
  manager: Manager,
  asked: SymbolQuery,
) -> Result(Served(List(Site)), QueryError) {
  use target <- result.try(target(manager, asked))
  let session = target.session
  use locations <- result.try(
    lsp.definition(session.client, target.path, target.at, request_ms(session))
    |> result.map_error(request_error(session, _)),
  )
  Ok(Served(value: sites(session, locations), warmth: session.warmth))
}

/// Coordinates the references result while preserving this module’s validation boundary.
fn references(
  manager: Manager,
  asked: SymbolQuery,
) -> Result(Served(List(query.Reference)), QueryError) {
  use target <- result.try(target(manager, asked))
  let session = target.session
  use locations <- result.try(target_references(target))

  let named =
    list.map(locations, fn(location) {
      #(location, named_uri(session, location.uri))
    })

  // A container comes from the referenced file's outline, and `gleam lsp`
  // outlines only documents it holds open, so the referencing files are
  // opened first — at most half the client's open bound, so one wide
  // answer cannot evict everything else the server holds. A file past
  // that, or one the server cannot outline, keeps its references with no
  // container rather than losing them. Only admitted files are opened: a
  // file the gate withheld is never read, so never sent into the jail.
  let referencing =
    list.filter_map(named, fn(entry) { admitted(entry.1) })
    |> list.unique
    |> list.take(lsp.max_open_documents / 2)
  use Nil <- result.try(resync(session, referencing))
  let files =
    outlines(session, list.unique(list.map(named, fn(entry) { entry.1 })))
  let found =
    list.map(named, fn(entry) {
      let #(location, named) = entry
      let #(content, symbols) =
        dict.get(files, named.path) |> result.unwrap(#("", None))
      query.Reference(
        site: resolve.site(
          content,
          shown(manager, named.path),
          location.range.start,
        ),
        container: option.then(symbols, resolve.container(
          _,
          location.range.start,
        )),
      )
    })
  Ok(Served(value: found, warmth: session.warmth))
}

// Queries references at the target's primary position and any coalesced companion
// positions (a type and its same-name constructor), deduplicating locations in order.
/// Coordinates the target references result while preserving this module’s validation boundary.
fn target_references(target: Target) -> Result(List(Location), QueryError) {
  let session = target.session
  let positions = [target.at, ..target.companions]
  use batches <- result.try(
    list.try_map(positions, fn(at) {
      lsp.references(session.client, target.path, at, request_ms(session))
      |> result.map_error(request_error(session, _))
    }),
  )

  // target_references handles the batches outcomes here before continuing.
  case batches {
    [single] -> Ok(single)
    many -> Ok(list.unique(list.flatten(many)))
  }
}

// Whether a failed request leaves the server worth asking the next one of
// a batch. A deadline that lapsed, or a server that went away, will lapse
// again for every request after it: a batch that went on asking would
// hold its caller for the batch's length times the deadline.
type Onward {
  KeepAsking
  StopAsking
}

/// Coordinates the onward result while preserving this module’s validation boundary.
fn onward(error: lsp.RequestError) -> Onward {
  case error {
    lsp.TimedOut(..) | lsp.Unavailable(..) | lsp.Unsupported(..) -> StopAsking
    lsp.ServerError(..)
    | lsp.Malformed(..)
    | lsp.InvalidPath(..)
    | lsp.EditRefused(..) -> KeepAsking
  }
}

// Each referenced file read and outlined once, however many references it
// holds, keyed by its gated path. A withheld file has no text and is not
// outlined. The first request that times out stops the outlining, and
// every file after it keeps its references with no container: references
// are worth answering without containers, and a slow server must not cost
// the caller one deadline per file.
/// Coordinates the outlines result while preserving this module’s validation boundary.
fn outlines(
  session: Session,
  files: List(Named),
) -> Dict(String, #(String, Option(protocol.DocumentSymbols))) {
  let #(outlined, _onward) =
    list.fold(files, #(dict.new(), KeepAsking), fn(acc, named) {
      let #(outlined, onward) = acc

      // outlines handles the the selected value outcomes here before continuing.
      let #(symbols, onward) = case named, onward {
        Admitted(path:), KeepAsking -> outline_of(session, path)
        Admitted(_), StopAsking | Withheld(_), _ -> #(None, onward)
      }

      #(
        dict.insert(outlined, named.path, #(named_text(named), symbols)),
        onward,
      )
    })
  outlined
}

/// Coordinates the outline of result while preserving this module’s validation boundary.
fn outline_of(
  session: Session,
  path: String,
) -> #(Option(protocol.DocumentSymbols), Onward) {
  case lsp.document_symbol(session.client, path, request_ms(session)) {
    Ok(symbols) -> #(Some(symbols), KeepAsking)
    Error(error) -> #(None, onward(error))
  }
}

// Hover is the one query whose answer may legitimately be empty. A server
// with nothing to say at a position is `NotFound`, not a failure.
/// Coordinates the hover result while preserving this module’s validation boundary.
fn hover(
  manager: Manager,
  asked: SymbolQuery,
) -> Result(Served(query.Hover), QueryError) {
  use target <- result.try(target(manager, asked))
  let session = target.session
  use answer <- result.try(
    lsp.hover(session.client, target.path, target.at, request_ms(session))
    |> result.map_error(request_error(session, _)),
  )

  // hover handles the answer outcomes here before continuing.
  case answer {
    None -> Error(query.NotFound(query: asked, searched: None))
    Some(found) -> {
      // hover handles the the selected value outcomes here before continuing.
      let at = case found.range {
        Some(span) -> span.start
        None -> target.at
      }

      // A bare name may have resolved to a definition the gate withholds,
      // so the target's text is read through it like any server answer.
      let named = named_path(session, target.path)
      let site = resolve.site(named_text(named), shown(manager, named.path), at)
      Ok(Served(
        value: query.Hover(site:, contents: found.contents),
        warmth: session.warmth,
      ))
    }
  }
}

// The symbols of one file. A path is all it takes, so there is no
// position to resolve and the file is read once for the line text.
/// Coordinates the outline result while preserving this module’s validation boundary.
fn outline(
  manager: Manager,
  path: String,
) -> Result(Served(List(query.SymbolEntry)), QueryError) {
  use #(session, owned) <- result.try(session_for(manager, path))
  use symbols <- result.try(
    lsp.document_symbol(session.client, owned.path, request_ms(session))
    |> result.map_error(request_error(session, _)),
  )
  let content = result.unwrap(resolve.read_text(owned.path), "")
  Ok(Served(
    value: resolve.outline(symbols, content, shown(manager, owned.path)),
    warmth: session.warmth,
  ))
}

// Incoming or outgoing calls of the symbol the question names. The
// server is asked twice, once to prepare the hierarchy item at the
// position and once for the edges of that item.
/// Coordinates the calls result while preserving this module’s validation boundary.
fn calls(
  manager: Manager,
  asked: SymbolQuery,
  direction: query.CallDirection,
) -> Result(Served(List(query.Call)), QueryError) {
  use target <- result.try(target(manager, asked))
  let session = target.session
  let deadline = request_ms(session)
  use items <- result.try(
    lsp.prepare_call_hierarchy(session.client, target.path, target.at, deadline)
    |> result.map_error(request_error(session, _)),
  )
  use item <- result.try(
    list.first(items)
    |> result.replace_error(query.NotFound(query: asked, searched: None)),
  )

  // Each edge is the other end and the file its call sites lie in, which

  // for an outgoing call is the asked symbol's own.
  let asked_edges = case direction {
    query.Incoming ->
      lsp.incoming_calls(session.client, item, deadline)
      |> result.map(
        list.map(_, fn(edge) {
          Edge(
            other: edge.from,
            other_file: named_uri(session, edge.from.uri),
            calls_in: named_uri(session, edge.from.uri),
            ranges: edge.from_ranges,
          )
        }),
      )
    query.Outgoing ->
      lsp.outgoing_calls(session.client, item, deadline)
      |> result.map(
        list.map(_, fn(edge) {
          Edge(
            other: edge.to,
            other_file: named_uri(session, edge.to.uri),
            calls_in: named_uri(session, item.uri),
            ranges: edge.from_ranges,
          )
        }),
      )
  }

  use edges <- result.try(
    asked_edges |> result.map_error(request_error(session, _)),
  )
  let texts =
    texts_for(
      list.flat_map(edges, fn(edge) { [edge.other_file, edge.calls_in] }),
    )
  Ok(Served(
    value: list.map(edges, call_edge(manager, texts, _)),
    warmth: session.warmth,
  ))
}

// One call-hierarchy edge with both of its files through the gate.
type Edge {
  Edge(
    other: protocol.CallHierarchyItem,
    other_file: Named,
    calls_in: Named,
    ranges: List(range.Range),
  )
}

// One edge in the door's form: the other end's name and definition, and
// the call sites, each against the text `texts` holds for its file.
/// Coordinates the call edge result while preserving this module’s validation boundary.
fn call_edge(
  manager: Manager,
  texts: Dict(String, String),
  edge: Edge,
) -> query.Call {
  let text_of = fn(named: Named) {
    dict.get(texts, named.path) |> result.unwrap("")
  }
  query.Call(
    name: edge.other.name,
    site: resolve.site(
      text_of(edge.other_file),
      shown(manager, edge.other_file.path),
      edge.other.selection_range.start,
    ),
    at: list.map(edge.ranges, fn(span) {
      resolve.site(
        text_of(edge.calls_in),
        shown(manager, edge.calls_in.path),
        span.start,
      )
    }),
  )
}

// Diagnostics for one file, or for every document the server holds open.
// Neither waits for readiness: settlement has its own bound, and an
// unsettled answer is honest where an empty query result would not be.
/// Coordinates the diagnostics result while preserving this module’s validation boundary.
fn diagnostics(
  manager: Manager,
  path: Option(String),
) -> Result(Served(Diagnostics), QueryError) {
  case path {
    Some(path) -> {
      use #(session, owned) <- result.try(synced_for(manager, path))
      settled(manager, session, [owned.path])
    }

    // The most recently used package server and its open documents
    // cannot attest to other packages, including owners that failed to start.
    // Keep their publications useful without claiming the workspace is clean.
    None -> {
      use identity <- result.try(option.to_result(
        peek(manager).identity,
        query.NoServer(
          reason: "no language server has been started in this session; "
          <> "name a file to choose one",
        ),
      ))
      use session <- result.try(acquire(manager, identity))
      use Nil <- result.try(resync(session, []))
      use open <- result.try(
        lsp.open_paths(session.client)
        |> result.map_error(request_error(session, _)),
      )
      use served <- result.map(settled(manager, session, open))

      // diagnostics handles the the selected value outcomes here before continuing.
      let seen = case served.value {
        query.Settled(diagnostics:) -> diagnostics
        query.Unsettled(seen:) -> seen
      }

      Served(..served, value: query.Unsettled(seen:))
    }
  }
}

// Settles `paths` and converts what was published. With nothing to
// settle, the stored publications are reported, but never as settled:
// nothing was changed, so nothing proves they are current.
/// Coordinates the settled result while preserving this module’s validation boundary.
fn settled(
  manager: Manager,
  session: Session,
  paths: List(String),
) -> Result(Served(Diagnostics), QueryError) {
  // settled handles the paths outcomes here before continuing.
  case paths {
    [] -> {
      use stored <- result.try(
        lsp.diagnostics(session.client, None)
        |> result.map_error(request_error(session, _)),
      )
      Ok(Served(
        value: query.Unsettled(seen: converted(
          manager,
          session.identity,
          stored,
        )),
        warmth: session.warmth,
      ))
    }
    _ -> {
      use settlement <- result.try(
        lsp.settle(session.client, paths, settle_ms(session))
        |> result.map_error(request_error(session, _)),
      )
      Ok(Served(
        value: from_settlement(manager, session.identity, settlement),
        warmth: session.warmth,
      ))
    }
  }
}

/// Coordinates the from settlement result while preserving this module’s validation boundary.
fn from_settlement(
  manager: Manager,
  identity: Identity,
  settlement: lsp.Settlement,
) -> Diagnostics {
  let found = converted(manager, identity, settlement.published)

  // from_settlement handles the settlement.outcome outcomes here before continuing.
  case settlement.outcome {
    lsp.Settled -> query.Settled(diagnostics: found)
    lsp.DeadlineExpired -> query.Unsettled(seen: found)
  }
}

// A server publishes about whatever paths it likes, so each goes through
// the gate: a withheld file's diagnostics keep their coordinates and the
// server's message, and lose only the line text the harness would have
// read for them.
/// Projects the converted result while preserving this module’s validation boundary.
fn converted(
  manager: Manager,
  identity: Identity,
  published: List(#(String, List(protocol.ServerDiagnostic))),
) -> List(query.Diagnostic) {
  list.flat_map(published, fn(entry) {
    let #(path, found) = entry
    let named = gate(manager, identity, path)
    let content = named_text(named)
    let path_shown = shown(manager, named.path)
    list.map(found, fn(diagnostic) {
      query.Diagnostic(
        site: resolve.site(content, path_shown, diagnostic.range.start),
        severity: diagnostic.severity,
        message: diagnostic.message,
      )
    })
  })
}

// Computes a rename and lands nothing. The answer is the edited text of
// every file the server would touch, which the caller applies or refuses
// whole; one file the gate withholds, or one edit that does not select
// the old identifier, refuses all of it.
/// Builds the prepare rename result while preserving this module’s validation boundary.
fn prepare_rename(
  manager: Manager,
  asked: SymbolQuery,
  new_name: String,
) -> Result(Served(List(query.FileEdit)), QueryError) {
  use target <- result.try(target(manager, asked))
  let session = target.session
  let identifier = symbol_for(session.identity.server, asked.symbol).identifier
  use old <- result.try(renamed_identifier(target, identifier))
  use edit <- result.try(
    lsp.rename(
      session.client,
      target.path,
      target.at,
      new_name,
      request_ms(session),
    )
    |> result.map_error(request_error(session, _)),
  )

  // A URI may appear in more than one entry of the answer; each file is
  // applied once, with every edit that falls in it, against the exact text
  // the server computed them on.
  let grouped =
    list.fold(edit.documents, #([], dict.new()), fn(acc, document) {
      let #(order, edits) = acc

      // prepare_rename handles the the selected value outcomes here before continuing.
      let order = case dict.has_key(edits, document.uri) {
        True -> order
        False -> [document.uri, ..order]
      }

      let held = result.unwrap(dict.get(edits, document.uri), [])
      #(
        order,
        dict.insert(edits, document.uri, list.append(held, document.edits)),
      )
    })
  let #(order, edits) = grouped
  use files <- result.try(
    list.reverse(order)
    |> list.try_map(fn(uri) {
      file_edit(
        manager,
        session,
        uri,
        result.unwrap(dict.get(edits, uri), []),
        old,
      )
    }),
  )
  Ok(Served(value: files, warmth: session.warmth))
}

// The identifier every edit must select. `prepareRename` is asked when
// the server offers it: its refusal is the server's own words, and its
// placeholder, when it gives one, is the name as the server sees it.
/// Coordinates the renamed identifier result while preserving this module’s validation boundary.
fn renamed_identifier(
  target: Target,
  identifier: String,
) -> Result(String, QueryError) {
  let session = target.session
  use capabilities <- result.try(
    lsp.capabilities(session.client)
    |> result.map_error(request_error(session, _)),
  )

  // renamed_identifier handles the protocol.supports(capabilities, protocol.PrepareRenameFeature) outcomes here before continuing.
  case protocol.supports(capabilities, protocol.PrepareRenameFeature) {
    protocol.NotProvided -> Ok(identifier)
    protocol.Provided -> {
      use prepared <- result.try(
        lsp.prepare_rename(
          session.client,
          target.path,
          target.at,
          request_ms(session),
        )
        |> result.map_error(request_error(session, _)),
      )

      // renamed_identifier handles the prepared outcomes here before continuing.
      case prepared {
        protocol.CanRename(range: _, placeholder: Some(placeholder)) ->
          Ok(placeholder)
        protocol.CanRename(range: _, placeholder: None)
        | protocol.CanRenameDefault -> Ok(identifier)
        protocol.CannotRename ->
          Error(query.ServerRefused(
            message: identifier <> " cannot be renamed here",
          ))
      }
    }
  }
}

// One file's share of a rename. The base is the text the server holds for
// an open document — which the pull just made the disk's — and the disk
// otherwise. Every edit must select exactly the old identifier in it, or
// the answer was computed against some other text and is refused whole.
// A file the gate withholds refuses the whole rename before anything is
// read: a rename the model cannot see all of is not one it can land.
/// Coordinates the file edit result while preserving this module’s validation boundary.
fn file_edit(
  manager: Manager,
  session: Session,
  uri: String,
  edits: List(TextEdit),
  old: String,
) -> Result(query.FileEdit, QueryError) {
  // file_edit handles the the selected value outcomes here before continuing.
  use path <- result.try(case named_uri(session, uri) {
    Admitted(path:) -> Ok(path)
    Withheld(path:) ->
      Error(query.ServerRefused(
        message: "the rename would edit "
        <> shown(manager, path)
        <> ", which is outside lsp."
        <> session.identity.server.name
        <> "'s project root "
        <> shown(manager, session.identity.root)
        <> " or protected; nothing was read or changed",
      ))
  })

  // file_edit handles the the selected value outcomes here before continuing.
  let held = case lsp.synced_text(session.client, path) {
    Ok(Some(held)) -> Ok(held)
    Ok(None) | Error(_) -> resolve.read_text(path)
  }

  use base <- result.try(
    held |> result.map_error(fn(reason) { query.Unavailable(reason:) }),
  )
  let refused = fn(fault) {
    query.ServerRefused(
      message: "the rename's edits for "
      <> shown(manager, path)
      <> " do not apply: "
      <> text.describe(fault),
    )
  }
  use Nil <- result.try(
    text.check_selects(base, edits, old) |> result.map_error(refused),
  )
  use edited <- result.try(text.apply(base, edits) |> result.map_error(refused))
  Ok(query.FileEdit(
    path: shown(manager, path),
    base:,
    edited:,
    edits: list.length(edits),
  ))
}

// The post-edit push. It answers `None` unless the path's server is the one
// already running, because an edit must never pay for a start or evict
// another project's server (see `door`).
/// Coordinates the after write result while preserving this module’s validation boundary.
fn after_write(manager: Manager, path: String) -> Option(Diagnostics) {
  // after_write handles the resolve.owner(manager.servers, manager.workspace, path) outcomes here before continuing.
  case resolve.owner(manager.servers, manager.workspace, path) {
    Error(_unowned) -> None
    Ok(owned) -> {
      let peeked =
        ask(manager, waiting: 5000, sending: Pin(
          owned.identity,
          manager.ticket,
          _,
        ))
        |> result.unwrap(Peeked(None, None))

      // after_write handles the peeked.identity, peeked.client outcomes here before continuing.
      case peeked.identity, peeked.client {
        Some(identity), Some(client) ->
          case resolve.same(identity, owned.identity) {
            True -> Some(pushed(manager, identity, client, owned.path))
            False -> None
          }
        Some(_), None | None, Some(_) | None, None -> None
      }
    }
  }
}

// ADR-015 §3's push: the new text, then a bounded wait for settlement. A
// failure is an unsettled block, never a clean one.
/// Coordinates the pushed result while preserving this module’s validation boundary.
fn pushed(
  manager: Manager,
  identity: Identity,
  client: lsp.Client,
  path: String,
) -> Diagnostics {
  let settlement = {
    use content <- result.try(
      resolve.read_text(path) |> result.replace_error(Nil),
    )
    use Nil <- result.try(
      lsp.sync(client, [lsp.Change(path:, text: content)])
      |> result.replace_error(Nil),
    )
    tell(manager, Opened(identity:, paths: [path]))
    lsp.settle(client, [path], manager.timing.settle_ms)
    |> result.replace_error(Nil)
  }

  // pushed handles the settlement outcomes here before continuing.
  case settlement {
    Ok(settlement) -> from_settlement(manager, identity, settlement)
    Error(Nil) -> query.Unsettled(seen: [])
  }
}

// --- resolving the question ----------------------------------------------------

// The server and the file a path-scoped question is about, with the
// server's view of every open document brought up to the disk and the
// file itself opened.
/// Coordinates the session for result while preserving this module’s validation boundary.
fn session_for(
  manager: Manager,
  path: String,
) -> Result(#(Session, Owned), QueryError) {
  use #(session, owned) <- result.try(synced_for(manager, path))
  use Nil <- result.try(readied(session))
  Ok(#(session, owned))
}

// `session_for` without the readiness wait, for diagnostics: settlement
// is bounded by its own rules and deadline, and an unsettled block is an
// honest answer where an empty query result is not.
/// Coordinates the synced for result while preserving this module’s validation boundary.
fn synced_for(
  manager: Manager,
  path: String,
) -> Result(#(Session, Owned), QueryError) {
  use owned <- result.try(owned(manager, path))
  use session <- result.try(acquire(manager, owned.identity))
  use Nil <- result.try(resync(session, [owned.path]))
  Ok(#(session, owned))
}

// The query that paid for a start waits for the load it started: a quiet
// window, since the server may begin reporting only after `initialized`,
// then the end of every token it reported. It follows the pull, so the
// documents the query opened are part of that load. A warm query passes
// at once without asking, so a token a server never ends costs one
// "still loading" answer at start rather than a deadline on every query.
/// Coordinates the readied result while preserving this module’s validation boundary.
fn readied(session: Session) -> Result(Nil, QueryError) {
  // readied handles the session.warmth outcomes here before continuing.
  case session.warmth {
    query.Warm -> Ok(Nil)
    query.Started(..) -> {
      let timing = session.manager.timing
      let readiness =
        lsp.ready(
          session.client,
          quiet_ms: timing.quiet_ms,
          deadline_ms: timing.ready_ms,
        )

      // readied handles the readiness outcomes here before continuing.
      case readiness {
        Ok(lsp.Quiet) -> Ok(Nil)
        Ok(lsp.StillBusy(titles:)) ->
          Error(query.Unavailable(reason: still_loading(titles)))
        Error(error) -> Error(request_error(session, error))
      }
    }
  }
}

// A server still loading at the deadline, worded for the model: what it
// is doing, when there is a title to say, and that asking again is the
// remedy.
/// Coordinates the still loading result while preserving this module’s validation boundary.
fn still_loading(titles: List(String)) -> String {
  // still_loading handles the the selected value outcomes here before continuing.
  let doing = case titles {
    [] -> ""
    _ -> " (" <> string.join(titles, ", ") <> ")"
  }

  "the language server is still loading" <> doing <> "; ask again in a moment"
}

/// Coordinates the owned result while preserving this module’s validation boundary.
fn owned(manager: Manager, path: String) -> Result(Owned, QueryError) {
  use owner <- result.try(
    resolve.owner(manager.servers, manager.workspace, path)
    |> result.map_error(fn(unowned) {
      case unowned {
        resolve.NoOwner(reason:) | resolve.Refused(reason:) ->
          query.NoServer(reason:)
      }
    }),
  )
  use Nil <- result.try(refuse_protected(manager, owner.path))
  Ok(owner)
}

// A question about a file reads it, so the file is judged like any other
// native read: the path is resolved to where it really leads, and a
// protected entry that covers it refuses the question. `resolve.owner`
// places a path under a workspace and finds its server; it does not apply
// the protected list, which `resolve.admit` applies only to the files a
// server itself names.
/// Coordinates the refuse protected result while preserving this module’s validation boundary.
fn refuse_protected(manager: Manager, path: String) -> Result(Nil, QueryError) {
  let filesystem = fs.real_filesystem()
  let real = result.unwrap(fs.resolve_real(filesystem, "/", path), or: path)

  // refuse_protected handles the fs.refuse_protected_read(filesystem, manager.protected, path, real) outcomes here before continuing.
  case fs.refuse_protected_read(filesystem, manager.protected, path, real) {
    Ok(_resolved) -> Ok(Nil)
    Error(fs.ProtectedPath(path:, protected:)) ->
      Error(query.NoServer(reason: fs.protected_read_text(path, protected)))
    Error(fs.ProtectionMisconfigured(path:, protected:)) ->
      Error(query.NoServer(reason: fs.misconfigured_read_text(path, protected)))
    Error(fs.EmptyPath)
    | Error(fs.EscapesWorkspace(_))
    | Error(fs.Unresolvable(..))
    | Error(fs.JailReplaced(..)) -> Ok(Nil)
  }
}

// Turns a question into a position, by the three rules ADR-015 §5 names:
// a line narrows to the first boundary occurrence on it, a path alone to
// the file's outline, and a bare name to a search of the server's root.
//
// How the symbol splits is the owning server's to say (its
// `qualifier_separators`), so it is split only once a server is known:
// after the path's owner is found, or, for a bare name, per server as
// the search visits each one.
/// Coordinates the target result while preserving this module’s validation boundary.
fn target(manager: Manager, asked: SymbolQuery) -> Result(Target, QueryError) {
  case asked.path, asked.line {
    Some(path), Some(line) -> on_line(manager, asked, path, line)
    Some(path), None -> in_outline(manager, asked, path)
    None, Some(_) | None, None -> anywhere(manager, asked)
  }
}

// The model's symbol as `server` spells a qualified name.
fn symbol_for(server: LspServer, written: String) -> Symbol {
  resolve.split_symbol(written, server.qualifier_separators)
}

/// Coordinates the on line result while preserving this module’s validation boundary.
fn on_line(
  manager: Manager,
  asked: SymbolQuery,
  path: String,
  line: Int,
) -> Result(Target, QueryError) {
  use #(session, owned) <- result.try(session_for(manager, path))
  let symbol = symbol_for(session.identity.server, asked.symbol)
  use at <- result.try(
    resolve.read_text(owned.path)
    |> result.replace_error(Nil)
    |> result.try(fn(content) {
      text.symbol_position(content, line, symbol.identifier)
      |> result.replace_error(Nil)
    })
    |> result.replace_error(query.NotFound(query: asked, searched: None)),
  )
  Ok(Target(session:, path: owned.path, at:, companions: []))
}

/// Coordinates the in outline result while preserving this module’s validation boundary.
fn in_outline(
  manager: Manager,
  asked: SymbolQuery,
  path: String,
) -> Result(Target, QueryError) {
  use #(session, owned) <- result.try(session_for(manager, path))
  let server = session.identity.server
  let symbol = symbol_for(server, asked.symbol)
  use symbols <- result.try(
    lsp.document_symbol(session.client, owned.path, request_ms(session))
    |> result.map_error(request_error(session, _)),
  )
  let content = result.unwrap(resolve.read_text(owned.path), "")
  let found =
    resolve.in_file(
      symbols,
      symbol.identifier,
      symbol.qualifier,
      server.module_case,
      root: session.identity.root,
      path: owned.path,
      methods: resolve.method_names(server),
      refine: refine(content, _, symbol.identifier),
    )

  // in_outline handles the found outcomes here before continuing.
  case found {
    [] -> Error(query.NotFound(query: asked, searched: None))
    [resolved] ->
      Ok(Target(
        session:,
        path: owned.path,
        at: resolved.at,
        companions: resolved.companions,
      ))
    many ->
      Error(
        query.Ambiguous(
          candidates: list.map(many, fn(resolved) {
            resolve.site(content, shown(manager, owned.path), resolved.at)
          }),
        ),
      )
  }
}

// One definition a bare name resolved to, at its identifier.
type Definition {
  Definition(path: String, at: Position)
}

/// Coordinates the anywhere result while preserving this module’s validation boundary.
fn anywhere(
  manager: Manager,
  asked: SymbolQuery,
) -> Result(Target, QueryError) {
  use #(identity, hits) <- result.try(searched(manager, asked))
  use session <- result.try(acquire(manager, identity))
  let symbol = symbol_for(identity.server, asked.symbol)

  // The hit files are opened with the pull. `gleam lsp` answers nothing
  // about a document it does not hold open (measured: an empty
  // `definition` for every hit), and the search already bounded them to
  // fewer files than the client keeps open.
  use Nil <- result.try(resync(
    session,
    list.unique(list.map(hits, fn(hit) { hit.path })),
  ))
  use Nil <- result.try(readied(session))
  use found <- result.try(definitions(session, hits, symbol.identifier))

  // The qualifier narrows definitions, never hits: `probe.greet` is
  // written at call sites in files that are not `probe`, and each of them

  // leads to the one definition that is.
  let found = case symbol.qualifier {
    None -> found
    Some(qualifier) ->
      list.filter(found, fn(definition) {
        resolve.satisfies(
          identity.root,
          definition.path,
          qualifier,
          identity.server.module_case,
        )
      })
  }

  // anywhere handles the found outcomes here before continuing.
  case found {
    [] ->
      Error(query.NotFound(
        query: asked,
        searched: Some(searched_root(identity)),
      ))
    [one] -> Ok(Target(session:, path: one.path, at: one.at, companions: []))
    many -> coalesce_in_file(manager, session, asked, many)
  }
}

// When every search-hit definition lands in the same file, consult that file's
// outline so a type and its same-name constructor coalesce into one Target.
/// Coordinates the coalesce in file result while preserving this module’s validation boundary.
fn coalesce_in_file(
  manager: Manager,
  session: Session,
  asked: SymbolQuery,
  many: List(Definition),
) -> Result(Target, QueryError) {
  let ambiguous = fn() {
    Error(
      query.Ambiguous(
        candidates: list.map(many, fn(definition) {
          let named = named_path(session, definition.path)
          resolve.site(
            named_text(named),
            shown(manager, named.path),
            definition.at,
          )
        }),
      ),
    )
  }

  // coalesce_in_file handles the list.unique(list.map(many, fn(definition) outcomes here before continuing.
  case list.unique(list.map(many, fn(definition) { definition.path })) {
    [one_path] -> {
      let server = session.identity.server
      let symbol = symbol_for(server, asked.symbol)
      let named = named_path(session, one_path)
      let content = named_text(named)
      let resolved =
        lsp.document_symbol(session.client, one_path, request_ms(session))
        |> result.replace_error(Nil)
        |> result.try(fn(symbols) {
          let items =
            resolve.in_file(
              symbols,
              symbol.identifier,
              symbol.qualifier,
              server.module_case,
              root: session.identity.root,
              path: one_path,
              methods: resolve.method_names(server),
              refine: refine(content, _, symbol.identifier),
            )

          // coalesce_in_file handles the items outcomes here before continuing.
          case items {
            [only] -> {
              let positions = [only.at, ..only.companions]
              let all_coalesced =
                list.all(many, fn(d) { list.contains(positions, d.at) })
              let top_level_hit =
                only.name == symbol.identifier
                && list.any(many, fn(d) { d.at == only.at })

              // coalesce_in_file handles the all_coalesced || top_level_hit outcomes here before continuing.
              case all_coalesced || top_level_hit {
                True -> Ok(only)
                False -> Error(Nil)
              }
            }
            _ -> Error(Nil)
          }
        })

      // coalesce_in_file handles the resolved outcomes here before continuing.
      case resolved {
        Ok(only) ->
          Ok(Target(
            session:,
            path: one_path,
            at: only.at,
            companions: only.companions,
          ))
        Error(Nil) -> ambiguous()
      }
    }
    _ -> ambiguous()
  }
}

// Where a bare-name search looked, worded for an empty answer. A bare name
// is searched in the server's root only, so "not found" is a statement
// about that tree, and a model whose question concerned another clone
// reads the mismatch from the root named here.
fn searched_root(identity: Identity) -> String {
  "the " <> identity.server.name <> " server rooted at " <> identity.root
}

// Where to search, and what was found. With a server already chosen, its
// root; with none yet, the whole workspace for each configured server,
// and the hits then say which project the name lives in. Hits in two
// projects are two answers, and the model narrows with a path. Each
// server searches for the identifier its own separators leave, since
// `util::greet` is `greet` to a `::` server and the unsplit
// `util::greet` to a `.` one.
/// Coordinates the searched result while preserving this module’s validation boundary.
fn searched(
  manager: Manager,
  asked: SymbolQuery,
) -> Result(#(Identity, List(Hit)), QueryError) {
  let search = manager.search

  // searched handles the peek(manager).identity outcomes here before continuing.
  case peek(manager).identity {
    Some(identity) -> {
      use hits <- result.try(
        search(Search(
          server: identity.server,
          root: identity.root,
          identifier: symbol_for(identity.server, asked.symbol).identifier,
        ))
        |> result.map_error(fn(reason) { query.Unavailable(reason:) }),
      )
      Ok(#(identity, hits))
    }
    None -> {
      use hits <- result.try(
        list.try_map(manager.servers, fn(server) {
          search(Search(
            server:,
            root: manager.workspace,
            identifier: symbol_for(server, asked.symbol).identifier,
          ))
        })
        |> result.map(list.flatten)
        |> result.map_error(fn(reason) { query.Unavailable(reason:) }),
      )
      by_project(manager, asked, hits)
    }
  }
}

// Groups workspace-wide hits by the project that owns them.
/// Coordinates the by project result while preserving this module’s validation boundary.
fn by_project(
  manager: Manager,
  asked: SymbolQuery,
  hits: List(Hit),
) -> Result(#(Identity, List(Hit)), QueryError) {
  let owned =
    list.filter_map(hits, fn(hit) {
      owned(manager, hit.path)
      |> result.map(fn(owned) {
        #(owned.identity, Hit(path: owned.path, line: hit.line))
      })
      |> result.replace_error(Nil)
    })
  let projects =
    list.fold(owned, [], fn(projects, entry) {
      case
        list.any(projects, fn(known: #(Identity, Hit)) {
          resolve.same(known.0, entry.0)
        })
      {
        True -> projects
        False -> [entry, ..projects]
      }
    })

  // by_project handles the list.reverse(projects) outcomes here before continuing.
  case list.reverse(projects) {
    [] ->
      Error(query.NotFound(
        query: asked,
        searched: Some("the workspace " <> manager.workspace),
      ))
    [#(identity, _first)] ->
      Ok(#(
        identity,
        list.filter_map(owned, fn(entry) {
          case resolve.same(entry.0, identity) {
            True -> Ok(entry.1)
            False -> Error(Nil)
          }
        }),
      ))
    several ->
      Error(
        query.Ambiguous(
          candidates: list.map(several, fn(entry) {
            let hit = entry.1
            let content = result.unwrap(resolve.read_text(hit.path), "")
            let at =
              text.symbol_position(
                content,
                hit.line,
                symbol_for(entry.0.server, asked.symbol).identifier,
              )
              |> result.unwrap(range.Position(line: hit.line - 1, character: 0))
            resolve.site(content, shown(manager, hit.path), at)
          }),
        ),
      )
  }
}

// Asks the server where each hit's occurrence is defined, and keeps the
// distinct definitions. A hit inside a string or a comment resolves to
// nothing and falls out, as does one the server refuses; a server that
// does not offer `definition` at all is answered as such rather than as
// "not found".
//
// A server that stops answering stops the search, and the question is
// answered `Unavailable` rather than with the definitions found so far:
// up to `max_search_hits` requests each waiting out its own deadline
// would hold the caller for many minutes, and a partial answer to a bare
// name would read as the whole of it — a `NotFound`, or a single
// definition taken for the only one.
/// Coordinates the definitions result while preserving this module’s validation boundary.
fn definitions(
  session: Session,
  hits: List(Hit),
  identifier: String,
) -> Result(List(Definition), QueryError) {
  let hits =
    list.map(hits, fn(hit) { #(named_path(session, hit.path), hit.line) })
  let texts = texts_for(list.map(hits, fn(hit) { hit.0 }))
  use found <- result.try(
    list.try_fold(hits, [], fn(found, hit) {
      let #(named, line) = hit
      let content = dict.get(texts, named.path) |> result.unwrap("")

      // A withheld hit has no text, so no position, and is never asked
      // about: the fold passes it by here.
      case text.symbol_position(content, line, identifier) {
        Error(_absent) -> Ok(found)
        Ok(at) -> defined_at(session, named.path, at, found)
      }
    }),
  )

  // Map resolved location URIs to project paths and text content.
  let found = list.reverse(found)
  let files = list.map(found, fn(location) { named_uri(session, location.uri) })
  let texts = texts_for(files)
  list.zip(found, files)
  |> list.map(fn(entry) {
    let #(location, named) = entry
    let content = dict.get(texts, named.path) |> result.unwrap("")
    Definition(
      path: named.path,
      at: refine(content, location.range.start, identifier),
    )
  })
  |> list.unique
  |> Ok
}

// One hit's `definition` request, its locations joining `found`.
/// Coordinates the defined at result while preserving this module’s validation boundary.
fn defined_at(
  session: Session,
  path: String,
  at: Position,
  found: List(Location),
) -> Result(List(Location), QueryError) {
  case lsp.definition(session.client, path, at, request_ms(session)) {
    Ok(locations) -> Ok(list.append(locations, found))
    Error(error) ->
      case onward(error) {
        KeepAsking -> Ok(found)
        StopAsking -> Error(search_cut(session, error))
      }
  }
}

// A bare-name search the server stopped answering, in the door's words.
// An unsupported request keeps its own answer; anything else says the
// search was cut, so the model knows a path-scoped question may still
// get through.
/// Coordinates the search cut result while preserving this module’s validation boundary.
fn search_cut(session: Session, error: lsp.RequestError) -> QueryError {
  case request_error(session, error) {
    query.Unavailable(reason:) ->
      query.Unavailable(
        reason: reason
        <> "; resolving the bare name stopped there, and a question "
        <> "naming the file and line asks the server once",
      )
    other -> other
  }
}

// A server may report a definition at the start of its declaration
// (`pub fn …`) rather than at its name. Asked at that position, the next
// request would be about the keyword; so a position that is not already
// on an occurrence of the identifier moves to the first occurrence on its
// line, when there is one.
/// Coordinates the refine result while preserving this module’s validation boundary.
fn refine(content: String, at: Position, identifier: String) -> Position {
  case text.to_site(content, "", at) {
    Error(_fault) -> at
    Ok(site) ->
      case list.contains(text.occurrences(site.text, identifier), site.column) {
        True -> at
        False ->
          text.symbol_position(content, site.line, identifier)
          |> result.unwrap(at)
      }
  }
}

// --- the caller's side of the manager -------------------------------------------

// The live client for `identity`, starting it if need be. The wait covers
// the previous server's stop, the probe and the handshake; a start that
// overruns it is still in progress, and the next query may find it done.
/// Coordinates the acquire result while preserving this module’s validation boundary.
fn acquire(
  manager: Manager,
  identity: Identity,
) -> Result(Session, QueryError) {
  use stamp <- result.try(
    dependency_stamp(
      manager.workspace,
      manager.protected,
      manager.metadata_roots,
      identity,
    )
    |> result.map_error(fn(reason) {
      query.NoServer(reason: "dependency preparation: " <> reason)
    }),
  )
  let timing = manager.timing

  // acquire handles the the selected value outcomes here before continuing.
  let setup_ms = case identity.server.preparation {
    profile.AlreadyPrepared -> 0
    profile.GleamDependencies -> preparation.timeout_ms + 2000
  }

  let waiting =
    timing.previous_ms + timing.exec_ms * 2 + timing.start_ms + setup_ms + 1000

  // acquire handles the ask(manager, waiting:, sending: Acquire(identity, stamp, manager.ticket, _)) outcomes here before continuing.
  case
    ask(manager, waiting:, sending: Acquire(identity, stamp, manager.ticket, _))
  {
    Ok(Ok(granted)) ->
      Ok(Session(
        manager:,
        client: granted.client,
        identity:,
        warmth: granted.warmth,
      ))
    Ok(Error(error)) -> Error(error)
    Error(call.NoReply) ->
      Error(query.Unavailable(
        reason: "lsp."
        <> identity.server.name
        <> " did not start within "
        <> int.to_string(waiting / 1000)
        <> " s",
      ))
    Error(call.CalleeGone) ->
      Error(query.Unavailable(
        reason: "the session's language-server manager is not running",
      ))
  }
}

// What the manager would answer without starting anything. A manager that
// does not answer is reported as having run nothing.
fn peek(manager: Manager) -> Peeked {
  ask(manager, waiting: 5000, sending: Peek)
  |> result.unwrap(Peeked(identity: None, client: None))
}

// ADR-015 §3's pull: every document the server holds open is re-read, and
// changed or closed to match the disk, before the question is asked; the
// files in `also` are opened with it. One `sync`, so the server sees the
// whole correction before the request that follows it.
/// Coordinates the resync result while preserving this module’s validation boundary.
fn resync(session: Session, also: List(String)) -> Result(Nil, QueryError) {
  use open <- result.try(
    lsp.open_paths(session.client)
    |> result.map_error(request_error(session, _)),
  )
  let pulled = list.filter_map(open, pulled(session, _))

  // The one place a document is opened on the server, so the gate stands
  // here too: whatever a caller passes, a file the gate withholds is
  // never read, never sent into the jail, and never recorded for a
  // restart to re-open.
  let also =
    list.filter_map(also, fn(path) { admitted(named_path(session, path)) })
  let opening =
    list.filter_map(also, fn(path) {
      case list.contains(open, path) {
        True -> Error(Nil)
        False ->
          resolve.read_text(path)
          |> result.map(lsp.Change(path:, text: _))
          |> result.replace_error(Nil)
      }
    })

  // Synchronize document buffers with language server.
  let ops = list.append(pulled, opening)

  // resync handles the the selected value outcomes here before continuing.
  use Nil <- result.try(case ops {
    [] -> Ok(Nil)
    _ ->
      lsp.sync(session.client, ops)
      |> result.map_error(request_error(session, _))
  })

  // resync handles the also outcomes here before continuing.
  case also {
    [] -> Nil
    _ -> tell(session.manager, Opened(identity: session.identity, paths: also))
  }

  Ok(Nil)
}

// One open document against the disk: unchanged is nothing to send, moved
// is a full-text change, and unreadable — deleted, grown past the guard,
// no longer text — is a close, after which the server reads it itself.
/// Coordinates the pulled result while preserving this module’s validation boundary.
fn pulled(session: Session, path: String) -> Result(lsp.DocOp, Nil) {
  // An admitted file can later be replaced by a link. Re-admission precedes
  // this harness read, just as it precedes opening a new server-named file.
  let content =
    admitted(named_path(session, path))
    |> result.try(fn(path) {
      resolve.read_text(path) |> result.replace_error(Nil)
    })

  // pulled handles the content outcomes here before continuing.
  case content {
    Error(_gone) -> Ok(lsp.Close(path:))
    Ok(content) ->
      case lsp.synced_text(session.client, path) {
        Ok(Some(held)) if held == content -> Error(Nil)
        Ok(Some(_moved)) | Ok(None) | Error(_) ->
          Ok(lsp.Change(path:, text: content))
      }
  }
}

// --- conversions -----------------------------------------------------------------

/// Coordinates the sites result while preserving this module’s validation boundary.
fn sites(session: Session, locations: List(Location)) -> List(Site) {
  let files =
    list.map(locations, fn(location) { named_uri(session, location.uri) })
  let texts = texts_for(files)
  list.zip(locations, files)
  |> list.map(fn(entry) {
    let #(location, named) = entry
    resolve.site(
      dict.get(texts, named.path) |> result.unwrap(""),
      shown(session.manager, named.path),
      location.range.start,
    )
  })
}

// --- the gate on what a server names ------------------------------------------

// A path a language server named, judged once, before anything reads it.
// The jail bounds what the server can read, never which paths it can
// emit, and every read below runs in the harness, unjailed; so a path
// out of a server's answer reaches `resolve.read_text` only as
// `Admitted`.
type Named {
  // Its real location is under the server's root and under no protected
  // path. `path` is that real location: the one to read, open and show.
  Admitted(path: String)

  // Anything else: outside the root, protected, unresolvable, or a URI
  // that does not decode. `path` is as the server named it, which is
  // shown with the answer's raw coordinates and never read.
  Withheld(path: String)
}

// The single decision point of the gate. It does not read the file: it
// asks `resolve.admit` for the path's real location and keeps only that
// verdict, so the reads that follow need not repeat the check.
fn gate(manager: Manager, identity: Identity, path: String) -> Named {
  case resolve.admit(root: identity.root, protected: manager.protected, path:) {
    Ok(real) -> Admitted(path: real)
    Error(_reason) -> Withheld(path:)
  }
}

fn named_path(session: Session, path: String) -> Named {
  gate(session.manager, session.identity, path)
}

// A server URI through the gate. Decoding is strict
// (`protocol.uri_to_path`); a URI that does not decode names no file the
// harness can place, and is shown as the server wrote it, which names the
// file better than dropping the answer would.
fn named_uri(session: Session, uri: String) -> Named {
  case protocol.uri_to_path(uri) {
    Ok(path) -> named_path(session, path)
    Error(_undecodable) -> Withheld(path: uri)
  }
}

fn admitted(named: Named) -> Result(String, Nil) {
  case named {
    Admitted(path:) -> Ok(path)
    Withheld(path: _) -> Error(Nil)
  }
}

// The text the door may show for a named file: the file's own when it is
// admitted and readable, and none otherwise.
fn named_text(named: Named) -> String {
  case named {
    Admitted(path:) -> resolve.read_text(path) |> result.unwrap("")
    Withheld(path: _) -> ""
  }
}

// Every named file's text, read once however many sites fall in it, keyed
// by the gated path.
fn texts_for(files: List(Named)) -> Dict(String, String) {
  list.unique(files)
  |> list.map(fn(named) { #(named.path, named_text(named)) })
  |> dict.from_list
}

// A path as the model sees it: relative to the workspace when it is under
// one, in either spelling, and absolute otherwise (`resolve.display`).
fn shown(manager: Manager, path: String) -> String {
  resolve.display(manager.workspaces, path)
}

fn request_ms(session: Session) -> Int {
  session.manager.timing.request_ms
}

fn settle_ms(session: Session) -> Int {
  session.manager.timing.settle_ms
}

// The client's refusal in the door's vocabulary.
/// Coordinates the request error result while preserving this module’s validation boundary.
fn request_error(session: Session, error: lsp.RequestError) -> QueryError {
  case error {
    lsp.Unsupported(feature:) ->
      query.Unsupported(
        server: session.identity.server.name,
        request: lsp.feature_method(feature),
      )
    lsp.ServerError(code: _, message:) -> query.ServerRefused(message:)
    lsp.TimedOut(after_ms:) ->
      query.Unavailable(
        reason: "lsp."
        <> session.identity.server.name
        <> " did not answer within "
        <> int.to_string(after_ms)
        <> " ms",
      )
    lsp.Unavailable(reason:) -> query.Unavailable(reason:)
    lsp.Malformed(reason:) ->
      query.Unavailable(reason: "the server's answer was malformed: " <> reason)
    lsp.InvalidPath(path:) -> query.NoServer(reason: path <> " has no file URI")
    lsp.EditRefused(kind:, uri:) ->
      query.ServerRefused(
        message: "the rename would "
        <> kind
        <> " "
        <> uri
        <> ", and only text edits can be landed",
      )
  }
}

// --- the production backend ------------------------------------------------

/// What the jailed backend needs from the session: where the server runs,
/// what the session grants, the enforcement it demands, and the broker
/// seams a clearance goes through.
pub type Jailed {
  Jailed(
    /// The session's workspace root.
    workspace: String,
    /// The session's base policy (the one `bash` clears under).
    session_base: SandboxPolicy,
    /// The session's enforcement demand, `settings.demand` — the same one
    /// `bash` uses. The server, its probe and every search clear under it.
    demand: exec.EnforcementDemand,
    /// Code mode's located toolchain, which is the `gleam` a bare `gleam`
    /// command means (`jail.locate`).
    toolchain: Option(Toolchain),
    /// The daemon's own `HOME` and cache directory, which expand a
    /// table's `~/` and `<cache>/` roots.
    places: Places,
    /// The daemon's environment, read for `PATH` and the configured names.
    reading: fn(String) -> Result(String, Nil),
    /// Clears and dispatches one call: `tool.broker_runner` in production.
    run: fn(CallSpec, Subject(CallEvent)) -> Result(RunningCall, broker.Refusal),
    /// Aborts one step of the language servers' operation:
    /// `broker.abort_step(broker, op_id, step_id: _)` in production.
    abort_step: fn(String) -> Nil,
    /// The session's helper-lease counter.
    leases: leases.Leases,
    /// The language servers' attribution operation (`jail.operation`).
    op_id: OpId,
    /// The session's clock, for budget deadlines.
    clock: Clock,
    /// The probe's and each search's bound.
    exec_ms: Int,
  )
}

/// The production backend: every server and every search runs in the jail
/// under the session's demand, and a server starts only after the probe
/// proves the jail enforced what was demanded.
///
/// ## Examples
///
/// ```gleam
/// // manager.jailed(manager.Jailed(workspace:, session_base:, demand:
/// //   settings.demand, run: tool.broker_runner(broker:, waiting:
/// //   jail.clearance_wait_ms), ..))
/// ```
///
pub fn jailed(jailed: Jailed) -> Backend {
  Backend(
    connect: connect_jailed(jailed, _),
    search: search_jailed(jailed, _),
    protected: jailed.session_base.protected,
    metadata_roots: list.unique(list.append(
      jailed.session_base.readable_roots,
      jailed.session_base.writable_roots,
    )),
  )
}

/// The command the enforcement probe runs: the jail's own shell, exiting
/// at once. `/bin/sh` is what every jailed command already runs under
/// (`client/serve.shell_path`), and the helper's system view binds `/bin`
/// on every Linux layout; a server's own `--version` flag is not
/// universal, and a probe must not depend on the thing it vets.
pub const probe_argv = ["/bin/sh", "-c", "exit 0"]

/// Builds one server's jail, proves enforcement with the probe, and
/// answers the transport the client is started over.
///
/// ## Examples
///
/// ```gleam
/// // manager.connect_jailed(jailed, Identity(gleam, "/work/app"))
/// // -> Ok(transport.ChannelTransport(..))
/// ```
///
pub fn connect_jailed(
  jailed: Jailed,
  identity: Identity,
) -> Result(Transport, String) {
  // Resolve Apple's shim on the host before either the finite downloader or
  // offline server shells out to Git. PATH does not enlarge filesystem reach.
  let git = host_git.program()
  let reading = jailed.reading
  let jailed =
    Jailed(..jailed, reading: fn(name) {
      use value <- result.map(reading(name))

      // connect_jailed handles the name outcomes here before continuing.
      case name {
        "PATH" -> host_git.tool_path(value, git)
        _ -> value
      }
    })
  use built <- result.try(jail_for(jailed, identity.server, identity.root))
  let #(now, _clock) = clock.read(jailed.clock)
  use Nil <- result.try(probe(
    jailed.run,
    built,
    jailed.demand,
    jailed.op_id,
    now_ms: now,
    waiting: jailed.exec_ms,
  ))

  use Nil <- result.try(prepare_dependencies(jailed, identity, built))
  let #(now, _clock) = clock.read(jailed.clock)

  // The probe proved the lease's demand. Preparation had a separate finite
  // policy, and cannot carry its network authority into this lease.
  let spec =
    jail.call_spec(built, jailed.op_id, now_ms: now, demand: jailed.demand)
  let abort_step = jailed.abort_step
  let step_id = built.step_id
  Ok(
    jail.transport(jail.Launch(
      run: jailed.run,
      abort: fn() { abort_step(step_id) },
      leases: jailed.leases,
      spec:,
      scratch: built.scratch,
      timing: jail.default_timing(),
    )),
  )
}

// An older profile never gains network authority merely because the
// harness was upgraded. Only the recipe approved at installation runs.
/// Builds the prepare dependencies result while preserving this module’s validation boundary.
fn prepare_dependencies(
  jailed: Jailed,
  identity: Identity,
  built: jail.Jail,
) -> Result(Nil, String) {
  // prepare_dependencies handles the identity.server.preparation outcomes here before continuing.
  case identity.server.preparation {
    profile.AlreadyPrepared -> Ok(Nil)
    profile.GleamDependencies -> {
      let #(now, _clock) = clock.read(jailed.clock)
      let prepared = {
        use Nil <- result.try(preparation.run(
          built,
          jailed.run,
          jailed.op_id,
          jailed.demand,
          now_ms: now,
        ))
        dependency_state.verify(
          jailed.workspace,
          jailed.session_base.protected,
          list.append(
            jailed.session_base.readable_roots,
            jailed.session_base.writable_roots,
          ),
          identity.root,
        )
      }
      prepared
      |> result.map_error(fn(reason) {
        "lsp."
        <> identity.server.name
        <> " was not started: dependency preparation for "
        <> identity.root
        <> " failed. "
        <> reason
        <> ". Fix the dependency, registry, or setup-policy error before retrying; waiting on the offline server cannot finish a download."
      })
    }
  }
}

// Locates the executable, composes the jail, judges the real paths of the
// spellings a link could redirect, and makes the directories the jail
// binds that may not exist yet. This is where a jail's impure
// preparation lives, and the private caches belong with it rather than at
// boot: the probe, a search and the server all clear through here, so a
// directory made here exists before any policy that binds it is cleared,
// and a server nobody queries costs no directory, which is ADR-015 §1's
// laziness kept. The scratch directory's `tmp` is made for the same reason;
// the relay makes it only for the server itself.
/// Coordinates the jail for result while preserving this module’s validation boundary.
fn jail_for(
  jailed: Jailed,
  server: LspServer,
  root: String,
) -> Result(jail.Jail, String) {
  use executable <- result.try(jail.locate(server, jailed.toolchain))
  let placement =
    jail.Placement(
      server:,
      root:,
      workspace: jailed.workspace,
      executable:,
      places: jailed.places,
    )
  use built <- result.try(jail.policy_for(
    placement,
    jailed.session_base,
    reading: jailed.reading,
  ))

  // The policy was built from spellings; the helper will bind them by
  // following whatever links they pass through. Two of those spellings
  // lie where a link could be planted — the executable's directory under
  // a path the server writes, and a private cache — so their real paths
  // are judged here, from the disk, before anything is made or cleared.
  use Nil <- result.try(jail.directory_unlinked(
    server.name,
    executable,
    built.requirements.writable_roots,
  ))
  use Nil <- result.try(jail.caches_unlinked(server, jailed.places))
  use Nil <- result.try(
    simplifile.create_directory_all(built.scratch <> "/tmp")
    |> result.map_error(fn(error) {
      "the language server's scratch directory could not be made: "
      <> simplifile.describe_error(error)
    }),
  )

  // `mkdir -p` over a directory that already exists is a no-op, so a cache
  // a previous start filled is kept, and warm.
  use Nil <- result.try(
    list.try_each(built.caches, fn(cache) {
      simplifile.create_directory_all(cache)
      |> result.map_error(fn(error) {
        "lsp."
        <> server.name
        <> "'s private cache "
        <> cache
        <> " could not be made: "
        <> simplifile.describe_error(error)
      })
    }),
  )

  // Judged again now the directories exist: the first read proved no
  // link would be followed to make them, and this one proves the
  // directories the helper is about to bind are the ones Loom made.
  use Nil <- result.try(jail.caches_unlinked(server, jailed.places))
  Ok(built)
}

/// Clears `probe_argv` under exactly the server's policy and `demand`, and
/// answers `Ok` only if it exited cleanly under that demand.
///
/// Under `PlatformEnforcement` a helper that could not apply a layer
/// settles the probe as `DegradedExecution` or `DegradedHelper`, and the
/// refusal names the layers it skipped. Under `BestEffort` the helper
/// reports but never refuses, so whatever runs is accepted — which is what
/// that demand means. The probe has its own step (`<step>/probe`), so it
/// never counts against the lease's one outstanding execution.
///
/// ## Examples
///
/// ```gleam
/// // manager.probe(run, built, exec.PlatformEnforcement, op, now_ms: 0, waiting: 10_000)
/// // -> Error("… could not enforce … (skip:cgroup)")
/// ```
///
pub fn probe(
  run: fn(CallSpec, Subject(CallEvent)) -> Result(RunningCall, broker.Refusal),
  built: jail.Jail,
  demand: exec.EnforcementDemand,
  op_id: OpId,
  now_ms now_ms: Int,
  waiting waiting: Int,
) -> Result(Nil, String) {
  use outcome <- result.try(probe_outcome(
    run,
    built,
    demand,
    op_id,
    now_ms:,
    waiting:,
  ))
  judged(outcome)
}

/// Builds `server`'s jail over `root` exactly as a start would, clears the
/// enforcement probe under it, and answers how the probe settled, before
/// any verdict is drawn from it.
///
/// `probe` is the gate a start passes; this is the same clearance for a
/// caller that has to *say* what the jail enforced rather than only
/// refuse on a degraded one. `loom ext check` prints it, as an install
/// prints its build's jail: an operator proving a profile is entitled to
/// know whether the server it proved was actually confined. The `Error`
/// is a jail that could not be built, or a probe that did not settle.
///
/// ## Examples
///
/// ```gleam
/// // manager.probe_server(jailed, gleam, "/work/app")
/// // -> Ok(broker.CallExited(result: ..))
/// ```
///
pub fn probe_server(
  jailed: Jailed,
  server: LspServer,
  root: String,
) -> Result(broker.CallOutcome, String) {
  use built <- result.try(jail_for(jailed, server, root))
  let #(now, _clock) = clock.read(jailed.clock)
  probe_outcome(
    jailed.run,
    built,
    jailed.demand,
    jailed.op_id,
    now_ms: now,
    waiting: jailed.exec_ms,
  )
}

// The probe's clearance and its settlement, with no verdict: `probe`
// judges it, and `probe_server` hands it to a caller that reports it.
/// Coordinates the probe outcome result while preserving this module’s validation boundary.
fn probe_outcome(
  run: fn(CallSpec, Subject(CallEvent)) -> Result(RunningCall, broker.Refusal),
  built: jail.Jail,
  demand: exec.EnforcementDemand,
  op_id: OpId,
  now_ms now_ms: Int,
  waiting waiting: Int,
) -> Result(broker.CallOutcome, String) {
  let spec =
    broker.CallSpec(
      ..jail.call_spec(built, op_id, now_ms:, demand:),
      step_id: built.step_id <> "/probe",
      argv: probe_argv,
      budget: budget.Budget(max_outstanding: 1, deadline_ms: now_ms + waiting),
    )
  let events = process.new_subject()
  use running <- result.try(
    run(spec, events) |> result.map_error(jail.refusal_text),
  )
  running.stdin(<<>>, True)

  // probe_outcome handles the tool.collect_events(events, waiting:) outcomes here before continuing.
  case tool.collect_events(events, waiting:) {
    Error(Nil) -> {
      running.cancel()
      Error(
        "the language server was not started: its enforcement probe did not "
        <> "settle within "
        <> int.to_string(waiting)
        <> " ms",
      )
    }
    Ok(collected) -> Ok(collected.outcome)
  }
}

// The probe's verdict. Only a clean exit under the demand passes; every
// failure names what went wrong, and a degraded one names the layers the
// helper reported it skipped, which is what an operator has to go and fix.
/// Coordinates the judged result while preserving this module’s validation boundary.
fn judged(outcome: broker.CallOutcome) -> Result(Nil, String) {
  case outcome {
    broker.CallExited(result:) if result.code == 0 -> Ok(Nil)
    broker.CallExited(result:) ->
      Error(
        "the language server was not started: its enforcement probe exited "
        <> "with code "
        <> int.to_string(result.code),
      )
    broker.CallFailed(failure:) ->
      Error(
        "the language server was not started: the jail could not enforce "
        <> "the demanded policy ("
        <> tool.exec_failure_text(failure)
        <> skipped_layers(failure)
        <> ")",
      )
  }
}

/// Coordinates the skipped layers result while preserving this module’s validation boundary.
fn skipped_layers(failure: exec.ExecFailure) -> String {
  case failure {
    exec.DegradedExecution(result:) ->
      case
        list.filter(result.enforcement, string.starts_with(_, exec.skip_prefix))
      {
        [] -> ""
        skipped -> "; skipped " <> string.join(skipped, ", ")
      }
    exec.DegradedHelper(features:) ->
      "; the helper reported " <> string.join(features, " ")
    exec.NotReady
    | exec.HandshakeTimeout
    | exec.HelperBusy
    | exec.RefusedByHelper(..)
    | exec.ChannelFault(..)
    | exec.ChannelClosed(..)
    | exec.ProtocolViolation(..)
    | exec.ProtocolVersionMismatch(..)
    | exec.SendFailed
    | exec.CancelEscalated
    | exec.HeartbeatMissed
    | exec.HelperUnresponsive
    | exec.ExecutionLost(..) -> ""
  }
}

/// How many matching lines one file may contribute to a search, so one
/// file full of calls cannot spend the whole hit budget.
const max_hits_per_file = 4

/// Runs `rg` in the jail — the server's jail with the project read-only,
/// under the session's demand — as a literal whole-word search restricted
/// to the server's extensions, and answers at most `max_search_hits` hits
/// in at most `max_search_files` files.
///
/// ## Examples
///
/// ```gleam
/// // manager.search_jailed(jailed, Search(gleam, "/work/app", "greet"))
/// // -> Ok([Hit("/work/app/src/app.gleam", 3)])
/// ```
///
pub fn search_jailed(
  jailed: Jailed,
  search: Search,
) -> Result(List(Hit), String) {
  let server =
    profile.LspServer(..search.server, project: profile.ProjectReadOnly)
  use built <- result.try(jail_for(jailed, server, search.root))
  let #(now, _clock) = clock.read(jailed.clock)
  let argv =
    list.flatten([
      [
        "rg",
        "--json",
        "--word-regexp",
        "--fixed-strings",
        "--max-count",
        int.to_string(max_hits_per_file),
      ],
      list.flat_map(search.server.extensions, fn(extension) {
        ["--glob", "*" <> extension]
      }),
      ["--", search.identifier, search.root],
    ])

  // The lease's zeros would let a search run and print without bound; a
  // search is a command, so it gets a command's caps. Both are narrower
  // than the lease base's zeros, so composition narrows nothing.
  let requirements =
    policy.SandboxPolicy(
      ..built.requirements,
      limits: policy.Limits(
        ..built.requirements.limits,
        wall_s: int.max(jailed.exec_ms / 1000, 1),
        output_bytes: 4_194_304,
      ),
    )
  let spec =
    broker.CallSpec(
      ..jail.call_spec(built, jailed.op_id, now_ms: now, demand: jailed.demand),
      step_id: built.step_id <> "/search",
      requirements:,
      argv:,
      budget: budget.Budget(
        max_outstanding: 4,
        deadline_ms: now + jailed.exec_ms,
      ),
    )
  let events = process.new_subject()
  use running <- result.try(
    jailed.run(spec, events) |> result.map_error(jail.refusal_text),
  )
  running.stdin(<<>>, True)
  use collected <- result.try(
    tool.collect_events(events, waiting: jailed.exec_ms)
    |> result.map_error(fn(_nil) {
      running.cancel()
      "the symbol search did not settle within its bound"
    }),
  )
  search_result(collected)
}

// Why a bare name could not be searched for when ripgrep is missing, and
// the form of the question that needs no search at all.
const rg_missing =
  "finding a bare name searches the project with ripgrep (rg), "
  <> "which is not installed where the sandbox can run it; give the `path` "
  <> "(and the 1-based `line`) of a file that mentions the symbol, and the "
  <> "language server is asked directly"

// ripgrep exits 0 with matches and 1 without; anything else is its own
// error, which it wrote to stderr. 126 and 127 are the helper's own codes
// for a program it could not resolve or run inside the jail: ripgrep is
// not installed where the jail can see it, which a bare name cannot work
// around but a named file can, so that is what the answer says.
/// Coordinates the search result result while preserving this module’s validation boundary.
fn search_result(collected: tool.Collected) -> Result(List(Hit), String) {
  case collected.outcome {
    broker.CallExited(result:) if result.code == 126 || result.code == 127 ->
      Error(rg_missing)
    broker.CallExited(result:) if result.code == 0 || result.code == 1 ->
      bit_array.to_string(collected.stdout)
      |> result.unwrap("")
      |> grep.parse_matches
      |> list.map(fn(match) { Hit(path: match.path, line: match.line) })
      |> bounded_hits
      |> Ok
    broker.CallExited(result:) ->
      Error(
        "the symbol search failed with code "
        <> int.to_string(result.code)
        <> ": "
        <> string.trim(result.unwrap(bit_array.to_string(collected.stderr), "")),
      )
    broker.CallFailed(failure: exec.RefusedByHelper(code: "spawn_failed", ..)) ->
      Error(rg_missing)
    broker.CallFailed(failure:) ->
      Error("the symbol search failed: " <> tool.exec_failure_text(failure))
  }
}

/// Keeps at most `max_hits_per_file` hits per file, `max_search_files`
/// files and `max_search_hits` hits, in the order found.
///
/// ## Examples
///
/// ```gleam
/// // manager.bounded_hits(hits) |> list.length <= manager.max_search_hits
/// ```
///
pub fn bounded_hits(hits: List(Hit)) -> List(Hit) {
  let #(kept, _counts) =
    list.fold(hits, #([], dict.new()), fn(acc, hit) {
      let #(kept, counts) = acc
      let seen = dict.get(counts, hit.path)

      // bounded_hits handles the the selected value outcomes here before continuing.
      let admitted = case seen {
        Ok(count) -> count < max_hits_per_file
        Error(Nil) -> dict.size(counts) < max_search_files
      }

      // bounded_hits handles the admitted outcomes here before continuing.
      case admitted {
        False -> acc
        True -> #(
          [hit, ..kept],
          dict.insert(counts, hit.path, result.unwrap(seen, 0) + 1),
        )
      }
    })
  list.reverse(kept) |> list.take(max_search_hits)
}

// --- finite semantic observations --------------------------------------------

/// Builds the finite collection door without extending the interactive contract.
///
/// Each collection has a single managed worker and one deadline. Losing the
/// invocation's caller stops that worker, whose pending LSP request is cancelled
/// by the client's owner monitor; the shared language-server lease stays alive.
///
/// ## Examples
///
/// ```gleam
/// // manager.observation_door(manager).collect(request, control)
/// // -> Ok(observation.Batch(..))
/// ```
pub fn observation_door(manager: Manager) -> observation.Door {
  observation.Door(collect: fn(request, control) {
    use scoped_manager <- scoped(manager)
    collect_observation(scoped_manager, request, control)
  })
}

// Text is retained only for admitted files and counts against the same bound as
// the converted facts. It is never the text of a server-withheld location.
type ObservedFile {
  ObservedFile(path: String, content: String, version: Option(Int))
}

type Collection {
  Collection(
    session: Session,
    control: observation.Control,
    initial: lsp.ObservationState,
    aliases: Dict(String, String),
    files: Dict(String, ObservedFile),
    gated: Dict(String, Named),
    symbols: List(observation.Symbol),
    targets: List(observation.Target),
    references: List(observation.Reference),
    requests: Int,
    withheld: Int,
    bytes: Int,
    facts: Int,
    next_symbol: Int,
  )
}

/// Coordinates the collect observation result while preserving this module’s validation boundary.
fn collect_observation(
  manager: Manager,
  request: observation.Request,
  control: observation.Control,
) -> Result(observation.Batch, observation.Error) {
  let started = control.now()
  let deadline =
    int.min(control.deadline_ms, started + observation.max_duration_ms)
  let control = observation.Control(..control, deadline_ms: deadline)
  use Nil <- result.try(observation_scope(request))
  use waiting <- result.try(remaining(control))

  // The deadline owns the entire collection, including acquisition and local
  // sync calls whose existing API has its own reply margin. No per-file bound
  // can multiply the invocation's admitted interval.
  let outcomes =
    weft.new([fn() { observed(manager, request, control, started) }])
    |> weft.deadline(waiting)
    |> weft.cancel_when_exits(process.self())
    |> weft.start

  // collect_observation handles the outcomes outcomes here before continuing.
  case outcomes {
    [weft.Completed(value:, ..)] -> Ok(value)
    [weft.Failed(error:, ..)] -> Error(error)
    [weft.Abandoned(..)] | [weft.NeverStarted(..)] ->
      Error(observation.DeadlineExceeded)
    [weft.Crashed(reason:, ..)] ->
      Error(observation.Changed(
        "the observation worker exited: " <> string.inspect(reason),
      ))
    [weft.DrainProofLost(..)]
    | [weft.CancellationUnconfirmed(..)]
    | []
    | [_, ..] ->
      Error(observation.Changed("the observation worker did not settle"))
  }
}

/// Coordinates the observation scope result while preserving this module’s validation boundary.
fn observation_scope(
  request: observation.Request,
) -> Result(Nil, observation.Error) {
  case
    list.length(request.outlines) <= observation.max_outline_files
    && list.length(request.targets) <= observation.max_targets
    && { request.outlines != [] || request.targets != [] }
  {
    False ->
      Error(observation.InvalidScope(
        "request at most 16 outlines and 32 reference seeds, with at least one source",
      ))
    True ->
      list.try_each(request.targets, fn(asked) {
        case asked.path {
          None ->
            Error(observation.InvalidScope(
              "every reference seed requires an explicit path",
            ))
          Some(_) -> Ok(Nil)
        }
      })
  }
}

/// Coordinates the remaining result while preserving this module’s validation boundary.
fn remaining(control: observation.Control) -> Result(Int, observation.Error) {
  let left = control.deadline_ms - control.now()

  // remaining handles the left > 0 outcomes here before continuing.
  case left > 0 {
    True -> Ok(left)
    False -> Error(observation.DeadlineExceeded)
  }
}

fn observation_query(
  outcome: Result(a, QueryError),
) -> Result(a, observation.Error) {
  result.map_error(outcome, observation.QueryFailed)
}

/// Coordinates the observed result while preserving this module’s validation boundary.
fn observed(
  manager: Manager,
  request: observation.Request,
  control: observation.Control,
  started: Int,
) -> Result(observation.Batch, observation.Error) {
  let paths =
    list.unique(list.append(
      request.outlines,
      list.filter_map(request.targets, fn(asked) {
        option.to_result(asked.path, Nil)
      }),
    ))
  use owned_paths <- result.try(
    list.try_map(paths, fn(path) { owned(manager, path) |> observation_query }),
  )
  use first <- result.try(
    list.first(owned_paths)
    |> result.replace_error(observation.InvalidScope(
      "the observation requires a source file",
    )),
  )

  // An omitted assertion selects the first file's actual configured owner.
  // Every other file must agree before acquisition or source reads begin.
  let request =
    observation.Request(
      ..request,
      server: case request.server {
        "" -> first.identity.server.name
        named -> named
      },
      root: case request.root {
        "" -> first.identity.root
        named -> named
      },
    )
  let root =
    resolve.workspace_real(case filepath.is_absolute(request.root) {
      True -> request.root
      False -> filepath.join(manager.workspace, request.root)
    })
  use Nil <- result.try(
    list.try_each(owned_paths, fn(owned) {
      case
        owned.identity.server.name == request.server
        && owned.identity.root == root
      {
        False ->
          Error(observation.InvalidScope(
            "source "
            <> owned.path
            <> " belongs to configured server "
            <> owned.identity.server.name
            <> " at "
            <> owned.identity.root
            <> "; requested "
            <> request.server
            <> " at "
            <> root
            <> ". Use lsp_sql.plan(outlines, targets) to infer scope; the "
            <> "server name is the configuration key, not the executable.",
          ))
        True ->
          admitted(gate(manager, owned.identity, owned.path))
          |> result.replace_error(observation.InvalidScope(
            "a requested source is protected or outside its server root",
          ))
          |> result.map(fn(_) { Nil })
      }
    }),
  )
  use session <- result.try(
    acquire(manager, first.identity) |> observation_query,
  )

  // Canonicalize paths and verify source file byte sizes.
  let canonical = list.map(owned_paths, fn(owned) { owned.path })
  let path_map = dict.from_list(list.zip(paths, canonical))
  let canonical_outlines =
    list.map(request.outlines, fn(path) {
      dict.get(path_map, path) |> result.unwrap(path)
    })
  use _bytes <- result.try(
    list.try_fold(canonical, 0, fn(bytes, path) {
      // Server startup can outlive the earlier ownership check. Re-admit the
      // captured spelling before the unjailed size preflight reads its text.
      use admitted_path <- result.try(
        admitted(named_path(session, path))
        |> result.replace_error(observation.Changed(
          "a requested source is no longer admitted",
        )),
      )

      // observed handles the the selected value outcomes here before continuing.
      use Nil <- result.try(case admitted_path == path {
        True -> Ok(Nil)
        False -> Error(observation.Changed("a requested source was redirected"))
      })

      use content <- result.try(
        resolve.read_text(admitted_path)
        |> result.replace_error(observation.Changed(
          "a requested source could not be read",
        )),
      )
      let bytes = bytes + string.byte_size(content)

      // observed handles the bytes <= observation.max_fact_bytes outcomes here before continuing.
      case bytes <= observation.max_fact_bytes {
        True -> Ok(bytes)
        False ->
          Error(observation.LimitExceeded("requested source texts exceed 4 MiB"))
      }
    }),
  )
  use Nil <- result.try(resync(session, canonical) |> observation_query)

  // Query server readiness and verify initial document sync.
  use left <- result.try(remaining(control))
  let timing = manager.timing
  use readiness <- result.try(
    lsp.ready(
      session.client,
      quiet_ms: timing.quiet_ms,
      deadline_ms: int.min(left, timing.ready_ms),
    )
    |> result.map_error(fn(error) {
      observation.QueryFailed(request_error(session, error))
    }),
  )

  // observed handles the the selected value outcomes here before continuing.
  use Nil <- result.try(case readiness {
    lsp.Quiet -> Ok(Nil)
    lsp.StillBusy(titles:) ->
      Error(observation.QueryFailed(query.Unavailable(still_loading(titles))))
  })

  use initial <- result.try(observation_state(session, control))
  use Nil <- result.try(quiet_observation(initial))
  use Nil <- result.try(
    list.try_each(canonical, fn(path) {
      list.find(initial.documents, fn(doc) { doc.path == path })
      |> result.replace_error(observation.Changed(
        "a requested source is no longer synced",
      ))
      |> result.map(fn(_) { Nil })
    }),
  )
  let collection =
    Collection(
      session:,
      control:,
      initial:,
      aliases: path_map,
      files: dict.new(),
      gated: dict.new(),
      symbols: [],
      targets: [],
      references: [],
      requests: 0,
      withheld: 0,
      bytes: 0,
      facts: 0,
      next_symbol: 0,
    )
  use collection <- result.try(list.try_fold(canonical, collection, retain_file))
  use collection <- result.try(list.try_fold(
    canonical_outlines,
    collection,
    collect_outline,
  ))
  use collection <- result.try(
    list.try_fold(
      list.index_map(request.targets, fn(asked, index) { #(asked, index) }),
      collection,
      fn(collection, seed) { collect_references(collection, seed.0, seed.1) },
    ),
  )
  use Nil <- result.try(check_observation(collection))
  use _left <- result.try(remaining(control))
  let documents =
    list.map(dict.values(collection.files), fn(file) {
      observation.Document(
        path: file.path,
        digest: digest(file.content),
        version: file.version,
      )
    })
    |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
  Ok(observation.Batch(
    requested: request,
    root:,
    generation: digest(string.inspect(initial.generation)),
    started_ms: started,
    finished_ms: control.now(),
    outlined: canonical_outlines,
    documents:,
    symbols: list.reverse(collection.symbols),
    targets: list.reverse(collection.targets),
    references: list.reverse(collection.references),
    counts: observation.Counts(
      requests: collection.requests,
      withheld: collection.withheld,
      facts: fact_count(collection),
      fact_bytes: collection.bytes,
    ),
  ))
}

/// Coordinates the observation state result while preserving this module’s validation boundary.
fn observation_state(
  session: Session,
  control: observation.Control,
) -> Result(lsp.ObservationState, observation.Error) {
  use left <- result.try(remaining(control))
  lsp.observation_state(session.client, left)
  |> result.map_error(fn(error) {
    observation.QueryFailed(request_error(session, error))
  })
}

/// Coordinates the quiet observation result while preserving this module’s validation boundary.
fn quiet_observation(
  state: lsp.ObservationState,
) -> Result(Nil, observation.Error) {
  case state.failure, state.busy {
    Some(reason), _ -> Error(observation.QueryFailed(query.Unavailable(reason)))
    None, [] -> Ok(Nil)
    None, titles ->
      Error(observation.QueryFailed(query.Unavailable(still_loading(titles))))
  }
}

fn digest(content: String) -> String {
  blob.ref_for(bit_array.from_string(content))
}

/// Coordinates the retain file result while preserving this module’s validation boundary.
fn retain_file(
  collection: Collection,
  path: String,
) -> Result(Collection, observation.Error) {
  // retain_file handles the dict.has_key(collection.files, path) outcomes here before continuing.
  case dict.has_key(collection.files, path) {
    True -> Ok(collection)
    False -> {
      use admitted_path <- result.try(
        admitted(named_path(collection.session, path))
        |> result.replace_error(observation.Changed(
          "an observed file is no longer admitted",
        )),
      )
      use content <- result.try(
        resolve.read_text(admitted_path)
        |> result.replace_error(observation.Changed(
          "an admitted observed file could not be read",
        )),
      )
      let synced =
        list.find(collection.initial.documents, fn(document) {
          document.path == admitted_path
        })

      // retain_file handles the the selected value outcomes here before continuing.
      use version <- result.try(case synced {
        Ok(document) if document.text == content -> Ok(Some(document.version))
        Ok(_) ->
          Error(observation.Changed(
            "the disk text differs from its synced document",
          ))
        Error(Nil) -> Ok(None)
      })

      let file = ObservedFile(path: admitted_path, content:, version:)
      checked_collection(
        Collection(
          ..collection,
          files: dict.insert(collection.files, admitted_path, file),
          facts: collection.facts + 1,
          bytes: collection.bytes
            + string.byte_size(content)
            + string.byte_size(admitted_path)
            + 128,
        ),
      )
    }
  }
}

/// Validates the checked collection result while preserving this module’s validation boundary.
fn checked_collection(
  collection: Collection,
) -> Result(Collection, observation.Error) {
  case
    fact_count(collection) <= observation.max_facts
    && collection.bytes <= observation.max_fact_bytes
  {
    True -> Ok(collection)
    False ->
      Error(observation.LimitExceeded(
        "the complete observation exceeded 10000 facts or 4 MiB",
      ))
  }
}

fn fact_count(collection: Collection) -> Int {
  collection.facts
}

/// Coordinates the request slot result while preserving this module’s validation boundary.
fn request_slot(
  collection: Collection,
) -> Result(#(Collection, Int), observation.Error) {
  use left <- result.try(remaining(collection.control))

  // request_slot handles the collection.requests < observation.max_requests outcomes here before continuing.
  case collection.requests < observation.max_requests {
    False ->
      Error(observation.LimitExceeded(
        "the observation exhausted its 128 protocol requests",
      ))
    True ->
      Ok(#(
        Collection(..collection, requests: collection.requests + 1),
        int.min(left, request_ms(collection.session)),
      ))
  }
}

/// Coordinates the observation symbols result while preserving this module’s validation boundary.
fn observation_symbols(
  collection: Collection,
  path: String,
) -> Result(#(Collection, protocol.DocumentSymbols), observation.Error) {
  use #(collection, left) <- result.try(request_slot(collection))
  use symbols <- result.try(
    lsp.document_symbol(collection.session.client, path, left)
    |> result.map_error(fn(error) {
      observation.QueryFailed(request_error(collection.session, error))
    }),
  )

  // observation_symbols handles the the selected value outcomes here before continuing.
  use Nil <- result.try(case symbols {
    protocol.Hierarchical(_) -> Ok(Nil)
    protocol.Flat(flat) ->
      list.try_each(flat, fn(symbol) {
        case named_uri(collection.session, symbol.location.uri) {
          Admitted(admitted_path) if admitted_path == path -> Ok(Nil)
          Admitted(_) | Withheld(_) ->
            Error(observation.Changed(
              "an outline named a location outside its requested document",
            ))
        }
      })
  })

  Ok(#(collection, symbols))
}

/// Coordinates the collect outline result while preserving this module’s validation boundary.
fn collect_outline(
  collection: Collection,
  path: String,
) -> Result(Collection, observation.Error) {
  use file <- result.try(
    dict.get(collection.files, path)
    |> result.replace_error(observation.Changed(
      "the outline source was not retained",
    )),
  )
  use #(collection, symbols) <- result.try(observation_symbols(collection, path))
  use Nil <- result.try(valid_observed_positions(symbols, file.content))
  flatten_observed(
    collection,
    resolve.outline(symbols, file.content, path),
    None,
  )
}

/// Coordinates the flatten observed result while preserving this module’s validation boundary.
fn flatten_observed(
  collection: Collection,
  entries: List(query.SymbolEntry),
  parent: Option(Int),
) -> Result(Collection, observation.Error) {
  list.try_fold(entries, collection, fn(collection, entry) {
    let id = collection.next_symbol
    let symbol =
      observation.Symbol(
        id:,
        parent_id: parent,
        name: entry.name,
        kind: entry.kind,
        detail: entry.detail,
        site: entry.site,
      )
    use collection <- result.try(checked_collection(
      Collection(
        ..collection,
        symbols: [symbol, ..collection.symbols],
        facts: collection.facts + 1,
        next_symbol: id + 1,
        bytes: collection.bytes
          + site_bytes(entry.site)
          + string.byte_size(entry.name)
          + string.byte_size(entry.kind)
          + string.byte_size(option.unwrap(entry.detail, ""))
          + 64,
      ),
    ))
    flatten_observed(collection, entry.children, Some(id))
  })
}

fn site_bytes(site: Site) -> Int {
  string.byte_size(site.path) + string.byte_size(site.text) + 64
}

/// Coordinates the collect references result while preserving this module’s validation boundary.
fn collect_references(
  collection: Collection,
  asked: SymbolQuery,
  id: Int,
) -> Result(Collection, observation.Error) {
  use path <- result.try(option.to_result(
    asked.path,
    observation.InvalidScope("reference seed path missing"),
  ))
  use owned <- result.try(
    owned(collection.session.manager, path) |> observation_query,
  )
  use file <- result.try(
    dict.get(collection.files, owned.path)
    |> result.replace_error(observation.Changed(
      "the reference seed source was not retained",
    )),
  )
  let symbol = symbol_for(collection.session.identity.server, asked.symbol)

  // collect_references handles the the selected value outcomes here before continuing.
  use #(collection, at, companions) <- result.try(case asked.line {
    Some(line) ->
      text.symbol_position(file.content, line, symbol.identifier)
      |> result.replace_error(
        observation.QueryFailed(query.NotFound(asked, searched: None)),
      )
      |> result.map(fn(at) { #(collection, at, []) })
    None -> resolve_observed_target(collection, asked, file, symbol)
  })

  use #(collection, locations) <- result.try(
    observed_references(collection, file.path, [at, ..companions]),
  )
  let target =
    observation.Target(
      id:,
      asked:,
      site: resolve.site(file.content, file.path, at),
    )
  use collection <- result.try(checked_collection(
    Collection(
      ..collection,
      targets: [target, ..collection.targets],
      facts: collection.facts + 1,
      bytes: collection.bytes
        + site_bytes(target.site)
        + string.byte_size(asked.symbol)
        + string.byte_size(path)
        + 64,
    ),
  ))
  list.try_fold(locations, collection, fn(collection, location) {
    let #(collection, named) = gate_observed_uri(collection, location.uri)

    // collect_references handles the named outcomes here before continuing.
    case named {
      Withheld(_) ->
        Ok(Collection(..collection, withheld: collection.withheld + 1))
      Admitted(path:) -> {
        use collection <- result.try(retain_file(collection, path))
        use file <- result.try(
          dict.get(collection.files, path)
          |> result.replace_error(observation.Changed(
            "a reference file was not retained",
          )),
        )
        use site <- result.try(
          observed_site(file.content, path, location.range.start)
          |> result.replace_error(observation.Changed(
            "a reference position does not fit its observed text",
          )),
        )
        checked_collection(
          Collection(
            ..collection,
            references: [
              observation.Reference(target_id: id, site:),
              ..collection.references
            ],
            bytes: collection.bytes + site_bytes(site) + 32,
            facts: collection.facts + 1,
          ),
        )
      }
    }
  })
}

// Collects references across a target's primary position and any coalesced
// companion positions, charging one protocol request slot per position.
/// Coordinates the observed references result while preserving this module’s validation boundary.
fn observed_references(
  collection: Collection,
  path: String,
  positions: List(Position),
) -> Result(#(Collection, List(Location)), observation.Error) {
  use #(collection, batches) <- result.try(
    list.try_fold(positions, #(collection, []), fn(acc, at) {
      let #(collection, batches) = acc
      use #(collection, left) <- result.try(request_slot(collection))
      use locations <- result.try(
        lsp.references(collection.session.client, path, at, left)
        |> result.map_error(fn(error) {
          observation.QueryFailed(request_error(collection.session, error))
        }),
      )
      Ok(#(collection, [locations, ..batches]))
    }),
  )

  // observed_references handles the the selected value outcomes here before continuing.
  let locations = case list.reverse(batches) {
    [single] -> single
    many -> many |> list.flatten |> list.unique
  }

  Ok(#(collection, locations))
}

// A reference answer names the same few files many times over, and the gate
// resolves a path's real location with one file-system call per path
// component. Judging each distinct URI once per collection makes the cost of
// an answer proportional to the files it names rather than to its length.
// Without it, a 10,000-location answer over one file spent its invocation's
// deadline on repeated judgements (22 ms each at a host load average near 120)
// before the fact bound could refuse it. The verdict is not trusted past this
// collection: `check_observation` re-admits and rereads every retained file
// before anything is published.
/// Coordinates the gate observed uri result while preserving this module’s validation boundary.
fn gate_observed_uri(
  collection: Collection,
  uri: String,
) -> #(Collection, Named) {
  // gate_observed_uri handles the dict.get(collection.gated, uri) outcomes here before continuing.
  case dict.get(collection.gated, uri) {
    Ok(named) -> #(collection, named)
    Error(Nil) -> {
      let named = named_uri(collection.session, uri)
      #(
        Collection(
          ..collection,
          gated: dict.insert(collection.gated, uri, named),
        ),
        named,
      )
    }
  }
}

/// Resolves the resolve observed target result while preserving this module’s validation boundary.
fn resolve_observed_target(
  collection: Collection,
  asked: SymbolQuery,
  file: ObservedFile,
  symbol: Symbol,
) -> Result(#(Collection, Position, List(Position)), observation.Error) {
  use #(collection, symbols) <- result.try(observation_symbols(
    collection,
    file.path,
  ))

  // A resolver response is a fact boundary even when no outline was requested.
  // Reject positions outside the retained source before issuing references.
  use Nil <- result.try(valid_observed_positions(symbols, file.content))
  let server = collection.session.identity.server
  let found =
    resolve.in_file(
      symbols,
      symbol.identifier,
      symbol.qualifier,
      server.module_case,
      root: collection.session.identity.root,
      path: file.path,
      methods: resolve.method_names(server),
      refine: refine(file.content, _, symbol.identifier),
    )

  // resolve_observed_target handles the found outcomes here before continuing.
  case found {
    [] -> Error(observation.QueryFailed(query.NotFound(asked, searched: None)))
    [resolved] -> Ok(#(collection, resolved.at, resolved.companions))
    many ->
      Error(
        observation.QueryFailed(
          query.Ambiguous(
            list.map(many, fn(resolved) {
              resolve.site(file.content, file.path, resolved.at)
            }),
          ),
        ),
      )
  }
}

/// Validates the check observation result while preserving this module’s validation boundary.
fn check_observation(collection: Collection) -> Result(Nil, observation.Error) {
  use Nil <- result.try(
    list.try_each(dict.to_list(collection.aliases), fn(alias) {
      use owned <- result.try(
        owned(collection.session.manager, alias.0)
        |> result.replace_error(observation.Changed(
          "a requested spelling no longer names its admitted source",
        )),
      )

      // check_observation handles the the selected value outcomes here before continuing.
      case
        owned.path == alias.1
        && resolve.same(owned.identity, collection.session.identity)
      {
        True -> Ok(Nil)
        False ->
          Error(observation.Changed(
            "a requested spelling changed its server, root or admitted path",
          ))
      }
    }),
  )

  // Actor versions alone cannot see an external edit. Admission and full text
  // are checked again before publication; a failure refuses the whole batch.
  use Nil <- result.try(
    list.try_each(dict.values(collection.files), fn(file) {
      use path <- result.try(
        admitted(named_path(collection.session, file.path))
        |> result.replace_error(observation.Changed(
          "an observed file is no longer admitted",
        )),
      )
      use content <- result.try(
        resolve.read_text(path)
        |> result.replace_error(observation.Changed(
          "an observed file could not be reread",
        )),
      )

      // check_observation handles the path == file.path && content == file.content outcomes here before continuing.
      case path == file.path && content == file.content {
        True -> Ok(Nil)
        False ->
          Error(observation.Changed(
            "an observed file changed during collection",
          ))
      }
    }),
  )
  use final <- result.try(observation_state(
    collection.session,
    collection.control,
  ))
  use Nil <- result.try(quiet_observation(final))
  let initial = collection.initial

  // check_observation handles the the selected value outcomes here before continuing.
  case
    initial.generation == final.generation
    && initial.revision == final.revision
    && initial.activity_epoch == final.activity_epoch
    && initial.failure_epoch == final.failure_epoch
    && initial.documents == final.documents
  {
    True -> Ok(Nil)
    False ->
      Error(observation.Changed(
        "the language-server document or analysis state changed during collection",
      ))
  }
}

// Interactive queries can show raw coordinates after an edit, but a complete
// observation refuses them rather than labelling UTF-16 units as codepoints.
/// Validates the valid observed positions result while preserving this module’s validation boundary.
fn valid_observed_positions(
  symbols: protocol.DocumentSymbols,
  content: String,
) -> Result(Nil, observation.Error) {
  case symbols {
    protocol.Flat(flat) ->
      list.try_each(flat, fn(symbol) {
        valid_observed_position(content, symbol.location.range.start)
      })
    protocol.Hierarchical(nested) -> valid_nested_positions(nested, content)
  }
}

/// Validates the valid nested positions result while preserving this module’s validation boundary.
fn valid_nested_positions(
  symbols: List(protocol.DocumentSymbol),
  content: String,
) -> Result(Nil, observation.Error) {
  list.try_each(symbols, fn(symbol) {
    use Nil <- result.try(valid_observed_position(
      content,
      symbol.selection_range.start,
    ))
    valid_nested_positions(symbol.children, content)
  })
}

fn valid_observed_position(
  content: String,
  at: Position,
) -> Result(Nil, observation.Error) {
  observed_site(content, "", at) |> result.map(fn(_) { Nil })
}

/// Coordinates the observed site result while preserving this module’s validation boundary.
fn observed_site(
  content: String,
  path: String,
  at: Position,
) -> Result(Site, observation.Error) {
  use site <- result.try(
    text.to_site(content, path, at)
    |> result.replace_error(observation.Changed(
      "a server position does not fit its observed text",
    )),
  )
  use character <- result.try(
    text.to_utf16_character(site.text, site.column)
    |> result.replace_error(observation.Changed(
      "a server position does not fit its observed text",
    )),
  )

  // observed_site handles the site.line == at.line + 1 && character == at.character outcomes here before continuing.
  case site.line == at.line + 1 && character == at.character {
    True -> Ok(site)
    False ->
      Error(observation.Changed(
        "a server position was outside its observed text",
      ))
  }
}
