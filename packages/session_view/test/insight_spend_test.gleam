//// The spend rules: what may be reserved, how an attempt settles, what a crash
//// leaves, and the model test that the budget is never undercounted where a
//// cap is enforced.
////
//// The model test keeps its own ledger of what the provider billed, built from
//// the generated attempts alone. It never calls a rule to learn what a charge
//// should be, so a rule that is wrong cannot make the oracle wrong with it.

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck
import session_view/insight/codec
import session_view/insight/progress.{type Spend, Spend}
import session_view/insight/spend

const seed = 20_261_201

const limits = spend.Limits(450_000, 150_000)

pub fn a_reservation_is_prompt_framing_and_output_test() {
  assert spend.reservation(40_000, 8192) == 49_216
  assert spend.reservation(-5, -5) == 1024
}

pub fn the_output_follows_the_basis_and_never_a_model_test() {
  assert spend.output_of(spend.Enforced, spend.Extraction, 99) == 8192
  assert spend.output_of(spend.Enforced, spend.Briefs, 99) == 4096
  assert spend.output_of(spend.Estimate, spend.Extraction, 128_000) == 128_000
  assert spend.output_of(spend.Estimate, spend.Briefs, 128_000) == 128_000
  assert spend.can_undercount(spend.Estimate)
  assert !spend.can_undercount(spend.Enforced)
}

pub fn the_starting_limits_for_an_estimate_add_twice_the_output_test() {
  assert spend.start_limits(spend.Enforced, 128_000)
    == Ok(spend.Limits(450_000, 150_000))
  assert spend.start_limits(spend.Estimate, 128_000)
    == Ok(spend.Limits(706_000, 406_000))
  assert spend.start_limits(spend.Estimate, 20_000_000)
    == Error(spend.AtCeiling)
}

pub fn a_grant_adds_to_both_shares_and_stops_at_the_ceiling_test() {
  assert spend.grant(limits) == Ok(spend.Limits(900_000, 300_000))
  assert spend.grant(spend.Limits(19_700_000, 100)) == Error(spend.AtCeiling)
  assert spend.grant(spend.Limits(100, 19_900_000)) == Error(spend.AtCeiling)
  assert spend.grant(spend.Limits(19_550_000, 19_850_000))
    == Ok(spend.Limits(20_000_000, 20_000_000))
}

pub fn a_reservation_goes_to_one_share_only_test() {
  assert spend.reserve(progress.no_spend, spend.Extraction, limits, 10)
    == Ok(Spend(0, 0, 10, 0))
  assert spend.reserve(progress.no_spend, spend.Briefs, limits, 10)
    == Ok(Spend(0, 0, 0, 10))
}

pub fn nothing_is_reserved_while_something_is_reserved_test() {
  let held = Spend(0, 0, 0, 10)

  assert spend.reserve(held, spend.Extraction, limits, 1)
    == Error(spend.AlreadyReserved)
  assert spend.reserve(held, spend.Briefs, limits, 1)
    == Error(spend.AlreadyReserved)
}

pub fn an_empty_or_oversized_reservation_is_refused_test() {
  assert spend.reserve(progress.no_spend, spend.Briefs, limits, 0)
    == Error(spend.EmptyReservation)
  assert spend.reserve(progress.no_spend, spend.Briefs, limits, 150_001)
    == Error(spend.OverLimit)
  assert spend.reserve(Spend(0, 100_000, 0, 0), spend.Briefs, limits, 50_001)
    == Error(spend.OverLimit)
  assert spend.reserve(Spend(0, 100_000, 0, 0), spend.Briefs, limits, 50_000)
    == Ok(Spend(0, 100_000, 0, 50_000))
}

pub fn a_used_up_share_does_not_block_the_other_test() {
  let spent = Spend(450_000, 0, 0, 0)

  assert spend.reserve(spent, spend.Extraction, limits, 1)
    == Error(spend.OverLimit)
  assert spend.reserve(spent, spend.Briefs, limits, 1)
    == Ok(Spend(450_000, 0, 0, 1))
  assert spend.left(spent, spend.Extraction, limits) == None
  assert spend.left(spent, spend.Briefs, limits) == Some(150_000)
}

pub fn the_charge_for_each_attempt_is_as_the_rules_say_test() {
  let usage = spend.Usage(10, 5, 2, 1, 0)
  let big_total = spend.Usage(1, 1, 0, 0, 500)

  // Settled with a whole report: as reported, even above the reservation.
  assert spend.charge(100, spend.Answered(spend.Complete(usage))) == 18
  assert spend.charge(10, spend.Answered(spend.Complete(usage))) == 18
  assert spend.charge(100, spend.Answered(spend.Complete(big_total))) == 500

  // Partial or no report: at least the reservation.
  assert spend.charge(100, spend.Answered(spend.Partial(usage))) == 100
  assert spend.charge(10, spend.Answered(spend.Partial(usage))) == 18
  assert spend.charge(100, spend.Answered(spend.Unreported)) == 100

  // A request proven not billed is free, any other failure is not.
  assert spend.charge(100, spend.Rejected) == 0
  assert spend.charge(100, spend.Lost(spend.Unreported)) == 100
  assert spend.charge(100, spend.Lost(spend.Partial(usage))) == 100
  assert spend.charge(10, spend.Lost(spend.Complete(usage))) == 18
}

