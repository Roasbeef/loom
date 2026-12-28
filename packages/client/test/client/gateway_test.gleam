//// The hub's protocol conduct: strict envelopes answered in-band,
//// unknown names tolerated with `unsupported`, subscription gating,
//// and the semantic error codes of the command table.

import broker/escalation as broker_escalation
import broker/internal/call
import broker/policy.{type Grant}
import client/advisor
import client/advisorguard
import client/approval_ceiling
import client/attention
import client/blocksummary
import client/blocksummarybook
import client/catalog
import client/daemon/ui_socket
import client/delegate_outbox
import client/directories
import client/escalate
import client/evolution/control as evolution_control
import client/evolution/store as evolution_store
import client/gateway
import client/goalcommand
import client/grants
import client/memory_config
import client/memory_overview
import client/notice
import client/permissions
import client/profile_switch
import client/project_jail
import client/proposals
import client/protocol
import client/provider_relay
import client/remote_child
import client/remote_escalation
import client/remote_escalation_store
import client/remote_spawn
import client/schedule
import client/scheduleadmin
import client/serve
import core/accounting
import core/clock
import core/entry as core_entry
import core/ids
import core/json
import core/message
import core/register
import core/tx
import core/usage_evidence
import events/bus
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/system
import gleam/result
import gleam/string
import host/skill
import machine/codec
import machine/operation
import machine/planner
import machine/strand as machine_strand
import provider/model
import provider/stream
import runtime/api
import runtime/effects
import runtime/escalation as durable
import runtime/lineage
import runtime/writer
import session/session
import session_view/advisor_pending as terminal_nudges
import session_view/block_summary as terminal_summaries
import session_view/btw
import session_view/notes_view as terminal_notes
import session_view/operator as session_operator
import session_view/remembered as session_remembered
import simplifile
import storage/access
import storage/catalogue
import storage/storage
import support/addresses
import support/fake_orchestrators
import support/internal/ffi_memory
import support/tool_registry
import tools/agent
import tools/directory_access
import tools/history
import tools/tool
import web_view/thread_send
import weft
import weft/actor
import weft/poll

// --- wiring ----------------------------------------------------------------

@internal
pub type Harness {
  Harness(
    hub: gateway.Gateway,
    connection: Int,
    inbox: Subject(String),
    runtime: api.Runtime,
    commits: process.Pid,
  )
}

fn start_harness() -> Harness {
  start_harness_with(catalog: None)
}

// The host whose scheduling plane is open, over a scripted door.
fn start_harness_with_schedules(admin: scheduleadmin.Admin) -> Harness {
  start_harness_full(
    None,
    Some(tool_registry.built_in(None, None, None, None, None)),
    Some(admin),
  )
}

// Every harness but one carries the production tool registry, so
// `set_config active_tools` has the same registry to validate against
// that the effect wiring dispatches through.
fn start_harness_with(catalog catalogue: Option(catalog.Catalog)) -> Harness {
  start_harness_full(
    catalogue,
    Some(tool_registry.built_in(None, None, None, None, None)),
    None,
  )
}

// The host that configured no registry: active-set changes have
// nothing to check against and are refused.
fn start_harness_without_registry() -> Harness {
  start_harness_full(None, None, None)
}

// A two-entry catalogue whose second entry ("fallback") is routed but
// not the main head, so switching to it exercises the interesting
// half of set-by-name.
fn test_catalog() -> catalog.Catalog {
  catalog.Catalog(
    models: [
      catalog.CatalogModel(
        name: "acme",
        dialect: catalog.Anthropic,
        base_url: "https://acme.test",
        api_key_env: "ACME_KEY",
        model_id: "loom-1",
        context_window: 100_000,
        max_output_tokens: 4096,
        thinking: model.ThinkingOff,
        pricing: None,
        vision: catalog.TextOnly,
        max_images: 8,
        cyber_access: None,
        service_tier: None,
      ),
      catalog.CatalogModel(
        name: "fallback",
        dialect: catalog.OpenAiCompatible,
        base_url: "https://fallback.test/v1",
        api_key_env: "FALLBACK_KEY",
        model_id: "fb-9",
        context_window: 64_000,
        max_output_tokens: 2048,
        thinking: model.ThinkingOff,
        pricing: None,
        vision: catalog.TextOnly,
        max_images: 8,
        cyber_access: None,
        service_tier: None,
      ),
    ],
    roles: [#(model.Main, ["acme", "fallback"])],
    profiles: [],
    mcp_servers: [],
    lsp_servers: [],
  )
}

// The one assistant turn every scripted provider in this module answers
// with. Named here because two surfaces now send it: the settling default
// and the parked one the queue tests release by hand.
fn scripted_answer() -> message.AgentMessage {
  message.AssistantMessage(
    content: [message.AssistantText(text: "ok", text_signature: None)],
    api: "test",
    provider: "acme",
    model: "loom-1",
    response_model: None,
    response_id: None,
    diagnostics: None,
    usage: accounting.unknown_usage(usage_evidence.Other),
    stop_reason: message.Stop,
    deferred: None,
    error_message: None,
    raw_stop_reason: None,
    end_turn: Some(True),
    timestamp: 0,
  )
}

fn start_harness_full(
  catalogue: Option(catalog.Catalog),
  registry: Option(tool.Registry),
  schedules: Option(scheduleadmin.Admin),
) -> Harness {
  start_harness_reserved(
    catalogue,
    registry,
    schedules,
    None,
    SettlingProvider,
    None,
  )
}

// The host whose hub listens on an event bus, so a tail published there
// can be watched arriving at the attached client as a pushed frame.
fn start_harness_on_bus(events_bus: bus.Bus) -> Harness {
  start_harness_reserved(
    None,
    None,
    None,
    None,
    SettlingProvider,
    Some(events_bus),
  )
}

/// Builds the same scripted gateway against a daemon-reserved canonical ID.
@internal
pub fn reserved_fixture(id: ids.SessionId) -> Harness {
  start_harness_reserved(None, None, None, Some(id), SettlingProvider, None)
}

/// Builds a reserved session whose provider stays parked until cancellation.
///
/// ## Examples
///
/// ```gleam
/// // The wire drain fixture uses parked_reserved_fixture as its builder.
/// ```
@internal
pub fn parked_reserved_fixture(id: ids.SessionId) -> Harness {
  let gate = start_gate()
  start_harness_reserved(
    None,
    None,
    None,
    Some(id),
    ScriptedProvider(parked_provider(gate)),
    None,
  )
}

// The provider a harness runs its runs against. The default settles the
// first turn immediately, which is what every command test wants and what
// makes a prompt's entry readable in the same breath. A supplied surface
// is how a test gets a strand that is *actually* busy — nothing else in
// this fixture can hold an operation open.
type Provider {
  SettlingProvider
  ScriptedProvider(surface: effects.ProviderSurface)

  // Manual compaction needs generation admitted by its structural decision.
  SummarizingProvider(surface: effects.ProviderSurface)
}

fn start_harness_reserved(
  catalogue,
  registry,
  schedules,
  reserved,
  provider: Provider,
  on_bus: Option(bus.Bus),
) -> Harness {
  start_harness_reserved_goal(
    catalogue,
    registry,
    schedules,
    reserved,
    provider,
    on_bus,
    None,
  )
}

// The same harness with the operator's goal seam wired, which is the
// door the goal commands dispatch through. The seam is scripted at the
// harness level because the gateway's coverage is the command surface —
// the actor behind it has its own suite.
fn start_harness_reserved_goal(
  catalogue,
  registry,
  schedules,
  reserved,
  provider: Provider,
  on_bus: Option(bus.Bus),
  goal: Option(goalcommand.Seam),
) -> Harness {
  start_harness_adjusted(
    catalogue,
    registry,
    schedules,
    reserved,
    provider,
    on_bus,
    goal,
    fn(options) { options },
  )
}

// The same harness with a last word on the hub's options, for a test whose
// seam no other builder supplies.
fn start_harness_adjusted(
  catalogue,
  registry,
  schedules,
  reserved,
  provider: Provider,
  on_bus: Option(bus.Bus),
  goal: Option(goalcommand.Seam),
  adjust: fn(gateway.Options) -> gateway.Options,
) -> Harness {
  let assert Ok(session) =
    session.open_memory(clock.stepping(from: 1_756_000_000_000, by: 3))
  case reserved {
    None -> Nil
    Some(id) -> {
      let assert Ok(_) = session.ensure_reserved_id(session, id)
        as "the gateway fixture uses the daemon's canonical identity"
      Nil
    }
  }
  let assert Ok(counter) =
    actor.new(1)
    |> actor.on_message(fn(next, reply: Subject(Int)) {
      process.send(reply, next)
      actor.continue(next + 1)
    })
    |> actor.start
  let entropy = fn() {
    9_000_000
    + process.call(counter.data, waiting: 1000, sending: fn(reply) { reply })
    * 7919
  }
  let name = addresses.new()
  let forwarder_name = addresses.new()
  let assert Ok(forwarder) =
    gateway.commit_forwarder(to: name, as_name: forwarder_name)
  let effects =
    effects.Effects(
      clock: clock.stepping(from: 1_756_000_000_000, by: 3),
      entropy:,
      timers: effects.real_timers(),
      provider: case provider {
        ScriptedProvider(surface:) | SummarizingProvider(surface:) -> surface
        SettlingProvider ->
          effects.ProviderSurface(timeout_ms: 1000, request: fn(_spec) {
            let events = process.new_subject()
            let assert Ok(settled) = stream.settle(scripted_answer())
            process.send(
              events,
              stream.Settled(
                message: settled,
                accounting: accounting.from_usage(accounting.unknown_usage(
                  usage_evidence.Other,
                )),
              ),
            )
            stream.immediate(events:, cancel: fn() { Nil })
          })
      },
      tools: effects.ToolSurface(
        clear: fn(_query) { effects.ClearanceRefused(reason: "no tools") },
        run: fn(_run) { effects.ToolFailed(reason: "no tools") },
        action_digest: fn(_arguments) { "" },
        replay_still_safe: fn(_name) { False },
        execution_mode: fn(_name) { effects.ExclusiveExecution },
        recover: None,
      ),
      hooks: case provider {
        SummarizingProvider(_) ->
          effects.Hooks(
            ..effects.default_hooks(),
            structural_decision: fn(_, _) { planner.VerdictGenerate },
          )
        SettlingProvider | ScriptedProvider(_) -> effects.default_hooks()
      },
    )
  let configuration =
    machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: [],
    )
  let options = api.default_options(configuration)
  let assert Ok(runtime) =
    api.open(
      session,
      effects,
      api.Options(
        ..options,
        poll_interval_ms: 25,
        idle_poll_interval_ms: 25,
        subscribers: [
          writer.Routed(forwarder_name),
        ],
      ),
    )
  // Network fixtures make every old whole-history path an executable
  // failure. What "whole" means is the bound, not the call: since
  // `protocol-change/018` the network hub pulls above its own high-water
  // on every commit hint, so it scans — always from a lower bound it
  // computed, never from the beginning. The guards below therefore refuse
  // a scan with no lower bound and pass one that names a bound through to
  // the real backend. That is a check on the query's shape, not its size:
  // the prime at start names sequence one and reads the whole history
  // once, which is the same read the host fixture always made.
  // The separate snapshot_reader still borrows the real backend capability.
  let backend = runtime.session.store
  let runtime = case reserved {
    None -> runtime
    Some(_) ->
      api.Runtime(
        ..runtime,
        session: session.Session(
          ..runtime.session,
          store: storage.Storage(
            ..backend,
            scan_entries: fn(handle, query: storage.EntryScan) {
              case query.from_seq {
                Some(_) -> backend.scan_entries(handle, query)
                None -> panic as "network path must not scan whole entries"
              }
            },
            // The prime reads entry heads rather than entries, so the
            // same bound is enforced on that read too.
            scan_entry_heads: fn(handle, query: storage.EntryScan) {
              case query.from_seq {
                Some(_) -> backend.scan_entry_heads(handle, query)
                None -> panic as "network path must not scan whole entry heads"
              }
            },
            scan_branch: fn(handle, query: storage.BranchScan) {
              case query.cursor {
                Some(_) -> backend.scan_branch(handle, query)
                None -> panic as "network path must not scan whole branches"
              }
            },
            scan_usage: fn(handle, query: storage.UsageScan) {
              case query.from_seq {
                Some(_) -> backend.scan_usage(handle, query)
                None -> panic as "network path must not scan whole usage history"
              }
            },
            get_entries: fn(_, _) {
              panic as "network path must not decode whole entry records"
            },
          ),
        ),
      )
  }
  let options = gateway.default_options("sess-01", runtime)
  let options = case catalogue {
    Some(catalogue) -> gateway.with_catalog(options, catalogue)
    None -> options
  }
  let options = case registry {
    Some(registry) -> gateway.with_registry(options, registry)
    None -> options
  }
  let options = case schedules {
    Some(admin) -> gateway.with_schedules(options, admin)
    None -> options
  }
  let options = case on_bus {
    Some(events_bus) -> gateway.with_bus(options, events_bus)
    None -> options
  }
  let options = case goal {
    Some(seam) -> gateway.with_goal_control(options, seam)
    None -> options
  }
  let options = adjust(options)
  let assert Ok(_started) = case reserved {
    None -> gateway.start_host_fixture(options, name)
    Some(_) -> gateway.start(options, name)
  }
  let hub = gateway.Gateway(name:)
  let inbox = process.new_subject()
  let assert Ok(connection) =
    gateway.attach(hub, fn(frame) { process.send(inbox, frame) })
    as "the live gateway must attach the test client"
  Harness(hub:, connection:, inbox:, runtime:, commits: forwarder.pid)
}

fn send_raw(harness: Harness, frame: String) -> Nil {
  gateway.handle_text(harness.hub, harness.connection, frame)
}

fn send(harness: Harness, id: Int, command: protocol.Command) -> Nil {
  // Historical host fixtures answer the question currently displayed. Tests
  // for delayed answers supply an explicit sequence and bypass this shorthand.
  let command = case command {
    protocol.Approve(escalation_id, grants, action, 0) ->
      protocol.Approve(
        escalation_id,
        grants,
        action,
        current_question_seq(harness, escalation_id),
      )
    protocol.Deny(escalation_id, 0) ->
      protocol.Deny(escalation_id, current_question_seq(harness, escalation_id))
    other -> other
  }
  send_raw(
    harness,
    protocol.encode_command(protocol.CommandEnvelope(id:, command:)),
  )
}

fn current_question_seq(harness: Harness, id: String) -> Int {
  case api.escalation_cell(harness.runtime, id) {
    Ok(cell) -> cell.seq
    _ -> 0
  }
}

// One authenticated attachment on a *host fixture* hub: it subscribes with
// a cast and reads the snapshot back off the shared sink, because a host
// hub answers every command through the sink.
fn authenticated(
  harness: Harness,
  role: access.Authority,
  socket: process.Pid,
) {
  let #(handle, auth, closed) =
    attach_socket(
      harness.hub,
      harness.runtime,
      harness.inbox,
      access.Principal("alice", "Alice", access.MemberPrincipal),
      role,
      socket,
    )
  gateway.connection_text(handle, subscribe_frame(harness.runtime, 700))
  let _snapshot = next_reply(harness, 700, 8)
  #(handle, auth, closed)
}

// The same attachment on a *network* hub, which answers a command through
// the request's own reply capability and reserves the sink for frames it
// pushed. Two freedoms the push tests need: a peer whose frames are not
// mixed with another's, and a second hub whose priming is the thing under
// test.
fn network_socket(
  hub: gateway.Gateway,
  runtime: api.Runtime,
  inbox: Subject(String),
  principal: access.Principal,
  role: access.Authority,
) {
  let #(handle, auth, closed) =
    attach_socket(hub, runtime, inbox, principal, role, process.self())
  let assert Ok(_snapshot) =
    gateway.connection_request(handle, subscribe_frame(runtime, 700))
    as "the network attachment subscribes"

  // A subscribe is announced to every subscribed peer, the newcomer
  // included (`protocol-change/054`), so the first frame pushed to a new
  // socket is its own join: a roster with no `reply_to` and no `seq` that
  // names this connection. Reading it here states that order once for
  // every push test, and each of them then sees only the frame it is about.
  let joined = next_on(inbox)
  assert joined.reply_to == None
  assert joined.seq == None
  let assert Ok(peers) = roster_of(joined)
    as "the first frame pushed to a subscriber is its own join"
  assert list.contains(peers, "connection-" <> principal.id)
  #(handle, auth, closed)
}

// The connection ids a pushed roster names, in the order the hub sent them.
// Any other frame is an error, so a test that expects a roster and reads
// something else fails at the read rather than on a later count.
fn roster_of(envelope: protocol.EventEnvelope) -> Result(List(String), Nil) {
  case envelope.event {
    protocol.PresenceEvent(peers) -> Ok(list.filter_map(peers, peer_connection))
    _ -> Error(Nil)
  }
}

fn peer_connection(peer: json.JsonValue) -> Result(String, Nil) {
  case peer {
    json.Object(fields) ->
      case list.key_find(fields, "connection_id") {
        Ok(json.String(id)) -> Ok(id)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn subscribe_frame(runtime: api.Runtime, id: Int) -> String {
  protocol.encode_command(protocol.CommandEnvelope(
    id:,
    command: protocol.Subscribe(
      ids.session_id_to_string(api.session_id(runtime)),
      None,
    ),
  ))
}

fn attach_socket(
  hub: gateway.Gateway,
  runtime: api.Runtime,
  inbox: Subject(String),
  principal: access.Principal,
  role: access.Authority,
  socket: process.Pid,
) {
  attach_socket_from(
    hub,
    runtime,
    inbox,
    principal,
    role,
    socket,
    None,
    gateway.SocketDoor,
  )
}

// The same attachment for a web page that belongs to a browser sign-in. The
// page is admitted under the digest below and carries the sign-in's own
// fingerprint beside it, which is what the daemon does for a `loom ui` page.
fn attach_socket_from(
  hub: gateway.Gateway,
  runtime: api.Runtime,
  inbox: Subject(String),
  principal: access.Principal,
  role: access.Authority,
  socket: process.Pid,
  signin: Option(String),
  door: gateway.Door,
) {
  let assert Ok(digest) = access.credential_digest(string.repeat("a", 64))
    as "the fixture digest is valid"
  let closed = process.new_subject()
  let assert Ok(auth) =
    actor.new(Ok(#(principal, role)))
    |> actor.on_message(fn(state, message) {
      case message {
        ReadAuth(reply) -> {
          process.send(reply, state)
          actor.continue(state)
        }
        ChangeAuth(value, reply) -> {
          process.send(reply, Nil)
          actor.continue(value)
        }
      }
    })
    |> actor.start
    as "the authorization fixture starts"
  let session_id = ids.session_id_to_string(api.session_id(runtime))
  let assert Ok(handle) =
    gateway.attach_authenticated(
      hub,
      gateway.Binding(
        session_id,
        "epoch",
        "incarnation",
        "connection-" <> principal.id,
        principal,
        role,
        digest,
        signin,
        door,
      ),
      fn() {
        call.try_call(auth.data, waiting: 1000, sending: ReadAuth)
        |> result.unwrap(Error("authority fixture unavailable"))
      },
      fn(frame) { process.send(inbox, frame) },
      fn() { process.send(closed, Nil) },
      fn() { Nil },
      socket,
    )
    as "authenticated attachment succeeds"
  #(handle, auth.data, closed)
}

type AuthMessage {
  ReadAuth(Subject(Result(#(access.Principal, access.Authority), String)))
  ChangeAuth(
    Result(#(access.Principal, access.Authority), String),
    Subject(Nil),
  )
}

pub fn evolution_dispatch_preserves_native_identity_test() {
  let calls = process.new_subject()
  let seam =
    evolution_control.Seam(command: fn(authority, principal, _via, action, _) {
      process.send(calls, #(authority, principal, action))
      Ok(json.Object([#("generation", json.Int(3))]))
    })
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, seam),
    )
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      771,
      protocol.Evolution(
        "approve",
        json.Object([
          #("authority", json.String("owner")),
          #("principal", json.String("forged")),
        ]),
      ),
    )),
  )
  let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
    next_reply(harness, 771, 8).event
    as "the authenticated seam returns a correlated receipt"
  assert process.receive(calls, within: 1000)
    == Ok(#(access.Participant(access.Operator), "alice", "approve"))
}

pub fn evolution_observer_reads_but_never_mutates_test() {
  let calls = process.new_subject()
  let seam =
    evolution_control.Seam(command: fn(authority, principal, _via, action, _) {
      process.send(calls, #(authority, principal, action))
      Ok(json.Object([]))
    })
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, seam),
    )
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  list.each(
    ["approve", "core_upgrade", "core_downgrade", "core_status"],
    fn(action) {
      gateway.connection_text(
        handle,
        protocol.encode_command(protocol.CommandEnvelope(
          772,
          protocol.Evolution(action, json.Object([])),
        )),
      )
      let assert protocol.ErrorEvent(code: "forbidden", ..) =
        next_reply(harness, 772, 8).event
        as "observer requests never reach owner-only component controls"
      assert process.receive(calls, within: 1) == Error(Nil)
    },
  )

  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      773,
      protocol.Evolution("status", json.Object([])),
    )),
  )
  let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
    next_reply(harness, 773, 8).event
    as "bounded status reads remain available to visible observers"
  assert process.receive(calls, within: 1000)
    == Ok(#(access.Participant(access.Observer), "alice", "status"))
}

pub fn authenticated_observer_cannot_mutate_test() {
  let harness = start_harness()
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      701,
      protocol.SetConfig(
        None,
        json.Object([#("queue_mode", json.String("one_at_a_time"))]),
      ),
    )),
  )
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    next_reply(harness, 701, 8).event
    as "observers cannot change shared settings"
  assert api.fact_cell(harness.runtime, "client/run_settings") == Ok(None)
}

pub fn authenticated_prompt_captures_human_origin_test() {
  let harness = start_harness()
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      702,
      protocol.Prompt("main", "hello"),
    )),
  )
  let assert protocol.EntryEvent(protocol.EntryRecord(
    entry: core_entry.MessageEntry(
      message: message.UserMessage(origin: author, ..),
      ..,
    ),
    ..,
  )) = next_reply(harness, 702, 16).event
    as "the prompt is admitted as a user entry"
  assert author == Some(message.Origin("alice", "Alice"))
}

pub fn revoked_connection_closes_before_command_admission_test() {
  let harness = start_harness()
  let #(handle, auth, closed) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  process.call(auth, waiting: 1000, sending: ChangeAuth(Error("revoked"), _))
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      703,
      protocol.SetConfig(
        None,
        json.Object([#("queue_mode", json.String("one_at_a_time"))]),
      ),
    )),
  )
  let assert Ok(Nil) = process.receive(closed, within: 1000)
    as "revocation closes the socket"
  assert api.fact_cell(harness.runtime, "client/run_settings") == Ok(None)
}

pub fn shared_configuration_commits_complete_defaults_and_origin_test() {
  let harness = start_harness()
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      704,
      protocol.SetConfig(
        Some("main"),
        json.Object([
          #("queue_mode", json.String("one_at_a_time")),
          #("tool_execution", json.String("sequential")),
          #("thinking_level", json.String("high")),
        ]),
      ),
    )),
  )
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(_)) =
    next_reply(harness, 704, 8).event
    as "the committed shared value is returned"
  let assert Ok(defaults) = api.run_defaults_cell(harness.runtime)
    as "fresh reads see durable defaults"
  assert defaults.settings.steering_mode == operation.OneAtATime
  assert defaults.settings.tool_execution == operation.Sequential
  assert defaults.origin == Some(message.Origin("alice", "Alice"))
  let assert Ok(Some(cell)) =
    api.fact_cell(harness.runtime, "client/config_origin/main")
    as "the same transaction persisted strand attribution"
  assert cell.value
    == json.Object([
      #(
        "origin",
        json.Object([
          #("principal", json.String("alice")),
          #("name", json.String("Alice")),
        ]),
      ),
    ])
}

pub fn malformed_shared_defaults_refuse_new_admission_test() {
  let harness = start_harness()
  let assert Ok(_) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        [
          tx.SetRegister(
            register.FactCustom,
            "client/run_settings",
            register.value(json.Null),
          ),
        ],
        [],
      ),
    )
    as "the corrupt fixture cell is written"
  let assert Error(api.ReadFailed(_)) = api.run_defaults_cell(harness.runtime)
    as "present corruption is not host defaults"
  let assert Error(api.ReadFailed(_)) =
    api.prompt(harness.runtime, [
      message.UserMessage(
        content: [message.UserText("must not run", None)],
        timestamp: 1,
        origin: None,
      ),
    ])
    as "new execution must refuse malformed defaults"
}

pub fn original_socket_kill_removes_presence_without_detach_test() {
  let harness = start_harness()
  let assert Ok(socket) =
    actor.new(Nil)
    |> actor.on_message(fn(state, _: Nil) { actor.continue(state) })
    |> actor.start
    as "the socket lifetime fixture starts"
  process.unlink(socket.pid)
  let #(_, _, _) =
    authenticated(harness, access.Participant(access.Operator), socket.pid)
  assert gateway.attached(harness.hub) == 2
  process.kill(socket.pid)
  let monitor = process.monitor(socket.pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(within: 1000)
    as "the original socket is dead"

  // A mailbox barrier observes the monitor-driven removal, without on_close.
  let assert poll.Answered(Nil) =
    poll.until(within: 1000, every: 1, attempt: fn() {
      case gateway.attached(harness.hub) == 1 {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the dead socket no longer contributes presence"
}

pub fn changed_role_closes_original_attachment_test() {
  let harness = start_harness()
  let #(handle, auth, closed) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  let principal = access.Principal("alice", "Alice", access.MemberPrincipal)
  process.call(auth, waiting: 1000, sending: ChangeAuth(
    Ok(#(principal, access.Participant(access.Observer))),
    _,
  ))
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(705, protocol.ListModels)),
  )
  let assert Ok(Nil) = process.receive(closed, within: 1000)
    as "a role change requires a new attachment, even for a read command"
}

pub fn shared_configuration_read_failure_leaves_no_partial_defaults_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    706,
    protocol.SetConfig(
      Some("missing-strand"),
      json.Object([
        #("queue_mode", json.String("one_at_a_time")),
        #("thinking_level", json.String("high")),
      ]),
    ),
  )
  let assert protocol.ErrorEvent(code: "bad_request", ..) =
    next_reply(harness, 706, 8).event
    as "a missing strand refuses the complete command"
  assert api.fact_cell(harness.runtime, "client/run_settings") == Ok(None)
  assert api.fact_cell(harness.runtime, "client/config_origin/missing-strand")
    == Ok(None)
}

pub fn new_admission_reads_defaults_without_changing_existing_run_test() {
  let harness = start_harness()
  let settings =
    operation.RunSettings(
      ..harness.runtime.settings,
      steering_mode: operation.OneAtATime,
      follow_up_mode: operation.OneAtATime,
      tool_execution: operation.Sequential,
    )
  let assert Ok(_) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        [
          tx.SetRegister(
            register.FactCustom,
            "client/run_settings",
            register.value(api.encode_run_defaults(
              settings,
              Some(message.Origin("alice", "Alice")),
            )),
          ),
        ],
        [],
      ),
    )
    as "the first complete defaults are durable"
  let assert Ok(id) =
    api.accept_quietly(harness.runtime, [
      message.UserMessage([message.UserText("quiet run", None)], 1, None),
    ])
    as "the run is durably accepted"
  let assert Ok(Some(session.Cell(
    value: operation.RunState(settings: admitted, ..),
    ..,
  ))) = session.op_state(harness.runtime.session, id)
    as "the admitted settings are readable"
  assert admitted == settings
  let assert Ok(_) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        [
          tx.SetRegister(
            register.FactCustom,
            "client/run_settings",
            register.value(api.encode_run_defaults(
              harness.runtime.settings,
              None,
            )),
          ),
        ],
        [],
      ),
    )
    as "later defaults are separate from the running operation"
  let assert Ok(Some(session.Cell(
    value: operation.RunState(settings: retained, ..),
    ..,
  ))) = session.op_state(harness.runtime.session, id)
    as "the live operation retains its snapshot"
  assert retained == settings
}

fn next(harness: Harness) -> protocol.EventEnvelope {
  next_on(harness.inbox)
}

fn next_on(inbox: Subject(String)) -> protocol.EventEnvelope {
  let assert Ok(frame) = process.receive(inbox, within: 5000)
    as "an event frame must arrive"
  let assert Ok(envelope) = protocol.decode_event(frame)
    as "every emitted frame must decode"
  envelope
}

fn next_reply(
  harness: Harness,
  id: Int,
  remaining: Int,
) -> protocol.EventEnvelope {
  let envelope = next(harness)
  case envelope.reply_to == Some(id), remaining > 0 {
    True, _ -> envelope
    False, True -> next_reply(harness, id, remaining - 1)
    False, False -> panic as "the expected command reply must arrive"
  }
}

fn expect_error(harness: Harness, id: Int, code: String) -> Nil {
  let envelope = next(harness)
  assert envelope.reply_to == Some(id)
  let assert protocol.ErrorEvent(code: got, ..) = envelope.event
    as "an error reply was expected"
  assert got == code
  Nil
}

fn subscribe(harness: Harness) -> Nil {
  send(harness, 1, protocol.Subscribe(session: "sess-01", from_seq: None))
  let envelope = next(harness)
  assert envelope.reply_to == Some(1)
  let assert protocol.SnapshotEvent(protocol.FullSnapshot(..)) = envelope.event
    as "subscribe must reply with a full snapshot"
  Nil
}

// --- running tool output ---------------------------------------------------

/// `protocol-change/031`: a tail published on the session's `Outputs`
/// topic reaches a subscribed peer as a pushed `tool_output` frame — no
/// `reply_to`, no `seq`, the whole window as published — keyed by the
/// runtime's canonical session id on both sides.
pub fn tool_output_on_the_bus_is_pushed_to_subscribed_peers_test() {
  let events_bus = bus.start()
  let harness = start_harness_on_bus(events_bus)
  subscribe(harness)
  let #(op, _generator) =
    ids.mint_op(ids.generator(clock.fixed(at: 1), seed: 11))
  bus.publish(
    events_bus,
    session: bus.key(of: api.session_id(harness.runtime)),
    event: bus.ToolOutput(
      strand: "sub:1",
      op:,
      step: "step-2",
      source_index: 1,
      call_id: "call-sub-1",
      stream: bus.Stderr,
      tail: "warning: unused\n",
      total_bytes: 16,
    ),
  )
  let envelope = next_tool_output(harness, 8)
  assert envelope.reply_to == None
  assert envelope.seq == None
  assert envelope.event
    == protocol.ToolOutputEvent(
      strand: "sub:1",
      op: ids.op_id_to_string(op),
      step: "step-2",
      source_index: 1,
      call_id: "call-sub-1",
      stream: protocol.Stderr,
      tail: "warning: unused\n",
      total_bytes: 16,
    )
}

/// The production hub is a *network* hub, and it joins `Outputs` alone —
/// so the branch the host fixture above does not reach is the one the
/// shipped daemon runs. A network socket subscribes, a tail is published
/// under the canonical key, and the socket is pushed the frame with no
/// `reply_to` and no `seq`; a hub that had joined the wrong topic, or none,
/// would push nothing here.
pub fn a_network_hub_pushes_tool_output_from_its_outputs_subscription_test() {
  let events_bus = bus.start()
  let harness =
    start_harness_reserved(
      None,
      None,
      None,
      Some(network_fixture_id()),
      SettlingProvider,
      Some(events_bus),
    )
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let #(op, _generator) =
    ids.mint_op(ids.generator(clock.fixed(at: 1), seed: 12))
  bus.publish(
    events_bus,
    session: bus.key(of: api.session_id(harness.runtime)),
    event: bus.ToolOutput(
      strand: "main",
      op:,
      step: "step-1",
      source_index: 0,
      call_id: "call-main-1",
      stream: bus.Stdout,
      tail: "compiling core\n",
      total_bytes: 15,
    ),
  )
  let envelope = next_on(inbox)
  assert envelope.reply_to == None
  assert envelope.seq == None
  assert envelope.event
    == protocol.ToolOutputEvent(
      strand: "main",
      op: ids.op_id_to_string(op),
      step: "step-1",
      source_index: 0,
      call_id: "call-main-1",
      stream: protocol.Stdout,
      tail: "compiling core\n",
      total_bytes: 15,
    )

  // Nothing follows the frame. This proves the tail arrived alone rather
  // than that no pull happened — a pull over an unchanged store would
  // also push nothing — but the frame's exact shape above already does
  // the load-bearing work: only the `ToolOutput` arm can produce it.
  assert process.receive(inbox, within: 100) == Error(Nil)
}

// --- block summaries (protocol 050) ------------------------------------------

/// A summarizer label published on the session's `Outputs` topic reaches a
/// subscribed network peer as a pushed `block_summary` frame, with no
/// `reply_to` and no `seq`, both for a committed block and for a stream.
/// Nothing follows it: a label moves nothing a pull could find.
pub fn a_network_hub_pushes_block_summaries_from_the_bus_test() {
  let events_bus = bus.start()
  let harness =
    start_harness_reserved(
      None,
      None,
      None,
      Some(summary_fixture_id()),
      SettlingProvider,
      Some(events_bus),
    )
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let key = bus.key(of: api.session_id(harness.runtime))
  let #(entry_id, generator) =
    ids.mint_entry(ids.generator(clock.fixed(at: 1), seed: 21))
  let #(op, _generator) = ids.mint_op(generator)

  bus.publish(
    events_bus,
    session: key,
    event: bus.BlockSummary(
      subject: bus.SettledBlock(entry: entry_id, block: 2),
      text: "The agent weighs two fixes.",
    ),
  )
  let settled = next_on(inbox)
  assert settled.reply_to == None
  assert settled.seq == None
  assert settled.event
    == protocol.BlockSummaryEvent(
      subject: protocol.SummarizedBlock(
        entry: ids.entry_id_to_string(entry_id),
        block: 2,
      ),
      text: "The agent weighs two fixes.",
    )

  bus.publish(
    events_bus,
    session: key,
    event: bus.BlockSummary(
      subject: bus.LiveStream(strand: "main", op:, generation: "g-1"),
      text: "The agent reads the failing test.",
    ),
  )
  assert next_on(inbox).event
    == protocol.BlockSummaryEvent(
      subject: protocol.SummarizedStream(
        strand: "main",
        op: ids.op_id_to_string(op),
        generation: "g-1",
      ),
      text: "The agent reads the failing test.",
    )
  assert process.receive(inbox, within: 100) == Error(Nil)
}

/// A reattaching terminal reads stored labels by exact key: a stored label
/// comes back in the order asked, a block with none is absent, and the
/// board decodes with the terminal's own decoder.
pub fn block_summaries_reads_stored_labels_by_exact_key_test() {
  let harness = start_harness()
  subscribe(harness)
  let #(entry_id, _generator) =
    ids.mint_entry(ids.generator(clock.fixed(at: 1), seed: 22))
  let id = ids.entry_id_to_string(entry_id)
  let assert Ok(Nil) =
    api.put_reserved_fact(
      harness.runtime,
      blocksummary.key(entry_id, 1),
      blocksummary.encode("The agent weighs two fixes."),
    )
    as "the summarizer's reserved door writes the label"

  send(
    harness,
    870,
    protocol.BlockSummariesGet(blocks: [
      protocol.SummaryBlock(entry: id, block: 0),
      protocol.SummaryBlock(entry: id, block: 1),
    ]),
  )
  let assert protocol.SnapshotEvent(protocol.BlockSummariesSnapshot(raw)) =
    next(harness).event
    as "the read answers with its own snapshot mode"
  let assert Ok(labels) = terminal_summaries.decode_board(raw)
    as "the independent terminal decoder accepts the board"
  assert labels
    == [
      #(
        terminal_summaries.Key(entry: id, block: 1),
        "The agent weighs two fixes.",
      ),
    ]
}

/// The terminal links no server package, so it copies the floor that decides
/// which blocks are long, the read's bound and the label's introduction. A
/// change on either side fails here rather than leaving the terminal asking
/// about blocks the daemon never labels, or collapsing advice the daemon
/// never summarizes.
pub fn the_terminal_copies_the_summary_bounds_test() {
  assert terminal_summaries.floor_bytes
    == blocksummarybook.default_pace.floor_bytes
  assert terminal_summaries.max_blocks == protocol.max_summary_blocks
}

