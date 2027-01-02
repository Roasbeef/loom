//// The project actor with its workers on another machine (protocol-change/149):
//// what it hands the port, that it goes on answering while a slow machine
//// works, and what the ticket says when the machine never comes back.
////
//// The actor, the ledger and the engine are real, and the ports that would
//// reach the machine answer what the test scripts. The crossings themselves are
//// `project_remote_test`'s.

import client/daemon/project_host
import client/internal/ffi_os
import client/project_handover
import client/project_place
import client/project_settings
import core/json
import gleam/erlang/process
import gleam/int
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import project/model
import simplifile
import support/cell
import support/project_ports
import tools/project as tools
import weft/poll

const commit = "0123456789abcdef0123456789abcdef01234567"

const place = project_place.OnExecutor("runner", "repo")

const worker = "session-project:p1:t-a:1"

fn config(
  name: String,
  change: fn(project_host.Ports) -> project_host.Ports,
) -> project_host.Config {
  let directory =
    "build/project-elsewhere-"
    <> name
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())

  // The number starts over with each run, so an earlier run's ledger may be here.
  let _removed = simplifile.delete(directory)
  let assert Ok(Nil) = bootstrap.ensure_private_directory("build")
    as "the build directory exists"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "the scratch directory is made"
  let ports =
    change(
      project_host.Ports(..project_ports.inert(), place_of: fn(_) { place }),
    )
  project_host.Config(
    unchecked: project_handover.HoldUnchecked,
    project: "p1",
    workspace: "/work/repo",
    router_session: "router-1",
    ledger_path: directory <> "/ledger.db",
    max_workers: 2,
    tick_ms: 25,
    router_turn_ms: 3_600_000,
    policy: project_host.Policy(..project_host.idle_policy, place:),
    ports: fn() { ports },
  )
}

// A clock that runs three seconds for each reading, so that a back-off is over in a
// few ticks. It counts its own readings. It once counted with the runtime's unique
// integers, which jump by whole ranges between schedulers, and on a busy machine a
// start's sixteen minutes were over before its refusal was read.
fn hurried() -> fn() -> Int {
  project_ports.stepping_clock(3000)
}

/// Opens ticket `t-a`, whose worker has not reported yet.
fn opened(handle: project_host.Handle) -> Nil {
  let assert Ok(_) = project_host.post(handle, "a", "do a")
    as "the post is taken"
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
    as "the ticket opens"
  Nil
}

/// The worker of the ticket's first assignment stops, so the host reads its head.
fn stops(handle: project_host.Handle) -> Nil {
  let assert poll.Answered(Nil) =
    poll.until(within: 40_000, every: 25, attempt: fn() {
      case
        project_host.report(
          handle,
          "session-project:p1:t-a:1",
          tools.WorkerReport(tools.Waiting, None),
        )
      {
        Ok(Nil) -> poll.Done(Nil)
        Error(_) -> poll.Retry
      }
    })
    as "the worker's session exists"
  Nil
}

