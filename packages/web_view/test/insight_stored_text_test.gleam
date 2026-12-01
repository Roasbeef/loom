//// The two fixed texts the web sends under a person's name must be the ones
//// `session_view/insight/sent` recognises. `session_view` cannot import this
//// package, so it holds the wording as constants, and this test sees both
//// sides: a change to either wording fails here, and not silently in a view
//// that then credits the person with the web's words.

import core/attention
import gleam/list
import gleam/option.{None, Some}
import gleam/string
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

pub fn the_verdict_words_and_headings_are_the_ones_insights_matches_test() {
  assert list.map(
      [
        review_stage_rule.Approve,
        review_stage_rule.RequestChanges,
        review_stage_rule.Comment,
      ],
      review_outbox_rule.verdict_words,
    )
    == sent.review_verdicts

  let files = ["src/a.gleam"]
  let assert Ok(staged) =
    review_stage_rule.comment(
      review_stage_rule.empty(),
      files,
      "src/a.gleam",
      "Cap the wait.",
    )
  let assert Ok(staged) =
    review_stage_rule.find_action(staged, "find-1", 1, attention.Fixed, "Done.")
  let assert Ok(text) = review_outbox_rule.compose(files, staged)

  // The two headings the web writes are the two insights knows.
  list.each(sent.review_sections, fn(heading) {
    assert string.contains(text, heading)
  })
}

pub fn every_staged_shape_is_a_review_prompt_and_never_the_persons_words_test() {
  let files = ["src/a.gleam"]
  let assert Ok(commented) =
    review_stage_rule.comment(
      review_stage_rule.empty(),
      files,
      "src/a.gleam",
      "Never merge to main.",
    )
  let assert Ok(closed) =
    review_stage_rule.find_action(
      review_stage_rule.empty(),
      "find-1",
      1,
      attention.Dismissed,
      "Never delete tests.",
    )
  let both = review_stage_rule.Staging(..commented, finds: closed.finds)

  list.each([commented, closed, both], fn(staging) {
    list.each(
      [None, Some(review_stage_rule.Approve), Some(review_stage_rule.Comment)],
      fn(verdict) {
        let staged = review_stage_rule.Staging(..staging, verdict:)
        let assert Ok(text) = review_outbox_rule.compose(files, staged)

        // The comments are never the person's claimable words.
        let assert sent.ReviewPrompt(_) = sent.of_blocks([text])
        assert sent.words(sent.of_blocks([text])) == ""
      },
    )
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
