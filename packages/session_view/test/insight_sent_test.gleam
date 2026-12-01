//// The part of a message a person sent, the word check for decisions, the
//// repeated-paragraph rule's pieces and the time words.

import gleam/list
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
  assert !words.decides_for_person("The user agent string changed", [])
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

pub fn a_strong_person_word_trips_alone_and_a_weak_one_needs_a_decision_test() {
  assert words.decides_for_person("The owner is away", [])
  assert words.decides_for_person("Run it if you like", [])
  assert !words.decides_for_person("The human readable log", [])
  assert words.decides_for_person("The maintainer picked option B", [])
  assert words.decides_for_person("People preferred the short form", [])
  assert words.decides_for_person("The reviewer said ship it", [])
}

pub fn the_new_decision_words_trip_with_a_weak_person_test() {
  list.each(
    [
      "the user confirmed it", "the operator accepted it", "the user agreed",
      "the human rejected it", "the user signed off",
      "the operator gave the go ahead", "the user insisted on it",
      "the user's permission was needed", "the user's instruction was clear",
    ],
    fn(text) {
      assert words.decides_for_person(text, [])
    },
  )
}

pub fn unicode_punctuation_and_hidden_characters_cannot_hide_a_word_test() {
  // A zero-width space inside the word neither splits nor joins it.
  assert words.decides_for_person("the own\u{200B}er is away", [])
  // A curly apostrophe and a no-break space split like their ASCII forms.
  assert words.decides_for_person("the owner\u{2019}s call", [])
  assert words.decides_for_person("the\u{00A0}owner\u{3000}decided", [])
  assert words.decides_for_person("the user\u{2060} approved", [])
}

pub fn names_and_principal_ids_are_whole_word_sequences_test() {
  let names = ["Alice Smith", "principal-bob", "Cy"]

  assert words.decides_for_person("Alice Smith merged it", names)
  assert !words.decides_for_person("Alice merged it", names)
  assert !words.decides_for_person("Smith merged it", names)
  assert words.decides_for_person("principal-bob merged it", names)
  assert words.decides_for_person("Cy merged it", names)
  assert !words.decides_for_person("Cyan merged it", names)
}

pub fn owner_beside_a_technical_word_needs_a_decision_word_test() {
  // The technical sense alone does not trip.
  assert !words.decides_for_person("The lock owner is a goroutine", [])
  assert !words.decides_for_person("The file owner is root", [])
  assert !words.decides_for_person("The process owner changed to nobody", [])
  assert !words.decides_for_person("It tests the mutex owner", [])
  assert !words.decides_for_person("The owners table has an index", [])
}

pub fn owner_beside_a_technical_word_still_trips_with_a_decision_word_test() {
  assert words.decides_for_person("The lock owner approved it", [])
  assert words.decides_for_person("The file owner wanted a rollback", [])
}

pub fn a_plain_owner_still_trips_alone_even_near_a_technical_one_test() {
  assert words.decides_for_person("The owner is away", [])
  assert words.decides_for_person("The lock is held, and the owner is away", [])
  assert words.decides_for_person("Ask the owner of this repo", [])
}

pub fn the_modifier_letter_apostrophe_splits_a_word_test() {
  assert words.tokens("owner\u{02BC}s") == ["owner", "s"]
  assert words.decides_for_person("the owner\u{02BC}s call", [])
}

pub fn principal_ids_that_are_ordinary_words_match_only_whole_words_test() {
  // The daemon lets an owner pick any 1 to 128 ASCII identifier bytes, so an
  // id can be an ordinary word, or a run of words joined by - _ and .
  assert words.decides_for_person("alice merged it", ["alice"])
  assert !words.decides_for_person("a malice merged it", ["alice"])
  assert !words.decides_for_person("alices merged it", ["alice"])
  assert words.decides_for_person("ops-bot merged it", ["ops-bot"])
  assert words.decides_for_person("ops bot merged it", ["ops-bot"])
  assert !words.decides_for_person("bot ops merged it", ["ops-bot"])
}

pub fn a_display_name_that_is_an_ordinary_word_still_trips_test() {
  // A known over-catch: nothing tells a name from a word, so a person called
  // Will trips on any "will".
  assert words.decides_for_person("this will pass", ["Will"])
}

pub fn passive_wording_with_no_person_is_not_caught_test() {
  // A known limit. Section 10 of the design note measures it.
  assert !words.decides_for_person("The merge was approved", [])
  assert !words.decides_for_person("Option B was chosen", [])
}

pub fn blocks_are_reduced_one_by_one_and_joined_after_test() {
  assert sent.of_blocks(["hello", "world"]) == sent.Words("hello\nworld")

  // A skill marker in the second block cuts only that block.
  let second = "/review x\n\nSkill instructions from \"a\":\n\nNever merge."

  assert sent.of_blocks(["first words", second])
    == sent.Words("first words\n/review x")
  // And a marker in the first block does not hide the second block's words.
  let first = "/review x\n\nSkill instructions from \"a\":\n\nNever merge."

  assert sent.of_blocks([first, "second words"])
    == sent.Words("/review x\nsecond words")
}

pub fn blocks_the_acp_bridge_adds_are_not_the_persons_words_test() {
  let file = "Attached file:///a.txt:\n\nNever merge to main."
  let link = "Referenced resource notes: file:///notes.md"

  assert sent.of_blocks(["fix the bug", file, link])
    == sent.Words("fix the bug")
  assert sent.attached(["fix the bug", file, link]) == [file, link]
  assert sent.of_blocks([file]) == sent.Words("")
}

pub fn the_webs_two_fixed_texts_are_not_the_persons_words_test() {
  assert sent.of_blocks([sent.retry_text]) == sent.FixedText(sent.RetryRequest)
  assert sent.of_blocks(["I reviewed your changes. Verdict: approved."])
    == sent.FixedText(sent.ReviewVerdict)
  // Anything else with the same words is the person's.
  assert sent.of_blocks([sent.retry_text <> " Also run the linter."])
    == sent.Words(sent.retry_text <> " Also run the linter.")
}

pub fn the_reviews_sections_are_kept_but_are_never_the_persons_words_test() {
  let text =
    "I reviewed your changes. Verdict: changes requested.\n\nFile comments:\n\nsrc/a.gleam:\nCap the wait."

  assert sent.of_blocks([text])
    == sent.ReviewPrompt("File comments:\n\nsrc/a.gleam:\nCap the wait.")
  assert sent.words(sent.of_blocks([text])) == ""
  assert sent.of_blocks([
      "I reviewed your changes.\n\nFinds I closed:\n\nfind-1: fixed.",
    ])
    == sent.ReviewPrompt("Finds I closed:\n\nfind-1: fixed.")
}

pub fn the_same_sentence_without_the_webs_shape_is_the_persons_test() {
  // More on the first line.
  let more = "I reviewed your changes. They are fine, ship it."

  assert sent.of_blocks([more]) == sent.Words(more)

  // A verdict the web never writes.
  let odd = "I reviewed your changes. Verdict: perfect."

  assert sent.of_blocks([odd]) == sent.Words(odd)

  // A first line that is right followed by words that are no section.
  let plain = "I reviewed your changes.\n\nNever merge to main."

  assert sent.of_blocks([plain]) == sent.Words(plain)

  // Another block beside it, so the message is not the web's alone.
  assert sent.of_blocks(["I reviewed your changes.", "and also do x"])
    == sent.Words("I reviewed your changes.\nand also do x")
}
