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
//// # What stays outside the recipient
////
//// The recipient is what Loom was told, not what the network does. Section
//// 12b of the proposal and the tests state each way the real destination can
//// differ with the recipient unchanged: the same key name with another
//// account's value, DNS answers and search domains, and the aggregator that
//// picks an upstream by model. Redirects cannot move a request (the
//// transport sets `autoredirect` false), the catalogue refuses per-model
//// headers, and no environment variable overrides a base URL.
////
//// Refusals are fixed words that never repeat the URL, because a URL with
//// userinfo can carry a secret.

import client/catalog.{type CatalogModel, CodexSubscription}
import core/json.{type JsonValue}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// The structured identity of a destination.
///
/// Constructor invariants: for a subscription dialect `scheme`, `host` and
/// `path` are empty and `port` is 0; for every other dialect `scheme` is
/// `http` or `https`, `host` is lower-case with no trailing dot, `port` is
/// 1 to 65,535 and `path` is empty or begins with one slash and has no empty
/// segment. No field holds a secret.
pub type Recipient {
  Recipient(
    /// `catalog.dialect_to_string` of the entry's dialect.
    dialect: String,
    /// `http` or `https`, or empty for a subscription entry.
    scheme: String,
    /// The lower-case host, an IPv6 host in brackets, or empty.
    host: String,
    /// The explicit port, or 443 for `https` and 80 for `http`; 0 for none.
    port: Int,
    /// The path with repeated slashes collapsed and no trailing slash; its
    /// case is kept.
    path: String,
    /// The name of the environment variable holding the key, never its value.
    key_name: Option(String),
    /// The Codex profile, which stands for one account.
    profile: Option(String),
  )
}

/// The longest text any one field of a decoded recipient may hold.
pub const max_field_bytes = 1024

/// The recipient an entry's endpoint stands for, or fixed words saying why
/// it has none: a base URL with userinfo, a query or a fragment, one that is
/// not an http or https address, or one whose host or port cannot be one.
///
/// ## Examples
///
/// ```gleam
/// // of_entry(entry with base_url "https://Inference.Baseten.co./v1/")
/// //   == Ok(Recipient("openai", "https", "inference.baseten.co", 443,
/// //        "/v1", Some("BASETEN_API_KEY"), None))
/// ```
pub fn of_entry(entry: CatalogModel) -> Result(Recipient, String) {
  let dialect = catalog.dialect_to_string(entry.dialect)

  // A subscription entry has no address to name: Loom fixes its host, and
  // the profile alone says whose account is used.
  case entry.dialect {
    CodexSubscription(profile:) ->
      Ok(Recipient(
        dialect:,
        scheme: "",
        host: "",
        port: 0,
        path: "",
        key_name: None,
        profile: Some(profile),
      ))
    _ -> {
      use address <- result.map(address_of(entry.base_url))
      Recipient(
        dialect:,
        scheme: address.0,
        host: address.1,
        port: address.2,
        path: address.3,
        key_name: key_name_of(entry.api_key_env),
        profile: None,
      )
    }
  }
}

