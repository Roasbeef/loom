//// Histories of briefs, marks and rewinds (protocol-change/135, section 8).
////
//// A history is a list of steps: records arrive and facts change standing, the
//// model writes briefs (stamped by `brief.stamp` from the one before, which can
//// be lost), a reader reads a view, presses "Mark caught up" from the view they
//// hold with some cards delivered or not, and the session is rewound. The world
//// keeps what each reader was actually sent: the facts, each in the standing a
//// delivered line showed.
////
//// After every step the cards of the newest brief are built for the reader, and
//// the properties of decision 6 are checked against that record and never
//// against the code's own idea of what is new:
////
//// - A reader with no mark, or with a mark that a rewind reset, has every card
////   `unmarked`, and no count, until a press writes a new mark.
//// - A mark never moves back within a lineage.
//// - A mark never hides something that decision 6 calls new: a line whose
////   records are above the mark, or that cites a fact in a standing the reader
////   was never sent, is new. A claim is new exactly when its position is above
////   the mark.
////
//// A line may be new when decision 6 does not call it new (a fact that left and
//// came back, a brief whose previous cell was lost). That is the noise the
//// section documents, so the test only counts it.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import insight_mark_support as support
import qcheck
import session_view/insight/brief
import session_view/insight/card
import session_view/insight/fact
import session_view/insight/input
import session_view/insight/mark
import session_view/insight/state

const seed = 20_261_205

const facts_in_world = 4

fn config(offset: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed + offset))
}

/// A view a reader holds: the cards as they were when it was read.
type View {
  View(number: Int, given: input.Input, place: mark.Place, lineage: Int)
}

