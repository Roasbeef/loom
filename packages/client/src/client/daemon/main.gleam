//// The binary's single-daemon entrypoint, independent of any conversation.
////
//// Startup acquires one private catalogue and credential, restores metadata,
//// and binds one v2 listener. Provider configuration and session resources are
//// resolved only inside an explicitly admitted session builder. The root handle
//// survives readiness failures so bounded shutdown can report uncertainty.
////
//// ## Flow
////
//// `main` → `claim_endpoint` → `prepare_startup` → `run` → `start_executor` →
//// `start_link_keepers` → `start_movers` → `node_reads` →
//// `start_orchestrator_port` → `start_release_drain` → `start_delegate_sweep` →
//// `listen_moving` → `publish_endpoint` → `wait`
////
//// 1. `main` parses the flags, `claim_endpoint` reserves this VM, and
////    `prepare_startup` reads the configuration once and prepares the root.
//// 2. `run` starts the daemon's services in order. `start_executor` comes
////    first, so a machine that serves workspaces answers peers before any
////    client can connect. `start_link_keepers` follows it and starts one
////    connection keeper for each `[orchestrators.<name>]`, which a session's
////    drainer votes to while it has a child there. `sweep_delegate_sessions` then settles the delegate
////    sessions a previous run left, before anything is served or moved.
////    `start_movers` follows it and resumes every move this
////    daemon had in flight, and `start_orchestrator_port` follows that, so a
////    daemon with distribution answers a peer's question about which sessions
////    it holds, takes the sessions a peer moves to it, and reports itself
////    (protocol-change/085). The port comes after the movers and the executor
////    host because a report reads both: the moves in flight and the host's
////    ledger. `node_reads` builds that report once, and both the port, which
////    answers a peer with it, and `listen_moving`, whose `deployment.status`
////    reads the daemon's own facts through it, are given the same closure.
////    `start_release_drain` follows the port and keeps telling other
////    orchestrators that a deleted parent session no longer needs the
////    subagents they run for it. `start_delegate_sweep` follows the drain and
////    starts the hourly pass that deletes delegate sessions whose spawner was
////    removed and closes idle resident ones, using the same
////    `sweep_delegate_sessions` the boot ran once.
//// 2a. Each delegate session is assembled with `deadline_tick_of`, `metering_of`
////    and `spawner_link_of`: the first gives it the tick that enforces its
////    children's deadlines, the second the recorder and the child budget of a
////    metered spawner, and the third the address of the parent its children
////    write to (protocol-change/084, phase 2). `depth_cap_of` gives it the
////    spawner's maximum depth as its Agency's depth cap, and `reach_of` narrows
////    its reach to the orchestrators the spawner lets it spawn on, so its
////    children may start children of their own as far as the policy allows
////    (phase 4).
//// 3. `listen_moving` binds the listener, and `publish_endpoint` records the
////    bound port for the reservation this VM holds.
//// 4. `wait` blocks on the signal relay, the root and the executor host, and a
////    loss of either of the last two ends the daemon.

import argv
import broker/exec
import client/agency
import client/also_machine
import client/call_feed
import client/call_tap
import client/catalog
import client/catalogue_page
import client/child_join
import client/claude_agent/desk as claude_desk
import client/config_watch
import client/daemon/insight_door
import client/daemon/limits
import client/daemon/listen_address
import client/daemon/listener
import client/daemon/manager
import client/daemon/new_folder
import client/daemon/node_facts
import client/daemon/profiles
import client/daemon/project_book
import client/daemon/project_host
import client/daemon/project_start
import client/daemon/project_teams
import client/daemon/project_verdict
import client/daemon/restart
import client/daemon/root
import client/daemon/server
import client/daemon/session_socket
import client/daemon/ui_assets
import client/daemon/ui_login
import client/daemon/ui_origin
import client/daemon/ui_sessions
import client/daemon/ui_socket
import client/daemon/untrusted_links
import client/delegate_host
import client/delegate_outbox
import client/deployment
import client/directory/deletion
import client/directory/member
import client/directory/migrate
import client/directory/ownership
import client/directory/seats
import client/directory/settings as directory_settings
import client/directory/store
import client/distribution
import client/distribution_plan
import client/executor_plane
import client/executor_reload
import client/executors
import client/gateway
import client/git_identity
import client/host
import client/insights_settings
import client/install
import client/internal/ffi_os
import client/internal/ffi_tls_stream
import client/jev as jev_transport
import client/jev_boot
import client/jev_settings
import client/ledger_boot
import client/ledger_control
import client/ledger_holdings
import client/ledger_reference
import client/ledger_rows
import client/ledger_service.{type Service}
import client/local_trees
import client/mcp
import client/membership_ledger
import client/move_checkout
import client/node_report
import client/orchestrators
import client/owner_identity
import client/peer_defaults
import client/peer_mail
import client/peer_outbox_drain
import client/peers
import client/pools
import client/profile_switch
import client/project_jev_judge
import client/project_overrides
import client/project_place
import client/project_settings
import client/project_store
import client/relayed_session
import client/remote/address
import client/remote/blob_service
import client/remote/blob_store
import client/remote/host as executor_host
import client/remote/link_keeper
import client/remote/orchestrator_port
import client/remote/peer_service
import client/remote/remote_peer
import client/remote/remote_spawner
import client/remote/state_link
import client/remote/top_relay
import client/remote/untrusted_gateway
import client/remote/workspace
import client/remote_feed
import client/remote_mail
import client/remote_reach
import client/remote_release
import client/remote_spawn
import client/return_apply
import client/roster.{type Roster}
import client/secrets
import client/seed_landing
import client/serve
import client/session_directory
import client/session_importer
import client/session_insight/book as insight_book
import client/session_insight/host as insight_host
import client/session_insight/seam as insight_seam
import client/session_insight/slots
import client/session_move
import client/session_mover
import client/session_movers
import client/session_states
import client/spawn_return
import client/spawn_seed
import client/spawners
import client/state_capture
import client/state_node.{type StateNode}
import client/state_object
import client/state_service
import client/state_store
import client/state_transfer
import client/system_prompt
import client/tool_feed_settings
import client/top_host
import client/untrusted_config
import client/workspace_policy
import client/workspaces
import client/worktree_git
import client/worktrees
import core/agency_limits
import core/clock
import core/glance
import core/ids
import core/json.{type JsonValue}
import gleam/bool
import gleam/dict
import gleam/erlang/atom
import gleam/erlang/node
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import host/build_identity
import host/endpoint
import host/launch_metadata
import mist
import provider/gateway as provider_gateway
import runtime/effects
import session_view/operator
import simplifile
import storage/catalogue
import telemetry/field
import telemetry/handler
import telemetry/log.{type Logger}
import tom
import tools/agent
import web_view/creations
import weft/actor
import weft/poll
import weft/registry as names

