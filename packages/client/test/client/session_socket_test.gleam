//// Real v2 upgrades use the scripted gateway, never native effects. These
//// checks establish identity, original-gateway lifetime fencing and credited
//// fragments without legacy history reads. Native retirement is covered by
//// the separate real SQLite reader-failure integration test.

import broker/token
import client/daemon/domain as domain_service
import client/daemon/insight_door
import client/daemon/limits
import client/daemon/manager
import client/daemon/root
import client/daemon/server
import client/daemon/session_socket
import client/daemon/ui_sessions
import client/daemon/ui_socket
import client/daemon_server_test as wire
import client/deployment
import client/gateway
import client/gateway_test
import client/internal/ffi_os
import client/roster
import client/session_directory
import client/session_movers
import core/agency_limits
import core/clock
import core/codec
import core/entry
import core/ids
import core/json
import core/message
import core/register
import core/tx
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/system
import gleam/result
import gleam/string
import host/bootstrap
import mist
import runtime/api
import runtime/effects
import runtime/escalation
import runtime/writer
import storage/access
import storage/domain
import support/addresses
import support/internal/ffi_daemon_socket
import support/internal/ffi_memory
import support/internal/ffi_soak
import support/internal/ffi_ui_sessions
import support/internal/ffi_ws
import weft
import weft/poll
import weft/registry

// How long a read of one websocket frame waits, in milliseconds. A first frame
// follows the socket's admission (the permit transfer and the gateway attach)
// and the hub's capture, which reads storage, so it is several asynchronous
// hops and not one event-loop turn. The read returns as soon as bytes arrive,
// so a passing test never spends the bound.
const frame_ms = 20_000

// How long fixture setup and teardown wait, in milliseconds: the root's
// readiness, a session's assembly and the daemon's drain. Each ends when its
// work does.
const setup_ms = 30_000

/// Runs a real v2 listener with a scripted, native-effect-free resident session.
///
/// ## Examples
///
/// ```gleam
/// // fixture(fn(port, credential, session_id, epoch, harness) { check(...) })
/// ```
@internal
pub fn fixture(run) {
  fixture_with(
    gateway_test.reserved_fixture,
    fn(_, _) { Nil },
    fn(_, port, credential, id, epoch, harness) {
      run(port, credential, id, epoch, harness)
    },
  )
}

fn fixture_with(
  build: fn(ids.SessionId) -> gateway_test.Harness,
  drain_instance: fn(gateway_test.Harness, Int) -> Nil,
  run: fn(
    root.Root(gateway_test.Harness),
    Int,
    String,
    String,
    String,
    gateway_test.Harness,
  ) -> a,
) {
  fixture_serving(
    build,
    drain_instance,
    fn(daemon, request, attachment) {
      session_socket.upgrade(
        daemon,
        request,
        attachment,
        attachment.instance.hub,
      )
    },
    run,
  )
}

// Each adapter owns the same authenticated route and parser-permit transfer.
// A page adapter lets the memory fixture observe its actual socket process.
fn fixture_serving(
  build: fn(ids.SessionId) -> gateway_test.Harness,
  drain_instance: fn(gateway_test.Harness, Int) -> Nil,
  upgrade,
  run,
) {
  let directory =
    "build/test_db/session-socket-"
    <> bit_array.base16_encode(token.production_entropy()(8))
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "the wire fixture has a private state root"
  let assert Ok(daemon) =
    root.start(
      root.Config(directory, "Owner", 2, limits.defaults),
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, _, _directory) {
          let assert Ok(id) = ids.parse_session_id(record.id)
            as "reserved IDs are canonical"
          Ok(build(id))
        },
        drain: drain_instance,
        fatal: fn(_) { [] },
      ),
    )
    as "the daemon root starts without native effects"
  let assert Ok(ready) = root.ready(daemon, within: setup_ms)
    as "the root is ready"
  let assert Ok(credential) = root.listener_credential(daemon)
    as "the owner credential exists"
  let assert Ok(view) =
    manager.create_scoped(
      ready.registry,
      manager.Creation(
        "socket-fixture",
        ready.state_root,
        "socket",
        "",
        None,
        None,
        "",
        "",
        agency_limits.empty,
        None,
      ),
      directory: ready.sessions_directory,
      generator: ids.generator(clock.fixed(1_700_000_000_000), 981),
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "explicit creation is admitted"
  let assert poll.Answered(harness) =
    poll.until(within: setup_ms, every: 10, attempt: fn() {
      case manager.resolve(ready.registry, view.registration.id) {
        Ok(instance) -> poll.Done(instance)
        Error(_) -> poll.Retry
      }
    })
    as "the scripted runtime becomes resident"
  let config =
    server.Config(
      daemon,
      fn(_) { None },
      fn(_) { None },
      wire.refusing_strand_send,
      "",
      roster.fixed([]),
      [],
      session_directory.none(),
      session_movers.idle(),
      deployment.alone("nonode@nohost"),
      None,
      None,
      fn() {
        ids.generator(
          clock.from_function(ffi_os.system_time_ms),
          ffi_os.unique_positive_integer(),
        )
      },
      fn(request, attachment) { upgrade(daemon, request, attachment) },
      None,
      None,
      insight_door.off(),
      None,
    )
  let ports = process.new_subject()
  let assert Ok(listener) =
    mist.new(fn(request) { server.handle(config, request) })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ports, port) })
    |> mist.start
    as "one loopback listener serves the real adapter"
  process.unlink(listener.pid)
  let assert Ok(port) = process.receive(ports, within: setup_ms)
    as "the bound port arrives"

  // The body runs on its own task because a failed assertion kills the process
  // running it. The listener is unlinked, so on the eunit test process that
  // failure left the listener, the daemon root, its lock and the SQLite writer
  // lease alive for the rest of the VM, beside every later test. A task turns
  // that death into an outcome and lets the teardown below run either way.
  let daemon_watch = process.monitor(root.pid(daemon))
  let outcomes =
    weft.new([
      fn() {
        Ok(run(
          daemon,
          port,
          credential,
          view.registration.id,
          ready.epoch,
          harness,
        ))
      },
    ])
    |> weft.deadline(90_000)
    |> weft.start
  case root.shutdown(daemon, within: setup_ms) {
    Ok(Nil) | Error("daemon root is unavailable") -> Nil
    Error(reason) -> panic as reason
  }
  let assert Ok(retired) =
    process.new_selector()
    |> process.select_specific_monitor(daemon_watch, fn(down) { down })
    |> process.selector_receive(setup_ms)
    as "the original daemon monitor confirms retirement"
  assert retired.reason == process.Normal
    as "an already-closed daemon still needs a normal retirement witness"
  let _ = api.close(harness.runtime)
  process.kill(listener.pid)

  // The outcome is read only once every owner has retired, so a failing test
  // reports its own assertion rather than a teardown that never happened.
  let assert [weft.Completed(0, value)] = outcomes
    as "the fixture body ran to completion inside its own deadline"
  value
}

