//// The daemon's Claude agents: which are running, and who may use each.
////
//// Every session of the daemon builds its own model gateway, and a request
//// names no conversation. So the agents can't belong to a gateway. They belong
//// to one desk for the whole daemon, which finds the agent that already holds
//// the conversation in a request, or starts one.
////
//// ## Flow
////
//// `start` → `transport` (given to every gateway) → `answer` (one request: find
//// or start an agent, then pass its reply on). Each agent then tells the desk
//// that it rests, so that it can be found again. The desk also owns the tool server's socket, and `serve`
//// passes each call to the agent whose password it carries.
////
//// ## Who does the slow work
////
//// The desk only keeps the table. The process that serves a request compares
//// the conversations and waits for the reply, so a long conversation in one
//// session never delays another.
////
//// ## Proof that a request has ended
////
//// The gateway may not start other work until a cancelled request is known to
//// have stopped. A request therefore lends out its agent under a guard: a
//// process that ends normally only when the reply is over or the agent is gone.

import client/claude_agent/dialogue.{type Rest, type Seen, type Turn}
import client/claude_agent/launch
import client/claude_agent/session
import client/claude_agent/tool_server
import client/daemon/listener
import filepath
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/http as gleam_http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import host/bootstrap
import mist
import provider/gateway
import provider/http
import provider/model.{type ProviderRequest, type ResolvedModel}
import simplifile
import weft
import weft/actor

/// The daemon's agents.
pub opaque type Desk {
  Desk(messages: Subject(Message))
}

