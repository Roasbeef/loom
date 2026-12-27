//// The conversation page of the project screen: what the owner and the project's
//// router said to each other, and a line to say more on (protocol-change/139).
////
//// The newest entry is at the bottom, above the input. The page scrolls back with
//// Up and PageUp, and reaching the top asks for the page of older entries. What
//// is held and how a fresh read joins it is `session_view/project_conversation`.
////
//// A message is not lost and is not sent twice. The text stays in the input until
//// the daemon has taken it. It is sent with a request id, and a send that failed
//// keeps that id for the same text, so that a message whose reply was lost is
//// answered as one the daemon already has. While a message is on its way the
//// input is locked, because an edit then would belong to neither.
////
//// The page needs its size to scroll, and a key arrives without one. `resized`
//// records the size the shell draws at, and the keys use that.
////
//// Every text on the page is external, the router's too, because the router has
//// read what strangers wrote. It is drawn as text and never as markup.
////
//// ## Flow
////
//// `new` → `resized` → `update` → `queued` → `sent` or `failed` → `rows`

import etui/keys
import etui/style
import etui/widgets/textarea
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_board
import session_view/project_conversation.{type Conversation, type Entry} as conversation
import tui/project_editor
import tui/project_rows.{type Row}
import tui/theme

/// The most bytes the daemon takes in a message.
const message_limit = 32_768

/// The most rows of the input that are drawn.
const input_rows = 6

/// Where the message being sent stands.
pub type Outgoing {
  /// Nothing is being sent.
  NoMessage

  /// The shell should send it.
  Queued(
    /// The id that makes a second send of it harmless.
    request: String,
    /// The message.
    text: String,
  )

  /// The shell is sending it.
  Sending(
    /// The id it was sent with.
    request: String,
    /// The message.
    text: String,
  )

  /// The daemon has it, and the page that shows it has not been read yet.
  Taken

  /// The send failed, and the daemon may have the message or not.
  Unsent(
    /// The id it was sent with.
    request: String,
    /// The message.
    text: String,
  )
}

/// Where the read of older entries stands.
pub type Older {
  /// Nobody asked for any.
  Unasked

  /// The shell should read them.
  Wanted

  /// The shell is reading them.
  Reading
}

/// The page.
pub type State {
  State(
    /// The entries as last read; none until the first read answers.
    held: Option(Conversation),
    /// The message being written.
    draft: textarea.TextAreaState,
    /// The message being sent.
    outgoing: Outgoing,
    /// The read of older entries.
    older: Older,
    /// How many rows the page is scrolled up from its end.
    scroll: Int,
    /// The width the shell draws at.
    width: Int,
    /// The height the shell draws at.
    height: Int,
  )
}

/// What the screen should do after a key.
pub type Action {
  /// Keep the page with this state.
  Continue(state: State)

  /// Keep the page and say something.
  Say(state: State, words: String)

  /// Leave the page.
  Leave

  /// Send this message. The shell gives it an id with `queued`.
  Post(state: State, text: String)
}

/// The page before anything was read.
///
/// ## Examples
///
/// ```gleam
/// assert project_talk.new().held == None
/// ```
pub fn new() -> State {
  State(
    held: None,
    draft: textarea.state_new(),
    outgoing: NoMessage,
    older: Unasked,
    scroll: 0,
    width: 80,
    height: 24,
  )
}

/// Records the size the page is drawn at, and keeps the scroll inside it.
///
/// ## Examples
///
/// ```gleam
/// assert project_talk.resized(project_talk.new(), 100, 30).width == 100
/// ```
pub fn resized(state: State, width: Int, height: Int) -> State {
  let sized = State(..state, width:, height:)
  State(..sized, scroll: int.min(state.scroll, top(sized)))
}

// --- the shell's part --------------------------------------------------------

/// Queues a message under `fresh`, or under the id it already had when the same
/// text failed to send before.
///
/// ## Examples
///
/// ```gleam
/// let state = project_talk.queued(project_talk.new(), "hello", "tui-1")
/// assert state.outgoing == project_talk.Queued("tui-1", "hello")
/// ```
pub fn queued(state: State, text: String, fresh: String) -> State {
  // The same text after a failed send is the same message, whether or not the
  // daemon has it.
  let request = case state.outgoing {
    Unsent(request:, text: before) if before == text -> request
    Unsent(..) | NoMessage | Taken | Queued(..) | Sending(..) -> fresh
  }

  // The answer comes in at the end, so the page goes there.
  State(..state, outgoing: Queued(request:, text:), scroll: 0)
}