fn field(value, name) {
  let assert json.Object(fields) = value as "the wire value is an object"
  let assert Ok(value) = list.key_find(fields, name)
    as "the expected field exists"
  value
}

// One request, answered past whatever the hub pushed around it. That
// notices arrive at all is asserted on its own below; here they are noise,
// and `wire.reply` is where the reason lives. `within_ms` is forwarded
// unchanged, for the reason `wire.frame`'s own doc gives.
fn request(socket, id, command, body, within_ms within_ms: Int) {
  wire.reply(socket, id, command, body, within_ms:)
}

/// Collects a fixture transfer under an explicit finite credit budget.
///
/// `within_ms` is this call's own read budget and not a constant of this
/// module: an in-process fixture stays at `1000`, and a fixture attached to
/// the shipped daemon passes its own wider derivation. See `wire.frame`'s
/// doc for why the budget travels with the caller.
///
/// ## Examples
///
/// ```gleam
/// // session_socket_test.drain(socket, id, 0, [], 32, within_ms: frame_ms)
/// ```
@internal
pub fn drain(
  socket,
  snapshot_id,
  index,
  chunks,
  remaining,
  within_ms within_ms: Int,
) {
  assert remaining > 0 as "the fixture supplies a finite credit budget"
  let frame =
    request(
      socket,
      index + 2,
      "snapshot_next",
      json.Object([
        #("snapshot_id", json.String(snapshot_id)),
        #("index", json.Int(index)),
      ]),
      within_ms:,
    )
  assert string.byte_size(json.to_string(frame)) <= 65_536
  case field(frame, "event") {
    json.String("snapshot_chunk") ->
      drain(
        socket,
        snapshot_id,
        index + 1,
        [field(frame, "body"), ..chunks],
        remaining - 1,
        within_ms:,
      )
    json.String("snapshot_end") -> list.reverse(chunks)
    other ->
      panic as {
        "a credited transfer yields a chunk or its end, not "
        <> string.inspect(other)
      }
  }
}

/// Starts an independent server-codec subscription without a TUI decoder.
///
/// See `drain`'s doc for what `within_ms` means here: the caller's own read
/// budget, wide only where the caller actually pays for a real admission.
///
/// ## Examples
///
/// ```gleam
/// // session_socket_test.begin(socket, selected_session, within_ms: frame_ms)
/// ```
@internal
pub fn begin(socket, id, within_ms within_ms: Int) {
  let frame = wire.subscribe(socket, 1, id, within_ms:)
  let body = field(frame, "body")
  let assert json.String(snapshot_id) = field(body, "snapshot_id")
    as "begin identifies its transfer"
  #(body, snapshot_id)
}

/// Attaching a real socket must not copy unrelated resident effects into its hub.
pub fn authenticated_socket_does_not_retain_resident_effects_test() {
  let small = attachment_growth(0)
  let large = attachment_growth(8192)

  // Generated session and connection identities can differ in representation,
  // but thousands of unrelated list cells must not reach either callback.
  assert large <= small + 256
    as "socket authorization and reader failure retain identity, not effects"
}

