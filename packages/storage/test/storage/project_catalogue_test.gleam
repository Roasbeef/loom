//// The catalogue's two project tables (protocol-change/106, catalogue version
//// 20) and the wrappers over them.
////
//// Two kinds of test sit here, on purpose. The wrappers answer a refusal as
//// `Conflict`, and those tests prove the answer. The raw statements go around
//// the wrappers to the connection, because a wrapper that checks first would
//// hide a constraint the schema had lost; those tests are the ones that fail
//// when a UNIQUE or a REFERENCES is removed from `sql/catalogue_projects.sql`.

import core/clock
import core/ids
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight
import storage/catalogue
import support/fixtures

fn registration(seed: Int) -> catalogue.Registration {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(2000 + seed), seed))
  let id = ids.session_id_to_string(id)
  catalogue.Registration(
    id:,
    path: "/never-opened-project/" <> id <> ".db",
    workspace: "/workspace",
    name: "Project session " <> int.to_string(seed),
    configuration: "",
    created_at: 2000 + seed,
    request_key: "project-test-" <> int.to_string(seed),
    state: catalogue.Reserved,
    profile: None,
    model: None,
    executor: "",
    pool: "",
    subtitle: None,
  )
}

// A catalogue holding registrations for the given seeds, and their ids.
fn catalogue_with(name: String, seeds: List(Int)) {
  let path = fixtures.scratch(name) <> "/catalogue.db"
  let assert Ok(store) = catalogue.open(path) as "the catalogue opens"
  let ids =
    seeds
    |> list.map(fn(seed) {
      let record = registration(seed)
      let assert Ok(_) = catalogue.reserve(store, record)
        as "the registration is reserved"
      record.id
    })
  #(path, store, ids)
}

fn project(id: String, workspace: String, router: String) -> catalogue.Project {
  catalogue.Project(
    id:,
    workspace:,
    router_session: router,
    ledger_path: workspace <> "/.loom/ledger.db",
    state: catalogue.ProjectActive,
    created_ms: 1_700_000_000_000,
  )
}

fn worker(
  session: String,
  project: String,
  ticket: String,
  seq: Int,
) -> catalogue.ProjectWorker {
  catalogue.ProjectWorker(session_id: session, project:, ticket:, seq:)
}

fn raw(path: String, statements: String) -> Result(Nil, sqlight.Error) {
  let assert Ok(connection) = sqlight.open(path) as "the raw connection opens"
  let outcome =
    sqlight.exec("PRAGMA foreign_keys=ON; " <> statements, on: connection)
  let assert Ok(Nil) = sqlight.close(connection) as "the raw connection closes"
  outcome
}

fn refused(outcome: Result(Nil, sqlight.Error)) -> Bool {
  case outcome {
    Error(sqlight.SqlightError(code:, ..)) ->
      int.bitwise_and(sqlight.error_code_to_int(code), 255) == 19
    Ok(Nil) -> False
  }
}

fn user_version(path: String) -> List(Int) {
  let assert Ok(connection) = sqlight.open(path) as "the version probe opens"
  let versions =
    sqlight.query(
      "PRAGMA user_version",
      on: connection,
      with: [],
      expecting: decode.at([0], decode.int),
    )
  let assert Ok(Nil) = sqlight.close(connection) as "the version probe closes"
  result.unwrap(versions, [])
}

pub fn the_catalogue_is_at_version_twenty_seven_test() {
  assert catalogue.current_version == 27
  let #(path, store, _) = catalogue_with("project-version", [])
  assert catalogue.close(store) == Ok(Nil)
  assert user_version(path) == [27]
}

