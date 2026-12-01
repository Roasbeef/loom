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
//// `text` → `known_values` → `without_keys` → `without_banners` →
//// `line_rules` → `secrets` → `addresses`, and `bounded` for a long text
////
//// 0. `known_values` runs first, on the text as it was stored, and removes the
////    exact values the policy holds (the exact-value matcher). No shape rule has touched the
////    text yet, so none can have broken a value before it is matched, and in
////    `bounded` it runs over the whole text before the cut, so no value is
////    split by a cut.
//// 1. `without_keys` replaces a whole PEM private-key block, and
////    `without_banners` the lines between a `BEGIN ... SEED` banner and its
////    `END`. Both read the whole text, so no cut can start between the lines.
//// 2. `line_rules` reads line by line: the lines after a seed label until a
////    blank line, a netrc password, and a line of twelve to twenty-four short
////    lowercase words.
//// 3. `secrets` splits the text into credential-alphabet tokens and gaps and
////    masks tokens that look like credentials, or that follow a credential
////    word such as `password=`. Once a credential's value starts, all of it is
////    masked to its own end, whatever its length or punctuation. The userinfo
////    of a URL is masked first. A table, an element, a registry login, a
////    sentence such as "the password is x" and a pointer
////    name that ends in "_env" each have their own reading.
//// 4. `addresses` masks email addresses, private IPv4 addresses and private
////    host names in a second pass over address-shaped tokens.
//// 5. `bounded` does steps 1 and 2 on the whole text, then cuts it to a head
////    and a tail and does steps 3 and 4 on each. A text of up to 96 KiB is not
////    cut. The head ends at a line boundary and is masked as a text that ends
////    at the cut, so a quote whose closing mark was cut away is masked; the tail
////    starts at a line that is not indented.
////
//// The module is pure and portable. It is a conservative copy of the idea in
//// `telemetry/field.scrub_text`, which is not portable and does not mask
//// emails or hosts. A long run of letters with no digit is not a secret here,
//// because identifiers in code are common and masking them would erase the
//// facts the pipeline exists to keep. A 40-character hexadecimal token is a
//// git commit and is kept for the same reason.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/insight/exact.{type Exact}

/// What to mask beyond the built-in shapes.
pub type Policy {
  Policy(
    /// Private host labels to mask, such as the names of the owner's machines.
    /// A token is masked when any dot-separated label equals one of these,
    /// ignoring case. The names belong to configuration and not to the source.
    hosts: List(String),
    /// A home directory path that is replaced by `~`.
    home: Option(String),
    /// The exact values of secrets the daemon holds, which are removed in every
    /// form first. Printing it shows a function and never a value.
    secrets: Option(Exact),
  )
}

/// A policy that masks only the built-in shapes.
pub const default = Policy(hosts: [], home: None, secrets: None)

/// A policy that also masks the given private host labels. Callers build a
/// policy from `default` with these functions and never with the constructor,
/// so a field added to `Policy` later (the exact values of secrets that are
/// known, say) breaks none of them.
///
/// ## Examples
///
/// ```gleam
/// assert mask.with_hosts(mask.default, ["gilgamesh"]).hosts == ["gilgamesh"]
/// ```
pub fn with_hosts(policy: Policy, hosts: List(String)) -> Policy {
  Policy(..policy, hosts:)
}

/// A policy that also replaces the given home directory with `~`.
///
/// ## Examples
///
/// ```gleam
/// assert mask.with_home(mask.default, "/Users/me").home == Some("/Users/me")
/// ```
pub fn with_home(policy: Policy, home: String) -> Policy {
  Policy(..policy, home: Some(home))
}

/// A policy that also removes the exact values given, in the forms `exact`
/// lists, or a refusal when there are more than `exact.values_most`. A value
/// that is too short is counted (`secrets_skipped`) and not matched.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(policy) = mask.with_secrets(mask.default, ["correct horse battery"])
/// assert mask.text(policy, "pw correct horse battery ok") == "pw [secret] ok"
/// ```
pub fn with_secrets(
  policy: Policy,
  values: List(String),
) -> Result(Policy, exact.Refusal) {
  exact.build(values)
  |> result.map(fn(found) { Policy(..policy, secrets: Some(found)) })
}

/// The mask a request to a model is built under. It is the only thing `render`,
/// `coverage` and `prompt` accept, and only `sending` makes one, so a request
/// cannot be built under the bare shape rules (`default`) by mistake, and a
/// refusal to build the secret values leaves the caller with no mask at all and
/// not with a weaker one.
pub opaque type Sending {
  Sending(policy: Policy)
}

/// Makes the mask for a request: the owner's private host labels, the home
/// directory to replace, and the exact values of the secrets the daemon holds.
/// It is the one function the machine calls to build a mask, and it returns
/// `Error` when the values are refused (`exact.Refusal`), which the machine
/// reports as a failure and sends nothing. A caller with no secrets passes
/// `[]`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(on) = mask.sending([], option.None, ["correct horse battery"])
/// assert mask.text(mask.policy_of(on), "pw correct horse battery ok") == "pw [secret] ok"
/// ```
pub fn sending(
  hosts: List(String),
  home: Option(String),
  values: List(String),
) -> Result(Sending, exact.Refusal) {
  with_secrets(Policy(..default, hosts:, home:), values)
  |> result.map(Sending)
}

