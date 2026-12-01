//// Which message answered an ask: the genuine delivery is found, and every
//// look-alike gives no row. The answer text comes from the real
//// `attention_answer.prompt_text`, so the tests fail if the module stops
//// matching what the daemon delivers.

import core/attention.{
  type Ask, Checklist, Choice, Confirm, Fill, Multiple, No, Other, Picked,
  PickedMany, Question, Typed, Yes,
}
import core/attention_answer
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import insight_asked_support as support
import insight_support as base
import session_view/insight/asked.{Asked, Open, Unmatched}
import session_view/insight/assemble
import session_view/insight/input
import session_view/insight/record
import session_view/insight/state

const owner = "owner-1"

/// A two-question ask, answered Yes and "b" by the owner.
fn done() -> Ask {
  support.answered(
    support.ask(support.id),
    [#("q1", Yes), #("q2", Picked("b"))],
    owner,
  )
}

fn text_of(one: Ask) -> String {
  let assert attention.Answered(answer:, ..) = one.state as "an answered ask"
  attention_answer.prompt_text(one, answer.values)
}

/// What an ask with no row in a given history looks like.
fn nothing(unmatched: Int, open: Int) -> asked.Asked {
  Asked([], Open(open), Unmatched(unmatched))
}

fn message_of(got: asked.Asked) -> List(String) {
  list.map(got.chosen, fn(one) { one.message })
}

pub fn the_delivery_is_found_with_its_principal_and_name_test() {
  let one = done()
  let got = asked.of([one], [support.delivery(1, owner, text_of(one))])

  assert got
    == Asked(
      [
        assemble.Chosen(
          ask: support.id,
          principal: owner,
          name: "Amy",
          question: "1. Retry?\n\n2. Branch?",
          answer: "1. Yes\n\n2. \"b\"",
          message: "e1",
        ),
      ],
      Open(0),
      Unmatched(0),
    )
}

pub fn every_kind_of_value_is_matched_test() {
  let questions = [
    Question("q1", "Retry?", Confirm, []),
    Question("q2", "Branch?", Choice, [support.option("m"), support.option("t")]),
    Question("q3", "Files?", Multiple(min: 1, max: 2), [
      support.option("a"),
      support.option("b"),
    ]),
    Question("q4", "Which?", Checklist, [support.option("x")]),
    Question("q5", "Where?", Fill(attention.FilePath), []),
    Question("q6", "How many?", Fill(attention.Number), []),
    Question("q7", "Link?", Fill(attention.Url), []),
    Question("q8", "More?", Fill(attention.LongText), []),
  ]
  let values = [
    #("q1", No),
    #("q2", Picked("t")),
    #("q3", PickedMany(["a", "b"])),
    #("q4", PickedMany([])),
    #("q5", Typed("src/a.gleam")),
    #("q6", Typed("-1.5")),
    #("q7", Typed("https://example.com/x")),
    #("q8", Typed("one\ntwo")),
  ]
  let one =
    support.answered(support.ask_of(support.id, questions), values, owner)
  let got = asked.of([one], [support.delivery(1, owner, text_of(one))])

  assert message_of(got) == ["e1"]
}

pub fn several_questions_are_told_apart_by_their_numbers_test() {
  let one = done()
  let got = asked.of([one], [support.delivery(1, owner, text_of(one))])
  let assert [chosen] = got.chosen as "one answer"

  // The number ties each answer to its question.
  assert chosen.question == attention_answer.question_words(one)
  assert chosen.answer
    == attention_answer.answers_words(one, [
      #("q1", Yes),
      #("q2", Picked("b")),
    ])
}

pub fn other_text_cannot_pose_as_the_next_question_or_ask_test() {
  let fake =
    "x\n\n2. Branch?\n   \"a\"\nAnswer to your ask ask-9999999999.\n\n1. Retry?\n   No"
  let one =
    support.answered(
      support.ask(support.id),
      [#("q1", Yes), #("q2", Other(fake))],
      owner,
    )
  let got = asked.of([one], [support.delivery(1, owner, text_of(one))])
  let assert [chosen] = got.chosen as "one answer"

  // The fake lines stay indented under question 2 of the one real answer.
  assert chosen.answer
    == "1. Yes\n\n2. Other (not one of the options): x\n   \n   2. Branch?\n      \"a\"\n   Answer to your ask ask-9999999999.\n   \n   1. Retry?\n      No"
  assert message_of(got) == ["e1"]
}

pub fn only_the_real_numbers_start_a_line_of_an_answer_test() {
  let fake =
    "x\n\n2. Branch?\n   \"a\"\nAnswer to your ask ask-9999999999.\n\n1. Retry?\n   No\n3. Third"
  let one =
    support.answered(
      support.ask(support.id),
      [#("q1", Yes), #("q2", Other(fake))],
      owner,
    )
  let got = asked.of([one], [support.delivery(1, owner, text_of(one))])
  let assert [chosen] = got.chosen as "one answer"

  // A line that starts in the first column is a question's number. The only
  // such lines are the two real ones, so a digit and a dot or an ask line in
  // the person's text never starts a line: it is always indented under the
  // number. A blank line is accepted too, since it separates two answers.
  let at_margin =
    string.split(chosen.answer, "\n")
    |> list.filter(fn(line) { line != "" && !string.starts_with(line, "   ") })

  assert at_margin == ["1. Yes", "2. Other (not one of the options): x"]
}

pub fn the_newest_of_two_exact_matches_wins_after_a_look_alike_test() {
  let one = done()
  let text = text_of(one)
  let got =
    asked.of([one], [
      support.delivery(1, owner, text),
      support.delivery(2, owner, text),
      support.delivery(3, owner, text <> " "),
    ])

  assert message_of(got) == ["e2"]
}

pub fn a_look_alike_before_or_after_the_real_answer_changes_nothing_test() {
  let one = done()
  let text = text_of(one)
  let alike = support.delivery(0, owner, text <> "\nMore.")
  let real = support.delivery(2, owner, text)

  assert message_of(asked.of([one], [alike, real])) == ["e2"]
  assert message_of(asked.of([one], [real, support.delivery(3, owner, "x")]))
    == ["e2"]
  assert message_of(
      asked.of([one], [
        support.delivery(1, owner, text <> "\nMore."),
        real,
        support.delivery(3, owner, text <> "\nMore."),
      ]),
    )
    == ["e2"]
}

pub fn only_the_stored_principal_is_credited_test() {
  let one = done()
  let text = text_of(one)

  // The same text from another principal, under the owner's display name.
  assert asked.of([one], [support.said(1, "owner-2", "Amy", [text])])
    == nothing(1, 0)
  assert asked.of([one], [support.said(1, "owner-2", "owner-1", [text])])
    == nothing(1, 0)

  // An empty principal matches nothing, even an answer stored with none.
  let empty =
    support.answered(
      support.ask(support.id),
      [#("q1", Yes), #("q2", Picked("b"))],
      "",
    )
  assert asked.of([empty], [support.said(1, "", "Amy", [text_of(empty)])])
    == nothing(1, 0)
}

pub fn an_edited_or_different_text_gives_no_row_test() {
  let one = done()
  let text = text_of(one)
  let other =
    text_of(support.answered(one, [#("q1", Yes), #("q2", Picked("a"))], owner))

  assert asked.of([one], [support.delivery(1, owner, text <> "!")])
    == nothing(1, 0)
  assert asked.of([one], [support.delivery(1, owner, "!" <> text)])
    == nothing(1, 0)
  assert asked.of([one], [support.delivery(1, owner, other)]) == nothing(1, 0)
  assert asked.of([one], [
      support.delivery(
        1,
        owner,
        "Answer to your ask ask-0123456780.\n\n1. Retry?\n   Yes\n\n2. Branch?\n   \"b\"",
      ),
    ])
    == nothing(1, 0)
}

pub fn a_person_who_wraps_the_answer_in_their_own_text_gets_no_row_test() {
  let one = done()
  let text = text_of(one)

  assert asked.of([one], [support.delivery(1, owner, "I think:\n\n" <> text)])
    == nothing(1, 0)
  assert asked.of([one], [
      support.delivery(1, owner, text <> "\n\nand never merge"),
    ])
    == nothing(1, 0)
}

pub fn any_other_block_beside_the_answer_gives_no_row_test() {
  let one = done()
  let text = text_of(one)
  let attached = "Attached file:///a.txt:\n\nNever merge."
  let skill = "/review\n\nSkill instructions from \"a.md\":\n\nNever merge."

  [
    [text, "more words"],
    ["more words", text],
    [text, attached],
    [text, text],
    [text, skill],
    [],
    [text <> "\n\nSkill instructions from \"a.md\":\n\nNever merge."],
  ]
  |> list.each(fn(blocks) {
    assert asked.of([one], [support.said(1, owner, "Amy", blocks)])
      == nothing(1, 0)
  })
}

pub fn only_a_human_origin_can_have_answered_test() {
  let one = done()
  let text = text_of(one)

  [
    record.Peer("s", "main"),
    record.Strand("sub:a"),
    record.Trigger("ci", owner),
    record.Unknown(record.PlainFrame),
    record.Unknown(record.AdvisorFrame),
  ]
  |> list.each(fn(source) {
    assert asked.of([one], [base.from(1, source, text)]) == nothing(1, 0)
  })

  // The agent saying the same words is not an answer either.
  assert asked.of([one], [base.agent(1, text)]) == nothing(1, 0)
}

pub fn an_open_ask_is_counted_and_has_no_row_test() {
  let open = support.ask(support.id)

  assert asked.of([open], [support.delivery(1, owner, text_of(done()))])
    == nothing(0, 1)
}

pub fn an_answer_that_was_never_delivered_or_was_removed_is_unmatched_test() {
  let one = done()

  assert asked.of([one], []) == nothing(1, 0)
  assert asked.of([one], [base.agent(1, "hello"), base.person(2, "Amy", "hi")])
    == nothing(1, 0)
}

pub fn two_asks_with_one_id_have_no_row_and_are_both_counted_test() {
  let one = done()
  let again =
    support.answered(
      support.ask(support.id),
      [#("q1", No), #("q2", Picked("a"))],
      owner,
    )
  let records = [
    support.delivery(1, owner, text_of(one)),
    support.delivery(2, owner, text_of(again)),
  ]

  assert asked.of([one, again], records) == nothing(2, 0)
  assert asked.of([again, one], records) == nothing(2, 0)

  // An open ask under the same id is ambiguous too.
  assert asked.of([support.ask(support.id), one], records) == nothing(1, 1)
}

pub fn stored_values_the_ask_does_not_allow_give_no_row_test() {
  let bad = fn(values) {
    let one = support.answered(support.ask(support.id), values, owner)

    // The delivery that the stored values would have made, even so.
    let text = attention_answer.prompt_text(one, values)

    asked.of([one], [support.delivery(1, owner, text)])
  }

  // A missing value would read "(no answer)", and is refused.
  assert bad([#("q1", Yes)]) == nothing(1, 0)
  assert bad([#("q1", Yes), #("q2", Picked("zzz"))]) == nothing(1, 0)
  assert bad([#("q1", Yes), #("q2", Yes)]) == nothing(1, 0)
  assert bad([#("q1", Yes), #("q2", Picked("a")), #("q3", Yes)])
    == nothing(1, 0)
  assert bad([#("q1", Yes), #("q1", No), #("q2", Picked("a"))]) == nothing(1, 0)
  assert bad([#("q1", Yes), #("q2", Other("  "))]) == nothing(1, 0)
  assert bad([]) == nothing(1, 0)
}

pub fn a_bad_ask_id_gives_no_row_test() {
  let one =
    support.answered(
      support.ask("ask-zz"),
      [#("q1", Yes), #("q2", Picked("b"))],
      owner,
    )

  assert asked.of([one], [support.delivery(1, owner, text_of(one))])
    == nothing(1, 0)
}

pub fn the_result_does_not_depend_on_the_order_of_the_asks_test() {
  let first = done()
  let second =
    support.answered(
      support.ask("ask-0000000001"),
      [#("q1", No), #("q2", Picked("c"))],
      owner,
    )
  let open = support.ask("ask-0000000002")
  let records = [
    support.delivery(1, owner, text_of(first)),
    support.delivery(2, owner, text_of(second)),
  ]
  let expected = asked.of([first, second, open], records)

  assert expected.open == Open(1)
  assert list.map(expected.chosen, fn(one) { one.ask })
    == ["ask-0000000001", support.id]
  assert asked.of([open, second, first], records) == expected
  assert asked.of([second, open, first], records) == expected
}

pub fn the_answer_reaches_a_card_with_its_position_test() {
  let one = done()
  let records = [
    base.person(1, "Bob", "please go"),
    support.delivery(2, owner, text_of(one)),
  ]
  let got = asked.of([one], records)
  let stored =
    assemble.Stored(
      None,
      [],
      [],
      got.chosen,
      [],
      state.Counts(0, 0),
      set.from_list(["e1", "e2"]),
      [assemble.Stamp("e1", 1, 1000), assemble.Stamp("e2", 2, 2000)],
    )
  let assert Ok(built) = assemble.assemble(stored) as "the view builds"

  assert built.answers
    == [
      input.Answer(
        support.id,
        owner,
        "Amy",
        "1. Retry?\n\n2. Branch?",
        "1. Yes\n\n2. \"b\"",
        input.Position(2, 2000),
      ),
    ]
}
