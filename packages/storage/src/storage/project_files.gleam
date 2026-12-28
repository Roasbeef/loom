//// The record of a project's shared files: which name stands for which contents,
//// who saved it, and what each name stood for before (protocol-change/151).
////
//// A project's threads work in clones of their own, so a document one of them
//// wrote is gone from the others' sight until somebody commits it. A shared file
//// is the project's instead. Its contents live outside this database, one file
//// per digest, because they may be hundreds of megabytes and SQLite is no place
//// for them. What needs a transaction is the name: replacing a file must end one
//// version and begin the next together, or a crash would leave a name that stands
//// for nothing or for two things.
////
//// The record is kept apart from the project's ledger on purpose. The engine
//// decides nothing from a file, and a build that meets a ledger record it does
//// not know refuses the whole project, so a file in the ledger would have cost an
//// older build every ticket the project has.
////
//// ## What may be relied on
////
//// - A name stands for at most one contents, and what it stood for before is kept
////   until `forget` is told to drop it. Nothing here drops a version by itself, so
////   a full project refuses new contents and never makes room by losing old ones.
//// - `sweep` names every contents the record still needs. Whoever owns the
////   directory may delete any other contents and none of these.
//// - `revision` rises with every change, so two equal revisions are equal lists.
////
//// This module has no process, and its only lock is SQLite's. `save` puts contents
//// in place and `sweep` clears contents away inside an immediate transaction, which
//// one connection at a time can hold, so deleting contents nobody names can't race
//// a save that begins to name them.
////
//// ## Flow
////
//// `open` → `save` / `remove` / `restore` / `set_pin` → `listing` → `forget` →
//// `sweep`
////
//// 1. `open` opens a project's record, creating it when there is none.
//// 2. `save` checks the limits against what is kept, ends the name's version and
////    begins the next. `restore` saves an old version's contents again.
//// 3. `remove` ends a name's version and begins none.
//// 4. `listing`, `history`, `version` and `usage` read.
//// 5. `forget` drops the versions that ended long enough ago, and `sweep` clears
////    the contents they leave unnamed.

import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import parrot/dev
import sqlight
import storage/project_files_schema
import storage/sql
import storage/sqlite_policy

/// An open record of one project's files.
pub opaque type Files {
  Files(connection: sqlight.Connection)
}

/// Who saved a version. A reader of the file must know, because what a worker or
/// a router saved may be shaped by what a stranger wrote to the project, and only
/// the owner's own words are instructions.
pub type Author {
  /// The project's owner, from a client.
  Owner

  /// The project's router, in the session named.
  Router(session: String)

  /// A ticket's worker, in the session named.
  Worker(session: String, ticket: String)

  /// An ordinary session the owner put in the project.
  Member(session: String)
}

/// One contents a name stands for, or stood for.
pub type Version {
  Version(
    /// The version's number, unique in the project and never reused.
    id: Int,
    /// The file's name.
    name: String,
    /// The SHA-256 of the contents, 64 lowercase hex characters.
    digest: String,
    /// How many bytes the contents are.
    size: Int,
    /// Who saved it.
    author: Author,
    /// When it was saved, in milliseconds since the epoch.
    saved_ms: Int,
    /// Whether the name still stands for it.
    standing: Standing,
  )
}

/// Whether a name still stands for a version.
pub type Standing {
  /// It does.
  Current

  /// It was replaced or removed at this time.
  Ended(at_ms: Int)
}

/// Whether the owner pinned a file.
pub type Pin {
  /// The project's sessions are told the file's name when they start.
  Pinned

  /// The file is found by listing.
  Unpinned
}

/// A file as the list shows it.
pub type Entry {
  Entry(
    /// What the name stands for now.
    version: Version,
    /// Whether the owner pinned it.
    pin: Pin,
  )
}

/// A page of the list.
pub type Listing {
  Listing(
    /// The files, by name.
    entries: List(Entry),
    /// The number of the change the page was read at.
    revision: Int,
  )
}

