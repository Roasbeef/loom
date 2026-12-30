//// The daemon's record of the tool calls its sessions make, for one reader outside
//// the daemon (protocol-change/161).
////
//// A program that watches what agents do needs every call, from every session,
//// and it needs them after a restart of either side. The conversations hold the
//// calls too, but one file per session, under names a watcher would have to be
//// invited to one at a time, and a session can be deleted. So the daemon writes
//// each call here as well, and this file is a queue: a record stays until the
//// reader says it has it.
////
//// ## What may be relied on
////
//// - Records are numbered from 1 with no gap, and a number is never given twice,
////   also after the record is gone. So a reader that gets 7 after 5 knows that it
////   lost one, and nothing else has to tell it.
//// - The file has a random name of its own. A file made anew has another, so a
////   reader never takes a new record 5 for the old one it already has.
//// - `append` returns only after the record is on the disk. The caller lets the
////   tool run after that and not before.
//// - The file is bounded. When the reader is away for so long that it is full, the
////   oldest records go, and the gap shows it.
////
//// What a record says is the caller's. This module checks only that it is one JSON
//// document. It has no process, and one actor owns the connection.
////
//// ## Flow
////
//// `open` → `append` → `read` → `confirm`
////
//// 1. `open` opens the file, or makes it under the name the caller drew.
//// 2. `append` drops what no longer fits through `make_room` and adds a record.
//// 3. `read` gives the records after a number, a page at a time.
//// 4. `confirm` drops the records the reader has.

import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import json_codec
import parrot/dev
import sqlight
import storage/call_journal_schema
import storage/sql
import storage/sqlite_policy

/// An open journal, owned by one actor.
pub opaque type Journal {
  Journal(connection: sqlight.Connection)
}

/// Where the journal stands.
pub type Head {
  Head(
    /// The random name the file was given when it was made.
    feed: String,
    /// The number of the newest record ever written, or 0.
    last_seq: Int,
    /// The bytes of the records that are still here.
    held_bytes: Int,
  )
}

/// One record as it was written.
pub type Record {
  Record(
    /// Its number.
    seq: Int,
    /// The system time the caller gave.
    at_ms: Int,
    /// The caller's own encoding, one JSON document.
    record_json: String,
  )
}

/// Some of the journal, oldest first.
pub type Page {
  Page(records: List(Record), rest: Rest)
}

/// Whether the journal goes on after a page.
pub type Rest {
  /// It does.
  More

  /// The page was the end of it.
  End
}

/// Everything that can stop a call.
pub type Error {
  /// The file is not a call journal, or is one this build does not know how to
  /// read. Nothing was changed.
  Unsupported

  /// The caller's input broke the rule the reason names, and nothing was written.
  Invalid(reason: String)

  /// A stored row broke its grammar.
  MalformedRow(reason: String)

  /// SQLite could not complete the operation.
  Database(reason: String)
}

/// The most bytes one record holds.
pub const record_limit = 65_536

/// The most records one page holds.
pub const page_limit = 200

// The four letters "CJNL" read as a number, so another database opened in this
// one's place is refused.
const application_id = 1_128_943_180

const schema_version = 1

// How many of the oldest records are looked at in one step of making room.
const room_step = 100

