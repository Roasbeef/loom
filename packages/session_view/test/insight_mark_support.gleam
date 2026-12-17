//// Builders and an independent model for the tests of marks, newness and
//// `mark_to`.
////
//// The model is written from protocol-change/135, section 8, and never calls
//// `mark`, `card.age`, `card.count_new` or `card.mark_to`:
////
//// - A card is new when the reader's mark is valid and the card's position is
////   above the mark's sequence, or, for a line the model wrote, its `since` is
////   above the mark's brief number. Without a valid mark a card is `unmarked`.
//// - The at-risk set of a reply with `(c, b)` is the cards with `m < pos <= c`
////   or, for a line, `mb < since <= b`. Without a valid mark it is the dated
////   cards with `pos <= c` and, for a line, `since <= b` (the addendum of
////   2026-12-03). Every card of these cases is dated.
//// - A reply carries `mark_to = (c, b)` only when the view has a brief with a
////   covered point on the lineage, every at-risk card was delivered, and this is
////   the last page.
////
//// The generated cases are drawn from a fixed pseudo-random stream by one pure
//// function (`case_from`), so a census can replay exactly the cases that a
//// property was run over. This module has no `_test` suffix, so the test runner
//// does not treat it as a suite.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark.{type Place}
import session_view/insight/state

/// The kind of a generated card. A waiting row is an open row whose words were
/// withheld.
pub type Kind {
  LineKind
  RowKind
  WaitingKind
  ClaimKind
  AnswerKind
  GapKind
}

/// One generated card: its kind, its position and, for a line, its `since`.
pub type Spec {
  Spec(kind: Kind, pos: Int, since: Int)
}

/// One generated reply: the cards, where the reader stands, what the view
/// covers, which cards were delivered and which page this is.
pub type Case {
  Case(
    specs: List(Spec),
    place: Place,
    /// The brief's number, or nothing when the session has no brief.
    number: Option(Int),
    /// The sequence the brief covers, or nothing when it covers no record on the
    /// lineage or there is no brief.
    covers: Option(Int),
    /// Bit `i` says whether the card of spec `i` was delivered.
    mask: Int,
    page: card.Page,
  )
}

/// The write time of every generated brief, which names its lines.
pub const brief_at = 777

/// Whether a spec is a line the model wrote.
pub fn is_line(spec: Spec) -> Bool {
  case spec.kind {
    LineKind -> True
    RowKind | WaitingKind | ClaimKind | AnswerKind | GapKind -> False
  }
}

fn position(pos: Int) -> input.Position {
  input.Position(pos, 1000 + pos)
}

/// The reader's principal id in generated sessions.
pub const reader_id = "p0"

/// The reader's principal.
pub fn reader() -> input.Principal {
  let assert Ok(one) = input.principal(reader_id)
    as "the reader's id is not empty"

  one
}

/// The reference of the card that spec `i` becomes.
pub fn ref_of(i: Int, spec: Spec) -> card.Ref {
  case spec.kind {
    LineKind -> card.LineRef(brief_at, brief.Where, i + 1)
    RowKind | WaitingKind -> card.FactRef(i + 1)
    ClaimKind -> card.ClaimRef(i + 1)
    AnswerKind -> card.AnswerRef("ask-" <> int.to_string(i))
    GapKind -> card.GapRef(100_000 + i)
  }
}

