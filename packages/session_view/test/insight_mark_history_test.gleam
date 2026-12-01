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
    /// A second slot for a view, so that a press can come from an older view than
    /// the newest one the reader holds (the proof's `B < mb` case).
    held_b: Option(View),
    lineage: Int,
  )
}

/// What a step did, for the census.
type Event {
  Quiet
  Applied

  /// A press that was applied from a view of a brief below the brief of the mark
  /// stored before it. It counts as an applied press too.
  AppliedBehind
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
    /// The applied presses made from a view of an older brief than the stored
    /// mark's.
    older_applied: Int,
  )
}

fn nothing() -> Tally {
  Tally(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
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
    a.older_applied + b.older_applied,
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

/// A press from the view in `slot`, with the cards whose bits are set in `mask`
/// delivered.
fn press(world: World, slot: Option(View), mask: Int) -> #(World, Event) {
  case slot {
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

      // A view with no brief has no covered point, so no press can mark it.
      let target = case held.given.brief {
        Some(_) -> Some(#(c, held.number))
        None -> None
      }
      let risky =
        list.filter(built.cards, fn(one) {
          case specs_by(one) {
            Ok(spec) -> support.model_at_risk(held.place, spec, target)
            Error(Nil) -> False
          }
        })
      let sent =
        list.index_map(built.cards, fn(one, i) { #(i, one) })
        |> list.filter(fn(pair) { support.delivered(mask, pair.0) })
        |> list.map(fn(pair) { card.ref({ pair.1 }) })

      // The code picks the at-risk cards itself, and they are the model's.
      assert set.from_list(list.map(card.at_risk(built), card.ref))
        == set.from_list(list.map(risky, card.ref))

      case card.mark_to(built, sent, card.LastPage) {
        None -> #(world, Refused)
        Some(#(seq, brief_number)) -> {
          // A press from a view of an older brief than the stored mark's is the
          // case of the proof where the brief stays and only the sequence moves.
          let behind = case world.place {
            mark.Marked(mark.Mark(_, stored)) -> held.number < stored
            mark.NoMark | mark.Rewound -> False
          }

          #(land(world, held, sent, seq, brief_number), case behind {
            True -> AppliedBehind
            False -> Applied
          })
        }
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
    k if k < 29 -> #(World(..world, held: Some(read(world))), Quiet)

    k if k < 35 -> press(world, world.held, a * 5 + b)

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

    // The codes below are drawn only by `ops_marking_from`, never by `ops_from`,
    // whose codes are 0 to 39. A press that delivers every card, from slot A.
    40 -> press(world, world.held, every_card)

    // The reader reads the newest brief's cards into the second slot.
    41 -> #(World(..world, held_b: Some(read(world))), Quiet)

    // A press that delivers every card, from slot B.
    42 -> press(world, world.held_b, every_card)

    _ -> #(world, Quiet)
  }
}

/// A mask that has the bit of every card of a view set. A view has at most 5
/// lines and 6 claims.
const every_card = 1_048_575

/// The cards of the newest brief as a reader holds them after reading.
fn read(world: World) -> View {
  View(
    case world.briefs {
      [latest, ..] -> latest.number
      [] -> 0
    },
    input_for(world, newest(world)),
    world.place,
    world.lineage,
  )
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
        AppliedBehind ->
          add(checked, Tally(..nothing(), applied: 1, older_applied: 1))
        Refused -> add(checked, Tally(..nothing(), refused: 1))
        Rewinding -> add(checked, Tally(..nothing(), rewinds: 1))
        Quiet -> checked
      })
    })

  total
}

/// `count` steps drawn from one iterated stream that starts at `drawn`. Each
/// step takes four successive numbers `x`, `y`, `z` and `w` of the stream, and
/// `w` is the state the next step starts from. The code of a step is
/// `code(x)`, and the other three values are `y`, `z` and `w` reduced to 0 to 50.
/// The state is carried because the old form drew each step from
/// `next(drawn * 1013 + i * 7919)`, which is an almost linear sequence of
/// numbers, so each step all but decided the next.
fn steps_from(
  drawn: Int,
  count: Int,
  code: fn(Int) -> Int,
) -> List(#(Int, Int, Int, Int)) {
  let #(_, steps) =
    list.fold(list.repeat(Nil, count), #(next(drawn), []), fn(drawing, _) {
      let #(state, steps) = drawing
      let x = next(state)
      let y = next(x)
      let z = next(y)
      let w = next(z)

      #(w, [#(code(x), y / 7 % 51, z / 7 % 51, w / 7 % 51), ..steps])
    })

  list.reverse(steps)
}

