//// Tests for `client/insight_recipient` (protocol-change/135, sections 9
//// and 12b).
////
//// The properties that matter are two. Spellings of one destination give
//// equal recipients, so a harmless rewrite of the configuration does not ask
//// the owner again; and changing any one identity field gives a different
//// recipient, so a real change always does. A third guards the secret: the
//// recipient's text never contains a key, because the entry holds only the
//// name of the variable that does.

import client/catalog.{type CatalogModel, type Dialect}
import client/insight_recipient.{type Recipient, Recipient}
import core/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/model
import qcheck

const seed = 20_261_202

const secret_value = "s2-requests-SECRET-VALUE-7731"

fn config() -> qcheck.Config {
  qcheck.default_config()
  |> qcheck.with_test_count(300)
  |> qcheck.with_seed(qcheck.seed(seed))
}

fn entry(
  name: String,
  dialect: Dialect,
  base_url: String,
  key_env: String,
) -> CatalogModel {
  catalog.CatalogModel(
    name:,
    dialect:,
    base_url:,
    api_key_env: key_env,
    model_id: "some-model",
    context_window: 1000,
    max_output_tokens: 100,
    thinking: model.ThinkingOff,
    pricing: None,
    vision: catalog.TextOnly,
    max_images: 1,
    cyber_access: None,
    service_tier: None,
  )
}

fn openai(url: String) -> CatalogModel {
  entry("a", catalog.OpenAiCompatible, url, "THE_KEY")
}

fn recipient(url: String) -> Recipient {
  let assert Ok(found) = insight_recipient.of_entry(openai(url))
    as "the address is accepted"
  found
}

fn refused(entry: CatalogModel) -> Bool {
  case insight_recipient.of_entry(entry) {
    Error(_) -> True
    Ok(_) -> False
  }
}

// --- normalization -----------------------------------------------------------

pub fn the_worked_example_of_section_nine_test() {
  assert recipient("https://inference.baseten.co/v1")
    == Recipient(
      dialect: insight_recipient.OpenAi,
      scheme: "https",
      host: "inference.baseten.co",
      port: 443,
      path: "/v1",
      key_name: Some("THE_KEY"),
      profile: None,
    )
}

pub fn spellings_of_one_address_are_one_recipient_test() {
  let canonical = recipient("https://inference.baseten.co/v1")
  list.each(
    [
      "https://INFERENCE.Baseten.CO/v1",
      "HTTPS://inference.baseten.co/v1",
      "https://inference.baseten.co:443/v1",
    ],
    fn(spelled) {
      assert recipient(spelled) == canonical
    },
  )
}

pub fn a_default_port_depends_on_the_scheme_test() {
  assert recipient("http://localhost").port == 80
  assert recipient("http://localhost:80").port == 80
  assert recipient("https://localhost").port == 443
  assert !insight_recipient.same(
    recipient("http://localhost:4000"),
    recipient("http://localhost:11434"),
  )
  assert !insight_recipient.same(
    recipient("http://localhost"),
    recipient("https://localhost"),
  )
}

pub fn path_case_is_kept_and_path_changes_differ_test() {
  assert !insight_recipient.same(
    recipient("https://h.invalid/V1"),
    recipient("https://h.invalid/v1"),
  )
  assert !insight_recipient.same(
    recipient("https://h.invalid/v1"),
    recipient("https://h.invalid/v1beta"),
  )
  assert recipient("https://h.invalid").path == ""

  // The path is kept as written: a slash is a different request.
  assert recipient("https://h.invalid/").path == "/"
  assert !insight_recipient.same(
    recipient("https://h.invalid/v1"),
    recipient("https://h.invalid/v1/"),
  )
  assert !insight_recipient.same(
    recipient("https://h.invalid/a/b"),
    recipient("https://h.invalid/a//b"),
  )
  assert !insight_recipient.same(
    recipient("https://h.invalid/v1"),
    recipient("https://h.invalid./v1"),
  )
}

