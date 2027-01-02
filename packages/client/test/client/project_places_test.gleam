//// `client/daemon/project_places` over a real catalogue and a real table of
//// projects, with no daemon around them (protocol-change/138).
////
//// `project_daemon_test` drives the same commands through a socket and a whole
//// daemon. What is here is what that cannot arrange cheaply: a project whose
//// actor is down, a record as large as its bounds allow, an update of each
//// field on its own, and a catalogue that refuses at the moment an archive
//// needs it. `Reach` is a record of closures, so each test stands in only the
//// one it is about.

import client/daemon/project_book
import client/daemon/project_host
import client/daemon/project_places
import client/internal/ffi_os
import client/project_handover
import core/json.{type JsonValue}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import project/model
import simplifile
import storage/catalogue
import support/project_ports
import tools/project as tools
import weft/poll

/// The largest reply the daemon frames, which 138 sized the record against.
const reply_frame_bytes = 60_000

fn directory(name: String) -> String {
  let path =
    "build/project-places-"
    <> name
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete(path)
  let assert Ok(Nil) = bootstrap.ensure_private_directory("build")
    as "the build directory exists"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(path)
    as "the scratch directory is made"
  path
}

fn session_id(index: Int) -> String {
  "0198f000-0000-7000-8000-"
  <> string.pad_start(int.to_string(index), to: 12, with: "0")
}

fn reserve(store: catalogue.Catalogue, index: Int) -> String {
  let id = session_id(index)
  let assert Ok(_) =
    catalogue.reserve(
      store,
      catalogue.Registration(
        id:,
        path: "/never-opened/" <> id <> ".db",
        workspace: "/work",
        name: "session",
        configuration: "",
        created_at: 0,
        request_key: id,
        state: catalogue.Reserved,
        profile: None,
        model: None,
        executor: "",
        pool: "",
        subtitle: None,
      ),
    )
    as "a session registers"
  id
}

// A catalogue holding one project, "p1", whose router is session 1.
fn placed(name: String) -> #(String, catalogue.Catalogue, catalogue.Project) {
  let path = directory(name)
  let assert Ok(store) = catalogue.open(path <> "/catalogue.db")
    as "the catalogue opens"
  let project =
    catalogue.Project(
      id: "p1",
      workspace: "/work/repo",
      router_session: reserve(store, 1),
      ledger_path: path <> "/ledger.db",
      state: catalogue.ProjectActive,
      created_ms: 5,
    )
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() { catalogue.create_project(store, project) })
    as "the project is made"
  #(path, store, project)
}

fn reach(store: catalogue.Catalogue) -> project_places.Reach {
  let assert Ok(book) = project_book.start() as "the table starts"
  project_places.Reach(
    book:,
    in_catalogue: fn(run) { Ok(run(store)) },
    start: fn(_) { Ok(Nil) },
    working: fn(project) { project_host.working_at_rest(config(project)) },
    stop_router: fn(_) { Ok(Nil) },
    now_ms: fn() { 100 },
    may_run: fn(_) { Ok(Nil) },
    decision_service: None,
  )
}

fn config(project: catalogue.Project) -> project_host.Config {
  let ports = project_ports.inert()
  project_host.Config(
    unchecked: project_handover.HoldUnchecked,
    project: project.id,
    workspace: project.workspace,
    router_session: project.router_session,
    ledger_path: project.ledger_path,
    max_workers: 2,
    tick_ms: 3_600_000,
    router_turn_ms: 3_600_000,
    policy: project_host.idle_policy,
    ports: fn() { ports },
  )
}

fn launch(book: project_book.Book, project: catalogue.Project) {
  let assert Ok(handle) = project_book.launch(book, config(project))
    as "the project actor starts"
  handle
}

fn field(value: JsonValue, key: String) -> JsonValue {
  case value {
    json.Object(fields) ->
      list.key_find(fields, key) |> result.unwrap(json.Null)
    _ -> json.Null
  }
}

fn change(revision: Int) -> project_places.Change {
  project_places.Change(
    revision:,
    name: None,
    description: None,
    instructions: None,
    routing_note: None,
  )
}

