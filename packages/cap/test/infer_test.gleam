//// `cap/infer` as a program uses it: what each shape tells the host, and the typed
//// value each answer becomes.

import cap/infer
import cap/internal/channel
import cap/internal/dispatch
import cap/internal/wire
import cap/report

type Kind {
  Bug
  Other
}

type Ticket {
  Ticket(kind: Kind, severity: Int, titles: List(String))
}

fn answering(answer: report.Value) -> Nil {
  dispatch.install(
    channel.Channel(call: fn(cap, _args, _deadline) {
      assert cap == "infer.ask"
      Ok(report.object([#("answer", answer)]))
    }),
  )
}

fn ticket() -> infer.Shape(Ticket) {
  infer.three(
    #("kind", infer.choice([#("a bug", Bug), #("other", Other)])),
    #("severity", infer.whole(from: 1, to: 5)),
    #("titles", infer.many(infer.text(at_most: 80), at_most: 2)),
    into: Ticket,
  )
}

pub fn a_shape_becomes_a_value_of_the_programs_own_type_test() {
  answering(
    report.object([
      #("kind", report.string("a bug")),
      #("severity", report.int(4)),
      #("titles", report.list([report.string("Crash")])),
    ]),
  )
  assert infer.ask("What is it?", about: "It crashes.", answer: ticket())
    == Ok(Ticket(Bug, 4, ["Crash"]))
}

pub fn the_host_is_told_the_question_the_text_and_the_shape_test() {
  dispatch.install(
    channel.Channel(call: fn(_cap, args, _deadline) {
      assert wire.string_field(args, "question") == Ok("Sure?")
      assert wire.string_field(args, "about") == Ok("text")
      assert wire.field(args, "answer")
        == Ok(
          report.object([
            #("is", report.string("parts")),
            #(
              "parts",
              report.list([
                report.object([
                  #("name", report.string("sure")),
                  #(
                    "answer",
                    report.object([#("is", report.string("yes_or_no"))]),
                  ),
                ]),
                report.object([
                  #("name", report.string("why")),
                  #(
                    "answer",
                    report.object([
                      #("is", report.string("text")),
                      #("at_most", report.int(9)),
                    ]),
                  ),
                ]),
              ]),
            ),
          ]),
        )
      Ok(
        report.object([
          #(
            "answer",
            report.object([
              #("sure", report.bool(True)),
              #("why", report.string("it is")),
            ]),
          ),
        ]),
      )
    }),
  )
  let shape =
    infer.both(
      #("sure", infer.yes_or_no()),
      #("why", infer.text(at_most: 9)),
      into: fn(sure, why) { #(sure, why) },
    )
  assert infer.ask("Sure?", about: "text", answer: shape)
    == Ok(#(True, "it is"))
}

pub fn map_changes_the_type_and_not_the_question_test() {
  answering(report.int(3))
  let shape = infer.whole(from: 1, to: 5) |> infer.map(fn(n) { n * 10 })
  assert infer.ask("How many?", about: "", answer: shape) == Ok(30)
}

// The host checks an answer first, so one of the wrong kind here is a host that is
// broken. It is an error and never a crash of the program.
pub fn a_host_that_breaks_its_promise_is_an_error_test() {
  answering(report.string("neither"))
  let assert Error(infer.InferUnavailable(_)) =
    infer.ask("What is it?", about: "", answer: ticket())
    as "an answer of the wrong kind"
  Nil
}

pub fn a_refusal_keeps_its_code_test() {
  dispatch.install(
    channel.Channel(call: fn(_cap, _args, _deadline) {
      Error(channel.Denied("bad_answer", "not a label"))
    }),
  )
  let answer = infer.ask("Sure?", about: "", answer: infer.yes_or_no())
  assert answer == Error(infer.InferDenied("bad_answer", "not a label"))
}
