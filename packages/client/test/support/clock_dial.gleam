//// A clock a test turns by hand, for rules that count minutes.
////
//// The actor under test reads the time from its own process, so the time lives
//// in a small process both can ask.

import gleam/erlang/process.{type Subject}

/// A running clock.
pub opaque type Dial {
  Dial(inbox: Subject(Message))
}

type Message {
  Advance(ms: Int, done: Subject(Nil))
  Read(reply: Subject(Int))
}

/// A clock that shows `at_ms` until it is advanced. It is linked to the test and
/// ends with it.
pub fn start(at_ms: Int) -> Dial {
  let ready = process.new_subject()
  let _pid =
    process.spawn(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      loop(inbox, at_ms)
    })
  let assert Ok(inbox) = process.receive(ready, 5000) as "the clock starts"
  Dial(inbox)
}

/// The time it shows.
pub fn now(dial: Dial) -> Int {
  process.call(dial.inbox, 5000, Read)
}

/// Moves it on, and returns once every later reading has the new time.
pub fn advance(dial: Dial, ms: Int) -> Nil {
  process.call(dial.inbox, 5000, Advance(ms, _))
}

fn loop(inbox: Subject(Message), at_ms: Int) -> Nil {
  // Each message is answered before the next is read, which is what makes
  // `advance` a fence.
  case process.receive_forever(inbox) {
    Read(reply) -> {
      process.send(reply, at_ms)
      loop(inbox, at_ms)
    }
    Advance(ms, done) -> {
      process.send(done, Nil)
      loop(inbox, at_ms + ms)
    }
  }
}
