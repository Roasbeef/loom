//// The key holder: one lookup, kept, and no way for a caller or a resolver to
//// end it. Every wait here is on a message or a monitor, never on a sleep.

import client/jev_key
import gleam/erlang/process
import gleam/option.{None, Some}
import host/bootstrap

// A holder started from a process of its own that the test ends afterwards, so
// a holder that dies in a test does not take the test with it through the link.
fn started(resolve: fn() -> jev_key.Key) -> #(jev_key.Holder, process.Pid) {
  let back = process.new_subject()
  let starter =
    process.spawn_unlinked(fn() {
      let assert Ok(holder) = jev_key.start(resolve, within: 5000)
        as "the holder starts"
      process.send(back, holder)
      process.sleep_forever()
    })
  let assert Ok(holder) = process.receive(back, 5000) as "the holder started"
  #(holder, starter)
}

// A key that is the text it is built from.
fn key(text: String) -> jev_key.Key {
  Some(fn() { text })
}

fn revealed(answer: jev_key.Key) -> String {
  case answer {
    Some(reveal) -> reveal()
    None -> "no key"
  }
}

// A resolver that reports each run, then waits at a gate the test opens. The
// gate is made in the resolver's own process, which is the only one that can
// receive from it, and handed to the test.
fn gated(
  entered: process.Subject(process.Subject(Nil)),
  ran: process.Subject(Nil),
  answer: jev_key.Key,
) -> fn() -> jev_key.Key {
  fn() {
    let gate = process.new_subject()
    process.send(entered, gate)
    let _ = process.receive(gate, 5000)
    process.send(ran, Nil)
    answer
  }
}

pub fn two_callers_during_one_lookup_get_one_answer_from_one_run_test() {
  let entered = process.new_subject()
  let ran = process.new_subject()
  let answers = process.new_subject()
  let #(holder, starter) = started(gated(entered, ran, key("k")))
  let _ =
    process.spawn_unlinked(fn() {
      process.send(answers, revealed(jev_key.ask(holder, 5000)))
    })

  // The lookup is under way and waiting at its gate.
  let assert Ok(gate) = process.receive(entered, 5000)
  let _ =
    process.spawn_unlinked(fn() {
      process.send(answers, revealed(jev_key.ask(holder, 5000)))
    })
  process.send(gate, Nil)
  assert process.receive(answers, 5000) == Ok("k")
  assert process.receive(answers, 5000) == Ok("k")

  // One run, and no second lookup was started for the second caller.
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  assert process.receive(entered, 0) == Error(Nil)
  process.kill(starter)
}

pub fn a_caller_that_gives_up_does_not_stop_the_lookup_being_kept_test() {
  let entered = process.new_subject()
  let ran = process.new_subject()
  let #(holder, starter) = started(gated(entered, ran, key("k")))
  let patient = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(patient, revealed(jev_key.ask(holder, 1)))
    })

  // The first caller leaves while the lookup waits at its gate.
  let assert Ok(gate) = process.receive(entered, 5000)
  assert process.receive(patient, 5000) == Ok("no key")
  process.send(gate, Nil)

  // The lookup finishes for nobody, and the next caller finds its answer.
  assert revealed(jev_key.ask(holder, 5000)) == "k"
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  process.kill(starter)
}

pub fn a_no_key_answer_is_kept_and_not_looked_up_again_test() {
  let ran = process.new_subject()
  let #(holder, starter) =
    started(fn() {
      process.send(ran, Nil)
      None
    })
  assert jev_key.ask(holder, 5000) == None
  assert jev_key.ask(holder, 5000) == None
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  process.kill(starter)
}

pub fn a_dead_holder_answers_no_key_at_once_test() {
  let #(holder, starter) = started(fn() { key("k") })
  let assert Ok(owner) = jev_key.owner(holder)
  let monitor = process.monitor(owner)
  process.kill(owner)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)

  // The caller is willing to wait a minute and does not.
  let before = bootstrap.monotonic_time_ms()
  assert jev_key.ask(holder, 60_000) == None
  assert bootstrap.monotonic_time_ms() - before < 5000
  process.kill(starter)
}

pub fn a_resolver_that_crashes_is_no_key_and_does_not_end_the_holder_test() {
  let ran = process.new_subject()
  let #(holder, starter) =
    started(fn() {
      process.send(ran, Nil)
      panic as "the resolver crashed"
    })
  let assert Ok(owner) = jev_key.owner(holder)

  // The crash is the answer "no key", it is kept, and the holder still stands.
  assert jev_key.ask(holder, 5000) == None
  assert jev_key.ask(holder, 5000) == None
  assert process.is_alive(owner)
  assert process.receive(ran, 0) == Ok(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  process.kill(starter)
}