/// A read answers with what is stored, and afterwards hands the blocks it
/// found no summary for, and only those, to the summarizer to be summarized
/// on demand.
pub fn block_summaries_hands_missing_blocks_to_the_summarizer_test() {
  let demanded = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_summary_demand(_, fn(blocks) {
        process.send(demanded, blocks)
      }),
    )
  subscribe(harness)
  let #(entry_id, _generator) =
    ids.mint_entry(ids.generator(clock.fixed(at: 1), seed: 23))
  let id = ids.entry_id_to_string(entry_id)
  let assert Ok(Nil) =
    api.put_reserved_fact(
      harness.runtime,
      blocksummary.key(entry_id, 1),
      blocksummary.encode("Found it."),
    )
    as "the summarizer's reserved door writes the label"

  send(
    harness,
    872,
    protocol.BlockSummariesGet(blocks: [
      protocol.SummaryBlock(entry: id, block: 0),
      protocol.SummaryBlock(entry: id, block: 1),
    ]),
  )
  let assert protocol.SnapshotEvent(protocol.BlockSummariesSnapshot(_raw)) =
    next(harness).event
    as "the read answers with what is stored"
  assert process.receive(demanded, 1000) == Ok([#(id, 0)])
}

/// The read is gated like every other observation: an attachment that has
/// not subscribed is refused before the store is touched.
pub fn block_summaries_requires_a_subscription_test() {
  let harness = start_harness()
  send(
    harness,
    871,
    protocol.BlockSummariesGet(blocks: [
      protocol.SummaryBlock(
        entry: "0198c0de-0000-7000-8000-000000000006",
        block: 0,
      ),
    ]),
  )
  expect_error(harness, 871, "bad_request")
}

// The first `tool_output` frame, skipping whatever the subscribe left
// behind it on the shared sink; `remaining` bounds the skip.
fn next_tool_output(
  harness: Harness,
  remaining: Int,
) -> protocol.EventEnvelope {
  let envelope = next(harness)
  case envelope.event, remaining > 0 {
    protocol.ToolOutputEvent(..), _ -> envelope
    _, True -> next_tool_output(harness, remaining - 1)
    _, False -> panic as "a pushed tool_output frame must arrive"
  }
}

// --- who is attached -------------------------------------------------------

/// The count `client/serve` puts to the escalation seam as "is a human
/// there?", on every poll of every parked call. It had no test at all,
/// and every parking test injects the answer directly — so nothing
/// asserted that attaching or leaving moves it.
pub fn attached_counts_live_connections_test() {
  let harness = start_harness()
  assert gateway.attached(harness.hub) == 1
    as "the harness's own connection counts"

  let assert Ok(second) = gateway.attach(harness.hub, fn(_frame) { Nil })
    as "the live gateway must attach the second client"
  assert gateway.attached(harness.hub) == 2
  gateway.detach(harness.hub, second)
  assert gateway.attached(harness.hub) == 1
    as "a detached connection stops counting"

  // Detaching an id nobody holds is a no-op, not a decrement: a
  // miscounted hub would park a call for a human who has gone.
  gateway.detach(harness.hub, 9999)
  assert gateway.attached(harness.hub) == 1

  gateway.detach(harness.hub, harness.connection)
  assert gateway.attached(harness.hub) == 0
    as "the last client leaving makes the session headless"
}

/// A hub that was never started answers zero rather than exiting the
/// caller — a server without a gateway is by definition not being
/// watched, and the only caller is a tool effect process.
pub fn attached_without_a_hub_is_zero_test() {
  let name = addresses.new()
  assert gateway.attached(gateway.Gateway(name:)) == 0
}

pub fn attach_without_a_hub_refuses_the_connection_test() {
  let name = addresses.new()
  let delivered = process.new_subject()
  assert gateway.attach(gateway.Gateway(name:), fn(frame) {
      process.send(delivered, frame)
    })
    == Error(Nil)
  assert process.receive(delivered, within: 0) == Error(Nil)
}

/// A hub that is alive but does not answer in time counts as nobody
/// attached. `process.call` exits its *caller* on timeout rather than
/// returning an error, and the caller here is a parked tool call's own
/// effect process asking once a second for the length of the park — so a
/// hub busy behind a long pull would kill the very call it is being
/// asked about, and the driver would report a death with no stated
/// reason where the seam's doc promises an in-band policy refusal.
pub fn attached_is_zero_when_the_hub_does_not_answer_test() {
  let name = addresses.new()
  let assert Ok(_silent) =
    actor.new(Nil)
    |> actor.on_message(fn(state, _message) { actor.continue(state) })
    |> actor.addressed(name)
    |> actor.start
    as "the silent hub must start"
  assert gateway.attached(gateway.Gateway(name:)) == 0
}

/// And a hub that dies while being asked answers zero too, rather than
/// taking the asker down with it.
pub fn attached_is_zero_when_the_hub_dies_mid_question_test() {
  let name = addresses.new()
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(_state, _message) { actor.stop() })
    |> actor.addressed(name)
    |> actor.start
    as "the dying hub must start"
  let _pid = started.pid
  assert gateway.attached(gateway.Gateway(name:)) == 0
}

// --- envelope conduct ------------------------------------------------------

pub fn malformed_frame_answered_in_band_test() {
  let harness = start_harness()
  send_raw(harness, "{not json")
  let envelope = next(harness)
  assert envelope.reply_to == None
  let assert protocol.ErrorEvent(code: "bad_request", ..) = envelope.event
}

pub fn wrong_version_refused_with_reply_test() {
  let harness = start_harness()
  send_raw(harness, "{\"v\":2,\"id\":3,\"cmd\":\"abort\",\"body\":{}}")
  expect_error(harness, 3, "bad_request")
}

pub fn unknown_command_unsupported_test() {
  let harness = start_harness()
  subscribe(harness)
  send_raw(harness, "{\"v\":2,\"id\":4,\"cmd\":\"levitate\",\"body\":{}}")
  expect_error(harness, 4, "unsupported")
}

// --- subscription gating ---------------------------------------------------

pub fn commands_require_subscription_test() {
  let harness = start_harness()
  send(harness, 2, protocol.Abort(strand: "main"))
  expect_error(harness, 2, "bad_request")
}

pub fn wrong_session_refused_test() {
  let harness = start_harness()
  send(harness, 2, protocol.Subscribe(session: "elsewhere", from_seq: None))
  expect_error(harness, 2, "unknown_session")
}

pub fn double_subscribe_conflicts_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 5, protocol.Subscribe(session: "sess-01", from_seq: None))
  expect_error(harness, 5, "conflict")
}

// --- semantic errors -------------------------------------------------------

pub fn steer_idle_starts_a_turn_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 3, protocol.Steer(strand: "main", text: "faster"))
  let envelope = next(harness)
  assert envelope.reply_to == Some(3)
  let assert protocol.MutationOutcome(json.Object(fields)) = envelope.event
    as "an idle steer is accepted into the host queue"
  assert list.key_find(fields, "status") == Ok(json.String("queued"))
}

pub fn unknown_strand_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 6, protocol.Prompt(strand: "ghost", text: "hi"))
  expect_error(harness, 6, "unknown_strand")
}

pub fn notes_reads_current_values_and_revision_without_a_new_turn_test() {
  let harness = start_harness()
  subscribe(harness)
  let assert Ok(_) =
    api.put_fact(harness.runtime, "agent/main/plan", json.String("first plan"))
    as "the initial note is durable"
  send(harness, 850, protocol.NotesGet("main"))
  let first = next(harness)
  let assert protocol.SnapshotEvent(protocol.NotesSnapshot(raw)) = first.event
    as "notes have their own bounded auxiliary reply"
  let assert Ok(board) = terminal_notes.decode(raw)
    as "the independent terminal decoder accepts the board"
  assert list.map(board.notes, fn(note) { note.text }) == ["first plan"]

  let assert Ok(_) =
    api.put_fact(
      harness.runtime,
      "agent/main/plan",
      json.String("updated plan"),
    )
    as "the note changes without another run-start digest"
  send(harness, 851, protocol.NotesGet("main"))
  let second = next(harness)
  let assert protocol.SnapshotEvent(protocol.NotesSnapshot(raw)) = second.event
    as "a refresh reads the mutable board again"
  let assert Ok(updated) = terminal_notes.decode(raw)
    as "the refreshed board remains well-formed"
  assert updated.as_of > board.as_of
    as "the view reports a newer durable revision"
  assert list.map(updated.notes, fn(note) { note.text }) == ["updated plan"]
}

// --- the advisor's pending nudges ------------------------------------------

// Queues `nudges` through the guard's own transition, which is the only way
// a `Guard` is built outside the actor, and renders the cell the actor would
// have written.
fn queued_guard(nudges: List(String)) -> json.JsonValue {
  nudges
  |> list.fold(advisorguard.new(), fn(guard, text) {
    let #(_decision, recorded) =
      advisorguard.decide(
        guard,
        advisorguard.default_policy,
        advisorguard.Nudge(text:),
      )
    recorded
  })
  |> advisorguard.encode
}

fn store_guard(harness: Harness, payload: json.JsonValue) -> Nil {
  let assert Ok(Nil) =
    api.put_reserved_fact(harness.runtime, advisor.guard_key, payload)
    as "the advisor's own reserved door writes the guard cell"
  Nil
}

/// The observation reports the queue the primary's next run start will fold
/// in, and leaves it there. A read that drained would hand the operator advice
/// the model then never sees, which is the failure this command exists to
/// avoid rather than to risk.
pub fn advisor_pending_reports_the_queue_without_draining_it_test() {
  let harness = start_harness()
  subscribe(harness)
  store_guard(
    harness,
    queued_guard(["no down step", "the test asserts nothing"]),
  )
  let before = api.fact(harness.runtime, advisor.guard_key)

  send(harness, 860, protocol.AdvisorPendingGet)
  let assert protocol.SnapshotEvent(protocol.AdvisorPendingSnapshot(raw)) =
    next(harness).event
    as "the pending queue has its own bounded observation"
  let assert Ok(board) = terminal_nudges.decode(raw)
    as "the independent terminal decoder accepts the board"
  assert board.strand == advisor.primary
    as "the board names the strand the queue drains into"
  assert board.pending == ["no down step", "the test asserts nothing"]
    as "nudges are reported oldest first, exactly as queued"
  assert board.total == 2

  assert api.fact(harness.runtime, advisor.guard_key) == before
    as "observing the queue writes nothing"

  send(harness, 861, protocol.AdvisorPendingGet)
  let assert protocol.SnapshotEvent(protocol.AdvisorPendingSnapshot(again)) =
    next(harness).event
    as "a second read answers from the same undrained cell"
  let assert Ok(second) = terminal_nudges.decode(again)

  // The queue is compared rather than the whole board: `observed_at_ms` is
  // the instant of the read and is expected to differ between two of them.
  assert second.pending == board.pending
  assert second.total == board.total
}

/// A session whose advisor never ran has no guard cell, and that is an empty
/// queue rather than a failure: absence here is the answer, not a refusal.
pub fn advisor_pending_without_a_guard_cell_is_an_empty_board_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 862, protocol.AdvisorPendingGet)
  let assert protocol.SnapshotEvent(protocol.AdvisorPendingSnapshot(raw)) =
    next(harness).event
    as "a session with no advisor still answers the observation"
  let assert Ok(board) = terminal_nudges.decode(raw)
  assert board.pending == []
  assert board.total == 0
}

/// A cell the guard's decoder rejects is `unavailable`, never an empty board.
/// An empty board is the positive claim that the advisor has nothing waiting,
/// and a cell nobody can read is not evidence for it.
pub fn advisor_pending_refuses_a_malformed_guard_cell_test() {
  let harness = start_harness()
  subscribe(harness)
  store_guard(harness, json.String("not a guard"))
  send(harness, 863, protocol.AdvisorPendingGet)
  expect_error(harness, 863, "unavailable")
}

/// The terminal links no server package, so it copies the two strand names
/// the panel's triggers watch. This is where the copies are pinned: a rename
/// on either side fails here rather than quietly disarming a trigger.
pub fn the_terminal_copies_the_advisor_strand_names_test() {
  assert terminal_nudges.primary_strand == advisor.primary
  assert terminal_nudges.advisor_strand == advisor.strand
}

/// The command is gated exactly like every other observation: an attachment
/// that has not subscribed is refused before the store is touched at all.
pub fn advisor_pending_requires_a_subscription_test() {
  let harness = start_harness()
  send(harness, 864, protocol.AdvisorPendingGet)
  expect_error(harness, 864, "bad_request")
}

pub fn prompt_content_admits_one_ordered_user_message_test() {
  let harness = start_harness()
  subscribe(harness)
  let content = [
    message.UserText("inspect this", None),
    message.UserImage("iVBORw0KGgo=", "image/png"),
  ]
  send(harness, 60, protocol.PromptContent(strand: "main", content:))
  let envelope = next_reply(harness, 60, 8)
  assert envelope.reply_to == Some(60)
  let assert protocol.EntryEvent(record: protocol.EntryRecord(entry:, ..)) =
    envelope.event
  let assert core_entry.MessageEntry(
    id: user_entry_id,
    message: message.UserMessage(content: admitted, ..),
    ..,
  ) = entry
  assert admitted == content
  let assert Ok(entries) =
    storage.scan_branch(
      harness.runtime.session.store,
      storage.branch_scan(from: user_entry_id),
    )
  let admitted_user_turns =
    list.filter_map(entries, fn(entry) {
      case entry {
        core_entry.MessageEntry(message: message.UserMessage(content:, ..), ..) ->
          Ok(content)
        core_entry.MessageEntry(..)
        | core_entry.CompactionEntry(..)
        | core_entry.BranchSummaryEntry(..)
        | core_entry.CustomEntry(..) -> Error(Nil)
      }
    })
  assert admitted_user_turns == [content]
}

pub fn unknown_escalation_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 7, protocol.Deny(escalation_id: "esc-none", expected_seq: 0))
  expect_error(harness, 7, "unknown_escalation")
}

pub fn set_config_unknown_key_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    8,
    protocol.SetConfig(
      strand: None,
      config: json.Object([#("warp_speed", json.Bool(True))]),
    ),
  )
  expect_error(harness, 8, "bad_request")
}

pub fn set_config_queue_mode_applies_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    9,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("queue_mode", json.String("one_at_a_time"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(9)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  assert list.key_find(fields, "queue_mode") == Ok(json.String("one_at_a_time"))
  // The per-strand keys ride along when a strand is named.
  let assert Ok(json.Object(model_fields)) = list.key_find(fields, "model")
  assert list.key_find(model_fields, "model_id") == Ok(json.String("loom-1"))
}

// --- the model catalogue ---------------------------------------------------

pub fn models_lists_catalogue_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  send(harness, 10, protocol.ListModels)
  let envelope = next(harness)
  assert envelope.reply_to == Some(10)
  let assert protocol.SnapshotEvent(protocol.ModelsSnapshot(models:)) =
    envelope.event
  assert models
    == [
      protocol.ModelInfo(
        name: "acme",
        dialect: "anthropic",
        model_id: "loom-1",
        roles: ["main"],
        active: ["main"],
      ),
      protocol.ModelInfo(
        name: "fallback",
        dialect: "openai",
        model_id: "fb-9",
        roles: ["main"],
        active: [],
      ),
    ]
}

pub fn models_without_catalogue_lists_nothing_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 10, protocol.ListModels)
  let envelope = next(harness)
  assert envelope.reply_to == Some(10)
  let assert protocol.SnapshotEvent(protocol.ModelsSnapshot(models: [])) =
    envelope.event
}

pub fn set_config_model_name_switches_strand_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  send(
    harness,
    11,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("model_name", json.String("fallback"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(11)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  // The durable identity switched to the resolved catalogue facts, and
  // the effective config names the entry back.
  let assert json.Object(fields) = config
  let assert Ok(json.Object(model_fields)) = list.key_find(fields, "model")
  assert list.key_find(model_fields, "provider") == Ok(json.String("fallback"))
  assert list.key_find(model_fields, "model_id") == Ok(json.String("fb-9"))
  assert list.key_find(fields, "model_name") == Ok(json.String("fallback"))
}

pub fn set_config_unknown_model_name_refused_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  send(
    harness,
    12,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("model_name", json.String("ghost"))]),
    ),
  )
  expect_error(harness, 12, "bad_request")
}

pub fn set_config_model_name_needs_a_catalogue_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    13,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("model_name", json.String("acme"))]),
    ),
  )
  expect_error(harness, 13, "bad_request")
}

// Without a strand the switch is session-wide: every strand's durable
// configuration moves to the named entry.
pub fn set_config_model_name_without_strand_switches_all_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  send(
    harness,
    14,
    protocol.SetConfig(
      strand: None,
      config: json.Object([#("model_name", json.String("fallback"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(14)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(..)) =
    envelope.event
  // Read the switch back through a strand-scoped effective config.
  send(
    harness,
    15,
    protocol.SetConfig(strand: Some("main"), config: json.Object([])),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(15)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  assert list.key_find(fields, "model_name") == Ok(json.String("fallback"))
}

// --- thinking levels: seeded once, moved only by their own key -------------

// A catalogue whose main entry declares a reasoning budget. The two tests
// below are the pair issue #14's ruling 3 turns on: the entry seeds a
// *new* strand, and nothing else in `set_config` may move the level.
fn thinking_catalog() -> catalog.Catalog {
  let assert [head, tail] = test_catalog().models
    as "the test catalogue must have two entries"
  catalog.Catalog(..test_catalog(), models: [
    catalog.CatalogModel(..head, thinking: model.ThinkingHigh),
    tail,
  ])
}

fn effective_config(
  harness: Harness,
  id: Int,
  strand: String,
) -> json.JsonValue {
  send(
    harness,
    id,
    protocol.SetConfig(strand: Some(strand), config: json.Object([])),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(id)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
    as "an effective-config snapshot was expected"
  config
}

fn field_of(
  config: json.JsonValue,
  key: String,
) -> Result(json.JsonValue, Nil) {
  let assert json.Object(fields) = config as "an effective config is an object"
  list.key_find(fields, key)
}

// Switching model is not a request to un-raise a reasoning budget
// somebody deliberately raised. A client that wants both sends both keys.
pub fn set_config_extended_thinking_levels_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  list.each([#(80, "xhigh"), #(81, "max")], fn(pair) {
    send(
      harness,
      pair.0,
      protocol.SetConfig(
        strand: Some("main"),
        config: json.Object([#("thinking_level", json.String(pair.1))]),
      ),
    )
    let envelope = next(harness)
    assert envelope.reply_to == Some(pair.0)
    let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
      envelope.event
    assert field_of(config, "thinking_level") == Ok(json.String(pair.1))
  })
}

pub fn set_config_model_name_leaves_thinking_level_alone_test() {
  let harness = start_harness_with(catalog: Some(test_catalog()))
  subscribe(harness)
  send(
    harness,
    30,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("thinking_level", json.String("high"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(30)
  send(
    harness,
    31,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("model_name", json.String("fallback"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(31)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  assert field_of(config, "model_name") == Ok(json.String("fallback"))
  assert field_of(config, "thinking_level") == Ok(json.String("high"))
  // …and the level's own key still moves it, in both directions.
  send(
    harness,
    32,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("thinking_level", json.String("off"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(32)
  assert field_of(effective_config(harness, 33, "main"), "thinking_level")
    == Ok(json.String("off"))
}

// Switching to a catalogue entry whose declared `thinking` differs from the
// previous entry's seed updates the strand's thinking level when the strand
// was still at its previous seed (such as switching from an unseeded/off entry
// to `gemini-argon` or from `gemini-argon` to `gemini-argon-high`).
pub fn set_config_model_name_seeds_thinking_when_at_previous_seed_test() {
  let assert [head, tail] = test_catalog().models
    as "the test catalogue must have two entries"
  let catalog =
    catalog.Catalog(..test_catalog(), models: [
      head,
      catalog.CatalogModel(..tail, thinking: model.ThinkingHigh),
    ])
  let harness = start_harness_with(catalog: Some(catalog))
  subscribe(harness)
  assert field_of(effective_config(harness, 34, "main"), "thinking_level")
    == Ok(json.String("off"))
  send(
    harness,
    35,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("model_name", json.String("fallback"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(35)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
    as "switching model replies with the updated config snapshot"
  assert field_of(config, "model_name") == Ok(json.String("fallback"))
  assert field_of(config, "thinking_level") == Ok(json.String("high"))
}

// A strand the hub seeds takes its per-turn level from the catalogue
// entry its identity names — the entry in force — and not from whatever
// level the source strand happened to be sitting at. A copied strand has
// had no conversation yet, so there is no per-turn decision to inherit;
// the same rule seeds `main` at boot and an Agency's children.
pub fn a_forked_strand_is_seeded_from_the_entry_in_force_test() {
  let harness = start_harness_with(catalog: Some(thinking_catalog()))
  subscribe(harness)
  // Main is deliberately moved *away* from the entry's level first, so
  // "inherited the source" and "read the entry" cannot look alike.
  send(
    harness,
    40,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([#("thinking_level", json.String("off"))]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(40)
  send(
    harness,
    41,
    protocol.Fork(strand: "main", scope: protocol.ScopeBranch, name: None),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(41)
  let assert protocol.SnapshotEvent(protocol.StrandsSnapshot(..)) =
    envelope.event
    as "a fork replies with the strand list"
  assert field_of(effective_config(harness, 42, "main-fork"), "thinking_level")
    == Ok(json.String("high"))
  // The source strand is untouched.
  assert field_of(effective_config(harness, 43, "main"), "thinking_level")
    == Ok(json.String("off"))
}

// --- the active tool list --------------------------------------------------

// The durable list is the provider request's cached byte prefix, so
// the hub stores a canonical form: sorted, deduped. A client that
// re-sends the same set in a new order must not move a single byte.
pub fn set_config_active_tools_canonicalized_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    20,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #(
          "active_tools",
          json.Array([
            json.String("grep"),
            json.String("bash"),
            json.String("grep"),
          ]),
        ),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(20)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  assert list.key_find(fields, "active_tools")
    == Ok(json.Array([json.String("bash"), json.String("grep")]))
}

// An unregistered name refuses the whole command in band and names the
// offender, the way an unknown `model_name` does — and, per
// `apply_config`'s validate-then-apply contract, nothing is written.
pub fn set_config_unknown_active_tool_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    21,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #(
          "active_tools",
          json.Array([json.String("bash"), json.String("ghost")]),
        ),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(21)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "ghost")
  // Read the strand's configuration back: the refused command left the
  // harness's empty active set alone, `bash` included.
  send(
    harness,
    22,
    protocol.SetConfig(strand: Some("main"), config: json.Object([])),
  )
  let envelope = next(harness)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  assert list.key_find(fields, "active_tools") == Ok(json.Array([]))
}

// A session with a tool ceiling (a project router) cannot be widened past it
// by `set_config`, though the registry holds the tool. The refusal names the
// ceiling, and an ordinary session with the same registry is unaffected.
pub fn set_config_above_the_tool_ceiling_refused_test() {
  let registry = tool_registry.built_in(None, None, None, None, None)
  let harness =
    start_harness_adjusted(
      None,
      Some(registry),
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_tool_ceiling(_, ["grep"]),
    )
  subscribe(harness)
  send(
    harness,
    30,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("bash")])),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(30)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "above this session's tool ceiling")
  send(
    harness,
    31,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("grep")])),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(31)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  assert list.key_find(fields, "active_tools")
    == Ok(json.Array([json.String("grep")]))
}

// A project worker's jail is not configuration. `set_config` takes seven keys,
// none of which names a network, an approval route or a sandbox, so a worker
// that sends one gets a refusal and the jail is as it was. The one key that
// names tools is held to the worker's ceiling, which the peer tools are above.
pub fn set_config_cannot_widen_a_workers_jail_test() {
  let registry = tool_registry.built_in(None, None, None, None, None)
  let ceiling =
    list.append(tool.names(registry), ["agent_send"])
    |> list.filter(project_jail.allows(project_jail.worker_tools, _))
  let harness =
    start_harness_adjusted(
      None,
      Some(registry),
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_tool_ceiling(_, ceiling),
    )
  subscribe(harness)
  let keys = ["network", "approvals", "base_policy", "sandbox", "credentials"]
  list.index_map(keys, fn(key, index) {
    let id = 50 + index
    send(
      harness,
      id,
      protocol.SetConfig(
        strand: Some("main"),
        config: json.Object([#(key, json.String("full"))]),
      ),
    )
    let envelope = next(harness)
    assert envelope.reply_to == Some(id)
    let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
      envelope.event
    assert string.contains(message, "unknown config key: " <> key)
  })

  // The peer tool is above the ceiling whether or not a registry holds it.
  send(
    harness,
    60,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("agent_send")])),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(60)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "above this session's tool ceiling")
}

// With no ceiling the same change is allowed, as it always was.
pub fn set_config_without_a_ceiling_allows_bash_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    32,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("bash")])),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(32)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(..)) =
    envelope.event
}

// A hub with no registry cannot check membership, so it writes nothing
// rather than trusting the client — the same shape as a `model_name`
// switch with no catalogue.
pub fn set_config_active_tools_needs_a_registry_test() {
  let harness = start_harness_without_registry()
  subscribe(harness)
  send(
    harness,
    23,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("bash")])),
      ]),
    ),
  )
  expect_error(harness, 23, "bad_request")
}

// The canonical durable list is also the one authorization reads:
// after the hub sorts and dedups, `bash` is still active and `fs_write`
// — never sent — is still not.
pub fn set_config_active_tools_preserves_membership_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    24,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #(
          "active_tools",
          json.Array([
            json.String("grep"),
            json.String("bash"),
            json.String("grep"),
          ]),
        ),
      ]),
    ),
  )
  let envelope = next(harness)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
  let assert json.Object(fields) = config
  let assert Ok(json.Array(stored)) = list.key_find(fields, "active_tools")
  let names =
    list.map(stored, fn(item) {
      let assert json.String(name) = item
      name
    })
  // Set membership, which is what `wiring.clear` tests, is unchanged by
  // the canonicalization: what was sent still clears, what was not sent
  // still does not.
  assert list.contains(names, "bash")
  assert list.contains(names, "grep")
  assert !list.contains(names, "fs_write")
}

// Executor payloads remain real captured heap terms through their intended run
// slot. Only the gateway's additional name view is allowed to discard them.
fn registry_view_tool(name: String, words: Int) -> tool.Tool {
  let payload = list.repeat(#(name, name), words)
  tool.Tool(
    name:,
    description: "registry view fixture",
    prompt_snippet: None,
    schema: tool.object_schema([], []),
    replay: tool.Safe,
    execution_mode: tool.Concurrent,
    requirements: policy.workspace_default,
    run: fn(_context, _arguments) {
      tool.ToolOutcome(
        content: [message.ToolResultText(string.inspect(payload), None)],
        details: None,
        is_error: False,
        terminate: tool.ContinueRun,
      )
    },
  )
}

fn registry_view_registry(words: Int) -> tool.Registry {
  tool.registry([
    registry_view_tool("zeta", words),
    registry_view_tool("alpha", words),
    registry_view_tool("alpha", words),
  ])
}

fn gateway_state_words(harness: Harness) -> Int {
  let assert Ok(pid) = addresses.owner(harness.hub.name)
    as "the isolated gateway owns its actor state"
  pid |> system.get_state |> ffi_memory.flat_words
}

/// A real gateway state does not copy unrelated tool executor environments.
pub fn gateway_registry_view_does_not_copy_executors_test() {
  let light = registry_view_registry(1)
  let heavy = registry_view_registry(4096)
  let small = start_harness_full(None, Some(light), None)
  let large = start_harness_full(None, Some(heavy), None)

  // The runtime fixture has no tool executors. Varying only the separately
  // supplied registry therefore isolates this actor's additional retained view.
  assert ffi_memory.flat_words(heavy) > ffi_memory.flat_words(light) + 8192
  assert gateway_state_words(large) == gateway_state_words(small)
  let _ = api.close(small.runtime)
  let _ = api.close(large.runtime)
}

/// Availability remains sorted and deduplicated on the actual network capture.
pub fn gateway_registry_view_preserves_availability_test() {
  let harness =
    start_harness_reserved(
      None,
      Some(registry_view_registry(1)),
      None,
      Some(join_fixture_id(6421)),
      SettlingProvider,
      None,
    )
  let socket =
    queued_socket(
      harness,
      operator("registry-view", "Registry view"),
      access.Participant(access.Operator),
    )
  let availability =
    queue_field(queued_metadata(socket, 840), "tool_availability")
  assert queue_field(availability, "registered")
    == json.Array([json.String("alpha"), json.String("zeta")])
  let _ = api.close(harness.runtime)
}

/// A configured empty registry permits clearing, while absence still refuses it.
pub fn gateway_registry_view_preserves_empty_configuration_test() {
  let empty = start_harness_full(None, Some(tool.registry([])), None)
  let absent = start_harness_without_registry()
  subscribe(empty)
  subscribe(absent)
  let clear =
    protocol.SetConfig(
      Some("main"),
      json.Object([
        #("active_tools", json.Array([])),
      ]),
    )
  send(empty, 841, clear)
  let envelope = next(empty)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(config:)) =
    envelope.event
    as "a configured empty registry can clear its active set"
  assert field_of(config, "active_tools") == Ok(json.Array([]))
  send(absent, 842, clear)
  let envelope = next(absent)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
    as "an absent registry still refuses even an empty active set"
  assert message == "no tool registry is configured"
  let _ = api.close(empty.runtime)
  let _ = api.close(absent.runtime)
}

// The manual-compaction request exposes its real frozen preparation through the
// provider seam. Durable configuration may name a tool unavailable at this boot,
// so the three cases distinguish registration from the strand's active names.
fn registry_view_compaction_tail(
  registry: tool.Registry,
  active: List(String),
) -> List(message.AgentMessage) {
  let prepared = process.new_subject()
  let provider =
    effects.ProviderSurface(timeout_ms: 1000, request: fn(spec) {
      let assert effects.SummaryRequest(preparation:, ..) = spec
        as "manual compaction submits its real summary request"
      process.send(prepared, preparation)
      let events = process.new_subject()
      let assert Ok(answer) = stream.settle(scripted_answer())
        as "the fixture returns a valid settled summary"
      process.send(
        events,
        stream.Settled(
          answer,
          accounting: accounting.from_usage(accounting.unknown_usage(
            usage_evidence.Other,
          )),
        ),
      )
      stream.immediate(events, fn() { Nil })
    })

  // A canonical session identity admits exact source references. The recent
  // budget retains the old tool exchange but excludes the earlier bulky input.
  let harness =
    start_harness_adjusted(
      None,
      Some(registry),
      None,
      None,
      SummarizingProvider(provider),
      None,
      None,
      fn(options) {
        gateway.Options(
          ..options,
          session_id: ids.session_id_to_string(api.session_id(options.runtime)),
          runtime: api.Runtime(
            ..options.runtime,
            settings: operation.RunSettings(
              ..options.runtime.settings,
              compaction: operation.CompactionSettings(False, 0, 4000),
            ),
          ),
        )
      },
    )

  // The latest exchange stays verbatim even when recall is enabled. A completed
  // older call/result pair is the eligible source whose membership we test.
  let assert message.AssistantMessage(..) as answer = scripted_answer()
    as "the fixture answer is an assistant message"
  let call =
    message.AssistantMessage(..answer, content: [
      message.AssistantToolCall(message.ToolCall(
        "saved-call",
        "alpha",
        json.Object([]),
        None,
        None,
      )),
    ])
  let result =
    message.ToolResultMessage(
      "saved-call",
      "alpha",
      [message.ToolResultText(string.repeat("r", 8192), None)],
      None,
      None,
      None,
      False,
      0,
    )
  let messages = [
    message.UserMessage(
      [message.UserText(string.repeat("o", 40_000), None)],
      0,
      None,
    ),
    scripted_answer(),
    message.UserMessage([message.UserText("carried", None)], 0, None),
    call,
    result,
    scripted_answer(),
    message.UserMessage([message.UserText("fresh", None)], 0, None),
    scripted_answer(),
  ]

  // Publish one coherent branch and selection through the real writer. Direct
  // durable selection also exercises a tool deactivated between daemon boots.
  let assert Ok(Some(configuration)) =
    session.strand_configuration(harness.runtime.session, "main")
    as "the real strand owns its durable configuration"
  let #(#(leaf, _generator), rows) =
    list.map_fold(
      messages,
      #(None, ids.generator(clock.fixed(123), 6422)),
      fn(next, message) {
        let #(id, generator) = ids.mint_entry(next.1)
        #(
          #(Some(id), generator),
          core_entry.MessageEntry(id, next.0, 0, 0, message, False),
        )
      },
    )
  let assert Ok(_) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        list.append(list.map(rows, tx.InsertEntry), [
          tx.SetRegister(register.StrandLeaf, "main", register.leaf_value(leaf)),
          tx.SetRegister(
            register.StrandConfig,
            "main",
            register.value(codec.encode_configuration(
              machine_strand.StrandConfiguration(
                ..configuration.value,
                active_tool_names: active,
              ),
            )),
          ),
        ]),
        [],
      ),
    )
    as "the branch and current tool selection are durably staged"

  // Capture the preparation sent by the operator command, rather than computing
  // an expected tail through the same membership implementation under test.
  send(
    harness,
    843,
    protocol.Subscribe(
      ids.session_id_to_string(api.session_id(harness.runtime)),
      None,
    ),
  )
  let _subscribed = next_reply(harness, 843, 32)
  send(harness, 844, protocol.Compact("main", None))
  let compacted = next_reply(harness, 844, 32)
  let assert protocol.OpTransitionEvent(..) = compacted.event
    as "the gateway admits the requested compaction operation"
  let assert Ok(Some(operation.CompactionPreparation(retained_tail:, ..))) =
    process.receive(prepared, within: 1000)
    as "the provider receives the gateway's frozen compaction preparation"
  let _ = api.close(harness.runtime)
  retained_tail
}

/// Source references require both a registered history tool and active selection.
pub fn gateway_registry_view_preserves_history_admission_test() {
  let registered = tool.registry([registry_view_tool(history.tool_name, 1)])
  let active = registry_view_compaction_tail(registered, [history.tool_name])
  let inactive = registry_view_compaction_tail(registered, [])
  let unavailable =
    registry_view_compaction_tail(tool.registry([]), [history.tool_name])
  let result_text = fn(messages) {
    let texts =
      list.flat_map(messages, fn(message) {
        case message {
          message.ToolResultMessage(content:, ..) ->
            list.filter_map(content, fn(block) {
              case block {
                message.ToolResultText(text, _) -> Ok(text)
                message.ToolResultImage(..) -> Error(Nil)
              }
            })
          _ -> []
        }
      })
    string.join(texts, "")
  }
  assert string.contains(result_text(active), "[loom tool-result reference]")
  assert result_text(inactive) == string.repeat("r", 8192)
  assert result_text(unavailable) == string.repeat("r", 8192)
}

// --- escalations: naming the request, and answering that one ---------------
//
// Two properties are under test here and they are the same property
// twice. A prompt must identify the request it is about — which strand
// raised it, which tool would run, with what arguments — and an answer
// must be about the request that was identified. Everything below is one
// of those two halves.

fn op_id(seed: Int) -> ids.OpId {
  let #(op, _generator) = ids.mint_op(ids.generator(clock.fixed(at: 0), seed:))
  op
}

fn scope_on(strand: String, operation: ids.OpId) -> durable.CallScope {
  durable.CallScope(
    operation:,
    strand:,
    step_id: "turn-1:tools",
    source_index: 0,
    call_id: "call-" <> strand,
  )
}

fn wall(seconds: Int) -> Grant {
  policy.GrantLimit(field: policy.WallSeconds, value: seconds)
}

fn to_registry() -> Grant {
  policy.GrantNetwork(network: policy.NetworkProxy(
    allow: ["registry.npmjs.org"],
    deny: [],
    proxy: "127.0.0.1:3128",
  ))
}

// Files (or re-files) a record through the same door `client/escalate`
// raises through, so the tests see the record shape the gateway will
// actually meet: scoped, action-bound, and refreshed by whichever call
// most recently stood at the door.
fn claim(
  harness: Harness,
  id: String,
  scope: durable.CallScope,
  action: durable.Action,
  wanted: List(Grant),
) -> Nil {
  let denial =
    grants.encode_denial(
      reason: "tool requirements exceed the session policy",
      source: broker_escalation.PolicyDenial,
      wanted:,
    )
  let assert Ok(durable.Claimed(_record)) =
    api.claim_escalation(
      harness.runtime,
      id,
      denial,
      action:,
      scope:,
      max_asks: 3,
    )
    as "the test's own raise must take the claim"
  Nil
}

// The next escalation event on the wire, skipping anything else the pull
// happened to carry.
fn next_escalation(harness: Harness) -> protocol.EscalationRecord {
  case next(harness).event {
    protocol.EscalationEvent(record:) -> record
    _ -> next_escalation(harness)
  }
}

fn stored(harness: Harness, id: String) -> durable.Escalation {
  let assert Ok(record) = api.escalation(harness.runtime, id)
    as "the record must still be readable"
  record
}

