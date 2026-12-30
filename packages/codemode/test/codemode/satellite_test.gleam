//// Satellite-host tests, all deterministic and in-process: a real broker
//// over `ChannelTransport` fake helpers, and a fake satellite peer that
//// speaks the cap channel. No live jail, no live socket.
////
//// They prove the host's half of the WP-J behaviour: the happy path, the
//// escaped-satellite tabletop (an unauthenticated `cap_call` denied, the
//// genuine token buying no policy, and the deadline kill), the node being
//// destroyed on the two races that used to drop it, envelope validation of
//// the terminal frame, input-order preservation under out-of-order
//// completion, real per-clearance cancellation, and the pooled budget under
//// fan-out. Each peer computes its verdict and returns it through the
//// program `Outcome`, which the blocking `satellite.run` hands straight
//// back.

import broker/broker
import broker/budget
import broker/exec
import broker/framing.{type CapOutcome}
import broker/policy
import broker/token
import codemode/compile
import codemode/enforcement
import codemode/identity
import codemode/satellite
import core/clock
import core/ids
import core/msgpack.{type MsgPackValue}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import simplifile
import support/fake_helper
import support/internal/ffi_peer
import support/satellite_peer.{type PeerCtx}
import tools/call_record
import tools/proc_failure

const t = 1_700_000_000_000

fn op_id() -> ids.OpId {
  let generator = ids.generator(clock.fixed(at: t), seed: 7)
  let #(op, _) = ids.mint_op(generator)
  op
}

// The run phase of one execution, derived from the one identity the
// execution is minted with. There is no way to hand the host a second one:
// `SatelliteConfig` carries no coordinates and no budget.
fn run_phase(budget: budget.Budget) -> identity.PhaseIdentity {
  identity.for_execution(op_id: op_id(), step_id: "step-1", budget:)
  |> identity.run_phase
}

fn artifact() -> compile.Artifact {
  compile.Artifact(
    build_root: "/tmp/loom-cm",
    beam_dir: "/tmp/loom-cm/ebin",
    entry_module: compile.entry_module,
    manifest_hash: "h",
  )
}

fn fresh_dir(name: String) -> String {
  let assert Ok(here) = simplifile.current_directory()
  let dir = here <> "/build/cmtest/sat-" <> name
  let _ = simplifile.delete(dir)
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  dir
}

fn config(dir: String) -> satellite.SatelliteConfig {
  satellite.SatelliteConfig(
    base_policy: policy.workspace_default("/work"),
    demand: exec.BestEffort,
    env: [#("PATH", "/usr/bin")],
    cwd: "/work",
    cap_socket_path: dir <> "/sock",
    entropy: token.production_entropy(),
    clock: clock.fixed(at: t),
    write_token_file: satellite.private_token_writer(dir),
    unlink_token_file: satellite.unlink_token_file,
    precheck: satellite.no_precheck,
    settled: satellite.unwatched,
    router: satellite.default_router,
    ceilings: [],
    call_timeout_ms: 3000,
  )
}

fn start_broker(
  checkout: fn() -> Result(exec.Helper, exec.CheckoutError),
) -> broker.Broker {
  let assert Ok(started) =
    broker.start(
      broker.BrokerConfig(
        entropy: token.production_entropy(),
        clock: clock.fixed(at: t),
        checkout:,
        checkin: fn(_helper) { Nil },
      ),
    )
  started
}

fn echoing() -> fn() -> Result(exec.Helper, exec.CheckoutError) {
  fn() { Ok(fake_helper.start_helper(fake_helper.EchoNow)) }
}

fn holding() -> fn() -> Result(exec.Helper, exec.CheckoutError) {
  fn() { Ok(fake_helper.start_helper(fake_helper.HoldForCancel)) }
}

// --- happy path ----------------------------------------------------------

pub fn happy_path_returns_the_program_outcome_test() {
  let dir = fresh_dir("happy")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(finish_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  assert value == msgpack.StringValue("done")
  broker.stop(broker)
}

fn finish_peer(ctx: PeerCtx) -> Nil {
  satellite_peer.send_outcome(ctx, msgpack.StringValue("done"))
}

// --- the node's enforcement report rides out with the outcome (issue #5) --

pub fn a_completed_run_carries_the_nodes_enforcement_report_test() {
  let dir = fresh_dir("node-report")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let report =
    enforcement.Reported(entries: ["bwrap", "seccomp-net"], degraded: False)
  let ran =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.reporting_launcher(connected_then_finish, report),
    )
  assert ran.outcome == Ok(satellite.Completed(msgpack.StringValue("done")))
  // What the launcher learned on teardown reaches the caller *with* the
  // outcome. It used to be published on a side channel the host's own
  // teardown raced, so a run exactly like this one — healthy, prompt —
  // reported nothing for the node.
  assert ran.node == report
  broker.stop(broker)
}

// A peer that makes one capability call and waits for its settlement
// before reporting its outcome. The settlement can only reach it through
// `CapConnection.send`, which exists only once the host has taken the
// connection — so by the time the terminal frame is written, the host owns
// `destroy` and must carry the report out itself. (The peers that finish
// instantly settle before the hand-over, which is a different path:
// `hand_over` destroys the node and carries the report back.)
fn connected_then_finish(ctx: PeerCtx) -> Nil {
  satellite_peer.send_proc_run(ctx, ctx.token, 1, ["/bin/echo", "hi"])
  let _settled = satellite_peer.collect_results(ctx, 1, 3000)
  satellite_peer.send_outcome(ctx, msgpack.StringValue("done"))
}

// --- escaped-satellite tabletop (WP-J exit criterion, in-process half) ---
//
// The kernel-enforced half of the tabletop — a hostile `.beam` loaded
// straight into the node, bypassing vetting and the cap channel entirely —
// needs the real Go sandbox and a kernel to enforce with, so it lives
// there: the `unvetted beam denied host write, secret, and network` probe
// in `packages/sandbox/internal/selftest`, which `make selftest` runs and
// `.github/enforcement-expectations` declares required of the jail CI job.
// The two halves proved here are the ones the host owns: an unauthorized
// `cap_call` is denied, and a satellite that never returns is killed at
// the deadline.

pub fn cap_calls_without_the_token_are_all_denied_test() {
  let dir = fresh_dir("denied")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(denied_peer(3)),
    ).outcome
  let assert Ok(satellite.Completed(msgpack.IntValue(denied))) = outcome
  assert denied == 3
  broker.stop(broker)
}

