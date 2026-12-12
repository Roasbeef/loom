//// Advisory turn time, not an accounting limit. Only inference renews the
//// planning window. Compaction doesn't affect it and no timer wakes an idle
//// strand. A restarted strand reconstructs from the durable operation start.

import core/ids.{type OpId}
import core/json.{type JsonValue}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

/// A strand retains at most one anchor, scoped to the operation that set it.
pub opaque type Window {
  Window(operation: OpId, anchor: Int)
}

const refresh_ms = 43_200_000

const day_ms = 86_400_000

const key = "loom_persistent_time"

/// Stamp the ephemeral request options, never the saved strand options.
///
/// ## Examples
///
/// ```gleam
/// // let #(window, options) = persistent_time.stamp(None, op, start, now, options)
/// ```
pub fn stamp(
  previous: Option(Window),
  operation: OpId,
  started: Int,
  now: Int,
  options: JsonValue,
) -> #(Window, JsonValue) {
  // Do not inherit the previous operation’s deadline.
  let base = case previous {
    Some(Window(id, anchor)) if id == operation -> anchor
    _ -> started
  }

  // A late wake starts one fresh day, not a series of catch-up renewals.
  let anchor = case now - base >= refresh_ms {
    True -> now
    False -> base
  }

  let timing = json.Array([json.Int(now), json.Int(anchor + day_ms)])

  // Non-object options belong to custom embedders and are opaque here.
  let updated = case options {
    json.Object(fields) ->
      json.Object([
        #(key, timing),
        ..list.filter(fields, fn(pair) { pair.0 != key })
      ])
    other -> other
  }

  #(Window(operation, anchor), updated)
}

/// Render the current reminder from one sampled clock. It is never a user
/// instruction, and a deadline extension never grants more authority.
///
/// ## Examples
///
/// ```gleam
/// assert persistent_time.reminder(json.Object([])) == None
/// ```
pub fn reminder(options: JsonValue) -> Option(String) {
  // Only consume the private leading field added by stamp.
  case options {
    json.Object([#(name, json.Array([json.Int(now), json.Int(deadline)])), ..])
      if name == key
    ->
      Some(
        "<current_time_reminder>Current Unix time (ms): "
        <> int.to_string(now)
        <> "</current_time_reminder>\n<persistent_turn_budget>Planning deadline (Unix ms): "
        <> int.to_string(deadline)
        <> ". This rolling horizon is not a requirement to wait. Respect earlier user limits. Finish once the requested outcome is established.</persistent_turn_budget>",
      )
    _ -> None
  }
}
