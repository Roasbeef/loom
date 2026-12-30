//// What a project page holds of the project: each read is taken only when it
//// decodes, and a file's text is kept only for the file that is open.

import core/json
import gleam/list
import gleam/option.{None, Some}
import web_view/project_place.{Holdings}
import web_view/projects

fn file_row(name: String, pinned: String) -> json.JsonValue {
  json.Object([
    #("name", json.String(name)),
    #("size", json.Int(10)),
    #("pinned", json.Bool(pinned == "pinned")),
  ])
}

fn listing(rows: List(json.JsonValue)) -> projects.FilesRead {
  projects.FilesHeard(json.Object([#("files", json.Array(rows))]))
}

pub fn a_record_is_taken_whole_or_not_at_all_test() {
  let body =
    json.Object([
      #("revision", json.Int(4)),
      #("name", json.String("Loom")),
      #("instructions", json.String("Write tests.")),
    ])
  let held =
    project_place.record_heard(
      project_place.empty(),
      projects.RecordHeard(body),
    )

  let assert Some(record) = held.record as "a whole record is taken"
  assert record.revision == 4
  assert record.name == "Loom"

  assert project_place.record_heard(
      held,
      projects.RecordHeard(json.Object([#("name", json.String("x"))])),
    )
    == held
    as "a record with no revision changes nothing"
  assert project_place.record_heard(held, projects.RecordUnread) == held
}

pub fn a_row_that_does_not_name_a_file_is_left_out_test() {
  let held =
    project_place.files_heard(
      project_place.empty(),
      listing([
        file_row("plan.md", "no"),
        json.Object([#("size", json.Int(1))]),
        file_row("notes.md", "no"),
      ]),
    )

  let assert Some(found) = held.files as "the listing decodes"
  assert list.map(found.files, fn(each) { each.name })
    == ["plan.md", "notes.md"]
  assert found.rest == project_place.AllListed

  assert project_place.files_heard(held, projects.FilesUnread) == held
}

pub fn a_file_is_kept_only_while_it_is_the_one_open_test() {
  let open =
    Holdings(
      ..project_place.empty(),
      file: Some(project_place.Reading("plan.md")),
    )

  assert project_place.file_heard(open, "other.md", projects.FileText("x"))
    == open
    as "a late answer for another file is dropped"

  assert project_place.file_heard(open, "plan.md", projects.FileText("x")).file
    == Some(project_place.Read("plan.md", projects.FileText("x")))

  assert project_place.file_heard(
      project_place.empty(),
      "plan.md",
      projects.FileText("x"),
    ).file
    == None
}

pub fn a_conversation_that_did_not_arrive_leaves_the_one_held_test() {
  let entry =
    json.Object([
      #("seq", json.Int(1)),
      #("kind", json.String("answer")),
      #("text", json.String("done")),
    ])
  let body = json.Object([#("entries", json.Array([entry]))])
  let held =
    project_place.talk_heard(
      project_place.empty(),
      None,
      projects.ConversationHeard(body),
    )

  assert held.conversation != None
  assert project_place.talk_heard(held, None, projects.ConversationUnread)
    == held
  assert project_place.talk_heard(
      held,
      None,
      projects.ConversationHeard(json.Array([])),
    )
    == held
}
