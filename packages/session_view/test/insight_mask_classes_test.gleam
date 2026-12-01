//// Classes of secret read through the whole `mask.text`, with the default
//// policy: elements, indexed keys, tables, registry logins, netrc entries,
//// wallet seeds and sentences, and the lines that look like them and must stay.

import gleam/list
import gleam/string
import session_view/insight/mask

/// Pairs of an input and the exact output `mask.text` must give.
fn hidden() -> List(#(String, String)) {
  [
    #("<password>hunter2xyz</password>", "<password>[secret]</password>"),
    #(
      "<db password=\"x1y2z3\" host=\"h\">",
      "<db password=\"[secret]\" host=\"h\">",
    ),
    #(
      "os.environ[\"DB_PASSWORD\"] = \"hunter2xyz\"",
      "os.environ[\"DB_PASSWORD\"] = \"[secret]\"",
    ),
    #(
      "JEV_API_KEY = { value = \"q7Zk29dLm4Xp\" }",
      "JEV_API_KEY = { value = \"[secret]\" }",
    ),
    #(
      "{\"password\": {\"a\": \"b1c2\", \"n\": 5}}",
      "{\"password\": {\"a\": \"[secret]\", \"n\": 5}}",
    ),
    #("sshpass -p 'hunter2xyz' ssh host", "sshpass -p '[secret]' ssh host"),
    #("sshpass -p hunter2xyz ssh host", "sshpass -p [secret] ssh host"),
    #(
      "docker login -u bob -p hunter2xyz reg.test",
      "docker login -u bob -p [secret] reg.test",
    ),
    #(
      "podman login -p hunter2xyz reg.test",
      "podman login -p [secret] reg.test",
    ),
    #(
      "helm registry login -p hunter2xyz r.io",
      "helm registry login -p [secret] r.io",
    ),
    #(
      "machine h.test login bob password hunter2xyz",
      "machine h.test login bob password [secret]",
    ),
    #(
      "machine h.test\n  login bob\n  password hunter2xyz\n",
      "machine h.test\n  login bob\n  password [secret]\n",
    ),
    #(
      "seed phrase: abandon ability able about above absent",
      "seed phrase: [secret]",
    ),
    #(
      "Mnemonic:\n1. abandon\n2. ability\n3. able\n\nnext paragraph",
      "Mnemonic:\n[secret]\n[secret]\n[secret]\n\nnext paragraph",
    ),
    #(
      "---------------BEGIN LND CIPHER SEED---------------\n 1. ability  2. able\n 3. about\n---------------END LND CIPHER SEED-----------------\nnext",
      "---------------BEGIN LND CIPHER SEED---------------\n[secret]\n[secret]\n---------------END LND CIPHER SEED-----------------\nnext",
    ),
    #(
      "abandon ability able about above absent absorb abstract absurd abuse access accident",
      "[secret]",
    ),
    #(
      "1. abandon 2. ability 3. able 4. about 5. above 6. absent 7. absorb 8. abstract 9. absurd 10. abuse 11. access 12. accident",
      "[secret]",
    ),
    #("The password is hunter2xyz.", "The password is [secret]."),
    #(
      "the password was changed to Tr0ub4dor&3",
      "the password was changed to [secret]",
    ),
    #("password of \"hunter two\"", "password of \"[secret]\""),
    #(
      "api_key_env = \"sk-abcdefghijklmnopqrstuvwxyz0123\"",
      "api_key_env = \"[secret]\"",
    ),
    // Shapes that were already masked, and stay masked.
    #("rcpassword=abc123", "rcpassword=[secret]"),
    #("rpcauth=user:salt$hashvalue123", "rpcauth=[secret]"),
    #("X-Api-Key: abcdef123456", "X-Api-Key: [secret]"),
    #(
      "https://x.test/cb?access_token=abc123def456&client_secret=zzz999&ok=1",
      "https://x.test/cb?access_token=[secret]&client_secret=[secret]&ok=1",
    ),
    #("PGPASSWORD=hunter2xyz psql db", "PGPASSWORD=[secret] psql db"),
    #(
      "mongodb+srv://app:p%40ss%3Aword@cluster0.x.mongodb.net/db",
      "mongodb+srv://[secret]@cluster0.x.mongodb.net/db",
    ),
    #(
      "const cfg = { password: 'hunter2xyz', user: 'bob' }",
      "const cfg = { password: '[secret]', user: 'bob' }",
    ),
    #(
      "-----BEGIN RSA PRIVATE KEY-----\nMIIEabc\n-----END RSA PRIVATE KEY-----",
      "[secret]",
    ),
    #(
      "-----BEGIN PGP PRIVATE KEY BLOCK-----\nlQdGBF\n-----END PGP PRIVATE KEY BLOCK-----",
      "[secret]",
    ),
  ]
}

/// Lines that are not secrets and must not change.
fn kept() -> List(String) {
  [
    "type Password = String", "if token == nil {", "if token != nil {",
    "if a_token <= 5 {", "x =~ password", "api_key_env = \"JEV_API_KEY\"",
    "secret_file = \"/run/secrets/db\"", "token_path: /var/run/token",
    "JEV_API_KEY = { command = [\"op\", \"read\", \"op://vault/item/field\"] }",
    "docker login --password-stdin reg.test", "mkdir -p /tmp/x",
    "ssh -p 2222 host", "docker run -p 8080:80 img",
    "password hunter2 is not netrc", "the seeded random test", "the seed is 42",
    "fixed seed: 13", "The password is wrong", "the secret is safe",
    "mnemonic: 42", "fn auth(token: String, next: Int)",
  ]
}

