//// Masking: each shape it masks, each shape it must keep, and the property
//// that masked text never holds the secret that was put in.

import core/json
import gleam/list
import gleam/string
import qcheck
import session_view/insight/mask

const sweep_seed = 20_261_130

pub fn vendor_prefixed_keys_are_masked_test() {
  assert mask.text(mask.default, "k=sk-abcdefghijklmnopqrstuvwx and more")
    == "k=[secret] and more"
  assert mask.text(mask.default, "use ghp_abcdefghijklmnopqrstuvwx now")
    == "use [secret] now"
  assert mask.text(mask.default, "github_pat_11ABCDEFG0abcdefghijklmnop")
    == "[secret]"
  assert mask.text(mask.default, "id AKIAABCDEFGHIJKLMNOP ok")
    == "id [secret] ok"
}

pub fn a_value_after_a_credential_word_is_masked_test() {
  assert mask.text(mask.default, "password=hunter2hunter2")
    == "password=[secret]"
  assert mask.text(mask.default, "{\"api_key\": \"abcdefgh12345678\"}")
    == "{\"api_key\": \"[secret]\"}"
  assert mask.text(mask.default, "Authorization: Bearer abcdefghijklmnop12")
    == "Authorization: [secret]"
  assert mask.text(mask.default, "Authorization: Basic dXNlcjpwYXNz")
    == "Authorization: [secret]"
  assert mask.text(mask.default, "Proxy-Authorization: abc def")
    == "Proxy-Authorization: [secret]"
  assert mask.text(mask.default, "a Bearer abcdefgh next")
    == "a Bearer [secret] next"
}

pub fn a_credential_word_alone_masks_nothing_test() {
  assert mask.text(mask.default, "the token is valid") == "the token is valid"
  assert mask.text(mask.default, "password=") == "password="
}

pub fn a_short_value_after_a_password_word_is_masked_test() {
  assert mask.text(mask.default, "password: short") == "password: [secret]"
  assert mask.text(mask.default, "password=12") == "password=[secret]"
}

pub fn a_number_after_a_token_word_is_kept_and_after_a_password_is_not_test() {
  assert mask.text(mask.default, "max_tokens=4096") == "max_tokens=4096"
  assert mask.text(mask.default, "token: 12") == "token: 12"
  assert mask.text(mask.default, "DB_PASSWORD=4096") == "DB_PASSWORD=[secret]"
}

pub fn a_value_ends_at_its_own_end_test() {
  // A quoted value ends at its closing quote, and punctuation stays inside it.
  assert mask.text(mask.default, "password=\"a b; c|d\" ls")
    == "password=\"[secret]\" ls"
  // An escaped quote inside does not end it.
  assert mask.text(mask.default, "password='it\\'s fine' ls")
    == "password='[secret]' ls"
  // An unquoted value ends at a shell separator.
  assert mask.text(mask.default, "run PASSWORD=abc;ls")
    == "run PASSWORD=[secret];ls"
  assert mask.text(mask.default, "run PASSWORD=abc&&ls")
    == "run PASSWORD=[secret]&&ls"
  assert mask.text(mask.default, "run PASSWORD=abc|ls")
    == "run PASSWORD=[secret]|ls"
  assert mask.text(mask.default, "run PASSWORD=abc ls")
    == "run PASSWORD=[secret] ls"
}

pub fn flags_cookies_userinfo_and_environment_names_are_masked_test() {
  assert mask.text(mask.default, "tool --password hunter2 --x")
    == "tool --password [secret] --x"
  assert mask.text(mask.default, "tool --password=abc12 --x")
    == "tool --password=[secret] --x"
  assert mask.text(mask.default, "curl -u bob:pw1 host")
    == "curl -u [secret] host"
  assert mask.text(mask.default, "curl --user bob:pw1 host")
    == "curl --user [secret] host"
  assert mask.text(mask.default, "Cookie: sid=abc; other=1")
    == "Cookie: [secret]"
  assert mask.text(mask.default, "git clone https://bob:pw@host.io/r")
    == "git clone https://[secret]@host.io/r"
  assert mask.text(mask.default, "https://:pw@host.io")
    == "https://[secret]@host.io"
  assert mask.text(mask.default, "AWS_SECRET_ACCESS_KEY=abcdef")
    == "AWS_SECRET_ACCESS_KEY=[secret]"
}

