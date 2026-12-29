//// The files a project's threads share: their contents on disk, and the record
//// that names them (protocol-change/151).
////
//// Each project keeps one directory, `<state>/projects/<id>/shared`, on the
//// machine that holds the project:
////
//// - `files.db` is the record (`storage/project_files`): which name stands for
////   which contents, who saved it, and what it stood for before.
//// - `blobs/<digest>` is one contents, under the SHA-256 of its bytes, so the
////   same contents under two names are stored once.
//// - `staging/<random>` is contents that are still arriving.
////
//// ## Why there is no process here
////
//// Two things would race if nothing ordered them: a save that begins to name
//// contents that are already on disk, and a sweep that deletes contents nobody
//// names. Both run inside an immediate transaction of the record, which SQLite
//// gives to one writer at a time, whichever process of the daemon it is in. The
//// slow work, which is receiving and hashing up to hundreds of megabytes,
//// happens before that transaction and in the caller's own process.
////
//// ## What may be relied on
////
//// - Contents are renamed into place inside the transaction that names them. A
////   crash can leave contents that nothing names, which the next sweep deletes,
////   and never a name with nothing behind it.
//// - Neither the rename nor the bytes are flushed, so a power cut just after a
////   save can leave contents short. `read` hashes what it returns, and answers
////   damaged contents as a failure and never as the file.
//// - An old version is kept for `retain_ms` and then forgotten by the next call
////   that lists or changes the project's files. Nothing else drops one, so a full
////   project refuses a save and says why.
////
//// The words of a refusal are for whoever asked, a person or a model, and never
//// carry a path of the machine.
////
//// ## Flow
////
//// `begin` → `add` → `finish` → `listing` → `read` / `path`
////
//// 1. `begin` opens an upload, `add` appends to it, and `finish` gives it a name.
////    `put` does the three for bytes already in memory.
//// 2. `remove`, `restore`, `set_pin` and `clear_history` change the record.
//// 3. `listing`, `history` and `find` read it. `path` says where a version's
////    contents are, and `read` returns them checked.
//// 4. `settle` forgets old versions and sweeps after them.

import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/int
import gleam/list
import gleam/result
import gleam/set
import gleam/string
import simplifile
import storage/project_files.{type Files}

/// How long an old version is kept after it was replaced or removed: thirty days.
pub const retain_ms = 2_592_000_000

/// How long an upload may stand still before a later one clears it away, in
/// seconds. An upload that is alive grows every few seconds.
const staging_retain_s = 3600

/// What a project may keep when the configuration says nothing: 256 MiB a file
/// and 5 GiB a project. The counts bound the record itself, whose rows cost
/// little and are read by every listing.
pub const default_limits =
  project_files.Limits(
    file_bytes: 268_435_456,
    project_bytes: 5_368_709_120,
    files: 2000,
    versions: 20_000,
  )

/// Where the projects are and what each may keep.
pub type Store {
  Store(
    /// The daemon's state root, which holds `projects/<id>`.
    state_root: String,
    /// What one project may keep.
    limits: project_files.Limits,
    /// The system clock in Unix milliseconds.
    now_ms: fn() -> Int,
  )
}

/// Why a call did nothing.
pub type Refusal {
  /// No file has this name, or no version this number.
  NotFound

  /// The request can't be granted as it is, for the reason in words.
  Refused(words: String)

  /// The files could not be read or written. The same call may work later.
  Failed(words: String)
}

/// Contents that are arriving.
pub opaque type Upload {
  Upload(
    /// Where the bytes are gathered.
    path: String,
    /// The hash of the bytes so far.
    hasher: crypto.Hasher,
    /// How many bytes there are so far.
    size: Int,
    /// The most there may be.
    limit: Int,
  )
}

/// Everything a page of the list shows.
pub type Page {
  Page(
    /// The files, by name.
    listing: project_files.Listing,
    /// What every file takes up.
    usage: project_files.Usage,
  )
}

/// The directory that holds a project's shared files.
///
/// ## Examples
///
/// ```gleam
/// assert project_store.directory("/s", "p-1") == "/s/projects/p-1/shared"
/// ```
pub fn directory(state_root: String, project: String) -> String {
  state_root <> "/projects/" <> project <> "/shared"
}

/// Makes a project's directory, private to this user. The daemon does it when a
/// project starts, so that the policies of the sessions it opens find it there
/// and hide it.
///
/// ## Examples
///
/// ```gleam
/// // project_store.prepare("/s", "p-1")
/// ```
pub fn prepare(state_root: String, project: String) -> Result(Nil, Refusal) {
  let shared = directory(state_root, project)
  use Nil <- result.try(
    list.try_each([blobs(shared), staging(shared)], fn(each) {
      simplifile.create_directory_all(each)
    })
    |> on_disk("made"),
  )
  simplifile.set_permissions_octal(shared, 0o700) |> on_disk("made private")
}

