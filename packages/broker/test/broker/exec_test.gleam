import broker/exec
import broker/framing
import broker/internal/ffi_os
import broker/policy
import broker/support/fake_helper
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import weft/poll

fn request(demand: exec.EnforcementDemand) -> exec.ExecRequest {
  exec.ExecRequest(
    argv: ["/bin/echo", "hello"],
    env: [#("PATH", "/usr/bin")],
    cwd: "/work",
    policy: None,
    token: token_bytes(),
    demand:,
  )
}

fn token_bytes() -> BitArray {
  <<0:size(31)-unit(8), 7>>
}

pub fn handshake_and_features_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  let assert exec.StatusReady(features) = exec.status(helper, waiting: 1000)
  assert features == ["rlimits", "pgroup", "bwrap", "landlock", "seccomp"]
  exec.shutdown(helper)
}

pub fn echo_run_streams_output_and_exit_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.FullEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(
    stream: framing.Stdout,
    data: <<"/bin/echo hello\n":utf8>>,
    total_bytes: 16,
    truncated: False,
  )) = process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.code == 0
  assert result.degraded == False
  exec.shutdown(helper)
}

pub fn one_exec_at_a_time_test() {
  let helper = fake_helper.start_helper(fake_helper.SleepUntilCancel)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  // A second dispatch on the same helper is refused broker-side.
  let second = process.new_subject()
  assert exec.run(
      helper,
      request(exec.BestEffort),
      events: second,
      waiting: 1000,
    )
    == Error(exec.HelperBusy)
  // After cancel settles the first, the helper is usable again.
  exec.cancel(helper)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.signal == 15
  exec.shutdown(helper)
}

/// A helper with an execution in flight is occupied, not ready. The pool
/// asks `status` whether a helper is fit to lend, so `Running` and
/// `Cancelling` must both answer something other than `StatusReady`.
pub fn status_of_a_running_helper_is_busy_test() {
  let helper = fake_helper.start_helper(fake_helper.SleepUntilCancel)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert exec.StatusBusy(features) = exec.status(helper, waiting: 1000)
  assert features == ["rlimits", "pgroup", "bwrap", "landlock", "seccomp"]

  // Cancelling is the same occupancy: the slot stays taken until the
  // helper reports the execution's exit.
  exec.cancel(helper)
  let assert Ok(exec.Exited(_)) = process.receive(events, 1000)
  let assert exec.StatusReady(_) = exec.status(helper, waiting: 1000)
  exec.shutdown(helper)
}

pub fn helper_busy_error_settles_in_band_test() {
  let helper = fake_helper.start_helper(fake_helper.AlwaysBusy)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert Ok(exec.Failed(exec.RefusedByHelper(code: "busy", message: _))) =
    process.receive(events, 1000)
  exec.shutdown(helper)
}

pub fn stdin_roundtrip_test() {
  let helper = fake_helper.start_helper(fake_helper.StdinEcho)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  exec.stdin(helper, data: <<"first ">>, eof: False)
  exec.stdin(helper, data: <<"second">>, eof: True)
  let assert Ok(exec.Output(data: <<"first second":utf8>>, ..)) =
    process.receive(events, 1000)
  let assert Ok(exec.Exited(_)) = process.receive(events, 1000)
  exec.shutdown(helper)
}

pub fn truncation_reported_test() {
  let helper = fake_helper.start_helper(fake_helper.Truncating)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert Ok(exec.Output(truncated: True, ..)) =
    process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.stdout_truncated == True
  exec.shutdown(helper)
}

pub fn degraded_helper_refused_on_full_enforcement_test() {
  let helper = fake_helper.start_helper(fake_helper.Degraded)
  let events = process.new_subject()
  // FullEnforcement refuses at dispatch, from the hello features.
  let assert Error(exec.DegradedHelper(features)) =
    exec.run(helper, request(exec.FullEnforcement), events:, waiting: 1000)
  assert features == ["rlimits", "pgroup", "degraded"]
  // The production platform demand refuses the same missing jail. It is
  // narrower than FullEnforcement only after a healthy Darwin helper has
  // reported the exact gaps ADR-006 allows.
  let assert Error(exec.DegradedHelper(_)) =
    exec.run(helper, request(exec.PlatformEnforcement), events:, waiting: 1000)
  // BestEffort accepts and the honest report reaches the caller.
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.degraded == True
  exec.shutdown(helper)
}

pub fn platform_enforcement_accepts_only_declared_darwin_gaps_test() {
  let helper = fake_helper.start_helper(fake_helper.DarwinDeclaredGaps)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(
      helper,
      exec.ExecRequest(
        ..request(exec.PlatformEnforcement),
        policy: Some(darwin_policy()),
      ),
      events:,
      waiting: 1000,
    )
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert list.contains(result.enforcement, "seatbelt-net")
  assert list.any(result.enforcement, string.starts_with(
    _,
    "skip:darwin-process-lifecycle:",
  ))

  // The same honest report remains insufficient for callers that demand
  // Linux-equivalent resource and lifecycle containment.
  let assert Ok(Nil) =
    exec.run(
      helper,
      exec.ExecRequest(
        ..request(exec.FullEnforcement),
        policy: Some(darwin_policy()),
      ),
      events:,
      waiting: 1000,
    )
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(_))) =
    process.receive(events, 1000)
  exec.shutdown(helper)
}

pub fn platform_enforcement_refuses_unexpected_darwin_skip_test() {
  let helper = fake_helper.start_helper(fake_helper.DarwinUnexpectedSkip)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(
      helper,
      exec.ExecRequest(
        ..request(exec.PlatformEnforcement),
        policy: Some(darwin_policy()),
      ),
      events:,
      waiting: 1000,
    )
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert list.any(result.enforcement, string.starts_with(
    _,
    "skip:seatbelt-net:",
  ))
  exec.shutdown(helper)
}

pub fn platform_enforcement_refuses_silent_darwin_gap_test() {
  let helper = fake_helper.start_helper(fake_helper.DarwinSilentGap)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(
      helper,
      exec.ExecRequest(
        ..request(exec.PlatformEnforcement),
        policy: Some(darwin_policy()),
      ),
      events:,
      waiting: 1000,
    )
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert !list.any(result.enforcement, string.starts_with(
    _,
    "skip:darwin-process-lifecycle:",
  ))
  exec.shutdown(helper)
}

