//// A reader's place in a session: the one thing "new" is measured against.
////
//// A mark is a store sequence and a brief number, for one reader and one
//// session (protocol-change/135, section 8). The sequence says how far through
//// the records the reader caught up, and the brief number says which brief they
//// were sent. A card is new when the reader has a valid mark and the card is
//// beyond it, and the cards ask that question in exactly two ways, both here:
////
//// - `is_new_by_position` is for an open row, a claim, an answer and a gap. Only
////   the position decides, and the brief's number is never read, so a new brief
////   cannot make such a card new again.
//// - `is_new_line` is for a line the model wrote. It is new when its position is
////   beyond the mark, or when its `since` is above the marked brief number.
////
//// Nothing else compares a card with a mark, so the two cannot be asked
//// differently in two places. The cards (`card.age`) and the feed's heads
//// (`card.count_new`) both call these functions, and the heads read them over
//// the stored cards, so the two counts of new cards cannot differ.
////
//// ## Why `since` and the standing are enough for a line
////
//// A line's `since` is the largest value of `brief.line_since` over the facts it
//// cites. `brief.stamp` sets each fact's value to the previous brief's value
//// only when a line of the previous brief cited the fact too, in the same
//// standing, and to the new brief's own number otherwise. So the value is above
//// the marked brief number exactly when a cited fact was not cited by the marked
//// brief, or left and came back, or changed its standing since. That is the
//// whole of decision 6: a line is new if it uses a fact the marked summary
//// lacked or one that came back, or if the status of a fact changed, and
//// `is_new_line` adds the first part, records newer than the mark. A line that
//// is only reworded cites the same facts in the same standing, has the same
//// `since`, and is new only if its records are newer.
////
//// ## The reader's three states
////
//// A reader has no mark, has a mark that a rewind reset, or has a valid mark
//// (`Place`). A rewind raises the session's lineage, so a stored mark no longer
//// applies and every card has no age (`card.Unmarked`) until the reader marks
//// again. The two states without a valid mark age every card the same way. They
//// are kept apart because the reply tells the app which one it is, so that it
//// can say why the reader is not caught up. The words for that are the apps'.
////
//// This module never moves a mark: only a reader's press does, and that is the
//// daemon's.

/// A reader's stored mark that applies to the session's current lineage.
pub type Mark {
  Mark(
    /// The store sequence the reader caught up to.
    seq: Int,
    /// The number of the brief the reader caught up to.
    brief: Int,
  )
}

/// Where a reader stands against a session.
pub type Place {
  /// The reader has never marked this session.
  NoMark

  /// The reader marked this session, and then a rewind raised the lineage, so
  /// the stored mark no longer applies.
  Rewound

  /// A mark made on the session's current lineage.
  Marked(mark: Mark)
}

/// Whether a card with only a position is new against a valid mark: its
/// position is above the mark's sequence.
///
/// ## Examples
///
/// ```gleam
/// assert !mark.is_new_by_position(mark.Mark(5, 2), 5)
/// ```
///
/// ```gleam
/// assert mark.is_new_by_position(mark.Mark(5, 2), 6)
/// ```
pub fn is_new_by_position(mark: Mark, seq: Int) -> Bool {
  seq > mark.seq
}

/// Whether a line of the model is new against a valid mark: its position is
/// above the mark's sequence, or its `since` is above the mark's brief number.
///
/// ## Examples
///
/// ```gleam
/// assert !mark.is_new_line(mark.Mark(5, 2), 5, 2)
/// ```
///
/// ```gleam
/// assert mark.is_new_line(mark.Mark(5, 2), 5, 3)
/// ```
pub fn is_new_line(mark: Mark, seq: Int, since: Int) -> Bool {
  seq > mark.seq || since > mark.brief
}
