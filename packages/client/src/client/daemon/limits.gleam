//// Daemon connection admission settings, captured once before startup.
////
//// Every socket reserves its maximum inbound message and retained delivery
//// allowance. The aggregate is a bound on admitted payload capacity, not an
//// allocation or an RSS estimate. Session configuration cannot change a running
//// daemon's limits; the owner's startup configuration is the only input.

import client/daemon/listen_address
import client/daemon/ui_origin
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import tom

/// Independent ceilings for socket count, potential message payload, and
/// concurrently open sessions.
pub type Limits {
  Limits(
    /// Maximum reserved HTTP upgrades and admitted WebSockets combined.
    connections: Int,
    /// Aggregate inbound and retained delivery allowance, in bytes.
    reserved_message_bytes: Int,
    /// Maximum occupied session reservations, including unconfirmed cleanup.
    /// Read from `[daemon] capacity`; an explicit `--capacity` outranks the file.
    capacity: Int,
  )
}

/// Defaults leave room for twelve operator/control terminal pairs and put no
/// practical limit on open sessions.
pub const defaults = Limits(64, 536_870_912, default_capacity)

/// The session-slot count when neither source names one: effectively none.
///
/// A plain `loom` creates a session, a session stays resident until it is
/// stopped, and a swarm opens many at once, so the daemon does not ration
/// them unless the owner asks it to. It stays a number because the status
/// reply carries one.
pub const default_capacity = capacity_ceiling

/// Rejects nonpositive settings before the daemon acquires any resources.
///
/// ## Examples
///
/// ```gleam
/// assert limits.validate(limits.defaults) == Ok(Nil)
/// ```
pub fn validate(limits: Limits) -> Result(Nil, String) {
  case
    limits.connections > 0,
    limits.reserved_message_bytes > 0,
    limits.capacity
  {
    False, _, _ -> Error("daemon.max_connections must be a positive integer")
    True, False, _ ->
      Error("daemon.max_reserved_message_bytes must be a positive integer")
    True, True, capacity if capacity >= 1 && capacity <= capacity_ceiling ->
      Ok(Nil)
    True, True, _ ->
      Error(
        "daemon.capacity must be between 1 and "
        <> int.to_string(capacity_ceiling),
      )
  }
}

/// The largest capacity either source may name, and the value that means no
/// limit: more sessions than a host can hold in memory. A client that shows
/// the count says "no limit" for it.
pub const capacity_ceiling = 1_000_000

/// Reads daemon limits without requiring a model catalogue to exist.
///
/// ## Examples
///
/// ```gleam
/// assert limits.parse("") == Ok(limits.defaults)
/// ```
pub fn parse(text: String) -> Result(Limits, String) {
  use document <- result.try(
    tom.parse(text)
    |> result.map_error(fn(error) {
      "invalid daemon configuration: " <> string.inspect(error)
    }),
  )
  from_document(document)
}

/// Validates the shared daemon table for startup and catalogue loading alike.
///
/// Profiling is launcher-owned, but it, the web-view settings and the listener
/// address share this table's contract. Omission keeps profiling disabled and
/// each limit at its default.
///
/// ## Examples
///
/// ```gleam
/// assert limits.from_document(dict.new()) == Ok(limits.defaults)
/// ```
pub fn from_document(
  document: Dict(String, tom.Toml),
) -> Result(Limits, String) {
  case dict.get(document, "daemon") {
    Error(Nil) -> Ok(defaults)
    Ok(tom.Table(fields)) -> from_fields(fields)
    Ok(_) -> Error("daemon must be a [daemon] table")
  }
}

/// Parses configured daemon limits and validates known keys from the table.
fn from_fields(fields: Dict(String, tom.Toml)) -> Result(Limits, String) {
  use _ <- result.try(
    list.try_map(dict.keys(fields), fn(key) {
      case key {
        "bind" | "profile" | "ui" | "ui_origins" -> Ok(Nil)
        "capacity" | "max_connections" | "max_reserved_message_bytes" -> Ok(Nil)
        _ -> Error("unknown key `" <> key <> "` in [daemon]")
      }
    }),
  )

  // Validate that the optional profile flag has boolean shape.
  use Nil <- result.try(case dict.get(fields, "profile") {
    Error(Nil) | Ok(tom.Bool(_)) -> Ok(Nil)
    Ok(_) -> Error("daemon.profile must be true or false")
  })

  // Validate that the optional web-view UI flag has boolean shape.
  use Nil <- result.try(case dict.get(fields, "ui") {
    Error(Nil) | Ok(tom.Bool(_)) -> Ok(Nil)
    Ok(_) -> Error("daemon.ui must be true or false")
  })

  // The listed web-view origins are parsed whole here too, so a session's
  // catalogue and the daemon's startup refuse the same bad entry with the
  // same words (protocol-change/052).
  use _origins <- result.try(ui_origin.from_fields(fields))

  // The listener address is read through the same parser for the same
  // reason. Only startup acts on it; a catalogue reload validates it and
  // never rebinds, so a changed address waits for a restart.
  use _address <- result.try(listen_address.from_fields(fields))
  use connections <- result.try(positive(
    fields,
    "max_connections",
    defaults.connections,
  ))
  use reserved_message_bytes <- result.try(positive(
    fields,
    "max_reserved_message_bytes",
    defaults.reserved_message_bytes,
  ))
  use capacity <- result.try(capacity_of(fields))
  Ok(Limits(connections:, reserved_message_bytes:, capacity:))
}

/// Extracts a positive integer limit from TOML fields, falling back to default.
fn positive(fields, key, default) {
  case dict.get(fields, key) {
    Error(Nil) -> Ok(default)
    Ok(tom.Int(value)) if value > 0 -> Ok(value)
    Ok(_) -> Error("daemon." <> key <> " must be a positive integer")
  }
}

/// Reads the session-slot ceiling, checked against the same bound the
/// `--capacity` flag enforces so either source refuses the same bad number.
fn capacity_of(fields: Dict(String, tom.Toml)) -> Result(Int, String) {
  use capacity <- result.try(positive(fields, "capacity", defaults.capacity))

  // A positive value still owes the ceiling, the parser's bound.
  case capacity <= capacity_ceiling {
    True -> Ok(capacity)
    False ->
      Error(
        "daemon.capacity must be between 1 and "
        <> int.to_string(capacity_ceiling),
      )
  }
}

/// Describes the exhausted count ceiling without exposing session metadata.
///
/// ## Examples
///
/// ```gleam
/// limits.count_refusal(limits.defaults)
/// ```
pub fn count_refusal(limits: Limits) -> String {
  "daemon connection limit reached (daemon.max_connections = "
  <> int.to_string(limits.connections)
  <> "); close another terminal or raise the setting and restart the daemon"
}

/// Describes the exhausted payload ceiling without implying allocated memory.
///
/// ## Examples
///
/// ```gleam
/// limits.bytes_refusal(limits.defaults)
/// ```
pub fn bytes_refusal(limits: Limits) -> String {
  "daemon connection message budget reached (daemon.max_reserved_message_bytes = "
  <> int.to_string(limits.reserved_message_bytes)
  <> "); close another terminal or raise the setting and restart the daemon"
}