fn denied_peer(count: Int) -> fn(PeerCtx) -> Nil {
  fn(ctx) {
    // 32 bytes that are not the minted cap token.
    let bogus = <<0xAA:size(256)>>
    each_id(count, fn(i) { satellite_peer.send_proc_run(ctx, bogus, i, ["x"]) })
    let results = satellite_peer.collect_results(ctx, count, 2000)
    let denied = count_matching(results, is_unauthorized)
    satellite_peer.send_outcome(ctx, msgpack.IntValue(denied))
  }
}

pub fn satellite_that_never_returns_is_killed_at_the_deadline_test() {
  let dir = fresh_dir("deadline")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 200)),
      broker,
      cfg,
      satellite_peer.launcher(satellite_peer.wait_for_close),
    ).outcome
  assert outcome == Error(satellite.DeadlineExceeded)
  broker.stop(broker)
}

// --- the launched node is destroyed on every exit path (CH-F3) ----------
//
// `CapConnection.destroy` is the host's only handle on the launched node
// and its socket. Two races used to drop it: a launch that outlasts the
// wall deadline, and a channel that closes while the connection is still
// in flight. Either one leaks a live jailed node past its deadline.

pub fn a_launch_outlasting_the_deadline_still_destroys_the_node_test() {
  let dir = fresh_dir("late-launch")
  let broker = start_broker(echoing())
  // The wall deadline is 100ms; the jail spawn takes four times that.
  let cfg = config(dir)
  let destroyed = process.new_subject()
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 100)),
      broker,
      cfg,
      fn(_spec) {
        process.sleep(400)
        Ok(recording_connection(destroyed))
      },
    ).outcome
  assert outcome == Error(satellite.DeadlineExceeded)
  assert process.receive(destroyed, 2000) == Ok(Nil)
  broker.stop(broker)
}

pub fn a_connection_arriving_after_the_host_stops_is_destroyed_test() {
  let dir = fresh_dir("late-connect")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let destroyed = process.new_subject()
  // The cap channel closes before the launcher hands its connection back,
  // so the host settles and stops with the connection still in flight.
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      fn(spec) {
        process.send(spec.wire, satellite.WireClosed(reason: "socket closed"))
        process.sleep(100)
        Ok(recording_connection(destroyed))
      },
    ).outcome
  assert outcome == Error(satellite.SatelliteGone("socket closed"))
  assert process.receive(destroyed, 2000) == Ok(Nil)
  broker.stop(broker)
}

fn recording_connection(destroyed: Subject(Nil)) -> satellite.CapConnection {
  satellite.CapConnection(send: fn(_bytes) { Nil }, destroy: fn() {
    process.send(destroyed, Nil)
    enforcement.Unreported("this test launcher runs no node")
  })
}

// --- the real token buys no policy (CH-F4) -------------------------------
//
// The token file is bind-mounted readable into the jail, so a hostile
// `.beam` can read it and present the genuine token. This case takes that
// adversary at its word: it presents the *real* token, and the call is
// still refused — by policy, at the broker, on this one call. The token
// authenticates the channel; it is not a bearer capability that widens what
// the channel may ask for.

pub fn the_real_token_does_not_widen_policy_test() {
  let dir = fresh_dir("policy")
  let broker = start_broker(echoing())
  let cfg = satellite.SatelliteConfig(..config(dir), router: network_router)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(real_token_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  // The token was accepted (no `unauthorized`) and the call was refused
  // anyway, by the broker's per-call policy check.
  assert bool_field(value, "authenticated") == True
  assert bool_field(value, "policy_refused") == True
  broker.stop(broker)
}

// A router whose `net.fetch` asks for full network — more than the session
// base grants — and refuses rather than proceeding narrowed.
fn network_router(
  request: satellite.CapRequest,
) -> Result(satellite.CapPlan, satellite.CapDenial) {
  case request.cap {
    "net.fetch" ->
      Ok(satellite.ClearedCall(
        spec: broker.CallSpec(
          op_id: identity.op_id(request.identity),
          step_id: identity.step_id(request.identity),
          base_policy: request.base_policy,
          requirements: policy.SandboxPolicy(
            ..request.base_policy,
            network: policy.NetworkFull,
          ),
          grants: [],
          response: broker.RefuseNarrowed,
          demand: request.demand,
          argv: ["fetch"],
          env: request.env,
          cwd: request.cwd,
          budget: identity.pooled_budget(request.identity),
        ),
        render: satellite.proc_render,
      ))
    _other -> satellite.default_router(request)
  }
}

fn real_token_peer(ctx: PeerCtx) -> Nil {
  satellite_peer.send_cap_call(
    ctx,
    ctx.token,
    0,
    "net.fetch",
    msgpack.MapValue([]),
  )
  let results = satellite_peer.collect_results(ctx, 1, 3000)
  let authenticated =
    !list.any(results, fn(r) { is_unauthorized(r.1) }) && results != []
  let policy_refused = list.any(results, fn(r) { is_code(r.1, "policy") })
  satellite_peer.send_outcome(
    ctx,
    msgpack.MapValue([
      #(msgpack.StringValue("authenticated"), msgpack.BoolValue(authenticated)),
      #(
        msgpack.StringValue("policy_refused"),
        msgpack.BoolValue(policy_refused),
      ),
    ]),
  )
}

// A cleared `proc.run` closes the child's stdin at start, so a command
// that reads stdin sees EOF rather than an open pipe held until the
// deadline. The witness helper holds the execution until an `exec_stdin`
// frame arrives — with the fix the call settles cleanly and the eof
// flag is true; without it, the cap_result only ever arrives as the
// deadline refusal.
pub fn a_cleared_proc_run_closes_stdin_at_start_test() {
  let dir = fresh_dir("stdin-eof")
  let witness = process.new_subject()
  let broker =
    start_broker(fn() {
      Ok(fake_helper.start_helper(fake_helper.StdinWitness(witness)))
    })
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(fn(ctx) {
        satellite_peer.send_cap_call(
          ctx,
          ctx.token,
          0,
          "proc.run",
          msgpack.MapValue([
            #(
              msgpack.StringValue("argv"),
              msgpack.ArrayValue([msgpack.StringValue("cat")]),
            ),
          ]),
        )
        let results = satellite_peer.collect_results(ctx, 1, 8000)
        let settled_cleanly = case results {
          [#(_, outcome), ..] -> is_code_ok(outcome)
          _ -> False
        }
        satellite_peer.send_outcome(
          ctx,
          msgpack.MapValue([
            #(
              msgpack.StringValue("settled_cleanly"),
              msgpack.BoolValue(settled_cleanly),
            ),
          ]),
        )
      }),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  assert bool_field(value, "settled_cleanly") == True

  // The witness subject is owned by this process, so its message is read
  // here after the run. It must say the stdin frame arrived with eof set;
  // without the close the helper would have held the call forever and
  // settled_cleanly would have failed the assertion above.
  let assert Ok(True) = process.receive(witness, 1000)
  broker.stop(broker)
}

