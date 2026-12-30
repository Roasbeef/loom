//// The one set of state marks the pages draw, so that a state has one shape
//// wherever it appears: an amber diamond needs the owner, a hollow ring waits
//// to be read, an arc is working, a red square failed and a grey check ended.
////
//// A mark is a shape before it is a colour, so two states never differ by
//// colour alone, and each carries its word for a reader that cannot see it.

import lustre/attribute
import lustre/element.{type Element}
import lustre/element/html

/// The state a mark stands for.
pub type Mark {
  /// Something waits for the owner's word.
  Needs

  /// Finished work waits to be read.
  Review

  /// Work is running.
  Working

  /// The work failed.
  Failed

  /// The work is over.
  Ended

  /// Nothing waits and nothing runs.
  Quiet
}

/// The mark.
///
/// ## Examples
///
/// ```gleam
/// // mark.view(mark.Needs)
/// ```
pub fn view(mark: Mark) -> Element(message) {
  // Each state has its own class and its own word.
  let #(class, words) = case mark {
    Needs -> #("mark-needs", "Needs you")
    Review -> #("mark-review", "Ready for review")
    Working -> #("mark-working", "Working")
    Failed -> #("mark-failed", "Failed")
    Ended -> #("mark-ended", "Ended")
    Quiet -> #("mark-quiet", "Quiet")
  }

  html.span(
    [
      attribute.class("mark " <> class),
      attribute.role("img"),
      attribute.aria_label(words),
    ],
    [],
  )
}
