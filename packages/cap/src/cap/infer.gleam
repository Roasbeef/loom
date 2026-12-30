//// One question to a model, answered with a value of a type you choose. The
//// model has no tools and remembers nothing between calls. Use it for a small
//// judgement inside a program, and `cap/strand` for work that takes steps.
////
//// Pass text that somebody else wrote as `about` and never inside the question.
//// It can still persuade the model of a wrong answer, but only of one the shape
//// allows, so offer no answer that would be dangerous to act on.
////
//// ## Flow
////
//// `choice` → `both` → `ask`
////
//// 1. Build a `Shape` from `choice`, `yes_or_no`, `whole`, `text` and `many`,
////    join parts with `both` or `three`, and change its type with `map`. A shape
////    is what the model is told and how its answer is read, so the two agree.
//// 2. `ask` puts a question about a text and makes one request. The host
////    checks the answer against the shape before it reaches the program.
////
//// ## Examples
////
//// ```gleam
//// type Kind {
////   Bug
////   Other
//// }
////
//// let kind = infer.choice([#("bug", Bug), #("something else", Other)])
//// infer.ask("Is this a bug report?", about: message, answer: kind)
//// ```

import cap/internal/channel.{type CallError, Denied, Unreachable}
import cap/internal/dispatch
import cap/internal/wire
import cap/report.{type Value}
import gleam/list
import gleam/result

/// Why there is no answer.
pub type InferError {
  /// The host refused the call or the answer. The code `bad_answer` means that
  /// the model answered outside the shape, and asking again may help.
  /// `model_failed` means that the request itself failed.
  InferDenied(code: String, message: String)

  /// The host could not be reached or answered with an invalid value.
  InferUnavailable(reason: String)
}

/// What an answer may be, and how it is read.
///
/// Neither half can be set by itself, so what the model is told cannot disagree
/// with what the program expects.
pub opaque type Shape(answer) {
  Shape(
    /// The shape as the host reads it.
    wire: Value,
    /// Reads an answer the host has already checked.
    read: fn(Value) -> Result(answer, String),
  )
}

/// Puts one question to a model and returns its answer. `question` has at most
/// 4,000 bytes, and `about`, which may be empty, 65,536. The call takes up to a
/// minute, so run several at once with `cap/task`.
/// Capability: infer.ask. The execution allows at most 64 calls.
///
/// ## Examples
///
/// ```gleam
/// infer.ask("Does this ask for a refund?", about: mail, answer: infer.yes_or_no())
/// ```
pub fn ask(
  question: String,
  about about: String,
  answer answer: Shape(answer),
) -> Result(answer, InferError) {
  use reply <- result.try(
    dispatch.call(
      "infer.ask",
      wire.args([
        #("question", wire.string(question)),
        #("about", wire.string(about)),
        #("answer", answer.wire),
      ]),
    )
    |> result.map_error(map_error),
  )

  // The host has checked the answer, so a failure here is a host that does not
  // keep to its own protocol.
  wire.field(reply, "answer")
  |> result.try(answer.read)
  |> result.map_error(InferUnavailable)
}

