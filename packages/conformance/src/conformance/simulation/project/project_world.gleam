//// The world around the simulated project actor: the clock, the owner's note,
//// GitHub, the sessions and the service.
////
//// Everything the actor reads or calls is a closure over one process that holds
//// this state, so a run decides each of them and nothing depends on real time.
//// A fetch is held: it tells the runner that a request waits and blocks until
//// the runner answers it, so the order of answers is the schedule's and no
//// sleep decides anything.
////
//// The actor reads its clock before every write to its ledger. A death that is
//// armed counts those reads and kills the actor in the middle of one, which
//// reaches the gap between any two commits without a hook in the actor.

import client/codex/network
import client/daemon/project_host
import client/goalstate
import client/jev as transport
import client/peer_mail
import client/project_handover
import client/project_place
import client/project_settings.{type Agent, Agent, JevRouter}
import client/project_sources
import client/project_template
import conformance/simulation/project/project_script.{
  type Service, Hosted, Keyless, Local,
}
import core/json
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import project/model
import provider/http
import telemetry/log

/// The key of the hosted service. It must appear in no request of a local run.
pub const key = "simulated-key"

/// The port of the service on this machine.
pub const port = 8009

/// The rule that matches every simulated comment.
pub const rule = "notes"

/// The relay of the simulated room, the one member that delivers for it, and the
/// rule that matches everything said there.
pub const relay = "room"

pub const relay_member = "room-bridge"

pub const relay_rule = "said"

/// The router's prompt revision and model, as the daemon computes them.
pub const router_pin = #("sha256:router", "profile:default model:m")

/// The router's session.
pub const router_session = "router-1"

/// The project's id and workspace.
pub const project = "p1"

pub const workspace = "/work/repo"

/// General worker slots.
pub const max_workers = 3

/// How many tickets may need a person before inferred work is held back. It is
/// out of reach, so that no run stops at it.
pub const attention_limit = 500

/// How long a batch may stay with the router, as the daemon has it.
pub const router_turn_ms = 120_000

/// A request that waits for the runner's answer.
pub type Fetching {
  Fetching(
    /// Which start of the actor sent it. One from an actor that has died is
    /// answered by nobody.
    life: Int,
    /// The process of the pass, which ends when the pass does.
    pass: Pid,
    /// What would have gone over the network.
    request: http.HttpRequest,
    /// Where the answer goes.
    answer: Subject(Result(network.Response, String)),
  )
}

/// A message a session was sent.
pub type Delivery {
  Delivery(session: String, trigger: String, receipt: String)
}

/// What the closures share.
type State {
  State(
    now: Int,
    reads_left: Option(Int),
    note: Result(String, String),
    comments: Option(String),
    delivered: List(Delivery),
  )
}

pub opaque type Request {
  ReadClock(reply: Subject(Reading))
  Peek(reply: Subject(Int))
  Move(ms: Int, reply: Subject(Nil))
  Arm(reads: Option(Int), reply: Subject(Nil))
  SetNote(note: Result(String, String), reply: Subject(Nil))
  ReadNote(reply: Subject(Result(String, String)))
  Serve(comments: Option(String), reply: Subject(Nil))
  ReadComments(reply: Subject(Option(String)))
  Deliver(delivery: Delivery, reply: Subject(Nil))
  ReadDelivered(reply: Subject(List(Delivery)))
  Stop
}

/// What a read of the clock finds.
type Reading {
  Now(ms: Int)

  /// The armed death has come.
  Fatal
}

/// The world of one run.
pub type World =
  Subject(Request)

/// Starts a world whose clock is at `now` and whose note is `note`.
pub fn start(now: Int, note: String) -> World {
  let ready = process.new_subject()
  let _pid =
    process.spawn(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      serve(
        inbox,
        State(
          now:,
          reads_left: None,
          note: Ok(note),
          comments: None,
          delivered: [],
        ),
      )
    })
  process.receive_forever(ready)
}

