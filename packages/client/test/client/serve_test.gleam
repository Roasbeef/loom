//// Assembly and lifecycle tests use real SQLite with scripted providers.
//// Wire tests admit that assembly through the real daemon's authenticated v2
//// listener and credited snapshots; the legacy health route must be absent.
//// Internal host fixtures retain focused lease, supervision and policy checks.

import broker/broker
import broker/exec
import broker/policy
import broker/token
import client/advisor
import client/approval_ceiling
import client/catalog
import client/codemode
import client/daemon/domain as domain_service
import client/daemon/limits
import client/daemon/main as daemon_main
import client/daemon/manager
import client/daemon/root as daemon_root
import client/daemon/session_socket
import client/daemon_server_test as wire
import client/gocache
import client/host
import client/internal/ffi_os
import client/jobs
import client/memory_config
import client/persistent_config
import client/retryconf
import client/rules
import client/schedule
import client/serve
import client/server
import client/session_insight/host as insight_host
import client/session_socket_test as transfer
import client/system_prompt
import client/workspace_policy
import core/agency_limits
import core/clock
import core/ids
import core/json
import core/message
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import machine/operation
import machine/strand as machine_strand
import provider/adapter/anthropic
import provider/gateway as provider_gateway
import provider/http
import provider/model
import provider/secret
import runtime/api
import runtime/effects
import session/session
import session_view/connection_event
import session_view/snapshot
import session_view/snapshot_view
import simplifile
import storage/catalogue
import storage/domain
import storage/sqlite
import support/addresses
import support/internal/ffi_ws
import support/local_workspace
import support/provider as provider_test
import telemetry/log
import tools/bash
import tools/blob
import tools/directory_access
import tools/fs as tools_fs
import tools/job
import tools/tool
import tui
import tui/connection
import tui/inbound
import tui/workspace
import weft
import weft/poll
import weft/registry as address

// A home directory that does not exist, so a server booted here never
// picks up the developer's own `~/.agents/AGENTS.md`. A home with no
// global default is silent, which is what keeps these assertions about
// the prompt pack and the workspace alone.
const empty_home = Some("build/no-operator-home")

const root = "build/serve-test"

// A one-entry catalogue whose gateway rides a transport that never
// answers: subscribe and healthz touch no provider, so the smoke boot
// needs reachability of the seam, not a live wire — and building the
// gateway *from* the catalogue is exactly what `resolve` does.
fn scripted_catalog() -> catalog.Catalog {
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
    ],
    roles: [#(model.Main, ["acme"])],
    profiles: [],
    mcp_servers: [],
    lsp_servers: [],
  )
}

// An advisor the operator routed and the gateway could not resolve is
// the one silence worth a line.
//
// The three postures an operator can be in are separated here because
// two of them look identical from the outside — no advisor ever says
// anything — and only one is a mistake. A catalogue with no `[roles]
// advisor` line is the ordinary posture and deserves no output; a
// catalogue that routes the role to a chain this host cannot serve is a
// typo whose only other symptom is a reviewer that never speaks.
pub fn a_routed_but_unresolvable_advisor_is_reported_test() {
  let routed =
    catalog.Catalog(..scripted_catalog(), roles: [
      #(model.Main, ["acme"]),
      #(catalog.advisor_role, ["typo-model"]),
    ])

  assert serve.advisor_unresolved(routed, None)

  // Not routed at all, and not resolved: silence is the right answer.
  assert !serve.advisor_unresolved(scripted_catalog(), None)

  // Routed and resolved: the wiring exists, so there is nothing to say.
  assert !serve.advisor_unresolved(routed, Some(an_advisor()))
}

fn an_advisor() -> advisor.Settings {
  advisor.Settings(
    model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
    thinking: machine_strand.ThinkingOff,
    tools: [],
    feed_every_steps: 20,
    block_cooldown_reviews: 2,
  )
}

fn scripted_gateway() -> provider_gateway.Gateway {
  catalog.gateway(
    scripted_catalog(),
    transport: provider_test.silent(),
    secrets: secret.from_list([#("ACME_KEY", "smoke-test-key")]),
    clock: clock.fixed(at: 0),
  )
}

// A repository-relative test path as the absolute one every policy path
// must be.
fn absolute(path: String) -> String {
  let assert Ok(here) = simplifile.current_directory()
    as "the test runner must have a working directory"
  here <> "/" <> path
}

pub fn settings_under(root: String) -> serve.Settings {
  // Absolute, because the workspace root really is: it becomes the base
  // policy's writable root, and `workspace_policy.base_policy_fault` refuses a boot
  // on a policy whose paths the jail could not accept. A test that
  // booted on a relative one was proving a server can start in a posture
  // no tool call could ever run under.
  let root = absolute(root)
  serve.Settings(
    evolution_role: serve.Source,
    pack: None,
    machines: None,
    project: None,
    project_instructions: None,
    project_files: None,
    peer_directory: None,
    peer_defaults: None,
    remote_reach: None,
    deadline_tick_ms: None,
    agency_limits: agency_limits.empty,
    metering: None,
    spawner: None,
    laptop: None,
    first_prompt: None,
    attention_report: None,
    insights: insight_host.unwired,
    tool_feed: None,
    profile_desk: None,
    codemode_sockets: None,
    secrets: secret.env(),
    secret_failures: [],
    session_path: root <> "/session.db",
    domain_paths: option.None,
    bind_host: "127.0.0.1",
    bind_port: 0,
    token_path: root <> "/session.db.token",
    workspace: root <> "/work",
    base_policy: workspace_policy.base_policy(root <> "/work"),
    // First activation observes Git before model work, so even this fixture
    // needs a helper that speaks the protocol and proves retirement.
    helper_path: absolute("../sandbox/loom-exec"),
    helper_pool_size: 2,
    session_id: "session",
    demand: exec.BestEffort,
    gateway: scripted_gateway(),
    catalog: scripted_catalog(),
    system: None,
    home: empty_home,
    model: machine_strand.ModelIdentity(provider: "acme", model_id: "loom-1"),
    context_window: 100_000,
    max_output_tokens: 4096,
    api: anthropic.api_name,
    compaction: operation.CompactionSettings(
      enabled: True,
      reserve_tokens: 16_384,
      keep_recent_tokens: 20_000,
    ),
    // No seed here: the boot smoke must not go looking for a toolchain,
    // and a host without one registers no `code_mode` tool.
    codemode_seed: root <> "/no-such-seed",
    codemode_seams: codemode.WorkspaceOnly,
    code_mode_host: None,
    rules: [],
    schedules: [],
    schedule_policy: schedule.ModelSchedulesOff,
    jobs_policy: jobs.default_policy,
    retry_policy: retryconf.default_policy,
    persistent_limits: persistent_config.default_limits,
    deactivated_tools: [],
    memory: memory_config.default_options(),
    // Offline, three names: the jail every session had before the
    // `[tools]` table existed.
    tools: catalog.default_tools(),
    advisor: None,
    go_caches: None,
    released: None,
    profile_sandbox: option.None,
    tool_ceiling: option.None,
    approval_ceiling: option.None,
  )
}

pub fn the_session_environment_carries_the_toolchain_home_and_tmpdir_test() {
  // Without a toolchain the shell gets the system PATH; with one it gets
  // the compiler's, so `gleam` resolves in the shell as it does for the
  // build. HOME and TMPDIR are directories under the workspace, because
  // the workspace is the one root the jail lets a tool write — and under
  // its dot-directory, so what a toolchain writes to either stays out of
  // the operator's tree.
  assert workspace_policy.session_environment("/work", None, None)
    == [
      #("PATH", "/usr/local/bin:/usr/bin:/bin"),
      #("HOME", "/work/.codemode/home"),
      #("GIT_CONFIG_GLOBAL", "/work/.codemode/home/gitconfig"),
      #("TMPDIR", "/work/.codemode/tmp"),
      #("LOOM_SCRATCH_DIR", ""),
    ]
  let toolchain = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
  let assert Ok(path) =
    list.key_find(
      workspace_policy.session_environment("/work", Some(toolchain), None),
      "PATH",
    )
  assert path == toolchain
  assert workspace_policy.tool_tmp_directory("/work") == "/work/.codemode/tmp"
  assert workspace_policy.tool_home_directory("/work") == "/work/.codemode/home"
}

pub fn boot_publishes_git_defaults_before_model_work_test() {
  let location =
    "build/serve-test-git-identity-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let settings = settings_under(location)

  // A later activation probes the existing index before capturing masks.
  // SQLite may retire WAL/SHM files while that probe closes its connection.
  list.each([1, 2], fn(_) {
    let assert Ok(booted) = serve.boot(settings)
      as "each activation prepares identity before exposing the runtime"
    let projected =
      simplifile.read(
        workspace_policy.tool_home_directory(settings.workspace) <> "/gitconfig",
      )
    serve.shutdown(booted)
    let assert Ok(config) = projected as "boot must publish the Git defaults"
    assert string.contains(config, "useConfigOnly = true")
  })
}

pub fn boot_keeps_its_workspace_directories_out_of_git_status_test() {
  let location =
    "build/serve-test-ignore-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let settings = settings_under(location)
  let work_directory = settings.workspace <> "/" <> codemode.work_directory

  // The first boot writes one ignore-everything file into the one
  // directory the harness still owns inside the workspace. The blob store
  // is not among them: it lives beside the session, outside the checkout.
  let assert Ok(booted) = serve.boot(settings) as "a fresh workspace boots"
  serve.shutdown(booted)
  assert simplifile.read(work_directory <> "/.gitignore")
    == Ok(workspace_policy.ignore_everything)
  assert simplifile.is_directory(
      settings.workspace <> "/" <> codemode.legacy_blob_directory,
    )
    == Ok(False)

  // An operator who replaced the file keeps their rules across a reboot.
  let assert Ok(Nil) =
    simplifile.write(work_directory <> "/.gitignore", "tmp/\n")
  let assert Ok(booted) = serve.boot(settings)
    as "a workspace with an operator's ignore file boots"
  serve.shutdown(booted)
  assert simplifile.read(work_directory <> "/.gitignore") == Ok("tmp/\n")
  let _cleanup = simplifile.delete(location)
}

pub fn imported_hooks_keep_the_operator_git_configuration_test() {
  let environment =
    workspace_policy.session_environment("/work", None, None)
    |> serve.hook_environment(Some("/operator"), "/work")
  assert list.key_find(environment, "HOME") == Ok("/operator")
  assert list.key_find(environment, "GIT_CONFIG_GLOBAL") == Error(Nil)
}

pub fn a_linked_worktree_widens_the_base_to_its_git_directories_test() {
  // A worktree keeps its metadata under the main repository's .git, so
  // a jailed git commit needs both that directory and the main .git it
  // shares objects with; a primary checkout, whose .git is inside the
  // workspace, gets nothing extra.
  let root = "build/test-linked-worktree"
  let _stale = simplifile.delete(root)
  let assert Ok(cwd) = simplifile.current_directory()
  let repo = cwd <> "/" <> root <> "/repo"
  let work = cwd <> "/" <> root <> "/work"
  let gitdir = repo <> "/.git/worktrees/work"
  let assert Ok(Nil) = simplifile.create_directory_all(gitdir)
  let assert Ok(Nil) = simplifile.create_directory_all(work)
  let assert Ok(Nil) =
    simplifile.write(work <> "/.git", "gitdir: " <> gitdir <> "\n")
  let assert Ok(Nil) = simplifile.write(gitdir <> "/commondir", "../..\n")

  assert workspace_policy.linked_git_directories(work)
    == [gitdir, repo <> "/.git"]
  let widened =
    workspace_policy.widening_linked_worktree(
      workspace_policy.base_policy(work),
      work,
    )
  assert widened.writable_roots == [work, gitdir, repo <> "/.git"]

  // A primary checkout: .git is a directory, so reading it fails and
  // nothing is widened.
  let assert Ok(Nil) = simplifile.create_directory_all(repo <> "/src")
  assert workspace_policy.linked_git_directories(repo) == []
  assert workspace_policy.widening_linked_worktree(
      workspace_policy.base_policy(repo),
      repo,
    )
    == workspace_policy.base_policy(repo)
  let _cleanup = simplifile.delete(root)
}

pub fn boot_serves_healthz_and_ws_subscribe_test() {
  use serving, instance, incarnation, token <- with_daemon_instance
  let token_path = serving.ready.state_root <> "/owner.token"
  assert simplifile.read(token_path) == Ok(token)
  let assert Ok(info) = simplifile.file_info(token_path)
    as "the stable daemon credential is a real private file"
  assert info.mode % 0o1000 == 0o600
  let base = "http://127.0.0.1:" <> int.to_string(serving.listener.port)
  let assert Ok(health) = request.to(base <> "/healthz")
    as "the legacy route probe is a valid URL"
  let assert Ok(health_response) = httpc.send(health)
    as "the daemon listener answers HTTP"
  assert health_response.status == 404
  let assert Ok(control) = request.to(base <> "/v2/control")
    as "the protected route probe is a valid URL"
  let assert Ok(control_response) = httpc.send(control)
    as "the daemon rejects an unauthenticated request"
  assert control_response.status == 401
  subscribed_cut(serving, instance, incarnation, token)
  subscribed_cut(serving, instance, incarnation, token)
}

// The root remains outside the bounded assertion task, so a failed wire or
// lifecycle assertion cannot bypass its original transitive shutdown witness.
fn with_daemon_instance(run) {
  // Default prompt rendering checks the helper's advertised jail capabilities.
  // Its peer must speak the helper protocol and confirm retirement at shutdown.
  let fixture_root = fresh_instance_root()
  let fixture_home = absolute(fixture_root) <> "/operator-home"
  let assert Ok(Nil) =
    simplifile.create_directory_all(
      fixture_home <> "/.loom/extensions/web_search",
    )
    as "a refused installed extension is present on disk"
  let assert Ok(Nil) =
    simplifile.write(
      fixture_home <> "/.loom/extensions/web_search/install.json",
      "{\"format\":1}",
    )
    as "an old install record is retained for diagnosis"
  let settings =
    serve.Settings(
      ..settings_under(fixture_root),
      home: Some(fixture_home),
      helper_path: absolute("../sandbox/loom-exec"),
    )
  let assert Ok(config) =
    daemon_main.parse(["--state-dir", settings.workspace <> "/daemon"])
    as "the fixture selects one fresh daemon directory"
  let assert Ok(daemon) =
    daemon_root.start(
      daemon_root.Config(config.state_root, "Fixture owner", 2, limits.defaults),
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, owner, _directory) {
          let assert Ok(id) = ids.parse_session_id(record.id)
            as "the catalogue reserved a canonical identity"
          serve.assemble_owned(
            serve.Settings(
              ..settings,
              session_path: record.path,
              session_id: record.id,
            ),
            id,
            log.discard(),
            owner,
          )
        },
        drain: fn(_, _) { Nil },
        fatal: serve.instance_children,
      ),
    )
    as "the root owns every admitted SQLite instance"
  let outcomes =
    weft.new([
      fn() -> Result(Nil, Nil) {
        let assert Ok(serving) =
          daemon_main.listen(config, daemon, fn(request, attachment) {
            session_socket.upgrade(
              daemon,
              request,
              attachment,
              attachment.instance.gateway,
            )
          })
          as "the original root owns the real v2 listener"
        let assert Ok(token) = daemon_root.listener_credential(daemon)
          as "the owner credential is available only to the fixture"
        let assert Ok(view) =
          manager.create(
            serving.ready.registry,
            manager.Creation(
              "serve-wire",
              settings.workspace,
              "Fixture",
              "",
              None,
              None,
              "",
              "",
              agency_limits.empty,
              None,
            ),
            directory: serving.ready.sessions_directory,
            generator: ids.generator(clock.fixed(1000), 887),
          )
          as "an explicit command admits one real session"
        let assert poll.Answered(instance) =
          poll.until(within: 10_000, every: 5, attempt: fn() {
            case manager.resolve(serving.ready.registry, view.registration.id) {
              Ok(instance) -> poll.Done(instance)
              Error(_) -> poll.Retry
            }
          })
          as "the explicitly admitted SQLite instance becomes resident"
        let assert Ok(manager.View(status: manager.Resident(incarnation), ..)) =
          manager.get(serving.ready.registry, view.registration.id)
          as "the fixture captures the original incarnation"
        run(serving, instance, incarnation, token)
        Ok(Nil)
      },
    ])
    |> weft.deadline(30_000)
    |> weft.start

  // Report only the fixed task classification: assertion payloads can contain
  // the fixture credential, and a cleanup failure must not hide task failure.
  list.each(outcomes, fn(outcome) {
    let status = case outcome {
      weft.Completed(..) -> "completed"
      weft.Failed(..) -> "failed"
      weft.Crashed(..) -> "crashed"
      weft.Abandoned(..) -> "abandoned"
      weft.NeverStarted(..) -> "never_started"
      weft.DrainProofLost(..) -> "drain_proof_lost"
      weft.CancellationUnconfirmed(..) -> "cancellation_unconfirmed"
    }
    io.println("serve daemon fixture task: " <> status)
  })
  assert daemon_root.shutdown(daemon, within: 15_000) == Ok(Nil)
    as "original listener and instance retirement completes even after assertion failure"
  assert outcomes == [weft.Completed(0, Nil)]
    as "the bounded daemon fixture completed every assertion"
}

