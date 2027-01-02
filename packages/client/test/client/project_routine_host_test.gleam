//// A project's actor and its code routines: who may ask for one, when a run is
//// started and how the router hears of it. The session a run takes place in is a
//// port here, so the test says when a run ends. `project_daemon_test` has the
//// sessions.

import client/daemon/project_host
import client/internal/ffi_os
import client/peer_mail
import client/project_handover
import client/project_place
import client/project_records
import client/project_routines
import client/project_settings
import core/json
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import simplifile
import support/clock_dial
import support/project_ports
import tools/project as tools
import weft/poll

const minute = 60_000

type Seen {
  /// A run was started.
  Ran(project_host.RoutineRun)

  /// A routine's session was stopped.
  Rested(String)

  /// The daemon was told what a routine runs.
  Remembered(String, String)
}

type Rig {
  Rig(
    handle: project_host.Handle,
    told: Subject(#(String, String, String)),
    seen: Subject(Seen),
    dial: clock_dial.Dial,
    config: project_host.Config,
  )
}

fn rig(name: String) -> Rig {
  rig_with(name, fn(run: project_host.RoutineRun) { Ok("s-" <> run.routine) })
}

fn rig_with(
  name: String,
  launch: fn(project_host.RoutineRun) -> Result(String, String),
) -> Rig {
  rig_under(name, launch, project_settings.LocalWorkAllowed, project_place.Here)
}

fn rig_under(
  name: String,
  launch: fn(project_host.RoutineRun) -> Result(String, String),
  local_work: project_settings.LocalWork,
  place: project_place.Place,
) -> Rig {
  let directory =
    "build/project-routine-host-"
    <> name
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())

  // The number starts over with each run, so an earlier run's ledger may be here.
  let _removed = simplifile.delete(directory)
  let assert Ok(Nil) = bootstrap.ensure_private_directory("build")
    as "the build directory exists"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "the scratch directory is made"
  let told = process.new_subject()
  let seen = process.new_subject()
  let dial = clock_dial.start(1_000_000)
  let ports =
    project_host.Ports(
      ..project_ports.inert(),
      now_ms: fn() { clock_dial.now(dial) },
      remember_routine: fn(id, program: project_routines.Program) {
        process.send(seen, Remembered(id, program.source))
      },
      run_routine: fn(run) {
        process.send(seen, Ran(run))
        launch(run)
      },
      rest_routine: fn(id) { process.send(seen, Rested(id)) },
      endpoint_of: fn(session) {
        Ok(
          peer_mail.Endpoint(session, fn(command) {
            case command {
              peer_mail.Trigger(from:, text:, ..) ->
                process.send(told, #(session, from.source, text))
              _ -> Nil
            }
            Ok(json.Null)
          }),
        )
      },
    )
  let config =
    project_host.Config(
      unchecked: project_handover.HoldUnchecked,
      project: "p1",
      workspace: "/work/repo",
      router_session: "router-1",
      ledger_path: directory <> "/ledger.db",
      max_workers: 4,
      tick_ms: 25,
      router_turn_ms: 3_600_000,
      policy: project_host.Policy(
        ..project_host.idle_policy,
        check: None,
        publish: project_settings.PublishOff,
        local_work:,
        place:,
      ),
      ports: fn() { ports },
    )
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  Rig(handle:, told:, seen:, dial:, config:)
}

const program = "import cap/report\npub fn main() { report.text(\"\") }"

fn draft() -> project_routines.Draft {
  project_routines.Draft(
    name: "new issues",
    source: program,
    every_minutes: 60,
    within_minutes: None,
    hosts: [],
    agents: project_routines.StartsNone,
  )
}

fn proposal() -> tools.RoutineAct {
  tools.ProposeRoutine(
    name: "new issues",
    program:,
    every_minutes: 60,
    within_minutes: None,
    hosts: ["api.github.com"],
    starts_agents: tools.StartsNoAgents,
  )
}

fn made(rig: Rig) -> String {
  let assert Ok(id) = project_host.create_routine(rig.handle, draft(), "owner")
    as "the owner makes a routine"
  id
}

/// The next run that is started.
fn next_run(rig: Rig) -> project_host.RoutineRun {
  case process.receive(rig.seen, 20_000) {
    Ok(Ran(run)) -> run
    Ok(Rested(_)) | Ok(Remembered(..)) -> next_run(rig)
    Error(Nil) -> panic as "no run was started"
  }
}

/// The runs started before the actor has been quiet for a few ticks.
fn runs(rig: Rig) -> Int {
  case process.receive(rig.seen, 300) {
    Ok(Ran(_)) -> 1 + runs(rig)
    Ok(Rested(_)) | Ok(Remembered(..)) -> runs(rig)
    Error(Nil) -> 0
  }
}

/// What the router hears from routines before the actor is quiet.
fn heard(rig: Rig) -> List(String) {
  case process.receive(rig.told, 300) {
    Ok(#("router-1", "routine", text)) -> [text, ..heard(rig)]
    Ok(_) -> heard(rig)
    Error(Nil) -> []
  }
}

fn one(rig: Rig, id: String) -> project_routines.Routine {
  let assert Ok(found) =
    project_host.routines(rig.handle)
    |> result.replace_error(Nil)
    |> result.try(project_routines.find(_, id))
    as "the project has the routine"
  found
}

// The router's proposal runs nothing. The owner's word starts it, and the daemon
// knows the program before the run asks for its session.
pub fn a_proposal_waits_for_the_owner_test() {
  let rig = rig("proposal")
  let assert Ok(id) = project_host.propose_or_withdraw(rig.handle, proposal())
    as "the router may propose"
  assert one(rig, id).standing == project_routines.Waiting
  assert one(rig, id).program.source == program
  assert project_host.needing(rig.handle) == Ok(1)
  clock_dial.advance(rig.dial, 24 * 60 * minute)
  assert runs(rig) == 0

  assert project_host.settle_routine(
      rig.handle,
      id,
      project_records.Approve,
      "owner",
    )
    == Ok(Nil)
  let assert Ok(Remembered(known, source)) = process.receive(rig.seen, 5000)
    as "the daemon is told first"
  assert known == id
  assert source == program
  assert next_run(rig).run == 1

  // What the owner approved, the router can't take back.
  let assert Error(tools.NotPermitted(_)) =
    project_host.propose_or_withdraw(rig.handle, tools.WithdrawRoutine(id))
}

pub fn the_router_takes_back_what_waits_and_a_declined_one_never_runs_test() {
  let rig = rig("declined")
  let assert Ok(first) =
    project_host.propose_or_withdraw(rig.handle, proposal())
  assert project_host.propose_or_withdraw(
      rig.handle,
      tools.WithdrawRoutine(first),
    )
    == Ok(first)
  let assert Ok(second) =
    project_host.propose_or_withdraw(rig.handle, proposal())
  assert second != first
  assert project_host.settle_routine(
      rig.handle,
      second,
      project_records.Decline,
      "owner",
    )
    == Ok(Nil)
  assert project_host.routines(rig.handle) == Ok([])
  assert runs(rig) == 0
}

// A program that passes on a stranger's words wakes the router, and the run that
// reads them asks for nothing on the owner's account.
pub fn what_a_routine_says_reaches_the_router_as_somebody_elses_words_test() {
  let rig = rig("said")
  let id = made(rig)
  assert next_run(rig).run == 1
  project_host.routine_finished(
    rig.handle,
    id,
    1,
    project_routines.Said("Two new issues."),
    tools.Reported(""),
  )
  let assert [text] = heard(rig) as "the router hears it once"
  assert string.contains(text, "Two new issues.")
  assert string.contains(text, "new issues")

  let assert Error(tools.NotPermitted(_)) =
    project_host.propose_or_withdraw(rig.handle, proposal())
  let assert Error(tools.NotPermitted(_)) =
    project_host.remind(rig.handle, tools.SetReminder("Look.", 10, None))
}

pub fn a_quiet_run_tells_nobody_and_the_next_comes_an_hour_later_test() {
  let rig = rig("quiet")
  let id = made(rig)
  let first = next_run(rig)
  assert first.last_ms == None
  project_host.routine_finished(
    rig.handle,
    id,
    1,
    project_routines.Quiet,
    tools.Reported(""),
  )
  project_host.routine_turn_ended(rig.handle, id)
  let assert Ok(Rested(rested)) = process.receive(rig.seen, 5000)
    as "its session is closed"
  assert rested == id
  assert heard(rig) == []

  clock_dial.advance(rig.dial, 59 * minute)
  assert runs(rig) == 0
  clock_dial.advance(rig.dial, minute)
  let second = next_run(rig)
  assert second.run == 2
  assert second.last_ms == Some(first.now_ms)
}

// A session that can't be opened is no fault of the program's.
pub fn a_run_that_does_not_start_is_lost_and_tried_when_next_due_test() {
  let rig = rig_with("full", fn(_) { Error("the daemon is full") })
  let id = made(rig)
  let _ = next_run(rig)
  let assert poll.Answered(outcome) =
    poll.until(within: 10_000, every: 25, attempt: fn() {
      case one(rig, id).last {
        project_routines.Ended(outcome:, ..) -> poll.Done(outcome)
        _ -> poll.Retry
      }
    })
    as "the run is given up"
  let assert project_routines.Lost(_) = outcome
  assert one(rig, id).failures == 0
  assert runs(rig) == 0
}

pub fn a_silent_run_is_given_up_test() {
  let rig = rig("silent")
  let id = made(rig)
  let _ = next_run(rig)
  clock_dial.advance(rig.dial, 15 * minute + 1)
  let assert Ok(Rested(_)) = process.receive(rig.seen, 5000)
    as "its session is stopped"
  assert heard(rig) == []
  let assert project_routines.Ended(outcome: project_routines.Failed(_), ..) =
    one(rig, id).last

  // The report that comes after all is about nothing.
  project_host.routine_finished(
    rig.handle,
    id,
    1,
    project_routines.Said("late"),
    tools.Reported(""),
  )
  assert heard(rig) == []
}

// The fifth failure stops it, the router tells the owner, and the owner's word
// starts it again.
pub fn five_failures_stop_a_routine_until_the_owner_says_test() {
  let rig = rig("failing")
  let id = made(rig)
  list.each([1, 2, 3, 4, 5], fn(run) {
    assert next_run(rig).run == run
    project_host.routine_finished(
      rig.handle,
      id,
      run,
      project_routines.Failed("no such host"),
      tools.Reported(""),
    )

    // The next run is due once the actor has the end of this one.
    let _ = project_host.routines(rig.handle)
    clock_dial.advance(rig.dial, 60 * minute)
  })
  let assert [text] = heard(rig) as "the router hears of it once"
  assert string.contains(text, "has stopped")
  assert string.contains(text, "no such host")
  assert runs(rig) == 0

  assert project_host.settle_routine(
      rig.handle,
      id,
      project_records.Approve,
      "owner",
    )
    == Ok(Nil)
  assert next_run(rig).run == 6
}

// Removing one stops what it does now as well as what it would do later.
pub fn a_removed_routine_ends_its_run_and_never_comes_back_test() {
  let rig = rig("removed")
  let id = made(rig)
  let _ = next_run(rig)
  assert project_host.drop_routine(rig.handle, id, "owner") == Ok(Nil)
  let assert Ok(Rested(rested)) = process.receive(rig.seen, 5000)
    as "its session is stopped"
  assert rested == id
  project_host.routine_finished(
    rig.handle,
    id,
    1,
    project_routines.Said("x"),
    tools.Reported(""),
  )
  clock_dial.advance(rig.dial, 24 * 60 * minute)
  assert heard(rig) == []
  assert runs(rig) == 0
  assert project_host.routines(rig.handle) == Ok([])
}

// Everything comes back from the ledger, and the daemon is told each approved
// program again before anything runs.
pub fn a_restart_keeps_the_routines_and_loses_only_the_run_test() {
  let rig = rig("restart")
  let id = made(rig)
  let assert Ok(waiting) =
    project_host.propose_or_withdraw(rig.handle, proposal())
  let _ = next_run(rig)
  let before = project_host.routines(rig.handle)
  let _ = runs(rig)

  let assert Ok(pid) = process.subject_owner(rig.handle.commands)
    as "the actor is alive"
  process.unlink(pid)
  process.kill(pid)
  let assert poll.Answered(handle) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      case project_host.start(rig.config) {
        Ok(handle) -> poll.Done(handle)
        Error(_) -> poll.Retry
      }
    })
    as "the actor starts again"
  let rig = Rig(..rig, handle:)
  assert project_host.routines(handle) == before

  // Only the approved one is told, since the other has no session to build.
  let assert Ok(Remembered(known, _)) = process.receive(rig.seen, 5000)
  assert known == id
  assert known != waiting

  // Its run never reports, and that is not held against the program.
  clock_dial.advance(rig.dial, 15 * minute + 1)
  let assert Ok(Rested(_)) = process.receive(rig.seen, 5000)
    as "its session is stopped"
  let _ = heard(rig)
  let assert project_routines.Ended(outcome: project_routines.Lost(_), ..) =
    one(rig, id).last
  assert one(rig, id).failures == 0
}

