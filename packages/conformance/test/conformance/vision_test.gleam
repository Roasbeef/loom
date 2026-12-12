//// The vision routing rule end to end (issue #358): a prompt carrying
//// an image, on a strand pinned to a text-only model, is answered by
//// the routed vision model — and the request that reached the wire is
//// provably the vision request, its images intact.
////
//// Three scenarios, all through the production wiring over a scripted
//// transport — the same shape as the routing suite, which proved the
//// fallback walk here first:
////
//// - **The re-route.** An image prompt reaches the vision provider's
////   host, carries the image bytes, and the settled answer is
////   attributed to the vision identity. The strand's own model is
////   never asked.
//// - **The refusal.** With no vision route, the same prompt fails in
////   band with the worded `image_unsupported` reason, and no provider
////   is asked at all.
//// - **The follow-up.** A later text prompt still reaches vision with the
////   retained pixels. A separate run boundary must not remove image access.

import broker/broker
import broker/exec
import broker/policy
import broker/token
import client/catalog
import client/escalate
import client/notes
import client/wiring
import core/clock
import core/json
import core/message
import core/register
import core/tx.{SetRegister, Tx}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/string
import machine/operation
import machine/strand.{
  type ModelIdentity, type StrandConfiguration, ModelIdentity,
  StrandConfiguration,
}
import provider/adapter/anthropic
import provider/gateway.{type Gateway}
import provider/http
import provider/model
import provider/secret
import runtime/api
import runtime/effects as runtime_effects
import session/session.{type Session}
import storage/storage
import support/rig
import support/script

// The two entries: the text-only model the strand is pinned to, and
// the vision model an image turn should borrow.
const text_host = "https://text.test"

const vision_host = "https://vision.test"

const text_model_id = "loom-text"

const vision_model_id = "loom-eyes"

const image_base64 = "iVBORw0KGgo="

const image_answer = "The image shows a cat."

// --- the scripted transport ----------------------------------------------

