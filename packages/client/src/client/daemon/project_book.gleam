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
//// A supervisor runs a child's initialiser in its own turn, and a project's
//// initialiser replays its ledger. So each project has a supervisor of its own
//// under the daemon's one, and a project that is slow to start delays only the
//// next start of that project.
////
//// ## Who may start or end one
////
//// Finding that a project has no actor and starting one are two steps, and two
//// requests between them would put two writers on one ledger. An archive has
//// the same gap between the actor's end and the catalogue's mark. So a request
//// that starts or ends an actor first takes the project, with `holding`, and
//// everything it decided on stays true until it lets go.
////
//// The table grants the hold to one process at a time and the others wait in
//// the order they asked. It monitors the holder, so one that dies gives the
//// project to the next. Only the requests for that project wait: the table
//// answers lookups throughout, which matters because a session's builder makes
//// them inside the registry's turn. A crash's restart needs no hold, because
//// the dead actor's handle stays in the table until the new one replaces it.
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
import client/outliving
import client/project_lookup.{type Known}
import client/project_routines
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/otp/actor as otp_actor
import gleam/otp/factory_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import project/model
import telemetry/field
import telemetry/log.{type Logger}
import weft
import weft/actor

/// The table's address.
pub opaque type Book {
  Book(inbox: Subject(Message))
}

/// The supervisor one project's actors run under.
type Home =
  factory_supervisor.Supervisor(project_host.Config, Handle)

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

/// How long a request waits for a project that another request holds, in
/// milliseconds. A holder may be starting an actor, which is bounded at ten
/// seconds, after asking one to retire, which is bounded at ten more. The
/// terminal gives a command thirty seconds, so it still hears that it waited.
const hold_wait_ms = 20_000

/// How long a request waits for its turn and its own work together, in
/// milliseconds. The work goes on when the wait ends.
const held_work_ms = 90_000

type Message {
  Put(handle: Handle)
  Take(project: String, by: Pid, reply: Subject(Nil))
  Release(project: String, by: Pid)
  FindHome(project: String, reply: Subject(Result(Home, String)))
  Watch(config: project_host.Config, pid: Pid, handle: Handle)
  Get(project: String, reply: Subject(Result(Handle, Nil)))
  All(reply: Subject(List(Handle)))
  Drop(project: String, reply: Subject(Nil))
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
  RememberRoutine(
    project: String,
    routine: String,
    program: project_routines.Program,
    reply: Subject(Nil),
  )
  RecallRoutine(
    project: String,
    routine: String,
    reply: Subject(Result(project_routines.Program, Nil)),
  )
  RememberLookups(project: String, known: List(Known), reply: Subject(Nil))
  RecallLookups(project: String, reply: Subject(Result(List(Known), Nil)))
  SessionEnded(session: String, why: String)
  Stop(reply: Subject(Nil))
  ActorDown(down: process.Down)
  Restarted(config: project_host.Config, pid: Pid, handle: Handle)
  RestartFailed(project: String, reason: String)
}

