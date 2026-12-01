//// What has been read, on the lineage as it is now.
////
//// A part's stored end covers that part and every ancestor of it. Because
//// parts are extracted in order along one lineage, the records on the current
//// lineage up to its newest part end were all read at some point, whichever
//// branch they were read on. Everything after that record is unread. Nothing
//// is skipped, whatever navigation did. A rewind into the middle of a stored
//// part finds no end of that part on the lineage, so the part's records are
//// read again and a fact can repeat. That is the whole cost, and there is no
//// separate rule for rewinds.
////
//// ## Flow
////
//// `unread_parts` → `covered_through` → `render.parts`
////
//// 1. `covered_through` finds the newest record of the lineage that is the end
////    of a stored part, or of a part that could not be read.
//// 2. `unread_parts` renders the lineage with that record as the covered point.
////    Covered records still feed the repeated-paragraph set but are not
////    returned, and a covered record nothing later needs is not drafted at all.
//// 3. `unread` is the records after that point, for a size check.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import session_view/insight/mask
import session_view/insight/progress.{type Progress}
import session_view/insight/record.{type Record}
import session_view/insight/render

/// The sequence of the newest record on the lineage that ends a stored part.
/// `records` are the lineage, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert coverage.covered_through([], []) == None
/// ```
pub fn covered_through(
  records: List(Record),
  ends: List(progress.End),
) -> Option(Int) {
  let ids = set.from_list(list.map(ends, fn(end) { end.through }))

  list.fold(records, None, fn(newest, one) {
    case set.contains(ids, one.id) {
      True -> Some(one.seq)
      False -> newest
    }
  })
}

/// The records of the lineage that no stored part covers.
///
/// ## Examples
///
/// ```gleam
/// assert coverage.unread([], progress.start()) == []
/// ```
pub fn unread(records: List(Record), stored: Progress) -> List(Record) {
  case covered_through(records, progress.all_ends(stored)) {
    None -> records
    Some(seq) -> list.filter(records, fn(one) { one.seq > seq })
  }
}

/// The parts to extract next: the unread records of the lineage, rendered with
/// the covered ones counted only for what later records need.
///
/// ## Examples
///
/// ```gleam
/// assert coverage.unread_parts([], progress.start(), mask.default) == []
/// ```
pub fn unread_parts(
  records: List(Record),
  stored: Progress,
  policy: mask.Policy,
) -> List(render.Part) {
  render.parts(
    records,
    covered_through(records, progress.all_ends(stored)),
    policy,
  )
}
