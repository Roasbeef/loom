//// A project as a place to work: what a person says about it, the sessions they
//// keep in it, and whether it is in use (protocol-change/138).
////
//// The board, the tickets and the settings of a project belong to its actor and
//// its ledger. What is here does not. A project's name, description,
//// instructions, routing note, members and state are rows of the catalogue, for two reasons.
//// A session's builder reads the instructions while the project's actor may be
//// waiting for that very build. And an archived project, or one whose actor is
//// down, still has a name and members to show.
////
//// ## Flow
////
//// 1. The module that starts projects builds a `Reach` over the daemon's registry
////    and table, and `over` turns it into the `Places` the control commands hold.
//// 2. `listed` and `record` read the catalogue once, in one registry turn, and
////    then ask each project's actor for its counts outside that turn, so a busy
////    actor never holds the registry.
//// 3. `update` compares the revision the writer read and writes the details in
////    one transaction.
//// 4. `archive` ends the actor first, which refuses while a ticket is being
////    worked, and `restore` marks the row before it starts one. Either order
////    leaves a stop halfway as an active project that is not running, which the
////    next boot starts again.
//// 5. `add_session` and `remove_session` move an ordinary session in or out.

import client/daemon/project_book.{type Book}
import client/daemon/project_host
import core/json.{type JsonValue}
import gleam/list
import gleam/option.{type Option}
import gleam/result
import storage/catalogue.{type Catalogue, type Project}

/// The most member sessions a project's record lists. `session_count` says how
/// many there are. With the bounds on the details it keeps the record inside
/// the daemon's 60,000-byte reply frame.
pub const listed_members = 200

/// Why a command on a project was refused.
pub type Refusal {
  /// A code of the control protocol, worded by the server.
  Coded(
    /// The code.
    code: String,
  )

  /// A code with a sentence a person can act on.
  InWords(
    /// The code.
    code: String,
    /// The sentence.
    words: String,
  )
}

/// A write of a project's details. A field that is `None` is left as it is.
pub type Change {
  Change(
    /// The revision the writer read.
    revision: Int,
    /// The new name.
    name: Option(String),
    /// The new description, empty to clear it.
    description: Option(String),
    /// The new instructions, empty to clear them.
    instructions: Option(String),
    /// The new routing note, empty to clear it.
    routing_note: Option(String),
  )
}

/// The commands on a project as a place. Each answers its reply body.
pub type Places {
  Places(
    /// The projects in one state. The error is a code of the control protocol.
    listed: fn(catalogue.ProjectState) -> Result(JsonValue, String),
    /// One project's record.
    record: fn(String) -> Result(JsonValue, Refusal),
    /// Changes a project's details.
    update: fn(String, Change) -> Result(JsonValue, Refusal),
    /// Archives a project.
    archive: fn(String) -> Result(JsonValue, Refusal),
    /// Restores an archived project.
    restore: fn(String) -> Result(JsonValue, Refusal),
    /// Puts a session, named second, in a project, named first.
    add_session: fn(String, String) -> Result(JsonValue, Refusal),
    /// Takes a session, named second, out of a project, named first.
    remove_session: fn(String, String) -> Result(JsonValue, Refusal),
  )
}

/// What these commands need of the daemon.
pub type Reach {
  Reach(
    /// The table of running projects.
    book: Book,
    /// Runs one catalogue operation in the registry's own turn. The error is
    /// the code for a registry that does not answer.
    in_catalogue: fn(fn(Catalogue) -> Result(Answer, catalogue.Error)) ->
      Result(Result(Answer, catalogue.Error), String),
    /// Starts a project's actor if it has none and opens its router. The
    /// caller holds the project.
    start: fn(Project) -> Result(Nil, String),
    /// How many tickets are being worked in a project that has no actor, read
    /// from its ledger without starting one. The caller holds the project.
    working: fn(Project) -> Result(Int, String),
    /// Stops a project's router session.
    stop_router: fn(Project) -> Result(Nil, String),
    /// The system clock in Unix milliseconds.
    now_ms: fn() -> Int,
    /// Whether a project may be started, or why not. A member of a team that is over
    /// may not (protocol-change/166).
    may_run: fn(Project) -> Result(Nil, String),
    /// Which service decides where a message goes before the router does, as the
    /// record says it, or none when the router decides alone.
    decision_service: Option(String),
  )
}

/// What a catalogue turn answers. One type for every operation lets `Reach`
/// hold one function for all of them.
pub type Answer {
  /// The operation wrote and has nothing to say.
  Done

  /// Projects as the catalogue holds them.
  Entries(
    /// Each project with its details and members.
    entries: List(Entry),
  )
}

/// A project with what the catalogue says about it.
pub type Entry {
  Entry(
    /// The project's row.
    project: Project,
    /// What the owner says about it.
    details: catalogue.ProjectDetails,
    /// Its member sessions, newest first.
    members: List(catalogue.ProjectMember),
  )
}

