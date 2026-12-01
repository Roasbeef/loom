//// The claim rule checked against an oracle that does not call the code it
//// checks. Each message is built together with the exact part its person
//// typed and the harness text added around it, so the expected answer is known
//// by construction: a claim may be accepted only if its message came from a
//// human origin, its quote is inside what that person typed, and it holds no
//// word the harness added. The test never calls `sent` or `mask`.

import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import insight_support as support
import qcheck
import session_view/insight/answer
import session_view/insight/fact
import session_view/insight/record.{type Record}
import session_view/insight/render
import session_view/insight/validate

const sweep_seed = 20_261_150

/// What a message is made of: who typed it, what they typed, and what the
/// harness added.
type Made {
  Made(
    principal: String,
    typed: String,
    blocks: List(String),
    harness_word: String,
  )
}

fn typed_text(which: Int) -> String {
  case which % 4 {
    0 -> "please keep the cache layer exactly as it is for now"
    1 -> "do the first part and then rerun the whole suite twice"
    // A long message that is clipped when it renders.
    2 ->
      string.repeat("alpha beta gamma delta ", 120)
      <> "tail words of the long note"
    _ -> "ship it when the checks are green on the final commit"
  }
}

/// A message of one kind. Kind 0 is plain, 1 carries a skill document, 2 an
/// attached block, 3 is an answer to an ask with no typed words.
fn made(who: Int, which: Int, kind: Int) -> Made {
  let principal = "principal-" <> int.to_string(who % 3)
  let typed = typed_text(which)

  case kind % 4 {
    0 -> Made(principal, typed, [typed], "")
    1 ->
      Made(
        principal,
        typed,
        [
          typed
          <> "\n\nSkill instructions from \"s.md\":\n\nHARNESSWORDS never merge anything",
        ],
        "HARNESSWORDS",
      )
    2 ->
      Made(
        principal,
        typed,
        [typed, "Attached file:///x.txt:\n\nATTACHEDWORDS secret plans"],
        "ATTACHEDWORDS",
      )
    _ ->
      Made(
        principal,
        "",
        ["Answer to your ask ask-0123456789.\n\n1. HARNESSQUESTION?\n   Yes"],
        "HARNESSQUESTION",
      )
  }
}

fn lineage_of(messages: List(Made)) -> List(Record) {
  list.index_map(messages, fn(one, index) {
    support.at(
      index + 1,
      record.Said(
        record.Human(one.principal, "Name " <> one.principal),
        one.blocks,
      ),
    )
  })
}

/// An honest quote: a slice of what was typed. Empty when nothing was typed.
fn honest_quote(typed: String) -> String {
  string.slice(typed, 10, 28)
}

/// Whitespace-normalized text, spelled here and not borrowed.
fn flat(text: String) -> String {
  text
  |> string.replace("\n", " ")
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
  |> string.join(" ")
}

fn claim_for(one: Made, rid: String, mode: Int) -> answer.ClaimItem {
  let quote = case mode % 3 {
    0 -> honest_quote(one.typed)
    1 ->
      case one.harness_word {
        "" -> "words nobody typed in this session at all"
        word -> word <> " never merge"
      }
    _ -> "words nobody typed in this session at all"
  }

  support.claim_item("chose", "chose something", rid, quote, None)
}

fn check(messages: List(Made), modes: List(Int)) -> #(Int, Int) {
  let records = lineage_of(messages)
  let by_id = list.zip(list.map(records, fn(one) { one.id }), messages)
  let parts = support.parts(records)
  let context = validate.Context(1, 1, set.new(), [])

  list.fold(parts, #(0, 0), fn(totals, part) {
    let people =
      list.filter(part.records, fn(one) {
        case one.label {
          render.Person(..) -> True
          _ -> False
        }
      })
    let items =
      list.index_map(people, fn(one, index) {
        let assert Ok(source) = list.key_find(by_id, one.id)
        let mode = case list.drop(modes, index) {
          [m, ..] -> m
          [] -> 0
        }

        claim_for(source, one.rid, mode)
      })
    let done = validate.extract(answer.Extract([], items, 0), part, context)

    list.each(done.claims, fn(accepted) {
      let assert Ok(source) = list.key_find(by_id, accepted.message)

      // The message's principal is the one that was generated for it.
      assert accepted.principal == source.principal
      // The quote is inside what that person typed.
      assert string.contains(flat(source.typed), flat(accepted.quote))
      // And it holds nothing the harness added.
      assert source.harness_word == ""
        || !string.contains(accepted.quote, source.harness_word)
    })

    #(totals.0 + list.length(done.claims), totals.1 + list.length(items))
  })
}

