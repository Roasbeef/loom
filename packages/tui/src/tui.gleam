//// A pure-Gleam Loom terminal client built on etui.
////
//// The terminal process owns one immutable `Model`. Keyboard, mouse, paste,
//// websocket, and periodic inbox events each reduce that model before `view`
//// renders the next frame; no widget owns hidden conversation state. The
//// websocket actor owns transport I/O, while this process alone decides which
//// frozen ClientGateway command an operator action means. Durable entries
//// replace matching transient streams, keeping replay and live output from
//// appearing twice at the settlement boundary.
////
//// This module holds the entry points (`main` and the launch parsing,
//// `new_model`, `loop`, `run_script`, `replay_steps`, `connect_remote`) and
//// the event dispatch (`update`, `apply_input`, `settle_update`). The work
//// each event does lives in the modules under `tui/` and, for the session's
//// half of it, in `session_view`, which form a strict import order because
//// Gleam forbids cycles and none of them may import this one. The shared
//// step is in `session_view`: `session_view/model` holds the session state,
//// `session_view/outbound` sends command frames, `session_view/surfaces`
//// services the side-surface reads, `session_view/event_fold` and
//// `session_view/lane_fold` fold pushed events and lane updates,
//// `session_view/commands` carries out an operator's commands, and
//// `session_view/transcript_lines` builds transcript lines. The terminal's
//// half is under `tui/`: `tui/model` holds the `Model` record, its `View`
//// and the binding of the shared record's handles; `tui/layout` computes
//// screen geometry and `tui/render` paints it; `tui/inbound` runs the loop
//// over the lane's updates and applies what each recorded for the
//// terminal's surfaces; `tui/session_control` runs daemon control
//// requests; `tui/projection` maintains the transcript row caches;
//// `tui/submit` handles composer submission; `tui/interaction` handles keys,
//// pastes and the mouse; and `tui/tick` drains the inboxes on each tick.
////
//// The split is also a compile-time measure. Gleam compiles every module
//// with the Erlang inliner, which never attempts a call into another
//// module, so a long chain of steps applied to an expensive expression is
//// only a hazard inside one module. `docs/execution.md` §8 has the history.
////
//// ## Flow
////
//// `main` → `parse_launch` → `interactive` → `update` → `step` → `reduce` → `settle_update`
////
//// 1. `main` answers help first (`help_for`), peels `--record` off the arguments,
////    and lets `parse_launch` classify what is left into a `Launch`.
//// 2. Launches that are not a terminal (version, update, ext, distribution,
////    `replay`, sessions, claim, enroll, access, view) run to completion in
////    their own functions. `loom sessions list` is `list_registrations`, which
////    ends with the other orchestrators' sessions unless `--local` is given,
////    and `loom sessions elsewhere` is `elsewhere_registrations`.
//// 3. `interactive_terminal` refuses a detached stdin, then `interactive` builds
////    the model with `new_model` and connects it: `attach_daemon` for a local
////    daemon, `connect_remote` for a remote address.
//// 4. `interactive` opens the recording, starts the Herdr reporter and hands
////    `update`, `render.view` and the quit test to etui's loop.
//// 5. `update` turns one input into a message and calls `step`, which admits
////    arrivals or sends an input through `reduce`.
//// 6. `reduce` starts the step, dispatches the event in `apply_input`, and
////    `settle_update` finishes what every event shares before the effects are
////    taken for the loop to perform.

import argv
import core/accounting
import core/agency_limits
import core/json
import etui/app
import etui/backend
import etui/backend/default
import etui/buffer
import etui/geometry
import etui/widgets/textarea as text_area
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleam/time/calendar
import gleam/time/duration
import gleam/time/timestamp
import host/bootstrap as host_bootstrap
import host/build_identity
import host/claim as claim_token
import host/endpoint
import host/login
import session_view/advisor_history
import session_view/agent_roster
import session_view/attempt
import session_view/attempt_replay
import session_view/block_summary
import session_view/btw
import session_view/cache_watch
import session_view/completion_summary
import session_view/connection_event
import session_view/context_view
import session_view/evolution
import session_view/evolution_pending
import session_view/generation_rate
import session_view/history_view
import session_view/model.{
  Disconnected, HoldGoalReport, Preview, Replaying, Shared,
} as session_model
import session_view/move_candidates
import session_view/msg as session_msg
import session_view/project_board
import session_view/project_held
import session_view/project_notebook
import session_view/queue_request
import session_view/remote_transcript
import session_view/session_channel
import session_view/shared_set
import session_view/step as session_step
import session_view/text_hygiene
import session_view/transcript_line.{
  Assistant, Line, Reasoning, System, ToolResult,
}
import session_view/worktree_view
import simplifile
import tui/access as access_command
import tui/acp/server as acp_server
import tui/admission
import tui/agent_strip
import tui/appearance
import tui/ask_board
import tui/attachment
import tui/bootstrap
import tui/buffered
import tui/claim
import tui/connection
import tui/daemon
import tui/daemon/protocol as control_protocol
import tui/daemon/selection as daemon_selection
import tui/demo_image
import tui/deployment_view
import tui/device_code
import tui/directory_view
import tui/effect
import tui/elsewhere_view
import tui/frame
import tui/image_plan
import tui/image_shown
import tui/image_support
import tui/inbound
import tui/interaction
import tui/internal/ffi_terminal
import tui/job
import tui/job_runner
import tui/layout
import tui/layout_save
import tui/model.{
  type Model, DiffHidden, Model, Newer, NoClipboard, NoOverlay, Older,
  PromptNext, ReconnectIdle, TerminalClipboard,
} as tui_model
import tui/msg
import tui/note_panel
import tui/pacing
import tui/placement
import tui/project_control
import tui/project_offer
import tui/project_place_cli
import tui/project_settings_cli
import tui/projection
import tui/queue_editor
import tui/recording
import tui/render
import tui/run
import tui/runtime
import tui/session_control
import tui/session_selector
import tui/session_table
import tui/submit
import tui/summary_panel
import tui/tick
import tui/update
import tui/update/download
import tui/update/options as update_options
import tui/view_link
import tui/view_set
import tui/virtual_backend
import tui/vm_ensure
import tui/workspace

type Launch {
  // Build reporting reads launcher metadata without opening a terminal or daemon.
  Version

  Demo
  Local(bootstrap.Options, landing: Landing)

  // `loom --vm` is a local launch that first makes the workspace's microVM
  // guest ready (`tui/vm_ensure`) and then continues as `Local` with the
  // executor placement of `--executor <guest> --workspace <name>`. The options
  // hold the launch's own workspace directory, which `--executor` would have
  // taken as a registered name.
  Vm(options: bootstrap.Options, flags: List(String))

  // `loom project board --watch` keeps the project board open in the terminal
  // (protocol-change/106). It is a local launch that lands on the board in
  // place of the session catalogue.
  ProjectWatch(options: bootstrap.Options)

  // `loom ui --session <id>` prints a link that opens the session's web
  // view (protocol-change/051), an observer's page unless `--operate` asks
  // for an operator's, and with `--open` also opens it. It installs no
  // terminal state. `--ui` anywhere in argv is the older spelling of the
  // same command.
  View(request: ViewRequest)
  Remote(address: String, session: String, token: String)
  Invalid(reason: String)

  // `loom ext …`, `loom evolution …`, `loom distribution …` (`dist` for
  // short) and `loom executor …` are not
  // terminal applications at all: they are passthroughs to `loomd`, whose
  // own subcommand owns every verb. Forwarding rather than reimplementing
  // is what stops the launcher and the server disagreeing about what an
  // install did, or about which certificate a provisioned node holds. The
  // `verb` is the server subcommand, spelled the way the server spells it.
  Forward(verb: String, arguments: List(String))

  // Updates run before terminal setup and own their daemon restart policy.
  Update(arguments: List(String))

  // `loom replay …` is not one either: it installs no terminal state and
  // opens no socket. It plays a recording through the virtual backend and
  // prints frames, which is how an agent with no terminal sees what the
  // client would have drawn.
  //
  // Only the last frame is reproducible across runs. The client renders a
  // paced event's frame or leaves the previous one on screen depending on
  // how long ago it last drew, so which of the two `--at` and `--all` show
  // for a key press depends on the machine; the settling tick before the
  // last frame is a flush point, so that one is always the current frame.
  // A recording's own first `resize` also supersedes `--width`/`--height`,
  // which therefore only size the frames before it.
  Replay(
    path: String,
    frames: FrameSelection,
    size: backend.TerminalSize,
    colour: Colour,
  )

  // `loom claim …` and `loom enroll …` are the invitee's side of an owner's
  // invitation (protocol-change/053). Neither installs terminal state; claim
  // opens one short socket to `/v2/claim`, and enroll opens none.
  ClaimAccess(arguments: List(String))
  Enroll(arguments: List(String))

  // `loom access …` is the owner's side: the same commands as `loomd access`,
  // from the client shipment, against the local daemon or, with `--addr` and
  // `--token-file`, a remote one. It installs no terminal state either.
  Access(arguments: List(String))

  // `loom sessions …` installs no terminal state either. It reaches the
  // control endpoint as the owner over the same bootstrap ladder the picker
  // uses, prints one line per row or one line of outcome, and exits with a
  // status. Listing and deleting are the two things the picker could do that
  // a person with no terminal open still needs.
  Sessions(options: bootstrap.Options, command: SessionsCommand)

  // `loom deployment …` reads the machines the daemon is configured with
  // (protocol-change/085). It is the same kind of command as `sessions`: no
  // terminal state, one control connection as the owner, and one printed
  // answer or one failure with an exit status.
  Deployment(options: bootstrap.Options, command: DeploymentCommand)

  // `loom directory status` reads the session directory's cluster view from the
  // daemon (protocol-change/083). It is the same kind of command as `deployment`:
  // no terminal state, one control connection as the owner, and one printed
  // answer or one failure with an exit status.
  Directory(options: bootstrap.Options, output: Output)

  /// `loom project init | post | board`: project mode for the repository in
  /// the working directory (`protocol-change/106`).
  Project(options: bootstrap.Options, command: ProjectCommand)

  // `loom run -p …` is the headless one-shot client (issue #492): it creates a
  // session, sends one prompt, waits for the run to end, prints one JSON line
  // and exits with the verdict. It installs no terminal state.
  Run(request: run.Request)

  // Arguments `loom run` refused. They exit 2 rather than the 1 every other
  // rejected launch uses, because a harness tells bad arguments from a failed
  // run by the status alone.
  RunRefused(reason: String)

  // `loom acp` speaks the Agent Client Protocol on standard input and output
  // (issue #1026). Like `run` it installs no terminal state; the frames it
  // writes are the whole of standard output.
  Acp(config: acp_server.Config)

  // Arguments `loom acp` refused. They exit 2, as `run` does, so a launching
  // orchestrator can tell bad arguments from a protocol failure by status.
  AcpRefused(reason: String)
}

// The two catalogue verbs the launcher owns. `rm` carries its consent so the
// parser settles the question and the runner never re-derives it from flags.
// `list` carries its own `Showing` for the same reason: the parser is the
// one place `--all` is read, so the runner never re-derives the question
// from flags either.
/// What `loom project` was asked to do.
@internal
pub type ProjectCommand {
  /// Make a project for the working directory and show its router session,
  /// then set its `check` and `setup`: from the flags when they are given, else
  /// from the daemon's proposal, which a person confirms on a terminal.
  ProjectInit(
    /// The check command from `--check`, if given.
    check: Option(String),
    /// The setup command from `--setup`, if given.
    setup: Option(String),
    /// The model profile from `--model-profile`, if given. The project's router
    /// and its workers start on it.
    profile: Option(String),
  )

  /// Bring the working directory's archived project back.
  ProjectRestore

  /// Read or change the project as a place to work: its texts, its sessions,
  /// whether it is archived, and its conversation.
  ProjectPlace(
    /// What to do.
    verb: project_place_cli.Verb,
  )

  /// Show the project's settings, each with where its value came from.
  ProjectSettings

  /// Hold a value for the project, in place of the one `loom.toml` gives.
  ProjectSet(
    /// The key, such as `check`.
    key: String,
    /// The value's words.
    values: List(String),
    /// The URL `publish` is being turned on for, which must be named.
    publish_to: Option(String),
  )

  /// Give a key back to the value `loom.toml` gives.
  ProjectUnset(
    /// The key.
    key: String,
  )

  /// Post the owner's text as an explicit trigger.
  ProjectPost(
    /// The text.
    text: String,
  )

  /// Show the board, with what needs a person first.
  ProjectBoard

  /// Set a rule's mode. The daemon refuses `auto` without a passing verdict.
  ProjectMode(
    /// The rule's name.
    rule: String,
    /// The mode to set.
    mode: project_board.RuleMode,
  )

  /// Run a verdict for a rule. The live lane spends model calls and is asked
  /// for by name with `--live`; it replies that the run started.
  ProjectVerdict(
    /// The rule's name.
    rule: String,
    /// The lane to measure in.
    lane: project_board.Lane,
  )

  /// Do something to one ticket that the board lists as a person's to do. The
  /// daemon decides whether it may be done now and refuses in words when not.
  ProjectTicket(
    /// The ticket's id, as `board` prints it.
    ticket: String,
    /// What to do.
    verb: TicketVerb,
  )
}

/// What `loom project` can do to a ticket, one for each action the board lists.
@internal
pub type TicketVerb {
  /// Publish the ticket's latest commit. It is the way past a failed check, and
  /// the project's `publish` setting still decides whether anything leaves.
  Publish

  /// Put the ticket's latest commit on a branch of the owner's own repository.
  /// Nothing leaves the machine and the checked-out branch does not move.
  Land

  /// Ask for a new worker.
  Retry

  /// Run the check again on the commit it already judged.
  Recheck

  /// Accept the ticket's work and close it.
  Close

  /// Withdraw the ticket's mandate for good.
  Stop

  /// Answer the worker's open question.
  Answer(
    /// The answer.
    text: String,
  )
}

/// The `loom sessions` subcommands.
pub type SessionsCommand {
  ListRegistrations(showing: Showing, reach: Reach)
  RemoveRegistration(session_id: String, consent: Consent)

  // Hands a session to the orchestrator the daemon's `[orchestrators.<name>]`
  // table calls `to` (protocol-change/078, phase 5).
  MoveRegistration(session_id: String, to: String)

  // Says which orchestrators could take a session, for `move` given no
  // destination (protocol-change/085, the addendum on Move and Abandon). It
  // moves nothing and exits nonzero, since the command the person meant has not
  // run.
  ListDestinations(session_id: String)

  // Gives up the move of a session now, with `--abandon`. Only a directory
  // member accepts it.
  AbandonRegistration(session_id: String)

  // Reads the sessions the daemon's other orchestrators list, a page of each,
  // or with a key and a cursor the next page of one (protocol-change/085).
  ListElsewhere(
    orchestrator: Option(String),
    after: Option(String),
    output: Output,
  )
}

/// Whose sessions `loom sessions list` prints.
@internal
pub type Reach {
  /// The daemon's own, followed by the sessions its other orchestrators list.
  AllOrchestrators

  /// The daemon's own and nothing else, which is what `--local` selects and
  /// what a script that parses the lines wants.
  ThisDaemonOnly
}

/// The two views of `deployment.status` the launcher prints.
@internal
pub type DeploymentCommand {
  /// The verdict, the nodes and the links among them, or with a `node` the one
  /// configured node that key names and its long lists.
  ShowDeployment(node: Option(String), output: Output)

  /// The executors and pools a session may be created on, with their states.
  ShowExecutors(output: Output)
}

/// How a deployment view is printed.
@internal
pub type Output {
  /// The table, drawn by `tui/deployment_view`.
  AsText

  /// The daemon's reply body as it sent it, for a script.
  AsJson
}

// Whether the person has already agreed to lose a conversation. `--yes` is
// the whole of the second variant; without it the runner asks, and refuses
// when there is no terminal to ask.
@internal
pub type Consent {
  AskAtTerminal
  GivenOnCommandLine
}

/// Which rows `loom sessions list` prints.
///
/// The resident track is the daemon's active catalogue: a runtime that is
/// up, one starting or stopping, and a stuck cleanup all belong to it,
/// because each still occupies the daemon rather than sitting idle. A
/// saved registration and a bare reservation are the idle remainder, and
/// stay out of the default view until `--all` asks for the whole
/// catalogue.
@internal
pub type Showing {
  ResidentOnly
  Every
}

// Which of a replay's frames to print. A recording produces one frame per
// event, and the interesting one is almost always the last, so that is the
// default rather than a flag.
type FrameSelection {
  LastFrame
  FrameAt(index: Int)
  AllFrames
}

// Whether one-shot output keeps the colour its frame was drawn with. The
// default follows the terminal: a person watching gets the styled frame, and
// a pipe, a file, or a golden-file comparison gets plain text with no escape
// sequences. `--plain` forces the second for a terminal that cannot show the
// first.
type Colour {
  FollowTerminal
  PlainText
}

// The replay flags, gathered before a Launch is built so an unparseable
// combination is one Invalid rather than a half-applied set.
type ReplayOptions {
  ReplayOptions(frames: FrameSelection, width: Int, height: Int, colour: Colour)
}

/// Runs the interactive terminal client.
///
/// ## Examples
///
/// ```sh
/// loom --addr ws://127.0.0.1:8080/v1/ws --session demo
/// ```
pub fn main() {
  // `--record` is answered here rather than inside `parse_launch` because
  // it qualifies every interactive launch rather than choosing one, and
  // the local-option parser refuses flags it does not own.
  //
  // The two launches that are not interactive keep their arguments
  // untouched. `loom ext` is a pipe to the server and every word of it is
  // the server's, so a launcher that removed a pair because it recognised
  // the name would silently change what the server was asked to do; a
  // subcommand taking a `--record` of its own is the day that bites, and
  // the passthrough is meant to be the one place that cannot happen.
  // `replay` has its own parser and no recorder to open.
  let raw = argv.load().arguments

  // Handle main branch dispatch.
  case help_for(raw) {
    Some(usage) -> io.println(usage)
    None -> {
      // Help has already returned. Suppress logger output for launches that
      // may enter the terminal; rejected launches still exit directly without
      // installing terminal state.
      ffi_terminal.silence_logger()

      // Handle main branch dispatch.
      let #(record, arguments) = case raw {
        ["ext", ..]
        | ["evolution", ..]
        | ["distribution", ..]
        | ["dist", ..]
        | ["executor", ..]
        | ["vm", ..]
        | ["replay", ..]
        | ["sessions", ..]
        | ["deployment", ..]
        | ["directory", ..]
        | ["project", ..]
        | ["run", ..]
        | ["acp", ..]
        | ["claim", ..]
        | ["enroll", ..]
        | ["access", ..]
        | ["ui", ..]
        | ["--ui", ..]
        | ["update", ..]
        | ["version", ..]
        | ["--version", ..] -> #("", raw)
        _other -> take_flag(raw, "--record")
      }

      let launch = parse_launch(arguments)

      // Handle main branch dispatch.
      case launch {
        // The passthrough runs before a single line of terminal setup: this
        // process is a pipe for the duration and then it is gone.
        Version -> print_version()
        Forward(verb:, arguments:) -> forward(verb, arguments)
        Update(arguments:) -> run_update(arguments)
        Replay(path:, frames:, size:, colour:) ->
          replay(path, frames, size, colour)
        Sessions(options:, command:) -> run_sessions(options, command)
        Deployment(options:, command:) -> run_deployment(options, command)
        Directory(options:, output:) -> run_directory(options, output)
        Project(options:, command:) -> run_project(options, command)
        Run(request:) -> finish_run(request)
        RunRefused(reason:) -> refuse_run(reason)
        Acp(config:) -> finish_acp(config)
        AcpRefused(reason:) -> refuse_acp(reason)
        ClaimAccess(arguments:) -> claim.claim_main(arguments)
        Enroll(arguments:) -> claim.enroll_main(arguments)
        Access(arguments:) -> access_command.main(arguments)
        View(request:) -> run_view(request)
        Invalid(reason) -> rejected_launch(reason)
        Vm(options:, flags:) -> interactive_vm(options, flags, record)
        Demo | Local(..) | Remote(..) | ProjectWatch(..) ->
          interactive_terminal(launch, record)
      }
    }
  }
}

/// Runs `loom --vm`: the guest is made ready before the daemon is resolved and
/// before the alternate screen, so a failure prints on the ordinary terminal and
/// ends with the status `ensure` gave. A launch with no terminal is refused
/// first, so a script never boots a guest for a screen it cannot draw.
///
/// The guest serves the repository a plain launch would create its sessions
/// for: the nearest `.git` ancestor of the directory (`vm_directory`), so a
/// launch from a subdirectory finds the guest the root's launch made. The
/// terminal is there, so `ensure`'s progress is written to it as it happens.
fn interactive_vm(
  options: bootstrap.Options,
  flags: List(String),
  record: String,
) -> Nil {
  case ffi_terminal.require_terminal() {
    Error(reason) -> rejected_launch(reason)
    Ok(Nil) ->
      case
        vm_ensure.launch(
          bootstrap.Options(..options, workspace: vm_directory(options)),
          flags:,
          progress: vm_ensure.OnTerminal,
          report: io.println_error,
        )
      {
        Ok(chosen) -> interactive(Local(chosen, ToNewSession), record)
        Error(vm_ensure.Failure(status:, reason:)) -> {
          list.each(vm_ensure.failure_lines(reason), io.println_error)
          ffi_terminal.halt(status)
          Nil
        }
      }
  }
}

/// The directory an interactive `--vm` launch asks the guest to serve: the
/// nearest repository around `--workspace`, or around the current directory
/// when there is none, as `workspace.discover` finds it for a plain launch. A
/// directory with no repository around it is itself.
///
/// ## Examples
///
/// ```gleam
/// assert tui.vm_directory(options_with_workspace("/src/proj/lib")) == "/src/proj"
/// ```
@internal
pub fn vm_directory(options: bootstrap.Options) -> String {
  case options.workspace {
    "" -> workspace.discover().path
    path ->
      case host_bootstrap.absolute_path(path) {
        Ok(absolute) -> workspace.discover_from(absolute).path
        Error(_) -> path
      }
  }
}

/// Establishes and coordinates print version operations for the TUI runtime.
fn print_version() -> Nil {
  let identity = build_identity.current()
  let platform =
    host_bootstrap.getenv("LOOM_BUILD_PLATFORM") |> result.unwrap("unknown")
  io.println(
    "loom "
    <> identity.version
    <> "\ncommit "
    <> identity.commit
    <> "\nplatform "
    <> platform,
  )
}

fn version_usage() -> String {
  "usage: loom version\n       loom --version\n\n"
  <> "Print this client's release version, full build commit and platform.\n"
  <> "Runs without starting a terminal or connecting to the daemon.\n"
}

/// Establishes and coordinates run update operations for the TUI runtime.
fn run_update(arguments: List(String)) -> Nil {
  let outcome = {
    use choices <- result.try(update_options.parse(arguments))
    let platform =
      host_bootstrap.getenv("LOOM_BUILD_PLATFORM")
      |> result.unwrap("")
    let temporary = host_bootstrap.getenv("TMPDIR") |> result.unwrap("/tmp")
    update.run(choices, platform, temporary, download.fetch)
  }

  // Handle run update branch dispatch.
  case outcome {
    Ok(Nil) -> Nil
    Error(reason) -> rejected_launch("update: " <> reason)
  }
}

// Reject a detached launch before it can start a daemon or claim the screen.
// The backend also handles later EOF, since a terminal can close after startup.
fn interactive_terminal(launch: Launch, record: String) -> Nil {
  case ffi_terminal.require_terminal() {
    Ok(Nil) -> interactive(launch, record)
    Error(reason) -> rejected_launch(reason)
  }
}

