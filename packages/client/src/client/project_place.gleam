//// Where a project's workers run: on the machine that owns the project, on a
//// named executor, or on whichever executor of a named pool has room
//// (protocol-change/149).
////
//// A place is a choice only the owner makes. It is written as one word in the
//// project's `workers_on` setting, and it names a table of the daemon's own
//// `loom.toml` and a workspace that executor registered. It never holds an
//// address, a path or a credential, so a value read from a wire or a ledger can
//// point a worker at a machine the owner already configured and at no other.
////
//// This module is pure. The registry decides whether a name is configured when
//// it creates the session, and the executor decides whether it serves the
//// workspace when the session attaches.
////
//// ## Flow
////
//// `parse` → `word`, and `target` for the registry's creation request

import gleam/result
import gleam/string
import storage/catalogue

/// Where a worker's tools run.
pub type Place {
  /// On the machine that owns the project, in a clone the host cuts.
  Here

  /// On the executor `[executors.<executor>]` names, in a worktree of a
  /// workspace it registered.
  OnExecutor(
    /// The `[executors.<name>]` key.
    executor: String,
    /// The workspace's name on that executor.
    workspace: String,
  )

  /// On an executor of `[pools.<pool>]`, picked when the session first opens.
  InPool(
    /// The `[pools.<name>]` key.
    pool: String,
    /// The workspace's name on every executor of the pool.
    workspace: String,
  )
}

/// Reads the word a client or the ledger holds: `here`, `<executor>/<workspace>`
/// or `pool:<pool>/<workspace>`.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.parse("here") == Ok(project_place.Here)
/// assert project_place.parse("box/loom")
///   == Ok(project_place.OnExecutor("box", "loom"))
/// assert project_place.parse("pool:linux/loom")
///   == Ok(project_place.InPool("linux", "loom"))
/// ```
pub fn parse(text: String) -> Result(Place, String) {
  // The pool's prefix cannot begin an executor's name, whose grammar has no
  // colon, so the two spellings never meet.
  case text {
    "here" -> Ok(Here)
    "pool:" <> rest -> {
      use #(pool, workspace) <- result.map(halves(rest))
      InPool(pool:, workspace:)
    }
    _ -> {
      use #(executor, workspace) <- result.map(halves(text))
      OnExecutor(executor:, workspace:)
    }
  }
}

/// Splits `<machine>/<workspace>` and judges each half.
fn halves(text: String) -> Result(#(String, String), String) {
  case string.split(text, "/") {
    [machine, workspace] -> {
      // The catalogue's own grammar, so a name it would refuse later is refused
      // here, in front of the person who typed it.
      case
        catalogue.is_executor_name(machine),
        catalogue.is_workspace_name(workspace)
      {
        True, True -> Ok(#(machine, workspace))
        _, _ -> Error(expected)
      }
    }
    _ -> Error(expected)
  }
}

/// The sentence a word that is no place is refused with.
const expected =
  "project.workers_on is `here`, `<executor>/<workspace>` or `pool:<pool>/<workspace>`"

/// The word a place is written as, which `parse` reads back.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.word(project_place.InPool("linux", "loom"))
///   == "pool:linux/loom"
/// ```
pub fn word(place: Place) -> String {
  case place {
    Here -> "here"
    OnExecutor(executor:, workspace:) -> executor <> "/" <> workspace
    InPool(pool:, workspace:) -> "pool:" <> pool <> "/" <> workspace
  }
}

/// What the registry's creation request says of a place: the workspace, the
/// executor and the pool, each the empty string when it does not apply. `clone`
/// is the directory the host cut for a worker on this machine.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.target(project_place.Here, "/s/tickets/t-a-1")
///   == project_place.Target("/s/tickets/t-a-1", "", "")
/// ```
pub fn target(place: Place, clone: String) -> Target {
  case place {
    Here -> Target(workspace: clone, executor: "", pool: "")
    OnExecutor(executor:, workspace:) -> Target(workspace:, executor:, pool: "")
    InPool(pool:, workspace:) -> Target(workspace:, executor: "", pool:)
  }
}

/// The three fields of a creation request that a place decides.
pub type Target {
  Target(
    /// A directory here, or a workspace's name on the executor.
    workspace: String,
    /// The executor, or the empty string.
    executor: String,
    /// The pool, or the empty string.
    pool: String,
  )
}

/// Reads a session's place back from its registration. A pool's session keeps
/// the pool's name after an executor was picked for it, and it is still the
/// pool's: a creation repeated after a crash must name what the first one did.
///
/// ## Examples
///
/// ```gleam
/// assert project_place.of_registration("/s/tickets/t-a-1", "", "")
///   == project_place.Here
/// ```
pub fn of_registration(
  workspace: String,
  executor: String,
  pool: String,
) -> Place {
  case executor, pool {
    "", "" -> Here
    _, "" -> OnExecutor(executor:, workspace:)
    _, _ -> InPool(pool:, workspace:)
  }
}
