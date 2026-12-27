//// What `loomd pair` decides before it runs anything.

import client/pair_cli
import gleam/option.{None, Some}
import gleam/string

pub fn flags_default_to_the_state_directory_and_port_8443_test() {
  assert pair_cli.parse([])
    == Ok(pair_cli.Flags(state_dir: "", config: None, https: 8443))
  assert pair_cli.parse(["--https", "443", "--config", "/a.toml"])
    == Ok(pair_cli.Flags(state_dir: "", config: Some("/a.toml"), https: 443))
  let assert Error(_) = pair_cli.parse(["--https", "0"])
  let assert Error(_) = pair_cli.parse(["--nope"])
}

pub fn a_daemon_on_its_fixed_port_is_published_test() {
  let file = "[daemon]\nbind = \"127.0.0.1:4100\"\n"
  assert pair_cli.plan(Some(file), 4100) == Ok(pair_cli.Publish(4100))
  assert pair_cli.plan(Some(file), 51_000) == Ok(pair_cli.Restart(4100))
}

// Appending must leave a file that parses and that names the port.
pub fn a_file_with_no_daemon_table_is_given_one_test() {
  let file = "[tools]\nnetwork = \"off\"\n"
  let assert Ok(pair_cli.AddBind(addition)) = pair_cli.plan(Some(file), 51_000)
  assert pair_cli.plan(Some(file <> addition), 4100)
    == Ok(pair_cli.Publish(4100))
}

pub fn a_line_the_owner_wrote_is_not_rewritten_test() {
  let assert Ok(pair_cli.SetBind(_)) =
    pair_cli.plan(Some("[daemon]\nui = true\n"), 51_000)
  let assert Ok(pair_cli.SetBind(_)) =
    pair_cli.plan(Some("[daemon]\nbind = \"127.0.0.1:0\"\n"), 51_000)
}

pub fn no_file_is_not_created_test() {
  let assert Error(reason) = pair_cli.plan(None, 4100)
  assert string.contains(reason, "no configuration file")
}

pub fn the_tailnet_name_is_read_without_its_dot_test() {
  assert pair_cli.tailnet_name(
      "{\"Self\":{\"DNSName\":\"box.tail0.ts.net.\"},\"Peer\":{}}",
    )
    == Ok("box.tail0.ts.net")
  let assert Error(_) = pair_cli.tailnet_name("{\"Self\":{\"DNSName\":\"\"}}")
  let assert Error(_) = pair_cli.tailnet_name("not json")
}
