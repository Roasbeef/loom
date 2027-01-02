//// The project actor comparing its tickets' commits: when it asks, what the
//// board then says, and that a ticket that ends takes its finding with it.
////
//// The actor, the ledger and the engine are real. The port that would run Git
//// tells the test which commits it was asked about, and answers that every
//// ticket shares one file with the next. What Git itself answers is
//// `project_repo_test`'s.

import client/daemon/project_host
import client/daemon/ui_projects
import client/internal/ffi_os
import client/project_handover
import client/project_settings
import core/json
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/result
import host/bootstrap
import project/model
import project/overlap
import session_view/project_board
import simplifile
import support/project_ports
import tools/project as tools
import weft/poll

/// The commit each ticket's clone is at, which the test moves and the actor's
/// port reads.
type Commits {
  Put(ticket: String, commit: String)
  Get(ticket: String, reply: Subject(String))
}

fn commits() -> Subject(Commits) {
  let assert Ok(started) =
    actor.new(dict.new())
    |> actor.on_message(fn(held: Dict(String, String), message) {
      case message {
        Put(ticket, commit) -> actor.continue(dict.insert(held, ticket, commit))
        Get(ticket, reply) -> {
          let commit = dict.get(held, ticket) |> result.unwrap("0000000")
          process.send(reply, commit)
          actor.continue(held)
        }
      }
    })
    |> actor.start
    as "the commits' process starts"
  started.data
}

fn config(
  name: String,
  held: Subject(Commits),
  asked: Subject(List(overlap.Head)),
) -> project_host.Config {
  let directory =
    "build/project-overlap-"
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
      observe_head: fn(request: project_host.ObserveRequest) {
        let commit = process.call(held, 1000, Get(request.ticket, _))
        Ok(project_host.Taken(project_host.Observed(commit:, changed: ["a"])))
      },
      compare_heads: fn(heads) {
        process.send(asked, heads)
        Ok(overlap.Findings(overlaps: neighbours(heads), unread: []))
      },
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
    policy: project_host.Policy(
      ..project_host.idle_policy,
      check: None,
      publish: project_settings.PublishOff,
    ),
    ports: fn() { ports },
  )
}

fn neighbours(heads: List(overlap.Head)) -> List(overlap.Overlap) {
  list.window_by_2(heads)
  |> list.map(fn(pair) {
    overlap.Overlap(
      pair.0,
      pair.1,
      ["src/a", "src/b", "src/c"],
      4,
      overlap.Conflicts,
    )
  })
}

fn opened(handle: project_host.Handle, id: String) -> Nil {
  let assert Ok(_) = project_host.post(handle, id, "do " <> id)
    as "the post is taken"
  let assert Ok([tools.Applied]) =
    project_host.route(handle, [
      tools.Item(
        trigger: model.TriggerId(id),
        action: tools.Accept(model.title("work on " <> id), None),
        holds: [],
        related: [],
        prior_hand_back: None,
      ),
    ])
    as "the ticket opens"
  Nil
}

/// The worker of a ticket's first assignment stops, so the host reads its head.
fn stops(handle: project_host.Handle, id: String) -> Nil {
  let worker = "session-project:p1:t-" <> id <> ":1"
  let assert poll.Answered(Nil) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      case
        project_host.report(
          handle,
          worker,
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

/// The board as a client decodes it.
fn shown(handle: project_host.Handle) -> project_board.Board {
  let assert Ok(page) = project_host.board(handle, 0) as "the board reads"
  let assert Ok(decoded) =
    project_board.decode_board(ui_projects.board_body("p1", page))
    as "the board decodes"
  decoded
}

fn board_with(handle: project_host.Handle, pairs: Int) -> project_board.Board {
  let assert poll.Answered(found) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      let found = shown(handle)
      case list.length(found.overlaps.pairs) == pairs {
        True -> poll.Done(found)
        False -> poll.Retry
      }
    })
    as "the board comes to list the pairs"
  found
}

/// The next comparison the actor asked for, as `ticket@commit`, oldest first.
fn next_asked(asked: Subject(List(overlap.Head))) -> List(String) {
  let assert Ok(heads) = process.receive(asked, 20_000)
    as "a comparison is asked for"
  list.reverse(heads)
  |> list.map(fn(head) { head.ticket.value <> "@" <> head.commit.value })
}

pub fn the_board_flags_two_tickets_until_one_ends_test() {
  let held = commits()
  let asked = process.new_subject()
  process.send(held, Put("t-a", "aaaaaaa"))
  process.send(held, Put("t-b", "bbbbbbb"))
  let assert Ok(handle) = project_host.start(config("flag", held, asked))
    as "the actor starts"

  // One ticket with a commit has nothing to be compared with.
  opened(handle, "a")
  opened(handle, "b")
  stops(handle, "a")
  assert process.receive(asked, 300) == Error(Nil)
  stops(handle, "b")
  assert next_asked(asked) == ["t-a@aaaaaaa", "t-b@bbbbbbb"]

  // The pair is named with its titles, three of its files and the count.
  let flagged = board_with(handle, 1)
  let assert [pair] = flagged.overlaps.pairs as "one pair is listed"
  assert project_board.party_words(pair.left) == "work on b"
  assert project_board.party_words(pair.right) == "work on a"
  assert project_board.overlap_words(pair)
    == "Conflict when merged. Both change src/a, src/b, src/c and 1 more file."

  // Nothing was written for it, and a quiet project is not compared again.
  assert process.receive(asked, 300) == Error(Nil)
  assert shown(handle).revision == flagged.revision

  // A later page carries no report, which decodes as an empty one.
  let assert Ok(later) = project_host.board(handle, 1) as "the page reads"
  assert later.overlaps == json.Null

  // A ticket that ends takes its finding with it, with no comparison.
  let assert Ok(Nil) = project_host.stop_ticket(handle, "t-a", "owner")
    as "the ticket is stopped"
  assert board_with(handle, 0).overlaps.total == 0
  assert process.receive(asked, 300) == Error(Nil)
}

// The findings are memory only, so an actor that starts over a ledger with two
// commits in it compares them again.
pub fn a_restart_compares_again_test() {
  let held = commits()
  let asked = process.new_subject()
  process.send(held, Put("t-a", "aaaaaaa"))
  process.send(held, Put("t-b", "bbbbbbb"))
  let config = config("restart", held, asked)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  opened(handle, "a")
  opened(handle, "b")
  stops(handle, "a")
  stops(handle, "b")
  let first = next_asked(asked)
  let _ = board_with(handle, 1)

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
  assert next_asked(asked) == first
  assert list.length(board_with(again, 1).overlaps.pairs) == 1
}