/// The input of a session with these cards. Lines need a brief, so a spec that
/// is a line is left out when `number` is nothing.
pub fn input_of(
  specs: List(Spec),
  number: Option(Int),
  covers: Option(Int),
) -> input.Input {
  let indexed = list.index_map(specs, fn(spec, i) { #(i, spec) })
  let lines = list.filter_map(indexed, fn(pair) { pick(pair, line_of) })
  let written = case number {
    Some(n) ->
      Some(input.Written(
        brief_at,
        n,
        option.map(covers, fn(c) {
          brief.Covers("e" <> int.to_string(c), c, 1000 + c)
        }),
        lines,
      ))
    None -> None
  }

  input.Input(
    brief: written,
    rows: list.filter_map(indexed, fn(pair) { pick(pair, row_of) }),
    claims: list.filter_map(indexed, fn(pair) { pick(pair, claim_of) }),
    answers: list.filter_map(indexed, fn(pair) { pick(pair, answer_of) }),
    gaps: list.filter_map(indexed, fn(pair) { pick(pair, gap_of) }),
    harness: state.Counts(0, 0),
    newer: [],
  )
}

fn pick(
  pair: #(Int, Spec),
  make: fn(Int, Spec) -> Result(a, Nil),
) -> Result(a, Nil) {
  make(pair.0, pair.1)
}

fn line_of(i: Int, spec: Spec) -> Result(input.Line, Nil) {
  case spec.kind {
    LineKind ->
      Ok(input.Line(
        brief.Where,
        i + 1,
        "line",
        [],
        position(spec.pos),
        input.Current,
        spec.since,
      ))
    RowKind | WaitingKind | ClaimKind | AnswerKind | GapKind -> Error(Nil)
  }
}

fn row_of(i: Int, spec: Spec) -> Result(input.Row, Nil) {
  let row = fn(says) {
    Ok(input.Row(
      i + 1,
      input.OpenBlocker,
      says,
      "quote",
      input.Unsettled,
      position(spec.pos),
      None,
    ))
  }

  case spec.kind {
    RowKind -> row(fact.Says("row", None))
    WaitingKind -> row(fact.Withheld(fact.ByAgent))
    LineKind | ClaimKind | AnswerKind | GapKind -> Error(Nil)
  }
}

fn claim_of(i: Int, spec: Spec) -> Result(input.Said, Nil) {
  case spec.kind {
    ClaimKind ->
      Ok(input.Said(
        fact.Claim(
          i + 1,
          fact.Asked,
          "claim",
          "p1",
          "Amy",
          "m" <> int.to_string(i),
          "quote",
          None,
          1000 + spec.pos,
        ),
        position(spec.pos),
      ))
    LineKind | RowKind | WaitingKind | AnswerKind | GapKind -> Error(Nil)
  }
}

fn answer_of(i: Int, spec: Spec) -> Result(input.Answer, Nil) {
  case spec.kind {
    AnswerKind ->
      Ok(input.Answer(
        "ask-" <> int.to_string(i),
        "p1",
        "Amy",
        "question",
        "answer",
        position(spec.pos),
      ))
    LineKind | RowKind | WaitingKind | ClaimKind | GapKind -> Error(Nil)
  }
}

fn gap_of(i: Int, spec: Spec) -> Result(input.Gap, Nil) {
  case spec.kind {
    GapKind ->
      Ok(input.Gap(100_000 + i - 5, 100_000 + i, position(spec.pos), None))
    LineKind | RowKind | WaitingKind | ClaimKind | AnswerKind -> Error(Nil)
  }
}

// ---------------------------------------------------------------- the model

/// The age of a card, as section 8 says.
pub fn model_age(place: Place, spec: Spec) -> card.Age {
  case place {
    mark.NoMark | mark.Rewound -> card.Unmarked
    mark.Marked(mark.Mark(seq, brief_number)) ->
      case spec.pos > seq || { is_line(spec) && spec.since > brief_number } {
        True -> card.New
        False -> card.Before
      }
  }
}

/// Whether the model says a card is new.
pub fn model_new(place: Place, spec: Spec) -> Bool {
  model_age(place, spec) == card.New
}

/// Whether a card is in the at-risk set of a reply, as section 8 writes it.
/// `target` is the pair `(c, b)` the reply covers, or nothing for a view with no
/// covered point or no brief number, which no press can mark, so nothing is at
/// risk.
pub fn model_at_risk(
  place: Place,
  spec: Spec,
  target: Option(#(Int, Int)),
) -> Bool {
  case target {
    None -> False
    Some(#(c, b)) ->
      case place {
        mark.NoMark | mark.Rewound ->
          spec.pos <= c || { is_line(spec) && spec.since <= b }
        mark.Marked(mark.Mark(seq, brief_number)) ->
          { seq < spec.pos && spec.pos <= c }
          || { is_line(spec) && brief_number < spec.since && spec.since <= b }
      }
  }
}

/// Whether bit `i` of the mask is set.
pub fn delivered(mask: Int, i: Int) -> Bool {
  int.bitwise_and(int.bitwise_shift_right(mask, i), 1) == 1
}

// -------------------------------------------------------- the generated cases

// The next number of a small generator (Park and Miller), which stays below
// 2^53 so the same stream is drawn on both targets.
fn next(x: Int) -> Int {
  { { x % 2_147_483_646 } + 1 } * 48_271 % 2_147_483_647
}

/// `count` numbers drawn from the stream that starts at `seed`.
fn stream(seed: Int, count: Int) -> List(Int) {
  let #(_, drawn) =
    list.fold(list.repeat(Nil, count), #(seed, []), fn(state, _) {
      let x = next(state.0)

      #(x, [x, ..state.1])
    })

  list.reverse(drawn)
}

/// The value at `index` of a drawn list, reduced to `0..modulus-1`.
fn at(drawn: List(Int), index: Int, modulus: Int) -> Int {
  case list.drop(drawn, index) {
    [first, ..] -> first / 7 % modulus
    [] -> 0
  }
}

fn kind_named(n: Int) -> Kind {
  case n {
    0 -> LineKind
    1 -> RowKind
    2 -> WaitingKind
    3 -> ClaimKind
    4 -> AnswerKind
    _ -> GapKind
  }
}

/// The case drawn from `seed`: up to 8 cards with positions 0 to 12 and a
/// `since` that never exceeds the brief's number, a reader in any of three
/// states with a mark of sequence 0 to 12 and brief 0 to 5, a view with a brief
/// number of 1 to 5 that covers 0 to 14 or covers nothing or does not exist at
/// all, a delivery and a page.
pub fn case_from(seed: Int) -> Case {
  let drawn = stream(seed, 40)
  let count = at(drawn, 0, 9)
  let brief_state = at(drawn, 1, 5)
  let number = 1 + at(drawn, 2, 5)
  let have_brief = brief_state > 0
  let specs =
    list.repeat(Nil, count)
    |> list.index_map(fn(_, i) {
      Spec(
        kind_named(at(drawn, 10 + i, 6)),
        at(drawn, 20 + i, 13),
        at(drawn, 30 + i, number + 1),
      )
    })
    |> list.filter(fn(spec) { have_brief || !is_line(spec) })

  let place = case at(drawn, 3, 4) {
    0 -> mark.NoMark
    1 -> mark.Rewound
    _ -> mark.Marked(mark.Mark(at(drawn, 4, 13), at(drawn, 5, 6)))
  }

  Case(
    specs:,
    place:,
    number: case have_brief {
      True -> Some(number)
      False -> None
    },
    covers: case brief_state >= 2 {
      True -> Some(at(drawn, 6, 15))
      False -> None
    },
    mask: at(drawn, 7, 256),
    page: case at(drawn, 8, 4) {
      0 -> card.EarlierPage
      _ -> card.LastPage
    },
  )
}

/// The seeds a census replays.
pub fn seeds(count: Int) -> List(Int) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, i) { next({ i + 1 } * 7919 + 13) })
}
