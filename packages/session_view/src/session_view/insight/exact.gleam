//// Masking of exact secret values: the values the daemon holds, in the forms
//// they take inside a record.
////
//// The shape rules in `mask` find what a secret looks like. A value the daemon
//// holds, such as the result of a configured secret command or the key an
//// entry names, is known exactly, so it is removed wherever it appears, in the
//// shape it has in plain text, in a JSON string, in a URL and inside base64.
//// This module builds the matcher once from the values and applies it to a
//// text in one pass.
////
//// ## Flow
////
//// `build` → `forms` → `automaton` → `masked`
////
//// 1. `build` drops the values too short to match, counts them, and refuses
////    more than `values_most`.
//// 2. `forms` lists the byte strings each value takes: raw, JSON-escaped,
////    percent-encoded and base64 at each of the three alignments.
//// 3. `automaton` folds every form into one Aho-Corasick automaton over bytes,
////    which finds the longest form ending at each byte of a text in one pass,
////    however many forms there are.
//// 4. `masked` joins the found stretches that overlap, so a value inside
////    another or two that overlap leave no part of either, and replaces each
////    joined stretch by one marker.
////
//// ## What the matcher never holds in the open
////
//// `Exact` keeps the automaton inside a closure, so printing it or putting it
//// in an error shows a function and never a value, and it offers no function
//// that returns a value or a form. The only numbers it reports are counts.
////
//// ## What it does not match
////
//// A value shorter than eight bytes, or one repeated character, is counted and
//// not matched, because it would match ordinary text. A value split across
//// lines, or only part of a longer secret, is not matched. Forms that are not
//// listed are not matched: shell escaping, hexadecimal, HTML entities, a JSON
//// string that writes non-ASCII as `\u` escapes, and a percent-encoding that
//// leaves `!'()*` bare. At a base64 boundary the one or two characters that
//// depend on bytes outside the value are not removed. A value that contains
//// the marker text can be rebuilt from the marker and its neighbours, and is
//// not protected against that.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/order
import gleam/set
import gleam/string

/// The most distinct values one matcher holds.
pub const values_most = 128

/// The fewest bytes a value may have to be matched.
pub const shortest_bytes = 8