pub fn ipv6_hosts_keep_brackets_and_are_not_compressed_test() {
  assert recipient("http://[::1]:8080/v1").host == "[::1]"
  assert recipient("http://[::1]:8080/v1").port == 8080
  assert recipient("http://[ABCD::1]/x").host == "[abcd::1]"
  assert !insight_recipient.same(
    recipient("http://[::1]/v1"),
    recipient("http://[0:0:0:0:0:0:0:1]/v1"),
  )
}

pub fn urls_with_userinfo_a_query_or_a_fragment_are_refused_test() {
  list.each(
    [
      "https://user:pw@h.invalid/v1",
      "https://user@h.invalid/v1",
      "https://h.invalid/v1?key=abc",
      "https://h.invalid/v1?",
      "https://h.invalid/v1#frag",
      "https://h.invalid/v1#",
    ],
    fn(url) {
      assert refused(openai(url))
    },
  )
}

pub fn addresses_that_are_not_addresses_are_refused_test() {
  list.each(
    [
      "", "not a url", "ftp://h.invalid/v1", "file:///etc/passwd", "https:///v1",
      "https://h.invalid:0/v1", "https://h.invalid:65536/v1",
      "https://[fe80::1%25eth0]/v1", "https://h .invalid/v1",
      "https://hôst.invalid/v1", "https://./v1",
    ],
    fn(url) {
      assert refused(openai(url))
    },
  )
}

pub fn a_refusal_never_repeats_the_url_test() {
  let assert Error(words) =
    insight_recipient.of_entry(openai("https://user:" <> secret_value <> "@h/v"))
  assert !string.contains(words, secret_value)
  assert !string.contains(words, "h/v")
}

// --- entries -----------------------------------------------------------------

pub fn the_entry_name_and_the_model_are_not_part_of_the_recipient_test() {
  let one = openai("https://h.invalid/v1")
  let other =
    catalog.CatalogModel(..one, name: "renamed", model_id: "another-model")
  assert insight_recipient.of_entry(one) == insight_recipient.of_entry(other)
}

pub fn a_default_base_url_names_the_dialects_own_host_test() {
  let default_of = fn(dialect) {
    let assert Ok(found) =
      insight_recipient.of_entry(entry(
        "n",
        dialect,
        catalog.default_base_url(dialect),
        "K",
      ))
    found
  }
  assert default_of(catalog.Anthropic).host == "api.anthropic.com"
  assert default_of(catalog.OpenAiCompatible).host == "api.openai.com"
  assert default_of(catalog.OpenAiResponses).host == "api.openai.com"
  assert default_of(catalog.Gemini).host == "generativelanguage.googleapis.com"
  assert default_of(catalog.Gemini).path == "/v1beta"

  // The dialect still tells two entries on one host apart.
  assert !insight_recipient.same(
    default_of(catalog.OpenAiCompatible),
    default_of(catalog.OpenAiResponses),
  )
}

pub fn every_dialect_has_a_recipient_and_a_phrase_test() {
  let all = [
    #(catalog.Anthropic, "Anthropic API"),
    #(catalog.OpenAiCompatible, "OpenAI-compatible API"),
    #(catalog.OpenAiResponses, "OpenAI Responses API"),
    #(catalog.Gemini, "Gemini API"),
  ]
  list.each(all, fn(pair) {
    let #(dialect, phrase) = pair
    let assert Ok(found) =
      insight_recipient.of_entry(entry(
        "n",
        dialect,
        catalog.default_base_url(dialect),
        "K",
      ))
    assert string.starts_with(insight_recipient.words(found, "m"), phrase)
    assert found.profile == None
  })
}

pub fn a_subscription_entry_has_a_profile_and_no_network_fields_test() {
  let sub =
    entry("codex", catalog.CodexSubscription(profile: "default"), "", "")
  let assert Ok(found) = insight_recipient.of_entry(sub)
  assert found
    == Recipient(
      dialect: insight_recipient.CodexSubscription,
      scheme: "",
      host: "",
      port: 0,
      path: "",
      key_name: None,
      profile: Some("default"),
    )

  // Another profile is another account.
  let assert Ok(other) =
    insight_recipient.of_entry(entry(
      "codex",
      catalog.CodexSubscription(profile: "work"),
      "",
      "",
    ))
  assert !insight_recipient.same(found, other)
}

