//// The one route session insights may use: the first entry of the
//// `summarize` role, with no fallback to `main`.
////
//// ## Flow
////
//// `resolve` → `target` → `words`
////
//// 1. `resolve` reads the summarize role's chain in the catalogue, after any
////    profile has replaced the role table, and answers a `Route` or a typed
////    reason there is none.
//// 2. `target` pins the request to exactly that entry.
//// 3. `words` is the sentence the app shows for the route, so the owner
////    sees where the text would go before approving it.
////
//// The auxiliary requests of the block summaries fall back to the main model
//// when no summarize model is routed, which is right for a one-line label and
//// wrong here: insights send a session's text to whoever the owner approved,
//// and the owner approved the summarize route. So there is no fallback to
//// main (protocol-change/135, section 9, "Route, no fallback to main").
////
//// # Which entry
////
//// The first entry of the chain that is a configured model, which is what
//// `provider/gateway.resolve` answers for a gateway built by
//// `catalog.gateway`: that gateway registers one provider per catalogue entry
//// and drops a chain name that names none. Later entries are never used. An
//// entry whose recipient cannot be built (a base URL with userinfo, a query
//// or a fragment) is a refusal, not a reason to try the next entry, because
//// the owner approves one recipient and a silent move to another would send
//// the text somewhere not approved.
////
//// Nothing here sends anything, reads a key or names a model.

import client/catalog.{type Catalog, type CatalogModel, type OutputCap}
import client/insight_recipient.{type Recipient}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import provider/model

/// A usable route: the entry, as the machine will pin it.
pub type Route {
  Route(
    /// The identity to pin: the entry's own name and model, thinking off.
    resolved: model.ResolvedModel,
    /// The entry's dialect.
    dialect: catalog.Dialect,
    /// Whether this dialect sends an output cap on the wire.
    cap: OutputCap,
    /// The entry's configured `max_output_tokens`, the reservation's output
    /// allowance when no cap is sent.
    configured_max: Int,
    /// Who the request goes to.
    recipient: Recipient,
  )
}

/// Why there is no route.
pub type NoRoute {
  /// The named profile does not exist.
  UnknownProfile(name: String)

  /// The role table has no `summarize` chain, or an empty one.
  NoSummarizeRole

  /// The chain names no configured model.
  NoConfiguredEntry

  /// The first entry's address cannot be a recipient. The words are fixed
  /// and never repeat the address.
  RecipientRefused(reason: String)
}

/// Resolves the `summarize` route of a catalogue, for a session using
/// `profile` (`None` for the default `[roles]`).
///
/// ## Examples
///
/// ```gleam
/// // A catalogue routing only `main` gives Error(NoSummarizeRole).
/// // One routing summarize to ["a", "b"] gives the route of "a".
/// ```
pub fn resolve(
  catalogue: Catalog,
  profile: Option(String),
) -> Result(Route, NoRoute) {
  use selected <- result.try(selected(catalogue, profile))
  use chain <- result.try(chain_of(selected))
  use entry <- result.try(first_entry(selected, chain))
  route_of(entry)
}

/// The catalogue a session on `profile` routes by.
fn selected(
  catalogue: Catalog,
  profile: Option(String),
) -> Result(Catalog, NoRoute) {
  case profile {
    None -> Ok(catalogue)
    Some(name) ->
      catalog.select_profile(catalogue, name)
      |> result.replace_error(UnknownProfile(name))
  }
}

/// The names the summarize role lists, in order.
fn chain_of(catalogue: Catalog) -> Result(List(String), NoRoute) {
  case list.key_find(catalogue.roles, model.Summarize) {
    Ok([_, ..] as chain) -> Ok(chain)
    Ok([]) | Error(Nil) -> Error(NoSummarizeRole)
  }
}

/// The first name in the chain that is a configured model.
fn first_entry(
  catalogue: Catalog,
  chain: List(String),
) -> Result(CatalogModel, NoRoute) {
  list.find_map(chain, fn(name) { catalog.find(catalogue, name) })
  |> result.replace_error(NoConfiguredEntry)
}

/// The route an entry stands for.
fn route_of(entry: CatalogModel) -> Result(Route, NoRoute) {
  use recipient <- result.map(
    insight_recipient.of_entry(entry)
    |> result.map_error(RecipientRefused),
  )
  Route(
    resolved: model.ResolvedModel(
      ..catalog.resolved(entry),
      thinking: model.ThinkingOff,
    ),
    dialect: entry.dialect,
    cap: catalog.output_cap(entry.dialect),
    configured_max: entry.max_output_tokens,
    recipient:,
  )
}

/// The request target for a route: exactly this entry, no walk through the
/// chain, thinking off.
///
/// ## Examples
///
/// ```gleam
/// // insight_route.target(route) == model.ForResolved(resolved: route.resolved)
/// ```
pub fn target(route: Route) -> model.RequestTarget {
  model.ForResolved(resolved: route.resolved)
}

/// The sentence the app shows for this route: the recipient's words with the
/// model the route names.
///
/// ## Examples
///
/// ```gleam
/// // insight_route.words(route) names route.resolved.model_id
/// ```
pub fn words(route: Route) -> String {
  insight_recipient.words(route.recipient, route.resolved.model_id)
}