fn subscribed_cut(
  serving: daemon_main.Serving(serve.Instance),
  instance: serve.Instance,
  incarnation,
  token,
) {
  let id = ids.session_id_to_string(api.session_id(instance.runtime))
  let #(socket, headers) =
    wire.connect(serving.listener.port, token, "/v2/sessions/" <> id <> "/ws")
  assert string.contains(headers, "101 Switching Protocols")
  let #(begin, snapshot_id) = transfer.begin(socket, id, within_ms: 1000)
  assert wire_field(begin, "session_id") == json.String(id)
  assert wire_field(begin, "epoch") == json.String(serving.ready.epoch)
  assert wire_field(begin, "incarnation") == json.String(incarnation)
  assert wire_field(begin, "role") == json.String("owner")
  let chunks = transfer.drain(socket, snapshot_id, 0, [], 32, within_ms: 1000)
  let bytes =
    chunks
    |> list.filter(fn(chunk) {
      wire_field(chunk, "record_id") == json.String("metadata")
    })
    |> list.map(fn(chunk) {
      let assert json.String(data) = wire_field(chunk, "data")
        as "snapshot metadata is base64"
      let assert Ok(bytes) = bit_array.base64_decode(data)
        as "snapshot metadata decodes"
      bytes
    })
    |> bit_array.concat
  let assert Ok(text) = bit_array.to_string(bytes)
    as "captured metadata is UTF-8"
  let assert Ok(metadata) = json.parse(text) as "captured metadata is JSON"
  let availability = wire_field(metadata, "tool_availability")
  let assert json.Array([json.String(notice)]) =
    wire_field(availability, "extension_refusals")
    as "the real assembly carries refusal to every authenticated attachment"
  assert string.contains(notice, "Extension web_search refused:")
  assert string.contains(notice, "format 1")
  assert string.contains(notice, "loom ext remove web_search")
  assert string.contains(notice, "loom ext install <source>")
  let assert json.Array(names) = wire_field(availability, "registered")
    as "actual dispatch registry is reported"
  assert !list.contains(names, json.String("web_search"))

  // The terminal renders the same notice from the credited production capture.
  let assert json.Int(next_seq) = wire_field(begin, "next_seq")
    as "the fixture preserves the production cut frontier"
  let captured =
    snapshot.Captured(
      snapshot.Attachment(
        snapshot.Expected(id, serving.ready.epoch, incarnation),
        "fixture",
        message.Origin("fixture", "Fixture owner"),
        snapshot.Owner,
      ),
      next_seq,
      metadata,
      snapshot.Window([], 0, None),
      None,
    )
  let assert Ok(view) = snapshot_view.decode(captured)
    as "the shared total decoder adopts the bounded refusal"
  let terminal =
    inbound.apply_cut(
      tui.new_model(connection.new_inbox(), workspace.Context("fixture", None)),
      captured,
      view,
    )
  assert list.any(terminal.shared.transcript, fn(line) { line.text == notice })
    as "the refusal is an operator startup line rather than daemon-log-only text"
  let _closed = ffi_ws.tcp_close(socket)
  Nil
}

fn wire_field(value, key) {
  let assert json.Object(fields) = value as "the frame body is an object"
  let assert Ok(value) = list.key_find(fields, key)
    as "the authoritative attachment field is present"
  value
}

pub fn a_socket_crash_does_not_kill_its_terminal_test() {
  use served <- with_instance_listener
  let inbox = connection.new_inbox()
  let socket = open_test_socket(served, inbox)
  let assert Ok(owner) = connection.owner(socket)
    as "the connected socket must have an owner"
  process.kill(owner)
  let assert Ok(connection_event.Closed(_)) = process.receive(inbox, 1000)
    as "a socket crash must become a close notice in the surviving terminal"
  assert connection.adopt(socket) != Ok(Nil)
}

pub fn normal_terminal_exit_closes_its_socket_test() {
  use served <- with_instance_listener
  let sockets = process.new_subject()
  process.spawn_unlinked(fn() {
    let socket = open_test_socket(served, connection.new_inbox())
    process.send(sockets, socket)

    // Returning normally must release the socket without an explicit close.
    Nil
  })
  let assert Ok(socket) = process.receive(sockets, 1000)
    as "the terminal must publish its socket before exiting"
  await_socket_exit(socket)
}

pub fn cancelled_connection_attempt_closes_its_socket_test() {
  use served <- with_instance_listener
  let sockets = process.new_subject()
  let inbox = connection.new_inbox()
  let attempt =
    process.spawn_unlinked(fn() {
      let assert Ok(socket) =
        connection.connect(socket_address(served), served.token, inbox)
        as "the background connection attempt must succeed"
      process.send(sockets, socket)
      process.sleep_forever()
    })
  let assert Ok(socket) = process.receive(sockets, 1000)
    as "the attempt must publish its socket before cancellation"
  process.kill(attempt)
  await_socket_exit(socket)
}

pub fn a_returned_socket_remains_owned_by_its_inbox_test() {
  use served <- with_instance_listener
  let sockets = process.new_subject()
  let inbox = connection.new_inbox()
  let attempt =
    process.spawn_unlinked(fn() {
      let assert Ok(socket) =
        connection.connect(socket_address(served), served.token, inbox)
        as "the background connection attempt must succeed"
      process.send(sockets, socket)
    })
  let monitor = process.monitor(attempt)
  let assert Ok(socket) = process.receive(sockets, 1000)
    as "the successful attempt must return its socket"
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
    as "the attempt must exit before the terminal adopts its socket"
  assert connection.adopt(socket) == Ok(Nil)
  connection.close(socket)
  await_socket_exit(socket)
}

fn with_instance_listener(run: fn(server.Server) -> Nil) -> Nil {
  let assert Ok(instance) =
    serve.open_instance(instance_settings(fresh_instance_root()), log.discard())
    as "the lifecycle fixture must open a real instance"
  let assert Ok(served) =
    server.serve(server.Config(
      gateway: instance.gateway,
      bind: "127.0.0.1",
      port: 0,
      auth: server.BearerAuth("socket-lifetime-test"),
      entropy: ffi_os.unique_positive_integer,
    ))
    as "the lifecycle fixture must expose a real listener"
  run(served)
  server.stop(served)
  serve.close_instance(instance)
}

fn socket_address(served: server.Server) -> String {
  "ws://127.0.0.1:" <> int.to_string(served.port) <> "/v1/ws"
}

fn open_test_socket(
  served: server.Server,
  inbox: Subject(connection_event.Message),
) -> connection.Connection {
  let assert Ok(socket) =
    connection.connect(socket_address(served), served.token, inbox)
    as "the fixture socket must authenticate"
  let assert Ok(connection_event.Connected) = process.receive(inbox, 1000)
    as "the fixture socket must complete its handshake"
  socket
}

fn await_socket_exit(socket: connection.Connection) -> Nil {
  case connection.owner(socket) {
    Error(Nil) -> Nil
    Ok(pid) -> {
      let monitor = process.monitor(pid)
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(1000)
        as "the abandoned socket must actually exit"
      Nil
    }
  }
}

pub fn two_instances_have_independent_lifetimes_test() {
  let root = fresh_instance_root()
  let first_settings = instance_settings(root <> "/a")
  let second_settings = instance_settings(root <> "/b")
  let assert Ok(first) = serve.open_instance(first_settings, log.discard())
    as "session A must open without a listener"
  let assert Ok(second) = serve.open_instance(second_settings, log.discard())
    as "session B must open beside session A in the same VM"
  assert api.session_id(first.runtime) != api.session_id(second.runtime)
  assert address.owner(first.namespace) != address.owner(second.namespace)
  complete_instance_turn(first)

  // Session assembly must ignore transport settings. Both fixtures carry an
  // invalid bind address and port, and neither may publish a token file.
  assert simplifile.is_file(first_settings.token_path) == Ok(False)
  assert simplifile.is_file(second_settings.token_path) == Ok(False)
  assert simplifile.is_directory(absolute(root <> "/a/transport-only"))
    == Ok(False)
  serve.close_instance(first)
  assert !process.is_alive(address.owner(first.namespace))
  assert address.lookup(first.gateway.name) == Error(Nil)
  assert process.is_alive(second.runtime.tree.supervisor)
  complete_instance_turn(second)
  serve.close_instance(second)
  assert !process.is_alive(address.owner(second.namespace))
}

pub fn listener_failure_closes_the_opened_instance_test() {
  let root = fresh_instance_root()
  let settings = instance_settings(root)

  // Session assembly creates the workspace directory. A token cannot replace
  // that directory, so listener setup fails after the whole instance opens.
  let refused =
    serve.boot(serve.Settings(..settings, token_path: settings.workspace))
  let assert Error(reason) = refused as "the token path must refuse a directory"
  assert string.contains(reason, "the websocket server did not start")
  let assert Ok(reopened) =
    session.open_sqlite(
      path: settings.session_path,
      owner: "listener-failure-probe",
      lease_ttl_ms: 60_000,
      clock: clock.from_function(ffi_os.system_time_ms),
    )
    as "a failed listener must close the instance and release its writer lease"
  assert session.close(reopened) == Ok(Nil)
}

pub fn reopened_instance_does_not_revive_an_expired_writer_test() {
  let root = fresh_instance_root()
  let settings = instance_settings(root)
  let assert Ok(Nil) = simplifile.create_directory_all(absolute(root))
    as "the stale writer's database directory must exist"

  // Retain an expired fence-one connection without a runtime renewing it.
  // This is the old daemon's constant identity, not the new incarnation's.
  let assert Ok(stale) =
    session.open_sqlite(
      path: settings.session_path,
      owner: "loomd",
      lease_ttl_ms: 1000,
      clock: clock.fixed(at: 0),
    )
    as "the stale writer must acquire the original fence"
  let assert Ok(first) = serve.open_instance(settings, log.discard())
    as "the first instance must take over the expired writer lease"
  let first_owner = held_writer_owner(settings.session_path)
  let session_id = api.session_id(first.runtime)
  serve.close_instance(first)

  // Closing removes the row. The next incarnation returns to fence one,
  // which would make the stale connection authoritative under a fixed owner.
  let assert Ok(second) = serve.open_instance(settings, log.discard())
    as "a cleanly closed session must reopen"
  let second_owner = held_writer_owner(settings.session_path)
  assert result.is_error(stale.renew_lease())
    as "reopening must not revive the expired fence-one writer"
  assert first_owner != second_owner
  assert api.session_id(second.runtime) == session_id

  // A delayed close from the stale connection must not delete the current
  // lease. A complete provider turn proves the current writer can still commit.
  assert session.close(stale) == Ok(Nil)
  assert held_writer_owner(settings.session_path) == second_owner
  complete_instance_turn(second)
  serve.close_instance(second)
}

fn held_writer_owner(path: String) -> String {
  let assert Error(session.SqliteOpenFailed(sqlite.LeaseHeld(owner:, ..))) =
    session.open_sqlite(
      path:,
      owner: "lease-identity-probe",
      lease_ttl_ms: 60_000,
      clock: clock.from_function(ffi_os.system_time_ms),
    )
    as "a second connection must be refused with the live writer identity"
  owner
}

type Counter {
  AtomCount
}

@external(erlang, "erlang", "system_info")
fn system_count(counter: Counter) -> Int

pub fn repeated_instance_assembly_does_not_allocate_atoms_test() {
  let root = fresh_instance_root()

  // Warm module loading and every measured loop path in this VM. Each cycle
  // still creates a new SQLite database and executes through the real wiring.
  int.range(from: 0, to: 2, with: Nil, run: fn(_, index) {
    instance_cycle(root <> "/warm-" <> int.to_string(index))
  })
  let before = system_count(AtomCount)
  int.range(from: 0, to: 10, with: Nil, run: fn(_, index) {
    instance_cycle(root <> "/measured-" <> int.to_string(index))
  })
  assert system_count(AtomCount) == before
    as "session services must not leave permanent process-name atoms"
}

fn fresh_instance_root() -> String {
  root
  <> "/instances-"
  <> int.to_string(ffi_os.system_time_ms())
  <> "-"
  <> int.to_string(ffi_os.unique_positive_integer())
}

fn instance_settings(root: String) -> serve.Settings {
  serve.Settings(
    ..settings_under(root),
    bind_host: "not an interface",
    bind_port: -1,
    token_path: absolute(root) <> "/transport-only/daemon.token",
    // Startup probes a helper's jail capabilities. Use the built protocol peer,
    // not /bin/sh, whose missing hello waits out every handshake deadline.
    helper_path: absolute("../sandbox/loom-exec"),
    gateway: completed_gateway(),
  )
}

fn instance_cycle(root: String) -> Nil {
  let assert Ok(instance) =
    serve.open_instance(instance_settings(root), log.discard())
    as "the complete session assembly must open"
  complete_instance_turn(instance)
  serve.close_instance(instance)
  assert !process.is_alive(instance.runtime.tree.supervisor)
  assert !process.is_alive(instance.services)
  assert !process.is_alive(address.owner(instance.namespace))
}

fn complete_instance_turn(instance: serve.Instance) -> Nil {
  let assert Ok(helper) =
    exec.checkout(local_workspace.pool(instance), waiting: 1000)
    as "the instance must have a real, handshaken helper"
  exec.checkin(local_workspace.pool(instance), helper)
  let assert Ok(op) = api.prompt(instance.runtime, [user("finish this turn")])
    as "the instance must admit through its own writer"
  let assert Ok(operation.RunLastResult(outcome: operation.RunCompleted(_), ..)) =
    api.await_result(instance.runtime, op, within_ms: 5000)
    as "the instance must complete through the real provider wiring"
  Nil
}

