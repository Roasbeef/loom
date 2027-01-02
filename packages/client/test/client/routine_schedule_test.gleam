//// Schedules of the project's actor and its routines' sessions, drawn from seeds.
////
//// The actor decides from its ledger that a run begins or is given up, and tasks
//// of their own open and stop the session that the run is in. So what the ledger
//// says and what the sessions do move apart, and only some orders bring that out.
//// Here the real actor runs against sessions that this module plays. Every launch
//// and every stop is held until the schedule answers it, the clock moves only when
//// the schedule moves it, and a wait ends on a process's own end, so a seed gives
//// the same run each time.
////
//// The sessions keep the registry's rules: a stop is admitted at once and the
//// session is gone later, its end is reported when it is gone, and nothing opens
//// while it stops. The tasks' deadlines are kept too, by answering what is held
//// before the clock passes them.
////
//// What must hold after every step is `sound`, and `heal` says that a routine that
//// is still approved runs to its end once nothing goes wrong any more.

import client/daemon/project_host
import client/internal/ffi_os
import client/peer_mail
import client/project_handover
import client/project_records
import client/project_routines.{type Routine}
import client/project_settings
import core/json
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import simplifile
import support/clock_dial
import support/project_ports
import tools/project as tools

/// The first seed. The others follow it.
const seed = 20_261_231

const schedules = 40

const steps = 150

const minute = 60_000

/// How long a launch or a stop may stay held. The actor's tasks have five minutes.
const held_ms = 240_000

const program = "import cap/report\npub fn main() { report.text(\"\") }"

// --- the sessions ---------------------------------------------------------------------

/// The session of one routine, as the registry would have it.
type Session {
  Gone

  /// Open, with the run whose program goes in it, if one does.
  Open(run: Option(Int))

  /// A stop was admitted and the session is not gone yet.
  Stopping
}

/// What a task of the actor's asks for, which waits for the schedule.
type Held {
  Launch(
    run: project_host.RoutineRun,
    task: Pid,
    answer: Subject(Result(String, String)),
  )
  Stop(routine: String, task: Pid, answer: Subject(Nil))
}

/// How often the cases that matter came up, so that a swarm which never reaches
/// them fails.
type Reached {
  Reached(
    given_up: Int,
    end_after_next: Int,
    approved_again: Int,
    finished: Int,
  )
}

type World {
  World(
    handle: project_host.Handle,
    dial: clock_dial.Dial,
    asked: Subject(Held),
    /// What is held, oldest first, and since when.
    held: List(#(Int, Held)),
    sessions: Dict(String, Session),
    random: Int,
    seed: Int,
    reached: Reached,
  )
}

fn world(seed: Int) -> World {
  let directory =
    "build/routine-schedule-"
    <> int.to_string(seed)
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete(directory)
  let assert Ok(Nil) = bootstrap.ensure_private_directory("build")
    as "the build directory exists"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "the scratch directory is made"
  let asked = process.new_subject()
  let dial = clock_dial.start(1_000_000)
  let ports =
    project_host.Ports(
      ..project_ports.inert(),
      now_ms: fn() { clock_dial.now(dial) },
      run_routine: fn(run) {
        let answer = process.new_subject()
        process.send(asked, Launch(run, process.self(), answer))
        process.receive_forever(answer)
      },
      rest_routine: fn(routine) {
        let answer = process.new_subject()
        process.send(asked, Stop(routine, process.self(), answer))
        process.receive_forever(answer)
      },
      endpoint_of: fn(session) {
        Ok(peer_mail.Endpoint(session, fn(_) { Ok(json.Null) }))
      },
    )

  // The actor's own tick never comes, because the schedule asks for each one.
  let assert Ok(handle) =
    project_host.start(
      project_host.Config(
        unchecked: project_handover.HoldUnchecked,
        project: "p1",
        workspace: "/work/repo",
        router_session: "router-1",
        ledger_path: directory <> "/ledger.db",
        max_workers: 4,
        tick_ms: 3_600_000,
        router_turn_ms: 3_600_000,
        policy: project_host.Policy(
          ..project_host.idle_policy,
          check: None,
          publish: project_settings.PublishOff,
        ),
        ports: fn() { ports },
      ),
    )
    as "the actor starts"

  // The shortest gap and the usual limit, where a run is given up when the next is
  // due already.
  list.each(["first", "second", "third"], fn(name) {
    let assert Ok(_) =
      project_host.create_routine(
        handle,
        project_routines.Draft(
          name:,
          source: program,
          every_minutes: project_routines.min_every_minutes,
          within_minutes: None,
          hosts: [],
          agents: project_routines.StartsNone,
        ),
        "owner",
      )
      as "the owner makes a routine"
  })
  World(
    handle:,
    dial:,
    asked:,
    held: [],
    sessions: dict.new(),
    random: seed,
    seed:,
    reached: Reached(0, 0, 0, 0),
  )
}

/// The routines as the ledger has them, which also waits until the actor has
/// handled everything it was sent before.
fn routines(world: World) -> List(Routine) {
  let assert Ok(all) = project_host.routines(world.handle)
    as "the actor answers"
  all
}

fn session(world: World, id: String) -> Session {
  dict.get(world.sessions, id) |> result.unwrap(Gone)
}

fn with_session(world: World, id: String, session: Session) -> World {
  World(..world, sessions: dict.insert(world.sessions, id, session))
}

/// A number below `bound`, and the world with the next state of the generator.
fn draw(world: World, bound: Int) -> #(World, Int) {
  let next = { world.random * 1_103_515_245 + 12_345 } % 2_147_483_648
  #(World(..world, random: next), next / 65_536 % bound)
}

