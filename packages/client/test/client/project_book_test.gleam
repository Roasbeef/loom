//// Who may start or end a project's actor: the hold that `project_book` gives
//// one request at a time, over a real table. `project_daemon_test` overlaps the
//// real commands; what is here is what becomes of the hold when its holder or a
//// waiter dies, and that one project's holder is no other project's concern.

import client/daemon/project_book
import client/project_lookup.{Known}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None}

// Takes a project in a process of its own and keeps it until it is told to go.
// The answer is the process that runs the held work, and where to say go.
fn keeping(
  book: project_book.Book,
  project: String,
) -> Result(#(Pid, Subject(Nil)), Nil) {
  let entered = process.new_subject()
  process.spawn_unlinked(fn() {
    project_book.holding(book, project, fn() {
      let go = process.new_subject()
      process.send(entered, #(process.self(), go))
      process.receive_forever(go)
    })
  })
  process.receive(entered, 300)
}

pub fn a_held_project_waits_and_another_does_not_test() {
  let assert Ok(book) = project_book.start() as "the table starts"
  let assert Ok(#(_, go)) = keeping(book, "p1") as "the project is free"
  assert keeping(book, "p1") == Error(Nil)

  // Another project and the table itself answer at once.
  assert project_book.holding(book, "p2", fn() { 2 }) == Ok(2)
  assert project_book.get(book, "p1") == Error(Nil)

  // Let go, the project goes to the one that waited and then to the next.
  process.send(go, Nil)
  let ran = process.new_subject()
  process.spawn(fn() {
    project_book.holding(book, "p1", fn() { process.send(ran, Nil) })
  })
  assert process.receive(ran, 300) == Error(Nil)
    as "the waiter that asked first has it"
  project_book.stop(book)
}

pub fn a_holder_that_dies_lets_go_test() {
  let assert Ok(book) = project_book.start() as "the table starts"
  let assert Ok(#(holder, _)) = keeping(book, "p1") as "the project is free"
  process.kill(holder)
  assert project_book.holding(book, "p1", fn() { 1 }) == Ok(1)
  project_book.stop(book)
}

// The work belongs to the project and not to the request: a caller that dies
// halfway does not end it, and the project is not let go before it is over.
pub fn a_caller_that_dies_does_not_end_the_held_work_test() {
  let assert Ok(book) = project_book.start() as "the table starts"
  let entered = process.new_subject()
  let finished = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      project_book.holding(book, "p1", fn() {
        let go = process.new_subject()
        process.send(entered, go)
        let _ = process.receive(go, 10_000)
        process.send(finished, "first")
      })
    })
  let assert Ok(go) = process.receive(entered, 2000) as "the work begins"
  process.kill(caller)
  process.spawn(fn() {
    project_book.holding(book, "p1", fn() { process.send(finished, "second") })
  })
  assert process.receive(finished, 300) == Error(Nil)
  process.send(go, Nil)
  assert process.receive(finished, 2000) == Ok("first")
  assert process.receive(finished, 2000) == Ok("second")
  project_book.stop(book)
}

pub fn waiting_requests_run_one_at_a_time_and_all_run_test() {
  let assert Ok(book) = project_book.start() as "the table starts"
  let events = process.new_subject()
  let requests = list.repeat(Nil, 20)
  list.each(requests, fn(_) {
    process.spawn(fn() {
      project_book.holding(book, "p1", fn() {
        process.send(events, True)
        process.sleep(2)
        process.send(events, False)
      })
    })
  })

  // Every start is followed by its own end before the next start.
  list.each(requests, fn(_) {
    assert process.receive(events, 5000) == Ok(True)
    assert process.receive(events, 5000) == Ok(False)
  })
  project_book.stop(book)
}

// A session built before its project has said what it knows is not built on nothing.
pub fn the_forms_of_a_project_not_heard_from_are_an_error_test() {
  let assert Ok(book) = project_book.start() as "the table starts"
  let assert Error(_) = project_book.recall_lookups(book, "p-1")
  assert project_book.remember_lookups(book, "p-1", []) == Ok(Nil)
  assert project_book.recall_lookups(book, "p-1") == Ok([])
  let known = [Known("tracker_find_item", "sha256-1", "Find an item.", None)]
  assert project_book.remember_lookups(book, "p-1", known) == Ok(Nil)
  assert project_book.recall_lookups(book, "p-1") == Ok(known)
  let assert Error(_) = project_book.recall_lookups(book, "p-2")
  project_book.stop(book)
}
