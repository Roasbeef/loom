//// Emoji reactions on a project's messages (protocol-change/152).
////
//// A reaction is a mark somebody left on a message: the owner on anything the
//// router or a worker said, the router and the workers on what the owner said.
//// It says something without saying it in words, so it is never a trigger: no
//// engine event is committed for one, no model turn is spent and no ticket
//// opens. The project actor keeps each as a host record in its ledger, which
//// is what lets a restart read the same marks back, and this module is the
//// pure table those records fold into.
////
//// A reaction names its message by a `Target`, which is either a line of the
//// project's ledger (a post, an answer or a message of the router's in the
//// conversation) or a record of a worker's session (what a worker said in its
//// thread). Both numbers are assigned once and never reused, so a mark cannot
//// move to another message.
////
//// ## Flow
////
//// `parse_target`, `valid_emoji` → `apply` → `on_target` → `to_json`
////                                   ↘ `kept` → `records`
////
//// 1. `parse_target` and `valid_emoji` are the total decoders of the two
////    strings that arrive from a client or a model.
//// 2. `apply` adds or removes one actor's mark, and `has_room` says whether an add
////    would pass the bound on distinct emoji for a message.
//// 3. `on_target` and `to_json` are what a read carries.
//// 4. `kept` drops the marks on messages that retention has dropped, and
////    `records` writes what is left into a snapshot.

import core/json.{type JsonValue}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The most distinct emoji one message holds. An actor adds at most this many,
/// so a model that reacts without end cannot grow the ledger's snapshot or push
/// a conversation page past its frame.
pub const max_distinct = 12

/// The most bytes one emoji is. A family with skin tones is under thirty.
pub const max_emoji_bytes = 40

/// The message a reaction is on.
pub type Target {
  /// A post, an answer or a message in the project's conversation.
  Line(
    /// The ledger line that made it.
    seq: Int,
  )

  /// Something said in a ticket's thread.
  Said(
    /// The ticket whose worker's session holds it.
    ticket: String,
    /// The session record.
    seq: Int,
  )
}

/// Whether a record adds a mark or takes it back.
pub type Change {
  Add
  Remove
}

/// One emoji on one message, with everybody who left it.
pub type Mark {
  Mark(
    /// The emoji.
    emoji: String,
    /// Who left it, first first: `owner`, `router`, or a ticket's id for its
    /// worker.
    by: List(String),
  )
}

/// Every message's marks, in the order each emoji first appeared on it.
pub opaque type Reactions {
  Reactions(marks: Dict(Target, List(Mark)))
}

/// A table with no marks.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.on_target(project_reactions.empty(), Line(1)) == []
/// ```
pub fn empty() -> Reactions {
  Reactions(dict.new())
}

/// The target a word names: `line:<seq>` or `thread:<ticket>:<seq>`.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.parse_target("line:4") == Ok(project_reactions.Line(4))
/// ```
pub fn parse_target(word: String) -> Result(Target, Nil) {
  // The two shapes are the whole grammar.
  case string.split(word, ":") {
    ["line", number] -> positive(number) |> result.map(Line)
    ["thread", ticket, number] -> {
      use <- bool.guard(when: ticket == "", return: Error(Nil))
      positive(number) |> result.map(fn(seq) { Said(ticket:, seq:) })
    }
    _ -> Error(Nil)
  }
}

