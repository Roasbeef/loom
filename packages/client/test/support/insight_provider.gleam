//// A made-up `summarize` provider for the insight tests. The transport does
//// no network work: it records each request body and answers with the next
//// scripted reply in the OpenAI-compatible wire form. The key and the host are
//// made up.

import client/catalog.{type Catalog}
import core/clock
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/otp/actor
import provider/gateway as provider_gateway
import provider/http
import provider/secret
import support/provider as provider_test

/// The made-up provider key the fixture catalogue names.
pub const key = "made-up-provider-key-for-tests"

/// One scripted answer.
pub type Reply {
  /// A finished answer with this text.
  Says(text: String)

  /// An answer the output limit cut short.
  Cut(text: String)

  /// A status line that refuses the request.
  Refuses(status: Int)
}

/// The recorder and script.
pub opaque type Script {
  Script(subject: Subject(Message))
}

type Message {
  Next(body: String, reply: Subject(Reply))
  Sent(reply: Subject(List(String)))
}

/// Starts a script. A request past its end is refused with a 500.
pub fn script(replies: List(Reply)) -> Script {
  started(replies, fn(_body) { Refuses(500) })
}

/// Starts a script that answers each request with `by` of its body, and
/// records the bodies as `script` does. It models a provider whose answer
/// depends on what it is asked.
pub fn responding(by: fn(String) -> Reply) -> Script {
  started([], by)
}

// Replies from the queue first, then from the function.
fn started(replies: List(Reply), by: fn(String) -> Reply) -> Script {
  let assert Ok(started) =
    actor.new(#(replies, []))
    |> actor.on_message(fn(state, message) {
      let #(left, sent) = state
      case message {
        Next(body:, reply:) -> {
          let #(next, rest) = case left {
            [first, ..rest] -> #(first, rest)
            [] -> #(by(body), [])
          }
          process.send(reply, next)
          actor.continue(#(rest, [body, ..sent]))
        }
        Sent(reply:) -> {
          process.send(reply, list.reverse(sent))
          actor.continue(state)
        }
      }
    })
    |> actor.start
    as "the script starts"
  Script(started.data)
}

/// The request bodies sent so far, oldest first.
pub fn sent(of: Script) -> List(String) {
  process.call(of.subject, waiting: 1000, sending: Sent)
}

/// A gateway for `catalogue` whose every request meets the script.
pub fn gateway(of: Script, catalogue: Catalog) -> provider_gateway.Gateway {
  catalog.gateway(
    catalogue,
    transport: provider_test.transport(fn(request, events) {
      let body = request.body
      let reply =
        process.call(of.subject, waiting: 1000, sending: Next(body, _))
      answer(reply, events)
    }),
    secrets: secret.from_list([#("FIXTURE_KEY", key)]),
    clock: clock.fixed(at: 0),
  )
}

fn answer(reply: Reply, events: Subject(http.HttpEvent)) -> Nil {
  case reply {
    Says(text:) -> answered(text, "stop", events)
    Cut(text:) -> answered(text, "length", events)
    Refuses(status:) -> {
      process.send(events, http.ResponseStatus(status, []))
      process.send(events, chunk("{\"error\":{\"message\":\"made up\"}}"))
      process.send(events, http.ResponseEnd)
    }
  }
}

fn answered(
  text: String,
  finish: String,
  events: Subject(http.HttpEvent),
) -> Nil {
  let content = json.to_string(json.string(text))
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":"
    <> content
    <> "},\"finish_reason\":null}]}\n\n"
    <> "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\""
    <> finish
    <> "\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3,"
    <> "\"prompt_tokens_details\":{\"cached_tokens\":0}}}\n\n"
    <> "data: [DONE]\n\n"

  process.send(events, http.ResponseStatus(200, []))
  process.send(events, chunk(body))
  process.send(events, http.ResponseEnd)
}

fn chunk(text: String) -> http.HttpEvent {
  http.ResponseChunk(bit_array.from_string(text))
}