// Whether a cap_result was the ok arm rather than an in-band refusal.
fn is_code_ok(outcome: CapOutcome) -> Bool {
  case outcome {
    framing.CapOk(_) -> True
    _ -> False
  }
}

// --- the outcome frame gets the same envelope checks (CH-F5) -------------

pub fn an_outcome_frame_of_another_version_is_rejected_test() {
  let dir = fresh_dir("outcome-version")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(fn(ctx) {
        satellite_peer.send_envelope(ctx, [
          #("v", msgpack.IntValue(2)),
          #("id", msgpack.IntValue(0)),
          #("kind", msgpack.StringValue(satellite.outcome_kind)),
          #("body", satellite_peer.completed_body(msgpack.StringValue("x"))),
        ])
        satellite_peer.wait_for_close(ctx)
      }),
    ).outcome
  assert is_channel_faulted(outcome)
  broker.stop(broker)
}

pub fn an_outcome_frame_missing_its_id_is_rejected_test() {
  let dir = fresh_dir("outcome-id")
  let broker = start_broker(echoing())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(fn(ctx) {
        satellite_peer.send_envelope(ctx, [
          #("v", msgpack.IntValue(1)),
          #("kind", msgpack.StringValue(satellite.outcome_kind)),
          #("body", satellite_peer.completed_body(msgpack.StringValue("x"))),
        ])
        satellite_peer.wait_for_close(ctx)
      }),
    ).outcome
  assert is_channel_faulted(outcome)
  broker.stop(broker)
}

fn is_channel_faulted(
  outcome: Result(satellite.Outcome, satellite.RunError),
) -> Bool {
  case outcome {
    Error(satellite.ChannelFaulted(_)) -> True
    _ -> False
  }
}

// --- the outstanding gate precedes the collector (CH-F6) -----------------

pub fn cap_calls_past_the_outstanding_cap_never_reach_the_broker_test() {
  let dir = fresh_dir("gate")
  let broker = start_broker(echoing())
  // A zero pooled outstanding cap admits no effect at all, and the broker
  // is stopped before the run. A refusal can therefore only come from the
  // host's own gate: a collector spawned to ask this broker would never
  // answer at all.
  broker.stop(broker)
  process.sleep(50)
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 0, deadline_ms: t + 5000)),
      broker,
      cfg,
      satellite_peer.launcher(budget_peer(3)),
    ).outcome
  let assert Ok(satellite.Completed(msgpack.IntValue(refused))) = outcome
  assert refused == 3
}

// --- order preservation --------------------------------------------------

pub fn parallel_results_preserve_input_order_test() {
  let dir = fresh_dir("order")
  let count = 3
  // A driver releases the gated executions in reverse of input order,
  // forcing out-of-order completion; the host must still tag each
  // cap_result with its own id so the peer reassembles input order.
  let handoff = process.new_subject()
  process.spawn(fn() {
    let control = process.new_subject()
    process.send(handoff, control)
    release_reverse(control, count)
  })
  let assert Ok(control) = process.receive(handoff, 1000)
  let broker =
    start_broker(fn() {
      Ok(fake_helper.start_helper(fake_helper.Gated(control:)))
    })
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 16, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(echo_peer(count)),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  // Each result's stdout matched its own id (correlation held), and the
  // arrival order really was scrambled (the property is not vacuous).
  assert bool_field(value, "correct") == True
  assert bool_field(value, "out_of_order") == True
  broker.stop(broker)
}

fn echo_peer(count: Int) -> fn(PeerCtx) -> Nil {
  fn(ctx) {
    each_id(count, fn(i) {
      satellite_peer.send_proc_run(ctx, ctx.token, i, [
        "idx-" <> int.to_string(i),
      ])
    })
    let results = satellite_peer.collect_results(ctx, count, 5000)
    let arrival = list.map(results, fn(r) { r.0 })
    let out_of_order = arrival != id_list(count)
    let correct =
      list.all(results, fn(r) { stdout_has(r.1, "idx-" <> int.to_string(r.0)) })
    satellite_peer.send_outcome(
      ctx,
      msgpack.MapValue([
        #(msgpack.StringValue("correct"), msgpack.BoolValue(correct)),
        #(msgpack.StringValue("out_of_order"), msgpack.BoolValue(out_of_order)),
      ]),
    )
  }
}

fn release_reverse(control: Subject(fake_helper.Started), count: Int) -> Nil {
  // Release highest-index first, spacing each so its result lands before
  // the next is released — a deterministic reverse completion order, so
  // the input-order property under test is not vacuous.
  collect_started(control, count, [])
  |> list.sort(fn(a, b) { string.compare(argv_head(b), argv_head(a)) })
  |> list.each(fn(started) {
    process.send(started.release, fake_helper.Release(id: started.id))
    process.sleep(60)
  })
}

fn collect_started(
  control: Subject(fake_helper.Started),
  remaining: Int,
  acc: List(fake_helper.Started),
) -> List(fake_helper.Started) {
  case remaining <= 0 {
    True -> acc
    False ->
      case process.receive(control, 3000) {
        Ok(started) -> collect_started(control, remaining - 1, [started, ..acc])
        Error(Nil) -> acc
      }
  }
}

fn argv_head(started: fake_helper.Started) -> String {
  case started.argv {
    [head, ..] -> head
    [] -> ""
  }
}

// --- pooled budget -------------------------------------------------------

pub fn pooled_budget_refuses_fanout_past_the_cap_test() {
  let dir = fresh_dir("budget")
  let count = 4
  let broker = start_broker(holding())
  // One shared ledger of cap 2 for the whole execution: of four concurrent
  // cap_calls, exactly two are refused. Per-call budgets would refuse none.
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 2, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(budget_peer(count)),
    ).outcome
  let assert Ok(satellite.Completed(msgpack.IntValue(refused))) = outcome
  assert refused == 2
  broker.stop(broker)
}

fn budget_peer(count: Int) -> fn(PeerCtx) -> Nil {
  fn(ctx) {
    each_id(count, fn(i) {
      satellite_peer.send_proc_run(ctx, ctx.token, i, ["b-" <> int.to_string(i)])
    })
    // The two admitted calls hold open; only the refusals answer promptly.
    let results = satellite_peer.drain_results(ctx, 1500)
    let refused =
      count_matching(results, fn(outcome) { is_code(outcome, "budget") })
    satellite_peer.send_outcome(ctx, msgpack.IntValue(refused))
  }
}

