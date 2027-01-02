//// One running Claude agent, and the tool calls it is waiting on.
////
//// An agent runs its own loop: it asks its model for a reply, calls a tool,
//// waits, and asks again, all inside one prompt. Loom wants that loop for
//// itself, one reply for each request. The session turns the first into the
//// second. When Claude calls a tool, the session ends Loom's request with that
//// call and leaves the agent waiting on the tool server. Loom clears and runs
//// the tool. Its next request brings the answer, and the session hands it to
//// the waiting agent, whose next reply answers the new request.
////
//// ## Flow
////
//// `start` opens the process → `ask` gives it a turn → `on_message` folds what
//// comes back → `settle` ends Loom's request → the session rests until the
//// next `ask`, or `clean_up` closes the agent.
////
//// | phase | Ask | stream event | prompt ended | asker gone |
//// |---|---|---|---|---|
//// | opening | kept until the agent is ready | none comes | none | retire |
//// | answering | retire: one request at a time | forwarded | settles a finished reply | retire |
//// | resting | answered by the agent | retire: it went on alone | ignored | none |
////
//// ## Why most surprises retire the agent
////
//// The agent holds a copy of a conversation whose true record is Loom's. When
//// the two may differ, the session closes the agent instead of repairing it.
//// Loom's next request then starts a new one from the record. That costs time
//// and tokens, and it can't leave Claude believing something Loom never saw.
////
//// ## Who may outlive whom
////
//// The session outlives each request, so it isn't owned by one. It watches the
//// process that asked, and closes the agent if that process ends before its
//// answer. It traps exits, so the agent is killed and its home removed however
//// the session ends, short of being killed itself.

import client/claude_agent/dialogue.{
  type Answer, type Block, type Turn, Picture, Reply, Say, Words,
}
import client/claude_agent/launch.{type Launch}
import client/claude_agent/reply
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam_acp/client as acp
import gleam_acp/jsonrpc
import gleam_acp/protocol
import gleam_acp/transport
import gleam_acp/value.{type Value}
import provider/http
import simplifile
import weft
import weft/actor

/// What a session is told.
pub opaque type Message {
  Ask(turn: Turn, asker: Asker)
  Called(call_id: String, answer_to: Subject(Answer))
  Deliver(answers: List(Answer))
  Said(event: acp.Event)
  Did(work: weft.Pulled(Work, String))
  AskerGone
  Quiet
  Close
}

/// Work that waits on the agent, done in a process of its own so that the
/// session keeps listening.
type Work {
  Ready(agent: protocol.SessionId)
  PromptEnded(result: Result(protocol.PromptResponse, acp.CallError))
}

/// Who is waiting for a reply.
type Asker {
  Asker(events: Subject(http.HttpEvent), pid: process.Pid)
}

/// A request being answered.
type Answering {
  Answering(
    asker: Asker,
    watch: process.Monitor,
    reply: reply.Reply,
    /// The last line of a finished reply, held until the agent's turn ends.
    closing: Option(String),
  )
}

/// A tool call, from whichever side is heard first.
type Call {
  /// The agent is waiting and Loom hasn't answered.
  Waiting(answer_to: Subject(Answer))

  /// Loom has answered and the agent hasn't asked yet.
  Answered(answer: Answer)
}