/// What a project's files take up.
pub type Usage {
  Usage(
    /// The bytes of every contents kept, each counted once.
    stored: Int,
    /// The bytes of the contents that names stand for now, each counted once.
    current: Int,
    /// How many files there are.
    files: Int,
    /// How many versions are kept, the current ones included.
    versions: Int,
  )
}

/// What a project may keep.
pub type Limits {
  Limits(
    /// The most bytes one file holds.
    file_bytes: Int,
    /// The most bytes every contents kept holds together.
    project_bytes: Int,
    /// The most files.
    files: Int,
    /// The most versions, current ones included.
    versions: Int,
  )
}

/// A version to be saved.
pub type Draft {
  Draft(
    /// The file's name.
    name: String,
    /// The SHA-256 of the contents.
    digest: String,
    /// How many bytes they are.
    size: Int,
    /// Who saves them.
    author: Author,
  )
}

/// What a save did.
pub type Saved {
  /// The name is new.
  Added(id: Int)

  /// The name stood for something else, which is kept as an old version.
  Replaced(id: Int, previous: Version)

  /// The name already stood for these contents, so nothing was written.
  Unchanged(id: Int)
}

/// Everything that can stop a call.
pub type Error {
  /// The file is not a record of project files, or is one this build does not
  /// know how to read. Nothing was changed.
  Unsupported

  /// The caller's input broke the rule the reason names, and nothing was
  /// written.
  Invalid(reason: String)

  /// The project has no room, for the reason given. Nothing was written.
  Full(reason: String)

  /// No file has this name, or no version this number.
  Missing

  /// The contents could not be put in place, so nothing was written.
  NotPlaced(reason: String)

  /// A stored row broke its grammar.
  MalformedRow(reason: String)

  /// SQLite could not complete the operation.
  Database(reason: String)
}

/// The most bytes a name holds.
pub const name_limit = 256

/// The most entries of one page of the list.
pub const page_limit = 100

/// The most versions `history` returns.
pub const history_limit = 50

// The four letters "PFIL" read as a number, so a project's ledger or another
// application's database opened in this one's place is refused.
const application_id = 1_346_783_564

const schema_version = 1

/// Opens the record at `path`, creating it when the file does not exist.
///
/// A file that is something else, or has a newer version than this build knows,
/// is `Unsupported` and is left unchanged. The parent directory must exist. The
/// connection syncs on every commit, because a name the owner was told is saved
/// must be there after a power cut. Its contents are the caller's to flush.
///
/// ## Examples
///
/// ```gleam
/// // project_files.open(project_dir <> "/files.db")
/// ```
pub fn open(path: String) -> Result(Files, Error) {
  use Nil <- result.try(
    sqlite_policy.refusing_unopenable_path(path)
    |> result.map_error(Database),
  )
  use connection <- result.try(
    sqlight.open(path) |> result.map_error(sql_error),
  )

  // A file that cannot be initialized is closed before the failure is returned.
  case initialize(connection) {
    Ok(Nil) -> Ok(Files(connection))
    Error(error) -> {
      let _closed = sqlight.close(connection)
      Error(error)
    }
  }
}

/// Closes the connection. Everything written stays in the file.
///
/// ## Examples
///
/// ```gleam
/// // project_files.close(files)
/// ```
pub fn close(files: Files) -> Result(Nil, Error) {
  sqlight.close(files.connection) |> result.map_error(sql_error)
}

