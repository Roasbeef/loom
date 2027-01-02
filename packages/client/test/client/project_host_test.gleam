//// The project actor over a real ledger file and the real engine, with the
//// daemon's side replaced by recording fakes.
////
//// What the fakes stand for matters to what is claimed. `start_session` is a
//// function of the request key alone, as the registry's `create_scoped` is, so
//// a host that calls it twice for one assignment gets one session. The
//// endpoints record the commands they are given instead of running a session.
//// Everything the claims are about is real: the ledger, the replay, the
//// engine, the idempotency keys and the order of writes.

import client/daemon/project_book
import client/daemon/project_host
import client/daemon/project_start
import client/internal/ffi_os
import client/peer_mail
import client/project_handover
import client/project_news
import client/project_reactions
import client/project_records
import client/project_repo
import client/project_settings
import client/projectseam
import client/worktrees
import core/json
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import project/engine
import project/event
import project/model
import project/state
import simplifile
import storage/project_ledger
import support/project_ports
import support/project_rig
import support/worktree_rig
import telemetry/log
import tools/project as tools
import weft/poll

type Seen {
  Started(key: String)
  Sent(session: String, command: peer_mail.Command)
}

type Rig {
  Rig(config: project_host.Config, seen: Subject(Seen))
}

fn rig(name: String) -> Rig {
  let directory =
    "build/project-host-"
    <> name
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete(directory)
  let assert Ok(Nil) = bootstrap.ensure_private_directory("build")
    as "the build directory exists"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "the scratch directory is made"
  let seen = process.new_subject()
  let ports =
    project_host.Ports(
      ..project_ports.inert(),
      start_session: fn(request: project_host.StartRequest) {
        process.send(seen, Started(request.key))
        Ok("session-" <> request.key)
      },
      endpoint_of: fn(session) {
        Ok(
          peer_mail.Endpoint(session, fn(command) {
            process.send(seen, Sent(session, command))
            Ok(json.Null)
          }),
        )
      },
    )
  Rig(
    config: project_host.Config(
      unchecked: project_handover.HoldUnchecked,
      project: "p1",
      workspace: "/work/repo",
      router_session: "router-1",
      ledger_path: directory <> "/ledger.db",
      max_workers: 2,
      tick_ms: 3_600_000,
      router_turn_ms: 3_600_000,
      policy: project_host.idle_policy,
      ports: fn() { ports },
    ),
    seen:,
  )
}

fn start(rig: Rig) -> project_host.Handle {
  let assert Ok(handle) = project_host.start(rig.config)
    as "the project actor starts"
  handle
}

// Every message the fakes recorded so far, oldest first.
fn drain(seen: Subject(Seen)) -> List(Seen) {
  case process.receive(seen, 200) {
    Ok(one) -> [one, ..drain(seen)]
    Error(Nil) -> []
  }
}

fn accept(trigger: String) -> tools.Item {
  tools.Item(
    trigger: model.TriggerId(trigger),
    action: tools.Accept(model.title("work on " <> trigger), None),
    holds: [],
    related: [],
    prior_hand_back: None,
  )
}

fn stop(handle: project_host.Handle) -> Nil {
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has an owner"
  process.unlink(pid)
  process.kill(pid)
  process.sleep(50)
}

// The key a worker for a ticket's first assignment is created under.
fn first_key(ticket: String) -> String {
  "project:p1:" <> ticket <> ":1"
}

fn board_json(handle: project_host.Handle) -> String {
  let assert Ok(shown) = project_host.board(handle, 0) as "the board reads"
  json.to_string(json.Array(shown.tickets))
}