/// How many of the secret values given to `sending` are not matched, for being
/// too short or one repeated character, so the machine can tell the owner that
/// they are less safe than they may think. A count and never a value. How many
/// places a request had masked is not counted: it would need a second result
/// from every pass.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(on) = mask.sending([], None, ["short"])
/// assert mask.skipped(on) == 1
/// ```
pub fn skipped(on: Sending) -> Int {
  secrets_skipped(on.policy)
}

/// The shape rules and exact values of a mask for a request, to hand to `text`
/// and `bounded`.
///
/// ## Examples
///
/// ```gleam
/// let assert Ok(on) = mask.sending([], option.None, [])
/// assert mask.text(mask.policy_of(on), "mail a.b@example.com now") == "mail [email] now"
/// ```
pub fn policy_of(on: Sending) -> Policy {
  on.policy
}

/// How many of the policy's secret values are not matched, for being too short
/// or one repeated character. A count and never a value.
///
/// ## Examples
///
/// ```gleam
/// assert mask.secrets_skipped(mask.default) == 0
/// ```
pub fn secrets_skipped(policy: Policy) -> Int {
  case policy.secrets {
    Some(found) -> exact.skipped(found)
    None -> 0
  }
}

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
  |> known_values(policy.secrets)
  |> at_home(policy.home)
  |> without_keys
  |> without_banners
  |> finish(policy)
}

/// The passes that read a text line by line and token by token, after the
/// whole-text passes that replace key blocks and seed banners.
fn finish(text: String, policy: Policy) -> String {
  text
  |> line_rules
  |> tokens_pass(policy)
}

/// The passes that read one segment at a time: credential words and values, and
/// then addresses.
fn tokens_pass(text: String, policy: Policy) -> String {
  text
  |> secrets
  |> addresses(policy.hosts)
}

/// Replaces every exact secret value the policy holds, in every form.
fn known_values(text: String, secrets: Option(Exact)) -> String {
  case secrets {
    Some(found) -> exact.masked(found, text, secret_marker)
    None -> text
  }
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

  // A hard or soft word that ends in `_env`, `_file`, `_name`, `_path` or
  // `_var`. It says where a secret is kept and does not hold it, so its value
  // is kept unless it is secret-shaped itself.
  Pointer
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

// The grapheme that `bounded` puts after a head it cut, which stands for the
// text that was left out. A quoted value that reaches it is masked, because its
// closing quote may be past the cut. It never shows: it is removed from the
// output, or masked with the value that reached it.
const cut_mark = "\u{1}"

/// The longest stretch of a line searched for a closing quote. A longer one is
/// masked to the limit, which keeps the scan linear.
const quote_search_limit = 8192

// Name parts that make a word a hard credential word wherever they appear.
const hard_parts = [
  "password", "passwd", "passphrase", "secret", "api_key", "api-key", "apikey",
  "access_key", "access-key", "private_key", "private-key", "secret_key",
  "client_secret", "credential", "encryption_key", "signing_key", "auth_key",
  "session_key", "master_key", "rpcpass",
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
        False -> {
          let #(shown, remaining, next) = glyph(first, rest, ctx)

          scan(remaining, [shown, ..out], next)
        }
      }
  }
}

/// A grapheme that is not part of a word: what it shows, what is left to read
/// and where the scanner stands after it. It is copied, unless it opens an
/// element that a credential word names. `scan` calls it and calls itself, and
/// nothing else, because the JavaScript target removes the tail call of a
/// function that calls itself only.
fn glyph(
  first: String,
  rest: List(String),
  ctx: Ctx,
) -> #(String, List(String), Ctx) {
  // Only `<` can open an element.
  case first {
    "<" ->
      case element_of(rest) {
        Some(#(shown, remaining)) -> #(
          shown,
          remaining,
          Ctx(Later, ctx.indent, ctx.program),
        )
        None -> #(first, rest, after_glyph(first, ctx))
      }
    _ -> #(first, rest, after_glyph(first, ctx))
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
    _, "login", _ -> Ctx(Later, ctx.indent, logging_in(ctx.program))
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
  // A name that points at where a secret is kept does not hold one.
  case base_class(word, lower), is_pointer_name(lower) {
    Some(Hard), True | Some(Soft), True -> Some(Pointer)
    found, _ -> found
  }
}

// Name endings that say a word points at a secret and is not one.
const pointer_endings = [
  "_env", "_name", "_file", "_path", "_var", "-env", "-name", "-file", "-path",
  "-var",
]

/// Whether a name ends the way a pointer to a secret does.
fn is_pointer_name(lower: String) -> Bool {
  list.any(pointer_endings, string.ends_with(lower, _))
}