/// Whether a text may name a file.
///
/// A name is a relative path such as `plans/retry.md`, because threads copy files
/// into their workspaces and a flat name would lose the folder. It has no empty
/// part and no `.` or `..`, so joined to a folder it can't leave that folder, and
/// no control character or backslash, so it is drawn and typed as it reads.
///
/// ## Examples
///
/// ```gleam
/// assert project_files.valid_name("plans/retry.md") == Ok(Nil)
/// ```
///
/// ```gleam
/// assert result.is_error(project_files.valid_name("../secrets"))
/// ```
pub fn valid_name(name: String) -> Result(Nil, Error) {
  let size = string.byte_size(name)
  let plain =
    list.all(string.to_utf_codepoints(name), fn(codepoint) {
      let code = string.utf_codepoint_to_int(codepoint)

      // A backtick would end the quotes a model reads the name in, and what
      // follows it could then say who saved the file.
      code >= 0x20
      && code != 0x7f
      && code != 0x5c
      && code != 0x60
      && !turns_text(code)
    })
  let parts =
    list.all(string.split(name, "/"), fn(part) {
      part != "" && part != "." && part != ".." && string.trim(part) == part
    })

  // The table's CHECK holds the same length bounds.
  case size >= 1 && size <= name_limit && plain && parts {
    True -> Ok(Nil)
    False ->
      Error(Invalid(
        "a file's name is a relative path of 1 to "
        <> int.to_string(name_limit)
        <> " bytes, such as `plans/retry.md`, with no `.` or `..` part",
      ))
  }
}

/// Whether a code point changes the direction text is drawn in, or is drawn as
/// nothing. A name with one could be shown as a different name.
fn turns_text(code: Int) -> Bool {
  { code >= 0x200b && code <= 0x200f }
  || { code >= 0x2028 && code <= 0x202e }
  || { code >= 0x2060 && code <= 0x2069 }
  || { code >= 0x80 && code <= 0x9f }
  || code == 0xfeff
}

/// Makes a name stand for contents, and keeps what it stood for before.
///
/// `place` puts the contents where they are kept. It runs once every check has
/// passed and before the record names them, inside the transaction, so a `sweep`
/// can't delete them in between. When it fails nothing is written.
///
/// Every check reads the state the write lands on, so two saves at once can't
/// both take the last of the room. Contents the project already keeps, under any
/// name or as an old version, take no more room.
///
/// ## Examples
///
/// ```gleam
/// // project_files.save(files, draft, now_ms, limits, fn() { rename() })
/// ```
pub fn save(
  files: Files,
  draft: Draft,
  at_ms: Int,
  limits: Limits,
  place: fn() -> Result(Nil, String),
) -> Result(Saved, Error) {
  use Nil <- result.try(valid_draft(draft))
  use Nil <- result.try(valid_time(at_ms))
  transaction(files.connection, fn() {
    saved_in(files.connection, draft, at_ms, limits, place)
  })
}

/// The save itself, in the caller's transaction.
fn saved_in(
  connection: sqlight.Connection,
  draft: Draft,
  at_ms: Int,
  limits: Limits,
  place: fn() -> Result(Nil, String),
) -> Result(Saved, Error) {
  use standing <- result.try(current(connection, draft.name))

  // The same contents again write nothing, so a thread that saves its report
  // after every step leaves one version and not twenty.
  case standing {
    // They are put in place all the same, which repairs contents that a power
    // cut left short under a name that was already saved.
    Some(held) if held.digest == draft.digest ->
      place()
      |> result.map_error(NotPlaced)
      |> result.replace(Unchanged(held.id))
    Some(held) -> {
      use Nil <- result.try(has_room(connection, draft, limits, 0))
      use Nil <- result.try(place() |> result.map_error(NotPlaced))
      use Nil <- result.try(end_current(connection, draft.name, at_ms))
      use id <- result.map(insert(connection, draft, at_ms))
      Replaced(id:, previous: Version(..held, standing: Ended(at_ms)))
    }
    None -> {
      use Nil <- result.try(has_room(connection, draft, limits, 1))
      use Nil <- result.try(place() |> result.map_error(NotPlaced))
      use id <- result.map(insert(connection, draft, at_ms))
      Added(id:)
    }
  }
}