/// Records that the shell started what was asked for: the message, or else the
/// older entries.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.started(state)
/// ```
pub fn started(state: State) -> State {
  case state.outgoing, state.older {
    Queued(request:, text:), _ ->
      State(..state, outgoing: Sending(request:, text:))
    _, Wanted -> State(..state, older: Reading)
    _, _ -> state
  }
}

/// Files that the daemon took a message. The input empties if that is the message
/// it holds.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.sent(state, "tui-1")
/// ```
pub fn sent(state: State, request: String) -> State {
  case state.outgoing {
    Sending(request: held, ..) if held == request ->
      State(..state, outgoing: Taken, draft: textarea.state_new())
    Sending(..) | NoMessage | Taken | Queued(..) | Unsent(..) -> state
  }
}

/// Files a job that did not complete. The message stays in the input, and the
/// older entries can be asked for again.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.failed(state)
/// ```
pub fn failed(state: State) -> State {
  // Only a message that was on its way has lost its reply.
  let outgoing = case state.outgoing {
    Sending(request:, text:) -> Unsent(request:, text:)
    NoMessage | Taken | Queued(..) | Unsent(..) -> state.outgoing
  }

  // A read that was not started yet is still to be made.
  let older = case state.older {
    Reading -> Unasked
    Unasked | Wanted -> state.older
  }

  State(..state, outgoing:, older:)
}

/// Files the newest page. A person who scrolled up keeps their place: the rows
/// that came in below are added to the scroll.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.refreshed(state, page)
/// ```
pub fn refreshed(state: State, page: Conversation) -> State {
  // The first page has nothing to join.
  let next = case state.held {
    Some(held) -> conversation.refreshed(held, page)
    None -> page
  }

  // The daemon had the message before this read began, so the page shows it.
  let outgoing = case state.outgoing {
    Taken -> NoMessage
    NoMessage | Queued(..) | Sending(..) | Unsent(..) -> state.outgoing
  }

  // Entries can be dropped by the daemon until there is nothing older to read.
  let older = case state.older, next.earlier {
    Wanted, None -> Unasked
    _, _ -> state.older
  }

  let read = State(..state, held: Some(next), outgoing:, older:)

  // At the end there is no place to keep, and new entries push the old ones up.
  case state.scroll {
    0 -> read
    scroll -> {
      let grown = list.length(entry_rows(read, 0)) - scrolled_over(state)
      State(..read, scroll: int.clamp(scroll + grown, 0, top(read)))
    }
  }
}

/// How many rows the entries had before a read.
fn scrolled_over(state: State) -> Int {
  list.length(entry_rows(state, 0))
}

/// Files a page of older entries, which was asked for as those before `asked`.
/// They go in above, so the scroll, which counts from the end, stays right.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.extended(state, 41, page)
/// ```
pub fn extended(state: State, asked: Int, page: Conversation) -> State {
  let held =
    option.map(state.held, fn(held) { conversation.extended(held, asked, page) })
  State(..state, held:, older: Unasked)
}

// --- keys --------------------------------------------------------------------

/// Handles one key. The input always has the keyboard, so letters are text, and
/// Up and Down scroll.
///
/// ## Examples
///
/// ```gleam
/// assert project_talk.update(keys.Escape, project_talk.new())
///   == project_talk.Leave
/// ```
pub fn update(key: keys.Key, state: State) -> Action {
  // Reading works while a message is on its way, and writing does not.
  case key, busy(state) {
    keys.Escape, _ -> Leave
    keys.Up, _ -> Continue(scrolled(state, 1))
    keys.Down, _ -> Continue(scrolled(state, -1))
    keys.PageUp, _ -> Continue(scrolled(state, view_height(state)))
    keys.PageDown, _ -> Continue(scrolled(state, -view_height(state)))
    _, True -> Continue(state)
    keys.Enter, False -> posting(state)
    keys.Ctrl("j"), False | keys.Alt("enter"), False ->
      Continue(State(..state, draft: project_editor.broken(state.draft)))
    _, False ->
      Continue(State(..state, draft: project_editor.typed(key, state.draft)))
  }
}