pub fn version_nineteen_catalogue_gains_the_project_tables_test() {
  let assert #(path, store, [router, session]) =
    catalogue_with("project-migration", [1, 2])
  let assert Ok(_) = catalogue.rename(store, session, "kept name")
    as "a name predates the migration"
  assert catalogue.close(store) == Ok(Nil)

  // A version-nineteen file is the current one without the project tables.
  let assert Ok(Nil) =
    raw(
      path,
      "DROP TABLE catalogue_project_sessions; DROP TABLE catalogue_project_details; DROP TABLE catalogue_insight_marks; DROP TABLE catalogue_insight_caught_up; DROP TABLE catalogue_insight_copies; DROP TABLE catalogue_session_worktrees; DROP TABLE access_passkeys; DROP TABLE catalogue_session_attention; DROP TABLE catalogue_session_agency; DROP TABLE catalogue_project_workers; DROP TABLE catalogue_projects; PRAGMA user_version=19",
    )
    |> result.replace_error(Nil)
  assert user_version(path) == [19]

  // One open adds the tables and stamps the version, and the data it held is
  // as it was.
  let assert Ok(migrated) = catalogue.open(path) as "version nineteen migrates"
  assert catalogue.get(migrated, session) |> result.map(fn(r) { r.name })
    == Ok("kept name")
  assert catalogue.projects(migrated) == Ok([])
  let made = project("p1", "/work/repo", router)
  assert catalogue.atomic(migrated, fn() {
      catalogue.create_project(migrated, made)
    })
    == Ok(Nil)
  assert catalogue.close(migrated) == Ok(Nil)
  assert user_version(path) == [catalogue.current_version]
}

pub fn the_schema_refuses_what_the_wrappers_would_also_refuse_test() {
  let assert #(path, store, [router_a, router_b, orphan_free]) =
    catalogue_with("project-constraints", [1, 2, 3])
  let made = project("p1", "/work/repo", router_a)
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() { catalogue.create_project(store, made) })
  assert catalogue.close(store) == Ok(Nil)

  // A second project over the same workspace.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_projects VALUES('p2', '/work/repo', '"
      <> router_b
      <> "', '/l', 'active', 0)",
  ))
    as "workspace is unique"

  // A second project for the same router session.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_projects VALUES('p2', '/work/other', '"
      <> router_a
      <> "', '/l', 'active', 0)",
  ))
    as "router session is unique"

  // A router that is not a registered session.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_projects VALUES('p2', '/work/other', 'no-such-session', '/l', 'active', 0)",
  ))
    as "router session references the catalogue"

  // A state outside the two words.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_projects VALUES('p2', '/work/other', '"
      <> orphan_free
      <> "', '/l', 'paused', 0)",
  ))
    as "state is one of two words"

  // A worker for a project that does not exist, and for a session that does
  // not exist.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_project_workers VALUES('"
      <> router_b
      <> "', 'no-such-project', 't1', 0)",
  ))
    as "worker references a project"
  assert refused(raw(
    path,
    "INSERT INTO catalogue_project_workers VALUES('no-such-session', 'p1', 't1', 0)",
  ))
    as "worker references a session"

  // The same assignment bound to two sessions.
  assert raw(
      path,
      "INSERT INTO catalogue_project_workers VALUES('"
        <> router_b
        <> "', 'p1', 't1', 0)",
    )
    == Ok(Nil)
  assert refused(raw(
    path,
    "INSERT INTO catalogue_project_workers VALUES('"
      <> orphan_free
      <> "', 'p1', 't1', 0)",
  ))
    as "an assignment binds one session"

  // The same session bound twice.
  assert refused(raw(
    path,
    "INSERT INTO catalogue_project_workers VALUES('"
      <> router_b
      <> "', 'p1', 't2', 0)",
  ))
    as "a session is one worker"

  // A registration cannot be removed while a project names it.
  assert refused(raw(
    path,
    "DELETE FROM catalogue_sessions WHERE session_id = '" <> router_a <> "'",
  ))
    as "a router registration is held by its project"
}