type World {
  World(
    /// The newest record's sequence.
    top: Int,
    standing: Dict(Int, state.Standing),
    /// The position of each fact: the newest record about it.
    positions: Dict(Int, Int),
    /// The positions of the claims.
    claims: List(Int),
    /// The stamped briefs, newest first.
    briefs: List(brief.Brief),
    /// The sequence each brief covers, by number.
    covers: Dict(Int, Int),
    lose_next: Bool,
    place: mark.Place,
    /// The facts, each in the standing a delivered line showed, on this lineage.
    seen: Set(#(Int, state.Standing)),
    held: Option(View),
    lineage: Int,
  )
}

/// What a step did, for the census.
type Event {
  Quiet
  Applied
  Refused
  Rewinding
}

/// What one history reached.
type Tally {
  Tally(
    checks: Int,
    unmarked: Int,
    rewound: Int,
    lines_before: Int,
    new_unseen_only: Int,
    new_noise: Int,
    applied: Int,
    refused: Int,
    rewinds: Int,
  )
}

fn nothing() -> Tally {
  Tally(0, 0, 0, 0, 0, 0, 0, 0, 0)
}

fn add(a: Tally, b: Tally) -> Tally {
  Tally(
    a.checks + b.checks,
    a.unmarked + b.unmarked,
    a.rewound + b.rewound,
    a.lines_before + b.lines_before,
    a.new_unseen_only + b.new_unseen_only,
    a.new_noise + b.new_noise,
    a.applied + b.applied,
    a.refused + b.refused,
    a.rewinds + b.rewinds,
  )
}

fn start() -> World {
  World(
    10,
    dict.new(),
    dict.new(),
    [],
    [],
    dict.new(),
    False,
    mark.NoMark,
    set.new(),
    None,
    0,
  )
}

fn position_of(world: World, n: Int) -> Int {
  case dict.get(world.positions, n) {
    Ok(found) -> found
    Error(Nil) -> 1
  }
}

fn standing_of(world: World, n: Int) -> state.Standing {
  case dict.get(world.standing, n) {
    Ok(found) -> found
    Error(Nil) -> state.Current
  }
}

fn standing_named(i: Int) -> state.Standing {
  case i % 5 {
    0 -> state.Current
    1 -> state.Closed(fact.Resolves, 20)
    2 -> state.ClaimedClosed(fact.Resolves, 20)
    3 -> state.Reopened(fact.Resolves, 20, 21)
    _ -> state.Closed(fact.Replaces, 22)
  }
}

// The next number of a small generator (Park and Miller), which stays below
// 2^53 so the same stream is drawn on both targets.
fn next(x: Int) -> Int {
  { { x % 2_147_483_646 } + 1 } * 48_271 % 2_147_483_647
}

/// One line of a brief: one to three facts at their present standing.
fn line_from(world: World, x: Int) -> brief.Line {
  let a = next(x)
  let b = next(a)
  let c = next(b)
  let d = next(c)
  let cites =
    list.unique([
      1 + b / 7 % facts_in_world,
      1 + c / 7 % facts_in_world,
      1 + d / 7 % facts_in_world,
    ])
    |> list.take(1 + a / 7 % 3)

  brief.Line(
    "line",
    cites,
    list.map(cites, fn(n) { #(n, standing_of(world, n)) }),
  )
}

fn write(world: World, e: Int) -> World {
  let count = 1 + e % 5
  let lines =
    list.index_map(list.repeat(Nil, count), fn(_, i) {
      line_from(world, e + i * 1013)
    })
  let raw = brief.Brief(1, 0, lines, [], [], [], [], None, 0, "", [])
  let number = list.length(world.briefs) + 1
  let previous = case world.briefs, world.lose_next {
    [latest, ..], False -> Some(latest)
    [_, ..], True | [], _ -> None
  }
  let assert Ok(one) = brief.stamp(raw, previous, number, "model-a")
    as "a stamp the test expects to work"

  World(
    ..world,
    briefs: [one, ..world.briefs],
    covers: dict.insert(world.covers, number, world.top),
    lose_next: False,
  )
}

/// The input of the session now, or as it was for a brief that was written
/// earlier is not needed: a view is read from the newest brief.
fn input_for(world: World, newest: Option(brief.Brief)) -> input.Input {
  let written = case newest {
    Some(one) -> {
      let at = case dict.get(world.covers, one.number) {
        Ok(found) -> found
        Error(Nil) -> 0
      }

      Some(input.Written(
        one.at,
        one.number,
        Some(brief.Covers("e" <> int.to_string(at), at, 1000 + at)),
        list.index_map(one.where, fn(line, i) { line_card(world, one, line, i) }),
      ))
    }
    None -> None
  }

  input.Input(
    brief: written,
    rows: [],
    claims: list.index_map(world.claims, fn(pos, i) { said(pos, i) }),
    answers: [],
    gaps: [],
    harness: state.Counts(0, 0),
    newer: [],
  )
}

fn line_card(
  world: World,
  one: brief.Brief,
  line: brief.Line,
  i: Int,
) -> input.Line {
  let pos =
    list.fold(line.cites, 0, fn(newest, n) {
      int.max(newest, position_of(world, n))
    })

  input.Line(
    brief.Where,
    i + 1,
    "line",
    [],
    input.Position(pos, 1000 + pos),
    input.Current,
    brief.line_since(one, line),
  )
}

fn said(pos: Int, i: Int) -> input.Said {
  input.Said(
    fact.Claim(
      i + 1,
      fact.Asked,
      "claim",
      "p1",
      "Amy",
      "m" <> int.to_string(i),
      "quote",
      None,
      1000 + pos,
    ),
    input.Position(pos, 1000 + pos),
  )
}

fn newest(world: World) -> Option(brief.Brief) {
  case world.briefs {
    [latest, ..] -> Some(latest)
    [] -> None
  }
}

/// The cards a view's references name, with the spec the model asks of each.
fn specs_of(given: input.Input) -> List(#(card.Ref, support.Spec)) {
  let lines = case given.brief {
    Some(written) ->
      list.map(written.lines, fn(line) {
        #(
          card.LineRef(written.at, line.section, line.index),
          support.Spec(support.LineKind, line.place.seq, line.since),
        )
      })
    None -> []
  }
  let claims =
    list.map(given.claims, fn(one) {
      #(
        card.ClaimRef(one.claim.n),
        support.Spec(support.ClaimKind, one.place.seq, 0),
      )
    })

  list.append(lines, claims)
}

fn press(world: World, mask: Int) -> #(World, Event) {
  case world.held {
    None -> #(world, Quiet)

    // A press from before a rewind is refused by the registry and changes
    // nothing.
    Some(held) if held.lineage != world.lineage -> #(world, Quiet)
    Some(held) -> {
      let built = card.build(held.given, support.reader(), held.place)
      let table = specs_of(held.given)
      let c =
        option.unwrap(
          dict.get(world.covers, held.number) |> option.from_result,
          0,
        )
      let specs_by = fn(one: card.Card) { list.key_find(table, card.ref(one)) }
      let risky =
        list.filter(built.cards, fn(one) {
          case specs_by(one) {
            Ok(spec) -> support.model_at_risk(held.place, spec, c, held.number)
            Error(Nil) -> False
          }
        })
      let sent =
        list.index_map(built.cards, fn(one, i) { #(i, one) })
        |> list.filter(fn(pair) { support.delivered(mask, pair.0) })
        |> list.map(fn(pair) { card.ref({ pair.1 }) })

      case card.mark_to(built, risky, sent, card.LastPage) {
        None -> #(world, Refused)
        Some(#(seq, brief_number)) -> #(
          land(world, held, sent, seq, brief_number),
          Applied,
        )
      }
    }
  }
}

/// The registry's write: no higher than the newest brief covers, and never
/// lower than the stored mark of the same lineage. The reader has now been sent
/// the facts of the lines they were delivered, each in the standing the line
/// showed.
fn land(
  world: World,
  held: View,
  sent: List(card.Ref),
  seq: Int,
  brief_number: Int,
) -> World {
  let latest = case world.briefs {
    [first, ..] -> first.number
    [] -> 0
  }
  let covers_now = case dict.get(world.covers, latest) {
    Ok(found) -> found
    Error(Nil) -> 0
  }
  let new_seq = int.min(seq, covers_now)
  let new_brief = int.min(brief_number, latest)
  let stored = case world.place {
    mark.Marked(mark.Mark(old_seq, old_brief)) ->
      mark.Mark(int.max(old_seq, new_seq), int.max(old_brief, new_brief))
    mark.NoMark | mark.Rewound -> mark.Mark(new_seq, new_brief)
  }
  let shown = case
    list.find(world.briefs, fn(one) { one.number == held.number })
  {
    Ok(one) -> one.where
    Error(Nil) -> []
  }
  let pairs =
    list.flat_map(sent, fn(ref) {
      case ref {
        card.LineRef(index:, ..) ->
          case list.drop(shown, index - 1) {
            [line, ..] -> line.states
            [] -> []
          }
        card.FactRef(..)
        | card.ClaimRef(..)
        | card.AnswerRef(..)
        | card.GapRef(..)
        | card.CountRef(..) -> []
      }
    })

  World(
    ..world,
    place: mark.Marked(stored),
    seen: set.union(world.seen, set.from_list(pairs)),
  )
}

fn apply(world: World, op: #(Int, Int, Int, Int)) -> #(World, Event) {
  let #(code, a, b, c) = op
  let e = a * 7919 + b * 104_729 + c

  case code {
    // A record arrives, about a fact and perhaps as a claim.
    k if k < 10 -> {
      let top = world.top + 1
      let world = World(..world, top:)
      let world = case a % 2 {
        0 ->
          World(
            ..world,
            positions: dict.insert(world.positions, 1 + b % facts_in_world, top),
          )
        _ -> world
      }

      #(
        case c % 3 {
          0 -> World(..world, claims: list.take([top, ..world.claims], 6))
          _ -> world
        },
        Quiet,
      )
    }

    // A fact changes standing, with a record that says so.
    k if k < 13 -> {
      let top = world.top + 1
      let fact_n = 1 + a % facts_in_world

      #(
        World(
          ..world,
          top:,
          standing: dict.insert(world.standing, fact_n, standing_named(b)),
          positions: dict.insert(world.positions, fact_n, top),
        ),
        Quiet,
      )
    }

    // A fact changes standing with no newer record. Section 8 leaves this to
    // `since`, so the position cannot catch it.
    k if k < 16 -> #(
      World(
        ..world,
        standing: dict.insert(
          world.standing,
          1 + a % facts_in_world,
          standing_named(b),
        ),
      ),
      Quiet,
    )

    k if k < 24 -> #(write(world, e), Quiet)

    // The reader reads the newest brief's cards.
    k if k < 29 -> #(
      World(
        ..world,
        held: Some(View(
          case world.briefs {
            [latest, ..] -> latest.number
            [] -> 0
          },
          input_for(world, newest(world)),
          world.place,
          world.lineage,
        )),
      ),
      Quiet,
    )

    k if k < 35 -> press(world, a * 5 + b)

    // A rewind raises the lineage, so no mark applies and no view can be pressed.
    35 -> #(
      World(
        ..world,
        lineage: world.lineage + 1,
        place: case world.place {
          mark.Marked(..) | mark.Rewound -> mark.Rewound
          mark.NoMark -> mark.NoMark
        },
        seen: set.new(),
      ),
      Rewinding,
    )

    // The cell of the previous brief is lost.
    36 -> #(World(..world, lose_next: True), Quiet)

    _ -> #(world, Quiet)
  }
}

