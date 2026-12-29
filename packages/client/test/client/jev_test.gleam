//// The transport to Jev and the `[jev]` table, with a fake fetch. Nothing here
//// reaches the network.

import client/codex/network
import client/daemon/project_start
import client/jev as transport
import client/jev_key
import client/jev_meter
import client/jev_settings
import client/project_jev_judge
import client/project_settings
import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import jevelin
import project/jev
import project/model.{Explicit}
import project/state
import provider/http
import tom

// A response to a request that asks only `clear_alone`.
const clear_body =
  "{\"model\":\"jev-1.14.0\",\"answers\":{\"clear_alone\":{\"type\":\"noul\",\"noul\":0.9}},\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}"

fn request() -> jevelin.Request(jevelin.Evaluation(jev.Answers)) {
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
  let shape = jev.shape(state.start(config), trigger, Explicit, known)
  let message = jev.Message(text: "hello", source: jev.FromOwner)
  let assert Ok(built) = jev.request(shape, message, "jev-1.14.0")
    as "the request builds"
  built
}

fn answering(status: Int, body: String) -> transport.Fetch {
  fn(_, _, _) { Ok(network.Response(status, body)) }
}

fn client(fetch: transport.Fetch) -> transport.Client {
  transport.client_with(Some("sekret"), 3000, fetch)
}

pub fn a_client_with_no_key_sends_nothing_test() {
  let sent = process.new_subject()
  let fetch = fn(_, _, _) {
    process.send(sent, Nil)
    Ok(network.Response(200, clear_body))
  }
  let silent = transport.client_with(None, 3000, fetch)
  assert transport.evaluate(silent, request()) == Error(transport.NoKey)
  assert process.receive(sent, 0) == Error(Nil)
}