pub fn the_wrappers_answer_a_refusal_as_conflict_test() {
  let assert #(_path, store, [router_a, router_b, worker_a, worker_b]) =
    catalogue_with("project-conflicts", [1, 2, 3, 4])
  let first = project("p1", "/work/repo", router_a)
  let create = fn(made) {
    catalogue.atomic(store, fn() { catalogue.create_project(store, made) })
  }
  let bind = fn(w) {
    catalogue.atomic(store, fn() { catalogue.bind_worker(store, w) })
  }
  assert create(first) == Ok(Nil)

  // Id, workspace and router are each taken by the first project.
  assert create(project("p1", "/work/other", router_b))
    == Error(catalogue.Conflict)
  assert create(project("p2", "/work/repo", router_b))
    == Error(catalogue.Conflict)
  assert create(project("p2", "/work/other", router_a))
    == Error(catalogue.Conflict)

  // A router that is not registered.
  let ghost =
    ids.session_id_to_string(
      ids.mint_session(ids.generator(clock.fixed(9), 99)).0,
    )
  assert create(project("p2", "/work/other", ghost))
    == Error(catalogue.Conflict)

  // A refused create wrote nothing.
  assert catalogue.projects(store) == Ok([first])

  // Workers: one binding per session and per assignment, and a router is not
  // one.
  assert bind(worker(worker_a, "p1", "t1", 0)) == Ok(Nil)
  assert bind(worker(worker_a, "p1", "t2", 0)) == Error(catalogue.Conflict)
  assert bind(worker(worker_b, "p1", "t1", 0)) == Error(catalogue.Conflict)
  assert bind(worker(router_a, "p1", "t3", 0)) == Error(catalogue.Conflict)
  assert bind(worker(worker_b, "p9", "t1", 1)) == Error(catalogue.Conflict)
  assert bind(worker(worker_b, "p1", "t1", 1)) == Ok(Nil)
  assert catalogue.project_worker_sessions(store, "p1")
    |> result.map(list.sort(_, string.compare))
    == Ok(list.sort([worker_a, worker_b], string.compare))
  assert catalogue.project_worker_sessions(store, "p9") == Ok([])

  // A session that is a worker cannot become a router.
  assert create(project("p3", "/work/third", worker_a))
    == Error(catalogue.Conflict)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn malformed_fields_are_invalid_and_write_nothing_test() {
  let assert #(_path, store, [router, session]) =
    catalogue_with("project-invalid", [1, 2])
  let create = fn(made) {
    catalogue.atomic(store, fn() { catalogue.create_project(store, made) })
  }
  let ok = project("p1", "/work/repo", router)
  let invalid = Error(catalogue.Invalid("invalid project metadata"))
  assert create(catalogue.Project(..ok, id: "")) == invalid
  assert create(catalogue.Project(..ok, id: "bad\nid")) == invalid
  assert create(catalogue.Project(..ok, workspace: "")) == invalid
  assert create(catalogue.Project(..ok, ledger_path: "")) == invalid
  assert create(catalogue.Project(..ok, router_session: "not-a-session"))
    == invalid
  assert create(catalogue.Project(..ok, created_ms: -1)) == invalid
  let bad_worker = Error(catalogue.Invalid("invalid project worker metadata"))
  assert catalogue.bind_worker(store, worker(session, "p1", "", 0))
    == bad_worker
  assert catalogue.bind_worker(store, worker(session, "p1", "t", -1))
    == bad_worker
  assert catalogue.projects(store) == Ok([])
  assert catalogue.close(store) == Ok(Nil)
}

pub fn project_standing_has_three_answers_test() {
  let assert #(path, store, [router, session, plain]) =
    catalogue_with("project-standing", [1, 2, 3])
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() {
      use Nil <- result.try(catalogue.create_project(
        store,
        project("p1", "/work/repo", router),
      ))
      catalogue.bind_worker(store, worker(session, "p1", "ticket-7", 3))
    })
  assert catalogue.project_standing(store, router)
    == Ok(catalogue.RouterOf("p1"))
  assert catalogue.project_standing(store, session)
    == Ok(catalogue.WorkerOf("p1", "ticket-7", 3))
  assert catalogue.project_standing(store, plain) == Ok(catalogue.NotProject)
  assert catalogue.project_standing(store, "unregistered")
    == Ok(catalogue.NotProject)

  // A catalogue that says a session is both is damaged, and the lookup says so
  // and does not pick one.
  let assert Ok(Nil) =
    raw(
      path,
      "PRAGMA foreign_keys=OFF; INSERT INTO catalogue_project_workers VALUES('"
        <> router
        <> "', 'p1', 't9', 0)",
    )
    |> result.replace_error(Nil)
  assert catalogue.project_standing(store, router)
    == Error(catalogue.Invalid("duplicate project standing"))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn projects_read_back_and_archive_once_test() {
  let assert #(_path, store, [router_a, router_b]) =
    catalogue_with("project-reads", [1, 2])
  let a = project("alpha", "/work/a", router_a)
  let b = project("beta", "/work/b", router_b)
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() {
      use Nil <- result.try(catalogue.create_project(store, b))
      catalogue.create_project(store, a)
    })
  assert catalogue.project(store, "alpha") == Ok(Some(a))
  assert catalogue.project(store, "gamma") == Ok(None)
  assert catalogue.project_of_workspace(store, "/work/b") == Ok(Some(b))
  assert catalogue.project_of_workspace(store, "/work/c") == Ok(None)
  assert catalogue.projects(store) == Ok([a, b])

  // Archiving is idempotent and keeps the row.
  assert catalogue.archive_project(store, "alpha") == Ok(Nil)
  assert catalogue.archive_project(store, "alpha") == Ok(Nil)
  let archived = catalogue.Project(..a, state: catalogue.ProjectArchived)
  assert catalogue.projects(store) == Ok([archived, b])
  assert catalogue.archive_project(store, "gamma") == Error(catalogue.Missing)

  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_damaged_project_row_is_invalid_not_absent_test() {
  let assert #(path, store, [router]) = catalogue_with("project-damaged", [1])
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() {
      catalogue.create_project(store, project("p1", "/work/repo", router))
    })

  // A state word this build does not know, written past the CHECK.
  let assert Ok(Nil) =
    raw(
      path,
      "PRAGMA ignore_check_constraints=ON; UPDATE catalogue_projects SET state = 'paused'",
    )
    |> result.replace_error(Nil)
  assert catalogue.project(store, "p1")
    == Error(catalogue.Invalid("unknown project state"))
  assert catalogue.projects(store)
    == Error(catalogue.Invalid("unknown project state"))
  assert catalogue.close(store) == Ok(Nil)
}

