//// The insights machine inside a real session assembly (protocol-change/135,
//// section 9 and test 11): with no daemon part nothing starts and nothing can
//// be turned on, and with one a pressed session is read and sent, masked, to
//// the fake provider. The settings are the owned assembly's, with every
//// secret and the provider replaced by made-up ones, so nothing reads the
//// environment and nothing leaves the machine.

import client/internal/instance_host as host
import client/internal/instance_owner as custody
import client/owned_assembly_test
import client/serve
import client/session_insight/host as insight_host
import client/session_insight/seam as insight_seam
import client/session_insight/switch
import core/clock
import core/ids
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string
import provider/secret
import storage/insights
import support/insight_provider.{Says} as provider
import support/insight_rig as rig
import support/insight_routes as routes
import telemetry/log
import weft/poll

const sentinel = "plum orchard lantern 7"

const facts_reply = "{\"facts\":[],\"claims\":[]}"

/// Assembly settings over the made-up route, with the given daemon part.
fn settings(
  script: provider.Script,
  wiring: insight_host.Wiring,
) -> serve.Settings {
  let catalogue = routes.catalogue()
  serve.Settings(
    ..owned_assembly_test.settings(),
    catalog: catalogue,
    gateway: provider.gateway(script, catalogue),
    secrets: secret.from_list([
      #("FIXTURE_KEY", provider.key),
      #("VAULT_VALUE", sentinel),
    ]),
    insights: wiring,
  )
}

/// Assembles one session under custody, as the daemon does.
fn opened(settings: serve.Settings, seed: Int) {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed:))
  let results = process.new_subject()
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        serve.assemble_owned(settings, id, log.discard(), owner)
      },
      fatal: serve.instance_children,
      results:,
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
    as "ownership is prepared"
  host.begin(prepared)
  let assert Ok(Ok(instance)) = process.receive(results, 10_000)
    as "the session assembles"
  #(prepared, instance)
}

/// Closes an assembled session through its custody.
fn closed(prepared) -> Nil {
  assert host.close(prepared, within_ms: 5000) == custody.Closed
}

/// Several long turns, so a full part waits to be read at once.
fn long_turns() -> List(rig.Said) {
  list.repeat(Nil, 4)
  |> list.index_map(fn(_, turn) {
    let filler =
      string.repeat("made-up filler " <> int.to_string(turn) <> " words. ", 150)
    [
      rig.Person(
        "owner-1",
        "Olive",
        "turn " <> int.to_string(turn) <> " " <> filler,
      ),
      rig.Agent("The vault holds " <> sentinel <> ". " <> filler),
    ]
  })
  |> list.flatten
}

pub fn with_no_daemon_part_nothing_starts_and_nothing_can_be_turned_on_test() {
  let script = provider.script([])
  let configured = settings(script, insight_host.unwired)
  let #(prepared, instance) = opened(configured, 41)
  rig.say(rig.Rig(instance.runtime.session, instance.runtime), 1, long_turns())
  let recipient = routes.route(routes.catalogue()).recipient

  assert insight_seam.press(instance.insights, switch.TurnOn(recipient))
    == Error(switch.Unavailable)
  assert insight_seam.press(instance.insights, switch.TurnOff) == Ok(Nil)
  process.sleep(100)
  assert provider.sent(script) == []
  closed(prepared)
}

pub fn a_pressed_session_is_read_and_sent_masked_test() {
  let script = provider.script([Says(facts_reply)])
  let copies = process.new_subject()
  let wiring =
    insight_host.Wiring(
      secret_names: ["FIXTURE_KEY", "VAULT_VALUE"],
      host: Some(routes.daemon(copies)),
    )
  let #(prepared, instance) = opened(settings(script, wiring), 42)
  rig.say(rig.Rig(instance.runtime.session, instance.runtime), 1, long_turns())

  // Before the press nothing is sent and no copy is written.
  process.sleep(100)
  assert provider.sent(script) == []
  assert process.receive(copies, 0) == Error(Nil)

  let recipient = routes.route(routes.catalogue()).recipient
  assert insight_seam.press(instance.insights, switch.TurnOn(recipient))
    == Ok(Nil)
  let sent =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case provider.sent(script) {
        [first, ..] -> poll.Done(first)
        [] -> poll.Retry
      }
    })
  let assert poll.Answered(value: first) = sent as "a request is sent"
  assert string.contains(first, "<records>")
  assert string.contains(first, "The vault holds [secret]")
  assert !string.contains(first, sentinel)

  let assert Ok(copy) = process.receive(copies, 1000) as "a copy is written"
  assert copy.status != insights.Off
  closed(prepared)
}
