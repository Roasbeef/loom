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
import project/model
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
    jev_boot.boot(
      settings(),
      [],
      model_router(),
      seams(printing(""), no_environment, fetch),
    )
  assert report.key == jev_boot.KeyAbsent
  assert report.resolution == jev_boot.Unchecked
  assert process.receive(asked, 0) == Error(Nil)
}

pub fn an_alias_resolves_to_the_one_version_on_its_release_date_test() {
  let #(_, report) =
    jev_boot.boot(
      settings(),
      vault(),
      model_router(),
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
    jev_boot.boot(
      settings(),
      vault(),
      model_router(),
      seams(printing("k"), no_environment, answering(two_on_one_day)),
    )
  assert report.resolution == jev_boot.Unresolved("jev-latest")
}

pub fn a_version_id_is_pinned_without_a_lookup_in_the_catalogue_test() {
  let pinned = jev_settings.Settings(..settings(), model: "jev-1.14.0")
  let #(_, report) =
    jev_boot.boot(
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
    jev_boot.boot(
      settings(),
      vault(),
      model_router(),
      seams(printing("k"), no_environment, failing),
    )
  assert report.resolution == jev_boot.Unreadable(transport.Unavailable)
  let #(_, refused) =
    jev_boot.boot(
      settings(),
      vault(),
      model_router(),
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
    jev_boot.boot(
      slow,
      vault(),
      model_router(),
      seams(printing("k"), no_environment, fetch),
    )
  assert process.receive(bounds, 0) == Ok(secrets.default_timeout_ms)
}

pub fn the_auto_rules_of_a_jev_router_are_counted_test() {
  let #(_, report) =
    jev_boot.boot(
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
    jev_boot.boot(
      settings(),
      vault(),
      model_router(),
      seams(printing("k"), no_environment, answering(catalogue_body)),
    )
  transport.fell_back(client, "unavailable")
  let assert Some(totals) = transport.totals(client, 1000)
  assert jev_meter.fallbacks(totals) == [#("unavailable", 1)]

  // The catalogue read is not an evaluation, so it is not counted.
  assert totals.requests == 0
}
