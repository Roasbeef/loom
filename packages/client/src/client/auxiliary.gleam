//// The harness's own single-prompt model requests, and the ledger row each
//// one leaves behind.
////
//// ## Flow
////
//// `target` → `gateway_summarizer` or `capped_gateway_summarizer` →
//// `bound_gateway_summarizer` → `record_request`; a caller that needs the
//// provider's typed error asks `typed_gateway_summarizer` and logs it
//// through `error_label`.
////
//// 1. `target` picks the identity a request dispatches to: the `Summarize`
////    role when the catalogue routes one, the resolved main entry otherwise.
//// 2. `gateway_summarizer` and `capped_gateway_summarizer` turn that target
////    into a `Summarizer` through `bound_gateway_summarizer`, whose request
////    sends one prompt and awaits its terminal event.
//// 3. `bound_gateway_summarizer` is the one copy of the request, timeout and
////    drain logic. It returns the failure with the provider's typed error
////    beside it (`Typed`); `gateway_summarizer` and
////    `capped_gateway_summarizer` wrap it with `untyped`, which drops the
////    error and keeps today's `Failure`, so no existing caller changes.
//// 4. A caller that kept the answer's accounting commits it with
////    `record_request`, so the cost lands in the session ledger where the
////    session lives.
////
//// # Why a seam rather than a gateway call
////
//// The block summaries and the glance loop each ask a cheap model one
//// question and want a line or two back. Both reach the provider through a
//// `Summarizer` and not through the gateway directly, which is what lets a
//// test script every answer and failure without a network. `ask` is total:
//// it returns a typed `Failure` and does not crash, and it has already
//// decided which identity the prompt dispatches to.
////
//// # Accounting survives both outcomes
////
//// Both success and failure carry the full request accounting, including
//// every fallback attempt, and the final response's usage stays separate
//// from it. A local refusal before dispatch has no remote attempts and so
//// writes no ledger row.

import client/internal/ffi_os
import core/accounting
import core/clock
import core/entry
import core/ids
import core/json
import core/message.{type AgentMessage, type Usage}
import core/tx.{InsertUsage, Tx}
import core/usage_evidence
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import provider/gateway as provider_gateway
import provider/internal/error_code
import provider/model.{type RequestTarget, ForResolved, ForRole}
import provider/stream
import session/session
import storage/storage

/// The final model response and the accounting of its complete request.
pub type Answer {
  /// A successful answer whose context usage remains the final attempt.
  Answer(
    /// The final response's text.
    text: String,
    /// The final attempt's usage, suitable for context estimation.
    usage: Usage,
    /// All attempts consumed by the logical request.
    accounting: accounting.RequestAccounting,
    /// Why the final response ended, as the provider reported it, so a
    /// caller can tell an answer cut at an output limit (`Length`) from
    /// one the model finished (`Stop`) before trusting its text.
    stop_reason: message.StopReason,
  )
}

/// A failed request's diagnostic and consumption, retained independently.
pub type Failure {
  /// The diagnostic may be displayed; accounting remains a typed ledger input.
  Failure(
    /// A redacted explanation of why no answer was produced.
    reason: String,
    /// All observations retained before the request failed.
    accounting: accounting.RequestAccounting,
  )
}

/// A failure together with the provider's typed error, when there is one.
///
/// `error` is the terminal's `ProviderError`. It is `None` for a timeout and
/// for a lost drain proof, which have none: the request was cut off locally,
/// and what the provider billed is unknown.
pub type Typed {
  Typed(
    /// The failure every caller already receives.
    failure: Failure,
    /// The provider's error, which carries provider text. It must never be
    /// logged whole; `error_label` is the log form.
    error: Option(stream.ProviderError),
  )
}

/// The typed form of `Summarizer`: the same request, with `Typed` failures.
pub type TypedSummarizer {
  TypedSummarizer(
    /// Dispatches one prompt and returns its answer or typed failure.
    ask: fn(String) -> Result(Answer, Typed),
  )
}

/// The whole provider surface of an auxiliary request: one prompt in, one
/// settled answer out.
///
/// Constructor invariants: `ask` is total, returning a typed `Failure`
/// rather than crashing, and it has already decided which identity the
/// prompt dispatches to (`target`). Production fills it with
/// `gateway_summarizer`; a test fills it with a script and the caller cannot
/// tell the difference.
pub type Summarizer {
  /// The request retains accounting on either result branch.
  Summarizer(
    /// Dispatches one prompt and returns its final answer or failure report.
    ask: fn(String) -> Result(Answer, Failure),
  )
}

