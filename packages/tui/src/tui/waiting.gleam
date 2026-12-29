//// The Waiting screen: everything across sessions and projects that is
//// stopped until the owner does something.
////
//// A person with several sessions and a project learns of a blocked run only
//// by looking in each place. This screen is the one place that lists them. It
//// is an overlay like the session picker, holds a pure `State`, turns a key
//// into an `Action`, and draws itself. `tui/waiting_jobs` reads the daemon and
//// `tui/waiting_control` moves the reply and the actions between the two, so
//// nothing here performs I/O.
////
//// A row never decides anything. An approval is a command that will run on the
//// owner's machine, and a row has no room to show it, so Enter opens the
//// session or the project where the whole of it is on screen.
////
//// ## Flow
////
//// `new` → `observe` → `update` → `render`
////
//// 1. `new` opens the screen with its first read due.
//// 2. `observe` files a read, putting the rows in the order a person should
////    take them, and keeps the cursor on the row it was on.
//// 3. `update` moves the cursor, opens the row, asks for another read or
////    closes.
//// 4. `render` draws the title, the rows and the keys.

import etui/buffer
import etui/geometry.{type Rect}
import etui/keys
import etui/span
import etui/style
import etui/text
import etui/widgets/paragraph
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/text_hygiene
import tui/theme

/// One thing that is stopped until the owner acts.
pub type Item {
  /// A session holds commands that need the owner's approval.
  Approval(
    /// The session's canonical id.
    session: String,
    /// The session's name.
    name: String,
    /// The session's workspace.
    workspace: String,
    /// How many approvals are waiting.
    count: Int,
  )

  /// A session has open questions for the owner.
  Question(
    /// The session's canonical id.
    session: String,
    /// The session's name.
    name: String,
    /// The session's workspace.
    workspace: String,
    /// How many questions are open.
    count: Int,
  )

  /// A project ticket is at a stage that needs a person.
  Ticket(
    /// The project's id.
    project: String,
    /// The project's workspace, which is what opens its board.
    workspace: String,
    /// The project's name.
    name: String,
    /// The ticket's id.
    ticket: String,
    /// The ticket's title.
    title: String,
    /// The daemon's stage word, such as `person/review`.
    stage: String,
  )

  /// A session's last run failed and nothing is running.
  FailedRun(
    /// The session's canonical id.
    session: String,
    /// The session's name.
    name: String,
    /// The session's workspace.
    workspace: String,
  )
}

/// What one read of the daemon found.
pub type Report {
  Report(
    /// The rows, in no particular order.
    items: List(Item),
    /// Sentences about what could not be read, so that an empty list is never
    /// taken for proof that nothing waits.
    gaps: List(String),
  )
}

/// Where the screen's read stands.
pub type Fetch {
  /// A read should start when the daemon's control slot is free.
  Due

  /// A read is on its way.
  Asking

  /// Nothing is wanted.
  Settled
}

/// The screen.
pub type State {
  State(
    /// The newest rows, or none before the first answer.
    report: Option(Report),
    /// Whether a read is wanted or on its way.
    fetch: Fetch,
    /// Why the last read did not complete, if it did not.
    failure: Option(String),
    /// The index of the highlighted row.
    cursor: Int,
  )
}

/// What a key asks the shell to do.
pub type Action {
  /// Keep the screen with this state.
  Stay(State)

  /// Leave the screen.
  Close

  /// Attach to a session, where the whole of the thing waiting is on screen.
  OpenSession(session: String)

  /// Open the board of the project on a workspace.
  OpenProject(workspace: String)
}

/// A screen with nothing read yet and its first read due.
///
/// ## Examples
///
/// ```gleam
/// assert waiting.new().fetch == waiting.Due
/// ```
pub fn new() -> State {
  State(report: None, fetch: Due, failure: None, cursor: 0)
}

/// Marks the read as started.
///
/// ## Examples
///
/// ```gleam
/// assert waiting.asking(waiting.new()).fetch == waiting.Asking
/// ```
pub fn asking(state: State) -> State {
  State(..state, fetch: Asking)
}

/// Files a read. The cursor stays on the row it was on when that row is still
/// there, so that a refresh does not move Enter onto something else.
///
/// ## Examples
///
/// ```gleam
/// let report = waiting.Report([], [])
/// assert waiting.observe(waiting.new(), report).fetch == waiting.Settled
/// ```
pub fn observe(state: State, report: Report) -> State {
  let ordered = Report(..report, items: ordered(report.items))
  let held = selected(state) |> option.map(key_of)
  let cursor =
    held
    |> option.to_result(Nil)
    |> result.try(fn(key) { index_of(ordered.items, key, 0) })
    |> result.lazy_unwrap(fn() {
      int.min(state.cursor, last_index(ordered.items))
    })

  State(report: Some(ordered), fetch: Settled, failure: None, cursor:)
}

/// Records that the read did not complete. The rows already on screen stay.
///
/// ## Examples
///
/// ```gleam
/// assert waiting.failed(waiting.new(), "timed out").failure != None
/// ```
pub fn failed(state: State, reason: String) -> State {
  State(..state, fetch: Settled, failure: Some(reason))
}

