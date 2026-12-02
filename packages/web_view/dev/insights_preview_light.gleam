//// Prints the Insights preview in the light theme, as one HTML page. The theme is
//// set on the root element, where the stylesheet reads it, so there is one page
//// for each theme (see `insights_preview`).

import gleam/io
import insights_preview

/// Prints the page.
pub fn main() -> Nil {
  io.println(insights_preview.page(insights_preview.Light))
}
