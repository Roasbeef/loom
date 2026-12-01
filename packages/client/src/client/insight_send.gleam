//// The one way a session-insights request is reserved for and sent.
////
//// ## Flow
////
//// `reserve` → (the machine stores the reservation) → `send` → (the machine
//// settles under the attempt that the failure module reports).
////
//// 1. `reserve` asks the spend module for a reservation under the route's
////    dialect and the entry's own maximum output. The route says which kind of
////    cap the dialect sends, and `cap_of` is the only place the catalogue's
////    type is turned into the one the spend module reads.
//// 2. `send` takes that reservation and puts the output cap the reservation
////    holds on the request. It is the only insights caller of the typed
////    summarizer, and it takes no number of its own, so the cap on the wire and
////    the cap that was reserved for cannot be two numbers: the reservation's
////    send limit is `Some(n)` where the dialect sends a cap and `None` where
////    it sends none.
////
//// Nothing here adds a number up, reads a key or names a model or provider.
//// The route and the gateway that sends must be built from one catalogue
//// value, as the route module says.

import client/auxiliary
import client/catalog
import client/insight_route.{type Route}
import provider/gateway as provider_gateway
import session_view/insight/progress.{type Spend}
import session_view/insight/spend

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

/// Reserves for one request on `route`, or says why not. The dialect's cap
/// and the entry's maximum output come from the route, so a caller cannot
/// reserve under a different dialect from the one that sends.
///
/// ## Examples
///
/// ```gleam
/// // insight_send.reserve(progress.no_spend, limits, spend.Extraction, route, 42_000)
/// ```
pub fn reserve(
  spent: Spend,
  limits: spend.Limits,
  share: spend.Share,
  route: Route,
  prompt_bytes: Int,
) -> Result(spend.Reservation, spend.Refusal) {
  spend.reserve(
    spent,
    limits,
    share,
    cap_of(route.cap),
    prompt_bytes,
    route.resolved.max_output_tokens,
  )
}

/// Sends one prompt on `route` under `held`, with the output cap the
/// reservation holds and no other. The answer or the typed failure comes back
/// as the auxiliary summarizer gives it, for `insight_failure` to read.
///
/// ## Examples
///
/// ```gleam
/// // insight_send.send(gateway, route, held, timeout_ms: 30_000, prompt: text)
/// ```
pub fn send(
  gateway: provider_gateway.Gateway,
  route: Route,
  held: spend.Reservation,
  timeout_ms timeout_ms: Int,
  prompt prompt: String,
) -> Result(auxiliary.Answer, auxiliary.Typed) {
  let summarizer =
    auxiliary.typed_gateway_summarizer(
      gateway,
      insight_route.target(route),
      timeout_ms:,
      max_output_tokens: spend.send_limit(held),
    )

  summarizer.ask(prompt)
}