/// Whether the project may keep one more version of this size, with `more` names
/// added, or why not.
fn has_room(
  connection: sqlight.Connection,
  draft: Draft,
  limits: Limits,
  more: Int,
) -> Result(Nil, Error) {
  use <- bool.lazy_guard(when: draft.size > limits.file_bytes, return: fn() {
    Error(Full(
      "a file may be at most " <> int.to_string(limits.file_bytes) <> " bytes",
    ))
  })
  use used <- result.try(measure(connection))
  use kept <- result.try(rows(
    connection,
    sql.project_files_digest_size(draft.digest),
  ))

  // Contents that are already kept are stored once however often they are named.
  let growth = case kept {
    [] -> draft.size
    [_, ..] -> 0
  }

  // Each limit is refused in its own words, because what the owner can do about
  // it differs.
  case
    used.stored + growth > limits.project_bytes,
    used.files + more > limits.files,
    used.versions + 1 > limits.versions
  {
    True, _, _ ->
      Error(Full(
        "the project's files are full: they hold "
        <> int.to_string(used.stored)
        <> " of "
        <> int.to_string(limits.project_bytes)
        <> " bytes, old versions included",
      ))
    False, True, _ ->
      Error(Full(
        "the project holds " <> int.to_string(used.files) <> " files, the most",
      ))
    False, False, True ->
      Error(Full(
        "the project keeps "
        <> int.to_string(used.versions)
        <> " versions of its files, the most",
      ))
    False, False, False -> Ok(Nil)
  }
}

/// Makes a name stand for an old version's contents again. The name may since have
/// been given other contents, which are kept, or have been removed.
///
/// The new version keeps the old one's author. Whoever brings a text back did not
/// write it, and a reader is told to weigh it by who did.
///
/// ## Examples
///
/// ```gleam
/// // project_files.restore(files, 12, now_ms, limits)
/// ```
pub fn restore(
  files: Files,
  id: Int,
  at_ms: Int,
  limits: Limits,
) -> Result(Saved, Error) {
  use Nil <- result.try(valid_time(at_ms))
  transaction(files.connection, fn() {
    use old <- result.try(version_in(files.connection, id))
    let draft =
      Draft(
        name: old.name,
        digest: old.digest,
        size: old.size,
        author: old.author,
      )

    // The old version names the contents, so they are in place already.
    saved_in(files.connection, draft, at_ms, limits, fn() { Ok(Nil) })
  })
}

/// Removes a file from the list. Its contents are kept as an old version, and its
/// pin goes, because the pin said that sessions should read it.
///
/// ## Examples
///
/// ```gleam
/// // project_files.remove(files, "plans/retry.md", now_ms)
/// ```
pub fn remove(files: Files, name: String, at_ms: Int) -> Result(Nil, Error) {
  use Nil <- result.try(valid_time(at_ms))
  transaction(files.connection, fn() {
    use Nil <- result.try(end_current(files.connection, name, at_ms))
    statement(files.connection, sql.project_files_unpin(name))
  })
}

/// Pins a file or takes its pin away. A file that isn't there can't be pinned.
///
/// ## Examples
///
/// ```gleam
/// // project_files.set_pin(files, "plans/retry.md", project_files.Pinned)
/// ```
pub fn set_pin(files: Files, name: String, pin: Pin) -> Result(Nil, Error) {
  transaction(files.connection, fn() {
    use held <- result.try(current(files.connection, name))
    use _version <- result.try(option.to_result(held, Missing))
    use Nil <- result.try(touch(files.connection))

    // Either statement changes nothing when the pin already stands as asked.
    statement(files.connection, case pin {
      Pinned -> sql.project_files_pin(name)
      Unpinned -> sql.project_files_unpin(name)
    })
  })
}

/// A page of the files, by name, after the name given and at most `page_limit`
/// long. An empty name starts at the beginning.
///
/// ## Examples
///
/// ```gleam
/// // project_files.listing(files, "", 100)
/// ```
pub fn listing(
  files: Files,
  after: String,
  limit: Int,
) -> Result(Listing, Error) {
  let bound = int.clamp(limit, min: 1, max: page_limit)

  // The page and its revision are read together, so a change between them can't
  // give an old page a new number.
  transaction(files.connection, fn() {
    use revision <- result.try(revision_of(files.connection))
    use found <- result.try(rows(
      files.connection,
      sql.project_files_current(after, bound),
    ))
    use entries <- result.map(list.try_map(found, entry_of))
    Listing(entries:, revision:)
  })
}

