//// The SQLite backend: one database file per session.
////
//// The file is the session — corruption is confined to one session and
//// deletion is unlinking a file. The schema follows the implementation
//// spec WP-B (which transcribes pi §1.7): write-once `entries` and
//// `usage_ledger` rows, mutable `registers`, the private segmented
//// branch index (`branch_entries` + `branch_meta`, pi §2.6), a
//// single-row `session` catalog, and the `writer_lease` table.
////
//// Non-negotiables enforced here:
////
//// - **Every write transaction opens with `BEGIN IMMEDIATE`.** Allocating the
////   seq range reads `session.next_seq` before writing it, so every
////   commit reads before it writes; a deferred `BEGIN` could take a read
////   snapshot it cannot upgrade, and `busy_timeout` cannot rescue that.
//// - **The writer lease enforces the single-writer rule.** WAL happily
////   lets two processes alternate writes to one file; the lease is what
////   makes "one process owns one session" enforced rather than assumed.
////   `open` acquires expiring fenced ownership and may steal an expired
////   lease (with a bumped fence); every commit renews the lease and a
////   commit whose `(owner_id, fence)` pair no longer matches fails with
////   `Faulted` and applies nothing; `close` deletes only its own pair,
////   so a stale owner cannot release its replacement.
//// - **Branch reads never fall back to a table scan or parent walk.**
////   `scan_branch` drives from `branch_entries` via a `CROSS JOIN`
////   (forcing the join order) and pages segment windows;
////   `scan_branch_plan` exposes the `EXPLAIN QUERY PLAN` output so the
////   conformance suite can fail on any temp-sort or entries-scan
////   regression.
////
//// Like the Memory backend, the handle is an actor: all operations
//// serialize through one mailbox ("one writer, one queue"), and the
//// injected clock is threaded through it. The esqlite connection is only
//// ever used from the actor process after `open` returns.
//// Bounded client metadata capture uses one short `BEGIN DEFERRED` read
//// transaction; immutable continuation and byte fragments retain no transaction.
////
//// ## Flow
////
//// `open` → `initialize` → `start_actor` → `handle_message` → `handle_open` → `do_commit` / `do_scan_branch`
////
//// 1. `open` (or `open_with_migrations`) opens the file and hands it to
////    `initialize`, which refuses before it writes.
//// 2. `initialize` sets the busy timeout, then inside one `BEGIN IMMEDIATE`
////    transaction `admit` checks the version and claims the lease through
////    `claim_lease`; only then do `migrate` and `set_wal_journal` run.
//// 3. `start_actor` spawns the actor that owns the connection, and every
////    later call arrives as a `Message` in its mailbox.
//// 4. `handle_message` routes by connection phase: a sealed handle answers
////    through `handle_closed`, an open one through `handle_open`.
//// 5. A commit runs `do_commit`: renew the lease, check every expectation
////    against pre-transaction state, `apply_write` each write, then commit.
//// 6. Reads go through `do_scan_entries`, `do_scan_usage` and
////    `do_scan_branch`, which drives from the branch index.
//// 7. `Close` releases the lease with `release_lease` and seals the phase.

import core/clock.{type Clock}
import core/codec
import core/corruption.{type CorruptionReport}
import core/entry.{
  type Entry, type UsageRow, BranchSummaryEntry, CompactionEntry, CustomEntry,
  MessageEntry, UsageRow,
}
import core/ids.{type EntryId, type Seq}
import core/json.{type JsonValue}
import core/message.{type Usage}
import core/register.{type RegisterNs}
import core/tx.{
  type CommitError, type CommitResult, type SeqExpectation, type Tx,
  CommitResult, Corruption, DeleteRegister, Expect, Faulted, InsertEntry,
  InsertUsage, LeaseLost, SetRegister, StaleExpectation,
}
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/uri
import json_codec
import simplifile
import sqlight.{type Connection}
import storage/internal/branch
import storage/internal/register_cache
import storage/internal/register_query
import storage/internal/snapshot_call
import storage/internal/snapshot_sqlite
import storage/session_schema
import storage/snapshot
import storage/sqlite_policy
import storage/storage.{
  type BranchScan, type EntryHead, type EntryScan, type Register, type ScanOrder,
  type SessionStats, type Storage, type StorageError, type UsageScan,
  BackendFault, CorruptRow, EntryHead, HandleClosed, NewestFirst, OldestFirst,
  Register, SessionStats, Storage, UnknownEntry,
}

/// How to open a session file. Built with `config` and the setters below.
///
/// Constructor invariants: `path` is the session's database file (created
/// if absent; parent directory must exist); `owner` uniquely identifies
/// this writer for the lease (the runtime mints one per process);
/// `lease_ttl_ms` and `busy_timeout_ms` are positive milliseconds.
pub type Config {
  Config(
    /// The session database file, one per session.
    path: String,
    /// This writer's lease identity. Must differ between processes that
    /// could contend for the same file.
    owner: String,
    /// How long an acquired or renewed lease lasts before another opener
    /// may steal it.
    lease_ttl_ms: Int,
    /// `PRAGMA busy_timeout` for cross-process lock contention.
    busy_timeout_ms: Int,
  )
}

