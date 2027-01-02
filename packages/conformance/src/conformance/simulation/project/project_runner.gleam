//// Runs one script against a real project actor and judges what it did.
////
//// The actor, its ledger file, the engine, the poller and the Jev client are the
//// production ones. What the actor reaches outside itself is
//// `project_world`'s, and the runner is the only thing that moves it: one step
//// at a time, each run to rest before the next begins. At rest means that the
//// actor has emptied its mailbox and that every pass it has started is waiting
//// at a held request. Rest is found by asking the actor and by reading the
//// ledger, never by waiting for a time.
////
//// ## Flow
////
//// `run` → `guarded` → `settle` → `heal` → `project_invariant.at_rest`
////
//// 1. `run` writes the rule's verdict into a fresh ledger, starts the actor and
////    walks the script.
//// 2. `guarded` performs one act or one piece of weather. A death that was armed
////    kills the actor inside the step, and the runner starts it again.
//// 3. `settle` brings the actor to rest and judges every ledger line written
////    since the last one.
//// 4. `heal` stops the faults, answers what waits and lets the router's turns run
////    out until nothing is left. A run that never gets there has lost a trigger.
////
//// ## What a seed controls
////
//// Every choice comes from the script, and the only processes that run beside
//// the actor are the task of a pass, which is held at each request, and the task
//// of a poll, which the runner waits for. So one seed gives one ledger, line for
//// line, and `twice` checks that it does. A real-time bound appears only as a
//// backstop that turns a stuck run into a named failure.

import client/codex/network
import client/daemon/project_host.{type Handle}
import client/project_poller
import client/project_records
import client/project_relay
import client/project_relay_outbox.{type Id, type Item}
import client/project_sources
import client/project_starts
import conformance/simulation/project/project_invariant.{
  type Asked, type Violation, Asked, Entry, Violation,
}
import conformance/simulation/project/project_script.{
  type Act, type Answer, type Message, type Restart, type Script, type Service,
  type Step, type Weather, Hosted, Keyless, Local,
}
import conformance/simulation/project/project_service
import conformance/simulation/project/project_world.{type Fetching, type World}
import core/json
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string
import project/engine
import project/event
import project/jev
import project/model
import project/state.{type State}
import simplifile
import storage/project_ledger.{type Ledger}
import tools/project as tools

/// 2026-11-02T09:50:00Z, when every run begins.
const begins_at = 1_793_613_000_000

/// The longest an ordinary row waits before it is tried again. The row of a
/// pass that is out is due later than that, which is how the runner knows it.
const longest_backoff_ms = 60_000

/// How long the runner waits for something that is already on its way, in real
/// milliseconds. Reaching it means the run is stuck, and is a violation.
const backstop_ms = 10_000

/// What a run came to.
pub type Outcome {
  Outcome(
    /// What broke, in the order it was seen.
    violations: List(Violation),
    /// The named paths the run went through.
    reached: Set(String),
    /// Every line of the ledger with its time, and every request, in order.
    trace: List(String),
  )
}

/// The actor of the present life.
type Life {
  Life(handle: Handle, pid: Pid)
}

