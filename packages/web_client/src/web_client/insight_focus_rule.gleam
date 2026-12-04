//// What `<loom-insight-focus>` does, decided from where the server drew it.
////
//// The Insights page draws the element in two places: inside the confirmation
//// of "Mark all caught up", and inside a card that is open. The element reads
//// no attribute, so its place in the tree is the only thing that tells the two
//// apart. A dialog wins over a card, because the confirmation is the one that
//// asks a question.
////
//// The module imports neither Lustre nor the DOM binding, so the tests load it
//// under Node.

/// The selector of the confirmation the element may sit in.
pub const dialog_selector = "[role=\"dialog\"]"

/// The selector of the card the element may sit in.
pub const card_selector = "article"

/// The button the focus moves to inside the confirmation: the one that
/// changes nothing, so a key pressed by habit does not mark anything.
pub const cancel_selector = ".insights-confirm-no"

/// The button the focus returns to when the confirmation leaves.
pub const return_selector = ".insights-markall"

/// What the element does where it was drawn.
pub type Purpose(node) {
  /// Move the focus into this confirmation, and back when it leaves.
  Confirming(dialog: node)

  /// Bring this opened card into view once.
  Showing(card: node)

  /// The element is in neither place, so it does nothing.
  Idle
}

/// The purpose of an element, from the dialog and the card around it.
///
/// ## Examples
///
/// ```gleam
/// assert insight_focus_rule.purpose(Error(Nil), Ok("card"))
///   == insight_focus_rule.Showing("card")
/// ```
///
/// ```gleam
/// assert insight_focus_rule.purpose(Error(Nil), Error(Nil))
///   == insight_focus_rule.Idle
/// ```
pub fn purpose(
  dialog: Result(node, Nil),
  card: Result(node, Nil),
) -> Purpose(node) {
  case dialog, card {
    Ok(found), _ -> Confirming(found)
    Error(Nil), Ok(found) -> Showing(found)
    Error(Nil), Error(Nil) -> Idle
  }
}