/// #67. The hub used to infer `op`/`strand` from its live map: with one
/// operation open it named that strand for *every* record, and with none
/// open — the state this harness is in — it named neither. The record
/// has carried its own `CallScope` since it started carrying one, so two
/// records raised on two strands must come back naming their own, which
/// fails against the guess in both of its branches.
pub fn an_escalation_names_the_strand_that_raised_it_test() {
  let harness = start_harness()
  subscribe(harness)
  let main_op = op_id(11)
  let sub_op = op_id(22)

  claim(
    harness,
    "esc-main",
    scope_on("main", main_op),
    durable.Action(tool: "bash", digest: "d-main", preview: "{}"),
    [to_registry()],
  )
  let first = next_escalation(harness)
  claim(
    harness,
    "esc-sub",
    scope_on("sub:1", sub_op),
    durable.Action(tool: "bash", digest: "d-sub", preview: "{}"),
    [to_registry()],
  )
  let second = next_escalation(harness)

  assert first.strand == "main"
  assert first.op == ids.op_id_to_string(main_op)
  assert second.strand == "sub:1"
    as "a refusal raised on sub:1 must not be presented as main's"
  assert second.op == ids.op_id_to_string(sub_op)
}

/// The same attribution on the snapshot path, which is a second call
/// site and was wrong in the same way.
pub fn a_snapshot_names_the_strand_that_raised_each_escalation_test() {
  let harness = start_harness()
  claim(
    harness,
    "esc-sub",
    scope_on("sub:1", op_id(33)),
    durable.Action(tool: "bash", digest: "d-sub", preview: "{}"),
    [to_registry()],
  )
  send(harness, 1, protocol.Subscribe(session: "sess-01", from_seq: None))
  let assert protocol.SnapshotEvent(protocol.FullSnapshot(escalations:, ..)) =
    next(harness).event
    as "subscribe must reply with a full snapshot"
  let assert [record] = escalations
  assert record.strand == "sub:1"
  assert record.op == ids.op_id_to_string(op_id(33))
}

/// The prompt carries the action, so a client has something to render
/// beyond "something on this strand wants network".
pub fn an_escalation_carries_the_action_it_would_authorize_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(44)),
    durable.Action(
      tool: "bash",
      digest: "0123456789abcdef0123456789abcdef",
      preview: "{\"command\":\"npm install left-pad\"}",
    ),
    [to_registry()],
  )
  let record = next_escalation(harness)
  assert record.tool == "bash"
  assert record.action == "0123456789abcdef0123456789abcdef"
  assert record.preview == "{\"command\":\"npm install left-pad\"}"
  assert record.asked == 1
}

/// #72, as reported. `dedup_key` drops a limit grant's magnitude on
/// purpose, so a retry asking for ten times the timeout lands on the
/// *same* row and refreshes the stored denial. An approval that resolved
/// "everything wanted" at commit time therefore committed a widening the
/// human never saw: a person looking at `wall_seconds 60` could commit
/// `wall_seconds 600`. The answer now states the diff and the action it
/// was drawn from, and a record that has moved refuses it and hands
/// itself back.
pub fn approve_of_a_refreshed_record_is_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(55)),
    durable.Action(
      tool: "bash",
      digest: "d-60",
      preview: "{\"timeout_ms\":60000}",
    ),
    [wall(60)],
  )
  let rendered = next_escalation(harness)
  assert rendered.denial
    == Some(
      protocol.Denial(
        reason: "tool requirements exceed the session policy",
        source: "policy",
        enforcement: None,
        wanted: [wall(60)],
      ),
    )

  // The retry: same want, same row, ten times the magnitude.
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(56)),
    durable.Action(
      tool: "bash",
      digest: "d-600",
      preview: "{\"timeout_ms\":600000}",
    ),
    [wall(600)],
  )
  let _refreshed = next_escalation(harness)

  send(
    harness,
    30,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-60",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(30)
  let assert protocol.ErrorEvent(code:, details: Some(details), ..) =
    envelope.event
    as "a stale echo must be refused, with the record attached"
  assert code == protocol.code_stale_approval

  // The refusal carries the record as it now stands, so the client can
  // re-render without waiting for a pull.
  let assert json.Object(fields) = details
  let assert Ok(json.Object(fresh)) = list.key_find(fields, "escalation")
  assert list.key_find(fresh, "action") == Ok(json.String("d-600"))

  // And nothing was decided: the row is still a question.
  assert stored(harness, "esc-1").status == durable.Pending
  assert stored(harness, "esc-1").grants == []
}

/// The action half of the echo, on its own: a diff that is
/// byte-identical across the refresh and an action that moved. This is
/// #65 seen from the prompt's side — the model asks for the same
/// widening in order to run something else — and it is the case the
/// diff check alone cannot see.
pub fn approve_echoing_a_stale_action_is_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(70)),
    durable.Action(tool: "bash", digest: "d-true", preview: "{\"c\":\"true\"}"),
    [to_registry()],
  )
  let _rendered = next_escalation(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(71)),
    durable.Action(tool: "bash", digest: "d-curl", preview: "{\"c\":\"curl\"}"),
    [to_registry()],
  )
  let _refreshed = next_escalation(harness)

  send(
    harness,
    40,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [to_registry()],
      action: "d-true",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  let assert protocol.ErrorEvent(code:, ..) = envelope.event
    as "an approval naming a superseded action must be refused"
  assert code == protocol.code_stale_approval
  assert stored(harness, "esc-1").status == durable.Pending
}

/// The diff half of the echo, on its own: an action that still matches
/// but a diff that has moved underneath it. The composed base a
/// denial is measured against is not the model's to choose, so the two
/// can move independently.
pub fn approve_echoing_a_stale_diff_is_refused_test() {
  let harness = start_harness()
  subscribe(harness)
  let action =
    durable.Action(tool: "bash", digest: "d-1", preview: "{\"command\":\"go\"}")
  claim(harness, "esc-1", scope_on("main", op_id(57)), action, [wall(60)])
  let _rendered = next_escalation(harness)
  claim(harness, "esc-1", scope_on("main", op_id(58)), action, [wall(600)])
  let _refreshed = next_escalation(harness)

  send(
    harness,
    31,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  let assert protocol.ErrorEvent(code:, ..) = envelope.event
  assert code == protocol.code_stale_approval
  assert stored(harness, "esc-1").status == durable.Pending
}

/// An approval may narrow what was asked for and may never widen it. The
/// widening direction is the same refusal as a stale echo, because from
/// the record's side the two are the same statement: this is not my
/// diff.
pub fn approve_cannot_widen_past_the_wanted_diff_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(59)),
    durable.Action(tool: "bash", digest: "d-1", preview: "{}"),
    [wall(60)],
  )
  let _rendered = next_escalation(harness)
  send(
    harness,
    32,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [to_registry()],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  let assert protocol.ErrorEvent(code:, ..) = envelope.event
  assert code == protocol.code_stale_approval
  assert stored(harness, "esc-1").status == durable.Pending
}

/// The positive control, which is what separates a check from a
/// blockade: an answer about the record as it stands is committed, and
/// committed with exactly the grants the client echoed — not with
/// whatever the record wanted when the commit ran.
pub fn approve_echoing_the_record_commits_those_grants_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(60)),
    durable.Action(tool: "bash", digest: "d-1", preview: "{}"),
    [wall(60), to_registry()],
  )
  let _rendered = next_escalation(harness)

  // Narrowed on purpose: the human said yes to the timeout and no to
  // the network.
  send(
    harness,
    33,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(33)
  let assert protocol.EscalationEvent(record:) = envelope.event
    as "an accepted approval is acked with the escalation event"
  assert record.status == "approved"

  let record = stored(harness, "esc-1")
  assert record.status == durable.Approved
  let assert Ok(committed) = grants.decode_all(record.grants)
  assert committed == [wall(60)]
    as "the commit must spend the echoed diff, not the stored one"
}

/// A record raised through a door that names no call and no action — the
/// shape everything written before this change has. It must still reach
/// a client renderable, and must still be answerable: a client that
/// echoes the nothing it was given matches.
pub fn a_record_with_no_action_still_renders_and_still_approves_test() {
  let harness = start_harness()
  subscribe(harness)
  let assert Ok(Nil) =
    api.raise_escalation(
      harness.runtime,
      "esc-legacy",
      grants.encode_denial(
        reason: "tool requirements exceed the session policy",
        source: broker_escalation.PolicyDenial,
        wanted: [to_registry()],
      ),
    )
    as "the unscoped door must still file a record"
  let rendered = next_escalation(harness)
  assert rendered.op == ""
  assert rendered.strand == ""
  assert rendered.tool == ""
  assert rendered.action == ""
  assert rendered.preview == ""

  send(
    harness,
    34,
    protocol.Approve(
      escalation_id: "esc-legacy",
      grants: [to_registry()],
      action: "",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(34)
  let assert protocol.EscalationEvent(record:) = envelope.event
    as "a record naming no action must still be approvable"
  assert record.status == "approved"
  assert stored(harness, "esc-legacy").status == durable.Approved
}

/// A decided record refuses a second answer, and the refusal is
/// `not_pending` rather than a stale echo: the question is closed, not
/// changed.
pub fn approve_of_a_decided_record_is_not_pending_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(61)),
    durable.Action(tool: "bash", digest: "d-1", preview: "{}"),
    [wall(60)],
  )
  let _rendered = next_escalation(harness)
  send(
    harness,
    35,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let _ack = next(harness)
  send(
    harness,
    36,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  expect_error(harness, 36, "not_pending")
}

// --- provider tap cancellation --------------------------------------------

pub fn delayed_approve_cannot_answer_reopened_same_action_test() {
  let #(harness, displayed) = reopened_same_question()
  send(
    harness,
    801,
    protocol.Approve("same-question", [wall(60)], "same-action", displayed.seq),
  )
  let assert protocol.ErrorEvent(code: "stale_approval", ..) =
    next_reply(harness, 801, 8).event
    as "an old approval cannot answer the reopened question"
  assert stored(harness, "same-question").status == durable.Pending
  assert stored(harness, "same-question").origin == None
}

pub fn gateway_approve_wakes_strand_when_escalation_detached_async_test() {
  let harness = start_harness()
  subscribe(harness)
  let action = durable.Action("bash", "d-async", "{\"command\":\"make\"}")
  claim(harness, "esc-async", scope_on("main", op_id(90)), action, [wall(60)])
  let displayed = next_escalation(harness)
  let assert Ok(Nil) =
    api.put_reserved_fact(
      harness.runtime,
      "client/escalation_async/esc-async",
      json.Int(displayed.seq),
    )
  assert notice.activity(harness.runtime, "main") == Ok(notice.Idle)
  send(
    harness,
    803,
    protocol.Approve("esc-async", [wall(60)], "d-async", displayed.seq),
  )
  let reply = next_reply(harness, 803, 8)
  let assert protocol.EscalationEvent(record:) = reply.event
  assert record.status == "approved"
  assert stored(harness, "esc-async").status == durable.Approved

  // The wake is delivered before the reply is sent, but the run it opens is
  // not a lasting state to read back: this harness's settling provider answers
  // at once, so the strand is Busy only for an instant and Idle again by the
  // time a loaded scheduler lets the test look. The durable witness is the
  // notice's mark, which the runtime spends in the same transaction that
  // admits the run, so it is present exactly when the wake happened and stays.
  let assert Ok(Some(_)) =
    api.fact(
      harness.runtime,
      notice.key(notice.Escalation(id: "esc-async", seq: displayed.seq)),
    )
    as "the approval must have woken the idle strand and spent its notice mark"
}

pub fn delayed_deny_cannot_answer_reopened_same_action_test() {
  let #(harness, displayed) = reopened_same_question()
  send(harness, 802, protocol.Deny("same-question", displayed.seq))
  let assert protocol.ErrorEvent(code: "stale_approval", ..) =
    next_reply(harness, 802, 8).event
    as "an old denial cannot answer the reopened question"
  assert stored(harness, "same-question").status == durable.Pending
  assert stored(harness, "same-question").origin == None
}

fn reopened_same_question() {
  let harness = start_harness()
  subscribe(harness)
  let action = durable.Action("bash", "same-action", "{}")
  claim(harness, "same-question", scope_on("main", op_id(81)), action, [
    wall(60),
  ])
  let displayed = next_escalation(harness)
  let assert Ok(_) = api.deny_escalation(harness.runtime, "same-question")
    as "the first question can be closed"
  claim(harness, "same-question", scope_on("main", op_id(82)), action, [
    wall(60),
  ])
  let assert Ok(current) = api.escalation_cell(harness.runtime, "same-question")
    as "the reopened question exists"
  assert current.seq > displayed.seq
  assert current.record.action == Some("same-action")
  #(harness, displayed)
}

fn cancellable_provider(cancelled: Subject(Nil)) -> effects.ProviderSurface {
  effects.ProviderSurface(timeout_ms: 1000, request: fn(_spec) {
    let events = process.new_subject()
    stream.immediate(events:, cancel: fn() {
      process.send(cancelled, Nil)
      process.send(
        events,
        stream.Failed(
          error: stream.ProviderCancelled,
          accounting: accounting.empty(),
        ),
      )
    })
  })
}

fn cancellation_spec() -> effects.RequestSpec {
  effects.GenerationRequest(
    response_entry: ids.mint_entry(ids.generator(clock.fixed(0), 991)).0,
    operation: op_id(919),
    step_id: "turn-1",
    attempt: 1,
    configuration: machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: [],
    ),
    context: [],
    stream_options: json.Object([]),
  )
}

pub fn preview_observation_drops_backlog_but_preserves_consumer_and_cancel_test() {
  let supplied = process.new_subject()
  let seen = process.new_subject()
  let observer_ready = process.new_subject()
  let cancelled = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 5000, request: fn(_) {
      let events = process.new_subject()
      process.send(supplied, events)
      stream.immediate(events:, cancel: fn() {
        process.send(cancelled, Nil)
        process.send(
          events,
          stream.Failed(
            stream.ProviderCancelled,
            accounting: accounting.empty(),
          ),
        )
      })
    })
  let handle =
    provider_relay.prepare_preview(surface, cancellation_spec(), fn() {
      let release = process.new_subject()
      process.send(observer_ready, release)
      blocked_preview(seen, release)
    })
    |> stream.start_prepared
  let witness = stream.watch_drain(handle)
  let assert Ok(release) = process.receive(observer_ready, within: 1000)
    as "the observer owns its release capability"
  let assert Ok(events) = process.receive(supplied, within: 1000)
    as "the inner stream is ready"
  process.send(events, stream.Delta(stream.TextDelta(0, "first")))
  let assert Ok(stream.Delta(_)) = process.receive(seen, within: 1000)
    as "one preview callback is outstanding"

  // Every authoritative delta passes the busy optional observer in order.
  int.range(1, 51, Nil, fn(_, index) {
    process.send(events, stream.Delta(stream.TextDelta(index, "next")))
  })
  int.range(0, 51, Nil, fn(_, index) {
    let assert Ok(stream.Delta(stream.TextDelta(actual, _))) =
      stream.next(handle, within: 1000)
      as "the runtime receives every delta without waiting for preview"
    assert actual == index
    Nil
  })
  stream.cancel(handle)
  assert process.receive(cancelled, within: 1000) == Ok(Nil)
  assert process.receive(seen, within: 50) == Error(Nil)

  // One release exposes the terminal immediately, not fifty queued callbacks.
  process.send(release, Nil)
  assert process.receive(seen, within: 1000)
    == Ok(stream.Failed(
      stream.ProviderCancelled,
      accounting: accounting.empty(),
    ))
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
    as "the consumer receives one cancellation terminal"
  assert stream.underlying_error(error) == stream.ProviderCancelled
  assert stream.await_drain_forever(witness) == stream.Drained
}

fn blocked_preview(seen, release) -> provider_relay.ObservationCallback {
  provider_relay.ObservationCallback(fn(event) {
    process.send(seen, event)
    case event {
      stream.Delta(_) -> {
        let assert Ok(Nil) = process.receive(release, within: 1000)
          as "the test releases its bounded outstanding observer"
        blocked_preview(seen, release)
      }
      stream.Settled(..) | stream.Failed(..) -> blocked_preview(seen, release)
    }
  })
}

pub fn preview_sources_bound_blocked_gateway_and_disable_after_timeout_test() {
  let harness = start_harness()
  let #(connection, _, _) = authenticated(harness, access.Owner, process.self())
  let pid = gateway.connection_pid(connection)
  let baseline = process_monitor_count(pid)
  let supplied = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 5000, request: fn(_) {
      let events = process.new_subject()
      process.send(supplied, events)
      stream.immediate(events:, cancel: fn() {
        process.send(
          events,
          stream.Failed(
            stream.ProviderCancelled,
            accounting: accounting.empty(),
          ),
        )
      })
    })
  let tapped = gateway.tap_preview_provider(surface, to: harness.hub.name)
  let handles =
    list.map(list.repeat(Nil, 17), fn(_) {
      let handle =
        effects.prepare_provider(tapped, cancellation_spec())
        |> stream.start_prepared
      let assert Ok(events) = process.receive(supplied, within: 1000)
        as "the inner source is ready"
      #(handle, events, stream.watch_drain(handle))
    })
  let assert poll.Answered(Nil) =
    poll.until(within: 1000, every: 5, attempt: fn() {
      case process_monitor_count(pid) == baseline + 16 {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "only sixteen original observers receive leases"
  let assert True = suspend_test_process(pid) as "block the original gateway"

  // Each admitted source contributes at most one bounded payload. The refused
  // seventeenth source contributes none; after timeout, no source retries.
  list.each(handles, fn(pair) {
    process.send(
      pair.1,
      stream.Delta(stream.TextDelta(0, string.repeat("x", 40_000))),
    )
  })
  process.sleep(300)
  let initial_queue = process_queue_length(pid)
  list.each(handles, fn(pair) {
    int.range(0, 50, Nil, fn(_, index) {
      process.send(pair.1, stream.Delta(stream.TextDelta(index, "later")))
    })
  })
  process.sleep(100)
  let later_queue = process_queue_length(pid)
  let assert True = resume_test_process(pid) as "resume the original gateway"
  assert initial_queue >= 16
  assert initial_queue <= 17
  assert later_queue <= 17

  // Timed-out sources retain their permits until original terminal release,
  // rather than allowing new sources to overlap their queued payloads.
  assert process_monitor_count(pid) == baseline + 16
  list.each(handles, fn(pair) { stream.cancel(pair.0) })
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case process_monitor_count(pid) == baseline {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "ordered terminal release reclaims every source"
  list.each(handles, fn(pair) {
    assert stream.await_drain_forever(pair.2) == stream.Drained
  })
  let _ = api.close(harness.runtime)
  Nil
}

fn process_monitor_count(pid) {
  let assert Ok(monitors) =
    decode.run(
      test_process_info(pid, atom.create("monitors")),
      decode.at([1], decode.list(decode.dynamic)),
    )
    as "the gateway reports its monitor inventory"
  list.length(monitors)
}

pub fn expired_preview_admission_cannot_allocate_after_caller_timeout_test() {
  let harness = start_harness()
  let #(connection, _, _) = authenticated(harness, access.Owner, process.self())
  let pid = gateway.connection_pid(connection)
  let baseline = process_monitor_count(pid)
  let supplied = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 5000, request: fn(_) {
      let events = process.new_subject()
      process.send(supplied, events)
      stream.immediate(events:, cancel: fn() {
        process.send(
          events,
          stream.Failed(
            stream.ProviderCancelled,
            accounting: accounting.empty(),
          ),
        )
      })
    })
  let tapped = gateway.tap_preview_provider(surface, to: harness.hub.name)
  let assert True = suspend_test_process(pid) as "delay the lease request"
  let handle =
    effects.prepare_provider(tapped, cancellation_spec())
    |> stream.start_prepared
  let witness = stream.watch_drain(handle)
  let assert Ok(events) = process.receive(supplied, within: 1000)
    as "the real stream does not depend on optional preview admission"
  process.sleep(250)
  let assert True = resume_test_process(pid)
    as "process the already expired request"

  // A synchronous mailbox barrier follows the expired request. No replacement
  // lease may be granted, even though the observer remains alive.
  assert gateway.attached(harness.hub) == 2
  assert process_monitor_count(pid) == baseline
  process.send(events, stream.Delta(stream.TextDelta(0, "still authoritative")))
  assert stream.next(handle, within: 1000)
    == Ok(stream.Delta(stream.TextDelta(0, "still authoritative")))
  assert process_monitor_count(pid) == baseline
  stream.cancel(handle)
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
    as "the consumer receives one cancellation terminal"
  assert stream.underlying_error(error) == stream.ProviderCancelled
  assert stream.await_drain_forever(witness) == stream.Drained
  let _ = api.close(harness.runtime)
  Nil
}

fn process_queue_length(pid) {
  let assert Ok(count) =
    decode.run(
      test_process_info(pid, atom.create("message_queue_len")),
      decode.at([1], decode.int),
    )
    as "the original gateway reports its queue length"
  count
}

@external(erlang, "erlang", "process_info")
fn test_process_info(pid: process.Pid, item: atom.Atom) -> Dynamic

@external(erlang, "erlang", "suspend_process")
fn suspend_test_process(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_test_process(pid: process.Pid) -> Bool

fn prepared_probe(started: Subject(Nil)) -> stream.PreparedStream {
  let begin = process.new_subject()
  let cancel = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let should_start =
        process.new_selector()
        |> process.select_map(begin, fn(_nil) { True })
        |> process.select_map(cancel, fn(_nil) { False })
        |> process.selector_receive_forever()
      case should_start {
        False -> Nil
        True -> {
          process.send(started, Nil)
          let _cancel = process.receive_forever(cancel)
          Nil
        }
      }
    })
  stream.PreparedStream(
    handle: stream.owned(events: process.new_subject(), owner:, cancel: fn() {
      process.send(cancel, Nil)
    }),
    begin: fn() { process.send(begin, Nil) },
  )
}

fn prepared_provider(started: Subject(Nil)) -> effects.ProviderSurface {
  effects.PreparedProviderSurface(
    timeout_ms: 1000,
    request: fn(_spec) { prepared_probe(started) |> stream.start_prepared },
    prepare: fn(_spec) { prepared_probe(started) },
  )
}

pub fn provider_tap_forwards_explicit_cancellation_once_test() {
  let cancelled = process.new_subject()
  let tapped =
    gateway.tap_provider(cancellable_provider(cancelled), to: addresses.new())
  let handle = tapped.request(cancellation_spec())

  stream.cancel(handle)

  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
  let assert stream.ProviderCancelled = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
  assert list.any(stream.failure_context(error), fn(context) {
    context.source == stream.RelaySource
    && context.cause == stream.CancellationRequested
  })
  assert stream.next(handle, within: 10) == Error(Nil)
}

pub fn provider_tap_cancel_before_begin_starts_no_inner_work_test() {
  let started = process.new_subject()
  let tapped =
    gateway.tap_provider(prepared_provider(started), to: addresses.new())
  let stream.PreparedStream(handle:, begin:) =
    effects.prepare_provider(tapped, cancellation_spec())
  let drain_witness = stream.watch_drain(handle)

  stream.cancel(handle)
  assert stream.await_drain_forever(drain_witness) == stream.Drained
  begin()

  assert process.receive(started, within: 50) == Error(Nil)
}

pub fn provider_tap_cancels_when_its_consumer_dies_test() {
  let cancelled = process.new_subject()
  let ready = process.new_subject()
  let tapped =
    gateway.tap_provider(cancellable_provider(cancelled), to: addresses.new())
  let consumer =
    process.spawn_unlinked(fn() {
      let handle = tapped.request(cancellation_spec())
      process.send(ready, Nil)
      let _ = stream.next(handle, within: 5000)
      Nil
    })
  let assert Ok(Nil) = process.receive(ready, within: 1000)

  process.kill(consumer)

  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
}

pub fn provider_relay_bounds_unacknowledged_cancellation_test() {
  let cancelled = process.new_subject()
  let consumers = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      process.send(consumers, process.self())
      let events = process.new_subject()
      stream.immediate(events:, cancel: fn() { process.send(cancelled, Nil) })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) { Nil })
  let drain_witness = stream.watch_drain(handle)
  let assert Ok(direct_consumer) = process.receive(consumers, within: 1000)
  let direct_monitor = process.monitor(direct_consumer)

  stream.cancel(handle)

  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 2500)
  let assert stream.CancellationUnconfirmed = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
  let assert Ok(True) =
    process.new_selector()
    |> process.select_specific_monitor(direct_monitor, fn(_down) { True })
    |> process.selector_receive(1000)
  assert stream.await_drain_forever(drain_witness) == stream.Drained
}

pub fn provider_relay_custodian_is_distinct_from_inner_consumer_test() {
  let callers = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      process.send(callers, process.self())
      let events = process.new_subject()
      process.send(
        events,
        stream.Failed(
          error: stream.ProviderCancelled,
          accounting: accounting.empty(),
        ),
      )
      stream.immediate(events:, cancel: fn() { Nil })
    })
  let prepared =
    provider_relay.prepare(surface, cancellation_spec(), fn(_event) { Nil })
  let handle = prepared.handle

  // The immediate terminal may retire the custodian before a begun request
  // returns. Publish both original monitors while the relay is still parked.
  let drain_witness = stream.watch_drain(handle)
  let assert stream.StreamHandle(owner: Some(owner), ..) = handle
    as "the relay must publish a custodian-backed handle"
  let owner_monitor = process.monitor(owner)
  assert process.receive(callers, within: 20) == Error(Nil)
    as "preparation must not release inner work before custody is published"
  prepared.begin()
  let assert Ok(inner_consumer) = process.receive(callers, within: 1000)

  assert inner_consumer != owner
    as "fallible stream consumption must not be the public drain witness"
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
  let assert stream.ProviderCancelled = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"

  // Deliberately await proof after retirement, not while racing the terminal.
  // Only a monitor installed before begin can retain the original exit reason.
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(owner_monitor, fn(down) { down })
    |> process.selector_receive(1000)
    as "the original custodian must retire normally before drain is inspected"
  assert stream.await_drain(drain_witness, within: 1000) == stream.Drained
}

pub fn provider_relay_cancel_during_inner_start_keeps_guard_test() {
  let entered = process.new_subject()
  let cancelled = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let start_gate = process.new_subject()
      process.send(entered, start_gate)
      let _start = process.receive_forever(start_gate)
      let events = process.new_subject()
      stream.immediate(events:, cancel: fn() {
        process.send(cancelled, Nil)
        process.send(
          events,
          stream.Failed(
            error: stream.ProviderCancelled,
            accounting: accounting.empty(),
          ),
        )
      })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) { Nil })
  let drain_witness = stream.watch_drain(handle)
  let assert stream.StreamHandle(owner: Some(owner), ..) = handle
    as "the relay must publish its guard before inner startup"
  let assert Ok(start_gate) = process.receive(entered, within: 1000)

  stream.cancel(handle)

  assert process.is_alive(owner)
  assert process.receive(cancelled, within: 20) == Error(Nil)
  process.send(start_gate, Nil)
  assert process.receive(cancelled, within: 1000) == Ok(Nil)
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
    as "the cancelled startup produces one terminal"
  assert stream.underlying_error(error) == stream.ProviderCancelled
  assert list.any(stream.failure_context(error), fn(context) {
    context.cause == stream.CancellationRequested
  })
  assert stream.await_drain_forever(drain_witness) == stream.Drained
}

pub fn provider_relay_startup_cancel_has_one_delta_proof_deadline_test() {
  let entered = process.new_subject()
  let flooders = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let start_gate = process.new_subject()
      process.send(entered, start_gate)
      let _start = process.receive_forever(start_gate)
      let events = process.new_subject()
      stream.immediate(events:, cancel: fn() {
        let flooder =
          process.spawn_unlinked(fn() { flood_relay_deltas(events, 700) })
        process.send(flooders, flooder)
      })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) { Nil })
  let assert Ok(start_gate) = process.receive(entered, within: 1000)

  stream.cancel(handle)
  process.send(start_gate, Nil)

  // The flood runs longer than the 1.5-second cancellation grace. The relay
  // must discard each delta without treating activity as renewed proof time.
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 2500)
    as "startup cancellation must keep one fixed proof deadline"
  let assert stream.CancellationUnconfirmed = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
  let assert Ok(flooder) = process.receive(flooders, within: 1000)
  process.kill(flooder)
}

fn flood_relay_deltas(
  events: Subject(stream.StreamEvent),
  remaining: Int,
) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False -> {
      process.send(
        events,
        stream.Delta(stream.TextDelta(index: 0, text: "late")),
      )
      process.sleep(5)
      flood_relay_deltas(events, remaining - 1)
    }
  }
}

/// The guard hands the observer one event at a time and queues whatever
/// arrives behind it, so a stream that outruns the callback is still observed
/// in arrival order and nothing is dropped on the way past. The burst is
/// already in the guard's mailbox before its first acknowledgement, which is
/// the interleaving that a queue kept in the machine's data exists for.
pub fn provider_relay_observes_a_burst_in_order_test() {
  let seen = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let events = process.new_subject()
      list.each([1, 2, 3, 4, 5], fn(index) {
        process.send(events, stream.Delta(stream.TextDelta(index:, text: "d")))
      })
      process.send(
        events,
        stream.Failed(
          error: stream.ProviderCancelled,
          accounting: accounting.empty(),
        ),
      )
      stream.immediate(events:, cancel: fn() { Nil })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(event) {
      process.sleep(5)
      process.send(seen, event)
    })

  assert burst_indices(fn() { process.receive(seen, within: 1000) }, 5)
    == [1, 2, 3, 4, 5]
    as "the observer must see every delta of the burst, in arrival order"
  let assert Ok(stream.Failed(error: stream.ProviderCancelled, accounting: _)) =
    process.receive(seen, within: 1000)
    as "the terminal must reach the observer behind the deltas it followed"

  assert burst_indices(fn() { stream.next(handle, within: 1000) }, 5)
    == [1, 2, 3, 4, 5]
    as "the consumer must be forwarded the same deltas, in the same order"
  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
    as "the terminal is forwarded once the observer has seen it"
  let assert stream.ProviderCancelled = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
}

fn burst_indices(
  next: fn() -> Result(stream.StreamEvent, Nil),
  remaining: Int,
) -> List(Int) {
  case remaining <= 0 {
    True -> []
    False -> {
      let assert Ok(stream.Delta(stream.TextDelta(index:, ..))) = next()
        as "every delta of the burst must arrive"
      [index, ..burst_indices(next, remaining - 1)]
    }
  }
}

/// Consumer death closes the observation boundary: the relay cancels inward
/// and stops, and the terminal that cancellation produces is never handed to
/// the observer. The sink is read only once the custodian has drained, so the
/// answer cannot be "not yet" — the guard and its observer are both gone by
/// then, and anything either of them would have said has been said.
pub fn provider_relay_consumer_death_observes_nothing_test() {
  let cancelled = process.new_subject()
  let seen = process.new_subject()
  let handles = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let events = process.new_subject()
      stream.immediate(events:, cancel: fn() {
        process.send(cancelled, Nil)
        process.send(
          events,
          stream.Failed(
            error: stream.ProviderCancelled,
            accounting: accounting.empty(),
          ),
        )
      })
    })
  let consumer =
    process.spawn_unlinked(fn() {
      let handle =
        provider_relay.wrap(surface, cancellation_spec(), fn(event) {
          process.send(seen, event)
        })
      process.send(handles, handle)
      let _ = stream.next(handle, within: 5000)
      Nil
    })
  let assert Ok(handle) = process.receive(handles, within: 1000)
    as "the relay must be running before its consumer is killed"
  let assert Some(owner) = handle.owner
    as "the relay exposes its original custodian"
  assert !monitored_by_test(owner)
    as "no earlier test-owned monitor can satisfy the drain-witness barrier"
  let drain_witness = stream.watch_drain(handle)

  // Monitoring the custodian and killing its consumer target different PIDs.
  // Observe this test's monitor at the custodian before releasing that kill;
  // creating the local reference alone is not the fixture's acknowledgement.
  assert monitored_by_test(owner)
    as "the custodian has installed this test's original drain monitor"
  process.kill(consumer)

  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
    as "consumer death must cancel the inner stream"
  assert stream.await_drain(drain_witness, within: 1000) == stream.Drained
    as "the custodian retires once the guard and observer are gone"
  assert process.receive(seen, within: 0) == Error(Nil)
    as "a terminal produced by consumer death must never reach the observer"
}

// Compare trusted OTP PID identities without an unchecked cast or new FFI.
fn monitored_by_test(owner: process.Pid) -> Bool {
  let assert Ok(watchers) =
    decode.run(
      test_process_info(owner, atom.create("monitored_by")),
      decode.at([1], decode.list(decode.dynamic)),
    )
    as "the original live custodian reports its incoming monitors"
  let current = string.inspect(process.self())
  list.any(watchers, fn(watcher) { string.inspect(watcher) == current })
}

pub fn provider_relay_worker_crash_fails_promptly_and_cancels_test() {
  let cancelled = process.new_subject()
  let streams = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let events = process.new_subject()
      process.send(streams, events)
      stream.immediate(events:, cancel: fn() { process.send(cancelled, Nil) })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) {
      panic as "observer crash"
    })
  let assert Some(owner) = handle.owner
    as "the relay exposes its original custodian"
  assert !monitored_by_test(owner)
    as "no earlier test-owned monitor can satisfy the drain-witness barrier"
  let drain_witness = stream.watch_drain(handle)

  // The observer's crash retires the custodian from a different process than
  // the one installing this test's monitor, and two senders' signals carry no
  // order between them. The delta that provokes the crash is therefore sent
  // only once the custodian reports the monitor installed; a crash that beat
  // the monitor would settle the witness as ProofLost for a Normal exit.
  assert monitored_by_test(owner)
    as "the custodian has installed this test's original drain monitor"
  let assert Ok(events) = process.receive(streams, within: 1000)
    as "the relay opened its inner stream"
  process.send(
    events,
    stream.Delta(stream.TextDelta(index: 0, text: "before crash")),
  )

  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 1000)
  let assert stream.TransportFailed(reason:) = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
  assert reason == "provider relay worker stopped before a terminal response"
  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
  assert stream.await_drain(drain_witness, within: 1000) == stream.Drained
    as "the custodian retires once the crashed worker is gone"
}

pub fn provider_relay_worker_crash_waits_for_stubborn_owner_test() {
  let cancelled = process.new_subject()
  let owners = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let events = process.new_subject()
      let ready = process.new_subject()
      let owner =
        process.spawn_unlinked(fn() {
          let release = process.new_subject()
          process.send(ready, release)
          let _release = process.receive_forever(release)
          Nil
        })
      let release = process.receive_forever(ready)
      process.send(owners, #(owner, release))
      process.send(
        events,
        stream.Delta(stream.TextDelta(index: 0, text: "before crash")),
      )
      stream.owned(events:, owner:, cancel: fn() {
        process.send(cancelled, Nil)
      })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) {
      panic as "observer crash"
    })
  let drain_witness = stream.watch_drain(handle)
  let assert Ok(#(owner, release)) = process.receive(owners, within: 1000)

  let assert Ok(stream.Failed(error, _)) = stream.next(handle, within: 2500)
  let assert stream.CancellationUnconfirmed = stream.underlying_error(error)
    as "the relay preserves the underlying terminal error"
  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
  assert process.is_alive(owner)
  assert stream.await_drain(drain_witness, within: 20) == stream.TimedOut
  process.send(release, Nil)
  assert stream.await_drain_forever(drain_witness) == stream.Drained
}

