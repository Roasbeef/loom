//// The daemon's table of running project actors, and the supervisor that owns
//// them.
////
//// A session's builder runs inside the registry, long before it is known
//// which projects exist, and a project's actor needs the registry to create
//// sessions. A table in a process of its own breaks that circle: the daemon
//// starts it first, the builder asks it for a project's handle when it builds
//// a router or a worker, and `client/daemon/project_start` fills it as actors
//// start. The table holds handles and nothing else; a project's state lives in
//// its actor and its ledger.
////
//// ## Who owns an actor
////
//// A project's actor is the only writer of its ledger, so it must not end
//// because of a process that merely asked for it. An actor started with a plain
//// `start` is linked to its caller, which in the daemon is the handler of a
//// control request or of the boot that reopens projects, and a handler that
//// ends abnormally takes every link down with it: one failed request would
//// stop a project's board and every ticket's worker with it, and nothing
//// would start it again.
////
//// So `start` also starts a supervisor, linked to the daemon's own process,
//// and `launch` starts each actor as that supervisor's child. What the
//// supervisor guarantees is that an actor lives as long as the daemon, whoever
//// asked for it.
////
//// ## When an actor crashes
////
//// The children are temporary, so the supervisor never restarts one itself. A
//// supervisor that gave up on a crash-looping child would end, and being linked
//// to the daemon it would take every project and the daemon with it. The table
//// makes that call instead, one project at a time.
////
//// A project's state is its ledger: the engine's events and the effect rows
//// are all on disk, and starting an actor replays them, queues the reopens of
//// the sessions its assignments hold, and performs what was left due. So a
//// crashed actor loses nothing that a new one cannot rebuild, and the table
//// only has to start one. The table monitors each actor it launched. When one
//// ends abnormally it starts the actor again from the same `Config` under the
//// same supervisor, in a weft task, because the replay can take seconds and the
//// table never waits on one. The stale handle stays in the table until the new
//// one replaces it: a caller in the gap asks a dead address and is told so at
//// once, and no request can start a second writer on the ledger.
////
//// A project that crashes more than `Restarts.budget` times within
//// `Restarts.window_ms`, or whose ledger the engine refuses on replay, is not
//// started again. The table logs an error naming the project, drops its handle,
//// and the board reads it as not running. The next boot or the next request
//// that creates the project starts it afresh with an empty history, which is a
//// person's act and not a loop.

import broker/internal/call
import client/daemon/project_host.{type Handle}
import client/internal/ffi_os
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import project/model
import telemetry/field
import telemetry/log.{type Logger}
import weft
import weft/actor

/// The table's address, and the supervisor the actors it lists run under.
pub opaque type Book {
  Book(
    inbox: Subject(Message),
    actors: factory_supervisor.Supervisor(project_host.Config, Handle),
  )
}

/// How many times the table starts a project's crashed actor again before it
/// gives the project up.
pub type Restarts {
  Restarts(
    /// The most restarts within one window. The next crash after them is final.
    budget: Int,
    /// The length of the window in milliseconds, counted back from a crash.
    window_ms: Int,
  )
}

/// Three restarts in five minutes. A crash that a fresh replay cures is
/// cured by the first, and a project that crashes four times in that span is
/// crashing on what its ledger holds, which another replay will not change.
pub const default_restarts = Restarts(budget: 3, window_ms: 300_000)

type Message {
  Put(handle: Handle)
  Watch(config: project_host.Config, pid: Pid, handle: Handle)
  Get(project: String, reply: Subject(Result(Handle, Nil)))
  All(reply: Subject(List(Handle)))
  Remember(
    project: String,
    ticket: String,
    mandate: model.Mandate,
    reply: Subject(Nil),
  )
  Recall(
    project: String,
    ticket: String,
    reply: Subject(Result(model.Mandate, Nil)),
  )
  SessionEnded(session: String, why: String)
  Stop(reply: Subject(Nil))
  ActorDown(down: process.Down)
  Restarted(config: project_host.Config, pid: Pid, handle: Handle)
  RestartFailed(project: String, reason: String)
}

/// What the table process keeps: the running projects' handles, the Mandate of
/// each ticket as `project/ticket`, and what it needs to start a project's
/// actor again.
type Table {
  Table(
    handles: Dict(String, Handle),
    mandates: Dict(String, model.Mandate),
    watched: Dict(String, Watched),
    actors: factory_supervisor.Supervisor(project_host.Config, Handle),
    inbox: Subject(Message),
    logger: Logger,
    restarts: Restarts,
  )
}

