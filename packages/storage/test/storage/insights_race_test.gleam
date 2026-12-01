//// Several connections writing the insights tables at once, with SQLite's own
//// file locking and no help from the test.
////
//// The daemon has one process that owns the catalogue connection, so inside
//// the daemon these calls are serialized. What the guards defend against is
//// what the file lock still orders when it is not: a second process on the
//// same file during a restart overlap. This test builds that on purpose. A
//// writer process writes a long run of copies that advance across lineages
//// while two reader processes, on connections of their own, press and mark
//// against whatever copy they read, and each opens its own connection so that
//// the only thing ordering them is SQLite.
////
//// ## What must hold
////
//// Every write is accepted: the writer's points never fall, so none is
//// `Stale`, and none is a `StorageError`, which is what a busy timeout would
//// show. Every press is `Stored` or a named skip, never `PressFailed`. A
//// reader's mark never falls between two of its own reads at one point, and
//// at the end it covers no more than the copy at the same point. The copy's
//// revision is the number of writes, so no write was lost or doubled.

import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import storage/access
import storage/catalogue
import storage/insights
import support/insight_fixtures as fx

const writes = 300

const rounds = 300

/// What each process reports when it finishes.
type Report {
  Writer(outcomes: List(insights.CopyOutcome))
  Reader(
    name: String,
    presses: List(insights.PressResult),
    marks: List(insights.MarkResult),
    went_back: Int,
  )
}

pub fn copy_writes_presses_and_marks_on_separate_connections_stay_ordered_test() {
  let path = fx.path("race")
  let assert #(setup, [record]) = fx.open_with_sessions(path, 1, 9100)
  let alice = fx.principal(setup, "alice")
  let bob = fx.principal(setup, "bob")
  let assert insights.Written(1) =
    insights.write_copy(setup, record.id, copy_number(0))
  assert catalogue.close(setup) == Ok(Nil)

  let reports = process.new_subject()
  let starts = process.new_subject()
  spawn_writer(path, record.id, reports, starts)
  spawn_reader(path, record.id, alice, reports, starts)
  spawn_reader(path, record.id, bob, reports, starts)

  // Every process is waiting for the signal before any of them starts, so
  // their first statements meet.
  release_all(starts, 3)
  let all = collect(reports, 3, [])

  list.each(all, fn(report) {
    case report {
      Writer(outcomes:) -> {
        assert list.length(outcomes) == writes
        assert list.all(outcomes, is_written)
      }
      Reader(presses:, marks:, went_back:, ..) -> {
        assert list.length(presses) == rounds
        assert went_back == 0
        assert list.all(presses, press_is_answered)
        assert list.all(marks, mark_is_answered)
      }
    }
  })

  // The file now: one copy at revision `writes + 1`, and marks that follow it.
  let assert Ok(store) = catalogue.open(path)
  let owner = fx.owner(store)
  let held = fx.held(store, owner, record.id)
  let assert Ok(Some(read)) = fx.view(store, held)
  assert read.row.revision == writes + 1
  let assert Some(covers) = read.row.covers
  list.each([alice, bob], fn(reader) {
    let held = fx.Who(record.id, reader.id)
    let assert Ok(Some(mine)) = fx.view(store, held)
    case mine.caught_up {
      Some(mark)
        if mark.generation == read.row.generation
        && mark.lineage == read.row.lineage
      -> {
        assert mark.seq <= covers.seq
        assert mark.brief <= covers.brief
      }
      Some(_) | None -> Nil
    }
  })
  assert catalogue.close(store) == Ok(Nil)
}

fn is_written(outcome: insights.CopyOutcome) -> Bool {
  case outcome {
    insights.Written(_) -> True
    insights.CopyTooLarge(..)
    | insights.Stale
    | insights.NoSuchSession
    | insights.MovedAway
    | insights.Invalid(_, _)
    | insights.StorageError(_) -> False
  }
}

fn press_is_answered(result: insights.PressResult) -> Bool {
  case result {
    insights.PressFailed(_) -> False
    insights.Stored(..) | insights.Skipped(_) -> True
  }
}

fn mark_is_answered(result: insights.MarkResult) -> Bool {
  case result {
    insights.MarkFailed(_) -> False
    insights.Marked(_) | insights.Cleared | insights.Refused(_) -> True
  }
}

/// The copy the writer writes at step `n`: the lineage rises every thirty
/// writes, and within a lineage the sequence and the brief only rise.
fn copy_number(n: Int) -> insights.Copy {
  fx.copy(0, n / 30, n + 1, 1 + n / 10)
}

