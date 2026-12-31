//// Who a session-insights request would be sent to, as a value that can be
//// compared, stored and shown to the owner.
////
//// ## Flow
////
//// `of_entry` → `same` (against the stored recipient) → `words` (shown when
//// they differ). `to_json` and `of_json` carry the stored record.
////
//// Consent to send a session's text to a model is consent to a recipient
//// (protocol-change/135, section 9, "Consent goes with the recipient"). The
//// recipient is built from the catalogue entry the summarize route
//// resolves, and it names the dialect, the address, the key's name and the
//// Codex profile. It never holds the entry's name, because two entries on
//// one host and path with one key name are one recipient. It never holds the
//// model, because changing the model does not ask again; `words` names the
//// model so the owner sees it, and warns that on some gateways it decides
//// which company reads the text. It never holds a key's value: the entry
//// carries only the name of an environment variable, and nothing here reads
//// the environment.
////
//// # The address is kept as it is sent
////
//// The adapters send `base_url` followed by a fixed suffix, so the recipient
//// keeps the host and the path as written, apart from what changes nothing
//// on the wire: the scheme and host are lower-cased and the port defaults
//// by scheme. A repeated slash and a trailing dot on the host are therefore
//// kept: `/a//b` and `/a/b` are different requests, and `host.` (an absolute
//// name) and `host` (which a search domain may extend) can resolve
//// differently. Asking the owner again is always the safe error. The
//// catalogue itself strips every trailing slash from `base_url`.
////
//// # What stays outside the recipient
////
//// The recipient is what Loom was told, not what the network does: the same
//// key name with another account's value, DNS answers, and an aggregator
//// that picks an upstream by model. Redirects cannot move a request (the
//// transport sets `autoredirect` false), the catalogue refuses per-model
//// headers, and no environment variable overrides a base URL.
////
//// Refusals are fixed words that never repeat the URL, because a URL with
//// userinfo can carry a secret. Every field is checked by one function, so a
//// record read back from the store obeys the rules an entry does.

import client/catalog.{type CatalogModel}
import core/json.{type JsonValue}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// The wire dialects, one constructor each. A new catalogue dialect fails to
/// compile in `of_entry` until it is added here, and a stored dialect that is
/// not one of these is refused rather than shown with a guessed phrase.
pub type Kind {
  /// The Anthropic Messages API.
  Anthropic

  /// An OpenAI-compatible chat-completions API.
  OpenAi

  /// The public OpenAI Responses API with an API key.
  OpenAiResponses

  /// The Gemini `generateContent` API.
  Gemini

  /// The ChatGPT subscription backend.
  CodexSubscription

  /// A Claude agent program on this machine, signed in with its own login.
  ClaudeAgent
}

/// The structured identity of a destination.
///
/// Constructor invariants (`of_entry` and `of_json` enforce them with one
/// function): for a subscription `scheme`, `host` and `path` are empty, `port`
/// is 0, `key_name` is none and `profile` names the account; for a Claude agent
/// `scheme` and `host` are empty, `port` is 0, `profile` is none, `path` is the
/// program with its arguments as a JSON list, and `key_name` names its login;
/// for every other dialect `scheme` is `http` or `https`, `host` is lower-case, `port` is 1 to
/// 65,535, `path` is empty or begins with a slash, and `profile` is none. No
/// field holds a secret, a control character or a bidirectional mark.
pub type Recipient {
  Recipient(
    /// The dialect.
    dialect: Kind,
    /// `http` or `https`, or empty for a subscription entry.
    scheme: String,
    /// The lower-case host, an IPv6 host in brackets, or empty.
    host: String,
    /// The explicit port, or 443 for `https` and 80 for `http`; 0 for none.
    port: Int,
    /// The path as written; its case and slashes are kept. For a Claude agent,
    /// the program and its arguments.
    path: String,
    /// The name of the environment variable holding the key, never its value.
    key_name: Option(String),
    /// The Codex profile, which stands for one account.
    profile: Option(String),
  )
}

/// The longest text any one stored field may hold.
pub const max_field_bytes = 1024

/// The wire name of a dialect, the same text `catalog.dialect_to_string`
/// gives.
///
/// ## Examples
///
/// ```gleam
/// assert insight_recipient.kind_to_string(insight_recipient.OpenAi) == "openai"
/// ```
pub fn kind_to_string(kind: Kind) -> String {
  case kind {
    Anthropic -> "anthropic"
    OpenAi -> "openai"
    OpenAiResponses -> "openai-responses"
    Gemini -> "gemini"
    CodexSubscription -> "codex-subscription"
    ClaudeAgent -> "claude-agent"
  }
}