pub fn the_key_is_a_bearer_header_and_nowhere_else_test() {
  let seen = process.new_subject()
  let fetch = fn(sent: http.HttpRequest, limit, timeout) {
    process.send(seen, #(sent, limit, timeout))
    Ok(network.Response(200, clear_body))
  }
  let assert Ok(answered) = transport.evaluate(client(fetch), request())
  assert answered.model == "jev-1.14.0"
  let assert Ok(#(sent, limit, timeout)) = process.receive(seen, 0)
  assert list.key_find(sent.headers, "authorization") == Ok("Bearer sekret")
  assert !string.contains(sent.url, "sekret")
  assert !string.contains(sent.body, "sekret")
  assert string.starts_with(sent.url, jevelin.origin)
  assert limit == transport.response_limit_bytes
  assert timeout == 3000
}

pub fn a_local_client_asks_this_machine_and_holds_no_key_test() {
  let seen = process.new_subject()
  let fetch = fn(sent: http.HttpRequest, _, _) {
    process.send(seen, sent)
    Ok(network.Response(200, clear_body))
  }
  let assert Ok(holder) =
    jev_key.start(fn() { Some(fn() { "sekret" }) }, within: 1000)

  // Handing it a key's holder changes nothing, because there is no place in it
  // for a key.
  let local =
    transport.local_with(8009, 3000, fetch)
    |> transport.keyed_by(holder, 1000)
  assert transport.service(local) == model.Local
  assert transport.service(client(fetch)) == model.Hosted
  let assert Ok(_) = transport.evaluate(local, request())
  let assert Ok(sent) = process.receive(seen, 0)
  assert sent.url == "http://127.0.0.1:8009/v1/systemone"
  assert list.key_find(sent.headers, "authorization") == Error(Nil)
  assert !string.contains(string.inspect(sent), "sekret")
}

pub fn an_answer_with_more_members_and_an_owner_in_its_model_is_read_test() {
  // An open server may add members of its own to the reply, and names its model
  // as `owner/model`. The answers themselves are still held to the request.
  let body =
    "{\"id\":\"r1\",\"latency_ms\":41.5,\"timings\":{\"decode\":3},\"model\":\"jaredpalmer/kev-0.8b\",\"answers\":{\"clear_alone\":{\"type\":\"noul\",\"noul\":0.9}},\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}"
  let local = transport.local_with(8009, 3000, answering(200, body))
  let assert Ok(evaluation) = transport.evaluate(local, request())
  let assert Ok(accepted) = jev.accept(evaluation)
  assert accepted.model == "jaredpalmer/kev-0.8b"
  assert accepted.answers.clear_alone == 9000
}

pub fn a_projects_record_names_the_service_messages_go_to_test() {
  let hosted = client(answering(200, clear_body))
  let local = transport.local_with(8009, 3000, answering(200, clear_body))
  let of = project_start.decision_service
  assert of(project_settings.JevRouter, hosted) == Some("hosted")
  assert of(project_settings.JevRouter, local) == Some("local")
  assert of(project_settings.ModelRouter, hosted) == None
  assert of(project_settings.ModelRouter, local) == None
}

pub fn a_printed_client_does_not_show_the_key_test() {
  let shown = string.inspect(client(answering(200, clear_body)))
  assert !string.contains(shown, "sekret")
}

pub fn any_status_but_200_or_a_failed_exchange_is_unavailable_test() {
  list.each([401, 422, 429, 500, 529], fn(status) {
    assert transport.evaluate(client(answering(status, "{}")), request())
      == Error(transport.Unavailable)
  })
  let failing = fn(_, _, _) { Error("request_timed_out") }
  assert transport.evaluate(client(failing), request())
    == Error(transport.Unavailable)
}

pub fn a_200_that_is_not_an_answer_to_the_request_is_invalid_test() {
  assert transport.evaluate(client(answering(200, "not json")), request())
    == Error(transport.Invalid)
  let extra =
    "{\"model\":\"m\",\"answers\":{\"clear_alone\":{\"type\":\"noul\",\"noul\":0.9},\"other\":{\"type\":\"noul\",\"noul\":0.1}},\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
  assert transport.evaluate(client(answering(200, extra)), request())
    == Error(transport.Invalid)
}

pub fn a_pass_stops_asking_at_the_first_unavailable_test() {
  let calls = process.new_subject()
  let fetch = fn(_, _, _) {
    process.send(calls, Nil)
    Error("request_transport_failed")
  }
  let results =
    transport.pass(
      client(fetch),
      [#("a", request()), #("b", request()), #("c", request())],
      fn() { 0 },
      45_000,
    )
  assert results
    == [
      #("a", transport.Failed(transport.Unavailable)),
      #("b", transport.Skipped),
      #("c", transport.Skipped),
    ]
  assert process.receive(calls, 0) == Ok(Nil)
  assert process.receive(calls, 0) == Error(Nil)
}

pub fn an_invalid_answer_does_not_stop_the_pass_test() {
  let results =
    transport.pass(
      client(answering(200, "garbage")),
      [#("a", request()), #("b", request())],
      fn() { 0 },
      45_000,
    )
  assert results
    == [
      #("a", transport.Failed(transport.Invalid)),
      #("b", transport.Failed(transport.Invalid)),
    ]
}

pub fn a_pass_sends_no_request_that_could_not_finish_inside_its_bound_test() {
  // One request may take 3 s, and the pass is bounded to 2 s, so the clock
  // cannot show a moment at which a request would finish in time.
  let calls = process.new_subject()
  let fetch = fn(_, _, _) {
    process.send(calls, Nil)
    Ok(network.Response(200, clear_body))
  }
  let tight =
    transport.pass(
      client(fetch),
      [#("a", request()), #("b", request())],
      fn() { 0 },
      2000,
    )
  assert tight == [#("a", transport.Skipped), #("b", transport.Skipped)]
  assert process.receive(calls, 0) == Error(Nil)

  // The same batch under the real bound is asked in full.
  let roomy =
    transport.pass(
      client(fetch),
      [#("a", request()), #("b", request())],
      fn() { 0 },
      45_000,
    )
  assert list.all(roomy, fn(each) {
    case each.1 {
      transport.Answered(_) -> True
      transport.Failed(_) | transport.Skipped -> False
    }
  })
}

pub fn the_key_comes_from_the_variable_the_settings_name_test() {
  let lookup = fn(name) {
    case name {
      "JEV_API_KEY" -> Ok("  k  ")
      "BLANK" -> Ok("   ")
      _ -> Error(Nil)
    }
  }
  assert transport.key_from(jev_settings.defaults, lookup) == Some("k")
  let blank =
    jev_settings.Settings(..jev_settings.defaults, api_key_env: "BLANK")
  assert transport.key_from(blank, lookup) == None
  let unset =
    jev_settings.Settings(..jev_settings.defaults, api_key_env: "UNSET")
  assert transport.key_from(unset, lookup) == None
}

fn parsed(text: String) -> dict.Dict(String, tom.Toml) {
  let assert Ok(document) = tom.parse(text) as "the document parses"
  document
}

pub fn the_jev_table_defaults_and_bounds_its_keys_test() {
  assert jev_settings.from_document(dict.new()) == Ok(jev_settings.defaults)
  assert jev_settings.from_document(parsed(
      "[jev]\napi_key_env = \"MY_KEY\"\nmodel = \"jev-1.14.0\"\ntimeout_ms = 500\n",
    ))
    == Ok(jev_settings.Settings(
      jev_settings.Hosted,
      "MY_KEY",
      "jev-1.14.0",
      500,
    ))
  list.each(
    [
      "timeout_ms = 499",
      "timeout_ms = 30001",
      "timeout_ms = \"3000\"",
      "api_key_env = \"1BAD\"",
      "api_key_env = \"has space\"",
      "model = \"two words\"",
      "model = \"\"",
      "origin = \"https://example.test\"",
    ],
    fn(line) {
      let assert Error(_) =
        jev_settings.from_document(parsed("[jev]\n" <> line <> "\n"))
        as line
      Nil
    },
  )
}

pub fn a_local_service_is_chosen_by_name_and_has_only_a_port_test() {
  let read = fn(text) { jev_settings.from_document(parsed(text)) }
  assert read("[jev]\nservice = \"hosted\"\n") == Ok(jev_settings.defaults)
  assert read("[jev]\nservice = \"local\"\n")
    == Ok(jev_settings.Settings(
      jev_settings.Local(8009),
      "JEV_API_KEY",
      "kev-latest",
      3000,
    ))

  // The local service has its own model and bound, and the hosted service's are
  // not taken for it.
  let both =
    "[jev]\nservice = \"local\"\nmodel = \"jev-1.14.0\"\ntimeout_ms = 500\n[jev.local]\nport = 9000\nmodel = \"jaredpalmer/kev-0.8b\"\ntimeout_ms = 8000\n"
  assert read(both)
    == Ok(jev_settings.Settings(
      jev_settings.Local(9000),
      "JEV_API_KEY",
      "jaredpalmer/kev-0.8b",
      8000,
    ))

  // A table for a service that is not in force is checked and changes nothing.
  assert read("[jev.local]\nport = 9000\n") == Ok(jev_settings.defaults)
  list.each(
    [
      "[jev]\nservice = \"both\"\n",
      "[jev]\nservice = 1\n",
      "[jev]\nlocal = 8009\n",
      "[jev.local]\nport = 0\n",
      "[jev.local]\nport = 65536\n",
      "[jev.local]\nport = \"8009\"\n",
      "[jev.local]\ntimeout_ms = 499\n",
      "[jev.local]\nmodel = \"two words\"\n",
      "[jev.local]\nbase_url = \"https://example.test\"\n",
      "[jev.local]\nhost = \"10.0.0.2\"\n",
      "[jev.local]\napi_key_env = \"MY_KEY\"\n",
    ],
    fn(text) {
      let assert Error(_) = read(text) as text
      Nil
    },
  )
}

pub fn the_router_defaults_to_the_model_and_names_jev_only_by_the_word_test() {
  assert project_settings.defaults.router == project_settings.ModelRouter
  let assert Ok(settings) =
    project_settings.from_document(parsed("[project]\nrouter = \"jev\"\n"))
  assert settings.router == project_settings.JevRouter
  let assert Ok(model_settings) =
    project_settings.from_document(parsed("[project]\nrouter = \"model\"\n"))
  assert model_settings.router == project_settings.ModelRouter
  list.each(["router = \"Jev\"", "router = true", "router = \"\""], fn(line) {
    let assert Error(_) =
      project_settings.from_document(parsed("[project]\n" <> line <> "\n"))
      as line
    Nil
  })
}

pub fn the_attach_bar_is_a_percent_above_one_half_test() {
  assert project_settings.defaults.jev_min_probability == 80
  let assert Ok(settings) =
    project_settings.from_document(parsed(
      "[project]\njev_min_probability = 51\n",
    ))
  assert settings.jev_min_probability == 51
  list.each(["50", "101", "\"80\""], fn(value) {
    let assert Error(_) =
      project_settings.from_document(parsed(
        "[project]\njev_min_probability = " <> value <> "\n",
      ))
      as value
    Nil
  })
}

const catalogue_file =
  "[models.opus]\nprovider = \"x\"\n[profiles.cheap.roles]\nmain = [\"opus\"]\n[[project.agent]]\nname = \"small fixes\"\nuse_for = \"one-file fixes\"\nprofile = \"cheap\"\n[[project.agent]]\nname = \"refactors\"\nuse_for = \"large changes\"\nmodel = \"opus\"\n"

pub fn an_agent_catalogue_names_only_what_the_file_defines_test() {
  let assert Ok(settings) =
    project_settings.from_document(parsed(catalogue_file))
  assert settings.agents
    == [
      project_settings.Agent(
        name: "small fixes",
        use_for: "one-file fixes",
        profile: Some("cheap"),
        model: None,
      ),
      project_settings.Agent(
        name: "refactors",
        use_for: "large changes",
        profile: None,
        model: Some("opus"),
      ),
    ]
  let refused = fn(file: String) {
    let assert Error(_) = project_settings.from_document(parsed(file)) as file
    Nil
  }

  // A profile or a model the file does not define, an entry that names
  // neither, a repeated name and an unknown key are each refused.
  refused(string.replace(
    catalogue_file,
    "profile = \"cheap\"",
    "profile = \"ghost\"",
  ))
  refused(string.replace(
    catalogue_file,
    "model = \"opus\"\n",
    "model = \"ghost\"\n",
  ))
  refused(string.replace(catalogue_file, "profile = \"cheap\"\n", ""))
  refused(string.replace(catalogue_file, "\"refactors\"", "\"small fixes\""))
  refused(string.replace(
    catalogue_file,
    "use_for = \"large changes\"",
    "use_for = \"large changes\"\nextra = 1",
  ))
}

pub fn a_catalogue_holds_at_most_sixteen_agents_test() {
  let one =
    "[[project.agent]]\nname = \"a#\"\nuse_for = \"u\"\nmodel = \"opus\"\n"
  let build = fn(count: Int) {
    "[models.opus]\nprovider = \"x\"\n"
    <> string.concat(
      list.index_map(list.repeat(Nil, count), fn(_, index) {
        string.replace(one, "#", string.inspect(index + 1))
      }),
    )
  }
  let assert Ok(_) = project_settings.from_document(parsed(build(16)))
  let assert Error(_) = project_settings.from_document(parsed(build(17)))
  Nil
}

pub fn a_transport_failure_has_a_ledger_word_in_routing_test() {
  assert project_jev_judge.why_of(transport.NoKey) == jev.NoKey
  assert project_jev_judge.why_of(transport.Unavailable) == jev.Unavailable
  assert project_jev_judge.why_of(transport.Invalid) == jev.Invalid
}

pub fn the_jev_table_is_not_a_project_setting_test() {
  // The table belongs to the daemon, so a file with only `[jev]` leaves the
  // project settings as they are and the daemon reads it on its own.
  let file = "[jev]\nmodel = \"jev-1.14.0\"\n"
  assert project_settings.from_document(parsed(file))
    == Ok(project_settings.defaults)
  assert jev_settings.from_document(parsed(file))
    == Ok(jev_settings.Settings(
      jev_settings.Hosted,
      "JEV_API_KEY",
      "jev-1.14.0",
      3000,
    ))
}

pub fn a_metered_client_counts_each_use_by_its_outcome_test() {
  let assert Ok(meter) = jev_meter.start()
  let ticks = process.new_subject()
  list.each([100, 140, 200, 290], fn(tick) { process.send(ticks, tick) })
  let clock = fn() {
    let assert Ok(now) = process.receive(ticks, 0) as "the scripted clock"
    now
  }
  let answered =
    client(answering(200, clear_body))
    |> transport.metered(meter)
    |> transport.timed(clock)
  let assert Ok(_) = transport.evaluate(answered, request())
  let failing =
    client(answering(500, "{}"))
    |> transport.metered(meter)
    |> transport.timed(clock)
  let assert Error(_) = transport.evaluate(failing, request())
  let assert Some(totals) = transport.totals(answered, 1000)
  assert totals.requests == 2
  assert totals.answered == 1
  assert totals.unreachable == 1
  assert totals.elapsed_ms == 40 + 90
  assert totals.input_tokens == 10
  assert totals.output_tokens == 1
}

pub fn an_unmetered_client_has_no_totals_and_counts_nothing_test() {
  let plain = client(answering(200, clear_body))
  let assert Ok(_) = transport.evaluate(plain, request())
  transport.fell_back(plain, "low_clarity")
  assert transport.totals(plain, 10) == None
}

pub fn a_fallback_is_counted_under_its_reason_test() {
  let assert Ok(meter) = jev_meter.start()
  let counted = client(answering(200, clear_body)) |> transport.metered(meter)
  transport.fell_back(counted, "low_clarity")
  transport.fell_back(counted, "low_clarity")
  transport.fell_back(counted, "unavailable")
  let assert Some(totals) = transport.totals(counted, 1000)
  assert jev_meter.fallbacks(totals)
    == [#("low_clarity", 2), #("unavailable", 1)]
}

pub fn a_keyless_use_is_counted_but_sends_nothing_test() {
  let assert Ok(meter) = jev_meter.start()
  let silent =
    transport.client_with(None, 3000, answering(200, clear_body))
    |> transport.metered(meter)
  let assert Error(transport.NoKey) = transport.evaluate(silent, request())
  let assert Some(totals) = transport.totals(silent, 1000)
  assert totals.without_key == 1
  assert totals.requests == 0
}

pub fn a_bounded_client_keeps_its_key_meter_and_clock_and_changes_the_bound_test() {
  let assert Ok(meter) = jev_meter.start()
  let seen = process.new_subject()
  let fetch = fn(sent: http.HttpRequest, _limit, timeout) {
    process.send(seen, #(list.key_find(sent.headers, "authorization"), timeout))
    Ok(network.Response(200, clear_body))
  }
  let ticks = process.new_subject()
  list.each([100, 140], fn(tick) { process.send(ticks, tick) })
  let clock = fn() {
    let assert Ok(now) = process.receive(ticks, 0) as "the scripted clock"
    now
  }
  let base = client(fetch) |> transport.metered(meter) |> transport.timed(clock)
  let patient = transport.bounded(base, 9000)
  let assert Ok(_) = transport.evaluate(patient, request())

  // The key and the bound are the client's and the feature's.
  assert process.receive(seen, 0) == Ok(#(Ok("Bearer sekret"), 9000))

  // The meter and the clock are the original's: the use is counted there, with
  // the scripted time.
  let assert Some(totals) = transport.totals(base, 1000)
  assert totals.requests == 1
  assert totals.elapsed_ms == 40
}

pub fn a_bound_outside_the_jev_table_is_moved_into_its_range_test() {
  let seen = process.new_subject()
  let fetch = fn(_sent, _limit, timeout) {
    process.send(seen, timeout)
    Ok(network.Response(200, clear_body))
  }
  let assert Ok(_) =
    transport.evaluate(transport.bounded(client(fetch), 1), request())
  assert process.receive(seen, 0) == Ok(jev_settings.min_timeout_ms)
  let assert Ok(_) =
    transport.evaluate(transport.bounded(client(fetch), 999_999), request())
  assert process.receive(seen, 0) == Ok(jev_settings.max_timeout_ms)
}
