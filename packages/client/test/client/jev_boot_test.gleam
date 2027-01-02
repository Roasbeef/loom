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
import gleam/string
import jevelin
import project/jev
import project/model
import project/state
import provider/http
import telemetry/level
import telemetry/log
import telemetry/record

// A reply that answers the one question `request` asks.
const clear_body =
  "{\"model\":\"jev-1.14.0\",\"answers\":{\"clear_alone\":{\"type\":\"noul\",\"noul\":0.9}},\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}"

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
  jev_boot.Seams(run:, getenv:, fetch:)
}

// A project whose router is the model, so no feature uses Jev.
fn model_router() -> project_settings.Settings {
  project_settings.defaults
}

// A project whose router is Jev, so a feature uses the service.
fn routed() -> project_settings.Settings {
  project_settings.Settings(
    ..project_settings.defaults,
    router: project_settings.JevRouter,
  )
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
      [],
    )
  project_settings.Settings(
    ..routed(),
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
  let trigger =
    model.Trigger(
      id: model.TriggerId("t1"),
      source: model.SourceId("github"),
      thread: model.ThreadId("t1"),
      actor: model.ActorId("alice"),
      inputs: model.Inputs(
        model.Person,
        model.Addressed,
        None,
        model.AnswersWithheld,
      ),
      generation: 0,
      at_ms: 1,
    )
  let known = jev.Known(agents: [], note: "", text_of: fn(_) { "" })
  let shape = jev.shape(state.start(config), trigger, model.Explicit, known)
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
  let wired = seams(printing("from-vault\n"), no_environment, counting_none())
  assert jev_boot.resolve_key(settings(), vault(), wired)
    == #(Some(#("from-vault", jev_boot.FromSecrets)), None)
}

pub fn a_secrets_value_wins_over_the_environment_test() {
  let wired =
    seams(printing("from-vault\n"), fn(_) { Ok("from-env") }, counting_none())
  assert jev_boot.resolve_key(settings(), vault(), wired)
    == #(Some(#("from-vault", jev_boot.FromSecrets)), None)
}

