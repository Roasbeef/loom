//// Every kind of string refusal keeps its report after very many escapes.
////
//// `session_view`'s `insight_json_strings_test` holds the long-string cases
//// that must pass on JavaScript as well, because core's own suite has no
//// JavaScript gate. This module covers what is left for the Erlang suite: the
//// refusals that one does not reach (a high surrogate with no partner, a
//// control character, the end of input), after twenty thousand escapes of
//// each spelling and after three. The expected offset is computed from the
//// spelling of the document, not read back from the parser.

import core/corruption
import core/json
import gleam/int
import gleam/list
import gleam/string

const escapes = 20_000

/// Asserts the refusal after `count` copies of `wire` in a fixed array prefix.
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

pub fn refusals_after_many_escapes_match_those_after_a_few_test() {
  let wires = ["\\n", "\\\"", "\\u0001", "\\uD834\\uDD1E", "ab\\\\é"]
  list.each(wires, fn(wire) {
    list.each([3, escapes], fn(count) {
      refusal_after(
        wire,
        count,
        "\\uD800\\u0041\"",
        6,
        "a low surrogate escape",
        "\\u0041\"",
      )
      refusal_after(wire, count, "\\uD800\"", 6, "a low surrogate escape", "\"")
      refusal_after(
        wire,
        count,
        "\u{0001}\"",
        0,
        "control characters to be escaped in a string",
        "\u{0001}\"",
      )
      refusal_after(
        wire,
        count,
        "",
        0,
        "a closing \" before end of input",
        "end of input",
      )
    })
  })
}