fn darwin_policy() -> policy.SandboxPolicy {
  policy.SandboxPolicy(
    ..network_off_policy(),
    limits: policy.Limits(
      ..network_off_policy().limits,
      cpu_s: 2,
      mem_bytes: 1024,
      pids: 8,
      fsize_bytes: 4096,
    ),
  )
}

pub fn degraded_exit_ground_truth_checked_test() {
  // The helper's hello looked healthy; the per-exec enforcement report
  // is degraded. FullEnforcement must fail the execution.
  let helper = fake_helper.start_helper(fake_helper.LyingDegraded)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.FullEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert result.degraded == True
  exec.shutdown(helper)
}

pub fn skip_entry_fails_full_enforcement_test() {
  // The exec_exit keeps `degraded: False` but the enforcement list
  // carries a `skip:` entry — the structured list is the ground truth
  // and FullEnforcement must refuse on it, not trust the bool.
  let helper = fake_helper.start_helper(fake_helper.SkippedLayer)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.FullEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert result.degraded == False
  assert list.contains(
    result.enforcement,
    "skip:landlock: unavailable in this test",
  )
  exec.shutdown(helper)
}

pub fn platform_enforcement_keeps_linux_skip_refusal_test() {
  // Platform enforcement relaxes only ADR-006's named Darwin gaps. A
  // Linux helper that skips Landlock remains a refused execution.
  let helper = fake_helper.start_helper(fake_helper.SkippedLayer)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.PlatformEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert list.contains(
    result.enforcement,
    "skip:landlock: unavailable in this test",
  )
  exec.shutdown(helper)
}

pub fn skip_entry_accepted_on_best_effort_test() {
  // BestEffort still accepts the run; the honest report reaches the
  // caller for its own inspection.
  let helper = fake_helper.start_helper(fake_helper.SkippedLayer)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.degraded == False
  exec.shutdown(helper)
}

pub fn watch_cleanup_runs_on_brutal_kill_test() {
  // The janitor fires however the watched process dies — here a
  // brutal kill that skips every graceful path.
  let cleaned = process.new_subject()
  let victim = process.spawn_unlinked(fn() { process.sleep(10_000) })
  exec.watch_cleanup(victim, fn() { process.send(cleaned, Nil) })
  process.kill(victim)
  let assert Ok(Nil) = process.receive(cleaned, 1000)
}

pub fn watch_cleanup_runs_when_already_dead_test() {
  // Watching a process that died before the monitor was set still
  // fires the cleanup (the DOWN arrives with reason noproc).
  let cleaned = process.new_subject()
  let victim = process.spawn_unlinked(fn() { Nil })
  process.sleep(50)
  exec.watch_cleanup(victim, fn() { process.send(cleaned, Nil) })
  let assert Ok(Nil) = process.receive(cleaned, 1000)
}

pub fn cancel_escalates_when_ignored_test() {
  let helper =
    fake_helper.start_helper_configured(
      fake_helper.IgnoreCancel,
      cancel_grace_ms: 150,
      heartbeat_interval_ms: 0,
    )
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  exec.cancel(helper)
  // The fake ignores cancel; the broker-side deadline kills the helper
  // and settles the execution in-band.
  let assert Ok(exec.Failed(exec.CancelEscalated)) =
    process.receive(events, 2000)
  let assert exec.StatusDead(exec.CancelEscalated) =
    exec.status(helper, waiting: 1000)
  exec.shutdown(helper)
}

pub fn cancel_is_idempotent_test() {
  let helper = fake_helper.start_helper(fake_helper.SleepUntilCancel)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  exec.cancel(helper)
  exec.cancel(helper)
  exec.cancel(helper)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.signal == 15
  // No stray second settlement arrives.
  assert process.receive(events, 100) == Error(Nil)
  exec.shutdown(helper)
}

pub fn malformed_frame_closes_channel_in_band_test() {
  let helper = fake_helper.start_helper(fake_helper.MalformedOnExec)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  // Spec §3.3 invariant 6: malformed frame -> channel close + in-band
  // effect failure, never a crash.
  let assert Ok(exec.Failed(exec.ChannelFault(framing.CorruptFrame(_)))) =
    process.receive(events, 1000)
  let assert exec.StatusDead(_) = exec.status(helper, waiting: 1000)
  exec.shutdown(helper)
}

pub fn handshake_timeout_reported_test() {
  let #(transport, inbox) = fake_helper.start(fake_helper.NoHello)
  let config =
    exec.HelperConfig(
      transport:,
      handshake_timeout_ms: 150,
      cancel_grace_ms: 400,
      kill_witness_ms: 5000,
      heartbeat_interval_ms: 0,
    )
  let assert Ok(helper) = exec.start(config)
  process.send(inbox, fake_helper.Attach(wire: exec.wire(helper)))
  assert exec.await_ready(helper, waiting: 2000) == Error(exec.HandshakeTimeout)
  exec.shutdown(helper)
}

pub fn wrong_proto_kills_handshake_test() {
  let #(transport, inbox) = fake_helper.start(fake_helper.WrongProto)
  let config =
    exec.HelperConfig(
      transport:,
      handshake_timeout_ms: 1000,
      cancel_grace_ms: 400,
      kill_witness_ms: 5000,
      heartbeat_interval_ms: 0,
    )
  let assert Ok(helper) = exec.start(config)
  process.send(inbox, fake_helper.Attach(wire: exec.wire(helper)))
  // The fake speaks 1, which is what every helper built before the exec
  // channel was versioned announces (the old single constant served as
  // both envelope and hello version, so no binary ever put 2 on the
  // wire): this is the stale-helper shape of issue #61, not a
  // hypothetical. The envelope version is fine, so the frame decodes and
  // the broker can read what the peer claims to speak. Both numbers
  // survive into the failure: without them the caller is back to
  // holding a dead channel and no account of why.
  let assert Error(exec.ProtocolVersionMismatch(helper: spoken, broker: wanted)) =
    exec.await_ready(helper, waiting: 2000)
  assert spoken == 1
  assert wanted == framing.exec_protocol_version
  exec.shutdown(helper)
}