pub fn provider_relay_guard_crash_keeps_custodian_until_inner_drain_test() {
  let cancelled = process.new_subject()
  let started = process.new_subject()
  let surface =
    effects.ProviderSurface(timeout_ms: 10_000, request: fn(_spec) {
      let guard = process.self()
      let events = process.new_subject()
      let ready = process.new_subject()
      let owner =
        process.spawn_unlinked(fn() {
          let release = process.new_subject()
          process.send(ready, release)
          let _release = process.receive_forever(release)
          Nil
        })
      let release = process.receive_forever(ready)
      process.send(started, #(guard, owner, release))
      stream.owned(events:, owner:, cancel: fn() {
        process.send(cancelled, Nil)
      })
    })
  let handle =
    provider_relay.wrap(surface, cancellation_spec(), fn(_event) { Nil })
  let drain_witness = stream.watch_drain(handle)
  let assert Ok(#(guard, inner_owner, release)) =
    process.receive(started, within: 1000)
  let assert stream.StreamHandle(owner: Some(witness), ..) = handle

  process.kill(guard)

  let assert Ok(Nil) = process.receive(cancelled, within: 1000)
  assert process.is_alive(inner_owner)
  assert process.is_alive(witness)
  assert stream.await_drain(drain_witness, within: 20) == stream.TimedOut
  process.send(release, Nil)
  assert stream.await_drain_forever(drain_witness) == stream.Drained
}

// --- the operator's schedule surface ---------------------------------------

// The hub's own conduct over a scripted door: what it lists, what code it
// answers each refusal with, and what a successful cancel replies with.
// The real door over a real store is `scheduleadmin_test`'s subject, and
// scripting it here is what keeps this file about the hub.
type DoorMessage {
  ListRows(reply: Subject(Result(List(scheduleadmin.Row), String)))
  CancelRow(
    target: String,
    name: String,
    reply: Subject(Result(Nil, scheduleadmin.CancelRefusal)),
  )
}

fn scripted_admin(rows: List(scheduleadmin.Row)) -> scheduleadmin.Admin {
  let assert Ok(door) =
    actor.new(rows)
    |> actor.on_message(fn(rows, message) {
      case message {
        ListRows(reply:) -> {
          process.send(reply, Ok(rows))
          actor.continue(rows)
        }
        CancelRow(target:, name:, reply:) -> {
          let #(kept, answer) = scripted_cancel(rows, target, name)
          process.send(reply, answer)
          actor.continue(kept)
        }
      }
    })
    |> actor.start
    as "the scripted schedule door must start"
  scheduleadmin.Admin(
    list: fn() { process.call(door.data, waiting: 1000, sending: ListRows) },
    cancel: fn(target, name) {
      process.call(door.data, waiting: 1000, sending: CancelRow(target, name, _))
    },
  )
}

// The real door's three answers, decided the way the real one decides
// them: an operator row cannot be retired, a model row is removed, and
// anything else was never there.
fn scripted_cancel(
  rows: List(scheduleadmin.Row),
  target: String,
  name: String,
) -> #(List(scheduleadmin.Row), Result(Nil, scheduleadmin.CancelRefusal)) {
  case list.find(rows, fn(row) { row.target == target && row.name == name }) {
    Error(Nil) -> #(rows, Error(scheduleadmin.NotFound))
    Ok(found) if found.owner == "operator" -> #(
      rows,
      Error(scheduleadmin.OperatorConfigured),
    )
    Ok(found) -> #(list.filter(rows, fn(row) { row != found }), Ok(Nil))
  }
}

fn operator_row() -> scheduleadmin.Row {
  scheduleadmin.Row(
    name: "nightly",
    target: "main",
    owner: "operator",
    when: "every 3600s, at most 24 times",
    wake: schedule.WakesIdle,
    fired: 7,
    body: "summarize what changed today",
  )
}

fn model_row() -> scheduleadmin.Row {
  scheduleadmin.Row(
    name: "heartbeat",
    target: "sub:main/reviewer-abc123",
    owner: "main",
    when: "every 300s, at most 20 times",
    wake: schedule.SteersOnly,
    fired: 2,
    body: "report where the review has got to",
  )
}

fn schedules_listing(harness: Harness, id: Int) -> List(protocol.ScheduleInfo) {
  let envelope = next(harness)
  assert envelope.reply_to == Some(id)
  let assert protocol.SnapshotEvent(protocol.SchedulesSnapshot(schedules:)) =
    envelope.event
    as "a schedules snapshot was expected"
  schedules
}

/// The `models` posture: a host with no scheduling plane has nothing to
/// list, and says so with an empty listing rather than an error, so a
/// client renders "no schedules" from the same reply shape it always
/// gets.
pub fn schedules_without_a_door_lists_nothing_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 30, protocol.ListSchedules)
  assert schedules_listing(harness, 30) == []
}

/// Order is part of the answer: standing configuration first, then what
/// this session grew. An operator reading the table sees which half is
/// theirs without reading the `owner` column.
pub fn schedules_lists_operator_rows_before_model_rows_test() {
  let harness =
    start_harness_with_schedules(scripted_admin([operator_row(), model_row()]))
  subscribe(harness)
  send(harness, 31, protocol.ListSchedules)
  assert schedules_listing(harness, 31)
    == [
      protocol.ScheduleInfo(
        name: "nightly",
        target: "main",
        owner: "operator",
        when: "every 3600s, at most 24 times",
        wake: protocol.WakesIdle,
        fired: 7,
        body: "summarize what changed today",
      ),
      protocol.ScheduleInfo(
        name: "heartbeat",
        target: "sub:main/reviewer-abc123",
        owner: "main",
        when: "every 300s, at most 20 times",
        wake: protocol.SteersOnly,
        fired: 2,
        body: "report where the review has got to",
      ),
    ]
}

/// The reply to a cancel *is* the listing that remains, which is what
/// lets a client re-render from one round trip. A success followed by a
/// stale table would be the same bug the poke after a retire exists to
/// prevent, one layer up.
pub fn cancelling_a_model_schedule_replies_with_what_remains_test() {
  let harness =
    start_harness_with_schedules(scripted_admin([operator_row(), model_row()]))
  subscribe(harness)
  send(
    harness,
    32,
    protocol.CancelSchedule(
      target: "sub:main/reviewer-abc123",
      name: "heartbeat",
    ),
  )
  let remaining = schedules_listing(harness, 32)
  assert list.map(remaining, fn(row) { row.name }) == ["nightly"]

  // And the door was actually asked, not merely answered: a second
  // listing agrees with the reply.
  send(harness, 33, protocol.ListSchedules)
  assert list.map(schedules_listing(harness, 33), fn(row) { row.name })
    == ["nightly"]
}

/// A conflict rather than a bad request: the name is real and the
/// operator may certainly end it — the file is where they do it.
pub fn cancelling_an_operator_schedule_is_a_conflict_test() {
  let harness =
    start_harness_with_schedules(scripted_admin([operator_row(), model_row()]))
  subscribe(harness)
  send(harness, 34, protocol.CancelSchedule(target: "main", name: "nightly"))
  expect_error(harness, 34, protocol.code_conflict)

  // Refused means untouched: both rows are still there.
  send(harness, 35, protocol.ListSchedules)
  assert list.length(schedules_listing(harness, 35)) == 2
}

pub fn cancelling_an_unknown_schedule_is_a_bad_request_test() {
  let harness = start_harness_with_schedules(scripted_admin([operator_row()]))
  subscribe(harness)
  send(harness, 36, protocol.CancelSchedule(target: "main", name: "ghost"))
  expect_error(harness, 36, protocol.code_bad_request)
}

/// Unsupported rather than an empty success: a cancellation that
/// cancelled nothing must not read as one that worked.
pub fn cancelling_without_a_door_is_unsupported_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 37, protocol.CancelSchedule(target: "main", name: "nightly"))
  expect_error(harness, 37, protocol.code_unsupported)
}

// --- pushed delivery (protocol-change/018) ---------------------------------

fn network_fixture_id() -> ids.SessionId {
  let #(id, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1_700_000_000_000), 4211))
  id
}

// The events bus is one process-group scope for the whole emulator, keyed by
// session. A test that publishes on it needs a session of its own, or a
// sibling test subscribed under the same key receives its events when the
// runner overlaps them.
fn summary_fixture_id() -> ids.SessionId {
  let #(id, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1_700_000_000_000), 4212))
  id
}

// The hub the daemon actually serves: network delivery, the bounded
// reader, and — since `protocol-change/018` — a push path.
fn network_harness() -> Harness {
  reserved_fixture(network_fixture_id())
}

fn operator(id: String, name: String) -> access.Principal {
  access.Principal(id, name, access.MemberPrincipal)
}

// Commits one user entry straight through the writer, which publishes to
// the fixture's commit forwarder and so gives the hub a real hint. Answers
// the seq the notice must carry.
fn commit_user_entry(harness: Harness, seed: Int, text: String) -> Int {
  let #(_id, seq) = commit_user_entry_with_id(harness, seed, text)
  seq
}

fn commit_user_entry_with_id(
  harness: Harness,
  seed: Int,
  text: String,
) -> #(ids.EntryId, Int) {
  let #(id, _) =
    ids.mint_entry(ids.generator(clock.fixed(1_700_000_000_001), seed))
  let row =
    core_entry.MessageEntry(
      id:,
      parent: None,
      seq: 0,
      ts: 0,
      message: message.UserMessage(
        content: [message.UserText(text:, text_signature: None)],
        timestamp: 0,
        origin: None,
      ),
      terminate: False,
    )
  let assert Ok(commit) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        [
          tx.InsertEntry(row),
          tx.SetRegister(
            ns: register.StrandLeaf,
            key: "main",
            value: register.leaf_value(Some(id)),
          ),
        ],
        [],
      ),
    )
    as "the fixture entry commits"
  #(id, commit.first_seq)
}

// A real ledger append takes the network gateway's durable pull path. The
// terminal test below must not manufacture a usage push that this hub never
// emits.
fn commit_usage_row(
  harness: Harness,
  seed: Int,
  entry_id: Option(ids.EntryId),
  usage: message.Usage,
) -> Int {
  commit_usage_row_with_details(harness, seed, entry_id, usage, None)
}

fn commit_usage_row_with_details(
  harness: Harness,
  seed: Int,
  entry_id: Option(ids.EntryId),
  usage: message.Usage,
  details: Option(json.JsonValue),
) -> Int {
  let #(id, _) =
    ids.mint_usage(ids.generator(clock.fixed(1_700_000_000_002), seed))
  let row =
    core_entry.UsageRow(
      id:,
      seq: 0,
      entry_id:,
      adjustment: False,
      usage:,
      details:,
    )
  let assert Ok(commit) =
    writer.commit(harness.runtime.tree.writer, tx.Tx([tx.InsertUsage(row)], []))
    as "the provider usage row commits"
  commit.first_seq
}

/// The property issue #240 is about: a peer learns of a commit without
/// asking. What it learns is a *notice* — the seq and the strand — and
/// deliberately not the record, which still travels the credited snapshot
/// path where the size bound and the retention window are enforced.
pub fn a_network_commit_reaches_a_subscribed_socket_as_one_notice_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let seq = commit_user_entry(harness, 71, "hello")

  let envelope = next_on(inbox)
  assert envelope.reply_to == None as "a notice answers no command"
  assert envelope.seq == Some(seq)
  assert envelope.event == protocol.CommittedEvent(strand: "main")

  // And nothing else. An `entry` frame here would be the record itself on
  // a path with neither credit nor a size bound.
  assert process.receive(inbox, within: 100) == Error(Nil)
}

/// Network usage retains its notice and carries one bounded observation.
///
/// A subscribed terminal needs the per-request row to assess a cache miss.
/// Its authoritative session total still comes from the credited capture
/// triggered by the notice.
pub fn a_network_usage_commit_pushes_its_row_and_notice_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let usage =
    message.Usage(
      input: 12,
      output: 400,
      cache_read: 250_000,
      cache_write: 0,
      cache_write_1h: Some(1000),
      reasoning: None,
      total_tokens: 250_412,
      cost: message.UsageCost(0.0, 0.004, 0.25, 0.0, 0.254),
      evidence: usage_evidence.priced_api(),
    )
  let #(entry_id, _entry_seq) = commit_user_entry_with_id(harness, 74, "prompt")
  let _entry_notice = next_on(inbox)
  let seq = commit_usage_row(harness, 73, Some(entry_id), usage)

  let notice = next_on(inbox)
  assert notice.reply_to == None
  assert notice.seq == Some(seq)
  assert notice.event == protocol.CommittedEvent(strand: "main")

  let observed = next_on(inbox)
  assert observed.reply_to == None
  assert observed.seq == Some(seq)
  assert observed.event
    == protocol.UsageObservationEvent(
      strand: "main",
      op: None,
      usage:,
      last_usage: Some(usage),
    )
  assert process.receive(inbox, within: 100) == Error(Nil)
    as "one durable usage row has one observation, not a repeated stream"
}

/// A summary settlement has no entry identity and cannot establish which
/// strand owns its cache counters. Its notice still triggers authoritative
/// capture, but the gateway must not invent a per-strand observation.
pub fn a_network_unattributed_usage_commit_has_no_observation_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let usage =
    message.Usage(
      input: 12,
      output: 400,
      cache_read: 250_000,
      cache_write: 0,
      cache_write_1h: Some(1000),
      reasoning: None,
      total_tokens: 250_412,
      cost: message.UsageCost(0.0, 0.004, 0.25, 0.0, 0.254),
      evidence: usage_evidence.priced_api(),
    )
  let seq = commit_usage_row(harness, 75, None, usage)

  let notice = next_on(inbox)
  assert notice.seq == Some(seq)
  assert notice.event == protocol.CommittedEvent(strand: "main")
  assert process.receive(inbox, within: 100) == Error(Nil)
    as "a row with no entry cannot update an invented strand cache"
}

// A reported request whose counters would, if read as the live strand's
// own, skew its context, output rate and cache readings.
fn auxiliary_usage() -> message.Usage {
  message.Usage(
    input: 40,
    output: 9,
    cache_read: 0,
    cache_write: 0,
    cache_write_1h: None,
    reasoning: None,
    total_tokens: 49,
    cost: message.UsageCost(0.0001, 0.0002, 0.0, 0.0, 0.0003),
    evidence: usage_evidence.priced_api(),
  )
}

fn next_usage_event(harness: Harness, remaining: Int) -> protocol.Event {
  let envelope = next(harness)
  case envelope.event, remaining > 0 {
    protocol.UsageEvent(..), _ -> envelope.event
    _, True -> next_usage_event(harness, remaining - 1)
    _, False -> panic as "a usage frame must arrive"
  }
}

/// A glance or block summary commits a ledger row with no entry and a `phase`
/// detail, so the host attributes it to the live strand. The row must still
/// reach the cost total, but it carries no final-attempt observation: the
/// summarizer's small uncached request on another model would otherwise
/// replace the strand's output rate and feed its cache watch.
pub fn an_auxiliary_usage_row_adds_cost_but_no_observation_test() {
  let harness = start_harness()
  subscribe(harness)
  let usage = auxiliary_usage()
  let _seq =
    commit_usage_row_with_details(
      harness,
      78,
      None,
      usage,
      Some(json.Object([#("phase", json.String("glance"))])),
    )

  let assert protocol.UsageEvent(usage: got, last_usage:, ..) =
    next_usage_event(harness, 8)
  assert got == usage as "the row still bills the session"
  assert last_usage == None
    as "an auxiliary request supplies no reading for the live strand"
}

/// The planner's own summary request also commits without an entry, but it
/// is the strand's request, so its final attempt remains an observation.
pub fn a_strand_summary_usage_row_keeps_its_observation_test() {
  let harness = start_harness()
  subscribe(harness)
  let usage = auxiliary_usage()
  let _seq = commit_usage_row(harness, 79, None, usage)

  let assert protocol.UsageEvent(last_usage:, ..) = next_usage_event(harness, 8)
  assert last_usage == Some(usage)
}

/// An entry found only by the completeness pass has a display strand, but
/// no branch scan proved that strand owns its usage. That fallback must not
/// become a cache observation when the usage row arrives later.
pub fn a_network_fallback_entry_has_no_usage_observation_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let #(entry_id, _) =
    ids.mint_entry(ids.generator(clock.fixed(1_700_000_000_003), 76))
  let row =
    core_entry.MessageEntry(
      id: entry_id,
      parent: None,
      seq: 0,
      ts: 0,
      message: message.UserMessage(
        content: [message.UserText(text: "unclaimed", text_signature: None)],
        timestamp: 0,
        origin: None,
      ),
      terminate: False,
    )
  let assert Ok(_) =
    writer.commit(harness.runtime.tree.writer, tx.Tx([tx.InsertEntry(row)], []))
    as "the unclaimed entry commits"
  let _entry_notice = next_on(inbox)
  let usage =
    message.Usage(
      input: 12,
      output: 400,
      cache_read: 250_000,
      cache_write: 0,
      cache_write_1h: Some(1000),
      reasoning: None,
      total_tokens: 250_412,
      cost: message.UsageCost(0.0, 0.004, 0.25, 0.0, 0.254),
      evidence: usage_evidence.priced_api(),
    )
  let seq = commit_usage_row(harness, 77, Some(entry_id), usage)

  let notice = next_on(inbox)
  assert notice.seq == Some(seq)
  assert notice.event == protocol.CommittedEvent(strand: "main")
  assert process.receive(inbox, within: 100) == Error(Nil)
    as "the completeness-pass fallback cannot update the cache"
}

/// A hub that starts over a store with history in it must treat that
/// history as history. Without the prime, its first hint would push a
/// notice for every sequence the session has ever written.
pub fn a_network_hub_primes_past_history_before_its_first_hint_test() {
  let harness = network_harness()
  let _before = commit_user_entry(harness, 72, "already committed")

  let name = addresses.new()
  let assert Ok(_later) =
    gateway.start(gateway.default_options("sess-01", harness.runtime), name)
    as "a second hub starts over the same store"
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      gateway.Gateway(name:),
      harness.runtime,
      inbox,
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )

  // A hint with nothing new behind it, which is what a hub sees for every
  // sequence that landed before it started.
  let assert Ok(forwarder) =
    gateway.commit_forwarder(to: name, as_name: addresses.new())
    as "the second hub's forwarder starts"
  process.send(forwarder.data, writer.Committed(ordinal: 1, seqs: [], ts: 0))
  assert process.receive(inbox, within: 200) == Error(Nil)
}

// A provider whose one turn is a text delta and then a settled answer.
fn delta_provider(text: String) -> effects.ProviderSurface {
  effects.ProviderSurface(timeout_ms: 1000, request: fn(_spec) {
    let events = process.new_subject()
    process.send(events, stream.Delta(delta: stream.TextDelta(index: 0, text:)))
    let assert Ok(settled) = stream.settle(scripted_answer())
    process.send(
      events,
      stream.Settled(
        message: settled,
        accounting: accounting.from_usage(accounting.unknown_usage(
          usage_evidence.Other,
        )),
      ),
    )
    stream.immediate(events:, cancel: fn() { Nil })
  })
}

/// Deltas are what make a peer see an answer being written rather than a
/// discontinuous sample of it. They stay gated on the subscription: an
/// attachment that has not said it is here is told nothing.
pub fn a_provider_delta_reaches_only_a_subscribed_socket_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let quiet = process.new_subject()
  let assert Ok(_unsubscribed) =
    gateway.attach(harness.hub, fn(frame) { process.send(quiet, frame) })
    as "a second sink attaches without subscribing"

  let tapped = gateway.tap_provider(delta_provider("tok"), to: harness.hub.name)
  let handle = tapped.request(cancellation_spec())
  let assert Ok(stream.Delta(..)) = stream.next(handle, within: 1000)
    as "the runtime's own consumer still sees the delta"
  let assert Ok(stream.Settled(..)) = stream.next(handle, within: 1000)
    as "and its terminal"

  let envelope = next_on(inbox)
  assert envelope.reply_to == None
  let assert protocol.StreamDeltaEvent(
    kind: protocol.TextKind,
    text:,
    generation:,
    ..,
  ) = envelope.event
    as "a subscribed peer is pushed the delta"
  assert text == Some("tok")
  let assert effects.GenerationRequest(response_entry:, ..) =
    cancellation_spec()
    as "the fixture dispatches a generation request"
  assert generation
    == Some(
      json.to_string(
        json.Array([
          json.String("generation"),
          json.String("turn-1"),
          json.Int(1),
          json.String(ids.entry_id_to_string(response_entry)),
        ]),
      ),
    )
    as "production deltas name the exact reserved durable response"
  let terminal = next_on(inbox)
  let assert protocol.StreamDeltaEvent(
    kind: protocol.EndKind,
    generation: ended,
    text: None,
    ..,
  ) = terminal.event
    as "the same observer closes the request after its last delta"
  assert ended == generation as "completion cannot retire another request"
  assert process.receive(quiet, within: 100) == Error(Nil)
}

/// Push opens no second way out. A membership that changed retires the
/// attachment before the commit's notice is built — the hint's
/// `revalidate_all` runs ahead of the pull — so the revoked socket is
/// closed and written nothing. The per-frame check inside `deliver` is
/// the second line, reached only by a change between those two reads in
/// one turn, which this fixture does not stage.
pub fn a_revoked_socket_is_retired_rather_than_pushed_to_test() {
  let harness = network_harness()
  let inbox = process.new_subject()
  let #(_handle, auth, closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  process.call(auth, waiting: 1000, sending: ChangeAuth(Error("revoked"), _))

  let _seq = commit_user_entry(harness, 73, "after the revocation")
  let assert Ok(Nil) = process.receive(closed, within: 2000)
    as "the attachment is closed at the authority check"
  assert process.receive(inbox, within: 100) == Error(Nil)
}

// --- the join push (protocol-change/054) ------------------------------------

// A session of its own for a test that needs two hubs side by side, so the
// second hub's store is not the first one's.
fn join_fixture_id(seed: Int) -> ids.SessionId {
  let #(id, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1_700_000_000_000), seed))
  id
}

/// A join reaches the peers already attached as a pushed frame, not at
/// their next refresh. With two network peers subscribed, a third
/// subscribes, and all three are pushed one roster that names all three.
/// An authenticated attachment that has not subscribed is told nothing,
/// because it has not yet said it is here.
pub fn a_join_is_pushed_to_every_subscribed_peer_test() {
  let harness = network_harness()
  let alice = process.new_subject()
  let bob = process.new_subject()
  let #(_, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      alice,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let #(_, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      bob,
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )

  // Bob's join reached Alice as well as Bob, and names both of them.
  let assert Ok(seen) = roster_of(next_on(alice))
    as "the second join is pushed to the first peer"
  assert list.sort(seen, string.compare)
    == ["connection-alice", "connection-bob"]

  let quiet = process.new_subject()
  let #(_, _, _) =
    attach_socket(
      harness.hub,
      harness.runtime,
      quiet,
      operator("quinn", "Quinn"),
      access.Participant(access.Operator),
      process.self(),
    )

  // Carol subscribes by hand rather than through `network_socket`, so that
  // her own copy of the roster is read here with the other two.
  let carol = process.new_subject()
  let #(carol_handle, _, _) =
    attach_socket(
      harness.hub,
      harness.runtime,
      carol,
      operator("carol", "Carol"),
      access.Participant(access.Observer),
      process.self(),
    )
  let assert Ok(_snapshot) =
    gateway.connection_request(
      carol_handle,
      subscribe_frame(harness.runtime, 701),
    )
    as "an observer subscribes"
  let everyone = ["connection-alice", "connection-bob", "connection-carol"]
  list.each([alice, bob, carol], fn(inbox) {
    let pushed = next_on(inbox)
    assert pushed.reply_to == None as "a roster answers no command"
    let assert Ok(peers) = roster_of(pushed)
      as "every subscribed peer is pushed the join"
    assert list.sort(peers, string.compare) == everyone
    assert process.receive(inbox, within: 100) == Error(Nil)
      as "one join is one roster per peer"
  })
  assert process.receive(quiet, within: 100) == Error(Nil)
    as "an authenticated attachment that has not subscribed hears no join"
}

/// Only a join is announced. A second `subscribe` on a connection that is
/// already subscribed changes nothing about who is here, so it pushes no
/// roster; otherwise any attachment, an observer included, could make the
/// hub push to every peer once per request.
pub fn a_second_subscribe_announces_nothing_test() {
  let harness = network_harness()
  let alice = process.new_subject()
  let #(_, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      alice,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let watcher = process.new_subject()
  let #(watcher_handle, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      watcher,
      operator("olive", "Olive"),
      access.Participant(access.Observer),
    )
  let assert Ok(_) = roster_of(next_on(alice))
    as "the observer's first subscribe is a join"

  let _answer =
    gateway.connection_request(
      watcher_handle,
      subscribe_frame(harness.runtime, 702),
    )
  assert process.receive(alice, within: 100) == Error(Nil)
    as "a repeated subscribe is not a join"
  assert process.receive(watcher, within: 100) == Error(Nil)
}

/// A hub serves one session, and a join on one session is never pushed to a
/// peer of another. An observer attached to session A is pushed nothing
/// when a peer subscribes to session B, whose roster names a principal and
/// a connection the observer has no authority to learn about. The second
/// half shows the silence is the session boundary and not a missing push:
/// a join on the observer's own session does reach it.
pub fn a_join_is_not_pushed_to_a_peer_of_another_session_test() {
  let session_a = reserved_fixture(join_fixture_id(4213))
  let session_b = reserved_fixture(join_fixture_id(4214))
  let watcher = process.new_subject()
  let #(_, _, _) =
    network_socket(
      session_a.hub,
      session_a.runtime,
      watcher,
      operator("olive", "Olive"),
      access.Participant(access.Observer),
    )

  let outsider = process.new_subject()
  let #(_, _, _) =
    network_socket(
      session_b.hub,
      session_b.runtime,
      outsider,
      operator("mallory", "Mallory"),
      access.Participant(access.Operator),
    )
  assert process.receive(watcher, within: 200) == Error(Nil)
    as "a join on session B is not pushed to an observer of session A"

  // What keeps the two apart is the attach check: a binding that names
  // session B is refused by session A's hub, so a peer of B never becomes a
  // connection A's roster could name or push to.
  let assert Ok(digest) = access.credential_digest(string.repeat("a", 64))
    as "the fixture digest is valid"
  let mallory = operator("mallory", "Mallory")
  let assert Error(_) =
    gateway.attach_authenticated(
      session_a.hub,
      gateway.Binding(
        ids.session_id_to_string(api.session_id(session_b.runtime)),
        "epoch",
        "incarnation",
        "connection-mallory-a",
        mallory,
        access.Participant(access.Operator),
        digest,
        None,
        gateway.SocketDoor,
      ),
      fn() { Ok(#(mallory, access.Participant(access.Operator))) },
      fn(frame) { process.send(watcher, frame) },
      fn() { Nil },
      fn() { Nil },
      process.self(),
    )
    as "a binding for session B is refused by session A's hub"

  let neighbour = process.new_subject()
  let #(_, _, _) =
    network_socket(
      session_a.hub,
      session_a.runtime,
      neighbour,
      operator("pat", "Pat"),
      access.Participant(access.Operator),
    )
  let assert Ok(seen) = roster_of(next_on(watcher))
    as "a join on session A is pushed to its observer"
  assert list.sort(seen, string.compare)
    == ["connection-olive", "connection-pat"]
}

/// A member whose authority was revoked after it subscribed is pushed
/// nothing when another peer joins. The join's roster leaves through
/// `deliver`, whose per-peer check fails for the revoked member and closes
/// its attachment instead of writing the frame. The joiner's request
/// revalidates only the joiner, so this is the check that stops it.
pub fn a_revoked_member_is_pushed_no_join_test() {
  let harness = network_harness()
  let revoked = process.new_subject()
  let #(_, auth, closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      revoked,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  process.call(auth, waiting: 1000, sending: ChangeAuth(Error("revoked"), _))

  let joiner = process.new_subject()
  let #(_, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      joiner,
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )
  let assert Ok(Nil) = process.receive(closed, within: 2000)
    as "the join's per-peer check closes the revoked attachment"
  assert process.receive(revoked, within: 100) == Error(Nil)
    as "the revoked member is written no roster"
}

// --- the per-strand queue (protocol-change/018, ruling 3) ------------------

// Whether the scripted provider's turn may finish yet.
type GateState {
  Parked
  Released
}

type GateMessage {
  /// A provider turn asking to be held. The subject is replied to when the
  /// gate opens, or at once if it is open already.
  ParkGate(Subject(Nil))

  ReleaseGate(Subject(Nil))
}

fn start_gate() -> Subject(GateMessage) {
  let assert Ok(gate) =
    actor.new(#(Parked, []))
    |> actor.on_message(fn(state, message) {
      let #(opened, waiting) = state
      case message, opened {
        ParkGate(waiter), Released -> {
          process.send(waiter, Nil)
          actor.continue(state)
        }
        ParkGate(waiter), Parked ->
          actor.continue(#(Parked, [waiter, ..waiting]))
        ReleaseGate(reply), _ -> {
          list.each(waiting, fn(waiter) { process.send(waiter, Nil) })
          process.send(reply, Nil)
          actor.continue(#(Released, []))
        }
      }
    })
    |> actor.start
    as "the provider gate starts"
  gate.data
}

fn release_gate(gate: Subject(GateMessage)) -> Nil {
  process.call(gate, waiting: 5000, sending: ReleaseGate)
}

// The provider publishes its owner before waiting at the test gate. Stop can
// therefore retire a parked request exactly as it can a production stream.
fn parked_provider(gate: Subject(GateMessage)) -> effects.ProviderSurface {
  effects.PreparedProviderSurface(
    timeout_ms: 30_000,
    prepare: fn(_spec) { prepare_parked(gate) },
    request: fn(_spec) { prepare_parked(gate) |> stream.start_prepared },
  )
}

fn prepare_parked(gate: Subject(GateMessage)) -> stream.PreparedStream {
  let events = process.new_subject()
  let ready = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let begin = process.new_subject()
      let cancel = process.new_subject()
      process.send(ready, #(begin, cancel))
      let start =
        process.new_selector()
        |> process.select_map(begin, fn(_nil) { True })
        |> process.select_map(cancel, fn(_nil) { False })
        |> process.selector_receive_forever()
      case start {
        False -> Nil
        True -> {
          let waiting = process.new_subject()
          process.send(gate, ParkGate(waiting))
          let finish =
            process.new_selector()
            |> process.select_map(waiting, fn(_nil) { True })
            |> process.select_map(cancel, fn(_nil) { False })
            |> process.selector_receive_forever()
          let terminal = case finish {
            True -> {
              let assert Ok(settled) = stream.settle(scripted_answer())
                as "the fixture answer must settle"
              stream.Settled(
                message: settled,
                accounting: accounting.from_usage(accounting.unknown_usage(
                  usage_evidence.Other,
                )),
              )
            }
            False ->
              stream.Failed(
                stream.ProviderCancelled,
                accounting: accounting.empty(),
              )
          }
          process.send(events, terminal)
        }
      }
    })
  let assert Ok(#(begin, cancel)) = process.receive(ready, 1000)
    as "the parked owner publishes its own control subjects"
  stream.PreparedStream(
    handle: stream.owned(events:, owner:, cancel: fn() {
      process.send(cancel, Nil)
    }),
    begin: fn() { process.send(begin, Nil) },
  )
}

fn parked_network_harness(gate: Subject(GateMessage)) -> Harness {
  start_harness_reserved(
    None,
    None,
    None,
    Some(network_fixture_id()),
    ScriptedProvider(parked_provider(gate)),
    None,
  )
}

fn prompt_frame(id: Int, strand: String, text: String) -> String {
  protocol.encode_command(protocol.CommandEnvelope(
    id:,
    command: protocol.Prompt(strand:, text:),
  ))
}

fn outcome_status(frame: String) -> String {
  let assert Ok(envelope) = protocol.decode_event(frame) as "the reply decodes"
  let assert protocol.MutationOutcome(json.Object(fields)) = envelope.event
    as "a mutation outcome was expected"
  let assert Ok(json.String(status)) = list.key_find(fields, "status")
    as "the outcome carries a status"
  status
}

/// Steering has capacity even when ordinary input has filled its queue. The
/// parked provider cannot finish naturally, so seeing the steer before release
/// proves that the gateway preempted it and retained the queued turns.
pub fn steer_preempts_and_precedes_a_full_turn_queue_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(810, "main", "open"))
    as "the first prompt opens the parked run"
  list.each([811, 812, 813, 814], fn(id) {
    let assert Ok(frame) =
      gateway.connection_request(
        socket,
        protocol.encode_command(protocol.CommandEnvelope(
          id:,
          command: protocol.FollowUp(
            strand: "main",
            text: "queued " <> int.to_string(id),
          ),
        )),
      )
      as "each ordinary follow-up is accepted"
    assert outcome_status(frame) == "queued"
  })

  let assert Ok(steered) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(
        id: 815,
        command: protocol.Steer(strand: "main", text: "change direction"),
      )),
    )
    as "the full turn queue still has room for steering"
  assert outcome_status(steered) == "queued"
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) {
        ["open", "change direction"] -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the steer starts without waiting for the parked provider"

  release_gate(gate)
  let expected = [
    "open", "change direction", "queued 811", "queued 812", "queued 813",
    "queued 814",
  ]
  let assert poll.Answered(_) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case user_prompt_texts(harness) == expected {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "all queued turns survive preemption and retain their order"
}

/// Escape halts the strand: the aborted run retires and nothing held starts
/// on its own. The operator's next prompt joins the held queue and releases
/// the whole batch, in order and with the new prompt last, before the
/// replacement provider runs. Long multiline prompts must remain complete
/// rather than becoming excerpts.
pub fn abort_halts_held_input_until_the_next_prompt_releases_it_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let next = string.repeat("Keep this complete line.\n", 256)
  let last = "First line\n\nLast queued instruction"
  list.each([#(820, "open"), #(821, next), #(822, last)], fn(item) {
    let assert Ok(_) =
      gateway.connection_request(socket, prompt_frame(item.0, "main", item.1))
      as "the prompt or queued turn is accepted"
    Nil
  })
  let assert Ok(_) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(
        id: 823,
        command: protocol.Abort("main"),
      )),
    )
    as "Escape is acknowledged"

  // The aborted run retires, which is the idle transition the old contract
  // drained on. Under 033 it drains nothing: the strand goes idle and the
  // two held prompts stay in the queue, waiting for the operator.
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the aborted operation retires and leaves the strand idle"
  assert user_prompt_texts(harness) == ["open"]
    as "an idle strand after Escape starts nothing on its own"
  let reader =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert [_, _] = queued_rows(reader, 824)
    as "both held prompts are still held after the abort retires"

  // What the operator types next is the release. It is an ordinary prompt,
  // held behind the two already there, and the batch runs as one admission.
  let expected = ["open", next, last, "and then this"]
  let assert Ok(_) =
    gateway.connection_request(
      socket,
      prompt_frame(826, "main", "and then this"),
    )
    as "the release prompt is accepted"
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) == expected {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "every held message and the release commit before the replacement provider is released"

  release_gate(gate)

  // The first poll already proved the batch committed while the provider was
  // parked, so repeating it proves nothing. What release adds is settlement:
  // the replacement run reaches the end of the batch and leaves the strand
  // with no live operation, having admitted nothing beyond those three.
  let assert poll.Answered(_) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the replacement run settles once the provider is released"
  assert user_prompt_texts(harness) == expected
    as "Escape admitted every queued turn exactly once"
}

/// A queue that was full when the operator pressed Escape still accepts the
/// message that releases it. The bound counts messages waiting for a run and
/// this one ends the wait, so the queue it joins drains rather than grows.
/// Refusing it would leave the operator's own recovery path as the single
/// submission a full halted queue can never accept.
pub fn abort_releases_a_full_queue_on_the_next_prompt_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(840, "main", "open"))
    as "the first prompt opens the parked run"
  list.each([841, 842, 843, 844], fn(id) {
    let assert Ok(frame) =
      gateway.connection_request(
        socket,
        prompt_frame(id, "main", "queued " <> int.to_string(id)),
      )
      as "each ordinary prompt is accepted until the bound"
    assert outcome_status(frame) == "queued"
  })

  // The bound is live before the abort. Without this refusal the release
  // below would prove only that the queue had room all along.
  let assert Ok(refused) =
    gateway.connection_request(
      socket,
      prompt_frame(845, "main", "one too many"),
    )
    as "the fifth prompt is answered"
  let assert Ok(envelope) = protocol.decode_event(refused)
    as "the refusal decodes"
  let assert protocol.ErrorEvent(code:, ..) = envelope.event
    as "a full queue refuses an ordinary prompt while the run is live"
  assert code == protocol.code_conflict

  let assert Ok(_) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(
        id: 846,
        command: protocol.Abort("main"),
      )),
    )
    as "Escape is acknowledged"
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the aborted operation retires and leaves the strand idle"
  assert user_prompt_texts(harness) == ["open"]
    as "a full queue starts nothing of its own after the abort"

  // The same fifth message, now a release rather than an addition.
  let assert Ok(released) =
    gateway.connection_request(socket, prompt_frame(847, "main", "and now go"))
    as "the release reaches the gateway"
  assert outcome_status(released) == "queued"
    as "the bound does not refuse the message that lifts the halt"
  let expected = [
    "open", "queued 841", "queued 842", "queued 843", "queued 844", "and now go",
  ]
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) == expected {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the whole halted queue and its release reach one successor in order"
  release_gate(gate)
}

