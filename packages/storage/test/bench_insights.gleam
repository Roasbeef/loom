//// A bounded measurement of the insights copy's write and read costs. It is
//// not a test and no gate runs it.
////
//// Protocol-change/135 section 6 says that if one copy write takes more than
//// 250 ms the hard limit must be lowered, and that a write of the largest size
//// may cost a WAL checkpoint during which other writers wait. This module
//// measures those, on the machine it runs on:
////
//// 1. One copy write at 80 KB, 1 MB, 9 MB and 10 MiB, each repeated, with the
////    WAL's size before and after, which shows when a write passed the
////    automatic checkpoint.
//// 2. How long a second connection's small writes (presses) wait while the
////    first connection writes 10 MiB copies back to back.
//// 3. A read of 24 heads whose `cards` columns are at their largest, and a read
////    of one 10 MiB view.
////
//// It stops by itself in about half a minute. Run from `packages/storage`:
////
//// ```text
//// gleam run -m bench_insights
//// ```

import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import simplifile
import storage/access
import storage/catalogue
import storage/insights
import support/insight_fixtures as fx

/// How many writes each size is repeated.
const repeats = 12

/// How long the contention run lasts, in milliseconds.
const contention_ms = 3000

/// The pause between the writer's copies. The machine writes a copy once for
/// each part or brief, seconds apart, so a writer that never pauses would
/// measure a case that does not happen.
const write_gap_ms = 50

pub fn main() -> Nil {
  let directory = "build/bench_insights_" <> int.to_string(microseconds())
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the benchmark owns a fresh directory"
  let path = directory <> "/catalogue.db"
  let #(store, sessions) = fx.open_with_sessions(path, 26, 70_000)
  let assert [first, second, ..heads_sessions] = sessions
  let reader = fx.principal(store, "bench-reader")

  io.println("sizes (ms per write; WAL bytes after the last write)")
  list.each(
    [
      #("80 KB", 80_000),
      #("1 MB", 1_000_000),
      #("9 MB", 9_000_000),
      #("10 MiB", insights.view_limit),
    ],
    fn(size) { write_series(store, path, first.id, size.0, size.1) },
  )

  contention(path, store, first.id, second.id, reader)
  read_heads(store, heads_sessions, reader)
  read_one_view(store, first.id)
  let assert Ok(Nil) = catalogue.close(store)
  Nil
}

/// One session's copy written `repeats` times at one view size.
fn write_series(
  store: catalogue.Catalogue,
  path: String,
  session_id: String,
  label: String,
  bytes: Int,
) -> Nil {
  let view = string.repeat("0123456789abcdef", bytes / 16)
  let samples =
    list.map(upto(repeats), fn(n) {
      let copy = insights.Copy(..fx.copy(0, 0, n, 1), view:)
      let started = microseconds()
      let outcome = insights.write_copy(store, session_id, copy)
      let elapsed = microseconds() - started
      let assert insights.Written(_) = outcome
        as "the benchmark's write is accepted"
      elapsed
    })
  io.println(
    label
    <> ": "
    <> summary(samples)
    <> "; wal "
    <> int.to_string(file_size(path <> "-wal")),
  )
}

/// Presses on a second connection while the first writes 10 MiB copies with a
/// pause between them.
fn contention(
  path: String,
  store: catalogue.Catalogue,
  writer_session: String,
  press_session: String,
  reader: access.Principal,
) -> Nil {
  let assert insights.Written(_) =
    insights.write_copy(store, press_session, fx.copy(0, 0, 1_000_000, 1000))
  let report = process.new_subject()
  let deadline = microseconds() + contention_ms * 1000
  let _ =
    process.spawn_unlinked(fn() {
      let assert Ok(other) = catalogue.open(path)
      let waits = press_until(other, press_session, reader.id, deadline, 1, [])
      let _ = catalogue.close(other)
      process.send(report, waits)
    })

  let view = string.repeat("0123456789abcdef", insights.view_limit / 16)
  let writes =
    write_until(store, writer_session, view, deadline, write_gap_ms, 1, [])
  let assert Ok(waits) = process.receive(report, 30_000)
    as "the press connection reports"
  let label =
    "contention (a write every " <> int.to_string(write_gap_ms) <> " ms), "
  io.println(label <> "10 MiB writes: " <> summary(writes))
  io.println(label <> "presses on another connection: " <> summary(waits))
}

