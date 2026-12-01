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
//// 1. `build` refuses more than the bound on values and a value past its size,
////    then the distinct patterns past their total in bytes. It drops the values
////    that cannot match (too short, one repeated character, or only whitespace)
////    and counts them, and matches each other value as it is and without the
////    whitespace around it, a pattern shared by two values counting once.
//// 2. `forms` lists the byte strings each value takes: raw, JSON-escaped,
////    percent-encoded and base64 at each of the three alignments, up to 25 of
////    them (raw 1, JSON 2, percent 4, base64 18).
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
//// writes `/`, `+`, `=`, `:` or `@` bare, as a URL path or a query does (the
//// encoder here escapes every byte except letters, digits and `-._~`, so a
//// value written with those characters bare is not found in that form). At a
//// base64 boundary the characters that depend on bytes outside the value are
//// not removed. At the start they are the characters of the first group that
//// are partly the bytes before the value, and at the end the one character
//// that is partly the bytes after it. Each edge leaves at most four bits of the
//// value, eight in all, and never the whole of a character (a character holds
//// six bits, and every character that is wholly the value's is removed). A value that
//// contains the marker text can be rebuilt from the marker and its neighbours,
//// and is not protected against that.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/order
import gleam/set
import gleam/string
import session_view/insight

/// The most distinct values one matcher holds.
pub const values_most = 128

/// The most bytes one value may have. A value is a key, a token or a password,
/// and none is near this long. The bound is what keeps the automaton small: a
/// value of this size takes about 40 times its bytes in forms.
pub const value_bytes_most = 4096

/// The most bytes all the distinct patterns may have together. A pattern is what
/// a value is matched as: a value with whitespace around it is two, without the
/// whitespace and as it is, and a value and the same value with a newline share
/// the trimmed one, which counts once. A `[secrets]` command's output loses one
/// trailing newline before it gets here, so its value is one pattern unless two
/// newlines or other whitespace remain, and the value of an environment variable
/// is read as it is. A value that is not matched has no pattern. The
/// automaton holds about 40 times as many bytes as the patterns (see `forms`),
/// so this is what bounds the time and the memory of `build`, whatever the number
/// of values. Measured again once the patterns were counted, with random values
/// at the limit on Erlang, one scheduler: 128 values of 63 bytes with a space on
/// each side, 128 of 128 bytes and 4 of 4,096 each build in 0.20 to 0.26 s and
/// leave at most 39 MiB of heap in the building process (heap held when the
/// build returned, which includes garbage). Earlier measurements, not repeated:
/// 0.6 to 0.75 s and about 64 MiB on Node; 128 values of 64 bytes took 0.1 s and
/// 18 MiB; 32 KiB took 1.2 s and 111 MiB, and with no total bound 128 values of
/// 4 KiB would have been about 1.8 GB, which is why the total is bounded.
pub const total_bytes_most = 16_384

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
  )
}

/// Why a matcher was not built. Each carries a number and never a value. The
/// caller sends nothing rather than send with some values unmasked.
pub type Refusal {
  /// More than `values_most` distinct values were given.
  TooManyValues(count: Int)

  /// One value had more than `value_bytes_most` bytes.
  ValueTooLong(bytes: Int)

  /// The distinct values together, or the patterns they are matched as (a value
  /// with whitespace around it is two), had more than `total_bytes_most` bytes.
  ValuesTooLong(bytes: Int)
}

/// Builds a matcher for the distinct values in `values`. A value is matched as
/// it is, and also without the whitespace around it when that differs (see
/// `candidates` for why both). A value that is only whitespace is not matched.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(found) = exact.build(["correct horse battery"])
/// assert exact.masked(found, "a correct horse battery b", "[x]") == "a [x] b"
/// ```
pub fn build(values: List(String)) -> Result(Exact, Refusal) {
  let distinct = set.from_list(values) |> set.to_list
  let longest =
    list.fold(distinct, 0, fn(most, one) { int.max(most, insight.bytes(one)) })

  // A count or a value past its bound is refused whole, before any value is
  // read for its patterns, and the refusal says how big it was and never what it
  // held. Both checks read only the number of values and the byte size of each,
  // so what runs before them is one pass over the input.
  case list.length(distinct) > values_most, longest > value_bytes_most {
    True, _ -> Error(TooManyValues(list.length(distinct)))
    _, True -> Error(ValueTooLong(longest))
    False, False -> matching(distinct)
  }
}