/// The names the owner pinned, in order, at most `limit` of them.
///
/// ## Examples
///
/// ```gleam
/// // project_files.pinned(files, 20) == Ok([])
/// ```
pub fn pinned(files: Files, limit: Int) -> Result(List(String), Error) {
  use found <- result.map(rows(
    files.connection,
    sql.project_files_pinned(limit),
  ))
  list.map(found, fn(row) { row.name })
}

/// What a name stands for now.
///
/// ## Examples
///
/// ```gleam
/// // project_files.find(files, "absent") == Error(project_files.Missing)
/// ```
pub fn find(files: Files, name: String) -> Result(Version, Error) {
  use found <- result.try(current(files.connection, name))
  option.to_result(found, Missing)
}

/// One version by its number.
///
/// ## Examples
///
/// ```gleam
/// // project_files.version(files, 3)
/// ```
pub fn version(files: Files, id: Int) -> Result(Version, Error) {
  version_in(files.connection, id)
}

/// What a name stands for and stood for, newest first, at most `history_limit`. A
/// removed file still has a history until it is forgotten.
///
/// ## Examples
///
/// ```gleam
/// // project_files.history(files, "plans/retry.md")
/// ```
pub fn history(files: Files, name: String) -> Result(List(Version), Error) {
  use found <- result.try(rows(
    files.connection,
    sql.project_files_versions(name, history_limit),
  ))
  list.try_map(found, fn(row) {
    version_of(
      #(row.id, name, row.digest, row.size),
      #(row.author, row.session, row.ticket),
      row.saved_ms,
      row.ended_ms,
    )
  })
}

/// What the files take up.
///
/// ## Examples
///
/// ```gleam
/// // project_files.usage(files)
/// ```
pub fn usage(files: Files) -> Result(Usage, Error) {
  measure(files.connection)
}

/// Drops every version that ended at `before_ms` or earlier, and says how many.
/// The contents nobody names any more are the caller's to delete.
///
/// ## Examples
///
/// ```gleam
/// // project_files.forget(files, now_ms - thirty_days)
/// ```
pub fn forget(files: Files, before_ms: Int) -> Result(Int, Error) {
  transaction(files.connection, fn() {
    use gone <- result.try(rows(
      files.connection,
      sql.project_files_forget(Some(before_ms)),
    ))

    // A sweep that dropped nothing changed nothing, so it moves no revision.
    case gone {
      [] -> Ok(0)
      [_, ..] -> touch(files.connection) |> result.replace(list.length(gone))
    }
  })
}

/// Runs `clear` with the digest of every contents a version still names, while no
/// save can add one. `clear` may delete any other contents. It must not call back
/// into this record, whose write lock it holds.
///
/// ## Examples
///
/// ```gleam
/// // project_files.sweep(files, fn(named) { delete_all_but(named) })
/// ```
pub fn sweep(
  files: Files,
  clear: fn(List(String)) -> Nil,
) -> Result(Nil, Error) {
  transaction(files.connection, fn() {
    use named <- result.map(digests(files))
    clear(named)
  })
}

/// The digest of every contents a version still names.
///
/// ## Examples
///
/// ```gleam
/// // project_files.digests(files) == Ok([])
/// ```
pub fn digests(files: Files) -> Result(List(String), Error) {
  use found <- result.map(rows(files.connection, sql.project_files_digests()))
  list.map(found, fn(row) { row.digest })
}

// --- steps of a transaction --------------------------------------------------