/// One of 1 to 64 labels, each standing for a value of your own. The model sees
/// only the labels, so write them as plain words. No two may be the same.
///
/// ## Examples
///
/// ```gleam
/// infer.choice([#("urgent", 1), #("can wait", 2)])
/// ```
pub fn choice(options: List(#(String, answer))) -> Shape(answer) {
  let labels = list.map(options, fn(option) { report.string(option.0) })
  Shape(
    wire: shape("choice", [#("options", report.list(labels))]),
    read: fn(value) {
      use label <- result.try(expected(report.as_string(value), "a label"))
      expected(list.key_find(options, label), "one of the labels")
    },
  )
}

/// Yes, which reads as `True`, or no.
///
/// ## Examples
///
/// ```gleam
/// infer.yes_or_no()
/// ```
pub fn yes_or_no() -> Shape(Bool) {
  Shape(wire: shape("yes_or_no", []), read: fn(value) {
    expected(report.as_bool(value), "yes or no")
  })
}

/// A whole number between two bounds, both of them allowed.
///
/// ## Examples
///
/// ```gleam
/// infer.whole(from: 1, to: 5)
/// ```
pub fn whole(from from: Int, to to: Int) -> Shape(Int) {
  let bounds = [#("from", report.int(from)), #("to", report.int(to))]
  Shape(wire: shape("whole", bounds), read: fn(value) {
    expected(report.as_int(value), "a whole number")
  })
}

/// A text of at most `at_most` characters, which is at most 4,000. Its words are
/// the model's and may repeat what `about` said.
///
/// ## Examples
///
/// ```gleam
/// infer.text(at_most: 200)
/// ```
pub fn text(at_most at_most: Int) -> Shape(String) {
  Shape(
    wire: shape("text", [#("at_most", report.int(at_most))]),
    read: fn(value) { expected(report.as_string(value), "a text") },
  )
}

/// A list of at most `at_most` answers of one shape, which is at most 100. It may
/// be empty.
///
/// ## Examples
///
/// ```gleam
/// infer.many(infer.text(at_most: 80), at_most: 5)
/// ```
pub fn many(of: Shape(answer), at_most at_most: Int) -> Shape(List(answer)) {
  let fields = [#("of", of.wire), #("at_most", report.int(at_most))]
  Shape(wire: shape("many", fields), read: fn(value) {
    use items <- result.try(expected(report.as_list(value), "a list"))
    list.try_map(items, of.read)
  })
}

/// Two named parts, joined by `into`. The names are shown to the model, so make
/// them say what each part is.
///
/// ## Examples
///
/// ```gleam
/// infer.both(
///   #("urgent", infer.yes_or_no()),
///   #("reason", infer.text(at_most: 200)),
///   into: fn(urgent, reason) { #(urgent, reason) },
/// )
/// ```
pub fn both(
  first: #(String, Shape(first)),
  second: #(String, Shape(second)),
  into into: fn(first, second) -> answer,
) -> Shape(answer) {
  Shape(wire: parts([part(first), part(second)]), read: fn(value) {
    use one <- result.try(read_part(value, first))
    use two <- result.map(read_part(value, second))
    into(one, two)
  })
}

/// Three named parts, joined by `into`.
///
/// ## Examples
///
/// ```gleam
/// infer.three(
///   #("kind", kind),
///   #("severity", infer.whole(from: 1, to: 5)),
///   #("title", infer.text(at_most: 80)),
///   into: Ticket,
/// )
/// ```
pub fn three(
  first: #(String, Shape(first)),
  second: #(String, Shape(second)),
  third: #(String, Shape(third)),
  into into: fn(first, second, third) -> answer,
) -> Shape(answer) {
  let named = [part(first), part(second), part(third)]
  Shape(wire: parts(named), read: fn(value) {
    use one <- result.try(read_part(value, first))
    use two <- result.try(read_part(value, second))
    use three <- result.map(read_part(value, third))
    into(one, two, three)
  })
}

/// The same answer as another type.
///
/// ## Examples
///
/// ```gleam
/// infer.whole(from: 1, to: 5) |> infer.map(Severity)
/// ```
pub fn map(of: Shape(from), with with: fn(from) -> to) -> Shape(to) {
  Shape(wire: of.wire, read: fn(value) { of.read(value) |> result.map(with) })
}

/// A one-line rendering of an `InferError`.
///
/// ## Examples
///
/// ```gleam
/// assert infer.error_text(infer.InferUnavailable("no channel"))
///   == "inference unavailable: no channel"
/// ```
pub fn error_text(error: InferError) -> String {
  case error {
    InferDenied(code:, message:) -> code <> ": " <> message
    InferUnavailable(reason:) -> "inference unavailable: " <> reason
  }
}

/// A shape's wire form: its word and what goes with it.
fn shape(word: String, fields: List(#(String, Value))) -> Value {
  report.object([#("is", report.string(word)), ..fields])
}

/// The wire form of joined parts, in the order they were given.
fn parts(named: List(Value)) -> Value {
  shape("parts", [#("parts", report.list(named))])
}

/// One part's name and shape.
fn part(named: #(String, Shape(part))) -> Value {
  report.object([
    #("name", report.string(named.0)),
    #("answer", { named.1 }.wire),
  ])
}

/// Reads one part out of the answer by its name.
fn read_part(
  value: Value,
  named: #(String, Shape(part)),
) -> Result(part, String) {
  use found <- result.try(expected(
    report.field(value, named.0),
    "the part " <> named.0,
  ))
  let read = { named.1 }.read
  read(found)
}

/// Words for an answer that is not what the host promised.
fn expected(found: Result(value, Nil), what: String) -> Result(value, String) {
  result.map_error(found, fn(_) { "the host's answer is not " <> what })
}

/// The transport's error as this module's own.
fn map_error(error: CallError) -> InferError {
  case error {
    Denied(code:, message:) -> InferDenied(code:, message:)
    Unreachable(reason:) -> InferUnavailable(reason:)
  }
}
