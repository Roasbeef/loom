//// Generated masking tests. One inserts random secrets into every separator,
//// quote style and line shape and checks that no run of three of the secret's
//// characters survives. The other builds ordinary lines from identifiers,
//// numbers, type names and commit hashes and checks that none changes.
////
//// The text around a secret is chosen so that a piece of the secret cannot
//// appear in the output by chance: secrets are drawn from upper-case letters,
//// digits and punctuation that the templates never use.

import core/json
import gleam/list
import gleam/string
import qcheck
import session_view/insight/mask

const sweep_seed = 20_261_160

fn pick(items: List(String), which: Int) -> String {
  case list.drop(items, which % list.length(items)) {
    [first, ..] -> first
    [] -> ""
  }
}

const keys = [
  "password", "api_key", "DB_PASSWORD", "client_secret", "DB_PASS", "access_key",
  "secret_key", "passphrase", "ENCRYPTION_KEY", "SIGNING_KEY", "mysql_pwd",
]

const separators = ["=", " = ", ":", ": ", " := ", " => "]

/// A secret's characters. A quoted value may also hold spaces.
fn character(spaces: Bool) -> qcheck.Generator(String) {
  let base = [
    "Q", "Z", "X", "7", "9", "#", "%", "!", "&", ";", "|", "@", ":", "$",
  ]
  let all = case spaces {
    True -> [" ", ..base]
    False -> base
  }

  qcheck.bounded_int(0, list.length(all) - 1)
  |> qcheck.map(fn(i) { pick(all, i) })
}

fn secret(spaces: Bool, shell: Bool) -> qcheck.Generator(String) {
  // An unquoted shell value ends at `;`, `&` and `|`, so those stay out of it.
  qcheck.generic_list(character(spaces), qcheck.bounded_int(2, 30))
  |> qcheck.map(fn(chars) {
    let text = "Q" <> string.concat(chars)

    case shell {
      True ->
        text
        |> string.replace(";", "#")
        |> string.replace("&", "%")
        |> string.replace("|", "!")
      False -> text
    }
    |> fn(t) { t <> "Z" }
  })
}

/// Every window of three characters of a secret.
fn windows(value: String) -> List(String) {
  let graphemes = string.to_graphemes(value)

  list.index_map(graphemes, fn(_, i) {
    string.concat(list.take(list.drop(graphemes, i), 3))
  })
  |> list.filter(fn(window) { string.length(window) == 3 })
}

/// A line holding `value` after a key, in one of the shapes.
fn line(
  key: String,
  separator: String,
  quote: Int,
  value: String,
  shell: Bool,
  ending: Int,
) -> String {
  let wrapped = case quote % 4 {
    0 -> value
    1 -> "\"" <> value <> "\""
    2 -> "'" <> value <> "'"
    _ -> "\\\"" <> value <> "\\\""
  }
  let eol = case ending % 3 {
    0 -> ""
    1 -> "\nnext=1"
    _ -> "\r\nnext=1"
  }

  case shell {
    True -> "run " <> key <> separator <> wrapped <> " tail" <> eol
    False -> key <> separator <> wrapped <> eol
  }
}

pub fn no_part_of_a_secret_survives_any_separator_quote_or_line_shape_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(1500)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let generator =
    qcheck.tuple4(
      qcheck.tuple3(
        qcheck.bounded_int(0, 50),
        qcheck.bounded_int(0, 50),
        qcheck.bounded_int(0, 3),
      ),
      qcheck.bounded_int(0, 2),
      qcheck.bool(),
      qcheck.tuple2(secret(True, False), secret(False, True)),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(#(key_at, sep_at, quote), ending, shell, #(loose, tight)) = drawn
    let quoted = quote % 4 != 0

    // A value with spaces needs quotes, and an unquoted shell value must not
    // hold a shell separator.
    let value = case quoted, shell {
      True, _ -> loose
      False, _ -> tight
    }
    let text =
      line(
        pick(keys, key_at),
        pick(separators, sep_at),
        quote,
        value,
        shell,
        ending,
      )
    let plain = mask.secrets(text)
    let escaped = mask.secrets(json.to_string(json.String(text)))

    list.each(windows(value), fn(window) {
      assert !string.contains(plain, window)
      assert !string.contains(escaped, window)
    })

    // What surrounds the secret is not masked with it: the key, the words
    // after the value on a shell line and the next line of a file stay.
    assert string.contains(plain, pick(keys, key_at))
    assert !shell || string.contains(plain, " tail")
    assert ending % 3 == 0 || string.contains(plain, "next=1")
  })
}

