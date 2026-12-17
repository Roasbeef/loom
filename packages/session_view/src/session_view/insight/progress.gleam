//// What insights remembers besides facts and claims: where each stored part
//// ended, what it could not read, what it has spent, and what the harness
//// counted.
////
//// Coverage is a list of the entry ids where stored parts ended, and not one
//// sequence number. A person can navigate to any entry, including one on an
//// abandoned branch, so "read up to sequence 900" would skip unread records
//// after a rewind. Parts are extracted in order along one lineage, so a part's
//// end covers that part and all its ancestors. On the current lineage,
//// coverage reaches the newest record that is the end of a stored part
//// (`coverage.covered_through`), and every record after it is unread. A rewind
//// into the middle of a stored part reads that part's records again, which can
//// repeat a fact. Nothing is skipped.
////
//// The list of ends and the gaps are one cell so that one batch can write a
//// part's facts, its claims and its end together, and a crash cannot store
//// half a part or skip one. The spend is its own cell, written before each
//// model request, so a crash can only make it overcount. Ends and gaps share
//// one bound, because a gap also ends its part and both feed coverage. The
//// count of briefs is in the same cell as the ends, so a brief's number is
//// stored in the transaction that stores the brief and is never used twice.
//// These are plain data. The machine that decides when to read, and writes the
//// cells, is not here.
////
//// ## Who builds and reads these
////
//// `Progress` is read and replaced as a whole by the machine and written by
//// `codec`. `add_end` and `add_gap` are the only ways to extend the two lists,
//// and each refuses at the shared bound instead of dropping an entry. `Spend`
//// is replaced on its own.

import gleam/list
import gleam/option.{type Option}
import session_view/insight
import session_view/insight/drops.{type Drops}
import session_view/insight/state.{type Counts, type Unseen}

/// Where one stored part ended.
pub type End {
  End(
    /// The entry id of the part's last record.
    through: String,
    /// That record's sequence.
    seq: Int,
    /// That record's time, in Unix milliseconds.
    at: Int,
  )
}

/// Why a stretch of records was not summarized. The records themselves are
/// in the transcript either way; a reason only says why the model's answer
/// about them was not kept.
pub type GapReason {
  /// The answer hit the output limit even for a part of one record, so
  /// splitting it further could not help.
  CutOff

  /// Two answers about the part were both unreadable.
  Unreadable
}

/// A stretch of records that was not summarized. The view shows it, and it is
/// never shown as "nothing happened". A gap also ends its part, so `through`
/// is the end it adds to coverage.
pub type Gap {
  Gap(
    /// The sequence of the first record of the part.
    from_seq: Int,
    /// The sequence of its last record.
    to_seq: Int,
    /// The entry id of its last record.
    through: String,
    /// When the part was given up, in Unix milliseconds.
    at: Int,
    /// Why, or `None` for a gap stored before reasons were recorded.
    reason: Option(GapReason),
  )
}

/// The cell `insight/state`.
pub type Progress {
  Progress(
    /// The ends of the stored parts, oldest first. With `gaps` there are at
    /// most `insight.ends_most` of them together. Never shortened.
    ends: List(End),
    gaps: List(Gap),
    /// Live facts the extraction request no longer shows.
    unseen: List(Unseen),
    /// The total of what validation left out, over every part.
    drops: Drops,
    /// The harness's own counts of failed responses.
    harness: Counts,
    /// How many briefs this session has stored. The next brief takes the number
    /// after this one, and the count rises in the same transaction that stores
    /// the brief, so a number is never repeated. A deletion removes this cell,
    /// and the count starts again at zero under a new generation.
    briefs: Int,
  )
}

/// Tokens spent, and the amount reserved for the request in flight. Each of
/// the two shares has its own use and its own reservation, so what a crash
/// leaves reserved is charged to the share that sent the request. The rules
/// that change these numbers are in `session_view/insight/spend`.
pub type Spend {
  Spend(
    /// Tokens used by extraction requests, counting every attempt.
    extract: Int,
    /// Tokens used by brief requests, counting every attempt.
    brief: Int,
    /// Tokens reserved before an extraction request, until its usage replaces
    /// them. Zero when none is in flight.
    reserved_extract: Int,
    /// Tokens reserved before a brief request, until its usage replaces them.
    /// Zero when none is in flight.
    reserved_brief: Int,
  )
}

/// Why a part's end was not added.
pub type Refusal {
  /// The ends and gaps together hold `insight.ends_most` entries. Extraction
  /// stops here, and the view says so. An end is never dropped to make room,
  /// because a dropped end would send already-read records to the model again.
  EndsFull
}

/// A session that has read nothing.
pub fn start() -> Progress {
  Progress(
    ends: [],
    gaps: [],
    unseen: [],
    drops: drops.none,
    harness: state.Counts(0, 0),
    briefs: 0,
  )
}

/// A session that has spent nothing.
pub const no_spend =
  Spend(extract: 0, brief: 0, reserved_extract: 0, reserved_brief: 0)

/// Adds the end of a stored part, or says the ends and gaps are full.
///
/// ## Examples
///
/// ```gleam
/// let added = progress.add_end(progress.start(), progress.End("e9", 9, 0))
/// assert added == Ok(progress.Progress(..progress.start(), ends: [progress.End("e9", 9, 0)]))
/// ```
pub fn add_end(one: Progress, end: End) -> Result(Progress, Refusal) {
  case parts_stored(one) >= insight.ends_most {
    True -> Error(EndsFull)
    False -> Ok(Progress(..one, ends: list.append(one.ends, [end])))
  }
}

/// Adds a part that was not summarized, or says the ends and gaps are full. A
/// gap ends its part, so it shares the bound with the ends.
///
/// ## Examples
///
/// ```gleam
/// let gap = progress.Gap(1, 3, "e3", 0, option.None)
/// assert progress.add_gap(progress.start(), gap)
///   == Ok(progress.Progress(..progress.start(), gaps: [gap]))
/// ```
pub fn add_gap(one: Progress, gap: Gap) -> Result(Progress, Refusal) {
  case parts_stored(one) >= insight.ends_most {
    True -> Error(EndsFull)
    False -> Ok(Progress(..one, gaps: list.append(one.gaps, [gap])))
  }
}

/// How many parts are stored, those read and those that could not be.
///
/// ## Examples
///
/// ```gleam
/// assert progress.parts_stored(progress.start()) == 0
/// ```
pub fn parts_stored(one: Progress) -> Int {
  list.length(one.ends) + list.length(one.gaps)
}

/// The number the next brief takes.
///
/// ## Examples
///
/// ```gleam
/// assert progress.next_brief(progress.start()) == 1
/// ```
pub fn next_brief(one: Progress) -> Int {
  one.briefs + 1
}

/// The state after a brief was stored, with the count raised by one.
///
/// ## Examples
///
/// ```gleam
/// assert progress.with_brief(progress.start()).briefs == 1
/// ```
pub fn with_brief(one: Progress) -> Progress {
  Progress(..one, briefs: one.briefs + 1)
}

/// Every end that counts toward coverage: the stored parts' ends and the ends
/// of the parts that were not summarized.
///
/// ## Examples
///
/// ```gleam
/// assert progress.all_ends(progress.start()) == []
/// ```
pub fn all_ends(one: Progress) -> List(End) {
  list.append(
    one.ends,
    list.map(one.gaps, fn(gap) { End(gap.through, gap.to_seq, gap.at) }),
  )
}
