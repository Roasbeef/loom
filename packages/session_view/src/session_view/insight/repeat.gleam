//// The repeated-paragraph rule.
////
//// An agent often pastes an old note back into a later message. In the trial,
//// a sub-agent's note about a fault, quoted again in a later report, made a
//// fixed fault look open. So a paragraph or list item that is long enough and
//// already appeared in an earlier record is replaced by a pointer to that
//// record, and the model reads the text once.
////
//// The rule has exclusions that matter more than the rule. It applies only to
//// text the agent wrote, its notes, sub-agent reports and messages with no
//// origin (`render` decides which records those are). It never applies to
//// another tool result, where the same error after a claimed fix is a new
//// failure, and never to the part of a message a person sent. A copy whose
//// words were changed is not caught.
////
//// ## Flow
////
//// `mark` → `units` → `remember`
////
//// 1. `units` cuts a text into paragraphs and list items.
//// 2. `mark` replaces each unit of 40 characters or more that the seen set
////    holds.
//// 3. `remember` adds a record's own units to the seen set after the record
////    is marked, so a record never points at itself.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/string
import session_view/insight
import session_view/insight/when
import session_view/insight/words

/// Where a paragraph was first seen.
pub type Sighting {
  Sighting(
    /// The part it was in, or -1 for a part that was already covered.
    part: Int,
    /// Its request-local id in that part.
    rid: String,
    /// Its record's time, in Unix milliseconds.
    ts: Int,
  )
}

/// Every paragraph seen so far, by its whitespace-normalized text.
pub type Seen =
  Dict(String, Sighting)

/// An empty set.
pub fn none() -> Seen {
  dict.new()
}

/// Replaces each repeated unit of `text`. A repeat in the same part is named
/// by the record's id there, and a repeat from an earlier part by its time.
///
/// ## Examples
///
/// ```gleam
/// let paragraph = "The retry loop was reading the stale cursor after a rewind."
/// let seen = repeat.remember(repeat.none(), paragraph, repeat.Sighting(0, "r2", 0))
/// assert repeat.mark(paragraph, seen, 0) == "[repeated from record r2]"
/// ```
pub fn mark(text: String, seen: Seen, part: Int) -> String {
  units(text)
  |> list.map(fn(unit) {
    case dict.get(seen, words.normalize(unit)) {
      Ok(sighting) if unit != "" ->
        case long_enough(unit) {
          True -> pointer(sighting, part)
          False -> unit
        }
      _ -> unit
    }
  })
  |> string.join("\n")
}

/// Adds every long unit of `text` to `seen`, keeping the first sighting.
///
/// ## Examples
///
/// ```gleam
/// let seen = repeat.remember(repeat.none(), "short", repeat.Sighting(0, "r1", 0))
/// assert seen == repeat.none()
/// ```
pub fn remember(seen: Seen, text: String, at: Sighting) -> Seen {
  list.fold(units(text), seen, fn(table, unit) {
    // Only a long unit is remembered.
    case long_enough(unit) {
      False -> table
      True -> {
        let key = words.normalize(unit)

        // The first sighting of a unit is kept, so a pointer names the oldest record.
        case dict.has_key(table, key) {
          True -> table
          False -> dict.insert(table, key, at)
        }
      }
    }
  })
}

/// Whether a unit has the length at which the rule applies.
fn long_enough(unit: String) -> Bool {
  string.length(words.normalize(unit)) >= insight.repeat_least_chars
}

/// The words that replace a repeated unit.
fn pointer(sighting: Sighting, part: Int) -> String {
  case sighting.part == part {
    True -> "[repeated from record " <> sighting.rid <> "]"
    False -> "[repeated from " <> when.words(sighting.ts) <> "]"
  }
}

/// Cuts a text into paragraphs and list items. A blank line is a unit of its
/// own, so joining the units with a newline gives the text back.
///
/// ## Examples
///
/// ```gleam
/// assert repeat.units("one\ntwo\n\n- a\n- b") == ["one\ntwo", "", "- a", "- b"]
/// ```
pub fn units(text: String) -> List(String) {
  let #(done, current) =
    list.fold(string.split(text, "\n"), #([], []), fn(state, line) {
      let #(done, current) = state

      // A blank line ends a unit and is a unit of its own.
      case string.trim(line) {
        "" -> #(["", ..flush(current, done)], [])
        trimmed ->
          case list_item(trimmed) {
            True -> #(flush(current, done), [line])
            False -> #(done, [line, ..current])
          }
      }
    })

  list.reverse(flush(current, done))
}

/// Closes the unit being collected.
fn flush(current: List(String), done: List(String)) -> List(String) {
  case current {
    [] -> done
    _ -> [string.join(list.reverse(current), "\n"), ..done]
  }
}

/// Whether a trimmed line starts a list item: a bullet, or a number with a
/// full stop or bracket.
fn list_item(line: String) -> Bool {
  case string.to_graphemes(line) {
    ["-", " ", ..] | ["*", " ", ..] | ["+", " ", ..] -> True
    graphemes -> numbered(graphemes, 0)
  }
}

/// Whether the graphemes are digits, then `.` or `)`, then a space.
fn numbered(graphemes: List(String), digits: Int) -> Bool {
  case graphemes {
    [".", " ", ..] | [")", " ", ..] -> digits > 0
    [first, ..rest] ->
      case int.parse(first) {
        Ok(_) -> digits < 4 && numbered(rest, digits + 1)
        Error(Nil) -> False
      }
    [] -> False
  }
}