fn completed_gateway() -> provider_gateway.Gateway {
  catalog.gateway(
    scripted_catalog(),
    transport: provider_test.transport(fn(_request, events) {
      process.send(
        events,
        http.ResponseStatus(200, [
          #("content-type", "text/event-stream"),
        ]),
      )
      process.send(
        events,
        http.ResponseChunk(bit_array.from_string(
          "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"instance\",\"model\":\"loom-1\",\"usage\":{\"input_tokens\":1,\"output_tokens\":0}}}\n\n"
          <> "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n"
          <> "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"finished\"}}\n\n"
          <> "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n"
          <> "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
        )),
      )
      process.send(events, http.ResponseEnd)
    }),
    secrets: secret.from_list([#("ACME_KEY", "instance-test-key")]),
    clock: clock.fixed(at: 0),
  )
}

// --- the catalogue's thinking level, seeded (issue #14, ruling 3) ----------

const thinking_root = "build/serve-test-thinking"

// A catalogue entry's `thinking` is not decoration and it is not a
// dispatch override: it *seeds* the strand the boot creates. What the
// server then puts on the wire is the strand's own per-turn level, which
// is why the boot has to get the seed right — nothing downstream will
// re-derive it, and `set_config thinking_level` is the only thing that
// moves it afterwards.
pub fn a_boot_seeds_the_main_strand_from_the_entrys_thinking_test() {
  let _stale = simplifile.delete(thinking_root)
  let bodies = process.new_subject()
  let catalogue = thinking_catalog(model.ThinkingHigh)
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(
        ..settings_under(thinking_root),
        catalog: catalogue,
        gateway: recording_gateway(catalogue, bodies),
      ),
    )
    as "the server must boot"

  // The seed landed durably…
  let assert Ok(Some(session.Cell(value: seeded, ..))) =
    session.strand_configuration(booted.instance.runtime.session, "main")
    as "the main strand's configuration must read cleanly"
  assert seeded.thinking_level == machine_strand.ThinkingHigh

  // …and it is what the *first dispatch* actually asks the provider for.
  // Driven through the whole real stack — the boot's own wiring, gateway
  // and Anthropic adapter — so this is the bytes on the wire and not a
  // restatement of the seed. High is `budget_tokens: 16384`.
  let assert Ok(_op) = api.prompt(booted.instance.runtime, [user("think hard")])
    as "the prompt must be accepted"
  let assert Ok(body) = process.receive(bodies, within: 10_000)
    as "the boot must dispatch one generation"
  assert string.contains(body, "\"budget_tokens\":16384")

  serve.shutdown(booted)
}

fn user(text: String) -> message.AgentMessage {
  message.UserMessage(
    content: [message.UserText(text:, text_signature: None)],
    timestamp: 0,
    origin: None,
  )
}

fn thinking_catalog(level: model.ThinkingLevel) -> catalog.Catalog {
  let assert [entry] = scripted_catalog().models
    as "the scripted catalogue must have exactly one entry"
  catalog.Catalog(..scripted_catalog(), models: [
    catalog.CatalogModel(..entry, thinking: level),
  ])
}

pub fn a_spawn_model_from_the_boot_catalogue_reaches_the_provider_test() {
  let bodies = process.new_subject()
  let assert [main] = scripted_catalog().models
    as "the fixture must have one main model"
  let reviewer =
    catalog.CatalogModel(
      ..main,
      name: "reviewer",
      model_id: "review-model",
      thinking: model.ThinkingHigh,
    )
  let catalogue =
    catalog.Catalog(..scripted_catalog(), models: [main, reviewer], roles: [
      #(model.Main, ["acme"]),
      #(model.Subagent, ["acme"]),
    ])
  let assert Ok(instance) =
    serve.open_instance(
      serve.Settings(
        ..instance_settings(fresh_instance_root()),
        catalog: catalogue,
        gateway: recording_gateway(catalogue, bodies),
      ),
      log.discard(),
    )
    as "the production assembly must expose the configured models"

  // Run the assembled tool surface, then inspect the request emitted by the
  // real runtime, gateway and adapter. This catches a missing catalogue seam
  // even when the Agency's injected unit-test configuration is correct.
  let arguments =
    json.Object([
      #("purpose", json.String("review")),
      #("brief", json.String("inspect the change")),
      #("model", json.String("reviewer")),
    ])
  let generator = ids.generator(clock.fixed(at: 1000), seed: 11)
  let #(operation_id, generator) = ids.mint_op(generator)
  let #(step, _generator) = ids.mint_entry(generator)
  let result =
    instance.runtime.effects.tools.run(
      effects.ToolRun(
        operation: operation_id,
        step_id: ids.entry_id_to_string(step),
        source_index: 0,
        strand: "main",
        call: message.ToolCall(
          id: "spawn-reviewer",
          name: "agent_spawn",
          arguments:,
          thought_signature: None,
          namespace: None,
        ),
        arguments:,
        replay: operation.ReplaySafe,
        grants: [],
      ),
    )
  let received = process.receive(bodies, within: 5000)
  serve.close_instance(instance)

  let assert effects.ToolCompleted(
    result: message.ToolResultMessage(
      is_error: False,
      details: Some(details),
      ..,
    ),
    ..,
  ) = result
    as "the assembled tool must accept the explicit catalogue name"
  let assert json.Object(fields) = details
    as "the spawn receipt must be structured"
  assert list.key_find(fields, "model") == Ok(json.String("reviewer"))
  assert list.key_find(fields, "model_id") == Ok(json.String("review-model"))
  let assert Ok(body) = received as "the selected child must reach its provider"
  let assert Ok(json.Object(request)) = json.parse(body)
    as "the provider request must be JSON"
  assert list.key_find(request, "model") == Ok(json.String("review-model"))
  assert string.contains(body, "\"budget_tokens\":16384")
    as "the selected model's thinking seed must reach the adapter"
}

// A gateway whose transport reports the request body it was handed and
// then fails the attempt terminally, so the run drains at once instead of
// waiting out a provider timeout. The subject belongs to the test
// process, which is what lets the body be read after the fact.
fn recording_gateway(
  catalogue: catalog.Catalog,
  bodies: Subject(String),
) -> provider_gateway.Gateway {
  catalog.gateway(
    catalogue,
    transport: provider_test.transport(fn(request: http.HttpRequest, out) {
      process.send(bodies, request.body)
      process.send(out, http.ResponseStatus(status: 400, headers: []))
      process.send(
        out,
        http.ResponseChunk(chunk: <<
          "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"scripted\"}}":utf8,
        >>),
      )
      process.send(out, http.ResponseEnd)
    }),
    secrets: secret.from_list([#("ACME_KEY", "smoke-test-key")]),
    clock: clock.fixed(at: 0),
  )
}

// --- the pinned system prompt ----------------------------------------------

const prompt_root = "build/serve-test-prompt"

/// The prompt is assembled at the first open and pinned; every later boot
/// of the same session sends the pinned bytes rather than deriving them
/// again. The proof is a `CLAUDE.md` that changes between the two boots:
/// a re-derived prompt would carry the new text and cost a fresh
/// one-hour cache write on the first turn after every restart.
pub fn boot_pins_the_system_prompt_and_reuses_it_test() {
  let _stale = simplifile.delete(prompt_root)
  let workspace = prompt_root <> "/work"
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
    as "the workspace must exist"
  let assert Ok(Nil) =
    simplifile.write(workspace <> "/CLAUDE.md", "# demo\n\nBuild with make.\n")
    as "the guidance file must be written"

  let assert Ok(first) = serve.boot(settings_under(prompt_root))
    as "the first boot must succeed"
  let assert Ok(Some(pinned)) = system_prompt.pinned(first.instance.runtime)
    as "the first boot must pin a system prompt"
  // A first boot renders the shipped pack and owes the pin it just paid.
  assert first.instance.prompt.origin == system_prompt.Shipped
  assert first.instance.prompt.text == pinned
  assert first.instance.prompt.warnings == []
  // It is the rendered pack against this host, not an empty string and
  // not a placeholder: the workspace, the shell, and the repository's own
  // guidance are all in it, framed as project-authored data.
  assert string.contains(pinned, "Workspace root: " <> absolute(workspace))
  assert string.contains(pinned, "Shell: " <> workspace_policy.shell_path)
  assert string.contains(pinned, "<project-guidance>")
  assert string.contains(pinned, "Build with make.")
  serve.shutdown(first)

  // The guidance changes under the session. A prompt derived from live
  // inputs would move; a pinned one cannot.
  let assert Ok(Nil) =
    simplifile.write(
      workspace <> "/CLAUDE.md",
      "# demo\n\nEverything about this project is different now.\n",
    )
    as "the guidance file must be rewritten"
  let assert Ok(second) = serve.boot(settings_under(prompt_root))
    as "the second boot must succeed"
  let assert Ok(Some(resumed)) = system_prompt.pinned(second.instance.runtime)
    as "the second boot must read the pinned prompt"
  // The second boot took the pin rather than the pack: nothing was
  // rendered, so nothing could have moved.
  assert second.instance.prompt.origin == system_prompt.Pinned
  assert !second.instance.prompt.fresh
  assert resumed == pinned
  assert !string.contains(resumed, "different now")
  serve.shutdown(second)
}

// The gate `/add-dir` is held to is the profile's approval ceiling, read on
// the canonical path the addition would record: a readable root admits a read
// addition, only a writable root admits a write addition, and with no ceiling
// every addition is admitted.
pub fn directory_addmissions_follow_the_profile_approval_ceiling_test() {
  let assert Ok(Nil) = serve.directory_admission(None)("/any/where", "write")
  let ceiling =
    approval_ceiling.Ceiling(..approval_ceiling.nothing(), writable_roots: [
      "/srv/work",
    ])
  let gate = serve.directory_admission(Some(#("narrow", ceiling)))

  let assert Ok(Nil) = gate("/srv/work/lib", "write")
  let assert Ok(Nil) = gate("/srv/work/lib", "read")
  let assert Error(reason) = gate("/srv/elsewhere", "read")
  assert string.contains(reason, "profile \"narrow\"")
  assert string.contains(reason, "/add-dir")

  // Reading is not implied by writing's opposite: a table of readable roots
  // alone admits no write addition.
  let reads_only =
    approval_ceiling.Ceiling(..approval_ceiling.nothing(), readable_roots: [
      "/srv/read",
    ])
  let assert Ok(Nil) =
    serve.directory_admission(Some(#("narrow", reads_only)))(
      "/srv/read",
      "read",
    )
  let assert Error(_) =
    serve.directory_admission(Some(#("narrow", reads_only)))(
      "/srv/read",
      "write",
    )
}

const ceiling_root = "build/serve-test-tool-ceiling"

// Reads one strand's stored active tools.
fn active_tools(booted: serve.Booted, strand: String) -> List(String) {
  let assert Ok(Some(cell)) =
    session.strand_configuration(booted.instance.runtime.session, strand)
  cell.value.active_tool_names
}

// A profile's `tools` ceiling is put to the strands a session already holds,
// at every open. The seed is written once, so a session opened under no
// ceiling and reopened under a narrow one would otherwise keep every tool its
// wider list held, while the hub's ceiling only bounds later changes.
pub fn a_reopened_session_narrows_its_strands_to_the_profiles_tools_test() {
  let _stale = simplifile.delete(ceiling_root)
  let assert Ok(Nil) = simplifile.create_directory_all(ceiling_root <> "/work")
    as "the workspace must exist"

  // With no ceiling the main strand is seeded with what the host registered.
  let assert Ok(first) = serve.boot(settings_under(ceiling_root))
    as "a session with no ceiling boots"
  let wide = active_tools(first, "main")
  assert list.contains(wide, "bash")
  assert list.contains(wide, "fs_read")
  assert !list.contains(wide, "advise")
  serve.shutdown(first)

  // The same session under a narrower profile: the stored list is the part
  // of the old one the profile names, in sorted order.
  let narrow =
    serve.Settings(
      ..settings_under(ceiling_root),
      tool_ceiling: Some(["fs_read", "bash", "grep"]),
    )
  let assert Ok(second) = serve.boot(narrow)
    as "a session reopens under a narrower ceiling"
  assert active_tools(second, "main") == ["bash", "fs_read", "grep"]
  serve.shutdown(second)

  // A third open under a wider profile does not widen the narrowed list back:
  // the hub's ceiling bounds later changes and the stored list is the one left.
  let assert Ok(third) = serve.boot(settings_under(ceiling_root))
    as "a session reopens under no ceiling"
  assert active_tools(third, "main") == ["bash", "fs_read", "grep"]
  serve.shutdown(third)
}

// A fresh session under a ceiling seeds its main strand with exactly the
// profile's tools, in sorted order: the order a provider cache prefixes on.
pub fn a_fresh_session_seeds_its_strand_sorted_under_a_ceiling_test() {
  let root = ceiling_root <> "-fresh"
  let _stale = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/work")
    as "the workspace must exist"
  let ceiling =
    serve.Settings(
      ..settings_under(root),
      tool_ceiling: Some(["grep", "fs_read", "bash"]),
    )
  let assert Ok(booted) = serve.boot(ceiling)
    as "a session under a ceiling boots"
  assert active_tools(booted, "main") == ["bash", "fs_read", "grep"]
  serve.shutdown(booted)
}

const profile_pin_root = "build/serve-test-profile-pin"

/// A session with no evolution wiring has no profile to choose from, so it
/// must leave the profile pin unset. Pinning its empty list would read back as
/// a durable choice of no profiles and stop the session adopting a selection
/// at any later boot that has wiring. This boot has no code-mode host, which
/// is the shape of every executor session.
pub fn an_unwired_boot_makes_no_profile_choice_test() {
  let _stale = simplifile.delete(profile_pin_root)
  let assert Ok(Nil) =
    simplifile.create_directory_all(profile_pin_root <> "/work")
    as "the workspace must exist"

  let assert Ok(first) = serve.boot(settings_under(profile_pin_root))
    as "an unwired boot must succeed"
  assert system_prompt.pinned_profiles_in(first.instance.runtime.session)
    == Ok(None)
  serve.shutdown(first)

  let assert Ok(second) = serve.boot(settings_under(profile_pin_root))
    as "a reopened unwired session must boot"
  assert system_prompt.pinned_profiles_in(second.instance.runtime.session)
    == Ok(None)
  serve.shutdown(second)
}

/// The enforcement demand is part of the prompt's durable identity. A
/// changed demand re-renders once so the prompt cannot claim a stronger
/// sandbox than the broker requires; the next boot at that demand reuses
/// the new bytes.
pub fn a_changed_enforcement_demand_repins_the_system_prompt_test() {
  let demand_root = "build/serve-test-prompt-demand"
  let _stale = simplifile.delete(demand_root)
  let workspace = demand_root <> "/work"
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
    as "the workspace must exist"

  let best_effort = settings_under(demand_root)
  let assert Ok(first) = serve.boot(best_effort)
    as "the first boot must succeed"
  assert first.instance.prompt.origin == system_prompt.Shipped
  assert string.contains(first.instance.prompt.text, "best-effort mode")
  let best_effort_text = first.instance.prompt.text
  serve.shutdown(first)

  let platform = serve.Settings(..best_effort, demand: exec.PlatformEnforcement)
  let assert Ok(second) = serve.boot(platform)
    as "the changed demand must render a truthful replacement"
  assert second.instance.prompt.origin == system_prompt.Shipped
  assert second.instance.prompt.fresh
  assert second.instance.prompt.text != best_effort_text
  assert !string.contains(second.instance.prompt.text, "best-effort mode")
  let platform_text = second.instance.prompt.text
  serve.shutdown(second)

  let assert Ok(third) = serve.boot(platform)
    as "the unchanged demand must reuse the replacement"
  assert third.instance.prompt.origin == system_prompt.Pinned
  assert !third.instance.prompt.fresh
  assert third.instance.prompt.text == platform_text
  serve.shutdown(third)
}

/// `LOOM_SYSTEM_PROMPT` still bypasses the pack entirely, and beats an
/// existing pin, because setting it is a deliberate act.
pub fn an_explicit_override_bypasses_the_pack_test() {
  let override_root = "build/serve-test-override"
  let _stale = simplifile.delete(override_root)
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(
        ..settings_under(override_root),
        system: Some("operator words only"),
      ),
    )
    as "the boot must succeed with an override"
  let assert Ok(Some(pinned)) = system_prompt.pinned(booted.instance.runtime)
    as "the override must be pinned"
  assert pinned == "operator words only"
  serve.shutdown(booted)
}

/// A pack handed in through `Settings.pack` is the one rendered and pinned,
/// whatever the environment would have said, and it names itself `Provided`.
pub fn a_provided_pack_is_the_one_rendered_and_pinned_test() {
  let pack_root = "build/serve-test-provided-pack"
  let _stale = simplifile.delete(pack_root)
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(
        ..settings_under(pack_root),
        pack: Some(provided_pack("PROVIDED-PACK-SENTINEL")),
      ),
    )
    as "the boot must succeed with a provided pack"
  let assert Ok(Some(pinned)) = system_prompt.pinned(booted.instance.runtime)
    as "the provided pack must be pinned"
  assert string.contains(pinned, "PROVIDED-PACK-SENTINEL")
  assert booted.instance.prompt.origin
    == system_prompt.Provided(label: "provided by the host")
  serve.shutdown(booted)
}

/// A provided pack that does not decode refuses the boot by naming itself,
/// rather than falling back to the shipped pack.
pub fn a_corrupt_provided_pack_refuses_the_boot_test() {
  let pack_root = "build/serve-test-corrupt-pack"
  let _stale = simplifile.delete(pack_root)
  let assert Error(reason) =
    serve.boot(serve.Settings(..settings_under(pack_root), pack: Some("{}")))
    as "a corrupt provided pack must refuse the boot"
  assert string.contains(reason, "provided by the host")
  assert string.contains(reason, "corrupt")
}

/// `system` still outranks a provided pack: the override bypasses packs.
pub fn an_override_outranks_a_provided_pack_test() {
  let pack_root = "build/serve-test-override-pack"
  let _stale = simplifile.delete(pack_root)
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(
        ..settings_under(pack_root),
        system: Some("operator words only"),
        pack: Some(provided_pack("PROVIDED-PACK-SENTINEL")),
      ),
    )
    as "the boot must succeed"
  let assert Ok(Some(pinned)) = system_prompt.pinned(booted.instance.runtime)
  assert pinned == "operator words only"
  serve.shutdown(booted)
}

fn provided_pack(sentinel: String) -> String {
  "%% loom-prompt-pack 1\n%% version provided\n%% section identity\n"
  <> sentinel
  <> "\n"
}

/// The assembled prompt reaches the wire, not just the durable cell. A
/// capturing transport takes the request the gateway would have sent and
/// the rendered `system` block is in its body — which is the only place
/// the pin is worth anything, and the one thing a pinned-cell assertion
/// alone would not notice going missing.
pub fn the_pinned_prompt_reaches_the_provider_request_test() {
  let wire_root = "build/serve-test-wire"
  let _stale = simplifile.delete(wire_root)
  let workspace = wire_root <> "/work"
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
    as "the workspace must exist"
  let sent = process.new_subject()
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(
        ..settings_under(wire_root),
        gateway: capturing_gateway(sent),
      ),
    )
    as "the boot must succeed"
  let assert Ok(Some(pinned)) = system_prompt.pinned(booted.instance.runtime)
    as "the boot must pin a system prompt"

  let assert Ok(_operation) =
    api.prompt(booted.instance.runtime, [
      message.UserMessage(
        content: [message.UserText(text: "hello", text_signature: None)],
        timestamp: 1,
        origin: None,
      ),
    ])
    as "the prompt must be accepted"
  let assert Ok(body) = process.receive(sent, within: 10_000)
    as "the gateway must have built a request"

  // The pinned bytes are what went out. Line by line, because the body is
  // JSON and the newlines inside the block are escaped there.
  list.each(string.split(pinned, on: "\n"), fn(line) {
    assert string.contains(body, line)
      as { "the system prompt line is missing from the wire: " <> line }
  })
  serve.shutdown(booted)
}

// A gateway whose transport hands the request it would have sent to a
// subject and then says nothing, so the operation stays in flight and the
// test owns the timing.
fn capturing_gateway(sent: Subject(String)) -> provider_gateway.Gateway {
  catalog.gateway(
    scripted_catalog(),
    transport: provider_test.transport(fn(request, _events) {
      process.send(sent, request.body)
    }),
    secrets: secret.from_list([#("ACME_KEY", "smoke-test-key")]),
    clock: clock.fixed(at: 0),
  )
}

// --- the host: what a death costs -------------------------------------------

/// A fatal tree death without its ledger cannot prove a clean provider drain.
///
/// The host still closes the listener and the rest of the stack, but it leaves
/// the lease to its TTL rather than letting a replacement overlap work whose
/// ownership record disappeared. Availability yields to the stream invariant.
///
/// The children this reaches are the ones a boot links to whichever
/// process ran it. Before the host existed that process was the one
/// waiting for `SIGTERM`, it did not trap exits, and the generated
/// runner above it turned the link into `init:stop(1)` with no cleanup at all.
pub fn a_fatal_drain_ledger_death_keeps_the_lease_test() {
  let fault_root = "build/serve-test-fault"
  let _stale = simplifile.delete(fault_root)
  let assert Ok(booted) = serve.boot(settings_under(fault_root))
    as "the server must boot"

  // The significant ledger is fatal by policy. Killing it directly makes the
  // absent-witness condition deterministic instead of racing the ledger's
  // orderly exit after a separately killed root.
  let assert Ok(ledger) =
    process.subject_owner(booted.instance.runtime.tree.drains)
  process.kill(ledger)

  let assert Ok(host.Faulted(child:, ..)) =
    process.receive(booted.instance.stops, within: 10_000)
    as "the host must report the fault rather than take the node with it"
  assert child == "the session tree"

  // Once both the root and its drain ledger are gone, no later caller can
  // prove whether detached provider work survived them. Failing closed keeps
  // the lease rather than overlapping an unverified predecessor.
  let assert Error(_) =
    session.open_sqlite(
      path: fault_root <> "/session.db",
      owner: "probe",
      lease_ttl_ms: 60_000,
      clock: clock.fixed(at: 0),
    )
    as "a missing drain witness must leave the lease held"
  let _sealed = session.close(booted.instance.runtime.session)

  // And the front door is shut: the teardown ran in full, not just far
  // enough to reach the lease.
  let base = "http://127.0.0.1:" <> int.to_string(booted.served.port)
  let assert Ok(health) = request.to(base <> "/healthz")
  assert httpc.send(health) |> result.is_error
    as "the listener must be closed once the host has torn the stack down"
}

/// The broker is captured by value, so its original process is a named fatal
/// child rather than a restartable service. Its death must report that exact
/// identity and release the writer lease through orderly host teardown.
pub fn a_linked_childs_death_releases_the_lease_test() {
  let fault_root = "build/serve-test-linked-fault"
  let _stale = simplifile.delete(fault_root)
  let assert Ok(booted) = serve.boot(settings_under(fault_root))
    as "the server must boot"

  let assert Ok(broker_pid) = broker.pid(booted.instance.broker)
    as "the broker must be alive"
  process.kill(broker_pid)

  let assert Ok(host.Faulted(child:, ..)) =
    process.receive(booted.instance.stops, within: 10_000)
    as "a linked child's death must be reported, not fatal by side effect"
  assert child == "the capability broker"

  let assert Ok(reopened) =
    session.open_sqlite(
      path: fault_root <> "/session.db",
      owner: "probe",
      lease_ttl_ms: 60_000,
      clock: clock.fixed(at: 0),
    )
    as "the writer lease must have been released, not left to its TTL"
  let _sealed = session.close(reopened)
}

/// The other half of the policy: the composition layer is supervised, so
/// a hub crash is a restart under the same name, not the end of the
/// server. The listener, the commit forwarder, and the provider tap all
/// address the hub by name, which is the whole reason this one can be
/// replaced in place — and the session is untouched, so the websocket
/// surface answers again.
pub fn a_hub_crash_restarts_rather_than_ending_the_server_test() {
  use serving, instance, incarnation, token <- with_daemon_instance
  let original_runtime = instance.runtime.tree.supervisor
  let runtime_monitor = process.monitor(original_runtime)
  let assert Ok(before) = addresses.owner(instance.gateway.name)
    as "the hub must be registered before the crash"
  process.kill(before)
  let assert poll.Answered(after) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case addresses.owner(instance.gateway.name) {
        Ok(pid) if pid != before -> poll.Done(pid)
        _ -> poll.Retry
      }
    })
    as "the hub must come back under the same name"
  assert after != before
  // The assembly owns its stop subject. This caller instead observes the
  // original runtime directly, without receiving another process's mailbox.
  assert process.new_selector()
    |> process.select_specific_monitor(runtime_monitor, fn(down) { down })
    |> process.selector_receive(250)
    == Error(Nil)
    as "a restartable child's crash must not stop the original runtime"
  process.demonitor_process(runtime_monitor)
  let id = ids.session_id_to_string(api.session_id(instance.runtime))
  let assert Ok(current) = manager.resolve(serving.ready.registry, id)
    as "hub recovery does not reopen or replace the admitted instance"
  assert current.runtime.tree.supervisor == original_runtime
  assert process.is_alive(original_runtime)
  let assert Ok(manager.View(status: manager.Resident(current_incarnation), ..)) =
    manager.get(serving.ready.registry, id)
    as "the same registry slot remains resident"
  assert current_incarnation == incarnation
  subscribed_cut(serving, current, incarnation, token)
}

/// A crash loop spends the service supervisor's restart budget, and then
/// the composition layer *is* fatal — but still orderly. "Restartable"
/// is a bounded promise, not an unbounded one.
pub fn an_unrecoverable_service_still_releases_the_lease_test() {
  let loop_root = "build/serve-test-service-loop"
  let _stale = simplifile.delete(loop_root)
  let assert Ok(booted) = serve.boot(settings_under(loop_root))
    as "the server must boot"

  // One kill more than the budget, each waiting for the replacement so
  // the intensity counter sees distinct restarts.
  kill_hub_repeatedly(
    booted,
    Ok(before_the_loop(booted)),
    serve.service_restart_intensity + 1,
  )

  let assert Ok(host.Faulted(child:, ..)) =
    process.receive(booted.instance.stops, within: 10_000)
    as "a spent restart budget must end the server, in order"
  assert child == "the service supervisor"

  let assert Ok(reopened) =
    session.open_sqlite(
      path: loop_root <> "/session.db",
      owner: "probe",
      lease_ttl_ms: 60_000,
      clock: clock.fixed(at: 0),
    )
    as "the writer lease must have been released, not left to its TTL"
  let _sealed = session.close(reopened)
}

fn before_the_loop(booted: serve.Booted) -> process.Pid {
  let assert Ok(pid) = settled_hub_pid(booted, 400)
    as "the hub must be registered before the crash loop"
  pid
}

// Kills the hub `times` over, each time waiting for the supervisor to
// put a *different* pid under the name, so every kill costs a restart
// rather than landing on a corpse.
fn kill_hub_repeatedly(
  booted: serve.Booted,
  current: Result(process.Pid, Nil),
  times: Int,
) -> Nil {
  case current, times <= 0 {
    _, True -> Nil
    Error(Nil), _ -> Nil
    Ok(pid), False -> {
      process.kill(pid)
      kill_hub_repeatedly(
        booted,
        replacement_hub_pid(booted, pid, 400),
        times - 1,
      )
    }
  }
}

// The pid under the hub's name once it is neither missing nor the one
// that was just killed.
fn replacement_hub_pid(
  booted: serve.Booted,
  before: process.Pid,
  attempts: Int,
) -> Result(process.Pid, Nil) {
  case hub_pid(booted) {
    Ok(pid) if pid != before -> Ok(pid)
    _ ->
      case attempts <= 0 {
        True -> Error(Nil)
        False -> {
          process.sleep(5)
          replacement_hub_pid(booted, before, attempts - 1)
        }
      }
  }
}

// The hub registers under a name the boot minted, so the only handle a
// test has on it is the gateway record the server holds.
fn hub_pid(booted: serve.Booted) -> Result(process.Pid, Nil) {
  addresses.owner(booted.instance.gateway.name)
}

// The pid once the supervisor has finished replacing it, or `Error(Nil)`
// if it never comes back.
fn settled_hub_pid(
  booted: serve.Booted,
  attempts: Int,
) -> Result(process.Pid, Nil) {
  case hub_pid(booted) {
    Ok(pid) -> Ok(pid)
    Error(Nil) ->
      case attempts <= 0 {
        True -> Error(Nil)
        False -> {
          process.sleep(5)
          settled_hub_pid(booted, attempts - 1)
        }
      }
  }
}

/// `shutdown` returns only once the teardown that releases the writer lease
/// has finished, even when a fault started that teardown first.
///
/// This is the interleaving behind a hosted failure where a boot straight
/// after `shutdown` found the old incarnation's lease. Stopping the listener
/// is a fatal death, so the host begins its teardown, and with the storage
/// actor suspended that teardown gets past the drain witness but cannot reach
/// the release. A shutdown that ran a second teardown of its own found the
/// witness gone and returned at once, lease still held. A shutdown that asks
/// the host waits on the one teardown there is.
pub fn a_shutdown_beside_the_hosts_teardown_returns_after_the_release_test() {
  let race_root = "build/serve-test-shutdown-race"
  let _stale = simplifile.delete(race_root)
  let assert Ok(booted) = serve.boot(settings_under(race_root))
    as "the server must boot"
  let storage = booted.instance.storage_owner
  let assert Ok(ledger) =
    process.subject_owner(booted.instance.runtime.tree.drains)
  let root_down = process.monitor(booted.instance.runtime.tree.supervisor)
  let ledger_down = process.monitor(ledger)

  // The root and its ledger are gone once the host holds the witness, and
  // from then on its teardown is parked on the suspended storage actor
  // with the lease row still in the file.
  let assert True = suspend(storage)
  server.stop(booted.served)
  let assert Ok(_) = await_down(root_down)
    as "the host's teardown must stop the session tree"
  let assert Ok(_) = await_down(ledger_down)
    as "the host's teardown must retire the drain ledger"

  // The caller asks from a process of its own, so this one stays free to
  // watch it and to release the storage actor afterwards.
  let returned = process.new_subject()
  let caller =
    process.spawn(fn() {
      serve.shutdown(booted)
      process.send(returned, Nil)
    })
  let owner = host.pid(booted.host)
  let assert poll.Answered(Nil) =
    poll.until(within: 10_000, every: 5, attempt: fn() {
      case list.contains(monitored_by(owner), caller) {
        True -> poll.Done(Nil)
        False -> poll.Retry
      }
    })
    as "the shutdown must wait on the host rather than tear down itself"

  // The release is still unreachable, so a caller that is waiting on the
  // host cannot have returned yet.
  assert process.receive(returned, within: 0) == Error(Nil)
  let assert True = resume(storage)
  let assert Ok(Nil) = process.receive(returned, within: 10_000)
    as "the shutdown must return once the host's teardown finishes"
  let assert Ok(reopened) =
    session.open_sqlite(
      path: race_root <> "/session.db",
      owner: "probe",
      lease_ttl_ms: 60_000,
      clock: clock.fixed(at: 0),
    )
    as "the lease must be released by the time shutdown returns"
  let _sealed = session.close(reopened)
}

fn await_down(monitor: process.Monitor) -> Result(process.Down, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down })
  |> process.selector_receive(10_000)
}

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume(pid: process.Pid) -> Bool

@external(erlang, "client_test_ffi", "monitored_by")
fn monitored_by(pid: process.Pid) -> List(process.Pid)

// --- the base policy the server refuses to boot on -------------------------

pub fn a_base_policy_the_sandbox_can_enforce_boots_test() {
  assert workspace_policy.base_policy_fault(workspace_policy.base_policy(
      "/work",
    ))
    == Ok(Nil)
}

// --- what the daemon masks under its state root ----------------------------

pub fn the_state_root_masks_name_the_secrets_and_not_the_root_test() {
  // The grain the shipped daemon got wrong. Masking `~/.loom` whole
  // denied reads over the working directory of a session opened on it,
  // and every jailed call came back `getcwd: cannot access parent
  // directories`. The list must therefore name what a jail must not
  // reach and stop there.
  let masks = workspace_policy.state_root_mask_candidates("/home/o/.loom")

  let secrets = [
    "/home/o/.loom/owner.token",
    "/home/o/.loom/tokens",
    "/home/o/.loom/sessions",
    "/home/o/.loom/catalogue.db",
    "/home/o/.loom/workspaces",
    "/home/o/.loom/domains",
    "/home/o/.loom/repository-snapshots",
    "/home/o/.loom/states",
    "/home/o/.loom/locks",
    "/home/o/.loom/daemon.lock",
    "/home/o/.loom/launch.lock",
    "/home/o/.loom/endpoints",
    "/home/o/.loom/daemon.endpoint",
    // The code-mode socket root (#611): masked from every jail, and
    // lifted only in a satellite's own base for its own directory.
    "/home/o/.loom/run",
  ]
  list.each(secrets, fn(entry) {
    assert list.contains(masks, entry) as { "masked: " <> entry }
  })

  // The root itself is not a mask, which is the whole of the fix, and
  // neither is anything an operator has a legitimate reason to edit.
  // The catalogues name environment variables; they hold no secret.
  let allowed = [
    "/home/o/.loom",
    "/home/o/.loom/loom.toml",
    "/home/o/.loom/loom-glm.toml",
    "/home/o/.loom/extensions",
    "/home/o/.loom/logs",
    "/home/o/.loom/daemon.log",
  ]
  list.each(allowed, fn(entry) {
    assert !list.contains(masks, entry) as { "not masked: " <> entry }
  })
}

pub fn the_state_root_masks_carry_the_sqlite_side_files_test() {
  // A write to `catalogue.db-wal` is the same forgery one filename to
  // the right: WAL frame checksums are not cryptographic, so a crafted
  // frame is served as content on the next read.
  let masks = workspace_policy.state_root_mask_candidates("/home/o/.loom")
  list.each(["-wal", "-shm", "-journal"], fn(suffix) {
    assert list.contains(masks, "/home/o/.loom/catalogue.db" <> suffix)
      as { "catalogue side file " <> suffix }
  })

  // The session databases have the same family, and their directory
  // mask covers all of it at once — a per-file enumeration there would
  // be a mask per session and could not be written as a function of the
  // root anyway.
  assert list.contains(masks, "/home/o/.loom/sessions")
}

pub fn a_workspace_on_the_state_root_is_a_policy_the_server_boots_on_test() {
  // The operator's case: a session opened on `~/.loom` to edit
  // `loom.toml`. The masks are composed exactly as `resolve_managed`
  // composes them, and the workspace survives.
  let base =
    workspace_policy.protecting_state_root(
      workspace_policy.base_policy("/home/o/.loom"),
      "/home/o/.loom",
    )
  assert workspace_policy.base_policy_fault(base) == Ok(Nil)

  // And the secrets are still masked from that session's jail, which is
  // the half the fix must not have traded away.
  assert list.contains(base.protected, "/home/o/.loom/owner.token")
  assert list.contains(base.protected, "/home/o/.loom/sessions")
}

pub fn standing_guest_secrets_are_state_root_masks_test() {
  // `loom vm up` keeps each guest's bundles, the orchestrator's credentials
  // and a guest root holding the executor's key and cookie under the state
  // root's `vm` directory, and every distributed daemon's cookie is the
  // home's `.erlang.cookie`. Either pair would let a jailed process join this
  // daemon's distribution as a pinned node, so both are mask candidates.
  let masks = workspace_policy.state_root_mask_candidates("/home/o/.loom")
  assert list.contains(masks, "/home/o/.loom/vm")

  case workspace_policy.home_directory() {
    Some(home) -> {
      // The cookie is masked only when it exists, because masking a missing
      // path makes bwrap create a directory there.
      let cookie = home <> "/.erlang.cookie"
      assert list.contains(masks, cookie)
        == { simplifile.is_file(cookie) == Ok(True) }
      assert list.contains(masks, home <> "/.loom/vm")
    }
    None -> Nil
  }
}

pub fn a_node_credential_is_masked_and_a_missing_one_is_skipped_test() {
  // ADR-022 D2: a distributed node's TLS key and cookie live outside its
  // state root, so only this protector keeps them from a jailed child. The
  // key exists and is masked; the cookie path is absent and is skipped,
  // because the jail refuses to mask a missing path and would refuse the
  // whole session rather than one entry.
  let directory =
    "build/node-credentials-"
    <> string.lowercase(bit_array.base16_encode(token.production_entropy()(4)))
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the test directory is created"
  let key = directory <> "/key.pem"
  let cookie = directory <> "/.erlang.cookie"
  let assert Ok(Nil) = simplifile.write(key, "not a real key")
    as "the key is written"

  let base =
    workspace_policy.protecting_node_credentials(
      workspace_policy.base_policy("/work"),
      [key, cookie],
    )
  let _ = simplifile.delete_all([directory])

  assert list.contains(base.protected, key)
  assert !list.contains(base.protected, cookie)
}

pub fn a_workspace_equal_to_a_masked_entry_refuses_the_boot_test() {
  let base =
    workspace_policy.protecting_state_root(
      workspace_policy.base_policy("/home/o/.loom/sessions"),
      "/home/o/.loom",
    )
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a workspace on the sessions directory refuses the boot"
  assert string.contains(reason, "/home/o/.loom/sessions")
  assert string.contains(reason, "Choose another directory")
}

pub fn a_workspace_under_a_masked_entry_refuses_the_boot_test() {
  // Under rather than equal, and the refusal must name the *entry* so
  // the operator knows which directory is the one they cannot have.
  let base =
    workspace_policy.protecting_state_root(
      workspace_policy.base_policy("/home/o/.loom/tokens/scratch"),
      "/home/o/.loom",
    )
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a workspace under the tokens directory refuses the boot"
  assert string.contains(reason, "`/home/o/.loom/tokens`")
  assert string.contains(reason, "/home/o/.loom/tokens/scratch")
}

pub fn a_relative_protected_entry_refuses_the_boot_test() {
  // The finding this check exists for. A relative `protected` entry
  // normalizes to `/.git` in the harness's own path work, where it is
  // under no workspace and covers nothing — so the operator who wrote it
  // gets a session that protects nothing while reading as though it
  // does. The jail refuses the very same value (`policy.validate`), and
  // two enforcement points disagreeing is exactly what must not ship.
  // Refused at boot, before a directory is made or a helper is spawned,
  // because the alternative is learning about it from the first tool
  // call of a live session.
  let base =
    policy.SandboxPolicy(..workspace_policy.base_policy("/work"), protected: [
      ".git",
    ])
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a relative protected entry refuses the boot"
  assert string.contains(reason, "base policy")
  assert string.contains(reason, ".git")
  assert string.contains(reason, "not absolute")
}

pub fn a_relative_writable_root_refuses_the_boot_test() {
  // Same check, the other kind of path: `validate` is one rule over
  // every path a policy names, and this server refuses on all of them
  // rather than on the one that prompted the check.
  let base =
    policy.SandboxPolicy(
      ..workspace_policy.base_policy("/work"),
      writable_roots: [
        "work",
      ],
    )
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a relative writable root refuses the boot"
  assert string.contains(reason, "`work` is not absolute")
}

pub fn a_negative_limit_refuses_the_boot_naming_the_field_test() {
  let base = workspace_policy.base_policy("/work")
  let limits = policy.Limits(..base.limits, wall_s: -1)
  let assert Error(reason) =
    workspace_policy.base_policy_fault(policy.SandboxPolicy(..base, limits:))
    as "a negative limit refuses the boot"
  assert string.contains(reason, "wall_s")
  assert string.contains(reason, "cannot be negative")
}

pub fn a_scratch_of_the_host_root_refuses_the_boot_test() {
  let base =
    policy.SandboxPolicy(
      ..workspace_policy.base_policy("/work"),
      scratch: policy.ScratchPath(path: "/"),
    )
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a scratch of the host root refuses the boot"
  assert string.contains(reason, "Landlock")
}

pub fn the_boot_itself_refuses_before_anything_is_spawned_test() {
  // Not just the pure check: `assemble` asks it first, so no session
  // file, no lease, no helper pool. The session path is one this test
  // has never created, and the refusal must be about the policy rather
  // than about the missing directory.
  let boot_root = "build/serve-test-policy-fault"
  let _stale = simplifile.delete(boot_root)
  let settings = settings_under(boot_root)
  let base =
    policy.SandboxPolicy(..settings.base_policy, protected: ["relative/entry"])
  let assert Error(reason) =
    serve.boot(serve.Settings(..settings, base_policy: base))
    as "the boot refuses a base policy the sandbox cannot enforce"
  assert string.contains(reason, "relative/entry")
  // Nothing was prepared: the check runs before `prepare_directories`.
  assert simplifile.is_directory(boot_root) == Ok(False)
}

// --- the triggered-rule scanner's presence (issue #27) ---------------------

const rules_root = "build/serve-test-rules"

// A server nobody configured rules for runs exactly the processes it ran
// before rules existed. Not a scanner holding an empty list: no scanner,
// and one log line saying so — the `codemode.unavailable` posture, for
// the same reason.
pub fn a_boot_with_no_rules_starts_no_scanner_test() {
  let _stale = simplifile.delete(rules_root)
  let assert Ok(booted) = serve.boot(settings_under(rules_root))
    as "the server must boot with no rules configured"
  assert booted.instance.rulescan == None
  serve.shutdown(booted)
}

// And a server that *was* configured runs one, under the restartable
// service supervisor, addressable by the name the writer subscribes to.
pub fn a_boot_with_rules_runs_a_supervised_scanner_test() {
  let _stale = simplifile.delete(rules_root <> "-on")
  let base = settings_under(rules_root <> "-on")
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(..base, rules: [
        rules.Rule(
          name: "schema-gate",
          triggers: ["ALTER TABLE"],
          body: "Run the schema gate first.",
        ),
      ]),
    )
    as "the server must boot with a rule configured"
  let assert Some(name) = booted.instance.rulescan
    as "a configured rule must name a scanner"
  let assert Ok(_pid) = addresses.owner(name)
    as "the scanner must be registered under that name"
  serve.shutdown(booted)
}

