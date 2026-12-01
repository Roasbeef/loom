import client/codex/network
import client/jev as transport
import client/jev_boot
import client/jev_meter
import client/jev_settings
import client/project_settings
import client/project_sources
import client/secrets
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import jevelin
import project/jev
import project/model
import project/state
import provider/http
import telemetry/log

// The catalogue the service answers with: one alias and the versions it moves
// among, on release dates.
const catalogue_body =
  "{\"models\":[{\"name\":\"jev-latest\",\"description\":\"Stable\",\"release_date\":\"2026-09-15\"},{\"name\":\"jev-1.14.0\",\"description\":\"v\",\"release_date\":\"2026-09-15\"},{\"name\":\"jev-1.13.0\",\"description\":\"v\",\"release_date\":\"2026-08-01\"}]}"

fn settings() -> jev_settings.Settings {
  jev_settings.defaults
}

fn vault() -> List(secrets.Entry) {
  [secrets.Entry("JEV_API_KEY", secrets.Command(["op", "read"]))]
}

fn no_environment(_name: String) -> Result(String, Nil) {
  Error(Nil)
}

fn printing(output: String) -> secrets.Runner {
  fn(_argv, _ms) { Ok(secrets.Capture(0, output)) }
}

fn seams(
  run: secrets.Runner,
  getenv: fn(String) -> Result(String, Nil),
  fetch: transport.Fetch,
) -> jev_boot.Seams {
  jev_boot.Seams(run:, getenv:, client: fn(key, bound) {
    transport.client_with(key, bound, fetch)
  })
}

fn answering(body: String) -> transport.Fetch {
  fn(_, _, _) { Ok(network.Response(200, body)) }
}

fn model_router() -> project_settings.Settings {
  project_settings.defaults
}

fn jev_router_with_auto_rule() -> project_settings.Settings {
  let rule =
    project_sources.Rule(
      "ci",
      "github",
      model.Auto,
      ["CI failure"],
      model.ApprovalsNotGranted,
      [],
    )
  project_settings.Settings(
    ..project_settings.defaults,
    router: project_settings.JevRouter,
    sources: project_sources.Sources(..project_sources.none, rules: [rule]),
  )
}

// Boots with a table that parsed, and a log that is dropped.
fn booted(
  settings: jev_settings.Settings,
  entries: List(secrets.Entry),
  projects: project_settings.Settings,
  wired: jev_boot.Seams,
) -> #(transport.Client, jev_boot.Report) {
  jev_boot.boot(settings, Ok(entries), projects, wired, log.discard())
}

// A project whose router is Jev, so a feature uses the service.
fn routed() -> project_settings.Settings {
  project_settings.Settings(
    ..project_settings.defaults,
    router: project_settings.JevRouter,
  )
}

// A request that asks only one question, and the reply it gets.
const clear_body =
  "{\"model\":\"jev-1.14.0\",\"answers\":{\"clear_alone\":{\"type\":\"noul\",\"noul\":0.9}},\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}"

fn evaluation() -> jevelin.Request(jevelin.Evaluation(jev.Answers)) {
  let config =
    state.Config(
      project: model.ProjectId("p1"),
      workspace: "/w",
      max_workers: 1,
      queue_limit: 1,
      attention_limit: 1,
      policy_version: "v1",
    )
  let shape = jev.shape(state.start(config), model.Explicit, [])
  let message = jev.Message(text: "hello", source: jev.FromOwner)
  let assert Ok(built) = jev.request(shape, message, "jev-1.14.0")
    as "the request builds"
  built
}

// A runner that reports each command it is asked to run.
fn recording(
  ran: process.Subject(List(String)),
  output: String,
) -> secrets.Runner {
  fn(argv, _ms) {
    process.send(ran, argv)
    Ok(secrets.Capture(0, output))
  }
}

