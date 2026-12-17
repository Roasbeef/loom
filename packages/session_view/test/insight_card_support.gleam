//// Builders and an independent oracle for the card tests.
////
//// The oracle works from a generated list of `Item`s, never from the cards
//// that `card.build` made, and it writes its own sort keys as padded strings
//// where the code under test compares integers. It does not call `card`,
//// `fit` or `open_now`. This module has no `_test` suffix, so the test runner
//// does not treat it as a suite.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck
import session_view/insight/brief
import session_view/insight/fact
import session_view/insight/input.{type Input}
import session_view/insight/mark.{type Place}
import session_view/insight/state

/// The reader's principal id in generated sessions.
pub const reader_id = "p0"

/// The reader's principal in generated sessions.
pub fn reader() -> input.Principal {
  let assert Ok(one) = input.principal(reader_id)
    as "the reader's id is not empty"

  one
}

/// Whether a line item is under "Open or untested" and cites an open fact, so
/// that its card is an open blocker or caveat. A line there whose facts are all
/// closed is settled.
pub fn open_line(item: Item) -> Bool {
  section_of(item) == brief.Open && item.c >= 2
}

/// One generated item. `kind` picks what it is, and the other numbers vary it.
pub type Item {
  Item(kind: Int, a: Int, b: Int, c: Int)
}

/// A generator of items.
pub fn item_generator() -> qcheck.Generator(Item) {
  qcheck.map4(
    qcheck.bounded_int(0, 4),
    qcheck.bounded_int(0, 9),
    qcheck.bounded_int(0, 5),
    qcheck.bounded_int(0, 3),
    Item,
  )
}

/// A generator of sessions: 0 to 14 items.
pub fn items_generator() -> qcheck.Generator(List(Item)) {
  qcheck.generic_list(item_generator(), qcheck.bounded_int(0, 14))
}

/// A generator of places: none, a mark that a rewind reset (for the one value
/// 201), or a sequence from 0 to 200.
pub fn mark_generator() -> qcheck.Generator(Place) {
  qcheck.map(qcheck.bounded_int(-1, 201), fn(n) {
    case n < 0, n > 200 {
      True, _ -> mark.NoMark
      False, True -> mark.Rewound
      False, False -> mark.Marked(mark.Mark(n, 0))
    }
  })
}

/// The position of item `i`. Every item has its own sequence, so the order of
/// two cards is never a tie.
pub fn seq_of(i: Int, item: Item) -> Int {
  item.a * 20 + i + 1
}

/// A position for a sequence.
pub fn at(seq: Int) -> input.Position {
  input.Position(seq, 1000 + seq)
}

/// The principal an item names.
pub fn principal_of(item: Item) -> String {
  "p" <> int.to_string(item.c % 3)
}

/// The name an item gives its principal. A principal can be drawn under two
/// names, and the newest message's name stands.
pub fn name_of(item: Item) -> String {
  let base = case item.c % 3 {
    0 -> "Zed"
    _ -> "Amy"
  }

  case item.b % 2 {
    0 -> base
    _ -> base <> "-b"
  }
}

/// The section of a line item.
pub fn section_of(item: Item) -> brief.Section {
  case { item.a + item.b } % 5 {
    0 -> brief.Where
    1 -> brief.Decisions
    2 -> brief.Results
    3 -> brief.Open
    _ -> brief.Changes
  }
}

/// What a line item cites.
pub fn cites_of(item: Item) -> List(input.Cite) {
  case item.c {
    0 -> []
    1 -> [input.Cite(fact.Milestone, input.NotOpen)]
    2 -> [input.Cite(fact.Blocker, input.StillOpen)]
    _ -> [
      input.Cite(fact.Caveat, input.StillOpen),
      input.Cite(fact.Milestone, input.NotOpen),
    ]
  }
}

/// Whether a session built from these items has a brief.
pub fn has_brief(items: List(Item)) -> Bool {
  list.length(items) % 3 != 0
}

/// The brief's write time in generated sessions.
pub const brief_at = 777