pub fn a_failed_command_is_reported_and_the_environment_answers_test() {
  let failing = fn(_argv, _ms) { Ok(secrets.Capture(1, "")) }
  let wired = seams(failing, fn(_) { Ok("from-env") }, counting_none())
  let #(key, failure) = jev_boot.resolve_key(settings(), vault(), wired)
  assert key == Some(#("from-env", jev_boot.FromEnvironment))
  assert failure == Some(secrets.Failure("JEV_API_KEY", "the command exited 1"))
}

pub fn a_command_that_prints_only_whitespace_is_a_failed_secret_test() {
  let wired = seams(printing("  \n"), fn(_) { Ok("from-env") }, counting_none())
  let #(key, failure) = jev_boot.resolve_key(settings(), vault(), wired)
  assert failure
    == Some(secrets.Failure(
      "JEV_API_KEY",
      "the command printed only whitespace",
    ))

  // The environment then answers, as it does for any failed entry.
  assert key == Some(#("from-env", jev_boot.FromEnvironment))
  let silent = seams(printing("  \n"), no_environment, counting_none())
  assert jev_boot.resolve_key(settings(), vault(), silent) == #(None, failure)
}

pub fn the_log_says_where_the_key_came_from_once_and_never_what_it_is_test() {
  let inbox = process.new_subject()
  let logger = log.new(sink: log.to_subject(inbox), threshold: level.Debug)
  let sent = process.new_subject()
  let wired =
    seams(
      printing("sekret-value\n"),
      no_environment,
      counting(sent, 200, clear_body),
    )
  let #(client, report) =
    jev_boot.boot(settings(), Ok(vault()), routed(), wired, logger)
  jev_boot.log_report(logger, settings(), report)

  // A later use finds the key already resolved and says nothing more.
  let _ = transport.evaluate(client, evaluation())
  let lines = drain(inbox, [])
  assert list.map(lines, fn(line) { line.event }) == ["jev.key_resolved"]
  assert !string.contains(string.inspect(lines), "sekret-value")
}

fn drain(inbox: process.Subject(record.Record), seen: List(record.Record)) {
  case process.receive(inbox, 0) {
    Ok(line) -> drain(inbox, [line, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

pub fn only_the_entry_the_settings_name_is_run_test() {
  let ran = process.new_subject()
  let other = secrets.Entry("GH_TOKEN", secrets.Command(["gh", "auth"]))
  let wired = seams(recording(ran, "k"), no_environment, counting_none())
  let _ = jev_boot.resolve_key(settings(), [other, ..vault()], wired)
  assert process.receive(ran, 0) == Ok(["op", "read"])
  assert process.receive(ran, 0) == Error(Nil)
}

pub fn no_entry_and_no_variable_is_no_key_test() {
  let wired = seams(printing("unused"), no_environment, counting_none())
  assert jev_boot.resolve_key(settings(), [], wired) == #(None, None)
}

// A fetch for a test that expects no request and would notice one.
fn counting_none() -> transport.Fetch {
  fn(_, _, _) { panic as "no request was expected" }
}

pub fn nothing_is_sent_at_startup_whatever_is_on_test() {
  let sent = process.new_subject()
  let wired =
    seams(
      printing("from-vault"),
      fn(_) { Ok("from-env") },
      counting(sent, 200, clear_body),
    )

  // A key is present, with routing off and with routing on.
  let _ = booted(settings(), vault(), model_router(), wired)
  let _ = booted(settings(), vault(), routed(), wired)
  let _ = booted(settings(), vault(), jev_router_with_auto_rule(), wired)
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn a_key_with_no_feature_runs_no_command_test() {
  let ran = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting_none(),
    )
  let #(_, report) = booted(settings(), vault(), model_router(), wired)
  assert report.demand == jev_boot.Idle
  assert report.key == jev_boot.KeyUnread
  assert process.receive(ran, 0) == Error(Nil)
  jev_boot.log_report(log.discard(), settings(), report)
}

pub fn a_key_with_routing_on_is_resolved_once_at_startup_test() {
  let ran = process.new_subject()
  let wired =
    seams(recording(ran, "from-vault"), no_environment, counting_none())
  let #(_, report) = booted(settings(), vault(), routed(), wired)
  assert report.demand == jev_boot.Wanted([jev_boot.ProjectRouting])
  assert report.key == jev_boot.KeyHeld
  assert process.receive(ran, 0) == Ok(["op", "read"])
  assert process.receive(ran, 0) == Error(Nil)
}

pub fn routing_on_with_no_key_says_so_and_still_starts_test() {
  let #(_, report) =
    booted(
      settings(),
      [],
      routed(),
      seams(printing(""), no_environment, counting_none()),
    )
  assert report.key == jev_boot.KeyAbsent
  jev_boot.log_report(log.discard(), settings(), report)
}

pub fn no_key_with_no_feature_is_not_a_failure_test() {
  let wired = seams(printing(""), no_environment, counting_none())
  let #(_, report) = booted(settings(), [], model_router(), wired)
  assert report.key == jev_boot.KeyUnread
}

pub fn a_local_service_looks_no_key_up_at_startup_or_at_a_use_test() {
  let ran = process.new_subject()
  let read = process.new_subject()
  let sent = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(name) {
        process.send(read, name)
        Ok("from-env")
      },
      fn(request: http.HttpRequest, _, _) {
        process.send(sent, request)
        Error("request_transport_failed")
      },
    )
  let local =
    jev_settings.Settings(
      ..settings(),
      service: jev_settings.Local(8123),
      model: "kev-latest",
    )
  let #(client, report) = booted(local, vault(), routed(), wired)
  assert report.key == jev_boot.KeyUnneeded

  // The name of a model the owner runs is not an alias somebody else can move.
  assert report.naming == jev_boot.Version
  assert transport.service(client) == model.Local

  // A service that is down is unavailable, and that is the end of it: the one
  // request went to this machine, and nothing asked the hosted service.
  assert transport.evaluate(client, evaluation())
    == Error(transport.Unavailable)
  let assert Ok(only) = process.receive(sent, 0)
  assert string.starts_with(only.url, "http://127.0.0.1:8123/")
  assert list.key_find(only.headers, "authorization") == Error(Nil)
  assert process.receive(sent, 0) == Error(Nil)
  assert process.receive(ran, 0) == Error(Nil)
  assert process.receive(read, 0) == Error(Nil)
}

pub fn a_bad_secrets_table_does_not_stop_a_daemon_that_does_not_use_jev_test() {
  let ran = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting_none(),
    )
  let #(_, report) =
    jev_boot.boot(
      settings(),
      Error("secrets must be a [secrets] table"),
      model_router(),
      wired,
      log.discard(),
    )
  assert report.key == jev_boot.KeyUnread
  assert process.receive(ran, 0) == Error(Nil)
}

pub fn a_bad_secrets_table_leaves_only_the_environment_for_the_key_test() {
  let ran = process.new_subject()
  let wired =
    seams(
      recording(ran, "from-vault"),
      fn(_) { Ok("from-env") },
      counting_none(),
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
}

pub fn the_auto_rules_of_a_jev_router_are_counted_test() {
  let #(_, report) =
    booted(
      settings(),
      vault(),
      jev_router_with_auto_rule(),
      seams(printing("k"), no_environment, counting_none()),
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

pub fn a_feature_is_named_by_the_router_setting_test() {
  assert jev_boot.demand_of(model_router()) == jev_boot.Idle
  assert jev_boot.demand_of(routed())
    == jev_boot.Wanted([jev_boot.ProjectRouting])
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

pub fn the_booted_client_counts_what_it_sends_test() {
  let #(client, _) =
    booted(
      settings(),
      vault(),
      model_router(),
      seams(printing("k"), no_environment, counting_none()),
    )
  transport.fell_back(client, "unavailable")
  let assert Some(totals) = transport.totals(client, 1000)
  assert jev_meter.fallbacks(totals) == [#("unavailable", 1)]
  assert totals.requests == 0
}