/// An actor the table started and can start again: the `Config` it was
/// started with, the process whose end the table is watching, and when it
/// crashed lately, newest first.
type Watched {
  Watched(config: project_host.Config, pid: Pid, crashes: List(Int))
}

/// Starts the table and the supervisor for the project actors, linked to the
/// caller, with the default restart budget and no log. The daemon calls it
/// once from its own process, so both live as long as the daemon does.
///
/// ## Examples
///
/// ```gleam
/// // project_book.start()
/// ```
pub fn start() -> Result(Book, String) {
  start_with(log.discard(), default_restarts)
}

/// Starts the table like `start`, with the logger that reports a crash and a
/// project given up, and the budget that decides when to give up.
///
/// ## Examples
///
/// ```gleam
/// // project_book.start_with(logger, project_book.default_restarts)
/// ```
pub fn start_with(logger: Logger, restarts: Restarts) -> Result(Book, String) {
  use supervisor <- result.try(
    factory_supervisor.worker_child(project_host.start_child)
    |> factory_supervisor.restart_strategy(supervision.Temporary)
    |> factory_supervisor.start
    |> result.map_error(fn(error) {
      "the project supervisor did not start: " <> string.inspect(error)
    }),
  )
  use table <- result.map(
    actor.new_with_initialiser(1000, fn(inbox) {
      // The table hears the actors it watches as well as its own inbox.
      let selector =
        process.new_selector()
        |> process.select(inbox)
        |> process.select_monitors(ActorDown)
      actor.initialised(Table(
        handles: dict.new(),
        mandates: dict.new(),
        watched: dict.new(),
        actors: supervisor.data,
        inbox:,
        logger:,
        restarts:,
      ))
      |> actor.selecting(selector)
      |> actor.returning(inbox)
      |> Ok
    })
    |> actor.on_message(handle)
    |> actor.start
    |> result.map_error(fn(_) { "the project table did not start" }),
  )
  Book(table.data, supervisor.data)
}

/// Starts a project's actor under the supervisor and records its handle. The
/// caller waits while the actor replays its ledger and performs what the last
/// run left queued, and its own ending afterwards, abnormal or not, changes
/// nothing for the actor. The table watches the actor from here on, and starts
/// it again from `config` if it crashes.
///
/// ## Examples
///
/// ```gleam
/// // project_book.launch(book, config)
/// ```
pub fn launch(
  book: Book,
  config: project_host.Config,
) -> Result(Handle, String) {
  use started <- result.map(
    factory_supervisor.start_child(book.actors, config)
    |> result.map_error(fn(error) {
      "the project actor did not start: " <> string.inspect(error)
    }),
  )
  process.send(book.inbox, Watch(config, started.pid, started.data))
  started.data
}

/// The table's message handler. It never waits on a project's actor, so a
/// lookup cannot wait on a project that is busy or stopped. It only casts to
/// one, for `SessionEnded`.
fn handle(table: Table, message: Message) -> actor.Next(Table, Message) {
  // A put replaces any earlier handle for the project. A handle put by hand is
  // not watched: only `launch` gives the table what it needs to start an
  // actor again.
  case message {
    Put(found) ->
      actor.continue(
        Table(
          ..table,
          handles: dict.insert(table.handles, found.project, found),
        ),
      )

    // A launched actor is a fresh start of its project, so its crash history
    // starts empty and the table begins to watch its process.
    Watch(config, pid, found) ->
      actor.continue(watch(table, Watched(config:, pid:, crashes: []), found))
    Get(project, reply) -> {
      process.send(reply, dict.get(table.handles, project))
      actor.continue(table)
    }
    All(reply) -> {
      process.send(reply, dict.values(table.handles))
      actor.continue(table)
    }

    // The actor waits for the acknowledgement, so a Mandate it has told the
    // table is there before the actor starts or opens any session.
    Remember(project, ticket, mandate, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        Table(
          ..table,
          mandates: dict.insert(
            table.mandates,
            mandate_key(project, ticket),
            mandate,
          ),
        ),
      )
    }
    Recall(project, ticket, reply) -> {
      process.send(
        reply,
        dict.get(table.mandates, mandate_key(project, ticket)),
      )
      actor.continue(table)
    }

    // The session may belong to any project, or to none, and the table cannot
    // tell which without asking the registry that is ringing the bell. So every
    // project's actor is told and the one with an assignment on the session
    // acts. The sends are casts: a project that is busy delays nothing here.
    SessionEnded(session, why) -> {
      dict.each(table.handles, fn(_project, found) {
        project_host.session_gone(found, session, why)
      })
      actor.continue(table)
    }

    // The table ends normally, and with it every monitor it held, so nothing it
    // watched is started again.
    Stop(reply) -> {
      process.send(reply, Nil)
      actor.stop()
    }

    // A watched actor ended. Only the process the table holds for a project
    // counts, so the end of an actor it already replaced changes nothing.
    ActorDown(process.ProcessDown(pid: pid, reason: reason, ..)) ->
      actor.continue(actor_ended(table, pid, reason))

    // A monitor on a pid is never a port's, so no port ends here.
    ActorDown(process.PortDown(..)) -> actor.continue(table)

    // The new actor has replayed the ledger, and its handle takes over the
    // name the dead one held. The crash history stays with the project.
    Restarted(config, pid, found) -> {
      // A project the table no longer knows has no history to keep.
      let crashes = case dict.get(table.watched, config.project) {
        Ok(earlier) -> earlier.crashes
        Error(Nil) -> []
      }

      actor.continue(watch(table, Watched(config:, pid:, crashes:), found))
    }

    // A start that fails is the ledger not opening or the engine refusing it,
    // and another try meets the same.
    RestartFailed(project, reason) ->
      actor.continue(give_up(table, project, "the restart failed: " <> reason))
  }
}