pub fn two_triggers_become_two_workers_in_distinct_sessions_test() {
  let rig = rig("two")
  let handle = start(rig)
  let assert Ok(project_host.Posted(_)) =
    project_host.post(handle, "a", "fix a")
  let assert Ok(project_host.Posted(_)) =
    project_host.post(handle, "b", "fix b")

  // The engine offers one batch at a time. The second candidate waits in the
  // queue while the router holds the first and reaches it once that turn ends.
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("b")])

  // Two workers start under keys derived from the tickets, and each is given
  // its own trigger.
  let after = drain(rig.seen)
  let offered =
    list.filter_map(after, fn(each) {
      case each {
        Sent("router-1", peer_mail.Trigger(from:, text:, ..)) ->
          Ok(#(from.trigger, from.source, text))
        _ -> Error(Nil)
      }
    })

  // The router is offered each candidate with the trigger origin and the body
  // the owner typed, and nothing else.
  assert list.contains(offered, #("a", "composer", "fix a"))
  assert list.contains(offered, #("b", "composer", "fix b"))
  let keys =
    list.filter_map(after, fn(each) {
      case each {
        Started(key) -> Ok(key)
        Sent(..) -> Error(Nil)
      }
    })
  assert list.sort(keys, string.compare) == [first_key("t-a"), first_key("t-b")]
  let delivered =
    list.filter_map(after, fn(each) {
      case each {
        Sent(session, peer_mail.Trigger(from:, ..)) ->
          Ok(#(session, from.trigger))
        _ -> Error(Nil)
      }
    })
  assert list.contains(delivered, #("session-" <> first_key("t-a"), "a"))
  assert list.contains(delivered, #("session-" <> first_key("t-b"), "b"))
}

pub fn a_report_reaches_the_board_test() {
  let rig = rig("report")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")

  let assert Ok(Nil) =
    project_host.report(
      handle,
      worker,
      tools.WorkerReport(tools.Waiting, Some("which database?")),
    )
  let board = board_json(handle)
  assert string.contains(board, "person/answer")
  assert string.contains(board, "which database?")

  // A session that is no assignment's has no report to make.
  let assert Error(tools.NotPermitted(_)) =
    project_host.report(
      handle,
      "stranger",
      tools.WorkerReport(tools.Progress, None),
    )
}

pub fn a_restart_replays_the_same_board_and_starts_no_second_session_test() {
  let rig = rig("restart")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("b")])
  let before = board_json(handle)
  let started_before =
    drain(rig.seen)
    |> list.count(fn(each) {
      case each {
        Started(_) -> True
        Sent(..) -> False
      }
    })
  assert started_before == 2

  stop(handle)
  let again = start(rig)

  // The state is rebuilt from the ledger alone, and nothing that was settled
  // is performed again.
  assert board_json(again) == before
  let restarted =
    drain(rig.seen)
    |> list.filter(fn(each) {
      case each {
        Started(_) -> True
        Sent(..) -> False
      }
    })
  assert restarted == []
}

// The end of a project whose word is given (protocol-change/166). A slot that a stopped
// ticket leaves goes to the next in line at once, so the end has to go on until nobody is
// left. It is the ledger that says so, for the actor is gone.
pub fn an_ended_project_leaves_no_ticket_at_work_test() {
  let rig = rig("ended")
  let rig =
    Rig(..rig, config: project_host.Config(..rig.config, max_workers: 4))
  let handle = start(rig)
  list.each(["a", "b", "c", "d", "e", "f"], fn(letter) {
    let assert Ok(_) = project_host.post(handle, letter, "fix " <> letter)
      as "the owner posts"
    let assert Ok([tools.Applied]) =
      project_host.route(handle, [accept(letter)])
      as "the router takes it"
    Nil
  })

  // Four are at work and two wait for a slot. A session is asked for a moment after the
  // router took the post, so each is waited for.
  await_started(rig, 4)
  assert project_host.retire(handle) |> result.is_error
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has a process"
  let watch = process.monitor(pid)
  assert project_host.end(handle, by: "the test") == Ok(Nil)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(5000)
    as "the actor is gone"
  assert project_host.working_at_rest(rig.config) == Ok(0)
}

pub fn a_failed_start_retries_under_the_same_key_test() {
  let rig = rig("retry")
  let attempts: Subject(String) = process.new_subject()
  let ports = rig.config.ports()
  let flaky =
    project_host.Ports(
      ..ports,
      start_session: fn(request: project_host.StartRequest) {
        process.send(attempts, request.key)
        Error("registry busy")
      },
    )
  let config =
    project_host.Config(..rig.config, tick_ms: 100, ports: fn() { flaky })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  process.sleep(2500)
  let keys = collect_keys(attempts, [])
  assert keys != []
  assert list.all(keys, fn(key) { key == first_key("t-a") })
}

// The rows still queued for the project, read from a ledger file the actor is
// no longer using.
fn queued_kinds(rig: Rig) -> List(String) {
  let assert Ok(ledger) = project_ledger.open(rig.config.ledger_path)
    as "the ledger opens"
  let assert Ok(rows) =
    project_ledger.effects_due(ledger, ffi_os.system_time_ms() * 2, 50)
    as "the due rows read"
  let assert Ok(Nil) = project_ledger.close(ledger) as "the ledger closes"
  list.map(rows, fn(row) { row.kind })
}

// An assignment that never got a session has nothing to deliver to, and its
// `deliver` row must not wait for one for ever: fifty such rows fill the page
// of due rows the actor reads and starve every row behind them.
pub fn a_delivery_for_an_assignment_that_failed_to_start_is_settled_test() {
  let rig = rig("deliver-orphan")
  let flaky =
    project_host.Ports(
      ..rig.config.ports(),
      now_ms: project_ports.racing_clock(),
      start_session: fn(_) { Error("registry busy") },
    )
  let config =
    project_host.Config(..rig.config, tick_ms: 50, ports: fn() { flaky })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // The fifth failed start gives the assignment up.
  let assert Ok(Nil) =
    poll_until(fn() {
      string.contains(ticket_text(handle), "did not start after 5 attempts")
    })

  // The actor performs a pass every tick; give it the passes that settle the
  // delivery, then read what it left behind.
  process.sleep(500)
  stop(handle)
  assert !list.contains(queued_kinds(rig), "deliver")
}

// Counts the calls made to it, from any process: each call answers how many
// there have been, itself included.
fn counter() -> fn() -> Int {
  let made = process.new_subject()
  process.spawn_unlinked(fn() {
    let requests = process.new_subject()
    process.send(made, requests)
    count(requests, 1)
  })
  let assert Ok(requests) = process.receive(made, 1000)
    as "the counter's process starts"
  fn() { process.call(requests, 1000, fn(reply) { reply }) }
}

fn count(requests: Subject(Subject(Int)), next: Int) -> Nil {
  let reply = process.receive_forever(requests)
  process.send(reply, next)
  count(requests, next + 1)
}

// A killed daemon leaves its sessions' writer leases to run out, and a message
// to such a session is refused until then. A delivery that is refused for
// longer than five attempts is still inside that wait, and giving up there
// would put the ticket in `person/delivery` for an input that only had to wait.
pub fn a_delivery_is_retried_as_long_as_a_reopen_is_test() {
  let rig = rig("deliver-lease")
  let calls = counter()
  let ports = rig.config.ports()
  let leased =
    project_host.Ports(
      ..ports,
      now_ms: project_ports.racing_clock(),
      endpoint_of: fn(session) {
        case string.starts_with(session, "session-") && calls() <= 6 {
          True -> Error(peer_mail.Unreachable)
          False -> ports.endpoint_of(session)
        }
      },
    )
  let config =
    project_host.Config(..rig.config, tick_ms: 50, ports: fn() { leased })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // The input reaches the worker on the seventh try, and the ticket never
  // asked a person to look at a delivery.
  let assert Ok(Nil) =
    poll_until(fn() {
      list.any(drain(rig.seen), fn(each) {
        case each {
          Sent(_, peer_mail.Trigger(from:, ..)) -> from.trigger == "a"
          Sent(..) | Started(_) -> False
        }
      })
    })
  assert !string.contains(board_json(handle), "person/delivery")
}

fn collect_keys(from: Subject(String), found: List(String)) -> List(String) {
  case process.receive(from, 50) {
    Ok(key) -> collect_keys(from, [key, ..found])
    Error(Nil) -> found
  }
}

// The daemon builds a worker's jail from its ticket's Mandate while the actor
// waits for the session, so the actor has to have told the daemon the Mandate
// first. This pins the order: the Mandate comes before the start, and a
// restarted actor tells it again before it performs anything.
pub fn a_mandate_is_told_before_its_worker_starts_and_again_after_a_restart_test() {
  let rig = rig("mandate")
  let told: Subject(String) = process.new_subject()
  let recording =
    project_host.Ports(
      ..rig.config.ports(),
      remember_mandate: fn(ticket, mandate: model.Mandate) {
        let strength = case mandate.strength {
          model.Explicit -> "explicit"
          model.Inferred -> "inferred"
        }
        process.send(told, "mandate:" <> ticket <> ":" <> strength)
      },
      start_session: fn(request: project_host.StartRequest) {
        process.send(told, "start:" <> request.key)
        Ok("session-" <> request.key)
      },
    )
  let config = project_host.Config(..rig.config, ports: fn() { recording })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  assert list.reverse(collect_keys(told, []))
    == ["mandate:t-a:explicit", "start:" <> first_key("t-a")]

  // The restart replays the ledger and starts nothing, but it tells the
  // Mandate again, so a worker opened afterwards can be built.
  stop(handle)
  let assert Ok(again) = project_host.start(config) as "the actor restarts"
  assert list.reverse(collect_keys(told, [])) == ["mandate:t-a:explicit"]
  stop(again)
}

pub fn a_human_turn_is_recorded_once_test() {
  let rig = rig("human")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")
  let _ = drain(rig.seen)

  project_host.human_turn(handle, worker, "entry-9", "owner", "use sqlite")
  project_host.human_turn(handle, worker, "entry-9", "owner", "use sqlite")

  // One trigger, and the thread holds it once. The turn is not echoed back to
  // the worker that typed it.
  let assert Ok(card) =
    project_host.read(handle, tools.TriggerCard(model.TriggerId("h-entry-9")))
  assert string.contains(json.to_string(card), "use sqlite")
  let assert Ok(thread) =
    project_host.read(handle, tools.ThreadCard(model.ThreadId("a")))
  let text = json.to_string(thread)
  let occurrences = list.length(string.split(text, "h-entry-9")) - 1
  assert occurrences == 1
  let echoed =
    drain(rig.seen)
    |> list.filter(fn(each) {
      case each {
        Sent(_, peer_mail.Trigger(from:, ..)) -> from.trigger == "h-entry-9"
        _ -> False
      }
    })
  assert echoed == []
}

// The owner's turn typed into a worker is recorded under their principal, a
// digest nobody reads. The ticket shows it as the owner, and another actor
// keeps their own name.
pub fn a_human_turn_is_shown_under_a_name_and_not_a_digest_test() {
  let rig = rig("shown")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")
  let digest = string.repeat("ab", 32)

  project_host.human_turn(
    handle,
    worker,
    "e-1",
    "owner-" <> digest,
    "use sqlite",
  )
  project_host.human_turn(handle, worker, "e-2", "pat", "and wal")
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(ticket_text(handle), "and wal") })
  let text = ticket_text(handle)
  assert string.contains(text, "\"actor\":\"owner\"")
  assert string.contains(text, "\"actor\":\"pat\"")
  assert !string.contains(text, digest)
}

pub fn a_refused_route_item_does_not_cost_the_others_test() {
  let rig = rig("refuse")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")

  // The second item names a message that was never offered.
  let assert Ok([tools.Applied, tools.Declined(reason)]) =
    project_host.route(handle, [accept("a"), accept("ghost")])
  assert reason != ""
  let board = board_json(handle)
  assert string.contains(board, "t-a")
  assert !string.contains(board, "t-ghost")
}

// The note a restart sends, as the worker's endpoint saw it.
fn recovery_notes(seen: List(Seen)) -> List(#(String, String, String)) {
  list.filter_map(seen, fn(each) {
    case each {
      Sent(session, peer_mail.Trigger(from:, text:, ..))
        if from.source == "harness"
      -> Ok(#(session, from.trigger, text))
      Sent(..) | Started(_) -> Error(Nil)
    }
  })
}

pub fn a_restart_tells_a_running_worker_once_test() {
  let rig = rig("recovery")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")

  // The first run of the actor has nothing to recover from.
  assert recovery_notes(drain(rig.seen)) == []

  // The first restart finds the assignment running and tells its worker, in
  // the harness's words, to check its worktree and the source before it
  // repeats an outside action.
  stop(handle)
  let again = start(rig)
  let assert [#(session, trigger, text)] = recovery_notes(drain(rig.seen))
    as "one recovery note after the first restart"
  assert session == worker
  assert trigger == "recovery-t-a-1"
  assert string.contains(text, "check your worktree and the source")

  // A second restart finds the pair in the ledger and sends nothing.
  let board = board_json(again)
  stop(again)
  let third = start(rig)
  assert recovery_notes(drain(rig.seen)) == []
  assert board_json(third) == board
}

pub fn a_worker_that_never_ran_is_not_told_of_a_restart_test() {
  let rig = rig("never-ran")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")

  // The ticket is posted and never accepted, so there is no assignment.
  stop(handle)
  let _again = start(rig)
  assert recovery_notes(drain(rig.seen)) == []
}

// A host whose release port records what it was asked and answers `outcome`.
fn releasing(
  rig: Rig,
  outcome: project_host.Released,
) -> #(project_host.Config, Subject(project_host.ReleaseRequest)) {
  let asked = process.new_subject()
  let ports =
    project_host.Ports(..rig.config.ports(), release_worktree: fn(request) {
      process.send(asked, request)
      Ok(outcome)
    })
  #(project_host.Config(..rig.config, ports: fn() { ports }), asked)
}

pub fn an_ended_ticket_releases_its_worktree_test() {
  let rig = rig("release")
  let #(config, asked) = releasing(rig, project_host.Removed)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // A live ticket keeps its tree.
  assert process.receive(asked, 100) == Error(Nil)

  // A person's stop ends the ticket, and its tree is asked to go.
  let assert Ok(Nil) = project_host.stop_ticket(handle, "t-a", "owner")
  let assert Ok(request) = process.receive(asked, 2000)
    as "the worktree is released"
  assert request == project_host.ReleaseRequest("t-a", 1)
  assert !string.contains(board_json(handle), "reason")
}

pub fn a_worktree_with_unpushed_commits_stays_and_the_board_names_it_test() {
  let rig = rig("kept")
  let kept =
    project_host.Kept(
      path: "/state/worktrees/p1/t-a-1",
      reason: "it holds 2 commits absent from the base",
    )
  let #(config, asked) = releasing(rig, kept)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok(Nil) = project_host.stop_ticket(handle, "t-a", "owner")
  let assert Ok(_) = process.receive(asked, 2000) as "the worktree is released"

  // The board names the tree and says why it stayed.
  let board = board_json(handle)
  assert string.contains(board, "/state/worktrees/p1/t-a-1")
  assert string.contains(board, "2 commits absent from the base")

  // The record is in the ledger, so a restart shows the same.
  stop(handle)
  let assert Ok(again) = project_host.start(config) as "the actor restarts"
  assert board_json(again) == board
}

// --- a ledger written by hand --------------------------------------------------------
//
// A crash leaves the ledger as it was at the instant of the crash. The tests
// below build that ledger line by line, so each starts the actor in the state
// a crash between two writes would leave, and no test needs a way to crash the
// actor at an exact instruction.

fn engine_config() -> state.Config {
  state.Config(
    project: model.ProjectId("p1"),
    workspace: "/work/repo",
    max_workers: 2,
    queue_limit: 100,
    attention_limit: 5,
    policy_version: "v1",
  )
}

fn arrival(trigger: String) -> event.Event {
  event.TriggerArrived(
    model.Trigger(
      id: model.TriggerId(trigger),
      source: model.SourceId("composer"),
      thread: model.ThreadId(trigger),
      actor: model.ActorId("owner"),
      inputs: model.Inputs(
        sender: model.Owner,
        addressing: model.Addressed,
        rule: None,
        answers: model.AnswersWithheld,
      ),
      generation: 0,
      at_ms: 1,
    ),
    model.ActorId("loom"),
  )
}

fn routed(trigger: String) -> event.Event {
  event.Routed(
    model.Routing(
      trigger: model.TriggerId(trigger),
      kind: model.Accept(model.title("work on " <> trigger)),
      holds: [],
      related: [],
      prior_hand_back: None,
      agent: None,
    ),
    None,
  )
}

// One line of the hand-written ledger: an event with the rows its effects
// become, or a host record.
type Line {
  Fact(event.Event)
  Written(project_records.Record)
}

// Appends the lines to the rig's ledger, computing each event's effect rows
// with the engine itself, as the actor would have. Rows are written for the
// events named in `queued` only: an effect whose row a crash would have left
// unsettled is the point of the test, and the rest are rows the first run
// settled.
fn seed(rig: Rig, lines: List(Line), queued: List(String)) -> Nil {
  let assert Ok(ledger) = project_ledger.open(rig.config.ledger_path)
    as "the ledger opens"
  let now = ffi_os.system_time_ms()
  let _ =
    list.fold(lines, state.start(engine_config()), fn(current, line) {
      case line {
        Written(record) -> {
          let assert Ok(_) =
            project_ledger.append(
              ledger,
              project_records.encode_record(record),
              now,
            )
            as "a record is written"
          current
        }
        Fact(incoming) -> {
          let assert Ok(#(next, effects)) = engine.apply(current, incoming)
            as "the engine takes the seeded event"
          let rows = case list.contains(queued, event_word(incoming)) {
            True -> project_records.drafts(1, now, effects)
            False -> []
          }
          let assert Ok(_) =
            project_ledger.append_with_effects(
              ledger,
              project_records.encode_event(incoming),
              now,
              rows,
            )
            as "an event is written"
          next
        }
      }
    })
  let assert Ok(Nil) = project_ledger.close(ledger) as "the ledger closes"
  Nil
}

// The tag of an event, for choosing which seeded events leave rows.
fn event_word(incoming: event.Event) -> String {
  case incoming {
    event.Routed(..) -> "routed"
    event.SessionBound(..) -> "bound"
    _ -> "other"
  }
}

// A ticket whose first worker was bound to `s-1` and has not been marked live:
// the instant after the first of the two events that `started` writes.
fn bound_not_live(rig: Rig) -> Nil {
  seed(
    rig,
    [
      Written(project_records.TriggerText("a", "composer", "owner", "fix a")),
      Fact(arrival("a")),
      Fact(routed("a")),
      Fact(event.SessionBound(model.TicketId("t-a"), 1, model.SessionId("s-1"))),
    ],
    ["routed"],
  )
}

pub fn a_crash_between_binding_and_going_live_still_marks_the_worker_live_test() {
  let rig = rig("bound")
  bound_not_live(rig)
  let handle = start(rig)

  // The start row is still due, finds the session already bound, and finishes
  // the pair. The ticket is not left queued, and no second session is made.
  let board = board_json(handle)
  assert string.contains(board, "\"stage\":\"working\"")
  assert !string.contains(board, "\"stage\":\"queued\"")
  let assert Ok(["s-1"]) = project_host.live_sessions(handle)
  assert list.filter(drain(rig.seen), fn(each) {
      case each {
        Started(_) -> True
        Sent(..) -> False
      }
    })
    == []

  // A restart finds the pair complete: the ticket is still working, in the
  // same session, and no second one is started.
  stop(handle)
  let again = start(rig)
  assert string.contains(board_json(again), "\"stage\":\"working\"")
  let assert Ok(["s-1"]) = project_host.live_sessions(again)
}

// A ticket whose first worker is live and has asked a question, followed by
// whatever else `after` says happened.
fn asked_a_question(rig: Rig, question: Int, after: List(Line)) -> Nil {
  seed(
    rig,
    list.append(
      [
        Written(project_records.TriggerText("a", "composer", "owner", "fix a")),
        Fact(arrival("a")),
        Fact(routed("a")),
        Fact(event.SessionBound(
          model.TicketId("t-a"),
          1,
          model.SessionId("s-1"),
        )),
        Fact(event.AssignmentLive(model.TicketId("t-a"), 1)),
        Written(project_records.QuestionText("t-a", question, "which database?")),
        Fact(event.Reported(
          model.TicketId("t-a"),
          1,
          model.Waiting(model.Asking(question)),
          model.NoHead,
        )),
      ],
      after,
    ),
    [],
  )
}

// The triggers a session's endpoint was handed, with where they said they came
// from.
fn handed(
  seen: List(Seen),
  session: String,
) -> List(#(String, String, String, String, peer_mail.Wake)) {
  list.filter_map(seen, fn(each) {
    case each {
      Sent(found, peer_mail.Trigger(from:, text:, wake:, ..))
        if found == session
      -> Ok(#(from.source, from.actor, from.trigger, text, wake))
      Sent(..) | Started(_) -> Error(Nil)
    }
  })
}

pub fn a_persons_answer_reaches_the_worker_as_the_owners_words_test() {
  let rig = rig("answer")
  asked_a_question(rig, 5, [])
  let handle = start(rig)
  let _ = drain(rig.seen)

  let assert Ok(Nil) =
    project_host.answer(handle, "t-a", 5, "use sqlite", "owner")

  // The worker's session is handed the text under the owner's source with the
  // principal as the actor, keyed by the ticket and the question, and it may be
  // woken, because a worker waiting on an answer is idle.
  let delivered = handed(drain(rig.seen), "s-1")
  assert delivered
    == [
      #("owner", "owner", "a~t-a~5", "use sqlite", peer_mail.MayWake),
    ]

  // The row is settled, so a restart hands over nothing.
  stop(handle)
  let _again = start(rig)
  assert handed(drain(rig.seen), "s-1") == []
}

pub fn an_answer_with_no_live_worker_goes_on_the_next_assignment_test() {
  let rig = rig("answer-held")
  asked_a_question(rig, 5, [
    Fact(event.AssignmentEnded(model.TicketId("t-a"), 1, model.SessionCrashed)),
  ])
  let handle = start(rig)
  let _ = drain(rig.seen)

  // Nobody is there to receive the answer, and the answer is not lost.
  let assert Ok(Nil) =
    project_host.answer(handle, "t-a", 5, "use sqlite", "owner")
  assert handed(drain(rig.seen), "s-1") == []

  // A retry starts a new worker. It is told what the ticket was opened for and
  // then the answer, in that order, because the first worker's session took the
  // opening message with it.
  let assert Ok(Nil) = project_host.retry(handle, "t-a", "owner")
  let worker = "session-" <> "project:p1:t-a:2"
  let delivered = process.new_subject()
  let assert Ok(Nil) =
    poll_until(fn() {
      case handed(drain(rig.seen), worker) {
        [first, second, ..] -> {
          process.send(delivered, #(first, second))
          True
        }
        _ -> False
      }
    })
  let assert Ok(#(first, second)) = process.receive(delivered, 0)
  assert first == #("composer", "owner", "a", "fix a", peer_mail.MayWake)
  assert second
    == #("owner", "owner", "a~t-a~5", "use sqlite", peer_mail.MayWake)
}

// Polls a condition for a few seconds, on the caller's own process.
fn poll_until(condition: fn() -> Bool) -> Result(Nil, Nil) {
  case
    poll.until(within: 10_000, every: 25, attempt: fn() {
      case condition() {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
  {
    poll.Answered(Nil) -> Ok(Nil)
    poll.Expired | poll.Failed(_) -> Error(Nil)
  }
}

// --- who owns an actor ---------------------------------------------------------------

pub fn an_actor_outlives_the_caller_that_started_it_test() {
  let rig = rig("owned")
  let assert Ok(book) = project_book.start() as "the book starts"
  let started = process.new_subject()

  // A caller asks for the actor and then fails, the way a control request's
  // handler does when something it does afterwards crashes.
  let _caller =
    process.spawn_unlinked(fn() {
      let assert Ok(handle) = project_book.launch(book, rig.config)
        as "the actor starts"
      process.send(started, handle)
      panic as "the request failed after it started the project"
    })
  let assert Ok(handle) = process.receive(started, 5000)
    as "the caller got a handle"
  process.sleep(200)

  // The project still answers, and the table still lists it.
  let assert Ok(_) = project_host.board(handle, 0)
  let assert Ok(listed) = project_book.get(book, "p1")
  assert listed == handle
}

// --- the router's second chances -----------------------------------------------------

pub fn a_candidate_the_router_never_decides_waits_on_the_board_for_a_person_test() {
  let rig = rig("unrouted")
  let config =
    project_host.Config(..rig.config, tick_ms: 50, router_turn_ms: 100)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")

  // The router is offered the message and never routes it. After three offers
  // the board lists it, with its text, for a person.
  let assert Ok(Nil) =
    poll_until(fn() {
      let assert Ok(shown) = project_host.board(handle, 0)
      shown.unrouted != []
    })
  let assert Ok(shown) = project_host.board(handle, 0)
  let listed = json.to_string(json.Array(shown.unrouted))
  assert string.contains(listed, "\"trigger\":\"a\"")
  assert string.contains(listed, "fix a")
  assert string.contains(listed, "3 times")

  // No more offers go out for it.
  let offers = fn() {
    list.count(drain(rig.seen), fn(each) {
      case each {
        Sent("router-1", peer_mail.Trigger(from:, ..)) -> from.trigger == "a"
        Sent(..) | Started(_) -> False
      }
    })
  }
  let _ = offers()
  assert offers() == 0

  // A person queues it again, and it is offered once more and leaves the list.
  let assert Ok(Nil) = project_host.requeue(handle, "a", "owner")
  let assert Ok(Nil) =
    poll_until(fn() {
      let assert Ok(after) = project_host.board(handle, 0)
      after.unrouted == []
    })
}

// The messages the router was sent for one candidate, by their receipt ids.
fn receipts(seen: List(Seen), trigger: String) -> List(String) {
  list.filter_map(seen, fn(each) {
    case each {
      Sent("router-1", peer_mail.Trigger(from:, message_id:, ..))
        if from.trigger == trigger
      -> Ok(message_id)
      Sent(..) | Started(_) -> Error(Nil)
    }
  })
}

// A candidate offered again has to reach the router again. The receipt that
// makes a delivery safe to repeat is keyed on the offer as well, so the second
// and third offers are admitted and the router is woken for each, where before
// they admitted nothing and each waited out the whole turn deadline.
pub fn each_offer_of_a_candidate_reaches_the_router_under_its_own_receipt_test() {
  let rig = rig("receipts")
  let config =
    project_host.Config(..rig.config, tick_ms: 50, router_turn_ms: 100)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok(Nil) =
    poll_until(fn() {
      let assert Ok(shown) = project_host.board(handle, 0)
      shown.unrouted != []
    })
  let told = receipts(drain(rig.seen), "a")
  assert list.length(told) == 3
  assert list.unique(told) == told
}

// A model that wrote its answer as plain text hears the same message again, and
// without a word about it writes the same answer to nobody each time. The first
// offer says nothing, and neither does the first after a person's requeue.
pub fn a_candidate_offered_again_says_that_nothing_reached_anybody_test() {
  let rig = rig("again")
  let config =
    project_host.Config(..rig.config, tick_ms: 50, router_turn_ms: 100)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "How far is it?")
  let unrouted = fn() {
    let assert Ok(shown) = project_host.board(handle, 0)
    shown.unrouted != []
  }
  let expected = [
    "How far is it?",
    project_news.again("How far is it?"),
    project_news.again("How far is it?"),
  ]
  let assert Ok(Nil) = poll_until(unrouted)
  assert offered_texts(drain(rig.seen), "a") == expected

  let assert Ok(Nil) = project_host.requeue(handle, "a", "owner")
  let assert Ok(Nil) = poll_until(unrouted)
  assert offered_texts(drain(rig.seen), "a") == expected
}

// What the router was sent for one candidate, in order.
fn offered_texts(seen: List(Seen), trigger: String) -> List(String) {
  list.filter_map(seen, fn(each) {
    case each {
      Sent("router-1", peer_mail.Trigger(from:, text:, ..))
        if from.trigger == trigger
      -> Ok(text)
      Sent(..) | Started(_) -> Error(Nil)
    }
  })
}

// A session admits nothing for a receipt it has seen. A person's requeue starts
// the count of offers again, so the offers after it need receipts that none of
// the offers before it had, or the router would never hear of them.
pub fn a_requeued_candidate_reaches_the_router_under_new_receipts_test() {
  let rig = rig("requeued-receipts")
  let config =
    project_host.Config(..rig.config, tick_ms: 50, router_turn_ms: 100)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let unrouted = fn() {
    let assert Ok(shown) = project_host.board(handle, 0)
    shown.unrouted != []
  }
  let assert Ok(Nil) = poll_until(unrouted)
  let before = receipts(drain(rig.seen), "a")

  // The requeue takes it off the list, and three more offers put it back.
  let assert Ok(Nil) = project_host.requeue(handle, "a", "owner")
  let assert Ok(Nil) = poll_until(unrouted)
  let after = receipts(drain(rig.seen), "a")
  assert list.length(after) == 3
  assert list.unique(list.append(before, after)) == list.append(before, after)
}

// A batch the router refuses is tried again later, on its own back-off. The
// deadline of the turn before it has long passed by then, and must not end the
// turn of a batch the router never heard. The clock stands still after the
// second post, so the refused delivery is not due again and only that old
// deadline could move the candidate.
pub fn a_refused_batch_is_not_ended_by_the_turn_before_it_test() {
  let rig = rig("old-deadline")
  let world = spawn_world()
  let ports =
    project_host.Ports(
      ..rig.config.ports(),
      now_ms: fn() { process.call(world, 1000, GetNow) },
      endpoint_of: fn(session) {
        Ok(
          peer_mail.Endpoint(session, fn(command) {
            process.send(rig.seen, Sent(session, command))
            case command {
              peer_mail.Trigger(from:, ..) if from.trigger == "b" ->
                Error(peer_mail.Refused("held elsewhere"))
              _ -> Ok(json.Null)
            }
          }),
        )
      },
    )
  let config =
    project_host.Config(
      ..rig.config,
      tick_ms: 50,
      router_turn_ms: 1000,
      ports: fn() { ports },
    )
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // The deadline the first batch was given passes, and the second is refused.
  advance(world)
  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  process.sleep(500)
  assert list.length(receipts(drain(rig.seen), "b")) == 1
  let assert Ok(shown) = project_host.board(handle, 0) as "the board reads"
  assert shown.unrouted == []
}

// A batch the router held when the actor stopped is still its own after a
// restart, and its turn ends on a deadline that starts again. Without one the
// batch, and every message queued behind it, waited for good.
pub fn a_restart_does_not_strand_the_batch_the_router_held_test() {
  let rig = rig("stranded")
  let first = start(rig)
  let assert Ok(_) = project_host.post(first, "a", "fix a")
  let _ = drain(rig.seen)
  stop(first)

  let config =
    project_host.Config(..rig.config, tick_ms: 50, router_turn_ms: 100)
  let assert Ok(again) = project_host.start(config) as "the actor restarts"
  let assert Ok(Nil) =
    poll_until(fn() {
      let assert Ok(shown) = project_host.board(again, 0)
      shown.unrouted != []
    })
}

// A router that answers a batch and routes nothing ends its turn by finishing
// its run. The project hears it and offers again at once, three times in all,
// and then lists the candidate for a person. The turn deadline here is an hour,
// so only the run-end signal can be what moved it.
pub fn a_router_run_that_routes_nothing_ends_its_turn_without_the_deadline_test() {
  let rig = rig("run-end")
  let handle = start(rig)
  let began = ffi_os.system_time_ms()
  let assert Ok(_) = project_host.post(handle, "a", "fix a")

  // Each offer is answered by a run that ends with no decision, and each comes
  // under a receipt of its own.
  let answered = fn() {
    let assert Ok(Sent("router-1", peer_mail.Trigger(message_id:, ..))) =
      process.receive(rig.seen, 2000)
    project_host.router_run_ended(handle, ffi_os.system_time_ms())
    message_id
  }
  let first = answered()
  let second = answered()
  let third = answered()
  assert list.unique([first, second, third]) == [first, second, third]

  let assert Ok(Nil) =
    poll_until(fn() {
      let assert Ok(shown) = project_host.board(handle, 0)
      shown.unrouted != []
    })
  assert ffi_os.system_time_ms() - began < 5000

  // The third offer was the last, so nothing offers it again and a late run
  // end changes nothing.
  project_host.router_run_ended(handle, ffi_os.system_time_ms())
  assert receipts(drain(rig.seen), "a") == []
}

// The end of an earlier run, which reaches the project after the next batch
// was delivered, says nothing about that batch.
pub fn a_run_that_ended_before_the_batch_was_delivered_does_not_end_its_turn_test() {
  let rig = rig("late-end")
  let handle = start(rig)
  let long_ago = ffi_os.system_time_ms() - 60_000
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok(Sent("router-1", _)) = process.receive(rig.seen, 2000)
  project_host.router_run_ended(handle, long_ago)

  // The candidate is still on the router's table and nothing was offered again.
  let assert Error(Nil) = process.receive(rig.seen, 300)
  let assert Ok(table) = project_host.read(handle, tools.Candidates)
  assert string.contains(json.to_string(table), "\"id\":\"a\"")
}

// --- a worker at rest ----------------------------------------------------------------

// The ports with a worktree that has one commit, touching a protected path so
// that the engine sends the ticket to a person at once, and a record of which
// clone each reading was about.
fn reading_ports(rig: Rig, readings: Subject(Int)) -> project_host.Ports {
  project_host.Ports(
    ..rig.config.ports(),
    observe_head: fn(request: project_host.ObserveRequest) {
      process.send(readings, request.seq)
      Ok(project_host.Taken(project_host.Observed("abc", ["Makefile"])))
    },
  )
}

// A head with no commit of the worker's own, or with changes beside it that no
// commit holds, goes to a person with the host's words and never to the check.
pub fn a_head_with_no_work_in_it_goes_to_a_person_and_runs_no_check_test() {
  list.each(
    [
      #(model.NoCommits, "made no commit"),
      #(model.UncommittedChanges, "no commit has"),
    ],
    fn(case_) {
      let rig = rig("withheld")
      let ports =
        project_host.Ports(
          ..rig.config.ports(),
          observe_head: fn(_) {
            Ok(project_host.Withheld(commit: "abc", reason: case_.0))
          },
          run_check: fn(_) { panic as "a withheld head must not be checked" },
        )
      let config = project_host.Config(..rig.config, ports: fn() { ports })
      let assert Ok(handle) = project_host.start(config) as "the actor starts"
      let assert Ok(_) = project_host.post(handle, "a", "fix a")
      let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
      let worker = "session-" <> first_key("t-a")
      let assert Ok(Nil) =
        project_host.report(
          handle,
          worker,
          tools.WorkerReport(tools.Waiting, None),
        )
      let assert Ok(Nil) =
        poll_until(fn() { string.contains(board_json(handle), case_.1) })
      assert string.contains(board_json(handle), "person/review")
    },
  )
}

// protocol-change/174: with no check, the project's handover says whether an
// idle worker's commit waits for a person or goes out by itself.
pub fn a_commit_with_no_check_is_published_when_the_handover_says_so_test() {
  let rig = rig("unchecked")
  let published = process.new_subject()
  let ports =
    project_host.Ports(
      ..rig.config.ports(),
      observe_head: fn(_) {
        Ok(project_host.Taken(project_host.Observed("abc", ["src/a.go"])))
      },
      publish: fn(request: project_host.PublishRequest) {
        process.send(published, request)
        project_host.Opened("https://github.com/o/r/pull/1")
      },
    )
  let config =
    project_host.Config(
      ..rig.config,
      tick_ms: 50,
      unchecked: project_handover.PublishUnchecked,
      policy: project_host.Policy(
        ..project_host.idle_policy,
        publish: project_settings.PublishPullRequest,
      ),
      ports: fn() { ports },
    )
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok(Nil) =
    project_host.report(
      handle,
      "session-" <> first_key("t-a"),
      tools.WorkerReport(tools.Waiting, None),
    )

  let assert Ok(request) = process.receive(published, 5000)
    as "the commit is handed over"
  assert request.commit == "abc"
  assert string.contains(request.body, "no person has read the change")
  stop(handle)
}

// A worker moves its ticket only by reporting. One whose run ends after no
// report, or after progress alone, is shown as blocked and not as working.
pub fn a_worker_that_stops_without_saying_how_it_stands_is_blocked_test() {
  list.each([[], [tools.Progress]], fn(said) {
    let rig = rig("silent")
    let handle = start(rig)
    let assert Ok(_) = project_host.post(handle, "a", "fix a")
    let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
    let worker = "session-" <> first_key("t-a")
    let assert Ok(_) =
      poll_until(fn() { string.contains(board_json(handle), worker) })
    list.each(said, fn(status) {
      let assert Ok(Nil) =
        project_host.report(handle, worker, tools.WorkerReport(status, None))
    })

    project_host.worker_run_ended(handle, worker)
    assert string.contains(board_json(handle), "person/blocked")

    // The scanner's late copy of the progress report changes nothing.
    project_host.replay_report(
      handle,
      worker,
      tools.WorkerReport(tools.Progress, None),
    )
    assert string.contains(board_json(handle), "person/blocked")

    // The worker's next live word does.
    let assert Ok(Nil) =
      project_host.report(
        handle,
        worker,
        tools.WorkerReport(tools.Progress, None),
      )
    assert !string.contains(board_json(handle), "person/blocked")
    stop(handle)
  })
}

pub fn a_worker_that_asked_before_it_stopped_keeps_its_question_test() {
  let rig = rig("asked-then-stopped")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")
  let assert Ok(_) =
    poll_until(fn() { string.contains(board_json(handle), worker) })
  let assert Ok(Nil) =
    project_host.report(
      handle,
      worker,
      tools.WorkerReport(tools.Waiting, Some("which branch?")),
    )

  project_host.worker_run_ended(handle, worker)
  assert string.contains(board_json(handle), "person/answer")
  stop(handle)
}

pub fn the_assignment_after_a_rested_one_takes_the_same_session_test() {
  let rig = rig("rested")
  let readings = process.new_subject()
  let ports = reading_ports(rig, readings)
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")
  let idle = tools.WorkerReport(tools.Waiting, None)

  // The worker goes idle on work that waits for a person, and its assignment
  // ends while its session stays.
  let assert Ok(Nil) = project_host.report(handle, worker, idle)
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(ticket_text(handle), "done/rested") })
  assert string.contains(board_json(handle), "person/review")
  assert process.receive(readings, 1000) == Ok(1)

  // A retry gives the ticket a second assignment, which is bound to the same
  // session: no session is created, and the clone read is still the first.
  let _ = drain(rig.seen)
  let assert Ok(Nil) = project_host.retry(handle, "t-a", "owner")
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(ticket_text(handle), "\"seq\":2") })
  let assert Ok(Nil) = project_host.report(handle, worker, idle)
  assert process.receive(readings, 1000) == Ok(1)
  assert !list.any(drain(rig.seen), fn(each) {
    case each {
      Started(key) -> key == "project:p1:t-a:2"
      Sent(..) -> False
    }
  })
}

fn ticket_text(handle: project_host.Handle) -> String {
  case project_host.ticket(handle, "t-a") {
    Ok(detail) -> json.to_string(detail)
    Error(Nil) -> ""
  }
}

// --- a resumed ticket starts where its work stopped ---------------------------------------
//
// These tests run the production halves of a start (`project_start.worker_clone`)
// and of a head's intake (`project_start.observe`) over a real owner checkout and
// the shipped sandbox helper, with the actor, its ledger and its engine as they
// are. Only the session is a fake, because the claim is about the clone.

// Ports whose start makes the real clone and reports the request it was given,
// whose head is taken in through the real intake, and whose release goes through
// the real rule for a clone that holds nothing the host lacks.
fn cloning_ports(
  rig: Rig,
  repos: worktree_rig.Rig,
  layout: project_repo.Layout,
  requests: Subject(project_host.StartRequest),
) -> project_host.Ports {
  project_host.Ports(
    ..rig.config.ports(),
    start_session: fn(request: project_host.StartRequest) {
      use _clone <- result.map(project_start.worker_clone(
        repos.trees,
        layout,
        request,
      ))

      // The request is reported once the clone exists, so a test that reads
      // the clone after receiving the request never races its making.
      process.send(requests, request)
      "session-" <> request.key
    },
    observe_head: fn(request) {
      project_start.observe(layout, repos.trees, request)
    },
    release_worktree: fn(request: project_host.ReleaseRequest) {
      case
        project_repo.release(
          repos.trees,
          layout,
          project_start.tree_name(request.ticket, request.seq),
        )
      {
        worktrees.Removed -> Ok(project_host.Removed)
        worktrees.Kept(reason:) ->
          Ok(project_host.Kept(
            path: project_repo.clone_path(
              layout,
              project_start.tree_name(request.ticket, request.seq),
            ),
            reason:,
          ))
      }
    },
  )
}

fn resume(trigger: String, ticket: String) -> tools.Item {
  tools.Item(
    trigger: model.TriggerId(trigger),
    action: tools.Resume(model.TicketId(ticket)),
    holds: [],
    related: [],
    prior_hand_back: None,
  )
}

pub fn a_resumed_closed_tickets_second_clone_holds_the_first_assignments_commit_test() {
  let rig = rig("resume-seed")
  let repos = worktree_rig.rig("host-resume-seed")
  let layout = project_rig.started(repos)
  let requests = process.new_subject()
  let ports = cloning_ports(rig, repos, layout, requests)
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // The first worker has produced nothing, so its clone is the owner's checkout.
  let assert Ok(first) = process.receive(requests, 5000)
    as "the first worker is started"
  assert first.head == None
  let first_clone = project_repo.clone_path(layout, "t-a-1")
  assert worktree_rig.git(first_clone, ["rev-parse", "HEAD"])
    == worktree_rig.git(repos.root, ["rev-parse", "HEAD"])

  // It commits and goes idle. The host takes the commit into its repository,
  // records it as the ticket's head, and the assignment rests.
  let head =
    project_rig.commit(first_clone, [#("src/first.go", "package first\n")])
  let assert Ok(Nil) =
    project_host.report(
      handle,
      "session-" <> first_key("t-a"),
      tools.WorkerReport(tools.Waiting, None),
    )
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(ticket_text(handle), "done/rested") })

  // A person closes the ticket. Its clone held nothing the host lacks, so it is
  // removed, and the only copy of the work is the host repository's.
  let assert Ok(Nil) = project_host.close_ticket(handle, "t-a", "owner")
  let assert Ok(Nil) = poll_until(fn() { !worktree_rig.exists(first_clone) })

  // A later message on the thread resumes the ticket in a new assignment. Its
  // request carries the head, and its clone holds the first assignment's commit
  // on a branch of its own, with no remote.
  let assert Ok(_) = project_host.post(handle, "b", "more on a")
  let assert Ok([tools.Applied]) =
    project_host.route(handle, [resume("b", "t-a")])
  let assert Ok(second) = process.receive(requests, 5000)
    as "the resumed worker is started"
  assert second.seq == 2
  assert second.head == Some(head)
  let second_clone = project_repo.clone_path(layout, "t-a-2")
  assert worktree_rig.git(second_clone, ["rev-parse", "HEAD"]) == head
  assert worktree_rig.git(second_clone, ["rev-parse", "--abbrev-ref", "HEAD"])
    == "loom/t-a-2"
  assert worktree_rig.exists(second_clone <> "/src/first.go")
  assert worktree_rig.git(second_clone, ["remote"]) == ""
}

pub fn a_ticket_with_no_head_still_starts_from_the_owners_checkout_test() {
  let rig = rig("no-head-seed")
  let repos = worktree_rig.rig("host-no-head-seed")
  let layout = project_rig.started(repos)
  let requests = process.new_subject()
  let ports = cloning_ports(rig, repos, layout, requests)
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok(_first) = process.receive(requests, 5000)
    as "the first worker is started"

  // The owner's checkout moves on. A second ticket has no head either, so its
  // clone is the owner's checkout as it is now and not as the first was.
  worktree_rig.write(repos.root <> "/newer", "newer\n")
  worktree_rig.git(repos.root, ["add", "newer"])
  worktree_rig.git(repos.root, ["commit", "--quiet", "-m", "newer work"])
  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("b")])
  let assert Ok(second) = process.receive(requests, 5000)
    as "the second worker is started"
  assert second.head == None
  let clone = project_repo.clone_path(layout, "t-b-1")
  assert worktree_rig.git(clone, ["rev-parse", "HEAD"])
    == worktree_rig.git(repos.root, ["rev-parse", "HEAD"])
  assert worktree_rig.exists(clone <> "/newer")
}

// --- a worker that dies after it started ------------------------------------------------
//
// The registry's end bell reaches the actor as `session_gone`. The tests ring it
// by hand, as the bell does, and read what the board and the fakes then show.

// The board's text for a failed ticket and the host's reason, in one place.
const failed_stage = "person/failed"

const lost_prefix = "the worker's session ended without a report: "

pub fn a_worker_that_dies_reads_failed_with_its_reason_and_frees_its_slot_test() {
  let rig = rig("lost-worker")

  // One general slot and the one kept for a person's message: the third
  // ticket can start only when one of the first two gives its slot up.
  let config = project_host.Config(..rig.config, max_workers: 1)
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  let assert Ok(_) = project_host.post(handle, "c", "fix c")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("b")])
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("c")])
  let started = drain(rig.seen)
  assert list.contains(started, Started(first_key("t-a")))
  assert list.contains(started, Started(first_key("t-b")))
  assert !list.contains(started, Started(first_key("t-c")))
  assert !string.contains(board_json(handle), failed_stage)

  // The registry reports the worker's session lost, with the fault's words.
  project_host.session_gone(
    handle,
    "session-" <> first_key("t-a"),
    "agent_loop: Abnormal(\"model loop crashed\")",
  )

  // The ticket reads failed and names the cause, and its freed slot lets the
  // queued ticket start.
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(board_json(handle), failed_stage) })
  let board = board_json(handle)
  assert string.contains(board, lost_prefix)
  assert string.contains(board, "model loop crashed")
  let assert Ok(Nil) =
    poll_until(fn() {
      list.contains(drain(rig.seen), Started(first_key("t-c")))
    })

  // A second ring for the same session, such as the drain after a fault,
  // changes nothing: the ledger already holds the first cause.
  project_host.session_gone(
    handle,
    "session-" <> first_key("t-a"),
    "the session was stopped",
  )
  assert board_json(handle) == board
  assert !string.contains(board_json(handle), "the session was stopped")
}

