//// The spend rules: what may be reserved and sent, how an attempt settles, what
//// a crash leaves, and the model test that the budget is never undercounted
//// where a cap is enforced.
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

const ceiling = 20_000_000

/// A reservation that the test expects to be made.
fn held(
  spent: Spend,
  share: spend.Share,
  cap: spend.Cap,
  prompt: Int,
  output: Int,
) -> spend.Reservation {
  let assert Ok(made) = spend.reserve(spent, limits, share, cap, prompt, output)
    as "a reservation the test expects to be made"

  made
}

fn extraction(prompt: Int) -> spend.Reservation {
  held(progress.no_spend, spend.Extraction, spend.CapSent, prompt, 128_000)
}

// ---------------------------------------------------------------------------
// The reservation and the number sent
// ---------------------------------------------------------------------------

pub fn a_reservation_is_prompt_framing_and_output_and_says_what_to_send_test() {
  let made = extraction(42_000)

  assert spend.tokens(made) == 51_216
  assert spend.send_limit(made) == Some(8192)
  assert spend.basis(made) == spend.Enforced
  assert spend.share(made) == spend.Extraction
  assert spend.stored(made) == Spend(0, 0, 51_216, 0)

  let brief =
    held(progress.no_spend, spend.Briefs, spend.CapSent, 40_000, 128_000)

  assert spend.tokens(brief) == 45_120
  assert spend.send_limit(brief) == Some(4096)
  assert spend.stored(brief) == Spend(0, 0, 0, 45_120)
}

// Where a cap is sent the output is the smaller of the insights cap and the
// entry's own maximum, and that one number is both what is reserved and what is
// sent. An entry that allows only 4,096 is not sent 8,192.
pub fn the_cap_sent_is_the_smaller_of_the_insights_cap_and_the_entrys_own_test() {
  let small =
    held(progress.no_spend, spend.Extraction, spend.CapSent, 1000, 4096)

  assert spend.send_limit(small) == Some(4096)
  assert spend.tokens(small) == 1000 + 1024 + 4096

  let tiny = held(progress.no_spend, spend.Briefs, spend.CapSent, 1000, 1)

  assert spend.send_limit(tiny) == Some(1)
  assert spend.tokens(tiny) == 1000 + 1024 + 1

  // An entry that allows more than the insights cap is sent the cap.
  let wide = held(progress.no_spend, spend.Briefs, spend.CapSent, 1000, 9000)

  assert spend.send_limit(wide) == Some(4096)

  // The number sent is the number reserved, for every maximum.
  list.each([1, 100, 4095, 4096, 4097, 8192, 8193, 1_000_000], fn(maximum) {
    let made =
      held(progress.no_spend, spend.Extraction, spend.CapSent, 500, maximum)
    let assert Some(sent) = spend.send_limit(made)

    assert spend.tokens(made) == 500 + 1024 + sent
  })
}

// Without a cap nothing is sent, and the entry's configured output is reserved.
pub fn a_dialect_with_no_cap_reserves_the_configured_output_and_sends_none_test() {
  let made =
    held(progress.no_spend, spend.Briefs, spend.CapNotSent, 1000, 30_000)

  assert spend.send_limit(made) == None
  assert spend.basis(made) == spend.Estimate
  assert spend.tokens(made) == 1000 + 1024 + 30_000
}

// An output that is never used is not refused: only the smaller number is used
// for a dialect that sends a cap.
pub fn a_maximum_above_the_ceiling_is_fine_where_only_the_cap_is_used_test() {
  let made =
    held(progress.no_spend, spend.Extraction, spend.CapSent, 1000, ceiling + 1)

  assert spend.send_limit(made) == Some(8192)
}