// --- a project as a place (protocol-change/138) ------------------------------

fn made(store, id: String, workspace: String, router: String) {
  let row = project(id, workspace, router)
  let assert Ok(Nil) =
    catalogue.atomic(store, fn() { catalogue.create_project(store, row) })
    as "the project is made"
  row
}

fn added(store, id: String, session: String, at: Int) {
  catalogue.atomic(store, fn() {
    catalogue.add_project_member(store, id, session, at)
  })
}

pub fn a_project_nobody_named_reads_as_its_folder_test() {
  let assert #(_, store, [router]) = catalogue_with("place-unnamed", [1])
  let row = made(store, "p1", "/work/repo", router)
  assert catalogue.project_details(store, row)
    == Ok(catalogue.ProjectDetails("repo", "", "", "", 0))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn details_are_written_only_over_the_revision_that_was_read_test() {
  let assert #(_, store, [router]) = catalogue_with("place-details", [1])
  let row = made(store, "p1", "/work/repo", router)
  let write = fn(details) {
    catalogue.atomic(store, fn() {
      catalogue.set_project_details(store, row, details)
    })
  }
  let first =
    catalogue.ProjectDetails(
      "Loom",
      "the harness",
      "Run make check.\n",
      "Requests about loom.",
      0,
    )
  let held = catalogue.ProjectDetails(..first, revision: 1)
  assert write(first) == Ok(held)

  // A second writer who read revision 0 overwrites nothing.
  assert write(catalogue.ProjectDetails(..first, name: "Other"))
    == Error(catalogue.Conflict)
  assert catalogue.project_details(store, row) == Ok(held)

  // A name is one printable line, and prose is bounded and carries no control
  // character but its line breaks and tabs.
  let refused = fn(details) {
    let assert Error(catalogue.Invalid(_)) = write(details)
      as "details outside their bounds are refused"
    Nil
  }
  refused(catalogue.ProjectDetails(..held, name: "two\nlines"))
  refused(catalogue.ProjectDetails(..held, name: "  "))
  refused(catalogue.ProjectDetails(..held, instructions: "a\u{1}b"))
  refused(
    catalogue.ProjectDetails(
      ..held,
      instructions: string.repeat("a", catalogue.project_instructions_limit + 1),
    ),
  )
  let noted = fn(bytes) {
    catalogue.ProjectDetails(..held, routing_note: string.repeat("a", bytes))
  }
  refused(noted(catalogue.project_routing_note_limit + 1))
  assert catalogue.project_details(store, row) == Ok(held)

  // The table's own CHECK holds the same bound, so a note at it is written.
  let assert Ok(_) = write(noted(catalogue.project_routing_note_limit))
    as "a note at its bound is kept"
  assert catalogue.close(store) == Ok(Nil)
}

// A project described before the routing note existed keeps its words and has no
// note, and can be given one.
pub fn a_version_twenty_six_project_opens_with_no_routing_note_test() {
  let assert #(path, store, [router]) = catalogue_with("place-note", [1])
  let row = made(store, "p1", "/work/repo", router)
  let first = catalogue.ProjectDetails("Loom", "the harness", "", "", 0)
  let assert Ok(held) =
    catalogue.atomic(store, fn() {
      catalogue.set_project_details(store, row, first)
    })
    as "the project is described"
  assert catalogue.close(store) == Ok(Nil)
  let assert Ok(Nil) =
    raw(
      path,
      "ALTER TABLE catalogue_project_details DROP COLUMN routing_note; PRAGMA user_version=26",
    )
    |> result.replace_error(Nil)

  let assert Ok(migrated) = catalogue.open(path)
    as "version twenty-six migrates"
  assert catalogue.project_details(migrated, row) == Ok(held)
  let assert Ok(noted) =
    catalogue.atomic(migrated, fn() {
      catalogue.set_project_details(
        migrated,
        row,
        catalogue.ProjectDetails(..held, routing_note: "Requests about loom."),
      )
    })
    as "the note is written"
  assert catalogue.project_details(migrated, row) == Ok(noted)
  assert catalogue.close(migrated) == Ok(Nil)
}

pub fn a_session_is_a_member_of_one_project_at_a_time_test() {
  let assert #(_, store, [one, two, session]) =
    catalogue_with("place-members", [1, 2, 3])
  let _ = made(store, "p1", "/work/one", one)
  let _ = made(store, "p2", "/work/two", two)
  assert added(store, "p1", session, 10) == Ok(Nil)
  assert catalogue.project_standing(store, session)
    == Ok(catalogue.MemberOf("p1"))

  // Adding it again keeps the time it was first added.
  assert added(store, "p1", session, 20) == Ok(Nil)
  assert catalogue.project_members(store, "p1")
    == Ok([catalogue.ProjectMember(session, 10)])

  // Adding it elsewhere moves it.
  assert added(store, "p2", session, 30) == Ok(Nil)
  assert catalogue.project_members(store, "p1") == Ok([])
  assert catalogue.project_members(store, "p2")
    == Ok([catalogue.ProjectMember(session, 30)])

  // Only its own project can let it go, and once.
  let remove = fn(id) {
    catalogue.atomic(store, fn() {
      catalogue.remove_project_member(store, id, session)
    })
  }
  assert remove("p1") == Error(catalogue.Missing)
  assert remove("p2") == Ok(Nil)
  assert remove("p2") == Error(catalogue.Missing)
  assert catalogue.project_standing(store, session) == Ok(catalogue.NotProject)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_router_is_never_a_member_and_an_archived_project_takes_none_test() {
  let assert #(_, store, [one, two, session]) =
    catalogue_with("place-refusals", [1, 2, 3])
  let _ = made(store, "p1", "/work/one", one)
  let _ = made(store, "p2", "/work/two", two)
  assert added(store, "p1", two, 10) == Error(catalogue.Conflict)
  assert added(store, "p-none", session, 10) == Error(catalogue.Missing)

  assert catalogue.archive_project(store, "p1") == Ok(Nil)
  assert added(store, "p1", session, 10) == Error(catalogue.Missing)

  // A restored project is as it was before it was archived.
  assert catalogue.restore_project(store, "p1") == Ok(Nil)
  assert catalogue.restore_project(store, "p1") == Ok(Nil)
  assert added(store, "p1", session, 10) == Ok(Nil)
  assert catalogue.restore_project(store, "p-none") == Error(catalogue.Missing)
  assert catalogue.close(store) == Ok(Nil)
}
