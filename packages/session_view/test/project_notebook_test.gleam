//// Reading the router's notes and proposed settings from a board
//// (protocol-change/147).

import core/json
import gleam/string
import session_view/project_notebook

fn row(fields: List(#(String, String))) -> json.JsonValue {
  json.Object(do_row(fields))
}

fn do_row(fields: List(#(String, String))) -> List(#(String, json.JsonValue)) {
  case fields {
    [] -> []
    [#(name, value), ..rest] -> [#(name, json.String(value)), ..do_row(rest)]
  }
}

// A value the owner can't see is one they can't approve, so it is left out. What
// is shown is whole and can't move a cursor.
pub fn a_proposal_needs_a_value_test() {
  let board =
    json.Object([
      #(
        "proposals",
        json.Array([
          row([#("id", "s-1"), #("setting", "check")]),
          row([
            #("id", "s-2"),
            #("setting", "check"),
            #("value", "make\ntest\u{1b}[2K"),
            #("now", "make lint"),
            #("reason", "CI runs it."),
          ]),
          json.Int(4),
        ]),
      ),
    ])
  let assert [found] = project_notebook.proposals(board)
    as "only the whole one is read"
  assert found.id == "s-2"
  assert string.starts_with(found.value, "make\ntest")
  assert !string.contains(found.value, "\u{1b}")
  assert project_notebook.change_words(found) == "Change check"
  assert project_notebook.summary([found])
    == Ok("1 proposed setting waits for you")
  assert project_notebook.summary([found, found])
    == Ok("2 proposed settings wait for you")
}

pub fn a_note_is_read_with_what_the_owner_said_test() {
  let board =
    json.Object([
      #(
        "notes",
        json.Array([
          row([
            #("id", "m-1"),
            #("text", "Releases go out on Fridays."),
            #("owner_said", "we ship fridays"),
          ]),
          row([#("id", "m-2")]),
        ]),
      ),
    ])
  assert project_notebook.notes(board)
    == [
      project_notebook.Note(
        "m-1",
        "Releases go out on Fridays.",
        "we ship fridays",
      ),
    ]
  assert project_notebook.notes(json.Null) == []
}