/// Serves the closures until the run ends.
fn serve(inbox: World, state: State) -> Nil {
  // Every request is answered from memory and in order.
  case process.receive_forever(inbox) {
    ReadClock(reply) -> {
      // The armed count is spent by the actor's reads alone.
      let #(reading, reads_left) = case state.reads_left {
        None -> #(Now(state.now), None)
        Some(left) if left <= 1 -> #(Fatal, None)
        Some(left) -> #(Now(state.now), Some(left - 1))
      }

      process.send(reply, reading)
      serve(inbox, State(..state, reads_left:))
    }
    Peek(reply) -> {
      process.send(reply, state.now)
      serve(inbox, state)
    }
    Move(ms, reply) -> done(inbox, State(..state, now: state.now + ms), reply)
    Arm(reads, reply) -> done(inbox, State(..state, reads_left: reads), reply)
    SetNote(note, reply) -> done(inbox, State(..state, note:), reply)
    ReadNote(reply) -> {
      process.send(reply, state.note)
      serve(inbox, state)
    }
    Serve(comments, reply) -> done(inbox, State(..state, comments:), reply)
    ReadComments(reply) -> {
      process.send(reply, state.comments)
      serve(inbox, state)
    }
    Deliver(delivery, reply) ->
      done(
        inbox,
        State(..state, delivered: admitted(state.delivered, delivery)),
        reply,
      )
    ReadDelivered(reply) -> {
      process.send(reply, state.delivered)
      serve(inbox, state)
    }
    Stop -> Nil
  }
}

/// The deliveries with one more. A session takes a message once for each
/// receipt, so a repeat reaches nobody.
fn admitted(so_far: List(Delivery), next: Delivery) -> List(Delivery) {
  case list.contains(so_far, next) {
    True -> so_far
    False -> [next, ..so_far]
  }
}

fn done(inbox: World, state: State, reply: Subject(Nil)) -> Nil {
  process.send(reply, Nil)
  serve(inbox, state)
}

/// The most a closure waits for this process, in milliseconds. It answers from
/// memory, so the bound only stops a broken run from hanging.
const answer_ms = 10_000

/// The time now. It does not count as a read of the actor's.
pub fn now(world: World) -> Int {
  process.call(world, answer_ms, Peek)
}

/// Moves the clock forward.
pub fn move(world: World, ms: Int) -> Nil {
  process.call(world, answer_ms, Move(ms, _))
}

/// Arms a death at a read of the clock, or disarms it.
pub fn arm(world: World, reads: Option(Int)) -> Nil {
  process.call(world, answer_ms, Arm(reads, _))
}

/// Sets what a read of the owner's note finds.
pub fn set_note(world: World, note: Result(String, String)) -> Nil {
  process.call(world, answer_ms, SetNote(note, _))
}

/// Lets the actor poll and find these comments, or keeps it from polling.
pub fn set_comments(world: World, comments: Option(String)) -> Nil {
  process.call(world, answer_ms, Serve(comments, _))
}

/// Notes a trigger the router read for itself, which nobody sent it.
pub fn read_by_router(world: World, trigger: String) -> Nil {
  let delivery =
    Delivery(session: router_session, trigger:, receipt: "read by the router")
  process.call(world, answer_ms, Deliver(delivery, _))
}

/// Everything sent to a session so far, newest first.
pub fn delivered(world: World) -> List(Delivery) {
  process.call(world, answer_ms, ReadDelivered)
}

/// Ends the world.
pub fn stop(world: World) -> Nil {
  process.send(world, Stop)
}

/// The catalogue the service chooses an agent from.
fn agents() -> List(Agent) {
  [
    Agent(name: "small", use_for: "small fixes", profile: None, model: None),
    Agent(name: "large", use_for: "large work", profile: None, model: None),
  ]
}