/// Opens the journal at `path`. When there is none it is made, under the name
/// `feed`, which the caller drew at random. A journal that is there keeps its own.
///
/// A file that is something else, or has a newer version than this build knows, is
/// `Unsupported` and is left unchanged. The parent directory must exist and be
/// private to the daemon.
///
/// ## Examples
///
/// ```gleam
/// // call_journal.open(state_root <> "/tool-calls.db", feed: "9f86d081884c7d65")
/// ```
pub fn open(path: String, feed feed: String) -> Result(Journal, Error) {
  use Nil <- result.try(
    sqlite_policy.refusing_unopenable_path(path)
    |> result.map_error(Database),
  )
  use connection <- result.try(
    sqlight.open(path) |> result.map_error(sql_error),
  )

  // A file that cannot be initialized is closed before the failure is returned.
  case initialize(connection, feed) {
    Ok(Nil) -> Ok(Journal(connection))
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
/// // call_journal.close(journal)
/// ```
pub fn close(journal: Journal) -> Result(Nil, Error) {
  sqlight.close(journal.connection) |> result.map_error(sql_error)
}

/// The journal's name, its newest number and what it holds.
///
/// ## Examples
///
/// ```gleam
/// // call_journal.head(journal) == Ok(call_journal.Head("9f86…", 0, 0))
/// ```
pub fn head(journal: Journal) -> Result(Head, Error) {
  use found <- result.try(rows(journal.connection, sql.call_journal_head()))

  // The row is made with the table and is never removed.
  case found {
    [row] ->
      Ok(Head(
        feed: row.feed,
        last_seq: row.last_seq,
        held_bytes: row.held_bytes,
      ))
    [] | [_, _, ..] -> Error(MalformedRow("expected one journal row"))
  }
}

/// Adds a record and returns its number. When this returns `Ok` it is on the disk.
///
/// The records together hold at most `most_bytes`. If this one does not fit, the
/// oldest go, in the same transaction. They are records nobody has read, so the
/// caller should say so when it happens often.
///
/// ## Examples
///
/// ```gleam
/// // call_journal.append(journal, "{\"kind\":\"started\"}", 1_700_000_000_000, 268_435_456)
/// ```
pub fn append(
  journal: Journal,
  record_json: String,
  at_ms: Int,
  most_bytes most_bytes: Int,
) -> Result(Int, Error) {
  let size = string.byte_size(record_json)
  use Nil <- result.try(valid(record_json, size, at_ms))

  transaction(journal.connection, fn() {
    use head <- result.try(head(journal))
    use held <- result.try(make_room(
      journal,
      head.held_bytes,
      most_bytes - size,
    ))
    let seq = head.last_seq + 1

    use Nil <- result.try(statement(
      journal.connection,
      sql.call_journal_insert(seq, at_ms, size, record_json),
    ))
    use Nil <- result.map(statement(
      journal.connection,
      sql.call_journal_advance(seq, held + size),
    ))
    seq
  })
}

/// Checks a record before anything is written.
fn valid(record_json: String, size: Int, at_ms: Int) -> Result(Nil, Error) {
  use <- bool.guard(
    when: size > record_limit,
    return: Error(Invalid("a record is too long")),
  )
  use <- bool.guard(
    when: at_ms < 0,
    return: Error(Invalid("a time is Unix milliseconds of zero or more")),
  )

  json_codec.parse(record_json)
  |> result.replace(Nil)
  |> result.replace_error(Invalid("a record is one JSON document"))
}

/// Drops the oldest records until what is left holds at most `room` bytes, and
/// returns what it holds.
fn make_room(journal: Journal, held: Int, room: Int) -> Result(Int, Error) {
  use <- bool.guard(when: held <= room, return: Ok(held))
  use oldest <- result.try(rows(
    journal.connection,
    sql.call_journal_oldest(room_step),
  ))

  // Count off the oldest until the rest fits. If this step's are not enough, all
  // of them go and the next step takes over.
  let #(through, left) =
    list.fold(oldest, #(0, held), fn(so_far, row) {
      case so_far.1 <= room {
        True -> so_far
        False -> #(row.seq, so_far.1 - row.size)
      }
    })

  // With no record left there is nothing more to drop.
  case oldest {
    [] -> Ok(0)
    [_, ..] -> {
      use _gone <- result.try(rows(
        journal.connection,
        sql.call_journal_forget(through),
      ))
      make_room(journal, left, room)
    }
  }
}

/// The records after number `after`, oldest first, holding at most `most_bytes`
/// together. One that is larger than that by itself is a page of its own, or the
/// reader could never get past it.
///
/// ## Examples
///
/// ```gleam
/// // call_journal.read(journal, after: 0, most_bytes: 48_000)
/// ```
pub fn read(
  journal: Journal,
  after after: Int,
  most_bytes most_bytes: Int,
) -> Result(Page, Error) {
  use found <- result.map(rows(
    journal.connection,
    sql.call_journal_after(after, page_limit + 1),
  ))
  let page = fitting(found, most_bytes, 0, [])

  // One row more than a page is asked for, so a full page knows whether it was the
  // last.
  let rest = case list.drop(found, list.length(page)) {
    [] -> End
    [_, ..] -> More
  }

  Page(records: page, rest:)
}

/// Takes rows while they fit, always taking the first.
fn fitting(
  found: List(sql.CallJournalAfter),
  most_bytes: Int,
  used: Int,
  taken: List(Record),
) -> List(Record) {
  // The first is taken whatever its size, or a large record would stop the reader
  // for good.
  case found, taken {
    [], _ -> list.reverse(taken)
    [row, ..], [_, ..] if used + row.size > most_bytes -> list.reverse(taken)
    [row, ..rest], _ -> {
      let record =
        Record(seq: row.seq, at_ms: row.at_ms, record_json: row.record)
      fitting(rest, most_bytes, used + row.size, [record, ..taken])
    }
  }
}

/// Drops every record up to number `through`, which the reader has.
///
/// ## Examples
///
/// ```gleam
/// // call_journal.confirm(journal, 42)
/// ```
pub fn confirm(journal: Journal, through: Int) -> Result(Nil, Error) {
  transaction(journal.connection, fn() {
    use head <- result.try(head(journal))
    use gone <- result.try(rows(
      journal.connection,
      sql.call_journal_forget(through),
    ))
    let freed = list.fold(gone, 0, fn(sum, row) { sum + row.size })

    // A reader that asks and finds nothing new confirms the same number again, and
    // that writes nothing.
    case gone {
      [] -> Ok(Nil)
      [_, ..] ->
        statement(
          journal.connection,
          sql.call_journal_advance(head.last_seq, head.held_bytes - freed),
        )
    }
  })
}

// --- the file ----------------------------------------------------------------

// The schema is checked inside the transaction that may create it, and the journal
// mode is set after that, so an unrelated file is refused before anything in it can
// change.
/// Applies the connection policy and verifies or creates the schema.
fn initialize(
  connection: sqlight.Connection,
  feed: String,
) -> Result(Nil, Error) {
  let options = sqlite_policy.defaults()
  use Nil <- result.try(
    sqlite_policy.configure_connection(connection, options)
    |> result.map_error(sql_error),
  )

  // A tool runs because its record is on the disk, so the record must be there
  // after a power cut as well.
  use Nil <- result.try(execute(connection, "PRAGMA synchronous = FULL"))
  use Nil <- result.try(initialize_schema(connection, feed))
  sqlite_policy.configure_database(connection, options)
  |> result.map_error(sql_error)
}

/// Creates the tables of an empty file, accepts a current journal, and refuses
/// anything else.
fn initialize_schema(
  connection: sqlight.Connection,
  feed: String,
) -> Result(Nil, Error) {
  transaction(connection, fn() {
    use found <- result.try(number(connection, "PRAGMA application_id"))
    use version <- result.try(number(connection, "PRAGMA user_version"))
    use tables <- result.try(number(connection, "PRAGMA schema_version"))

    // A blank file has schema version zero, and one with tables and no name of ours
    // is some other database.
    case found, version, tables {
      0, 0, 0 -> create_schema(connection, feed)
      id, 1, _ if id == application_id -> Ok(Nil)
      _, _, _ -> Error(Unsupported)
    }
  })
}

/// Creates the tables, names the journal and stamps the file with its identity.
fn create_schema(
  connection: sqlight.Connection,
  feed: String,
) -> Result(Nil, Error) {
  use Nil <- result.try(execute(connection, call_journal_schema.schema))
  use Nil <- result.try(statement(connection, sql.call_journal_begin(feed)))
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
