//// The answer's rule and its prompt (protocol-change/120): every kind accepted
//// and refused, Other, the whole-prompt bound, and the prompt text, which must
//// read back as the answer it was made from.

import core/attention.{
  Alternative, Anchor, Ask, AskOpen, Checklist, Choice, Confirm, Fill, Header,
  Multiple, Plain, Question,
}
import core/attention_answer.{Rejection}
import core/clock
import core/ids
import core/json.{type JsonValue}
import gleam/list
import gleam/option.{None}
import gleam/string

fn operation() -> ids.OpId {
  let #(id, _) = ids.mint_op(ids.generator(clock.fixed(at: 5), seed: 9))
  id
}

fn options(labels: List(String)) -> List(attention.Alternative) {
  list.map(labels, fn(label) {
    Alternative(label:, note: None, emphasis: Plain)
  })
}

/// An ask with one question of each kind and one of each fill format.
fn ask() -> attention.Ask {
  Ask(
    header: Header(
      id: "ask-3f9c01a2b4",
      created_at: 1_790_000_000_000,
      routing: attention.ToOwner,
      anchor: Anchor(operation: operation(), step_id: "s", source_index: 0),
      strand: "main",
      parents: [],
    ),
    why: None,
    questions: [
      Question("q1", "Retry?", Confirm, []),
      Question("q2", "Branch?", Choice, options(["main", "topic"])),
      Question(
        "q3",
        "Files?",
        Multiple(min: 1, max: 2),
        options(["a", "b", "c"]),
      ),
      Question("q4", "Which?", Checklist, options(["x", "y"])),
      Question("q5", "Where?", Fill(attention.FilePath), []),
      Question("q6", "How many?", Fill(attention.Number), []),
      Question("q7", "Link?", Fill(attention.Url), []),
      Question("q8", "Say more", Fill(attention.LongText), []),
    ],
    state: AskOpen,
    machine: None,
  )
}

fn good() -> List(#(String, JsonValue)) {
  [
    #("q1", json.Bool(True)),
    #("q2", json.String("topic")),
    #("q3", json.Array([json.String("a"), json.String("c")])),
    #("q4", json.Array([])),
    #("q5", json.String("src/retry.gleam")),
    #("q6", json.String("-12.5")),
    #("q7", json.String("https://example.com/x")),
    #("q8", json.String("A paragraph.\nWith two lines.")),
  ]
}

