//// Recognized permanent provider codes own policy before diagnostic heuristics.
//// Adapters and retry classification share this vocabulary so adding context
//// cannot turn an identified denial into a transient failure.
////
//// A code outside the vocabulary decides nothing, but an operator still needs
//// to know which one arrived. `name` is the only door by which such a code
//// reaches a diagnostic, and it admits an identifier and nothing else.

import gleam/list
import gleam/string

const permanent_codes = [
  "authentication_error", "invalid_api_key", "unauthorized", "permission_error",
  "permission_denied", "invalid_request_error", "invalid_request",
  "invalid_prompt", "model_not_found", "insufficient_quota",
  "credit_balance_exhausted", "organization_spend_limit_exceeded",
  "project_spend_limit_exceeded", "organization_usage_limit_exceeded",
  "usage_not_included", "usage_limit_reached", "budget_reached",
  "flex_unavailable", "cyber_policy", "bio_policy",
  "misalignment_policy_violation", "context_length_exceeded",
]

/// Identified request, access, quota and context failures cannot be repaired by
/// replaying the same request. This fixed vocabulary contains no remote prose.
///
/// ## Examples
///
/// ```gleam
/// assert error_code.is_permanent("permission_denied")
/// assert !error_code.is_permanent("server_error")
/// ```
pub fn is_permanent(code: String) -> Bool {
  list.contains(permanent_codes, code)
}

const max_name_bytes = 64

const max_name_digits = 4

/// An unfamiliar code, if it is safe to show: a lowercase letter, then
/// lowercase letters, digits and underscores, at most 64 bytes with at most
/// four digits.
///
/// The code is whatever the endpoint sent, so it could be prose or a reflected
/// credential. The alphabet excludes prose. The digit bound excludes keys and
/// tokens, which are dense with digits, where error codes hold a status or a
/// version at most. A code that fails is dropped whole, because a shortened one
/// would name something the provider never said.
///
/// ## Examples
///
/// ```gleam
/// assert error_code.name("plan_limit_reached") == Ok("plan_limit_reached")
/// assert error_code.name("Try again later") == Error(Nil)
/// ```
pub fn name(code: String) -> Result(String, Nil) {
  let characters = string.to_graphemes(code)
  let digits = list.count(characters, string.contains(digit, _))

  // The first character is held to letters so that a bare number is no name.
  case characters {
    [first, ..rest] ->
      case
        string.byte_size(code) <= max_name_bytes
        && digits <= max_name_digits
        && string.contains(letter, first)
        && list.all(rest, string.contains(letter <> digit <> "_", _))
      {
        True -> Ok(code)
        False -> Error(Nil)
      }
    [] -> Error(Nil)
  }
}

const letter = "abcdefghijklmnopqrstuvwxyz"

const digit = "0123456789"