/// Messages understood by the SQLite storage actor. Opaque: callers go
/// through the `Storage` interface or this module's helpers.
pub opaque type Message {
  /// Commit a transaction.
  Commit(tx: Tx, reply: Subject(Result(CommitResult, CommitError)))

  /// Batch entry fetch.
  GetEntries(
    ids: List(EntryId),
    reply: Subject(Result(Dict(EntryId, Entry), StorageError)),
  )

  /// Read one register cell.
  GetRegister(
    ns: RegisterNs,
    key: String,
    reply: Subject(Result(Option(Register), StorageError)),
  )

  /// Read selected register cells in one actor turn.
  GetRegisters(
    ns: RegisterNs,
    keys: List(String),
    reply: Subject(Result(Dict(String, Register), StorageError)),
  )

  /// List a namespace's cells.
  ListRegisters(
    ns: RegisterNs,
    key_prefix: Option(String),
    reply: Subject(Result(List(#(String, Register)), StorageError)),
  )

  /// Branch query.
  ScanBranch(q: BranchScan, reply: Subject(Result(List(Entry), StorageError)))

  /// Entry inventory scan.
  ScanEntries(q: EntryScan, reply: Subject(Result(List(Entry), StorageError)))

  /// Entry inventory scan, projected to heads.
  ScanEntryHeads(
    q: EntryScan,
    reply: Subject(Result(List(EntryHead), StorageError)),
  )

  /// The query plan of an entry-heads scan, for the conformance assertions.
  ScanEntryHeadsPlan(
    q: EntryScan,
    reply: Subject(Result(List(String), StorageError)),
  )

  /// Ledger read.
  ScanUsage(q: UsageScan, reply: Subject(Result(List(UsageRow), StorageError)))

  /// Stats projection read.
  Stats(reply: Subject(Result(SessionStats, StorageError)))

  /// Capture one bounded metadata cut without a network-owned transaction.
  SnapshotCapture(
    plan: snapshot.Plan,
    reply: Subject(Result(snapshot.Cut, snapshot.Error)),
  )

  /// Read immutable descriptors below the caller's fixed high-water.
  SnapshotPage(
    after: Int,
    before: Int,
    limit: Int,
    reply: Subject(Result(List(snapshot.Descriptor), snapshot.Error)),
  )

  /// Walk one entry's ancestry below the caller's fixed high-water.
  SnapshotLineage(
    from: ids.EntryId,
    before: Int,
    limit: Int,
    reply: Subject(Result(List(snapshot.Descriptor), snapshot.Error)),
  )

  /// Slice one immutable record before returning bytes to the gateway.
  SnapshotFragment(
    descriptor: snapshot.Descriptor,
    offset: Int,
    reply: Subject(Result(BitArray, snapshot.Error)),
  )

  /// Renew the writer lease without committing anything.
  RenewLease(reply: Subject(Result(Nil, StorageError)))

  /// Project the session's canonical identity into the catalog row.
  RecordIdentity(
    session_id: String,
    parent_session_id: Option(String),
    reply: Subject(Result(Nil, StorageError)),
  )

  /// Read the query plan of the branch segment query for one scan order.
  ScanBranchPlan(
    order: ScanOrder,
    reply: Subject(Result(List(String), StorageError)),
  )

  /// Read the branch-index segment metadata.
  Segments(reply: Subject(Result(List(Segment), StorageError)))

  /// Seal the handle: release the lease, close the file. Idempotent.
  Close(reply: Subject(Result(Nil, StorageError)))

  /// Retire the actor only after its connection closed successfully.
  Retire(reply: Subject(Result(Nil, StorageError)))
}

type ActorState {
  ActorState(
    conn: Connection,
    clock: Clock,
    owner: String,
    fence: Int,
    lease_ttl_ms: Int,
    phase: ConnectionPhase,
    registers: register_cache.Cache,
  )
}

// A sealed connection retains its first close result. In particular, a
// failed lease deletion cannot become successful merely by closing twice.
type ConnectionPhase {
  OpenConnection
  ClosedConnection(outcome: Result(Nil, StorageError))
}

/// A config with defaults: 30 s lease, 5 s busy timeout.
///
/// ## Examples
///
/// ```gleam
/// let config = sqlite.config(path: "/tmp/session.db", owner: "writer-1")
/// ```
///
pub fn config(path path: String, owner owner: String) -> Config {
  Config(
    path:,
    owner:,
    lease_ttl_ms: 30_000,
    busy_timeout_ms: sqlite_policy.defaults().busy_timeout_ms,
  )
}

/// Sets the lease time-to-live in milliseconds.
///
/// ## Examples
///
/// ```gleam
/// let config = sqlite.config(path:, owner:) |> sqlite.lease_ttl(1000)
/// ```
///
pub fn lease_ttl(config: Config, ms: Int) -> Config {
  Config(..config, lease_ttl_ms: ms)
}

/// Sets the SQLite busy timeout in milliseconds.
///
/// ## Examples
///
/// ```gleam
/// let config = sqlite.config(path:, owner:) |> sqlite.busy_timeout(100)
/// ```
///
pub fn busy_timeout(config: Config, ms: Int) -> Config {
  Config(..config, busy_timeout_ms: ms)
}

/// Why `open` refused or failed.
pub type OpenError {
  /// SQLite refused the admission write lock before any writer lease was read
  /// or claimed. A bounded foreground caller may retry this fresh open.
  AdmissionBusy

  /// Another writer holds an unexpired lease on this session file. Retry
  /// after it expires, or shut the other writer down.
  LeaseHeld(owner: String, expires_at_ms: Int)

  /// The file's catalog failed a total decode, or the file is not a Loom
  /// session at all.
  CorruptSession(report: CorruptionReport)

  /// The stored `storage_version` cannot be opened by this build:
  /// `found > supported` means the file was written by a newer Loom
  /// (refuse rather than misread it); `found < supported` means an older
  /// file for which the caller's migration chain has no step (see
  /// `open_with_migrations`).
  UnsupportedVersion(found: Int, supported: Int)

  /// The database could not be opened or initialized.
  OpenFailed(reason: String)
}

/// One migrate-on-open step: `statements` upgrade a session file from
/// `from_version` to `from_version + 1`.
///
/// Constructor invariants: `statements` is a semicolon-separated SQL batch
/// executed inside one transaction together with the version bump; a step
/// advances exactly one version. Steps run after the current schema's
/// `CREATE ... IF NOT EXISTS` DDL has been applied, so they mostly alter
/// or backfill. The chain owner (the session layer, WP-C) keeps steps
/// ordered and contiguous.
pub type Migration {
  Migration(from_version: Int, statements: String)
}

/// A branch-index segment's metadata, for diagnostics and conformance
/// assertions. Mirrors one `branch_meta` row.
///
/// Constructor invariants: `tip_seq` is the seq of `tip_entry_id`; `base`,
/// when present, names the segment whose logical range through `base.1`
/// this segment extends.
pub type Segment {
  Segment(
    branch_id: String,
    tip_entry_id: String,
    tip_seq: Int,
    base: Option(#(String, Int)),
  )
}

// Failures inside a transaction, mapped to `CommitError` or
// `StorageError` at the boundary.
type Fail {
  FailSql(error: sqlight.Error)
  FailCorrupt(report: CorruptionReport)
  FailStale(failed: SeqExpectation)
  FailLease(held_by: Option(String))
  FailUnknownEntry(id: EntryId)
}

const page_size = 256

/// The current schema version written to fresh session files.
pub const storage_version = 1

// --- open ----------------------------------------------------------------

/// Opens (creating if absent) the session file, initializes or verifies
/// the schema, acquires the writer lease — stealing an expired one with a
/// bumped fence, refusing an unexpired one with `LeaseHeld` — and returns
/// the uniform `Storage` handle backed by an actor.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(store) =
///   sqlite.open(sqlite.config(path:, owner: "writer-1"), clock)
/// ```
///
pub fn open(
  config: Config,
  clock: Clock,
) -> Result(Storage(Subject(Message)), OpenError) {
  open_with_migrations(config, clock, [])
}

/// `open` with a migrate-on-open chain: a stored `storage_version` below
/// this build's runs the matching `Migration` steps in ascending order —
/// each step's statements and its version bump commit atomically — under
/// the writer lease, which is acquired first (pi §2.8: migrations run
/// under the lease, over quiescent state). A version above this build's
/// is refused with `UnsupportedVersion` (never misread), as is an older
/// version the chain has no step for; either refusal — and a `LeaseHeld`
/// one — leaves the file's bytes untouched. The chain itself is owned by
/// the session layer (WP-C), which passes it here; today it is empty
/// because version 1 is the only version that has ever existed.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.open_with_migrations(config, clock, session.migration_chain())
/// ```
///
pub fn open_with_migrations(
  config: Config,
  clock: Clock,
  migrations: List(Migration),
) -> Result(Storage(Subject(Message)), OpenError) {
  use conn <- result.try(
    sqlight.open(config.path)
    |> result.map_error(fn(error) {
      OpenFailed(reason: "sqlite open: " <> describe_sqlight(error))
    }),
  )
  let #(now, clock) = clock.read(clock)

  // Initialize database schema and claim writer lease or close connection.
  case initialize(conn, config, now, migrations) {
    Ok(fence) -> start_actor(conn, config, clock, fence)
    Error(open_error) -> {
      let _ = sqlight.close(conn)
      Error(open_error)
    }
  }
}

// The open path in refuse-before-write order. First the connection-local
// busy timeout (no file write), then one BEGIN IMMEDIATE admission
// transaction that reads the stored version, refuses anything this build
// cannot own (a newer file, an uncovered older one, a held lease) with
// *nothing* written, and otherwise claims the lease — creating the schema
// and catalog first when the file is fresh. Holding the write lock across
// the whole probe is also what serializes racing creators: exactly one
// writes the catalog row, the rest wait on the lock and then find it.
// Only after admission commits do the migration chain and the WAL switch
// run, both under the lease this writer now holds (pi §2.8: migrations
// run under the writer lease, over quiescent state).
/// Initializes the database connection, applying pragmas, running migrations, and claiming the lease.
fn initialize(
  conn: Connection,
  config: Config,
  now: Int,
  migrations: List(Migration),
) -> Result(Int, OpenError) {
  use Nil <- result.try(set_busy_timeout(conn, config.busy_timeout_ms))
  use Nil <- result.try(
    begin_immediate(conn) |> result.map_error(admission_failed),
  )

  // Admit connection, commit schema setup or rollback on failure.
  let admitted = case admit(conn, config, now, migrations) {
    Ok(opened) ->
      commit_sql(conn)
      |> result.map_error(open_failed)
      |> result.replace(opened)
    Error(open_error) -> {
      let _ = rollback(conn)
      Error(open_error)
    }
  }

  use Opened(fence:, migrate_from:) <- result.try(admitted)
  let readied = {
    use Nil <- result.try(migrate(conn, migrate_from, migrations))
    set_wal_journal(conn)
  }

  // Check whether connection readying succeeded or release lease.
  case readied {
    Ok(Nil) -> Ok(fence)

    // The lease was claimed but this open cannot deliver a usable handle;
    // release the claim so the file is not locked out for a whole TTL.
    Error(open_error) -> {
      let _ = release_lease(conn, config.owner, fence)
      Error(open_error)
    }
  }
}

// Only BEGIN IMMEDIATE reaches this classification. Busy after lease claim,
// migration or commit remains a failure with its original ownership meaning.
/// Maps database admission failures into corresponding OpenError variants.
fn admission_failed(fail: Fail) -> OpenError {
  case fail {
    FailSql(sqlight.SqlightError(code: sqlight.Busy, ..))
    | FailSql(sqlight.SqlightError(code: sqlight.BusyRecovery, ..))
    | FailSql(sqlight.SqlightError(code: sqlight.BusySnapshot, ..))
    | FailSql(sqlight.SqlightError(code: sqlight.BusyTimeout, ..)) ->
      AdmissionBusy
    FailSql(_)
    | FailCorrupt(_)
    | FailStale(_)
    | FailLease(_)
    | FailUnknownEntry(_) -> open_failed(fail)
  }
}

/// Maps general SQLite failures during opening into corresponding OpenError variants.
fn open_failed(fail: Fail) -> OpenError {
  case fail {
    FailSql(error) -> OpenFailed(reason: describe_sqlight(error))
    FailCorrupt(report) -> CorruptSession(report:)
    FailStale(_) | FailLease(_) | FailUnknownEntry(_) ->
      OpenFailed(reason: "unexpected failure during open")
  }
}

// Pragmas (and the other row-less statements on contended paths) run
// through `sqlight.exec`, never `run`: the prepared-statement step path
// surfaces SQLITE_BUSY as an atom the binding has no clause for — a crash
// in the caller — while sqlite3_exec returns it as an ordinary error this
// open can report as `OpenFailed`. The journal-mode switch is the one
// statement that reliably contends cross-process, so this totality is
// load-bearing (a contended open must refuse, never crash).
/// Applies busy timeout settings to the database connection.
fn set_busy_timeout(
  conn: Connection,
  busy_timeout_ms: Int,
) -> Result(Nil, OpenError) {
  let defaults = sqlite_policy.defaults()
  sqlite_policy.configure_connection(
    conn,
    sqlite_policy.Options(..defaults, busy_timeout_ms:),
  )
  |> result.map_error(fn(error) {
    OpenFailed(reason: "busy_timeout: " <> describe_sqlight(error))
  })
}

// WAL only after admission: switching the journal mode writes the file
// header, and a refused open must leave the file byte-identical.
fn set_wal_journal(conn: Connection) -> Result(Nil, OpenError) {
  sqlite_policy.configure_database(conn, sqlite_policy.defaults())
  |> result.map_error(fn(error) {
    OpenFailed(reason: "journal_mode: " <> describe_sqlight(error))
  })
}

// What the admission transaction concluded: the lease fence this writer
// now holds, and the stored version the migration chain resumes from
// (`storage_version` itself when no migration is needed).
type Opened {
  Opened(fence: Int, migrate_from: Int)
}

// The admission body, run inside the caller's BEGIN IMMEDIATE. Decides
// fresh-create versus existing-open, refuses before writing, and claims
// the lease. The caller commits on Ok and rolls back on Error.
/// Verifies storage version compatibility, runs migrations, and claims the writer lease.
fn admit(
  conn: Connection,
  config: Config,
  now: Int,
  migrations: List(Migration),
) -> Result(Opened, OpenError) {
  use versions <- result.try(read_catalog_versions(conn))

  // Verify existing catalog version or initialize fresh schema.
  case versions {
    // No catalog row: a fresh file, or one whose creation crashed between
    // the DDL and the catalog write (the IF NOT EXISTS batch makes the
    // retry harmless). Create everything and claim the first lease inside
    // this same transaction — a racing creator either waits on the write
    // lock and then finds the row, or finds it outright; neither can
    // insert a second one.
    None | Some([]) -> {
      use Nil <- result.try(exec_schema(conn))
      use Nil <- result.try(insert_catalog_row(conn, now))
      use fence <- result.try(claim_lease(conn, config, now))
      Ok(Opened(fence:, migrate_from: storage_version))
    }

    // A newer file is refused before any write: a schema the newer build
    // dropped or renamed must not be resurrected into it.
    Some([version]) if version > storage_version ->
      Error(UnsupportedVersion(found: version, supported: storage_version))
    Some([version]) -> {
      // Refuse a version the chain cannot reach *before* taking the
      // lease — an unopenable file must not be written at all — then
      // claim, and only then apply this build's DDL. The DDL stays ahead
      // of the chain's steps (`Migration` doc: steps run after the
      // current CREATE ... IF NOT EXISTS batch).
      use Nil <- result.try(check_chain(version, migrations))
      use fence <- result.try(claim_lease(conn, config, now))
      use Nil <- result.try(exec_schema(conn))
      Ok(Opened(fence:, migrate_from: version))
    }
    Some([_, ..]) ->
      Error(
        CorruptSession(report: corruption.report(
          at: "storage/sqlite.open",
          on: "session catalog",
          expected: "exactly one session row",
          context: "multiple rows",
        )),
      )
  }
}

// The stored versions, or `None` when the file has no `session` table at
// all (a genuinely fresh database — reading the catalog directly would
// conjure an error, not an answer).
/// Queries the session catalog table to read existing storage versions.
fn read_catalog_versions(
  conn: Connection,
) -> Result(Option(List(Int)), OpenError) {
  let probed =
    run(
      conn,
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'session'",
      [],
      decode.at([0], decode.string),
    )
  use tables <- result.try(probed |> result.map_error(open_failed))

  // Probe existing catalog table presence.
  case tables {
    [] -> Ok(None)
    [_, ..] ->
      run(
        conn,
        "SELECT storage_version FROM session",
        [],
        decode.at([0], decode.int),
      )
      |> result.map(Some)
      |> result.map_error(open_failed)
  }
}

fn exec_schema(conn: Connection) -> Result(Nil, OpenError) {
  sqlight.exec(session_schema.schema, on: conn)
  |> result.map_error(fn(error) {
    OpenFailed(reason: "schema: " <> describe_sqlight(error))
  })
}

/// Inserts the initial single-row session catalog record.
fn insert_catalog_row(conn: Connection, now: Int) -> Result(Nil, OpenError) {
  run(
    conn,
    "INSERT INTO session(created_at, parent_session_id, storage_version,
       metadata, message_count, usage_payload, next_seq)
     VALUES (?1, NULL, ?2, NULL, 0, ?3, 1)",
    [
      sqlight.int(now),
      sqlight.int(storage_version),
      blob_of_json(codec.encode_usage(storage.empty_usage())),
    ],
    decode.dynamic,
  )
  |> result.map_error(open_failed)
  |> result.replace(Nil)
}

// Verifies, purely, that the chain has a step for every version from
// `from` up to this build's; the first gap is the refusal, reported
// before anything has been written.
/// Validates that migration chain covers all versions from current to target storage version.
fn check_chain(
  from: Int,
  migrations: List(Migration),
) -> Result(Nil, OpenError) {
  case from >= storage_version {
    True -> Ok(Nil)
    False ->
      case list.find(migrations, fn(step) { step.from_version == from }) {
        Ok(_) -> check_chain(from + 1, migrations)
        Error(Nil) ->
          Error(UnsupportedVersion(found: from, supported: storage_version))
      }
  }
}

// Runs the migrate-on-open chain from `from` up to `storage_version`. One
// transaction per step: the step's statements and its version bump commit
// together, so a crash mid-chain leaves a file that simply resumes the
// chain on the next open.
/// Executes sequential schema migration steps from the current version to the latest.
fn migrate(
  conn: Connection,
  from: Int,
  migrations: List(Migration),
) -> Result(Nil, OpenError) {
  use <- bool.guard(when: from == storage_version, return: Ok(Nil))
  use Migration(statements:, ..) <- result.try(
    list.find(migrations, fn(step) { step.from_version == from })
    |> result.replace_error(UnsupportedVersion(
      found: from,
      supported: storage_version,
    )),
  )
  use Nil <- result.try(run_migration_step(conn, from, statements))
  migrate(conn, from + 1, migrations)
}

// One step's statements plus its version bump, inside one transaction:
// rolls back and translates the failure on error, otherwise commits.
/// Executes SQL statements for a single migration step within a transaction.
fn run_migration_step(
  conn: Connection,
  from: Int,
  statements: String,
) -> Result(Nil, OpenError) {
  let stepped = {
    use Nil <- result.try(begin_immediate(conn))
    let body = {
      use Nil <- result.try(
        sqlight.exec(statements, on: conn) |> result.map_error(FailSql),
      )
      use _ <- result.try(run(
        conn,
        "UPDATE session SET storage_version = ?1",
        [sqlight.int(from + 1)],
        decode.dynamic,
      ))
      commit_sql(conn)
    }

    // Check if migration step body succeeded or roll back.
    case body {
      Ok(Nil) -> Ok(Nil)
      Error(fail) -> {
        let _ = rollback(conn)
        Error(fail)
      }
    }
  }
  result.map_error(stepped, open_failed)
}

// Claims the writer lease inside the caller's admission transaction: a
// missing lease is claimed at fence 1, an expired one stolen with a
// bumped fence (so the previous holder's commits are fenced out even if
// it comes back), and an unexpired one refuses the open. The refusal
// happens before this writer has written anything durable — an
// existing-file admission claims last, and a create-path admission's
// writes roll back with the refusal.
/// Acquires or steals the writer lease for this process on the database.
fn claim_lease(
  conn: Connection,
  config: Config,
  now: Int,
) -> Result(Int, OpenError) {
  let lease_decoder = {
    use owner <- decode.field(0, decode.string)
    use fence <- decode.field(1, decode.int)
    use expires_at_ms <- decode.field(2, decode.int)
    decode.success(#(owner, fence, expires_at_ms))
  }
  use rows <- result.try(
    run(
      conn,
      "SELECT owner_id, fence, expires_at_ms FROM writer_lease",
      [],
      lease_decoder,
    )
    |> result.map_error(open_failed),
  )

  // Determine fence value for claiming or stealing writer lease.
  use fence <- result.try(case rows {
    [] -> Ok(1)
    [#(_, fence, expires_at_ms)] if expires_at_ms <= now -> Ok(fence + 1)
    [#(owner, _, expires_at_ms), ..] -> Error(LeaseHeld(owner:, expires_at_ms:))
  })

  let written = {
    use _ <- result.try(run(
      conn,
      "DELETE FROM writer_lease",
      [],
      decode.dynamic,
    ))
    run(
      conn,
      "INSERT INTO writer_lease(owner_id, fence, expires_at_ms) VALUES (?1, ?2, ?3)",
      [
        sqlight.text(config.owner),
        sqlight.int(fence),
        sqlight.int(now + config.lease_ttl_ms),
      ],
      decode.dynamic,
    )
  }
  written
  |> result.map_error(open_failed)
  |> result.replace(fence)
}

// Both close and failed-open cleanup can contend with another connection.
// Use the binding's busy-total exec path: a query can throw on SQLITE_BUSY
// instead of returning its error. The quoted owner and exact fence keep a
// stale connection from deleting its replacement's lease.
/// Releases the writer lease held by this process upon closing.
fn release_lease(
  conn: Connection,
  owner: String,
  fence: Int,
) -> Result(Nil, Fail) {
  sqlight.exec(
    "DELETE FROM writer_lease WHERE owner_id = "
      <> sql_quote(owner)
      <> " AND fence = "
      <> int.to_string(fence),
    on: conn,
  )
  |> result.map_error(FailSql)
}

/// Borrows bounded snapshot read capabilities from this connection's actor.
///
/// The capabilities own no resource and must retire before the instance owner
/// closes storage. Sealed handles answer HandleClosed like ordinary reads.
///
/// ## Examples
///
/// ```gleam
/// let reader = sqlite.snapshot_reader(store.handle)
/// ```
@internal
pub fn snapshot_reader(handle: Subject(Message)) -> snapshot.Reader {
  snapshot.Reader(
    capture: fn(plan, waiting_ms) {
      snapshot_call.read(handle, waiting: waiting_ms, sending: SnapshotCapture(
        plan,
        _,
      ))
    },
    page: fn(after, before, limit, waiting_ms) {
      snapshot_call.read(handle, waiting: waiting_ms, sending: SnapshotPage(
        after,
        before,
        limit,
        _,
      ))
    },
    lineage: fn(from, before, limit, waiting_ms) {
      snapshot_call.read(handle, waiting: waiting_ms, sending: SnapshotLineage(
        from,
        before,
        limit,
        _,
      ))
    },
    fragment: fn(descriptor, offset, waiting_ms) {
      snapshot_call.read(handle, waiting: waiting_ms, sending: SnapshotFragment(
        descriptor,
        offset,
        _,
      ))
    },
  )
}

/// Spawns the dedicated storage actor managing exclusive access to the SQLite connection.
fn start_actor(
  conn: Connection,
  config: Config,
  clock: Clock,
  fence: Int,
) -> Result(Storage(Subject(Message)), OpenError) {
  let state =
    ActorState(
      conn:,
      clock:,
      owner: config.owner,
      fence:,
      lease_ttl_ms: config.lease_ttl_ms,
      phase: OpenConnection,
      registers: register_cache.new(),
    )
  let started =
    actor.new(state)
    |> actor.on_message(handle_message)
    |> actor.start

  // Construct storage interface functions from running actor.
  case started {
    Ok(started) ->
      Ok(
        Storage(
          handle: started.data,
          commit: fn(handle, tx) { process.call_forever(handle, Commit(tx, _)) },
          get_entries: fn(handle, entry_ids) {
            process.call_forever(handle, GetEntries(entry_ids, _))
          },
          get_register: fn(handle, ns, key) {
            process.call_forever(handle, GetRegister(ns, key, _))
          },
          get_registers: fn(handle, ns, keys) {
            process.call_forever(handle, GetRegisters(ns, keys, _))
          },
          list_registers: fn(handle, ns, prefix) {
            process.call_forever(handle, ListRegisters(ns, prefix, _))
          },
          scan_branch: fn(handle, q) {
            process.call_forever(handle, ScanBranch(q, _))
          },
          scan_entries: fn(handle, q) {
            process.call_forever(handle, ScanEntries(q, _))
          },
          scan_entry_heads: fn(handle, q) {
            process.call_forever(handle, ScanEntryHeads(q, _))
          },
          scan_usage: fn(handle, q) {
            process.call_forever(handle, ScanUsage(q, _))
          },
          stats: fn(handle) { process.call_forever(handle, Stats) },
          close: fn(handle) { process.call_forever(handle, Close) },
        ),
      )
    Error(error) ->
      Error(OpenFailed(
        reason: "sqlite storage actor failed to start: "
        <> start_error_reason(error),
      ))
  }
}

/// Formats an actor startup failure into a descriptive error string.
fn start_error_reason(error: actor.StartError) -> String {
  case error {
    actor.InitTimeout -> "initialisation timeout"
    actor.InitFailed(reason) -> reason
    actor.InitExited(_) -> "initialiser exited"
  }
}

/// Renews the writer lease without committing anything, for idle-period
/// keep-alive (the WP-E writer calls this on a timer). Fails with
/// `BackendFault` if the lease has been stolen.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(Nil) = sqlite.renew_lease(store.handle)
/// ```
///
pub fn renew_lease(handle: Subject(Message)) -> Result(Nil, StorageError) {
  process.call_forever(handle, RenewLease)
}

/// Retires an owned connection's actor after successful storage close.
///
/// Ordinary `Storage.close` remains idempotent and leaves its actor available.
/// An instance custodian calls this separate operation only after every reader
/// and writer has retired. An open connection or failed close is refused; a
/// missing actor is not evidence that its lease was released.
///
/// ## Examples
///
/// ```gleam
/// // use Nil <- result.try(storage.close(store))
/// // sqlite.retire_closed(store.handle)
/// ```
@internal
pub fn retire_closed(handle: Subject(Message)) -> Result(Nil, StorageError) {
  use pid <- result.try(
    process.subject_owner(handle)
    |> result.map_error(fn(_nil) {
      BackendFault("SQLite retirement has no local owner")
    }),
  )
  let watch = process.monitor(pid)

  // Await actor retirement and process termination.
  let outcome = case process.call_forever(handle, Retire) {
    Error(error) -> Error(error)
    Ok(Nil) -> {
      process.new_selector()
      |> process.select_specific_monitor(watch, fn(down) {
        case down {
          process.ProcessDown(reason: process.Normal, ..) -> Ok(Nil)
          process.ProcessDown(reason:, ..) | process.PortDown(reason:, ..) ->
            Error(BackendFault(
              "SQLite retirement lost proof: " <> string.inspect(reason),
            ))
        }
      })
      |> process.selector_receive(5000)
      |> result.unwrap(
        Error(BackendFault("SQLite retirement was not acknowledged")),
      )
    }
  }

  process.demonitor_process(watch)
  outcome
}

/// Transfers the connection's startup link after cleanup custody is acknowledged.
///
/// The initializer calls this only after publishing its close-and-retire
/// capability. A missing actor is lost custody, never a successful transfer.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.transfer_startup(handle)
/// ```
@internal
pub fn transfer_startup(handle: Subject(Message)) -> Result(Pid, StorageError) {
  use owner <- result.map(
    process.subject_owner(handle)
    |> result.replace_error(storage.BackendFault(
      "the storage owner died before transfer",
    )),
  )
  process.unlink(owner)
  owner
}

/// Projects a session's canonical identity (`protocol-change/008`) into
/// the catalog row: `parent_session_id` into the column pi's schema
/// reserved for it, and the session's own id into the `metadata` blob
/// beside `generation`, which needs no column and therefore no schema
/// version bump.
///
/// This is a **projection, not the truth**. The truth is the session's
/// own `session/id` and `session/parent` register cells, which both
/// backends carry; the row exists so a repository lister or an operator
/// with a `sqlite3` shell can read the parent→child graph without opening
/// and leasing every file (see `identity`). Writing it is idempotent, and
/// a session layer repairs it on every open.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.record_identity(store.handle, session_id: "0195…",
/// //   parent_session_id: option.None)
/// ```
///
pub fn record_identity(
  handle: Subject(Message),
  session_id session_id: String,
  parent_session_id parent_session_id: Option(String),
) -> Result(Nil, StorageError) {
  process.call_forever(handle, RecordIdentity(session_id, parent_session_id, _))
}

/// Reads a session file's recorded identity — its own canonical id and
/// its parent's, if either was ever projected — without acquiring the
/// writer lease. The lease-free pairing `generation(path:)` established:
/// an outside reader (a repository lister, a cross-session index) needs
/// these to build the parent→child graph and must not have to lease every
/// file to do it.
///
/// Both halves are `None` on a session that predates
/// `protocol-change/008` or has never been opened by a runtime; the next
/// open mints and records.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.identity(path: "/tmp/s.db") == Ok(#(Some("0195…"), None))
/// ```
///
pub fn identity(
  path path: String,
) -> Result(#(Option(String), Option(String)), RewriteError) {
  use Nil <- result.try(require_session_file(path))

  // Open session database file to read recorded identity.
  case sqlight.open(path) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) -> {
      let outcome = read_identity(conn)
      let _ = sqlight.close(conn)
      outcome
    }
  }
}

/// Reads one complete entry without acquiring or renewing a writer lease.
///
/// The host supplies the path; callers must never accept it from a model.
/// Identity and entry are read through one connection, so a replaced file
/// cannot pair another session's identity with this session's payload.
/// Read-only mode also prevents creating a missing source database.
///
/// That is why the path is judged before the URI is built. The caller reaches
/// here with a path the search index registered earlier, which may since have
/// been deleted or moved; SQLite refuses such a read-only open with
/// `SQLITE_CANTOPEN`, and the binding then closes the connection twice, freeing
/// memory that whichever other connection is handed the block will fail on. On
/// a daemon serving several sessions from one emulator that failure is not
/// confined to this caller. The guard reads the decoded path, since the URI is
/// not a filesystem path.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.read_entry(path: source, session: session_id, entry: entry_id)
/// ```
pub fn read_entry(
  path path: String,
  session session: ids.SessionId,
  entry entry: EntryId,
) -> Result(Entry, StorageError) {
  use conn <- with_identified_source(path, session)
  read_stored_entry(conn, entry)
}

/// Scans a session file's entries without acquiring or renewing a writer
/// lease, after proving the file is the session the caller named.
///
/// It is `read_entry`'s read-only, identity-checked open with the entry scan
/// in place of one lookup, so a reader that wants a bounded listing (the
/// memory overview's newest notes) never delays a writer holding the lease.
/// The scan is bounded by the query's own `limit`; the caller must set one.
/// The host supplies the path; callers must never accept it from a model.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.scan_entries_at(path: store, session: id, query: storage.entry_scan()
/// //   |> storage.entry_limit(50))
/// ```
pub fn scan_entries_at(
  path path: String,
  session session: ids.SessionId,
  query query: EntryScan,
) -> Result(List(Entry), StorageError) {
  use conn <- with_identified_source(path, session)
  do_scan_entries(conn, query)
}

/// Reads the branch one strand of a session file is on, newest first, without
/// acquiring or renewing a writer lease, after proving the file is the session
/// the caller named.
///
/// It is `scan_entries_at` for a conversation: a file holds the entries of every
/// strand and of branches nobody is on, and this follows parent links from the
/// strand's own leaf. The leaf and the entries are read over one connection.
/// `before` is an exclusive sequence cursor for the next page, and `limit` bounds
/// the rows. A strand that has said nothing answers no entries. The host supplies
/// the path; callers must never accept it from a model.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.scan_strand_at(path: saved, session: id, strand: "main", before: None, limit: 50)
/// ```
pub fn scan_strand_at(
  path path: String,
  session session: ids.SessionId,
  strand strand: String,
  before before: Option(Int),
  limit limit: Int,
) -> Result(List(Entry), StorageError) {
  use conn <- with_identified_source(path, session)
  use #(found, _cache) <- result.try(do_get_register(
    conn,
    register.StrandLeaf,
    strand,
    register_cache.new(),
  ))

  // A strand the file does not have reads as one with nothing said.
  let pointer = case found {
    Some(cell) -> register.read_leaf(cell.value) |> result.map_error(CorruptRow)
    None -> Ok(None)
  }

  use leaf <- result.try(pointer)

  // A strand is registered before its first entry, so no leaf is no failure.
  case leaf {
    None -> Ok([])
    Some(start) ->
      do_scan_branch(
        conn,
        storage.BranchScan(
          ..storage.branch_scan(from: start),
          cursor: before,
          limit: Some(limit),
        ),
      )
  }
}

/// Everything a saved session has used so far, read without a writer lease, after
/// proving that the file is the session the caller named.
///
/// The total is a cell of the session's own row, which each commit of a usage row
/// moves in the same transaction. So it is as recent as the last commit, a session
/// that is running is not held up, and the read costs the same however long the
/// session is.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.usage_at(path: saved, session: id)
/// ```
pub fn usage_at(
  path path: String,
  session session: ids.SessionId,
) -> Result(Usage, StorageError) {
  use conn <- with_identified_source(path, session)
  use found <- result.try(
    read_session(conn)
    |> result.replace_error(BackendFault("the session row cannot be read")),
  )

  // The cell is the codec's, as every total that a commit reads back is.
  codec.decode_usage(found.usage_total) |> result.map_error(CorruptRow)
}

/// Lists a session file's register cells under one prefix without acquiring
/// or renewing a writer lease, after proving the file is the session the
/// caller named.
///
/// It is `scan_entries_at` for registers: the read-only, identity-checked
/// open with `list_registers` in place of the entry scan, so a reader of a
/// small keyed namespace (the proposal queue's listing) never delays or is
/// delayed by the writer. A read can land between two commits of a writer, so
/// it sees each cell as of some committed state and never part of one. The
/// host supplies the path; callers must never accept it from a model.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.list_registers_at(path: store, session: id,
/// //   ns: register.FactCustom, prefix: Some("proposal/"))
/// ```
pub fn list_registers_at(
  path path: String,
  session session: ids.SessionId,
  ns ns: RegisterNs,
  prefix prefix: Option(String),
) -> Result(List(#(String, Register)), StorageError) {
  use conn <- with_identified_source(path, session)

  // This connection owns no actor state, so its decode cache lasts only for
  // this read and is discarded with the connection.
  do_list_registers(conn, ns, prefix, register_cache.new())
  |> result.map(fn(answer) { answer.0 })
}

/// The most neighbours `read_entries_around` returns on each side.
pub const max_around = 5

/// Reads one entry and up to `around` entries on each side of it in log
/// (`seq`) order, under the same lease-free, identity-checked read as
/// `read_entry`. The result is oldest first and includes the requested entry.
/// `around` is clamped to `0..max_around`, so a negative request cannot
/// become an unbounded SQL `LIMIT`. Neighbours are whatever the session
/// committed next to the entry, on any branch, because the question is what
/// was said around it rather than what its ancestors said.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.read_entries_around(path: source, session: id, entry: entry_id, around: 2)
/// ```
pub fn read_entries_around(
  path path: String,
  session session: ids.SessionId,
  entry entry: EntryId,
  around around: Int,
) -> Result(List(Entry), StorageError) {
  use conn <- with_identified_source(path, session)
  use centre <- result.try(read_stored_entry(conn, entry))
  let width = int.clamp(around, min: 0, max: max_around)
  use before <- result.try(neighbours(conn, centre.seq, "<", "DESC", width))
  use after <- result.try(neighbours(conn, centre.seq, ">", "ASC", width))
  Ok(list.append(list.reverse(before), [centre, ..after]))
}

// The entries on one side of `seq`, nearest first.
/// Queries neighbouring entry descriptors adjacent to a specific sequence number.
fn neighbours(
  conn: Connection,
  seq: Int,
  comparison: String,
  direction: String,
  width: Int,
) -> Result(List(Entry), StorageError) {
  use payloads <- result.try(
    run(
      conn,
      "SELECT payload FROM entries WHERE seq "
        <> comparison
        <> " ?1 ORDER BY seq "
        <> direction
        <> " LIMIT ?2",
      [sqlight.int(seq), sqlight.int(width)],
      decode.at([0], decode.bit_array),
    )
    |> result.map_error(fail_to_storage_error),
  )
  list.try_map(payloads, fn(payload) {
    entry_of_blob(payload) |> result.map_error(CorruptRow)
  })
}

// Opens the host-supplied source read-only, proves it is the named session,
// runs `body`, and closes the connection whatever `body` answers.
/// Opens a source session file and verifies that its stored identity matches expectations.
fn with_identified_source(
  path: String,
  session: ids.SessionId,
  body: fn(Connection) -> Result(value, StorageError),
) -> Result(value, StorageError) {
  use Nil <- result.try(
    sqlite_policy.refusing_unreadable_path(path)
    |> result.map_error(BackendFault),
  )

  let encoded_path =
    path
    |> string.split("/")
    |> list.map(uri.percent_encode)
    |> string.join("/")
  use conn <- result.try(
    sqlight.open("file:" <> encoded_path <> "?mode=ro&cache=private")
    |> result.map_error(fn(error) { BackendFault(describe_sqlight(error)) }),
  )
  let outcome = {
    use Nil <- result.try(check_identity(conn, session))
    body(conn)
  }
  let _closed = sqlight.close(conn)
  outcome
}

/// Verifies that a session database matches the expected session identifier.
fn check_identity(
  conn: Connection,
  session: ids.SessionId,
) -> Result(Nil, StorageError) {
  use #(identity, _parent) <- result.try(
    read_identity(conn)
    |> result.map_error(fn(error) { BackendFault(string.inspect(error)) }),
  )

  // Verify source session identity matches expected session identifier.
  case identity == Some(ids.session_id_to_string(session)) {
    True -> Ok(Nil)
    False -> Error(BackendFault("history source session identity mismatch"))
  }
}

/// Queries a stored history entry by identifier from the database.
fn read_stored_entry(
  conn: Connection,
  entry: EntryId,
) -> Result(Entry, StorageError) {
  use entries <- result.try(do_get_entries(conn, [entry]))
  dict.get(entries, entry) |> result.map_error(fn(_) { UnknownEntry(entry) })
}

/// Reads the session identity recorded in the session catalog table.
fn read_identity(
  conn: Connection,
) -> Result(#(Option(String), Option(String)), RewriteError) {
  use rows <- result.try(
    run(conn, "SELECT parent_session_id, metadata FROM session", [], {
      use parent <- decode.field(0, decode.optional(decode.string))
      use metadata <- decode.field(1, decode.optional(decode.bit_array))
      decode.success(#(parent, metadata))
    })
    |> result.map_error(rewrite_fail),
  )

  // Decode parent session identifier and metadata fields from catalog row.
  case rows {
    [#(parent, metadata)] -> {
      use fields <- result.map(
        metadata_fields(metadata)
        |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
      )
      #(metadata_session_id(fields), parent)
    }
    [] | [_, ..] ->
      Error(
        RewriteCorrupt(report: corruption.report(
          at: "storage/sqlite.identity",
          on: "session catalog",
          expected: "exactly one session row",
          context: int.to_string(list.length(rows)) <> " rows",
        )),
      )
  }
}

// The recorded id out of the metadata blob's fields; a missing or
// non-string field reads as "no id recorded" rather than as corruption,
// because this row is a projection and the register cell is the truth.
fn metadata_session_id(fields: List(#(String, JsonValue))) -> Option(String) {
  case list.key_find(fields, metadata_session_id_field) {
    Ok(json.String(text)) -> Some(text)
    Ok(_) | Error(Nil) -> None
  }
}

/// The `EXPLAIN QUERY PLAN` detail lines of the branch segment query in
/// the given scan order (`NewestFirst` explains the `ORDER BY … DESC`
/// page query, `OldestFirst` the `… ASC` variant), for the conformance
/// suite's plan assertions: in both orders the plan must open with a
/// covering search of `ix_be_seq` on `branch_entries`, probe `entries` by
/// primary key, and contain neither a `TEMP B-TREE FOR ORDER BY` step nor
/// a scan of `entries`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(lines) =
///   sqlite.scan_branch_plan(store.handle, storage.NewestFirst)
/// ```
///
pub fn scan_branch_plan(
  handle: Subject(Message),
  order: ScanOrder,
) -> Result(List(String), StorageError) {
  process.call_forever(handle, ScanBranchPlan(order, _))
}

/// The `EXPLAIN QUERY PLAN` detail lines of the entry-heads query for `q`,
/// for the conformance suite's plan assertions: the plan must read `entries`
/// in seq order through `ix_entry_seq` and contain no `TEMP B-TREE FOR
/// ORDER BY` step, whatever filters `q` carries.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(lines) =
///   sqlite.scan_entry_heads_plan(store.handle, storage.entry_scan())
/// ```
///
pub fn scan_entry_heads_plan(
  handle: Subject(Message),
  q: EntryScan,
) -> Result(List(String), StorageError) {
  process.call_forever(handle, ScanEntryHeadsPlan(q, _))
}

/// The branch-index segment metadata, for diagnostics and conformance
/// assertions (tip uniqueness, base validity).
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(segments) = sqlite.segments(store.handle)
/// ```
///
pub fn segments(
  handle: Subject(Message),
) -> Result(List(Segment), StorageError) {
  process.call_forever(handle, Segments)
}

// --- precise rewrite (pi §2.9, repo-level admin op) -----------------------

/// The outcome of a precise rewrite: the file's new generation counter —
/// external indexes (WP-K search) key their cursors on it and re-index on
/// a mismatch — and how many entries the transform replaced.
pub type Rewrite {
  Rewrite(generation: Int, entries_rewritten: Int)
}

/// Why a precise rewrite or an export refused or failed. In every failure
/// case the original session file's *content* is untouched: both work on a
/// copy, and only a rewrite's atomic rename replaces the original. (A failed
/// run also releases the writer lease it held while running.)
pub type RewriteError {
  /// A writer holds an unexpired lease on the session file — or stole it
  /// mid-rewrite after the rewrite's own lease expired. A rewrite or an
  /// export is an offline operation; close (or let expire) the writer first.
  RewriteLeaseHeld(owner: String, expires_at_ms: Int)

  /// A stored payload failed its total decode, the file is not a
  /// current-version Loom session, or a transform broke an invariant
  /// (changed an entry's id, parent, or kind, or reported corruption).
  RewriteCorrupt(report: CorruptionReport)

  /// The copy, update, vacuum, swap, or sibling cleanup failed at the SQL
  /// or file level.
  RewriteFailed(reason: String)
}

// The reserved lease identity a precise rewrite holds while it runs.
// Writer configs must not use this owner id, or their lease is
// indistinguishable from a rewrite's. The same goes for any id an export
// is given (`move:<op>` in the session-move protocol).
const rewrite_owner = "rewrite"

// The lease TTL of a rewrite or an export. Generous, because it must cover
// the whole copy-transform-vacuum-swap pass; bounded, so a crashed run does
// not lock the file out forever — the lease expires and the next opener
// steals it with a bumped fence.
const closed_lease_ttl_ms = 600_000

/// Precisely rewrites a **closed** session file. The rewrite first claims
/// the writer lease in the original under the reserved `"rewrite"` owner
/// and holds it for the whole operation, so a concurrent `open` is
/// refused with `LeaseHeld` instead of committing into a file the swap
/// would discard. It then retires the original's WAL (checkpointing every
/// frame into the main file and truncating the `-wal` to zero bytes, so
/// no pre-rewrite page can ever be replayed into the swapped-in file),
/// copies the file coherently with `VACUUM INTO`, applies `rewrite` to
/// every entry payload in the copy (`Ok(None)` keeps the entry,
/// `Ok(Some(new))` replaces its payload — id, parent, and kind must be
/// preserved; retained-tail copies inside compaction entries are ordinary
/// payload content and are rewritten with them) and `rewrite_value` to
/// every register payload and usage-ledger details blob, bumps the
/// generation counter in the session metadata, vacuums the copy so the
/// replaced bytes do not survive in free pages, re-verifies the lease is
/// still its own, and atomically swaps the copy over the original via
/// rename. The swapped-in file starts unleased.
///
/// This is the sole sanctioned exception to "entries are never modified"
/// (pi §2.9): compliance-grade erasure. No harness surface calls it; it is
/// repository tooling above the harness. The audit contract is that after
/// erasing a string, that string appears nowhere in the new file's raw
/// bytes — entries, registers (queued pending messages, tool arguments,
/// compaction preparation, facts), and usage details included.
///
/// The clock is read once, to judge lease expiry and stamp the rewrite's
/// own claim; an unexpired writer lease refuses the rewrite with
/// `RewriteLeaseHeld`.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.rewrite_into(path: "/tmp/s.db", clock:,
/// //   rewrite: erase, rewrite_value: erase_value)
/// // -> Ok(sqlite.Rewrite(generation: 1, entries_rewritten: 3))
/// ```
///
pub fn rewrite_into(
  path path: String,
  clock clock: Clock,
  rewrite rewrite: fn(Entry) -> Result(Option(Entry), CorruptionReport),
  rewrite_value rewrite_value: fn(JsonValue) ->
    Result(Option(JsonValue), CorruptionReport),
) -> Result(Rewrite, RewriteError) {
  let #(now, _clock) = clock.read(clock)
  use Nil <- result.try(require_session_file(path))

  // Open session database file for staging rewrite.
  case sqlight.open(path) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) ->
      case stage_rewrite(conn, path, now, rewrite, rewrite_value) {
        Ok(#(temp, fence, outcome)) -> swap(conn, path, temp, fence, outcome)
        Error(error) -> {
          let _ = sqlight.close(conn)
          Error(error)
        }
      }
  }
}

/// Cuts a coherent, unleased copy of a **closed** session file at `to` and
/// returns the copy's SHA-256 as lowercase hex. This is the first half of
/// the precise rewrite, with the transform left out, and `rewrite_into`
/// calls the same code: the export first claims the writer lease in the
/// original under `owner` (a session move uses `move:<op>`), so a
/// concurrent `open` is refused with `LeaseHeld` instead of committing past
/// the cut. It then retires the original's WAL, copies the file with
/// `VACUUM INTO`, and deletes the `writer_lease` rows from the copy, so the
/// copy starts unleased wherever it is opened. A leftover copy at `to` from
/// a crashed run is removed first, and it is the lease holder that reaps it,
/// so a refused export never deletes a live one's copy. The digest is taken
/// over the file after the lease rows are gone, and it is the digest of the
/// bytes a receiver must hold.
///
/// On success the original's lease stays held under `owner` until its TTL
/// lapses, which is what keeps every other opener out while the copy is
/// sent. The same owner may export again over its own unexpired claim: a
/// mover restarted after a crash re-cuts without waiting out the old lease.
/// Any other unexpired holder refuses the export with `RewriteLeaseHeld`.
/// On any failure the claim is released and no copy is left behind.
///
/// The whole copy is read into memory to hash it, so peak memory is the size
/// of one session file. A move is rare and a session file is bounded by its
/// conversation, so this is accepted rather than streamed.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.export_closed(path: "/state/s.db", to: "/state/s.db.move.op1",
/// //   owner: "move:op1", clock:)
/// // -> Ok("9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
/// ```
///
pub fn export_closed(
  path path: String,
  to copy: String,
  owner owner: String,
  clock clock: Clock,
) -> Result(String, RewriteError) {
  let #(now, _clock) = clock.read(clock)
  use Nil <- result.try(require_session_file(path))

  // Ensure export destination copy path differs from session file.
  use Nil <- result.try(case copy == path {
    True ->
      Error(RewriteFailed(reason: "the export destination is the session file"))
    False -> Ok(Nil)
  })

  // Open source session database for closed export.
  case sqlight.open(path) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) -> {
      let exported = {
        use fence <- result.try(cut_closed(
          conn,
          now:,
          to: copy,
          owner:,
          reclaim: ReclaimOwn,
        ))

        // Compute digest of exported copy file.
        case digest_of(copy) {
          Ok(digest) -> Ok(digest)
          Error(error) -> {
            let _ = remove_copy(copy)
            let _ = release_closed_lease(conn, owner, fence)
            Error(error)
          }
        }
      }
      let _ = sqlight.close(conn)
      exported
    }
  }
}

/// Releases the writer lease that `export_closed` left held in the original
/// under `owner`, so the file can be opened again before the TTL lapses. A move
/// that aborts calls it to give the session back, and a move that finishes calls
/// it before the original is set aside.
///
/// Only a lease held by `owner` is removed: another owner's claim, or no claim at
/// all, is left as it was and the call still succeeds. A path that holds no file
/// is also success, since there is nothing to release.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.release_export(path: "/state/s.db", owner: "move:op1") == Ok(Nil)
/// ```
///
pub fn release_export(
  path path: String,
  owner owner: String,
) -> Result(Nil, RewriteError) {
  case simplifile.is_file(path) {
    Ok(False) -> Ok(Nil)
    Error(error) ->
      Error(RewriteFailed(reason: simplifile.describe_error(error)))
    Ok(True) ->
      case sqlight.open(path) {
        Error(error) ->
          Error(RewriteFailed(
            reason: "sqlite open: " <> describe_sqlight(error),
          ))
        Ok(conn) -> {
          let released = {
            use Nil <- result.try(
              sqlite_policy.configure_connection(conn, sqlite_policy.defaults())
              |> result.map_error(fn(error) {
                RewriteFailed(
                  reason: "busy_timeout: " <> describe_sqlight(error),
                )
              }),
            )
            sqlight.exec(
              "DELETE FROM writer_lease WHERE owner_id = " <> sql_quote(owner),
              on: conn,
            )
            |> result.map_error(fn(error) {
              RewriteFailed(reason: "release: " <> describe_sqlight(error))
            })
          }
          let _ = sqlight.close(conn)
          released
        }
      }
  }
}

// The SHA-256 of a whole file, as lowercase hex.
/// Calculates the SHA-256 digest of a database file.
fn digest_of(path: String) -> Result(String, RewriteError) {
  case simplifile.read_bits(path) {
    Ok(bytes) ->
      Ok(
        crypto.hash(crypto.Sha256, bytes)
        |> bit_array.base16_encode
        |> string.lowercase,
      )
    Error(error) ->
      Error(RewriteFailed(
        reason: "digest " <> path <> ": " <> simplifile.describe_error(error),
      ))
  }
}

// Everything up to (but not including) the swap: cut the closed original
// into the temp copy (`cut_closed`: claim the lease, retire the WAL, take
// the unleased copy), transform it, and re-verify the lease. On any
// failure after the claim the lease is released and the temp copy removed,
// leaving the original exactly as it was found.
/// Stages rewritten database contents into a temporary file before atomic swap.
fn stage_rewrite(
  conn: Connection,
  path: String,
  now: Int,
  rewrite: fn(Entry) -> Result(Option(Entry), CorruptionReport),
  rewrite_value: fn(JsonValue) -> Result(Option(JsonValue), CorruptionReport),
) -> Result(#(String, Int, Rewrite), RewriteError) {
  let temp = path <> ".rewrite"
  use fence <- result.try(cut_closed(
    conn,
    now:,
    to: temp,
    owner: rewrite_owner,
    reclaim: RefuseOwn,
  ))
  let staged = {
    use outcome <- result.try(rewrite_copy(temp, rewrite, rewrite_value))

    // Re-verify immediately before the swap: if the rewrite outlived its
    // TTL and a writer stole the lease, that writer's commits are in the
    // original and the copy is stale — abort rather than discard them
    // with the rename.
    use Nil <- result.map(verify_closed_lease(conn, rewrite_owner, fence))
    #(temp, fence, outcome)
  }

  // Return staged rewrite outcome or clean up on error.
  case staged {
    Ok(ok) -> Ok(ok)
    Error(error) -> {
      let _ = simplifile.delete(temp)
      let _ = release_closed_lease(conn, rewrite_owner, fence)
      Error(error)
    }
  }
}

// Whether a claim may take over an unexpired lease the same owner already
// holds. A precise rewrite never may: its owner id is shared by every
// rewrite, so reclaiming would let two of them run at once. A move names
// its owner after its own operation, so the only holder with that id is the
// mover's own earlier incarnation, which a restart must be able to resume
// without waiting out the previous run's TTL.
type Reclaim {
  RefuseOwn
  ReclaimOwn
}

// The first half of every operation on a closed session file, shared by the
// precise rewrite and the export: claim the writer lease in the original
// under `owner`, reap a leftover copy from a crashed run, retire the
// original's WAL, take the copy coherently with `VACUUM INTO`, and clear
// the lease table in the copy so it starts unleased. On success the lease
// stays held in the original and its fence is returned, so the caller can
// verify or release exactly that claim. On any failure the copy is removed
// and the claim released, leaving the original as it was found.
/// Executes cut capture on a closed session database using a temporary lease.
fn cut_closed(
  conn: Connection,
  now now: Int,
  to copy: String,
  owner owner: String,
  reclaim reclaim: Reclaim,
) -> Result(Int, RewriteError) {
  // The claim transaction below contends with concurrent open probes;
  // without a busy timeout it would fail spuriously instead of waiting.
  use Nil <- result.try(
    sqlite_policy.configure_connection(conn, sqlite_policy.defaults())
    |> result.map_error(fn(error) {
      RewriteFailed(reason: "busy_timeout: " <> describe_sqlight(error))
    }),
  )
  use fence <- result.try(claim_closed_lease(conn, now, owner, reclaim))
  let cut = {
    // Only a lease holder reaps a leftover copy from a crashed run, so a
    // refused operation can never delete a live one's copy.
    use Nil <- result.try(remove_copy(copy))
    use Nil <- result.try(retire_wal(conn))
    use Nil <- result.try(
      run(conn, "VACUUM INTO " <> sql_quote(copy), [], decode.dynamic)
      |> result.map_error(rewrite_fail)
      |> result.replace(Nil),
    )
    clear_copy_lease(copy)
  }

  // Return claimed fence or clean up exported copy on error.
  case cut {
    Ok(Nil) -> Ok(fence)
    Error(error) -> {
      let _ = remove_copy(copy)
      let _ = release_closed_lease(conn, owner, fence)
      Error(error)
    }
  }
}

// Removes a copy and the journal siblings a crashed cut can leave beside
// it, so the next `VACUUM INTO` meets an absent destination.
fn remove_copy(copy: String) -> Result(Nil, RewriteError) {
  use Nil <- result.try(remove_file(copy, "stale copy"))
  use Nil <- result.try(remove_file(copy <> "-journal", "stale copy journal"))
  use Nil <- result.try(remove_file(copy <> "-wal", "stale copy wal"))
  remove_file(copy <> "-shm", "stale copy shm")
}

// The lease this operation holds lives in the *original* and dies with it;
// the copy must not carry it over. Rollback-journal mode is set first, so
// the copy is one self-contained file once the connection closes and its
// bytes do not depend on a WAL that was or was not checkpointed. Secure
// delete zeroes the removed row, because SQLite otherwise leaves a deleted
// cell's bytes in its page: the copy would then differ between two cuts of
// the same session by the lease's fence and expiry, and its digest would
// not name the session's content.
/// Removes the writer lease record from an exported database copy.
fn clear_copy_lease(copy: String) -> Result(Nil, RewriteError) {
  // Open exported copy to clear writer lease records.
  case sqlight.open(copy) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) -> {
      let cleared =
        sqlight.exec(
          "PRAGMA secure_delete=ON; PRAGMA journal_mode=DELETE; DELETE FROM writer_lease",
          on: conn,
        )
        |> result.map_error(fn(error) {
          RewriteFailed(reason: "clear lease: " <> describe_sqlight(error))
        })
      let _ = sqlight.close(conn)
      cleared
    }
  }
}