// --- a daemon that runs no project work ---------------------------------------

pub fn a_routine_runs_where_the_workers_do_when_none_may_run_here_test() {
  let box = project_place.OnExecutor("box", "repo")
  let launch = fn(run: project_host.RoutineRun) { Ok("s-" <> run.routine) }
  let refusing =
    rig_under("elsewhere", launch, project_settings.LocalWorkRefused, box)
  let _ = made(refusing)
  assert next_run(refusing).place == box

  // The other machine can't be told which hosts were approved, so nobody is asked
  // to approve any.
  let assert Error(why) =
    project_host.create_routine(
      refusing.handle,
      project_routines.Draft(..draft(), hosts: ["api.github.com"]),
      "owner",
    )
  assert string.contains(why, "no network")
  let assert Error(_) =
    project_host.propose_or_withdraw(refusing.handle, proposal())

  // Where the machine runs project work, the workers' place says nothing of it.
  let allowing =
    rig_under("allowed", launch, project_settings.LocalWorkAllowed, box)
  let _ = made(allowing)
  assert next_run(allowing).place == project_place.Here

  // With no other machine named there is nowhere to run one.
  let nowhere =
    rig_under(
      "nowhere",
      launch,
      project_settings.LocalWorkRefused,
      project_place.Here,
    )
  let assert Error(why) =
    project_host.create_routine(nowhere.handle, draft(), "owner")
  assert string.contains(why, "workers_on")
}

