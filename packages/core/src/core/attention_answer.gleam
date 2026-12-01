//// A person's answer to an ask, checked against the stored record and worded
//// as the prompt the daemon delivers (protocol-change/120).
////
//// A page submits an answer as JSON, and the daemon turns it into one prompt to
//// the asking strand. Between the two sits a rule: the answer must be one the
//// stored record could have been given. This module is that rule, and it is the
//// same rule whoever submits, so a page's own check and the daemon's cannot
//// disagree about what is valid.
////
//// ## Flow
////
//// `check` → `value_of` → `prompt_text`
////
//// 1. `check` reads the submitted object and requires the keys to be exactly
////    the ask's question keys.
//// 2. `value_of` checks each value against its question's kind. The first
////    failure is a `Rejection` naming the key.
//// 3. `prompt_text` words the checked values as each question with its answer
////    under it, the form protocol-change/130 specifies.
////
//// ## Why the prompt is checked here too
////
//// The longest prompt the gateway accepts is a bound on the whole text, not on
//// any one value, so `check` builds the prompt and measures it. A value that is
//// fine alone can still push the prompt past the bound when four of them sit
//// together.
////
//// ## What this module does not check
////
//// Nothing here knows who is answering, whether the ask is still open or
//// whether the record has moved since the page read it. The daemon decides
//// those from the registry and the store, and then calls this.

import core/attention.{
  type Ask, type Question, type Value, Checklist, Choice, Confirm, Fill,
  Multiple, No, Other, Picked, PickedMany, Typed, Yes,
}
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// The longest prompt the gateway accepts, in bytes. It is the home composer's
/// bound, `web_view/composer.prompt_limit`, restated because `core` may not
/// depend on the page's package. A test pins the two together.
pub const max_prompt_bytes = 16_384

/// The longest Other text, in bytes.
pub const max_other_bytes = 1000

/// The longest `fill` value of the `long_text` format, in bytes.
pub const max_long_text_bytes = 4000

/// The longest `fill` value of any other format, in bytes.
pub const max_fill_bytes = 1000

/// Why an answer was refused: the first key that failed and what was wrong.
///
/// The key is a question key (`q1` to `q4`) or the name of a top-level field of
/// the submitted object (`answers`, `other`), so a page can point at the
/// control that caused it.
pub type Rejection {
  Rejection(
    /// The question key or field the refusal is about.
    key: String,
    /// Fixed words saying what was wrong. Never text the person typed.
    reason: String,
  )
}