// The atomic swap and its aftermath. After the rename, the original's
// inode (still open on `conn`) is unlinked from the path and the copy —
// erased, vacuumed, lease cleared — is the session file; closing `conn`
// then drops the last reference to the old bytes. The sibling deletes are
// belt-and-braces (the WAL was retired before the copy was even taken),
// but a failure to remove an on-disk remnant is an audit failure and is
// reported, never discarded (M3-01: a swallowed unlink error reported a
// clean erasure that the next open silently undid).
/// Atomically renames the temporary rewritten database into place.
fn swap(
  conn: Connection,
  path: String,
  temp: String,
  fence: Int,
  outcome: Rewrite,
) -> Result(Rewrite, RewriteError) {
  // Atomically rename temporary database file over target path.
  case simplifile.rename(at: temp, to: path) {
    Ok(Nil) -> {
      let _ = sqlight.close(conn)
      use Nil <- result.try(remove_file(path <> "-wal", "stale wal sibling"))
      use Nil <- result.map(remove_file(path <> "-shm", "stale shm sibling"))
      outcome
    }
    Error(error) -> {
      // The rename never happened, so the original is intact: release the
      // rewrite's lease from it before reporting.
      let _ = simplifile.delete(temp)
      let _ = release_closed_lease(conn, rewrite_owner, fence)
      let _ = sqlight.close(conn)
      Error(RewriteFailed(reason: "swap: " <> simplifile.describe_error(error)))
    }
  }
}

