//// Tests for `client/session_insight/secrets`: which names a session's
//// configuration looks secrets up by, and that reading their values runs no
//// `[secrets]` command (protocol-change/135, section 10c, tests 21 and 22).
//// Every value here is made up, and no test reads the real environment.

import client/catalog
import client/secrets as secret_table
import client/session_insight/secrets
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option
import gleam/string
import provider/secret
import session_view/insight/mask

const catalogue_text =
  "
[models.alpha]
dialect = \"openai\"
base_url = \"https://fixture.invalid/v1\"
api_key_env = \"ALPHA_KEY\"
model_id = \"fixture-alpha\"
context_window = 1000
max_output_tokens = 100

[mcp.stdio]
command = [\"/bin/false\"]
api_key_env = \"STDIO_KEY\"

[mcp.remote]
url = \"https://mcp.invalid/sse\"
auth = \"bearer\"
api_key_env = \"BEARER_KEY\"

[mcp.node]
url = \"https://node.invalid/sse\"
auth = \"macaroon\"
api_key_env = \"MACAROON_KEY\"

[roles]
main = [\"alpha\"]
"

fn catalogue() -> catalog.Catalog {
  let assert Ok(parsed) = catalog.parse(catalogue_text)
    as "the fixture catalogue parses"
  parsed
}

pub fn every_holder_of_a_name_is_looked_up_once_test() {
  let names =
    secrets.names(
      [secret_table.Entry("VAULT_KEY", secret_table.Command(["x"]))],
      catalogue(),
      tools_env: ["TOOL_KEY", "ALPHA_KEY"],
      also: ["JEV_KEY", ""],
    )

  list.each(
    [
      "VAULT_KEY", "ALPHA_KEY", "STDIO_KEY", "BEARER_KEY", "MACAROON_KEY",
      "TOOL_KEY", "JEV_KEY",
    ],
    fn(name) {
      assert list.contains(names, name)
    },
  )
  assert list.length(names) == list.length(list.unique(names))
  assert !list.contains(names, "")
}

pub fn a_secrets_command_runs_once_and_never_for_masking_test() {
  let ran = process.new_subject()
  let entries = [
    secret_table.Entry("VAULT_KEY", secret_table.Command(["vault"])),
  ]
  let #(resolved, _failures) =
    secret_table.resolve(entries, running: counting(ran), within: 100)
  let store = secret_table.store(resolved, beneath: secret.from_list([]))
  let read =
    secrets.values(
      store,
      secrets.names(entries, catalogue(), tools_env: [], also: []),
    )

  list.each(list.repeat(Nil, 10), fn(_) {
    assert read() == ["made-up-sentinel-value-0001"]
  })

  // The one run is the one resolution at the open.
  let assert Ok(Nil) = process.receive(ran, 100) as "the open ran the command"
  assert process.receive(ran, 50) == Error(Nil)

  let assert Ok(on) = mask.sending([], option.None, read())
  assert !string.contains(
    mask.text(mask.policy_of(on), "key=made-up-sentinel-value-0001 done"),
    "made-up-sentinel",
  )
}

/// A runner that answers a made-up value and records that it ran.
fn counting(ran: Subject(Nil)) -> secret_table.Runner {
  fn(_argv, _timeout) {
    process.send(ran, Nil)
    Ok(secret_table.Capture(status: 0, output: "made-up-sentinel-value-0001\n"))
  }
}
