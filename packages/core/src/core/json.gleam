//// A pattern-matchable JSON value type with a total parser and serializer.
////
//// `core` depends on nothing but the standard library, and the `Json` type
//// named by the frozen interface contracts must be inspectable by pure
//// code, so this module defines its own `JsonValue` ADT rather than using
//// an opaque builder type. The parser is a total decoder: any input that is
//// not a single well-formed JSON document yields `Error(CorruptionReport)`,
//// never a crash.
////
//// Notes on fidelity:
////
//// - Numbers without a fraction or exponent parse as `Int` (arbitrary
////   precision); numbers with either parse as `Float`. A float literal
////   whose magnitude exceeds the IEEE 754 double range is reported as
////   corruption rather than rounded to infinity, which the BEAM cannot
////   represent.
//// - Object fields keep their textual order. A duplicated key within one
////   object is corruption: decoders disagree on duplicate-key precedence
////   (first- versus last-occurrence wins), so at a durability boundary a
////   document carrying duplicates has no single meaning — the parser
////   rejects it rather than picking one. Data this module serialized
////   never contains duplicates, so nothing well-formed is lost.
//// - Containers (objects and arrays) may nest at most `max_depth` levels
////   deep. Deeper input — cheap to fabricate adversarially, one `[` per
////   level — is a corruption report, never a runaway recursion that
////   exhausts the parsing process's stack or heap.
//// - `parse_bounded` also bounds how many values a document holds. Every
////   object, array, string, number, boolean and null is one value; an
////   object's keys are names, not values. The count is spent as each value
////   begins, so a document past its bound is refused at the first value
////   over it, before the rest of the tree is built. `count_values` counts a
////   built value the same way, for a sender that checks its own document
////   against the bound a receiver will apply.
//// - Strings must be valid JSON: unescaped control characters are
////   rejected, `\uXXXX` escapes are decoded including surrogate pairs, and
////   lone surrogates are rejected.
////
//// ## Flow
////
//// Main parsing and serialization operations:
//// - `parse`: decodes JSON text into a typed `JsonValue`; `parse_string_body`
////   walks escaped strings as one self-recursive loop, `parse_unicode_escape`
////   decodes a `\u` escape for it, and `decode_string_run` validates ordinary
////   runs.
//// - `parse_bounded`: the same parse, refusing a document of more values than
////   its bound; `parse_value` takes one value from the cursor's allowance.
//// - `count_values`: the number of values a built document holds.
//// - `to_string`: formats a `JsonValue` to compact JSON text
//// - `canonical`: normalises a `JsonValue` with recursively sorted object keys

import core/corruption.{type CorruptionReport}
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// The maximum container nesting depth `parse` accepts: objects and arrays
/// may nest at most this many levels deep. Generous for real durable
/// payloads (entries and register values nest a handful of levels); the
/// bound exists so hostile input is refused in-band instead of driving
/// the parser into unbounded recursion.
pub const max_depth = 256

/// The most digits one run of a number may hold. A number has up to three
/// runs, the integer part, the fraction and the exponent, and each is held to
/// this many. `parse_bounded` counts a number as one value however long it is,
/// and converting a run of digits costs time that grows faster than its
/// length, so hostile input of a single multi-megabyte number would otherwise
/// cost far more than the value bound pays for. 4,096 digits is about 13,600
/// bits, far past any integer a Loom document carries (the widest on the
/// untrusted wire is 2^256, 78 digits) and past the 17 significant digits and
/// three exponent digits of any double. A longer run is corruption.
pub const max_number_digits = 4096