// --- the steps ------------------------------------------------------------------------

/// Takes in what the actor's tasks ask for. How many there are follows from the
/// ledger, so a stop that is missing or one too many fails here.
fn collect(world: World, count: Int) -> World {
  case count {
    0 -> world
    _ -> {
      let assert Ok(asked) = process.receive(world.asked, 5000)
        as "a task asks for what the ledger says"
      World(
        ..world,
        held: list.append(world.held, [
          #(clock_dial.now(world.dial), asked),
        ]),
      )
      |> collect(count - 1)
    }
  }
}

/// Ticks the actor, and takes in a launch for each run that began and a stop for
/// each that was given up.
fn tick(world: World) -> World {
  let before = routines(world)
  project_host.tick_now(world.handle)
  let after = routines(world)
  let counts =
    list.map(after, fn(routine) {
      let assert Ok(was) = project_routines.find(before, routine.id)
        as "no tick makes a routine"
      let began = routine.runs - was.runs

      // A run that ended in a tick was given up in it, whether or not the next one
      // began at once.
      let given_up = case
        project_routines.is_going(was),
        project_routines.is_going(routine) && began == 0
      {
        True, False -> 1
        True, True | False, _ -> 0
      }
      #(began, given_up)
    })
  let given_up = int.sum(list.map(counts, fn(count) { count.1 }))
  let reached =
    Reached(..world.reached, given_up: world.reached.given_up + given_up)

  World(..world, reached:)
  |> collect(int.sum(list.map(counts, fn(count) { count.0 })) + given_up)
}

/// Waits for a task's own end, so that what it sent has reached the actor.
fn over(task: Pid, answer: fn() -> Nil) -> Nil {
  let watch = process.monitor(task)
  answer()
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(_) { Nil })
    |> process.selector_receive(5000)
    as "the task ends once it is answered"
  Nil
}