// --- the router's own programs ------------------------------------------------

/// Asks for a program as the router's tool does, from a process of its own.
fn ask_program(
  rig: Rig,
) -> #(process.Pid, Subject(Result(tools.ProgramEnd, tools.Refusal))) {
  let answers = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      tools.ProgramWanted(source: program, within_ms: minute)
      |> project_host.run_program(rig.handle, _)
      |> process.send(answers, _)
    })
  #(pid, answers)
}

/// Tells the actor that a run ended and that its session's turn is over.
fn end_program(rig: Rig, run: Int, text: String) -> Nil {
  project_host.routine_finished(
    rig.handle,
    "program",
    run,
    project_routines.Quiet,
    tools.Reported(text),
  )
}

// What the router writes runs as a routine with no permissions does, in the session
// of its own, and the whole of what it showed comes back.
pub fn a_program_of_the_router_runs_apart_and_answers_it_test() {
  let box = project_place.OnExecutor("box", "repo")
  let rig =
    rig_under(
      "program",
      fn(_) { Ok("s-program") },
      project_settings.LocalWorkRefused,
      box,
    )
  let #(_, answers) = ask_program(rig)
  let assert Ok(Remembered("program", source)) = process.receive(rig.seen, 5000)
    as "the daemon learns the program first"
  assert source == program
  let assert Ok(Rested("program")) = process.receive(rig.seen, 5000)
    as "a session from before is closed"
  let run = next_run(rig)
  assert run.routine == "program"
  assert run.place == box

  // The end of another run is not its answer.
  end_program(rig, run.run - 1, "stale")
  end_program(rig, run.run, "42")
  assert process.receive(answers, 5000) == Ok(Ok(tools.Reported("42")))

  // Its session closes with its turn, and no list of the owner's has it.
  project_host.routine_turn_ended(rig.handle, "program")
  let assert Ok(Rested("program")) = process.receive(rig.seen, 5000)
    as "the session is closed"
  assert project_host.routines(rig.handle) == Ok([])

  // What a program says may be a stranger's words, so the run may begin nothing.
  let assert Error(tools.NotPermitted(_)) =
    project_host.propose_or_withdraw(
      rig.handle,
      tools.WithdrawRoutine(routine: "c-1"),
    )
}