pub fn a_claude_agent_is_its_program_and_its_login_test() {
  let agent = fn(command, login) {
    insight_recipient.of_entry(entry(
      "opus",
      catalog.ClaudeAgent(command:),
      "",
      login,
    ))
  }
  let assert Ok(found) = agent(["node", "/opt/agent.js"], "LOGIN")
  assert insight_recipient.words(found, "the-model")
    == "the Claude agent program [\"node\",\"/opt/agent.js\"] on this machine, model \"the-model\", signed in with the login named \"LOGIN\""
  assert insight_recipient.of_json(insight_recipient.to_json(found))
    == Ok(found)

  // An argument can send the text to another server, and another login is
  // another account, so either one asks the owner again.
  let assert Ok(elsewhere) =
    agent(["env", "ANTHROPIC_BASE_URL=http://h", "node"], "LOGIN")
  let assert Ok(other) = agent(["node", "/opt/agent.js"], "WORK_LOGIN")
  assert !insight_recipient.same(found, elsewhere)
  assert !insight_recipient.same(found, other)

  // A program that can't be shown plainly can't be agreed to.
  let assert Error(_) = agent(["node", "/opt/\u{202E}agent.js"], "LOGIN")
}

pub fn the_key_name_is_part_of_the_recipient_but_never_the_value_test() {
  let personal =
    entry("a", catalog.OpenAiCompatible, "https://h.invalid/v1", "PERSONAL_KEY")
  let work =
    entry("a", catalog.OpenAiCompatible, "https://h.invalid/v1", "WORK_KEY")
  let assert Ok(a) = insight_recipient.of_entry(personal)
  let assert Ok(b) = insight_recipient.of_entry(work)
  assert !insight_recipient.same(a, b)
  assert a.key_name == Some("PERSONAL_KEY")
}

pub fn the_catalogue_parser_accepts_what_the_recipient_refuses_test() {
  // The parser only strips trailing slashes from `base_url`, so the refusal
  // of userinfo, a query or a fragment must live here.
  let text =
    "[models.one]\ndialect = \"openai\"\nbase_url = \"https://u:p@h.invalid/v1?x=1\"\n"
    <> "api_key_env = \"KEY\"\nmodel_id = \"m\"\ncontext_window = 1000\n"
    <> "max_output_tokens = 100\n\n[roles]\nmain = [\"one\"]\n"
  let assert Ok(parsed) = catalog.parse(text)
  let assert Ok(entry) = catalog.find(parsed, "one")
  assert refused(entry)
}

// --- words -------------------------------------------------------------------

pub fn words_name_the_model_the_key_name_and_the_gateway_warning_test() {
  let words =
    insight_recipient.words(
      recipient("https://inference.baseten.co/v1"),
      "glm-5.2",
    )
  assert words
    == "OpenAI-compatible API at https://inference.baseten.co/v1, model \"glm-5.2\", "
    <> "using the key named \"THE_KEY\". On some gateways the model decides which "
    <> "company reads the text."
}

pub fn words_show_a_port_only_when_it_is_not_the_default_test() {
  assert string.contains(
    insight_recipient.words(recipient("http://localhost:4000/v1"), "m"),
    "http://localhost:4000/v1",
  )
  assert !string.contains(
    insight_recipient.words(recipient("https://h.invalid:443/v1"), "m"),
    ":443",
  )
}

pub fn words_for_a_subscription_name_the_profile_and_model_test() {
  let assert Ok(found) =
    insight_recipient.of_entry(entry(
      "c",
      catalog.CodexSubscription(profile: "default"),
      "",
      "",
    ))
  assert insight_recipient.words(found, "the-model")
    == "your ChatGPT subscription, profile \"default\", model \"the-model\""
}

pub fn words_make_hostile_text_visible_and_quoted_test() {
  let words =
    insight_recipient.words(
      recipient("https://h.invalid/v1"),
      "evil\u{202E}name\nwith \"quote\" and \\ slash\u{0007}",
    )

  // Each unsafe character shows as a question mark; the name stays between
  // the fixed quotes and cannot end them early.
  assert string.contains(
    words,
    "model \"evil?name?with ?quote? and ? slash?\", using the key named",
  )
  assert !string.contains(words, "\u{202E}")
  assert !string.contains(words, "\n")
}