/// Answers one thing that is held. The registry refuses to open a session while it
/// stops, and refuses every session when it is `full`.
fn answer(world: World, entry: #(Int, Held), full: Bool) -> World {
  let left = list.filter(world.held, fn(other) { other != entry })
  case entry.1 {
    Stop(routine:, task:, answer:) -> {
      let next = case session(world, routine) {
        Gone -> Gone
        Stopping -> Stopping
        Open(run:) -> {
          // Only a run that the ledger has given up may be stopped.
          let waited = case run {
            Some(run) -> project_routines.awaits(routines(world), routine, run)
            None -> False
          }
          assert !waited
            as told(world, "a stop ends the run that is waited for")
          Stopping
        }
      }
      over(task, fn() { process.send(answer, Nil) })
      with_session(World(..world, held: left), routine, next)
    }
    Launch(run:, task:, answer:) ->
      case session(world, run.routine), full {
        Stopping, _ | _, True -> {
          over(task, fn() { process.send(answer, Error("it did not open")) })
          World(..world, held: left)
        }
        found, False -> {
          assert found == Gone || found == Open(None)
            as told(world, "a run begins in a session where another still goes")
          over(task, fn() { process.send(answer, Ok("s-" <> run.routine)) })
          with_session(
            World(..world, held: left),
            run.routine,
            Open(Some(run.run)),
          )
        }
      }
  }
}

fn stop_is_held(world: World, id: String) -> Bool {
  use entry <- list.any(world.held)
  case entry.1 {
    Stop(routine:, ..) -> routine == id
    Launch(..) -> False
  }
}

/// The session is gone, and the registry says so.
fn gone(world: World, id: String) -> World {
  let next_is_held =
    list.any(world.held, fn(entry) {
      case entry.1 {
        Launch(run:, ..) -> run.routine == id
        Stop(..) -> False
      }
    })

  // The case that needs care: the next run is written down already.
  let reached = case next_is_held {
    True ->
      Reached(..world.reached, end_after_next: world.reached.end_after_next + 1)
    False -> world.reached
  }
  project_host.session_gone(world.handle, "s-" <> id, "it was stopped")
  with_session(World(..world, reached:), id, Gone)
}

/// The program ends, and then the turn that ran it does.
fn finish(
  world: World,
  id: String,
  run: Int,
  outcome: project_routines.Outcome,
) -> World {
  project_host.routine_finished(
    world.handle,
    id,
    run,
    outcome,
    tools.Reported(""),
  )
  let world = with_session(world, id, Open(None))
  let going =
    project_routines.find(routines(world), id)
    |> result.map(project_routines.is_going)
  project_host.routine_turn_ended(world.handle, id)

  // The actor lets the session go unless another run is waited for, and asks once.
  let reached = Reached(..world.reached, finished: world.reached.finished + 1)
  World(..world, reached:)
  |> collect(case going, stop_is_held(world, id) {
    Ok(True), _ | _, True -> 0
    Ok(False), False | Error(Nil), False -> 1
  })
}

/// Moves the clock. The tasks that would pass their deadline are answered first,
/// and a session that is stopping for one of them is gone by then.
fn move(world: World, by: Int) -> World {
  let now = clock_dial.now(world.dial)
  let late = list.filter(world.held, fn(entry) { now + by - entry.0 > held_ms })
  let world =
    list.fold(late, world, fn(world, entry) {
      let routine = case entry.1 {
        Launch(run:, ..) -> run.routine
        Stop(routine:, ..) -> routine
      }
      let world = case session(world, routine) {
        Stopping -> gone(world, routine)
        Gone | Open(..) -> world
      }
      answer(world, entry, False)
    })
  clock_dial.advance(world.dial, by)
  world
}

/// One step, whatever the seed says. A step that has nothing to act on is a tick.
fn step(world: World) -> World {
  let #(world, which) = draw(world, 12)
  let #(world, pick) = draw(world, 97)
  let all = routines(world)
  let assert Ok(routine) = list.drop(all, pick % 3) |> list.first
    as "there are three routines"
  let id = routine.id
  case which, session(world, id) {
    0, _ | 1, _ -> move(world, minute * { 1 + pick % 3 }) |> tick
    2, _ -> move(world, 16 * minute) |> tick
    3, _ | 4, _ | 5, _ ->
      case list.drop(world.held, pick % int.max(list.length(world.held), 1)) {
        [entry, ..] -> answer(world, entry, pick % 11 == 0)
        [] -> tick(world)
      }
    6, Open(run: Some(run)) -> finish(world, id, run, project_routines.Quiet)
    7, Open(run: Some(run)) ->
      finish(world, id, run, project_routines.Said("two new issues"))
    8, Open(run: Some(run)) ->
      finish(world, id, run, project_routines.Failed("no such host"))
    9, Stopping -> gone(world, id)

    // A session may also die by itself.
    9, Open(..) if pick % 5 == 0 -> gone(world, id)
    10, _ -> {
      project_host.router_run_ended(world.handle, clock_dial.now(world.dial))
      tick(world)
    }
    11, _ if routine.standing == project_routines.Stopped -> {
      let assert Ok(Nil) =
        project_host.settle_routine(
          world.handle,
          id,
          project_records.Approve,
          "owner",
        )
        as "the owner starts it again"
      let reached =
        Reached(
          ..world.reached,
          approved_again: world.reached.approved_again + 1,
        )
      tick(World(..world, reached:))
    }
    _, _ -> tick(world)
  }
}