const schedules_root = "build/serve-test-schedules"

// The same posture as rules: a server nobody configured schedules for
// starts no scanner at all.
pub fn a_boot_with_no_schedules_starts_no_scanner_test() {
  let _stale = simplifile.delete(schedules_root)
  let assert Ok(booted) = serve.boot(settings_under(schedules_root))
    as "the server must boot with no schedules configured"
  assert booted.instance.schedulescan == None
  serve.shutdown(booted)
}

// And a server that *was* configured runs one, under the restartable
// service supervisor, addressable by the name it registered under — not
// a writer subscriber, unlike the rule scanner, but still reached by
// name for the same restart-transparency reason.
pub fn a_boot_with_schedules_runs_a_supervised_scanner_test() {
  let _stale = simplifile.delete(schedules_root <> "-on")
  let base = settings_under(schedules_root <> "-on")
  let assert Ok(booted) =
    serve.boot(
      serve.Settings(..base, schedules: [
        schedule.Schedule(
          name: "heartbeat",
          target: "main",
          owner: schedule.OperatorOwned,
          timing: schedule.Interval(
            seconds: 300,
            expiry: schedule.Expiry(max_fires: 1000, expires_after_s: 604_800),
          ),
          wake: schedule.SteersOnly,
          body: "Check on things.",
        ),
      ]),
    )
    as "the server must boot with a schedule configured"
  let assert Some(name) = booted.instance.schedulescan
    as "a configured schedule must name a scanner"
  let assert Ok(_pid) = addresses.owner(name)
    as "the scanner must be registered under that name"
  serve.shutdown(booted)
}

