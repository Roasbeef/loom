//// Tests for `client/insight_route` (protocol-change/135, section 9, "Route,
//// no fallback to `main`").
////
//// Each test parses a real catalogue, so the role tables, profiles and
//// model pins are the ones the daemon reads. The catalogues name no real
//// model; the identifiers are fixture words.

import client/catalog
import client/insight_recipient
import client/insight_route.{
  NoConfiguredEntry, NoSummarizeRole, RecipientRefused, UnknownProfile,
}
import core/clock
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import provider/gateway as provider_gateway
import provider/model
import provider/secret
import support/provider as provider_test

fn entry(name: String, extra: String) -> String {
  "[models."
  <> name
  <> "]\ndialect = \"openai\"\n"
  <> "base_url = \"https://"
  <> name
  <> ".invalid/v1\"\napi_key_env = \"KEY_"
  <> name
  <> "\"\nmodel_id = \"fixture-"
  <> name
  <> "\"\ncontext_window = 1000\nmax_output_tokens = 100\n"
  <> extra
  <> "\n"
}

fn parsed(text: String) -> catalog.Catalog {
  let assert Ok(found) = catalog.parse(text)
  found
}

fn route_of(text: String) {
  insight_route.resolve(parsed(text), None)
}

pub fn only_main_routed_gives_no_route_and_no_fallback_test() {
  let text = entry("a", "") <> "\n[roles]\nmain = [\"a\"]\n"
  assert route_of(text) == Error(NoSummarizeRole)
  // `auxiliary.target` would have used main here; insights do not.
}

pub fn the_first_entry_is_used_and_the_second_never_is_test() {
  let text =
    entry("a", "")
    <> entry("b", "")
    <> "\n[roles]\nmain = [\"a\"]\nsummarize = [\"b\", \"a\"]\n"
  let assert Ok(route) = route_of(text)
  assert route.resolved.provider == "b"
  assert route.resolved.model_id == "fixture-b"
  assert route.resolved.thinking == model.ThinkingOff
  assert route.cap == catalog.CapSent
  assert route.resolved.max_output_tokens == 100
  assert route.recipient.host == "b.invalid"
  assert insight_route.target(route)
    == model.ForResolved(resolved: route.resolved)
  assert string.contains(insight_route.words(route), "fixture-b")
}

pub fn a_name_that_is_no_configured_model_is_skipped_like_the_gateway_test() {
  // The chain's first name is unknown, so the second is the first usable
  // entry, as `gateway.resolve` answers for a gateway built from it.
  let parsed =
    parsed(entry("b", "") <> "\n[roles]\nmain = [\"b\"]\nsummarize = [\"b\"]\n")
  let ghosted =
    catalog.Catalog(..parsed, roles: [
      #(model.Summarize, ["ghost", "b"]),
      #(model.Main, ["b"]),
    ])
  let assert Ok(route) = insight_route.resolve(ghosted, None)
  assert route.resolved.provider == "b"

  let gateway =
    catalog.gateway(
      ghosted,
      transport: provider_test.silent(),
      secrets: secret.from_list([]),
      clock: clock.fixed(1),
    )
  let assert Ok(resolved) = provider_gateway.resolve(gateway, model.Summarize)
  assert resolved.provider == route.resolved.provider
}

