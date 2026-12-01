//// Tests for `client/insight_budget` and `catalog.output_cap`
//// (protocol-change/135, section 9, "The reservation" and "Starting values
//// for an estimate target, worked").
////
//// The wire checks build each dialect's request with the real adapter and
//// read the body. The entry's own maximum (9,001) and the cap sent (5,113)
//// are different odd numbers, and thinking is off, so a number found in a
//// body can only have come from the request's cap or the entry's default.

import client/catalog.{
  type Dialect, Anthropic, CapNotSent, CapSent, CodexSubscription, Gemini,
  OpenAiCompatible, OpenAiResponses,
}
import client/insight_budget.{Brief, Enforced, Estimate, Extract}
import core/message
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/adapter/anthropic
import provider/adapter/gemini
import provider/adapter/openai
import provider/adapter/responses
import provider/model
import qcheck

const seed = 20_261_201

// Every dialect, built by a `case` with no wildcard: a new dialect fails to
// compile here until it is added to the matrix, as it does in
// `catalog.output_cap`.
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
      | OpenAiCompatible
      | OpenAiResponses
      | Gemini
      | CodexSubscription(profile: _) -> Nil
    }
  })
  all
}

fn config() -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed))
}

fn target() -> model.ResolvedModel {
  model.ResolvedModel(
    provider: "fixture",
    model_id: "fixture-model",
    thinking: model.ThinkingOff,
    context_window: 100_000,
    max_output_tokens: 9001,
  )
}

fn request(limit: option.Option(Int)) -> model.ProviderRequest {
  model.ProviderRequest(
    target: model.ForResolved(resolved: target()),
    system: None,
    messages: [
      message.UserMessage(
        content: [message.UserText(text: "hello", text_signature: None)],
        timestamp: 0,
        origin: None,
      ),
    ],
    tools: [],
    max_output_tokens: limit,
  )
}

// The body the dialect's real adapter builds for a request carrying `limit`.
fn wire_body(dialect: Dialect, limit: option.Option(Int)) -> String {
  let sent = request(limit)
  let built = case dialect {
    Anthropic ->
      anthropic.build_request(
        base_url: "https://a.invalid",
        api_key: "k",
        resolved: target(),
        request: sent,
      )
    OpenAiCompatible ->
      openai.build_request(
        base_url: "https://a.invalid",
        api_key: "k",
        resolved: target(),
        request: sent,
      )
    OpenAiResponses ->
      responses.build_request("https://a.invalid", "k", target(), sent)
    Gemini ->
      gemini.build_request(
        base_url: "https://a.invalid",
        api_key: "k",
        resolved: target(),
        request: sent,
      )
    CodexSubscription(profile: _) ->
      responses.build_subscription_request(target(), sent)
  }
  built.body
}

fn reserved(prompt, cap, share, c) -> insight_budget.Reservation {
  let assert Ok(reservation) =
    insight_budget.reserve(prompt, cap, share, configured_max: c)
  reservation
}

pub fn the_cap_on_the_wire_is_the_reserved_number_test() {
  // The entry allows 5,113; the machine takes the cap it sends from the
  // reservation, and the adapter's body carries exactly that number and not
  // the entry's default of 9,001 or the insights cap of 8,192.
  list.each(dialects(), fn(dialect) {
    let reservation = reserved(10, catalog.output_cap(dialect), Extract, 5113)
    let body = wire_body(dialect, reservation.send_limit)
    assert !string.contains(body, "8192")
    case catalog.output_cap(dialect) {
      CapSent -> {
        assert reservation.send_limit == Some(5113)
        assert string.contains(body, "5113")
        assert !string.contains(body, "9001")
      }
      CapNotSent -> {
        assert reservation.send_limit == None
        assert !string.contains(body, "5113")
      }
    }
  })
}

pub fn only_the_subscription_dialect_sends_no_cap_test() {
  let unsent =
    list.filter(dialects(), fn(dialect) {
      catalog.output_cap(dialect) == CapNotSent
    })
  assert unsent == [CodexSubscription(profile: "default")]
}