/// The rows in the order a person should take them: what holds a running agent
/// first, then questions, then tickets, then runs that stopped on their own.
///
/// ## Examples
///
/// ```gleam
/// let failed = waiting.FailedRun("s1", "one", "/w")
/// let approval = waiting.Approval("s2", "two", "/w", 1)
/// assert waiting.ordered([failed, approval]) == [approval, failed]
/// ```
pub fn ordered(items: List(Item)) -> List(Item) {
  list.sort(items, fn(a, b) { int.compare(rank(a), rank(b)) })
}

/// The highlighted row.
///
/// ## Examples
///
/// ```gleam
/// assert waiting.selected(waiting.new()) == None
/// ```
pub fn selected(state: State) -> Option(Item) {
  rows(state)
  |> list.drop(state.cursor)
  |> list.first
  |> option.from_result
}

/// Handles one key.
///
/// ## Examples
///
/// ```gleam
/// assert waiting.update(keys.Escape, waiting.new()) == waiting.Close
/// ```
pub fn update(key: keys.Key, state: State) -> Action {
  let count = list.length(rows(state))

  // Movement is clamped; Ctrl+N is the chord that opened the screen and wraps,
  // so a person can walk the whole list with one hand.
  case key {
    keys.Escape -> Close
    keys.Up | keys.Char("k") ->
      Stay(State(..state, cursor: int.max(0, state.cursor - 1)))
    keys.Down | keys.Char("j") ->
      Stay(
        State(..state, cursor: int.min(int.max(0, count - 1), state.cursor + 1)),
      )
    keys.Ctrl("n") ->
      Stay(
        State(..state, cursor: case state.cursor + 1 < count {
          True -> state.cursor + 1
          False -> 0
        }),
      )

    // A read already on its way answers the request.
    keys.Char("r") ->
      case state.fetch {
        Settled -> Stay(State(..state, fetch: Due))
        Due | Asking -> Stay(state)
      }

    keys.Enter -> open(state)

    _ -> Stay(state)
  }
}

/// Draws the screen over the conversation.
///
/// ## Examples
///
/// ```gleam
/// // waiting.render(buffer, screen, state)
/// ```
pub fn render(buf: buffer.Buffer, screen: Rect, state: State) -> buffer.Buffer {
  let width = int.max(1, screen.size.width - 4)
  let height = int.max(1, screen.size.height - 2)
  let area =
    geometry.rect_new(
      screen.position.x + 2,
      screen.position.y + 1,
      width,
      height,
    )

  // The title and the rule take two rows, and the notices and keys take what
  // they need from the bottom.
  let foot = footer(state, width)
  let room = int.max(0, height - 2 - list.length(foot))
  let body = window(body_lines(state, width), state.cursor, room)
  let blanks =
    list.repeat(span.line_new([]), int.max(0, room - list.length(body)))

  buf
  |> buffer.clear(screen)
  |> buffer.set_style(screen, theme.overlay_plain())
  |> paragraph.render_styled(
    area,
    list.flatten([
      [
        heading(state),
        span.line_new([
          span.span_styled(
            string.repeat("─", width),
            style.new(theme.divider, theme.graphite, style.none()),
          ),
        ]),
      ],
      body,
      blanks,
      foot,
    ]),
  )
}

/// Enter opens the place where the row's thing can be seen whole.
fn open(state: State) -> Action {
  case selected(state) {
    None -> Stay(state)
    Some(Approval(session:, ..)) -> OpenSession(session)
    Some(Question(session:, ..)) -> OpenSession(session)
    Some(FailedRun(session:, ..)) -> OpenSession(session)
    Some(Ticket(workspace:, ..)) -> OpenProject(workspace)
  }
}

/// The rows on screen.
fn rows(state: State) -> List(Item) {
  case state.report {
    Some(report) -> report.items
    None -> []
  }
}

/// How urgent a row is; lower is first.
fn rank(item: Item) -> Int {
  case item {
    Approval(..) -> 0
    Question(..) -> 1
    Ticket(..) -> 2
    FailedRun(..) -> 3
  }
}

/// What identifies a row across reads.
fn key_of(item: Item) -> #(Int, String, String) {
  case item {
    Approval(session:, ..) -> #(0, session, "")
    Question(session:, ..) -> #(1, session, "")
    Ticket(project:, ticket:, ..) -> #(2, project, ticket)
    FailedRun(session:, ..) -> #(3, session, "")
  }
}

/// The position of the row with `key`.
fn index_of(
  items: List(Item),
  key: #(Int, String, String),
  index: Int,
) -> Result(Int, Nil) {
  case items {
    [] -> Error(Nil)
    [first, ..rest] ->
      case key_of(first) == key {
        True -> Ok(index)
        False -> index_of(rest, key, index + 1)
      }
  }
}

/// The index of the last row, or zero for none.
fn last_index(items: List(Item)) -> Int {
  int.max(0, list.length(items) - 1)
}