// --- real cancellation ---------------------------------------------------

pub fn cancel_kills_the_losers_clearance_only_test() {
  let dir = fresh_dir("cancel")
  let broker = start_broker(holding())
  let cfg = config(dir)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(cancel_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  // The cancelled clearance settled (cancel really fired at the broker),
  // with the cancel-driven exit code, while the other stayed outstanding.
  assert bool_field(value, "landed") == True
  assert bool_field(value, "cancel_code") == True
  assert bool_field(value, "other_pending") == True
  broker.stop(broker)
}

fn cancel_peer(ctx: PeerCtx) -> Nil {
  satellite_peer.send_proc_run(ctx, ctx.token, 0, ["a"])
  satellite_peer.send_proc_run(ctx, ctx.token, 1, ["b"])
  satellite_peer.send_cancel(ctx, 0)
  let results = satellite_peer.drain_results(ctx, 1500)
  let ids = list.map(results, fn(r) { r.0 })
  let landed = list.contains(ids, 0)
  let other_pending = !list.contains(ids, 1)
  let cancel_code =
    list.any(results, fn(r) { r.0 == 0 && exit_code_is(r.1, 137) })
  satellite_peer.send_outcome(
    ctx,
    msgpack.MapValue([
      #(msgpack.StringValue("landed"), msgpack.BoolValue(landed)),
      #(msgpack.StringValue("other_pending"), msgpack.BoolValue(other_pending)),
      #(msgpack.StringValue("cancel_code"), msgpack.BoolValue(cancel_code)),
    ]),
  )
}

// --- the precheck runs in the worker, before the plan ----------------------

pub fn a_call_worker_does_not_copy_unrelated_host_limits_test() {
  let small = worker_memory_with_limits(0)
  let large = worker_memory_with_limits(5000)
  assert large.0 <= small.0 + 65_536
    as "host-only ceilings must not grow the call worker's initial heap"
  assert large.1 <= small.1 + 65_536
    as "host-only ceilings must not grow the call worker's collected heap"
}

// Both runs take the same call and precheck path. The extra ceilings remain
// owned by the host, whose one-call limit must still refuse a second call.
fn worker_memory_with_limits(extra: Int) -> #(Int, Int) {
  let dir = fresh_dir("worker-memory-" <> int.to_string(extra))
  let broker = start_broker(echoing())
  let measured = process.new_subject()
  let ran = process.new_subject()
  let ceilings = [
    satellite.CapCeiling("strand.wait", 1, "once"),
    ..list.repeat(satellite.CapCeiling("unused", 1, "unused"), extra)
  ]
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: serving_router(ran),
      ceilings:,
      precheck: fn(_request) {
        process.send(measured, ffi_peer.worker_memory())
        Ok(Nil)
      },
    )
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(worker_memory_peer),
    ).outcome
  broker.stop(broker)
  let assert Ok(bytes) = process.receive(measured, 1000)
    as "the admitted worker must run its precheck"
  assert bytes.0 > 0 && bytes.1 > 0
  assert outcome == Ok(satellite.Completed(msgpack.StringValue("served,once")))
    as "the host must serve once and preserve its admission ceiling"
  assert process.receive(ran, 1000) == Ok(Nil) as "the admitted plan must run"
  bytes
}

