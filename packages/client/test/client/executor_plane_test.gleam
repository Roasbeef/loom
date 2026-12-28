//// The executor's real workspace plane, driven through the real host and
//// surface in one VM.
////
//// Everything here runs the production factory over a temporary checkout and
//// the shipped sandbox helper, so it proves the placement claim directly: the
//// tools behind the host are the tools a local session runs, only the caller
//// is a message. The host is registered in this VM and the surface addresses
//// the local node, as `surface_test` does with a fake plane. The two-node case
//// is `remote_nodes_test`.

import broker/exec
import broker/policy
import client/catalog
import client/codemode
import client/evolution/record
import client/evolution/record_test
import client/executor_evolution
import client/executor_plane
import client/extension/hooks
import client/internal/ffi_os
import client/internal/instance_owner as custody
import client/jobs
import client/owner_codemode
import client/owner_codemode_test
import client/owner_services.{type OwnerServices}
import client/remote/address
import client/remote/host
import client/remote/owner_port
import client/remote/protocol
import client/remote/remote_census.{type RemoteCensus}
import client/remote/surface
import client/remote/workspace
import client/state_transfer
import client/workspaces
import core/clock
import core/json
import core/message
import core/msgpack
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import host/bootstrap
import provider/secret
import runtime/effects.{type ToolOutcome, type ToolRun}
import simplifile
import storage/exec_ledger
import support/evolution as fixture
import support/remote_fixtures as fixtures
import telemetry/log
import tools/tool

@external(erlang, "client_test_ffi", "function_values")
fn function_values(term: a) -> Int

@external(erlang, "client_test_ffi", "wire_round_trip")
fn wire_round_trip(term: a) -> a

// An executor over a fresh temporary checkout: the host running the real
// factory, and the paths the tests look at.
type Rig {
  Rig(
    host_pid: process.Pid,
    address: address.Address(protocol.HostMessage(RemoteCensus)),
    checkout: String,
    state: String,
    port: owner_port.Port,
  )
}

fn absolute(path: String) -> String {
  let assert Ok(here) = simplifile.current_directory()
    as "the test runner has a working directory"
  here <> "/" <> path
}

fn machine(state: String, seed: Option(String)) -> executor_plane.Machine {
  executor_plane.Machine(
    state_root: state,
    helper_path: absolute("../sandbox/loom-exec"),
    helper_pool_size: 4,
    demand: exec.BestEffort,
    workspace: catalog.default_workspace(),
    tools: catalog.default_tools(),
    deactivated_tools: [],
    lsp_servers: [],
    jobs_policy: jobs.default_policy,
    codemode_seed: Some(option.unwrap(seed, state <> "/no-such-seed")),
    secrets: secret.env(),
    home: None,
    logger: log.discard(),
    mcp_servers: [],
    credentials: [],
    check_path: "",
  )
}

fn rig() -> Rig {
  rig_with(None)
}

// A rig whose code-mode seed is `seed`, when there is one, and otherwise a
// path that holds nothing, so that no `code_mode` tool is registered.
fn rig_with(seed: Option(String)) -> Rig {
  rig_over(
    seed,
    fixtures.quiet_services(),
    absolute(fixtures.scratch("executor-plane")),
  )
}

// A rig whose owner port serves `services`, which is what the executor's
// workspace calls back into, under the directory `scratch`.
fn rig_over(
  seed: Option(String),
  services: OwnerServices,
  scratch: String,
) -> Rig {
  rig_confined(seed, services, scratch, protocol.MachinePolicy)
}

// A rig whose owner sends `confinement` when the executor asks its limits.
fn rig_confined(
  seed: Option(String),
  services: OwnerServices,
  scratch: String,
  confinement: protocol.Confinement,
) -> Rig {
  let checkout = scratch <> "/checkout"
  let state = scratch <> "/state"
  let assert Ok(Nil) = simplifile.create_directory_all(checkout)
    as "the checkout is created"
  let assert Ok(Nil) = bootstrap.ensure_private_directory(state)
    as "the state root is created"
  let assert Ok(checkout) = bootstrap.canonical_directory(checkout)
    as "the checkout resolves"
  let assert Ok(state) = bootstrap.canonical_directory(state)
    as "the state root resolves"
  establish(state)
  let served = [workspaces.shared("proj", checkout)]
  let assert Ok(trees) =
    executor_plane.worktrees_with(machine(state, seed), served, fn() {
      Error(Nil)
    })
    as "the worktrees start"
  let factory = executor_plane.factory(machine(state, seed), served, trees)
  let assert Ok(started) =
    host.start(host.Config(
      name: process.new_name("executor_plane_host"),
      ledger_path: state <> "/exec-ledger.db",
      limits: exec_ledger.default_limits(),
      max_result_bytes: host.default_max_result_bytes,
      clock: clock.from_function(ffi_os.system_time_ms),
      factory:,
      execution_result_bytes: host.default_execution_result_bytes,
      states: state_transfer.declining(),
    ))
    as "the host starts"
  let assert Ok(port) =
    owner_port.start(owner_port.Config(
      services:,
      clock: clock.fixed(at: 1000),
      settled: fn(_key) { False },
      reconcile_every_ms: 60_000,
      executions: owner_port.no_executions(),
      mcp: protocol.empty_mcp_plan(),
      git_identity: option.None,
      confinement:,
    ))
    as "the owner port starts"
  Rig(host_pid: started.pid, address: started.data, checkout:, state:, port:)
}

