//// What a session may spend on insights, and every rule that changes the
//// numbers in its `Spend` cell.
////
//// Every request the machine sends costs tokens that the provider bills, and
//// the owner gave the session a limit for each of two shares: extraction and
//// briefs. The rules here keep that limit honest across crashes, and this module
//// owns all of the arithmetic: the reservation, the output cap a request sends,
//// the limits a session starts with and the grants that raise them, the check
//// that a request fits, and the charge for an attempt that settled, failed or
//// was lost. The client owns only what reads provider types: the class of an
//// error, the turning of a request's usage into a `Report`, the retry schedule
//// and the recipient. Those pass this module values it can read (`Cap`,
//// `Attempt`, `Report`) and none of them is a number to add up.
////
//// The functions are pure and take and return `Spend` values. The machine
//// reads the cell, calls one of these, and writes the result in the commit that
//// protocol-change/135 section 2 names, expecting the sequence it read. These
//// rules do not read a clock or a store.
////
//// ## Flow
////
//// `reserve` → (store `stored`) → (request with `send_limit`) → `settle`, and
//// `recover` at start
////
//// 1. `reserve` makes a `Reservation` or refuses. It is the only way to make
////    one. It works out the reservation and the output the request may produce
////    from the dialect's `Cap`, checks that the request fits under the limit,
////    and builds both the `Spend` to store and the output cap to send, so the
////    number reserved and the number sent come from one value.
//// 2. The machine stores `stored(reservation)` before it sends, and sends with
////    `send_limit(reservation)`. It has no other number to use for either.
//// 3. `settle` replaces the reservation with the charge for the attempt. The
////    share and the amount reserved come from the reservation, and `settle`
////    refuses a `Spend` that does not hold that reservation.
//// 4. `recover` charges what an earlier machine reserved and never settled, in
////    full, for each share. It needs no reservation value, since a crash lost it
////    and the `Spend` cell holds the amount.
////
//// ## The bounds, and what they refuse
////
//// A prompt of fewer than 0 or more than 16,777,216 bytes, a configured output
//// of fewer than 1 tokens, an `Estimate` output over the ceiling of 20,000,000
//// tokens and a reservation over that ceiling are each refused with a typed
//// reason, never clamped. An `Enforced` output over the ceiling is accepted,
//// because only the smaller of it and the insights cap is used. `start_limits`
//// refuses an output below 1 for either dialect and one over the ceiling where
//// no cap is sent, so it and `reserve` agree on which outputs are refused.
////
//// ## When the budget can undercount
////
//// A request that sends an output cap the provider enforces can never use more
//// than the reservation, so the budget only ever overcounts. A request with no
//// enforced cap (`Estimate`) reserves the output the entry is configured for,
//// and a real answer can be longer, so the budget can undercount there and
//// nowhere else. `Basis` carries that difference to the status the owner sees.

import gleam/int
import gleam/option.{type Option, None, Some}
import session_view/insight
import session_view/insight/progress.{type Spend, Spend}

/// One of the two shares of the budget, each with its own use, limit and
/// reservation.
pub type Share {
  /// Requests that read parts of the session and write facts.
  Extraction

  /// Requests that write the brief.
  Briefs
}

/// Whether the request's dialect sends an output cap. The catalogue decides this
/// for each dialect and never for a model, and the client maps its own type to
/// this one.
pub type Cap {
  /// The dialect sends an output cap, and the provider enforces it.
  CapSent

  /// The dialect sends none, so nothing stops a longer answer.
  CapNotSent
}

/// Whether a reservation bounds the real bill or only estimates it.
pub type Basis {
  /// A cap is sent, so one request cannot use more than its reservation.
  Enforced

  /// No cap is sent. The reservation uses the entry's configured output, and a
  /// longer answer can be billed beyond it.
  Estimate
}

/// The token limits of the two shares.
pub type Limits {
  Limits(extract: Int, brief: Int)
}

/// The usage a provider reported for one attempt, in tokens. A figure below
/// zero counts as zero.
pub type Usage {
  Usage(
    input: Int,
    output: Int,
    cache_read: Int,
    cache_write: Int,
    /// The provider's own total, which may be larger than the parts when a
    /// part is not broken out. Zero when the provider gave none.
    total: Int,
  )
}

/// What an attempt reported about its usage. The client maps what it holds
/// exactly: `Complete` only when the evidence says the usage is complete,
/// `Unreported` only when there are no counts at all, and everything else, usage
/// that a provider gave without saying it is complete and usage with no provider
/// evidence, as `Partial` with the counts it has, so that no count is lost.
pub type Report {
  /// The provider reported its usage whole.
  Complete(Usage)

  /// Counts exist but are not marked complete, so the rest may be missing.
  Partial(Usage)

  /// There are no counts at all.
  Unreported
}

