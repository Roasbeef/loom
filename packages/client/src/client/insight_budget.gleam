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
import gleam/int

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
  )
}

/// A value that cannot be a request size or a configured maximum.
pub type Refusal {
  /// The prompt's byte count was negative or over `max_prompt_bytes`.
  PromptBytesOutOfRange(bytes: Int)

  /// The configured maximum was under 1 or over `max_tokens`.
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

/// The reservation for one request: `prompt_bytes + 1,024 + out`, where
/// `out` is the insights cap when the dialect sends one and the entry's
/// `configured_max` when it does not.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(r) = insight_budget.reserve(42_000, catalog.CapSent,
///   insight_budget.Extract, configured_max: 128_000)
/// assert r.tokens == 51_216
/// assert r.basis == insight_budget.Enforced
/// ```
pub fn reserve(
  prompt_bytes: Int,
  cap: OutputCap,
  share: Share,
  configured_max configured_max: Int,
) -> Result(Reservation, Refusal) {
  case prompt_bytes < 0 || prompt_bytes > max_prompt_bytes {
    True -> Error(PromptBytesOutOfRange(prompt_bytes))
    False -> reserve_output(prompt_bytes, cap, share, configured_max)
  }
}

/// Adds the output allowance to a prompt size already known to be sane.
///
/// The configured maximum is checked for every dialect, even one that sends
/// a cap and never reads it: a nonsensical value there is a bug upstream.
fn reserve_output(
  prompt_bytes: Int,
  cap: OutputCap,
  share: Share,
  configured_max: Int,
) -> Result(Reservation, Refusal) {
  // A maximum that is not a positive token count is refused first, so the
  // arithmetic below only ever sees values inside the bounds.
  case configured_max < 1 || configured_max > max_tokens {
    True -> Error(ConfiguredMaximumOutOfRange(configured_max))
    False -> {
      // The cap decides whose number bounds the output: the insights cap
      // when the provider is told to stop there, the entry's own otherwise.
      let #(out, basis) = case cap {
        CapSent -> #(output_cap_of(share), Enforced)
        CapNotSent -> #(configured_max, Estimate)
      }

      let tokens = prompt_bytes + framing_bytes + out

      // A reservation over the largest limit could never be sent.
      case tokens > max_tokens {
        True -> Error(ExceedsShareBound(tokens))
        False -> Ok(Reservation(tokens:, out:, basis:))
      }
    }
  }
}

/// The limit a share starts with: the default for a dialect that sends a
/// cap, and the default plus twice the configured maximum for one that does
/// not. Without that allowance a reservation larger than the whole share
/// would send nothing.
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
  // The maximum is checked as `reserve` checks it.
  case configured_max < 1 || configured_max > max_tokens {
    True -> Error(ConfiguredMaximumOutOfRange(configured_max))
    False -> {
      // Only a target with no wire cap needs room for its own output.
      let limit = case cap {
        CapSent -> default_limit(share)
        CapNotSent -> default_limit(share) + 2 * configured_max
      }

      // A limit over the stored bound is refused rather than clamped.
      case limit > max_tokens {
        True -> Error(ExceedsShareBound(limit))
        False -> Ok(limit)
      }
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

/// How many requests, each settling `each` tokens, a share sends before
/// `fits` first refuses, with a fixed reservation. Zero when the first does
/// not fit, or when `each` is not positive.
///
/// ## Examples
///
/// ```gleam
/// assert insight_budget.requests_sent(each: 9000, reservation: 171_024,
///   limit: 450_000) == 31
/// ```
pub fn requests_sent(
  each each: Int,
  reservation reservation: Int,
  limit limit: Int,
) -> Int {
  case each < 1 || reservation < 0 || reservation > limit {
    True -> 0
    False -> 1 + int.max(0, { limit - reservation } / each)
  }
}