pub fn a_session_the_host_stopped_or_a_worker_at_rest_is_not_read_as_failed_test() {
  let rig = rig("not-lost")
  let readings = process.new_subject()
  let stopped = process.new_subject()
  let ports =
    project_host.Ports(
      ..reading_ports(rig, readings),
      stop_session: fn(session) {
        process.send(stopped, session)
        Ok(Nil)
      },
    )
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("b")])
  let rested = "session-" <> first_key("t-a")
  let running = "session-" <> first_key("t-b")

  // Ticket a goes idle on work that waits for a person, so its assignment
  // ends as rested while its session stays.
  let assert Ok(Nil) =
    project_host.report(handle, rested, tools.WorkerReport(tools.Waiting, None))
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(ticket_text(handle), "done/rested") })

  // The registry rings for the rested session when it is later closed, and the
  // board is as it was.
  let before = board_json(handle)
  project_host.session_gone(handle, rested, "the session was stopped")
  assert board_json(handle) == before

  // Ticket b is stopped by a person. The host stops its session itself, and
  // the registry rings for that stop as it does for any other.
  let assert Ok(Nil) = project_host.stop_ticket(handle, "t-b", "owner")
  let assert Ok(session) = process.receive(stopped, 2000)
    as "the host stopped the session"
  assert session == running
  project_host.session_gone(handle, session, "the session was stopped")
  let after = board_json(handle)
  assert !string.contains(after, lost_prefix)
  assert !string.contains(after, failed_stage)
}