/// Records a project's handle and starts watching the process behind it.
fn watch(table: Table, watched: Watched, found: Handle) -> Table {
  let _monitor = process.monitor(watched.pid)
  Table(
    ..table,
    handles: dict.insert(table.handles, found.project, found),
    watched: dict.insert(table.watched, found.project, watched),
  )
}

/// The project whose current actor is `pid`, if the table holds one.
fn watched_by(table: Table, pid: Pid) -> Result(#(String, Watched), Nil) {
  dict.to_list(table.watched)
  |> list.find(fn(entry) { { entry.1 }.pid == pid })
}

/// An actor's process ended. An end the actor or its supervisor chose leaves
/// the project not running. Any other end is a crash, which the ledger makes
/// harmless to repeat up to the budget.
fn actor_ended(table: Table, pid: Pid, reason: process.ExitReason) -> Table {
  case watched_by(table, pid) {
    Error(Nil) -> table
    Ok(#(project, watched)) ->
      case is_crash(reason) {
        True -> crashed(table, project, watched, reason)
        False -> forget(table, project)
      }
  }
}

/// Whether an exit reason is a fault. A normal exit is the actor's own choice,
/// and `shutdown` is the supervisor stopping its children as the daemon goes
/// down, which no supervisor can follow with a start.
fn is_crash(reason: process.ExitReason) -> Bool {
  case reason {
    process.Normal -> False
    process.Killed -> True
    process.Abnormal(why) ->
      decode.run(why, atom.decoder()) != Ok(atom.create("shutdown"))
  }
}

/// Counts a crash against the project's window and either starts the actor
/// again or gives the project up.
fn crashed(
  table: Table,
  project: String,
  watched: Watched,
  reason: process.ExitReason,
) -> Table {
  let now = ffi_os.system_time_ms()
  let window = table.restarts.window_ms
  let recent = [
    now,
    ..list.filter(watched.crashes, fn(at) { now - at < window })
  ]

  // The crash that spends the budget is final: `budget` restarts have already
  // followed the earlier ones.
  case list.drop(recent, table.restarts.budget) {
    [_, ..] ->
      give_up(
        table,
        project,
        "it crashed more than "
          <> int.to_string(table.restarts.budget)
          <> " times within the restart window",
      )
    [] -> {
      log.warn(table.logger, "project.actor_crashed", [
        field.ident(key: "project", value: project),
        field.text(key: "reason", value: string.inspect(reason)),
      ])
      restart(table, watched.config)
      Table(
        ..table,
        watched: dict.insert(
          table.watched,
          project,
          Watched(..watched, crashes: recent),
        ),
      )
    }
  }
}

/// Starts the actor again in a task of its own, from the same `Config`. The
/// replay inside the start can take seconds and the table never waits, so the
/// task answers with a message. The task has no deadline of its own: the start
/// is bounded by the actor's ten second initialiser, and a task killed
/// mid-call would send no answer and leave a running actor nobody holds.
fn restart(table: Table, config: project_host.Config) -> Nil {
  let inbox = table.inbox
  let actors = table.actors
  let _witnessed =
    weft.new([
      fn() {
        // Either answer reaches the table, which owns what happens next: the
        // new handle replaces the dead one, or the project is given up.
        let answer = case factory_supervisor.start_child(actors, config) {
          Ok(started) -> Restarted(config, started.pid, started.data)
          Error(error) -> RestartFailed(config.project, string.inspect(error))
        }

        process.send(inbox, answer)
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// Stops restarting a project: logs why at error level, and drops its handle
/// so the board reads it as not running and callers are told at once instead
/// of asking a dead address.
fn give_up(table: Table, project: String, why: String) -> Table {
  log.error(table.logger, "project.actor_given_up", [
    field.ident(key: "project", value: project),
    field.text(key: "reason", value: why),
  ])
  forget(table, project)
}

/// Drops a project's handle and what the table kept to restart it.
fn forget(table: Table, project: String) -> Table {
  Table(
    ..table,
    handles: dict.delete(table.handles, project),
    watched: dict.delete(table.watched, project),
  )
}

// A project id is `p-` and hex digits, so a slash cannot appear in it and the
// pair cannot collide with another pair.
fn mandate_key(project: String, ticket: String) -> String {
  project <> "/" <> ticket
}

/// Ends the table and returns once it has, so that an actor ended after this
/// is not started again. A test that simulates a daemon's death by killing its
/// project actors calls it first: a real daemon's table dies with the daemon,
/// and one that outlived its actors would restart them under a ledger the next
/// daemon has already opened.
///
/// ## Examples
///
/// ```gleam
/// // project_book.stop(book)
/// ```
pub fn stop(book: Book) -> Nil {
  call.try_call(book.inbox, waiting: 2000, sending: Stop)
  |> result.unwrap(Nil)
}

/// Records a running project's handle, replacing an earlier one.
///
/// ## Examples
///
/// ```gleam
/// // project_book.put(book, handle)
/// ```
pub fn put(book: Book, found: Handle) -> Nil {
  process.send(book.inbox, Put(found))
}

/// The handle of a running project.
///
/// ## Examples
///
/// ```gleam
/// // project_book.get(book, "p-1a2b3c")
/// ```
pub fn get(book: Book, project: String) -> Result(Handle, Nil) {
  call.try_call(book.inbox, waiting: 2000, sending: Get(project, _))
  |> result.replace_error(Nil)
  |> result.flatten
}

/// Every running project's handle, in no order.
///
/// ## Examples
///
/// ```gleam
/// // project_book.all(book)
/// ```
pub fn all(book: Book) -> List(Handle) {
  call.try_call(book.inbox, waiting: 2000, sending: All)
  |> result.unwrap([])
  |> list.sort(fn(a, b) { string.compare(a.project, b.project) })
}

/// Tells every running project that a session is no longer running, for the
/// registry's end bell (`manager.on_session_ended`). It is a cast, because the
/// bell rings inside the registry's turn and must not wait. Only the project
/// whose assignment is bound to the session does anything with it.
///
/// ## Examples
///
/// ```gleam
/// // project_book.session_ended(book, "0198...", "the session was stopped")
/// ```
pub fn session_ended(book: Book, session: String, why: String) -> Nil {
  process.send(book.inbox, SessionEnded(session, why))
}

/// Records the Mandate a project's ticket holds, and returns once the table
/// has it. The project's actor calls it, and the answer is waited for so that
/// the Mandate is readable before the actor starts or opens the ticket's
/// worker.
///
/// ## Examples
///
/// ```gleam
/// // project_book.remember(book, "p-1a2b3c", "t-c1", mandate)
/// ```
pub fn remember(
  book: Book,
  project: String,
  ticket: String,
  mandate: model.Mandate,
) -> Nil {
  call.try_call(book.inbox, waiting: 2000, sending: Remember(
    project,
    ticket,
    mandate,
    _,
  ))
  |> result.unwrap(Nil)
}

/// The Mandate the project's actor told the table for a ticket. It is read
/// without calling into any actor, which is what lets a session builder use it
/// while the actor waits for that build.
///
/// ## Examples
///
/// ```gleam
/// // project_book.recall(book, "p-1a2b3c", "t-c1")
/// ```
pub fn recall(
  book: Book,
  project: String,
  ticket: String,
) -> Result(model.Mandate, Nil) {
  call.try_call(book.inbox, waiting: 2000, sending: Recall(project, ticket, _))
  |> result.replace_error(Nil)
  |> result.flatten
}