/// How an attempt ended, as far as the bill is concerned. The machine sorts a
/// failure into one of these from the typed error, and this module does not
/// read errors.
pub type Attempt {
  /// An answer arrived, and the report says what it cost.
  Answered(Report)

  /// Nothing was billed and something proves it: the attempt count is zero, or
  /// a status line refused the request before any stream began.
  Rejected

  /// The request may have been billed: a server failure, a lost connection, a
  /// timeout, or an error after a stream began. The report is whatever arrived.
  Lost(Report)
}

/// Why a reservation, a settlement or a limit was refused.
pub type Refusal {
  /// A reservation is already held. One request runs at a time in a session,
  /// so nothing may be reserved until the last one is settled or recovered.
  AlreadyReserved

  /// The amount would take the share past its limit, or the share is used up.
  /// The machine sends nothing and the status is `budget`.
  OverLimit

  /// The `Spend` does not hold this reservation, so it cannot be settled.
  NotHeld

  /// The prompt's byte count was below 0 or over `insight.prompt_bytes_most`.
  PromptBytesOutOfRange(bytes: Int)

  /// The configured output was below 1, or over the ceiling where it is used.
  ConfiguredOutputOutOfRange(tokens: Int)

  /// The reservation would pass the ceiling, so no share could hold it.
  ExceedsCeiling(tokens: Int)

  /// A limit would pass the ceiling.
  AtCeiling
}

/// A reservation, and the one value of the output cap a request sends. Only
/// `reserve` makes one, so what is stored and what is sent cannot differ.
pub opaque type Reservation {
  Reservation(
    share: Share,
    tokens: Int,
    basis: Basis,
    send_limit: Option(Int),
    stored: Spend,
  )
}

/// The share a reservation is made in.
///
/// ## Examples
///
/// ```gleam
/// // spend.share(a_brief_reservation) == spend.Briefs
/// ```
pub fn share(held: Reservation) -> Share {
  held.share
}

/// The tokens reserved: the prompt, the framing of the messages and the output.
///
/// ## Examples
///
/// ```gleam
/// // spend.tokens(a_reservation_of_a_40_000_byte_prompt) == 49_216
/// ```
pub fn tokens(held: Reservation) -> Int {
  held.tokens
}

/// Whether the reservation bounds the bill.
///
/// ## Examples
///
/// ```gleam
/// // spend.basis(a_reservation_where_no_cap_is_sent) == spend.Estimate
/// ```
pub fn basis(held: Reservation) -> Basis {
  held.basis
}

/// The output cap the request must carry, and the output part of the reserved
/// tokens: `Some(n)` where the dialect sends a cap and `None` where it does not.
///
/// ## Examples
///
/// ```gleam
/// // spend.send_limit(an_extraction_reservation_with_a_cap) == Some(8192)
/// ```
pub fn send_limit(held: Reservation) -> Option(Int) {
  held.send_limit
}

/// The `Spend` to store before the request is sent: the spend it was made from
/// with this reservation held in its share.
///
/// ## Examples
///
/// ```gleam
/// // spend.stored(reservation).reserved_brief == spend.tokens(reservation)
/// ```
pub fn stored(held: Reservation) -> Spend {
  held.stored
}

