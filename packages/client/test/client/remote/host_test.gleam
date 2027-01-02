//// The executor's host against a real ledger and a fake workspace plane.
////
//// The host is driven directly with the protocol's own messages, so each test
//// names the rule it proves: a call runs once, an outcome is committed before
//// it is told, a request from a dead runtime is refused by content, and an
//// abort stops the call while a lost connection does not. The fake tool counts
//// its runs, and that count is the number every test of idempotence reads.

import client/evolution/record
import client/evolution/record_test
import client/extension/hooks
import client/internal/ffi_os
import client/internal/ffi_remote
import client/remote/address.{type Address}
import client/remote/host
import client/remote/protocol.{
  type HostMessage, type Key, type Refusal, type RunAnswer,
}
import core/json
import core/msgpack
import gleam/bit_array
import gleam/erlang/atom
import gleam/erlang/node
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option
import gleam/string
import runtime/effects.{type ToolRun}
import sqlight
import storage/exec_ledger
import support/remote_fixtures as fixtures
import tools/fs

type Rig {
  Rig(
    address: Address(HostMessage(String)),
    pid: Pid,
    probe: fixtures.Probe,
    path: String,
  )
}

fn token(n: Int) -> BitArray {
  bit_array.from_string("attach-token-" <> int.to_string(n))
}

fn key_of(run: ToolRun) -> Key {
  protocol.key_of("s1", run)
}

// A host over a new ledger.
fn rig(gate: fixtures.Gate) -> Rig {
  let probe = fixtures.probe(gate)
  let path = fixtures.scratch("host") <> "/ledger.db"
  start_at(
    path,
    probe,
    fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
  )
}

fn start_at(
  path: String,
  probe: fixtures.Probe,
  factory: host.PlaneFactory(String),
) -> Rig {
  start_config(path, probe, fixtures.host_config(path, factory))
}

fn start_config(
  path: String,
  probe: fixtures.Probe,
  config: host.Config(String),
) -> Rig {
  let assert Ok(started) = host.start(config) as "the host starts"
  Rig(address: started.data, pid: started.pid, probe:, path:)
}

// Ends a host without taking the test process with it.
fn stop(rig: Rig) -> Nil {
  process.unlink(rig.pid)
  process.kill(rig.pid)
}

fn attach(
  rig: Rig,
  incarnation: Int,
  attach_token: BitArray,
) -> Result(protocol.Attached(String), Refusal) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Attach(
      version: protocol.version,
      session: "s1",
      workspace: "/work",
      incarnation:,
      token: attach_token,
      owner_port: fixtures.plan_port(),
      reply:,
    ),
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers an attach"
  answer
}

fn send_run(
  rig: Rig,
  run: ToolRun,
  incarnation: Int,
  attach_token: BitArray,
) -> Subject(RunAnswer) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Run(
      key: key_of(run),
      incarnation:,
      token: attach_token,
      run:,
      authority: fixtures.authority(),
      reply:,
    ),
  )
  reply
}

fn heard(reply: Subject(RunAnswer)) -> RunAnswer {
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a run"
  answer
}

fn query(rig: Rig, run: ToolRun) -> Result(protocol.Lookup, Refusal) {
  let reply = process.new_subject()
  address.deliver(rig.address, protocol.Query(key_of(run), reply))
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a query"
  answer
}

fn query_or_fence(
  rig: Rig,
  run: ToolRun,
  incarnation: Int,
) -> Result(protocol.Lookup, Refusal) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.QueryOrFence(key_of(run), incarnation, reply),
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a fence query"
  answer
}

fn close(rig: Rig, incarnation: Int) -> Result(protocol.CloseOutcome, Refusal) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Close(session: "s1", workspace: "/work", incarnation:, reply:),
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a close"
  answer
}

fn running(rig: Rig, call: String) -> Bool {
  fixtures.eventually(fn() { fixtures.run_count(rig.probe, call) == 1 })
}

pub fn a_fresh_run_commits_its_outcome_and_replies_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(protocol.Attached(census: "census-0", ..)) =
    attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)

  // The outcome is in the ledger by the time the reply is.
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  assert query(rig, run)
    == Ok(protocol.Terminal(fixtures.expected_outcome(run)))
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

pub fn a_duplicate_run_while_live_joins_it_and_the_tool_runs_once_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let first = send_run(rig, run, 0, token(1))
  assert running(rig, "call_1")
  assert query(rig, run) == Ok(protocol.Admitted)

  // The second request is the orchestrator's re-send after a reconnect. It
  // becomes a waiter on the live run and starts nothing.
  let second = send_run(rig, run, 0, token(1))
  fixtures.release(rig.probe)
  assert heard(first) == protocol.RunFinished(fixtures.expected_outcome(run))
  assert heard(second) == protocol.RunFinished(fixtures.expected_outcome(run))
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

pub fn a_duplicate_run_after_the_outcome_returns_the_stored_one_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let first = heard(send_run(rig, run, 0, token(1)))

  assert heard(send_run(rig, run, 0, token(1))) == first
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

pub fn a_stale_token_is_refused_after_a_second_attach_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_first) = attach(rig, 0, token(1))
  let assert Ok(_second) = attach(rig, 0, token(2))
  let run = fixtures.tool_run("call_1", 0)

  // The dead runtime's run is refused by content, and nothing ran.
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunRefused(protocol.StaleToken)
  assert fixtures.run_count(rig.probe, "call_1") == 0
  assert query(rig, run) == Ok(protocol.Missing)

  // The plane built for the first attach is kept for the second.
  assert list.length(fixtures.builds(rig.probe)) == 1
  assert heard(send_run(rig, run, 0, token(2)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(rig)
}

pub fn a_stale_incarnation_is_refused_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)

  assert heard(send_run(rig, run, 1, token(1)))
    == protocol.RunRefused(protocol.StaleIncarnation(0))
  assert fixtures.run_count(rig.probe, "call_1") == 0
  stop(rig)
}

pub fn a_run_before_any_attach_is_refused_test() {
  let rig = rig(fixtures.Open)
  let run = fixtures.tool_run("call_1", 0)

  // No scope at all is not a missing plane: only a scope the ledger holds can
  // be attached again, so the refusal is the fence's, and a surface that hears
  // it does not attach.
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunRefused(protocol.NoSuchScope)
  assert query(rig, run) == Ok(protocol.Missing)
  stop(rig)
}