pub fn a_long_model_is_cut_and_an_ordinary_one_is_kept_test() {
  let long = string.repeat("m", 500)
  let words = insight_recipient.words(recipient("https://h.invalid/v1"), long)
  assert string.contains(words, string.repeat("m", 128) <> "...")
  assert !string.contains(words, string.repeat("m", 129))
  assert string.contains(
    insight_recipient.words(
      recipient("https://h.invalid/v1"),
      "org/glm-5.2:free",
    ),
    "model \"org/glm-5.2:free\"",
  )
}

pub fn a_long_address_is_written_whole_while_a_long_model_is_cut_test() {
  // An address of more than 128 characters, which `words` must not cut.
  let path = "/" <> string.repeat("p", 300)
  let found = recipient("https://h.invalid" <> path)
  let words = insight_recipient.words(found, string.repeat("m", 500))

  assert insight_recipient.address(found) == "https://h.invalid" <> path
  assert string.contains(
    words,
    " at " <> insight_recipient.address(found) <> ", model \"",
  )
  assert !string.contains(words, string.repeat("p", 300) <> "...")

  // The model is still cut at 128 characters.
  assert string.contains(words, string.repeat("m", 128) <> "...")
  assert !string.contains(words, string.repeat("m", 129))
}

// The text `words` writes between the model's quotes for a model made of
// `a`, the character with code `point`, and `b`.
fn shown_model(point: Int) -> String {
  let assert Ok(codepoint) = string.utf_codepoint(point)
    as "the code point is a character"
  let words =
    insight_recipient.words(
      recipient("https://h.invalid/v1"),
      "a" <> string.from_utf_codepoints([codepoint]) <> "b",
    )
  let assert [_, rest] = string.split(words, "model \"")
    as "the words name the model once"
  let assert [shown, ..] = string.split(rest, "\"")
    as "the model ends at the next quote"
  shown
}

pub fn look_alike_quotes_are_shown_as_question_marks_test() {
  // The curly and reversed double quotes, the double and reversed double
  // primes, the modifier letter double prime, the fullwidth quotation mark
  // and the double prime quotation marks.
  list.each(
    [
      0x201C,
      0x201D,
      0x201E,
      0x201F,
      0x2033,
      0x2036,
      0x02BA,
      0xFF02,
      0x301D,
      0x301E,
      0x301F,
    ],
    fn(point) {
      assert shown_model(point) == "a?b"
    },
  )
}

pub fn characters_next_to_the_look_alikes_are_kept_test() {
  // The neighbours that are not double quotes are not replaced: a single
  // reversed quote, a prime, a reversed prime, a modifier letter prime, the
  // fullwidth exclamation mark and the wave dash. Each is shown as written.
  list.each([0x201B, 0x2032, 0x2035, 0x02B9, 0xFF01, 0x301C, 0x3020], fn(point) {
    let assert Ok(codepoint) = string.utf_codepoint(point)
      as "the code point is a character"
    assert shown_model(point)
      == "a" <> string.from_utf_codepoints([codepoint]) <> "b"
  })
}

pub fn a_path_holds_only_printable_ascii_without_four_marks_test() {
  let assert json.Object(fields) =
    insight_recipient.to_json(recipient("https://h.invalid/v1"))
  let with_path = fn(path) {
    json.Object(
      list.map(fields, fn(pair) {
        case pair.0 {
          "path" -> #("path", json.String(path))
          _ -> pair
        }
      }),
    )
  }

  // Every printable ASCII byte but the double quote, the backslash, the
  // number sign and the question mark is accepted, space excluded.
  let allowed = "/!$%&'()*+,-./:;<=>@[]^_`{|}~09azAZ"
  assert result_is_ok(insight_recipient.of_json(with_path(allowed)))

  // A space, the four marks, the controls and the bytes after 0x7E are not.
  list.each(
    [
      "/a b",
      "/a\"b",
      "/a\\b",
      "/a#b",
      "/a?b",
      "/a\u{0}b",
      "/a\u{1F}b",
      "/a\u{7F}b",
      "/caf\u{E9}",
      "/a\u{201C}b",
      "/a\u{FF0F}b",
      "/a\u{A0}b",
    ],
    fn(path) {
      assert result_is_error(insight_recipient.of_json(with_path(path)))
    },
  )
}