/// Makes a reservation for one request, or refuses. It is the only way to make
/// one: a request cannot be sent under a reservation that was not stored, and
/// nothing can be reserved while an earlier reservation is held.
///
/// The reservation is the prompt's bytes (a token covers at least one byte, and
/// no request carries images or tools, so this is an upper bound), 1,024 for the
/// framing of the messages and the output. Where the dialect sends a cap the
/// output is the smaller of the share's insights cap and the entry's own
/// maximum, and that one number is the cap on the wire. Where it sends none the
/// output is the entry's maximum and nothing is sent.
///
/// ## Examples
///
/// ```gleam
/// let limits = spend.Limits(450_000, 150_000)
/// let assert Ok(held) =
///   spend.reserve(progress.no_spend, limits, spend.Extraction, spend.CapSent, 42_000, 128_000)
/// assert spend.tokens(held) == 51_216
/// assert spend.send_limit(held) == option.Some(8192)
/// ```
pub fn reserve(
  spent: Spend,
  limits: Limits,
  share: Share,
  cap: Cap,
  prompt_bytes: Int,
  configured_output: Int,
) -> Result(Reservation, Refusal) {
  // The numbers are checked before anything is stored, and each refusal names
  // the number that was wrong.
  case prompt_bytes < 0 || prompt_bytes > insight.prompt_bytes_most {
    True -> Error(PromptBytesOutOfRange(prompt_bytes))
    False ->
      case output_of(cap, share, configured_output) {
        Error(why) -> Error(why)
        Ok(#(out, basis, send_limit)) ->
          fit(
            spent,
            limits,
            share,
            prompt_bytes + insight.framing_bytes + out,
            basis,
            send_limit,
          )
      }
  }
}

/// The output of a request, the basis of its reservation and the cap to send. A
/// configured output below 1 is refused for every dialect, since the sent cap is
/// a minimum over it, and one over the ceiling only where it enters the sum.
fn output_of(
  cap: Cap,
  share: Share,
  configured: Int,
) -> Result(#(Int, Basis, Option(Int)), Refusal) {
  // A maximum under 1 is refused first. Then the dialect decides whose number
  // bounds the output: the smaller of the two caps, or the configured maximum.
  case cap, configured >= 1 {
    _, False -> Error(ConfiguredOutputOutOfRange(configured))
    CapSent, True -> {
      let out = int.min(cap_of(share), configured)

      Ok(#(out, Enforced, Some(out)))
    }
    CapNotSent, True ->
      case configured > insight.limit_ceiling {
        True -> Error(ConfiguredOutputOutOfRange(configured))
        False -> Ok(#(configured, Estimate, None))
      }
  }
}

/// The output cap insights sends for a share, where a dialect sends one.
fn cap_of(share: Share) -> Int {
  case share {
    Extraction -> insight.extract_output_cap
    Briefs -> insight.brief_output_cap
  }
}

/// Holds `tokens` in one share, if no reservation is held and the share has room.
fn fit(
  spent: Spend,
  limits: Limits,
  share: Share,
  tokens: Int,
  basis: Basis,
  send_limit: Option(Int),
) -> Result(Reservation, Refusal) {
  // The refusals come in the order a person would fix them: the ceiling, a held
  // reservation, then the limit.
  case
    tokens > insight.limit_ceiling,
    holds_reservation(spent),
    used(spent, share) + tokens > limit_of(limits, share)
  {
    True, _, _ -> Error(ExceedsCeiling(tokens))
    _, True, _ -> Error(AlreadyReserved)
    _, _, True -> Error(OverLimit)
    False, False, False ->
      Ok(
        Reservation(share, tokens, basis, send_limit, case share {
          Extraction -> Spend(..spent, reserved_extract: tokens)
          Briefs -> Spend(..spent, reserved_brief: tokens)
        }),
      )
  }
}

/// The limits a session starts with. Where a cap is sent they are the budgets
/// of `insight`. Where it is not, they are those plus twice the configured
/// output, so that one reservation fits in each share, and a limit that would
/// pass the ceiling is refused. An output below 1 is refused for either dialect,
/// as `reserve` refuses it, and so is one over the ceiling where no cap is sent.
/// No output that `start_limits` accepts is one that `reserve` always refuses:
/// without a cap the limits it makes are at most the ceiling, so a reservation
/// of that output and an empty prompt fits in each share.
///
/// ## Examples
///
/// ```gleam
/// assert spend.start_limits(spend.CapSent, 0)
///   == Error(spend.ConfiguredOutputOutOfRange(0))
/// ```
///
/// ```gleam
/// assert spend.start_limits(spend.CapSent, 128_000)
///   == Ok(spend.Limits(450_000, 150_000))
/// ```
///
/// ```gleam
/// assert spend.start_limits(spend.CapNotSent, 128_000)
///   == Ok(spend.Limits(706_000, 406_000))
/// ```
pub fn start_limits(
  cap: Cap,
  configured_output: Int,
) -> Result(Limits, Refusal) {
  // The output is checked first, for either dialect, by the same function the
  // reservation uses. Then where a cap is sent the budgets are the plain ones,
  // and where it is not, one reservation of the configured output must fit in
  // each share.
  case output_of(cap, Extraction, configured_output), cap {
    Error(why), _ -> Error(why)
    Ok(_), CapSent ->
      Ok(Limits(insight.extract_budget_tokens, insight.brief_budget_tokens))
    Ok(#(out, _, _)), CapNotSent ->
      under_ceiling(Limits(
        insight.extract_budget_tokens + 2 * out,
        insight.brief_budget_tokens + 2 * out,
      ))
  }
}

/// The limits after the owner adds the standard grant to both shares, or a
/// refusal when either would pass the ceiling.
///
/// ## Examples
///
/// ```gleam
/// assert spend.grant(spend.Limits(450_000, 150_000))
///   == Ok(spend.Limits(900_000, 300_000))
/// ```
pub fn grant(limits: Limits) -> Result(Limits, Refusal) {
  under_ceiling(Limits(
    limits.extract + insight.extract_budget_tokens,
    limits.brief + insight.brief_budget_tokens,
  ))
}

/// A limit pair, or a refusal when either is past the ceiling.
fn under_ceiling(limits: Limits) -> Result(Limits, Refusal) {
  case
    limits.extract > insight.limit_ceiling
    || limits.brief > insight.limit_ceiling
  {
    True -> Error(AtCeiling)
    False -> Ok(limits)
  }
}

/// What a share has used.
fn used(spent: Spend, share: Share) -> Int {
  case share {
    Extraction -> spent.extract
    Briefs -> spent.brief
  }
}

/// What a share has reserved for the request in flight.
fn reserved(spent: Spend, share: Share) -> Int {
  case share {
    Extraction -> spent.reserved_extract
    Briefs -> spent.reserved_brief
  }
}

/// The limit of a share.
fn limit_of(limits: Limits, share: Share) -> Int {
  case share {
    Extraction -> limits.extract
    Briefs -> limits.brief
  }
}

/// Whether any reservation is held.
///
/// ## Examples
///
/// ```gleam
/// assert !spend.holds_reservation(progress.no_spend)
/// ```
pub fn holds_reservation(spent: Spend) -> Bool {
  spent.reserved_extract > 0 || spent.reserved_brief > 0
}

/// The tokens a usage report bills: the provider's total, or the sum of its
/// parts when that is larger. A reasoning figure is a part of the output and is
/// never added again, and a figure below zero counts as zero.
fn billed(usage: Usage) -> Int {
  int.max(
    int.max(usage.total, 0),
    int.max(usage.input, 0)
      + int.max(usage.output, 0)
      + int.max(usage.cache_read, 0)
      + int.max(usage.cache_write, 0),
  )
}

/// What an attempt is charged, given the tokens reserved for it, and never
/// below zero. A complete report is charged as reported, even above the
/// reservation, but a complete report of nothing is not believed: no request
/// that was answered cost nothing, so it is charged the reservation. An answer
/// with partial or no counts is charged at least the reservation. A request that
/// is proven not to have been billed is charged nothing, and any other failure
/// is charged the larger of what it reported and the reservation, because
/// nothing shows it was free.
fn charge(held: Int, attempt: Attempt) -> Int {
  case attempt {
    Rejected -> 0
    Answered(Complete(usage)) ->
      case billed(usage) {
        0 -> held
        reported -> reported
      }
    Answered(Partial(usage)) | Lost(Partial(usage)) | Lost(Complete(usage)) ->
      int.max(billed(usage), held)
    Answered(Unreported) | Lost(Unreported) -> held
  }
}

/// Replaces the reservation with the charge for its attempt. The share and the
/// amount reserved are the reservation's, and the `Spend` must hold exactly that
/// amount in that share, which is what the machine read back, or it is refused
/// as `NotHeld` and nothing is changed.
///
/// ## Examples
///
/// ```gleam
/// // With a brief reservation of 50 stored in Spend(10, 0, 0, 50):
/// // spend.settle(stored, reservation, spend.Rejected) == Ok(progress.Spend(10, 0, 0, 0))
/// ```
pub fn settle(
  spent: Spend,
  held: Reservation,
  attempt: Attempt,
) -> Result(Spend, Refusal) {
  // A share that does not hold this reservation has nothing to settle.
  case reserved(spent, held.share) == held.tokens {
    False -> Error(NotHeld)
    True -> {
      let amount = charge(held.tokens, attempt)

      Ok(case held.share {
        Extraction ->
          Spend(..spent, extract: spent.extract + amount, reserved_extract: 0)
        Briefs -> Spend(..spent, brief: spent.brief + amount, reserved_brief: 0)
      })
    }
  }
}

/// What a machine that starts charges for the reservations an earlier one left.
/// The request may have been sent and may have been billed, and nothing shows
/// otherwise, so each reservation is charged in full to its own share. Run
/// before any request.
///
/// ## Examples
///
/// ```gleam
/// let left = progress.Spend(100, 50, 30, 0)
/// assert spend.recover(left) == progress.Spend(130, 50, 0, 0)
/// ```
pub fn recover(spent: Spend) -> Spend {
  Spend(
    extract: spent.extract + spent.reserved_extract,
    brief: spent.brief + spent.reserved_brief,
    reserved_extract: 0,
    reserved_brief: 0,
  )
}
