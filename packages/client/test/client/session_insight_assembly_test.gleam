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
import client/session_insight/control
import client/session_insight/erase
import client/session_insight/host as insight_host
import client/session_insight/seam as insight_seam
import client/session_insight/sources
import client/session_insight/store
import client/session_insight/switch
import core/clock
import core/ids
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/secret
import session_view/insight/fact
import session_view/insight/progress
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

/// The seam's other two questions reach the session's own store: the records
/// behind a stored fact are read under the daemon's secrets, and a deletion
/// removes the fact so that the same id is no longer found.
pub fn the_seam_reads_a_source_and_erases_through_the_real_assembly_test() {
  let script = provider.script([])
  let wiring =
    insight_host.Wiring(
      secret_names: ["FIXTURE_KEY", "VAULT_VALUE"],
      host: Some(routes.daemon(process.new_subject())),
    )
  let #(prepared, instance) = opened(settings(script, wiring), 43)
  let session = instance.runtime.session
  rig.say(rig.Rig(session, instance.runtime), 1, long_turns())

  // Insights are stored, as a pressed session would, and switched off again so
  // that no cycle reads the session while it is asked.
  let recipient = routes.route(routes.catalogue()).recipient
  let assert Ok(empty) = store.cells(session) as "an empty session reads"
  let assert Ok(on) =
    store.switched_on(
      empty,
      control.Approved(recipient:, custody: ""),
      ids.entry_id_to_string(rig.entry_id(2)),
    )
    as "enable is built"
  let assert Ok(Nil) =
    store.commit(rig.writer(rig.Rig(session, instance.runtime)), on)
    as "enable commits"
  assert insight_seam.press(instance.insights, switch.TurnOff) == Ok(Nil)

  let assert Ok(held) = store.cells(session) as "the cells read"
  let assert Some(state) = held.progress as "the state"
  let assert Ok(end) =
    progress.add_end(
      state.value,
      progress.End(ids.entry_id_to_string(rig.entry_id(2)), 2, 2),
    )
    as "an end is added"
  let assert Ok(part) =
    store.part(
      [
        fact.Fact(
          n: 1,
          kind: fact.Decision,
          says: fact.Says("made-up decision", None),
          basis: fact.FromClaim,
          cites: [ids.entry_id_to_string(rig.entry_id(2))],
          quote: "made-up quote",
          links: [],
          at: 1,
        ),
      ],
      [],
      end,
      state.seq,
    )
    as "the part is built"
  let assert Ok(Nil) =
    store.commit(rig.writer(rig.Rig(session, instance.runtime)), part)
    as "the part commits"

  // The cited agent message is read back with the daemon's secret masked.
  let assert Ok([shown]) = insight_seam.source(instance.insights, "f1")
    as "the source reads"
  assert string.contains(shown.text, "The vault holds [secret]")
  assert !string.contains(shown.text, sentinel)
  assert insight_seam.source(instance.insights, "f2") == Error(sources.NotFound)

  // A deletion removes the fact, and the id is then not found.
  let assert Ok(erase.Erased(..)) = insight_seam.erase(instance.insights)
  assert insight_seam.source(instance.insights, "f1") == Error(sources.NotFound)
  closed(prepared)
}