pub fn escaped_json_keys_are_masked_test() {
  assert mask.text(mask.default, "{\\\"password\\\":\\\"a b\\\",\\\"x\\\":1}")
    == "{\\\"password\\\":\\\"[secret]\\\",\\\"x\\\":1}"
}

pub fn a_pgp_private_key_block_is_masked_test() {
  let block =
    "a -----BEGIN PGP PRIVATE KEY BLOCK-----\nlQOY\n-----END PGP PRIVATE KEY BLOCK----- b"

  assert mask.text(mask.default, block) == "a [secret] b"
}

pub fn identifiers_loom_and_git_use_survive_test() {
  let digest = string.repeat("ab01", 16)

  assert mask.text(mask.default, digest) == digest
  assert mask.text(mask.default, "git@github.com:a/b") == "git@github.com:a/b"
  assert mask.text(mask.default, "pkg@1.2.3") == "pkg@1.2.3"
  assert mask.text(mask.default, "ask-0123456789ab") == "ask-0123456789ab"
  assert mask.text(mask.default, "entry 01924f7e-3c1a-7abc-8def-0123456789ab")
    == "entry 01924f7e-3c1a-7abc-8def-0123456789ab"
}

pub fn a_private_key_block_is_masked_whole_test() {
  let block =
    "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIEabc\ndef\n-----END RSA PRIVATE KEY-----\nafter"

  assert mask.text(mask.default, block) == "before\n[secret]\nafter"
}

pub fn a_cut_off_key_block_is_masked_to_the_end_test() {
  let text = "x -----BEGIN PRIVATE KEY-----\nMIIEabcdef"

  assert mask.text(mask.default, text) == "x [secret]"
}

pub fn a_jwt_is_masked_test() {
  let token =
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnopqrstuvwxyz0123456789"

  assert !string.contains(mask.text(mask.default, "t " <> token), "eyJ")
}

pub fn long_digit_runs_are_masked_and_known_safe_shapes_are_kept_test() {
  let long_run = string.repeat("q1", 32)

  assert mask.text(mask.default, long_run) == "[secret]"

  // A git commit, a UUID and a long identifier are not credentials.
  let commit = "0123456789abcdef0123456789abcdef01234567"
  let uuid = "01924f7e-3c1a-7abc-8def-0123456789ab"
  let name = "insight_extract_budget_remaining_tokens_left"

  assert mask.text(mask.default, commit) == commit
  assert mask.text(mask.default, uuid) == uuid
  assert mask.text(mask.default, name) == name
}

pub fn emails_are_masked_and_scoped_package_names_are_not_test() {
  assert mask.text(mask.default, "mail a.b+c@example.co.uk now")
    == "mail [email] now"
  assert mask.text(mask.default, "dep @types/node and a@b")
    == "dep @types/node and a@b"
}

pub fn private_addresses_and_names_are_masked_test() {
  assert mask.text(mask.default, "ssh 10.1.2.3 or 192.168.0.9.")
    == "ssh [host] or [host]."
  assert mask.text(mask.default, "tailnet 100.64.0.1 100.200.0.1")
    == "tailnet [host] 100.200.0.1"
  assert mask.text(mask.default, "172.16.0.1 172.32.0.1") == "[host] 172.32.0.1"
  assert mask.text(mask.default, "see https://box.tail1234.ts.net/path")
    == "see https://[host]/path"
  assert mask.text(mask.default, "8.8.8.8 and example.com")
    == "8.8.8.8 and example.com"
}

pub fn policy_names_and_home_are_masked_test() {
  let policy =
    mask.default
    |> mask.with_hosts(["Gilgamesh"])
    |> mask.with_home("/Users/someone")

  assert mask.text(policy, "on gilgamesh.local and gilgamesh")
    == "on [host] and [host]"
  assert mask.text(policy, "/Users/someone/code") == "~/code"
}

pub fn masking_twice_changes_nothing_test() {
  let text = "a sk-abcdefghijklmnopqrstuvwx b a@c.io c 10.0.0.1"
  let once = mask.text(mask.default, text)

  assert mask.text(mask.default, once) == once
}