/// Shapes of the classes read through the whole text pass. `SECRET` is where the
/// generated secret goes.
const class_shapes = [
  "<password>SECRET</password>", "os.environ[\"DB_PASSWORD\"] = \"SECRET\"",
  "os.environ['DB_PASSWORD']='SECRET'", "JEV_API_KEY = { value = \"SECRET\" }",
  "{\"password\": {\"a\": \"SECRET\", \"n\": 5}}",
  "{\"password\": [\"SECRET\", \"other\"]}", "sshpass -p 'SECRET' ssh host",
  "sshpass -p SECRET ssh host", "docker login -u bob -p SECRET reg.test",
  "podman login -p 'SECRET' reg.test", "helm registry login -p SECRET r.io",
  "machine h.test login bob password SECRET",
  "machine h.test\n  login bob\n  password SECRET\n  account x",
  "seed phrase: SECRET", "Mnemonic:\nSECRET\nSECRET\n\nafter",
  "The password is 7SECRET.", "the password was changed to 7SECRET",
  "---------------BEGIN LND CIPHER SEED---------------\nSECRET\n---------------END LND CIPHER SEED---------------",
  "-----BEGIN PGP PRIVATE KEY BLOCK-----\nSECRET\n-----END PGP PRIVATE KEY BLOCK-----",
]

pub fn no_part_of_a_secret_survives_any_new_class_through_the_whole_pass_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(1500)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 2))
  let generator = qcheck.tuple2(qcheck.bounded_int(0, 100), secret(False, True))

  qcheck.run(config, generator, fn(drawn) {
    let #(which, value) = drawn
    let shape = pick(class_shapes, which)
    let text = string.replace(shape, "SECRET", value)
    let got = mask.text(mask.default, text)

    list.each(windows(value), fn(window) {
      assert !string.contains(got, window)
    })
  })
}

const words = [
  "alpha", "beta", "total", "count", "lexer", "parser", "next", "value", "index",
  "limit", "cursor", "buffer",
]

const type_words = ["String", "Int", "Float", "Bool", "List", "Result"]

fn hex(n: Int, length: Int) -> String {
  string.slice(string.repeat("0123456789abcdef", 4), n % 16, length)
}

/// An ordinary line made of identifiers, numbers, type names and hashes.
fn ordinary(a: Int, b: Int, c: Int, shape: Int) -> String {
  let id = pick(words, a) <> "_" <> pick(words, b)
  let call = pick(words, b) <> "." <> pick(words, c) <> "()"

  case shape % 12 {
    0 -> "token = " <> call
    1 -> "max_tokens=" <> int_text(a * 97 + c)
    2 -> "\"total_tokens\": " <> int_text(b * 31) <> ","
    3 -> "fn " <> id <> "(token: " <> pick(type_words, c) <> ", n: Int)"
    4 -> "commit " <> hex(a, 40)
    5 -> int_text(a * 13 + b) <> " tests passed at " <> hex(b, 7)
    6 -> "let " <> id <> " = " <> call
    7 -> "git push -u origin " <> pick(words, a)
    8 -> "unexpected token: ')'"
    9 -> "digest " <> hex(c, 16) <> hex(a, 16) <> hex(b, 16) <> hex(c, 16)
    10 -> "key " <> id <> " in " <> pick(words, c) <> "_map"
    _ ->
      "http://localhost:"
      <> int_text(4000 + a)
      <> "/@"
      <> pick(words, b)
      <> "/pkg"
  }
}

fn int_text(n: Int) -> String {
  string.inspect(n)
}

pub fn ordinary_lines_stay_exactly_the_same_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(1500)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 1))
  let generator =
    qcheck.tuple4(
      qcheck.bounded_int(0, 200),
      qcheck.bounded_int(0, 200),
      qcheck.bounded_int(0, 200),
      qcheck.bounded_int(0, 200),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(a, b, c, shape) = drawn
    let text = ordinary(a, b, c, shape)

    assert mask.secrets(text) == text
  })
}
