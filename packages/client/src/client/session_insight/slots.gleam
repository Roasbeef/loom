//// The daemon's two places for insight requests: at most two are out at once
//// across every session (protocol-change/135, section 9).
////
//// ## Flow
////
//// `start` → `acquire` → `handle`
////
//// 1. `start` runs the one process that counts the places. The daemon starts
////    it once.
//// 2. `acquire` takes a place for a process, or is refused when both are
////    held, and answers the function that gives it back.
//// 3. `handle` frees a place when it is given back, or when the process that
////    holds it exits, so a request task that crashes or is killed frees its
////    place without saying so.
////
//// A session runs one request at a time by itself; this process only counts
//// across sessions, which no session can see.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/otp/actor.{type StartError}
import gleam/result
import weft/actor as weft_actor

/// How long a caller waits for the counter, in milliseconds.
const wait_ms = 1000

/// The counter.
pub opaque type Slots {
  Slots(subject: Subject(Message))
}

/// What the counter is asked.
pub opaque type Message {
  Acquire(holder: Pid, reply: Subject(Result(Monitor, Nil)))
  Release(Monitor)
  Exited(Monitor)
}

type State {
  State(limit: Int, held: Dict(Monitor, Pid), inbox: Subject(Message))
}

/// Starts a counter of `limit` places, linked to the caller.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(places) = slots.start(limit: 2)
/// ```
pub fn start(limit limit: Int) -> Result(Slots, StartError) {
  weft_actor.new_with_initialiser(wait_ms, fn(inbox) {
    let selector =
      process.new_selector()
      |> process.select(inbox)
      |> process.select_monitors(fn(down) { Exited(down.monitor) })

    weft_actor.initialised(State(limit, dict.new(), inbox))
    |> weft_actor.selecting(selector)
    |> weft_actor.returning(inbox)
    |> Ok
  })
  |> weft_actor.on_message(handle)
  |> weft_actor.start
  |> result.map(fn(started) { Slots(started.data) })
}

/// Takes a place for `holder`, answering the function that gives it back, or
/// refuses when none is free or the counter does not answer.
///
/// ## Examples
///
/// ```gleam
/// // slots.acquire(places, process.self())
/// ```
pub fn acquire(slots: Slots, holder: Pid) -> Result(fn() -> Nil, Nil) {
  let reply = process.new_subject()
  process.send(slots.subject, Acquire(holder, reply))
  use taken <- result.try(
    process.receive(reply, wait_ms) |> result.replace_error(Nil),
  )
  use place <- result.map(taken)

  fn() { process.send(slots.subject, Release(place)) }
}

/// Takes, gives back or reclaims a place.
fn handle(state: State, message: Message) -> weft_actor.Next(State, Message) {
  case message {
    Acquire(holder:, reply:) -> {
      let #(state, answer) = taken(state, holder)
      process.send(reply, answer)
      weft_actor.continue(state)
    }
    Release(place) -> {
      process.demonitor_process(place)
      weft_actor.continue(freed(state, place))
    }

    // A holder that exited gave its place back by exiting.
    Exited(place) -> weft_actor.continue(freed(state, place))
  }
}

/// A place taken when one is free, watched so the holder's exit frees it.
fn taken(state: State, holder: Pid) -> #(State, Result(Monitor, Nil)) {
  // A full counter refuses without watching anyone.
  case dict.size(state.held) < state.limit {
    False -> #(state, Error(Nil))
    True -> {
      let place = process.monitor(holder)
      #(State(..state, held: dict.insert(state.held, place, holder)), Ok(place))
    }
  }
}

/// The count without one place.
fn freed(state: State, place: Monitor) -> State {
  State(..state, held: dict.delete(state.held, place))
}