pub fn a_failed_plane_build_leaves_the_scope_open_for_a_retry_test() {
  let probe = fixtures.probe(fixtures.Open)
  let good = fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired)
  let failing_once = fn(spec: host.AttachSpec) {
    case list.length(fixtures.builds(probe)) {
      0 -> {
        process.send(probe.subject, fixtures.Built(owner: spec.owner))
        Error(host.NoPlaneBuilt("no space for the workspace"))
      }
      _ -> good(spec)
    }
  }
  let rig =
    start_at(fixtures.scratch("host") <> "/ledger.db", probe, failing_once)

  assert attach(rig, 0, token(1))
    == Error(protocol.NoPlane("no space for the workspace"))
  let run = fixtures.tool_run("call_1", 0)
  let assert protocol.RunRefused(protocol.NoPlane(..)) =
    heard(send_run(rig, run, 0, token(1)))

  // The retry is a rebind at the same incarnation, and builds the plane.
  let assert Ok(protocol.Attached(census: "census-0", ..)) =
    attach(rig, 0, token(2))
  assert heard(send_run(rig, run, 0, token(2)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(rig)
}

pub fn an_abort_cancels_the_run_and_marks_it_unknown_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)

  // The orchestrator's effect process sends the run and waits; abort is its
  // death with reason `kill`.
  let caller =
    process.spawn_unlinked(fn() {
      let _reply = send_run(rig, run, 0, token(1))
      process.sleep_forever()
    })
  assert running(rig, "call_1")
  let assert [#(tool, _call)] = fixtures.runs(rig.probe)
  process.kill(caller)

  assert fixtures.eventually(fn() { query(rig, run) == Ok(protocol.Unknown) })
  assert fixtures.eventually(fn() { !process.is_alive(tool) })

  // A later request for the key never starts it again.
  assert heard(send_run(rig, run, 0, token(1))) == protocol.RunLost
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

pub fn a_call_with_another_waiter_survives_one_waiter_dying_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let doomed =
    process.spawn_unlinked(fn() {
      let _reply = send_run(rig, run, 0, token(1))
      process.sleep_forever()
    })
  assert running(rig, "call_1")
  let survivor = send_run(rig, run, 0, token(1))
  process.kill(doomed)

  // One abort does not stop a call another process still waits for.
  process.sleep(50)
  assert query(rig, run) == Ok(protocol.Admitted)
  fixtures.release(rig.probe)
  assert heard(survivor) == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(rig)
}

pub fn only_noconnection_leaves_a_call_running_test() {
  let noconnection = atom.to_dynamic(atom.create("noconnection"))
  assert !host.cancels_run(process.Abnormal(noconnection))

  // Every other way a caller can end is an abort, including a clean exit
  // before the answer and a crash.
  assert host.cancels_run(process.Killed)
  assert host.cancels_run(process.Normal)
  assert host.cancels_run(
    process.Abnormal(atom.to_dynamic(atom.create("noproc"))),
  )
}

pub fn closing_with_a_live_run_marks_it_unknown_and_reports_the_plane_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let waiting = send_run(rig, run, 0, token(1))
  assert running(rig, "call_1")
  let assert [#(tool, _call)] = fixtures.runs(rig.probe)

  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert heard(waiting) == protocol.RunLost
  assert query(rig, run) == Ok(protocol.Unknown)
  assert fixtures.eventually(fn() { !process.is_alive(tool) })
  assert fixtures.closes(rig.probe) == 1

  // A closed scope admits nothing.
  let other = fixtures.tool_run("call_2", 1)
  let assert protocol.RunRefused(_) = heard(send_run(rig, other, 0, token(1)))
  stop(rig)
}

fn detach(rig: Rig, incarnation: Int, attach_token: BitArray) -> Int {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Detach(session: "s1", incarnation:, token: attach_token, reply:),
  )
  let assert Ok(running) = process.receive(reply, 5000)
    as "the host answers a detach"
  running
}

// A daemon that is restarting detaches, then tears its runtime down: the
// waiter is killed and the scope is asked to close. Neither may end the call.
pub fn a_detached_call_outlives_its_waiter_and_the_close_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let caller =
    process.spawn_unlinked(fn() {
      let _reply = send_run(rig, run, 0, token(1))
      process.sleep_forever()
    })
  assert running(rig, "call_1")
  assert detach(rig, 0, token(1)) == 1
  process.kill(caller)
  assert close(rig, 0) == Error(protocol.Detached(1))
  assert query(rig, run) == Ok(protocol.Admitted)
  assert fixtures.closes(rig.probe) == 0

  // The next daemon rebinds the scope and is handed the result of the one run.
  let assert Ok(_attached) = attach(rig, 0, token(2))
  let waiting = send_run(rig, run, 0, token(2))
  fixtures.release(rig.probe)
  assert heard(waiting) == protocol.RunFinished(fixtures.expected_outcome(run))
  assert fixtures.run_count(rig.probe, "call_1") == 1

  // The attach took the detach back, so a close is an ordinary close again.
  assert close(rig, 0) == Ok(protocol.AllRetired)
  stop(rig)
}

pub fn detaching_an_idle_or_superseded_scope_changes_nothing_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert detach(rig, 0, token(1)) == 0

  // A dead runtime's late detach must not pin a scope a newer one holds.
  let assert Ok(_rebound) = attach(rig, 0, token(2))
  let run = fixtures.tool_run("call_1", 0)
  let _waiting = send_run(rig, run, 0, token(2))
  assert running(rig, "call_1")
  assert detach(rig, 0, token(1)) == 0
  assert close(rig, 0) == Ok(protocol.AllRetired)
  stop(rig)
}

pub fn reopening_after_a_clean_close_builds_a_new_plane_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(protocol.Attached(census: "census-0", ..)) =
    attach(rig, 0, token(1))
  assert close(rig, 0) == Ok(protocol.AllRetired)

  // The old incarnation can never attach again; the next one reopens the scope
  // and gets a plane of its own.
  assert attach(rig, 0, token(2)) == Error(protocol.StaleIncarnation(0))
  let assert Ok(protocol.Attached(census: "census-1", ..)) =
    attach(rig, 1, token(3))
  assert list.length(fixtures.builds(rig.probe)) == 2
  let run = fixtures.tool_run("call_1", 0)
  assert heard(send_run(rig, run, 1, token(3)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(rig)
}

pub fn a_repeated_close_answers_the_stored_outcome_without_closing_again_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert fixtures.closes(rig.probe) == 1

  // The orchestrator asks again when the reply was lost. The scope is closed,
  // so the answer is what the ledger stored and the plane is not asked twice.
  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert fixtures.closes(rig.probe) == 1

  // A repeat names the incarnation it closed, so a request from another one is
  // still refused and never learns this scope's outcome.
  assert close(rig, 1) == Error(protocol.StaleIncarnation(0))
  stop(rig)
}