/// Batch admission transfers original messages rather than joining their text.
/// Another author's image and all text blocks survive before provider
/// settlement, and the release keeps its own author too.
pub fn abort_batch_preserves_each_authors_complete_message_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let bob =
    queued_socket(
      harness,
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 830, protocol.Prompt("main", "open"))
  let first = string.repeat("Full first message\n", 300)
  let content = [
    message.UserText("Before the image\n", None),
    message.UserImage("AQID", "image/png"),
    message.UserText(string.repeat("After the image\n", 300), None),
  ]
  assert_queue_outcome(queued_request(
    alice,
    831,
    protocol.Prompt("main", first),
  ))
  assert_queue_outcome(queued_request(
    bob,
    832,
    protocol.PromptContent("main", content),
  ))
  let #(submitted_at, _) = clock.read(harness.runtime.effects.clock)
  let _ = queued_request(alice, 833, protocol.Abort("main"))

  // The aborted run retires and the gateway is asked what it holds, which is
  // the round trip that would have drained the queue under 032. Both messages
  // are still there, so Bob's prompt below releases a halt rather than joining
  // a batch that was leaving anyway.
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the aborted operation retires and leaves the strand idle"
  let assert [_, _] = queued_rows(alice, 834)
    as "both messages are still held after the abort retires"

  // Bob's release lifts Alice's halt: the queue belongs to the strand, not
  // to whoever pressed Escape, so any client's next prompt sends the batch.
  assert_queue_outcome(queued_request(
    bob,
    835,
    protocol.Prompt("main", "go on"),
  ))
  let assert poll.Answered(messages) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      let messages = queue_messages(harness)
      case list.length(messages) == 4 {
        True -> poll.Done(messages)
        False -> poll.Retry
      }
    })
    as "the held messages and the release commit while the replacement provider remains parked"
  let assert [_, first_message, image_message, release] = messages
    as "the batch retains two distinct user messages and the release"
  assert first_message
    == message.UserMessage(
      [message.UserText(first, None)],
      submitted_at,
      Some(message.Origin("alice", "Alice")),
    )
  assert image_message
    == message.UserMessage(
      content,
      submitted_at,
      Some(message.Origin("bob", "Bob")),
    )
  assert release
    == message.UserMessage(
      [message.UserText("go on", None)],
      submitted_at,
      Some(message.Origin("bob", "Bob")),
    )
  assert queued_rows(alice, 836) == []
  release_gate(gate)
}

/// An Escape pressed with nothing held marks no batch, which is the arm
/// `protocol-change/032` chose: an empty queue carries no pending intent, so
/// input submitted after it keeps ordinary behavior. Two corrections typed
/// inside the cancellation window therefore open one successor run between
/// them, the second waiting on the first rather than joining its admission.
///
/// ## Examples
///
/// `scripts/test.sh client --match abort_with_an_empty_queue` runs this arm.
pub fn abort_with_an_empty_queue_admits_only_the_next_message_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 840, protocol.Prompt("main", "open"))

  // Escape reaches a strand whose queue is empty, so no queue is marked and
  // nothing survives the abort to carry a batch intent into what follows.
  let _ = queued_request(alice, 841, protocol.Abort("main"))

  // Both corrections are typed inside the cancellation window. Whether the
  // aborted operation has already retired decides only which of the two is
  // held; neither ordering produces a batch, which is what this pins.
  let _ =
    queued_request(alice, 842, protocol.Prompt("main", "first correction"))
  let _ =
    queued_request(alice, 843, protocol.Prompt("main", "second correction"))
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) == ["open", "first correction"] {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the first correction opens the successor run on its own"

  // Reading the queue is a round trip through the gateway actor, so every
  // drain the gateway was going to perform has already been decided when
  // these rows are built. A batched admission would have emptied them.
  let assert [row] = queued_rows(alice, 844)
    as "the second correction is still held"
  assert queue_field(row, "text") == json.String("second correction")
  assert user_prompt_texts(harness) == ["open", "first correction"]
    as "the parked successor run holds the second correction back"
  release_gate(gate)
}

/// Two peers submitting inside one catch-up window is the case issue #240
/// is really about. The loser is queued rather than refused, and its
/// message reaches the transcript under *its own* author once the run it
/// lost to is done.
pub fn a_prompt_on_a_busy_strand_is_queued_and_drained_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice_inbox = process.new_subject()
  let bob_inbox = process.new_subject()
  let #(alice, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      alice_inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let #(bob, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      bob_inbox,
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )

  let assert Ok(first) =
    gateway.connection_request(alice, prompt_frame(710, "main", "first"))
    as "Alice's prompt is answered"
  assert outcome_status(first) == "admitted"

  let assert Ok(second) =
    gateway.connection_request(bob, prompt_frame(711, "main", "second"))
    as "Bob's prompt is answered"
  assert outcome_status(second) == "queued"

  // The run Bob lost to finishes, and the hub submits what it held.
  release_gate(gate)
  let assert poll.Answered(author) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case held_entry_origin(harness, "second") {
        Some(origin) -> poll.Done(origin)
        None -> poll.Retry
      }
    })
    as "the held prompt is admitted once the strand goes idle"
  assert author == message.Origin("bob", "Bob")
}

/// An observer meeting a busy strand is refused at admission rather than
/// held. The queue is a courtesy extended to a principal who may write; a
/// principal who may not write must learn that from the authority check on
/// the frame, before anything is held on its behalf, because a refusal that
/// waited for the drain would let an observer keep hub memory reserved and
/// would report the refusal at a moment the client can no longer tie to its
/// command.
pub fn an_observer_on_a_busy_strand_is_refused_at_admission_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(alice, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let #(bob, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("bob", "Bob"),
      access.Participant(access.Operator),
    )
  let #(carol, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("carol", "Carol"),
      access.Participant(access.Observer),
    )

  let assert Ok(first) =
    gateway.connection_request(alice, prompt_frame(730, "main", "first"))
    as "Alice's prompt is answered"
  assert outcome_status(first) == "admitted"

  let assert Ok(second) =
    gateway.connection_request(bob, prompt_frame(731, "main", "second"))
    as "Bob's prompt is answered"
  assert outcome_status(second) == "queued"

  // The refusal is the authority check's, not the queue's: `forbidden`
  // rather than the `conflict` an over-full queue answers with.
  let assert Ok(refused) =
    gateway.connection_request(carol, prompt_frame(732, "main", "third"))
    as "Carol's prompt is answered"
  let assert Ok(envelope) = protocol.decode_event(refused)
    as "the refusal decodes"
  let assert protocol.ErrorEvent(code: "forbidden", ..) = envelope.event
    as "an observer may not submit, busy strand or not"

  release_gate(gate)
  let assert poll.Answered(_author) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case held_entry_origin(harness, "second") {
        Some(origin) -> poll.Done(origin)
        None -> poll.Retry
      }
    })
    as "the held prompt is admitted once the strand goes idle"

  // Nothing Carol sent reached the transcript, and the drain did not admit
  // it late under somebody else's origin.
  assert held_entry_origin(harness, "third") == None
  assert user_prompt_texts(harness) == ["first", "second"]
}

// Every user prompt the transcript holds, in commit order.
@internal
pub fn user_prompt_texts(harness: Harness) -> List(String) {
  let assert Ok(rows) =
    storage.scan_entries(
      harness.runtime.session.store,
      storage.entry_scan() |> storage.entry_seq_range(Some(1), None),
    )
    as "the fixture reads its own transcript"
  list.filter_map(rows, fn(row) {
    case row {
      core_entry.MessageEntry(
        message: message.UserMessage(content: [message.UserText(text:, ..)], ..),
        ..,
      ) -> Ok(text)
      _ -> Error(Nil)
    }
  })
}

// The origin on the durable user entry carrying `text`, once one exists.
// That origin is the whole assertion: a queue that re-minted it at drain
// time would credit whoever happened to be attached by then.
fn held_entry_origin(harness: Harness, text: String) -> Option(message.Origin) {
  let assert Ok(rows) =
    storage.scan_entries(
      harness.runtime.session.store,
      storage.entry_scan() |> storage.entry_seq_range(Some(1), None),
    )
    as "the fixture reads its own transcript"
  list.fold(rows, None, fn(found, row) {
    case row {
      core_entry.MessageEntry(
        message: message.UserMessage(content: [content], origin:, ..),
        ..,
      ) ->
        case content == message.UserText(text:, text_signature: None) {
          True -> origin
          False -> found
        }
      _ -> found
    }
  })
}

/// The bound. A strand whose run never settles must not let a peer grow
/// hub memory without limit, so the fifth submission gets the conflict the
/// whole command used to answer with.
pub fn a_fifth_held_prompt_is_refused_as_a_conflict_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let inbox = process.new_subject()
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )

  let assert Ok(opened) =
    gateway.connection_request(socket, prompt_frame(720, "main", "open"))
    as "the first prompt opens the run"
  assert outcome_status(opened) == "admitted"

  let statuses =
    list.map([721, 722, 723, 724], fn(id) {
      let assert Ok(frame) =
        gateway.connection_request(
          socket,
          prompt_frame(id, "main", "queued " <> int.to_string(id)),
        )
        as "each queued prompt is answered"
      outcome_status(frame)
    })
  assert statuses == ["queued", "queued", "queued", "queued"]

  let assert Ok(refused) =
    gateway.connection_request(
      socket,
      prompt_frame(725, "main", "one too many"),
    )
    as "the fifth is answered"
  let assert Ok(envelope) = protocol.decode_event(refused)
    as "the refusal decodes"
  let assert protocol.ErrorEvent(code:, ..) = envelope.event
    as "the fifth is refused rather than queued"
  assert code == protocol.code_conflict
  release_gate(gate)
}

/// A drain that fails for any reason but a busy strand is dropped, and its
/// submitter is told. The report answers no request — the command that
/// queued the prompt was answered when it arrived — so it is pushed.
///
/// The injection is one corrupt `strand.state` cell, which is both halves
/// of the case at once: the hub reads the strand as idle and drains it,
/// and the drain's own read of that cell fails.
pub fn a_drain_that_cannot_be_admitted_reports_to_its_submitter_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let inbox = process.new_subject()
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )

  let assert Ok(opened) =
    gateway.connection_request(socket, prompt_frame(730, "main", "open"))
    as "the first prompt opens the run"
  assert outcome_status(opened) == "admitted"
  let assert Ok(held) =
    gateway.connection_request(socket, prompt_frame(731, "main", "held"))
    as "the second prompt is held"
  assert outcome_status(held) == "queued"

  let assert Ok(_corrupted) =
    writer.commit(
      harness.runtime.tree.writer,
      tx.Tx(
        [
          tx.SetRegister(
            register.StrandState,
            "main",
            register.value(json.String("not a strand state")),
          ),
        ],
        [],
      ),
    )
    as "the corrupt cell commits, and its own hint drives the drain"

  // The admitted first prompt's own notice is already on this sink, so the
  // report is looked for past it rather than in the next frame.
  let assert protocol.ErrorEvent(..) = pushed_error(inbox, 8)
    as "the submitter is told its held prompt was dropped"
  release_gate(gate)
}

fn pushed_error(inbox: Subject(String), remaining: Int) -> protocol.Event {
  let envelope = next_on(inbox)
  case envelope.event, remaining > 0 {
    protocol.ErrorEvent(..), _ -> envelope.event
    _, True -> pushed_error(inbox, remaining - 1)
    _, False -> panic as "a pushed error must reach the submitter"
  }
}

/// A normal prompt cannot pass input whose custody transferred before the
/// runtime retired, even when that retirement's commit hint is still delayed.
pub fn a_prompt_cannot_bypass_held_input_before_the_retirement_hint_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  // Withholding from the first admission also excludes an older hint already
  // queued in the gateway when the runtime's retirement becomes visible.
  let assert True = suspend_test_process(harness.commits)
    as "commit hints are withheld while the runtime can still settle"
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(820, "main", "open"))
    as "the first operation starts"
  let assert Ok(held) =
    gateway.connection_request(socket, prompt_frame(821, "main", "first held"))
    as "the next turn transfers to host custody"
  assert outcome_status(held) == "queued"
  release_gate(gate)
  let retired =
    poll.until(within: 5000, every: 5, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
  let arrived =
    gateway.connection_request(socket, prompt_frame(822, "main", "second held"))
  let assert True = resume_test_process(harness.commits)
    as "the original forwarder resumes before assertions can fail"
  assert retired == poll.Answered(Nil)
    as "the command observes a durably idle runtime before its gateway hint"
  let assert Ok(frame) = arrived as "the new prompt was accepted"
  assert outcome_status(frame) == "queued"
    as "existing host custody takes priority over direct admission"
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 5, attempt: fn() {
      case user_prompt_texts(harness) == ["open", "first held", "second held"] {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the held turn still precedes the newly arrived normal prompt"
}

// Queue edits reuse the parked provider above. The actual held item and its
// revision are obtained through credited metadata, never inferred from text.
// Subscribe and finish its initial credited cut before any later queue read.
// The general mutation fixture intentionally leaves that cut open; these tests
// exercise repeated captures and therefore must return every continuation.
fn queued_socket(
  harness: Harness,
  principal: access.Principal,
  role: access.Authority,
) -> gateway.ConnectionHandle {
  let #(socket, _, _) =
    attach_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      principal,
      role,
      process.self(),
    )
  let assert protocol.SnapshotBegin(header) =
    queued_request(
      socket,
      900,
      protocol.Subscribe(
        ids.session_id_to_string(api.session_id(harness.runtime)),
        None,
      ),
    )
    as "the queued-input fixture subscribes with a credited cut"
  let assert json.String(snapshot_id) = queue_field(header, "snapshot_id")
    as "the initial cut carries its continuation identity"
  finish_queue_capture(socket, snapshot_id, 0, 900_000, 100)
  socket
}

fn finish_queue_capture(
  socket: gateway.ConnectionHandle,
  snapshot_id: String,
  index: Int,
  request: Int,
  remaining: Int,
) -> Nil {
  assert remaining > 0 as "the bounded fixture capture must terminate"
  case
    queued_request(socket, request, protocol.SnapshotNext(snapshot_id, index))
  {
    protocol.SnapshotEnd(_) -> Nil
    protocol.SnapshotChunk(_) ->
      finish_queue_capture(
        socket,
        snapshot_id,
        index + 1,
        request + 1,
        remaining - 1,
      )
    _ ->
      panic as "every credited continuation yields a fragment or its terminal marker"
  }
}

fn queued_request(
  socket: gateway.ConnectionHandle,
  id: Int,
  command: protocol.Command,
) -> protocol.Event {
  let assert Ok(frame) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(id:, command:)),
    )
    as "the queue command receives a bounded reply"
  let assert Ok(envelope) = protocol.decode_event(frame)
    as "the queue reply decodes"
  envelope.event
}

fn queue_field(value: json.JsonValue, key: String) -> json.JsonValue {
  let assert json.Object(fields) = value as "the queue record is an object"
  let assert Ok(value) = list.key_find(fields, key)
    as "the queue record carries its required field"
  value
}

fn queued_rows(
  socket: gateway.ConnectionHandle,
  id: Int,
) -> List(json.JsonValue) {
  let value = queued_metadata(socket, id)
  let assert json.Array(rows) = queue_field(value, "pending_inputs")
    as "queue rows are present even when empty"
  rows
}

// Queue and availability assertions consume the same complete credited metadata
// fragment, then close the transfer so no fixture leaves a capture admitted.
fn queued_metadata(
  socket: gateway.ConnectionHandle,
  id: Int,
) -> json.JsonValue {
  let assert protocol.SnapshotBegin(header) =
    queued_request(socket, id, protocol.CatchUp(0))
    as "queue metadata starts a credited capture"
  let assert json.String(snapshot_id) = queue_field(header, "snapshot_id")
    as "the capture identifies its continuation"
  let assert protocol.SnapshotChunk(chunk) =
    queued_request(socket, id + 1, protocol.SnapshotNext(snapshot_id, 0))
    as "the first credited fragment carries metadata"
  assert queue_field(chunk, "kind") == json.String("metadata")
  let assert json.String(data) = queue_field(chunk, "data")
    as "metadata bytes have their standard base64 encoding"
  let assert Ok(bytes) = bit_array.base64_decode(data)
    as "the metadata encoding is valid"
  assert queue_field(chunk, "total_bytes")
    == json.Int(bit_array.byte_size(bytes))
    as "this bounded fixture's metadata fits in one complete fragment"
  let assert Ok(text) = bit_array.to_string(bytes)
    as "complete metadata is UTF-8"
  let assert Ok(value) = json.parse(text) as "metadata is complete JSON"
  finish_queue_capture(socket, snapshot_id, 1, id * 1000, 100)
  value
}

fn queued_id(row: json.JsonValue) -> String {
  let assert json.String(id) = queue_field(row, "id")
    as "held input has an opaque identity"
  id
}

fn queued_board(
  socket: gateway.ConnectionHandle,
  request: Int,
  id: String,
) -> json.JsonValue {
  let assert protocol.SnapshotEvent(protocol.QueuedInputSnapshot(board)) =
    queued_request(socket, request, protocol.QueuedInputGet("main", id))
    as "the original author receives complete editable text"
  board
}

fn queued_edit(
  socket: gateway.ConnectionHandle,
  request: Int,
  id: String,
  revision: Int,
  text: String,
) -> protocol.Event {
  queued_request(
    socket,
    request,
    protocol.EditQueuedInput("main", id, revision, text),
  )
}

fn assert_queue_outcome(event: protocol.Event) -> Nil {
  let assert protocol.MutationOutcome(body) = event
    as "the held update receives a mutation outcome"
  assert queue_field(body, "status") == json.String("queued")
}

fn queue_messages(harness: Harness) -> List(message.AgentMessage) {
  let assert Ok(rows) =
    storage.scan_entries(
      harness.runtime.session.store,
      storage.entry_scan() |> storage.entry_seq_range(Some(1), None),
    )
    as "the fixture observes admitted messages directly"
  list.filter_map(rows, fn(row) {
    case row {
      core_entry.MessageEntry(message: message.UserMessage(..) as user, ..) ->
        Ok(user)
      _ -> Error(Nil)
    }
  })
}

/// Editing preserves original content custody and FIFO identity across reconnect.
/// The prompt has one text block between two images, since a prompt of two text
/// blocks is locked (protocol-change/135, section 10a, and
/// `queued_input_lock_refuses_blocks_and_ask_answers_test` below); the edit replaces
/// that block where it stands.
///
/// ## Examples
///
/// `scripts/test.sh client --match queued_input_edit` runs the queue regressions.
pub fn queued_input_edit_preserves_images_identity_and_revision_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 1000, protocol.Prompt("main", "open"))
  let first_image = message.UserImage("AQID", "image/png")
  let second_image = message.UserImage("BAUG", "image/jpeg")
  let original = [
    first_image,
    message.UserText("before", Some("old-signature")),
    second_image,
  ]
  assert_queue_outcome(queued_request(
    alice,
    1001,
    protocol.PromptContent("main", original),
  ))
  assert_queue_outcome(queued_request(
    alice,
    1002,
    protocol.FollowUp("main", "duplicate"),
  ))
  assert_queue_outcome(queued_request(
    alice,
    1003,
    protocol.FollowUp("main", "duplicate"),
  ))
  let assert [image_row, first_duplicate, second_duplicate] =
    queued_rows(alice, 1010)
    as "each held submission has its own ordered row"
  let image_id = queued_id(image_row)
  assert queued_id(first_duplicate) != queued_id(second_duplicate)
  assert queue_field(image_row, "revision") == json.Int(0)
  assert queue_field(image_row, "editable") == json.Bool(True)
  let original_board = queued_board(alice, 1012, image_id)
  assert queue_field(original_board, "text") == json.String("before")
  assert queue_field(original_board, "attachment_count") == json.Int(2)

  // A renamed reconnect is still the original principal. Its edit cannot
  // rewrite the author snapshot attached to the original submission.
  gateway.connection_detach(alice)
  let reconnected =
    queued_socket(
      harness,
      operator("alice", "Renamed Alice"),
      access.Participant(access.Operator),
    )
  let replacement = string.repeat("complete document ", 800)
  assert_queue_outcome(queued_edit(reconnected, 1020, image_id, 0, replacement))
  let updated = queued_board(reconnected, 1021, image_id)
  assert queue_field(updated, "text") == json.String(replacement)
  assert queue_field(updated, "revision") == json.Int(1)
  assert queue_field(updated, "attachment_count") == json.Int(2)
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_edit(reconnected, 1022, image_id, 0, "stale")
    as "an old revision cannot overwrite the accepted edit"
  assert_queue_outcome(queued_edit(
    reconnected,
    1023,
    queued_id(second_duplicate),
    0,
    "last",
  ))
  let assert [same_image, same_first, same_second] =
    queued_rows(reconnected, 1030)
    as "editing changes no queue position"
  assert list.map([same_image, same_first, same_second], queued_id)
    == list.map([image_row, first_duplicate, second_duplicate], queued_id)
  let assert json.String(excerpt) = queue_field(same_image, "text")
    as "ordinary metadata retains its bounded excerpt"
  assert string.byte_size(excerpt) <= 512
  assert excerpt != replacement

  release_gate(gate)
  let assert poll.Answered(messages) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      let messages = queue_messages(harness)
      case list.length(messages) == 4 {
        True -> poll.Done(messages)
        False -> poll.Retry
      }
    })
    as "the queue drains once in its original order"
  let assert [
    _,
    message.UserMessage(content:, origin:, timestamp:),
    message.UserMessage(content: middle, ..),
    message.UserMessage(content: last, ..),
  ] = messages
    as "all admitted rows retain their original user-message shape"
  assert content
    == [first_image, message.UserText(replacement, None), second_image]
  assert origin == Some(message.Origin("alice", "Alice"))
  let #(original_time, _) = clock.read(harness.runtime.effects.clock)
  assert timestamp == original_time
  assert middle == [message.UserText("duplicate", None)]
  assert last == [message.UserText("last", None)]
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_edit(reconnected, 1040, image_id, 1, "too late")
    as "a drain that wins never turns an edit into another prompt"
  assert list.length(queue_messages(harness)) == 4
}

/// Complete reads and edits require the original mutable principal.
///
/// ## Examples
///
/// `scripts/test.sh client --match queued_input_edit` runs the queue regressions.
pub fn queued_input_edit_authority_bounds_and_priority_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let bob =
    queued_socket(
      harness,
      access.Principal("owner", "Owner", access.OwnerPrincipal),
      access.Owner,
    )
  let observer =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Observer),
    )
  let _ = queued_request(alice, 1100, protocol.Prompt("main", "open"))
  assert_queue_outcome(queued_request(
    alice,
    1101,
    protocol.FollowUp("main", "first"),
  ))
  assert_queue_outcome(queued_request(
    alice,
    1102,
    protocol.FollowUp("main", string.repeat("x", 48_000)),
  ))
  let assert [first, oversized] = queued_rows(alice, 1110)
    as "both inputs are still held behind the controlled provider"
  let first_id = queued_id(first)
  let oversized_id = queued_id(oversized)

  // Even owner authority does not make another principal the original author.
  list.each([bob, observer], fn(socket) {
    let assert [row, _] = queued_rows(socket, 1120)
      as "every subscribed peer may display the queue"
    assert queue_field(row, "editable") == json.Bool(False)
    let assert protocol.ErrorEvent(code: "forbidden", ..) =
      queued_request(socket, 1122, protocol.QueuedInputGet("main", first_id))
      as "complete editing text is restricted to its mutable author"
    let assert protocol.ErrorEvent(code: "forbidden", ..) =
      queued_edit(socket, 1123, first_id, 0, "someone else's edit")
      as "an observer or another principal cannot replace held text"
  })
  let assert protocol.ErrorEvent(code: "queued_input_too_large", ..) =
    queued_request(alice, 1130, protocol.QueuedInputGet("main", oversized_id))
    as "oversized complete text is refused instead of silently truncated"
  let assert protocol.ErrorEvent(code: "queued_input_too_large", ..) =
    queued_edit(alice, 1131, first_id, 0, string.repeat("\"", 24_000))
    as "the actual escaped reply size bounds a replacement"
  let untouched = queued_board(alice, 1132, first_id)
  assert queue_field(untouched, "revision") == json.Int(0)
  assert queue_field(untouched, "text") == json.String("first")
  assert_queue_outcome(queued_edit(alice, 1133, first_id, 0, "edited first"))
  assert_queue_outcome(queued_edit(
    alice,
    1134,
    oversized_id,
    0,
    "edited second",
  ))

  // Editing ordinary inputs cannot move them ahead of steering. The held
  // provider cannot finish naturally before the explicit release below.
  assert_queue_outcome(queued_request(
    alice,
    1140,
    protocol.Steer("main", "steer first"),
  ))
  let assert poll.Answered(Nil) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) == ["open", "steer first"] {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "steering keeps its priority over edited ordinary input"
  release_gate(gate)
  let assert poll.Answered(Nil) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case
        user_prompt_texts(harness)
        == ["open", "steer first", "edited first", "edited second"]
      {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "edited ordinary messages retain FIFO order after steering"
}

// Repeated client request IDs cannot alias the gateway's held-item identity.
pub fn queued_input_edit_repeated_request_ids_are_distinct_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 1200, protocol.Prompt("main", "open"))
  assert_queue_outcome(queued_request(
    alice,
    1201,
    protocol.FollowUp("main", "first"),
  ))
  assert_queue_outcome(queued_request(
    alice,
    1201,
    protocol.FollowUp("main", "second"),
  ))
  let assert [first, second] = queued_rows(alice, 1210)
    as "both requests create distinct held items"
  let first_id = queued_id(first)
  let second_id = queued_id(second)
  assert first_id != second_id
  assert_queue_outcome(queued_edit(alice, 1220, first_id, 0, "edited first"))
  assert queue_field(queued_board(alice, 1221, first_id), "text")
    == json.String("edited first")
  assert queue_field(queued_board(alice, 1222, second_id), "text")
    == json.String("second")
  release_gate(gate)
}

// --- graceful drain (issue #392) -----------------------------------------

/// A daemon drain returns every held prompt to its submitter, unsent.
///
/// The hub is about to be torn down, so it can no longer promise a held
/// prompt will ever be admitted. Each one is handed back to the exact
/// connection that submitted it as a `held_input_returned` push — the
/// client keeps it as a draft — and the queue is emptied, which is what the
/// `DrainHeld` acknowledgement reports. Nothing is admitted: the prompt was
/// waiting behind a busy strand and is returned rather than started.
pub fn a_drain_returns_held_prompts_unsent_and_empties_the_queue_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let inbox = process.new_subject()
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(901, "main", "open"))
    as "the first prompt opens the parked run"

  // A follow-up arrives while the run is parked, so it is held rather than
  // admitted — this is the custody a drain must give back.
  let assert Ok(held_frame) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(
        id: 902,
        command: protocol.FollowUp(strand: "main", text: "held for the update"),
      )),
    )
    as "the follow-up is queued"
  assert outcome_status(held_frame) == "queued"

  // Drain. The call is synchronous: on return the returns have been written
  // to the sinks and the queue is empty.
  gateway.drain_held(harness.hub)

  // The submitter's own socket receives the custody return, naming the
  // strand, the held item, its order and its complete text.
  let returned =
    poll.until(within: 5000, every: 10, attempt: fn() {
      let assert Ok(frame) = process.receive(inbox, within: 200)
      let assert Ok(envelope) = protocol.decode_event(frame)
      case envelope.event {
        protocol.HeldInputReturned(..) -> poll.Done(envelope.event)
        _ -> poll.Retry
      }
    })
  let assert poll.Answered(event) = returned
  let assert protocol.HeldInputReturned(strand:, kind:, text:, ..) = event
  assert strand == "main"
  assert kind == "queue"
  assert text == "held for the update"

  // The same attachment remains useful for inspection, but no command that
  // could start work may cross the drain fence.
  let assert Ok(prompt_refusal) =
    gateway.connection_request(socket, prompt_frame(903, "main", "too late"))
    as "a post-drain prompt receives an in-band refusal"
  let assert Ok(prompt_event) = protocol.decode_event(prompt_refusal)
    as "the post-drain prompt reply decodes"
  let assert protocol.ErrorEvent(code: "draining", ..) = prompt_event.event
    as "a drain refuses a new prompt"
  let assert Ok(follow_up_refusal) =
    gateway.connection_request(
      socket,
      protocol.encode_command(protocol.CommandEnvelope(
        id: 904,
        command: protocol.FollowUp(strand: "main", text: "also too late"),
      )),
    )
    as "a post-drain follow-up receives an in-band refusal"
  let assert Ok(follow_up_event) = protocol.decode_event(follow_up_refusal)
    as "the post-drain follow-up reply decodes"
  let assert protocol.ErrorEvent(code: "draining", ..) = follow_up_event.event
    as "a drain refuses a new follow-up"

  // And the queue is empty: a queue read reports no held input, which is
  // the durable half of the acknowledgement.
  let reader =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  assert queued_rows(reader, 910) == [] as "a drained queue holds nothing"

  // Retire the parked run after the gateway has returned custody. Releasing
  // its provider cannot start a successor, because the held queue is gone.
  api.drain(harness.runtime, within_ms: 1000)
  release_gate(gate)
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(
          value: machine_strand.StrandState(current_operation: None, ..),
          ..,
        ))) -> poll.Done(Nil)
        Ok(_) | Error(_) -> poll.Retry
      }
    })
    as "the parked operation retires without a held successor"
  assert user_prompt_texts(harness) == ["open"]
    as "neither returned nor refused input reaches the transcript"
}

/// A transport acknowledgement cannot block the gateway it may be calling.
pub fn draining_waits_for_transport_flush_outside_the_gateway_test() {
  let harness = network_harness()
  let arrivals = process.new_subject()
  let principal = operator("flush-owner", "Owner")
  let assert Ok(digest) = access.credential_digest(string.repeat("a", 64))
    as "the fixture digest is valid"
  let assert Ok(_) =
    gateway.attach_authenticated_flushing(
      harness.hub,
      gateway.Binding(
        ids.session_id_to_string(api.session_id(harness.runtime)),
        "epoch",
        "incarnation",
        "flush-connection",
        principal,
        access.Owner,
        digest,
        None,
        gateway.SocketDoor,
      ),
      fn() { Ok(#(principal, access.Owner)) },
      fn(_) { Nil },
      fn() { Nil },
      fn() { Nil },
      fn(reply) { process.send(arrivals, reply) },
      process.self(),
    )
    as "the controlled transport attaches"
  let draining =
    weft.new([fn() { gateway.drain_held_within(harness.hub, 2000) |> Ok }])
    |> weft.deadline(3000)
    |> weft.start_detached
  let assert Ok(flushed) = process.receive(arrivals, 1000)
    as "the transport receives its ordered flush marker"

  assert gateway.attached(harness.hub) == 2
    as "the gateway answers while the transport acknowledgement is pending"
  let assert weft.NotYet = weft.pull(draining, within: 50)
    as "a queued marker alone cannot complete the drain"
  process.send(flushed, Nil)
  let assert weft.PulledOutcome(weft.Completed(0, Nil)) =
    weft.pull(draining, within: 1000)
    as "the transport acknowledgement releases the drain caller"
  let assert weft.AllDelivered = weft.pull(draining, within: 1000)
    as "the bounded drain task retires after its acknowledgement"
}

fn directory_harness(root: String) -> Harness {
  let harness = start_harness()
  let live = harness.runtime
  let admin =
    directories.admin(
      live.session,
      fn() { Ok(live) },
      root,
      policy.SandboxPolicy(..policy.workspace_default(root), protected: [
        root <> "/private",
      ]),
    )
  let name = addresses.new()
  let options =
    gateway.default_options("sess-01", live) |> gateway.with_directories(admin)
  let assert Ok(_) = gateway.start_host_fixture(options, name)
    as "the directory gateway must start"
  let hub = gateway.Gateway(name:)
  let inbox = process.new_subject()
  let assert Ok(connection) =
    gateway.attach(hub, fn(frame) { process.send(inbox, frame) })
    as "the operator must attach"
  Harness(..harness, hub:, connection:, inbox:)
}

pub fn add_directory_commits_read_only_then_upgrades_without_widening_neighbors_test() {
  let assert Ok(here) = simplifile.current_directory()
    as "the test workspace must be known"
  let root = here <> "/build/directory-config-test"
  let shared = root <> "/shared"
  let assert Ok(Nil) = simplifile.create_directory_all(shared)
    as "the granted directory must exist"
  let harness = directory_harness(root)
  subscribe(harness)
  let addition = fn(access) {
    json.Object([
      #(
        "add_directory",
        json.Object([
          #("path", json.String(shared)),
          #("access", json.String(access)),
        ]),
      ),
    ])
  }
  send(harness, 901, protocol.SetConfig(None, addition("read")))
  let first = next_reply(harness, 901, 20)
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(_)) = first.event
    as "the operator receives the committed directory snapshot"
  assert directories.read(harness.runtime.session)
    == Ok(directory_access.Access([shared], []))
  send(harness, 902, protocol.SetConfig(None, addition("write")))
  let _upgraded = next_reply(harness, 902, 20)
  assert directories.read(harness.runtime.session)
    == Ok(directory_access.Access([shared], [shared]))
  send(harness, 903, protocol.SetConfig(None, addition("read")))
  let _duplicate = next_reply(harness, 903, 20)
  assert directories.read(harness.runtime.session)
    == Ok(directory_access.Access([shared], [shared]))
  assert api.put_fact(harness.runtime, directories.key, json.Object([]))
    != Ok(Nil)
}

pub fn add_directory_refuses_protected_missing_and_strand_scoped_requests_test() {
  let assert Ok(here) = simplifile.current_directory()
    as "the test workspace must be known"
  let root = here <> "/build/directory-refusals-test"
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/private")
    as "the protected directory must exist"
  let harness = directory_harness(root)
  subscribe(harness)
  let addition = fn(path) {
    json.Object([
      #(
        "add_directory",
        json.Object([
          #("path", json.String(path)),
          #("access", json.String("write")),
        ]),
      ),
    ])
  }
  send(harness, 911, protocol.SetConfig(None, addition(root <> "/private")))
  let assert protocol.ErrorEvent(..) = next_reply(harness, 911, 20).event
    as "protected authority cannot be added"
  send(harness, 912, protocol.SetConfig(None, addition(root <> "/missing")))
  let assert protocol.ErrorEvent(..) = next_reply(harness, 912, 20).event
    as "nonexistent directories cannot be added"
  send(harness, 913, protocol.SetConfig(Some("main"), addition(root)))
  let assert protocol.ErrorEvent(..) = next_reply(harness, 913, 20).event
    as "directory authority belongs to the session, not a strand"
  assert directories.read(harness.runtime.session)
    == Ok(directory_access.none())
}

pub fn add_directory_allows_read_only_access_to_write_protected_directory_test() {
  let assert Ok(here) = simplifile.current_directory()
    as "the test workspace must be known"
  let root = here <> "/build/directory-protected-read-test"
  let protected = root <> "/private"
  let assert Ok(Nil) = simplifile.create_directory_all(protected)
    as "the protected directory must exist"
  let harness = directory_harness(root)
  subscribe(harness)
  let addition =
    json.Object([
      #(
        "add_directory",
        json.Object([
          #("path", json.String(protected)),
          #("access", json.String("read")),
        ]),
      ),
    ])
  send(harness, 921, protocol.SetConfig(None, addition))
  let assert protocol.SnapshotEvent(protocol.ConfigSnapshot(_)) =
    next_reply(harness, 921, 20).event
    as "write protection must not reject an operator's read-only addition"
  assert directories.read(harness.runtime.session)
    == Ok(directory_access.Access([protected], []))
}

pub fn session_approval_remembers_only_the_echoed_grants_test() {
  let harness = start_harness()
  subscribe(harness)
  let wanted = [policy.GrantNetwork(policy.NetworkFull), wall(60)]
  claim(
    harness,
    "remember",
    scope_on("main", op_id(601)),
    durable.Action("bash", "remember-action", "network request"),
    wanted,
  )
  let _displayed = next_escalation(harness)
  let seq = current_question_seq(harness, "remember")
  send(
    harness,
    931,
    protocol.ApproveForSession(
      "remember",
      [policy.GrantNetwork(policy.NetworkFull)],
      "remember-action",
      seq,
    ),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 931, 20).event
    as "the remembered approval is acknowledged after commit"
  assert record.status == "approved"
  assert permissions.read(harness.runtime.session)
    == Ok([policy.GrantNetwork(policy.NetworkFull)])
  assert api.put_fact(harness.runtime, permissions.key, json.Object([]))
    != Ok(Nil)
    as "the model cannot write standing authority"
}

pub fn session_approval_rejects_stale_or_unsupported_grants_without_persistence_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "remember-stale",
    scope_on("main", op_id(602)),
    durable.Action("bash", "remember-action", "network request"),
    [policy.GrantNetwork(policy.NetworkFull)],
  )
  let _displayed = next_escalation(harness)
  let seq = current_question_seq(harness, "remember-stale")
  send(
    harness,
    932,
    protocol.ApproveForSession(
      "remember-stale",
      [policy.GrantNetwork(policy.NetworkFull)],
      "other-action",
      seq,
    ),
  )
  let assert protocol.ErrorEvent(code: "stale_approval", ..) =
    next_reply(harness, 932, 20).event
    as "unseen replacement authority cannot be remembered"
  assert permissions.read(harness.runtime.session) == Ok([])
  claim(
    harness,
    "remember-limit",
    scope_on("main", op_id(603)),
    durable.Action("bash", "limit-action", "long command"),
    [wall(60)],
  )
  let _displayed = next_escalation(harness)
  send(
    harness,
    933,
    protocol.ApproveForSession(
      "remember-limit",
      [wall(60)],
      "limit-action",
      current_question_seq(harness, "remember-limit"),
    ),
  )
  let assert protocol.ErrorEvent(code: "bad_request", ..) =
    next_reply(harness, 933, 20).event
    as "resource limits cannot become session permissions"
  assert permissions.read(harness.runtime.session) == Ok([])
  assert stored(harness, "remember-limit").status == durable.Pending
}