pub fn a_bad_number_is_refused_with_its_reason_and_never_clamped_test() {
  let try = fn(cap, prompt, output) {
    spend.reserve(
      progress.no_spend,
      spend.Limits(ceiling, ceiling),
      spend.Extraction,
      cap,
      prompt,
      output,
    )
  }

  // A prompt below 0 or above 16,777,216 bytes.
  assert try(spend.CapSent, -1, 100) == Error(spend.PromptBytesOutOfRange(-1))
  assert try(spend.CapSent, 16_777_217, 100)
    == Error(spend.PromptBytesOutOfRange(16_777_217))
  assert try(spend.CapSent, 0, 100) |> is_ok
  assert try(spend.CapSent, 16_777_216, 100) |> is_ok

  // A configured output below 1, for either kind of dialect.
  assert try(spend.CapSent, 10, 0) == Error(spend.ConfiguredOutputOutOfRange(0))
  assert try(spend.CapSent, 10, -3)
    == Error(spend.ConfiguredOutputOutOfRange(-3))
  assert try(spend.CapNotSent, 10, 0)
    == Error(spend.ConfiguredOutputOutOfRange(0))

  // An estimate's output over the ceiling.
  assert try(spend.CapNotSent, 10, ceiling + 1)
    == Error(spend.ConfiguredOutputOutOfRange(ceiling + 1))

  // A reservation over the ceiling, though each number is in range.
  assert try(spend.CapNotSent, 16_777_216, ceiling)
    == Error(spend.ExceedsCeiling(16_777_216 + 1024 + ceiling))
  assert try(spend.CapNotSent, 10, ceiling - 1034) |> is_ok
  assert try(spend.CapNotSent, 11, ceiling - 1034)
    == Error(spend.ExceedsCeiling(ceiling + 1))
}

fn is_ok(found: Result(a, b)) -> Bool {
  case found {
    Ok(_) -> True
    Error(_) -> False
  }
}

pub fn the_starting_limits_for_an_estimate_add_twice_the_output_test() {
  assert spend.start_limits(spend.CapSent, 128_000)
    == Ok(spend.Limits(450_000, 150_000))
  assert spend.start_limits(spend.CapNotSent, 128_000)
    == Ok(spend.Limits(706_000, 406_000))
  assert spend.start_limits(spend.CapNotSent, ceiling) == Error(spend.AtCeiling)
  assert spend.start_limits(spend.CapNotSent, 0)
    == Error(spend.ConfiguredOutputOutOfRange(0))
  assert spend.start_limits(spend.CapNotSent, ceiling + 1)
    == Error(spend.ConfiguredOutputOutOfRange(ceiling + 1))
}

// The starting limits refuse the outputs a reservation refuses, for either
// dialect, so a session is never started under limits that no request could
// use. A configured output of 0 or below is refused by both, a cap or not.
pub fn the_start_limits_refuse_an_output_below_one_whatever_the_cap_test() {
  assert spend.start_limits(spend.CapSent, 0)
    == Error(spend.ConfiguredOutputOutOfRange(0))
  assert spend.start_limits(spend.CapSent, -5)
    == Error(spend.ConfiguredOutputOutOfRange(-5))
  assert spend.start_limits(spend.CapSent, 1) == Ok(limits)
  assert spend.reserve(
      progress.no_spend,
      limits,
      spend.Extraction,
      spend.CapSent,
      10,
      0,
    )
    == Error(spend.ConfiguredOutputOutOfRange(0))
}

// Whatever output the starting limits accept, a request with an empty prompt
// can be reserved under them in each share, so they never accept an output that
// a reservation always refuses.
pub fn the_start_limits_never_accept_an_output_no_reservation_can_use_test() {
  let outputs = [
    1,
    4096,
    8192,
    128_000,
    9_775_000,
    9_775_001,
    9_925_000,
    9_925_001,
    ceiling,
    ceiling + 1,
  ]

  list.each([spend.CapSent, spend.CapNotSent], fn(cap) {
    list.each(outputs, fn(output) {
      case spend.start_limits(cap, output) {
        Error(_) -> Nil
        Ok(started) ->
          list.each([spend.Extraction, spend.Briefs], fn(share) {
            assert case
              spend.reserve(progress.no_spend, started, share, cap, 0, output)
            {
              Ok(_) -> True
              Error(_) -> False
            }
          })
      }
    })
  })
}

// With the starting limits of an estimate target, one reservation fits in each
// share, and with the plain limits it would not.
pub fn an_estimate_starts_with_room_for_one_request_in_each_share_test() {
  let start =
    spend.start_limits(spend.CapNotSent, 128_000)
    |> result_or(limits)

  assert spend.reserve(
      progress.no_spend,
      start,
      spend.Briefs,
      spend.CapNotSent,
      48_000,
      128_000,
    )
    |> is_ok
  assert spend.reserve(
      progress.no_spend,
      limits,
      spend.Briefs,
      spend.CapNotSent,
      48_000,
      128_000,
    )
    == Error(spend.OverLimit)
}

