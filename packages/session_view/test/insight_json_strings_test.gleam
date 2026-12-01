//// A JSON string with very many escapes parses in constant stack on both
//// targets.
////
//// The insight cells are stored as JSON and read back with `core/json` by the
//// daemon, which runs on Erlang. No JavaScript client reads a cell. The tests
//// run on both targets anyway: `core/json` is a portable package that has to
//// behave the same on both, and the insight codec built on it is checked on
//// both by this package's suites (`scripts/session_view_insight_js.sh`). They
//// live here rather than in core because core's own test package has no
//// JavaScript gate, and only a suite that runs on JavaScript can show a
//// stack overflow there.
////
//// The point of the cases is stack depth. Gleam turns only a function's direct
//// calls to itself into a loop on JavaScript, so a string scan that reaches
//// itself through a second function takes stack for each escape and overflows
//// within a few thousand of them. Erlang has no such limit. The expected text
//// is stated independently of the parser, by repeating the decoded unit, so
//// both targets answer to one oracle.

import core/corruption
import core/json
import gleam/int
import gleam/string

/// Far past the depth at which a frame for each escape overflows Node.
const escapes = 20_000

/// Encodes one string document holding `count` copies of `wire`.
fn document(wire: String, count: Int) -> String {
  "\"" <> string.repeat(wire, count) <> "\""
}

/// Parses `escapes` copies of `wire` and compares the exact decoded text.
fn assert_repeats(wire: String, decoded: String) -> Nil {
  assert json.parse(document(wire, escapes))
    == Ok(json.String(string.repeat(decoded, escapes)))
  Nil
}

pub fn many_newline_escapes_parse_test() {
  assert_repeats("\\n", "\n")
}

pub fn many_quote_escapes_parse_test() {
  assert_repeats("\\\"", "\"")
}

pub fn many_backslash_escapes_parse_test() {
  assert_repeats("\\\\", "\\")
}

pub fn many_unicode_escapes_parse_test() {
  assert_repeats("\\u0001", "\u{0001}")
}

pub fn many_surrogate_pairs_parse_test() {
  assert_repeats("\\uD834\\uDD1E", "𝄞")
}

pub fn many_escapes_mixed_with_ordinary_text_parse_test() {
  assert_repeats("ab\\n é\\u0041\\\\\\uD834\\uDD1E中", "ab\n éA\\𝄞中")
}

pub fn many_escapes_in_an_object_key_parse_test() {
  let key = string.repeat("\\t\\u0041", escapes)
  assert json.parse("{\"" <> key <> "\":1}")
    == Ok(json.Object([#(string.repeat("\tA", escapes), json.Int(1))]))
}

/// The refusal after `count` copies of `wire`, in a document whose prefix is a
/// fixed array opening, so the offset is computed from the spelling rather
/// than read back from the parser. `consumed` counts the codepoints of the
/// bad suffix that precede the refused one.
fn refusal_after(
  wire: String,
  count: Int,
  suffix: String,
  consumed: Int,
  expected: String,
  context: String,
) -> Nil {
  let prefix = " [\"é\", \""
  let start = string.length(prefix)
  assert json.parse(prefix <> string.repeat(wire, count) <> suffix)
    == Error(corruption.report(
      at: "core/json.parse",
      on: "codepoint offset "
        <> int.to_string(start + string.length(wire) * count + consumed),
      expected:,
      context:,
    ))
  Nil
}

/// The same refusal at the same relative position, after a few escapes and
/// after twenty thousand.
fn refused_after_few_and_many(
  wire: String,
  suffix: String,
  consumed: Int,
  expected: String,
  context: String,
) -> Nil {
  refusal_after(wire, 3, suffix, consumed, expected, context)
  refusal_after(wire, escapes, suffix, consumed, expected, context)
}

pub fn a_bad_escape_after_many_escapes_reports_as_after_a_few_test() {
  refused_after_few_and_many(
    "\\n",
    "\\q\"",
    1,
    "a valid escape character",
    "q\"",
  )
  refused_after_few_and_many(
    "\\uD834\\uDD1E",
    "\\q\"",
    1,
    "a valid escape character",
    "q\"",
  )
}

pub fn a_bad_unicode_escape_after_many_escapes_reports_as_after_a_few_test() {
  refused_after_few_and_many(
    "\\u0001",
    "\\u12G4\"",
    2,
    "four hexadecimal digits",
    "12G4\"",
  )
  refused_after_few_and_many(
    "ab\\\\é",
    "\\uDC00\"",
    6,
    "a valid unicode escape, not a lone surrogate",
    "\"",
  )
}