pub fn once_approval_leaves_session_permissions_absent_test() {
  let harness = start_harness()
  subscribe(harness)
  claim(
    harness,
    "allow-once",
    scope_on("main", op_id(604)),
    durable.Action("bash", "once-action", "network request"),
    [policy.GrantNetwork(policy.NetworkFull)],
  )
  let _displayed = next_escalation(harness)
  send(
    harness,
    934,
    protocol.Approve(
      "allow-once",
      [policy.GrantNetwork(policy.NetworkFull)],
      "once-action",
      0,
    ),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 934, 20).event
    as "legacy once-only approval still succeeds"
  assert record.status == "approved"
  assert api.fact_cell(harness.runtime, permissions.key) == Ok(None)
}

// --- remembered permissions: provenance, listing and forgetting -------------
// (protocol-change/073)

// Remembers full network access as `alice` on the authenticated connection
// and answers the escalation's id, so a test starts from one remembered
// permission with real provenance.
fn remember_network_as(
  harness: Harness,
  handle: gateway.ConnectionHandle,
  id: String,
  op: Int,
  request: Int,
) -> Nil {
  claim(
    harness,
    id,
    scope_on("main", op_id(op)),
    durable.Action("bash", id <> "-action", "network request"),
    [policy.GrantNetwork(policy.NetworkFull)],
  )
  let _displayed = next_escalation(harness)
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      request,
      protocol.ApproveForSession(
        id,
        [policy.GrantNetwork(policy.NetworkFull)],
        id <> "-action",
        current_question_seq(harness, id),
      ),
    )),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, request, 20).event
    as "the remembered approval commits"
  assert record.status == "approved"
}

// The board a `permissions` read answers, decoded the way a client decodes it.
fn read_board(
  harness: Harness,
  handle: gateway.ConnectionHandle,
  request: Int,
) -> session_remembered.Board {
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      request,
      protocol.PermissionsGet,
    )),
  )
  let assert protocol.SnapshotEvent(protocol.PermissionsSnapshot(board:)) =
    next_reply(harness, request, 20).event
    as "the operator reads what the session remembers"
  let assert Ok(board) = session_remembered.decode(board)
    as "the daemon's board decodes with the client's decoder"
  board
}

// The daemon's owner on an authenticated attachment: the one principal that may
// remember permissions for the session (protocol-change/073). The page caps it
// to operator authority, as `ui_relay.capped` does.
fn authenticated_owner(harness: Harness, socket: process.Pid) {
  let #(handle, auth, closed) =
    attach_socket(
      harness.hub,
      harness.runtime,
      harness.inbox,
      access.Principal("alice", "Alice", access.OwnerPrincipal),
      access.Participant(access.Operator),
      socket,
    )
  gateway.connection_text(handle, subscribe_frame(harness.runtime, 700))
  let _snapshot = next_reply(harness, 700, 8)
  #(handle, auth, closed)
}

// A member who may allow once and deny may not remember anything for the
// session, nor see or forget what the owner remembered.
pub fn a_member_operator_may_not_remember_list_or_forget_test() {
  let harness = start_harness()
  let #(owner, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, owner, "owners", 620, 960)
  let #(member, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  claim(
    harness,
    "members",
    scope_on("main", op_id(621)),
    durable.Action("bash", "members-action", "network request"),
    [policy.GrantNetwork(policy.NetworkFull)],
  )
  let _displayed = next_escalation(harness)
  list.each(
    [
      #(
        961,
        protocol.ApproveForSession(
          "members",
          [policy.GrantNetwork(policy.NetworkFull)],
          "members-action",
          current_question_seq(harness, "members"),
        ),
      ),
      #(962, protocol.PermissionsGet),
      #(963, protocol.PermissionForget(protocol.ForgetAll, None)),
    ],
    fn(sent) {
      gateway.connection_text(
        member,
        protocol.encode_command(protocol.CommandEnvelope(sent.0, sent.1)),
      )
      let assert protocol.ErrorEvent(code: "forbidden", ..) =
        next_reply(harness, sent.0, 20).event
        as "a member is refused what only the owner may do"
    },
  )
  assert stored(harness, "members").status == durable.Pending
  assert permissions.read(harness.runtime.session)
    == Ok([policy.GrantNetwork(policy.NetworkFull)])
    as "the owner's grant is untouched"

  // Allow once is still a member's.
  gateway.connection_text(
    member,
    protocol.encode_command(protocol.CommandEnvelope(
      964,
      protocol.Approve(
        "members",
        [policy.GrantNetwork(policy.NetworkFull)],
        "members-action",
        current_question_seq(harness, "members"),
      ),
    )),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 964, 20).event
  assert record.status == "approved"
}

pub fn session_approval_records_the_principal_the_credential_and_the_time_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, handle, "provenance", 606, 940)
  let assert Ok(permissions.Listing(grants: [remembered], ..)) =
    permissions.listing(harness.runtime)
    as "one permission is remembered"
  assert remembered.grant == policy.GrantNetwork(policy.NetworkFull)
  let assert permissions.Approved(by:, via:, at_ms:) = remembered.provenance
    as "the approval is attributed"
  assert by == message.Origin("alice", "Alice")
  assert via == permissions.Device(string.repeat("a", 16))
  assert at_ms >= 1_756_000_000_000
  let board = read_board(harness, handle, 941)
  let assert [row] = board.grants
  assert row.kind == session_remembered.FullNetwork
  let assert session_remembered.Approved(principal:, name:, ..) = row.provenance
  assert principal == Some("alice")
  assert name == Some("Alice")
}

// A page opened by `loom ui` is admitted under the terminal's bearer and holds
// a browser sign-in of its own. A grant it makes is the sign-in's, not the
// terminal's: before the binding carried the sign-in, the list read "from a
// terminal" for every grant made in a browser, and the revoked-sign-in note,
// which only a login's fingerprint can raise, could never fire for one.
pub fn a_web_page_grant_records_its_browser_signin_test() {
  let harness = start_harness()
  let signin = string.repeat("b", 16)
  let #(handle, _, _) =
    attach_socket_from(
      harness.hub,
      harness.runtime,
      harness.inbox,
      access.Principal("alice", "Alice", access.OwnerPrincipal),
      access.Participant(access.Operator),
      process.self(),
      Some(signin),
      gateway.PageDoor,
    )
  gateway.connection_text(handle, subscribe_frame(harness.runtime, 700))
  let _snapshot = next_reply(harness, 700, 8)
  remember_network_as(harness, handle, "page-grant", 606, 940)
  let assert Ok(permissions.Listing(grants: [remembered], ..)) =
    permissions.listing(harness.runtime)
    as "one permission is remembered"
  let assert permissions.Approved(via:, ..) = remembered.provenance
    as "the approval is attributed"
  assert via == permissions.Login(signin)
  let board = read_board(harness, handle, 941)
  let assert [row] = board.grants
  let assert session_remembered.Approved(via:, ..) = row.provenance
  assert via == session_remembered.Login(signin)
  assert session_remembered.login(row.provenance) == Some(#("alice", signin))
}

pub fn a_fact_written_before_provenance_reads_as_unknown_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  let earlier =
    json.Object([
      #(
        "grants",
        json.Array([grants.encode(policy.GrantNetwork(policy.NetworkFull))]),
      ),
      #("origin", json.Null),
    ])
  let assert Ok(Nil) =
    api.put_reserved_fact(harness.runtime, permissions.key, earlier)
  let board = read_board(harness, handle, 942)
  let assert [row] = board.grants
  assert row.provenance == session_remembered.Unknown
  assert permissions.read(harness.runtime.session)
    == Ok([policy.GrantNetwork(policy.NetworkFull)])
    as "an unattributed permission is still honoured"
}

pub fn an_observer_may_neither_list_nor_forget_remembered_permissions_test() {
  let harness = start_harness()
  let #(operator, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, operator, "kept", 607, 943)
  let #(observer, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  gateway.connection_text(
    observer,
    protocol.encode_command(protocol.CommandEnvelope(
      944,
      protocol.PermissionsGet,
    )),
  )
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    next_reply(harness, 944, 20).event
    as "the list names principals and credentials, which an observer is not shown"
  gateway.connection_text(
    observer,
    protocol.encode_command(protocol.CommandEnvelope(
      945,
      protocol.PermissionForget(protocol.ForgetAll, None),
    )),
  )
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    next_reply(harness, 945, 20).event
    as "an observer cannot forget what an operator allowed"
  assert permissions.read(harness.runtime.session)
    == Ok([policy.GrantNetwork(policy.NetworkFull)])
}

pub fn forgetting_a_permission_removes_it_and_leaves_the_rest_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, handle, "network", 608, 946)
  let board = read_board(harness, handle, 947)
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      948,
      protocol.PermissionForget(
        protocol.ForgetGrant(policy.GrantNetwork(policy.NetworkFull)),
        board.seq,
      ),
    )),
  )
  let assert protocol.SnapshotEvent(protocol.PermissionsSnapshot(board: after)) =
    next_reply(harness, 948, 20).event
    as "a forget answers with what remains"
  let assert Ok(after) = session_remembered.decode(after)
  assert after.grants == []

  // The next request is not met by standing authority, so it asks again.
  assert permissions.read(harness.runtime.session) == Ok([])
  assert permissions.read_for(
      harness.runtime.session,
      "main",
      "bash",
      json.Object([]),
    )
    == Ok([])
}

pub fn a_forget_made_from_a_list_that_has_moved_writes_nothing_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, handle, "first", 609, 949)
  let seen = read_board(harness, handle, 950)

  // Another approval lands after the operator's list was drawn.
  claim(
    harness,
    "second",
    scope_on("main", op_id(610)),
    durable.Action("bash", "second-action", "read request"),
    [policy.GrantReadableRoot("/usr")],
  )
  let _displayed = next_escalation(harness)
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      951,
      protocol.ApproveForSession(
        "second",
        [policy.GrantReadableRoot("/usr")],
        "second-action",
        current_question_seq(harness, "second"),
      ),
    )),
  )
  let assert protocol.EscalationEvent(_) = next_reply(harness, 951, 20).event
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      952,
      protocol.PermissionForget(protocol.ForgetAll, seen.seq),
    )),
  )
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    next_reply(harness, 952, 20).event
    as "the list the operator saw is not the one in force"
  let assert Ok(kept) = permissions.read(harness.runtime.session)
  assert list.length(kept) == 2
    as "a permission the operator never saw is not forgotten"
}

pub fn forgetting_everything_also_forgets_exact_action_consents_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  remember_network_as(harness, handle, "everything", 611, 953)
  let arguments = json.Object([#("command", json.String("substrate watch"))])
  let digest = escalate.action_digest(arguments)
  claim(
    harness,
    "watch",
    scope_on("main", op_id(612)),
    durable.Action("bash", digest, "watch mail"),
    [wall(0)],
  )
  let _displayed = next_escalation(harness)
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      954,
      protocol.ApproveForSession(
        "watch",
        [wall(0)],
        digest,
        current_question_seq(harness, "watch"),
      ),
    )),
  )
  let assert protocol.EscalationEvent(_) = next_reply(harness, 954, 20).event
  let board = read_board(harness, handle, 955)
  assert list.length(board.grants) == 1
  let assert [consent] = board.actions
  assert consent.tool == Some("bash")
  assert consent.strand == Some("main")
  assert consent.preview == Some("watch mail")
    as "the listing says which command is remembered"
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      956,
      protocol.PermissionForget(protocol.ForgetAll, board.seq),
    )),
  )
  let assert protocol.SnapshotEvent(protocol.PermissionsSnapshot(board: after)) =
    next_reply(harness, 956, 20).event
  let assert Ok(after) = session_remembered.decode(after)
  assert after.grants == []
  assert after.actions == []
  assert permissions.read_for(
      harness.runtime.session,
      "main",
      "bash",
      arguments,
    )
    == Ok([])
    as "the same command is no longer met by its consent"
}

pub fn forgetting_names_only_what_the_listing_could_have_named_test() {
  let harness = start_harness()
  let #(handle, _, _) = authenticated_owner(harness, process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      957,
      protocol.PermissionForget(
        protocol.ForgetAction("../escalation/x"),
        Some(1),
      ),
    )),
  )
  let assert protocol.ErrorEvent(code: "bad_request", ..) =
    next_reply(harness, 957, 20).event
    as "a wire value cannot name another reserved cell"
}

pub fn remembered_watch_authority_matches_only_its_strand_tool_and_arguments_test() {
  let harness = start_harness()
  subscribe(harness)
  let arguments =
    json.Object([
      #("command", json.String("substrate watch --session-id own-session")),
      #("mode", json.String("background")),
      #("lifetime", json.String("session")),
    ])
  let digest = escalate.action_digest(arguments)
  claim(
    harness,
    "remember-watch",
    scope_on("main", op_id(605)),
    durable.Action("bash", digest, "watch mail"),
    [wall(0)],
  )
  let _displayed = next_escalation(harness)
  let seq = current_question_seq(harness, "remember-watch")
  send(
    harness,
    935,
    protocol.ApproveForSession("remember-watch", [wall(0)], digest, seq),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 935, 20).event
    as "approval and its exact action grant commit together"
  assert record.status == "approved"
  let opened = harness.runtime.session
  assert permissions.read(opened) == Ok([])
  assert permissions.read_for(opened, "main", "bash", arguments)
    == Ok([wall(0)])
  assert permissions.read_for(opened, "other", "bash", arguments) == Ok([])
  assert permissions.read_for(opened, "main", "code_mode", arguments) == Ok([])
  assert permissions.read_for(opened, "main", "bash", json.Object([])) == Ok([])
  assert api.put_fact(
      harness.runtime,
      permissions.action_prefix <> "forged",
      json.Object([]),
    )
    != Ok(Nil)
    as "model-authored facts cannot create reusable execution authority"
}

/// Repeated observers retain one preparation path per facade, not every
/// compatibility facade from every preceding wrapper.
pub fn provider_wrappers_have_linear_copy_cost_test() {
  let name = addresses.new()
  let events = process.new_subject()
  let marker = list.repeat("payload", 4096)
  let prepare = fn(_) {
    stream.PreparedStream(
      handle: stream.immediate(events:, cancel: fn() { Nil }),
      begin: fn() {
        assert list.length(marker) == 4096
      },
    )
  }
  let base =
    effects.PreparedProviderSurface(
      request: fn(spec) { prepare(spec) |> stream.start_prepared },
      prepare:,
      timeout_ms: 5000,
    )
  let once = gateway.tap_provider(base, to: name)
  let twice = gateway.tap_preview_provider(once, to: name)
  let thrice = gateway.tap_provider(twice, to: name)

  // Each new layer may add its own small routing environment. It must not
  // double the payload retained by every prior layer's compatibility facade.
  let first_growth = ffi_memory.flat_words(once) - ffi_memory.flat_words(base)
  let second_growth = ffi_memory.flat_words(twice) - ffi_memory.flat_words(once)
  let third_growth =
    ffi_memory.flat_words(thrice) - ffi_memory.flat_words(twice)
  assert first_growth < 1024
  assert second_growth < 1024
  assert third_growth < 1024
  assert ffi_memory.flat_words(thrice) >= ffi_memory.flat_words(base)
}

// --- the goal commands --------------------------------------------------------

// A scripted goal seam: the harness answers each command with the
// outcome the test wants, so the gateway's coverage is the command
// surface — the dispatch arms, the read-only table, the no-advisor gate
// and the committed-mutation reply — against a scripted door the way
// `advisor_pending`'s suite reads the guard cell.
type GoalScript {
  Accept
  Refuse(String)
}

type GoalMessage {
  GoalAsk(GoalCommand, Subject(Result(Nil, String)))
  GoalScriptGet(reply: Subject(GoalScript))
}

type GoalCommand {
  SetTheGoal(String, Int)
  CheckTheGoal
  ClearTheGoal
  PauseTheGoal
  ResumeTheGoal
}

fn scripted_goal(initial: GoalScript) -> goalcommand.Seam {
  let assert Ok(started) =
    actor.new(initial)
    |> actor.on_message(fn(script, message) {
      case message {
        GoalScriptGet(reply:) -> {
          process.send(reply, script)
          actor.continue(script)
        }

        GoalAsk(_command, reply) -> {
          case script {
            Accept -> process.send(reply, Ok(Nil))
            Refuse(reason) -> process.send(reply, Error(reason))
          }
          actor.continue(script)
        }
      }
    })
    |> actor.start
    as "the scripted goal seam must start"
  let name = started.data

  goalcommand.Seam(
    set: fn(_objective, _budget, _check) { ask_goal(name, SetTheGoal("", 0)) },
    set_check: fn(_command) { ask_goal(name, CheckTheGoal) },
    clear: fn() { ask_goal(name, ClearTheGoal) },
    pause: fn() { ask_goal(name, PauseTheGoal) },
    resume: fn() { ask_goal(name, ResumeTheGoal) },
  )
}

fn ask_goal(
  name: Subject(GoalMessage),
  command: GoalCommand,
) -> Result(Nil, String) {
  process.call(name, waiting: 5000, sending: fn(reply) {
    GoalAsk(command, reply)
  })
}

// A goal mutation answered `committed` reads back the fresh goal board
// in the same reply, the `cancel_schedule` precedent: one round trip
// renders the panel's new state rather than a second read.
pub fn a_committed_goal_command_answers_with_the_fresh_board_test() {
  let harness =
    start_harness_reserved_goal(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      Some(scripted_goal(Accept)),
    )
  subscribe(harness)
  send(
    harness,
    401,
    protocol.GoalSet(
      objective: "land the migration",
      token_budget: 400_000,
      check: None,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(401)
  let assert protocol.SnapshotEvent(protocol.GoalSnapshot(board)) =
    envelope.event
    as "a committed goal mutation answers with the goal board"
  let assert json.Object(fields) = board
  assert list.key_find(fields, "status") == Ok(json.String("none"))
    as "an empty session's fresh board carries no goal yet"

  // The read command observes without touching the seam.
  send(harness, 402, protocol.GoalGet)
  let observed = next(harness)
  assert observed.reply_to == Some(402)
  let assert protocol.SnapshotEvent(protocol.GoalSnapshot(_)) = observed.event
  Nil
}

// The actor's refusal is the operator's answer: a worded `bad_request`,
// because the budget bound and the complete-goal resume refusal are
// the actor's own words, and the gateway relays rather than rewrites.
pub fn a_refused_goal_command_answers_worded_test() {
  let harness =
    start_harness_reserved_goal(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      Some(
        scripted_goal(Refuse("a complete goal cannot be resumed; set a new one")),
      ),
    )
  subscribe(harness)
  send(harness, 403, protocol.GoalResume)
  let envelope = next(harness)
  assert envelope.reply_to == Some(403)
  let assert protocol.ErrorEvent(code:, message:, ..) = envelope.event
  assert code == "bad_request"
  assert message == "a complete goal cannot be resumed; set a new one"
  Nil
}

// No advisor routed is the goal gate itself: every mutation answers
// `code_unsupported`, worded, because no advisor means no reviewer and
// a goal without its judge is not a state the operator can steer.
pub fn goal_commands_without_an_advisor_are_unsupported_test() {
  let harness = start_harness()
  subscribe(harness)
  send(
    harness,
    404,
    protocol.GoalSet(
      objective: "land the migration",
      token_budget: 400_000,
      check: None,
    ),
  )
  expect_error(harness, 404, "code_unsupported")
  Nil
}

// The goal reads are read-only: an observer may ask for the board, and
// the drain gate holds only mutations.
pub fn an_observer_may_read_the_goal_but_not_mutate_it_test() {
  let harness =
    start_harness_reserved_goal(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      Some(scripted_goal(Accept)),
    )
  // An authenticated observer connection, the same fixture shape the
  // set_config observer test uses. The observer reads the board — the
  // `read_only` table admits `goal_get` — and is refused the mutation
  // by the observer gate before the seam is ever asked.
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(405, protocol.GoalGet)),
  )
  let assert protocol.SnapshotEvent(protocol.GoalSnapshot(_)) =
    next_reply(harness, 405, 8).event
    as "an observer may read the goal board"

  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      406,
      protocol.GoalSet(objective: "x", token_budget: 100, check: None),
    )),
  )
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    next_reply(harness, 406, 8).event
    as "observers cannot pin a goal"

  // The seam was never asked: the gate refused before dispatch.
  send(harness, 407, protocol.GoalGet)
  let _ = next(harness)
  Nil
}

// A harness that tells `reported` the text of the first main-strand prompt.
fn start_reporting_harness(reported: Subject(String)) -> Harness {
  start_harness_adjusted(
    None,
    None,
    None,
    None,
    SettlingProvider,
    None,
    None,
    gateway.with_first_prompt(_, fn(text) { process.send(reported, text) }),
  )
}

/// The first human prompt the main strand accepts is reported once, as the
/// person typed it, and no later prompt is reported again
/// (`protocol-change/067`). The subtitle is derived from the report by the
/// catalogue, so the hub neither trims nor shortens it.
pub fn the_first_accepted_main_prompt_is_reported_once_test() {
  let reported = process.new_subject()
  let harness = start_reporting_harness(reported)
  subscribe(harness)
  send(harness, 900, protocol.Prompt("main", "  first line\nsecond line"))
  let assert protocol.EntryEvent(_) = next_reply(harness, 900, 8).event
    as "the prompt is admitted"
  assert process.receive(reported, within: 2000)
    == Ok("  first line\nsecond line")
  send(harness, 901, protocol.Prompt("main", "a later prompt"))

  // The second prompt is admitted or queued behind the first run, and either
  // way it is nobody's subtitle.
  let _ = next_reply(harness, 901, 8)
  assert process.receive(reported, within: 300) == Error(Nil)
}

/// A message with no text block reports nothing and leaves the report waiting
/// for one that has text, so the subtitle is always words a person sent.
pub fn an_image_alone_is_not_reported_and_the_next_text_prompt_is_test() {
  let reported = process.new_subject()
  let harness = start_reporting_harness(reported)
  subscribe(harness)
  send(
    harness,
    910,
    protocol.PromptContent(strand: "main", content: [
      message.UserImage("iVBORw0KGgo=", "image/png"),
    ]),
  )
  let assert protocol.EntryEvent(_) = next_reply(harness, 910, 8).event
    as "the image is admitted"
  assert process.receive(reported, within: 200) == Error(Nil)
  // The image's run may still be going, in which case the text waits in the
  // hub's queue and is reported when it is submitted.
  send(harness, 912, protocol.Prompt("main", "the words"))
  assert process.receive(reported, within: 5000) == Ok("the words")
}

/// A steer is held by the hub and submitted when its strand is idle, which is
/// the other place a first prompt is accepted. It is reported from there.
pub fn a_first_prompt_that_arrives_as_a_steer_is_reported_when_admitted_test() {
  let reported = process.new_subject()
  let harness = start_reporting_harness(reported)
  subscribe(harness)
  send(harness, 920, protocol.Steer("main", "steer first"))
  assert process.receive(reported, within: 5000) == Ok("steer first")
}

/// A held first prompt that is a skill invocation seeds the subtitle with what
/// the person typed, not with the skill body the hub expanded it into. A steer
/// is always held and submitted from the drain, so it exercises the held path.
pub fn a_held_skill_invocation_is_reported_as_typed_test() {
  let root = "build/gateway-skill-" <> int.to_string(int.random(1_000_000_000))
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/sample")
  let assert Ok(Nil) =
    simplifile.write(
      root <> "/sample/SKILL.md",
      "---\nname: sample\ndescription: d\n---\nSKILL BODY for $ARGUMENTS.\n",
    )
  let catalogue = skill.discover([root])
  let reported = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      fn(options) {
        options
        |> gateway.with_skills(catalogue)
        |> gateway.with_first_prompt(fn(text) { process.send(reported, text) })
      },
    )
  subscribe(harness)
  send(harness, 930, protocol.Steer("main", "/sample the queue"))
  assert process.receive(reported, within: 5000) == Ok("/sample the queue")
  let assert Ok(Nil) = simplifile.delete(root)
}

// Writes one message that follows `parent` on its strand and answers its
// identity, so two strands can take turns in the sequence.
fn write_after(
  harness: Harness,
  seed: Int,
  parent: Option(ids.EntryId),
  text: String,
) -> ids.EntryId {
  let #(id, _) =
    ids.mint_entry(ids.generator(clock.fixed(1_700_000_000_001), seed))
  let row =
    core_entry.MessageEntry(
      id:,
      parent:,
      seq: 0,
      ts: 0,
      message: message.UserMessage(
        content: [message.UserText(text:, text_signature: None)],
        timestamp: 0,
        origin: None,
      ),
      terminate: False,
    )
  let assert Ok(_) =
    writer.commit(harness.runtime.tree.writer, tx.Tx([tx.InsertEntry(row)], []))
    as "the fixture entry is written"
  id
}

// The identities of the records one lineage transfer carries, in the order it
// sends them, once the transfer has been read to its end.
fn lineage_records(
  socket: gateway.ConnectionHandle,
  id: Int,
  from: ids.EntryId,
) -> List(String) {
  let assert protocol.SnapshotBegin(header) =
    queued_request(
      socket,
      id,
      protocol.HistoryLineage(ids.entry_id_to_string(from)),
    )
    as "a lineage read opens a transfer for an observer"
  assert queue_field(header, "window") == json.String("lineage")
  let assert json.String(snapshot_id) = queue_field(header, "snapshot_id")
    as "the transfer names itself"
  lineage_drained(socket, snapshot_id, 0, id * 1000, [])
}

fn lineage_drained(
  socket: gateway.ConnectionHandle,
  snapshot_id: String,
  index: Int,
  request: Int,
  found: List(String),
) -> List(String) {
  assert index < 200 as "the bounded fixture transfer must terminate"
  case
    queued_request(socket, request, protocol.SnapshotNext(snapshot_id, index))
  {
    protocol.SnapshotEnd(_) -> list.reverse(found)
    protocol.SnapshotChunk(body) -> {
      let found = case
        queue_field(body, "kind"),
        queue_field(body, "offset"),
        queue_field(body, "record_id")
      {
        json.String("entry"), json.Int(0), json.String(record) -> [
          record,
          ..found
        ]
        _, _, _ -> found
      }
      lineage_drained(socket, snapshot_id, index + 1, request + 1, found)
    }
    _ -> panic as "every credited continuation yields a fragment or its end"
  }
}

/// A strand's lineage is read with nothing another strand wrote between its
/// records, an observer may read it, and a request that names no entry is a
/// bad request rather than a read.
pub fn a_lineage_read_answers_an_observer_with_one_strands_records_test() {
  let harness = network_harness()
  let socket =
    queued_socket(
      harness,
      operator("bob", "Bob"),
      access.Participant(access.Observer),
    )
  let a1 = write_after(harness, 1, None, "a1")
  let b1 = write_after(harness, 2, None, "b1")
  let a2 = write_after(harness, 3, Some(a1), "a2")
  let b2 = write_after(harness, 4, Some(b1), "b2")
  let a3 = write_after(harness, 5, Some(a2), "a3")
  let named = list.map([a1, a2, a3], ids.entry_id_to_string)
  assert lineage_records(socket, 10, a3) == named
  assert lineage_records(socket, 11, b2)
    == list.map([b1, b2], ids.entry_id_to_string)

  // The page begins at the entry it is given, so a client pages by naming the
  // parent of the oldest record it holds, and an entry in the middle of a chain
  // reads only what lies below it.
  assert lineage_records(socket, 12, a2)
    == list.map([a1, a2], ids.entry_id_to_string)
  let assert protocol.ErrorEvent(code: "bad_request", ..) =
    queued_request(socket, 13, protocol.HistoryLineage("not an entry"))
    as "an identity that parses to no entry is refused"
}

// --- the model profile (protocol-change/082) --------------------------------

type Desked {
  Saved(profile: Option(String))
  Restarted
}

// Three entries, so a test can have a strand on a head that moves, a strand on
// a head that does not, and a strand on an entry that heads nothing.
fn profile_catalog(main_head: String) -> catalog.Catalog {
  let base = test_catalog()
  let assert [acme, fallback] = base.models
    as "the base catalogue has two entries"
  catalog.Catalog(
    ..base,
    models: [
      acme,
      fallback,
      catalog.CatalogModel(..fallback, name: "third", model_id: "th-3"),
    ],
    roles: [#(model.Main, [main_head])],
  )
}

// A hub whose session runs under `current`, with a scripted desk: `loading`
// answers every `load`, and each `save` and `restart` is reported on the
// returned subject, so a test sees exactly which side effects happened.
fn profile_harness(
  current: Option(String),
  loading: fn(Option(String)) -> Result(catalog.Catalog, String),
  saving: Result(Nil, String),
  provider: Provider,
) -> #(Harness, Subject(Desked)) {
  let reported = process.new_subject()
  let desk =
    profile_switch.Desk(
      current:,
      names: fn() { Ok(["fast", "slow"]) },
      load: loading,
      save: fn(profile) {
        process.send(reported, Saved(profile))
        saving
      },
      restart: fn() { process.send(reported, Restarted) },
      watch: None,
    )
  let harness =
    start_harness_adjusted(
      Some(profile_catalog("acme")),
      Some(tool_registry.built_in(None, None, None, None, None)),
      None,
      None,
      provider,
      None,
      None,
      gateway.with_profile_desk(_, desk),
    )
  #(harness, reported)
}

fn entering_fallback(
  _profile: Option(String),
) -> Result(catalog.Catalog, String) {
  Ok(profile_catalog("fallback"))
}

fn profile_snapshot(
  harness: Harness,
  id: Int,
) -> #(Option(String), List(String), Option(Int)) {
  let envelope = next_reply(harness, id, 8)
  let assert protocol.SnapshotEvent(protocol.ProfileSnapshot(
    current:,
    available:,
    switched:,
  )) = envelope.event
    as "a profile snapshot was expected"
  #(current, available, switched)
}

fn model_of(harness: Harness, id: Int, strand: String) -> json.JsonValue {
  let assert Ok(name) =
    field_of(effective_config(harness, id, strand), "model_name")
    as "the strand's model is a catalogue entry"
  name
}

pub fn profile_commands_need_a_daemon_behind_the_session_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 2, protocol.ProfileGet)
  expect_error(harness, 2, "unsupported")
  send(harness, 3, protocol.ProfileSet(profile: Some("fast")))
  expect_error(harness, 3, "unsupported")
}