// --- the operator's [tools] table (network egress, environment) -----------

// A `[tools]` table an operator opted in with: egress on, one name read
// from the host, one literal.
fn networked_tools() -> catalog.ToolsConfig {
  catalog.ToolsConfig(
    network: catalog.ToolNetworkFull,
    env: ["GH_TOKEN"],
    path: ["/opt/homebrew/bin"],
    set: [
      #("GH_CONFIG_DIR", "/home/me/.config/gh"),
    ],
    lsp_tools: catalog.LspToolsOff,
    disabled: [],
  )
}

// A host environment with `GH_TOKEN` set and nothing else, so the skip
// path is exercised by a name that is genuinely absent rather than by
// one this machine happens not to have.
fn host_reading(name: String) -> Result(String, Nil) {
  case name {
    "GH_TOKEN" -> Ok("gho_secret")
    _other -> Error(Nil)
  }
}

pub fn the_tool_environment_appends_after_the_server_owned_names_test() {
  let #(environment, unset) =
    workspace_policy.tool_environment(
      "/work",
      None,
      None,
      networked_tools(),
      reading: host_reading,
    )
  assert environment
    == [
      #("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"),
      #("HOME", "/work/.codemode/home"),
      #("GIT_CONFIG_GLOBAL", "/work/.codemode/home/gitconfig"),
      #("TMPDIR", "/work/.codemode/tmp"),
      #("LOOM_SCRATCH_DIR", ""),
      #("GH_TOKEN", "gho_secret"),
      #("GH_CONFIG_DIR", "/home/me/.config/gh"),
    ]
  assert unset == []
}

pub fn configured_tools_precede_system_launchers_test() {
  // Configured and host directories precede both the bundled release compiler
  // and system launchers, while the bundled directory remains ahead of `/usr/bin`.
  let #(environment, _unset) =
    workspace_policy.tool_environment(
      "/work",
      Some("/tool/bin:/usr/bin:/bin"),
      None,
      networked_tools(),
      reading: fn(_name) { Error(Nil) },
    )
  let assert Ok(path) = list.key_find(environment, "PATH")
  assert path == "/opt/homebrew/bin:/tool/bin:/usr/bin:/bin"
}

pub fn host_otp_precedes_bundled_release_erts_in_tool_environment_test() {
  // A packaged release's `/release/bin` and `erts-<vsn>/bin` carry a pinned
  // `gleam` and bare satellite ERTS (without `eunit`). Configured and host
  // directories precede both so workspace builds use the operator's `gleam`
  // and full OTP, while the release directories still precede `/usr/local/bin`.
  let #(environment, _unset) =
    workspace_policy.tool_environment(
      "/work",
      Some("/release/bin:/release/erts-17.0.5/bin:/usr/local/bin:/usr/bin:/bin"),
      None,
      networked_tools(),
      reading: fn(name) {
        case name {
          "PATH" -> Ok("/owner/tools/gleam-1.19.2:/usr/local/bin:/usr/bin:/bin")
          _ -> Error(Nil)
        }
      },
    )
  let assert Ok(path) = list.key_find(environment, "PATH")
    as "tool environment always carries PATH"
  assert path
    == "/opt/homebrew/bin:/owner/tools/gleam-1.19.2:/release/bin:/release/erts-17.0.5/bin:/usr/local/bin:/usr/bin:/bin"
}

pub fn an_unset_configured_name_is_skipped_and_reported_test() {
  // Skipped, not defaulted to the empty string: a `gh` handed
  // `GH_TOKEN=""` reads as logged out in a way no operator asked for.
  let tools =
    catalog.ToolsConfig(..networked_tools(), env: ["GH_TOKEN", "NO_SUCH_VAR"])
  let #(environment, unset) =
    workspace_policy.tool_environment(
      "/work",
      None,
      None,
      tools,
      reading: host_reading,
    )
  assert list.key_find(environment, "NO_SUCH_VAR") == Error(Nil)
  assert list.key_find(environment, "GH_TOKEN") == Ok("gho_secret")
  assert unset == ["NO_SUCH_VAR"]
}

pub fn the_default_tools_table_leaves_the_environment_alone_test() {
  let #(environment, unset) =
    workspace_policy.tool_environment(
      "/work",
      None,
      None,
      catalog.default_tools(),
      reading: host_reading,
    )
  assert environment
    == workspace_policy.session_environment("/work", None, None)
  assert unset == []
}

pub fn host_path_discovery_needs_no_per_tool_directory_list_test() {
  let #(environment, unset) =
    workspace_policy.tool_environment(
      "/work",
      Some("/bundled/bin:/usr/bin:/bin"),
      None,
      catalog.default_tools(),
      reading: fn(name) {
        case name {
          "PATH" -> Ok("/owner/custom-sdk/bin::/another/installation/bin")
          _ -> Error(Nil)
        }
      },
    )
  assert list.key_find(environment, "PATH")
    == Ok(
      "/owner/custom-sdk/bin:/another/installation/bin:/bundled/bin:/usr/bin:/bin",
    )
  assert list.key_find(environment, "HOME") == Ok("/work/.codemode/home")
  assert list.key_find(environment, "TMPDIR") == Ok("/work/.codemode/tmp")
  assert list.key_find(environment, "LOOM_SCRATCH_DIR") == Ok("")
  assert unset == []
}

pub fn a_proxy_posture_becomes_a_proxy_policy_without_an_address_test() {
  let base = policy.workspace_default("/work")
  let proxied =
    catalog.ToolsConfig(
      ..networked_tools(),
      network: catalog.ToolNetworkProxy(allow: ["github.com"], deny: [
        "evil.com",
      ]),
    )
  let under = workspace_policy.under_tools_config(base, proxied)

  // The empty address says the helper chooses the proxy per execution.
  assert under.network
    == policy.NetworkProxy(allow: ["github.com"], deny: ["evil.com"], proxy: "")
}

pub fn a_full_network_table_opens_the_base_policy_test() {
  // Both halves matter and neither implies the other: the network is
  // what the meet takes from the base, and the allowlist is what stops
  // the same meet dropping the names out of the shell's environment.
  let base =
    policy.SandboxPolicy(
      ..workspace_policy.base_policy("/work"),
      network: policy.NetworkOff,
    )
  let opened = workspace_policy.under_tools_config(base, networked_tools())
  assert opened.network == policy.NetworkFull
  assert list.contains(opened.env_allow, "GH_TOKEN")
  assert list.contains(opened.env_allow, "GH_CONFIG_DIR")
  // Nothing else about the base moved.
  assert opened.writable_roots == base.writable_roots
  assert opened.protected == base.protected
}

pub fn the_default_tools_table_keeps_the_development_policy_test() {
  let base = workspace_policy.base_policy("/work")
  let unchanged =
    workspace_policy.under_tools_config(base, catalog.default_tools())
  assert unchanged == base
}