// Deletes a file, treating "already absent" as success and any other
// failure as a real error — a rewrite that cannot remove an on-disk
// remnant must say so, not report a clean erasure over it.
/// Removes a file from disk if present, ignoring missing file errors.
fn remove_file(path: String, what: String) -> Result(Nil, RewriteError) {
  case simplifile.delete(path) {
    Ok(Nil) -> Ok(Nil)
    Error(simplifile.Enoent) -> Ok(Nil)
    Error(error) ->
      Error(RewriteFailed(
        reason: what <> " " <> path <> ": " <> simplifile.describe_error(error),
      ))
  }
}

// Retires the original's WAL before the copy is taken: a TRUNCATE
// checkpoint moves every frame into the main database file and truncates
// the `-wal` to zero bytes, so nothing on disk can replay pre-rewrite
// pages into the swapped-in file (M3-01 — SQLite recovers any WAL whose
// checksums and page size match the database at its path, and the old
// WAL matches the copy by construction). The pragma reports rather than
// fails when it cannot finish — a lingering reader leaves its first
// column at 1 — so the row is read and anything short of a complete
// checkpoint refuses the rewrite instead of shipping an audit that the
// next open would undo. (Leaving WAL mode entirely would delete the
// siblings too, but that needs every other connection to the file gone,
// which a freshly closed handle's not-yet-collected statement objects
// can defeat; a truncated WAL is just as unreplayable.) On a non-WAL
// file the pragma is a no-op reporting success.
/// Checkpoints and truncates the write-ahead log for a database.
fn retire_wal(conn: Connection) -> Result(Nil, RewriteError) {
  use rows <- result.try(
    run(conn, "PRAGMA wal_checkpoint(TRUNCATE)", [], decode.at([0], decode.int))
    |> result.map_error(rewrite_fail),
  )

  // Check whether WAL checkpoint finished without active readers.
  case rows {
    [0] -> Ok(Nil)
    [_, ..] | [] ->
      Error(RewriteFailed(
        reason: "wal checkpoint could not complete (readers still active)",
      ))
  }
}

