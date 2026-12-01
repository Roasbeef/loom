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

// Where the scanner is on its line. A key that is the first thing on its line
// is an env-file or config key, and its value runs to white space. Anywhere
// else the text is a shell command or prose, and `;`, `&` and `|` end a value.
type Place {
  // Only indentation, a list dash or `export` has been seen on this line.
  Leading

  // Something else came first.
  Later
}

// The first word of the command being scanned, which decides what `-u` and `-p`
// mean.
type Program {
  Expecting
  Running(String)
}

// What the scanner carries from grapheme to grapheme.
type Ctx {
  Ctx(place: Place, indent: Int, program: Program)
}

// How strongly a word says that a credential follows.
type Class {
  // A password, secret, API key and the like. Any value is masked, a number
  // included, whatever its length.
  Hard

  // A token or auth word. A value that is a number, an identifier or a call is
  // code and is kept, and any other value is masked.
  Soft

  // A header whose whole value is credential material: `Authorization`,
  // `Cookie`.
  Header

  // The scheme word `Bearer`.
  Scheme
}

// Where an unquoted value stops.
type Ends {
  // An env-file or config line: white space only.
  WhiteSpace

  // A shell command: white space, `;`, `&`, `|`, a quote or an escape.
  Shell

  // A header: the end of its line or a quote.
  Line
}

// The state a line starts in.
const line_start = Ctx(Leading, 0, Expecting)

/// The longest stretch of a line searched for a closing quote. A longer one is
/// masked to the limit, which keeps the scan linear.
const quote_search_limit = 8192

// Name parts that make a word a hard credential word wherever they appear.
const hard_parts = [
  "password", "passwd", "passphrase", "secret", "api_key", "api-key", "apikey",
  "access_key", "access-key", "private_key", "private-key", "secret_key",
  "client_secret", "credential", "encryption_key", "signing_key", "auth_key",
  "session_key", "master_key",
]

// Type names that a declaration such as `password: String,` puts where a value
// would stand. The list is short on purpose: any other word is masked.
const type_names = [
  "String", "Int", "Float", "Bool", "Nil", "BitArray", "str", "string", "int",
  "bool", "boolean", "number",
]

/// Masks credential-shaped tokens, and every value that follows a credential
/// word, to the end of that value.
///
/// A hard credential word (password, secret, API key and names that end with
/// one) always opens a value after `=`, `:=`, `:` or `=>`, with or without
/// spaces, whatever the value's length. A soft word (token, auth) opens a value
/// too, but a value that is a number, an identifier or a call is kept, since
/// `max_tokens=4096` and `token = lexer.next()` are code. A quoted value ends at
/// its own closing quote on the same line, escaped when the opening one was. If
/// there is none, the quote belonged to the surrounding text and nothing is
/// masked. An unquoted value ends at white space in an env-file line, and at
/// white space, `;`, `&` or `|` in a shell command. `Authorization` and
/// `Cookie` headers are masked to the end of their line. A YAML key with its
/// value on the next, deeper line, or a `|` or `>` block, is masked. The user
/// and password of a URL are masked first.
///
/// ## Examples
///
/// ```gleam
/// assert mask.secrets("password = \"hunter2\"") == "password = \"[secret]\""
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
  |> scan([], line_start)
  |> string.concat
}

/// Masks the user and password of a URL: what stands between `://` and the last
/// `@` of the authority, which ends at the first `/`, `?` or `#`. An `@` that
/// comes later belongs to the path. The userinfo is masked when it holds a
/// colon or is secret-shaped. A host and port is not userinfo.
///
/// ## Examples
///
/// ```gleam
/// assert mask.userinfo("git clone https://bob:pw@host.io/r") == "git clone https://[secret]@host.io/r"
/// ```
///
/// ```gleam
/// assert mask.userinfo("http://localhost:4873/@scope/pkg") == "http://localhost:4873/@scope/pkg"
/// ```
pub fn userinfo(text: String) -> String {
  text
  |> string.to_graphemes
  |> userinfo_pass([])
  |> string.concat
}

