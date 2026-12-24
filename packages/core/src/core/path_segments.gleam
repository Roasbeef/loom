//// Splitting a path the way the operating system does: at every slash byte.
////
//// `string.split` is the obvious tool and the wrong one for a path that is
//// about to be judged. On Erlang it matches grapheme clusters, and a slash
//// followed by a combining mark is one cluster, so `/w/../\u{301}x` comes back
//// with a segment that is not equal to `..`. A check for `..` passes, and the
//// kernel, which reads bytes, walks to the parent anyway (issue #1302). Every
//// containment check splits its path here, so that what is judged is what will
//// be opened.
////
//// The split runs over codepoints. A slash is one byte in UTF-8 and that byte
//// is never part of another character, so splitting at the codepoint and at the
//// byte give the same segments, and the codepoint form keeps this total and
//// free of any target's own functions.

import gleam/list
import gleam/string

/// The path's segments, split at every slash. As with a text split, a leading
/// or trailing slash gives an empty first or last segment, and joining the
/// result with `/` gives the path back.
///
/// ## Examples
///
/// ```gleam
/// assert path_segments.split("/w/../x") == ["", "w", "..", "x"]
/// assert path_segments.split("/w/../\u{301}x") == ["", "w", "..", "\u{301}x"]
/// ```
pub fn split(path: String) -> List(String) {
  let slash = string.utf_codepoint(0x2f)

  // Codepoints are gathered newest first and each segment is closed at a
  // slash, so both the segment and the list of them are reversed once.
  let #(last, closed) =
    string.to_utf_codepoints(path)
    |> list.fold(#([], []), fn(state, codepoint) {
      let #(open, closed) = state

      // A slash closes the open segment; anything else joins it.
      case Ok(codepoint) == slash {
        True -> #([], [segment(open), ..closed])
        False -> #([codepoint, ..open], closed)
      }
    })

  list.reverse([segment(last), ..closed])
}

/// The text of one segment, whose codepoints were gathered newest first.
fn segment(newest_first: List(UtfCodepoint)) -> String {
  string.from_utf_codepoints(list.reverse(newest_first))
}

/// Whether an absolute path holds a doubled slash. Its leading slash and one
/// trailing slash are not doubled.
///
/// ## Examples
///
/// ```gleam
/// assert path_segments.has_empty_segment("/srv//loom")
/// assert !path_segments.has_empty_segment("/srv/loom/")
/// ```
pub fn has_empty_segment(path: String) -> Bool {
  // The first and last segments are the text before the leading slash and
  // after the last one, which are empty in any plain directory path.
  split(path)
  |> list.drop(1)
  |> list.reverse
  |> list.drop(1)
  |> list.contains("")
}
