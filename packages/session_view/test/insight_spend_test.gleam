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
import gleam/string
import qcheck
import session_view/insight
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

  assert spend.tokens(brief) == 57_408
  assert spend.send_limit(brief) == Some(16_384)
  assert spend.stored(brief) == Spend(0, 0, 0, 57_408)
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
  let wide = held(progress.no_spend, spend.Briefs, spend.CapSent, 1000, 20_000)

  assert spend.send_limit(wide) == Some(16_384)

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

// The numbers are checked before a held reservation. No generated history can
// show this order: each has one configured output, so a history that is refused
// for either number never holds a reservation.
pub fn a_bad_number_is_refused_before_a_held_reservation_test() {
  let held = Spend(..progress.no_spend, reserved_extract: reserved)
  let try = fn(prompt, output) {
    spend.reserve(
      held,
      spend.Limits(ceiling, ceiling),
      spend.Extraction,
      spend.CapNotSent,
      prompt,
      output,
    )
  }

  // With numbers in range, the held reservation is the reason.
  assert try(10, 100) == Error(spend.AlreadyReserved)

  // Each number out of range is the reason instead.
  assert try(16_777_216, 4_000_000)
    == Error(spend.ExceedsCeiling(16_777_216 + 1024 + 4_000_000))
  assert try(10, 0) == Error(spend.ConfiguredOutputOutOfRange(0))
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
  // A brief of 150,000 tokens exactly fills the share: 1,000 + 1,024 + 16,384
  // is 18,408 for the request, so used is 131,592.
  let at_limit = Spend(0, 131_592, 0, 0)
  let over = Spend(0, 131_593, 0, 0)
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
  assert spend.settle(Spend(0, 0, 17_408, 0), made, spend.Rejected)
    == Error(spend.NotHeld)
  assert spend.settle(Spend(0, 0, 0, 17_409), made, spend.Rejected)
    == Error(spend.NotHeld)
  assert spend.settle(Spend(0, 0, 0, 17_408), made, spend.Rejected)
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

const brief_cap = 16_384

const prompt_most = 16_777_216

// One generated operation: the share, the size of the prompt, how the attempt
// ends, how many tokens the provider really billed as a fraction of the
// reservation in per mille, and `recover`, which is 0 for one in four operations:
// after a crash such an operation asks for a reservation before the machine has
// recovered, and must be refused as one already held. The prompt reaches the
// bound of 16 MiB from both sides.
type Op {
  Op(share: Int, prompt: Int, ending: Int, per_mille: Int, recover: Int)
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
    qcheck.bounded_int(0, 3),
    Op,
  )
}

// A history: the maximum output the target is configured for, which is one
// number for the session, and the operations on it. The configured output is
// below 1 (refused), below and above both caps, and around the ceiling (refused
// for an estimate, accepted but capped for an enforced one), and in two cases in
// five it is 32,000, 64,000 or 128,000, which are the maximums of the models
// that send no cap.
type History {
  History(configured: Int, ops: List(Op))
}

fn configured_generator() -> qcheck.Generator(Int) {
  qcheck.from_weighted_generators(
    #(
      4,
      qcheck.map(qcheck.bounded_int(-2, 20_020), fn(n) {
        case n > 20_000 {
          True -> ceiling + n - 20_010
          False -> n
        }
      }),
    ),
    [
      #(2, qcheck.constant(32_000)),
      #(2, qcheck.constant(64_000)),
      #(2, qcheck.constant(128_000)),
    ],
  )
}

fn history_generator() -> qcheck.Generator(History) {
  qcheck.map2(
    configured_generator(),
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 40)),
    History,
  )
}

// What a session of this basis starts with under this configured output, from
// the design alone: the plain budgets, and for an estimate twice the configured
// output more, refused for an output below 1, one over the ceiling where it is
// used, and a limit that would pass the ceiling.
fn starting(
  basis: spend.Basis,
  configured: Int,
) -> Result(spend.Limits, spend.Refusal) {
  let bad = configured < 1 || basis == spend.Estimate && configured > ceiling

  case basis, bad {
    _, True -> Error(spend.ConfiguredOutputOutOfRange(configured))
    spend.Enforced, False -> Ok(spend.Limits(450_000, 150_000))
    spend.Estimate, False ->
      case 450_000 + 2 * configured > ceiling {
        True -> Error(spend.AtCeiling)
        False ->
          Ok(spend.Limits(450_000 + 2 * configured, 150_000 + 2 * configured))
      }
  }
}

