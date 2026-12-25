//// The text input of the project screen's pages: a project's instructions and
//// the message a person writes to its router.
////
//// The state is etui's text area. This module says what each key does to it, puts
//// a paste in at the cursor in one step, and draws it wrapped with the cursor in
//// place. etui's own renderer cuts a line at the edge, and prose has lines longer
//// than any terminal.
////
//// Enter belongs to the page and not to the editor, because it ends one text and
//// breaks a line in another.
////
//// ## Flow
////
//// `typed`, `pasted` → `rows`

import etui/keys
import etui/text
import etui/widgets/textarea
import gleam/list
import gleam/string
import session_view/text_hygiene
import tui/project_rows
import tui/theme

/// The mark drawn where typing goes.
const cursor = "▏"

/// The text after one key. A key that does not edit leaves it alone.
///
/// ## Examples
///
/// ```gleam
/// let edited = project_editor.typed(keys.Char("a"), textarea.state_new())
/// assert textarea.value(edited) == "a"
/// ```
pub fn typed(
  key: keys.Key,
  input: textarea.TextAreaState,
) -> textarea.TextAreaState {
  case key {
    keys.Char(value) -> pasted(input, value)
    keys.Backspace -> textarea.backspace(input)
    keys.Ctrl("u") -> textarea.state_new()
    keys.Left -> textarea.move_cursor_left(input)
    keys.Right -> textarea.move_cursor_right(input)
    keys.Up -> textarea.move_cursor_up(input)
    keys.Down -> textarea.move_cursor_down(input)
    keys.Home | keys.Ctrl("a") -> textarea.move_to_line_start(input)
    keys.End | keys.Ctrl("e") -> textarea.move_to_line_end(input)
    _ -> input
  }
}

/// The text with a line broken at the cursor.
///
/// ## Examples
///
/// ```gleam
/// let broken = project_editor.broken(textarea.state_from_string("a"))
/// assert textarea.value(broken) == "a\n"
/// ```
pub fn broken(input: textarea.TextAreaState) -> textarea.TextAreaState {
  textarea.newline(textarea.textarea_new(), input)
}

/// The text with `words` put in at the cursor, in one step however long they
/// are. A control character in them would be refused by the daemon and could move
/// the terminal's own cursor, so they are made safe first.
///
/// ## Examples
///
/// ```gleam
/// let after = project_editor.pasted(textarea.state_from_string("a"), "b\nc")
/// assert textarea.value(after) == "ab\nc"
/// ```
pub fn pasted(
  input: textarea.TextAreaState,
  words: String,
) -> textarea.TextAreaState {
  let #(above, from) = list.split(input.lines, input.cursor_y)

  // A text area always has a line at its cursor, and an empty one stands in for
  // a state that has none.
  let #(line, below) = case from {
    [line, ..below] -> #(line, below)
    [] -> #("", [])
  }

  let #(before, after) = at_cursor(line, input.cursor_x)

  // The words are laid out after what stands before the cursor, which leaves the
  // cursor at their end. What stood after it then follows on that line.
  let placed =
    textarea.state_from_string(before <> text_hygiene.multiline(words))
  let last = list.length(placed.lines) - 1
  let joined =
    list.index_map(placed.lines, fn(each, index) {
      case index == last {
        True -> each <> after
        False -> each
      }
    })

  textarea.TextAreaState(
    lines: list.flatten([above, joined, below]),
    cursor_x: placed.cursor_x,
    cursor_y: list.length(above) + placed.cursor_y,
  )
}

/// The text wrapped to the width, with the cursor drawn and its row marked, so
/// that a window keeps it on screen.
///
/// ## Examples
///
/// ```gleam
/// // project_editor.rows(input, 80)
/// ```
pub fn rows(
  input: textarea.TextAreaState,
  width: Int,
) -> List(project_rows.Row) {
  list.index_map(input.lines, fn(line, index) {
    case index == input.cursor_y {
      False -> project_rows.wrapped(line, theme.overlay_plain(), width)
      True -> cursor_rows(line, input.cursor_x, width)
    }
  })
  |> list.flatten
}

/// The cursor's line. Only the rows up to the one that holds the cursor are
/// counted, because the text after it can wrap in any way.
fn cursor_rows(line: String, at: Int, width: Int) -> List(project_rows.Row) {
  let #(before, after) = at_cursor(line, at)
  let look = theme.overlay_current()
  let row = list.length(project_rows.wrapped(before <> cursor, look, width)) - 1

  project_rows.wrapped(before <> cursor <> after, look, width)
  |> list.index_map(fn(each, index) {
    project_rows.Row(..each, mark: project_rows.marked(index, row))
  })
}

/// A line's text on either side of a column.
fn at_cursor(line: String, column: Int) -> #(String, String) {
  let before = text.truncate(line, column, "")
  #(before, string.drop_start(line, string.length(before)))
}
