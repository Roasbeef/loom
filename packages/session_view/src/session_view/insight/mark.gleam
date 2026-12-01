//// A reader's place in a session: the one thing "new" is measured against.
////
//// A mark is a store sequence for one reader and one session. The cards ask
//// one question of it, "is this card's position above the mark", and they ask
//// it only through `covers`. A later rule that ties a mark to one lineage, so
//// that it never hides cards nobody sent after the reader returns to an older
//// branch, changes this type and this function. A rule that makes a card new
//// by more than its position, such as a brief number, also changes `Mark`, adds
//// a second question here, and changes the one function that asks it for a
//// line (`card.line_age`). This module does not design either rule, and it
//// never moves a mark: only a reader's press does, and that is the daemon's.

/// A reader's stored mark.
pub type Mark {
  Mark(
    /// The store sequence the reader caught up to.
    seq: Int,
  )
}

/// Whether a mark is at or above a card's position, so the card is not new.
///
/// ## Examples
///
/// ```gleam
/// assert mark.covers(mark.Mark(5), 5)
/// ```
///
/// ```gleam
/// assert !mark.covers(mark.Mark(5), 6)
/// ```
pub fn covers(mark: Mark, seq: Int) -> Bool {
  seq <= mark.seq
}