pub fn a_project_whose_actor_is_down_is_listed_with_no_counts_test() {
  let #(_, store, _) = placed("down")
  let places = project_places.over(reach(store))
  let assert Ok(json.Object([#("projects", json.Array([row]))])) =
    places.listed(catalogue.ProjectActive)
    as "the project is listed though nothing runs it"
  assert row
    == json.Object([
      #("id", json.String("p1")),
      #("name", json.String("repo")),
      #("description", json.String("")),
      #("state", json.String("active")),
      #("running", json.Bool(False)),
      #("workspace", json.String("/work/repo")),
      #("router_session", json.String(session_id(1))),
      #("created_ms", json.Int(5)),
      #("session_count", json.Int(0)),
      #("needs_person", json.Int(0)),
      #("counts", json.Object([])),
    ])
  assert places.listed(catalogue.ProjectArchived)
    == Ok(json.Object([#("projects", json.Array([]))]))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_update_changes_only_the_fields_it_names_test() {
  let #(_, store, _) = placed("update")
  let places = project_places.over(reach(store))
  let assert Ok(named) =
    places.update("p1", project_places.Change(..change(0), name: Some("Loom")))
    as "the first words are written over revision 0"
  assert field(named, "revision") == json.Int(1)
  assert field(named, "name") == json.String("Loom")

  let assert Ok(told) =
    places.update(
      "p1",
      project_places.Change(..change(1), instructions: Some("Be brief.")),
    )
    as "the instructions are written alone"
  assert field(told, "name") == json.String("Loom")
  assert field(told, "instructions") == json.String("Be brief.")

  // An empty value clears, which a value left out does not.
  let assert Ok(cleared) =
    places.update(
      "p1",
      project_places.Change(..change(2), instructions: Some("")),
    )
    as "the instructions are cleared"
  assert field(cleared, "instructions") == json.String("")
  assert field(cleared, "name") == json.String("Loom")

  // The note is written and read like the others.
  let assert Ok(cleared) =
    places.update(
      "p1",
      project_places.Change(..change(3), routing_note: Some("Loom only.")),
    )
    as "the note is written"
  assert field(cleared, "routing_note") == json.String("Loom only.")
  assert field(cleared, "name") == json.String("Loom")

  // A stale revision and a value outside its bounds both write nothing.
  let assert Error(project_places.InWords("conflict", _)) =
    places.update("p1", project_places.Change(..change(1), name: Some("Late")))
    as "a stale revision is a conflict"
  assert places.update(
      "p1",
      project_places.Change(..change(4), name: Some("two\nlines")),
    )
    == Error(project_places.Coded("bad_request"))
  assert places.record("p1") == Ok(cleared)
  assert places.update("p-none", change(0))
    == Error(project_places.Coded("not_found"))
  assert catalogue.close(store) == Ok(Nil)
}

// A client labels the routing note by where it goes, so the record says which
// service is asked first. It is the daemon's setting, the same whatever the
// project's state.
pub fn a_record_names_the_service_that_decides_first_test() {
  let #(_, store, project) = placed("service")
  let read = fn(service) {
    let assert Ok(record) =
      project_places.over(
        project_places.Reach(..reach(store), decision_service: service),
      ).record("p1")
      as "the record reads"
    field(record, "decision_service")
  }
  assert read(None) == json.Null
  assert read(Some("hosted")) == json.String("hosted")
  let assert Ok(Nil) = catalogue.archive_project(store, project.id)
    as "the project is archived"
  assert read(Some("hosted")) == json.String("hosted")
  assert catalogue.close(store) == Ok(Nil)
}

// The record is one frame. This fills every bound at once with the text that
// costs the most in JSON: a line break is two bytes there, and no other control
// character is allowed in.
pub fn the_largest_record_fits_one_reply_frame_test() {
  let #(_, store, project) = placed("largest")
  let members = project_places.listed_members + 5
  let ids =
    int.range(from: 2, to: members + 2, with: [], run: list.prepend)
    |> list.map(reserve(store, _))
  let assert Ok(_) =
    catalogue.atomic(store, fn() {
      list.try_map(ids, catalogue.add_project_member(store, "p1", _, 1))
    })
    as "every session joins"
  let assert Ok(_) =
    catalogue.atomic(store, fn() {
      catalogue.set_project_details(
        store,
        project,
        catalogue.ProjectDetails(
          name: string.repeat("\"", catalogue.project_name_limit),
          description: string.repeat("\n", catalogue.project_description_limit),
          instructions: string.repeat(
            "\n",
            catalogue.project_instructions_limit,
          ),
          routing_note: string.repeat(
            "\n",
            catalogue.project_routing_note_limit,
          ),
          revision: 0,
        ),
      )
    })
    as "details at their bounds are kept"

  let assert Ok(record) = project_places.over(reach(store)).record("p1")
    as "the record reads"
  let assert json.Array(shown) = field(record, "sessions")
    as "the record lists members"
  assert list.length(shown) == project_places.listed_members
  assert field(record, "session_count") == json.Int(members)
  assert string.byte_size(json.to_string(record)) < reply_frame_bytes
  assert catalogue.close(store) == Ok(Nil)
}

// Archive ends the actor before it marks the row. If the mark is refused the
// project must be running again, and the refusal must be the caller's answer.
pub fn an_archive_that_cannot_be_marked_starts_the_project_again_test() {
  let #(_, store, project) = placed("unmarked")
  let base = reach(store)
  let handle = launch(base.book, project)
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has an owner"
  let started = process.new_subject()

  // The first turn reads the entry, and the one that would mark it fails. The
  // command runs in a process of its own, so the turns are counted by a clock
  // that any process may read.
  let turn = project_ports.stepping_clock(1)
  let first = turn() + 1
  let places =
    project_places.over(
      project_places.Reach(
        ..base,
        in_catalogue: fn(run) {
          case turn() == first {
            True -> Ok(run(store))
            False -> Error("unavailable")
          }
        },
        start: fn(project: catalogue.Project) {
          process.send(started, project.id)
          Ok(Nil)
        },
      ),
    )
  assert places.archive("p1") == Error(project_places.Coded("unavailable"))
  assert process.receive(started, 0) == Ok("p1")

  // The old actor is gone and forgotten, so a start makes a new one.
  assert project_book.get(base.book, "p1") == Error(Nil)
  let monitor = process.monitor(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(2000)
    as "the actor ended"
  let assert Ok(Some(catalogue.Project(state: catalogue.ProjectActive, ..))) =
    catalogue.project(store, "p1")
    as "the project is still active"
  project_book.stop(base.book)
  assert catalogue.close(store) == Ok(Nil)
}

// An actor that says nothing has refused nothing: it may still read the request
// and end, so the answer is not the refusal of a worked ticket.
pub fn an_archive_nobody_answers_is_unavailable_and_can_be_repeated_test() {
  let #(_, store, project) = placed("silent")
  let base = reach(store)
  let handle = launch(base.book, project)
  let places = project_places.over(base)
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has an owner"

  assert suspend(pid)
  let assert Error(project_places.InWords("unavailable", _)) =
    places.archive("p1")
    as "silence is not a refusal"
  assert resume(pid)

  // The actor reads the request late, ends, and the table forgets it.
  let assert poll.Answered(Nil) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case project_book.get(base.book, "p1") {
        Error(Nil) -> poll.Done(Nil)
        Ok(_) -> poll.Retry
      }
    })
    as "the late request ended the actor"
  let assert Ok(archived) = places.archive("p1")
    as "archiving again finishes it"
  assert field(archived, "state") == json.String("archived")
  assert field(archived, "running") == json.Bool(False)
  project_book.stop(base.book)
  assert catalogue.close(store) == Ok(Nil)
}

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume(pid: process.Pid) -> Bool

// A router that will not stop does not undo the archive, and a restore whose
// start fails says that the project is active but not running.
pub fn archive_and_restore_say_what_was_left_halfway_test() {
  let #(_, store, project) = placed("halfway")
  let base = reach(store)
  let _handle = launch(base.book, project)
  let places =
    project_places.over(
      project_places.Reach(
        ..base,
        stop_router: fn(_) { Error("busy") },
        start: fn(_) { Error("no helper") },
      ),
    )
  let assert Ok(archived) = places.archive("p1") as "the project is archived"
  assert field(archived, "state") == json.String("archived")
  assert field(archived, "running") == json.Bool(False)

  // Archiving it again changes nothing.
  assert places.archive("p1") == Ok(archived)

  let assert Error(project_places.InWords("unavailable", words)) =
    places.restore("p1")
    as "a start that fails is reported"
  assert string.contains(words, "no helper")
  let assert Ok(record) = places.record("p1") as "the record reads"
  assert field(record, "state") == json.String("active")
  assert field(record, "running") == json.Bool(False)
  project_book.stop(base.book)
  assert catalogue.close(store) == Ok(Nil)
}

// A registry that answers the mark too late leaves an archived project whose
// actor was started again. Archiving once more ends the actor.
pub fn archiving_again_ends_an_actor_a_late_mark_left_test() {
  let #(_, store, project) = placed("late-mark")
  let base = reach(store)
  let _handle = launch(base.book, project)
  assert catalogue.archive_project(store, "p1") == Ok(Nil)

  let assert Ok(archived) = project_places.over(base).archive("p1")
    as "the project is archived"
  assert field(archived, "state") == json.String("archived")
  assert field(archived, "running") == json.Bool(False)
  assert project_book.get(base.book, "p1") == Error(Nil)
  project_book.stop(base.book)
  assert catalogue.close(store) == Ok(Nil)
}

// A project's ledger with one ticket being worked, or with none, and no actor.
fn at_rest(project: catalogue.Project, worked: Bool) -> Nil {
  let assert Ok(book) = project_book.start() as "the first table starts"
  let handle = launch(book, project)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")

  // Accepting the message starts a worker, which holds a slot.
  case worked {
    True -> {
      let assert Ok([tools.Applied]) =
        project_host.route(handle, [
          tools.Item(
            trigger: model.TriggerId("a"),
            action: tools.Accept(model.title("work on a"), None),
            holds: [],
            related: [],
            prior_hand_back: None,
          ),
        ])
        as "the ticket is accepted"
      Nil
    }
    False -> Nil
  }

  // The table ends first, so that the actor's end is not a crash to repair.
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has an owner"
  let monitor = process.monitor(pid)
  project_book.stop(book)
  process.unlink(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(2000)
    as "the actor ended"
  Nil
}

// Archives a project that is not running, and answers what the caller got and
// how many times the project was started for it.
fn archived_at_rest(
  store: catalogue.Catalogue,
  start: Result(Nil, String),
) -> #(Result(JsonValue, project_places.Refusal), Int) {
  let started = process.new_subject()
  let base = reach(store)
  let places =
    project_places.over(
      project_places.Reach(..base, start: fn(_) {
        process.send(started, Nil)
        start
      }),
    )
  let answer = places.archive("p1")
  project_book.stop(base.book)
  #(answer, count(started, 0))
}

fn count(inbox: process.Subject(a), found: Int) -> Int {
  case process.receive(inbox, 0) {
    Ok(_) -> count(inbox, found + 1)
    Error(Nil) -> found
  }
}

// The ledger of a project that is down says that nothing is being worked, so
// the project is archived and no actor is started for the question.
pub fn a_project_that_is_down_is_archived_from_its_ledger_test() {
  let #(_, store, project) = placed("rest-idle")
  at_rest(project, False)
  let assert #(Ok(archived), 0) = archived_at_rest(store, Ok(Nil))
    as "an idle project is archived without a start"
  assert field(archived, "state") == json.String("archived")
  assert catalogue.close(store) == Ok(Nil)
}

// A ticket being worked refuses the archive though the actor is down, and the
// actor is started, since it is the one that can stop or close the ticket.
pub fn a_worked_ticket_refuses_the_archive_of_a_project_that_is_down_test() {
  let #(_, store, project) = placed("rest-worked")
  at_rest(project, True)
  let assert #(Error(project_places.InWords("bad_request", words)), 1) =
    archived_at_rest(store, Ok(Nil))
    as "the ledger refuses the archive"
  assert words == project_host.still_working(1)
  let assert Ok(Some(catalogue.Project(state: catalogue.ProjectActive, ..))) =
    catalogue.project(store, "p1")
    as "the project is still active"

  // An actor that will not start cannot release the ticket, so the project is
  // put away.
  let assert #(Ok(archived), 1) = archived_at_rest(store, Error("no helper"))
    as "a project that cannot start is archived"
  assert field(archived, "state") == json.String("archived")

  // Archived, it is answered as it is, though its ledger still has the ticket.
  assert archived_at_rest(store, Ok(Nil)) == #(Ok(archived), 0)
  assert catalogue.close(store) == Ok(Nil)
}

// A ledger that does not read cannot refuse.
pub fn a_project_with_a_damaged_ledger_is_archived_test() {
  let #(_, store, project) = placed("rest-damaged")
  let assert Ok(Nil) =
    simplifile.write(project.ledger_path, "this is not a database")
    as "the ledger is damaged"
  let assert #(Ok(archived), 0) = archived_at_rest(store, Ok(Nil))
    as "a broken project can be put away"
  assert field(archived, "state") == json.String("archived")
  assert catalogue.close(store) == Ok(Nil)
}

// A restore that arrives between the actor's end and the catalogue's mark waits
// for the mark. Were it let in, it would start an actor that the mark then
// leaves running in an archived project.
pub fn a_restore_waits_for_the_archive_it_overlaps_test() {
  let #(_, store, project) = placed("overlap")
  let base = reach(store)
  let _handle = launch(base.book, project)
  let turns = process.new_subject()
  let events = process.new_subject()
  let turn = project_ports.stepping_clock(1)
  let mark = turn() + 2

  // The second catalogue turn is the archive's mark. It waits for the test.
  let places =
    project_places.over(
      project_places.Reach(
        ..base,
        in_catalogue: fn(run) {
          case turn() == mark {
            True -> {
              let go = process.new_subject()
              process.send(turns, go)
              let _ = process.receive(go, 10_000)
              Nil
            }
            False -> Nil
          }
          Ok(run(store))
        },
        start: fn(_) {
          process.send(events, "started")
          Ok(Nil)
        },
        stop_router: fn(_) {
          process.send(events, "router stopped")
          Ok(Nil)
        },
      ),
    )
  let archived = process.new_subject()
  let restored = process.new_subject()
  process.spawn(fn() { process.send(archived, places.archive("p1")) })
  let assert Ok(go) = process.receive(turns, 5000) as "the archive marks"
  process.spawn(fn() { process.send(restored, places.restore("p1")) })
  assert process.receive(events, 300) == Error(Nil)
    as "nothing starts while the archive is halfway"

  process.send(go, Nil)
  let assert Ok(Ok(first)) = process.receive(archived, 5000)
    as "the archive finishes"
  let assert Ok(Ok(second)) = process.receive(restored, 5000)
    as "the restore follows it"
  assert field(first, "state") == json.String("archived")
  assert field(second, "state") == json.String("active")
  assert process.receive(events, 0) == Ok("router stopped")
  assert process.receive(events, 0) == Ok("started")
  project_book.stop(base.book)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_session_moves_between_projects_and_a_router_does_not_test() {
  let #(path, store, _) = placed("move")
  let other =
    catalogue.Project(
      id: "p2",
      workspace: "/work/other",
      router_session: reserve(store, 2),
      ledger_path: path <> "/other.db",
      state: catalogue.ProjectActive,
      created_ms: 6,
    )
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() { catalogue.create_project(store, other) })
    as "a second project is made"
  let session = reserve(store, 3)
  let places = project_places.over(reach(store))
  let count = fn(id) {
    places.record(id) |> result.map(field(_, "session_count"))
  }

  let assert Ok(_) = places.add_session("p1", session)
  let assert Ok(moved) = places.add_session("p2", session)
  assert moved
    == json.Object([
      #("project", json.String("p2")),
      #("session", json.String(session)),
    ])
  assert count("p1") == Ok(json.Int(0))
  assert count("p2") == Ok(json.Int(1))

  // It is p2's to give up now, and a router is nobody's to move.
  assert places.remove_session("p1", session)
    == Error(project_places.Coded("not_found"))
  let assert Error(project_places.InWords("bad_request", _)) =
    places.add_session("p2", session_id(1))
    as "another project's router is refused in words"
  assert places.add_session("p1", session_id(9))
    == Error(project_places.Coded("not_found"))
  assert catalogue.close(store) == Ok(Nil)
}