fn result_or(found: Result(a, b), otherwise: a) -> a {
  case found {
    Ok(value) -> value
    Error(_) -> otherwise
  }
}

pub fn a_grant_adds_to_both_shares_and_stops_at_the_ceiling_test() {
  assert spend.grant(limits) == Ok(spend.Limits(900_000, 300_000))
  assert spend.grant(spend.Limits(19_700_000, 100)) == Error(spend.AtCeiling)
  assert spend.grant(spend.Limits(100, 19_900_000)) == Error(spend.AtCeiling)
  assert spend.grant(spend.Limits(19_550_000, 19_850_000))
    == Ok(spend.Limits(20_000_000, 20_000_000))
}

// ---------------------------------------------------------------------------
// The fit check
// ---------------------------------------------------------------------------

pub fn nothing_is_reserved_while_something_is_reserved_test() {
  let one =
    spend.reserve(
      Spend(0, 0, 0, 10),
      limits,
      spend.Extraction,
      spend.CapSent,
      10,
      100,
    )
  let two =
    spend.reserve(
      Spend(0, 0, 10, 0),
      limits,
      spend.Briefs,
      spend.CapSent,
      10,
      100,
    )

  assert one == Error(spend.AlreadyReserved)
  assert two == Error(spend.AlreadyReserved)
  assert spend.holds_reservation(Spend(0, 0, 0, 10))
  assert !spend.holds_reservation(Spend(5, 5, 0, 0))
}

pub fn a_reservation_over_the_limit_is_refused_and_one_at_it_is_not_test() {
  // A brief of 150,000 tokens exactly fills the share: 1,000 + 1,024 + 4,096
  // is 6,120 for the request, so used is 143,880.
  let at_limit = Spend(0, 143_880, 0, 0)
  let over = Spend(0, 143_881, 0, 0)
  let try = fn(spent) {
    spend.reserve(spent, limits, spend.Briefs, spend.CapSent, 1000, 128_000)
  }

  assert try(at_limit) |> is_ok
  assert try(over) == Error(spend.OverLimit)
}

pub fn a_used_up_share_does_not_block_the_other_test() {
  let spent = Spend(450_000, 0, 0, 0)

  assert spend.reserve(
      spent,
      limits,
      spend.Extraction,
      spend.CapSent,
      0,
      128_000,
    )
    == Error(spend.OverLimit)
  assert spend.reserve(spent, limits, spend.Briefs, spend.CapSent, 0, 128_000)
    |> is_ok
}

// ---------------------------------------------------------------------------
// The charge
// ---------------------------------------------------------------------------

// The tokens reserved in the tests below: a prompt of 975 bytes, 1,024 of
// framing and an output of 1.
const reserved = 2000

// A reservation of 2,000 tokens held in the extraction share, settled against
// the same spend that stored it, and what the share has used afterwards.
fn settled(attempt: spend.Attempt) -> Int {
  let made = held(progress.no_spend, spend.Extraction, spend.CapSent, 975, 1)
  let assert Ok(done) = spend.settle(spend.stored(made), made, attempt)
    as "a reservation held by its own spend settles"

  assert spend.tokens(made) == reserved

  done.extract
}

pub fn the_charge_for_each_attempt_is_as_the_rules_say_test() {
  let usage = spend.Usage(10, 5, 2, 1, 0)
  let big_total = spend.Usage(1, 1, 0, 0, 5000)

  // Settled with a whole report: as reported, even above the reservation.
  assert settled(spend.Answered(spend.Complete(usage))) == 18
  assert settled(spend.Answered(spend.Complete(big_total))) == 5000
  assert settled(spend.Answered(spend.Complete(spend.Usage(0, 0, 0, 0, 7000))))
    == 7000

  // Partial or no report: at least the reservation.
  assert settled(spend.Answered(spend.Partial(usage))) == reserved
  assert settled(spend.Answered(spend.Partial(big_total))) == 5000
  assert settled(spend.Answered(spend.Unreported)) == reserved

  // A request proven not billed is free, any other failure is not.
  assert settled(spend.Rejected) == 0
  assert settled(spend.Lost(spend.Unreported)) == reserved
  assert settled(spend.Lost(spend.Partial(usage))) == reserved
  assert settled(spend.Lost(spend.Partial(big_total))) == 5000
  assert settled(spend.Lost(spend.Complete(usage))) == reserved
  assert settled(spend.Lost(spend.Complete(big_total))) == 5000
}

