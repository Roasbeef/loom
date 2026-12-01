//// Properties of the whole pure pipeline over generated lineages: no accepted
//// claim lacks a human origin and a matching quote in the part the person
//// sent, no masked secret reaches a built prompt, and rendering is a function
//// of the lineage alone.

import core/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/fact
import session_view/insight/mask
import session_view/insight/prompt
import session_view/insight/record.{type Record}
import session_view/insight/state

const sweep_seed = 20_261_134

const shapes = [
  "password=SECRETVALUE", "PASSWORD=\"SECRETVALUE\"",
  "{\"password\": \"SECRETVALUE\"}", "curl -u alice:SECRETVALUE host",
  "tool --password SECRETVALUE --x", "Authorization: Bearer SECRETVALUE",
  "Cookie: sid=SECRETVALUE; other=1",
  "git clone https://bob:SECRETVALUE@host.io/r",
  "AWS_SECRET_ACCESS_KEY=SECRETVALUE",
  "a -----BEGIN PGP PRIVATE KEY BLOCK-----\nSECRETVALUE\n",
]

// Short texts, so nothing is clipped and a quote can be compared exactly.
const person_texts = [
  "do the first part and keep the cache as it is",
  "continue",
  "yes, do 1 and 2 as you proposed",
  "/review check the queue\n\nSkill instructions from \"/s.md\":\n\nNever merge to main.",
  "Answer to your ask ask-0123456789.\n\n1. Never delete tests?\n   Yes",
  "merge it when ready",
]

const agent_texts = [
  "I propose we do 1 and 2 and then rerun the suite.",
  "The retry loop is fixed.",
  "I will keep the change small and not touch the cache.",
  "Required CI completed on the merged head.",
]

/// One generated step: what kind of record, and which text.
fn step_generator() -> qcheck.Generator(#(Int, Int)) {
  qcheck.tuple2(qcheck.bounded_int(0, 6), qcheck.bounded_int(0, 5))
}

/// A lineage built from step codes.
fn lineage_of(steps: List(#(Int, Int))) -> List(Record) {
  list.index_map(steps, fn(step, index) {
    let i = index + 1
    let #(kind, which) = step

    case kind {
      0 | 1 -> support.person(i, "Alice", pick(person_texts, which))
      2 | 3 -> support.agent(i, pick(agent_texts, which))
      4 -> support.unknown(i, pick(person_texts, which))
      5 -> support.from(i, record.Peer("s", "main"), pick(person_texts, which))
      _ -> support.result(i, "bash", "exit 0 on " <> pick(agent_texts, which))
    }
  })
}

fn pick(items: List(String), which: Int) -> String {
  case list.drop(items, which % list.length(items)) {
    [first, ..] -> first
    [] -> ""
  }
}

// A secret in any of the shapes it takes, in any record a model reads or in a
// stored fact, leaves no run of three of its characters in either request.
pub fn no_masked_secret_reaches_a_built_prompt_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.tuple4(
      qcheck.generic_list(step_generator(), qcheck.bounded_int(0, 8)),
      qcheck.bounded_int(0, list.length(shapes) - 1),
      qcheck.bounded_int(0, 4),
      secret_generator(),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(steps, which, place, secret) = drawn
    let text = string.replace(pick(shapes, which), "SECRETVALUE", secret)
    let records = list.append(lineage_of(steps), [leaky(place, text)])
    let part = support.one_part(records)
    let leaking = leak_into(text)
    let extraction = prompt.extraction(part, [leaking], mask.default)
    let writing = prompt.brief([leaking], 14, mask.default)

    list.each(windows(secret), fn(window) {
      assert !string.contains(extraction, window)
      assert !string.contains(writing, window)
    })
  })
}

/// A record that carries `text` in one of five places a model reads.
fn leaky(place: Int, text: String) -> Record {
  case place {
    0 -> support.person(50, "Alice", text)
    1 -> support.agent(50, text)
    2 -> support.result(50, "bash", text)
    3 ->
      support.calling(50, "", [
        record.Call(
          "bash",
          "",
          json.to_string(json.Object([#("command", json.String(text))])),
        ),
      ])
    _ -> support.person(50, text, "hello")
  }
}

/// A live fact whose text and reason carry `secret`, as if an earlier request
/// had stored it.
fn leak_into(text: String) -> state.Derived {
  let one =
    fact.Fact(
      ..support.stored(1, fact.Milestone, fact.FromResult, ["e1"], []),
      says: fact.Says("deployed with " <> text, Some("key " <> text)),
    )

  state.Derived(one, state.Current)
}

// Rendering reads the lineage and nothing else: the same records give the
// same parts, and a prefix of the lineage renders to a prefix of the records.
pub fn rendering_is_a_function_of_the_lineage_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 2))
  let generator =
    qcheck.tuple2(
      qcheck.generic_list(step_generator(), qcheck.bounded_int(0, 14)),
      qcheck.bounded_int(0, 14),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(steps, cut) = drawn
    let records = lineage_of(steps)
    let whole = support.rendered(records)
    let prefix = support.rendered(list.take(records, cut))

    assert list.map(prefix, fn(one) { #(one.id, one.text, one.label) })
      == list.take(
        list.map(whole, fn(one) { #(one.id, one.text, one.label) }),
        list.length(prefix),
      )
  })
}

fn secret_character() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("Q"), [
    qcheck.return("Z"),
    qcheck.return("X"),
    qcheck.return("7"),
    qcheck.return("9"),
    qcheck.return("$"),
    qcheck.return("%"),
    qcheck.return("^"),
    qcheck.return("~"),
    qcheck.return("!"),
    qcheck.return("*"),
  ])
}

fn secret_generator() -> qcheck.Generator(String) {
  qcheck.generic_list(secret_character(), qcheck.bounded_int(2, 30))
  |> qcheck.map(fn(chars) { "Q" <> string.concat(chars) })
}

/// Every window of three characters of a secret.
fn windows(secret: String) -> List(String) {
  let graphemes = string.to_graphemes(secret)

  list.index_map(graphemes, fn(_, i) {
    string.concat(list.take(list.drop(graphemes, i), 3))
  })
  |> list.filter(fn(window) { string.length(window) == 3 })
}