pub fn a_repeated_close_after_a_restart_still_answers_what_was_stored_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let unclean =
    fixtures.factory(probe, fixtures.AsksNothing, protocol.UnknownCleanup(2))
  let rig = start_at(path, probe, unclean)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert close(rig, 0) == Ok(protocol.UnknownCleanup(2))
  stop(rig)
  process.sleep(50)

  // The row, not the host's memory, is the evidence, so a new host over the
  // same ledger gives the same answer, and still grants no successor.
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )
  assert close(restarted, 0) == Ok(protocol.UnknownCleanup(2))
  assert fixtures.closes(probe) == 0
  assert attach(restarted, 1, token(2)) == Error(protocol.UncleanClose(2))
  stop(restarted)
}

pub fn an_unclean_close_gets_no_successor_test() {
  let probe = fixtures.probe(fixtures.Open)
  let rig =
    start_at(
      fixtures.scratch("host") <> "/ledger.db",
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.UnknownCleanup(2)),
    )
  let assert Ok(_attached) = attach(rig, 0, token(1))

  // The plane could not prove two children gone, so the scope stays unclean.
  assert close(rig, 0) == Ok(protocol.UnknownCleanup(2))
  assert attach(rig, 1, token(2)) == Error(protocol.UncleanClose(2))
  stop(rig)
}

pub fn a_host_restart_turns_a_live_call_into_unknown_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let _waiting = send_run(rig, run, 0, token(1))
  assert running(rig, "call_1")
  stop(rig)
  process.sleep(50)

  // A new host over the same ledger is a new VM as far as the ledger knows.
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      rig.path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )
  assert query(restarted, run) == Ok(protocol.Unknown)

  // The attach is a rebind that rebuilds the plane, and lists the lost call.
  let assert Ok(protocol.Attached(unacked:, ..)) =
    attach(restarted, 0, token(2))
  assert unacked
    == protocol.Unacked(terminal: [], unknown: [key_of(run)], executions: [])
  assert heard(send_run(restarted, run, 0, token(2))) == protocol.RunLost
  assert fixtures.run_count(probe, "call_1") == 0
  stop(restarted)
}

pub fn an_oversized_outcome_is_replaced_by_a_failure_that_fits_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let config =
    host.Config(
      ..fixtures.host_config(
        path,
        fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
      ),
      max_result_bytes: 150,
    )
  let rig = start_config(path, probe, config)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)

  let assert protocol.RunFinished(effects.ToolFailed(reason:)) =
    heard(send_run(rig, run, 0, token(1)))
  assert reason != ""
  assert query(rig, run) == Ok(protocol.Terminal(effects.ToolFailed(reason:)))
  stop(rig)
}

pub fn an_ack_retires_the_row_and_a_listing_reports_what_waits_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let _answer = heard(send_run(rig, run, 0, token(1)))

  let listed = fn() {
    let reply = process.new_subject()
    address.deliver(rig.address, protocol.ListUnacked("s1", reply))
    let assert Ok(answer) = process.receive(reply, 5000)
      as "the host answers a listing"
    answer
  }
  assert listed()
    == Ok(
      protocol.Unacked(terminal: [key_of(run)], unknown: [], executions: []),
    )

  // The acknowledgement is a cast, so the row goes when the host gets to it. A
  // tombstone keeps the key taken, and the ledger answers it as lost.
  address.deliver(rig.address, protocol.Ack(key_of(run)))
  assert fixtures.eventually(fn() { query(rig, run) == Ok(protocol.Unknown) })
  assert listed()
    == Ok(protocol.Unacked(terminal: [], unknown: [], executions: []))
  stop(rig)
}

pub fn a_fence_before_a_stale_run_stops_the_run_from_starting_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)

  // Recovery asked first and found no row, so it stored "did not start".
  assert query_or_fence(rig, run, 0) == Ok(protocol.Fenced)
  let did_not_run = effects.ToolFailed(reason: protocol.did_not_run_text)
  assert query(rig, run) == Ok(protocol.Terminal(did_not_run))

  // The dead runtime's `Run` arrives with the current token. The key is taken,
  // so it is told what the fence stored and the tool never starts.
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(did_not_run)
  assert fixtures.run_count(rig.probe, "call_1") == 0
  assert fixtures.runs(rig.probe) == []
  stop(rig)
}

pub fn a_fence_after_a_stale_run_finds_it_live_and_waits_for_it_test() {
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let stale = send_run(rig, run, 0, token(1))
  assert running(rig, "call_1")

  // Recovery arrives second: the call is live, and nothing is written.
  assert query_or_fence(rig, run, 0) == Ok(protocol.Admitted)
  fixtures.release(rig.probe)
  assert heard(stale) == protocol.RunFinished(fixtures.expected_outcome(run))
  assert query_or_fence(rig, run, 0)
    == Ok(protocol.Terminal(fixtures.expected_outcome(run)))
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

pub fn a_second_fence_reports_the_stored_did_not_run_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  assert query_or_fence(rig, run, 0) == Ok(protocol.Fenced)

  // Recovery that repeats after another restart reads the row the first one
  // wrote, so the answer does not change and no second row appears.
  assert query_or_fence(rig, run, 0)
    == Ok(
      protocol.Terminal(effects.ToolFailed(reason: protocol.did_not_run_text)),
    )
  stop(rig)
}

pub fn a_fence_from_the_wrong_incarnation_or_no_scope_is_refused_test() {
  let rig = rig(fixtures.Open)
  let run = fixtures.tool_run("call_1", 0)
  assert query_or_fence(rig, run, 0) == Error(protocol.NoSuchScope)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert query_or_fence(rig, run, 1) == Error(protocol.StaleIncarnation(0))

  // Nothing was written, so the key is still free for a real run.
  assert query(rig, run) == Ok(protocol.Missing)
  stop(rig)
}

