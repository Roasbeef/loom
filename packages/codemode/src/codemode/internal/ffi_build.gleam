//// OTP exposes neither a recursive APFS clone nor phase timing through
//// Gleam's libraries. Keep the native operations behind this boundary.
////
//// The portable copy stays in the builder so every platform uses the
//// same seed verification and dependency ordering.

/// Runs the portable copy unless Darwin can request a copy-on-write tree.
///
/// ## Examples
///
/// `clone_tree(source, destination, portable)` returns the copy result.
@external(erlang, "codemode_ffi", "clone_tree")
pub fn clone_tree(
  source: String,
  destination: String,
  portable: fn() -> Result(Nil, String),
) -> Result(Nil, String)

/// Records elapsed monotonic time without inspecting the result.
///
/// ## Examples
///
/// `measure("compile", fn() { 1 }) == 1`.
@external(erlang, "codemode_ffi", "measure")
pub fn measure(phase: String, operation: fn() -> a) -> a