pub fn profile_get_names_the_current_profile_and_the_defined_ones_test() {
  let #(harness, reported) =
    profile_harness(Some("slow"), entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  send(harness, 2, protocol.ProfileGet)
  assert profile_snapshot(harness, 2) == #(Some("slow"), ["fast", "slow"], None)
  assert process.receive(reported, within: 50) == Error(Nil)
    as "a read saves nothing and restarts nothing"
}

pub fn profile_set_saves_moves_a_following_strand_and_restarts_test() {
  let #(harness, reported) =
    profile_harness(None, entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  assert model_of(harness, 2, "main") == json.String("acme")
  send(harness, 3, protocol.ProfileSet(profile: Some("fast")))

  // The reply says what was saved and how many strands moved, and it is
  // sent before the restart starts, so the operator reads it before the
  // connection closes.
  assert profile_snapshot(harness, 3)
    == #(Some("fast"), ["fast", "slow"], Some(1))
  assert process.receive(reported, within: 1000) == Ok(Saved(Some("fast")))
  assert process.receive(reported, within: 1000) == Ok(Restarted)

  // The strand that held the old profile's main head now holds the new
  // one, and a later read reports the saved profile.
  assert model_of(harness, 4, "main") == json.String("fallback")
  send(harness, 5, protocol.ProfileGet)
  assert profile_snapshot(harness, 5) == #(Some("fast"), ["fast", "slow"], None)
}

pub fn a_strand_cannot_be_named_for_a_parent_reference_test() {
  let #(harness, _reported) =
    profile_harness(None, entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)

  // `^` marks the reference to a parent on another orchestrator
  // (protocol-change/084), so a human's create and fork are refused it the same
  // way, and neither seeds a strand.
  send(harness, 2, protocol.CreateStrand(name: Some("^main")))
  let envelope = next_reply(harness, 2, 8)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
    as "a reserved name is a bad request"
  assert message
    == "the strand name ^main is reserved; choose a name that does not begin with ^"
  send(harness, 3, protocol.CreateStrand(name: Some("side")))
  let created = next_reply(harness, 3, 8)
  let assert protocol.SnapshotEvent(protocol.StrandsSnapshot(strands:)) =
    created.event
    as "an ordinary name still creates a strand"
  assert list.any(strands, fn(strand) { strand.id == "side" })
  assert !list.any(strands, fn(strand) { strand.id == "^main" })
}

pub fn profile_set_keeps_a_strand_chosen_with_model_test() {
  let #(harness, reported) =
    profile_harness(None, entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  send(harness, 2, protocol.CreateStrand(name: Some("side")))
  let _created = next_reply(harness, 2, 8)

  // `third` heads no role, so a strand on it was put there by hand.
  send(
    harness,
    3,
    protocol.SetConfig(
      strand: Some("side"),
      config: json.Object([#("model_name", json.String("third"))]),
    ),
  )
  let _switched = next_reply(harness, 3, 8)
  send(harness, 4, protocol.ProfileSet(profile: Some("fast")))
  assert profile_snapshot(harness, 4)
    == #(Some("fast"), ["fast", "slow"], Some(1))
  assert process.receive(reported, within: 1000) == Ok(Saved(Some("fast")))
  assert model_of(harness, 5, "main") == json.String("fallback")
  assert model_of(harness, 6, "side") == json.String("third")
    as "an explicit /model choice keeps winning over the profile"
}

pub fn profile_set_default_clears_the_profile_test() {
  let #(harness, reported) =
    profile_harness(Some("fast"), entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  send(harness, 2, protocol.ProfileSet(profile: None))
  assert profile_snapshot(harness, 2) == #(None, ["fast", "slow"], Some(1))
  assert process.receive(reported, within: 1000) == Ok(Saved(None))
  assert process.receive(reported, within: 1000) == Ok(Restarted)
}

pub fn profile_set_to_the_current_profile_changes_nothing_test() {
  let #(harness, reported) =
    profile_harness(Some("fast"), entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  send(harness, 2, protocol.ProfileSet(profile: Some("fast")))
  assert profile_snapshot(harness, 2) == #(Some("fast"), ["fast", "slow"], None)
    as "the answer is the listing, with no strand moved"
  assert process.receive(reported, within: 50) == Error(Nil)
  assert model_of(harness, 3, "main") == json.String("acme")
}

pub fn profile_set_unknown_name_is_refused_and_changes_nothing_test() {
  let refusing = fn(_profile) {
    Error("unknown profile \"nope\"; the configuration defines: fast, slow")
  }
  let #(harness, reported) =
    profile_harness(None, refusing, Ok(Nil), SettlingProvider)
  subscribe(harness)
  send(harness, 2, protocol.ProfileSet(profile: Some("nope")))
  let envelope = next_reply(harness, 2, 8)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
    as "an unknown name is a bad request"
  assert message
    == "unknown profile \"nope\"; the configuration defines: fast, slow"
  assert process.receive(reported, within: 50) == Error(Nil)
    as "nothing was saved and nothing restarts"
  assert model_of(harness, 3, "main") == json.String("acme")
}

pub fn profile_set_that_cannot_be_saved_moves_nothing_test() {
  let #(harness, reported) =
    profile_harness(
      None,
      entering_fallback,
      Error("the session catalogue refused the write"),
      SettlingProvider,
    )
  subscribe(harness)
  send(harness, 2, protocol.ProfileSet(profile: Some("fast")))
  expect_error(harness, 2, "internal")
  assert process.receive(reported, within: 1000) == Ok(Saved(Some("fast")))
  assert process.receive(reported, within: 50) == Error(Nil)
    as "a refused save does not restart the session"
  assert model_of(harness, 3, "main") == json.String("acme")
    as "the strands moved only after the save succeeded"
}

pub fn profile_set_is_refused_while_a_strand_runs_test() {
  let gate = start_gate()
  let #(harness, reported) =
    profile_harness(
      None,
      entering_fallback,
      Ok(Nil),
      ScriptedProvider(parked_provider(gate)),
    )
  subscribe(harness)
  send(harness, 2, protocol.Prompt(strand: "main", text: "work"))
  let _admitted = next_reply(harness, 2, 8)
  send(harness, 3, protocol.ProfileSet(profile: Some("fast")))
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    next_reply(harness, 3, 20).event
    as "a running strand refuses the switch"
  assert process.receive(reported, within: 50) == Error(Nil)
    as "a request in flight is not interrupted by a switch"
}

// A configuration that changed under an idle session reopens it at once, and a
// second notice before the reopen has stopped the hub starts nothing more.
pub fn a_changed_configuration_reopens_an_idle_session_test() {
  let #(harness, reported) =
    profile_harness(None, entering_fallback, Ok(Nil), SettlingProvider)
  subscribe(harness)
  gateway.configuration_changed(harness.hub.name)
  assert process.receive(reported, within: 2000) == Ok(Restarted)
  gateway.configuration_changed(harness.hub.name)
  assert process.receive(reported, within: 100) == Error(Nil)
    as "a reopen already begun is not begun twice"
}

// A running strand defers the reopen until the pull that sees its run end: the
// reload never interrupts a request in flight.
pub fn a_changed_configuration_waits_for_the_running_strand_test() {
  let gate = start_gate()
  let #(harness, reported) =
    profile_harness(
      None,
      entering_fallback,
      Ok(Nil),
      ScriptedProvider(parked_provider(gate)),
    )
  subscribe(harness)
  send(harness, 2, protocol.Prompt(strand: "main", text: "work"))
  let _admitted = next_reply(harness, 2, 8)
  gateway.configuration_changed(harness.hub.name)
  assert process.receive(reported, within: 200) == Error(Nil)
    as "a run in flight holds the reopen"
  release_gate(gate)
  assert process.receive(reported, within: 5000) == Ok(Restarted)
    as "the run's end pays the reload it owed"
}

pub fn a_member_may_not_switch_the_profile_test() {
  let #(harness, reported) =
    profile_harness(None, entering_fallback, Ok(Nil), SettlingProvider)
  let #(member, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  gateway.connection_text(
    member,
    protocol.encode_command(protocol.CommandEnvelope(
      990,
      protocol.ProfileSet(profile: Some("fast")),
    )),
  )
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    next_reply(harness, 990, 20).event
    as "only the owner switches the profile"
  assert process.receive(reported, within: 50) == Error(Nil)
}

/// Withdrawal respects author, revision, identity and the drain boundary.
///
/// ## Examples
///
/// `scripts/test.sh client --match queued_input_remove` runs this regression.
pub fn queued_input_remove_authority_revision_and_drain_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let bob =
    queued_socket(
      harness,
      access.Principal("owner", "Owner", access.OwnerPrincipal),
      access.Owner,
    )
  let observer =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Observer),
    )
  let _ = queued_request(alice, 1200, protocol.Prompt("main", "open"))
  assert_queue_outcome(queued_request(
    alice,
    1201,
    protocol.FollowUp("main", "duplicate"),
  ))
  assert_queue_outcome(queued_request(
    alice,
    1202,
    protocol.FollowUp("main", "duplicate"),
  ))
  let assert [first, second] = queued_rows(alice, 1210)
    as "duplicate text has distinct identities"
  let id = queued_id(first)

  // Neither owner override nor matching identity with observer authority may withdraw it.
  list.each([bob, observer], fn(socket) {
    let assert protocol.ErrorEvent(code: "forbidden", ..) =
      queued_request(socket, 1211, protocol.RemoveQueuedInput("main", id, 0))
      as "withdrawal belongs to the mutable author"
  })
  assert_queue_outcome(queued_edit(alice, 1212, id, 0, "edited"))
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_request(alice, 1213, protocol.RemoveQueuedInput("main", id, 0))
    as "a stale button cannot remove an updated revision"
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_request(alice, 1214, protocol.RemoveQueuedInput("other", id, 1))
    as "the strand is part of the target"
  let assert protocol.MutationOutcome(removed) =
    queued_request(alice, 1215, protocol.RemoveQueuedInput("main", id, 1))
    as "one exact revision is withdrawn"
  assert queue_field(removed, "status") == json.String("removed")
  let assert [remaining] = queued_rows(alice, 1216)
    as "the equal-text neighbor remains"
  assert queued_id(remaining) == queued_id(second)
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_request(alice, 1217, protocol.RemoveQueuedInput("main", id, 1))
    as "repeated removal is a conflict"
  release_gate(gate)
  let assert poll.Answered(Nil) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case user_prompt_texts(harness) == ["open", "duplicate"] {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "only the remaining message reaches the runtime"
  let assert protocol.ErrorEvent(code: "conflict", ..) =
    queued_request(
      alice,
      1218,
      protocol.RemoveQueuedInput("main", queued_id(second), 0),
    )
    as "removal cannot reach an admitted message"
}

pub fn authenticated_observer_cannot_ask_or_read_private_side_queries_test() {
  let harness = start_harness()
  let #(handle, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  list.each(
    [btw.Ask("Question"), btw.Read, btw.Refresh, btw.Clear, btw.Cancel],
    fn(action) {
      gateway.connection_text(
        handle,
        protocol.encode_command(protocol.CommandEnvelope(
          801,
          protocol.Btw("main", action),
        )),
      )
      let assert protocol.ErrorEvent(code: "forbidden", ..) =
        next_reply(harness, 801, 8).event
        as "observers cannot use side inference or read side history"
    },
  )
}

// --- proposed rules (protocol-change/086) ----------------------------------

fn a_proposal(id: String, state: proposals.State) -> proposals.Proposal {
  proposals.Proposal(
    id:,
    kind: proposals.Rule,
    target: proposals.rules_file,
    base_digest: "cbf29ce484222325-0",
    old: "",
    new: "Run make check before pushing.",
    rationale: "it failed twice",
    source: proposals.Source(session: "sess-01", entry: None),
    created_ms: 1_790_000_000_000,
    state:,
  )
}

// A queue scripted by id, so each refusal the gateway maps can be asked for
// by name. The behaviour of the real queue is `proposals_test`'s.
fn scripted_proposals() -> proposals.Admin {
  proposals.Admin(
    list: fn() {
      Ok(proposals.Listing(
        proposals: [a_proposal("prop-0000000001", proposals.Pending)],
        pending: 1,
      ))
    },
    decide: fn(id, _decision) {
      case id {
        "prop-0000000001" -> Ok(a_proposal(id, proposals.Approved))
        "prop-0000000002" ->
          Error(proposals.AlreadyDecided(state: proposals.Rejected))
        "prop-0000000003" -> Error(proposals.Busy(owner: "loom-remember"))
        "prop-0000000004" -> Error(proposals.CannotApply("the rules are full"))
        _ -> Error(proposals.NoSuchProposal)
      }
    },
    channel: bus.unidentified_key(name: "proposals:scripted"),
  )
}

fn start_harness_with_proposals() -> Harness {
  start_harness_adjusted(
    None,
    None,
    None,
    None,
    SettlingProvider,
    None,
    None,
    gateway.with_proposals(_, scripted_proposals()),
  )
}

fn proposals_board(harness: Harness, id: Int) -> json.JsonValue {
  let envelope = next(harness)
  assert envelope.reply_to == Some(id)
  let assert protocol.SnapshotEvent(protocol.ProposalsSnapshot(board:)) =
    envelope.event
    as "a proposals snapshot was expected"
  board
}

pub fn proposals_get_answers_the_queue_board_test() {
  let harness = start_harness_with_proposals()
  subscribe(harness)
  send(harness, 60, protocol.ProposalsGet)
  let assert json.Object(fields) = proposals_board(harness, 60)
  assert list.key_find(fields, "pending") == Ok(json.Int(1))
  assert list.key_find(fields, "limit") == Ok(json.Int(64))
  let assert Ok(json.Array([row])) = list.key_find(fields, "proposals")
  assert proposals.decode(row)
    == Ok(a_proposal("prop-0000000001", proposals.Pending))
}

pub fn a_decision_is_answered_with_the_queue_that_remains_test() {
  let harness = start_harness_with_proposals()
  subscribe(harness)
  send(
    harness,
    61,
    protocol.ProposalDecide(
      id: "prop-0000000001",
      decision: protocol.ProposalApprove,
    ),
  )
  let assert json.Object(fields) = proposals_board(harness, 61)
  assert list.key_find(fields, "limit") == Ok(json.Int(64))
}

pub fn a_decision_the_queue_refuses_maps_to_its_wire_code_test() {
  let harness = start_harness_with_proposals()
  subscribe(harness)
  list.each(
    [
      #("prop-0000000002", protocol.code_conflict),
      #("prop-0000000003", protocol.code_conflict),
      #("prop-0000000004", protocol.code_internal),
      #("prop-0000000005", protocol.code_bad_request),
    ],
    fn(case_) {
      send(
        harness,
        62,
        protocol.ProposalDecide(id: case_.0, decision: protocol.ProposalReject),
      )
      expect_error(harness, 62, case_.1)
    },
  )
}

pub fn a_host_with_no_queue_answers_unsupported_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 63, protocol.ProposalsGet)
  expect_error(harness, 63, protocol.code_unsupported)
  send(
    harness,
    64,
    protocol.ProposalDecide(
      id: "prop-0000000001",
      decision: protocol.ProposalApprove,
    ),
  )
  expect_error(harness, 64, protocol.code_unsupported)
}

// Reading and deciding are the owner's: a member operator may allow once and
// deny, but the proposals are model text a person is about to turn into a
// rule for later sessions, and an observer may not touch them at all.
pub fn only_the_owner_may_read_or_decide_proposals_test() {
  let harness = start_harness_with_proposals()
  let #(member, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  let #(observer, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  list.each([member, observer], fn(handle) {
    list.each(
      [
        #(970, protocol.ProposalsGet),
        #(
          971,
          protocol.ProposalDecide(
            id: "prop-0000000001",
            decision: protocol.ProposalApprove,
          ),
        ),
      ],
      fn(sent) {
        gateway.connection_text(
          handle,
          protocol.encode_command(protocol.CommandEnvelope(sent.0, sent.1)),
        )
        let assert protocol.ErrorEvent(code: "forbidden", ..) =
          next_reply(harness, sent.0, 20).event
          as "only the owner reviews proposals"
      },
    )
  })
  let #(owner, _, _) = authenticated_owner(harness, process.self())
  gateway.connection_text(
    owner,
    protocol.encode_command(protocol.CommandEnvelope(972, protocol.ProposalsGet)),
  )
  let assert protocol.SnapshotEvent(protocol.ProposalsSnapshot(..)) =
    next_reply(harness, 972, 20).event
    as "the owner reads the queue"
}

// --- the memory overview (protocol-change/087) -----------------------------

// A scripted overview, so the gateway's mapping is what is tested. What the
// overview reads from disk is `memory_overview_test`'s.
fn scripted_overview() -> memory_overview.Admin {
  memory_overview.Admin(read: fn() {
    memory_overview.Overview(
      inject: memory_config.InjectsNotes,
      receives: [
        memory_overview.Receives(
          file: "loom-rules.md",
          bytes: 12,
          reach: memory_overview.Injected,
        ),
      ],
      notes: memory_overview.Listed(
        rows: [
          memory_overview.Note(
            kind: "fact",
            date: "2026-10-11",
            title: "Tabs",
            description: "Use tabs",
            typing: memory_overview.Typed,
          ),
        ],
        total: 1,
      ),
      rules: memory_overview.Unavailable(reason: "the rules file is unreadable"),
      waiting: memory_overview.Waiting(count: 3),
    )
  })
}

fn start_harness_with_memory_overview() -> Harness {
  start_harness_adjusted(
    None,
    None,
    None,
    None,
    SettlingProvider,
    None,
    None,
    gateway.with_memory_overview(_, scripted_overview()),
  )
}

pub fn memory_get_answers_the_overview_board_test() {
  let harness = start_harness_with_memory_overview()
  subscribe(harness)
  send(harness, 80, protocol.MemoryGet)
  let envelope = next(harness)
  assert envelope.reply_to == Some(80)
  let assert protocol.SnapshotEvent(protocol.MemorySnapshot(board:)) =
    envelope.event
    as "a memory snapshot was expected"
  assert board == memory_overview.board(scripted_overview().read())
  let assert json.Object(fields) = board
  let assert Ok(json.Object(rules)) = list.key_find(fields, "rules")
  assert list.key_find(rules, "state") == Ok(json.String("unavailable"))
}

pub fn a_host_with_no_overview_answers_unsupported_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 81, protocol.MemoryGet)
  expect_error(harness, 81, protocol.code_unsupported)
}

// The overview lists model-written notes and the standing rules, so it is the
// owner's: a member operator and an observer are both refused.
pub fn only_the_owner_may_read_the_memory_overview_test() {
  let harness = start_harness_with_memory_overview()
  let #(member, _, _) =
    authenticated(harness, access.Participant(access.Operator), process.self())
  let #(observer, _, _) =
    authenticated(harness, access.Participant(access.Observer), process.self())
  list.each([member, observer], fn(handle) {
    gateway.connection_text(
      handle,
      protocol.encode_command(protocol.CommandEnvelope(980, protocol.MemoryGet)),
    )
    let assert protocol.ErrorEvent(code: "forbidden", ..) =
      next_reply(harness, 980, 20).event
      as "only the owner reads the memory overview"
  })
  let #(owner, _, _) = authenticated_owner(harness, process.self())
  gateway.connection_text(
    owner,
    protocol.encode_command(protocol.CommandEnvelope(981, protocol.MemoryGet)),
  )
  let assert protocol.SnapshotEvent(protocol.MemorySnapshot(..)) =
    next_reply(harness, 981, 20).event
    as "the owner reads the overview"
}

fn proposals_fixture_id() -> ids.SessionId {
  let #(id, _) =
    ids.mint_session(ids.generator(clock.fixed(at: 1_700_000_000_000), 4213))
  id
}

/// A change to the queue published on the session's `Outputs` topic reaches a
/// subscribed network peer as a pushed `proposals_changed` frame with an empty
/// body, no `reply_to` and no `seq`. Nothing follows it: the push is an
/// invalidation and the peer reads the queue again.
pub fn a_network_hub_pushes_proposals_changed_from_the_bus_test() {
  let events_bus = bus.start()
  let harness =
    start_harness_reserved(
      None,
      None,
      None,
      Some(proposals_fixture_id()),
      SettlingProvider,
      Some(events_bus),
    )
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  bus.publish(
    events_bus,
    session: bus.key(of: api.session_id(harness.runtime)),
    event: bus.ProposalsChanged,
  )
  let envelope = next_on(inbox)
  assert envelope.reply_to == None
  assert envelope.seq == None
  assert envelope.event == protocol.ProposalsChanged
  assert process.receive(inbox, within: 100) == Error(Nil)
}

// --- a child's request on another orchestrator (protocol-change/089) -----------

const remote_child_name = "sub:^main/run-tests-0123456789abcdef"

fn remote_wanted() -> List(Grant) {
  [policy.GrantWritableRoot("/shared/out"), policy.GrantEnv("AWS_SECRET")]
}

fn remote_admitted() -> List(Grant) {
  [policy.GrantWritableRoot("/shared/out")]
}

// A hub whose session holds the stub of one child on `box`, and whose reach plays
// the box. The request is filed the way the parent's Agency files what the box
// sends, at the box's `seq` 9.
fn remote_harness() -> #(Harness, fake_orchestrators.Box) {
  let box = fake_orchestrators.start("box", fake_orchestrators.Up)
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      fn(options) {
        gateway.with_remote_reach(
          options,
          fake_orchestrators.reach(
            ids.session_id_to_string(api.session_id(options.runtime)),
            [box],
            fn() { True },
          ),
        )
      },
    )
  let stub =
    remote_child.Stub(
      orchestrator: "box",
      strand: "main",
      site: remote_spawn.CallSite(
        operation: op_id(5),
        step_id: "step-1",
        source_index: 0,
        minter: agent.ToolCall,
      ),
      depth: 0,
      parent_tools: [],
      request: remote_spawn.Request(
        purpose: "run it",
        brief: "run it",
        model: None,
        tools: None,
        within_ms: None,
        result_schema: None,
        detach: remote_spawn.Attached,
        state: None,
      ),
      name: remote_child_name,
      glance: None,
      glance_seen_ms: 0,
      owed: 0,
      seeded: None,
      state: remote_child.Requested,
    )
  let assert Ok(remote_child.Fresh) =
    remote_child.admit(harness.runtime, remote_child.stub_key("d1"), stub)
  let assert Ok(Nil) =
    remote_escalation_store.keep(harness.runtime, "box", a_remote_record(9))
  #(harness, box)
}

fn a_remote_record(seq: Int) -> protocol.EscalationRecord {
  protocol.EscalationRecord(
    escalation_id: "policy-ab",
    op: ids.op_id_to_string(op_id(7)),
    strand: remote_child_name,
    status: "pending",
    tool: "bash",
    action: "d1",
    preview: "make",
    asked: 1,
    denial: Some(protocol.Denial(
      reason: "tool requirements exceed the session policy",
      source: "policy",
      enforcement: None,
      wanted: remote_wanted(),
    )),
    seq:,
    origin: None,
    placement: None,
    admitted: Some(remote_admitted()),
  )
}

fn remote_approval(
  grants: List(Grant),
  action: String,
  seq: Int,
) -> protocol.Command {
  protocol.Approve(
    escalation_id: "box/policy-ab",
    grants:,
    action:,
    expected_seq: seq,
  )
}

pub fn a_snapshot_carries_a_remote_request_under_its_placement_test() {
  let #(harness, _box) = remote_harness()
  send(harness, 1, protocol.Subscribe(session: "sess-01", from_seq: None))
  let assert protocol.SnapshotEvent(protocol.FullSnapshot(escalations:, ..)) =
    next(harness).event
    as "subscribe must reply with a full snapshot"
  let assert [record] = escalations
  assert record.escalation_id == "box/policy-ab"
  assert record.placement == Some("box")
  assert record.seq == 9
  assert record.admitted == Some(remote_admitted())
}

pub fn a_request_filed_later_is_pushed_as_an_escalation_event_test() {
  let #(harness, _box) = remote_harness()
  subscribe(harness)
  let assert Ok(Nil) =
    remote_escalation_store.keep(
      harness.runtime,
      "box",
      protocol.EscalationRecord(..a_remote_record(10), asked: 2),
    )
  let record = next_escalation(harness)
  assert record.escalation_id == "box/policy-ab"
  assert record.seq == 10
  assert record.placement == Some("box")
}

pub fn approving_a_remote_request_asks_the_box_with_its_own_identity_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  send(harness, 2, remote_approval(remote_admitted(), "d1", 9))

  // The fake box decides nothing, so its refusal is the operator's answer. What
  // matters is what the box was asked: its own identity for the request and the
  // seq the operator was shown.
  let reply = next(harness)
  let assert protocol.ErrorEvent(code:, message:, ..) = reply.event
  assert code == protocol.code_bad_request
  assert message == "the fake decides nothing"
  assert fake_orchestrators.report(box).resolves == [#("policy-ab", 9)]
}

pub fn denying_a_remote_request_asks_the_box_too_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  send(
    harness,
    2,
    protocol.Deny(escalation_id: "box/policy-ab", expected_seq: 9),
  )
  let assert protocol.ErrorEvent(..) = next(harness).event
  assert fake_orchestrators.report(box).resolves == [#("policy-ab", 9)]
}

pub fn an_approval_beyond_what_the_ceiling_admitted_never_leaves_the_laptop_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  send(harness, 2, remote_approval(remote_wanted(), "d1", 9))
  let assert protocol.ErrorEvent(code:, message:, ..) = next(harness).event
  assert code == protocol.code_bad_request
  assert message == "outside the spawner's approval ceiling"
  assert fake_orchestrators.report(box).resolves == []
}

pub fn an_approval_for_a_moved_question_is_stale_with_the_current_record_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  send(harness, 2, remote_approval(remote_admitted(), "d1", 8))
  let assert protocol.ErrorEvent(code:, details: Some(details), ..) =
    next(harness).event
  assert code == protocol.code_stale_approval
  let assert json.Object(fields) = details
  let assert Ok(json.Object(shown)) = list.key_find(fields, "escalation")
  assert list.key_find(shown, "seq") == Ok(json.Int(9))
  assert list.key_find(shown, "placement") == Ok(json.String("box"))
  assert fake_orchestrators.report(box).resolves == []
}

pub fn an_approval_that_names_another_action_is_stale_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  send(harness, 2, remote_approval(remote_admitted(), "another", 9))
  let assert protocol.ErrorEvent(code:, ..) = next(harness).event
  assert code == protocol.code_stale_approval
  assert fake_orchestrators.report(box).resolves == []
}

pub fn a_decided_remote_request_is_no_longer_pending_test() {
  let #(harness, box) = remote_harness()
  subscribe(harness)
  let assert Ok(Nil) =
    remote_escalation_store.keep(
      harness.runtime,
      "box",
      protocol.EscalationRecord(
        ..a_remote_record(11),
        status: "approved",
        denial: None,
      ),
    )
  let _pushed = next_escalation(harness)
  send(harness, 2, remote_approval(remote_admitted(), "d1", 11))
  let assert protocol.ErrorEvent(code:, ..) = next(harness).event
  assert code == protocol.code_not_pending
  assert fake_orchestrators.report(box).resolves == []
}

pub fn an_identity_with_a_slash_that_is_filed_nowhere_is_unknown_test() {
  let harness = start_harness()
  subscribe(harness)
  send(harness, 2, protocol.Deny(escalation_id: "box/none", expected_seq: 1))
  let assert protocol.ErrorEvent(code:, ..) = next(harness).event
  assert code == protocol.code_unknown_escalation
}

// --- a spawner's operator's decision, on the box's hub (protocol-change/089) ----

fn the_parent() -> remote_spawn.Parent {
  remote_spawn.Parent(
    session: "0198c0de-0000-7000-8000-000000000001",
    strand: "main",
  )
}

fn the_decider() -> remote_escalation.Decider {
  remote_escalation.Decider(principal: "ab12", name: "Ola")
}

pub fn a_session_that_serves_no_spawner_takes_no_decision_test() {
  let harness = start_harness()
  claim(
    harness,
    "esc-1",
    scope_on("sub:^main/x", op_id(5)),
    durable.Action(tool: "bash", digest: "d1", preview: "{}"),
    [to_registry()],
  )
  let answer =
    gateway.decide(
      harness.hub,
      the_parent(),
      "esc-1",
      remote_escalation.Deny,
      current_question_seq(harness, "esc-1"),
      the_decider(),
    )
  let assert Ok(remote_escalation.Refused(..)) = answer
  assert stored(harness, "esc-1").status == durable.Pending
}

pub fn a_delegate_hub_commits_a_decision_inside_the_ceiling_test() {
  let link =
    delegate_outbox.SpawnerLink(
      parent_session: "0198c0de-0000-7000-8000-000000000001",
      spawner: "laptop",
      node: "laptop@100.64.0.5",
      ceiling: Some(
        approval_ceiling.Ceiling(..approval_ceiling.nothing(), env: ["TOKEN"]),
      ),
    )
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      fn(options) { gateway.with_spawner(options, link) },
    )
  let child = "sub:^main/x"
  let assert Ok(Nil) =
    api.put_reserved_fact(
      harness.runtime,
      lineage.register_key(child),
      lineage.encode(lineage.Lineage(
        strand: child,
        parent: "^main",
        depth: 1,
        minted_by: lineage.CallSite(
          operation: op_id(1),
          step_id: "step",
          source_index: 0,
        ),
        brief: op_id(2),
        tools: [],
        default_within_ms: None,
        deadline: None,
        detached: True,
        reaped: False,
        orchestrator: None,
      )),
    )
  claim(
    harness,
    "esc-1",
    scope_on(child, op_id(5)),
    durable.Action(tool: "bash", digest: "d1", preview: "{}"),
    [policy.GrantEnv("TOKEN")],
  )
  let seq = current_question_seq(harness, "esc-1")

  // The ceiling admits the environment variable and not a root.
  let beyond =
    gateway.decide(
      harness.hub,
      the_parent(),
      "esc-1",
      remote_escalation.Approve(
        grants: [policy.GrantWritableRoot("/etc")],
        action: "d1",
        scope: remote_escalation.Once,
      ),
      seq,
      the_decider(),
    )
  let assert Ok(remote_escalation.Stale(..)) = beyond
  assert stored(harness, "esc-1").status == durable.Pending

  let answer =
    gateway.decide(
      harness.hub,
      the_parent(),
      "esc-1",
      remote_escalation.Approve(
        grants: [policy.GrantEnv("TOKEN")],
        action: "d1",
        scope: remote_escalation.Once,
      ),
      seq,
      the_decider(),
    )
  let assert Ok(remote_escalation.Decided(record)) = answer
  assert record.status == "approved"
  assert stored(harness, "esc-1").status == durable.Approved
}

// The home's first message reaches the gateway as the one frame a session page's
// composer sends: it becomes the session's first user message, as text, whatever
// it contains, and the attachment it used is gone afterwards.
pub fn a_first_prompt_is_the_sessions_first_user_message_as_text_test() {
  let harness = network_harness()
  let hostile = "<img src=x onerror=alert(1)>\n{\"command\":\"steer\"}"
  let #(binding, check) =
    first_prompt_binding(
      harness,
      access.Participant(access.Operator),
      access.Participant(access.Operator),
    )

  assert ui_socket.send_message(
      harness.hub,
      binding,
      check,
      hostile,
      session_operator.Prompt,
    )
    == thread_send.Delivered(thread_send.Admitted)

  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) {
        [text] if text == hostile -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the message is the session's only user message, stored verbatim"
}

// An observer's attachment is refused the prompt by the gateway, so the answer is
// an error and no user message exists.
pub fn a_first_prompt_from_an_observer_is_not_accepted_test() {
  let harness = network_harness()
  let #(binding, check) =
    first_prompt_binding(
      harness,
      access.Participant(access.Observer),
      access.Participant(access.Observer),
    )

  let assert thread_send.Refused(thread_send.NotAccepted(_)) =
    ui_socket.send_message(
      harness.hub,
      binding,
      check,
      "hello",
      session_operator.Prompt,
    )
  assert user_prompt_texts(harness) == []
}

fn first_prompt_binding(
  harness: Harness,
  role: access.Authority,
  checked: access.Authority,
) {
  let assert Ok(digest) = access.credential_digest(string.repeat("a", 64))
    as "the fixture digest is valid"
  let principal = operator("owner", "Owner")
  #(
    gateway.Binding(
      ids.session_id_to_string(api.session_id(harness.runtime)),
      "epoch",
      "incarnation",
      "web-first-test",
      principal,
      role,
      digest,
      None,
      gateway.SocketDoor,
    ),
    fn() { Ok(#(principal, checked)) },
  )
}

// The gateway compares what the check answers with the binding's authority on
// every request, so the first-prompt path must hand it a check that answers exactly
// the binding's authority, both capped the same way. A check that answers more than
// the binding (the registry's uncapped Owner against a page's Operator) or less is
// refused, and no user message exists, which is how an uncapped check once made
// every first message fail.
pub fn a_first_prompt_whose_check_differs_from_its_binding_is_refused_test() {
  let wider = network_harness()
  let #(binding, check) =
    first_prompt_binding(
      wider,
      access.Participant(access.Operator),
      access.Owner,
    )
  let assert thread_send.Refused(thread_send.NotAccepted(_)) =
    ui_socket.send_message(
      wider.hub,
      binding,
      check,
      "hello",
      session_operator.Prompt,
    )
  assert user_prompt_texts(wider) == []

  let narrower = network_harness()
  let #(binding, check) =
    first_prompt_binding(
      narrower,
      access.Owner,
      access.Participant(access.Operator),
    )
  let assert thread_send.Refused(thread_send.NotAccepted(_)) =
    ui_socket.send_message(
      narrower.hub,
      binding,
      check,
      "hello",
      session_operator.Prompt,
    )
  assert user_prompt_texts(narrower) == []
}

// A message from Home to a busy strand is held, and which way it is held is the
// delivery's doing: a prompt waits for the turn to end and a steer runs first
// (protocol-change/118, protocol-change/022). The parked provider cannot finish,
// so the steer reaching the transcript before the gate opens proves the gateway
// ordered it first, and the prompts it passed keep their order behind it.
pub fn a_prompt_to_a_busy_strand_is_queued_and_a_steer_runs_first_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(binding, check) =
    first_prompt_binding(
      harness,
      access.Participant(access.Operator),
      access.Participant(access.Operator),
    )
  let send = fn(text, delivery) {
    ui_socket.send_message(harness.hub, binding, check, text, delivery)
  }

  // The first prompt opens the parked run, and a second finds the strand busy.
  assert send("open", session_operator.Prompt)
    == thread_send.Delivered(thread_send.Admitted)
  assert send("after", session_operator.Prompt)
    == thread_send.Delivered(thread_send.Queued)
  assert send("now", session_operator.Steer)
    == thread_send.Delivered(thread_send.Queued)

  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case user_prompt_texts(harness) {
        ["open", "now"] -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the steer starts without waiting for the parked provider"

  release_gate(gate)
  let assert poll.Answered(_) =
    poll.until(within: 15_000, every: 25, attempt: fn() {
      case user_prompt_texts(harness) == ["open", "now", "after"] {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the prompt the steer passed still runs, after it"
}

// The gateway bounds a strand's queue at four ordinary inputs, and a send past
// the bound is answered as a full queue, not as a refusal of any other kind, so
// the page can say so in its own words. A steer has a queue of its own, so the
// ordinary queue being full does not refuse it.
pub fn a_prompt_past_the_queue_bound_is_a_full_queue_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(binding, check) =
    first_prompt_binding(
      harness,
      access.Participant(access.Operator),
      access.Participant(access.Operator),
    )
  let send = fn(text, delivery) {
    ui_socket.send_message(harness.hub, binding, check, text, delivery)
  }

  assert send("open", session_operator.Prompt)
    == thread_send.Delivered(thread_send.Admitted)
  list.each(["one", "two", "three", "four"], fn(text) {
    assert send(text, session_operator.Prompt)
      == thread_send.Delivered(thread_send.Queued)
  })

  assert send("five", session_operator.Prompt)
    == thread_send.Refused(thread_send.QueueFull)
  assert send("urgent", session_operator.Steer)
    == thread_send.Delivered(thread_send.Queued)

  release_gate(gate)
}

// A send may name a strand (protocol-change/120). A strand the session has takes
// the prompt as its own user message, and one it does not have is the gateway's
// `unknown_strand`, which the page words as a missing strand and not as the
// session declining. Naming no strand sends to main, as before.
pub fn a_send_to_a_named_strand_reaches_it_and_an_unknown_one_is_refused_test() {
  let harness = network_harness()
  let configuration =
    machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: [],
    )
  let assert Ok(Nil) =
    api.create_idle_strand(
      harness.runtime,
      "sub:main/audit",
      configuration,
      None,
    )
  let #(binding, check) =
    first_prompt_binding(
      harness,
      access.Participant(access.Operator),
      access.Participant(access.Operator),
    )

  assert ui_socket.send_to_strand(
      harness.hub,
      binding,
      check,
      "sub:main/audit",
      "retry the last step",
      session_operator.Prompt,
    )
    == thread_send.Delivered(thread_send.Admitted)
  assert ui_socket.send_to_strand(
      harness.hub,
      binding,
      check,
      "sub:main/gone",
      "hello",
      session_operator.Prompt,
    )
    == thread_send.Refused(thread_send.UnknownStrand)
  assert ui_socket.send_to_strand(
      harness.hub,
      binding,
      check,
      "sub:main/gone",
      "hello",
      session_operator.Steer,
    )
    == thread_send.Refused(thread_send.UnknownStrand)

  // No strand named is main: the first message path is unchanged.
  assert ui_socket.send_message(
      harness.hub,
      binding,
      check,
      "to main",
      session_operator.Prompt,
    )
    == thread_send.Delivered(thread_send.Admitted)
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case list.contains(user_prompt_texts(harness), "to main") {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the unnamed send reaches main"
}

// --- the page of a spawner that started this session (protocol-change/094) ---

pub fn a_relayed_hub_commits_a_decision_inside_the_ceiling_and_once_test() {
  let harness = start_harness()
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(5)),
    durable.Action(tool: "bash", digest: "d1", preview: "{}"),
    [policy.GrantEnv("TOKEN")],
  )
  let seq = current_question_seq(harness, "esc-1")
  let ceiling =
    Some(approval_ceiling.Ceiling(..approval_ceiling.nothing(), env: ["TOKEN"]))

  // The ceiling admits the variable and not a root, and a refusal leaves the
  // request pending for the box's own owner.
  let beyond =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      ceiling,
      "esc-1",
      remote_escalation.Approve(
        grants: [policy.GrantWritableRoot("/etc")],
        action: "d1",
        scope: remote_escalation.Once,
      ),
      seq,
      the_decider(),
    )
  let assert Ok(remote_escalation.Stale(..)) = beyond
  assert stored(harness, "esc-1").status == durable.Pending

  let inside = [policy.GrantEnv("TOKEN")]
  let answer =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      ceiling,
      "esc-1",
      remote_escalation.Approve(
        grants: inside,
        action: "d1",
        scope: remote_escalation.Once,
      ),
      seq,
      the_decider(),
    )
  let assert Ok(remote_escalation.Decided(record)) = answer
  assert record.status == "approved"
  assert stored(harness, "esc-1").status == durable.Approved

  // A second decision at the same seq, from the box's own page or from the
  // laptop again, is told the question was answered.
  let again =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      ceiling,
      "esc-1",
      remote_escalation.Deny,
      seq,
      the_decider(),
    )
  let assert Ok(remote_escalation.Stale(record: closed, ..)) = again
  assert closed.status == "approved"
}

pub fn a_relayed_hub_with_no_ceiling_decides_nothing_test() {
  let harness = start_harness()
  claim(
    harness,
    "esc-1",
    scope_on("main", op_id(5)),
    durable.Action(tool: "bash", digest: "d1", preview: "{}"),
    [policy.GrantEnv("TOKEN")],
  )
  let seq = current_question_seq(harness, "esc-1")
  let answer =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      None,
      "esc-1",
      remote_escalation.Deny,
      seq,
      the_decider(),
    )
  assert answer
    == Ok(remote_escalation.Refused(
      reason: remote_escalation.outside_the_ceiling,
    ))
  assert stored(harness, "esc-1").status == durable.Pending
}

pub fn a_hub_that_is_gone_refuses_a_relayed_decision_and_a_stop_test() {
  let gone = gateway.Gateway(name: addresses.new())
  let answer =
    gateway.decide_relayed(
      gone,
      "laptop",
      None,
      "esc-1",
      remote_escalation.Deny,
      1,
      the_decider(),
    )
  assert answer == Error(gateway.HubUnavailable)
  assert gateway.stop_relayed(gone) == Error(Nil)
}

pub fn a_relayed_stop_ends_the_mains_run_and_an_idle_stop_is_not_an_error_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(900, "main", "open"))
    as "the prompt is accepted and starts a run"
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation != None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the run is open"

  assert gateway.stop_relayed(harness.hub) == Ok(Nil)
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation == None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the stopped run retires and leaves the strand idle"

  // Nothing is running now, and a stop with nothing to stop is taken.
  assert gateway.stop_relayed(harness.hub) == Ok(Nil)
  release_gate(gate)
}

// --- the evolution board and the authority a page reaches it with ------------
//
// protocol-change/099. The seam records what the gateway handed it, so these
// tests state the derivation by its inputs (the principal's kind, the role the
// relay capped it to, the credential that admitted it) and its outputs.

