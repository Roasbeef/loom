//// The project actor waking its router when work comes to rest, the router writing
//// to the owner, and what it keeps in mind and proposes.
////
//// The actor, the ledger and the engine are real. The sessions are a port that
//// keeps what each was told, and the clock is the test's, so that the minute
//// between two wakes takes none.

import client/daemon/project_host
import client/internal/ffi_os
import client/peer_mail
import client/project_handover
import client/project_overrides
import client/project_records
import client/project_settings
import core/json
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import project/model
import session_view/project_notebook
import simplifile
import support/cell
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
        tools.AsSet,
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

  // No wake goes out while a run of the router's is going.
  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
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
  assert say(tools.Question(["Yes", "No"], None), None) == Ok(Nil)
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

fn board(rig: Rig) -> project_host.Board {
  let assert Ok(shown) = project_host.board(rig.handle, 0) as "the board reads"
  shown
}

fn restarted(rig: Rig) -> Rig {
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
  Rig(..rig, handle:)
}

/// Every text of some rows, to look for words in.
fn written(rows: List(json.JsonValue)) -> String {
  json.to_string(json.Array(rows))
}

// A note rests on a post the router was shown. The owner's words are kept beside
// it, it outlives a compaction and a restart, and the owner drops it with none.
pub fn a_note_rests_on_the_owners_post_test() {
  let rig = rig("notes")
  let keep = fn(post) {
    project_host.take_note(
      rig.handle,
      tools.KeepNote(model.TriggerId(post), "Releases go out on Fridays."),
    )
  }
  let assert Error(tools.NotPermitted(_)) = keep("a") as "nobody posted that"
  let assert Ok(_) = project_host.post(rig.handle, "a", "we ship fridays")
    as "the owner posts"
  let assert Ok(id) = keep("a") as "the note is kept"

  let assert Ok(_) = project_host.compact(rig.handle) as "the ledger compacts"
  let again = restarted(rig)
  let shown = written(board(again).notes)
  assert string.contains(shown, "Releases go out on Fridays.")
  assert string.contains(shown, "we ship fridays")
  let assert Ok(about) = project_host.read(again.handle, tools.About)
    as "the router reads its notes"
  assert string.contains(json.to_string(about), "Releases go out on Fridays.")

  let assert Error(tools.NotFound(_)) =
    project_host.take_note(
      again.handle,
      tools.DropNote("m-0", model.TriggerId("a")),
    )
    as "there is no such note"
  assert project_host.forget_note(again.handle, id, "owner") == Ok(Nil)
  assert board(again).notes == []
  let assert Error(_) = project_host.forget_note(again.handle, id, "owner")
    as "it is gone"
}

// A proposal changes nothing until the owner approves it, counts as needing them,
// and is approved once. A declined one is not made again.
pub fn a_proposed_setting_waits_for_the_owner_test() {
  let rig = rig("proposes")
  let propose = fn(handle, setting, value) {
    project_host.propose_setting(
      handle,
      tools.SettingChange(setting, value, "Four are always busy."),
    )
  }
  let workers = fn(handle) {
    let assert Ok(view) = project_host.settings(handle) as "the settings read"
    let assert Ok(entry) =
      list.find(view.entries, fn(each) {
        project_overrides.key_word(each.key) == "max_workers"
      })
      as "the setting is listed"
    entry.values
  }
  let waiting = fn(rig: Rig) {
    let rows = board(rig).proposals
    let assert Ok(count) = project_host.needing(rig.handle)
      as "the actor answers"
    assert count == list.length(rows)
    rows
  }

  let assert Error(tools.NotPermitted(_)) =
    propose(rig.handle, "publish", "pull_request")
    as "what leaves the machine is the owner's to think of"
  assert propose(rig.handle, "max_workers", "6") == Ok(Nil)
  assert workers(rig.handle) == ["4"]

  let rig = restarted(rig)
  let assert [json.Object(fields)] = waiting(rig) as "one proposal waits"
  assert list.key_find(fields, "now") == Ok(json.String("4"))
  assert list.key_find(fields, "value") == Ok(json.String("6"))
  let assert Ok(json.String(id)) = list.key_find(fields, "id")
    as "the proposal has an id"
  let settle = fn(id, ruling) {
    project_host.settle_proposal(rig.handle, id, ruling, "owner")
  }
  assert settle(id, project_records.Approve) == Ok(Nil)
  assert workers(rig.handle) == ["6"]
  assert waiting(rig) == []
  let assert Error(_) = settle(id, project_records.Approve)
    as "it was approved once"

  assert propose(rig.handle, "check", "make test") == Ok(Nil)
  let assert [json.Object(fields)] = waiting(rig) as "another waits"
  let assert Ok(json.String(id)) = list.key_find(fields, "id")
    as "the proposal has an id"
  assert settle(id, project_records.Decline) == Ok(Nil)
  let assert Error(tools.NotPermitted(_)) =
    propose(rig.handle, "check", "make test")
    as "the owner said no"
  assert waiting(rig) == []
}