/// One pass over the graphemes. Each authority is read once and scanning goes
/// on after it, so the pass is linear in the text.
fn userinfo_pass(chars: List(String), out: List(String)) -> List(String) {
  // An empty list ends the pass, `://` opens an authority that is read whole,
  // and any other grapheme passes through.
  case chars {
    [] -> list.reverse(out)
    [":", "/", "/", ..rest] -> {
      let authority = list.take_while(rest, fn(g) { !authority_end(g) })
      let after = list.drop(rest, list.length(authority))

      userinfo_pass(after, with_authority(authority, ["/", "/", ":", ..out]))
    }
    [first, ..rest] -> userinfo_pass(rest, [first, ..out])
  }
}

/// The authority, with its userinfo masked when it has some, pushed onto `out`
/// (newest first).
fn with_authority(authority: List(String), out: List(String)) -> List(String) {
  let reversed = list.reverse(authority)
  let host_reversed = list.take_while(reversed, fn(g) { g != "@" })
  let before = list.drop(reversed, list.length(host_reversed))

  // The last `@` splits the userinfo from the host.
  case before {
    ["@", ..info_reversed] ->
      case userinfo_secret(list.reverse(info_reversed)) {
        True -> push([secret_marker, "@", ..list.reverse(host_reversed)], out)
        False -> push(authority, out)
      }
    _ -> push(authority, out)
  }
}

/// Pushes graphemes onto `out`, newest first, keeping their order.
fn push(items: List(String), out: List(String)) -> List(String) {
  list.fold(items, out, fn(acc, item) { [item, ..acc] })
}

/// Whether the userinfo of a URL is credential material: it holds a colon, or
/// is secret-shaped on its own.
fn userinfo_secret(info: List(String)) -> Bool {
  list.contains(info, ":") || secret_shaped(string.concat(info))
}

/// A grapheme that ends the authority of a URL.
fn authority_end(grapheme: String) -> Bool {
  list.contains(["/", "?", "#", "\"", "'", "\\", "<", ">"], grapheme)
  || line_end(grapheme)
  || space(grapheme)
}

/// Whether a grapheme ends a line. `\r\n` is one grapheme.
fn line_end(grapheme: String) -> Bool {
  string.trim(grapheme) == "" && !space(grapheme)
}

/// Whether a grapheme is a space or a tab.
fn space(grapheme: String) -> Bool {
  grapheme == " " || grapheme == "\t"
}

/// Walks the graphemes, copying them and masking credential values. `out` holds
/// what has been emitted, newest first.
fn scan(chars: List(String), out: List(String), ctx: Ctx) -> List(String) {
  case chars {
    [] -> list.reverse(out)
    [first, ..rest] ->
      // A word may take a value with it. Any other grapheme is copied.
      case token_character(first) {
        True -> {
          let #(word, after) = take_token(chars, [])
          let #(shown, remaining) = read_word(word, after, ctx)

          scan(remaining, [shown, ..out], after_word(word, after, ctx))
        }
        False -> scan(rest, [first, ..out], after_glyph(first, ctx))
      }
  }
}

/// What a grapheme that is not part of a word does to the scanner's place.
fn after_glyph(grapheme: String, ctx: Ctx) -> Ctx {
  case line_end(grapheme), space(grapheme), ctx.place {
    True, _, _ -> line_start
    _, True, Leading -> Ctx(Leading, ctx.indent + 1, ctx.program)
    _, True, Later -> ctx
    _, _, _ ->
      case list.contains([";", "&", "|"], grapheme) {
        True -> Ctx(Later, ctx.indent, Expecting)
        False -> Ctx(Later, ctx.indent, ctx.program)
      }
  }
}

/// What a word does to the scanner's place: a list dash and `export` leave a key
/// that follows them first on its line, and the first word of a command names
/// the program.
fn after_word(word: String, after: List(String), ctx: Ctx) -> Ctx {
  case ctx.place, word, after {
    Leading, "-", [" ", ..] -> ctx
    Leading, "export", [" ", ..] -> ctx
    _, _, _ ->
      Ctx(Later, ctx.indent, case ctx.program {
        Expecting -> Running(string.lowercase(word))
        Running(_) -> ctx.program
      })
  }
}

/// Takes the run of token characters at the head of the list.
fn take_token(
  chars: List(String),
  taken: List(String),
) -> #(String, List(String)) {
  case chars {
    [first, ..rest] ->
      // The token ends at the first grapheme that is not a token character.
      case token_character(first) {
        True -> take_token(rest, [first, ..taken])
        False -> #(string.concat(list.reverse(taken)), chars)
      }
    [] -> #(string.concat(list.reverse(taken)), [])
  }
}