/// The class a word has before its ending is read.
fn base_class(word: String, lower: String) -> Option(Class) {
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
  case string.starts_with(lower, "-"), takes_no_value(lower) {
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

/// `-pSECRET`, attached, for the clients that take a password that way, and
/// `-p SECRET` for `sshpass` and a registry `login`.
fn short_flag(
  lower: String,
  after: List(String),
  ctx: Ctx,
) -> Option(#(String, List(String))) {
  // A bare `-p` takes the next word only for the commands that mean a password.
  case lower, takes_spaced_password(ctx.program) {
    "-p", True -> spaced_password(after)
    _, _ -> attached_password(lower, after, ctx)
  }
}

/// The value after a `-p` that stands apart from it.
fn spaced_password(after: List(String)) -> Option(#(String, List(String))) {
  // The value follows spaces, or an `=`, and may be quoted.
  case flag_start(after) {
    None -> None
    Some(#(gap, rest)) ->
      case take_value(rest, Shell) {
        Some(value) -> Some(#("-p" <> gap <> masked(value), value.remaining))
        None -> None
      }
  }
}

/// Whether `-p` is a password for the command being read: `sshpass`, and a
/// registry client's `login`.
fn takes_spaced_password(program: Program) -> Bool {
  case program {
    Running("sshpass") -> True
    Running(name) -> string.ends_with(name, " login")
    Expecting -> False
  }
}

/// `-pSECRET`, attached.
fn attached_password(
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
    Hard | Soft | Header | Pointer -> {
      let #(skipped, rest) = skip_while(after, key_tail)

      // Without a separator the word is a key only in a sentence that says what
      // it is, and otherwise it stays as it was.
      case separator(rest) {
        None -> without_separator(word, class, after)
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

/// A credential word with no separator after it: a hard word may still stand in
/// a sentence such as `the password is hunter2`.
fn without_separator(
  word: String,
  class: Class,
  after: List(String),
) -> #(String, List(String)) {
  // Only a hard word reads a sentence.
  case class {
    Hard -> prose(word, after)
    Soft | Header | Scheme | Pointer -> #(word, after)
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
  grapheme == "\""
  || grapheme == "'"
  || grapheme == "\\"
  || grapheme == "]"
  || space(grapheme)
}

/// The separator that opens a value: `:=`, `=>`, `=` or `:`. A `::` is a path.
fn separator(rest: List(String)) -> Option(#(String, List(String))) {
  case rest {
    [":", ":", ..] -> None

    // `==` and `=~` compare, and never open a value.
    ["=", "=", ..] | ["=", "~", ..] -> None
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

  // A table, object or list after a hard key keeps its shape and masks its
  // strings. Any other value is read as a value.
  case class, rest {
    Hard, ["{", ..] | Hard, ["[", ..] -> structured(word, gap, rest)
    _, _ -> plain_value(word, class, gap, rest, after, ends)
  }
}

/// A scalar value after a credential word.
fn plain_value(
  word: String,
  class: Class,
  gap: String,
  rest: List(String),
  after: List(String),
  ends: Ends,
) -> #(String, List(String)) {
  // No value, or a value that is code, leaves the text as it was.
  case take_value(rest, ends) {
    None -> #(word, after)
    Some(value) ->
      case keeps(class, value) || declares_type(word, value) {
        True -> #(word, after)
        False -> #(word <> gap <> masked(value), value.remaining)
      }
  }
}

/// Whether a capitalized name is given a type name, as in `type Password =
/// String`: a word that is written as a type and not as a variable.
fn declares_type(word: String, value: Value) -> Bool {
  // A word written with a capital that is not all capitals is written as a type.
  let capitalized = case string.first(word) {
    Ok(first) -> first != string.lowercase(first)
    Error(Nil) -> False
  }

  capitalized
  && word != string.uppercase(word)
  && value.open == ""
  && list.contains(type_names, value.text)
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
        Pointer -> !secret_shaped(value.text)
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
      // The quote closes it, a line end means it never closed on this line,
      // and the end of a cut text is read as the end of the quote, since its
      // closing quote may be in the part that was cut away.
      case first == quote, line_end(first), first == cut_mark {
        True, _, _ -> Ok(#(string.concat(list.reverse(taken)), rest))
        _, True, _ -> Error(Nil)
        _, _, True -> Ok(#(string.concat(list.reverse(taken)), chars))
        _, _, _ -> until_quote(quote, rest, [first, ..taken], budget - 1)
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
      // The closing sequence ends it, a line end means it never closed, and
      // the end of a cut text is read as the end of the value.
      case starts_with(chars, closing), line_end(first), first == cut_mark {
        True, _, _ ->
          Ok(#(
            string.concat(list.reverse(taken)),
            list.drop(chars, list.length(closing)),
          ))
        _, True, _ -> Error(Nil)
        _, _, True -> Ok(#(string.concat(list.reverse(taken)), chars))
        _, _, _ -> until_sequence(closing, rest, [first, ..taken], budget - 1)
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

// ---------------------------------------------------------------------------
// Registry logins, sentences, tables and elements
// ---------------------------------------------------------------------------

// Clients whose `login` reads `-p` as a password.
const login_clients = ["docker", "podman", "helm", "oras", "buildah", "skopeo"]

/// The program after the word `login`. A registry client that logs in reads a
/// bare `-p` as a password, while `mkdir -p` and a port flag are not.
fn logging_in(program: Program) -> Program {
  case program {
    Running(name) ->
      case list.contains(login_clients, name) {
        True -> Running(name <> " login")
        False -> program
      }
    Expecting -> Running("login")
  }
}

/// Whether a flag takes no value: `--no-...`, and `--password-stdin`, which
/// reads the password from the input and leaves the next word alone.
fn takes_no_value(lower: String) -> Bool {
  string.starts_with(lower, "--no-") || string.ends_with(lower, "-stdin")
}

/// A hard word in a sentence: `the password is hunter2`. A few introducing
/// words (`is`, `was`, `of`, `set to`, `changed to`, `is now`) lead to one
/// token, which is masked when it holds a digit or a symbol or is quoted.
/// `the password is wrong` is prose and stays.
fn prose(word: String, after: List(String)) -> #(String, List(String)) {
  let #(lead, rest) = lead_words(after, "", 0)

  // Nothing introduced a value.
  case lead {
    "" -> #(word, after)
    _ -> prose_value(word, lead, rest, after)
  }
}

// The words that introduce the value in a sentence about a credential.
const lead_list = [
  "is", "was", "of", "set", "changed", "to", "now", "reset", "updated",
]

/// Up to three introducing words, each after a space, with the spaces between
/// them, and the text that follows the last.
fn lead_words(
  chars: List(String),
  taken: String,
  count: Int,
) -> #(String, List(String)) {
  let #(spaces, rest) = skip_while(chars, space)
  let #(next, more) = take_token(rest, [])
  let leads = list.contains(lead_list, string.lowercase(next))

  // A lead word needs a space before it, and at most three are read.
  case spaces, leads && count < 3 {
    [], _ | _, False -> #(taken, chars)
    _, True ->
      lead_words(more, taken <> string.concat(spaces) <> next, count + 1)
  }
}

/// The one token of a sentence that follows its introducing words.
fn prose_value(
  word: String,
  head: String,
  rest: List(String),
  after: List(String),
) -> #(String, List(String)) {
  let #(spaces, chars) = skip_while(rest, space)

  // A quoted value is a value. Any other token is cut at white space, and the
  // punctuation that ends the sentence stays outside it.
  case spaces, chars {
    [], _ | _, [] -> #(word, after)
    _, ["\"", ..] | _, ["'", ..] ->
      case take_value(chars, WhiteSpace) {
        Some(value) -> #(
          word <> head <> string.concat(spaces) <> masked(value),
          value.remaining,
        )
        None -> #(word, after)
      }
    _, _ -> {
      let #(token, remaining) = take_nonspace(chars)
      let #(core, suffix) = peel_sentence_end(token)

      // A token with a digit or a symbol is a value, and any other word is prose.
      case worth_masking(core) {
        True -> #(
          word <> head <> string.concat(spaces) <> secret_marker <> suffix,
          remaining,
        )
        False -> #(word, after)
      }
    }
  }
}

/// The run of graphemes up to the next space or line end.
fn take_nonspace(chars: List(String)) -> #(String, List(String)) {
  let taken = list.take_while(chars, fn(g) { !space(g) && !line_end(g) })

  #(string.concat(taken), list.drop(chars, list.length(taken)))
}

/// Splits the punctuation that ends a sentence off a token.
fn peel_sentence_end(token: String) -> #(String, String) {
  let ends = [".", ",", ";", ":", "!", "?", ")", "]", "}"]
  let reversed = string.to_graphemes(token) |> list.reverse
  let suffix = list.take_while(reversed, list.contains(ends, _))
  let core = list.drop(reversed, list.length(suffix))

  #(string.concat(list.reverse(core)), string.concat(list.reverse(suffix)))
}

/// Whether a token of a sentence is a value and not a word: it holds a digit
/// or a symbol.
fn worth_masking(token: String) -> Bool {
  let graphemes = string.to_graphemes(token)

  token != ""
  && list.any(graphemes, fn(g) {
    digit(g) || !{ letter(g) || g == "-" || g == "_" || g == "'" }
  })
}

/// A table, object or list that follows a hard key. Its strings are masked and
/// its shape is kept, so `{ value = "x" }` becomes `{ value = "[secret]" }`.
fn structured(
  word: String,
  gap: String,
  rest: List(String),
) -> #(String, List(String)) {
  let #(taken, remaining) =
    take_structure(rest, 0, [], quote_search_limit, None)

  #(word <> gap <> string.concat(mask_strings(taken)), remaining)
}

/// Takes a bracketed value to its closing bracket, reading quotes so that a
/// bracket inside a string does not count. A value that never closes is taken
/// to the search limit.
fn take_structure(
  chars: List(String),
  depth: Int,
  taken: List(String),
  budget: Int,
  quote: Option(String),
) -> #(List(String), List(String)) {
  // The walk ends with the text or the search limit, and otherwise reads one grapheme.
  case chars, budget {
    [], _ -> #(list.reverse(taken), [])
    _, 0 -> #(list.reverse(taken), chars)
    [first, ..rest], _ -> {
      let taken = [first, ..taken]

      // Inside a string only an escape and the closing quote count. Outside,
      // brackets change the depth, and the last one closing it ends the value.
      case quote, first {
        Some(_), "\\" ->
          case rest {
            [escaped, ..more] ->
              take_structure(more, depth, [escaped, ..taken], budget - 1, quote)
            [] -> #(list.reverse(taken), [])
          }
        Some(open), _ if first == open ->
          take_structure(rest, depth, taken, budget - 1, None)
        Some(_), _ -> take_structure(rest, depth, taken, budget - 1, quote)
        None, "\"" | None, "'" ->
          take_structure(rest, depth, taken, budget - 1, Some(first))
        None, "{" | None, "[" ->
          take_structure(rest, depth + 1, taken, budget - 1, None)
        None, "}" | None, "]" ->
          case depth <= 1 {
            True -> #(list.reverse(taken), rest)
            False -> take_structure(rest, depth - 1, taken, budget - 1, None)
          }
        None, _ -> take_structure(rest, depth, taken, budget - 1, None)
      }
    }
  }
}

// Which strings of a structure are masked.
type Inside {
  // Every string value that holds a letter or digit.
  EveryString

  // Only a string that is secret-shaped: the structure holds a `command`, whose
  // strings name a program and its arguments.
  SecretShapedOnly
}

/// Masks the string values of a structure.
fn mask_strings(chars: List(String)) -> List(String) {
  // A structure that holds a `command` names a program, so its strings are kept unless they are secret-shaped.
  let inside = case string.contains(string.concat(chars), "command") {
    True -> SecretShapedOnly
    False -> EveryString
  }

  strings(chars, [], inside)
}

/// Copies a structure, masking each string value and keeping each key.
fn strings(
  chars: List(String),
  out: List(String),
  inside: Inside,
) -> List(String) {
  // The walk ends with the text, a quote opens a string, and any other grapheme is copied.
  case chars {
    [] -> list.reverse(out)
    [quote, ..rest] if quote == "\"" || quote == "'" -> {
      let #(content, closing, after) = string_body(quote, rest, [])

      // A key stays as it is, and any other string is masked as its structure says.
      let shown = case is_key(after) {
        True -> content
        False -> shown_string(content, inside)
      }

      strings(after, [closing, shown, quote, ..out], inside)
    }
    [first, ..rest] -> strings(rest, [first, ..out], inside)
  }
}

/// The text of a string, its closing quote (empty when it never closed) and
/// what follows.
fn string_body(
  quote: String,
  chars: List(String),
  taken: List(String),
) -> #(String, String, List(String)) {
  case chars {
    [] -> #(string.concat(list.reverse(taken)), "", [])
    ["\\", escaped, ..rest] ->
      string_body(quote, rest, [escaped, "\\", ..taken])
    [first, ..rest] ->
      // The same quote closes the string.
      case first == quote {
        True -> #(string.concat(list.reverse(taken)), quote, rest)
        False -> string_body(quote, rest, [first, ..taken])
      }
  }
}

/// Whether the string just read is a key: a `:` or `=` follows it.
fn is_key(after: List(String)) -> Bool {
  case skip_while(after, space).1 {
    [":", ..] | ["=", ..] -> True
    _ -> False
  }
}

/// What a string value shows.
fn shown_string(content: String, inside: Inside) -> String {
  // Which strings are masked depends on whether the structure holds a command.
  let hide = case inside {
    EveryString -> has_alphanumeric(content)
    SecretShapedOnly -> secret_shaped(content)
  }

  // A string that is masked is replaced by the marker.
  case hide {
    True -> secret_marker
    False -> content
  }
}

/// An element such as `<password>hunter2</password>`, named by a hard word. The
/// tag stays and its text is masked. `chars` starts after the `<`.
fn element_of(chars: List(String)) -> Option(#(String, List(String))) {
  let #(name, after) = take_token(chars, [])

  // The name must be a hard word and the tag must close with `>`.
  case name, after {
    "", _ -> None
    _, [">", ..inside] ->
      case class_of(name, string.lowercase(name)) {
        Some(Hard) -> {
          let #(content, remaining) =
            until_markup(inside, [], quote_search_limit)

          // Text with no letter or digit holds no secret, and other text is masked.
          case has_alphanumeric(content) {
            True -> Some(#("<" <> name <> ">" <> secret_marker, remaining))
            False -> None
          }
        }
        _ -> None
      }
    _, _ -> None
  }
}

/// The text up to the next `<` or the end of the line.
fn until_markup(
  chars: List(String),
  taken: List(String),
  budget: Int,
) -> #(String, List(String)) {
  case chars, budget {
    _, 0 -> #(string.concat(list.reverse(taken)), chars)
    [], _ -> #(string.concat(list.reverse(taken)), [])
    [first, ..rest], _ ->
      // Markup or a line end ends the text.
      case first == "<" || line_end(first) {
        True -> #(string.concat(list.reverse(taken)), chars)
        False -> until_markup(rest, [first, ..taken], budget - 1)
      }
  }
}

// ---------------------------------------------------------------------------
// Seed phrases and netrc entries, read a line at a time
// ---------------------------------------------------------------------------

// Whether the lines that follow a seed label are being masked.
type SeedState {
  SeedOff
  SeedList
}

// Whether the line is inside a netrc entry that began with `machine`.
type Entry {
  NoEntry
  InEntry
}

// What the line walk remembers.
type Rules {
  Rules(seed: SeedState, entry: Entry)
}

// The labels that name a wallet seed.
const seed_labels = [
  "seed phrase", "seed words", "mnemonic", "recovery phrase", "cipher seed",
  "aezeed", "backup phrase", "wallet seed",
]

// How a line stands to a seed label.
type Label {
  // A label, a separator and words: the words are masked and the lines that
  // follow it are masked until a blank line.
  Valued(prefix: String)

  // A label with nothing after it, or only a separator: the lines that follow
  // are masked.
  Heading

  // A label whose value is a single number, as in `mnemonic: 42`.
  Counted

  // No label.
  NoLabel
}

/// Masks wallet seeds and netrc passwords, which are found by their lines and
/// not by their words: the lines after a seed label until a blank line, the
/// word after `password` in a netrc entry, and a line that is only twelve,
/// fifteen, eighteen, twenty-one or twenty-four short lowercase words.
fn line_rules(text: String) -> String {
  let walked =
    text
    |> string.split("\n")
    |> list.map_fold(Rules(SeedOff, NoEntry), line_step)

  string.join(walked.1, "\n")
}

/// One line of the walk.
fn line_step(rules: Rules, line: String) -> #(Rules, String) {
  let blank = string.trim(line) == ""

  // A blank line ends a seed list and a netrc entry. A list masks its lines.
  case rules.seed, blank {
    _, True -> #(Rules(SeedOff, NoEntry), line)
    SeedList, False -> #(rules, secret_marker)
    SeedOff, False -> read_line(rules, line)
  }
}

/// A line outside a seed list: a label, a netrc word, a bare list of words or
/// ordinary text.
fn read_line(rules: Rules, line: String) -> #(Rules, String) {
  // A label starts a list. Any other line may be a netrc entry or a bare list.
  case seed_label(line) {
    Valued(prefix:) -> #(
      Rules(..rules, seed: SeedList),
      prefix <> " " <> secret_marker,
    )
    Heading -> #(Rules(..rules, seed: SeedList), line)
    Counted -> #(rules, line)
    NoLabel -> {
      let #(entry, noted) = netrc(rules.entry, line)

      // A line that is only a seed phrase is masked whole.
      case seed_run(noted) {
        True -> #(Rules(..rules, entry:), secret_marker)
        False -> #(Rules(..rules, entry:), noted)
      }
    }
  }
}