/// Daemon-wide choices; session defaults are resolved only on explicit open.
pub type Config {
  Config(
    /// Private root, defaulting to the operator's ~/.loom directory.
    state_root: String,
    /// A literal loopback address; remote cleartext serving is refused.
    bind_host: String,
    /// Zero requests an ephemeral port.
    bind_port: Int,
    /// Where `bind_host` and `bind_port` came from, which decides whether
    /// `[daemon] bind` may still replace them at startup.
    bind_source: BindSource,
    /// Maximum occupied session reservations, including unconfirmed cleanup.
    /// The number itself may have come from `--capacity` or, once startup
    /// applies the file, from `[daemon] capacity`; `capacity_source` says which,
    /// because the flag must outrank the file and the updater must know whether
    /// the number it cannot reproduce came from either.
    capacity: Int,
    capacity_source: CapacitySource,
    /// Display name used only when creating the first stable owner identity.
    owner_display_name: String,
    /// Helper/configuration/enforcement flags understood by serve's resolver.
    session_defaults: List(String),
    /// Original config and emulator setting captured before startup reads them.
    launch_setting: Option(#(Option(String), launch_metadata.Mode)),
    /// Whether the listener serves the web view (`--ui` or daemon.ui).
    view: WebView,
    /// Whether sessions are linked to each other without a grant, read from
    /// `[peers]` at startup and never reread (protocol-change/077).
    peer_policy: peer_mail.Policy,
    /// The executors sessions may be placed on, read from `[executors.<name>]`
    /// at startup and never reread (protocol-change/078). These are the rows the
    /// operator wrote. A daemon that runs from a ledger also uses the executors
    /// the ledger links it to (protocol-change/086, phase 2), which
    /// `executor_roster` adds when the list is read. The trusted rows stay as
    /// read at start; the untrusted ones are reread by `executors.reload`, and
    /// `executor_roster` takes them from `links` (protocol-change/116).
    executors: List(executors.Executor),
    /// The groups of those executors a session may be created in, read from
    /// `[pools.<name>]` at startup and never reread (protocol-change/078).
    pools: List(pools.Pool),
    /// The checkouts this machine serves to orchestrators, read from
    /// `[workspaces.<name>]` at startup and never reread (protocol-change/078).
    /// A daemon with none starts no executor host.
    workspaces: List(workspaces.Workspace),
    /// The other orchestrators this daemon asks which of them owns a session
    /// its own catalogue lacks, read from `[orchestrators.<name>]` at startup
    /// and never reread (protocol-change/078, phase 3). These are the rows the
    /// operator wrote, and `orchestrator_roster` adds the ledger's.
    orchestrators: List(orchestrators.Orchestrator),
    /// The `[directory]` table, read at startup and never reread: whether this
    /// daemon is a member of the session directory's Khepri cluster and who the
    /// members are (protocol-change/083). `None` leaves the daemon exactly as
    /// it was before the directory existed.
    directory: Option(directory_settings.Settings),
    /// The running member actor, set by `run` once `start_directory` has
    /// started it; `None` on a daemon that is not a member, and before then.
    member: Option(member.Member),
    /// The orchestrators that may start subagents on this daemon, and on what
    /// terms, read from `[spawners.<name>]` at startup and never reread
    /// (protocol-change/084). A daemon with none accepts no spawns.
    spawners: List(spawners.Spawner),
    /// The distribution membership `prepare_startup` started, or `None` when
    /// the configuration has no `[distribution]` table. It is how the daemon
    /// reaches the peers it asks, and a daemon without it asks nobody and
    /// answers nobody.
    membership: Option(distribution.Membership),
    /// The membership ledger's process with this node's names, when
    /// `[distribution]` names a ledger (protocol-change/086).
    /// `start_distribution` started the process before distribution, so its pin
    /// table existed before the listener did. The `ledger.*` control commands
    /// append and read entries through this handle.
    ledger: Option(ledger_control.Handle),
    /// The connection keepers `start_link_keepers` started, by the name of the
    /// `[orchestrators.<name>]` each keeps, and empty before then
    /// (protocol-change/084, phase 2). A session's drainer votes to them.
    keepers: link_keeper.Keepers,
    /// The project table and the `[project]` numbers.
    projects: Projects,
    /// What the daemon holds for moving repository states, started by
    /// `prepare_startup` before the first session can be admitted
    /// (protocol-change/107). `state_node.none()` on a daemon that moves none.
    state_node: StateNode,
    /// The untrusted executor link's tables, `[executor_link]` and
    /// `[executor_listener]`, read at startup and never reread
    /// (protocol-change/109).
    untrusted: untrusted_config.Settings,
    /// The process that holds the untrusted executor rows and their links,
    /// started by `prepare_startup` (protocol-change/116). `None` on a `Config`
    /// that startup has not prepared, which then has the rows of `executors`
    /// as they were read and no link.
    links: Option(untrusted_links.Registry),
    /// The microVM directories that existed, as canonical paths, when startup
    /// built the first jail policy, which is when each was masked.
    /// `executors.reload` applies a new `[executor_link]` only under one of
    /// these, because a directory that appeared later is masked from no jail
    /// already built (protocol-change/116). Empty on a `Config` that startup
    /// has not prepared.
    vm_directories: List(String),
    /// How the daemon reaches the Jev service. It is the daemon's and not
    /// project mode's, so every caller of the shared client reads one value.
    jev: Jev,
    /// The `[insights]` table, read once when the file is decoded. Its
    /// `development` value says whether the daemon serves the Insights feed
    /// for trial (protocol-change/135). It defaults to off.
    insights: insights_settings.Settings,
    /// The record of every tool call for a reader outside the daemon
    /// (protocol-change/164).
    tool_feed: ToolFeed,
  )
}

/// The feed of tool calls as the daemon holds it.
pub type ToolFeed {
  ToolFeed(
    /// The `[tool_feed]` table, read once when the file is decoded.
    settings: tool_feed_settings.Settings,
    /// The process that holds the journal, started by `prepare_startup` when the
    /// table is there.
    journal: Option(call_feed.Feed),
  )
}

/// A `ToolFeed` before startup: no table read and no journal open.
///
/// ## Examples
///
/// ```gleam
/// assert main.unopened_tool_feed().journal == None
/// ```
pub fn unopened_tool_feed() -> ToolFeed {
  ToolFeed(settings: tool_feed_settings.defaults, journal: None)
}

/// The Jev service as the daemon holds it: the `[jev]` table, read once when
/// the file is decoded and never reread, and the client `prepare_startup`
/// built from it with the key resolved and the meter started.
pub type Jev {
  Jev(
    /// The `[jev]` table, or its defaults when the file has none.
    settings: jev_settings.Settings,
    /// The client every caller shares. Before `prepare_startup` it holds no key
    /// and meters nothing.
    client: jev_transport.Client,
  )
}

/// A `Jev` before startup has resolved a key: the default settings and a client
/// with none, which sends nothing.
///
/// ## Examples
///
/// ```gleam
/// assert main.unbooted_jev().settings == jev_settings.defaults
/// ```
pub fn unbooted_jev() -> Jev {
  Jev(
    settings: jev_settings.defaults,
    client: jev_transport.client(None, jev_settings.defaults.timeout_ms),
  )
}

/// Project mode as the daemon holds it: the table of running project actors
/// once `prepare_startup` has started it, and the numbers from `[project]`.
pub type Projects {
  Projects(
    /// The running projects, or `None` before startup started the table.
    book: Option(project_book.Book),
    /// The `[project]` table.
    settings: project_settings.Settings,
  )
}

/// A daemon with no project table started and the default numbers.
pub const no_projects = Projects(book: None, settings: project_settings.defaults)

/// Whether the daemon serves the web view under `/ui` (protocol-change/051).
pub type WebView {
  /// No `/ui` route, no `hello` field and no `ui.link`: the default.
  ViewOff

  /// `loomd --ui` or `[daemon] ui = true`: the listener serves the view.
  /// `origins` are the `https` origins of `[daemon] ui_origins` the view is
  /// also admitted under (protocol-change/052), empty until
  /// `prepare_startup` reads the file. A list exists only on a daemon that
  /// serves the view, so an origin without the view cannot be represented
  /// once startup is prepared.
  ViewOn(origins: List(ui_origin.Origin))
}

/// Which source chose the listener address, in the order they take
/// precedence: an explicit `--bind` over `[daemon] bind` over the built-in
/// default (`listen_address.default`).
///
/// `parse` cannot read the file, so it records whether the flag was given and
/// `prepare_startup` applies the file only over the default. A `Config` whose
/// address equals the default is otherwise indistinguishable from one where
/// the owner passed `--bind 127.0.0.1:0`, and that flag must still win.
pub type BindSource {
  /// Neither the flag nor the file named an address.
  BindDefault

  /// `--bind` named the address. The file's value is validated but unused.
  BindFlag

  /// `[daemon] bind` named the address, applied by `prepare_startup`.
  BindFile
}

/// Which source chose the session-slot ceiling, in the order they take
/// precedence: an explicit `--capacity` over `[daemon] capacity` over the
/// built-in default of 8.
///
/// `parse` cannot read the file, so it records whether the flag was given and
/// `decode_startup` applies the file only over the default. A `Config` whose
/// capacity equals the default is otherwise indistinguishable from one where
/// the owner passed `--capacity 8`, and that flag must still win.
pub type CapacitySource {
  /// Neither the flag nor the file named a capacity.
  CapacityDefault

  /// `--capacity` named it. The file's value is validated but unused.
  CapacityFlag

  /// `[daemon] capacity` named it, applied by `decode_startup`.
  CapacityFile
}

/// A ready root and its original public listener, with no per-session token.
pub type Serving(instance) {
  Serving(
    /// Existing daemon authority and transitive shutdown witness owner.
    daemon: root.Root(instance),
    /// Restored metadata and current daemon epoch.
    ready: root.Ready(instance),
    /// Original Mist supervisor and actual bound port.
    listener: listener.Bound,
  )
}

/// The executor host this daemon started, as the rest of the daemon holds it.
pub type ExecutorHost {
  ExecutorHost(
    /// A monitor on the host, whose `DOWN` ends the daemon (`wait`).
    monitor: process.Monitor,
    /// What the host says about itself, as the executor facts of a report.
    /// `None` when the host did not answer within `executor_summary_ms`, which
    /// a report treats as a source that said nothing and not as a host with
    /// nothing in its ledger.
    facts: fn() -> Option(node_report.ExecutorFacts),
    /// The enforcement the host's planes are built with, which the untrusted
    /// gateway demands of a tunnelled call (protocol-change/117).
    demand: exec.EnforcementDemand,
  )
}

// How long a report waits for the host to read its ledger. The host answers in
// its own turn between calls, so a wait this long means it is busy with
// admissions, and a report that is part-way through its own deadline is better
// without the executor facts than late.
const executor_summary_ms = 2000

type Event {
  Signal(host.Stop)
  RootGone(process.ExitReason)
  ExecutorGone(process.ExitReason)
}

/// Which half of session startup produced a failure.
///
/// These stages bound the diagnostic vocabulary without exposing configuration
/// paths or provider data carried by the original error.
@internal
pub type StartStage {
  /// The resolver refused the daemon's defaults or the session's registration.
  SettingsResolution

  /// The builder reached the session's own resources and one of them refused.
  RuntimeAssembly
}

/// Starts the default daemon and reports startup or shutdown failures nonzero.
///
/// ## Examples
///
/// ```gleam
/// // loomd --state-dir /private/loom --bind 127.0.0.1:0 --capacity 8
/// ```
pub fn main() -> Nil {
  let logger =
    handler.install(
      threshold: handler.threshold_named(bootstrap.getenv(
        handler.level_variable,
      )),
    )

  // Parse arguments and execute daemon startup pipeline.
  case
    parse(argv.load().arguments)
    |> result.try(claim_endpoint)
    |> result.try(fn(claimed) {
      let #(config, paths, fence) = claimed
      prepare_startup(config, logger)
      |> result.map(fn(prepared) {
        let #(config, daemon) = prepared
        #(config, paths, fence, daemon)
      })
    })
  {
    Error(reason) -> {
      io.println_error("loomd: " <> reason)
      ffi_os.halt(1)
    }
    Ok(#(config, paths, fence, daemon)) ->
      run(config, paths, fence, daemon, logger)
  }
}

/// Reserves this VM before the production path opens catalogue or effects.
///
/// A launcher releases launch.lock before waiting for the child. The child
/// reacquires it here and adopts only the Starting record with its own birth
/// identity. Direct foreground startup publishes the same reservation itself.
///
/// ## Examples
///
/// ```gleam
/// // main.claim_endpoint(config)
/// ```
@internal
pub fn claim_endpoint(
  config: Config,
) -> Result(#(Config, endpoint.Paths, endpoint.Fence), String) {
  use paths <- result.try(endpoint.paths(config.state_root))
  use own <- result.try(endpoint.observe(bootstrap.current_process_id()))
  use lock <- result.try(acquire_launch_lock(paths))
  let claimed = endpoint.claim(paths, own)
  bootstrap.release_launch_lock(lock)
  claimed
  |> result.map(fn(fence) {
    #(Config(..config, state_root: paths.root), paths, fence)
  })
}

/// Publishes the actual bound control port only for the retained reservation.
///
/// This record is deliberately not removed during shutdown: the original VM,
/// rather than a BEAM root or a socket probe, owns replacement eligibility.
///
/// ## Examples
///
/// ```gleam
/// // main.publish_endpoint(config, serving, paths, fence)
/// ```
@internal
pub fn publish_endpoint(
  config: Config,
  serving: Serving(instance),
  paths: endpoint.Paths,
  fence: endpoint.Fence,
) -> Result(Nil, String) {
  use _still_ready <- result.try(root.ready(serving.daemon, within: 1000))
  use lock <- result.try(acquire_launch_lock(paths))
  let published = {
    use current <- result.try(endpoint.load(paths))

    // The record is useful only for this exact native reservation.
    use Nil <- result.try(case current {
      Some(endpoint.Starting(found)) if found == fence -> Ok(Nil)
      None | Some(endpoint.Starting(_)) | Some(endpoint.Ready(..)) ->
        Error("daemon endpoint reservation changed before readiness")
    })

    // Unsupported original settings leave no record for this epoch. They do
    // not prevent serving, but automatic replacement must refuse them.
    use Nil <- result.try(case config.launch_setting, config.membership {
      Some(#(source, launch_metadata.LocalOnly)), None ->
        launch_metadata.write_representable(
          paths,
          launch_metadata.Record(
            fence,
            serving.ready.epoch,
            source,
            launch_metadata.LocalOnly,
          ),
        )
      Some(#(Some(source), launch_metadata.Tls(path))), Some(_) -> {
        // A symlink which moved while startup read the options cannot name
        // the original file reliably, so leave this epoch unrepresentable.
        case same_options_path(path) {
          True ->
            launch_metadata.write_representable(
              paths,
              launch_metadata.Record(
                fence,
                serving.ready.epoch,
                Some(source),
                launch_metadata.Tls(path),
              ),
            )
          False -> Ok(Nil)
        }
      }
      None, _
      | Some(#(None, launch_metadata.Tls(_))), _
      | Some(#(_, launch_metadata.LocalOnly)), Some(_)
      | Some(#(Some(_), launch_metadata.Tls(_))), None
      -> Ok(Nil)
    })

    endpoint.publish_ready(
      paths,
      fence,
      config.bind_host,
      serving.listener.port,
      serving.ready.epoch,
      Some(build_identity.current()),
    )
  }
  bootstrap.release_launch_lock(lock)
  published
}

/// Checks that the boot option still resolves to the captured file identity.
fn same_options_path(captured: String) -> Bool {
  let current = {
    use setting <- result.try(distribution.launch_setting())
    use path <- result.try(option.to_result(setting, Nil))
    bootstrap.canonical_path(path) |> result.replace_error(Nil)
  }
  current == Ok(captured)
}

/// Captures the actual startup sources before reading their contents.
fn capture_launch_setting(configuration: String, config: Config) {
  let captured = {
    use Nil <- result.try(reproducible_arguments(config))
    use setting <- result.try(distribution.launch_setting())

    // Configuration absence is distinct from an existing canonical file.
    use source <- result.try(case configuration {
      "" -> Ok(None)
      path ->
        bootstrap.canonical_path(path)
        |> result.map(Some)
        |> result.replace_error(Nil)
    })

    // The TLS options identity comes from the VM's actual boot arguments.
    use mode <- result.try(case setting {
      None -> Ok(launch_metadata.LocalOnly)
      Some(path) ->
        bootstrap.canonical_path(path)
        |> result.map(launch_metadata.Tls)
        |> result.replace_error(Nil)
    })

    Ok(#(source, mode))
  }
  captured |> result.map(Some) |> result.unwrap(None)
}

/// Refuses launch overrides the updater cannot reproduce from metadata.
fn reproducible_arguments(config: Config) -> Result(Nil, Nil) {
  case
    config.bind_source,
    config.view,
    config.capacity_source,
    config.owner_display_name
  {
    // A capacity named only by the file is reproducible, because the updater
    // re-reads the same file on the new tree. A `--capacity` flag is not, for
    // the same reason `--bind` is not — except when the flag names the
    // default: dropping it leaves the same number, so an owner who passes
    // the default redundantly keeps the automatic update they always had.
    BindDefault, ViewOff, source, "Owner" ->
      case source {
        CapacityDefault | CapacityFile ->
          reproducible_defaults(config.session_defaults)

        // A flag naming the default is droppable: the updater's launch
        // args reproduce the same capacity without it.
        CapacityFlag if config.capacity == limits.default_capacity ->
          reproducible_defaults(config.session_defaults)
        CapacityFlag -> Error(Nil)
      }
    _, _, _, _ -> Error(Nil)
  }
}

/// The launcher may pass only config and its own adjacent bundled helper.
fn reproducible_defaults(arguments: List(String)) -> Result(Nil, Nil) {
  // Every other session override would be lost during replacement.
  case arguments {
    [] -> Ok(Nil)
    ["--config", _, ..rest] -> reproducible_defaults(rest)
    ["--helper", path, ..rest] -> {
      use actual <- result.try(
        bootstrap.canonical_path(path) |> result.replace_error(Nil),
      )
      use bundled <- result.try(
        bootstrap.canonical_path(install.helper()) |> result.replace_error(Nil),
      )
      use <- bool.guard(actual != bundled, Error(Nil))
      reproducible_defaults(rest)
    }
    [_, ..] -> Error(Nil)
  }
}

/// Acquires an exclusive file lock to prevent concurrent daemon launches.
fn acquire_launch_lock(paths: endpoint.Paths) {
  case
    poll.until(within: 5000, every: 25, attempt: fn() {
      case bootstrap.try_launch_lock(paths.launch_lock) {
        Ok(lock) -> poll.Done(lock)
        Error("busy") -> poll.Retry
        Error(reason) -> poll.Fail(reason)
      }
    })
  {
    poll.Answered(lock) -> Ok(lock)
    poll.Failed(reason) -> Error("daemon launch lock: " <> reason)
    poll.Expired -> Error("timed out acquiring daemon launch lock")
  }
}

/// Parses daemon flags without loading a session configuration or opening files.
///
/// ## Examples
///
/// ```gleam
/// // main.parse(["--state-dir", "/private/loom", "--capacity", "8"])
/// ```
@internal
pub fn parse(arguments: List(String)) -> Result(Config, String) {
  let initial =
    Config(
      "",
      listen_address.default.host,
      listen_address.default.port,
      BindDefault,
      limits.default_capacity,
      CapacityDefault,
      "Owner",
      [],
      None,
      ViewOff,
      peer_defaults.off,
      [],
      [],
      [],
      [],
      None,
      None,
      [],
      None,
      None,
      dict.new(),
      no_projects,
      state_node.none(),
      untrusted_config.none,
      None,
      [],
      unbooted_jev(),
      insights_settings.defaults,
      unopened_tool_feed(),
    )
  use config <- result.try(parse_loop(arguments, initial))

  // Resolve state root directory from flag or user home directory.
  use state_root <- result.try(case config.state_root {
    "" ->
      bootstrap.getenv("HOME")
      |> result.replace_error("HOME is unset; pass --state-dir")
      |> result.map(fn(home) { home <> "/.loom" })
    path -> Ok(path)
  })

  use state_root <- result.try(bootstrap.absolute_path(state_root))
  Ok(Config(..config, state_root:))
}

/// Recursively parses command line arguments into an options record.
fn parse_loop(
  arguments: List(String),
  config: Config,
) -> Result(Config, String) {
  // Process each command line argument token.
  case arguments {
    [] -> Ok(config)
    ["--state-dir", value, ..rest] ->
      parse_loop(rest, Config(..config, state_root: value))
    ["--ui", ..rest] ->
      parse_loop(rest, Config(..config, view: ViewOn(origins: [])))
    ["--owner-name", value, ..rest] if value != "" ->
      parse_loop(rest, Config(..config, owner_display_name: value))
    ["--capacity", value, ..rest] -> {
      use capacity <- result.try(
        int.parse(value) |> result.replace_error("invalid --capacity"),
      )

      // Ensure capacity falls within the same bound the file's reader
      // enforces, so a bad number is refused in the same words either way.
      case capacity > 0 && capacity <= limits.capacity_ceiling {
        True ->
          parse_loop(
            rest,
            Config(..config, capacity:, capacity_source: CapacityFlag),
          )
        False ->
          Error(
            "--capacity must be between 1 and "
            <> int.to_string(limits.capacity_ceiling),
          )
      }
    }
    ["--bind", value, ..rest] -> {
      use address <- result.try(listen_address.parse(value, from: "--bind"))
      parse_loop(
        rest,
        Config(
          ..config,
          bind_host: address.host,
          bind_port: address.port,
          bind_source: BindFlag,
        ),
      )
    }
    ["--read-scope", value, ..rest] -> {
      use _scope <- result.try(catalog.parse_read_scope(value))
      parse_loop(
        rest,
        Config(
          ..config,
          session_defaults: list.append(config.session_defaults, [
            "--read-scope",
            value,
          ]),
        ),
      )
    }
    ["--network", value, ..rest] -> {
      use _network <- result.try(catalog.parse_tool_network(value))
      parse_loop(
        rest,
        Config(
          ..config,
          session_defaults: list.append(config.session_defaults, [
            "--network",
            value,
          ]),
        ),
      )
    }
    [flag, value, ..rest]
      if flag == "--helper"
      || flag == "--config"
      || flag == "--codemode-seed"
      || flag == "--codemode-seams"
    ->
      parse_loop(
        rest,
        Config(
          ..config,
          session_defaults: list.append(config.session_defaults, [flag, value]),
        ),
      )
    [flag, ..rest] if flag == "--best-effort" || flag == "--full-enforcement" ->
      case
        list.any(config.session_defaults, fn(value) {
          value == "--best-effort" || value == "--full-enforcement"
        })
      {
        True -> Error("enforcement flags cannot be combined")
        False ->
          parse_loop(
            rest,
            Config(
              ..config,
              session_defaults: list.append(config.session_defaults, [flag]),
            ),
          )
      }
    [unknown, ..] -> Error("unknown or incomplete daemon argument: " <> unknown)
  }
}

/// Trusted distribution is started first, before the catalogue or any session
/// resource is opened, so a VM booted wrongly is refused with nothing to undo.
/// Without a `[distribution]` table nothing happens and the VM stays
/// non-distributed. The membership is kept for the sessions registered on an
/// executor, which resolve their peer through it when they open.
///
/// A configured ledger is opened and its process started first, and
/// distribution after it. The constraint is that the pin table must exist before
/// the listener does: in ledger mode the TLS callback refuses every handshake
/// with `ledger_unavailable` while the table is absent, so a listener opened
/// first would turn away the first peers for no reason of theirs. The ledger
/// process needs no distribution to start, because a monitor of node changes is
/// valid on a VM that is not distributed yet. `ledger_boot.start` does both in
/// that order and keeps the process linked to this one for the life of the
/// daemon, like the other services.
fn start_distribution(
  document: dict.Dict(String, tom.Toml),
  configuration: String,
  cluster: distribution.Cluster,
  logger: Logger,
) -> Result(Option(ledger_boot.Booted), String) {
  use found <- result.try(
    distribution.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )

  // Start distribution ledger if settings were found.
  case found {
    None -> Ok(None)
    Some(settings) ->
      ledger_boot.start(settings, cluster, logger)
      |> result.map(Some)
      |> result.map_error(fn(reason) { configuration <> ": " <> reason })
  }
}

/// The directory settings of a daemon, given the table it read: the table
/// itself when the trust is a static peer list, and the ledger's seats when the
/// trust is a ledger, where a node is a member exactly when its own entry gives
/// it a `voter` or `learner` standing. Every `[orchestrators.<name>]` node of a
/// member must be a member, the rule of protocol-change/083 that a parse
/// cannot check against a ledger, so it is checked here with the ledger the
/// process holds. A count of voters outside three to seven, or an even count,
/// is logged and not refused: the ledger records a fact the operator's command
/// already vetted.
///
/// ## Examples
///
/// ```gleam
/// // main.ledger_directory(None, None, "loom@a.example", [], logger) == Ok(None)
/// ```
@internal
pub fn ledger_directory(
  configured: Option(directory_settings.Settings),
  ledger: Option(Service),
  local: String,
  listed: List(orchestrators.Orchestrator),
  logger: Logger,
) -> Result(Option(directory_settings.Settings), String) {
  // Use configured settings without a ledger, or derive them from ledger status.
  case ledger {
    None -> Ok(configured)
    Some(service) -> {
      use status <- result.try(
        ledger_service.status(service, 5000)
        |> result.replace_error("the ledger process did not answer"),
      )

      // Keep only a directory configuration found in the authoritative ledger status.
      case directory_settings.from_ledger(status.ledger, local) {
        None -> Ok(None)
        Some(found) -> {
          use Nil <- result.map(directory_settings.require_orchestrators(
            listed,
            found.members,
          ))
          let voters =
            list.count(seats.places(status.ledger), fn(place) {
              place.seat == store.Voter
            })

          // Validate voter bounds and odd count parity.
          case
            voters < directory_settings.minimum_members
            || voters > directory_settings.maximum_members
            || int.is_even(voters)
          {
            True ->
              log.warn(logger, "daemon.directory_voters", [
                field.count("voters", voters),
              ])
            False -> Nil
          }

          Some(found)
        }
      }
    }
  }
}

/// The tables that name a peer are checked against the ledger once, here, after
/// the ledger process holds the file and before the daemon listens. Parsing them
/// never reads the ledger (`client/ledger_reference`), because a session parses
/// them on every create and open and a ledger changes while a daemon runs. A
/// node no entry ever named refuses the start. A node that was a member and no
/// longer is a row the daemon logs and keeps, so that a `revoke` never turns the
/// next restart into an outage of the sessions that do not use that node. The
/// executor names that pools and spawners list are judged the same way, because
/// the ledger can give an executor a row that no table defines.
fn audit_started(
  booted: Option(ledger_boot.Booted),
  document: dict.Dict(String, tom.Toml),
  rows: List(ledger_reference.Row),
  written: List(String),
  names: List(ledger_reference.NameRow),
  logger: Logger,
) -> Result(Nil, String) {
  use found <- result.try(distribution.from_document(document))

  // Audit started distribution ledger or configuration path.
  case
    option.then(booted, fn(started) { started.ledger }),
    option.then(found, distribution.ledger_path)
  {
    Some(service), Some(path) -> {
      let local = atom.to_string(node.name(node.self()))
      use Nil <- result.try(audit_references(service, local, path, rows, logger))
      audit_executor_names(service, local, path, written, names, logger)
    }
    _, _ -> Ok(Nil)
  }
}

/// Compares the executor names that pools and spawners list with the ledger a
/// running ledger process holds, as `audit_references` compares nodes. A name
/// that is neither a written `[executors.<name>]` row nor a name the ledger ever
/// gave is an `Error` with a sentence for the operator. A name whose member was
/// revoked, or is an executor this node is not linked to, is logged as a warning
/// and the start goes on: the pool skips such an executor as it skips one that
/// is down.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(Nil) = main.audit_executor_names(service, local, path, ["box"], names, logger)
/// ```
@internal
pub fn audit_executor_names(
  service: Service,
  local: String,
  path: String,
  written: List(String),
  names: List(ledger_reference.NameRow),
  logger: Logger,
) -> Result(Nil, String) {
  use status <- result.try(
    ledger_service.status(service, 5000)
    |> result.replace_error("the ledger process did not answer"),
  )
  use inert <- result.map(ledger_reference.audit_names(
    status.ledger,
    local,
    path,
    written,
    names,
  ))
  list.each(inert, fn(found) {
    log.warn(logger, "daemon.ledger_name_inert", [
      field.text("row", found.row.key),
      field.text("name", found.row.name),
      field.text("reason", found.reason),
    ])
  })
}

/// The executor names the pools and spawners of a configuration list, with
/// the key each was written under, in the order a refusal should report them.
///
/// ## Examples
///
/// ```gleam
/// // main.reference_names([], []) == []
/// ```
@internal
pub fn reference_names(
  configured_pools: List(pools.Pool),
  configured_spawners: List(spawners.Spawner),
) -> List(ledger_reference.NameRow) {
  list.flatten([
    list.flat_map(configured_pools, fn(pool) {
      list.map(pool.executors, fn(name) {
        ledger_reference.NameRow("pools." <> pool.name <> ".executors", name)
      })
    }),
    list.filter_map(configured_spawners, fn(spawner) {
      case spawner.placement {
        spawners.OnExecutor(executor:, ..) ->
          Ok(ledger_reference.NameRow(
            "spawners." <> spawner.name <> ".executor",
            executor,
          ))
        spawners.InPool(..) | spawners.InDirectory(..) -> Error(Nil)
      }
    }),
  ])
}

/// Compares the rows of the tables that name a peer with the ledger a running
/// ledger process holds, for the node named `local` whose ledger file is
/// `path`. A row naming a node that no entry has ever named is an `Error` with
/// a sentence for the operator. A row naming a node that was a member and is
/// not an active linked member now is logged as a warning and the start goes
/// on, because the row is inert: peer resolution answers only for names in the
/// current pin table, so a call to it fails when it is made.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(Nil) = main.audit_references(service, local, path, rows, logger)
/// ```
@internal
pub fn audit_references(
  service: Service,
  local: String,
  path: String,
  rows: List(ledger_reference.Row),
  logger: Logger,
) -> Result(Nil, String) {
  use status <- result.try(
    ledger_service.status(service, 5000)
    |> result.replace_error("the ledger process did not answer"),
  )
  use inert <- result.map(ledger_reference.audit(
    status.ledger,
    local,
    path,
    rows,
  ))
  list.each(inert, fn(found) {
    log.warn(logger, "daemon.ledger_row_inert", [
      field.text("row", found.row.key),
      field.text("node", found.row.node),
      field.text("reason", found.reason),
    ])
  })
}

/// The node every row of the tables that name a peer names, in the order a
/// refusal should report them. `[directory]` is not among them: with a ledger
/// the directory's members are the ledger's, and `ledger_directory` checks the
/// `[orchestrators]` rows against them.
///
/// ## Examples
///
/// ```gleam
/// // main.reference_rows([], [], []) == []
/// ```
@internal
pub fn reference_rows(
  configured_executors: List(executors.Executor),
  configured_orchestrators: List(orchestrators.Orchestrator),
  configured_spawners: List(spawners.Spawner),
) -> List(ledger_reference.Row) {
  list.flatten([
    list.map(configured_executors, fn(row) {
      ledger_reference.Row("executors." <> row.name <> ".node", row.node)
    }),
    list.map(configured_orchestrators, fn(row) {
      ledger_reference.Row("orchestrators." <> row.name <> ".node", row.node)
    }),
    list.map(configured_spawners, fn(row) {
      ledger_reference.Row("spawners." <> row.name <> ".node", row.node)
    }),
  ])
}

/// The handle the `ledger.*` commands use: the process and this node's names. The
/// node is distributed by now, so its own name is the VM's.
fn ledger_handle(
  booted: Option(ledger_boot.Booted),
  configuration: String,
) -> Result(Option(ledger_control.Handle), String) {
  // Extract ledger handle from booted node subsystems.
  case booted {
    Some(ledger_boot.Booted(ledger: Some(service), membership:)) -> {
      // The node is distributed by now. `ledger.holdings` asks the orchestrators
      // the ledger links it to over that distribution.
      let local = atom.to_string(node.name(node.self()))
      ledger_control.handle(service, local)
      |> result.map(fn(handle) {
        Some(ledger_control.asking(
          handle,
          ledger_holdings.over_distribution(membership, local),
        ))
      })
      |> result.map_error(fn(reason) { configuration <> ": " <> reason })
    }
    Some(ledger_boot.Booted(ledger: None, ..)) | None -> Ok(None)
  }
}

/// Each served checkout has to be a directory now, so an operator who mistyped
/// a root learns it at startup and not from the first session that attaches.
/// The plane factory checks again at every attach, because a directory can go
/// away in between.
fn existing_roots(served: List(workspaces.Workspace)) -> Result(Nil, String) {
  list.try_each(served, fn(workspace) {
    bootstrap.canonical_directory(workspace.root)
    |> result.map(fn(_resolved) { Nil })
    |> result.map_error(fn(reason) {
      "workspaces."
      <> workspace.name
      <> ".root "
      <> workspace.root
      <> " is not a directory: "
      <> reason
    })
  })
}

/// Reads `[executor_link]` and `[executor_listener]`, and requires the
/// first when any `[executors.<name>]` row is untrusted, because the link to
/// such an executor presents this orchestrator's certificate.
fn untrusted_settings(
  document: dict.Dict(String, tom.Toml),
  configured: List(executors.Executor),
) -> Result(untrusted_config.Settings, String) {
  use settings <- result.try(untrusted_config.from_document(document))
  let untrusted =
    list.any(configured, fn(executor) { executor.trust != executors.Trusted })

  // A row that must be dialled over the link needs credentials to dial with.
  case untrusted, settings.link {
    True, None ->
      Error(
        "an untrusted executor needs an [executor_link] table naming ca, certificate and key",
      )
    True, Some(_link) | False, _ -> Ok(settings)
  }
}

/// Starts the untrusted link's two ends (protocol-change/109): on an
/// orchestrator, one link per untrusted executor, registered under
/// `untrusted_link.name_for` so a session's placement finds it by name; on an
/// executor with `[executor_listener]`, the gateway in front of its host.
///
/// The links belong to `untrusted_links`, which starts them unlinked from the
/// startup process and starts one again when `executors.reload` finds it dead
/// (protocol-change/116): a link that died takes its bindings with it, and the
/// sessions it served refuse their callbacks until they attach again. The
/// gateway is unlinked and not restarted, as the host is.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_untrusted(Config(..config, untrusted: untrusted_config.none), None, logger) == Ok(Nil)
/// ```
@internal
pub fn start_untrusted(
  config: Config,
  executor: Option(ExecutorHost),
  logger: Logger,
) -> Result(Nil, String) {
  use Nil <- result.try(start_untrusted_links(config))

  // A listener fronts this daemon's own host, so it needs one.
  case config.untrusted.listener, executor {
    None, _ -> Ok(Nil)
    Some(_listener), None ->
      Error(
        "[executor_listener] needs [workspaces] to serve: this daemon has no executor host",
      )
    Some(listener), Some(host) -> {
      use blobs <- result.try(start_placed_blobs(config.state_root))
      use gateway <- result.map(
        untrusted_gateway.start(untrusted_gateway.Config(
          address: listener.address,
          port: listener.port,
          credentials: listener.credentials,
          orchestrators: listener.orchestrators,
          host: address.Address(node: node.self(), name: address.default()),
          blobs: Some(blobs),
          demand: host.demand,
          logger:,
        )),
      )
      process.unlink(gateway.acceptor)
      log.info(logger, "daemon.untrusted_listener", [
        field.count("port", gateway.port),
        field.count("orchestrators", list.length(listener.orchestrators)),
      ])
    }
  }
}

/// Opens the placed-blob store under the state root and starts its keeper
/// (protocol-change/110), linked to the startup process as the gateway's book
/// is. The directory is masked from every jail by `workspace_policy`.
fn start_placed_blobs(
  state_root: String,
) -> Result(blob_service.Service, String) {
  use store <- result.try(blob_store.open(
    blob_store.directory(state_root),
    blob_store.default_limits,
  ))
  blob_service.start(store, blob_service.default_bounds, fn() {
    ffi_os.system_time_ms() / 1000
  })
}

/// Starts one link per untrusted executor row, as the registry's first
/// reconcile over the rows this daemon read at start. A row whose link did not
/// start refuses the daemon's start, as it always has.
fn start_untrusted_links(config: Config) -> Result(Nil, String) {
  // A `Config` startup has not prepared has no registry and no link.
  case config.links {
    None -> Ok(Nil)
    Some(registry) -> {
      use reply <- result.try(
        untrusted_links.reconcile(registry, fn() {
          Ok(untrusted_links.Wanted(
            rows: config.executors,
            credentials: config.untrusted.link,
          ))
        })
        |> result.map_error(untrusted_failure),
      )
      list.try_each(reply.executors, fn(entry) {
        case entry.change {
          executor_reload.Failed ->
            Error("the link to executor " <> entry.name <> " did not start")
          executor_reload.Started
          | executor_reload.Restarted
          | executor_reload.Stopped
          | executor_reload.Unchanged -> Ok(Nil)
        }
      })
    }
  }
}

/// The words for a reconcile that gave no reply.
fn untrusted_failure(failure: untrusted_links.Failure) -> String {
  case failure {
    untrusted_links.Refused(reason:) -> reason
    untrusted_links.Unavailable ->
      "the untrusted executor registry did not answer"
  }
}

/// Starts the executor host when the configuration serves any workspace, and
/// returns the monitor `wait` watches it by. A configuration with none starts
/// nothing and registers no name.
///
/// The host is deliberately not linked and not restarted. The workspace planes
/// it builds are not in its link set, so a host that restarted alone would leave
/// their helper pools and jobs actors running and build a second set beside
/// them on the next attach. Its death therefore ends the daemon, and the
/// ledger's recovery on the next boot turns every call it had in flight into an
/// unknown outcome.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_executor(Config(..config, workspaces: []), state_transfer.declining(), logger) == Ok(None)
/// ```
@internal
pub fn start_executor(
  config: Config,
  states: state_transfer.Endpoint,
  logger: Logger,
) -> Result(Option(ExecutorHost), String) {
  // Skip executor setup when no workspace is configured.
  case config.workspaces {
    [] -> Ok(None)
    configured -> {
      use configuration <- result.try(captured_domain_configuration(
        config.session_defaults,
        "",
      ))
      use machine <- result.try(executor_plane.machine(
        config.session_defaults,
        configuration,
        config.state_root,
        logger,
      ))
      let limits = executor_plane.scope_limits()
      use trees <- result.try(executor_plane.worktrees_of(machine, configured))
      use started <- result.try(
        executor_host.start_reporting(executor_host.Config(
          name: address.default(),
          ledger_path: config.state_root <> "/exec-ledger.db",
          limits:,
          max_result_bytes: executor_host.default_max_result_bytes,
          execution_result_bytes: executor_host.default_execution_result_bytes,
          clock: clock.from_function(ffi_os.system_time_ms),
          factory: executor_plane.factory_capturing(
            machine,
            configured,
            trees,
            state_node.capturer(config.state_node),
          ),
          states:,
        ))
        |> result.map_error(fn(error) {
          "the executor host did not start: " <> string.inspect(error)
        }),
      )
      process.unlink(started.pid)
      log.info(logger, "daemon.executor_serving", [
        field.count("workspaces", list.length(configured)),
      ])
      let platform = system_prompt.platform(ffi_os.platform())
      let names = list.map(configured, fn(workspace) { workspace.name })
      let in_trees =
        list.filter(configured, worktrees.is_worktree)
        |> list.map(fn(workspace) { workspace.name })
      let summarize = started.data.summarize
      Ok(
        Some(ExecutorHost(
          monitor: process.monitor(started.pid),
          facts: fn() {
            summarize(executor_summary_ms)
            |> result.map(fn(snapshot) {
              node_facts.executor_facts(snapshot, limits, platform, names)
              |> node_facts.with_worktrees(
                snapshot.ledger.trees,
                in_trees,
                unrecorded: worktrees.unrecorded(trees, configured),
              )
            })
            |> option.from_result
          },
          demand: machine.demand,
        )),
      )
    }
  }
}

/// Starts what this node needs to move repository states (protocol-change/107):
/// the one process that owns its state store, the endpoint the executor host and
/// the orchestrator port both serve states through, a read handle on the store
/// for senders, and the sandboxed Git that capture and apply run through. A
/// daemon that is neither executor nor orchestrator, with no workspace to serve,
/// no `[distribution]` table and no executor when it starts, keeps no store and answers `none`, so a node
/// that never moves states creates no process and runs no Git.
///
/// The store is `<state root>/states` with the default limits, a directory the
/// daemon root also makes and every session jail masks. Both carriers get the
/// same endpoint, because a daemon that is orchestrator and executor at once must
/// have one owner for the directory. The sandboxed Git is a runner of its own,
/// and a daemon that cannot start one (no sandbox helper) starts without it and
/// says so: it can still receive and relay states, and it refuses to capture or
/// apply one with a reason.
///
/// The daemon starts this before its root, so that the first session admitted
/// can already reach the store. The state root may not exist yet, so it is made
/// private here exactly as the root makes it.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_states(Config(..config, workspaces: [], membership: None), logger).git == Ok(option.None)
/// ```
@internal
pub fn start_states(
  config: Config,
  logger: Logger,
) -> Result(StateNode, String) {
  // Only a node that can be asked for a state keeps a store, and one with an
  // executor may be asked by its own projects. The rows read at start are asked
  // about as well as the roster, because the roster takes its untrusted rows from
  // the link registry, and that is empty until the links start, after this.
  case
    config.workspaces,
    config.membership,
    config.executors,
    roster.rows(executor_roster(config))
  {
    [], None, [], [] -> Ok(state_node.none())
    _, _, _, _ -> {
      use absolute <- result.try(bootstrap.absolute_path(config.state_root))
      use Nil <- result.try(bootstrap.ensure_private_directory(absolute))
      use root <- result.try(bootstrap.canonical_directory(absolute))

      // The stages and claims of copies being made belong to the process that was
      // making them, so a daemon that starts has none that are live.
      let _swept =
        simplifile.delete(root <> "/" <> spawn_seed.staging_directory)
      spawn_return.sweep(
        root,
        longest_retain_s(config.spawners),
        ffi_os.system_time_ms() / 1000,
      )

      // A capture's stage is a copy of a repository's history, and one left by a
      // daemon that was killed mid-capture will not be used again.
      state_capture.sweep(root)
      use store <- result.try(state_store.open(
        state_store.directory(root),
        state_store.default_limits,
      ))
      use service <- result.try(
        state_service.start(store, fn() { ffi_os.system_time_ms() / 1000 }),
      )
      log.info(logger, "daemon.states_serving", [])
      let #(git, credentials) = start_state_git(config, root, logger)
      Ok(state_node.StateNode(
        endpoint: state_service.endpoint(service),
        store: Some(store),
        git:,
        state_root: root,
        credentials:,
        logger:,
      ))
    }
  }
}

/// Starts the sandboxed Git that capture and apply run through, and the node's
/// credential files its jail masks. A failure is told and survived: a state
/// improves a spawn and is never a reason to refuse to boot.
fn start_state_git(
  config: Config,
  root: String,
  logger: Logger,
) -> #(Option(worktree_git.Git), List(String)) {
  let started = {
    use configuration <- result.try(captured_domain_configuration(
      config.session_defaults,
      "",
    ))
    use machine <- result.try(executor_plane.machine(
      config.session_defaults,
      configuration,
      config.state_root,
      logger,
    ))
    worktree_git.start(worktree_git.Config(
      helper_path: machine.helper_path,
      scratch: root <> "/state-git",
      state_root: root,
      credentials: machine.credentials,
      path: machine.check_path,
      demand: machine.demand,
    ))
    |> result.map(fn(git) { #(git, machine.credentials) })
  }

  // A daemon without the runner can hold states and cannot read one.
  case started {
    Ok(#(git, credentials)) -> #(Some(git), credentials)
    Error(reason) -> {
      log.warn(logger, "daemon.state_git_unavailable", [
        field.text(key: "reason", value: reason),
      ])
      #(None, [])
    }
  }
}

/// Starts the holder of the operator's Git identity when the daemon has a
/// `[distribution]` table (protocol-change/107), which is when an executor can
/// ask an owner for it. The holder reads the operator's global `user.name` and
/// `user.email` through its own sandboxed Git runner on the first lookup
/// (`client/owner_identity`), so Git never runs in the daemon's VM.
///
/// A daemon that cannot start the runner, because it has no sandbox helper or
/// its configuration does not parse, starts without the holder and says so. The
/// identity is an improvement to a remote session and never a reason to refuse
/// to boot, and a daemon with no holder answers executors with no identity.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_owner_identity(Config(..config, membership: None), logger) == Ok(Nil)
/// ```
@internal
pub fn start_owner_identity(
  config: Config,
  logger: Logger,
) -> Result(Nil, String) {
  // Only a daemon that peers can reach has anyone to answer.
  case config.membership {
    None -> Ok(Nil)
    Some(_) -> {
      let started = {
        use configuration <- result.try(captured_domain_configuration(
          config.session_defaults,
          "",
        ))
        use machine <- result.try(executor_plane.machine(
          config.session_defaults,
          configuration,
          config.state_root,
          logger,
        ))
        use root <- result.try(bootstrap.canonical_directory(config.state_root))
        use git <- result.try(
          worktree_git.start(worktree_git.Config(
            helper_path: machine.helper_path,
            scratch: root <> "/identity-git",
            state_root: root,
            credentials: machine.credentials,
            path: machine.check_path,
            demand: machine.demand,
          )),
        )
        owner_identity.start(
          owner_identity.default(),
          git,
          option.unwrap(machine.home, "/nonexistent"),
          workspace_policy.env_text,
        )
      }

      // A failure is told and survived.
      case started {
        Ok(Nil) -> Nil
        Error(reason) ->
          log.warn(logger, "daemon.owner_identity_unavailable", [
            field.text(key: "reason", value: reason),
          ])
      }

      Ok(Nil)
    }
  }
}

/// Starts this daemon's membership in the session directory's Khepri cluster
/// when the configuration has a `[directory]` table (protocol-change/083), and
/// nothing otherwise. A store marked joined is started before this returns; one
/// that has not joined is joined in the background, and until then every store
/// call is refused as no quorum. The actor is linked to the process that starts
/// the daemon's services, as the orchestrator port is.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_directory(Config(..config, directory: None), logger) == Ok(None)
/// ```
@internal
pub fn start_directory(
  config: Config,
  logger: Logger,
) -> Result(Option(member.Member), String) {
  case config.directory, config.membership {
    Some(settings), Some(membership) ->
      member.start(member.Config(
        directory: directory_path(config.state_root),
        members: members_of(config, settings),
        local: atom.to_string(node.name(node.self())),
        membership:,
        logger:,
      ))
      |> result.map(Some)
    _, _ -> Ok(None)
  }
}

/// Who the member actor takes its members from: the configured list, or the
/// ledger the daemon runs, read afresh on every tick because the seats change
/// while the daemon runs. The read is a local call to the ledger process, which
/// answers it between two messages.
fn members_of(
  config: Config,
  settings: directory_settings.Settings,
) -> member.Members {
  case config.ledger {
    None -> member.Listed(settings.members)
    Some(handle) ->
      member.Followed(read: fn() {
        ledger_service.status(handle.service, 1000)
        |> result.map(fn(status) { seats.read(status.ledger) })
        |> result.replace_error(Nil)
      })
  }
}

/// Where a member keeps its directory store.
///
/// ## Examples
///
/// ```gleam
/// assert main.directory_path("/s") == "/s/directory"
/// ```
pub fn directory_path(state_root: String) -> String {
  state_root <> "/directory"
}

/// Starts the orchestrator port when the configuration has a `[distribution]`
/// table, and registers nothing otherwise.
///
/// The port answers a peer orchestrator's question about whether this daemon's
/// catalogue holds a session. It runs whether or not this daemon lists any
/// `[orchestrators.<name>]` of its own, since an orchestrator can be asked by a
/// peer that lists it without listing that peer back. It also relays the three
/// subagent messages to `spawn_host`, which refuses all of them for a daemon with
/// no `[spawners.<name>]` and otherwise serves them from the sender's delegate
/// session, and the mail and progress of children that run on other
/// orchestrators to `child_host`, which refuses them for a daemon with no
/// `[orchestrators.<name>]`. It is linked to the
/// process that starts the daemon's services, so an abnormal exit of the port
/// ends the daemon the way the executor host's does: a daemon that silently
/// stopped answering would make every peer report it unreachable.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_orchestrator_port(Config(..config, membership: None), daemon, logger, peer, delegate, inbox, relay, movers, orchestrator_port.unreported(), state_transfer.declining()) == Ok(Nil)
/// ```
@internal
pub fn start_orchestrator_port(
  config: Config,
  daemon: root.Root(instance),
  logger: Logger,
  peer_endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  delegate_endpoint: fn(instance) -> agency.DelegateEndpoint,
  child_inbox: fn(instance) -> agency.ChildInbox,
  relay_endpoint: fn(instance) -> relayed_session.Endpoint,
  gateway_of: fn(instance) -> gateway.Gateway,
  movers: session_movers.Control,
  reads: orchestrator_port.Reads,
  states: state_transfer.Endpoint,
) -> Result(Nil, String) {
  // Skip orchestrator port setup unless membership is configured.
  case config.membership {
    None -> Ok(Nil)
    Some(membership) -> {
      use ready <- result.try(root.ready(daemon, within: 20_000))
      use domain_configuration <- result.try(captured_domain_configuration(
        config.session_defaults,
        "",
      ))
      let importer =
        session_importer.new(session_importer.Context(
          ownership: session_directory_of(config, ready.registry).ownership,
          registry: ready.registry,
          state_root: ready.state_root,
          sessions_directory: ready.sessions_directory,
          domain_configuration:,
          clock: clock.from_function(ffi_os.system_time_ms),
          orchestrators: orchestrator_roster(config),
          spawners: config.spawners,
          executors: executor_roster(config),
          logger:,
        ))
      let delegates =
        delegate_host.Context(
          registry: ready.registry,
          sessions_directory: ready.sessions_directory,
          domain_configuration:,
          generator: fn() {
            ids.generator(
              clock.from_function(ffi_os.system_time_ms),
              ffi_os.unique_positive_integer(),
            )
          },
          now_ms: ffi_os.system_time_ms,
          endpoint: delegate_endpoint,
        )
      let top =
        top_host.host(top_host.Context(
          spawners: config.spawners,
          registry: ready.registry,
          endpoint: relay_endpoint,
          sessions_directory: ready.sessions_directory,
          domain_configuration:,
          generator: delegates.generator,
          now_ms: ffi_os.system_time_ms,
          has_executor: fn(name) {
            executors.find(roster.rows(executor_roster(config)), name)
            |> result.is_ok
          },
          has_pool: fn(name) { pools.find(config.pools, name) |> result.is_ok },
          survey: fn() {
            deployment.placed(
              deployment_reach(config),
              roster.rows(executor_roster(config)),
              config.pools,
            )
          },
          check_folder: fn(path) {
            new_folder.check(path, ready.state_root)
            |> result.map_error(creations.reason_words)
          },
          record: fn(session) {
            case session_directory_of(config, ready.registry).ownership {
              None -> Ok(Nil)
              Some(ownership) ->
                case ownership.create(session) {
                  Ok(Nil) -> Ok(Nil)
                  Error(store.NoQuorum(_)) ->
                    Error("the session directory has no quorum")
                  Error(store.Mismatch(_)) ->
                    Error("the session directory holds a conflicting record")
                }
            }
          },
          covered: movers.cover,
          epoch: ready.epoch,
          gateway: gateway_of,
          owner: ready.owner,
          // A live feed is charged what a feed can hold (`root.Feed`), not what a
          // page can, so eight feeds leave the control socket its room. The permit is reserved here, in the process that
          // answers the attach, and transferred by the feed's own process,
          // because a permit is released when the process holding it exits.
          admit: fn() {
            use permit <- result.map(root.acquire(
              daemon,
              root.Feed,
              within: 1000,
            ))
            fn() { root.transfer(daemon, permit, within: 1000) }
          },
          feed_lease_ms: remote_feed.lease_ms,
        ))
      let children = delegate_host.children(delegates)
      use _started <- result.try(
        orchestrator_port.start_with_states(
          orchestrator_port.default(),
          catalogue_holds(ready.registry),
          peer_command(ready.registry, peer_endpoint),
          server.local_description(ready.registry),
          importer,
          spawn_host_seeding(
            config.spawners,
            delegate_host.resolver(delegates),
            delegate_host.releaser(delegates),
            delegate_host.existing_endpoint(delegates),
            children,
            fn(spawner, parent, site, request) {
              spawn_seed.land(
                config.state_node,
                children,
                spawner,
                parent,
                site,
                request,
              )
            },
            spawn_return.over(
              config.state_node,
              remote_spawner.state_link_to(membership),
              logger,
            ),
            logger,
          ),
          child_host(orchestrator_roster(config), ready.registry, child_inbox),
          ledger_holdings.from_catalogue(
            ready.registry,
            executor_roster(config),
          ),
          reads,
          top,
          states,
        )
        |> result.map_error(fn(error) {
          "the orchestrator port did not start: " <> string.inspect(error)
        }),
      )

      // The stable peer service shares this daemon's epoch and the same host
      // callbacks, so a negotiated operation is authorized at dispatch time.
      let build = build_identity.current()
      use _peer <- result.try(
        peer_service.start(
          peer_service.default(),
          ready.epoch,
          build.version <> "/" <> build.commit,
          top,
        )
        |> result.map_error(fn(error) {
          "the peer service did not start: " <> string.inspect(error)
        }),
      )
      log.info(logger, "daemon.orchestrator_port", [
        field.count(
          "orchestrators",
          list.length(roster.rows(orchestrator_roster(config))),
        ),
        field.count("spawners", list.length(config.spawners)),
      ])
      Ok(Nil)
    }
  }
}

/// The report this daemon gives of itself, to a peer that asks and to its own
/// `deployment.status`. Each source is a function the daemon holds and
/// `node_facts.report` calls under one deadline: the executor host's own account,
/// the registry and the movers for the orchestrator facts, and the directory
/// member for the cluster view. The start time is taken here, which is when the
/// daemon begins to answer, and uptime is the difference of two readings of this
/// node's clock.
fn node_reads(
  config: Config,
  daemon: root.Root(instance),
  executor: Option(ExecutorHost),
  movers: session_movers.Control,
) -> Result(orchestrator_port.Reads, String) {
  use ready <- result.map(root.ready(daemon, within: 20_000))
  let local = atom.to_string(node.name(node.self()))
  let identity = build_identity.current()
  let version = identity.version
  let commit = identity.commit

  // Capture ready registry, epoch, and start time.
  let epoch = ready.epoch
  let registry = ready.registry
  let started_ms = ffi_os.system_time_ms()
  orchestrator_port.Reads(
    report: fn() {
      node_facts.report(
        node_facts.Sources(
          node: local,
          build_version: version,
          build_commit: commit,
          epoch:,
          started_ms:,
          now_ms: ffi_os.system_time_ms,
          peers: fn() { listed_nodes(config) },
          orchestrator: fn() {
            orchestrator_facts(config, registry, local, movers)
          },
          executor: fn() {
            case executor {
              Some(hosted) -> hosted.facts()
              None -> None
            }
          },
          directory: fn() { directory_facts(config, local) },
        ),
      )
    },
    sessions: catalogue_page.from_catalogue(registry, executor_roster(config)),
  )
}

/// The nodes of the orchestrators and executors this daemon lists, once each and
/// in name order. With a ledger these are the nodes it links this daemon to, so
/// the list names who this daemon would dial and not only who its file pinned.
fn listed_nodes(config: Config) -> List(String) {
  list.append(
    list.map(roster.rows(orchestrator_roster(config)), fn(row) { row.node }),
    list.map(roster.rows(executor_roster(config)), fn(row) { row.node }),
  )
  |> nodes_of
}

// Each node once, in name order. A report lists at most `node_report.max_peers`
// of them, the ledger's member cap, so a list built from a roster never needs
// cutting.
fn nodes_of(nodes: List(String)) -> List(String) {
  nodes |> list.unique |> list.sort(string.compare)
}

/// What this daemon says as an orchestrator. A daemon that is none (an executor
/// in a ledger, or one with nothing listed) says nothing, as does one whose
/// registry or catalogue would not answer: a count it could not make is left out
/// and never reported as zero.
fn orchestrator_facts(
  config: Config,
  registry: manager.Manager(instance),
  local: String,
  movers: session_movers.Control,
) -> Option(node_report.OrchestratorFacts) {
  // Include orchestrator facts only when this node owns membership.
  case ownership_of(config, local) {
    None -> None
    Some(_) -> {
      let listed = executor_roster(config)
      {
        use counts <- result.try(
          manager.summary(registry) |> result.replace_error(Nil),
        )
        use placements <- result.map(ledger_holdings.placements(
          registry,
          listed,
        ))
        node_report.OrchestratorFacts(
          capacity: counts.capacity,
          occupied: counts.occupied,
          resident: counts.resident,
          // An importer is always built in `start_orchestrator_port`, so every
          // daemon that reports as an orchestrator accepts moved sessions.
          imports: node_report.Receiving,
          executor_nodes: roster.rows(listed)
            |> list.map(fn(row) { row.node })
            |> nodes_of,
          placements:,
          moves: movers.moves(),
        )
      }
      |> option.from_result
    }
  }
}

/// Starts one link keeper for each orchestrator the daemon lists
/// (protocol-change/084, phase 2), and answers them by orchestrator name.
///
/// A keeper holds the distribution connection to its orchestrator while some
/// session has a child there, reconnecting every two seconds, because the
/// orchestrator sends mail and progress of its own and cannot dial a laptop. The
/// sessions vote through `Reach.keep` (`client/remote_drain`), and the keeper
/// does nothing while nobody has. Each keeper is linked to the process that
/// starts the daemon's services, as the executor host and the port are, and
/// reads the orchestrator's pinned peer each time it looks, so a ledger that
/// re-pins a member is seen. A daemon with no `[distribution]` table has no
/// connection to keep and starts none. An orchestrator enrolled after the daemon
/// started has no keeper until the next start; its calls still dial on demand.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_link_keepers(Config(..config, membership: None), logger) == Ok(dict.new())
/// ```
@internal
pub fn start_link_keepers(
  config: Config,
  logger: Logger,
) -> Result(link_keeper.Keepers, String) {
  // Start link keepers only for a configured membership.
  case config.membership {
    None -> Ok(dict.new())
    Some(membership) -> {
      use namespace <- result.try(names.start())
      let listed = roster.rows(orchestrator_roster(config))
      use started <- result.map(
        list.try_map(listed, fn(orchestrator) {
          let address = names.new_address(namespace)
          link_keeper.start(
            link_keeper.Options(
              link: orchestrator_link(membership, orchestrator),
              after: effects.after_fn(effects.real_timers()),
            ),
            address,
          )
          |> result.map(fn(_started) { #(orchestrator.name, address) })
          |> result.map_error(fn(error) {
            "the link keeper for `"
            <> orchestrator.name
            <> "` did not start: "
            <> string.inspect(error)
          })
        }),
      )
      log.info(logger, "daemon.link_keepers", [
        field.count("keepers", list.length(started)),
      ])
      dict.from_list(started)
    }
  }
}

/// What a keeper does about one orchestrator's connection: reads the connection
/// set, and connects within a bound shorter than a beat. The peer is resolved at
/// each use, because a ledger can pin a member after the daemon started.
fn orchestrator_link(
  membership: distribution.Membership,
  orchestrator: orchestrators.Orchestrator,
) -> link_keeper.Link {
  link_keeper.Link(
    connected: fn() {
      case distribution.peer(membership, orchestrator.node) {
        Ok(peer) -> distribution.is_connected(peer)
        Error(_) -> False
      }
    },
    connect: fn() {
      // Connect to remote distribution peer for orchestrator.
      case distribution.peer(membership, orchestrator.node) {
        Ok(peer) -> {
          let _outcome = distribution.connect(peer, 1500)
          Nil
        }
        Error(_) -> Nil
      }
    },
  )
}

/// Starts the release drainer when the configuration has a `[distribution]`
/// table, and starts nothing otherwise (protocol-change/084, phase 2).
///
/// Deleting a parent session that started subagents on another orchestrator
/// leaves one row for each orchestrator that may hold a child
/// (`client/remote_release`). The rows belong to no session, so their drainer is
/// the daemon's: a third instance of the outbox drainer, started beside the
/// orchestrator port and linked to the process that starts the daemon's
/// services. It reads the rows through the registry, tells each orchestrator,
/// and settles a row when the orchestrator answers. The registry rings it
/// when a deletion writes a row, because it sleeps while nothing is owed.
///
/// ## Examples
///
/// ```gleam
/// // assert main.start_release_drain(Config(..config, membership: None), daemon, logger) == Ok(Nil)
/// ```
@internal
pub fn start_release_drain(
  config: Config,
  daemon: root.Root(instance),
  logger: Logger,
) -> Result(Nil, String) {
  // Establish release drain process for coordinating session handoffs.
  case config.membership {
    None -> Ok(Nil)
    Some(membership) -> {
      use ready <- result.try(root.ready(daemon, within: 20_000))
      use namespace <- result.try(names.start())
      let name = names.new_address(namespace)
      let options =
        peer_outbox_drain.over(
          remote_release.pass(
            fn() {
              manager.remote_releases(ready.registry)
              |> result.map_error(string.inspect)
            },
            fn(release) {
              manager.settle_remote_release(ready.registry, release)
              |> result.map_error(string.inspect)
            },
            remote_spawner.release_over(membership, orchestrator_roster(config)),
            logger,
          ),
          effects.after_fn(effects.real_timers()),
        )
      use _started <- result.try(
        peer_outbox_drain.start(options, name)
        |> result.map_error(fn(error) {
          "the release drainer did not start: " <> string.inspect(error)
        }),
      )
      manager.on_releases_owed(ready.registry, fn() {
        peer_outbox_drain.ring(name)
      })
      log.info(logger, "daemon.release_drain", [])
      Ok(Nil)
    }
  }
}

/// What a directory member says: the cluster as it sees it, and whether its own
/// copy is current. The copy is confirmed by a fence and a read of this node's
/// own migration marker, so a member that has lost its quorum says `Unconfirmed`
/// instead of describing a cluster it can no longer vouch for.
fn directory_facts(
  config: Config,
  local: String,
) -> Option(node_report.DirectoryFacts) {
  case config.directory, config.member {
    Some(_), Some(handle) ->
      Some(
        node_facts.directory_facts(
          fn() { member.status_within(handle, node_facts.status_ms) },
          fn() { store.confirm_current(local, node_facts.confirm_ms) },
        ),
      )
    Some(_), None | None, Some(_) | None, None -> None
  }
}

/// Forwards one peer-mail command from another orchestrator to a session
/// resident here, the way the control commands reach the same session
/// (`server.peer_endpoint`): resolve the identity with the manager and call the
/// session's own endpoint. A session that is not resident but that this
/// catalogue holds and can open answers `peer_mail.not_open_reason`, which the
/// sender turns back into `NotOpen` and waits on. One this catalogue does not
/// hold, or that its owner archived, answers `peers.not_running`, a refusal,
/// because a message will never cause it to open.
///
/// ## Examples
///
/// ```gleam
/// // main.peer_command(ready.registry, fn(resident) { Some(resident.peer) })("0198...", command)
/// ```
@internal
pub fn peer_command(
  registry: manager.Manager(instance),
  endpoint: fn(instance) -> Option(peer_mail.Endpoint),
) -> fn(String, peer_mail.Command) -> Result(JsonValue, String) {
  fn(session, command) {
    case manager.resolve(registry, session) {
      Error(_) ->
        case server.standing(registry, session) {
          server.Unopened | server.Handed -> Error(peer_mail.not_open_reason)
          server.Archived | server.Unheld -> Error(peers.not_running)
        }
      Ok(resident) ->
        case endpoint(resident) {
          None -> Error("peer_service_unavailable")
          Some(found) -> found.call(command) |> peer_mail.plain
        }
    }
  }
}

/// The functions the orchestrator port calls for the four subagent messages
/// (protocol-change/084). Each one judges the sender first: the node the message
/// came from must be the node of a configured `[spawners.<name>]`, or the
/// answer is `UnknownSpawner`, which is also what a daemon with no spawners
/// says to every node.
///
/// A message from a configured spawner is served by the Agency of that spawner's
/// delegate session for the parent the message names. `delegates` finds that
/// Agency, creating or opening the session as needed (`delegate_host.resolver`),
/// and a refusal it returns is the answer. The spawner's table supplies the
/// terms the Agency judges the spawn by: the tool ceiling, the depth and the
/// deadlines. A join and a run end need no terms, because they concern children
/// the Agency already holds.
///
/// A release is served by `releasing` and not by `delegates`: it finds the
/// session the pair already has and creates none, which `delegates` would do
/// for a pair with no row (`delegate_host.releaser`). A send into a child and a
/// decision about its request are served by `existing` for the same reason
/// (`delegate_host.existing_endpoint`), and a pair with no open session answers
/// that it holds no such child. The sender is judged the
/// same way, so a node no spawner names is refused first.
///
/// A page of a child's transcript (protocol-change/090) is served by
/// `existing`, which finds the Agency of a session the pair already has and
/// is resident, and creates and opens nothing (`delegate_host.existing_endpoint`).
/// The spawner's table is asked first: `transcript = "hidden"`, the default,
/// refuses with `TranscriptHidden` before any session is looked at. A pair
/// with no open session is refused as holding no such child.
///
/// ## Examples
///
/// ```gleam
/// // main.spawn_host([], delegates, releasing, existing, logger).run_ended(origin, operation)
/// // -> Error(remote_spawn.UnknownSpawner(origin.node))
/// ```
@internal
pub fn spawn_host(
  configured: List(spawners.Spawner),
  delegates: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(agency.DelegateEndpoint, remote_spawn.SpawnRefusal),
  releasing: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(Int, remote_spawn.SpawnRefusal),
  existing: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(Option(agency.DelegateEndpoint), remote_spawn.SpawnRefusal),
  logger: Logger,
) -> orchestrator_port.SpawnHost {
  spawn_host_seeding(
    configured,
    delegates,
    releasing,
    existing,
    delegate_host.no_children(),
    fn(spawner, parent, site, request) {
      spawn_seed.land(
        state_node.none(),
        delegate_host.no_children(),
        spawner,
        parent,
        site,
        request,
      )
    },
    spawn_return.none(),
    logger,
  )
}

/// `spawn_host` for a daemon that takes a workspace with a spawn
/// (protocol-change/107). `seeded` judges a request before the Agency is asked to
/// start anything: it passes a request with no state through untouched, refuses one
/// the spawner's `seed` does not allow, answers `StateMissing` when the state is not
/// all in the store, and otherwise puts the state where the child will work and
/// returns the request the Agency serves (`client/spawn_seed.land`). For a
/// spawner placed on an executor or a pool that is a session of the child's own,
/// made through `children`, with its workspace filled, and the child is started in
/// it, so that a child's first turn is never before its workspace is whole.
///
/// `returning` is the other end of a seeded child's life
/// (`client/spawn_return`): a spawn that was handed a state is remembered once it
/// has started, and each entry of a join is passed through it, so a finished child's
/// commits are captured and sent to the parent's machine before the entry is
/// answered. A join, a message into a child and the end of a run reach a seeded
/// child's own session through `children` (`client/child_join`).
///
/// ## Examples
///
/// ```gleam
/// // main.spawn_host_seeding([], delegates, releasing, existing, seeded, spawn_return.none(), logger)
/// ```
@internal
pub fn spawn_host_seeding(
  configured: List(spawners.Spawner),
  delegates: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(agency.DelegateEndpoint, remote_spawn.SpawnRefusal),
  releasing: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(Int, remote_spawn.SpawnRefusal),
  existing: fn(spawners.Spawner, remote_spawn.Parent) ->
    Result(Option(agency.DelegateEndpoint), remote_spawn.SpawnRefusal),
  children: delegate_host.ChildSessions,
  seeded: fn(
    spawners.Spawner,
    remote_spawn.Parent,
    remote_spawn.CallSite,
    remote_spawn.Request,
  ) -> Result(spawn_seed.Landed, remote_spawn.SpawnRefusal),
  returning: spawn_return.Returning,
  logger: Logger,
) -> orchestrator_port.SpawnHost {
  // The functions the closures below use, projected once so that none of them
  // holds on to the whole record it came from.
  let session_of = returning.session_of
  let remember_child = returning.remember
  let resident_child = children.resident
  let live_children = children.live
  let release_child = children.release
  let spawner_of = fn(origin: remote_spawn.Origin) {
    spawners.by_node(configured, origin.node)
    |> result.replace_error(remote_spawn.UnknownSpawner(node: origin.node))
  }
  let serving = fn(origin: remote_spawn.Origin) {
    use spawner <- result.try(spawner_of(origin))
    use endpoint <- result.map(delegates(spawner, origin.parent))
    #(spawner, endpoint)
  }

  // A message about a child that exists is served by the pair's session if it
  // is open, and never by a new one: a stale card answered after the session was
  // deleted must not open a session only to be refused.
  let serving_existing = fn(origin: remote_spawn.Origin) {
    use spawner <- result.try(
      spawners.by_node(configured, origin.node)
      |> result.replace_error(remote_spawn.UnknownSpawner(node: origin.node)),
    )
    use found <- result.try(existing(spawner, origin.parent))
    option.to_result(
      found,
      remote_spawn.InvalidArgument(
        reason: "this orchestrator holds no such child for that parent",
      ),
    )
  }

  // A message about one child goes to the session that child runs in: its own,
  // when it was seeded onto an executor, and the pair's otherwise.
  let serving_child = fn(origin: remote_spawn.Origin, child: agent.Handle) {
    use spawner <- result.try(
      spawners.by_node(configured, origin.node)
      |> result.replace_error(remote_spawn.UnknownSpawner(node: origin.node)),
    )

    // The child's own session when it has one, and the pair's when it has not. A
    // record that cannot be read leaves the question open, and the sender asks
    // again.
    case session_of(spawner, origin.parent, child) {
      spawn_return.OwnSession(name:) -> {
        use opened <- result.try(resident_child(spawner, origin.parent, name))
        option.to_result(
          opened,
          remote_spawn.InvalidArgument(
            reason: "this orchestrator holds no such child for that parent",
          ),
        )
      }
      spawn_return.Unseeded -> serving_existing(origin)
      spawn_return.Unreadable -> Error(unplaced_child())
    }
  }
  orchestrator_port.SpawnHost(
    spawn: fn(origin, call_site, depth, parent_tools, request) {
      let outcome = {
        // A state is judged first, so a spawner that may not send one leaves no
        // session and no copy behind.
        use spawner <- result.try(spawner_of(origin))
        use landed <- result.try(seeded(
          spawner,
          origin.parent,
          call_site,
          request,
        ))

        // A seeded child on an executor starts in the session its workspace was
        // put in, and any other child in the pair's.
        use endpoint <- result.try(case landed.session {
          Some(own) -> Ok(own)
          None -> result.map(serving(origin), fn(found) { found.1 })
        })

        let started =
          endpoint.spawn(
            remote_spawn.Delegation(
              parent: origin.parent,
              depth:,
              parent_tools:,
              terms: delegate_host.terms_of(spawner),
            ),
            call_site,
            landed.request,
          )

        // A session made for a child that was then refused holds a slot and a
        // worktree for nothing, so a definitive refusal ends it.
        use spawned <- result.map(
          unstarted_ended(started, landed.session, fn() {
            case request.state {
              Some(state) ->
                release_child(
                  spawner,
                  origin.parent,
                  spawn_seed.name_of(call_site, state),
                )
              None -> Ok(0)
            }
          }),
        )

        // A child that was handed a state is remembered once it exists, so that
        // its commits can be returned when it has finished. A resend of the same
        // spawn remembers the same child again.
        case request.state {
          Some(state) ->
            remember_child(
              spawner,
              origin.parent,
              call_site,
              state,
              spawned.handle,
            )
          None -> Nil
        }

        spawned
      }

      // Include admission refusals before a session is found; the minter and
      // its ordinal identify which spawn within the call was refused.
      case outcome {
        Error(refusal) ->
          case remote_spawn.refusal_class(refusal) {
            Some(class) ->
              log.warn(logger, "remote_spawn.receiver_refused", [
                field.text("class", class),
                field.ident(
                  "operation",
                  ids.op_id_to_string(call_site.operation),
                ),
                field.text("peer", origin.node),
                field.text("step", call_site.step_id),
                field.count("source_index", call_site.source_index),
                ..case call_site.minter {
                  agent.ToolCall -> [field.text("minter", "tool")]
                  agent.Program(ordinal) -> [
                    field.text("minter", "program"),
                    field.count("program_ordinal", ordinal),
                  ]
                }
              ])
            None -> Nil
          }
        Ok(_) -> Nil
      }

      outcome
    },
    join: fn(origin, handles, within_ms) {
      use spawner <- result.try(spawner_of(origin))

      // A finished child that was handed a state has its commits returned
      // before it is reported finished, and a seeded child on an executor is
      // asked in its own session.
      child_join.join(
        child_join.Joining(
          spawner:,
          parent: origin.parent,
          pair: fn() { result.map(serving(origin), fn(found) { found.1 }) },
          children:,
          returning:,
          logger:,
        ),
        handles,
        within_ms,
      )
    },
    run_ended: fn(origin, operation) {
      use spawner <- result.try(spawner_of(origin))

      // The children that run in sessions of their own end with the run, and they
      // are stopped first and whatever becomes of the pair's session: a spawner
      // whose seeded children fill its cap cannot make the pair's session, and
      // the children must not be left running for that. Their sessions are kept,
      // because a child the run owned can still be joined and its commits
      // returned, and a join ends the session.
      use live <- result.try(live_children(spawner, origin.parent))
      use from_children <- result.try(
        list.try_fold(live, 0, fn(total, each) {
          each.run_ended(operation) |> result.map(fn(more) { total + more })
        }),
      )
      use #(_spawner, endpoint) <- result.try(serving(origin))
      endpoint.run_ended(operation)
      |> result.map(fn(more) { from_children + more })
    },
    release: fn(origin) {
      use spawner <- result.try(spawner_of(origin))
      releasing(spawner, origin.parent)
    },
    send: fn(origin, child, message_id, text) {
      use endpoint <- result.try(serving_child(origin, child))
      endpoint.send(origin.parent, child, message_id, text)
    },
    resolve: fn(origin, child, escalation_id, decision, expected_seq, decider) {
      use endpoint <- result.try(serving_child(origin, child))
      endpoint.resolve(
        origin.parent,
        child,
        escalation_id,
        decision,
        expected_seq,
        decider,
      )
    },
    history: fn(origin, child, cursor, limit) {
      use spawner <- result.try(spawner_of(origin))

      // Validate allowed transcript forwarding modes.
      use Nil <- result.try(case spawner.transcript {
        spawners.Visible -> Ok(Nil)
        spawners.Hidden -> Error(remote_spawn.TranscriptHidden)
      })

      // The child's own session when it has one, and the pair's session when it
      // is open, answer the read; a closed pair's session holds no child to read.
      use found <- result.try(case session_of(spawner, origin.parent, child) {
        spawn_return.OwnSession(name:) ->
          resident_child(spawner, origin.parent, name)
        spawn_return.Unseeded -> existing(spawner, origin.parent)
        spawn_return.Unreadable -> Error(unplaced_child())
      })

      // Query history on the child's endpoint if found.
      case found {
        Some(endpoint) -> endpoint.history(origin.parent, child, cursor, limit)
        None ->
          Error(remote_spawn.InvalidArgument(
            reason: child.strand
            <> " is not a child this orchestrator holds open for the parent",
          ))
      }
    },
  )
}

/// The longest `retain_s` of the configured spawners, in seconds, or the default
/// when there are none. A child's records are kept this long, which is how long its
/// delegate session is kept with no message from its spawner and so as long as
/// anything can still ask about it.
fn longest_retain_s(configured: List(spawners.Spawner)) -> Int {
  list.fold(configured, spawners.default_retain_s, fn(longest, each) {
    int.max(longest, each.retain_s)
  })
}

/// What a message about a child is told when this orchestrator cannot yet say
/// where the child runs, because its record cannot be read.
fn unplaced_child() -> remote_spawn.SpawnRefusal {
  remote_spawn.NotYetOpen(
    reason: "this orchestrator cannot tell where that child runs yet; ask again",
  )
}

/// Ends the session made for a child whose start was refused, and answers the
/// start as it was.
///
/// A child that started has its session; one that did not, and was refused, would
/// hold a slot against the spawner's `max_sessions` and a worktree on the executor
/// for nothing, until the parent was deleted. The sender takes every refusal but
/// two as final (`remote_spawner.answer`), a `StoreFailure` among them, so no ask
/// follows to use the session. Only `NotYetOpen` and `StateMissing` ask the sender
/// to come again and leave the session for that ask. A child in the pair's session
/// has no session of its own to end.
fn unstarted_ended(
  started: Result(a, remote_spawn.SpawnRefusal),
  own: Option(agency.DelegateEndpoint),
  release: fn() -> Result(Int, remote_spawn.SpawnRefusal),
) -> Result(a, remote_spawn.SpawnRefusal) {
  case started, own {
    Error(refusal), Some(endpoint) ->
      case seed_landing.asks_again(refusal) {
        True -> started

        // A resend whose child has begun is not a child that was refused: a failure
        // of the Agency's answer must not end the session of a running child, so the
        // sender asks again and is answered by the child it already has.
        False ->
          case endpoint.fresh() {
            session_states.Begun ->
              Error(remote_spawn.NotYetOpen(
                reason: "the child has begun in its session; ask again for its answer",
              ))
            session_states.Fresh | session_states.Unreadable -> {
              let _released = release()
              started
            }
          }
      }
    _, _ -> started
  }
}

/// The functions the orchestrator port calls for what a child on another
/// orchestrator sends its parent here (protocol-change/084, phase 2). Each one
/// finds the parent session the message names and applies the parent's Agency,
/// and each refuses a message that did not come from the orchestrator that runs
/// the child.
///
/// The origin is judged by the Agency, which finds the stub the message is about
/// and so knows which `[orchestrators.<name>]` stands for the sender. This
/// function supplies the roster's half of that judgement: given an
/// orchestrator's name, whether its configured node is the node the message came
/// from. A name the roster no longer lists is not the sender. The session is
/// found as `peer_command` finds one. A session this catalogue holds but has
/// not opened is `ParentSessionNotOpen`, which the sender asks again about, and
/// one it does not hold is `UnknownChild`, which it does not.
///
/// ## Examples
///
/// ```gleam
/// // main.child_host(roster, registry, fn(resident) { resident.inbox }).mail(origin, child, "7b1c", "done")
/// ```
@internal
pub fn child_host(
  configured: Roster(orchestrators.Orchestrator),
  registry: manager.Manager(instance),
  inbox: fn(instance) -> agency.ChildInbox,
) -> orchestrator_port.ChildHost {
  let admits = fn(origin: remote_spawn.Origin) {
    fn(name) {
      case orchestrators.find(roster.rows(configured), name) {
        Ok(orchestrator) -> orchestrator.node == origin.node
        Error(Nil) -> False
      }
    }
  }
  let resolving = fn(origin: remote_spawn.Origin) {
    case manager.resolve(registry, origin.parent.session) {
      Ok(resident) -> Ok(inbox(resident))
      Error(_) ->
        case server.standing(registry, origin.parent.session) {
          server.Unopened | server.Handed ->
            Error(remote_mail.ParentSessionNotOpen)
          server.Archived | server.Unheld -> Error(remote_mail.UnknownChild)
        }
    }
  }
  orchestrator_port.ChildHost(
    mail: fn(origin, child, message_id, text) {
      use found <- result.try(resolving(origin))
      found.mail(origin.parent, child, message_id, text, admits(origin))
    },
    progress: fn(origin, child, glance) {
      use found <- result.try(resolving(origin))
      found.progress(origin.parent, child, glance, admits(origin))
    },
    escalation: fn(origin, child, record) {
      use found <- result.try(resolving(origin))
      found.escalation(origin.parent, child, record, admits(origin))
    },
  )
}

/// Whether this daemon's catalogue holds a session, in any state and any
/// visibility: `Owned` for a `reserved` or `saved` registration, archived or
/// not, `NotOwned` when the catalogue has no such identity, and `Error(Nil)`
/// when the registry could not answer. A `reserved` row counts because a
/// creation retried under its original key has to land on the orchestrator that
/// reserved it.
///
/// A session this catalogue handed to another orchestrator is `Moved` and names
/// it. The registration is still here, but only as the tombstone that records
/// whom the session went to, so the answer says so and not `Owned`: a peer that
/// asked whether this daemon holds the session is told where it went.
///
/// ## Examples
///
/// ```gleam
/// // main.catalogue_holds(ready.registry)("0198c0de-0000-7000-8000-000000000001")
/// ```
@internal
pub fn catalogue_holds(
  registry: manager.Manager(instance),
) -> fn(String) -> Result(orchestrator_port.Ownership, Nil) {
  fn(id) {
    case manager.get(registry, id) {
      Ok(_) ->
        case manager.custody(registry, id) {
          Ok(catalogue.Moved(to:, ..)) -> Ok(orchestrator_port.Moved(to:))
          Ok(catalogue.Resident)
          | Ok(catalogue.Moving(..))
          | Ok(catalogue.Imported(..)) -> Ok(orchestrator_port.Owned)
          Error(_) -> Error(Nil)
        }
      Error(manager.Catalogue(catalogue.Missing)) ->
        Ok(orchestrator_port.NotOwned)
      Error(_) -> Error(Nil)
    }
  }
}

/// How one session reaches the other orchestrators it may start children on
/// (protocol-change/084). A daemon with no distribution reaches none. A session
/// may start a child elsewhere only while its owner holds it alone, which is the
/// test default peer links already use, asked at each spawn because inviting a
/// member changes the answer.
///
/// A delegate session is held by this daemon's owner alone, so that test would
/// offer it every orchestrator. Its children may spawn only where the spawner's
/// `spawn_on` says (phase 4), so its reach is narrowed to that list and offered
/// when the list names one. A delegate session whose spawner was removed, or
/// whose marker cannot be read, reaches none: nothing is offered that the policy
/// cannot vouch for.
fn reach_of(
  config: Config,
  registry: manager.Manager(instance),
  session: String,
  logger: Logger,
) -> Option(remote_reach.Reach) {
  case config.membership, manager.delegate_of(registry, session) {
    None, _ -> None
    Some(membership), Ok(None) ->
      Some(remote_spawner.over_distribution(
        membership,
        orchestrator_roster(config),
        config.keepers,
        session,
        fn() { list.contains(manager.unshared_sessions(registry), session) },
        config.state_node.store,
        local_capture(config),
        local_apply(config),
        logger,
      ))
    Some(membership), Ok(Some(marker)) ->
      spawners.find(config.spawners, marker.spawner)
      |> option.from_result
      |> option.map(fn(spawner) {
        remote_spawner.over_distribution(
          membership,
          orchestrator_roster(config),
          config.keepers,
          session,
          fn() { True },
          config.state_node.store,
          local_capture(config),
          local_apply(config),
          logger,
        )
        |> remote_reach.restricted(spawner.spawn_on)
      })
    Some(_), Error(_) -> None
  }
}

/// How a session of this daemon captures a workspace on this machine into the
/// daemon's state store (protocol-change/107), or `None` when the daemon keeps no
/// store or could not start a sandboxed Git.
///
/// The commit author of a snapshot of uncommitted work is the operator's own
/// global identity (`client/owner_identity`), so the snapshot is made by the name
/// the operator's commits are. A daemon with no identity captures a clean
/// workspace and refuses a dirty one, rather than invent an author.
fn local_capture(
  config: Config,
) -> Option(fn(String) -> Result(state_object.State, String)) {
  option.map(state_node.capturer(config.state_node), fn(capturer) {
    fn(directory) {
      let identity =
        option.unwrap(
          owner_identity.lookup(owner_identity.default(), 5000),
          git_identity.Identity(None, None),
        )
      state_capture.capture(capturer, directory, identity, state_object.Full)
    }
  })
}

/// How a session of this daemon applies the commits a finished child returned into
/// the repository its workspace is (protocol-change/107, "Return"), or `None` when
/// the daemon keeps no store or could not start a sandboxed Git. The session's
/// assembly runs it behind the workspace's gate.
fn local_apply(
  config: Config,
) -> Option(
  fn(String, state_object.State, state_object.State, String) ->
    Result(#(String, Int), String),
) {
  case config.state_node.store, config.state_node.git {
    Some(store), Some(git) ->
      Some(return_apply.from_store(store, git, config.state_node.logger))
    None, _ | _, None -> None
  }
}

/// The deepest spawn a session's Agency admits, or `None` for the Agency's own
/// default.
///
/// Only a delegate session has one: its spawner's `max_depth`, so that a child
/// that the ceiling gave `agent_spawn` can use it, and a child at the limit
/// cannot (protocol-change/084, phase 4). A session whose spawner was removed,
/// or whose marker cannot be read, keeps the default of one, which admits no
/// spawn from a child.
///
/// ## Examples
///
/// ```gleam
/// // main.depth_cap_of(registry, spawners, delegate_session_id) == Some(2)
/// ```
@internal
pub fn depth_cap_of(
  registry: manager.Manager(instance),
  configured: List(spawners.Spawner),
  id: String,
) -> Option(Int) {
  case manager.delegate_of(registry, id) {
    Ok(Some(marker)) ->
      spawners.find(configured, marker.spawner)
      |> option.from_result
      |> option.map(fn(spawner) { spawner.max_depth })
    Ok(None) | Error(_) -> None
  }
}

/// Resolves a session's stored agency limits, clamping depth_cap for delegate sessions.
fn agency_limits_of(
  registry: manager.Manager(instance),
  configured: List(spawners.Spawner),
  id: String,
) -> agency_limits.AgencyLimits {
  // Read per-session agency overrides from the catalogue, falling back to defaults.
  let stored = case manager.agency_limits(registry, id) {
    Ok(limits) -> limits
    Error(_) -> agency_limits.empty
  }

  // Delegate sessions enforce their spawner's configured max_depth ceiling.
  case depth_cap_of(registry, configured, id) {
    Some(max_depth) ->
      agency_limits.AgencyLimits(
        ..stored,
        depth_cap: Some(agency_limits.BoundedDepth(max_depth)),
      )
    None -> stored
  }
}

/// The directory the control socket asks when its own catalogue misses. With no
/// distribution there is nobody to ask and the directory answers `Unknown`.
///
/// A directory member reads its copy of the owner record instead of asking its
/// peers, and on an orchestrator (a daemon that places sessions on executors)
/// it also carries the record writes; an executor member builds none, which is
/// how it is held to never writing (protocol-change/083).
fn session_directory_of(
  config: Config,
  registry: manager.Manager(instance),
) -> session_directory.Directory {
  // Determine session directory configuration based on cluster membership.
  case config.membership {
    None -> session_directory.none()
    Some(membership) -> {
      let local = atom.to_string(node.name(node.self()))

      // Resolve base voter configuration from settings.
      let base = case config.directory {
        Some(_) ->
          session_directory.khepri(
            orchestrator_roster(config),
            local,
            catalogue_holds(registry),
            store.read,
          )
        None ->
          session_directory.peers(
            orchestrator_roster(config),
            catalogue_holds(registry),
            session_directory.over_distribution(membership),
          )
      }

      let connected =
        base
        |> session_directory.with_reach(remote_peer.over_distribution(
          membership,
        ))
        |> session_directory.describing(session_directory.description_over(
          membership,
        ))
        |> session_directory.activating(session_directory.activation_over(
          membership,
        ))
        |> session_directory.settling(session_directory.settle_over(
          membership,
          orchestrator_roster(config),
        ))

      // Choose the directory handle according to member and ownership state.
      case config.directory, config.member {
        Some(_), Some(handle) ->
          session_directory.as_member(
            connected,
            ownership_of(config, local),
            fn() { member.status(handle) },
          )
        _, _ -> connected
      }
    }
  }
}

/// How `deployment.status` connects to the nodes of this daemon's own
/// configuration: over the distribution it started, under its own node name. A
/// daemon with no `[distribution]` table has no peers to connect to. The host
/// name is read here, once, so a reply never makes the call.
fn deployment_reach(config: Config) -> deployment.Reach {
  let self = atom.to_string(node.name(node.self()))

  // Determine network reach from distribution cluster mode.
  let reach = case config.membership {
    Some(membership) -> deployment.over(membership, self)
    None -> deployment.alone(self)
  }

  // Set peer name from membership ledger if enrolled.
  let reach = case config.ledger {
    Some(handle) -> deployment.named(reach, handle.name)
    None -> reach
  }

  deployment.Reach(
    ..reach,
    host: ffi_os.host_name() |> option.from_result,
    spawners: config.spawners,
  )
}

/// The executors this daemon uses: the `[executors.<name>]` rows of its file
/// and, when it runs from a ledger, a row for each executor the ledger links it
/// to (protocol-change/086, phase 2). A part of the daemon that outlives a
/// request holds the roster and reads it at the moment it decides, so an
/// executor enrolled or revoked while the daemon runs is seen by the next
/// decision. A daemon without a ledger has the rows of its file, as before.
fn executor_roster(config: Config) -> Roster(executors.Executor) {
  let startup = config.executors
  let links = config.links

  // The closure keeps the two values it reads, and not the whole `Config`.
  case config.ledger {
    Some(handle) ->
      ledger_rows.executor_roster_over(handle.service, handle.local, fn() {
        written_executors(startup, links)
      })
    None -> roster.reading(fn() { written_executors(startup, links) })
  }
}

/// The executor rows the operator wrote, as they are now: the trusted rows read
/// at start, and the untrusted rows the registry holds, which `executors.reload`
/// changes (protocol-change/116). A `Config` with no registry has the rows it
/// was read with. Rows are sorted by name.
fn written_executors(
  startup: List(executors.Executor),
  links: Option(untrusted_links.Registry),
) -> List(executors.Executor) {
  // Only the registry knows the untrusted rows once startup has prepared it.
  case links {
    None -> startup
    Some(registry) ->
      list.filter(startup, fn(row) { row.trust == executors.Trusted })
      |> list.append(untrusted_links.rows(registry))
      |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
  }
}

/// What `executors.reload` runs (protocol-change/116), or `None` for a daemon
/// that has no configuration file or no registry of links. The file is read and
/// decoded inside the registry's process, so two reloads apply in order.
///
/// ## Examples
///
/// ```gleam
/// // main.executors_reload_for(config, "/home/u/.loom/loom.toml")
/// ```
@internal
pub fn executors_reload_for(
  config: Config,
  configuration: String,
) -> Option(server.ExecutorsReload) {
  case configuration, config.links {
    "", _ | _, None -> None
    path, Some(registry) ->
      Some(
        server.ExecutorsReload(reload: fn() {
          untrusted_links.reconcile(registry, fn() { reloaded(config, path) })
          |> result.map(executor_reload.encode)
          |> result.map_error(fn(failure) {
            case failure {
              untrusted_links.Refused(reason:) -> server.ReloadInvalid(reason)
              untrusted_links.Unavailable ->
                server.ReloadUnavailable(untrusted_failure(failure))
            }
          })
        }),
      )
  }
}

/// Reads the file a daemon started from and decides what a reload may apply of
/// it: the whole document must decode as a start would decode it, the
/// `[executor_link]` table must be one `executor_reload.link_rule` allows, and
/// no untrusted row may take the name of an executor the ledger enrols, which
/// the written row would shadow.
fn reloaded(
  config: Config,
  path: String,
) -> Result(untrusted_links.Wanted, String) {
  use text <- result.try(
    simplifile.read(path)
    |> result.map_error(fn(error) {
      path <> " is unreadable: " <> string.inspect(error)
    }),
  )
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(fn(error) {
      path <> ": invalid daemon configuration: " <> string.inspect(error)
    }),
  )
  use #(decoded, _limits, _numbers) <- result.try(decode_startup(
    config,
    document,
    path,
    log.discard(),
  ))
  use credentials <- result.try(link_table_allowed(config, decoded))
  use Nil <- result.map(unshadowed(config, decoded.executors))
  untrusted_links.Wanted(rows: decoded.executors, credentials:)
}

/// Applies `executor_reload.link_rule` to the table this daemon started with
/// and the table of the new file, with their paths made canonical.
///
/// The directories a table may name are the ones that existed when the first
/// jail policy was built, which `ensure_vm_homes` returned at start and
/// `Config.vm_directories` keeps. A directory that was only created later is
/// masked from no jail already built, so it is not one of them.
/// A daemon that started with no table may take a proposed one, and then every
/// file of it must resolve, because the rule is a prefix test on the resolved
/// path and a path that could not be resolved, such as `vm/../../elsewhere/k`
/// for a file that is not there yet, would pass it as written. A table the
/// daemon started with is compared for equality, so a path that no longer
/// resolves is compared as written.
///
/// The answer is the table the links dial with, and it is the table that was
/// checked. A table the daemon started with is used with its paths unchanged.
/// A proposed one is used with the canonical paths that the rule saw, so a
/// path that goes through a link in the vm home cannot be repointed after the
/// check and make a link read from somewhere else at its next dial.
fn link_table_allowed(
  config: Config,
  decoded: Config,
) -> Result(Option(ffi_tls_stream.Credentials), String) {
  use proposed <- result.try(proposed_table(config, decoded))
  use Nil <- result.map(
    executor_reload.link_rule(
      option.map(config.untrusted.link, resolved_credentials),
      proposed,
      untrusted_rows_of(decoded),
      config.vm_directories,
    )
    |> result.map_error(fn(reason) { "executors.reload: " <> reason }),
  )

  // A started table passed the rule only by equality or by being dropped with
  // no row to dial, so it is never replaced by what the new file says.
  option.or(config.untrusted.link, proposed)
}

/// Whether the decoded file holds an untrusted row, which `link_rule` needs to
/// tell the removal of the last guest from a table dropped under a live row.
fn untrusted_rows_of(decoded: Config) -> executor_reload.UntrustedRows {
  case list.any(decoded.executors, fn(row) { row.trust != executors.Trusted }) {
    True -> executor_reload.SomeUntrustedRows
    False -> executor_reload.NoUntrustedRows
  }
}

/// The proposed `[executor_link]` table with its paths made canonical. A daemon
/// that started with no table is the one that applies a proposed table by
/// prefix, so each of its files must resolve and the first that does not is
/// named in the refusal.
fn proposed_table(
  config: Config,
  decoded: Config,
) -> Result(Option(ffi_tls_stream.Credentials), String) {
  // The start's own table is compared by equality, so it needs no strictness.
  case config.untrusted.link, decoded.untrusted.link {
    None, Some(table) -> {
      use ca <- result.try(resolved_strictly(table.ca))
      use certificate <- result.try(resolved_strictly(table.certificate))
      use key <- result.map(resolved_strictly(table.key))
      Some(ffi_tls_stream.Credentials(ca:, certificate:, key:))
    }
    Some(_), proposed | None, proposed ->
      Ok(option.map(proposed, resolved_credentials))
  }
}

/// A path made canonical, or as written when it cannot be resolved, which is
/// right only where the path is compared for equality with itself.
fn resolved(path: String) -> String {
  bootstrap.canonical_path(path) |> result.unwrap(path)
}

/// A path made canonical, or the refusal that names the file that cannot be.
fn resolved_strictly(path: String) -> Result(String, String) {
  bootstrap.canonical_path(path)
  |> result.map_error(fn(_) {
    "executors.reload: [executor_link] names "
    <> path
    <> ", which cannot be resolved to a path; make the file first or restart the daemon to apply a new [executor_link]"
  })
}

/// The three files of an `[executor_link]` table, each made canonical.
fn resolved_credentials(
  credentials: ffi_tls_stream.Credentials,
) -> ffi_tls_stream.Credentials {
  ffi_tls_stream.Credentials(
    ca: resolved(credentials.ca),
    certificate: resolved(credentials.certificate),
    key: resolved(credentials.key),
  )
}

/// Refuses an untrusted row that has the name of an executor the ledger
/// enrols. The ledger's derived row would be dropped in favour of the written
/// one, which would let a file edit stand in for an enrolled member.
fn unshadowed(
  config: Config,
  rows: List(executors.Executor),
) -> Result(Nil, String) {
  case config.ledger {
    None -> Ok(Nil)
    Some(handle) ->
      case ledger_service.status(handle.service, 1000) {
        // A reload that cannot ask the ledger cannot know that no written row
        // shadows an enrolled executor, so it changes nothing.
        Error(ledger_service.Unreachable) ->
          Error(
            "the ledger did not answer, so the daemon cannot tell whether an untrusted executor has the name of one the ledger enrols",
          )
        Ok(status) -> {
          let enrolled =
            ledger_rows.executors_of(status.ledger, handle.local, [])
            |> list.map(fn(row) { row.name })
          list.try_each(rows, fn(row) {
            case row.trust, list.contains(enrolled, row.name) {
              executors.Untrusted(..), True ->
                Error(
                  "untrusted executor "
                  <> row.name
                  <> " has the name of an executor the ledger enrols",
                )
              executors.Untrusted(..), False | executors.Trusted, _ -> Ok(Nil)
            }
          })
        }
      }
  }
}

/// The orchestrators this daemon asks and moves sessions to, combined the same
/// way as the executors.
fn orchestrator_roster(config: Config) -> Roster(orchestrators.Orchestrator) {
  case config.ledger {
    Some(handle) ->
      ledger_rows.orchestrator_roster(
        handle.service,
        handle.local,
        config.orchestrators,
      )
    None -> roster.fixed(config.orchestrators)
  }
}

/// The record writes, for a member that is an orchestrator. An executor member
/// has none, which is how it is held to never writing.
///
/// A daemon with a ledger is an orchestrator when the ledger says its node is
/// one, and not when it has rows. This value is built once, when the services
/// start, and a ledger daemon's rows change while it runs: an orchestrator
/// enrolled before its first executor, or before the orchestrator beside it, has
/// no rows at boot and would hold no writes for as long as the daemon lived. Its
/// role is the one fact that does not move, because a name is enrolled once with
/// the role it keeps. A daemon with no ledger decides from the rows of its file,
/// which are fixed for its life: an executor, a pool or an orchestrator listed.
///
/// ## Examples
///
/// ```gleam
/// // main.ownership_of(config, "loom@hub.example") // -> Some(ownership)
/// ```
@internal
pub fn ownership_of(
  config: Config,
  local: String,
) -> Option(ownership.Ownership) {
  case config.ledger {
    Some(handle) ->
      case ledger_role(handle.service, local) {
        Ok(distribution_plan.Orchestrator) -> Some(ownership.over_store(local))
        Ok(distribution_plan.Executor)
        | Ok(distribution_plan.Tool)
        | Error(Nil) -> None
      }
    None ->
      case
        roster.rows(executor_roster(config)),
        config.pools,
        roster.rows(orchestrator_roster(config))
      {
        [], [], [] -> None
        _, _, _ -> Some(ownership.over_store(local))
      }
  }
}

/// The role the ledger gives the node, or `Error` when the process does not
/// answer or does not list the node. A daemon that cannot confirm its role holds
/// no writes, as one that is not an orchestrator holds none.
fn ledger_role(
  service: Service,
  local: String,
) -> Result(distribution_plan.Role, Nil) {
  use status <- result.try(
    ledger_service.status(service, 5000) |> result.replace_error(Nil),
  )
  membership_ledger.member_at(status.ledger, local)
  |> result.map(fn(member) { member.role })
}

/// Starts the movers that hand sessions to other orchestrators, resumes every
/// move this daemon had in flight, and returns the control the listener gives its
/// owner commands (protocol-change/078, phase 5).
///
/// A daemon with no `[distribution]` has no peer to hand a session to, so it
/// moves nothing and its control lists no destination. One with distribution
/// always starts the movers, whether or not it lists an orchestrator, because a
/// move begun before a restart is resumed from the catalogue and not from the
/// configuration that began it. The actor is linked to the process that starts
/// the daemon's services, as the orchestrator port is.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(control) = main.start_movers(config, daemon, logger)
/// ```
@internal
pub fn start_movers(
  config: Config,
  daemon: root.Root(instance),
  logger: Logger,
) -> Result(session_movers.Control, String) {
  // Without membership, report moves that cannot be resumed.
  case config.membership {
    None -> {
      // Without distribution there is nobody to hand a session to, but a move
      // begun under a configuration that had it is still in the catalogue. It
      // cannot be resumed, and the operator is told so rather than left to find
      // a session that refuses to open.
      use ready <- result.map(root.ready(daemon, within: 20_000))

      // Warn when persisted moves remain without a resume path.
      case manager.moving_sessions(ready.registry) {
        Ok([_, ..] as stuck) ->
          log.warn(logger, "daemon.moves_cannot_resume", [
            field.count("moves", list.length(stuck)),
          ])
        Ok([]) | Error(_) -> Nil
      }

      session_movers.idle()
    }
    Some(membership) -> {
      use ready <- result.try(root.ready(daemon, within: 20_000))
      let registry = ready.registry
      let sessions_directory = ready.sessions_directory
      let directory = session_directory_of(config, registry)

      // Resolve authority and upkeep processes for directory ownership.
      let #(authority, upkeep) = case directory.ownership {
        // The movers' periodic pass seeds the store from the catalogue until
        // it has once, then finishes the deletions left marked; on request it
        // writes the local sessions' records.
        Some(ownership) -> {
          let release_local = ownership.release_local
          #(
            session_mover.Recorded(ownership:),
            session_movers.Upkeep(
              every_tick: fn() {
                let _seeded =
                  migrate.seed(
                    registry,
                    ownership,
                    roster.rows(orchestrator_roster(config)),
                    logger,
                  )
                deletion.finish_pending(registry, sessions_directory, ownership)
              },
              cover: fn() {
                migrate.cover_local(registry, ownership, logger)
                |> result.replace(Nil)
              },
              release: fn(session) {
                let _released = release_local(session)
                Nil
              },
            ),
          )
        }
        None -> #(session_mover.Rows, session_movers.no_upkeep())
      }

      let environment =
        session_mover.Environment(
          authority:,
          registry: ready.registry,
          orchestrators: orchestrator_roster(config),
          directory:,
          courier: session_directory.courier_over(membership),
          close: closer_of(config, membership),
          checkout: checkout_ports(config, membership, logger),
          clock: clock.from_function(ffi_os.system_time_ms),
          node: atom.to_string(node.name(node.self())),
          budget: session_mover.default_budget(),
          after: crash_after_step(),
          logger:,
        )
      use control <- result.try(session_movers.start_with(
        environment,
        session_movers.retry_ms,
        session_directory.over_distribution(membership),
        session_movers.give_up_after_ms,
        upkeep,
      ))
      use resumed <- result.try(session_movers.resume(control, ready.registry))
      log.info(logger, "daemon.movers", [
        field.count("resumed", resumed),
        field.count(
          "orchestrators",
          list.length(roster.rows(orchestrator_roster(config))),
        ),
      ])
      Ok(control)
    }
  }
}

/// How a mover asks an executor to close the scope of a session that has no
/// runtime. An executor this daemon does not list, or whose node it does not
/// trust, cannot be asked, and the move waits as it does for one that is down.
fn closer_of(
  config: Config,
  membership: distribution.Membership,
) -> session_mover.Closer {
  let configured = executor_roster(config)
  fn(executor, session, workspace_name, incarnation) {
    case workspace.reach(Some(membership), roster.rows(configured), executor) {
      Ok(reach) ->
        workspace.close_stopped(reach, session, workspace_name, incarnation)
      Error(_unreachable) -> Error(workspace.CloseUnanswered)
    }
  }
}

/// What the checkout of a session's local workspace needs from this daemon
/// (protocol-change/107, slice 4c): the means to capture a directory into its
/// state store, that store, a link to an executor's host and the attach that
/// applies a state there. A daemon that keeps no store or has no sandboxed
/// runner has none, and a session that works in a directory on its machine is
/// then not moved.
fn checkout_ports(
  config: Config,
  membership: distribution.Membership,
  logger: Logger,
) -> Option(move_checkout.Ports) {
  let configured = executor_roster(config)
  let rows = fn() { roster.rows(configured) }

  // A daemon that can capture a directory and keeps a store to hold the bundle
  // can carry a checkout; one that cannot says so when a move asks.
  case local_capture(config), config.state_node.store {
    Some(capture), Some(store) ->
      Some(
        move_checkout.Ports(
          capture:,
          store:,
          link: fn(executor) {
            use reach <- result.try(workspace.reach(
              Some(membership),
              rows(),
              executor,
            ))
            use Nil <- result.map(reach.connect())
            state_link.via_host(reach.address, checkout_link_wait_ms)
          },
          land: move_checkout.landing(
            fn(executor) {
              workspace.fixed(Some(membership), rows(), executor, fn(_chosen) {
                Nil
              })
            },
            logger,
          ),
          after: fn(_progress) { Nil },
        ),
      )
    _, _ -> None
  }
}

/// How long one question to an executor's state store is waited for during a
/// checkout, in milliseconds. A piece is a quarter of a megabyte, so this covers
/// a slow link by a wide margin.
const checkout_link_wait_ms = 30_000

/// TEST-ONLY. `LOOM_MOVE_CRASH_AFTER=<step>` halts the VM the moment the named
/// step of a session move is durable, so a shipped test can lose the source at
/// each of the six steps and watch a restart finish the move. The steps are
/// `intent`, `checkout`, `close`, `cut`, `send`, `activate` and `retire`. Unset, or set to
/// anything else, it does nothing. It is read once at startup, is not documented
/// for operators, and has no counterpart in the configuration file.
fn crash_after_step() -> fn(session_move.Step) -> Nil {
  case
    bootstrap.getenv("LOOM_MOVE_CRASH_AFTER")
    |> result.replace_error(Nil)
    |> result.try(session_move.parse_step)
  {
    Ok(wanted) -> fn(step) {
      case step == wanted {
        True -> ffi_os.halt(1)
        False -> Nil
      }
    }
    Error(Nil) -> fn(_step) { Nil }
  }
}

/// Creates the microVM directories, mode 0700, when they are missing
/// (protocol-change/116, "The link key and the masks"), and answers the ones
/// that exist afterwards as canonical paths.
///
/// A jail's mask over a path that does not exist, under a read-only parent, is
/// not built, and a session keeps its policy for its life. Creating the
/// directories before any policy exists makes every policy mask them, whenever
/// the first guest is made. A directory that exists is left exactly as it is,
/// with no change of mode or owner.
///
/// The state root's directory is the daemon's own, so a failure to make it
/// stops the start. The state root is made private first, so that creating
/// `vm` never creates it with default permissions. The home's directory is
/// only warned about: a daemon with a read-only or missing `HOME` works today,
/// and `loom vm up` runs as the same user with the same `HOME`, so a guest's
/// files cannot appear there later either.
///
/// The answer is what `executors.reload` may apply a link table under: the
/// state root's directory always, the home's only when it existed or was
/// made, and neither unless it can be made canonical. A directory left out
/// here is masked from no jail the daemon builds, so a later reload must not
/// trust it.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(directories) = main.ensure_vm_homes(Some("/home/o"), "/home/o/.loom", logger)
/// ```
@internal
pub fn ensure_vm_homes(
  home: Option(String),
  state_root: String,
  logger: Logger,
) -> Result(List(String), String) {
  let directories = workspace_policy.vm_home_directories(home, state_root)
  use Nil <- result.try(
    bootstrap.ensure_private_directory(state_root)
    |> result.map_error(fn(reason) {
      "cannot make the state root " <> state_root <> " private: " <> reason
    }),
  )
  use Nil <- result.map(ensure_private_if_missing(directories.state))

  // The home's directory is not worth refusing to start for, and it is in the
  // answer only when it is there.
  let from_home = case
    option.map(directories.home, fn(directory) {
      ensure_private_if_missing(directory) |> result.replace(directory)
    })
  {
    Some(Error(reason)) -> {
      log.warn(logger, "daemon.vm_home_unavailable", [
        field.text(key: "reason", value: reason),
        field.text(
          key: "effect",
          value: "a guest's files there would not be masked from sessions",
        ),
      ])
      []
    }
    Some(Ok(directory)) -> [directory]
    None -> []
  }

  [directories.state, ..from_home]
  |> list.filter_map(bootstrap.canonical_path)
}

/// Makes one directory private when it is absent, and does nothing to one
/// that is present.
fn ensure_private_if_missing(path: String) -> Result(Nil, String) {
  let failure = fn(error) {
    "cannot create the microVM directory "
    <> path
    <> ": "
    <> simplifile.describe_error(error)
  }

  // An unreadable answer falls through to the creation, which then reports it.
  case simplifile.is_directory(path) {
    Ok(True) -> Ok(Nil)
    Ok(False) | Error(_) -> {
      use Nil <- result.try(
        simplifile.create_directory_all(path) |> result.map_error(failure),
      )
      simplifile.set_permissions_octal(path, 0o700)
      |> result.map_error(failure)
    }
  }
}

/// Prepares the root before acquiring any daemon file or session resource.
/// The caller retains the returned handle through listen or shutdown failures.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(daemon) = main.prepare(config, logger)
/// ```
@internal
pub fn prepare(
  config: Config,
  logger: Logger,
) -> Result(root.Root(serve.Resident), String) {
  prepare_startup(config, logger) |> result.map(fn(prepared) { prepared.1 })
}

/// Captures startup settings and prepares the root without opening a session.
///
/// The returned configuration owns the web-view choice for this daemon's life.
/// The startup file is read once for UI and connection limits alike; a session's
/// catalogue cannot turn routes on or off. An explicit `--ui` always enables it.
/// The listener address comes from `--bind`, else `[daemon] bind`, else the
/// loopback default, and is fixed for the daemon's life.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(#(config, daemon)) = main.prepare_startup(config, logger)
/// ```
@internal
pub fn prepare_startup(
  config: Config,
  logger: Logger,
) -> Result(#(Config, root.Root(serve.Resident)), String) {
  use configuration <- result.try(captured_domain_configuration(
    config.session_defaults,
    "",
  ))

  // Capture path identity before either the config or TLS options are read.
  // A setting that cannot be represented leaves automatic update unavailable.
  let captured = capture_launch_setting(configuration, config)

  // Read the canonical path whose identity will be recorded for the updater.
  let configuration = case captured {
    Some(#(Some(path), _)) -> path
    None | Some(#(None, _)) -> configuration
  }

  // Decode the optional daemon web-view configuration.
  use document <- result.try(case configuration {
    "" -> Ok(dict.new())
    path -> {
      use text <- result.try(
        simplifile.read(path)
        |> result.map_error(fn(error) {
          "the daemon config file "
          <> path
          <> " is unreadable: "
          <> string.inspect(error)
        }),
      )
      tom.parse(text)
      |> result.map_error(fn(error) {
        path <> ": invalid daemon configuration: " <> string.inspect(error)
      })
    }
  })

  use #(config, connection_limits, project_numbers) <- result.try(
    decode_startup(config, document, configuration, logger),
  )

  // The microVM homes exist before any distribution, state store, executor
  // plane or session is started, so every jail built from here on masks them.
  use vm_directories <- result.try(ensure_vm_homes(
    workspace_policy.home_directory(),
    config.state_root,
    logger,
  ))
  let executors = config.executors
  let pools = config.pools
  let orchestrators = config.orchestrators
  let directory = config.directory
  let spawners = config.spawners

  // The project book is a running table, so only startup creates it; staged
  // validation reads the same numbers and starts nothing.
  use project_table <- result.try(project_book.start_with(
    logger,
    project_book.default_restarts,
  ))

  // The Claude agents belong to the daemon rather than to a session, because a
  // session's gateway is built anew at each open and an agent outlives it. No
  // agent and no socket is opened until a model of that kind is asked.
  use agents <- result.try(claude_desk.start(
    config.state_root <> "/claude-agents",
  ))

  // The registry of untrusted links is a running process too, so only startup
  // creates it. It starts empty, and `start_untrusted` fills it.
  use links <- result.try(untrusted_links.start(
    untrusted_links.production(logger),
    logger,
  ))
  use booted <- result.try(start_distribution(
    document,
    configuration,
    directory_settings.cluster(directory),
    logger,
  ))
  use ledger <- result.try(ledger_handle(booted, configuration))
  use directory <- result.try(
    ledger_directory(
      directory,
      option.then(booted, fn(started) { started.ledger }),
      atom.to_string(node.name(node.self())),
      orchestrators,
      logger,
    )
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use Nil <- result.try(
    audit_started(
      booted,
      document,
      reference_rows(executors, orchestrators, spawners),
      list.map(executors, fn(row) { row.name }),
      reference_names(pools, spawners),
      logger,
    )
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )

  // The shared Jev client is built once, here, so that every caller holds the
  // same key holder and meter. The key is read now only when a feature uses
  // Jev. The `[secrets]` table is handed over as parsed or as the reason it did
  // not, because nothing else at startup reads it, so a bad table must not stop
  // a daemon that has no use for Jev.
  let #(jev_client, jev_report) =
    jev_boot.boot(
      config.jev.settings,
      secrets.from_document(document),
      project_numbers,
      jev_boot.production(),
      logger,
    )
  jev_boot.log_report(logger, config.jev.settings, jev_report)
  let config =
    Config(
      ..config,
      jev: Jev(..config.jev, client: jev_client),
      launch_setting: captured,
      directory:,
      membership: option.map(booted, fn(started) { started.membership }),
      ledger:,
      projects: Projects(book: Some(project_table), settings: project_numbers),
      links: Some(links),
      vm_directories:,
    )

  // The states start before the root so that the first session admitted can
  // already reach the store.
  use node <- result.try(start_states(config, logger))
  let config = Config(..config, state_node: node)

  // The registry of worktree services for sessions created in a worktree of a
  // local folder. It starts no Git until the first such session is built.
  use trees <- result.try(start_local_trees(config, logger))

  // The daemon's two places for insight requests, counted across sessions.
  // With the development flag off none is started.
  use insight_places <- result.try(start_insight_places(config.insights))
  let jev_key = config.jev.settings.api_key_env

  // The journal of tool calls opens before the first session can run one. If it
  // can't, the daemon doesn't start: it would have to refuse every call.
  use journal <- result.try(start_tool_feed(config))
  let config =
    Config(..config, tool_feed: ToolFeed(..config.tool_feed, journal:))
  root.start(
    root.Config(
      config.state_root,
      config.owner_display_name,
      config.capacity,
      connection_limits,
    ),
    manager.Assembly(
      domain_build: fn(selected, sources, owner) {
        serve.build_domain(selected, sources, owner)
        |> diagnose_domain_start(logger, selected.configuration)
      },
      build: fn(registration, selected, services, owner, directory) {
        use identity <- result.try(
          ids.parse_session_id(registration.id)
          |> result.replace_error("invalid reserved session identity"),
        )
        use state <- result.try(
          bootstrap.canonical_directory(config.state_root)
          |> diagnose_start(logger, identity, SettingsResolution),
        )

        // A session created in a worktree works in its tree, which is made
        // here, before the settings are resolved, because they are resolved
        // against the directory the session works in. The registration keeps
        // the folder; only the copy the settings are resolved from names the
        // tree (protocol-change/133).
        use placed <- result.try(
          placed_in_worktree(trees, directory, registration, logger)
          |> diagnose_start(logger, identity, SettingsResolution),
        )

        // The file's fingerprint is read before the open loads it, so a save
        // that lands in between reopens the session once more than it needed
        // rather than never (`client/config_watch`).
        let loaded =
          profiles.effective(registration.configuration, configuration)
        let baseline = option.from_result(config_watch.fingerprint(loaded))
        use settings <- result.try(
          serve.resolve_managed(
            config.session_defaults,
            placed.registration,
            selected,
            state,
          )
          |> diagnose_start(logger, identity, SettingsResolution),
        )
        let settings =
          serve.Settings(
            ..settings,
            released: placed.released,
            gateway: provider_gateway.with_agent_transport(
              settings.gateway,
              claude_desk.transport(agents),
            ),
          )

        // A router or a worker is built from its standing: the registry, the
        // prompt, the model and the tool ceiling all follow from it. An
        // ordinary session is left exactly as it was.
        use settings <- result.try(
          seated(config, directory, registration.id, settings)
          |> diagnose_start(logger, identity, SettingsResolution),
        )

        let files = shared_files(config.projects.settings, state)

        // Every session of a project carries its instructions, a member
        // included, and a session of none carries nothing.
        use project_instructions <- result.try(
          project_start.instructions(directory, files, registration.id)
          |> diagnose_start(logger, identity, SettingsResolution),
        )

        // And every session of a project has a way to its shared files.
        use project_files <- result.try(
          project_start.desk(directory, files, registration.id)
          |> diagnose_start(logger, identity, SettingsResolution),
        )
        let settings =
          serve.Settings(..settings, project_instructions:, project_files:)
        use tick <- result.try(
          deadline_tick_of(directory, registration.id)
          |> diagnose_start(logger, identity, SettingsResolution),
        )
        let link = spawner_link_of(directory, config.spawners, registration.id)
        let settings =
          serve.Settings(
            ..settings,
            peer_directory: Some(peer_directory_across(
              directory,
              fn(resident: serve.Resident) { resident.peer },
              session_directory_of(config, directory),
            )),
            peer_defaults: Some(
              peer_mail.Defaults(policy: config.peer_policy, eligible: fn() {
                manager.unshared_sessions(directory)
              }),
            ),
            remote_reach: reach_of(config, directory, registration.id, logger),
            deadline_tick_ms: tick,
            agency_limits: agency_limits_of(
              directory,
              config.spawners,
              registration.id,
            ),
            metering: metering_of(
              directory,
              config.spawners,
              registration.id,
              logger,
            ),
            spawner: link,
            laptop: laptop_of(config, link),
          )
        let session_id = registration.id
        let settings =
          serve.Settings(
            ..settings,
            first_prompt: Some(fn(text) {
              manager.seed_subtitle(directory, session_id, text)
            }),
            attention_report: Some(fn(summary) {
              manager.record_attention(directory, session_id, summary)
            }),
            profile_desk: Some(profile_desk(
              directory,
              registration,
              loaded,
              baseline,
              logger,
            )),
          )

        // With the development flag on, the session is given the daemon's part
        // of its insights; with it off, none, so no machine starts and no
        // session can be turned on.
        let settings =
          with_insight_host(
            settings,
            insight_places,
            directory,
            session_id,
            jev_key,
          )

        // Nothing a session's owner can set reaches this, so a session is
        // recorded whether its owner likes it or not.
        let settings =
          serve.Settings(
            ..settings,
            tool_feed: option.map(journal, call_source(
              _,
              settings.insights.secret_names,
              jev_key,
            )),
          )

        // A workspace registered on an executor, or in a pool of them, is
        // assembled with the executor's host in reach, and a daemon that cannot
        // reach one says so in the reason the opening operation reports. The
        // session records the executor an open chose in its own store, and the
        // catalogue is told once so that a listing can show it.
        let chosen = fn(executor) {
          manager.seed_executor(directory, session_id, executor)
        }

        // Validate executor and pool exclusivity on registered sessions.
        case registration.executor, registration.pool {
          "", "" ->
            serve.assemble_in_domain(
              serve.Settings(..settings, machines: attachable(config)),
              identity,
              logger,
              owner,
              services,
            )
          name, "" ->
            serve.assemble_registered(
              settings,
              identity,
              logger,
              owner,
              Some(services),
              workspace.fixed(
                config.membership,
                roster.rows(executor_roster(config)),
                name,
                chosen,
              ),
            )
          _, pool -> {
            // The roster is read once and serves both the candidates and the
            // counts, so they cannot disagree about which executors exist.
            let rows = roster.rows(executor_roster(config))

            // The registry reads the resident sessions itself and adds the
            // sessions still being built, in the same turn that records this
            // session's claim, so no session is counted twice or not at all.
            let claim = fn(choose) {
              manager.claim_placement(
                directory,
                session_id,
                ledger_holdings.resident_in(_, roster.fixed(rows)),
                choose,
              )
            }
            serve.assemble_registered(
              settings,
              identity,
              logger,
              owner,
              Some(services),
              workspace.pooled(
                config.membership,
                rows,
                config.pools,
                pool,
                claim,
                chosen,
              ),
            )
          }
        }
        |> diagnose_start(logger, identity, RuntimeAssembly)
        |> result.map(serve.resident)
      },
      fatal: serve.resident_children,
      drain: serve.drain_resident,
    ),
  )
  |> result.map(fn(daemon) { #(config, daemon) })
}

/// The executors a session working on this machine may have attached beside it
/// (protocol-change/150), or `None` when this daemon reaches none. The names
/// are those configured when the session opens; a row is looked up again at
/// each attach, so an executor re-enrolled since then is dialled as it is now.
fn attachable(config: Config) -> Option(also_machine.Machines) {
  let configured = executor_roster(config)
  let membership = config.membership

  // A daemon with no executor offers nothing.
  case list.map(roster.rows(configured), fn(row) { row.name }) {
    [] -> None
    names ->
      Some(
        also_machine.Machines(names:, named: fn(name) {
          workspace.candidate(membership, roster.rows(configured), name)
        }),
      )
  }
}

/// Starts the registry of worktree services that sessions created in a worktree
/// of a local folder use (protocol-change/133). Each folder's service is built
/// the way a project's workers' is: the executor machine, the execution
/// ledger the tree records are written to, and a sandboxed Git. The ledger is
/// made ready first because a daemon with no `[workspaces]` runs no executor
/// host to have migrated it.
///
/// ## Examples
///
/// ```gleam
/// // main.start_local_trees(config, logger)
/// ```
@internal
pub fn start_local_trees(
  config: Config,
  logger: Logger,
) -> Result(local_trees.LocalTrees, String) {
  local_trees.start(fn(workspace) {
    use domain_configuration <- result.try(captured_domain_configuration(
      config.session_defaults,
      "",
    ))
    use machine <- result.try(executor_plane.machine(
      config.session_defaults,
      domain_configuration,
      config.state_root,
      logger,
    ))
    use Nil <- result.try(executor_plane.ensure_ledger(machine.state_root))
    executor_plane.worktrees_of(machine, [workspace])
  })
}

/// The registration a session is resolved from, and what settles the session's
/// tree once it has stopped.
@internal
pub type Placed {
  Placed(
    /// The registration whose `workspace` is the directory the session works
    /// in: the folder for an ordinary session, the tree for one in a worktree.
    registration: catalogue.Registration,
    /// Removes the tree if it is clean, or keeps it, once the session's tools
    /// have stopped. `None` for a session that works in its folder.
    released: Option(fn() -> Nil),
  )
}

/// Makes or finds the tree of a session created in a worktree, or leaves the
/// registration as it is. A session on an executor or in a pool is never
/// placed here: its workspace mode is the executor's own.
///
/// ## Examples
///
/// ```gleam
/// // main.placed_in_worktree(trees, directory, registration, logger)
/// ```
@internal
pub fn placed_in_worktree(
  trees: local_trees.LocalTrees,
  directory: manager.Manager(serve.Resident),
  registration: catalogue.Registration,
  logger: Logger,
) -> Result(Placed, String) {
  // A session on an executor or in a pool is placed by that machine, so only a
  // local one is asked whether it has a tree.
  case registration.executor, registration.pool {
    "", "" -> placed_locally(trees, directory, registration, logger)
    _, _ -> Ok(Placed(registration:, released: None))
  }
}

/// The placement of a local session: its folder, or its tree when its
/// catalogue row names a base.
fn placed_locally(
  trees: local_trees.LocalTrees,
  directory: manager.Manager(serve.Resident),
  registration: catalogue.Registration,
  logger: Logger,
) -> Result(Placed, String) {
  use base <- result.try(
    manager.worktree_base(directory, registration.id)
    |> result.map_error(fn(_error) {
      "the session's worktree choice could not be read"
    }),
  )

  // A session with a base asked for a worktree when it was created; one
  // without works in its folder and has nothing to settle.
  case base {
    None -> Ok(Placed(registration:, released: None))
    Some(base) -> placed_in_tree(trees, registration, base, logger)
  }
}

/// Opens the tree of a session whose creation named `base` and answers the
/// registration that names it, with the close that settles it.
fn placed_in_tree(
  trees: local_trees.LocalTrees,
  registration: catalogue.Registration,
  base: String,
  logger: Logger,
) -> Result(Placed, String) {
  use tree <- result.map(
    local_trees.open(trees, registration.workspace, base, registration.id)
    |> result.map_error(fn(reason) {
      "the session's worktree could not be made: " <> reason
    }),
  )
  Placed(
    registration: catalogue.Registration(..registration, workspace: tree.path),
    released: Some(fn() { release_worktree(trees, registration, base, logger) }),
  )
}

/// Settles the session's tree and writes what that did to the log, so that the
/// owner can find a tree that was kept: its session and the reason.
fn release_worktree(
  trees: local_trees.LocalTrees,
  registration: catalogue.Registration,
  base: String,
  logger: Logger,
) -> Nil {
  let closed =
    local_trees.close(trees, registration.workspace, base, registration.id)

  // A removed tree is a clean close; a kept one says why it stayed.
  case closed {
    worktrees.Removed ->
      log.info(logger, "daemon.session_worktree_removed", [
        field.ident("session", registration.id),
      ])
    worktrees.Kept(reason:) ->
      log.info(logger, "daemon.session_worktree_kept", [
        field.ident("session", registration.id),
        field.text("reason", reason),
      ])
  }
}

/// Validates every read-only daemon startup setting without starting resources.
///
/// ## Examples
///
/// ```gleam
/// // main.validate_launch_document(document, path)
/// ```
@internal
pub fn validate_launch_document(
  document: dict.Dict(String, tom.Toml),
  path: String,
) -> Result(Nil, String) {
  use config <- result.try(parse(["--state-dir", "/"]))
  decode_startup(config, document, path, log.discard()) |> result.replace(Nil)
}

/// Replays a configured ledger without repair or an actor, and applies the
/// same directory and reference checks startup makes before it serves.
///
/// ## Examples
///
/// ```gleam
/// // main.validate_launch_distribution(document, path)
/// ```
@internal
pub fn validate_launch_distribution(
  document: dict.Dict(String, tom.Toml),
  path: String,
) -> Result(distribution.Cluster, String) {
  use initial <- result.try(parse(["--state-dir", "/"]))
  use #(config, _, _) <- result.try(decode_startup(
    initial,
    document,
    path,
    log.discard(),
  ))
  use found <- result.try(distribution.from_document(document))

  // Static settings need no ledger, but ledger mode must reproduce its checks.
  case found {
    None -> Ok(distribution.NotMember)
    Some(settings) -> {
      // A static peer list has no ledger to inspect.
      case distribution.ledger_path(settings) {
        None -> Ok(directory_settings.cluster(config.directory))
        Some(ledger_path) -> {
          // Directory membership in ledger mode has one source of truth.
          use Nil <- result.try(case config.directory {
            None -> Ok(Nil)
            Some(_) ->
              Error("[directory] cannot be combined with [distribution] ledger")
          })

          let local = distribution.local_node(settings)
          use loaded <- result.try(ledger_reference.inspect(
            ledger_path,
            distribution.credential_files(settings).ca,
            local,
          ))
          let directory = directory_settings.from_ledger(loaded.ledger, local)

          // A seated node must keep every configured orchestrator in the directory.
          use Nil <- result.try(case directory {
            None -> Ok(Nil)
            Some(found) ->
              directory_settings.require_orchestrators(
                config.orchestrators,
                found.members,
              )
          })

          use _ <- result.try(ledger_reference.audit(
            loaded.ledger,
            local,
            ledger_path,
            reference_rows(
              config.executors,
              config.orchestrators,
              config.spawners,
            ),
          ))
          use _ <- result.try(ledger_reference.audit_names(
            loaded.ledger,
            local,
            ledger_path,
            list.map(config.executors, fn(row) { row.name }),
            reference_names(config.pools, config.spawners),
          ))
          Ok(directory_settings.cluster(directory))
        }
      }
    }
  }
}

/// Decodes the same configuration for startup and staged validation.
fn decode_startup(
  config: Config,
  document: dict.Dict(String, tom.Toml),
  configuration: String,
  logger: Logger,
) {
  use connection_limits <- result.try(
    limits.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )

  // The limits read above has already validated `[daemon] bind`, so this
  // read fails only on the same words with the path in front. The address
  // is captured once here and never reread, so a changed `bind` needs a
  // restart.
  use file_address <- result.try(
    listen_address.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  let config = with_file_address(config, file_address)

  // The limits read above carries the file's `[daemon] capacity`, already
  // bounds-checked, and an explicit `--capacity` outranks it: the file value
  // replaces only the built-in default, exactly as the address above does.
  let config = with_file_capacity(config, connection_limits.capacity)

  // The resolved capacity is what the root admits, so the limits record the
  // root later answers says the same number; a stale file value there would
  // report a ceiling the daemon does not enforce.
  let connection_limits =
    limits.Limits(..connection_limits, capacity: config.capacity)

  // Validation above makes a missing or false UI setting the only other
  // possibility. The command-line opt-in remains authoritative over the file.
  let view = case dict.get(document, "daemon") {
    Ok(tom.Table(fields)) ->
      case dict.get(fields, "ui") {
        Ok(tom.Bool(True)) -> ViewOn(origins: [])
        _ -> config.view
      }
    _ -> config.view
  }

  // The listed origins belong to the view, so a list on a daemon that does
  // not serve it is refused rather than ignored: the owner who wrote it
  // expects a page there (protocol-change/052).
  use origins <- result.try(
    ui_origin.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )

  // Validate that a requested view mode has a compatible origin set.
  use view <- result.try(case view, origins {
    ViewOff, [] -> Ok(ViewOff)
    ViewOff, [_, ..] ->
      Error(
        configuration
        <> ": daemon."
        <> ui_origin.key
        <> " needs the web view; set daemon.ui = true or pass --ui",
      )
    ViewOn(_), _ -> Ok(ViewOn(origins:))
  })

  use peer_policy <- result.try(
    peer_defaults.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use executors <- result.try(
    executors.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use untrusted <- result.try(
    untrusted_settings(document, executors)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use pools <- result.try(
    pools.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use workspaces <- result.try(
    workspaces.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use Nil <- result.try(
    existing_roots(workspaces)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use orchestrators <- result.try(
    orchestrators.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use directory <- result.try(
    directory_settings.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )

  // Validate session directory configuration requirements.
  case directory {
    Some(found) ->
      case directory_settings.even(found) {
        True ->
          log.warn(logger, "daemon.directory_even_members", [
            field.count("members", list.length(found.members)),
          ])
        False -> Nil
      }
    None -> Nil
  }

  use spawners <- result.try(
    spawners.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use project_numbers <- result.try(
    project_settings.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use settings <- result.try(
    jev_settings.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use insights <- result.try(
    insights_settings.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  use calls <- result.try(
    tool_feed_settings.from_document(document)
    |> result.map_error(fn(reason) { configuration <> ": " <> reason }),
  )
  Ok(#(
    Config(
      ..config,
      jev: Jev(..config.jev, settings:),
      insights:,
      tool_feed: ToolFeed(settings: calls, journal: None),
      view:,
      peer_policy:,
      executors:,
      pools:,
      workspaces:,
      orchestrators:,
      directory:,
      spawners:,
      untrusted:,
    ),
    connection_limits,
    project_numbers,
  ))
}

/// An explicit `--bind` outranks the file, so the file's address replaces only
/// the built-in default. The listener binds and publishes the resolved address.
fn with_file_address(
  config: Config,
  file_address: Option(listen_address.Address),
) -> Config {
  case config.bind_source, file_address {
    BindDefault, Some(address) ->
      Config(
        ..config,
        bind_host: address.host,
        bind_port: address.port,
        bind_source: BindFile,
      )
    BindDefault, None | BindFlag, _ | BindFile, _ -> config
  }
}

/// An explicit `--capacity` outranks the file, so the file's capacity replaces
/// only the built-in default. The number the file named is distinguished by
/// `CapacityFile` so the updater can reproduce a file-sourced daemon.
fn with_file_capacity(config: Config, file_capacity: Int) -> Config {
  case config.capacity_source {
    CapacityDefault ->
      Config(..config, capacity: file_capacity, capacity_source: CapacityFile)
    CapacityFlag | CapacityFile -> config
  }
}

/// How often a session's Agency reaps overdue children on its own, or `None`.
///
/// Only a delegate session has a tick: its children belong to a spawner that
/// may never come back to wait on them, so the session enforces the deadline
/// itself (protocol-change/084). A marker that cannot be read is an error and
/// not "no tick", as it is for the catalogue and for moves: the session would
/// otherwise open as an ordinary one and its children would outlive their
/// deadlines. The caller refuses the open.
///
/// ## Examples
///
/// ```gleam
/// // main.deadline_tick_of(registry, delegate_session_id) == Ok(Some(15_000))
/// ```
@internal
pub fn deadline_tick_of(
  registry: manager.Manager(instance),
  id: String,
) -> Result(Option(Int), String) {
  case manager.delegate_of(registry, id) {
    Ok(Some(_delegate)) -> Ok(Some(agency.delegate_deadline_tick_ms))
    Ok(None) -> Ok(None)
    Error(_) -> Error("the session's delegate marker could not be read")
  }
}

/// What a delegate session reports about its children's spend, or `None`.
///
/// Only the delegate session of a spawner whose table is still configured and
/// sets a metering key has one. The day's tokens are recorded only when
/// `token_budget_per_day` is set, since nothing else reads them, and the child's
/// budget travels as it is. The recorder runs on the process the usage hook
/// spawns (`agency.metering_hooks`), so a registry that cannot be reached costs
/// that process a warning and the day a few uncounted tokens, never a stalled
/// child.
///
/// ## Examples
///
/// ```gleam
/// // main.metering_of(registry, [], delegate_session_id, logger) == None
/// ```
@internal
pub fn metering_of(
  registry: manager.Manager(instance),
  configured: List(spawners.Spawner),
  id: String,
  logger: Logger,
) -> Option(agency.Metering) {
  case manager.delegate_of(registry, id) {
    Ok(Some(marker)) ->
      case spawners.find(configured, marker.spawner) {
        Ok(spawner) ->
          case spawners.metered(spawner) {
            True ->
              Some(agency.Metering(
                spend: spend_recorder(registry, spawner, logger),
                child_budget: spawner.child_token_budget,
                claim: spawn_claimer(registry, spawner),
              ))
            False -> None
          }
        Error(Nil) -> None
      }
    Ok(None) -> None
    Error(_) -> None
  }
}

/// Where a delegate session's parent is, or `None`.
///
/// Only the delegate session of a spawner whose table is still configured has
/// one: the parent session its row names and the spawner's pinned node, which is
/// the one place the box learns the laptop's address. A message never names it.
/// A session whose row cannot be read, or whose spawner was removed, has none,
/// and its children's upward sends are then refused as they were in phase 1.
///
/// ## Examples
///
/// ```gleam
/// // main.spawner_link_of(registry, [], delegate_session_id) == None
/// ```
@internal
pub fn spawner_link_of(
  registry: manager.Manager(instance),
  configured: List(spawners.Spawner),
  id: String,
) -> Option(delegate_outbox.SpawnerLink) {
  case manager.delegate_of(registry, id) {
    Ok(Some(marker)) ->
      case spawners.find(configured, marker.spawner) {
        Ok(spawner) ->
          Some(delegate_outbox.SpawnerLink(
            parent_session: marker.parent_session,
            spawner: spawner.name,
            node: spawner.node,
            ceiling: spawner.approval_ceiling,
          ))
        Error(Nil) -> None
      }
    Ok(None) | Error(_) -> None
  }
}

/// How a delegate session reaches its parent's orchestrator: over the daemon's
/// membership, to the spawner's pinned node, and never by dialing. A daemon with
/// no distribution has no laptop to reach.
fn laptop_of(
  config: Config,
  link: Option(delegate_outbox.SpawnerLink),
) -> Option(delegate_outbox.Laptop) {
  case config.membership, link {
    Some(membership), Some(found) ->
      Some(remote_spawner.laptop_over(membership, found.node))
    _, _ -> None
  }
}

/// The function the Agency's holder calls to claim one spawn against the
/// spawner's rolling day, or `None` for a spawner with neither day cap. The
/// registry's refusal is a spawner's refusal by `delegate_host.refused`, and a
/// registry that does not answer within the holder's bound is a `StoreFailure`,
/// which the laptop retries, and never a cap.
fn spawn_claimer(
  registry: manager.Manager(instance),
  spawner: spawners.Spawner,
) -> Option(fn(Int) -> Result(Nil, remote_spawn.SpawnRefusal)) {
  case spawner.token_budget_per_day, spawner.max_per_day {
    None, None -> None
    _, _ ->
      Some(fn(within_ms) {
        manager.claim_spawn(
          registry,
          spawner.name,
          spawner.token_budget_per_day,
          spawner.max_per_day,
          now_ms: ffi_os.system_time_ms(),
          within_ms:,
        )
        |> result.map_error(delegate_host.refused)
      })
  }
}

/// The function that adds a child's tokens to the spawner's day, or one that does
/// nothing when the spawner sets no day budget.
fn spend_recorder(
  registry: manager.Manager(instance),
  spawner: spawners.Spawner,
  logger: Logger,
) -> fn(Int) -> Nil {
  case spawner.token_budget_per_day {
    None -> fn(_tokens) { Nil }
    Some(_budget) -> fn(tokens) {
      case
        manager.add_spend(
          registry,
          spawner.name,
          now_ms: ffi_os.system_time_ms(),
          tokens:,
        )
      {
        Ok(Nil) -> Nil
        Error(_) ->
          log.warn(logger, "daemon.spawner_spend_lost", [
            field.text("spawner", spawner.name),
            field.count("tokens", tokens),
          ])
      }
    }
  }
}

/// Sweeps the delegate sessions once (protocol-change/084): deletes those that
/// are due and closes the resident ones that are idle.
///
/// At boot this runs before the orchestrator port starts, so no message from a
/// spawner can touch a session while it is being judged. Nothing is resident
/// yet, and a delegate session is not reopened at boot, so every session older
/// than its spawner's `retain_s` holds no child that can still run: the decoder
/// keeps `retain_s` at or above `max_within_s`. A session whose spawner's table
/// has since been removed is deleted whatever its age, because nothing can send
/// it a message again. Later, the hourly sweep (`start_delegate_sweep`) runs the
/// same pass over a registry with sessions resident, and closes a resident
/// session with no child that has a run and no message for `idle_close_s`, so
/// that it gives its executor scope back. A sweep that fails is logged and does
/// not stop the daemon, because the sessions it would have swept are only idle
/// and the next sweep tries again.
///
/// ## Examples
///
/// ```gleam
/// // main.sweep_delegate_sessions(config, daemon, logger, ffi_os.system_time_ms())
/// ```
@internal
pub fn sweep_delegate_sessions(
  config: Config,
  daemon: root.Root(serve.Resident),
  logger: Logger,
  now_ms: Int,
) -> Result(Nil, String) {
  use ready <- result.map(root.ready(daemon, within: 20_000))
  let sweep =
    manager.Sweep(
      standing: spawners.standing(config.spawners, _),
      activity: fn(resident: serve.Resident) {
        case resident.spawns.occupancy() {
          agency.Vacant -> manager.Quiet
          agency.Occupied -> manager.Busy
        }
      },
    )

  // Sweep stale delegated-session registrations using the ready registry.
  case
    manager.sweep_delegates(
      ready.registry,
      sweep,
      now_ms,
      ready.sessions_directory,
    )
  {
    Ok(manager.Swept(deleted:, closed:)) ->
      log.info(logger, "daemon.delegate_sweep", [
        field.count("deleted", deleted),
        field.count("closed", closed),
      ])
    Error(_) -> log.warn(logger, "daemon.delegate_sweep_failed", [])
  }
}

/// How often the daemon sweeps its delegate sessions, in milliseconds: one hour.
/// The sweep frees an executor scope an hour after a session went idle, so a
/// finer period would only read the catalogue more often.
pub const delegate_sweep_every_ms = 3_600_000

/// Starts the actor that sweeps the delegate sessions every
/// `delegate_sweep_every_ms` (protocol-change/084).
///
/// A resident delegate session never hibernates, because its 15 s deadline tick
/// is shorter than the hibernation delay, so without this sweep an idle one
/// holds one of its executor's sixteen scopes until the daemon next restarts.
/// The actor is linked to the process that starts the daemon's services and
/// carries nothing but the configuration: each fire reads the registry and the
/// clock afresh through `sweep_delegate_sessions`. The period is a weft
/// periodic, which arms the next fire after the handler returns, so a slow
/// sweep delays the next one and never queues a backlog.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(Nil) = main.start_delegate_sweep(config, daemon, logger)
/// ```
@internal
pub fn start_delegate_sweep(
  config: Config,
  daemon: root.Root(serve.Resident),
  logger: Logger,
) -> Result(Nil, String) {
  actor.new_with_initialiser(1000, fn(inbox) {
    actor.initialised(Nil) |> actor.returning(inbox) |> Ok
  })
  |> actor.on_message(fn(state, _tick: SweepTick) {
    let _swept =
      sweep_delegate_sessions(config, daemon, logger, ffi_os.system_time_ms())
    actor.continue(state)
  })
  |> actor.periodic(every: delegate_sweep_every_ms, sending: SweepTick)
  |> actor.start
  |> result.replace(Nil)
  |> result.replace_error("the delegate sweep did not start")
}

/// The one message of the delegate sweep's actor: the hour has passed.
pub type SweepTick {
  SweepTick
}

/// What a session's hub needs to read and switch its own model profile
/// (protocol-change/082). Every closure runs in the hub's process, over the
/// registry handle the builder was given, so none of them holds a credential:
/// the hub has already judged who may switch (the owner), and what it asks of
/// the daemon is the registry's write and a restart of this very session.
///
/// `configuration` is the file this session loads, resolved the way creation
/// resolved it (`profiles.effective`), so the names the hub offers are the names
/// its own open will accept, and the file its watcher reads for changes from the
/// `baseline` fingerprint taken before the open. The restart runs in a process the session does not
/// own (`restart.begin`), and a failure of either step is logged and leaves the
/// profile saved for the next open.
fn profile_desk(
  registry: manager.Manager(serve.Resident),
  registration: catalogue.Registration,
  configuration: String,
  baseline: Option(String),
  logger: Logger,
) -> profile_switch.Desk {
  let id = registration.id
  profile_switch.Desk(
    current: registration.profile,
    names: fn() { profiles.names(configuration) },
    load: fn(profile) {
      profiles.load(configuration, profile)
      |> result.map_error(profiles.refusal_message)
    },
    save: fn(profile) {
      manager.set_profile(registry, id, profile)
      |> result.replace_error("the session catalogue refused the write")
    },
    restart: fn() {
      restart.begin(registry, id, fn(failure) {
        log.warn(logger, "daemon.profile_restart_failed", [
          field.ident("session", id),
          field.text("stage", case failure {
            restart.NotStopped -> "stop"
            restart.NotReopened -> "reopen"
          }),
        ])
      })
    },
    watch: case configuration {
      "" -> None
      path -> {
        let profile = registration.profile
        let model = registration.model
        Some(
          config_watch.Source(path:, baseline:, check: fn(text) {
            serve.check_config(path, text, profile, model)
          }),
        )
      }
    },
  )
}

/// Domain construction precedes session assembly, so its failures never reach
/// the session diagnostic below. Preserve a fixed classification before the
/// failed owner retires; the domain identity itself contains a workspace path.
fn diagnose_domain_start(
  outcome: Result(value, String),
  logger: Logger,
  configuration: String,
) -> Result(value, String) {
  outcome
  |> result.map_error(fn(reason) {
    // Classify failure cause based on error message substrings.
    let class = case
      configuration != ""
      && {
        string.starts_with(reason, configuration <> ": ")
        || string.starts_with(
          reason,
          "the config file " <> configuration <> " is unreadable: ",
        )
      }
    {
      True -> "configuration_rejected"
      False -> "assembly_failed"
    }

    log.error(logger, "daemon.domain_start_failed", [
      field.text("stage", "domain_assembly"),
      field.text("class", class),
      field.text("reason", glance.clip(reason, 2048)),
    ])

    reason
  })
}

/// A failed builder can retire before the control client reads its operation.
/// Record the classified cause here, while it still exists, rather than keeping
/// failed instances alive for diagnostics. The caller receives the same error;
/// only fixed labels, a validated session identity and the path-free detail
/// that `start_class` returns enter the log.
///
/// A start that failed because the executors have no room for the session is a
/// state of the pool and not a fault: a delegate spawn that waits for room has
/// its reservation built again every second or two (`manager.unslotted` reads
/// `manager.no_room`), so each try is a warning. Any other failure stays an
/// error, because nothing retries it.
///
/// ## Examples
///
/// ```gleam
/// // main.diagnose_start(Error(reason), logger, identity, main.RuntimeAssembly)
/// ```
@internal
pub fn diagnose_start(
  outcome: Result(value, String),
  logger: Logger,
  identity: ids.SessionId,
  stage: StartStage,
) -> Result(value, String) {
  outcome
  |> result.map_error(fn(reason) {
    let #(stage_name, class, detail) = start_class(stage, reason)

    // The level is the only difference between a retried lack of room and a
    // failure that nothing retries.
    let write = case manager.no_room(reason) {
      True -> log.warn
      False -> log.error
    }

    write(
      logger,
      "daemon.session_start_failed",
      list.append(
        [
          field.ident("session", ids.session_id_to_string(identity)),
          field.text("stage", stage_name),
          field.text("class", class),
        ],
        detail,
      ),
    )
    reason
  })
}

/// Classifies a start failure into the stage, class and detail a log record
/// may carry.
///
/// Prefixes recognize errors from the existing resolver and assembly boundary.
/// An unknown error stays useful as a stage-specific class, never as raw text.
///
/// A class alone is not something an operator can act on, so a class that has
/// an actionable fact behind it also returns that fact as its own field. Only
/// values proven free of a path or a credential may be returned this way; the
/// reason string itself is not, which is why it is matched rather than
/// logged. An executor reason is the one exception, and only when it names no
/// path (see `executor_detail`). The lease expiry qualifies: it is a
/// millisecond instant minted by the writer that died, and it is the entire
/// answer to "when can I retry?".
///
/// ## Examples
///
/// ```gleam
/// // main.start_class(RuntimeAssembly,
/// //   "another writer holds this session's lease until epoch ms 42")
/// // == #("runtime_assembly", "lease_held",
/// //      [field.count("lease_expires_at_ms", 42)])
/// ```
@internal
pub fn start_class(
  stage: StartStage,
  reason: String,
) -> #(String, String, List(field.Field)) {
  // Classify the startup failure according to its preparation stage.
  case stage {
    SettingsResolution -> {
      // Distinguish missing helper files from other settings rejection.
      let class = case
        string.starts_with(reason, "no loom-exec sandbox helper found.")
        || string.starts_with(reason, "the helper binary does not exist: ")
      {
        True -> "helper_unavailable"
        False -> "settings_rejected"
      }

      #("settings_resolution", class, [])
    }
    RuntimeAssembly -> {
      // Determine failure class for runtime assembly errors.
      let #(class, detail) = case reason {
        "the session base policy is not one the sandbox can enforce: " <> _ -> #(
          "policy_rejected",
          [],
        )

        // A lease the previous incarnation could not release. The expiry is
        // the only thing that clears it, so it is what the record carries.
        "another writer holds this session's lease until epoch ms " <> expiry -> #(
          "lease_held",
          case int.parse(expiry) {
            Ok(expires_at_ms) -> [
              field.count("lease_expires_at_ms", expires_at_ms),
            ]
            Error(Nil) -> []
          },
        )

        "the session did not open (held lease? bad path?): " <> _ -> #(
          "storage_open_failed",
          [],
        )

        // A remote open that could not reach or attach its executor. The reason
        // is what separates a network failure from a pin, a capacity or an
        // incarnation refusal, and it is the only thing an operator reading
        // the log can act on.
        "executor_unavailable: " <> detail -> #(
          "executor_unavailable",
          executor_detail(detail),
        )

        _ -> #("assembly_failed", [])
      }

      #("runtime_assembly", class, detail)
    }
  }
}

// The reason an executor could not hold a session, as a log field, or no field
// when the text could name a path.
//
// Most of these reasons are fixed sentences from the open path. Two kinds are
// not: a storage error, which `string.inspect` renders with the session's own
// path, and a sentence the executor wrote, which can carry a path from its
// disk. Every path contains a separator, so a reason with one is dropped
// whole rather than scrubbed, and the class alone is logged as it was before.
// Nothing here is built from a key, a cookie or a certificate. The length is
// bounded because part of the text comes from another machine.
fn executor_detail(detail: String) -> List(field.Field) {
  case string.contains(detail, "/") || string.contains(detail, "\\") {
    True -> []
    False -> [field.text("reason", glance.clip(detail, 512))]
  }
}

/// Restores metadata, then publishes the sole listener before returning its port.
/// The caller owns daemon cleanup even if this bounded startup returns an error.
///
/// ## Examples
///
/// ```gleam
/// // main.listen(config, daemon, fn(request, attachment) { upgrade(request, attachment) })
/// ```
@internal
pub fn listen(
  config: Config,
  daemon: root.Root(instance),
  upgrade: fn(Request(mist.Connection), server.Attachment(instance)) ->
    Response(mist.ResponseData),
) -> Result(Serving(instance), String) {
  listen_with_peers(config, daemon, upgrade, fn(_) { None })
}

/// Starts the daemon listener with the resident peer endpoint projection.
///
/// ## Examples
///
/// ```gleam
/// // main.listen_with_peers(config, daemon, upgrade, fn(resident) { Some(resident.peer) })
/// ```
@internal
pub fn listen_with_peers(
  config: Config,
  daemon: root.Root(instance),
  upgrade: fn(Request(mist.Connection), server.Attachment(instance)) ->
    Response(mist.ResponseData),
  peer_endpoint: fn(instance) -> Option(peer_mail.Endpoint),
) -> Result(Serving(instance), String) {
  listen_serving(config, daemon, upgrade, peer_endpoint, None)
}

/// Starts the daemon listener, serving the web view when `ui` is present.
///
/// ## Examples
///
/// ```gleam
/// // main.listen_serving(config, daemon, upgrade, peers, Some(ui))
/// ```
@internal
pub fn listen_serving(
  config: Config,
  daemon: root.Root(instance),
  upgrade: fn(Request(mist.Connection), server.Attachment(instance)) ->
    Response(mist.ResponseData),
  peer_endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  ui: Option(server.Ui(instance)),
) -> Result(Serving(instance), String) {
  listen_moving(
    config,
    daemon,
    upgrade,
    peer_endpoint,
    ui,
    session_movers.idle(),
    orchestrator_port.unreported(),
    None,
    fn(_) { None },
    fn(_) { Error(Nil) },
    fn(_) { None },
  )
}

/// Starts the daemon listener as `listen_serving` does, with the control its
/// owner commands use to hand sessions to other orchestrators, which
/// `start_movers` builds, and the reads that report on the daemon itself, which
/// `node_reads` builds. `deployment.status` states the daemon's own facts through
/// the same closure the orchestrator port answers a peer with.
///
/// ## Examples
///
/// ```gleam
/// // main.listen_moving(config, daemon, upgrade, peers, Some(ui), movers, reads, None, worktree, gateway_of)
/// ```
@internal
pub fn listen_moving(
  config: Config,
  daemon: root.Root(instance),
  upgrade: fn(Request(mist.Connection), server.Attachment(instance)) ->
    Response(mist.ResponseData),
  peer_endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  ui: Option(server.Ui(instance)),
  movers: session_movers.Control,
  reads: orchestrator_port.Reads,
  projects: Option(project_start.Control),
  worktree: fn(instance) -> Option(fn() -> Result(JsonValue, String)),
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
  insight_seam: fn(instance) -> Option(insight_seam.Seam),
) -> Result(Serving(instance), String) {
  use ready <- result.try(root.ready(daemon, within: 20_000))
  use domain_configuration <- result.try(captured_domain_configuration(
    config.session_defaults,
    "",
  ))

  // The door counts the Insights reads in one process of its own, started with
  // the listener and linked to it. With the flag off nothing is counted, so no
  // process is started.
  use door <- result.try(case config.insights.development {
    insights_settings.DevelopmentOff -> Ok(insight_door.off())
    insights_settings.DevelopmentOn ->
      insight_door.start(insights_settings.DevelopmentOn)
      |> result.replace_error("the Insights door could not start")
  })

  // The switch and the deletion reach a running session through the registry,
  // with the flag on or off, because turning insights off and deleting them
  // work either way. The records behind a card are read the same way.
  let door =
    insight_door.with_seam(door, seam_running(ready.registry, insight_seam))

  let routing =
    server.Config(
      worktree:,
      strand_send: fn(registry, digest, epoch) {
        // Every prompt the control socket delivers is a `Prompt`: an ask ends
        // its run, so the strand is idle and the prompt starts the next one.
        let send = ui_socket.strand_sender(registry, digest, epoch, gateway_of)
        fn(session, strand, text) {
          send(session, strand, text, operator.Prompt)
        }
      },
      daemon:,
      peer_endpoint:,
      domain_configuration:,
      executors: executor_roster(config),
      pools: config.pools,
      directory: session_directory_of(config, ready.registry),
      movers:,
      deployment: deployment.reporting(deployment_reach(config), reads.report),
      ledger: config.ledger,
      executors_reload: executors_reload_for(config, domain_configuration),
      generator: fn() {
        ids.generator(
          clock.from_function(ffi_os.system_time_ms),
          ffi_os.unique_positive_integer(),
        )
      },
      session_upgrade: upgrade,
      ui:,
      projects:,
      insights: door,
      calls: tool_calls(config.tool_feed),
    )
  let builder =
    mist.new(fn(request) { server.handle(routing, request) })
    |> mist.bind(config.bind_host)
    |> mist.port(config.bind_port)

  // Configure IPv6 bind mode if requested.
  let builder = case config.bind_host {
    "::1" -> mist.with_ipv6(builder)
    _ -> builder
  }

  use listener <- result.try(root.start_listener(
    daemon,
    builder,
    within: 15_000,
  ))
  Ok(Serving(daemon, ready, listener))
}

/// The feed of tool calls as the control socket serves it: the journal and the one
/// principal that may read it.
fn tool_calls(feed: ToolFeed) -> Option(server.ToolCalls) {
  case feed.settings, feed.journal {
    tool_feed_settings.RecordedFor(principal:), Some(journal) ->
      Some(server.ToolCalls(reader: principal, journal:))
    tool_feed_settings.RecordedFor(..), None | tool_feed_settings.Off, _ -> None
  }
}

/// Opens the journal of tool calls when the configuration names a reader.
fn start_tool_feed(config: Config) -> Result(Option(call_feed.Feed), String) {
  case config.tool_feed.settings {
    tool_feed_settings.Off -> Ok(None)
    tool_feed_settings.RecordedFor(..) ->
      call_feed.start(
        config.state_root <> "/" <> call_feed.file_name,
        ffi_os.system_time_ms,
      )
      |> result.map(Some)
  }
}

/// What a session is given to write its calls down with.
fn call_source(
  journal: call_feed.Feed,
  names: List(String),
  jev_key: String,
) -> call_tap.Source {
  call_tap.Source(note: call_feed.note(journal, _), secret_names: [
    jev_key,
    ..names
  ])
}

/// Starts the daemon's two places for insight requests when the development
/// flag is on.
fn start_insight_places(
  settings: insights_settings.Settings,
) -> Result(Option(slots.Slots), String) {
  case settings.development {
    insights_settings.DevelopmentOff -> Ok(None)
    insights_settings.DevelopmentOn ->
      slots.start(limit: insight_book.default_pace.daemon_limit)
      |> result.map(Some)
      |> result.replace_error("the insight request counter could not start")
  }
}

/// The session's settings with the daemon's part of its insights, when the
/// daemon makes insights.
fn with_insight_host(
  settings: serve.Settings,
  places: Option(slots.Slots),
  registry: manager.Manager(serve.Resident),
  session: String,
  jev_key: String,
) -> serve.Settings {
  // A daemon with no places has the flag off, so the session gets no part.
  case places {
    None -> settings
    Some(places) -> {
      let host =
        insight_host.Host(
          senders: fn(principals) {
            manager.insight_known(registry, session, principals)
            |> result.replace_error(Nil)
          },
          custody: fn() { custody_token(registry, session) },
          write_copy: manager.write_insight_copy(registry, session, _),
          acquire: slots.acquire(places, _),
          secret_names: [jev_key],
        )

      serve.Settings(
        ..settings,
        insights: insight_host.Wiring(..settings.insights, host: Some(host)),
      )
    }
  }
}

/// The custody token of a session (protocol-change/135, section 9): the move
/// that brought it here, or `""` for one that never moved. A session that is
/// moving or has moved has none.
fn custody_token(
  registry: manager.Manager(serve.Resident),
  session: String,
) -> Result(String, Nil) {
  case manager.custody(registry, session) {
    Ok(catalogue.Resident) -> Ok("")
    Ok(catalogue.Imported(op:, ..)) -> Ok(op)
    Ok(catalogue.Moving(..)) | Ok(catalogue.Moved(..)) | Error(_) -> Error(Nil)
  }
}

/// What the door asks of the running session of an id: its press, its
/// deletion and its sources. A session that is not running refuses each as not
/// resident.
fn seam_running(
  registry: manager.Manager(instance),
  insight_seam: fn(instance) -> Option(insight_seam.Seam),
) -> insight_door.Reach {
  let found = fn(session) {
    use instance <- result.try(
      manager.resolve(registry, session) |> result.replace_error(Nil),
    )
    insight_seam(instance) |> option.to_result(Nil)
  }

  insight_door.Reach(
    press: fn(session, change) {
      use held <- result.try(
        found(session) |> result.replace_error(insight_door.NotResident),
      )

      insight_seam.press(held, change) |> result.map_error(insight_door.Refused)
    },
    erase: fn(session) {
      use held <- result.try(
        found(session) |> result.replace_error(insight_door.NotRunning),
      )

      insight_seam.erase(held) |> result.map_error(insight_door.Declined)
    },
    source: fn(session, id) {
      use held <- result.try(
        found(session) |> result.replace_error(insight_door.NotRunning),
      )

      insight_seam.source(held, id) |> result.map_error(insight_door.Declined)
    },
  )
}

/// Capture the daemon owner's choice before any session is admitted. The final
/// --config wins just as in the session resolver; absence stays explicit.
fn captured_domain_configuration(
  arguments: List(String),
  selected: String,
) -> Result(String, String) {
  case arguments {
    [] ->
      case selected {
        "" -> Ok("")
        path -> bootstrap.absolute_path(path)
      }
    ["--config", path, ..rest] -> captured_domain_configuration(rest, path)
    [_, ..rest] -> captured_domain_configuration(rest, selected)
  }
}

/// The settings of a session shaped by its project standing, or the settings
/// unchanged for an ordinary session.
fn seated(
  config: Config,
  registry: manager.Manager(serve.Resident),
  session: String,
  settings: serve.Settings,
) -> Result(serve.Settings, String) {
  // A daemon started without project mode has no book, so no session of it can
  // have a project standing.
  case config.projects.book {
    None -> Ok(settings)
    Some(book) -> {
      use seat <- result.map(project_start.seat(
        registry,
        book,
        session,
        settings.base_policy,
        config.projects.settings.lookups,
        config.projects.settings.local_work,
      ))

      // Only the router and the workers of a project are seated. Every other
      // session keeps the settings it was opened with.
      case seat {
        Some(found) -> serve.seat_project(settings, found)
        None -> settings
      }
    }
  }
}

/// The projects' shared files under this daemon's state root, bounded by the
/// `[project]` table.
fn shared_files(
  settings: project_settings.Settings,
  state_root: String,
) -> project_store.Store {
  project_store.Store(
    state_root:,
    limits: project_settings.file_limits(settings),
    now_ms: bootstrap.system_time_ms,
  )
}

/// The control commands' view of project mode, or none for a daemon whose
/// startup did not make the table.
fn project_control(
  config: Config,
  ready: root.Ready(serve.Resident),
  teams: Option(project_teams.Teams),
  logger: Logger,
) -> Option(project_start.Control) {
  case config.projects.book {
    None -> None
    Some(book) ->
      case project_env(config, ready, book, logger) {
        Error(_) -> None
        Ok(env) ->
          Some(project_start.Control(
            book:,
            teams: option.map(teams, project_start.team_door(env, _))
              |> option.lazy_unwrap(project_start.no_teams),
            places: project_start.places(env),
            files: project_start.shelf(
              env.registry,
              shared_files(config.projects.settings, ready.state_root),
            ),
            create: fn(workspace, name, profile) {
              project_start.create(env, workspace, name, profile)
            },
            judge: fn(project) {
              project_start.judge(
                env,
                fn(registration, selected) {
                  serve.resolve_managed(
                    config.session_defaults,
                    registration,
                    selected,
                    ready.state_root,
                  )
                },
                project,
              )
            },
            jev: project_verdict.Jev(
              default: config.projects.settings.router,
              setting: project_jev_judge.Setting(
                client: env.jev,
                model: config.jev.settings.model,
                percent: config.projects.settings.jev_min_probability,
                agents: list.map(config.projects.settings.agents, fn(agent) {
                  agent.use_for
                }),
              ),
            ),
          ))
      }
  }
}

/// What project startup needs from the ready daemon.
///
/// ## Examples
///
/// ```gleam
/// // main.project_env(config, ready, logger)
/// ```
@internal
pub fn project_env(
  config: Config,
  ready: root.Ready(serve.Resident),
  book: project_book.Book,
  logger: Logger,
) -> Result(project_start.Env, String) {
  // The key was resolved and the model surveyed once, by `prepare_startup`, so
  // the env of every project shares the one metered client.
  use domain_configuration <- result.map(captured_domain_configuration(
    config.session_defaults,
    "",
  ))
  project_start.Env(
    book:,
    registry: ready.registry,
    sessions: ready.sessions_directory,
    state_root: ready.state_root,
    generator: fn() {
      ids.generator(
        clock.from_function(ffi_os.system_time_ms),
        ffi_os.unique_positive_integer(),
      )
    },
    domain_configuration:,
    worktrees_for: fn(workspace) {
      use machine <- result.try(executor_plane.machine(
        config.session_defaults,
        domain_configuration,
        config.state_root,
        logger,
      ))

      // A daemon with no `[workspaces]` runs no executor host, so nothing has
      // migrated the ledger the worktree service writes to.
      use Nil <- result.try(executor_plane.ensure_ledger(machine.state_root))
      executor_plane.worktrees_of(machine, [workspace])
    },
    now_ms: ffi_os.system_time_ms,
    max_workers: config.projects.settings.max_workers,
    states: config.state_node,
    handovers: config.projects.settings.handovers,
    mcp_servers: fn() {
      // The same reading of the file and its secrets as a machine's own servers get.
      use machine <- result.map(executor_plane.machine(
        config.session_defaults,
        domain_configuration,
        config.state_root,
        logger,
      ))

      #(
        machine.mcp_servers,
        mcp.Options(..mcp.default_options(), secrets: machine.secrets),
      )
    },
    policy: project_host.Policy(
      place: project_place.Here,
      check: config.projects.settings.check,
      setup: config.projects.settings.setup,
      protected_paths: config.projects.settings.protected_paths,
      replies: project_overrides.HoldEvery,
      publish: config.projects.settings.publish,
      check_wall_ms: project_host.idle_policy.check_wall_ms,
      setup_wall_ms: project_host.idle_policy.setup_wall_ms,
      sources: config.projects.settings.sources,
      router: config.projects.settings.router,
      jev_min_probability: config.projects.settings.jev_min_probability,
      jev_model: config.jev.settings.model,
      agents: config.projects.settings.agents,
      max_reminders: config.projects.settings.max_reminders,
      local_work: config.projects.settings.local_work,
    ),
    jev: config.jev.client,
    logger:,
  )
}

/// Starts the actor of every active project and reopens its router and its
/// live workers, once the registry is ready. A daemon with no projects does
/// nothing here. Only rows the owner wrote open sessions at boot.
///
/// The process that keeps the teams starts first and is answered, so that a team whose
/// time ran out while the daemon was down begins to end while the others come back.
///
/// ## Examples
///
/// ```gleam
/// // main.reopen_projects(config, daemon, logger)
/// ```
@internal
pub fn reopen_projects(
  config: Config,
  daemon: root.Root(serve.Resident),
  logger: Logger,
) -> Result(Option(project_teams.Teams), String) {
  // A daemon without a book has no projects to reopen. Otherwise the registry
  // must be ready first, because reopening resumes sessions through it.
  case config.projects.book {
    None -> Ok(None)
    Some(book) -> {
      use ready <- result.try(root.ready(daemon, within: 20_000))
      use env <- result.try(project_env(config, ready, book, logger))
      use teams <- result.map(project_start.teams(env))
      project_start.reopen(env)
      Some(teams)
    }
  }
}

/// Main daemon runtime execution loop coordinating subsystems and wait signals.
fn run(
  config: Config,
  paths: endpoint.Paths,
  fence: endpoint.Fence,
  daemon: root.Root(serve.Resident),
  logger: Logger,
) -> Nil {
  let watch = process.monitor(root.pid(daemon))
  let signals = process.new_subject()
  host.relay_sigterm(signals, ffi_os.wait_for_sigterm)

  // Execute daemon startup sequence under signal monitoring.
  case
    {
      use member <- result.try(start_directory(config, logger))
      let config = Config(..config, member:)
      use keepers <- result.try(start_link_keepers(config, logger))
      let config = Config(..config, keepers:)
      let states = config.state_node.endpoint
      use Nil <- result.try(start_owner_identity(config, logger))
      use executor <- result.try(start_executor(config, states, logger))
      use Nil <- result.try(start_untrusted(config, executor, logger))
      use Nil <- result.try(sweep_delegate_sessions(
        config,
        daemon,
        logger,
        ffi_os.system_time_ms(),
      ))
      use teams <- result.try(reopen_projects(config, daemon, logger))
      use movers <- result.try(start_movers(config, daemon, logger))
      use reads <- result.try(node_reads(config, daemon, executor, movers))
      use Nil <- result.try(start_orchestrator_port(
        config,
        daemon,
        logger,
        fn(resident: serve.Resident) { Some(resident.peer) },
        fn(resident: serve.Resident) { resident.spawns },
        fn(resident: serve.Resident) { resident.inbox },
        fn(resident: serve.Resident) { resident.relay },
        fn(resident: serve.Resident) { resident.gateway },
        movers,
        reads,
        states,
      ))
      use Nil <- result.try(start_release_drain(config, daemon, logger))
      use Nil <- result.try(start_delegate_sweep(config, daemon, logger))
      use ui <- result.try(web_view(config, daemon))
      use ready <- result.try(root.ready(daemon, within: 20_000))
      let projects = project_control(config, ready, teams, logger)
      use serving <- result.try(
        listen_moving(
          config,
          daemon,
          fn(request, attachment) {
            session_socket.upgrade(
              daemon,
              request,
              attachment,
              attachment.instance.gateway,
            )
          },
          fn(resident: serve.Resident) { Some(resident.peer) },
          ui,
          movers,
          reads,
          projects,
          fn(resident: serve.Resident) { Some(resident.worktree) },
          fn(resident: serve.Resident) { Ok(resident.gateway) },
          fn(resident: serve.Resident) { Some(resident.insights) },
        ),
      )
      publish_endpoint(config, serving, paths, fence)
      |> result.replace(#(serving, executor))
    }
  {
    Error(reason) -> {
      log.error(logger, "daemon.start_failed", [field.text("reason", reason)])
      let outcome = root.shutdown(daemon, within: 30_000)
      report_shutdown(logger, outcome)
      ffi_os.halt(1)
    }
    Ok(#(serving, executor)) -> {
      // Format host string for startup log message.
      let host = case config.bind_host {
        "::1" -> "[::1]"
        host -> host
      }

      io.println(
        "loomd: daemon listening on ws://"
        <> host
        <> ":"
        <> int.to_string(serving.listener.port)
        <> "/v2/control (token file "
        <> serving.ready.state_root
        <> "/owner.token)",
      )

      // Print web view status notice if enabled.
      case config.view {
        ViewOn(_) ->
          io.println("loomd: web view on; run `loom ui` for your home page")
        ViewOff -> Nil
      }

      log.info(logger, "daemon.listening", [
        field.count("port", serving.listener.port),
      ])
      wait(daemon, watch, executor, signals, logger)
    }
  }
}

/// The web view's assets, tables and socket, when startup enabled the UI.
/// The tables' actor is linked to this process, which lives as long as the
/// daemon does.
fn web_view(
  config: Config,
  daemon: root.Root(serve.Resident),
) -> Result(Option(server.Ui(serve.Resident)), String) {
  // Launch web view server if enabled in configuration.
  case config.view {
    ViewOff -> Ok(None)
    ViewOn(origins:) -> {
      // The page's assets are read once, here, so a release that lost one
      // refuses `--ui` at startup rather than serving a page without it.
      use assets <- result.try(ui_assets.load())
      use sessions <- result.try(
        ui_sessions.start(ui_sessions.production(bootstrap.monotonic_time_ms)),
      )

      // The login's root key is read here, once, with the registry that can
      // revoke the rows of a lost one (`ui_login.root_key`): a key that is
      // present and wrong refuses `--ui` at startup rather than serving a view
      // whose logins can never verify.
      use ready <- result.try(root.ready(daemon, within: 20_000))

      // The relayed session page asks the orchestrators this daemon is configured
      // with over its distribution (protocol-change/094). A daemon with none can
      // name no orchestrator, so its relay answers every name as not configured.
      // Route through membership when configured; otherwise refuse every name.
      let relay = case config.membership {
        Some(membership) ->
          top_relay.over(membership, orchestrator_roster(config))
        None ->
          top_relay.through(
            fn(name) { Error(top_relay.NotConfigured(name)) },
            top_relay.production(),
          )
      }

      use root_key <- result.map(ui_login.root_key(
        ready.state_root,
        ready.registry,
      ))
      Some(
        server.Ui(
          sessions:,
          origins:,
          result_reader: fn(resident: serve.Resident) { resident.result_reader },
          assets:,
          root_key:,
          upgrade: fn(request, attachment, open, register, seen) {
            ui_socket.upgrade(
              daemon,
              request,
              attachment,
              attachment.instance.gateway,
              attachment.instance.worktree,
              sessions,
              open,
              register,
              seen,
            )
          },
          home: fn(request, attachment, open, seen, visit, register) {
            ui_socket.upgrade_home(
              daemon,
              request,
              attachment,
              sessions,
              open,
              seen,
              fn(resident: serve.Resident) { Ok(resident.gateway) },
              relay,
              visit,
              register,
            )
          },
          admin: fn(request, attachment, open, ceiling) {
            ui_socket.upgrade_admin(
              daemon,
              request,
              attachment,
              sessions,
              open,
              ceiling,
            )
          },
        ),
      )
    }
  }
}

/// Awaits termination signals or lifecycle exit events.
fn wait(
  daemon: root.Root(instance),
  watch: process.Monitor,
  executor: Option(ExecutorHost),
  signals: process.Subject(host.Stop),
  logger: Logger,
) {
  let selector =
    process.new_selector()
    |> process.select_map(signals, Signal)
    |> process.select_specific_monitor(watch, fn(down) { RootGone(down.reason) })

  // Monitor executor process if running locally.
  let selector = case executor {
    Some(hosted) ->
      process.select_specific_monitor(selector, hosted.monitor, fn(down) {
        ExecutorGone(down.reason)
      })
    None -> selector
  }

  // Await incoming OS signal or supervised process DOWN event.
  case process.selector_receive_forever(selector) {
    Signal(host.Signalled) -> {
      let outcome = root.shutdown(daemon, within: 30_000)
      report_shutdown(logger, outcome)

      // Return process exit code depending on shutdown outcome.
      case outcome {
        Ok(Nil) -> Nil
        Error(_) -> ffi_os.halt(1)
      }
    }
    RootGone(process.Normal) -> log.info(logger, "daemon.stopped", [])
    RootGone(process.Killed)
    | RootGone(process.Abnormal(_))
    | Signal(host.Faulted(..)) -> {
      log.error(logger, "daemon.retirement_unconfirmed", [])
      ffi_os.halt(1)
    }

    // The host ending at all, however it ended, is fatal: see `start_executor`
    // for why it is never restarted on its own.
    ExecutorGone(_reason) -> {
      log.error(logger, "daemon.executor_lost", [])
      ffi_os.halt(1)
    }
  }
}

/// Reports clean shutdown or abnormal exit details to stderr.
fn report_shutdown(logger: Logger, outcome: Result(Nil, String)) {
  case outcome {
    Ok(Nil) -> log.info(logger, "daemon.stopped", [])
    Error(reason) ->
      log.error(logger, "daemon.retirement_unconfirmed", [
        field.text("reason", reason),
      ])
  }
}

/// Supplies resident-only peer resolution and catalogue-only discovery.
/// This closure carries manager handles, never a session Runtime graph.
///
/// ## Examples
///
/// ```gleam
/// // main.peer_directory(registry, fn(resident) { resident.peer })
/// ```
@internal
pub fn peer_directory(
  registry: manager.Manager(instance),
  endpoint: fn(instance) -> peer_mail.Endpoint,
) -> peers.Directory {
  peer_directory_across(registry, endpoint, session_directory.none())
}

/// Supplies the peer directory a session's tools use: a resident session
/// resolves to its Agency, and a session another orchestrator owns resolves to
/// that orchestrator's port, found through `sessions` (`peers.routed`).
///
/// ## Examples
///
/// ```gleam
/// // main.peer_directory_across(registry, fn(resident) { resident.peer }, sessions)
/// ```
@internal
pub fn peer_directory_across(
  registry: manager.Manager(instance),
  endpoint: fn(instance) -> peer_mail.Endpoint,
  sessions: session_directory.Directory,
) -> peers.Directory {
  peers.Directory(
    resolve: peers.routed(
      server.local_peer(registry, fn(resident) { Ok(endpoint(resident)) }),
      sessions,
    ),
    describe: peers.described(server.local_description(registry), sessions),
  )
}
