//// A retiring build may remove only an empty reservation. Simplifile
//// exposes recursive deletion but lacks OTP's empty-directory operation.
//// Reuse the builder's monotonic phase logger to correlate the worker
//// with the execution that handed it the directory.

import gleam/erlang/process.{type Pid}
import simplifile

/// Releases a reservation only if no files remain.
///
/// ## Examples
///
/// `release(path)` leaves a nonempty directory alone.
@external(erlang, "simplifile_erl", "delete_directory")
pub fn release(path: String) -> Result(Nil, simplifile.FileError)

/// Times cleanup against the original execution process.
///
/// ## Examples
///
/// `measure(owner, "cleanup", fn() { Nil })` returns Nil.
@external(erlang, "codemode_ffi", "measure_for")
pub fn measure(owner: Pid, phase: String, operation: fn() -> a) -> a