/// How a line stands to the seed labels.
fn seed_label(line: String) -> Label {
  let lower = string.lowercase(line)

  // The first label that fits decides, and a line with none is not a seed line.
  case list.find_map(seed_labels, labelled(line, lower, _)) {
    Ok(found) -> found
    Error(Nil) -> NoLabel
  }
}

/// How a line stands to one label.
fn labelled(line: String, lower: String, label: String) -> Result(Label, Nil) {
  // A label is found by its lower-case form in the line.
  case string.split_once(lower, label) {
    Error(Nil) -> Error(Nil)
    Ok(#(before, _)) -> {
      let end = string.length(before) + string.length(label)
      let trimmed = string.trim_start(string.drop_start(line, end))

      // Nothing after the label is a heading, a `:` or `=` opens a value, and
      // any other word means the label is only part of a sentence.
      case string.first(trimmed) {
        Error(Nil) -> Ok(Heading)
        Ok(separator) if separator == ":" || separator == "=" -> {
          let value = string.trim(string.drop_start(trimmed, 1))

          Ok(value_label(line, trimmed, value))
        }
        Ok(_) -> Error(Nil)
      }
    }
  }
}

/// The label of a line whose label is followed by a separator and `value`.
fn value_label(line: String, trimmed: String, value: String) -> Label {
  // No value is a heading, a single number is not a seed, and anything else is
  // masked from the separator on.
  case value == "", is_number(value) {
    True, _ -> Heading
    _, True -> Counted
    _, _ ->
      Valued(prefix: string.slice(
        line,
        0,
        string.length(line) - string.length(trimmed) + 1,
      ))
  }
}

