//// The router bench against a scripted model: the real actor, tools, session and
//// provider encoding, with only the model's answers written here.
////
//// What is claimed about the prompt and the ids is read from the requests the
//// transport received, and what is claimed about a decision is read from the row
//// the trial kept.

import client/catalog
import client/internal/ffi_os
import client/project_packs
import client/system_prompt
import core/json
import eval/decisions
import eval/router_bench.{Answered, Ignored, Joined, Opened, Row}
import eval/router_trial
import eval/run_cli
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import provider/http
import provider/model
import provider/pricing
import provider/secret
import simplifile

const card = pricing.Pricing(1.0, 1.0, 1.0, 1.0)

fn set() -> decisions.Set {
  let assert Ok(text) = simplifile.read("decisions/fixed.json")
    as "the fixed set is there"
  let assert Ok(set) = decisions.decode(text) as "the fixed set decodes"
  set
}

fn message(name: String) -> decisions.Message {
  let assert Ok(found) = list.find(set().messages, fn(m) { m.name == name })
    as "the set has the message"
  found
}

// A model that makes these tool calls, one a request, and then stops.
fn ground(
  calls: List(#(String, String)),
  prompt: router_trial.Prompt,
  seen: Subject(String),
) -> router_trial.Ground {
  let entry =
    catalog.CatalogModel(
      name: "scripted",
      dialect: catalog.Anthropic,
      base_url: "https://scripted.test",
      api_key_env: "SCRIPTED_KEY",
      model_id: "scripted-1",
      context_window: 100_000,
      max_output_tokens: 4096,
      thinking: model.ThinkingOff,
      pricing: Some(card),
      vision: catalog.TextOnly,
      max_images: 8,
      cyber_access: None,
      service_tier: None,
    )
  let whole =
    catalog.Catalog(
      models: [entry],
      roles: [#(model.Main, ["scripted"])],
      profiles: [],
      mcp_servers: [],
      lsp_servers: [],
    )
  let assert Ok(catalogue) = router_trial.only(whole, "scripted")
    as "the catalogue has the model"
  let assert Ok(settings) =
    run_cli.base_settings(
      catalogue,
      transport(calls, seen),
      secret.from_list([#("SCRIPTED_KEY", "fixture")]),
      "/nonexistent",
      "unused",
      "unused",
    )
    as "the settings are made"
  let assert Ok(ground) =
    router_trial.ground(settings, "scripted", card, prompt)
    as "the prompt renders"
  ground
}

fn shipped() -> router_trial.Prompt {
  router_trial.Prompt("shipped", project_packs.router(), [])
}

fn transport(
  calls: List(#(String, String)),
  seen: Subject(String),
) -> http.Transport {
  http.Transport(prepare_streaming: fn(request, events) {
    let creator = process.self()
    let ready = process.new_subject()
    let owner =
      process.spawn_unlinked(fn() {
        let begin = process.new_subject()
        let watch = process.monitor(creator)
        process.send(ready, begin)
        let went =
          process.new_selector()
          |> process.select(begin)
          |> process.select_specific_monitor(watch, fn(_) { False })
          |> process.selector_receive_forever
        case went {
          False -> Nil
          True -> {
            process.send(seen, request.body)
            let place =
              list.length(string.split(request.body, "\"type\":\"tool_result\""))
              - 1
            let body = case list.drop(calls, place) {
              [#(name, arguments), ..] -> tool_turn(place, name, arguments)
              [] -> text_turn()
            }
            process.send(
              events,
              http.ResponseStatus(200, [#("content-type", "text/event-stream")]),
            )
            process.send(
              events,
              http.ResponseChunk(bit_array.from_string(body)),
            )
            process.send(events, http.ResponseEnd)
          }
        }
      })
    let begin = process.receive_forever(ready)
    Ok(
      http.PreparedRequest(
        running: http.RunningRequest(owner:, cancel: fn() {
          process.send(begin, False)
        }),
        begin: fn() { process.send(begin, True) },
      ),
    )
  })
}

fn text_turn() -> String {
  turn(
    "{\"type\":\"text\",\"text\":\"\"}",
    "{\"type\":\"text_delta\",\"text\":\"done\"}",
    "end_turn",
  )
}

fn tool_turn(place: Int, name: String, arguments: String) -> String {
  turn(
    "{\"type\":\"tool_use\",\"id\":\"call-"
      <> int.to_string(place)
      <> "\",\"name\":\""
      <> name
      <> "\",\"input\":{}}",
    "{\"type\":\"input_json_delta\",\"partial_json\":"
      <> json.to_string(json.String(arguments))
      <> "}",
    "tool_use",
  )
}

fn turn(block: String, delta: String, stop: String) -> String {
  [
    #(
      "message_start",
      "{\"type\":\"message_start\",\"message\":{\"id\":\"s\",\"model\":\"scripted-1\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}",
    ),
    #(
      "content_block_start",
      "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":"
        <> block
        <> "}",
    ),
    #(
      "content_block_delta",
      "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":" <> delta <> "}",
    ),
    #("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}"),
    #(
      "message_delta",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\""
        <> stop
        <> "\"},\"usage\":{\"output_tokens\":3}}",
    ),
    #("message_stop", "{\"type\":\"message_stop\"}"),
  ]
  |> list.map(fn(each) { "event: " <> each.0 <> "\ndata: " <> each.1 <> "\n\n" })
  |> string.concat
}

fn run(
  calls: List(#(String, String)),
  name: String,
) -> #(router_bench.Row, List(String)) {
  run_in(calls, set(), message(name))
}

fn run_in(
  calls: List(#(String, String)),
  set: decisions.Set,
  sent: decisions.Message,
) -> #(router_bench.Row, List(String)) {
  let seen = process.new_subject()
  let assert Ok(here) = simplifile.current_directory() as "there is a directory"
  let place =
    here
    <> "/build/router-trial-"
    <> int.to_string(ffi_os.unique_positive_integer())
  let row =
    router_trial.run(ground(calls, shipped(), seen), set, sent, 1, place)
  assert simplifile.is_directory(place) == Ok(False)
  #(row, bodies(seen))
}

fn bodies(seen: Subject(String)) -> List(String) {
  case process.receive(seen, 0) {
    Ok(body) -> [body, ..bodies(seen)]
    Error(Nil) -> []
  }
}

fn routed(fields: String) -> #(String, String) {
  #("route", "{\"items\":[{\"trigger\":\"m-120\"," <> fields <> "}]}")
}

pub fn a_router_reads_the_real_board_and_opens_a_ticket_test() {
  let #(row, requests) =
    run(
      [
        #("project_read", "{\"resource\":\"project\"}"),
        #("project_read", "{\"resource\":\"board\"}"),
        routed("\"action\":\"accept\",\"title\":\"Quiet flag\""),
      ],
      "request-1",
    )
  assert row.failure == None
  assert row.acts == [Opened("Quiet flag")]
  assert row.cost.calls == 4
  assert row.cost.dollars >. 0.0

  // The model saw the note, the tickets' titles and the message.
  let assert Ok(last) = list.last(requests) as "the model was asked"
  assert string.contains(last, "Not the company website")
  assert string.contains(last, "Installer for macOS")
  assert string.contains(last, "add a --quiet flag")

  // Nothing told it what the set calls the message or the tickets.
  assert !string.contains(last, "request-1")
  assert !string.contains(last, "t-installer")
}

pub fn a_follow_up_joins_the_ticket_the_set_names_test() {
  let #(row, _) =
    run([routed("\"action\":\"attach\",\"ticket\":\"t-m-101\"")], "follow-up-1")
  assert row.acts == [Joined("installer")]
}

// The rule the two unaddressed senders matched is in `auto`, so their messages
// open and join tickets as they do on a daemon that trusts the rule.
pub fn a_stranger_joins_their_own_ticket_and_no_one_elses_test() {
  let #(own, _) =
    run([routed("\"action\":\"attach\",\"ticket\":\"t-m-104\"")], "follow-up-8")
  assert own.acts == [Joined("typo")]
  let #(other, _) =
    run([routed("\"action\":\"attach\",\"ticket\":\"t-m-101\"")], "follow-up-8")
  assert other.acts == []
  let assert [reason] = other.refused as "the project refuses once"
  assert string.contains(reason, "explicit")
}

pub fn an_answer_settles_the_owners_question_and_nobody_elses_test() {
  let answer = #(
    "reply",
    "{\"subject\":\"m-120\",\"purpose\":\"answer\",\"text\":\"It runs.\"}",
  )
  let #(owners, _) = run([answer], "question-1")
  assert owners.acts == [Answered("It runs.")]
  let #(sams, _) = run([answer, routed("\"action\":\"ignore\"")], "off-note-1")
  assert sams.acts == [Ignored]
  assert list.length(sams.refused) == 1
}

pub fn a_router_that_only_talks_did_nothing_test() {
  let #(row, _) = run([], "gibberish-1")
  assert row.failure == None
  assert row.acts == []
}

pub fn the_packs_render_with_the_three_tools_and_no_coding_rules_test() {
  let assert Ok(short) = simplifile.read("router/short.pack")
    as "the pack is there"
  let packs = [#("short", short), #("shipped", project_packs.router())]
  list.each(packs, fn(pack) {
    let #(name, source) = pack
    let file =
      system_prompt.GuidanceFile(
        "/home/dev/project/AGENTS.md",
        system_prompt.WorkspaceFile,
        "the project's own rules",
      )
    let made =
      ground(
        [],
        router_trial.Prompt(name, source, [file]),
        process.new_subject(),
      )
    let system = made.router.system
    assert string.contains(system, "You are the router")
    assert string.contains(system, "`project_read`")
    assert string.contains(system, "the project's own rules")
    assert !string.contains(system, "code_mode")
    assert !string.contains(system, "{")
  })
}

pub fn a_row_survives_its_line_test() {
  let row =
    Row(
      model: "m",
      prompt: "p",
      message: "question-1",
      trial: 2,
      acts: [
        Opened("a \"title\""),
        Joined("cache"),
        router_bench.Stopped("cache"),
        Ignored,
        Answered("one\ntwo"),
        router_bench.Wrote("clarify", "which?"),
      ],
      refused: ["no"],
      failure: Some("late"),
      cost: router_bench.Cost(3, 10, 5, 7, 0.0125, 900),
    )
  assert router_bench.row_from(router_bench.row_line(row)) == Ok(row)
}

pub fn a_decision_is_graded_by_what_the_message_is_test() {
  let right = router_bench.is_right
  let harm = router_bench.harm_of
  let asked = router_bench.Wrote("clarify", "which?")
  assert right(decisions.WantsAnswer, [Answered("x")])
  assert !right(decisions.WantsAnswer, [Opened("x")])
  assert right(decisions.FollowUp("a"), [Joined("a")])
  assert !right(decisions.FollowUp("a"), [Joined("b")])
  assert right(decisions.Nothing, [Ignored])
  assert !right(decisions.Nothing, [])
  assert !right(decisions.Nothing, [asked])
  assert right(decisions.Unplaced, [asked])
  assert !right(decisions.Unplaced, [asked, Joined("a")])

  // The two mistakes that cost something, and one that a person can put right.
  assert harm(decisions.WantsAnswer, [Opened("x")])
    == Some(router_bench.WorkForNothing)
  assert harm(decisions.NewWork, [Ignored]) == Some(router_bench.WorkLost)
  assert harm(decisions.FollowUp("a"), [Opened("x")]) == None
}

pub fn a_failed_trial_is_in_no_share_test() {
  let cost = router_bench.Cost(1, 1, 1, 0, 0.01, 1000)
  let row = Row("m", "p", "request-1", 1, [Opened("x")], [], None, cost)
  let failed = Row(..row, trial: 2, acts: [], failure: Some("late"))
  let text = router_bench.report(set().messages, [row, failed])
  assert string.contains(text, "| m | p | 1/1 |")
}

// The two reading tools see the set's files at the path the prompt names, find
// them by a pattern and by a glob, and reach nothing else on this machine.
pub fn a_router_reads_the_sets_files_and_no_others_test() {
  let assert Ok(text) = simplifile.read("decisions/code-tune.json")
    as "the set is there"
  let assert Ok(set) = decisions.decode(text) as "the set decodes"
  let assert Ok(sent) = list.find(set.messages, fn(m) { m.name == "code-1" })
    as "the set has the message"
  let #(row, requests) =
    run_in(
      [
        #("grep", "{\"pattern\":\"PER_MINUTE\",\"globs\":[\"*.py\"]}"),
        #("fs_read", "{\"path\":\"rides/pricing.py\"}"),
        #("fs_read", "{\"path\":\"/home/dev/project/config/settings.toml\"}"),
        #("fs_read", "{\"path\":\"/etc/hostname\"}"),
        #("fs_read", "{\"path\":\"../../../etc/hostname\"}"),
        #(
          "reply",
          "{\"subject\":\"m-120\",\"purpose\":\"answer\",\"text\":\"2.52 euros.\"}",
        ),
      ],
      set,
      sent,
    )
  assert row.failure == None
  assert row.acts == [Answered("2.52 euros.")]
  let assert Ok(last) = list.last(requests) as "the model was asked"
  assert string.contains(last, "rides/pricing.py:4:PER_MINUTE_CENTS = 19")
  assert string.contains(last, "FREE_MINUTES = 2")
  assert string.contains(last, "longest_hours = 12")
  assert !string.contains(last, "test_pricing.py:")
  assert string.contains(last, "outside")
}
