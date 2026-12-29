//// A project's shared files on disk: that a name never stands for contents that
//// are not there whole, that contents nobody names are deleted and no others, and
//// that an upload which is refused, cut short or left behind leaves nothing.

import client/project_store.{type Store}
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string
import simplifile
import storage/project_files
import support/feed_rig

const day_ms = 86_400_000

fn store_at(label: String, now_ms: Int, bytes: Int) -> Store {
  project_store.Store(
    state_root: feed_rig.scratch("files-" <> label),
    limits: project_files.Limits(
      file_bytes: bytes,
      project_bytes: bytes * 2,
      files: 10,
      versions: 100,
    ),
    now_ms: fn() { now_ms },
  )
}

fn at(store: Store, now_ms: Int) -> Store {
  project_store.Store(..store, now_ms: fn() { now_ms })
}

fn put(store: Store, name: String, text: String) -> Int {
  let assert Ok(saved) =
    project_store.put(store, "p-1", name, project_files.Owner, <<text:utf8>>)
    as "the file is saved"
  case saved {
    project_files.Added(id:)
    | project_files.Replaced(id:, ..)
    | project_files.Unchanged(id:) -> id
  }
}

fn text_of(store: Store, name: String) -> String {
  let assert Ok(version) = project_store.find(store, "p-1", name)
  let assert Ok(bytes) = project_store.read(store, "p-1", version, 1000)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

fn on_disk(store: Store, folder: String) -> List(String) {
  let shared = project_store.directory(store.state_root, "p-1")
  let assert Ok(entries) = simplifile.read_directory(shared <> "/" <> folder)
  list.sort(entries, string.compare)
}

pub fn a_saved_file_reads_back_and_leaves_no_staging_test() {
  let store = store_at("round", 1000, 100)
  let _ = put(store, "plans/a.md", "first")
  let _ = put(store, "plans/a.md", "second")
  assert text_of(store, "plans/a.md") == "second"
  assert list.length(on_disk(store, "blobs")) == 2
  assert on_disk(store, "staging") == []

  // Another project has none of it.
  let assert Ok(page) = project_store.listing(store, "p-2", "", 10)
  assert page.listing.entries == []
}

pub fn an_old_version_goes_after_thirty_days_and_its_contents_with_it_test() {
  let store = store_at("retain", day_ms, 100)
  let first = put(store, "a", "first")
  let second = put(at(store, 2 * day_ms), "a", "second")

  // A file under another name that has the first contents keeps them on disk.
  let _ = put(at(store, 2 * day_ms), "b", "first")
  let before = at(store, 31 * day_ms)
  let assert Ok(_) = project_store.listing(before, "p-1", "", 10)
  assert result.is_ok(project_store.path(before, "p-1", first))

  let after = at(store, 33 * day_ms)
  let assert Ok(_) = project_store.listing(after, "p-1", "", 10)
  assert project_store.path(after, "p-1", first)
    == Error(project_store.NotFound)
  assert result.is_ok(project_store.path(after, "p-1", second))
  assert list.length(on_disk(store, "blobs")) == 2

  // Once nothing names them they go too, however recent what replaced them is.
  let assert Ok(Nil) = project_store.remove(after, "p-1", "b")
  let assert Ok(usage) = project_store.clear_history(after, "p-1")
  assert usage.versions == 1 && usage.stored == 6
  assert list.length(on_disk(store, "blobs")) == 1
  assert text_of(after, "a") == "second"
}

pub fn a_refused_save_leaves_nothing_behind_test() {
  let store = store_at("refused", 1000, 10)
  let _ = put(store, "a", "0123456789")
  let assert Error(project_store.Refused(_)) =
    project_store.put(store, "p-1", "big", project_files.Owner, <<
      "01234567890":utf8,
    >>)

  // The declared length is a claim, so the bytes are counted as they arrive.
  let assert Ok(upload) = project_store.begin(store, "p-1", 1)
  let assert Error(project_store.Refused(_)) =
    project_store.add(upload, <<"01234567890":utf8>>)

  // The project is over its total with these, and the name is never taken.
  let _ = put(store, "b", "9876543210")
  let assert Error(project_store.Refused(words)) =
    project_store.put(store, "p-1", "c", project_files.Owner, <<"x":utf8>>)
  assert string.contains(words, "full")
  assert project_store.find(store, "p-1", "c") == Error(project_store.NotFound)
  let assert Error(project_store.Refused(_)) =
    project_store.put(store, "p-1", "../c", project_files.Owner, <<"x":utf8>>)
  assert list.length(on_disk(store, "blobs")) == 2
  assert on_disk(store, "staging") == []
}

pub fn damaged_contents_are_never_read_as_the_file_test() {
  let store = store_at("damaged", 1000, 100)
  let _ = put(store, "a", "whole")
  let assert Ok(version) = project_store.find(store, "p-1", "a")
  let assert [digest] = on_disk(store, "blobs")
  let path =
    project_store.directory(store.state_root, "p-1") <> "/blobs/" <> digest

  // The same length and other bytes, which only the digest can tell.
  let assert Ok(Nil) = simplifile.write(path, "WHOLE")
  let assert Error(project_store.Failed(_)) =
    project_store.read(store, "p-1", version, 100)

  // Cut short, which the size tells before anything is sent.
  let assert Ok(Nil) = simplifile.write(path, "wh")
  let assert Error(project_store.Failed(_)) =
    project_store.path(store, "p-1", version.id)

  // Saving the same contents again under another name repairs them.
  let _ = put(store, "b", "whole")
  assert text_of(store, "a") == "whole"
}

pub fn an_upload_left_behind_is_cleared_by_a_later_one_test() {
  let store = store_at("left", 1000, 100)
  let assert Ok(_left) = project_store.begin(store, "p-1", 5)
  assert list.length(on_disk(store, "staging")) == 1

  // The staged file carries the machine's own time, so the store's clock is put
  // past the hour that an upload may stand still.
  let later = at(store, 99_999_999_999_000)
  let assert Ok(kept) = project_store.begin(later, "p-1", 5)
  assert list.length(on_disk(store, "staging")) == 1
  project_store.abandon(kept)
  assert on_disk(store, "staging") == []
}

pub fn an_upload_whose_start_was_swept_is_not_saved_test() {
  let store = store_at("lost-start", 1000, 100)
  let assert Ok(upload) = project_store.begin(store, "p-1", 10)
  let assert Ok(upload) = project_store.add(upload, <<"first":utf8>>)

  // An upload this slow is taken for one that was left behind, and its next
  // bytes begin a new file.
  let assert [staged] = on_disk(store, "staging")
  let shared = project_store.directory(store.state_root, "p-1")
  let assert Ok(Nil) = simplifile.delete(shared <> "/staging/" <> staged)
  let assert Ok(upload) = project_store.add(upload, <<"after":utf8>>)
  let assert Error(_) =
    project_store.finish(store, "p-1", upload, "a", project_files.Owner)
  assert on_disk(store, "blobs") == []
  assert on_disk(store, "staging") == []
}

pub fn saving_again_repairs_damaged_contents_test() {
  let store = store_at("repair", 1000, 100)
  let _ = put(store, "a", "whole")
  let assert [digest] = on_disk(store, "blobs")
  let blob =
    project_store.directory(store.state_root, "p-1") <> "/blobs/" <> digest
  let assert Ok(Nil) = simplifile.write(to: blob, contents: "who")
  let _ = put(store, "a", "whole")
  assert text_of(store, "a") == "whole"
}