// Whether the next word of a netrc line is the password.
type Pending {
  Nothing
  MaskNext
}

// What the netrc walk over one line carries.
type NetrcFold {
  NetrcFold(entry: Entry, pending: Pending, out: List(String))
}

/// Masks the word after `password` in a netrc entry: a line that holds
/// `machine` before it, or a line of an entry that an earlier line began.
fn netrc(entry: Entry, line: String) -> #(Entry, String) {
  let words = string.split(line, " ")

  // A line with none of the netrc words is left as it is.
  case list.any(words, fn(word) { word == "machine" || word == "password" }) {
    False -> #(entry, line)
    True -> {
      let done =
        list.fold(
          words,
          NetrcFold(entry:, pending: Nothing, out: []),
          netrc_word,
        )

      #(done.entry, string.join(list.reverse(done.out), " "))
    }
  }
}

/// One word of a netrc line.
fn netrc_word(fold: NetrcFold, word: String) -> NetrcFold {
  // The word after `password` is masked. `machine` opens an entry, and
  // `password` inside one marks the next word.
  case fold.pending, word, fold.entry {
    MaskNext, "", _ -> NetrcFold(..fold, out: [word, ..fold.out])
    MaskNext, _, _ ->
      NetrcFold(..fold, pending: Nothing, out: [secret_marker, ..fold.out])
    Nothing, "machine", _ ->
      NetrcFold(..fold, entry: InEntry, out: [word, ..fold.out])
    Nothing, "password", InEntry ->
      NetrcFold(..fold, pending: MaskNext, out: [word, ..fold.out])
    Nothing, _, _ -> NetrcFold(..fold, out: [word, ..fold.out])
  }
}

