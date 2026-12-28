//// The inbox's "need you" count and its "Needs you" band, with project tickets
//// in the page.
////
//// The top bar's pill, the rail's "Needs you" folder and the band the list draws
//// are one number. A ticket waiting on the owner for an answer, a delivery or a
//// block is in it; a ticket whose work waits to be read is in "To review" and is
//// not, so the badge never claims a ticket the band does not draw. These tests
//// drive `home` with a session that has an approval pending and a board holding
//// both kinds of ticket.

import core/json
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/effect
import lustre/element
import place_fixture
import web_view/creations
import web_view/home
import web_view/projects as feed
import web_view/sessions.{Entry, Live, Report}
import web_view/signins

fn ticket(
  id: String,
  stage: String,
  opened: Int,
  title: String,
) -> json.JsonValue {
  json.Object([
    #("id", json.String(id)),
    #("title", json.String(title)),
    #("stage", json.String(stage)),
    #("session", json.Null),
    #("opened_ms", json.Int(opened)),
    #("question", json.Null),
  ])
}

fn board_body(revision: Int, tickets: List(json.JsonValue)) -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(revision)),
    #("total", json.Int(list.length(tickets))),
    #("tickets", json.Array(tickets)),
  ])
}

fn listed(document: json.JsonValue) -> feed.Read {
  feed.Heard([feed.Listed("p1", "/src/loom", "", "router-1", document)])
}

const now = 7_400_000

fn sessions_listing() -> List(sessions.Entry) {
  [
    Entry(
      id: "worker-1",
      name: "the worker",
      workspace: "/src/loom",
      created_at: 100_000,
      residency: Live,
      subtitle: None,
      role: None,
      project: None,
      executor: None,
      standing: sessions.Ordinary,
    ),
  ]
}

// What the page asked of the daemon, in order.
type Asked {
  ReadBoards
  ReadTicket(project: String, ticket: String)
  Answered(project: String, ticket: String, seq: Int, text: String)
  Accepted(project: String, ticket: String)
}

fn projects_with(
  asked: Subject(Asked),
  boards: fn() -> feed.Read,
  ticket: fn(String, String) -> feed.TicketRead,
  answer: fn(String, String, Int, String) -> feed.Answer,
) -> home.Projects {
  home.Projects(
    place: place_fixture.silent(),
    settings: fn(_, deliver) { deliver(feed.SettingsUnread) },
    govern: fn(_, _, _) { Nil },
    set_settings: fn(_, _, _, _, deliver) {
      deliver(feed.SettingsDeclined("bad_request", "no"))
    },
    post: fn(_, _, _, deliver) { deliver(feed.NotPosted("bad_request")) },
    propose: fn(_, deliver) {
      deliver(feed.ProposalRefused(creations.Unavailable))
    },
    create: fn(_, _, _, _, deliver) {
      deliver(feed.NotMade(creations.Unavailable))
    },
    boards: fn(deliver) {
      process.send(asked, ReadBoards)
      deliver(boards())
    },
    ticket: fn(project, id, deliver) {
      process.send(asked, ReadTicket(project, id))
      deliver(ticket(project, id))
    },
    answer: fn(project, id, seq, text, deliver) {
      process.send(asked, Answered(project, id, seq, text))
      deliver(answer(project, id, seq, text))
    },
    close: fn(project, id, deliver) {
      process.send(asked, Accepted(project, id))
      deliver(feed.Closed)
    },
    stop: fn(_, _, deliver) { deliver(feed.Acted) },
    retry: fn(_, _, deliver) { deliver(feed.Acted) },
    recheck: fn(_, _, deliver) { deliver(feed.Acted) },
    publish: fn(_, _, deliver) { deliver(feed.Acted) },
    land: fn(_, _, deliver) { deliver(feed.Acted) },
  )
}