/// A JSON document as plain data. Constructors carry no invariants beyond
/// their types except:
///
/// - `Object`: field order is meaningful and preserved; field names must
///   be unique — `parse` never produces duplicates (a duplicated key is
///   corruption), and a hand-built object with duplicated names
///   serializes to text that will not parse back. Readers that look
///   fields up take the first occurrence as the tiebreak for hand-built
///   values.
/// - `Object`/`Array`: containers nest at most `max_depth` levels; a
///   deeper value serializes to text that will not parse back.
/// - `Float`: always a finite IEEE 754 double (the BEAM has no NaN or
///   infinity), so serialization is always well-formed JSON.
pub type JsonValue {
  /// A JSON object as an ordered field list.
  Object(fields: List(#(String, JsonValue)))

  /// A JSON array.
  Array(items: List(JsonValue))

  /// A JSON string.
  String(value: String)

  /// A JSON number with no fraction or exponent part. Arbitrary precision in
  /// memory, but `parse` refuses a literal of more than `max_number_digits`
  /// digits, so `to_string` of an `Int` that wide writes text that will not
  /// read back.
  Int(value: Int)

  /// A JSON number with a fraction or exponent part. Always finite.
  Float(value: Float)

  /// A JSON boolean.
  Bool(value: Bool)

  /// The JSON null.
  Null
}

/// Parses a single JSON document. Total: every failure — malformed syntax,
/// trailing content, invalid escapes, lone surrogates, unrepresentable
/// numbers, duplicated object keys, containers nested past `max_depth` —
/// is a `CorruptionReport`, never a crash.
///
/// ## Examples
///
/// ```gleam
/// assert json.parse("[1, true, \"hi\"]")
///   == Ok(json.Array([json.Int(1), json.Bool(True), json.String("hi")]))
/// ```
///
/// ```gleam
/// let assert Error(_report) = json.parse("{\"open\": ")
/// ```
///
pub fn parse(text: String) -> Result(JsonValue, CorruptionReport) {
  let bytes = <<text:utf8>>

  // Every value begins with a byte no other value holds, so a document holds
  // at most as many values as it has bytes, and an allowance of one more than
  // its size is never spent, even by an empty document, which is refused as
  // having no value at all. The plain parse is the bounded one with a bound it
  // cannot reach, and the two share every line of the walk.
  parse_document(bytes, bit_array.byte_size(bytes) + 1)
}

/// Parses a single JSON document of at most `max_values` values, refusing any
/// other exactly as `parse` does. Each object, array, string, number, boolean
/// and null counts as one value, wherever it sits; an object's keys are names
/// and do not count. So `[]` holds one value, `{"a": [1, true]}` holds four,
/// and a bound below one refuses every document.
///
/// The count is enforced as the parse goes: a value is counted before any of
/// it is read, and the first value past the bound is a `CorruptionReport` at
/// its offset. A hostile document of many small values therefore costs the
/// parser no more than `max_values` values of work and allocation before it
/// is refused, never the whole tree it describes.
///
/// ## Examples
///
/// ```gleam
/// assert json.parse_bounded("[1, 2]", max_values: 3)
///   == Ok(json.Array([json.Int(1), json.Int(2)]))
/// ```
///
/// ```gleam
/// let assert Error(_report) = json.parse_bounded("[1, 2]", max_values: 2)
/// ```
///
pub fn parse_bounded(
  text: String,
  max_values max_values: Int,
) -> Result(JsonValue, CorruptionReport) {
  parse_document(<<text:utf8>>, max_values)
}

/// The number of values `value` holds, counted as `parse_bounded` counts
/// them: one for itself and one for each value inside it, with object keys
/// not counted. A document `count_values` answers `n` for is accepted by
/// `parse_bounded` with a bound of `n` or more and refused below it.
///
/// ## Examples
///
/// ```gleam
/// assert json.count_values(json.Object([#("a", json.Array([json.Int(1)]))]))
///   == 3
/// ```
///
pub fn count_values(value: JsonValue) -> Int {
  count_loop([value], 0)
}

/// Counts the values on a work list of pending values, in one loop.
///
/// The list holds the values not yet counted, so the walk needs no stack
/// frame per level or per sibling on either target: a container is replaced
/// on the list by its children. Each value is visited once.
fn count_loop(pending: List(JsonValue), count: Int) -> Int {
  case pending {
    [] -> count
    [Object(fields:), ..rest] ->
      count_loop(
        list.fold(fields, rest, fn(rest, field) { [field.1, ..rest] }),
        count + 1,
      )
    [Array(items:), ..rest] ->
      count_loop(
        list.fold(items, rest, fn(rest, item) { [item, ..rest] }),
        count + 1,
      )
    [String(..), ..rest]
    | [Int(..), ..rest]
    | [Float(..), ..rest]
    | [Bool(..), ..rest]
    | [Null, ..rest] -> count_loop(rest, count + 1)
  }
}

/// Parses one whole document with an allowance of `values` values.
fn parse_document(
  bytes: BitArray,
  values: Int,
) -> Result(JsonValue, CorruptionReport) {
  let cursor = Cursor(rest: bytes, source: bytes, consumed: 0, values:)
  use #(value, cursor) <- result.try(parse_value(skip_whitespace(cursor), 0))
  let cursor = skip_whitespace(cursor)

  // Verify that all input bytes have been consumed after the document.
  case bit_array.byte_size(cursor.rest) {
    0 -> Ok(value)
    _ -> Error(fail(cursor, "end of input after the document"))
  }
}

/// Serializes a value to compact JSON text. The output always parses back
/// to an equal value: strings escape `"`, `\`, and all control characters;
/// floats print with a decimal point or exponent so they stay floats.
///
/// ## Examples
///
/// ```gleam
/// assert json.to_string(json.Object([#("a", json.Int(1))])) == "{\"a\":1}"
/// ```
///
pub fn to_string(value: JsonValue) -> String {
  value
  |> build
  |> string_tree.to_string
}

/// The same value in a form two encoders cannot disagree about: every
/// object's fields stable-sorted by key, recursively. Arrays keep their
/// order, because a JSON array is ordered and reordering one would make
/// two different values compare equal. Two tool calls whose arguments
/// differ only in the order a provider streamed their keys are the same
/// call, and this is the form in which they are.
///
/// ## Examples
///
/// ```gleam
/// assert json.canonical(json.Object([#("b", json.Int(1)), #("a", json.Null)]))
///   == json.Object([#("a", json.Null), #("b", json.Int(1))])
/// ```
///
pub fn canonical(value: JsonValue) -> JsonValue {
  case value {
    Object(fields:) ->
      fields
      |> list.map(fn(field) { #(field.0, canonical(field.1)) })
      |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
      |> Object
    Array(items:) -> Array(list.map(items, canonical))
    String(..) | Int(..) | Float(..) | Bool(..) | Null -> value
  }
}

/// Formats a JSON value into a string tree builder.
fn build(value: JsonValue) -> StringTree {
  case value {
    Null -> string_tree.from_string("null")
    Bool(True) -> string_tree.from_string("true")
    Bool(False) -> string_tree.from_string("false")
    Int(value:) -> string_tree.from_string(int.to_string(value))
    Float(value:) -> string_tree.from_string(float.to_string(value))
    String(value:) -> build_string(value)
    Array(items:) ->
      build_items_loop(list.reverse(items), [string_tree.from_string("]")])
    Object(fields:) ->
      build_fields_loop(list.reverse(fields), [string_tree.from_string("}")])
  }
}

/// Encodes array items working backwards to construct the formatted array.
///
/// Work backwards so each item and separator can be prepended directly to the
/// final fragment list. This replaces map plus intersperse's reversed accumulator
/// without a recursive frame per sibling on either target. The closing delimiter
/// is already present; only the first textual item omits a preceding comma.
fn build_items_loop(
  reversed: List(JsonValue),
  fragments: List(StringTree),
) -> StringTree {
  case reversed {
    [] -> string_tree.concat([string_tree.from_string("["), ..fragments])
    [item] ->
      string_tree.concat([
        string_tree.from_string("["),
        build(item),
        ..fragments
      ])
    [item, ..rest] ->
      build_items_loop(rest, [
        string_tree.from_string(","),
        build(item),
        ..fragments
      ])
  }
}

/// Encodes object fields working backwards to construct the formatted object.
///
/// Keys and values use the unchanged scalar encoders. A field contributes its
/// three fragments directly, rather than building nested append trees and then
/// mapping and interspersing a second list of field trees. Reversing traversal
/// preserves emitted field order, including hand-built duplicate keys.
fn build_fields_loop(
  reversed: List(#(String, JsonValue)),
  fragments: List(StringTree),
) -> StringTree {
  case reversed {
    [] -> string_tree.concat([string_tree.from_string("{"), ..fragments])
    [#(name, value)] ->
      string_tree.concat([
        string_tree.from_string("{"),
        build_string(name),
        string_tree.from_string(":"),
        build(value),
        ..fragments
      ])
    [#(name, value), ..rest] ->
      build_fields_loop(rest, [
        string_tree.from_string(","),
        build_string(name),
        string_tree.from_string(":"),
        build(value),
        ..fragments
      ])
  }
}

/// Formats a string value with appropriate JSON quotes and character escapes.
fn build_string(text: String) -> StringTree {
  let bytes = <<text:utf8>>
  let size = bit_array.byte_size(bytes)

  // Most strings need no escape at all, and for those the original text
  // goes out as it is: no slice, and no re-validation of bytes that were
  // a `String` a moment ago. Only a string with something to escape is
  // cut into runs.
  case clean_run(bytes, 0) == size {
    True ->
      string_tree.from_string("\"")
      |> string_tree.append(text)
      |> string_tree.append("\"")
    False ->
      case escape_runs(string_tree.from_string("\""), bytes, bytes, 0, 0) {
        Ok(tree) -> string_tree.append(tree, "\"")
        Error(Nil) -> build_string_by_codepoint(text)
      }
  }
}

/// Walks the string's bytes once and emits runs that need no escape.
///
/// Walks the string's bytes once and emits every run that needs no escape
/// as a single slice. JSON escapes only `"`, `\` and the C0 controls, all
/// of which are ASCII, and no byte of a multi-byte UTF-8 sequence is below
/// 0x80, so a byte scan can neither split a codepoint nor miss an escape.
/// The pattern keeps the BEAM's match context alive across the loop, so
/// four safe bytes advance together without allocating a new binary. A
/// chunk containing an escape falls back to the original byte step, so
/// `run_start` and `at` still bracket whole codepoints at every flush.
/// The slices are validated in place, not copied. This was a per-codepoint
/// fold that built one binary per character, and on a 1.3 MB request body
/// it was the whole of the encode time (issue #359).
fn escape_runs(
  tree: StringTree,
  whole: BitArray,
  rest: BitArray,
  run_start: Int,
  at: Int,
) -> Result(StringTree, Nil) {
  // Inspect remaining bytes to match safe runs or escape delimiters.
  case rest {
    <<a, b, c, d, more:bits>>
      if a >= 0x20
      && a != 0x22
      && a != 0x5C
      && b >= 0x20
      && b != 0x22
      && b != 0x5C
      && c >= 0x20
      && c != 0x22
      && c != 0x5C
      && d >= 0x20
      && d != 0x22
      && d != 0x5C
    -> escape_runs(tree, whole, more, run_start, at + 4)
    <<byte, more:bits>> if byte == 0x22 || byte == 0x5C || byte < 0x20 -> {
      use tree <- result.try(flush_run(tree, whole, run_start, at))
      escape_runs(
        string_tree.append(tree, escape_of(byte)),
        whole,
        more,
        at + 1,
        at + 1,
      )
    }
    <<_, more:bits>> -> escape_runs(tree, whole, more, run_start, at + 1)
    _ -> flush_run(tree, whole, run_start, at)
  }
}

/// Appends `whole[run_start, at)` as one chunk to the output tree.
///
/// Appends `whole[run_start, at)` as one chunk. Both bounds come from the
/// same walk over `whole`, so the slice cannot be out of range and, cut at
/// ASCII, cannot be invalid UTF-8; the `Result` is what keeps this total
/// without a `let assert`, and the caller falls back to the slow path.
/// A binary match enforces both bounds without the slice wrapper's extra
/// Result and continuation; UTF-8 validation remains at the text boundary.
fn flush_run(
  tree: StringTree,
  whole: BitArray,
  run_start: Int,
  at: Int,
) -> Result(StringTree, Nil) {
  // Check whether there is a non-empty run of bytes to append.
  case at > run_start {
    False -> Ok(tree)
    True -> {
      let length = at - run_start

      // Extract the run from whole bytes.
      case whole {
        <<_:bytes-size(run_start), run:bytes-size(length), _:bits>> ->
          bit_array.to_string(run)
          |> result.map(fn(text) { string_tree.append(tree, text) })
        _ -> Error(Nil)
      }
    }
  }
}

/// Returns the JSON escape sequence for a character byte.
fn escape_of(byte: Int) -> String {
  case byte {
    0x22 -> "\\\""
    0x5C -> "\\\\"
    0x08 -> "\\b"
    0x0C -> "\\f"
    0x0A -> "\\n"
    0x0D -> "\\r"
    0x09 -> "\\t"
    _ ->
      "\\u"
      <> string.pad_start(
        string.lowercase(int.to_base16(byte)),
        to: 4,
        with: "0",
      )
  }
}

/// Encodes a string one codepoint at a time as a reference encoder.
///
/// The reference encoder, one codepoint at a time. It is the fallback for
/// the impossible slice failure above and the oracle the tests compare the
/// run-based encoder against.
///
/// ## Examples
///
/// ```gleam
/// assert json.build_string_by_codepoint("hello") == json.to_string(json.String("hello"))
/// ```
@internal
pub fn build_string_by_codepoint(text: String) -> StringTree {
  text
  |> string.to_utf_codepoints
  |> list.fold(from: string_tree.from_string("\""), with: fn(tree, codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)

    // Escape special characters or append ordinary codepoints.
    case code == 0x22 || code == 0x5C || code < 0x20 {
      True -> string_tree.append(tree, escape_of(code))
      False -> string_tree.append(tree, string.from_utf_codepoints([codepoint]))
    }
  })
  |> string_tree.append("\"")
}

// --- parsing ------------------------------------------------------------

// The unread input, the whole document it came from, and how many bytes
// of it have been consumed. The parser walks `rest` with byte patterns,
// which the BEAM compiles to a match context that advances without
// allocating, and cuts strings and digit runs out of `source` as slices
// that are validated in place rather than rebuilt. It used to hold the
// document as a list of codepoint integers and rebuild every string one
// codepoint at a time; on a 5 MB branch that was tens of millions of heap
// words per projection and most of the server's per-step CPU (issue #359).
//
// `values` is how many more values the document may begin. It is a field of
// the cursor because the cursor is the one thing every step of the walk
// hands on, and so the count needs no second pass and no argument of its
// own on every helper.
type Cursor {
  Cursor(rest: BitArray, source: BitArray, consumed: Int, values: Int)
}

/// Constructs a corruption report at the current cursor position.
fn fail(cursor: Cursor, expected: String) -> CorruptionReport {
  corruption.report(
    at: "core/json.parse",
    on: "codepoint offset " <> int.to_string(codepoint_offset(cursor)),
    expected:,
    context: excerpt(cursor.rest),
  )
}

// The report counts the offset in codepoints, and pays for the count only
// when there is a report to write. The consumed prefix of a document that
// came from a `String` is valid UTF-8, and every codepoint in valid UTF-8
// has exactly one byte outside the continuation range `0x80..0xBF`, so the
// codepoint count is the number of such bytes. The walk builds no list
// and no string, and allocates nothing on the BEAM (on JavaScript each step
// makes a short-lived view), which matters because a hostile peer controls how long the prefix is: a
// list of the prefix's codepoints costs tens of bytes of heap per byte
// consumed.
fn codepoint_offset(cursor: Cursor) -> Int {
  case bit_array.slice(cursor.source, 0, cursor.consumed) {
    Ok(prefix) -> count_codepoint_starts(prefix, 0)
    Error(Nil) -> cursor.consumed
  }
}

/// Counts the bytes of valid UTF-8 that begin a codepoint, which are the bytes
/// outside the continuation range `0x80..0xBF`. The walk is tail recursive over
/// a binary match context, so it allocates no list and no string.
fn count_codepoint_starts(bytes: BitArray, count: Int) -> Int {
  case bytes {
    <<byte, rest:bits>> if byte >= 0x80 && byte <= 0xBF ->
      count_codepoint_starts(rest, count)
    <<_, rest:bits>> -> count_codepoint_starts(rest, count + 1)
    _ -> count
  }
}

/// Shows at most 24 codepoints of remaining input in a report.
fn excerpt(rest: BitArray) -> String {
  // Check remaining input byte size to generate excerpt.
  case bit_array.byte_size(rest) {
    0 -> "end of input"
    size -> {
      // Up to 96 bytes covers 24 codepoints of any width; a cut that lands
      // inside a codepoint is backed off until the prefix is valid UTF-8.
      let window = int.min(size, 96)
      let prefix = valid_prefix(rest, window)
      let shown = string.slice(prefix, 0, 24)

      // Append ellipsis if the remaining input exceeds the excerpt window.
      case window < size || string.length(shown) < string.length(prefix) {
        True -> shown <> "…"
        False -> shown
      }
    }
  }
}

/// Finds the longest valid UTF-8 prefix within length bytes.
fn valid_prefix(rest: BitArray, length: Int) -> String {
  case length <= 0 {
    True -> ""
    False ->
      case bit_array.slice(rest, 0, length) |> result.try(bit_array.to_string) {
        Ok(text) -> text
        Error(Nil) -> valid_prefix(rest, length - 1)
      }
  }
}

fn advance(cursor: Cursor, rest: BitArray, by count: Int) -> Cursor {
  Cursor(..cursor, rest:, consumed: cursor.consumed + count)
}

/// Advances past leading whitespace bytes in the cursor input.
/// Literal prefixes bind a suffix only for JSON's four permitted whitespace
/// bytes. The common non-whitespace arm can return its cursor without that
/// temporary suffix; every consumed byte still advances the source offset.
fn skip_whitespace(cursor: Cursor) -> Cursor {
  case cursor.rest {
    <<0x20, rest:bits>>
    | <<0x09, rest:bits>>
    | <<0x0A, rest:bits>>
    | <<0x0D, rest:bits>> -> skip_whitespace(advance(cursor, rest, by: 1))
    _ -> cursor
  }
}

/// Parses a single JSON value from the cursor input.
///
/// `depth` counts the containers already entered; a new object or array is
/// admitted only while `depth < max_depth`, which bounds the recursion.
fn parse_value(
  cursor: Cursor,
  depth: Int,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  // The value is counted before its first byte is read, so a value over the
  // bound is refused before it, or anything after it, is built. The check is
  // a plain branch rather than a `Result` step because it runs once per
  // value of every document, and the step's wrapper and continuation would
  // cost an allocation each time.
  case cursor.values > 0 {
    True -> parse_counted(Cursor(..cursor, values: cursor.values - 1), depth)
    False -> Error(fail(cursor, "no more json values than the parse's bound"))
  }
}

/// Parses the value at the cursor, whose place in the allowance is already
/// taken.
fn parse_counted(
  cursor: Cursor,
  depth: Int,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  // Dispatch parsing based on the leading byte of unconsumed input.
  case cursor.rest {
    <<0x7B, rest:bits>> -> {
      use Nil <- result.try(check_depth(cursor, depth))
      parse_members(
        advance(cursor, rest, by: 1),
        [],
        dict.new(),
        expect_first: True,
        depth: depth + 1,
      )
    }
    <<0x5B, rest:bits>> -> {
      use Nil <- result.try(check_depth(cursor, depth))
      parse_items(
        advance(cursor, rest, by: 1),
        [],
        expect_first: True,
        depth: depth + 1,
      )
    }
    <<0x22, rest:bits>> -> {
      use #(text, cursor) <- result.try(parse_string_body(rest, cursor, []))
      Ok(#(String(text), cursor))
    }
    <<"true":utf8, rest:bits>> ->
      Ok(#(Bool(True), advance(cursor, rest, by: 4)))
    <<"false":utf8, rest:bits>> ->
      Ok(#(Bool(False), advance(cursor, rest, by: 5)))
    <<"null":utf8, rest:bits>> -> Ok(#(Null, advance(cursor, rest, by: 4)))
    <<byte, _:bits>> if byte == 0x2D || { byte >= 0x30 && byte <= 0x39 } ->
      parse_number(cursor)
    _ -> Error(fail(cursor, "a json value"))
  }
}

// --- objects and arrays -------------------------------------------------

/// Parses comma-separated object key-value members until closing brace.
///
/// `seen` indexes the field names parsed so far in this object, so
/// duplicate detection costs one dict probe per field rather than a
/// quadratic rescan an adversarial many-field object could exploit.
fn parse_members(
  cursor: Cursor,
  fields: List(#(String, JsonValue)),
  seen: Dict(String, Nil),
  expect_first expect_first: Bool,
  depth depth: Int,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  let cursor = skip_whitespace(cursor)

  // Branch on closing brace for empty object or continue with member.
  case cursor.rest, expect_first {
    <<0x7D, rest:bits>>, True -> Ok(#(Object([]), advance(cursor, rest, by: 1)))
    _, _ -> {
      use #(#(name, value), cursor) <- result.try(parse_member(cursor, depth))
      use Nil <- result.try(check_unique_key(cursor, seen, name))
      let fields = [#(name, value), ..fields]
      let seen = dict.insert(seen, name, Nil)
      let cursor = skip_whitespace(cursor)

      // Check for comma delimiter or closing brace.
      case cursor.rest {
        <<0x2C, rest:bits>> ->
          parse_members(
            advance(cursor, rest, by: 1),
            fields,
            seen,
            expect_first: False,
            depth:,
          )
        <<0x7D, rest:bits>> ->
          Ok(#(Object(list.reverse(fields)), advance(cursor, rest, by: 1)))
        _ -> Error(fail(cursor, "\",\" or \"}\" in an object"))
      }
    }
  }
}

/// Checks that a member key has not been seen before in this object.
fn check_unique_key(
  cursor: Cursor,
  seen: Dict(String, Nil),
  name: String,
) -> Result(Nil, CorruptionReport) {
  case dict.has_key(seen, name) {
    False -> Ok(Nil)
    True ->
      Error(fail(
        cursor,
        "unique object keys (\"" <> shown_key(name) <> "\" repeats)",
      ))
  }
}

/// The key as a report shows it. A repeated key is the one place a report
/// quotes document text of unbounded length, so it is clipped to a prefix of
/// at most `shown_key_bytes` bytes, cut back to a codepoint boundary, and the
/// report gives the key's size in bytes. The clip is by bytes because the
/// other measures of a string's length walk all of it: counting graphemes of a
/// key made of one letter and millions of combining accents costs seconds and
/// hundreds of megabytes, and returns a length of one.
fn shown_key(name: String) -> String {
  let size = string.byte_size(name)

  // A key within the clip is shown whole; a longer one is cut and sized.
  case size > shown_key_bytes {
    False -> name
    True ->
      valid_prefix(<<name:utf8>>, shown_key_bytes)
      <> "… ("
      <> int.to_string(size)
      <> " bytes)"
  }
}

/// How many bytes of a repeated key a refusal shows.
const shown_key_bytes = 96

/// Parses one key-value member pair of an object.
fn parse_member(
  cursor: Cursor,
  depth: Int,
) -> Result(#(#(String, JsonValue), Cursor), CorruptionReport) {
  // Expect string literal as member key.
  case cursor.rest {
    <<0x22, rest:bits>> -> {
      use #(name, cursor) <- result.try(parse_string_body(rest, cursor, []))
      let cursor = skip_whitespace(cursor)

      // Expect colon separator following object member key.
      case cursor.rest {
        <<0x3A, rest:bits>> -> {
          use #(value, cursor) <- result.try(parse_value(
            skip_whitespace(advance(cursor, rest, by: 1)),
            depth,
          ))
          Ok(#(#(name, value), cursor))
        }
        _ -> Error(fail(cursor, "\":\" after an object key"))
      }
    }
    _ -> Error(fail(cursor, "a string object key"))
  }
}

/// Parses comma-separated array items until closing bracket.
fn parse_items(
  cursor: Cursor,
  items: List(JsonValue),
  expect_first expect_first: Bool,
  depth depth: Int,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  let cursor = skip_whitespace(cursor)

  // Check for closing bracket on empty array or parse first item.
  case cursor.rest, expect_first {
    <<0x5D, rest:bits>>, True -> Ok(#(Array([]), advance(cursor, rest, by: 1)))
    _, _ -> {
      use #(item, cursor) <- result.try(parse_value(cursor, depth))
      let items = [item, ..items]
      let cursor = skip_whitespace(cursor)

      // Check for comma delimiter or closing bracket.
      case cursor.rest {
        <<0x2C, rest:bits>> ->
          parse_items(
            advance(cursor, rest, by: 1),
            items,
            expect_first: False,
            depth:,
          )
        <<0x5D, rest:bits>> ->
          Ok(#(Array(list.reverse(items)), advance(cursor, rest, by: 1)))
        _ -> Error(fail(cursor, "\",\" or \"]\" in an array"))
      }
    }
  }
}

/// Enforces the maximum nesting depth for JSON containers.
fn check_depth(cursor: Cursor, depth: Int) -> Result(Nil, CorruptionReport) {
  case depth < max_depth {
    True -> Ok(Nil)
    False ->
      Error(fail(
        cursor,
        "containers nested at most "
          <> int.to_string(max_depth)
          <> " levels deep",
      ))
  }
}

// --- strings ------------------------------------------------------------

/// Scans string bytes while retaining one cursor for their starting position.
///
/// Ordinary runs and single-character escapes advance the unread suffix.
/// Constructing the next cursor once at the closing quote avoids rebuilding
/// its record for every escape. Refusals and Unicode escapes still
/// receive the exact current position through `string_cursor`.
///
/// This function is the whole loop: every path that continues a string calls
/// it directly, in tail position, and no path reaches it through another
/// function or a callback. Gleam compiles only a function's direct calls to
/// itself into a loop on JavaScript, so a scan split across mutually recursive
/// helpers takes a stack frame for each escape there and overflows on a string
/// of a few thousand. A `\u` escape is decoded by `parse_unicode_escape`, which
/// returns the text and the cursor after it and never calls back in.
fn parse_string_body(
  input: BitArray,
  origin: Cursor,
  chunks: List(String),
) -> Result(#(String, Cursor), CorruptionReport) {
  let length = clean_run(input, 0)

  // Delimiters and escapes have no ordinary run to cut or validate. Each
  // escape pushes its text and continues with the bytes after it.
  case input {
    <<0x22, rest:bits>> ->
      Ok(#(string.concat(list.reverse(chunks)), string_cursor(origin, rest)))
    <<0x5C, 0x22, rest:bits>> ->
      parse_string_body(rest, origin, ["\"", ..chunks])
    <<0x5C, 0x5C, rest:bits>> ->
      parse_string_body(rest, origin, ["\\", ..chunks])
    <<0x5C, 0x2F, rest:bits>> ->
      parse_string_body(rest, origin, ["/", ..chunks])
    <<0x5C, 0x62, rest:bits>> ->
      parse_string_body(rest, origin, ["\u{0008}", ..chunks])
    <<0x5C, 0x66, rest:bits>> ->
      parse_string_body(rest, origin, ["\u{000C}", ..chunks])
    <<0x5C, 0x6E, rest:bits>> ->
      parse_string_body(rest, origin, ["\n", ..chunks])
    <<0x5C, 0x72, rest:bits>> ->
      parse_string_body(rest, origin, ["\r", ..chunks])
    <<0x5C, 0x74, rest:bits>> ->
      parse_string_body(rest, origin, ["\t", ..chunks])
    <<0x5C, 0x75, rest:bits>> ->
      case parse_unicode_escape(string_cursor(origin, rest)) {
        Ok(#(text, after)) ->
          parse_string_body(after.rest, origin, [text, ..chunks])
        Error(report) -> Error(report)
      }
    <<0x5C, rest:bits>> ->
      Error(fail(string_cursor(origin, rest), "a valid escape character"))
    <<byte, _:bits>> if byte < 0x20 ->
      Error(fail(
        string_cursor(origin, input),
        "control characters to be escaped in a string",
      ))
    <<>> ->
      Error(fail(
        string_cursor(origin, input),
        "a closing \" before end of input",
      ))

    // Validate only the run. Its error cursor is built lazily so a valid
    // run does not allocate a record or an error-mapping callback. The run
    // stops at a quote, a backslash, a control byte or the end of the input,
    // so continuing with what follows it reaches the arm above that answers
    // each of them, with the same offset the refusal always reported.
    //
    // The arm matches only a run that is not empty, because it continues with
    // `after`, and an empty run would continue with the input it started from
    // and call itself on it for ever. No text can reach that case: the arms
    // above answer a quote, a backslash, a control byte and the end of the
    // input, and `clean_run` counts at least one byte for every other first
    // byte. The guard makes that a property of this arm and not of its
    // neighbours, and anything it does not match is refused by the arm below.
    <<run:bytes-size(length), after:bits>> if length > 0 ->
      case decode_string_run(run, input, origin) {
        Ok(chunk) -> parse_string_body(after, origin, [chunk, ..chunks])
        Error(report) -> Error(report)
      }
    _shorter ->
      Error(fail(string_cursor(origin, input), "a valid utf-8 string"))
  }
}

/// Validates one string run and constructs a report only on invalid UTF-8.
///
/// The origin stays fixed while the input is a suffix of its unread bytes.
/// Failed validation reports the start of this run, matching the parser's
/// original refusal position rather than the byte the UTF-8 walk rejected.
fn decode_string_run(
  run: BitArray,
  input: BitArray,
  origin: Cursor,
) -> Result(String, CorruptionReport) {
  case bit_array.to_string(run) {
    Ok(text) -> Ok(text)
    Error(Nil) ->
      Error(fail(string_cursor(origin, input), "a valid utf-8 string"))
  }
}

/// Reconstructs the cursor at a suffix of the original document.
///
/// The document and unread suffix determine the byte offset exactly, including
/// every escape byte. No intermediate cursor or accumulated count is needed.
fn string_cursor(origin: Cursor, rest: BitArray) -> Cursor {
  Cursor(
    rest,
    origin.source,
    bit_array.byte_size(origin.source) - bit_array.byte_size(rest),
    origin.values,
  )
}

/// Counts how many leading bytes require no escape or special handling.
///
/// How many leading bytes are neither a quote, a backslash nor a control.
/// Every byte of a multi-byte codepoint is at least 0x80, so the count can
/// only stop on an ASCII byte and the run it measures is whole codepoints.
/// Eight-byte chunks check every byte. The four-byte and single-byte paths
/// finish short runs without rescanning each byte before a nearby delimiter.
fn clean_run(rest: BitArray, count: Int) -> Int {
  case rest {
    <<a, b, c, d, e, f, g, h, more:bits>>
      if a >= 0x20
      && a != 0x22
      && a != 0x5C
      && b >= 0x20
      && b != 0x22
      && b != 0x5C
      && c >= 0x20
      && c != 0x22
      && c != 0x5C
      && d >= 0x20
      && d != 0x22
      && d != 0x5C
      && e >= 0x20
      && e != 0x22
      && e != 0x5C
      && f >= 0x20
      && f != 0x22
      && f != 0x5C
      && g >= 0x20
      && g != 0x22
      && g != 0x5C
      && h >= 0x20
      && h != 0x22
      && h != 0x5C
    -> clean_run(more, count + 8)
    <<a, b, c, d, more:bits>>
      if a >= 0x20
      && a != 0x22
      && a != 0x5C
      && b >= 0x20
      && b != 0x22
      && b != 0x5C
      && c >= 0x20
      && c != 0x22
      && c != 0x5C
      && d >= 0x20
      && d != 0x22
      && d != 0x5C
    -> clean_run(more, count + 4)
    <<byte, more:bits>> if byte != 0x22 && byte != 0x5C && byte >= 0x20 ->
      clean_run(more, count + 1)
    _ -> count
  }
}

// The first `length` bytes of the unread input as text, and what follows
// them. Both slices are within a binary the caller has just walked, and a
// cut made at an ASCII byte of valid UTF-8 is valid UTF-8, so the error
// arm is the totality the durability boundary demands rather than a case
// that can occur.
//
// Both pieces come out of one binary match rather than two
// `bit_array.slice` calls: a slice is a function call wrapped in an
// exception handler and answers a fresh tuple. Numeric digit runs use this
// helper; string runs validate their matched slices without the extra pair.
/// Slices off a prefix of `length` bytes from the cursor as string text.
fn cut(
  cursor: Cursor,
  length: Int,
) -> Result(#(String, BitArray), CorruptionReport) {
  // Slice the requested length from remaining bytes.
  let pieces = case cursor.rest {
    <<run:bytes-size(length), after:bits>> ->
      bit_array.to_string(run) |> result.map(fn(text) { #(text, after) })
    _shorter -> Error(Nil)
  }

  result.map_error(pieces, fn(_) { fail(cursor, "a valid utf-8 string") })
}

/// Decodes a `\uXXXX` escape, including a surrogate pair, to its text.
///
/// The cursor is just after the `u`. The answer is the decoded character and
/// the cursor after the last hex digit consumed. It is a leaf of the string
/// scan: it never calls `parse_string_body`, which would turn the scan into
/// mutual recursion that JavaScript cannot run as a loop.
fn parse_unicode_escape(
  cursor: Cursor,
) -> Result(#(String, Cursor), CorruptionReport) {
  use #(code, after_first) <- result.try(parse_hex_4(cursor))

  // Check whether the codepoint is a high surrogate requiring a pair.
  case code >= 0xD800 && code <= 0xDBFF {
    True -> {
      // Check if low surrogate escape immediately follows.
      use #(low, after_second) <- result.try(case after_first.rest {
        <<0x5C, 0x75, rest:bits>> ->
          parse_hex_4(advance(after_first, rest, by: 2))
        _ -> Error(fail(after_first, "a low surrogate escape"))
      })

      use <- bool.lazy_guard(when: low < 0xDC00 || low > 0xDFFF, return: fn() {
        Error(fail(after_first, "a low surrogate escape"))
      })
      let combined = 0x10000 + { code - 0xD800 } * 0x400 + { low - 0xDC00 }
      codepoint_text(after_second, combined)
    }
    False -> codepoint_text(after_first, code)
  }
}

/// Validates a codepoint integer and answers its text with the cursor after it.
fn codepoint_text(
  cursor: Cursor,
  code: Int,
) -> Result(#(String, Cursor), CorruptionReport) {
  case string.utf_codepoint(code) {
    Ok(codepoint) -> Ok(#(string.from_utf_codepoints([codepoint]), cursor))
    Error(Nil) ->
      Error(fail(cursor, "a valid unicode escape, not a lone surrogate"))
  }
}

/// Parses four hexadecimal digits from the cursor.
fn parse_hex_4(cursor: Cursor) -> Result(#(Int, Cursor), CorruptionReport) {
  case cursor.rest {
    <<a, b, c, d, rest:bits>> ->
      case hex_value(a), hex_value(b), hex_value(c), hex_value(d) {
        Ok(a), Ok(b), Ok(c), Ok(d) ->
          Ok(#(
            { { a * 16 + b } * 16 + c } * 16 + d,
            advance(cursor, rest, by: 4),
          ))
        _, _, _, _ -> Error(fail(cursor, "four hexadecimal digits"))
      }
    _ -> Error(fail(cursor, "four hexadecimal digits"))
  }
}

/// Returns the integer value of an ASCII hex character.
fn hex_value(code: Int) -> Result(Int, Nil) {
  use <- bool.guard(when: code >= 0x30 && code <= 0x39, return: Ok(code - 0x30))
  use <- bool.guard(
    when: code >= 0x61 && code <= 0x66,
    return: Ok(code - 0x61 + 10),
  )
  use <- bool.guard(
    when: code >= 0x41 && code <= 0x46,
    return: Ok(code - 0x41 + 10),
  )
  Error(Nil)
}

// --- numbers ------------------------------------------------------------

/// Parses an integer or floating-point number from the cursor.
///
/// Digits are cut out as one slice rather than accumulated one integer at a
/// time; the grammar checks (no leading zero, digits after a point or an
/// exponent) are made on the bytes before the slice is taken.
fn parse_number(
  cursor: Cursor,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  let start = cursor

  // Check for leading minus sign.
  let #(negative, cursor) = case cursor.rest {
    <<0x2D, rest:bits>> -> #(True, advance(cursor, rest, by: 1))
    _ -> #(False, cursor)
  }

  use #(int_digits, cursor) <- result.try(parse_integer_digits(cursor))
  use #(frac_digits, cursor) <- result.try(parse_fraction(cursor))
  use #(exponent, cursor) <- result.try(parse_exponent(cursor))

  // Determine whether to produce an integer or a floating-point value.
  case frac_digits, exponent {
    "", "" ->
      case int.parse(int_digits) {
        Ok(value) -> Ok(#(Int(apply_sign(value, negative)), cursor))
        Error(Nil) -> Error(fail(start, "a decimal integer"))
      }
    _, _ ->
      finish_float(start, cursor, negative, int_digits, frac_digits, exponent)
  }
}

/// Parses optional fraction digits following a decimal point.
fn parse_fraction(
  cursor: Cursor,
) -> Result(#(String, Cursor), CorruptionReport) {
  // Check for presence of decimal point.
  case cursor.rest {
    <<0x2E, rest:bits>> -> {
      let after = advance(cursor, rest, by: 1)
      use #(digits, after) <- result.try(take_digits(after))

      // Ensure at least one digit follows decimal point.
      case digits {
        "" -> Error(fail(cursor, "digits after the decimal point"))
        _ -> Ok(#(digits, after))
      }
    }
    _ -> Ok(#("", cursor))
  }
}

/// Parses leading integer digits ensuring no invalid leading zeros.
fn parse_integer_digits(
  cursor: Cursor,
) -> Result(#(String, Cursor), CorruptionReport) {
  case cursor.rest {
    <<0x30, next, _:bits>> if next >= 0x30 && next <= 0x39 ->
      Error(fail(cursor, "no leading zero in a number"))
    <<byte, _:bits>> if byte >= 0x30 && byte <= 0x39 -> take_digits(cursor)
    _ -> Error(fail(cursor, "a digit"))
  }
}

/// Takes the run of digits at the cursor, refusing one longer than
/// `max_number_digits`. The run may be empty, which the callers judge.
fn take_digits(cursor: Cursor) -> Result(#(String, Cursor), CorruptionReport) {
  let run = digit_run(cursor.rest, 0)

  // The count stops one digit past the cap, so a run over it is recognised
  // without reading the rest of a hostile run.
  case run > max_number_digits {
    True ->
      Error(fail(
        cursor,
        "at most " <> int.to_string(max_number_digits) <> " digits in a number",
      ))
    False -> {
      use #(digits, after) <- result.try(cut(cursor, run))
      Ok(#(digits, advance(cursor, after, by: run)))
    }
  }
}

/// Counts consecutive ASCII digit bytes in the remaining input, stopping once
/// the count passes `max_number_digits`.
fn digit_run(rest: BitArray, count: Int) -> Int {
  case rest {
    <<byte, more:bits>>
      if byte >= 0x30 && byte <= 0x39 && count <= max_number_digits
    -> digit_run(more, count + 1)
    _ -> count
  }
}

/// Parses an optional exponent component of a number literal.
fn parse_exponent(
  cursor: Cursor,
) -> Result(#(String, Cursor), CorruptionReport) {
  // Check for exponent marker e or E.
  case cursor.rest {
    <<byte, rest:bits>> if byte == 0x65 || byte == 0x45 -> {
      let cursor = advance(cursor, rest, by: 1)

      // Check for exponent sign.
      let #(sign, cursor) = case cursor.rest {
        <<0x2D, rest:bits>> -> #("-", advance(cursor, rest, by: 1))
        <<0x2B, rest:bits>> -> #("", advance(cursor, rest, by: 1))
        _ -> #("", cursor)
      }

      use #(digits, cursor) <- result.try(take_digits(cursor))

      // Ensure at least one digit follows the exponent indicator.
      case digits {
        "" -> Error(fail(cursor, "digits in the exponent"))
        _ -> Ok(#("e" <> sign <> digits, cursor))
      }
    }
    _ -> Ok(#("", cursor))
  }
}

/// Constructs a floating-point number value from parsed components.
fn finish_float(
  start: Cursor,
  cursor: Cursor,
  negative: Bool,
  int_digits: String,
  frac_digits: String,
  exponent: String,
) -> Result(#(JsonValue, Cursor), CorruptionReport) {
  // Determine sign string for floating-point literal.
  let sign = case negative {
    True -> "-"
    False -> ""
  }

  // Normalise empty fraction to 0 for float parsing.
  let fraction = case frac_digits {
    "" -> "0"
    _ -> frac_digits
  }

  let literal = sign <> int_digits <> "." <> fraction <> exponent

  // Parse the float literal and validate IEEE-754 bounds.
  case float.parse(literal) {
    Ok(value) -> Ok(#(Float(value), cursor))
    Error(Nil) ->
      Error(fail(start, "a number representable as an ieee 754 double"))
  }
}

fn apply_sign(value: Int, negative: Bool) -> Int {
  case negative {
    True -> -value
    False -> value
  }
}