// A reminder is sent to the router at its hour and not before, once, and a
// restart after the send does not send it again.
pub fn a_reminder_wakes_the_router_once_test() {
  let rig = rig("reminds")
  let assert Error(tools.NotPermitted(_)) =
    project_host.remind(rig.handle, tools.SetReminder("Too soon.", 1, None))
    as "a reminder is not a way to loop"
  let assert Ok(id) =
    project_host.remind(
      rig.handle,
      tools.SetReminder("See whether the release went out.", 10, None),
    )
    as "the reminder is set"
  assert told_within(rig, 200) == []

  clock_dial.advance(rig.dial, 10 * 60_000)
  let text = news(rig)
  assert string.contains(text, "See whether the release went out.")
  assert string.contains(text, id)
  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
  assert told_within(rig, 300) == []

  let again = restarted(rig)
  assert told_within(again, 300) == []
  let assert Error(tools.NotFound(_)) =
    project_host.remind(again.handle, tools.DropReminder(id))
    as "a fired reminder is gone"
}

// The owner's own reminder comes to the router as theirs, and the owner can take
// back one that the router set.
pub fn the_owner_sets_sees_and_cancels_reminders_test() {
  let rig = rig("owners-reminder")
  let assert Ok(id) =
    project_host.owners_reminder(
      rig.handle,
      tools.SetReminder("Read the open pull requests.", 10, Some(24)),
    )
    as "the owner sets one"
  let assert Ok(routers) =
    project_host.remind(rig.handle, tools.SetReminder("Look at CI.", 20, None))
    as "the router sets one"
  let assert Ok(rows) = project_host.reminders(rig.handle) as "they are listed"
  assert list.map(
      project_notebook.reminders(
        json.Object([#("reminders", json.Array(rows))]),
      ),
      fn(each) { #(each.id, each.when) },
    )
    == [
      #(id, "in 10 minutes, then every 24 hours, set by you"),
      #(routers, "in 20 minutes, set by the router"),
    ]
  assert project_host.owners_reminder(rig.handle, tools.DropReminder(routers))
    == Ok(routers)

  // Who set it survives a restart, and the router is told.
  let again = restarted(rig)
  clock_dial.advance(again.dial, 10 * 60_000)
  let text = news(again)
  assert string.contains(text, "A reminder the owner set")
  assert string.contains(text, "Read the open pull requests.")
}

// Approving proposed instructions writes them, and is refused when the owner has
// changed the instructions since the card was made.
pub fn proposed_instructions_are_written_when_approved_test() {
  let held = cell.new("Run make check.")
  let written = process.new_subject()
  let rig = rig("instructs")
  let ports =
    project_host.Ports(
      ..{ rig.config.ports }(),
      about: fn() { Ok(project_host.About("repo", "", "", cell.get(held))) },
      set_instructions: fn(text) {
        process.send(written, text)
        Ok(Nil)
      },
    )
  let rig =
    restarted(
      Rig(
        ..rig,
        config: project_host.Config(..rig.config, ports: fn() { ports }),
      ),
    )
  let propose = fn(value) {
    let assert Ok(_) =
      project_host.propose_setting(
        rig.handle,
        tools.SettingChange("instructions", value, "They are out of date."),
      )
      as "the change is proposed"
    let assert [row] = board(rig).proposals as "one proposal waits"
    let assert json.Object(fields) = row as "a row is an object"
    let assert Ok(json.String(id)) = list.key_find(fields, "id")
      as "a row has an id"
    id
  }
  let approve = fn(id) {
    project_host.settle_proposal(
      rig.handle,
      id,
      project_records.Approve,
      "owner",
    )
  }

  let first = propose("Run make check and make lint.")
  assert process.receive(written, 100) == Error(Nil)
  cell.update(held, fn(_) { "Something the owner wrote." })
  let assert Error(_) = approve(first) as "the text under it moved"

  let second = propose("Run make lint too.")
  assert approve(second) == Ok(Nil)
  assert process.receive(written, 1000) == Ok("Run make lint too.")
}