// --- saving ------------------------------------------------------------------

/// Begins an upload of `declared` bytes at most, refusing one that is over the
/// limit before a byte of it is stored.
///
/// ## Examples
///
/// ```gleam
/// // project_store.begin(store, "p-1", 1200)
/// ```
pub fn begin(
  store: Store,
  project: String,
  declared: Int,
) -> Result(Upload, Refusal) {
  let limit = store.limits.file_bytes
  use <- bool.lazy_guard(when: declared > limit, return: fn() {
    Error(too_large(limit))
  })
  use Nil <- result.try(prepare(store.state_root, project))
  let waiting = staging(directory(store.state_root, project))
  abandoned(waiting, store.now_ms() / 1000)

  // The name is random, so two uploads at once can't write into one file.
  let path =
    waiting <> "/" <> bit_array.base16_encode(crypto.strong_random_bytes(16))
  use Nil <- result.map(simplifile.write_bits(path, <<>>) |> on_disk("written"))
  Upload(path:, hasher: crypto.new_hasher(crypto.Sha256), size: 0, limit:)
}

/// Appends bytes to an upload. An upload that passes its limit is cleared away
/// and refused, whatever its sender declared.
///
/// ## Examples
///
/// ```gleam
/// // project_store.add(upload, <<"text":utf8>>)
/// ```
pub fn add(upload: Upload, bytes: BitArray) -> Result(Upload, Refusal) {
  let size = upload.size + bit_array.byte_size(bytes)

  // The limit is checked before the write, so no more than it is ever staged.
  let written = case size > upload.limit {
    True -> Error(too_large(upload.limit))
    False -> simplifile.append_bits(upload.path, bytes) |> on_disk("written")
  }

  // Whatever stops an upload stops it for good, so its bytes go at once.
  case written {
    Ok(Nil) -> {
      let hasher = crypto.hash_chunk(upload.hasher, bytes)
      Ok(Upload(..upload, hasher:, size:))
    }
    Error(refusal) -> {
      abandon(upload)
      Error(refusal)
    }
  }
}

/// Drops an upload and its bytes.
///
/// ## Examples
///
/// ```gleam
/// // project_store.abandon(upload)
/// ```
pub fn abandon(upload: Upload) -> Nil {
  let _gone = simplifile.delete_file(upload.path)
  Nil
}

/// Gives an upload a name. The upload is spent whatever the answer is.
///
/// ## Examples
///
/// ```gleam
/// // project_store.finish(store, "p-1", upload, "plan.md", project_files.Owner)
/// ```
pub fn finish(
  store: Store,
  project: String,
  upload: Upload,
  name: String,
  author: project_files.Author,
) -> Result(project_files.Saved, Refusal) {
  let digest = hex(crypto.digest(upload.hasher))
  let draft = project_files.Draft(name:, digest:, size: upload.size, author:)
  let target = blob(directory(store.state_root, project), digest)
  let saved = {
    use files <- with_record(store, project)
    project_files.save(files, draft, store.now_ms(), store.limits, fn() {
      // Contents that are already there were renamed into place whole, and
      // replacing them with the same bytes repairs any that a power cut left
      // short.
      //
      // The staged file is measured first. One that was not written to for an
      // hour is taken for abandoned and deleted, and an upload that slow then
      // goes on in a new file that holds only its end.
      use staged <- result.try(
        simplifile.file_info(upload.path)
        |> result.map_error(simplifile.describe_error),
      )
      use <- bool.guard(
        when: staged.size != upload.size,
        return: Error("part of the upload was lost"),
      )
      simplifile.rename(at: upload.path, to: target)
      |> result.map_error(simplifile.describe_error)
    })
  }

  // A save that was refused leaves the staged bytes behind.
  abandon(upload)
  settle(store, project)
  saved
}

/// Saves bytes that are in memory under a name.
///
/// ## Examples
///
/// ```gleam
/// // project_store.put(store, "p-1", "plan.md", author, <<"text":utf8>>)
/// ```
pub fn put(
  store: Store,
  project: String,
  name: String,
  author: project_files.Author,
  bytes: BitArray,
) -> Result(project_files.Saved, Refusal) {
  // A bad name is refused before its bytes are written.
  use Nil <- result.try(project_files.valid_name(name) |> refused)
  use upload <- result.try(begin(store, project, bit_array.byte_size(bytes)))
  use upload <- result.try(add(upload, bytes))
  finish(store, project, upload, name, author)
}

// --- changing the record -----------------------------------------------------

