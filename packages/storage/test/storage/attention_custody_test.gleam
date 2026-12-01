//// The attention row follows the session's custody (protocol-change/122,
//// addendum).
////
//// A session's attention row is a cache of records this catalogue's daemon
//// serves. Once a session has moved to another machine the row is stale on
//// this one, and a write the registry had already queued must not bring it
//// back. These tests state the rule by example, race two connections on one
//// file, and check a generated history of writes, moves, cancels, imports and
//// deletes against a separate model.
////
//// ## What must hold
////
//// 1. `finish_move` removes the row, and a repeat of the same finish is
////    still `Ok` and still leaves no row.
//// 2. A write for a `Moved` session answers `Ok(Nil)`, stores nothing and
////    moves no revision.
//// 3. A session that is `Moving`, `Resident` or `Imported` takes writes, and
////    a cancelled move keeps its row.
//// 4. An import, as a new session or as a return, starts with no row.
//// 5. Another session's row is never touched.
////
//// ## Flow
////
//// The examples come first, then the two-connection tests, then the
//// generated model: `spec` → `execute` → `step` → `audit`.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import parrot/dev
import qcheck
import sqlight
import statem
import storage/catalogue.{type Catalogue}
import support/insight_fixtures as fx

fn summary(n: Int) -> catalogue.AttentionSummary {
  catalogue.AttentionSummary(
    pending_approvals: n,
    open_asks: 0,
    open_finds: 0,
    oldest_open_at: None,
    updated_at: n,
  )
}

/// How many attention rows the table holds for `id`, read around
/// `catalogue.attention`, which hides the row of a moved session.
fn stored(store: Catalogue, id: String) -> Int {
  let assert Ok([count]) =
    catalogue.query(store, #(
      "SELECT COUNT(*) FROM catalogue_session_attention WHERE session_id = ?",
      [dev.ParamString(id)],
      decode.at([0], decode.int),
    ))
    as "the table is counted"
  count
}

fn revision(store: Catalogue) -> Int {
  let assert Ok(page) = catalogue.page(store, after: "")
    as "the catalogue lists a page"
  page.revision
}

