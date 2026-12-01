//// The part of a message a person sent, the word check for decisions, the
//// repeated-paragraph rule's pieces and the time words.

import gleam/string
import qcheck
import session_view/insight/repeat
import session_view/insight/sent
import session_view/insight/when
import session_view/insight/words

const sweep_seed = 20_261_131

const answer_text =
  "Answer to your ask ask-0123456789.\n\n1. Never delete tests?\n   Yes"

pub fn plain_text_is_sent_in_full_test() {
  assert sent.of_text("please merge it") == sent.Words("please merge it")
  assert sent.of_text("  padded \n") == sent.Words("padded")
}

pub fn an_answer_to_an_ask_holds_no_words_test() {
  assert sent.of_text(answer_text) == sent.AskAnswer
  assert sent.words(sent.of_text(answer_text)) == ""
}

pub fn only_the_first_line_decides_whether_it_is_an_answer_test() {
  // A person who pastes the lead mid-message sent an ordinary message.
  let text = "see this:\nAnswer to your ask ask-0123456789.\n1. Q?\n   Yes"

  assert sent.of_text(text) == sent.Words(text)
}

pub fn a_skill_command_keeps_only_what_precedes_the_document_test() {
  let command =
    "/review be quick\n\nSkill instructions from \"/a/skill.md\":\n\nNever merge to main."

  assert sent.of_text(command) == sent.Words("/review be quick")
}

pub fn a_skill_marker_with_nothing_before_it_leaves_no_words_test() {
  assert sent.of_text("Skill instructions from \"x\":\nbody") == sent.Words("")
}

pub fn the_cut_only_removes_words_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))

  qcheck.run(config, qcheck.string(), fn(text) {
    let kept = sent.words(sent.of_text(text))

    assert string.length(kept) <= string.length(text)
    assert string.contains(text, kept)
  })
}

pub fn words_trip_on_a_person_and_a_decision_in_any_order_test() {
  assert words.decides_for_person("The merge was approved by the owner", [])
  assert words.decides_for_person("You asked for a fix", [])
  assert words.decides_for_person("Blocked pending the owner's approval", [])
  assert words.decides_for_person("The user ruled out option B", [])
  assert words.decides_for_person("Alice wanted a smaller patch", ["Alice"])
}

pub fn words_do_not_trip_on_one_side_alone_test() {
  assert !words.decides_for_person("The agent chose option B", [])
  assert !words.decides_for_person("The owner is away", [])
  assert !words.decides_for_person("Open the directory listing", [])
  assert !words.decides_for_person("The rule is out of date", [])
}

pub fn words_know_the_harmless_over_trip_the_design_names_test() {
  assert words.decides_for_person("the page the user requested", [])
}

pub fn quotes_compare_after_whitespace_is_normalized_test() {
  assert words.contains_quote("one  two\nthree", "two three")
  assert !words.contains_quote("one two", "")
  assert !words.contains_quote("one two", "One two")
  assert words.normalize("  a\n\n  b\tc ") == "a b c"
}

pub fn units_cut_paragraphs_and_list_items_test() {
  assert repeat.units("one\ntwo\n\n- a\n- b\n1. c")
    == ["one\ntwo", "", "- a", "- b", "1. c"]
  assert string.join(repeat.units("x\n\n\ny"), "\n") == "x\n\n\ny"
}

pub fn a_long_repeated_paragraph_points_back_test() {
  let paragraph = "The retry loop was reading the stale cursor after a rewind."
  let seen =
    repeat.remember(repeat.none(), paragraph, repeat.Sighting(0, "r2", 5))

  assert repeat.mark(paragraph, seen, 0) == "[repeated from record r2]"
  assert repeat.mark("new text\n\n" <> paragraph, seen, 0)
    == "new text\n\n[repeated from record r2]"
}

pub fn a_repeat_from_an_earlier_part_points_to_its_time_test() {
  let paragraph = "The retry loop was reading the stale cursor after a rewind."
  let seen =
    repeat.remember(
      repeat.none(),
      paragraph,
      repeat.Sighting(-1, "", 1_796_049_600_000),
    )

  assert repeat.mark(paragraph, seen, 0) == "[repeated from Nov 30 14:40]"
}

pub fn a_short_paragraph_is_never_marked_test() {
  let seen =
    repeat.remember(repeat.none(), "ok, done.", repeat.Sighting(0, "r1", 0))

  assert seen == repeat.none()
  assert repeat.mark("ok, done.", seen, 0) == "ok, done."
}

pub fn the_first_sighting_wins_test() {
  let paragraph = "A paragraph that is long enough to be remembered, once."
  let first = repeat.Sighting(0, "r1", 0)
  let seen =
    repeat.remember(repeat.none(), paragraph, first)
    |> repeat.remember(paragraph, repeat.Sighting(0, "r9", 0))

  assert repeat.mark(paragraph, seen, 0) == "[repeated from record r1]"
}

pub fn time_words_are_utc_dates_test() {
  assert when.words(0) == "Jan 01 00:00"
  assert when.words(1_796_049_600_000) == "Nov 30 14:40"
  assert when.words(-5) == "Jan 01 00:00"
  assert when.words(1_709_208_000_000) == "Feb 29 12:00"
}