// A complete report of nothing is not believed: an answered request is never
// free, so it is charged the reservation. A figure below zero counts as zero.
pub fn a_complete_report_of_nothing_is_charged_the_reservation_test() {
  let zero = spend.Usage(0, 0, 0, 0, 0)
  let negative = spend.Usage(-5, -5, -5, -5, -5)
  let mixed = spend.Usage(-100, 30, -1, 0, 0)

  assert settled(spend.Answered(spend.Complete(zero))) == reserved
  assert settled(spend.Answered(spend.Complete(negative))) == reserved
  assert settled(spend.Lost(spend.Complete(zero))) == reserved
  assert settled(spend.Lost(spend.Complete(negative))) == reserved

  // A negative part is dropped, and the rest is added up.
  assert settled(spend.Answered(spend.Complete(mixed))) == 30
}

// A usage that the provider did not mark as reported still carries its counts,
// so it is charged the larger of them and the reservation. A report with no
// provider evidence has zero counts and is charged the reservation.
pub fn counts_that_were_not_marked_complete_are_never_lost_test() {
  let counted = spend.Usage(4000, 100, 0, 0, 0)

  assert settled(spend.Answered(spend.Partial(counted))) == 4100
  assert settled(spend.Answered(spend.Partial(spend.Usage(0, 0, 0, 0, 0))))
    == reserved
  assert settled(spend.Answered(spend.Partial(spend.Usage(-1, -1, -1, -1, -1))))
    == reserved
}

pub fn a_charge_is_never_negative_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(seed + 4))

  qcheck.run(
    config,
    qcheck.tuple4(
      qcheck.bounded_int(-1000, 1000),
      qcheck.bounded_int(-1000, 1000),
      qcheck.bounded_int(-1000, 1000),
      qcheck.bounded_int(0, 5),
    ),
    fn(drawn) {
      let usage = spend.Usage(drawn.0, drawn.1, drawn.2, drawn.0, drawn.1)
      let attempt = case drawn.3 {
        0 -> spend.Answered(spend.Complete(usage))
        1 -> spend.Answered(spend.Partial(usage))
        2 -> spend.Answered(spend.Unreported)
        3 -> spend.Lost(spend.Complete(usage))
        4 -> spend.Lost(spend.Partial(usage))
        _ -> spend.Rejected
      }

      assert settled(attempt) >= 0
      // Only a rejected request is free.
      assert settled(attempt) > 0 || drawn.3 == 5
    },
  )
}

// ---------------------------------------------------------------------------
// Settling and recovery
// ---------------------------------------------------------------------------

pub fn settling_replaces_the_reservation_in_its_own_share_test() {
  let made =
    held(Spend(1000, 2000, 0, 0), spend.Extraction, spend.CapSent, 0, 128_000)
  let stored = spend.stored(made)

  assert stored == Spend(1000, 2000, 9216, 0)
  assert spend.settle(stored, made, spend.Rejected)
    == Ok(Spend(1000, 2000, 0, 0))
  assert spend.settle(stored, made, spend.Answered(spend.Unreported))
    == Ok(Spend(10_216, 2000, 0, 0))
}

// A `Spend` that does not hold this reservation cannot settle it, so the share
// and the amount cannot be paired with the wrong cell.
pub fn a_spend_that_does_not_hold_the_reservation_cannot_settle_it_test() {
  let made = held(progress.no_spend, spend.Briefs, spend.CapSent, 0, 128_000)

  assert spend.settle(progress.no_spend, made, spend.Rejected)
    == Error(spend.NotHeld)
  assert spend.settle(Spend(0, 0, 5120, 0), made, spend.Rejected)
    == Error(spend.NotHeld)
  assert spend.settle(Spend(0, 0, 0, 5121), made, spend.Rejected)
    == Error(spend.NotHeld)
  assert spend.settle(Spend(0, 0, 0, 5120), made, spend.Rejected)
    == Ok(Spend(0, 0, 0, 0))
}

