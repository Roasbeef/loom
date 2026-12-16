//// What the daemon can ask of one resident session about its insights: the
//// owner's switch, "Delete insights", and the records behind a card
//// (protocol-change/135, section 7).
////
//// A session's assembly closes each function over the parts of the session it
//// needs and nothing else, so the daemon's registry holds no store handle. A
//// session that is not resident has no seam, and the door answers
//// `not_resident` for it.

import client/session_insight/erase
import client/session_insight/sources
import client/session_insight/switch
import session_view/insight/reply

/// The three things a resident session answers.
pub type Seam {
  Seam(
    /// The owner's press of the switch.
    press: fn(switch.Change) -> Result(Nil, switch.Refusal),
    /// "Delete insights", for the store's half.
    erase: fn() -> Result(erase.Outcome, erase.Refusal),
    /// The records behind a card.
    source: fn(String) -> Result(List(reply.Record), sources.Refusal),
  )
}