// The request names the machine, and the actor answers while the machine works.
pub fn a_slow_start_elsewhere_does_not_hold_the_project_test() {
  let asked = process.new_subject()
  let config =
    config("slow", fn(ports) {
      project_host.Ports(
        ..ports,
        start_session: fn(request: project_host.StartRequest) {
          let go = process.new_subject()
          process.send(asked, #(request.place, go))
          let assert Ok(Nil) = process.receive(go, 20_000)
            as "the test lets the start go on"
          Ok("session-" <> request.key)
        },
      )
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)
  let assert Ok(#(named, go)) = process.receive(asked, 5000)
    as "the start is asked for"
  assert named == place

  // The board reads and the worker's session is not bound yet.
  let assert Ok(_) = project_host.board(handle, 0) as "the actor answers"
  assert result.is_error(project_host.report(
    handle,
    worker,
    tools.WorkerReport(tools.Waiting, None),
  ))

  // One start is under way, and no second one is asked for meanwhile.
  assert process.receive(asked, 300) == Error(Nil)
  process.send(go, Nil)
  stops(handle)
}

pub fn a_commit_from_elsewhere_is_the_tickets_head_test() {
  let reads = process.new_subject()
  let tried = cell.new(0)
  let config =
    config("head", fn(ports) {
      project_host.Ports(
        ..ports,
        observe_head: fn(request: project_host.ObserveRequest) {
          process.send(reads, request.session)

          // The machine is away for the first reading only.
          let before = cell.get(tried)
          cell.update(tried, fn(held) { held + 1 })
          case before {
            0 -> Error("the executor is away")
            _ -> Ok(project_host.Taken(project_host.Observed(commit, ["a"])))
          }
        },
      )
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)
  stops(handle)
  assert process.receive(reads, 5000) == Ok(Some(worker))

  // The second reading finds it, after the back-off of the first. Its commit is judged like any other, and with no check it waits for a person.
  says(handle, "names no check")

  // The ticket says where its worker ran.
  says(handle, "\"runs_on\":\"runner/repo\"")
}

// A ticket stopped while its session was being made leaves no session running.
pub fn a_session_made_for_a_ticket_already_stopped_is_stopped_test() {
  let asked = process.new_subject()
  let stopped = process.new_subject()
  let config =
    config("stopped", fn(ports) {
      project_host.Ports(
        ..ports,
        start_session: fn(request: project_host.StartRequest) {
          let go = process.new_subject()
          process.send(asked, go)
          let assert Ok(Nil) = process.receive(go, 20_000)
            as "the test lets the start go on"
          Ok("session-" <> request.key)
        },
        stop_session: fn(session) {
          process.send(stopped, session)
          Ok(Nil)
        },
      )
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)
  let assert Ok(go) = process.receive(asked, 5000) as "the start is asked for"
  let assert Ok(Nil) = project_host.stop_ticket(handle, "t-a", "owner")
    as "the ticket is stopped"
  process.send(go, Nil)
  assert process.receive(stopped, 5000) == Ok(worker)
}

pub fn a_machine_that_never_starts_the_worker_fails_it_in_words_test() {
  let clock = hurried()
  let config =
    config("never", fn(ports) {
      project_host.Ports(..ports, now_ms: clock, start_session: fn(_) {
        Error("the executor is away")
      })
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)
  says(handle, "did not start on the other machine: the executor is away")
}

pub fn commits_that_never_come_back_fail_the_worker_in_words_test() {
  let clock = hurried()
  let config =
    config("lost", fn(ports) {
      project_host.Ports(..ports, now_ms: clock, observe_head: fn(_) {
        Error("the executor is away")
      })
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)
  stops(handle)
  says(handle, "still on the other machine: the executor is away")
}

/// Waits until the ticket's own text says something.
fn says(handle: project_host.Handle, words: String) -> Nil {
  let assert poll.Answered(Nil) =
    poll.until(within: 40_000, every: 25, attempt: fn() {
      case project_host.ticket(handle, "t-a") {
        Ok(detail) ->
          case string.contains(json.to_string(detail), words) {
            True -> poll.Done(Nil)
            False -> poll.Retry
          }
        Error(Nil) -> poll.Retry
      }
    })
    as words
  Nil
}

// On a daemon that runs no project work, the router can't keep a ticket here: the
// ticket is not opened, and no worker is asked for.
pub fn a_ticket_is_not_kept_on_a_machine_that_runs_no_work_test() {
  let asked = process.new_subject()
  let plain =
    config("unkept", fn(ports) {
      project_host.Ports(
        ..ports,
        start_session: fn(request: project_host.StartRequest) {
          process.send(asked, request.place)
          Ok("session-" <> request.key)
        },
      )
    })
  let config =
    project_host.Config(
      ..plain,
      policy: project_host.Policy(
        ..plain.policy,
        local_work: project_settings.LocalWorkRefused,
      ),
    )
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "do a")
    as "the post is taken"
  let open = fn(runs) {
    project_host.act_on_ticket(
      handle,
      tools.OpenTicket(
        model.TriggerId("a"),
        model.title("work on a"),
        "All of it.",
        None,
        runs,
      ),
    )
  }
  assert open(tools.OnThisMachine)
    == Error(tools.NotPermitted(project_settings.no_local_work))

  // The same ticket goes where the project's workers go.
  let assert Ok(_) = open(tools.AsSet) as "the ticket opens"
  assert process.receive(asked, 5000) == Ok(place)
  assert process.receive(asked, 200) == Error(Nil)
}

// A ticket opened to run here asks for its worker on this machine, though the
// project's workers run on another.
pub fn a_ticket_kept_here_starts_on_this_machine_test() {
  let asked = process.new_subject()
  let config =
    config("kept", fn(ports) {
      project_host.Ports(
        ..ports,
        start_session: fn(request: project_host.StartRequest) {
          process.send(asked, request.place)
          Ok("session-" <> request.key)
        },
      )
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "do a")
    as "the post is taken"
  let assert Ok(_) =
    project_host.act_on_ticket(
      handle,
      tools.OpenTicket(
        model.TriggerId("a"),
        model.title("work on a"),
        "All of it.",
        None,
        tools.OnThisMachine,
      ),
    )
    as "the ticket opens"
  assert process.receive(asked, 5000) == Ok(project_place.Here)
}
