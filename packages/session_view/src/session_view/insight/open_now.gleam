//// "Open now": one short line for each open item, each pointing to its card.
////
//// The feed can show a strip of short lines above the cards (note 9.1). This
//// module builds the lines that come from cards: the ones that may be waiting
//// on the reader, and the open blockers and caveats. A model-written list shows
//// at most three lines and says how many there are in all, so a session with
//// many open items does not push out the others.
////
//// Lines are read from the cards and added to nothing. They never count as
//// new, because they are not cards, and `card.Counts` does not read them.
////
//// Lines that come from Loom's own records (approvals, asks, stuck strands)
//// are the apps', since this package does not hold those records. `OpenNow`
//// has a place for them, typed by the app (`loom`), which is never cut and
//// holds nothing here.
////
//// ## Flow
////
//// `of_cards` → `listing` → `short`
////
//// 1. `of_cards` picks the cards of each list.
//// 2. `listing` puts the newest first, keeps three and counts them all.
//// 3. `short` cuts a line's words to a few graphemes.

import gleam/int
import gleam/list
import gleam/order
import gleam/string
import session_view/insight/brief
import session_view/insight/card.{type Card, type Kind, type Ref}

/// The most lines of a model-written list that the strip shows.
pub const shown_most = 3

/// The most graphemes in a line's words.
pub const line_graphemes = 120

/// One line, pointing to the card it opens.
pub type Line {
  Line(ref: Ref, kind: Kind, text: String)
}

/// A list of lines: the newest few, and how many there are in all.
pub type Listing {
  Listing(shown: List(Line), total: Int)
}

/// The strip. `loom` is the apps' own lines from Loom's records, in whatever
/// type the app uses.
pub type OpenNow(loom) {
  OpenNow(loom: List(loom), waiting: Listing, problems: Listing)
}

/// A line with the keys it is sorted by: newest first, then drawing order.
type Entry {
  Entry(seq: Int, index: Int, line: Line)
}

/// The lines for a session's cards. The place for Loom's lines is empty.
///
/// ## Examples
///
/// ```gleam
/// let none = open_now.of_cards([])
/// assert none.waiting == open_now.Listing([], 0)
/// ```
pub fn of_cards(cards: List(Card)) -> OpenNow(loom) {
  let entries =
    list.index_map(cards, fn(one, index) { #(index, one) })
    |> list.filter_map(fn(pair) { entry(pair.0, pair.1) })
  let waiting = list.filter(entries, fn(one) { one.0 == Waiting })
  let problems = list.filter(entries, fn(one) { one.0 == Problems })

  OpenNow([], listing(waiting), listing(problems))
}

/// Which list a card is in.
type Which {
  Waiting
  Problems
}

/// The entry of a card, with its list, or nothing when it is in neither.
fn entry(index: Int, one: Card) -> Result(#(Which, Entry), Nil) {
  // The words of a waiting row are its quote, and the others' are their own.
  case one {
    card.Dated(content: card.WaitingCard(quote:, ..), position:, ..) ->
      Ok(#(Waiting, make(index, one, position.seq, quote)))
    card.Dated(content: card.OpenCard(text:, ..), position:, ..)
    | card.Dated(
        content: card.LineCard(section: brief.Open, text:, ..),
        position:,
        ..,
      ) -> Ok(#(Problems, make(index, one, position.seq, text)))

    // Every other card has no line.
    card.Dated(..) | card.Tally(..) -> Error(Nil)
  }
}

/// An entry for a card.
fn make(index: Int, one: Card, seq: Int, words: String) -> Entry {
  Entry(seq, index, Line(card.ref(one), card.kind(one), short(words)))
}

/// The strip with the app's own lines in the place for them.
///
/// ## Examples
///
/// ```gleam
/// let now = open_now.with_loom(open_now.of_cards([]), ["an approval"])
/// assert now.loom == ["an approval"]
/// ```
pub fn with_loom(now: OpenNow(a), loom: List(b)) -> OpenNow(b) {
  OpenNow(loom, now.waiting, now.problems)
}

/// The newest lines, at most `shown_most`, with the number of all of them.
fn listing(entries: List(#(Which, Entry))) -> Listing {
  let sorted =
    list.map(entries, fn(pair) { pair.1 })
    |> list.sort(fn(a, b) {
      int.compare(b.seq, a.seq)
      |> order.lazy_break_tie(fn() { int.compare(a.index, b.index) })
    })

  Listing(
    list.take(sorted, shown_most) |> list.map(fn(one) { one.line }),
    list.length(sorted),
  )
}

/// A line's words, cut to `line_graphemes` with a mark when they were longer.
///
/// ## Examples
///
/// ```gleam
/// assert open_now.short("short") == "short"
/// ```
pub fn short(words: String) -> String {
  case string.length(words) > line_graphemes {
    True -> string.slice(words, 0, line_graphemes - 1) <> "…"
    False -> words
  }
}