// A fetch that reports each request it is asked to send.
fn counting(
  sent: process.Subject(String),
  status: Int,
  body: String,
) -> transport.Fetch {
  fn(request: http.HttpRequest, _, _) {
    process.send(sent, request.url)
    Ok(network.Response(status, body))
  }
}

pub fn a_secrets_command_is_the_key_when_the_environment_has_none_test() {
  let wired = seams(printing("from-vault\n"), no_environment, answering("{}"))
  assert jev_boot.resolve_key(settings(), vault(), wired)
    == #(Some("from-vault"), None)
}

pub fn a_secrets_value_wins_over_the_environment_test() {
  let wired =
    seams(printing("from-vault\n"), fn(_) { Ok("from-env") }, answering("{}"))
  assert jev_boot.resolve_key(settings(), vault(), wired)
    == #(Some("from-vault"), None)
}

pub fn a_failed_command_is_reported_and_the_environment_answers_test() {
  let failing = fn(_argv, _ms) { Ok(secrets.Capture(1, "")) }
  let wired = seams(failing, fn(_) { Ok("from-env") }, answering("{}"))
  let #(key, failure) = jev_boot.resolve_key(settings(), vault(), wired)
  assert key == Some("from-env")
  assert failure == Some(secrets.Failure("JEV_API_KEY", "the command exited 1"))
}

pub fn only_the_entry_the_settings_name_is_run_test() {
  let ran = process.new_subject()
  let recording = fn(argv, _ms) {
    process.send(ran, argv)
    Ok(secrets.Capture(0, "k"))
  }
  let other = secrets.Entry("GH_TOKEN", secrets.Command(["gh", "auth"]))
  let wired = seams(recording, no_environment, answering("{}"))
  let _ = jev_boot.resolve_key(settings(), [other, ..vault()], wired)
  assert process.receive(ran, 0) == Ok(["op", "read"])
  assert process.receive(ran, 0) == Error(Nil)
}

pub fn no_entry_and_no_variable_is_no_key_test() {
  let wired = seams(printing("unused"), no_environment, answering("{}"))
  assert jev_boot.resolve_key(settings(), [], wired) == #(None, None)
}

pub fn a_keyless_boot_asks_the_service_nothing_test() {
  let asked = process.new_subject()
  let fetch = fn(_, _, _) {
    process.send(asked, Nil)
    Ok(network.Response(200, catalogue_body))
  }
  let #(_, report) =
    booted(settings(), [], routed(), seams(printing(""), no_environment, fetch))
  assert report.key == jev_boot.KeyAbsent
  assert report.resolution == jev_boot.Unchecked
  assert process.receive(asked, 0) == Error(Nil)
}

pub fn an_alias_resolves_to_the_one_version_on_its_release_date_test() {
  let #(_, report) =
    booted(
      settings(),
      vault(),
      routed(),
      seams(printing("k"), no_environment, answering(catalogue_body)),
    )
  assert report.key == jev_boot.KeyHeld
  assert report.naming == jev_boot.Alias
  assert report.resolution == jev_boot.Resolved("jev-latest", "jev-1.14.0")
}

pub fn an_alias_the_catalogue_cannot_single_out_is_unresolved_test() {
  let two_on_one_day =
    "{\"models\":[{\"name\":\"jev-latest\",\"description\":\"\",\"release_date\":\"d\"},{\"name\":\"jev-1.1\",\"description\":\"\",\"release_date\":\"d\"},{\"name\":\"jev-1.2\",\"description\":\"\",\"release_date\":\"d\"}]}"
  assert jev_boot.resolution("jev-latest", jev_boot.Alias, [])
    == jev_boot.Unresolved("jev-latest")
  let #(_, report) =
    booted(
      settings(),
      vault(),
      routed(),
      seams(printing("k"), no_environment, answering(two_on_one_day)),
    )
  assert report.resolution == jev_boot.Unresolved("jev-latest")
}