fn spawn_writer(
  path: String,
  session_id: String,
  reports: Subject(Report),
  starts: Subject(Subject(Nil)),
) -> Nil {
  let _ =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      process.send(starts, go)
      let assert Ok(Nil) = process.receive(go, 5000) as "the starting signal"
      let assert Ok(store) = catalogue.open(path)
      let outcomes =
        list.map(upto(writes), fn(n) {
          insights.write_copy(store, session_id, copy_number(n))
        })
      let _ = catalogue.close(store)
      process.send(reports, Writer(outcomes))
    })
  Nil
}

fn spawn_reader(
  path: String,
  session_id: String,
  reader: access.Principal,
  reports: Subject(Report),
  starts: Subject(Subject(Nil)),
) -> Nil {
  let _ =
    process.spawn_unlinked(fn() {
      let go = process.new_subject()
      process.send(starts, go)
      let assert Ok(Nil) = process.receive(go, 5000) as "the starting signal"
      let assert Ok(store) = catalogue.open(path)
      let held = fx.Who(session_id, reader.id)
      let report = read_and_press(store, held, reader.id)
      let _ = catalogue.close(store)
      process.send(reports, report)
    })
  Nil
}

fn read_and_press(
  store: catalogue.Catalogue,
  held: fx.Who,
  name: String,
) -> Report {
  let rounds_list = upto(rounds)
  let #(presses, marks, went_back, _) =
    list.fold(rounds_list, #([], [], 0, dict.new()), fn(state, round) {
      let #(presses, marks, went_back, last) = state
      let assert Ok(Some(seen)) = fx.view(store, held)

      // Ask for more than the copy covers, so the cap is what limits the mark.
      let covers = case seen.row.covers {
        Some(covers) -> covers.seq
        None -> 0
      }
      let brief = case seen.row.covers {
        Some(covers) -> covers.brief
        None -> 1
      }
      let answer =
        press(
          store,
          held,
          seen.row.generation,
          seen.row.lineage,
          covers + 5,
          brief + 1,
        )
      let marked =
        fx.mark(
          store,
          held,
          generation: seen.row.generation,
          lineage: seen.row.lineage,
          change: insights.Put(
            "card-" <> int.to_string(round % 5),
            insights.Useful,
          ),
          marked_at: round,
        )

      // The reader's own view of its mark, which must not fall at one point.
      let assert Ok(Some(after)) = fx.view(store, held)
      let #(next_last, back) = case after.caught_up {
        Some(mark) -> {
          let key = #(mark.generation, mark.lineage)
          let fell = case dict.get(last, key) {
            Ok(#(seq, brief)) -> mark.seq < seq || mark.brief < brief
            Error(Nil) -> False
          }
          #(dict.insert(last, key, #(mark.seq, mark.brief)), case fell {
            True -> 1
            False -> 0
          })
        }
        None -> #(last, 0)
      }
      #([answer, ..presses], [marked, ..marks], went_back + back, next_last)
    })
  Reader(name:, presses:, marks:, went_back:)
}

fn press(
  store: catalogue.Catalogue,
  held: fx.Who,
  generation: Int,
  lineage: Int,
  seq: Int,
  brief: Int,
) -> insights.PressResult {
  let assert Ok([answer]) =
    insights.press(store, [
      insights.Press(
        session_id: held.session_id,
        reader_id: held.reader_id,
        generation:,
        lineage:,
        seq:,
        brief:,
        at: 7000,
        pressed_at: 9000,
      ),
    ])
  answer
}

fn release_all(starts: Subject(Subject(Nil)), count: Int) -> Nil {
  let gates =
    list.map(upto(count), fn(_) {
      let assert Ok(go) = process.receive(starts, 5000)
        as "a process is ready to start"
      go
    })
  list.each(gates, fn(go) { process.send(go, Nil) })
}

fn collect(
  reports: Subject(Report),
  remaining: Int,
  found: List(Report),
) -> List(Report) {
  case remaining {
    0 -> found
    _ -> {
      let assert Ok(report) = process.receive(reports, 60_000)
        as "a process reports"
      collect(reports, remaining - 1, [report, ..found])
    }
  }
}

pub fn two_connections_writing_one_point_each_add_a_revision_test() {
  // A control for the test above: two connections writing the same point in
  // turn each get a new revision, so the revision counts writes and not
  // callers.
  let path = fx.path("race-control")
  let assert #(first, [record]) = fx.open_with_sessions(path, 1, 9200)
  let assert Ok(second) = catalogue.open(path)
  assert insights.write_copy(first, record.id, fx.copy(0, 0, 1, 1))
    == insights.Written(1)
  assert insights.write_copy(second, record.id, fx.copy(0, 0, 1, 1))
    == insights.Written(2)
  assert insights.write_copy(first, record.id, fx.copy(0, 0, 1, 1))
    == insights.Written(3)
  assert catalogue.close(first) == Ok(Nil)
  assert catalogue.close(second) == Ok(Nil)
}

/// One through `n`.
fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, index) { index + 1 })
}