pub fn a_loss_reported_after_a_restart_still_fails_the_ticket_test() {
  let rig = rig("lost-after-restart")
  let assert Ok(handle) = project_host.start(rig.config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")

  // The daemon stops and starts again. The ledger says the assignment is
  // running, which is all the new actor knows, and the boot step finds that
  // its session was deleted while the daemon was down.
  stop(handle)
  let assert Ok(again) = project_host.start(rig.config) as "the actor restarts"
  assert !string.contains(board_json(again), failed_stage)
  project_host.session_gone(again, worker, "the session no longer exists")
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(board_json(again), failed_stage) })
  assert string.contains(board_json(again), "the session no longer exists")

  // The failure is in the ledger, so another restart shows the same board.
  let board = board_json(again)
  stop(again)
  let assert Ok(third) = project_host.start(rig.config) as "the actor restarts"
  assert board_json(third) == board
}

// --- a session that will not open ------------------------------------------------------

// What a killed daemon's lease looks like to the actor: opens are refused for a
// while with the registry's own words, then they succeed. The world is a process
// that holds the clock the actor reads and counts the opens it was asked for, so
// the test moves time by hand and says exactly which attempt is which.
type World {
  SetNow(Int)
  GetNow(Subject(Int))
  Attempt(String, Subject(Int))
  Attempts(String, Subject(Int))
  Crash
  Alive(Subject(Bool))
}

