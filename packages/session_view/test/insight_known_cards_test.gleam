//// The cards name only people this daemon knows. A session that moved here
//// carries the claims, the answers and the withheld authors the first daemon
//// stored, and this daemon cannot say who those people are
//// (protocol-change/135, section 10b).
////
//// Everything goes through `assemble.assemble` and `card.build`, the way the
//// daemon builds a view, so a card that names a person cannot come from
//// anywhere else.

import gleam/dict
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import insight_support as base
import session_view/insight/assemble
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/record
import session_view/insight/state

/// The reader's principal. In every test it is a person who reads the view.
const reader_id = "p-reader"

fn stamps() -> List(assemble.Stamp) {
  [
    assemble.Stamp("m1", 1, 1001),
    assemble.Stamp("m2", 2, 1002),
    assemble.Stamp("m3", 3, 1003),
    assemble.Stamp("m4", 4, 1004),
    assemble.Stamp("o1", 5, 1005),
  ]
}

fn claim(
  n: Int,
  principal: String,
  name: String,
  message: String,
) -> fact.Claim {
  fact.Claim(
    n,
    fact.Chose,
    "chose it",
    principal,
    name,
    message,
    "quote",
    None,
    1,
  )
}

fn chosen(ask: String, principal: String, message: String) -> assemble.Chosen {
  assemble.Chosen(ask, principal, "A name", "question", "answer", message)
}

/// A session with these claims, answers and one open withheld blocker.
fn stored(
  known: record.Known,
  claims: List(fact.Claim),
  answers: List(assemble.Chosen),
  author: fact.Author,
) -> assemble.Stored {
  let blocker =
    fact.Fact(
      ..base.stored(1, fact.Blocker, fact.FromClaim, ["o1"], []),
      says: fact.Withheld(author),
    )

  assemble.Stored(
    None,
    [blocker],
    claims,
    answers,
    [],
    state.Counts(0, 0),
    set.from_list(["m1", "m2", "m3", "m4", "o1"]),
    stamps(),
    known,
    dict.new(),
  )
}

fn built(one: assemble.Stored) -> card.Built {
  let assert Ok(given) = assemble.assemble(one)
    as "a principal this daemon does not hold is no failure"
  let assert Ok(reader) = input.principal(reader_id)
    as "the reader's id is not empty"

  card.build(given, reader, mark.NoMark)
}

/// The principals that claim and answer cards credit, in drawing order.
fn credited(done: card.Built) -> List(String) {
  list.filter_map(done.cards, fn(one) {
    case one {
      card.Dated(content: card.ClaimCard(claim:, ..), ..) -> Ok(claim.principal)
      card.Dated(content: card.AnswerCard(answer:, ..), ..) ->
        Ok(answer.principal)
      _ -> Error(Nil)
    }
  })
  |> list.sort(string.compare)
}

fn author_of(done: card.Built) -> List(fact.Author) {
  list.filter_map(done.cards, fn(one) {
    case one {
      card.Dated(content: card.WaitingCard(author:, ..), ..) -> Ok(author)
      _ -> Error(Nil)
    }
  })
}

fn daemon(principals: List(String)) -> record.Known {
  record.known(set.from_list(principals))
}

fn alice() -> fact.Author {
  fact.ByPerson("Alice", "p-alice")
}

// A claim by a principal this daemon does not hold is left out, with no
// failure, and a claim by one it holds is kept.
pub fn a_claim_by_a_principal_the_daemon_does_not_hold_is_left_out_test() {
  let one =
    stored(
      daemon(["p-alice"]),
      [
        claim(1, "p-alice", "Alice", "m1"),
        claim(2, "p-mallory", "Mallory", "m2"),
      ],
      [],
      alice(),
    )

  assert credited(built(one)) == ["p-alice"]
}

// An answer is held to the same rule as a claim.
pub fn an_answer_by_a_principal_the_daemon_does_not_hold_is_left_out_test() {
  let one =
    stored(
      daemon(["p-alice"]),
      [],
      [
        chosen("ask-1", "p-alice", "m1"),
        chosen("ask-2", "p-mallory", "m2"),
      ],
      alice(),
    )

  assert credited(built(one)) == ["p-alice"]
}