/// The dialect a stored name stands for, or an error for any other name.
fn kind_of_string(name: String) -> Result(Kind, String) {
  case name {
    "anthropic" -> Ok(Anthropic)
    "openai" -> Ok(OpenAi)
    "openai-responses" -> Ok(OpenAiResponses)
    "gemini" -> Ok(Gemini)
    "codex-subscription" -> Ok(CodexSubscription)
    "claude-agent" -> Ok(ClaudeAgent)
    _ -> Error("the recipient's dialect is not one this version knows")
  }
}

/// The recipient an entry's endpoint stands for, or fixed words saying why it
/// has none: a base URL with userinfo, a query or a fragment, one that is not
/// an http or https address, a host or port that cannot be one, or a key name
/// or profile with characters that could mislead.
///
/// ## Examples
///
/// ```gleam
/// // of_entry(entry with base_url "https://Inference.Baseten.co/v1")
/// //   == Ok(Recipient(OpenAi, "https", "inference.baseten.co", 443,
/// //        "/v1", Some("BASETEN_API_KEY"), None))
/// ```
pub fn of_entry(entry: CatalogModel) -> Result(Recipient, String) {
  // The `case` names every catalogue dialect, so a new one must choose.
  case entry.dialect {
    catalog.CodexSubscription(profile:) ->
      check(Recipient(
        dialect: CodexSubscription,
        scheme: "",
        host: "",
        port: 0,
        path: "",
        key_name: None,
        profile: Some(profile),
      ))
    catalog.Anthropic -> network(Anthropic, entry)
    catalog.OpenAiCompatible -> network(OpenAi, entry)
    catalog.OpenAiResponses -> network(OpenAiResponses, entry)
    catalog.Gemini -> network(Gemini, entry)

    // The program decides where the text goes, and its arguments can name
    // another server, so both are part of what the owner agrees to.
    catalog.ClaudeAgent(command:) ->
      check(Recipient(
        dialect: ClaudeAgent,
        scheme: "",
        host: "",
        port: 0,
        path: json.to_string(json.Array(list.map(command, json.String))),
        key_name: Some(entry.api_key_env),
        profile: None,
      ))
  }
}

/// The recipient of an entry with an address.
fn network(kind: Kind, entry: CatalogModel) -> Result(Recipient, String) {
  use parsed <- result.try(
    uri.parse(entry.base_url)
    |> result.replace_error("the base URL is not a URL"),
  )
  use Nil <- result.try(refuse_extras(parsed))
  use scheme <- result.try(scheme_of(parsed.scheme))
  check(Recipient(
    dialect: kind,
    scheme:,
    host: host_of(parsed.host),
    port: option.lazy_unwrap(parsed.port, fn() { default_port(scheme) }),
    path: parsed.path,
    key_name: case entry.api_key_env {
      "" -> None
      name -> Some(name)
    },
    profile: None,
  ))
}

/// Userinfo, a query and a fragment are refused: the first can hold a
/// secret, and the other two can change what the address means.
fn refuse_extras(parsed: uri.Uri) -> Result(Nil, String) {
  case parsed.userinfo, parsed.query, parsed.fragment {
    Some(_), _, _ -> Error("the base URL carries user information")
    _, Some(_), _ -> Error("the base URL carries a query")
    _, _, Some(_) -> Error("the base URL carries a fragment")
    None, None, None -> Ok(Nil)
  }
}

/// Only http and https are addresses a provider adapter can reach.
fn scheme_of(scheme: Option(String)) -> Result(String, String) {
  case option.map(scheme, string.lowercase) {
    Some("https") -> Ok("https")
    Some("http") -> Ok("http")
    _ -> Error("the base URL is not an http or https address")
  }
}

/// The port a scheme uses when none is written.
fn default_port(scheme: String) -> Int {
  case scheme {
    "https" -> 443
    _ -> 80
  }
}

/// The lower-case host. `uri.parse` hands an IPv6 literal back without its
/// brackets, so a colon in the host marks one, and it is written back in
/// brackets. It is not compressed, so `[::1]` and `[0:0:0:0:0:0:0:1]` differ,
/// which only asks the owner again.
fn host_of(host: Option(String)) -> String {
  let lowered = host |> option.unwrap("") |> string.lowercase

  // A colon marks an IPv6 literal, which is written back in brackets.
  case string.contains(lowered, ":") {
    True -> "[" <> lowered <> "]"
    False -> lowered
  }
}