// --- what must hold --------------------------------------------------------------------

/// A program that goes is the run the ledger waits for, or a stop for it is under
/// way. Otherwise the project would throw away what it says and could start another
/// beside it.
fn sound(world: World) -> World {
  let all = routines(world)
  list.each(all, fn(routine) {
    case session(world, routine.id) {
      Open(run: Some(run)) -> {
        let stopped = stop_is_held(world, routine.id)
        assert stopped || project_routines.awaits(all, routine.id, run)
          as told(world, "a run goes that nobody waits for")
      }
      Open(run: None) | Stopping | Gone -> Nil
    }
  })
  world
}

fn told(world: World, what: String) -> String {
  what
  <> " (seed "
  <> int.to_string(world.seed)
  <> ")\n"
  <> string.inspect(routines(world))
}

/// Lets everything that is held through and ends every program well.
fn settle(world: World) -> World {
  let world =
    dict.fold(world.sessions, world, fn(world, id, session) {
      case session {
        Stopping -> gone(world, id)
        Open(run: Some(run)) -> finish(world, id, run, project_routines.Quiet)
        Open(run: None) | Gone -> world
      }
    })
  case world.held {
    [entry, ..] -> answer(world, entry, False) |> sound |> settle
    [] ->
      case
        list.any(dict.values(world.sessions), fn(session) {
          session != Gone && session != Open(None)
        })
      {
        True -> settle(world)
        False -> world
      }
  }
}

/// Once nothing goes wrong any more, every routine that is approved runs to its
/// end. The actor is not started again, which would hide a place that is lost.
fn heal(world: World) -> World {
  let world =
    list.fold(list.repeat(Nil, 8), settle(world), fn(world, _) {
      project_host.router_run_ended(world.handle, clock_dial.now(world.dial))
      move(world, 16 * minute) |> tick |> sound |> settle
    })
  list.each(routines(world), fn(routine) {
    let well = case routine.standing, routine.last {
      project_routines.Stopped, _ -> True
      _, project_routines.Ended(outcome: project_routines.Quiet, ..) -> True
      _, _ -> False
    }
    assert well as told(world, "a routine never runs again")
  })
  world
}

fn schedule(seed: Int) -> Reached {
  let world =
    list.repeat(Nil, steps)
    |> list.fold(world(seed), fn(world, _) { sound(step(world)) })
    |> heal
  let assert Ok(pid) = process.subject_owner(world.handle.commands)
    as "the actor is alive"
  process.unlink(pid)
  process.kill(pid)
  world.reached
}

/// A test with a deadline of its own, as EUnit reads it. The runner multiplies the
/// seconds by ten.
pub type EunitTest {
  Timeout(seconds: Int, body: fn() -> Nil)
}

pub fn no_order_of_launches_stops_and_ends_loses_a_run_test_() -> EunitTest {
  use <- Timeout(12)
  let reached =
    list.repeat(Nil, schedules)
    |> list.index_map(fn(_, at) { schedule(seed + at) })
  let sum = fn(of) { int.sum(list.map(reached, of)) }

  // A swarm that never gets to these proves nothing about them.
  assert sum(fn(each: Reached) { each.given_up }) > 0
  assert sum(fn(each: Reached) { each.end_after_next }) > 0
  assert sum(fn(each: Reached) { each.approved_again }) > 0
  assert sum(fn(each: Reached) { each.finished }) > 0
  Nil
}