pub fn heartbeat_roundtrip_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  assert exec.heartbeat(helper, waiting: 1000) == Ok(Nil)
  assert exec.heartbeat(helper, waiting: 1000) == Ok(Nil)
  exec.shutdown(helper)
}

pub fn channel_close_settles_running_exec_test() {
  let helper = fake_helper.start_helper(fake_helper.SleepUntilCancel)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  // Simulate the helper process dying mid-execution.
  process.send(exec.wire(helper), exec.WireClosed(status: 137))
  let assert Ok(exec.Failed(exec.ChannelClosed(status: 137))) =
    process.receive(events, 1000)
  exec.shutdown(helper)
}

// --- the pool -----------------------------------------------------------

pub fn pool_checkout_checkin_cycle_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 2, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  let assert Ok(first) = exec.checkout(pool, waiting: 2000)
  let assert Ok(second) = exec.checkout(pool, waiting: 2000)
  // Capacity exhausted: the third checkout is refused, not queued.
  assert exec.checkout(pool, waiting: 2000) == Error(exec.AllBusy(size: 2))
  // Checkin frees a slot for the next checkout.
  exec.checkin(pool, first)
  let assert Ok(_third) = exec.checkout(pool, waiting: 2000)
  exec.checkin(pool, second)
  exec.stop_pool(pool)
}

/// The census is the pool's own count of its inventory by custody. A
/// borrowed helper is `borrowed`, a returned idle one is `available`, and
/// the five counters partition the entries.
pub fn pool_census_counts_the_inventory_by_custody_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 3, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  let empty =
    exec.PoolCensus(
      size: 3,
      available: 0,
      borrowed: 0,
      draining: 0,
      retiring: 0,
      unconfirmed: 0,
      spawned: 0,
      retired: 0,
    )
  assert exec.pool_census(pool, waiting: 1000) == Ok(empty)

  let assert Ok(first) = exec.checkout(pool, waiting: 2000)
  let assert Ok(second) = exec.checkout(pool, waiting: 2000)
  assert exec.pool_census(pool, waiting: 1000)
    == Ok(exec.PoolCensus(..empty, borrowed: 2, spawned: 2))

  exec.checkin(pool, first)
  assert exec.pool_census(pool, waiting: 1000)
    == Ok(exec.PoolCensus(..empty, available: 1, borrowed: 1, spawned: 2))
  exec.checkin(pool, second)
  exec.stop_pool(pool)
}

/// The custody view is the census taken entry by entry: one view per
/// helper, oldest spawn first, each carrying the spawn ordinal and the
/// lending and custody the pool's books give it. A helper that has been lent
/// and returned keeps its ordinal, and a second spawn gets the next one.
pub fn pool_custody_names_each_helper_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 3, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  let assert Ok(empty) = exec.pool_custody(pool, waiting: 1000)
  assert empty.helpers == []
  assert empty.census.spawned == 0

  let assert Ok(first) = exec.checkout(pool, waiting: 2000)
  let assert Ok(second) = exec.checkout(pool, waiting: 2000)
  exec.checkin(pool, first)

  let assert Ok(custody) = exec.pool_custody(pool, waiting: 1000)
  assert custody.helpers
    == [
      exec.HelperView(
        pid: exec.pid(first),
        ordinal: 1,
        lending: exec.Lendable,
        custody: exec.Held,
        features: ["rlimits", "pgroup", "bwrap", "landlock", "seccomp"],
      ),
      exec.HelperView(
        pid: exec.pid(second),
        ordinal: 2,
        lending: exec.Lent,
        custody: exec.Held,
        features: ["rlimits", "pgroup", "bwrap", "landlock", "seccomp"],
      ),
    ]
  assert custody.census.spawned == 2
  assert custody.census.retired == 0
  exec.checkin(pool, second)
  exec.stop_pool(pool)
}

/// A stopped pool answers the custody query as it answers the census.
pub fn pool_custody_of_a_stopped_pool_is_unavailable_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  exec.stop_pool(pool)
  process.sleep(100)
  assert exec.pool_custody(pool, waiting: 1000) == Error(exec.PoolUnavailable)
}

/// A pool that has gone answers the census as it answers a checkout, with
/// `PoolUnavailable`, never a fault in the asker.
pub fn pool_census_of_a_stopped_pool_is_unavailable_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  exec.stop_pool(pool)
  process.sleep(100)
  assert exec.pool_census(pool, waiting: 1000) == Error(exec.PoolUnavailable)
}

/// A relay that crashes mid-run checks its helper in while the execution
/// is still in flight. The pool must not lend that helper to the next
/// borrower, whose `run` would fail with `HelperBusy` for a call it never
/// made. With a free slot the next checkout gets a different, idle helper.
pub fn pool_does_not_lend_a_helper_checked_in_mid_execution_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 2, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.SleepUntilCancel))
    })
  let assert Ok(abandoned) = exec.checkout(pool, waiting: 2000)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(abandoned, request(exec.BestEffort), events:, waiting: 1000)
  exec.checkin(pool, abandoned)

  let assert Ok(next) = exec.checkout(pool, waiting: 2000)
  assert exec.pid(next) != exec.pid(abandoned)
  let assert Ok(Nil) =
    exec.run(
      next,
      request(exec.BestEffort),
      events: process.new_subject(),
      waiting: 1000,
    )
  exec.stop_pool(pool)
}

/// Retirement starts at checkin, not at the next checkout that happens to
/// notice. Nothing here borrows again, so the only thing that can retire
/// the abandoned helper's actor is `handle_checkin` itself; the lend-time
/// probe in `next_helper` is a second line of defence this test must not
/// lean on.
pub fn busy_checkin_retires_the_helper_without_a_further_checkout_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.SleepUntilCancel))
    })
  let assert Ok(abandoned) = exec.checkout(pool, waiting: 2000)
  let assert Ok(Nil) =
    exec.run(
      abandoned,
      request(exec.BestEffort),
      events: process.new_subject(),
      waiting: 1000,
    )
  exec.checkin(pool, abandoned)

  let assert poll.Answered(Nil) =
    poll.until(within: 4000, every: 5, attempt: fn() {
      case process.is_alive(exec.pid(abandoned)) {
        True -> poll.Retry
        False -> poll.Done(Nil)
      }
    })
    as "checkin retires a busy helper"
  exec.stop_pool(pool)
}