// The entries a daemon has created in its state root before it builds any
// session's policy. The jail masks them, and under full enforcement it cannot
// mask a path which does not exist, so a rig which stands in for a daemon
// creates them as a daemon would. The rig mirrors the state root the jail
// masks, including private repository staging: Linux refuses a spawn
// when a protected path is missing, and macOS does not notice.
fn establish(state: String) -> Nil {
  list.each(["owner.token", "catalogue.db", "daemon.lock"], fn(name) {
    let assert Ok(Nil) = simplifile.write(state <> "/" <> name, "")
      as "a state root entry is created"
    Nil
  })
  list.each(
    [
      "sessions",
      "run",
      "workspaces",
      "domains",
      "repository-snapshots",
      "states",
    ],
    fn(name) {
      let assert Ok(Nil) = simplifile.create_directory_all(state <> "/" <> name)
        as "a state root directory is created"
      Nil
    },
  )
}

fn stop(rig: Rig) -> Nil {
  process.unlink(rig.host_pid)
  process.kill(rig.host_pid)
}

fn config(
  rig: Rig,
  session: String,
  workspace: String,
  incarnation: Int,
) -> surface.Config(RemoteCensus) {
  surface.Config(
    address: rig.address,
    session:,
    workspace:,
    incarnation:,
    port: rig.port,
    read_authority: fn(_run) { Ok(fixtures.authority()) },
    reconnect: fn() { Ok(Nil) },
    remote_tools: ["fs_write", "fs_read", "bash", "code_mode"],
    attach_within_ms: 60_000,
    mint_token: surface.strong_token,
    attached: fn(_attached) { Nil },
  )
}

fn attached(rig: Rig, incarnation: Int) -> surface.Attachment(RemoteCensus) {
  let assert Ok(attachment) =
    surface.attach(config(rig, "s1", "proj", incarnation))
    as "the attach succeeds"
  attachment
}

