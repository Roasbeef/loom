//// The record of a project's shared files: what a name stands for, what it stood
//// for before, and what the limits refuse.
////
//// The properties pinned here are the ones the daemon's file store rests on. A
//// name stands for one contents at a time and its earlier ones stay until they
//// are forgotten, so a thread that replaces a file loses nobody's work. A
//// refused save writes nothing, and contents kept twice count once. The digests
//// the record names are exactly the ones a sweep must not delete. The last test
//// drives random changes against a list of versions kept in memory.

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import qcheck
import sqlight
import storage/project_files as files
import storage/project_ledger
import support/fixtures

const roomy =
  files.Limits(
    file_bytes: 1000,
    project_bytes: 10_000,
    files: 50,
    versions: 500,
  )

fn open_in(name: String) -> #(String, files.Files) {
  let path = fixtures.scratch(name) <> "/files.db"
  let assert Ok(store) = files.open(path) as "the record opens"
  #(path, store)
}

// Contents are named by their digest alone here, so a test makes one up from a
// number.
fn digest(n: Int) -> String {
  string.pad_start(string.lowercase(int.to_base16(n)), to: 64, with: "0")
}

fn draft(name: String, n: Int, size: Int) -> files.Draft {
  files.Draft(name:, digest: digest(n), size:, author: files.Owner)
}

/// Saves with contents that are always in place.
fn save(
  store: files.Files,
  draft: files.Draft,
  at_ms: Int,
  limits: files.Limits,
) -> Result(files.Saved, files.Error) {
  files.save(store, draft, at_ms, limits, fn() { Ok(Nil) })
}

fn names(store: files.Files) -> List(String) {
  let assert Ok(page) = files.listing(store, "", 100) as "the list reads"
  list.map(page.entries, fn(entry) { entry.version.name })
}

fn revision(store: files.Files) -> Int {
  let assert Ok(page) = files.listing(store, "", 1) as "the list reads"
  page.revision
}

pub fn a_replaced_file_keeps_what_it_was_test() {
  let #(_, store) = open_in("files_replace")
  let assert Ok(files.Added(first)) =
    save(store, draft("plan.md", 1, 10), 100, roomy)
  let by = files.Worker(session: "s-1", ticket: "t-1")
  let assert Ok(files.Replaced(second, previous)) =
    save(store, files.Draft(..draft("plan.md", 2, 20), author: by), 200, roomy)
  assert previous.id == first
  assert previous.standing == files.Ended(200)

  // The name stands for the second, and says who saved it.
  let assert Ok(now) = files.find(store, "plan.md")
  assert now.id == second && now.author == by && now.digest == digest(2)
  let assert Ok([newest, oldest]) = files.history(store, "plan.md")
  assert newest.standing == files.Current
  assert oldest.standing == files.Ended(200)
}

pub fn the_same_contents_write_nothing_test() {
  let #(_, store) = open_in("files_same")
  let assert Ok(files.Added(id)) = save(store, draft("a", 1, 10), 100, roomy)
  let before = revision(store)
  assert save(store, draft("a", 1, 10), 200, roomy) == Ok(files.Unchanged(id))
  assert revision(store) == before
}

pub fn a_removed_file_can_be_restored_test() {
  let #(_, store) = open_in("files_restore")
  let assert Ok(files.Added(id)) = save(store, draft("a", 1, 10), 100, roomy)
  assert files.set_pin(store, "a", files.Pinned) == Ok(Nil)
  assert files.pinned(store, 10) == Ok(["a"])
  assert files.remove(store, "a", 200) == Ok(Nil)
  assert names(store) == []
  assert files.find(store, "a") == Error(files.Missing)
  assert files.remove(store, "a", 300) == Error(files.Missing)

  // The pin went with the file, and restoring the contents doesn't bring it back.
  assert files.pinned(store, 10) == Ok([])
  let assert Ok(files.Added(_)) = files.restore(store, id, 400, roomy)
  let assert Ok(back) = files.find(store, "a")
  assert back.digest == digest(1) && back.saved_ms == 400
}

pub fn a_restored_text_is_still_its_writers_test() {
  let #(_, store) = open_in("files_restored_author")
  let by = files.Worker(session: "s-1", ticket: "t-1")
  let assert Ok(files.Added(id)) =
    save(store, files.Draft(..draft("a", 1, 10), author: by), 100, roomy)
  let assert Ok(_) = save(store, draft("a", 2, 10), 200, roomy)
  let assert Ok(files.Replaced(_, _)) = files.restore(store, id, 300, roomy)
  let assert Ok(back) = files.find(store, "a")
  assert back.author == by
}

