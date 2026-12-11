//// Flow tests beyond the three worked examples: deferred suspension and
//// polling, steering consumption with `skip_inbox_once`, threshold
//// compaction (decline and empty-preparation dedup), navigation, and
//// standalone compaction.

import core/accounting
import core/clock
import core/entry
import core/ids
import core/json
import core/message
import core/register
import core/tx
import core/usage_evidence
import gleam/list
import gleam/option.{None, Some}
import machine/acceptance.{AcceptCompaction, AcceptNavigation, AcceptRun}
import machine/codec
import machine/operation.{
  AwaitingDeferred, Checkpoint, Compacting, CompactionLastResult, Deciding,
  DeferredSuspended, NavigationLastResult, NeedAssistant, PendingMessage,
  ReplaySafe, RunState, StructuralCompleted, StructuralDeclined, ThresholdReason,
}
import machine/planner.{
  Admitted, AwaitEffect, Dispatch, EmptyPreparation, Finish, ModelResolved,
  NoObservation, ObservedAdmission, ObservedAssistantSettled,
  ObservedDeferredOrphaned, ObservedDeferredSettled, ObservedResolution,
  ObservedRunEnd, ObservedRunStart, ObservedStructuralDecision,
  ObservedSummaryProgress, ObservedSummaryReturned, Prepared, SummaryProduced,
  ThresholdExceeded, VerdictDeclined, VerdictGenerate, VerdictSupplied, Wait,
}
import machine/queue
import machine/strand
import support/fixture
import support/scenario.{type World, StepOptions, World}
import support/store

fn opts() -> scenario.StepOptions {
  scenario.default_options()
}

fn admitted() -> planner.Observation {
  ObservedAdmission(admission: Admitted(
    stream_options: json.Object([]),
    intended_output_limit: 4096,
    context_window: 200_000,
    api: "acme-api",
  ))
}

fn start_run(prompt: String) -> World {
  start_from(scenario.fresh(), prompt)
}

fn start_from(world: World, prompt: String) -> World {
  start_with(world, prompt, admitted())
}

