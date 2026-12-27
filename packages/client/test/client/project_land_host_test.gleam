//// The project actor putting a ticket's work on a branch of the owner's own
//// repository: who it refuses, what the board says afterwards, and that a
//// restart still says it.
////
//// The actor, the ledger and the engine are real, and the port that would run
//// Git answers what the test scripts. What Git itself does is
//// `project_repo_test`'s.

import client/daemon/project_host
import client/daemon/ui_projects
import client/internal/ffi_os
import client/project_settings
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import host/bootstrap
import project/model
import session_view/project_board
import simplifile
import support/project_ports
import tools/project as tools
import weft/poll

const commit = "0123456789abcdef0123456789abcdef01234567"

fn config(name: String, land) -> project_host.Config {
  let directory =
    "build/project-land-"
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
    project_host.Ports(
      ..project_ports.inert(),
      observe_head: fn(_) {
        Ok(project_host.Taken(project_host.Observed(commit:, changed: ["a"])))
      },
      land:,
    )
  project_host.Config(
    project: "p1",
    workspace: "/work/repo",
    router_session: "router-1",
    ledger_path: directory <> "/ledger.db",
    max_workers: 2,
    tick_ms: 25,
    router_turn_ms: 3_600_000,
    policy: project_host.Policy(
      ..project_host.idle_policy,
      check: None,
      publish: project_settings.PublishOff,
    ),
    ports: fn() { ports },
  )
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

/// The ticket's row once `ready` holds of it, as a client decodes it.
fn row(
  handle: project_host.Handle,
  ready: fn(project_board.Ticket) -> Bool,
) -> project_board.Ticket {
  let assert poll.Answered(found) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      let assert Ok(page) = project_host.board(handle, 0) as "the board reads"
      let assert Ok(board) =
        project_board.decode_board(ui_projects.board_body("p1", page))
        as "the board decodes"
      case list.find(board.tickets, ready) {
        Ok(ticket) -> poll.Done(ticket)
        Error(Nil) -> poll.Retry
      }
    })
    as "the ticket comes to be so"
  found
}

/// The worker of the ticket's first assignment stops, so the host reads its head.
fn stops(handle: project_host.Handle) -> Nil {
  let assert poll.Answered(Nil) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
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

// Publishing is off here and no check is configured, and neither stands in the
// way: the branch is on the owner's machine.
pub fn a_ticket_with_a_commit_is_landed_and_the_board_keeps_saying_so_test() {
  let asked = process.new_subject()
  let config =
    config("board", fn(ticket, commit) {
      process.send(asked, #(ticket, commit))
      Ok("project/" <> ticket)
    })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle)

  // A ticket whose worker made nothing offers no landing and refuses one.
  let empty = row(handle, fn(_) { True })
  assert !project_board.offers(empty, project_board.CanLand)
  assert project_host.land(handle, "t-a", "owner")
    == Error("the ticket has no commit to land")
  assert project_host.land(handle, "t-z", "owner")
    == Error("there is no ticket t-z")

  stops(handle)
  let ready = row(handle, project_board.offers(_, project_board.CanLand))
  assert ready.landed == None
  assert !project_board.offers(ready, project_board.CanPublish)
  assert project_host.land(handle, "t-a", "owner")
    == Ok(#("project/t-a", commit))
  assert process.receive(asked, 0) == Ok(#("t-a", commit))
  let landed = Some(project_board.Landed("project/t-a", commit))
  assert row(handle, fn(_) { True }).landed == landed

  // The ledger holds it, so an actor that starts over it says the same.
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor is alive"
  process.unlink(pid)
  process.kill(pid)
  let assert poll.Answered(again) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      case project_host.start(config) {
        Ok(handle) -> poll.Done(handle)
        Error(_) -> poll.Retry
      }
    })
    as "the actor starts again"
  assert row(again, fn(_) { True }).landed == landed
}

// Git's refusal reaches the owner in its words, and the board claims nothing.
pub fn a_branch_that_cannot_take_the_work_leaves_the_ticket_as_it_was_test() {
  let assert Ok(handle) =
    project_host.start(
      config("refused", fn(_, _) { Error("the branch is checked out") }),
    )
    as "the actor starts"
  opened(handle)
  stops(handle)
  let _ready = row(handle, project_board.offers(_, project_board.CanLand))
  assert project_host.land(handle, "t-a", "owner")
    == Error("the branch is checked out")
  assert row(handle, fn(_) { True }).landed == None
}