/// The settings of an actor's `life`th start over this world. Its own tick is an
/// hour away, so it ticks when the runner says and at no other time.
pub fn config(
  world: World,
  waiting: Subject(Fetching),
  ledger_path: String,
  service: Service,
  life: Int,
) -> project_host.Config {
  project_host.Config(
    unchecked: project_handover.HoldUnchecked,
    project:,
    workspace:,
    router_session:,
    ledger_path:,
    max_workers:,
    tick_ms: 3_600_000,
    router_turn_ms:,
    policy: project_host.Policy(
      ..project_host.idle_policy,
      router: JevRouter,
      agents: agents(),
      sources: project_sources.Sources(
        queue_limit: 100,
        attention_limit:,
        github: Some(project_sources.Github(
          allow: ["alice", "bob"],
          bots: ["dependabot[bot]"],
          account: Some("loom-bot"),
          interval_s: project_sources.min_interval_s,
        )),
        relays: [
          project_sources.Relay(
            name: relay,
            workspace:,
            principal: Some(relay_member),
            allow: ["alice", "bob"],
            bots: ["dependabot[bot]"],
            account: "loom-bot",
            // The owner's setting changes with every start, so what became of a
            // reply has to come from the ledger and not from the setting.
            replies: case life % 2 {
              1 -> project_sources.RepliesWait
              _ -> project_sources.RepliesGoToListed
            },
            // So does the leave to answer. A message that came in while there was
            // one may be decided when there is none.
            share: case shares(life) {
              True -> Some("What the board says of the tickets.")
              False -> None
            },
            // And the leave to start threads, in step with the replies.
            starts: starts(life),
            checker: None,
            // A team of two may be asked for wherever anything may.
            team_size: 2,
            overheard: project_sources.LeavesOverheard,
          ),
        ],
        rules: [matching_all(rule, "github"), matching_all(relay_rule, relay)],
      ),
    ),
    ports: fn() { ports(world, waiting, service, life) },
  )
}

/// What becomes of what the router starts in the actor's `life`th start.
pub fn starts(life: Int) -> project_sources.RelayStarts {
  case shares(life), life % 2 {
    False, _ -> project_sources.StartsNothing
    True, 1 -> project_sources.StartsWait
    True, _ -> project_sources.StartsGo
  }
}

/// Whether the actor's `life`th start may answer the room. Every third may not.
pub fn shares(life: Int) -> Bool {
  life % 3 != 0
}

/// A rule of a source that matches every simulated message.
fn matching_all(name: String, source: String) -> project_sources.Rule {
  project_sources.Rule(
    name:,
    source:,
    mode: model.Observe,
    matches: ["please"],
    approvals: model.ApprovalsNotGranted,
    senders: [],
    from: [],
  )
}

