//// The feed of tool calls through the real parts: a session as the daemon assembles
//// it, and the daemon's start and its control socket (protocol-change/164).

import broker/token
import client/call_feed
import client/call_tap
import client/catalog
import client/codemode_live_test
import client/daemon/main
import client/daemon/manager
import client/daemon/root
import client/daemon/ui_socket
import client/daemon_server_test as wire
import client/internal/instance_host as host
import client/internal/instance_owner as custody
import client/owned_assembly_test
import client/serve
import core/agency_limits
import core/clock
import core/ids
import core/json
import core/message
import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/response
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import mist
import provider/http
import provider/secret
import runtime/api
import session_view/operator
import simplifile
import storage/access
import storage/catalogue
import support/provider as provider_test
import support/provider_http
import telemetry/log
import weft/poll

const held = "hunter2-hunter2"

// --- a session ----------------------------------------------------------------

/// A model that reads a file named by a secret, asks for a tool there is none of,
/// and ends the turn.
fn script(request: http.HttpRequest, events) -> Nil {
  process.send(
    events,
    http.ResponseStatus(200, [#("content-type", "text/event-stream")]),
  )
  let results = list.length(string.split(request.body, "\"tool_result\"")) - 1
  let #(content, reason) = case results {
    0 -> #(call("c1", "fs_read", held), "tool_use")
    1 -> #(call("c2", "no_such_tool", "x"), "tool_use")
    _ -> #(
      sse(
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"done\"}}",
      ),
      "end_turn",
    )
  }

  [
    sse(
      "{\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"test\",\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}",
    ),
    content,
    sse("{\"type\":\"content_block_stop\",\"index\":0}"),
    sse(
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\""
      <> reason
      <> "\"},\"usage\":{\"output_tokens\":1}}",
    ),
    sse("{\"type\":\"message_stop\"}"),
  ]
  |> string.concat
  |> bit_array.from_string
  |> http.ResponseChunk
  |> process.send(events, _)
  process.send(events, http.ResponseEnd)
}

/// One server-sent event. Its name is the `type` of its data.
fn sse(data: String) -> String {
  let assert Ok(json.Object(fields)) = json.parse(data) as "the fixture is JSON"
  let assert Ok(json.String(name)) = list.key_find(fields, "type")
    as "the fixture has a type"
  "event: " <> name <> "\ndata: " <> data <> "\n\n"
}

