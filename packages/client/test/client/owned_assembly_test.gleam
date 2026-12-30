//// Real session assembly retains its lease behind independently owned cleanup.
//// Native drain is tested at its transport boundary; the interrupted-assembly
//// fixture holds one published effect cleanup to expose the storage ordering.

import broker/broker
import broker/exec
import broker/executor
import client/catalog
import client/codemode
import client/internal/ffi_os
import client/internal/instance_host as host
import client/internal/instance_owner as custody
import client/jobs
import client/memory_config
import client/persistent_config
import client/retryconf
import client/schedule
import client/secrets
import client/serve
import client/session_insight/host as insight_host
import client/workspace_policy
import core/agency_limits
import core/clock
import core/ids
import core/json
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/system
import gleam/string
import machine/operation
import machine/planner
import machine/strand
import provider/adapter/anthropic
import provider/model
import provider/secret
import runtime/api
import runtime/effects
import session/session
import simplifile
import storage/sqlite
import support/internal/ffi_memory
import support/local_workspace
import support/provider as provider_test
import telemetry/level
import telemetry/log
import weft/registry as address

pub fn settings() -> serve.Settings {
  let assert Ok(here) = simplifile.current_directory() as "fixture root exists"
  let root =
    here
    <> "/build/owned-assembly-"
    <> int.to_string(ffi_os.system_time_ms())
    <> "-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let catalogue =
    catalog.Catalog(
      models: [
        catalog.CatalogModel(
          name: "test",
          dialect: catalog.Anthropic,
          base_url: "https://unused.test",
          api_key_env: "UNUSED",
          model_id: "test",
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
      roles: [#(model.Main, ["test"])],
      profiles: [],
      mcp_servers: [],
      lsp_servers: [],
    )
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
    bind_host: "invalid",
    bind_port: -1,
    token_path: root <> "/never-created.token",
    workspace: root <> "/work",
    base_policy: workspace_policy.base_policy(root <> "/work"),
    helper_path: here <> "/../sandbox/loom-exec",
    helper_pool_size: 2,
    session_id: "owned",
    demand: exec.BestEffort,
    gateway: catalog.gateway(
      catalogue,
      transport: provider_test.transport(fn(_request, _events) { Nil }),
      secrets: secret.from_list([]),
      clock: clock.fixed(at: 0),
    ),
    catalog: catalogue,
    system: Some("Owned assembly fixture."),
    home: Some(root <> "/absent-home"),
    model: strand.ModelIdentity(provider: "test", model_id: "test"),
    context_window: 100_000,
    max_output_tokens: 4096,
    api: anthropic.api_name,
    compaction: operation.CompactionSettings(
      enabled: True,
      reserve_tokens: 16_384,
      keep_recent_tokens: 20_000,
    ),
    codemode_seed: root <> "/absent-seed",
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
    tools: catalog.default_tools(),
    advisor: None,
    go_caches: None,
    released: None,
    profile_sandbox: option.None,
    tool_ceiling: option.None,
    approval_ceiling: option.None,
  )
}

fn identity(seed: Int) -> ids.SessionId {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed: seed))
  id
}

fn opened(settings: serve.Settings, id: ids.SessionId) {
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
    as "manager prepares ownership before beginning assembly"
  let watch = process.monitor(host.owner(prepared))
  host.begin(prepared)
  let assert Ok(Ok(instance)) = process.receive(results, 10_000)
    as "the reserved session assembles under surviving custody"
  #(prepared, instance, watch)
}

fn lease_is_held(settings: serve.Settings) {
  let assert Error(session.SqliteOpenFailed(sqlite.LeaseHeld(..))) =
    session.open_sqlite(
      path: settings.session_path,
      owner: "probe",
      lease_ttl_ms: 60_000,
      clock: clock.from_function(ffi_os.system_time_ms),
    )
    as "the original session lease remains reserved"
  Nil
}