fn worker_memory_peer(ctx: PeerCtx) -> Nil {
  let answers =
    list.map([1, 2], fn(id) {
      satellite_peer.send_cap_call(
        ctx,
        ctx.token,
        id,
        "strand.wait",
        msgpack.MapValue([]),
      )
      case satellite_peer.collect_results(ctx, 1, 3000) {
        [#(_, framing.CapOk(msgpack.StringValue(value)))] -> value
        [#(_, framing.CapErr(code:, message: _))] -> code
        _ -> "missing"
      }
    })
  satellite_peer.send_outcome(
    ctx,
    msgpack.StringValue(string.join(answers, ",")),
  )
}

pub fn a_refused_precheck_settles_the_call_before_the_plan_runs_test() {
  // The precheck is the host's one question before a call is served or
  // cleared. A refusal must reach the program in-band and the plan's
  // `serve` must never run, because a refused call is not a call that
  // happened to be slow.
  let dir = fresh_dir("precheck-refused")
  let broker = start_broker(echoing())
  let ran = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: serving_router(ran),
      precheck: fn(_request) {
        Error(satellite.CapDenial(code: "tool_not_held", message: "no"))
      },
    )
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(stalled_call_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  assert value == msgpack.StringValue("tool_not_held")
  assert process.receive(ran, 100) == Error(Nil)
  broker.stop(broker)
}

pub fn the_host_hears_how_an_admitted_call_ended_and_of_no_refused_one_test() {
  // A served call, one that ran out of time, and one the precheck refused. The
  // refused one never began, so it has no ending.
  let endings = fn(name, change) {
    let broker = start_broker(echoing())
    let heard = process.new_subject()
    let cfg =
      satellite.SatelliteConfig(
        ..change(config(fresh_dir(name))),
        settled: fn(request: satellite.CapRequest, outcome) {
          // Slow, so that a program which had its answer first would be over before
          // this is heard.
          process.sleep(100)
          process.send(heard, #(request.cap, outcome))
        },
      )
    let _outcome =
      satellite.run(
        artifact(),
        run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
        broker,
        cfg,
        satellite_peer.launcher(served_call_peer),
      )
    broker.stop(broker)
    process.receive(heard, 0)
  }
  let serving = serving_router(process.new_subject())
  let stalling = stalling_router(process.new_subject())

  assert endings("settled-served", fn(cfg) {
      satellite.SatelliteConfig(..cfg, router: serving)
    })
    == Ok(#("strand.wait", framing.CapOk(msgpack.StringValue("served"))))
  let assert Ok(#("strand.wait", framing.CapErr(code: "unsettled", ..))) =
    endings("settled-late", fn(cfg) {
      satellite.SatelliteConfig(..cfg, router: stalling, call_timeout_ms: 100)
    })
    as "a call that ran out of time ended too"
  assert endings("settled-refused", fn(cfg) {
      satellite.SatelliteConfig(..cfg, router: serving, precheck: fn(_) {
        Error(satellite.CapDenial(code: "tool_not_held", message: "no"))
      })
    })
    == Error(Nil)
}

pub fn an_admitting_precheck_leaves_the_plan_to_run_test() {
  let dir = fresh_dir("precheck-admitted")
  let broker = start_broker(echoing())
  let ran = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(..config(dir), router: serving_router(ran))
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(served_call_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
  assert value == msgpack.StringValue("served")
  assert process.receive(ran, 1000) == Ok(Nil)
  broker.stop(broker)
}

// A router whose one capability answers at once and says it ran.
fn serving_router(
  ran: Subject(Nil),
) -> fn(satellite.CapRequest) -> Result(satellite.CapPlan, satellite.CapDenial) {
  fn(request: satellite.CapRequest) {
    case request.cap {
      "strand.wait" ->
        Ok(
          satellite.ServedHere(serve: fn() {
            process.send(ran, Nil)
            framing.CapOk(value: msgpack.StringValue("served"))
          }),
        )
      _other -> satellite.default_router(request)
    }
  }
}

fn served_call_peer(ctx: PeerCtx) -> Nil {
  satellite_peer.send_cap_call(
    ctx,
    ctx.token,
    1,
    "strand.wait",
    msgpack.MapValue([]),
  )
  let answer = case satellite_peer.collect_results(ctx, 1, 3000) {
    [#(1, framing.CapOk(value: msgpack.StringValue(text)))] -> text
    _other -> "no result"
  }
  satellite_peer.send_outcome(ctx, msgpack.StringValue(answer))
}

// --- a timed-out served call is reaped ------------------------------------

pub fn a_timed_out_served_call_leaves_no_worker_behind_test() {
  // `unsettled` has to be the end of the call, not just the end of the
  // waiting. The process running `serve` is unlinked, so nothing else
  // would ever end it: a closure polling a store for a child that has not
  // settled would go on polling for an answer this host has already
  // reported nobody will read — one orphan per timed-out call.
  let dir = fresh_dir("served-reap")
  let broker = start_broker(echoing())
  let workers = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: stalling_router(workers),
      call_timeout_ms: 200,
    )
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(stalled_call_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
    as "the peer reported what it was told"
  // The program got an answer rather than silence…
  assert value == msgpack.StringValue("unsettled")
  // …and the work behind it was stopped rather than left running.
  let assert Ok(worker) = process.receive(workers, 1000)
    as "the served call named the process it ran on"
  assert died_within(worker, 1000)
  broker.stop(broker)
}

// A router whose one served capability never answers: it names the
// process it runs on and then blocks past any call deadline.
fn stalling_router(
  workers: Subject(process.Pid),
) -> fn(satellite.CapRequest) -> Result(satellite.CapPlan, satellite.CapDenial) {
  fn(request: satellite.CapRequest) {
    case request.cap {
      "strand.wait" ->
        Ok(
          satellite.ServedHere(serve: fn() {
            process.send(workers, process.self())
            process.sleep(60_000)
            framing.CapOk(value: msgpack.StringValue("far too late"))
          }),
        )
      _other -> satellite.default_router(request)
    }
  }
}

fn stalled_call_peer(ctx: PeerCtx) -> Nil {
  satellite_peer.send_cap_call(
    ctx,
    ctx.token,
    1,
    "strand.wait",
    msgpack.MapValue([]),
  )
  let code = case satellite_peer.collect_results(ctx, 1, 3000) {
    [#(1, framing.CapErr(code:, message: _))] -> code
    _other -> "no result"
  }
  satellite_peer.send_outcome(ctx, msgpack.StringValue(code))
}

// `kill` is an asynchronous exit signal, so "gone" is a question with a
// small window rather than an instant, and polling it is what keeps the
// assertion from being a race in the other direction.
fn died_within(pid: process.Pid, budget_ms: Int) -> Bool {
  case process.is_alive(pid) {
    False -> True
    True ->
      case budget_ms > 0 {
        False -> False
        True -> {
          process.sleep(20)
          died_within(pid, budget_ms - 20)
        }
      }
  }
}

// --- a timed-out cleared call revokes its clearance -----------------------

pub fn a_timed_out_cleared_call_releases_its_executor_test() {
  // The `ServedHere` reap's other half. A cleared call that outruns
  // `call_timeout_ms` is answered `unsettled` too, and the jailed
  // executor behind it has no reason of its own to stop — but unlike a
  // served call it *does* have a process group to revoke, which is why
  // `CapStarted` carries the handle back at all. Answering the call over
  // while its effect ran on would be the same false report.
  //
  // Observed through the pooled ledger, which is where an executor
  // nobody cancelled is still visible: with a cap of one, the second
  // call is admitted only if the first one's clearance really settled.
  let dir = fresh_dir("cleared-reap")
  let broker = start_broker(holding())
  let cfg = satellite.SatelliteConfig(..config(dir), call_timeout_ms: 200)
  let outcome =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 1, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(abandoned_call_peer),
    ).outcome
  let assert Ok(satellite.Completed(value)) = outcome
    as "the peer reported what it saw"
  // The program was answered rather than left hanging…
  assert bool_field(value, "first_unsettled") == True
  // …and the slot its abandoned executor held was given back. The second
  // call reaches a clearance of its own and dies on its own deadline;
  // an executor nobody cancelled would still hold the only slot, and the
  // answer would be the pooled budget's refusal instead.
  assert map_field(value, "second_code") == Ok(msgpack.StringValue("unsettled"))
  broker.stop(broker)
}

fn abandoned_call_peer(ctx: PeerCtx) -> Nil {
  // One call against a helper that never settles on its own, left to
  // reach the host's call deadline.
  satellite_peer.send_proc_run(ctx, ctx.token, 1, ["held"])
  let first_unsettled = case satellite_peer.collect_results(ctx, 1, 3000) {
    [#(1, outcome)] -> is_code(outcome, "unsettled")
    _other -> False
  }
  // The cancel, the settlement and the ledger release are three hops off
  // this process, so give them a window before asking.
  process.sleep(300)
  satellite_peer.send_proc_run(ctx, ctx.token, 2, ["second"])
  // Whether the second call was admitted is legible in *which* refusal
  // it gets: `unsettled` means it reached a clearance and outran the
  // same short deadline, `budget` means it never got a slot.
  let second_code = case satellite_peer.collect_results(ctx, 1, 3000) {
    [#(2, framing.CapErr(code:, message: _))] -> code
    _other -> "no result"
  }
  satellite_peer.send_outcome(
    ctx,
    msgpack.MapValue([
      #(
        msgpack.StringValue("first_unsettled"),
        msgpack.BoolValue(first_unsettled),
      ),
      #(msgpack.StringValue("second_code"), msgpack.StringValue(second_code)),
    ]),
  )
}

// --- the call record (protocol change 060) ---------------------------------
//
// The host writes the record from its own decisions and its own clock, so
// every case below reads it off `Run.calls` and none off the program's
// outcome. Most use the fixed clock, under which every offset is zero and
// the assertions are about order, status, code and count; the two that are
// about time use a stepping clock and assert only what stepping decides.

fn run_calls(
  name: String,
  broker: broker.Broker,
  cfg: satellite.SatelliteConfig,
  limits: budget.Budget,
  script: fn(PeerCtx) -> Nil,
) -> satellite.Run {
  let dir = fresh_dir(name)
  let cfg = satellite.SatelliteConfig(..cfg, cap_socket_path: dir <> "/sock")
  let ran =
    satellite.run(
      artifact(),
      run_phase(limits),
      broker,
      satellite.SatelliteConfig(
        ..cfg,
        write_token_file: satellite.private_token_writer(dir),
      ),
      satellite_peer.launcher(script),
    )
  broker.stop(broker)
  ran
}

fn roomy() -> budget.Budget {
  budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)
}

fn path_args(path: String) -> MsgPackValue {
  msgpack.MapValue([
    #(msgpack.StringValue("path"), msgpack.StringValue(path)),
  ])
}

pub fn calls_are_recorded_in_admission_order_with_their_statuses_test() {
  let ran =
    run_calls(
      "rec-order",
      start_broker(echoing()),
      config("x"),
      roomy(),
      fn(ctx) {
        satellite_peer.send_proc_run(ctx, ctx.token, 1, ["/bin/echo", "hi"])
        let _first = satellite_peer.collect_results(ctx, 1, 3000)

        // The default router serves no `fs.read`, so the host refuses it
        // before dispatch, and the refusal is on the record all the same.
        satellite_peer.send_cap_call(
          ctx,
          ctx.token,
          2,
          "fs.read",
          path_args("a.txt"),
        )
        let _second = satellite_peer.collect_results(ctx, 1, 3000)
        satellite_peer.send_outcome(ctx, msgpack.NilValue)
      },
    )
  let assert Ok(satellite.Completed(_)) = ran.outcome
  assert ran.calls.started_unix_ms == t
  assert ran.calls.total == 2
  assert ran.calls.failed == 1
  let assert [first, second] = ran.calls.items
  assert first.cap == "proc.run"
  assert first.status == call_record.CallOk
  assert first.args == Some("echo +1 args")
  assert first.error == None
  assert second.cap == "fs.read"
  assert second.status == call_record.CallFailed
  assert second.args == Some("a.txt")
  assert second.error == Some("unsupported_cap")
  assert second.duration_ms == 0
}

pub fn a_call_with_a_bad_token_is_not_recorded_test() {
  let ran =
    run_calls(
      "rec-bad-token",
      start_broker(echoing()),
      config("x"),
      roomy(),
      denied_peer(3),
    )
  let assert Ok(satellite.Completed(msgpack.IntValue(3))) = ran.outcome
  assert ran.calls.total == 0
  assert ran.calls.items == []
}

pub fn a_cancelled_call_and_an_unsettled_one_are_told_apart_test() {
  let ran =
    run_calls(
      "rec-cancel",
      start_broker(holding()),
      config("x"),
      roomy(),
      cancel_peer,
    )
  let assert Ok(satellite.Completed(_)) = ran.outcome
  assert ran.calls.total == 2
  assert ran.calls.cancelled == 1
  assert ran.calls.unsettled == 1
  let assert [cancelled, unsettled] = ran.calls.items
  assert cancelled.status == call_record.CallCancelled
  assert unsettled.status == call_record.CallUnsettled
}

pub fn overlapping_calls_overlap_in_time_test() {
  // A stepping clock makes every read later than the last, so two calls
  // held open together must show intervals that overlap.
  let cfg =
    satellite.SatelliteConfig(
      ..config("x"),
      clock: clock.stepping(from: t, by: 10),
    )
  let ran =
    run_calls("rec-overlap", start_broker(holding()), cfg, roomy(), fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["a"])
      satellite_peer.send_proc_run(ctx, ctx.token, 2, ["b"])
      let _none = satellite_peer.drain_results(ctx, 300)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  let assert [first, second] = ran.calls.items
  assert first.status == call_record.CallUnsettled
  assert second.status == call_record.CallUnsettled
  assert first.start_ms < second.start_ms
  assert second.start_ms < first.start_ms + first.duration_ms
  assert first.duration_ms > second.duration_ms
  assert ran.calls.elapsed_ms >= first.start_ms + first.duration_ms
}

// --- the last failing command ----------------------------------------------
//
// The host keeps one record of the latest `proc.run` that exited non-zero.
// The fake helper fails any argv that starts with `bad`.

fn failing_helper() -> fn() -> Result(exec.Helper, exec.CheckoutError) {
  fn() {
    Ok(
      fake_helper.start_helper(fake_helper.FailingOn(
        command: "bad",
        code: 128,
        stderr: "fatal: ambiguous argument '%h %s'\n",
      )),
    )
  }
}

fn run_failing(name: String, script: fn(PeerCtx) -> Nil) -> satellite.Run {
  run_calls(name, start_broker(failing_helper()), config("x"), roomy(), script)
}

pub fn a_failed_command_is_kept_with_its_stderr_test() {
  let ran =
    run_failing("fail-kept", fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, [
        "bad", "log", "--format", "%h %s",
      ])
      let _reply = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  let assert Some(failure) = ran.last_failure
  assert failure.command == "bad log --format %h %s"
  assert failure.exit_code == 128
  assert failure.ending == proc_failure.Exited
  assert failure.stderr_tail == "fatal: ambiguous argument '%h %s'"
}

pub fn a_later_success_does_not_clear_the_failure_test() {
  let ran =
    run_failing("fail-sticky", fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["bad"])
      let _first = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_proc_run(ctx, ctx.token, 2, ["good"])
      let _second = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  let assert Some(failure) = ran.last_failure
  assert failure.command == "bad"
}

pub fn only_the_latest_failure_is_kept_test() {
  let ran =
    run_failing("fail-latest", fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["bad", "one"])
      let _first = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_proc_run(ctx, ctx.token, 2, ["bad", "two"])
      let _second = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  let assert Some(failure) = ran.last_failure
  assert failure.command == "bad two"
}

pub fn a_successful_command_leaves_no_record_test() {
  let ran =
    run_failing("fail-none", fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["good"])
      let _first = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  assert ran.last_failure == None
}

pub fn a_policy_refusal_of_proc_run_leaves_no_record_test() {
  // The router asks `proc.run` for more than the session base grants, and
  // the broker refuses it. The call never ran, so it is not a failed command
  // (the ceiling route has a test of its own).
  let cfg =
    satellite.SatelliteConfig(..config("x"), router: widening_proc_router)
  let ran =
    run_calls(
      "fail-policy",
      start_broker(failing_helper()),
      cfg,
      roomy(),
      fn(ctx) {
        satellite_peer.send_proc_run(ctx, ctx.token, 1, ["bad"])
        let refused = satellite_peer.collect_results(ctx, 1, 3000)
        assert list.any(refused, fn(r) { is_code(r.1, "policy") })
        satellite_peer.send_outcome(ctx, msgpack.NilValue)
      },
    )
  assert ran.last_failure == None
}

// The default `proc.run` plan, widened to full network and set to refuse
// rather than narrow.
fn widening_proc_router(
  request: satellite.CapRequest,
) -> Result(satellite.CapPlan, satellite.CapDenial) {
  case satellite.default_router(request) {
    Ok(satellite.ClearedCall(spec:, render:)) if request.cap == "proc.run" ->
      Ok(satellite.ClearedCall(
        spec: broker.CallSpec(
          ..spec,
          requirements: policy.SandboxPolicy(
            ..request.base_policy,
            network: policy.NetworkFull,
          ),
          response: broker.RefuseNarrowed,
        ),
        render:,
      ))
    other -> other
  }
}

pub fn a_ceiling_refusal_of_proc_run_leaves_no_record_test() {
  let cfg =
    satellite.SatelliteConfig(..config("x"), ceilings: [
      satellite.CapCeiling(cap: "proc.run", admissions: 0, code: "proc_ceiling"),
    ])
  let ran =
    run_calls(
      "fail-ceiling",
      start_broker(failing_helper()),
      cfg,
      roomy(),
      fn(ctx) {
        satellite_peer.send_proc_run(ctx, ctx.token, 1, ["bad"])
        let _refused = satellite_peer.collect_results(ctx, 1, 3000)
        satellite_peer.send_outcome(ctx, msgpack.NilValue)
      },
    )
  assert ran.last_failure == None
}

pub fn a_cancelled_command_leaves_no_record_test() {
  let ran =
    run_calls(
      "fail-cancel",
      start_broker(holding()),
      config("x"),
      roomy(),
      cancel_peer,
    )
  assert ran.last_failure == None
}

pub fn a_call_refused_by_a_ceiling_is_recorded_as_failed_test() {
  let cfg =
    satellite.SatelliteConfig(..config("x"), ceilings: [
      satellite.CapCeiling(cap: "proc.run", admissions: 1, code: "proc_ceiling"),
    ])
  let ran =
    run_calls("rec-ceiling", start_broker(echoing()), cfg, roomy(), fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["one"])
      let _first = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_proc_run(ctx, ctx.token, 2, ["two"])
      let _second = satellite_peer.collect_results(ctx, 1, 3000)
      satellite_peer.send_outcome(ctx, msgpack.NilValue)
    })
  let assert [first, second] = ran.calls.items
  assert first.status == call_record.CallOk
  assert second.status == call_record.CallFailed
  assert second.error == Some("proc_ceiling")
}

pub fn a_call_refused_by_the_pooled_cap_is_recorded_as_failed_test() {
  let ran =
    run_calls(
      "rec-pooled",
      start_broker(echoing()),
      config("x"),
      budget.Budget(max_outstanding: 0, deadline_ms: t + 5000),
      budget_peer(3),
    )
  assert ran.calls.total == 3
  assert ran.calls.failed == 3
  assert list.all(ran.calls.items, fn(record) {
    record.error == Some("budget") && record.duration_ms == 0
  })
}

pub fn the_record_keeps_the_first_calls_and_counts_every_one_test() {
  let ran =
    run_calls(
      "rec-bounds",
      start_broker(echoing()),
      config("x"),
      roomy(),
      fn(ctx) {
        each_id(130, fn(i) {
          satellite_peer.send_cap_call(
            ctx,
            ctx.token,
            i + 1,
            "fs.read",
            path_args("f-" <> int.to_string(i)),
          )
        })
        let _all = satellite_peer.collect_results(ctx, 130, 5000)
        satellite_peer.send_outcome(ctx, msgpack.NilValue)
      },
    )
  assert ran.calls.total == 130
  assert ran.calls.failed == 130
  assert list.length(ran.calls.items) == 128
  let assert [first, ..] = ran.calls.items
  assert first.args == Some("f-0")
}

pub fn reusing_a_live_call_id_faults_the_channel_test() {
  let ran =
    run_calls("rec-dup", start_broker(holding()), config("x"), roomy(), fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 7, ["first"])
      satellite_peer.send_proc_run(ctx, ctx.token, 7, ["second"])
      satellite_peer.wait_for_close(ctx)
    })
  assert ran.outcome == Error(satellite.ChannelFaulted("duplicate cap_call id"))

  // The first call is on the record, closed as unsettled when the fault
  // ended the execution; the duplicate was never admitted.
  assert ran.calls.total == 1
  assert ran.calls.unsettled == 1
}

pub fn reusing_a_settled_call_id_is_accepted_test() {
  let ran =
    run_calls(
      "rec-reuse",
      start_broker(echoing()),
      config("x"),
      roomy(),
      fn(ctx) {
        satellite_peer.send_proc_run(ctx, ctx.token, 7, ["first"])
        let _first = satellite_peer.collect_results(ctx, 1, 3000)
        satellite_peer.send_proc_run(ctx, ctx.token, 7, ["second"])
        let _second = satellite_peer.collect_results(ctx, 1, 3000)
        satellite_peer.send_outcome(ctx, msgpack.NilValue)
      },
    )
  let assert Ok(satellite.Completed(_)) = ran.outcome
  assert ran.calls.total == 2
  assert list.map(ran.calls.items, fn(record) { record.status })
    == [call_record.CallOk, call_record.CallOk]
}

pub fn a_deadline_keeps_the_calls_made_so_far_test() {
  let dir = fresh_dir("rec-deadline")
  let broker = start_broker(holding())
  let admitted = process.new_subject()
  let workers = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: fn(_request) {
        Ok(
          satellite.ScopedService(fn() {
            process.send(workers, process.self())
            process.send(admitted, Nil)
            process.sleep_forever()
            framing.CapOk(msgpack.NilValue)
          }),
        )
      },
      call_timeout_ms: 60_000,
    )
  let launch =
    satellite_peer.launcher(fn(ctx) {
      satellite_peer.send_proc_run(ctx, ctx.token, 1, ["held"])
      satellite_peer.wait_for_close(ctx)
    })

  // The managed service is already holding an admitted call before connection
  // handoff arms the real 200 ms wall deadline. Unlike a broker clearance, this
  // fixture cannot settle early because helper startup or clearance failed.
  // Its own call timeout lies beyond EUnit's bound, so only host cancellation
  // can reap the held worker while this assertion is running.
  let ran =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 200)),
      broker,
      cfg,
      fn(spec) {
        use connection <- result.try(launch(spec))
        process.receive(admitted, 1000)
        |> result.map(fn(_) { connection })
        |> result.map_error(fn(_) {
          let _ = connection.destroy()
          "the call was not admitted before connection handoff"
        })
      },
    )
  broker.stop(broker)
  assert ran.outcome == Error(satellite.DeadlineExceeded)
  assert ran.calls.total == 1
  assert ran.calls.unsettled == 1
  let assert Ok(worker) = process.receive(workers, 1000)
    as "the retained call entered its managed service worker"
  assert died_within(worker, 1000)
}