// What the world keeps: the time, the opens asked of each session, and whether
// the daemon whose sessions these are is still running.
type Standing {
  Standing(now: Int, counts: dict.Dict(String, Int), alive: Bool)
}

const lease_words = "another writer holds this session's lease until epoch ms 42"

fn spawn_world() -> Subject(World) {
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      keep_world(inbox, Standing(1_793_613_000_000, dict.new(), True))
    })
  let assert Ok(inbox) = process.receive(ready, 1000) as "the world starts"
  inbox
}

fn keep_world(inbox: Subject(World), standing: Standing) -> Nil {
  let count = fn(session) {
    result.unwrap(dict.get(standing.counts, session), 0)
  }
  case process.receive_forever(inbox) {
    SetNow(next) -> keep_world(inbox, Standing(..standing, now: next))
    GetNow(reply) -> {
      process.send(reply, standing.now)
      keep_world(inbox, standing)
    }
    Attempt(session, reply) -> {
      let total = count(session) + 1
      process.send(reply, total)
      keep_world(
        inbox,
        Standing(
          ..standing,
          counts: dict.insert(standing.counts, session, total),
        ),
      )
    }
    Attempts(session, reply) -> {
      process.send(reply, count(session))
      keep_world(inbox, standing)
    }
    Crash -> keep_world(inbox, Standing(..standing, alive: False))
    Alive(reply) -> {
      process.send(reply, standing.alive)
      keep_world(inbox, standing)
    }
  }
}

