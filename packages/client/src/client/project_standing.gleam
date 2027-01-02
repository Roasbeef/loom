//// What a session is to project mode, as a type every deciding site matches
//// on (`docs/design-notes/project-mode.md`, "The typed standing").
////
//// A catalogue row that marks a session becomes a hidden session kind when it
//// is consulted through scattered checks. The catalogue answers one question,
//// `catalogue.project_standing`, and this module lifts the answer into a
//// `Standing` with a case for each way a session can relate to a project. A
//// site that moves, sweeps, reopens, archives or changes the tools of a
//// session matches on `Standing` with no catch-all arm, so a further standing
//// fails to compile at every site that has to decide about it.
////
//// The type is named apart from `spawners.Standing` and
//// `session_directory.Standing`, which describe delegates and spawners. It
//// does not replace them and carries no delegate case.

import client/project_jail.{type Jail}
import client/project_lookup_tools.{type Desk}
import client/project_routines.{type Agents}
import client/project_scan
import client/routine_script.{type Script}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import storage/catalogue
import tools/agent
import tools/attention as attention_tools
import tools/codemode
import tools/history
import tools/project as project_tools
import tools/project_files
import tools/tool.{type Tool, Tool}

/// A session's part in project mode.
pub type Standing {
  /// The session belongs to no project and behaves as it always has.
  Ordinary

  /// The session is the router of a project.
  Router(
    /// The project's identity.
    project: String,
  )

  /// The session is the worker of one assignment of a ticket.
  Worker(
    /// The project's identity.
    project: String,
    /// The ticket.
    ticket: String,
    /// Which assignment of the ticket this session serves.
    seq: Int,
  )

  /// The session runs the program of a code routine (protocol-change/161).
  Routine(
    /// The project's identity.
    project: String,
    /// The routine.
    routine: String,
  )

  /// An ordinary session the owner put in a project (protocol-change/138). It
  /// works as any ordinary session does and carries the project's instructions.
  Member(
    /// The project's identity.
    project: String,
  )
}

/// A session's standing together with the tool seam it was built with, which
/// the session builder reads to shape the registry, the prompt and the model.
pub type Seat {
  Seat(
    /// What the session is to its project.
    standing: Standing,
    /// The host half of the project tools, filled for this session. A routine's
    /// session is given none of those tools, so nothing in it calls this.
    seam: project_tools.Projects,
    /// Where a worker's commit scanner sends what it finds. A router has no
    /// log for the project to read, so it has none.
    feed: Option(project_scan.Feed),
    /// What a router tells its project each time one of its runs ends, so the
    /// project can end the router's turn at once instead of at the deadline.
    /// A worker's runs say nothing to the project this way: its reports and the
    /// scan of its log do. A routine's session tells it too, so that the project
    /// closes the session.
    run_ended: Option(fn() -> Nil),
    /// The owner's workspace the project is bound to. A worker's own workspace
    /// is a clone the host made, which carries none of the owner's untracked
    /// build output, so what a session looks for beside its workspace it looks
    /// for beside this one.
    workspace: String,
    /// What the worker's Mandate lets its jail do, derived from the ledger
    /// each time the session is built. A router and an ordinary session have
    /// none.
    jail: Option(Jail),
    /// What a routine's session runs in place of a model. Every other session
    /// has none.
    script: Option(Script),
    /// What a router may look up at the owner's MCP servers. Every other session
    /// has an empty one.
    lookups: Desk,
  )
}

/// How a session may be asked to leave its place.
pub type Mobility {
  /// The session may move or be archived as any other.
  Free

  /// The session holds a place for a live project, and the reason says so.
  Held(
    /// Worded for the person who asked.
    reason: String,
  )
}

/// What a routine's binding has where a worker's has its ticket. The catalogue
/// has one table for the sessions a project made, and no ticket's id has a slash.
const routine_prefix = "routine/"

/// The word a routine's session is bound under in the catalogue.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.routine_binding("c-9") == "routine/c-9"
/// ```
pub fn routine_binding(routine: String) -> String {
  routine_prefix <> routine
}

/// Lifts the catalogue's answer. A binding with a routine's prefix is a
/// routine's, and any other is a worker's.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.from_catalogue(catalogue.NotProject)
///   == project_standing.Ordinary
/// ```
pub fn from_catalogue(found: catalogue.ProjectStanding) -> Standing {
  case found {
    catalogue.NotProject -> Ordinary
    catalogue.RouterOf(project:) -> Router(project:)
    catalogue.WorkerOf(project:, ticket:, seq:) ->
      case string.starts_with(ticket, routine_prefix) {
        True ->
          Routine(
            project:,
            routine: string.drop_start(ticket, string.length(routine_prefix)),
          )
        False -> Worker(project:, ticket:, seq:)
      }
    catalogue.MemberOf(project:) -> Member(project:)
  }
}

/// Whether the session may move or be archived while its project lives. A
/// router and a worker hold their places: the router is the project's
/// resident, a worker's worktree and assignment are bound to this machine, and
/// so is a routine's directory. A member holds no place, so it is as free as an ordinary session.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.mobility(project_standing.Ordinary)
///   == project_standing.Free
/// ```
pub fn mobility(standing: Standing) -> Mobility {
  case standing {
    Ordinary | Member(..) -> Free
    Router(project:) ->
      Held("this session is the router of project " <> project)
    Worker(project:, ticket:, seq:) ->
      Held(
        "this session works ticket "
        <> ticket
        <> " (assignment "
        <> int.to_string(seq)
        <> ") of project "
        <> project,
      )
    Routine(project:, routine:) ->
      Held("this session runs routine " <> routine <> " of project " <> project)
  }
}