/// What the actor can reach. Nothing in it leaves this process.
fn ports(
  world: World,
  waiting: Subject(Fetching),
  service: Service,
  life: Int,
) -> project_host.Ports {
  project_host.Ports(
    now_ms: fn() { read_clock(world) },
    start_session: fn(request) { Ok("session-" <> request.key) },
    used_by: fn(_) { Ok(0) },
    open_session: fn(_) { Ok(Nil) },
    remember_mandate: fn(_, _) { Nil },
    remember_routine: fn(_, _) { Nil },
    remember_lookups: fn(_) { Nil },
    run_routine: fn(_) { Error("nothing here runs a routine") },
    rest_routine: fn(_) { Nil },
    stop_session: fn(_) { Ok(Nil) },
    release_worktree: fn(_) { Ok(project_host.Removed) },
    cut_checkout: fn(_) { Error("no simulated project makes a team") },
    endpoint_of: fn(session) {
      Ok(peer_mail.Endpoint(session, take_delivery(world, session, _)))
    },
    observe_head: fn(_) { Error("the simulation has no worktree") },
    compare_heads: fn(_) { Error("no simulated ticket has a commit") },
    run_check: fn(request) {
      goalstate.CheckResult(
        command: request.command,
        ending: goalstate.DidNotFinish(reason: "the simulation runs no check"),
        output: "",
        ran_at_ms: 0,
      )
    },
    build_template: fn(_) {
      project_template.Failed(project_template.Failure(
        project_template.Cutting,
        "the simulation builds nothing",
      ))
    },
    publish: fn(_) { project_host.Unavailable("the simulation has no remote") },
    land: fn(_, _) { Error("no simulated ticket has a commit") },
    conversation: fn(_, _) { Error("no simulated session has a file") },
    diff: fn(_, _) { Error("no simulated ticket has a commit") },
    names: fn(_) { Error("the simulation has no repository") },
    gh_runner: fn() {
      process.call(world, answer_ms, ReadComments)
      |> option.map(fn(comments) { fn(arguments) { gh(comments, arguments) } })
    },
    check_sender: fn(_, _) { Error("no simulated relay has a checker") },
    remote_url: fn() { Some("git@github.com:o/r.git") },
    jev: client_of(service, held_fetch(waiting, life)),
    router_pin: fn() { Some(router_pin) },
    about: fn() {
      case process.call(world, answer_ms, ReadNote) {
        Ok(note) -> Ok(project_host.About("repo", "", note, ""))
        Error(reason) -> Error(reason)
      }
    },
    set_instructions: fn(_) { Ok(Nil) },
    place_of: fn(_) { project_place.Here },
    logger: log.discard(),
  )
}

/// The actor's read of the clock, where an armed death strikes.
fn read_clock(world: World) -> Int {
  // An armed death ends the process that read the clock.
  case process.call(world, answer_ms, ReadClock) {
    Now(ms) -> ms
    Fatal -> {
      // Nothing of the actor's runs after this, as when its machine stops.
      process.kill(process.self())
      process.sleep_forever()
      0
    }
  }
}

/// Notes a trigger that a session was sent.
fn take_delivery(
  world: World,
  session: String,
  command: peer_mail.Command,
) -> Result(json.JsonValue, peer_mail.Failure) {
  // Only a trigger counts as told. The rest is the session's own business.
  case command {
    peer_mail.Trigger(from:, message_id:, ..) -> {
      let delivery =
        Delivery(session:, trigger: from.trigger, receipt: message_id)
      process.call(world, answer_ms, Deliver(delivery, _))
    }
    _ -> Nil
  }

  Ok(json.Null)
}

/// The client the daemon would build for this service.
fn client_of(service: Service, fetch: transport.Fetch) -> transport.Client {
  case service {
    Hosted -> transport.client_with(Some(key), 3000, fetch)
    Keyless -> transport.client_with(None, 3000, fetch)
    Local -> transport.local_with(port, 3000, fetch)
  }
}

/// A fetch that waits until the runner answers it.
fn held_fetch(waiting: Subject(Fetching), life: Int) -> transport.Fetch {
  fn(request, _limit, _timeout) {
    let answer = process.new_subject()
    process.send(
      waiting,
      Fetching(life:, pass: process.self(), request:, answer:),
    )
    process.receive_forever(answer)
  }
}

/// GitHub, as `gh api --include` prints it: the comments, and nothing else of
/// interest.
fn gh(
  comments: String,
  arguments: List(String),
) -> Result(#(Int, String), String) {
  let path =
    list.find(arguments, string.starts_with(_, "repos/"))
    |> option.from_result
    |> option.unwrap("")

  // Every path that is not named has nothing in it.
  let body = case path {
    "repos/o/r/issues/comments" -> comments
    "repos/o/r" -> "{\"default_branch\":\"main\"}"
    "repos/o/r/commits/main/check-runs" -> "{\"check_runs\":[]}"
    _ -> "[]"
  }

  Ok(#(0, "HTTP/2.0 200 OK\r\n\r\n" <> body))
}