/// Decides one word: a flag or a credential word takes its value with it, any
/// other word is masked only if it is credential-shaped by itself.
fn read_word(
  word: String,
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  let lower = string.lowercase(word)

  // A flag has its own rules for what follows it.
  case flag_value(word, lower, after, ctx) {
    Some(done) -> done
    None ->
      case class_of(word, lower) {
        Some(class) -> keyed(word, class, after, ctx)
        None ->
          case secret_shaped(word) {
            True -> #(secret_marker, after)
            False -> #(word, after)
          }
      }
  }
}

/// How a word that names a credential reads, or nothing.
fn class_of(word: String, lower: String) -> Option(Class) {
  let has = fn(part) { string.contains(lower, part) }

  // The first class that fits wins, strongest first.
  case
    lower == "bearer",
    has("authorization") || has("cookie"),
    hard_word(word, lower),
    has("token") || has("auth")
  {
    True, _, _, _ -> Some(Scheme)
    _, True, _, _ -> Some(Header)
    _, _, True, _ -> Some(Hard)
    _, _, _, True -> Some(Soft)
    _, _, _, _ -> None
  }
}

/// Whether a word is a hard credential word: it contains one of the parts,
/// `pwd` (but not the shell's `PWD`), or ends in `_pass`.
fn hard_word(word: String, lower: String) -> Bool {
  list.any(hard_parts, string.contains(lower, _))
  || { string.contains(lower, "pwd") && word != "PWD" }
  || string.ends_with(lower, "_pass")
  || string.ends_with(lower, "-pass")
}