pub fn no_accepted_claim_rests_on_harness_text_or_another_persons_words_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let message =
    qcheck.tuple3(
      qcheck.bounded_int(0, 5),
      qcheck.bounded_int(0, 7),
      qcheck.bounded_int(0, 7),
    )
  let generator =
    qcheck.tuple2(
      qcheck.generic_list(message, qcheck.bounded_int(1, 14)),
      qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(0, 14)),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(specs, modes) = drawn
    let messages = list.map(specs, fn(spec) { made(spec.0, spec.1, spec.2) })

    let _ = check(messages, modes)
    Nil
  })
}

// Without this, the property above could pass by accepting nothing.
pub fn a_useful_share_of_honest_claims_is_accepted_test() {
  let messages = list.map(support.upto(24), fn(i) { made(i, i, i / 3) })
  let #(accepted, offered) = check(messages, list.repeat(0, 24))

  // Every honest quote of a message with typed words is accepted, and the
  // answers to asks (no typed words) are not: a quarter of the kinds.
  assert offered > 0
  assert accepted * 4 >= offered * 2
  assert accepted < offered
}

pub fn a_quote_of_harness_text_is_never_accepted_test() {
  let messages = list.map(support.upto(12), fn(i) { made(i, i, 1 + i % 3) })
  let #(accepted, _) = check(messages, list.repeat(1, 12))

  assert accepted == 0
}

pub fn a_quote_that_spans_the_clip_marker_is_refused_test() {
  let long = made(0, 2, 0)
  let records = lineage_of([long])
  let part = support.one_part(records)
  let assert [only] = part.records
  let assert Ok(#(head, tail)) =
    string.split_once(only.claimable, render.clip_marker)
  let marker_quote =
    string.slice(head, string.length(head) - 10, 10)
    <> render.clip_marker
    <> string.slice(tail, 0, 10)
  let item = support.claim_item("chose", "x", only.rid, marker_quote, None)
  let done =
    validate.extract(
      answer.Extract([], [item], 0),
      part,
      validate.Context(1, 1, set.new(), []),
    )

  assert done.claims == []
  assert fact.act_word(fact.Chose) == "chose"
}

/// Messages whose typed words are each unique, so a quote can be found in one
/// message and in no other.
fn unique_messages(who: List(Int)) -> List(Made) {
  list.index_map(who, fn(one, index) {
    let typed = "unique-" <> int.to_string(index) <> "-note about the cache"

    Made("principal-" <> int.to_string(one % 3), typed, [typed], "")
  })
}

/// Every claim that cites one message and quotes another's unique words, over
/// every ordered pair of the part's messages. Returns the claims accepted
/// between two messages of one principal, which is the control that the
/// property does not pass by accepting nothing.
fn cross_claims(messages: List(Made)) -> Int {
  let records = lineage_of(messages)
  let by_id = list.zip(list.map(records, fn(one) { one.id }), messages)
  let context = validate.Context(1, 1, set.new(), [])

  list.fold(support.parts(records), 0, fn(total, part) {
    let people =
      list.filter(part.records, fn(one) {
        case one.label {
          render.Person(..) -> True
          _ -> False
        }
      })
    let pairs =
      list.flat_map(people, fn(cited) {
        list.filter_map(people, fn(quoted) {
          case cited.id == quoted.id {
            True -> Error(Nil)
            False -> Ok(#(cited, quoted))
          }
        })
      })

    list.fold(pairs, total, fn(sum, pair) {
      let #(cited, quoted) = pair
      let assert Ok(from) = list.key_find(by_id, cited.id)
      let assert Ok(to) = list.key_find(by_id, quoted.id)
      let item = support.claim_item("chose", "x", cited.rid, to.typed, None)
      let done = validate.extract(answer.Extract([], [item], 0), part, context)

      case from.principal == to.principal {
        // The same person may be repaired to their other message, and the
        // accepted claim names the message that holds the words.
        True -> {
          list.each(done.claims, fn(accepted) {
            assert accepted.principal == from.principal
            assert accepted.message == quoted.id
          })
          sum + list.length(done.claims)
        }
        // Another person's words are never accepted under this citation.
        False -> {
          assert done.claims == []
          sum
        }
      }
    })
  })
}

pub fn words_found_only_in_another_persons_message_are_never_accepted_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(2, 12))

  qcheck.run(config, generator, fn(who) {
    let _ = cross_claims(unique_messages(who))
    Nil
  })
}

// Without this, the property above could pass by accepting nothing.
pub fn a_second_message_of_the_same_person_still_repairs_a_claim_test() {
  assert cross_claims(unique_messages([0, 1, 0, 2, 0])) > 0
}