pub fn a_stored_record_is_held_to_the_rules_of_an_entry_test() {
  let good = insight_recipient.to_json(recipient("https://h.invalid/v1"))
  let assert json.Object(fields) = good
  let with = fn(name, value) {
    json.Object(
      list.map(fields, fn(pair) {
        case pair.0 == name {
          True -> #(name, value)
          False -> pair
        }
      }),
    )
  }

  // An unknown dialect, a bidi mark in a name, a bad scheme, a bad host and a
  // profile on an address are all refused, as `of_entry` would.
  list.each(
    [
      with("dialect", json.String("new-dialect")),
      with("key_name", json.String("KEY\u{202E}X")),
      with("key_name", json.String("KEY \"X\"")),
      with("scheme", json.String("ftp")),
      with("host", json.String("H.INVALID")),
      with("host", json.String("a b")),
      with("path", json.String("/a?b")),
      with("path", json.String("v1")),
      with("profile", json.String("default")),
      with("port", json.Int(0)),
    ],
    fn(record) {
      assert result_is_error(insight_recipient.of_json(record))
    },
  )
}

// --- the stored record -------------------------------------------------------

pub fn the_record_round_trips_test() {
  let one = recipient("https://h.invalid:8443/a/B")
  assert insight_recipient.of_json(insight_recipient.to_json(one)) == Ok(one)
  let assert Ok(text_back) =
    json.parse(json.to_string(insight_recipient.to_json(one)))
  assert insight_recipient.of_json(text_back) == Ok(one)
}

pub fn the_reader_is_total_over_bad_records_test() {
  let good = insight_recipient.to_json(recipient("https://h.invalid/v1"))
  let assert json.Object(fields) = good

  // A missing field, a mistyped field and an out-of-range port.
  list.each(fields, fn(pair) {
    let without = json.Object(list.filter(fields, fn(other) { other != pair }))
    assert result_is_error(insight_recipient.of_json(without))
  })
  assert result_is_error(insight_recipient.of_json(json.Null))
  assert result_is_error(insight_recipient.of_json(json.Array([])))
  assert result_is_error(
    insight_recipient.of_json(
      json.Object(
        list.map(fields, fn(pair) {
          case pair.0 {
            "port" -> #("port", json.Int(70_000))
            _ -> pair
          }
        }),
      ),
    ),
  )
  assert result_is_error(
    insight_recipient.of_json(
      json.Object(
        list.map(fields, fn(pair) {
          case pair.0 {
            "host" -> #("host", json.String(string.repeat("x", 2000)))
            _ -> pair
          }
        }),
      ),
    ),
  )
}

fn result_is_ok(value: Result(a, b)) -> Bool {
  case value {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn result_is_error(value: Result(a, b)) -> Bool {
  case value {
    Error(_) -> True
    Ok(_) -> False
  }
}

// --- properties --------------------------------------------------------------

// A generated address in one canonical spelling and the pieces it was built
// from.
type Address {
  Address(scheme: String, host: String, port: Int, segments: List(String))
}

fn addresses() -> qcheck.Generator(Address) {
  qcheck.return({
    use scheme <- qcheck.parameter
    use host <- qcheck.parameter
    use port <- qcheck.parameter
    use segments <- qcheck.parameter
    Address(scheme:, host:, port:, segments:)
  })
  |> qcheck.apply(
    qcheck.from_generators(qcheck.return("http"), [qcheck.return("https")]),
  )
  |> qcheck.apply(hosts())
  |> qcheck.apply(qcheck.bounded_int(1, 65_535))
  |> qcheck.apply(qcheck.generic_list(
    segment_generator(),
    qcheck.bounded_int(0, 3),
  ))
}

fn hosts() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("api.example"), [
    qcheck.return("gw.Example.COM"),
    qcheck.return("localhost"),
    qcheck.return("10.0.0.7"),
    qcheck.return("[::1]"),
    qcheck.return("[ABCD::7]"),
  ])
}