/// The same checkin in a one-slot pool: the busy helper cannot be lent,
/// and its slot is not free until the orderly retirement completes, so
/// the checkout refuses rather than lending it. Once the retirement is
/// confirmed the slot respawns a fresh helper that accepts a run.
pub fn pool_of_one_refuses_then_respawns_after_a_busy_checkin_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.SleepUntilCancel))
    })
  let assert Ok(abandoned) = exec.checkout(pool, waiting: 2000)
  let assert Ok(Nil) =
    exec.run(
      abandoned,
      request(exec.BestEffort),
      events: process.new_subject(),
      waiting: 1000,
    )
  exec.checkin(pool, abandoned)

  let assert poll.Answered(fresh) =
    poll.until(within: 4000, every: 5, attempt: fn() {
      case exec.checkout(pool, waiting: 1000) {
        Ok(helper) -> poll.Done(helper)
        Error(exec.AllBusy(_)) -> poll.Retry
        Error(other) -> poll.Fail(other)
      }
    })
    as "confirmed retirement frees capacity"
  assert exec.pid(fresh) != exec.pid(abandoned)
  let assert Ok(Nil) =
    exec.run(
      fresh,
      request(exec.BestEffort),
      events: process.new_subject(),
      waiting: 1000,
    )
  exec.stop_pool(pool)
}

pub fn pool_retires_dead_helpers_and_respawns_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  let assert Ok(helper) = exec.checkout(pool, waiting: 2000)
  // A clean native exit while lent out is evidence the helper joined its
  // jail. The pool must still observe the BEAM owner retire before reuse.
  process.send(exec.wire(helper), exec.WireClosed(status: 0))
  let assert Ok(_) = process_settle(helper)
  exec.checkin(pool, helper)
  // The dead helper was retired; capacity respawns a fresh one.
  let assert poll.Answered(fresh) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case exec.checkout(pool, waiting: 1000) {
        Ok(helper) -> poll.Done(helper)
        Error(exec.AllBusy(_)) -> poll.Retry
        Error(other) -> poll.Fail(other)
      }
    })
    as "confirmed retirement frees capacity"
  let assert exec.StatusReady(_) = exec.status(fresh, waiting: 1000)
  exec.checkin(pool, fresh)
  exec.stop_pool(pool)
}

/// A helper that is alive but answers nothing is *wedged*, and the pool
/// retires it — it does not die of it. The readiness probe runs inside
/// the pool actor, so a probe that faulted on a timeout would take the
/// pool with it, and the broker after that: the broker borrows through
/// a `process.call` of its own, which panics when its callee dies. The
/// scaling argument for a sixteen-slot pool rests on a probe costing one
/// timeout per wedged helper and never being paid twice; that is only
/// true if the first timeout is survivable.
pub fn pool_retains_a_wedged_helper_without_faulting_test() {
  let #(wedged, wedge) = fake_helper.start_wedgeable_helper(blocking_for: 4000)
  let first_spawn = one_shot()
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      case first_spawn() {
        True -> Ok(wedged)
        False -> Ok(fake_helper.start_helper(fake_helper.EchoArgv))
      }
    })
  let assert Ok(borrowed) = exec.checkout(pool, waiting: 2000)
  assert exec.pid(borrowed) == exec.pid(wedged)
  // Close the wedge and let a heartbeat tick carry the actor into a
  // channel write it will not come back from inside the probe's window.
  fake_helper.close_wedge(wedge)
  process.sleep(200)
  exec.checkin(pool, borrowed)
  // The probe times out without killing the pool. A stop request is not
  // retirement evidence, so the unreaped helper still occupies capacity.
  assert exec.checkout(pool, waiting: 4000) == Error(exec.AllBusy(size: 1))
  assert exec.close_pool(pool, waiting: 20) == Error(exec.RetirementPending)
  assert process.is_alive(exec.pool_pid(pool))
}

/// A pool that has stopped answers its borrower rather than killing
/// it. The borrower this is written for is the broker, which calls the
/// checkout seam from inside its own message handler: `process.call`
/// panics on a dead callee, so a pool that went away used to take the
/// broker — and every in-flight strand's verdict — with it.
pub fn checkout_from_a_stopped_pool_refuses_rather_than_faulting_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  exec.stop_pool(pool)
  // Let the actor actually go before asking it for a helper.
  process.sleep(100)
  assert exec.checkout(pool, waiting: 1000) == Error(exec.PoolUnavailable)
}

/// A pool that is alive but busy elsewhere is the other half: spawning
/// runs inside the pool actor, so a helper that takes longer to start
/// than the borrower's window leaves the borrower with no reply at all.
/// That is `PoolUnavailable`, not a fault.
///
/// The late reply is the documented cost of not crashing, and this
/// pins it: the pool finishes the spawn, sends `Ok(helper)` to a reply
/// subject nobody is selecting on, and counts that helper as lent —
/// which is why the next checkout is `AllBusy` and why the leak is
/// bounded by the pool's size rather than by how often it happens.
pub fn checkout_from_a_blocked_pool_refuses_rather_than_faulting_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() {
      process.sleep(600)
      Ok(fake_helper.start_helper(fake_helper.EchoArgv))
    })
  assert exec.checkout(pool, waiting: 150) == Error(exec.PoolUnavailable)
  // The spawn completes into a borrower that is no longer listening.
  process.sleep(900)
  assert exec.checkout(pool, waiting: 1000) == Error(exec.AllBusy(size: 1))
  exec.stop_pool(pool)
}

/// A question about a helper's health is never answered with the
/// questioner's death. A helper actor that is gone reports
/// `StatusUnresponsive`, which is the absence of a position rather than
/// a position the helper reported.
pub fn status_of_a_departed_helper_is_unresponsive_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  exec.shutdown(helper)
  await_departed(exec.pid(helper))
  assert exec.status(helper, waiting: 1000) == exec.StatusUnresponsive
}