// Whatever surrounds a secret, the masked text no longer holds it.
pub fn masked_text_never_holds_the_secret_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(300)
    |> qcheck.with_seed(qcheck.seed(sweep_seed))
  let secrets = [
    "sk-live0123456789abcdefABCDEF", "ghp_0123456789abcdefABCDEF0123",
    "AKIA0123456789ABCDEF", "xoxb-0123456789-abcdef",
    "glpat-0123456789abcdefXYZ",
  ]
  let generator =
    qcheck.tuple3(
      qcheck.bounded_int(0, list.length(secrets) - 1),
      qcheck.string(),
      qcheck.string(),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(which, before, after) = drawn
    let secret = case list.drop(secrets, which) {
      [first, ..] -> first
      [] -> ""
    }
    let text = before <> " " <> secret <> " " <> after

    assert !string.contains(mask.text(mask.default, text), secret)
  })
}

// The shapes a secret can appear in, for the generated test below. The text
// around the secret never uses a character the secrets are drawn from, so a
// piece of a secret cannot appear in the output by chance.
const shapes = [
  "password=SECRETVALUE", "PASSWORD=\"SECRETVALUE\"", "PASSWORD='SECRETVALUE'",
  "{\"password\": \"SECRETVALUE\"}", "{\\\"api_key\\\":\\\"SECRETVALUE\\\"}",
  "curl -u alice:SECRETVALUE host", "tool --password SECRETVALUE --x",
  "tool --password=SECRETVALUE --x", "Authorization: Bearer SECRETVALUE",
  "Authorization: Basic SECRETVALUE", "Proxy-Authorization: SECRETVALUE",
  "Cookie: sid=SECRETVALUE; other=1",
  "git clone https://bob:SECRETVALUE@host.io/r",
  "git clone https://:SECRETVALUE@host.io/r",
  "AWS_SECRET_ACCESS_KEY=SECRETVALUE", "DB_PASSWORD=SECRETVALUE",
  "a -----BEGIN PGP PRIVATE KEY BLOCK-----\nSECRETVALUE\n-----END PGP PRIVATE KEY BLOCK----- b",
  "a -----BEGIN RSA PRIVATE KEY-----\nSECRETVALUE\n",
]

fn secret_character() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("Q"), [
    qcheck.return("Z"),
    qcheck.return("X"),
    qcheck.return("7"),
    qcheck.return("9"),
    qcheck.return("%"),
    qcheck.return("^"),
    qcheck.return("~"),
    qcheck.return("!"),
    qcheck.return("*"),
    qcheck.return("."),
  ])
}

fn secret_generator() -> qcheck.Generator(String) {
  qcheck.generic_list(secret_character(), qcheck.bounded_int(2, 40))
  |> qcheck.map(fn(chars) { "Q" <> string.concat(chars) })
}

/// Every window of three characters of a secret.
fn windows(secret: String) -> List(String) {
  let graphemes = string.to_graphemes(secret)

  list.index_map(graphemes, fn(_, i) {
    string.concat(list.take(list.drop(graphemes, i), 3))
  })
  |> list.filter(fn(window) { string.length(window) == 3 })
}

pub fn no_part_of_a_secret_survives_in_any_shape_test() {
  let config =
    qcheck.default_config()
    |> qcheck.with_test_count(600)
    |> qcheck.with_seed(qcheck.seed(sweep_seed + 5))
  let generator =
    qcheck.tuple2(
      qcheck.bounded_int(0, list.length(shapes) - 1),
      secret_generator(),
    )

  qcheck.run(config, generator, fn(drawn) {
    let #(which, secret) = drawn
    let template = case list.drop(shapes, which) {
      [first, ..] -> first
      [] -> ""
    }
    let plain = string.replace(template, "SECRETVALUE", secret)
    // The same shape inside escaped JSON and inside a bash call line.
    let escaped = json.to_string(json.String(plain))
    let call = json.to_string(json.Object([#("command", json.String(plain))]))

    list.each([plain, escaped, "CALL bash " <> call], fn(text) {
      let masked = mask.text(mask.default, text)

      list.each(windows(secret), fn(window) {
        assert !string.contains(masked, window)
      })
    })
  })
}
