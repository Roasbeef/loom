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
////    Once a credential's value starts, all of it is masked to its own end
////    (see `secrets`), whatever its length or punctuation. The userinfo of a
////    URL is masked before the email rule runs.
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
      case string.contains(string.slice(after, 0, 60), "PRIVATE KEY") {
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

// A piece of text: a run of credential characters, or one other grapheme.
type Piece {
  Token(String)
  Gap(String)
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

// What a word that names a credential is, which decides how its value ends and
// whether a number alone can be a value.
type Kind {
  // A password: any value is masked, a number included.
  Password

  // A token: a number alone, as in `max_tokens=4096`, is not a credential.
  TokenWord

  // A header whose whole value is credential material, whatever its scheme.
  Header

  // Any other credential word, such as a secret or an API key.
  Other

  // The scheme word `Bearer`, whose value follows a space.
  Bearer
}

// How a value is quoted, and so how it ends.
type Quoting {
  // One or more backslashes and a quote, in text that is itself JSON-escaped,
  // however deeply. It ends at the same backslashes and quote.
  EscapedQuote(String)

  // A plain quote character. It ends at the same character, unescaped.
  PlainQuote(String)

  // No quote. It ends at white space or a shell separator.
  Unquoted
}

/// Masks credential-shaped tokens, and every value that follows a credential
/// word, to the end of that value.
///
/// A value starts after a credential word and its separator: `password=`,
/// `"token": "`, `--password `, `Bearer `. Once it has started, all of it is
/// masked, whatever its length or punctuation. A quoted value ends at its own
/// closing quote, escaped when the opening quote was. An unquoted value ends at
/// white space, at the end of the line, or at `;`, `&&`, `||` or `|`. A header
/// such as `Authorization` or `Cookie` is masked to the end of its line, or to
/// the quote that closes it. The userinfo of a URL is masked first. A number
/// alone after a `token` word is kept, so `max_tokens=4096` survives, and a
/// number after a password word is masked.
///
/// ## Examples
///
/// ```gleam
/// assert mask.secrets("password=hunter2hunter2") == "password=[secret]"
/// ```
///
/// ```gleam
/// assert mask.secrets("max_tokens=4096") == "max_tokens=4096"
/// ```
///
/// ```gleam
/// let commit = "0123456789abcdef0123456789abcdef01234567"
/// assert mask.secrets(commit) == commit
/// ```
pub fn secrets(text: String) -> String {
  text
  |> userinfo
  |> string.to_graphemes
  |> scan([])
  |> string.concat
}

/// Masks the user and password of a URL, between `://` and `@`. The username
/// may be empty.
///
/// ## Examples
///
/// ```gleam
/// assert mask.userinfo("git clone https://bob:pw@host.io/r") == "git clone https://[secret]@host.io/r"
/// ```
pub fn userinfo(text: String) -> String {
  // A URL with no `://` has no userinfo.
  case string.split_once(text, "://") {
    Error(Nil) -> text
    Ok(#(before, after)) -> {
      let graphemes = string.to_graphemes(after)
      let head = list.take_while(graphemes, fn(g) { !userinfo_stop(g) })
      let tail = list.drop(graphemes, list.length(head))

      // Everything before the last `@` of the head is userinfo when it holds a
      // colon. A password can hold `/`, `?` and `#`, so those do not end it. A
      // URL with no `user:password@` is left alone.
      case before_last_at(head, [], []) {
        Ok(#(info, rest)) ->
          case list.contains(info, ":") {
            True ->
              before
              <> "://"
              <> secret_marker
              <> "@"
              <> userinfo(string.concat(list.append(rest, tail)))
            False -> before <> "://" <> userinfo(after)
          }
        Error(Nil) -> before <> "://" <> userinfo(after)
      }
    }
  }
}

/// Splits a head at its last `@`, into what stands before it and what follows.
fn before_last_at(
  chars: List(String),
  current: List(String),
  found: List(#(List(String), List(String))),
) -> Result(#(List(String), List(String)), Nil) {
  case chars {
    [] ->
      case found {
        [last, ..] -> Ok(last)
        [] -> Error(Nil)
      }
    ["@", ..rest] ->
      before_last_at(rest, ["@", ..current], [
        #(list.reverse(current), rest),
        ..found
      ])
    [first, ..rest] -> before_last_at(rest, [first, ..current], found)
  }
}

/// A grapheme that ends the part of a URL where userinfo could be.
fn userinfo_stop(grapheme: String) -> Bool {
  list.contains(["\"", "'", " ", "\n", "\t", "\\", "<"], grapheme)
}

/// Walks the graphemes, copying them and masking credential values. `out` holds
/// what has been emitted, newest first.
fn scan(chars: List(String), out: List(String)) -> List(String) {
  case chars {
    [] -> list.reverse(out)
    [first, ..rest] ->
      case token_character(first) {
        False -> scan(rest, [first, ..out])
        True -> {
          let #(word, after) = take_token(chars, [])
          let #(shown, remaining) = read_word(word, after)

          scan(remaining, [shown, ..out])
        }
      }
  }
}

/// Takes the run of token characters at the head of the list.
fn take_token(
  chars: List(String),
  taken: List(String),
) -> #(String, List(String)) {
  case chars {
    [first, ..rest] ->
      case token_character(first) {
        True -> take_token(rest, [first, ..taken])
        False -> #(string.concat(list.reverse(taken)), chars)
      }
    [] -> #(string.concat(list.reverse(taken)), [])
  }
}

/// Decides one word: a credential word takes its value with it, any other word
/// is masked only if it is credential-shaped by itself.
fn read_word(word: String, after: List(String)) -> #(String, List(String)) {
  let lower = string.lowercase(word)

  // A credential word takes its value with it. Any other word is judged alone.
  case kind_of(lower), flag_word(lower) {
    Some(kind), is_flag -> masked_value(word, kind, after, is_flag)
    None, True -> masked_value(word, Other, after, True)
    None, False ->
      case secret_shaped(word) {
        True -> #(secret_marker, after)
        False -> #(word, after)
      }
  }
}

/// Whether a word is a flag that is followed by a credential: `-u` and
/// `--user` take `user:password`.
fn flag_word(lower: String) -> Bool {
  lower == "-u"
  || lower == "--user"
  || { string.starts_with(lower, "--") && kind_of(lower) != None }
}

/// What a word that names a credential is, or nothing.
fn kind_of(lower: String) -> Option(Kind) {
  let has = fn(part) { string.contains(lower, part) }

  // The scheme word `Bearer` is its own kind, and every other word is read by what it contains.
  case lower == "bearer" {
    True -> Some(Bearer)
    False -> kind_by_contents(has)
  }
}

/// The kind a credential word has, from the parts it contains.
fn kind_by_contents(has: fn(String) -> Bool) -> Option(Kind) {
  case
    has("authorization") || has("cookie"),
    has("password") || has("passwd") || has("passphrase"),
    has("secret")
    || has("api_key")
    || has("api-key")
    || has("apikey")
    || has("private_key")
    || has("access_key")
    || has("credential"),
    has("token")
  {
    True, _, _, _ -> Some(Header)
    _, True, _, _ -> Some(Password)
    _, _, True, _ -> Some(Other)
    _, _, _, True -> Some(TokenWord)
    _, _, _, _ -> None
  }
}

/// Finds the value that follows a credential word and masks it. When there is
/// no value, the word is left as it is.
fn masked_value(
  word: String,
  kind: Kind,
  after: List(String),
  flag: Bool,
) -> #(String, List(String)) {
  // No separator, or no value after it, leaves the word as it was.
  case opening(kind, after, flag) {
    Error(Nil) -> #(word, after)
    Ok(#(gap, quoting, rest)) -> {
      let #(value, closing, remaining) = read_value(quoting, kind, rest)
      let is_number =
        value != "" && string.to_graphemes(value) |> list.all(digit)

      // A number alone after a token word is not a credential. An empty value
      // has nothing to mask.
      case value == "" || { is_number && kind == TokenWord } {
        True -> #(word, after)
        False -> #(
          word <> gap <> quote_text(quoting) <> secret_marker <> closing,
          remaining,
        )
      }
    }
  }
}