/// Establishes and coordinates help for operations for the TUI runtime.
fn help_for(arguments: List(String)) -> Option(String) {
  // Handle help for branch dispatch.
  let asks = case arguments {
    ["help", ..] -> True
    _ -> list.contains(arguments, "--help") || list.contains(arguments, "-h")
  }

  // Handle help for branch dispatch.
  case asks {
    False -> None
    True ->
      case arguments {
        // `access` is a topic only in first position, or after `help`. It is
        // also a plausible session name or principal display name, so
        // finding it anywhere would steal `--help` from another command.
        ["access", ..] | ["help", "access", ..] -> Some(access_command.usage())
        _ -> help_topic(arguments)
      }
  }
}

/// Establishes and coordinates help topic operations for the TUI runtime.
fn help_topic(arguments: List(String)) -> Option(String) {
  case list.find(arguments, is_topic) {
    Ok("replay") -> Some(replay_usage())
    Ok("sessions") -> Some(sessions_usage())
    Ok("deployment") -> Some(deployment_usage())
    Ok("directory") -> Some(directory_usage())
    Ok("project") -> Some(project_usage())
    Ok("run") -> Some(run_usage())
    Ok("acp") -> Some(acp_server.usage())
    Ok("claim") | Ok("enroll") -> Some(claim.usage)
    Ok("ext") -> Some(extension_usage())
    Ok("evolution") -> Some(evolution_usage())
    Ok("distribution") | Ok("dist") -> Some(distribution_usage())
    Ok("executor") -> Some(executor_usage())
    Ok("vm") -> Some(vm_usage())
    Ok("update") -> Some(update_options.usage())
    Ok("version") -> Some(version_usage())
    Ok("ui") | Ok("--ui") -> Some(ui_usage())
    Ok(_other) | Error(Nil) -> Some(launch_usage())
  }
}

/// Establishes and coordinates is topic operations for the TUI runtime.
fn is_topic(word: String) -> Bool {
  case word {
    "replay"
    | "sessions"
    | "deployment"
    | "directory"
    | "project"
    | "run"
    | "acp"
    | "ext"
    | "evolution"
    | "distribution"
    | "dist"
    | "executor"
    | "vm"
    | "update"
    | "version"
    | "claim"
    | "enroll"
    | "ui"
    | "--ui" -> True
    _ -> False
  }
}

// A rejected launch has not earned an alternate-screen session. Reporting it
// directly preserves the shell's stdout/stderr and exit-status contract.
fn rejected_launch(reason: String) -> Nil {
  io.println_error("loom: " <> reason)
  ffi_terminal.halt(1)
  Nil
}

/// Establishes and coordinates take flag operations for the TUI runtime.
fn take_flag(arguments: List(String), flag: String) -> #(String, List(String)) {
  case arguments {
    [] | [_] -> #("", arguments)
    [name, value, ..rest] ->
      case name == flag {
        True -> #(value, rest)
        False -> {
          let #(found, remaining) = take_flag([value, ..rest], flag)
          #(found, [name, ..remaining])
        }
      }
  }
}

/// Establishes and coordinates forward operations for the TUI runtime.
fn forward(verb: String, arguments: List(String)) -> Nil {
  // Handle forward branch dispatch.
  case bootstrap.server_executable(flag_or_empty(arguments, "--server")) {
    Error(reason) -> {
      io.println_error("loom " <> verb <> ": " <> reason)
      ffi_terminal.halt(1)
      Nil
    }
    Ok(server) ->
      case ffi_terminal.run_forwarding(server, [verb, ..arguments]) {
        Ok(status) -> {
          ffi_terminal.halt(status)
          Nil
        }
        Error(reason) -> {
          io.println_error(
            "loom " <> verb <> ": could not run " <> server <> ": " <> reason,
          )
          ffi_terminal.halt(1)
          Nil
        }
      }
  }
}

fn flag_or_empty(arguments: List(String), flag: String) -> String {
  case session_control.flag_value(arguments, flag) {
    Ok(value) -> value
    Error(Nil) -> ""
  }
}

/// A fresh presentation state for one terminal process.
///
/// The inbox and the discovered workspace are the only two facts a model
/// cannot derive, so they are what a caller supplies. Published `@internal`
/// because the virtual-backend harness needs the same starting point the
/// interactive launch uses; a snapshot then overrides the fields it is
/// about with an ordinary record update.
///
/// ## Examples
///
/// ```gleam
/// let model = tui.new_model(connection.new_inbox(), workspace.discover())
/// ```
@internal
pub fn new_model(
  inbox: Subject(connection_event.Message),
  project: workspace.Context,
) -> Model {
  let model =
    new_model_with_clock(inbox, project, host_bootstrap.monotonic_time_ms)

  // The reader's zone is read once, when the terminal starts, so a message's
  // heading can show the local time it arrived. A model built for a test
  // keeps no offset and draws no times, which keeps its frames the same in
  // every zone.
  let offset =
    calendar.local_offset()
    |> duration.to_seconds_and_nanoseconds
    |> fn(pair) { pair.0 / 60 }
  Model(..model, shared: shared_set.clock_offset(model.shared, Some(offset)))
}

/// Creates a presentation state whose timing is controlled by its caller.
///
/// The clock seeds the first frame and measures every later presentation
/// interval in the same era. A test may advance it between events without
/// sleeping. Network and bootstrap deadlines retain their real clocks.
///
/// The model starts stamped with one reading of each clock, so a reducer
/// driven before the first event, or a test that calls `step` directly,
/// runs at the time the model was created.
///
/// ## Examples
///
/// ```gleam
/// let model = tui.new_model_with_clock(inbox, project, fn() { -10_000 })
/// assert model.last_frame_ms == -10_000
/// ```
@internal
pub fn new_model_with_clock(
  inbox: Subject(connection_event.Message),
  project: workspace.Context,
  monotonic_time_ms: fn() -> Int,
) -> Model {
  let strands = interaction.demo_strands()
  let stamp =
    runtime.read_stamp(monotonic_time_ms, host_bootstrap.monotonic_time_ms)
  Model(
    shared: Shared(
      clock_offset: None,
      quit: False,
      parked_scrollback: dict.new(),
      attachments: [],
      returned_drafts: [],
      pending_submission: None,
      drafts_sent: 0,
      interrupt: None,
      submitting: None,
      queued: [],
      awaiting_outcome: None,
      transcript: [
        Line(System, "etui input and gateway paths ready"),
        Line(
          Reasoning,
          "Mapped the frozen ClientGateway events onto one immutable view model.",
        ),
        Line(ToolResult, "read · packages/client/CLAUDE.md"),
        Line(
          Assistant,
          "## Native client\n\nThe pure-Gleam path is live. Use `/model` to switch models or `/help` for the command map.",
        ),
      ],
      records: [],
      cache: cache_watch.new(),
      cache_notices: [],
      scrollback: history_view.empty(),
      notice: "interactive design preview",
      answer: "",
      worktree: worktree_view.new(),
      context: context_view.new(),
      peek: remote_transcript.Closed,
      btw: btw.new(),
      completion: completion_summary.new(),
      completion_owner: "",
      jobs: None,
      jobs_observed_ms: None,
      jobs_refresh: worktree_view.Settled,
      jobs_awaiting: None,
      jobs_request: None,
      jobs_notice: "Live jobs unavailable; /summary requests a current observation",
      remembered: None,
      remembered_listed: None,
      remembered_refresh: worktree_view.Settled,
      remembered_ask: session_model.Unasked,
      proposals: None,
      proposals_refresh: worktree_view.Settled,
      proposals_notice: "",
      memory: None,
      memory_refresh: worktree_view.Settled,
      memory_notice: "",
      memory_read_ms: None,
      memory_watch: session_model.NotWatchingMemory,
      evolution: None,
      evolution_refresh: worktree_view.Settled,
      evolution_notice: "",
      evolution_open: None,
      evolution_pending: evolution_pending.new(),
      evolution_read_ms: None,
      evolution_watch: session_model.NotWatchingEvolution,
      evolution_via: evolution.ClaimsTerminal,
      nudges: None,
      nudges_refresh: worktree_view.Settled,
      nudges_awaiting: None,
      nudges_request: None,
      summaries: block_summary.new(),
      goal: None,
      goal_refresh: worktree_view.Settled,
      goal_awaiting: None,
      goal_request: None,
      goal_report: HoldGoalReport,
      goal_observations: [],
      note_board: None,
      notes_requested: None,
      queue_request: queue_request.new(),
      queue_notices: [],
      surface_facts: [],
      models: interaction.demo_models(),
      skills: [],
      current_model: "baseten-kimi-k3",
      strands:,
      reviewer_rows: [],
      agent_rows: [],
      roster: agent_roster.new(),
      agent_messages: [],
      advisor_history: advisor_history.Board(items: [], unloaded: None),
      todo_boards: dict.new(),
      todo_seed: None,
      todo_asked: set.new(),
      active_strand: "main",
      session: "demo",
      session_label: None,
      inbox: buffered.new(inbox),
      peer: Preview,
      ended: None,
      channel: None,
      captured: None,
      last_capture: session_channel.Requested,
      notices: 0,
      approvals: [],
      unconfirmed: None,
      replay_state: attempt_replay.new(),
      replay_inbox: buffered.new(process.new_subject()),
      replay_error: None,
      next_id: 1,
      usage: accounting.zero_usage(),
      remote_usage: [],
      generation_rates: generation_rate.new(),
      details_expanded: False,
      activity_started_ms: None,
      generation_elapsed_s: 0,
      activity_elapsed_s: 0,
      streams: [],
      tool_tails: [],
      render_revision: 0,
      compact_call_cache: dict.new(),
      compact_entry_cache: dict.new(),
      pending_records: [],
      record_cache_valid: False,
      frame_revision: 0,
      stamp:,
      build_notice: [],
      activity_revision: 0,
      newest_ask_seq: 0,
      connection_backlog: session_model.MailboxDrained,
      recorder: None,
      record_cache_epoch: 0,
      outbox: [],
    ),
    view: tui_model.View(
      width: 80,
      height: 24,
      palette: appearance.Dark,
      image_support: image_support.TextOnly(image_support.NotProbed),
      images: image_shown.new(),
      layout_target: None,
      input: text_area.state_new(),
      strand_workspaces: dict.new(),
      restored_workspace: None,
      history: [],
      history_index: 0,
      history_draft: "",
      command_selected: 0,
      submission_mode: PromptNext,
      cache_outlook: "",
      queue_editor: queue_editor.new(),
      summary_surface: queue_editor.Closed,
      summary_scroll: 0,
      summary_tab: summary_panel.Completion,
      summary_job_selected: 0,
      help_open: False,
      notes_open: False,
      diff_view: DiffHidden,
      diff_scroll_offset: 0,
      diff_row_count: 0,
      diff_worktree_source: #(None, 0),
      note_selected: None,
      note_mode: note_panel.Readable,
      note_scroll: 0,
      overlay: NoOverlay,
      strip_focus: agent_strip.Composing,
      local_options: None,
      launch_note: None,
      workspace: project,
      candidate: attachment.idle(),
      daemon_host: None,
      client_build: build_identity.current(),
      control_request: None,
      activity_poll: tui_model.ActivityDue,
      picker_entry: session_selector.Listing,
      asks: ask_board.empty(),
      reconnect: ReconnectIdle,
      creation_key: None,
      configuring: None,
      pending_agency: agency_limits.empty,
      pending_project: None,
      opening_image: None,
      prompted_approvals: [],
      inspecting_approval: None,
      next_attempt: 1,
      rail: None,
      rail_tab: None,
      sheet: tui_model.SheetClosed,
      rail_focus: tui_model.FocusComposer,
      rail_scroll: 0,
      repaint_phase: False,
      activity_frame: 0,
      reading_lines: None,
      scroll_offset: 0,
      rendered_revision: -1,
      rendered_row_count: 0,
      revealed_rows: 0,
      rendered_anchors: [],
      rendered_gutters: [],
      record_gutters: [],
      record_cache_width: 0,
      record_cache_height: 0,
      record_cache_strand: "",
      record_cache_details: False,
      frame_debt: pacing.FrameSettled,
      monotonic_time_ms:,
      transport_time_ms: host_bootstrap.monotonic_time_ms,
      terminal: runtime.terminal_identity(),
      wall_ms: host_bootstrap.system_time_ms(),
      last_frame_ms: stamp.now_ms,
      quiet_for_ms: pacing.quiet_after_ms,
      herdr_reporter: None,
      herdr_published: None,
      outbox: [],
      next_job: job.first(),
      running: job_runner.new(),
      selection: None,
      selection_gutters: [],
      clipboard: NoClipboard,
      caches: tui_model.empty_caches(),
    ),
  )
}

/// Establishes and coordinates interactive operations for the TUI runtime.
fn interactive(launch: Launch, record: String) -> Nil {
  let inbox = connection.new_inbox()
  let base = new_model(inbox, workspace.discover())

  // The recording is opened on the model the launch produced, not on the
  // one it started from: a connected model replaces the transcript and
  // the notice wholesale, so a recorder opened before the connect
  // reported a failed `--record` onto a transcript that was then thrown
  // away, and the operator ran a whole session believing it was being
  // recorded.
  let launched = case launch {
    // Unreachable: `main` answers these before it builds a model.
    Version
    | Forward(..)
    | Update(..)
    | Replay(..)
    | Sessions(..)
    | Deployment(..)
    | Directory(..)
    | Project(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Vm(..)
    | View(..) -> base

    // The demo has no session, so the one image it shows is seeded into its
    // entries (`demo_image`), where a box finds the data to draw.
    Demo -> demo_image.seed(base)
    Local(options, landing) -> local_launch(base, options, landing)
    ProjectWatch(options) -> local_launch(base, options, ToProjectBoard)
    Invalid(reason) ->
      tui_model.append_error(
        Model(..base, shared: shared_set.notice(base.shared, "invalid launch")),
        reason,
      )
    Remote(address, session, token) ->
      connect_remote(base, inbox, address, session, token)
  }

  // Only here does a copy reach a terminal: every other way of running the
  // loop shares stdout with something that is not one.
  let initial =
    open_recording(
      Model(
        ..launched,
        view: tui_model.View(
          ..launched.view,
          clipboard: TerminalClipboard,
          palette: appearance.detect(
            host_bootstrap.getenv("COLORTERM") |> result.unwrap(""),
            host_bootstrap.getenv("TERM") |> result.unwrap(""),
            host_bootstrap.getenv("COLORFGBG") |> result.unwrap(""),
            host_bootstrap.getenv("NO_COLOR") |> option.from_result,
          ),
        ),
      ),
      record,
    )
    |> start_herdr_reporter_for(launch)

  // Only a launch that is a real session remembers its layout. The rest
  // print and exit, replay, or show the demo, and read and write no file.
  let initial = case launch {
    Local(options, _) | ProjectWatch(options) ->
      layout_save.remember_launch(initial, options.state_directory)
    Remote(..) -> layout_save.remember_launch(initial, "")
    Version
    | Forward(..)
    | Update(..)
    | Replay(..)
    | Sessions(..)
    | Deployment(..)
    | Directory(..)
    | Project(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Vm(..)
    | View(..)
    | Demo
    | Invalid(..) -> initial
  }

  // The probe has to run in this process, because it leaves the terminal in
  // raw mode for the backend that follows, and before that backend enters
  // the alternate screen, because its replies are read raw and must not be
  // drawn. It is the last thing before the loop so that nothing printed
  // earlier can be mistaken for a reply, and the plain-palette rule is
  // applied first, inside `probe_terminal`.
  let initial =
    Model(
      ..initial,
      view: tui_model.View(
        ..initial.view,
        image_support: image_support.probe_terminal(
          initial.view.palette,
          host_bootstrap.getenv,
        ),
      ),
    )
  let _ =
    app.run_buffered_cursor_adaptive(
      default.new_with_options(backend.Options(mouse: True, paste: True)),
      initial,
      render.view,
      update,
      fn(model) { model.shared.quit },
      tick.terminal_poll_timeout,
    )
  Nil
}

// The demo launch never reports to a Herdr pane. Its model carries the
// placeholder session "demo" with live demo strands, so a reporter would
// publish a state for a session that does not exist and, worse, a resume
// command Herdr 0.9.2+ would actuate after a server restart, replaying
// `loom --session demo` into a pane that opens nothing. Every other
// launch names a real session or none at all.
fn start_herdr_reporter_for(model: Model, launch: Launch) -> Model {
  case launch {
    Demo -> model
    _ -> tick.start_herdr_reporter(model)
  }
}

/// This client's side of etui's loop, for a run under the virtual backend.
///
/// The four functions are exactly the ones `interactive` hands etui, so a
/// scripted run exercises the shipped loop rather than a second one written
/// for tests.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(run) = virtual_backend.run_script(tui.loop(), model, script)
/// ```
@internal
pub fn loop() -> virtual_backend.Loop(Model) {
  virtual_backend.Loop(
    update: update,
    view: render.view,
    should_quit: fn(model: Model) { model.shared.quit },
    poll_timeout: tick.terminal_poll_timeout,
  )
}

/// Drives one script through the real loop and returns the frames it drew.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(run) = tui.run_script(model, script)
/// ```
@internal
pub fn run_script(
  model: Model,
  script: virtual_backend.Script,
) -> Result(virtual_backend.Run(Model), String) {
  virtual_backend.run_script(loop(), model, script)
}

/// Establishes and coordinates open recording operations for the TUI runtime.
fn open_recording(model: Model, record: String) -> Model {
  case record {
    "" -> model
    path ->
      case recording.start(path) {
        Ok(recorder) ->
          Model(
            shared: model.shared
              |> shared_set.recorder(Some(recorder))
              |> shared_set.notice("recording"),
            view: view_set.candidate(
              model.view,
              attachment.with_trace(
                model.view.candidate,
                recording.trace(
                  Some(recorder),
                  attempt.Id(model.view.next_attempt - 1),
                ),
              ),
            ),
          )
        Error(reason) -> tui_model.append_error(model, reason)
      }
  }
}

/// Opens the same post-launch recorder used by the interactive terminal.
///
/// Initial candidate mail is still terminal-owned and cannot be consumed
/// before this binding. The native driver uses this seam to prove fast startup.
///
/// ## Examples
///
/// ```gleam
/// // tui.with_recording(launched, path)
/// ```
@internal
pub fn with_recording(model: Model, path: String) -> Model {
  open_recording(model, path)
}

fn parse_launch(arguments: List(String)) -> Launch {
  parse_words(hoist_daemon_options(arguments))
}

// The daemon options a subcommand shares with a local launch, written before
// the subcommand: `loom --server X sessions list` means the same as `loom
// sessions list --server X`. The subcommand parsers read their options after
// the verb, so the leading pairs are moved behind it here, once, and no parser
// learns a second spelling. Only the subcommands whose usage lists the options
// take them this way; a launch, and the forwarded verbs that own their own
// flags, are left exactly as written. A flag with no value, or one that looks
// like the next flag, ends the leading run, so the subcommand parser then
// reports it the way it does for the trailing spelling.
// The subcommands whose usage lists the daemon options.
const hoisting_verbs = [
  "sessions", "deployment", "directory", "project", "ui", "run", "acp",
]

/// Establishes and coordinates hoist daemon options operations for the TUI runtime.
fn hoist_daemon_options(arguments: List(String)) -> List(String) {
  let #(leading, rest) = leading_daemon_options(arguments, [])

  // Handle hoist daemon options branch dispatch.
  case leading, rest {
    [], _ -> arguments
    _, [verb, ..after] ->
      case list.contains(hoisting_verbs, verb) {
        True -> list.flatten([[verb], after, leading])
        False -> arguments
      }
    _, [] -> arguments
  }
}

/// Establishes and coordinates leading daemon options operations for the TUI runtime.
fn leading_daemon_options(
  arguments: List(String),
  taken: List(String),
) -> #(List(String), List(String)) {
  case arguments {
    [flag, value, ..rest]
      if flag == "--server" || flag == "--state-dir" || flag == "--config"
    ->
      case string.starts_with(value, "-") {
        True -> #(list.reverse(taken), arguments)
        False -> leading_daemon_options(rest, [value, flag, ..taken])
      }
    _ -> #(list.reverse(taken), arguments)
  }
}

/// Establishes and coordinates parse words operations for the TUI runtime.
fn parse_words(arguments: List(String)) -> Launch {
  case arguments {
    [] -> Local(default_bootstrap_options(), ToNewSession)
    ["--demo"] -> Demo
    ["version"] | ["--version"] -> Version
    ["version", ..] | ["--version", ..] -> Invalid(version_usage())
    ["ext", ..rest] -> Forward(verb: "ext", arguments: rest)
    ["evolution", ..rest] -> Forward(verb: "evolution", arguments: rest)
    ["distribution", ..rest] | ["dist", ..rest] -> forward_distribution(rest)
    ["executor", ..rest] -> Forward(verb: "executor", arguments: rest)
    ["vm", ..rest] -> Forward(verb: "vm", arguments: rest)
    ["update", ..rest] -> Update(arguments: rest)
    ["help", "ext"] -> Forward(verb: "ext", arguments: ["--help"])
    ["help", "evolution"] -> Forward(verb: "evolution", arguments: ["--help"])
    ["help", "distribution"] | ["help", "dist"] ->
      Forward(verb: "distribution", arguments: ["--help"])
    ["help", "executor"] -> Forward(verb: "executor", arguments: ["--help"])
    ["help", "vm"] -> Forward(verb: "vm", arguments: ["--help"])
    ["replay", ..rest] -> parse_replay(rest)
    ["ui", ..rest] -> view_launch(rest)
    ["sessions", ..rest] -> parse_sessions(rest)
    ["deployment", ..rest] -> parse_deployment(rest)
    ["directory", ..rest] -> parse_directory(rest)
    ["project", ..rest] -> parse_project(rest)
    ["run", ..rest] ->
      case run.parse(rest) {
        Ok(request) -> Run(request:)
        Error(reason) -> RunRefused(reason <> "\n" <> run_usage())
      }
    ["acp", ..rest] ->
      case acp_server.parse(rest, build_identity.current().version) {
        Ok(config) -> Acp(config:)
        Error(reason) -> AcpRefused(reason <> "\n" <> acp_server.usage())
      }
    ["claim", ..rest] -> ClaimAccess(arguments: rest)
    ["enroll", ..rest] -> Enroll(arguments: rest)
    ["access", ..rest] -> Access(arguments: rest)

    // `--ui` is the web view command's older spelling, kept so existing
    // scripts keep working. It is looked for anywhere rather than only first,
    // because the daemon options it shares with a local launch are as likely
    // to be written before it as after; a first-position match is what made
    // `loom --state-dir X --ui --session Z` a refused local launch.
    _ ->
      case take_switch(arguments, "--ui") {
        #(True, rest) -> view_launch(rest)
        #(False, _) -> parse_terminal_launch(arguments)
      }
  }
}

// The web view command, from the words that follow `ui` or that remain once
// `--ui` is taken out. Both spellings reach this one parser, so they accept
// the same options in the same orders.
fn view_launch(arguments: List(String)) -> Launch {
  case view_request(arguments) {
    Ok(request) -> View(request:)
    Error(reason) -> Invalid(reason)
  }
}

/// Classifies a whole argument vector as the launcher does, answering the
/// web view request when it names one and the refusal otherwise. It is the
/// test seam for the routing in front of `view_request`: which spellings
/// reach it, and that options before `--ui` are still read.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(request) = tui.launch_view(["ui", "--session", "s"])
/// assert request.session == "s"
/// let assert Error(_) = tui.launch_view(["--demo"])
/// ```
@internal
pub fn launch_view(arguments: List(String)) -> Result(ViewRequest, String) {
  case parse_launch(arguments) {
    View(request:) -> Ok(request)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a web view launch")
  }
}

/// Classifies a terminal launch's words the way the launcher does, answering the
/// local options it parsed (`--workspace`, `--server`, `--state-dir`, `--config`
/// and `--model-profile`) or the refusal. It is the test seam for those flags.
/// The launcher's own `--profile` (BEAM profiling) is a different flag, consumed
/// before the application starts, so the model profile has its own spelling.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(options) = tui.launch_options(["--model-profile", "deepseek"])
/// assert options.profile == "deepseek"
/// ```
@internal
pub fn launch_options(
  arguments: List(String),
) -> Result(bootstrap.Options, String) {
  case parse_launch(arguments) {
    Local(options, _) -> Ok(options)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a terminal launch")
  }
}

/// Classifies a terminal launch's words as the launcher does, answering where
/// a local launch lands. It is the test seam for `--resume`.
///
/// ## Examples
///
/// ```gleam
/// assert tui.launch_landing([]) == Ok(tui.ToNewSession)
/// assert tui.launch_landing(["--resume"]) == Ok(tui.ToPicker)
/// ```
@internal
pub fn launch_landing(arguments: List(String)) -> Result(Landing, String) {
  case parse_launch(arguments) {
    Local(_, landing) -> Ok(landing)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a terminal launch")
  }
}

/// Classifies the words after `loom sessions` the way the launcher does,
/// answering the parsed command when they name one and the refusal
/// otherwise. It is the test seam for `--all`, `--yes`, and the shared
/// local options, none of which the runner re-parses once this has settled
/// them onto the command.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(tui.ListRegistrations(tui.Every, tui.AllOrchestrators)) =
///   tui.launch_sessions(["list", "--all"])
/// let assert Ok(tui.ListRegistrations(tui.ResidentOnly, tui.ThisDaemonOnly)) =
///   tui.launch_sessions(["list", "--local"])
/// ```
@internal
pub fn launch_sessions(
  arguments: List(String),
) -> Result(SessionsCommand, String) {
  case parse_launch(["sessions", ..arguments]) {
    Sessions(command:, ..) -> Ok(command)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a sessions launch")
  }
}

/// Classifies a whole argument vector that names a `sessions` command,
/// answering the command and the daemon options together. It is the test seam
/// for the equality of the two spellings of the daemon options.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(#(tui.ListRegistrations(..), options)) =
///   tui.launch_sessions_command(["--server", "/bin/loomd", "sessions", "list"])
/// assert options.server == "/bin/loomd"
/// ```
@internal
pub fn launch_sessions_command(
  arguments: List(String),
) -> Result(#(SessionsCommand, bootstrap.Options), String) {
  case parse_launch(arguments) {
    Sessions(options:, command:) -> Ok(#(command, options))
    Invalid(reason) -> Error(reason)
    _other -> Error("not a sessions launch")
  }
}

/// Classifies a whole argument vector, answering the daemon options of a
/// `loom project board --watch` launch and a refusal for every other launch. It
/// is the test seam for `--watch`, which keeps the board open instead of
/// printing it once.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(options) =
///   tui.launch_project_watch(["project", "board", "--watch", "--state-dir", "/s"])
/// assert options.state_directory == "/s"
/// ```
@internal
pub fn launch_project_watch(
  arguments: List(String),
) -> Result(bootstrap.Options, String) {
  case parse_launch(arguments) {
    ProjectWatch(options:) -> Ok(options)
    Invalid(reason) -> Error(reason)
    Version
    | Demo
    | Local(..)
    | Vm(..)
    | View(..)
    | Remote(..)
    | Forward(..)
    | Update(..)
    | Replay(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Deployment(..)
    | Directory(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | Project(..)
    | Sessions(..) -> Error("not a project board watch")
  }
}

/// Classifies a whole argument vector that names a `sessions`, `deployment` or
/// `directory` command, answering the daemon options it settled on or the
/// refusal. It is the test seam for the options written before the verb.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(options) =
///   tui.launch_daemon_options(["--server", "/bin/loomd", "sessions", "list"])
/// assert options.server == "/bin/loomd"
/// ```
@internal
pub fn launch_daemon_options(
  arguments: List(String),
) -> Result(bootstrap.Options, String) {
  case parse_launch(arguments) {
    Sessions(options:, ..)
    | Deployment(options:, ..)
    | Directory(options:, ..)
    | Project(options:, ..) -> Ok(options)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a daemon command launch")
  }
}

/// Reads a terminal launch, which is `--vm` when that switch is anywhere in
/// the words and one of the other local or remote shapes otherwise.
fn parse_terminal_launch(arguments: List(String)) -> Launch {
  case take_switch(arguments, "--vm") {
    #(True, rest) -> parse_vm_launch(rest)
    #(False, _) -> parse_plain_terminal_launch(arguments)
  }
}

/// What `--vm` cannot be combined with, each with the one line that says why.
/// Each of these chooses where the session lives, and `--vm` chooses it itself:
/// the guest of this workspace.
fn vm_refusals() -> List(#(String, String)) {
  [
    #(
      "--executor",
      "--vm places the session in this workspace's own guest, so it takes no --executor; drop one of them",
    ),
    #(
      "--pool",
      "--vm places the session in this workspace's own guest, not in a pool; drop one of them",
    ),
    #(
      "--session",
      "--vm creates a new session in the guest; --session opens an existing one, which stays where it was created",
    ),
    #(
      "--resume",
      "--vm creates a new session in the guest; --resume opens an existing one, which stays where it was created",
    ),
    #(
      "--worktree",
      "--vm runs the session in a guest of its own; --worktree makes a worktree on this machine, so drop one of them",
    ),
    #("--base", "--base refines --worktree, which --vm does not take; drop it"),
    #(
      "--addr",
      "--vm starts a guest on this machine; --addr attaches to a daemon elsewhere",
    ),
    #(
      "--state-dir",
      "--vm keeps the guest's deployment in ~/.loom/loom.toml and looks for its daemon under ~/.loom, so --state-dir would send the session to another daemon; drop it",
    ),
  ]
}