fn attempts(world: Subject(World), session: String) -> Int {
  process.call(world, 1000, Attempts(session, _))
}

// A rig whose sessions refuse the first `refusals` opens of each and whose
// clock only moves when the test moves it. The actor ticks quickly, and a row
// that was deferred is due again only after the test advances the clock.
fn leased(name: String, refusals: Int) -> #(Rig, Subject(World)) {
  let base = rig(name)
  let world = spawn_world()
  let ports =
    project_host.Ports(
      ..project_ports.inert(),
      now_ms: fn() { process.call(world, 1000, GetNow) },
      start_session: fn(request: project_host.StartRequest) {
        process.send(base.seen, Started(request.key))
        Ok("session-" <> request.key)
      },
      open_session: fn(session) {
        case process.call(world, 1000, Attempt(session, _)) > refusals {
          True -> Ok(Nil)
          False -> Error(lease_words)
        }
      },
      // Every session is open while the first daemon runs. After it is killed
      // a session is open once an open of it has been accepted.
      endpoint_of: fn(session) {
        let open =
          process.call(world, 1000, Alive)
          || attempts(world, session) > refusals
        case open {
          True ->
            Ok(
              peer_mail.Endpoint(session, fn(command) {
                process.send(base.seen, Sent(session, command))
                Ok(json.Null)
              }),
            )
          False -> Error(peer_mail.NotOpen)
        }
      },
    )
  let config =
    project_host.Config(..base.config, tick_ms: 50, ports: fn() { ports })
  #(Rig(..base, config:), world)
}

// Moves the clock past the longest back-off, so every deferred row is due, and
// gives the actor's ticks time to perform them.
fn advance(world: Subject(World)) -> Nil {
  process.send(world, SetNow(process.call(world, 1000, GetNow) + 70_000))
  process.sleep(250)
}

// Advances the clock and waits until `session` was asked to open again.
fn pass_time(world: Subject(World), session: String) -> Nil {
  let before = attempts(world, session)
  advance(world)
  let assert Ok(Nil) = poll_until(fn() { attempts(world, session) > before })
    as "an open was attempted"
  Nil
}

// A restarted actor with a running worker, and the worker's session. The
// daemon dies with the first actor, and its sessions with it.
fn restarted_with_a_worker(
  rig: Rig,
  world: Subject(World),
) -> #(project_host.Handle, String) {
  let assert Ok(handle) = project_host.start(rig.config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  // The worker is running before the kill, and has been given its trigger.
  let assert Ok(Nil) =
    poll_until(fn() {
      string.contains(ticket_text(handle), "\"status\":\"running\"")
    })
  process.sleep(200)
  stop(handle)
  process.send(world, Crash)
  let assert Ok(again) = project_host.start(rig.config) as "the actor restarts"
  #(again, "session-" <> first_key("t-a"))
}

// The worker's session cannot be opened for as long as a dead daemon's lease
// lasts. That is a wait and not a death: the ticket is not failed, however many
// opens are refused, until the reopen has spent its nine attempts. Then it is
// failed with the registry's words, so a person sees the real reason.
pub fn a_worker_whose_session_will_not_open_fails_when_the_reopen_is_spent_test() {
  let #(rig, world) = leased("lease-spent", 1000)
  let #(handle, worker) = restarted_with_a_worker(rig, world)
  assert !string.contains(board_json(handle), failed_stage)

  list.each(list.repeat(Nil, 8), fn(_) {
    pass_time(world, worker)
    assert !string.contains(board_json(handle), failed_stage)
  })

  pass_time(world, worker)
  let assert Ok(Nil) =
    poll_until(fn() { string.contains(board_json(handle), failed_stage) })
  let board = board_json(handle)
  assert string.contains(board, "did not reopen after 9 attempts")
  assert string.contains(board, lease_words)
  assert !string.contains(board, "the session was stopped")
}

// Once the lease has run out the worker is opened by the rows the actor queued
// itself, with nobody to ask: it is told of the restart once, no session or
// ticket is made twice, the router is opened too, and the ticket is never
// failed on the way.
pub fn a_worker_and_the_router_come_back_once_the_lease_runs_out_test() {
  let #(rig, world) = leased("lease-expires", 3)
  let #(handle, _worker) = restarted_with_a_worker(rig, world)
  let router = "router-1"

  // Time passes a lease's worth. The router is refused three times and then
  // opens, and the ticket never reads failed while it is.
  let assert Ok(Nil) =
    poll_until(fn() {
      advance(world)
      assert !string.contains(board_json(handle), failed_stage)
      attempts(world, router) > 3
    })

  // The router's row stopped when the open succeeded, and a later pass asks
  // nothing more of it.
  let settled = attempts(world, router)
  advance(world)
  advance(world)
  assert attempts(world, router) == settled

  // The worker was told of the restart once, its session was made once, and
  // there is one ticket, which survives another restart.
  let seen = drain(rig.seen)
  assert list.length(recovery_notes(seen)) == 1
  assert list.count(seen, fn(each) { each == Started(first_key("t-a")) }) == 1
  let board = board_json(handle)
  assert !string.contains(board, failed_stage)
  assert list.length(string.split(board, "\"id\":\"t-")) == 2
  stop(handle)
  let assert Ok(third) = project_host.start(rig.config) as "the actor restarts"
  assert !string.contains(board_json(third), failed_stage)
}

// --- a crashed actor -------------------------------------------------------------------

// Kills the actor's process the way a fault in it would, without a normal exit.
fn crash(handle: project_host.Handle) -> Nil {
  let assert Ok(pid) = process.subject_owner(handle.commands)
    as "the actor has an owner"
  process.kill(pid)
}