// --- the one set of rules ------------------------------------------------------

/// Checks every field of a recipient. `of_entry` and `of_json` both end here,
/// so a stored record obeys the rules an entry does.
fn check(recipient: Recipient) -> Result(Recipient, String) {
  // A subscription and an address-bearing dialect have different shapes.
  case recipient.dialect {
    CodexSubscription -> check_subscription(recipient)
    ClaudeAgent -> check_agent(recipient)
    Anthropic | OpenAi | OpenAiResponses | Gemini -> check_network(recipient)
  }
}

/// A subscription names an account and no address.
fn check_subscription(recipient: Recipient) -> Result(Recipient, String) {
  let empty =
    recipient.scheme == ""
    && recipient.host == ""
    && recipient.port == 0
    && recipient.path == ""
    && recipient.key_name == None

  // The profile is the whole identity of a subscription.
  case empty, recipient.profile {
    True, Some(profile) ->
      case portable_profile(profile) {
        True -> Ok(recipient)
        False -> Error("the profile name is not a plain name")
      }
    _, _ -> Error("a subscription recipient names only a profile")
  }
}

/// A Claude agent names a program and a login, and no address. The program is
/// shown to the owner, so it is held to plain printable text of a bounded size.
fn check_agent(recipient: Recipient) -> Result(Recipient, String) {
  let sound =
    recipient.scheme == ""
    && recipient.host == ""
    && recipient.port == 0
    && recipient.profile == None
    && recipient.path != ""
    && string.byte_size(recipient.path) <= max_field_bytes
    && list.all(string.to_utf_codepoints(recipient.path), fn(point) {
      let value = string.utf_codepoint_to_int(point)
      value >= 0x20 && value <= 0x7E
    })
    && option.map(recipient.key_name, key_name_ok) == Some(True)
  use <- bool.guard(
    when: !sound,
    return: Error("the agent's program or login can't be named plainly"),
  )

  Ok(recipient)
}

/// An address-bearing dialect names a scheme, host, port, path and key name.
fn check_network(recipient: Recipient) -> Result(Recipient, String) {
  let sound =
    { recipient.scheme == "http" || recipient.scheme == "https" }
    && host_ok(recipient.host)
    && recipient.port >= 1
    && recipient.port <= 65_535
    && path_ok(recipient.path)
    && recipient.profile == None
  use <- bool.guard(
    when: !sound,
    return: Error("the base URL is not an address that can be a recipient"),
  )

  // A key name, when there is one, is a plain variable name.
  case recipient.key_name {
    None -> Ok(recipient)
    Some(name) ->
      case key_name_ok(name) {
        True -> Ok(recipient)
        False -> Error("the key name is not a plain variable name")
      }
  }
}

/// An IPv6 literal in brackets, or a name or IPv4 address in lower-case ASCII
/// letters, digits, hyphen, underscore and dots. A name outside that set (an
/// internationalized host) is refused rather than guessed at.
fn host_ok(host: String) -> Bool {
  case string.starts_with(host, "[") && string.ends_with(host, "]") {
    True ->
      all_in(
        host |> string.drop_start(1) |> string.drop_end(1),
        "0123456789abcdef:.",
      )
    False ->
      all_in(host, "abcdefghijklmnopqrstuvwxyz0123456789-_.")
      && !string.starts_with(host, ".")
      && !string.contains(host, "..")
  }
}

/// A path is empty or starts with a slash, and holds only the printable ASCII
/// bytes 0x21 to 0x7E other than the double quote, the backslash, the number
/// sign and the question mark. Nothing outside that set can end the path early,
/// be percent-encoded differently by two readers or mislead a reader, so no
/// list of look-alike characters is needed.
fn path_ok(path: String) -> Bool {
  { path == "" || string.starts_with(path, "/") }
  && list.all(string.to_utf_codepoints(path), fn(point) {
    let value = string.utf_codepoint_to_int(point)

    value >= 0x21 && value <= 0x7E && !list.contains([34, 92, 35, 63], value)
  })
}

/// An environment variable's name: ASCII letters, digits, underscore, hyphen
/// and dot, 1 to 256 bytes.
fn key_name_ok(name: String) -> Bool {
  name != ""
  && string.byte_size(name) <= 256
  && all_in(
    name,
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-.",
  )
}

