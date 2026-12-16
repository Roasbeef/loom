//// What the daemon can ask of one resident session about its insights: the
//// owner's switch, "Delete insights", and the records behind a card
//// (protocol-change/135, section 7).
////
//// A session's assembly closes one function over the parts of the session it
//// needs and nothing else, so the daemon's registry holds no store handle. It
//// is one function and not one for each question because the registry keeps
//// this value for every admitted session, and a closure's environment is
//// counted in full each time a value names it: three closures over the same
//// runtime held that runtime three times
//// (`owned_assembly_test`, "a resident projection excludes the session
//// runtime"). A session that is not resident has no seam, and the door answers
//// `not_resident` for it.
////
//// ## Flow
////
//// `new` → `press` / `erase` / `source` → the function `new` was given

import client/session_insight/erase
import client/session_insight/sources
import client/session_insight/switch
import session_view/insight/reply

/// One question to a resident session.
pub type Ask {
  /// The owner's press of the switch.
  Press(switch.Change)

  /// "Delete insights", for the store's half.
  Erase

  /// The records behind one card id.
  Source(String)
}

/// What a session answers to an `Ask`, one variant for each question.
pub type Answer {
  Pressed(Result(Nil, switch.Refusal))
  Erased(Result(erase.Outcome, erase.Refusal))
  Sourced(Result(List(reply.Record), sources.Refusal))
}

/// The one function a resident session answers through.
pub opaque type Seam {
  Seam(ask: fn(Ask) -> Answer)
}

/// Wraps the function a session's assembly built. It must answer each `Ask`
/// with the `Answer` of the same name.
///
/// ## Examples
///
/// ```gleam
/// // seam.new(fn(_) { seam.Erased(Error(erase.Busy)) })
/// ```
pub fn new(ask: fn(Ask) -> Answer) -> Seam {
  Seam(ask:)
}

/// Presses the switch. An answer of another kind is a session that could not
/// be written.
///
/// ## Examples
///
/// ```gleam
/// // seam.press(held, switch.TurnOff)
/// ```
pub fn press(held: Seam, change: switch.Change) -> Result(Nil, switch.Refusal) {
  case held.ask(Press(change)) {
    Pressed(done) -> done
    Erased(_) | Sourced(_) -> Error(switch.Busy)
  }
}

/// Deletes the session's stored insights.
///
/// ## Examples
///
/// ```gleam
/// // seam.erase(held)
/// ```
pub fn erase(held: Seam) -> Result(erase.Outcome, erase.Refusal) {
  case held.ask(Erase) {
    Erased(done) -> done
    Pressed(_) | Sourced(_) -> Error(erase.Busy)
  }
}

/// Reads the records behind one card id.
///
/// ## Examples
///
/// ```gleam
/// // seam.source(held, "f41")
/// ```
pub fn source(
  held: Seam,
  id: String,
) -> Result(List(reply.Record), sources.Refusal) {
  case held.ask(Source(id)) {
    Sourced(done) -> done
    Pressed(_) | Erased(_) -> Error(sources.Unreadable)
  }
}
