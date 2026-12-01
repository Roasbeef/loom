//// What insights remembers besides facts and claims: how far it has read, what
//// it could not read, what it has spent, and what the harness counted.
////
//// The cursor and the gaps are one cell so that one batch can write a part's
//// facts, its claims and the cursor together, and a crash cannot store half a
//// part or skip one. The spend is its own cell, written before each model
//// request, so a crash can only make it overcount. These are plain data. The
//// machine that decides when to read, and writes the cells, is not here.
////
//// ## Who builds and reads these
////
//// `Progress` is read and replaced as a whole by the machine and written by
//// `codec`. `Spend` is replaced on its own.

import gleam/option.{type Option, None}
import session_view/insight/drops.{type Drops}
import session_view/insight/state.{type Counts, type Unseen}

/// How far a session has been read.
pub type Cursor {
  Cursor(
    /// The sequence of the newest record a stored part covered.
    seq: Int,
    /// That record's entry id.
    through: String,
    /// That record's time, in Unix milliseconds.
    at: Int,
  )
}

/// A stretch of records that could not be read. The view shows it, and it is
/// never shown as "nothing happened".
pub type Gap {
  Gap(
    /// The sequence of the first record of the part.
    from_seq: Int,
    /// The sequence of its last record.
    to_seq: Int,
    /// When the second failed answer was given, in Unix milliseconds.
    at: Int,
  )
}

/// The cell `insight/state`.
pub type Progress {
  Progress(
    /// `None` until a part is stored.
    cursor: Option(Cursor),
    gaps: List(Gap),
    /// Live facts the extraction request no longer shows.
    unseen: List(Unseen),
    /// The total of what validation left out, over every part.
    drops: Drops,
    /// The harness's own counts of failed responses.
    harness: Counts,
  )
}

/// Tokens spent, and the amount reserved for the request in flight.
pub type Spend {
  Spend(
    /// Tokens used by extraction requests, counting every attempt.
    extract: Int,
    /// Tokens used by brief requests, counting every attempt.
    brief: Int,
    /// Tokens reserved before a request, until its usage replaces them.
    reserved: Int,
  )
}

/// A session that has read nothing.
pub fn start() -> Progress {
  Progress(
    cursor: None,
    gaps: [],
    unseen: [],
    drops: drops.none,
    harness: state.Counts(0, 0),
  )
}

/// A session that has spent nothing.
pub const no_spend = Spend(extract: 0, brief: 0, reserved: 0)