// --- the cap is the smaller of the insights cap and the entry's maximum -------

pub fn the_cap_follows_the_smaller_of_the_two_test() {
  // Below, equal to and above the insights cap, for both shares.
  list.each(
    [
      #(Extract, 4096, 4096),
      #(Extract, 8192, 8192),
      #(Extract, 20_000, 8192),
      #(Brief, 4000, 4000),
      #(Brief, 4096, 4096),
      #(Brief, 9000, 4096),
    ],
    fn(row) {
      let #(share, maximum, expected) = row
      let r = reserved(100, CapSent, share, maximum)
      assert r.out == expected
      assert r.send_limit == Some(expected)
      assert r.tokens == 100 + insight_budget.framing_bytes + expected
      assert r.basis == Enforced
    },
  )
}

pub fn an_entry_below_the_cap_is_not_refused_for_a_number_it_cannot_take_test() {
  // 4,096 is a valid entry: it is sent 4,096, not 8,192.
  assert reserved(0, CapSent, Extract, 4096).send_limit == Some(4096)
  assert insight_budget.starting_limit(CapSent, Extract, configured_max: 4096)
    == Ok(450_000)
}

pub fn a_sent_cap_ignores_a_maximum_the_code_never_uses_test() {
  // Above the bound on a limit, which only an estimate multiplies.
  let huge = insight_budget.max_tokens + 1
  assert reserved(0, CapSent, Extract, huge).send_limit == Some(8192)
  assert insight_budget.starting_limit(CapSent, Brief, configured_max: huge)
    == Ok(150_000)
}

// --- the worked numbers of section 9 -----------------------------------------

pub fn the_reservation_is_prompt_framing_and_output_test() {
  // 42,000 + 1,024 + 8,192 and 48,000 + 1,024 + 4,096: "51k / 53k".
  assert reserved(42_000, CapSent, Extract, 32_000).tokens == 51_216
  assert reserved(48_000, CapSent, Brief, 32_000).tokens == 53_120

  // A target with no cap uses its configured maximum: "75k / 81k" and
  // "171k / 177k".
  assert reserved(42_000, CapNotSent, Extract, 32_000).tokens == 75_024
  assert reserved(48_000, CapNotSent, Brief, 32_000).tokens == 81_024
  assert reserved(42_000, CapNotSent, Extract, 128_000).tokens == 171_024
  assert reserved(48_000, CapNotSent, Brief, 128_000).tokens == 177_024
}

pub fn the_basis_names_what_bounds_the_output_test() {
  let sent = reserved(1, CapSent, Extract, 5)
  let unsent = reserved(1, CapNotSent, Extract, 5)
  assert sent.basis == Enforced
  assert unsent.basis == Estimate
  assert unsent.out == 5
  assert unsent.send_limit == None
}

pub fn starting_limits_follow_the_table_test() {
  let start = fn(cap, share, c) {
    insight_budget.starting_limit(cap, share, configured_max: c)
  }
  assert start(CapSent, Extract, 128_000) == Ok(450_000)
  assert start(CapSent, Brief, 128_000) == Ok(150_000)
  assert start(CapNotSent, Extract, 32_000) == Ok(514_000)
  assert start(CapNotSent, Brief, 32_000) == Ok(214_000)
  assert start(CapNotSent, Extract, 128_000) == Ok(706_000)
  assert start(CapNotSent, Brief, 128_000) == Ok(406_000)
}

// How many requests of `each` settled tokens are sent before `fits` first
// refuses, counted by asking `fits` request by request.
fn sent_count(each: Int, reservation: Int, limit: Int) -> Int {
  count_from(0, each, reservation, limit)
}

fn count_from(used: Int, each: Int, reservation: Int, limit: Int) -> Int {
  case insight_budget.fits(used:, reservation:, limit:) {
    True -> 1 + count_from(used + each, each, reservation, limit)
    False -> 0
  }
}

