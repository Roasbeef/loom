//// Catalogue version 25 (protocol-change/135, section 5): a migrated
//// catalogue matches a fresh one, a migration that fails at a step leaves the
//// previous version intact, the data a version 24 file held survives, and a
//// build that does not know the next version refuses the file.
////
//// A real crash cannot be scheduled from a test. The migration is one
//// `BEGIN IMMEDIATE` transaction that creates the three tables and then sets
//// `user_version`, so the only files a crash can leave are version 24 files.
//// `a_step_that_fails_leaves_version_24` makes each statement fail in turn,
//// which is the path that rolls the transaction back. The embedded text of the
//// schema is checked against its file in `catalogue_test`.

import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import sqlight
import storage/access
import storage/catalogue
import storage/catalogue_insights_schema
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
      "DROP TABLE catalogue_project_sessions; DROP TABLE catalogue_project_details; DROP TABLE catalogue_insight_marks; DROP TABLE catalogue_insight_caught_up; DROP TABLE catalogue_insight_copies; PRAGMA user_version=24",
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

  assert user_version(old) == catalogue.current_version
  assert user_version(fresh) == catalogue.current_version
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

  // The new tables are there and empty.
  let owner = fx.owner(store)
  assert fx.view(store, fx.held(store, owner, first.id)) == Ok(option.None)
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
    assert user_version(path) == catalogue.current_version
  })
  |> list.length
  |> fn(n) {
    assert n == 3
  }
}

pub fn a_build_that_does_not_know_the_next_version_refuses_it_and_writes_nothing_test() {
  let path = fx.path("migration-newer")
  let #(store, _) = fx.open_with_sessions(path, 1, 6000)
  assert catalogue.close(store) == Ok(Nil)
  let next = catalogue.current_version + 1
  let assert Ok(Nil) = raw(path, "PRAGMA user_version=" <> int.to_string(next))
  let before = schema_of(path)

  assert catalogue.open(path) == Error(catalogue.Unsupported)
  assert user_version(path) == next
  assert schema_of(path) == before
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