fn attachment_growth(payload_size) {
  fixture_with(
    fn(id) {
      let harness = gateway_test.reserved_fixture(id)
      let payload = list.repeat(message.UserMessage([], 0, None), payload_size)
      let runtime = harness.runtime
      let hooks =
        effects.Hooks(..runtime.effects.hooks, run_start: fn(_) { payload })
      let inflated =
        api.Runtime(
          ..runtime,
          effects: effects.Effects(..runtime.effects, hooks:),
        )
      assert ffi_memory.flat_words(inflated) >= payload_size * 2
        as "the attachment instance really contains the unrelated payload"
      gateway_test.Harness(..harness, runtime: inflated)
    },
    fn(_, _) { Nil },
    fn(_, port, credential, id, _, harness) {
      let assert Ok(subject) = registry.lookup(harness.hub.name)
        as "the fixture hub is registered"
      let assert Ok(pid) = process.subject_owner(subject)
        as "the registered subject has an owner"
      let before = ffi_memory.flat_words(system.get_state(pid))
      let #(socket, _) =
        wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
      let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
      let _ = drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
      let after = ffi_memory.flat_words(system.get_state(pid))
      let _ = ffi_ws.tcp_close(socket)
      after - before
    },
  )
}

// The socket's handler survives admission. Its startup closure must not keep
// a second runtime after the phase has transferred custody to the component.
pub fn admitted_page_socket_releases_its_startup_runtime_test() {
  let #(small, small_hub, small_component) = page_socket_memory(0)
  let #(large, large_hub, large_component) = page_socket_memory(8192)
  io.println_error(
    "Page callback model words: "
    <> int.to_string(small_component)
    <> " -> "
    <> int.to_string(large_component),
  )
  assert large <= small + 65_536
    as "the serving socket releases its admission-only runtime capture"
  assert large_hub <= small_hub + 512
    as "the page's live authorization callback retains only its identities"
  assert large_component <= small_component + 4096
    as {
      "the component's retained callbacks exclude unrelated runtime hooks: "
      <> int.to_string(small_component)
      <> " -> "
      <> int.to_string(large_component)
    }
}

fn page_socket_memory(payload_size) {
  let socket_name = addresses.new()
  with_page_tickets(fn(tickets) {
    fixture_serving(
      fn(id) {
        let harness = gateway_test.reserved_fixture(id)
        let payload =
          list.repeat(message.UserMessage([], 0, None), payload_size)
        let runtime = harness.runtime
        let hooks =
          effects.Hooks(..runtime.effects.hooks, run_start: fn(_) { payload })
        let inflated =
          api.Runtime(
            ..runtime,
            effects: effects.Effects(..runtime.effects, hooks:),
          )
        assert ffi_memory.flat_words(inflated) >= payload_size * 2
          as "the resolved runtime really contains the unused hook payload"
        let #(operation, _) =
          ids.mint_op(ids.generator(clock.fixed(1_700_000_000_000), 981))
        assert list.length(inflated.effects.hooks.run_start(operation))
          == payload_size
          as "the payload stays available through its intended runtime hook"
        gateway_test.Harness(..harness, runtime: inflated)
      },
      fn(_, _) { Nil },
      fn(daemon, request, attachment) {
        let seen =
          server.PageGrant(
            ui_sessions.Grant(
              ui_sessions.Session(attachment.session_id),
              attachment.digest,
              attachment.principal.id,
              access.Observer,
              ui_sessions.OneSession,
              ui_sessions.Fresh,
              ui_sessions.Forgotten,
            ),
            None,
            "http://127.0.0.1",
            "key",
          )
        ui_socket.upgrade(
          daemon,
          request,
          server.Attachment(
            ..attachment,
            authority: access.Participant(access.Observer),
          ),
          attachment.instance.hub,
          fn() { Error("the memory fixture has no worktree") },
          tickets,
          fn() { Ok(60_000) },
          fn(_) {
            let assert Ok(_) = registry.register_self(socket_name)
              as "the fixture names only its own admitted socket"
            Nil
          },
          seen,
        )
      },
      fn(_, port, credential, id, _, harness) {
        let assert Ok(hub_subject) = registry.lookup(harness.hub.name)
          as "the fixture's original hub is registered"
        let assert Ok(hub_pid) = process.subject_owner(hub_subject)
          as "the hub subject has its original owner"
        let before = ffi_memory.flat_words(system.get_state(hub_pid))
        let attachments = gateway.attached(harness.hub)
        // Every measurement crosses a retryable first close, so the probe
        // cannot quietly regress to waiting on a socket that already ended.
        // The next attempt is the real authenticated adapter whose live
        // socket, component and gateway attachment we measure below.
        let first = process.new_subject()
        process.send(first, Nil)
        let #(socket, pid) =
          connected_page_socket(
            fn() {
              case process.receive(first, 0) {
                Ok(Nil) -> retrying_page_socket()
                Error(Nil) ->
                  wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws").0
              }
            },
            socket_name,
          )

        let assert poll.Answered(Nil) =
          poll.until(within: setup_ms, every: 10, attempt: fn() {
            case gateway.attached(harness.hub) == attachments + 1 {
              True -> poll.Done(Nil)
              False -> poll.Retry
            }
          })
          as "the page's own relay was admitted by the original gateway"
        let hub_growth =
          ffi_memory.flat_words(system.get_state(hub_pid)) - before

        // The component model retains the transport after admission. Measure
        // its callbacks without Lustre's independently changing render cache.
        let assert Ok(component_model) = ffi_memory.page_component_model(pid)
          as "the socket links exactly one Lustre component"
        let component_words = ffi_memory.flat_words(component_model)

        // The system message runs after the admission handler returns, so the
        // owned socket has entered Serving before its explicit fixture collection.
        let _ = system.get_state(pid)
        assert ffi_soak.garbage_collect(pid)
          as "only this fixture's socket completes a major collection"
        let assert Ok(bytes) =
          decode.run(
            ffi_soak.process_info(pid, atom.create("memory")),
            decode.at([1], decode.int),
          )
          as "the owned socket reports allocated process bytes"
        let closed = process.monitor(pid)
        let _ = ffi_ws.tcp_close(socket)
        let assert Ok(_) =
          process.new_selector()
          |> process.select_specific_monitor(closed, fn(down) { down })
          |> process.selector_receive(setup_ms)
          as "closing the fixture client retires its socket"
        let assert poll.Answered(Nil) =
          poll.until(within: setup_ms, every: 10, attempt: fn() {
            case gateway.attached(harness.hub) == attachments {
              True -> poll.Done(Nil)
              False -> poll.Retry
            }
          })
          as "the page's relay releases its gateway attachment after close"
        #(bytes, hub_growth, component_words)
      },
    )
  })
}