pub fn requests_sent_before_the_share_is_used_test() {
  // The rule is `used + R <= limit`, with `used` 9,000 per extraction and
  // 13,500 per brief: 31 and 0 under the default limits, and 60 and 17 under
  // `default + 2C` (the first request fits at `used` = 0).
  assert sent_count(9000, 171_024, 450_000) == 31
  assert sent_count(13_500, 177_024, 150_000) == 0
  assert sent_count(9000, 171_024, 706_000) == 60
  assert sent_count(13_500, 177_024, 406_000) == 17
}

// --- refused values ----------------------------------------------------------

pub fn nonsense_is_refused_test() {
  assert insight_budget.reserve(-1, CapSent, Extract, configured_max: 10)
    == Error(insight_budget.PromptBytesOutOfRange(-1))
  assert insight_budget.reserve(
      insight_budget.max_prompt_bytes + 1,
      CapSent,
      Extract,
      configured_max: 10,
    )
    == Error(insight_budget.PromptBytesOutOfRange(
      insight_budget.max_prompt_bytes + 1,
    ))
  assert insight_budget.reserve(1, CapSent, Extract, configured_max: 0)
    == Error(insight_budget.ConfiguredMaximumOutOfRange(0))
  assert insight_budget.reserve(1, CapNotSent, Extract, configured_max: -5)
    == Error(insight_budget.ConfiguredMaximumOutOfRange(-5))

  // Where the maximum is multiplied it is also bounded above.
  assert insight_budget.reserve(
      1,
      CapNotSent,
      Extract,
      configured_max: insight_budget.max_tokens + 1,
    )
    == Error(insight_budget.ConfiguredMaximumOutOfRange(
      insight_budget.max_tokens + 1,
    ))

  // A reservation no share could hold.
  let assert Error(insight_budget.ExceedsShareBound(_)) =
    insight_budget.reserve(
      1000,
      CapNotSent,
      Extract,
      configured_max: insight_budget.max_tokens,
    )
  let assert Error(insight_budget.ExceedsShareBound(_)) =
    insight_budget.starting_limit(
      CapNotSent,
      Extract,
      configured_max: 10_000_000,
    )
}

pub fn fits_refuses_negative_inputs_test() {
  assert !insight_budget.fits(used: -1, reservation: 1, limit: 100)
  assert !insight_budget.fits(used: 1, reservation: -1, limit: 100)
}

// --- properties --------------------------------------------------------------

pub fn the_reservation_never_undercounts_its_parts_test() {
  qcheck.run(
    config(),
    qcheck.tuple2(
      qcheck.bounded_int(0, 1_000_000),
      qcheck.bounded_int(1, 5_000_000),
    ),
    fn(drawn) {
      let #(prompt, c) = drawn
      list.each([Extract, Brief], fn(share) {
        let sent = reserved(prompt, CapSent, share, c)
        let unsent = reserved(prompt, CapNotSent, share, c)

        // The sent cap is the smaller of the two numbers and is what the
        // reservation counts.
        assert sent.out == int_min(insight_budget.output_cap_of(share), c)
        assert sent.tokens == prompt + insight_budget.framing_bytes + sent.out
        assert sent.send_limit == Some(sent.out)
        assert unsent.tokens == prompt + insight_budget.framing_bytes + c
      })
    },
  )
}

fn int_min(a: Int, b: Int) -> Int {
  case a < b {
    True -> a
    False -> b
  }
}

pub fn an_estimate_target_can_always_send_one_request_test() {
  qcheck.run(
    config(),
    qcheck.tuple2(
      qcheck.bounded_int(0, 60_000),
      qcheck.bounded_int(1, 4_000_000),
    ),
    fn(drawn) {
      let #(prompt, c) = drawn
      list.each([Extract, Brief], fn(share) {
        let assert Ok(limit) =
          insight_budget.starting_limit(CapNotSent, share, configured_max: c)
        let reservation = reserved(prompt, CapNotSent, share, c)

        // The point of "default + 2C": the first request fits.
        assert insight_budget.fits(
          used: 0,
          reservation: reservation.tokens,
          limit:,
        )
      })
    },
  )
}