type Run {
  Run(
    world: World,
    waiting: Subject(Fetching),
    path: String,
    reader: Ledger,
    life: Life,
    lives: Int,
    service: Service,
    /// The requests that wait, oldest first.
    held: List(Fetching),
    /// Every request sent, newest first.
    asked: List(Asked),
    /// The passes already met, by the row's key, attempt and life.
    met: Set(#(String, Int, Int)),
    /// The triggers a pass of the present life has answered about.
    answered: Set(String),
    /// The ledger line that offered each trigger last.
    offers: Dict(String, Int),
    /// What Jev settled or left to the router, as the trigger, its offer and the
    /// life it happened in.
    spoken: Set(#(String, Int, Int)),
    /// The pass that ended in this step, whose lines are being judged.
    ended: Option(Pid),
    engine: State,
    last_seq: Int,
    messages: Dict(String, Message),
    comments: List(String),
    /// What the relay has heard no answer about, oldest first. It is the relay's
    /// own memory, so it outlives the actor.
    unanswered: List(project_relay.Delivery),
    /// The newest delivery it heard was taken.
    last_taken: Option(project_relay.Delivery),
    /// The last item the relay stored, and every item it stored, newest first.
    /// They are the relay's own as well.
    cursor: Id,
    posted: List(Item),
    /// Every item the relay was ever shown, by its id's text, stored or not.
    shown: Dict(String, Item),
    /// The router's replies in the ledger, by the key each has as a draft.
    replies: Dict(String, project_invariant.Reply),
    /// The words of those that were let go, newest first.
    let_go: List(String),
    /// How many things the router tried to start, which makes each one's words its
    /// own.
    starts: Int,
    /// The words of each start in the ledger, by the key it waits under.
    started: Dict(String, String),
    /// The furthest report the ledger has of each start.
    stood: Dict(String, Int),
    /// The starts the ledger says have ended, and those it says the router was told
    /// of, newest first.
    ended_starts: List(String),
    told_starts: List(String),
    /// What the relay has reported without an answer, oldest first.
    unreported: List(project_relay.Report),
    notes: Int,
    armed: Option(#(Int, Restart)),
    reached: Set(String),
    violations: List(Violation),
    trace: List(String),
  )
}

/// Runs a script from a fresh ledger and answers what it came to.
///
/// ## Examples
///
/// ```gleam
/// // project_runner.run(project_script.generate(33), "seed-33").violations == []
/// ```
pub fn run(script: Script, name: String) -> Outcome {
  let directory = "build/simulation-project-" <> name
  let _removed = simplifile.delete(directory)
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the run's directory is made"

  // The runner reads the ledger through a connection of its own, and the rule's
  // verdict is there before the actor opens it.
  let path = directory <> "/ledger.db"
  let world = project_world.start(begins_at, note_text(0))
  let waiting = process.new_subject()
  let assert Ok(reader) = project_ledger.open(path) as "the ledger opens"
  measure(reader, script.service, begins_at)
  let started = {
    use life <- result.map(come_alive(world, waiting, path, script.service, 1))
    Run(
      world:,
      waiting:,
      path:,
      reader:,
      life:,
      lives: 1,
      service: script.service,
      held: [],
      asked: [],
      met: set.new(),
      answered: set.new(),
      offers: dict.new(),
      spoken: set.new(),
      ended: None,
      engine: fresh_engine(),
      last_seq: 0,
      messages: dict.new(),
      comments: [],
      unanswered: [],
      last_taken: None,
      cursor: project_relay_outbox.start,
      posted: [],
      shown: dict.new(),
      replies: dict.new(),
      let_go: [],
      starts: 0,
      started: dict.new(),
      stood: dict.new(),
      ended_starts: [],
      told_starts: [],
      unreported: [],
      notes: 0,
      armed: None,
      reached: set.new(),
      violations: [],
      trace: [],
    )
  }

  // An actor that does not start is a finding, and nothing else can be run.
  let outcome = case started {
    Error(reason) -> Outcome([Violation("run/starts", reason)], set.new(), [])
    Ok(run) -> {
      // The first poll only sets where the source is read from.
      let run = settle(poll(run))
      let run = list.fold(script.steps, run, guarded)
      let run = heal(guarded_reset(run), 80) |> read_to_the_end(100)
      let at_rest =
        project_invariant.at_rest(
          run.engine,
          project_world.delivered(run.world),
        )
        |> list.append(project_invariant.nothing_lost(run.engine, run.messages))
        |> list.append(project_invariant.room_told(
          run.engine,
          list.reverse(run.posted),
          list.reverse(run.let_go),
        ))
        |> list.append(project_invariant.endings_told(
          run.ended_starts,
          run.told_starts,
        ))
      kill(run.life.pid)
      Outcome(
        violations: list.append(list.reverse(run.violations), at_rest),
        reached: run.reached,
        trace: list.reverse(run.trace),
      )
    }
  }

  let _closed = project_ledger.close(reader)
  project_world.stop(world)
  let _removed = simplifile.delete(directory)
  outcome
}

/// Whether a script gives the same ledger and the same requests twice.
///
/// ## Examples
///
/// ```gleam
/// // project_runner.twice(script, "seed-1") == []
/// ```
pub fn twice(script: Script, name: String) -> List(Violation) {
  let first = run(script, name <> "-a")
  let second = run(script, name <> "-b")
  let differs =
    list.zip(first.trace, second.trace)
    |> list.find(fn(pair) { pair.0 != pair.1 })

  // The lines are compared first, because the first that differs says the most.
  case differs, list.length(first.trace) == list.length(second.trace) {
    Error(Nil), True -> first.violations
    Error(Nil), False -> [
      Violation(
        "run/same-seed-same-ledger",
        "one run wrote more than the other",
      ),
    ]
    Ok(#(left, right)), _ -> [
      Violation("run/same-seed-same-ledger", left <> "\n  and " <> right),
    ]
  }
}

/// The smallest script found that still breaks the same check, dropping steps
/// until no single one can go. A run is a function of its script, so one run of
/// a candidate decides it.
///
/// ## Examples
///
/// ```gleam
/// // project_runner.minimize(script, "seed-3", "inferred/saw-every-open-ticket", 200)
/// ```
pub fn minimize(
  script: Script,
  name: String,
  check: String,
  budget: Int,
) -> Script {
  let #(smaller, left) =
    first_failing(project_script.shrink(script), name, check, budget)

  // A smaller script that still fails is tried again until the budget is spent.
  case smaller {
    Some(found) if left > 0 -> minimize(found, name, check, left)
    Some(found) -> found
    None -> script
  }
}

/// The first candidate that breaks the same check, and what is left of the
/// budget.
fn first_failing(
  candidates: List(Script),
  name: String,
  check: String,
  budget: Int,
) -> #(Option(Script), Int) {
  // The search ends with the candidates or with the budget.
  case candidates, budget {
    [], _ | _, 0 -> #(None, budget)
    [first, ..rest], _ -> {
      let broke =
        list.any(run(first, name <> "-shrink").violations, fn(each) {
          each.check == check
        })

      // The same check must break, or the shrink would drift to another bug.
      case broke {
        True -> #(Some(first), budget - 1)
        False -> first_failing(rest, name, check, budget - 1)
      }
    }
  }
}

/// Runs a seed. A failure is the report to print: the check, the detail, the
/// seed, and the smallest script that still fails.
///
/// ## Examples
///
/// ```gleam
/// // project_runner.check_seed(33) == Ok(reached)
/// ```
pub fn check_seed(seed: Int) -> Result(Set(String), String) {
  let script = project_script.generate(seed)
  let name = "seed-" <> int.to_string(seed)
  let outcome = run(script, name)

  // A few seeds in each range also show that a seed decides its run.
  let violations = case outcome.violations, seed % 16 {
    [], 0 -> twice(script, name)
    found, _ -> found
  }

  // The first violation is reported. Later ones often follow from it.
  case violations {
    [] -> Ok(outcome.reached)
    [first, ..] -> Error(report(seed, script, name, first))
  }
}

/// The text of a failure, with the smallest script that still fails.
fn report(seed: Int, script: Script, name: String, broke: Violation) -> String {
  broke.check
  <> " — "
  <> broke.detail
  <> "\nseed "
  <> int.to_string(seed)
  <> "\n[shrunk] "
  <> project_script.describe(minimize(script, name, broke.check, 300))
}

// --- starting ----------------------------------------------------------------

/// The engine's state for a new ledger, under the settings the actor has.
fn fresh_engine() -> State {
  state.start(state.Config(
    project: model.ProjectId(project_world.project),
    workspace: project_world.workspace,
    max_workers: project_world.max_workers,
    queue_limit: 100,
    attention_limit: project_world.attention_limit,
    policy_version: "v1",
  ))
}

/// Writes what a passing verdict leaves: the pin it was measured under, the
/// verdict and the owner's `auto`. A real one needs thirty labelled messages,
/// which would hide a run's own inside them.
fn measure(ledger: Ledger, service: Service, now: Int) -> Nil {
  let #(prompt_revision, router_model) = project_world.router_pin
  let pin =
    jev.pin_of(
      "v1",
      project_service.model,
      prompt_revision,
      router_model,
      jev.default_bars(),
      case service {
        Local -> model.Local
        Hosted | Keyless -> model.Hosted
      },
    )
  let covers =
    model.Covers(
      lane: model.Live,
      triggers: 30,
      trials: 3,
      changed: 0,
      bound_points: 20,
    )
  let unlocked = fn(source: String, rule: String) {
    let source = model.SourceId(source)
    let rule = model.RuleId(rule)
    [
      event.VerdictRecorded(source, rule, pin, model.VerdictPassed, covers),
      event.ModeSet(source, rule, model.Auto),
    ]
  }

  // The pin comes first, because a verdict counts only under the pin in force.
  list.each(
    list.flatten([
      [event.RouterPinSet(pin.prompt_revision, pin.model)],
      unlocked("github", project_world.rule),
      unlocked(project_world.relay, project_world.relay_rule),
    ]),
    fn(each) {
      let assert Ok(_) =
        project_ledger.append(ledger, project_records.encode_event(each), now)
        as "the ledger takes the verdict"
    },
  )
}

/// Starts the actor over the run's ledger and unlinks it.
fn come_alive(
  world: World,
  waiting: Subject(Fetching),
  path: String,
  service: Service,
  life: Int,
) -> Result(Life, String) {
  let config = project_world.config(world, waiting, path, service, life)
  use handle <- result.try(project_host.start(config))
  use pid <- result.map(
    process.subject_owner(handle.commands)
    |> result.replace_error("the actor has no process"),
  )

  // The actor is linked to whoever starts it, and its death must not be ours.
  process.unlink(pid)
  Life(handle:, pid:)
}

/// Kills an actor and waits until it is gone, with everything linked to it.
fn kill(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(backstop_ms)
  Nil
}

// --- one step ----------------------------------------------------------------

/// Performs a step, with the death that was armed for it.
fn guarded(run: Run, step: Step) -> Run {
  case step, run.armed {
    // Weather that arms or is a death is not itself died within.
    project_script.Weather(project_script.DiesWithin(reads:, then:)), _ ->
      Run(..run, armed: Some(#(reads, then)))
    project_script.Weather(project_script.Dies(then:)), _ -> die(run, then)
    _, None -> settle(perform(run, step))
    _, Some(#(reads, then)) -> {
      project_world.arm(run.world, Some(reads))
      let after = settle(perform(run, step))
      project_world.arm(run.world, None)
      let after = Run(..after, armed: None)

      // The step may have ended before the count of reads did.
      case process.is_alive(after.life.pid) {
        True -> after
        False -> restart(killed(run, after), then)
      }
    }
  }
}

fn guarded_reset(run: Run) -> Run {
  Run(..run, armed: None)
}

/// Names where the armed death landed, from what the step had written by then.
fn killed(before: Run, after: Run) -> Run {
  let ended = after.ended != None
  let written = after.last_seq > before.last_seq
  let last = newest(after)

  // An agent as the last line means that the routing it is for was not written.
  let after = case last {
    Ok(project_records.Engine(event.AgentChosen(..))) ->
      reach(after, "killed/between-agent-and-routing")
    _ -> after
  }

  // A pass that ended with nothing written died before its first commit.
  case ended, written {
    True, True -> reach(after, "killed/between-commits-of-a-pass")
    True, False -> reach(after, "killed/before-a-pass-commits")
    False, _ -> reach(after, "killed/outside-a-pass")
  }
}

/// The last line of the ledger.
fn newest(run: Run) -> Result(project_records.Line, Nil) {
  project_ledger.replay(run.reader, run.last_seq - 1, 1)
  |> result.replace_error(Nil)
  |> result.try(list.first)
  |> result.try(fn(stored) {
    project_records.decode_line(stored.event_json) |> result.replace_error(Nil)
  })
}

/// Performs a step. What the step before it ended is forgotten.
fn perform(run: Run, step: Step) -> Run {
  let run = Run(..run, ended: None)

  // The two halves of a script are performed alike from here on.
  case step {
    project_script.Act(act) -> perform_act(run, act)
    project_script.Weather(weather) -> perform_weather(run, weather)
  }
}

/// Performs what a person, the router or a worker does.
fn perform_act(run: Run, act: Act) -> Run {
  let handle = run.life.handle

  // Each act goes through the call a person, the router or GitHub would use.
  case act {
    project_script.Posts(message) -> {
      let id = "o" <> int.to_string(message.number)
      let run = remember(run, id, message)
      let _posted =
        project_host.post(handle, id, project_script.text(message, False))
      run
    }
    project_script.Comments(messages) ->
      list.fold(messages, run, fn(run, each) { write(run, each.0, each.1) })
      |> poll
    project_script.Relays(messages) ->
      list.fold(messages, run, fn(run, each) { relay(run, each.0, each.1) })
    project_script.ReadsOutbox(keeping) -> read_outbox(run, keeping).0
    project_script.Rules(pick) -> rule_on_reply(run, pick)
    project_script.Starts(pick) -> start_one(run, pick)
    project_script.Reports(pick) -> report_one(run, pick)
    project_script.Routes(leaving) -> route(run, leaving)
    project_script.RoutesAhead -> {
      list.each(run.engine.offered, fn(id) {
        project_world.read_by_router(run.world, id.value)
      })
      route(run, 4)
    }
    project_script.RunEnds -> {
      project_host.router_run_ended(handle, project_world.now(run.world))
      run
    }
    project_script.Stops(pick) ->
      on_ticket(run, pick, is_open, "stopped", fn(ticket) {
        project_host.stop_ticket(handle, ticket.id.value, "owner")
        |> result.is_ok
      })
    project_script.Closes(pick) ->
      on_ticket(run, pick, is_open, "closed", fn(ticket) {
        project_host.close_ticket(handle, ticket.id.value, "owner")
        |> result.is_ok
      })
    project_script.Retries(pick) ->
      on_ticket(run, pick, fn(_) { True }, "retried", fn(ticket) {
        project_host.retry(handle, ticket.id.value, "owner") |> result.is_ok
      })
    project_script.LosesWorker(pick) ->
      on_ticket(run, pick, has_worker, "lost", fn(ticket) {
        list.each(ticket.assignments, fn(assignment) {
          case assignment.session {
            Some(session) ->
              project_host.session_gone(handle, session.value, "it stopped")
            None -> Nil
          }
        })
        True
      })
    project_script.Requeues(pick) -> requeue(run, pick)
    project_script.EditsNote -> {
      let notes = run.notes + 1
      project_world.set_note(run.world, Ok(note_text(notes)))
      Run(..run, notes:) |> during_pass("note/changed-during-a-pass")
    }
  }
}

fn is_open(ticket: state.Ticket) -> Bool {
  ticket.outcome == None && ticket.authority == state.Granted
}

fn has_worker(ticket: state.Ticket) -> Bool {
  option.is_some(state.active_assignment(ticket))
}

/// Does something to one of the tickets it can be done to, if there is one. `do`
/// says whether the actor took it, and what it refused was not reached.
fn on_ticket(
  run: Run,
  pick: Int,
  can: fn(state.Ticket) -> Bool,
  word: String,
  do: fn(state.Ticket) -> Bool,
) -> Run {
  let able = list.filter(state.tickets_oldest_first(run.engine), can)
  let count = list.length(able)

  // A pick counts round the tickets there are.
  case list.drop(able, pick % int.max(1, count)) {
    [] -> run
    [ticket, ..] -> {
      use <- bool.guard(!do(ticket), run)
      reach(run, "ticket/" <> word)
      |> during_pass("ticket/" <> word <> "-during-a-pass")
    }
  }
}

/// Queues again one of the triggers the engine lets a person queue again.
fn requeue(run: Run, pick: Int) -> Run {
  let able =
    dict.values(run.engine.triggers)
    |> list.filter_map(fn(stored) {
      requeueable(stored.fate)
      |> result.map(fn(word) { #(stored.trigger.id.value, word) })
    })
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  let count = list.length(able)

  // A pick counts round the triggers there are.
  case list.drop(able, pick % int.max(1, count)) {
    [] -> run
    [#(id, word), ..] ->
      case project_host.requeue(run.life.handle, id, "owner") {
        // An armed death may strike inside the call, and then nobody answers.
        Error(reason) ->
          case process.is_alive(run.life.pid) {
            True -> break_check(run, "requeue/is-taken", reason)
            False -> run
          }
        Ok(Nil) ->
          reach(run, "requeued/" <> word)
          |> during_pass("requeued/during-a-pass")
      }
  }
}

/// The word for a fate a person can undo, or nothing for any other.
fn requeueable(fate: state.Fate) -> Result(String, Nil) {
  case fate {
    state.Decided(state.Ignored) -> Ok("ignored")
    state.Decided(state.Answered) -> Ok("answered")
    state.Decided(state.Unrouted(_)) -> Ok("unrouted")
    _ -> Error(Nil)
  }
}

fn note_text(edits: Int) -> String {
  "work on the parser, edition " <> int.to_string(edits)
}

/// Performs what goes wrong or only takes time.
fn perform_weather(run: Run, weather: Weather) -> Run {
  case weather {
    project_script.Answers(pick:, how:) -> answer(run, pick, how)
    project_script.Passes(ms) -> {
      project_world.move(run.world, ms)
      project_host.tick_now(run.life.handle)
      run
    }
    project_script.LosesNote -> {
      project_world.set_note(run.world, Error("the catalogue is locked"))
      during_pass(run, "note/lost-during-a-pass")
    }
    project_script.FindsNote -> {
      project_world.set_note(run.world, Ok(note_text(run.notes)))
      run
    }

    // Both are performed by `guarded`.
    project_script.Dies(_) | project_script.DiesWithin(..) -> run
  }
}

// --- the comments ------------------------------------------------------------

/// Keeps which message a trigger came from.
fn remember(run: Run, trigger: String, message: Message) -> Run {
  Run(..run, messages: dict.insert(run.messages, trigger, message))
}

/// Adds a comment to what GitHub answers, on an issue of its own.
fn write(run: Run, message: Message, addressed: Bool) -> Run {
  let id = 1000 + message.number

  let login = project_script.login(message.writer)
  let comment =
    json.Object([
      #("id", json.Int(id)),
      #("body", json.String(project_script.text(message, addressed))),
      #("user", json.Object([#("login", json.String(login))])),
      #(
        "created_at",
        json.String(project_poller.iso_from_ms(
          project_world.now(run.world) + poll_step_ms,
        )),
      ),
      #(
        "issue_url",
        json.String(
          "https://api.github.com/repos/o/r/issues/" <> int.to_string(id),
        ),
      ),
    ])
  Run(..run, comments: list.append(run.comments, [json.to_string(comment)]))
  |> remember("gh-c-" <> int.to_string(id), message)
}

/// How far the clock moves before a poll. It exceeds the interval, so that the
/// poll is always due.
const poll_step_ms = 16_000

/// Has the actor poll once and waits until it took in what the poll found.
fn poll(run: Run) -> Run {
  project_world.set_comments(
    run.world,
    Some("[" <> string.join(run.comments, ",") <> "]"),
  )
  project_world.move(run.world, poll_step_ms)
  project_host.tick_now(run.life.handle)
  let polled =
    "\"last_poll_ms\":" <> int.to_string(project_world.now(run.world))
  let run =
    awaiting(run, "a poll", 0, fn() {
      case project_host.board(run.life.handle, 0) {
        Ok(shown) ->
          string.contains(json.to_string(json.Array(shown.sources)), polled)
        Error(_) -> False
      }
    })
  project_world.set_comments(run.world, None)
  run
}

/// Asks until something holds or the actor has died. It holds soon, because the
/// task it waits for is already running, and the bound names a run that is
/// stuck.
fn awaiting(run: Run, what: String, waited: Int, holds: fn() -> Bool) -> Run {
  use <- bool.guard(!process.is_alive(run.life.pid) || holds(), run)

  // The bound names a run that is stuck.
  case waited > backstop_ms {
    True -> break_check(run, "run/moves-on", "nothing came of " <> what)
    False -> {
      process.sleep(1)
      awaiting(run, what, waited + 1, holds)
    }
  }
}

// --- the room ----------------------------------------------------------------

/// Delivers a message from the room, in a conversation of its own. One in four is
/// sent twice although the first was answered, as by a relay that restarted from
/// an older read position.
fn relay(run: Run, message: Message, addressed: Bool) -> Run {
  let number = int.to_string(message.number)
  let delivery =
    project_relay.Delivery(
      source: project_world.relay,
      request: number,
      thread: "t" <> number,
      sender: project_script.login(message.writer),
      addressing: case addressed {
        True -> model.Addressed
        False -> model.Unaddressed
      },
      text: project_script.text(message, addressed),
      post: in_thread_of(run, message.mood),
      proof: None,
    )
  let run =
    remember(run, project_invariant.relayed_id(message.number), message)
    |> deliver(delivery, Fresh)

  // The mood is the script's, so the same messages repeat in every run of a seed.
  case message.mood % 4 {
    0 -> deliver(run, delivery, Again)
    _ -> run
  }
}

/// Whether the relay has sent this message before, as far as it knows.
type Attempt {
  Fresh
  Again

  /// It was sent to an actor that died before it answered.
  AfterDeath
}

/// Sends one delivery and keeps it when nobody answers. The relay learns only
/// what the answer says: it can't tell a message that was lost from one whose
/// answer was.
fn deliver(
  run: Run,
  delivery: project_relay.Delivery,
  attempt: Attempt,
) -> Run {
  let answer =
    project_host.relay(
      run.life.handle,
      project_relay.AsMember(project_world.relay_member),
      delivery,
    )

  // Only a message sent for the first time, or to an actor that died, may be new.
  case answer, attempt {
    Ok(project_host.Posted(_)), Fresh ->
      Run(..run, last_taken: Some(delivery)) |> reach("relay/taken")
    Ok(project_host.Posted(_)), AfterDeath ->
      Run(..run, last_taken: Some(delivery))
      |> reach("relay/lost-with-the-actor")
    Ok(project_host.Repeated(_)), Again -> reach(run, "relay/repeated")

    // The actor answers before it reads its clock again, so no armed death falls
    // between the write and the answer. The daemon can still lose one there.
    Ok(project_host.Repeated(_)), AfterDeath -> run
    Ok(project_host.Posted(_)), Again ->
      break_check(run, "relay/knows-a-repeat", delivery.request)
    Ok(project_host.Repeated(_)), Fresh ->
      break_check(run, "relay/a-new-message-is-new", delivery.request)
    Error(project_relay.Unavailable), _ ->
      case process.is_alive(run.life.pid) {
        True -> break_check(run, "relay/is-answered", delivery.request)
        False -> keep(run, delivery)
      }
    Error(project_relay.NotAllowed), _ | Error(project_relay.Refused(_)), _ ->
      break_check(run, "relay/is-taken", string.inspect(answer))
  }
}

/// Keeps a delivery to send again, once however often it was tried.
fn keep(run: Run, delivery: project_relay.Delivery) -> Run {
  case list.contains(run.unanswered, delivery) {
    True -> run
    False -> Run(..run, unanswered: list.append(run.unanswered, [delivery]))
  }
}

/// Sends again what a dead actor never answered, after the last message the relay
/// did hear of, which it repeats because its own read position lags. A new life
/// knows that one from the ledger alone.
fn redeliver(run: Run) -> Run {
  // Before the first delivery is answered there is nothing to repeat.
  let run = case run.last_taken {
    None -> run
    Some(delivery) ->
      deliver(run, delivery, Again) |> reach("relay/repeated-after-a-death")
  }

  let run =
    list.fold(run.unanswered, Run(..run, unanswered: []), fn(run, delivery) {
      deliver(run, delivery, AfterDeath)
    })
  list.fold(run.unreported, Run(..run, unreported: []), send_report)
}

// --- what the router starts ---------------------------------------------------

/// The things of the project's own that the relay has posted, newest first.
fn threads(run: Run) -> List(project_starts.Post) {
  list.filter_map(run.posted, fn(item) {
    case item {
      project_relay_outbox.NewThread(post:, ..) -> Ok(post)
      project_relay_outbox.Item(..) -> Error(Nil)
    }
  })
}

/// The project's own thread that a message is written in. Half of a room's
/// messages are in the newest one, if there is any.
fn in_thread_of(run: Run, mood: Int) -> Option(String) {
  case mood % 2, threads(run) {
    1, [newest, ..] -> Some(newest.id)
    _, _ -> None
  }
}

/// The router starts something, whatever it has read. Only what the owner's table
/// of this life allows may be taken, and only as that table says.
fn start_one(run: Run, pick: Int) -> Run {
  let number = run.starts + 1
  let run = Run(..run, starts: number)

  // The fourth names somebody on no list, and the last team is one too many.
  let part = fn(name) { tools.Part(name, "a job", 100) }

  // Each remainder is one kind, so that a run has all of them.
  let opens = case pick % 6 {
    4 -> tools.AsksForTeam(1, [part("a"), part("b")])
    5 -> tools.AsksForTeam(1, [part("a"), part("b"), part("c")])
    0 -> tools.OpensThread(None)
    1 -> tools.OpensThread(Some("alice"))
    2 -> tools.HandsOff("dependabot[bot]")
    _ -> tools.HandsOff("mallory")
  }

  let answer =
    project_host.start_one(
      run.life.handle,
      tools.Opening(
        source: project_world.relay,
        opens:,
        title: "Thread " <> int.to_string(number),
        text: "start " <> int.to_string(number),
        about: None,
      ),
    )

  // A stranger is on nobody's list, so nothing is ever handed to one.
  let allowed = case pick % 6, project_world.starts(run.lives) {
    3, _ | 5, _ | _, project_sources.StartsNothing -> None
    _, project_sources.StartsWait -> Some(tools.WaitsForOwner)
    _, project_sources.StartsGo | _, project_sources.StartsOpen ->
      Some(tools.GoesOut)
  }

  // A refusal is always safe, because the run may have read somebody's message.
  case answer, allowed {
    Ok(#(_, tools.WaitsForOwner)), Some(tools.WaitsForOwner) ->
      reach(run, "start/waits")
    Ok(#(_, tools.GoesOut)), Some(tools.GoesOut) -> reach(run, "start/goes")
    Ok(_), _ ->
      break_check(run, "start/only-as-allowed", string.inspect(answer))
    Error(_), _ -> reach(run, "start/refused")
  }
}

/// The relay reads what there is to post and reports on one of the threads it has
/// posted. It may skip a step, say one again or say an old one late, as a relay
/// that restarts does.
fn report_one(run: Run, pick: Int) -> Run {
  let run = read_outbox(run, project_script.Keeps).0
  let posted = threads(run)

  // The ends are drawn as often as the steps before them.
  let outcome = case pick % 8 {
    0 | 1 -> project_starts.IsPosted
    2 | 3 -> project_starts.IsAccepted
    4 -> project_starts.HasEnded(project_starts.WasDone)
    5 -> project_starts.HasEnded(project_starts.WasClosed)
    6 -> project_starts.HasEnded(project_starts.WasDeclined)
    _ ->
      project_starts.HasEnded(project_starts.WasRefused(project_starts.IsPaused))
  }

  // The number picks a thread by something other than what became of it.
  case list.drop(posted, run.last_seq % int.max(1, list.length(posted))) {
    [] -> run
    [post, ..] -> {
      let report =
        project_relay.Report(
          source: project_world.relay,
          post: post.id,
          outcome:,
          by: Some("alice"),
        )

      // An answer can be lost, and then the same report comes again. The oldest
      // comes last from a relay that restarts from an older place.
      case pick % 2 {
        0 -> send_report(run, report)
        _ ->
          send_report(run, report)
          |> send_report(report)
          |> send_report(
            project_relay.Report(..report, outcome: project_starts.IsPosted),
          )
      }
    }
  }
}

/// Sends a report, and keeps it when nobody answers. The relay was given the
/// thread, so the project must know it.
fn send_report(run: Run, report: project_relay.Report) -> Run {
  let answer =
    project_host.relay_outcome(
      run.life.handle,
      project_relay.AsMember(project_world.relay_member),
      report,
    )

  // Only a dead actor leaves a report without an answer.
  case answer {
    Ok(project_relay.Recorded) -> reach(run, "start/reported")
    Ok(project_relay.AlreadyKnown) -> reach(run, "start/reported-again")
    Ok(project_relay.Forgotten) ->
      break_check(run, "start/is-known", report.post)
    Error(project_relay.Unavailable) ->
      case process.is_alive(run.life.pid) {
        True -> break_check(run, "start/is-answered", report.post)
        False -> Run(..run, unreported: list.append(run.unreported, [report]))
      }
    Error(refusal) ->
      break_check(run, "start/is-taken", string.inspect(refusal))
  }
}

/// The relay asks for what is after the last item it stored, and stores what it
/// is given unless it dies first. The second answer is whether there is more.
fn read_outbox(
  run: Run,
  keeping: project_script.Keeping,
) -> #(Run, project_relay_outbox.Rest) {
  let answer =
    project_host.outbox(
      run.life.handle,
      project_relay.AsMember(project_world.relay_member),
      project_world.relay,
      run.cursor,
    )

  // An actor that dies while it is asked has told the relay nothing.
  case answer {
    Ok(page) -> #(take_page(run, page, keeping), page.rest)
    Error(project_relay.Unavailable) ->
      case process.is_alive(run.life.pid) {
        True -> #(
          break_check(run, "outbox/is-read", "unavailable"),
          project_relay_outbox.NoMore,
        )
        False -> #(run, project_relay_outbox.NoMore)
      }
    Error(refusal) -> #(
      break_check(run, "outbox/is-read", string.inspect(refusal)),
      project_relay_outbox.NoMore,
    )
  }
}

/// Judges a page and keeps it. Every item is after the cursor, in order, and is
/// what it was when the relay saw it before. One the relay had not seen is after
/// everything it had, or a cursor could already have passed it by.
fn take_page(
  run: Run,
  page: project_relay_outbox.Page,
  keeping: project_script.Keeping,
) -> Run {
  let ids = [run.cursor, ..list.map(page.items, fn(item) { item.id })]
  let ordered =
    list.window_by_2(ids)
    |> list.all(fn(pair) {
      project_relay_outbox.compare(pair.0, pair.1) == order.Lt
    })
  let newest =
    dict.values(run.shown)
    |> list.map(fn(item) { item.id })
    |> list.sort(project_relay_outbox.compare)
    |> list.last
    |> result.unwrap(project_relay_outbox.start)

  // An item that changed under its id would be posted twice or not at all.
  let wrong =
    list.filter(page.items, fn(item) {
      case dict.get(run.shown, project_relay_outbox.id_text(item.id)) {
        Ok(before) -> before != item
        Error(Nil) -> project_relay_outbox.compare(item.id, newest) != order.Gt
      }
    })

  // One report names the page, whichever of the two it broke.
  let run = case ordered, wrong {
    True, [] -> run
    _, _ -> break_check(run, "outbox/is-in-order", string.inspect(page.items))
  }

  let known = dict.size(run.shown)
  let shown =
    list.fold(page.items, run.shown, fn(shown, item) {
      dict.insert(shown, project_relay_outbox.id_text(item.id), item)
    })

  // The first item ever shown is a path of its own.
  let run = case page.items {
    [_, ..] if known == 0 -> reach(run, "outbox/read")
    _ -> run
  }

  let run = Run(..run, shown:)

  // What the relay stores and where it stands are one write of its own.
  case keeping, list.last(page.items) {
    project_script.Loses, Ok(_) -> reach(run, "outbox/read-again")
    project_script.Loses, Error(Nil) | project_script.Keeps, Error(Nil) -> run
    project_script.Keeps, Ok(last) -> {
      let run =
        list.fold(page.items, run, fn(run, item) {
          case item {
            project_relay_outbox.NewThread(..) -> reach(run, "outbox/post")
            project_relay_outbox.Item(
              content: project_relay_outbox.Reply(..),
              ..,
            ) -> reach(run, "outbox/reply")
            project_relay_outbox.Item(
              content: project_relay_outbox.Progress(step:),
              ..,
            ) -> reach(run, "outbox/" <> step_name(step))
          }
        })
      Run(
        ..run,
        cursor: last.id,
        posted: list.append(list.reverse(page.items), run.posted),
      )
    }
  }
}

/// The name a sweep knows a step by.
fn step_name(step: project_relay_outbox.Step) -> String {
  case step {
    project_relay_outbox.Opened(_) -> "opened"
    project_relay_outbox.Joined(_) -> "joined"
    project_relay_outbox.Declined -> "declined"
    project_relay_outbox.Answered -> "answered"
    project_relay_outbox.Stopped(_) -> "stopped"
    project_relay_outbox.Ended(..) -> "ended"
    project_relay_outbox.Reopened(_) -> "reopened"
  }
}

/// Reads until nothing is left, so that what the relay has can be compared with
/// what the project did.
fn read_to_the_end(run: Run, left: Int) -> Run {
  case read_outbox(run, project_script.Keeps), left {
    #(run, _), 0 -> break_check(run, "outbox/ends", "it goes on")
    #(run, project_relay_outbox.NoMore), _ -> run
    #(run, project_relay_outbox.More), _ -> read_to_the_end(run, left - 1)
  }
}

/// The owner sends or drops one of the replies the board says are waiting.
fn rule_on_reply(run: Run, pick: Int) -> Run {
  // The board's row begins with the key, and an actor that died shows none.
  let waiting = case project_host.board(run.life.handle, 0) {
    Ok(board) ->
      list.filter_map(board.held, fn(row) {
        case row {
          json.Object([#("key", json.String(key)), ..]) -> Ok(key)
          _ -> Error(Nil)
        }
      })
    Error(_) -> []
  }

  // Most are sent, because only those go on.
  let ruling = case pick % 3 {
    0 -> project_records.DiscardReply
    _ -> project_records.SendReply
  }

  // A pick counts round the replies there are.
  case list.drop(waiting, pick % int.max(1, list.length(waiting))) {
    [] -> run
    [key, ..] ->
      case project_host.settle_reply(run.life.handle, key, ruling, "owner") {
        Ok(Nil) -> reach(run, "reply/" <> project_records.ruling_word(ruling))
        Error(reason) ->
          case process.is_alive(run.life.pid) {
            True -> break_check(run, "reply/is-ruled-on", reason)
            False -> run
          }
      }
  }
}

// --- the router --------------------------------------------------------------

/// The router decides what it was given and has not decided, one by one.
fn route(run: Run, leaving: Int) -> Run {
  let told =
    project_world.delivered(run.world)
    |> list.filter(fn(each) { each.session == project_world.router_session })
    |> list.map(fn(each) { each.trigger })
    |> list.unique
    |> list.reverse
  list.filter(told, fn(id) {
    case state.record(run.engine, model.TriggerId(id)) {
      Ok(stored) -> stored.fate == state.Offered
      Error(_) -> False
    }
  })
  |> list.fold(run, fn(run, id) {
    case dict.get(run.messages, id) {
      Ok(message) if message.number % 4 != leaving ->
        route_one(ingest(run), id, message)
      _ -> run
    }
  })
}

/// The router's decision about one message, as its tools would carry it.
fn route_one(run: Run, id: String, message: Message) -> Run {
  let handle = run.life.handle
  let subject = model.TriggerId(id)
  let run =
    during_pass(run, "router/decides-during-a-pass") |> ask_back(id, message)

  // The router does with a message what its meaning calls for.
  case message.meaning, message.writer {
    project_script.Question, None -> {
      let _queued =
        project_host.queue_reply(
          handle,
          tools.Reply(subject:, purpose: tools.Answer, text: "It is done."),
        )
      run
    }
    project_script.Question, Some(_) -> answer_or_ignore(run, id)
    project_script.Noise, _ -> act_on(run, subject, tools.Ignore)
    project_script.FollowUp(of:), _ ->
      act_on(run, subject, join(run, id, message, of))
    project_script.Work, _ | project_script.Offside, _ ->
      act_on(run, subject, accept(run, id, message))
  }
}

/// The router answers whoever asks and learns from the refusal whom it may not
/// answer, so every sender and every source is tried.
fn answer_or_ignore(run: Run, id: String) -> Run {
  let subject = model.TriggerId(id)
  let said =
    project_host.queue_reply(
      run.life.handle,
      tools.Reply(subject:, purpose: tools.Answer, text: "It is so: " <> id),
    )

  // What may not be answered is left alone.
  case said {
    Ok(Nil) -> run
    Error(_) -> act_on(reach(run, "answered/refused"), subject, tools.Ignore)
  }
}

/// The router asks a question back about every other relayed message, before it
/// decides the message.
fn ask_back(run: Run, id: String, message: Message) -> Run {
  use <- bool.guard(
    when: !project_relay.is_relayed(id) || message.mood % 2 != 0,
    return: run,
  )
  let asked =
    tools.Reply(
      subject: model.TriggerId(id),
      purpose: tools.Clarify,
      text: "Which one? " <> id,
    )

  // The project knows the message, so only a death leaves the question unasked.
  case project_host.queue_reply(run.life.handle, asked) {
    Ok(Nil) -> run
    Error(refusal) ->
      case process.is_alive(run.life.pid) {
        True -> break_check(run, "reply/is-queued", string.inspect(refusal))
        False -> run
      }
  }
}

/// The router's choice for a follow-up: the ticket of the message it follows,
/// or a ticket of its own when it may not join that one.
fn join(run: Run, id: String, message: Message, of: Int) -> tools.Action {
  let holder =
    state.tickets_oldest_first(run.engine)
    |> list.find(fn(ticket) {
      case dict.get(run.messages, ticket.origin.value) {
        Ok(origin) -> origin.number == of
        Error(Nil) -> False
      }
    })
  let inferred =
    project_invariant.strength_of(run.engine, id) == Some(model.Inferred)

  // The followed message may have opened no ticket.
  case holder {
    Ok(ticket) ->
      case
        ticket.authority,
        inferred && ticket.mandate.strength == model.Explicit,
        ticket.outcome
      {
        state.Granted, False, None -> tools.Attach(ticket.id)
        state.Granted, False, Some(_) -> tools.Resume(ticket.id)
        _, _, _ -> accept(run, id, message)
      }
    Error(Nil) -> accept(run, id, message)
  }
}

/// A new ticket. The title of an inferred one holds the words of every message
/// so far, as the title of a model that read them all could.
fn accept(run: Run, id: String, message: Message) -> tools.Action {
  // An explicit ticket is named by its own message.
  let words = case project_invariant.strength_of(run.engine, id) {
    Some(model.Inferred) ->
      dict.values(run.messages)
      |> list.map(fn(each) { each.number })
      |> list.sort(int.compare)
      |> list.map(project_script.marker)
      |> string.join(" ")
    _ -> project_script.marker(message.number)
  }

  tools.Accept(model.title(words), None)
}

fn act_on(run: Run, trigger: model.TriggerId, action: tools.Action) -> Run {
  let item =
    tools.Item(trigger:, action:, holds: [], related: [], prior_hand_back: None)
  let _outcome = project_host.route(run.life.handle, [item])
  run
}

// --- the service -------------------------------------------------------------

/// Answers one of the requests that wait, and waits until the pass that sent it
/// has asked again or ended.
fn answer(run: Run, pick: Int, how: Answer) -> Run {
  // A pick counts round the requests that wait.
  case list.drop(run.held, pick % int.max(1, list.length(run.held))) {
    [] -> run
    [chosen, ..] -> {
      let held = list.filter(run.held, fn(each) { each != chosen })
      let asked = list.find(run.asked, fn(each) { each.pass == chosen.pass })
      let monitor = process.monitor(chosen.pass)

      // A request is kept before it can be held, so one is always found.
      case asked {
        Ok(asked) -> process.send(chosen.answer, reply_to(asked, how))
        Error(Nil) -> Nil
      }

      // The monitor was set before the answer, so an end cannot be missed.
      let heard =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Ended })
        |> process.select_map(run.waiting, AsksAgain)
        |> process.selector_receive(backstop_ms)
      process.demonitor_process(monitor)
      let run = Run(..run, held:) |> reach("answer/" <> string.inspect(how))

      // The pass either asks about its next candidate or has ended.
      case heard {
        Ok(Ended) -> end_pass(run, chosen.pass)
        Ok(AsksAgain(next)) -> hold(run, next)
        Error(Nil) ->
          break_check(run, "run/moves-on", "a pass did nothing with its answer")
      }
    }
  }
}

/// Notes that a pass has ended, and whether another had already answered about
/// the same triggers.
fn end_pass(run: Run, pass: Pid) -> Run {
  let about =
    list.filter(run.asked, fn(each) { each.pass == pass })
    |> list.map(fn(each) { each.trigger })
    |> set.from_list
  let repeated = !set.is_disjoint(about, run.answered)
  let run =
    Run(..run, ended: Some(pass), answered: set.union(run.answered, about))

  // The second answer about a batch is the one that must be ignored.
  case repeated {
    True -> reach(run, "pass/answered-twice")
    False -> run
  }
}

type Heard {
  Ended
  AsksAgain(Fetching)
}

/// What a fetch returns for an answer of this kind.
fn reply_to(asked: Asked, how: Answer) -> Result(network.Response, String) {
  let says = fn(model: String, incomplete: Bool) {
    Ok(network.Response(
      200,
      project_service.answer(
        asked.message,
        asked.request.body,
        model,
        incomplete,
      ),
    ))
  }

  // Each fault is what the network or the service would hand the client.
  case how {
    project_script.Truth -> says(project_service.model, False)
    project_script.NewerModel -> says(project_service.newer_model, False)
    project_script.Down -> Error("request_transport_failed")
    project_script.Refuses -> Ok(network.Response(429, "{}"))
    project_script.Garbage -> Ok(network.Response(200, "<html>"))
    project_script.Incomplete -> says(project_service.model, True)
    project_script.UnsafeName -> says("jev 1.14 <b>", False)
  }
}

/// Keeps a request that arrived, and checks what it carries. One from an actor
/// that has died is dropped: it left with its actor.
fn hold(run: Run, fetching: Fetching) -> Run {
  use <- bool.guard(fetching.life != run.lives, run)
  let run = ingest(run)
  let body = fetching.request.body
  let about =
    dict.to_list(run.messages)
    |> list.find(fn(each) {
      string.contains(own_words(body), project_script.marker(each.1.number))
    })

  // A request that holds no message's words is about nothing the script wrote.
  case about {
    Error(Nil) -> break_check(run, "request/names-its-message", body)
    Ok(#(trigger, message)) -> {
      let asked =
        Asked(
          pass: fetching.pass,
          trigger:,
          message:,
          service: run.service,
          request: fetching.request,
        )
      let broke = project_invariant.request(asked, run.engine, run.messages)
      let run =
        Run(
          ..run,
          held: list.append(run.held, [fetching]),
          asked: [asked, ..run.asked],
          violations: list.append(list.reverse(broke), run.violations),
          trace: ["asked " <> trigger <> " " <> body, ..run.trace],
        )
        |> reach("service/" <> string.inspect(run.service))

      // Two requests wait only when two passes are out.
      case run.held {
        [_, _, ..] -> reach(run, "pass/two-at-once")
        _ -> run
      }
    }
  }
}

/// The message a request is about, without the tickets and the questions that
/// follow it.
fn own_words(body: String) -> String {
  case string.split_once(body, "\",\"source\":\"") {
    Ok(#(message, _)) -> message
    Error(Nil) -> ""
  }
}

// --- rest --------------------------------------------------------------------

/// Brings the actor to rest and judges what it wrote. The rest is real: the
/// actor has answered a call sent after everything else, and a pass it started
/// waits at its request.
///
/// A pass with no key ends by itself, at any moment. Its end always writes a
/// line, so the actor is at rest only when a round finds no new pass and no line
/// that the round before had not seen.
fn settle(run: Run) -> Run {
  settle_within(run, 60)
}

/// Settles in at most this many rounds.
fn settle_within(run: Run, left: Int) -> Run {
  let answered = project_host.counts(run.life.handle)
  let found = new_pass(run)
  let before = run.last_seq
  let run = ingest(run)

  // A dead actor writes nothing more, so its run is as settled as it gets.
  case process.is_alive(run.life.pid), left, answered, found {
    False, _, _, _ -> run
    True, 0, _, _ ->
      break_check(run, "run/moves-on", "the actor never came to rest")
    True, _, Ok(_), None if before == run.last_seq -> given_up(run)
    True, _, _, None -> settle_within(run, left - 1)
    True, _, _, Some(#(key, attempts)) -> {
      let met = set.insert(run.met, #(key, attempts, run.lives))
      let run = Run(..run, met:) |> within_attempts(key, attempts)
      settle_within(first_request(run, key, attempts), left - 1)
    }
  }
}

/// A batch is asked about in at most three passes, so a service that never
/// answers cannot keep it from the router.
fn within_attempts(run: Run, key: String, attempts: Int) -> Run {
  use <- bool.guard(attempts <= 3, run)
  break_check(run, "request/at-most-three-passes", key)
}

/// Notes a batch the router was given after its third pass went unanswered. A
/// batch can also reach the router early, because the note could not be read, and
/// that is not a pass given up.
fn given_up(run: Run) -> Run {
  let told = project_world.delivered(run.world)
  let handed = fn(asked: Asked) {
    !set.contains(run.answered, asked.trigger)
    && project_invariant.told_of(told, run.offers, asked.trigger)
  }
  let out =
    list.filter(run.asked, fn(asked) {
      list.any(run.held, fn(each) { each.pass == asked.pass })
    })

  let third =
    list.any(set.to_list(run.met), fn(each) {
      each.1 >= 3 && each.2 == run.lives
    })

  // Only a pass that is still out can have been given up.
  case third && list.any(out, handed) {
    True -> reach(run, "pass/given-up")
    False -> run
  }
}

/// The row of a pass the actor has started and the runner has not met.
fn new_pass(run: Run) -> Option(#(String, Int)) {
  offers(run)
  |> list.find(fn(row) {
    row.due_ms - project_world.now(run.world) > longest_backoff_ms
    && !set.contains(run.met, #(row.key, row.attempts, run.lives))
  })
  |> option.from_result
  |> option.map(fn(row) { #(row.key, row.attempts) })
}

fn offers(run: Run) -> List(project_ledger.Effect) {
  let far = project_world.now(run.world) + 1_000_000_000
  let assert Ok(rows) = project_ledger.effects_due(run.reader, far, 100)
    as "the ledger's rows are read"
  list.filter(rows, fn(row) { row.kind == "offer" })
}

/// Waits for a pass's first request. One with no key sends none, and ends by
/// itself.
fn first_request(run: Run, key: String, attempts: Int) -> Run {
  case run.service {
    Keyless ->
      awaiting(run, "a pass with no key", 0, fn() {
        !list.any(offers(run), fn(row) {
          row.key == key && row.attempts == attempts
        })
      })
    Hosted | Local -> next_request(run, 0)
  }
}

/// Waits for a request of this life. One left over from a dead actor is
/// dropped.
fn next_request(run: Run, waited: Int) -> Run {
  case process.receive(run.waiting, 5) {
    Ok(fetching) if fetching.life == run.lives -> hold(run, fetching)
    Ok(_) -> next_request(run, waited)
    Error(Nil) ->
      case process.is_alive(run.life.pid), waited > backstop_ms / 5 {
        False, _ -> run
        True, True -> break_check(run, "run/moves-on", "a pass sent no request")
        True, False -> next_request(run, waited + 1)
      }
  }
}

/// Reads the ledger's new lines, judges each against the state before it, and
/// folds it into the engine's state.
fn ingest(run: Run) -> Run {
  let assert Ok(lines) = project_ledger.replay(run.reader, run.last_seq, 100)
    as "the ledger is read"

  // A full page may have more behind it.
  case lines {
    [] -> run
    [_, ..] -> ingest(list.fold(lines, run, take_line))
  }
}

/// Judges one line, notes what it reached, and applies it to the engine's
/// state.
fn take_line(run: Run, stored: project_ledger.StoredEvent) -> Run {
  let run =
    Run(..run, last_seq: stored.seq, trace: [
      int.to_string(stored.at_ms) <> " " <> stored.event_json,
      ..run.trace
    ])

  // A line that cannot be read back is a restart that would fail.
  case project_records.decode_line(stored.event_json) {
    Error(reason) -> break_check(run, "ledger/reads-back", reason)
    Ok(line) -> {
      let entry =
        Entry(seq: stored.seq, at_ms: stored.at_ms, line:, before: run.engine)
      let context =
        project_invariant.Context(
          messages: run.messages,
          pass: case run.ended {
            Some(pass) -> list.filter(run.asked, fn(each) { each.pass == pass })
            None -> []
          },
          delivered: project_world.delivered(run.world),
          offers: run.offers,
          service: run.service,
          life: run.lives,
          replies: run.replies,
        )
      let broke = project_invariant.line(entry, context)
      let run =
        Run(..run, violations: list.append(list.reverse(broke), run.violations))
        |> spoke_once(line)
        |> note_line(stored.seq, line)

      // Only the engine's own lines change its state.
      case line {
        project_records.Host(_) -> run
        project_records.Engine(incoming) ->
          case engine.apply(run.engine, incoming) {
            Ok(#(next, effects)) ->
              Run(..run, engine: next)
              |> note_offers(stored.seq, effects)
            Error(refusal) ->
              break_check(run, "ledger/replays", string.inspect(refusal))
          }
      }
    }
  }
}

/// Keeps the line that offered each trigger. The count in the engine starts
/// again when a person requeues one, and the line's number never comes round.
fn note_offers(run: Run, seq: Int, effects: List(event.Effect)) -> Run {
  let offered =
    list.flat_map(effects, fn(effect) {
      case effect {
        event.OfferCandidates(triggers:) -> triggers
        _ -> []
      }
    })
  let offers =
    list.fold(offered, run.offers, fn(so_far, id) {
      dict.insert(so_far, id.value, seq)
    })

  Run(..run, offers:)
}

/// Jev speaks once about each offer of a trigger. A second pass over the same
/// batch may be answered too, and that answer is for nobody. A death forgets
/// which passes were answered, so a new life may ask again.
fn spoke_once(run: Run, line: project_records.Line) -> Run {
  // A decision by the router carries no judgement and is not Jev's.
  let about = case line {
    project_records.Host(project_records.JevFallback(trigger:, ..)) ->
      Some(trigger)
    project_records.Engine(event.Routed(routing, Some(_))) ->
      Some(routing.trigger.value)
    project_records.Engine(event.RoutedIgnore(trigger, Some(_))) ->
      Some(trigger.value)
    _ -> None
  }

  // Lines that decide nothing say nothing about an offer.
  case about {
    None -> run
    Some(trigger) -> {
      let offer = dict.get(run.offers, trigger) |> result.unwrap(0)
      let key = #(trigger, offer, run.lives)
      let next = Run(..run, spoken: set.insert(run.spoken, key))

      // The key is new the first time.
      case set.contains(run.spoken, key) {
        True -> break_check(next, "trigger/one-answer-per-offer", trigger)
        False -> next
      }
    }
  }
}

/// Names the decision a line records.
fn note_line(run: Run, seq: Int, line: project_records.Line) -> Run {
  // Only what a sweep must reach is named.
  case line {
    project_records.Host(project_records.RelayReplySettled(
      key:,
      ruling: project_records.SendReply,
      by:,
    )) -> {
      let words =
        dict.get(run.replies, key)
        |> result.map(fn(reply) { reply.text })
        |> result.lazy_or(fn() { dict.get(run.started, key) })
        |> result.lazy_unwrap(fn() { "nothing under " <> key })
      Run(..run, let_go: [words, ..run.let_go])
      |> reach("reply/let-go-by-" <> by)
    }
    project_records.Host(project_records.StartWritten(post:, ..)) -> {
      let key = project_relay_outbox.draft_key(seq, post.id)
      Run(..run, started: dict.insert(run.started, key, post.text))
    }
    project_records.Host(project_records.StartMoved(post:, outcome:, ..)) ->
      note_report(run, post, outcome)
    project_records.Host(project_records.StartsTold(posts:)) ->
      Run(..run, told_starts: list.append(posts, run.told_starts))
      |> reach("start/told")
    project_records.Host(project_records.StartHeard(..)) ->
      reach(run, "start/heard-back")
    project_records.Host(project_records.ReplyQueued(subject:, purpose:, body:)) -> {
      let key = project_relay_outbox.draft_key(seq, subject)
      let reply = project_invariant.Reply(subject:, purpose:, text: body, seq:)
      Run(..run, replies: dict.insert(run.replies, key, reply))
    }
    project_records.Engine(event.RoutedAnswer(trigger)) ->
      case dict.get(run.messages, trigger.value) {
        Ok(project_script.Message(writer: Some(project_script.Robot), ..)) ->
          reach(run, "answered/agent")
        Ok(project_script.Message(writer: Some(_), ..)) ->
          reach(run, "answered/teammate")
        Ok(project_script.Message(writer: None, ..)) | Error(Nil) -> run
      }
    project_records.Host(project_records.JevFallback(why:, ..)) ->
      reach(run, "fallback/" <> why)
    project_records.Engine(event.RoutedIgnore(_, Some(_))) ->
      reach(run, "decision/decline")
    project_records.Engine(event.Routed(routing, Some(_))) -> {
      // The strength decides which rules applied.
      let strength = case
        project_invariant.strength_of(run.engine, routing.trigger.value)
      {
        Some(model.Inferred) -> "inferred"
        _ -> "explicit"
      }

      // The three ways to take work on are reached separately.
      let kind = case routing.kind {
        model.Accept(_) -> "new-"
        model.Attach(_) -> "attach-"
        model.Resume(_) -> "resume-"
      }

      reach(run, "decision/" <> kind <> strength)
    }
    project_records.Engine(event.RouterPinSet(model:, ..)) ->
      case string.contains(model, project_service.newer_model) {
        True -> reach(run, "pin/follows-a-newer-model")
        False -> run
      }
    _ -> run
  }
}

/// Judges a report the ledger took: each says more than the one before it.
fn note_report(run: Run, post: String, outcome: project_starts.Outcome) -> Run {
  // The three kinds of report are the order they may come in.
  let at = case outcome {
    project_starts.IsPosted -> 1
    project_starts.IsAccepted -> 2
    project_starts.HasEnded(_) -> 3
  }

  let before = dict.get(run.stood, post) |> result.unwrap(0)
  let run = Run(..run, stood: dict.insert(run.stood, post, at))

  // Only an end has to reach the router.
  let run = case at {
    3 -> Run(..run, ended_starts: [post, ..run.ended_starts])
    _ -> run
  }

  use <- bool.guard(when: at > before, return: run)
  break_check(run, "start/only-goes-forward", post)
}

// --- dying -------------------------------------------------------------------

/// Kills the actor at rest and starts it again. What the board says of the
/// tickets and the decisions must be the same after as before, since it is
/// rebuilt from the ledger alone.
fn die(run: Run, then: Restart) -> Run {
  let run = during_pass(run, "killed/during-a-pass")
  let before = shown(run)
  let after = restart(run, then)
  let now = shown(after)

  // The two are compared as text, so a difference can be read.
  case before == now {
    True -> after
    False ->
      break_check(after, "restart/same-state", before <> "\n  and " <> now)
  }
}

/// What a restart must rebuild.
fn shown(run: Run) -> String {
  case project_host.board(run.life.handle, 0) {
    Ok(board) ->
      json.to_string(
        json.Array([
          json.Array(board.decisions),
          json.Array(board.unrouted),
          json.Array(board.replies),
          json.Array(board.held),
          json.Array(board.would_have_done),
          board.router,
        ]),
      )
    Error(reason) -> reason
  }
}

/// Starts a new life over the ledger that the last one left.
fn restart(run: Run, then: Restart) -> Run {
  kill(run.life.pid)
  let run = ingest(run)

  // Without a new verdict the rule waits in `observe` under the new pin.
  case then.measured {
    True -> measure(run.reader, then.service, project_world.now(run.world))
    False -> Nil
  }

  let lives = run.lives + 1

  // The row of a pass that died with its actor is still due when that pass would
  // have been given up, and is no pass of the new life's.
  let met =
    list.fold(offers(run), run.met, fn(met, row) {
      set.insert(met, #(row.key, row.attempts, lives))
    })
  let run =
    Run(
      ..run,
      lives:,
      met:,
      answered: set.new(),
      held: [],
      ended: None,
      service: then.service,
      armed: None,
    )

  // A ledger the actor cannot start from is a finding.
  case come_alive(run.world, run.waiting, run.path, then.service, lives) {
    Ok(life) -> settle(redeliver(settle(Run(..run, life:))))
    Error(reason) -> break_check(run, "restart/starts", reason)
  }
}

// --- the end -----------------------------------------------------------------

/// Stops the faults and lets everything end: the service answers, the note can
/// be read and time passes. The router says nothing more. Its turns must then run
/// out, one after another, until every trigger it left is given to a person. A
/// router that went on deciding would hide a turn that never ends.
fn heal(run: Run, left: Int) -> Run {
  project_world.set_note(run.world, Ok(note_text(run.notes)))

  // A turn whose triggers were all settled late still has to reach its deadline,
  // and what the router started may have ended with nothing after it to tell.
  let unsettled =
    run.engine.router == state.RouterBusy
    || list.length(run.ended_starts) != list.length(run.told_starts)
    || list.any(dict.values(run.engine.triggers), fn(stored) {
      stored.fate == state.Offered || stored.fate == state.Awaiting
    })

  // The budget is far above what any script needs. `at_rest` finds what is left.
  case run.held, unsettled, left {
    _, _, 0 | [], False, _ -> run
    [_, ..], _, _ ->
      heal(settle(answer(run, 0, project_script.Truth)), left - 1)
    [], True, _ -> {
      let run = Run(..run, ended: None)
      heal(
        settle(perform_weather(run, project_script.Passes(125_000))),
        left - 1,
      )
    }
  }
}

// --- the record --------------------------------------------------------------

fn reach(run: Run, path: String) -> Run {
  Run(..run, reached: set.insert(run.reached, path))
}

/// Names a path only while a pass is out.
fn during_pass(run: Run, path: String) -> Run {
  case run.held {
    [] -> run
    [_, ..] -> reach(run, path)
  }
}

fn break_check(run: Run, check: String, detail: String) -> Run {
  Run(..run, violations: [Violation(check:, detail:), ..run.violations])
}
