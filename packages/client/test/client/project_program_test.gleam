//// The one place a router's programs run in, as a value: which run an end belongs
//// to, when the session closes and who waits for that. `project_routine_host_test`
//// drives the actor that holds it.

import client/project_program.{Busy, Closing, Free, Opening, Running}
import client/project_routines
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import tools/codemode
import tools/project as tools

fn asked() -> project_program.Asked {
  project_program.Asked(
    wanted: tools.ProgramWanted(
      source: "pub fn main() { Nil }",
      within_ms: 1000,
    ),
    reply: process.new_subject(),
  )
}

pub fn a_second_program_waits_only_for_a_session_that_closes_test() {
  let one = asked()
  let two = asked()
  assert project_program.asked(Free, one) == project_program.Start
  let assert project_program.Refused(_) =
    project_program.asked(Busy(Opening(1, one, 0), None), two)
  let assert project_program.Refused(_) =
    project_program.asked(Busy(Running(1, one, 0), None), two)
  let assert project_program.Kept(desk) =
    project_program.asked(Busy(Closing(0), None), two)

  // Only one is kept, and it is given back once the session has closed.
  let assert project_program.Refused(_) = project_program.asked(desk, one)
  assert project_program.closed(desk) == #(Free, Some(two))
}

pub fn only_the_run_that_goes_is_ended_test() {
  let one = asked()
  let opening = Busy(Opening(7, one, 0), None)
  let running = project_program.opened(opening, 7)
  assert running == Busy(Running(7, one, 0), None)
  assert project_program.opened(opening, 6) == opening

  // A program can end before its session is known to be open.
  use desk <- list.each([opening, running])
  assert project_program.ended(desk, 6, 5) == Error(Nil)
  assert project_program.ended(desk, 7, 5) == Ok(#(Busy(Closing(5), None), one))
  assert project_program.rested(desk, 5) == Error(Nil)
  assert project_program.closed(desk) == #(desk, None)
}

pub fn a_run_is_given_up_when_late_or_when_nobody_waits_test() {
  let one = asked()
  let here = fn(_) { True }
  let gone = fn(_) { False }
  let late = 1000 + project_program.opening_ms + 1
  let running = Busy(Running(7, one, 0), None)
  let opening = Busy(Opening(7, one, 0), None)
  assert project_program.due(running, late - 1, here) == project_program.NotYet
  assert project_program.due(running, late, here) == project_program.GiveUp(7)
  assert project_program.due(running, 1, gone) == project_program.GiveUp(7)

  // A session that is still opening can't be stopped, so it is waited for.
  assert project_program.due(opening, 1, gone) == project_program.NotYet
  assert project_program.due(opening, late, gone) == project_program.GiveUp(7)

  // One that does not close by itself is stopped.
  let closing = Busy(Closing(0), None)
  let after = project_program.closing_ms
  assert project_program.due(closing, after, here) == project_program.NotYet
  assert project_program.due(closing, after + 1, here)
    == project_program.StopSession
}

// The whole of a run fits in a router's turn, or a long program would end it.
pub fn a_run_fits_in_a_routers_turn_test() {
  let whole =
    project_program.max_within_ms
    + project_program.opening_ms
    + 2
    * project_program.closing_ms
  assert whole < 15 * 60_000 as int.to_string(whole)
}

pub fn a_program_is_given_no_network_and_no_agents_test() {
  let made = project_program.program(asked().wanted)
  assert made.hosts == []
  assert made.agents == project_routines.StartsNone

  // Nor is it told of a module that would only refuse it.
  let offered = project_program.seams().default.allowed_imports
  assert list.contains(offered, "cap/fs")
  assert !list.contains(offered, "cap/net")
  assert !list.contains(offered, "cap/strand")
  assert codemode.seam_name(project_program.seams().default.seam) == "workspace"
}