/// Every environment name an imported hook's process asks for is a
/// name the session base allows.
///
/// The subset is the whole of it. `hookrunner.call_spec` derives its
/// `env_allow` requirement from the keys of the environment the server
/// composed, `policy.meet` intersects that with the base, and the
/// spec's `RefuseNarrowed` response turns any shortfall into a
/// refusal before a process exists — so a name the base withholds is
/// not a missing variable, it is every hook of the session refused.
pub fn the_imported_hook_environment_is_a_subset_of_the_base_test() {
  // The base a session actually composes, not a pipeline retyped here:
  // a step dropped from `session_base` has to be what this notices.
  let settings = settings_under("build/serve-test-hook-env")
  let base =
    workspace_policy.session_base(
      basis(settings),
      Some(owner_files(settings)),
      Error("no toolchain for this fixture"),
    )

  // The names `with_imported_hooks` puts in the runner's environment:
  // the session's own four, plus the contract's project directory.
  let asked =
    list.append(
      list.map(
        workspace_policy.session_environment(settings.workspace, None, None),
        fn(pair) { pair.0 },
      ),
      ["CLAUDE_PROJECT_DIR"],
    )

  assert list.contains(base.env_allow, "CLAUDE_PROJECT_DIR")
  assert list.contains(base.env_allow, "LOOM_SCRATCH_DIR")
  assert list.all(asked, fn(name) { list.contains(base.env_allow, name) })
}

const networked_root = "build/serve-test-network"

// The whole boot on an egress-on catalogue: the composed base policy is
// still one the sandbox can enforce, so the server comes up rather than
// refusing at `base_policy_fault`.
pub fn a_boot_with_full_network_configured_comes_up_test() {
  let _stale = simplifile.delete(networked_root)
  let base = settings_under(networked_root)
  let assert Ok(booted) =
    serve.boot(serve.Settings(..base, tools: networked_tools()))
    as "the server must boot with network egress configured"
  serve.shutdown(booted)
}

// --- the code-mode mount plan (#242) ---------------------------------------

// The two halves of one statement: the session base says what code mode
// may reach, `codemode/launch.node_requirements` says what a satellite
// needs, and composition takes the meet by path. These tests hold the two
// against each other, because a drift between them is not a compile
// error — it is a session in which every code-mode execution is refused.

fn a_toolchain() -> codemode.Toolchain {
  codemode.toolchain(
    gleam_path: "/opt/homebrew/bin/gleam",
    erl_path: "/usr/lib/erlang/bin/erl",
    seed_root: "/opt/loom/share/codemode-seed",
  )
}

pub fn the_base_admits_the_toolchain_as_mounts_test() {
  let admitted =
    workspace_policy.admitting_codemode(
      workspace_policy.base_policy("/work"),
      Ok(a_toolchain()),
    )
  assert list.map(admitted.mounts, fn(mount) { mount.path })
    == ["/usr/lib/erlang", "/opt/loom/share/codemode-seed", "/opt/homebrew/bin"]
}

// The build plane admits the toolchain into its own base, and the
// extension fixtures admit it again on top, which is the shape that
// refused every extension node with a duplicate seed mount on the first
// narrowed run. Admitting twice must be admitting once.
pub fn admitting_the_toolchain_twice_admits_it_once_test() {
  let once =
    workspace_policy.admitting_codemode(
      workspace_policy.base_policy("/work"),
      Ok(a_toolchain()),
    )
  let twice = workspace_policy.admitting_codemode(once, Ok(a_toolchain()))
  assert twice == once
  assert policy.validate(twice) == Ok(Nil)
}

pub fn a_host_without_a_toolchain_admits_nothing_test() {
  // A host that registers no `code_mode` tool launches no satellite, so a
  // mount for it would be a region granted for nothing.
  let base = workspace_policy.base_policy("/work")
  assert workspace_policy.admitting_codemode(base, Error("no gleam on PATH"))
    == base
}

pub fn the_admitted_base_is_one_the_sandbox_can_enforce_test() {
  // `validate` refuses a mount that overlaps a `protected` entry, and the
  // session base protects the workspace's blob store. The toolchain lives
  // outside every workspace, so the two never meet; a policy that put
  // them in one region would fail the boot rather than this test, which is
  // why the check is worth stating here where the shape is visible.
  let admitted =
    workspace_policy.admitting_codemode(
      workspace_policy.base_policy("/work"),
      Ok(a_toolchain()),
    )
  assert workspace_policy.base_policy_fault(admitted) == Ok(Nil)
}

pub fn the_base_and_the_node_compose_without_narrowing_test() {
  // The property the whole item rests on: the base carries exactly what
  // the launcher requires, so the meet is the requirements and no mount is
  // lost on the way into the jail.
  let mounts = codemode.toolchain_mounts(a_toolchain())
  let base =
    workspace_policy.admitting_codemode(
      workspace_policy.base_policy("/work"),
      Ok(a_toolchain()),
    )
  let requirements = policy.SandboxPolicy(..base, mounts:)
  let #(effective, narrowings) =
    policy.compose(base:, requirements:, grants: [])
  assert narrowings == []
  assert effective.mounts == mounts
}

pub fn a_base_missing_a_toolchain_mount_refuses_the_node_test() {
  // The refusal an operator has to be able to act on. Without it a
  // narrowed base would produce a satellite that boots into a jail with no
  // ERTS tree and dies with nothing to read.
  let mounts = codemode.toolchain_mounts(a_toolchain())
  let base = workspace_policy.base_policy("/work")
  let requirements = policy.SandboxPolicy(..base, mounts:)
  let #(_effective, narrowings) =
    policy.compose(base:, requirements:, grants: [])
  assert list.length(narrowings) == 3
}

pub fn the_state_root_masks_do_not_meet_the_toolchain_mounts_test() {
  // The one shape that could refuse a boot: `validate` rejects a mount
  // overlapping a `protected` entry, and `resolve_managed` adds the
  // daemon's state-root masks to every session's base. They cannot
  // overlap, because every mask is a named path *under* the state root
  // and the toolchain lives in an install prefix, but the check is cheap
  // and the failure would be a daemon that refuses every session.
  let admitted =
    workspace_policy.base_policy("/work")
    |> workspace_policy.protecting_state_root("/home/o/.loom")
    |> workspace_policy.admitting_codemode(Ok(a_toolchain()))
  assert workspace_policy.base_policy_fault(admitted) == Ok(Nil)
}

pub fn a_hook_runs_under_the_assembled_session_base_test() {
  // The drift this holds shut: hooks fire on the harness's own timeline,
  // so their coordinates are built once at assembly rather than borrowed
  // from a run. Built from the settings' own policy they would carry
  // neither the toolchain mounts an extension node requires nor the
  // index, memory and worktree masks the session runs under, and every
  // hook-fired launch would meet three required mounts against an empty
  // base list and be refused.
  let settings = settings_under("hook-base")
  let assembled =
    settings.base_policy
    |> workspace_policy.protecting_index(
      settings.workspace <> "/.loom/index.sqlite",
    )
    |> workspace_policy.admitting_codemode(Ok(a_toolchain()))
  assert assembled != settings.base_policy
  let at =
    serve.hook_coordinates(settings, assembled, 7, clock.fixed(at: 0), [])
  assert at.base_policy == assembled
}

pub fn a_toolchain_inside_the_state_root_refuses_the_boot_test() {
  // And the pathological arrangement is refused by name rather than
  // enforced differently on the two platforms: a seed unpacked inside the
  // daemon's own sessions directory is a mount over a mask.
  let inside =
    codemode.toolchain(
      gleam_path: "/opt/homebrew/bin/gleam",
      erl_path: "/usr/bin/erl",
      seed_root: "/home/o/.loom/sessions/seed",
    )
  let admitted =
    workspace_policy.base_policy("/work")
    |> workspace_policy.protecting_state_root("/home/o/.loom")
    |> workspace_policy.admitting_codemode(Ok(inside))
  assert workspace_policy.base_policy_fault(admitted) != Ok(Nil)
}

// A merged-usr host with `/bin` first on PATH: `erl` is found at
// `/bin/erl` and its install prefix is `/`.
fn a_root_prefixed_toolchain() -> codemode.Toolchain {
  codemode.toolchain(
    gleam_path: "/usr/bin/gleam",
    erl_path: "/bin/erl",
    seed_root: "/opt/seed",
  )
}

// What admission is for. Admitted as it was, the toolchain puts a
// read-only mount of `/` into the session base, and the base refuses the
// boot. The refusal names the shape itself: protocol-change/057 added the
// policy check that a read-only mount covering a writable root is refused.
// Before the blob store left the workspace the refusal arrived by an
// accident, a mount overlapping the protected `<workspace>/.blobs`, and
// named the wrong thing.
pub fn a_root_prefixed_toolchain_would_refuse_the_boot_test() {
  let admitted =
    workspace_policy.admitting_codemode(
      workspace_policy.base_policy("/work"),
      Ok(a_root_prefixed_toolchain()),
    )
  assert policy.validate(admitted)
    == Error(policy.MountShadowsWritableRoot(mount: "/", writable_root: "/work"))
  let assert Error(reason) = workspace_policy.base_policy_fault(admitted)
  assert string.contains(reason, "the read-only mount `/` covers the writable")
}

// So the toolchain is refused before the base is built, and the refusal
// reaches both of its readers: the base is left without the mount and
// boots, and `code_mode_seam` sees an `Error` and registers no tool,
// logging the sentence instead.
pub fn admission_refuses_a_toolchain_that_shadows_the_workspace_test() {
  let base = workspace_policy.base_policy("/work")
  let admitted =
    workspace_policy.admissible_toolchain(Ok(a_root_prefixed_toolchain()), base)
  let assert Error(reason) = admitted
  assert string.contains(reason, "code mode would mount / read-only")
  assert workspace_policy.base_policy_fault(workspace_policy.admitting_codemode(
      base,
      admitted,
    ))
    == Ok(Nil)
}

// The roots admission is judged against are the assembled session's, not
// the settings' alone: a linked worktree's git directories are writable
// roots outside the workspace, and a toolchain prefix above one of them
// would shadow `git commit` in every jail just the same.
pub fn admission_judges_the_toolchain_against_every_writable_root_test() {
  let base =
    policy.SandboxPolicy(
      ..workspace_policy.base_policy("/work"),
      writable_roots: [
        "/work",
        "/home/o/repo/.git",
      ],
    )
  let linked =
    codemode.Toolchain(
      ..codemode.toolchain(
        gleam_path: "/home/o/bin/gleam",
        erl_path: "/usr/lib/erlang/bin/erl",
        seed_root: "/opt/seed",
      ),
      gleam_binary: codemode.GleamSymlink,
    )
  let assert Error(reason) =
    workspace_policy.admissible_toolchain(Ok(linked), base)
  assert string.contains(reason, "contains /home/o/repo/.git")
}

// An ordinary toolchain, and a host with none, pass through unchanged.
pub fn admission_passes_an_ordinary_toolchain_through_test() {
  let base = workspace_policy.base_policy("/work")
  assert workspace_policy.admissible_toolchain(Ok(a_toolchain()), base)
    == Ok(a_toolchain())
  assert workspace_policy.admissible_toolchain(Error("no gleam on PATH"), base)
    == Error("no gleam on PATH")
}

// The step the boot actually runs: the toolchain is judged against the
// session base assembled from the settings, whose writable root is the
// fixture's workspace. A `gleam` symlinked from the directory above the
// workspace is the `~/bin/gleam` host in miniature.
pub fn the_session_judges_the_toolchain_against_its_assembled_base_test() {
  let settings = settings_under("build/serve-test-session-toolchain")

  // `settings_under` puts the workspace at `<root>/work`.
  let above = string.drop_end(settings.workspace, string.length("/work"))
  let linked =
    codemode.Toolchain(
      ..codemode.toolchain(
        gleam_path: above <> "/bin/gleam",
        erl_path: "/usr/lib/erlang/bin/erl",
        seed_root: "/opt/seed",
      ),
      gleam_binary: codemode.GleamSymlink,
    )
  let judged = fn(discovered) {
    workspace_policy.session_toolchain(
      discovered,
      basis(settings),
      Some(owner_files(settings)),
    )
  }
  let assert Error(reason) = judged(Ok(linked))
  assert string.contains(reason, "contains " <> settings.workspace)
  let assert Error(_) = judged(Ok(a_root_prefixed_toolchain()))
  assert judged(Ok(a_toolchain())) == Ok(a_toolchain())
}

// --- the minimal jail root (protocol-change/020) ---------------------------

// The base view is no longer the whole host, so every region a session
// may reach is stated. These tests hold the three derivations against
// what they claim: the per-user toolchain set, the sibling checkouts a
// manifest names, and the operator's own `[workspace] mounts` line.

fn scratch_root(name: String) -> String {
  let assert Ok(cwd) = simplifile.current_directory()
    as "the test needs an absolute working directory"
  let root = cwd <> "/build/dev/minimal-root/" <> name
  let _stale = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(root)
    as "the scratch root must be creatable"
  root
}

fn make(path: String) -> Nil {
  let assert Ok(Nil) = simplifile.create_directory_all(path)
    as "the fixture directory must be creatable"
  Nil
}

fn mount_paths(base: policy.SandboxPolicy) -> List(String) {
  list.map(base.mounts, fn(mount) { mount.path })
}

fn access_of(base: policy.SandboxPolicy, path: String) -> Result(_, Nil) {
  list.find(base.mounts, fn(mount) { mount.path == path })
  |> result.map(fn(mount) { mount.access })
}

pub fn developer_reads_do_not_depend_on_toolchain_locations_test() {
  let base = workspace_policy.base_policy("/work")
  assert base.readable_roots == ["/"]
  assert base.writable_roots == ["/work"]
  assert base.mounts == []
  assert base.network == policy.NetworkFull
  assert policy.validate(base) == Ok(Nil)
}

pub fn restricted_reads_require_explicit_external_mounts_test() {
  let base = workspace_policy.base_policy_for("/work", catalog.WorkspaceReads)
  let external = "/arbitrary/installation"
  let requirement =
    policy.SandboxPolicy(..policy.workspace_default("/work"), readable_roots: [
      external,
    ])
  let #(_final, missing) = policy.compose(base, requirement, [])
  assert list.contains(missing, policy.NarrowedReadableRoot(external))
  let configured =
    workspace_policy.admitting_config_mounts(base, [
      catalog.WorkspaceMount(external, policy.MountReadOnly),
    ])
  assert access_of(configured, external) == Ok(policy.MountReadOnly)
  assert configured.writable_roots == ["/work"]
  assert policy.validate(configured) == Ok(Nil)
}

pub fn an_absent_workspace_table_selects_host_reads_test() {
  let assert Ok(configured) = catalog.parse_workspace("")
    as "an absent table uses the development default"
  assert configured.read_scope == catalog.HostReads
  assert configured.mounts == []
}

pub fn restricted_workspace_configuration_is_explicit_test() {
  let assert Ok(configured) =
    catalog.parse_workspace("[workspace]\nread_scope = \"workspace\"\n")
    as "the restricted read scope must decode"
  assert configured.read_scope == catalog.WorkspaceReads
  assert catalog.parse_read_scope("host") == Ok(catalog.HostReads)
  assert catalog.parse_read_scope("workspace") == Ok(catalog.WorkspaceReads)
  assert catalog.parse_read_scope("workspce")
    == Error("read_scope must be host or workspace")
}

pub fn a_misspelled_read_scope_never_falls_back_to_host_reads_test() {
  assert catalog.parse_workspace("[workspace]\nread_scope = \"workspce\"\n")
    == Error("read_scope must be host or workspace")
  assert catalog.parse_workspace("[workspace]\nread_scope = true\n")
    != Ok(catalog.default_workspace())
}

pub fn protected_paths_survive_both_read_scopes_test() {
  list.each([catalog.HostReads, catalog.WorkspaceReads], fn(scope) {
    // The base protects nothing of its own: the blob store is in the
    // daemon's state, outside every jail, so the workspace carries no
    // `.blobs` entry for a jail to mask.
    let plain = workspace_policy.base_policy_for("/work", scope)
    assert plain.protected == []

    // A protected entry added later is what the tools configuration must
    // leave alone.
    let base = workspace_policy.protecting_index(plain, "/data/loom-search.db")
    let final =
      workspace_policy.under_tools_config(base, catalog.default_tools())
    assert final.protected == base.protected
    assert final.readable_roots == base.readable_roots
    assert final.writable_roots == base.writable_roots
    assert policy.validate(final) == Ok(Nil)
  })
}