pub fn recovery_charges_each_reservation_in_full_to_its_share_test() {
  assert spend.recover(Spend(100, 50, 30, 0)) == Spend(130, 50, 0, 0)
  assert spend.recover(Spend(100, 50, 0, 40)) == Spend(100, 90, 0, 0)
  assert spend.recover(Spend(100, 50, 30, 40)) == Spend(130, 90, 0, 0)
  // Nothing held, nothing charged.
  assert spend.recover(Spend(7, 8, 0, 0)) == Spend(7, 8, 0, 0)
}

pub fn recovery_is_idempotent_test() {
  let once = spend.recover(Spend(100, 50, 30, 40))

  assert spend.recover(once) == once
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

// The numbers of the reservation, written here from the design (protocol 135,
// section 9) and not read from the code under test: the framing of the
// messages, the output cap insights sends for each share, the most bytes of a
// prompt and the ceiling of any amount of tokens.
const framing = 1024

const extract_cap = 8192

const brief_cap = 4096

const prompt_most = 16_777_216

// One generated operation: the share, the size of the prompt, how the attempt
// ends, how many tokens the provider really billed as a fraction of the
// reservation in per mille, and the maximum output the target is configured
// for. The prompt reaches the bound of 16 MiB from both sides, and the
// configured output is below 1 (refused), below and above both caps, and
// around the ceiling (refused for an estimate, accepted but capped for an
// enforced one).
type Op {
  Op(share: Int, prompt: Int, ending: Int, per_mille: Int, configured: Int)
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.map5(
    qcheck.bounded_int(0, 1),
    qcheck.map(qcheck.bounded_int(0, 62_000), fn(n) {
      case n > 60_000 {
        True -> prompt_most + n - 61_000
        False -> n
      }
    }),
    qcheck.bounded_int(0, 7),
    qcheck.bounded_int(0, 1000),
    qcheck.map(qcheck.bounded_int(-2, 20_020), fn(n) {
      case n > 20_000 {
        True -> ceiling + n - 20_010
        False -> n
      }
    }),
    fn(share, prompt, ending, per_mille, configured) {
      Op(share, prompt, ending, per_mille, configured)
    },
  )
}

// What the design says a request with these numbers gets, worked out from the
// numbers alone: the output is the smaller of the cap and the configured
// maximum where a cap is sent and the configured maximum where it is not, the
// reservation is the prompt, the framing and that output, and the refusals
// come in the order the design lists them.
type Expected {
  Refused(spend.Refusal)
  Accepted(tokens: Int, send_limit: option.Option(Int))
}

fn cap_number(share: Int) -> Int {
  case share {
    0 -> extract_cap
    _ -> brief_cap
  }
}

// The starting limit of a share, from the design: the plain budget, and for an
// estimate twice the configured output of 128,000 more.
fn limit_number(basis: spend.Basis, share: Int) -> Int {
  case basis, share {
    spend.Enforced, 0 -> 450_000
    spend.Enforced, _ -> 150_000
    spend.Estimate, 0 -> 450_000 + 2 * 128_000
    spend.Estimate, _ -> 150_000 + 2 * 128_000
  }
}

fn expected(world: World, basis: spend.Basis, op: Op) -> Expected {
  let output = case basis {
    spend.Enforced -> int.min(cap_number(op.share), op.configured)
    spend.Estimate -> op.configured
  }
  let tokens = op.prompt + framing + output
  let used = pick(#(world.spent.extract, world.spent.brief), op.share)

  case
    op.prompt < 0 || op.prompt > prompt_most,
    op.configured < 1,
    basis == spend.Estimate && op.configured > ceiling,
    tokens > ceiling,
    used + tokens > limit_number(basis, op.share)
  {
    True, _, _, _, _ -> Refused(spend.PromptBytesOutOfRange(op.prompt))
    _, True, _, _, _ -> Refused(spend.ConfiguredOutputOutOfRange(op.configured))
    _, _, True, _, _ -> Refused(spend.ConfiguredOutputOutOfRange(op.configured))
    _, _, _, True, _ -> Refused(spend.ExceedsCeiling(tokens))
    _, _, _, _, True -> Refused(spend.OverLimit)
    _, _, _, _, False ->
      Accepted(tokens, case basis {
        spend.Enforced -> Some(output)
        spend.Estimate -> None
      })
  }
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

fn cap_of(basis: spend.Basis) -> spend.Cap {
  case basis {
    spend.Enforced -> spend.CapSent
    spend.Estimate -> spend.CapNotSent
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

// The limits a session of this basis starts with, from the design's numbers
// above. `start_limits` is checked against them in its own test, so the model
// does not rely on it.
fn limits_for(basis: spend.Basis) -> spend.Limits {
  spend.Limits(limit_number(basis, 0), limit_number(basis, 1))
}

fn step(world: World, basis: spend.Basis, op: Op) -> World {
  // A restart after a crash recovers before anything is sent.
  let start = case world.crashed {
    True -> World(..world, spent: spend.recover(world.spent), crashed: False)
    False -> world
  }
  let share = share_of(op.share)

  // The reservation comes first, and nothing is sent without it. What it must
  // be, or why it must be refused, is worked out from the numbers alone.
  let made =
    spend.reserve(
      start.spent,
      limits_for(basis),
      share,
      cap_of(basis),
      op.prompt,
      op.configured,
    )

  case made, expected(start, basis, op) {
    Error(why), Refused(wanted) -> {
      assert why == wanted as "the refusal is the one the numbers give"

      start
    }
    Ok(held), Accepted(amount, wanted_send) -> {
      assert spend.tokens(held) == amount
        as "the reservation is prompt, framing and output"
      assert spend.send_limit(held) == wanted_send
        as "the cap sent is the output reserved, and none where no cap is sent"
      assert spend.basis(held) == basis
      assert spend.share(held) == share
      assert spend.stored(held)
        == case op.share {
          0 -> Spend(..start.spent, reserved_extract: amount)
          _ -> Spend(..start.spent, reserved_brief: amount)
        }

      send(start, held, amount, op, basis)
    }
    Ok(_), Refused(_) -> refused_but_made()
    Error(_), Accepted(_, _) -> made_but_refused()
  }
}

// The code made a reservation that the numbers refuse.
fn refused_but_made() -> World {
  assert False as "a reservation was made that the numbers refuse"

  World(progress.no_spend, False, #(0, 0), #(0, 0))
}

// The code refused a reservation that the numbers allow.
fn made_but_refused() -> World {
  assert False as "a reservation was refused that the numbers allow"

  World(progress.no_spend, False, #(0, 0), #(0, 0))
}

fn send(
  world: World,
  made: spend.Reservation,
  amount: Int,
  op: Op,
  basis: spend.Basis,
) -> World {
  // The bill comes from the model's amount, never from `spend.tokens`.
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
  let stored = spend.stored(made)

  // The premise of the bound: where a cap is sent a request is never billed
  // beyond its reservation, so its excess is always zero.
  case basis {
    spend.Enforced -> {
      assert over == 0 as "an enforced request is never billed past its cap"
      Nil
    }
    spend.Estimate -> Nil
  }

  case crashed {
    True -> World(spent: stored, crashed: True, billed: ledger, excess: excess)
    False -> {
      // The spend that was stored holds this reservation, so settling it is
      // always accepted. A refusal here is a failure of the test, not a turn
      // to skip.
      let assert Ok(settled) = spend.settle(stored, made, attempt)
        as "the stored spend holds the reservation, so it settles"

      World(spent: settled, crashed: False, billed: ledger, excess: excess)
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
      let spent = Spend(drawn.0, drawn.1, drawn.2, drawn.3)
      let try = fn(share) {
        spend.reserve(spent, limits, share, spend.CapSent, 0, 100)
      }

      case drawn.2 > 0 || drawn.3 > 0 {
        True -> {
          assert try(spend.Extraction) == Error(spend.AlreadyReserved)
          assert try(spend.Briefs) == Error(spend.AlreadyReserved)
        }
        False -> Nil
      }
    },
  )
}