fn positive(number: String) -> Result(Int, Nil) {
  case int.parse(number) {
    Ok(seq) if seq > 0 -> Ok(seq)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// The word `parse_target` reads back.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.target_word(project_reactions.Said("t-1", 3))
///   == "thread:t-1:3"
/// ```
pub fn target_word(target: Target) -> String {
  case target {
    Line(seq:) -> "line:" <> int.to_string(seq)
    Said(ticket:, seq:) -> "thread:" <> ticket <> ":" <> int.to_string(seq)
  }
}

/// Whether a text is one emoji. It is a single grapheme whose code points are
/// pictographs and the joiners, selectors and tags that shape one, so that a
/// word, a sentence or a control character cannot be drawn as a chip.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.valid_emoji("👀")
/// ```
///
/// ```gleam
/// assert !project_reactions.valid_emoji("eyes")
/// ```
pub fn valid_emoji(text: String) -> Bool {
  let points =
    string.to_utf_codepoints(text)
    |> list.map(string.utf_codepoint_to_int)

  // A grapheme of one code point below the pictographs is a letter or a sign,
  // so at least one point has to be from their ranges.
  string.length(text) == 1
  && string.byte_size(text) <= max_emoji_bytes
  && list.all(points, is_emoji_part)
  && list.any(points, is_pictograph)
}

/// A code point an emoji may hold.
fn is_emoji_part(point: Int) -> Bool {
  // Keycaps start with a digit, `#` or `*`, and the rest are joiners,
  // selectors and tag characters.
  is_pictograph(point)
  || point == 0x23
  || point == 0x2A
  || { point >= 0x30 && point <= 0x39 }
  || point == 0x200D
  || point == 0xFE0F
  || { point >= 0xE0020 && point <= 0xE007F }
}

/// A code point that draws a picture by itself, or with a selector.
fn is_pictograph(point: Int) -> Bool {
  { point >= 0x2194 && point <= 0x2BFF }
  || { point >= 0x1F000 && point <= 0x1FAFF }
  || point == 0x20E3
  || point == 0x203C
  || point == 0x2049
  || point == 0x3030
  || point == 0x303D
  || point == 0x3297
  || point == 0x3299
  || point == 0xA9
  || point == 0xAE
}

/// Whether an add has room: the emoji is on the message already, or the message
/// holds fewer than `max_distinct`.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.has_room(project_reactions.empty(), Line(1), "👍")
/// ```
pub fn has_room(reactions: Reactions, target: Target, emoji: String) -> Bool {
  let marks = on_target(reactions, target)

  list.any(marks, fn(mark) { mark.emoji == emoji })
  || list.length(marks) < max_distinct
}

/// Whether an actor's mark is on a message.
///
/// ## Examples
///
/// ```gleam
/// assert !project_reactions.holds(project_reactions.empty(), Line(1), "owner", "👍")
/// ```
pub fn holds(
  reactions: Reactions,
  target: Target,
  actor: String,
  emoji: String,
) -> Bool {
  list.any(on_target(reactions, target), fn(mark) {
    mark.emoji == emoji && list.contains(mark.by, actor)
  })
}

/// Adds or takes back one actor's mark. A change that is already true leaves
/// the table as it was.
///
/// ## Examples
///
/// ```gleam
/// let added = project_reactions.apply(empty, Line(1), "router", "👀", Add)
/// assert project_reactions.holds(added, Line(1), "router", "👀")
/// ```
pub fn apply(
  reactions: Reactions,
  target: Target,
  actor: String,
  emoji: String,
  change: Change,
) -> Reactions {
  let marks = on_target(reactions, target)

  // The order of the marks is the order each emoji first appeared, which is
  // where a person looks for it again.
  let changed = case change {
    Add ->
      case list.any(marks, fn(mark) { mark.emoji == emoji }) {
        True -> list.map(marks, with_actor(_, actor, emoji))
        False -> list.append(marks, [Mark(emoji:, by: [actor])])
      }
    Remove ->
      list.map(marks, without_actor(_, actor, emoji))
      |> list.filter(fn(mark) { !list.is_empty(mark.by) })
  }

  // A message with no marks left is dropped, so the table holds only marks.
  case changed {
    [] -> Reactions(dict.delete(reactions.marks, target))
    _ -> Reactions(dict.insert(reactions.marks, target, changed))
  }
}

fn with_actor(mark: Mark, actor: String, emoji: String) -> Mark {
  case mark.emoji == emoji && !list.contains(mark.by, actor) {
    True -> Mark(..mark, by: list.append(mark.by, [actor]))
    False -> mark
  }
}

fn without_actor(mark: Mark, actor: String, emoji: String) -> Mark {
  case mark.emoji == emoji {
    True -> Mark(..mark, by: list.filter(mark.by, fn(each) { each != actor }))
    False -> mark
  }
}

/// The marks on a message, in order.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.on_target(project_reactions.empty(), Line(9)) == []
/// ```
pub fn on_target(reactions: Reactions, target: Target) -> List(Mark) {
  dict.get(reactions.marks, target) |> result.unwrap([])
}

/// The marks in a ticket's thread, by session record, oldest first.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.in_thread(project_reactions.empty(), "t-1") == []
/// ```
pub fn in_thread(
  reactions: Reactions,
  ticket: String,
) -> List(#(Int, List(Mark))) {
  dict.to_list(reactions.marks)
  |> list.filter_map(fn(entry) {
    case entry.0 {
      Said(ticket: found, seq:) if found == ticket -> Ok(#(seq, entry.1))
      Said(..) | Line(..) -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
}

/// Marks as a read carries them.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.to_json([]) == json.Array([])
/// ```
pub fn to_json(marks: List(Mark)) -> JsonValue {
  json.Array(
    list.map(marks, fn(mark) {
      json.Object([
        #("emoji", json.String(mark.emoji)),
        #("by", json.Array(list.map(mark.by, json.String))),
      ])
    }),
  )
}

/// The table without the messages `alive` no longer answers for.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.kept(reactions, fn(_) { True }) == reactions
/// ```
pub fn kept(reactions: Reactions, alive: fn(Target) -> Bool) -> Reactions {
  Reactions(dict.filter(reactions.marks, fn(target, _) { alive(target) }))
}

/// Every mark as the adds that would rebuild it, which is what a snapshot
/// keeps in place of the lines a compaction deletes.
///
/// ## Examples
///
/// ```gleam
/// assert project_reactions.records(project_reactions.empty()) == []
/// ```
pub fn records(reactions: Reactions) -> List(#(Target, String, String)) {
  dict.to_list(reactions.marks)
  |> list.sort(fn(a, b) { string.compare(target_word(a.0), target_word(b.0)) })
  |> list.flat_map(fn(entry) {
    list.flat_map(entry.1, fn(mark) {
      list.map(mark.by, fn(actor) { #(entry.0, actor, mark.emoji) })
    })
  })
}