/// Checks the cards of the newest brief for the reader as they stand, and says
/// what the check reached.
fn verify(world: World, before: mark.Place) -> Tally {
  let given = input_for(world, newest(world))
  let built = card.build(given, support.reader(), world.place)

  // A mark never moves back within a lineage.
  case before, world.place {
    mark.Marked(mark.Mark(old_seq, old_brief)),
      mark.Marked(mark.Mark(seq, brief_number))
    -> {
      assert seq >= old_seq
      assert brief_number >= old_brief
    }
    _, _ -> Nil
  }

  let table = specs_of(given)

  case world.place {
    mark.NoMark | mark.Rewound -> {
      assert built.counts.new == card.NotMarked

      list.each(built.cards, fn(one) {
        assert !card.is_new(one)
      })

      let unmarked =
        list.count(built.cards, fn(one) {
          case one {
            card.Dated(age: card.Unmarked, ..) -> True
            card.Dated(..) | card.Tally(..) -> False
          }
        })

      assert unmarked == list.length(built.cards)

      case world.place {
        mark.Rewound -> Tally(..nothing(), checks: 1, unmarked: 1, rewound: 1)
        mark.NoMark | mark.Marked(..) ->
          Tally(..nothing(), checks: 1, unmarked: 1)
      }
    }
    mark.Marked(mark.Mark(seq, _)) ->
      list.fold(built.cards, Tally(..nothing(), checks: 1), fn(total, one) {
        let assert Ok(spec) = list.key_find(table, card.ref(one))
          as "every card of the history is a line or a claim"
        let new = card.is_new(one)

        case spec.kind {
          support.LineKind -> {
            let unseen = !seen_every(world, one, given)
            let by_position = spec.pos > seq

            // A mark never hides what decision 6 calls new.
            case by_position || unseen {
              True -> {
                assert new
              }
              False -> Nil
            }

            case new, by_position, unseen {
              False, _, _ -> add(total, Tally(..nothing(), lines_before: 1))
              True, False, True ->
                add(total, Tally(..nothing(), new_unseen_only: 1))
              True, False, False -> add(total, Tally(..nothing(), new_noise: 1))
              True, True, _ -> total
            }
          }
          support.RowKind
          | support.WaitingKind
          | support.ClaimKind
          | support.AnswerKind
          | support.GapKind -> {
            assert new == { spec.pos > seq }

            total
          }
        }
      })
  }
}