/// Whether a grapheme is a decimal digit.
fn digit(grapheme: String) -> Bool {
  string.contains("0123456789", grapheme) && grapheme != ""
}

/// The opening quote of a value, as written.
fn quote_text(quoting: Quoting) -> String {
  case quoting {
    EscapedQuote(opening) -> opening
    PlainQuote(q) -> q
    Unquoted -> ""
  }
}

/// The separator between a credential word and its value, how the value is
/// quoted, and what follows. A flag takes a space or `=`. `Bearer` takes a
/// space. Anything else takes `:` or `=`, after the closing quote of a JSON key
/// and any spaces, and `:` also takes spaces after it.
fn opening(
  kind: Kind,
  after: List(String),
  flag: Bool,
) -> Result(#(String, Quoting, List(String)), Nil) {
  let #(skipped, rest) = skip_while(after, key_tail)

  // Each kind of word has its own way of opening a value.
  case kind, flag, rest {
    Bearer, _, _ -> bare_after(skip_spaces(after))
    _, True, ["=", ..more] -> quoted_after("=", more)
    _, True, _ -> quoted_after_spaces(after)
    _, False, [":", ..more] -> {
      let #(spaces, more) = skip_while(more, space)

      quoted_after(string.concat(skipped) <> ":" <> string.concat(spaces), more)
    }
    _, False, ["=", ..more] -> quoted_after(string.concat(skipped) <> "=", more)
    _, False, _ -> Error(Nil)
  }
}

