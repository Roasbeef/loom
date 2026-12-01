//// Who counts as a person: a human origin makes a `Human` source only for a
//// principal the daemon holds, and no text can support a claim otherwise.
////
//// The suite builds messages from stored origins with no entry ids, so it runs
//// on both targets. The walk of entries itself is in `insight_entry_test`.

import core/message
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import insight_support as support
import qcheck
import session_view/insight/answer
import session_view/insight/record
import session_view/insight/validate

fn sent(origin: option.Option(message.Origin)) -> message.AgentMessage {
  message.UserMessage([message.UserText("hello there", None)], 0, origin)
}

fn source(
  origin: option.Option(message.Origin),
  held: List(String),
) -> record.Source {
  record.source_of(
    origin,
    sent(origin),
    "hello there",
    record.known(set.from_list(held)),
  )
}

pub fn a_held_principal_is_a_person_test() {
  assert source(Some(message.Origin("p-1", "Alice")), ["p-1"])
    == record.Human("p-1", "Alice")
}

pub fn a_principal_the_daemon_does_not_hold_is_an_unknown_author_test() {
  assert source(Some(message.Origin("p-2", "Mallory")), ["p-1"])
    == record.Unknown(record.PlainFrame)
  assert source(Some(message.Origin("p-1", "Alice")), [])
    == record.Unknown(record.PlainFrame)
}

// The empty id is never known, even when the set the daemon passed holds it.
pub fn an_empty_principal_is_never_a_person_test() {
  assert source(Some(message.Origin("", "Nobody")), [""])
    == record.Unknown(record.PlainFrame)
}

pub fn the_other_origins_do_not_depend_on_who_is_held_test() {
  assert source(Some(message.PeerOrigin("s", "m")), []) == record.Peer("s", "m")
  assert source(Some(message.StrandOrigin("sub")), []) == record.Strand("sub")
  assert source(None, []) == record.Unknown(record.PlainFrame)
}

// A text with an origin that is not held is never a person's, so a claim whose
// quote is in it is refused, whatever the model says.
pub fn no_text_supports_a_claim_unless_its_principal_is_held_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(20_261_240))
  let generator =
    qcheck.tuple2(
      qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(1, 8)),
      qcheck.bounded_int(0, 63),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(speakers, held_bits) = drawn
    let held =
      list.filter(support.upto(6), fn(k) { held_bits / pow2(k - 1) % 2 == 1 })
      |> list.map(principal)
    let records =
      list.index_map(speakers, fn(who, i) {
        let text = "please do task number " <> int.to_string(i + 1) <> " now"
        let origin =
          Some(message.Origin(principal(who + 1), "N" <> int.to_string(who)))

        support.at(
          i + 1,
          record.Said(
            record.source_of(
              origin,
              sent(origin),
              text,
              record.known(set.from_list(held)),
            ),
            [text],
          ),
        )
      })
    let claims =
      list.index_map(speakers, fn(_, i) {
        let n = int.to_string(i + 1)

        support.claim_item(
          "chose",
          "chose task " <> n,
          "r" <> n,
          "please do task number " <> n <> " now",
          None,
        )
      })
    let done =
      validate.extract(
        answer.Extract([], claims, 0),
        support.one_part(records),
        validate.Context(1, 1, set.new(), []),
      )

    // Every claim that was accepted names a principal that is held, and every
    // message from a held principal was able to support one.
    list.each(done.claims, fn(one) {
      assert list.contains(held, one.principal)
    })

    let from_held =
      list.count(speakers, fn(who) { list.contains(held, principal(who + 1)) })

    assert list.length(done.claims) == from_held
  })
}

fn principal(k: Int) -> String {
  "principal-" <> int.to_string(k)
}

fn pow2(k: Int) -> Int {
  case k <= 0 {
    True -> 1
    False -> 2 * pow2(k - 1)
  }
}