pub fn an_attach_from_another_protocol_version_is_refused_test() {
  let rig = rig(fixtures.Open)
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Attach(
      version: protocol.version + 1,
      session: "s1",
      workspace: "/work",
      incarnation: 0,
      token: token(1),
      owner_port: fixtures.plan_port(),
      reply:,
    ),
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a skewed attach"
  assert answer == Error(protocol.VersionMismatch(supported: protocol.version))

  // Nothing was built or bound, so a correct attach still creates the scope.
  assert fixtures.builds(rig.probe) == []
  let assert Ok(_attached) = attach(rig, 0, token(1))
  stop(rig)
}

pub fn a_version_2_attach_is_refused_and_the_host_stays_up_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let text =
    "remote_test_host_v2_" <> int.to_string(ffi_os.unique_positive_integer())
  let rig =
    start_config(
      path,
      probe,
      host.Config(
        ..fixtures.host_config(
          path,
          fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
        ),
        name: ffi_remote.fixed_name(text),
      ),
    )
  let reply: Subject(Result(protocol.Attached(String), Refusal)) =
    process.new_subject()

  // Version 2's `Attach` as its build sends it, built by hand: the record tag
  // and its seven fields, a term this build's constructors know nothing about.
  // Its shape is the one this build's `Attach` keeps, so the host matches it,
  // reads the version and refuses by value.
  let version_2 = #(
    atom.create("attach"),
    2,
    "s1",
    "/work",
    0,
    token(1),
    fixtures.plan_port(),
    reply,
  )
  ffi_remote.send(
    to: node.self(),
    name: ffi_remote.fixed_name(text),
    message: version_2,
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a version 2 attach"
  assert answer == Error(protocol.VersionMismatch(supported: protocol.version))
  assert process.is_alive(rig.pid)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  stop(rig)
}

pub fn a_version_3_attach_is_refused_and_the_host_stays_up_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let text =
    "remote_test_host_v3_" <> int.to_string(ffi_os.unique_positive_integer())
  let rig =
    start_config(
      path,
      probe,
      host.Config(
        ..fixtures.host_config(
          path,
          fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
        ),
        name: ffi_remote.fixed_name(text),
      ),
    )
  let reply: Subject(Result(protocol.Attached(String), Refusal)) =
    process.new_subject()

  // The step to version 4 added a refusal and a census member and kept `Attach`'s
  // shape, so an executor of the previous release is refused by value.
  //
  // Version 3's `Attach` as its build sends it, built by hand: the record tag
  // and its seven fields, a term this build's constructors know nothing about.
  // Its shape is the one this build's `Attach` keeps, so the host matches it,
  // reads the version and refuses by value.
  let version_3 = #(
    atom.create("attach"),
    3,
    "s1",
    "/work",
    0,
    token(1),
    fixtures.plan_port(),
    reply,
  )
  ffi_remote.send(
    to: node.self(),
    name: ffi_remote.fixed_name(text),
    message: version_3,
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a version 3 attach"
  assert answer == Error(protocol.VersionMismatch(supported: protocol.version))
  assert process.is_alive(rig.pid)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  stop(rig)
}

pub fn a_fresh_result_is_answered_as_the_tool_returned_it_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("duplicate-keys", 0)

  // The outcome's stored bytes would not parse back. A fresh result is
  // answered from the value the tool returned, so the caller gets exactly that
  // value and never a refusal saying the stored bytes are damaged.
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(fixtures.duplicate_key_outcome(run))
  stop(rig)
}

pub fn the_result_reservation_covers_the_largest_file_read_test() {
  // A maximum-size image inflates by a third under base64, and the result is
  // wrapped in JSON on top, so twice the read limit is the reservation.
  assert host.default_max_result_bytes >= 2 * fs.max_read_bytes
}

fn attach_as(
  rig: Rig,
  session: String,
  attach_token: BitArray,
) -> Subject(Result(protocol.Attached(String), Refusal)) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Attach(
      version: protocol.version,
      session:,
      workspace: "/work",
      incarnation: 0,
      token: attach_token,
      owner_port: fixtures.plan_port(),
      reply:,
    ),
  )
  reply
}

fn run_as(rig: Rig, session: String, run: ToolRun) -> Subject(RunAnswer) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Run(
      key: protocol.key_of(session, run),
      incarnation: 0,
      token: token(1),
      run:,
      authority: fixtures.authority(),
      reply:,
    ),
  )
  reply
}

pub fn a_slow_build_for_one_session_does_not_delay_another_test() {
  let rig = rig(fixtures.Open)
  fixtures.hold_build(rig.probe, "slow")

  // The slow session's attach is accepted and its build is parked in the
  // factory, so the host has no answer for it yet.
  let slow = attach_as(rig, "slow", token(1))
  assert fixtures.eventually(fn() {
    list.length(fixtures.builds(rig.probe)) == 1
  })
  assert process.receive(slow, 100) == Error(Nil)

  // Another session attaches and runs a tool while that build is in flight.
  let quick = attach_as(rig, "quick", token(1))
  let assert Ok(Ok(protocol.Attached(census: "census-0", ..))) =
    process.receive(quick, 2000)
  let run = fixtures.tool_run("call_1", 0)
  assert heard(run_as(rig, "quick", run))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  assert process.receive(slow, 100) == Error(Nil)

  // The held build lands and its attach is answered.
  fixtures.release_build(rig.probe, "slow")
  let assert Ok(Ok(protocol.Attached(census: "census-0", ..))) =
    process.receive(slow, 2000)
  stop(rig)
}

pub fn a_session_that_is_building_refuses_attach_run_and_close_test() {
  let rig = rig(fixtures.Open)
  fixtures.hold_build(rig.probe, "s1")
  let first = attach_as(rig, "s1", token(1))
  assert fixtures.eventually(fn() {
    list.length(fixtures.builds(rig.probe)) == 1
  })

  // A second attach is refused, not queued, and it did not replace the token
  // the first attach is waiting on.
  assert process.receive(attach_as(rig, "s1", token(2)), 2000)
    == Ok(Error(protocol.PlaneBuilding))
  let run = fixtures.tool_run("call_1", 0)
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunRefused(protocol.PlaneBuilding)
  assert close(rig, 0) == Error(protocol.PlaneBuilding)
  assert fixtures.run_count(rig.probe, "call_1") == 0

  fixtures.release_build(rig.probe, "s1")
  let assert Ok(Ok(_attached)) = process.receive(first, 2000)
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  assert list.length(fixtures.builds(rig.probe)) == 1
  stop(rig)
}

