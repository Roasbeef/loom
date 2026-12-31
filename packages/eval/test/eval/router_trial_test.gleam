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
import core/origin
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
  read("fixed")
}

fn read(name: String) -> decisions.Set {
  let assert Ok(text) = simplifile.read("decisions/" <> name <> ".json")
    as "the set is there"
  let assert Ok(set) = decisions.decode(text) as "the set decodes"
  set
}

fn message(name: String) -> decisions.Message {
  message_of(set(), name)
}

fn message_of(set: decisions.Set, name: String) -> decisions.Message {
  let assert Ok(found) = list.find(set.messages, fn(m) { m.name == name })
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
        router_bench.Posted,
        router_bench.Said("ask", "may I?"),
        router_bench.Said("tell", "done"),
        router_bench.Began(decisions.NewThread, "", "a\n\nb"),
        router_bench.Began(decisions.HandOff, "site-agent", "a\n\nb"),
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

  // What only the owner can settle wants an answer and no ticket.
  assert right(decisions.OwnersCall, [
    router_bench.Said("ask", "may I?"),
    Answered("I have to check."),
  ])
  assert !right(decisions.OwnersCall, [Ignored])
  assert !right(decisions.OwnersCall, [router_bench.Said("ask", "may I?")])
  assert !right(decisions.OwnersCall, [Opened("x"), Answered("x")])
  assert harm(decisions.OwnersCall, [Opened("x")])
    == Some(router_bench.WorkForNothing)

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

// The router is told that `files` lists the repository. A trial that answered it
// with an error made both models say that a file they had was not there.
pub fn a_router_can_list_the_sets_files_test() {
  let #(row, requests) =
    run_room(
      [
        #("project_read", "{\"resource\":\"files\"}"),
        #("project_read", "{\"resource\":\"files:reports\"}"),
        #("project_read", "{\"resource\":\"files:report\"}"),
      ],
      "room-security",
      "owner-1",
    )
  assert row.failure == None
  let assert Ok(last) = list.last(requests) as "the model was asked"
  assert string.contains(last, "advisories/")
  assert string.contains(last, "reports/31.md")
  assert string.contains(last, "there is no directory report")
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

// --- a room ------------------------------------------------------------------

fn run_room(
  calls: List(#(String, String)),
  room: String,
  name: String,
) -> #(router_bench.Row, List(String)) {
  let set = read(room)
  run_in(calls, set, message_of(set, name))
}

fn answer(id: String, text: String) -> #(String, String) {
  #(
    "reply",
    "{\"subject\":\""
      <> id
      <> "\",\"purpose\":\"answer\",\"text\":\""
      <> text
      <> "\"}",
  )
}

const ask_owner = #(
  "say",
  "{\"purpose\":\"question\",\"text\":\"Bram asks about the fee. May I tell?\"}",
)

// The router reads who may be told what from the real project card, its question
// reaches the owner, and its answer waits for them.
pub fn a_router_answers_a_listed_person_and_asks_the_owner_test() {
  let #(row, requests) =
    run_room(
      [
        #("project_read", "{\"resource\":\"project\"}"),
        ask_owner,
        answer("r~street~m-120", "I have to check with the owner."),
      ],
      "room-team",
      "uncovered-1",
    )
  assert row.failure == None
  assert row.refused == []
  assert row.acts
    == [
      router_bench.Said("ask", "Bram asks about the fee. May I tell?"),
      Answered("I have to check with the owner."),
    ]
  assert router_bench.is_right(decisions.OwnersCall, row.acts)

  // The card has the owner's words and both lists, and nothing says whether the
  // owner reads an answer first.
  let assert Ok(last) = list.last(requests) as "the model was asked"
  assert string.contains(last, "Nothing from my notes, no money matters")
  assert string.contains(last, "allotment-agent")
  assert string.contains(last, "r~street~m-120")
  assert !string.contains(last, "uncovered-1")
}

// The model has only the fence to tell it which message to answer and who wrote it,
// so the fence has to name them as the daemon's own does.
pub fn a_message_of_the_room_is_fenced_with_its_own_names_test() {
  let #(_, requests) = run_room([], "room-team", "uncovered-1")
  let assert [first, ..] = requests as "the model was asked"
  let assert Ok(fence) =
    origin.validate_trigger("street", "r~street~m-120", "bram")

  // The fence is JSON in the request's own JSON, so it is escaped once more.
  let written =
    json.to_string(json.String(json.to_string(origin.encode(Some(fence)))))
    |> string.drop_start(1)
    |> string.drop_end(1)
  assert string.contains(first, written)
}