/// The same for a helper that is alive and answering nothing, which is
/// what a wedged helper looks like from outside: the pid says yes, the
/// mailbox grows, and no reply arrives. This is the case the pool's
/// readiness probe exists to catch, and it now catches it through the
/// public `status` rather than a private probe of its own.
pub fn status_of_a_wedged_helper_is_unresponsive_test() {
  let #(wedged, wedge) = fake_helper.start_wedgeable_helper(blocking_for: 4000)
  fake_helper.close_wedge(wedge)
  process.sleep(200)
  assert exec.status(wedged, waiting: 300) == exec.StatusUnresponsive
}

/// A dispatch to an actor that is not there settles in band. The broker
/// borrows a helper and dispatches to it from inside its own message
/// handler, microseconds apart but not atomically, so the helper is
/// free to die in between — and the dispatch must come back as a
/// failure the call can settle with, not as the broker's death.
pub fn dispatch_to_a_departed_helper_is_unresponsive_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  exec.shutdown(helper)
  await_departed(exec.pid(helper))
  let events = process.new_subject()
  assert exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
    == Error(exec.HelperUnresponsive)
}

/// The two remaining exchanges with the helper actor answer the same
/// way. `await_ready` is asked by `client/serve.degraded` in order to
/// *report* on the host's enforcement, and `heartbeat` asks whether the
/// helper is alive; a probe whose answer to "no" is the caller's death
/// has answered nothing.
pub fn probes_of_a_departed_helper_are_unresponsive_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  exec.shutdown(helper)
  await_departed(exec.pid(helper))
  assert exec.await_ready(helper, waiting: 1000)
    == Error(exec.HelperUnresponsive)
  assert exec.heartbeat(helper, waiting: 1000) == Error(exec.HelperUnresponsive)
}

// Waits until a shut-down helper actor has actually exited, so a test
// that means "the callee is gone" is not racing the shutdown.
fn await_departed(pid: process.Pid) -> Nil {
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case process.is_alive(pid) {
        False -> poll.Done(Nil)
        True -> poll.Retry
      }
    })
    as "helper actor exits within test deadline"
  Nil
}

type LatchMsg {
  Take(reply: process.Subject(Bool))
}

// A latch readable from any process: `True` the first time it is taken,
// `False` afterwards. The pool actor runs a test's `spawn` closure in
// its own process and cannot `receive` on a subject the test owns, so a
// one-shot needs a process of its own to live in.
fn one_shot() -> fn() -> Bool {
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() {
    let inbox = process.new_subject()
    process.send(handoff, inbox)
    latch_loop(inbox, True)
  })
  let assert Ok(inbox) = process.receive(handoff, 1000)
  fn() { process.call(inbox, waiting: 1000, sending: Take) }
}

fn latch_loop(inbox: process.Subject(LatchMsg), fresh: Bool) -> Nil {
  let Take(reply:) = process.receive_forever(inbox)
  process.send(reply, fresh)
  latch_loop(inbox, False)
}

// Waits until the helper actor has processed the death notification.
fn process_settle(helper: exec.Helper) -> Result(Nil, Nil) {
  case exec.status(helper, waiting: 1000) {
    exec.StatusDead(_) -> Ok(Nil)
    _ -> {
      process.sleep(20)
      process_settle(helper)
    }
  }
}

// The default ceiling is derived, not guessed: a scheduler count
// clamped into a range that is meaningful on a one-core CI box and
// still bounded on a build server.
pub fn default_pool_size_is_clamped_scheduler_count_test() {
  assert exec.pool_size_for(schedulers: 1) == exec.min_pool_size
  assert exec.pool_size_for(schedulers: 3) == exec.min_pool_size
  assert exec.pool_size_for(schedulers: 8) == 8
  assert exec.pool_size_for(schedulers: 96) == exec.max_pool_size
  // Whatever this node reports, the derivation still lands in range —
  // and never on the literal `2` the server used to hardcode.
  let live = exec.default_pool_size()
  assert live >= exec.min_pool_size
  assert live <= exec.max_pool_size
}

pub fn pool_spawn_failure_surfaces_test() {
  let assert Ok(pool) =
    exec.start_pool(size: 1, spawn: fn() { Error(exec.PortOpenFailed) })
  assert exec.checkout(pool, waiting: 2000)
    == Error(exec.SpawnFailed(error: exec.PortOpenFailed))
  exec.stop_pool(pool)
}

pub fn run_on_dead_helper_refused_test() {
  let helper = fake_helper.start_helper(fake_helper.EchoArgv)
  process.send(exec.wire(helper), exec.WireClosed(status: 9))
  let assert Ok(_) = process_settle(helper)
  let events = process.new_subject()
  let assert Error(exec.ChannelClosed(status: 9)) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  exec.shutdown(helper)
}

pub fn idle_heartbeat_keeps_helper_alive_test() {
  let helper =
    fake_helper.start_helper_configured(
      fake_helper.EchoArgv,
      cancel_grace_ms: 400,
      heartbeat_interval_ms: 80,
    )
  // Several tick intervals pass; the fake echoes each probe, so the
  // helper stays ready.
  process.sleep(400)
  let assert exec.StatusReady(_) = exec.status(helper, waiting: 1000)
  exec.shutdown(helper)
}

pub fn missed_heartbeat_declares_helper_dead_test() {
  let helper =
    fake_helper.start_helper_configured(
      fake_helper.DeafHeartbeat,
      cancel_grace_ms: 400,
      heartbeat_interval_ms: 80,
    )
  // The first tick goes unanswered; the second tick finds it
  // outstanding and declares the helper dead.
  process.sleep(400)
  let assert exec.StatusDead(exec.HeartbeatMissed) =
    exec.status(helper, waiting: 1000)
  exec.shutdown(helper)
}

// The platform decision mirrors the helper's own `jail.PlatformFor`:
// Linux and macOS have WP-H platform jails. Taking the OS name as an argument
// keeps the unsupported answer testable on either CI host.
pub fn host_platform_for_names_the_unjailed_ones_test() {
  assert exec.host_platform_for("linux") == exec.JailedHost
  assert exec.host_platform_for("darwin") == exec.JailedHost
  assert exec.host_platform_for("nt") == exec.UnjailedHost("nt")
  assert exec.host_platform_for("plan9") == exec.UnjailedHost("plan9")
}