/// Checks a submitted answer against an ask and answers the typed values, one
/// for each question and in the order of the questions.
///
/// `wire` is the object of protocol-change/119, "The answer", without the
/// `ask` key: `{"answers": {...}, "other": {...}}`, with `other` optional when
/// no question was answered by Other.
///
/// ## Examples
///
/// ```gleam
/// let wire = json.Object([#("answers", json.Object([#("q1", json.Bool(True))]))])
/// assert attention_answer.check(ask, wire) == Ok([#("q1", attention.Yes)])
/// ```
pub fn check(
  ask: Ask,
  wire: JsonValue,
) -> Result(List(#(String, Value)), Rejection) {
  use fields <- result.try(object_of(wire, "answer"))
  use Nil <- result.try(only_fields(fields, ["answers", "other"]))
  use answers <- result.try(required_member(fields, "answers"))
  use others <- result.try(optional_member(fields, "other"))
  use Nil <- result.try(exactly(answers, ask.questions))
  use values <- result.try(
    list.try_map(ask.questions, fn(question) {
      value_of(question, answers, others)
    }),
  )
  use Nil <- result.try(others_belong_to_other(others, values))

  // The prompt is built and measured because the bound is on the whole text.
  case
    bit_array.byte_size(<<prompt_text(ask, values):utf8>>) <= max_prompt_bytes
  {
    True -> Ok(values)
    False -> Error(Rejection("answer", "the answer is too long to send"))
  }
}

/// The prompt that carries checked values to the asking strand: a line naming
/// the ask, then each question in order with its answer under it
/// (protocol-change/130).
///
/// The same text is what every client draws in the transcript, so it is
/// written for the person who answered as much as for the model. A label is
/// quoted exactly as the ask offered it, so the model reads which option was
/// chosen without a second encoding, and an answer given through Other says
/// so. A person's text keeps its own lines, each indented under its question,
/// so a line of theirs cannot read as the next question.
///
/// ## Examples
///
/// ```gleam
/// // ask: one confirm question, "Retry?", as ask-0123456789.
/// assert attention_answer.prompt_text(ask, [#("q1", attention.Yes)])
///   == "Answer to your ask ask-0123456789.\n\n1. Retry?\n   Yes"
/// ```
pub fn prompt_text(ask: Ask, values: List(#(String, Value))) -> String {
  let numbered =
    list.index_map(ask.questions, fn(question, index) {
      int.to_string(index + 1)
      <> ". "
      <> indented(question.prompt)
      <> "\n   "
      <> indented(answer_to(question, values))
    })

  answer_lead(ask.header.id) <> "\n\n" <> string.join(numbered, "\n\n")
}

/// The ask's questions alone, numbered as `prompt_text` numbers them, with a
/// blank line between two. A reader that shows the questions and the answers
/// apart pairs them by these numbers.
///
/// Only the line separators differ from the text the ask holds: each
/// character Unicode (UAX 14) makes a mandatory break is a newline here, so a
/// prompt cannot start a new numbered line on a client that draws one. See
/// `answers_words` for the list. A client must keep the leading spaces of a
/// line (in HTML, `white-space: pre-wrap`), because the indent is what
/// separates a person's text from the numbers.
///
/// ## Examples
///
/// ```gleam
/// // ask: "Retry?" and "Branch?", as ask-0123456789.
/// assert attention_answer.question_words(ask) == "1. Retry?\n\n2. Branch?"
/// ```
pub fn question_words(ask: Ask) -> String {
  ask.questions
  |> list.index_map(fn(question, index) {
    int.to_string(index + 1) <> ". " <> shown(question.prompt)
  })
  |> string.join("\n\n")
}

/// The answers alone, numbered as `question_words` numbers the questions, in
/// the words `prompt_text` uses for each.
///
/// `check` accepts any text but NUL, so a person's text or an option's label
/// can hold a character that a client draws as a line break. Unicode's
/// mandatory breaks are BK (vertical tab U+000B, form feed U+000C, line
/// separator U+2028, paragraph separator U+2029), CR, LF and NL (U+0085). Here
/// each is a newline before the indent is added, so the later lines of the text
/// stay indented under their number. The only text that differs from what the
/// answer holds is these separators. `prompt_text` is not changed by this: it
/// is the text the daemon delivered, and an answer is matched against it byte
/// for byte. A client must keep the leading spaces of a line (in HTML,
/// `white-space: pre-wrap`), because the indent is what separates a person's
/// text from the numbers.
///
/// ## Examples
///
/// ```gleam
/// // ask: "Retry?" and "Branch?"; answered Yes and "main".
/// assert attention_answer.answers_words(ask, values) == "1. Yes\n\n2. \"main\""
/// ```
pub fn answers_words(ask: Ask, values: List(#(String, Value))) -> String {
  ask.questions
  |> list.index_map(fn(question, index) {
    int.to_string(index + 1) <> ". " <> shown(answer_to(question, values))
  })
  |> string.join("\n\n")
}

/// Text for a reader that is shown the questions and answers apart: every
/// mandatory line break of Unicode (UAX 14) is a newline, and then each later
/// line is indented as `prompt_text` indents it. CR and LF are already
/// `indented`'s; the other five are the ones a client may draw as a break and
/// `indented` does not know. Only `question_words` and `answers_words` use it,
/// since `prompt_text` must stay byte for byte what was delivered.
fn shown(text: String) -> String {
  text
  |> string.replace("\u{0085}", "\n")
  |> string.replace("\u{000B}", "\n")
  |> string.replace("\u{000C}", "\n")
  |> string.replace("\u{2028}", "\n")
  |> string.replace("\u{2029}", "\n")
  |> indented
}

/// The words for the value given to one question.
fn answer_to(question: Question, values: List(#(String, Value))) -> String {
  // `check` answers one value per question, so every question finds its own;
  // the missing arm is for a caller that skipped `check`.
  case list.key_find(values, question.key) {
    Ok(value) -> answer_words(value)
    Error(Nil) -> "(no answer)"
  }
}

/// The line a prompt opens with, naming the ask it answers.
///
/// ## Examples
///
/// ```gleam
/// assert attention_answer.answer_lead("ask-0123456789")
///   == "Answer to your ask ask-0123456789."
/// ```
pub fn answer_lead(id: String) -> String {
  "Answer to your ask " <> id <> "."
}

/// Whether `text` is the prompt that answers the ask `id`.
///
/// The text is the answer's own, built by `prompt_text`, so it opens with the
/// line `answer_lead` words. A person who types that line themselves is
/// answering in effect, which is harmless: the reminder that a match removes
/// only tells the model the owner has not answered.
///
/// ## Examples
///
/// ```gleam
/// assert attention_answer.is_answer_to(
///   "Answer to your ask ask-0123456789.\n\n1. Retry?\n   Yes",
///   "ask-0123456789",
/// )
/// ```
pub fn is_answer_to(text: String, id: String) -> Bool {
  string.starts_with(text, answer_lead(id))
}

/// Whether `text` is a prompt `prompt_text` made: its first line names an ask.
///
/// A client that draws the transcript uses this to show an answer whole. The
/// answer is a few short lines the owner wrote, and a client that folded it
/// like a large paste would show the answer as one clipped row, which is the
/// opposite of what protocol-change/130 words it for.
///
/// ## Examples
///
/// ```gleam
/// assert attention_answer.is_prompt("Answer to your ask ask-3f9c01a2b4.\n\n1. Retry?\n   Yes")
/// assert !attention_answer.is_prompt("Answer to your question.")
/// ```
pub fn is_prompt(text: String) -> Bool {
  // Only the first line is read, so the person's own text cannot change it.
  let first = case string.split_once(text, "\n") {
    Ok(#(line, _)) -> line
    Error(Nil) -> text
  }

  // The first line is the sentence `prompt_text` opens with and an ask id.
  case first {
    "Answer to your ask " <> rest ->
      string.ends_with(rest, ".")
      && attention.is_ask_id(string.drop_end(rest, 1))
    _ -> False
  }
}

/// One answer as the words under its question.
fn answer_words(value: Value) -> String {
  case value {
    Yes -> "Yes"
    No -> "No"
    Picked(label:) -> quoted(label)
    PickedMany(labels: []) -> "None of the options"
    PickedMany(labels:) -> string.join(list.map(labels, quoted), ", ")
    Typed(text:) -> text
    Other(text:) -> "Other (not one of the options): " <> text
  }
}

/// A label in double quotes, so a label with a comma or spaces reads as one.
fn quoted(label: String) -> String {
  "\"" <> label <> "\""
}

/// Text whose later lines are indented three spaces, under the number. A
/// carriage return, alone or before a line feed, is a line break too: left in
/// place it would move the cursor in a terminal and skip the indent.
fn indented(text: String) -> String {
  text
  |> string.replace("\r\n", "\n")
  |> string.replace("\r", "\n")
  |> string.replace("\n", "\n   ")
}

// --- the submitted object ----------------------------------------------------

/// The fields of an object, or the refusal for a value that is not one.
fn object_of(
  value: JsonValue,
  key: String,
) -> Result(List(#(String, JsonValue)), Rejection) {
  case value {
    json.Object(fields) -> Ok(fields)
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Rejection(key, "expected an object"))
  }
}

/// Refuses the first field of `fields` that is not in `allowed`, so the object
/// carries nothing the daemon did not ask for (`by` least of all: the answerer
/// is the daemon's to name).
fn only_fields(
  fields: List(#(String, JsonValue)),
  allowed: List(String),
) -> Result(Nil, Rejection) {
  case list.find(fields, fn(entry) { !list.contains(allowed, entry.0) }) {
    Ok(#(key, _)) -> Error(Rejection(key, "no such field"))
    Error(Nil) -> Ok(Nil)
  }
}

/// A member that must be present and must be an object.
fn required_member(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(List(#(String, JsonValue)), Rejection) {
  case list.key_find(fields, key) {
    Ok(value) -> object_of(value, key)
    Error(Nil) -> Error(Rejection(key, "missing"))
  }
}

/// A member that may be absent, which is the empty object, and must be an
/// object when it is present.
fn optional_member(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(List(#(String, JsonValue)), Rejection) {
  case list.key_find(fields, key) {
    Ok(value) -> object_of(value, key)
    Error(Nil) -> Ok([])
  }
}

/// Requires `answers` to hold exactly one key for each question, so a missing
/// answer and an answer to no question are both refused by name.
fn exactly(
  answers: List(#(String, JsonValue)),
  questions: List(Question),
) -> Result(Nil, Rejection) {
  let keys = list.map(questions, fn(question) { question.key })
  let missing =
    list.find(keys, fn(key) { list.key_find(answers, key) == Error(Nil) })
  let extra = list.find(answers, fn(entry) { !list.contains(keys, entry.0) })

  // A missing key is reported before an extra one, in question order.
  case missing, extra {
    Ok(key), _ -> Error(Rejection(key, "missing"))
    Error(Nil), Ok(#(key, _)) -> Error(Rejection(key, "no such question"))
    Error(Nil), Error(Nil) -> Ok(Nil)
  }
}

/// Requires every key of `other` to belong to a question answered by Other, so
/// the text of an Other cannot ride beside an option the person picked.
fn others_belong_to_other(
  others: List(#(String, JsonValue)),
  values: List(#(String, Value)),
) -> Result(Nil, Rejection) {
  let stray =
    list.find(others, fn(entry) {
      case list.key_find(values, entry.0) {
        Ok(Other(..)) -> False
        Ok(Yes)
        | Ok(No)
        | Ok(Picked(..))
        | Ok(PickedMany(..))
        | Ok(Typed(..)) -> True
        Error(Nil) -> True
      }
    })

  // A stray Other key names an answer that is not Other.
  case stray {
    Ok(#(key, _)) ->
      Error(Rejection(key, "Other text for an answer that is not Other"))
    Error(Nil) -> Ok(Nil)
  }
}

// --- one question ------------------------------------------------------------

/// The value a question's answer stands for. A `null` is Other, whose text
/// sits in `other` under the same key; anything else is a value of the
/// question's kind.
fn value_of(
  question: Question,
  answers: List(#(String, JsonValue)),
  others: List(#(String, JsonValue)),
) -> Result(#(String, Value), Rejection) {
  let key = question.key

  // A null is Other; any other value must be of the question's kind.
  use value <- result.map(case list.key_find(answers, key) {
    Ok(json.Null) -> other_text(key, others) |> result.map(Other)
    Ok(given) -> typed(question, given)
    Error(Nil) -> Error(Rejection(key, "missing"))
  })

  #(key, value)
}

/// The text of an Other answer: present, not empty after trimming, and within
/// `max_other_bytes`.
fn other_text(
  key: String,
  others: List(#(String, JsonValue)),
) -> Result(String, Rejection) {
  // The text must be present, free of NUL and within bounds.
  case list.key_find(others, key) {
    Ok(json.String(text)) -> {
      use text <- result.try(without_nul(key, text))

      // Some text, and no more than the bound.
      case string.trim(text) != "", string.byte_size(text) <= max_other_bytes {
        True, True -> Ok(text)
        False, _ -> Error(Rejection(key, "Other needs some text"))
        True, False -> Error(Rejection(key, "Other text is too long"))
      }
    }
    Ok(_) | Error(Nil) -> Error(Rejection(key, "Other needs some text"))
  }
}

/// The text, or the refusal that it holds a NUL. Every free text the person
/// types, an Other and a `fill` alike, passes this.
fn without_nul(key: String, text: String) -> Result(String, Rejection) {
  case string.contains(text, "\u{0000}") {
    True -> Error(Rejection(key, "text holds a NUL"))
    False -> Ok(text)
  }
}

/// A value of the question's kind, or the refusal that says it is not one.
fn typed(question: Question, given: JsonValue) -> Result(Value, Rejection) {
  let key = question.key
  let wrong = Rejection(key, "not a value this question takes")

  // Each kind takes only the values its table row names.
  case question.kind, given {
    Confirm, json.Bool(True) -> Ok(Yes)
    Confirm, json.Bool(False) -> Ok(No)
    Choice, json.String(label) ->
      label_of(question, label) |> result.map(Picked)
    Multiple(min:, max:), json.Array(items) ->
      labels_of(question, items)
      |> result.try(within(key, _, min, max))
      |> result.map(PickedMany)
    Checklist, json.Array(items) ->
      labels_of(question, items) |> result.map(PickedMany)
    Fill(format:), json.String(text) ->
      fill_text(key, format, text)
      |> result.map(Typed)
    Confirm, _ | Choice, _ | Multiple(..), _ | Checklist, _ | Fill(..), _ ->
      Error(wrong)
  }
}

/// A label that is one of the question's options.
fn label_of(question: Question, label: String) -> Result(String, Rejection) {
  case list.any(question.options, fn(option) { option.label == label }) {
    True -> Ok(label)
    False -> Error(Rejection(question.key, "not one of the options"))
  }
}

/// Distinct option labels from an array of strings.
fn labels_of(
  question: Question,
  items: List(JsonValue),
) -> Result(List(String), Rejection) {
  use labels <- result.try(
    list.try_map(items, fn(item) {
      case item {
        json.String(label) -> label_of(question, label)
        json.Object(_)
        | json.Array(_)
        | json.Int(_)
        | json.Float(_)
        | json.Bool(_)
        | json.Null ->
          Error(Rejection(question.key, "a choice is a label of an option"))
      }
    }),
  )

  // Every label must name an option and none may repeat.
  case list.length(list.unique(labels)) == list.length(labels) {
    True -> Ok(labels)
    False -> Error(Rejection(question.key, "a label is chosen twice"))
  }
}

/// The labels, when their number is between `min` and `max`.
fn within(
  key: String,
  labels: List(String),
  min: Int,
  max: Int,
) -> Result(List(String), Rejection) {
  let count = list.length(labels)

  // The count of choices is held between min and max.
  case count < min, count > max {
    True, _ -> Error(Rejection(key, "too few choices"))
    False, True -> Error(Rejection(key, "too many choices"))
    False, False -> Ok(labels)
  }
}

// --- fill ---------------------------------------------------------------------

/// A `fill` value: not empty after trimming, free of NUL, within the format's
/// size, and of the format's shape.
fn fill_text(
  key: String,
  format: attention.Format,
  text: String,
) -> Result(String, Rejection) {
  // A value of the right shape is accepted whole and never cleaned.
  let limit = case format {
    attention.LongText -> max_long_text_bytes
    attention.ShortText
    | attention.FilePath
    | attention.Number
    | attention.Url -> max_fill_bytes
  }

  use <- bool.guard(
    when: string.trim(text) == "",
    return: Error(Rejection(key, "needs some text")),
  )
  use text <- result.try(without_nul(key, text))
  use <- bool.guard(
    when: string.byte_size(text) > limit,
    return: Error(Rejection(key, "text is too long")),
  )

  // Only a format whose shape the text has is accepted.
  case shaped(format, text) {
    True -> Ok(text)
    False -> Error(Rejection(key, "not of the format the question asks"))
  }
}

/// Whether `text` has the shape of `format`. `text` and `long_text` take any
/// text; `path` takes one line and nothing is looked up on disk; `number` takes
/// the decimal form `-?[0-9]+(\.[0-9]+)?`; `url` takes an absolute `http` or
/// `https` address with no whitespace.
fn shaped(format: attention.Format, text: String) -> Bool {
  case format {
    attention.ShortText | attention.LongText -> True
    attention.FilePath ->
      !string.contains(text, "\n") && !string.contains(text, "\r")
    attention.Number -> decimal(text)
    attention.Url -> address(text)
  }
}

/// Whether `text` is `-?[0-9]+(\.[0-9]+)?`.
fn decimal(text: String) -> Bool {
  // A sign is allowed once, in front.
  let unsigned = case string.starts_with(text, "-") {
    True -> string.drop_start(text, 1)
    False -> text
  }

  // At most one point, with digits on both sides of it.
  case string.split(unsigned, ".") {
    [whole] -> digits(whole)
    [whole, fraction] -> digits(whole) && digits(fraction)
    [] | [_, _, _, ..] -> False
  }
}

/// Whether `text` is one or more ASCII digits.
fn digits(text: String) -> Bool {
  text != ""
  && list.all(string.to_graphemes(text), fn(grapheme) {
    string.contains("0123456789", grapheme)
  })
}

/// Whether `text` is an absolute `http` or `https` address with something after
/// the scheme and no whitespace.
fn address(text: String) -> Bool {
  // The scheme must be http or https, and something must follow it.
  let rest = case
    string.starts_with(text, "https://"),
    string.starts_with(text, "http://")
  {
    True, _ -> Some(string.drop_start(text, 8))
    False, True -> Some(string.drop_start(text, 7))
    False, False -> None
  }

  // No whitespace may appear anywhere in the address.
  case rest {
    Some(host) ->
      host != ""
      && list.all(string.to_graphemes(text), fn(grapheme) {
        !list.contains([" ", "\t", "\n", "\r"], grapheme)
      })
    None -> False
  }
}