/// Whether every fact a line cites was sent to the reader in the standing the
/// line shows.
fn seen_every(world: World, one: card.Card, given: input.Input) -> Bool {
  let shown = case world.briefs {
    [latest, ..] -> latest.where
    [] -> []
  }

  case card.ref(one), given.brief {
    card.LineRef(index:, ..), Some(_) ->
      case list.drop(shown, index - 1) {
        [line, ..] ->
          list.all(line.states, fn(pair) { set.contains(world.seen, pair) })
        [] -> True
      }
    _, _ -> True
  }
}

/// Runs a history, checking after every step, and says what it reached.
fn run(ops: List(#(Int, Int, Int, Int))) -> Tally {
  let #(_, total) =
    list.fold(ops, #(start(), nothing()), fn(state, op) {
      let #(world, total) = state
      let #(moved, event) = apply(world, op)
      let checked = add(total, verify(moved, world.place))

      #(moved, case event {
        Applied -> add(checked, Tally(..nothing(), applied: 1))
        Refused -> add(checked, Tally(..nothing(), refused: 1))
        Rewinding -> add(checked, Tally(..nothing(), rewinds: 1))
        Quiet -> checked
      })
    })

  total
}

/// The history drawn from `seed`: 1 to 60 steps.
fn ops_from(drawn: Int) -> List(#(Int, Int, Int, Int)) {
  let length = 1 + next(drawn) / 7 % 60

  list.index_map(list.repeat(Nil, length), fn(_, i) {
    let x = next(drawn * 1013 + i * 7919)
    let y = next(x)
    let z = next(y)

    #(x / 7 % 40, y / 7 % 51, z / 7 % 51, next(z) / 7 % 51)
  })
}

pub fn a_mark_never_hides_what_decision_six_calls_new_in_any_history_test() {
  qcheck.run(config(1), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let _ = run(ops_from(drawn))

    Nil
  })
}

// What the generated histories reach, counted over 300 histories drawn from the
// seeds above. The minimums were chosen before the first run. A history has 30
// steps on average and each step checks the newest brief, so about 9,000 checks
// are made. A step is a rewind one time in 40, which is about 225 in all, and 100
// is less than half of that. A step presses one time in 7, about 1,300, and
// half or more of the presses reach a view, so 200 applied and 30 refused are
// well below what is drawn. A reader is unmarked after a rewind until the next
// press lands, which is a few steps, so 100 such checks is small. About a third
// of the checks have a valid mark with a line to read, so 200 lines that are not
// new, and 50 that are new only because a fact was never sent to the reader, are
// small shares of the lines drawn.
pub fn the_generated_histories_reach_marks_rewinds_and_hidden_lines_test() {
  let total =
    list.fold(support.seeds(300), nothing(), fn(sum, drawn) {
      add(sum, run(ops_from(drawn)))
    })

  assert total.checks >= 3000
  assert total.rewinds >= 100
  assert total.applied >= 200
  assert total.refused >= 30
  assert total.rewound >= 100
  assert total.unmarked >= 500
  assert total.lines_before >= 200
  assert total.new_unseen_only >= 50
}
