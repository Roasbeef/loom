//// The typed project standing, the router's fixed tool list, the packs and the
//// `[project]` table.

import client/catalog
import client/project_jail
import client/project_lookup
import client/project_packs
import client/project_routines
import client/project_settings
import client/project_standing
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import prompt/default
import prompt/pack
import storage/catalogue
import tom
import tools/project as tools

pub fn the_catalogue_answer_lifts_to_the_standing_test() {
  assert project_standing.from_catalogue(catalogue.NotProject)
    == project_standing.Ordinary
  assert project_standing.from_catalogue(catalogue.RouterOf("p"))
    == project_standing.Router("p")
  assert project_standing.from_catalogue(catalogue.WorkerOf("p", "t", 2))
    == project_standing.Worker("p", "t", 2)
}

pub fn only_an_ordinary_session_may_move_test() {
  assert project_standing.mobility(project_standing.Ordinary)
    == project_standing.Free
  let assert project_standing.Held(_) =
    project_standing.mobility(project_standing.Router("p"))
  let assert project_standing.Held(_) =
    project_standing.mobility(project_standing.Worker("p", "t", 1))
}

pub fn the_router_ceiling_is_its_project_tools_and_the_reading_ones_test() {
  assert project_standing.tool_ceiling(project_standing.Router("p"))
    == Ok([
      "route", "project_read", "reply", "ticket", "say", "note",
      "propose_setting", "remind", "routine", "start", "react", "run_program",
      "project_files", "project_file_read", "fs_read", "grep", "agent_spawn",
      "agent_wait", "history_search", "request_machine",
    ])

  // No bash and no code_mode, so no program can start in a router's own session.
  let assert Ok(ceiling) =
    project_standing.tool_ceiling(project_standing.Router("p"))
  assert !list.contains(ceiling, "bash")
  assert !list.contains(ceiling, "code_mode")

  // An ordinary session has no ceiling.
  assert project_standing.tool_ceiling(project_standing.Ordinary) == Error(Nil)

  // A helper is left with the two that read.
  assert list.filter(ceiling, fn(name) {
      !list.contains(project_standing.withheld_from_helpers(), name)
    })
    == project_standing.reading_tools
  assert list.all(tools.router_tool_names, list.contains(ceiling, _))
}

pub fn a_worker_loses_peer_and_agent_tools_test() {
  assert project_standing.worker_excludes("agent_spawn")
  assert project_standing.worker_excludes("peer_send")
  assert !project_standing.worker_excludes("bash")
  assert !project_standing.worker_excludes("project_report")
}

pub fn the_packs_decode_without_problems_test() {
  let assert Ok(router) = pack.decode(project_packs.router())
  assert pack.problems(router) == []
  let assert Ok(worker) = pack.decode(project_packs.worker())
  assert pack.problems(worker) == []
}

// The host checks a worker's branch head and cannot see uncommitted changes, so
// the worker's pack has to say to commit. Without the sentence a worker left
// its change uncommitted and the check ran against the base commit.
pub fn the_worker_is_told_to_commit_before_it_reports_test() {
  assert string.contains(project_packs.worker(), "Commit your finished work")
}

// The default's conduct sends an owner's decision through `ask`. A router holds
// three tools and no `ask`, and a worker is refused it, so neither pack tells
// its session to use one; the sentence stays in the default.
pub fn neither_project_pack_tells_its_session_to_use_ask_test() {
  assert string.contains(default.source, "ask with `ask`")
  assert !string.contains(project_packs.router(), "ask with `ask`")
  assert !string.contains(project_packs.worker(), "ask with `ask`")
  assert string.contains(project_packs.worker(), "ask one specific question")
  assert string.contains(project_packs.router(), project_packs.router_version)
  assert string.contains(project_packs.worker(), "loom-worker-20")
}

/// A model that is not told so ends its turn with an answer as plain text, which
/// the owner never sees.
pub fn the_router_is_told_that_plain_text_reaches_nobody_test() {
  assert string.contains(
    project_packs.router(),
    "What you write outside a tool call reaches nobody",
  )
}

/// Setting a reminder settles nothing, so a router that only sets one leaves the
/// post on the table and the owner reads that nobody could decide it.
pub fn the_router_is_told_to_answer_a_post_that_asks_for_a_reminder_test() {
  assert string.contains(
    project_packs.router(),
    "`answer` it with what you set or dropped",
  )
}

// A worker keeps `notice` and is refused `ask`, named exactly so an extension
// tool that merely begins with the word is not refused with it.
pub fn a_worker_is_refused_ask_and_keeps_notice_test() {
  assert project_standing.worker_excludes("ask")
  assert !project_standing.worker_excludes("notice")
  assert !project_standing.worker_excludes("asking_extension")
  assert !project_jail.allows(project_jail.worker_tools, "ask")
  assert project_jail.allows(project_jail.worker_tools, "notice")
}