/// Removes a file from the list and keeps its contents as an old version.
///
/// ## Examples
///
/// ```gleam
/// // project_store.remove(store, "p-1", "plan.md")
/// ```
pub fn remove(
  store: Store,
  project: String,
  name: String,
) -> Result(Nil, Refusal) {
  use files <- with_record(store, project)
  project_files.remove(files, name, store.now_ms())
}

/// Makes a name stand for an old version's contents again.
///
/// ## Examples
///
/// ```gleam
/// // project_store.restore(store, "p-1", 12)
/// ```
pub fn restore(
  store: Store,
  project: String,
  version: Int,
) -> Result(project_files.Saved, Refusal) {
  use files <- with_record(store, project)
  project_files.restore(files, version, store.now_ms(), store.limits)
}

/// Pins a file or takes its pin away.
///
/// ## Examples
///
/// ```gleam
/// // project_store.set_pin(store, "p-1", "plan.md", project_files.Pinned)
/// ```
pub fn set_pin(
  store: Store,
  project: String,
  name: String,
  pin: project_files.Pin,
) -> Result(Nil, Refusal) {
  use files <- with_record(store, project)
  project_files.set_pin(files, name, pin)
}

/// Forgets every old version now, and answers what the files take up after. It is
/// how the owner makes room without waiting for the thirty days.
///
/// ## Examples
///
/// ```gleam
/// // project_store.clear_history(store, "p-1")
/// ```
pub fn clear_history(
  store: Store,
  project: String,
) -> Result(project_files.Usage, Refusal) {
  use files <- with_record(store, project)
  use _count <- result.try(project_files.forget(files, store.now_ms()))
  use Nil <- result.try(sweep(files, directory(store.state_root, project)))
  project_files.usage(files)
}

/// Forgets the versions that ended more than `retain_ms` ago and deletes the
/// contents nobody names any more. A failure is dropped: what it would have
/// cleared is found again by the next call.
fn settle(store: Store, project: String) -> Nil {
  let _outcome = {
    use files <- with_record(store, project)
    let before = store.now_ms() - retain_ms
    use count <- result.try(project_files.forget(files, before))

    // Only a forgotten version leaves contents that nobody names, apart from a
    // crash, whose leavings the next forgotten version takes with it.
    case count {
      0 -> Ok(Nil)
      _ -> sweep(files, directory(store.state_root, project))
    }
  }
  Nil
}

/// Deletes the contents that no version names, while no save can begin to name
/// them.
fn sweep(files: Files, shared: String) -> Result(Nil, project_files.Error) {
  use named <- project_files.sweep(files)
  let kept = set.from_list(named)
  let there = simplifile.read_directory(blobs(shared)) |> result.unwrap([])
  list.each(there, fn(entry) {
    // What a version still names stays.
    case set.contains(kept, entry) {
      True -> Nil
      False -> {
        let _gone = simplifile.delete_file(blob(shared, entry))
        Nil
      }
    }
  })
}

// --- reading -----------------------------------------------------------------

/// A page of the project's files after a name, and what they all take up.
///
/// ## Examples
///
/// ```gleam
/// // project_store.listing(store, "p-1", "", 50)
/// ```
pub fn listing(
  store: Store,
  project: String,
  after: String,
  limit: Int,
) -> Result(Page, Refusal) {
  settle(store, project)
  use files <- with_record(store, project)
  use listing <- result.try(project_files.listing(files, after, limit))
  use usage <- result.map(project_files.usage(files))
  Page(listing:, usage:)
}

/// What a name stands for and stood for, newest first.
///
/// ## Examples
///
/// ```gleam
/// // project_store.history(store, "p-1", "plan.md")
/// ```
pub fn history(
  store: Store,
  project: String,
  name: String,
) -> Result(List(project_files.Version), Refusal) {
  use files <- with_record(store, project)
  project_files.history(files, name)
}

/// The names the owner pinned, at most `limit` of them.
///
/// ## Examples
///
/// ```gleam
/// // project_store.pinned(store, "p-1", 40)
/// ```
pub fn pinned(
  store: Store,
  project: String,
  limit: Int,
) -> Result(List(String), Refusal) {
  use files <- with_record(store, project)
  project_files.pinned(files, limit)
}

/// What a name stands for now.
///
/// ## Examples
///
/// ```gleam
/// // project_store.find(store, "p-1", "plan.md")
/// ```
pub fn find(
  store: Store,
  project: String,
  name: String,
) -> Result(project_files.Version, Refusal) {
  use files <- with_record(store, project)
  project_files.find(files, name)
}

