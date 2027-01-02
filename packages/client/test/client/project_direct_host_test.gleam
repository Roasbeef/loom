//// The project actor doing what the router asks of a ticket in words of its own:
//// what each worker is handed, what is refused, and that a restart keeps it.
////
//// The actor, the ledger and the engine are real. The workers' sessions are a
//// port that keeps what it was told.

import client/daemon/project_host
import client/internal/ffi_os
import client/peer_mail
import client/project_handover
import client/project_settings
import core/json
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import project/model
import simplifile
import support/project_ports
import tools/project as tools
import weft/poll

/// What a session was told: the session, the source and the text.
type Told =
  #(String, String, String)

fn config(name: String, told: Subject(Told)) -> project_host.Config {
  let directory =
    "build/project-direct-"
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
    project_host.Ports(..project_ports.inert(), endpoint_of: fn(session) {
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
    })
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
    ),
    ports: fn() { ports },
  )
}

/// The next thing a worker was told, whatever the router was told between.
fn worker_told(told: Subject(Told)) -> Told {
  let assert Ok(next) = process.receive(told, 20_000) as "a worker is told"
  case next.0 {
    "router-1" -> worker_told(told)
    _ -> next
  }
}

fn open(post: String, title: String, brief: String) -> tools.TicketAct {
  tools.OpenTicket(
    model.TriggerId(post),
    model.title(title),
    brief,
    None,
    tools.AsSet,
  )
}

fn card(handle: project_host.Handle, ticket: model.TicketId) -> String {
  let assert Ok(card) = project_host.read(handle, tools.TicketCard(ticket))
    as "the ticket is on the board"
  json.to_string(card)
}

// Two pieces of one post are two tickets, and each worker is told its own piece
// with the owner's words under it. Both hold after the actor starts again.
pub fn one_post_is_split_between_two_workers_test() {
  let told = process.new_subject()
  let config = config("split", told)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) =
    project_host.post(handle, "a", "Fix the menu. Fix the list.")
    as "the post is taken"

  let assert Ok(menu) =
    project_host.act_on_ticket(
      handle,
      open("a", "Fix the menu", "Do the menu."),
    )
    as "the first ticket opens"
  let #(first, source, text) = worker_told(told)
  assert source == "router"
  assert string.starts_with(text, "From the project's router:\n\nDo the menu.")
  assert string.ends_with(text, "to the end:\n\nFix the menu. Fix the list.")

  let assert Ok(lists) =
    project_host.act_on_ticket(
      handle,
      open("a", "Fix the list", "Do the list."),
    )
    as "the second ticket opens"
  let #(second, _, text) = worker_told(told)
  assert string.contains(text, "Do the list.")
  assert menu != lists
  assert first != second

  // The post is settled, so there is nothing left to route.
  let assert Ok([tools.Declined(_)]) =
    project_host.route(handle, [
      tools.Item(
        trigger: model.TriggerId("a"),
        action: tools.Ignore,
        holds: [],
        related: [],
        prior_hand_back: None,
      ),
    ])
    as "the post was settled by the first ticket"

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
  assert string.contains(card(again, menu), "Fix the menu")
  assert string.contains(card(again, lists), "Fix the list")
}

// A message reaches the worker as the router's. A closed ticket takes one only
// with a post of the owner's.
pub fn a_worker_is_written_to_and_its_ticket_closed_and_reopened_test() {
  let told = process.new_subject()
  let assert Ok(handle) = project_host.start(config("write", told))
    as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "Fix the menu.")
    as "the post is taken"
  let assert Ok(ticket) =
    project_host.act_on_ticket(handle, open("a", "Menu", "All of it."))
    as "the ticket opens"
  let _opening = worker_told(told)
  let write = fn(text, post) {
    project_host.act_on_ticket(
      handle,
      tools.WriteToWorker(ticket, text, option.map(post, model.TriggerId)),
    )
  }

  assert write("The list moved.", None) == Ok(ticket)
  assert worker_told(told).2 == "From the project's router:\n\nThe list moved."

  assert project_host.act_on_ticket(
      handle,
      tools.RenameTicket(ticket, model.title("The menu")),
    )
    == Ok(ticket)
  assert string.contains(card(handle, ticket), "The menu")

  assert project_host.act_on_ticket(handle, tools.CloseTicket(ticket))
    == Ok(ticket)
  let assert Error(tools.NotPermitted(_)) = write("One more thing.", None)
    as "an ended ticket needs the owner's word"
  assert write("One more thing.", Some("a")) == Ok(ticket)
  assert string.ends_with(worker_told(told).2, "Fix the menu.")
}

// An act the engine refuses leaves nothing behind, and an agent has to be one of
// the catalogue's.
pub fn an_act_the_rules_refuse_changes_nothing_test() {
  let told = process.new_subject()
  let assert Ok(handle) = project_host.start(config("refuse", told))
    as "the actor starts"
  let assert Error(tools.NotPermitted(_)) =
    project_host.act_on_ticket(handle, open("nobody", "t", "b"))
    as "there is no such post"
  let assert Ok(_) = project_host.post(handle, "a", "Fix the menu.")
    as "the post is taken"
  let assert Error(tools.NotFound(_)) =
    project_host.act_on_ticket(
      handle,
      tools.OpenTicket(
        model.TriggerId("a"),
        model.title("t"),
        "b",
        Some("nobody"),
        tools.AsSet,
      ),
    )
    as "there is no such agent"
  let assert Error(tools.NotPermitted(_)) =
    project_host.act_on_ticket(handle, tools.CloseTicket(model.TicketId("t-z")))
    as "there is no such ticket"
  let assert Ok(board) = project_host.board(handle, 0) as "the board reads"
  assert list.is_empty(board.tickets)
}