/// A profile name as the catalogue accepts it: 1 to 64 ASCII letters, digits,
/// underscores or hyphens, starting with a letter or digit.
fn portable_profile(profile: String) -> Bool {
  let alphanumeric =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  string.byte_size(profile) <= 64
  && case string.to_graphemes(profile) {
    [first, ..rest] ->
      string.contains(alphanumeric, first)
      && list.all(rest, fn(char) { string.contains(alphanumeric <> "_-", char) })
    [] -> False
  }
}

/// Whether every character of `text` is in `allowed`, and `text` is not empty.
fn all_in(text: String, allowed: String) -> Bool {
  text != ""
  && list.all(string.to_graphemes(text), fn(char) {
    string.contains(allowed, char)
  })
}

/// Whether a character could hide or reorder text on a screen, or pass for the
/// double quote that ends a name in the words: a control character, a line or
/// paragraph separator, a zero-width or bidirectional mark, a byte-order mark,
/// a double quote or a backslash, and the characters that look like a double
/// quote (the curly and reversed double quotes, the double and reversed double
/// primes, the modifier letter double prime, the fullwidth quotation mark and
/// the double prime quotation marks).
fn unsafe(point: UtfCodepoint) -> Bool {
  let value = string.utf_codepoint_to_int(point)
  value < 32
  || { value >= 127 && value <= 159 }
  || { value >= 0x200B && value <= 0x200F }
  || { value >= 0x2028 && value <= 0x202E }
  || { value >= 0x2066 && value <= 0x2069 }
  || value == 0x061C
  || value == 0xFEFF
  || value == 34
  || value == 92
  || { value >= 0x201C && value <= 0x201F }
  || value == 0x2033
  || value == 0x2036
  || value == 0x02BA
  || value == 0xFF02
  || { value >= 0x301D && value <= 0x301F }
}

/// Whether two recipients are the same destination: every field equal. The
/// model is not a field, so it cannot make two recipients differ.
///
/// ## Examples
///
/// ```gleam
/// assert insight_recipient.same(a, a)
/// ```
pub fn same(a: Recipient, b: Recipient) -> Bool {
  a == b
}

// --- words -------------------------------------------------------------------

/// The address as a URL, with the port shown only when it is not the
/// scheme's default. This is the text the adapter's request URL begins with
/// when the entry's `base_url` was written in lower case with no default port.
///
/// ## Examples
///
/// ```gleam
/// // address(r) == "https://inference.baseten.co/v1"
/// ```
pub fn address(recipient: Recipient) -> String {
  // A port is shown only when it is not the scheme's own.
  let port = case recipient.port == default_port(recipient.scheme) {
    True -> ""
    False -> ":" <> int.to_string(recipient.port)
  }

  recipient.scheme <> "://" <> recipient.host <> port <> recipient.path
}

/// The sentence the app shows, naming `model`. Every name sits between
/// double quotes and a double quote cannot occur inside one, so a name cannot
/// pass for another part of the sentence. A model with a control, line,
/// zero-width or bidirectional character, a quote or a backslash has that
/// character shown as a question mark, and one over 128 characters is cut.
/// The model is shown but is not part of the recipient, and for an API
/// endpoint the words warn that on some gateways it decides which company
/// reads the text.
///
/// ## Examples
///
/// ```gleam
/// // words(r, "glm-5.2") == "OpenAI-compatible API at
/// //   https://inference.baseten.co/v1, model \"glm-5.2\", using the key named
/// //   \"BASETEN_API_KEY\". On some gateways the model decides which company
/// //   reads the text."
/// ```
pub fn words(recipient: Recipient, model: String) -> String {
  let named = "model \"" <> shown(model) <> "\""

  // One phrase for each dialect, chosen with no fallback.
  case recipient.dialect {
    CodexSubscription ->
      "your ChatGPT subscription, profile \""
      <> shown(option.unwrap(recipient.profile, ""))
      <> "\", "
      <> named
    ClaudeAgent ->
      "the Claude agent program "
      <> recipient.path
      <> " on this machine, "
      <> named
      <> ", signed in with the login named \""
      <> shown(option.unwrap(recipient.key_name, ""))
      <> "\""
    Anthropic -> api("Anthropic API", recipient, named)
    OpenAi -> api("OpenAI-compatible API", recipient, named)
    OpenAiResponses -> api("OpenAI Responses API", recipient, named)
    Gemini -> api("Gemini API", recipient, named)
  }
}