/// The matcher for values already held to their count and size. At most 128
/// values of at most 4,096 bytes are read here, each in time and memory linear in
/// its bytes, whatever their total. The automaton is built from the distinct
/// patterns, and the total of their bytes is checked before any form is written
/// or any automaton is built. It is the only total there is, so `ValuesTooLong`
/// always carries the bytes of the distinct patterns: a value and the same value
/// with a newline share the trimmed pattern and it counts once, and a value that
/// is not matched has no pattern and counts nothing.
fn matching(distinct: List(String)) -> Result(Exact, Refusal) {
  let found = list.map(distinct, candidates)
  let patterns = list.unique(list.flatten(found))
  let size = int.sum(list.map(patterns, insight.bytes))

  // A total over the bound is refused whole, with its size and never a value.
  // `skipped` counts the values none of whose patterns can be matched.
  case size > total_bytes_most {
    True -> Error(ValuesTooLong(size))
    False ->
      Ok(Exact(
        scan: automaton(list.flat_map(patterns, forms)),
        skipped: list.count(found, fn(patterns) { patterns == [] }),
      ))
  }
}

/// What a value is matched as: the value without the whitespace around it, and
/// the value as it is when that is different, each only if it is long and varied
/// enough to match. A value of seven letters and a newline is matched as the
/// seven letters only when the newline makes it eight, which the untrimmed form
/// does. A value of only whitespace has no pattern: it would match the ordinary
/// whitespace of any text.
///
/// Both patterns stay when a value has whitespace around it. A `[secrets]`
/// command's output loses one trailing newline (`client/secrets`), so a value
/// still has whitespace around it only when the command printed two newlines or
/// a space, or the value is an environment variable's that has it. There are
/// three reasons the untrimmed pattern stays. The first two are tested in
/// `insight_exact_test` and the third in `insight_exact_limits_test`:
///
/// - Whitespace at the start. In base64 a space before `abcdefghij` shares the
///   second character with the `a`: ` abcdefghij` is `IGFiY2RlZmdoaWo`, and the
///   `G` is two bits of the space and four of the `a`. The trimmed pattern leaves
///   `IG` (`a_space_before_a_value_is_removed_with_the_untrimmed_pattern_test`).
/// - A space at the end, with text after it. `abcdefghij xyz` is
///   `YWJjZGVmZ2hpaiB4eXo`, and the `i` is two bits of the `j` and four of the
///   space. The trimmed pattern leaves `iB4eXo`, the untrimmed one `B4eXo`
///   (`a_space_after_a_value_is_removed_with_the_untrimmed_pattern_test`).
/// - A value that is too short without its whitespace has no trimmed pattern at
///   all, and is matched only as it is.
///
/// A newline at the end is different: its four high bits are zero, like base64
/// padding, so the trimmed value's end form (`...pag`) already removes the `g`
/// that comes before it (`a_newline_has_zero_high_bits_so_the_trimmed_end_form_removes_the_g_too_test`).
/// What the untrimmed pattern adds there is the `o` of `...pago` and the `=` of
/// `...ago=` at the end of a text, which come from the newline and the padding and
/// are not more of the value's own text
/// (`a_value_with_a_newline_loses_its_whole_base64_at_the_end_of_a_text_test`).
fn candidates(value: String) -> List(String) {
  let trimmed = string.trim(value)

  // A value of only whitespace has no pattern, and any other is matched as the
  // patterns that are long and varied enough.
  case trimmed == "" {
    True -> []
    False -> list.unique([trimmed, value]) |> list.filter(matchable)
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

/// Whether a value is long enough and varied enough to match: at least
/// `shortest_bytes` bytes and not one character repeated. Varied is read in one
/// pass, as a codepoint that differs from the first, because counting the
/// distinct codepoints of a value of 4,096 bytes is quadratic and a total check
/// that runs after this one must not wait on it.
fn matchable(value: String) -> Bool {
  bit_array.byte_size(bit_array.from_string(value)) >= shortest_bytes
  && case string.to_utf_codepoints(value) {
    [first, ..rest] -> list.any(rest, fn(point) { point != first })
    [] -> False
  }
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

    // A quote, a backslash, the controls and the slash have escapes. Any other
    // character is written as it is.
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
  // One encoder writes `\/` and the other leaves the slash alone.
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
    // A space is the one byte with two spellings. Letters, digits and four
    // marks stay as they are, and every other byte is a percent and two digits.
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
  // A URL path writes `%20` and a form writes `+`.
  case space {
    PercentSpace -> "%20"
    PlusSpace -> "+"
  }
}

/// A byte below 0x80 as text.
fn byte_text(n: Int) -> String {
  // Every byte passed here is below 0x80, so it is a character.
  case string.utf_codepoint(n) {
    Ok(point) -> string.from_utf_codepoints([point])
    Error(Nil) -> ""
  }
}

/// A byte as two hexadecimal digits.
fn hex_pair(n: Int, digits: HexCase) -> String {
  let pair = string.pad_start(int.to_base16(n), to: 2, with: "0")

  // Both cases are in use.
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
  // A byte at a time until the string is empty.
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

  // The value is encoded after `before` bytes, which put it at an offset in its
  // first group of three.
  let text = encoded(lead, alphabet)
  let length = string.length(text)

  // The first character the value alone fixes: with one byte before it the
  // first group holds two characters that depend on that byte, and with two
  // bytes before it, three.
  let start = case before {
    0 -> 0
    1 -> 2
    _ -> 3
  }

  // After the whole groups, a last group of one byte fixes one character and a
  // last group of two bytes fixes two.
  let partial = total % 3
  let fixed_end = total / 3 * 4 + partial

  [
    string.slice(text, start, fixed_end - start),
    string.slice(text, start, length - start),
    string.slice(text, start, length - start) <> padding_of(partial),
  ]
}

/// The bytes as unpadded base64 in one of the two alphabets.
fn encoded(bytes: BitArray, alphabet: Alphabet) -> String {
  // The two alphabets differ in the last two characters.
  case alphabet {
    Standard -> bit_array.base64_encode(bytes, False)
    UrlSafe -> bit_array.base64_url_encode(bytes, False)
  }
}

/// The `=` that pads a last group of this many bytes.
fn padding_of(partial: Int) -> String {
  // A group of one byte is padded by two and a group of two bytes by one.
  case partial {
    1 -> "=="
    2 -> "="
    _ -> ""
  }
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
  // With no form there is nothing to build and nothing is found.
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
  // At the end of the pattern the state it reached marks a form of this length.
  // Before that, each byte follows an existing edge or makes a new state.
  case rest {
    <<byte, more:bytes>> -> {
      let edge = state * 256 + byte

      // An existing edge is followed, and a missing one is made.
      case dict.get(trie.next, edge) {
        Ok(child) -> descend(trie, child, more, length + 1)
        Error(Nil) ->
          descend(grown(trie, state, byte), trie.states, more, length + 1)
      }
    }

    _ -> Trie(..trie, ends: dict.insert(trie.ends, state, length))
  }
}

/// The trie with a new state, the next number, as the child of `state` by
/// `byte`.
fn grown(trie: Trie, state: Int, byte: Int) -> Trie {
  let child = trie.states

  Trie(
    next: dict.insert(trie.next, state * 256 + byte, child),
    children: dict.insert(trie.children, state, [
      #(byte, child),
      ..children_of(trie, state)
    ]),
    ends: trie.ends,
    states: trie.states + 1,
  )
}

/// The children of a state, or none.
fn children_of(trie: Trie, state: Int) -> List(#(Int, Int)) {
  // A state that was never given a child has no entry.
  case dict.get(trie.children, state) {
    Ok(found) -> found
    Error(Nil) -> []
  }
}

/// The failure link of every state, and the length of the longest form that is
/// a suffix of the path to it. A state's link is the longest proper suffix of
/// its path that is also a path in the trie, found breadth first.
fn link(trie: Trie) -> #(Dict(Int, Int), Dict(Int, Int)) {
  let first = children_of(trie, 0)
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
  // Most states are the end of no form.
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
  // The walk ends when a level is read and the next level is empty. A level
  // that is read gives the states of the next.
  case now, later {
    [], [] -> #(fail, longest)
    [], _ -> breadth(trie, later, [], fail, longest)
    [state, ..others], _ -> {
      let #(fail, longest, later) =
        list.fold(
          children_of(trie, state),
          #(fail, longest, later),
          fn(acc, kid) { linked(trie, state, kid, acc) },
        )

      breadth(trie, others, later, fail, longest)
    }
  }
}

/// Gives one child of `state` its failure link and its longest form.
fn linked(
  trie: Trie,
  state: Int,
  kid: #(Int, Int),
  acc: #(Dict(Int, Int), Dict(Int, Int), List(Int)),
) -> #(Dict(Int, Int), Dict(Int, Int), List(Int)) {
  let #(byte, child) = kid
  let target = failure_of(trie, acc.0, state, byte)
  let inherited = longest_at(acc.1, target)

  #(
    dict.insert(acc.0, child, target),
    dict.insert(acc.1, child, int.max(own_length(trie, child), inherited)),
    [child, ..acc.2],
  )
}

