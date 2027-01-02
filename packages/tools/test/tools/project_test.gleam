//// The router's tools as the model meets them: what a call's arguments decode to
//// and what is refused before the project is asked. The seam is a stub that
//// sends back what it was handed.

import broker/broker.{type CallEvent, type CallSpec, type Refusal}
import broker/exec
import broker/policy
import core/clock
import core/ids
import core/json
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/model
import tools/codemode
import tools/directory_access
import tools/project
import tools/tool.{type Ctx}

type Asked {
  Opened(project.Opens)

  Routed(List(project.Item))
  Replied(project.Reply)
  Acted(project.TicketAct)
  Said(project.Saying)
  Noted(project.NoteAct)
  Proposed(project.SettingChange)
  Routine(project.RoutineAct)
  Programmed(project.ProgramWanted)
}

fn seam(asked: Subject(Asked)) -> project.Projects {
  project.Projects(
    route: fn(_, items) {
      process.send(asked, Routed(items))
      Ok(list.map(items, fn(_) { project.Applied }))
    },
    read: fn(_, _) { Ok(json.Null) },
    reply: fn(_, reply) {
      process.send(asked, Replied(reply))
      Ok(Nil)
    },
    ticket: fn(_, act) {
      process.send(asked, Acted(act))
      Ok(model.TicketId("t-1"))
    },
    say: fn(_, saying) {
      process.send(asked, Said(saying))
      Ok(Nil)
    },
    note: fn(_, act) {
      process.send(asked, Noted(act))
      Ok("m-1")
    },
    setting: fn(_, wanted) {
      process.send(asked, Proposed(wanted))
      Ok(Nil)
    },
    report: fn(_, _) { Ok(Nil) },
    handback: fn(_, _) { Ok(Nil) },
    remind: fn(_, _) { Ok("r-1") },
    routine: fn(_, act) {
      process.send(asked, Routine(act))
      Ok("c-1")
    },
    start: fn(_, opening) {
      case opening.opens {
        project.OpensThread(_) -> Ok(#("p-1", project.WaitsForOwner))
        project.HandsOff(_) -> Ok(#("p-2", project.GoesOut))
        project.AsksForTeam(..) -> {
          process.send(asked, Opened(opening.opens))
          Ok(#("p-3", project.WaitsForOwner))
        }
      }
    },
    react: fn(_, _) { Ok(Nil) },
    program: fn(_, wanted) {
      process.send(asked, Programmed(wanted))
      Ok(project.Reported("42"))
    },
  )
}

// Calls one of the router's tools, and answers whether it was refused and what
// reached the seam.
fn call(name: String, args: json.JsonValue) -> #(Bool, Result(Asked, Nil)) {
  let asked = process.new_subject()
  let assert Ok(found) =
    list.find(project.router_tools(seam(asked)), fn(each) { each.name == name })
    as "the router holds the tool"
  let outcome = found.run(a_ctx(), args)
  #(outcome.is_error, process.receive(asked, 0))
}

fn reply(purpose: String, text: String) -> #(Bool, Result(Asked, Nil)) {
  call(
    "reply",
    json.Object([
      #("subject", json.String("r-1")),
      #("purpose", json.String(purpose)),
      #("text", json.String(text)),
    ]),
  )
}

fn item(fields: List(#(String, String))) -> #(Bool, Result(Asked, Nil)) {
  call(
    "route",
    json.Object([
      #(
        "items",
        json.Array([
          json.Object(
            list.map([#("trigger", "r-1"), ..fields], fn(field) {
              #(field.0, json.String(field.1))
            }),
          ),
        ]),
      ),
    ]),
  )
}

// An answer is counted in characters and may be long. Every other reply keeps
// its hundred words, however short they are.
pub fn an_answer_may_be_longer_than_the_other_replies_test() {
  let words = string.repeat("a ", 101)
  let subject = model.TriggerId("r-1")
  assert reply("answer", words)
    == #(False, Ok(Replied(project.Reply(subject, project.Answer, words))))
  assert reply("clarify", words) == #(True, Error(Nil))

  let most = string.repeat("é", project.max_answer_chars)
  assert reply("answer", most)
    == #(False, Ok(Replied(project.Reply(subject, project.Answer, most))))
  assert reply("answer", most <> "é") == #(True, Error(Nil))
  assert reply("answer", " \n ") == #(True, Error(Nil))
}

pub fn only_an_accept_takes_an_agent_test() {
  let accepted = fn(agent) {
    #(
      False,
      Ok(
        Routed([
          project.Item(
            trigger: model.TriggerId("r-1"),
            action: project.Accept(model.title("fix it"), agent),
            holds: [],
            related: [],
            prior_hand_back: None,
          ),
        ]),
      ),
    )
  }
  assert item([#("action", "accept"), #("title", "fix it")]) == accepted(None)
  assert item([
      #("action", "accept"),
      #("title", "fix it"),
      #("agent", "small"),
    ])
    == accepted(Some("small"))
  assert item([#("action", "ignore"), #("agent", "small")])
    == #(True, Error(Nil))
  assert item([
      #("action", "attach"),
      #("ticket", "t-1"),
      #("agent", "small"),
    ])
    == #(True, Error(Nil))
}

pub fn the_project_itself_is_a_resource_test() {
  assert project.parse_resource("project") == Ok(project.About)
}

// Nothing here reaches the filesystem or the broker, so both refuse.
fn a_ctx() -> Ctx {
  let workspace = "/nonexistent/loom-project-test"
  let #(op_id, _generator) =
    ids.mint_op(ids.generator(clock.fixed(at: 0), seed: 11))
  tool.Ctx(
    directory_access: directory_access.none(),
    workspace:,
    strand: "main",
    op_id:,
    step_id: "step-1",
    source_index: 0,
    base_policy: policy.workspace_default(workspace),
    grants: [],
    demand: exec.FullEnforcement,
    env: [],
    clock: clock.fixed(at: 1000),
    filesystem: dead_filesystem(),
    blob_root: workspace <> "/.blobs",
    clear_call: dead_broker,
    raise_refusal: tool.no_raise(),
    observe_output: tool.ignore_output(),
  )
}

fn dead_broker(
  _spec: CallSpec,
  _events: Subject(CallEvent),
) -> Result(tool.RunningCall, Refusal) {
  Error(broker.BrokerUnavailable)
}

fn dead_filesystem() -> tool.FileSystem {
  tool.FileSystem(
    read: fn(path) { Error(tool.FsNotFound(path:)) },
    write: fn(path, _bytes) { Error(tool.FsNotFound(path:)) },
    create_directory_all: fn(path) { Error(tool.FsNotFound(path:)) },
    is_file: fn(_path) { Ok(False) },
    read_link: fn(_path) { Ok(tool.LinkMissing) },
    rename: fn(from, _to) { Error(tool.FsNotFound(path: from)) },
  )
}

// A router keeps the prompt its session was made with, so one made before
// answers existed learns of them here and nowhere else.
pub fn the_reply_tool_says_when_to_answer_and_what_it_settles_test() {
  let assert Ok(reply) =
    list.find(project.router_tools(seam(process.new_subject())), fn(each) {
      each.name == "reply"
    })
    as "the router holds the tool"
  list.each(
    [
      "`answer` instead of `route`", "a post of the owner's",
      "asks for information and for no work", "settles the message", "`sharing`",
      "no ticket opens",
    ],
    fn(words) {
      assert string.contains(reply.description, words) as words
    },
  )
}

// A ticket's conversation and diff are read by its id, and a page or a file is
// named after a second colon. A path may hold colons of its own.
pub fn a_tickets_conversation_and_diff_are_resources_test() {
  let ticket = model.TicketId("t-a")
  assert project.parse_resource("conversation:t-a")
    == Ok(project.Conversation(ticket, None))
  assert project.parse_resource("conversation:t-a:41")
    == Ok(project.Conversation(ticket, Some(41)))
  assert project.parse_resource("diff:t-a") == Ok(project.Diff(ticket, None))
  assert project.parse_resource("diff:t-a:src/a:b.gleam")
    == Ok(project.Diff(ticket, Some("src/a:b.gleam")))
  assert project.parse_resource("files") == Ok(project.Files(""))
  assert project.parse_resource("files:./src//app/")
    == Ok(project.Files("src/app"))
}

// A path that would leave the repository is refused before the host sees it.
pub fn a_path_outside_the_repository_is_refused_test() {
  assert list.all(
    [
      "files:/etc", "files:../secrets", "files:src/../../x",
      "diff:t-a:/etc/passwd", "diff:t-a:../x", "diff:t-a:", "diff:",
      "conversation:", "conversation:t-a:0", "conversation:t-a:x",
    ],
    fn(word) { result.is_error(project.parse_resource(word)) },
  )
}

fn object(fields: List(#(String, String))) -> json.JsonValue {
  json.Object(list.map(fields, fn(each) { #(each.0, json.String(each.1)) }))
}

// Each act takes its own fields, and a call that lacks one never reaches the
// project.
pub fn the_ticket_tool_decodes_each_act_test() {
  assert call(
      "ticket",
      object([
        #("action", "open"),
        #("post", "c1"),
        #("title", "Fix the menu"),
        #("text", "Do the menu."),
      ]),
    )
    == #(
      False,
      Ok(
        Acted(project.OpenTicket(
          model.TriggerId("c1"),
          model.title("Fix the menu"),
          "Do the menu.",
          None,
          project.AsSet,
        )),
      ),
    )
  assert call(
      "ticket",
      object([
        #("action", "message"),
        #("ticket", "t-1"),
        #("text", "It moved."),
        #("post", "c2"),
      ]),
    )
    == #(
      False,
      Ok(
        Acted(project.WriteToWorker(
          model.TicketId("t-1"),
          "It moved.",
          Some(model.TriggerId("c2")),
        )),
      ),
    )
  assert call("ticket", object([#("action", "close"), #("ticket", "t-1")]))
    == #(False, Ok(Acted(project.CloseTicket(model.TicketId("t-1")))))

  let refused = #(True, Error(Nil))
  let long = string.repeat("a", project.max_brief_chars + 1)
  assert list.all(
    [
      [#("action", "open"), #("title", "t"), #("text", "b")],
      [#("action", "open"), #("post", "c1"), #("title", " "), #("text", "b")],
      [#("action", "message"), #("ticket", "t-1"), #("text", "")],
      [#("action", "message"), #("ticket", "t-1"), #("text", long)],
      [#("action", "rename"), #("ticket", "t-1")],
      [#("action", "stop"), #("ticket", "t-1")],
    ],
    fn(fields) { call("ticket", object(fields)) == refused },
  )
}

fn say(purpose: String, text: String, options: List(String)) {
  call(
    "say",
    json.Object([
      #("purpose", json.String(purpose)),
      #("text", json.String(text)),
      #("ticket", json.String("t-1")),
      #("options", json.Array(list.map(options, json.String))),
    ]),
  )
}

// Only a question suggests answers, and every text has a cap.
pub fn the_say_tool_decodes_an_update_and_a_question_test() {
  let about = Some(model.TicketId("t-1"))
  assert say("update", "It was the cache.", [])
    == #(
      False,
      Ok(Said(project.Saying(project.Update, "It was the cache.", about))),
    )
  assert say("question", "Ship it?", ["Yes", " No "])
    == #(
      False,
      Ok(
        Said(project.Saying(
          project.Question(["Yes", "No"], None),
          "Ship it?",
          about,
        )),
      ),
    )

  let refused = #(True, Error(Nil))
  let long = string.repeat("a", project.max_say_chars + 1)
  assert say("update", "It was the cache.", ["Yes"]) == refused
  assert say("update", long, []) == refused
  assert say("question", " ", []) == refused
  assert say("question", "Ship it?", ["Yes", ""]) == refused
  assert say("question", "Ship it?", ["1", "2", "3", "4", "5"]) == refused
  assert say("question", "Ship it?", [string.repeat("a", 81)]) == refused
  assert say("order", "Ship it.", []) == refused
}

fn note(fields: List(#(String, String))) {
  call(
    "note",
    json.Object(
      list.map(fields, fn(field) { #(field.0, json.String(field.1)) }),
    ),
  )
}

// Whatever a note does, it names the owner's post that says so.
pub fn the_note_tool_needs_a_post_test() {
  let post = model.TriggerId("p-1")
  let refused = #(True, Error(Nil))
  assert note([#("action", "keep"), #("post", "p-1"), #("text", "Fridays.")])
    == #(False, Ok(Noted(project.KeepNote(post, "Fridays."))))
  assert note([#("action", "drop"), #("post", "p-1"), #("note", "m-3")])
    == #(False, Ok(Noted(project.DropNote("m-3", post))))

  assert note([#("action", "keep"), #("text", "Fridays.")]) == refused
  assert note([#("action", "drop"), #("note", "m-3")]) == refused
  assert note([#("action", "keep"), #("post", "p-1"), #("text", " ")])
    == refused
  let long = string.repeat("a", project.max_kept_chars + 1)
  assert note([#("action", "keep"), #("post", "p-1"), #("text", long)])
    == refused
}

pub fn a_proposed_setting_needs_a_reason_test() {
  let propose = fn(reason) {
    call(
      "propose_setting",
      json.Object([
        #("setting", json.String("check")),
        #("value", json.String("make test")),
        #("reason", json.String(reason)),
      ]),
    )
  }
  assert propose("CI runs it.")
    == #(
      False,
      Ok(Proposed(project.SettingChange("check", "make test", "CI runs it."))),
    )
  assert propose("") == #(True, Error(Nil))
  assert propose(string.repeat("a", project.max_reason_chars + 1))
    == #(True, Error(Nil))
}

// Work is handed to somebody, and the bounds are the host's.
pub fn start_needs_somebody_to_hand_work_to_test() {
  let start = fn(fields) {
    call(
      "start",
      json.Object(
        list.map(
          [#("source", "room"), #("title", "Look at CI"), ..fields],
          fn(field: #(String, String)) { #(field.0, json.String(field.1)) },
        ),
      ),
    ).0
  }
  let text = #("text", "It is red.")
  assert !start([#("action", "thread"), text])
  assert !start([#("action", "thread"), #("to", "ada"), text])
  assert !start([#("action", "handoff"), #("to", "build-agent"), text])
  assert start([#("action", "handoff"), text])
  assert start([#("action", "publish"), text])
  assert start([#("action", "thread")])
  assert start([#("action", "thread"), #("text", string.repeat("a", 4001))])
}

// The owner signs what the router asked for, so a list with a wrong part reaches nobody.
pub fn a_team_is_asked_for_whole_or_not_at_all_test() {
  let member = fn(part, job, tokens) {
    json.Object([
      #("part", json.String(part)),
      #("job", json.String(job)),
      #("tokens", json.Int(tokens)),
    ])
  }
  let ask = fn(hours, members, more) {
    call(
      "start",
      json.Object([
        #("action", json.String("team")),
        #("source", json.String("room")),
        #("title", json.String("Two for the release")),
        #("text", json.String("The release needs both.")),
        #("hours", json.Int(hours)),
        #("members", json.Array(members)),
        ..more
      ]),
    )
  }
  let docs = member("docs", "write the notes", 1000)
  assert ask(24, [docs, member("test", "run the suite", 5)], [])
    == #(
      False,
      Ok(
        Opened(
          project.AsksForTeam(24, [
            project.Part("docs", "write the notes", 1000),
            project.Part("test", "run the suite", 5),
          ]),
        ),
      ),
    )

  let refused = fn(answer) { answer == #(True, Error(Nil)) }
  assert refused(ask(0, [docs], []))
  assert refused(ask(721, [docs], []))
  assert refused(ask(24, [], []))
  assert refused(ask(24, list.repeat(docs, 9), []))
  assert refused(ask(24, [docs, member("docs", "again", 5)], []))
  assert refused(ask(24, [docs], [#("to", json.String("ada"))]))

  // A part is the end of a name, and a job is one line of what is signed.
  let wrong = [
    member("Docs", "x", 1),
    member("a b", "x", 1),
    member(string.repeat("a", 13), "x", 1),
    member("", "x", 1),
    member("a", "", 1),
    member("a", "one\ntwo", 1),
    member("a", string.repeat("x", 161), 1),
    member("a", "x", 0),
    member("a", "x", 1_000_000_001),
    json.String("docs"),
  ]
  list.each(wrong, fn(each) {
    assert refused(ask(24, [each], []))
  })
}

// What a routine may do is what the owner approves, so a call that leaves a part
// out asks for less and never for more, and one with a wrong part asks nothing.
pub fn a_routine_is_proposed_with_what_it_may_do_test() {
  let base = [
    #("action", json.String("propose")),
    #("name", json.String("new issues")),
    #("program", json.String("pub fn main() {}")),
    #("every_minutes", json.Int(60)),
  ]
  assert call("routine", json.Object(base))
    == #(
      False,
      Ok(
        Routine(project.ProposeRoutine(
          name: "new issues",
          program: "pub fn main() {}",
          every_minutes: 60,
          within_minutes: None,
          hosts: [],
          starts_agents: project.StartsNoAgents,
        )),
      ),
    )
  let assert #(False, Ok(Routine(asked))) =
    call(
      "routine",
      json.Object(
        list.append(base, [
          #("within_minutes", json.Int(10)),
          #("hosts", json.Array([json.String("api.github.com")])),
          #("agents", json.Bool(True)),
        ]),
      ),
    )
    as "the whole of it is read"
  assert asked
    == project.ProposeRoutine(
      name: "new issues",
      program: "pub fn main() {}",
      every_minutes: 60,
      within_minutes: Some(10),
      hosts: ["api.github.com"],
      starts_agents: project.StartsAgents,
    )

  // A missing gap, an agent that is a word and an action nobody knows.
  assert call("routine", json.Object(list.take(base, 3))) == #(True, Error(Nil))
  assert call("routine", json.Object([#("agents", json.String("yes")), ..base]))
    == #(True, Error(Nil))
  assert call("routine", json.Object([#("action", json.String("run"))]))
    == #(True, Error(Nil))
  assert call(
      "routine",
      json.Object([
        #("action", json.String("withdraw")),
        #("routine", json.String("c-1")),
      ]),
    )
    == #(False, Ok(Routine(project.WithdrawRoutine("c-1"))))
}

// --- the router's programs ------------------------------------------------------

fn program_call(
  end: project.ProgramEnd,
  args: List(#(String, json.JsonValue)),
) -> #(tool.ToolOutcome, Result(project.ProgramWanted, Nil)) {
  let asked = process.new_subject()
  let offer =
    codemode.SeamOffer(
      seam: codemode.WorkspaceSeam,
      allowed_imports: ["cap/fs", "cap/report"],
      serviced_caps: [],
      extra_surfaces: [],
    )
  let bounds =
    project.ProgramBounds(
      default_within_ms: 120_000,
      max_within_ms: 300_000,
      max_source_bytes: 100,
    )
  let made =
    project.program_tool(codemode.one_seam(offer), bounds, fn(_, wanted) {
      process.send(asked, wanted)
      Ok(end)
    })

  // A host runs `code_mode` in the caller's own session, by that name alone.
  assert made.name != codemode.tool_name
  assert string.contains(made.description, "cap/fs")
  assert !string.contains(made.description, "cap/net")
  #(made.run(a_ctx(), json.Object(args)), process.receive(asked, 0))
}

pub fn a_program_is_bounded_and_its_end_is_the_outcome_test() {
  let source = #("program", json.String("pub fn main() { Nil }"))
  let #(outcome, wanted) = program_call(project.Reported("42"), [source])
  assert !outcome.is_error
  assert wanted
    == Ok(project.ProgramWanted("pub fn main() { Nil }", within_ms: 120_000))

  // A long time is brought down, and a program that broke is a failed call.
  let #(outcome, wanted) =
    program_call(project.Broke("line 3"), [
      source,
      #("within_ms", json.Int(9_000_000)),
    ])
  assert outcome.is_error
  assert wanted
    == Ok(project.ProgramWanted("pub fn main() { Nil }", within_ms: 300_000))

  // One that is too long, or missing, reaches nobody.
  let long = #("program", json.String(string.repeat("a", 101)))
  let #(outcome, wanted) = program_call(project.Reported(""), [long])
  assert outcome.is_error && wanted == Error(Nil)
  let #(outcome, wanted) = program_call(project.Reported(""), [])
  assert outcome.is_error && wanted == Error(Nil)

  // A module that it may use can be read without running anything.
  let about = fn(name) {
    program_call(project.Reported(""), [#("module", json.String(name))])
  }
  let #(outcome, wanted) = about("cap/fs")
  assert !outcome.is_error && wanted == Error(Nil)
  let #(outcome, wanted) = about("cap/net")
  assert outcome.is_error && wanted == Error(Nil)
}
