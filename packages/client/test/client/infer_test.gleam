//// The request behind `cap/infer`: what is recorded, and what a program hears when
//// there is no answer (protocol-change/162).

import client/auxiliary
import client/infer
import core/accounting
import core/clock
import core/json
import core/message
import core/tx
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/stream
import session/session
import storage/storage

fn opened() -> session.Session {
  let assert Ok(opened) = session.open_memory(clock.fixed(at: 1000))
    as "a session in memory"
  opened
}

fn billed() -> accounting.RequestAccounting {
  accounting.from_usage(
    message.Usage(..accounting.zero_usage(), input: 12, total_tokens: 12),
  )
}

fn says(text: String, stop: message.StopReason) -> auxiliary.TypedSummarizer {
  auxiliary.TypedSummarizer(ask: fn(_prompt) {
    Ok(auxiliary.Answer(text, accounting.zero_usage(), billed(), stop))
  })
}

// The phases of the usage rows a session holds.
fn phases(held: session.Session) -> List(json.JsonValue) {
  let assert Ok(rows) = storage.scan_usage(held.store, storage.usage_scan())
    as "the ledger can be read"
  use row <- list.filter_map(rows)
  case row.details {
    Some(json.Object(fields)) -> list.key_find(fields, "phase")
    Some(_) | None -> Error(Nil)
  }
}

pub fn an_answer_is_recorded_and_given_back_test() {
  let held = opened()
  assert infer.answer(says("words", message.Stop), held, "q") == Ok("words")
  assert phases(held) == [json.String("infer")]
}

// The request was billed although nothing can be done with its answer.
pub fn an_answer_that_was_cut_is_refused_and_still_recorded_test() {
  let held = opened()
  let assert Error(why) = infer.answer(says("{\"an", message.Length), held, "q")
    as "a cut answer is no answer"
  assert string.contains(why, "output limit")
  assert phases(held) == [json.String("infer")]
}

// A provider's words can repeat the request, and the request can hold a stranger's.
pub fn a_failed_request_is_recorded_and_its_words_are_kept_back_test() {
  let held = opened()
  let failing =
    auxiliary.TypedSummarizer(ask: fn(_prompt) {
      let error =
        stream.HttpError(
          status: 529,
          api_error_type: "overloaded_error",
          message: "reflects STRANGER",
          retry_after_ms: None,
        )
      Error(auxiliary.Typed(
        failure: auxiliary.Failure("reflects STRANGER", billed()),
        error: Some(error),
      ))
    })
  let assert Error(why) = infer.answer(failing, held, "q") as "no answer"
  assert string.contains(why, "529")
  assert !string.contains(why, "STRANGER")
  assert phases(held) == [json.String("infer")]
}

pub fn an_answer_whose_cost_was_not_written_is_not_used_test() {
  let held = opened()
  let store =
    storage.Storage(..held.store, commit: fn(_handle, _tx) {
      Error(tx.Faulted("injected ledger failure"))
    })
  let assert Error(_) =
    infer.answer(
      says("words", message.Stop),
      session.Session(..held, store:),
      "q",
    )
    as "no answer without its row"
}