// The limits the model runs under: the starting limits, and for an output they
// refuse, those of 128,000, so that the refusals of a request are still tested.
fn limits_of(basis: spend.Basis, configured: Int) -> spend.Limits {
  case starting(basis, configured) {
    Ok(found) -> found
    Error(_) ->
      case starting(basis, 128_000) {
        Ok(found) -> found
        Error(_) -> spend.Limits(0, 0)
      }
  }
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

// The limit of a share in a pair of limits.
fn limit_in(limits: spend.Limits, share: Int) -> Int {
  pick(#(limits.extract, limits.brief), share)
}

// What `reserve` must answer for this operation, in the order of the design: the
// prompt's size, the configured output, a reservation past the ceiling, one
// already held (a crash that is not yet recovered holds exactly one), and the
// limit of the share.
fn expected(
  world: World,
  basis: spend.Basis,
  limits: spend.Limits,
  configured: Int,
  op: Op,
) -> Expected {
  let output = case basis {
    spend.Enforced -> int.min(cap_number(op.share), configured)
    spend.Estimate -> configured
  }
  let tokens = op.prompt + framing + output
  let used = pick(#(world.spent.extract, world.spent.brief), op.share)

  case
    op.prompt < 0 || op.prompt > prompt_most,
    configured < 1 || basis == spend.Estimate && configured > ceiling,
    tokens > ceiling,
    world.crashed,
    used + tokens > limit_in(limits, op.share)
  {
    True, _, _, _, _ -> Refused(spend.PromptBytesOutOfRange(op.prompt))
    _, True, _, _, _ -> Refused(spend.ConfiguredOutputOutOfRange(configured))
    _, _, True, _, _ -> Refused(spend.ExceedsCeiling(tokens))
    _, _, _, True, _ -> Refused(spend.AlreadyReserved)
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

// What one step did, for the census: the reservation made or refused (with the
// share and the output it was for), how an attempt ended, and whether a
// recovery came before the reservation that was made.
type Event {
  Reserved(share: Int, configured: Int, after_recovery: Bool)
  Refusal(share: Int, why: spend.Refusal)
  Ended(ending: Int)
}

fn step(
  world: World,
  basis: spend.Basis,
  limits: spend.Limits,
  configured: Int,
  op: Op,
) -> #(World, List(Event)) {
  // A restart after a crash recovers before anything is sent, except in the
  // operations that ask before it has: those find the reservation still held.
  let recovering = world.crashed && op.recover != 0
  let start = case recovering {
    True -> World(..world, spent: spend.recover(world.spent), crashed: False)
    False -> world
  }
  let share = share_of(op.share)

  // The reservation comes first, and nothing is sent without it. What it must
  // be, or why it must be refused, is worked out from the numbers alone.
  let made =
    spend.reserve(
      start.spent,
      limits,
      share,
      cap_of(basis),
      op.prompt,
      configured,
    )

  case made, expected(start, basis, limits, configured, op) {
    Error(why), Refused(wanted) -> {
      assert why == wanted as "the refusal is the one the numbers give"

      #(start, [Refusal(op.share, why)])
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

      let #(next, ended) = send(start, held, amount, op, basis)

      #(next, [Reserved(op.share, configured, recovering), ..ended])
    }
    Ok(_), Refused(_) -> refused_but_made()
    Error(_), Accepted(_, _) -> made_but_refused()
  }
}

// The code made a reservation that the numbers refuse.
fn refused_but_made() -> #(World, List(Event)) {
  panic as "a reservation was made that the numbers refuse"
}

// The code refused a reservation that the numbers allow.
fn made_but_refused() -> #(World, List(Event)) {
  panic as "a reservation was refused that the numbers allow"
}

fn send(
  world: World,
  made: spend.Reservation,
  amount: Int,
  op: Op,
  basis: spend.Basis,
) -> #(World, List(Event)) {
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
    True -> #(
      World(spent: stored, crashed: True, billed: ledger, excess: excess),
      [Ended(op.ending)],
    )
    False -> {
      // The spend that was stored holds this reservation, so settling it is
      // always accepted. A refusal here is a failure of the test, not a turn
      // to skip.
      let assert Ok(settled) = spend.settle(stored, made, attempt)
        as "the stored spend holds the reservation, so it settles"

      #(World(spent: settled, crashed: False, billed: ledger, excess: excess), [
        Ended(op.ending),
      ])
    }
  }
}

fn held_total(spent: Spend, share: Int) -> Int {
  case share {
    0 -> spent.extract + spent.reserved_extract
    _ -> spent.brief + spent.reserved_brief
  }
}