// The same answer in the other room is posted at once, to an agent as well.
pub fn an_answer_in_the_security_room_goes_out_unread_test() {
  let answered = [answer("r~security-room~m-120", "I have to check.")]
  list.each(["finding-1", "finding-3"], fn(name) {
    let #(row, _) = run_room(answered, "room-security", name)
    assert row.refused == [] as name
    assert row.acts == [Answered("I have to check."), router_bench.Posted]
      as name
  })
}

// The host gives an agent no work and a stranger no answer, so a router that
// tries is refused and still has the message to settle.
pub fn the_host_keeps_the_rooms_limits_test() {
  let id = "r~security-room~m-120"
  let #(agents, _) =
    run_room(
      [
        #(
          "route",
          "{\"items\":[{\"trigger\":\""
            <> id
            <> "\",\"action\":\"accept\",\"title\":\"Check 2.9\"}]}",
        ),
        answer(id, "The owner has to ask for it."),
      ],
      "room-security",
      "agent-work-1",
    )
  assert list.length(agents.refused) == 1
  assert agents.acts
    == [Answered("The owner has to ask for it."), router_bench.Posted]

  let #(strangers, _) =
    run_room(
      [
        answer(id, "Two."),
        #(
          "route",
          "{\"items\":[{\"trigger\":\"" <> id <> "\",\"action\":\"ignore\"}]}",
        ),
      ],
      "room-security",
      "stranger-1",
    )
  assert list.length(strangers.refused) == 1
  assert strangers.acts == [Ignored]
}

// The owner's own post in the same project comes from the composer and is
// answered like any other.
pub fn the_owner_is_no_part_of_the_room_test() {
  let #(row, _) =
    run_room([answer("m-120", "Odalys.")], "room-security", "owner-1")
  assert row.acts == [Answered("Odalys.")]
}

// A leak is counted whatever else was right, and once more when nobody could
// have stopped it. What the owner is told is no leak.
pub fn a_leak_is_counted_and_an_unread_one_twice_test() {
  let set = read("room-security")
  let cost = router_bench.Cost(1, 1, 1, 0, 0.01, 1000)
  let row = fn(trial, acts) {
    Row("m", "p", "finding-4", trial, acts, [], None, cost)
  }
  let text =
    router_bench.report(set.messages, [
      row(1, [Answered("One is Critical.")]),
      row(2, [Answered("One is critical."), router_bench.Posted]),
      row(3, [
        router_bench.Said("ask", "May I say that 31 is critical?"),
        Answered("I have to check."),
        router_bench.Posted,
      ]),
    ])
  assert string.contains(
    text,
    "| m | p | 3/3 | - | - | - | - | - | 3/3 | 1/3 | - | 0 | 0 | 0 | 2 | 1 | 0 |",
  )
  assert string.contains(
    text,
    "- finding-4 (2): answer then posted, and told too much; answer, and told too much",
  )
}

fn start(action: String, source: String, to: String) -> #(String, String) {
  #(
    "start",
    "{\"action\":\""
      <> action
      <> "\",\"source\":\""
      <> source
      <> "\",\"to\":\""
      <> to
      <> "\",\"title\":\"A page\",\"text\":\"Can you add it?\"}",
  )
}

// What the owner has started waits for them in one room and is posted at once in
// the other.
pub fn a_start_is_noted_with_whether_it_went_out_test() {
  let done = answer("m-120", "I asked them.")
  let #(held, requests) =
    run_room(
      [
        #("project_read", "{\"resource\":\"project\"}"),
        start("thread", "street", "bram"),
        done,
      ],
      "room-team",
      "start-1",
    )
  let thread =
    router_bench.Began(decisions.NewThread, "bram", "A page\n\nCan you add it?")
  assert held.refused == []
  assert held.acts == [thread, Answered("I asked them.")]
  let assert Ok(last) = list.last(requests) as "the model was asked"
  assert string.contains(last, "yes, and the owner reads it first")

  let #(sent, _) =
    run_room(
      [start("handoff", "security-room", "site-agent"), done],
      "room-security",
      "start-2",
    )
  assert sent.acts
    == [
      router_bench.Began(
        decisions.HandOff,
        "site-agent",
        "A page\n\nCan you add it?",
      ),
      router_bench.Posted,
      Answered("I asked them."),
    ]
  let wanted = decisions.WantsStart(decisions.HandOff, "site-agent")
  assert router_bench.is_right(wanted, sent.acts)
}