/// An empty variable name is no name.
fn key_name_of(name: String) -> Option(String) {
  case name {
    "" -> None
    other -> Some(other)
  }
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

// --- parsing the address ------------------------------------------------------

/// Scheme, host, port and path of a base URL, normalized.
fn address_of(
  base_url: String,
) -> Result(#(String, String, Int, String), String) {
  use parsed <- result.try(
    uri.parse(base_url)
    |> result.replace_error("the base URL is not a URL"),
  )
  use Nil <- result.try(refuse_extras(parsed))
  use scheme <- result.try(scheme_of(parsed.scheme))
  use host <- result.try(host_of(parsed.host))
  use port <- result.try(port_of(parsed.port, scheme))
  Ok(#(scheme, host, port, path_of(parsed.path)))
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

/// The lower-case host with trailing dots removed. `uri.parse` hands an IPv6
/// literal back without its brackets, so a colon in the host marks one, and
/// it is written back in brackets. It is not compressed, so `[::1]` and
/// `[0:0:0:0:0:0:0:1]` differ, which only asks the owner again.
fn host_of(host: Option(String)) -> Result(String, String) {
  let lowered = host |> option.unwrap("") |> string.lowercase

  // A host with a colon is an IPv6 literal; anything else is a name or IPv4.
  case string.contains(lowered, ":") {
    True -> ipv6(lowered)
    False -> named(strip_dots(lowered))
  }
}

/// An IPv6 literal made only of hexadecimal characters, colons and dots,
/// written in brackets. Zone identifiers and anything else are refused.
fn ipv6(host: String) -> Result(String, String) {
  let clean =
    list.all(string.to_graphemes(host), fn(char) {
      string.contains("0123456789abcdef:.", char)
    })

  // Only a literal made of address characters is written back.
  case clean {
    True -> Ok("[" <> host <> "]")
    False -> Error("the base URL has a host that cannot be named")
  }
}

/// A DNS name or IPv4 address in ASCII letters, digits, hyphen, underscore
/// and dots. A name outside that set (an internationalized host) is refused
/// rather than guessed at.
fn named(host: String) -> Result(String, String) {
  let clean =
    host != ""
    && list.all(string.to_graphemes(host), fn(char) {
      string.contains("abcdefghijklmnopqrstuvwxyz0123456789-_.", char)
    })
  use <- bool.guard(
    when: !clean,
    return: Error("the base URL has a host that cannot be named"),
  )
  Ok(host)
}

/// Removes every trailing dot, so `example.com.` is `example.com`.
fn strip_dots(host: String) -> String {
  case string.ends_with(host, ".") {
    True -> strip_dots(string.drop_end(host, 1))
    False -> host
  }
}

/// The explicit port, or the scheme's default; port 0 and ports over 65,535
/// are refused.
fn port_of(port: Option(Int), scheme: String) -> Result(Int, String) {
  // An explicit port wins; otherwise the scheme's own default applies.
  let chosen = case port, scheme {
    Some(explicit), _ -> explicit
    None, "https" -> 443
    None, _ -> 80
  }

  // A port outside the range of one cannot be connected to.
  case chosen >= 1 && chosen <= 65_535 {
    True -> Ok(chosen)
    False -> Error("the base URL has a port outside 1 to 65535")
  }
}

/// The path with empty segments dropped: repeated and trailing slashes go,
/// case stays.
fn path_of(path: String) -> String {
  let segments =
    string.split(path, "/")
    |> list.filter(fn(segment) { segment != "" })

  // No segment at all is the root, written as no path.
  case segments {
    [] -> ""
    _ -> "/" <> string.join(segments, "/")
  }
}

// --- words -------------------------------------------------------------------

/// The sentence the app shows, from fixed text and the recipient's fields,
/// naming `model`. The model is shown but is not part of the recipient, and
/// for an API endpoint the words warn that on some gateways it decides which
/// company reads the text.
///
/// ## Examples
///
/// ```gleam
/// // words(r, "glm-5.2") == "OpenAI-compatible API at
/// //   https://inference.baseten.co/v1, model glm-5.2, using the key named
/// //   BASETEN_API_KEY. On some gateways the model decides which company
/// //   reads the text."
/// ```
pub fn words(recipient: Recipient, model: String) -> String {
  case recipient.dialect, recipient.profile {
    "codex-subscription", Some(profile) ->
      "your ChatGPT subscription, profile " <> profile <> ", model " <> model
    "codex-subscription", None ->
      "your ChatGPT subscription, no profile named, model " <> model
    dialect, _ ->
      phrase_of(dialect)
      <> " at "
      <> url_of(recipient)
      <> ", model "
      <> model
      <> ", "
      <> key_words(recipient.key_name)
      <> ". On some gateways the model decides which company reads the text."
  }
}

/// The fixed phrase for each dialect; an unknown one reads as such.
fn phrase_of(dialect: String) -> String {
  case dialect {
    "anthropic" -> "Anthropic API"
    "openai" -> "OpenAI-compatible API"
    "openai-responses" -> "OpenAI Responses API"
    "gemini" -> "Gemini API"
    _ -> "an unrecognised service"
  }
}

/// `using the key named NAME`, or that none is named.
fn key_words(name: Option(String)) -> String {
  case name {
    Some(name) -> "using the key named " <> name
    None -> "using no named key"
  }
}

/// The address as a URL, with the port shown only when it is not the
/// scheme's default.
fn url_of(recipient: Recipient) -> String {
  // The port a reader assumes when none is written.
  let default_port = case recipient.scheme {
    "https" -> 443
    _ -> 80
  }

  // Showing only a port that differs keeps the usual address short.
  let port = case recipient.port == default_port {
    True -> ""
    False -> ":" <> int.to_string(recipient.port)
  }

  recipient.scheme <> "://" <> recipient.host <> port <> recipient.path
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
    #("dialect", json.String(recipient.dialect)),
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

/// Reads a stored recipient. Total: a missing or mistyped field, a field
/// over `max_field_bytes` or a port outside 0 to 65,535 is a refusal, and
/// extra fields are ignored as the store's other readers ignore them.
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
  use scheme <- result.try(text_field(fields, "scheme"))
  use host <- result.try(text_field(fields, "host"))
  use port <- result.try(port_field(fields))
  use path <- result.try(text_field(fields, "path"))
  use key_name <- result.try(optional_field(fields, "key_name"))
  use profile <- result.try(optional_field(fields, "profile"))
  Ok(Recipient(dialect:, scheme:, host:, port:, path:, key_name:, profile:))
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
