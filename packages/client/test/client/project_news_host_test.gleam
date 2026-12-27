//// The project actor waking its router when work comes to rest, and the router
//// writing to the owner.
////
//// The actor, the ledger and the engine are real. The sessions are a port that
//// keeps what each was told, and the clock is the test's, so that the minute
//// between two wakes takes none.

import client/daemon/project_host
import client/internal/ffi_os
import client/peer_mail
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
import support/clock_dial
import support/project_ports
import tools/project as tools
import weft/poll

/// What a session was told: the session, the source and the text.
type Told =
  #(String, String, String)

type Rig {
  Rig(
    handle: project_host.Handle,
    told: Subject(Told),
    dial: clock_dial.Dial,
    config: project_host.Config,
  )
}

fn rig(name: String) -> Rig {
  let directory =
    "build/project-news-"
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
  let dial = clock_dial.start(1_000_000)
  let ports =
    project_host.Ports(
      ..project_ports.inert(),
      now_ms: fn() { clock_dial.now(dial) },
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
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  Rig(handle:, told:, dial:, config:)
}

/// The next thing the router is told that is not a candidate.
fn news(rig: Rig) -> String {
  let assert Ok(next) = process.receive(rig.told, 20_000)
    as "the router is told something"
  case next {
    #("router-1", "project", text) -> text
    _ -> news(rig)
  }
}

/// Everything told so far, after the actor has ticked a few times.
fn told_within(rig: Rig, wait: Int) -> List(Told) {
  case process.receive(rig.told, wait) {
    Ok(each) -> [each, ..told_within(rig, wait)]
    Error(Nil) -> []
  }
}

/// A ticket with a worker that is running, and the router's turn over.
fn working(rig: Rig, post: String) -> #(model.TicketId, String) {
  let assert Ok(_) = project_host.post(rig.handle, post, "Fix " <> post)
    as "the post is taken"
  let assert Ok(ticket) =
    project_host.act_on_ticket(
      rig.handle,
      tools.OpenTicket(
        model.TriggerId(post),
        model.title("Fix " <> post),
        "All of it.",
        None,
      ),
    )
    as "the ticket opens"
  let assert poll.Answered(session) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      let assert Ok(live) = project_host.live_sessions(rig.handle)
        as "the actor answers"
      case list.find(live, string.contains(_, ticket.value)) {
        Ok(session) -> poll.Done(session)
        Error(Nil) -> poll.Retry
      }
    })
    as "the worker starts"
  #(ticket, session)
}

fn report(rig: Rig, session: String, status: tools.Status, asks) -> Nil {
  let assert Ok(Nil) =
    project_host.report(
      rig.handle,
      session,
      tools.WorkerReport(status:, question: asks),
    )
    as "the report is taken"
  Nil
}

// A question wakes the router with the ticket's name and the worker's words. A
// second one within the minute waits for it to pass, and a router that is busy
// with the first is not woken again.
pub fn a_worker_that_asks_wakes_the_router_test() {
  let rig = rig("asks")
  let #(first, worker) = working(rig, "a")
  let #(second, other) = working(rig, "b")
  report(rig, worker, tools.Progress, None)
  assert list.all(told_within(rig, 200), fn(each) { each.1 != "project" })

  report(rig, worker, tools.Waiting, Some("Which\nmenu?"))
  let text = news(rig)
  assert string.contains(text, first.value)
  assert string.contains(text, "\"Fix a\"")
  assert string.contains(text, "Its worker asks: Which menu?")
  assert !string.contains(text, second.value)

  // The turn is still open, and then the minute is not over.
  clock_dial.advance(rig.dial, 61_000)
  report(rig, other, tools.Blocked, None)
  assert told_within(rig, 200) == []
  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
  assert string.contains(news(rig), second.value)

  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
  report(rig, other, tools.Failed, None)
  assert told_within(rig, 200) == []
  clock_dial.advance(rig.dial, 61_000)
  assert string.contains(news(rig), "attempt failed")
}

// An act of the router's in the middle of a wake does not end its turn, and a
// wake that was out when the actor stopped is not sent a second time.
pub fn a_turn_over_news_lasts_until_the_run_ends_test() {
  let rig = rig("turn")
  let #(ticket, worker) = working(rig, "a")
  report(rig, worker, tools.Blocked, None)
  let _text = news(rig)
  let assert Ok(_) =
    project_host.act_on_ticket(
      rig.handle,
      tools.WriteToWorker(ticket, "Try the other one.", None),
    )
    as "the router writes"
  let _note = told_within(rig, 200)
  let assert Ok(_) = project_host.post(rig.handle, "c", "And this?")
    as "a post comes in the turn"
  assert told_within(rig, 200) == []

  let assert Ok(pid) = process.subject_owner(rig.handle.commands)
    as "the actor is alive"
  process.unlink(pid)
  process.kill(pid)
  let assert poll.Answered(again) =
    poll.until(within: 20_000, every: 25, attempt: fn() {
      case project_host.start(rig.config) {
        Ok(handle) -> poll.Done(handle)
        Error(_) -> poll.Retry
      }
    })
    as "the actor starts again"
  assert list.all(told_within(rig, 300), fn(each) { each.1 != "project" })
  project_host.router_run_ended(again, clock_dial.now(rig.dial))
  let assert [#("router-1", "composer", "And this?")] = told_within(rig, 300)
    as "the post comes when the turn is over"
}

// The router's question is in the conversation and counts as needing the owner
// until they post. A message about no such ticket is refused, and so is the
// thirteenth in an hour.
pub fn the_router_asks_the_owner_test() {
  let rig = rig("says")
  let say = fn(intent, ticket) {
    project_host.say(rig.handle, tools.Saying(intent, "Ship it?", ticket))
  }
  let needing = fn() {
    let assert Ok(count) = project_host.needing(rig.handle)
      as "the actor answers"
    count
  }
  let last = fn() {
    let assert Ok(read) = project_host.conversation(rig.handle, None)
      as "the conversation reads"
    json.to_string(json.Array(read.page.entries))
  }

  let assert Error(tools.NotFound(_)) =
    say(tools.Update, Some(model.TicketId("t-z")))
    as "there is no such ticket"
  assert say(tools.Question(["Yes", "No"]), None) == Ok(Nil)
  assert needing() == 1
  assert string.contains(last(), "\"open\":true")

  let assert Ok(_) = project_host.post(rig.handle, "a", "Yes")
    as "the owner answers"
  assert needing() == 0
  assert string.contains(last(), "\"open\":false")

  assert list.all(list.repeat(tools.Update, 11), fn(intent) {
    say(intent, None) == Ok(Nil)
  })
  let assert Error(tools.NotPermitted(_)) = say(tools.Update, None)
    as "twelve is the most in an hour"
}
