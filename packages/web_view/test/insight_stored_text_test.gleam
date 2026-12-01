//// The two fixed texts the web sends under a person's name must be the ones
//// `session_view/insight/sent` recognises. `session_view` cannot import this
//// package, so it holds the wording as constants, and this test sees both
//// sides: a change to either wording fails here, and not silently in a view
//// that then credits the person with the web's words.

import gleam/option.{Some}
import session_view/insight/sent
import web_view/review_outbox_rule
import web_view/review_stage_rule
import web_view/thread_send

pub fn the_retry_text_is_the_one_insights_ignores_test() {
  assert thread_send.retry_prompt == sent.retry_text
  assert sent.of_blocks([thread_send.retry_prompt])
    == sent.FixedText(sent.RetryRequest)
}

pub fn every_review_prompt_opens_with_the_words_insights_recognises_test() {
  let none = review_stage_rule.empty()
  let with_verdict = fn(verdict) {
    review_stage_rule.Staging(..none, verdict: Some(verdict))
  }

  [
    review_stage_rule.Approve,
    review_stage_rule.RequestChanges,
    review_stage_rule.Comment,
  ]
  |> list_each(fn(verdict) {
    let assert Ok(text) = review_outbox_rule.compose([], with_verdict(verdict))

    assert sent.of_blocks([text]) == sent.FixedText(sent.ReviewVerdict)
  })
}

/// `gleam/list.each`, spelled here so the test reads top to bottom.
fn list_each(items: List(a), run: fn(a) -> Nil) -> Nil {
  case items {
    [] -> Nil
    [first, ..rest] -> {
      run(first)
      list_each(rest, run)
    }
  }
}