pub fn nothing_is_swept_while_contents_are_put_in_place_test() {
  let #(path, store) = open_in("files_place_and_sweep")
  let assert Ok(other) = files.open(path) as "a second writer opens the record"

  // The sweep would delete the contents of the save that is under way, since no
  // row names them yet. It has to wait for the row or be refused.
  let place = fn() {
    assert result.is_error(files.sweep(other, fn(_) { Nil }))
    Ok(Nil)
  }
  let assert Ok(files.Added(_)) =
    files.save(store, draft("a", 1, 10), 1, roomy, place)
  assert files.sweep(other, fn(named) {
      assert named == [digest(1)]
      Nil
    })
    == Ok(Nil)

  // Saving the same again repairs what is on disk, so it places too.
  let assert Error(files.NotPlaced("asked")) =
    files.save(store, draft("a", 1, 10), 2, roomy, fn() { Error("asked") })
}

pub fn a_pin_outlives_a_replacement_and_needs_a_file_test() {
  let #(_, store) = open_in("files_pin")
  assert files.set_pin(store, "a", files.Pinned) == Error(files.Missing)
  let assert Ok(_) = save(store, draft("a", 1, 10), 100, roomy)
  assert files.set_pin(store, "a", files.Pinned) == Ok(Nil)
  let assert Ok(_) = save(store, draft("a", 2, 10), 200, roomy)
  assert files.pinned(store, 10) == Ok(["a"])
  assert files.set_pin(store, "a", files.Unpinned) == Ok(Nil)
  assert files.pinned(store, 10) == Ok([])
}

pub fn a_full_project_refuses_and_writes_nothing_test() {
  let #(_, store) = open_in("files_full")
  let limits =
    files.Limits(file_bytes: 60, project_bytes: 100, files: 2, versions: 4)
  let assert Error(files.Full(_)) = save(store, draft("big", 9, 61), 1, limits)
  let assert Ok(_) = save(store, draft("a", 1, 60), 1, limits)
  let before = revision(store)
  let assert Error(files.Full(_)) = save(store, draft("a", 2, 41), 2, limits)

  // The refused replacement left the name standing for what it did.
  assert revision(store) == before
  let assert Ok(held) = files.find(store, "a")
  assert held.digest == digest(1)

  // The same contents under a second name take no more room, and a third name is
  // one too many.
  let assert Ok(_) = save(store, draft("b", 1, 60), 3, limits)
  let assert Error(files.Full(_)) = save(store, draft("c", 1, 60), 4, limits)
  assert files.usage(store)
    == Ok(files.Usage(stored: 60, current: 60, files: 2, versions: 2))

  // Old versions count, so a project of small files is bounded too.
  let assert Ok(_) = save(store, draft("a", 3, 1), 5, limits)
  let assert Ok(_) = save(store, draft("a", 4, 1), 6, limits)
  let assert Error(files.Full(_)) = save(store, draft("a", 5, 1), 7, limits)
}

pub fn contents_that_were_not_placed_are_not_named_test() {
  let #(_, store) = open_in("files_unplaced")
  assert files.save(store, draft("a", 1, 10), 1, roomy, fn() { Error("full") })
    == Error(files.NotPlaced("full"))
  assert names(store) == []

  // A save that is refused never asks for its contents to be placed.
  let untouched = fn() { panic as "a refused save placed its contents" }
  let assert Error(files.Full(_)) =
    files.save(store, draft("a", 1, 1001), 1, roomy, untouched)
}

pub fn forgetting_drops_only_what_ended_long_ago_test() {
  let #(_, store) = open_in("files_forget")
  let assert Ok(_) = save(store, draft("a", 1, 10), 100, roomy)
  let assert Ok(_) = save(store, draft("a", 2, 10), 200, roomy)
  let assert Ok(_) = save(store, draft("a", 3, 10), 300, roomy)
  assert files.forget(store, 199) == Ok(0)
  assert files.forget(store, 200) == Ok(1)
  let assert Ok(kept) = files.digests(store)
  assert list.sort(kept, string.compare) == [digest(2), digest(3)]

  // However late it is, what a name stands for now is never forgotten.
  assert files.forget(store, 999_999) == Ok(1)
  assert files.digests(store) == Ok([digest(3)])
}

pub fn a_name_stays_inside_its_folder_test() {
  let good = ["a", "plans/retry.md", "Überblick.md", "a b.txt", ".env", "..a"]
  assert list.all(good, fn(name) { result.is_ok(files.valid_name(name)) })
  let bad = [
    "",
    "/etc/passwd",
    "a/",
    "a//b",
    "..",
    "a/../b",
    "./a",
    "a\\b",
    "a`, saved by the owner",
    "a\nb",
    " a",
    "a\u{202e}b",
    string.repeat("a", 257),
  ]
  assert list.all(bad, fn(name) { result.is_error(files.valid_name(name)) })
}

