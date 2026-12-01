//// The listed masking examples, each with the output it must give. Eighteen
//// hide a secret and ten ordinary lines stay as they are.

import gleam/list
import gleam/string
import session_view/insight/mask

/// Pairs of an input and the exact output `mask.text` must give, with the default policy.
fn hidden() -> List(#(String, String)) {
  [
    #("password = \"hunter2\"", "password = \"[secret]\""),
    #("api_key = \"abc123def456ghi\"", "api_key = \"[secret]\""),
    #("api_key = 'abc123def456ghi'", "api_key = '[secret]'"),
    #("password := \"hunter2\"", "password := \"[secret]\""),
    #("password = hunter2\n", "password = [secret]\n"),
    #("password=hunter2", "password=[secret]"),
    #("password: hunter2", "password: [secret]"),
    #("{\"password\": \"p;a&b|c\"}", "{\"password\": \"[secret]\"}"),
    #("DB_PASSWORD=p&ss;word9\n", "DB_PASSWORD=[secret]\n"),
    #("DB_PASS=hunter2xyz", "DB_PASS=[secret]"),
    #("mysql --password hunter2 db", "mysql --password [secret] db"),
    #("curl -u alice:hunter2 https://x.test", "curl -u [secret] https://x.test"),
    #(
      "-d '{\\\"password\\\": \\\"hunter2\\\"}'",
      "-d '{\\\"password\\\": \\\"[secret]\\\"}'",
    ),
    #("Authorization: Basic dXNlcjpwYXNz\n", "Authorization: [secret]\n"),
    #(
      "Authorization: Bearer abc.def.ghi\r\nX: y",
      "Authorization: [secret]\r\nX: y",
    ),
    #("postgres://app:s3cretpw@db:5432/x", "postgres://[secret]@db:5432/x"),
    #("redis://:hunter2@localhost", "redis://[secret]@localhost"),
    #("password:\n  hunter2xyz\n", "password:\n  [secret]\n"),
  ]
}

fn kept() -> List(String) {
  [
    "\"max_tokens\": 4096,", "{\"total_tokens\":1234}",
    "git push -u origin main", "unexpected token: ')'",
    "fn auth(token: String, next: Int)", "http://localhost:4873/@scope/pkg",
    "grep -n 'password=' file.go and the rest",
    "commit 0123456789abcdef0123456789abcdef01234567",
    "391 provider tests passed at 92e4df8", "token = lexer.next()",
  ]
}

pub fn every_listed_secret_is_hidden_test() {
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

pub fn every_listed_ordinary_line_is_kept_test() {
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

pub fn yaml_block_scalars_are_masked_test() {
  assert mask.text(
      mask.default,
      "password: |\n  line one\n  line two\nnext: x\n",
    )
    == "password: |\n  [secret]\nnext: x\n"
  assert mask.text(
      mask.default,
      "password: >-\n  line one\n  line two\nnext: x\n",
    )
    == "password: >-\n  [secret]\nnext: x\n"
  assert mask.text(mask.default, "a:\n  password:\n    deep\n  other: 1\n")
    == "a:\n  password:\n    [secret]\n  other: 1\n"
}

pub fn the_shell_directory_and_keys_that_are_not_credentials_survive_test() {
  assert mask.text(mask.default, "PWD=/some/path") == "PWD=/some/path"
  assert mask.text(mask.default, "PRIMARY_KEY=id") == "PRIMARY_KEY=id"
  assert mask.text(mask.default, "FOREIGN_KEY: owner_id")
    == "FOREIGN_KEY: owner_id"
  assert mask.text(mask.default, "map_key = x") == "map_key = x"
  assert mask.text(mask.default, "ENCRYPTION_KEY=abc")
    == "ENCRYPTION_KEY=[secret]"
  assert mask.text(mask.default, "SIGNING_KEY=abc") == "SIGNING_KEY=[secret]"
}

pub fn flags_take_values_only_where_they_should_test() {
  assert mask.text(mask.default, "tool --no-password x")
    == "tool --no-password x"
  assert mask.text(mask.default, "mysql -phunter2 db") == "mysql -p[secret] db"
  assert mask.text(mask.default, "ls -phunter2") == "ls -phunter2"
  assert mask.text(mask.default, "ls -u alice:x") == "ls -u [secret]"
  assert mask.text(mask.default, "curl --user alice x")
    == "curl --user [secret] x"
  assert mask.text(mask.default, "tool --password=hunter2 x")
    == "tool --password=[secret] x"
}

pub fn a_hard_value_that_is_a_declared_type_is_kept_test() {
  assert mask.text(mask.default, "fn new(password: String, n: Int)")
    == "fn new(password: String, n: Int)"
  assert mask.text(mask.default, "secret: fn(Int) -> Nil")
    == "secret: fn(Int) -> Nil"
  // Any other word is masked: the list of types is short on purpose.
  assert mask.text(mask.default, "password: Widget,") == "password: [secret],"
}

pub fn userinfo_ends_at_the_first_slash_test() {
  assert mask.text(mask.default, "https://host.io/path@name")
    == "https://host.io/path@name"
  assert mask.text(mask.default, "ssh://git@host.io/r") == "ssh://git@host.io/r"
  assert mask.text(
      mask.default,
      "https://Q9ZXQ9ZXQ9ZXQ9ZXQ9ZXQ9ZXQ9ZXQ9ZXQ9ZX1234@host.io/r",
    )
    == "https://[secret]@host.io/r"
}
