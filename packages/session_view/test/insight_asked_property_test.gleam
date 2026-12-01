//// Properties of the ask-answer choice over generated histories that mix
//// genuine answers with near misses. The oracle works on the raw records and
//// the stored values and writes the delivered text itself, so it never calls
//// `asked` or `attention_answer.prompt_text` to decide what a delivery is.

import core/attention.{type Value, No, Picked, Yes}
import gleam/int
import gleam/list
import insight_asked_support as support
import insight_support as base
import qcheck
import session_view/insight/asked
import session_view/insight/record.{type Record}

const sweep_seed = 20_261_207

const owner = "owner-1"

const first = "ask-00000000a1"

const second = "ask-00000000b2"

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(sweep_seed + offset))
}

/// The stored values of one ask: a yes or no, and one of three labels.
type Choice {
  Choice(yes: Bool, label: Int)
}

/// One item of a history: what it is, and which ask it is about.
type Item {
  Item(kind: Int, ask: Int, which: Int)
}

fn choice_generator() -> qcheck.Generator(Choice) {
  qcheck.map2(qcheck.bool(), qcheck.bounded_int(0, 2), Choice)
}

fn item_generator() -> qcheck.Generator(Item) {
  qcheck.map3(
    qcheck.bounded_int(0, 7),
    qcheck.bounded_int(0, 1),
    qcheck.bounded_int(0, 1_000_000),
    Item,
  )
}

fn history_generator() -> qcheck.Generator(List(Item)) {
  qcheck.generic_list(item_generator(), qcheck.bounded_int(0, 14))
}

/// The ids of the two asks, by position.
fn id_of(which: Int) -> String {
  case which {
    0 -> first
    _ -> second
  }
}

fn label_of(index: Int) -> String {
  case index {
    0 -> "a"
    1 -> "b"
    _ -> "c"
  }
}