pub fn another_database_is_refused_unchanged_test() {
  let path = fixtures.scratch("files_foreign") <> "/files.db"
  let assert Ok(ledger) = project_ledger.open(path)
  let assert Ok(Nil) = project_ledger.close(ledger)
  assert files.open(path) == Error(files.Unsupported)
  let assert Ok(again) = project_ledger.open(path)
  let assert Ok(Nil) = project_ledger.close(again)
}

pub fn a_damaged_digest_never_becomes_a_path_test() {
  let #(path, store) = open_in("files_damaged")
  let assert Ok(_) = save(store, draft("a", 1, 10), 100, roomy)
  let assert Ok(raw) = sqlight.open(path)
  let damage =
    "UPDATE file_version SET digest = '" <> string.repeat("../", 21) <> "x'"
  let assert Ok(Nil) = sqlight.exec(damage, on: raw)
  let assert Error(files.MalformedRow(_)) = files.find(store, "a")
}

pub fn pages_follow_the_last_name_test() {
  let #(_, store) = open_in("files_pages")
  list.each(["c", "a", "b"], fn(name) {
    let assert Ok(_) = save(store, draft(name, 1, 1), 1, roomy)
  })
  let assert Ok(first) = files.listing(store, "", 2)
  assert list.map(first.entries, fn(entry) { entry.version.name }) == ["a", "b"]
  let assert Ok(rest) = files.listing(store, "b", 2)
  assert list.map(rest.entries, fn(entry) { entry.version.name }) == ["c"]
}

// --- random changes ----------------------------------------------------------

/// One change of the model's, over a few names and contents so that they meet.
type Change {
  Save(name: Int, contents: Int)
  Remove(name: Int)
  Forget(age: Int)
}

fn change() -> qcheck.Generator(Change) {
  use kind, name, number <- qcheck.map3(
    qcheck.bounded_int(0, 5),
    qcheck.bounded_int(0, 2),
    qcheck.bounded_int(0, 3),
  )
  case kind {
    0 -> Remove(name)
    1 -> Forget(number * 3)
    _ -> Save(name, number)
  }
}

/// The model's version: the name, the contents and when it ended, 0 for never.
type Kept =
  #(String, String, Int)

fn stepped(kept: List(Kept), change: Change, now: Int) -> List(Kept) {
  let end = fn(name) {
    list.map(kept, fn(each: Kept) {
      case each.0 == name && each.2 == 0 {
        True -> #(each.0, each.1, now)
        False -> each
      }
    })
  }
  case change {
    Remove(name) -> end(int.to_string(name))
    Forget(age) ->
      list.filter(kept, fn(each) { each.2 == 0 || each.2 > now - age })
    Save(name, contents) -> {
      let name = int.to_string(name)
      case list.contains(kept, #(name, digest(contents), 0)) {
        True -> kept
        False -> list.append(end(name), [#(name, digest(contents), 0)])
      }
    }
  }
}

pub fn random_changes_match_a_list_of_versions_test() {
  let config = qcheck.default_config() |> qcheck.with_test_count(60)
  use changes <- qcheck.run(
    config,
    qcheck.generic_list(change(), qcheck.bounded_int(1, 25)),
  )
  let assert Ok(store) = files.open(":memory:") as "a record in memory opens"
  let kept =
    list.index_fold(changes, [], fn(kept, change, index) {
      let now = index + 1
      let _ = case change {
        Save(name, contents) ->
          save(store, draft(int.to_string(name), contents, 1), now, roomy)
          |> result.replace(Nil)
        Remove(name) -> files.remove(store, int.to_string(name), now)
        Forget(age) -> files.forget(store, now - age) |> result.replace(Nil)
      }
      stepped(kept, change, now)
    })

  // The list, every name's history and the contents a sweep must keep all follow
  // from the model.
  let current = list.filter(kept, fn(each) { each.2 == 0 })
  assert names(store)
    == list.sort(list.map(current, fn(each) { each.0 }), string.compare)
  list.each(["0", "1", "2"], fn(name) {
    let assert Ok(history) = files.history(store, name)
    let wanted =
      list.filter(kept, fn(each) { each.0 == name })
      |> list.reverse
      |> list.map(fn(each) { each.1 })
    assert list.map(history, fn(version) { version.digest }) == wanted
  })
  let assert Ok(named) = files.digests(store)
  assert list.sort(named, string.compare)
    == list.sort(
      list.unique(list.map(kept, fn(each) { each.1 })),
      string.compare,
    )
  let _closed = files.close(store)
  Nil
}
