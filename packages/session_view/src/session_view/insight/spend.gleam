//// What a session may spend on insights, and the rules that change the
//// numbers in its `Spend` cell.
////
//// Every request the machine sends costs tokens that the provider bills, and
//// the owner gave the session a limit for each of two shares: extraction and
//// briefs. The rules here keep that limit honest across crashes. A request is
//// sent only after a reservation of the most it can use was stored. The
//// reservation is replaced by the usage that was reported, or by the whole
//// reservation when nothing proves what was used. A reservation that a crash
//// leaves behind is charged in full the next time the machine starts, before
//// any request.
////
//// The functions are pure and take and return `Spend` values. The machine
//// reads the cell, calls one of these, and writes the result in the commit that
//// protocol-change/135 section 2 names, expecting the sequence it read. These
//// rules do not read a clock or a store.
////
//// ## Flow
////
//// `reservation` → `reserve` → (request) → `settle`, and `recover` at start
////
//// 1. `reservation` is the most one request can use: its prompt, the framing of
////    the messages, and the output it may produce.
//// 2. `reserve` stores that amount in one share, and refuses when any
////    reservation is still held, or when the share would pass its limit.
//// 3. `settle` replaces the reservation with the charge for the attempt.
//// 4. `recover` charges what an earlier machine reserved and never settled.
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

/// Whether the dialect of the target sends an output cap that the provider
/// enforces. The catalogue decides this for each dialect and never for a model.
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

/// The usage a provider reported for one attempt, in tokens.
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