/// The sentence for an endpoint with an address.
fn api(phrase: String, recipient: Recipient, named: String) -> String {
  // The key is named, never valued.
  let key = case recipient.key_name {
    Some(name) -> "using the key named \"" <> shown(name) <> "\""
    None -> "using no named key"
  }

  // The address is written whole. `check` has already held its host and path
  // to plain ASCII with no quote, so nothing in it needs a question mark, and
  // a cut would hide which address the text goes to.
  phrase
  <> " at "
  <> address(recipient)
  <> ", "
  <> named
  <> ", "
  <> key
  <> ". On some gateways the model decides which company reads the text."
}

/// Text made safe to show between quotes: each unsafe character becomes a
/// question mark and the text is cut at 128 characters.
fn shown(text: String) -> String {
  let points = string.to_utf_codepoints(text)
  let cleaned =
    points
    |> list.take(128)
    |> list.map(fn(point) {
      case unsafe(point) {
        True -> "?"
        False -> string.from_utf_codepoints([point])
      }
    })
    |> string.concat

  // A cut is marked so a reader knows the name goes on.
  case list.length(points) > 128 {
    True -> cleaned <> "..."
    False -> cleaned
  }
}

// --- the record in `control` ---------------------------------------------------

/// The recipient as the JSON object `control.recipient` stores.
///
/// ## Examples
///
/// ```gleam
/// assert insight_recipient.of_json(insight_recipient.to_json(r)) == Ok(r)
/// ```
pub fn to_json(recipient: Recipient) -> JsonValue {
  json.Object([
    #("dialect", json.String(kind_to_string(recipient.dialect))),
    #("scheme", json.String(recipient.scheme)),
    #("host", json.String(recipient.host)),
    #("port", json.Int(recipient.port)),
    #("path", json.String(recipient.path)),
    #("key_name", optional(recipient.key_name)),
    #("profile", optional(recipient.profile)),
  ])
}

/// A string field, or null.
fn optional(value: Option(String)) -> JsonValue {
  case value {
    Some(text) -> json.String(text)
    None -> json.Null
  }
}

/// Reads a stored recipient. Total: a missing or mistyped field, a field over
/// `max_field_bytes`, an unknown dialect, or any value `of_entry` would
/// refuse is a refusal. Extra fields are ignored as the store's other readers
/// ignore them.
///
/// ## Examples
///
/// ```gleam
/// assert insight_recipient.of_json(json.Null) == Error("the recipient is not an object")
/// ```
pub fn of_json(value: JsonValue) -> Result(Recipient, String) {
  // Only an object can be a stored recipient.
  use fields <- result.try(case value {
    json.Object(fields) -> Ok(fields)
    _ -> Error("the recipient is not an object")
  })

  use dialect <- result.try(text_field(fields, "dialect"))
  use kind <- result.try(kind_of_string(dialect))
  use scheme <- result.try(text_field(fields, "scheme"))
  use host <- result.try(text_field(fields, "host"))
  use port <- result.try(port_field(fields))
  use path <- result.try(text_field(fields, "path"))
  use key_name <- result.try(optional_field(fields, "key_name"))
  use profile <- result.try(optional_field(fields, "profile"))
  check(Recipient(
    dialect: kind,
    scheme:,
    host:,
    port:,
    path:,
    key_name:,
    profile:,
  ))
}

/// A required string field within the size bound.
fn text_field(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(String, String) {
  case list.key_find(fields, name) {
    Ok(json.String(text)) -> bounded(text, name)
    _ -> Error("the recipient's " <> name <> " is missing or not text")
  }
}

/// A string or null field.
fn optional_field(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(Option(String), String) {
  case list.key_find(fields, name) {
    Ok(json.Null) -> Ok(None)
    Ok(json.String(text)) -> result.map(bounded(text, name), Some)
    _ -> Error("the recipient's " <> name <> " is missing or not text")
  }
}

/// The port, an integer from 0 to 65,535.
fn port_field(fields: List(#(String, JsonValue))) -> Result(Int, String) {
  case list.key_find(fields, "port") {
    Ok(json.Int(port)) if port >= 0 && port <= 65_535 -> Ok(port)
    _ -> Error("the recipient's port is missing or out of range")
  }
}

/// Refuses text over the field bound.
fn bounded(text: String, name: String) -> Result(String, String) {
  case string.byte_size(text) > max_field_bytes {
    True -> Error("the recipient's " <> name <> " is too long")
    False -> Ok(text)
  }
}
