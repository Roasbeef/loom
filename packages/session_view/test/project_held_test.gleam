//// The held replies of a project's board: what is read, what is left out, and
//// what an older daemon's board looks like.

import core/json
import gleam/string
import session_view/project_held

pub fn the_held_replies_read_in_the_daemons_order_test() {
  let row = fn(key) {
    json.Object([
      #("key", json.String(key)),
      #("to", json.String("#12")),
      #("purpose", json.String("clarify")),
      #("text", json.String("Which one?")),
      #("queued_ms", json.Int(1)),
    ])
  }
  let board = json.Object([#("held", json.Array([row("a"), row("b")]))])
  assert project_held.decode(board)
    == [
      project_held.Held("a", "#12", "clarify", "Which one?"),
      project_held.Held("b", "#12", "clarify", "Which one?"),
    ]
}

// A reply that can't be named can't be answered, and one whose words are
// missing still waits for the owner.
pub fn a_row_needs_only_its_key_test() {
  let board =
    json.Object([
      #(
        "held",
        json.Array([
          json.Object([#("text", json.String("lost"))]),
          json.Object([#("key", json.String("a"))]),
        ]),
      ),
    ])
  assert project_held.decode(board) == [project_held.Held("a", "", "", "")]
}

pub fn an_older_daemons_board_holds_none_test() {
  assert project_held.decode(json.Object([#("replies", json.Array([]))])) == []
  assert project_held.decode(json.Null) == []
}

pub fn the_summary_counts_and_says_nothing_of_none_test() {
  let one = project_held.Held("a", "#12", "clarify", "Which one?")
  assert project_held.summary([]) == Error(Nil)
  assert project_held.summary([one]) == Ok("1 reply waits for you to send it")
  assert project_held.summary([one, one])
    == Ok("2 replies wait for you to send them")
}

pub fn the_heading_says_what_the_reply_does_and_where_it_goes_test() {
  let heading = fn(purpose) {
    project_held.heading(project_held.Held("a", "#12", purpose, "text"))
  }
  assert heading("acknowledge") == "Acknowledges a message on #12"
  assert heading("clarify") == "Asks a question on #12"
  assert heading("decline") == "Declines a request on #12"
  assert heading("later") == "Replies on #12"
}

// Only a reply on a GitHub thread is posted under the owner's name.
pub fn sending_says_github_only_of_a_github_thread_test() {
  let to = fn(to) { project_held.sending(project_held.Held("k", to, "", "")) }
  assert to("#12") == "Sending it posts it on GitHub as you."
  assert !string.contains(to("room/t1"), "GitHub")
}
