//// The most one part may add: 60 facts and 30 claims, counted when exceeded.

import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/set
import insight_support as support
import session_view/insight
import session_view/insight/answer
import session_view/insight/codec
import session_view/insight/drops
import session_view/insight/fact
import session_view/insight/progress
import session_view/insight/record
import session_view/insight/validate

fn lineage() -> List(record.Record) {
  [
    support.person(1, "Alice", "do the first part and keep the cache as it is"),
    support.result(2, "bash", "exit 0: 41 tests passed on commit abc1234"),
  ]
}

fn good_fact(i: Int) -> answer.FactItem {
  support.fact_item(
    "event",
    "tests ran " <> int.to_string(i),
    ["r2"],
    "41 tests passed",
  )
}

fn good_claim() -> answer.ClaimItem {
  support.claim_item(
    "chose",
    "chose the first part",
    "r1",
    "do the first part and keep",
    None,
  )
}

fn run(facts: List(answer.FactItem), claims: List(answer.ClaimItem)) {
  validate.extract(
    answer.Extract(facts, claims, 0),
    support.one_part(lineage()),
    validate.Context(1, 1, set.new(), []),
  )
}

pub fn a_part_keeps_the_first_sixty_facts_and_thirty_claims_test() {
  let done =
    run(list.map(support.upto(100), good_fact), list.repeat(good_claim(), 50))

  assert list.length(done.facts) == insight.part_facts_most
  assert list.length(done.claims) == insight.part_claims_most
  assert done.drops.over_part_cap == 40 + 20
  assert list.map(done.facts, fn(one) { one.n }) == support.upto(60)
  assert list.map(done.claims, fn(one) { one.n }) == support.upto(30)

  let assert [first, ..] = done.facts as "sixty facts were kept"

  assert first.says == fact.Says("tests ran 1", None)
}

pub fn a_part_at_the_cap_counts_nothing_test() {
  let done =
    run(list.map(support.upto(60), good_fact), list.repeat(good_claim(), 30))

  assert done.drops.over_part_cap == 0
  assert list.length(done.facts) == 60
  assert list.length(done.claims) == 30
}

pub fn items_that_fail_do_not_use_up_the_cap_test() {
  let junk = support.fact_item("nonsense", "x", ["r2"], "41 tests passed")
  let items =
    list.append(list.repeat(junk, 70), list.map(support.upto(60), good_fact))
  let done = run(items, [])

  assert list.length(done.facts) == 60
  assert done.drops.bad_kind == 70
  assert done.drops.over_part_cap == 0
}

pub fn the_counter_is_a_lost_item_and_is_stored_test() {
  let counted = drops.Drops(..drops.none, over_part_cap: 7)

  assert drops.lost(counted) == 7
  assert drops.merge(counted, counted).over_part_cap == 14

  let stored = progress.Progress(..progress.start(), drops: counted)

  assert codec.progress_of_string(codec.progress_to_string(stored))
    == Ok(stored)
}