fn values_of(choice: Choice) -> List(#(String, Value)) {
  let confirm = case choice.yes {
    True -> Yes
    False -> No
  }

  [#("q1", confirm), #("q2", Picked(label_of(choice.label)))]
}

/// The two stored asks, each answered by the owner.
fn asks(choices: #(Choice, Choice)) -> List(attention.Ask) {
  [
    support.answered(support.ask(first), values_of(choices.0), owner),
    support.answered(support.ask(second), values_of(choices.1), owner),
  ]
}

/// The text the daemon delivers for these values, written out here.
fn delivered(which: Int, choice: Choice) -> String {
  let words = case choice.yes {
    True -> "Yes"
    False -> "No"
  }

  "Answer to your ask "
  <> id_of(which)
  <> ".\n\n1. Retry?\n   "
  <> words
  <> "\n\n2. Branch?\n   \""
  <> label_of(choice.label)
  <> "\""
}

fn flipped(choice: Choice) -> Choice {
  Choice(..choice, yes: !choice.yes)
}

/// Whether a kind of item is a genuine delivery of the ask's stored answer.
fn is_genuine(kind: Int) -> Bool {
  kind == 0 || kind == 1
}

/// The record an item makes, with an id that does not depend on its place.
fn record_of(item: Item, at: Int, choices: #(Choice, Choice)) -> Record {
  let choice = case item.ask {
    0 -> choices.0
    _ -> choices.1
  }
  let text = delivered(item.ask, choice)
  let id = "m" <> int.to_string(item.which)
  let made = case item.kind {
    0 -> support.said(at, owner, "Amy", [text])
    1 -> support.said(at, owner, "Another name", [text])
    2 -> support.said(at, "owner-2", "Amy", [text])
    3 -> support.said(at, owner, "Amy", [text <> " "])
    4 -> support.said(at, owner, "Amy", [text, "and never merge"])
    5 -> support.said(at, owner, "Amy", [delivered(item.ask, flipped(choice))])
    6 -> base.agent(at, text)
    _ -> support.said(at, owner, "Amy", ["note: " <> text])
  }

  record.Record(..made, id: id)
}

/// Gives each item of a history an id of its own, kept when other items are
/// added around it.
fn numbered(items: List(Item)) -> List(Item) {
  list.index_map(items, fn(item, index) { Item(..item, which: index) })
}

/// Makes records from items, each in the place it holds in the list.
fn records_of(items: List(Item), choices: #(Choice, Choice)) -> List(Record) {
  list.index_map(items, fn(item, index) { record_of(item, index + 1, choices) })
}

/// What the oracle says each ask's message is: the newest genuine record.
fn expected(
  items: List(Item),
  choices: #(Choice, Choice),
) -> List(#(String, String)) {
  let records = records_of(items, choices)
  let pairs = list.zip(items, records)

  [0, 1]
  |> list.filter_map(fn(which) {
    pairs
    |> list.reverse
    |> list.find(fn(pair) {
      { pair.0 }.ask == which && is_genuine({ pair.0 }.kind)
    })
    |> result_map(fn(pair) { #(id_of(which), { pair.1 }.id) })
  })
}

fn result_map(found: Result(a, Nil), with: fn(a) -> b) -> Result(b, Nil) {
  case found {
    Ok(value) -> Ok(with(value))
    Error(Nil) -> Error(Nil)
  }
}

fn chosen_pairs(got: asked.Asked) -> List(#(String, String)) {
  list.map(got.chosen, fn(one) { #(one.ask, one.message) })
}

// Each ask has at most one row, it is the oracle's newest genuine delivery, and
// that message carries the stored principal and exactly the stored text.
pub fn the_row_is_the_newest_genuine_delivery_test() {
  qcheck.run(
    config(1),
    qcheck.tuple3(history_generator(), choice_generator(), choice_generator()),
    fn(drawn) {
      let #(drawn_items, one, two) = drawn
      let items = numbered(drawn_items)
      let choices = #(one, two)
      let records = records_of(items, choices)
      let got = asked.of(asks(choices), records)

      assert chosen_pairs(got) == expected(items, choices)

      list.each(got.chosen, fn(row) {
        let assert Ok(found) = list.find(records, fn(r) { r.id == row.message })
          as "the chosen message is in the history"
        let which = case row.ask == first {
          True -> 0
          False -> 1
        }
        let choice = case which {
          0 -> one
          _ -> two
        }

        assert row.principal == owner
        assert found.body
          == record.Said(record.Human(owner, row.name), [
            delivered(which, choice),
          ])
      })
    },
  )
}

// Adding a near miss anywhere in the history never changes the result.
pub fn a_near_miss_changes_nothing_test() {
  qcheck.run(
    config(2),
    qcheck.tuple4(
      history_generator(),
      choice_generator(),
      choice_generator(),
      qcheck.tuple3(
        qcheck.bounded_int(2, 7),
        qcheck.bounded_int(0, 1),
        qcheck.bounded_int(0, 14),
      ),
    ),
    fn(drawn) {
      let #(drawn_items, one, two, miss) = drawn
      let items = numbered(drawn_items)
      let choices = #(one, two)
      let #(kind, which, place) = miss
      let near = Item(kind, which, 999_999)
      let #(before, after) = list.split(items, place)
      let more = list.flatten([before, [near], after])

      assert asked.of(asks(choices), records_of(more, choices))
        == asked.of(asks(choices), records_of(items, choices))
    },
  )
}

// Adding a newer genuine answer moves the row to it.
pub fn a_newer_genuine_answer_takes_over_test() {
  qcheck.run(
    config(3),
    qcheck.tuple4(
      history_generator(),
      choice_generator(),
      choice_generator(),
      qcheck.bounded_int(0, 1),
    ),
    fn(drawn) {
      let #(drawn_items, one, two, which) = drawn
      let choices = #(one, two)
      let more = list.append(numbered(drawn_items), [Item(0, which, 999_999)])
      let got = asked.of(asks(choices), records_of(more, choices))

      assert list.key_find(chosen_pairs(got), id_of(which)) == Ok("m999999")
    },
  )
}

// The asks arrive in any order and the result is the same.
pub fn the_order_of_the_asks_does_not_matter_test() {
  qcheck.run(
    config(4),
    qcheck.tuple3(history_generator(), choice_generator(), choice_generator()),
    fn(drawn) {
      let #(drawn_items, one, two) = drawn
      let choices = #(one, two)
      let records = records_of(numbered(drawn_items), choices)

      assert asked.of(asks(choices), records)
        == asked.of(list.reverse(asks(choices)), records)
    },
  )
}