/// A matcher for a set of values. It holds no function that returns a value.
pub opaque type Exact {
  Exact(
    /// The stretches of a text that hold a form, as byte offsets from the start
    /// and the end (exclusive), in the order their ends occur.
    scan: fn(BitArray) -> List(#(Int, Int)),
    /// How many values were not matched for being too short or one repeated
    /// character.
    skipped: Int,
    /// How many values are matched.
    held: Int,
  )
}

/// Why a matcher was not built.
pub type Refusal {
  /// More than `values_most` distinct values were given. The caller sends
  /// nothing rather than send with some values unmasked.
  TooManyValues(count: Int)
}

/// Builds a matcher for the distinct values in `values`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = exact.build(["correct horse battery"])
/// assert exact.masked(found, "a correct horse battery b", "[x]") == "a [x] b"
/// ```
pub fn build(values: List(String)) -> Result(Exact, Refusal) {
  let distinct = set.from_list(values) |> set.to_list

  // More values than the bound are refused whole.
  case list.length(distinct) > values_most {
    True -> Error(TooManyValues(list.length(distinct)))
    False -> {
      let usable = list.filter(distinct, matchable)

      Ok(Exact(
        scan: automaton(list.flat_map(usable, forms)),
        skipped: list.length(distinct) - list.length(usable),
        held: list.length(usable),
      ))
    }
  }
}

/// How many values were counted and not matched.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = exact.build(["short", "a value long enough"])
/// assert exact.skipped(found) == 1
/// ```
pub fn skipped(found: Exact) -> Int {
  found.skipped
}

/// How many values are matched.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = exact.build(["short", "a value long enough"])
/// assert exact.held(found) == 1
/// ```
pub fn held(found: Exact) -> Int {
  found.held
}

/// A text with every stretch that holds a form of a value replaced by
/// `marker`. A text with no match is returned as it is.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = exact.build(["correct horse battery"])
/// assert exact.masked(found, "nothing here", "[x]") == "nothing here"
/// ```
pub fn masked(found: Exact, text: String, marker: String) -> String {
  let bits = bit_array.from_string(text)

  // A text with no match is the same text, so nothing is rebuilt.
  case found.scan(bits) {
    [] -> text
    stretches -> joined(bits, merge(stretches), marker)
  }
}

/// Whether a value is long enough and varied enough to match.
fn matchable(value: String) -> Bool {
  let points = string.to_utf_codepoints(value)

  bit_array.byte_size(bit_array.from_string(value)) >= shortest_bytes
  && list.length(list.unique(points)) > 1
}

// ---------------------------------------------------------------------------
// Forms
// ---------------------------------------------------------------------------

// How a slash is written in a JSON string: some encoders write it `\/`.
type Slash {
  EscapedSlash
  PlainSlash
}

// The case of the hexadecimal digits of a percent escape.
type HexCase {
  UpperHex
  LowerHex
}

// How a space is written in a URL.
type SpaceWord {
  PercentSpace
  PlusSpace
}

// The two alphabets of base64.
type Alphabet {
  Standard
  UrlSafe
}

/// The distinct byte strings a value takes, as bytes. The caller never sees
/// them: the automaton is built from them inside this module.
fn forms(value: String) -> List(BitArray) {
  let bytes = bit_array.from_string(value)
  let raw = [value]
  let escaped = [json_form(value, PlainSlash), json_form(value, EscapedSlash)]
  let percent =
    list.flat_map([UpperHex, LowerHex], fn(digits) {
      [
        percent_form(bytes, digits, PercentSpace),
        percent_form(bytes, digits, PlusSpace),
      ]
    })
  let wrapped =
    list.flat_map([0, 1, 2], fn(before) {
      list.flat_map([Standard, UrlSafe], fn(alphabet) {
        base64_forms(bytes, before, alphabet)
      })
    })

  list.flatten([raw, escaped, percent, wrapped])
  |> list.unique
  |> list.map(bit_array.from_string)
}

/// The value as a JSON encoder writes it inside a string, without the quotes.
fn json_form(value: String, slash: Slash) -> String {
  string.to_utf_codepoints(value)
  |> list.map(fn(point) {
    let n = string.utf_codepoint_to_int(point)

    case n {
      0x22 -> "\\\""
      0x5C -> "\\\\"
      0x2F -> escaped_slash(slash)
      0x08 -> "\\b"
      0x0C -> "\\f"
      0x0A -> "\\n"
      0x0D -> "\\r"
      0x09 -> "\\t"
      _ if n < 0x20 ->
        "\\u"
        <> string.pad_start(
          string.lowercase(int.to_base16(n)),
          to: 4,
          with: "0",
        )
      _ -> string.from_utf_codepoints([point])
    }
  })
  |> string.concat
}

/// A slash as one of the two encoders writes it.
fn escaped_slash(slash: Slash) -> String {
  case slash {
    EscapedSlash -> "\\/"
    PlainSlash -> "/"
  }
}

/// The value percent-encoded byte by byte, keeping letters, digits and
/// `-._~`.
fn percent_form(bytes: BitArray, digits: HexCase, space: SpaceWord) -> String {
  to_bytes(bytes)
  |> list.map(fn(n) {
    case n {
      0x20 -> space_word(space)
      _ if n >= 0x30 && n <= 0x39 -> byte_text(n)
      _ if n >= 0x41 && n <= 0x5A -> byte_text(n)
      _ if n >= 0x61 && n <= 0x7A -> byte_text(n)
      0x2D | 0x2E | 0x5F | 0x7E -> byte_text(n)
      _ -> "%" <> hex_pair(n, digits)
    }
  })
  |> string.concat
}

/// A space as a URL writes it.
fn space_word(space: SpaceWord) -> String {
  case space {
    PercentSpace -> "%20"
    PlusSpace -> "+"
  }
}

/// A byte below 0x80 as text.
fn byte_text(n: Int) -> String {
  case string.utf_codepoint(n) {
    Ok(point) -> string.from_utf_codepoints([point])
    Error(Nil) -> ""
  }
}

/// A byte as two hexadecimal digits.
fn hex_pair(n: Int, digits: HexCase) -> String {
  let pair = string.pad_start(int.to_base16(n), to: 2, with: "0")

  case digits {
    UpperHex -> pair
    LowerHex -> string.lowercase(pair)
  }
}

/// The value's bytes as a list.
fn to_bytes(bytes: BitArray) -> List(Int) {
  collect_bytes(bytes, [])
}

/// Reads a byte string one byte at a time, newest first, then turns it around.
fn collect_bytes(bytes: BitArray, found: List(Int)) -> List(Int) {
  case bytes {
    <<byte, rest:bytes>> -> collect_bytes(rest, [byte, ..found])
    _ -> list.reverse(found)
  }
}

/// The forms the value takes inside base64 text after `before` bytes of other
/// content (0, 1 or 2, which is the three alignments of a group of three).
///
/// Only the characters that are fixed by the value's own bytes are kept. The
/// first group is partly the bytes before the value, and the last is partly
/// the bytes after it, so the characters that depend on them are left out. A
/// value at the end of the encoded text also has its last, partial group, with
/// and without the `=` padding, and those two longer forms are added, so the
/// last characters are removed when the text ends there.
fn base64_forms(
  value: BitArray,
  before: Int,
  alphabet: Alphabet,
) -> List(String) {
  let zeros = before * 8
  let lead = bit_array.concat([<<0:size(zeros)>>, value])
  let total = bit_array.byte_size(lead)
  let text = case alphabet {
    Standard -> bit_array.base64_encode(lead, False)
    UrlSafe -> bit_array.base64_url_encode(lead, False)
  }
  let start = case before {
    0 -> 0
    1 -> 2
    _ -> 3
  }
  let partial = total % 3
  let fixed_end = total / 3 * 4 + partial
  let length = string.length(text)
  let slice = fn(from, to) { string.slice(text, from, to - from) }
  let padding = case partial {
    1 -> "=="
    2 -> "="
    _ -> ""
  }

  [
    slice(start, fixed_end),
    slice(start, length),
    slice(start, length) <> padding,
  ]
}

// ---------------------------------------------------------------------------
// The automaton
// ---------------------------------------------------------------------------

// The trie and its links, built once from every form.
type Trie {
  Trie(
    /// The next state for a state and a byte, keyed by `state * 256 + byte`.
    next: Dict(Int, Int),
    /// The children of a state, to walk the trie breadth first.
    children: Dict(Int, List(#(Int, Int))),
    /// The length of the form that ends at a state, when one does.
    ends: Dict(Int, Int),
    /// How many states exist.
    states: Int,
  )
}

/// Builds the automaton over `patterns` and returns a function that finds, for
/// a text, the stretch of the longest form that ends at each byte.
fn automaton(patterns: List(BitArray)) -> fn(BitArray) -> List(#(Int, Int)) {
  case patterns {
    [] -> fn(_) { [] }
    _ -> {
      let trie = list.fold(patterns, empty_trie(), insert)
      let #(fail, longest) = link(trie)

      fn(text) { scan_text(text, trie.next, fail, longest, 0, 0, []) }
    }
  }
}

/// A trie with only its root.
fn empty_trie() -> Trie {
  Trie(dict.new(), dict.new(), dict.new(), 1)
}

/// Adds one pattern.
fn insert(trie: Trie, pattern: BitArray) -> Trie {
  descend(trie, 0, pattern, 0)
}

/// Follows or makes the path of a pattern, and marks where it ends.
fn descend(trie: Trie, state: Int, rest: BitArray, length: Int) -> Trie {
  case rest {
    <<byte, more:bytes>> ->
      case dict.get(trie.next, state * 256 + byte) {
        Ok(child) -> descend(trie, child, more, length + 1)
        Error(Nil) -> {
          let child = trie.states
          let siblings = case dict.get(trie.children, state) {
            Ok(found) -> found
            Error(Nil) -> []
          }
          let grown =
            Trie(
              next: dict.insert(trie.next, state * 256 + byte, child),
              children: dict.insert(trie.children, state, [
                #(byte, child),
                ..siblings
              ]),
              ends: trie.ends,
              states: trie.states + 1,
            )

          descend(grown, child, more, length + 1)
        }
      }
    _ -> Trie(..trie, ends: dict.insert(trie.ends, state, length))
  }
}

/// The failure link of every state, and the length of the longest form that is
/// a suffix of the path to it. A state's link is the longest proper suffix of
/// its path that is also a path in the trie, found breadth first.
fn link(trie: Trie) -> #(Dict(Int, Int), Dict(Int, Int)) {
  let first = case dict.get(trie.children, 0) {
    Ok(found) -> found
    Error(Nil) -> []
  }
  let fail =
    list.fold(first, dict.new(), fn(table, c) { dict.insert(table, c.1, 0) })
  let longest =
    list.fold(first, dict.new(), fn(table, c) {
      dict.insert(table, c.1, own_length(trie, c.1))
    })

  breadth(trie, list.map(first, fn(c) { c.1 }), [], fail, longest)
}

/// The length of the form that ends exactly at a state, or zero.
fn own_length(trie: Trie, state: Int) -> Int {
  case dict.get(trie.ends, state) {
    Ok(found) -> found
    Error(Nil) -> 0
  }
}

/// Visits the states a level at a time. `now` is the level being read and
/// `later` collects the next.
fn breadth(
  trie: Trie,
  now: List(Int),
  later: List(Int),
  fail: Dict(Int, Int),
  longest: Dict(Int, Int),
) -> #(Dict(Int, Int), Dict(Int, Int)) {
  case now {
    [] ->
      case later {
        [] -> #(fail, longest)
        _ -> breadth(trie, later, [], fail, longest)
      }
    [state, ..others] -> {
      let kids = case dict.get(trie.children, state) {
        Ok(found) -> found
        Error(Nil) -> []
      }
      let #(fail, longest, later) =
        list.fold(kids, #(fail, longest, later), fn(acc, kid) {
          let #(byte, child) = kid
          let target = failure_of(trie, fail, state, byte)
          let inherited = case dict.get(longest, target) {
            Ok(found) -> found
            Error(Nil) -> 0
          }

          #(
            dict.insert(acc.0, child, target),
            dict.insert(
              acc.1,
              child,
              int.max(own_length(trie, child), inherited),
            ),
            [child, ..acc.2],
          )
        })

      breadth(trie, others, later, fail, longest)
    }
  }
}