type State {
  State(
    launch: Launch,
    agent: acp.Client,
    /// The agent's own name for the session, once it is open.
    opened: Option(protocol.SessionId),
    /// A turn that arrived before the agent was ready.
    pending: Option(List(Block)),
    answering: Option(Answering),
    calls: Dict(String, Call),
    /// Prompts the agent hasn't finished. There are two after a person speaks
    /// while a tool runs.
    prompts: Int,
    /// Why the agent last said it failed.
    trouble: Option(#(String, String)),
    lifetime: Lifetime,
    self: Subject(Message),
    work: Subject(weft.Pulled(Work, String)),
    rested: fn(List(String), String) -> Nil,
  )
}

/// How long an agent is worth keeping.
pub type Lifetime {
  /// It serves one request, such as a summary, and is closed after it.
  OneReply

  /// It waits for the conversation to go on.
  Conversation
}

/// A person who speaks while a tool runs is heard with the tool's answer. The
/// words and the answer reach the agent by different doors, so the answer waits
/// this long for the words to be taken in first.
const words_first_ms = 300

/// How long a resting agent is kept. It holds about 240 MB.
const quiet_ms = 1_800_000

/// How long the agent may take to start.
const opening_ms = 60_000

/// A prompt lasts as long as the tools inside it, which may wait for a person.
/// The gateway's own deadline ends each request long before this.
const prompt_ms = 86_400_000

/// Starts an agent. `rested` is called each time it stops with a conversation
/// it could go on with, naming the calls it waits on and the words of its
/// reply. It is called before Loom hears that the reply is over, so that Loom's
/// next request can find the agent.
///
/// ## Examples
///
/// ```gleam
/// // session.start(launch, session.Conversation, rested)
/// ```
pub fn start(
  launch: Launch,
  lifetime: Lifetime,
  rested: fn(List(String), String) -> Nil,
) -> Result(actor.Started(Subject(Message)), String) {
  use spawn <- result.try(launch.spawn(launch))
  actor.new_with_initialiser(15_000, fn(self) {
    open(launch, spawn, lifetime, rested, self)
  })
  |> actor.trapping_exits(True)
  |> actor.unlinked
  |> actor.idle_timeout(quiet_ms, Quiet)
  |> actor.on_message(on_message)
  |> actor.on_shutdown(fn(state, _reason) { clean_up(state) })
  |> actor.start
  |> result.map_error(fn(_) { "the Claude agent could not be started" })
}

/// Opens the process inside the session, so the two live and die together, and
/// begins the opening requests beside it.
fn open(
  launch: Launch,
  spawn: transport.Spawn,
  lifetime: Lifetime,
  rested: fn(List(String), String) -> Nil,
  self: Subject(Message),
) {
  let events = process.new_subject()
  let work = process.new_subject()
  use agent <- result.map(
    acp.new(transport.PortTransport(spawn))
    |> acp.with_events(acp.ToSubject(events))
    |> acp.with_handler(
      acp.Handler(..acp.refuse_all(), request_permission: fn(request) {
        Ok(launch.permit(request))
      }),
    )
    |> acp.start
    |> result.replace_error("the agent's process did not start"),
  )
  begin(work, fn() { introduce(agent, launch) })

  let selector =
    process.new_selector()
    |> process.select(self)
    |> process.select_map(events, Said)
    |> process.select_map(work, Did)
    |> process.select_monitors(fn(_down) { AskerGone })
  State(
    launch:,
    agent:,
    opened: None,
    pending: None,
    answering: None,
    calls: dict.new(),
    prompts: 0,
    trouble: None,
    lifetime:,
    self:,
    work:,
    rested:,
  )
  |> actor.initialised
  |> actor.selecting(selector)
  |> actor.returning(self)
}

/// Runs one piece of work beside the session, which is told how it ends. The
/// work ends with the session.
fn begin(
  to: Subject(weft.Pulled(Work, String)),
  work: fn() -> Result(Work, String),
) -> Nil {
  let _relay =
    weft.new([work])
    |> weft.cancel_when_exits(process.self())
    |> weft.start_relayed(to:)
  Nil
}

/// The requests that open an agent's session. The mode makes the agent ask
/// before each tool, which is what lets the bridge refuse one.
fn introduce(agent: acp.Client, launch: Launch) -> Result(Work, String) {
  use _ <- result.try(
    acp.initialize(agent, launch.initialize(), opening_ms)
    |> result.map_error(describe),
  )
  use opened <- result.try(
    acp.new_session(agent, launch.session(launch), opening_ms)
    |> result.map_error(describe),
  )
  use _ <- result.map(
    acp.set_mode(
      agent,
      protocol.SetModeRequest(
        session_id: opened.session_id,
        mode_id: protocol.ModeId("default"),
        meta: None,
      ),
      opening_ms,
    )
    |> result.map_error(describe),
  )
  Ready(opened.session_id)
}

/// Gives the agent a turn. Its reply is sent to `events` as an HTTP stream, and
/// the calling process is the one whose end cancels it.
///
/// ## Examples
///
/// ```gleam
/// // session.ask(agent, dialogue.Say([dialogue.Words("hello")]), events)
/// ```
pub fn ask(
  session: Subject(Message),
  turn: Turn,
  events: Subject(http.HttpEvent),
) -> Nil {
  process.send(session, Ask(turn, Asker(events:, pid: process.self())))
}

/// Tells the session that its agent is waiting for a tool. The answer arrives
/// on `answer_to` whenever Loom has it.
///
/// ## Examples
///
/// ```gleam
/// // session.called(agent, "toolu_1", answers)
/// ```
pub fn called(
  session: Subject(Message),
  call_id: String,
  answer_to: Subject(Answer),
) -> Nil {
  process.send(session, Called(call_id:, answer_to:))
}

/// Closes the agent. Safe to call more than once.
///
/// ## Examples
///
/// ```gleam
/// // session.close(agent)
/// ```
pub fn close(session: Subject(Message)) -> Nil {
  process.send(session, Close)
}

/// Folds one message. Stopping is how the agent is retired: `clean_up` runs as
/// the session ends.
fn on_message(state: State, message: Message) -> actor.Next(State, Message) {
  // Each arm either keeps the session's copy of the conversation true or stops.
  case message {
    Ask(turn:, asker:) ->
      case state.answering {
        None -> actor.continue(take(state, turn, asker))
        Some(_) -> actor.stop()
      }

    // The two sides of a call can arrive in either order, and the agent is
    // answered as soon as both are here.
    Called(call_id:, answer_to:) ->
      case dict.get(state.calls, call_id) {
        Ok(Answered(answer:)) -> {
          process.send(answer_to, answer)
          actor.continue(forget(state, call_id))
        }
        Ok(Waiting(..)) | Error(Nil) ->
          State(
            ..state,
            calls: dict.insert(state.calls, call_id, Waiting(answer_to:)),
          )
          |> actor.continue
      }
    Deliver(answers:) -> actor.continue(list.fold(answers, state, deliver))
    Said(event:) -> said(state, event)
    Did(work:) -> did(state, work)

    // The gateway ends a request by ending the process that made it. The agent
    // would go on without anyone to hear it.
    AskerGone -> actor.stop()
    Quiet ->
      case state.answering {
        None -> actor.stop()
        Some(_) -> actor.continue(state)
      }
    Close -> actor.stop()
  }
}

/// Accepts a request and gives the agent what is new in it.
fn take(state: State, turn: Turn, asker: Asker) -> State {
  let watch = process.monitor(asker.pid)
  let answering =
    Answering(
      asker:,
      watch:,
      reply: reply.start(state.launch.target.model_id, state.launch.tools),
      closing: None,
    )
  let state = State(..state, answering: Some(answering), trouble: None)

  // Words go in as a prompt, and answers go to the calls that wait for them.
  case turn {
    Say(content:) -> say(state, content)
    Reply(answers:, said: []) -> list.fold(answers, state, deliver)
    Reply(answers:, said:) -> {
      let state = say(state, said)
      let _timer =
        process.send_after(state.self, words_first_ms, Deliver(answers))
      state
    }
  }
}

/// Sends the agent a prompt, or keeps it until the agent is ready.
fn say(state: State, content: List(Block)) -> State {
  // Only the first prompt can arrive early, since every other follows a reply.
  case state.opened {
    None -> State(..state, pending: Some(content))
    Some(session_id) -> {
      let request =
        protocol.PromptRequest(
          session_id:,
          prompt: list.map(content, prompt_block),
          meta: None,
        )
      let agent = state.agent
      begin(state.work, fn() {
        Ok(PromptEnded(acp.prompt(agent, request, prompt_ms)))
      })
      State(..state, prompts: state.prompts + 1)
    }
  }
}

/// A piece of content as ACP writes it.
fn prompt_block(block: Block) -> protocol.ContentBlock {
  case block {
    Words(text:) -> protocol.TextBlock(text:, annotations: None, meta: None)
    Picture(data:, mime_type:) ->
      protocol.ImageBlock(
        data:,
        mime_type:,
        uri: None,
        annotations: None,
        meta: None,
      )
  }
}

/// Hands a tool's answer to the agent, or keeps it until the agent asks.
fn deliver(state: State, answer: Answer) -> State {
  // The agent calls the tool server a moment after its reply ends, so Loom's
  // answer to a fast tool can be here first.
  case dict.get(state.calls, answer.call_id) {
    Ok(Waiting(answer_to:)) -> {
      process.send(answer_to, answer)
      forget(state, answer.call_id)
    }
    Ok(Answered(..)) | Error(Nil) ->
      State(
        ..state,
        calls: dict.insert(state.calls, answer.call_id, Answered(answer:)),
      )
  }
}

fn forget(state: State, call_id: String) -> State {
  State(..state, calls: dict.delete(state.calls, call_id))
}

/// Folds one thing the agent said.
fn said(state: State, event: acp.Event) -> actor.Next(State, Message) {
  // The reply is read from the raw events alone. ACP's own account of the same
  // turn is a second copy with less in it.
  case event {
    acp.Notification(protocol.ClientExtensionNotification(method:, params:)) ->
      case reply.read(method, params), state.answering {
        reply.Streamed(kind:, event:), Some(answering) ->
          stream(state, answering, reply.step(answering.reply, kind, event))

        // A reply nobody asked for means the agent has gone on by itself, past
        // the point Loom's record has reached.
        reply.Streamed(..), None -> actor.stop()
        reply.Failed(kind:, words:), _ ->
          actor.continue(State(..state, trouble: Some(#(kind, words))))
        reply.Other, _ -> actor.continue(state)
      }
    acp.Ended(..) -> {
      fail(state, 502, "agent_ended", "the Claude agent ended")
      actor.stop()
    }
    acp.Update(..) | acp.Notification(..) | acp.Fault(..) ->
      actor.continue(state)
  }
}

/// Forwards one step of a reply, and ends Loom's request when it is over.
fn stream(
  state: State,
  answering: Answering,
  step: reply.Step,
) -> actor.Next(State, Message) {
  case step {
    reply.Broken(reason:) -> {
      fail(state, 502, "agent_stream", reason)
      actor.stop()
    }
    reply.More(reply: next, lines:) -> {
      forward(answering, lines)
      let answering = Answering(..answering, reply: next)
      actor.continue(State(..state, answering: Some(answering)))
    }

    // The agent's turn may still go on after a finished reply, when a person's
    // words reached it too late to be read with a tool's answer. So the last
    // line waits until the agent says that its turn is over.
    reply.Over(end: reply.Finished, reply: next, lines:, closing:) -> {
      forward(answering, lines)
      let answering =
        Answering(..answering, reply: next, closing: Some(closing))
      actor.continue(State(..state, answering: Some(answering)))
    }
    reply.Over(end: reply.Waiting(calls:), lines:, closing:, ..) -> {
      forward(answering, lines)
      actor.continue(settle(state, answering, closing, calls))
    }
    reply.Over(end: reply.CutShort, lines:, closing:, ..) -> {
      forward(answering, lines <> closing)
      process.send(answering.asker.events, http.ResponseEnd)
      actor.stop()
    }
  }
}

/// Ends Loom's request with a whole reply and rests. The desk is told first,
/// so that it knows this agent before Loom's next request arrives.
fn settle(
  state: State,
  answering: Answering,
  closing: String,
  calls: List(String),
) -> State {
  process.demonitor_process(answering.watch)

  // An agent for one reply has nothing to rest for.
  case state.lifetime {
    Conversation -> state.rested(calls, reply.words(answering.reply))
    OneReply -> process.send(state.self, Close)
  }

  forward(answering, closing)
  process.send(answering.asker.events, http.ResponseEnd)
  State(..state, answering: None)
}

/// Folds the end of a piece of work.
fn did(
  state: State,
  work: weft.Pulled(Work, String),
) -> actor.Next(State, Message) {
  // Two kinds of work end here: opening the agent, and a prompt.
  case work {
    weft.PulledOutcome(weft.Completed(value: Ready(agent:), ..)) -> {
      let pending = state.pending
      let state = State(..state, opened: Some(agent), pending: None)

      // Loom asked before the agent was ready, so its words were kept.
      case pending {
        Some(content) -> actor.continue(say(state, content))
        None -> actor.continue(state)
      }
    }
    weft.PulledOutcome(weft.Completed(value: PromptEnded(result:), ..)) ->
      prompt_ended(State(..state, prompts: state.prompts - 1), result)
    weft.PulledOutcome(weft.Failed(error:, ..)) -> {
      fail(state, 502, "agent_start", error)
      actor.stop()
    }
    weft.AllDelivered | weft.NotYet -> actor.continue(state)

    // The work was lost, so what the agent is doing is no longer known.
    weft.PulledOutcome(_) | weft.RunLost(..) -> {
      fail(state, 502, "agent_lost", "the Claude agent stopped answering")
      actor.stop()
    }
  }
}

/// The agent finished a prompt. While another is open its turn goes on, and
/// this end says nothing about the reply.
fn prompt_ended(
  state: State,
  result: Result(protocol.PromptResponse, acp.CallError),
) -> actor.Next(State, Message) {
  case result, state.answering {
    Error(error), _ -> {
      let #(status, kind) = refusal(state, error)
      fail(state, status, kind, trouble_words(state, describe(error)))
      actor.stop()
    }
    Ok(_), None -> actor.continue(state)
    Ok(_), Some(_) if state.prompts > 0 -> actor.continue(state)
    Ok(_), Some(Answering(closing: Some(closing), ..) as answering) ->
      actor.continue(settle(state, answering, closing, []))

    // The turn ended with no whole reply. A spent plan limit looks like this:
    // the agent writes the notice itself, and no model answers.
    Ok(_), Some(_) -> {
      let #(status, kind) = trouble_status(state.trouble)
      fail(
        state,
        status,
        kind,
        trouble_words(state, "the agent ended its turn without a reply"),
      )
      actor.stop()
    }
  }
}

/// Passes lines of the reply on to Loom's request.
fn forward(answering: Answering, lines: String) -> Nil {
  // An event that Loom has no use for leaves no lines.
  case lines {
    "" -> Nil
    _ -> {
      // The status is sent with the first line. Until then the request can
      // still be refused with a status of its own.
      case reply.opened(answering.reply) {
        reply.NotOpened ->
          process.send(answering.asker.events, http.ResponseStatus(200, []))
        reply.Answering -> Nil
      }

      process.send(
        answering.asker.events,
        http.ResponseChunk(bit_array.from_string(lines)),
      )
    }
  }
}

/// Ends Loom's request with a failure, if there is one. Before the model has
/// answered, the failure is a refusal with a status, which is what lets a model
/// chain fall back to its next entry. After that the stream can only break.
fn fail(state: State, status: Int, kind: String, words: String) -> Nil {
  case state.answering {
    None -> Nil
    Some(Answering(asker:, reply: so_far, ..)) ->
      case reply.opened(so_far) {
        reply.Answering -> process.send(asker.events, http.RequestFailed(words))
        reply.NotOpened -> {
          process.send(asker.events, http.ResponseStatus(status, []))
          process.send(
            asker.events,
            http.ResponseChunk(bit_array.from_string(error_body(kind, words))),
          )
          process.send(asker.events, http.ResponseEnd)
        }
      }
  }
}

/// A refusal in the form the Messages API gives one, which the adapter reads.
fn error_body(kind: String, words: String) -> String {
  json.object([
    #("type", json.string("error")),
    #(
      "error",
      json.object([
        #("type", json.string(kind)),
        #("message", json.string(words)),
      ]),
    ),
  ])
  |> json.to_string
}

/// The status a refused prompt stands for. The agent's own notice says more
/// than the protocol's error, so it is read first.
fn refusal(state: State, error: acp.CallError) -> #(Int, String) {
  case state.trouble, error {
    Some(_), _ -> trouble_status(state.trouble)
    None, acp.Rejected(error: jsonrpc.RpcError(code: -32_000, ..)) -> #(
      401,
      "authentication_error",
    )
    None, _ -> #(502, "agent_error")
  }
}

/// The status and kind the Messages API uses for each failure the agent names.
fn trouble_status(trouble: Option(#(String, String))) -> #(Int, String) {
  case trouble {
    Some(#("rate_limit", _)) -> #(429, "rate_limit_error")
    Some(#("overloaded", _)) -> #(529, "overloaded_error")
    Some(#("authentication_failed", _)) | Some(#("oauth_org_not_allowed", _)) -> #(
      401,
      "authentication_error",
    )
    Some(#("billing_error", _)) -> #(402, "billing_error")
    Some(#("invalid_request", _)) -> #(400, "invalid_request_error")
    Some(#("model_not_found", _)) -> #(404, "not_found_error")
    Some(#("server_error", _)) -> #(500, "api_error")
    Some(_) | None -> #(502, "agent_error")
  }
}

fn trouble_words(state: State, otherwise: String) -> String {
  case state.trouble {
    Some(#(_, words)) if words != "" -> words
    Some(_) | None -> otherwise
  }
}

/// A protocol failure in words an operator can act on.
fn describe(error: acp.CallError) -> String {
  case error {
    acp.Rejected(error:) ->
      "the Claude agent refused: " <> error.message <> details(error.data)
    acp.BadResponse(reason:) ->
      "the Claude agent answered in a form Loom can't read: " <> reason
    acp.TimedOut -> "the Claude agent did not answer in time"
    acp.AgentExited(status:) ->
      "the Claude agent exited with status " <> int.to_string(status)
    acp.NotRunning | acp.WriteFailed -> "the Claude agent is not running"
  }
}

/// What the agent says beside a refusal. Its message alone is often only
/// "Internal error", which nobody can act on.
fn details(data: Option(Value)) -> String {
  // Any other shape is left out rather than printed raw.
  case data {
    Some(value.Object(fields:)) ->
      case dict.get(fields, "details") {
        Ok(value.Text(text)) -> ": " <> string.slice(text, 0, 500)
        Ok(_) | Error(Nil) -> ""
      }
    Some(_) | None -> ""
  }
}

/// Kills the agent and removes its home, which can hold pictures it was sent.
/// A request still open is told, so that Loom doesn't wait for its deadline. One
/// that already heard an ending reads no further, so a second is harmless.
fn clean_up(state: State) -> Nil {
  // The request hears first, because closing the program can take seconds.
  case state.answering {
    Some(Answering(asker:, ..)) ->
      process.send(
        asker.events,
        http.RequestFailed("the Claude agent was closed"),
      )
    None -> Nil
  }

  let _closed = acp.close(state.agent, 5000)
  let _removed = simplifile.delete(state.launch.home)
  Nil
}
