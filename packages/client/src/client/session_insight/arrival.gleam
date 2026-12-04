//// The consent a session's store arrives with is removed before the file
//// reaches the place a session is opened from (protocol-change/135, the
//// addendum of 2026-12-03).
////
//// ## Flow
////
//// `disarm` → `armed` → `switched_off` → `turned_off`
////
//// 1. `disarm` is called by the registry on a received session file before it
////    renames it into place, on a first arrival and on a repeat that finishes
////    an interrupted one.
//// 2. `armed` reads the control cell without changing the file, so a file
////    with nothing to turn off stays exactly as the sender cut it.
//// 3. `switched_off` opens the file for writing, and `turned_off` stores the
////    switch off. A control cell that does not read is removed.
////
//// # Why the file is changed
////
//// A move copies the whole store, so `insight/control` arrives as the sending
//// daemon wrote it. Its custody token is the move's operation, which the sender
//// chooses, and a later abandoned move returns the session to the empty token.
//// A switch that arrived on could therefore match this daemon's checks with no
//// press here. No comparison against a value the store carries can rule that
//// out, so the switch does not arrive: after an arrival the only way to send is
//// a press on this daemon.
////
//// The facts, claims, brief and coverage stay, and so do the generation and
//// lineage of a cell that reads.

import client/session_insight/control
import core/clock
import core/register
import core/tx.{type Write, DeleteRegister, SetRegister, Tx}
import gleam/bool
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import session/session
import simplifile
import storage/sqlite
import storage/storage

/// The smallest SQLite database, in bytes: one page of the smallest page size.
/// A shorter file holds no table and so no cell.
const smallest_database = 512

/// How long the lease this opening takes would last if it were never given
/// back, in milliseconds.
const lease_ms = 5000

/// The name the lease is taken under.
const owner = "loom-insight-arrival"

/// What the control cell of a received file calls for.
type Found {
  /// There is no switch to turn off.
  Quiet

  /// The switch is on.
  Armed(control.Control)

  /// There is a control cell that does not read.
  Unread
}

/// Turns off any insights switch in the session file at `path`. A file too
/// short to be a database, and one with no switch on, are left unchanged. A
/// file that cannot be read, or whose cell cannot be written, is an error, and
/// the caller must not put it in place.
///
/// ## Examples
///
/// ```gleam
/// // arrival.disarm(received) == Ok(Nil)
/// ```
pub fn disarm(path: String) -> Result(Nil, String) {
  use found <- result.try(armed(path))

  // Only a file that holds something to turn off is opened for writing.
  case found {
    Quiet -> Ok(Nil)
    Armed(held) -> switched_off(path, turned_off(held))
    Unread ->
      switched_off(
        path,
        Ok(DeleteRegister(ns: register.FactCustom, key: control.key)),
      )
  }
}

/// What the file's control cell holds, read without changing the file.
fn armed(path: String) -> Result(Found, String) {
  use info <- result.try(
    simplifile.file_info(path)
    |> result.map_error(simplifile.describe_error),
  )
  use <- bool.guard(info.size < smallest_database, Ok(Quiet))
  use cell <- result.map(
    sqlite.register_in_file(path:, ns: register.FactCustom, key: control.key)
    |> result.map_error(fn(error) {
      "the received session could not be read: " <> string.inspect(error)
    }),
  )

  // Only a switch that is on, or a cell that cannot say, calls for a write.
  case cell {
    None -> Quiet

    // A switch already off is left as it is, and a cell this daemon cannot
    // read grants nothing and is removed.
    Some(held) ->
      case control.decode(held.value.payload) {
        Ok(control.Control(switch: control.Off, ..)) -> Quiet
        Ok(on) -> Armed(on)
        Error(_) -> Unread
      }
  }
}

/// The write that stores the switch off with the cell's counters kept.
fn turned_off(held: control.Control) -> Result(Write, String) {
  use value <- result.map(
    control.encode(control.Control(..held, switch: control.Off))
    |> result.replace_error("the control cell cannot be written"),
  )

  SetRegister(
    ns: register.FactCustom,
    key: control.key,
    value: register.value(value),
  )
}

/// Opens the file, commits the write and gives the file back.
fn switched_off(
  path: String,
  write: Result(Write, String),
) -> Result(Nil, String) {
  use write <- result.try(write)
  use #(opened, retire) <- result.try(
    session.open_sqlite_owned(
      path:,
      owner:,
      lease_ttl_ms: lease_ms,
      clock: clock.from_function(bootstrap.system_time_ms),
    )
    |> result.map_error(fn(error) {
      "the received session did not open: " <> string.inspect(error)
    }),
  )
  let written =
    storage.commit(opened.store, Tx(writes: [write], expected: []))
    |> result.map_error(string.inspect)
  let closed =
    retire()
    |> result.map_error(fn(error) {
      "the received session did not close: " <> string.inspect(error)
    })

  use _committed <- result.try(written)
  closed
}