/// The words of a `--vm` launch, with the switch already taken out.
/// `--workspace` stays the directory it is for a plain launch: it is the
/// workspace the guest serves, not a registered name.
fn parse_vm_launch(arguments: List(String)) -> Launch {
  let refused =
    list.find(vm_refusals(), fn(refusal) { list.contains(arguments, refusal.0) })

  // A refusal wins over any parse error, because it names the flag that
  // cannot be there at all.
  case refused {
    Ok(#(_, reason)) -> Invalid(reason <> "\n" <> launch_usage())
    Error(Nil) -> parse_vm_words(arguments)
  }
}

/// The words of a `--vm` launch that no refusal named: `--github` and `--allow`
/// are the guest's and go to `ensure`, and the rest are the local options.
fn parse_vm_words(arguments: List(String)) -> Launch {
  let parsed = {
    use #(flags, rest) <- result.try(vm_ensure.guest_flags(arguments))
    use options <- result.map(parse_local_options(
      rest,
      default_bootstrap_options(),
    ))
    Vm(options, flags)
  }

  // A word that cannot be read is an invalid launch with the usage beside it.
  case parsed {
    Ok(launch) -> launch
    Error(reason) -> Invalid(reason <> "\n" <> launch_usage())
  }
}

/// Classifies a `--vm` launch's words the way the launcher does, answering the
/// local options it parsed (the workspace directory the guest serves, with the
/// default placement) or the refusal. It is the test seam for `--vm`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(options) = tui.launch_vm(["--vm", "--workspace", "/src/proj"])
/// assert options.workspace == "/src/proj"
/// let assert Error(_) = tui.launch_vm(["--vm", "--executor", "box"])
/// ```
@internal
pub fn launch_vm(arguments: List(String)) -> Result(bootstrap.Options, String) {
  case parse_launch(arguments) {
    Vm(options:, ..) -> Ok(options)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a --vm launch")
  }
}

/// Classifies a `--vm` launch's words as `launch_vm` does, answering the
/// `--github` and `--allow` words that go to `ensure`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(["--github", "off"]) = tui.launch_vm_flags(["--vm", "--github", "off"])
/// ```
@internal
pub fn launch_vm_flags(
  arguments: List(String),
) -> Result(List(String), String) {
  case parse_launch(arguments) {
    Vm(flags:, ..) -> Ok(flags)
    Invalid(reason) -> Error(reason)
    _other -> Error("not a --vm launch")
  }
}

/// Establishes and coordinates parse terminal launch operations for the TUI runtime.
fn parse_plain_terminal_launch(arguments: List(String)) -> Launch {
  case take_resume(arguments) {
    Error(reason) -> Invalid(reason <> "\n" <> launch_usage())
    Ok(#(None, rest)) -> parse_addressed_launch(rest)
    Ok(#(Some(resumed), rest)) -> parse_resume_launch(rest, resumed)
  }
}

/// What `--resume` asked for.
type Resumption {
  /// `--resume` alone: choose from the picker.
  ResumeByPicker

  /// `--resume <id>`: open that session.
  ResumeById(id: String)
}

/// Takes `--resume` and the id that may follow it out of the words. The id is
/// optional, so a following word that looks like a flag is left for its own
/// parser.
fn take_resume(
  arguments: List(String),
) -> Result(#(Option(Resumption), List(String)), String) {
  // With no `--resume` the words are returned as written.
  case list.split_while(arguments, fn(word) { word != "--resume" }) {
    #(_, []) -> Ok(#(None, arguments))
    #(before, [_, ..after]) -> {
      // The next word is the id unless it starts another flag.
      let #(resumed, rest) = case after {
        [word, ..rest] ->
          case string.starts_with(word, "-") {
            True -> #(ResumeByPicker, after)
            False -> #(ResumeById(word), rest)
          }
        [] -> #(ResumeByPicker, [])
      }

      // The words on both sides of the flag go on to their own parser.
      let rest = list.append(before, rest)

      // A second `--resume` would name a second session.
      case list.contains(rest, "--resume") {
        True -> Error("--resume was given more than once")
        False -> Ok(#(Some(resumed), rest))
      }
    }
  }
}

/// A `--resume` launch is a local launch that opens something that exists, so
/// every flag that chooses where a new session goes is refused beside it.
fn parse_resume_launch(arguments: List(String), resumed: Resumption) -> Launch {
  let refused =
    list.find(
      ["--addr", "--session", "--executor", "--pool", "--worktree", "--base"],
      list.contains(arguments, _),
    )

  // A conflicting flag is named; otherwise the rest are the local options.
  case refused {
    Ok(flag) ->
      Invalid(
        "--resume opens an existing session and cannot be combined with "
        <> flag
        <> "\n"
        <> launch_usage(),
      )
    Error(Nil) ->
      case parse_local_options(arguments, default_bootstrap_options()) {
        Ok(options) ->
          Local(options, case resumed {
            ResumeByPicker -> ToPicker
            ResumeById(id) -> ToSession(id)
          })
        Error(reason) -> Invalid(reason <> "\n" <> launch_usage())
      }
  }
}

/// The launches `--resume` does not claim: a remote one, which `--addr` and
/// `--session` name together, and otherwise a local one.
fn parse_addressed_launch(arguments: List(String)) -> Launch {
  case
    session_control.flag_value(arguments, "--addr"),
    session_control.flag_value(arguments, "--session")
  {
    Ok(address), Ok(session) ->
      case launch_token(arguments) {
        Ok(token) -> Remote(address:, session:, token:)
        Error(reason) -> Invalid(reason)
      }
    Ok(_), Error(_) -> Invalid(launch_usage())
    Error(_), selection ->
      case parse_local_launch(arguments, result.unwrap(selection, "")) {
        Ok(local) -> local
        Error(reason) -> Invalid(reason <> "\n" <> launch_usage())
      }
  }
}

/// Establishes and coordinates parse local launch operations for the TUI runtime.
fn parse_local_launch(
  arguments: List(String),
  selected: String,
) -> Result(Launch, String) {
  use #(executor, rest) <- result.try(take_value(arguments, "--executor"))
  use #(pool, rest) <- result.try(take_value(rest, "--pool"))

  // Handle parse local launch branch dispatch.
  use #(registered, rest) <- result.try(case option.or(executor, pool) {
    Some(_) -> take_value(rest, "--workspace")
    None -> Ok(#(None, rest))
  })

  // Handle parse local launch branch dispatch.
  use Nil <- result.try(case option.or(executor, pool), selected {
    Some(_), "" | None, _ -> Ok(Nil)
    Some(_), _ ->
      Error(
        "--executor and --pool name where a new session is created; --session opens an existing one",
      )
  })

  use chosen <- result.try(placement.new(executor, pool, registered))

  // `--worktree` and its `--base` are one choice, taken out before the options
  // that each carry a value of their own, and only a new session has a tree
  // to make.
  use #(worktree, rest) <- result.try(placement.take_worktree(rest))
  use Nil <- result.try(worktree_with_new_session(worktree, selected))
  use chosen <- result.try(placement.in_worktree(chosen, worktree))
  use options <- result.map(parse_local_options(
    rest,
    default_bootstrap_options(),
  ))
  Local(bootstrap.Options(..options, placement: chosen), case selected {
    "" -> ToNewSession
    id -> ToSession(id)
  })
}

/// Refuses a worktree for a launch that opens an existing session, which keeps
/// the directory it was created in.
fn worktree_with_new_session(
  worktree: Option(String),
  selected: String,
) -> Result(Nil, String) {
  // A choice with no `--session` is for the session this launch creates.
  case worktree, selected {
    Some(_), "" | None, _ -> Ok(Nil)
    Some(_), _ ->
      Error(
        "--worktree makes a worktree for a new session; --session opens an existing one",
      )
  }
}

/// Establishes and coordinates take value operations for the TUI runtime.
fn take_value(
  arguments: List(String),
  flag: String,
) -> Result(#(Option(String), List(String)), String) {
  case list.count(arguments, fn(word) { word == flag }) {
    0 -> Ok(#(None, arguments))
    1 ->
      case session_control.flag_value(arguments, flag) {
        Ok(value) ->
          case string.starts_with(value, "-") {
            True -> Error(flag <> " needs a value, got " <> value)
            False -> Ok(#(Some(value), without_flag(arguments, flag)))
          }
        Error(Nil) -> Error("missing value for " <> flag)
      }
    _ -> Error(flag <> " was given more than once")
  }
}

/// Establishes and coordinates parse sessions operations for the TUI runtime.
fn parse_sessions(arguments: List(String)) -> Launch {
  // Handle parse sessions branch dispatch.
  let #(consent, rest) = case take_switch(arguments, "--yes") {
    #(True, remaining) -> #(GivenOnCommandLine, remaining)
    #(False, remaining) -> #(AskAtTerminal, remaining)
  }

  // Handle parse sessions branch dispatch.
  case rest {
    ["list", ..flags] -> {
      let #(all, remaining) = take_switch(flags, "--all")

      // Handle parse sessions branch dispatch.
      let showing = case all {
        True -> Every
        False -> ResidentOnly
      }

      let #(local, remaining) = take_switch(remaining, "--local")

      // Handle parse sessions branch dispatch.
      let reach = case local {
        True -> ThisDaemonOnly
        False -> AllOrchestrators
      }

      sessions_launch(remaining, ListRegistrations(showing, reach))
    }
    ["elsewhere", ..flags] -> parse_elsewhere(flags)
    ["rm", id, ..flags] ->
      sessions_launch(flags, RemoveRegistration(id, consent))
    ["rm"] -> Invalid("sessions rm needs a session id\n" <> sessions_usage())
    ["move", id, ..flags] -> parse_move(id, flags)
    ["move"] ->
      Invalid("sessions move needs a session id\n" <> sessions_usage())
    _unknown -> Invalid(sessions_usage())
  }
}

/// Establishes and coordinates parse elsewhere operations for the TUI runtime.
fn parse_elsewhere(arguments: List(String)) -> Launch {
  let #(as_json, rest) = take_switch(arguments, "--json")

  // Handle parse elsewhere branch dispatch.
  let output = case as_json {
    True -> AsJson
    False -> AsText
  }

  let parsed = {
    use #(key, rest) <- result.try(take_value(rest, "--orchestrator"))
    use #(after, rest) <- result.try(take_value(rest, "--after"))
    use Nil <- result.map(elsewhere_names(key, after))
    #(key, after, rest)
  }

  // Handle parse elsewhere branch dispatch.
  case parsed {
    Error(reason) -> Invalid(reason <> "\n" <> sessions_usage())
    Ok(#(key, after, flags)) ->
      sessions_launch(flags, ListElsewhere(key, after, output))
  }
}

/// Establishes and coordinates elsewhere names operations for the TUI runtime.
fn elsewhere_names(
  key: Option(String),
  after: Option(String),
) -> Result(Nil, String) {
  case key, after {
    None, Some(_) -> Error("--after needs --orchestrator")
    None, None -> Ok(Nil)
    Some(name), _ ->
      case placement.is_orchestrator_name(name) {
        True -> Ok(Nil)
        False ->
          Error(
            "--orchestrator must be the name of an orchestrator in the daemon's configuration, got "
            <> name,
          )
      }
  }
}

/// Establishes and coordinates parse move operations for the TUI runtime.
fn parse_move(id: String, flags: List(String)) -> Launch {
  let #(abandoning, flags) = take_switch(flags, "--abandon")

  // Handle parse move branch dispatch.
  case abandoning, take_value(flags, "--to") {
    _, Error(reason) -> Invalid(reason <> "\n" <> sessions_usage())
    True, Ok(#(Some(_), _)) ->
      Invalid(
        "--abandon and --to cannot be used together\n" <> sessions_usage(),
      )
    True, Ok(#(None, rest)) -> sessions_launch(rest, AbandonRegistration(id))

    // With no destination the command moves nothing: it says which
    // orchestrators could take the session.
    False, Ok(#(None, rest)) -> sessions_launch(rest, ListDestinations(id))
    False, Ok(#(Some(to), rest)) ->
      case placement.is_orchestrator_name(to) {
        True -> sessions_launch(rest, MoveRegistration(id, to))
        False ->
          Invalid(
            "--to must be the name of an orchestrator in the daemon's configuration, got "
            <> to
            <> "\n"
            <> sessions_usage(),
          )
      }
  }
}

fn sessions_launch(flags: List(String), command: SessionsCommand) -> Launch {
  case parse_local_options(flags, default_bootstrap_options()) {
    Ok(options) -> Sessions(options:, command:)
    Error(reason) -> Invalid(reason <> "\n" <> sessions_usage())
  }
}

/// Establishes and coordinates take switch operations for the TUI runtime.
fn take_switch(arguments: List(String), flag: String) -> #(Bool, List(String)) {
  case arguments {
    [] -> #(False, [])
    [name, ..rest] ->
      case name == flag {
        True -> #(True, rest)
        False -> {
          let #(found, remaining) = take_switch(rest, flag)
          #(found, [name, ..remaining])
        }
      }
  }
}

/// Establishes and coordinates sessions usage operations for the TUI runtime.
fn sessions_usage() -> String {
  "usage: loom sessions list [--all] [--local] [--state-dir <path>] [--server <path>]\n"
  <> "       loom sessions elsewhere [--orchestrator <key> [--after <session-id>]] [--json]\n"
  <> "       loom sessions rm <session-id> [--yes] [--state-dir <path>]\n"
  <> "       loom sessions move <session-id> [--to <orchestrator> | --abandon] [--state-dir <path>]\n"
  <> "  list shows the resident track by default; --all adds every saved\n"
  <> "  registration and reservation. When the daemon has other orchestrators it\n"
  <> "  ends with the sessions they list, one section for each, and says so when\n"
  <> "  one did not answer; --local leaves that section out, which a script that\n"
  <> "  parses the lines wants\n"
  <> "  elsewhere shows only those sessions: a page of each orchestrator, or with\n"
  <> "  --orchestrator the next page of one, after the last session you saw\n"
  <> "  resident: running in the daemon now\n"
  <> "  saved: has a database, not running; opens when selected\n"
  <> "  reserved: a creation that never finished, an id with no database\n"
  <> "  behind it; retry the create or remove it\n"
  <> "  rm asks for confirmation unless --yes is given, and refuses a\n"
  <> "  session the daemon still holds open; stop it first\n"
  <> "  move hands a session to the orchestrator the daemon's\n"
  <> "  [orchestrators.<name>] table calls <orchestrator>. A session on an\n"
  <> "  executor keeps its checkout there. A session that works in a directory on\n"
  <> "  this machine moves when that table also names checkout_executor and\n"
  <> "  checkout_workspace, and is checked out on that executor.\n"
  <> "  It returns once the daemon has accepted the move, which it then carries\n"
  <> "  out; the session cannot be opened here until the move ends, and\n"
  <> "  afterward it is opened on the other orchestrator. Without --to it moves\n"
  <> "  nothing and lists which orchestrators could take the session and why the\n"
  <> "  others cannot, and exits nonzero. --abandon gives up a move in flight, on\n"
  <> "  a directory member only; if the receiver has already taken the session\n"
  <> "  the move finishes instead"
}

/// Establishes and coordinates parse deployment operations for the TUI runtime.
fn parse_deployment(arguments: List(String)) -> Launch {
  let #(as_json, rest) = take_switch(arguments, "--json")

  // Select whether to format deployment output as JSON or human-readable text.
  let output = case as_json {
    True -> AsJson
    False -> AsText
  }

  // Extract the target orchestrator node name when specified.
  let named_one = list.contains(rest, "--node")
  let #(key, rest) = take_flag(rest, "--node")

  // Handle parse deployment branch dispatch.
  let node = case named_one, placement.is_orchestrator_name(key) {
    False, _ -> Ok(None)
    True, True -> Ok(Some(key))
    True, False -> Error("--node takes a key of [executors] or [orchestrators]")
  }

  // Match the remaining subcommand verb and dispatch deployment launch.
  case rest, node {
    _, Error(reason) -> Invalid(reason <> "\n" <> deployment_usage())
    ["status", ..flags], Ok(node) ->
      deployment_launch(flags, ShowDeployment(node:, output:))
    ["executors", ..flags], Ok(None) ->
      deployment_launch(flags, ShowExecutors(output))
    ["executors", ..], Ok(Some(_)) ->
      Invalid("--node applies to status only\n" <> deployment_usage())
    _, Ok(_) -> Invalid(deployment_usage())
  }
}

/// Establishes and coordinates deployment launch operations for the TUI runtime.
fn deployment_launch(
  flags: List(String),
  command: DeploymentCommand,
) -> Launch {
  case parse_local_options(flags, default_bootstrap_options()) {
    Ok(options) -> Deployment(options:, command:)
    Error(reason) -> Invalid(reason <> "\n" <> deployment_usage())
  }
}

/// Establishes and coordinates deployment usage operations for the TUI runtime.
fn deployment_usage() -> String {
  "usage: loom deployment status [--node <key>] [--json] [--state-dir <path>] [--server <path>]\n"
  <> "       loom deployment executors [--json] [--state-dir <path>] [--server <path>]\n"
  <> "  status shows which of the machines in the daemon's [executors.<name>]\n"
  <> "  and [orchestrators.<name>] tables it can reach, what each says of itself,\n"
  <> "  and the links between it and each. Every statement is from the daemon\n"
  <> "  you are connected to: a node is ok when that daemon connected to it just\n"
  <> "  now and received its report, degraded when the report names a reason, and\n"
  <> "  down when it did not, with a one-word reason\n"
  <> "  --node <key> reads one node, named by its [executors.<name>] or\n"
  <> "  [orchestrators.<name>] key, and adds its workspaces, the scopes that need\n"
  <> "  a release and its moves\n"
  <> "  executors shows the executors and pools a session may be created on,\n"
  <> "  with the state of each, so a choice can be made before the session is\n"
  <> "  created; it does not stop you from choosing one that is down\n"
  <> "  --json prints the daemon's reply as it was sent"
}

/// Establishes and coordinates parse directory operations for the TUI runtime.
fn parse_directory(arguments: List(String)) -> Launch {
  let #(as_json, rest) = take_switch(arguments, "--json")

  // Handle parse directory branch dispatch.
  let output = case as_json {
    True -> AsJson
    False -> AsText
  }

  // Handle parse directory branch dispatch.
  case rest {
    ["status", ..flags] ->
      case parse_local_options(flags, default_bootstrap_options()) {
        Ok(options) -> Directory(options:, output:)
        Error(reason) -> Invalid(reason <> "\n" <> directory_usage())
      }
    _unknown -> Invalid(directory_usage())
  }
}

/// Establishes and coordinates directory usage operations for the TUI runtime.
fn project_usage() -> String {
  "usage: loom project init [--check <cmd>] [--setup <cmd>] "
  <> "[--model-profile <name>] | restore "
  <> "| show | edit [--name <text>] [--description <text>] "
  <> "[--instructions <text> | --instructions-file <path>] "
  <> "[--routing-note <text>] | add-session|remove-session <session> "
  <> "| archive | conversation [--before <line>] | replies "
  <> "| send|discard <key> | settings "
  <> "| set <key> <value>... [--publish-to <url>] | unset <key> "
  <> "| post <text> | board [--watch] "
  <> "| publish|land|retry|recheck|close|stop <ticket> | answer <ticket> <text> "
  <> "| mode <rule> off|observe|auto|limited | verdict <rule> [--live] "
  <> "[--state-dir <path>] [--config <loom.toml>] [--server <path>]\n"
  <> "  init makes a project for the repository in the working directory, with\n"
  <> "  a router session that decides what each message becomes, and sets its\n"
  <> "  check and setup: from --check and --setup, or from what the repository\n"
  <> "  suggests, which it asks you to confirm. Where no one can be asked it\n"
  <> "  prints what it would use and the command that sets it.\n"
  <> "  --model-profile makes the project on a [profiles.<name>] table of the\n"
  <> "  daemon's configuration: its router and its workers start on it. A\n"
  <> "  project that exists keeps the profile it has. restore brings\n"
  <> "  back the working directory's archived project. show prints\n"
  <> "  its name, description, instructions and sessions, and edit writes them; an\n"
  <> "  empty text clears one, except the name. add-session moves a session here\n"
  <> "  from any other project, remove-session takes one out, and archive puts\n"
  <> "  the project away. conversation prints what you posted and what the router\n"
  <> "  answered. replies prints what the router wrote to people outside the\n"
  <> "  project, which waits for you: send posts one and discard drops it, by the\n"
  <> "  key replies prints. notes prints what the router keeps in mind, and\n"
  <> "  forget drops one. proposals prints the settings it proposed, which\n"
  <> "  change nothing until you approve or decline one. settings shows\n"
  <> "  each of check, setup, publish, max_workers, protected_paths and\n"
  <> "  workers_on (here, executor/workspace or pool:name/workspace) with\n"
  <> "  where its value came from; set and unset change them for this project\n"
  <> "  only, with no restart, over the [project] table of loom.toml. Turning\n"
  <> "  publish on needs --publish-to with the URL settings shows. post sends\n"
  <> "  your text to the router as an explicit request, and board lists the\n"
  <> "  project's tickets with what needs you first; --watch keeps the board\n"
  <> "  open, answers a worker's question and opens its session. A project needs no\n"
  <> "  configuration: inferred work stays off and you are its only source.\n"
  <> "  mode sets a rule to off, observe, auto or limited; the daemon refuses auto\n"
  <> "  without a current passing verdict, and limited acts five times a day.\n"
  <> "  verdict measures a rule's labelled triggers: a\n"
  <> "  replay is free, and --live spends about three model calls per labelled\n"
  <> "  trigger, starts the run and returns; watch it with board --watch.\n"
  <> "  publish, land, retry, recheck, close, stop and answer act on one ticket, by the\n"
  <> "  id board prints. publish sends the ticket's latest commit past a failed\n"
  <> "  check, and says so; it is refused while the project's publish setting is\n"
  <> "  off. land puts that commit on the branch project/<ticket> of your own\n"
  <> "  repository, with no push and no change to what you have checked out.\n"
  <> "  retry asks for a new worker, recheck runs the check again on the\n"
  <> "  commit it judged, close accepts the work, stop withdraws the ticket, and\n"
  <> "  answer replies to the worker's open question."
}

/// Parses the words after `loom project`. `post` takes its text as the first
/// word after the verb, and the other flags are the ones every local command
/// accepts.
fn parse_project(arguments: List(String)) -> Launch {
  // The verb names the subcommand, and what follows it is that subcommand's
  // arguments and then the local flags.
  case arguments {
    ["init", ..flags] -> {
      // The two commands are optional flags, and an empty value is no value.
      let #(check, rest) = take_flag(flags, "--check")
      let #(setup, rest) = take_flag(rest, "--setup")
      init_launch(rest, non_empty(check), non_empty(setup))
    }
    ["restore", ..flags] -> project_launch(flags, ProjectRestore)
    ["settings", ..flags] -> project_launch(flags, ProjectSettings)
    ["unset", key, ..flags] -> project_launch(flags, ProjectUnset(key))
    ["set", key, ..rest] -> parse_project_set(key, rest)
    ["board", ..flags] ->
      case list.contains(flags, "--watch") {
        True -> watch_launch(list.filter(flags, fn(each) { each != "--watch" }))
        False -> project_launch(flags, ProjectBoard)
      }
    ["post", text, ..flags] -> project_launch(flags, ProjectPost(text))
    ["publish", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Publish))
    ["land", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Land))
    ["retry", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Retry))
    ["recheck", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Recheck))
    ["close", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Close))
    ["stop", ticket, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Stop))
    ["answer", ticket, text, ..flags] ->
      project_launch(flags, ProjectTicket(ticket, Answer(text)))
    ["mode", rule, word, ..flags] ->
      case project_board.parse_mode(word) {
        Ok(mode) -> project_launch(flags, ProjectMode(rule, mode))
        Error(Nil) ->
          Invalid(
            "the mode must be off, observe, auto or limited, not "
            <> word
            <> "\n"
            <> project_usage(),
          )
      }
    ["verdict", rule, ..flags] -> {
      // The live lane spends model calls, so it runs only when `--live` is on
      // the command line. Without it the verdict is a replay, which is free.
      let lane = case list.contains(flags, "--live") {
        True -> project_board.Live
        False -> project_board.Replay
      }

      project_launch(
        list.filter(flags, fn(each) { each != "--live" }),
        ProjectVerdict(rule, lane),
      )
    }
    _other -> parse_project_place(arguments)
  }
}

