//// The router's notes and proposed settings as a value (protocol-change/147).

import client/project_notebook.{type Notebook, empty}
import client/project_overrides
import client/project_records
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

fn note(number: Int) -> project_records.Record {
  let id = "m-" <> int.to_string(number)
  project_records.NoteKept(id, "Text " <> id, "p-1", "what they said", number)
}

fn proposal(number: Int, key: String, value: String) -> project_records.Record {
  let id = "s-" <> int.to_string(number)
  project_records.SettingProposed(id, key, [value], "why", number)
}

fn declined(number: Int) -> project_records.Record {
  let id = "s-" <> int.to_string(number)
  project_records.ProposalSettled(id, project_records.Decline, "owner", number)
}

fn folded(book: Notebook, records: List(project_records.Record)) -> Notebook {
  list.fold(records, book, project_notebook.with)
}

fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}

fn propose(book: Notebook, key: String, value: String) {
  project_notebook.proposable(book, key, value, fn(_) { False })
}

// What decides who is listened to, what leaves the machine and what a worker may
// not touch is never proposed.
pub fn only_settings_about_the_work_are_proposed_test() {
  assert propose(empty, "max_workers", "6")
    == Ok(#(project_notebook.Setting(project_overrides.MaxWorkersKey), ["6"]))
  assert result.is_ok(propose(empty, "check", "make test"))
  assert result.is_error(propose(empty, "max_workers", "0"))
  assert list.all(
    [
      "publish", "protected_paths", "github", "github_allow", "presets",
      "github_replies", "workers_on", "other",
    ],
    fn(key) { result.is_error(propose(empty, key, "on")) },
  )
  assert project_notebook.proposable(empty, "check", "make test", fn(_) { True })
    == Error("the project already has that value")
}

pub fn a_new_value_takes_the_place_of_the_one_that_waits_test() {
  let book =
    folded(empty, [proposal(1, "check", "a"), proposal(2, "setup", "b")])
  assert propose(book, "check", "a")
    == Error("that is already waiting for the owner")
  let again = folded(book, [proposal(3, "check", "c")])
  assert list.map(again.open, fn(each) { each.id }) == ["s-2", "s-3"]
}

// A declined value is not proposed again, and an approved one may be.
pub fn a_declined_value_is_remembered_test() {
  let made = folded(empty, [proposal(1, "check", "a")])
  let refused = folded(made, [declined(1)])
  assert refused.open == []
  let assert Error(words) = propose(refused, "check", "a")
    as "the owner said no"
  assert string.contains(words, "declined")
  assert result.is_ok(propose(refused, "check", "b"))

  let approved =
    folded(made, [
      project_records.ProposalSettled(
        "s-1",
        project_records.Approve,
        "owner",
        2,
      ),
    ])
  assert approved == empty

  let many =
    list.flat_map(numbers(1, 25), fn(each) {
      [proposal(each, "check", int.to_string(each)), declined(each)]
    })
  let assert [oldest, ..] as kept = folded(empty, many).declined
    as "the newest are remembered"
  assert list.length(kept) == project_notebook.max_declined
  assert oldest.id == "s-6"
}

pub fn notes_have_a_limit_and_a_dropped_one_makes_room_test() {
  let full =
    folded(empty, list.map(numbers(1, project_notebook.max_notes), note))
  assert result.is_error(project_notebook.keepable(full))
  let dropped = folded(full, [project_records.NoteDropped("m-2", "router")])
  assert project_notebook.keepable(dropped) == Ok(Nil)
  assert !list.any(dropped.notes, fn(each) { each.id == "m-2" })
}

// The records a compaction keeps, written and read as ledger lines, give the same
// notebook, and a record of another kind gives nothing.
pub fn the_kept_records_fold_to_the_same_notebook_test() {
  let book =
    folded(empty, [
      note(1),
      note(2),
      proposal(3, "check", "a"),
      declined(3),
      proposal(4, "check", "b"),
      proposal(5, "max_workers", "6"),
      project_records.NoteDropped("m-1", "owner"),
    ])
  let read =
    list.filter_map(project_notebook.records(book), fn(each) {
      case project_records.decode_line(project_records.encode_record(each)) {
        Ok(project_records.Host(record)) -> Ok(record)
        Ok(project_records.Engine(_)) | Error(_) -> Error(Nil)
      }
    })
  assert folded(empty, read) == book
  assert folded(empty, [project_records.HandedBack("t", "c", "r")]) == empty

  // A setting a later build knows is history to this one.
  assert folded(empty, [proposal(1, "colour", "red")]) == empty
}

pub fn instructions_are_proposed_against_the_text_they_were_written_over_test() {
  let book = project_notebook.empty

  assert project_notebook.proposable_instructions(book, " Run make check. ", "")
    == Ok(#(project_notebook.Instructions, ["Run make check.", ""]))
  assert project_notebook.proposable_instructions(book, "Same.", "Same.\n")
    == Error("the project already has that value")
  let assert Error(_) =
    project_notebook.proposable_instructions(
      book,
      string.repeat("x", project_notebook.max_instructions_chars + 1),
      "",
    )
    as "a text no card can show is refused"
}

// A reminder is bounded in how soon and how often it can come, it is due from its
// hour on, and a repeating one moves on from the firing until its thirty days are
// over.
pub fn a_reminder_is_bounded_and_moves_on_when_it_fires_test() {
  let minute = 60_000
  let hour = 60 * minute
  let set = fn(book, delay, every) {
    project_notebook.remindable(
      book,
      50,
      "owner",
      "r-1",
      " Look again. ",
      delay,
      every,
      0,
    )
  }

  let assert Error(_) = set(empty, 4 * minute, None) as "too soon"
  let assert Error(_) = set(empty, 31 * 24 * hour, None) as "too far"
  let assert Error(_) = set(empty, hour, Some(hour)) as "too often"

  let assert Ok(written) = set(empty, hour, Some(4 * hour))
    as "a reminder inside the bounds"
  let book = folded(empty, [written])
  assert project_notebook.due(book, hour - 1) == Error(Nil)
  let assert Ok(due) = project_notebook.due(book, hour) as "due on the hour"
  assert due.text == "Look again."

  // The next one is counted from the firing, so a host that was away does not
  // send every one it missed.
  let later = folded(book, [project_records.ReminderFired("r-1", 10 * hour)])
  assert project_notebook.due(later, 14 * hour - 1) == Error(Nil)
  assert result.is_ok(project_notebook.due(later, 14 * hour))

  let over =
    folded(book, [project_records.ReminderFired("r-1", 30 * 24 * hour)])
  assert over.reminders == []

  // A reminder that does not repeat is gone once it has fired.
  let assert Ok(once) = set(empty, hour, None) as "a single reminder"
  assert folded(empty, [once, project_records.ReminderFired("r-1", hour)])
    == empty

  // A compaction keeps the hour it had moved to.
  assert folded(empty, project_notebook.records(later)) == later
}

pub fn reminders_have_a_limit_test() {
  let full =
    folded(
      empty,
      list.map(numbers(1, 3), fn(number) {
        let id = "r-" <> int.to_string(number)
        project_records.ReminderSet(id, "Text", number, None, 1000, "router")
      }),
    )
  let add = fn(limit) {
    project_notebook.remindable(
      full,
      limit,
      "router",
      "r-9",
      "One more",
      3_600_000,
      None,
      0,
    )
  }
  assert add(3)
    == Error("the project holds at most 3 reminders; drop one first")
  assert result.is_ok(add(4))
}

// What others said has a bound of its own. A new one takes the oldest one's
// place, never an owner's, and a compaction writes both back as they were.
pub fn what_others_said_never_pushes_out_the_owners_notes_test() {
  let heard = fn(number) {
    let id = "h-" <> int.to_string(number)
    project_records.NoteHeard(id, "t", "r-1", "ada", "what they said", number)
  }
  let records = [
    note(1),
    ..list.map(
      list.repeat(Nil, project_notebook.max_heard + 2)
        |> list.index_map(fn(_, index) { index + 1 }),
      heard,
    )
  ]
  let book = list.fold(records, project_notebook.empty, project_notebook.with)
  let ids = list.map(book.notes, fn(note) { note.id })

  assert list.length(ids) == project_notebook.max_heard + 1
  assert list.contains(ids, "m-1")
  assert !list.contains(ids, "h-1")
  assert !list.contains(ids, "h-2")
  assert list.contains(ids, "h-3")
  assert list.fold(
      project_notebook.records(book),
      project_notebook.empty,
      project_notebook.with,
    )
    == book
}