// Waits until the table holds a handle other than `old` for the project.
fn replaced(
  book: project_book.Book,
  old: project_host.Handle,
) -> Result(project_host.Handle, Nil) {
  case
    poll.until(within: 10_000, every: 25, attempt: fn() {
      case project_book.get(book, "p1") {
        Ok(found) ->
          case found == old {
            True -> poll.Retry
            False -> poll.Done(found)
          }
        Error(Nil) -> poll.Retry
      }
    })
  {
    poll.Answered(found) -> Ok(found)
    poll.Expired | poll.Failed(_) -> Error(Nil)
  }
}

// A crashed actor is rebuilt from its ledger under the same project name. The
// board is the one it replayed, no worker is started a second time, the dead
// handle answers at once instead of after the ask's ten seconds, and a ticket
// that was still queued starts when a slot frees.
pub fn a_crashed_actor_is_rebuilt_from_its_ledger_under_a_fresh_handle_test() {
  let rig = rig("crash-rebuild")
  let config = project_host.Config(..rig.config, max_workers: 1, tick_ms: 100)
  let assert Ok(book) = project_book.start() as "the book starts"
  let assert Ok(old) = project_book.launch(book, config) as "the actor starts"
  let assert Ok(_) = project_host.post(old, "a", "fix a")
  let assert Ok(_) = project_host.post(old, "b", "fix b")
  let assert Ok(_) = project_host.post(old, "c", "fix c")
  let assert Ok([tools.Applied]) = project_host.route(old, [accept("a")])
  let assert Ok([tools.Applied]) = project_host.route(old, [accept("b")])
  let assert Ok([tools.Applied]) = project_host.route(old, [accept("c")])
  let before = board_json(old)
  assert !list.contains(drain(rig.seen), Started(first_key("t-c")))

  // The dead handle fails fast, well inside the ask's ten seconds.
  let began = ffi_os.system_time_ms()
  crash(old)
  let assert Ok(Nil) =
    poll_until(fn() { result.is_error(project_host.board(old, 0)) })
  assert ffi_os.system_time_ms() - began < 5000

  // The table hands out a new handle whose board is the replayed one.
  let assert Ok(fresh) = replaced(book, old) as "the actor was started again"
  assert board_json(fresh) == before
  assert !list.contains(drain(rig.seen), Started(first_key("t-a")))

  // The queued ticket still progresses once the restarted actor hears that a
  // worker's session is gone.
  project_host.session_gone(fresh, "session-" <> first_key("t-a"), "it died")
  let assert Ok(Nil) =
    poll_until(fn() {
      list.contains(drain(rig.seen), Started(first_key("t-c")))
    })
}

// A session built before the crash keeps its seat, and the seat reaches the
// restarted actor: the feed looks the handle up on every call, so a resident
// worker's scanner does not talk to the dead one.
pub fn a_seat_built_before_a_crash_reaches_the_restarted_actor_test() {
  let rig = rig("crash-seat")
  let assert Ok(book) = project_book.start() as "the book starts"
  let assert Ok(old) = project_book.launch(book, rig.config)
    as "the actor starts"
  let feed = projectseam.feed(fn() { project_book.get(book, "p1") }, "w-1")
  assert result.is_ok(feed.cursor())

  crash(old)
  let assert Ok(fresh) = replaced(book, old) as "the actor was started again"
  assert fresh != old
  let assert Ok(Nil) = poll_until(fn() { result.is_ok(feed.cursor()) })
}

// The router's pin is applied by boot, so an actor the table starts again is
// pinned as the first one was, and nothing is sent after the launch.
pub fn a_restarted_actor_asks_for_the_router_pin_at_boot_test() {
  let rig = rig("crash-pin")
  let asked = process.new_subject()
  let ports =
    project_host.Ports(..rig.config.ports(), router_pin: fn() {
      process.send(asked, Nil)
      Some(#("sha256:one", "profile:default model:a"))
    })
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(book) = project_book.start() as "the book starts"
  let assert Ok(old) = project_book.launch(book, config) as "the actor starts"
  let assert Ok(Nil) = process.receive(asked, 2000) as "the first boot asks"

  crash(old)
  let assert Ok(_) = replaced(book, old) as "the actor was started again"
  let assert Ok(Nil) = process.receive(asked, 2000) as "the restart asks"
}

// A project whose actor keeps crashing is restarted up to its budget and then
// left stopped: its handle leaves the table, so callers are told at once, and
// the next launch starts it afresh.
pub fn a_project_that_keeps_crashing_is_given_up_and_can_be_launched_again_test() {
  let rig = rig("crash-loop")
  let assert Ok(book) =
    project_book.start_with(
      log.discard(),
      project_book.Restarts(budget: 1, window_ms: 600_000),
    )
    as "the book starts"
  let assert Ok(first) = project_book.launch(book, rig.config)
    as "the actor starts"
  crash(first)
  let assert Ok(second) = replaced(book, first)
    as "the first crash is restarted"

  // The second crash in the window spends the budget.
  crash(second)
  let assert Ok(Nil) =
    poll_until(fn() { project_book.get(book, "p1") == Error(Nil) })
  assert result.is_error(project_host.board(second, 0))
  assert project_book.all(book) == []

  // A person's next request starts it again, with an empty history.
  let assert Ok(third) = project_book.launch(book, rig.config)
    as "the actor launches again"
  assert result.is_ok(project_host.board(third, 0))
  assert project_book.get(book, "p1") == Ok(third)
}

// A worker session that ends while the actor is still starting it, before its
// binding is recorded, is not lost: the end bell reaches the actor as a message
// that waits behind the turn that binds, so the assignment fails with the
// bell's reason and frees its slot.
pub fn a_session_that_dies_before_it_is_bound_fails_its_assignment_test() {
  let rig = rig("dies-unbound")
  let assert Ok(book) = project_book.start() as "the book starts"
  let ports =
    project_host.Ports(
      ..rig.config.ports(),
      start_session: fn(request: project_host.StartRequest) {
        let session = "session-" <> request.key
        project_book.session_ended(book, session, "the session died on start")
        Ok(session)
      },
    )
  let config = project_host.Config(..rig.config, ports: fn() { ports })
  let assert Ok(handle) = project_book.launch(book, config)
    as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])

  let assert Ok(Nil) =
    poll_until(fn() { string.contains(board_json(handle), failed_stage) })
  assert string.contains(board_json(handle), "the session died on start")
}

// A post of the owner's or of a listed person, as a ledger line.
fn arrived(id: String, sender: model.Sender) -> event.Event {
  event.TriggerArrived(
    model.Trigger(
      id: model.TriggerId(id),
      source: model.SourceId("composer"),
      thread: model.ThreadId(id),
      actor: model.ActorId(id),
      inputs: model.Inputs(sender, model.Addressed, None, model.AnswersWithheld),
      generation: 0,
      at_ms: 1,
    ),
    model.ActorId("loom"),
  )
}

fn ignored(id: String) -> event.Event {
  event.RoutedIgnore(model.TriggerId(id), None)
}

// How often the rule that sets the owner's posts apart is in the ledger.
fn rules_recorded(path: String) -> Int {
  let assert Ok(ledger) = project_ledger.open(path) as "the ledger opens"
  let assert Ok(lines) =
    project_ledger.replay(ledger, 0, project_ledger.replay_page_limit)
    as "the lines read"
  let assert Ok(Nil) = project_ledger.close(ledger) as "the ledger closes"
  list.count(lines, fn(line) {
    line.event_json == project_records.encode_event(event.OwnerPostsApart)
  })
}

// A ledger from before the rule was written by a router that was offered a
// listed person's message and the owner's in one batch. The engine recomputes
// batches on replay, so it must still start, and it says once that the owner's
// posts are apart from here on.
pub fn a_ledger_with_mixed_batches_still_starts_and_records_the_rule_once_test() {
  let rig = rig("mixed-batches")
  let assert Ok(ledger) = project_ledger.open(rig.config.ledger_path)
    as "the ledger opens"
  list.each(
    [
      arrived("c0", model.Owner),
      arrived("p1", model.Person),
      arrived("c1", model.Owner),
      ignored("c0"),
      event.RouterTurnEnded,
      ignored("p1"),
      ignored("c1"),
      event.RouterTurnEnded,
    ],
    fn(line) {
      let assert Ok(_) =
        project_ledger.append_with_effects(
          ledger,
          project_records.encode_event(line),
          1,
          [],
        )
        as "the line is written"
    },
  )
  let assert Ok(Nil) = project_ledger.close(ledger) as "the ledger closes"

  let handle = start(rig)
  stop(handle)
  assert rules_recorded(rig.config.ledger_path) == 1
  let again = start(rig)
  stop(again)
  assert rules_recorded(rig.config.ledger_path) == 1
}

fn answer(trigger: String, text: String) -> tools.Reply {
  tools.Reply(model.TriggerId(trigger), tools.Answer, text)
}

// Waits until the actor has asked for this many sessions more.
fn await_started(rig: Rig, count: Int) -> Nil {
  use <- bool.guard(count == 0, Nil)
  case process.receive(rig.seen, 5000) {
    Ok(Started(_)) -> await_started(rig, count - 1)
    Ok(Sent(..)) -> await_started(rig, count)
    Error(Nil) -> panic as "a session is asked for"
  }
}

// The sessions the host started, by key.
fn started(rig: Rig) -> List(String) {
  list.filter_map(drain(rig.seen), fn(each) {
    case each {
      Started(key) -> Ok(key)
      Sent(..) -> Error(Nil)
    }
  })
}