pub fn a_dead_satellite_keeps_the_calls_made_so_far_test() {
  let ran =
    run_calls(
      "rec-gone",
      start_broker(holding()),
      config("x"),
      roomy(),
      fn(ctx) {
        satellite_peer.send_proc_run(ctx, ctx.token, 1, ["held"])
        process.sleep(100)
        process.send(ctx.wire, satellite.WireClosed(reason: "the node died"))
      },
    )
  assert ran.outcome == Error(satellite.SatelliteGone("the node died"))
  assert ran.calls.total == 1
  assert ran.calls.unsettled == 1
}

// --- shared helpers ------------------------------------------------------

fn id_list(count: Int) -> List(Int) {
  build_ids(count - 1, [])
}

fn build_ids(index: Int, acc: List(Int)) -> List(Int) {
  case index < 0 {
    True -> acc
    False -> build_ids(index - 1, [index, ..acc])
  }
}

fn each_id(count: Int, run: fn(Int) -> Nil) -> Nil {
  list.each(id_list(count), run)
}

fn count_matching(
  results: List(#(Int, CapOutcome)),
  predicate: fn(CapOutcome) -> Bool,
) -> Int {
  results
  |> list.filter(fn(r) { predicate(r.1) })
  |> list.length
}

fn is_unauthorized(outcome: CapOutcome) -> Bool {
  is_code(outcome, "unauthorized")
}

fn is_code(outcome: CapOutcome, code: String) -> Bool {
  case outcome {
    framing.CapErr(code: found, message: _) -> found == code
    framing.CapOk(value: _) -> False
  }
}

// `stdout` is msgpack text, not binary: `cap/proc` decodes it into a
// `String` (see `satellite.proc_render`).
fn stdout_has(outcome: CapOutcome, prefix: String) -> Bool {
  case outcome {
    framing.CapOk(value:) ->
      case map_field(value, "stdout") {
        Ok(msgpack.StringValue(text)) -> string.starts_with(text, prefix)
        _ -> False
      }
    framing.CapErr(..) -> False
  }
}

fn exit_code_is(outcome: CapOutcome, code: Int) -> Bool {
  case outcome {
    framing.CapOk(value:) ->
      case map_field(value, "exit_code") {
        Ok(msgpack.IntValue(found)) -> found == code
        _ -> False
      }
    framing.CapErr(..) -> False
  }
}

fn bool_field(value: MsgPackValue, key: String) -> Bool {
  case map_field(value, key) {
    Ok(msgpack.BoolValue(flag)) -> flag
    _ -> False
  }
}

fn map_field(value: MsgPackValue, key: String) -> Result(MsgPackValue, Nil) {
  case value {
    msgpack.MapValue(entries:) ->
      list.find_map(entries, fn(entry) {
        case entry.0 == msgpack.StringValue(key) {
          True -> Ok(entry.1)
          False -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

// Scoped collection ends when its program cancels or the host deadline fires.
// The call deadline is deliberately much later than either event, so these
// cannot pass by exercising the existing ServedHere timeout behavior.
pub fn scoped_program_cancel_reaps_the_capture_worker_test() {
  let dir = fresh_dir("scoped-cancel")
  let broker = start_broker(echoing())
  let workers = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: scoped_stalling_router(workers),
      call_timeout_ms: 60_000,
    )
  let result =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 20_000)),
      broker,
      cfg,
      satellite_peer.launcher(fn(ctx) {
        satellite_peer.send_cap_call(
          ctx,
          ctx.token,
          1,
          "lsp.snapshot",
          msgpack.MapValue([]),
        )
        process.sleep(100)
        satellite_peer.send_cancel(ctx, 1)
        process.sleep(100)
        satellite_peer.send_outcome(ctx, msgpack.StringValue("cancelled"))
      }),
    )
  assert result.outcome
    == Ok(satellite.Completed(msgpack.StringValue("cancelled")))
  let assert Ok(worker) = process.receive(workers, 1000)
    as "capture entered its scoped worker"
  assert died_within(worker, 1000)
  broker.stop(broker)
}

pub fn scoped_host_deadline_reaps_the_capture_worker_test() {
  let dir = fresh_dir("scoped-wall")
  let broker = start_broker(echoing())
  let workers = process.new_subject()
  let cfg =
    satellite.SatelliteConfig(
      ..config(dir),
      router: scoped_stalling_router(workers),
      call_timeout_ms: 60_000,
    )
  let result =
    satellite.run(
      artifact(),
      run_phase(budget.Budget(max_outstanding: 8, deadline_ms: t + 500)),
      broker,
      cfg,
      satellite_peer.launcher(fn(ctx) {
        satellite_peer.send_cap_call(
          ctx,
          ctx.token,
          1,
          "lsp.snapshot",
          msgpack.MapValue([]),
        )
        process.sleep(60_000)
      }),
    )
  assert result.outcome == Error(satellite.DeadlineExceeded)
  let assert Ok(worker) = process.receive(workers, 1000)
    as "capture entered its scoped worker"
  assert died_within(worker, 1000)
  broker.stop(broker)
}

fn scoped_stalling_router(
  workers: Subject(process.Pid),
) -> satellite.CapRouter {
  fn(request: satellite.CapRequest) {
    case request.cap {
      "lsp.snapshot" ->
        Ok(
          satellite.ScopedService(fn() {
            process.send(workers, process.self())
            process.sleep(60_000)
            framing.CapOk(msgpack.StringValue("late"))
          }),
        )
      _other -> satellite.default_router(request)
    }
  }
}