/// What may stand between a key and its separator: the key's closing quote,
/// escaped or not, and spaces.
fn key_tail(grapheme: String) -> Bool {
  grapheme == "\"" || grapheme == "'" || grapheme == "\\" || space(grapheme)
}

/// Whether a grapheme is a space or a tab.
fn space(grapheme: String) -> Bool {
  grapheme == " " || grapheme == "\t"
}

/// Splits off the leading graphemes that satisfy `keep`.
fn skip_while(
  chars: List(String),
  keep: fn(String) -> Bool,
) -> #(List(String), List(String)) {
  let skipped = list.take_while(chars, keep)

  #(skipped, list.drop(chars, list.length(skipped)))
}

/// Drops leading spaces and tabs.
fn skip_spaces(chars: List(String)) -> #(String, List(String)) {
  let #(spaces, rest) = skip_while(chars, space)

  #(string.concat(spaces), rest)
}

/// A value that follows spaces only, as `Bearer` and a flag take it.
fn bare_after(
  spaced: #(String, List(String)),
) -> Result(#(String, Quoting, List(String)), Nil) {
  case spaced {
    #("", _) -> Error(Nil)
    #(gap, rest) -> quoted_after(gap, rest)
  }
}

/// A flag's value after at least one space.
fn quoted_after_spaces(
  after: List(String),
) -> Result(#(String, Quoting, List(String)), Nil) {
  bare_after(skip_spaces(after))
}