// --- where the blob store lives ----------------------------------------------

pub fn a_standalone_blob_store_is_beside_the_session_not_in_the_workspace_test() {
  let settings = settings_under("build/blob-location-standalone")
  let assert Ok(store) = serve.session_blob_root(settings)
  assert store == absolute("build/blob-location-standalone") <> "/blobs"
  assert !policy.covers(root: settings.workspace, path: store)
}

pub fn a_managed_blob_store_is_per_workspace_under_the_state_root_test() {
  let state = absolute("build/blob-location-managed")
  let settings = settings_under("build/blob-location-managed-session")

  // The domain directory the daemon records for a workspace-private domain
  // (`daemon/manager.domain_record`), derived the way `workspace_data_root`
  // derives it, so a workspace is one directory and no two share one.
  let managed = fn(workspace: String) {
    let domain = serve.workspace_data_root(state, workspace)
    serve.Settings(
      ..settings,
      workspace:,
      domain_paths: Some(serve.DomainPaths(
        memory: domain <> "/loom-memory.db",
        index: domain <> "/loom-search.db",
      )),
    )
  }
  let assert Ok(first) = serve.session_blob_root(managed("/work/a"))
  let assert Ok(again) = serve.session_blob_root(managed("/work/a"))
  let assert Ok(second) = serve.session_blob_root(managed("/work/b"))

  assert first == again
  assert first != second
  assert first == serve.workspace_data_root(state, "/work/a") <> "/blobs"
  assert string.starts_with(first, state <> "/workspaces/")
  assert string.ends_with(first, "/blobs")
  assert !policy.covers(root: "/work/a", path: first)
}

// The store is outside the workspace, so the base policy needs no entry
// for it only if a state-root mask already keeps every jail out. This is
// the place that is asserted: with the masks the daemon applies, the
// managed store is covered by a protected entry.
pub fn a_managed_blob_store_is_covered_by_a_state_root_mask_test() {
  let state = absolute("build/blob-mask-state")
  make(state <> "/workspaces")
  make(state <> "/domains")
  make(state <> "/repository-snapshots")
  make(state <> "/states")
  let settings = settings_under("build/blob-mask-session")
  let domain = serve.workspace_data_root(state, settings.workspace)
  let managed =
    serve.Settings(
      ..settings,
      domain_paths: Some(serve.DomainPaths(
        memory: domain <> "/loom-memory.db",
        index: domain <> "/loom-search.db",
      )),
    )
  let assert Ok(store) = serve.session_blob_root(managed)

  let masked =
    workspace_policy.protecting_state_root(
      workspace_policy.base_policy(managed.workspace),
      state,
    )
  assert list.any(masked.protected, fn(entry) {
    policy.covers(root: entry, path: store)
  })
    as "a state-root mask must cover the managed blob store"

  // And the session-only domain's store, under `domains/`, is covered by
  // the same argument.
  let session_only = state <> "/domains/sessions/abc/blobs"
  assert list.any(masked.protected, fn(entry) {
    policy.covers(root: entry, path: session_only)
  })
}

// A standalone host has no state root to mask, so its store is protected
// the way its memory files are: when a writable root reaches it. A managed
// host adds nothing here.
pub fn a_standalone_store_inside_the_workspace_is_protected_test() {
  let settings = settings_under("build/blob-standalone-protect")
  let inside = settings.workspace <> "/state/blobs"
  let base = workspace_policy.base_policy(settings.workspace)

  let protected = serve.protecting_standalone_blobs(base, settings, inside)
  assert list.contains(protected.protected, inside)

  // Unconditional, like the index database's entry: the directory is
  // created before any jail runs, so the entry needs no existence test.
  let elsewhere = absolute("build/blob-standalone-elsewhere/blobs")
  let always = serve.protecting_standalone_blobs(base, settings, elsewhere)
  assert list.contains(always.protected, elsewhere)

  let managed =
    serve.Settings(
      ..settings,
      domain_paths: Some(serve.DomainPaths(memory: "/d/m.db", index: "/d/i.db")),
    )
  assert serve.protecting_standalone_blobs(base, managed, inside) == base
}

// A standalone host with its session file inside the workspace keeps the
// store there, so it must stay out of the operator's `git status` the way
// `.codemode` does.
pub fn a_standalone_store_inside_the_workspace_is_ignored_test() {
  let location =
    "build/serve-test-inside-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let settings = settings_under(location)
  let inside =
    serve.Settings(
      ..settings,
      session_path: settings.workspace <> "/session.db",
    )
  let assert Ok(store) = serve.session_blob_root(inside)
  assert store == settings.workspace <> "/blobs"

  let assert Ok(booted) = serve.boot(inside)
    as "a standalone host with its store in the workspace boots"
  serve.shutdown(booted)

  assert simplifile.read(store <> "/.gitignore")
    == Ok(workspace_policy.ignore_everything)
  let _cleanup = simplifile.delete(absolute(location))
}

pub fn boot_adopts_the_blobs_an_earlier_release_left_in_the_workspace_test() {
  let location =
    "build/serve-test-adopt-" <> int.to_string(ffi_os.unique_positive_integer())
  let settings = settings_under(location)
  let assert Ok(store) = serve.session_blob_root(settings)

  // An earlier release's store, as it was left: one genuine artifact and
  // the ignore file.
  let legacy = settings.workspace <> "/" <> codemode.legacy_blob_directory
  let bytes = <<"an artifact the transcript still names":utf8>>
  let ref = blob.ref_for(bytes)
  make(legacy)
  let assert Ok(Nil) = simplifile.write_bits(blob.ref_path(legacy, ref), bytes)
  let assert Ok(Nil) = simplifile.write(legacy <> "/.gitignore", "*\n")

  let assert Ok(booted) = serve.boot(settings)
    as "a workspace with a legacy store boots"
  serve.shutdown(booted)

  // The id resolves in the new store, and the old directory is untouched.
  assert simplifile.read_bits(blob.ref_path(store, ref)) == Ok(bytes)
  assert simplifile.read_bits(blob.ref_path(legacy, ref)) == Ok(bytes)
  let _cleanup = simplifile.delete(absolute(location))
}

// The symptom that moved the store. With the store at `<workspace>/.blobs`
// and masked, `ls -la` in the workspace exited 1 on macOS (`ls: .blobs:
// Operation not permitted`) once any artifact existed. Here the real helper
// runs a managed session's policy, an artifact is written through the tool
// plane's own overflow path, and the jail then lists the workspace and
// tries the store. Linux reaches the same assertions through an empty
// tmpfs instead of a Seatbelt denial.
pub fn a_jailed_listing_succeeds_after_an_artifact_is_written_test() {
  let fixture = blob_jail_fixture("listing")
  let ctx = fixture.ctx

  // Over the 64 KiB overflow threshold, so the harness writes a blob.
  let assert Ok(blob.Overflowed(ref:, ..)) =
    blob.bound(ctx, string.repeat("x", blob.overflow_threshold_bytes + 1))
    as "the overflow path must write the artifact"
  let artifact = blob.ref_path(fixture.blob_root, ref)
  assert simplifile.is_file(artifact) == Ok(True)

  let listing = jailed(ctx, "ls -la")
  let reading = jailed(ctx, "cat '" <> artifact <> "'")
  let planting = jailed(ctx, "printf x > '" <> fixture.blob_root <> "/planted'")
  broker.stop(fixture.owner)
  exec.shutdown(fixture.helper)

  assert !listing.is_error as jailed_text(listing)
  assert !string.contains(jailed_text(listing), "Operation not permitted")
  assert !string.contains(jailed_text(listing), ".blobs")

  // The store is still out of the jail's reach in both directions: the
  // state-root mask that covers it is what the base policy relies on.
  assert reading.is_error as "a jailed tool must not read the blob store"
  assert planting.is_error as "a jailed tool must not write the blob store"
  assert simplifile.is_file(fixture.blob_root <> "/planted") == Ok(False)
  assert !string.contains(artifact, fixture.workspace)
  let _cleanup = simplifile.delete(fixture.root)
}

type BlobJail {
  BlobJail(
    root: String,
    workspace: String,
    blob_root: String,
    ctx: tool.Ctx,
    owner: broker.Broker,
    helper: exec.Helper,
  )
}

// A managed session's composition, as far as the jail can tell: the
// daemon's state root on disk with the entries the daemon writes before it
// admits a session, the workspace beside it, the base policy
// `resolve_managed` builds and `session_base` completes, and the blob
// root `session_blob_root` answers for those settings.
fn blob_jail_fixture(name: String) -> BlobJail {
  let root =
    absolute(
      "build/blob-jail-"
      <> name
      <> "-"
      <> int.to_string(ffi_os.unique_positive_integer()),
    )
  let state = root <> "/state"
  let workspace = root <> "/work"

  // The counter in the name restarts with the VM, so a directory a failed
  // run left behind can have this name. Stale files would be listed by the
  // jail and change what the test asserts.
  let _stale = simplifile.delete(root)
  make(workspace)
  make(state <> "/sessions")
  make(state <> "/run")
  make(state <> "/domains")
  make(state <> "/repository-snapshots")
  make(state <> "/states")
  list.each(["owner.token", "catalogue.db", "daemon.lock"], fn(entry) {
    let assert Ok(Nil) = simplifile.write(state <> "/" <> entry, "x")
      as "a state-root entry must be writable"
  })
  let domain = serve.workspace_data_root(state, workspace)
  make(domain)
  let assert Ok(Nil) = simplifile.write(domain <> "/loom-search.db", "x")
    as "the search index must exist before it is masked"

  let settings = settings_under("build/blob-jail-settings-" <> name)
  let managed =
    serve.Settings(
      ..settings,
      workspace:,
      base_policy: workspace_policy.protecting_state_root(
        workspace_policy.base_policy(workspace),
        state,
      ),
      domain_paths: Some(serve.DomainPaths(
        memory: domain <> "/loom-memory.db",
        index: domain <> "/loom-search.db",
      )),
    )
  let assert Ok(blob_root) = serve.session_blob_root(managed)
    as "a managed session has a blob root"
  let base =
    workspace_policy.session_base(
      basis(managed),
      Some(
        workspace_policy.OwnerFiles(
          index: domain <> "/loom-search.db",
          memory_store: domain <> "/loom-memory.db",
          rules: domain <> "/loom-rules.md",
          memory_notes: domain <> "/loom-memory.notes",
          evolution: [],
        ),
      ),
      Error("no toolchain in this fixture"),
    )
    |> serve.protecting_standalone_blobs(managed, blob_root)
    |> workspace_policy.allowing_tool_tmpdir
  let assert Ok(Nil) =
    workspace_policy.base_policy_fault(base) |> result.replace(Nil)
    as "the composed policy must be one the sandbox accepts"

  let temp = workspace_policy.tool_tmp_directory(workspace)
  make(temp)
  make(workspace_policy.tool_home_directory(workspace))
  let #(environment, _missing) =
    workspace_policy.tool_environment(
      workspace,
      None,
      None,
      catalog.default_tools(),
      reading: fn(name) { secret.lookup(secret.env(), name) },
    )
  let assert Ok(helper) =
    exec.spawn_helper(exec.SpawnConfig(
      helper_path: managed.helper_path,
      shell_path: "/bin/sh",
      base_policy: base,
      helper_args: [],
      tmp_dir: temp,
      handshake_timeout_ms: 5000,
      cancel_grace_ms: 3000,
      heartbeat_interval_ms: 0,
    ))
    as "build the real helper with make sandbox before running this fixture"
  let wall = clock.from_function(ffi_os.system_time_ms)
  let assert Ok(owner) =
    broker.start(
      broker.BrokerConfig(
        entropy: token.production_entropy(),
        clock: wall,
        checkout: fn() { Ok(helper) },
        checkin: fn(_helper) { Nil },
      ),
    )
    as "the fixture broker must start"
  let #(op_id, _generator) = ids.mint_op(ids.generator(wall, seed: 20_261_008))
  let ctx =
    tool.Ctx(
      directory_access: directory_access.none(),
      workspace:,
      strand: "main",
      op_id:,
      step_id: "blob-jail",
      source_index: 0,
      base_policy: base,
      grants: [],
      demand: exec.BestEffort,
      env: environment,
      clock: wall,
      filesystem: tools_fs.real_filesystem(),
      blob_root:,
      clear_call: tool.broker_runner(broker: owner, waiting: 10_000),
      raise_refusal: tool.no_raise(),
      observe_output: tool.ignore_output(),
    )
  BlobJail(root:, workspace:, blob_root:, ctx:, owner:, helper:)
}

fn jailed(ctx: tool.Ctx, command: String) -> tool.ToolOutcome {
  bash.tool(job.unavailable()).run(
    ctx,
    json.Object([
      #("command", json.String(command)),
      #("timeout_ms", json.Int(60_000)),
    ]),
  )
}

fn jailed_text(outcome: tool.ToolOutcome) -> String {
  list.map(outcome.content, fn(block) {
    case block {
      message.ToolResultText(text:, ..) -> text
      message.ToolResultImage(..) -> ""
    }
  })
  |> string.join("\n")
}

pub fn a_sibling_path_dependency_is_mounted_read_only_test() {
  let root = scratch_root("siblings")
  let workspace = root <> "/checkout"
  make(workspace)
  make(root <> "/weft")
  let assert Ok(Nil) =
    simplifile.write(
      to: workspace <> "/gleam.toml",
      contents: "name = \"loom\"\n\n[dependencies]\nweft = { path = \"../weft\" }\ngleam_stdlib = \">= 0.60.0\"\n",
    )
    as "the manifest must be writable"
  let base =
    workspace_policy.widening_path_dependencies(
      policy.workspace_default(workspace),
      workspace,
    )
  assert mount_paths(base) == [root <> "/weft"]
  assert access_of(base, root <> "/weft") == Ok(policy.MountReadOnly)
  assert list.all(base.mounts, fn(mount) {
    mount.requirement == policy.MountOptional
  })
}

pub fn a_path_dependency_inside_the_workspace_is_not_mounted_test() {
  // The workspace is already the one region every session reaches, so a
  // manifest naming a sibling package of its own says nothing new.
  let root = scratch_root("intra")
  let workspace = root <> "/checkout"
  make(workspace <> "/packages/core")
  let assert Ok(Nil) =
    simplifile.write(
      to: workspace <> "/packages/core/gleam.toml",
      contents: "name = \"core\"\n\n[dev-dependencies]\nsibling = { path = \"../machine\" }\n",
    )
    as "the manifest must be writable"
  let base =
    workspace_policy.widening_path_dependencies(
      policy.workspace_default(workspace),
      workspace,
    )
  assert base.mounts == []
}

pub fn a_workspace_with_no_manifest_widens_nothing_test() {
  let root = scratch_root("bare")
  assert workspace_policy.path_dependencies(root) == []
}

pub fn configured_mounts_are_required_at_the_access_stated_test() {
  let base =
    workspace_policy.admitting_config_mounts(policy.workspace_default("/work"), [
      catalog.WorkspaceMount(path: "/srv/data", access: policy.MountReadOnly),
      catalog.WorkspaceMount(path: "/var/shared", access: policy.MountReadWrite),
    ])
  assert mount_paths(base) == ["/srv/data", "/var/shared"]
  assert access_of(base, "/var/shared") == Ok(policy.MountReadWrite)

  // Required, because nothing derives this list: a path an operator
  // wrote down is one the session was told it needs.
  assert list.all(base.mounts, fn(mount) {
    mount.requirement == policy.MountRequired
  })
  assert workspace_policy.base_policy_fault(base) == Ok(Nil)
}

pub fn a_configured_mount_over_a_mask_refuses_the_boot_test() {
  // Unlike a derived entry, a written one is not dropped: the operator
  // has to be told the server will not honour the line, and the refusal
  // names both halves.
  let base =
    policy.SandboxPolicy(..policy.workspace_default("/work"), protected: [
      "/state/secrets",
    ])
    |> workspace_policy.admitting_config_mounts([
      catalog.WorkspaceMount(
        path: "/state/secrets",
        access: policy.MountReadOnly,
      ),
    ])
  let assert Error(reason) = workspace_policy.base_policy_fault(base)
    as "a mount over a mask must refuse the boot"
  assert string.contains(reason, "/state/secrets")
}

