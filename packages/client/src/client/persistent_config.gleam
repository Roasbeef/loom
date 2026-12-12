//// Decode the optional `[persistent]` operation limits from the same TOML
//// document as the route. Reject typos rather than silently running uncapped.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{Some}
import runtime/persistent
import tom

/// Test and embedded hosts default to no limits.
pub const default_limits = persistent.unlimited

/// Missing keys leave the corresponding resource unlimited.
///
/// ## Examples
///
/// ```gleam
/// assert from_document(dict.new()) == Ok(persistent.unlimited)
/// ```
pub fn from_document(
  document: Dict(String, tom.Toml),
) -> Result(persistent.Limits, String) {
  // Only a table can express independent limits.
  case dict.get(document, "persistent") {
    Error(Nil) -> Ok(persistent.unlimited)
    Ok(tom.Table(fields)) ->
      list.try_fold(dict.to_list(fields), persistent.unlimited, add_limit)
    Ok(_) -> Error("[persistent] must be a table")
  }
}

/// Accept only positive integers, with no unit coercions.
fn add_limit(
  limits: persistent.Limits,
  field: #(String, tom.Toml),
) -> Result(persistent.Limits, String) {
  let #(key, value) = field

  // Zero isn't an alias for unlimited: removing the key is explicit.
  case key, value {
    "max_seconds", tom.Int(n) if n > 0 ->
      Ok(persistent.Limits(..limits, max_seconds: Some(n)))
    "max_tokens", tom.Int(n) if n > 0 ->
      Ok(persistent.Limits(..limits, max_tokens: Some(n)))
    "max_seconds", _ | "max_tokens", _ ->
      Error("persistent." <> key <> " must be a positive integer")
    _, _ -> Error("unknown [persistent] key: " <> key)
  }
}
