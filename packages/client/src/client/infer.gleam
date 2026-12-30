//// The model behind `cap/infer`: one request with no tools for one question
//// (protocol-change/162).
////
//// `codemode/infer` writes the prompt and judges the answer. This module chooses
//// the model, sends the request and records what it cost, which is all that needs
//// a gateway and a session.
////
//// ## Flow
////
//// `door` → `answer` → `auxiliary.record_request` → `cut`
////
//// 1. `door` picks the target once a call comes, through `auxiliary.target`: the
////    role for short summaries, or the session's main model where none is routed.
//// 2. `answer` sends the prompt, and writes the usage row before anything else is
////    done with the reply, because a request is billed whatever becomes of it.
//// 3. `cut` refuses an answer that stopped at its limit.
////
//// ## What a refusal says
////
//// A provider's own words can repeat the request, and the request can hold what a
//// stranger wrote. The program gets the closed label of `auxiliary.error_label`
//// and not those words.

import client/auxiliary
import codemode/infer
import core/message
import gleam/option.{type Option, None, Some}
import gleam/result
import provider/gateway.{type Gateway}
import session/session

/// How long one request may take, in milliseconds.
pub const timeout_ms = 60_000

/// The most tokens in one answer. A model that reasons before it writes spends
/// them on both, so this is well above what the longest answer needs.
pub const max_answer_tokens = 4096

/// The door for a session: its gateway answers and its ledger records.
///
/// ## Examples
///
/// ```gleam
/// // infer.door(settings.gateway, opened)
/// ```
pub fn door(gateway: Gateway, owner: session.Session) -> infer.Door {
  infer.Door(ask: fn(prompt) {
    use target <- result.try(auxiliary.target(gateway))
    auxiliary.typed_gateway_summarizer(
      gateway,
      target,
      timeout_ms:,
      max_output_tokens: Some(max_answer_tokens),
    )
    |> answer(owner, prompt)
  })
}

/// Sends one prompt and records it. A row that can't be written fails the call,
/// so that no answer is used whose cost is not in the ledger.
///
/// ## Examples
///
/// ```gleam
/// // infer.answer(summarizer, session, "Answer one question. ...")
/// ```
pub fn answer(
  asking: auxiliary.TypedSummarizer,
  owner: session.Session,
  prompt: String,
) -> Result(String, String) {
  let answered = asking.ask(prompt)

  // A failed request may have been billed as well, so both carry their cost.
  let accounting = case answered {
    Ok(reply) -> reply.accounting
    Error(failed) -> failed.failure.accounting
  }

  use Nil <- result.try(auxiliary.record_request(owner, accounting, "infer"))

  // An answer that was cut is refused as such. Read as JSON it would only be
  // called malformed, which sends the program's author to the wrong place.
  case answered {
    Error(failed) ->
      Error("the model gave no answer: " <> auxiliary.error_label(failed.error))
    Ok(reply) ->
      case cut(reply.stop_reason) {
        Some(why) -> Error(why)
        None -> Ok(reply.text)
      }
  }
}

/// Why an answer that stopped for this reason can't be whole, if it can't.
fn cut(reason: message.StopReason) -> Option(String) {
  case reason {
    message.Length -> Some("the model's answer stopped at its output limit")
    message.Stop
    | message.Pending
    | message.ToolUse
    | message.Errored
    | message.Aborted
    | message.Deferred -> None
  }
}