/// What a name stands for now, if anything.
fn current(
  connection: sqlight.Connection,
  name: String,
) -> Result(Option(Version), Error) {
  use found <- result.try(rows(connection, sql.project_files_versions(name, 1)))

  // The newest version is the current one unless it ended.
  case found {
    [] -> Ok(None)
    [row, ..] -> {
      use version <- result.map(version_of(
        #(row.id, name, row.digest, row.size),
        #(row.author, row.session, row.ticket),
        row.saved_ms,
        row.ended_ms,
      ))

      // A removed file's newest version is an old one.
      case version.standing {
        Current -> Some(version)
        Ended(_) -> None
      }
    }
  }
}

/// One version by its number, in the caller's transaction or none.
fn version_in(
  connection: sqlight.Connection,
  id: Int,
) -> Result(Version, Error) {
  use found <- result.try(rows(connection, sql.project_files_version(id)))

  // The number is the primary key, so there is one row or none.
  case found {
    [row, ..] ->
      version_of(
        #(id, row.name, row.digest, row.size),
        #(row.author, row.session, row.ticket),
        row.saved_ms,
        row.ended_ms,
      )
    [] -> Error(Missing)
  }
}

/// Ends the version a name stands for, and is `Missing` when it stands for none.
fn end_current(
  connection: sqlight.Connection,
  name: String,
  at_ms: Int,
) -> Result(Nil, Error) {
  use ended <- result.try(rows(
    connection,
    sql.project_files_end(Some(at_ms), name),
  ))

  // The index allows one current version of a name, so one row ended or none.
  case ended {
    [_, ..] -> touch(connection)
    [] -> Error(Missing)
  }
}

/// Begins a version and returns its number.
fn insert(
  connection: sqlight.Connection,
  draft: Draft,
  at_ms: Int,
) -> Result(Int, Error) {
  let #(author, session, ticket) = author_fields(draft.author)
  use written <- result.try(rows(
    connection,
    sql.project_files_insert(
      draft.name,
      draft.digest,
      draft.size,
      author,
      session,
      ticket,
      at_ms,
    ),
  ))
  use Nil <- result.try(touch(connection))

  // The insert returns the row it wrote, so any other count is a fault.
  case written {
    [row] -> Ok(row.id)
    [] | [_, _, ..] -> Error(MalformedRow("a save returned no version"))
  }
}

/// Raises the revision, once for each change a transaction makes.
fn touch(connection: sqlight.Connection) -> Result(Nil, Error) {
  statement(connection, sql.project_files_touch())
}

/// The number that rises with every change, which begins at zero.
fn revision_of(connection: sqlight.Connection) -> Result(Int, Error) {
  use found <- result.try(rows(connection, sql.project_files_revision()))

  // A record with no row for it was never changed.
  case found {
    [row] -> Ok(row.revision)
    [] | [_, _, ..] -> Error(MalformedRow("expected one revision row"))
  }
}

/// Counts what is kept.
fn measure(connection: sqlight.Connection) -> Result(Usage, Error) {
  use stored <- result.try(rows(connection, sql.project_files_used()))
  use now <- result.try(rows(connection, sql.project_files_used_now()))
  use counted <- result.try(rows(connection, sql.project_files_count()))

  // An aggregate over a table always answers one row.
  case stored, now, counted {
    [all], [held], [count] ->
      Ok(Usage(
        stored: all.used,
        current: held.used,
        files: count.files,
        versions: count.versions,
      ))
    _, _, _ -> Error(MalformedRow("expected one row for each total"))
  }
}

// --- rows --------------------------------------------------------------------

/// Decodes a row of the list.
fn entry_of(row: sql.ProjectFilesCurrent) -> Result(Entry, Error) {
  use version <- result.map(version_of(
    #(row.id, row.name, row.digest, row.size),
    #(row.author, row.session, row.ticket),
    row.saved_ms,
    None,
  ))
  Entry(version:, pin: case row.pinned {
    0 -> Unpinned
    _ -> Pinned
  })
}