/// How long one provider turn may take, in milliseconds.
pub const default_timeout_ms = 300_000

/// Commits one auxiliary provider request's aggregate and bounded metadata.
/// Local refusals with no remote attempts write no ledger row. A commit
/// failure returns before callers may publish the summary derived from it.
///
/// ## Examples
///
/// ```gleam
/// assert auxiliary.record_request(session, accounting.empty(), "glance") == Ok(Nil)
/// ```
@internal
pub fn record_request(
  owner: session.Session,
  report: accounting.RequestAccounting,
  phase: String,
) -> Result(Nil, String) {
  use <- bool.guard(when: accounting.attempts(report) == 0, return: Ok(Nil))
  let generator =
    ids.generator(
      clock.from_function(ffi_os.system_time_ms),
      seed: ffi_os.unique_positive_integer(),
    )
  let #(id, _generator) = ids.mint_usage(generator)
  let row =
    entry.UsageRow(
      id:,
      seq: 0,
      entry_id: None,
      adjustment: False,
      usage: accounting.total(report),
      details: Some(
        accounting.details(report, [#("phase", json.String(phase))]),
      ),
    )
  storage.commit(owner.store, Tx(writes: [InsertUsage(row)], expected: []))
  |> result.map(fn(_committed) { Nil })
  |> result.map_error(fn(error) {
    "the request usage row did not commit: " <> string.inspect(error)
  })
}

/// Which identity an auxiliary request dispatches to: the `Summarize` role
/// when the catalogue routes one, and the resolved main entry otherwise.
///
/// The summary path's exact arrangement (`client/wiring`'s
/// `summary_target`), and for its reason: routing a one-line summary to a
/// cheap model is what the role exists for, and there is no durable
/// identity contract to honour, because the result is published as text and
/// not as a response attributed to a model.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.target(gateway) == model.ForRole(model.Summarize, option.None)
/// ```
///
pub fn target(
  gateway: provider_gateway.Gateway,
) -> Result(RequestTarget, String) {
  case provider_gateway.resolve(gateway, model.Summarize) {
    Ok(_routed) -> Ok(ForRole(role: model.Summarize, thinking: None))
    Error(_missing) ->
      provider_gateway.resolve(gateway, model.Main)
      |> result.map(fn(resolved) { ForResolved(resolved:) })
      |> result.replace_error(
        "the catalogue routes neither a summarize nor a main model",
      )
  }
}

/// The production summarizer: one prompt becomes one provider request on
/// `target`, awaited to its terminal event.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.gateway_summarizer(gateway, target, timeout_ms: 300_000)
/// ```
///
pub fn gateway_summarizer(
  gateway: provider_gateway.Gateway,
  target: RequestTarget,
  timeout_ms timeout_ms: Int,
) -> Summarizer {
  untyped(bound_gateway_summarizer(gateway, target, timeout_ms, None))
}

/// `gateway_summarizer` with the answer capped at `max_output_tokens`, for
/// a caller whose answer is a line or two and who pays for the request on
/// every refresh. The cap is sent as the request's own output ceiling, so
/// it overrides the resolved model's default rather than truncating after
/// the fact.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.capped_gateway_summarizer(gateway, target, timeout_ms: 30_000,
/// //   max_output_tokens: 160)
/// ```
///
pub fn capped_gateway_summarizer(
  gateway: provider_gateway.Gateway,
  target: RequestTarget,
  timeout_ms timeout_ms: Int,
  max_output_tokens max_output_tokens: Int,
) -> Summarizer {
  untyped(bound_gateway_summarizer(
    gateway,
    target,
    timeout_ms,
    Some(max_output_tokens),
  ))
}

/// The typed summarizer for a caller that classifies failures: one prompt
/// becomes one provider request on `target`, answer capped at
/// `max_output_tokens` when given, and a failure carries the provider's
/// typed error. The timeout, drain and cancellation behaviour is the same
/// code `gateway_summarizer` runs.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.typed_gateway_summarizer(gateway, target, timeout_ms: 30_000,
/// //   max_output_tokens: option.Some(4096))
/// ```
///
pub fn typed_gateway_summarizer(
  gateway: provider_gateway.Gateway,
  target: RequestTarget,
  timeout_ms timeout_ms: Int,
  max_output_tokens max_output_tokens: Option(Int),
) -> TypedSummarizer {
  bound_gateway_summarizer(gateway, target, timeout_ms, max_output_tokens)
}

/// Why an answer its caller could not use was refused, for the log. An
/// answer that stopped at its output cap says so, because a model that
/// reasons with thinking off can spend the whole cap before it writes a word,
/// and "empty" or "not usable" alone sends the reader looking at the prompt.
/// Any other answer gets the caller's own words.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.unusable(cut_answer, "the summarizer's answer was empty")
/// // == "the summarizer's answer stopped at its output cap"
/// ```
///
pub fn unusable(answer: Answer, otherwise: String) -> String {
  // Only a cap stop explains itself; every other stop keeps the caller's words.
  case answer.stop_reason {
    message.Length -> "the summarizer's answer stopped at its output cap"
    message.Stop
    | message.Pending
    | message.ToolUse
    | message.Errored
    | message.Aborted
    | message.Deferred -> otherwise
  }
}

/// Drops the typed error, leaving the `Failure` every existing caller reads.
///
/// ## Examples
///
/// ```gleam
/// // auxiliary.untyped(typed).ask("prompt") returns Error(Failure(..))
/// ```
///
pub fn untyped(typed: TypedSummarizer) -> Summarizer {
  let ask = typed.ask
  Summarizer(ask: fn(prompt) {
    ask(prompt)
    |> result.map_error(fn(failed) { failed.failure })
  })
}

/// Builds a summarizer driven by a provider gateway with a timeout and token
/// limit. This is the only copy of the request, timeout and drain logic.
fn bound_gateway_summarizer(
  gateway: provider_gateway.Gateway,
  target: RequestTarget,
  timeout_ms: Int,
  max_output_tokens: Option(Int),
) -> TypedSummarizer {
  TypedSummarizer(ask: fn(prompt) {
    let stream.PreparedStream(handle:, begin:) =
      provider_gateway.prepare(
        gateway,
        model.ProviderRequest(
          target:,
          system: None,
          messages: [user(prompt)],
          tools: [],
          max_output_tokens:,
        ),
      )

    // The timeout path cannot reconstruct an exit reason after a fast owner
    // has gone. Retaining the monitor before begin makes the later drain wait
    // an observation of the real exit rather than a `noproc` guess.
    let drain_witness = stream.watch_drain(handle)
    begin()

    // Await the terminal result within the configured timeout.
    case stream.await_terminal(handle, within: timeout_ms) {
      Error(Nil) -> {
        stream.cancel(handle)

        // A caller may issue the next billable request as soon as this call
        // returns. A timeout ends the receive, not the work; keep this step
        // private until the old provider subtree is gone.
        case stream.await_drain_forever(drain_witness) {
          stream.Drained ->
            Error(untyped_failure(
              "the model did not answer inside the timeout",
              timeout_accounting(handle),
            ))
          stream.TimedOut | stream.ProofLost -> {
            process.kill(process.self())
            Error(untyped_failure(
              "the provider owner exited without proving drain",
              unknown_accounting(),
            ))
          }
        }
      }
      Ok(#(_deltas, stream.Failed(error:, accounting: report))) -> {
        stream.release_drain(drain_witness)
        Error(Typed(
          failure: Failure(stream.describe_error(error), report),
          error: Some(error),
        ))
      }
      Ok(#(_deltas, stream.Delta(..))) -> {
        stream.release_drain(drain_witness)
        Error(untyped_failure(
          "the stream ended on a delta, which cannot happen",
          unknown_accounting(),
        ))
      }
      Ok(#(_deltas, stream.Settled(message:, accounting: report))) -> {
        stream.release_drain(drain_witness)
        let settled = stream.message(message)
        Ok(Answer(
          text: settled_text(settled),
          usage: final_usage(settled),
          accounting: report,
          stop_reason: final_stop_reason(settled),
        ))
      }
    }
  })
}

/// A failure the provider authored no error for.
fn untyped_failure(
  reason: String,
  report: accounting.RequestAccounting,
) -> Typed {
  Typed(failure: Failure(reason, report), error: None)
}

/// The closed, log-safe description of a typed failure: a fixed kind, the
/// HTTP status number, the provider's error type only when it is in the fixed
/// vocabulary of `error_code` (otherwise `other`), and the retry advice.
///
/// It never contains the error's `message`, which is provider text that can
/// reflect the request, and never a printed `ProviderError`. A request cut
/// off locally (a timeout, a lost drain proof) has no error and is `local`.
///
/// ## Examples
///
/// ```gleam
/// assert auxiliary.error_label(option.None) == "kind=local"
/// ```
///
pub fn error_label(error: Option(stream.ProviderError)) -> String {
  case error {
    None -> "kind=local"
    Some(found) -> provider_label(found)
  }
}

/// The label of one provider error, looking through its context envelope.
fn provider_label(error: stream.ProviderError) -> String {
  case error {
    stream.WithContext(inner, _) -> provider_label(inner)
    stream.HttpError(status:, api_error_type:, message: _, retry_after_ms:) ->
      "kind=http status="
      <> int.to_string(status)
      <> " type="
      <> closed_type(api_error_type)
      <> " retry_after_ms="
      <> advice(retry_after_ms)
    stream.StreamError(api_error_type:, message: _, retry_after_ms:) ->
      "kind=stream type="
      <> closed_type(api_error_type)
      <> " retry_after_ms="
      <> advice(retry_after_ms)
    stream.ProviderCancelled -> "kind=cancelled"
    stream.CancellationUnconfirmed -> "kind=cancellation_unconfirmed"
    stream.DrainProofLost -> "kind=drain_proof_lost"
    stream.TransportFailed(reason: _) -> "kind=transport"
    stream.StreamDisconnected(context: _) -> "kind=disconnected"
    stream.MalformedStream(report: _) -> "kind=malformed"
    stream.RecoverableStreamCorruption(report: _) -> "kind=recoverable"
    stream.UnmappedStopReason(raw: _) -> "kind=unmapped_stop"
    stream.NoIdentity(role: _) -> "kind=no_identity"
    stream.UnknownProvider(provider: _) -> "kind=unknown_provider"
    stream.NoSecret(provider: _, secret_name: _) -> "kind=no_secret"
  }
}

/// An error type from the fixed vocabulary, or `other`.
fn closed_type(code: String) -> String {
  case error_code.is_permanent(code) {
    True -> code
    False -> "other"
  }
}

/// Retry advice as a number of milliseconds, or `none`.
fn advice(retry_after_ms: Option(Int)) -> String {
  case retry_after_ms {
    Some(ms) -> int.to_string(ms)
    None -> "none"
  }
}

/// Recovers request accounting from a terminal stream handle or defaults to unknown.
/// Drain orders the terminal publication before owner exit. A local timeout
/// may therefore retain the gateway's report even though it refuses the answer.
fn timeout_accounting(
  handle: stream.StreamHandle,
) -> accounting.RequestAccounting {
  case stream.await_terminal(handle, within: 0) {
    Ok(#(_, stream.Settled(accounting: report, ..)))
    | Ok(#(_, stream.Failed(accounting: report, ..))) -> report
    Ok(#(_, stream.Delta(..))) | Error(Nil) -> unknown_accounting()
  }
}

// A lost remote terminal cannot establish zero consumption.
fn unknown_accounting() -> accounting.RequestAccounting {
  accounting.from_usage(accounting.unknown_usage(usage_evidence.Other))
}

/// Extracts context usage from a settled message or falls back to unknown accounting.
/// The settled response owns context usage, independently of fallback totals.
fn final_usage(settled: AgentMessage) -> Usage {
  case settled {
    message.AssistantMessage(usage:, ..) -> usage
    message.UserMessage(..)
    | message.ToolResultMessage(..)
    | message.CustomMessage(..) -> accounting.total(unknown_accounting())
  }
}

/// How the settled response ended. The settled wrapper guarantees an
/// assistant message, so the other arms are unreachable and read as a
/// failed request rather than as a finished answer.
fn final_stop_reason(settled: AgentMessage) -> message.StopReason {
  case settled {
    message.AssistantMessage(stop_reason:, ..) -> stop_reason
    message.UserMessage(..)
    | message.ToolResultMessage(..)
    | message.CustomMessage(..) -> message.Errored
  }
}

/// Wraps prompt text in a single user message block.
fn user(text: String) -> AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

/// Joins all assistant text blocks from a settled message into a single string.
fn settled_text(settled: AgentMessage) -> String {
  case settled {
    message.AssistantMessage(content:, ..) ->
      content
      |> list.filter_map(fn(block) {
        case block {
          message.AssistantText(text:, ..) -> Ok(text)
          message.AssistantThinking(..) | message.AssistantToolCall(..) ->
            Error(Nil)
        }
      })
      |> string.join("\n")
    message.UserMessage(..)
    | message.ToolResultMessage(..)
    | message.CustomMessage(..) -> ""
  }
}