fn lease_is_released(settings: serve.Settings) {
  let assert Ok(#(_session, retire)) =
    session.open_sqlite_owned(
      path: settings.session_path,
      owner: "after-drain",
      lease_ttl_ms: 60_000,
      clock: clock.from_function(ffi_os.system_time_ms),
    )
    as "normal custody drain permits a fresh writer"
  assert retire() == Ok(Nil)
}

pub fn two_owned_instances_keep_reserved_ids_and_close_independently_test() {
  let first_settings = settings()
  let second_settings = settings()
  let #(first, first_instance, first_watch) =
    opened(first_settings, identity(1))
  let #(second, second_instance, second_watch) =
    opened(second_settings, identity(2))
  assert api.session_id(first_instance.runtime) == identity(1)
  assert api.session_id(second_instance.runtime) == identity(2)
  assert address.owner(first_instance.namespace)
    != address.owner(second_instance.namespace)
  lease_is_held(first_settings)
  lease_is_held(second_settings)
  assert host.close(first, within_ms: 5000) == custody.Closed
  lease_is_released(first_settings)
  assert process.is_alive(second_instance.runtime.tree.supervisor)
  lease_is_held(second_settings)
  assert host.close(second, within_ms: 5000) == custody.Closed
  lease_is_released(second_settings)
  assert simplifile.is_file(first_settings.token_path) == Ok(False)
  process.demonitor_process(first_watch)
  process.demonitor_process(second_watch)
}

/// A session assembles under custody with the executor service as a fatal
/// root beside the pool and the broker: the `Helpers` step closes it
/// (draining executions and then the pool), and the session's lease is
/// released only after that step.
pub fn the_executor_service_is_a_fatal_root_and_closes_under_custody_test() {
  let settings = settings()
  let #(prepared, instance, watch) = opened(settings, identity(22))
  let roots = serve.instance_children(instance)
  assert list.contains(
    list.map(roots, fn(root) { root.0 }),
    "the executor service",
  )
  assert process.is_alive(executor.pid(local_workspace.executor(instance)))
  lease_is_held(settings)

  assert host.close(prepared, within_ms: 5000) == custody.Closed
  assert !process.is_alive(executor.pid(local_workspace.executor(instance)))
  lease_is_released(settings)
  process.demonitor_process(watch)
}

pub fn builder_kill_mid_assembly_keeps_lease_until_published_effect_drains_test() {
  interrupted_assembly(Ok(Nil))
}

/// The daemon's registry holds a projection of a published session, not the
/// session itself.
///
/// `serve.Resident` is the value the daemon instantiates the session manager
/// with, so it is both what the manager keeps for every admitted session and
/// what it replies to every websocket upgrade with. One measurement pins both
/// holders, because they are the same value. What it must not contain is the
/// instance's `api.Runtime`, and behind it the session's whole `Effects` graph.
///
/// The bound is a ratio rather than a word count, because a real assembly's
/// size depends on the host it ran on. That the projection does not *grow*
/// with the effect graph is proved where the graph can be varied cheaply, in
/// `runtime/drain_test`.
pub fn a_resident_projection_excludes_the_session_runtime_test() {
  let settings = settings()
  let #(prepared, instance, watch) = opened(settings, identity(9))
  let resident = serve.resident(instance)

  assert ffi_memory.flat_words(resident) * 2 < ffi_memory.flat_words(instance)
    as "the projection must stay far smaller than the instance"
  assert list.length(resident.children)
    == list.length(serve.instance_children(instance))
    as "the projection must name the same fatal roots"

  // The narrow value is also the working one: the graceful drain the root runs
  // on every resident slot goes through it and nothing else.
  serve.drain_resident(resident, 1000)
  assert host.close(prepared, within_ms: 5000) == custody.Closed
  lease_is_released(settings)
  process.demonitor_process(watch)
}

pub fn failed_effect_cleanup_keeps_interrupted_assembly_reserved_test() {
  interrupted_assembly(Error("effect retirement refused"))
}

pub fn complete_runtime_shutdown_keeps_lease_until_effect_retirement_test() {
  let settings = settings()
  let cleanup = process.new_subject()
  let results = process.new_subject()
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        let assert Ok(Nil) =
          custody.publish(owner, custody.Mcp, fn() {
            let release = process.new_subject()
            process.send(cleanup, release)
            process.receive_forever(release)
            Ok(Nil)
          })
          as "effect custody precedes complete runtime assembly"
        serve.assemble_owned(settings, identity(8), log.discard(), owner)
      },
      fatal: serve.instance_children,
      results:,
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
    as "the host owns the complete session"
  let watch = process.monitor(host.owner(prepared))
  host.begin(prepared)
  let assert Ok(Ok(instance)) = process.receive(results, 5000)
    as "runtime assembly completed"
  host.cancel(prepared)
  let assert Ok(release) = process.receive(cleanup, 5000)
    as "runtime and services drain before the effect boundary"
  assert !process.is_alive(instance.runtime.tree.supervisor)
  lease_is_held(settings)
  process.send(release, Nil)
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(5000)
    as "effect retirement precedes storage release"
  lease_is_released(settings)
}