/// Builds a version from its columns, refusing a row that breaks the grammar the
/// writes hold.
fn version_of(
  contents: #(Int, String, String, Int),
  saved_by: #(String, String, String),
  saved_ms: Int,
  ended_ms: Option(Int),
) -> Result(Version, Error) {
  let #(id, name, digest, size) = contents
  use author <- result.try(author_from(saved_by))

  // The digest becomes a path, so a damaged one must never leave here.
  use Nil <- result.map(
    valid_digest(digest)
    |> result.replace_error(MalformedRow("a stored digest is not a digest")),
  )

  // A version stands until it has an end.
  let standing = case ended_ms {
    None -> Current
    Some(at_ms) -> Ended(at_ms:)
  }

  Version(id:, name:, digest:, size:, author:, saved_ms:, standing:)
}

/// An author's three columns: the word, the session and the ticket.
fn author_fields(author: Author) -> #(String, String, String) {
  case author {
    Owner -> #("owner", "", "")
    Router(session:) -> #("router", session, "")
    Worker(session:, ticket:) -> #("worker", session, ticket)
    Member(session:) -> #("member", session, "")
  }
}

/// The author three columns stand for.
fn author_from(columns: #(String, String, String)) -> Result(Author, Error) {
  case columns {
    #("owner", _, _) -> Ok(Owner)
    #("router", session, _) -> Ok(Router(session:))
    #("worker", session, ticket) -> Ok(Worker(session:, ticket:))
    #("member", session, _) -> Ok(Member(session:))
    #(_, _, _) -> Error(MalformedRow("a version was saved by nobody known"))
  }
}

/// Checks a draft before anything is written.
fn valid_draft(draft: Draft) -> Result(Nil, Error) {
  use Nil <- result.try(valid_name(draft.name))
  use Nil <- result.try(valid_digest(draft.digest))

  // A size below zero is a caller's mistake and not a limit.
  case draft.size >= 0 {
    True -> Ok(Nil)
    False -> Error(Invalid("a size is zero or more"))
  }
}

/// Whether a text is a SHA-256 as this record spells it.
///
/// ## Examples
///
/// ```gleam
/// assert result.is_error(project_files.valid_digest("../x"))
/// ```
pub fn valid_digest(digest: String) -> Result(Nil, Error) {
  let hex =
    list.all(string.to_graphemes(digest), string.contains("0123456789abcdef", _))

  // The digest becomes a file's name, so nothing but the hexadecimal passes.
  case string.byte_size(digest) == 64 && hex {
    True -> Ok(Nil)
    False -> Error(Invalid("a digest is 64 lowercase hex characters"))
  }
}

/// Checks a caller-supplied system time.
fn valid_time(ms: Int) -> Result(Nil, Error) {
  case ms >= 0 {
    True -> Ok(Nil)
    False -> Error(Invalid("a time is Unix milliseconds of zero or more"))
  }
}

// The schema is checked inside the transaction that may create it, so two opens
// of a fresh file cannot both decide it is empty. Journal configuration follows
// validation, so an unrelated file is refused before any persistent tuning can
// change its header.
/// Applies the connection policy and verifies or creates the schema.
fn initialize(connection: sqlight.Connection) -> Result(Nil, Error) {
  let options = sqlite_policy.defaults()
  use Nil <- result.try(
    sqlite_policy.configure_connection(connection, options)
    |> result.map_error(sql_error),
  )

  // The owner was told the file is saved, so it must survive power loss.
  use Nil <- result.try(execute(connection, "PRAGMA synchronous = FULL"))
  use Nil <- result.try(initialize_schema(connection))
  sqlite_policy.configure_database(connection, options)
  |> result.map_error(sql_error)
}

/// Creates the tables of an empty file, accepts a current record, and refuses
/// anything else.
fn initialize_schema(connection: sqlight.Connection) -> Result(Nil, Error) {
  transaction(connection, fn() {
    use found <- result.try(number(connection, "PRAGMA application_id"))
    use version <- result.try(number(connection, "PRAGMA user_version"))

    // Dispatch on a current record, an empty file, or a file that is neither.
    case found, version {
      id, 1 if id == application_id -> Ok(Nil)
      0, 0 -> {
        use tables <- result.try(number(connection, "PRAGMA schema_version"))

        // A blank file has schema version zero, and a file with tables is some
        // other database.
        case tables {
          0 -> create_schema(connection)
          _ -> Error(Unsupported)
        }
      }
      _, _ -> Error(Unsupported)
    }
  })
}