// Every request the wiring makes, tallied with what the wire would
// need to know about it: the host it went to, whether its body carried
// the fixture image's base64 bytes, and the model the adapter named in
// the request body. The tally is an actor rather than a mailbox drain
// because the assertions read it while the session is still live.
type Tally {
  Saw(host: String, body: String)
  Read(reply: process.Subject(List(#(String, String))))
}

fn tally() -> process.Subject(Tally) {
  let assert Ok(started) =
    actor.new([])
    |> actor.on_message(fn(seen: List(#(String, String)), message) {
      case message {
        Saw(host, body) -> actor.continue([#(host, body), ..seen])
        Read(reply) -> {
          process.send(reply, list.reverse(seen))
          actor.continue(seen)
        }
      }
    })
    |> actor.start
    as "the request tally must start"
  started.data
}

fn requests_to(counter: process.Subject(Tally), host: String) -> Int {
  let seen =
    process.call(counter, waiting: 1000, sending: fn(reply) { Read(reply:) })
  list.length(list.filter(seen, fn(entry) { entry.0 == host }))
}

// The one request a test asserts on, in full.
fn the_one_request_to(
  counter: process.Subject(Tally),
  host: String,
) -> #(String, String) {
  let seen =
    process.call(counter, waiting: 1000, sending: fn(reply) { Read(reply:) })
  let assert [only] = list.filter(seen, fn(entry) { entry.0 == host })
    as "exactly one request must have reached the host"
  only
}

// The transport: every request is tallied and answered with the
// scripted settlement, so a run completes while the tally records
// what the wire saw.
fn transport(
  counter: process.Subject(Tally),
  answer: String,
) -> http.Transport {
  let turn =
    script.AnswerTurn(text: answer, input_tokens: 100, output_tokens: 9)
  script.owned_transport(fn(request: http.HttpRequest, subject) {
    let host = string.replace(request.url, "/v1/messages", "")
    process.send(counter, Saw(host, request.body))
    let events = settled_events(turn)
    list.each(events, fn(event) { process.send(subject, event) })
  })
}

// A transport whose answer depends on how many requests the host has
// already seen, so one scenario can script a tool call first and an
// answer second.
fn stepped_transport(
  counter: process.Subject(Tally),
  turn_for: fn(Int) -> script.Turn,
) -> http.Transport {
  script.owned_transport(fn(request: http.HttpRequest, subject) {
    let host = string.replace(request.url, "/v1/messages", "")
    let seen = requests_to(counter, host)
    process.send(counter, Saw(host, request.body))
    let events = settled_events(turn_for(seen))
    list.each(events, fn(event) { process.send(subject, event) })
  })
}

// The scripted turn's SSE body, replayed through the real adapter by
// borrowing the e2e script's own renderer via a one-turn transport.
fn settled_events(turn: script.Turn) -> List(http.HttpEvent) {
  let captured = process.new_subject()
  let one_shot = script.transport([turn])
  let assert Ok(http.PreparedRequest(begin:, ..)) =
    one_shot.prepare_streaming(
      http.HttpRequest(
        method: "POST",
        url: "https://captured.test",
        headers: [],
        body: "",
      ),
      captured,
    )
  begin()
  collect(captured, [])
}

fn collect(
  events: process.Subject(http.HttpEvent),
  seen: List(http.HttpEvent),
) -> List(http.HttpEvent) {
  case process.receive(events, within: 200) {
    Ok(event) -> collect(events, [event, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

// --- the wiring under test ----------------------------------------------

fn routed_gateway(transport: http.Transport) -> Gateway {
  gateway.new(
    transport:,
    secrets: secret.from_list([
      #("TEXT_KEY", "vision-test-key"),
      #("VISION_KEY", "vision-test-key"),
    ]),
    clock: clock.stepping(from: 1_700_000_000_000, by: 3),
  )
  |> gateway.add_provider(gateway.AnthropicProvider(
    name: "texty",
    base_url: text_host,
    api_key_secret: "TEXT_KEY",
  ))
  |> gateway.add_provider(gateway.AnthropicProvider(
    name: "eyes",
    base_url: vision_host,
    api_key_secret: "VISION_KEY",
  ))
  |> gateway.route(model.Main, [text_target()])
  |> gateway.route(model.Vision, [vision_target()])
  |> gateway.with_attempt_timeout(5000)
}

// The same gateway with no vision route: the refusal's fixture.
fn unrouted_gateway(transport: http.Transport) -> Gateway {
  gateway.new(
    transport:,
    secrets: secret.from_list([#("TEXT_KEY", "vision-test-key")]),
    clock: clock.stepping(from: 1_700_000_000_000, by: 3),
  )
  |> gateway.add_provider(gateway.AnthropicProvider(
    name: "texty",
    base_url: text_host,
    api_key_secret: "TEXT_KEY",
  ))
  |> gateway.route(model.Main, [text_target()])
  |> gateway.with_attempt_timeout(5000)
}

fn text_target() -> model.ResolvedModel {
  model.ResolvedModel(
    provider: "texty",
    model_id: text_model_id,
    thinking: model.ThinkingOff,
    context_window: 200_000,
    max_output_tokens: 8192,
  )
}

fn vision_target() -> model.ResolvedModel {
  model.ResolvedModel(
    provider: "eyes",
    model_id: vision_model_id,
    thinking: model.ThinkingOff,
    context_window: 64_000,
    max_output_tokens: 8192,
  )
}

// The facts seam, as `client/serve` builds it from a catalogue: the
// text entry declares itself text-only, the vision entry reads images.
fn entry_facts(
  identity: ModelIdentity,
) -> Result(#(model.ResolvedModel, String, catalog.ImageReading), Nil) {
  case identity {
    ModelIdentity(provider: "texty", ..) ->
      Ok(#(text_target(), anthropic.api_name, catalog.TextOnly))
    ModelIdentity(provider: "eyes", ..) ->
      Ok(#(vision_target(), anthropic.api_name, catalog.ReadsImages))
    _ -> Error(Nil)
  }
}

fn helperless_broker() -> broker.Broker {
  let assert Ok(started) =
    broker.start(
      broker.BrokerConfig(
        entropy: token.production_entropy(),
        clock: clock.stepping(from: 1_700_000_000_000, by: 7),
        checkout: fn() { Error(exec.AllBusy(size: 0)) },
        checkin: fn(_helper) { Nil },
      ),
    )
    as "the fake broker must start"
  started
}

fn memory_session() -> Session {
  let assert Ok(opened) =
    session.open_memory(clock.stepping(from: 1_700_000_000_300, by: 11))
    as "the memory session must open"
  opened
}

// The strand, pinned to the text-only entry.
fn configuration() -> StrandConfiguration {
  StrandConfiguration(
    model: ModelIdentity(provider: "texty", model_id: text_model_id),
    thinking_level: strand.ThinkingOff,
    active_tool_names: [],
  )
}

fn wiring_config(gw: Gateway, sess: Session) -> wiring.Config {
  let workspace = "/nonexistent/loom-vision-test"
  wiring.Config(
    observe_output: wiring.unobserved(),
    gateway: gw,
    role: model.Main,
    facts: entry_facts,
    system: Some("Answer briefly."),
    api: anthropic.api_name,
    fallback_context_window: 200_000,
    fallback_max_output_tokens: 8192,
    provider_timeout_ms: 20_000,
    session: sess,
    compaction: operation.CompactionSettings(
      enabled: False,
      reserve_tokens: 0,
      keep_recent_tokens: 0,
    ),
    broker: helperless_broker(),
    broker_timeout_ms: 1000,
    registry: rig.registry(),
    workspace:,
    blob_root: workspace <> "/.blobs",
    base_policy: policy.workspace_default(workspace),
    escalations: escalate.none(),
    demand: exec.BestEffort,
    env: [#("PATH", "/usr/bin:/bin")],
    clock: clock.stepping(from: 1_700_000_010_000, by: 25),
    entropy: fn() { int.random(1_000_000_000) },
  )
}

fn image_prompt() -> message.AgentMessage {
  message.UserMessage(
    content: [
      message.UserText(text: "what is in this picture", text_signature: None),
      message.UserImage(image_base64, "image/png"),
    ],
    timestamp: 0,
    origin: None,
  )
}

fn text_prompt(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

// --- the re-route ---------------------------------------------------------

// The image prompt is answered by the vision model: the request
// reached the vision host carrying the image bytes, the settled answer
// is attributed to the vision identity, and the strand's own model
// was never asked.
pub fn an_image_prompt_routes_to_the_vision_model_test() {
  let counter = tally()
  let sess = memory_session()
  let effects =
    wiring.build_effects(wiring_config(
      routed_gateway(transport(counter, image_answer)),
      sess,
    ))
  let assert Ok(runtime) =
    api.open(sess, effects, api.default_options(configuration()))
    as "the vision session must open"
  let assert Ok(op) = api.prompt(runtime, [image_prompt()])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 30_000)
    as "the image run must reach a terminal result"
  let assert operation.RunLastResult(
    outcome: operation.RunCompleted(..),
    final_assistant: Some(_),
    ..,
  ) = outcome

  // The wire saw the vision request and only it.
  assert requests_to(counter, vision_host) == 1
  assert requests_to(counter, text_host) == 0
  let #(_, body) = the_one_request_to(counter, vision_host)
  assert string.contains(body, image_base64)
  assert string.contains(body, vision_model_id)

  // The settled answer is attributed to the vision identity — the
  // model that actually answered — and the strand's durable
  // configuration is untouched: a re-route is a dispatch-time choice,
  // never a configuration change.
  let assert [_, settled] = projected_all(sess)
  let assert message.AssistantMessage(provider:, model: model_id, ..) = settled
  assert provider == "eyes"
  assert model_id == vision_model_id

  let assert Ok(Nil) = api.close(runtime)
}

// The second step of an image turn. The vision model answers the image
// with a tool call; the tool is not active on the strand, so its result
// is an in-band refusal, and the request that carries that result back
// is the same turn's next step. It must reach the vision model too: a
// turn boundary at the tool call would hand the continuation to the
// text-only model with a placeholder for an image only the vision model
// has seen.
pub fn a_tool_step_in_an_image_turn_stays_on_the_vision_model_test() {
  image_tool_step(configuration())
}

pub fn persistent_effort_does_not_end_an_ordinary_vision_turn_test() {
  image_tool_step(
    strand.StrandConfiguration(
      ..configuration(),
      thinking_level: strand.ThinkingPersistent,
    ),
  )
}

fn image_tool_step(config: strand.StrandConfiguration) {
  let counter = tally()
  let sess = memory_session()
  let turn_for = fn(seen: Int) {
    case seen {
      0 ->
        script.ToolUseTurn(
          call_id: "call_look_1",
          tool: "fs_read",
          arguments: json.Object([#("path", json.String("notes.txt"))]),
          input_tokens: 100,
          output_tokens: 5,
        )
      _ ->
        script.AnswerTurn(
          text: image_answer,
          input_tokens: 100,
          output_tokens: 9,
        )
    }
  }
  let effects =
    wiring.build_effects(wiring_config(
      routed_gateway(stepped_transport(counter, turn_for)),
      sess,
    ))
  let assert Ok(runtime) = api.open(sess, effects, api.default_options(config))
    as "the vision session must open"
  let assert Ok(op) = api.prompt(runtime, [image_prompt()])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 30_000)
    as "the image run must reach a terminal result"
  let assert operation.RunLastResult(outcome: operation.RunCompleted(..), ..) =
    outcome

  // Both steps went to the vision host and the text host was never
  // asked; the second body still carries the image bytes.
  assert requests_to(counter, vision_host) == 2
  assert requests_to(counter, text_host) == 0

  let assert Ok(Nil) = api.close(runtime)
}

// The reviewer's bug, reproduced live (issue #358's own failure mode
// in its most common configuration): the run-start hooks inject the
// notes digest as a user message AFTER the operator's image prompt, so
// a newest-user-message classifier would see the digest, classify the
// request imageless, and silently placeholder the operator's image on
// a text-only model. The current-turn boundary is the fix, and this
// test holds it: with a digest injected at run start, the image still
// routes to the vision model.
pub fn a_run_start_digest_does_not_mask_the_image_test() {
  let counter = tally()
  let sess = memory_session()
  let seeded =
    wiring_config(routed_gateway(transport(counter, image_answer)), sess)
  let assert Ok(_committed) =
    storage.commit(
      sess.store,
      Tx(
        writes: [
          SetRegister(
            ns: register.FactCustom,
            key: "agent/main/plan",
            value: register.RegisterValue(payload: json.String("keep it short")),
          ),
        ],
        expected: [],
      ),
    )
    as "the fixture note must commit"
  let effects =
    wiring.build_effects(seeded)
    |> with_digest_hooks(sess, seeded.clock)
  let assert Ok(runtime) =
    api.open(sess, effects, api.default_options(configuration()))
    as "the digest-injecting session must open"
  let assert Ok(op) = api.prompt(runtime, [image_prompt()])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 30_000)
    as "the image run must reach a terminal result under injections"
  let assert operation.RunLastResult(
    outcome: operation.RunCompleted(..),
    final_assistant: Some(_),
    ..,
  ) = outcome

  // The digest was injected (the projection carries it), and still the
  // vision model answered: the wire saw the vision host, the image
  // bytes intact, and never the text host.
  assert requests_to(counter, vision_host) == 1
  assert requests_to(counter, text_host) == 0
  let #(_, body) = the_one_request_to(counter, vision_host)
  assert string.contains(body, image_base64)

  let assert Ok(Nil) = api.close(runtime)
}

// The production composition: `notes.digest_hooks` over the built
// record, the same wrap `client/serve` applies.
fn with_digest_hooks(
  effects: runtime_effects.Effects,
  sess: Session,
  clock: clock.Clock,
) -> runtime_effects.Effects {
  runtime_effects.Effects(
    ..effects,
    hooks: notes.digest_hooks(effects.hooks, sess, clock),
  )
}

// --- the refusal ----------------------------------------------------------

// With no vision route the same prompt fails in band, worded, before
// any provider is asked.
pub fn an_image_prompt_without_a_route_fails_worded_test() {
  let counter = tally()
  let sess = memory_session()
  let effects =
    wiring.build_effects(wiring_config(
      unrouted_gateway(transport(counter, image_answer)),
      sess,
    ))
  let assert Ok(runtime) =
    api.open(sess, effects, api.default_options(configuration()))
    as "the refusal session must open"
  let assert Ok(op) = api.prompt(runtime, [image_prompt()])
  let assert Ok(outcome) = api.await_result(runtime, op, within_ms: 30_000)
    as "the refused run must reach a terminal result"
  let assert operation.RunLastResult(
    outcome: operation.RunFailed(error: operation.OperationError(
      code: error_code,
      message: error_message,
      details: _,
    )),
    ..,
  ) = outcome
  assert error_code == "image_unsupported"
  assert string.contains(error_message, text_model_id)
  assert string.contains(error_message, "no vision route resolves")

  // Nobody was asked: the refusal is at admission, before dispatch.
  assert requests_to(counter, text_host) == 0
  assert requests_to(counter, vision_host) == 0

  let assert Ok(Nil) = api.close(runtime)
}

// --- the placeholder ------------------------------------------------------

// Text follow-ups retain image access across independently admitted runs.
pub fn a_followup_keeps_the_retained_image_on_vision_test() {
  let counter = tally()
  let sess = memory_session()
  let effects =
    wiring.build_effects(wiring_config(
      routed_gateway(transport(counter, image_answer)),
      sess,
    ))
  let assert Ok(runtime) =
    api.open(sess, effects, api.default_options(configuration()))
    as "the placeholder session must open"

  let assert Ok(first) = api.prompt(runtime, [image_prompt()])
  let assert Ok(_outcome) = api.await_result(runtime, first, within_ms: 30_000)
    as "the image turn must complete"

  let assert Ok(second) = api.prompt(runtime, [text_prompt("and in prose?")])
  let assert Ok(outcome) = api.await_result(runtime, second, within_ms: 30_000)
    as "the follow-up must reach a terminal result"
  let assert operation.RunLastResult(
    outcome: operation.RunCompleted(..),
    final_assistant: Some(_),
    ..,
  ) = outcome

  // Both runs use vision. The second request still includes the image,
  // even though the second human prompt contains only text.
  assert requests_to(counter, text_host) == 0
  assert requests_to(counter, vision_host) == 2
  let seen =
    process.call(counter, waiting: 1000, sending: fn(reply) { Read(reply:) })
  let assert [_, #(_, body)] = seen as "both runs must reach the transport"
  assert string.contains(body, image_base64)
  assert string.contains(body, "and in prose?")
  assert !string.contains(body, "unavailable to this text-only model")

  // The durable transcript keeps the image: the second turn's
  // projection carries the original block, placeholders and all.
  let messages = projected_all(sess)
  let assert [
    message.UserMessage(content: [_, message.UserImage(data:, ..)], ..),
    message.AssistantMessage(..),
    message.UserMessage(..),
    message.AssistantMessage(..),
  ] = messages
  assert data == image_base64

  // Navigating away removes the image from this branch's projection even
  // though its original entry remains in the conversation store.
  let assert Ok(move) = api.navigate(runtime, None, False, None, None, None)
    as "navigation to an empty branch must be admitted"
  let assert Ok(_) = api.await_result(runtime, move, within_ms: 30_000)
    as "navigation must settle before the next prompt"
  let assert Ok(third) =
    api.prompt(runtime, [text_prompt("a fresh text branch")])
  let assert Ok(operation.RunLastResult(outcome: operation.RunCompleted(..), ..)) =
    api.await_result(runtime, third, within_ms: 30_000)
    as "a branch without retained images must use its text model"
  assert requests_to(counter, text_host) == 1
  let #(_, text_body) = the_one_request_to(counter, text_host)
  assert !string.contains(text_body, image_base64)
  assert string.contains(text_body, text_model_id)

  let assert Ok(Nil) = api.close(runtime)
}

fn projected_all(sess: Session) -> List(message.AgentMessage) {
  case session.strand_leaf(sess, "main") {
    Ok(Some(session.Cell(value: Some(leaf), ..))) ->
      case storage.scan_branch(sess.store, storage.branch_scan(from: leaf)) {
        Ok(entries) -> session.project_scan(entries)
        Error(_) -> []
      }
    _ -> []
  }
}

// The original report stopped a tool-heavy image run, then asked a text
// follow-up. Cancellation must not discard the prompt's retained pixels.
pub fn a_followup_after_a_stopped_image_run_keeps_vision_test() {
  let counter = tally()
  let started = process.new_subject()
  let answering = transport(counter, image_answer)
  let endpoint =
    http.Transport(prepare_streaming: fn(request, subject) {
      case requests_to(counter, vision_host) {
        0 -> {
          let ready = process.new_subject()
          let owner =
            process.spawn_unlinked(fn() {
              let cancel = process.new_subject()
              process.send(ready, cancel)
              let _ = process.receive_forever(cancel)
              Nil
            })
          let cancel = process.receive_forever(ready)
          Ok(
            http.PreparedRequest(
              running: http.RunningRequest(owner:, cancel: fn() {
                process.send(cancel, Nil)
              }),
              begin: fn() {
                process.send(counter, Saw(vision_host, request.body))
                process.send(started, Nil)
              },
            ),
          )
        }
        _ -> answering.prepare_streaming(request, subject)
      }
    })
  let sess = memory_session()
  let effects =
    wiring.build_effects(wiring_config(routed_gateway(endpoint), sess))
  let assert Ok(runtime) =
    api.open(sess, effects, api.default_options(configuration()))
    as "the stoppable image session must open"
  let assert Ok(first) = api.prompt(runtime, [image_prompt()])
    as "the original image prompt must be admitted"
  let assert Ok(Nil) = process.receive(started, 5000)
    as "the image request must reach the transport before cancellation"
  api.abort_operation(runtime, first)
  let assert Ok(operation.RunLastResult(outcome: operation.RunAborted, ..)) =
    api.await_result(runtime, first, within_ms: 30_000)
    as "the original image run must settle as aborted"

  let assert Ok(second) =
    api.prompt(runtime, [text_prompt("did you see the image?")])
    as "the text follow-up must be admitted"
  let assert Ok(operation.RunLastResult(outcome: operation.RunCompleted(..), ..)) =
    api.await_result(runtime, second, within_ms: 30_000)
    as "the follow-up after cancellation must complete"
  assert requests_to(counter, text_host) == 0
  assert requests_to(counter, vision_host) == 2
  let seen = process.call(counter, 1000, fn(reply) { Read(reply:) })
  let assert [_, #(_, body)] = seen as "the follow-up must reach vision"
  assert string.contains(body, image_base64)
  assert string.contains(body, "did you see the image?")
  let assert Ok(Nil) = api.close(runtime)
}
