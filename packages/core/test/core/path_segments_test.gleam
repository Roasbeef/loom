//// Paths are split where the kernel splits them. The property is that the
//// split agrees with a byte split, and the examples are the spellings a text
//// split gets wrong.

import core/path_segments
import gleam/list
import gleam/string

pub fn a_plain_path_splits_as_text_does_test() {
  list.each(["", "/", "//", "a", "/a/b", "a/b/", "/a//b/./.."], fn(path) {
    assert path_segments.split(path) == string.split(path, on: "/") as path
  })
}

// The combining acute joins the slash before it into one grapheme cluster,
// which is what hides the segment in front of it from a text split.
pub fn a_combining_mark_does_not_hide_the_slash_before_it_test() {
  assert path_segments.split("/w/../\u{301}x") == ["", "w", "..", "\u{301}x"]
  assert path_segments.split("/\u{301}/\u{200d}") == ["", "\u{301}", "\u{200d}"]
}

pub fn joining_the_segments_gives_the_path_back_test() {
  list.each(["/w/../\u{301}x", "//\u{301}", "é/日本/", ""], fn(path) {
    assert string.join(path_segments.split(path), with: "/") == path as path
  })
}

pub fn a_doubled_slash_is_an_empty_segment_test() {
  assert path_segments.has_empty_segment("//")
  assert path_segments.has_empty_segment("/a//b")
  assert path_segments.has_empty_segment("/a//\u{301}b")
  assert !path_segments.has_empty_segment("/")
  assert !path_segments.has_empty_segment("/a/b/")
}