// A recording evolution seam: each call is sent to `calls` as the authority,
// the principal id, the surface and the action the gateway chose.
fn recording_evolution(calls) {
  evolution_control.Seam(command: fn(authority, principal, via, action, _) {
    process.send(calls, #(authority, principal, via, action))
    Ok(json.Object([]))
  })
}

// One authenticated attachment that has subscribed, with the principal, role
// and browser sign-in the caller names.
fn attached(
  harness: Harness,
  principal: access.Principal,
  role: access.Authority,
  signin: Option(String),
) {
  attached_through(harness, principal, role, signin, gateway.SocketDoor)
}

// The same attachment, admitted through the listener the caller names.
fn attached_through(
  harness: Harness,
  principal: access.Principal,
  role: access.Authority,
  signin: Option(String),
  door: gateway.Door,
) {
  let #(handle, _auth, _closed) =
    attach_socket_from(
      harness.hub,
      harness.runtime,
      harness.inbox,
      principal,
      role,
      process.self(),
      signin,
      door,
    )
  gateway.connection_text(handle, subscribe_frame(harness.runtime, 700))
  let _snapshot = next_reply(harness, 700, 8)
  handle
}

fn evolve(
  harness: Harness,
  handle,
  id: Int,
  action: String,
  fields: List(#(String, json.JsonValue)),
) {
  gateway.connection_text(
    handle,
    protocol.encode_command(protocol.CommandEnvelope(
      id,
      protocol.Evolution(action, json.Object(fields)),
    )),
  )
  next_reply(harness, id, 8).event
}

pub fn the_owners_page_reaches_the_evolution_seam_as_owner_test() {
  let calls = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, recording_evolution(calls)),
    )

  // The owner's own page: capped to operator by the relay, an owner by kind,
  // and admitted under a browser sign-in.
  let page =
    attached(
      harness,
      access.Principal("owner", "Owner", access.OwnerPrincipal),
      access.Participant(access.Operator),
      Some("0123456789abcdef"),
    )
  list.each(
    [
      #(801, "board"),
      #(802, "approve"),
      #(803, "select"),
      #(804, "core_status"),
      #(805, "core_upgrade"),
      #(806, "core_downgrade"),
    ],
    fn(asked) {
      let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
        evolve(harness, page, asked.0, asked.1, [])
        as "the seam answers"
    },
  )
  let record = fn() {
    let assert Ok(call) = process.receive(calls, within: 1000)
      as "the gateway called the seam"
    call
  }
  let operator = access.Participant(access.Operator)
  assert record() == #(access.Owner, "owner", evolution_store.Web, "board")
  assert record() == #(access.Owner, "owner", evolution_store.Web, "approve")
  assert record() == #(access.Owner, "owner", evolution_store.Web, "select")
  assert record()
    == #(access.Owner, "owner", evolution_store.Web, "core_status")

  // A reviewed upgrade is never raised, so the core door refuses the page and
  // the terminal remains the way to start one.
  assert record() == #(operator, "owner", evolution_store.Web, "core_upgrade")
  assert record() == #(operator, "owner", evolution_store.Web, "core_downgrade")
}

pub fn a_members_page_and_an_observer_are_not_raised_test() {
  let calls = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, recording_evolution(calls)),
    )
  let member =
    attached(
      harness,
      access.Principal("alice", "Alice", access.MemberPrincipal),
      access.Participant(access.Operator),
      Some("fedcba9876543210"),
    )
  let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
    evolve(harness, member, 811, "approve", [])
    as "a member's page reaches the seam"
  assert process.receive(calls, within: 1000)
    == Ok(#(
      access.Participant(access.Operator),
      "alice",
      evolution_store.Web,
      "approve",
    ))

  // An observer reads the board and is refused a mutation before the seam. The
  // principal being the owner's does not lift a cap the owner chose.
  let observer =
    attached(
      harness,
      access.Principal("owner", "Owner", access.OwnerPrincipal),
      access.Participant(access.Observer),
      Some("0123456789abcdef"),
    )
  let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
    evolve(harness, observer, 812, "board", [])
    as "the board is a read an observer may make"
  assert process.receive(calls, within: 1000)
    == Ok(#(
      access.Participant(access.Observer),
      "owner",
      evolution_store.Web,
      "board",
    ))
  let assert protocol.ErrorEvent(code: "forbidden", ..) =
    evolve(harness, observer, 813, "approve", [])
    as "an observer cannot approve"
  assert process.receive(calls, within: 1) == Error(Nil)
}

pub fn the_surface_is_read_from_the_credential_and_not_from_the_page_test() {
  let calls = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, recording_evolution(calls)),
    )

  // A bearer with no sign-in is a terminal or the command line. It may say it
  // is the terminal and may not say anything else.
  let bearer =
    attached(
      harness,
      access.Principal("owner", "Owner", access.OwnerPrincipal),
      access.Owner,
      None,
    )
  list.each(
    [
      #(821, [], evolution_store.Cli),
      #(822, [#("via", json.String("terminal"))], evolution_store.Terminal),
      #(823, [#("via", json.String("web"))], evolution_store.Cli),
    ],
    fn(asked) {
      let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
        evolve(harness, bearer, asked.0, "revoke", asked.1)
        as "the bearer reaches the seam"
      let assert Ok(#(_, _, via, _)) = process.receive(calls, within: 1000)
        as "the gateway called the seam"
      assert via == asked.2
    },
  )

  // A page with a sign-in is the web whatever it claims.
  let page =
    attached(
      harness,
      access.Principal("alice", "Alice", access.MemberPrincipal),
      access.Participant(access.Operator),
      Some("0123456789abcdef"),
    )
  let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
    evolve(harness, page, 824, "revoke", [#("via", json.String("terminal"))])
    as "the page reaches the seam"
  let assert Ok(#(_, _, via, _)) = process.receive(calls, within: 1000)
    as "the gateway called the seam"
  assert via == evolution_store.Web
}

/// An owner page opened with `loom ui` has no sign-in and holds the terminal's
/// bearer, so the credential alone calls it a terminal or the command line. The
/// door that admitted it is what records `web`, whatever the page claims, while
/// the same bearer on the socket door still records `cli` or `terminal`.
pub fn an_owner_page_without_a_signin_records_web_through_its_door_test() {
  let calls = process.new_subject()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_evolution(_, recording_evolution(calls)),
    )
  let owner = access.Principal("owner", "Owner", access.OwnerPrincipal)

  let page =
    attached_through(harness, owner, access.Owner, None, gateway.PageDoor)
  let socket =
    attached_through(harness, owner, access.Owner, None, gateway.SocketDoor)

  list.each(
    [
      #(page, 831, [], evolution_store.Web),
      #(page, 832, [#("via", json.String("terminal"))], evolution_store.Web),
      #(socket, 833, [], evolution_store.Cli),
      #(
        socket,
        834,
        [#("via", json.String("terminal"))],
        evolution_store.Terminal,
      ),
    ],
    fn(asked) {
      let assert protocol.SnapshotEvent(protocol.EvolutionSnapshot(_)) =
        evolve(harness, asked.0, asked.1, "revoke", asked.2)
        as "the attachment reaches the seam"
      let assert Ok(#(_, _, via, _)) = process.receive(calls, within: 1000)
        as "the gateway called the seam"
      assert via == asked.3
    },
  )
}

/// A change to the evolution catalogue published on the session's `Outputs`
/// topic reaches a subscribed network peer as a pushed `evolution_changed`
/// frame with an empty body, no `reply_to` and no `seq`.
pub fn a_network_hub_pushes_evolution_changed_from_the_bus_test() {
  let events_bus = bus.start()
  let harness =
    start_harness_reserved(
      None,
      None,
      None,
      Some(proposals_fixture_id()),
      SettlingProvider,
      Some(events_bus),
    )
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  bus.publish(
    events_bus,
    session: bus.key(of: api.session_id(harness.runtime)),
    event: bus.EvolutionChanged,
  )
  let envelope = next_on(inbox)
  assert envelope.reply_to == None
  assert envelope.seq == None
  assert envelope.event == protocol.EvolutionChanged
  assert process.receive(inbox, within: 100) == Error(Nil)
}

// A queued decision can be committed after the asking port's hub deadline.
pub fn a_relayed_decision_processed_after_its_hub_deadline_is_not_a_refusal_test() {
  let gate = start_gate()
  let entered = process.new_subject()
  let blocked_hub = start_gate()
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      Some(network_fixture_id()),
      ScriptedProvider(parked_provider(gate)),
      None,
      None,
      fn(options) {
        gateway.with_effect_abort(options, fn(_) {
          process.send(entered, Nil)
          process.call(blocked_hub, waiting: 8000, sending: ParkGate)
        })
      },
    )
  claim(
    harness,
    "late",
    scope_on("main", op_id(5)),
    durable.Action(tool: "bash", digest: "d1", preview: "{}"),
    [],
  )
  let seq = current_question_seq(harness, "late")
  let #(socket, _, _) =
    network_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let assert Ok(_) =
    gateway.connection_request(socket, prompt_frame(902, "main", "open"))
  let assert poll.Answered(_) =
    poll.until(within: 5000, every: 10, attempt: fn() {
      case session.strand_state(harness.runtime.session, "main") {
        Ok(Some(session.Cell(value:, ..))) if value.current_operation != None ->
          poll.Done(Nil)
        _ -> poll.Retry
      }
    })
  let stop_answer = process.new_subject()
  process.spawn(fn() {
    process.send(stop_answer, gateway.stop_relayed(harness.hub))
  })
  let assert Ok(Nil) = process.receive(entered, 1000)
  let answer =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      Some(approval_ceiling.nothing()),
      "late",
      remote_escalation.Deny,
      seq,
      the_decider(),
    )
  release_gate(blocked_hub)
  let assert poll.Answered(_) =
    poll.until(within: 1000, every: 10, attempt: fn() {
      case stored(harness, "late").status {
        durable.Rejected -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
  release_gate(gate)
  assert answer
    == Error(gateway.DecisionUnknown("the session's hub did not answer"))
}

// A failed strand read cannot prove that the main run is already idle.
pub fn a_relayed_stop_with_an_unreadable_strand_is_not_acknowledged_test() {
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      fn(options) {
        let original = options.runtime.session.store
        let unavailable =
          storage.Storage(..original, get_register: fn(handle, ns, key) {
            case ns, key {
              register.StrandState, "main" ->
                Error(storage.BackendFault("test read failure"))
              _, _ -> original.get_register(handle, ns, key)
            }
          })
        gateway.Options(
          ..options,
          runtime: api.Runtime(
            ..options.runtime,
            session: session.Session(
              ..options.runtime.session,
              store: unavailable,
            ),
          ),
        )
      },
    )
  assert gateway.stop_relayed(harness.hub) == Error(Nil)
  let assert Ok(Nil) = api.close(harness.runtime)
}

// --- the pull follows what changed, not how many strands exist -------------

// Counts the register reads the hub's own store performs, by sending one
// message to a counter per read. The hub reads through `options.runtime`, so
// wrapping that store sees exactly what a pull costs.
// One register read the store served: a single cell, or a listing of a
// namespace.
type RegisterRead {
  GotCell(namespace: register.RegisterNs, key: String)
  ListedCells(namespace: register.RegisterNs)
}

type ReadCount {
  ReadHappened(RegisterRead)
  ReadsSoFar(Subject(List(RegisterRead)))
}

fn read_counter() -> Subject(ReadCount) {
  let assert Ok(started) =
    actor.new([])
    |> actor.on_message(fn(reads, message) {
      case message {
        ReadHappened(read) -> actor.continue([read, ..reads])
        ReadsSoFar(reply) -> {
          process.send(reply, reads)
          actor.continue(reads)
        }
      }
    })
    |> actor.start
  started.data
}

// Every read so far, newest first.
fn reads_so_far(counter: Subject(ReadCount)) -> List(RegisterRead) {
  process.call(counter, waiting: 5000, sending: ReadsSoFar)
}

// A network hub over a session holding `strands` idle strands besides main,
// whose store counts register reads. Returns the reads one settled turn on
// main makes after the seeding has fallen behind the high-water.
fn reads_for_one_turn(strands: Int) -> List(RegisterRead) {
  let counter = read_counter()
  let id = ids.mint_session(ids.generator(clock.fixed(1000), 640)).0
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      Some(id),
      SettlingProvider,
      None,
      None,
      fn(options) {
        let backend = options.runtime.session.store
        let counted =
          storage.Storage(
            ..backend,
            get_register: fn(handle, ns, key) {
              process.send(counter, ReadHappened(GotCell(ns, key)))
              backend.get_register(handle, ns, key)
            },
            list_registers: fn(handle, ns, prefix) {
              process.send(counter, ReadHappened(ListedCells(ns)))
              backend.list_registers(handle, ns, prefix)
            },
          )
        gateway.Options(
          ..options,
          runtime: api.Runtime(
            ..options.runtime,
            session: session.Session(..options.runtime.session, store: counted),
          ),
        )
      },
    )
  let configuration =
    machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: [],
    )
  let #(socket, _, _) =
    attach_socket(
      harness.hub,
      harness.runtime,
      process.new_subject(),
      access.Principal("alice", "Alice", access.MemberPrincipal),
      access.Owner,
      process.self(),
    )
  let assert protocol.SnapshotBegin(header) =
    queued_request(
      socket,
      1,
      protocol.Subscribe(
        ids.session_id_to_string(api.session_id(harness.runtime)),
        None,
      ),
    )
    as "the fixture subscribes with a credited cut"
  let assert json.String(snapshot_id) = queue_field(header, "snapshot_id")
    as "the cut names its continuation"
  finish_queue_capture(socket, snapshot_id, 0, 1000, 100)
  seed_idle_strands(harness.runtime, configuration, strands)

  // One turn lets the silent seeding writes fall behind the high-water, and
  // the second is the one measured.
  let _warm = queued_turn(socket, 2, "warm", harness.runtime)
  settle_reads(counter)
  let before = list.length(reads_so_far(counter))
  let _turn = queued_turn(socket, 3, "measured", harness.runtime)
  settle_reads(counter)
  let reads = reads_so_far(counter)
  list.take(reads, list.length(reads) - before)
}

// Prompts main and returns once that run's terminal result is durable.
//
// The prompt's reply only says the user entry was admitted, so a counter that
// has not moved for a quiet interval proves nothing about the turn: the run may
// not have begun, or may be between commits, and under load that gap outlasts
// the interval. The reads the hub makes follow the commits, so the turn is over
// only once its last result register has been written. A cell's seq grows with
// every write to it, which makes the seq read before the prompt the baseline
// the run's terminal must pass.
fn queued_turn(
  socket: gateway.ConnectionHandle,
  id: Int,
  text: String,
  runtime: api.Runtime,
) -> protocol.Event {
  let baseline = main_result_seq(runtime)
  let reply = queued_request(socket, id, protocol.Prompt("main", text))
  let assert poll.Answered(_) =
    poll.until(within: 10_000, every: 10, attempt: fn() {
      case main_result_seq(runtime) > baseline {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the prompted run reaches its terminal result"
  reply
}

// The seq of main's last-result register, or zero before any run has ended.
fn main_result_seq(runtime: api.Runtime) -> Int {
  case session.last_result(runtime.session, "main") {
    Ok(Some(session.Cell(seq:, ..))) -> seq
    Ok(None) | Error(_) -> 0
  }
}

fn seed_idle_strands(
  runtime: api.Runtime,
  configuration: machine_strand.StrandConfiguration,
  count: Int,
) -> Nil {
  case count > 0 {
    False -> Nil
    True -> {
      let assert Ok(Nil) =
        api.create_idle_strand(
          runtime,
          "idle-" <> int.to_string(count),
          configuration,
          None,
        )
      seed_idle_strands(runtime, configuration, count - 1)
    }
  }
}

// Waits until the counter has stopped moving for a quiet interval.
fn settle_reads(counter: Subject(ReadCount)) -> Nil {
  let first = reads_so_far(counter)
  process.sleep(200)
  case reads_so_far(counter) == first {
    True -> Nil
    False -> settle_reads(counter)
  }
}

// Before the pull was bounded by what changed, one turn read the state and
// result registers of every strand and listed every configuration, so the
// reads grew in step with the strands: 700 cells listed and 1,200 reads at a
// hundred strands. The hub now asks storage which registers moved.
//
// The assertion is about which registers are read, never how many times. One
// turn commits several transactions and the hub pulls once per notification
// it has not already folded into an earlier pull, so the number of pulls, and
// with it the number of reads, follows the scheduler. Comparing two counts
// failed whenever one run coalesced a pull and the other did not.
pub fn a_turn_reads_no_idle_strand_whatever_the_strand_count_test() {
  list.each([10, 200], fn(strands) {
    let reads = reads_for_one_turn(strands)
    assert reads != [] as "a turn reads registers"
    assert list.filter(reads, follows_the_strand_count) == []
      as "the pull's reads must not follow the number of strands"
  })
}

// Whether a read would grow with the session. `idle-1` is the last strand
// seeded, so its writes can still sit at the high-water and be read again; no
// other idle strand has moved, and listing a per-strand namespace visits
// every strand.
fn follows_the_strand_count(read: RegisterRead) -> Bool {
  case read {
    GotCell(key: "idle-1", ..) -> False
    GotCell(key: "idle-" <> _, ..) -> True
    GotCell(..) -> False
    ListedCells(namespace: register.FactCustom) -> False
    ListedCells(..) -> True
  }
}

// --- a backlog past the pull window keeps its attribution ------------------

// A user entry whose text names the strand it was written for.
fn backlog_entry(
  id: ids.EntryId,
  parent: Option(ids.EntryId),
  text: String,
) -> core_entry.Entry {
  core_entry.MessageEntry(
    id:,
    parent:,
    seq: 0,
    ts: 0,
    message: message.UserMessage(
      content: [message.UserText(text:, text_signature: None)],
      timestamp: 0,
      origin: None,
    ),
    terminate: False,
  )
}

// A usage row on `entry` whose `input` count identifies it in the test.
fn backlog_usage(
  id: ids.UsageId,
  entry: ids.EntryId,
  input: Int,
) -> core_entry.UsageRow {
  core_entry.UsageRow(
    id:,
    seq: 0,
    entry_id: Some(entry),
    adjustment: False,
    usage: message.Usage(
      input:,
      output: 1,
      cache_read: 0,
      cache_write: 0,
      cache_write_1h: None,
      reasoning: None,
      total_tokens: input + 1,
      cost: message.UsageCost(0.0, 0.0, 0.0, 0.0, 0.0),
      evidence: usage_evidence.priced_api(),
    ),
    details: None,
  )
}

// The writes of two strands that grow side by side, `pairs` entries each, a
// usage row on each strand's second entry, and then both leaves. Every write
// has its own seq, so the leaves land past any window the pull reads. The
// accumulator holds the writes newest first.
fn backlog_writes(
  pairs: Int,
  at: Int,
  generator: ids.Generator,
  steady_tip: Option(ids.EntryId),
  late_tip: Option(ids.EntryId),
  writes: List(tx.Write),
) -> List(tx.Write) {
  case at > pairs {
    True ->
      list.reverse([
        tx.SetRegister(
          ns: register.StrandLeaf,
          key: "scale-late",
          value: register.leaf_value(late_tip),
        ),
        tx.SetRegister(
          ns: register.StrandLeaf,
          key: "scale-steady",
          value: register.leaf_value(steady_tip),
        ),
        ..writes
      ])

    False -> {
      let #(steady_id, generator) = ids.mint_entry(generator)
      let #(late_id, generator) = ids.mint_entry(generator)
      let #(steady_usage, generator) = ids.mint_usage(generator)
      let #(late_usage, generator) = ids.mint_usage(generator)
      let entries = [
        tx.InsertEntry(backlog_entry(late_id, late_tip, "late")),
        tx.InsertEntry(backlog_entry(steady_id, steady_tip, "steady")),
      ]
      let usage = case at == 2 {
        True -> [
          tx.InsertUsage(backlog_usage(late_usage, late_id, 22)),
          tx.InsertUsage(backlog_usage(steady_usage, steady_id, 11)),
        ]
        False -> []
      }

      backlog_writes(
        pairs,
        at + 1,
        generator,
        Some(steady_id),
        Some(late_id),
        list.flatten([usage, entries, writes]),
      )
    }
  }
}

// What a hub made of the backlog: the strand each usage observation named,
// keyed by the `input` count that identifies its row.
fn observed_usage(inbox: Subject(String)) -> List(#(Int, String)) {
  case process.receive(inbox, within: 1500) {
    Error(Nil) -> []

    Ok(frame) -> {
      let assert Ok(envelope) = protocol.decode_event(frame)
        as "every emitted frame must decode"
      let rest = observed_usage(inbox)

      case envelope.event {
        protocol.UsageObservationEvent(strand:, usage:, ..) -> [
          #(usage.input, strand),
          ..rest
        ]

        _ -> rest
      }
    }
  }
}

// A pull whose backlog outruns the window of 1,000 seqs reads every strand.
// The entries a window can see end at its edge, but a strand's leaf is read
// live, so a strand still appending past the edge has a leaf the scan never
// reaches. Its entries inside the window then claim no branch, fall to their
// parents, and the usage rows on them lose their observation for good: the
// high-water has passed them by the time anything could correct it. The
// backlog here is one commit, so the hub cannot pull between its halves. It
// holds a strand born inside it and one that keeps appending past the window.
pub fn a_backlog_past_the_window_keeps_its_attribution_test() {
  let id = ids.mint_session(ids.generator(clock.fixed(1000), 641)).0
  let harness = reserved_fixture(id)
  let configuration =
    machine_strand.StrandConfiguration(
      model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
      thinking_level: machine_strand.ThinkingOff,
      active_tool_names: [],
    )
  let assert Ok(Nil) =
    api.create_idle_strand(harness.runtime, "scale-steady", configuration, None)
  let inbox = process.new_subject()
  let #(_handle, _auth, _closed) =
    network_socket(
      harness.hub,
      harness.runtime,
      inbox,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  process.sleep(300)

  // The steady strand's state register is written early, inside the window,
  // and the late strand is born there. Neither leaf moves until the end.
  let idle =
    register.value(
      codec.encode_strand_state(
        machine_strand.StrandState(
          current_operation: None,
          pending_next_run: [],
        ),
      ),
    )
  let opening = [
    tx.SetRegister(ns: register.StrandState, key: "scale-steady", value: idle),
    tx.SetRegister(
      ns: register.StrandConfig,
      key: "scale-late",
      value: register.value(codec.encode_configuration(configuration)),
    ),
    tx.SetRegister(ns: register.StrandState, key: "scale-late", value: idle),
  ]
  let writes =
    backlog_writes(
      600,
      1,
      ids.generator(clock.fixed(1_700_000_000_003), 642),
      None,
      None,
      list.reverse(opening),
    )
  let assert Ok(_commit) =
    writer.commit(harness.runtime.tree.writer, tx.Tx(writes, []))
    as "the backlog commits as one transaction"

  let observed = observed_usage(inbox)
  assert list.sort(observed, fn(a, b) { int.compare(a.0, b.0) })
    == [#(11, "scale-steady"), #(22, "scale-late")]
    as "each row is observed under the strand whose branch holds its entry"
  let assert Ok(Nil) = api.close(harness.runtime)
}

// --- the catalogue summary (protocol-change/122) ---------------------------

fn start_summarizing_harness(
  sent: Subject(catalogue.AttentionSummary),
) -> Harness {
  start_harness_adjusted(
    None,
    None,
    None,
    None,
    SettlingProvider,
    None,
    None,
    gateway.with_attention_report(
      _,
      attention.reporter(
        clock.fixed(at: 5),
        fn(summary) { process.send(sent, summary) },
        fn(_reason) { Nil },
      ),
    ),
  )
}

/// An approval tells the report after it commits, and the summary the report
/// makes no longer counts the escalation as pending.
pub fn an_approval_tells_the_attention_report_test() {
  let sent = process.new_subject()
  let harness = start_summarizing_harness(sent)
  subscribe(harness)
  claim(
    harness,
    "esc-sum",
    scope_on("main", op_id(61)),
    durable.Action(tool: "bash", digest: "d-sum", preview: "{}"),
    [wall(60)],
  )
  let displayed = next_escalation(harness)
  send(
    harness,
    71,
    protocol.Approve("esc-sum", [wall(60)], "d-sum", displayed.seq),
  )
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 71, 8).event
  assert record.status == "approved"
  let assert Ok(summary) = process.receive(sent, 1000)
  assert summary.pending_approvals == 0
}

/// A denial tells the report the same way.
pub fn a_denial_tells_the_attention_report_test() {
  let sent = process.new_subject()
  let harness = start_summarizing_harness(sent)
  subscribe(harness)
  claim(
    harness,
    "esc-deny",
    scope_on("main", op_id(62)),
    durable.Action(tool: "bash", digest: "d-deny", preview: "{}"),
    [wall(60)],
  )
  let displayed = next_escalation(harness)
  send(harness, 72, protocol.Deny("esc-deny", displayed.seq))
  let assert protocol.EscalationEvent(record:) =
    next_reply(harness, 72, 8).event
  assert record.status == "rejected"
  let assert Ok(summary) = process.receive(sent, 1000)
  assert summary.pending_approvals == 0
}

/// A refused approval changed nothing, so it tells the report nothing.
pub fn a_stale_approval_does_not_tell_the_attention_report_test() {
  let sent = process.new_subject()
  let harness = start_summarizing_harness(sent)
  subscribe(harness)
  claim(
    harness,
    "esc-stale",
    scope_on("main", op_id(63)),
    durable.Action(tool: "bash", digest: "d-stale", preview: "{}"),
    [wall(60)],
  )
  let displayed = next_escalation(harness)
  send(
    harness,
    73,
    protocol.Approve("esc-stale", [wall(60)], "d-wrong", displayed.seq),
  )
  let assert protocol.ErrorEvent(code:, ..) = next_reply(harness, 73, 8).event
  assert code == protocol.code_stale_approval
  assert process.receive(sent, 50) == Error(Nil)
}

/// A decision a relayed page makes tells the attention report after the commit
/// attempt, as an operator's own decision does (protocol-change/122).
pub fn a_relayed_decision_tells_the_attention_report_test() {
  let sent = process.new_subject()
  let harness = start_summarizing_harness(sent)
  claim(
    harness,
    "esc-rel",
    scope_on("main", op_id(64)),
    durable.Action(tool: "bash", digest: "d-rel", preview: "{}"),
    [policy.GrantEnv("TOKEN")],
  )
  let seq = current_question_seq(harness, "esc-rel")
  let ceiling =
    Some(approval_ceiling.Ceiling(..approval_ceiling.nothing(), env: ["TOKEN"]))
  let assert Ok(remote_escalation.Decided(_)) =
    gateway.decide_relayed(
      harness.hub,
      "laptop",
      ceiling,
      "esc-rel",
      remote_escalation.Approve(
        grants: [policy.GrantEnv("TOKEN")],
        action: "d-rel",
        scope: remote_escalation.Once,
      ),
      seq,
      the_decider(),
    )
  let assert Ok(summary) = process.receive(sent, 1000)
  assert summary.pending_approvals == 0
}

// --- queued prompts that must not be edited (protocol-change/135, 10a) ------

/// A queued prompt with two text blocks, such as an editor's attachment beside
/// the typed words, and a queued answer to an ask are shown as locked and can
/// only be removed. An edit of either changes nothing.
///
/// ## Examples
///
/// `scripts/test.sh client --match queued_input_lock` runs this regression.
pub fn queued_input_lock_refuses_blocks_and_ask_answers_test() {
  let gate = start_gate()
  let harness = parked_network_harness(gate)
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 2000, protocol.Prompt("main", "open"))
  let answer = "Answer to your ask ask-3f9c01a2b4.\n\n1. Retry?\n   Yes"
  assert_queue_outcome(queued_request(
    alice,
    2001,
    protocol.PromptContent("main", [
      message.UserText("typed words", None),
      message.UserText("Attached notes.txt:\n\nattached words", None),
    ]),
  ))
  assert_queue_outcome(queued_request(
    alice,
    2002,
    protocol.FollowUp("main", answer),
  ))
  let assert [blocks, answered] = queued_rows(alice, 2010)
    as "both inputs are held"

  list.each([#(blocks, 2020), #(answered, 2030)], fn(pair) {
    let #(row, request) = pair
    let id = queued_id(row)
    assert queue_field(row, "locked") == json.String("yes")
    assert queue_field(row, "editable") == json.Bool(True)
    let board = queued_board(alice, request, id)
    assert queue_field(board, "locked") == json.String("yes")
    let assert protocol.ErrorEvent(code: "queued_input_locked", ..) =
      queued_edit(alice, request + 1, id, 0, "rewritten as the person's words")
      as "a locked input refuses an edit"
    assert queued_board(alice, request + 2, id) == board
  })
  release_gate(gate)
}

/// An edit replaces the one text block in place, so images keep their
/// positions, and the result is expanded only when the person's own text asks
/// for a skill. The read shows what was typed.
///
/// ## Examples
///
/// `scripts/test.sh client --match queued_input_lock` runs this regression.
pub fn queued_input_lock_keeps_images_and_expands_typed_skills_test() {
  let root = "build/gateway-lock-" <> int.to_string(int.random(1_000_000_000))
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/sample")
  let assert Ok(Nil) =
    simplifile.write(
      root <> "/sample/SKILL.md",
      "---\nname: sample\ndescription: d\n---\nSKILL BODY for $ARGUMENTS.\n",
    )
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/hidden")
  let assert Ok(Nil) =
    simplifile.write(
      root <> "/hidden/SKILL.md",
      "---\nname: hidden\ndescription: d\nuser-invocable: false\n---\nH.\n",
    )
  let gate = start_gate()
  let catalogue = skill.discover([root])
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      Some(network_fixture_id()),
      ScriptedProvider(parked_provider(gate)),
      None,
      None,
      fn(options) { gateway.with_skills(options, catalogue) },
    )
  let alice =
    queued_socket(
      harness,
      operator("alice", "Alice"),
      access.Participant(access.Operator),
    )
  let _ = queued_request(alice, 2100, protocol.Prompt("main", "open"))
  let image = message.UserImage("AQID", "image/png")
  assert_queue_outcome(queued_request(
    alice,
    2101,
    protocol.PromptContent("main", [image, message.UserText("look", None)]),
  ))
  assert_queue_outcome(queued_request(
    alice,
    2102,
    protocol.FollowUp("main", "/sample the queue"),
  ))
  let assert [pictured, skilled] = queued_rows(alice, 2110)
    as "both inputs are held"

  // The skill command is read back as typed, not as the document it became.
  let board = queued_board(alice, 2120, queued_id(skilled))
  assert queue_field(board, "text") == json.String("/sample the queue")

  // A prompt with its image first stays image first, and its new text, which
  // asks for no skill from the first block, is stored as written.
  assert_queue_outcome(queued_edit(
    alice,
    2121,
    queued_id(pictured),
    0,
    "/sample not at the start",
  ))
  assert queue_field(queued_board(alice, 2122, queued_id(pictured)), "text")
    == json.String("/sample not at the start")

  // An edited command is expanded again from the text the person wrote.
  assert_queue_outcome(queued_edit(
    alice,
    2123,
    queued_id(skilled),
    0,
    "/sample the lock",
  ))
  let assert [_, again] = queued_rows(alice, 2130) as "still two inputs"
  let assert json.String(preview) = queue_field(again, "text")
    as "the preview is text"
  assert string.contains(preview, "SKILL BODY for the lock")

  // An expansion that fails leaves the input as it was.
  let before = queued_board(alice, 2140, queued_id(skilled))
  let assert protocol.ErrorEvent(code: "bad_request", ..) =
    queued_edit(alice, 2141, queued_id(skilled), 1, "/hidden now")
    as "a hidden skill is refused, as at submit"
  assert queued_board(alice, 2142, queued_id(skilled)) == before
  release_gate(gate)
  let assert Ok(Nil) = simplifile.delete(root)
}

// --- a profile's approval ceiling (PR 2, gradual escalation) ----------------

/// A profile's approval ceiling bounds what an operator may approve, and
/// nothing else. The question is still shown, with the part of it the ceiling
/// admits; an approval inside the ceiling is committed; one outside it is
/// refused naming the profile, and the record stays pending for another answer.
pub fn approve_above_the_profile_ceiling_is_refused_and_stays_pending_test() {
  let ceiling =
    approval_ceiling.Ceiling(..approval_ceiling.nothing(), env: ["HOME"])
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_approval_ceiling(
        _,
        gateway.ApprovalCeiling(profile: "narrow", ceiling: ceiling),
      ),
    )
  subscribe(harness)
  let wanted = [wall(60), home()]
  let action =
    durable.Action(tool: "bash", digest: "d-1", preview: "{\"c\":\"go\"}")
  claim(harness, "esc-1", scope_on("main", op_id(81)), action, wanted)

  // The shown record carries the part of the request the ceiling admits: the
  // environment variable, and not the sixty seconds.
  let shown = next_escalation(harness)
  assert shown.admitted == Some([home()])

  // The whole request is above the ceiling, so that answer is refused.
  send(
    harness,
    70,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: wanted,
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(70)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "approval ceiling of profile \"narrow\"")
  assert stored(harness, "esc-1").status == durable.Pending

  // A narrowed answer inside the ceiling is committed as it always was.
  send(
    harness,
    71,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [home()],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let _committed = next(harness)
  assert stored(harness, "esc-1").status == durable.Approved
}

// A path under a listed root can be a symlink whose target is outside it.
// The ceiling compares text, so the approval door asks the filesystem first:
// a grant whose path is not its own canonical path is refused naming the path,
// and the record stays pending. A real directory under the root is approved.
pub fn approve_through_a_symlink_under_the_profile_ceiling_is_refused_test() {
  let assert Ok(here) = simplifile.current_directory()
  let root = here <> "/build/ceiling-symlink-test"
  let _stale = simplifile.delete(root)
  let work = root <> "/work"
  let elsewhere = root <> "/elsewhere"
  let assert Ok(Nil) = simplifile.create_directory_all(work)
  let assert Ok(Nil) = simplifile.create_directory_all(elsewhere)
  let assert Ok(Nil) =
    simplifile.create_symlink(to: elsewhere, from: work <> "/link")
    as "a link under the root points outside it"
  let assert Ok(Nil) = simplifile.create_directory_all(work <> "/sub")

  let ceiling =
    approval_ceiling.Ceiling(..approval_ceiling.nothing(), writable_roots: [
      work,
    ])
  let harness =
    start_harness_adjusted(
      None,
      None,
      None,
      None,
      SettlingProvider,
      None,
      None,
      gateway.with_approval_ceiling(
        _,
        gateway.ApprovalCeiling(profile: "narrow", ceiling: ceiling),
      ),
    )
  subscribe(harness)
  let action =
    durable.Action(tool: "bash", digest: "d-1", preview: "{\"c\":\"go\"}")
  let wanted = [
    policy.GrantWritableRoot(work <> "/link"),
    policy.GrantWritableRoot(work <> "/sub"),
  ]
  claim(harness, "esc-1", scope_on("main", op_id(84)), action, wanted)

  // The shown record admits the real directory by its text and the link by
  // its text as well: the filesystem is asked only of an approval.
  assert next_escalation(harness).admitted == Some(wanted)

  send(
    harness,
    73,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [policy.GrantWritableRoot(work <> "/link")],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(73)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, work <> "/link")
  assert string.contains(message, "symlink")
  assert stored(harness, "esc-1").status == durable.Pending

  send(
    harness,
    74,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [policy.GrantWritableRoot(work <> "/sub")],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let _committed = next(harness)
  assert stored(harness, "esc-1").status == durable.Approved
  let assert Ok(Nil) = simplifile.delete(root)
}

/// One grant the ceiling can admit: an environment variable by name.
fn home() -> Grant {
  policy.GrantEnv("HOME")
}

/// With no ceiling on the profile, the same approval of the full request is
/// committed, which is how every session behaved before profiles had one.
pub fn approve_without_a_profile_ceiling_commits_the_full_request_test() {
  let harness = start_harness()
  subscribe(harness)
  let action =
    durable.Action(tool: "bash", digest: "d-1", preview: "{\"c\":\"go\"}")
  claim(harness, "esc-1", scope_on("main", op_id(82)), action, [wall(60)])

  // A record raised with no ceiling carries no admitted part.
  assert next_escalation(harness).admitted == None

  send(
    harness,
    72,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let _committed = next(harness)
  assert stored(harness, "esc-1").status == durable.Approved
}

/// A profile's limits reach the hub as one pair: its tool ceiling refuses an
/// `active_tools` change naming a tool above it, and its approval ceiling
/// refuses an approval outside it.
pub fn a_profiles_limits_reach_the_hub_test() {
  let ceiling =
    approval_ceiling.Ceiling(..approval_ceiling.nothing(), env: ["HOME"])
  let adjust = serve.with_profile_limits(
    _,
    Some(["grep"]),
    Some(#("narrow", ceiling)),
  )
  let harness =
    start_harness_adjusted(
      None,
      Some(tool_registry.built_in(None, None, None, None, None)),
      None,
      None,
      SettlingProvider,
      None,
      None,
      adjust,
    )
  subscribe(harness)
  send(
    harness,
    80,
    protocol.SetConfig(
      strand: Some("main"),
      config: json.Object([
        #("active_tools", json.Array([json.String("bash")])),
      ]),
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(80)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "above this session's tool ceiling")

  let action =
    durable.Action(tool: "bash", digest: "d-1", preview: "{\"c\":\"go\"}")
  claim(harness, "esc-1", scope_on("main", op_id(83)), action, [wall(60)])
  let _shown = next_escalation(harness)
  send(
    harness,
    81,
    protocol.Approve(
      escalation_id: "esc-1",
      grants: [wall(60)],
      action: "d-1",
      expected_seq: 0,
    ),
  )
  let envelope = next(harness)
  assert envelope.reply_to == Some(81)
  let assert protocol.ErrorEvent(code: "bad_request", message:, ..) =
    envelope.event
  assert string.contains(message, "approval ceiling of profile \"narrow\"")
  assert stored(harness, "esc-1").status == durable.Pending
}