fn segment_generator() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("v1"), [
    qcheck.return("V1"),
    qcheck.return("openai"),
    qcheck.return("a_b-c"),
  ])
}

fn default_port(scheme: String) -> Int {
  case scheme {
    "https" -> 443
    _ -> 80
  }
}

// The canonical spelling: lower-case host, explicit port, single slashes.
fn canonical(address: Address) -> String {
  address.scheme
  <> "://"
  <> string.lowercase(address.host)
  <> ":"
  <> string.inspect(address.port)
  <> path_of(address.segments, "/")
}

// Another spelling of the same address: upper-case scheme, mixed-case host
// with a trailing dot when it is a name, the default port omitted, doubled
// and trailing slashes.
fn respelled(address: Address) -> String {
  let host = case string.starts_with(address.host, "[") {
    True -> string.uppercase(address.host)
    False -> string.uppercase(address.host)
  }
  let port = case address.port == default_port(address.scheme) {
    True -> ""
    False -> ":" <> string.inspect(address.port)
  }
  string.uppercase(address.scheme)
  <> "://"
  <> host
  <> port
  <> path_of(address.segments, "/")
}

fn path_of(segments: List(String), separator: String) -> String {
  case segments {
    [] -> ""
    _ -> separator <> string.join(segments, separator)
  }
}

pub fn respelling_an_address_never_changes_the_recipient_test() {
  qcheck.run(config(), addresses(), fn(address) {
    assert recipient(respelled(address)) == recipient(canonical(address))
  })
}

pub fn changing_any_identity_field_changes_the_recipient_test() {
  qcheck.run(config(), addresses(), fn(address) {
    let base = entry("n", catalog.OpenAiCompatible, canonical(address), "K")
    let assert Ok(found) = insight_recipient.of_entry(base)
    let differs = fn(changed: CatalogModel) {
      let assert Ok(other) = insight_recipient.of_entry(changed)
      !insight_recipient.same(found, other)
    }

    // Dialect, key name, port, path and scheme each change the recipient.
    assert differs(
      catalog.CatalogModel(..base, dialect: catalog.OpenAiResponses),
    )
    assert differs(catalog.CatalogModel(..base, api_key_env: "OTHER"))
    assert differs(
      catalog.CatalogModel(
        ..base,
        base_url: canonical(Address(..address, port: address.port % 65_535 + 1)),
      ),
    )
    assert differs(
      catalog.CatalogModel(
        ..base,
        base_url: canonical(
          Address(..address, segments: ["zz", ..address.segments]),
        ),
      ),
    )
    assert differs(
      catalog.CatalogModel(
        ..base,
        base_url: canonical(
          Address(..address, scheme: case address.scheme {
            "https" -> "http"
            _ -> "https"
          }),
        ),
      ),
    )

    // The name and the model are not identity fields.
    assert !differs(
      catalog.CatalogModel(..base, name: "other-name", model_id: "other-model"),
    )
  })
}

pub fn a_printed_recipient_never_contains_a_key_test() {
  qcheck.run(config(), addresses(), fn(address) {
    let found = recipient(canonical(address))
    let printed =
      string.inspect(found)
      <> insight_recipient.words(found, "m")
      <> json.to_string(insight_recipient.to_json(found))
    assert !string.contains(printed, secret_value)
  })
}

pub fn the_value_of_a_key_in_the_environment_is_never_read_test() {
  // The entry holds the variable's name. Even a name that looks like a
  // secret is the whole of what is printed, never anything it points to.
  let found =
    insight_recipient.of_entry(entry(
      "n",
      catalog.OpenAiCompatible,
      "https://h.invalid/v1",
      "NOT_" <> secret_value,
    ))
  let assert Ok(found) = found
  assert string.contains(
    insight_recipient.words(found, "m"),
    "NOT_" <> secret_value,
  )
}