pub fn a_finished_move_removes_the_row_and_a_repeat_finish_still_works_test() {
  let assert #(store, [moved, other]) =
    fx.open_with_sessions(fx.path("att-finish"), 2, 5100)
  assert catalogue.record_attention(store, moved.id, summary(1)) == Ok(Nil)
  assert catalogue.record_attention(store, other.id, summary(2)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(store, moved.id, op: "move-1", to: "desk")

  // The row stays while the move is under way.
  assert catalogue.attention(store, moved.id) == Ok(Some(summary(1)))
  let assert Ok(catalogue.Moved(..)) =
    catalogue.finish_move(store, moved.id, op: "move-1")
  assert catalogue.attention(store, moved.id) == Ok(None)
  assert stored(store, moved.id) == 0

  // A repeat of the finish answers the stored custody and changes nothing,
  // and the other session's row is never touched.
  let after = revision(store)
  let assert Ok(catalogue.Moved(..)) =
    catalogue.finish_move(store, moved.id, op: "move-1")
  assert catalogue.attention(store, moved.id) == Ok(None)
  assert revision(store) == after
  assert catalogue.attention(store, other.id) == Ok(Some(summary(2)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_late_write_after_the_move_finished_stores_nothing_test() {
  let assert #(store, [moved, other]) =
    fx.open_with_sessions(fx.path("att-late"), 2, 5200)
  let assert Ok(_) =
    catalogue.begin_move(store, moved.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, moved.id, op: "move-1")

  // The write the registry had queued before the move finished is a no-op,
  // is not an error and moves no revision.
  let before = revision(store)
  assert catalogue.record_attention(store, moved.id, summary(3)) == Ok(Nil)
  assert catalogue.attention(store, moved.id) == Ok(None)
  assert stored(store, moved.id) == 0
  assert catalogue.attention_for(store, [moved.id, other.id]) == Ok([])
  assert revision(store) == before

  // A real database error is still an error: an unregistered session.
  let assert Error(catalogue.Database(_)) =
    catalogue.record_attention(store, "no-such-session", summary(1))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_cancelled_move_keeps_the_row_and_a_moving_session_takes_writes_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("att-abort"), 1, 5300)
  assert catalogue.record_attention(store, record.id, summary(1)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")

  // A write while the move can still be cancelled lands.
  assert catalogue.record_attention(store, record.id, summary(2)) == Ok(Nil)
  assert catalogue.attention(store, record.id) == Ok(Some(summary(2)))
  let assert Ok(catalogue.Resident) =
    catalogue.abort_move(store, record.id, op: "move-1")
  assert catalogue.attention(store, record.id) == Ok(Some(summary(2)))
  assert catalogue.record_attention(store, record.id, summary(3)) == Ok(Nil)
  assert catalogue.attention(store, record.id) == Ok(Some(summary(3)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_write_while_moving_is_cleared_when_the_move_finishes_test() {
  let assert #(store, [record]) =
    fx.open_with_sessions(fx.path("att-moving-finish"), 1, 5400)
  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  assert catalogue.record_attention(store, record.id, summary(4)) == Ok(Nil)
  assert catalogue.attention(store, record.id) == Ok(Some(summary(4)))
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  assert catalogue.attention(store, record.id) == Ok(None)
  assert stored(store, record.id) == 0
  assert catalogue.close(store) == Ok(Nil)
}

pub fn an_imported_session_starts_with_no_row_and_then_takes_writes_test() {
  let assert #(store, [fresh, other]) =
    fx.open_with_sessions(fx.path("att-import-new"), 2, 5500)

  // A registration with a row from an earlier life here is imported as new.
  assert catalogue.record_attention(store, fresh.id, summary(1)) == Ok(Nil)
  assert catalogue.record_attention(store, other.id, summary(2)) == Ok(Nil)
  let assert Ok(catalogue.Imported(..)) =
    catalogue.import_session(store, fresh.id, op: "in-1", from: "desk")
  assert catalogue.attention(store, fresh.id) == Ok(None)
  assert stored(store, fresh.id) == 0
  assert catalogue.attention(store, other.id) == Ok(Some(summary(2)))

  // A repeat of the same import keeps what was rebuilt since.
  assert catalogue.record_attention(store, fresh.id, summary(3)) == Ok(Nil)
  let assert Ok(catalogue.Imported(..)) =
    catalogue.import_session(store, fresh.id, op: "in-1", from: "desk")
  assert catalogue.attention(store, fresh.id) == Ok(Some(summary(3)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_session_that_comes_back_starts_with_no_row_and_then_takes_writes_test() {
  let assert #(store, [record, other]) =
    fx.open_with_sessions(fx.path("att-import-back"), 2, 5600)
  assert catalogue.record_attention(store, other.id, summary(9)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(store, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, record.id, op: "move-1")
  assert catalogue.record_attention(store, record.id, summary(5)) == Ok(Nil)
  let assert Ok(catalogue.Imported(..)) =
    catalogue.import_session(store, record.id, op: "back-1", from: "desk")
  assert catalogue.attention(store, record.id) == Ok(None)
  assert stored(store, record.id) == 0
  assert catalogue.record_attention(store, record.id, summary(6)) == Ok(Nil)
  assert catalogue.attention(store, record.id) == Ok(Some(summary(6)))
  assert catalogue.attention(store, other.id) == Ok(Some(summary(9)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn deleting_a_session_removes_its_row_and_no_other_test() {
  let assert #(store, [gone, kept]) =
    fx.open_with_sessions(fx.path("att-delete"), 2, 5700)
  assert catalogue.record_attention(store, gone.id, summary(1)) == Ok(Nil)
  assert catalogue.record_attention(store, kept.id, summary(2)) == Ok(Nil)
  assert catalogue.delete(store, gone.id) == Ok(gone)
  assert catalogue.attention(store, gone.id) == Ok(None)
  assert catalogue.attention(store, kept.id) == Ok(Some(summary(2)))
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_row_a_moved_session_kept_from_before_the_fix_is_not_read_test() {
  let path = fx.path("att-stale")
  let assert #(store, [moved, resident]) = fx.open_with_sessions(path, 2, 5750)
  assert catalogue.record_attention(store, resident.id, summary(7)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(store, moved.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, moved.id, op: "move-1")
  assert catalogue.close(store) == Ok(Nil)

  // A catalogue written before the fix could hold a row for a moved session.
  let assert Ok(old) = sqlight.open(path) as "the fixture connection opens"
  assert sqlight.exec(
      "INSERT INTO catalogue_session_attention VALUES ('"
        <> moved.id
        <> "', 3, 0, 0, NULL, 3)",
      on: old,
    )
    == Ok(Nil)
  assert sqlight.close(old) == Ok(Nil)

  // Neither read shows it, and the resident session's row is still shown.
  let assert Ok(store) = catalogue.open(path)
  assert catalogue.attention(store, moved.id) == Ok(None)
  assert catalogue.attention_for(store, [moved.id, resident.id])
    == Ok([#(resident.id, summary(7))])

  // Coming back starts clean, with the stale row gone.
  assert stored(store, moved.id) == 1
  let assert Ok(_) =
    catalogue.import_session(store, moved.id, op: "back-1", from: "desk")
  assert catalogue.attention(store, moved.id) == Ok(None)
  assert stored(store, moved.id) == 0
  assert catalogue.close(store) == Ok(Nil)
}

// --- two connections on one file --------------------------------------------

pub fn a_write_then_the_finish_on_another_connection_leaves_no_row_test() {
  let path = fx.path("att-race-write-first")
  let assert #(writer, [record]) = fx.open_with_sessions(path, 1, 5800)
  let assert Ok(mover) = catalogue.open(path)
  let assert Ok(_) =
    catalogue.begin_move(mover, record.id, op: "move-1", to: "desk")
  assert catalogue.record_attention(writer, record.id, summary(1)) == Ok(Nil)
  let assert Ok(_) = catalogue.finish_move(mover, record.id, op: "move-1")
  assert catalogue.attention(writer, record.id) == Ok(None)
  assert stored(writer, record.id) == 0
  assert catalogue.close(writer) == Ok(Nil)
  assert catalogue.close(mover) == Ok(Nil)
}

pub fn the_finish_then_a_write_on_another_connection_leaves_no_row_test() {
  let path = fx.path("att-race-finish-first")
  let assert #(writer, [record]) = fx.open_with_sessions(path, 1, 5900)
  let assert Ok(mover) = catalogue.open(path)
  assert catalogue.record_attention(writer, record.id, summary(1)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(mover, record.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(mover, record.id, op: "move-1")

  // The writer's connection holds no stale view of the custody.
  assert catalogue.record_attention(writer, record.id, summary(2)) == Ok(Nil)
  assert catalogue.attention(mover, record.id) == Ok(None)
  assert stored(mover, record.id) == 0
  assert catalogue.close(writer) == Ok(Nil)
  assert catalogue.close(mover) == Ok(Nil)
}

pub fn a_writer_looping_while_another_connection_finishes_the_move_test() {
  let path = fx.path("att-race-loop")
  let assert #(setup, [record]) = fx.open_with_sessions(path, 1, 6000)
  let assert Ok(_) =
    catalogue.begin_move(setup, record.id, op: "move-1", to: "desk")
  assert catalogue.close(setup) == Ok(Nil)

  // The writer writes a few hundred times while the finish lands somewhere
  // among them. Whichever write it was, the file ends with no row, and no
  // write fails. This does not prove that the custody is read in the same
  // transaction as the write: the finish often completes before the writer has
  // started, and a writer that read the custody first would pass whenever it
  // did. `a_writer_waiting_for_the_lock_reads_the_custody_after_it_test` is the
  // test that holds the writer at the lock.
  let done = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let assert Ok(store) = catalogue.open(path)
      let results =
        list.index_map(list.repeat(Nil, 300), fn(_, n) {
          catalogue.record_attention(store, record.id, summary(n + 1))
        })
      let _ = catalogue.close(store)
      process.send(done, results)
    })
  let assert Ok(mover) = catalogue.open(path)
  let assert Ok(_) = catalogue.finish_move(mover, record.id, op: "move-1")
  let assert Ok(results) = process.receive(done, 60_000) as "the writer reports"
  assert list.all(results, fn(result) { result == Ok(Nil) })
  assert catalogue.attention(mover, record.id) == Ok(None)
  assert stored(mover, record.id) == 0
  assert catalogue.close(mover) == Ok(Nil)
}

/// How long the test leaves the writer waiting at the lock before the move is
/// finished. The writer needs a message send and a function call to reach the
/// lock, which takes microseconds, and gives up only after the connection's
/// five-second busy timeout, so 200 ms is far above the first and far below the
/// second. If a loaded machine were slow enough that the writer had not reached
/// the lock yet, it would find the custody `Moved` either way and the test
/// would pass without having tested the ordering. It cannot fail for that
/// reason.
const lock_wait_ms = 200

pub fn a_writer_waiting_for_the_lock_reads_the_custody_after_it_test() {
  let path = fx.path("att-lock-wait")
  let assert #(setup, [record]) = fx.open_with_sessions(path, 1, 6100)
  assert catalogue.record_attention(setup, record.id, summary(1)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(setup, record.id, op: "move-1", to: "desk")
  assert catalogue.close(setup) == Ok(Nil)

  // A second connection takes the write lock and keeps it, as a mover does
  // while it finishes the move. The catalogue is in WAL mode, so the writer
  // can still open and read while the lock is held.
  let assert Ok(raw) = sqlight.open(path) as "the mover's connection opens"
  let locked = sqlight.exec("BEGIN IMMEDIATE", on: raw)

  // The writer says it is about to write, then writes. Its statement has to
  // wait for the lock, so the custody it sees depends on whether it reads
  // before waiting or after.
  let about_to_write = process.new_subject()
  let wrote = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let assert Ok(store) = catalogue.open(path) as "the writer's catalogue"
      process.send(about_to_write, Nil)
      let result = catalogue.record_attention(store, record.id, summary(9))
      let _ = catalogue.close(store)
      process.send(wrote, result)
    })
  let announced = process.receive(about_to_write, 10_000)
  process.sleep(lock_wait_ms)

  // The move finishes in the transaction that holds the lock: the row says
  // `moved` and the attention row goes, as `finish_move` does both.
  let finished =
    sqlight.exec(
      "UPDATE catalogue_session_moves SET state = 'moved' WHERE session_id = '"
        <> record.id
        <> "'",
      on: raw,
    )
  let deleted =
    sqlight.exec(
      "DELETE FROM catalogue_session_attention WHERE session_id = '"
        <> record.id
        <> "'",
      on: raw,
    )
  let committed = sqlight.exec("COMMIT", on: raw)
  let written = process.receive(wrote, 10_000)

  // Every connection is closed before any check can stop the test.
  let raw_closed = sqlight.close(raw)
  let assert Ok(reader) = catalogue.open(path) as "the reader's catalogue"
  let rows = stored(reader, record.id)
  let custody = catalogue.custody(reader, record.id)
  let reader_closed = catalogue.close(reader)

  assert locked == Ok(Nil)
  assert announced == Ok(Nil)
  assert finished == Ok(Nil)
  assert deleted == Ok(Nil)
  assert committed == Ok(Nil)
  assert raw_closed == Ok(Nil)
  assert reader_closed == Ok(Nil)
  assert custody == Ok(catalogue.Moved(op: "move-1", to: "desk"))

  // With the custody read after the lock, the writer saw `Moved` and wrote
  // nothing. Read before it, the writer saw `Moving` and saved a row.
  assert written == Ok(Ok(Nil))
  assert rows == 0
}

// --- a damaged move row ------------------------------------------------------

/// How the damaged session's move row is broken. The table's CHECK keeps the
/// state to the three words, so the damage is a peer outside the
/// orchestrator-name grammar, which the table accepts (one to 64 bytes) and
/// `decode_custody` refuses.
type Damage {
  /// The session is in a move when its row breaks.
  DamagedMoving

  /// The row says the session has moved when it breaks.
  DamagedMoved
}

/// One catalogue with a session that serves here, one that moved away and one
/// whose move row is damaged. Each of them has an attention row.
type World {
  World(store: Catalogue, resident: String, moved: String, damaged: String)
}

fn world(name: String, damage: Damage, seed: Int) -> World {
  let path = fx.path(name)
  let assert #(store, [resident, moved, damaged]) =
    fx.open_with_sessions(path, 3, seed)
  assert catalogue.record_attention(store, resident.id, summary(1)) == Ok(Nil)
  let assert Ok(_) =
    catalogue.begin_move(store, moved.id, op: "move-1", to: "desk")
  let assert Ok(_) = catalogue.finish_move(store, moved.id, op: "move-1")
  let assert Ok(_) =
    catalogue.begin_move(store, damaged.id, op: "move-2", to: "desk")
  assert catalogue.record_attention(store, damaged.id, summary(3)) == Ok(Nil)
  case damage {
    DamagedMoving -> Nil
    DamagedMoved -> {
      let assert Ok(_) = catalogue.finish_move(store, damaged.id, op: "move-2")
      Nil
    }
  }

  // Rows an older catalogue left for the sessions that moved, and then the
  // damage, written on a connection of its own.
  let assert Ok(raw) = sqlight.open(path) as "the damaging connection opens"
  let stale = fn(id: String, n: Int) {
    assert sqlight.exec(
        "INSERT OR REPLACE INTO catalogue_session_attention VALUES ('"
          <> id
          <> "', "
          <> int.to_string(n)
          <> ", 0, 0, NULL, "
          <> int.to_string(n)
          <> ")",
        on: raw,
      )
      == Ok(Nil)
  }
  stale(moved.id, 2)
  stale(damaged.id, 3)
  assert sqlight.exec(
      "UPDATE catalogue_session_moves SET peer = 'Bad Peer' WHERE session_id = '"
        <> damaged.id
        <> "'",
      on: raw,
    )
    == Ok(Nil)
  assert sqlight.close(raw) == Ok(Nil)
  assert stored(store, resident.id) == 1
  assert stored(store, moved.id) == 1
  assert stored(store, damaged.id) == 1
  World(store:, resident: resident.id, moved: moved.id, damaged: damaged.id)
}

fn orders(a: String, b: String, c: String) -> List(List(String)) {
  [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]]
}

pub fn a_damaged_move_row_leaves_out_only_its_own_session_test() {
  list.each([#(DamagedMoving, 6200), #(DamagedMoved, 6300)], fn(case_) {
    let World(store:, resident:, moved:, damaged:) =
      world("att-damaged", case_.0, case_.1)

    // The session whose row is damaged might have moved, so its counts are
    // never returned, and the one with a readable row still is, whichever
    // place it is asked in.
    list.each(orders(resident, moved, damaged), fn(ids) {
      assert catalogue.attention_for(store, ids)
        == Ok([#(resident, summary(1))])
    })
    assert catalogue.attention_for(store, [damaged]) == Ok([])
    assert catalogue.close(store) == Ok(Nil)
  })
}

pub fn the_single_read_still_fails_on_a_damaged_move_row_test() {
  list.each([#(DamagedMoving, 6400), #(DamagedMoved, 6500)], fn(case_) {
    let World(store:, resident:, moved:, damaged:) =
      world("att-damaged-single", case_.0, case_.1)
    let assert Error(catalogue.Invalid(_)) = catalogue.attention(store, damaged)
    assert catalogue.attention(store, resident) == Ok(Some(summary(1)))
    assert catalogue.attention(store, moved) == Ok(None)
    assert catalogue.close(store) == Ok(Nil)
  })
}

pub fn damaged_counts_still_fail_the_whole_read_test() {
  let path = fx.path("att-damaged-counts")
  let assert #(store, [broken, healthy]) = fx.open_with_sessions(path, 2, 6600)
  assert catalogue.record_attention(store, broken.id, summary(1)) == Ok(Nil)
  assert catalogue.record_attention(store, healthy.id, summary(2)) == Ok(Nil)

  // The column takes text where it is declared an integer, and the CHECK that
  // keeps a count from being negative lets it through.
  let assert Ok(raw) = sqlight.open(path) as "the damaging connection opens"
  assert sqlight.exec(
      "UPDATE catalogue_session_attention SET open_asks = 'many' WHERE session_id = '"
        <> broken.id
        <> "'",
      on: raw,
    )
    == Ok(Nil)
  assert sqlight.close(raw) == Ok(Nil)

  // Not a custody problem, so it is not left out: the read fails, in either
  // order, with the error the single read gives.
  let assert Error(error) = catalogue.attention(store, broken.id)
  assert catalogue.attention(store, healthy.id) == Ok(Some(summary(2)))
  assert catalogue.attention_for(store, [broken.id, healthy.id]) == Error(error)
  assert catalogue.attention_for(store, [healthy.id, broken.id]) == Error(error)
  assert catalogue.close(store) == Ok(Nil)
}

pub fn a_custody_read_that_fails_for_another_reason_fails_the_read_test() {
  let path = fx.path("att-no-moves-table")
  let assert #(store, [record]) = fx.open_with_sessions(path, 1, 6700)
  assert catalogue.record_attention(store, record.id, summary(1)) == Ok(Nil)

  // The move table goes, so the row is read and the custody read cannot be.
  // That is a database failure, not a move row that breaks its grammar, so
  // neither read may answer as if the session had no counts to show.
  let assert Ok(raw) = sqlight.open(path) as "the damaging connection opens"
  let dropped = sqlight.exec("DROP TABLE catalogue_session_moves", on: raw)
  assert sqlight.close(raw) == Ok(Nil)
  assert dropped == Ok(Nil)
  let assert Error(catalogue.Database(_)) =
    catalogue.attention(store, record.id)
  let assert Error(catalogue.Database(_)) =
    catalogue.attention_for(store, [record.id])
  assert catalogue.close(store) == Ok(Nil)
}

// --- a generated history against a model -------------------------------------

const sequence_count = 60

const sequence_length = 40

/// Fixed seeds, so the gate is the same gate on every machine.
const sequence_seeds = [3301, 8142, 5527]

/// Where a session is, as the model sees it.
type Where {
  Here
  Moving
  Away
  Back
}

/// One slot of the model: whether the registration exists, where the session
/// is, how many ops it has used (each op name is new), and the row.
type Slot {
  Slot(registered: Bool, at: Where, ops: Int, row: Option(Int))
}

type Model {
  Model(slots: Dict(Int, Slot))
}

type Command {
  Register(slot: Int)
  Write(slot: Int, n: Int)
  BeginMove(slot: Int)
  FinishMove(slot: Int)
  AbortMove(slot: Int)
  ImportNew(slot: Int)
  ImportBack(slot: Int)
  Delete(slot: Int)
  Reopen
}

/// What a command answers, reduced to what the model can state.
type Answer {
  Accepted
  Refused
  Nothing
}

type Sut {
  Sut(store: Catalogue, path: String)
}

fn slots() -> List(Int) {
  [0, 1, 2]
}

fn empty() -> Model {
  Model(
    slots: dict.from_list(
      list.map(slots(), fn(slot) {
        #(slot, Slot(registered: False, at: Here, ops: 0, row: None))
      }),
    ),
  )
}

fn slot_of(model: Model, slot: Int) -> Slot {
  let assert Ok(found) = dict.get(model.slots, slot)
  found
}

fn put(model: Model, slot: Int, value: Slot) -> Model {
  Model(slots: dict.insert(model.slots, slot, value))
}

fn op_of(slot: Int, ops: Int) -> String {
  "op" <> int.to_string(slot) <> "n" <> int.to_string(ops)
}

/// The model: the answer a command must give and the state it leaves.
fn step(model: Model, command: Command) -> #(Answer, Model) {
  case command {
    Reopen -> #(Nothing, model)
    Register(slot:) -> {
      let held = slot_of(model, slot)
      #(Nothing, put(model, slot, Slot(..held, registered: True)))
    }
    Write(slot:, n:) -> {
      let held = slot_of(model, slot)
      case held.registered, held.at {
        False, _ -> #(Refused, model)
        True, Away -> #(Accepted, model)
        True, Here | True, Moving | True, Back -> #(
          Accepted,
          put(model, slot, Slot(..held, row: Some(n))),
        )
      }
    }
    BeginMove(slot:) -> {
      let held = slot_of(model, slot)
      case held.registered, held.at {
        True, Here | True, Back -> #(
          Accepted,
          put(model, slot, Slot(..held, at: Moving, ops: held.ops + 1)),
        )
        _, _ -> #(Refused, model)
      }
    }
    FinishMove(slot:) -> {
      let held = slot_of(model, slot)
      case held.at {
        Moving -> #(
          Accepted,
          put(model, slot, Slot(..held, at: Away, row: None)),
        )

        // A repeat of the finish that moved it answers the stored custody.
        Away -> #(Accepted, model)
        Here | Back -> #(Refused, model)
      }
    }
    AbortMove(slot:) -> {
      let held = slot_of(model, slot)
      case held.registered, held.at {
        True, Moving -> #(Accepted, put(model, slot, Slot(..held, at: Here)))

        // An abort of a session that is not moving answers `Resident`.
        True, Here -> #(Accepted, model)
        _, _ -> #(Refused, model)
      }
    }
    ImportNew(slot:) | ImportBack(slot:) -> {
      let held = slot_of(model, slot)
      case held.registered, held.at {
        True, Here | True, Away -> #(
          Accepted,
          put(model, slot, Slot(..held, at: Back, ops: held.ops + 1, row: None)),
        )
        _, _ -> #(Refused, model)
      }
    }
    Delete(slot:) -> {
      let held = slot_of(model, slot)
      case held.registered, held.at {
        True, Here | True, Back -> #(
          Accepted,
          put(
            model,
            slot,
            Slot(registered: False, at: Here, ops: held.ops, row: None),
          ),
        )
        True, Moving | True, Away -> #(Refused, model)
        False, _ -> #(Refused, model)
      }
    }
  }
}

fn registration(slot: Int) -> catalogue.Registration {
  fx.registration(7000 + slot)
}

fn perform(sut: Sut, model: Model, command: Command) -> Answer {
  let store = sut.store
  let held = fn(slot) { slot_of(model, slot) }
  let outcome = fn(result: Result(a, catalogue.Error)) {
    case result {
      Ok(_) -> Accepted
      Error(_) -> Refused
    }
  }
  case command {
    Reopen -> Nothing
    Register(slot:) -> {
      let _ = catalogue.reserve(store, registration(slot))
      Nothing
    }
    Write(slot:, n:) ->
      outcome(catalogue.record_attention(
        store,
        registration(slot).id,
        summary(n),
      ))
    BeginMove(slot:) ->
      outcome(catalogue.begin_move(
        store,
        registration(slot).id,
        op: op_of(slot, held(slot).ops + 1),
        to: "desk",
      ))
    FinishMove(slot:) ->
      outcome(catalogue.finish_move(
        store,
        registration(slot).id,
        op: op_of(slot, held(slot).ops),
      ))
    AbortMove(slot:) ->
      outcome(catalogue.abort_move(
        store,
        registration(slot).id,
        op: op_of(slot, held(slot).ops),
      ))
    ImportNew(slot:) | ImportBack(slot:) ->
      outcome(catalogue.import_session(
        store,
        registration(slot).id,
        op: op_of(slot, held(slot).ops + 1),
        from: "desk",
      ))
    Delete(slot:) -> outcome(catalogue.delete(store, registration(slot).id))
  }
}

fn fail(tag: String, detail: String) -> Result(a, statem.Violation) {
  Error(statem.Violation(tag:, detail:))
}

fn reopen(sut: Sut) -> Result(Sut, statem.Violation) {
  case catalogue.close(sut.store), catalogue.open(sut.path) {
    Ok(Nil), Ok(store) -> Ok(Sut(..sut, store:))
    _, _ -> fail("reopen", "the catalogue did not close and open again")
  }
}

fn execute(
  sut: Sut,
  model: Model,
  command: Command,
) -> Result(Sut, statem.Violation) {
  let #(expected, after) = step(model, command)
  use sut <- result.try(case command {
    Reopen -> reopen(sut)
    _ -> Ok(sut)
  })
  let observed = perform(sut, model, command)
  case expected == observed {
    True -> audit(sut, after)
    False ->
      fail(
        "answer",
        string.inspect(command)
          <> ": expected "
          <> string.inspect(expected)
          <> " but the catalogue answered "
          <> string.inspect(observed),
      )
  }
}

/// Every slot's row, read back, equals the model's, and a slot that was given
/// away or is not registered has none. Both the single read and the keyed read
/// are checked, since Home uses the second.
fn audit(sut: Sut, model: Model) -> Result(Sut, statem.Violation) {
  let ids = list.map(slots(), fn(slot) { registration(slot).id })
  let expected =
    list.filter_map(slots(), fn(slot) {
      case slot_of(model, slot).row {
        Some(n) -> Ok(#(registration(slot).id, summary(n)))
        None -> Error(Nil)
      }
    })
  let rows_held =
    list.map(ids, fn(id) { stored(sut.store, id) })
    |> list.fold(0, int.add)
  case
    catalogue.attention_for(sut.store, ids) == Ok(expected)
    && rows_held == list.length(expected)
  {
    True -> Ok(sut)
    False ->
      fail(
        "attention-rows",
        "expected "
          <> string.inspect(expected)
          <> " but the catalogue holds "
          <> string.inspect(catalogue.attention_for(sut.store, ids)),
      )
  }
}

fn slot_gen() -> qcheck.Generator(Int) {
  qcheck.bounded_int(from: 0, to: 2)
}

// The first nine entries draw a slot and a command without looking at the
// model, so a command the model refuses is as likely as one it accepts. Those
// stay as they are, so refused commands are still generated. On their own they
// almost never put one session through the history the rule is about (a saved
// write, a move begun and finished, a write that arrives while the session is
// away, an import back, and a saved write again), because each step needs the
// one before it to have been drawn for the same slot and accepted. The entries
// after them look at what the model says each slot is ready for and add the
// command that moves it one step along. They add to the draw and take nothing
// from it.
fn command(model: Model) -> qcheck.Generator(Command) {
  let write = fn(slot) {
    qcheck.map(qcheck.bounded_int(from: 1, to: 50), fn(n) { Write(slot, n) })
  }
  let next_steps =
    list.flat_map(slots(), fn(slot) {
      let held = slot_of(model, slot)
      case held.registered, held.at, held.row {
        False, _, _ -> [#(10, qcheck.return(Register(slot)))]
        True, Here, None -> [#(10, write(slot))]
        True, Here, Some(_) -> [#(10, qcheck.return(BeginMove(slot)))]
        True, Moving, _ -> [#(10, qcheck.return(FinishMove(slot)))]
        True, Away, _ -> [
          #(10, write(slot)),
          #(6, qcheck.return(ImportBack(slot))),
        ]
        True, Back, None -> [#(10, write(slot))]
        True, Back, Some(_) -> [#(3, qcheck.return(Delete(slot)))]
      }
    })
  qcheck.from_weighted_generators(#(5, qcheck.map(slot_gen(), Register)), [
    #(12, qcheck.map2(slot_gen(), qcheck.bounded_int(from: 1, to: 50), Write)),
    #(4, qcheck.map(slot_gen(), BeginMove)),
    #(4, qcheck.map(slot_gen(), FinishMove)),
    #(2, qcheck.map(slot_gen(), AbortMove)),
    #(2, qcheck.map(slot_gen(), ImportNew)),
    #(3, qcheck.map(slot_gen(), ImportBack)),
    #(2, qcheck.map(slot_gen(), Delete)),
    #(1, qcheck.return(Reopen)),
    ..next_steps
  ])
}

fn spec() -> statem.Spec(Model, Command, Sut) {
  statem.Spec(
    initial: empty(),
    command:,
    precondition: fn(_model, _command) { statem.Admit },
    next_model: fn(model, command) { step(model, command).1 },
    new_sut: fn() {
      let path = fx.path("att-model")
      let assert Ok(store) = catalogue.open(path) as "the catalogue opens"
      Sut(store:, path:)
    },
    execute:,
    finish: fn(sut, model) {
      use reopened <- result.try(reopen(sut))
      let verdict = audit(reopened, model) |> result.map(fn(_) { Nil })
      let _closed = catalogue.close(reopened.store)
      verdict
    },
    teardown: fn(sut) {
      let _closed = catalogue.close(sut.store)
      Nil
    },
  )
}

pub fn attention_rows_follow_custody_through_random_histories_test() {
  list.each(sequence_seeds, fn(seed) {
    let config =
      statem.default_config(seed:)
      |> statem.with_test_count(sequence_count)
      |> statem.with_max_commands(sequence_length)
    case statem.check(spec(), config) {
      Ok(Nil) -> Nil
      Error(failure) -> {
        let report =
          statem.report(failure, fn(command) { string.inspect(command) })
        io.println_error(report)
        panic as report
      }
    }
  })
}

// --- what the generator reaches ----------------------------------------------

/// A command, the model before it and the answer the model gives it.
type Seen {
  Seen(before: Model, command: Command, answer: Answer)
}

/// The commands the model test draws, run by run, in the order each run
/// executes them. It asks `statem` for the same runs of the same seeds that
/// `attention_rows_follow_custody_through_random_histories_test` checks, with
/// the same generator and the same run counts, and executes nothing.
fn drawn_runs() -> List(List(Seen)) {
  list.flat_map(sequence_seeds, fn(seed) {
    let config =
      statem.default_config(seed:)
      |> statem.with_test_count(sequence_count)
      |> statem.with_max_commands(sequence_length)
    let runs = int.range(0, sequence_count, [], fn(runs, run) { [run, ..runs] })
    list.map(runs, fn(run) {
      let drawn = statem.commands(spec(), config, run)
      let walked =
        list.fold(drawn, #(spec().initial, []), fn(state, command) {
          let #(model, seen) = state
          let #(answer, next) = step(model, command)
          #(next, [Seen(before: model, command:, answer:), ..seen])
        })
      list.reverse(walked.1)
    })
  })
}

fn kind_of(command: Command) -> String {
  case command {
    Register(..) -> "Register"
    Write(..) -> "Write"
    BeginMove(..) -> "BeginMove"
    FinishMove(..) -> "FinishMove"
    AbortMove(..) -> "AbortMove"
    ImportNew(..) -> "ImportNew"
    ImportBack(..) -> "ImportBack"
    Delete(..) -> "Delete"
    Reopen -> "Reopen"
  }
}

/// Whether `seen` is step `stage` of the history the attention row has to
/// survive, on `slot`: a write that is saved, the move begun, the move
/// finished, a late write while the session is away (answered `Ok` and stored
/// nowhere), the session imported back, and then a write that is saved again.
fn is_step(stage: Int, seen: Seen, slot: Int) -> Bool {
  let held = slot_of(seen.before, slot)
  let accepted = seen.answer == Accepted
  case stage, seen.command {
    0, Write(slot: at, ..) ->
      at == slot && accepted && held.registered && held.at == Here
    1, BeginMove(slot: at) -> at == slot && accepted && held.at == Here
    2, FinishMove(slot: at) -> at == slot && accepted && held.at == Moving
    3, Write(slot: at, ..) -> at == slot && accepted && held.at == Away
    4, ImportBack(slot: at) | 4, ImportNew(slot: at) ->
      at == slot && accepted && held.at == Away
    5, Write(slot: at, ..) -> at == slot && accepted && held.at == Back
    _, _ -> False
  }
}

/// Whether `seen` undoes the progress on `slot`: a cancelled move or a delete
/// returns the session to where it started.
fn is_reset(seen: Seen, slot: Int) -> Bool {
  case seen.command {
    AbortMove(slot: at) -> at == slot && slot_of(seen.before, slot).at == Moving
    Delete(slot: at) -> at == slot && seen.answer == Accepted
    _ -> False
  }
}

/// How far a run gets along the six steps on one slot, 6 meaning all of them.
fn progress(run: List(Seen), slot: Int) -> Int {
  list.fold(run, 0, fn(stage, seen) {
    case is_reset(seen, slot), is_step(stage, seen, slot) {
      True, _ -> 0
      False, True -> stage + 1
      False, False -> stage
    }
  })
}

/// The matcher above has to recognise the history it counts, so it is given
/// one written by hand, with and without a cancelled move in the middle.
pub fn the_census_recognises_a_history_written_by_hand_test() {
  let walk = fn(commands: List(Command)) {
    let walked =
      list.fold(commands, #(empty(), []), fn(state, command) {
        let #(model, seen) = state
        let #(answer, next) = step(model, command)
        #(next, [Seen(before: model, command:, answer:), ..seen])
      })
    list.reverse(walked.1)
  }
  let round_trip = [
    Register(0),
    Write(0, 1),
    BeginMove(0),
    FinishMove(0),
    Write(0, 2),
    ImportBack(0),
    Write(0, 3),
  ]
  assert progress(walk(round_trip), 0) == 6
  assert progress(walk(round_trip), 1) == 0
  assert progress(
      walk(
        list.flatten([
          [Register(0), Write(0, 1), BeginMove(0), AbortMove(0)],
          [FinishMove(0), Write(0, 2)],
        ]),
      ),
      0,
    )
    == 1

  // An accepted delete in the middle starts the progress over: the write before
  // it is lost with the registration, so after it the history is counted from
  // the next register, and with no tail it stays at nothing.
  assert progress(
      walk([
        Register(0),
        Write(0, 1),
        Delete(0),
        Register(0),
        Write(0, 2),
        BeginMove(0),
        FinishMove(0),
        Write(0, 3),
        ImportBack(0),
        Write(0, 4),
      ]),
      0,
    )
    == 6
  assert progress(
      walk([Register(0), Write(0, 1), Delete(0), BeginMove(0), FinishMove(0)]),
      0,
    )
    == 0

  // An import before the late write is not that history: the write after it
  // finds the session back, and not away, so the progress stops at the finish.
  assert progress(
      walk([
        Register(0),
        Write(0, 1),
        BeginMove(0),
        FinishMove(0),
        ImportBack(0),
        Write(0, 2),
      ]),
      0,
    )
    == 3
}

fn count_of(counts: Dict(String, Int), kind: String) -> Int {
  result.unwrap(dict.get(counts, kind), 0)
}

/// A property that cannot reach a case proves nothing about it, so the runs of
/// the model test are asked whether they draw each kind of command, have each
/// accepted, and contain the history the rule is about: a saved write, a move
/// begun and finished, a write that arrives while the session is away, the
/// session imported back, and a write that is saved again. The counts go to
/// standard error so the run shows what the generator reaches.
pub fn the_generator_reaches_the_history_the_rule_is_about_test() {
  let runs = drawn_runs()
  let all = list.flatten(runs)
  let generated =
    list.fold(all, dict.new(), fn(counts, seen) {
      dict.insert(
        counts,
        kind_of(seen.command),
        count_of(counts, kind_of(seen.command)) + 1,
      )
    })
  let accepted =
    list.fold(all, dict.new(), fn(counts, seen) {
      case seen.answer {
        Accepted ->
          dict.insert(
            counts,
            kind_of(seen.command),
            count_of(counts, kind_of(seen.command)) + 1,
          )
        Refused | Nothing -> counts
      }
    })
  let kinds = [
    "Register", "Write", "BeginMove", "FinishMove", "AbortMove", "ImportNew",
    "ImportBack", "Delete", "Reopen",
  ]
  list.each(kinds, fn(kind) {
    io.println_error(
      "census "
      <> kind
      <> ": generated "
      <> int.to_string(count_of(generated, kind))
      <> ", accepted "
      <> int.to_string(count_of(accepted, kind)),
    )
  })
  let reached =
    list.flat_map(runs, fn(run) {
      list.filter(slots(), fn(slot) { progress(run, slot) == 6 })
    })
  io.println_error(
    "census: "
    <> int.to_string(list.length(runs))
    <> " runs, "
    <> int.to_string(list.length(all))
    <> " commands, "
    <> int.to_string(list.length(reached))
    <> " slot histories reach the saved write after coming back",
  )

  // Every kind of command is drawn, and each one that answers at all is
  // sometimes accepted. `Register` and `Reopen` answer nothing.
  assert list.all(kinds, fn(kind) { count_of(generated, kind) > 0 })
  assert list.all(
    [
      "Write", "BeginMove", "FinishMove", "AbortMove", "ImportNew", "ImportBack",
      "Delete",
    ],
    fn(kind) { count_of(accepted, kind) > 0 },
  )

  // The history itself is reached.
  assert reached != []
}