pub fn fatal_broker_death_drains_independent_resources_and_releases_lease_test() {
  let settings = settings()
  let #(_prepared, instance, watch) = opened(settings, identity(6))
  let assert Ok(pid) = broker.pid(instance.broker)
    as "the live broker has an owner"
  process.kill(pid)
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(5000)
    as "the broker leaf cannot prevent independent cleanup from proving drain"
  lease_is_released(settings)
}

pub fn fatal_service_root_kill_loses_transitive_proof_and_retains_lease_test() {
  let settings = settings()
  let #(prepared, instance, watch) = opened(settings, identity(7))
  process.kill(instance.services)
  let assert custody.RecoveryBlocked(custody.Failed(custody.Services, _reason)) =
    host.close(prepared, within_ms: 5000)
    as "killing a transitive services root cannot prove its descendants drained"
  assert process.is_alive(host.owner(prepared))
  lease_is_held(settings)
  process.demonitor_process(watch)
}

pub fn owned_assembly_refuses_another_saved_identity_before_effects_test() {
  let settings = settings()
  let assert Ok(Nil) = simplifile.create_directory_all(settings.workspace)
    as "fixture creates the session's parent directory"
  let assert Ok(#(saved, retire)) =
    session.open_sqlite_owned(
      path: settings.session_path,
      owner: "original",
      lease_ttl_ms: 60_000,
      clock: clock.from_function(ffi_os.system_time_ms),
    )
    as "fixture establishes the original saved session"
  assert session.ensure_reserved_id(saved, identity(4)) == Ok(identity(4))
  assert retire() == Ok(Nil)

  let results = process.new_subject()
  let records = process.new_subject()
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        serve.assemble_owned(
          settings,
          identity(5),
          log.new(sink: log.to_subject(records), threshold: level.Debug),
          owner,
        )
      },
      fatal: fn(_instance) { [] },
      results:,
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
    as "the manager prepares custody for the attempted reopen"
  let watch = process.monitor(host.owner(prepared))
  host.begin(prepared)
  let assert Ok(Error(_reason)) = process.receive(results, 5000)
    as "a mismatched saved identity refuses assembly"
  let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
    process.new_selector()
    |> process.select_specific_monitor(watch, fn(down) { down })
    |> process.selector_receive(5000)
    as "the refusal closes storage without starting effects"
  assert process.receive(records, 0) == Error(Nil)
  let assert Ok(#(Some(id), _parent)) = sqlite.identity(settings.session_path)
    as "the original identity projection remains readable"
  assert id == ids.session_id_to_string(identity(4))
  lease_is_released(settings)
}

fn interrupted_assembly(cleanup_result: Result(Nil, String)) {
  let settings = settings()
  let reached = process.new_subject()
  let cleanup = process.new_subject()
  let logger =
    log.new(threshold: level.Info, sink: fn(record) {
      case record.event == "server.tools" {
        True -> {
          process.send(reached, Nil)
          process.receive_forever(process.new_subject())
        }
        False -> Nil
      }
    })
  let assert Ok(prepared) =
    host.prepare(
      build: fn(owner) {
        let assert Ok(Nil) =
          custody.publish(owner, custody.Mcp, fn() {
            let release = process.new_subject()
            process.send(cleanup, release)
            process.receive_forever(release)
          })
          as "the fixture effect publishes cleanup before assembly starts"
        serve.assemble_owned(settings, identity(3), logger, owner)
      },
      fatal: fn(_instance) { [] },
      results: process.new_subject(),
      faults: process.new_subject(),
      failures: process.new_subject(),
      label: fn() { Nil },
    )
    as "manager retains the original custody witness"
  let watch = process.monitor(host.owner(prepared))
  host.begin(prepared)
  assert process.receive(reached, 5000) == Ok(Nil)
  lease_is_held(settings)
  process.kill(host.builder(prepared))
  let assert Ok(release) = process.receive(cleanup, 5000)
    as "surviving custody reaches the held effect cleanup"
  lease_is_held(settings)
  assert host.close(prepared, within_ms: 20) == custody.StillClosing
  process.send(release, cleanup_result)
  case cleanup_result {
    Ok(Nil) -> {
      let assert Ok(process.ProcessDown(reason: process.Normal, ..)) =
        process.new_selector()
        |> process.select_specific_monitor(watch, fn(down) { down })
        |> process.selector_receive(5000)
        as "only successful effect drain retires original custody"
      lease_is_released(settings)
    }
    Error(reason) -> {
      assert host.close(prepared, within_ms: 1000)
        == custody.RecoveryBlocked(custody.Failed(custody.Mcp, reason))
      assert process.is_alive(host.owner(prepared))
      lease_is_held(settings)
    }
  }
  process.demonitor_process(watch)
}

/// Startup-only diagnostics do not survive inside service restart specifications.
/// The observation reads only these disposed fixture supervisors, never a daemon.
pub fn startup_diagnostics_do_not_grow_service_restart_terms_test() {
  let small = startup_settings_words(0)
  let large = startup_settings_words(4096)
  let marker = startup_failures(4096) |> ffi_memory.flat_words
  io.println(
    "startup supervisor retained words: small="
    <> int.to_string(small)
    <> " large="
    <> int.to_string(large)
    <> " marker="
    <> int.to_string(marker),
  )
  assert large == small
    as "consumed startup diagnostics must not grow retained restart specifications"
}

fn startup_failures(count: Int) -> List(secrets.Failure) {
  list.repeat(secrets.Failure("fixture", "startup-only"), count)
}

fn startup_settings_words(count: Int) -> Int {
  let settings =
    serve.Settings(..settings(), secret_failures: startup_failures(count))
  let #(prepared, instance, watch) = opened(settings, identity(71))
  let words = instance.services |> system.get_state |> ffi_memory.flat_words
  assert host.close(prepared, within_ms: 5000) == custody.Closed
    as "the measured assembly closes through its original custody"
  lease_is_released(settings)
  process.demonitor_process(watch)
  words
}

/// Model facts retain their model table, not unrelated named profile routing.
/// All observations use real owned assemblies and release the original lease.
pub fn unused_catalogue_profiles_do_not_grow_runtime_effects_test() {
  let ordinary = effects_words_with_profiles(0)
  let small = effects_words_with_profiles(64)
  let large = effects_words_with_profiles(256)
  let roles = settings().catalog.roles
  io.println(
    "runtime Effects retained words: ordinary="
    <> int.to_string(ordinary)
    <> " profiles64="
    <> int.to_string(small)
    <> " profiles256="
    <> int.to_string(large)
    <> " marker64="
    <> int.to_string(ffi_memory.flat_words(unused_profiles(64, roles)))
    <> " marker256="
    <> int.to_string(ffi_memory.flat_words(unused_profiles(256, roles))),
  )
  assert small == ordinary
    as "unused profile tables must not enter the runtime Effects graph"
  assert large == ordinary
    as "a larger unused profile table must not multiply Effects retention"
}

fn unused_profiles(
  count: Int,
  roles: List(#(model.Role, List(String))),
) -> List(catalog.Profile) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) {
    catalog.Profile(
      "unused-" <> int.to_string(index),
      roles,
      option.None,
      option.None,
      option.None,
    )
  })
  |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
}

