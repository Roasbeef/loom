//// The rules of a project's code routines, with no process: what may be asked for,
//// when a run starts, and what each end of a run changes.
////
//// The last test drives the list with a fixed stream of numbers and checks after
//// every step what must hold whatever the order, because the orders that go wrong
//// are the ones nobody writes down.

import client/project_routines.{type Routine}
import core/json
import gleam/dynamic/decode
import gleam/int
import gleam/json as wire
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const minute = 60_000

fn draft() -> project_routines.Draft {
  project_routines.Draft(
    name: "new issues",
    source: "pub fn main() { Nil }",
    every_minutes: 60,
    within_minutes: None,
    hosts: ["api.github.com"],
    agents: project_routines.StartsNone,
  )
}

fn program() -> project_routines.Program {
  let assert Ok(program) = project_routines.drafted([], "owner", draft())
    as "the draft is within bounds"
  program
}

// One routine, approved at time zero.
fn active(id: String) -> List(Routine) {
  project_routines.proposed([], id, program(), "owner", 0)
  |> project_routines.approved(id, 0)
}

fn only(routines: List(Routine)) -> Routine {
  let assert [routine] = routines as "there is one routine"
  routine
}

// --- asking for one ---------------------------------------------------------------

pub fn a_draft_within_bounds_is_the_program_that_runs_test() {
  let made = program()
  assert made.every_ms == 60 * minute
  assert made.within_ms == 5 * minute
  assert made.hosts == ["api.github.com"]
  assert made.source == draft().source
}

pub fn a_draft_out_of_bounds_is_refused_test() {
  let refused = fn(draft) {
    let assert Error(why) = project_routines.drafted([], "router", draft)
      as "the draft is refused"
    why
  }
  let base = draft()

  assert string.contains(
    refused(project_routines.Draft(..base, every_minutes: 14)),
    "every_minutes",
  )
  assert string.contains(
    refused(project_routines.Draft(..base, every_minutes: 43_201)),
    "every_minutes",
  )
  assert string.contains(
    refused(project_routines.Draft(..base, within_minutes: Some(16))),
    "within_minutes",
  )
  assert string.contains(
    refused(project_routines.Draft(..base, name: "two\nlines")),
    "one line",
  )
  assert string.contains(
    refused(project_routines.Draft(..base, source: string.repeat("a", 24_577))),
    "bytes",
  )
  assert refused(project_routines.Draft(..base, source: " \n")) != ""
  assert refused(project_routines.Draft(..base, hosts: ["https://a.b/c"])) != ""
}

// The owner approves what they read, so a program that every view of it would
// change is refused before anybody is asked.
pub fn a_program_that_hides_a_character_is_refused_test() {
  let hiding = fn(text) {
    project_routines.drafted(
      [],
      "router",
      project_routines.Draft(
        ..draft(),
        source: "// " <> text <> "\npub fn main() {}",
      ),
    )
  }
  let assert Ok(_) = hiding("plain, with é and 日本")

  // A right-to-left override, a zero-width space and an escape.
  let assert Error(_) = hiding("\u{202E}")
  let assert Error(_) = hiding("\u{200B}")
  let assert Error(_) = hiding("\u{001B}[8m")
}

pub fn only_so_many_wait_for_the_owner_test() {
  let waiting =
    int.range(from: 1, to: 6, with: [], run: fn(all, n) {
      project_routines.proposed(
        all,
        "c-" <> int.to_string(n),
        program(),
        "router",
        0,
      )
    })
  assert list.length(waiting) == 5
  let assert Error(_) = project_routines.drafted(waiting, "router", draft())

  // The owner is not held to a bound that protects them from the router.
  let assert Ok(_) = project_routines.drafted(waiting, "owner", draft())
}

// --- running ------------------------------------------------------------------------

pub fn nothing_runs_before_the_owner_approves_test() {
  let waiting = project_routines.proposed([], "c-1", program(), "router", 0)
  assert project_routines.startable(waiting, 1_000_000_000) == []

  // Approval makes it due at once.
  let approved = project_routines.approved(waiting, "c-1", 500)
  assert list.length(project_routines.startable(approved, 500)) == 1
}

pub fn the_gap_is_from_start_to_start_test() {
  let going = active("c-1") |> project_routines.started("c-1", 1000)
  assert only(going).runs == 1
  assert only(going).before_ms == None

  // It does not start on top of itself, however late it is.
  assert project_routines.startable(going, 100 * 60 * minute) == []

  let over =
    project_routines.ended(going, "c-1", 1, 9000, project_routines.Quiet)
  assert project_routines.startable(over, 999 + 60 * minute) == []
  assert list.length(project_routines.startable(over, 1000 + 60 * minute)) == 1

  // The second run is told when the first began.
  let again = project_routines.started(over, "c-1", 5_000_000)
  assert only(again).before_ms == Some(1000)
}

pub fn what_a_run_said_is_told_before_it_runs_again_test() {
  let said =
    active("c-1")
    |> project_routines.started("c-1", 0)
    |> project_routines.ended("c-1", 1, 10, project_routines.Said("two new"))
  let assert Ok(routine) = project_routines.untold(said)
    as "the router has it to hear"
  assert routine.id == "c-1"
  assert project_routines.startable(said, 10 * 60 * minute) == []

  let told = project_routines.told(said, "c-1")
  assert project_routines.untold(told) == Error(Nil)
  assert list.length(project_routines.startable(told, 10 * 60 * minute)) == 1
}