/// The verbs that read and change the project itself, whose words
/// `project_place_cli` reads.
fn parse_project_place(arguments: List(String)) -> Launch {
  case project_place_cli.parse(arguments) {
    Ok(#(verb, flags)) -> project_launch(flags, ProjectPlace(verb))
    Error(Some(reason)) -> Invalid(reason <> "\n" <> project_usage())
    Error(None) -> Invalid(project_usage())
  }
}

/// `loom project set <key> <value>...`. The value is the words before the first
/// flag, so a list of paths needs no quoting, and `--publish-to` names the URL
/// that turning publish on needs.
fn parse_project_set(key: String, rest: List(String)) -> Launch {
  let #(url, rest) = take_flag(rest, "--publish-to")
  let values =
    list.take_while(rest, fn(each) { !string.starts_with(each, "--") })
  let flags = list.drop(rest, list.length(values))

  // A key with no value is a mistake, not a release; `unset` releases.
  case values {
    [] -> Invalid("set needs a value\n" <> project_usage())
    _ -> project_launch(flags, ProjectSet(key, values, non_empty(url)))
  }
}

/// `loom project board --watch`: the board kept open in the terminal.
fn watch_launch(flags: List(String)) -> Launch {
  case parse_local_options(flags, default_bootstrap_options()) {
    Ok(options) -> ProjectWatch(options)
    Error(reason) -> Invalid(reason <> "\n" <> project_usage())
  }
}

/// `loom project init`. `--model-profile` is one of the flags every local
/// command takes, where it names the profile of a session the launch creates.
/// Here what is created is a project, so the command carries it.
fn init_launch(
  flags: List(String),
  check: Option(String),
  setup: Option(String),
) -> Launch {
  case parse_local_options(flags, default_bootstrap_options()) {
    Ok(options) ->
      Project(
        options:,
        command: ProjectInit(
          check:,
          setup:,
          profile: non_empty(options.profile),
        ),
      )
    Error(reason) -> Invalid(reason <> "\n" <> project_usage())
  }
}

fn project_launch(flags: List(String), command: ProjectCommand) -> Launch {
  case parse_local_options(flags, default_bootstrap_options()) {
    Ok(options) -> Project(options:, command:)
    Error(reason) -> Invalid(reason <> "\n" <> project_usage())
  }
}

/// The usage text of `loom directory`.
fn directory_usage() -> String {
  "usage: loom directory status [--json] [--state-dir <path>] [--server <path>]\n"
  <> "  status shows the session directory's cluster as the daemon you are\n"
  <> "  connected to sees it: its members, which of them vote, the leader and\n"
  <> "  the last log index this member has applied. It is answered only by a\n"
  <> "  daemon that is a directory member\n"
  <> "  --json prints the daemon's reply as it was sent"
}

/// Classifies the words after `loom deployment` the way the launcher does,
/// answering the parsed command when they name one and the refusal otherwise.
/// It is the test seam for the verbs and `--json`, which the runner does not
/// re-parse once this has settled them onto the command.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(tui.ShowDeployment(None, tui.AsJson)) =
///   tui.launch_deployment(["status", "--json"])
/// let assert Ok(tui.ShowExecutors(tui.AsText)) =
///   tui.launch_deployment(["executors"])
/// ```
@internal
pub fn launch_deployment(
  arguments: List(String),
) -> Result(DeploymentCommand, String) {
  case parse_launch(["deployment", ..arguments]) {
    Deployment(command:, ..) -> Ok(command)
    Invalid(reason) -> Error(reason)
    Version
    | Demo
    | Local(..)
    | Vm(..)
    | ProjectWatch(..)
    | View(..)
    | Remote(..)
    | Forward(..)
    | Update(..)
    | Replay(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Directory(..)
    | Project(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | Sessions(..) -> Error("not a deployment launch")
  }
}

/// Classifies the words after `loom project` the way the launcher does,
/// answering the parsed subcommand or the refusal. It is the test seam for the
/// verbs, since the runner does not parse them again.
///
/// ## Examples
///
/// ```gleam
/// assert tui.launch_project(["init"]) == Ok(tui.ProjectInit)
/// assert tui.launch_project(["post", "fix it"]) == Ok(tui.ProjectPost("fix it"))
/// ```
@internal
pub fn launch_project(
  arguments: List(String),
) -> Result(ProjectCommand, String) {
  case parse_launch(["project", ..arguments]) {
    Project(command:, ..) -> Ok(command)
    Invalid(reason) -> Error(reason)
    Version
    | Demo
    | Local(..)
    | Vm(..)
    | View(..)
    | Remote(..)
    | Forward(..)
    | Update(..)
    | Replay(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Deployment(..)
    | Directory(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | ProjectWatch(..)
    | Sessions(..) -> Error("not a project launch")
  }
}

/// Classifies the words after `loom directory` the way the launcher does,
/// answering how the reply is to be printed when they name `status` and the
/// refusal otherwise. It is the test seam for the verb and `--json`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(tui.AsJson) = tui.launch_directory(["status", "--json"])
/// let assert Error(_) = tui.launch_directory([])
/// ```
@internal
pub fn launch_directory(arguments: List(String)) -> Result(Output, String) {
  case parse_launch(["directory", ..arguments]) {
    Directory(output:, ..) -> Ok(output)
    Invalid(reason) -> Error(reason)
    Version
    | Demo
    | Local(..)
    | Vm(..)
    | ProjectWatch(..)
    | View(..)
    | Remote(..)
    | Forward(..)
    | Update(..)
    | Replay(..)
    | ClaimAccess(..)
    | Enroll(..)
    | Access(..)
    | Deployment(..)
    | Run(..)
    | RunRefused(..)
    | Acp(..)
    | AcpRefused(..)
    | Project(..)
    | Sessions(..) -> Error("not a directory launch")
  }
}

/// Establishes and coordinates run deployment operations for the TUI runtime.
fn run_deployment(
  options: bootstrap.Options,
  command: DeploymentCommand,
) -> Nil {
  // Handle run deployment branch dispatch.
  case sessions_host(options) {
    Error(reason) -> command_failed("deployment", reason)
    Ok(#(control, host)) -> {
      // Handle run deployment branch dispatch.
      let node = case command {
        ShowDeployment(node:, ..) -> node
        ShowExecutors(..) -> None
      }

      let outcome =
        daemon_selection.deployment(host, node)
        |> result.try(format_deployment(_, command))
      daemon.close(control)
      print_outcome("deployment", outcome)
    }
  }
}

/// Runs one `loom project` subcommand against the daemon and prints its
/// result. The connection is closed before printing, so a slow terminal does
/// not hold it open.
fn run_project(options: bootstrap.Options, command: ProjectCommand) -> Nil {
  // A daemon that cannot be reached ends the command with the reason.
  case sessions_host(options) {
    Error(reason) -> command_failed("project", reason)
    Ok(#(control, host)) -> {
      let outcome = project_outcome(host, command)
      daemon.close(control)
      print_outcome("project", outcome)
    }
  }
}

/// One round trip per subcommand, except that `post` and `board` first find the
/// project of the working directory in `projects.list`.
fn project_outcome(
  host: daemon_selection.Host,
  command: ProjectCommand,
) -> Result(String, String) {
  use here <- result.try(
    simplifile.current_directory()
    |> result.replace_error("the working directory cannot be read"),
  )

  // Each subcommand ends in one line of text for the terminal.
  case command {
    ProjectInit(check:, setup:, profile:) ->
      init_project(host, here, check, setup, profile)
    ProjectRestore -> {
      use id <- result.try(project_archived_here(host, here))
      use restored <- result.map(
        project_request(host, "projects.restore", [
          #("project", json.String(id)),
        ]),
      )
      project_reply_text(command, restored)
    }
    ProjectPlace(verb) -> {
      use id <- result.try(project_for(host, here, verb))
      project_place_cli.run(
        fn(name, fields) { project_request(host, name, fields) },
        read_text_file,
        id,
        verb,
      )
    }
    ProjectSettings -> {
      use id <- result.try(project_here(host, here))
      project_settings_cli.show(
        fn(name, fields) { project_request(host, name, fields) },
        id,
      )
    }
    ProjectSet(key, values, publish_to) -> {
      use id <- result.try(project_here(host, here))
      project_settings_cli.set(
        fn(name, fields) { project_request(host, name, fields) },
        id,
        key,
        values,
        publish_to,
      )
    }
    ProjectUnset(key) -> {
      use id <- result.try(project_here(host, here))
      project_settings_cli.unset(
        fn(name, fields) { project_request(host, name, fields) },
        id,
        key,
      )
    }
    ProjectPost(text) -> {
      use id <- result.try(project_here(host, here))
      use posted <- result.map(
        project_request(host, "projects.post", [
          #("project", json.String(id)),
          #("request_id", json.String(fresh_request_id())),
          #("text", json.String(text)),
        ]),
      )
      project_reply_text(command, posted)
    }
    ProjectBoard -> {
      use id <- result.try(project_here(host, here))
      use board <- result.map(
        project_request(host, "projects.board", [#("project", json.String(id))]),
      )
      project_reply_text(command, board)
    }
    ProjectTicket(ticket, verb) -> {
      use id <- result.try(project_here(host, here))
      project_ticket_outcome(host, id, ticket, verb)
    }
    ProjectMode(rule, mode) -> {
      use id <- result.try(project_here(host, here))
      use set <- result.map(
        project_request(host, "projects.set_mode", [
          #("project", json.String(id)),
          #("rule", json.String(rule)),
          #("mode", json.String(project_board.mode_word(mode))),
        ]),
      )
      project_reply_text(command, set)
    }
    ProjectVerdict(rule, lane) -> {
      use id <- result.try(project_here(host, here))
      use measured <- result.map(
        project_request(host, "projects.verdict", [
          #("project", json.String(id)),
          #("rule", json.String(rule)),
          #("lane", json.String(project_board.lane_word(lane))),
        ]),
      )
      project_reply_text(command, measured)
    }
  }
}

/// Makes the project of a directory and sets its check and setup, given or
/// proposed and confirmed by the person at the terminal. `loom project init`
/// and the offer at launch both end here.
fn init_project(
  host: daemon_selection.Host,
  workspace: String,
  check: Option(String),
  setup: Option(String),
  profile: Option(String),
) -> Result(String, String) {
  // The project is named for the directory, or "project" at the root.
  let name = case list.last(string.split(workspace, "/")) {
    Ok(last) if last != "" -> last
    _ -> "project"
  }

  use made <- result.try(
    project_request(host, "projects.create", [
      #("workspace", json.String(workspace)),
      #("name", json.String(name)),
      ..case profile {
        Some(wanted) -> [#("profile", json.String(wanted))]
        None -> []
      }
    ]),
  )

  // An archived project was not started and takes no settings.
  use Nil <- result.try(project_made_active(made))

  // Then the project's own check and setup: given, or proposed and
  // confirmed by the person at the terminal.
  use settled <- result.map(project_settings_cli.init_settings(
    fn(name, fields) { project_request(host, name, fields) },
    ffi_terminal.read_console_reply,
    project_text(made, "project"),
    check,
    setup,
  ))
  project_reply_text(ProjectInit(check:, setup:, profile:), made)
  <> "\n"
  <> settled
}

/// Does one thing to one ticket and says what it did. A publish reads the
/// ticket first, to say what check it went past, and an answer reads it for the
/// open question's number. The other verbs name the ticket and need nothing of
/// it, so they send no read: `retry setup` names the project's template, which
/// is not a ticket, and a read of it answers `not_found`. A refusal is the
/// daemon's own sentence.
fn project_ticket_outcome(
  host: daemon_selection.Host,
  project: String,
  ticket: String,
  verb: TicketVerb,
) -> Result(String, String) {
  let named = [
    #("project", json.String(project)),
    #("ticket", json.String(ticket)),
  ]
  let read = fn() {
    project_request(host, "projects.ticket", named)
    |> result.map(project_board.decode_detail)
  }

  // Each verb is one daemon command and one line of text for the terminal.
  case verb {
    Publish -> {
      use detail <- result.try(read())
      use published <- result.map(project_request(
        host,
        "projects.publish",
        named,
      ))
      publish_text(ticket, published, detail)
    }
    Land -> {
      use detail <- result.try(read())
      use landed <- result.map(project_request(host, "projects.land", named))
      land_text(ticket, landed, detail)
    }
    Retry -> {
      use _ <- result.map(project_request(host, "projects.retry", named))
      retry_text(ticket)
    }
    Recheck -> {
      use _ <- result.map(project_request(host, "projects.recheck", named))
      "asked for the check to run again on " <> text_hygiene.single_line(ticket)
    }
    Close -> {
      use _ <- result.map(project_request(host, "projects.close", named))
      "closed " <> text_hygiene.single_line(ticket)
    }
    Stop -> {
      use _ <- result.map(project_request(host, "projects.stop", named))
      "stopped " <> text_hygiene.single_line(ticket)
    }
    Answer(text) -> {
      use detail <- result.try(read())
      use seq <- result.try(open_question(ticket, detail))
      use _ <- result.map(
        project_request(host, "projects.answer", [
          #("seq", json.Int(seq)),
          #("text", json.String(text)),
          ..named
        ]),
      )
      "answered " <> text_hygiene.single_line(ticket)
    }
  }
}

/// The name `loom project retry` takes for the project's setup, which
/// `projects.retry` answers by building the template again. It matches
/// `project_host.setup_ticket`, which no ticket id can equal.
const setup_name = "setup"

/// What a retry printed: a new worker for a ticket, a new build for the
/// project's setup.
///
/// ## Examples
///
/// ```gleam
/// assert tui.retry_text("t-a") == "asked for a new worker on t-a"
/// assert tui.retry_text("setup") == "asked for the project's setup to run again"
/// ```
pub fn retry_text(ticket: String) -> String {
  case ticket == setup_name {
    True -> "asked for the project's setup to run again"
    False -> "asked for a new worker on " <> text_hygiene.single_line(ticket)
  }
}

/// The number of the ticket's open question, which an answer must echo.
fn open_question(
  ticket: String,
  detail: Result(project_board.Detail, String),
) -> Result(Int, String) {
  case detail {
    Ok(project_board.Detail(ticket: found, ..)) ->
      case found.question {
        Some(question) -> Ok(question.seq)
        None ->
          Error(text_hygiene.single_line(ticket) <> " has no open question")
      }
    Error(reason) -> Error(text_hygiene.single_line(reason))
  }
}

/// What a publish printed. It says which commit left, and when the ticket's
/// check had not passed it says that too, with the check's own account, so that
/// publishing past a failed check is never silent.
///
/// ## Examples
///
/// ```gleam
/// // tui.publish_text("t-a", reply, detail)
/// // -> "published 0123456789ab of t-a past a failed check. The check failed at ..."
/// ```
@internal
pub fn publish_text(
  ticket: String,
  reply: json.JsonValue,
  detail: Result(project_board.Detail, String),
) -> String {
  let commit = string.slice(project_text(reply, "commit"), 0, 12)

  // The check as it stood when the person asked, before the publish changed it.
  past_check(
    "published " <> commit <> " of " <> text_hygiene.single_line(ticket),
    detail,
  )
}

/// What a landing printed: the branch and the commit, what the check had made
/// of it, and how to look at the work.
///
/// ## Examples
///
/// ```gleam
/// // tui.land_text("t-a", reply, detail)
/// // -> "put 0123456789ab of t-a on your branch project/t-a, whose check passed\nsee it with: git log -p HEAD..project/t-a"
/// ```
@internal
pub fn land_text(
  ticket: String,
  reply: json.JsonValue,
  detail: Result(project_board.Detail, String),
) -> String {
  let commit = string.slice(project_text(reply, "commit"), 0, 12)
  let branch = text_hygiene.single_line(project_text(reply, "branch"))
  past_check(
    "put "
      <> commit
      <> " of "
      <> text_hygiene.single_line(ticket)
      <> " on your branch "
      <> branch,
    detail,
  )
  <> "\nsee it with: git log -p HEAD.."
  <> branch
}

/// A sentence about a commit that went somewhere, with what the check had made
/// of it, so that work past a failed check never moves in silence.
fn past_check(
  done: String,
  detail: Result(project_board.Detail, String),
) -> String {
  case detail {
    Ok(project_board.Detail(
      ticket: project_board.Ticket(check: Some(check), ..),
      ..,
    )) ->
      case check.outcome {
        project_board.CheckPassed -> done <> ", whose check passed"
        project_board.CheckFailed ->
          done
          <> " past a failed check. "
          <> project_board.check_words_untimed(check)
        project_board.CheckOverridden
        | project_board.CheckUnfinished
        | project_board.CheckWaiting
        | project_board.CheckUnknown(_) ->
          done
          <> " without a passing check. "
          <> project_board.check_words_untimed(check)
      }
    Ok(project_board.Detail(ticket: project_board.Ticket(check: None, ..), ..))
    | Error(_) -> done <> " without a passing check"
  }
}

/// What a `loom project` subcommand prints for the reply it got. The text is
/// built from the reply alone, so it can be tested without a daemon.
///
/// ## Examples
///
/// ```gleam
/// assert tui.project_reply_text(tui.ProjectBoard, json.Object([])) == "no tickets"
/// ```
@internal
pub fn project_reply_text(
  command: ProjectCommand,
  reply: json.JsonValue,
) -> String {
  // Each subcommand prints one text built from its reply alone.
  case command {
    ProjectInit(profile:, ..) ->
      "project "
      <> project_text(reply, "project")
      <> " ready for "
      <> project_text(reply, "workspace")
      <> "; router session "
      <> project_text(reply, "router_session")
      <> init_profile_words(profile, reply)

    ProjectRestore ->
      "project "
      <> project_text(reply, "id")
      <> " restored for "
      <> project_text(reply, "workspace")

    // The settings verbs print the daemon's account of the settings in force,
    // which `project_settings_cli` builds, so the generic reply says nothing.
    // `project_place_cli` prints its own replies too.
    ProjectSettings | ProjectSet(..) | ProjectUnset(..) | ProjectPlace(..) -> ""
    ProjectPost(_) -> "posted " <> project_text(reply, "trigger")
    ProjectBoard -> board_text(reply)
    ProjectTicket(ticket, _) -> "done " <> text_hygiene.single_line(ticket)
    ProjectMode(rule, mode) ->
      "rule "
      <> text_hygiene.single_line(rule)
      <> " is now "
      <> project_board.mode_word(mode)
    ProjectVerdict(rule, lane) -> {
      let words = project_board.verdict_reply_words(lane, rule, reply)

      // A live run replies at once and finishes later, so the line says where
      // to watch it. A replay's reply is its finding.
      case lane {
        project_board.Live ->
          words <> " Watch it with `loom project board --watch`."
        project_board.Replay -> words
      }
    }
  }
}

/// What `init` says about the profile. The reply names the profile the project
/// is on, which is not the one asked for when the project already existed, and
/// a daemon from before projects had profiles names none at all. Both would
/// otherwise look like the flag had worked.
fn init_profile_words(wanted: Option(String), reply: json.JsonValue) -> String {
  // A missing member is an older daemon, and a null one is the default roles.
  let held = case reply {
    json.Object(fields) -> list.key_find(fields, "profile")
    _ -> Error(Nil)
  }

  // The profile is named when the project is on one, and explained when it is
  // not the one the flag asked for.
  case wanted, held {
    None, Ok(json.String(_)) ->
      "; model profile " <> project_text(reply, "profile")
    None, _ -> ""
    Some(name), Ok(json.String(found)) if found == name ->
      "; model profile " <> project_text(reply, "profile")
    Some(name), Ok(found) ->
      "\nThis project already existed and stays on "
      <> case found {
        json.String(_) -> "model profile " <> project_text(reply, "profile")
        _ -> "the default roles"
      }
      <> ". To change it, run `/profile "
      <> text_hygiene.single_line(name)
      <> "` in its router session."
    Some(_), Error(Nil) ->
      "\nThis daemon does not support a project profile, so --model-profile was ignored."
  }
}

/// Whether the project `projects.create` answered is one it started. The daemon
/// answers a directory whose project is archived with that project and leaves it
/// alone, so the person is told so and how to bring it back. A daemon that
/// sends no state has no archived projects.
///
/// ## Examples
///
/// ```gleam
/// assert tui.project_made_active(json.Object([#("state", json.String("active"))]))
///   == Ok(Nil)
/// ```
@internal
pub fn project_made_active(made: json.JsonValue) -> Result(Nil, String) {
  case project_text(made, "state") {
    "archived" ->
      Error(
        "this directory's project, "
        <> project_text(made, "project")
        <> ", is archived. It has not been started and its settings were not "
        <> "changed. Run `loom project restore` here to bring it back.",
      )
    _ -> Ok(Nil)
  }
}

/// Sends one `projects.*` command and returns the reply body.
fn project_request(
  host: daemon_selection.Host,
  name: String,
  fields: List(#(String, json.JsonValue)),
) -> Result(json.JsonValue, String) {
  daemon_selection.projects(host, name, fields)
}

/// The project whose workspace is the working directory, from the list. A
/// directory whose project is archived is told so, because `init`, which is the
/// answer for one that has none, would change nothing there.
fn project_here(
  host: daemon_selection.Host,
  here: String,
) -> Result(String, String) {
  let missing = "no project for this directory; run `loom project init` here"
  use reason <- result.try_recover(project_listed(host, here, [], missing))

  // Any other failure is the daemon's, and a second request would meet it too.
  use <- bool.guard(when: reason != missing, return: Error(reason))
  use _archived <- result.try(
    project_archived_here(host, here) |> result.replace_error(missing),
  )
  Error("this directory's project is archived; run `loom project restore` here")
}

/// The project a verb is about. An archived one can still be shown, and every
/// other verb needs one that is in use.
fn project_for(
  host: daemon_selection.Host,
  here: String,
  verb: project_place_cli.Verb,
) -> Result(String, String) {
  let active = project_here(host, here)

  // The words for having no project at all are those of the first look.
  case verb {
    project_place_cli.Show ->
      result.try_recover(active, fn(missing) {
        project_archived_here(host, here) |> result.replace_error(missing)
      })
    _ -> active
  }
}

/// A text file named on the command line, or why it can't be read.
fn read_text_file(path: String) -> Result(String, String) {
  simplifile.read(path)
  |> result.map_error(fn(reason) {
    "cannot read " <> path <> ": " <> simplifile.describe_error(reason)
  })
}

/// The archived project whose workspace is the working directory.
fn project_archived_here(
  host: daemon_selection.Host,
  here: String,
) -> Result(String, String) {
  project_listed(
    host,
    here,
    [#("state", json.String("archived"))],
    "no archived project for this directory",
  )
}

/// The project of a directory in the list the fields select, or the words for
/// having none.
fn project_listed(
  host: daemon_selection.Host,
  here: String,
  fields: List(#(String, json.JsonValue)),
  missing: String,
) -> Result(String, String) {
  use listed <- result.try(project_request(host, "projects.list", fields))

  // A project is found by its workspace path. Any other shape of reply is
  // reported as not understood.
  case listed {
    json.Object(fields) ->
      case list.key_find(fields, "projects") {
        Ok(json.Array(rows)) ->
          list.find_map(rows, fn(row) {
            case project_text(row, "workspace") == here {
              True -> Ok(project_text(row, "id"))
              False -> Error(Nil)
            }
          })
          |> result.replace_error(missing)
        _ -> Error("the project list was not understood")
      }
    _ -> Error("the project list was not understood")
  }
}

/// A flag's value, or none when the flag was not given and the value is
/// empty.
fn non_empty(text: String) -> Option(String) {
  // An absent flag reads as the empty string.
  case text {
    "" -> None
    found -> Some(found)
  }
}

/// A string field of a reply, flattened to one line because the daemon's text
/// is shown in a terminal. A missing or non-string field reads as empty.
fn project_text(document: json.JsonValue, key: String) -> String {
  case document {
    json.Object(fields) ->
      case list.key_find(fields, key) {
        Ok(json.String(text)) -> text_hygiene.single_line(text)
        _ -> ""
      }
    _ -> ""
  }
}

/// Each ticket is one line: its stage as the engine spells it, its id and its
/// title. The daemon sends needs-a-person tickets first, and the order is kept.
fn board_text(board: json.JsonValue) -> String {
  // A reply without a ticket list reads as an empty board.
  let tickets = case board {
    json.Object(fields) ->
      case list.key_find(fields, "tickets") {
        Ok(json.Array(rows)) -> rows
        _ -> []
      }
    _ -> []
  }

  // What waits for the owner's word is said under the tickets, because it stands
  // still until they give it.
  let waiting = case project_held.summary(project_held.decode(board)) {
    Ok(words) -> "\n" <> words <> ": loom project replies"
    Error(Nil) -> ""
  }

  // A proposed setting stands still the same way.
  let proposed = case
    project_notebook.summary(project_notebook.proposals(board))
  {
    Ok(words) -> "\n" <> words <> ": loom project proposals"
    Error(Nil) -> ""
  }

  // An empty board says so in words instead of printing nothing.
  let listed = case tickets {
    [] -> "no tickets"
    _ ->
      tickets
      |> list.map(fn(row) {
        project_text(row, "stage")
        <> "  "
        <> project_text(row, "id")
        <> "  "
        <> project_text(row, "title")
        <> check_line(row)
      })
      |> string.join("\n")
  }

  listed <> waiting <> proposed
}

/// The line under a ticket that says what its check made of the latest commit,
/// or nothing when it made nothing yet. It is the one sentence both hosts use.
fn check_line(row: json.JsonValue) -> String {
  // A row without a check, or with one that names no commit, has no line.
  case row {
    json.Object(fields) ->
      case list.key_find(fields, "check") {
        Ok(found) -> checked_line(found)
        Error(Nil) -> ""
      }
    _ -> ""
  }
}

/// The line for one `check` object, or nothing when it names no commit.
fn checked_line(found: json.JsonValue) -> String {
  case project_board.decode_check(found) {
    Some(check) -> "\n  " <> project_board.check_words_untimed(check)
    None -> ""
  }
}

// A request id for one `post`. Posting is keyed by it, so a resend of the same
// command line would need the same id; a command line is one post, and the time
// to the nanosecond is distinct for each.
fn fresh_request_id() -> String {
  let #(seconds, nanoseconds) =
    timestamp.to_unix_seconds_and_nanoseconds(timestamp.system_time())
  "cli-" <> int.to_string(seconds) <> "-" <> int.to_string(nanoseconds)
}

/// Runs `loom directory status` against the daemon and prints the result.
fn run_directory(options: bootstrap.Options, output: Output) -> Nil {
  // Handle run directory branch dispatch.
  case sessions_host(options) {
    Error(reason) -> command_failed("directory", reason)
    Ok(#(control, host)) -> {
      let outcome =
        daemon_selection.directory(host)
        |> result.try(format_directory(_, output))
      daemon.close(control)
      print_outcome("directory", outcome)
    }
  }
}

/// Renders a `directory.status` reply body: the daemon's own document for
/// `--json`, and for text the table `tui/directory_view` draws. A body that is
/// not shaped as the protocol says is an `Error` naming what was wrong, and is
/// never drawn partly.
///
/// ## Examples
///
/// ```gleam
/// let assert Error(_) = tui.format_directory(json.Object([]), tui.AsText)
/// ```
@internal
pub fn format_directory(
  document: json.JsonValue,
  output: Output,
) -> Result(String, String) {
  case output {
    AsJson -> Ok(json.to_string(document))
    AsText ->
      directory_view.decode(document)
      |> result.map(directory_view.status_text)
      |> result.map_error(fn(reason) {
        "the daemon's directory reply was not understood: "
        <> text_hygiene.single_line(reason)
      })
  }
}

/// Renders a `deployment.status` reply body for one command: the daemon's own
/// document for `--json`, and for text the table `tui/deployment_view` draws.
/// A body that is not shaped as the protocol says is an `Error` naming what was
/// wrong, and is never drawn partly.
///
/// ## Examples
///
/// ```gleam
/// let assert Error(_) =
///   tui.format_deployment(json.Object([]), tui.ShowDeployment(None, tui.AsText))
/// ```
@internal
pub fn format_deployment(
  document: json.JsonValue,
  command: DeploymentCommand,
) -> Result(String, String) {
  case command {
    ShowDeployment(output: AsJson, ..) | ShowExecutors(output: AsJson) ->
      Ok(json.to_string(document))
    ShowDeployment(output: AsText, ..) ->
      deployment_view.decode(document)
      |> result.map(deployment_view.status_text)
      |> result.map_error(unreadable_deployment)
    ShowExecutors(output: AsText) ->
      deployment_view.decode(document)
      |> result.map(deployment_view.executors_text)
      |> result.map_error(unreadable_deployment)
  }
}

fn unreadable_deployment(reason: String) -> String {
  "the daemon's deployment reply was not understood: "
  <> text_hygiene.single_line(reason)
}

/// What `loom ui` was asked for: the daemon options, the session to link
/// (`None` for the home page, protocol-change/065), which page to link, which
/// origin the link is built on, which ticket it carries, and whether to open
/// the link as well as print it.
@internal
pub type ViewRequest {
  ViewRequest(
    options: bootstrap.Options,
    session: Option(String),
    page: control_protocol.WebPage,
    /// Whether the home's exchange also sets a browser login, which
    /// `--no-remember` declines (protocol-change/065).
    remember: control_protocol.Remembering,
    delivery: view_link.Delivery,
    /// The origin the printed link starts with: the loopback listener, or one
    /// of the daemon's listed `https` origins (protocol-change/052).
    origin: LinkOrigin,
    /// Which ticket the link carries: a page's sixty-second ticket, or a
    /// device link's ten-minute one (`--device`).
    ticket: LinkTicket,
  )
}

/// The origin a `loom ui` link is built on.
@internal
pub type LinkOrigin {
  /// The daemon's loopback listener over `http`, for a browser on this
  /// machine. The default.
  LoopbackOrigin

  /// One of the `https` origins the daemon's `hello` lists from `[daemon]
  /// ui_origins`: the one `--origin` named, or, with `None`, the only one
  /// listed. A link for another machine reaches the daemon through the
  /// proxy that serves that origin.
  ListedOrigin(asked: Option(String))
}

/// The ticket a `loom ui` link carries.
@internal
pub type LinkTicket {
  /// The page's own ticket, redeemable for sixty seconds.
  PageTicket

  /// A device link (`--device`): the home's ticket, redeemable for ten
  /// minutes and always setting a browser login, printed with a QR code
  /// for a phone to scan.
  DeviceTicket
}

/// Parses the words after `loom ui` (or what is left of argv once `--ui`
/// is taken out): an optional `--session <id>`, an optional `--operate` or
/// `--observe`, an optional `--no-remember`, an optional `--open`, and the shared local options
/// `--state-dir`, `--config`, `--server` and `--workspace`, in any order.
///
/// With no `--session` the request is for the home page, which is a link for
/// oneself and so an operator's page unless `--observe` asks for a read-only
/// one. With `--session` it is that session's page, which is the link a
/// person hands to someone else and so is read-only unless `--operate` asks
/// for an operator's. In both the daemon still caps the page with the
/// principal's membership. `--operate` and `--observe` together are refused.
///
/// The switches are taken out first because they have no value, and the local
/// option parser reads its arguments in flag-and-value pairs.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(request) = tui.view_request(["--session", "s", "--open"])
/// assert request.delivery == view_link.OpenInBrowser
/// assert request.page == control_protocol.ObserverPage
/// let assert Ok(home) = tui.view_request(["--open"])
/// assert home.session == None
/// assert home.page == control_protocol.OperatorPage
/// ```
@internal
pub fn view_request(arguments: List(String)) -> Result(ViewRequest, String) {
  let #(operate, arguments) = take_switch(arguments, "--operate")
  let #(observe, arguments) = take_switch(arguments, "--observe")
  let #(forget, arguments) = take_switch(arguments, "--no-remember")
  let #(device, arguments) = take_switch(arguments, "--device")
  let #(open, rest) = take_switch(arguments, "--open")

  // Determine whether to launch the browser or print the generated URL.
  let delivery = case open {
    True -> view_link.OpenInBrowser
    False -> view_link.PrintLink
  }

  // Parse session and origin arguments from the remaining flag list.
  use session <- result.try(view_session(rest))
  use asked <- result.try(view_origin(rest))

  // Handle view request branch dispatch.
  use remember <- result.try(case session, forget {
    Some(_), True ->
      Error(
        "--no-remember applies to the home page, which no --session names\n"
        <> ui_usage(),
      )
    None, True -> Ok(control_protocol.Forget)
    _, False -> Ok(control_protocol.Remember)
  })

  // A device link signs a browser in to the home, so it names no session and
  // cannot decline the login. It is for another machine, so it is built on a
  // listed origin even when `--origin` does not name one.
  use #(origin, ticket) <- result.try(case device, session, forget, asked {
    True, Some(_), _, _ ->
      Error(
        "--device signs another device in to your home page, which no "
        <> "--session names\n"
        <> ui_usage(),
      )
    True, None, True, _ ->
      Error(
        "--device always signs the device in, so it takes no --no-remember\n"
        <> ui_usage(),
      )
    True, None, False, _ -> Ok(#(ListedOrigin(asked), DeviceTicket))
    False, _, _, Some(_) -> Ok(#(ListedOrigin(asked), PageTicket))
    False, _, _, None -> Ok(#(LoopbackOrigin, PageTicket))
  })

  // Handle view request branch dispatch.
  let asked = case operate, observe {
    True, True -> AskedBoth
    True, False -> AskedOperator
    False, True -> AskedObserver
    False, False -> AskedNeither
  }

  use page <- result.try(view_page(session, asked))

  // Handle view request branch dispatch.
  case
    parse_local_options(
      without_flag(without_flag(rest, "--session"), "--origin"),
      default_bootstrap_options(),
    )
  {
    Ok(options) ->
      Ok(ViewRequest(
        options:,
        session:,
        page:,
        remember:,
        delivery:,
        origin:,
        ticket:,
      ))
    Error(reason) -> Error(reason <> "\n" <> ui_usage())
  }
}

/// Establishes and coordinates view origin operations for the TUI runtime.
fn view_origin(arguments: List(String)) -> Result(Option(String), String) {
  case list.contains(arguments, "--origin") {
    False -> Ok(None)
    True ->
      session_control.flag_value(arguments, "--origin")
      |> result.map(Some)
      |> result.map_error(fn(_) {
        "loom ui needs an origin after --origin, such as "
        <> "https://box.example.ts.net:8443\n"
        <> ui_usage()
      })
  }
}

/// The listed origin a link is built on, from the origins the daemon's
/// `hello` lists and the one `--origin` asked for (protocol-change/052).
///
/// With none listed it refuses and names the configuration key, since the
/// daemon would refuse the link's `Host` anyway. With one listed and none
/// asked, that one. With several and none asked, it refuses and lists them.
/// An asked origin is compared after the daemon's own normalization, the
/// scheme and host lowercased and a trailing `/` and the default `:443`
/// dropped, and must be listed.
///
/// ## Examples
///
/// ```gleam
/// assert tui.listed_origin(["https://box.example:8443"], None)
///   == Ok("https://box.example:8443")
/// let assert Error(_) = tui.listed_origin([], None)
/// ```
@internal
pub fn listed_origin(
  listed: List(String),
  asked: Option(String),
) -> Result(String, String) {
  // Handle listed origin branch dispatch.
  case listed, asked {
    [], _ ->
      Error(
        "the daemon lists no web view origin for another machine. Add the "
        <> "https origin your proxy serves, such as "
        <> "https://box.example.ts.net:8443, to ui_origins in the [daemon] "
        <> "table of the daemon's loom.toml and restart the daemon.",
      )
    [only], None -> Ok(only)
    [_, _, ..], None ->
      Error(
        "the daemon lists several web view origins ("
        <> string.join(listed, ", ")
        <> "); pick one with --origin.",
      )
    _, Some(wanted) -> {
      let wanted = normalized_origin(wanted)
      list.find(listed, fn(origin) { origin == wanted })
      |> result.map_error(fn(_) {
        "the daemon does not list "
        <> wanted
        <> " as a web view origin; it lists "
        <> string.join(listed, ", ")
        <> "."
      })
    }
  }
}

/// Establishes and coordinates normalized origin operations for the TUI runtime.
fn normalized_origin(origin: String) -> String {
  let origin = string.lowercase(origin)

  // Handle normalized origin branch dispatch.
  let origin = case string.ends_with(origin, "/") {
    True -> string.drop_end(origin, 1)
    False -> origin
  }

  // Handle normalized origin branch dispatch.
  case string.ends_with(origin, ":443") {
    True -> string.drop_end(origin, 4)
    False -> origin
  }
}

/// Establishes and coordinates view session operations for the TUI runtime.
fn view_session(arguments: List(String)) -> Result(Option(String), String) {
  case list.contains(arguments, "--session") {
    False -> Ok(None)
    True ->
      session_control.flag_value(arguments, "--session")
      |> result.map(Some)
      |> result.map_error(fn(_) {
        "loom ui needs a session id after --session\n" <> ui_usage()
      })
  }
}

// Which of the two ceiling switches `loom ui` was given.
type PageAsked {
  AskedOperator
  AskedObserver
  AskedBoth
  AskedNeither
}

/// Establishes and coordinates view page operations for the TUI runtime.
fn view_page(
  session: Option(String),
  asked: PageAsked,
) -> Result(control_protocol.WebPage, String) {
  case asked, session {
    AskedBoth, _ ->
      Error("loom ui takes --operate or --observe, not both\n" <> ui_usage())
    AskedOperator, _ | AskedNeither, None -> Ok(control_protocol.OperatorPage)
    AskedObserver, _ | AskedNeither, Some(_) ->
      Ok(control_protocol.ObserverPage)
  }
}

/// Establishes and coordinates without flag operations for the TUI runtime.
fn without_flag(arguments: List(String), flag: String) -> List(String) {
  case arguments {
    [] -> []
    [name, _value, ..rest] if name == flag -> without_flag(rest, flag)
    [name, ..rest] -> [name, ..without_flag(rest, flag)]
  }
}

/// Establishes and coordinates run view operations for the TUI runtime.
fn run_view(request: ViewRequest) -> Nil {
  let ViewRequest(
    options:,
    session:,
    page:,
    remember:,
    delivery:,
    origin: asked_origin,
    ticket:,
  ) = request
  let outcome = {
    use connected <- result.try(bootstrap.resolve_viewing_daemon(
      options,
      process.self(),
      90_000,
    ))
    let control = connected.control
    let linked = {
      let view = daemon.hello(control).view
      use Nil <- result.try(view_served(view))

      // The origin is chosen before anything is minted, so a link for an
      // origin the daemon does not list is refused without spending a
      // ticket.
      use origin <- result.try(case asked_origin {
        LoopbackOrigin -> web_origin(connected.record)
        ListedOrigin(asked) -> listed_origin(view_origins(view), asked)
      })

      use host <- result.try(view_host(
        connected.record,
        connected.paths.token,
        control,
      ))
      use Nil <- result.try(opened_for_link(host, session))

      // Handle run view branch dispatch.
      let command = case ticket {
        PageTicket -> control_protocol.UiLink(session, page, remember)
        DeviceTicket -> control_protocol.UiDeviceLink(page)
      }

      use reply <- result.try(
        daemon.request(control, command, 5000)
        |> result.map_error(daemon_selection.failure),
      )

      // Handle run view branch dispatch.
      case reply {
        control_protocol.UiLinkReply(path:, expires_in_ms:) ->
          Ok(#(origin <> path, expires_in_ms))
        _other -> Error("ui.link returned an unexpected control reply")
      }
    }
    daemon.close(control)
    linked
  }

  // Handle run view branch dispatch.
  case outcome {
    Ok(#(link, expires_in_ms)) -> {
      view_link.deliver(
        link,
        delivery,
        view_link.system_opener(),
        print_view_output,
      )

      // Handle run view branch dispatch.
      case ticket {
        PageTicket -> Nil
        DeviceTicket -> print_device_code(link, expires_in_ms)
      }
    }
    Error(reason) -> {
      io.println_error("loom ui: " <> reason)
      ffi_terminal.halt(1)
      Nil
    }
  }
}

// The listed origins a running daemon's `hello` names, which only a daemon
// that serves the view can name.
fn view_origins(view: control_protocol.WebView) -> List(String) {
  case view {
    control_protocol.WebViewAt(origins:, ..) -> origins
    control_protocol.NoWebView -> []
  }
}

/// Establishes and coordinates print device code operations for the TUI runtime.
fn print_device_code(link: String, expires_in_ms: Int) -> Nil {
  // Handle print device code branch dispatch.
  case device_code.render(link) {
    Ok(code) -> io.println_error(code)
    Error(Nil) ->
      io.println_error("loom ui: the link is too long for a QR code")
  }

  io.println_error(
    "loom ui: open the link on the other device within "
    <> device_lifetime(expires_in_ms)
    <> "; it signs that browser in to your home page for 30 days.",
  )
}

/// How long a device link lasts, in the words `loom ui --device` prints:
/// whole minutes when it lasts a minute or more, seconds otherwise. A daemon
/// that predates device links mints its sixty-second home ticket instead, and
/// this is how the person learns that.
///
/// ## Examples
///
/// ```gleam
/// assert tui.device_lifetime(600_000) == "10 minutes"
/// assert tui.device_lifetime(30_000) == "30 seconds"
/// ```
@internal
pub fn device_lifetime(expires_in_ms: Int) -> String {
  let seconds = expires_in_ms / 1000

  // Handle device lifetime branch dispatch.
  case seconds >= 60 {
    True ->
      case seconds / 60 {
        1 -> "1 minute"
        minutes -> int.to_string(minutes) <> " minutes"
      }
    False -> int.to_string(seconds) <> " seconds"
  }
}

// A session's link needs the session to be resident, so it is opened first. The
// home is bound to no session and opens none.
fn opened_for_link(host, session: Option(String)) -> Result(Nil, String) {
  case session {
    None -> Ok(Nil)
    Some(id) -> daemon_selection.open(host, id) |> result.replace(Nil)
  }
}

// The link is the command's output, so it is the first line of standard
// output, where a script can take it; a note about the opener is a
// diagnostic. With `--open` the opener's own output is forwarded to
// standard output after the link, so a script wants the first line only.
fn print_view_output(output: view_link.Output) -> Nil {
  case output {
    view_link.Link(link) -> io.println(link)
    view_link.Note(note) -> io.println_error("loom ui: " <> note)
  }
}

/// Whether a running daemon serves the web view, and what to tell the
/// operator when it does not.
///
/// ## Examples
///
/// ```gleam
/// assert view_served(control_protocol.WebViewAt("/ui", [])) == Ok(Nil)
/// ```
@internal
pub fn view_served(view: control_protocol.WebView) -> Result(Nil, String) {
  case view {
    control_protocol.WebViewAt(..) -> Ok(Nil)
    control_protocol.NoWebView ->
      Error(
        "the running daemon was started without --ui. Stop it and run "
        <> "loom ui again to start one that serves the web view. It was "
        <> "left running because other terminals may be attached to it.",
      )
  }
}

/// Establishes and coordinates web origin operations for the TUI runtime.
fn web_origin(record: endpoint.Endpoint) -> Result(String, String) {
  case record {
    endpoint.Ready(host: "::1", port:, ..) ->
      Ok("http://[::1]:" <> int.to_string(port))
    endpoint.Ready(host:, port:, ..) ->
      Ok("http://" <> host <> ":" <> int.to_string(port))
    endpoint.Starting(..) -> Error("the daemon has not published its address")
  }
}

/// Establishes and coordinates view host operations for the TUI runtime.
fn view_host(record: endpoint.Endpoint, token_file: String, control) {
  use address <- result.try(endpoint.address(record))
  use bytes <- result.try(host_bootstrap.read_private_bounded(token_file, 65))
  use token <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error("invalid owner credential encoding"),
  )
  daemon_selection.host(control, address, string.trim(token))
}

/// Establishes and coordinates run sessions operations for the TUI runtime.
fn run_sessions(options: bootstrap.Options, command: SessionsCommand) -> Nil {
  // Handle run sessions branch dispatch.
  case sessions_host(options) {
    Error(reason) -> sessions_failed(reason)
    Ok(#(control, host)) -> {
      // Handle run sessions branch dispatch.
      let outcome = case command {
        ListRegistrations(showing:, reach:) ->
          list_registrations(host, showing, reach)
        ListElsewhere(orchestrator:, after:, output:) ->
          elsewhere_registrations(host, orchestrator, after, output)
        RemoveRegistration(session_id:, consent:) ->
          remove_registration(host, session_id, consent)
        MoveRegistration(session_id:, to:) ->
          move_registration(host, session_id, to)
        ListDestinations(session_id:) -> list_destinations(host, session_id)
        AbandonRegistration(session_id:) ->
          abandon_registration(host, session_id)
      }

      daemon.close(control)
      print_outcome("sessions", outcome)
    }
  }
}

fn sessions_failed(reason: String) -> Nil {
  command_failed("sessions", reason)
}

// The one place a launcher subcommand's answer leaves the process: a report is
// one printed answer, and a failure is one line on standard error naming the
// subcommand and a nonzero exit status. `sessions` and `deployment` share it so
// that a script sees the same contract from both.
fn print_outcome(verb: String, outcome: Result(String, String)) -> Nil {
  case outcome {
    Ok(report) -> io.println(report)
    Error(reason) -> command_failed(verb, reason)
  }
}

fn command_failed(verb: String, reason: String) -> Nil {
  io.println_error("loom " <> verb <> ": " <> reason)
  ffi_terminal.halt(1)
  Nil
}

/// Establishes and coordinates sessions host operations for the TUI runtime.
fn sessions_host(options: bootstrap.Options) {
  use connected <- result.try(bootstrap.resolve_daemon(
    options,
    process.self(),
    90_000,
  ))
  use address <- result.try(endpoint.address(connected.record))
  use bytes <- result.try(host_bootstrap.read_private_bounded(
    connected.paths.token,
    65,
  ))
  use token <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error("invalid owner credential encoding"),
  )
  use host <- result.map(daemon_selection.host(
    connected.control,
    address,
    string.trim(token),
  ))
  #(connected.control, host)
}

/// Establishes and coordinates list registrations operations for the TUI runtime.
fn list_registrations(
  host: daemon_selection.Host,
  showing: Showing,
  reach: Reach,
) -> Result(String, String) {
  use rows <- result.map(registration_rows(host, "", [], 100))
  let listing = format_listing(rows, showing, ffi_terminal.require_terminal())

  // Handle list registrations branch dispatch.
  case reach {
    ThisDaemonOnly -> listing
    AllOrchestrators -> listing <> other_orchestrators(host)
  }
}

/// Establishes and coordinates other orchestrators operations for the TUI runtime.
fn other_orchestrators(host: daemon_selection.Host) -> String {
  case daemon_selection.elsewhere(host, None, None) {
    Error(daemon_selection.NoElsewhereViews) -> ""
    Error(daemon_selection.ElsewhereFailed(reason)) ->
      "\n\nother orchestrators were not read: "
      <> text_hygiene.single_line(reason)
    Ok(document) ->
      case elsewhere_view.decode(document) {
        Ok([]) -> ""
        Ok(groups) -> "\n\n" <> elsewhere_view.section_text(groups)
        Error(reason) ->
          "\n\nother orchestrators were not read: "
          <> text_hygiene.single_line(reason)
      }
  }
}

/// Establishes and coordinates elsewhere registrations operations for the TUI runtime.
fn elsewhere_registrations(
  host: daemon_selection.Host,
  orchestrator: Option(String),
  after: Option(String),
  output: Output,
) -> Result(String, String) {
  use document <- result.try(
    daemon_selection.elsewhere(host, orchestrator, after)
    |> result.map_error(fn(failure) {
      case failure {
        daemon_selection.NoElsewhereViews ->
          "this daemon does not have views of other orchestrators"
        daemon_selection.ElsewhereFailed(reason) -> reason
      }
    }),
  )
  format_elsewhere(document, output)
}

/// Renders a `sessions.elsewhere` reply body: the daemon's own document for
/// `--json`, and for text the section `tui/elsewhere_view` draws. A body that is
/// not shaped as the protocol says is an `Error` naming what was wrong, and is
/// never drawn partly.
///
/// ## Examples
///
/// ```gleam
/// let assert Error(_) = tui.format_elsewhere(json.Object([]), tui.AsText)
/// ```
@internal
pub fn format_elsewhere(
  document: json.JsonValue,
  output: Output,
) -> Result(String, String) {
  case output {
    AsJson -> Ok(json.to_string(document))
    AsText ->
      elsewhere_view.decode(document)
      |> result.map(elsewhere_view.section_text)
      |> result.map_error(fn(reason) {
        "the daemon's reply about other orchestrators was not understood: "
        <> text_hygiene.single_line(reason)
      })
  }
}

/// Renders `loom sessions list` exactly as it would print, given the
/// daemon's full page of rows, which of them to show, and whether standard
/// output is a terminal.
///
/// Kept apart from `list_registrations` so the formatting — the filter, the
/// hidden-count note, and the plain fallback — can be exercised without a
/// daemon to list from.
///
/// ## Examples
///
/// ```gleam
/// let rows = [session_row(control_protocol.Saved)]
/// assert tui.format_listing(rows, tui.ResidentOnly, Error("not a tty"))
///   == "no sessions"
/// ```
@internal
pub fn format_listing(
  rows: List(control_protocol.Session),
  showing: Showing,
  terminal: Result(Nil, String),
) -> String {
  let visible = visible_rows(rows, showing)

  // Handle format listing branch dispatch.
  case terminal {
    Error(_) -> plain_listing(visible)
    Ok(Nil) -> terminal_listing(visible, rows, showing)
  }
}

/// Establishes and coordinates visible rows operations for the TUI runtime.
fn visible_rows(
  rows: List(control_protocol.Session),
  showing: Showing,
) -> List(control_protocol.Session) {
  case showing {
    Every -> rows
    ResidentOnly ->
      list.filter(rows, fn(row) { session_table.resident_track(row.status) })
  }
}

// The plain, script-parsed format: one line per visible row, byte for byte
// as before. No hidden-count note here — a line a parser was not expecting
// would break it, and a script that wants every row already has `--all`.
fn plain_listing(visible: List(control_protocol.Session)) -> String {
  case visible {
    [] -> "no sessions"
    rows -> string.join(list.map(rows, registration_line), "\n")
  }
}

/// Establishes and coordinates terminal listing operations for the TUI runtime.
fn terminal_listing(
  visible: List(control_protocol.Session),
  all_rows: List(control_protocol.Session),
  showing: Showing,
) -> String {
  // Handle terminal listing branch dispatch.
  let body = case visible {
    [] -> empty_notice(showing)
    rows -> frame.buffer_to_styled(session_table.render(rows))
  }

  // Handle terminal listing branch dispatch.
  case hidden_summary(all_rows, showing) {
    "" -> body
    summary -> body <> "\n" <> summary
  }
}

fn empty_notice(showing: Showing) -> String {
  case showing {
    Every -> "no sessions"
    ResidentOnly -> "no resident sessions"
  }
}

/// Establishes and coordinates hidden summary operations for the TUI runtime.
fn hidden_summary(
  rows: List(control_protocol.Session),
  showing: Showing,
) -> String {
  // Handle hidden summary branch dispatch.
  case showing {
    Every -> ""
    ResidentOnly -> {
      let saved =
        list.count(rows, fn(row) { row.status == control_protocol.Saved })
      let reserved =
        list.count(rows, fn(row) { row.status == control_protocol.Reserved })

      // Handle hidden summary branch dispatch.
      case
        list.filter_map(
          [#(saved, "saved"), #(reserved, "reserved")],
          hidden_word,
        )
      {
        [] -> ""
        parts -> string.join(parts, ", ") <> " not shown (use --all)"
      }
    }
  }
}

fn hidden_word(count: #(Int, String)) -> Result(String, Nil) {
  case count.0 {
    0 -> Error(Nil)
    n -> Ok(int.to_string(n) <> " " <> count.1)
  }
}

/// Establishes and coordinates registration rows operations for the TUI runtime.
fn registration_rows(
  host: daemon_selection.Host,
  after: String,
  accumulated: List(control_protocol.Session),
  remaining: Int,
) -> Result(List(control_protocol.Session), String) {
  // Handle registration rows branch dispatch.
  case remaining > 0 {
    False -> Error("session listing did not terminate")
    True -> {
      use page <- result.try(daemon_selection.list(host, after))
      let rows = list.append(accumulated, page.sessions)

      // Handle registration rows branch dispatch.
      case page.after {
        None -> Ok(rows)
        Some(next) -> registration_rows(host, next, rows, remaining - 1)
      }
    }
  }
}

/// Establishes and coordinates registration line operations for the TUI runtime.
fn registration_line(row: control_protocol.Session) -> String {
  row.session_id
  <> "  "
  <> session_table.state_token(row.status)
  <> "  "
  <> placement.label(row.executor, row.workspace)
  <> "  "
  <> text_hygiene.single_line(row.name)
  <> session_table.failure_note(row.status)
}

/// Establishes and coordinates remove registration operations for the TUI runtime.
fn remove_registration(
  host: daemon_selection.Host,
  session_id: String,
  consent: Consent,
) -> Result(String, String) {
  // Handle remove registration branch dispatch.
  use Nil <- result.try(case consent {
    GivenOnCommandLine -> Ok(Nil)
    AskAtTerminal -> asked(session_id)
  })

  use deleted <- result.map(daemon_selection.delete(host, session_id))
  "deleted " <> deleted
}

/// Establishes and coordinates move registration operations for the TUI runtime.
fn move_registration(
  host: daemon_selection.Host,
  session_id: String,
  to: String,
) -> Result(String, String) {
  use #(op, destination) <- result.map(daemon_selection.move(
    host,
    session_id,
    to,
  ))
  "moving "
  <> session_id
  <> " to "
  <> destination
  <> " (operation "
  <> op
  <> "); the daemon waits a few seconds for the move to end and answers a move "
  <> "the receiver refuses as an error, so reaching this line means the move "
  <> "finished or is still going. `loom sessions list --all` shows where the "
  <> "session is, and a move that is refused later is reported in the daemon log "
  <> "as daemon.move_aborted"
}

/// Establishes and coordinates list destinations operations for the TUI runtime.
fn list_destinations(
  host: daemon_selection.Host,
  session_id: String,
) -> Result(String, String) {
  use executor <- result.try(daemon_selection.executor_of(host, session_id))
  use document <- result.try(daemon_selection.deployment(host, None))
  use found <- result.try(deployment_view.candidates(document, executor))

  // Handle list destinations branch dispatch.
  case executor {
    None -> Error(session_id <> ": " <> move_candidates.local_session_words())
    Some(_) ->
      Error(
        "choose a destination with --to\n"
        <> deployment_view.candidates_text(session_id, found),
      )
  }
}

/// Establishes and coordinates abandon registration operations for the TUI runtime.
fn abandon_registration(
  host: daemon_selection.Host,
  session_id: String,
) -> Result(String, String) {
  use op <- result.map(daemon_selection.abandon(host, session_id))
  "giving up the move of "
  <> session_id
  <> " (operation "
  <> op
  <> "); if the receiver has taken the session, the move finishes instead"
}

/// Establishes and coordinates asked operations for the TUI runtime.
fn asked(session_id: String) -> Result(Nil, String) {
  use reply <- result.try(ffi_terminal.read_console_reply(
    "delete " <> session_id <> " and its conversation database? [y/N] ",
  ))

  // Handle asked branch dispatch.
  case string.lowercase(string.trim(reply)) {
    "y" | "yes" -> Ok(Nil)
    _refused -> Error("cancelled; nothing was deleted")
  }
}

fn default_bootstrap_options() -> bootstrap.Options {
  bootstrap.Options("", "", "", "", "", "", placement.OnThisHost)
}

/// Establishes and coordinates parse local options operations for the TUI runtime.
fn parse_local_options(
  arguments: List(String),
  options: bootstrap.Options,
) -> Result(bootstrap.Options, String) {
  case arguments {
    [] -> Ok(options)
    [flag] -> Error("missing value for " <> flag)
    [flag, value, ..rest] ->
      case flag {
        "--workspace" ->
          parse_local_options(
            rest,
            bootstrap.Options(..options, workspace: value),
          )
        "--session" -> parse_local_options(rest, options)
        "--server" ->
          parse_local_options(rest, bootstrap.Options(..options, server: value))
        "--state-dir" ->
          parse_local_options(
            rest,
            bootstrap.Options(..options, state_directory: value),
          )
        "--config" ->
          parse_local_options(rest, bootstrap.Options(..options, config: value))
        "--model-profile" ->
          case string.starts_with(value, "-") {
            // A value that looks like the next flag is a forgotten name, and
            // taking it would swallow that flag.
            True -> Error("--model-profile needs a profile name, got " <> value)
            False ->
              parse_local_options(
                rest,
                bootstrap.Options(..options, profile: value),
              )
          }
        _ -> Error("unknown local launch option " <> flag)
      }
  }
}

/// The bearer a remote launch presents, from `--token-file` or `--token`.
///
/// The file is read the way the page launch reads its token: through
/// `read_private_bounded`, which refuses a link, a file owned by another
/// user, and a file any other user can read. Either form refuses a
/// claim-shaped value (protocol-change/053): a claim authenticates nothing,
/// and the invitee redeems it with `loom claim`. Neither refusal repeats the
/// value it refused.
///
/// ## Examples
///
/// ```gleam
/// let assert Error(_) = tui.launch_token(["--token", "loomclaim_00"])
/// ```
@internal
pub fn launch_token(arguments: List(String)) -> Result(String, String) {
  // Handle launch token branch dispatch.
  use token <- result.try(
    case session_control.flag_value(arguments, "--token-file") {
      Ok(path) -> {
        use bytes <- result.try(
          host_bootstrap.read_private_bounded(path, 65)
          |> result.map_error(fn(reason) {
            "cannot read --token-file " <> path <> ": " <> reason
          }),
        )
        bit_array.to_string(bytes)
        |> result.map(string.trim)
        |> result.map_error(fn(_) { "--token-file " <> path <> " is not text" })
      }
      Error(Nil) ->
        Ok(
          session_control.flag_value(arguments, "--token") |> result.unwrap(""),
        )
    },
  )

  // Handle launch token branch dispatch.
  case claim_token.is_claim_shaped(token), login.is_login_shaped(token) {
    True, _ ->
      Error(
        "that is a claim token, not a credential; redeem it with "
        <> "`loom claim --addr ADDRESS` and pass the credential file it writes",
      )
    False, True ->
      Error(
        "that is a browser login, not a credential; a browser signs in with "
        <> "`loom ui`, and the terminal's credential is the owner token or the "
        <> "one `loom claim` wrote",
      )
    False, False -> Ok(token)
  }
}

/// Establishes and coordinates launch usage operations for the TUI runtime.
fn launch_usage() -> String {
  "usage: loom [--workspace <path>] [--resume [<id>]] [--session <id>] "
  <> "[--server <path>] [--state-dir <path>] [--config <loom.toml>] "
  <> "[--model-profile <name>]\n"
  <> "       loom --executor <name> --workspace <registered name> "
  <> "[--config <loom.toml>] [--model-profile <name>]\n"
  <> "       loom --worktree [--base <ref>] [--workspace <path>] "
  <> "[--config <loom.toml>] [--model-profile <name>]\n"
  <> "       loom --pool <name> --workspace <registered name> "
  <> "[--config <loom.toml>] [--model-profile <name>]\n"
  <> "       loom --vm [--workspace <path>] [--github gh|env|off] "
  <> "[--allow <host>]... [--config <loom.toml>] [--model-profile <name>]\n"
  <> "       loom <command> [options]\n\n"
  <> "commands:\n"
  <> "  version            Print version, build commit and platform.\n"
  <> "  update [TAG|COMMIT]  Install a release and restart the daemon.\n"
  <> "  replay <path>       Render a recorded terminal session.\n"
  <> "  sessions list|rm    List or remove saved sessions.\n"
  <> "  deployment status|executors\n"
  <> "                      Show which configured machines the daemon reaches.\n"
  <> "  directory status    Show the session directory's cluster.\n"
  <> "  run -p <prompt>     Run one prompt headless and print one JSON line.\n"
  <> "  acp                 Speak the Agent Client Protocol on stdin/stdout.\n"
  <> "  ui [--session <id>] [--operate | --observe] [--open]\n"
  <> "                      Print a link to your home page (sessions by\n"
  <> "                      workspace), or with --session to one session,\n"
  <> "                      which is read-only unless --operate. --open also\n"
  <> "                      opens it in the default browser. --ui is still\n"
  <> "                      accepted as another spelling.\n"
  <> "  ui --device [--origin <https-origin>]\n"
  <> "                      Print a link and QR code that sign a phone or\n"
  <> "                      another computer in to your home page, through\n"
  <> "                      an origin listed in [daemon] ui_origins.\n"
  <> "  access <command>    Owner access: list, show, invite, rotate, revoke.\n"
  <> "                      Runs against the local daemon, or a remote one\n"
  <> "                      with --addr and --token-file.\n"
  <> "  ext <command>       Manage daemon extensions.\n"
  <> "  evolution <action>  Inspect and select authored candidates.\n"
  <> "  distribution <command>\n"
  <> "                      Provision trusted distribution between daemons\n"
  <> "                      (init, provision, install, show). `dist` is short.\n"
  <> "  executor release SESSION\n"
  <> "                      Release a scope an executor will not reopen itself.\n"
  <> "  vm setup|up|down|status\n"
  <> "                      Run a standing microVM executor.\n\n"
  <> "  A plain launch starts a new session in the workspace.\n"
  <> "  --resume chooses a saved session from a list instead, and\n"
  <> "       --resume <id> opens that one (--session <id> is the same)\n"
  <> "  --config defaults to <state-dir>/loom.toml when that file exists\n"
  <> "  --model-profile names a [profiles.<name>] table of that file whose\n"
  <> "       roles a newly created session uses; a resumed session keeps its own\n"
  <> "  --executor creates new sessions in a workspace registered on that\n"
  <> "       [executors.<name>] of the daemon's configuration; --workspace is\n"
  <> "       then the registered name, not a path, and is never resolved on this\n"
  <> "       machine. It cannot be combined with --session\n"
  <> "  --pool is the same for a [pools.<name>]: the daemon picks the executor\n"
  <> "       when the session first opens. It cannot be combined with --executor\n"
  <> "  --worktree creates new sessions in their own Git worktree of the\n"
  <> "       workspace directory, on a branch of its own named loom/<session id>,\n"
  <> "       so the session's changes stay out of the directory. --base <ref>\n"
  <> "       names the commit the branch starts from (default HEAD). The directory\n"
  <> "       must be the top of a repository's main checkout. The tree is removed\n"
  <> "       when the session closes clean and kept when it holds changes. It\n"
  <> "       cannot be combined with --session, --executor, --pool or --vm\n"
  <> "  --vm runs the session's tools in a microVM guest of this workspace\n"
  <> "       (--workspace <path>, default the current directory; the guest\n"
  <> "       serves the repository around it), set up and started if needed by\n"
  <> "       `loom vm ensure`, and creates new sessions there. --github and\n"
  <> "       --allow go to `loom vm ensure` and are ignored while the guest\n"
  <> "       already serves. It cannot be combined with --executor, --pool,\n"
  <> "       --session, --addr or --state-dir. `loom run -p ... --vm` does the\n"
  <> "       same headless, for the directory itself\n"
  <> "  --record <path> writes every event to a replayable recording\n"
  <> "       loom --addr <websocket-url> --session <id> "
  <> "[--token-file <path> | --token <bearer>]\n"
  <> "       loom replay <path> [--at <frame>] [--all] "
  <> "[--width <w>] [--height <h>] [--plain]\n"
  <> "  the last frame is reproducible; a frame before a settling tick "
  <> "may differ between runs\n"
  <> "  --width/--height size the replay until the recording's own first "
  <> "resize supersedes them"
}

/// Establishes and coordinates ui usage operations for the TUI runtime.
fn ui_usage() -> String {
  "usage: loom ui [--session <id>] [--operate | --observe] [--no-remember] "
  <> "[--device] [--origin <https-origin>] "
  <> "[--open] [--state-dir <path>] [--config <loom.toml>] "
  <> "[--server <path>]\n"
  <> "  Print a link to the web view, starting a daemon that serves it when\n"
  <> "  none runs. With no --session the link opens your home page, which\n"
  <> "  lists your sessions by workspace and is an operator's page unless\n"
  <> "  --observe asks for a read-only one. With --session it opens that\n"
  <> "  session, read-only unless --operate asks for an operator's, which is\n"
  <> "  the link to hand to someone who may only watch. --open also opens the\n"
  <> "  link in the default browser. The home page also signs the browser in for\n"
  <> "  30 days, so its bookmark works without `loom ui`; --no-remember opens\n"
  <> "  the page and signs nothing in. --origin builds the link on one of the\n"
  <> "  https origins the daemon lists in [daemon] ui_origins, for a browser\n"
  <> "  on another machine that reaches the daemon through a proxy such as\n"
  <> "  Tailscale Serve. --device prints a link and a QR code that sign\n"
  <> "  another device in to your home page; it lasts ten minutes and uses the\n"
  <> "  only listed origin unless --origin picks one. Options may come in any\n"
  <> "  order.\n"
  <> "  `loom --ui ...` is the same command."
}

fn replay_usage() -> String {
  "usage: loom replay <path> [--at <frame>] [--all] "
  <> "[--width <w>] [--height <h>] [--plain]\n"
  <> "  Render the last frame by default; --all prints every frame.\n"
  <> "  Frames keep their colour on a terminal; --plain drops it."
}

/// Establishes and coordinates extension usage operations for the TUI runtime.
fn extension_usage() -> String {
  "usage: loom ext <command>\n"
  <> "  install <source> [--rev <r>] [--home <dir>] [--helper <path>]\n"
  <> "                   [--codemode-seed <dir>] [--best-effort]\n"
  <> "  list\n"
  <> "  remove <name>\n"
  <> "  verify <name>\n"
  <> "  check <name> [--home <dir>] [--helper <path>] [--best-effort]\n\n"
  <> "A source is a local path, an https:// .tar.gz, or an\n"
  <> "https://github.com/<owner>/<repo> URL. Extensions install under\n"
  <> "<home>/.loom/extensions."
}

/// Establishes and coordinates evolution usage operations for the TUI runtime.
fn evolution_usage() -> String {
  "usage: loom evolution [--state-dir PATH] ACTION SESSION [--args FILE]\n"
  <> "       [--candidate-id ID] [--evidence-id ID] [--request-id ID]\n\n"
  <> "Actions: board, catalogue, inspect, evidence, status, approve, revoke, select, "
  <> "rollback, admit_tasks, mark_outcome, core_status, core_upgrade, core_downgrade.\n"
  <> "SESSION must already be resident. The private daemon owner credential "
  <> "authenticates the command. Output is JSON; status=queued means accepted, "
  <> "not completed. Poll status with the exact request_id for completion."
}

/// Establishes and coordinates distribution usage operations for the TUI runtime.
fn distribution_usage() -> String {
  "usage: loom distribution <command>   (also: loomd distribution, and `dist` for short)

Provision a trusted Erlang distribution between Loom daemons with one plan, one
file per machine, and one command on each machine. No openssl is needed. The
deployment's membership is a signed ledger, so `enroll`, `revoke` and `renew`
change it later without provisioning the other nodes again.

commands:
  init [PATH]                     Write an example plan (default
                                  distribution-plan.toml). Refuses to overwrite.
  provision PLAN OUT [--force] [--drop-authority] [--passphrase-file PATH]
            [--home DIR] [--static]
                                  Read PLAN (.toml or .json), mint the CA, the
                                  node certificates and the shared cookie, and
                                  write OUT/<node>.loombundle (mode 0600) for
                                  each node plus OUT/system.json (no secrets).
                                  The bundles carry a signed membership ledger
                                  (also written to OUT/ledger.log), and the CA
                                  key is sealed under a passphrase in
                                  DIR/.loom/authority/<deployment id> (DIR
                                  defaults to $HOME) so that the ledger can be
                                  extended. The passphrase is asked for twice on
                                  the terminal, or read from PATH, a file only
                                  you can read. --drop-authority keeps no key,
                                  and the ledger can then never change. Only
                                  `loomd distribution provision` can ask on the
                                  terminal; `loom distribution provision` needs
                                  --passphrase-file or --drop-authority.
                                  --static writes the older bundles instead:
                                  each lists its peers' pins, the key is
                                  discarded, and adding a node means
                                  provisioning again. Refuses a non-empty OUT
                                  without --force.
  show OUT                        Print OUT/system.json as a table.
  install BUNDLE [--home DIR] [--config PATH] [--force]
                                  Run on the node's machine. Installs the
                                  credentials, the cookie at DIR/.erlang.cookie
                                  (default $HOME), the [distribution] and role
                                  tables in PATH (default DIR/.loom/loom.toml)
                                  and the TLS options file, then prints the
                                  command that starts the daemon. A ledger
                                  bundle also writes the ledger beside the
                                  credentials, and the node trusts that snapshot
                                  until it syncs with a peer that holds more.
                                  Running it again with the same bundle changes
                                  nothing. A different existing cookie,
                                  credential file or table is refused unless
                                  --force.
  enroll NAME --node N --role orchestrator|executor [--host H] [--port P]
         [--links A,B] [--directory voter|learner|none]
         [--workspace NAME=ROOT]... [--bundle-dir DIR]
         [--out DIR] [--force] [--wait SECONDS] [COMMON]
                                  Run on the operator's machine. Mints a
                                  certificate for N under the kept authority,
                                  signs a `member` entry, appends it to the
                                  operator's copy of the ledger, hands it to a
                                  daemon, writes OUT/NAME.loombundle (default
                                  OUT: the current directory) and prints which
                                  members hold the new head, after at most
                                  SECONDS (default 10). --links names the
                                  members NAME may connect to; an executor
                                  needs at least one orchestrator there, and
                                  --workspace to serve anything. --directory
                                  seats the node in the session directory:
                                  voter for a machine that is always on (the
                                  directory takes three to seven voters),
                                  learner for one that only reads it, none
                                  (the default) for a laptop.
  revoke NAME [--reason TEXT] [--force] [--wait SECONDS] [COMMON]
                                  Signs a `revoke`, hands it to a daemon and
                                  prints confirmations. Refuses when the revoke
                                  would leave an executor with no orchestrator
                                  linked to it, cut members off from the rest,
                                  strand sessions (NAME owns some, or for an
                                  executor, some are placed on it), or leave the
                                  session directory with fewer than three
                                  voters, unless --force. An orchestrator that
                                  does not answer is unknown and also needs
                                  --force.
  renew NAME [--bundle-dir DIR] [--out DIR] [--force] [--wait SECONDS]
         [COMMON]
                                  Mints a new certificate for a member, signs a
                                  `member` entry with the new pin and writes a
                                  new bundle. Install it with --force on the
                                  node and restart the daemon. Connections to
                                  the node are dropped when the entry is
                                  applied. Give the same --bundle-dir the node
                                  was enrolled with, so the bundle installs
                                  over its credentials in place.
  attach-file NAME --node N --links DAEMON (--out DIR | --for pickglass)
         [--host H] [--force] [--wait SECONDS] [COMMON]
                                  Let a debugging tool (pickglass, Observer,
                                  `erl -remsh`) join a distributed daemon. Like
                                  `enroll`, it mints a certificate and signs a
                                  `member` entry, with the role `tool`, linked
                                  to the daemon named by --links. Instead of a
                                  bundle it writes DIR/ca.pem, tool.pem,
                                  tool.key, .erlang.cookie and ssl_dist.conf,
                                  and prints the `erl` flags that use them. The
                                  tool must start as the node N. A tool holds no
                                  sessions and is never asked anything, but it
                                  is a full Erlang node on the daemon: revoke it
                                  when you are done. Renew it by revoking it
                                  and attaching again. --for pickglass makes
                                  --out optional: DIR defaults to NAME under
                                  $PICKGLASS_ATTACH_HOME (else
                                  $HOME/.pickglass/attach), and the recipe adds
                                  `pickglass attach --node D --attach NAME`.
  log [--json] [--config PATH] [COMMON]
                                  Print the ledger's entries with their
                                  identities, then the last refusal and each
                                  member's reported head when a daemon answers.
                                  Reads the operator's copy, or the ledger that
                                  the [distribution] table of PATH names.
  import FILE [--state-dir DIR | --addr URL --token-file PATH]
                                  Feed the lines of a ledger file to the local
                                  daemon, for a node nothing else can reach.
  options CONFIG OUTPUT           Render the TLS distribution options file for
                                  the [distribution] table of CONFIG (mode
                                  0600). `install` does this for you.

COMMON is [--home DIR] [--deployment ID] [--passphrase-file PATH]
[--state-dir DIR | --addr URL --token-file PATH]. The key is found under
DIR/.loom/authority (DIR defaults to $HOME); --deployment picks one when
several are kept. When the key is not under DIR, pass the --home that ran
`provision`; with no --home, a home recorded beside the installed ledger is
tried. The passphrase is asked for on the terminal, which only
`loomd distribution` can do; `loom distribution enroll`, `revoke`, `renew` and `attach-file`
need --passphrase-file. The daemon is the one on this host, found through its
state directory (default $HOME/.loom), unless --addr names another.

A .loombundle holds the node's private key and the deployment's cookie. Copy it
to its machine over a channel you trust, and delete it there after installing.

Example:
  loom dist init plan.toml
  loom dist provision plan.toml out --passphrase-file ~/.loom-passphrase
  scp out/devbox.loombundle devbox:
  ssh devbox loom dist install devbox.loombundle
  loom dist enroll laptop2 --node loom@laptop2.example --role orchestrator --links devbox --passphrase-file ~/.loom-passphrase"
}

/// The `loom vm` help, the same text `loomd vm --help` prints.
fn vm_usage() -> String {
  "usage: loom vm setup [--release TAG | --from-build DIR]
       loom vm up [--name NAME] [--workspace DIR] [--mem MIB] [--cpus N]
                  [--config PATH] [--github gh|env|off] [--fresh]
                  [--workspace-mode shared|worktree]
                  [--allow HOST]... [--provision SCRIPT]
       loom vm ensure [--workspace DIR] [--github gh|env|off] [--allow HOST]...
                      [--workspace-mode shared|worktree] [--config PATH]
       loom vm down [--name NAME]
       loom vm status [--name NAME]
       loom vm logs [--name NAME] [--lines N]
       loom vm list
       loom vm rm [--name NAME] [--config PATH] [--yes]
       loom vm sync [--name NAME] [--workspace NAME] [--checkout PATH]
                    [--to-guest]

Run one standing executor in a microVM and use it from `loom --executor`.

  setup     Install the microVM artifacts the guest boots from and write their
            manifest, with the `loom-vm` that ships beside loomd. With no flag
            it tries the tag commit-<sha> of this build's own commit, when it
            has one, then v<version>, and keeps the first whose guest image
            was built from this commit. A nightly has them from the first
            nightly that carries the workflow which publishes them; older
            nightlies have none. --release TAG installs only that tag and
            --from-build DIR records a build tree (packages/vmm/build). A
            development build has no release: build the artifacts in a
            checkout and run `make vmm-install-dev`.
  up        Make the guest an untrusted executor of your daemon. The daemon
            reaches it over a pinned TLS link that is not Erlang distribution,
            so the guest holds no cookie and code that takes it over reaches
            no code in your daemon. The first up mints a private link
            authority under the vm home and writes [executor_link] and
            [executors.NAME] into loom.toml beside whatever is there; it never
            replaces a table that differs, and leaves [distribution] as it is.
            A daemon that is already running is asked to read the new row; it
            is stopped, or named, only when it predates that command or
            refuses it. Then clone the guest root, copy
            the workspace into it, boot the guest with `loom-vm run` and wait until
            its executor serves. The guest keeps running after this command
            exits. NAME defaults to vm. DIR defaults to the current directory;
            its copy, .git included, is registered in the guest under the
            directory's own name. Every copy an earlier up recorded stays
            registered, so a stopped guest brought up with another DIR serves
            both (a running guest refuses up). A linked Git worktree is copied too, and its
            copy gets a repository of its own. With no artifacts installed it
            first runs `setup` for this release. --mem is the guest's memory in MiB (default
            2048) and --cpus its virtual CPUs (default 4). --config is the
            loom.toml to write (default ~/.loom/loom.toml). Each guest has its
            own NAME, so several can run at once.
            A guest that ran before keeps its root, the checkouts in it and its
            state disk, so `down` and `up` resume where it stopped. --fresh
            replaces all three. A guest an older loom made as an Erlang
            distribution peer is refused, naming `loom vm sync`, `loom vm rm`
            and `loom vm up`, which move its work to a new guest. A session on
            a guest runs no project hooks and no remote evolution:
            docs/architecture/microvm.md says why.
            --github chooses where loom-vm reads the token its credential proxy
            injects: gh (the default) runs `gh auth token`, env reads
            LOOM_VM_GITHUB_TOKEN, and off gives the guest no network beyond
            the --allow hosts. The guest holds only a placeholder, never the
            token. The choice is recorded and a later up with no --github
            keeps it; --fresh returns to gh.
            --workspace-mode chooses how the guest's executor serves its
            workspaces: shared (the default) runs every session in the guest's
            checkout, and worktree gives each session a Git worktree of it,
            which a seeded child (seed = workspace in a spawner) needs. The
            choice is written into the guest's loom.toml as mode = worktree
            and base = HEAD, recorded, and kept by a later up with no flag;
            --fresh returns to shared. It changes what `loom --vm` shows: each
            session works in a worktree, not in the checkout, and starts from
            HEAD, so commit first. up refuses worktree for a workspace that
            is not a Git checkout with a commit. Switching the mode of a
            resumed guest moves a reopened session between the checkout and
            a tree, so commit or run `loom vm sync` first.
            --allow HOST adds a host to the guest's egress allowlist, on top
            of the GitHub hosts, so a build can reach a package registry. HOST
            is a hostname or *.domain.tld; repeat the flag for more. The list
            is recorded and a later up with no --allow keeps it; --allow
            replaces it and --fresh clears it. An allowed host can receive
            anything a jailed call sends, and it is never given the GitHub
            token.
            --provision SCRIPT copies a script you wrote into the guest, which
            runs it once as root before the executor starts, with its output
            in loom-vm.log. A failing script fails up, and the next up runs it
            again. A resume skips a script that succeeded, and refuses a new
            one: add --fresh. Use --allow for the hosts it needs.
  ensure    Make the guest of one workspace ready, which is what `loom --vm`
            runs. The guest is named after DIR (default: the current
            directory): its last segment and six digits of its path, so every
            workspace has a guest of its own. A guest that already serves is
            left alone and the command ends at once. Otherwise it installs the
            microVM artifacts when they are missing or from another release,
            then boots the guest as up does, resuming one that ran before.
            --github, --allow, --workspace-mode and --config mean what they
            mean for up, and a resume keeps the access, hosts and workspace
            mode the guest was started with. A guest that already serves
            ignores --github, --allow and --workspace-mode, and says so. A
            guest whose root came from another release, whose executor
            is still booting, or that an older loom made as a distribution
            peer, is refused with the commands to run.
            Progress goes to standard error. The last line of standard output
            is `executor=NAME workspace=NAME`, the words `loom --executor E
            --workspace W` takes. It fails, leaving the guest up, when a
            running daemon cannot read the guest's row without a restart.
  down      Stop the guest. Its root, and the checkout inside it, stay on disk.
  status    Say whether the guest runs, which link it was made with, where it
            is reached and what it holds.
  logs      Print the last lines of the guest's console log, loom-vm.log:
            100, or --lines N, and at most the last 4 MiB of them. There is
            no follow mode.
  list      Print one line for each guest under the vm home: its name,
            whether it runs, the link it was made with (untrusted, or
            distribution for a guest an older loom made, which up refuses),
            and its workspaces.
  rm        Delete a stopped guest and undo its enrolment in loom.toml
            (--config PATH, default ~/.loom/loom.toml). For a guest on the
            untrusted link it removes [executors.NAME], and [executor_link]
            with the vm home's link credentials when no other untrusted guest
            remains. A guest an older loom made as a distribution peer is
            deleted and nothing else changes: rm prints what you remove by
            hand (the [distribution] table and [executors.NAME] row,
            ~/.erlang.cookie, the authority directory and the ledger revoke),
            and `loom vm up` refuses the name until the row is gone. Every
            other line of loom.toml is kept. A running guest is
            refused: run `loom vm down` first. Deleting a guest is permanent
            and work that is not pushed is lost, so without --yes it only lists
            the workspaces and the local branches that origin lacks.
  sync      Fetch a workspace copy's committed work into your own checkout as
            remote-tracking refs refs/remotes/vm/*, with no network and no
            daemon: `loom vm up` records which checkout each copy came from,
            and --checkout PATH names it (an older guest has no record). The
            guest's root is untrusted, so Git runs in your checkout and only
            reads the copy as a remote. Uncommitted edits are not fetched.
            --workspace NAME picks the copy when the guest holds several.
            It needs a Git with the 2024 upload-pack fix. --to-guest goes the
            other way: it
            bundles your checkout's local branches (not tags, remote-tracking
            refs or the stash) into
            /srv/host-refs/NAME.bundle in the guest and prints the jailed
            command that fetches them as refs/remotes/host/*.

The artifacts come from `~/.loom/vm/manifest.json` ($LOOM_VM_HOME overrides
~/.loom/vm), which `loom vm setup` writes. They must be built from the release
this loom is.

Example:
  loom vm up --workspace ~/src/proj
  loom --executor vm --workspace proj"
}

/// Establishes and coordinates executor usage operations for the TUI runtime.
fn executor_usage() -> String {
  "usage: loom executor release SESSION [--processes-gone] [--state-dir PATH]
       (also: loomd executor release)
       loom executor release --worktrees --config PATH [--state-dir PATH]
                             [--helper PATH] [--force-session SESSION]...

Release a scope on this machine's executor that the executor will not reopen by
itself. Run it on the executor, with the executor daemon stopped.

An executor refuses to attach a session to a scope that closed with unknown
cleanup, or that was left closing when the daemon ended mid-close, because it
cannot prove the scope's processes are gone. After the executor restarts, every
session that closes ends this way. `release` is the operator saying the
processes are gone: it closes the scope as retired and records that it did, in
the executor's ledger. The session's next open then reopens the scope at the
next incarnation.

SESSION is the orchestrator's session id, as the refused open names it.
--state-dir is the executor daemon's state directory (default ~/.loom), where
exec-ledger.db lives.

Check that nothing from the session still runs on this machine first. The
command refuses a scope that is open unless --processes-gone is given, and a
scope that is already closed cleanly.

--processes-gone releases a scope that is still open. It is the operator saying
two things: the executor is stopped, and the orchestrator that owned the session
no longer runs it, so no process of the session remains on this machine. Use it
for a scope left open after the orchestrator and the executor stopped together.
Do not use it while the session is live. The session's next open reopens the
scope at the next incarnation, as for any other release. A scope that holds a
worktree keeps its record and the tree stays on disk; the command names it, and
--worktrees below removes it.

While it runs it holds the state directory's daemon reservation, and it leaves
that record behind when it exits. A daemon started during the release is
refused and must be started again, and `loom` may report that the daemon is
still starting until the next daemon starts.

Example:
  loom executor release 7f3a9c1e --state-dir /var/lib/loom

With --worktrees, settle the Git worktrees this executor made for worktree
workspaces instead. Deleting a session never reaches the executor, so its tree
stays until it is removed here. A tree with no changes is removed and its branch
loom/<session> is kept; a tree with changes or on a detached HEAD is kept, and
--force-session SESSION removes the one named whatever it holds. Git runs in the
sandbox. --config is the executor's loom.toml, which names the workspaces, and
--helper names the sandbox helper when it is not the one beside loomd.
Branches are never deleted: prune the loom/ ones with Git.

Example:
  loom executor release --worktrees --config /etc/loom/loom.toml"
}

/// The arguments `loom` would hand to the server for a passthrough command,
/// or `None` when the command is the launcher's own. `loom ext` and
/// `loom distribution` (with its `dist` shorthand), `loom executor` and
/// `loom vm` are passthroughs, and the
/// server sees the subcommand spelled the way it spells it.
///
/// ## Examples
///
/// ```gleam
/// assert tui.server_arguments(["dist", "init"]) == Some(["distribution", "init"])
/// ```
@internal
pub fn server_arguments(arguments: List(String)) -> Option(List(String)) {
  case parse_launch(arguments) {
    Forward(verb:, arguments:) -> Some([verb, ..arguments])
    _other -> None
  }
}

/// Establishes and coordinates forward distribution operations for the TUI runtime.
fn forward_distribution(arguments: List(String)) -> Launch {
  let has = fn(rest, flag) { list.contains(rest, flag) }

  // Handle forward distribution branch dispatch.
  case arguments {
    ["provision", ..rest] ->
      case
        has(rest, "--static")
        || has(rest, "--passphrase-file")
        || has(rest, "--drop-authority")
        || has(rest, "--help")
        || has(rest, "-h")
      {
        True -> Forward(verb: "distribution", arguments:)
        False ->
          Invalid(
            "distribution provision needs --passphrase-file PATH, "
            <> "--drop-authority or --static here; the passphrase prompt works "
            <> "only when run as `loomd distribution provision`",
          )
      }
    [verb, ..rest]
      if verb == "enroll"
      || verb == "revoke"
      || verb == "renew"
      || verb == "attach-file"
    ->
      case
        has(rest, "--passphrase-file") || has(rest, "--help") || has(rest, "-h")
      {
        True -> Forward(verb: "distribution", arguments:)
        False ->
          Invalid(
            "distribution "
            <> verb
            <> " needs --passphrase-file PATH here; the passphrase prompt "
            <> "works only when run as `loomd distribution "
            <> verb
            <> "`",
          )
      }
    _other -> Forward(verb: "distribution", arguments:)
  }
}

/// Establishes and coordinates parse replay operations for the TUI runtime.
fn parse_replay(arguments: List(String)) -> Launch {
  case arguments {
    [] -> Invalid("replay needs a recording path\n" <> launch_usage())
    [path, ..options] ->
      case
        parse_replay_options(
          options,
          ReplayOptions(
            frames: LastFrame,
            width: 80,
            height: 24,
            colour: FollowTerminal,
          ),
        )
      {
        Ok(ReplayOptions(frames:, width:, height:, colour:)) ->
          Replay(
            path:,
            frames:,
            size: backend.TerminalSize(width:, height:),
            colour:,
          )
        Error(reason) -> Invalid(reason <> "\n" <> launch_usage())
      }
  }
}

/// Establishes and coordinates parse replay options operations for the TUI runtime.
fn parse_replay_options(
  arguments: List(String),
  options: ReplayOptions,
) -> Result(ReplayOptions, String) {
  // Handle parse replay options branch dispatch.
  case arguments {
    [] -> Ok(options)
    ["--all", ..rest] ->
      parse_replay_options(rest, ReplayOptions(..options, frames: AllFrames))
    ["--plain", ..rest] ->
      parse_replay_options(rest, ReplayOptions(..options, colour: PlainText))
    [flag] -> Error("missing value for " <> flag)
    [flag, value, ..rest] -> {
      use options <- result.try(replay_option(options, flag, value))
      parse_replay_options(rest, options)
    }
  }
}

/// Establishes and coordinates replay option operations for the TUI runtime.
fn replay_option(
  options: ReplayOptions,
  flag: String,
  value: String,
) -> Result(ReplayOptions, String) {
  use number <- result.try(
    int.parse(value)
    |> result.map_error(fn(_) {
      flag <> " needs a number, not \"" <> value <> "\""
    }),
  )

  // Each range is checked where the flag is read. `list.drop` treats a
  // negative count as none, so a negative `--at` would print the first
  // frame rather than the worded error its own arm promises, and a screen
  // of no cells renders nothing to compare.
  case flag {
    "--at" ->
      case number >= 0 {
        True -> Ok(ReplayOptions(..options, frames: FrameAt(index: number)))
        False -> Error("--at cannot be negative, got " <> value)
      }
    "--width" ->
      case number > 0 {
        True -> Ok(ReplayOptions(..options, width: number))
        False -> Error("--width needs at least one cell, got " <> value)
      }
    "--height" ->
      case number > 0 {
        True -> Ok(ReplayOptions(..options, height: number))
        False -> Error("--height needs at least one cell, got " <> value)
      }
    _ -> Error("unknown replay option " <> flag)
  }
}

/// Establishes and coordinates replay operations for the TUI runtime.
fn replay(
  path: String,
  frames: FrameSelection,
  size: backend.TerminalSize,
  colour: Colour,
) -> Nil {
  // Handle replay branch dispatch.
  case replay_recording(path, size) {
    Ok(rendered) -> print_frames(rendered, frames, frame_printer(colour))
    Error(reason) -> {
      io.println_error("loom replay: " <> reason)
      ffi_terminal.halt(1)
      Nil
    }
  }
}

/// Establishes and coordinates replay recording operations for the TUI runtime.
fn replay_recording(
  path: String,
  size: backend.TerminalSize,
) -> Result(List(buffer.Buffer), String) {
  use moments <- result.try(recording.decode_file(path))
  replay_steps(recording.to_steps(moments), size)
}

/// Runs a decoded recording through the real loop and returns its frames.
///
/// The starting workspace is a fixed placeholder rather than the current
/// directory: a recording carries no workspace, and a replay whose footer
/// changed with the shell it was run from would be a poor golden file and
/// a confusing answer.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(frames) =
///   tui.replay_steps(steps, backend.TerminalSize(width: 80, height: 24))
/// ```
@internal
pub fn replay_steps(
  steps: List(virtual_backend.Step),
  size: backend.TerminalSize,
) -> Result(List(buffer.Buffer), String) {
  let inbox = connection.new_inbox()
  let model = {
    let fresh =
      new_model(inbox, workspace.Context(path: "replay", branch: None))
    Model(
      ..fresh,
      shared: Shared(
        ..fresh.shared,
        peer: Replaying,
        transcript: [],
        // The demo catalogue goes with the demo peer. `connect_remote`
        // empties it for the same reason: a client shows the models the
        // server named, and a replay whose recording never carried a
        // catalogue snapshot must show the empty selector the live client
        // showed, not four invented entries.
        models: [],
        skills: [],
        session: "replay",
        strands: [],
        reviewer_rows: [],
        notice: "replaying",
      ),
    )
  }
  use run <- result.try(run_script(
    model,
    virtual_backend.script(size, steps, inbox)
      |> virtual_backend.with_attempts(buffered.sender(
        model.shared.replay_inbox,
      )),
  ))

  // Handle replay steps branch dispatch.
  case run.final.shared.replay_error {
    None -> Ok(run.frames)
    Some(reason) -> Error(reason)
  }
}

// The terminal question is asked once, before any frame is printed, so an
// `--all` run cannot switch rendering partway through. Standard input is
// part of the check because the one probe the launcher already has asks
// about both ends; a replay whose input is redirected prints plain text,
// which costs a person nothing they asked for.
fn frame_printer(colour: Colour) -> fn(buffer.Buffer) -> String {
  case colour, ffi_terminal.require_terminal() {
    FollowTerminal, Ok(Nil) -> frame.buffer_to_styled
    FollowTerminal, Error(_) | PlainText, _ -> frame.buffer_to_text
  }
}

/// Establishes and coordinates print frames operations for the TUI runtime.
fn print_frames(
  frames: List(buffer.Buffer),
  selection: FrameSelection,
  render: fn(buffer.Buffer) -> String,
) -> Nil {
  case selection {
    AllFrames ->
      list.index_fold(frames, Nil, fn(_acc, drawn, index) {
        io.println(frame_separator(index))
        io.println(render(drawn))
      })

    // A missing frame is a real failure rather than an empty print: it
    // means the recording had fewer events than the caller believed.
    LastFrame ->
      print_one(list.last(frames), "the recording drew no frames", render)
    FrameAt(index:) ->
      print_one(
        list.drop(frames, index) |> list.first,
        "the recording has no frame " <> int.to_string(index),
        render,
      )
  }
}

/// Establishes and coordinates print one operations for the TUI runtime.
fn print_one(
  frame_result: Result(buffer.Buffer, Nil),
  missing: String,
  render: fn(buffer.Buffer) -> String,
) -> Nil {
  // Handle print one branch dispatch.
  case frame_result {
    Ok(drawn) -> io.println(render(drawn))
    Error(Nil) -> {
      io.println_error("loom replay: " <> missing)
      ffi_terminal.halt(1)
      Nil
    }
  }
}

fn frame_separator(index: Int) -> String {
  string.repeat("\u{2500}", 8) <> " frame " <> int.to_string(index) <> " "
}

/// Attaches a model through the same handshake as an interactive launch.
///
/// The caller owns the model's inbox and must run the terminal loop in
/// that process. Tests use this seam so their initial subscriptions cannot
/// drift from the subscriptions a shipped client sends.
///
/// ## Examples
///
/// ```gleam
/// let inbox = buffered.sender(model.inbox)
/// let attached = tui.connect_remote(model, inbox, address, session, token)
/// ```
@internal
pub fn connect_remote(
  base: Model,
  inbox: Subject(connection_event.Message),
  address: String,
  session: String,
  token: String,
) -> Model {
  let base =
    live_base(
      Model(..base, shared: shared_set.inbox(base.shared, buffered.new(inbox))),
    )
  let connected = {
    use address <- result.try(daemon_selection.control_address(address))
    use control <- result.try(
      daemon.connect(address, token, process.self(), 5000)
      |> result.map_error(daemon_selection.failure),
    )
    daemon_selection.host(control, address, token)
  }

  // Handle connect remote branch dispatch.
  case connected {
    Error(reason) -> tui_model.append_error(base, reason)
    Ok(host) -> {
      let model = runtime.adopt_control(base, host)

      // The first request starts before the loop does, as it did when the
      // reducer started jobs itself: the flush performs the `StartJob` the
      // catalogue load queued rather than leaving it for the first event.
      case session {
        "" -> session_control.load_catalogue(model, "", None)
        id -> session_control.begin_open(model, id)
      }
      |> runtime.flush
    }
  }
}

/// Establishes and coordinates live base operations for the TUI runtime.
fn live_base(base: Model) -> Model {
  Model(
    ..base,
    shared: base.shared
      |> shared_set.peer(Disconnected)
      |> shared_set.session("")
      |> shared_set.models([])
      |> shared_set.skills([])
      |> shared_set.strands([])
      |> shared_set.records([])
      |> shared_set.streams([])
      |> shared_set.tool_tails([])
      |> shared_set.transcript([])
      |> shared_set.current_model("unconfigured")
      |> shared_set.reviewer_rows([])
      |> shared_set.advisor_history(advisor_history.Board(
        items: [],
        unloaded: None,
      ))
      |> shared_set.notice("select a saved session or create one"),
  )
}

/// Where a local launch lands once it has the daemon's control connection.
@internal
pub type Landing {
  /// Create a session for the launch's workspace and open it. What a plain
  /// `loom` does.
  ToNewSession

  /// Show the session picker (`--resume` with no id).
  ToPicker

  /// Open one existing session (`--session <id>` or `--resume <id>`).
  ToSession(id: String)

  /// Keep the project board open (`loom project board --watch`).
  ToProjectBoard
}

/// Starts or finds the daemon for a local launch and attaches to it, landing
/// on `landing`. A daemon that cannot be started leaves the transcript with
/// the reason.
fn local_launch(
  base: Model,
  options: bootstrap.Options,
  landing: Landing,
) -> Model {
  // The footer names the workspace the session was launched for, which
  // is only the current directory when no `--workspace` was given; a
  // later `/sessions` switch derives it the same way from its choice.
  let local =
    Model(
      ..base,
      view: base.view
        |> view_set.local_options(Some(options))
        |> view_set.workspace(case options.placement, options.workspace {
          // A registered name is no directory here, so it is never probed
          // for a repository: the footer shows the name as given.
          placement.OnExecutor(workspace: name, ..), _
          | placement.InPool(workspace: name, ..), _
          -> workspace.Context(path: name, branch: None)
          placement.OnThisHost, "" | placement.InWorktree(..), "" ->
            base.view.workspace
          placement.OnThisHost, path | placement.InWorktree(..), path ->
            workspace.discover_from(path)
        }),
    )

  // Handle interactive branch dispatch.
  case bootstrap.resolve_daemon(options, process.self(), 90_000) {
    Error(reason) ->
      tui_model.append_error(
        Model(
          ..local,
          shared: local.shared
            |> shared_set.peer(Disconnected)
            |> shared_set.notice("daemon startup failed"),
        ),
        reason,
      )
    Ok(connected) ->
      attach_landing(
        local,
        connected.control,
        endpoint.address(connected.record),
        connected.paths.token,
        landing,
        fn(host) { offer_project(host, options, local, landing) },
      )
  }
}

/// Offers to make the launch's repository a project, on the ordinary terminal
/// before the screen is drawn. Only a launch that lands on the catalogue of a
/// directory on this machine is asked: `--session` opens something that
/// already exists, `project board --watch` is about a project already, and an
/// executor's workspace is a name with no directory here to look at.
///
/// The offer has a connection of its own. A request that times out closes the
/// connection it was sent on, and the launch goes on to use `host`.
///
/// What the offer did is printed and waits for Enter, because the alternate
/// screen that follows would cover it at once.
fn offer_project(
  host: daemon_selection.Host,
  options: bootstrap.Options,
  local: Model,
  landing: Landing,
) -> Nil {
  let state = bootstrap.state_directory(options.state_directory)

  // With no state directory a no could not be remembered, so nothing is asked.
  let outcome = case landing, options.placement, state {
    ToNewSession, placement.OnThisHost, Ok(root)
    | ToNewSession, placement.InWorktree(..), Ok(root)
    | ToPicker, placement.OnThisHost, Ok(root)
    | ToPicker, placement.InWorktree(..), Ok(root)
    ->
      case daemon_selection.reconnect(host, process.self()) {
        Error(_) -> project_offer.NotOffered
        Ok(owned) -> {
          let outcome =
            project_offer.offer(offer_setting(
              owned,
              local.view.workspace.path,
              root,
              non_empty(options.profile),
            ))
          daemon.close(daemon_selection.control(owned))
          outcome
        }
      }
    ToNewSession, _, _
    | ToPicker, _, _
    | ToSession(..), _, _
    | ToProjectBoard, _, _
    -> project_offer.NotOffered
  }

  // The reply to the pause is not a choice, so any line opens loom.
  case outcome, project_offer.report(outcome) {
    project_offer.InputEnded, _ -> input_ended()
    _, None -> Nil
    _, Some(words) -> {
      io.println(words)

      // A line opens loom, and the end of input leaves it.
      case ffi_terminal.read_console_reply("Press Enter to open loom. ") {
        Ok(_) -> Nil
        Error(_) -> input_ended()
      }
    }
  }
}

/// What the offer needs, over the connection it was given. A launch that names
/// a `--model-profile` offers a project on it, as `loom project init` with the
/// same flag would make.
fn offer_setting(
  host: daemon_selection.Host,
  directory: String,
  state: String,
  profile: Option(String),
) -> project_offer.Setting {
  project_offer.Setting(
    directory:,
    home: host_bootstrap.getenv("HOME") |> option.from_result,
    memory: project_offer.memory_path(state),
    request: fn(name, fields) { project_request(host, name, fields) },
    ask: ffi_terminal.read_console_reply,
    create: fn(repository) {
      init_project(host, repository, None, None, profile)
    },
  )
}

/// Leaves, as Ctrl-D at a prompt asks. The runtime's terminal reader has
/// stopped with the input, and entering raw mode without it crashes the VM.
fn input_ended() -> Nil {
  io.println("")
  ffi_terminal.halt(0)
}

/// Attaches a local launch to the daemon it resolved, opening `selected` when
/// one was named and the picker otherwise.
///
/// This is the path `loom --session <id>` and `loom --resume` take; a plain
/// `loom` lands on a new session instead. It reads the owner
/// credential, adopts the control connection, and opens the chosen session
/// through `session_control.open_chosen`, which says when `--model-profile`
/// was ignored because the session already existed.
///
/// ## Examples
///
/// ```gleam
/// let attached = tui.attach_daemon(model, control, Ok(address), token_path, "")
/// ```
@internal
pub fn attach_daemon(
  base: Model,
  control: daemon.Connection,
  address: Result(String, String),
  token_path: String,
  selected: String,
) -> Model {
  attach_landing(
    base,
    control,
    address,
    token_path,
    case selected {
      "" -> ToPicker
      id -> ToSession(id)
    },
    fn(_host) { Nil },
  )
}

/// Adopts the daemon's control connection and lands on `landing`. `before`
/// runs once the daemon can be asked things and before the first request of
/// the landing starts, so whatever it changes is in the first page read.
fn attach_landing(
  base: Model,
  control: daemon.Connection,
  address: Result(String, String),
  token_path: String,
  landing: Landing,
  before: fn(daemon_selection.Host) -> Nil,
) -> Model {
  let host = {
    use address <- result.try(address)
    use bytes <- result.try(host_bootstrap.read_private_bounded(token_path, 65))
    use token <- result.try(
      bit_array.to_string(bytes)
      |> result.replace_error("invalid owner credential encoding"),
    )
    daemon_selection.host(control, address, string.trim(token))
  }
  let base = live_base(base)

  // Handle attach daemon branch dispatch.
  case host {
    Error(reason) -> {
      daemon.close(control)
      tui_model.append_error(base, reason)
    }
    Ok(host) -> {
      before(host)
      let model = runtime.adopt_control(base, host)
      let model =
        Model(
          ..model,
          shared: shared_set.transcript(model.shared, model.shared.build_notice),
        )

      // Flushed for the reason `connect_remote` gives: the first request
      // starts at launch rather than at the loop's first event.
      case landing {
        ToNewSession -> session_control.create_session(model)
        ToPicker -> session_control.load_catalogue(model, "", None)
        ToSession(id) -> session_control.open_chosen(model, id)
        ToProjectBoard -> project_control.open(model)
      }
      |> runtime.flush
    }
  }
}

/// Applies one terminal event and performs the effects it decided on.
///
/// This is the function etui and the virtual backend call:
/// `runtime.message`, which translates the event into the client's own
/// message and reads the clocks and any pasted file into it,
/// `runtime.receive`, which moves the waiting traffic and job replies into
/// the model, then `step`, then `runtime.settle`, which performs what the
/// step returned and stores the job table it leaves. Everything that
/// inspects a transition without acting on it calls `step` instead.
///
/// ## Examples
///
/// ```gleam
/// let next = tui.update(backend.Tick, model)
/// ```
@internal
pub fn update(event: backend.InputEvent, model: Model) -> Model {
  runtime.settle(step(runtime.message(event, model), runtime.receive(model)))
}

/// Applies one message and returns the effects it decided on, without
/// performing them.
///
/// The reducer queues its I/O as `effect.Effect` values rather than doing
/// it, and this collects them, together with whatever was still queued
/// from a caller that drove a reducer outside the loop. The returned model
/// has an empty outbox. Recording appends are effects like the rest: the
/// input's own line comes first in the list, and every line it caused
/// follows in the order it was decided. The control, reconnect, activity,
/// attachment and configuration jobs are started and cancelled by
/// `StartJob` and `CancelJob` effects.
///
/// The step reads no file. A pasted image is read by `runtime.message`
/// when it builds the message, and the step attaches what that read found,
/// so a test that builds a `msg.Pasted` itself chooses what the read found.
///
/// The step reads the connection, replay and attachment inboxes, and every
/// job's messages, only through what `runtime.receive` put in the model, so
/// a test that calls `step` directly and wants it to see queued traffic
/// receives first, or hands it a job message with `runtime.hold`.
///
/// The step reads no clock. It applies an input's event at the input's
/// stamp, which it stores as `Model.stamp` before any reducer runs; a test
/// that builds a message chooses the time with it.
///
/// Traffic the host received arrives as `msg.Arrived`, which the step only
/// admits (`admission.admit`): each message goes into the buffer or slot
/// that waits for it, nothing is reduced, and no effect is returned. The
/// drains still run at a tick or a key, in their fixed order, so Escape
/// still acts before any traffic is reduced. A reply dropped at admission
/// that holds a socket or a control connection queues its release, which
/// the next input's step returns, as `runtime.hold` did in phase 2.
///
/// ## Examples
///
/// ```gleam
/// let #(next, effects) =
///   tui.step(
///     msg.Input(
///       model.shared.stamp,
///       model.view.wall_ms,
///       msg.KeyPressed("enter", keys.Enter),
///     ),
///     model,
///   )
/// ```
@internal
pub fn step(message: msg.Msg, model: Model) -> #(Model, List(effect.Effect)) {
  case message {
    msg.Input(at:, wall_ms:, event:) -> reduce(at, wall_ms, event, model)
    msg.Arrived(arrivals:) -> #(admission.admit(model, arrivals), [])
  }
}

/// Establishes and coordinates reduce operations for the TUI runtime.
fn reduce(
  at: session_msg.Stamp,
  wall_ms: Int,
  event: msg.Event,
  model: Model,
) -> #(Model, List(effect.Effect)) {
  let model = tui_model.start_step(model, at, wall_ms, event)
  let updated = apply_input(event, model)
  runtime.take(settle_update(event, model, updated))
}

/// Establishes and coordinates apply input operations for the TUI runtime.
fn apply_input(event: msg.Event, model: Model) -> Model {
  case event {
    // A selection is screen cells over a layout the resize just replaced,
    // so it goes with the old layout rather than surviving as a highlight
    // over whatever now occupies those cells.
    msg.Resized(width:, height:) ->
      Model(
        ..model,
        view: model.view
          |> view_set.width(width)
          |> view_set.height(height)
          |> view_set.selection(None)
          |> view_set.selection_gutters([])
          |> view_set.caches(
            tui_model.Caches(..model.view.caches, selection_frame: None),
          ),
      )
      |> image_plan.resized
      |> submit.hand_off_sheet
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame
    msg.Ticked -> tick.update_tick(model)

    // A keyboard burst can arrive before an idle tick even when the final
    // server reply is already queued. Apply bounded ready progress before
    // interpreting the action, without starting another periodic capture.
    msg.KeyPressed(key:, ..) ->
      interaction.update_ready_key(key, model)
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame
    msg.Pasted(text:, image:) ->
      interaction.handle_paste(interaction.clear_selection(model), text, image)
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame

    // A wheel flick delivers notches faster than any poll timeout, so no
    // tick arrives until the hand pauses. Draining here, as a key does,
    // keeps the history page this gesture asked for from waiting on that
    // pause and then landing with every capture queued behind it.
    msg.Scrolled(x:, y:, direction:) ->
      inbound.drain_connection(model, tui_model.connection_batch)
      |> interaction.clear_selection
      |> interaction.scroll_at(geometry.Position(x, y), case direction {
        recording.ScrollUp -> Older
        recording.ScrollDown -> Newer
      })
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame

    // The left button is the selection button, as in every terminal. The
    // other two are listed so a new etui button is a compile error here.
    msg.Pressed(x:, y:, button: backend.MouseLeft) ->
      interaction.begin_selection(model, geometry.Position(x, y))
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame

    // A held drag is the other gesture that outruns the poll timeout, for as
    // long as the button is down. The selection reads the frame it began
    // on, so the traffic applied here cannot move the cells under it.
    msg.Dragged(x:, y:, button: backend.MouseLeft) ->
      inbound.drain_connection(model, tui_model.connection_batch)
      |> interaction.extend_selection(geometry.Position(x, y))
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame
    msg.Released(x:, y:, button: backend.MouseLeft) ->
      interaction.finish_selection(model, geometry.Position(x, y))
      |> tui_model.mark_activity
      |> tui_model.invalidate_frame
    msg.Pressed(button: backend.MouseMiddle, ..)
    | msg.Pressed(button: backend.MouseRight, ..)
    | msg.Dragged(button: backend.MouseMiddle, ..)
    | msg.Dragged(button: backend.MouseRight, ..)
    | msg.Released(button: backend.MouseMiddle, ..)
    | msg.Released(button: backend.MouseRight, ..)
    | msg.Moved(..) -> model
  }
}

/// Establishes and coordinates settle update operations for the TUI runtime.
fn settle_update(event: msg.Event, model: Model, updated: Model) -> Model {
  // Handle settle update branch dispatch.
  let updated = case !layout.diff_shown(model) && layout.diff_shown(updated) {
    True -> inbound.request_visible_worktree(updated)
    False -> updated
  }

  // The shared step's own settle: the context, pending-nudge and goal
  // edges, which compare the session state alone.
  let updated =
    tui_model.run_shared(updated, session_step.settle(model.shared, _))

  let published = tick.publish_herdr(updated)

  // The snap runs after the projection, because a gesture closes the
  // backlog against the row count this event produced rather than the one
  // the previous frame was built from.
  let settled =
    projection.refresh_render_cache(model, published)
    |> interaction.request_history_for_view
    |> snap_viewport_for(event)
  tick.refresh_frame_cache(
    settled,
    pacing.frame_boundary(
      event,
      pacing.tick_traffic(
        before: model.shared.render_revision,
        after: settled.shared.render_revision,
      ),
    ),
  )
  |> image_plan.settle
  |> layout_save.settle
}

/// Establishes and coordinates snap viewport for operations for the TUI runtime.
fn snap_viewport_for(model: Model, event: msg.Event) -> Model {
  case pacing.viewport_address(event) {
    pacing.AddressesElsewhere -> model
    pacing.AddressesTranscript ->
      Model(
        ..model,
        view: view_set.revealed_rows(model.view, model.view.rendered_row_count),
      )
  }
}

/// The text `loom run --help` prints and a refused `run` appends.
fn run_usage() -> String {
  "usage: loom run -p <prompt> [--workspace <dir>] [--model <name>]\n"
  <> "                [--config <loom.toml>] [--model-profile <name>]\n"
  <> "                [--server <path>] [--state-dir <path>]\n"
  <> "                [--timeout <seconds>] [--keep] [--json]\n"
  <> "                [--worktree [--base <ref>]]\n"
  <> "                [--vm [--github gh|env|off] [--allow <host>]...]\n\n"
  <> "Creates a session, sends the prompt once, waits for the run to end and\n"
  <> "prints one JSON object on standard output: session_id, session_db (when\n"
  <> "the file is found), state_dir, outcome (completed, failed, aborted or\n"
  <> "timeout), turns, usage, elapsed_ms, jail (posture enforced, degraded or\n"
  <> "unverified, from the sandbox helper's self-test) and model. The session\n"
  <> "is stopped at exit unless --keep. --timeout defaults to 3600 seconds;\n"
  <> "--json is accepted and changes nothing, the output is always JSON.\n"
  <> "--worktree creates the session in its own Git worktree of the\n"
  <> "workspace directory, on a branch loom/<session id> that starts from\n"
  <> "--base (default HEAD), so the run's changes stay out of the directory.\n"
  <> "The tree is removed when the session stops clean and kept when it holds\n"
  <> "changes; the branch always stays. It cannot be combined with --vm.\n"
  <> "--vm first makes the microVM guest of the workspace ready, as\n"
  <> "`loom vm ensure` does, and creates the session with its tools in the\n"
  <> "guest; --workspace is then the directory the guest serves, itself and\n"
  <> "not the repository around it. --github and --allow go to ensure and\n"
  <> "are ignored while the guest serves. Progress goes to standard error.\n"
  <> "--timeout does not bound ensure, which may install artifacts and boot.\n"
  <> "A guest that cannot be made ready exits 1, and the jail is reported\n"
  <> "unverified, since the tools ran in the guest.\n\n"
  <> "exit status: 0 completed, 1 the run failed or was aborted, 2 bad\n"
  <> "arguments, 3 no daemon could be reached or started, 124 timeout.\n"
}

/// Classifies the words after `loom run` the way the launcher does, answering
/// the parsed request or the refusal. It is the test seam for the routing
/// (`run` in first position, and daemon options written before it).
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(request) = tui.launch_run(["run", "-p", "hi"])
/// assert request.prompt == "hi"
/// ```
@internal
pub fn launch_run(arguments: List(String)) -> Result(run.Request, String) {
  case parse_launch(arguments) {
    Run(request:) -> Ok(request)
    RunRefused(reason:) -> Error(reason)
    _other -> Error("not a run launch")
  }
}

/// Classifies the words after `loom acp` the way the launcher does, answering
/// the parsed config or the refusal. It is the test seam for the routing
/// (`acp` in first position, and daemon options written before it).
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(config) = tui.launch_acp(["acp", "--workspace-root", "/w"])
/// assert config.roots == ["/w"]
/// ```
@internal
pub fn launch_acp(
  arguments: List(String),
) -> Result(acp_server.Config, String) {
  case parse_launch(arguments) {
    Acp(config:) -> Ok(config)
    AcpRefused(reason:) -> Error(reason)
    _other -> Error("not an acp launch")
  }
}

// Runs the command and leaves with its verdict as the exit status.
fn finish_run(request: run.Request) -> Nil {
  ffi_terminal.halt(run.execute(request))
  Nil
}

// Serves the Agent Client Protocol until the client closes standard input.
fn finish_acp(config: acp_server.Config) -> Nil {
  ffi_terminal.halt(acp_server.serve(config, acp_server.stdio()))
  Nil
}

fn refuse_acp(reason: String) -> Nil {
  io.println_error("loom: " <> reason)
  ffi_terminal.halt(acp_server.exit_bad_arguments)
  Nil
}

fn refuse_run(reason: String) -> Nil {
  io.println_error("loom: " <> reason)
  ffi_terminal.halt(run.exit_bad_arguments)
  Nil
}