/// A flag that carries a credential: `-u` and `--user` (a `user:password` for
/// curl, wget and httpie, or whatever holds a colon), a `--password`-like flag,
/// and `-pSECRET` for the MySQL clients. A `--no-` flag takes no value.
fn flag_value(
  word: String,
  lower: String,
  after: List(String),
  ctx: Ctx,
) -> Option(#(String, List(String))) {
  case string.starts_with(lower, "-"), string.starts_with(lower, "--no-") {
    False, _ -> None
    True, True -> Some(#(word, after))
    True, False ->
      case lower {
        "-u" | "--user" -> Some(user_value(word, after, ctx))
        _ ->
          case string.starts_with(lower, "--"), class_of(word, lower) {
            True, Some(Scheme) | True, None -> short_flag(lower, after, ctx)
            True, Some(class) -> Some(flag_secret(word, class, after))
            False, _ -> short_flag(lower, after, ctx)
          }
      }
  }
}

/// `-pSECRET`, attached, for the clients that take a password that way.
fn short_flag(
  lower: String,
  after: List(String),
  ctx: Ctx,
) -> Option(#(String, List(String))) {
  let family = ["mysql", "mysqldump", "mariadb", "sshpass"]
  let attached =
    string.starts_with(lower, "-p")
    && !string.starts_with(lower, "--")
    && string.length(lower) > 2

  // A `-p` flag attached to its value is masked only for a client that takes it that way.
  case attached, ctx.program {
    True, Running(program) ->
      case list.contains(family, program) {
        True -> Some(#("-p" <> secret_marker, after))
        False -> None
      }
    _, _ -> None
  }
}

/// The value of `-u` or `--user`.
fn user_value(
  word: String,
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  // Only `curl` and the clients that share its `-u` read a value as `user:password`.
  let curl_like = case ctx.program {
    Running(program) ->
      list.contains(["curl", "wget", "http", "https"], program)
    Expecting -> False
  }

  // A `-u` with no value after it is left as it was.
  case flag_start(after) {
    None -> #(word, after)
    Some(#(gap, rest)) ->
      case take_value(rest, Shell) {
        Some(value) ->
          case curl_like || string.contains(value.text, ":") {
            True -> #(word <> gap <> masked(value), value.remaining)
            False -> #(word, after)
          }
        None -> #(word, after)
      }
  }
}

/// The value of a `--password`-like flag: after `=`, or after spaces.
fn flag_secret(
  word: String,
  class: Class,
  after: List(String),
) -> #(String, List(String)) {
  case flag_start(after) {
    None -> #(word, after)
    Some(#(gap, rest)) ->
      case take_value(rest, Shell) {
        Some(value) ->
          case keeps(class, value) {
            True -> #(word, after)
            False -> #(word <> gap <> masked(value), value.remaining)
          }
        None -> #(word, after)
      }
  }
}

/// Where a flag's value starts: after `=`, or after one or more spaces.
fn flag_start(after: List(String)) -> Option(#(String, List(String))) {
  // A flag's value follows `=` directly or one or more spaces.
  case after {
    ["=", ..rest] -> Some(#("=", rest))
    [first, ..] -> {
      let #(spaces, rest) = skip_while(after, space)

      // Spaces after the flag start the value, and anything else is not a flag value.
      case space(first) {
        True -> Some(#(string.concat(spaces), rest))
        False -> None
      }
    }
    [] -> None
  }
}

/// A value, as read.
type Value {
  Value(
    open: String,
    text: String,
    close: String,
    suffix: String,
    remaining: List(String),
  )
}

/// A value with its text replaced.
fn masked(value: Value) -> String {
  value.open <> secret_marker <> value.close <> value.suffix
}

/// Finds the value that follows a credential word and masks it. When there is
/// no separator or no value, the word is left as it was.
fn keyed(
  word: String,
  class: Class,
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  // A scheme word takes its own rule, and the other classes look for a separator.
  case class {
    Scheme -> bearer(word, after)
    Hard | Soft | Header -> {
      let #(skipped, rest) = skip_while(after, key_tail)

      // Without a separator the word is not a key and stays as it was.
      case separator(rest) {
        None -> #(word, after)
        Some(#(sep, more)) ->
          valued(
            word,
            class,
            string.concat(skipped) <> sep,
            sep,
            more,
            after,
            ctx,
          )
      }
    }
  }
}

/// The scheme word `Bearer`: its value follows a space.
fn bearer(word: String, after: List(String)) -> #(String, List(String)) {
  case flag_start(after) {
    Some(#(gap, rest)) if gap != "=" ->
      case take_value(rest, Shell) {
        Some(value) -> #(word <> gap <> masked(value), value.remaining)
        None -> #(word, after)
      }
    _ -> #(word, after)
  }
}

/// What may stand between a key and its separator: the key's closing quote,
/// escaped or not, and spaces.
fn key_tail(grapheme: String) -> Bool {
  grapheme == "\"" || grapheme == "'" || grapheme == "\\" || space(grapheme)
}

/// The separator that opens a value: `:=`, `=>`, `=` or `:`. A `::` is a path.
fn separator(rest: List(String)) -> Option(#(String, List(String))) {
  case rest {
    [":", ":", ..] -> None
    [":", "=", ..more] -> Some(#(":=", more))
    ["=", ">", ..more] -> Some(#("=>", more))
    ["=", ..more] -> Some(#("=", more))
    [":", ..more] -> Some(#(":", more))
    _ -> None
  }
}

/// Reads the value after a separator and decides whether it is a credential.
fn valued(
  word: String,
  class: Class,
  head: String,
  sep: String,
  more: List(String),
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  let #(spaces, rest) = skip_while(more, space)
  let gap = head <> string.concat(spaces)

  // A hard key with nothing after its colon but a line end has its value on
  // the next, deeper line.
  case class, rest {
    Hard, [newline, ..below] ->
      case sep == ":" && line_end(newline) {
        True -> yaml(word, gap, newline, below, after, ctx)
        False -> same_line(word, class, gap, rest, after, ctx)
      }
    _, _ -> plain(word, class, gap, rest, after, ctx)
  }
}

/// A hard value on the same line: a `|` or `>` block header opens a block
/// scalar on the lines below, and anything else is the value itself.
fn same_line(
  word: String,
  class: Class,
  gap: String,
  rest: List(String),
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  // A header is a few characters, so only a short prefix of the line is read.
  // Reading the whole line for every credential word would make a long line of
  // them quadratic.
  let window = list.take_while(list.take(rest, 8), fn(g) { !line_end(g) })
  let header = string.concat(window)
  let below = list.drop(rest, list.length(window))

  // A short line that is a block header opens a block scalar on the lines below.
  case list.length(window) < 8 && block_header(header) {
    True -> block(word <> gap, header, below, ctx)
    False -> plain(word, class, gap, rest, after, ctx)
  }
}

/// Whether a line is a block scalar header: `|` or `>` with an optional chomping
/// or indentation mark.
fn block_header(line: String) -> Bool {
  case string.to_graphemes(string.trim(line)) {
    ["|", ..marks] | [">", ..marks] ->
      list.all(marks, fn(g) { g == "-" || g == "+" || digit(g) })
    _ -> False
  }
}

/// A value on the same line.
fn plain(
  word: String,
  class: Class,
  gap: String,
  rest: List(String),
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  // A header's value runs to the line end, and others end by where the word stands.
  let ends = case class, ctx.place {
    Header, _ -> Line
    _, Leading -> WhiteSpace
    _, Later -> Shell
  }

  // No value, or a value that is code, leaves the text as it was.
  case take_value(rest, ends) {
    None -> #(word, after)
    Some(value) ->
      case keeps(class, value) {
        True -> #(word, after)
        False -> #(word <> gap <> masked(value), value.remaining)
      }
  }
}

/// Whether a value is not a credential and stays as it is.
fn keeps(class: Class, value: Value) -> Bool {
  let quoted = value.open != ""

  // An empty value, and a quoted one with no letter or digit, hold no secret.
  case value.text == "" || { quoted && !has_alphanumeric(value.text) } {
    True -> True
    False ->
      case class {
        Hard -> !quoted && is_declared_type(value)
        Soft -> is_number(value.text) || is_code(value.text)
        Header | Scheme -> False
      }
  }
}

/// A hard word's value that is plainly a type in a declaration: an exact known
/// type name followed by `,`, `)` or `}`, or a function type.
fn is_declared_type(value: Value) -> Bool {
  // A declared type is a known type name, and only when a closer follows it.
  let closes = case string.first(value.suffix) {
    Ok(g) -> list.contains([",", ")", "}"], g)
    Error(Nil) -> False
  }

  { list.contains(type_names, value.text) && closes }
  || string.starts_with(value.text, "fn(")
}

/// Whether a value is only digits.
fn is_number(text: String) -> Bool {
  text != "" && list.all(string.to_graphemes(text), digit)
}

/// Whether a grapheme is a decimal digit.
fn digit(grapheme: String) -> Bool {
  string.contains("0123456789", grapheme) && grapheme != ""
}

/// Whether a value reads as an identifier, a type or a call: letters, digits,
/// `_`, `.`, `::`, `<>` and `()`, and not a long single token that mixes
/// letters and digits, which is a secret, nor one that is secret-shaped.
fn is_code(text: String) -> Bool {
  let graphemes = string.to_graphemes(text)
  let allowed =
    list.all(graphemes, fn(g) {
      alphanumeric(g) || list.contains(["_", ".", ":", "<", ">", "(", ")"], g)
    })
  let mixed =
    string.length(text) >= 12
    && list.any(graphemes, digit)
    && list.any(graphemes, letter)

  allowed && !mixed && !secret_shaped(text)
}

/// Whether any grapheme is a letter or a digit.
fn has_alphanumeric(text: String) -> Bool {
  list.any(string.to_graphemes(text), alphanumeric)
}

/// Whether a grapheme is a letter or a digit.
fn alphanumeric(grapheme: String) -> Bool {
  digit(grapheme) || letter(grapheme)
}

/// Whether a grapheme is a letter.
fn letter(grapheme: String) -> Bool {
  string.lowercase(grapheme) != string.uppercase(grapheme)
}

/// Splits off the leading graphemes that satisfy `keep`.
fn skip_while(
  chars: List(String),
  keep: fn(String) -> Bool,
) -> #(List(String), List(String)) {
  let skipped = list.take_while(chars, keep)

  #(skipped, list.drop(chars, list.length(skipped)))
}

/// Reads a value that starts here, quoted or not. A quoted value needs its
/// closing quote on the same line. Without one the quote belonged to the text
/// around it, and there is no value.
fn take_value(rest: List(String), ends: Ends) -> Option(Value) {
  let slashes = list.take_while(rest, fn(g) { g == "\\" })
  let past = list.drop(rest, list.length(slashes))

  // An opening quote may be preceded by backslashes, when the text is itself
  // escaped JSON, however deeply.
  case slashes, past {
    [_, ..], ["\"", ..more] -> {
      let closing = list.append(slashes, ["\""])

      quoted(
        string.concat(closing),
        until_sequence(closing, more, [], quote_search_limit),
      )
    }
    _, ["\"", ..more] ->
      quoted("\"", until_quote("\"", more, [], quote_search_limit))
    _, ["'", ..more] ->
      quoted("'", until_quote("'", more, [], quote_search_limit))
    _, _ -> bare(rest, ends)
  }
}

/// A quoted value, from where its closing quote was searched for.
fn quoted(
  open: String,
  found: Result(#(String, List(String)), Nil),
) -> Option(Value) {
  case found {
    Ok(#(text, remaining)) ->
      Some(Value(open, text, closing_of(open), "", remaining))
    Error(Nil) -> None
  }
}

/// The closing quote that matches an opening one as written.
fn closing_of(open: String) -> String {
  open
}

/// An unquoted value, with trailing `,` and unbalanced closers left outside it.
fn bare(rest: List(String), ends: Ends) -> Option(Value) {
  let #(raw, remaining) = bare_text(ends, rest, [])
  let #(core, suffix) = split_trailing(raw)

  // A value with nothing left after trimming has no value.
  case core {
    "" -> None
    _ -> Some(Value("", core, "", suffix, remaining))
  }
}

/// An unquoted value to its end.
fn bare_text(
  ends: Ends,
  chars: List(String),
  taken: List(String),
) -> #(String, List(String)) {
  case chars {
    [] -> #(string.concat(list.reverse(taken)), [])
    ["\\", next, ..]
      if next == "\"" || next == "'" || next == "n" || next == "r" || next == "t"
    -> #(string.concat(list.reverse(taken)), chars)
    [first, ..rest] ->
      // The value ends at the first grapheme that ends it for this context.
      case value_ends(ends, first) {
        True -> #(string.concat(list.reverse(taken)), chars)
        False -> bare_text(ends, rest, [first, ..taken])
      }
  }
}

/// Whether a grapheme ends an unquoted value in this context.
fn value_ends(ends: Ends, grapheme: String) -> Bool {
  let quote = grapheme == "\"" || grapheme == "'" || grapheme == "`"
  let white = line_end(grapheme) || space(grapheme)

  // Each context ends an unquoted value at different graphemes.
  case ends {
    WhiteSpace -> white
    Line -> line_end(grapheme) || quote
    Shell -> white || quote || list.contains([";", "&", "|"], grapheme)
  }
}

/// How many more closers than openers each bracket kind has in a value.
type Balance {
  Balance(paren: Int, brace: Int, square: Int)
}

/// Splits trailing `,` and unbalanced `)`, `}` and `]` off a value, so that
/// `lexer.next()` keeps its brackets and `hunter2)` does not.
fn split_trailing(text: String) -> #(String, String) {
  let chars = string.to_graphemes(text)
  let balance = list.fold(chars, Balance(0, 0, 0), count_brackets)
  let #(core, suffix) = peel(list.reverse(chars), [], balance)

  #(string.concat(list.reverse(core)), string.concat(suffix))
}

/// Counts a bracket into the balance.
fn count_brackets(balance: Balance, grapheme: String) -> Balance {
  case grapheme {
    "(" -> Balance(..balance, paren: balance.paren - 1)
    ")" -> Balance(..balance, paren: balance.paren + 1)
    "{" -> Balance(..balance, brace: balance.brace - 1)
    "}" -> Balance(..balance, brace: balance.brace + 1)
    "[" -> Balance(..balance, square: balance.square - 1)
    "]" -> Balance(..balance, square: balance.square + 1)
    _ -> balance
  }
}

/// Peels trailing graphemes that belong to the surrounding text. `reversed` is
/// the value, last grapheme first.
fn peel(
  reversed: List(String),
  suffix: List(String),
  balance: Balance,
) -> #(List(String), List(String)) {
  case reversed {
    [] -> #([], suffix)
    [last, ..rest] ->
      // A comma always goes, and a closer goes while it has no opener.
      case last, balance {
        ",", _ -> peel(rest, [last, ..suffix], balance)
        ")", Balance(paren: p, ..) if p > 0 ->
          peel(rest, [last, ..suffix], Balance(..balance, paren: p - 1))
        "}", Balance(brace: b, ..) if b > 0 ->
          peel(rest, [last, ..suffix], Balance(..balance, brace: b - 1))
        "]", Balance(square: s, ..) if s > 0 ->
          peel(rest, [last, ..suffix], Balance(..balance, square: s - 1))
        _, _ -> #(reversed, suffix)
      }
  }
}

/// A value inside plain quotes, to the same quote unescaped, on this line. A
/// backslash takes the grapheme after it. A line with no closing quote is
/// `Error`, and a line longer than the search limit is masked to the limit.
fn until_quote(
  quote: String,
  chars: List(String),
  taken: List(String),
  budget: Int,
) -> Result(#(String, List(String)), Nil) {
  case chars, budget {
    _, 0 -> Ok(#(string.concat(list.reverse(taken)), chars))
    [], _ -> Error(Nil)
    ["\\", escaped, ..rest], _ ->
      case line_end(escaped) {
        True -> Error(Nil)
        False -> until_quote(quote, rest, [escaped, "\\", ..taken], budget - 1)
      }
    [first, ..rest], _ ->
      // The quote closes it, a line end means it never closed on this line.
      case first == quote, line_end(first) {
        True, _ -> Ok(#(string.concat(list.reverse(taken)), rest))
        _, True -> Error(Nil)
        _, _ -> until_quote(quote, rest, [first, ..taken], budget - 1)
      }
  }
}

/// A value inside escaped quotes, to the next occurrence of the same
/// backslashes and quote on this line.
fn until_sequence(
  closing: List(String),
  chars: List(String),
  taken: List(String),
  budget: Int,
) -> Result(#(String, List(String)), Nil) {
  case chars, budget {
    _, 0 -> Ok(#(string.concat(list.reverse(taken)), chars))
    [], _ -> Error(Nil)
    [first, ..rest], _ ->
      // The closing sequence ends it, a line end means it never closed.
      case starts_with(chars, closing), line_end(first) {
        True, _ ->
          Ok(#(
            string.concat(list.reverse(taken)),
            list.drop(chars, list.length(closing)),
          ))
        _, True -> Error(Nil)
        _, _ -> until_sequence(closing, rest, [first, ..taken], budget - 1)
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

/// A YAML key whose value is on the next line, deeper than the key: that line
/// is masked, or the block under a `|` or `>` header.
fn yaml(
  word: String,
  gap: String,
  newline: String,
  below: List(String),
  after: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  let #(lead, content) = skip_while(below, space)
  let #(line, rest) = take_line(content)
  let head = word <> gap <> newline <> string.concat(lead)

  // A line that is not deeper than its key is not the key's value.
  case list.length(lead) > ctx.indent && line != "" {
    False -> #(word, after)
    True ->
      case string.starts_with(line, "|") || string.starts_with(line, ">") {
        True -> block(head, line, rest, ctx)
        False -> #(head <> secret_marker, rest)
      }
  }
}

/// A block scalar: its header line stays and the deeper lines are masked.
fn block(
  head: String,
  header: String,
  rest: List(String),
  ctx: Ctx,
) -> #(String, List(String)) {
  case block_lines(rest, ctx.indent) {
    Some(#(lead, remaining)) -> #(
      head <> header <> "\n" <> lead <> secret_marker,
      remaining,
    )
    None -> #(head <> header, rest)
  }
}

/// The deeper, non-empty lines that follow, and the indentation of the first.
fn block_lines(
  chars: List(String),
  indent: Int,
) -> Option(#(String, List(String))) {
  case chars {
    [newline, ..below] ->
      case line_end(newline) {
        False -> None
        True -> {
          let #(lead, content) = skip_while(below, space)
          let #(line, rest) = take_line(content)

          // A line deeper than the block's key belongs to the block, and a shallower one ends it.
          case list.length(lead) > indent && line != "" {
            True -> Some(#(string.concat(lead), more_block(rest, indent)))
            False -> None
          }
        }
      }
    [] -> None
  }
}

/// What remains after every further qualifying line is consumed.
fn more_block(chars: List(String), indent: Int) -> List(String) {
  case block_lines(chars, indent) {
    Some(#(_, rest)) -> rest
    None -> chars
  }
}

/// A line's content, to its end, and what follows.
fn take_line(chars: List(String)) -> #(String, List(String)) {
  let line = list.take_while(chars, fn(g) { !line_end(g) })

  #(string.concat(line), list.drop(chars, list.length(line)))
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