// An answer settles its post: no worker starts, the next post is offered at
// once, the board lists the decision and shows no draft, and a restart holds the
// same history without offering the post again.
pub fn an_answer_settles_the_post_and_starts_no_worker_test() {
  let rig = rig("answer")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "q", "what is left?")
  let assert Ok(_) = project_host.post(handle, "w", "fix it")
  assert project_host.queue_reply(handle, answer("q", "Nothing is left."))
    == Ok(Nil)
  assert started(rig) == []

  let assert Ok(shown) = project_host.board(handle, 0) as "the board reads"
  assert shown.replies == []
  assert shown.tickets == []
  assert string.contains(
    json.to_string(json.Array(shown.decisions)),
    "\"decision\":\"answered\"",
  )

  // The router's turn ended with the answer, so the next post is out already.
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("w")])
  assert started(rig) == [first_key("t-w")]

  // An answer that is given twice, or for a post that was routed, is refused.
  let assert Error(tools.NotPermitted(_)) =
    project_host.queue_reply(handle, answer("q", "Again."))
  let assert Error(tools.NotPermitted(_)) =
    project_host.queue_reply(handle, answer("w", "Again."))

  stop(handle)
  let again = start(rig)
  let assert Error(tools.NotPermitted(_)) =
    project_host.queue_reply(again, answer("q", "Again."))
  assert started(rig) == []
}

fn accept_with(trigger: String, agent: String) -> tools.Item {
  tools.Item(
    ..accept(trigger),
    action: tools.Accept(model.title("work on " <> trigger), Some(agent)),
  )
}

// The model router picks a worker's agent from the catalogue, as Jev does. A
// name the catalogue does not hold refuses that item and leaves no agent behind
// for a later accept to start with.
pub fn the_router_may_name_an_agent_of_the_catalogue_test() {
  let rig = rig("agent")
  let asked: Subject(#(String, option.Option(String))) = process.new_subject()
  let ports =
    project_host.Ports(
      ..rig.config.ports(),
      start_session: fn(request: project_host.StartRequest) {
        process.send(asked, #(
          request.key,
          option.map(request.agent, fn(agent) { agent.name }),
        ))
        Ok("session-" <> request.key)
      },
    )
  let agent =
    project_settings.Agent(
      name: "small",
      use_for: "small fixes",
      profile: Some("quick"),
      model: None,
    )
  let config =
    project_host.Config(
      ..rig.config,
      policy: project_host.Policy(..rig.config.policy, agents: [agent]),
      ports: fn() { ports },
    )
  let assert Ok(handle) = project_host.start(config) as "the actor starts"
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Declined(reason)]) =
    project_host.route(handle, [accept_with("a", "large")])
  assert string.contains(reason, "no agent of that name")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  assert process.receive(asked, 1000) == Ok(#(first_key("t-a"), None))

  let assert Ok(_) = project_host.post(handle, "b", "fix b")
  let assert Ok([tools.Applied]) =
    project_host.route(handle, [accept_with("b", "small")])
  assert process.receive(asked, 1000) == Ok(#(first_key("t-b"), Some("small")))

  // The router reads the names it may give with what the project is, and the
  // settings it may propose a value for.
  let assert Ok(about) = project_host.read(handle, tools.About)
  assert json.to_string(about)
    == "{\"name\":\"repo\",\"description\":\"\",\"routing_note\":\"\",\"agents\":[{\"name\":\"small\",\"use_for\":\"small fixes\"}],\"sharing\":[],\"started\":[],\"notes\":[],\"reminders\":[],\"routines\":[],\"settings\":{\"check\":\"\",\"setup\":\"\",\"max_workers\":\"2\",\"instructions\":\"\"}}"
}

fn conversation_json(handle: project_host.Handle) -> String {
  let assert Ok(shown) = project_host.conversation(handle, None)
    as "the conversation reads"
  json.to_string(json.Array(shown.page.entries))
}

// The conversation is the owner's posts, what the router replied and what became
// of the tickets, each at its ledger line. It reads the same after a restart,
// after the ledger is compacted, and after a restart from the snapshot.
pub fn a_conversation_survives_a_restart_and_a_compaction_test() {
  let rig = rig("conversation")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "q", "what is left?")
  let assert Ok(Nil) =
    project_host.queue_reply(handle, answer("q", "Nothing is left."))
  let assert Ok(_) = project_host.post(handle, "w", "fix it")
  let assert Ok(Nil) =
    project_host.queue_reply(
      handle,
      tools.Reply(model.TriggerId("w"), tools.Acknowledge, "On it."),
    )
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("w")])
  let assert Ok(Nil) =
    project_host.report(
      handle,
      "session-" <> first_key("t-w"),
      tools.WorkerReport(tools.Waiting, Some("which one?")),
    )

  let assert Ok(shown) = project_host.conversation(handle, None)
    as "the conversation reads"
  assert shown.page.next == None
  let said =
    list.map(shown.page.entries, fn(entry) {
      let assert json.Object(fields) = entry as "an entry is an object"
      list.filter(fields, fn(each) { each.0 != "seq" && each.0 != "at_ms" })
      |> json.Object
      |> json.to_string
    })
  assert said
    == [
      "{\"kind\":\"post\",\"trigger\":\"q\",\"outcome\":\"answered\",\"ticket\":null,\"text\":\"what is left?\",\"truncated\":false}",
      "{\"kind\":\"answer\",\"trigger\":\"q\",\"text\":\"Nothing is left.\",\"truncated\":false}",
      "{\"kind\":\"post\",\"trigger\":\"w\",\"outcome\":\"ticket\",\"ticket\":\"t-w\",\"text\":\"fix it\",\"truncated\":false}",
      "{\"kind\":\"answer\",\"trigger\":\"w\",\"text\":\"On it.\",\"truncated\":false}",
      "{\"kind\":\"ticket\",\"ticket\":\"t-w\",\"title\":\"work on w\",\"change\":\"needs_person\",\"stage\":\"person/answer\"}",
    ]
  let before = conversation_json(handle)

  stop(handle)
  let again = start(rig)
  assert conversation_json(again) == before
  let assert Ok(_) = project_host.compact(again) as "the ledger compacts"
  assert conversation_json(again) == before
  stop(again)
  assert conversation_json(start(rig)) == before
}

// --- reactions ----------------------------------------------------------------

/// The conversation as text, which is what a client reads.
fn talk_text(handle: project_host.Handle) -> String {
  let assert Ok(shown) = project_host.conversation(handle, None)
    as "the conversation reads"
  json.to_string(json.Array(shown.page.entries))
}

/// The line of the first entry, which is the first post.
fn first_line(handle: project_host.Handle) -> Int {
  let assert Ok(shown) = project_host.conversation(handle, None)
    as "the conversation reads"
  let assert [json.Object(fields), ..] = shown.page.entries
    as "the conversation holds the post"
  let assert Ok(json.Int(seq)) = list.key_find(fields, "seq")
    as "an entry carries its line"
  seq
}

pub fn the_owner_and_the_router_react_and_a_restart_keeps_both_test() {
  let rig = rig("react")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let line = "line:" <> int.to_string(first_line(handle))
  assert !string.contains(talk_text(handle), "reactions")

  let assert Ok(Nil) =
    project_host.agent_react(
      handle,
      project_host.TheRouter,
      tools.Reaction(Some(model.TriggerId("a")), "👀", tools.Leave),
    )
  let assert Ok(Nil) =
    project_host.react(handle, line, "👍", project_reactions.Add)
  let before = talk_text(handle)
  assert string.contains(before, "\"by\":[\"router\"]")
  assert string.contains(before, "\"by\":[\"owner\"]")

  // A repeat writes no line, so the revision stays.
  let assert Ok(shown) = project_host.conversation(handle, None) as "reads"
  let assert Ok(Nil) =
    project_host.react(handle, line, "👍", project_reactions.Add)
  let assert Ok(again_shown) = project_host.conversation(handle, None)
    as "reads"
  assert again_shown.revision == shown.revision

  stop(handle)
  let again = start(rig)
  assert talk_text(again) == before

  // Compaction deletes the lines and keeps the marks.
  let assert Ok(_) = project_host.compact(again)
  assert talk_text(again) == before
  let assert Ok(Nil) =
    project_host.react(again, line, "👍", project_reactions.Remove)
  assert !string.contains(talk_text(again), "\"owner\"")

  // A mark taken back stays taken back after a restart.
  stop(again)
  let third = start(rig)
  assert !string.contains(talk_text(third), "\"owner\"")
  assert string.contains(talk_text(third), "\"by\":[\"router\"]")
}

pub fn a_reaction_to_nothing_or_of_no_emoji_is_refused_test() {
  let rig = rig("react-refused")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let line = "line:" <> int.to_string(first_line(handle))

  let assert Error(_) =
    project_host.react(handle, "line:999999", "👍", project_reactions.Add)
  let assert Error(_) =
    project_host.react(handle, "thread:t-none:1", "👍", project_reactions.Add)
  let assert Error(_) =
    project_host.react(handle, line, "thumbs up", project_reactions.Add)
  let assert Error(tools.NotPermitted(_)) =
    project_host.agent_react(
      handle,
      project_host.TheRouter,
      tools.Reaction(None, "👀", tools.Leave),
    )
  let assert Error(tools.NotFound(_)) =
    project_host.agent_react(
      handle,
      project_host.TheRouter,
      tools.Reaction(Some(model.TriggerId("nope")), "👀", tools.Leave),
    )
  let assert Error(tools.NotPermitted(_)) =
    project_host.agent_react(
      handle,
      project_host.TheWorker("stranger"),
      tools.Reaction(None, "👀", tools.Leave),
    )
}

pub fn a_worker_reacts_to_the_owners_newest_message_on_its_ticket_test() {
  let rig = rig("react-worker")
  let handle = start(rig)
  let assert Ok(_) = project_host.post(handle, "a", "fix a")
  let assert Ok([tools.Applied]) = project_host.route(handle, [accept("a")])
  let worker = "session-" <> first_key("t-a")

  let assert Ok(Nil) =
    project_host.agent_react(
      handle,
      project_host.TheWorker(worker),
      tools.Reaction(None, "👍", tools.Leave),
    )
  assert string.contains(talk_text(handle), "\"by\":[\"t-a\"]")

  // The thread's detail carries the same mark on the input, and the owner's
  // mark on what the worker said is read back by its session record.
  let assert Ok(Nil) =
    project_host.react(handle, "thread:t-a:5", "🎉", project_reactions.Add)
  let assert Ok(detail) = project_host.ticket(handle, "t-a") as "the ticket"
  let text = json.to_string(detail)
  assert string.contains(text, "\"by\":[\"t-a\"]")
  assert string.contains(text, "\"seq\":5")
}