// `--allow-unenforced` is for a platform with no jail, never for one
// whose kernel merely could not supply a layer. A jailed host that
// reported degraded enforcement must still reach the broker's own
// demand check rather than be waved through by a flag.
pub fn unenforced_args_only_on_an_unjailed_platform_test() {
  assert exec.unenforced_helper_args(exec.JailedHost) == []
  assert exec.unenforced_helper_args(exec.UnjailedHost("windows"))
    == ["--allow-unenforced"]
}

// The skip reason a suite prints must carry the marker
// `.github/declared-skips` matches on, and must name the platform, so
// the census can tell a declared skip from an undeclared one and a
// reader can tell which host produced it.
pub fn unjailed_skip_reason_carries_the_declared_marker_test() {
  let assert Some(reason) =
    exec.unjailed_skip_reason(exec.UnjailedHost("windows"))
  assert string.contains(reason, exec.unjailed_skip_marker)
  assert string.contains(reason, "windows")
  // The census greps `SKIP <name>: <reason>`; a colon before the first
  // one would split the line in the wrong place.
  assert !string.contains(exec.unjailed_skip_marker, ":")
}

// Inside a Loom jail on macOS the helper cannot nest a second Seatbelt
// profile, so the real-helper suites skip; the signal is the scratch variable
// the helper sets in every jail. An unset or empty variable, or a host other
// than Darwin, leaves the suites to run.
pub fn jailed_session_skip_reason_follows_the_scratch_variable_test() {
  let assert Some(reason) =
    exec.jailed_session_skip_reason("darwin", Ok("/private/var/folders/x/T/l"))
  assert string.contains(reason, exec.jailed_session_skip_marker)
  assert !string.contains(exec.jailed_session_skip_marker, ":")
  assert exec.jailed_session_skip_reason("darwin", Error(Nil)) == None
  assert exec.jailed_session_skip_reason("darwin", Ok("")) == None
  assert exec.jailed_session_skip_reason("linux", Ok("/scratch")) == None
}

// The two CI hosts must agree with the independent OS observation.
pub fn host_platform_here_matches_the_ci_host_test() {
  case exec.host_platform() {
    exec.JailedHost -> {
      assert list.contains(["linux", "darwin"], ffi_os.os_name())
    }
    exec.UnjailedHost(os_name) -> {
      assert !list.contains(["linux", "darwin"], ffi_os.os_name())
      assert os_name == ffi_os.os_name()
      let assert Some(reason) =
        exec.unjailed_skip_reason(exec.UnjailedHost(os_name))
      assert string.contains(reason, "darwin")
    }
  }
}

pub fn darwin_required_layers_name_seatbelt_and_rlimits_test() {
  let pol =
    policy.SandboxPolicy(
      ..network_off_policy(),
      limits: policy.Limits(
        ..network_off_policy().limits,
        mem_bytes: 1024,
        pids: 8,
        cpu_s: 2,
        fsize_bytes: 4096,
      ),
    )
  assert exec.required_layers_for(Some(pol), "darwin")
    == [
      "seatbelt", "seatbelt-fs", "seatbelt-net", "rlimit-address-space",
      "rlimit-processes", "rlimit-cpu", "rlimit-fsize",
    ]
}

pub fn loopback_requires_the_seccomp_layer_test() {
  let pol =
    policy.SandboxPolicy(
      ..network_off_policy(),
      network: policy.NetworkLoopback,
    )
  assert exec.required_layers_for(Some(pol), "linux")
    == ["bwrap", "mounts", "landlock", "no-new-privs", "seccomp-net"]
  // Seatbelt cannot report seccomp-net, so a Darwin run of the mode can
  // never satisfy the demand; the helper refuses it before that matters.
  assert list.contains(
    exec.required_layers_for(Some(pol), "darwin"),
    "seccomp-net",
  )
}

// A proxy jail is a network-off jail plus the proxy, so both layers are
// demanded on each platform: the one that blocks direct sockets, and
// the proxy's own.
pub fn proxy_requires_the_direct_block_and_the_proxy_layer_test() {
  let proxied =
    policy.SandboxPolicy(
      ..network_off_policy(),
      network: policy.NetworkProxy(allow: ["r.example"], deny: [], proxy: "p"),
    )
  assert list.contains(
    exec.required_layers_for(Some(proxied), "linux"),
    "seccomp-net",
  )
  assert list.contains(
    exec.required_layers_for(Some(proxied), "linux"),
    "network-proxy",
  )
  assert list.contains(
    exec.required_layers_for(Some(proxied), "darwin"),
    "seatbelt-net",
  )
  assert list.contains(
    exec.required_layers_for(Some(proxied), "darwin"),
    "network-proxy",
  )

  // Network off is the direct block alone; the proxy is not asked for.
  assert !list.contains(
    exec.required_layers_for(Some(network_off_policy()), "linux"),
    "network-proxy",
  )
}

// The proxy reports its layer with the address and mode as detail, and
// the tag is the part before the first ":" or "=".
pub fn a_proxy_report_with_detail_satisfies_the_layer_test() {
  let required =
    exec.required_layers_for(
      Some(
        policy.SandboxPolicy(
          ..network_off_policy(),
          network: policy.NetworkProxy(
            allow: ["r.example"],
            deny: [],
            proxy: "",
          ),
        ),
      ),
      "linux",
    )
  assert exec.unapplied_layers(
      [
        "bwrap",
        "mounts:ro=0,rw=1",
        "landlock:abi=5",
        "no-new-privs",
        "seccomp-net",
        "network-proxy:port=39123,mode=loopback-listener",
      ],
      required,
    )
    == []
  assert exec.unapplied_layers(["seccomp-net"], ["seccomp-net", "network-proxy"])
    == ["network-proxy"]
}

pub fn hello_features_choose_the_helpers_enforcement_matrix_test() {
  assert exec.required_layers_for_features(None, ["rlimits", "seatbelt"])
    == ["seatbelt", "seatbelt-fs"]
  assert exec.required_layers_for_features(None, ["rlimits", "bwrap"])
    == ["bwrap", "mounts", "landlock", "no-new-privs"]
}