/// The history drawn from `seed`: 1 to 60 steps.
fn ops_from(drawn: Int) -> List(#(Int, Int, Int, Int)) {
  let length = 1 + next(drawn) / 7 % 60

  steps_from(drawn, length, fn(x) { x / 7 % 40 })
}

pub fn a_mark_never_hides_what_decision_six_calls_new_in_any_history_test() {
  qcheck.run(config(1), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let _ = run(ops_from(drawn))

    Nil
  })
}

/// The history of exactly 48 steps drawn from `seed`, whose steps are chosen
/// from a table of 24 slots, so that the histories reach a valid mark often.
/// Each step is drawn by `steps_from`, as in `ops_from`: its code is
/// `marking_code(x / 7 % 24)` for the step's first value `x`, and the fact, the
/// mask and the other values are the step's other three values.
///
/// | Slots | Code | Step |
/// |---|---|---|
/// | 0-3 | 0 | record |
/// | 4 | 10 | standing with a record |
/// | 5-6 | 13 | standing with no record |
/// | 7-9 | 16 | write a brief |
/// | 10-13 | 24 | read into A |
/// | 14-15 | 41 | read into B |
/// | 16-18 | 40 | press A, all delivered |
/// | 19 | 29 | press A, random mask |
/// | 20-21 | 42 | press B, all delivered |
/// | 22 | 35 | rewind |
/// | 23 | 36 | lose the previous brief |
fn ops_marking_from(drawn: Int) -> List(#(Int, Int, Int, Int)) {
  steps_from(drawn, 48, fn(x) { marking_code(x / 7 % 24) })
}

/// The code of `apply` that a slot of the table of `ops_marking_from` stands for.
fn marking_code(slot: Int) -> Int {
  case slot {
    0 | 1 | 2 | 3 -> 0
    4 -> 10
    5 | 6 -> 13
    7 | 8 | 9 -> 16
    10 | 11 | 12 | 13 -> 24
    14 | 15 -> 41
    16 | 17 | 18 -> 40
    19 -> 29
    20 | 21 -> 42
    22 -> 35
    _ -> 36
  }
}

// The same checks over histories that reach a valid mark often. The checks are
// the ones `run` makes after every step, and the first property shares them.
pub fn a_mark_never_hides_what_decision_six_calls_new_in_marking_histories_test() {
  qcheck.run(config(2), qcheck.bounded_int(0, 1_000_000), fn(drawn) {
    let _ = run(ops_marking_from(drawn))

    Nil
  })
}

// What the generated histories reach. The properties draw their integers from
// qcheck, and the censuses use the fixed seeds of `support.seeds`, so a census
// shows what the generator reaches and not which cases a property ran. The
// minimums for checks, rewinds, refused and unmarked were chosen before the
// first run. `applied` was first set to 200, also before the first run, and that
// run failed with 64 applied presses, because the 200 had left out that a press
// is applied only when its random mask delivers every at-risk card. It is now
// 15. That was chosen after the run, from the estimate below and not from the
// 64, which was measured with the earlier step generator. `rewound`,
// `lines_before` and `new_unseen_only` had minimums here too. They moved to the
// second census, with higher minimums. A history has 30 steps on average
// and each step checks the newest brief, so about 9,150 steps and as many checks
// are made. A step is a rewind one time in 40, which is about 225 in all, and 100
// is less than half of that. A step is a press with a random mask 6 times in 40,
// about 1,370 of the 9,150 steps. A press is applied only if a view of the
// current lineage with a brief is held (about half the time) and the random mask
// delivers every at-risk card. With no mark that is every card, so the chance is
// about 2^-k for k cards, usually 3 to 6 percent. The mask never exceeds 300
// (`a * 5 + b` with `a` and `b` at most 50), so a view of 10 or more cards can
// never be applied. That gives about 60 applied presses, and a quarter of that,
// 15, is the minimum. This is why the second census exists: these histories
// reach a valid mark so rarely that it is the one to check marks, older views
// and hidden lines with, and it holds the minimums for them. A reader is
// unmarked after a rewind until the next press lands, so 500 unmarked checks is
// small, and 30 refused presses is well below what is drawn. The steps come from
// one iterated stream, so one step does not decide the next.
pub fn the_generated_histories_reach_marks_rewinds_and_hidden_lines_test() {
  let total =
    list.fold(support.seeds(300), nothing(), fn(sum, drawn) {
      add(sum, run(ops_from(drawn)))
    })

  assert total.checks >= 3000
  assert total.rewinds >= 100
  assert total.applied >= 15
  assert total.refused >= 30
  assert total.unmarked >= 500
}

