//// The Jev key, read once and only when something asks for it.
////
//// Resolving the key can run a `[secrets]` command, and that command may be a
//// password manager that prompts a person. A daemon in which nothing uses Jev
//// should never cause that prompt, yet a feature can need the key after the
//// daemon started: `projects.verdict` with `router` `jev` is a command a person
//// types on a daemon that routes with the model. So the key is resolved by the
//// first use and never again, and every later use gets the same answer.
////
//// ## Why a process
////
//// "Once" across several callers, each in its own task, needs one owner of the
//// answer. The holder is that owner: a `weft/actor` that runs the resolver on
//// the first question, keeps what it found and answers every question after
//// from memory. A second caller that asks while the resolver runs waits in the
//// mailbox and gets the same answer, so the command is not run twice. The
//// resolver runs in the holder and not in the asker, so the project actor, which
//// never asks, is never held by it.
////
//// ## Where the key goes
////
//// The answer is a function that returns the key, as in `client/jev`, so a
//// crash report that prints the holder's state or a reply shows a function and
//// not the key.
////
//// ## Flow
////
//// `start` → `handle` → `ask`
////
//// 1. `start` runs the holder with a resolver and nothing resolved.
//// 2. `handle` answers each question inside the holder. The first one runs the
////    resolver and keeps what it found.
//// 3. `ask` sends a question and waits up to a bound for the answer. A question
////    that is not answered in time is answered "no key" for that caller only,
////    and the holder goes on.

import gleam/erlang/process.{type Subject}
import gleam/option.{type Option, None}
import weft/actor

/// The key behind a function, so it does not print.
pub type Key =
  Option(fn() -> String)

/// What the holder holds: a resolver that has not run, or what it found.
type State {
  Unread(resolve: fn() -> Key)
  Read(key: Key)
}

/// The holder's mailbox.
pub type Message {
  /// A caller wants the key.
  Ask(reply: Subject(Key))
}

/// The holder of one key.
pub opaque type Holder {
  Holder(subject: Subject(Message))
}

/// Starts a holder that has not resolved anything. `resolve` runs inside the
/// holder, at most once, at the first `ask`.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(holder) = jev_key.start(fn() { Some(fn() { "k" }) })
/// ```
pub fn start(resolve: fn() -> Key) -> Result(Holder, actor.StartError) {
  actor.new(Unread(resolve))
  |> actor.on_message(handle)
  |> actor.start
  |> result_of
}

/// The holder of a started actor.
fn result_of(
  started: actor.StartResult(Subject(Message)),
) -> Result(Holder, actor.StartError) {
  case started {
    Ok(running) -> Ok(Holder(subject: running.data))
    Error(failed) -> Error(failed)
  }
}

/// Answers one question, resolving first when nothing has been resolved.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let Ask(reply:) = message

  // The first question runs the resolver, and the answer it gives is the answer
  // to every question after it, a missing key included.
  let resolved = case state {
    Unread(resolve:) -> resolve()
    Read(key:) -> key
  }

  process.send(reply, resolved)
  actor.continue(Read(resolved))
}

/// The key, resolving it first if no caller has asked before. It is `None` when
/// there is no key, and also when the holder did not answer within `within_ms`,
/// which a caller treats as no key for this use.
///
/// ## Examples
///
/// ```gleam
/// // jev_key.ask(holder, 12_000) -> Some(reveal)
/// ```
pub fn ask(holder: Holder, within_ms: Int) -> Key {
  let reply = process.new_subject()
  process.send(holder.subject, Ask(reply:))

  // A reply is the answer, and silence is no key for this caller.
  case process.receive(reply, within_ms) {
    Ok(key) -> key
    Error(Nil) -> None
  }
}