pub fn silent_layer_fails_full_enforcement_test() {
  // #54's meta-finding: stage 2 died before it could report, so the
  // helper sent `enforcement: ["bwrap"]` — no `skip:` anywhere, and the
  // old "no skip entries" test therefore accepted it as fully enforced.
  // A demand for full enforcement is a demand that every layer the
  // policy calls for says it was applied, so silence must refuse.
  let helper = fake_helper.start_helper(fake_helper.SilentStage2)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.FullEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert result.degraded == False
  assert result.enforcement == ["bwrap"]
  exec.shutdown(helper)
}

pub fn missing_seccomp_fails_full_enforcement_test() {
  // The layer set is derived from the policy: a network-off policy calls
  // for the seccomp network filter, so a report that never mentions it
  // is refused even though every entry present is an applied one.
  let helper = fake_helper.start_helper(fake_helper.NoSeccompEntry)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(
      helper,
      exec.ExecRequest(
        ..request(exec.FullEnforcement),
        policy: Some(network_off_policy()),
      ),
      events:,
      waiting: 1000,
    )
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert !list.any(result.enforcement, string.starts_with(_, "skip:"))
  assert exec.unapplied_layers(
      result.enforcement,
      exec.required_layers_for(Some(network_off_policy()), "linux"),
    )
    == ["seccomp-net"]
  exec.shutdown(helper)
}

fn network_off_policy() -> policy.SandboxPolicy {
  policy.SandboxPolicy(
    writable_roots: ["/work"],
    readable_roots: [],
    protected: [],
    network: policy.NetworkOff,
    limits: policy.Limits(
      cpu_s: 0,
      wall_s: 0,
      mem_bytes: 0,
      pids: 0,
      fsize_bytes: 0,
      output_bytes: 0,
    ),
    env_allow: ["PATH"],
    scratch: policy.ScratchTmpfs,
    mounts: [],
  )
}

pub fn presence_refuses_nothing_the_skip_rule_already_refused_test() {
  // The worry the presence check invites: that demanding `landlock` and
  // `bwrap` turns every kernel that lacks them into a refusal where a
  // degraded run used to be legitimate. It does not, and this is the
  // shape of the argument.
  //
  // A host without Landlock reports it *honestly*, as `skip:landlock: …`,
  // and the skip rule — which predates #54 — already refuses that under
  // `FullEnforcement`. Presence is a second reason for the same verdict
  // on such a report, never a first reason for a new one.
  let honest = [
    "bwrap", "mounts:ro=1,rw=1,mask=0,scratch=tmpfs,plan=0000000000000000",
    "no-new-privs", "seccomp-net", "rlimits", "pgroup",
    "skip:landlock: unavailable in this test",
  ]
  assert list.any(honest, string.starts_with(_, "skip:"))

  // And the case presence exists for: a report with no skip at all,
  // which the old rule read as fully enforced because it had nothing to
  // object to. Here the skip rule is blind and presence is the only
  // thing that speaks.
  let silent = ["bwrap"]
  assert !list.any(silent, string.starts_with(_, "skip:"))
  assert exec.unapplied_layers(silent, exec.required_layers_for(None, "linux"))
    == ["mounts", "landlock", "no-new-privs"]
}

pub fn best_effort_still_runs_a_silent_report_test() {
  // The other half of the same product question. Degraded-mode running
  // is legitimate and clearly labelled, and it is what the code-mode
  // path, `make e2e` and a laptop without bubblewrap all use. The
  // presence check lives entirely inside the `FullEnforcement` arm, so
  // `BestEffort` accepts even the silent report and hands the caller the
  // list to judge for itself.
  let helper = fake_helper.start_helper(fake_helper.SilentStage2)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.enforcement == ["bwrap"]
  exec.shutdown(helper)
}

pub fn platform_enforcement_keeps_linux_silence_refusal_test() {
  // The platform demand has no Linux tolerance set. A stage that says
  // only `bwrap` therefore fails the same presence check as full
  // enforcement instead of turning silence into success.
  let helper = fake_helper.start_helper(fake_helper.SilentStage2)
  let events = process.new_subject()
  let assert Ok(Nil) =
    exec.run(helper, request(exec.PlatformEnforcement), events:, waiting: 1000)
  let assert Ok(exec.Output(..)) = process.receive(events, 1000)
  let assert Ok(exec.Failed(exec.DegradedExecution(result))) =
    process.receive(events, 1000)
  assert result.enforcement == ["bwrap"]
  exec.shutdown(helper)
}

// --- late `Run` fence and stdin ids, over a transport the test controls ----

// A channel the test can wedge. Writes pass straight through until the test
// says `Hold`; from then on each write blocks inside the helper actor until
// `Release`, which is what a wedged helper looks like from outside: alive,
// mailbox growing, answering nothing. The gate is a process of its own
// because the write runs inside the helper actor, and an actor cannot
// receive on a subject the test owns.
type Gate {
  Hold
  Release
  Pass(reply: process.Subject(Nil))
}

type GateState {
  GateOpen
  GateHeld(waiting: List(process.Subject(Nil)))
}

fn start_gate() -> process.Subject(Gate) {
  let handoff = process.new_subject()
  process.spawn_unlinked(fn() {
    let inbox = process.new_subject()
    process.send(handoff, inbox)
    gate_loop(inbox, GateOpen)
  })
  let assert Ok(inbox) = process.receive(handoff, 1000) as "the gate starts"
  inbox
}

fn gate_loop(inbox: process.Subject(Gate), state: GateState) -> Nil {
  case process.receive_forever(inbox), state {
    Hold, GateOpen -> gate_loop(inbox, GateHeld(waiting: []))
    Hold, GateHeld(..) -> gate_loop(inbox, state)
    Release, GateOpen -> gate_loop(inbox, GateOpen)
    Release, GateHeld(waiting:) -> {
      list.each(waiting, fn(reply) { process.send(reply, Nil) })
      gate_loop(inbox, GateOpen)
    }
    Pass(reply), GateOpen -> {
      process.send(reply, Nil)
      gate_loop(inbox, GateOpen)
    }
    Pass(reply), GateHeld(waiting:) ->
      gate_loop(inbox, GateHeld(waiting: [reply, ..waiting]))
  }
}

