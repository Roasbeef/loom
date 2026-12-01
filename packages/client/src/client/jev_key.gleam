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
//// resolver runs for the holder and not for the asker, so the project actor,
//// which never asks, is never held by it.
////
//// ## A lookup that finds no key is kept
////
//// The answer is kept whatever it is. A lookup that found no key, for example
//// because a password manager was locked when it ran, stays "no key" until the
//// daemon restarts: nothing asks the command again, so a person who unlocks the
//// manager later restarts the daemon to have the key read. A caller that gave up
//// waiting does not change this, since the holder finishes the lookup and keeps
//// its answer for the next caller.
////
//// ## A resolver that crashes
////
//// The holder is linked to the process that started it, and the daemon does not
//// trap exits, so a crash in the holder would end the daemon. The resolver, and
//// any log line it writes, therefore run in a `weft` task under a deadline. A
//// resolver that crashes or overruns is the answer "no key", which is kept like
//// any other, and the holder is not touched.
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
////    resolver in a task and keeps what it found.
//// 3. `ask` sends a question and waits up to a bound for the answer. A question
////    that is not answered in time, or whose holder is gone, is answered "no
////    key" for that caller only.

import broker/internal/call
import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{type Option, None}
import weft
import weft/actor

/// The key behind a function, so it does not print.
pub type Key =
  Option(fn() -> String)

/// What the holder holds: a resolver that has not run, or what it found.
type State {
  Unread(resolve: fn() -> Key, within_ms: Int)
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

/// Starts a holder that has not resolved anything. `resolve` runs once, in a
/// task, at the first `ask`, and is given `within_ms` to finish.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(holder) = jev_key.start(fn() { Some(fn() { "k" }) }, 11_000)
/// ```
pub fn start(
  resolve: fn() -> Key,
  within within_ms: Int,
) -> Result(Holder, actor.StartError) {
  actor.new(Unread(resolve, within_ms))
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

/// The process that holds the key, for a test that watches or ends it. Nothing
/// in the daemon calls this.
///
/// ## Examples
///
/// ```gleam
/// // jev_key.owner(holder) -> Ok(pid)
/// ```
pub fn owner(holder: Holder) -> Result(Pid, Nil) {
  process.subject_owner(holder.subject)
}

/// Answers one question, resolving first when nothing has been resolved.
fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let Ask(reply:) = message

  // The first question runs the resolver, and the answer it gives is the answer
  // to every question after it, a missing key included.
  let resolved = case state {
    Unread(resolve:, within_ms:) -> resolved_by(resolve, within_ms)
    Read(key:) -> key
  }

  process.send(reply, resolved)
  actor.continue(Read(resolved))
}

/// What the resolver answers when it runs in a task of its own. A resolver that
/// crashes, or does not finish inside `within_ms`, answers "no key".
fn resolved_by(resolve: fn() -> Key, within_ms: Int) -> Key {
  let outcomes =
    weft.new([fn() -> Result(Key, Nil) { Ok(resolve()) }])
    |> weft.deadline(within_ms)
    |> weft.start

  // Only a task that finished has an answer. A crash, a cancel or an overrun
  // is the same to a caller: there is no key to use.
  case outcomes {
    [weft.Completed(_, key)] -> key
    _ -> None
  }
}

/// The key, resolving it first if no caller has asked before. It is `None` when
/// there is no key, and also when the holder did not answer within `within_ms`
/// or is gone, which a caller treats as no key for this use. A gone holder
/// answers at once, since the call monitors it.
///
/// ## Examples
///
/// ```gleam
/// // jev_key.ask(holder, 12_000) -> Some(reveal)
/// ```
pub fn ask(holder: Holder, within_ms: Int) -> Key {
  case call.try_call(holder.subject, waiting: within_ms, sending: Ask) {
    Ok(key) -> key
    Error(_) -> None
  }
}