fn start_with(projects: option.Option(home.Projects)) -> home.Start {
  home.Start(
    name: "Alice",
    ceiling: home.OperatorCeiling,
    refresh_ms: 5,
    sessions: fn(deliver) { deliver(home.Listed(sessions_listing())) },
    open: fn(_) { sessions.Declined(sessions.NotHeld) },
    resume: fn(_, _) { Nil },
    now: fn() { now },
    activity: fn(_, deliver) { deliver([#("worker-1", approval())]) },
    rename: None,
    manage: None,
    thread_send: None,
    attention: None,
    create: None,
    folders: None,
    elsewhere: None,
    projects:,
    profiles: [],
    models: [],
    signins: fn(deliver) { deliver(signins.Listed([])) },
    login: None,
    bookmark: None,
    sign_out: fn(_) { signins.Declined(signins.NotFound) },
    sign_out_all: fn() { signins.Revoked },
    device: None,
    admin: None,
    who: fn(deliver) { deliver(None) },
    rename_self: None,
    passkeys: None,
    visiting: None,
    orchestrators: None,
    insights: None,
    executors: [],
    pools: [],
    machine: "box",
    placements: fn(_) { Nil },
  )
}

fn serving(document: json.JsonValue) -> #(home.Start, Subject(Asked)) {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(document) },
      fn(_, _) { feed.TicketGone },
      fn(_, _, _, _) { feed.Recorded },
    )
  #(start_with(Some(projects)), asked)
}

// --- driving the page --------------------------------------------------------

fn run(model: home.Model, message: home.Msg) -> home.Model {
  let #(model, effects) = home.update(model, message)
  let dispatched = process.new_subject()
  effect.perform(
    effects,
    fn(next) { process.send(dispatched, next) },
    fn(_, _) { Nil },
    fn(_) { Nil },
    fn() { panic as "no dynamic value" },
    fn(_, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Nil },
  )
  settle(model, dispatched)
}

fn settle(model: home.Model, dispatched: Subject(home.Msg)) -> home.Model {
  case process.receive(dispatched, 0) {
    Ok(next) -> settle(run(model, next), dispatched)
    Error(Nil) -> model
  }
}

// A page whose timer exists and whose first read has answered, showing the list.
fn opened(start: home.Start) -> home.Model {
  let timer = process.new_subject()
  run(home.new(start), home.TimerReady(timer))
}

fn drawn(model: home.Model) -> String {
  element.to_string(home.view(model))
}

// The session that has an approval pending.
fn approval() -> sessions.Report {
  Report(
    sessions.NeedsYou,
    Some("Approve the push?"),
    [],
    last_message_at: None,
    turn_started_at: None,
    asks: 0,
    wants: None,
  )
}

// One ticket waiting for an answer and two whose work waits to be read, which is
// what the 2026-11-24 capture held.
fn board() -> json.JsonValue {
  board_body(3, [
    ticket("t-answer", "person/answer", 300, "which database"),
    ticket("t-review", "person/review", 200, "review the diff"),
    ticket("t-check", "person/check", 100, "check the sweep"),
  ])
}

// The count `n` as the top bar's pill draws it.
fn pill(n: Int) -> String {
  "<span class=\"need-pill\">" <> int.to_string(n) <> " need you</span>"
}

// The pill, the rail's "Needs you" count and the band's rows are one number: the
// session's approval and the ticket that waits for an answer. The two tickets
// whose work waits to be read are in "To review" and are not claimed by the pill.
pub fn the_pill_the_folder_and_the_band_agree_with_tickets_in_the_page_test() {
  let html = drawn(run(opened(serving(board()).0), home.ShowingInbox))

  assert string.contains(html, pill(2))
    as "an approval and an answer, and no review"
  assert string.contains(
    html,
    "<span class=\"nm\">Needs you</span><span class=\"n\">2</span>",
  )
  assert string.contains(
    html,
    "Needs you<span class=\"inbox-count\"> · 2</span>",
  )
  assert string.contains(
    html,
    "<span class=\"nm\">To review</span><span class=\"n\">2</span>",
  )
}

// With no approval and only tickets to read, nothing needs the owner by the
// pill's reckoning, and the band for it is not drawn.
pub fn tickets_that_only_wait_to_be_read_do_not_raise_the_pill_test() {
  let reading =
    board_body(4, [
      ticket("t-review", "person/review", 200, "review the diff"),
      ticket("t-check", "person/check", 100, "check the sweep"),
    ])
  let #(start, _) = serving(reading)
  let quiet = home.Start(..start, activity: fn(_, deliver) { deliver([]) })
  let html = drawn(run(opened(quiet), home.ShowingInbox))

  assert !string.contains(html, "need-pill")
  assert !string.contains(html, "Needs you<span class=\"inbox-count\">")

  // Two tickets wait to be read, so the page does not say that nothing waits on
  // the owner above a To review band that holds them.
  assert string.contains(
    html,
    "To review<span class=\"inbox-count\"> · 2</span>",
  )
  assert !string.contains(html, "Nothing waits on you right now.")
}