/// Puts pasted text in the input.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.update_pasted("text", state)
/// ```
pub fn update_pasted(pasted: String, state: State) -> Action {
  case busy(state) {
    True -> Continue(state)
    False ->
      Continue(
        State(..state, draft: project_editor.pasted(state.draft, pasted)),
      )
  }
}

/// Whether a message is on its way.
fn busy(state: State) -> Bool {
  case state.outgoing {
    Queued(..) | Sending(..) -> True
    NoMessage | Taken | Unsent(..) -> False
  }
}

/// Enter: sends what the input holds, if it says something the daemon would take.
fn posting(state: State) -> Action {
  let text = string.trim(textarea.value(state.draft))

  // An empty input is not a message, and one the daemon would refuse stays.
  case text, string.byte_size(text) > message_limit {
    "", _ -> Continue(state)
    _, True ->
      Say(
        state,
        "A message can be at most "
          <> int.to_string(message_limit)
          <> " bytes long.",
      )
    _, False -> Post(state, text)
  }
}

/// Scrolls up by `rows`, or down when it is negative. A scroll up that meets the
/// top asks for older entries, if the conversation has any.
fn scrolled(state: State, rows: Int) -> State {
  let highest = top(state)
  let scroll = int.clamp(state.scroll + rows, 0, highest)
  let earlier = option.then(state.held, fn(held) { held.earlier })

  // One read at a time, and only when a scroll up can go no further.
  case rows > 0 && scroll == highest, earlier, state.older {
    True, Some(_), Unasked -> State(..state, scroll:, older: Wanted)
    _, _, _ -> State(..state, scroll:)
  }
}

/// The furthest the page scrolls up.
fn top(state: State) -> Int {
  int.max(0, list.length(entry_rows(state, 0)) - view_height(state))
}

/// How many rows the entries have, above the input and the line between them.
fn view_height(state: State) -> Int {
  int.max(1, state.height - list.length(composer(state)) - 1)
}

// --- drawing -----------------------------------------------------------------

/// The page's rows, exactly as many as it is high: the entries, a line, and the
/// input. `notice` is drawn on the line, so that it moves nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_talk.rows(state, "", now_ms)
/// ```
pub fn rows(state: State, notice: String, now_ms: Int) -> List(Row) {
  let height = view_height(state)
  let all = entry_rows(state, now_ms)
  let shown = int.min(height, list.length(all))
  let from = int.max(0, list.length(all) - shown - state.scroll)
  let window = list.take(list.drop(all, from), height)
  let filler =
    list.repeat(
      project_rows.plain("", theme.overlay_plain()),
      height - list.length(window),
    )

  list.flatten([window, filler, [status(state, notice)], composer(state)])
}

/// The key hints.
///
/// ## Examples
///
/// ```gleam
/// assert string.contains(project_talk.help(), "Enter send")
/// ```
pub fn help() -> String {
  "Enter send · Ctrl+J new line · ↑/↓ PgUp/PgDn scroll · Esc back"
}

/// The line between the entries and the input: what went wrong, or where a
/// message stands, or how far up the page is.
fn status(state: State, notice: String) -> Row {
  // What went wrong is said before where a message stands, and that before how
  // far up the page is.
  let #(words, look) = case notice, standing(state), state.older {
    "", Queued(..), _ | "", Sending(..), _ -> #(
      "Sending...",
      theme.overlay_quiet(),
    )
    "", Taken, _ -> #("Sent.", theme.overlay_quiet())
    "", Unsent(..), _ -> #(
      "Not sent. Enter tries again.",
      theme.overlay_signal(),
    )
    "", NoMessage, Wanted | "", NoMessage, Reading -> #(
      "Reading older messages...",
      theme.overlay_quiet(),
    )
    "", NoMessage, Unasked -> #(place_words(state), theme.overlay_quiet())
    words, _, _ -> #(words, theme.overlay_signal())
  }

  project_rows.fitted(words, look, state.width)
}

/// Where the message stands. One that failed is retried by Enter only while the
/// input still holds it, and an edited one is a new message.
fn standing(state: State) -> Outgoing {
  let draft = string.trim(textarea.value(state.draft))

  // Every other standing is about the message itself and not about the input.
  case state.outgoing {
    Unsent(text:, ..) if text != draft -> NoMessage
    NoMessage | Queued(..) | Sending(..) | Taken | Unsent(..) -> state.outgoing
  }
}