pub fn a_version_id_is_pinned_without_a_lookup_in_the_catalogue_test() {
  let pinned = jev_settings.Settings(..settings(), model: "jev-1.14.0")
  let #(_, report) =
    booted(
      pinned,
      vault(),
      jev_router_with_auto_rule(),
      seams(printing("k"), no_environment, answering(catalogue_body)),
    )
  assert report.naming == jev_boot.Version
  assert report.resolution == jev_boot.Pinned("jev-1.14.0")
}

pub fn an_unreadable_catalogue_never_stops_the_boot_test() {
  let failing = fn(_, _, _) { Error("request_timed_out") }
  let #(client, report) =
    booted(
      settings(),
      vault(),
      routed(),
      seams(printing("k"), no_environment, failing),
    )
  assert report.resolution == jev_boot.Unreadable(transport.Unavailable)
  let #(_, refused) =
    booted(
      settings(),
      vault(),
      routed(),
      seams(printing("k"), no_environment, fn(_, _, _) {
        Ok(network.Response(200, "not json"))
      }),
    )
  assert refused.resolution == jev_boot.Unreadable(transport.Invalid)

  // The client is still built, and metered, so a later use is counted.
  assert transport.totals(client, 1000) != None
}

pub fn the_catalogue_is_read_under_the_smaller_bound_test() {
  let bounds = process.new_subject()
  let fetch = fn(_, _, timeout) {
    process.send(bounds, timeout)
    Ok(network.Response(200, catalogue_body))
  }
  let slow = jev_settings.Settings(..settings(), timeout_ms: 30_000)
  let #(_, _) =
    booted(slow, vault(), routed(), seams(printing("k"), no_environment, fetch))
  assert process.receive(bounds, 0) == Ok(secrets.default_timeout_ms)
}

pub fn the_auto_rules_of_a_jev_router_are_counted_test() {
  let #(_, report) =
    booted(
      settings(),
      vault(),
      jev_router_with_auto_rule(),
      seams(printing("k"), no_environment, answering(catalogue_body)),
    )
  assert report.routing == project_settings.JevRouter
  assert report.auto_rules == 1
  assert report.naming == jev_boot.Alias

  // Logging the report is total, with the lines it holds.
  jev_boot.log_report(log.discard(), settings(), report)
}

pub fn a_version_id_is_told_from_an_alias_by_its_digit_test() {
  assert jev_boot.naming_of("jev-1.14.0") == jev_boot.Version
  assert list.all(["jev-latest", "jev-", "latest", ""], fn(name) {
    jev_boot.naming_of(name) == jev_boot.Alias
  })
}

pub fn the_booted_client_counts_what_it_sends_test() {
  let #(client, _) =
    booted(
      settings(),
      vault(),
      routed(),
      seams(printing("k"), no_environment, answering(catalogue_body)),
    )
  transport.fell_back(client, "unavailable")
  let assert Some(totals) = transport.totals(client, 1000)
  assert jev_meter.fallbacks(totals) == [#("unavailable", 1)]

  // The catalogue read is not an evaluation, so it is not counted.
  assert totals.requests == 0
}

pub fn a_key_with_no_feature_runs_no_command_and_sends_nothing_test() {
  let ran = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting(sent, 200, catalogue_body),
    )
  let #(_, report) = booted(settings(), vault(), model_router(), wired)
  assert report.demand == jev_boot.Idle
  assert report.key == jev_boot.KeyUnread
  assert report.resolution == jev_boot.NotWanted
  assert process.receive(ran, 0) == Error(Nil)
  assert process.receive(sent, 0) == Error(Nil)

  // The report says the model was not checked and nothing failed.
  jev_boot.log_report(log.discard(), settings(), report)
}

