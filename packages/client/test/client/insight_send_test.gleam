//// Tests for `client/insight_send` and `catalog.output_cap`: which dialects
//// send a cap, how that choice reaches `spend`, and the rules the client
//// kept when the budget arithmetic moved to `session_view/insight/spend`.
////
//// The arithmetic itself, its refusals and its charges are tested in
//// `session_view`'s `insight_spend_test`. What is checked here is only what
//// reads a client type: the catalogue's cap, the route and the entry's own
//// maximum. The bytes a request puts on the wire are checked in
//// `insight_matrix_test`, through the real adapters.

import client/catalog.{
  type Dialect, Anthropic, CapNotSent, CapSent, ClaudeAgent, CodexSubscription,
  Gemini, OpenAiCompatible, OpenAiResponses,
}
import client/insight_route
import client/insight_send
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/insight/progress
import session_view/insight/spend

// Every dialect, built by a `case` with no wildcard: a new dialect fails to
// compile here until it is added, as it does in `catalog.output_cap`.
// Every dialect a session's insight can be sent to. A Claude agent is not one:
// `insight_recipient` refuses it, so its arms below are never reached.
fn dialects() -> List(Dialect) {
  let all = [
    Anthropic,
    OpenAiCompatible,
    OpenAiResponses,
    Gemini,
    CodexSubscription(profile: "default"),
  ]
  list.each(all, fn(dialect) {
    case dialect {
      Anthropic
      | ClaudeAgent(command: _)
      | OpenAiCompatible
      | OpenAiResponses
      | Gemini
      | CodexSubscription(profile: _) -> Nil
    }
  })
  all
}

const limits = spend.Limits(450_000, 150_000)

// The entry text for one dialect with a chosen maximum output.
fn catalogue_text(dialect: Dialect, maximum: String) -> String {
  let body = case dialect {
    Anthropic | ClaudeAgent(command: _) ->
      "dialect = \"anthropic\"\nbase_url = \"https://fixture-a.invalid\"\n"
      <> "api_key_env = \"KEY\"\n"
    OpenAiCompatible ->
      "dialect = \"openai\"\nbase_url = \"https://fixture-o.invalid/v1\"\n"
      <> "api_key_env = \"KEY\"\n"
    OpenAiResponses ->
      "dialect = \"openai-responses\"\nauth = \"api-key\"\n"
      <> "base_url = \"https://fixture-r.invalid/v1\"\napi_key_env = \"KEY\"\n"
    Gemini ->
      "dialect = \"gemini\"\nbase_url = \"https://fixture-g.invalid/v1beta\"\n"
      <> "api_key_env = \"KEY\"\n"
    CodexSubscription(profile:) ->
      "dialect = \"codex-subscription\"\nauth = \"codex\"\nprofile = \""
      <> profile
      <> "\"\n"
  }

  "[models.fixture]\n"
  <> body
  <> "model_id = \"fixture-model\"\ncontext_window = 100000\n"
  <> "max_output_tokens = "
  <> maximum
  <> "\n\n[roles]\nmain = [\"fixture\"]\nsummarize = [\"fixture\"]\n"
}

fn route_for(dialect: Dialect, maximum: String) -> insight_route.Route {
  let assert Ok(parsed) = catalog.parse(catalogue_text(dialect, maximum))
  let assert Ok(route) = insight_route.resolve(parsed, None)
  route
}

pub fn only_the_subscription_dialect_sends_no_cap_test() {
  let unsent =
    list.filter(dialects(), fn(dialect) {
      catalog.output_cap(dialect) == CapNotSent
    })
  assert unsent == [CodexSubscription(profile: "default")]
}

pub fn the_catalogue_cap_maps_to_the_one_spend_reads_test() {
  assert insight_send.cap_of(CapSent) == spend.CapSent
  assert insight_send.cap_of(CapNotSent) == spend.CapNotSent
}