// What the marking histories reach, over 300 histories of 48 steps from the
// fixed seeds. The minimums were worked out from the table of `ops_marking_from`
// before the first run, and none has changed. That run failed only
// `older_applied`, because the step generator then made each step all but
// decide the next. With `steps_from`, every minimum passes. The expected numbers
// below are estimates. All of the minimums are asserted together, as a tuple, so
// that one run shows every failure.
//
// - `checks`: every step checks once, so 300 histories of 48 steps make exactly
//   14,400.
// - `rewinds`: a rewind is 1 slot in 24, so 600 are expected and 300 is half.
// - `applied`: 5 slots in 24 are presses that deliver every card, which is
//   3,000 presses. Slot A holds a valid view about 0.8 of the time and slot B
//   about 0.67, and about 0.78 remain after the warm-up, so about 1,750 are
//   expected and 500 is under a third of that.
// - `refused`: the 600 presses with a random mask are mostly refused, and so are
//   the full presses on a view with no brief, so more than 300 are expected.
// - `rewound`: about 480 rewinds are of a marked reader, and about 10 steps pass
//   before the next applied press, so about 4,000 checks are of a rewound
//   reader.
// - `unmarked`: the warm-up before the first applied press and the time after a
//   rewind make about 7,000 unmarked checks.
// - `lines_before`: about 7,400 checks have a mark, with about 3 lines each, so
//   several thousand lines are not new and 1,000 is small.
// - `new_unseen_only`: 2 steps in 24 change a standing with no record and a brief
//   is written later, so more than 1,000 lines are new only because a fact was
//   not sent.
// - `older_applied`: a press of slot B is applied from an older view when the
//   stored mark's brief is newer than the brief of the view in slot B, which
//   happens when slot A read and marked a brief written after slot B was read.
//   This estimate was worked out after the first run. The slots out of 24
//   are: write 3, read into A 4, read into B 2, full press of A 3, full press of
//   B 2 and rewind 1. There are 14,400 x 2/24 = 1,200 reads into B, and about
//   85% of them come after a brief has been written, which leaves about 1,020.
//   Then these must happen, in this order. A write comes before another read
//   into B or a rewind: 3/(3+3) = 0.5. Next a read into A comes first:
//   4/(4+3) = 0.571. Next a full press of A comes first: 3/(3+3) = 0.5. Then on
//   average 2/3 of a press of B happens before the next read into B or rewind.
//   Multiplied together, that is 0.095. About 65% of these chains fit in the
//   rest of the 48 steps, so about 1,020 x 0.095 x 0.65 = about 60 are expected.
//   10 is a sixth of that, and it still fails if the generator stops reaching
//   the case.
//
// The steps come from one iterated stream, so one step does not decide the
// next.
pub fn the_marking_histories_reach_older_views_and_hidden_lines_test() {
  let total =
    list.fold(support.seeds(300), nothing(), fn(sum, drawn) {
      add(sum, run(ops_marking_from(drawn)))
    })

  assert #(
      total.checks == 14_400,
      total.rewinds >= 300,
      total.applied >= 500,
      total.refused >= 100,
      total.rewound >= 500,
      total.unmarked >= 2000,
      total.lines_before >= 1000,
      total.new_unseen_only >= 100,
      total.older_applied >= 10,
    )
    == #(True, True, True, True, True, True, True, True, True)
}

// Two devices. The first reads brief 1 into slot B. A record and a second brief
// follow, the second device reads brief 2 into slot A and presses it, so the
// mark is (11, 2). Then the first device presses slot B, which holds the older
// view: that press is applied, adds nothing, and the newer mark stays.
pub fn a_press_from_an_older_view_keeps_the_newer_mark_test() {
  let steps = [
    #(16, 0, 0, 0),
    #(41, 0, 0, 0),
    #(0, 1, 0, 1),
    #(16, 0, 0, 0),
    #(24, 0, 0, 0),
    #(40, 0, 0, 0),
    #(42, 0, 0, 0),
  ]
  let last =
    list.fold(steps, start(), fn(world, step) {
      let #(moved, _) = apply(world, step)

      moved
    })

  assert run(steps) == Tally(7, 5, 0, 2, 0, 0, 2, 0, 0, 1)
  assert last.place == mark.Marked(mark.Mark(11, 2))
}