/// The link of the child of `state` by `byte`: walk the links of `state` until
/// a state with a child by `byte` is found, or the root.
fn failure_of(trie: Trie, fail: Dict(Int, Int), state: Int, byte: Int) -> Int {
  case state {
    0 -> 0
    _ -> {
      let up = case dict.get(fail, state) {
        Ok(found) -> found
        Error(Nil) -> 0
      }

      follow(trie.next, fail, up, byte)
    }
  }
}

/// The state reached from `state` by `byte`, following links until one has a
/// child by `byte`, and the root if none does.
fn follow(
  next: Dict(Int, Int),
  fail: Dict(Int, Int),
  state: Int,
  byte: Int,
) -> Int {
  case dict.get(next, state * 256 + byte), state {
    Ok(found), _ -> found
    Error(Nil), 0 -> 0
    Error(Nil), _ ->
      case dict.get(fail, state) {
        Ok(up) -> follow(next, fail, up, byte)
        Error(Nil) -> 0
      }
  }
}

/// Reads a text byte by byte through the automaton and keeps, for each byte
/// where some form ends, the stretch of the longest such form. Every byte moves
/// the state at most once forward and as many times back as it went forward
/// before, so the work is linear in the text.
fn scan_text(
  text: BitArray,
  next: Dict(Int, Int),
  fail: Dict(Int, Int),
  longest: Dict(Int, Int),
  state: Int,
  at: Int,
  found: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  case text {
    <<byte, more:bytes>> -> {
      let now = follow(next, fail, state, byte)
      let size = case dict.get(longest, now) {
        Ok(found) -> found
        Error(Nil) -> 0
      }
      let found = case size > 0 {
        True -> [#(at + 1 - size, at + 1), ..found]
        False -> found
      }

      scan_text(more, next, fail, longest, now, at + 1, found)
    }
    _ -> list.reverse(found)
  }
}

// ---------------------------------------------------------------------------
// Replacing
// ---------------------------------------------------------------------------

/// Joins stretches that overlap into one, so what each covers is covered once.
/// The stretches come in the order their ends occur, and a later one can start
/// before an earlier one.
fn merge(stretches: List(#(Int, Int))) -> List(#(Int, Int)) {
  let ordered =
    list.sort(stretches, fn(a, b) {
      case int.compare(a.0, b.0) {
        order.Eq -> int.compare(a.1, b.1)
        other -> other
      }
    })

  case ordered {
    [] -> []
    [first, ..rest] -> {
      let #(done, open) =
        list.fold(rest, #([], first), fn(acc, stretch) {
          let #(done, open) = acc

          case stretch.0 < open.1 {
            True -> #(done, #(open.0, int.max(open.1, stretch.1)))
            False -> #([open, ..done], stretch)
          }
        })

      list.reverse([open, ..done])
    }
  }
}

/// The text with each merged stretch replaced by the marker.
fn joined(
  bits: BitArray,
  stretches: List(#(Int, Int)),
  marker: String,
) -> String {
  let #(parts, cursor) =
    list.fold(stretches, #([], 0), fn(acc, stretch) {
      let #(parts, cursor) = acc

      #(
        [<<marker:utf8>>, slice_of(bits, cursor, stretch.0), ..parts],
        stretch.1,
      )
    })
  let end = bit_array.byte_size(bits)
  let all = list.reverse([slice_of(bits, cursor, end), ..parts])

  // Matches start and end on character boundaries, because each form is whole
  // UTF-8 and begins with a lead byte, so the result is text.
  case bit_array.to_string(bit_array.concat(all)) {
    Ok(text) -> text
    Error(Nil) -> marker
  }
}

/// The bytes from `from` up to `to`.
fn slice_of(bits: BitArray, from: Int, to: Int) -> BitArray {
  case bit_array.slice(bits, from, to - from) {
    Ok(part) -> part
    Error(Nil) -> <<>>
  }
}