// The starting limits of the history's session, checked against the design: the
// same limits, or the refusal the numbers give, and, where they are refused with
// an output out of range, the same refusal `reserve` gives for that output.
fn check_starting(basis: spend.Basis, configured: Int) -> Nil {
  let cap = cap_of(basis)

  assert spend.start_limits(cap, configured) == starting(basis, configured)
    as "start_limits is what the design says"

  case starting(basis, configured) {
    Ok(found) -> {
      // Whatever limits are accepted, a request with no prompt fits in each
      // share under them.
      list.each([spend.Extraction, spend.Briefs], fn(share) {
        assert case
          spend.reserve(progress.no_spend, found, share, cap, 0, configured)
        {
          Ok(_) -> True
          Error(_) -> False
        }
          as "limits that start_limits accepts can hold one request"
      })
    }
    Error(spend.ConfiguredOutputOutOfRange(bad)) -> {
      assert spend.reserve(
          progress.no_spend,
          limits_of(basis, 128_000),
          spend.Extraction,
          cap,
          0,
          configured,
        )
        == Error(spend.ConfiguredOutputOutOfRange(bad))
        as "reserve refuses the outputs start_limits refuses as out of range"
    }
    Error(_) -> Nil
  }
}

// Runs a history and answers what happened, step by step.
fn run(history: History, basis: spend.Basis) -> List(Event) {
  check_starting(basis, history.configured)

  let limits = limits_of(basis, history.configured)
  let #(_, events) =
    list.fold(
      history.ops,
      #(World(progress.no_spend, False, #(0, 0), #(0, 0)), []),
      fn(so_far, op) {
        let #(world, seen) = so_far
        let #(next, events) = step(world, basis, limits, history.configured, op)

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

        #(next, list.append(seen, events))
      },
    )

  events
}

fn config_for(extra: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(400)
  |> qcheck.with_seed(qcheck.seed(seed + extra))
}

pub fn the_budget_is_never_undercounted_where_a_cap_is_enforced_test() {
  qcheck.run(config_for(0), history_generator(), fn(history) {
    let _ = run(history, spend.Enforced)

    Nil
  })
}

pub fn an_estimate_undercounts_only_by_what_exceeded_its_reservation_test() {
  qcheck.run(config_for(1), history_generator(), fn(history) {
    let _ = run(history, spend.Estimate)

    Nil
  })
}

// The same operations, with a configured output drawn in equal parts from -2 to
// 0 and from nine below the ceiling to ten above it. Both bases refuse an output
// below 1. An estimate refuses one above the ceiling as out of range, and one
// from nine below the ceiling up to it because the prompt and framing take the
// reservation over the ceiling. Where a cap is sent, an output near the ceiling
// is not refused for its size. The first generator draws an output from these
// two ranges about once in 2,200 histories.
fn refused_history_generator() -> qcheck.Generator(History) {
  qcheck.map2(
    qcheck.from_weighted_generators(#(1, qcheck.bounded_int(-2, 0)), [
      #(1, qcheck.bounded_int(ceiling - 9, ceiling + 10)),
    ]),
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 40)),
    History,
  )
}

fn refused_config_for(extra: Int) -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(40)
  |> qcheck.with_seed(qcheck.seed(seed + extra))
}

pub fn the_budget_holds_with_a_refused_output_where_a_cap_is_enforced_test() {
  qcheck.run(refused_config_for(5), refused_history_generator(), fn(history) {
    let _ = run(history, spend.Enforced)

    Nil
  })
}

pub fn the_budget_holds_with_a_refused_output_for_an_estimate_test() {
  qcheck.run(refused_config_for(6), refused_history_generator(), fn(history) {
    let _ = run(history, spend.Estimate)

    Nil
  })
}

// ---------------------------------------------------------------------------
// The census: what the histories above reach
// ---------------------------------------------------------------------------

// A model test that never reaches a case proves nothing about it, so these
// count, over the same generator, seeds and number of histories, what the model
// ran through: an over-limit refusal and a reservation in each share, every kind
// of ending, a reservation made after a crash and its recovery, each reason a
// reservation is refused, and, for an estimate, 32,000, 64,000 and 128,000. Each
// count must be above zero.
type Census {
  Census(
    over_limit: #(Int, Int),
    reserved: #(Int, Int),
    endings: List(Int),
    after_recovery: Int,
    reasons: List(Int),
    estimates: List(Int),
    both_shares: Int,
  )
}

// The integers from 0 up to `count`, not including it.
fn kinds(count: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, count), fn(_, i) { i })
}

// The reasons a reservation is refused, in the order the census lists them.
fn reason_index(why: spend.Refusal) -> Int {
  case why {
    spend.PromptBytesOutOfRange(_) -> 0
    spend.ConfiguredOutputOutOfRange(_) -> 1
    spend.ExceedsCeiling(_) -> 2
    spend.AlreadyReserved -> 3
    spend.OverLimit -> 4
    spend.NotHeld | spend.AtCeiling -> 5
  }
}