fn start_with(
  world: World,
  prompt: String,
  admission: planner.Observation,
) -> World {
  let assert Ok(#(world, _tx)) =
    scenario.accept(world, AcceptRun(prompts: [fixture.user(prompt)]))
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(world, ObservedRunStart(messages: []), opts())
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(world, NoObservation, opts())
  let assert Ok(#(world, _action)) = scenario.step(world, admission, opts())
  world
}

pub fn orphaned_poll_replaced_at_the_same_poll_number_test() {
  let world = start_run("run this as a batch job")
  let deferred = fixture.assistant_deferred(Some(fixture.handle("job-9")))
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(deferred),
        accounting: fixture.report(fixture.settled(deferred)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let permit = StepOptions(..opts(), poll_permit: True)
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, permit)
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  let assert Dispatch(intent: planner.DeferredFetch(poll: 1, ..), ..) = action
  // The poll is now effect_pending. A crash loses its continuation, so
  // the next pass reports an orphan: the machine must ask whether the
  // captured identity still resolves, and then replace the poll under
  // fresh ids at the *same* poll number — the resolution answer arrives
  // as its own observation, and consuming it must not fault the strand.
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedDeferredOrphaned, permit)
  let assert AwaitEffect(key: planner.PollAdmissionKey(poll: 1, ..)) = action
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  let assert Dispatch(
    intent: planner.DeferredFetch(poll: 1, ..),
    next: _,
    tx: replacement,
  ) = action
  assert scenario.write_names(replacement) == ["insert:usage", "set:op.state"]
  let assert [_, orphan] = world.store.usage
    as "Recovery must retain the abandoned poll's reserved usage row."
  assert orphan.entry_id == None
  assert orphan.usage.evidence == usage_evidence.unknown(usage_evidence.Other)
  let assert Ok(report) = accounting.decode_row(orphan)
    as "The orphan report must remain durably readable."
  assert accounting.attempts(report) == 1

  // And it still settles normally afterwards.
  let ready = fixture.assistant(message.Stop, "batch finished", 30)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedDeferredSettled(
        settled: fixture.settled(ready),
        accounting: fixture.report(fixture.settled(ready)),
      ),
      permit,
    )
  let assert Ok(#(_world, action)) = scenario.step(world, NoObservation, opts())
  let assert AwaitEffect(key: planner.RunEndKey(..)) = action
}

pub fn deferred_suspend_poll_resume_test() {
  let world = start_run("run this as a batch job")
  // Settlement classifies deferred with a valid handle: suspended poll 0.
  let deferred = fixture.assistant_deferred(Some(fixture.handle("job-7")))
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(deferred),
        accounting: fixture.report(fixture.settled(deferred)),
        overflow_preparation: None,
      ),
      opts(),
    )
  assert writes
    == ["insert:message", "set:strand.leaf", "insert:usage", "set:op.state"]
  let assert Ok(RunState(
    phase: AwaitingDeferred(deferred: DeferredSuspended(poll: 0, ..)),
    ..,
  )) = scenario.read_op_state(world.store, world.op.id)
  // Without a poll permit the strand waits durably.
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert Wait(until: planner.DeferredPollDue(..)) = action
  // With a permit, identity resolution precedes the fresh poll intent.
  let permit = StepOptions(..opts(), poll_permit: True)
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, permit)
  let assert AwaitEffect(key: planner.PollAdmissionKey(poll: 1, ..)) = action
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  let assert Dispatch(
    intent: planner.DeferredFetch(poll: 1, ..),
    next: _,
    tx: poll_tx,
  ) = action
  assert scenario.write_names(poll_tx) == ["set:op.state"]
  // A pending response with a completely equal handle re-suspends and
  // becomes the next source, at the same poll count.
  let still_pending = fixture.assistant_deferred(Some(fixture.handle("job-7")))
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedDeferredSettled(
        settled: fixture.settled(still_pending),
        accounting: fixture.report(fixture.settled(still_pending)),
      ),
      permit,
    )
  assert writes
    == ["insert:message", "set:strand.leaf", "insert:usage", "set:op.state"]
  let assert Ok(RunState(
    phase: AwaitingDeferred(deferred: DeferredSuspended(
      poll: 1,
      source_entry:,
      ..,
    )),
    latest_assistant: Some(latest),
    ..,
  )) = scenario.read_op_state(world.store, world.op.id)
  assert source_entry == latest
  // A ready response without calls checkpoints toward finish.
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, permit)
  let assert AwaitEffect(key: planner.PollAdmissionKey(poll: 2, ..)) = action
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  let assert Dispatch(intent: planner.DeferredFetch(poll: 2, ..), ..) = action
  let ready = fixture.assistant(message.Stop, "batch finished", 30)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedDeferredSettled(
        settled: fixture.settled(ready),
        accounting: fixture.report(fixture.settled(ready)),
      ),
      permit,
    )
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert AwaitEffect(key: planner.RunEndKey(..)) = action
  let assert Ok(#(_world, action)) =
    scenario.step(world, ObservedRunEnd(follow_up: None), opts())
  let assert Finish(result: _, tx: _) = action
}