/// The commands over a daemon's registry and table.
///
/// ## Examples
///
/// ```gleam
/// // project_places.over(reach).record("p-1a2b3c")
/// ```
pub fn over(reach: Reach) -> Places {
  Places(
    listed: listed(reach, _),
    record: record(reach, _),
    update: fn(project, change) { update(reach, project, change) },
    archive: archive(reach, _),
    restore: restore(reach, _),
    add_session: fn(project, session) { add_session(reach, project, session) },
    remove_session: fn(project, session) {
      remove_session(reach, project, session)
    },
  )
}

/// Commands that know no project, for a control that serves only a board.
///
/// ## Examples
///
/// ```gleam
/// assert project_places.none().record("p-1")
///   == Error(project_places.Coded("not_found"))
/// ```
pub fn none() -> Places {
  let unknown = fn(_) { Error(Coded("not_found")) }
  let neither = fn(_, _) { Error(Coded("not_found")) }
  Places(
    listed: fn(_) { Ok(json.Object([#("projects", json.Array([]))])) },
    record: unknown,
    update: fn(_, _) { Error(Coded("not_found")) },
    archive: unknown,
    restore: unknown,
    add_session: neither,
    remove_session: neither,
  )
}

// --- reads -------------------------------------------------------------------

/// `projects.list`: every project in one state, running or not, in the
/// catalogue's order.
fn listed(
  reach: Reach,
  wanted: catalogue.ProjectState,
) -> Result(JsonValue, String) {
  let read =
    reach.in_catalogue(fn(store) {
      use all <- result.try(catalogue.projects(store))
      list.filter(all, fn(project) { project.state == wanted })
      |> list.try_map(entry_of(store, _))
      |> result.map(Entries)
    })

  // The actors are asked only now, with the registry's turn over.
  case read {
    Ok(Ok(Entries(entries))) ->
      Ok(
        json.Object([
          #("projects", json.Array(list.map(entries, row_json(reach, _)))),
        ]),
      )
    Ok(Ok(Done)) | Ok(Error(_)) -> Error("unavailable")
    Error(code) -> Error(code)
  }
}

/// `projects.get`, and the reply of every command that changes the record.
fn record(reach: Reach, id: String) -> Result(JsonValue, Refusal) {
  use entry <- result.map(entry(reach, id))
  let members =
    list.take(entry.members, listed_members)
    |> list.map(fn(member) {
      json.Object([
        #("session", json.String(member.session_id)),
        #("added_ms", json.Int(member.added_ms)),
      ])
    })

  json.Object(
    list.append(shared_fields(reach, entry), [
      #("instructions", json.String(entry.details.instructions)),
      #("routing_note", json.String(entry.details.routing_note)),
      #(
        "decision_service",
        option.map(reach.decision_service, json.String)
          |> option.unwrap(json.Null),
      ),
      #("revision", json.Int(entry.details.revision)),
      #("sessions", json.Array(members)),
    ]),
  )
}

/// The members a list row and a project's record have in common.
fn shared_fields(reach: Reach, entry: Entry) -> List(#(String, JsonValue)) {
  // A project runs exactly while the table holds a handle for it.
  let running = case project_book.get(reach.book, entry.project.id) {
    Ok(_) -> True
    Error(Nil) -> False
  }

  [
    #("id", json.String(entry.project.id)),
    #("name", json.String(entry.details.name)),
    #("description", json.String(entry.details.description)),
    #("state", json.String(state_word(entry.project.state))),
    #("running", json.Bool(running)),
    #("workspace", json.String(entry.project.workspace)),
    #("router_session", json.String(entry.project.router_session)),
    #("created_ms", json.Int(entry.project.created_ms)),
    #("session_count", json.Int(list.length(entry.members))),
  ]
}

/// One row of the list: the shared members and what the project's actor says of
/// its tickets. A project whose actor is down or silent lists with no counts.
fn row_json(reach: Reach, entry: Entry) -> JsonValue {
  // Only an actor has counts to give, and one that does not answer has none.
  let #(counts, needing) = case project_book.get(reach.book, entry.project.id) {
    Ok(handle) -> #(
      result.unwrap(project_host.counts(handle), []),
      result.unwrap(project_host.needing(handle), 0),
    )
    Error(Nil) -> #([], 0)
  }

  json.Object(
    list.append(shared_fields(reach, entry), [
      #("needs_person", json.Int(needing)),
      #(
        "counts",
        json.Object(
          list.map(counts, fn(count) { #(count.0, json.Int(count.1)) }),
        ),
      ),
    ]),
  )
}

/// The word the wire has for a project's state.
///
/// ## Examples
///
/// ```gleam
/// assert project_places.state_word(catalogue.ProjectArchived) == "archived"
/// ```
pub fn state_word(state: catalogue.ProjectState) -> String {
  case state {
    catalogue.ProjectActive -> "active"
    catalogue.ProjectArchived -> "archived"
  }
}

// --- writes ------------------------------------------------------------------

/// `projects.update`: writes the fields that were sent over the ones in force,
/// if the writer read those.
fn update(
  reach: Reach,
  id: String,
  change: Change,
) -> Result(JsonValue, Refusal) {
  use Nil <- result.try(
    written(reach, fn(store) {
      use project <- result.try(known(store, id))
      use held <- result.try(catalogue.project_details(store, project))
      catalogue.set_project_details(
        store,
        project,
        catalogue.ProjectDetails(
          name: option.unwrap(change.name, held.name),
          description: option.unwrap(change.description, held.description),
          instructions: option.unwrap(change.instructions, held.instructions),
          routing_note: option.unwrap(change.routing_note, held.routing_note),
          revision: change.revision,
        ),
      )
      |> result.replace(Nil)
    })
    |> result.map_error(fn(refusal) {
      case refusal {
        Coded("conflict") ->
          InWords(
            "conflict",
            "the project changed since you read it; read it again",
          )
        Coded(_) | InWords(..) -> refusal
      }
    }),
  )
  record(reach, id)
}

/// `projects.archive`: ends the project's actor, marks the project and stops
/// its router, all while it holds the project, so that no other request starts
/// an actor between the end and the mark. An archived project with no actor is
/// answered as it is, and nothing is started or stopped.
fn archive(reach: Reach, id: String) -> Result(JsonValue, Refusal) {
  use <- alone(reach, id)
  use found <- result.try(entry(reach, id))

  // The state is read under the hold, so a second archive finds the first's. An
  // archived project can still have an actor: a mark the registry was too busy
  // to answer in time counts as not written, the project is started again, and
  // the mark lands afterwards. Archiving again then ends that actor.
  case found.project.state, project_book.get(reach.book, id) {
    catalogue.ProjectArchived, Error(Nil) -> record(reach, id)
    catalogue.ProjectArchived, Ok(_) | catalogue.ProjectActive, _ ->
      put_away(reach, found.project)
  }
}

/// Archives a project the caller holds. The actor goes first because
/// only it can say that no ticket is being worked, and its answer and its end
/// are one turn. If the mark cannot be written the project is started again, so
/// a refusal leaves it as it was.
fn put_away(reach: Reach, project: Project) -> Result(JsonValue, Refusal) {
  // A project with no actor is judged by its ledger.
  use Nil <- result.try(case project_book.get(reach.book, project.id) {
    Ok(handle) -> retired(reach, project, handle)
    Error(Nil) -> at_rest(reach, project)
  })

  let marked =
    written_alone(reach, fn(store) {
      catalogue.archive_project(store, project.id)
    })

  // A mark that was not written leaves an active project, so it must run again.
  case marked {
    Error(refusal) -> {
      let _restarted = reach.start(project)
      Error(refusal)
    }

    // The router has nothing left to route. A router that will not stop now is
    // not started again by the next boot, so the project is archived either
    // way.
    Ok(Nil) -> {
      let _stopped = reach.stop_router(project)
      record(reach, project.id)
    }
  }
}

/// Asks a running project's actor to end. Silence is no refusal: the actor may
/// still end when it reads the request, and archiving again then finishes what
/// this call began.
fn retired(
  reach: Reach,
  project: Project,
  handle: project_host.Handle,
) -> Result(Nil, Refusal) {
  project_host.retire(handle)
  |> result.map(fn(_) { project_book.drop(reach.book, project.id) })
  |> result.map_error(fn(reason) {
    case reason == project_host.not_answering {
      True ->
        InWords(
          "unavailable",
          reason <> "; it may still stop, so archive it again",
        )
      False -> InWords("bad_request", reason)
    }
  })
}

/// Whether an active project with no actor may be archived. Its ledger decides,
/// as the actor would have. A project with a ticket being worked is refused and
/// started, because the refusal asks a person to stop or close the ticket and
/// only the actor can do that. One whose ledger cannot be read, or whose actor
/// will not start, is archived all the same, so that a project broken in either
/// way can still be put away.
fn at_rest(reach: Reach, project: Project) -> Result(Nil, Refusal) {
  case reach.working(project) {
    Ok(0) | Error(_) -> Ok(Nil)
    Ok(working) ->
      case reach.start(project) {
        Ok(Nil) ->
          Error(InWords("bad_request", project_host.still_working(working)))
        Error(_) -> Ok(Nil)
      }
  }
}

/// `projects.restore`: marks the project active and starts it from its ledger,
/// while it holds the project. The mark goes first, so a start that fails
/// leaves a project that is active and not running, which the list shows and
/// the next boot tries again.
fn restore(reach: Reach, id: String) -> Result(JsonValue, Refusal) {
  use <- alone(reach, id)
  use found <- result.try(entry(reach, id))

  // It is asked before the mark, or a project that can't run would be left active.
  use Nil <- result.try(
    reach.may_run(found.project)
    |> result.map_error(InWords("bad_request", _)),
  )
  use Nil <- result.try(
    written_alone(reach, fn(store) { catalogue.restore_project(store, id) }),
  )
  use Nil <- result.try(
    reach.start(found.project)
    |> result.map_error(fn(reason) {
      InWords(
        "unavailable",
        "the project is active again but did not start: " <> reason,
      )
    }),
  )
  record(reach, id)
}

/// Runs a command that starts or ends the project's actor with the project held
/// for it alone.
fn alone(
  reach: Reach,
  id: String,
  run: fn() -> Result(JsonValue, Refusal),
) -> Result(JsonValue, Refusal) {
  project_book.holding(reach.book, id, run)
  |> result.map_error(InWords("unavailable", _))
  |> result.flatten
}

/// `projects.add_session`: puts an ordinary session in a project, moving it out
/// of any other.
fn add_session(
  reach: Reach,
  id: String,
  session: String,
) -> Result(JsonValue, Refusal) {
  let now = reach.now_ms()
  written(reach, fn(store) {
    catalogue.add_project_member(store, id, session, now)
  })
  |> result.map(fn(_) { membership_json(id, session) })
  |> result.map_error(fn(refusal) {
    case refusal {
      Coded("conflict") ->
        InWords(
          "bad_request",
          "this session is a project's router or worker, so it cannot be moved",
        )
      Coded(_) | InWords(..) -> refusal
    }
  })
}

/// `projects.remove_session`: takes a member out of a project.
fn remove_session(
  reach: Reach,
  id: String,
  session: String,
) -> Result(JsonValue, Refusal) {
  written(reach, fn(store) {
    catalogue.remove_project_member(store, id, session)
  })
  |> result.map(fn(_) { membership_json(id, session) })
}

/// The reply of a membership command: the pair it named.
fn membership_json(project: String, session: String) -> JsonValue {
  json.Object([
    #("project", json.String(project)),
    #("session", json.String(session)),
  ])
}

// --- the catalogue -----------------------------------------------------------

/// One project's entry, or `not_found`.
fn entry(reach: Reach, id: String) -> Result(Entry, Refusal) {
  let read =
    reach.in_catalogue(fn(store) {
      use project <- result.try(known(store, id))
      use found <- result.map(entry_of(store, project))
      Entries([found])
    })

  // One project was asked for, so any other number of entries is not an answer.
  case read {
    Ok(Ok(Entries([found]))) -> Ok(found)
    Ok(Ok(Entries(_))) | Ok(Ok(Done)) -> Error(Coded("unavailable"))
    Ok(Error(error)) -> Error(refusal_of(error))
    Error(code) -> Error(Coded(code))
  }
}

/// A project with its details and members, read in the caller's turn.
fn entry_of(
  store: Catalogue,
  project: Project,
) -> Result(Entry, catalogue.Error) {
  use details <- result.try(catalogue.project_details(store, project))
  use members <- result.map(catalogue.project_members(store, project.id))
  Entry(project:, details:, members:)
}

/// A project that must exist.
fn known(store: Catalogue, id: String) -> Result(Project, catalogue.Error) {
  use found <- result.try(catalogue.project(store, id))
  option.to_result(found, catalogue.Missing)
}

/// Runs a write in one transaction of the registry's turn.
fn written(
  reach: Reach,
  write: fn(Catalogue) -> Result(Nil, catalogue.Error),
) -> Result(Nil, Refusal) {
  written_alone(reach, fn(store) {
    catalogue.atomic(store, fn() { write(store) })
  })
}

/// Runs a write that brings its own transaction.
fn written_alone(
  reach: Reach,
  write: fn(Catalogue) -> Result(Nil, catalogue.Error),
) -> Result(Nil, Refusal) {
  case reach.in_catalogue(fn(store) { write(store) |> result.replace(Done) }) {
    Ok(Ok(_)) -> Ok(Nil)
    Ok(Error(error)) -> Error(refusal_of(error))
    Error(code) -> Error(Coded(code))
  }
}

/// The code a catalogue error is on the wire. Only an owner's own text or an id
/// they named can be `Invalid` here, so it is the request that was bad.
fn refusal_of(error: catalogue.Error) -> Refusal {
  case error {
    catalogue.Missing -> Coded("not_found")
    catalogue.Conflict -> Coded("conflict")
    catalogue.Invalid(_) -> Coded("bad_request")
    catalogue.Unsupported | catalogue.Database(_) -> Coded("unavailable")
  }
}