/// A call of a tool with a path.
fn call(id: String, name: String, path: String) -> String {
  let input = json.to_string(json.Object([#("path", json.String(path))]))
  sse(
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\""
    <> id
    <> "\",\"name\":\""
    <> name
    <> "\",\"input\":{}}}",
  )
  <> sse(
    json.to_string(
      json.Object([
        #("type", json.String("content_block_delta")),
        #("index", json.Int(0)),
        #(
          "delta",
          json.Object([
            #("type", json.String("input_json_delta")),
            #("partial_json", json.String(input)),
          ]),
        ),
      ]),
    ),
  )
}

pub fn an_assembled_session_writes_down_every_call_and_no_secret_test() {
  let seen = process.new_subject()
  let base = owned_assembly_test.settings()
  let settings =
    serve.Settings(
      ..base,
      session_id: "watched-session",
      secrets: secret.from_list([#("VAULT", held)]),
      tool_feed: Some(
        call_tap.Source(
          note: fn(record) {
            process.send(seen, record)
            Ok(Nil)
          },
          secret_names: ["VAULT"],
        ),
      ),
      gateway: catalog.gateway(
        base.catalog,
        transport: provider_test.transport(script),
        secrets: secret.from_list([#("UNUSED", "fixture-only")]),
        clock: clock.fixed(at: 0),
      ),
    )
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 9))
  let results = process.new_subject()
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        serve.assemble_owned(settings, id, log.discard(), owner)
      },
      fatal: serve.instance_children,
      results:,
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
    as "ownership is prepared"
  host.begin(prepared)
  let assert Ok(Ok(instance)) = process.receive(results, 20_000)
    as "the session assembles"

  let said =
    message.UserMessage(
      content: [message.UserText(text: "go", text_signature: None)],
      timestamp: 0,
      origin: None,
    )
  let assert Ok(op) = api.prompt(instance.runtime, [said]) as "the turn starts"
  let assert Ok(_) = api.await_result(instance.runtime, op, within_ms: 30_000)
    as "the turn ends"
  assert host.close(prepared, within_ms: 20_000) == custody.Closed

  // The read began and ended, and the call of the tool that isn't there was
  // refused. The secret the model wrote is in none of it.
  let assert [begun, ended, refused] = drained(seen) as "three records"
  assert string.contains(begun, "\"event\":\"started\"")
  assert string.contains(begun, "\"session\":\"watched-session\"")
  assert string.contains(begun, "\"path\\\":\\\"<redacted>")
  assert string.contains(ended, "\"event\":\"finished\"")
  assert string.contains(refused, "\"event\":\"refused\"")
  assert string.contains(refused, "no_such_tool")
  assert !string.contains(begun <> ended <> refused, held)
}

fn drained(seen: process.Subject(String)) -> List(String) {
  case process.receive(seen, 0) {
    Ok(one) -> [one, ..drained(seen)]
    Error(Nil) -> []
  }
}

// --- the daemon ---------------------------------------------------------------

fn here() -> String {
  let assert Ok(directory) = simplifile.current_directory()
    as "the package directory is known"
  directory
}

/// Where a daemon of a test lives and what it runs with.
type Place {
  Place(path: String, helper: String, flags: List(String))
}

fn place() -> Place {
  let path =
    "build/test_db/tool-feed-"
    <> bit_array.base16_encode(token.production_entropy()(8))
  let assert Ok(Nil) = bootstrap.ensure_private_directory(path)
    as "the directory is made"
  Place(path:, helper: here() <> "/../sandbox/loom-exec", flags: [])
}

/// A daemon started from a file with these lines, as `loomd` starts it.
fn prepared(lines: String) {
  prepared_at(place(), lines)
}

fn prepared_at(place: Place, lines: String) {
  let Place(path:, helper:, flags:) = place
  let file = path <> "/loom.toml"
  assert simplifile.write(file, lines) == Ok(Nil)
  let assert Ok(config) =
    main.parse([
      "--state-dir",
      path <> "/state",
      "--config",
      file,
      "--helper",
      helper,
      ..flags
    ])
    as "the flags are read"
  #(config, main.prepare_startup(config, log.discard()))
}

fn digest_of(credential: String) -> access.Digest {
  let assert Ok(digest) =
    credential
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the digest is valid"
  digest
}

/// Gives a new member a credential.
fn member(ready: root.Ready(serve.Resident), id: String, credential: String) {
  let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
    as "the catalogue opens"
  let assert Ok(_) = access.create_member(store, id, id, digest_of(credential))
    as "the member is made"
  Nil
}

fn ask(after: Int, feed: String) -> json.JsonValue {
  json.Object([#("feed", json.String(feed)), #("after", json.Int(after))])
}

pub fn the_named_member_reads_the_feed_and_the_owner_does_not_test() {
  let #(_, started) = prepared("[tool_feed]\nprincipal = \"watcher\"\n")
  let assert Ok(#(config, daemon)) = started as "the daemon starts"
  let assert Some(journal) = config.tool_feed.journal as "the journal is open"
  assert call_feed.note(journal, "{\"n\":1}") == Ok(Nil)
  let assert Ok(serving) =
    main.listen(config, daemon, fn(_, _) {
      response.new(501)
      |> response.set_body(mist.Bytes(bytes_tree.from_string("unused")))
    })
    as "the daemon listens"
  let assert Ok(owner) = root.listener_credential(daemon) as "the owner's own"
  let watcher = string.repeat("a", 64)
  let other = string.repeat("b", 64)
  member(serving.ready, "watcher", watcher)
  member(serving.ready, "other", other)
  let asks = fn(credential, body) {
    let #(socket, _) =
      wire.connect(serving.listener.port, credential, "/v2/control")
    json.to_string(wire.reply(socket, 1, "tools.calls", body, 2000))
  }

  // An owner who could read could empty the feed before its reader came.
  assert string.contains(asks(owner, ask(0, "")), "forbidden")
  assert string.contains(asks(other, ask(0, "")), "forbidden")

  let page = asks(watcher, ask(0, ""))
  assert string.contains(page, "\"seq\":1")
  assert string.contains(page, "\"call\":{\"n\":1}")

  // The refused reads deleted nothing, and the reader's own word does.
  let assert Ok(call_feed.Page(name:, ..)) =
    call_feed.read(journal, name: "", after: 0)
    as "the journal has a name"
  assert string.contains(asks(watcher, ask(1, name)), "\"items\":[]")
  assert string.contains(asks(watcher, ask(9, name)), "bad_request")
  let assert Ok(call_feed.Page(records: [], ..)) =
    call_feed.read(journal, name: "", after: 0)
    as "what was confirmed is gone"

  assert root.shutdown(daemon, within: 5000) == Ok(Nil)
}

pub fn a_session_the_daemon_opens_is_in_the_feed_test() {
  // The session is told nothing about the feed. That it is recorded comes from the
  // daemon alone. The secrets here are the provider's key and one that only the
  // daemon uses, and the model writes both. The second is only in the environment, and
  // `PATH` stands in for it because every machine has one.
  let assert Ok(own) = secret.lookup(secret.env(), "PATH")
    as "the environment has a path"
  let #(seen, report) =
    provider_http.with_watched_server(
      [
        provider_http.ToolUseExchange(
          "go",
          "c1",
          "fs_read",
          json.Object([
            #("path", json.String(provider_http.dummy_key <> " " <> own)),
          ]),
        ),
        provider_http.ComputedExchange(
          provider_http.AwaitAnyToolResult("c1"),
          fn(_) { provider_http.ReplyText("done") },
        ),
      ],
      provider_http.AlsoFailed,
      60_000,
      fn(url, watch) { recorded_turn(place(), url, watch, 2) },
    )
  let assert Ok(_) = report as "the provider was asked twice"

  let assert [begun, ended] = seen as "one call began and ended"
  assert string.contains(begun, "\"event\":\"started\"")
  assert string.contains(begun, "\"path\\\":\\\"<redacted> <redacted>")
  assert string.contains(ended, "\"event\":\"finished\"")
  assert !string.contains(begun <> ended, provider_http.dummy_key)
  assert !string.contains(begun <> ended, own)
}

pub fn a_program_of_a_session_is_in_the_feed_test() {
  // The one thing only a real run can show is that the session gives its feed to its
  // programs as well as to the model's own calls.
  case codemode_live_test.prerequisites() {
    Error(reason) ->
      io.println_error("SKIP a_program_of_a_session_is_in_the_feed: " <> reason)
    Ok(ready) -> recorded_program(ready)
  }
}

fn recorded_program(ready: codemode_live_test.Ready) -> Nil {
  // What the jail enforces is tested elsewhere, so a machine that can't bound memory
  // runs this too.
  let place =
    Place(path: ready.root, helper: ready.helper_path, flags: [
      "--best-effort",
      "--codemode-seed",
      ready.seed_root,
    ])
  let #(seen, report) =
    provider_http.with_watched_server(
      [
        provider_http.ToolUseExchange(
          "go",
          "c1",
          "code_mode",
          json.Object([
            #("program", json.String(codemode_live_test.program_source())),
            #("within_ms", json.Int(120_000)),
          ]),
        ),
        provider_http.ComputedExchange(
          provider_http.AwaitAnyToolResult("c1"),
          fn(_) { provider_http.ReplyText("done") },
        ),
      ],
      provider_http.AlsoFailed,
      170_000,
      fn(url, watch) { recorded_turn(place, url, watch, 4) },
    )
  let assert Ok(_) = report as "the provider was asked twice"

  // The program's own call is between the beginning and the end of the program.
  let assert [begun, asked, answered, ended] = seen
    as "two calls, one in the other"
  list.each([begun, ended], fn(record) {
    assert string.contains(record, "\"tool\":\"code_mode\"")
    assert string.contains(record, "\"maker\":\"model\"")
  })
  list.each([asked, answered], fn(record) {
    assert string.contains(record, "\"tool\":\"proc.run\"")
    assert string.contains(record, "\"maker\":\"program\",\"ordinal\":0")
  })
  assert string.contains(asked, "\"event\":\"started\"")
  assert string.contains(answered, "\"ending\":\"ok\"")
  assert string.contains(ended, "\"ending\":\"ok\"")
  let _cleaned = simplifile.delete_all([ready.root])
  Nil
}

/// Runs one turn in a session that a real daemon opens over this provider, and
/// answers the records in its feed once there are so many.
fn recorded_turn(
  place: Place,
  url: String,
  watch: provider_http.Watch,
  wanted: Int,
) -> List(String) {
  let lines =
    "[tool_feed]\nprincipal = \"watcher\"\n[jev]\napi_key_env = \"PATH\"\n[secrets.FIXTURE_KEY]\ncommand = [\"echo\", \""
    <> provider_http.dummy_key
    <> "\"]\n[models.fixture]\ndialect = \"anthropic\"\napi_key_env = \"FIXTURE_KEY\"\nbase_url = \""
    <> url
    <> "\"\nmodel_id = \"fixture\"\ncontext_window = 100000\nmax_output_tokens = 4096\n[roles]\nmain = [\"fixture\"]\n"
  let #(_, started) = prepared_at(place, lines)
  let assert Ok(#(config, daemon)) = started as "the daemon starts"
  let assert Some(journal) = config.tool_feed.journal as "the journal is open"
  let assert Ok(ready) = root.ready(daemon, within: 5000) as "it is ready"

  let id = opened(ready, config)
  let assert Ok(credential) = root.listener_credential(daemon) as "the owner's"
  let send =
    ui_socket.strand_sender(
      ready.registry,
      digest_of(credential),
      ready.epoch,
      fn(resident: serve.Resident) { Ok(resident.gateway) },
    )
  let _sent = send(id, "main", "go", operator.Prompt)

  // The end is the last record of the turn.
  let assert poll.Answered(records) =
    poll.until(within: 150_000, every: 20, attempt: fn() {
      let assert Ok(page) = call_feed.read(journal, name: "", after: 0)
        as "the journal is read"
      case list.length(page.records) >= wanted {
        True ->
          poll.Done(list.map(page.records, fn(record) { record.record_json }))
        False -> poll.Retry
      }
    })
    as "the calls are in the feed"

  // The model is asked again after the end is written. A daemon that is stopped between
  // the two never asks.
  assert provider_http.await_exhausted(watch, 30_000) == Ok(Nil)
  assert root.shutdown(daemon, within: 20_000) == Ok(Nil)
  records
}

/// A session created and opened through the daemon's registry.
fn opened(ready: root.Ready(serve.Resident), config: main.Config) -> String {
  let workspace = config.state_root <> "/../workspace"
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
    as "there is a workspace"
  let assert Ok(workspace) = bootstrap.canonical_directory(workspace)
    as "it has a full path"
  let assert Ok(view) =
    manager.create(
      ready.registry,
      manager.Creation(
        request_key: "r-1",
        workspace:,
        name: "watched",
        configuration: "",
        profile: None,
        model: None,
        executor: "",
        pool: "",
        agency: agency_limits.empty,
        worktree: None,
      ),
      directory: ready.sessions_directory,
      generator: ids.generator(clock.fixed(at: 1), seed: 11),
    )
    as "the session is made"
  let id = view.registration.id

  let answer =
    poll.until(within: 30_000, every: 20, attempt: fn() {
      case manager.get(ready.registry, id) {
        Ok(manager.View(status: manager.Resident(_), ..)) -> poll.Done(Nil)
        Ok(manager.View(status: manager.Opening(_), ..)) -> poll.Retry
        other -> poll.Fail(string.inspect(other))
      }
    })
  assert answer == poll.Answered(Nil)
  id
}

pub fn a_daemon_with_no_table_keeps_no_feed_test() {
  let #(config, started) = prepared("")
  let assert Ok(#(resolved, daemon)) = started as "the daemon starts"

  assert resolved.tool_feed.journal == None
  assert simplifile.is_file(config.state_root <> "/" <> call_feed.file_name)
    == Ok(False)
  assert root.shutdown(daemon, within: 5000) == Ok(Nil)
}

pub fn a_table_the_daemon_cannot_read_stops_it_test() {
  let assert #(_, Error(reason)) = prepared("[tool_feed]\nreader = \"w\"\n")
    as "the daemon must not start unwatched"
  assert string.contains(reason, "[tool_feed]")
}