fn call(
  name: String,
  arguments: List(#(String, json.JsonValue)),
  n: Int,
) -> ToolRun {
  let base = fixtures.tool_run("call_" <> int.to_string(n), n)
  let arguments = json.Object(arguments)
  effects.ToolRun(
    ..base,
    call: message.ToolCall(..base.call, name:, arguments:),
    arguments:,
  )
}

// The text a completed tool call returned, or the reason it failed.
fn text_of(outcome: ToolOutcome) -> Result(String, String) {
  case outcome {
    effects.ToolFailed(reason:) -> Error(reason)
    effects.ToolCompleted(result: message.ToolResultMessage(content:, ..), ..) ->
      Ok(
        list.filter_map(content, fn(part) {
          case part {
            message.ToolResultText(text:, ..) -> Ok(text)
            message.ToolResultImage(..) -> Error(Nil)
          }
        })
        |> string.join("\n"),
      )
    effects.ToolCompleted(..) -> Error("not a tool result")
  }
}

fn close(
  rig: Rig,
  incarnation: Int,
) -> Result(protocol.CloseOutcome, protocol.Refusal) {
  let reply = process.new_subject()
  address.deliver(
    rig.address,
    protocol.Close(session: "s1", workspace: "proj", incarnation:, reply:),
  )
  let assert Ok(answer) = process.receive(reply, 60_000)
    as "the host answers a close"
  answer
}

pub fn a_real_plane_writes_reads_and_runs_a_shell_through_the_host_test() {
  let rig = rig()
  let attachment = attached(rig, 0)
  let remote = attachment.surface

  // The census describes this machine and names the tools it serves.
  let census = attachment.attached.census
  assert census.census.workspace == rig.checkout
  let names =
    list.map(census.tools, fn(described: tool.Described) { described.name })
  assert list.contains(names, "fs_write")
  assert list.contains(names, "bash")

  let path = rig.checkout <> "/hello.txt"
  let written =
    surface.run(
      remote,
      call(
        "fs_write",
        [#("path", json.String(path)), #("content", json.String("hello\n"))],
        0,
      ),
    )
  assert result.is_ok(text_of(written))

  // The file is in the executor's checkout, not anywhere the caller named.
  assert simplifile.read(path) == Ok("hello\n")
  let read =
    surface.run(remote, call("fs_read", [#("path", json.String(path))], 1))
  let assert Ok(text) = text_of(read)
  assert string.contains(text, "hello")

  let shell =
    surface.run(remote, call("bash", [#("command", json.String("echo hi"))], 2))
  let assert Ok(output) = text_of(shell)
  assert string.contains(output, "hi")
  stop(rig)
}

// The machine's own `[tools]` table has the network on, as every machine's does
// by default, so the second plane is narrower only because its owner said so.
pub fn a_session_with_no_network_gets_none_from_a_machine_that_has_one_test() {
  assert catalog.default_tools().network == catalog.ToolNetworkFull

  // The machine's policy is what an unconfined session runs under.
  let open = rig()
  let theirs = attached(open, 0).attached.census
  assert theirs.census.base_policy.network == policy.NetworkFull
  assert workspace.within_confinement(protocol.MachinePolicy, theirs) == Ok(Nil)
  assert result.is_error(workspace.within_confinement(
    protocol.NoNetwork,
    theirs,
  ))
  stop(open)

  // The confined one differs in its network and in nothing else.
  let closed =
    rig_confined(
      None,
      fixtures.quiet_services(),
      absolute(fixtures.scratch("executor-confined")),
      protocol.NoNetwork,
    )
  let ours = attached(closed, 0)
  assert ours.attached.census.census.base_policy.network == policy.NetworkOff
  assert workspace.within_confinement(protocol.NoNetwork, ours.attached.census)
    == Ok(Nil)

  // Its tools still run.
  let shell =
    surface.run(
      ours.surface,
      call("bash", [#("command", json.String("echo hi"))], 0),
    )
  let assert Ok(output) = text_of(shell)
  assert string.contains(output, "hi")
  stop(closed)
}

// A router's limit reaches the plane: the machine's table lets its own sessions
// read everything, and this one reads its workspace and nothing past it.
pub fn a_workspace_only_session_reads_nothing_past_its_workspace_test() {
  let directory = absolute(fixtures.scratch("executor-workspace-only"))
  let outside = absolute(fixtures.scratch("executor-outside")) <> "/secret"
  let assert Ok(Nil) = simplifile.write(outside, "not yours\n")
    as "the file beside the workspace is written"
  let closed =
    rig_confined(
      None,
      fixtures.quiet_services(),
      directory,
      protocol.WorkspaceOnly,
    )
  let ours = attached(closed, 0)
  let census = ours.attached.census
  assert census.census.base_policy.network == policy.NetworkOff
  assert workspace.within_confinement(protocol.WorkspaceOnly, census) == Ok(Nil)

  let read =
    surface.run(
      ours.surface,
      call("fs_read", [#("path", json.String(outside))], 0),
    )
  let assert Ok(answer) = text_of(read)
  assert string.contains(answer, "permission denied")
  assert !string.contains(answer, "not yours")
  stop(closed)
}

pub fn close_reports_all_retired_and_reopen_builds_a_new_plane_test() {
  let rig = rig()
  let _first = attached(rig, 0)
  let scope = rig.state <> "/scopes/s1"
  assert simplifile.is_directory(scope) == Ok(True)

  // The helper pool's own retirement result is the witness.
  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert simplifile.is_directory(scope) == Ok(False)

  // Reopening at the next incarnation builds a plane that works.
  let reopened = attached(rig, 1)
  let shell =
    surface.run(
      reopened.surface,
      call("bash", [#("command", json.String("echo again"))], 0),
    )
  let assert Ok(output) = text_of(shell)
  assert string.contains(output, "again")
  assert close(rig, 1) == Ok(protocol.AllRetired)
  stop(rig)
}

// The blob store of a remote session is the executor's, and a reopened session
// must still read the blobs its transcript names. So it sits in the state
// root beside the scopes and not in one, outlives the clean close that
// removes the scope, stays out of the checkout, and is masked from the jail.
pub fn a_blob_written_before_a_close_is_readable_after_the_reopen_test() {
  let rig = rig()
  let first = attached(rig, 0)

  // Over the 64 KiB overflow threshold, so the harness writes a blob.
  let overflow =
    surface.run(
      first.surface,
      call(
        "bash",
        [#("command", json.String("head -c 70000 /dev/zero | tr '\\0' x"))],
        0,
      ),
    )
  let assert Ok(_) = text_of(overflow)
  let store = rig.state <> "/blobs/s1"
  assert simplifile.is_directory(store) == Ok(True)
  assert first.attached.census.census.blob_root == store
  assert !string.starts_with(store, rig.checkout)
  assert !string.starts_with(store, rig.state <> "/scopes")
  assert simplifile.is_directory(rig.checkout <> "/.blobs") != Ok(True)
  let assert Ok(entries) = simplifile.read_directory(store)
  let assert [name] =
    list.filter(entries, fn(entry) { string.starts_with(entry, "sha256-") })
    as "one artifact was written"
  let artifact = store <> "/" <> name

  // The jail cannot read the artifact: its command either fails or prints
  // nothing of the content.
  let peeked =
    surface.run(
      first.surface,
      call("bash", [#("command", json.String("cat '" <> artifact <> "'"))], 1),
    )
  assert case text_of(peeked) {
    Ok(output) -> !string.contains(output, "xxxxxxxx")
    Error(_) -> True
  }
    as "a jailed tool must not read the blob store"

  // A clean close removes the scope and leaves the store.
  assert close(rig, 0) == Ok(protocol.AllRetired)
  assert simplifile.is_directory(rig.state <> "/scopes/s1") == Ok(False)
  assert simplifile.is_file(artifact) == Ok(True)

  // The reopened scope reads the artifact the first incarnation wrote.
  let reopened = attached(rig, 1)
  assert reopened.attached.census.census.blob_root == store
  let read =
    surface.run(
      reopened.surface,
      call("fs_read", [#("path", json.String(artifact))], 0),
    )
  let assert Ok(text) = text_of(read)
  assert string.contains(text, "xxxxxxxx")
  assert close(rig, 1) == Ok(protocol.AllRetired)
  stop(rig)
}

pub fn a_workspace_the_executor_does_not_serve_is_refused_test() {
  let rig = rig()
  let assert Error(protocol.NoPlane(reason)) =
    surface.attach(config(rig, "s2", "nowhere", 0))
    |> result.map(fn(_attachment) { Nil })
  assert string.contains(reason, "serves no workspace named `nowhere`")

  // A session name that cannot name a directory is refused the same way.
  let assert Error(protocol.NoPlane(reason)) =
    surface.attach(config(rig, "../escape", "proj", 0))
    |> result.map(fn(_attachment) { Nil })
  assert string.contains(reason, "not usable as a directory name")
  stop(rig)
}

pub fn a_checkout_that_vanished_is_refused_at_attach_test() {
  let rig = rig()
  let assert Ok(Nil) = simplifile.delete(rig.checkout)
  let assert Error(protocol.NoPlane(reason)) =
    surface.attach(config(rig, "s1", "proj", 0))
    |> result.map(fn(_attachment) { Nil })
  assert string.contains(reason, "is not a directory on this executor")
  stop(rig)
}

pub fn the_census_is_plain_data_with_no_function_values_test() {
  let rig = rig()
  let census = attached(rig, 0).attached.census

  // A closure in the census would serialize here and fail to decode on the
  // orchestrator, so the walk looks for any function value in the whole term.
  assert function_values(census) == 0

  // A shared workspace has no branch to report.
  assert census.branch == None

  // This rig has no code-mode seed, so it cannot compile candidates, and the
  // census gives the toolchain's reason in words an operator can act on.
  let assert remote_census.Uncompiled(reason) = census.evolution
    as "a plane with no code mode is uncompiled"
  assert reason != ""

  // And the term survives the trip a distribution connection gives it.
  assert wire_round_trip(census) == census
  stop(rig)
}

pub fn an_evolution_census_that_compiles_is_plain_data_too_test() {
  // The variant the executor reports once it can compile candidates carries a
  // record of three strings, so it holds no function value and survives the
  // trip a distribution connection gives it.
  let compiles =
    remote_census.Compiles(record.Identity(
      build: "build-1",
      seam: "seam-1",
      evaluator: "evaluator-1",
    ))
  assert function_values(compiles) == 0
  assert wire_round_trip(compiles) == compiles
}

pub fn a_maximum_size_file_read_fits_the_reservation_test() {
  let rig = rig()
  let remote = attached(rig, 0).surface
  let path = rig.checkout <> "/big.txt"
  let assert Ok(Nil) = simplifile.write(path, string.repeat("a", 8_388_608))
  let read =
    surface.run(remote, call("fs_read", [#("path", json.String(path))], 0))
  assert result.is_ok(text_of(read))
  stop(rig)
}

// --- retirement ------------------------------------------------------------

fn gone() -> Result(Nil, String) {
  Ok(Nil)
}

fn stuck() -> Result(Nil, String) {
  Error("the helper pool is still retiring")
}

fn nothing() -> Nil {
  Nil
}

pub fn only_the_helper_witness_reports_all_retired_test() {
  let all = [
    #(custody.Namespace, gone),
    #(custody.Broker, gone),
    #(custody.Helpers, gone),
  ]
  assert executor_plane.retire(nothing, gone, all) == protocol.AllRetired
}

pub fn a_helper_pool_that_did_not_retire_is_unknown_cleanup_test() {
  let pending = [
    #(custody.Namespace, gone),
    #(custody.Broker, gone),
    #(custody.Helpers, stuck),
  ]
  assert executor_plane.retire(nothing, gone, pending)
    == protocol.UnknownCleanup(count: 1)
}

pub fn a_scope_with_no_helper_cleanup_has_no_witness_test() {
  // Every filed cleanup succeeded, and still nothing proves the helpers are
  // gone, so the scope cannot be called retired.
  let no_pool = [#(custody.Namespace, gone), #(custody.Broker, gone)]
  assert executor_plane.retire(nothing, gone, no_pool)
    == protocol.UnknownCleanup(count: 1)
  assert executor_plane.retire(nothing, gone, [])
    == protocol.UnknownCleanup(count: 1)
}

pub fn children_that_did_not_stop_are_counted_test() {
  let all = [#(custody.Broker, gone), #(custody.Helpers, gone)]
  assert executor_plane.retire(nothing, stuck, all)
    == protocol.UnknownCleanup(count: 1)
  let both = [#(custody.Broker, stuck), #(custody.Helpers, stuck)]
  assert executor_plane.retire(nothing, stuck, both)
    == protocol.UnknownCleanup(count: 3)
}

pub fn cleanups_run_in_shutdown_order_whatever_order_they_were_filed_test() {
  let order = process.new_subject()
  let step = fn(name) {
    fn() {
      process.send(order, name)
      Ok(Nil)
    }
  }
  let filed = [
    #(custody.Namespace, step("namespace")),
    #(custody.Helpers, step("helpers")),
    #(custody.Broker, step("broker")),
  ]
  let outcome =
    executor_plane.retire(
      fn() { process.send(order, "servers") },
      fn() {
        process.send(order, "children")
        Ok(Nil)
      },
      filed,
    )
  assert outcome == protocol.AllRetired
  let seen =
    list.map([1, 2, 3, 4, 5], fn(_n) {
      let assert Ok(name) = process.receive(order, 1000)
      name
    })
  assert seen == ["servers", "children", "broker", "helpers", "namespace"]
}

// The prepared build seed beside the repository, when this host has a
// toolchain to run it with. Code mode registers only where both exist.
fn prepared_seed() -> Result(String, String) {
  let assert Ok(here) = simplifile.current_directory()
    as "the test runner has a working directory"
  let seed = here <> "/../../build/codemode-seed"
  case codemode.discover(seed) {
    Ok(_toolchain) -> Ok(seed)
    Error(reason) -> Error(reason)
  }
}

pub fn a_plane_offers_code_mode_the_owner_bound_capabilities_test() {
  case prepared_seed() {
    Error(reason) ->
      io.println_error(
        "SKIP a_plane_offers_code_mode_the_owner_bound_capabilities: " <> reason,
      )
    Ok(seed) -> {
      let rig = rig_with(Some(seed))
      let census = attached(rig, 0).attached.census
      let assert Ok(code_mode) =
        list.find(census.tools, fn(described: tool.Described) {
          described.name == "code_mode"
        })
        as "an executor with a toolchain registers code_mode"

      // The executor has no Agency, notes door or mailbox of its own. What
      // the model is told it may call there comes from the owner-bound
      // configuration the factory applied, and the owner answers the calls.
      list.each(
        ["strand.spawn", "notes.put", "schedule.create", "peer.roster"],
        fn(cap) {
          assert string.contains(code_mode.description, cap)
        },
      )
      stop(rig)
    }
  }
}

// A program which calls two owner-bound capabilities and reports.
const owner_program =
  "import cap/notes
import cap/report
import cap/strand
import gleam/int
import gleam/list

pub fn main() -> report.Outcome {
  case strand.roster() {
    Ok(peers) -> write(list.length(peers))
    Error(error) -> report.failure(strand.error_text(error))
  }
}

fn write(peers: Int) -> report.Outcome {
  case notes.put(\"proof\", report.string(\"from the executor\")) {
    Ok(Nil) -> report.text(\"note written, roster of \" <> int.to_string(peers))
    Error(error) -> report.failure(notes.error_text(error))
  }
}
"

pub fn a_program_on_the_executor_reaches_the_owners_doors_test() {
  case exec.unjailed_skip_reason(exec.host_platform()), prepared_seed() {
    option.Some(reason), _ ->
      io.println_error("SKIP a_program_reaches_the_owners_doors: " <> reason)
    option.None, Error(reason) ->
      io.println_error("SKIP a_program_reaches_the_owners_doors: " <> reason)
    option.None, Ok(seed) -> {
      let seen = process.new_subject()
      let services =
        owner_services.OwnerServices(
          ..fixtures.quiet_services(),
          capability: owner_codemode.answering(
            codemode.owner_serving(
              codemode.BothSeams,
              over: owner_codemode_test.agency_over(seen),
              schedules: None,
            ),
            peers: owner_codemode_test.mailbox(seen),
          ),
          holds: fn(_caller, _tool) { Ok(Nil) },
        )
      let scratch = shallow_scratch()
      let rig = rig_over(Some(seed), services, scratch)
      let remote = attached(rig, 0).surface

      // A real compile in the executor's jail and a real satellite, whose two
      // capability calls cross the owner port to doors that are not on the
      // executor. The note is written for the strand the call named.
      let outcome =
        surface.run(
          remote,
          call(
            "code_mode",
            [
              #("program", json.String(owner_program)),
              #("within_ms", json.Int(240_000)),
            ],
            0,
          ),
        )
      let assert Ok(text) = text_of(outcome)
      assert string.contains(text, "note written, roster of 0")
      assert process.receive(seen, 1000) == Ok("roster main")
      assert process.receive(seen, 1000) == Ok("note main proof")
      stop(rig)
      let _removed = simplifile.delete_all([scratch])
      Nil
    }
  }
}

// A code-mode execution binds a unix socket under the state root, and a socket
// path may be about a hundred bytes, so a program test keeps its state in a
// shallow directory of its own. It is not under /tmp, which the jail replaces.
fn shallow_scratch() -> String {
  let directory =
    "/var/tmp/.loom-executor-plane-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let _removed = simplifile.delete_all([directory])
  let assert Ok(Nil) = simplifile.create_directory_all(directory)
    as "the shallow scratch directory is created"
  directory
}

pub fn the_scope_limit_is_the_default_unless_a_positive_integer_is_set_test() {
  assert executor_plane.scope_limits_from(Error(Nil)).max_unclean_scopes == 16
  assert executor_plane.scope_limits_from(Ok("2")).max_unclean_scopes == 2
  assert executor_plane.scope_limits_from(Ok("1")).max_unclean_scopes == 1
  assert executor_plane.scope_limits_from(Ok("64")).max_unclean_scopes == 64

  // A setting that cannot be a limit leaves the default, as an unparseable
  // helper pool size does.
  assert executor_plane.scope_limits_from(Ok("0")).max_unclean_scopes == 16
  assert executor_plane.scope_limits_from(Ok("-3")).max_unclean_scopes == 16
  assert executor_plane.scope_limits_from(Ok("many")).max_unclean_scopes == 16
  assert executor_plane.scope_limits_from(Ok("")).max_unclean_scopes == 16
}

// --- the evolution plane ---------------------------------------------------------

// The attach token the evolution tests present. The surface mints its own, so a
// test that sends raw protocol messages after attaching fixes it here.
fn evolution_token() -> BitArray {
  bit_array.from_string("evolution-test-token")
}

// An executor whose workspace has a code-mode seed and whose jail is real, the
// only kind that can build a candidate. A host without either skips, naming
// why, as the code-mode cases above do.
type Evolving {
  Evolving(rig: Rig, identity: record.Identity)
}

fn with_evolution(name: String, body: fn(Evolving) -> Nil) -> Nil {
  case exec.unjailed_skip_reason(exec.host_platform()), prepared_seed() {
    option.Some(reason), _ ->
      io.println_error("SKIP " <> name <> ": " <> reason)
    option.None, Error(reason) ->
      io.println_error("SKIP " <> name <> ": " <> reason)
    option.None, Ok(seed) -> {
      let scratch = shallow_scratch()

      // The candidate's author test runs a process through `cap/proc`, which
      // asks the owner whether the strand holds `bash`, so the owner here
      // answers yes.
      let services =
        owner_services.OwnerServices(
          ..fixtures.quiet_services(),
          holds: fn(_caller, _tool) { Ok(Nil) },
        )
      let rig = rig_over(Some(seed), services, scratch)
      let census = attached_census(rig)
      let assert remote_census.Compiles(identity) = census.evolution
        as "an executor with code mode compiles candidates"
      body(Evolving(rig:, identity:))

      // A scope the body left open is closed, so no generation's jail
      // outlives the test. A scope the body closed answers again harmlessly.
      let _closed = close(rig, 0)
      stop(rig)
      let _removed = simplifile.delete_all([scratch])
      Nil
    }
  }
}

// Attaches session `s1` with the token the evolution tests present, and returns
// the census the executor reported. A second attach with the same token rebinds
// the scope without rebuilding it.
fn attached_census(rig: Rig) -> RemoteCensus {
  let assert Ok(attachment) =
    surface.attach(
      surface.Config(
        ..config(rig, "s1", "proj", 0),
        mint_token: evolution_token,
        attached: fn(_attached) { Nil },
      ),
    )
    as "the attach succeeds"
  attachment.attached.census
}

// The fixture extension as a candidate stamped with the executor's own
// identity.
fn candidate_of(identity: record.Identity) -> record.Candidate {
  record.identified(
    record.Candidate(
      ..record_test.candidate(),
      name: "evolution_echo",
      identity:,
      files: fixture.extension(1),
      test_entry: Some("evolution_check"),
      description: "A governed live echo fixture.",
      input_schema: json.to_string(fixture.schema()),
    ),
  )
}

// The selection that approves the candidate's first generation.
fn selection_of(candidate: record.Candidate) -> record.Selection {
  record.Selection(
    candidate.id,
    record.evidence_placeholder(),
    candidate.scope,
    candidate.name,
    1,
  )
}

// Builds the fixture on the executor, which is a real compile in the jail.
fn build_generation(
  evolving: Evolving,
) -> Result(protocol.Staged, protocol.Refusal) {
  let candidate = candidate_of(evolving.identity)
  let reply = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionStage(
      session: "s1",
      incarnation: 0,
      token: evolution_token(),
      selection: selection_of(candidate),
      candidate:,
      reply:,
    ),
  )
  let assert Ok(answer) = process.receive(reply, 600_000)
    as "the executor answers a stage"
  answer
}

fn retire_generation(
  evolving: Evolving,
  handle: protocol.Handle,
) -> Result(protocol.CloseOutcome, protocol.Refusal) {
  let reply = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionRetire(
      session: "s1",
      incarnation: 0,
      token: evolution_token(),
      handle:,
      reply:,
    ),
  )
  let assert Ok(answer) = process.receive(reply, 60_000)
    as "the executor answers a retire"
  answer
}

fn evaluate_fixture(
  evolving: Evolving,
  step: String,
) -> protocol.ExecutionAnswer {
  let reply = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionEvaluate(
      incarnation: 0,
      token: evolution_token(),
      coordinates: fixtures.evolution_coordinates("s1", step),
      candidate: candidate_of(evolving.identity),
      reply:,
    ),
  )
  let assert Ok(answer) = process.receive(reply, 600_000)
    as "the executor answers an evaluate"
  answer
}

/// The whole life of a generation on the executor: a build names the fixture's
/// tool, a promoted run answers with the built version's marker, a hook for an
/// event the manifest never declared is unhandled, and a retire answers
/// `AllRetired`, again when repeated.
pub fn an_executor_builds_runs_and_retires_a_generation_test() {
  use evolving <- with_evolution(
    "an_executor_builds_runs_and_retires_a_generation",
  )
  let assert Ok(built) = build_generation(evolving)
    as "the fixture builds in the jail"

  // A serving generation answers a census of its own helper pool.
  let census = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionInventory(
      session: "s1",
      incarnation: 0,
      handle: built.handle,
      reply: census,
    ),
  )
  let assert Ok(Ok(json.Object(_fields))) = process.receive(census, 20_000)
    as "the executor answers an inventory"
  assert list.map(built.tools, fn(described: tool.Described) { described.name })
    == ["evolution_echo"]
  assert built.hooks == []
  assert built.superseded == []

  // The tool runs in the generation's own jail and answers with its version.
  let reply = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionRun(
      incarnation: 0,
      token: evolution_token(),
      coordinates: fixtures.evolution_coordinates("s1", "run-1"),
      target: protocol.Promoted(handle: built.handle, tool: "evolution_echo"),
      args: json.Object([#("say", json.String("fresh"))]),
      reply:,
    ),
  )
  let assert Ok(protocol.RunFinished(outcome)) = process.receive(reply, 120_000)
    as "the executor answers a run"
  assert text_of(outcome) == Ok("version-1:fresh")

  // The manifest declares no hooks, so the generation does not handle one.
  let heard = process.new_subject()
  address.deliver(
    evolving.rig.address,
    protocol.EvolutionHook(
      session: "s1",
      incarnation: 0,
      token: evolution_token(),
      handle: built.handle,
      event: "tool_call",
      payload: msgpack.NilValue,
      within_ms: 5000,
      reply: heard,
    ),
  )
  let assert Ok(answer) = process.receive(heard, 60_000)
    as "the executor answers a hook"
  assert answer == Error(hooks.Unhandled)

  // A retire is idempotent: the second one finds nothing and answers the same.
  assert retire_generation(evolving, built.handle) == Ok(protocol.AllRetired)
  assert retire_generation(evolving, built.handle) == Ok(protocol.AllRetired)
  Nil
}

/// A close after a build whose generation was never retired still retires it.
/// The evolution actor is filed in the scope's custody, so the close stops the
/// generation's jail and reports `AllRetired`, and the candidate scratch goes
/// with it.
pub fn a_close_retires_a_generation_the_orchestrator_never_retired_test() {
  use evolving <- with_evolution(
    "a_close_retires_a_generation_the_orchestrator_never_retired",
  )
  let assert Ok(_built) = build_generation(evolving)
    as "the fixture builds in the jail"
  let scratch = evolving.rig.state <> "/evolution/run/s1"
  assert simplifile.is_directory(scratch) == Ok(True)
  assert close(evolving.rig, 0) == Ok(protocol.AllRetired)
  assert simplifile.is_directory(scratch) == Ok(False)
  Nil
}

/// The author tests of a candidate run on the executor and the report comes
/// back as JSON with its verdict. A second evaluate under the same call key is
/// the same call re-sent and reads the same report. The fixture's tests are
/// deterministic, so equal answers alone would not show that the second did
/// not run them again; that the host joins a key is pinned in
/// `remote/host_execution_test`, and this case shows the plane end to end.
pub fn an_evaluate_reports_a_verdict_and_a_duplicate_key_joins_test() {
  use evolving <- with_evolution(
    "an_evaluate_reports_a_verdict_and_a_duplicate_key_joins",
  )
  let first = evaluate_fixture(evolving, "evaluate-1")
  let assert protocol.ExecutionFinished(value) = first
    as "the evaluation finishes"
  let assert Ok(Ok(report)) = executor_evolution.decode_report(value)
    as "the answer is a report"
  assert report.verdict == record.Passed

  // Same key, same stored answer.
  assert evaluate_fixture(evolving, "evaluate-1") == first
  Nil
}

/// The census says whether the executor compiles candidates. With code mode it
/// carries the identity candidates are stamped with, and without it the reason,
/// which `the_census_is_plain_data_with_no_function_values_test` reads.
pub fn the_census_says_whether_the_executor_compiles_test() {
  use evolving <- with_evolution(
    "the_census_says_whether_the_executor_compiles",
  )
  let assert remote_census.Compiles(identity) =
    attached_census(evolving.rig).evolution
  assert identity == evolving.identity
  assert identity.build != ""
  Nil
}

/// A daemon that serves no `[workspaces]` runs no executor host, and a
/// project's workers still need the ledger the worktree service writes to. The
/// first call opens and migrates a file that is empty, which is what the
/// service left behind when it connected too early, and a second call finds a
/// ledger that already connects and does not open it again.
pub fn ensure_ledger_migrates_an_empty_file_once_test() {
  let state = absolute(fixtures.scratch("ensure-ledger"))
  let assert Ok(Nil) = bootstrap.ensure_private_directory(state)
    as "the state root is created"
  let path = executor_plane.ledger_path(state)
  let assert Ok(Nil) = simplifile.write(path, "")
    as "an empty ledger file is left"
  let assert Error(exec_ledger.Unsupported) = exec_ledger.connect(path)
    as "the empty file does not connect"
  let assert Ok(Nil) = executor_plane.ensure_ledger(state)
  let assert Ok(ledger) = exec_ledger.connect(path)
    as "the migrated ledger connects"
  let _closed = exec_ledger.close(ledger)
  let assert Ok(Nil) = executor_plane.ensure_ledger(state)
  Nil
}