pub fn the_project_table_defaults_and_refuses_unknown_keys_test() {
  assert project_settings.from_document(dict.new())
    == Ok(project_settings.defaults)
  let assert Ok(document) = tom.parse("[project]\nmax_workers = 2\n")
  assert project_settings.from_document(document)
    == Ok(
      project_settings.Settings(..project_settings.defaults, max_workers: 2),
    )
  let assert Ok(unknown) = tom.parse("[project]\nchecks = \"make check\"\n")
  let assert Error(_) = project_settings.from_document(unknown)
  let assert Ok(too_many) = tom.parse("[project]\nmax_workers = 99\n")
  let assert Error(_) = project_settings.from_document(too_many)
}

// A lookup names a server of the same file, and the settings carry it
// (`project_lookup_test` has the rest of its table).
pub fn a_lookup_names_a_server_the_file_has_test() {
  let lookup =
    "[[project.lookup]]\nworkspace = \"/w\"\nserver = \"tracker\"\ntools = [\"find\"]\n"
  let assert Ok(alone) = tom.parse(lookup)
  let assert Error(_) = project_settings.from_document(alone)
  let assert Ok(document) =
    tom.parse("[mcp.tracker]\ncommand = [\"/bin/tracker\"]\n" <> lookup)
  let assert Ok(settings) = project_settings.from_document(document)
  assert settings.lookups == [project_lookup.Lookup("/w", "tracker", ["find"])]
}

// The catalogue parser checks the top-level keys of the file for every reader,
// so a table it does not list is refused before `project_settings` sees it.
pub fn the_catalogue_accepts_the_project_table_test() {
  let text =
    "[models.m]\ndialect = \"openai\"\nbase_url = \"http://127.0.0.1:1/v1\"\napi_key_env = \"K\"\nmodel_id = \"x\"\ncontext_window = 1000\nmax_output_tokens = 100\n\n[roles]\nmain = [\"m\"]\n\n[project]\ncheck = \"make check\"\nmax_workers = 2\n"
  let assert Ok(_) = catalog.parse(text)
}

// A project with no table does nothing outward and checks nothing, and the
// three keys of slice 2 read as written or are refused by name.
pub fn the_check_protected_paths_and_publish_keys_read_as_written_test() {
  assert project_settings.defaults.check == None
  assert project_settings.defaults.publish == project_settings.PublishOff
  let assert Ok(document) =
    tom.parse(
      "[project]\ncheck = \" make check \"\nprotected_paths = [\"Makefile\", \"ci/**\"]\npublish = \"pull_request\"\n",
    )
  assert project_settings.from_document(document)
    == Ok(
      project_settings.Settings(
        ..project_settings.defaults,
        check: Some("make check"),
        protected_paths: ["Makefile", "ci/**"],
        publish: project_settings.PublishPullRequest,
      ),
    )
  list.each(
    [
      "check = \"\"",
      "check = 3",
      "protected_paths = \"Makefile\"",
      "protected_paths = [\"\"]",
      "protected_paths = [1]",
      "publish = \"on\"",
      "publish = true",
    ],
    fn(line) {
      let assert Ok(bad) = tom.parse("[project]\n" <> line <> "\n")
      let assert Error(_) = project_settings.from_document(bad)
    },
  )
}

pub fn route_takes_one_to_twenty_typed_items_test() {
  assert tools.parse_resource("board:2") == Ok(tools.Board(2))
  let assert Error(_) = tools.parse_resource("/etc/passwd")
  let assert Error(_) = tools.parse_resource("ticket:")
}

// A routine shares the workers' table and is told apart by its binding, so a
// ticket never reads as a routine and a routine never as a ticket.
pub fn a_routines_session_holds_its_place_and_only_its_own_tools_test() {
  let bound = project_standing.routine_binding("c-9")
  let routine = project_standing.Routine("p", "c-9")
  assert project_standing.from_catalogue(catalogue.WorkerOf("p", bound, 0))
    == routine
  let assert project_standing.Held(_) = project_standing.mobility(routine)
  assert project_standing.project_of(routine) == Some("p")

  // Nobody is there to ask, and it reaches no other session and no project tool.
  let without = project_standing.routine_tools(project_routines.StartsNone)
  let with = project_standing.routine_tools(project_routines.MayStart)
  assert project_standing.project_tool_names(routine) == []
  list.each(["ask", "peer_send", "schedule_create", "advise"], fn(name) {
    assert !list.contains(with, name)
  })
  assert list.filter(with, fn(name) { !list.contains(without, name) })
    == ["agent_spawn", "agent_wait", "agent_send", "agent_roster"]
}