/// Whether a line is only twelve, fifteen, eighteen, twenty-one or twenty-four
/// lowercase words of three to eight letters, with nothing else but list
/// numbers. That is the shape of a BIP-39 phrase, and it is also the shape of
/// a line of lowercase prose with no capital and no punctuation.
fn seed_run(line: String) -> Bool {
  let tokens =
    string.split(string.trim(line), " ")
    |> list.filter(fn(token) { token != "" })
  let words = list.filter(tokens, fn(token) { !list_number(token) })

  string.length(line) <= 400
  && list.contains([12, 15, 18, 21, 24], list.length(words))
  && list.all(words, seed_word)
  && list.length(tokens) - list.length(words) <= list.length(words)
}

/// A list number such as `7.`, `7)` or `07:`.
fn list_number(token: String) -> Bool {
  // A list number may end in a dot, a parenthesis or a colon.
  let bare = case string.last(token) {
    Ok(".") | Ok(")") | Ok(":") -> string.drop_end(token, 1)
    _ -> token
  }

  is_number(bare) && string.length(bare) <= 3
}

/// A word of three to eight lowercase ASCII letters.
fn seed_word(word: String) -> Bool {
  let size = string.length(word)

  size >= 3
  && size <= 8
  && list.all(string.to_graphemes(word), fn(g) {
    string.contains("abcdefghijklmnopqrstuvwxyz", g)
  })
}

