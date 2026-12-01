//// Properties of the whole pure pipeline over generated lineages: no accepted
//// claim lacks a human origin and a matching quote in the part the person
//// sent, no masked secret reaches a built prompt, and rendering is a function
//// of the lineage alone.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/answer
import session_view/insight/fact
import session_view/insight/mask
import session_view/insight/prompt
import session_view/insight/record.{type Record}
import session_view/insight/render
import session_view/insight/sent
import session_view/insight/state
import session_view/insight/validate
import session_view/insight/words

const sweep_seed = 20_261_134

const secrets = [
  "sk-live0123456789abcdefABCDEF", "ghp_0123456789abcdefABCDEF0123",
  "AKIA0123456789ABCDEF", "xoxb-0123456789-abcdef",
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

/// A claim a model might write about rendered record `index`.
fn claim_for(
  rendered: List(render.Rendered),
  pick_at: #(Int, Int, Int),
) -> answer.ClaimItem {
  let #(index, quote_mode, accepts_mode) = pick_at
  let target = case list.drop(rendered, index) {
    [one, ..] -> one.text
    [] -> "nothing at all"
  }
  let before = case list.drop(rendered, index - 1) {
    [one, ..] if index > 0 -> string.slice(one.text, 0, 12)
    _ -> "no record before it"
  }
  let quote = case quote_mode {
    0 -> target
    1 -> string.slice(target, 0, 12)
    _ -> "zzzzzzzzzzzz not anywhere"
  }
  let accepts = case accepts_mode {
    0 -> None
    1 -> Some(before)
    _ -> Some("never said by anyone")
  }

  support.claim_item(
    "approved",
    "approved something",
    "r" <> int.to_string(index + 1),
    quote,
    accepts,
  )
}

// No claim is accepted unless a person's origin sent the message, the quote
// is inside the part they sent, and `accepts` is in the nearest agent message
// before it.
pub fn no_accepted_claim_lacks_a_human_origin_and_a_matching_quote_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(400)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let picks =
    qcheck.generic_list(
      qcheck.tuple3(
        qcheck.bounded_int(0, 11),
        qcheck.bounded_int(0, 2),
        qcheck.bounded_int(0, 2),
      ),
      qcheck.bounded_int(0, 6),
    )
  let generator =
    qcheck.tuple2(
      qcheck.generic_list(step_generator(), qcheck.bounded_int(0, 12)),
      picks,
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(steps, wanted) = drawn
    let records = lineage_of(steps)
    let part = support.one_part(records)
    let items = list.map(wanted, claim_for(part.records, _))
    let done =
      validate.extract(
        answer.Extract([], items, 0),
        part,
        validate.Context(1, 1, set.new(), []),
      )

    list.each(done.claims, fn(accepted) {
      let assert Ok(source) =
        list.find(records, fn(one) { one.id == accepted.message })

      // A human origin sent it.
      assert case source.body {
        record.Said(record.Human(..), _) -> True
        _ -> False
      }

      // The quote is inside the part the person sent, computed here from the
      // raw text with the same reduction.
      let assert record.Said(_, [text]) = source.body
      let kept = mask.text(mask.default, sent.words(sent.of_text(text)))

      assert words.contains_quote(kept, accepted.quote)

      // An accepted proposal is in the nearest earlier agent message with
      // prose, and that message is the one the claim records.
      case accepted.accepts {
        None -> Nil
        Some(proposal) -> {
          let earlier =
            list.take_while(records, fn(one) { one.id != accepted.message })
          let nearest =
            list.filter(earlier, fn(one) {
              case one.body {
                record.Responded(text:, ..) -> string.trim(text) != ""
                _ -> False
              }
            })
            |> list.last
          let assert Ok(agent) = nearest

          assert agent.id == proposal.entry
          assert case agent.body {
            record.Responded(text:, ..) ->
              words.contains_quote(text, proposal.quote)
            _ -> False
          }
        }
      }
    })
  })
}

// Any record that could be rendered with a secret in it, and any fact that
// carries one, leaves no secret in either request.
pub fn no_masked_secret_reaches_a_built_prompt_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.tuple3(
      qcheck.generic_list(step_generator(), qcheck.bounded_int(0, 8)),
      qcheck.bounded_int(0, list.length(secrets) - 1),
      qcheck.bounded_int(0, 4),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(steps, which, place) = drawn
    let secret = pick(secrets, which)
    let records = list.append(lineage_of(steps), [leaky(place, secret)])
    let part = support.one_part(records)
    let leaking = leak_into(secret)
    let extraction = prompt.extraction(part, [leaking], mask.default)
    let writing = prompt.brief([leaking], 14, mask.default)

    assert !string.contains(extraction, secret)
    assert !string.contains(writing, secret)
  })
}

/// A record that carries `secret` in one of five places a model reads.
fn leaky(place: Int, secret: String) -> Record {
  let text = "see " <> secret <> " in the logs"

  case place {
    0 -> support.person(50, "Alice", text)
    1 -> support.agent(50, text)
    2 -> support.result(50, "bash", text)
    3 ->
      support.calling(50, "", [
        record.Call("bash", "", "{\"command\":\"curl -H " <> secret <> "\"}"),
      ])
    _ -> support.person(50, secret, "hello")
  }
}

/// A live fact whose text and reason carry `secret`, as if an earlier request
/// had stored it.
fn leak_into(secret: String) -> state.Derived {
  let one =
    fact.Fact(
      ..support.stored(1, fact.Milestone, fact.FromResult, ["e1"], []),
      says: fact.Says("deployed with " <> secret, Some("key " <> secret)),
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

    assert support.rendered(records) == whole
    assert list.map(prefix, fn(one) { #(one.id, one.text, one.label) })
      == list.take(
        list.map(whole, fn(one) { #(one.id, one.text, one.label) }),
        list.length(prefix),
      )
  })
}

// A person's message never has text in it that the sent-part function removed.
pub fn rendered_person_text_is_the_sent_part_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 3))

  qcheck.run(
    config,
    qcheck.generic_list(step_generator(), qcheck.bounded_int(0, 10)),
    fn(steps) {
      let records = lineage_of(steps)

      list.each(support.rendered(records), fn(one) {
        case one.label {
          render.Person(..) -> {
            let assert Ok(source) = list.find(records, fn(r) { r.id == one.id })
            let assert record.Said(_, [text]) = source.body

            assert one.claimable
              == mask.text(mask.default, sent.words(sent.of_text(text)))
            assert !string.contains(one.text, "Never merge to main")
          }
          _ -> Nil
        }
      })
    },
  )
}
