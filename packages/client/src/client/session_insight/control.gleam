//// The cell `insight/control`: the owner's switch, the recipient the owner
//// approved, and the identity of the session's branch (protocol-change/135,
//// section 1).
////
//// ## Flow
////
//// `new` → `encode` → `decode`
////
//// 1. `new` is the cell of a session whose switch has never been pressed.
//// 2. `encode` writes the JSON of section 1, refused when it would be over the
////    cell's size.
//// 3. `decode` reads it back totally: an unknown version, a missing member or
////    a switch that is on without a recipient is a refusal, and a reader that
////    is refused sends nothing.
////
//// # What cannot be written
////
//// A switch that is on carries the approved recipient and the custody token of
//// that press in the same variant, so a cell that sends without an approval
//// has no value here. Off carries nothing: turning on again always approves
//// again.
////
//// # The budget members
////
//// The wire form keeps `extract_limit` and `brief_limit`, and this code writes
//// zero for both: the spending budget was removed (protocol-change/135, the
//// addendum of 2026-12-03). They are required on read, as every member is, and
//// their values are not used.

import client/insight_recipient.{type Recipient}
import core/json.{type JsonValue}
import gleam/bool
import gleam/result
import session_view/insight
import session_view/insight/codec

/// The cell's key.
pub const key = "insight/control"

/// The most bytes the cell may hold, as every small insight cell (section 1).
pub const size_limit = 1024

/// What the owner chose.
pub type Switch {
  /// The owner turned insights on, for this recipient and this arrival.
  Approved(
    /// Who the owner saw and approved. It holds no secret.
    recipient: Recipient,
    /// The move that brought the session here, or `""` for one that never
    /// moved. A later arrival has another, so it asks again.
    custody: String,
  )

  /// Insights are off, which is also what an absent cell means.
  Off
}

/// The stored cell.
pub type Control {
  Control(
    /// The owner's choice.
    switch: Switch,
    /// Raised by "Delete insights".
    generation: Int,
    /// Raised when the leaf moves to an entry that does not descend from
    /// `leaf` (section 3).
    lineage: Int,
    /// The leaf entry last compared, or `""` for a session with none.
    leaf: String,
  )
}

/// Why the cell could not be written or read.
pub type Refusal {
  /// The text is over `size_limit` bytes; the value is its size.
  TooLong(bytes: Int)

  /// A member is missing, of the wrong type, or the version is unknown.
  Unreadable
}

/// The cell of a session that has never been switched.
///
/// ## Examples
///
/// ```gleam
/// assert control.new("").switch == control.Off
/// ```
pub fn new(leaf: String) -> Control {
  Control(switch: Off, generation: 0, lineage: 0, leaf:)
}

/// The cell as the JSON value stored, or a refusal when it is too long.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(value) = control.encode(control.new(""))
/// assert control.decode(value) == Ok(control.new(""))
/// ```
pub fn encode(cell: Control) -> Result(JsonValue, Refusal) {
  let value = to_json(cell)
  let size = insight.bytes(json.to_string(value))
  use <- bool.guard(size > size_limit, Error(TooLong(size)))

  Ok(value)
}

/// The cell's JSON, in the member order of section 1.
fn to_json(cell: Control) -> JsonValue {
  // Only an approved switch writes a recipient and a custody token.
  let #(word, recipient, custody) = case cell.switch {
    Approved(recipient:, custody:) -> #(
      "on",
      insight_recipient.to_json(recipient),
      custody,
    )
    Off -> #("off", json.Null, "")
  }

  json.Object([
    #("v", json.Int(codec.version)),
    #("switch", json.String(word)),
    #("recipient", recipient),
    #("custody", json.String(custody)),
    #("generation", json.Int(cell.generation)),
    #("lineage", json.Int(cell.lineage)),
    #("leaf", json.String(cell.leaf)),
    #("extract_limit", json.Int(0)),
    #("brief_limit", json.Int(0)),
  ])
}

/// Reads a stored cell. Total: any value is a cell or a refusal.
///
/// ## Examples
///
/// ```gleam
/// assert control.decode(json.Null) == Error(control.Unreadable)
/// ```
pub fn decode(value: JsonValue) -> Result(Control, Refusal) {
  read(value) |> result.replace_error(Unreadable)
}

/// The members, each required.
fn read(value: JsonValue) -> Result(Control, Nil) {
  use fields <- result.try(codec.versioned(value) |> result.replace_error(Nil))
  use switch <- result.try(switch_of(fields))
  use generation <- result.try(count(fields, "generation"))
  use lineage <- result.try(count(fields, "lineage"))
  use leaf <- result.try(text(fields, "leaf"))
  use _extract <- result.try(count(fields, "extract_limit"))
  use _brief <- result.map(count(fields, "brief_limit"))

  Control(switch:, generation:, lineage:, leaf:)
}

/// The switch with what an on switch must carry.
fn switch_of(fields: List(#(String, JsonValue))) -> Result(Switch, Nil) {
  use word <- result.try(text(fields, "switch"))
  use custody <- result.try(text(fields, "custody"))

  // Only an on switch has a recipient to read, and it must read.
  case word {
    "off" -> Ok(Off)
    "on" -> {
      use found <- result.try(
        codec.member(fields, "recipient") |> result.replace_error(Nil),
      )
      use recipient <- result.map(
        insight_recipient.of_json(found) |> result.replace_error(Nil),
      )
      Approved(recipient:, custody:)
    }
    _ -> Error(Nil)
  }
}

/// A string member.
fn text(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(String, Nil) {
  codec.text_at(fields, name) |> result.replace_error(Nil)
}

/// A member that is a whole number of zero or more.
fn count(fields: List(#(String, JsonValue)), name: String) -> Result(Int, Nil) {
  codec.count_at(fields, name) |> result.replace_error(Nil)
}
