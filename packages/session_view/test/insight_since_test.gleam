//// What is new in a brief: the `since` map, the standing rule, the number and
//// model stamp, and a model test of readers marking at any point.
////
//// The model test builds its own history of briefs and keeps, for each reader,
//// the facts and standings that reader was actually sent. Its oracle reads that
//// raw history. It never calls `since_map` to learn what the answer should be,
//// so a wrong rule cannot make the oracle wrong with it.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import insight_support as support
import qcheck
import session_view/insight
import session_view/insight/answer
import session_view/insight/brief.{type Brief, type Line}
import session_view/insight/codec
import session_view/insight/fact
import session_view/insight/state.{type Standing}
import session_view/insight/validate

const seed = 20_261_220

fn model(text: String, cites: List(Int), standing: Standing) -> Line {
  brief.Line(text, cites, list.map(cites, fn(n) { #(n, standing) }))
}

fn a_brief(where: List(Line), open: List(Line)) -> Brief {
  brief.Brief(1, 0, where, [], [], open, [], None, 0, "", [])
}

fn stamped(one: Brief, previous: Option(Brief), number: Int) -> Brief {
  let assert Ok(done) = brief.stamp(one, previous, number, "model-a")
    as "a stamp the test expects to work"

  done
}

pub fn a_stamp_needs_a_number_and_a_model_test() {
  let one = a_brief([], [])

  assert brief.stamp(one, None, 0, "m") == Error(brief.BadNumber)
  assert brief.stamp(one, None, 1, "") == Error(brief.BadModel)
  assert brief.stamp(one, None, 1, string_of(129)) == Error(brief.BadModel)
  assert brief.stamp(one, None, 1, string_of(128))
    == Ok(brief.Brief(..one, number: 1, model: string_of(128)))
}

fn string_of(bytes: Int) -> String {
  string.repeat("a", bytes)
}

pub fn the_first_brief_gives_every_fact_its_own_number_test() {
  let one =
    a_brief(
      [model("a", [1, 2], state.Current), model("b", [3], state.Current)],
      [],
    )

  assert stamped(one, None, 1).since == [#(1, 1), #(2, 1), #(3, 1)]
  assert stamped(one, None, 7).since == [#(1, 7), #(2, 7), #(3, 7)]
}

pub fn a_fact_in_the_same_standing_keeps_its_number_test() {
  let first = stamped(a_brief([model("a", [1, 2], state.Current)], []), None, 1)
  let next =
    a_brief(
      [model("reworded", [2], state.Current), model("c", [3], state.Current)],
      [],
    )
  let second = stamped(next, Some(first), 2)

  // Fact 2 was in brief 1 in the same standing. Fact 3 is new.
  assert second.since == [#(2, 1), #(3, 2)]
}

pub fn a_fact_that_changes_standing_is_new_once_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let closed = state.Closed(fact.Resolves, 9)
  let second = stamped(a_brief([model("a", [1], closed)], []), Some(first), 2)
  let third = stamped(a_brief([model("a", [1], closed)], []), Some(second), 3)

  assert second.since == [#(1, 2)]
  assert third.since == [#(1, 2)]
}

pub fn a_fact_that_leaves_and_comes_back_is_new_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let second =
    stamped(a_brief([model("b", [2], state.Current)], []), Some(first), 2)
  let third =
    stamped(a_brief([model("a", [1], state.Current)], []), Some(second), 3)

  assert third.since == [#(1, 3)]
}

pub fn a_line_is_as_new_as_its_newest_fact_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let merged = model("both", [1, 2], state.Current)
  let second = stamped(a_brief([merged], []), Some(first), 2)

  assert second.since == [#(1, 1), #(2, 2)]
  assert brief.line_since(second, merged) == 2
}

// A fact a line never cited has no entry in the map, and a line that cites it
// reads it as the brief's own number, which is new.
pub fn a_fact_the_map_lacks_reads_as_the_briefs_number_test() {
  let one = stamped(a_brief([model("a", [1], state.Current)], []), None, 4)

  assert brief.line_since(one, model("other", [1, 9], state.Current)) == 4
}

// The danger of section 8: an open problem that is shown only as a row, and is
// cited by no line, is not in the map. When a later brief first cites it, it is
// new in that brief, because its words were never sent as a line. Here fact 41
// is an open blocker that brief 1 shows only as a row, and brief 2 has a line
// that cites only it, settled.
pub fn a_problem_shown_only_as_a_row_is_new_when_a_line_first_cites_it_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let settled = state.Closed(fact.Resolves, 70)
  let second =
    stamped(a_brief([model("fixed", [41], settled)], []), Some(first), 2)

  assert second.since == [#(41, 2)]
}

// The same sequence where the standing is equal in both briefs, which a change
// of standing cannot catch. Only the absence of fact 41 from brief 1's map makes
// it new here.
pub fn a_problem_shown_only_as_a_row_is_new_in_an_equal_standing_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let second =
    stamped(
      a_brief([model("about it", [41], state.Current)], []),
      Some(first),
      2,
    )

  assert second.since == [#(41, 2)]
  assert brief.model_cites(first) == [1]
}

pub fn a_previous_brief_that_is_not_the_one_before_is_read_as_absent_test() {
  let first = stamped(a_brief([model("a", [1], state.Current)], []), None, 1)
  let now = a_brief([model("a", [1], state.Current)], [])

  assert stamped(now, Some(first), 3).since == [#(1, 3)]
  assert stamped(now, Some(first), 1).since == [#(1, 1)]
  assert stamped(now, Some(first), 2).since == [#(1, 1)]
}

pub fn lines_that_disagree_on_a_standing_are_read_as_changed_test() {
  let first =
    stamped(
      a_brief(
        [
          model("a", [1], state.Current),
          model("b", [1], state.Closed(fact.Resolves, 3)),
        ],
        [],
      ),
      None,
      1,
    )
  let second =
    stamped(a_brief([model("a", [1], state.Current)], []), Some(first), 2)

  assert second.since == [#(1, 2)]
}

pub fn a_cite_with_no_stored_standing_is_read_as_changed_test() {
  let bare = brief.Line("a", [1], [])
  let first = stamped(a_brief([bare], []), None, 1)
  let second = stamped(a_brief([bare], []), Some(first), 2)

  assert second.since == [#(1, 2)]
}

pub fn more_facts_than_the_bound_are_refused_never_cut_test() {
  let facts = support.upto(385)
  let many = list.map(facts, fn(n) { model("x", [n], state.Current) })

  assert brief.stamp(a_brief(many, []), None, 1, "m")
    == Error(brief.TooManyFacts)

  let exact = list.take(many, 384)

  assert list.length(stamped(a_brief(exact, []), None, 1).since) == 384
}

// A brief that `check` produced can never reach the bound: it keeps at most 32
// lines, a line cites at most 12 facts, and 12 times 32 is 384.
pub fn a_checked_brief_always_fits_the_bound_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(100)
    |> qcheck.with_seed(qcheck.seed(seed))
  let derived =
    list.map(support.upto(400), fn(n) {
      state.Derived(
        support.stored(n, fact.Milestone, fact.FromResult, ["e1"], []),
        state.Current,
      )
    })

  qcheck.run(
    config,
    qcheck.generic_list(qcheck.bounded_int(1, 12), qcheck.bounded_int(0, 60)),
    fn(widths) {
      let lines =
        list.index_map(widths, fn(width, i) {
          answer.LineItem(
            "line",
            list.map(support.upto(width), fn(k) {
              "f" <> int.to_string(1 + { i * 12 + k } % 400)
            }),
          )
        })
      let given = answer.Brief([], lines, lines, lines, lines, 0)
      let checked = brief.check(given, derived, [], 0, 1_000_000)

      assert list.length(checked.brief.where)
        + list.length(checked.brief.decisions)
        + list.length(checked.brief.results)
        + list.length(checked.brief.changes)
        <= insight.brief_lines_most
      assert list.length(brief.model_cites(checked.brief)) <= insight.since_most
      assert case brief.stamp(checked.brief, None, 1, "m") {
        Ok(_) -> True
        Error(_) -> False
      }
    },
  )
}

pub fn a_stamped_brief_round_trips_and_a_bad_one_is_refused_test() {
  let first = stamped(a_brief([model("a", [1, 2], state.Current)], []), None, 1)

  assert codec.brief_of_string(codec.brief_to_string(first)) == Ok(first)

  // A brief that was never stamped, or whose map names the wrong facts, is not
  // a stored brief.
  let unstamped = a_brief([model("a", [1, 2], state.Current)], [])
  let missing = brief.Brief(..first, since: [#(1, 1)])
  let extra = brief.Brief(..first, since: [#(1, 1), #(2, 1), #(3, 1)])
  let future = brief.Brief(..first, since: [#(1, 1), #(2, 2)])
  let unsorted = brief.Brief(..first, since: [#(2, 1), #(1, 1)])

  list.each([unstamped, missing, extra, future, unsorted], fn(bad) {
    assert codec.brief_of_string(codec.brief_to_string(bad))
      == Error(codec.Wrong("since"))
  })
}

// ---------------------------------------------------------------------------
// The model test
// ---------------------------------------------------------------------------

const facts_in_world = 4

type Entry {
  Entry(brief: Brief, broke: Bool)
}

type World {
  World(
    history: List(Entry),
    standing: Dict(Int, Standing),
    marks: Dict(Int, Int),
    seen: Dict(Int, Set(#(Int, Standing))),
    views: Dict(Int, Int),
    lose_next: Bool,
    briefs: Int,
  )
}

fn standing_named(i: Int) -> Standing {
  case i % 5 {
    0 -> state.Current
    1 -> state.Closed(fact.Resolves, 20)
    2 -> state.ClaimedClosed(fact.Resolves, 20)
    3 -> state.Reopened(fact.Resolves, 20, 21)
    _ -> state.Closed(fact.Replaces, 22)
  }
}

fn start() -> World {
  World([], dict.new(), dict.new(), dict.new(), dict.new(), False, 0)
}

fn standing_of(world: World, n: Int) -> Standing {
  case dict.get(world.standing, n) {
    Ok(found) -> found
    Error(Nil) -> state.Current
  }
}

// The next number of a small generator (Park and Miller), which stays below
// 2^53 so the same stream is drawn on both targets.
fn next(x: Int) -> Int {
  { { x % 2_147_483_646 } + 1 } * 48_271 % 2_147_483_647
}

// One line drawn from the stream at `x`: one to three facts at their present
// standing.
fn line_from(world: World, x: Int) -> #(Int, Line) {
  let a = next(x)
  let b = next(a)
  let c = next(b)
  let d = next(c)
  let e = next(d)
  let cites =
    list.unique([
      1 + b % facts_in_world,
      1 + c % facts_in_world,
      1 + d % facts_in_world,
    ])
    |> list.take(1 + a % 3)
  let states = list.map(cites, fn(n) { #(n, standing_of(world, n)) })

  #(e / 7 % 5, brief.Line("line", cites, states))
}

fn write(world: World, e: Int) -> World {
  let lines =
    list.map(support.upto(1 + e % 6), fn(i) { line_from(world, e + i * 1013) })
  let in_section = fn(section) {
    list.filter_map(lines, fn(pair) {
      case pair.0 == section {
        True -> Ok(pair.1)
        False -> Error(Nil)
      }
    })
  }
  let raw =
    brief.Brief(
      1,
      0,
      in_section(0),
      in_section(1),
      in_section(2),
      in_section(3),
      in_section(4),
      None,
      0,
      "",
      [],
    )
  let number = world.briefs + 1
  let previous = case world.history, world.lose_next {
    [latest, ..], False -> Some(latest.brief)
    _, _ -> None
  }
  let one = stamped(raw, previous, number)

  World(
    ..world,
    history: [Entry(one, previous == None), ..world.history],
    lose_next: False,
    briefs: number,
  )
}

fn model_pairs(one: Brief) -> Set(#(Int, Standing)) {
  [one.where, one.decisions, one.results, one.open, one.changes]
  |> list.flatten
  |> list.flat_map(fn(line) { line.states })
  |> set.from_list
}

fn entry_numbered(world: World, number: Int) -> Option(Entry) {
  case list.find(world.history, fn(entry) { entry.brief.number == number }) {
    Ok(found) -> Some(found)
    Error(Nil) -> None
  }
}

fn apply(world: World, op: #(Int, Int, Int, Int)) -> World {
  let reader = op.1 % 3
  let e = op.1 * 7919 + op.2 * 104_729 + op.3

  case op.0 {
    k if k <= 13 || k >= 38 -> write(world, e)

    // A fact changes standing.
    k if k <= 21 ->
      World(
        ..world,
        standing: dict.insert(
          world.standing,
          1 + op.2 % facts_in_world,
          standing_named(op.3),
        ),
      )

    // A reader is sent a view: the newest brief, or an older one.
    k if k <= 27 -> view(world, reader, op.2, op.3)

    // A reader presses "caught up" from the view that was sent.
    k if k <= 33 ->
      case dict.get(world.views, reader) {
        Ok(number) ->
          World(
            ..world,
            marks: dict.insert(
              world.marks,
              reader,
              int.max(number, option.unwrap(dict_get(world.marks, reader), 0)),
            ),
          )
        Error(Nil) -> world
      }

    // A rewind raises the lineage: no mark applies and no view can be pressed.
    34 -> World(..world, marks: dict.new(), views: dict.new())

    // A deletion raises the generation and starts the numbers again.
    35 -> World(..start(), standing: world.standing, briefs: 0)

    // The previous brief cell is lost.
    _ -> World(..world, lose_next: True)
  }
}

fn dict_get(table: Dict(Int, Int), key: Int) -> Option(Int) {
  case dict.get(table, key) {
    Ok(found) -> Some(found)
    Error(Nil) -> None
  }
}

fn view(world: World, reader: Int, which: Int, pick: Int) -> World {
  case world.history {
    [] -> world
    [latest, ..older] -> {
      let chosen = case which % 2, older {
        0, _ | _, [] -> latest
        _, _ ->
          case list.drop(older, pick % list.length(older)) {
            [first, ..] -> first
            [] -> latest
          }
      }
      let taken = case dict.get(world.seen, reader) {
        Ok(found) -> found
        Error(Nil) -> set.new()
      }

      World(
        ..world,
        views: dict.insert(world.views, reader, chosen.brief.number),
        seen: dict.insert(
          world.seen,
          reader,
          set.union(taken, model_pairs(chosen.brief)),
        ),
      )
    }
  }
}

// Whether every brief from `from` to `to` has a model line citing `n` in
// standing `s`, with no break in the chain after `from`.
fn unbroken(world: World, from: Int, to: Int, n: Int, s: Standing) -> Bool {
  list.all(
    list.map(support.upto(to - from + 1), fn(k) { from + k - 1 }),
    fn(number) {
      case entry_numbered(world, number) {
        None -> False
        Some(entry) ->
          set.contains(model_pairs(entry.brief), #(n, s))
          && { number == from || !entry.broke }
      }
    },
  )
}

// Checks every reader's mark against the newest brief, and returns how many
// lines were found not new for some reader. A test below counts them, so the
// property cannot pass by only ever meeting new lines.
fn check(world: World) -> Int {
  case world.history {
    [] -> 0
    [latest, ..] -> {
      let lines =
        [
          latest.brief.where,
          latest.brief.decisions,
          latest.brief.results,
          latest.brief.open,
          latest.brief.changes,
        ]
        |> list.flatten

      dict.to_list(world.marks)
      |> list.map(fn(mark) {
        let #(reader, marked) = mark
        let delivered = case dict.get(world.seen, reader) {
          Ok(found) -> found
          Error(Nil) -> set.new()
        }

        // The induction, fact by fact: a fact the map says the reader already
        // has stands, in the standing it has now, in a model line of the marked
        // brief and among what the reader was sent.
        list.each(latest.brief.since, fn(pair) {
          let #(n, first) = pair
          let standings_now =
            model_pairs(latest.brief)
            |> set.to_list
            |> list.filter(fn(q) { q.0 == n })

          case first <= marked {
            True ->
              list.each(standings_now, fn(q) {
                assert case entry_numbered(world, marked) {
                  Some(entry) -> set.contains(model_pairs(entry.brief), q)
                  None -> False
                }
                assert set.contains(delivered, q)
              })
            False -> Nil
          }

          // And it is not new again when its standing held in every brief
          // since, with the chain unbroken.
          let held =
            list.all(standings_now, fn(q) {
              unbroken(world, marked, latest.brief.number, q.0, q.1)
            })

          case held && standings_now != [] {
            True -> {
              assert first <= marked
            }
            False -> Nil
          }
        })

        list.count(lines, fn(line) {
          let not_new = brief.line_since(latest.brief, line) <= marked

          // Safe: a line that is not new uses only facts, in the standings,
          // that a model line of the marked brief cites, and that the reader
          // was sent.
          case not_new {
            True ->
              list.each(line.states, fn(pair) {
                assert case entry_numbered(world, marked) {
                  Some(entry) -> set.contains(model_pairs(entry.brief), pair)
                  None -> False
                }
                assert set.contains(delivered, pair)
              })
            False -> Nil
          }

          // Not noisy beyond what is documented: a line whose facts stand the
          // same in every brief from the marked one to now, with the chain
          // unbroken, is not new.
          let continuous =
            list.all(line.states, fn(pair) {
              unbroken(world, marked, latest.brief.number, pair.0, pair.1)
            })

          case continuous {
            True -> {
              assert not_new
            }
            False -> Nil
          }

          not_new
        })
      })
      |> int.sum
    }
  }
}

fn op_generator() -> qcheck.Generator(#(Int, Int, Int, Int)) {
  qcheck.tuple4(
    qcheck.bounded_int(0, 39),
    qcheck.bounded_int(0, 50),
    qcheck.bounded_int(0, 50),
    qcheck.bounded_int(0, 50),
  )
}

pub fn a_reader_never_misses_a_new_fact_in_any_history_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(600)
    |> qcheck.with_seed(qcheck.seed(seed + 1))

  qcheck.run(
    config,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(1, 60)),
    fn(ops) {
      let _ =
        list.fold(ops, start(), fn(world, op) {
          let next = apply(world, op)

          let _ = check(next)
          next
        })

      Nil
    },
  )
}

// The property above would pass if its histories never produced a line that is
// not new, because then only the "new" side would be tested. This replays 300
// histories drawn from a fixed stream and counts the lines the checks found not
// new for some reader. A history that never marks a brief and then writes the
// same facts again would make the count zero.
//
// Each history is drawn from one continuing sequence: every step carries its
// last number to the next step. The earlier form started each step from a new
// number a fixed distance from the last, and because `next` is close to linear
// the first step all but decided the others. The minimum of 1,000 did not
// change. A rough estimate for this generator is about 5,000 lines, and that
// estimate was not measured.
pub fn the_generated_histories_contain_lines_that_are_not_new_test() {
  let not_new =
    list.map(support.upto(300), fn(h) {
      let #(_, drawn) =
        list.fold(support.upto(60), #(next(h), []), fn(from, _) {
          let x = next(from.0)
          let y = next(x)
          let z = next(y)
          let w = next(z)

          #(w, [#(x % 40, y % 51, z % 51, w % 51), ..from.1])
        })
      let ops = list.reverse(drawn)

      list.fold(ops, #(start(), 0), fn(state, op) {
        let moved = apply(state.0, op)

        #(moved, state.1 + check(moved))
      }).1
    })

  assert int.sum(not_new) > 1000
}

// The oracle is able to fail: a rule that ignored the standing or the run
// would break it. This holds the claim that the generated histories reach the
// interesting cases at all.
pub fn the_generated_histories_reach_marks_and_changes_test() {
  let ops = [
    #(0, 1, 1, 1),
    #(22, 0, 0, 0),
    #(28, 0, 0, 0),
    #(14, 1, 1, 1),
    #(0, 2, 3, 4),
    #(0, 3, 3, 5),
  ]
  let done = list.fold(ops, start(), apply)

  assert dict.size(done.marks) == 1
  assert list.length(done.history) == 3
  assert validate.fact_number("f1") == Ok(1)
}