// A ready helper over a gated channel, plus the frames the broker writes.
fn gated_helper(
  gate: process.Subject(Gate),
) -> #(exec.Helper, process.Subject(BitArray)) {
  let sent = process.new_subject()
  let config =
    exec.default_config(
      exec.ChannelTransport(
        send: fn(bytes) {
          process.send(sent, bytes)
          process.call(gate, waiting: 5000, sending: Pass)
        },
        close: fn() { Nil },
      ),
    )
  let assert Ok(helper) =
    exec.start(exec.HelperConfig(..config, heartbeat_interval_ms: 0))
    as "helper starts"
  let assert Ok(hello) =
    framing.encode(framing.Frame(
      id: 1,
      body: framing.Hello(
        proto: framing.exec_protocol_version,
        peer: "exec-helper",
        features: ["bwrap"],
        max_concurrency: option.Some(1),
      ),
    ))
    as "hello encodes"
  process.send(exec.wire(helper), exec.WireBytes(hello))
  assert exec.await_ready(helper, waiting: 1000) == Ok(["bwrap"])
  let assert Ok(_) = process.receive(sent, 1000) as "the broker's hello"
  #(helper, sent)
}

// The frame the next write carried. Every write is exactly one frame.
fn next_frame(sent: process.Subject(BitArray), waiting: Int) -> framing.Frame {
  let assert Ok(bytes) = process.receive(sent, waiting)
    as "the broker wrote a frame"
  let assert framing.Pushed(inbound: [framing.Known(frame:)], fault: None, ..) =
    framing.push(framing.deframer(), bytes)
    as "one whole frame"
  frame
}

// How many `exec_start` frames were written within `waiting` of the last one.
fn exec_starts_within(sent: process.Subject(BitArray), waiting: Int) -> Int {
  case process.receive(sent, waiting) {
    Error(Nil) -> 0
    Ok(bytes) -> {
      let framing.Pushed(inbound:, ..) = framing.push(framing.deframer(), bytes)
      let starts =
        list.count(inbound, fn(item) {
          case item {
            framing.Known(framing.Frame(body: framing.ExecStart(..), ..)) ->
              True
            framing.Known(_) | framing.UnknownInbound(..) -> False
          }
        })
      starts + exec_starts_within(sent, waiting)
    }
  }
}

// `run` uses `try_call`, so a caller whose call times out leaves its `Run`
// queued. An actor that recovers would dispatch an execution whose events
// have no one to go to, after the caller was told `HelperUnresponsive`. The
// fence refuses a `Run` whose events owner is dead. The helper stays usable
// for a caller that is alive, which is what keeps the test from passing on a
// helper that has simply stopped dispatching.
pub fn late_run_is_not_dispatched_after_its_caller_is_gone_test() {
  let gate = start_gate()
  let #(helper, sent) = gated_helper(gate)

  // Wedge the actor inside a write, so the next calls cannot be answered.
  process.send(gate, Hold)
  assert exec.heartbeat(helper, waiting: 20) == Error(exec.HelperUnresponsive)
  let handoff = process.new_subject()
  let doomed =
    process.spawn_unlinked(fn() {
      process.send(handoff, process.new_subject())
      process.sleep_forever()
    })
  let assert Ok(doomed_events) = process.receive(handoff, 1000)
    as "the doomed caller's events subject"
  assert exec.run(helper, request(exec.BestEffort), doomed_events, waiting: 50)
    == Error(exec.HelperUnresponsive)

  // The caller dies with its `Run` still queued; then the actor recovers.
  process.kill(doomed)
  let assert poll.Answered(Nil) =
    poll.until(within: 1000, every: 5, attempt: fn() {
      case process.is_alive(doomed) {
        True -> poll.Retry
        False -> poll.Done(Nil)
      }
    })
    as "the caller is gone"
  process.send(gate, Release)
  assert exec_starts_within(sent, 300) == 0

  // A caller that is alive is dispatched as ever.
  let events = process.new_subject()
  assert exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
    == Ok(Nil)
  let assert framing.Frame(body: framing.ExecStart(..), ..) =
    next_frame(sent, 1000)
  exec.shutdown(helper)
}

// A refused stdin write comes back from the helper as an error carrying the
// stdin frame's id. If that id were the execution's, `settle` would take it
// for the execution's own refusal and report a running payload as failed,
// while the helper went on running it. Each stdin frame therefore gets an id
// of its own, and the error answering it correlates to nothing.
pub fn stdin_frames_carry_their_own_id_and_their_errors_settle_nothing_test() {
  let gate = start_gate()
  let #(helper, sent) = gated_helper(gate)
  let events = process.new_subject()
  assert exec.run(helper, request(exec.BestEffort), events:, waiting: 1000)
    == Ok(Nil)
  let assert framing.Frame(id: exec_id, body: framing.ExecStart(..)) =
    next_frame(sent, 1000)
  exec.stdin(helper, data: <<"late">>, eof: False)
  let assert framing.Frame(id: stdin_id, body: framing.ExecStdin(..)) =
    next_frame(sent, 1000)
  assert stdin_id != exec_id

  // The helper refuses the write and names the stdin frame in its error.
  let assert Ok(refusal) =
    framing.encode(framing.Frame(
      id: stdin_id,
      body: framing.ErrorBody(
        code: "no_exec",
        message: "jail: stdin already closed",
      ),
    ))
    as "refusal encodes"
  process.send(exec.wire(helper), exec.WireBytes(refusal))
  assert process.receive(events, 100) == Error(Nil)
  let assert exec.StatusBusy(_) = exec.status(helper, waiting: 1000)

  // The execution's own exit is still owed, and still settles it.
  let assert Ok(exit) =
    framing.encode(framing.Frame(
      id: exec_id,
      body: framing.ExecExit(
        code: 0,
        signal: 0,
        stdout_bytes: 0,
        stderr_bytes: 0,
        stdout_truncated: False,
        stderr_truncated: False,
        enforcement: [],
        degraded: False,
        wall_ms: 1,
        timed_out: False,
        cancelled: False,
      ),
    ))
    as "exit encodes"
  process.send(exec.wire(helper), exec.WireBytes(exit))
  let assert Ok(exec.Exited(result)) = process.receive(events, 1000)
  assert result.code == 0
  exec.shutdown(helper)
}