fn effects_words_with_profiles(count: Int) -> Int {
  let original = settings()
  let configured =
    serve.Settings(
      ..original,
      // A different fallback distinguishes a known model's table from a miss.
      context_window: 99_999,
      catalog: catalog.Catalog(
        ..original.catalog,
        profiles: unused_profiles(count, original.catalog.roles),
      ),
    )
  let #(prepared, instance, watch) = opened(configured, identity(72))
  let words = ffi_memory.flat_words(instance.runtime.effects)
  assert_model_facts(instance.runtime, "test", 100_000)
  assert_model_facts(instance.runtime, "missing", 99_999)
  assert host.close(prepared, within_ms: 5000) == custody.Closed
    as "the measured assembly closes through original custody"
  lease_is_released(configured)
  process.demonitor_process(watch)
  words
}

fn assert_model_facts(
  runtime: api.Runtime,
  provider: String,
  expected_window: Int,
) {
  let op = ids.mint_op(ids.generator(clock.fixed(1), 73)).0
  let assert planner.Admitted(context_window:, api:, ..) =
    runtime.effects.hooks.admission(effects.AdmissionQuery(
      operation: op,
      step_id: "facts-fixture",
      attempt: 1,
      configuration: strand.StrandConfiguration(
        model: strand.ModelIdentity(provider, "test"),
        thinking_level: strand.ThinkingOff,
        active_tool_names: [],
      ),
      stream_options: json.Object([]),
    ))
    as "the real composed admission hook answers model facts"
  assert context_window == expected_window
    as "known models use their entry and a missing identity uses fallback"
  assert api == anthropic.api_name as "the model facts preserve the adapter API"
}
