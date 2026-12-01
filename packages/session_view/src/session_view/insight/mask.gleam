//// Masking of secret-shaped strings, email addresses and private host names.
////
//// Text that insights sends to a summarizing model has already left the
//// session's own trust boundary, so known-sensitive shapes are replaced
//// before any prompt is built. Masking lowers the exposure and does not
//// remove it: private code, security work and a secret of an unknown shape
//// still pass through. The prompt builders and the renderer both call this
//// module, and masking runs before clipping, so a clip can never cut a secret
//// in two and leave half of it readable.
////
//// ## Flow
////
//// `text` → `without_keys` → `secrets` → `addresses`
////
//// 1. `without_keys` replaces a whole PEM private-key block.
//// 2. `secrets` splits the text into credential-alphabet tokens and gaps and
////    masks tokens that look like credentials, or that follow a credential
////    word such as `password=`.
//// 3. `addresses` masks email addresses, private IPv4 addresses and private
////    host names in a second pass over address-shaped tokens.
////
//// The module is pure and portable. It is a conservative copy of the idea in
//// `telemetry/field.scrub_text`, which is not portable and does not mask
//// emails or hosts. A long run of letters with no digit is not a secret here,
//// because identifiers in code are common and masking them would erase the
//// facts the pipeline exists to keep. A 40-character hexadecimal token is a
//// git commit and is kept for the same reason.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// What to mask beyond the built-in shapes.
pub type Policy {
  Policy(
    /// Private host labels to mask, such as the names of the owner's machines.
    /// A token is masked when any dot-separated label equals one of these,
    /// ignoring case. The names belong to configuration and not to the source.
    hosts: List(String),
    /// A home directory path that is replaced by `~`.
    home: Option(String),
  )
}

/// A policy that masks only the built-in shapes.
pub const default = Policy(hosts: [], home: None)

/// The replacement for a secret-shaped string.
pub const secret_marker = "[secret]"

/// The replacement for an email address.
pub const email_marker = "[email]"

/// The replacement for a private host name or address.
pub const host_marker = "[host]"

/// The shortest token that is read as credential material when it is a run of
/// credential characters with digits in it.
const credential_run = 32

// Vendor prefixes that identify a credential, matched at the start of a token.
const credential_prefixes = [
  "sk-", "sk_", "pk_", "rk_", "ghp_", "gho_", "ghs_", "ghu_", "ghr_",
  "github_pat_", "glpat-", "xoxb-", "xoxp-", "xoxa-", "xapp-", "AKIA", "ASIA",
  "AIza", "ya29",
]

// Words that name a credential. The token after one of them is the value.
const credential_words = [
  "api_key", "api-key", "apikey", "secret", "token", "password", "passwd",
  "passphrase",
]

/// Masks every sensitive shape in `text`.
///
/// ## Examples
///
/// ```gleam
/// assert mask.text(mask.default, "key sk-abcdefghijklmnopqrstuvwx ok")
///   == "key [secret] ok"
/// ```
///
/// ```gleam
/// assert mask.text(mask.default, "mail a.b@example.com now")
///   == "mail [email] now"
/// ```
pub fn text(policy: Policy, text: String) -> String {
  text
  |> at_home(policy.home)
  |> without_keys
  |> secrets
  |> addresses(policy.hosts)
}

/// Replaces the home directory with `~`.
fn at_home(text: String, home: Option(String)) -> String {
  case home {
    Some(path) if path != "" -> string.replace(text, path, "~")
    _ -> text
  }
}

