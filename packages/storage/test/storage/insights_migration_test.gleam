//// Catalogue version 25 (protocol-change/135, section 5): a migrated
//// catalogue matches a fresh one, a migration that stops part-way leaves the
//// previous version intact, the data a version 24 file held survives, and a
//// build that does not know version 25 refuses the file.
////
//// A real crash cannot be scheduled from a test. The migration is one
//// `BEGIN IMMEDIATE` transaction that creates the three tables and then sets
//// `user_version`, so the files a crash can leave are the ones before the
//// commit, which are version 24 files. `an_interrupted_migration_leaves_version_24`
//// copies the database and its write-ahead log while that transaction is open
//// at each statement, and opens each copy as a restarted daemon would.
//// `a_step_that_fails_leaves_version_24` makes each step fail instead, which
//// is the path that rolls back without a crash.

import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import simplifile
import sqlight
import storage/access
import storage/catalogue
import storage/catalogue_insights_schema
import storage/insights
import support/insight_fixtures as fx

const insight_tables = [
  "catalogue_insight_caught_up", "catalogue_insight_copies",
  "catalogue_insight_marks",
]

fn raw(path: String, text: String) -> Result(Nil, sqlight.Error) {
  use connection <- result.try(sqlight.open(path))
  let outcome = sqlight.exec(text, on: connection)
  let _closed = sqlight.close(connection)
  outcome
}

fn user_version(path: String) -> Int {
  let assert Ok(connection) = sqlight.open(path) as "the file opens"
  let assert Ok([version]) =
    sqlight.query(
      "PRAGMA user_version",
      on: connection,
      with: [],
      expecting: decode.at([0], decode.int),
    )
  let assert Ok(Nil) = sqlight.close(connection)
  version
}

fn schema_of(path: String) -> List(#(String, String, String)) {
  let assert Ok(connection) = sqlight.open(path) as "the file opens"
  let assert Ok(rows) =
    sqlight.query(
      "SELECT type, name, COALESCE(sql, '') FROM sqlite_master ORDER BY type, name",
      on: connection,
      with: [],
      expecting: {
        use kind <- decode.field(0, decode.string)
        use name <- decode.field(1, decode.string)
        use sql <- decode.field(2, decode.string)
        decode.success(#(kind, name, sql))
      },
    )
  let assert Ok(Nil) = sqlight.close(connection)
  rows
}

fn tables_present(path: String) -> List(String) {
  schema_of(path)
  |> list.filter_map(fn(row) {
    case row.0 == "table" && list.contains(insight_tables, row.1) {
      True -> Ok(row.1)
      False -> Error(Nil)
    }
  })
}

/// A catalogue with sessions, an owner, a member with a grant, a rename and an
/// attention row, closed and reduced to a version 24 file.
fn version_24(name: String) -> #(String, List(catalogue.Registration)) {
  let path = fx.path(name)
  let #(store, records) = fx.open_with_sessions(path, 2, 5000)
  let assert [first, second] = records
  let reader = fx.principal(store, "alice")
  let assert Ok(Nil) = access.grant(store, reader.id, first.id, access.Operator)
  let assert Ok(_) = catalogue.rename(store, second.id, "kept name")
  let assert Ok(Nil) =
    catalogue.record_attention(
      store,
      first.id,
      catalogue.AttentionSummary(2, 1, 0, Some(77), 88),
    )
  assert catalogue.close(store) == Ok(Nil)
  let assert Ok(Nil) =
    raw(
      path,
      "DROP TABLE catalogue_insight_marks; DROP TABLE catalogue_insight_caught_up; DROP TABLE catalogue_insight_copies; PRAGMA user_version=24",
    )
    as "the fixture is reduced to version 24"
  #(path, records)
}

pub fn a_migrated_catalogue_has_exactly_the_schema_a_fresh_one_has_test() {
  let fresh = fx.path("migration-fresh")
  let assert Ok(store) = catalogue.open(fresh)
  assert catalogue.close(store) == Ok(Nil)

  let #(old, _) = version_24("migration-old")
  assert tables_present(old) == []
  let assert Ok(migrated) = catalogue.open(old)
  assert catalogue.close(migrated) == Ok(Nil)

  assert user_version(old) == 25
  assert user_version(fresh) == 25
  assert schema_of(old) == schema_of(fresh)
  assert tables_present(fresh) == insight_tables
}