pub fn settling_replaces_the_reservation_in_its_own_share_test() {
  let held = Spend(1000, 2000, 300, 0)

  assert spend.settle(held, spend.Extraction, spend.Rejected)
    == Ok(Spend(1000, 2000, 0, 0))
  assert spend.settle(held, spend.Extraction, spend.Answered(spend.Unreported))
    == Ok(Spend(1300, 2000, 0, 0))
  assert spend.settle(held, spend.Briefs, spend.Rejected)
    == Error(spend.NothingReserved)
}

pub fn recovery_charges_each_reservation_to_its_share_test() {
  assert spend.recover(Spend(100, 50, 30, 0), spend.Seen(0, 0))
    == Spend(130, 50, 0, 0)
  assert spend.recover(Spend(100, 50, 0, 40), spend.Seen(0, 0))
    == Spend(100, 90, 0, 0)
  assert spend.recover(Spend(100, 50, 30, 40), spend.Seen(0, 0))
    == Spend(130, 90, 0, 0)
}

pub fn recovery_charges_a_usage_row_when_it_is_larger_test() {
  assert spend.recover(Spend(0, 0, 30, 0), spend.Seen(100, 100))
    == Spend(100, 0, 0, 0)
  assert spend.recover(Spend(0, 0, 30, 0), spend.Seen(5, 0))
    == Spend(30, 0, 0, 0)
  // A usage row with no reservation is a settled attempt, charged already.
  assert spend.recover(Spend(7, 0, 0, 0), spend.Seen(100, 100))
    == Spend(7, 0, 0, 0)
}

pub fn recovery_is_idempotent_test() {
  let once = spend.recover(Spend(100, 50, 30, 40), spend.Seen(0, 0))

  assert spend.recover(once, spend.Seen(0, 0)) == once
}

pub fn the_spend_cell_has_a_reservation_for_each_share_test() {
  let one = Spend(1, 2, 3, 4)

  assert codec.spend_of_string(codec.spend_to_string(one)) == Ok(one)
  assert codec.spend_to_string(one)
    == "{\"v\":1,\"extract\":1,\"brief\":2,\"reserved_extract\":3,\"reserved_brief\":4}"
}

// ---------------------------------------------------------------------------
// The model test
// ---------------------------------------------------------------------------

// One generated operation: the share, the size of the prompt, how the attempt
// ends, and how many tokens the provider really billed as a fraction of the
// reservation in per mille.
type Op {
  Op(share: Int, prompt: Int, ending: Int, per_mille: Int)
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.map4(
    qcheck.bounded_int(0, 1),
    qcheck.bounded_int(0, 60_000),
    qcheck.bounded_int(0, 7),
    qcheck.bounded_int(0, 1000),
    Op,
  )
}

// The world: the spend under test, and the oracle's own ledger of what the
// provider billed and of how far a request may have exceeded its reservation.
type World {
  World(spent: Spend, crashed: Bool, billed: #(Int, Int), excess: #(Int, Int))
}

fn share_of(n: Int) -> spend.Share {
  case n {
    0 -> spend.Extraction
    _ -> spend.Briefs
  }
}

fn add_to(pair: #(Int, Int), share: Int, amount: Int) -> #(Int, Int) {
  case share {
    0 -> #(pair.0 + amount, pair.1)
    _ -> #(pair.0, pair.1 + amount)
  }
}

fn pick(pair: #(Int, Int), share: Int) -> Int {
  case share {
    0 -> pair.0
    _ -> pair.1
  }
}

// What the provider bills for an attempt. Where a cap is enforced it is at
// most the reservation. Where it is not, a real answer may run to twice that.
fn billed_for(basis: spend.Basis, reserved: Int, per_mille: Int) -> Int {
  let top = case basis {
    spend.Enforced -> reserved
    spend.Estimate -> 2 * reserved
  }

  top * per_mille / 1000
}

fn step(world: World, basis: spend.Basis, op: Op) -> World {
  // A restart after a crash recovers before anything is sent.
  let start = case world.crashed {
    True ->
      World(
        ..world,
        spent: spend.recover(world.spent, spend.Seen(0, 0)),
        crashed: False,
      )
    False -> world
  }
  let share = share_of(op.share)
  let amount =
    spend.reservation(op.prompt, spend.output_of(basis, share, 128_000))

  // The reservation comes first, and nothing is sent without it.
  case spend.reserve(start.spent, share, limits_for(basis), amount) {
    Error(_) -> start
    Ok(reserved) -> send(start, reserved, share, op, basis, amount)
  }
}

fn limits_for(basis: spend.Basis) -> spend.Limits {
  case spend.start_limits(basis, 128_000) {
    Ok(found) -> found
    Error(_) -> limits
  }
}

fn send(
  world: World,
  reserved: Spend,
  share: spend.Share,
  op: Op,
  basis: spend.Basis,
  amount: Int,
) -> World {
  let actual = billed_for(basis, amount, op.per_mille)

  // The usage the provider reports is a part of what it billed, or all of it.
  let whole = spend.Usage(actual, 0, 0, 0, actual)
  let part = spend.Usage(actual / 2, 0, 0, 0, 0)

  // Each ending says what was billed and how the attempt is settled.
  let #(billed, attempt) = case op.ending {
    0 -> #(actual, spend.Answered(spend.Complete(whole)))
    1 -> #(actual, spend.Answered(spend.Partial(part)))
    2 -> #(actual, spend.Answered(spend.Unreported))
    3 -> #(0, spend.Rejected)
    4 -> #(actual, spend.Lost(spend.Unreported))
    5 -> #(actual, spend.Lost(spend.Partial(part)))
    _ -> #(actual, spend.Rejected)
  }
  let sent = World(..world, spent: reserved)
  let crashed = op.ending >= 6

  // Endings 6 and 7 are a crash: the request was billed (6) or never sent (7),
  // and nothing was settled.
  let billed = case op.ending {
    7 -> 0
    _ -> billed
  }
  let ledger = add_to(world.billed, op.share, billed)

  // Only an attempt that reported less than it was billed can leave a gap, and
  // the gap is at most what the request used beyond its reservation.
  let over = int.max(billed - amount, 0)
  let excess = add_to(world.excess, op.share, over)

  case crashed {
    True ->
      World(spent: reserved, crashed: True, billed: ledger, excess: excess)
    False ->
      case spend.settle(sent.spent, share, attempt) {
        Ok(settled) ->
          World(spent: settled, crashed: False, billed: ledger, excess: excess)
        Error(_) -> World(..sent, billed: ledger, excess: excess)
      }
  }
}