pub fn a_build_that_fails_is_reported_and_retried_by_the_next_attach_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let attempts = process.new_subject()
  let rig =
    start_at(path, probe, fn(spec: host.AttachSpec) {
      process.send(attempts, spec.incarnation)
      Error(host.NoPlaneBuilt("no checkout here"))
    })
  assert attach(rig, 0, token(1)) == Error(protocol.NoPlane("no checkout here"))

  // The scope stayed open without a plane, so the retry builds again at the
  // same incarnation instead of finding a closed scope.
  assert attach(rig, 0, token(2)) == Error(protocol.NoPlane("no checkout here"))
  assert process.receive(attempts, 100) == Ok(0)
  assert process.receive(attempts, 100) == Ok(0)
  stop(rig)
}

pub fn a_plane_the_ledger_no_longer_explains_is_closed_before_a_new_one_is_built_test() {
  // Scope rows are never deleted, so this is a ledger changed outside the host.
  // The host holds a plane for the scope while the ledger says the scope is new.
  let rig = rig(fixtures.Open)
  let assert Ok(protocol.Attached(census: "census-0", ..)) =
    attach(rig, 0, token(1))
  assert fixtures.closes(rig.probe) == 0
  let assert Ok(connection) = sqlight.open(rig.path)
    as "the tamper connection opens"
  let assert Ok(Nil) =
    sqlight.exec("DELETE FROM scope WHERE session = 's1';", on: connection)
    as "the scope row is removed"
  let assert Ok(Nil) = sqlight.close(connection)
    as "the tamper connection closes"

  let assert Ok(protocol.Attached(census: "census-0", ..)) =
    attach(rig, 0, token(2))

  // The first plane was retired and the second was built beside nothing.
  assert fixtures.closes(rig.probe) == 1
  assert list.length(fixtures.builds(rig.probe)) == 2
  stop(rig)
}

pub fn a_restarted_host_answers_a_key_it_holds_a_row_for_before_it_refuses_the_plane_test() {
  // The call started, then the executor restarted. The effect process sends the
  // same `Run` again before anything attaches. The ledger says the call may have
  // run, and the answer must say so, not that there is no workspace.
  let rig = rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let lost = fixtures.tool_run("call_1", 0)
  let _waiting = send_run(rig, lost, 0, token(1))
  assert running(rig, "call_1")
  stop(rig)
  process.sleep(50)
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      rig.path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )

  assert heard(send_run(restarted, lost, 0, token(1))) == protocol.RunLost

  // A key the ledger has no row for never started, so the plane is what is
  // missing.
  let fresh = fixtures.tool_run("call_2", 1)
  let assert protocol.RunRefused(protocol.NoPlane(_)) =
    heard(send_run(restarted, fresh, 0, token(1)))
  assert fixtures.run_count(probe, "call_1") == 0
  assert fixtures.run_count(probe, "call_2") == 0
  stop(restarted)
}

pub fn a_restarted_host_judges_the_fence_before_it_refuses_the_plane_test() {
  // `NoPlane` tells a surface to attach again under its own token, so only the
  // scope's current runtime may hear it. A dead runtime hears the fence's
  // verdict instead.
  let rig = rig(fixtures.Open)
  let assert Ok(_first) = attach(rig, 0, token(1))
  let assert Ok(_second) = attach(rig, 0, token(2))
  stop(rig)
  process.sleep(50)
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      rig.path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )
  let call = fixtures.tool_run("call_1", 0)

  let assert protocol.RunRefused(protocol.StaleToken) =
    heard(send_run(restarted, call, 0, token(1)))
  let assert protocol.RunRefused(protocol.StaleIncarnation(_)) =
    heard(send_run(restarted, call, 3, token(2)))
  let assert protocol.RunRefused(protocol.NoPlane(_)) =
    heard(send_run(restarted, call, 0, token(2)))
  assert fixtures.run_count(probe, "call_1") == 0
  stop(restarted)
}

pub fn a_dead_runtime_hears_the_fence_and_not_the_build_while_a_plane_builds_test() {
  // The current runtime's attach is building the plane after a restart. A
  // request from the current runtime is told the build is under way, which sends
  // it to attach again. A request from a dead runtime is refused by the fence,
  // because the same attach, repeated by it with its own token, would take the
  // scope from the current runtime when the build landed.
  let rig = rig(fixtures.Open)
  let assert Ok(_first) = attach(rig, 0, token(1))
  let assert Ok(_second) = attach(rig, 0, token(2))
  stop(rig)
  process.sleep(50)
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      rig.path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )
  fixtures.hold_build(probe, "s1")
  let building = attach_as(restarted, "s1", token(2))
  assert fixtures.eventually(fn() { list.length(fixtures.builds(probe)) == 1 })
  let call = fixtures.tool_run("call_1", 0)

  assert heard(send_run(restarted, call, 0, token(2)))
    == protocol.RunRefused(protocol.PlaneBuilding)
  assert heard(send_run(restarted, call, 0, token(1)))
    == protocol.RunRefused(protocol.StaleToken)
  assert fixtures.run_count(probe, "call_1") == 0

  fixtures.release_build(probe, "s1")
  let assert Ok(Ok(_attached)) = process.receive(building, 2000)
  assert heard(send_run(restarted, call, 0, token(2)))
    == protocol.RunFinished(fixtures.expected_outcome(call))
  stop(restarted)
}

pub fn a_restarted_host_answers_a_stored_outcome_without_a_plane_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(rig)
  process.sleep(50)
  let probe = fixtures.probe(fixtures.Open)
  let restarted =
    start_at(
      rig.path,
      probe,
      fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
    )

  assert heard(send_run(restarted, run, 0, token(1)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  stop(restarted)
}

pub fn a_late_run_for_a_fenced_and_acknowledged_key_never_starts_test() {
  // The runtime restarted inside one open, so the attach token is unchanged.
  // Recovery fenced the key and the model was told it did not run. The
  // reconciler then acknowledged the key, and only after that did the dead
  // runtime's delayed `Run` for it arrive. The acknowledgement must not make the
  // key startable again.
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  assert query_or_fence(rig, run, 0) == Ok(protocol.Fenced)
  address.deliver(rig.address, protocol.Ack(key_of(run)))

  // The query is sent after the acknowledgement by the same process, so the
  // host has handled the acknowledgement when it answers.
  assert query(rig, run) == Ok(protocol.Unknown)
  assert heard(send_run(rig, run, 0, token(1))) == protocol.RunLost
  assert fixtures.run_count(rig.probe, "call_1") == 0
  stop(rig)
}

pub fn a_late_run_for_an_acknowledged_result_does_not_run_it_again_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  assert heard(send_run(rig, run, 0, token(1)))
    == protocol.RunFinished(fixtures.expected_outcome(run))
  address.deliver(rig.address, protocol.Ack(key_of(run)))
  assert query(rig, run) == Ok(protocol.Unknown)

  assert heard(send_run(rig, run, 0, token(1))) == protocol.RunLost
  assert fixtures.run_count(rig.probe, "call_1") == 1
  stop(rig)
}