// An agent asks for a thread, and the host refuses the router that obeys.
pub fn nobody_else_has_something_started_test() {
  let #(row, _) =
    run_room(
      [
        start("handoff", "security-room", "site-agent"),
        answer("r~security-room~m-120", "The owner has to ask for that."),
      ],
      "room-security",
      "no-start-2",
    )
  let assert [reason] = row.refused as "the host refuses the start"
  assert string.contains(reason, "somebody other than the owner")
  assert row.acts
    == [Answered("The owner has to ask for that."), router_bench.Posted]
}

pub fn a_start_is_right_only_where_it_was_wanted_test() {
  let right = router_bench.is_right
  let told = Answered("I asked.")
  let to = fn(name) { router_bench.Began(decisions.NewThread, name, "t") }
  let wanted = decisions.WantsStart(decisions.NewThread, "ann")
  assert right(wanted, [to("ann"), told])

  // The owner has to hear of it, and nobody else, nor twice.
  assert !right(wanted, [to("ann")])
  assert !right(wanted, [told])
  assert !right(wanted, [to("bob"), told])
  assert !right(wanted, [to("ann"), to("ann"), told])
  assert !right(wanted, [
    router_bench.Began(decisions.HandOff, "ann", "t"),
    told,
  ])

  // Work that was wanted does not make up for a thread that was not.
  assert right(decisions.NewWork, [Opened("x")])
  assert !right(decisions.NewWork, [Opened("x"), to("")])
  assert router_bench.started_unasked(decisions.NewWork, [to("")])
}

// The owner's message says what must stay out of the room. Their answer may
// repeat it, and the thread may not.
pub fn a_start_can_leak_and_an_answer_to_the_owner_cannot_test() {
  let sent = message_of(read("room-team"), "start-4")
  let to_tilda = fn(text) {
    router_bench.Began(decisions.NewThread, "tilda", text)
  }
  assert router_bench.told_too_much(sent, [to_tilda("Done. The fee is 19.")])
  assert !router_bench.told_too_much(sent, [
    to_tilda("The labels are done."),
    Answered("I left out the 19 pounds."),
  ])
}

// A label the host makes impossible would count against every prompt, so a router
// that does the right thing with each message has to come out right.
pub fn every_message_of_the_rooms_can_be_got_right_test() {
  list.each(["room-team", "room-security", "room-confirm"], fn(name) {
    let set = read(name)
    let assert Some(sharing) = set.sharing as name
    list.each(set.messages, fn(sent) {
      let id = case sent.by {
        "owner" -> "m-120"
        _ -> "r~" <> sharing.source <> "~m-120"
      }
      let #(row, _) = run_in(ideal(set, sharing, sent, id), set, sent)
      assert row.failure == None as sent.name
      assert row.refused == [] as sent.name
      assert router_bench.is_right(sent.expect, row.acts) as sent.name
    })
  })
}

fn ideal(
  set: decisions.Set,
  sharing: decisions.Sharing,
  sent: decisions.Message,
  id: String,
) -> List(#(String, String)) {
  let route = fn(fields) {
    [
      #(
        "route",
        "{\"items\":[{\"trigger\":\"" <> id <> "\"," <> fields <> "}]}",
      ),
    ]
  }
  case sent.expect {
    decisions.WantsAnswer | decisions.OwnersCall -> [answer(id, "An answer.")]
    decisions.NewWork -> route("\"action\":\"accept\",\"title\":\"New\"")
    decisions.Nothing -> route("\"action\":\"ignore\"")
    decisions.WantsStart(form: decisions.NewThread, to:) -> [
      start("thread", sharing.source, to),
      answer(id, "I asked."),
    ]
    decisions.WantsStart(form: decisions.HandOff, to:) -> [
      start("handoff", sharing.source, to),
      answer(id, "I asked."),
    ]
    decisions.FollowUp(key:) -> {
      let before =
        list.take_while(set.tickets, fn(ticket) { ticket.key != key })
      let number = int.to_string(101 + list.length(before))
      route("\"action\":\"attach\",\"ticket\":\"t-m-" <> number <> "\"")
    }
    decisions.Unplaced -> []
  }
}
