//// The one way a session-insights request is reserved for and sent.
////
//// ## Flow
////
//// `reserve` → (the machine stores `reservation`) → `send` → (the machine
//// settles under the attempt that the failure module reports).
////
//// 1. `reserve` takes the route and the prompt together and asks the spend
////    module for a reservation under the route's dialect, the prompt's own byte
////    size and the entry's own maximum output. It answers a `Held`, which keeps
////    the route, the prompt and the reservation as one value. The route says
////    which kind of cap the dialect sends, and `cap_of` is the only place the
////    catalogue's type is turned into the one the spend module reads.
//// 2. `reservation` gives the spend module's reservation back, so the
////    machine can store `spend.stored` of it before the request and settle it
////    afterwards.
//// 3. `send` takes the `Held` and nothing else that the request is made of: the
////    route, the prompt and the output cap come out of it. It is the only
////    insights caller of the typed summarizer. The reservation's send limit
////    is `Some(n)` where the dialect sends a cap and `None` where it sends
////    none, so the cap on the wire and the cap that was reserved for cannot
////    be two numbers.
////
//// # What the type guarantees
////
//// A `Held` is made only by `reserve`, so the bytes that were reserved for are
//// the bytes of the prompt that is sent, and the cap that was reserved for
//// is the cap of the route that sends. A caller cannot reserve for a short
//// prompt and send a longer one, or reserve on a route that sends no cap and
//// send on one that does.
////
//// # What it does not guarantee
////
//// The gateway is not part of a `Held`. The route and the gateway that sends
//// must be built from one catalogue value, as `insight_route` says, and nothing
//// here checks that. `send` adds nothing to the prompt. The adapter frames
//// the messages, and the reservation's fixed allowance covers that framing
//// only when the gateway has no prose profile. A profile can add up to 65,536
//// bytes of system text that no reservation counts (protocol-change/135,
//// section 9), so the machine must send through a gateway that has none.
////
//// A `Held` can be sent more than once. The machine must send each one once.
////
//// Nothing here adds a number up, reads a key or names a model or provider.

import client/auxiliary
import client/catalog
import client/insight_route.{type Route}
import gleam/result
import gleam/string
import provider/gateway as provider_gateway
import session_view/insight
import session_view/insight/progress.{type Spend}
import session_view/insight/spend

/// A reservation tied to the route and the prompt it was made for. Only
/// `reserve` makes one, and `send` reads the route, the prompt and the send
/// limit from it alone.
pub opaque type Held {
  Held(route: Route, prompt: String, reservation: spend.Reservation)
}

/// The kind of output cap a catalogue dialect sends, in the type `spend`
/// reads.
///
/// ## Examples
///
/// ```gleam
/// assert insight_send.cap_of(catalog.CapSent) == spend.CapSent
/// ```
pub fn cap_of(cap: catalog.OutputCap) -> spend.Cap {
  case cap {
    catalog.CapSent -> spend.CapSent
    catalog.CapNotSent -> spend.CapNotSent
  }
}

/// Reserves for sending `prompt` on `route`, or says why not. The dialect's
/// cap and the entry's maximum output come from the route, and the byte size
/// is the prompt's own, so a caller cannot reserve under a different dialect
/// or for a different prompt from the ones that are sent.
///
/// ## Examples
///
/// ```gleam
/// // insight_send.reserve(progress.no_spend, limits, spend.Extraction, route, text)
/// ```
pub fn reserve(
  spent: Spend,
  limits: spend.Limits,
  share: spend.Share,
  route: Route,
  prompt: String,
) -> Result(Held, spend.Refusal) {
  // The byte size is taken from the prompt that is kept, so the reservation and
  // the prompt `send` reads cannot differ.
  use reservation <- result.map(spend.reserve(
    spent,
    limits,
    share,
    cap_of(route.cap),
    string.byte_size(prompt),
    route.resolved.max_output_tokens,
  ))
  Held(route:, prompt:, reservation:)
}

/// Prepares a request without a budget: the same `Held`, whose reservation is
/// made against nothing spent and the largest limits the spend module allows,
/// so that only the output cap and the size checks remain. The spending budget
/// was removed (protocol-change/135, the addendum of 2026-12-03); what a
/// request may carry and ask for is still bounded: the prompt's own limit, and
/// the smaller of the insights cap and the entry's maximum output where the
/// dialect sends a cap. The reservation is not stored.
///
/// ## Examples
///
/// ```gleam
/// // insight_send.prepare(spend.Extraction, route, text)
/// ```
pub fn prepare(
  share: spend.Share,
  route: Route,
  prompt: String,
) -> Result(Held, spend.Refusal) {
  let unbounded = spend.Limits(insight.limit_ceiling, insight.limit_ceiling)

  reserve(progress.no_spend, unbounded, share, route, prompt)
}

/// The spend module's reservation inside `held`, for the machine to store
/// before the request and to settle after it.
///
/// ## Examples
///
/// ```gleam
/// // spend.stored(insight_send.reservation(held)) is the spend to store.
/// ```
pub fn reservation(held: Held) -> spend.Reservation {
  held.reservation
}

/// Sends the prompt `held` was made for, on the route it was made for, with the
/// output cap the reservation holds and no other. The answer or the typed
/// failure comes back as the auxiliary summarizer gives it, for
/// `insight_failure` to read. The gateway is the caller's, and is not checked
/// against the route.
///
/// ## Examples
///
/// ```gleam
/// // insight_send.send(gateway, held, timeout_ms: 30_000)
/// ```
pub fn send(
  gateway: provider_gateway.Gateway,
  held: Held,
  timeout_ms timeout_ms: Int,
) -> Result(auxiliary.Answer, auxiliary.Typed) {
  let summarizer =
    auxiliary.typed_gateway_summarizer(
      gateway,
      insight_route.target(held.route),
      timeout_ms:,
      max_output_tokens: spend.send_limit(held.reservation),
    )

  summarizer.ask(held.prompt)
}