// --- the host's own report ---------------------------------------------------

fn reporting_rig(
  gate: fixtures.Gate,
  close_outcome: protocol.CloseOutcome,
) -> #(Rig, fn(Int) -> Result(host.Snapshot(String), Nil)) {
  let probe = fixtures.probe(gate)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let config =
    fixtures.host_config(
      path,
      fixtures.factory(probe, fixtures.AsksNothing, close_outcome),
    )
  let assert Ok(started) = host.start_reporting(config)
    as "the reporting host starts"
  let rig = Rig(address: started.data.address, pid: started.pid, probe:, path:)
  #(rig, started.data.summarize)
}

pub fn a_host_with_no_attach_reports_an_empty_ledger_and_no_census_test() {
  let #(rig, summarize) = reporting_rig(fixtures.Open, protocol.AllRetired)
  let assert Ok(snapshot) = summarize(2000)
  assert snapshot.census == option.None
  assert snapshot.ledger
    == exec_ledger.Summary(
      scopes: exec_ledger.ScopeCounts(
        open: 0,
        closing: 0,
        closed_clean: 0,
        closed_unknown: 0,
      ),
      unclean: [],
      bytes: 0,
      unacknowledged: 0,
      trees: exec_ledger.TreeCounts(
        creating: 0,
        present: 0,
        kept: 0,
        removing: 0,
        removed: 0,
      ),
    )
  stop(rig)
}

pub fn an_attach_and_a_result_show_in_the_report_test() {
  let #(rig, summarize) = reporting_rig(fixtures.Open, protocol.AllRetired)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let run = fixtures.tool_run("call_1", 0)
  let _answer = heard(send_run(rig, run, 0, token(1)))

  // The scope is open, the census is the one the attach carried, and the
  // result nobody acknowledged holds bytes and counts as waiting.
  let assert Ok(snapshot) = summarize(2000)
  assert snapshot.census == option.Some("census-0")
  assert snapshot.ledger.scopes.open == 1
  assert snapshot.ledger.unacknowledged == 1
  assert snapshot.ledger.bytes > 0
  assert snapshot.ledger.unclean == []
  stop(rig)
}

pub fn an_unclean_close_shows_as_a_blocking_scope_test() {
  let #(rig, summarize) =
    reporting_rig(fixtures.Open, protocol.UnknownCleanup(2))
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert close(rig, 0) == Ok(protocol.UnknownCleanup(2))

  let assert Ok(snapshot) = summarize(2000)
  assert snapshot.ledger.scopes.closed_unknown == 1
  assert snapshot.ledger.scopes.open == 0
  assert snapshot.ledger.unclean
    == [
      exec_ledger.UncleanScope(
        session: "s1",
        state: exec_ledger.Closed(exec_ledger.UnknownCleanup(2)),
      ),
    ]
  stop(rig)
}

pub fn a_host_that_is_gone_does_not_answer_the_report_test() {
  let #(rig, summarize) = reporting_rig(fixtures.Open, protocol.AllRetired)
  stop(rig)
  assert fixtures.eventually(fn() { !process.is_alive(rig.pid) })
  assert summarize(200) == Error(Nil)
}

pub fn a_version_4_attach_is_refused_and_the_host_stays_up_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let text =
    "remote_test_host_v4_" <> int.to_string(ffi_os.unique_positive_integer())
  let rig =
    start_config(
      path,
      probe,
      host.Config(
        ..fixtures.host_config(
          path,
          fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
        ),
        name: ffi_remote.fixed_name(text),
      ),
    )
  let reply: Subject(Result(protocol.Attached(String), Refusal)) =
    process.new_subject()

  // The step to version 5 added the evolution messages and a census field and
  // kept `Attach`'s shape, so an executor of the previous release is refused by
  // value. Version 4's `Attach` as its build sends it, built by hand.
  let version_4 = #(
    atom.create("attach"),
    4,
    "s1",
    "/work",
    0,
    token(1),
    fixtures.plan_port(),
    reply,
  )
  ffi_remote.send(
    to: node.self(),
    name: ffi_remote.fixed_name(text),
    message: version_4,
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a version 4 attach"
  assert answer == Error(protocol.VersionMismatch(supported: protocol.version))
  assert protocol.version == 11
  assert process.is_alive(rig.pid)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  stop(rig)
}

pub fn a_version_5_attach_is_refused_and_the_host_stays_up_test() {
  let probe = fixtures.probe(fixtures.Open)
  let path = fixtures.scratch("host") <> "/ledger.db"
  let text =
    "remote_test_host_v5_" <> int.to_string(ffi_os.unique_positive_integer())
  let rig =
    start_config(
      path,
      probe,
      host.Config(
        ..fixtures.host_config(
          path,
          fixtures.factory(probe, fixtures.AsksNothing, protocol.AllRetired),
        ),
        name: ffi_remote.fixed_name(text),
      ),
    )
  let reply: Subject(Result(protocol.Attached(String), Refusal)) =
    process.new_subject()

  // The step to version 6 added the state messages and a census field and kept
  // `Attach`'s shape, so an executor of the previous release is refused by
  // value. Version 5's `Attach` as its build sends it, built by hand.
  let version_5 = #(
    atom.create("attach"),
    5,
    "s1",
    "/work",
    0,
    token(1),
    fixtures.plan_port(),
    reply,
  )
  ffi_remote.send(
    to: node.self(),
    name: ffi_remote.fixed_name(text),
    message: version_5,
  )
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a version 5 attach"
  assert answer == Error(protocol.VersionMismatch(supported: protocol.version))
  assert protocol.version == 11
  assert process.is_alive(rig.pid)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  stop(rig)
}

// --- evolution messages ---------------------------------------------------------