/// What the desk is told.
pub opaque type Message {
  Resting(head: String, reply_to: Subject(List(#(String, Rest))))
  Take(token: String, seen: Seen, reply_to: Subject(Result(Held, Nil)))
  Open(order: Order, seen: Seen, reply_to: Subject(Result(Held, String)))
  Rested(token: String, calls: List(String), text: String)
  Find(token: String, reply_to: Subject(Result(Served, Nil)))
  Gone(pid: process.Pid)
}

/// An agent to start.
type Order {
  Order(
    head: String,
    launch: gateway.AgentLaunch,
    target: ResolvedModel,
    request: ProviderRequest,
  )
}

/// An agent lent to one request.
type Held {
  Held(agent: Subject(session.Message), pid: process.Pid)
}

/// What the tool server needs to know about an agent.
type Served {
  Served(agent: Subject(session.Message), pid: process.Pid, catalogue: String)
}

/// One running agent.
type Entry {
  Entry(
    held: Held,
    head: String,
    catalogue: String,
    seen: Seen,
    /// Where it rests, or nothing while it answers.
    rest: Option(Rest),
    /// When it last rested, counted in rests, so that the oldest is closed
    /// first.
    order: Int,
  )
}

type State {
  State(
    self: Subject(Message),
    /// Where each agent's private home is made.
    homes: String,
    /// The tool server's address, once an agent has needed it.
    tools: Option(String),
    entries: Dict(String, Entry),
    rests: Int,
  )
}

/// The most agents kept while they rest. Each holds about 240 MB, and closing
/// one costs only a fresh read of its conversation.
const most_resting = 12

/// How long the desk may take to answer. Starting an agent only opens its
/// process; the slow part happens inside the agent's own session.
const desk_ms = 30_000

/// Starts the desk, with `homes` as the private directory its agents live
/// under. No socket is opened, and nothing a stopped daemon left there is
/// touched, until the first agent is needed: only then is it certain that this
/// daemon holds the state directory.
///
/// ## Examples
///
/// ```gleam
/// // desk.start(state_root <> "/claude-agents")
/// ```
pub fn start(homes: String) -> Result(Desk, String) {
  use Nil <- result.try(bootstrap.ensure_private_directory(homes))
  use started <- result.map(
    actor.new_with_initialiser(5000, fn(self) {
      let selector =
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(fn(down) {
          case down {
            process.ProcessDown(pid:, ..) -> Gone(pid)
            process.PortDown(..) -> Gone(process.self())
          }
        })
      State(self:, homes:, tools: None, entries: dict.new(), rests: 0)
      |> actor.initialised
      |> actor.selecting(selector)
      |> actor.returning(self)
      |> Ok
    })
    |> actor.trapping_exits(True)
    |> actor.on_message(on_message)
    |> actor.on_shutdown(fn(state, _reason) {
      dict.each(state.entries, fn(_token, entry) {
        session.close(entry.held.agent)
      })
    })
    |> actor.start
    |> result.replace_error("the Claude agent desk did not start"),
  )
  Desk(started.data)
}

/// The transport a model gateway uses for a `claude-agent` model.
///
/// ## Examples
///
/// ```gleam
/// // gateway.with_agent_transport(gateway, desk.transport(desk))
/// ```
pub fn transport(desk: Desk) -> gateway.AgentTransport {
  gateway.AgentTransport(prepare_streaming: fn(launch, target, request, events) {
    prepare(events, fn(ledger) {
      answer(desk, launch, target, request, events, ledger)
    })
  })
}

/// Parks one request until the gateway has published who owns it.
fn prepare(
  events: Subject(http.HttpEvent),
  operation: fn(weft.Ledger) -> Result(Nil, String),
) -> Result(http.PreparedRequest, String) {
  use consumer <- result.try(
    process.subject_owner(events)
    |> result.replace_error("nobody is waiting for the reply"),
  )
  let ready = process.new_subject()
  let witnessed =
    weft.new_prepared([
      weft.managed(fn(ledger) {
        let begin = process.new_subject()
        process.send(ready, begin)
        process.receive_forever(begin)
        operation(ledger)
      }),
    ])
    |> weft.on_failure(weft.CancelSiblings)
    |> weft.cancel_when_exits(consumer)
    |> weft.start_witnessed

  // The permit's subject belongs to the parked worker, so only the worker can
  // be released by it.
  case process.receive(ready, 5000) {
    Ok(begin) ->
      Ok(
        http.PreparedRequest(
          running: http.RunningRequest(
            owner: weft.witness_pid(witnessed),
            cancel: fn() { weft.cancel_witnessed(witnessed) },
          ),
          begin: fn() { process.send(begin, Nil) },
        ),
      )
    Error(Nil) -> {
      weft.cancel_witnessed(witnessed)
      Error("the Claude agent request could not be prepared")
    }
  }
}

/// Serves one request, in a process that lives as long as the request.
fn answer(
  desk: Desk,
  launch: gateway.AgentLaunch,
  target: ResolvedModel,
  request: ProviderRequest,
  events: Subject(http.HttpEvent),
  ledger: weft.Ledger,
) -> Result(Nil, String) {
  let order =
    Order(head: head(launch, target, request), launch:, target:, request:)

  // A refusal before any agent answers is an ending the gateway can act on.
  case obtain(desk, order) {
    Error(reason) -> {
      process.send(events, http.RequestFailed(reason))
      Ok(Nil)
    }
    Ok(#(held, turn)) ->
      case guard(held) {
        Error(reason) -> {
          session.close(held.agent)
          process.send(events, http.RequestFailed(reason))
          Ok(Nil)
        }
        Ok(#(guard, pid)) ->
          case
            weft.adopt(ledger, owner: pid, cancel: fn() {
              process.send(guard, Cancelled)
            })
          {
            weft.Refused -> Ok(Nil)
            weft.Adopted -> {
              let said = process.new_subject()
              session.ask(held.agent, turn, said)
              pass_on(said, held, events)
              process.send(guard, ReplyOver)
              Ok(Nil)
            }
          }
      }
  }
}

/// Everything fixed when an agent starts. The program and the login count too:
/// an agent signed in as one person must never answer for another.
fn head(
  launch: gateway.AgentLaunch,
  target: ResolvedModel,
  request: ProviderRequest,
) -> String {
  let login =
    crypto.hash(crypto.Sha256, bit_array.from_string(launch.token))
    |> bit_array.base16_encode
  [login, dialogue.head(target, request), ..launch.command]
  |> list.fold("", fn(all, part) { all <> part <> "\u{0}" })
}

/// Finds the agent that holds this conversation, or starts one on it.
fn obtain(desk: Desk, order: Order) -> Result(#(Held, Turn), String) {
  let messages = order.request.messages
  let seen = dialogue.seen(messages)
  use resting <- result.try(
    ask(desk, fn(reply_to) { Resting(order.head, reply_to) })
    |> result.replace_error("the Claude agent desk did not answer"),
  )

  // Another request may take the same agent first. That is not an error: the
  // loser starts an agent of its own.
  let taken = {
    use #(token, turn) <- result.try(
      list.find_map(resting, fn(one) {
        dialogue.next(one.1, messages)
        |> result.map(fn(turn) { #(one.0, turn) })
      }),
    )
    use held <- result.map(
      ask(desk, fn(reply_to) { Take(token, seen, reply_to) })
      |> result.flatten,
    )
    #(held, turn)
  }

  use _ <- result.try_recover(taken)
  use held <- result.map(
    ask(desk, fn(reply_to) { Open(order, seen, reply_to) })
    |> result.replace_error("the Claude agent desk did not answer")
    |> result.flatten,
  )
  #(held, dialogue.Say(dialogue.opening(messages)))
}

/// Asks the desk, without ending the caller when the desk is gone.
fn ask(
  desk: Desk,
  message: fn(Subject(reply)) -> Message,
) -> Result(reply, Nil) {
  let reply_to = process.new_subject()
  process.send(desk.messages, message(reply_to))
  process.receive(reply_to, desk_ms)
}

/// What a request's reply can bring.
type Heard {
  Event(http.HttpEvent)
  AgentGone
}

/// Passes a reply on until it ends. The agent's own end closes it too, so a
/// lost agent never leaves Loom waiting for its deadline.
fn pass_on(
  said: Subject(http.HttpEvent),
  held: Held,
  events: Subject(http.HttpEvent),
) -> Nil {
  let watch = process.monitor(held.pid)
  let heard =
    process.new_selector()
    |> process.select_map(said, Event)
    |> process.select_specific_monitor(watch, fn(_down) { AgentGone })
  pass_each(heard, events)
  process.demonitor_process(watch)
}

/// Waits for one part of the reply at a time, until its last.
fn pass_each(
  heard: process.Selector(Heard),
  events: Subject(http.HttpEvent),
) -> Nil {
  // The wait has no deadline of its own, because the gateway keeps one.
  case process.selector_receive_forever(heard) {
    AgentGone ->
      process.send(events, http.RequestFailed("the Claude agent ended"))
    Event(event) -> {
      process.send(events, event)

      // Only an ending closes the loop. Anything else has more after it.
      case event {
        http.ResponseStatus(..) | http.ResponseChunk(..) ->
          pass_each(heard, events)
        http.ResponseEnd | http.RequestFailed(..) | http.RequestRefused(..) ->
          Nil
      }
    }
  }
}

/// What a guard is told.
type GuardMessage {
  ReplyOver
  Cancelled
  AgentEnded
}

/// Starts the process whose normal end proves that a request is over. When the
/// request is cancelled it closes the agent and waits to see it gone.
fn guard(held: Held) -> Result(#(Subject(GuardMessage), process.Pid), String) {
  actor.new_with_initialiser(1000, fn(self) {
    let watch = process.monitor(held.pid)
    process.new_selector()
    |> process.select(self)
    |> process.select_specific_monitor(watch, fn(_down) { AgentEnded })
    |> actor.selecting(actor.initialised(held), _)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.unlinked
  |> actor.on_message(fn(held: Held, message) {
    // A cancelled request isn't over until the agent is gone, so the guard
    // stays to see it go.
    case message {
      ReplyOver | AgentEnded -> actor.stop()
      Cancelled -> {
        session.close(held.agent)
        actor.continue(held)
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { #(started.data, started.pid) })
  |> result.replace_error("the Claude agent request could not be guarded")
}

/// Keeps the table. Every change to who holds an agent passes through here, so
/// no two requests are ever given the same one.
fn on_message(state: State, message: Message) -> actor.Next(State, Message) {
  // Nothing here waits on a model. The slowest step opens a process.
  case message {
    Resting(head:, reply_to:) -> {
      process.send(reply_to, resting(state, head))
      actor.continue(state)
    }
    Take(token:, seen:, reply_to:) ->
      case dict.get(state.entries, token) {
        Ok(Entry(rest: Some(_), ..) as entry) -> {
          process.send(reply_to, Ok(entry.held))
          let entry = Entry(..entry, seen:, rest: None)
          actor.continue(put(state, token, entry))
        }
        Ok(Entry(rest: None, ..)) | Error(Nil) -> {
          process.send(reply_to, Error(Nil))
          actor.continue(state)
        }
      }
    Open(order:, seen:, reply_to:) ->
      case open(state, order, seen) {
        Ok(#(state, held)) -> {
          process.send(reply_to, Ok(held))
          actor.continue(state)
        }
        Error(reason) -> {
          process.send(reply_to, Error(reason))
          actor.continue(state)
        }
      }
    Rested(token:, calls:, text:) ->
      case dict.get(state.entries, token) {
        Ok(entry) -> {
          let rest = Some(dialogue.after(entry.seen, calls:, text:))
          let entry = Entry(..entry, rest:, order: state.rests)
          put(State(..state, rests: state.rests + 1), token, entry)
          |> trim
          |> actor.continue
        }
        Error(Nil) -> actor.continue(state)
      }
    Find(token:, reply_to:) -> {
      dict.get(state.entries, token)
      |> result.map(fn(entry) {
        Served(entry.held.agent, entry.held.pid, entry.catalogue)
      })
      |> process.send(reply_to, _)
      actor.continue(state)
    }
    Gone(pid:) -> {
      let entries =
        dict.filter(state.entries, fn(_token, entry) { entry.held.pid != pid })
      actor.continue(State(..state, entries:))
    }
  }
}

fn put(state: State, token: String, entry: Entry) -> State {
  State(..state, entries: dict.insert(state.entries, token, entry))
}

/// The agents at rest that were started the way a request needs.
fn resting(state: State, head: String) -> List(#(String, Rest)) {
  dict.to_list(state.entries)
  |> list.filter_map(fn(one) {
    case one.1 {
      Entry(head: own, rest: Some(rest), ..) if own == head -> Ok(#(one.0, rest))
      Entry(..) -> Error(Nil)
    }
  })
}

/// Closes the agents that have rested longest, past the most the desk keeps.
/// One that waits for a tool is closed like any other: its conversation is in
/// Loom's record, and a new agent takes it up from there.
fn trim(state: State) -> State {
  dict.to_list(state.entries)
  |> list.filter(fn(one) { option.is_some({ one.1 }.rest) })
  |> list.sort(fn(a, b) {
    order.negate(int.compare({ a.1 }.order, { b.1 }.order))
  })
  |> list.drop(most_resting)
  |> list.fold(state, fn(state, one) {
    session.close({ one.1 }.held.agent)
    State(..state, entries: dict.delete(state.entries, one.0))
  })
}

/// Starts an agent for one conversation, with a home and a password of its own.
fn open(
  state: State,
  order: Order,
  seen: Seen,
) -> Result(#(State, Held), String) {
  use state <- result.try(with_tools(state))
  let token = secret()
  let home = filepath.join(state.homes, name())
  use Nil <- result.try(bootstrap.ensure_private_directory(home))

  // A request with no tools is a single question, such as a summary, so its
  // agent isn't kept.
  let lifetime = case order.request.tools {
    [] -> session.OneReply
    [_, ..] -> session.Conversation
  }

  let desk = state.self
  use started <- result.map(session.start(
    launch.Launch(
      command: order.launch.command,
      credential: order.launch.token,
      target: order.target,
      system: order.request.system,
      tools: list.map(order.request.tools, fn(tool) { tool.name }),
      // The agent's own default is far above what an entry may allow.
      max_output_tokens: option.unwrap(
        order.request.max_output_tokens,
        order.target.max_output_tokens,
      ),
      home:,
      tools_url: option.unwrap(state.tools, ""),
      tools_token: token,
    ),
    lifetime,
    fn(calls, text) { process.send(desk, Rested(token, calls, text)) },
  ))

  let held = Held(agent: started.data, pid: started.pid)
  let _watch = process.monitor(started.pid)
  let catalogue = tool_server.catalogue(order.request.tools)
  let entry =
    Entry(held:, head: order.head, catalogue:, seen:, rest: None, order: 0)
  #(put(state, token, entry), held)
}

/// Opens the tool server the first time an agent needs it. It listens on this
/// machine only, on a port the system picks.
fn with_tools(state: State) -> Result(State, String) {
  use <- bool.guard(option.is_some(state.tools), Ok(state))
  let desk = Desk(state.self)

  // No agent of this daemon has a home yet, so any that are here were left by a
  // daemon that was stopped before it could remove them.
  let _swept =
    simplifile.read_directory(state.homes)
    |> result.unwrap([])
    |> list.each(fn(name) {
      simplifile.delete(filepath.join(state.homes, name))
    })
  use owner <- result.try(listener.prepare(
    process.self(),
    mist.new(fn(request) { serve(desk, request) })
      |> mist.bind("127.0.0.1")
      |> mist.port(0)
      |> mist.after_start(fn(_port, _scheme, _address) { Nil }),
  ))
  listener.begin(owner)
  use bound <- result.map(listener.ready(owner, within: 5000))
  State(
    ..state,
    tools: Some("http://127.0.0.1:" <> int.to_string(bound.port) <> "/mcp"),
  )
}

fn secret() -> String {
  crypto.strong_random_bytes(32) |> bit_array.base64_url_encode(False)
}

fn name() -> String {
  crypto.strong_random_bytes(12) |> bit_array.base16_encode
}

/// The largest request the tool server reads. It holds one call's arguments,
/// which can be a whole file.
const largest_call = 67_108_864

/// Answers one request to the tool server. The password decides which agent is
/// asking, and so which tools it is shown and whose calls it may wait on.
fn serve(
  desk: Desk,
  request: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let served = {
    use value <- result.try(request.get_header(request, "authorization"))

    // Any other scheme is treated like no password at all.
    use token <- result.try(case value {
      "Bearer " <> token -> Ok(token)
      _ -> Error(Nil)
    })

    ask(desk, fn(reply_to) { Find(token, reply_to) }) |> result.flatten
  }

  // The password is checked before the body is read.
  case served, request.method {
    Error(Nil), _ -> plain(401)
    Ok(served), gleam_http.Post ->
      // A body that is too large or isn't a request is refused the same way.
      case mist.read_body(request, max_body_limit: largest_call) {
        Ok(read) ->
          bit_array.to_string(read.body)
          |> result.try(tool_server.read)
          |> result.map(serve_ask(_, served))
          |> result.lazy_unwrap(fn() { plain(400) })
        Error(_) -> plain(400)
      }
    Ok(_), _ -> plain(405)
  }
}

/// Answers one request that was read, for the agent that sent it.
fn serve_ask(
  ask: tool_server.Ask,
  served: Served,
) -> response.Response(mist.ResponseData) {
  case ask {
    tool_server.Notice -> plain(202)
    tool_server.Begin(id:, version:) ->
      document(tool_server.welcome(id, version))
    tool_server.List(id:) -> document(tool_server.listing(id, served.catalogue))
    tool_server.Call(id:, call_id:) ->
      case wait_for(served, call_id) {
        Ok(answer) -> document(tool_server.result(id, answer))
        Error(Nil) -> plain(503)
      }
    tool_server.Unknown(id:) -> document(tool_server.refusal(id))
  }
}

/// Holds a call open until Loom answers it. There is no deadline here, because
/// the tool may be waiting for a person; the agent's own end is what frees it.
fn wait_for(served: Served, call_id: String) -> Result(dialogue.Answer, Nil) {
  let answers = process.new_subject()
  let watch = process.monitor(served.pid)
  session.called(served.agent, call_id, answers)
  let answer =
    process.new_selector()
    |> process.select_map(answers, Ok)
    |> process.select_specific_monitor(watch, fn(_down) { Error(Nil) })
    |> process.selector_receive_forever
  process.demonitor_process(watch)
  answer
}

fn document(body: String) -> response.Response(mist.ResponseData) {
  response.new(200)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

fn plain(status: Int) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}