fn write_until(
  store: catalogue.Catalogue,
  session_id: String,
  view: String,
  deadline: Int,
  gap_ms: Int,
  n: Int,
  samples: List(Int),
) -> List(Int) {
  case microseconds() >= deadline {
    True -> samples
    False -> {
      let copy = insights.Copy(..fx.copy(0, 0, 100 + n, 1), view:)
      let started = microseconds()
      let assert insights.Written(_) =
        insights.write_copy(store, session_id, copy)
      let elapsed = microseconds() - started
      process.sleep(gap_ms)
      write_until(store, session_id, view, deadline, gap_ms, n + 1, [
        elapsed,
        ..samples
      ])
    }
  }
}

fn press_until(
  store: catalogue.Catalogue,
  session_id: String,
  reader_id: String,
  deadline: Int,
  n: Int,
  samples: List(Int),
) -> List(Int) {
  case microseconds() >= deadline {
    True -> samples
    False -> {
      let press =
        insights.Press(
          session_id:,
          reader_id:,
          generation: 0,
          lineage: 0,
          nonce: fx.nonce_of(store, fx.Who(session_id:, reader_id:)),
          seq: n,
          brief: 1 + n,
          at: 1,
          pressed_at: 1,
        )
      let started = microseconds()
      let assert Ok([_]) = insights.press(store, [press])
      let elapsed = microseconds() - started
      process.sleep(2)
      press_until(store, session_id, reader_id, deadline, n + 1, [
        elapsed,
        ..samples
      ])
    }
  }
}

/// 24 heads whose `cards` columns are at the limit.
fn read_heads(
  store: catalogue.Catalogue,
  sessions: List(catalogue.Registration),
  reader: access.Principal,
) -> Nil {
  let cards = string.repeat("c", insights.cards_limit)
  let ids =
    list.map(sessions, fn(record) {
      let copy = insights.Copy(..fx.copy(0, 0, 5, 1), cards:)
      let assert insights.Written(_) =
        insights.write_copy(store, record.id, copy)
      record.id
    })
  let samples =
    list.map(upto(30), fn(_) {
      let started = microseconds()
      let assert Ok(found) = insights.heads(store, ids, reader_id: reader.id)
      let elapsed = microseconds() - started
      let assert 24 = list.length(found)
      elapsed
    })
  io.println("24 heads at 96 KiB of cards each: " <> summary(samples))
}

fn read_one_view(store: catalogue.Catalogue, session_id: String) -> Nil {
  let samples =
    list.map(upto(20), fn(_) {
      let started = microseconds()
      let assert Ok(Some(_)) =
        insights.read_view(store, session_id, reader_id: "bench-reader")
      microseconds() - started
    })
  io.println("one 10 MiB view read: " <> summary(samples))
}

/// min / median / p90 / max / mean of microsecond samples, in milliseconds.
fn summary(samples: List(Int)) -> String {
  let sorted = list.sort(samples, int.compare)
  let count = list.length(sorted)
  let at = fn(fraction: Int) {
    let assert Ok(value) =
      list.drop(sorted, int.min(count - 1, count * fraction / 100))
      |> list.first
    value
  }
  let total = list.fold(sorted, 0, int.add)
  "n="
  <> int.to_string(count)
  <> " min "
  <> ms(at(0))
  <> " p50 "
  <> ms(at(50))
  <> " p90 "
  <> ms(at(90))
  <> " max "
  <> ms(at(100))
  <> " mean "
  <> ms(total / int.max(count, 1))
}

fn ms(microseconds: Int) -> String {
  int.to_string(microseconds / 1000)
  <> "."
  <> string.pad_start(int.to_string(microseconds % 1000 / 10), 2, "0")
}

fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, index) { index + 1 })
}

fn file_size(path: String) -> Int {
  case simplifile.file_info(path) {
    Ok(info) -> info.size
    Error(_) -> 0
  }
}

// OTP's monotonic clock gives elapsed microseconds; no wall-clock conversion
// belongs in this measurement.
fn microseconds() -> Int {
  monotonic_time(atom.create("microsecond"))
}

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: atom.Atom) -> Int
