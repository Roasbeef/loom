//// Exercise cleanup independently of the cost of compiling a program.
//// A delayed janitor must never reclaim a subsequent use of the same name.

import client/internal/build_cleanup
import gleam/list
import gleam/option.{Some}
import simplifile
import weft/poll

fn fixture(tag: String) -> String {
  let parent = "build/retire-" <> tag <> "/.codemode"
  let _previous = simplifile.delete(parent)
  assert simplifile.create_directory_all(parent <> "/run/token") == Ok(Nil)
  assert simplifile.create_directory(parent <> "/socket") == Ok(Nil)
  assert simplifile.write(parent <> "/run/module", "old") == Ok(Nil)
  parent
}

pub fn cleanup_cannot_reach_a_retry_test() {
  let parent = fixture("retry")
  let root = parent <> "/run"
  build_cleanup.retire(Some(parent), root, parent <> "/socket")
  assert simplifile.is_directory(parent <> "/socket") != Ok(True)
  assert simplifile.create_directory(root) == Ok(Nil)
  assert simplifile.write(root <> "/module", "new") == Ok(Nil)

  // The old tree must drain without touching the new invocation.
  let assert poll.Answered(Nil) =
    poll.until(within: 5000, every: 5, attempt: fn() {
      case simplifile.read_directory(parent) {
        Ok(["run"]) -> poll.Done(Nil)
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(error)
      }
    })
    as "the isolated tree must drain"
  assert simplifile.read(root <> "/module") == Ok("new")
  assert simplifile.delete(parent) == Ok(Nil)
}

pub fn occupied_slots_force_inline_cleanup_test() {
  let parent = fixture("busy")
  let slots = list.map(["0", "1", "2"], fn(n) { parent <> "/.retiring-" <> n })
  list.each(slots, fn(slot) {
    assert simplifile.create_directory(slot) == Ok(Nil)
    assert simplifile.write(slot <> "/marker", "occupied") == Ok(Nil)
  })

  // The caller pays the deletion cost once all three workers are busy.
  build_cleanup.retire(Some(parent), parent <> "/run", parent <> "/socket")
  let assert Ok(entries) = simplifile.read_directory(parent)
    as "the parent stays"
  assert list.length(entries) == 3
  list.each(slots, fn(slot) {
    assert simplifile.read(slot <> "/marker") == Ok("occupied")
  })
  assert simplifile.delete(parent) == Ok(Nil)
}