fn held_total(spent: Spend, share: Int) -> Int {
  case share {
    0 -> spent.extract + spent.reserved_extract
    _ -> spent.brief + spent.reserved_brief
  }
}

fn run(ops: List(Op), basis: spend.Basis) -> Nil {
  let _ =
    list.fold(
      ops,
      World(progress.no_spend, False, #(0, 0), #(0, 0)),
      fn(world, op) {
        let next = step(world, basis, op)

        // The other share never moves for an attempt in this one.
        let other = 1 - op.share
        assert pick(#(next.spent.extract, next.spent.brief), other)
          == pick(#(world.spent.extract, world.spent.brief), other)
          || world.crashed

        // Use never falls.
        assert next.spent.extract >= world.spent.extract
        assert next.spent.brief >= world.spent.brief

        // What is used and still reserved covers what was billed, up to the
        // amounts by which requests passed their reservations.
        list.each([0, 1], fn(share) {
          assert held_total(next.spent, share) + pick(next.excess, share)
            >= pick(next.billed, share)
        })

        next
      },
    )

  Nil
}

pub fn the_budget_is_never_undercounted_where_a_cap_is_enforced_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(400)
    |> qcheck.with_seed(qcheck.seed(seed))

  qcheck.run(
    config,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 40)),
    fn(ops) { run(ops, spend.Enforced) },
  )
}

pub fn an_estimate_undercounts_only_by_what_exceeded_its_reservation_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(400)
    |> qcheck.with_seed(qcheck.seed(seed + 1))

  qcheck.run(
    config,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 40)),
    fn(ops) { run(ops, spend.Estimate) },
  )
}

// With a cap enforced the oracle's excess is always zero, so the generic bound
// above is the claim "never undercounted". This checks that premise directly.
pub fn an_enforced_request_never_exceeds_its_reservation_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(200)
    |> qcheck.with_seed(qcheck.seed(seed + 2))

  qcheck.run(
    config,
    qcheck.tuple2(qcheck.bounded_int(0, 200_000), qcheck.bounded_int(0, 1000)),
    fn(drawn) {
      assert billed_for(spend.Enforced, drawn.0, drawn.1) <= drawn.0
    },
  )
}

// A share is only sent under a reservation: with any spend that holds one,
// every further reservation is refused, in either share.
pub fn nothing_is_sent_without_a_reservation_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(seed + 3))

  qcheck.run(
    config,
    qcheck.tuple4(
      qcheck.bounded_int(0, 100_000),
      qcheck.bounded_int(0, 100_000),
      qcheck.bounded_int(0, 100_000),
      qcheck.bounded_int(0, 100_000),
    ),
    fn(drawn) {
      let held = Spend(drawn.0, drawn.1, drawn.2, drawn.3)

      case drawn.2 > 0 || drawn.3 > 0 {
        True -> {
          assert spend.reserve(held, spend.Extraction, limits, 1)
            == Error(spend.AlreadyReserved)
          assert spend.reserve(held, spend.Briefs, limits, 1)
            == Error(spend.AlreadyReserved)
        }
        False -> Nil
      }
    },
  )
}
