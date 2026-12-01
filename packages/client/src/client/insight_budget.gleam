//// How many tokens a session-insights request may cost before it is sent,
//// and the limit a share starts with.
////
//// ## Flow
////
//// `catalog.output_cap` → `reserve` → `fits` → send. `starting_limit`
//// runs once, when the owner turns insights on.
////
//// A request is sent only when the tokens already used plus its reservation
//// fit under the share's limit (protocol-change/135, section 9). The
//// reservation is an upper bound on what the request can bill when the
//// provider enforces an output limit: a token covers at least one byte of
//// input, there are no images or tools, and the output is cut at the cap.
//// When the dialect sends no cap, nothing stops the provider generating
//// more than the entry's configured maximum, so the reservation is an
//// estimate, and the caller says so (`Estimate`).
////
//// Everything here is pure. The numbers are values handed in; no model, no
//// provider and no clock is named.

import client/catalog.{type OutputCap, CapNotSent, CapSent}
import gleam/bool
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

/// The two budgets a session's insights spend from.
pub type Share {
  /// Reading a part of the session for facts and claims.
  Extract

  /// Writing the brief from the facts.
  Brief
}

/// Whether the reservation bounds the real bill or only estimates it.
pub type Basis {
  /// The request carries an output cap, so the provider stops at it.
  Enforced

  /// No cap is sent; the entry's configured maximum stands in for one.
  Estimate
}

/// A reservation, and what it rests on.
pub type Reservation {
  Reservation(
    /// Prompt bytes, framing and `out`, in tokens.
    tokens: Int,
    /// The output allowance included in `tokens`.
    out: Int,
    /// Whether the output allowance is enforced by the provider.
    basis: Basis,
    /// The cap the request must carry: `Some(out)` for a dialect that sends
    /// one and `None` for one that does not. The machine takes the number it
    /// sends from here and the number it reserved from `tokens`, so the two
    /// come from one value and cannot differ.
    send_limit: Option(Int),
  )
}

/// A value that cannot be a request size or a configured maximum.
pub type Refusal {
  /// The prompt's byte count was negative or over `max_prompt_bytes`.
  PromptBytesOutOfRange(bytes: Int)

  /// The configured maximum was under 1, or over `max_tokens` where it
  /// enters the arithmetic.
  ConfiguredMaximumOutOfRange(tokens: Int)

  /// The reservation or limit would exceed `max_tokens`, so no share could
  /// ever hold it.
  ExceedsShareBound(tokens: Int)
}

/// Bytes of message framing counted on top of the prompt text.
pub const framing_bytes = 1024

/// The most a limit, a reservation or a configured maximum may be: the
/// bound on `control.extract_limit` and `control.brief_limit`.
pub const max_tokens = 20_000_000

/// The longest prompt accepted, in bytes. Prompts are built from bounded
/// parts and are far smaller; the bound keeps the arithmetic meaningful.
pub const max_prompt_bytes = 16_777_216

/// The output cap an insights request sends, when the dialect sends one.
///
/// ## Examples
///
/// ```gleam
/// assert insight_budget.output_cap_of(insight_budget.Extract) == 8192
/// ```
pub fn output_cap_of(share: Share) -> Int {
  case share {
    Extract -> 8192
    Brief -> 4096
  }
}

/// The limit a share starts with before any estimate allowance is added.
///
/// ## Examples
///
/// ```gleam
/// assert insight_budget.default_limit(insight_budget.Brief) == 150_000
/// ```
pub fn default_limit(share: Share) -> Int {
  case share {
    Extract -> 450_000
    Brief -> 150_000
  }
}

/// The reservation for one request: `prompt_bytes + 1,024 + out`.
///
/// When the dialect sends a cap, `out` is the smaller of the insights cap and
/// the entry's own maximum, so an entry that allows only 4,096 is not sent
/// 8,192 and refused for good. That one number is the cap on the wire
/// (`send_limit`) and the output part of the reservation. When the dialect
/// sends none, `out` is the entry's configured maximum and nothing is sent.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(r) = insight_budget.reserve(42_000, catalog.CapSent,
///   insight_budget.Extract, configured_max: 128_000)
/// assert r.tokens == 51_216
/// assert r.send_limit == option.Some(8192)
/// ```
pub fn reserve(
  prompt_bytes: Int,
  cap: OutputCap,
  share: Share,
  configured_max configured_max: Int,
) -> Result(Reservation, Refusal) {
  use <- bool.guard(
    when: prompt_bytes < 0 || prompt_bytes > max_prompt_bytes,
    return: Error(PromptBytesOutOfRange(prompt_bytes)),
  )
  use out <- result.try(output_of(cap, share, configured_max))
  let tokens = prompt_bytes + framing_bytes + out.0
  use <- bool.guard(
    when: tokens > max_tokens,
    return: Error(ExceedsShareBound(tokens)),
  )
  Ok(Reservation(tokens:, out: out.0, basis: out.1, send_limit: out.2))
}

/// The output allowance, its basis and the cap to send. A maximum under 1 is
/// refused for every dialect, since the sent cap is a minimum over it; one
/// over `max_tokens` only where it enters the arithmetic.
fn output_of(
  cap: OutputCap,
  share: Share,
  configured_max: Int,
) -> Result(#(Int, Basis, Option(Int)), Refusal) {
  // A maximum under 1 is refused first; then the dialect decides whose
  // number bounds the output.
  case cap, configured_max >= 1 {
    _, False -> Error(ConfiguredMaximumOutOfRange(configured_max))
    CapSent, True -> {
      let out = int.min(output_cap_of(share), configured_max)
      Ok(#(out, Enforced, Some(out)))
    }
    CapNotSent, True ->
      // Only an estimate multiplies the maximum, so only it is bounded above.
      case configured_max > max_tokens {
        True -> Error(ConfiguredMaximumOutOfRange(configured_max))
        False -> Ok(#(configured_max, Estimate, None))
      }
  }
}

/// The limit a share starts with: the default for a dialect that sends a
/// cap, and the default plus twice the configured maximum for one that does
/// not. Without that allowance a reservation larger than the whole share
/// would send nothing. A dialect that sends a cap never reads the maximum,
/// so it is not checked.
///
/// ## Examples
///
/// ```gleam
/// assert insight_budget.starting_limit(catalog.CapNotSent,
///   insight_budget.Extract, configured_max: 128_000) == Ok(706_000)
/// ```
pub fn starting_limit(
  cap: OutputCap,
  share: Share,
  configured_max configured_max: Int,
) -> Result(Int, Refusal) {
  // A sent cap bounds the output, so the default stands; an estimate needs
  // room for its own output.
  case cap {
    CapSent -> Ok(default_limit(share))
    CapNotSent -> {
      use #(out, _basis, _send) <- result.try(output_of(
        cap,
        share,
        configured_max,
      ))
      let limit = default_limit(share) + 2 * out
      use <- bool.guard(
        when: limit > max_tokens,
        return: Error(ExceedsShareBound(limit)),
      )
      Ok(limit)
    }
  }
}

/// Whether a request may be sent: tokens used plus the reservation must not
/// pass the limit.
///
/// ## Examples
///
/// ```gleam
/// assert insight_budget.fits(used: 0, reservation: 100, limit: 100)
/// ```
pub fn fits(
  used used: Int,
  reservation reservation: Int,
  limit limit: Int,
) -> Bool {
  used >= 0 && reservation >= 0 && used + reservation <= limit
}