/// Where the page is, when that is not its end.
fn place_words(state: State) -> String {
  case state.scroll {
    0 -> string.repeat("─", state.width)
    rows -> "↓ " <> int.to_string(rows) <> " more lines"
  }
}

/// The input, of which the rows around the cursor are drawn.
fn composer(state: State) -> List(Row) {
  case textarea.value(state.draft) {
    "" -> [
      project_rows.plain(
        "▏Ask the router something, or tell it what you want done",
        theme.overlay_quiet(),
      ),
    ]
    _ ->
      project_editor.rows(state.draft, state.width)
      |> project_rows.window(input_rows)
      |> list.map(fn(line) { project_rows.Row(line, project_rows.Unmarked) })
  }
}

/// Every entry's rows, with a blank one between two entries.
fn entry_rows(state: State, now_ms: Int) -> List(Row) {
  case state.held {
    None -> [
      project_rows.plain("Reading the conversation...", theme.overlay_quiet()),
    ]
    Some(conversation.Conversation(entries: [], ..)) ->
      project_rows.wrapped(
        "Nothing has been said yet. Ask about the project, or describe work and "
          <> "the router opens a ticket for it.",
        theme.overlay_quiet(),
        state.width,
      )
    Some(held) ->
      list.map(held.entries, one_entry(_, state.width, now_ms))
      |> list.intersperse([project_rows.plain("", theme.overlay_plain())])
      |> list.flatten
  }
}

/// One entry. A ticket's change is one line, because the board has the rest of
/// it.
fn one_entry(entry: Entry, width: Int, now_ms: Int) -> List(Row) {
  // Each kind of entry is told by its heading, and a ticket by its mark.
  case entry {
    conversation.Post(at_ms:, text:, extent:, outcome:, ticket:, ..) -> {
      // An answered post has its answer below it, and needs no word here.
      let after = case conversation.outcome_words(outcome, ticket) {
        Some(words) -> " · " <> words
        None -> ""
      }

      spoken(
        "YOU" <> aged(at_ms, now_ms) <> after,
        theme.overlay_signal(),
        text,
        extent,
        width,
      )
    }
    conversation.Answer(at_ms:, text:, extent:, ..) ->
      spoken(
        "ROUTER" <> aged(at_ms, now_ms),
        theme.overlay_current(),
        text,
        extent,
        width,
      )
    conversation.Message(at_ms:, text:, extent:, want:, options:, about:, ..) -> {
      let subject = option.map(about, fn(title) { " · " <> title })

      // An open question is drawn as what needs the owner is.
      let #(after, look) = case want {
        conversation.AnAnswer -> #(" asks you", theme.overlay_signal())
        conversation.Nothing | conversation.NoLonger -> #(
          "",
          theme.overlay_current(),
        )
      }

      // Any post answers, so the suggestions are only words to type.
      let suggested =
        list.map(options, fn(each) {
          project_rows.fitted("  · " <> each, theme.overlay_quiet(), width)
        })
      spoken(
        "ROUTER" <> after <> aged(at_ms, now_ms) <> option.unwrap(subject, ""),
        look,
        text,
        extent,
        width,
      )
      |> list.append(suggested)
    }
    conversation.Ticket(at_ms:, ticket:, title:, change:, stage:, ..) -> {
      // An older ticket can have no title, and then its id names it.
      let named = case title {
        "" -> ticket
        _ -> title
      }

      [
        project_rows.fitted(
          "• "
            <> conversation.change_words(change, stage)
            <> aged(at_ms, now_ms)
            <> " · "
            <> named,
          theme.overlay_quiet(),
          width,
        ),
      ]
    }
  }
}

/// Something that was said: who said it and when, and then the text.
fn spoken(
  heading: String,
  look: style.Style,
  text: String,
  extent: conversation.Extent,
  width: Int,
) -> List(Row) {
  let body = project_rows.spaced(text, theme.overlay_plain(), width)

  // The daemon sends the start of a text that is too long for a page.
  let rest = case extent {
    conversation.Whole -> []
    conversation.Cut -> [
      project_rows.fitted(
        "… the rest is too long to show here",
        theme.overlay_quiet(),
        width,
      ),
    ]
  }

  [project_rows.fitted(heading, look, width), ..list.append(body, rest)]
}

fn aged(at_ms: Option(Int), now_ms: Int) -> String {
  case at_ms {
    Some(_) -> " · " <> project_board.age_words(at_ms, now_ms)
    None -> ""
  }
}