/// Reads how the value that starts here is quoted.
fn quoted_after(
  gap: String,
  rest: List(String),
) -> Result(#(String, Quoting, List(String)), Nil) {
  let slashes = list.take_while(rest, fn(g) { g == "\\" })
  let after_slashes = list.drop(rest, list.length(slashes))

  // A value is escaped-quoted, plain-quoted, or unquoted.
  case slashes, after_slashes {
    [_, ..], ["\"", ..more] ->
      Ok(#(gap, EscapedQuote(string.concat(slashes) <> "\""), more))
    _, _ -> plain_quoted_after(gap, rest)
  }
}

/// A value that starts with a plain quote, or with none.
fn plain_quoted_after(
  gap: String,
  rest: List(String),
) -> Result(#(String, Quoting, List(String)), Nil) {
  case rest {
    ["\"", ..more] -> Ok(#(gap, PlainQuote("\""), more))
    ["'", ..more] -> Ok(#(gap, PlainQuote("'"), more))
    _ -> Ok(#(gap, Unquoted, rest))
  }
}

/// Reads a value to its end. Returns the value, the closing quote as written,
/// and the rest of the text.
fn read_value(
  quoting: Quoting,
  kind: Kind,
  rest: List(String),
) -> #(String, String, List(String)) {
  // Each quoting has its own end.
  case quoting {
    EscapedQuote(opening) ->
      until_escaped_quote(string.to_graphemes(opening), rest, [])
    PlainQuote(q) -> until_quote(q, rest, [])
    Unquoted -> {
      let #(taken, remaining) = bare_value(kind, rest, [])

      #(taken, "", remaining)
    }
  }
}

/// A value inside escaped quotes, to the next occurrence of the same
/// backslashes and quote. A text with no closing quote is masked to its end.
fn until_escaped_quote(
  closing: List(String),
  chars: List(String),
  taken: List(String),
) -> #(String, String, List(String)) {
  case chars {
    [] -> #(string.concat(list.reverse(taken)), "", [])
    [first, ..rest] ->
      case starts_with(chars, closing) {
        True -> #(
          string.concat(list.reverse(taken)),
          string.concat(closing),
          list.drop(chars, list.length(closing)),
        )
        False -> until_escaped_quote(closing, rest, [first, ..taken])
      }
  }
}

/// Whether `chars` begins with all of `prefix`.
fn starts_with(chars: List(String), prefix: List(String)) -> Bool {
  case chars, prefix {
    _, [] -> True
    [c, ..more], [p, ..rest] -> c == p && starts_with(more, rest)
    [], _ -> False
  }
}

/// A value inside plain quotes, to the same quote unescaped. A backslash takes
/// the grapheme after it, so an escaped quote does not end the value.
fn until_quote(
  quote: String,
  chars: List(String),
  taken: List(String),
) -> #(String, String, List(String)) {
  case chars {
    [] -> #(string.concat(list.reverse(taken)), "", [])
    ["\\", escaped, ..rest] ->
      until_quote(quote, rest, [escaped, "\\", ..taken])
    [first, ..rest] if first == quote -> #(
      string.concat(list.reverse(taken)),
      quote,
      rest,
    )
    [first, ..rest] -> until_quote(quote, rest, [first, ..taken])
  }
}

/// An unquoted value. It ends at white space or a shell separator, or at a
/// quote or an escaped line break. A header ends only at a quote or the end of
/// its line, because its value holds spaces.
fn bare_value(
  kind: Kind,
  chars: List(String),
  taken: List(String),
) -> #(String, List(String)) {
  case chars {
    [] -> #(string.concat(list.reverse(taken)), [])
    ["\\", next, ..]
      if next == "\"" || next == "'" || next == "n" || next == "r" || next == "t"
    -> #(string.concat(list.reverse(taken)), chars)
    [first, ..rest] ->
      case value_ends(kind, first) {
        True -> #(string.concat(list.reverse(taken)), chars)
        False -> bare_value(kind, rest, [first, ..taken])
      }
  }
}

/// Whether a grapheme ends an unquoted value of this kind.
fn value_ends(kind: Kind, grapheme: String) -> Bool {
  let line_end = string.trim(grapheme) == "" && !space(grapheme)
  let quote = grapheme == "\"" || grapheme == "'" || grapheme == "`"

  // A header holds spaces, so it ends only at its line or a quote.
  case kind {
    Header -> line_end || quote
    Password | TokenWord | Other | Bearer ->
      line_end
      || quote
      || space(grapheme)
      || grapheme == ";"
      || grapheme == "|"
      || grapheme == "&"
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
  && !{ { size == 40 || size == 64 } && all_hex(word) }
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
      && local != "git"
      && string.contains(domain, ".")
      && !string.starts_with(domain, ".")
      && has_name_suffix(domain)
    _ -> False
  }
}

/// Whether the last label of a domain is not a number, so `pkg@1.2.3`, a
/// package at a version, is not an address.
fn has_name_suffix(domain: String) -> Bool {
  case list.last(string.split(domain, ".")) {
    Ok(label) -> int.parse(label) == Error(Nil)
    Error(Nil) -> False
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