pub fn a_route_reserves_under_its_own_dialect_and_maximum_test() {
  list.each(dialects(), fn(dialect) {
    let route = route_for(dialect, "5113")
    let assert Ok(kept) =
      insight_send.reserve(
        progress.no_spend,
        limits,
        spend.Extraction,
        route,
        string.repeat("p", 100),
      )
    let held = insight_send.reservation(kept)

    // The output part is the entry's own maximum, which is below the cap.
    assert spend.tokens(held) == 100 + 1024 + 5113
    case catalog.output_cap(dialect) {
      CapSent -> {
        assert spend.send_limit(held) == Some(5113)
        assert spend.basis(held) == spend.Enforced
      }
      CapNotSent -> {
        assert spend.send_limit(held) == None
        assert spend.basis(held) == spend.Estimate
      }
    }
  })
}

pub fn a_reservation_counts_the_bytes_of_the_prompt_not_its_characters_test() {
  // Fifty characters of two bytes each: 50 characters and 100 bytes.
  let text = string.repeat("é", 50)
  assert string.length(text) == 50
  assert string.byte_size(text) == 100

  let route = route_for(Anthropic, "5113")
  let assert Ok(kept) =
    insight_send.reserve(
      progress.no_spend,
      limits,
      spend.Extraction,
      route,
      text,
    )
  let assert Ok(by_bytes) =
    spend.reserve(
      progress.no_spend,
      limits,
      spend.Extraction,
      spend.CapSent,
      100,
      5113,
    )

  assert insight_send.reservation(kept) == by_bytes
  assert spend.tokens(insight_send.reservation(kept)) == 100 + 1024 + 5113
}

pub fn a_sent_cap_ignores_a_maximum_the_code_never_uses_test() {
  // Above the ceiling on a limit, which only an estimate multiplies: the
  // entry is sent the cap, and a session starts under the plain limits.
  let ceiling = 20_000_000

  assert spend.start_limits(spend.CapSent, ceiling + 1) == Ok(limits)
  assert spend.start_limits(spend.CapSent, 4096) == Ok(limits)

  let assert Ok(held) =
    spend.reserve(
      progress.no_spend,
      limits,
      spend.Briefs,
      spend.CapSent,
      0,
      ceiling + 1,
    )
  assert spend.send_limit(held) == Some(16_384)
}

// Counts how many requests of `each` complete tokens a share sends before a
// reservation is first refused. Each request is reserved for a prompt of
// `prompt_bytes` bytes and settled before the next one is reserved.
fn sent_count(
  spent: progress.Spend,
  limits: spend.Limits,
  share: spend.Share,
  route: insight_route.Route,
  prompt_bytes: Int,
  each: Int,
) -> Int {
  let reserved =
    insight_send.reserve(
      spent,
      limits,
      share,
      route,
      string.repeat("p", prompt_bytes),
    )

  // A refusal ends the count, and a reservation that is held is settled at
  // the reported usage before the next one is asked for.
  case reserved {
    Error(_) -> 0
    Ok(held) -> {
      let reservation = insight_send.reservation(held)
      let assert Ok(after) =
        spend.settle(
          spend.stored(reservation),
          reservation,
          spend.Answered(spend.Complete(spend.Usage(each, 0, 0, 0, each))),
        )
        as "a reservation held by its own spend settles"
      1 + sent_count(after, limits, share, route, prompt_bytes, each)
    }
  }
}

pub fn the_worked_numbers_of_section_nine_test() {
  let codex = CodexSubscription(profile: "default")
  let wide = route_for(codex, "128000")
  let assert Ok(raised) = spend.start_limits(spend.CapNotSent, 128_000)
  assert raised == spend.Limits(706_000, 406_000)
  assert spend.start_limits(spend.CapNotSent, 32_000)
    == Ok(spend.Limits(514_000, 214_000))

  let none = progress.no_spend
  assert sent_count(none, limits, spend.Extraction, wide, 42_000, 9000) == 31
  assert sent_count(none, limits, spend.Briefs, wide, 48_000, 13_500) == 0
  assert sent_count(none, raised, spend.Extraction, wide, 42_000, 9000) == 60
  assert sent_count(none, raised, spend.Briefs, wide, 48_000, 13_500) == 17
}