// ---------------------------------------------------------------------------
// Seed banners, and the bounded form for long texts
// ---------------------------------------------------------------------------

// Whether the lines of a seed banner are being masked.
type Banner {
  BannerOff
  BannerOn
}

/// Masks every line between a `BEGIN ... SEED` banner and its `END ... SEED`
/// banner, the form `lncli create` prints a cipher seed in. It reads the whole
/// text, like `without_keys`, so that a cut cannot start between the banners.
fn without_banners(text: String) -> String {
  // Most texts hold no banner.
  case string.contains(text, "BEGIN") && string.contains(text, "SEED") {
    False -> text
    True -> {
      let walked =
        text
        |> string.split("\n")
        |> list.map_fold(BannerOff, banner_line)

      string.join(walked.1, "\n")
    }
  }
}

/// One line of the banner walk.
fn banner_line(state: Banner, line: String) -> #(Banner, String) {
  let banner = string.contains(line, "SEED") && string.contains(line, "---")
  let begins = banner && string.contains(line, "BEGIN")
  let ends = banner && string.contains(line, "END")

  // A banner line opens or closes the masked stretch, and a line between them
  // is masked.
  case state, begins, ends {
    BannerOn, _, True -> #(BannerOff, line)
    BannerOn, _, False -> #(BannerOn, secret_marker)
    BannerOff, True, _ -> #(BannerOn, line)
    BannerOff, False, _ -> #(BannerOff, line)
  }
}

/// The sizes the bounded form works with.
pub type Bounds {
  Bounds(
    /// A text of at most this many bytes is masked whole.
    whole_bytes: Int,
    /// How much more than the shown part of the head and the tail is masked.
    margin: Int,
  )
}

/// The bounds `bounded` uses: texts to 96 KiB are masked whole, and a longer
/// one is masked as a head and a tail with 16 KiB beyond what is shown.
pub const default_bounds = Bounds(whole_bytes: 98_304, margin: 16_384)

/// Where the cut of a long text starts. Nothing a reader sees starts with a
/// quote that was closed in the part that is left out, because the text is
/// masked as a text that ends where the cut does.
pub const omitted_marker_start = "[… "

/// Masks a long text by cutting it first, for a request that will show only
/// `head_chars` of its start and `tail_chars` of its end. A text that is not
/// long is masked whole, as `text` does. A long text first has the passes that
/// span lines run over all of it (key blocks, seed banners, seed lists and netrc
/// entries), and is then cut: the head at a line boundary (or at a space, or
/// before the run of credential characters at its end, when it has no line
/// break), the tail from the first line that is neither blank nor indented, or
/// no tail at all when there is no such line. Each is masked on its own, and a
/// marker says how many bytes were left out. A value whose closing quote lies
/// beyond the cut is masked to the cut. Masking reduces what leaves the machine
/// and does not guarantee it: section 4.1 of the design note lists the limits.
///
/// ## Examples
///
/// ```gleam
/// assert mask.bounded(mask.default, "key sk-abcdefghijklmnopqrstuvwx ok", 10, 10)
///   == "key [secret] ok"
/// ```
pub fn bounded(
  policy: Policy,
  whole: String,
  head_chars: Int,
  tail_chars: Int,
) -> String {
  bounded_with(policy, whole, head_chars, tail_chars, default_bounds)
}