/// What the table process keeps: the running projects' handles, the Mandate of
/// each ticket as `project/ticket`, the program of each approved routine under
/// the same kind of key, the lookup forms of each project, and what it needs to start a project's actor again.
type Table {
  Table(
    handles: Dict(String, Handle),
    mandates: Dict(String, model.Mandate),
    routines: Dict(String, project_routines.Program),
    lookups: Dict(String, List(Known)),
    watched: Dict(String, Watched),
    holds: Dict(String, Hold),
    homes: Dict(String, Home),
    supervisor: factory_supervisor.Supervisor(Nil, Home),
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

/// A project one process holds, and the processes waiting for it, first come
/// first.
type Hold {
  Hold(by: Pid, monitor: process.Monitor, waiting: List(#(Pid, Subject(Nil))))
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
    factory_supervisor.worker_child(start_home)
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
        routines: dict.new(),
        lookups: dict.new(),
        watched: dict.new(),
        holds: dict.new(),
        homes: dict.new(),
        supervisor: supervisor.data,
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
  Book(table.data)
}

/// Starts the supervisor for one project's actors, with nothing under it.
fn start_home(_: Nil) -> otp_actor.StartResult(Home) {
  factory_supervisor.worker_child(project_host.start_child)
  |> factory_supervisor.restart_strategy(supervision.Temporary)
  |> factory_supervisor.start
}

/// Starts a project's actor under the supervisor and records its handle. The
/// caller waits while the actor replays its ledger and performs what the last
/// run left queued, and its own ending afterwards, abnormal or not, changes
/// nothing for the actor. The table watches the actor from here on, and starts
/// it again from `config` if it crashes.
///
/// It starts an actor whether or not the project has one, so the caller holds
/// the project (`holding`) and has found that it has none.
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
  use home <- result.try(
    call.try_call(book.inbox, waiting: 2000, sending: FindHome(
      config.project,
      _,
    ))
    |> result.replace_error("the project table is not answering")
    |> result.flatten,
  )
  use started <- result.map(
    factory_supervisor.start_child(home, config)
    |> result.map_error(fn(error) {
      "the project actor did not start: " <> string.inspect(error)
    }),
  )
  process.send(book.inbox, Watch(config, started.pid, started.data))
  started.data
}

/// Runs `run` while this request alone may start or end the project's actor,
/// and answers what it returned. Requests for one project run one after the
/// other in the order they asked, and requests for others are not delayed. The
/// project need not exist yet.
///
/// `run` runs in a process of its own that outlives the caller. A request's
/// handler can be ended while an actor starts, and the supervisor would finish
/// that start with nobody left to record the handle. This way the work reaches
/// its end and lets go of the project whoever is still listening. A `run` that
/// panics lets go as well.
///
/// The error is a sentence for the caller: the project was still held when the
/// wait ended, in which case nothing ran, or `run` has not finished. `run` must
/// not take the same project again, since it would wait for itself.
///
/// ## Examples
///
/// ```gleam
/// // project_book.holding(book, "p-1a2b3c", fn() { project_book.get(book, "p-1a2b3c") })
/// ```
pub fn holding(
  book: Book,
  project: String,
  run: fn() -> a,
) -> Result(a, String) {
  outliving.wait_for(fn() { held(book, project, run) }, held_work_ms)
  |> result.flatten
  |> result.replace_error("the project is still being started or archived")
}

/// Waits for the project, runs the work and lets go. The release also follows a
/// wait that ended, because the grant may be on its way.
fn held(book: Book, project: String, run: fn() -> a) -> Result(a, Nil) {
  let by = process.self()
  let answer =
    call.try_call(book.inbox, waiting: hold_wait_ms, sending: Take(
      project,
      by,
      _,
    ))
    |> result.map(fn(_) { run() })
    |> result.replace_error(Nil)
  process.send(book.inbox, Release(project, by))
  answer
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

    Take(project, by, reply) ->
      actor.continue(take(table, project, #(by, reply)))
    Release(project, by) -> actor.continue(release(table, project, by))

    // Starting an empty supervisor does not wait on any project's actor.
    FindHome(project, reply) -> {
      let #(next, home) = home_of(table, project)
      process.send(reply, home)
      actor.continue(next)
    }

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

    // The project was retired. Dropping what the table watched with the handle
    // is what makes the actor's end, which arrives later, change nothing.
    Drop(project, reply) -> {
      process.send(reply, Nil)
      actor.continue(forget(table, project))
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

    // A program is acknowledged for the reason a Mandate is, and it never
    // changes, so a second word about a routine says what the first did.
    RememberRoutine(project, routine, program, reply) -> {
      process.send(reply, Nil)
      let key = mandate_key(project, routine)
      actor.continue(
        Table(..table, routines: dict.insert(table.routines, key, program)),
      )
    }
    RecallRoutine(project, routine, reply) -> {
      process.send(
        reply,
        dict.get(table.routines, mandate_key(project, routine)),
      )
      actor.continue(table)
    }

    // The forms move when the owner accepts one, so the last word counts.
    RememberLookups(project, known, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        Table(..table, lookups: dict.insert(table.lookups, project, known)),
      )
    }
    RecallLookups(project, reply) -> {
      process.send(reply, dict.get(table.lookups, project))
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

    // A watched actor or a holder ended. Only the process the table has for a
    // project counts, so the end of an actor it already replaced changes
    // nothing.
    ActorDown(process.ProcessDown(pid: pid, reason: reason, ..)) ->
      actor.continue(
        holder_ended(table, pid)
        |> actor_ended(pid, reason),
      )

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

/// Gives a project to the process that asks, or puts it behind the ones that
/// asked before.
fn take(table: Table, project: String, asker: #(Pid, Subject(Nil))) -> Table {
  // A project nobody holds is the asker's at once.
  case dict.get(table.holds, project) {
    Error(Nil) -> grant(table, project, [asker])
    Ok(hold) -> {
      let waiting = list.append(hold.waiting, [asker])
      Table(
        ..table,
        holds: dict.insert(table.holds, project, Hold(..hold, waiting:)),
      )
    }
  }
}

/// Gives a project to the first of the waiting processes, or to nobody. One
/// that has died since it asked is reported by its monitor at once, and the
/// next one gets the project then.
fn grant(
  table: Table,
  project: String,
  waiting: List(#(Pid, Subject(Nil))),
) -> Table {
  // With nobody waiting the project is free.
  case waiting {
    [] -> Table(..table, holds: dict.delete(table.holds, project))
    [#(by, reply), ..rest] -> {
      let monitor = process.monitor(by)
      process.send(reply, Nil)
      Table(
        ..table,
        holds: dict.insert(
          table.holds,
          project,
          Hold(by:, monitor:, waiting: rest),
        ),
      )
    }
  }
}

/// A process is done with a project: it held it, or it stopped waiting for it.
fn release(table: Table, project: String, by: Pid) -> Table {
  // Only the holder's release passes the project on. Any other is a waiter
  // that gave up its place.
  case dict.get(table.holds, project) {
    Error(Nil) -> table
    Ok(hold) if hold.by == by -> {
      process.demonitor_process(hold.monitor)
      grant(table, project, hold.waiting)
    }
    Ok(hold) -> {
      let waiting = list.filter(hold.waiting, fn(asker) { asker.0 != by })
      Table(
        ..table,
        holds: dict.insert(table.holds, project, Hold(..hold, waiting:)),
      )
    }
  }
}

/// Passes on every project the ended process held.
fn holder_ended(table: Table, pid: Pid) -> Table {
  dict.filter(table.holds, fn(_project, hold) { hold.by == pid })
  |> dict.fold(table, fn(so_far, project, hold) {
    grant(so_far, project, hold.waiting)
  })
}

/// The supervisor for a project's actors, started the first time it is asked
/// for.
fn home_of(table: Table, project: String) -> #(Table, Result(Home, String)) {
  case dict.get(table.homes, project) {
    Ok(home) -> #(table, Ok(home))
    Error(Nil) ->
      case factory_supervisor.start_child(table.supervisor, Nil) {
        Error(error) -> #(
          table,
          Error(
            "the project's supervisor did not start: " <> string.inspect(error),
          ),
        )
        Ok(started) -> #(
          Table(..table, homes: dict.insert(table.homes, project, started.data)),
          Ok(started.data),
        )
      }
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

  // The project was launched, so its supervisor is there.
  let #(_, home) = home_of(table, config.project)
  let _witnessed =
    weft.new([
      fn() {
        let started = {
          use home <- result.try(home)
          factory_supervisor.start_child(home, config)
          |> result.map_error(string.inspect)
        }

        // Either answer reaches the table, which owns what happens next: the
        // new handle replaces the dead one, or the project is given up.
        let answer = case started {
          Ok(started) -> Restarted(config, started.pid, started.data)
          Error(reason) -> RestartFailed(config.project, reason)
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

/// Forgets a project whose actor was retired, and returns once it has, so that
/// a start that follows finds no stale handle and makes a new actor.
///
/// ## Examples
///
/// ```gleam
/// // project_book.drop(book, "p-1a2b3c")
/// ```
pub fn drop(book: Book, project: String) -> Nil {
  call.try_call(book.inbox, waiting: 2000, sending: Drop(project, _))
  |> result.unwrap(Nil)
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

/// Records the program of a routine the owner approved, and returns once the
/// table has it, for the reason `remember` does.
///
/// ## Examples
///
/// ```gleam
/// // project_book.remember_routine(book, "p-1a2b3c", "c-9", program)
/// ```
pub fn remember_routine(
  book: Book,
  project: String,
  routine: String,
  program: project_routines.Program,
) -> Nil {
  call.try_call(book.inbox, waiting: 2000, sending: RememberRoutine(
    project,
    routine,
    program,
    _,
  ))
  |> result.unwrap(Nil)
}

/// The program the project's actor told the table for a routine. A session
/// builder reads it while the actor may be busy, as it reads a Mandate.
///
/// ## Examples
///
/// ```gleam
/// // project_book.recall_routine(book, "p-1a2b3c", "c-9")
/// ```
pub fn recall_routine(
  book: Book,
  project: String,
  routine: String,
) -> Result(project_routines.Program, Nil) {
  call.try_call(book.inbox, waiting: 2000, sending: RecallRoutine(
    project,
    routine,
    _,
  ))
  |> result.replace_error(Nil)
  |> result.flatten
}

/// Records the forms a project knows of the tools its router may look things up
/// with, and returns once the table has them, for the reason `remember` does.
///
/// ## Examples
///
/// ```gleam
/// // project_book.remember_lookups(book, "p-1a2b3c", known)
/// ```
pub fn remember_lookups(
  book: Book,
  project: String,
  known: List(Known),
) -> Result(Nil, String) {
  call.try_call(book.inbox, waiting: 2000, sending: RememberLookups(
    project,
    known,
    _,
  ))
  |> result.replace_error("the project table is not answering")
}

/// The forms the project's actor told the table, for a session builder. An actor tells
/// the table as it starts, even when it knows none, so a project the table has not
/// heard from is an error, as a table that does not answer is. An empty list in
/// either place would let a changed tool pass for a new one.
///
/// ## Examples
///
/// ```gleam
/// // project_book.recall_lookups(book, "p-1a2b3c")
/// ```
pub fn recall_lookups(
  book: Book,
  project: String,
) -> Result(List(Known), String) {
  call.try_call(book.inbox, waiting: 2000, sending: RecallLookups(project, _))
  |> result.replace_error("the project table is not answering")
  |> result.try(result.replace_error(
    _,
    "project " <> project <> " has not said which lookups it knows",
  ))
}