/// The length of the longest form that is a suffix of the path to a state.
fn longest_at(longest: Dict(Int, Int), state: Int) -> Int {
  // A state with no entry has no form as a suffix.
  case dict.get(longest, state) {
    Ok(found) -> found
    Error(Nil) -> 0
  }
}

/// The link of the child of `state` by `byte`: walk the links of `state` until
/// a state with a child by `byte` is found, or the root.
fn failure_of(trie: Trie, fail: Dict(Int, Int), state: Int, byte: Int) -> Int {
  // A child of the root links back to the root. Any other child starts from the
  // link of its parent.
  case state {
    0 -> 0
    _ -> follow(trie.next, fail, link_of(fail, state), byte)
  }
}

/// The failure link of a state, or the root.
fn link_of(fail: Dict(Int, Int), state: Int) -> Int {
  // The children of the root are given links first, so none is missing.
  case dict.get(fail, state) {
    Ok(found) -> found
    Error(Nil) -> 0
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
  // A child by this byte is the next state. With none, the walk goes back along
  // the links, and at the root it stays.
  case dict.get(next, state * 256 + byte), state {
    Ok(found), _ -> found
    Error(Nil), 0 -> 0
    Error(Nil), _ -> follow(next, fail, link_of(fail, state), byte)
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
  // At the end of the text the stretches found are in the order they ended.
  case text {
    <<byte, more:bytes>> -> {
      let now = follow(next, fail, state, byte)
      let size = longest_at(longest, now)

      // A form ends here when the longest one that is a suffix has a length.
      let stretch = case size > 0 {
        True -> [#(at + 1 - size, at + 1), ..found]
        False -> found
      }

      scan_text(more, next, fail, longest, now, at + 1, stretch)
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
      // Earlier starts come first, and of two that start together the shorter.
      case int.compare(a.0, b.0) {
        order.Eq -> int.compare(a.1, b.1)
        other -> other
      }
    })

  // With nothing found there is nothing to join. Otherwise each stretch either
  // reaches into the open one, which grows, or starts a new one.
  case ordered {
    [] -> []
    [first, ..rest] -> {
      let #(done, open) = list.fold(rest, #([], first), join_one)

      list.reverse([open, ..done])
    }
  }
}

/// Adds one stretch to the open one, or closes the open one and starts a new
/// one.
fn join_one(
  acc: #(List(#(Int, Int)), #(Int, Int)),
  stretch: #(Int, Int),
) -> #(List(#(Int, Int)), #(Int, Int)) {
  let #(done, open) = acc

  // A stretch that starts before the open one ends overlaps it.
  case stretch.0 < open.1 {
    True -> #(done, #(open.0, int.max(open.1, stretch.1)))
    False -> #([open, ..done], stretch)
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
  // The bounds come from the scan, so they are inside the text.
  case bit_array.slice(bits, from, to - from) {
    Ok(part) -> part
    Error(Nil) -> <<>>
  }
}