/// The input of a session. Lines need a brief, so they are left out when the
/// session has none.
pub fn input_of(items: List(Item)) -> Input {
  let indexed = list.index_map(items, fn(item, i) { #(i, item) })
  let lines =
    list.filter_map(indexed, fn(pair) {
      case pair.1.kind {
        0 -> Ok(line(pair.0, pair.1))
        _ -> Error(Nil)
      }
    })
  let brief = case has_brief(items) {
    True -> Some(input.Written(brief_at, 1, None, lines))
    False -> None
  }

  input.Input(
    brief:,
    rows: list.filter_map(indexed, row),
    claims: list.filter_map(indexed, claim),
    answers: list.filter_map(indexed, answer),
    gaps: list.filter_map(indexed, gap),
    harness: state.Counts(list.length(items) % 7, list.length(items) % 3),
    newer: newer_of(indexed),
  )
}

fn line(i: Int, item: Item) -> input.Line {
  input.Line(
    section_of(item),
    i + 1,
    "line " <> int.to_string(i),
    cites_of(item),
    at(seq_of(i, item)),
    input.Current,
    0,
  )
}

/// Whether a row item has its words withheld.
pub fn withheld(item: Item) -> Bool {
  item.b % 3 == 0
}

fn row(pair: #(Int, Item)) -> Result(input.Row, Nil) {
  let #(i, item) = pair

  case item.kind {
    1 ->
      Ok(input.Row(
        fact: i + 1,
        problem: case item.b % 2 {
          0 -> input.OpenBlocker
          _ -> input.OpenCaveat
        },
        says: case withheld(item) {
          True -> fact.Withheld(fact.ByAgent)
          False -> fact.Says("row text " <> int.to_string(i), None)
        },
        quote: "row quote " <> int.to_string(i),
        settlement: case item.c {
          0 -> input.Unsettled
          1 -> input.AgentSaysSettled(i)
          _ -> input.SettlementCorrected(i, i + 1)
        },
        place: at(seq_of(i, item)),
        author: None,
      ))
    _ -> Error(Nil)
  }
}

fn claim(pair: #(Int, Item)) -> Result(input.Said, Nil) {
  let #(i, item) = pair

  case item.kind {
    2 ->
      Ok(input.Said(
        fact.Claim(
          n: i + 1,
          act: case item.b % 6 {
            0 -> fact.Asked
            1 -> fact.Chose
            2 -> fact.Approved
            3 -> fact.Limited
            4 -> fact.RuledOut
            _ -> fact.Corrected
          },
          text: "claim text " <> int.to_string(i),
          principal: principal_of(item),
          name: name_of(item),
          message: "m" <> int.to_string(i),
          quote: "claim quote " <> int.to_string(i),
          accepts: None,
          at: 1000 + seq_of(i, item),
        ),
        at(seq_of(i, item)),
      ))
    _ -> Error(Nil)
  }
}

fn answer(pair: #(Int, Item)) -> Result(input.Answer, Nil) {
  let #(i, item) = pair

  case item.kind {
    3 ->
      Ok(input.Answer(
        "ask-" <> pad(i),
        principal_of(item),
        name_of(item),
        "question " <> int.to_string(i),
        "answer " <> int.to_string(i),
        at(seq_of(i, item)),
      ))
    _ -> Error(Nil)
  }
}

fn gap(pair: #(Int, Item)) -> Result(input.Gap, Nil) {
  let #(i, item) = pair

  case item.kind {
    4 ->
      Ok(input.Gap(
        seq_of(i, item) - 5,
        seq_of(i, item),
        at(seq_of(i, item)),
        None,
      ))
    _ -> Error(Nil)
  }
}

/// The facts newer than the brief that no card shows: one for each item whose
/// `b` is 0. A fact with a row is not in the list, as `assemble` leaves it out.
pub fn newer_of(indexed: List(#(Int, Item))) -> List(Int) {
  list.filter_map(indexed, fn(pair) {
    case { pair.1 }.b {
      0 -> Ok(1000 + pair.0)
      _ -> Error(Nil)
    }
  })
}

/// How many facts newer than the brief no card shows.
pub fn expected_newer(items: List(Item)) -> Int {
  list.count(items, fn(item) { item.b == 0 })
}

/// A number as six digits, so that strings sort as numbers.
pub fn pad(n: Int) -> String {
  string.pad_start(int.to_string(n), 6, "0")
}

/// The input with every list reordered: some reversed, some rotated.
pub fn shuffled(one: Input, turn: Int) -> Input {
  let move = fn(items: List(a)) -> List(a) {
    let rest = list.drop(items, turn)
    let start = list.take(items, turn)

    list.reverse(list.append(rest, start))
  }

  input.Input(
    brief: option.map(one.brief, fn(written) {
      input.Written(..written, lines: move(written.lines))
    }),
    rows: move(one.rows),
    claims: move(one.claims),
    answers: move(one.answers),
    gaps: move(one.gaps),
    harness: one.harness,
    newer: move(one.newer),
  )
}

// ---------------------------------------------------------------- the oracle

/// What the oracle expects of one item: its card's key string for ordering, its
/// reference as a string, and whether it is new.
pub type Expected {
  Expected(order: String, ref: String, seq: Int)
}

/// The cards the oracle expects, in drawing order. A session with no brief has
/// no line cards. Counts are added by `expected_counts`.
pub fn expected(items: List(Item)) -> List(Expected) {
  let indexed = list.index_map(items, fn(item, i) { #(i, item) })
  let names = newest_names(indexed)
  let from_items =
    list.filter_map(indexed, fn(pair) {
      let #(i, item) = pair
      let seq = seq_of(i, item)

      case item.kind {
        0 ->
          case has_brief(items) {
            True -> Ok(line_expected(i, item, seq))
            False -> Error(Nil)
          }
        1 -> Ok(row_expected(i, item, seq))
        2 ->
          Ok(person_expected("c" <> int.to_string(i + 1), i, item, seq, names))
        3 -> Ok(person_expected("a:ask-" <> pad(i), i, item, seq, names))
        _ -> Ok(gap_expected(i, seq))
      }
    })
  let counts = count_expected(list.length(items))

  list.append(from_items, counts)
  |> list.sort(fn(a, b) { string.compare(a.order, b.order) })
}

fn line_expected(i: Int, item: Item, seq: Int) -> Expected {
  let section = section_of(item)
  let #(group, sub, letter) = case section {
    brief.Where -> #("1", "0", "w")
    brief.Decisions -> #("3", "0", "d")
    brief.Results -> #("2", "0", "r")
    brief.Open -> #("2", "1", "o")
    brief.Changes -> #("4", "0", "c")
  }

  Expected(
    group <> "|" <> sub <> "|" <> pad(i + 1),
    "b" <> int.to_string(brief_at) <> "." <> letter <> int.to_string(i + 1),
    seq,
  )
}

fn row_expected(i: Int, item: Item, seq: Int) -> Expected {
  let order = case withheld(item) {
    True -> "0|0|" <> pad(i + 1)
    False -> "2|2|" <> pad(i + 1)
  }

  Expected(order, "f" <> int.to_string(i + 1), seq)
}

/// A claim or an answer: the reader's first, then other people by drawn name
/// and principal, newest first.
fn person_expected(
  ref: String,
  i: Int,
  item: Item,
  seq: Int,
  names: List(#(String, String)),
) -> Expected {
  let principal = principal_of(item)
  let drawn = case list.key_find(names, principal) {
    Ok(name) -> name
    Error(Nil) -> ""
  }
  // A space sorts before every character a name holds, so a name that is a
  // prefix of another comes first, as it does by code point.
  let order = case principal == reader_id {
    True -> "5   " <> pad(999_999 - seq) <> " " <> int.to_string(i)
    False ->
      "6 "
      <> drawn
      <> " "
      <> principal
      <> " "
      <> pad(999_999 - seq)
      <> " "
      <> int.to_string(i)
  }

  Expected(order, ref, seq)
}

fn gap_expected(i: Int, seq: Int) -> Expected {
  Expected("7|0|" <> pad(999_999 - seq), "g" <> int.to_string(seq), seq)
  |> fn(one) { Expected(..one, order: one.order <> "|" <> pad(i)) }
}

/// The count cards the oracle expects. Zero counts make no card.
fn count_expected(total: Int) -> List(Expected) {
  let failed = case total % 7 {
    0 -> []
    _ -> [Expected("7|1|0", "h:failed", 0)]
  }
  let continues = case total % 3 {
    0 -> []
    _ -> [Expected("7|1|1", "h:continues", 0)]
  }

  list.append(failed, continues)
}

/// The name each principal is drawn as: the name on its newest message.
fn newest_names(indexed: List(#(Int, Item))) -> List(#(String, String)) {
  let people =
    list.filter(indexed, fn(pair) { pair.1.kind == 2 || pair.1.kind == 3 })

  list.map(["p0", "p1", "p2"], fn(principal) {
    let mine =
      list.filter(people, fn(pair) { principal_of(pair.1) == principal })
    let newest =
      list.fold(mine, #(-1, ""), fn(best, pair) {
        let seq = seq_of(pair.0, pair.1)

        case seq > best.0 {
          True -> #(seq, name_of(pair.1))
          False -> best
        }
      })

    #(principal, newest.1)
  })
}