// The empty id is never known, even when the set the daemon passed held it, and
// a claim or an answer with an empty principal is left out.
pub fn an_empty_principal_is_never_known_test() {
  let held = daemon(["", "p-alice"])

  assert !record.is_known(held, "")
  assert record.is_known(held, "p-alice")
  assert !record.is_known(record.no_one(), "")

  let one =
    stored(
      held,
      [claim(1, "", "Nobody", "m1"), claim(2, "p-alice", "Alice", "m2")],
      [chosen("ask-1", "", "m3"), chosen("ask-2", "p-alice", "m4")],
      alice(),
    )

  assert credited(built(one)) == ["p-alice", "p-alice"]
}

// A relayed session passes nobody. No claim or answer is shown, and the open
// problem is still a row, with its author not named.
pub fn a_relayed_session_shows_no_person_test() {
  let one =
    stored(
      record.no_one(),
      [claim(1, "p-alice", "Alice", "m1")],
      [chosen("ask-1", "p-alice", "m2")],
      alice(),
    )
  let done = built(one)

  assert credited(done) == []
  assert author_of(done) == [fact.ByOther(fact.unknown_sender_words)]
  assert done.counts.waiting == 1
}

// A session that moved here: the first daemon's owner is not held, and the
// people this daemon holds still count.
pub fn a_moved_session_shows_only_the_senders_this_daemon_knows_test() {
  let one =
    stored(
      daemon(["p-local"]),
      [
        claim(1, "owner-first-daemon", "Owner", "m1"),
        claim(2, "p-local", "Local", "m2"),
      ],
      [
        chosen("ask-1", "owner-first-daemon", "m3"),
        chosen("ask-2", "p-local", "m4"),
      ],
      fact.ByPerson("Owner", "owner-first-daemon"),
    )
  let done = built(one)

  assert credited(done) == ["p-local", "p-local"]
  assert author_of(done) == [fact.ByOther(fact.unknown_sender_words)]
}

// The stated limit: two daemons that hand out the same custom id for different
// people cannot be told apart, so the id is shown as the person this daemon
// holds under it.
pub fn the_same_custom_id_on_both_daemons_is_shown_as_known_test() {
  let one =
    stored(
      daemon(["alice"]),
      [claim(1, "alice", "Alice from the other daemon", "m1")],
      [],
      fact.ByPerson("Alice from the other daemon", "alice"),
    )
  let done = built(one)

  assert credited(done) == ["alice"]
  assert author_of(done)
    == [fact.ByPerson("Alice from the other daemon", "alice")]
}

// A withheld quote names its author only when this daemon holds that person.
pub fn a_withheld_row_names_only_an_author_the_daemon_holds_test() {
  let held = built(stored(daemon(["p-alice"]), [], [], alice()))
  let strange = built(stored(daemon(["p-bob"]), [], [], alice()))

  assert author_of(held) == [alice()]
  assert author_of(strange) == [fact.ByOther(fact.unknown_sender_words)]
  assert strange.counts.waiting == 1
}

// A claim whose principal is the reader's id, but who this daemon does not hold,
// is never drawn as the reader's own words.
pub fn an_unknown_principal_is_never_the_reader_test() {
  let one =
    stored(
      daemon(["p-alice"]),
      [claim(1, reader_id, "Me", "m1")],
      [chosen("ask-1", reader_id, "m2")],
      alice(),
    )
  let done = built(one)

  assert credited(done) == []

  // The same reader, once known, is drawn as the reader.
  let own =
    built(stored(
      daemon([reader_id]),
      [claim(1, reader_id, "Me", "m1")],
      [],
      alice(),
    ))

  assert list.any(own.cards, fn(one) {
    case one {
      card.Dated(content: card.ClaimCard(sender: card.Reader, ..), ..) -> True
      _ -> False
    }
  })
}

// Leaving a claim out makes no failure, and a duplicate one still does.
pub fn leaving_a_stranger_out_is_not_a_failure_test() {
  let one =
    stored(
      daemon([]),
      [claim(1, "p-x", "X", "m1"), claim(1, "p-x", "X", "m2")],
      [],
      alice(),
    )

  assert assemble.assemble(one)
    == Error([assemble.Duplicate(assemble.ForClaim(1))])
}