pub fn the_data_a_version_24_file_held_survives_test() {
  let #(path, records) = version_24("migration-data")
  let assert [first, second] = records
  let assert Ok(store) = catalogue.open(path)

  assert catalogue.get(store, first.id) |> result.map(fn(row) { row.id })
    == Ok(first.id)
  assert catalogue.get(store, second.id) |> result.map(fn(row) { row.name })
    == Ok("kept name")
  assert catalogue.attention(store, first.id)
    == Ok(Some(catalogue.AttentionSummary(2, 1, 0, Some(77), 88)))
  assert access.authorization(store, "alice", first.id)
    == Ok(access.Participant(access.Operator))
  assert access.authorization(store, "alice", second.id)
    == Error(catalogue.Missing)

  // The new tables are there and empty, and a copy can be written at once.
  let owner = fx.owner(store)
  assert insights.read_view(store, fx.held(store, owner, first.id)) == Ok(None)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_step_that_fails_leaves_version_24_test() {
  // The three statements of the migration, in order. Creating one of them
  // ahead of time makes the migration fail when it reaches that statement.
  let statements = migration_statements()
  assert list.length(statements) == 3

  list.index_map(statements, fn(statement, index) {
    let #(path, _) = version_24("migration-fail-" <> int.to_string(index))
    let assert Ok(Nil) = raw(path, statement) as "one table exists early"
    let before = schema_of(path)

    let assert Error(catalogue.Database(_)) = catalogue.open(path)
      as "the migration fails at the statement that already exists"

    // The failed open rolled back every earlier statement and left the version
    // alone, so the file is what it was.
    assert user_version(path) == 24
    assert schema_of(path) == before
    assert list.length(tables_present(path)) == 1

    // Once the obstruction is gone, the same file migrates.
    let assert Ok(Nil) = raw(path, drop_all())
    let assert Ok(store) = catalogue.open(path)
    assert catalogue.close(store) == Ok(Nil)
    assert user_version(path) == 25
  })
  |> list.length
  |> fn(n) {
    assert n == 3
  }
}

pub fn an_interrupted_migration_leaves_version_24_test() {
  let statements = migration_statements()

  // Stop after zero, one, two and three statements, and after the version
  // pragma, with the transaction still open, and take the files as they lie.
  let steps = list.append(statements, ["PRAGMA user_version=25"])
  list.index_map([0, 1, 2, 3, 4], fn(stop, _) {
    let #(path, records) = version_24("migration-crash-" <> int.to_string(stop))
    let assert [first, ..] = records
    let applied = list.take(steps, stop)

    let assert Ok(connection) = sqlight.open(path)
    let assert Ok(Nil) = sqlight.exec("BEGIN IMMEDIATE", on: connection)
    list.each(applied, fn(statement) {
      let assert Ok(Nil) = sqlight.exec(statement, on: connection)
    })
    let crashed = fx.path("migration-crashed-" <> int.to_string(stop))
    copy_database(path, crashed)
    let assert Ok(Nil) = sqlight.exec("ROLLBACK", on: connection)
    let assert Ok(Nil) = sqlight.close(connection)

    // The restarted daemon opens the copy: it is version 24 and migrates, with
    // its sessions in place.
    let assert Ok(store) = catalogue.open(crashed)
    assert catalogue.get(store, first.id) |> result.map(fn(row) { row.id })
      == Ok(first.id)
    assert catalogue.close(store) == Ok(Nil)
    assert user_version(crashed) == 25
    assert tables_present(crashed) == insight_tables
  })
  |> list.length
  |> fn(n) {
    assert n == 5
  }
}

pub fn a_build_that_does_not_know_version_26_refuses_it_and_writes_nothing_test() {
  let path = fx.path("migration-newer")
  let #(store, _) = fx.open_with_sessions(path, 1, 6000)
  assert catalogue.close(store) == Ok(Nil)
  let assert Ok(Nil) = raw(path, "PRAGMA user_version=26")
  let before = schema_of(path)

  assert catalogue.open(path) == Error(catalogue.Unsupported)
  assert user_version(path) == 26
  assert schema_of(path) == before
}

pub fn the_embedded_schema_is_the_three_tables_test() {
  let assert Ok(source) = simplifile.read("sql/catalogue_insights.sql")
  assert catalogue_insights_schema.schema == source
  assert list.length(migration_statements()) == 3
  assert list.map(migration_statements(), table_name)
    == insight_tables_in_file_order()
}

fn insight_tables_in_file_order() -> List(String) {
  [
    "catalogue_insight_copies",
    "catalogue_insight_caught_up",
    "catalogue_insight_marks",
  ]
}

fn table_name(statement: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(statement, "CREATE TABLE ")
  let assert Ok(#(name, _)) = string.split_once(rest, "(")
  name
}

fn migration_statements() -> List(String) {
  catalogue_insights_schema.schema
  |> string.split(";")
  |> list.filter(fn(chunk) { string.contains(chunk, "CREATE TABLE") })
  |> list.map(fn(chunk) { string.trim(chunk) })
}

fn drop_all() -> String {
  "DROP TABLE IF EXISTS catalogue_insight_marks; DROP TABLE IF EXISTS catalogue_insight_caught_up; DROP TABLE IF EXISTS catalogue_insight_copies"
}

fn copy_database(from: String, to: String) -> Nil {
  list.each(["", "-wal", "-shm"], fn(suffix) {
    case simplifile.is_file(from <> suffix) {
      Ok(True) -> {
        let assert Ok(Nil) = simplifile.copy_file(from <> suffix, to <> suffix)
        Nil
      }
      Ok(False) | Error(_) -> Nil
    }
  })
}
