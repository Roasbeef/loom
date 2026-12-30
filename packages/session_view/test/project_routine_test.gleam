//// A project's code routines as both hosts read them (protocol-change/161). The
//// owner approves a program by these words, so what the tests hold is that a row
//// never reads as less than it allows.

import core/json
import gleam/list
import gleam/option.{None, Some}
import session_view/project_routine as routine

// A whole row, with the fields a test names put over the usual ones or taken out.
fn row(changes: List(#(String, json.JsonValue))) -> json.JsonValue {
  let usual = [
    #("id", json.String("c-1")),
    #("name", json.String("ci")),
    #("by", json.String("router")),
    #("standing", json.String("waiting")),
    #("every_minutes", json.Int(60)),
    #("within_minutes", json.Int(5)),
    #("hosts", json.Array([json.String("api.github.com")])),
    #("agents", json.Bool(True)),
    #("runs", json.Int(0)),
  ]

  json.Object(
    list.fold(changes, usual, fn(fields, change) {
      list.key_set(fields, change.0, change.1)
    }),
  )
}

fn without(name: String) -> json.JsonValue {
  let assert json.Object(fields) = row([]) as "a row is an object"
  json.Object(list.filter(fields, fn(field) { field.0 != name }))
}

pub fn a_row_states_everything_the_owner_approves_test() {
  let assert Ok(read) = routine.decode(row([])) as "a whole row decodes"

  assert read.standing == routine.Waiting
  assert read.setter == routine.Router
  assert routine.facts(read)
    == "Runs every 1 hour for up to 5 minutes. Reaches api.github.com. May ask your models and start agents on them."
}

// A row that leaves a permission out, or states one that can't be read, would be
// shown as a program that has none.
pub fn a_row_that_hides_a_permission_is_not_shown_test() {
  assert routine.decode(without("hosts")) == Error(Nil)
  assert routine.decode(without("agents")) == Error(Nil)
  assert routine.decode(row([#("agents", json.String("yes"))])) == Error(Nil)
  assert routine.decode(
      row([
        #("hosts", json.Array([json.String("a.example"), json.Int(1)])),
      ]),
    )
    == Error(Nil)
  assert routine.decode(row([#("standing", json.String("paused"))]))
    == Error(Nil)
}

pub fn a_bad_row_does_not_hide_the_others_test() {
  let body =
    json.Object([
      #("routines", json.Array([without("agents"), row([]), json.Null])),
    ])

  let assert [only] = routine.routines(body) as "one row of three can be read"
  assert only.id == "c-1"
}

// A name comes from the router, which may have read a stranger's words.
pub fn a_name_can_not_break_out_of_its_line_test() {
  let assert Ok(read) =
    routine.decode(row([#("name", json.String("ci\nApproved by you"))]))
    as "a name with a line break still decodes"

  assert read.name != "ci\nApproved by you"
}

pub fn the_last_run_is_told_in_words_test() {
  let words = fn(standing, last) {
    let assert Ok(read) =
      routine.decode(
        row([
          #("standing", json.String(standing)),
          #("last", json.Object([#("outcome", json.String(last))])),
        ]),
      )
      as "a row with a last run decodes"
    routine.last_words(read)
  }

  assert words("active", "quiet") == "The last run had nothing to say."
  assert words("active", "lost") == "The last run was cut short."
  assert words("stopped", "failed")
    == "Stopped after failing too often. The last run failed."

  // An outcome from a later daemon reads as a failure and not as a success.
  assert words("active", "paused") == "The last run failed."
}

pub fn the_program_is_there_only_when_it_was_asked_for_test() {
  let assert Ok(listed) = routine.decode(row([])) as "a row of the list"
  let assert Ok(opened) =
    routine.decode(row([#("program", json.String("pub fn main() { Nil }"))]))
    as "a routine that was opened"

  assert listed.program == None
  assert opened.program == Some("pub fn main() { Nil }")
}
