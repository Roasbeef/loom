//// The rules of a comment on a document: the blocks a person can pick, what is
//// quoted, who it goes to and how it reads there.

import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/project_board as board
import web_view/project_remarks.{Remark, Subject, ToProject, ToThread}

pub fn a_fence_of_code_is_one_passage_test() {
  assert project_remarks.passages("# T\n\n```\na\n\nb\n```\n\nlast")
    == ["# T", "```\na\n\nb\n```", "last"]
}

pub fn a_long_passage_is_known_by_its_start_test() {
  let long = string.repeat("a", project_remarks.quote_limit + 1)
  let assert Ok(quoted) = project_remarks.quote(long)

  assert string.length(quoted) == project_remarks.quote_limit + 1
  assert string.ends_with(quoted, "…")
  assert project_remarks.quote(" \n\t") == Error(Nil)
}

pub fn the_router_is_told_which_thread_wrote_it_and_the_thread_is_not_test() {
  let subject = Subject("plan.md", 3, Some("t-1"))

  assert project_remarks.message("Why?", subject, "a\nb", ToProject("x"))
    == "My comment on `plan.md` (version 3 of the project's shared file), "
    <> "which the thread on ticket t-1 wrote, on this passage:\n\n"
    <> "> a\n> b\n\nWhy?"

  assert project_remarks.message(
      "Why?",
      subject,
      "a",
      ToThread("t-1", "s", "Plan"),
    )
    == "My comment on `plan.md` (version 3 of the project's shared file), "
    <> "on this passage:\n\n> a\n\nWhy?"
}

pub fn a_comment_with_no_board_or_no_writer_goes_to_the_project_test() {
  let residency = fn(_) { project_remarks.Running }

  assert project_remarks.recipient(
      Subject("a", 1, Some("t-1")),
      "Loom",
      None,
      residency,
    )
    == ToProject("Loom")
  assert project_remarks.recipient(
      Subject("a", 1, None),
      "Loom",
      None,
      residency,
    )
    == ToProject("Loom")
}

pub fn a_comment_that_did_not_arrive_is_never_dropped_test() {
  let subject = Subject("a", 1, None)
  let remark = fn(id, state) {
    Remark(id, subject, "t", "m", ToProject("x"), state)
  }
  let held =
    list.repeat(Nil, project_remarks.kept + 5)
    |> list.index_fold(
      project_remarks.sent(
        project_remarks.none(),
        remark("lost", project_remarks.Unsent("no")),
      ),
      fn(held, _, _) {
        project_remarks.sent(held, remark("ok", project_remarks.Sent))
      },
    )

  assert list.length(held.remarks) == project_remarks.kept
  assert project_remarks.unsent(held, "lost") != Error(Nil)
}

fn board_with(stage: String) -> board.Board {
  let ticket =
    json.Object([
      #("id", json.String("t-1")),
      #("title", json.String("Plan")),
      #("stage", json.String(stage)),
      #("session", json.String("s-1")),
    ])
  let assert Ok(decoded) =
    board.decode_board(
      json.Object([
        #("project", json.String("p")),
        #("revision", json.Int(1)),
        #("total", json.Int(1)),
        #("tickets", json.Array([ticket])),
      ]),
    )
    as "the board decodes"
  decoded
}

pub fn a_comment_reaches_the_thread_only_while_it_takes_messages_test() {
  let subject = Subject("a", 1, Some("t-1"))
  let to = fn(stage, residency) {
    project_remarks.recipient(subject, "Loom", Some(board_with(stage)), fn(_) {
      residency
    })
  }

  assert to("working", project_remarks.Running)
    == ToThread("t-1", "s-1", "Plan")
  assert to("working", project_remarks.Away) == ToProject("Loom")
  assert to("ended/done", project_remarks.Running) == ToProject("Loom")
}
