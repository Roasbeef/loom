//// A build root belongs to one execution until the last satellite settles.
//// Its original name can be reused on an approval retry. Rename before
//// returning so no deferred delete can touch the retry.

import client/internal/ffi_retire
import filepath
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import simplifile

/// Reclaims a daemon build without holding the tool result behind a tree walk.
/// Standalone callers own the enclosing directory and can remove it as soon
/// as the result arrives. Private evolution planes also own their parent.
///
/// ## Examples
///
/// `retire(Some(socket_root), root, socket_dir)` unlinks the socket first.
pub fn retire(
  socket_root: Option(String),
  root: String,
  sockets: String,
) -> Nil {
  let owner = process.self()
  use <- ffi_retire.measure(owner, "teardown", _)

  // Socket lifetime always ends before handing the build to another process.
  let _sockets = simplifile.delete(sockets)
  let _token = simplifile.delete(root <> "/token")

  let parent = filepath.directory_name(root)

  // The daemon owns the long-lived .codemode directory. A temporary
  // rig or evolution plane may tear its parent down immediately.
  let retired = case socket_root, filepath.base_name(parent) {
    Some(_), ".codemode" -> reserve_retirement(root, parent)
    _, _ -> Error(Nil)
  }

  // A full workspace or failed rename applies backpressure to the caller.
  case retired {
    Error(Nil) -> {
      let _removed = simplifile.delete(root)
      Nil
    }
    Ok(slot) -> {
      let _worker =
        process.spawn_unlinked(fn() {
          use <- ffi_retire.measure(owner, "cleanup", _)
          let _removed = simplifile.delete(slot <> "/build")
          let _released = ffi_retire.release(slot)
          Nil
        })
      Nil
    }
  }
}

/// Reserves one of three directories per workspace with exclusive mkdir.
/// Moving the entire root before returning lets an approval retry reuse the
/// original name immediately. A worker can only see its own retired tree.
fn reserve_retirement(root: String, parent: String) -> Result(String, Nil) {
  use slot <- result.try(
    list.find_map(["0", "1", "2"], fn(name) {
      let path = parent <> "/.retiring-" <> name
      simplifile.create_directory(path)
      |> result.replace(path)
      |> result.replace_error(Nil)
    }),
  )

  // A failed transfer leaves the original root in the caller's custody.
  case simplifile.rename(root, slot <> "/build") {
    Ok(Nil) -> Ok(slot)
    Error(_) -> {
      let _released = ffi_retire.release(slot)
      Error(Nil)
    }
  }
}
