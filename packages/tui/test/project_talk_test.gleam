//// The project's conversation page (protocol-change/139): a message is neither
//// lost nor sent twice, and scrolling reads older entries and keeps its place.

import etui/keys
import etui/widgets/textarea
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_conversation as conversation
import tui/project_talk as talk

fn page(from: Int, to: Int, earlier: Option(Int)) -> conversation.Conversation {
  conversation.Conversation(
    entries: numbers(from, to)
      |> list.map(fn(seq) {
        conversation.Answer(
          seq:,
          at_ms: None,
          trigger: "t",
          text: "line " <> int.to_string(seq) <> ".",
          extent: conversation.Whole,
          marks: [],
        )
      }),
    earlier:,
  )
}

fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}

fn holding(page: conversation.Conversation) -> talk.State {
  talk.new() |> talk.resized(60, 12) |> talk.refreshed(page)
}

fn press(state: talk.State, keys: List(keys.Key)) -> talk.State {
  list.fold(keys, state, fn(state, key) {
    let assert talk.Continue(state) = talk.update(key, state)
      as "the key changes the page"
    state
  })
}

fn text(state: talk.State) -> String {
  talk.rows(state, "", 0)
  |> list.map(fn(row) {
    list.map(row.line.spans, fn(span) { span.content }) |> string.concat
  })
  |> string.join("\n")
}

pub fn the_page_is_as_high_as_it_was_told_and_ends_with_the_newest_test() {
  let state = holding(page(10, 30, Some(10)))
  assert list.length(talk.rows(state, "", 0)) == 12
  assert string.contains(text(state), "line 30.")
  assert !string.contains(text(state), "line 10.")
  assert list.length(talk.rows(holding(page(1, 1, None)), "", 0)) == 12
}

pub fn a_message_stays_until_the_daemon_has_it_test() {
  let written =
    press(holding(page(1, 1, None)), [keys.Char("h"), keys.Char("i")])
  let assert talk.Post(_, "hi") = talk.update(keys.Enter, written)
    as "Enter posts the text"

  let sending = talk.started(talk.queued(written, "hi", "id-1"))
  assert sending.outgoing == talk.Sending("id-1", "hi")
  assert textarea.value(sending.draft) == "hi"

  // An edit now would belong to neither message.
  assert press(sending, [keys.Char("!")]) == sending
  assert talk.update(keys.Enter, sending) == talk.Continue(sending)

  // A reply about another message empties nothing.
  assert talk.sent(sending, "id-0") == sending
  let sent = talk.sent(sending, "id-1")
  assert sent.outgoing == talk.Taken

  // The page that shows the message ends that.
  assert talk.refreshed(sent, page(1, 2, None)).outgoing == talk.NoMessage
  assert textarea.value(sent.draft) == ""
}

// The daemon may have taken a message whose reply was lost. The id is what lets it
// say so.
pub fn a_failed_send_keeps_its_id_for_the_same_text_only_test() {
  let lost =
    press(holding(page(1, 1, None)), [keys.Char("h")])
    |> talk.queued("h", "id-1")
    |> talk.started
    |> talk.failed
  assert lost.outgoing == talk.Unsent("id-1", "h")
  assert string.contains(text(lost), "Not sent")

  assert talk.queued(lost, "h", "id-2").outgoing == talk.Queued("id-1", "h")
  assert talk.queued(lost, "other", "id-2").outgoing
    == talk.Queued("id-2", "other")
}

pub fn the_top_asks_for_older_entries_once_test() {
  let state = holding(page(10, 12, Some(10)))
  let top = press(state, [keys.PageUp, keys.PageUp])
  assert top.older == talk.Wanted

  let reading = talk.started(top)
  assert reading.older == talk.Reading
  assert press(reading, [keys.Up]).older == talk.Reading

  let read = talk.extended(reading, 10, page(1, 9, None))
  assert read.older == talk.Unasked

  // There is nothing above the start to ask for.
  let start = press(read, list.repeat(keys.PageUp, 10))
  assert start.older == talk.Unasked
  assert string.contains(text(start), "line 1.")
}

pub fn a_person_who_scrolled_up_keeps_their_place_test() {
  let up = press(holding(page(1, 20, None)), [keys.PageUp, keys.PageUp])
  let before = top_line(up)
  let after = top_line(talk.refreshed(up, page(1, 25, None)))
  assert after == before

  // At the end the page follows what comes in.
  let end = holding(page(1, 20, None))
  assert string.contains(
    text(talk.refreshed(end, page(1, 25, None))),
    "line 25.",
  )
}

pub fn older_entries_do_not_move_what_is_read_test() {
  let up = press(holding(page(10, 30, Some(10))), list.repeat(keys.PageUp, 9))
  let before = top_line(up)
  let read = talk.extended(talk.started(up), 10, page(1, 9, None))
  assert top_line(read) == before
}

fn top_line(state: talk.State) -> String {
  let assert Ok(line) = list.first(string.split(text(state), "\n"))
    as "the page has rows"
  let assert Ok(next) =
    list.first(list.drop(string.split(text(state), "\n"), 1))
    as "the page has two rows"
  line <> next
}

pub fn an_empty_message_and_one_too_long_are_not_sent_test() {
  let state = holding(page(1, 1, None))
  assert talk.update(keys.Enter, state) == talk.Continue(state)
  let assert talk.Continue(long) =
    talk.update_pasted(string.repeat("x", 32_769), state)
    as "the paste goes in"
  let assert talk.Say(_, words) = talk.update(keys.Enter, long)
    as "the daemon would refuse it"
  assert string.contains(words, "32768")
}

pub fn a_new_line_is_ctrl_j_and_the_page_keeps_its_height_test() {
  let state =
    press(holding(page(1, 20, None)), [
      keys.Char("a"),
      keys.Ctrl("j"),
      keys.Char("b"),
    ])
  assert textarea.value(state.draft) == "a\nb"
  assert list.length(talk.rows(state, "", 0)) == 12
}

pub fn an_edited_message_is_not_called_a_retry_test() {
  let state = press(holding(page(1, 2, None)), [keys.Char("h")])
  let lost = talk.queued(state, "h", "tui-1") |> talk.started |> talk.failed
  assert string.contains(text(lost), "Enter tries again")
  assert !string.contains(
    text(press(lost, [keys.Char("i")])),
    "Enter tries again",
  )
}

pub fn older_entries_that_are_gone_are_not_waited_for_test() {
  let wanting = talk.State(..holding(page(5, 6, Some(5))), older: talk.Wanted)
  assert talk.refreshed(wanting, page(20, 21, None)).older == talk.Unasked
}