// --- merging the assembled mounts ------------------------------------------

// Two derivations can land on the same directory without either being
// wrong, and `broker/policy.validate` refuses a repeated path. These
// tests hold the merge against the two host layouts that actually
// collided: a Linux box where `gleam` sits in `~/.local/bin`, and a
// Homebrew Mac where it is a link under `/opt/homebrew`.

pub fn an_explicit_toolchain_mount_merges_with_discovery_test() {
  // An existing mount and discovered code-mode tools can name the same
  // directory. Admission must keep a single entry at the stricter requirement.
  let home = scratch_root("linux-home")
  make(home <> "/.local/bin")
  let base =
    policy.SandboxPolicy(..workspace_policy.base_policy("/work"), mounts: [
      policy.Mount(
        home <> "/.local/bin",
        policy.MountReadOnly,
        policy.MountOptional,
      ),
    ])
    |> workspace_policy.admitting_codemode(
      Ok(codemode.toolchain(
        gleam_path: home <> "/.local/bin/gleam",
        erl_path: "/usr/lib/erlang/bin/erl",
        seed_root: "/opt/loom/share/codemode-seed",
      )),
    )
  // The collision is unrepresentable: each admitting step merges by
  // path, so the base validates as assembled and the closing merge is a
  // no-op on it.
  assert policy.validate(base) == Ok(Nil)
  let merged = workspace_policy.merging_mounts(base)
  assert merged == base
  assert list.count(mount_paths(merged), fn(path) {
      path == home <> "/.local/bin"
    })
    == 1

  // The toolchain's entry is `MountRequired`, so the surviving one is
  // too: a step that asks to fail closed on a missing source must not
  // lose that by sharing a path with an optional mount.
  let assert Ok(mount) =
    list.find(merged.mounts, fn(mount) { mount.path == home <> "/.local/bin" })
    as "the merged entry must be there"
  assert mount.requirement == policy.MountRequired
  assert mount.access == policy.MountReadOnly
}

pub fn a_discovered_prefix_merges_with_an_existing_mount_test() {
  // The Homebrew shape. `gleam` is a link, so `toolchain_mounts` emits
  // the prefix beside the binary's directory, and the prefix is exactly
  // what an existing mount names.
  let toolchain =
    codemode.Toolchain(
      gleam_path: "/opt/homebrew/bin/gleam",
      erl_path: "/opt/homebrew/bin/erl",
      seed_root: "/opt/loom/share/codemode-seed",
      gleam_prefix: "/opt/homebrew",
      erl_prefix: "/opt/homebrew",
      gleam_binary: codemode.GleamSymlink,
    )
  let shared =
    policy.Mount(
      path: "/opt/homebrew",
      access: policy.MountReadOnly,
      requirement: policy.MountOptional,
    )
  let base =
    policy.SandboxPolicy(..workspace_policy.base_policy("/work"), mounts: [
      shared,
    ])
    |> workspace_policy.admitting_codemode(Ok(toolchain))
  assert policy.validate(base) == Ok(Nil)
  let merged = workspace_policy.merging_mounts(base)
  assert merged == base
  assert mount_paths(merged)
    == ["/opt/homebrew", "/opt/loom/share/codemode-seed"]
}

pub fn a_read_write_twin_at_a_toolchain_path_stays_read_only_test() {
  // Every toolchain region is read-only, so a read-write entry at
  // exactly a toolchain path would widen the toolchain. A directory a
  // build genuinely writes is named under the region instead.
  let base =
    policy.SandboxPolicy(..policy.workspace_default("/work"), mounts: [
      policy.Mount(
        path: "/opt/tools",
        access: policy.MountReadWrite,
        requirement: policy.MountOptional,
      ),
      policy.Mount(
        path: "/opt/tools",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ])
  let merged = workspace_policy.merging_mounts(base)
  assert merged.mounts
    == [
      policy.Mount(
        path: "/opt/tools",
        access: policy.MountReadOnly,
        requirement: policy.MountRequired,
      ),
    ]
}

pub fn a_mount_inside_another_mount_is_not_a_duplicate_test() {
  // Nesting is two binds with different access on purpose. Collapsing
  // the child into its parent would give the wider access to the
  // narrower region.
  let base =
    policy.SandboxPolicy(..policy.workspace_default("/work"), mounts: [
      policy.Mount(
        path: "/h/.cargo/bin",
        access: policy.MountReadOnly,
        requirement: policy.MountOptional,
      ),
      policy.Mount(
        path: "/h/.cargo",
        access: policy.MountReadWrite,
        requirement: policy.MountOptional,
      ),
    ])
  assert workspace_policy.merging_mounts(base).mounts == base.mounts
}

pub fn a_discovered_toolchain_beside_host_reads_validates_test() {
  let base =
    workspace_policy.base_policy("/work")
    |> workspace_policy.admitting_codemode(
      Ok(codemode.toolchain(
        gleam_path: "/arbitrary/compiler/bin/gleam",
        erl_path: "/arbitrary/runtime/bin/erl",
        seed_root: "/arbitrary/cache/seed",
      )),
    )
    |> workspace_policy.merging_mounts
  assert workspace_policy.base_policy_fault(base) == Ok(Nil)
  assert base.readable_roots == ["/"]
}

pub fn the_workspace_table_parses_both_array_forms_test() {
  let assert Ok(inline) =
    catalog.parse_workspace(
      "[workspace]\nmounts = [{ path = \"/srv/a\", access = \"ro\" }]\n",
    )
    as "an inline mounts array must parse"
  assert inline.mounts
    == [catalog.WorkspaceMount(path: "/srv/a", access: policy.MountReadOnly)]

  let assert Ok(tables) =
    catalog.parse_workspace(
      "[[workspace.mounts]]\npath = \"/srv/b\"\naccess = \"rw\"\n",
    )
    as "an array of tables must parse the same way"
  assert tables.mounts
    == [catalog.WorkspaceMount(path: "/srv/b", access: policy.MountReadWrite)]
}

pub fn a_workspace_mount_line_that_says_nothing_usable_is_refused_test() {
  let relative =
    catalog.parse_workspace(
      "[workspace]\nmounts = [{ path = \"srv/a\", access = \"ro\" }]\n",
    )
  assert result.is_error(relative)

  let word =
    catalog.parse_workspace(
      "[workspace]\nmounts = [{ path = \"/srv/a\", access = \"read\" }]\n",
    )
  assert result.is_error(word)

  let repeated =
    catalog.parse_workspace(
      "[workspace]\nmounts = [{ path = \"/srv/a\", access = \"ro\" }, { path = \"/srv/a\", access = \"rw\" }]\n",
    )
  assert result.is_error(repeated)

  let unknown =
    catalog.parse_workspace(
      "[workspace]\nmounts = [{ path = \"/srv/a\", access = \"ro\", mode = \"x\" }]\n",
    )
  assert result.is_error(unknown)
}

pub fn code_mode_defaults_to_both_isolated_surfaces_test() {
  assert serve.parse_codemode_seams(None) == Ok(codemode.BothSeams)
  assert serve.parse_codemode_seams(Some("workspace"))
    == Ok(codemode.WorkspaceOnly)
  assert serve.parse_codemode_seams(Some("orchestration"))
    == Ok(codemode.OrchestrationOnly)
  assert serve.parse_codemode_seams(Some("both")) == Ok(codemode.BothSeams)
  let assert Error(_) = serve.parse_codemode_seams(Some("invalid"))
    as "unknown modes must not silently select a default"
}

// --- where a managed session binds its code-mode sockets (#611) ------------

pub fn a_session_binds_its_sockets_under_the_daemon_runtime_root_test() {
  assert serve.codemode_socket_root(
      workspace_policy.base_policy("/work"),
      "/home/o/.loom",
    )
    == Some("/home/o/.loom/run")
}

pub fn a_session_that_can_write_the_runtime_root_binds_in_its_workspace_test() {
  // A session on the home directory could replace `run` from a jail, so
  // it keeps the mask and binds under its own work root instead.
  assert serve.codemode_socket_root(
      workspace_policy.base_policy("/home/o"),
      "/home/o/.loom",
    )
    == None
  assert serve.codemode_socket_root(
      workspace_policy.base_policy("/home/o/.loom"),
      "/home/o/.loom",
    )
    == None
}

pub fn managed_sessions_place_tool_tmpdir_under_short_state_root_path_test() {
  let deep = "/Users/o/gocode/src/github.com/org/deeply-nested-service"
  let base = workspace_policy.base_policy(deep)
  let assert Some(short) =
    workspace_policy.short_tool_tmpdir(base, deep, Some("/Users/o/.loom/run"))
  assert string.starts_with(short, "/Users/o/.loom/tmp/")
  assert string.length(short) < 40
  let widened = workspace_policy.admitting_short_tool_tmpdir(base, Some(short))
  assert list.contains(widened.writable_roots, short)
  let env =
    workspace_policy.session_environment(deep, None, None)
    |> workspace_policy.with_tool_tmpdir(Some(short))
  assert list.key_find(env, "TMPDIR") == Ok(short)

  // Standalone sessions, writable parents ($HOME), and isolated trial roots
  // fall back to `<workspace>/.codemode/tmp`.
  assert workspace_policy.short_tool_tmpdir(base, deep, None) == None
  assert workspace_policy.short_tool_tmpdir(
      workspace_policy.base_policy("/Users/o"),
      "/Users/o",
      Some("/Users/o/.loom/run"),
    )
    == None
  let trial =
    serve.evolution_trial_policy(base, "/Users/o/.loom/evolution-trials", deep)
  assert workspace_policy.short_tool_tmpdir(
      trial,
      deep,
      Some("/Users/o/.loom/run"),
    )
    == None
}

pub fn the_session_base_and_environment_carry_the_private_go_caches_test() {
  let settings = settings_under("build/serve-test-go-caches")
  let caches =
    gocache.GoCaches(
      root: "/cache/loom/workspace/abc",
      mirror: Some("/host/mod"),
      limit_kib: 1024,
    )
  let with_caches = serve.Settings(..settings, go_caches: Some(caches))
  let base =
    workspace_policy.session_base(
      basis(with_caches),
      Some(owner_files(settings)),
      Error("no toolchain for this fixture"),
    )

  // The jail may write the private root, may only read the mirror, and
  // is allowed every name the environment sets.
  assert list.contains(base.writable_roots, caches.root)
  assert !list.contains(base.writable_roots, "/host/mod")
  assert list.any(base.mounts, fn(mount) {
    mount.path == "/host/mod/cache/download"
    && mount.access == policy.MountReadOnly
  })
  let environment =
    workspace_policy.session_environment(settings.workspace, None, Some(caches))
  assert list.all(environment, fn(pair) {
    list.contains(base.env_allow, pair.0)
  })

  // Neither Go cache is inside the checkout, and the two differ.
  let assert Ok(build) = list.key_find(environment, "GOCACHE")
  let assert Ok(modules) = list.key_find(environment, "GOMODCACHE")
  assert !string.starts_with(build, settings.workspace)
  assert !string.starts_with(modules, settings.workspace)
  assert build != modules

  // Without caches the base and environment are what they were.
  let plain =
    workspace_policy.session_base(
      basis(settings),
      Some(owner_files(settings)),
      Error("no toolchain for this fixture"),
    )
  assert !list.contains(plain.writable_roots, caches.root)
  assert list.key_find(
      workspace_policy.session_environment(settings.workspace, None, None),
      "GOCACHE",
    )
    == Error(Nil)
}

pub fn boot_creates_the_private_go_cache_directories_outside_the_workspace_test() {
  let location =
    "build/serve-test-go-boot-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let settings = settings_under(location)
  let assert Ok(cwd) = simplifile.current_directory()
  let caches =
    gocache.GoCaches(
      root: cwd <> "/" <> location <> "-caches/loom/workspace/w",
      mirror: None,
      limit_kib: 10_485_760,
    )
  let assert Ok(booted) =
    serve.boot(serve.Settings(..settings, go_caches: Some(caches)))
    as "a session with private Go caches boots"
  serve.shutdown(booted)
  list.each(gocache.directories(caches), fn(directory) {
    assert simplifile.is_directory(directory) == Ok(True)
    assert !string.starts_with(directory, settings.workspace)
  })
  let _cleanup = simplifile.delete(location)
  let _cleanup = simplifile.delete(location <> "-caches")
}

// The three owner files a fixture's session masks, named beside its session
// path the way an embedded host lays them out.
fn owner_files(settings: serve.Settings) -> workspace_policy.OwnerFiles {
  workspace_policy.OwnerFiles(
    index: settings.session_path <> ".index",
    memory_store: settings.session_path <> ".memory",
    rules: settings.session_path <> ".rules",
    memory_notes: settings.session_path <> ".notes",
    evolution: [],
  )
}

// The values a session base is composed from, read off a fixture's settings.
fn basis(settings: serve.Settings) -> workspace_policy.Basis {
  workspace_policy.Basis(
    base_policy: settings.base_policy,
    workspace: settings.workspace,
    tools: settings.tools,
    go_caches: settings.go_caches,
  )
}

pub fn resolve_managed_applies_retry_request_timeout_to_gateway_test() {
  let root =
    absolute(
      "build/resolve-timeout-"
      <> int.to_string(ffi_os.unique_positive_integer()),
    )
  let state = root <> "/state"
  let workspace = root <> "/work"
  let config_path = root <> "/loom.toml"
  let _stale = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(workspace)
  let assert Ok(Nil) = simplifile.create_directory_all(state)
  let domain_root = serve.workspace_data_root(state, workspace)
  let selected =
    domain.Domain(
      id: "dom-1",
      scope: domain.WorkspacePrivate,
      workspace:,
      configuration: config_path,
      memory_path: domain_root <> "/loom-memory.db",
      index_path: domain_root <> "/loom-search.db",
    )
  let base_config =
    "[models.gemini]
dialect = \"gemini\"
api_key_env = \"GEMINI_API_KEY\"
model_id = \"gemini-3.5-flash\"
context_window = 1000000
max_output_tokens = 8192

[roles]
main = [\"gemini\"]
"
  let assert Ok(Nil) = simplifile.write(config_path, base_config)
  let assert Ok(Nil) = serve.check_config(config_path, base_config, None, None)
  let registration =
    catalogue.Registration(
      id: "01a10000-0000-7000-8000-000000000001",
      path: state <> "/sessions/s1.db",
      workspace:,
      name: "timeout test",
      configuration: config_path,
      profile: None,
      model: None,
      executor: "",
      pool: "",
      created_at: 1,
      request_key: "req-1",
      state: catalogue.Saved,
      subtitle: None,
    )
  let assert Ok(defaulted) =
    serve.resolve_managed(
      ["--helper", absolute("../sandbox/loom-exec")],
      registration,
      selected,
      state,
    )
  assert provider_gateway.attempt_timeout_ms(defaulted.gateway) == 600_000
  assert provider_gateway.max_route_count(defaulted.gateway) == 1

  let custom_config = base_config <> "\n[retry]\nrequest_timeout_ms = 900000\n"
  let assert Ok(Nil) = simplifile.write(config_path, custom_config)
  let assert Ok(Nil) =
    serve.check_config(config_path, custom_config, None, None)
  let assert Ok(overridden) =
    serve.resolve_managed(
      ["--helper", absolute("../sandbox/loom-exec")],
      registration,
      selected,
      state,
    )
  assert provider_gateway.attempt_timeout_ms(overridden.gateway) == 900_000
  let _cleanup = simplifile.delete(root)
}

// --- a profile's tool ceiling (PR 2, gradual escalation) --------------------

pub fn deactivated_tools_are_the_environment_then_the_file_test() {
  assert serve.deactivated_union(["bash"], ["bash", "ask"]) == ["bash", "ask"]
  assert serve.deactivated_union([], ["ask"]) == ["ask"]
  assert serve.deactivated_union(["bash"], []) == ["bash"]
}

pub fn a_tool_ceiling_naming_an_unregistered_tool_refuses_the_open_test() {
  assert serve.check_tool_ceiling(None, ["bash", "grep"]) == Ok(Nil)
  assert serve.check_tool_ceiling(Some(["bash"]), ["bash", "grep"]) == Ok(Nil)
  let assert Error(reason) =
    serve.check_tool_ceiling(Some(["bash", "fs_edit"]), ["bash", "grep"])
  assert string.contains(reason, "\"fs_edit\"")
  assert string.contains(reason, "registered tools are: bash, grep")
}