pub fn every_new_class_is_hidden_through_the_whole_text_pass_test() {
  let wrong =
    list.filter_map(hidden(), fn(pair) {
      let got = mask.text(mask.default, pair.0)

      case got == pair.1 {
        True -> Error(Nil)
        False -> Ok(string.inspect(pair.0) <> " gave " <> string.inspect(got))
      }
    })

  assert wrong == []
}

pub fn every_look_alike_line_is_kept_through_the_whole_text_pass_test() {
  let wrong =
    list.filter_map(kept(), fn(line) {
      let got = mask.text(mask.default, line)

      case got == line {
        True -> Error(Nil)
        False -> Ok(string.inspect(line) <> " gave " <> string.inspect(got))
      }
    })

  assert wrong == []
}

pub fn a_pointer_that_is_itself_secret_shaped_is_masked_test() {
  assert mask.text(
      mask.default,
      "secret_name = \"sk-abcdefghijklmnopqrstuvwxyz0123\"",
    )
    == "secret_name = \"[secret]\""
}

pub fn a_twelve_word_line_with_a_capital_or_punctuation_is_prose_test() {
  let capital =
    "Abandon ability able about above absent absorb abstract absurd abuse access accident"
  let comma =
    "abandon, ability able about above absent absorb abstract absurd abuse access accident"
  let eleven =
    "abandon ability able about above absent absorb abstract absurd abuse access"

  assert mask.text(mask.default, capital) == capital
  assert mask.text(mask.default, comma) == comma
  assert mask.text(mask.default, eleven) == eleven
}

pub fn a_seed_list_ends_at_a_blank_line_test() {
  assert mask.text(mask.default, "seed words: a1 b2\nc3 d4\n\nnote: c3")
    == "seed words: [secret]\n[secret]\n\nnote: c3"
}

pub fn a_hex_digest_is_kept_unless_a_hard_word_names_it_test() {
  let digest = string.repeat("0123456789abcdef", 4)
  let commit = "0123456789abcdef0123456789abcdef01234567"

  assert mask.text(mask.default, "sha256 " <> digest) == "sha256 " <> digest
  assert mask.text(mask.default, "commit " <> commit) == "commit " <> commit
  assert mask.text(mask.default, "secret=" <> digest) == "secret=[secret]"
}

pub fn a_private_key_block_is_masked_whatever_its_label_test() {
  let body = "\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n"

  list.each(
    [
      "RSA PRIVATE KEY",
      "EC PRIVATE KEY",
      "PRIVATE KEY",
      "PGP PRIVATE KEY BLOCK",
    ],
    fn(label) {
      let block =
        "-----BEGIN "
        <> label
        <> "-----"
        <> body
        <> "-----END "
        <> label
        <> "-----"

      assert mask.text(mask.default, "before " <> block <> " after")
        == "before [secret] after"
    },
  )
}

pub fn a_value_in_quotes_is_masked_to_its_end_or_to_the_search_limit_test() {
  let within = "password=\"" <> string.repeat("ab ", 1000) <> "\" tail"
  let beyond = "password=\"" <> string.repeat("a b ", 3000) <> "\" tail"

  // Up to the limit the whole value is masked, and past it the first 8,192
  // characters are masked and the rest of a long line is left.
  assert mask.text(mask.default, within) == "password=\"[secret]\" tail"
  assert string.starts_with(
    mask.text(mask.default, beyond),
    "password=\"[secret]\"",
  )
  assert string.length(mask.text(mask.default, beyond)) < 5000
}

pub fn a_user_flag_masks_what_curl_and_its_kin_take_as_a_login_test() {
  assert mask.text(mask.default, "curl -u alice:hunter2 https://x.test")
    == "curl -u [secret] https://x.test"
  assert mask.text(mask.default, "wget --user alice:hunter2 u")
    == "wget --user [secret] u"
  assert mask.text(mask.default, "ls -u alice") == "ls -u alice"
}

pub fn an_lnd_rpc_password_is_a_hard_word_test() {
  assert mask.text(mask.default, "bitcoind.rpcpass=hunter2xyz")
    == "bitcoind.rpcpass=[secret]"
  assert mask.text(mask.default, "lnd --bitcoind.rpcpass=hunter2xyz --x")
    == "lnd --bitcoind.rpcpass=[secret] --x"
  assert mask.text(mask.default, "rpcpass = hunter2xyz") == "rpcpass = [secret]"
  assert mask.text(mask.default, "rpcpass=\"hunter2xyz\"")
    == "rpcpass=\"[secret]\""
}

pub fn identifiers_that_hold_rpcpass_are_not_values_test() {
  list.each(
    [
      "rpcpass_test.go passed", "ok rpcpass_test 0.2s", "fn rpcpass_check(x)",
      "RpcPassTest", "see rpcpass docs",
    ],
    fn(line) {
      assert mask.text(mask.default, line) == line
    },
  )
}

pub fn a_netrc_password_needs_a_machine_before_it_test() {
  assert mask.text(mask.default, "login bob password hunter2xyz")
    == "login bob password hunter2xyz"
  assert mask.text(mask.default, "machine x\n\nlogin bob password hunter2xyz")
    == "machine x\n\nlogin bob password hunter2xyz"
}