pub fn a_chain_naming_nothing_configured_is_no_entry_test() {
  let base = parsed(entry("b", "") <> "\n[roles]\nmain = [\"b\"]\n")
  let none =
    catalog.Catalog(..base, roles: [#(model.Summarize, ["ghost", "other"])])
  assert insight_route.resolve(none, None) == Error(NoConfiguredEntry)
  let empty = catalog.Catalog(..base, roles: [#(model.Summarize, [])])
  assert insight_route.resolve(empty, None) == Error(NoSummarizeRole)
}

pub fn an_unusable_first_entry_is_refused_not_skipped_test() {
  let text =
    entry("a", "")
    <> "[models.bad]\ndialect = \"openai\"\n"
    <> "base_url = \"https://user:pw@bad.invalid/v1\"\napi_key_env = \"K\"\n"
    <> "model_id = \"m\"\ncontext_window = 1000\nmax_output_tokens = 100\n"
    <> "\n[roles]\nmain = [\"a\"]\nsummarize = [\"bad\", \"a\"]\n"
  let assert Error(RecipientRefused(reason)) = route_of(text)
  assert !string.contains(reason, "pw")
  assert !string.contains(reason, "bad.invalid")
}

pub fn a_subscription_entry_routes_without_a_cap_test() {
  let text =
    "[models.sub]\ndialect = \"codex-subscription\"\nauth = \"codex\"\n"
    <> "profile = \"default\"\nmodel_id = \"fixture-sub\"\n"
    <> "context_window = 1000\nmax_output_tokens = 32000\n"
    <> "\n[roles]\nmain = [\"sub\"]\nsummarize = [\"sub\"]\n"
  let assert Ok(route) = route_of(text)
  assert route.cap == catalog.CapNotSent
  assert route.resolved.max_output_tokens == 32_000
  assert route.recipient.profile == Some("default")
  assert route.recipient.host == ""
}

// --- model ids that can change the address -------------------------------------

fn gemini_with(model_id: String) -> String {
  "[models.g]\ndialect = \"gemini\"\napi_key_env = \"K\"\nmodel_id = \""
  <> model_id
  <> "\"\ncontext_window = 1000\nmax_output_tokens = 100\n"
  <> "\n[roles]\nmain = [\"g\"]\nsummarize = [\"g\"]\n"
}

pub fn a_gemini_model_id_that_is_not_a_plain_path_segment_is_refused_test() {
  list.each(
    ["a/b", "a?b", "a#b", "a%2fb", ".", "..", "a b", "a:b", "x\\\\y"],
    fn(id) {
      assert route_of(gemini_with(id))
        == Error(insight_route.ModelIdChangesAddress)
        as id
    },
  )
}

pub fn an_ordinary_gemini_model_id_is_kept_test() {
  list.each(["fixture-model", "fixture_2.5-flash", "a.b"], fn(id) {
    let assert Ok(route) = route_of(gemini_with(id))
    assert route.resolved.model_id == id
  })
}

pub fn model_ids_that_travel_in_the_body_are_not_restricted_test() {
  // The other adapters send the model id in the JSON body, where a slash or a
  // colon cannot change the address; many OpenAI-compatible services use them.
  let openai = fn(id) {
    entry("o", "")
    |> string.replace("fixture-o", id)
    <> "\n[roles]\nmain = [\"o\"]\nsummarize = [\"o\"]\n"
  }
  list.each(["org/model:free", "a?b#c%d"], fn(id) {
    let assert Ok(route) = route_of(openai(id))
    assert route.resolved.model_id == id
  })
}

// --- profiles ------------------------------------------------------------------

fn with_profiles() -> catalog.Catalog {
  parsed(
    entry("a", "")
    <> entry("b", "")
    <> entry("c", "")
    <> "\n[roles]\nmain = [\"a\"]\nsummarize = [\"a\"]\n"
    <> "\n[profiles.over.roles]\nsummarize = [\"b\"]\n"
    <> "\n[profiles.keeps.roles]\nmain = [\"c\"]\n",
  )
}

pub fn a_profile_that_sets_summarize_replaces_the_chain_test() {
  let assert Ok(route) = insight_route.resolve(with_profiles(), Some("over"))
  assert route.resolved.provider == "b"
}

pub fn a_profile_with_no_summarize_keeps_the_default_chain_test() {
  let assert Ok(route) = insight_route.resolve(with_profiles(), Some("keeps"))
  assert route.resolved.provider == "a"
}

pub fn no_profile_uses_the_roles_table_test() {
  let assert Ok(route) = insight_route.resolve(with_profiles(), None)
  assert route.resolved.provider == "a"
}

pub fn an_unknown_profile_is_named_test() {
  assert insight_route.resolve(with_profiles(), Some("nope"))
    == Error(UnknownProfile("nope"))
}

pub fn pinning_the_main_model_does_not_move_the_route_test() {
  let assert Ok(pinned) = catalog.select_model(with_profiles(), "c")
  let assert Ok(route) = insight_route.resolve(pinned, None)
  assert route.resolved.provider == "a"
}

pub fn the_route_names_the_same_recipient_the_entry_gives_test() {
  let assert Ok(route) = insight_route.resolve(with_profiles(), Some("over"))
  let assert Ok(found) = catalog.find(with_profiles(), "b")
  assert Ok(route.recipient) == insight_recipient.of_entry(found)
  assert result.is_ok(insight_recipient.of_entry(found))
}