// Admission for a cut, in one immediate transaction: verify the file is a
// current-version session with exactly one catalog row, then claim the
// writer lease under `owner` — refusing an unexpired holder (the claimant's
// own earlier claim too, unless `reclaim` allows it), stealing an expired
// one with a bumped fence. Unlike the sample-once check this replaces
// (M3-02), the claim *holds*: from here until the swap, or a failure's
// release, a concurrent `open` is refused with `LeaseHeld` instead of
// committing into a file the rename is about to discard.
/// Acquires a temporary writer lease on a closed session file.
fn claim_closed_lease(
  conn: Connection,
  now: Int,
  owner: String,
  reclaim: Reclaim,
) -> Result(Int, RewriteError) {
  use Nil <- result.try(begin_immediate(conn) |> result.map_error(rewrite_fail))
  let claimed = {
    use Nil <- result.try(check_source_version(conn))
    let lease_decoder = {
      use holder <- decode.field(0, decode.string)
      use fence <- decode.field(1, decode.int)
      use expires_at_ms <- decode.field(2, decode.int)
      decode.success(#(holder, fence, expires_at_ms))
    }
    use rows <- result.try(
      run(
        conn,
        "SELECT owner_id, fence, expires_at_ms FROM writer_lease",
        [],
        lease_decoder,
      )
      |> result.map_error(rewrite_fail),
    )

    // Verify lease availability or reclaim eligibility on closed file.
    use fence <- result.try(case rows, reclaim {
      [], _ -> Ok(1)
      [#(_, fence, expires_at_ms)], _ if expires_at_ms <= now -> Ok(fence + 1)
      [#(holder, fence, _)], ReclaimOwn if holder == owner -> Ok(fence + 1)
      [#(holder, _, expires_at_ms), ..], _ ->
        Error(RewriteLeaseHeld(owner: holder, expires_at_ms:))
    })

    use _ <- result.try(
      run(conn, "DELETE FROM writer_lease", [], decode.dynamic)
      |> result.map_error(rewrite_fail),
    )
    use _ <- result.try(
      run(
        conn,
        "INSERT INTO writer_lease(owner_id, fence, expires_at_ms) VALUES (?1, ?2, ?3)",
        [
          sqlight.text(owner),
          sqlight.int(fence),
          sqlight.int(now + closed_lease_ttl_ms),
        ],
        decode.dynamic,
      )
      |> result.map_error(rewrite_fail),
    )
    use Nil <- result.map(commit_sql(conn) |> result.map_error(rewrite_fail))
    fence
  }

  // Return claimed fence or roll back on error.
  case claimed {
    Ok(fence) -> Ok(fence)
    Error(error) -> {
      let _ = rollback(conn)
      Error(error)
    }
  }
}

// Re-reads the lease: it must still be the claim this operation made.
// Anything else means the TTL lapsed and another owner took over.
/// Verifies that the temporary lease on a closed session file remains valid.
fn verify_closed_lease(
  conn: Connection,
  owner: String,
  fence: Int,
) -> Result(Nil, RewriteError) {
  let lease_decoder = {
    use holder <- decode.field(0, decode.string)
    use held_fence <- decode.field(1, decode.int)
    use expires_at_ms <- decode.field(2, decode.int)
    decode.success(#(holder, held_fence, expires_at_ms))
  }
  use rows <- result.try(
    run(
      conn,
      "SELECT owner_id, fence, expires_at_ms FROM writer_lease",
      [],
      lease_decoder,
    )
    |> result.map_error(rewrite_fail),
  )

  // Verify that closed lease holder and fence match expected ownership.
  case rows {
    [#(holder, held_fence, _)] if holder == owner && held_fence == fence ->
      Ok(Nil)
    [#(holder, _, expires_at_ms), ..] ->
      Error(RewriteLeaseHeld(owner: holder, expires_at_ms:))
    [] -> Error(RewriteFailed(reason: "writer lease vanished during the cut"))
  }
}

// Best-effort release scoped to one claim; runs on every failure path where
// the original file survives. Issued through `exec` — the busy-total path —
// with program-constant operands, because no transaction protects this
// statement from cross-process contention.
/// Releases a temporary writer lease on a closed session file.
fn release_closed_lease(
  conn: Connection,
  owner: String,
  fence: Int,
) -> Result(Nil, Nil) {
  sqlight.exec(
    "DELETE FROM writer_lease WHERE owner_id = "
      <> sql_quote(owner)
      <> " AND fence = "
      <> int.to_string(fence),
    on: conn,
  )
  |> result.replace(Nil)
  |> result.replace_error(Nil)
}

/// Reads one register of a session file that no writer holds, without changing
/// the file: no lease, no journal-mode switch, no migration. It is how a
/// caller learns what a file it received holds before it decides whether to
/// open it for writing, when the file must otherwise stay exactly as it is.
///
/// The file is opened read-only and as immutable, so it must not be one a
/// writer is using, and a write-ahead log beside it is not read.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.register_in_file(path: copy, ns: register.FactCustom, key: "name")
/// ```
///
pub fn register_in_file(
  path path: String,
  ns ns: RegisterNs,
  key key: String,
) -> Result(Option(Register), StorageError) {
  use conn <- result.try(open_unchanging(path))
  let found = do_get_register(conn, ns, key, register_cache.new())
  let _closed = sqlight.close(conn)

  result.map(found, fn(read) { read.0 })
}

/// A connection that cannot change the file it reads.
fn open_unchanging(path: String) -> Result(Connection, StorageError) {
  use Nil <- result.try(
    sqlite_policy.refusing_unreadable_path(path)
    |> result.map_error(BackendFault),
  )
  let encoded =
    path
    |> string.split("/")
    |> list.map(uri.percent_encode)
    |> string.join("/")

  sqlight.open("file:" <> encoded <> "?mode=ro&immutable=1&cache=private")
  |> result.map_error(fn(error) { BackendFault(describe_sqlight(error)) })
}

/// Reads the session file's precise-rewrite generation counter without
/// acquiring the writer lease. Fresh files are generation 0; every
/// precise rewrite bumps it by one, so an external index whose cursors
/// are keyed on an older generation knows to re-index from scratch.
///
/// ## Examples
///
/// ```gleam
/// // sqlite.generation(path: "/tmp/s.db") == Ok(0)
/// ```
///
pub fn generation(path path: String) -> Result(Int, RewriteError) {
  use Nil <- result.try(require_session_file(path))

  // Open database to read generation counter.
  case sqlight.open(path) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) -> {
      let outcome = {
        use #(_fields, generation) <- result.map(read_generation(conn))
        generation
      }
      let _ = sqlight.close(conn)
      outcome
    }
  }
}

// `sqlight.open` creates a missing file, so path-level operations that
// must not conjure empty databases check existence first.
/// Ensures the database file exists and is not a directory.
fn require_session_file(path: String) -> Result(Nil, RewriteError) {
  case simplifile.is_file(path) {
    Ok(True) -> Ok(Nil)
    Ok(False) -> Error(RewriteFailed(reason: "no session file at " <> path))
    Error(error) ->
      Error(RewriteFailed(reason: simplifile.describe_error(error)))
  }
}

/// Constructs an appropriate RewriteError from a lower-level failure.
fn rewrite_fail(fail: Fail) -> RewriteError {
  case fail {
    FailSql(error) ->
      RewriteFailed(reason: "sqlite: " <> describe_sqlight(error))
    FailCorrupt(report) -> RewriteCorrupt(report:)
    FailStale(_) | FailLease(_) | FailUnknownEntry(_) ->
      RewriteFailed(reason: "unexpected failure during rewrite")
  }
}

// Verifies, inside the claim transaction, that the source is a
// current-version session file with exactly one catalog row.
/// Verifies that the source database storage version is supported for rewriting.
fn check_source_version(conn: Connection) -> Result(Nil, RewriteError) {
  use versions <- result.try(
    run(
      conn,
      "SELECT storage_version FROM session",
      [],
      decode.at([0], decode.int),
    )
    |> result.map_error(rewrite_fail),
  )

  // Verify that source database matches current storage version.
  case versions {
    [version] -> {
      use <- bool.guard(when: version == storage_version, return: Ok(Nil))
      Error(
        RewriteCorrupt(report: corruption.report(
          at: "storage/sqlite.rewrite_into",
          on: "session.storage_version",
          expected: "version "
            <> int.to_string(storage_version)
            <> " (open the file once to migrate it first)",
          context: int.to_string(version),
        )),
      )
    }
    [] | [_, ..] ->
      Error(
        RewriteCorrupt(report: corruption.report(
          at: "storage/sqlite.rewrite_into",
          on: "session catalog",
          expected: "exactly one session row",
          context: int.to_string(list.length(versions)) <> " rows",
        )),
      )
  }
}

// Applies the transforms to the copy inside one transaction — entry
// payloads through `rewrite`, register payloads and usage details through
// `rewrite_value` (the audit contract covers every store a needle can
// reach, not just entries: queued pending messages, tool arguments,
// compaction preparation, facts, and usage details are exactly where a
// leaked secret also lands) — bumps the generation, then vacuums so no
// replaced bytes survive in free pages. The copy is already unleased
// (`cut_closed` cleared it), so the swapped-in file starts unleased.
/// Creates a temporary copy of a session database for rewriting.
fn rewrite_copy(
  temp: String,
  rewrite: fn(Entry) -> Result(Option(Entry), CorruptionReport),
  rewrite_value: fn(JsonValue) -> Result(Option(JsonValue), CorruptionReport),
) -> Result(Rewrite, RewriteError) {
  // Open temporary copy file to execute rewrite transactions.
  case sqlight.open(temp) {
    Error(error) ->
      Error(RewriteFailed(reason: "sqlite open: " <> describe_sqlight(error)))
    Ok(conn) -> {
      let outcome = rewrite_copy_transaction(conn, rewrite, rewrite_value)
      let _ = sqlight.close(conn)
      outcome
    }
  }
}

// The whole rewrite transaction over the copy: both transforms, then the
// generation bump, committed together; on any
// failure the transaction rolls back before the error is reported. Only
// a committed rewrite is vacuumed, so the replaced bytes never survive in
// free pages of an aborted attempt.
/// Copies entries and registers from source to destination database in a transaction.
fn rewrite_copy_transaction(
  conn: Connection,
  rewrite: fn(Entry) -> Result(Option(Entry), CorruptionReport),
  rewrite_value: fn(JsonValue) -> Result(Option(JsonValue), CorruptionReport),
) -> Result(Rewrite, RewriteError) {
  use Nil <- result.try(begin_immediate(conn) |> result.map_error(rewrite_fail))
  let row_decoder = {
    use id_text <- decode.field(0, decode.string)
    use payload <- decode.field(1, decode.bit_array)
    decode.success(#(id_text, payload))
  }
  let body = {
    use rows <- result.try(
      run(conn, "SELECT id, payload FROM entries", [], row_decoder)
      |> result.map_error(rewrite_fail),
    )
    use rewritten <- result.try(
      list.try_fold(over: rows, from: 0, with: fn(count, row) {
        rewrite_row(conn, row, rewrite, count)
      }),
    )
    use Nil <- result.try(rewrite_registers(conn, rewrite_value))
    use Nil <- result.try(rewrite_usage_details(conn, rewrite_value))

    use generation <- result.try(bump_generation(conn))
    use Nil <- result.map(commit_sql(conn) |> result.map_error(rewrite_fail))
    Rewrite(generation:, entries_rewritten: rewritten)
  }

  // Check whether rewrite body succeeded and run vacuum.
  case body {
    Ok(outcome) ->
      run(conn, "VACUUM", [], decode.dynamic)
      |> result.map_error(rewrite_fail)
      |> result.replace(outcome)
    Error(error) -> {
      let _ = rollback(conn)
      Error(error)
    }
  }
}

// Runs the value transform over every register payload in the copy.
// Register payloads are free-form JSON at this boundary (the machine
// codecs interpret them later), so the rewritten value needs no
// structural re-decode here — but a needle that collides with an id a
// register carries (a strand leaf, an operation id) will surface as
// corruption at the machine-level read, exactly like an id collision
// inside an entry surfaces at the entry codec.
/// Copies registers from source to destination during database rewrite.
fn rewrite_registers(
  conn: Connection,
  rewrite_value: fn(JsonValue) -> Result(Option(JsonValue), CorruptionReport),
) -> Result(Nil, RewriteError) {
  let cell_decoder = {
    use ns <- decode.field(0, decode.string)
    use key <- decode.field(1, decode.string)
    use blob <- decode.field(2, decode.bit_array)
    decode.success(#(ns, key, blob))
  }
  use rows <- result.try(
    run(conn, "SELECT ns, key, value FROM registers", [], cell_decoder)
    |> result.map_error(rewrite_fail),
  )
  list.try_fold(over: rows, from: Nil, with: fn(_, row) {
    let #(ns, key, blob) = row
    use value <- result.try(
      json_of_blob(blob, ns <> "/" <> key)
      |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
    )
    use replacement <- result.try(
      rewrite_value(value)
      |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
    )

    // Apply register replacement or preserve existing row.
    case replacement {
      None -> Ok(Nil)
      Some(new) ->
        run(
          conn,
          "UPDATE registers SET value = ?1 WHERE ns = ?2 AND key = ?3",
          [blob_of_json(new), sqlight.text(ns), sqlight.text(key)],
          decode.dynamic,
        )
        |> result.map_error(rewrite_fail)
        |> result.replace(Nil)
    }
  })
}

// Runs the value transform over every usage-ledger details blob in the
// copy. Details are opaque JSON written straight through at commit, and
// straight through here on the way back out.
/// Rewrites usage details rows into the destination database.
fn rewrite_usage_details(
  conn: Connection,
  rewrite_value: fn(JsonValue) -> Result(Option(JsonValue), CorruptionReport),
) -> Result(Nil, RewriteError) {
  let row_decoder = {
    use id_text <- decode.field(0, decode.string)
    use blob <- decode.field(1, decode.bit_array)
    decode.success(#(id_text, blob))
  }
  use rows <- result.try(
    run(
      conn,
      "SELECT id, details FROM usage_ledger WHERE details IS NOT NULL",
      [],
      row_decoder,
    )
    |> result.map_error(rewrite_fail),
  )
  list.try_fold(over: rows, from: Nil, with: fn(_, row) {
    let #(id_text, blob) = row
    use value <- result.try(
      json_of_blob(blob, id_text)
      |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
    )
    use replacement <- result.try(
      rewrite_value(value)
      |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
    )

    // Apply usage replacement or preserve existing row.
    case replacement {
      None -> Ok(Nil)
      Some(new) ->
        run(
          conn,
          "UPDATE usage_ledger SET details = ?1 WHERE id = ?2",
          [blob_of_json(new), sqlight.text(id_text)],
          decode.dynamic,
        )
        |> result.map_error(rewrite_fail)
        |> result.replace(Nil)
    }
  })
}

/// Inserts an entry row into the destination database during rewrite.
fn rewrite_row(
  conn: Connection,
  row: #(String, BitArray),
  rewrite: fn(Entry) -> Result(Option(Entry), CorruptionReport),
  count: Int,
) -> Result(Int, RewriteError) {
  let #(id_text, blob) = row
  use entry <- result.try(
    entry_of_blob(blob)
    |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
  )
  use replacement <- result.try(
    rewrite(entry) |> result.map_error(fn(report) { RewriteCorrupt(report:) }),
  )

  // Insert rewritten entry or retain unchanged entry.
  case replacement {
    None -> Ok(count)
    Some(new) -> {
      use Nil <- result.try(check_placement(entry, new))

      // Re-stamp placement from the stored row so a transform cannot move
      // an entry even accidentally.
      let stamped = storage.stamp(new, seq: entry.seq, ts: entry.ts)
      use _ <- result.map(
        run(
          conn,
          "UPDATE entries SET payload = ?1, custom_type = ?2 WHERE id = ?3",
          [
            blob_of_json(codec.encode_entry(stamped)),
            sqlight.nullable(sqlight.text, custom_type_of(stamped)),
            sqlight.text(id_text),
          ],
          decode.dynamic,
        )
        |> result.map_error(rewrite_fail),
      )
      count + 1
    }
  }
}

/// Verifies that entry sequence numbers match expectations during rewrite.
fn check_placement(old: Entry, new: Entry) -> Result(Nil, RewriteError) {
  let preserved =
    old.id == new.id
    && old.parent == new.parent
    && storage.kind_of(old) == storage.kind_of(new)

  // Ensure sequence and kind invariants are preserved during entry rewrite.
  case preserved {
    True -> Ok(Nil)
    False ->
      Error(
        RewriteCorrupt(report: corruption.report(
          at: "storage/sqlite.rewrite_into",
          on: ids.entry_id_to_string(old.id),
          expected: "a rewrite preserving entry id, parent, and kind",
          context: "transform changed entry placement",
        )),
      )
  }
}

// Reads `(other metadata fields, current generation)`; an absent metadata
// blob or absent field is generation 0.
/// Reads the generation counter from session metadata.
fn read_generation(
  conn: Connection,
) -> Result(#(List(#(String, JsonValue)), Int), RewriteError) {
  use rows <- result.try(
    run(
      conn,
      "SELECT metadata FROM session",
      [],
      decode.at([0], decode.optional(decode.bit_array)),
    )
    |> result.map_error(rewrite_fail),
  )

  // Parse generation metadata from session table column.
  case rows {
    [None] -> Ok(#([], 0))
    [Some(blob)] -> parse_generation_metadata(blob)
    [] | [_, ..] ->
      Error(
        RewriteCorrupt(report: corruption.report(
          at: "storage/sqlite.rewrite_into",
          on: "session catalog",
          expected: "exactly one session row",
          context: int.to_string(list.length(rows)) <> " rows",
        )),
      )
  }
}

// Parses the session metadata blob into its other fields plus the
// generation counter (a missing "generation" field means generation 0).
/// Parses the generation counter from decoded metadata JSON.
fn parse_generation_metadata(
  blob: BitArray,
) -> Result(#(List(#(String, JsonValue)), Int), RewriteError) {
  let parsed = {
    use fields <- result.try(metadata_fields(Some(blob)))
    parse_generation_field(fields)
  }
  result.map_error(parsed, fn(report) { RewriteCorrupt(report:) })
}

/// The field of the catalog's `metadata` blob holding the session's own
/// canonical id (`protocol-change/008`). It rides in the blob rather than
/// in a column of its own precisely so that recording an identity needs
/// no schema version bump and no migration step.
pub const metadata_session_id_field = "session_id"

// The session catalog's metadata blob as its JSON fields: an absent blob
// is an empty field list, since a fresh file writes NULL there. Shared by
// the generation reader and the identity projection, which both
// read-modify-write the same object and must agree about its shape.
/// Extracts JSON object fields from a decoded metadata payload.
fn metadata_fields(
  metadata: Option(BitArray),
) -> Result(List(#(String, JsonValue)), CorruptionReport) {
  // Extract fields from optional metadata JSON blob.
  case metadata {
    None -> Ok([])
    Some(blob) -> {
      use value <- result.try(json_of_blob(blob, "session.metadata"))

      // Parse JSON object fields from metadata value.
      case value {
        json.Object(fields) -> Ok(fields)
        other ->
          Error(corruption.report(
            at: "storage/sqlite.metadata",
            on: "session.metadata",
            expected: "a json object",
            context: json_codec.to_string(other),
          ))
      }
    }
  }
}

/// Parses an integer generation value from metadata fields.
fn parse_generation_field(
  fields: List(#(String, JsonValue)),
) -> Result(#(List(#(String, JsonValue)), Int), CorruptionReport) {
  case list.key_find(fields, "generation") {
    Ok(json.Int(generation)) -> Ok(#(fields, generation))
    Error(Nil) -> Ok(#(fields, 0))
    Ok(other) ->
      Error(corruption.report(
        at: "storage/sqlite.rewrite_into",
        on: "session.metadata generation",
        expected: "an integer",
        context: json_codec.to_string(other),
      ))
  }
}

/// Increments the generation counter recorded in session metadata.
fn bump_generation(conn: Connection) -> Result(Int, RewriteError) {
  use #(fields, current) <- result.try(read_generation(conn))
  let generation = current + 1
  let metadata =
    json.Object(list.key_set(fields, "generation", json.Int(generation)))
  run(
    conn,
    "UPDATE session SET metadata = ?1",
    [blob_of_json(metadata)],
    decode.dynamic,
  )
  |> result.map_error(rewrite_fail)
  |> result.replace(generation)
}

// Quotes a file path as a SQL string literal — `VACUUM INTO` takes an
// expression, and binding parameters is not supported for it everywhere.
fn sql_quote(text: String) -> String {
  "'" <> string.replace(in: text, each: "'", with: "''") <> "'"
}

// --- the actor -----------------------------------------------------------

/// Dispatches incoming messages to the SQLite storage actor.
fn handle_message(
  state: ActorState,
  message: Message,
) -> actor.Next(ActorState, Message) {
  case state.phase {
    ClosedConnection(outcome) -> handle_closed(state, message, outcome)
    OpenConnection -> handle_open(state, message)
  }
}

/// Handles requests sent to a closed storage actor.
fn handle_closed(
  state: ActorState,
  message: Message,
  close_outcome: Result(Nil, StorageError),
) -> actor.Next(ActorState, Message) {
  case message {
    Retire(reply:) -> {
      // Check close outcome on retired actor.
      case close_outcome {
        Ok(Nil) -> {
          process.send(reply, Ok(Nil))
          actor.stop()
        }
        Error(error) -> answer(state, reply, Error(error))
      }
    }
    Close(reply:) -> answer(state, reply, close_outcome)
    Commit(reply:, ..) ->
      answer(state, reply, Error(Faulted(reason: "storage handle closed")))
    GetEntries(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    GetRegister(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    GetRegisters(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ListRegisters(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanBranch(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanEntries(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanUsage(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    Stats(reply:) -> answer(state, reply, Error(HandleClosed))
    SnapshotCapture(reply:, ..) ->
      answer(state, reply, Error(snapshot.StorageFailure(HandleClosed)))
    SnapshotPage(reply:, ..) ->
      answer(state, reply, Error(snapshot.StorageFailure(HandleClosed)))
    SnapshotLineage(reply:, ..) ->
      answer(state, reply, Error(snapshot.StorageFailure(HandleClosed)))
    SnapshotFragment(reply:, ..) ->
      answer(state, reply, Error(snapshot.StorageFailure(HandleClosed)))
    RenewLease(reply:) -> answer(state, reply, Error(HandleClosed))
    RecordIdentity(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanBranchPlan(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanEntryHeads(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    ScanEntryHeadsPlan(reply:, ..) -> answer(state, reply, Error(HandleClosed))
    Segments(reply:) -> answer(state, reply, Error(HandleClosed))
  }
}

// Ordinary closed-handle replies keep the actor available for idempotence.
// Only the separate successful Retire transition ends its process lifetime.
/// Sends a reply to an actor request and continues actor execution.
fn answer(
  state: ActorState,
  reply: Subject(value),
  value: value,
) -> actor.Next(ActorState, Message) {
  process.send(reply, value)
  actor.continue(state)
}

/// Handles requests when the storage actor is in the open state.
fn handle_open(
  state: ActorState,
  message: Message,
) -> actor.Next(ActorState, Message) {
  // Dispatch message handling for open storage actor.
  case message {
    SnapshotCapture(plan, reply) ->
      answer(state, reply, snapshot_sqlite.capture(state.conn, plan))
    SnapshotPage(after, before, limit, reply) ->
      answer(
        state,
        reply,
        snapshot_sqlite.page(state.conn, after, before, limit),
      )
    SnapshotLineage(from, before, limit, reply) ->
      answer(
        state,
        reply,
        snapshot_sqlite.lineage(state.conn, from, before, limit),
      )
    SnapshotFragment(descriptor, offset, reply) ->
      answer(
        state,
        reply,
        snapshot_sqlite.fragment(state.conn, descriptor, offset),
      )
    Retire(reply:) ->
      answer(
        state,
        reply,
        Error(BackendFault("SQLite must close successfully before retirement")),
      )
    Commit(tx:, reply:) -> {
      let #(now, clock) = clock.read(state.clock)
      process.send(reply, do_commit(state, tx, now))
      actor.continue(ActorState(..state, clock:))
    }
    GetEntries(ids: entry_ids, reply:) -> {
      process.send(reply, do_get_entries(state.conn, entry_ids))
      actor.continue(state)
    }
    GetRegister(ns:, key:, reply:) -> {
      case do_get_register(state.conn, ns, key, state.registers) {
        Ok(#(value, registers)) ->
          answer(ActorState(..state, registers:), reply, Ok(value))
        Error(error) -> answer(state, reply, Error(error))
      }
    }
    GetRegisters(ns:, keys:, reply:) -> {
      case do_get_registers(state.conn, ns, keys, state.registers) {
        Ok(#(value, registers)) ->
          answer(ActorState(..state, registers:), reply, Ok(value))
        Error(error) -> answer(state, reply, Error(error))
      }
    }
    ListRegisters(ns:, key_prefix:, reply:) -> {
      case do_list_registers(state.conn, ns, key_prefix, state.registers) {
        Ok(#(value, registers)) ->
          answer(ActorState(..state, registers:), reply, Ok(value))
        Error(error) -> answer(state, reply, Error(error))
      }
    }
    ScanBranch(q:, reply:) -> {
      process.send(reply, do_scan_branch(state.conn, q))
      actor.continue(state)
    }
    ScanEntries(q:, reply:) -> {
      process.send(reply, do_scan_entries(state.conn, q))
      actor.continue(state)
    }
    ScanUsage(q:, reply:) -> {
      process.send(reply, do_scan_usage(state.conn, q))
      actor.continue(state)
    }
    Stats(reply:) -> {
      process.send(reply, do_stats(state.conn))
      actor.continue(state)
    }
    RenewLease(reply:) -> {
      let #(now, clock) = clock.read(state.clock)
      process.send(reply, do_renew_lease(state, now))
      actor.continue(ActorState(..state, clock:))
    }
    RecordIdentity(session_id:, parent_session_id:, reply:) -> {
      let #(now, clock) = clock.read(state.clock)
      process.send(
        reply,
        do_record_identity(state, now, session_id, parent_session_id),
      )
      actor.continue(ActorState(..state, clock:))
    }
    ScanEntryHeads(q:, reply:) -> {
      process.send(reply, do_scan_entry_heads(state.conn, q))
      actor.continue(state)
    }
    ScanEntryHeadsPlan(q:, reply:) -> {
      process.send(reply, do_scan_entry_heads_plan(state.conn, q))
      actor.continue(state)
    }
    ScanBranchPlan(order:, reply:) -> {
      process.send(reply, do_scan_branch_plan(state.conn, order))
      actor.continue(state)
    }
    Segments(reply:) -> {
      process.send(reply, do_segments(state.conn))
      actor.continue(state)
    }
    Close(reply:) -> {
      // Matching on this writer's own (owner, fence) pair means a stale
      // owner that lost the lease to a steal cannot delete its
      // replacement's row on the way out (module doc: close is scoped to
      // the writer's own pair).
      let released = release_lease(state.conn, state.owner, state.fence)
      let closed = sqlight.close(state.conn)

      // Check outcomes of lease release and database close.
      let outcome = case released, closed {
        Ok(_), Ok(Nil) -> Ok(Nil)
        Error(fail), _ -> Error(fail_to_storage_error(fail))
        _, Error(error) ->
          Error(BackendFault(
            reason: "sqlite close: " <> describe_sqlight(error),
          ))
      }

      process.send(reply, outcome)
      actor.continue(
        ActorState(
          ..state,
          phase: ClosedConnection(outcome),
          registers: register_cache.new(),
        ),
      )
    }
  }
}

// --- commit --------------------------------------------------------------

type Session {
  Session(next_seq: Seq, message_count: Int, usage_total: json.JsonValue)
}

/// Executes a write transaction committing entries, registers, and lease updates.
fn do_commit(
  state: ActorState,
  tx: Tx,
  now: Int,
) -> Result(CommitResult, CommitError) {
  let applied = {
    use Nil <- result.try(begin_immediate(state.conn))
    let body = {
      // Lease first: a fenced-out writer must apply nothing.
      use Nil <- result.try(check_and_renew_lease(state, now))
      use session <- result.try(read_session(state.conn))

      // Rule 4: evaluate every CAS expectation against the
      // pre-transaction register state before applying any write.
      use Nil <- result.try(check_expectations(state.conn, tx.expected))
      use #(session, reversed_seqs) <- result.try(
        list.try_fold(
          over: tx.writes,
          from: #(session, []),
          with: fn(step, write) { apply_write(state.conn, step, write, now) },
        ),
      )
      use Nil <- result.try(write_session(state.conn, session))
      use Nil <- result.map(commit_sql(state.conn))
      CommitResult(
        first_seq: session.next_seq - list.length(tx.writes),
        seqs: list.reverse(reversed_seqs),
        ts: now,
      )
    }

    // Commit transaction on success or roll back on error.
    case body {
      Ok(commit_result) -> Ok(commit_result)
      Error(fail) -> {
        let _ = rollback(state.conn)
        Error(fail)
      }
    }
  }
  result.map_error(applied, fail_to_commit_error)
}

/// Maps internal failure variants to public CommitError values.
fn fail_to_commit_error(fail: Fail) -> CommitError {
  case fail {
    FailSql(error) -> Faulted(reason: "sqlite: " <> describe_sqlight(error))
    FailCorrupt(report) -> Corruption(report:)
    FailStale(failed) -> StaleExpectation(failed:)

    // The one commit failure with its own remedy: this process is not
    // the writer any more, so no reload and no retry can help
    // (`protocol-change/005`).
    FailLease(held_by:) -> LeaseLost(held_by:)
    FailUnknownEntry(id) ->
      Faulted(reason: "unknown entry " <> ids.entry_id_to_string(id))
  }
}

/// Verifies lease fence and updates the lease timestamp during commit.
fn check_and_renew_lease(state: ActorState, now: Int) -> Result(Nil, Fail) {
  let lease_decoder = {
    use owner <- decode.field(0, decode.string)
    use fence <- decode.field(1, decode.int)
    decode.success(#(owner, fence))
  }
  use rows <- result.try(run(
    state.conn,
    "SELECT owner_id, fence FROM writer_lease",
    [],
    lease_decoder,
  ))

  // Verify owner and fence match active lease and renew timestamp.
  case rows {
    [#(owner, fence)] if owner == state.owner && fence == state.fence ->
      run(
        state.conn,
        "UPDATE writer_lease SET expires_at_ms = ?1
         WHERE owner_id = ?2 AND fence = ?3",
        [
          sqlight.int(now + state.lease_ttl_ms),
          sqlight.text(state.owner),
          sqlight.int(state.fence),
        ],
        decode.dynamic,
      )
      |> result.replace(Nil)

    // Someone else's claim is in the table: the lease was stolen after
    // it expired, and this writer is fenced out.
    [#(owner, _), ..] -> Error(FailLease(held_by: Some(owner)))

    // No claim at all — a precise rewrite clears the table so the
    // swapped-in file starts unleased. Same conclusion, no owner to
    // name.
    [] -> Error(FailLease(held_by: None))
  }
}

/// Reads the session catalog row tracking next sequence and statistics.
fn read_session(conn: Connection) -> Result(Session, Fail) {
  let session_decoder = {
    use next_seq <- decode.field(0, decode.int)
    use message_count <- decode.field(1, decode.int)
    use usage_blob <- decode.field(2, decode.bit_array)
    decode.success(#(next_seq, message_count, usage_blob))
  }
  use rows <- result.try(run(
    conn,
    "SELECT next_seq, message_count, usage_payload FROM session",
    [],
    session_decoder,
  ))

  // Read session next sequence, message count, and usage payload.
  case rows {
    [#(next_seq, message_count, usage_blob)] -> {
      use usage_total <- result.map(
        json_of_blob(usage_blob, "session.usage_payload")
        |> result.map_error(FailCorrupt),
      )
      Session(next_seq:, message_count:, usage_total:)
    }
    [] | [_, ..] ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.commit",
          on: "session catalog",
          expected: "exactly one session row",
          context: int.to_string(list.length(rows)) <> " rows",
        )),
      )
  }
}

/// Updates the session catalog row with new sequence and message counts.
fn write_session(conn: Connection, session: Session) -> Result(Nil, Fail) {
  run(
    conn,
    "UPDATE session SET next_seq = ?1, message_count = ?2, usage_payload = ?3",
    [
      sqlight.int(session.next_seq),
      sqlight.int(session.message_count),
      blob_of_json(session.usage_total),
    ],
    decode.dynamic,
  )
  |> result.replace(Nil)
}

/// Verifies register sequence expectations against current database state.
fn check_expectations(
  conn: Connection,
  expected: List(SeqExpectation),
) -> Result(Nil, Fail) {
  list.try_fold(over: expected, from: Nil, with: fn(_, expectation) {
    let Expect(ns:, key:, seq:) = expectation
    use rows <- result.try(run(
      conn,
      "SELECT seq FROM registers WHERE ns = ?1 AND key = ?2",
      [sqlight.text(register.ns_to_string(ns)), sqlight.text(key)],
      decode.at([0], decode.int),
    ))

    // Verify current register sequence matches expected sequence.
    case rows, seq {
      [], None -> Ok(Nil)
      [current], Some(expected_seq) if current == expected_seq -> Ok(Nil)
      _, _ -> Error(FailStale(failed: expectation))
    }
  })
}

// Every write — including a register delete — consumes the next seq
// before it is dispatched, so seqs stay strictly increasing across a
// transaction's writes in write order even though only some write kinds
// touch `entries` (storage rule: seqs increase strictly, gaps legal).
/// Executes a single transaction write operation against SQLite tables.
fn apply_write(
  conn: Connection,
  step: #(Session, List(Seq)),
  write: tx.Write,
  ts: Int,
) -> Result(#(Session, List(Seq)), Fail) {
  let #(session, seqs) = step
  let seq = session.next_seq
  let session = Session(..session, next_seq: seq + 1)

  // Execute transaction write operation against database tables.
  use session <- result.map(case write {
    InsertEntry(entry:) -> insert_entry(conn, session, entry, seq, ts)
    InsertUsage(row:) -> insert_usage(conn, session, row, seq)
    SetRegister(ns:, key:, value:) -> {
      use _ <- result.map(run(
        conn,
        "INSERT INTO registers(ns, key, seq, value) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(ns, key) DO UPDATE
         SET seq = excluded.seq, value = excluded.value",
        [
          sqlight.text(register.ns_to_string(ns)),
          sqlight.text(key),
          sqlight.int(seq),
          blob_of_json(codec.encode_register_value(value)),
        ],
        decode.dynamic,
      ))
      session
    }
    DeleteRegister(ns:, key:) -> {
      // Deleting an absent cell is a no-op by SQL semantics.
      use _ <- result.map(run(
        conn,
        "DELETE FROM registers WHERE ns = ?1 AND key = ?2",
        [sqlight.text(register.ns_to_string(ns)), sqlight.text(key)],
        decode.dynamic,
      ))
      session
    }
  })

  #(session, [seq, ..seqs])
}

/// Inserts a stamped entry row and updates child indices.
fn insert_entry(
  conn: Connection,
  session: Session,
  entry: Entry,
  seq: Seq,
  ts: Int,
) -> Result(Session, Fail) {
  let id_text = ids.entry_id_to_string(entry.id)
  use Nil <- result.try(check_fresh_id(conn, id_text))

  // Verify parent entry existence if specified.
  use Nil <- result.try(case entry.parent {
    Some(parent) -> {
      let parent_text = ids.entry_id_to_string(parent)
      use rows <- result.try(run(
        conn,
        "SELECT 1 FROM entries WHERE id = ?1",
        [sqlight.text(parent_text)],
        decode.at([0], decode.int),
      ))

      // Confirm that parent entry exists in entries table.
      case rows {
        [_, ..] -> Ok(Nil)
        [] ->
          Error(
            FailCorrupt(report: corruption.report(
              at: "storage/sqlite.commit",
              on: id_text,
              expected: "an existing parent entry",
              context: "parent " <> parent_text <> " absent",
            )),
          )
      }
    }
    None -> Ok(Nil)
  })

  let stamped = storage.stamp(entry, seq:, ts:)
  let kind = storage.kind_of(stamped)
  use _ <- result.try(run(
    conn,
    "INSERT INTO entries(id, parent_id, seq, type, custom_type, ts, payload)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    [
      sqlight.text(id_text),
      sqlight.nullable(
        sqlight.text,
        option.map(entry.parent, ids.entry_id_to_string),
      ),
      sqlight.int(seq),
      sqlight.text(storage.kind_to_string(kind)),
      sqlight.nullable(sqlight.text, custom_type_of(stamped)),
      sqlight.int(ts),
      blob_of_json(codec.encode_entry(stamped)),
    ],
    decode.dynamic,
  ))
  use Nil <- result.map(index_entry(conn, stamped, seq))

  // Update message count statistics if entry is a message.
  let message_count = case stamped {
    MessageEntry(..) -> session.message_count + 1
    CompactionEntry(..) | BranchSummaryEntry(..) | CustomEntry(..) ->
      session.message_count
  }

  Session(..session, message_count:)
}

fn custom_type_of(entry: Entry) -> Option(String) {
  case entry {
    CustomEntry(custom_type:, ..) -> Some(custom_type)
    MessageEntry(..) | CompactionEntry(..) | BranchSummaryEntry(..) -> None
  }
}

/// Records a usage ledger row into SQLite.
fn insert_usage(
  conn: Connection,
  session: Session,
  row: UsageRow,
  seq: Seq,
) -> Result(Session, Fail) {
  let id_text = ids.usage_id_to_string(row.id)
  use Nil <- result.try(check_fresh_id(conn, id_text))
  use _ <- result.try(run(
    conn,
    "INSERT INTO usage_ledger(id, seq, entry_id, adjustment, usage, details)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    [
      sqlight.text(id_text),
      sqlight.int(seq),
      sqlight.nullable(
        sqlight.text,
        option.map(row.entry_id, ids.entry_id_to_string),
      ),
      sqlight.bool(row.adjustment),
      blob_of_json(codec.encode_usage(row.usage)),
      sqlight.nullable(fn(details) { blob_of_json(details) }, row.details),
    ],
    decode.dynamic,
  ))
  use total <- result.try(
    codec.decode_usage(session.usage_total) |> result.map_error(FailCorrupt),
  )
  let usage_total = codec.encode_usage(storage.add_usage(total, row.usage))
  Ok(Session(..session, usage_total:))
}

// Rule 2: entries and usage rows share one session-wide id namespace.
/// Verifies that an entry identifier has not been previously written.
fn check_fresh_id(conn: Connection, id_text: String) -> Result(Nil, Fail) {
  use rows <- result.try(run(
    conn,
    "SELECT (SELECT COUNT(*) FROM entries WHERE id = ?1)
          + (SELECT COUNT(*) FROM usage_ledger WHERE id = ?1)",
    [sqlight.text(id_text)],
    decode.at([0], decode.int),
  ))

  // Ensure that no entry exists with this identifier.
  case rows {
    [0] -> Ok(Nil)
    [_, ..] | [] ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.commit",
          on: id_text,
          expected: "a fresh id (entries and usage share one namespace)",
          context: "id already written",
        )),
      )
  }
}

// --- branch index maintenance (pi §2.6) ----------------------------------
//
// `branch_entries` stores the rows physically present in one segment;
// `branch_meta` stores its tip and optional base `(branch_id, seq)`. A
// segment logically contains its own rows above `base_seq` plus the
// referenced base prefix through `base_seq`.
//
// The two mandatory correctness rules, transcribed from pi §2.6:
//
// 1. "The base branch must itself cover the leaf within its logical
//    range; merely containing the leaf in an ancestor is insufficient."
//    We satisfy this by construction: the covering segment is resolved
//    through a *physical* `branch_entries` row for the parent, which is
//    always inside that segment's own logical range, and the new
//    segment's base is that same resolved segment capped at the
//    compaction boundary its chain provably covers.
// 2. "The newest compaction search must traverse the base chain;
//    checking only the newest physical segment can miss it."
//    `newest_compaction` recurses through `branch_meta` bases with a
//    shrinking seq cap until a compaction row or the root is found.

/// Maintains the branch index when a new entry is inserted.
fn index_entry(conn: Connection, entry: Entry, seq: Seq) -> Result(Nil, Fail) {
  let id_text = ids.entry_id_to_string(entry.id)
  let kind_text = storage.kind_to_string(storage.kind_of(entry))

  // Index root entry or child entry in branch index.
  case entry.parent {
    // A root entry starts a fresh segment with no base.
    None -> index_root_entry(conn, id_text, seq, kind_text)
    Some(parent) ->
      index_child_entry(conn, entry, parent, id_text, seq, kind_text)
  }
}

// A root entry starts a fresh segment with no base.
/// Initializes the branch index segment for a root entry.
fn index_root_entry(
  conn: Connection,
  id_text: String,
  seq: Seq,
  kind_text: String,
) -> Result(Nil, Fail) {
  let branch_id = "b" <> int.to_string(seq)
  use Nil <- result.try(insert_index_row(
    conn,
    branch_id,
    id_text,
    seq,
    kind_text,
  ))
  run(
    conn,
    "INSERT INTO branch_meta(branch_id, tip_entry_id, tip_seq,
       base_branch_id, base_seq) VALUES (?1, ?2, ?3, NULL, NULL)",
    [sqlight.text(branch_id), sqlight.text(id_text), sqlight.int(seq)],
    decode.dynamic,
  )
  |> result.replace(Nil)
}

// A non-root entry either extends its parent's segment (appending at the
// tip) or, when the parent is not a tip, starts a new segment that
// diverges from it (`diverge`).
/// Extends or diverges branch index segments for child entries.
fn index_child_entry(
  conn: Connection,
  entry: Entry,
  parent: EntryId,
  id_text: String,
  seq: Seq,
  kind_text: String,
) -> Result(Nil, Fail) {
  let parent_text = ids.entry_id_to_string(parent)
  use tips <- result.try(run(
    conn,
    "SELECT branch_id FROM branch_meta WHERE tip_entry_id = ?1",
    [sqlight.text(parent_text)],
    decode.at([0], decode.string),
  ))

  // Append at tip or diverge into a new branch segment.
  case tips {
    // Appending at a tip: one new row, move the tip.
    [branch_id] -> append_at_tip(conn, branch_id, id_text, seq, kind_text)

    // Diverging append: build a new segment covering the parent.
    [] -> diverge(conn, entry, parent_text, seq, id_text, kind_text)
    [_, ..] ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.branch_index",
          on: parent_text,
          expected: "at most one branch tip per entry (ix_bm_tip)",
          context: "multiple branch_meta tips",
        )),
      )
  }
}

/// Appends an entry to an existing branch index segment.
fn append_at_tip(
  conn: Connection,
  branch_id: String,
  id_text: String,
  seq: Seq,
  kind_text: String,
) -> Result(Nil, Fail) {
  use Nil <- result.try(insert_index_row(
    conn,
    branch_id,
    id_text,
    seq,
    kind_text,
  ))
  run(
    conn,
    "UPDATE branch_meta SET tip_entry_id = ?1, tip_seq = ?2
     WHERE branch_id = ?3",
    [sqlight.text(id_text), sqlight.int(seq), sqlight.text(branch_id)],
    decode.dynamic,
  )
  |> result.replace(Nil)
}

/// Creates a new branch segment when an entry diverges from an existing segment.
fn diverge(
  conn: Connection,
  entry: Entry,
  parent_text: String,
  seq: Seq,
  id_text: String,
  kind_text: String,
) -> Result(Nil, Fail) {
  // Resolve a segment that covers the parent. A physical row is always
  // within its segment's own logical range, which is what mandatory rule
  // 1 demands of anything used as a base (see the section comment).
  let cover_decoder = {
    use branch_id <- decode.field(0, decode.string)
    use entry_seq <- decode.field(1, decode.int)
    decode.success(#(branch_id, entry_seq))
  }
  use covers <- result.try(run(
    conn,
    "SELECT branch_id, entry_seq FROM branch_entries
     WHERE entry_id = ?1 ORDER BY branch_id LIMIT 1",
    [sqlight.text(parent_text)],
    cover_decoder,
  ))

  // Retrieve covering segment covering the parent entry.
  case covers {
    [] ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.branch_index",
          on: parent_text,
          expected: "the parent to be present in the branch index",
          context: option.unwrap(
            option.map(entry.parent, ids.entry_id_to_string),
            or: "",
          )
            <> " has no branch_entries row",
        )),
      )
    [#(cover_id, parent_seq), ..] ->
      build_diverged_segment(
        conn,
        cover_id,
        parent_seq,
        seq,
        id_text,
        kind_text,
      )
  }
}

// Builds the new segment covering the parent: copies the post-compaction
// suffix of the chained path into a fresh branch (mandatory rule 2's
// result decides the floor and the new segment's base), then indexes the
// diverging entry at its tip.
/// Constructs a new branch index segment record.
fn build_diverged_segment(
  conn: Connection,
  cover_id: String,
  parent_seq: Seq,
  seq: Seq,
  id_text: String,
  kind_text: String,
) -> Result(Nil, Fail) {
  use windows <- result.try(chain_windows(conn, cover_id, parent_seq, [], []))

  // Mandatory rule 2: search for the newest compaction at or below
  // the parent through the complete segment chain, not just the
  // newest physical segment.
  use boundary <- result.try(newest_compaction(conn, windows))
  let branch_id = "b" <> int.to_string(seq)

  // Determine floor sequence from newest compaction boundary.
  let floor = case boundary {
    Some(compaction_seq) -> compaction_seq
    None -> 0
  }

  // Copy only rows after the compaction through the parent; the
  // older prefix is reachable through the base link instead.
  use Nil <- result.try(copy_windows(conn, branch_id, windows, floor))
  use Nil <- result.try(insert_index_row(
    conn,
    branch_id,
    id_text,
    seq,
    kind_text,
  ))
  insert_diverged_meta(conn, branch_id, id_text, seq, cover_id, boundary)
}

/// Inserts metadata for a newly diverged branch segment.
fn insert_diverged_meta(
  conn: Connection,
  branch_id: String,
  id_text: String,
  seq: Seq,
  cover_id: String,
  boundary: Option(Seq),
) -> Result(Nil, Fail) {
  case boundary {
    Some(compaction_seq) ->
      run(
        conn,
        "INSERT INTO branch_meta(branch_id, tip_entry_id, tip_seq,
           base_branch_id, base_seq) VALUES (?1, ?2, ?3, ?4, ?5)",
        [
          sqlight.text(branch_id),
          sqlight.text(id_text),
          sqlight.int(seq),
          sqlight.text(cover_id),
          sqlight.int(compaction_seq),
        ],
        decode.dynamic,
      )
      |> result.replace(Nil)
    None ->
      run(
        conn,
        "INSERT INTO branch_meta(branch_id, tip_entry_id, tip_seq,
           base_branch_id, base_seq) VALUES (?1, ?2, ?3, NULL, NULL)",
        [sqlight.text(branch_id), sqlight.text(id_text), sqlight.int(seq)],
        decode.dynamic,
      )
      |> result.replace(Nil)
  }
}

/// Inserts an entry reference row into the branch index table.
fn insert_index_row(
  conn: Connection,
  branch_id: String,
  id_text: String,
  seq: Seq,
  kind_text: String,
) -> Result(Nil, Fail) {
  run(
    conn,
    "INSERT INTO branch_entries(branch_id, entry_id, entry_seq, entry_type)
     VALUES (?1, ?2, ?3, ?4)",
    [
      sqlight.text(branch_id),
      sqlight.text(id_text),
      sqlight.int(seq),
      sqlight.text(kind_text),
    ],
    decode.dynamic,
  )
  |> result.replace(Nil)
}

// The newest compaction on the chained path: the windows partition the
// path in descending seq order, so the first window holding a compaction
// holds the newest one at or below the original cap.
/// Queries the most recent compaction entry on a branch.
fn newest_compaction(
  conn: Connection,
  windows: List(Window),
) -> Result(Option(Seq), Fail) {
  // Traverse windows searching for most recent compaction entry.
  case windows {
    [] -> Ok(None)
    [window, ..rest] -> {
      use own <- result.try(run(
        conn,
        "SELECT entry_seq FROM branch_entries
         WHERE branch_id = ?1 AND entry_type = 'compaction'
           AND entry_seq > ?2 AND entry_seq <= ?3
         ORDER BY entry_seq DESC LIMIT 1",
        [
          sqlight.text(window.branch_id),
          sqlight.int(window.lo),
          sqlight.int(window.hi),
        ],
        decode.at([0], decode.int),
      ))

      // Check whether current window contains a compaction entry.
      case own {
        [compaction_seq, ..] -> Ok(Some(compaction_seq))
        [] -> newest_compaction(conn, rest)
      }
    }
  }
}

// Copies the chained path's rows with floor < seq into `dest`, window by
// window.
/// Copies branch index window records from parent segments.
fn copy_windows(
  conn: Connection,
  dest: String,
  windows: List(Window),
  floor: Seq,
) -> Result(Nil, Fail) {
  case windows {
    [] -> Ok(Nil)
    [window, ..rest] ->
      case window.hi <= floor {
        // Windows descend: everything from here down is at or below the
        // floor and stays reachable through the base link instead.
        True -> Ok(Nil)
        False -> {
          use _ <- result.try(run(
            conn,
            "INSERT INTO branch_entries(branch_id, entry_id, entry_seq, entry_type)
             SELECT ?1, entry_id, entry_seq, entry_type FROM branch_entries
             WHERE branch_id = ?2 AND entry_seq > ?3 AND entry_seq <= ?4",
            [
              sqlight.text(dest),
              sqlight.text(window.branch_id),
              sqlight.int(int.max(window.lo, floor)),
              sqlight.int(window.hi),
            ],
            decode.dynamic,
          ))
          copy_windows(conn, dest, rest, floor)
        }
      }
  }
}

/// Resolves the base entry sequence for a branch segment.
fn base_of(
  conn: Connection,
  branch_id: String,
) -> Result(Option(#(String, Int)), Fail) {
  let base_decoder = {
    use base_id <- decode.field(0, decode.optional(decode.string))
    use base_seq <- decode.field(1, decode.optional(decode.int))
    decode.success(#(base_id, base_seq))
  }
  use rows <- result.try(run(
    conn,
    "SELECT base_branch_id, base_seq FROM branch_meta WHERE branch_id = ?1",
    [sqlight.text(branch_id)],
    base_decoder,
  ))

  // Decode base branch segment and base sequence.
  case rows {
    [#(Some(base_id), Some(base_seq))] -> Ok(Some(#(base_id, base_seq)))
    [#(None, None)] -> Ok(None)
    [] | [_] | [_, ..] ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.branch_index",
          on: branch_id,
          expected: "one branch_meta row with both or neither base fields",
          context: "inconsistent branch_meta",
        )),
      )
  }
}

// --- reads ---------------------------------------------------------------

/// Batch-fetches entries by identifier from SQLite.
fn do_get_entries(
  conn: Connection,
  entry_ids: List(EntryId),
) -> Result(Dict(EntryId, Entry), StorageError) {
  list.try_fold(over: entry_ids, from: dict.new(), with: fn(found, id) {
    let rows =
      run(
        conn,
        "SELECT payload FROM entries WHERE id = ?1",
        [sqlight.text(ids.entry_id_to_string(id))],
        decode.at([0], decode.bit_array),
      )
      |> result.map_error(fail_to_storage_error)
    use rows <- result.try(rows)

    // Parse entry from payload blob or accumulate existing.
    case rows {
      [] -> Ok(found)
      [payload, ..] -> {
        use entry <- result.map(
          entry_of_blob(payload) |> result.map_error(CorruptRow),
        )
        dict.insert(found, id, entry)
      }
    }
  })
}

/// Reads a register cell by namespace and key from SQLite.
fn do_get_register(
  conn: Connection,
  ns: RegisterNs,
  key: String,
  cache: register_cache.Cache,
) -> Result(#(Option(Register), register_cache.Cache), StorageError) {
  let cell_decoder = {
    use seq <- decode.field(0, decode.int)
    use value <- decode.field(1, decode.bit_array)
    decode.success(#(seq, value))
  }
  let rows =
    run(
      conn,
      "SELECT seq, value FROM registers WHERE ns = ?1 AND key = ?2",
      [sqlight.text(register.ns_to_string(ns)), sqlight.text(key)],
      cell_decoder,
    )
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)

  // Return cached register value or decode from queried blob.
  case rows {
    [] -> Ok(#(None, cache))
    [#(seq, blob), ..] -> {
      use #(value, cache) <- result.map(
        register_cache.read(cache, blob) |> result.map_error(CorruptRow),
      )
      #(Some(Register(value:, seq:)), cache)
    }
  }
}

/// Reads selected rows in a single SQLite statement snapshot.
///
/// The wrapper already bounds the keys. Missing cells produce no rows, and
/// every returned blob must decode before the actor publishes the result
/// and the updated cache. Empty input requires no SQLite statement.
fn do_get_registers(
  conn: Connection,
  ns: RegisterNs,
  keys: List(String),
  cache: register_cache.Cache,
) -> Result(#(Dict(String, Register), register_cache.Cache), StorageError) {
  // Empty requests do not need a SQLite statement.
  case keys {
    [] -> Ok(#(dict.new(), cache))
    _ -> {
      let decoder = {
        use key <- decode.field(0, decode.string)
        use seq <- decode.field(1, decode.int)
        use blob <- decode.field(2, decode.bit_array)
        decode.success(#(key, seq, blob))
      }

      // One query selects only requested rows, preserving SQLite snapshot scope.
      let #(statement, args) = register_query.selected(ns, keys)
      use rows <- result.try(
        run(conn, statement, args, decoder)
        |> result.map_error(fail_to_storage_error),
      )

      // Failed decoding discards the whole result and the tentative cache.
      list.try_fold(rows, #(dict.new(), cache), fn(acc, row) {
        let #(found, cache) = acc
        let #(key, seq, blob) = row
        use #(value, cache) <- result.map(
          register_cache.read(cache, blob) |> result.map_error(CorruptRow),
        )
        #(dict.insert(found, key, Register(value:, seq:)), cache)
      })
    }
  }
}

/// Queries register cells within a namespace, optionally prefix-filtered.
fn do_list_registers(
  conn: Connection,
  ns: RegisterNs,
  key_prefix: Option(String),
  cache: register_cache.Cache,
) -> Result(#(List(#(String, Register)), register_cache.Cache), StorageError) {
  let cell_decoder = {
    use key <- decode.field(0, decode.string)
    use seq <- decode.field(1, decode.int)
    use value <- decode.field(2, decode.bit_array)
    decode.success(#(key, seq, value))
  }
  let ns_arg = sqlight.text(register.ns_to_string(ns))

  // A prefix is a byte range over the primary key, not a pattern. SQLite's
  // `LIKE` folds ASCII case and stops reading at a NUL, so a scan for the
  // schedule `poll` would also return the marks of one named `Poll`, and a
  // caller deleting what it listed would delete both. The byte 0xFF
  // occurs in no UTF-8 text, so the prefix followed by it sorts after every key
  // that starts with the prefix and before every other key above it.
  let rows =
    case key_prefix {
      Some(prefix) ->
        run(
          conn,
          "SELECT key, seq, value FROM registers
           WHERE ns = ?1 AND key >= ?2 AND key < ?2 || CAST(x'FF' AS TEXT)
           ORDER BY key ASC",
          [ns_arg, sqlight.text(prefix)],
          cell_decoder,
        )
      None ->
        run(
          conn,
          "SELECT key, seq, value FROM registers WHERE ns = ?1 ORDER BY key ASC",
          [ns_arg],
          cell_decoder,
        )
    }
    |> result.map_error(fail_to_storage_error)

  use rows <- result.try(rows)
  use #(reversed, cache) <- result.map(
    list.try_fold(rows, #([], cache), fn(acc, row) {
      let #(reversed, cache) = acc
      let #(key, seq, blob) = row
      use #(value, cache) <- result.map(
        register_cache.read(cache, blob) |> result.map_error(CorruptRow),
      )
      #([#(key, Register(value:, seq:)), ..reversed], cache)
    }),
  )
  #(list.reverse(reversed), cache)
}

// The statement behind both entry inventory reads. They differ only in the
// columns they select, and sharing the filters, ordering and limit is what
// makes `scan_entry_heads` answer the same rows as `scan_entries` in the same
// order. Every shape orders by `seq`, so it is served from `ix_entry_seq`
// with no sort step.
/// Builds the SQL query string for session-wide entry scanning.
fn entry_scan_statement(
  columns: String,
  q: EntryScan,
) -> #(String, List(sqlight.Value)) {
  let #(clauses, arguments) =
    []
    |> add_clause(q.kind, fn(kind) {
      #("type = ?", sqlight.text(storage.kind_to_string(kind)))
    })
    |> add_clause(q.custom_type, fn(name) {
      #("custom_type = ?", sqlight.text(name))
    })
    |> add_clause(q.from_seq, fn(seq) { #("seq >= ?", sqlight.int(seq)) })
    |> add_clause(q.to_seq, fn(seq) { #("seq <= ?", sqlight.int(seq)) })
    |> finish_clauses
  let sql =
    "SELECT "
    <> columns
    <> " FROM entries"
    <> where_sql(clauses)
    <> " ORDER BY seq "
    <> direction_sql(q.order)
    <> limit_sql(q.limit)
  #(sql, arguments)
}

/// Scans entries matching scan criteria across the session.
fn do_scan_entries(
  conn: Connection,
  q: EntryScan,
) -> Result(List(Entry), StorageError) {
  let #(sql, arguments) = entry_scan_statement("payload", q)
  let rows =
    run(conn, sql, arguments, decode.at([0], decode.bit_array))
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)
  list.try_map(rows, fn(blob) {
    entry_of_blob(blob) |> result.map_error(CorruptRow)
  })
}

// The same rows as `do_scan_entries`, read from the three columns that
// already hold an entry's place in the tree, so no payload is read or
// decoded. A damaged id column is the same `CorruptRow` a damaged payload
// would be.
/// Scans lightweight entry head records without full payloads.
fn do_scan_entry_heads(
  conn: Connection,
  q: EntryScan,
) -> Result(List(EntryHead), StorageError) {
  let head_decoder = {
    use id <- decode.field(0, decode.string)
    use parent <- decode.field(1, decode.optional(decode.string))
    use seq <- decode.field(2, decode.int)
    decode.success(#(id, parent, seq))
  }
  let #(sql, arguments) = entry_scan_statement("id, parent_id, seq", q)
  let rows =
    run(conn, sql, arguments, head_decoder)
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)
  list.try_map(rows, fn(row) {
    let #(id_text, parent_text, seq) = row
    use id <- result.try(
      ids.parse_entry_id(id_text) |> result.map_error(CorruptRow),
    )

    // Parse optional parent entry identifier.
    use parent <- result.map(case parent_text {
      Some(text) ->
        ids.parse_entry_id(text)
        |> result.map(Some)
        |> result.map_error(CorruptRow)
      None -> Ok(None)
    })

    EntryHead(id:, parent:, seq:)
  })
}

/// Returns the query execution plan for entry head scans.
fn do_scan_entry_heads_plan(
  conn: Connection,
  q: EntryScan,
) -> Result(List(String), StorageError) {
  let #(sql, arguments) = entry_scan_statement("id, parent_id, seq", q)
  run(
    conn,
    "EXPLAIN QUERY PLAN " <> sql,
    arguments,
    decode.at([3], decode.string),
  )
  |> result.map_error(fail_to_storage_error)
}

/// Queries recorded usage rows according to scan parameters.
fn do_scan_usage(
  conn: Connection,
  q: UsageScan,
) -> Result(List(UsageRow), StorageError) {
  let row_decoder = {
    use id <- decode.field(0, decode.string)
    use seq <- decode.field(1, decode.int)
    use entry_id <- decode.field(2, decode.optional(decode.string))
    use adjustment <- decode.field(3, decode.int)
    use usage <- decode.field(4, decode.bit_array)
    use details <- decode.field(5, decode.optional(decode.bit_array))
    decode.success(#(id, seq, entry_id, adjustment, usage, details))
  }
  let #(clauses, arguments) =
    []
    |> add_clause(q.from_seq, fn(seq) { #("seq >= ?", sqlight.int(seq)) })
    |> add_clause(q.to_seq, fn(seq) { #("seq <= ?", sqlight.int(seq)) })
    |> finish_clauses
  let sql =
    "SELECT id, seq, entry_id, adjustment, usage, details FROM usage_ledger"
    <> where_sql(clauses)
    <> " ORDER BY seq "
    <> direction_sql(q.order)
    <> limit_sql(q.limit)
  let rows =
    run(conn, sql, arguments, row_decoder)
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)
  list.try_map(rows, fn(row) {
    usage_row_of_columns(row) |> result.map_error(CorruptRow)
  })
}

/// Constructs a UsageRow from queried database columns.
fn usage_row_of_columns(
  row: #(String, Int, Option(String), Int, BitArray, Option(BitArray)),
) -> Result(UsageRow, CorruptionReport) {
  let #(id_text, seq, entry_id_text, adjustment_int, usage_blob, details_blob) =
    row
  use id <- result.try(ids.parse_usage_id(id_text))

  // Parse optional associated entry identifier.
  use entry_id <- result.try(case entry_id_text {
    Some(text) -> result.map(ids.parse_entry_id(text), Some)
    None -> Ok(None)
  })

  // Parse boolean adjustment flag from integer column.
  use adjustment <- result.try(case adjustment_int {
    0 -> Ok(False)
    1 -> Ok(True)
    other ->
      Error(corruption.report(
        at: "storage/sqlite.scan_usage",
        on: id_text,
        expected: "adjustment 0 or 1",
        context: int.to_string(other),
      ))
  })

  use usage_json <- result.try(json_of_blob(usage_blob, id_text))
  use usage <- result.try(codec.decode_usage(usage_json))

  // Decode optional details JSON payload if present.
  use details <- result.map(case details_blob {
    Some(blob) -> result.map(json_of_blob(blob, id_text), Some)
    None -> Ok(None)
  })

  UsageRow(id:, seq:, entry_id:, adjustment:, usage:, details:)
}

/// Queries aggregate session statistics from SQLite.
fn do_stats(conn: Connection) -> Result(SessionStats, StorageError) {
  let stats_decoder = {
    use message_count <- decode.field(0, decode.int)
    use usage_blob <- decode.field(1, decode.bit_array)
    decode.success(#(message_count, usage_blob))
  }
  let rows =
    run(
      conn,
      "SELECT message_count, usage_payload FROM session",
      [],
      stats_decoder,
    )
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)

  // Decode session stats message count and usage totals.
  case rows {
    [#(message_count, usage_blob)] -> {
      use usage_json <- result.try(
        json_of_blob(usage_blob, "session.usage_payload")
        |> result.map_error(CorruptRow),
      )
      use usage <- result.map(
        codec.decode_usage(usage_json) |> result.map_error(CorruptRow),
      )
      SessionStats(message_count:, usage:)
    }
    [] | [_, ..] ->
      Error(
        CorruptRow(report: corruption.report(
          at: "storage/sqlite.stats",
          on: "session catalog",
          expected: "exactly one session row",
          context: int.to_string(list.length(rows)) <> " rows",
        )),
      )
  }
}

/// Explicitly renews the active writer lease timestamp.
fn do_renew_lease(state: ActorState, now: Int) -> Result(Nil, StorageError) {
  let renewed = {
    use Nil <- result.try(begin_immediate(state.conn))

    // Verify and renew writer lease timestamp.
    case check_and_renew_lease(state, now) {
      Ok(Nil) -> commit_sql(state.conn)
      Error(fail) -> {
        let _ = rollback(state.conn)
        Error(fail)
      }
    }
  }
  result.map_error(renewed, fail_to_storage_error)
}

// The catalog identity projection. Runs under the same
// `BEGIN IMMEDIATE` + lease check every other write takes: a handle that
// no longer owns the session must not stamp its idea of the identity
// onto the file. The register cells remain the truth either way, so a
// refusal here costs a repair on the next open and nothing else.
/// Records session identity and parent session linkage.
fn do_record_identity(
  state: ActorState,
  now: Int,
  session_id: String,
  parent_session_id: Option(String),
) -> Result(Nil, StorageError) {
  let recorded = {
    use Nil <- result.try(begin_immediate(state.conn))

    // Persist session identity and parent session linkage.
    case write_identity(state.conn, session_id, parent_session_id, state, now) {
      Ok(Nil) -> commit_sql(state.conn)
      Error(fail) -> {
        let _ = rollback(state.conn)
        Error(fail)
      }
    }
  }
  result.map_error(recorded, fail_to_storage_error)
}

/// Persists session identity into the session catalog row.
fn write_identity(
  conn: Connection,
  session_id: String,
  parent_session_id: Option(String),
  state: ActorState,
  now: Int,
) -> Result(Nil, Fail) {
  use Nil <- result.try(check_and_renew_lease(state, now))
  use rows <- result.try(run(
    conn,
    "SELECT metadata FROM session",
    [],
    decode.at([0], decode.optional(decode.bit_array)),
  ))
  use fields <- result.try(
    metadata_fields(list_head_or_none(rows))
    |> result.map_error(FailCorrupt),
  )
  let metadata =
    json.Object(list.key_set(
      fields,
      metadata_session_id_field,
      json.String(session_id),
    ))
  run(
    conn,
    "UPDATE session SET parent_session_id = ?1, metadata = ?2",
    [
      case parent_session_id {
        Some(parent) -> sqlight.text(parent)
        None -> sqlight.null()
      },
      blob_of_json(metadata),
    ],
    decode.dynamic,
  )
  |> result.replace(Nil)
}

// The catalog holds exactly one row; a file with none has nothing to
// project onto and reads as an absent metadata blob, which the UPDATE
// below then touches zero rows of.
fn list_head_or_none(rows: List(Option(BitArray))) -> Option(BitArray) {
  case rows {
    [metadata, ..] -> metadata
    [] -> None
  }
}

// --- branch scan ---------------------------------------------------------

// One segment window: rows with lo < seq <= hi belong to this segment on
// the scanned path.
type Window {
  Window(branch_id: String, lo: Seq, hi: Seq)
}

/// Executes an indexed branch scan over segmented windows.
fn do_scan_branch(
  conn: Connection,
  q: BranchScan,
) -> Result(List(Entry), StorageError) {
  let outcome = {
    let start_text = ids.entry_id_to_string(q.start)
    use start_rows <- result.try(run(
      conn,
      "SELECT seq FROM entries WHERE id = ?1",
      [sqlight.text(start_text)],
      decode.at([0], decode.int),
    ))

    // Lookup sequence number of scan start entry.
    use start_seq <- result.try(case start_rows {
      [seq, ..] -> Ok(seq)
      [] -> Error(FailUnknownEntry(id: q.start))
    })

    use covers <- result.try(run(
      conn,
      "SELECT branch_id FROM branch_entries
       WHERE entry_id = ?1 ORDER BY branch_id LIMIT 1",
      [sqlight.text(start_text)],
      decode.at([0], decode.string),
    ))

    // Lookup covering branch segment identifier.
    use cover_id <- result.try(case covers {
      [branch_id, ..] -> Ok(branch_id)
      [] ->
        Error(
          FailCorrupt(report: corruption.report(
            at: "storage/sqlite.scan_branch",
            on: start_text,
            expected: "the start entry to be present in the branch index",
            context: "no branch_entries row",
          )),
        )
    })

    use windows <- result.try(chain_windows(conn, cover_id, start_seq, [], []))

    // Resolve any stop to a seq boundary on the unfiltered path first
    // (the stop applies before the cursor), then clip the windows by
    // that boundary and the cursor so pages never fetch — or decode —
    // rows the pipeline would discard.
    use stop_bound <- result.try(resolve_stop(conn, windows, q))
    let clipped = clip_windows(windows, q.order, stop_bound, q.cursor)

    // Order clipped scan windows according to scan order.
    let ordered_windows = case q.order {
      // `windows` is built nearest-segment-first, which is descending
      // seq: exactly newest-first.
      NewestFirst -> clipped
      OldestFirst -> list.reverse(clipped)
    }

    use refined <- result.map(scan_windows(
      conn,
      ordered_windows,
      q,
      branch.new(q),
    ))
    branch.results(refined)
  }
  result.map_error(outcome, fail_to_storage_error)
}

// The seq of the entry the scan stops at, if any: the first row in scan
// order matching `stop_at_kind` or `stop_at_id`. Resolved via the index's
// denormalized `entry_type` (ix_be_type) and the `(branch_id, entry_id)`
// primary key, so no payload is touched.
/// Finds the sequence boundary where a branch scan should terminate.
fn resolve_stop(
  conn: Connection,
  windows: List(Window),
  q: BranchScan,
) -> Result(Option(Seq), Fail) {
  // Resolve sequence boundary matching stop-at-kind condition.
  use kind_seq <- result.try(case q.stop_at_kind {
    Some(kind) -> {
      // Order windows according to query scan direction.
      let ordered = case q.order {
        NewestFirst -> windows
        OldestFirst -> list.reverse(windows)
      }

      stop_kind_seq(conn, ordered, storage.kind_to_string(kind), q.order)
    }
    None -> Ok(None)
  })

  // Resolve sequence boundary matching stop-at-id condition.
  use id_seq <- result.try(case q.stop_at_id {
    Some(id) -> stop_id_seq(conn, windows, ids.entry_id_to_string(id))
    None -> Ok(None)
  })

  // The first stop in scan order wins: the largest matching seq when
  // scanning newest-first, the smallest when scanning oldest-first.
  case kind_seq, id_seq, q.order {
    None, None, _ -> Ok(None)
    Some(a), None, _ | None, Some(a), _ -> Ok(Some(a))
    Some(a), Some(b), NewestFirst -> Ok(Some(int.max(a, b)))
    Some(a), Some(b), OldestFirst -> Ok(Some(int.min(a, b)))
  }
}

/// Finds the sequence of an entry matching the stop-kind condition.
fn stop_kind_seq(
  conn: Connection,
  ordered: List(Window),
  kind_text: String,
  order: ScanOrder,
) -> Result(Option(Seq), Fail) {
  // Scan ordered windows for matching entry kind.
  case ordered {
    [] -> Ok(None)
    [window, ..rest] -> {
      // Choose sort direction matching scan order.
      let direction = case order {
        NewestFirst -> "DESC"
        OldestFirst -> "ASC"
      }

      use rows <- result.try(run(conn, "SELECT entry_seq FROM branch_entries
         WHERE branch_id = ?1 AND entry_type = ?2
           AND entry_seq > ?3 AND entry_seq <= ?4
         ORDER BY entry_seq " <> direction <> " LIMIT 1", [
        sqlight.text(window.branch_id),
        sqlight.text(kind_text),
        sqlight.int(window.lo),
        sqlight.int(window.hi),
      ], decode.at([0], decode.int)))

      // Return first matching sequence in window or search remaining windows.
      case rows {
        [seq, ..] -> Ok(Some(seq))
        [] -> stop_kind_seq(conn, rest, kind_text, order)
      }
    }
  }
}

/// Finds the sequence of an entry matching the stop-id condition.
fn stop_id_seq(
  conn: Connection,
  windows: List(Window),
  id_text: String,
) -> Result(Option(Seq), Fail) {
  // Scan windows for entry sequence matching stop identifier.
  case windows {
    [] -> Ok(None)
    [window, ..rest] -> {
      use rows <- result.try(run(
        conn,
        "SELECT entry_seq FROM branch_entries
         WHERE branch_id = ?1 AND entry_id = ?2",
        [sqlight.text(window.branch_id), sqlight.text(id_text)],
        decode.at([0], decode.int),
      ))

      // Check if entry sequence falls within window range.
      case rows {
        [seq, ..] if seq > window.lo && seq <= window.hi -> Ok(Some(seq))
        [_, ..] | [] -> stop_id_seq(conn, rest, id_text)
      }
    }
  }
}

// Clips windows so pages fetch only rows the pipeline can emit: rows on
// the stop side of the boundary and inside the cursor bound. The refine
// pipeline still applies both rules row-by-row; clipping is purely an
// I/O reduction.
/// Clips branch index window ranges to cursor and stop boundaries.
fn clip_windows(
  windows: List(Window),
  order: ScanOrder,
  stop_bound: Option(Seq),
  cursor: Option(Seq),
) -> List(Window) {
  list.filter_map(windows, fn(window) {
    // Compute clipped window bounds based on scan direction.
    let #(lo, hi) = case order {
      // Newest-first keeps seq >= stop and seq < cursor.
      NewestFirst -> {
        // Calculate lower bound for newest-first scan.
        let lo = case stop_bound {
          Some(stop) -> int.max(window.lo, stop - 1)
          None -> window.lo
        }

        // Calculate upper bound for newest-first scan.
        let hi = case cursor {
          Some(bound) -> int.min(window.hi, bound - 1)
          None -> window.hi
        }

        #(lo, hi)
      }

      // Oldest-first keeps seq <= stop and seq > cursor.
      OldestFirst -> {
        // Calculate upper bound for oldest-first scan.
        let hi = case stop_bound {
          Some(stop) -> int.min(window.hi, stop)
          None -> window.hi
        }

        // Calculate lower bound for oldest-first scan.
        let lo = case cursor {
          Some(bound) -> int.max(window.lo, bound)
          None -> window.lo
        }

        #(lo, hi)
      }
    }

    // Retain window only if clipped range is non-empty.
    case lo < hi {
      True -> Ok(Window(..window, lo:, hi:))
      False -> Error(Nil)
    }
  })
}

// The segment chain from the covering segment toward the root, as windows
// partitioning the path `(0, cap]` in descending seq order. A segment
// whose base boundary sits at or above the current cap contributes an
// empty window (skipped by consumers) and the cap flows through
// unchanged; a revisited branch id means the chain is cyclic, which is
// reported as corruption instead of looping forever.
/// Chains branch segments back toward the root to form scan windows.
fn chain_windows(
  conn: Connection,
  branch_id: String,
  cap: Seq,
  visited: List(String),
  accumulator: List(Window),
) -> Result(List(Window), Fail) {
  // Detect cycles in branch parent linkages.
  case list.contains(visited, branch_id) {
    True ->
      Error(
        FailCorrupt(report: corruption.report(
          at: "storage/sqlite.branch_index",
          on: branch_id,
          expected: "an acyclic base chain",
          context: "segment chain revisits " <> branch_id,
        )),
      )
    False -> {
      use base <- result.try(base_of(conn, branch_id))

      // Terminate at root segment or chain to parent base segment.
      case base {
        None ->
          Ok(list.reverse([Window(branch_id:, lo: 0, hi: cap), ..accumulator]))
        Some(#(base_id, base_seq)) -> {
          let lo = int.min(base_seq, cap)
          chain_windows(conn, base_id, lo, [branch_id, ..visited], [
            Window(branch_id:, lo:, hi: cap),
            ..accumulator
          ])
        }
      }
    }
  }
}

/// Iterates over window ranges refining entries through the scan pipeline.
fn scan_windows(
  conn: Connection,
  windows: List(Window),
  q: BranchScan,
  refined: branch.Refine,
) -> Result(branch.Refine, Fail) {
  // Check termination conditions for window traversal.
  case windows, refined.done {
    [], _ | _, True -> Ok(refined)
    [window, ..rest], False -> {
      use refined <- result.try(scan_window_pages(conn, window, q, refined))
      scan_windows(conn, rest, q, refined)
    }
  }
}

// The canonical segment page query. `CROSS JOIN` is load-bearing: it
// forces `branch_entries` to be the outer loop so the plan is a covering
// `ix_be_seq` search plus an `entries` primary-key probe, with no
// temporary sort. `scan_branch_plan` exposes the plan for CI assertions.
const segment_sql_desc =
  "SELECT e.payload
FROM branch_entries b CROSS JOIN entries e ON e.id = b.entry_id
WHERE b.branch_id = ?1 AND b.entry_seq > ?2 AND b.entry_seq <= ?3
ORDER BY b.entry_seq DESC LIMIT ?4"

const segment_sql_asc =
  "SELECT e.payload
FROM branch_entries b CROSS JOIN entries e ON e.id = b.entry_id
WHERE b.branch_id = ?1 AND b.entry_seq > ?2 AND b.entry_seq <= ?3
ORDER BY b.entry_seq ASC LIMIT ?4"

// Kinds are indexed from the immutable entry at insertion. Resolve stops on
// the unfiltered path first, then avoid fetching payloads the kind excludes.
const segment_kind_sql_desc =
  "SELECT e.payload
FROM branch_entries b CROSS JOIN entries e ON e.id = b.entry_id
WHERE b.branch_id = ?1 AND b.entry_seq > ?2 AND b.entry_seq <= ?3
  AND b.entry_type = ?5
ORDER BY b.entry_seq DESC LIMIT ?4"

const segment_kind_sql_asc =
  "SELECT e.payload
FROM branch_entries b CROSS JOIN entries e ON e.id = b.entry_id
WHERE b.branch_id = ?1 AND b.entry_seq > ?2 AND b.entry_seq <= ?3
  AND b.entry_type = ?5
ORDER BY b.entry_seq ASC LIMIT ?4"

/// Fetches paged entry rows within a single window range.
fn scan_window_pages(
  conn: Connection,
  window: Window,
  q: BranchScan,
  refined: branch.Refine,
) -> Result(branch.Refine, Fail) {
  // SQL applies kind filtering after stop/cursor clipping. Only a custom
  // type can still reject fetched rows, so other scans fetch at most their
  // remaining result limit rather than decoding an entire segment page.
  // Calculate maximum entries to fetch in this page batch.
  let fetch_cap = case q.custom_type, q.limit {
    None, Some(limit) -> int.min(page_size, int.max(limit - refined.count, 0))
    _, _ -> page_size
  }

  // Check if scan has finished or window range is exhausted.
  case refined.done || window.lo >= window.hi || fetch_cap <= 0 {
    True -> Ok(refined)
    False -> {
      // Select SQL query based on kind filtering and scan order.
      let sql = case q.kind, q.order {
        None, NewestFirst -> segment_sql_desc
        None, OldestFirst -> segment_sql_asc
        Some(_), NewestFirst -> segment_kind_sql_desc
        Some(_), OldestFirst -> segment_kind_sql_asc
      }

      let parameters = [
        sqlight.text(window.branch_id),
        sqlight.int(window.lo),
        sqlight.int(window.hi),
        sqlight.int(fetch_cap),
      ]

      // Append kind argument to parameters list if kind filter is active.
      let parameters = case q.kind {
        None -> parameters
        Some(kind) ->
          list.append(parameters, [sqlight.text(storage.kind_to_string(kind))])
      }

      use blobs <- result.try(run(
        conn,
        sql,
        parameters,
        decode.at([0], decode.bit_array),
      ))
      use entries <- result.try(
        list.try_map(blobs, fn(blob) {
          entry_of_blob(blob) |> result.map_error(FailCorrupt)
        }),
      )
      let refined = list.fold(over: entries, from: refined, with: branch.step)

      // The page came back under a `LIMIT fetch_cap`, so the only question
      // is whether it came back short — and a row at `fetch_cap - 1` settles
      // that without counting the page. `list.length` would walk every
      // decoded entry of every page to answer it, on the scan path.
      case list.drop(entries, fetch_cap - 1) {
        // Fewer rows than requested: the window is exhausted.
        [] -> Ok(refined)
        [_, ..] -> {
          // Advance window boundary past the last fetched entry.
          let window = case q.order, list.last(entries) {
            NewestFirst, Ok(last) -> Window(..window, hi: last.seq - 1)
            OldestFirst, Ok(last) -> Window(..window, lo: last.seq)
            _, Error(Nil) -> Window(..window, hi: window.lo)
          }

          scan_window_pages(conn, window, q, refined)
        }
      }
    }
  }
}

/// Returns the EXPLAIN QUERY PLAN analysis for branch queries.
fn do_scan_branch_plan(
  conn: Connection,
  order: ScanOrder,
) -> Result(List(String), StorageError) {
  // Select query plan query string matching scan order.
  let sql = case order {
    NewestFirst -> segment_sql_desc
    OldestFirst -> segment_sql_asc
  }

  run(
    conn,
    "EXPLAIN QUERY PLAN " <> sql,
    [sqlight.text("b1"), sqlight.int(0), sqlight.int(100), sqlight.int(50)],
    decode.at([3], decode.string),
  )
  |> result.map_error(fail_to_storage_error)
}

/// Queries branch index segment metadata for diagnostic inspection.
fn do_segments(conn: Connection) -> Result(List(Segment), StorageError) {
  let meta_decoder = {
    use branch_id <- decode.field(0, decode.string)
    use tip_entry_id <- decode.field(1, decode.string)
    use tip_seq <- decode.field(2, decode.int)
    use base_id <- decode.field(3, decode.optional(decode.string))
    use base_seq <- decode.field(4, decode.optional(decode.int))
    decode.success(#(branch_id, tip_entry_id, tip_seq, base_id, base_seq))
  }
  let rows =
    run(
      conn,
      "SELECT branch_id, tip_entry_id, tip_seq, base_branch_id, base_seq
       FROM branch_meta ORDER BY branch_id",
      [],
      meta_decoder,
    )
    |> result.map_error(fail_to_storage_error)
  use rows <- result.try(rows)
  list.try_map(rows, fn(row) {
    let #(branch_id, tip_entry_id, tip_seq, base_id, base_seq) = row

    // Construct Segment record with optional base linkage.
    case base_id, base_seq {
      Some(id), Some(seq) ->
        Ok(Segment(branch_id:, tip_entry_id:, tip_seq:, base: Some(#(id, seq))))
      None, None -> Ok(Segment(branch_id:, tip_entry_id:, tip_seq:, base: None))
      Some(_), None | None, Some(_) ->
        Error(
          CorruptRow(report: corruption.report(
            at: "storage/sqlite.segments",
            on: branch_id,
            expected: "both or neither base fields",
            context: "inconsistent branch_meta",
          )),
        )
    }
  })
}

// --- SQL plumbing --------------------------------------------------------

/// Executes a raw SQL statement against the connection, returning Fail on error.
fn run(
  conn: Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: Decoder(row),
) -> Result(List(row), Fail) {
  sqlight.query(sql, on: conn, with: arguments, expecting: decoder)
  |> result.map_error(FailSql)
}

fn begin_immediate(conn: Connection) -> Result(Nil, Fail) {
  sqlight.exec("BEGIN IMMEDIATE", on: conn) |> result.map_error(FailSql)
}

fn commit_sql(conn: Connection) -> Result(Nil, Fail) {
  sqlight.exec("COMMIT", on: conn) |> result.map_error(FailSql)
}

fn rollback(conn: Connection) -> Result(Nil, Fail) {
  sqlight.exec("ROLLBACK", on: conn) |> result.map_error(FailSql)
}

/// Maps internal Fail error variants to public StorageError values.
fn fail_to_storage_error(fail: Fail) -> StorageError {
  case fail {
    FailSql(error) ->
      BackendFault(reason: "sqlite: " <> describe_sqlight(error))
    FailCorrupt(report) -> CorruptRow(report:)
    FailStale(_) -> BackendFault(reason: "unexpected stale expectation")
    FailLease(held_by:) -> BackendFault(reason: tx.describe_lease_loss(held_by))
    FailUnknownEntry(id) -> UnknownEntry(id:)
  }
}

fn describe_sqlight(error: sqlight.Error) -> String {
  let sqlight.SqlightError(code:, message:, offset: _) = error
  int.to_string(sqlight.error_code_to_int(code)) <> " " <> message
}

fn blob_of_json(value: JsonValue) -> sqlight.Value {
  sqlight.blob(bit_array.from_string(json_codec.to_string(value)))
}

/// Decodes a UTF-8 JSON bit array into parsed JsonValue.
fn json_of_blob(
  blob: BitArray,
  subject: String,
) -> Result(JsonValue, CorruptionReport) {
  case bit_array.to_string(blob) {
    Ok(text) -> json_codec.parse(text)
    Error(Nil) ->
      Error(corruption.report(
        at: "storage/sqlite.decode",
        on: subject,
        expected: "utf-8 json payload",
        context: "invalid utf-8",
      ))
  }
}

fn entry_of_blob(blob: BitArray) -> Result(Entry, CorruptionReport) {
  use value <- result.try(json_of_blob(blob, "entry payload"))
  codec.decode_entry(value)
}

// --- dynamic WHERE clause assembly ---------------------------------------

/// Appends a filter clause to an accumulator of SQL query clauses.
fn add_clause(
  clauses: List(#(String, sqlight.Value)),
  value: Option(a),
  make: fn(a) -> #(String, sqlight.Value),
) -> List(#(String, sqlight.Value)) {
  case value {
    Some(inner) -> [make(inner), ..clauses]
    None -> clauses
  }
}

// Clauses are accumulated in reverse; restore write order so the plain
// `?` placeholders line up with the argument list positionally.
/// Combines accumulated filter clauses into a WHERE clause string.
fn finish_clauses(
  clauses: List(#(String, sqlight.Value)),
) -> #(List(String), List(sqlight.Value)) {
  let ordered = list.reverse(clauses)
  #(
    list.map(ordered, fn(clause) { clause.0 }),
    list.map(ordered, fn(clause) { clause.1 }),
  )
}

fn where_sql(clauses: List(String)) -> String {
  case clauses {
    [] -> ""
    _ -> " WHERE " <> string.join(clauses, with: " AND ")
  }
}

fn direction_sql(order: ScanOrder) -> String {
  case order {
    NewestFirst -> "DESC"
    OldestFirst -> "ASC"
  }
}

// A non-positive limit must return no rows (the shared scan contract —
// see `storage.EntryScan`/`storage.UsageScan`). SQLite itself treats a
// negative LIMIT as "no limit at all", the opposite meaning, so clamp
// before it reaches the SQL text.
/// Constructs the SQL LIMIT clause string for bounded queries.
fn limit_sql(limit: Option(Int)) -> String {
  case limit {
    Some(n) if n > 0 -> " LIMIT " <> int.to_string(n)
    Some(_) -> " LIMIT 0"
    None -> ""
  }
}
