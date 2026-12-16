//// "Delete insights" for one resident session: the store's half of
//// `insights.delete` (protocol-change/135, section 4).
////
//// ## Flow
////
//// `apply` → `written` → `commit`
////
//// 1. `apply` reads the keys and sequences of every cell a deletion touches,
////    which needs no cell to decode, so a damaged fact or claim can be deleted.
//// 2. The edits remove those cells and rewrite the control cell with the
////    switch off and the next generation, in one transaction, each expecting
////    the sequence it was read at (commit **D**).
//// 3. A cell that moved after it was read loses the transaction, and the read
////    is made again, up to three times. The machine's own writes are short, so
////    a third loss is a busy session and the owner may press again.
////
//// The session's transcript, its facts and every other cell stay as they are,
//// and the spend cell is kept. The catalogue's half (the stub copy and the
//// readers' marks) is the registry's, and is done after this returns.

import client/session_insight/control
import client/session_insight/store
import gleam/option.{type Option, None, Some}
import gleam/result
import runtime/api
import session/session.{type Session}

/// How many times a commit that met a moved cell is built again.
const attempts = 3

/// What a resident session needs for its store to be erased.
pub type Deps {
  Deps(
    /// The session store, read directly.
    session: Session,
    /// The reserved-fact writer.
    writer: store.Writer,
  )
}

/// What a deletion did to the store.
pub type Outcome {
  /// The session was never switched on, so it held no insight cell.
  NothingStored

  /// Cells were removed and no control cell was written: the store held none
  /// that read, so there is no generation to raise and no stub copy to make.
  Cleared

  /// The cells were removed. These are the control cell's new generation and
  /// its lineage, which the catalogue's stub copy carries.
  Erased(generation: Int, lineage: Int)
}

/// Why a deletion changed nothing.
pub type Refusal {
  /// The store could not be read or written.
  Busy

  /// A cell kept moving under the deletion, so it lost every attempt
  /// (protocol-change/135, section 4).
  Contended
}

/// Deletes the session's insights.
///
/// ## Examples
///
/// ```gleam
/// // erase.apply(deps) == Ok(erase.NothingStored) for a session never on.
/// ```
pub fn apply(deps: Deps) -> Result(Outcome, Refusal) {
  written(attempts, deps)
}

/// Builds the edits from a fresh read and commits them, building again when a
/// cell moved.
fn written(left: Int, deps: Deps) -> Result(Outcome, Refusal) {
  let outcome = {
    use held <- result.try(store.erasure(deps.session))
    use built <- result.try(store.erased(held))
    commit(deps, built)
  }

  // A moved cell is read again; any other fault is the caller's to hear.
  case outcome {
    Ok(done) -> Ok(done)
    Error(store.Moved) if left > 1 -> written(left - 1, deps)
    Error(store.Moved) -> Error(Contended)
    Error(_) -> Error(Busy)
  }
}

/// Commits the edits of a deletion, when it has any.
fn commit(
  deps: Deps,
  built: Option(#(List(api.ReservedFactEdit), Option(control.Control))),
) -> Result(Outcome, store.Fault) {
  // A session with no control cell never switched insights on, so there is
  // nothing to remove and nothing to write.
  case built {
    None -> Ok(NothingStored)
    Some(#(edits, None)) -> {
      use Nil <- result.map(store.commit(deps.writer, edits))
      Cleared
    }
    Some(#(edits, Some(next))) -> {
      use Nil <- result.map(store.commit(deps.writer, edits))
      Erased(generation: next.generation, lineage: next.lineage)
    }
  }
}
