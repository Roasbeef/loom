//// The rows that the pages of the project screen are made of.
////
//// `tui/project_screen` draws several pages, and the larger ones are modules of
//// their own. All of them end in a list of `Row`, so that one window decides what
//// fits. A row is marked when it is the highlighted one, and `window` keeps the
//// marked row on screen.
////
//// ## Flow
////
//// `plain`, `wrapped`, `spaced`, `indented`, `choice` → `window` or `lines`

import etui/span
import etui/style
import etui/text
import gleam/int
import gleam/list
import gleam/string
import session_view/text_hygiene
import tui/theme

/// Whether a row is the highlighted one.
pub type Mark {
  /// The row under the cursor.
  Marked

  /// Any other row.
  Unmarked
}

/// One drawn line of a page.
pub type Row {
  Row(
    /// What it shows, already cut or wrapped to the page's width.
    line: span.Line,
    /// Whether the window has to keep it on screen.
    mark: Mark,
  )
}

/// Whether the row at `index` is the highlighted one.
///
/// ## Examples
///
/// ```gleam
/// assert project_rows.marked(1, 1) == project_rows.Marked
/// ```
pub fn marked(index: Int, selected: Int) -> Mark {
  case index == selected {
    True -> Marked
    False -> Unmarked
  }
}

/// One unmarked line in one style. The caller cuts it to the width.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.plain("No open question.", theme.overlay_quiet())
/// ```
pub fn plain(words: String, appearance: style.Style) -> Row {
  Row(span.line_new([span.span_styled(words, appearance)]), Unmarked)
}

/// One unmarked line in one style, cut to the width.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.fitted("/a/long/path", theme.overlay_quiet(), 40)
/// ```
pub fn fitted(words: String, appearance: style.Style, width: Int) -> Row {
  plain(text.truncate(words, width, "…"), appearance)
}

/// Text wrapped to the width, one row per line. The words are made safe again
/// here, because a notice is built from the daemon's code.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.wrapped("a long sentence", theme.overlay_plain(), 40)
/// ```
pub fn wrapped(
  words: String,
  appearance: style.Style,
  width: Int,
) -> List(Row) {
  text_hygiene.multiline(words)
  |> string.split("\n")
  |> list.map(fn(line) { span.line_new([span.span_styled(line, appearance)]) })
  |> span.text_new
  |> span.wrap(int.max(1, width))
  |> fn(done) { done.lines }
  |> list.map(fn(line) { Row(line, Unmarked) })
}

/// Text wrapped to the width and set in by `indent` cells. Wrapping drops the
/// spaces a line starts with, so they are put in front of each row afterwards.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.indented("who reads this", theme.overlay_quiet(), 4, 40)
/// ```
pub fn indented(
  words: String,
  appearance: style.Style,
  indent: Int,
  width: Int,
) -> List(Row) {
  let edge = span.span_styled(string.repeat(" ", indent), appearance)

  wrapped(words, appearance, width - indent)
  |> list.map(fn(row) {
    Row(..row, line: span.line_new([edge, ..row.line.spans]))
  })
}

/// Text wrapped to the width with its spaces kept, for text whose layout means
/// something: an edited text, whose cursor has to stand where typing goes, and an
/// answer with nested lists or code in it. `wrapped` puts one space between words
/// and none before the first.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.spaced("- one\n  - two", theme.overlay_plain(), 40)
/// ```
pub fn spaced(words: String, appearance: style.Style, width: Int) -> List(Row) {
  text_hygiene.multiline(words)
  |> string.split("\n")
  |> list.flat_map(broken(_, int.max(1, width)))
  |> list.map(fn(row) {
    plain(text.truncate(row, int.max(1, width), ""), appearance)
  })
}

/// One line broken between words. Each word keeps the space after it, so the
/// rows joined together are the line.
fn broken(line: String, width: Int) -> List(String) {
  let #(rows, last) =
    string.split(line, " ")
    |> list.intersperse(" ")
    |> list.fold(#([], ""), fn(held, piece) {
      let #(rows, row) = held
      let room = text.cell_width(row) + text.cell_width(piece) <= width

      // A space may hang over the edge, where it is not drawn, because a row that
      // began with it would look indented.
      case room || piece == " " && row != "" {
        True -> #(rows, row <> piece)
        False -> cut(kept(rows, row), piece, width)
      }
    })

  list.reverse([last, ..rows])
}

/// The rows with one more, unless it is empty.
fn kept(rows: List(String), row: String) -> List(String) {
  case row {
    "" -> rows
    _ -> [row, ..rows]
  }
}

/// A word at the start of a row, cut at the edge as often as it takes.
fn cut(
  rows: List(String),
  word: String,
  width: Int,
) -> #(List(String), String) {
  // A character wider than the page is still taken, or this would not end.
  let head = case text.truncate(word, width, "") {
    "" -> string.slice(word, 0, 1)
    head -> head
  }

  // What is left of the word goes on to the next row.
  case string.drop_start(word, string.length(head)) {
    "" -> #(rows, head)
    rest -> cut([head, ..rows], rest, width)
  }
}

/// One row of a list a person moves through: a label, and a short word at the
/// right edge. Every row has the same columns, and the highlighted one carries a
/// mark and a raised background.
///
/// ## Examples
///
/// ```gleam
/// // project_rows.choice("Fix the sweep", "3d", project_rows.Marked, 80)
/// ```
pub fn choice(label: String, aside: String, mark: Mark, width: Int) -> Row {
  let tail = text.cell_width(aside)
  let room = int.max(1, width - 3 - tail)
  let words = text.pad_right(text.truncate(label, room, "…"), room) <> " "

  // The highlight changes the look of a row and none of its text.
  let #(edge, lead, body, end) = case mark {
    Marked -> #(
      "▸ ",
      style.new(theme.signal, theme.raised, style.bold()),
      style.new(theme.paper, theme.raised, style.bold()),
      style.new(theme.quiet, theme.raised, style.none()),
    )
    Unmarked -> #(
      "  ",
      theme.overlay_plain(),
      theme.overlay_plain(),
      theme.overlay_quiet(),
    )
  }

  Row(
    span.line_new([
      span.span_styled(edge, lead),
      span.span_styled(words, body),
      span.span_styled(aside, end),
    ]),
    mark,
  )
}

/// The lines of the rows that fit, with the marked row kept on screen: the
/// window starts at the first row when the mark is in it, and otherwise ends at
/// the mark.
///
/// ## Examples
///
/// ```gleam
/// assert project_rows.window([], 10) == []
/// ```
pub fn window(rows: List(Row), height: Int) -> List(span.Line) {
  let mark =
    list.index_map(rows, fn(each, index) { #(each.mark, index) })
    |> list.find(fn(pair) { pair.0 == Marked })

  // The window scrolls only when the marked row would fall below it.
  let start = case mark {
    Ok(#(_, index)) -> int.max(0, index - height + 1)
    Error(Nil) -> 0
  }

  rows
  |> list.drop(start)
  |> list.take(height)
  |> lines
}

/// The rows' lines, for a page that has already decided what fits.
///
/// ## Examples
///
/// ```gleam
/// assert project_rows.lines([]) == []
/// ```
pub fn lines(rows: List(Row)) -> List(span.Line) {
  list.map(rows, fn(each) { each.line })
}
