//// Masking: each shape it masks, each shape it must keep, and the property
//// that masked text never holds the secret that was put in.

import gleam/list
import gleam/option.{Some}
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
    == "Authorization: Bearer [secret]"
}

pub fn a_credential_word_alone_masks_nothing_test() {
  assert mask.text(mask.default, "the token is valid") == "the token is valid"
  assert mask.text(mask.default, "password: short") == "password: short"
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
  let loom_token = string.repeat("a1", 32)

  assert mask.text(mask.default, loom_token) == "[secret]"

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
  let policy = mask.Policy(hosts: ["Gilgamesh"], home: Some("/Users/someone"))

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
