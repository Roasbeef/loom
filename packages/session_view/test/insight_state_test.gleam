//// State from links, and the harness's own counts.

import gleam/int
import gleam/list
import gleam/set
import insight_support as support
import qcheck
import session_view/insight/fact.{type Fact}
import session_view/insight/state

const sweep_seed = 20_261_132

fn lineage(ids: List(String)) -> set.Set(String) {
  set.from_list(ids)
}

fn standings(
  facts: List(Fact),
  on: List(String),
) -> List(#(Int, state.Standing)) {
  state.work_out(facts, lineage(on))
  |> list.map(fn(one) { #(one.fact.n, one.standing) })
}

pub fn a_fact_is_current_unless_a_later_fact_links_to_it_test() {
  let facts = [
    support.stored(1, fact.Decision, fact.FromClaim, ["e1"], []),
    support.stored(2, fact.Decision, fact.FromClaim, ["e2"], [
      fact.Link(fact.Replaces, 1),
    ]),
  ]

  assert standings(facts, ["e1", "e2"])
    == [#(1, state.Closed(fact.Replaces, 2)), #(2, state.Current)]
}

pub fn the_latest_link_decides_test() {
  let facts = [
    support.stored(1, fact.Decision, fact.FromClaim, ["e1"], []),
    support.stored(2, fact.Decision, fact.FromClaim, ["e1"], [
      fact.Link(fact.Replaces, 1),
    ]),
    support.stored(3, fact.Decision, fact.FromClaim, ["e1"], [
      fact.Link(fact.Corrects, 1),
    ]),
  ]

  let assert [first, ..] = standings(facts, ["e1"])

  assert first == #(1, state.Closed(fact.Corrects, 3))
}

pub fn a_blocker_closes_only_on_a_tool_result_test() {
  let blocker = support.stored(1, fact.Blocker, fact.FromResult, ["e1"], [])
  let by_result =
    support.stored(2, fact.Event, fact.FromResult, ["e2"], [
      fact.Link(fact.Resolves, 1),
    ])
  let by_claim =
    support.stored(2, fact.Event, fact.FromClaim, ["e2"], [
      fact.Link(fact.Resolves, 1),
    ])

  assert standings([blocker, by_result], ["e1", "e2"])
    == [#(1, state.Closed(fact.Resolves, 2)), #(2, state.Current)]
  assert standings([blocker, by_claim], ["e1", "e2"])
    == [#(1, state.ClaimedClosed(fact.Resolves, 2)), #(2, state.Current)]
}

pub fn a_caveat_follows_the_same_basis_rule_for_every_link_test() {
  let caveat = support.stored(1, fact.Caveat, fact.FromResult, ["e1"], [])

  list.each([fact.Resolves, fact.Replaces, fact.Corrects], fn(rel) {
    let later =
      support.stored(2, fact.Event, fact.FromClaim, ["e2"], [fact.Link(rel, 1)])
    let assert [first, ..] = standings([caveat, later], ["e1", "e2"])

    assert first == #(1, state.ClaimedClosed(rel, 2))
  })
}

pub fn a_claim_based_link_closes_other_kinds_test() {
  let decision = support.stored(1, fact.Decision, fact.FromResult, ["e1"], [])
  let later =
    support.stored(2, fact.Decision, fact.FromClaim, ["e2"], [
      fact.Link(fact.Replaces, 1),
    ])
  let assert [first, ..] = standings([decision, later], ["e1", "e2"])

  assert first == #(1, state.Closed(fact.Replaces, 2))
}

pub fn a_claimed_closure_stays_open_and_a_closed_one_does_not_test() {
  let blocker = support.stored(1, fact.Blocker, fact.FromResult, ["e1"], [])
  let by_claim =
    support.stored(2, fact.Event, fact.FromClaim, ["e2"], [
      fact.Link(fact.Resolves, 1),
    ])
  let by_result =
    support.stored(2, fact.Event, fact.FromResult, ["e2"], [
      fact.Link(fact.Resolves, 1),
    ])
  let open = fn(facts) {
    state.work_out(facts, lineage(["e1", "e2"]))
    |> list.filter(state.is_open)
    |> list.map(fn(one) { one.fact.n })
  }

  assert open([blocker, by_claim]) == [1]
  assert open([blocker, by_result]) == []
}

pub fn a_fact_off_the_lineage_takes_no_part_and_neither_do_its_links_test() {
  let blocker = support.stored(1, fact.Blocker, fact.FromResult, ["e1"], [])
  let off =
    support.stored(2, fact.Event, fact.FromResult, ["e9"], [
      fact.Link(fact.Resolves, 1),
    ])

  assert standings([blocker, off], ["e1"]) == [#(1, state.Current)]
}

pub fn a_fact_with_one_cite_off_the_lineage_is_off_test() {
  let one = support.stored(1, fact.Event, fact.FromResult, ["e1", "e9"], [])

  assert standings([one], ["e1"]) == []
}

pub fn a_rewind_brings_the_earlier_state_back_without_deleting_test() {
  let blocker = support.stored(1, fact.Blocker, fact.FromResult, ["e1"], [])
  let fix =
    support.stored(2, fact.Event, fact.FromResult, ["e2"], [
      fact.Link(fact.Resolves, 1),
    ])
  let facts = [blocker, fix]

  assert standings(facts, ["e1", "e2"])
    == [#(1, state.Closed(fact.Resolves, 2)), #(2, state.Current)]
  assert standings(facts, ["e1"]) == [#(1, state.Current)]
  assert standings(facts, ["e1", "e2"])
    == [#(1, state.Closed(fact.Resolves, 2)), #(2, state.Current)]
}

pub fn a_link_that_points_forward_or_at_itself_is_ignored_test() {
  let first =
    support.stored(1, fact.Decision, fact.FromClaim, ["e1"], [
      fact.Link(fact.Replaces, 2),
      fact.Link(fact.Replaces, 1),
    ])
  let second = support.stored(2, fact.Decision, fact.FromClaim, ["e1"], [])

  assert standings([first, second], ["e1"])
    == [#(1, state.Current), #(2, state.Current)]
}

pub fn a_link_to_a_missing_fact_is_ignored_test() {
  let one =
    support.stored(2, fact.Decision, fact.FromClaim, ["e1"], [
      fact.Link(fact.Replaces, 1),
    ])

  assert standings([one], ["e1"]) == [#(2, state.Current)]
}

fn many_blockers(count: Int) -> List(state.Derived) {
  support.upto(count)
  |> list.map(fn(n) {
    support.derived(
      support.stored(n, fact.Blocker, fact.FromResult, ["e1"], []),
      state.Current,
    )
  })
}

pub fn a_request_shows_sixty_open_facts_then_fifteen_others_test() {
  let others =
    support.upto(40)
    |> list.map(fn(n) {
      support.derived(
        support.stored(n + 100, fact.Milestone, fact.FromResult, ["e1"], []),
        state.Current,
      )
    })
  let shown = state.shown_for_request(list.append(many_blockers(80), others))
  let numbers = list.map(shown, fn(one) { one.fact.n })

  assert list.length(shown) == 75
  assert list.count(numbers, fn(n) { n <= 80 }) == 60
  // The newest are kept, and the list stays in fact order.
  assert list.take(numbers, 2) == [21, 22]
  assert list.last(numbers) == Ok(140)
}

pub fn a_closed_fact_is_not_shown_and_a_claimed_one_is_test() {
  let closed =
    support.derived(
      support.stored(1, fact.Blocker, fact.FromResult, ["e1"], []),
      state.Closed(fact.Resolves, 3),
    )
  let claimed =
    support.derived(
      support.stored(2, fact.Blocker, fact.FromResult, ["e1"], []),
      state.ClaimedClosed(fact.Resolves, 3),
    )

  assert list.map(state.shown_for_request([closed, claimed]), fn(one) {
      one.fact.n
    })
    == [2]
}

pub fn a_live_fact_left_out_keeps_the_time_it_was_first_left_out_test() {
  let all = many_blockers(70)
  let shown = state.shown_for_request(all)
  let first = state.not_rechecked(all, shown, [], 111)

  assert list.map(first, fn(one) { one.fact }) == support.upto(10)
  assert list.all(first, fn(one) { one.since == 111 })

  let again = state.not_rechecked(all, shown, first, 222)

  assert list.all(again, fn(one) { one.since == 111 })
}

pub fn a_fact_shown_again_leaves_the_not_rechecked_list_test() {
  let all = many_blockers(61)
  let shown = state.shown_for_request(all)
  let listed = state.not_rechecked(all, shown, [], 5)

  assert listed == [state.Unseen(1, 5)]
  assert state.not_rechecked(all, all, listed, 6) == []
}

pub fn counts_failed_responses_and_continues_right_after_one_test() {
  let records = [
    support.person(1, "Alice", "start"),
    support.failed(2),
    support.person(3, "Alice", "continue"),
    support.failed(4),
    support.failed(5),
    support.person(6, "Alice", "OK, continue."),
    support.agent(7, "back"),
    support.person(8, "Alice", "continue"),
  ]

  assert state.counts(records) == state.Counts(3, 2)
}

pub fn a_continue_after_other_talk_is_not_counted_test() {
  let records = [
    support.failed(1),
    support.person(2, "Alice", "wait, check the config first"),
    support.person(3, "Alice", "continue"),
  ]

  assert state.counts(records) == state.Counts(1, 0)
}

pub fn only_a_person_can_send_the_continue_test() {
  let records = [support.failed(1), support.unknown(2, "continue")]

  assert state.counts(records) == state.Counts(1, 0)
}

pub fn continue_means_the_whole_message_test() {
  assert state.is_continue("continue")
  assert state.is_continue("Try again!")
  assert state.is_continue("ok keep going")
  assert !state.is_continue("continue with plan b")
  assert !state.is_continue("")
}

// Everything that was stored stays exactly as it was stored.
pub fn facts_never_change_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))

  qcheck.run(config, facts_generator(), fn(facts) {
    let on = list.flat_map(facts, fn(one) { one.cites }) |> set.from_list
    let derived = state.work_out(facts, on)

    assert list.map(derived, fn(one) { one.fact })
      == list.sort(facts, fn(a, b) { int.compare(a.n, b.n) })
  })
}

// State over a prefix of the lineage depends only on that prefix: facts that
// cite a record outside it cannot change it.
pub fn state_over_a_prefix_depends_only_on_that_prefix_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let generator = qcheck.tuple2(facts_generator(), qcheck.bounded_int(0, 6))

  qcheck.run(config, generator, fn(drawn) {
    let #(facts, cut) = drawn
    let prefix = list.map(support.upto(cut), fn(i) { "e" <> int.to_string(i) })
    let inside =
      list.filter(facts, fn(one) {
        list.all(one.cites, list.contains(prefix, _))
      })

    assert standings(facts, prefix) == standings(inside, prefix)
  })
}

// Facts whose records are off the lineage have no effect on the rest.
pub fn records_off_the_lineage_have_no_effect_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator = qcheck.tuple2(facts_generator(), facts_generator())

  qcheck.run(config, generator, fn(drawn) {
    let #(on, off) = drawn
    let shifted =
      list.map(off, fn(one) {
        fact.Fact(
          ..one,
          n: one.n + 100,
          cites: ["off-lineage"],
          links: list.map(one.links, fn(link) { fact.Link(link.rel, link.to) }),
        )
      })
    let names = list.flat_map(on, fn(one) { one.cites })

    assert standings(list.append(on, shifted), names) == standings(on, names)
  })
}

/// Random fact lists: numbers 1..n, cites among e1..e6, links to earlier
/// numbers, any kind and basis.
fn facts_generator() -> qcheck.Generator(List(Fact)) {
  qcheck.generic_list(
    elements_from: qcheck.tuple4(
      qcheck.bounded_int(0, 5),
      qcheck.bounded_int(0, 1),
      qcheck.bounded_int(1, 6),
      qcheck.bounded_int(0, 2),
    ),
    length_from: qcheck.bounded_int(0, 8),
  )
  |> qcheck.map(fn(draws) {
    list.index_map(draws, fn(draw, index) {
      let #(kind, basis, cite, link) = draw
      let n = index + 1

      support.stored(
        n,
        kind_of(kind),
        case basis {
          0 -> fact.FromResult
          _ -> fact.FromClaim
        },
        ["e" <> int.to_string(cite)],
        case n > 1 && link > 0 {
          True -> [fact.Link(rel_of(link), n - 1)]
          False -> []
        },
      )
    })
  })
}

fn kind_of(n: Int) -> fact.Kind {
  case n {
    0 -> fact.Decision
    1 -> fact.Milestone
    2 -> fact.Blocker
    3 -> fact.Event
    4 -> fact.Progress
    _ -> fact.Caveat
  }
}

fn rel_of(n: Int) -> fact.Rel {
  case n {
    1 -> fact.Resolves
    _ -> fact.Corrects
  }
}