// Programs share a directory and a session, so the second waits for the first one's
// session to close and is refused while the first still runs.
pub fn programs_of_the_router_never_overlap_test() {
  let rig = rig("program-twice")
  let #(_, first) = ask_program(rig)
  let run = next_run(rig)
  let #(_, second) = ask_program(rig)
  let assert Ok(Error(tools.NotPermitted(why))) = process.receive(second, 5000)
    as "one runs already"
  assert string.contains(why, "still running")
  end_program(rig, run.run, "one")
  let assert Ok(Ok(_)) = process.receive(first, 5000) as "the first answers"

  // Asked before the first one's session has closed.
  let #(_, third) = ask_program(rig)
  assert runs(rig) == 0
  clock_dial.advance(rig.dial, 1000)
  project_host.routine_turn_ended(rig.handle, "program")
  let run = next_run(rig)

  // The turn of the run before ends late and closes nothing.
  project_host.routine_turn_ended(rig.handle, "program")
  assert process.receive(rig.seen, 300) == Error(Nil)
  end_program(rig, run.run, "three")
  assert process.receive(third, 5000) == Ok(Ok(tools.Reported("three")))
}

// An interrupted turn leaves a program that nobody waits for, and a program can
// hang. Neither may keep the router from running the next.
pub fn a_program_nobody_waits_for_or_that_hangs_is_given_up_test() {
  let rig = rig("program-gone")
  let #(caller, _) = ask_program(rig)
  let _ = next_run(rig)
  process.kill(caller)
  let assert Ok(Rested("program")) = process.receive(rig.seen, 5000)
    as "its session is stopped"

  clock_dial.advance(rig.dial, 1000)
  let #(_, answers) = ask_program(rig)
  let _ = next_run(rig)
  clock_dial.advance(rig.dial, 20 * minute)
  let assert Ok(Ok(tools.Broke(why))) = process.receive(answers, 5000)
    as "the late program is given up"
  assert string.contains(why, "in time")
  assert process.receive(rig.seen, 5000) == Ok(Rested("program"))
}

// The router reads why its program did not run.
pub fn a_program_that_can_not_start_says_why_test() {
  let full = rig_with("program-full", fn(_) { Error("no room") })
  let #(_, answers) = ask_program(full)
  let assert Ok(Error(tools.Unavailable(why))) = process.receive(answers, 5000)
    as "the launch failed"
  assert string.contains(why, "no room")

  // Nothing is left open, so the next one is tried without a wait.
  clock_dial.advance(full.dial, 1000)
  let #(_, answers) = ask_program(full)
  let assert Ok(Error(tools.Unavailable(_))) = process.receive(answers, 5000)
    as "the next one is tried"

  let nowhere =
    rig_under(
      "program-nowhere",
      fn(_) { Ok("s") },
      project_settings.LocalWorkRefused,
      project_place.Here,
    )
  let #(_, answers) = ask_program(nowhere)
  let assert Ok(Error(tools.NotPermitted(why))) = process.receive(answers, 5000)
    as "it has nowhere to run"
  assert string.contains(why, "workers_on")
  assert runs(nowhere) == 0
}