/// A version by its number and the path of its contents, whose size is checked.
/// The contents may be deleted after this answers only if the version is old, and
/// a file that is already open then stays readable.
///
/// ## Examples
///
/// ```gleam
/// // project_store.path(store, "p-1", 3)
/// ```
pub fn path(
  store: Store,
  project: String,
  version: Int,
) -> Result(#(project_files.Version, String), Refusal) {
  use found <- result.try({
    use files <- with_record(store, project)
    project_files.version(files, version)
  })
  let path = blob(directory(store.state_root, project), found.digest)

  // Contents cut short by a power cut have another size, which costs one stat to
  // see. The digest is the caller's to check when it has read them.
  case simplifile.file_info(path) {
    Ok(info) if info.size == found.size -> Ok(#(found, path))
    Ok(_) | Error(_) -> Error(damaged(found.name))
  }
}

/// A version's contents, read whole and checked against its digest, or refused
/// when they are more than `limit` bytes.
///
/// ## Examples
///
/// ```gleam
/// // project_store.read(store, "p-1", version, 1_000_000)
/// ```
pub fn read(
  store: Store,
  project: String,
  version: project_files.Version,
  limit: Int,
) -> Result(BitArray, Refusal) {
  use <- bool.lazy_guard(when: version.size > limit, return: fn() {
    Error(Refused(
      "`"
      <> version.name
      <> "` is "
      <> int.to_string(version.size)
      <> " bytes, and at most "
      <> int.to_string(limit)
      <> " can be read this way",
    ))
  })
  use #(found, path) <- result.try(path(store, project, version.id))
  use bytes <- result.try(simplifile.read_bits(path) |> on_disk("read"))

  // Damaged contents are never handed over as the file.
  case hex(crypto.hash(crypto.Sha256, bytes)) == found.digest {
    True -> Ok(bytes)
    False -> Error(damaged(found.name))
  }
}

// --- the directory -----------------------------------------------------------

fn blobs(shared: String) -> String {
  shared <> "/blobs"
}

fn staging(shared: String) -> String {
  shared <> "/staging"
}

fn blob(shared: String, digest: String) -> String {
  blobs(shared) <> "/" <> digest
}

/// Clears away uploads that stopped growing, which a daemon that stopped in the
/// middle of one leaves behind.
fn abandoned(waiting: String, now_s: Int) -> Nil {
  let there = simplifile.read_directory(waiting) |> result.unwrap([])
  list.each(there, fn(entry) {
    let path = waiting <> "/" <> entry

    // An upload that is still being written has a recent time and is left alone.
    case simplifile.file_info(path) {
      Ok(info) if info.mtime_seconds + staging_retain_s < now_s -> {
        let _gone = simplifile.delete_file(path)
        Nil
      }
      Ok(_) | Error(_) -> Nil
    }
  })
}

/// Runs a call against a project's record, opened for it and closed after it. An
/// open costs a few milliseconds and leaves no connection for a deleted project
/// or an idle one.
fn with_record(
  store: Store,
  project: String,
  run: fn(Files) -> Result(a, project_files.Error),
) -> Result(a, Refusal) {
  use Nil <- result.try(prepare(store.state_root, project))
  let path = directory(store.state_root, project) <> "/files.db"
  use files <- result.try(project_files.open(path) |> refused)
  let outcome = run(files)
  let _closed = project_files.close(files)
  refused(outcome)
}

// --- refusals ----------------------------------------------------------------

/// The record's errors as whoever asked reads them.
fn refused(outcome: Result(a, project_files.Error)) -> Result(a, Refusal) {
  use error <- result.map_error(outcome)

  // The caller learns what a person can act on, and the rest is a failure.
  case error {
    project_files.Missing -> NotFound
    project_files.Invalid(reason:) | project_files.Full(reason:) ->
      Refused(reason)
    project_files.Unsupported ->
      Failed("the project's files were written by a newer loom")
    project_files.MalformedRow(_) | project_files.Database(_) ->
      Failed("the record of the project's files can't be read")
    project_files.NotPlaced(_) -> Failed("the contents could not be stored")
  }
}

/// A disk operation's failure, in words that carry no path.
fn on_disk(
  outcome: Result(a, simplifile.FileError),
  done: String,
) -> Result(a, Refusal) {
  use error <- result.map_error(outcome)
  Failed(
    "the project's files could not be "
    <> done
    <> ": "
    <> simplifile.describe_error(error),
  )
}

fn too_large(limit: Int) -> Refusal {
  Refused("a file may be at most " <> int.to_string(limit) <> " bytes")
}

fn damaged(name: String) -> Refusal {
  Failed("the contents of `" <> name <> "` are missing or damaged")
}

fn hex(bytes: BitArray) -> String {
  string.lowercase(bit_array.base16_encode(bytes))
}