pub fn deferred_handle_api_checked_against_request_api_test() {
  // ORCH-L4: handle validity compares against the *captured request*
  // api, not the response's self-reported one. A response that reports a
  // different api and carries a handle echoing that same api must be
  // invalid, because the request was admitted under "acme-api".
  let world = start_run("run this as a batch job")
  let foreign_handle =
    message.DeferredHandle(
      provider: "acme",
      model_id: "loom-1",
      api: "other-api",
      id: "job-x",
      expires_at: None,
      poll_after_ms: Some(1000),
      data: None,
    )
  let base = fixture.assistant_deferred(Some(foreign_handle))
  let response = case base {
    message.AssistantMessage(..) ->
      message.AssistantMessage(..base, api: "other-api")
    _ -> base
  }
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(response),
        accounting: fixture.report(fixture.settled(response)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(RunState(phase: operation.FailureDrain(error:, ..), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  assert error.code == "invalid_deferred_handle"
}

pub fn cancelled_poll_retains_reported_usage_test() {
  // ORCH-M3 (pi §4.6): a poll that really settled while cancellation was
  // durable commits normalized to aborted, retaining its reported usage —
  // Orphaned requests instead retain unknown coverage.
  let world = start_run("run this as a batch job")
  let deferred = fixture.assistant_deferred(Some(fixture.handle("job-c")))
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(deferred),
        accounting: fixture.report(fixture.settled(deferred)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let permit = StepOptions(..opts(), poll_permit: True)
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, permit)
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  let assert Dispatch(intent: planner.DeferredFetch(..), ..) = action
  // Durable cancellation lands while the fetch is in flight.
  let assert Ok(state) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(op_state_seq, _)) =
    store.get_register(
      world.store,
      register.OpState,
      ids.op_id_to_string(world.op.id),
    )
  let assert queue.AbortPlanned(tx: abort_tx, ..) =
    queue.request_abort(world.op, state, op_state_seq, scenario.now(world))
  let assert Ok(aborted_store) = store.apply(world.store, abort_tx)
  let world = World(..world, store: aborted_store)
  // The genuinely-settled poll result arrives with real usage.
  let ready = fixture.assistant(message.Stop, "batch finished", 30)
  let assert message.AssistantMessage(usage: final_usage, ..) = ready
    as "The settled poll must carry final attempt usage."
  let report =
    accounting.from_usage(fixture.usage_of(10, 5))
    |> accounting.append(final_usage)
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedDeferredSettled(
        settled: fixture.settled(ready),
        accounting: report,
      ),
      permit,
    )
  assert writes
    == ["insert:message", "set:strand.leaf", "insert:usage", "set:op.state"]
  // Committed normalized to aborted, with the reported usage in the
  // ledger row.
  let assert Ok(RunState(latest_assistant: Some(response_id), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  let assert Ok(entry.MessageEntry(
    message: message.AssistantMessage(
      stop_reason: message.Aborted,
      usage: committed_usage,
      ..,
    ),
    ..,
  )) = store.get_entry(world.store, ids.entry_id_to_string(response_id))
  let assert [row] =
    world.store.usage
    |> list.filter(fn(row) { row.entry_id == Some(response_id) })
  // Cancellation changes the stop reason while preserving both frontiers:
  // final response usage for context and all request attempts for the ledger.
  assert committed_usage == final_usage
  assert row.usage.total_tokens == 145
  assert accounting.decode_row(row) == Ok(report)
}

pub fn poll_handle_mismatch_drains_as_failure_test() {
  let world = start_run("batch")
  let deferred = fixture.assistant_deferred(Some(fixture.handle("job-a")))
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(deferred),
        accounting: fixture.report(fixture.settled(deferred)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let permit = StepOptions(..opts(), poll_permit: True)
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, permit)
  let assert Ok(#(world, _action)) =
    scenario.step(world, ObservedResolution(resolution: ModelResolved), permit)
  // The poll returns pending under a different handle id: normalized to
  // a durable error and drained as a failure.
  let mismatched = fixture.assistant_deferred(Some(fixture.handle("job-b")))
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedDeferredSettled(
        settled: fixture.settled(mismatched),
        accounting: fixture.report(fixture.settled(mismatched)),
      ),
      permit,
    )
  let assert Ok(RunState(phase: operation.FailureDrain(error:, ..), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  assert error.code == "deferred_handle_mismatch"
}

pub fn steer_consumed_at_checkpoint_with_skip_test() {
  let world = start_run("build the feature")
  // A steer item lands while the request is in flight.
  let assert Ok(state) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(seq, _)) =
    store.get_register(
      world.store,
      register.OpState,
      ids.op_id_to_string(world.op.id),
    )
  let assert Ok(plan) =
    queue.enqueue_steer(
      world.op,
      state,
      seq,
      ids_generator(world),
      PendingMessage(message: fixture.user("also update the docs")),
    )
  let assert Ok(steered_store) = store.apply(world.store, plan.tx)
  let world = World(..world, store: steered_store)
  // Settlement without calls: may_finish, but the steer is pending.
  let answer = fixture.assistant(message.Stop, "done with phase one", 20)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  // Checkpoint step 2 consumes the steer item: entry placed, pending
  // register deleted, need_assistant with skip_inbox_once.
  let assert Ok(#(world, writes)) =
    scenario.step_writes(world, NoObservation, opts())
  assert writes
    == [
      "insert:message",
      "del:pending.entry",
      "set:strand.leaf",
      "set:op.state",
    ]
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  let assert NeedAssistant(overflow_recovery_used: False) =
    checkpoint.continuation
  assert checkpoint.skip_inbox_once == True
  assert checkpoint.trigger == plan.entry
}

pub fn threshold_decline_marks_boundary_test() {
  let world = start_run("keep going")
  let answer = fixture.assistant_calls(["bash"])
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, opts())
  let assert Ok(#(world, _action)) =
    scenario.step(
      world,
      planner.ObservedToolCleared(
        source_index: 1,
        effective_arguments: json.Object([]),
        replay: ReplaySafe,
      ),
      opts(),
    )
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      planner.ObservedToolSettled(
        source_index: 1,
        result: fixture.tool_result("call_bash_0", "bash", "ok"),
        terminate: False,
      ),
      opts(),
    )
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(world, NoObservation, opts())
  // The next checkpoint pass crosses the threshold; the preparation is
  // built and the decision hook declines: the marked resume checkpoint
  // restores and the same boundary is never rechecked.
  let exceeded =
    StepOptions(
      ..opts(),
      threshold: ThresholdExceeded(
        outcome: Prepared(preparation: fixture.preparation()),
      ),
    )
  let assert Ok(#(world, writes)) =
    scenario.step_writes(world, NoObservation, exceeded)
  assert writes == ["set:op.preparation", "set:op.state"]
  let assert Ok(RunState(
    phase: Compacting(reason: ThresholdReason, structural: Deciding(..), ..),
    ..,
  )) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedStructuralDecision(verdict: VerdictDeclined),
      exceeded,
    )
  assert writes == ["set:op.state"]
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  assert checkpoint.threshold_checked == Some(checkpoint.trigger)
  // Even with the threshold still exceeded, the marked boundary skips
  // the check and generation starts.
  let assert Ok(#(_world, action)) =
    scenario.step(world, NoObservation, exceeded)
  let assert planner.Transition(
    next: RunState(phase: operation.Assistant(..), ..),
    ..,
  ) = action
}

pub fn threshold_empty_preparation_marks_boundary_test() {
  let world = start_run("noop threshold")
  let answer = fixture.assistant(message.Stop, "ok", 5)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let empty =
    StepOptions(
      ..opts(),
      threshold: ThresholdExceeded(outcome: EmptyPreparation),
    )
  let assert Ok(#(world, writes)) =
    scenario.step_writes(world, NoObservation, empty)
  // Empty preparation: the boundary is marked checked, nothing else.
  assert writes == ["set:op.state"]
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  assert checkpoint.threshold_checked == Some(checkpoint.trigger)
}

pub fn standalone_compaction_generated_test() {
  let world = scenario.fresh()
  let assert Ok(#(world, accept_tx)) =
    scenario.accept(
      world,
      AcceptCompaction(
        custom_instructions: Some("be brief"),
        preparation: Some(fixture.preparation()),
      ),
    )
  assert scenario.write_names(accept_tx)
    == ["set:op.preparation", "set:op.meta", "set:op.state", "set:strand.state"]
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedStructuralDecision(verdict: VerdictGenerate),
      opts(),
    )
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedResolution(resolution: ModelResolved),
      opts(),
    )
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert Dispatch(intent: planner.SummaryProviderRequest(..), ..) = action
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedSummaryReturned(
        accounting: accounting.from_usage(fixture.usage_of(2000, 150)),
      ),
      opts(),
    )
  // Publication is the terminal transaction, with the compaction entry
  // and leaf move inline.
  let assert Ok(#(world, action)) =
    scenario.step(
      world,
      ObservedSummaryProgress(progress: SummaryProduced(
        summary: "the story so far",
        usage: None,
      )),
      opts(),
    )
  let assert Finish(
    result: CompactionLastResult(outcome: StructuralCompleted, ..),
    tx: terminal_tx,
  ) = action
  assert scenario.write_names(terminal_tx)
    == [
      "insert:compaction", "set:strand.leaf", "del:op.meta", "del:op.state",
      "del:op.preparation", "set:strand.last_result", "set:fact.custom",
      "set:strand.state",
    ]
  assert store.list_register_keys(world.store, register.OpPreparation, "") == []
}

pub fn a_summary_request_with_no_attempt_writes_no_usage_row_test() {
  let world = scenario.fresh()
  let assert Ok(#(world, _accept_tx)) =
    scenario.accept(
      world,
      AcceptCompaction(
        custom_instructions: Some("be brief"),
        preparation: Some(fixture.preparation()),
      ),
    )
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedStructuralDecision(verdict: VerdictGenerate),
      opts(),
    )
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedResolution(resolution: ModelResolved),
      opts(),
    )
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert Dispatch(intent: planner.SummaryProviderRequest(..), ..) = action

  // The request failed before any provider attempt, so nothing was spent.
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedSummaryReturned(accounting: accounting.empty()),
      opts(),
    )
  assert writes == ["set:op.state"]
  assert world.store.usage == []
}

pub fn standalone_compaction_declined_test() {
  let world = scenario.fresh()
  let assert Ok(#(world, _tx)) =
    scenario.accept(
      world,
      AcceptCompaction(
        custom_instructions: None,
        preparation: Some(fixture.preparation()),
      ),
    )
  let assert Ok(#(_world, action)) =
    scenario.step(
      world,
      ObservedStructuralDecision(verdict: VerdictDeclined),
      opts(),
    )
  let assert Finish(
    result: CompactionLastResult(outcome: StructuralDeclined, ..),
    tx: _,
  ) = action
}

pub fn unsummarized_navigation_completes_in_one_transaction_test() {
  // Build some history first so a navigation target exists.
  let world = start_run("first turn")
  let answer = fixture.assistant(message.Stop, "done", 5)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedRunEnd(follow_up: None), opts())
  let assert Finish(result: _, tx: _) = action
  // Navigate back to the prompt entry.
  let assert [prompt_id, ..] = world.op.intent |> prompt_ids
  let assert Ok(#(world, accept_tx)) =
    scenario.accept(
      world,
      AcceptNavigation(
        target: Some(prompt_id),
        summarize: False,
        label: Some("prompt"),
        custom_instructions: None,
        preparation: None,
        target_known: True,
      ),
    )
  assert scenario.write_names(accept_tx)
    == ["set:op.meta", "set:op.state", "set:strand.state"]
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert Finish(
    result: NavigationLastResult(
      outcome: StructuralCompleted,
      summary: None,
      ..,
    ),
    tx: terminal_tx,
  ) = action
  assert scenario.write_names(terminal_tx)
    == [
      "set:strand.leaf", "set:fact.label", "del:op.meta", "del:op.state",
      "set:strand.last_result", "set:fact.custom", "set:strand.state",
    ]
  // The leaf moved to the target.
  let assert Ok(#(_seq, leaf_value)) =
    store.get_register(world.store, register.StrandLeaf, "main")
  assert register.read_leaf(leaf_value) == Ok(Some(prompt_id))
}

pub fn summarized_navigation_publishes_summary_test() {
  let world = start_run("explore an approach")
  let answer = fixture.assistant(message.Stop, "explored", 5)
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(#(world, action)) =
    scenario.step(world, ObservedRunEnd(follow_up: None), opts())
  let assert Finish(result: _, tx: _) = action
  let assert [prompt_id, ..] = world.op.intent |> prompt_ids
  let assert Ok(#(world, _accept_tx)) =
    scenario.accept(
      world,
      AcceptNavigation(
        target: Some(prompt_id),
        summarize: True,
        label: None,
        custom_instructions: None,
        preparation: Some(operation.BranchSummaryPreparation(
          messages: [fixture.user("explored")],
          file_ops: operation.FileOperations(read: [], written: [], edited: []),
          total_tokens: 50,
        )),
        target_known: True,
      ),
    )
  // Hook supplies the summary directly: one terminal transaction with
  // the leaf move, summary entry, and second leaf move inline.
  let assert Ok(#(world, action)) =
    scenario.step(
      world,
      ObservedStructuralDecision(verdict: VerdictSupplied(
        summary: "tried an approach; kept the prompt",
        usage: None,
      )),
      opts(),
    )
  let assert Finish(
    result: NavigationLastResult(
      outcome: StructuralCompleted,
      summary: Some(summary_id),
      ..,
    ),
    tx: terminal_tx,
  ) = action
  assert scenario.write_names(terminal_tx)
    == [
      "set:strand.leaf", "insert:branch_summary", "set:strand.leaf",
      "del:op.meta", "del:op.state", "del:op.preparation",
      "set:strand.last_result", "set:fact.custom", "set:strand.state",
    ]
  // The summary entry is parented on the target and is the new leaf.
  let assert Ok(entry.BranchSummaryEntry(parent: Some(parent), from_id:, ..)) =
    store.get_entry(world.store, ids.entry_id_to_string(summary_id))
  assert parent == prompt_id
  let assert Some(source_leaf) = world.op.source_leaf
  assert from_id == Some(source_leaf)
  let assert Ok(#(_seq, leaf_value)) =
    store.get_register(world.store, register.StrandLeaf, "main")
  assert register.read_leaf(leaf_value) == Ok(Some(summary_id))
}

fn prompt_ids(intent: operation.OperationIntent) -> List(ids.EntryId) {
  case intent {
    operation.RunIntent(prompt_entries:) -> prompt_entries
    _ -> []
  }
}

fn ids_generator(world: World) -> ids.Generator {
  ids.generator(clock.fixed(at: scenario.now(world)), seed: 424_242)
}

// A refusal that ends the run stages its result like any other and then
// finishes the operation the way a terminating tool does, so the model is
// asked for no further step.
pub fn a_refusal_that_ends_the_run_finishes_it_test() {
  let world = start_run("find the earlier session")
  let answer = fixture.assistant_calls(["history_search"])
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(#(world, action)) = scenario.step(world, NoObservation, opts())
  let assert AwaitEffect(key: planner.ToolClearanceKey(source_index: 1, ..)) =
    action

  let refusal =
    fixture.tool_result("call_history_search_0", "history_search", "refused")
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      planner.ObservedToolRefused(
        source_index: 1,
        result: refusal,
        ending: planner.RefusalEndsRun,
      ),
      opts(),
    )
  assert writes == ["set:pending.entry", "set:op.state"]

  let world = step_until_run_end(world, 8)
  let assert Ok(#(_world, action)) =
    scenario.step(world, ObservedRunEnd(follow_up: None), opts())
  let assert Finish(
    result: operation.RunLastResult(
      outcome: operation.RunCompleted(
        completion: operation.CompletedByTerminatedTools,
      ),
      ..,
    ),
    ..,
  ) = action
}

// Steps with no observation until the machine asks for the run-end hook,
// within a bound so a regression fails rather than spinning.
fn step_until_run_end(world: World, fuel: Int) -> World {
  let assert True = fuel > 0 as "the run never reached its end hook"
  let assert Ok(#(next, action)) = scenario.step(world, NoObservation, opts())
  case action {
    AwaitEffect(key: planner.RunEndKey(..)) -> next
    _ -> step_until_run_end(next, fuel - 1)
  }
}

pub fn request_ledger_aggregates_fallbacks_without_inflating_context_test() {
  let world = start_run("answer after fallback")
  let final = fixture.assistant(message.Stop, "the final answer", 30)
  let assert message.AssistantMessage(usage: final_usage, ..) = final
    as "The fixture must contain an assistant response."
  let report =
    accounting.from_usage(fixture.usage_of(200, 50))
    |> accounting.append(final_usage)
  let assert Ok(#(world, writes)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(fixture.settled(final), report, None),
      opts(),
    )
    as "The completed request must commit."
  assert writes
    == ["insert:message", "set:strand.leaf", "insert:usage", "set:op.state"]
  let assert [row] = world.store.usage
    as "A logical request reserves exactly one ledger row."
  assert row.usage == accounting.total(report)
  assert accounting.decode_row(row) == Ok(report)
  let assert Some(response_id) = row.entry_id
    as "The ledger row must point at its final assistant entry."
  let assert Ok(entry.MessageEntry(message: stored, ..)) =
    store.get_entry(world.store, ids.entry_id_to_string(response_id))
    as "The final assistant response must be durable."
  assert stored == final
}

pub fn failed_summary_keeps_all_request_attempts_in_one_row_test() {
  let world = scenario.fresh()
  let assert Ok(#(world, _tx)) =
    scenario.accept(world, AcceptCompaction(None, Some(fixture.preparation())))
    as "Compaction must be admitted."
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedStructuralDecision(VerdictGenerate),
      opts(),
    )
    as "The generated summary must enter resolution."
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(world, ObservedResolution(ModelResolved), opts())
    as "The model must resolve."
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, opts())
    as "The nested request must dispatch."
  let uncertain =
    message.Usage(
      ..fixture.usage_of(0, 0),
      evidence: usage_evidence.unknown(usage_evidence.Other),
    )
  let report =
    accounting.from_usage(fixture.usage_of(200, 50))
    |> accounting.append(uncertain)
  let assert Ok(#(world, writes)) =
    scenario.step_writes(world, ObservedSummaryReturned(report), opts())
    as "Even a failed summary request must commit its report."
  assert writes == ["insert:usage", "set:op.state"]
  let assert [row] = world.store.usage
    as "All fallback attempts belong to one request row."
  assert accounting.decode_row(row) == Ok(report)
  assert row.entry_id == None
  let assert Ok(#(world, _action)) =
    scenario.step(
      world,
      ObservedSummaryProgress(planner.SummaryFailed(
        operation.OperationError("summary_failed", "failed", None),
        retryable: False,
      )),
      opts(),
    )
    as "A failed summary must retain its committed consumption."
  assert world.store.usage == [row]
}

pub fn orphaned_summary_records_uncertainty_once_before_retry_test() {
  let world = scenario.fresh()
  let assert Ok(#(world, _tx)) =
    scenario.accept(world, AcceptCompaction(None, Some(fixture.preparation())))
    as "Compaction must be admitted."
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(
      world,
      ObservedStructuralDecision(VerdictGenerate),
      opts(),
    )
    as "Summary generation must be selected."
  let assert Ok(#(world, _writes)) =
    scenario.step_writes(world, ObservedResolution(ModelResolved), opts())
    as "The model must resolve."
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, opts())
    as "The nested request must dispatch."
  let assert Ok(#(world, writes)) =
    scenario.step_writes(world, planner.ObservedSummaryOrphaned, opts())
    as "The lost request must advance to retry with its uncertain row."
  assert writes == ["insert:usage", "set:op.state"]
  let assert [row] = world.store.usage
    as "Recovery must retain exactly one uncertain request."
  assert row.entry_id == None
  assert row.usage.evidence == usage_evidence.unknown(usage_evidence.Other)
  let assert Ok(#(world, _action)) = scenario.step(world, NoObservation, opts())
    as "Re-planning retry must not charge the orphan twice."
  assert world.store.usage == [row]
}

// A day into the same operation, stage the clock tool's real result shape.
// Each scenario step decodes the store afresh, including pending entries.
fn sleeping() -> #(World, Int) {
  let world = start_run("watch")
  let world = World(..world, now: world.now + 90_000_000)
  let answer = fixture.assistant_calls(["clock_sleep"])
  let assert Ok(#(world, _)) =
    scenario.step(
      world,
      ObservedAssistantSettled(
        settled: fixture.settled(answer),
        accounting: fixture.report(fixture.settled(answer)),
        overflow_preparation: None,
      ),
      opts(),
    )
  let assert Ok(#(world, _)) = scenario.step(world, NoObservation, opts())
  let args = json.Object([#("duration_ms", json.Int(43_200_000))])
  let assert Ok(#(world, _)) =
    scenario.step(
      world,
      planner.ObservedToolCleared(
        source_index: 1,
        effective_arguments: args,
        replay: ReplaySafe,
      ),
      opts(),
    )
  let assert message.ToolResultMessage(..) as result =
    fixture.tool_result("call_clock_sleep_0", "clock_sleep", "Sleep requested.")
  let at = world.now + 43_200_000
  let result =
    message.ToolResultMessage(
      ..result,
      details: Some(args),
      timestamp: world.now,
    )
  let assert Ok(#(world, _)) =
    scenario.step_writes(
      world,
      planner.ObservedToolSettled(source_index: 1, result:, terminate: False),
      opts(),
    )
  let assert Ok(#(world, planner.Wait(planner.RetryNotBefore(deadline)))) =
    scenario.step(world, NoObservation, opts())
  assert deadline == at
  #(world, at)
}

fn wake(world: World, reason: String) -> World {
  let assert Ok(#(world, _)) =
    scenario.step_writes(world, NoObservation, opts())
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  let assert Ok(entry.MessageEntry(
    message: message.ToolResultMessage(
      content: [message.ToolResultText(text:, ..)],
      ..,
    ),
    ..,
  )) = store.get_entry(world.store, ids.entry_id_to_string(checkpoint.trigger))
  assert text == reason
  world
}

pub fn sleep_restore_keeps_original_deadline_after_a_day_test() {
  let #(world, at) = sleeping()
  let assert Ok(#(_, planner.Wait(planner.RetryNotBefore(deadline)))) =
    scenario.step(World(..world, now: at - 1), NoObservation, opts())
  assert deadline == at
  let world = wake(World(..world, now: at), "Sleep completed.")
  let exceeded =
    StepOptions(
      ..opts(),
      threshold: ThresholdExceeded(
        outcome: Prepared(preparation: fixture.preparation()),
      ),
    )
  let assert Ok(#(world, _)) =
    scenario.step_writes(world, NoObservation, exceeded)
  let assert Ok(RunState(phase: Compacting(reason: ThresholdReason, ..), ..)) =
    scenario.read_op_state(world.store, world.op.id)
}

pub fn sleep_steering_wakes_before_deadline_and_reaches_checkpoint_test() {
  let #(world, _) = sleeping()
  let assert Ok(state) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(seq, _)) =
    store.get_register(
      world.store,
      register.OpState,
      ids.op_id_to_string(world.op.id),
    )
  let assert Ok(plan) =
    queue.enqueue_steer(
      world.op,
      state,
      seq,
      ids_generator(world),
      PendingMessage(message: fixture.user("change plan")),
    )
  let assert Ok(store) = store.apply(world.store, plan.tx)
  let world = wake(World(..world, store:), "Sleep interrupted by steering.")
  let assert Ok(#(world, _)) =
    scenario.step_writes(world, NoObservation, opts())
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  assert checkpoint.trigger == plan.entry
}

pub fn sleep_abort_wakes_before_deadline_test() {
  let #(world, _) = sleeping()
  let assert Ok(state) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(seq, _)) =
    store.get_register(
      world.store,
      register.OpState,
      ids.op_id_to_string(world.op.id),
    )
  let assert queue.AbortPlanned(tx:, ..) =
    queue.request_abort(world.op, state, seq, scenario.now(world))
  let assert Ok(store) = store.apply(world.store, tx)
  let world = wake(World(..world, store:), "Sleep cancelled.")
  let assert Ok(#(_, planner.Finish(..))) =
    scenario.step(world, NoObservation, opts())
}

fn persistent_run() -> World {
  persistent_target("gpt-6.3-astra", "openai-responses")
}

fn persistent_target(model: String, api: String) -> World {
  let world = scenario.fresh()
  let config =
    strand.StrandConfiguration(
      ..scenario.configuration(),
      thinking_level: strand.ThinkingPersistent,
      model: strand.ModelIdentity("acme", model),
    )
  let assert Ok(store) =
    store.apply(
      world.store,
      tx.Tx(
        writes: [
          tx.SetRegister(
            ns: register.StrandConfig,
            key: "main",
            value: register.value(codec.encode_configuration(config)),
          ),
        ],
        expected: [],
      ),
    )
  start_with(
    World(..world, store:),
    "stay active",
    ObservedAdmission(Admitted(
      stream_options: json.Object([]),
      intended_output_limit: 0,
      context_window: 200_000,
      api:,
    )),
  )
}

fn yield_turn(world: World) -> World {
  yield_result(
    world,
    message.Stop,
    "completed",
    "openai-responses",
    "gpt-6.3-astra",
  )
}

fn yield_result(
  world: World,
  stop: message.StopReason,
  raw: String,
  api: String,
  model: String,
) -> World {
  let assert message.AssistantMessage(..) as answer =
    fixture.assistant(message.Stop, "progress", 20)
  let settled =
    fixture.settled(
      message.AssistantMessage(
        ..answer,
        stop_reason: stop,
        raw_stop_reason: Some(raw),
        api:,
        model:,
        end_turn: Some(False),
      ),
    )
  let assert Ok(#(world, _)) =
    scenario.step_writes(
      world,
      ObservedAssistantSettled(
        settled:,
        accounting: fixture.report(settled),
        overflow_preparation: None,
      ),
      opts(),
    )
  world
}

pub fn explicit_yield_only_continues_persistent_turns_test() {
  let world = yield_turn(persistent_run())
  let assert Ok(RunState(phase: Checkpoint(checkpoint:), ..)) =
    scenario.read_op_state(world.store, world.op.id)
  let assert NeedAssistant(..) = checkpoint.continuation
  let ordinary = yield_turn(start_run("one turn"))
  let assert Ok(#(_, AwaitEffect(planner.RunEndKey(..)))) =
    scenario.step(ordinary, NoObservation, opts())
}

pub fn explicit_yield_does_not_override_cancellation_test() {
  let world = persistent_run()
  let assert Ok(state) = scenario.read_op_state(world.store, world.op.id)
  let assert Ok(#(seq, _)) =
    store.get_register(
      world.store,
      register.OpState,
      ids.op_id_to_string(world.op.id),
    )
  let assert queue.AbortPlanned(tx:, ..) =
    queue.request_abort(world.op, state, seq, scenario.now(world))
  let assert Ok(store) = store.apply(world.store, tx)
  let world = yield_turn(World(..world, store:))
  let assert Ok(#(_, Finish(..))) = scenario.step(world, NoObservation, opts())
}

pub fn synthetic_false_is_not_a_persistent_yield_test() {
  let model = "gpt-6.3-astra"
  let api = "openai-responses"
  list.each(
    [
      yield_result(
        persistent_run(),
        message.Length,
        "max_output_tokens",
        api,
        model,
      ),
      yield_result(persistent_run(), message.Stop, "interrupted", api, model),
      yield_result(
        persistent_target("other", api),
        message.Stop,
        "completed",
        api,
        "other",
      ),
      yield_result(
        persistent_target(model, "openai-completions"),
        message.Stop,
        "completed",
        "openai-completions",
        model,
      ),
      yield_turn(persistent_target(model, "openai-completions")),
    ],
    fn(world) {
      let assert Ok(#(_, AwaitEffect(planner.RunEndKey(..)))) =
        scenario.step(world, NoObservation, opts())
    },
  )
}
