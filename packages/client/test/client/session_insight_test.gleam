//// Tests for the insights machine and the daemon's two places
//// (protocol-change/135, section 9): the machine wakes at the open, acts on a
//// press, and reads and briefs a made-up session through a fake provider; the
//// places are two and a holder's exit frees one. Nothing reads the
//// environment and nothing leaves the machine.

import client/session_insight
import client/session_insight/book
import client/session_insight/cycle
import client/session_insight/slots
import client/session_insight/switch
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import storage/insights
import support/addresses
import support/insight_provider.{Says} as provider
import support/insight_rig as rig
import support/insight_routes as routes
import telemetry/log
import weft/poll

const facts_reply =
  "{\"facts\":[{\"kind\":\"decision\",\"text\":\"The agent chose the made-up cache.\",\"why\":null,\"cites\":[\"r2\"],\"quote\":\"chose the made-up cache\",\"links\":[]}],\"claims\":[]}"

const brief_reply =
  "{\"where\":[{\"text\":\"The cache is chosen.\",\"facts\":[\"f1\"]}],\"decisions\":[],\"results\":[],\"open\":[],\"changes\":[]}"

pub fn a_press_wakes_the_machine_which_reads_and_briefs_the_session_test() {
  let r = rig.open()
  rig.say(r, 1, [
    rig.Person("owner-1", "Olive", "please add a made-up cache"),
    rig.Agent("I chose the made-up cache."),
  ])
  let script = provider.script([Says(facts_reply), Says(brief_reply)])
  let copies = process.new_subject()
  let catalogue = routes.catalogue()
  let name = addresses.new()
  let commits = addresses.new()
  let daemon = routes.daemon(copies)
  let assert Ok(_) =
    session_insight.start(session_insight.Wiring(
      cycle: cycle.Wiring(
        session: r.session,
        writer: rig.writer(r),
        asks: fn() { Ok([]) },
        catalogue:,
        gateway: provider.gateway(script, catalogue),
        home: None,
        secrets: fn() { [] },
        host: daemon,
        clock: fn() { 1_756_001_000_000 },
        pace: book.Pace(..book.default_pace, idle_ms: 0, short_part_chars: 1),
        timeout_ms: 5000,
        logger: log.discard(),
      ),
      name:,
      commits:,
      quiet_ms: 20,
    ))
    as "the machine starts"

  // The open found no switch, so nothing was sent.
  process.sleep(50)
  assert provider.sent(script) == []

  let deps =
    switch.Deps(
      session: r.session,
      writer: rig.writer(r),
      catalogue:,
      host: Some(daemon),
      pressed: fn() { session_insight.pressed(name) },
    )
  let recipient = routes.route(catalogue).recipient
  assert switch.apply(deps, switch.TurnOn(recipient)) == Ok(Nil)

  assert await_current(copies)
  assert list.length(provider.sent(script)) == 2
  rig.close(r)
}

/// Waits for a copy of status current that holds the brief.
fn await_current(copies: process.Subject(insights.Copy)) -> Bool {
  let found =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case process.receive(copies, 0) {
        Ok(copy) if copy.status == insights.Current && copy.covers != None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })

  case found {
    poll.Answered(..) -> True
    poll.Expired | poll.Failed(..) -> False
  }
}

pub fn the_daemon_has_two_places_and_a_holders_exit_frees_one_test() {
  let assert Ok(places) = slots.start(limit: 2) as "the places start"
  let assert Ok(release) = slots.acquire(places, process.self())
    as "the first place"
  let holder = process.spawn_unlinked(fn() { process.sleep_forever() })
  let assert Ok(_) = slots.acquire(places, holder) as "the second place"
  assert result.is_error(slots.acquire(places, process.self()))

  // Giving a place back frees it, and so does the holder's exit.
  release()
  let assert Ok(third) = slots.acquire(places, process.self())
    as "a returned place"
  process.kill(holder)
  let freed =
    poll.until(within: 1000, every: 5, attempt: fn() {
      case slots.acquire(places, process.self()) {
        Ok(give_back) -> poll.Done(give_back)
        Error(Nil) -> poll.Retry
      }
    })
  let assert poll.Answered(value: fourth) = freed as "the exit frees a place"
  third()
  fourth()
}