// Runs a routine to its end this many times, a gap apart.
fn runs(
  routines: List(Routine),
  outcomes: List(project_routines.Outcome),
) -> List(Routine) {
  use routines, outcome <- list.fold(outcomes, routines)
  let next = only(routines).runs + 1
  routines
  |> project_routines.started("c-1", next * 60 * minute)
  |> project_routines.ended("c-1", next, next * 60 * minute + 1, outcome)
}

pub fn five_failures_in_a_row_stop_it_and_a_lost_run_is_none_test() {
  let failed = project_routines.Failed("no such host")
  let lost = project_routines.Lost("a restart cut the run short")
  let four = runs(active("c-1"), [failed, failed, lost, failed, failed])
  assert only(four).standing == project_routines.Active
  assert project_routines.untold(four) == Error(Nil)

  // The fifth stops it, and the router hears of it.
  let five = runs(four, [failed])
  assert only(five).standing == project_routines.Stopped
  let assert Ok(_) = project_routines.untold(five) as "the router hears it"
  assert project_routines.startable(
      project_routines.told(five, "c-1"),
      1_000_000_000,
    )
    == []

  // One run that ends well starts the count again, and so does the owner.
  let mended = runs(four, [project_routines.Quiet, failed])
  assert only(mended).failures == 1
  let restarted = project_routines.approved(five, "c-1", 0)
  assert only(restarted).standing == project_routines.Active
  assert only(restarted).failures == 0
}

pub fn an_end_of_another_run_changes_nothing_test() {
  let second =
    runs(active("c-1"), [project_routines.Quiet])
    |> project_routines.started("c-1", 500_000_000)
  assert project_routines.ended(
      second,
      "c-1",
      1,
      500_000_001,
      project_routines.Said("late"),
    )
    == second
  assert !project_routines.awaits(second, "c-1", 1)
  assert project_routines.awaits(second, "c-1", 2)
}

pub fn a_silent_run_is_overdue_after_its_limit_and_the_grace_test() {
  let going = active("c-1") |> project_routines.started("c-1", 0)
  assert project_routines.overdue(going, 15 * minute) == []
  assert list.length(project_routines.overdue(going, 15 * minute + 1)) == 1
}

// --- what the owner is shown --------------------------------------------------------

pub fn a_list_leaves_the_program_out_test() {
  let routine = only(active("c-1"))
  let listed = json.to_string(project_routines.row(routine))
  assert !string.contains(listed, "pub fn main")
  let whole = json.to_string(project_routines.whole(routine))
  assert string.contains(whole, "pub fn main")
}

// --- every order --------------------------------------------------------------------

const seed = 20_261_230

pub fn the_rules_hold_in_every_order_test() {
  let start =
    list.fold(["a", "b", "c", "d"], [], fn(all, id) {
      project_routines.proposed(all, id, program(), "router", 0)
    })
  explore(start, 0, seed, 4000)
}

// Takes a step, checks what must hold, and goes on.
fn explore(routines: List(Routine), now: Int, state: Int, left: Int) -> Nil {
  case left {
    0 -> Nil
    _ -> {
      let next = { state * 1_103_515_245 + 12_345 } % 2_147_483_648
      let pick = next / 65_536
      let now = now + pick % 7 * 10 * minute
      let id = case pick % 4 {
        0 -> "a"
        1 -> "b"
        2 -> "c"
        _ -> "d"
      }
      let after = step(routines, id, now, pick / 4 % 8)
      hold(routines, after)

      // The ledger's snapshot gives back what was there.
      let written = wire.to_string(wire.array(after, project_routines.encode))
      let assert Ok(back) =
        wire.parse(written, decode.list(project_routines.decoder()))
        as "the routines read back"
      assert back == after
      explore(after, now, next, left - 1)
    }
  }
}

fn step(
  routines: List(Routine),
  id: String,
  now: Int,
  which: Int,
) -> List(Routine) {
  let run = case project_routines.find(routines, id) {
    Ok(routine) -> routine.runs
    Error(Nil) -> 0
  }
  case which {
    0 -> project_routines.approved(routines, id, now)
    1 | 2 ->
      project_routines.startable(routines, now)
      |> list.fold(routines, fn(all, each) {
        project_routines.started(all, each.id, now)
      })
    3 -> project_routines.ended(routines, id, run, now, project_routines.Quiet)
    4 | 5 ->
      project_routines.ended(
        routines,
        id,
        run,
        now,
        project_routines.Failed("x"),
      )
    6 ->
      project_routines.ended(routines, id, run, now, project_routines.Said("x"))
    _ -> project_routines.told(routines, id)
  }
}

fn hold(before: List(Routine), after: List(Routine)) -> Nil {
  assert list.count(after, project_routines.is_going)
    <= project_routines.max_running
  list.each(after, fn(routine) {
    // Nothing runs that the owner has not approved.
    assert routine.standing != project_routines.Waiting || routine.runs == 0
    assert routine.failures <= project_routines.max_failures

    // A run begins only when the one before it has ended and been told.
    let assert Ok(was) = project_routines.find(before, routine.id)
      as "no step drops one"
    let began = routine.runs > was.runs
    assert !began
      || !project_routines.is_going(was)
      && was.news == project_routines.NoNews
      && was.standing == project_routines.Active
  })
}
