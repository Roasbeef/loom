//// The text input of the project's pages: a paste lands at the cursor in one
//// step, and a line longer than the screen is wrapped and not cut.

import etui/keys
import etui/widgets/textarea
import gleam/list
import gleam/string
import tui/project_editor
import tui/project_rows

fn drawn(input: textarea.TextAreaState, width: Int) -> List(String) {
  project_editor.rows(input, width)
  |> list.map(fn(row) {
    list.map(row.line.spans, fn(span) { span.content }) |> string.concat
  })
}

pub fn a_paste_goes_in_at_the_cursor_and_leaves_it_after_the_words_test() {
  // The cursor stands between `a` and `d`.
  let input =
    textarea.state_from_string("x\nad\ny")
    |> project_editor.typed(keys.Up, _)
    |> project_editor.typed(keys.Home, _)
    |> project_editor.typed(keys.Right, _)
  let after = project_editor.pasted(input, "b\nc")

  assert textarea.value(after) == "x\nab\ncd\ny"
  assert textarea.value(project_editor.typed(keys.Char("!"), after))
    == "x\nab\nc!d\ny"
}

pub fn a_paste_cannot_carry_an_escape_sequence_test() {
  let after = project_editor.pasted(textarea.state_new(), "a\u{1b}[2Jb")
  assert !string.contains(textarea.value(after), "\u{1b}")
}

pub fn a_long_line_wraps_and_the_cursors_row_is_marked_test() {
  let input = textarea.state_from_string("one two three four five six")
  let rows = drawn(input, 12)
  assert list.length(rows) > 2

  // Nothing the person wrote is lost to the edge.
  let joined = string.concat(rows)
  assert list.all(["one", "two", "three", "four", "five", "six"], fn(word) {
    string.contains(joined, word)
  })

  // The cursor is at the end, so the last row is the marked one.
  let assert Ok(last) = list.last(project_editor.rows(input, 12))
    as "the editor draws rows"
  assert last.mark == project_rows.Marked
}

// The picture has to show the spaces, or the cursor stands left of where typing
// goes.
pub fn spaces_are_drawn_where_they_were_typed_test() {
  let input = textarea.state_from_string("- one\n    - two  x")
  assert drawn(input, 40) == ["- one", "    - two  x▏"]
  assert drawn(textarea.state_from_string("a  "), 40) == ["a  ▏"]
}

pub fn a_word_longer_than_the_page_is_cut_and_not_lost_test() {
  let rows = drawn(textarea.state_from_string("ab cdefghijkl"), 5)
  assert rows == ["ab ", "cdefg", "hijkl", "▏"]
}

pub fn a_space_at_the_edge_does_not_start_the_next_row_test() {
  let rows = drawn(textarea.state_from_string("abcde fgh"), 5)
  assert rows == ["abcde", "fgh▏"]
}