pub fn a_key_with_routing_on_sends_exactly_one_request_test() {
  let ran = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      no_environment,
      counting(sent, 200, catalogue_body),
    )
  let #(_, report) = booted(settings(), vault(), routed(), wired)
  assert report.demand == jev_boot.Wanted([jev_boot.ProjectRouting])
  assert report.key == jev_boot.KeyHeld
  assert report.resolution == jev_boot.Resolved("jev-latest", "jev-1.14.0")
  assert process.receive(ran, 0) == Ok(["op", "read"])
  assert process.receive(ran, 0) == Error(Nil)
  let assert Ok(_) = process.receive(sent, 0)
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn no_key_with_no_feature_is_not_a_failure_test() {
  let sent = process.new_subject()
  let wired =
    seams(printing(""), no_environment, counting(sent, 200, catalogue_body))
  let #(_, report) = booted(settings(), [], model_router(), wired)
  assert report.key == jev_boot.KeyUnread
  assert report.resolution == jev_boot.NotWanted
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn a_bad_secrets_table_does_not_stop_a_daemon_that_does_not_use_jev_test() {
  let ran = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting(sent, 200, catalogue_body),
    )
  let #(_, report) =
    jev_boot.boot(
      settings(),
      Error("secrets must be a [secrets] table"),
      model_router(),
      wired,
      log.discard(),
    )
  assert report.resolution == jev_boot.NotWanted
  assert process.receive(ran, 0) == Error(Nil)
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn a_bad_secrets_table_leaves_only_the_environment_for_the_key_test() {
  let ran = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting(sent, 200, catalogue_body),
    )
  let #(_, report) =
    jev_boot.boot(
      settings(),
      Error("secrets must be a [secrets] table"),
      routed(),
      wired,
      log.discard(),
    )

  // No entry ran a command, and the variable the file names still answered.
  assert report.key == jev_boot.KeyHeld
  assert process.receive(ran, 0) == Error(Nil)
  let assert Ok(_) = process.receive(sent, 0)
}

pub fn a_later_use_resolves_the_key_once_behind_the_same_client_test() {
  let ran = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      no_environment,
      counting(sent, 200, clear_body),
    )
  let #(client, report) = booted(settings(), vault(), model_router(), wired)
  assert report.key == jev_boot.KeyUnread
  assert process.receive(ran, 0) == Error(Nil)

  // The first use runs the command and sends one request, and the second sends
  // another without running the command again.
  let assert Ok(_) = transport.evaluate(client, evaluation())
  assert process.receive(ran, 0) == Ok(["op", "read"])
  let assert Ok(_) = transport.evaluate(client, evaluation())
  assert process.receive(ran, 0) == Error(Nil)
  let assert Ok(_) = process.receive(sent, 0)
  let assert Ok(_) = process.receive(sent, 0)
  assert process.receive(sent, 0) == Error(Nil)

  // Both are counted by the one meter.
  let assert Some(totals) = transport.totals(client, 1000)
  assert totals.requests == 2
  assert totals.answered == 2
}

pub fn a_later_use_without_a_key_is_counted_and_sends_nothing_test() {
  let sent = process.new_subject()
  let wired =
    seams(printing(""), no_environment, counting(sent, 200, clear_body))
  let #(client, _) = booted(settings(), [], model_router(), wired)
  assert transport.evaluate(client, evaluation()) == Error(transport.NoKey)
  assert process.receive(sent, 0) == Error(Nil)
  let assert Some(totals) = transport.totals(client, 1000)
  assert totals.without_key == 1
  assert totals.requests == 0
}

pub fn a_later_failure_is_counted_and_returned_not_raised_test() {
  let sent = process.new_subject()
  let wired = seams(printing("k"), no_environment, counting(sent, 500, "{}"))
  let #(client, _) = booted(settings(), vault(), model_router(), wired)
  assert transport.evaluate(client, evaluation())
    == Error(transport.Unavailable)
  let assert Some(totals) = transport.totals(client, 1000)
  assert totals.requests == 1
  assert totals.unreachable == 1
}

pub fn a_feature_is_named_by_the_router_setting_test() {
  assert jev_boot.demand_of(model_router()) == jev_boot.Idle
  assert jev_boot.demand_of(routed())
    == jev_boot.Wanted([jev_boot.ProjectRouting])
}