/// Creates the record's tables and stamps the file with its identity.
fn create_schema(connection: sqlight.Connection) -> Result(Nil, Error) {
  use Nil <- result.try(execute(connection, project_files_schema.schema))
  execute(
    connection,
    "PRAGMA application_id = "
      <> int.to_string(application_id)
      <> "; PRAGMA user_version = "
      <> int.to_string(schema_version),
  )
}

// Generated queries return a statement, its parameters and a row decoder. These
// bind only strings and integers; any other parameter would mean the generator
// changed, so it is refused and not guessed at.
/// Encodes a query parameter value into its sqlight representation.
fn parameter(param: dev.Param) -> Result(sqlight.Value, Error) {
  case param {
    dev.ParamInt(value) -> Ok(sqlight.int(value))
    dev.ParamString(value) -> Ok(sqlight.text(value))
    dev.ParamNullable(Some(inner)) -> parameter(inner)
    dev.ParamNullable(None)
    | dev.ParamFloat(_)
    | dev.ParamBool(_)
    | dev.ParamBitArray(_)
    | dev.ParamTimestamp(_)
    | dev.ParamDate(_)
    | dev.ParamList(_)
    | dev.ParamDynamic(_) -> Error(Invalid("unsupported generated parameter"))
  }
}

/// Executes a generated query and decodes its rows.
fn rows(
  connection: sqlight.Connection,
  generated: #(String, List(dev.Param), decode.Decoder(a)),
) -> Result(List(a), Error) {
  let #(text, params, decoder) = generated
  use arguments <- result.try(list.try_map(params, parameter))
  sqlight.query(text, on: connection, with: arguments, expecting: decoder)
  |> result.map_error(sql_error)
}

/// Executes a generated statement and discards any rows.
fn statement(
  connection: sqlight.Connection,
  generated: #(String, List(dev.Param)),
) -> Result(Nil, Error) {
  let #(text, params) = generated
  rows(connection, #(text, params, decode.success(Nil)))
  |> result.replace(Nil)
}

/// Reads one integer from a pragma query.
fn number(connection: sqlight.Connection, text: String) -> Result(Int, Error) {
  use values <- result.try(
    sqlight.query(
      text,
      on: connection,
      with: [],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(sql_error),
  )

  // Exactly one value is expected from a pragma.
  case values {
    [value] -> Ok(value)
    [] | [_, _, ..] -> Error(MalformedRow("expected one metadata row"))
  }
}

// Every write runs in `BEGIN IMMEDIATE`, which takes the database's write lock
// before the first read. The checks that guard a write therefore see the state
// the write will land on, and a failure rolls back so a refused call leaves no
// row behind.
/// Runs an action in an immediate transaction, committing on success and rolling
/// back on failure.
fn transaction(
  connection: sqlight.Connection,
  run: fn() -> Result(a, Error),
) -> Result(a, Error) {
  use Nil <- result.try(execute(connection, "BEGIN IMMEDIATE"))
  let outcome =
    run()
    |> result.try(fn(value) {
      execute(connection, "COMMIT") |> result.replace(value)
    })

  // Commit on success or roll back on failure.
  case outcome {
    Ok(value) -> Ok(value)
    Error(error) -> {
      let _rolled_back = execute(connection, "ROLLBACK")
      Error(error)
    }
  }
}

/// Executes a statement with no parameters.
fn execute(connection: sqlight.Connection, text: String) -> Result(Nil, Error) {
  sqlight.exec(text, on: connection) |> result.map_error(sql_error)
}

/// Wraps a SQLite failure.
fn sql_error(error: sqlight.Error) -> Error {
  Database(string.inspect(error))
}