/// The project a standing belongs to, or `None` for an ordinary session.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.project_of(project_standing.Router("p")) == Some("p")
/// ```
pub fn project_of(standing: Standing) -> Option(String) {
  case standing {
    Ordinary -> None
    Router(project:)
    | Worker(project:, ..)
    | Routine(project:, ..)
    | Member(project:) -> Some(project)
  }
}

/// The built-in tools a router reads the project's code with, sorted. A helper
/// it starts holds these and nothing else. Neither writes, and `grep` runs with
/// no network.
pub const reading_tools = ["fs_read", "grep"]

/// The built-in tools a router starts and joins its helpers with.
const helper_tools = [agent.spawn_tool_name, agent.wait_tool_name]

/// The built-in tool a router finds its earlier turns with, after a compaction
/// took them out of its context. `serve` narrows it to the router's own session.
const recall_tools = [history.tool_name]

/// The most helpers a router runs at once. They answer questions for one
/// decision, so a few are enough, and each is a model run the owner pays for.
pub const router_helpers = 4

/// The built-in tools a router keeps from its session's registry, beside the
/// ones the project gives it (`project_tools.router_tools`).
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.router_builtins()
///   == ["fs_read", "grep", "agent_spawn", "agent_wait", "history_search"]
/// ```
pub fn router_builtins() -> List(String) {
  list.flatten([reading_tools, helper_tools, recall_tools])
}

/// The built-ins as a router's prompt lists them. Their own sentences send the
/// reader to `code_mode` and `bash`, which a router has not got, and the pack's
/// `tool_discipline` section says what they are for.
///
/// ## Examples
///
/// ```gleam
/// // project_standing.unsaid([fs.read_tool()])
/// ```
pub fn unsaid(tools: List(Tool)) -> List(Tool) {
  list.map(tools, fn(each) { Tool(..each, prompt_snippet: None) })
}

/// The router's tools that a helper never holds. A helper reads for the router
/// and reports to it: it routes nothing, says nothing to anybody, and starts no
/// helper of its own.
///
/// ## Examples
///
/// ```gleam
/// assert list.contains(project_standing.withheld_from_helpers(), "route")
/// ```
pub fn withheld_from_helpers() -> List(String) {
  list.flatten([
    project_tools.router_tool_names,
    project_files.reading_names,
    helper_tools,
    recall_tools,
    [attention_tools.machine_name],
  ])
}

/// The tools a session of this standing may never exceed, or `Error` for no
/// ceiling. A router holds its project tools, the built-ins it reads the code
/// and its own past with, and `request_machine`, which is registered only on a
/// daemon with a second machine to give. It has no `bash`, no tool that writes and no `code_mode`,
/// because `codemode/tool_gate` lets a capability with no matching tool
/// proceed, so a router that could start a program here could reach anything. Its
/// `run_program` has another session do it (protocol-change/173).
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.tool_ceiling(project_standing.Router("p"))
///   == Ok([
///     "route", "project_read", "reply", "ticket", "say", "note",
///     "propose_setting", "remind", "routine", "start", "react", "run_program",
///     "project_files", "project_file_read", "fs_read", "grep", "agent_spawn", "agent_wait",
///     "history_search", "request_machine",
///   ])
/// ```
pub fn tool_ceiling(standing: Standing) -> Result(List(String), Nil) {
  case standing {
    Ordinary | Member(..) -> Error(Nil)
    Router(..) ->
      Ok(
        list.flatten([
          project_tools.router_tool_names,
          project_files.reading_names,
          router_builtins(),
          [attention_tools.machine_name],
        ]),
      )
    Worker(..) -> Error(Nil)

    // Which of these a routine may use depends on its program's approval, so
    // the seat's own list (`routine_tools`) narrows this one.
    Routine(..) -> Ok(routine_tools(project_routines.MayStart))
  }
}

/// The built-in tools of a routine's session. `codemode/tool_gate` maps each
/// capability of a program to the tool that stands for it, so this list is what
/// the approved program may do: work in its directory, run commands there, keep
/// notes, and start agents if that was approved. It has no `ask`, because nobody
/// is there to answer, and no way to another session or to the project.
///
/// ## Examples
///
/// ```gleam
/// assert !list.contains(
///   project_standing.routine_tools(project_routines.StartsNone),
///   "agent_spawn",
/// )
/// ```
pub fn routine_tools(agents: Agents) -> List(String) {
  let own = [
    codemode.tool_name, "bash", "fs_read", "fs_write", "fs_edit", "grep",
    "agent_note", "agent_notes", "notice",
  ]

  // Without the owner's word the capabilities behind these four are refused.
  case agents {
    project_routines.StartsNone -> own
    project_routines.MayStart ->
      list.append(own, [
        agent.spawn_tool_name,
        agent.wait_tool_name,
        "agent_send",
        "agent_roster",
      ])
  }
}

/// The project tools a session of this standing is given in its registry.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.project_tool_names(project_standing.Ordinary) == []
/// ```
pub fn project_tool_names(standing: Standing) -> List(String) {
  case standing {
    Ordinary | Member(..) | Routine(..) -> []
    Router(..) -> project_tools.router_tool_names
    Worker(..) -> project_tools.worker_tool_names
  }
}

/// Tools a worker is refused: the peer tools and the `agent_*` peers. A worker
/// talks to the project through its report and nothing else, so it gets no
/// door onto another session.
///
/// ## Examples
///
/// ```gleam
/// assert project_standing.worker_excludes("agent_spawn")
/// ```
pub fn worker_excludes(name: String) -> Bool {
  !project_jail.allows(project_jail.worker_tools, name)
}