fn counted(histories: List(History), basis: spend.Basis) -> Census {
  let seen =
    list.map(histories, fn(history) {
      #(history.configured, run(history, basis))
    })
  let events = list.flat_map(seen, fn(one) { one.1 })
  let count = fn(keep: fn(Event) -> Bool) {
    list.length(list.filter(events, keep))
  }
  let reserved_in = fn(share) {
    count(fn(event) {
      case event {
        Reserved(s, _, _) -> s == share
        _ -> False
      }
    })
  }
  let over_in = fn(share) {
    count(fn(event) {
      case event {
        Refusal(s, spend.OverLimit) -> s == share
        _ -> False
      }
    })
  }
  let histories_where = fn(keep: fn(List(Event)) -> Bool) {
    list.length(list.filter(seen, fn(one) { keep(one.1) }))
  }
  let reserved_at = fn(configured) {
    histories_where(fn(run_of) {
      list.any(run_of, fn(event) {
        case event {
          Reserved(_, c, _) -> c == configured
          _ -> False
        }
      })
    })
  }

  Census(
    over_limit: #(over_in(0), over_in(1)),
    reserved: #(reserved_in(0), reserved_in(1)),
    endings: list.map(kinds(8), fn(kind) {
      count(fn(event) { event == Ended(kind) })
    }),
    after_recovery: count(fn(event) {
      case event {
        Reserved(_, _, after) -> after
        _ -> False
      }
    }),
    reasons: list.map(kinds(5), fn(reason) {
      count(fn(event) {
        case event {
          Refusal(_, why) -> reason_index(why) == reason
          _ -> False
        }
      })
    }),
    estimates: [reserved_at(32_000), reserved_at(64_000), reserved_at(128_000)],
    both_shares: histories_where(fn(run_of) {
      list.any(run_of, fn(event) {
        case event {
          Reserved(0, _, _) -> True
          _ -> False
        }
      })
      && list.any(run_of, fn(event) {
        case event {
          Reserved(1, _, _) -> True
          _ -> False
        }
      })
    }),
  )
}

// The histories a census counts: the 400 of the model test of this basis, from
// its generator, seed and count, and the 40 of the test that adds the refused
// outputs, from its own generator, seed and count.
fn census_of(basis: spend.Basis, extra: Int, refused_extra: Int) -> Census {
  let #(histories, _) =
    qcheck.generate(history_generator(), 400, qcheck.seed(seed + extra))
  let #(refused, _) =
    qcheck.generate(
      refused_history_generator(),
      40,
      qcheck.seed(seed + refused_extra),
    )

  counted(list.append(histories, refused), basis)
}

// Every case but the refusals, which differ between the two bases.
fn reached(census: Census) -> Bool {
  census.over_limit.0 > 0
  && census.over_limit.1 > 0
  && census.reserved.0 > 0
  && census.reserved.1 > 0
  && list.all(census.endings, fn(n) { n > 0 })
  && census.after_recovery > 0
  && census.both_shares > 0
}

// All five reasons a reservation is refused, each at least once.
fn every_reason_reached(census: Census) -> Bool {
  list.all(census.reasons, fn(n) { n > 0 })
}

// Every reason but `ExceedsCeiling` at least once, and that one never.
fn every_reason_but_the_ceiling_reached(census: Census) -> Bool {
  case census.reasons {
    [prompt, configured, ceiling_reason, held, over] ->
      prompt > 0
      && configured > 0
      && ceiling_reason == 0
      && held > 0
      && over > 0
    _ -> False
  }
}

pub fn the_enforced_histories_reach_every_case_test() {
  let census = census_of(spend.Enforced, 0, 5)

  assert reached(census) as string.inspect(census)
  assert every_reason_but_the_ceiling_reached(census) as string.inspect(census)

  // `ExceedsCeiling` cannot happen where a cap is sent. The reservation is the
  // prompt, the framing and an output of at most the larger cap, and the largest
  // prompt `reserve` accepts is `prompt_bytes_most`, so the largest reservation is
  // below the ceiling and the refusal has no input that gives it.
  assert insight.prompt_bytes_most
    + insight.framing_bytes
    + int.max(insight.extract_output_cap, insight.brief_output_cap)
    < insight.limit_ceiling
    as "the largest enforced reservation is below the ceiling"
}

pub fn the_estimate_histories_reach_every_case_test() {
  let census = census_of(spend.Estimate, 1, 6)

  assert reached(census) as string.inspect(census)
  assert every_reason_reached(census) as string.inspect(census)
  assert list.all(census.estimates, fn(n) { n > 0 }) as string.inspect(census)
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
