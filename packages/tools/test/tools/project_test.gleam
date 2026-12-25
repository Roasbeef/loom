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
import gleam/string
import project/model
import tools/directory_access
import tools/project
import tools/tool.{type Ctx}

type Asked {
  Routed(List(project.Item))
  Replied(project.Reply)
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
    report: fn(_, _) { Ok(Nil) },
    handback: fn(_, _) { Ok(Nil) },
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
      "asks for information and for no work", "settles the post",
      "no ticket opens",
    ],
    fn(words) {
      assert string.contains(reply.description, words) as words
    },
  )
}
