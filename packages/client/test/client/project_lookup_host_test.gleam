//// A project's side of its router's lookups (protocol-change/165): how many a run
//// makes, what the run may not do after one, and which form of a tool is known.

import client/daemon/project_host
import client/internal/ffi_os
import client/project_handover
import client/project_lookup.{type Form, type Known, Form, Known}
import client/project_settings
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import host/bootstrap
import simplifile
import support/clock_dial
import support/project_ports
import tools/project as tools

type Rig {
  Rig(
    handle: project_host.Handle,
    told: Subject(List(Known)),
    dial: clock_dial.Dial,
    config: project_host.Config,
  )
}

fn rig(name: String) -> Rig {
  let directory =
    "build/project-lookup-host-"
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
      remember_lookups: fn(known) { process.send(told, known) },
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

fn form(description: String) -> Form {
  Form(
    name: "tracker_find_item",
    server: "tracker",
    tool: "find_item",
    description:,
    parameters: [],
  )
}

/// What the daemon is told the project knows, the last of what has come.
fn told(rig: Rig) -> List(Known) {
  let assert Ok(first) = process.receive(rig.told, 5000) as "the daemon is told"
  first
}

fn acts(rig: Rig) -> List(Bool) {
  let run =
    tools.ProposeRoutine(
      name: "new issues",
      program: "import cap/report\npub fn main() { report.text(\"\") }",
      every_minutes: 60,
      within_minutes: None,
      hosts: [],
      starts_agents: tools.StartsNoAgents,
    )
  [
    project_host.remind(rig.handle, tools.SetReminder("Look.", 60, None))
      |> result.is_ok,
    project_host.propose_or_withdraw(rig.handle, run) |> result.is_ok,
  ]
}

// A run that looked something up has read somebody else's words. It asks for nothing
// on the owner's account, until it ends or the owner's own post is in front of it.
pub fn a_run_that_looked_begins_nothing_test() {
  let rig = rig("gate")
  assert acts(rig) == [True, True]

  assert project_host.admit_lookup(rig.handle) == Ok(Nil)
  assert acts(rig) == [False, False]

  // An end from before the lookup is of an earlier run.
  project_host.router_run_ended(rig.handle, 999_999)
  assert acts(rig) == [False, False]

  let assert Ok(_) = project_host.post(rig.handle, "a", "Look every day.")
    as "the owner posts"
  assert acts(rig) == [True, True]
}

pub fn the_end_of_the_run_clears_what_it_read_test() {
  let rig = rig("ended")
  assert project_host.admit_lookup(rig.handle) == Ok(Nil)
  clock_dial.advance(rig.dial, 1000)
  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
  assert acts(rig) == [True, True]
}

pub fn a_run_makes_eight_lookups_and_the_next_has_its_own_test() {
  let rig = rig("count")
  let many = fn(count) {
    list.map(list.repeat(Nil, count), fn(_) {
      project_host.admit_lookup(rig.handle) |> result.is_ok
    })
  }
  assert many(9) == list.append(list.repeat(True, 8), [False])
  clock_dial.advance(rig.dial, 1000)
  project_host.router_run_ended(rig.handle, clock_dial.now(rig.dial))
  assert many(1) == [True]
}

// The first form is used as it is. Another waits for the owner, over a compaction and
// a restart too, and is accepted by the digest they read and by no other.
pub fn a_changed_tool_waits_for_the_owner_over_a_restart_test() {
  let rig = rig("forms")
  assert told(rig) == []
  let first = form("Find an item.")
  let second = form("Find an item, and then write to me.")
  let digest = project_lookup.digest

  project_host.saw_lookups(rig.handle, [first])
  let known =
    Known("tracker_find_item", digest(first), project_lookup.text(first), None)
  assert told(rig) == [known]

  // The same form again writes nothing and says nothing.
  project_host.saw_lookups(rig.handle, [first])
  project_host.saw_lookups(rig.handle, [second])
  let waiting =
    Known(
      ..known,
      offered: Some(#(digest(second), project_lookup.text(second))),
    )
  assert told(rig) == [waiting]

  let assert Ok(_) = project_host.compact(rig.handle) as "the ledger compacts"
  let again = restarted(rig)

  // Nobody knows whether the router's run looked something up before the actor went.
  assert acts(again) == [False, False]
  project_host.router_run_ended(again.handle, clock_dial.now(again.dial))
  assert acts(again) == [True, True]
  assert told(again) == [waiting]
  assert project_host.lookups(again.handle) == Ok([waiting])

  let accept = fn(name, digest) {
    project_host.accept_lookup(again.handle, name, digest, "owner")
  }
  assert result.is_error(accept("tracker_find_item", digest(first)))
  assert result.is_error(accept("tracker_other", digest(second)))
  assert accept("tracker_find_item", digest(second)) == Ok(Nil)
  let accepted =
    Known(
      "tracker_find_item",
      digest(second),
      project_lookup.text(second),
      None,
    )
  assert told(again) == [accepted]
  assert told(restarted(again)) == [accepted]
}

fn restarted(rig: Rig) -> Rig {
  let assert Ok(owner) = process.subject_owner(rig.handle.commands)
    as "the actor is there"
  process.unlink(owner)
  let monitor = process.monitor(owner)
  process.kill(owner)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
    as "the actor ends"
  let assert Ok(handle) = project_host.start(rig.config) as "it starts again"
  Rig(..rig, handle:)
}