/// `bounded` with its sizes given, so a test can use small ones.
pub fn bounded_with(
  policy: Policy,
  whole: String,
  head_chars: Int,
  tail_chars: Int,
  bounds: Bounds,
) -> String {
  // A short text is masked whole. A long one has the passes that need the whole
  // text run first, and is cut only if it is still long.
  case byte_size(whole) <= bounds.whole_bytes {
    True -> text(policy, whole)
    False -> {
      let prepared =
        whole
        |> known_values(policy.secrets)
        |> at_home(policy.home)
        |> without_keys
        |> without_banners
        |> line_rules
      let head_bytes = head_chars + bounds.margin
      let tail_bytes = tail_chars + bounds.margin

      // A text short enough to read whole is masked whole, and a longer one is cut.
      case
        byte_size(prepared) <= bounds.whole_bytes
        || head_bytes + tail_bytes >= byte_size(prepared)
      {
        True -> tokens_pass(prepared, policy)
        False -> cut_and_mask(policy, prepared, head_bytes, tail_bytes)
      }
    }
  }
}

/// The size of a text in bytes.
fn byte_size(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}

/// A head cut short, masked as a text that ends at the cut.
fn finish_head(head: String, policy: Policy) -> String {
  let masked = tokens_pass(head <> cut_mark, policy)

  // The mark is dropped from the end of the output, if it is still there.
  case string.ends_with(masked, cut_mark) {
    True -> string.drop_end(masked, 1)
    False -> masked
  }
}

/// Masks the head and the tail of a prepared text and joins them with a marker.
fn cut_and_mask(
  policy: Policy,
  prepared: String,
  head_bytes: Int,
  tail_bytes: Int,
) -> String {
  let bits = bit_array.from_string(prepared)
  let size = bit_array.byte_size(bits)
  let head = head_segment(prefix_of(bits, head_bytes, 4))
  let tail = tail_segment(suffix_of(bits, size, tail_bytes, 4))
  let omitted = size - byte_size(head) - byte_size(tail)
  let marker =
    "\n"
    <> omitted_marker_start
    <> int.to_string(omitted)
    <> " bytes left out …]\n"

  // With no tail that starts a paragraph, only the head is kept.
  case tail {
    "" -> finish_head(head, policy) <> marker
    _ -> finish_head(head, policy) <> marker <> tokens_pass(tail, policy)
  }
}

/// The first `count` bytes as text, shortened until they end on a character.
fn prefix_of(bits: BitArray, count: Int, tries: Int) -> String {
  case bit_array.slice(bits, 0, count), tries {
    Ok(part), _ ->
      case bit_array.to_string(part) {
        Ok(found) -> found
        Error(Nil) -> prefix_of(bits, count - 1, tries - 1)
      }
    Error(Nil), _ -> ""
  }
}

/// The last `count` bytes as text, shortened until they start on a character.
fn suffix_of(bits: BitArray, size: Int, count: Int, tries: Int) -> String {
  case bit_array.slice(bits, size - count, count), tries {
    Ok(part), _ ->
      case bit_array.to_string(part) {
        Ok(found) -> found
        Error(Nil) -> suffix_of(bits, size, count - 1, tries - 1)
      }
    Error(Nil), _ -> ""
  }
}

/// A head cut at the last line boundary, or at the last space when its last
/// line is long or it has one line, or, when it has no space, before the run of
/// credential characters at its end. The part after the boundary is dropped, so
/// no word and no line is cut in two, and no run is cut short.
fn head_segment(head: String) -> String {
  let lines = string.split(head, "\n")

  // The last line is partial. It is dropped when it is short and there are
  // lines before it.
  case list.reverse(lines) {
    [partial, ..earlier] ->
      case earlier == [] || string.length(partial) >= 4096 {
        False -> string.join(list.reverse(earlier), "\n")
        True -> without_last_word(head)
      }
    [] -> ""
  }
}

/// The text without its last space-separated word, when it has more than one.
/// A text with no space is cut inside a run, and the whole trailing run of
/// credential characters is dropped, since a run cut short is not the run the
/// full text would mask: `sk-` and fifteen characters of a longer key no longer
/// look like a key.
fn without_last_word(text: String) -> String {
  case list.reverse(string.split(text, " ")) {
    [_, ..earlier] if earlier != [] -> string.join(list.reverse(earlier), " ")
    _ -> without_trailing_run(text)
  }
}

/// The text without the run of credential characters at its end.
fn without_trailing_run(text: String) -> String {
  text
  |> string.to_graphemes
  |> list.reverse
  |> list.drop_while(token_character)
  |> list.reverse
  |> string.concat
}

/// A tail that starts at the first line that is not blank and not indented, or
/// nothing. The first line of the segment is partial and never starts it. The
/// seed lists and netrc entries were masked before the cut, and a block scalar
/// or a value on a deeper line is indented, so none of them continues into the
/// tail.
fn tail_segment(tail: String) -> String {
  case string.split(tail, "\n") {
    [_, ..lines] ->
      case list.drop_while(lines, indented_or_blank) {
        [] -> ""
        found -> string.join(found, "\n")
      }
    [] -> ""
  }
}

/// Whether a line is blank or starts with a space or a tab.
fn indented_or_blank(line: String) -> Bool {
  string.trim(line) == ""
  || string.starts_with(line, " ")
  || string.starts_with(line, "\t")
}