// A page can miss Lustre's initializer budget and close with 4000 before it
// registers. Like the browser, this probe opens a fresh connection after that
// close. A final close, malformed frame or failed read still fails the test.
// Reading the first mount header also witnesses that registration completed;
// memory measurement does not need to consume the rendered mount itself.
fn connected_page_socket(connect, socket_name) {
  let assert poll.Answered(connected) =
    poll.until(within: setup_ms, every: 500, attempt: fn() {
      let socket = connect()
      let assert Ok(header) = ffi_ws.tcp_receive(socket, 2, frame_ms)
        as "the page sends its mount or an explicit close"
      case header {
        <<0x81, _>> -> {
          let assert Ok(pid) = addresses.owner(socket_name)
            as "a mounted component registered its serving socket"
          poll.Done(#(socket, pid))
        }
        <<0x88, size>> -> {
          let assert Ok(<<4000:16, _:bytes>>) =
            ffi_ws.tcp_receive(socket, size, frame_ms)
            as "only a retryable page close permits another admission"
          let _ = ffi_ws.tcp_close(socket)
          poll.Retry
        }
        _ -> panic as "the first page frame is a mount or retryable close"
      }
    })
    as "a fresh page admission starts within the fixture setup deadline"
  connected
}

// The failed attempt is a real passive TCP peer carrying the same close as
// the page socket. Its successor still goes through the real authenticated
// upgrade; the probe sends neither a browser event nor a session command.
fn retrying_page_socket() {
  let assert Ok(listener) =
    ffi_ws.tcp_listen(0, [ffi_ws.Binary, ffi_ws.Active(False)])
    as "the retry fixture binds its own ephemeral listener"
  let assert Ok(port) = ffi_ws.tcp_port(listener)
    as "the retry fixture knows its bound port"
  let assert Ok(socket) =
    ffi_daemon_socket.connect(
      #(127, 0, 0, 1),
      port,
      [ffi_ws.Binary, ffi_ws.Active(False)],
      setup_ms,
    )
    as "the retry fixture connects its passive client"
  let assert Ok(peer) = ffi_ws.tcp_accept(listener, setup_ms)
    as "the retry fixture accepts its own connection"
  assert ffi_daemon_socket.send(peer, <<0x88, 2, 4000:16>>) == Ok(Nil)
    as "the failed attempt carries the daemon's retryable close"
  let _ = ffi_ws.tcp_close(peer)
  let _ = ffi_ws.tcp_close(listener)
  socket
}

// The HTTP upgrader exits normally, which cannot retire a linked ticket
// service. This fixture owns it through both successful and failing bodies.
fn with_page_tickets(run) {
  let assert Ok(tickets) =
    ui_sessions.start(ui_sessions.Settings(
      now: bootstrap.monotonic_time_ms,
      wall: bootstrap.system_time_ms,
      entropy: token.production_entropy(),
      ticket_ms: ui_sessions.ticket_ms,
      device_ms: ui_sessions.device_ms,
      session_ms: ui_sessions.session_ms,
    ))
    as "the page's own ticket service starts"
  let pid = ffi_ui_sessions.pid(tickets)
  let watch = process.monitor(pid)

  // Sixty seconds includes the inner fixture's forty-second body and its
  // two five-second daemon retirement waits before this owner cleans up.
  let outcomes =
    weft.new([fn() { Ok(run(tickets)) }])
    |> weft.deadline(60_000)
    |> weft.start
  process.unlink(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(setup_ms)
    as "the fixture's ticket service exits before its outcome is reported"
  let assert [weft.Completed(0, value)] = outcomes
    as "the page fixture completed with its ticket service already retired"
  value
}

pub fn admission_slower_than_the_initializer_budget_still_serves_test() {
  fixture(fn(port, credential, id, _, harness) {
    let assert Ok(subject) = registry.lookup(harness.hub.name)
      as "the original gateway subject is available"
    let assert Ok(pid) = process.subject_owner(subject)
      as "the subject names the original actor"

    // The injected delay is the point of this test. mist starts every
    // websocket process with a 500 ms initializer budget and kills the process
    // and its socket when that budget is missed, so an authenticated attach
    // answered in 800 ms — well inside its own five second budget, and the
    // kind of pause a loaded runner produces — used to reach the client as an
    // abrupt close rather than a session. Suspending the hub makes that pause
    // exact instead of load-dependent.
    let assert True = suspend_gateway(pid) as "block gateway admission"
    let #(socket, response) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    assert string.contains(response, "101 Switching Protocols")
    process.sleep(800)
    let assert True = resume_gateway(pid)
      as "release the original gateway before assertions"

    // A served frame is the assertion: the socket outlived a slow admission
    // and is attached to the gateway that answered late, so its subscribe was
    // answered with a real transfer rather than a closed socket.
    let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    assert snapshot_id != ""
    ffi_ws.tcp_close(socket)
  })
}

pub fn coalesced_socket_frames_cannot_queue_multiple_gateway_requests_test() {
  fixture(fn(port, credential, id, _, harness) {
    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let assert Ok(subject) = registry.lookup(harness.hub.name)
      as "the original gateway subject is available"
    let assert Ok(pid) = process.subject_owner(subject)
      as "the subject names the original actor"
    let assert True = suspend_gateway(pid) as "block gateway admission"
    let text =
      json.to_string(
        json.Object([
          #("v", json.Int(2)),
          #("id", json.Int(2)),
          #("cmd", json.String("snapshot_next")),
          #(
            "body",
            json.Object([
              #("snapshot_id", json.String(snapshot_id)),
              #("index", json.Int(0)),
            ]),
          ),
        ]),
      )
    let bytes = bit_array.from_string(text)
    let size = bit_array.byte_size(bytes)
    let frame = case size < 126 {
      True -> <<0x81, 1:1, size:7, 0:32, bytes:bits>>
      False -> <<0x81, 0xfe, size:16, 0:32, bytes:bits>>
    }
    assert ffi_daemon_socket.send(
        socket,
        bit_array.concat(list.repeat(frame, 100)),
      )
      == Ok(Nil)
    let ready =
      poll.until(within: setup_ms, every: 10, attempt: fn() {
        case queued_gateway_requests(pid) {
          0 -> poll.Retry
          count -> poll.Done(count)
        }
      })
    process.sleep(50)
    let retained = queued_gateway_requests(pid)
    let assert True = resume_gateway(pid)
      as "release the original gateway before assertions"
    assert ready == poll.Answered(1)
    assert retained == 1
    let response = wire.frame(socket, within_ms: frame_ms)
    assert field(response, "event") == json.String("snapshot_chunk")
    ffi_ws.tcp_close(socket)
  })
}

fn queued_gateway_requests(pid) {
  let assert Ok(messages) =
    decode.run(
      gateway_process_info(pid, atom.create("messages")),
      decode.at([1], decode.list(decode.dynamic)),
    )
    as "the stalled gateway mailbox is inspectable"
  list.count(messages, fn(message) {
    decode.run(message, decode.at([1, 0], decode.dynamic))
    == Ok(atom.to_dynamic(atom.create("request")))
  })
}

@external(erlang, "erlang", "process_info")
fn gateway_process_info(pid: process.Pid, item: atom.Atom) -> Dynamic

@external(erlang, "erlang", "suspend_process")
fn suspend_gateway(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_gateway(pid: process.Pid) -> Bool

fn decoded_record(chunks, record_id) {
  let bytes =
    chunks
    |> list.filter(fn(chunk) {
      field(chunk, "record_id") == json.String(record_id)
    })
    |> list.map(fn(chunk) {
      let assert json.String(data) = field(chunk, "data")
        as "fragment data is base64"
      let assert Ok(bytes) = bit_array.base64_decode(data)
        as "fragment data decodes"
      bytes
    })
    |> bit_array.concat
  let assert Ok(text) = bit_array.to_string(bytes)
    as "the complete record is UTF-8"
  let assert Ok(value) = json.parse(text) as "the complete record is JSON"
  value
}

fn insert_entry(harness: gateway_test.Harness, seed, text) {
  let #(id, _) =
    ids.mint_entry(ids.generator(clock.fixed(1_700_000_000_001), seed))
  let row =
    entry.CustomEntry(id, None, 0, 0, "wire-test", Some(json.String(text)))
  let assert Ok(commit) =
    writer.commit(harness.runtime.tree.writer, tx.Tx([tx.InsertEntry(row)], []))
    as "the immutable fixture entry commits"
  #(id, commit.first_seq)
}

pub fn exact_escalation_resolution_captures_author_without_prefix_neighbors_test() {
  fixture(fn(port, credential, id, _, harness) {
    let pending =
      escalation.raised(
        "esc-1",
        json.Object([]),
        action: None,
        scope: None,
        at: 1,
      )
    let assert Ok(_) =
      writer.commit(
        harness.runtime.tree.writer,
        tx.Tx(
          [
            tx.SetRegister(
              register.FactCustom,
              escalation.register_key(pending.id),
              register.value(escalation.encode(pending)),
            ),
          ],
          [],
        ),
      )
      as "the pending question commits"
    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(initial, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let initial_metadata =
      drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
      |> decoded_record("metadata")
    let assert json.Array(initial_cells) = field(initial_metadata, "cells")
      as "the pending question is in the coherent cut"
    assert list.any(initial_cells, fn(cell) {
      field(cell, "key") == json.String("escalation/esc-1")
    })

    // Only metadata changes. The resolved row and its neighboring pending key
    // must not be confused by the exact lookup that follows reconciliation.
    let author = message.Origin("bob", "Bob")
    let decided = escalation.reject(pending, Some(author))
    let neighbor =
      escalation.raised(
        "esc-1-neighbor",
        json.Object([]),
        action: None,
        scope: None,
        at: 1,
      )
    let assert Ok(commit) =
      writer.commit(
        harness.runtime.tree.writer,
        tx.Tx(
          [
            tx.SetRegister(
              register.FactCustom,
              escalation.register_key(decided.id),
              register.value(escalation.encode(decided)),
            ),
            tx.SetRegister(
              register.FactCustom,
              escalation.register_key(neighbor.id),
              register.value(escalation.encode(neighbor)),
            ),
          ],
          [],
        ),
      )
      as "resolution and a prefix neighbor commit without new entries"
    let caught =
      request(
        socket,
        60,
        "catch_up",
        json.Object([#("from_seq", field(initial, "next_seq"))]),
        within_ms: frame_ms,
      )
    let assert json.String(catch_id) =
      field(field(caught, "body"), "snapshot_id")
      as "metadata-only changes still start reconciliation"
    let metadata =
      drain(socket, catch_id, 0, [], 20, within_ms: frame_ms)
      |> decoded_record("metadata")
    let assert json.Array(pending_cells) = field(metadata, "cells")
      as "the next coherent cut contains current pending questions"
    assert !list.any(pending_cells, fn(cell) {
      field(cell, "key") == json.String("escalation/esc-1")
    })
    assert list.any(pending_cells, fn(cell) {
      field(cell, "key") == json.String("escalation/esc-1-neighbor")
    })

    let resolved =
      request(
        socket,
        70,
        "escalations_get",
        json.Object([
          #("ids", json.Array([json.String("esc-1"), json.String("missing")])),
        ]),
        within_ms: frame_ms,
      )
    let body = field(resolved, "body")
    assert field(body, "window") == json.String("escalations")
    let assert json.String(resolution_id) = field(body, "snapshot_id")
      as "exact lookup uses the same credit protocol"
    let metadata =
      drain(socket, resolution_id, 0, [], 20, within_ms: frame_ms)
      |> decoded_record("metadata")
    assert field(metadata, "missing") == json.Array([json.String("missing")])
    let assert json.Array([cell]) = field(metadata, "cells")
      as "the prefix neighbor is not part of the exact query"
    assert field(cell, "seq") == json.Int(commit.first_seq)
    let assert Ok(record) = escalation.decode(field(cell, "value"))
      as "the exact raw payload retains its resolution author"
    assert record.status == escalation.Rejected
    assert record.origin == Some(author)

    // A child's request on another orchestrator lives under
    // `remote-escalation/`, and the id the client holds for it is the
    // orchestrator and the box's identity. The same lookup finds it there and
    // still reports an id with no register in either namespace as missing.
    let assert Ok(remote_commit) =
      writer.commit(
        harness.runtime.tree.writer,
        tx.Tx(
          [
            tx.SetRegister(
              register.FactCustom,
              "remote-escalation/box/esc-r",
              register.value(
                json.Object([#("escalation_id", json.String("box/esc-r"))]),
              ),
            ),
          ],
          [],
        ),
      )
      as "the remote request commits"
    let remote =
      request(
        socket,
        80,
        "escalations_get",
        json.Object([
          #(
            "ids",
            json.Array([json.String("box/esc-r"), json.String("box/none")]),
          ),
        ]),
        within_ms: 1000,
      )
    let assert json.String(remote_id) =
      field(field(remote, "body"), "snapshot_id")
      as "a remote id uses the same exact lookup"
    let metadata =
      drain(socket, remote_id, 0, [], 20, within_ms: 1000)
      |> decoded_record("metadata")
    assert field(metadata, "missing") == json.Array([json.String("box/none")])
    let assert json.Array([remote_cell]) = field(metadata, "cells")
      as "only the remote register answers"
    assert field(remote_cell, "key")
      == json.String("remote-escalation/box/esc-r")
    assert field(remote_cell, "seq") == json.Int(remote_commit.first_seq)
    ffi_ws.tcp_close(socket)
  })
}

pub fn decided_escalations_return_the_newest_decided_questions_only_test() {
  fixture(fn(port, credential, id, _, harness) {
    let author = message.Origin("bob", "Bob")
    let commit_record = fn(record: escalation.Escalation) {
      let assert Ok(_) =
        writer.commit(
          harness.runtime.tree.writer,
          tx.Tx(
            [
              tx.SetRegister(
                register.FactCustom,
                escalation.register_key(record.id),
                register.value(escalation.encode(record)),
              ),
            ],
            [],
          ),
        )
        as "the escalation commits"
      Nil
    }
    let raised = fn(name) {
      escalation.raised(name, json.Object([]), action: None, scope: None, at: 1)
    }
    commit_record(raised("still-waiting"))
    commit_record(escalation.approve(raised("allowed"), [], Some(author)))
    list.each(numbers(1, 18), fn(index) {
      commit_record(escalation.reject(
        raised("denied-" <> int.to_string(index)),
        Some(author),
      ))
    })

    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let _ = drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
    let decided =
      request(
        socket,
        80,
        "escalations_decided",
        json.Object([]),
        within_ms: frame_ms,
      )
    let body = field(decided, "body")
    assert field(body, "window") == json.String("decided")
    let assert json.String(decided_id) = field(body, "snapshot_id")
      as "the decided read uses the same credit protocol"
    let metadata =
      drain(socket, decided_id, 0, [], 20, within_ms: frame_ms)
      |> decoded_record("metadata")
    let assert json.Array(cells) = field(metadata, "cells")
      as "the decided cells are listed"
    assert list.length(cells) == 16
    let keys = list.map(cells, fn(cell) { field(cell, "key") })
    assert !list.contains(keys, json.String("escalation/still-waiting"))
      as "a pending question is not a decision"
    assert list.contains(keys, json.String("escalation/denied-18"))
      as "the newest decision is kept"
    assert !list.contains(keys, json.String("escalation/allowed"))
      as "the oldest decisions fall outside the sixteen"
    assert field(metadata, "missing") == json.Array([])
    let sequences =
      list.map(cells, fn(cell) {
        let assert json.Int(seq) = field(cell, "seq") as "each cell has a seq"
        seq
      })
    assert sequences == list.sort(sequences, int.compare)
      as "cells arrive oldest first"
    let assert Ok(record) =
      escalation.decode(field(
        list.find(cells, fn(cell) {
          field(cell, "key") == json.String("escalation/denied-18")
        })
          |> result.unwrap(json.Null),
        "value",
      ))
      as "the raw payload keeps the resolution author"
    assert record.origin == Some(author)
    ffi_ws.tcp_close(socket)
  })
}

pub fn real_metadata_and_large_entry_are_fragmented_without_legacy_reads_test() {
  fixture(fn(port, credential, id, _, harness) {
    let metadata_text = string.repeat("m", 100_000)
    let assert Ok(_) =
      writer.commit(
        harness.runtime.tree.writer,
        tx.Tx(
          [
            tx.SetRegister(
              register.FactCustom,
              "client/large-fixture",
              register.value(json.String(metadata_text)),
            ),
          ],
          [],
        ),
      )
      as "metadata exceeds one observer frame"
    let text = string.repeat("entry", 60_000)
    let #(entry_id, _) = insert_entry(harness, 818, text)
    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let chunks = drain(socket, snapshot_id, 0, [], 100, within_ms: frame_ms)
    let metadata = decoded_record(chunks, "metadata")
    let assert json.Array(cells) = field(metadata, "cells")
      as "metadata retains coherent cells"
    assert list.any(cells, fn(cell) {
      field(cell, "key") == json.String("client/large-fixture")
      && field(cell, "value") == json.String(metadata_text)
    })
    let assert Ok(entry.CustomEntry(data: Some(json.String(decoded)), ..)) =
      codec.decode_entry(decoded_record(
        chunks,
        ids.entry_id_to_string(entry_id),
      ))
      as "large records reassemble through the core decoder"
    assert decoded == text
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn writes_during_transfer_wait_for_credited_reconciliation_test() {
  fixture(fn(port, credential, id, _, harness) {
    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(body, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let assert json.Int(next_seq) = field(body, "next_seq")
      as "the cut names its first unseen sequence"
    let #(entry_id, seq) = insert_entry(harness, 819, "after cut")
    assert seq == next_seq

    // The commit is announced — that is what `protocol-change/018` added —
    // but what is announced is a notice. The record behind it still waits
    // for credit, which is the property this test is about and the reason
    // the notice was chosen over an inline push.
    let notice = wire.frame(socket, within_ms: frame_ms)
    assert field(notice, "event") == json.String("committed")
    assert field(notice, "seq") == json.Int(seq)
    let assert Error(_) = ffi_ws.tcp_receive(socket, 1, 50)
      as "without credit no live payload enters the socket"
    let initial = drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
    assert !list.any(initial, fn(chunk) {
      field(chunk, "record_id") == json.String(ids.entry_id_to_string(entry_id))
    })
    let response =
      request(
        socket,
        100,
        "catch_up",
        json.Object([#("from_seq", json.Int(next_seq))]),
        within_ms: frame_ms,
      )
    let assert json.String(snapshot_id) =
      field(field(response, "body"), "snapshot_id")
      as "catch-up owns a new fixed cut"
    let caught_up = drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
    let assert Ok(entry.CustomEntry(seq: observed, ..)) =
      codec.decode_entry(decoded_record(
        caught_up,
        ids.entry_id_to_string(entry_id),
      ))
      as "the first entry at old next_seq must not be skipped"
    assert observed == seq
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

/// The transport half of `protocol-change/018`: a frame the hub decided to
/// send while this socket had nothing outstanding is actually written, and
/// having written it does not disturb the request that follows.
///
/// Both writes happen on the websocket process, so what this proves is
/// that the second one is still correlated: the notice carries no
/// `reply_to`, the catch-up that follows carries its own.
pub fn a_pushed_frame_is_written_and_leaves_the_next_reply_intact_test() {
  fixture(fn(port, credential, id, _, harness) {
    let #(socket, _) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    let #(_body, snapshot_id) = begin(socket, id, within_ms: frame_ms)
    let #(_entry_id, seq) = insert_entry(harness, 820, "pushed")

    let notice = wire.frame(socket, within_ms: frame_ms)
    assert field(notice, "v") == json.Int(2)
    assert field(notice, "event") == json.String("committed")
    assert field(notice, "seq") == json.Int(seq)
    assert field(field(notice, "body"), "strand") == json.String("main")
    let assert json.Object(fields) = notice as "the notice is an object"
    assert list.key_find(fields, "reply_to") == Error(Nil)
      as "a pushed frame answers no command"

    // The transfer this socket had open before the push is still its own,
    // and its credits are still answered in order.
    assert drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms) != []
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn real_session_upgrade_carries_authoritative_identity_test() {
  fixture(fn(port, credential, id, epoch, _) {
    let #(socket, headers) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    assert string.contains(headers, "101 Switching Protocols")
    let metadata = wire.subscribe(socket, 1, id, within_ms: frame_ms)
    assert field(metadata, "v") == json.Int(2)
    assert field(metadata, "event") == json.String("snapshot_begin")
    let body = field(metadata, "body")
    assert field(body, "session_id") == json.String(id)
    assert field(body, "epoch") == json.String(epoch)
    assert field(body, "role") == json.String("owner")
    assert field(field(body, "origin"), "name") == json.String("Owner")
    let assert json.String(snapshot_id) = field(body, "snapshot_id")
      as "transfer identity is present"
    let chunks = drain(socket, snapshot_id, 0, [], 20, within_ms: frame_ms)
    assert chunks != []
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn original_gateway_death_closes_real_socket_test() {
  fixture(fn(port, credential, id, _, harness) {
    let #(socket, headers) =
      wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
    assert string.contains(headers, "101 Switching Protocols")
    let _ = wire.subscribe(socket, 1, id, within_ms: frame_ms)
    // The test host attachment exposes no restartable network handle. Killing
    // this original actor must terminate the upgraded connection immediately.
    let assert Ok(subject) = registry.lookup(harness.hub.name)
      as "the original hub is registered"
    let assert Ok(pid) = process.subject_owner(subject)
      as "the original gateway owns its subject"
    process.kill(pid)
    let assert Ok(<<0x88, size>>) = ffi_ws.tcp_receive(socket, 2, frame_ms)
      as "original gateway death sends the socket's close frame"
    assert size <= 125
    case size {
      0 -> Nil
      _ -> {
        let assert Ok(_) = ffi_ws.tcp_receive(socket, size, frame_ms)
          as "the bounded close payload arrives"
        Nil
      }
    }
    let assert Error(_) = ffi_ws.tcp_receive(socket, 1, 1000)
      as "the original socket is closed, not retargeted by name"
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

/// Real authenticated delivery must finish before root shutdown kills sockets.
pub fn daemon_drain_writes_held_input_before_socket_teardown_test() {
  fixture_with(
    gateway_test.parked_reserved_fixture,
    fn(harness, within) {
      let deadline = bootstrap.monotonic_time_ms() + within
      gateway.drain_held_within(harness.hub, within)
      api.drain(harness.runtime, deadline - bootstrap.monotonic_time_ms())
    },
    fn(daemon, port, credential, id, _, _) {
      let #(socket, response) =
        wire.connect(port, credential, "/v2/sessions/" <> id <> "/ws")
      assert string.contains(response, "101 Switching Protocols")
      let #(_, snapshot_id) = begin(socket, id, within_ms: frame_ms)
      let _snapshot = drain(socket, snapshot_id, 0, [], 32, within_ms: frame_ms)
      let opened =
        request(
          socket,
          101,
          "prompt",
          json.Object([
            #("strand", json.String("main")),
            #("text", json.String("open")),
          ]),
          within_ms: frame_ms,
        )
      assert field(opened, "event") == json.String("mutation_outcome")
      let held =
        request(
          socket,
          102,
          "follow_up",
          json.Object([
            #("strand", json.String("main")),
            #("text", json.String("return over the socket")),
          ]),
          within_ms: frame_ms,
        )
      assert field(field(held, "body"), "status") == json.String("queued")

      // Shutdown returns only after the original custody witness retires. The
      // peer reads afterward, so queued Push messages killed with the socket
      // cannot accidentally satisfy this assertion.
      assert root.shutdown(daemon, within: setup_ms) == Ok(Nil)
      let returned =
        poll.until(within: setup_ms, every: 10, attempt: fn() {
          let frame = wire.frame(socket, within_ms: frame_ms)
          case field(frame, "event") {
            json.String("held_input_returned") ->
              poll.Done(field(frame, "body"))
            _ -> poll.Retry
          }
        })
      let assert poll.Answered(body) = returned
        as "the complete held input was written before the socket closed"
      assert field(body, "text") == json.String("return over the socket")
      ffi_ws.tcp_close(socket)
    },
  )
}

// The integers from `first` to `last`, inclusive.
fn numbers(first: Int, last: Int) -> List(Int) {
  list.repeat(0, last - first + 1)
  |> list.index_map(fn(_, index) { first + index })
}
