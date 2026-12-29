//// The stored form of a session's second machine (protocol-change/150).
////
//// The cell has two writers: the owner's `/machine`, through
//// `client/also_machine`, and the owner's yes to `request_machine`, through
//// `client/attention`, which commits it with the answer. Both take its key and
//// shape from here. It is its own module because `attention` sits below the
//// tools that `also_machine` reaches, and importing that module would close a
//// cycle.

import core/json.{type JsonValue}

/// The reserved key of the attachment cell. The `client/` prefix keeps it out
/// of reach of a model's `put_fact`.
pub const key = "client/remote/also"

/// The cell's value for a workspace on a configured executor.
///
/// ## Examples
///
/// ```gleam
/// // also_cell.value("mac", "project")
/// ```
pub fn value(executor: String, workspace: String) -> JsonValue {
  json.Object([
    #("executor", json.String(executor)),
    #("workspace", json.String(workspace)),
  ])
}