/// The title row, with the count once it is known.
fn heading(state: State) -> span.Line {
  // The count is left off until a read has answered, so it never says zero for
  // not yet known.
  let count = case state.report {
    Some(report) -> " · " <> int.to_string(list.length(report.items))
    None -> ""
  }

  span.line_new([
    span.span_styled("Waiting" <> count, theme.overlay_signal()),
    span.span_styled(
      case state.fetch {
        Asking | Due -> "  reading…"
        Settled -> ""
      },
      theme.overlay_quiet(),
    ),
  ])
}

/// The rows, or the one sentence that stands for them.
fn body_lines(state: State, width: Int) -> List(span.Line) {
  case state.report, rows(state) {
    None, _ -> []
    Some(report), [] -> [
      span.line_new([
        span.span_styled(
          case report.gaps {
            [] -> "Nothing is waiting on you."
            _ -> "Nothing was found, but not everything could be read."
          },
          theme.overlay_quiet(),
        ),
      ]),
    ]
    Some(_), items ->
      list.index_map(items, fn(item, index) {
        // Only the row the cursor is on is marked.
        row(
          item,
          case index == state.cursor {
            True -> Chosen
            False -> Other
          },
          width,
        )
      })
  }
}

/// Whether a row is the one the cursor is on.
type Highlight {
  Chosen
  Other
}

/// One row: the marker, the mark, what kind of thing it is, what it is, and
/// where it is.
fn row(item: Item, highlight: Highlight, width: Int) -> span.Line {
  let #(mark, kind, what, place) = words(item)

  // The highlight is a marker in the margin, so the columns do not move.
  let marker = case highlight {
    Chosen -> "› "
    Other -> "  "
  }

  let head = marker <> mark <> " " <> string.pad_end(kind, 11, " ")
  let room = int.max(0, width - text.cell_width(head))
  let shown = text.truncate(what, room, "…")
  let rest = int.max(0, room - text.cell_width(shown) - 2)

  span.line_new([
    span.span_styled(head, case item {
      FailedRun(..) -> style.new(theme.danger, theme.graphite, style.bold())
      Approval(..) | Question(..) | Ticket(..) -> theme.overlay_attention()
    }),
    span.span_styled(shown, case highlight {
      Chosen -> theme.overlay_current()
      Other -> theme.overlay_plain()
    }),
    span.span_styled(
      case rest > 0 {
        True -> "  " <> text.truncate(place, rest, "…")
        False -> ""
      },
      theme.overlay_quiet(),
    ),
  ])
}

/// The four columns of a row. Every string that came from outside is made safe
/// here, where it is about to be drawn.
fn words(item: Item) -> #(String, String, String, String) {
  let safe = text_hygiene.single_line

  // A count of one is left unsaid.
  case item {
    Approval(name:, workspace:, count:, ..) -> #(
      "◆",
      "approval",
      safe(name) <> times(count),
      safe(workspace),
    )
    Question(name:, workspace:, count:, ..) -> #(
      "◆",
      "question",
      safe(name) <> times(count),
      safe(workspace),
    )
    Ticket(name:, title:, stage:, ..) -> #(
      "◆",
      stage_kind(stage),
      safe(title),
      safe(name),
    )
    FailedRun(name:, workspace:, ..) -> #(
      "■",
      "failed",
      safe(name),
      safe(workspace),
    )
  }
}

/// ` ×3`, or nothing for one.
fn times(count: Int) -> String {
  case count > 1 {
    True -> " ×" <> int.to_string(count)
    False -> ""
  }
}

/// The word after `person/`, which is what the person is asked to do.
fn stage_kind(stage: String) -> String {
  case string.split_once(stage, "/") {
    Ok(#(_, word)) -> text.truncate(text_hygiene.single_line(word), 10, "…")
    Error(Nil) -> "ticket"
  }
}

/// The notices and the keys, which sit at the bottom.
fn footer(state: State, width: Int) -> List(span.Line) {
  // A failure is said first, because it is why the rows may be old.
  let gaps = case state.report {
    Some(report) -> report.gaps
    None -> []
  }

  // Then what the last answer could not read.
  let notices = case state.failure {
    Some(reason) -> [text_hygiene.single_line(reason), ..gaps]
    None -> gaps
  }

  let keys_line = "↑↓ move · Enter open · Ctrl+N next · r refresh · Esc back"
  let lines =
    list.map(notices, fn(notice) {
      span.line_new([
        span.span_styled(
          text.truncate(notice, width, "…"),
          theme.overlay_attention(),
        ),
      ])
    })

  list.append(lines, [
    span.line_new([
      span.span_styled(
        text.truncate(keys_line, width, "…"),
        theme.overlay_quiet(),
      ),
    ]),
  ])
}

/// The `height` rows around the cursor.
fn window(lines: List(span.Line), cursor: Int, height: Int) -> List(span.Line) {
  let skipped = int.max(0, cursor - height + 1)
  lines |> list.drop(skipped) |> list.take(height)
}