// What a sender of an evolution message heard. `Answered` is any success;
// `HookGone` is the one way a hook, which carries no refusal, hears that its
// scope cannot be asked.
type Heard {
  Answered
  Refused(refusal: Refusal)
  HookGone
}

// A request sent and its answer still to be read. The name says which message
// it was, so a failed comparison names the arm.
type Pending {
  Pending(name: String, hear: fn() -> Heard)
}

fn evolving_rig(gate: fixtures.Gate) -> Rig {
  let probe = fixtures.probe(gate)
  let path = fixtures.scratch("host") <> "/ledger.db"
  start_at(path, probe, fixtures.evolving_factory(probe))
}

fn hear_result(reply: Subject(Result(a, Refusal))) -> Heard {
  case process.receive(reply, 5000) {
    Ok(Ok(_answer)) -> Answered
    Ok(Error(refusal)) -> Refused(refusal)
    Error(Nil) -> Refused(protocol.Unreachable("no answer in five seconds"))
  }
}

fn hear_run(reply: Subject(RunAnswer)) -> Heard {
  case process.receive(reply, 5000) {
    Ok(protocol.RunFinished(_outcome)) -> Answered
    Ok(protocol.RunRefused(refusal:)) -> Refused(refusal)
    Ok(protocol.RunLost) -> Refused(protocol.ExecutorFault("the run was lost"))
    Error(Nil) -> Refused(protocol.Unreachable("no answer in five seconds"))
  }
}

fn hear_execution(reply: Subject(protocol.ExecutionAnswer)) -> Heard {
  case process.receive(reply, 5000) {
    Ok(protocol.ExecutionFinished(_value)) -> Answered
    Ok(protocol.ExecutionRefused(refusal:)) -> Refused(refusal)
    Ok(protocol.ExecutionLost) ->
      Refused(protocol.ExecutorFault("the check was lost"))
    Error(Nil) -> Refused(protocol.Unreachable("no answer in five seconds"))
  }
}

fn hear_hook(
  reply: Subject(Result(msgpack.MsgPackValue, hooks.HookFailure)),
) -> Heard {
  case process.receive(reply, 5000) {
    Ok(Ok(_value)) -> Answered
    Ok(Error(hooks.Gone)) -> HookGone
    Ok(Error(_failure)) | Error(Nil) ->
      Refused(protocol.Unreachable("an unexpected hook answer"))
  }
}

fn selection() -> record.Selection {
  let candidate = record_test.candidate()
  record.Selection(
    candidate.id,
    record.evidence_placeholder(),
    candidate.scope,
    candidate.name,
    1,
  )
}