/// Replaces each PEM private-key block, from its `BEGIN` line to its `END`
/// line, or to the end of the text when the block is cut off.
///
/// ## Examples
///
/// ```gleam
/// let block = "a -----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY----- b"
/// assert mask.without_keys(block) == "a [secret] b"
/// ```
pub fn without_keys(text: String) -> String {
  case string.split_once(text, "-----BEGIN ") {
    Error(Nil) -> text
    Ok(#(before, after)) ->
      case string.contains(string.slice(after, 0, 40), "PRIVATE KEY-----") {
        False -> before <> "-----BEGIN " <> without_keys(after)
        True -> before <> secret_marker <> without_keys(after_block(after))
      }
  }
}

/// The text after a key block's `END` line, or nothing when it is cut off.
fn after_block(after_begin: String) -> String {
  case string.split_once(after_begin, "-----END ") {
    Error(Nil) -> ""
    Ok(#(_, tail)) ->
      case string.split_once(tail, "-----") {
        Ok(#(_, rest)) -> rest
        Error(Nil) -> ""
      }
  }
}

// What the secret scanner is waiting for after a credential word.
type Seeking {
  Idle
  AwaitingSeparator
  AwaitingValue
}

// A piece of text: a run of credential characters, or one other grapheme.
type Piece {
  Token(String)
  Gap(String)
}

/// Masks credential-shaped tokens and the value that follows a credential
/// word.
///
/// ## Examples
///
/// ```gleam
/// assert mask.secrets("password=hunter2hunter2") == "password=[secret]"
/// ```
///
/// ```gleam
/// let commit = "0123456789abcdef0123456789abcdef01234567"
/// assert mask.secrets(commit) == commit
/// ```
pub fn secrets(text: String) -> String {
  text
  |> string.to_graphemes
  |> pieces([], [])
  |> scan(Idle, [])
  |> string.concat
}

/// Splits graphemes into alternating tokens and one-grapheme gaps.
fn pieces(
  graphemes: List(String),
  current: List(String),
  done: List(Piece),
) -> List(Piece) {
  case graphemes {
    [] -> list.reverse(flush(current, done))
    [grapheme, ..rest] ->
      case token_character(grapheme) {
        True -> pieces(rest, [grapheme, ..current], done)
        False -> pieces(rest, [], [Gap(grapheme), ..flush(current, done)])
      }
  }
}

/// Closes the token being collected.
fn flush(current: List(String), done: List(Piece)) -> List(Piece) {
  case current {
    [] -> done
    _ -> [Token(string.concat(list.reverse(current))), ..done]
  }
}

/// Whether a grapheme is part of a credential token.
fn token_character(grapheme: String) -> Bool {
  // Only a single ASCII codepoint can be part of a token.
  case string.to_utf_codepoints(grapheme) {
    [codepoint] -> {
      let n = string.utf_codepoint_to_int(codepoint)

      { n >= 48 && n <= 57 }
      || { n >= 65 && n <= 90 }
      || { n >= 97 && n <= 122 }
      || n == 95
      || n == 45
      || n == 43
    }
    _ -> False
  }
}

/// Walks the pieces, carrying whether a credential word was just seen.
fn scan(
  pieces: List(Piece),
  seeking: Seeking,
  kept: List(String),
) -> List(String) {
  // A gap passes through and moves the wait for a value. A token is decided on its own.
  case pieces {
    [] -> list.reverse(kept)

    [Gap(grapheme), ..rest] ->
      scan(rest, after_gap(seeking, grapheme), [grapheme, ..kept])

    [Token(word), ..rest] -> {
      let #(shown, next) = read_token(word, seeking)

      scan(rest, next, [shown, ..kept])
    }
  }
}

/// What a gap does to the wait for a credential's value: spaces and quotes
/// pass, a colon or an equals sign opens the value, anything else ends it.
fn after_gap(seeking: Seeking, grapheme: String) -> Seeking {
  case seeking, grapheme {
    Idle, _ -> Idle
    AwaitingSeparator, ":" | AwaitingSeparator, "=" -> AwaitingValue
    AwaitingValue, ":" | AwaitingValue, "=" -> AwaitingValue
    _, " " | _, "\"" | _, "'" | _, "\t" -> seeking
    _, _ -> Idle
  }
}

/// Decides one token: the masked or kept text, and the wait that follows.
fn read_token(word: String, seeking: Seeking) -> #(String, Seeking) {
  // A value is wanted only right after a credential word and its separator.
  let value_wanted = case seeking {
    AwaitingValue -> string.length(word) >= 12
    AwaitingSeparator | Idle -> False
  }

  // A value that was wanted, or a token that looks like a credential, is masked.
  case value_wanted || secret_shaped(word) {
    True -> #(secret_marker, Idle)
    False -> #(word, waiting_after(word))
  }
}

/// A credential word starts a wait for its value. `bearer` takes its value
/// after a space and no separator.
fn waiting_after(word: String) -> Seeking {
  let lower = string.lowercase(word)

  // Bearer takes its value after a space and needs no separator.
  case lower == "bearer" {
    True -> AwaitingValue
    False ->
      case list.any(credential_words, string.contains(lower, _)) {
        True -> AwaitingSeparator
        False -> Idle
      }
  }
}

/// Whether one token looks like credential material.
///
/// ## Examples
///
/// ```gleam
/// assert mask.secret_shaped("ghp_abcdefghijklmnopqrst")
/// ```
///
/// ```gleam
/// assert !mask.secret_shaped("insight_extract_budget_remaining_tokens_left")
/// ```
pub fn secret_shaped(word: String) -> Bool {
  let size = string.length(word)

  // A short token is never credential material.
  case size < 16 {
    True -> False
    False ->
      list.any(credential_prefixes, string.starts_with(word, _))
      || string.starts_with(word, "eyJ")
      || long_credential_run(word, size)
  }
}

/// A long run of credential characters with digits in it, which is not a UUID
/// and not a 40-character git commit.
fn long_credential_run(word: String, size: Int) -> Bool {
  size >= credential_run
  && digits_in(word) >= 2
  && !is_uuid(word)
  && !{ size == 40 && all_hex(word) }
}

/// How many decimal digits a token holds.
fn digits_in(word: String) -> Int {
  string.to_graphemes(word)
  |> list.count(fn(g) { string.contains("0123456789", g) })
}

/// Whether every character is a hexadecimal digit.
fn all_hex(word: String) -> Bool {
  string.to_graphemes(word)
  |> list.all(fn(g) { string.contains("0123456789abcdefABCDEF", g) })
}

/// Whether a token has the 8-4-4-4-12 shape of a UUID.
fn is_uuid(word: String) -> Bool {
  case string.split(word, "-") {
    [a, b, c, d, e] ->
      string.length(a) == 8
      && string.length(b) == 4
      && string.length(c) == 4
      && string.length(d) == 4
      && string.length(e) == 12
      && all_hex(a <> b <> c <> d <> e)
    _ -> False
  }
}

/// Masks email addresses, private IPv4 addresses and private host names.
///
/// ## Examples
///
/// ```gleam
/// assert mask.addresses("ssh 10.1.2.3 now", []) == "ssh [host] now"
/// ```
///
/// ```gleam
/// assert mask.addresses("see @types/node", []) == "see @types/node"
/// ```
pub fn addresses(text: String, hosts: List(String)) -> String {
  text
  |> string.to_graphemes
  |> address_pieces([], [])
  |> list.map(fn(piece) {
    case piece {
      Token(word) -> mask_address(word, hosts)
      Gap(grapheme) -> grapheme
    }
  })
  |> string.concat
}

/// Splits graphemes into address-shaped tokens and one-grapheme gaps.
fn address_pieces(
  graphemes: List(String),
  current: List(String),
  done: List(Piece),
) -> List(Piece) {
  case graphemes {
    [] -> list.reverse(flush(current, done))
    [grapheme, ..rest] ->
      case address_character(grapheme) {
        True -> address_pieces(rest, [grapheme, ..current], done)
        False ->
          address_pieces(rest, [], [Gap(grapheme), ..flush(current, done)])
      }
  }
}

/// Whether a grapheme can be part of an email address or host name.
fn address_character(grapheme: String) -> Bool {
  token_character(grapheme)
  || grapheme == "."
  || grapheme == "@"
  || grapheme == "%"
}

/// Masks one address-shaped token, keeping any trailing dots, which end a
/// sentence and are not part of the name.
fn mask_address(word: String, hosts: List(String)) -> String {
  let name = trim_dots(word)
  let dots = string.drop_start(word, string.length(name))

  // Trailing dots stay outside the marker, because they end a sentence.
  case address_marker(name, hosts) {
    Some(marker) -> marker <> dots
    None -> word
  }
}

/// The marker an address-shaped token earns, if any.
fn address_marker(name: String, hosts: List(String)) -> Option(String) {
  case is_email(name) {
    True -> Some(email_marker)
    False ->
      case is_private_host(name, hosts) {
        True -> Some(host_marker)
        False -> None
      }
  }
}

/// Removes trailing dots.
fn trim_dots(word: String) -> String {
  case string.ends_with(word, ".") {
    True -> trim_dots(string.drop_end(word, 1))
    False -> word
  }
}

/// Whether a token is `local@domain.tld`.
fn is_email(name: String) -> Bool {
  case string.split(name, "@") {
    [local, domain] ->
      local != ""
      && string.contains(domain, ".")
      && !string.starts_with(domain, ".")
    _ -> False
  }
}

/// Private suffixes: tailnet and development-box names, and the names a
/// network reserves for private use.
const private_suffixes = [
  ".ts.net", ".exe.xyz", ".internal", ".local", ".lan", ".home.arpa", ".corp",
]

/// Whether a token is a private IPv4 address, a name under a private suffix, or
/// a label the policy names.
fn is_private_host(name: String, hosts: List(String)) -> Bool {
  let lower = string.lowercase(name)
  let labels = string.split(lower, ".")
  let named = list.map(hosts, string.lowercase)

  private_address(labels)
  || list.any(private_suffixes, string.ends_with(lower, _))
  || list.any(labels, list.contains(named, _))
}

/// Whether four decimal labels are a private or carrier-grade-NAT address.
fn private_address(labels: List(String)) -> Bool {
  case list.try_map(labels, int.parse) {
    Ok([a, b, c, d]) ->
      list.all([a, b, c, d], fn(n) { n >= 0 && n <= 255 })
      && {
        a == 10
        || { a == 172 && b >= 16 && b <= 31 }
        || { a == 192 && b == 168 }
        || { a == 100 && b >= 64 && b <= 127 }
      }
    _ -> False
  }
}