/// What an attempt reported about its usage.
pub type Report {
  /// The provider reported its usage whole.
  Complete(Usage)

  /// Some of the usage was reported, so the rest may be missing.
  Partial(Usage)

  /// Nothing was reported.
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

/// Why a reservation or a settlement was refused.
pub type Refusal {
  /// A reservation is already held. One request runs at a time in a session,
  /// so nothing may be reserved until the last one is settled or recovered.
  AlreadyReserved

  /// The amount would take the share past its limit, or the share is used up.
  /// The machine sends nothing and the status is `budget`.
  OverLimit

  /// The amount is not a positive number of tokens.
  EmptyReservation

  /// There is no reservation to settle in this share.
  NothingReserved

  /// A limit would pass the ceiling.
  AtCeiling
}

/// The tokens one request can use at most: its prompt in bytes, the framing of
/// the messages, and the output it may produce. A token covers at least one
/// byte of input, and no request carries images or tools, so the first part is
/// an upper bound.
///
/// ## Examples
///
/// ```gleam
/// assert spend.reservation(40_000, 8192) == 49_216
/// ```
pub fn reservation(prompt_bytes: Int, output: Int) -> Int {
  int.max(prompt_bytes, 0) + insight.framing_bytes + int.max(output, 0)
}

/// The output a request may produce, for the reservation. Where a cap is sent
/// and enforced it is the cap that insights sends. Where none is, it is the
/// output the catalogue entry is configured for.
///
/// ## Examples
///
/// ```gleam
/// assert spend.output_of(spend.Enforced, spend.Briefs, 128_000) == 4096
/// ```
///
/// ```gleam
/// assert spend.output_of(spend.Estimate, spend.Briefs, 128_000) == 128_000
/// ```
pub fn output_of(basis: Basis, share: Share, configured: Int) -> Int {
  case basis, share {
    Estimate, _ -> int.max(configured, 0)
    Enforced, Extraction -> insight.extract_output_cap
    Enforced, Briefs -> insight.brief_output_cap
  }
}

/// Whether a crash or a lost attempt can leave the budget short of what the
/// provider billed.
///
/// ## Examples
///
/// ```gleam
/// assert spend.can_undercount(spend.Estimate)
/// ```
pub fn can_undercount(basis: Basis) -> Bool {
  case basis {
    Enforced -> False
    Estimate -> True
  }
}

/// The limits a session starts with. Where a cap is enforced they are the
/// budgets of `insight`. Where it is not, they are those plus twice the
/// configured output, so that one reservation fits in each share, and a limit
/// that would pass the ceiling is refused.
///
/// ## Examples
///
/// ```gleam
/// assert spend.start_limits(spend.Enforced, 0) == Ok(spend.Limits(450_000, 150_000))
/// ```
///
/// ```gleam
/// assert spend.start_limits(spend.Estimate, 128_000)
///   == Ok(spend.Limits(706_000, 406_000))
/// ```
pub fn start_limits(basis: Basis, configured: Int) -> Result(Limits, Refusal) {
  // Where a cap is enforced the budgets are the plain ones. Where it is not,
  // one reservation of the configured output must fit in each share.
  let extra = case basis {
    Enforced -> 0
    Estimate -> 2 * int.max(configured, 0)
  }

  under_ceiling(Limits(
    insight.extract_budget_tokens + extra,
    insight.brief_budget_tokens + extra,
  ))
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
///
/// ## Examples
///
/// ```gleam
/// assert spend.used(progress.Spend(5, 7, 0, 0), spend.Briefs) == 7
/// ```
pub fn used(spent: Spend, share: Share) -> Int {
  case share {
    Extraction -> spent.extract
    Briefs -> spent.brief
  }
}

/// What a share has reserved for the request in flight.
///
/// ## Examples
///
/// ```gleam
/// assert spend.reserved(progress.Spend(5, 7, 9, 0), spend.Extraction) == 9
/// ```
pub fn reserved(spent: Spend, share: Share) -> Int {
  case share {
    Extraction -> spent.reserved_extract
    Briefs -> spent.reserved_brief
  }
}

/// The limit of a share.
///
/// ## Examples
///
/// ```gleam
/// assert spend.limit_of(spend.Limits(5, 6), spend.Briefs) == 6
/// ```
pub fn limit_of(limits: Limits, share: Share) -> Int {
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

/// Stores a reservation in one share, or refuses. This is the only way to make
/// one, so a request cannot be sent under a reservation that was not stored,
/// and nothing can be reserved while an earlier reservation is held.
///
/// ## Examples
///
/// ```gleam
/// let limits = spend.Limits(450_000, 150_000)
/// assert spend.reserve(progress.no_spend, spend.Briefs, limits, 50_000)
///   == Ok(progress.Spend(0, 0, 0, 50_000))
/// ```
pub fn reserve(
  spent: Spend,
  share: Share,
  limits: Limits,
  amount: Int,
) -> Result(Spend, Refusal) {
  // The refusals come in the order a person would fix them: a held reservation
  // first, then an empty amount, then the limit.
  case
    holds_reservation(spent),
    amount < 1,
    used(spent, share) + amount > limit_of(limits, share)
  {
    True, _, _ -> Error(AlreadyReserved)
    _, True, _ -> Error(EmptyReservation)
    _, _, True -> Error(OverLimit)
    False, False, False ->
      Ok(case share {
        Extraction -> Spend(..spent, reserved_extract: amount)
        Briefs -> Spend(..spent, reserved_brief: amount)
      })
  }
}

/// The tokens a usage report bills: the provider's total, or the sum of its
/// parts when that is larger. A reasoning figure is a part of the output and is
/// never added again.
///
/// ## Examples
///
/// ```gleam
/// assert spend.tokens(spend.Usage(10, 5, 2, 1, 0)) == 18
/// ```
///
/// ```gleam
/// assert spend.tokens(spend.Usage(10, 5, 0, 0, 40)) == 40
/// ```
pub fn tokens(usage: Usage) -> Int {
  int.max(
    usage.total,
    usage.input + usage.output + usage.cache_read + usage.cache_write,
  )
}

/// What an attempt is charged, given the reservation made for it. An answer is
/// charged as it reported, even above the reservation. An answer that reported
/// nothing is charged the reservation, and one that reported part of its usage
/// at least that. A request that is proven not to have been billed is charged
/// nothing, and any other failure is charged the larger of what it reported and
/// the reservation, because nothing shows it was free.
///
/// ## Examples
///
/// ```gleam
/// assert spend.charge(100, spend.Rejected) == 0
/// ```
///
/// ```gleam
/// assert spend.charge(100, spend.Answered(spend.Unreported)) == 100
/// ```
pub fn charge(reserved: Int, attempt: Attempt) -> Int {
  case attempt {
    Rejected -> 0
    Answered(Complete(usage)) -> tokens(usage)
    Answered(Partial(usage)) | Lost(Partial(usage)) | Lost(Complete(usage)) ->
      int.max(tokens(usage), reserved)
    Answered(Unreported) | Lost(Unreported) -> reserved
  }
}

/// Replaces the reservation of one share with the charge for its attempt, or
/// refuses when nothing is reserved there.
///
/// ## Examples
///
/// ```gleam
/// let held = progress.Spend(10, 0, 0, 50)
/// assert spend.settle(held, spend.Briefs, spend.Rejected)
///   == Ok(progress.Spend(10, 0, 0, 0))
/// ```
pub fn settle(
  spent: Spend,
  share: Share,
  attempt: Attempt,
) -> Result(Spend, Refusal) {
  let held = reserved(spent, share)

  // A share with nothing reserved has no attempt to settle.
  case held > 0 {
    False -> Error(NothingReserved)
    True -> Ok(charged(spent, share, charge(held, attempt)))
  }
}

/// The spend with `amount` added to a share's use and its reservation cleared.
fn charged(spent: Spend, share: Share, amount: Int) -> Spend {
  case share {
    Extraction ->
      Spend(..spent, extract: spent.extract + amount, reserved_extract: 0)
    Briefs -> Spend(..spent, brief: spent.brief + amount, reserved_brief: 0)
  }
}

/// What a machine that starts charges for the reservations an earlier one left.
/// The request may have been sent and may have been billed, and nothing shows
/// otherwise, so each reservation is charged in full to its own share. A usage
/// row that the lost attempt wrote is passed as `seen` and charged when it is
/// larger. Run before any request.
///
/// ## Examples
///
/// ```gleam
/// let left = progress.Spend(100, 50, 30, 0)
/// assert spend.recover(left, spend.Seen(0, 0)) == progress.Spend(130, 50, 0, 0)
/// ```
pub fn recover(spent: Spend, seen: Seen) -> Spend {
  Spend(
    extract: spent.extract + recovered(spent.reserved_extract, seen.extract),
    brief: spent.brief + recovered(spent.reserved_brief, seen.brief),
    reserved_extract: 0,
    reserved_brief: 0,
  )
}

/// The tokens of usage rows that lost attempts wrote before the crash, for
/// each share, or zero where none was found.
pub type Seen {
  Seen(extract: Int, brief: Int)
}

/// The charge for one reservation that was never settled: nothing when none was
/// held, and otherwise the larger of the reservation and what was seen.
fn recovered(held: Int, seen: Int) -> Int {
  case held > 0 {
    True -> int.max(held, seen)
    False -> 0
  }
}

/// The reservation of an attempt, as the amount the status line can quote: the
/// total the share may still send, or none when the limit is passed.
///
/// ## Examples
///
/// ```gleam
/// assert spend.left(progress.Spend(100, 0, 0, 0), spend.Extraction, spend.Limits(150, 10))
///   == Some(50)
/// ```
pub fn left(spent: Spend, share: Share, limits: Limits) -> Option(Int) {
  let room = limit_of(limits, share) - used(spent, share)

  // A share that is used up has nothing left to quote.
  case room > 0 {
    True -> Some(room)
    False -> None
  }
}