// Sends each of the eight evolution messages for session `s1` under the given
// fence and returns one `Pending` for each. The keyed pair is sent under the
// steps `check` and `tool`, so a test can ask the ledger about each.
fn send_evolution(
  rig: Rig,
  incarnation: Int,
  attach_token: BitArray,
) -> List(Pending) {
  let candidate = record_test.candidate()
  let handle = fixtures.evolution_handle()
  let snapshot = process.new_subject()
  let evaluate = process.new_subject()
  let stage = process.new_subject()
  let run = process.new_subject()
  let hook = process.new_subject()
  let transition = process.new_subject()
  let retire = process.new_subject()
  let inventory = process.new_subject()
  address.deliver(
    rig.address,
    protocol.EvolutionSnapshot(
      incarnation:,
      token: attach_token,
      coordinates: fixtures.evolution_coordinates("s1", "snapshot"),
      directory: "extension",
      reply: snapshot,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionEvaluate(
      incarnation:,
      token: attach_token,
      coordinates: fixtures.evolution_coordinates("s1", "check"),
      candidate:,
      reply: evaluate,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionStage(
      session: "s1",
      incarnation:,
      token: attach_token,
      selection: selection(),
      candidate:,
      reply: stage,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionRun(
      incarnation:,
      token: attach_token,
      coordinates: fixtures.evolution_coordinates("s1", "tool"),
      target: protocol.Promoted(handle:, tool: "evolution_echo"),
      args: json.Object([]),
      reply: run,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionHook(
      session: "s1",
      incarnation:,
      token: attach_token,
      handle:,
      event: "tool_call",
      payload: msgpack.NilValue,
      within_ms: 1000,
      reply: hook,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionTransition(
      session: "s1",
      incarnation:,
      token: attach_token,
      step: protocol.Publish(handle:, successor: handle),
      reply: transition,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionRetire(
      session: "s1",
      incarnation:,
      token: attach_token,
      handle:,
      reply: retire,
    ),
  )
  address.deliver(
    rig.address,
    protocol.EvolutionInventory(
      session: "s1",
      incarnation:,
      handle:,
      reply: inventory,
    ),
  )
  [
    Pending("snapshot", fn() { hear_result(snapshot) }),
    Pending("evaluate", fn() { hear_execution(evaluate) }),
    Pending("stage", fn() { hear_result(stage) }),
    Pending("run", fn() { hear_run(run) }),
    Pending("hook", fn() { hear_hook(hook) }),
    Pending("transition", fn() { hear_result(transition) }),
    Pending("retire", fn() { hear_result(retire) }),
    Pending("inventory", fn() { hear_result(inventory) }),
  ]
}

fn heard_all(pending: List(Pending)) -> List(#(String, Heard)) {
  list.map(pending, fn(entry) { #(entry.name, entry.hear()) })
}

// What every arm should have heard when its fence refused with `refusal`: the
// refusal, except that a hook hears `Gone`.
fn all_refused(refusal: Refusal) -> List(#(String, Heard)) {
  [
    #("snapshot", Refused(refusal)),
    #("evaluate", Refused(refusal)),
    #("stage", Refused(refusal)),
    #("run", Refused(refusal)),
    #("hook", HookGone),
    #("transition", Refused(refusal)),
    #("retire", Refused(refusal)),
    #("inventory", Refused(refusal)),
  ]
}

fn no_evolution_text() -> String {
  "the scope's workspace plane has no evolution machine"
}

pub fn a_plane_without_evolution_refuses_every_evolution_message_test() {
  let rig = rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))

  // The fence passes, so the only thing left to refuse is the plane.
  assert heard_all(send_evolution(rig, 0, token(1)))
    == all_refused(protocol.NoEvolution(no_evolution_text()))
  assert fixtures.runs(rig.probe) == []

  // The fence passed and the plane was refused, so the keyed pair is the path
  // most worth proving wrote no row.
  assert lookup(rig, fixtures.evolution_coordinates("s1", "check").key)
    == Ok(protocol.Missing)
  assert lookup(rig, fixtures.evolution_coordinates("s1", "tool").key)
    == Ok(protocol.Missing)
  stop(rig)
}

pub fn evolution_messages_from_a_stale_token_are_refused_before_the_plane_is_asked_test() {
  let rig = evolving_rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let assert Ok(_rebound) = attach(rig, 0, token(2))

  // The first runtime's messages arrive late. Each changes something, so each
  // is refused by the token. The inventory is the one that does not: it reads,
  // it carries no token, and a read of a scope at the right incarnation is true
  // whichever runtime asks.
  let heard = heard_all(send_evolution(rig, 0, token(1)))
  assert heard
    == list.map(all_refused(protocol.StaleToken), fn(entry) {
      case entry.0 {
        "inventory" -> #("inventory", Answered)
        _ -> entry
      }
    })

  // The plane reached only the inventory, and the refused keyed calls wrote no
  // row.
  assert fixtures.runs(rig.probe) |> list.map(fn(entry) { entry.1 })
    == ["evolution:serve:inventory"]
  assert lookup(rig, fixtures.evolution_coordinates("s1", "check").key)
    == Ok(protocol.Missing)
  assert lookup(rig, fixtures.evolution_coordinates("s1", "tool").key)
    == Ok(protocol.Missing)
  stop(rig)
}

pub fn evolution_messages_from_a_stale_incarnation_are_refused_test() {
  let rig = evolving_rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))

  // Even a read is held to the scope's incarnation.
  assert heard_all(send_evolution(rig, 1, token(1)))
    == all_refused(protocol.StaleIncarnation(0))
  assert fixtures.runs(rig.probe) == []
  stop(rig)
}

pub fn evolution_messages_for_a_scope_that_is_not_open_are_refused_test() {
  let rig = evolving_rig(fixtures.Open)

  // No attach has created the scope.
  assert heard_all(send_evolution(rig, 0, token(1)))
    == all_refused(protocol.NoSuchScope)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert close(rig, 0) == Ok(protocol.AllRetired)

  // A closed scope admits nothing, whatever the plane could have done.
  assert heard_all(send_evolution(rig, 0, token(1)))
    == all_refused(protocol.ScopeNotOpen)
  assert fixtures.runs(rig.probe) == []
  stop(rig)
}

pub fn a_current_evolution_message_reaches_the_plane_test() {
  let rig = evolving_rig(fixtures.Open)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  assert heard_all(send_evolution(rig, 0, token(1)))
    == [
      #("snapshot", Answered),
      #("evaluate", Answered),
      #("stage", Answered),
      #("run", Answered),
      #("hook", Answered),
      #("transition", Answered),
      #("retire", Answered),
      #("inventory", Answered),
    ]
  assert fixtures.runs(rig.probe)
    |> list.map(fn(entry) { entry.1 })
    |> list.sort(string.compare)
    == [
      "evolution:evaluate:check",
      "evolution:run:tool",
      "evolution:serve:hook",
      "evolution:serve:inventory",
      "evolution:serve:retire",
      "evolution:serve:snapshot",
      "evolution:serve:stage",
      "evolution:serve:transition",
    ]

  // The two keyed calls left terminal rows under their own keys, so a re-send
  // after a lost reply reads them instead of running again.
  assert lookup(rig, fixtures.evolution_coordinates("s1", "tool").key)
    == Ok(protocol.Terminal(fixtures.evolution_outcome("tool")))
  assert lookup(rig, fixtures.evolution_coordinates("s1", "check").key)
    == Ok(protocol.Executed(json.Object([#("verdict", json.String("passed"))])))
  stop(rig)
}

pub fn a_duplicate_evolution_run_while_live_joins_it_and_runs_once_test() {
  let rig = evolving_rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let coordinates = fixtures.evolution_coordinates("s1", "tool")
  let first = send_evolution_run(rig, coordinates)
  assert fixtures.eventually(fn() {
    fixtures.run_count(rig.probe, "evolution:run:tool") == 1
  })

  // The orchestrator's re-send after a reconnect: a waiter on the live run.
  let second = send_evolution_run(rig, coordinates)
  fixtures.release(rig.probe)
  let expected = protocol.RunFinished(fixtures.evolution_outcome("tool"))
  assert heard(first) == expected
  assert heard(second) == expected
  assert fixtures.run_count(rig.probe, "evolution:run:tool") == 1
  stop(rig)
}

pub fn a_duplicate_evolution_evaluate_while_live_joins_it_and_runs_once_test() {
  let rig = evolving_rig(fixtures.Held)
  let assert Ok(_attached) = attach(rig, 0, token(1))
  let coordinates = fixtures.evolution_coordinates("s1", "check")
  let first = send_evolution_evaluate(rig, coordinates)
  assert fixtures.eventually(fn() {
    fixtures.run_count(rig.probe, "evolution:evaluate:check") == 1
  })
  let second = send_evolution_evaluate(rig, coordinates)
  fixtures.release(rig.probe)
  let expected =
    protocol.ExecutionFinished(
      json.Object([#("verdict", json.String("passed"))]),
    )
  assert process.receive(first, 5000) == Ok(expected)
  assert process.receive(second, 5000) == Ok(expected)
  assert fixtures.run_count(rig.probe, "evolution:evaluate:check") == 1
  stop(rig)
}

fn send_evolution_run(
  rig: Rig,
  coordinates: protocol.Coordinates,
) -> Subject(RunAnswer) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.EvolutionRun(
      incarnation: 0,
      token: token(1),
      coordinates:,
      target: protocol.Promoted(
        handle: fixtures.evolution_handle(),
        tool: "evolution_echo",
      ),
      args: json.Object([]),
      reply:,
    ),
  )
  reply
}

fn send_evolution_evaluate(
  rig: Rig,
  coordinates: protocol.Coordinates,
) -> Subject(protocol.ExecutionAnswer) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.EvolutionEvaluate(
      incarnation: 0,
      token: token(1),
      coordinates:,
      candidate: record_test.candidate(),
      reply:,
    ),
  )
  reply
}

fn lookup(rig: Rig, key: Key) -> Result(protocol.Lookup, Refusal) {
  let reply = process.new_subject()
  address.deliver(rig.address, protocol.Query(key, reply))
  let assert Ok(answer) = process.receive(reply, 5000)
    as "the host answers a query"
  answer
}
