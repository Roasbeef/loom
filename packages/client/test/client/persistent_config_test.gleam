//// Validate the absence of implicit limits and strict parsing of both keys.

import client/persistent_config
import gleam/option.{None, Some}
import runtime/persistent
import tom

fn parse(text: String) {
  let assert Ok(doc) = tom.parse(text) as "fixture is TOML"
  persistent_config.from_document(doc)
}

pub fn configured_limits_test() {
  assert parse("") == Ok(persistent.unlimited)
  assert parse("[persistent]\nmax_seconds=10")
    == Ok(persistent.Limits(Some(10), None))
  assert parse("[persistent]\nmax_seconds=20\nmax_tokens=777")
    == Ok(persistent.Limits(Some(20), Some(777)))
  let assert Error(_) = parse("[persistent]\nmax_seconds=0")
    as "zero is invalid"
  let assert Error(_) = parse("[persistent]\nmax_tokens=-1")
    as "negative is invalid"
  let assert Error(_) = parse("[persistent]\nmax_token=1") as "typo is invalid"
}