fn wire(
  answers: List(#(String, JsonValue)),
  other: List(#(String, JsonValue)),
) -> JsonValue {
  json.Object([
    #("answers", json.Object(answers)),
    #("other", json.Object(other)),
  ])
}

/// `good()` with one key's value replaced.
fn with(key: String, value: JsonValue) -> JsonValue {
  wire(
    list.map(good(), fn(entry) {
      case entry.0 == key {
        True -> #(key, value)
        False -> entry
      }
    }),
    [],
  )
}

fn refused_at(key: String, answer: JsonValue) -> Nil {
  let assert Error(Rejection(key: failed, ..)) =
    attention_answer.check(ask(), answer)
    as "the answer is refused"
  assert failed == key
}

pub fn an_answer_of_every_kind_is_accepted_in_question_order_test() {
  let assert Ok(values) = attention_answer.check(ask(), wire(good(), []))
    as "a valid answer"
  assert values
    == [
      #("q1", attention.Yes),
      #("q2", attention.Picked("topic")),
      #("q3", attention.PickedMany(["a", "c"])),
      #("q4", attention.PickedMany([])),
      #("q5", attention.Typed("src/retry.gleam")),
      #("q6", attention.Typed("-12.5")),
      #("q7", attention.Typed("https://example.com/x")),
      #("q8", attention.Typed("A paragraph.\nWith two lines.")),
    ]
}

pub fn other_replaces_any_kind_with_its_text_test() {
  let answers = list.key_set(good(), "q2", json.Null)
  let assert Ok(values) =
    attention_answer.check(
      ask(),
      wire(answers, [#("q2", json.String("Do it in a branch."))]),
    )
    as "an Other answer is accepted"
  assert list.key_find(values, "q2")
    == Ok(attention.Other("Do it in a branch."))
}

pub fn other_needs_text_within_its_bound_test() {
  let answers = list.key_set(good(), "q2", json.Null)
  refused_at("q2", wire(answers, []))
  refused_at("q2", wire(answers, [#("q2", json.String("   "))]))
  refused_at("q2", wire(answers, [#("q2", json.String("a\u{0000}b"))]))
  refused_at(
    "q2",
    wire(answers, [#("q2", json.String(string.repeat("x", 1001)))]),
  )
  let assert Ok(_) =
    attention_answer.check(
      ask(),
      wire(answers, [#("q2", json.String(string.repeat("x", 1000)))]),
    )
    as "the bound itself is accepted"
}

pub fn other_text_beside_a_picked_option_is_refused_test() {
  refused_at("q2", wire(good(), [#("q2", json.String("also"))]))
  refused_at("q9", wire(good(), [#("q9", json.String("stray"))]))
}

pub fn the_keys_are_exactly_the_questions_test() {
  refused_at("q8", wire(list.take(good(), 7), []))
  refused_at("q9", wire(list.append(good(), [#("q9", json.Bool(True))]), []))
  refused_at("answers", json.Object([]))
  refused_at(
    "by",
    json.Object([
      #("answers", json.Object(good())),
      #("by", json.String("owner")),
    ]),
  )
  refused_at("answer", json.Array([]))
}

pub fn a_confirm_takes_a_boolean_only_test() {
  refused_at("q1", with("q1", json.String("yes")))
  let assert Ok(values) =
    attention_answer.check(ask(), with("q1", json.Bool(False)))
    as "no is accepted"
  assert list.key_find(values, "q1") == Ok(attention.No)
}

pub fn a_choice_is_one_label_of_its_options_test() {
  refused_at("q2", with("q2", json.String("elsewhere")))
  refused_at("q2", with("q2", json.Array([json.String("main")])))
  refused_at("q2", with("q2", json.Int(1)))
}

pub fn a_multiple_respects_min_and_max_and_distinctness_test() {
  refused_at("q3", with("q3", json.Array([])))
  refused_at(
    "q3",
    with(
      "q3",
      json.Array([json.String("a"), json.String("b"), json.String("c")]),
    ),
  )
  refused_at("q3", with("q3", json.Array([json.String("a"), json.String("a")])))
  refused_at("q3", with("q3", json.Array([json.String("zzz")])))
  refused_at("q3", with("q3", json.Array([json.Int(1)])))
  refused_at("q3", with("q3", json.String("a")))
}

pub fn a_checklist_may_be_empty_but_not_repeat_or_stray_test() {
  refused_at("q4", with("q4", json.Array([json.String("x"), json.String("x")])))
  refused_at("q4", with("q4", json.Array([json.String("q")])))
}

pub fn a_fill_is_held_to_its_format_test() {
  refused_at("q5", with("q5", json.String("a\nb")))
  refused_at("q5", with("q5", json.String("  ")))
  refused_at("q6", with("q6", json.String("12.")))
  refused_at("q6", with("q6", json.String("1e3")))
  refused_at("q6", with("q6", json.String("--1")))
  refused_at("q6", with("q6", json.String("")))
  refused_at("q7", with("q7", json.String("ftp://example.com")))
  refused_at("q7", with("q7", json.String("https://exa mple.com")))
  refused_at("q7", with("q7", json.String("https://")))
  refused_at("q8", with("q8", json.String("a\u{0000}b")))
  refused_at("q1", with("q1", json.Null))
}

pub fn a_fill_is_held_to_its_size_test() {
  let thousand = string.repeat("a", 1000)
  let assert Ok(_) =
    attention_answer.check(ask(), with("q5", json.String(thousand)))
    as "a thousand bytes of path is the bound"
  refused_at("q5", with("q5", json.String(thousand <> "a")))
  let assert Ok(_) =
    attention_answer.check(
      ask(),
      with("q8", json.String(string.repeat("a", 4000))),
    )
    as "long text takes four thousand"
  refused_at("q8", with("q8", json.String(string.repeat("a", 4001))))
}

pub fn the_whole_prompt_is_bounded_test() {
  // Four long texts fit alone and not together once the object is built.
  let long = json.String(string.repeat("a", 4000))
  let many =
    Ask(
      ..ask(),
      questions: list.map(["q1", "q2", "q3", "q4", "q5"], fn(key) {
        Question(key, "Say", Fill(attention.LongText), [])
      }),
    )
  let answers =
    list.map(["q1", "q2", "q3", "q4", "q5"], fn(key) { #(key, long) })
  let assert Error(Rejection(key: "answer", ..)) =
    attention_answer.check(many, wire(answers, []))
    as "five long texts overrun the prompt"
}

pub fn the_prompt_reads_each_question_with_its_answer_test() {
  let assert Ok(values) =
    attention_answer.check(
      ask(),
      wire(list.key_set(good(), "q2", json.Null), [
        #("q2", json.String("Use a branch.\nNot main.")),
      ]),
    )
    as "a valid answer"
  let text = attention_answer.prompt_text(ask(), values)

  // The words are the questions and the answers, never the wire object, so a
  // transcript shows what the person chose.
  assert text
    == "Answer to your ask ask-3f9c01a2b4.\n\n"
    <> "1. Retry?\n   Yes\n\n"
    <> "2. Branch?\n   Other (not one of the options): Use a branch.\n   Not main.\n\n"
    <> "3. Files?\n   \"a\", \"c\"\n\n"
    <> "4. Which?\n   None of the options\n\n"
    <> "5. Where?\n   src/retry.gleam\n\n"
    <> "6. How many?\n   -12.5\n\n"
    <> "7. Link?\n   https://example.com/x\n\n"
    <> "8. Say more\n   A paragraph.\n   With two lines."
  assert !string.contains(text, "```")
}

pub fn every_kind_of_line_ending_is_indented_under_the_number_test() {
  let assert Ok(values) =
    attention_answer.check(
      ask(),
      wire(list.key_set(good(), "q2", json.Null), [
        #("q2", json.String("one\r\ntwo\rthree\nfour")),
      ]),
    )
    as "a valid answer"
  let text = attention_answer.prompt_text(ask(), values)

  assert string.contains(
    text,
    "Other (not one of the options): one\n   two\n   three\n   four\n",
  )
  assert !string.contains(text, "\r")
}

pub fn a_confirm_answered_no_and_a_picked_label_are_worded_test() {
  let assert Ok(values) =
    attention_answer.check(
      ask(),
      wire(
        good()
          |> list.key_set("q1", json.Bool(False)),
        [],
      ),
    )
    as "a valid answer"
  let text = attention_answer.prompt_text(ask(), values)
  assert string.contains(text, "1. Retry?\n   No\n")
  assert string.contains(text, "2. Branch?\n   \"topic\"\n")
}

pub fn the_prompt_bound_is_the_composers_test() {
  assert attention_answer.max_prompt_bytes == 16_384
}

pub fn a_prompt_is_recognised_by_its_first_line_test() {
  let text = attention_answer.prompt_text(ask(), [#("q1", attention.Yes)])
  assert attention_answer.is_prompt(text)
  assert attention_answer.is_prompt("Answer to your ask ask-3f9c01a2b4.")
}

pub fn text_that_only_resembles_a_prompt_is_not_one_test() {
  assert !attention_answer.is_prompt("")
  assert !attention_answer.is_prompt("Answer to your question.")
  assert !attention_answer.is_prompt("Answer to your ask ask-xyz.")
  assert !attention_answer.is_prompt("Answer to your ask ask-3f9c01a2b4")
  assert !attention_answer.is_prompt(
    "Please read:\nAnswer to your ask ask-3f9c01a2b4.",
  )
}

pub fn the_questions_and_the_answers_are_numbered_alike_test() {
  let assert Ok(values) =
    attention_answer.check(
      ask(),
      wire(list.key_set(good(), "q2", json.Null), [
        #("q2", json.String("Use a branch.\nNot main.")),
      ]),
    )
    as "a valid answer"

  // The number ties an answer to its question, and a later line of an answer
  // stays indented, so a line of the person's cannot read as the next number.
  assert attention_answer.question_words(ask())
    == "1. Retry?\n\n2. Branch?\n\n3. Files?\n\n4. Which?\n\n"
    <> "5. Where?\n\n6. How many?\n\n7. Link?\n\n8. Say more"
  assert attention_answer.answers_words(ask(), values)
    == "1. Yes\n\n"
    <> "2. Other (not one of the options): Use a branch.\n   Not main.\n\n"
    <> "3. \"a\", \"c\"\n\n4. None of the options\n\n5. src/retry.gleam\n\n"
    <> "6. -12.5\n\n7. https://example.com/x\n\n"
    <> "8. A paragraph.\n   With two lines."
}

pub fn a_question_with_no_value_reads_no_answer_test() {
  assert attention_answer.answers_words(ask(), [#("q1", attention.No)])
    |> string.starts_with("1. No\n\n2. (no answer)")
}

/// The five characters, besides CR and LF, that Unicode makes a mandatory line
/// break (UAX 14: BK is VT, FF, LS and PS; NL is NEL).
fn breaks() -> List(String) {
  ["\u{0085}", "\u{000B}", "\u{000C}", "\u{2028}", "\u{2029}"]
}

fn one_question(
  prompt: String,
  kind: attention.Kind,
  labels: List(String),
) -> attention.Ask {
  Ask(
    header: Header(
      id: "ask-3f9c01a2b4",
      created_at: 1_790_000_000_000,
      routing: attention.ToOwner,
      anchor: Anchor(operation: operation(), step_id: "s", source_index: 0),
      strand: "main",
      parents: [],
    ),
    why: None,
    questions: [Question("q1", prompt, kind, options(labels))],
    state: AskOpen,
    machine: None,
  )
}

pub fn a_break_in_an_other_answer_stays_indented_under_its_number_test() {
  list.each(breaks(), fn(mark) {
    let one = one_question("Q", Choice, ["a"])
    let values = [#("q1", attention.Other("a" <> mark <> "1. fake"))]

    assert attention_answer.answers_words(one, values)
      == "1. Other (not one of the options): a\n   1. fake"
  })
}

pub fn a_break_in_a_long_text_stays_indented_under_its_number_test() {
  list.each(breaks(), fn(mark) {
    let one = one_question("Q", Fill(attention.LongText), [])
    let values = [#("q1", attention.Typed("a" <> mark <> "2. x"))]

    assert attention_answer.answers_words(one, values) == "1. a\n   2. x"
  })
}

pub fn a_break_in_a_label_stays_indented_under_its_number_test() {
  list.each(breaks(), fn(mark) {
    let label = "lab" <> mark <> "2. z"
    let one = one_question("Q", Choice, [label])
    let values = [#("q1", attention.Picked(label))]

    assert attention_answer.answers_words(one, values) == "1. \"lab\n   2. z\""
  })
}

pub fn a_break_in_a_question_stays_indented_under_its_number_test() {
  list.each(breaks(), fn(mark) {
    let one = one_question("Q" <> mark <> "2. Q", Confirm, [])

    assert attention_answer.question_words(one) == "1. Q\n   2. Q"
  })
}

pub fn a_prompt_with_these_breaks_is_what_it_was_byte_for_byte_test() {
  let prompt = fn(mark: String) {
    let one = one_question("Q", Choice, ["a"])
    let values = [#("q1", attention.Other("a" <> mark <> "1. fake"))]

    // The values are ones `check` accepts, so the prompt is a real delivery.
    assert attention_answer.check(one, attention.answer_object(values))
      == Ok(values)
    attention_answer.prompt_text(one, values)
  }

  // Written by hand: the text is delivered as it is, with the character in it.
  assert prompt("\u{0085}")
    == "Answer to your ask ask-3f9c01a2b4.\n\n1. Q\n   Other (not one of the options): a\u{0085}1. fake"
  assert prompt("\u{000B}")
    == "Answer to your ask ask-3f9c01a2b4.\n\n1. Q\n   Other (not one of the options): a\u{000B}1. fake"
  assert prompt("\u{000C}")
    == "Answer to your ask ask-3f9c01a2b4.\n\n1. Q\n   Other (not one of the options): a\u{000C}1. fake"
  assert prompt("\u{2028}")
    == "Answer to your ask ask-3f9c01a2b4.\n\n1. Q\n   Other (not one of the options): a\u{2028}1. fake"
  assert prompt("\u{2029}")
    == "Answer to your ask ask-3f9c01a2b4.\n\n1. Q\n   Other (not one of the options): a\u{2029}1. fake"
}
