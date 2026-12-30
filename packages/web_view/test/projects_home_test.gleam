//// The owner's Projects section and a ticket's page on the home
//// (protocol-change/106, the addendum on the web view).
////
//// The page is driven through `home.update` and drawn with `home.view`, with the
//// daemon's three project reads replaced by functions that record what they are
//// asked and answer from a fixture. What these tests pin: the section comes
//// first and lists what needs the owner in the shared order, a healthy project
//// is one line, an unchanged revision changes nothing, an answer sends the
//// sequence number the form was drawn with, a refused answer is said in words,
//// every ticket string is escaped text, a stage from a newer daemon is drawn as
//// text, and a page without the capability draws nothing and ignores the
//// messages.

import core/json
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import lustre/effect
import lustre/element.{type Element}
import place_fixture
import session_view/project_board as board
import session_view/project_held
import session_view/project_notebook
import session_view/project_reactions
import web_view/creations
import web_view/ending
import web_view/get_started
import web_view/home
import web_view/inbox_rule
import web_view/project_page
import web_view/projects as feed
import web_view/sessions.{Entry, Live}
import web_view/signins
import web_view/ticket_rule

@external(erlang, "page_events_ffi", "handlers")
fn handlers(view: Element(message)) -> List(String)

// --- fixtures ----------------------------------------------------------------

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

fn asking(id: String, seq: Int, title: String) -> json.JsonValue {
  asking_words(id, seq, title, "which database?")
}

// The same ticket with the worker's question worded as `text`.
fn asking_words(
  id: String,
  seq: Int,
  title: String,
  text: String,
) -> json.JsonValue {
  json.Object([
    #("id", json.String(id)),
    #("title", json.String(title)),
    #("stage", json.String("person/answer")),
    #("session", json.String("worker-1")),
    #("opened_ms", json.Int(1000)),
    #(
      "mandate",
      json.Object([
        #("strength", json.String("explicit")),
        #("via", json.String("composer")),
        #("source", json.String("composer")),
        #("actor", json.String("owner")),
        #("policy_version", json.String("v1")),
      ]),
    ),
    #(
      "question",
      json.Object([
        #("seq", json.Int(seq)),
        #("text", json.String(text)),
        #("options", json.Array([])),
      ]),
    ),
    #(
      "actions",
      json.Array([
        json.String("answer"),
        json.String("close"),
        json.String("stop"),
      ]),
    ),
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

// Tickets in no useful order, as the daemon might send them.
fn mixed() -> json.JsonValue {
  board_body(9, [
    ticket("t-working", "working", 100, "build the thing"),
    ticket("t-review", "person/review", 200, "review me"),
    ticket("t-old-answer", "person/answer", 300, "older question"),
    ticket("t-queued", "queued", 400, "waiting its turn"),
    ticket("t-delivery", "person/delivery", 50, "lost input"),
    ticket("t-new-answer", "person/answer", 900, "newer question"),
  ])
}

fn detail(seq: Int) -> json.JsonValue {
  detail_saying(seq, "which database?")
}

fn detail_saying(seq: Int, text: String) -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(12)),
    #("ticket", asking_words("t-ask", seq, "pick a database", text)),
    #("assignments", json.Array([])),
    #(
      "inputs",
      json.Array([
        json.Object([
          #("trigger", json.String("tr-1")),
          #("delivery", json.String("delivered")),
          #("source", json.String("composer")),
          #("actor", json.String("owner")),
          #("text", json.String("add storage")),
        ]),
      ]),
    ),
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
    activity: fn(_, _) { Nil },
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
      fn(_, _) { feed.TicketHeard(detail(9)) },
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
  run(run(home.new(start), home.ShowingList), home.TimerReady(timer))
}

fn drawn(model: home.Model) -> String {
  element.to_string(home.view(model))
}

// The page drawn with the inbox's "Projects" folder chosen, which is where the
// Projects section lives since the fidelity pass took it out of the page's flow.
fn shown(model: home.Model) -> String {
  drawn(run(model, home.FolderPicked(inbox_rule.Projecting)))
}

// The byte offset of the first occurrence of `needle`, or a number past the end.
fn at(haystack: String, needle: String) -> Int {
  case string.split_once(haystack, needle) {
    Ok(#(before, _)) -> string.byte_size(before)
    Error(Nil) -> string.byte_size(haystack) + 1
  }
}

// --- the section -------------------------------------------------------------

pub fn the_section_lists_what_needs_the_owner_in_the_shared_order_test() {
  let #(start, _) = serving(mixed())
  let html = shown(opened(start))

  assert string.contains(html, "Projects")
  assert string.contains(html, "/src/loom")
  assert at(html, "DELIVERY (1)") < at(html, "ANSWER (2)")
  assert at(html, "ANSWER (2)") < at(html, "REVIEW (1)")
  assert at(html, "lost input") < at(html, "newer question")
  assert at(html, "newer question") < at(html, "older question")
  assert at(html, "older question") < at(html, "review me")
  assert !string.contains(html, "build the thing")
    as "a ticket that needs nobody is not a row"
  assert string.contains(html, "4 tickets need you. 1 queued, 1 working.")
}

pub fn the_section_draws_the_tickets_in_the_order_the_terminal_does_test() {
  let assert Ok(decoded) = board.decode_board(mixed())
  let html = shown(opened(serving(mixed()).0))
  let positions =
    list.map(board.needing(decoded), fn(each) {
      at(html, board.title_words(each))
    })

  assert list.length(positions) == 4
  assert list.all(list.window_by_2(positions), fn(pair) { pair.0 < pair.1 })
}

pub fn a_healthy_project_is_one_line_and_no_row_test() {
  let healthy =
    board_body(4, [
      ticket("t-1", "working", 1, "first quiet one"),
      ticket("t-2", "queued", 2, "second quiet one"),
    ])
  let html = shown(opened(serving(healthy).0))

  assert string.contains(html, "Nothing needs you. 1 queued, 1 working.")
  assert !string.contains(html, "first quiet one")
  assert !string.contains(html, "WORKING")
}

pub fn the_section_is_in_the_projects_folder_and_not_in_the_flow_test() {
  let model = opened(serving(mixed()).0)

  // The page's own flow starts with the list, so the first screen is not a
  // section of projects; the section is what the Projects folder shows.
  assert !string.contains(drawn(model), "home-projects")
  assert string.contains(shown(model), "home-projects")
}

pub fn a_stage_from_a_newer_daemon_is_drawn_as_text_test() {
  let html =
    shown(opened(
      serving(
        board_body(3, [
          ticket("t-1", "person/triage", 5, "a new kind of look"),
          ticket("t-2", "from-the-future", 6, "not a person stage"),
        ]),
      ).0,
    ))

  assert string.contains(html, "PERSON/TRIAGE (1)")
  assert string.contains(html, "a new kind of look")
  assert !string.contains(html, "not a person stage")
  assert string.contains(html, "1 from-the-future")
}

pub fn what_observe_would_have_done_is_listed_as_escaped_text_test() {
  let would =
    json.Object([
      #("trigger", json.String("gh-c-5")),
      #("rule", json.String("deps")),
      #("actor", json.String("dependabot[bot]")),
      #("text", json.String("bump <script>alert(1)</script> left-pad")),
      #("link", json.String("https://github.com/o/r/issues/5")),
    ])
  let document =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #("total", json.Int(1)),
      #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
      #("would_have_done", json.Array([would])),
    ])
  let html = shown(opened(serving(document).0))

  // The heading, the rule, the actor and the address appear, the text is
  // escaped, and no address was made into a link.
  assert string.contains(html, "WOULD HAVE DONE (1)")
  assert string.contains(html, "deps: dependabot[bot]: bump")
  assert string.contains(html, "https://github.com/o/r/issues/5")
  assert !string.contains(html, "<script>alert(1)")
  assert !string.contains(html, "href=\"https://github.com/o/r/issues/5\"")

  // The row is a flex row of its own kind, so the words and the address are
  // separate items with a gap and do not run together as inline text.
  assert string.contains(html, "<li class=\"home-folder home-detail\">")
}

pub fn the_rule_list_shows_each_verdict_state_as_escaped_text_test() {
  let rule =
    json.Object([
      #("name", json.String("deps")),
      #("mode", json.String("observe")),
      #(
        "verdict",
        json.Object([
          #("state", json.String("stale")),
          #(
            "words",
            json.String(
              "Stale: the router prompt changed. <script>alert(1)</script>",
            ),
          ),
          #("labelled", json.Int(30)),
          #("needed", json.Int(30)),
        ]),
      ),
    ])
  let document =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #("total", json.Int(1)),
      #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
      #(
        "sources",
        json.Array([
          json.Object([
            #("source", json.String("github")),
            #("rules", json.Array([rule])),
          ]),
        ]),
      ),
    ])
  let html = shown(opened(serving(document).0))

  assert string.contains(html, "RULES")
  assert string.contains(
    html,
    "deps: observe, verdict stale, 30 of 30 labelled",
  )
  assert string.contains(html, "Stale: the router prompt changed.")
  assert !string.contains(html, "<script>alert(1)")

  // The mode line and the daemon's sentence are separate items of a flex row,
  // so "30 of 30 labelled" and the sentence after it do not run together.
  assert string.contains(html, "<li class=\"home-folder home-detail\">")
}

// A source's note is drawn above the rules as a text node, so a board whose
// source is not working says why instead of only that nothing needs the owner.
pub fn a_sources_note_is_drawn_escaped_above_the_rules_test() {
  let document =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #("total", json.Int(1)),
      #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
      #(
        "sources",
        json.Array([
          json.Object([
            #("source", json.String("github")),
            #(
              "note",
              json.String("not read: origin is <script>alert(1)</script>"),
            ),
            #(
              "rules",
              json.Array([
                json.Object([
                  #("name", json.String("deps")),
                  #("mode", json.String("observe")),
                ]),
              ]),
            ),
          ]),
        ]),
      ),
    ])
  let html = shown(opened(serving(document).0))

  assert string.contains(html, "not read: origin is &lt;script&gt;")
  assert !string.contains(html, "<script>alert(1)")
  assert at(html, "not read: origin") < at(html, "RULES")

  // A board whose sources have no note draws no such paragraph.
  let quiet = shown(opened(serving(mixed()).0))
  assert !string.contains(quiet, "home-source-note")
}

// The web view only displays a run. Each state the daemon reports is drawn as
// text on the rule's row, with the daemon's words escaped.
pub fn the_rule_row_draws_each_run_state_as_escaped_text_test() {
  let with_run = fn(run) {
    let rule =
      json.Object([
        #("name", json.String("deps")),
        #("mode", json.String("observe")),
        #("run", run),
      ])
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #("total", json.Int(1)),
      #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
      #(
        "sources",
        json.Array([
          json.Object([
            #("source", json.String("github")),
            #("rules", json.Array([rule])),
          ]),
        ]),
      ),
    ])
  }
  let page = fn(run) { shown(opened(serving(with_run(run)).0)) }

  let going =
    page(
      json.Object([
        #("state", json.String("running")),
        #("done", json.Int(12)),
        #("of", json.Int(90)),
        #("calls", json.Int(12)),
        #("tokens", json.Int(5100)),
      ]),
    )
  assert string.contains(
    going,
    "live run: 12 of 90 trials, 12 calls, 5100 tokens",
  )

  list.each(["passed", "failed", "incomplete"], fn(state) {
    let html =
      page(
        json.Object([
          #("state", json.String(state)),
          #("words", json.String("Outcome <b>" <> state <> "</b>.")),
          #("calls", json.Int(90)),
          #("tokens", json.Int(41_000)),
        ]),
      )

    assert string.contains(
      html,
      "live run " <> state <> ", 90 calls, 41000 tokens",
    )
    assert !string.contains(html, "<b>" <> state)
  })

  // No run, and a null run, draw no run line.
  assert !string.contains(page(json.Null), "live run")
}

pub fn a_project_whose_board_cannot_be_read_says_so_test() {
  let html = shown(opened(serving(json.String("garbage")).0))

  assert string.contains(html, "board could not be read.")
}

// --- hostile text ------------------------------------------------------------

pub fn a_hostile_title_is_escaped_text_test() {
  let hostile =
    "<script>alert(1)</script><img src=x onerror=alert(2)>\u{1b}[2J\u{7}"
  let html =
    shown(opened(
      serving(board_body(2, [ticket("t-evil", "person/answer", 1, hostile)])).0,
    ))

  assert !string.contains(html, "<script>alert(1)")
    as "the markup is escaped and never an element"
  assert !string.contains(html, "<img src=x")
  assert string.contains(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
  assert !string.contains(html, "\u{1b}")
  assert !string.contains(html, "\u{7}")
}

pub fn a_hostile_question_and_input_are_escaped_on_the_ticket_page_test() {
  let evil = "<b onmouseover=x>ask</b>\u{1b}]52;c;AAAA\u{7}"
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(5, [asking("t-ask", 9, "pick a database")])) },
      fn(_, _) {
        feed.TicketHeard(
          json.Object([
            #("project", json.String("p1")),
            #("revision", json.Int(6)),
            #("ticket", asking("t-ask", 9, "pick a database")),
            #("assignments", json.Array([])),
            #(
              "inputs",
              json.Array([
                json.Object([
                  #("trigger", json.String("tr-1")),
                  #("delivery", json.String("failed")),
                  #("actor", json.String("mallory<i>")),
                  #("text", json.String(evil)),
                ]),
              ]),
            ),
          ]),
        )
      },
      fn(_, _, _, _) { feed.Recorded },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    )
  let html = drawn(model)

  assert !string.contains(html, "<b onmouseover")
  assert string.contains(html, "&lt;b onmouseover=x&gt;ask&lt;/b&gt;")
  assert !string.contains(html, "mallory<i>")
  assert !string.contains(html, "\u{1b}")
  assert string.contains(html, "did not reach the worker")
}

// --- a ticket ----------------------------------------------------------------

pub fn pressing_a_ticket_reads_it_and_shows_why_it_was_allowed_test() {
  let #(start, asked) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let html = drawn(model)

  assert list.contains(drain(asked), ReadTicket("p1", "t-ask"))
  assert string.contains(html, "You asked for it in the composer. Policy v1.")
  assert string.contains(html, "From the worker, written by a model")
  assert string.contains(html, "which database?")
  assert string.contains(html, "Send answer")
  assert string.contains(html, "add storage")
  assert string.contains(html, "Open the worker")
}

// A ticket's page, the Projects section and a project's page register no
// handler for `change`: the owner's socket admits it for the inbox's option
// radios alone (protocol-change/051).
pub fn the_ticket_and_project_states_register_no_change_handler_test() {
  let #(start, _) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let section = run(opened(start), home.FolderPicked(inbox_rule.Projecting))
  let ticket = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let project = run(opened(start), home.ProjectOpened("p1"))

  list.each([opened(start), section, ticket, project], fn(shown) {
    assert list.count(handlers(home.view(shown)), string.ends_with(
        _,
        "\nchange",
      ))
      == 0
  })
}

pub fn a_question_is_drawn_as_markdown_with_unopenable_links_as_code_test() {
  let words = "Use **Postgres**?\n\n- one\n- two\n\nSee [the file](notes/a.md)."
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(12, [asking("t-ask", 9, "pick")])) },
      fn(_, _) { feed.TicketHeard(detail_saying(9, words)) },
      fn(_, _, _, _) { feed.Recorded },
    )
  let html =
    drawn(run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    ))

  assert string.contains(html, "<strong>Postgres</strong>")
  assert string.contains(html, "<li class=\"md-item\">")
  assert string.contains(html, "<code class=\"md-code-span\">the file</code>")
  assert !string.contains(html, "notes/a.md")
  assert !string.contains(html, "**Postgres**")
}

pub fn a_long_question_is_drawn_whole_test() {
  let words = string.repeat("word ", 400) <> "\n\nthe final sentence"
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(12, [asking("t-ask", 9, "pick")])) },
      fn(_, _) { feed.TicketHeard(detail_saying(9, words)) },
      fn(_, _, _, _) { feed.Recorded },
    )
  let html =
    drawn(run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    ))

  assert string.byte_size(words) > 1600
  assert string.contains(html, "the final sentence")
  assert !string.contains(html, "…")
}

pub fn a_press_for_a_ticket_the_page_does_not_hold_opens_nothing_test() {
  let #(start, asked) = serving(mixed())
  let model = opened(start)
  let _ = drain(asked)
  let after = run(model, home.ProjectTicketOpened("p1", "t-forged"))
  let elsewhere = run(model, home.ProjectTicketOpened("other", "t-new-answer"))

  assert after == model
  assert elsewhere == model
  assert drain(asked) == []
}

pub fn an_answer_sends_the_sequence_number_the_form_was_drawn_with_test() {
  let #(start, asked) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let _ = drain(asked)
  let after = run(model, home.TicketAnswerSent(9, "sqlite"))

  // The answer, and then the read that shows the question as the daemon now has
  // it.
  let said = drain(asked)
  assert list.first(said) == Ok(Answered("p1", "t-ask", 9, "sqlite"))
  assert list.contains(said, ReadTicket("p1", "t-ask"))
  assert string.contains(drawn(after), "Answer queued for the worker.")
}

pub fn an_empty_answer_asks_nothing_test() {
  let #(start, asked) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let _ = drain(asked)
  let after = run(model, home.TicketAnswerSent(9, "   "))

  assert after == model
  assert drain(asked) == []
}

pub fn an_answer_to_a_question_that_moved_on_asks_nothing_test() {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(12, [asking("t-ask", 10, "pick")])) },
      fn(_, _) { feed.TicketHeard(detail(10)) },
      fn(_, _, _, _) { feed.Refused("conflict") },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    )
  let _ = drain(asked)

  // The form on screen was drawn with the old question's number, which the
  // thread no longer lists an answer for, so the press is refused before the
  // daemon is asked.
  let after = run(model, home.TicketAnswerSent(9, "sqlite"))

  assert after == model
  assert drain(asked) == []
}

pub fn a_daemon_refusal_of_an_answer_is_said_in_words_test() {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(12, [asking("t-ask", 10, "pick")])) },
      fn(_, _) { feed.TicketHeard(detail(10)) },
      fn(_, _, _, _) { feed.Refused("conflict") },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    )
  let html = drawn(run(model, home.TicketAnswerSent(10, "sqlite")))

  assert string.contains(
    html,
    "The question changed while you were typing. Nothing was recorded",
  )
  assert !string.contains(html, "Answer queued for the worker.")
}

// The owner who accepts a ticket's work closes it from the ticket page. The
// daemon is asked once, and the ticket is read again to show where it stands.
pub fn closing_a_ticket_asks_the_daemon_once_and_reads_it_again_test() {
  let #(start, asked) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let _ = drain(asked)
  assert string.contains(drawn(model), "Close ticket")

  let key = ticket_rule.Key("p1", "t-ask")
  let asking_first = run(model, home.TicketControlPressed(ticket_rule.Close))
  assert drain(asked) == []
  assert string.contains(drawn(asking_first), "Confirm: Close ticket")

  let after = run(asking_first, home.TicketActConfirmed(key, ticket_rule.Close))
  let said = drain(asked)
  assert list.first(said) == Ok(Accepted("p1", "t-ask"))
  assert list.contains(said, ReadTicket("p1", "t-ask"))
  assert string.contains(drawn(after), "Ticket closed.")
}

// A refused close is said in words and keeps the page where it was.
pub fn a_refused_close_is_said_in_words_test() {
  let asked = process.new_subject()
  let projects =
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
        deliver(listed(board_body(12, [asking("t-ask", 9, "pick")])))
      },
      ticket: fn(_, _, deliver) { deliver(feed.TicketHeard(detail(9))) },
      answer: fn(_, _, _, _, deliver) { deliver(feed.Recorded) },
      close: fn(project, id, deliver) {
        process.send(asked, Accepted(project, id))
        deliver(feed.NotClosed("bad_request"))
      },
      stop: fn(_, _, deliver) { deliver(feed.Acted) },
      retry: fn(_, _, deliver) { deliver(feed.Acted) },
      recheck: fn(_, _, deliver) { deliver(feed.Acted) },
      publish: fn(_, _, deliver) { deliver(feed.Acted) },
      land: fn(_, _, deliver) { deliver(feed.Acted) },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    )

  let pressed = run(model, home.TicketControlPressed(ticket_rule.Close))
  let after =
    run(
      pressed,
      home.TicketActConfirmed(ticket_rule.Key("p1", "t-ask"), ticket_rule.Close),
    )
  assert string.contains(
    drawn(after),
    "That ticket cannot be closed: it has ended or was stopped.",
  )
}

// A ticket whose worker never started reads as failed with the daemon's words,
// and the page offers what the daemon lists: a close, and no answer box.
pub fn a_failed_start_shows_the_reason_and_offers_what_is_listed_test() {
  let failed =
    json.Object([
      #("id", json.String("t-bad")),
      #("title", json.String("never started")),
      #("stage", json.String("person/failed")),
      #("session", json.Null),
      #("opened_ms", json.Int(1000)),
      #("question", json.Null),
      #("failure", json.String("the clone was not made")),
      #("actions", json.Array([json.String("retry")])),
    ])
  let projects =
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
      boards: fn(deliver) { deliver(listed(board_body(12, [failed]))) },
      ticket: fn(_, _, deliver) {
        deliver(
          feed.TicketHeard(
            json.Object([
              #("project", json.String("p1")),
              #("revision", json.Int(12)),
              #("ticket", failed),
              #("assignments", json.Array([])),
              #("inputs", json.Array([])),
            ]),
          ),
        )
      },
      answer: fn(_, _, _, _, deliver) { deliver(feed.Recorded) },
      close: fn(_, _, deliver) { deliver(feed.Closed) },
      stop: fn(_, _, deliver) { deliver(feed.Acted) },
      retry: fn(_, _, deliver) { deliver(feed.Acted) },
      recheck: fn(_, _, deliver) { deliver(feed.Acted) },
      publish: fn(_, _, deliver) { deliver(feed.Acted) },
      land: fn(_, _, deliver) { deliver(feed.Acted) },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-bad"),
    )
  assert string.contains(
    drawn(model),
    "The worker failed: the clone was not made",
  )
  assert !string.contains(drawn(model), "Close ticket")
}

// An ended ticket has nothing to close, so the page draws no button for it.
pub fn an_ended_ticket_has_no_close_button_test() {
  let done = ticket("t-done", "ended/closed", 1000, "done")
  let projects =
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
      boards: fn(deliver) { deliver(listed(board_body(12, [done]))) },
      ticket: fn(_, _, deliver) {
        deliver(
          feed.TicketHeard(
            json.Object([
              #("project", json.String("p1")),
              #("revision", json.Int(12)),
              #("ticket", done),
              #("assignments", json.Array([])),
              #("inputs", json.Array([])),
            ]),
          ),
        )
      },
      answer: fn(_, _, _, _, deliver) { deliver(feed.Recorded) },
      close: fn(_, _, deliver) { deliver(feed.Closed) },
      stop: fn(_, _, deliver) { deliver(feed.Acted) },
      retry: fn(_, _, deliver) { deliver(feed.Acted) },
      recheck: fn(_, _, deliver) { deliver(feed.Acted) },
      publish: fn(_, _, deliver) { deliver(feed.Acted) },
      land: fn(_, _, deliver) { deliver(feed.Acted) },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-done"),
    )
  assert string.contains(drawn(model), "ended: closed")
  assert !string.contains(drawn(model), "Close ticket")
}

pub fn a_phone_reveals_the_pane_and_back_shows_the_list_test() {
  let #(start, _) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))

  // The ticket was chosen, so its pane covers the list on a narrow screen.
  assert string.contains(drawn(model), "inbox-reading-pressed")

  // The pane's own back control shows the list again, and keeps the choice.
  let back = run(model, home.ProjectListShown)
  assert string.contains(drawn(back), "inbox-reading-default")
  assert !string.contains(drawn(back), "inbox-reading-pressed")
  assert string.contains(drawn(back), "‹ Threads")

  // The page's own back leaves for the list of projects.
  let left = run(model, home.ProjectPageClosed)
  assert !string.contains(drawn(left), "project-two-pane")
}

// --- the checklist -----------------------------------------------------------

// The owner's page: the fixture's start with the composer's capability, which is
// what lets the page offer the checklist at all.
fn creating(projects: option.Option(home.Projects)) -> home.Start {
  home.Start(
    ..start_with(projects),
    create: Some(fn(_, _, _, _, _, _, _, _) { Nil }),
  )
}

// An owner's page with no session and no project, once both reads have
// answered.
fn fresh_owner() -> home.Model {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { feed.Heard([]) },
      fn(_, _) { feed.TicketHeard(detail(9)) },
      fn(_, _, _, _) { feed.Recorded },
    )

  opened(
    home.Start(..creating(Some(projects)), sessions: fn(deliver) {
      deliver(home.Listed([]))
    }),
  )
}

// An owner's page that lists a session and no project.
fn owner_after_a_session() -> home.Model {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { feed.Heard([]) },
      fn(_, _) { feed.TicketHeard(detail(9)) },
      fn(_, _, _, _) { feed.Recorded },
    )

  opened(creating(Some(projects)))
}

const hint_words = "also route a repository"

pub fn the_rail_offers_get_started_on_a_fresh_owner_page_test() {
  assert string.contains(drawn(fresh_owner()), "Get started")

  // The search switcher lists the entry as a page by this class.
  assert string.contains(drawn(fresh_owner()), "setup-entry")
}

pub fn the_rail_offers_nothing_on_a_page_that_may_not_create_test() {
  let model = opened(start_with(None))

  assert !string.contains(drawn(model), "Get started")
  assert run(model, home.GettingStartedOpened) == model
}

pub fn skipping_the_unread_steps_lets_the_rail_hide_the_entry_test() {
  // The fixture lists a session in a folder and a project, so only the three
  // steps the page cannot read hold the entry.
  let model =
    opened(
      home.Start(
        ..serving(mixed()).0,
        create: Some(fn(_, _, _, _, _, _, _, _) { Nil }),
      ),
    )
  let skipped =
    list.fold(
      [get_started.Worktree, get_started.Publish, get_started.Extras],
      model,
      fn(model, key) { run(model, home.StepSkipped(key)) },
    )

  assert string.contains(drawn(model), "Get started")
  assert !string.contains(drawn(skipped), "Get started")
}

pub fn the_checklist_page_reads_what_the_page_holds_and_offers_skip_test() {
  let model = run(fresh_owner(), home.GettingStartedOpened)
  let html = drawn(model)

  assert string.contains(html, "Daemon ready")
  assert string.contains(html, "Default folder")
  assert string.contains(html, "First project")
  assert string.contains(html, "GitHub publish")
  assert string.contains(html, "not read here yet")
  assert string.contains(html, "Skip")
  assert string.contains(html, "Nothing is written from this page.")

  let skipped = run(model, home.StepSkipped(get_started.Publish))

  assert string.contains(drawn(skipped), "skipped")
}

pub fn the_heading_says_when_the_daemon_is_not_reachable_test() {
  let connecting = run(home.new(creating(None)), home.GettingStartedOpened)
  let ended =
    run(
      fresh_owner(),
      home.Answered(
        home.reads(fresh_owner()),
        home.Closed(ending.AccessRevoked),
      ),
    )

  assert string.contains(drawn(connecting), "Daemon not reachable right now")
  assert string.contains(
    drawn(run(ended, home.GettingStartedOpened)),
    "Daemon not reachable right now",
  )
  assert string.contains(
    drawn(run(fresh_owner(), home.GettingStartedOpened)),
    "Daemon ready",
  )
}

pub fn done_returns_to_where_the_page_rests_test() {
  let model = run(fresh_owner(), home.GettingStartedOpened)
  let back = run(model, home.GettingStartedClosed)

  assert !string.contains(drawn(back), "Nothing is written from this page.")
}

pub fn the_hint_is_drawn_after_a_session_with_no_project_on_the_inbox_only_test() {
  let model = owner_after_a_session()

  assert string.contains(drawn(run(model, home.ShowingInbox)), hint_words)
  assert !string.contains(drawn(model), hint_words)
}

pub fn the_hint_waits_for_both_reads_and_goes_after_not_now_test() {
  let model = run(owner_after_a_session(), home.ShowingInbox)
  let declined = run(model, home.SuggestionDeclined)

  assert !string.contains(drawn(declined), hint_words)
  assert !string.contains(
    drawn(run(home.new(creating(None)), home.ShowingInbox)),
    hint_words,
  )
}

pub fn every_handler_with_the_hint_drawn_is_beneath_an_admitted_region_test() {
  let model = run(owner_after_a_session(), home.ShowingInbox)
  let keys = handlers(home.view(model))
  let admitted = fn(key) {
    string.starts_with(key, home.table_path <> "\t")
    || string.starts_with(key, home.sidebar_path <> "\t")
    || string.starts_with(key, home.signins_path <> "\t")
  }

  assert string.contains(drawn(model), hint_words)
  assert list.all(keys, admitted)
}

pub fn an_empty_projects_folder_is_still_a_button_test() {
  // The folder holds the "New project" button, so with no project it must stay
  // pressable; the other empty folders are text.
  assert string.contains(
    drawn(fresh_owner()),
    "<button aria-pressed=\"false\" class=\"folder \" type=\"button\"><span class=\"nm\">Projects</span>",
  )
  assert string.contains(
    drawn(fresh_owner()),
    "<div class=\"folder \"><span class=\"nm\">Finds</span>",
  )
}

pub fn the_projects_empty_line_says_what_to_do_test() {
  assert string.contains(
    shown(fresh_owner()),
    "Choose a folder and Loom proposes how to check its work.",
  )
}

// --- the answer to a ticket that has gone ------------------------------------

pub fn a_ticket_the_project_no_longer_holds_sends_the_person_back_test() {
  let asked = process.new_subject()
  let projects =
    projects_with(
      asked,
      fn() { listed(board_body(12, [asking("t-ask", 9, "pick")])) },
      fn(_, _) { feed.TicketGone },
      fn(_, _, _, _) { feed.Recorded },
    )
  let model =
    run(
      opened(start_with(Some(projects))),
      home.ProjectTicketOpened("p1", "t-ask"),
    )

  assert !string.contains(drawn(model), "The worker&#39;s question")
  assert string.contains(drawn(model), "This ticket is not on the board.")
}

// --- repainting --------------------------------------------------------------

pub fn a_board_with_the_same_revision_changes_nothing_test() {
  let #(start, _) = serving(mixed())
  let model = opened(start)
  let serial = home.board_reads(model)
  let again = run(model, home.BoardsRead(serial, listed(mixed())))

  assert again == model
}

pub fn a_board_with_a_new_revision_replaces_the_tickets_test() {
  let #(start, _) = serving(mixed())
  let model = opened(start)
  let newer =
    board_body(10, [ticket("t-arrived", "person/answer", 5000, "just arrived")])
  let after =
    run(model, home.BoardsRead(home.board_reads(model), listed(newer)))

  assert string.contains(shown(after), "just arrived")
  assert !string.contains(shown(after), "newer question")
}

pub fn an_answer_that_a_newer_read_overtook_is_dropped_test() {
  let #(start, _) = serving(mixed())
  let model = opened(start)
  let stale = home.board_reads(model) - 1
  let after = run(model, home.BoardsRead(stale, listed(board_body(99, []))))

  assert after == model
}

// --- who may see a project ---------------------------------------------------

pub fn a_page_without_the_capability_draws_nothing_and_ignores_the_messages_test() {
  let model = opened(start_with(None))

  assert !string.contains(drawn(model), "Projects")
  assert run(model, home.ProjectTicketOpened("p1", "t-new-answer")) == model
  assert run(model, home.TicketAnswerSent(9, "sqlite")) == model
  assert run(model, home.ProjectPaneChosen(project_page.Settings)) == model
  assert run(model, home.BoardsRead(0, listed(mixed()))) == model
}

pub fn every_handler_of_the_section_is_beneath_its_own_region_test() {
  let model =
    run(opened(serving(mixed()).0), home.FolderPicked(inbox_rule.Projecting))
  let keys = handlers(home.view(model))
  let ticket_keys =
    list.filter(keys, string.starts_with(_, home.table_path <> "\t"))

  // The section is the inbox's, so its buttons are beneath the table region,
  // where the home's socket admits a click and the owner's a submit. A member's
  // or observer's page holds no capability, so it draws no section and ignores
  // the messages.
  assert ticket_keys != []
  assert list.any(ticket_keys, string.ends_with(_, "\nclick"))
  assert home.table_path == "0\t2\t1"
}

pub fn a_project_pages_handlers_are_beneath_the_table_region_test() {
  let #(start, _) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))
  let keys = handlers(home.view(model))
  let page_keys =
    list.filter(keys, string.starts_with(_, home.table_path <> "\t"))

  assert page_keys != []
  assert list.any(page_keys, string.ends_with(_, "\nsubmit"))
}

// Every message the fake daemon recorded so far, oldest first.
fn drain(asked: Subject(Asked)) -> List(Asked) {
  case process.receive(asked, 0) {
    Ok(one) -> [one, ..drain(asked)]
    Error(Nil) -> []
  }
}

// --- a failed check ----------------------------------------------------------

fn checking(output: String) -> json.JsonValue {
  json.Object([
    #("id", json.String("t-chk")),
    #("title", json.String("fix the build")),
    #("stage", json.String("person/check")),
    #("session", json.Null),
    #("opened_ms", json.Int(1000)),
    #("question", json.Null),
    #(
      "check",
      json.Object([
        #("commit", json.String("0123456789abcdef")),
        #("outcome", json.String("failed")),
        #("at_ms", json.Int(now - 180_000)),
        #("command", json.String("make check")),
        #("output", json.String(output)),
        #("cause", json.String("environment")),
        #("handling", json.String("person")),
      ]),
    ),
    #("actions", json.Array([json.String("close"), json.String("recheck")])),
  ])
}

fn serving_check(output: String) -> home.Model {
  let ticket = checking(output)
  let projects =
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
      boards: fn(deliver) { deliver(listed(board_body(12, [ticket]))) },
      ticket: fn(_, _, deliver) {
        deliver(
          feed.TicketHeard(
            json.Object([
              #("project", json.String("p1")),
              #("revision", json.Int(12)),
              #("ticket", ticket),
              #("assignments", json.Array([])),
              #("inputs", json.Array([])),
            ]),
          ),
        )
      },
      answer: fn(_, _, _, _, deliver) { deliver(feed.Recorded) },
      close: fn(_, _, deliver) { deliver(feed.Closed) },
      stop: fn(_, _, deliver) { deliver(feed.Acted) },
      retry: fn(_, _, deliver) { deliver(feed.Acted) },
      recheck: fn(_, _, deliver) { deliver(feed.Acted) },
      publish: fn(_, _, deliver) { deliver(feed.Acted) },
      land: fn(_, _, deliver) { deliver(feed.Acted) },
    )
  run(
    opened(start_with(Some(projects))),
    home.ProjectTicketOpened("p1", "t-chk"),
  )
}

// The board never says nothing needs the owner while a check is failing and no
// worker has it, and the ticket page says what the check did.
pub fn a_failed_check_is_listed_as_needing_the_owner_and_its_output_is_drawn_test() {
  let listing =
    shown(
      opened(
        start_with(
          Some(
            projects_with(
              process.new_subject(),
              fn() { listed(board_body(12, [checking("exit status 127")])) },
              fn(_, _) { feed.TicketHeard(detail(9)) },
              fn(_, _, _, _) { feed.Recorded },
            ),
          ),
        ),
      ),
    )
  assert string.contains(listing, "fix the build")
  assert string.contains(listing, "CHECK FAILED (1)")
  assert !string.contains(listing, "Nothing needs you")

  let page =
    drawn(serving_check("exit status 127\nmake: go: command not found"))
  assert string.contains(page, "The check failed at 0123456789ab, 3m ago.")
  assert string.contains(page, "the worker was not told")
  assert string.contains(page, "inbox-out")
  assert string.contains(page, "make: go: command not found")
}

// The output is a process's, so it is text in a `pre` and never markup. A long
// log is the stylesheet's to wrap and scroll, and the markup gives it a box of
// its own to do that in.
pub fn the_checks_output_is_escaped_text_in_its_own_scrolling_box_test() {
  let evil = "<img src=x onerror=alert(1)>\u{1b}]52;c;AAAA\u{7}</pre><b>x</b>"
  let page = drawn(serving_check(evil))

  assert !string.contains(page, "<img src=x")
  assert !string.contains(page, "<b>x</b>")
  assert string.contains(page, "&lt;img src=x onerror=alert(1)&gt;")
  assert string.contains(page, "&lt;/pre&gt;&lt;b&gt;x&lt;/b&gt;")
  assert !string.contains(page, "\u{1b}")

  // One box holds the whole output, however long it is.
  let long = string.repeat("a_very_long_unbroken_word_", 400)
  let wide = drawn(serving_check(long))
  assert at(wide, "<pre class=\"inbox-out\">")
    < at(wide, "a_very_long_unbroken_word_")
  assert string.contains(wide, string.repeat("a_very_long_unbroken_word_", 400))
}

// The result stays on screen. A `home-note` fades after four seconds, and a
// check's account must not.
pub fn the_checks_sentence_does_not_fade_test() {
  let page = drawn(serving_check("exit status 1"))
  let sentence = string.split(page, "The check failed at")
  let assert [before, _, ..] = sentence
  let tag = string.split(before, "<p ") |> list.last
  let assert Ok(opening) = tag
  assert string.contains(opening, "inbox-meta")
  assert !string.contains(opening, "home-note")
}

// The failed check's ticket draws Recheck, which the daemon lists, and no
// Publish, which the daemon does not list for it here.
pub fn the_check_ticket_draws_recheck_and_no_unlisted_publish_test() {
  let page = drawn(serving_check("exit status 1"))
  assert string.contains(page, ">Recheck<")
  assert !string.contains(page, "Publish")
}

// --- making a project ---------------------------------------------------------

// What the page asked of the daemon while a project was made, in order.
type Making {
  Proposing(folder: String)
  Creating(
    folder: String,
    check: option.Option(String),
    setup: option.Option(String),
    profile: option.Option(String),
  )
}

fn proposal_body() -> json.JsonValue {
  json.Object([
    #("project", json.String("")),
    #(
      "check",
      json.Object([
        #("command", json.String("make check")),
        #("because", json.String("the Makefile has a check target")),
      ]),
    ),
    #("setup", json.Null),
    #("notes", json.Array([json.String("go.mod was present and not read")])),
  ])
}

// A page with no project yet whose daemon proposes `proposal_body` for any
// folder and answers a creation with `made`.
fn making(
  asked: Subject(Making),
  proposal: feed.Proposal,
  made: feed.Creation,
) -> home.Model {
  making_with(asked, proposal, made, [])
}

// The same page, over a configuration that defines these model profiles.
fn making_with(
  asked: Subject(Making),
  proposal: feed.Proposal,
  made: feed.Creation,
  profiles: List(String),
) -> home.Model {
  let projects =
    home.Projects(
      ..projects_with(
        process.new_subject(),
        fn() { feed.Heard([]) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      propose: fn(folder, deliver) {
        process.send(asked, Proposing(folder))
        deliver(proposal)
      },
      create: fn(folder, check, setup, profile, deliver) {
        process.send(asked, Creating(folder, check, setup, profile))
        deliver(made)
      },
    )

  opened(home.Start(..start_with(Some(projects)), profiles:))
}

fn drain_making(asked: Subject(Making)) -> List(Making) {
  case process.receive(asked, 0) {
    Ok(next) -> [next, ..drain_making(asked)]
    Error(Nil) -> []
  }
}

// A page that holds the capability and lists no project still draws the section,
// because it holds the button that makes the first one.
pub fn a_page_with_no_project_offers_to_make_one_test() {
  let asked = process.new_subject()
  let html =
    shown(making(asked, feed.Proposed(proposal_body()), feed.MakeFailed("no")))

  assert string.contains(html, "New project")
  assert string.contains(html, "No project yet.")
}

// A page with no capability, which is every member's and observer's page, has no
// button and draws no section.
pub fn a_page_without_the_capability_has_no_button_test() {
  assert !string.contains(shown(opened(start_with(None))), "New project")
}

// A press on a page with no capability opens nothing.
pub fn a_page_without_the_capability_ignores_the_press_test() {
  let model = run(opened(start_with(None)), home.ProjectCreationOpened)

  assert !string.contains(drawn(model), "Choose the folder")
}

// The whole path: choose a folder, read the proposal, confirm, see the project.
// Nothing is created before the confirmation, and the folder the page offers is
// the one the sessions it lists run in.
pub fn a_project_is_made_from_a_folder_and_its_proposal_test() {
  let asked = process.new_subject()
  let model =
    making(
      asked,
      feed.Proposed(proposal_body()),
      feed.Made("p-new", feed.SettingsHeld),
    )

  let model = run(model, home.ProjectCreationOpened)
  assert string.contains(drawn(model), "Choose the folder it is for.")
  assert string.contains(drawn(model), "/src/loom")
  assert drain_making(asked) == []

  let model = run(model, home.ProjectFolderChosen("/src/loom"))
  assert drain_making(asked) == [Proposing("/src/loom")]
  let html = drawn(model)
  assert string.contains(html, "make check")
  assert string.contains(
    html,
    "Proposed because the Makefile has a check target",
  )
  assert string.contains(html, "go.mod was present and not read")
  assert string.contains(html, "Nothing in the folder suggests one.")

  let model = run(model, home.ProjectConfirmed("make check", " ", None))
  assert drain_making(asked)
    == [Creating("/src/loom", Some("make check"), None, None)]
  assert string.contains(drawn(model), "Project created for /src/loom.")
  assert string.contains(drawn(model), "p-new")
}

// The form offers the configuration's profiles beside the default, sends the one
// chosen, and drops a name the page never offered. With no profiles there is
// nothing to choose and no select.
pub fn a_project_is_made_on_a_profile_the_page_offered_test() {
  let asked = process.new_subject()
  let page = fn(profiles) {
    making_with(
      asked,
      feed.Proposed(proposal_body()),
      feed.MakeFailed("not this time"),
      profiles,
    )
  }
  let reviewed = fn(model) {
    model
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
  }
  assert !string.contains(drawn(reviewed(page([]))), "Model profile")

  let model = reviewed(page(["codex", "gemini"]))
  assert string.contains(drawn(model), "Model profile")
  assert string.contains(drawn(model), "gemini")
  let _ = drain_making(asked)

  let forged = run(model, home.ProjectConfirmed("", "", Some("other")))
  assert drain_making(asked) == []
  assert forged == model

  // A refused creation comes back to the form with the choice still made.
  let refused = run(model, home.ProjectConfirmed("", "", Some("gemini")))
  assert drain_making(asked)
    == [Creating("/src/loom", None, None, Some("gemini"))]
  assert string.contains(drawn(refused), "not this time")
  assert string.contains(drawn(refused), "selected value=\"1\"")
}

// The folder text names a folder the owner may use only if the daemon says so,
// and a refusal sends the person back to choose, in the fixed words.
pub fn a_refused_folder_sends_the_owner_back_to_choose_test() {
  let asked = process.new_subject()
  let model =
    making(
      asked,
      feed.ProposalRefused(creations.OutsideHome),
      feed.MakeFailed(""),
    )
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/etc"))
  let html = drawn(model)

  assert string.contains(html, creations.reason_words(creations.OutsideHome))
  assert string.contains(html, "Choose the folder it is for.")
  assert drain_making(asked) == [Proposing("/etc")]
}

// A refused creation keeps what the owner typed, so a retry is not a retype.
pub fn a_refused_creation_keeps_the_typed_commands_test() {
  let asked = process.new_subject()
  let model =
    making(
      asked,
      feed.Proposed(proposal_body()),
      feed.MakeFailed("the workspace is not a directory"),
    )
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
    |> run(home.ProjectConfirmed("make verify", "make deps", None))
  let html = drawn(model)

  assert string.contains(html, "the workspace is not a directory")
  assert string.contains(html, "make verify")
  assert string.contains(html, "make deps")
  assert !string.contains(html, "Project created")
}

// A project that exists while its settings were refused is shown as made, with
// the daemon's sentence, because a retry would find the same project.
pub fn a_project_made_with_refused_settings_is_shown_as_made_test() {
  let asked = process.new_subject()
  let html =
    making(
      asked,
      feed.Proposed(proposal_body()),
      feed.Made("p-new", feed.SettingsRefused("project.check is not a command")),
    )
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
    |> run(home.ProjectConfirmed("make check", "", None))
    |> drawn

  assert string.contains(html, "Project created for /src/loom.")
  assert string.contains(
    html,
    "The settings were not stored: project.check is not a command",
  )
}

// A second press while the read or the creation is out asks nothing more.
pub fn a_repeated_press_asks_the_daemon_once_test() {
  let asked = process.new_subject()
  let model =
    making(
      asked,
      feed.Proposed(proposal_body()),
      feed.Made("p-new", feed.SettingsHeld),
    )
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
  let _ = drain_making(asked)

  // The step now holds a proposal; a confirmation moves it to Done, and a press
  // on Create after that finds no form to confirm.
  let model = run(model, home.ProjectConfirmed("make check", "", None))
  let _ = run(model, home.ProjectConfirmed("make check", "", None))

  assert list.length(drain_making(asked)) == 1
}

// Cancel returns to the page the owner came from.
pub fn cancel_returns_to_the_list_test() {
  let asked = process.new_subject()
  let html =
    making(asked, feed.Proposed(proposal_body()), feed.MakeFailed(""))
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectCreationClosed)
    |> drawn

  assert !string.contains(html, "Choose the folder it is for.")
  assert string.contains(html, "Projects")
}

// A folder that already has a project says so and stores nothing. The page goes
// back to the choice with the daemon's id and does not call the project made.
pub fn a_folder_that_has_a_project_is_not_called_created_test() {
  let asked = process.new_subject()
  let html =
    making(asked, feed.Proposed(proposal_body()), feed.Existing("p-old"))
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
    |> run(home.ProjectConfirmed("make check", "", None))
    |> drawn

  assert string.contains(html, "That folder already has a project, p-old.")
  assert !string.contains(html, "Project created")
}

// A folder whose project is archived says so, says that it was not started, and
// names the command that brings it back.
pub fn a_folder_whose_project_is_archived_names_the_restore_test() {
  let asked = process.new_subject()
  let html =
    making(asked, feed.Proposed(proposal_body()), feed.Archived("p-old"))
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
    |> run(home.ProjectConfirmed("make check", "", None))
    |> drawn

  assert string.contains(html, "p-old, is archived. It has not been started.")
  assert string.contains(html, "loom project restore")
  assert !string.contains(html, "Project created")
}

// An owner who cancels while the daemon is making the project still gets the
// project listed: the settled answer reads the boards again on whatever page the
// owner is on.
pub fn a_creation_settled_after_cancel_still_reads_the_boards_test() {
  let asked = process.new_subject()
  let reads = process.new_subject()
  let projects =
    home.Projects(
      ..projects_with(
        asked_unused(),
        fn() { feed.Heard([]) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      boards: fn(deliver) {
        process.send(reads, Nil)
        deliver(feed.Heard([]))
      },
      propose: fn(_, deliver) { deliver(feed.Proposed(proposal_body())) },
      create: fn(_, _, _, _, _) { Nil },
    )
  let _ = asked
  let model =
    opened(start_with(Some(projects)))
    |> run(home.ProjectCreationOpened)
    |> run(home.ProjectFolderChosen("/src/loom"))
    |> run(home.ProjectConfirmed("make check", "", None))
    |> run(home.ProjectCreationClosed)
  let _ = drain_reads(reads)

  let _ =
    run(
      model,
      home.ProjectCreateSettled("/src/loom", feed.Made("p", feed.SettingsHeld)),
    )
  assert list.length(drain_reads(reads)) == 1
}

fn asked_unused() -> Subject(Asked) {
  process.new_subject()
}

fn drain_reads(reads: Subject(Nil)) -> List(Nil) {
  case process.receive(reads, 0) {
    Ok(next) -> [next, ..drain_reads(reads)]
    Error(Nil) -> []
  }
}

// The Projects folder draws each waiting ticket once: in the section, and not
// again as a band of threads.
pub fn the_projects_folder_draws_a_waiting_ticket_once_test() {
  let html = shown(opened(serving(mixed()).0))
  let title = "newer question"

  assert at(html, title) < string.byte_size(html)
  let assert Ok(#(_, after_first)) = string.split_once(html, title)
  assert !string.contains(after_first, title)
}

// --- a project's page ----------------------------------------------------------

// What the page asked of the daemon from a project's page, in order.
type Paged {
  ReadSettings(project: String)
  Wrote(
    project: String,
    revision: Int,
    changes: List(#(String, option.Option(List(String)))),
    publish_to: option.Option(String),
  )
  Posted(project: String, request: String, text: String)
}

fn settings_body(revision: Int, check: String) -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(revision)),
    #("publish_url", json.String("https://github.com/o/n")),
    #(
      "settings",
      json.Array([
        json.Object([
          #("key", json.String("check")),
          #("value", json.Array([json.String(check)])),
          #("source", json.String("project")),
        ]),
        json.Object([
          #("key", json.String("max_workers")),
          #("value", json.Array([json.String("4")])),
          #("source", json.String("default")),
        ]),
      ]),
    ),
  ])
}

// A board with two tickets of the twenty-five the project holds, the router busy
// and two decisions: one opened a ticket, one was held.
fn routed_board() -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(7)),
    #("total", json.Int(25)),
    #(
      "tickets",
      json.Array([
        asking("t-ask", 9, "pick a database"),
        json.Object([
          #("id", json.String("t-work")),
          #("title", json.String("build the thing")),
          #("stage", json.String("working")),
          #("session", json.String("worker-2")),
          #("opened_ms", json.Int(100)),
          #("question", json.Null),
        ]),
      ]),
    ),
    #(
      "router",
      json.Object([
        #("phase", json.String("busy")),
        #("queued", json.Int(2)),
        #("offered", json.Int(1)),
      ]),
    ),
    #(
      "decisions",
      json.Array([
        json.Object([
          #("trigger", json.String("tr-1")),
          #("ticket", json.String("t-ask")),
          #("decision", json.String("accepted")),
          #("at_ms", json.Int(1000)),
          #("decider", json.String("jev")),
          #("model", json.String("jev-3")),
          #("probability", json.Int(9400)),
          #("reason", json.Null),
          #("agent", json.Null),
        ]),
        json.Object([
          #("trigger", json.String("tr-3")),
          #("ticket", json.Null),
          #("decision", json.String("ignored")),
          #("at_ms", json.Int(950)),
          #("decider", json.String("jev")),
          #("model", json.String("jev-3")),
          #("probability", json.Int(8000)),
          #("reason", json.String("a <b>thanks</b> message asks for no work")),
        ]),
        json.Object([
          #("trigger", json.String("tr-2")),
          #("decision", json.String("ignored")),
          #("at_ms", json.Int(900)),
          #("decider", json.String("model")),
          #("fallback", json.String("abstained")),
        ]),
      ]),
    ),
  ])
}

fn paging(asked: Subject(Paged)) -> home.Model {
  let projects =
    home.Projects(
      ..projects_with(
        asked_unused(),
        fn() { listed(routed_board()) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      settings: fn(project, deliver) {
        process.send(asked, ReadSettings(project))
        deliver(feed.SettingsHeard(settings_body(3, "make check")))
      },
      govern: fn(_, _, _) { Nil },
      set_settings: fn(project, revision, changes, publish_to, deliver) {
        process.send(asked, Wrote(project, revision, changes, publish_to))
        deliver(feed.SettingsStored(settings_body(revision + 1, "make verify")))
      },
      post: fn(project, request, text, deliver) {
        process.send(asked, Posted(project, request, text))
        deliver(feed.Posted("tr-9"))
      },
    )

  run(opened(start_with(Some(projects))), home.ProjectOpened("p1"))
}

fn drain_paged(asked: Subject(Paged)) -> List(Paged) {
  case process.receive(asked, 0) {
    Ok(next) -> [next, ..drain_paged(asked)]
    Error(Nil) -> []
  }
}

// The page shows the router's state, what it decided, the tickets by stage with
// their workers, how many of the project's tickets it shows, and the settings in
// force with where each came from.
pub fn a_project_page_shows_the_router_its_decisions_and_the_tickets_test() {
  let asked = process.new_subject()
  let page = paging(asked)
  let html =
    drawn(page)
    <> drawn(run(page, home.ProjectPaneChosen(project_page.Activity)))

  assert drain_paged(asked) == [ReadSettings("p1")]
  assert string.contains(
    html,
    "The router is deciding on 1, and 2 requests wait for it.",
  )
  assert string.contains(html, "Opened a ticket, decided by Jev (jev-3, 94%)")
  assert string.contains(
    html,
    "Ignored, decided by the router, which Jev left: abstained",
  )
  assert string.contains(html, "Waiting on you · 1")
  assert string.contains(html, "Showing 2 of 25 tickets.")

  // The list shows the ticket's title and never its raw id.
  assert string.contains(html, "pick a database")
  assert !string.contains(html, ">t-ask<")
}

// Leaving a project's page leaves its selected ticket behind: the inbox must not
// draw that ticket's pane with no row chosen, which on a phone would cover the
// list. Every way off the page goes through the one place that clears it.
pub fn a_folder_press_leaves_the_project_pages_ticket_behind_no_more_test() {
  let #(start, _) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))

  // On the page the ticket's pane covers the list on a phone.
  assert string.contains(drawn(model), "inbox-reading-pressed")

  // Everything is the folder where the inbox's reading pane is drawn, so a
  // leaked thread would be drawn there.
  let inbox = run(model, home.FolderPicked(inbox_rule.Everything))
  assert !string.contains(drawn(inbox), "inbox-reading-pressed")
  assert !string.contains(drawn(inbox), "The worker&#39;s question")
}

// The same for the list: it is left and the inbox is then shown, which is where
// a leaked thread would be drawn.
pub fn the_list_then_the_inbox_shows_no_leaked_ticket_test() {
  let #(start, _) = serving(board_body(12, [asking("t-ask", 9, "pick")]))
  let model = run(opened(start), home.ProjectTicketOpened("p1", "t-ask"))

  let list = run(run(model, home.ShowingList), home.ShowingInbox)
  assert !string.contains(drawn(list), "inbox-reading-pressed")
  assert !string.contains(drawn(list), "The worker&#39;s question")
}

// The header is the project's folder name, with the whole path as a quiet line
// of text and never as an attribute.
pub fn the_header_shows_the_folder_name_and_the_path_as_text_test() {
  let model = paging(process.new_subject())
  assert string.contains(drawn(model), "<h2 class=\"project-name\">loom</h2>")

  // The path is a line of the settings, which the header's menu opens.
  let html = drawn(run(model, home.ProjectPaneChosen(project_page.Settings)))
  assert string.contains(html, "<p class=\"project-path\">/src/loom</p>")
  assert !string.contains(html, "=\"/src/loom\"")
}

// A row shows a worker's label only when it is not a placeholder: with none, the
// chip is all the row says after its title, and a real label follows it.
pub fn a_row_shows_a_worker_label_only_when_it_is_worth_showing_test() {
  let html = drawn(paging(process.new_subject()))

  // The only listed worker is named "the worker", and the other has no row.
  assert !string.contains(html, "worker answer")
  assert !string.contains(html, "worker working")
  assert !string.contains(html, "no worker yet")

  let projects =
    projects_with(
      process.new_subject(),
      fn() { listed(routed_board()) },
      fn(_, _) { feed.TicketGone },
      fn(_, _, _, _) { feed.Recorded },
    )
  let start =
    home.Start(..start_with(Some(projects)), sessions: fn(deliver) {
      deliver(
        home.Listed([
          Entry(
            id: "worker-1",
            name: "builder-7",
            workspace: "/src/loom",
            created_at: 100_000,
            residency: Live,
            subtitle: None,
            role: None,
            project: None,
            executor: None,
            standing: sessions.Ordinary,
          ),
        ]),
      )
    })
  let named = drawn(run(opened(start), home.ProjectOpened("p1")))

  assert string.contains(named, " · builder-7</span>")
}

// The activity pane names the ticket each decision opened by its title and says
// the reason the decider gave, as text. A time follows a space: "5m ago".
pub fn activity_rows_name_their_ticket_and_reason_test() {
  let asked = process.new_subject()
  let html =
    drawn(run(paging(asked), home.ProjectPaneChosen(project_page.Activity)))

  assert string.contains(html, "Ticket: ")
  assert string.contains(html, ">pick a database<")
  assert string.contains(
    html,
    "Reason: a &lt;b&gt;thanks&lt;/b&gt; message asks for no work",
  )
  assert !string.contains(html, "<b>thanks</b>")
  assert string.contains(html, "ago")
  assert !string.contains(html, "1h<")
}

// One form holds the settings, and each field says where its value comes from
// beside its label.
pub fn the_settings_form_shows_each_fields_source_test() {
  let asked = process.new_subject()
  let html =
    drawn(run(paging(asked), home.ProjectPaneChosen(project_page.Settings)))

  assert string.contains(
    html,
    ">make check</textarea><p class=\"settings-source\">set for this project</p>",
  )
  assert string.contains(html, ">Most workers at once</p>")
  assert string.contains(html, ">the default</p>")
  assert string.contains(html, ">make check</textarea>")
  assert !string.contains(html, "Settings saved.")
}

// The notice after a write says only what happened.
pub fn the_saved_notice_does_not_promise_a_reread_test() {
  let asked = process.new_subject()
  let model = run(paging(asked), home.ProjectPaneChosen(project_page.Settings))
  let saved =
    drawn(run(
      model,
      home.ProjectSettingsSaved(project_page.Form(
        "make verify",
        "",
        "4",
        "",
        "",
      )),
    ))

  assert string.contains(saved, "Settings saved.")
  assert !string.contains(saved, "They are read again")

  let page =
    project_page.settings_settled(
      project_page.open("p1", 1),
      feed.SettingsStored(json.String("garbage")),
    )
  assert page.notice
    == Some(project_page.Told(
      "Settings saved. The reply could not be read, so the form shows what it held before.",
    ))
}

// A first read of the settings that told nothing is asked again with the next
// board read, and a page that holds its settings does not ask again.
pub fn unread_settings_are_read_with_the_next_board_test() {
  let asked = process.new_subject()
  let first_unread = process.new_subject()
  process.send(first_unread, Nil)

  let projects =
    home.Projects(
      ..projects_with(
        asked_unused(),
        fn() { listed(routed_board()) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      settings: fn(project, deliver) {
        process.send(asked, ReadSettings(project))

        // The first read is slow and tells nothing; later ones answer.
        case process.receive(first_unread, 0) {
          Ok(Nil) -> deliver(feed.SettingsUnread)
          Error(Nil) ->
            deliver(feed.SettingsHeard(settings_body(3, "make check")))
        }
      },
    )
  let model =
    run(
      run(opened(start_with(Some(projects))), home.ProjectOpened("p1")),
      home.ProjectPaneChosen(project_page.Settings),
    )
  assert string.contains(drawn(model), "The settings have not been read.")
  assert drain_paged(asked) == [ReadSettings("p1")]

  let newer = board_with_ticket_only("t-ask", 8)
  let refreshed =
    run(model, home.BoardsRead(home.board_reads(model), listed(newer)))
  assert string.contains(drawn(refreshed), ">make check</textarea>")
  assert drain_paged(asked) == [ReadSettings("p1")]

  let again =
    run(
      refreshed,
      home.BoardsRead(
        home.board_reads(refreshed),
        listed(board_with_ticket_only("t-ask", 9)),
      ),
    )
  assert string.contains(drawn(again), ">make check</textarea>")
  assert drain_paged(asked) == []
}

// Selecting a ticket survives a board refresh, and a ticket the new board no
// longer holds is said in words.
pub fn the_selected_ticket_survives_a_board_refresh_test() {
  let asked = process.new_subject()
  let model =
    run(paging(asked), home.ProjectPaneChosen(project_page.Ticket("t-ask")))
  let newer = board_with_ticket_only("t-ask", 8)
  let refreshed =
    run(model, home.BoardsRead(home.board_reads(model), listed(newer)))

  assert string.contains(drawn(refreshed), "project-showing-side")
  assert string.contains(drawn(refreshed), "pick a database")

  let gone =
    run(
      refreshed,
      home.BoardsRead(
        home.board_reads(refreshed),
        listed(board_with_ticket_only("t-other", 9)),
      ),
    )
  assert string.contains(drawn(gone), "This ticket is not on the board.")
}

fn board_with_ticket_only(id: String, revision: Int) -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(revision)),
    #("total", json.Int(1)),
    #("tickets", json.Array([asking(id, 9, "pick a database")])),
  ])
}

// A request goes to the router under a request id the page counts, once.
pub fn a_request_is_posted_to_the_router_once_test() {
  let asked = process.new_subject()
  let model = paging(asked)
  let _ = drain_paged(asked)

  let model = run(model, home.ProjectRequested(" fix the flaky test "))
  assert drain_paged(asked)
    == [Posted("p1", "web-p1-7400000-0", "fix the flaky test")]
  assert string.contains(drawn(model), "Request sent to the router.")

  let _ = run(model, home.ProjectRequested("   "))
  assert drain_paged(asked) == []
}

// A form that changes nothing writes nothing; one that changes the check writes
// that key at the revision read, and the stored settings are drawn.
pub fn the_settings_form_writes_only_what_changed_test() {
  let asked = process.new_subject()
  let model = run(paging(asked), home.ProjectPaneChosen(project_page.Settings))
  let _ = drain_paged(asked)

  let unchanged =
    run(
      model,
      home.ProjectSettingsSaved(project_page.Form("make check", "", "4", "", "")),
    )
  assert drain_paged(asked) == []
  assert string.contains(drawn(unchanged), "Nothing changed.")

  let saved =
    run(
      model,
      home.ProjectSettingsSaved(project_page.Form(
        "make verify",
        "",
        "4",
        "",
        "",
      )),
    )
  assert drain_paged(asked)
    == [Wrote("p1", 3, [#("check", Some(["make verify"]))], None)]
  assert string.contains(drawn(saved), "Settings saved.")
  assert string.contains(drawn(saved), ">make verify</textarea>")
}

// Turning publishing on names the URL the settings showed.
pub fn publishing_on_names_the_url_in_the_write_test() {
  let asked = process.new_subject()
  let model = paging(asked)
  let _ = drain_paged(asked)

  let _ = run(model, home.ProjectPublishChosen(project_page.PublishOn))
  assert drain_paged(asked)
    == [
      Wrote(
        "p1",
        3,
        [#("publish", Some(["pull_request"]))],
        Some("https://github.com/o/n"),
      ),
    ]
}

// A page that holds no such project opens nothing.
pub fn a_project_the_page_does_not_hold_opens_nothing_test() {
  let asked = process.new_subject()
  let model = paging(asked)
  let _ = drain_paged(asked)

  let after = run(model, home.ProjectOpened("p-gone"))
  assert after == model
}

// --- a project's rules from its page ---------------------------------------------

fn ruled_board() -> json.JsonValue {
  ruled_with(30, [])
}

// The same board with `ci` holding `labelled` labels and one more rule, as `ci`
// is, for each name in `others`.
fn ruled_with(labelled: Int, others: List(String)) -> json.JsonValue {
  ruled_at(3, labelled, others)
}

// The same board at a given revision.
fn ruled_at(
  revision: Int,
  labelled: Int,
  others: List(String),
) -> json.JsonValue {
  let rule_of = fn(name) {
    json.Object([
      #("name", json.String(name)),
      #("mode", json.String("observe")),
      #(
        "verdict",
        json.Object([
          #("state", json.String("none")),
          #("words", json.String("No verdict yet.")),
          #("labelled", json.Int(labelled)),
          #("needed", json.Int(30)),
        ]),
      ),
    ])
  }
  let rules = list.map(["ci", ..others], rule_of)
  let would =
    json.Object([
      #("trigger", json.String("gh-c-5")),
      #("rule", json.String("ci")),
      #("actor", json.String("mallory")),
      #("text", json.String("bump <script>alert(1)</script>")),
      #("link", json.String("https://github.com/o/r/issues/5")),
    ])
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(revision)),
    #("total", json.Int(1)),
    #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
    #("would_have_done", json.Array([would])),
    #(
      "sources",
      json.Array([
        json.Object([
          #("source", json.String("github")),
          #("rules", json.Array(rules)),
        ]),
      ]),
    ),
  ])
}

// Settings that turn the GitHub source on, name two logins, turn one preset on
// and publish (or not), with the catalogue of presets.
fn sourced_settings(publish: String) -> json.JsonValue {
  let setting = fn(key, value) {
    json.Object([
      #("key", json.String(key)),
      #("value", json.Array(list.map(value, json.String))),
      #("source", json.String("project")),
    ])
  }

  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(3)),
    #("publish_url", json.String("https://github.com/o/n")),
    #(
      "settings",
      json.Array([
        setting("github", ["on"]),
        setting("github_allow", ["alice", "bob"]),
        setting("presets", ["failed-checks"]),
        setting("publish", [publish]),
      ]),
    ),
    #(
      "presets",
      json.Array([
        json.Object([
          #("id", json.String("failed-checks")),
          #("title", json.String("Failed checks")),
          #("says", json.String("a failing check")),
        ]),
      ]),
    ),
  ])
}

// The page on its Settings pane with the given board and settings, answering a
// rule's control with `answer`.
fn sourcing(
  board: json.JsonValue,
  settings: json.JsonValue,
  asked: Subject(Governed),
  answer: feed.Governed,
) -> home.Model {
  let projects =
    home.Projects(
      ..projects_with(
        asked_unused(),
        fn() { listed(board) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      settings: fn(_, deliver) { deliver(feed.SettingsHeard(settings)) },
      govern: fn(project, request, deliver) {
        process.send(asked, Governing(project, request))
        deliver(answer)
      },
    )

  run(
    run(opened(start_with(Some(projects))), home.ProjectOpened("p1")),
    home.ProjectPaneChosen(project_page.Settings),
  )
}

// Publishing draws only the button that changes the state in force.
pub fn publishing_draws_only_the_change_from_the_current_state_test() {
  let asked = process.new_subject()
  let on =
    drawn(sourcing(
      ruled_board(),
      sourced_settings("pull_request"),
      asked,
      feed.Governed(json.Object([])),
    ))
  assert string.contains(on, "Turn publishing off")
  assert !string.contains(on, "Turn publishing on")

  let off =
    drawn(sourcing(
      ruled_board(),
      sourced_settings("off"),
      asked,
      feed.Governed(json.Object([])),
    ))
  assert string.contains(off, "Turn publishing on")
  assert !string.contains(off, "Turn publishing off")
}

// The allow list has a short label, its explanation as hint text, and the
// current logins as the field's value.
pub fn the_allow_list_shows_its_current_logins_under_a_short_label_test() {
  let html =
    drawn(sourcing(
      ruled_board(),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))

  assert string.contains(html, ">Allowed logins<")
  assert string.contains(html, "value=\"alice bob\"")
  assert string.contains(html, "<p class=\"inbox-hint\">Logins whose issues")
}

// A preset that is on and has no rule on the board yet says it is starting in
// observe, and says nothing once the board lists the rule.
pub fn a_preset_that_is_on_says_it_is_starting_until_its_rule_lands_test() {
  let pending =
    drawn(sourcing(
      ruled_board(),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))
  assert string.contains(pending, "failed-checks: starting in observe")

  let landed =
    drawn(sourcing(
      ruled_with(30, ["failed-checks"]),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))
  assert !string.contains(landed, "starting in observe")
}

// With nothing labelled no verdict is offered, and the row says to label first;
// with some, the confirmation states the count.
pub fn no_verdict_is_offered_before_anything_is_labelled_test() {
  let none =
    drawn(sourcing(
      ruled_with(0, []),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))
  assert string.contains(none, "Label triggers first")
  assert !string.contains(none, "Run a live verdict")
  assert !string.contains(none, "0 model calls")

  let some =
    drawn(sourcing(
      ruled_with(30, []),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))
  assert string.contains(some, "Run a live verdict")
  assert !string.contains(some, "Label triggers first")
}

// The refusal of auto is drawn beside its rule, below the settings and not above
// them, and stays through a redraw until the person acts on that rule again.
pub fn a_refusal_stays_beside_its_rule_until_the_rule_is_acted_on_test() {
  let words = "ci has no passing live verdict, so it cannot run on its own"
  let asked = process.new_subject()
  let model =
    sourcing(
      ruled_board(),
      sourced_settings("off"),
      asked,
      feed.GovernDeclined("bad_request", words),
    )
  let refused = run(model, home.ProjectGoverning(feed.SetMode("ci", "auto")))
  let html = drawn(refused)

  assert string.contains(html, words)
  assert at(html, words) > at(html, ">Publishing</h3>")
  assert at(html, words) > at(html, "Set to auto")

  // A new board does not take it away.
  let newer = ruled_at(4, 30, ["other"])
  let after =
    run(refused, home.BoardsRead(home.board_reads(refused), listed(newer)))
  assert string.contains(drawn(after), words)

  // Acting on the rule again asks the daemon again; the page's own rules for
  // clearing the note are pinned in `project_page_test`.
  assert drain_governed(asked) == [Governing("p1", feed.SetMode("ci", "auto"))]
}

// A read of a rule's triggers that finds none says why next to the control.
pub fn nothing_to_label_says_why_next_to_the_control_test() {
  let empty =
    json.Object([
      #("rule", json.String("ci")),
      #("labelled", json.Int(0)),
      #("needed", json.Int(30)),
      #("triggers", json.Array([])),
    ])
  let model =
    sourcing(
      ruled_with(0, []),
      sourced_settings("off"),
      process.new_subject(),
      feed.Governed(empty),
    )
  let html = drawn(run(model, home.ProjectGoverning(feed.ReadLabels("ci"))))

  assert string.contains(
    html,
    "No triggers have arrived from the source yet, so there is nothing to label.",
  )
}

type Governed {
  Governing(project: String, request: feed.Governance)
}

fn governing(asked: Subject(Governed), answer: feed.Governed) -> home.Model {
  let projects =
    home.Projects(
      ..projects_with(
        asked_unused(),
        fn() { listed(ruled_board()) },
        fn(_, _) { feed.TicketGone },
        fn(_, _, _, _) { feed.Recorded },
      ),
      settings: fn(_, deliver) {
        deliver(feed.SettingsHeard(settings_body(3, "make check")))
      },
      govern: fn(project, request, deliver) {
        process.send(asked, Governing(project, request))
        deliver(answer)
      },
    )

  run(
    run(opened(start_with(Some(projects))), home.ProjectOpened("p1")),
    home.ProjectPaneChosen(project_page.Settings),
  )
}

fn drain_governed(asked: Subject(Governed)) -> List(Governed) {
  case process.receive(asked, 0) {
    Ok(next) -> [next, ..drain_governed(asked)]
    Error(Nil) -> []
  }
}

// What observe would have done is drawn as escaped text with its address as text,
// and each message can be labelled from the page.
pub fn the_page_lists_what_observe_would_have_done_and_labels_it_test() {
  let asked = process.new_subject()
  let model = governing(asked, feed.Governed(json.Object([])))
  let html = drawn(model)

  assert string.contains(html, "WOULD HAVE DONE (observe)")
  assert string.contains(html, "https://github.com/o/r/issues/5")
  assert !string.contains(html, "<script>alert(1)")
  assert !string.contains(html, "href=\"https://github.com/o/r/issues/5\"")

  let _ = run(model, home.ProjectGoverning(feed.Label("gh-c-5", "accept")))
  assert drain_governed(asked)
    == [Governing("p1", feed.Label("gh-c-5", "accept"))]
}

// Two tickets that change one file are drawn above the tickets, each a way to
// its own page. The title and the file name are a worker's words, so they are
// escaped text.
pub fn the_page_flags_tickets_that_change_the_same_files_test() {
  let party = fn(id, title) {
    json.Object([#("id", json.String(id)), #("title", json.String(title))])
  }
  let board =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(3)),
      #("total", json.Int(1)),
      #("tickets", json.Array([ticket("t-1", "working", 1, "quiet")])),
      #(
        "overlaps",
        json.Object([
          #(
            "pairs",
            json.Array([
              json.Object([
                #(
                  "tickets",
                  json.Array([party("t-1", "<b>Login"), party("t-2", "Logout")]),
                ),
                #("files", json.Array([json.String("<i>auth.gleam")])),
                #("file_count", json.Int(1)),
                #("merge", json.String("conflict")),
              ]),
            ]),
          ),
          #("total", json.Int(1)),
          #("unread", json.Int(1)),
        ]),
      ),
    ])
  let page = fn(document) {
    run(
      opened(
        start_with(
          Some(
            projects_with(
              asked_unused(),
              fn() { listed(document) },
              fn(_, _) { feed.TicketGone },
              fn(_, _, _, _) { feed.Recorded },
            ),
          ),
        ),
      ),
      home.ProjectOpened("p1"),
    )
    |> drawn
  }
  let html = page(board)

  assert string.contains(html, "SAME FILES")
  assert string.contains(html, "&lt;b&gt;Login</button>")

  // The other ticket is past the board's first page, so it is only named.
  assert string.contains(html, "<span>Logout</span>")
  assert string.contains(
    html,
    "Conflict when merged. Both change &lt;i&gt;auth.gleam.",
  )
  assert string.contains(html, "1 ticket could not be compared")
  assert !string.contains(page(ruled_board()), "SAME FILES")
}

// A live verdict is two presses: the first states the number of model calls and
// sends nothing, a confirmation for another rule sends nothing, and the second
// sends it once.
pub fn a_live_verdict_states_its_cost_and_is_sent_only_when_confirmed_test() {
  let asked = process.new_subject()
  let model = governing(asked, feed.Governed(json.Object([])))

  // Without the first press, a verdict is not sent.
  let _ = run(model, home.ProjectGoverning(feed.Verdict("ci")))
  assert drain_governed(asked) == []

  let asking = run(model, home.ProjectVerdictAsked("ci"))
  assert drain_governed(asked) == []
  assert string.contains(
    drawn(asking),
    "A live verdict on ci asks the router&#39;s model about each of the 30 triggers you labelled, three times each: about 90 model calls. Run it?",
  )

  // A confirmation for a rule the page did not ask about sends nothing.
  let _ = run(asking, home.ProjectGoverning(feed.Verdict("other")))
  assert drain_governed(asked) == []

  // Declining puts the question away and sends nothing.
  let kept = run(asking, home.ProjectVerdictKept)
  assert !string.contains(drawn(kept), "Run it?")
  assert drain_governed(asked) == []

  let _ = run(asking, home.ProjectGoverning(feed.Verdict("ci")))
  assert drain_governed(asked) == [Governing("p1", feed.Verdict("ci"))]
}

// A refusal of auto is shown in the daemon's own sentence, and the mode request
// is the one word the button names.
pub fn the_daemons_refusal_of_auto_is_shown_plainly_test() {
  let asked = process.new_subject()
  let model =
    governing(
      asked,
      feed.GovernDeclined(
        "bad_request",
        "ci has no passing live verdict, so it cannot run on its own",
      ),
    )
  let refused = run(model, home.ProjectGoverning(feed.SetMode("ci", "auto")))

  assert drain_governed(asked) == [Governing("p1", feed.SetMode("ci", "auto"))]
  assert string.contains(
    drawn(refused),
    "ci has no passing live verdict, so it cannot run on its own",
  )
}

// A waiting reply is on the project's own pane, whole and as text, and each
// button rules on it by its key.
pub fn a_waiting_reply_is_shown_whole_and_ruled_on_by_its_key_test() {
  let asked = process.new_subject()
  let board =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(4)),
      #("total", json.Int(0)),
      #("tickets", json.Array([])),
      #(
        "held",
        json.Array([
          json.Object([
            #("key", json.String("k1")),
            #("to", json.String("#12")),
            #("purpose", json.String("clarify")),
            #("text", json.String("Which <img src=x> one?")),
          ]),
        ]),
      ),
    ])
  let page =
    sourcing(
      board,
      sourced_settings("pull_request"),
      asked,
      feed.Governed(json.Object([])),
    )
  let waiting = drawn(run(page, home.ProjectPaneChosen(project_page.Threads)))
  assert string.contains(waiting, "REPLIES TO SEND")
  assert string.contains(waiting, "Asks a question on #12")
  assert string.contains(waiting, "Which &lt;img src=x&gt; one?")

  let sent =
    run(page, home.ProjectGoverning(feed.SettleReply("k1", project_held.Send)))
  assert drain_governed(asked)
    == [Governing("p1", feed.SettleReply("k1", project_held.Send))]
  assert string.contains(drawn(sent), "The reply is on its way.")
}

// A proposed setting is on the project's own pane with the value it would replace,
// and a note is under the settings with the owner's words. All of it is text.
pub fn a_proposed_setting_and_a_note_are_shown_whole_test() {
  let asked = process.new_subject()
  let board =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(4)),
      #("total", json.Int(0)),
      #("tickets", json.Array([])),
      #(
        "proposals",
        json.Array([
          json.Object([
            #("id", json.String("s-4")),
            #("setting", json.String("check")),
            #("value", json.String("make <img src=x>")),
            #("now", json.String("make lint")),
            #("reason", json.String("CI runs it.")),
          ]),
        ]),
      ),
      #(
        "notes",
        json.Array([
          json.Object([
            #("id", json.String("m-2")),
            #("text", json.String("Releases go out on <b>Fridays</b>.")),
            #("owner_said", json.String("we ship fridays")),
          ]),
        ]),
      ),
      #(
        "reminders",
        json.Array([
          json.Object([
            #("id", json.String("r-3")),
            #("text", json.String("Read <i>CI</i>.")),
            #("in_minutes", json.Int(180)),
            #("by", json.String("owner")),
          ]),
        ]),
      ),
    ])
  let page =
    sourcing(
      board,
      sourced_settings("pull_request"),
      asked,
      feed.Governed(json.Object([])),
    )
  let shown =
    drawn(run(page, home.ProjectPaneChosen(project_page.Threads)))
    <> drawn(run(page, home.ProjectPaneChosen(project_page.Settings)))
  assert string.contains(shown, "PROPOSED SETTINGS")
  assert string.contains(shown, "make lint")
  assert string.contains(shown, "make &lt;img src=x&gt;")
  assert string.contains(shown, "WHAT THE ROUTER REMEMBERS")
  assert string.contains(
    shown,
    "Releases go out on &lt;b&gt;Fridays&lt;/b&gt;.",
  )
  assert string.contains(shown, "we ship fridays")

  let approve = feed.SettleProposal("s-4", project_notebook.Approve)
  let approved = run(page, home.ProjectGoverning(approve))
  assert drain_governed(asked) == [Governing("p1", approve)]
  let forget = feed.DropNote("m-2")
  let _ = run(approved, home.ProjectGoverning(forget))
  assert drain_governed(asked) == [Governing("p1", forget)]

  assert string.contains(shown, "Read &lt;i&gt;CI&lt;/i&gt;.")
  assert string.contains(shown, "in 3 hours, set by you")
  let cancel = feed.DropReminder("r-3")
  let _ = run(approved, home.ProjectGoverning(cancel))
  assert drain_governed(asked) == [Governing("p1", cancel)]
}

// The settings say that every reply waits until the owner changes it.
pub fn the_source_settings_offer_the_replies_switch_test() {
  let page =
    drawn(sourcing(
      ruled_board(),
      sourced_settings("pull_request"),
      process.new_subject(),
      feed.Governed(json.Object([])),
    ))
  assert string.contains(page, "Every reply waits for you to send it.")
  assert string.contains(page, "Send replies to the list")
}

// A project page over a daemon that serves hostile words for its name, its
// instructions and a shared file. Each file read is told to the returned
// subject.
fn placed() -> #(home.Model, Subject(String)) {
  let reads = process.new_subject()
  let #(start, _) = serving(mixed())
  let assert Some(projects) = start.projects as "the fixture serves projects"
  let place =
    home.Place(
      ..place_fixture.silent(),
      record: fn(_, deliver) {
        deliver(
          feed.RecordHeard(
            json.Object([
              #("revision", json.Int(2)),
              #("name", json.String("<b>Loom</b>")),
              #("instructions", json.String("</textarea><script>x</script>")),
            ]),
          ),
        )
      },
      files: fn(_, deliver) {
        deliver(
          feed.FilesHeard(
            json.Object([
              #(
                "files",
                json.Array([
                  json.Object([
                    #("name", json.String("plan.txt")),
                    #("size", json.Int(3)),
                  ]),
                ]),
              ),
            ]),
          ),
        )
      },
      file: fn(_, name, deliver) {
        process.send(reads, name)
        deliver(feed.FileText("<img src=x onerror=alert(1)>"))
      },
    )
  let start =
    home.Start(..start, projects: Some(home.Projects(..projects, place: place)))

  #(run(opened(start), home.ProjectOpened("p1")), reads)
}

pub fn the_context_and_a_file_are_drawn_as_text_test() {
  let #(model, reads) = placed()
  let context = run(model, home.ProjectPaneChosen(project_page.Context))
  let html = drawn(context)

  assert string.contains(html, "&lt;b&gt;Loom")
  assert string.contains(html, "plan.txt")
  assert !string.contains(html, "<b>Loom")
  assert !string.contains(html, "<script>x")

  let html =
    drawn(run(context, home.ProjectActed(project_page.FileOpened("plan.txt"))))

  assert process.receive(reads, 0) == Ok("plan.txt")
  assert string.contains(html, "&lt;img src=x")
  assert !string.contains(html, "<img src=x")
}

pub fn a_file_the_daemon_did_not_list_is_never_read_test() {
  let #(model, reads) = placed()
  let _ =
    run(model, home.ProjectActed(project_page.FileOpened("../../etc/passwd")))

  assert process.receive(reads, 0) == Error(Nil)
}

pub fn a_comment_goes_to_the_project_quoting_the_passage_test() {
  let #(model, _) = placed()
  let viewing =
    run(model, home.ProjectActed(project_page.FileOpened("plan.txt")))
  let writing = run(viewing, home.ProjectActed(project_page.PassagePicked(0)))
  let html = drawn(writing)

  assert string.contains(html, "Goes to &lt;b&gt;Loom")
  assert string.contains(html, "name=\"comment\"")

  // The fixture refuses every post, so the comment says it did not go and
  // offers to send again.
  let html =
    drawn(run(writing, home.ProjectActed(project_page.Commented("why?"))))

  assert string.contains(html, "The daemon did not take that request.")
  assert string.contains(html, "Send Again")
}

// --- the project-first home ---------------------------------------------------

// The page as a browser first finds it: nobody has pressed anything, and the
// activity read answers, so the first round closes and decides the centre.
fn landed(start: home.Start) -> home.Model {
  let quiet = home.Start(..start, activity: fn(_, deliver) { deliver([]) })

  run(home.new(quiet), home.TimerReady(process.new_subject()))
}

// An owner with a project opens on the list of projects, which says what waits
// and offers each waiting ticket, and the rail leads with the project.
pub fn an_owner_with_a_project_lands_on_the_projects_test() {
  let html = drawn(landed(serving(mixed()).0))

  assert string.contains(html, "<h1>Projects</h1>")
  assert string.contains(html, "class=\"project-row-open\"")
  assert string.contains(html, "mark mark-needs")
  assert at(html, "rail-projects") < at(html, "aria-label=\"Inbox folders\"")
  assert !string.contains(html, "<span class=\"nm\">Projects</span>")
}

// The way back from a project's page is the list of projects, even for a person
// who reached the project from the inbox, and the rail's heading leads there
// from anywhere.
pub fn the_projects_are_one_press_from_a_project_and_from_the_inbox_test() {
  let inbox = run(landed(serving(mixed()).0), home.ShowingInbox)
  assert string.contains(drawn(inbox), "<h1>Waiting</h1>")
  assert string.contains(drawn(inbox), "class=\"waiting-filter\"")

  let inside = run(inbox, home.ProjectOpened("p1"))
  assert string.contains(drawn(inside), "<h1>Project</h1>")

  let back = run(inside, home.ProjectPageClosed)
  assert string.contains(drawn(back), "<h1>Projects</h1>")

  let again = run(inbox, home.ShowingProjects)
  assert string.contains(drawn(again), "<h1>Projects</h1>")
}

// With no project the page lands as it did: no list of projects, no section in
// the rail, and a press for the list does nothing.
pub fn an_owner_with_no_project_keeps_the_old_landing_test() {
  let none =
    projects_with(
      process.new_subject(),
      fn() { feed.Heard([]) },
      fn(_, _) { feed.TicketGone },
      fn(_, _, _, _) { feed.Recorded },
    )
  let model = landed(start_with(Some(none)))
  let html = drawn(model)

  assert !string.contains(html, "projects-home")
  assert !string.contains(html, "rail-projects")
  assert drawn(run(model, home.ShowingProjects)) == html
}

// The list of projects is ordered by need, holds one count, on "Waiting", and no
// folder paths.
pub fn the_projects_screen_counts_once_and_says_what_waits_test() {
  let model = landed(serving(mixed()).0)
  let html = drawn(model)

  assert string.contains(html, "class=\"projects-waiting\"")
  assert !string.contains(html, "need-pill")
  assert !string.contains(html, "need you")
  assert !string.contains(html, "project-path")
}

// A page whose conversation holds one post with the router's mark, and whose
// place tells each reaction it was asked for and answers `write`.
fn reacting(
  write: feed.PlaceWrite,
) -> #(home.Model, Subject(#(String, String, project_reactions.Change))) {
  let asked = process.new_subject()
  let #(start, _) = serving(mixed())
  let assert Some(projects) = start.projects as "the fixture serves projects"
  let place =
    home.Place(
      ..place_fixture.silent(),
      conversation: fn(_, _, deliver) {
        deliver(
          feed.ConversationHeard(
            json.Object([
              #(
                "entries",
                json.Array([
                  json.Object([
                    #("kind", json.String("post")),
                    #("seq", json.Int(4)),
                    #("text", json.String("do it")),
                    #(
                      "reactions",
                      json.Array([
                        json.Object([
                          #("emoji", json.String("<")),
                          #("by", json.Array([json.String("router")])),
                        ]),
                        json.Object([
                          #("emoji", json.String("<b>")),
                          #("by", json.Array([json.String("router")])),
                        ]),
                      ]),
                    ),
                  ]),
                ]),
              ),
            ]),
          ),
        )
      },
      react: fn(_, target, emoji, change, deliver) {
        process.send(asked, #(target, emoji, change))
        deliver(write)
      },
    )
  let start =
    home.Start(..start, projects: Some(home.Projects(..projects, place: place)))

  #(run(opened(start), home.ProjectOpened("p1")), asked)
}

fn press(model: home.Model, change: project_reactions.Change) -> home.Model {
  run(model, home.ReactionChosen("p1", "line:4", "👍", change))
}

pub fn a_reaction_is_sent_and_shown_once_the_daemon_takes_it_test() {
  let #(model, asked) = reacting(feed.Written)
  let before = drawn(model)

  // What an agent left is text, and a mark longer than one character is not
  // drawn at all. The picker offers the fixed row.
  assert string.contains(before, "&lt;")
  assert !string.contains(before, "&lt;b&gt;")
  assert !string.contains(before, "<b></span>")
  assert string.contains(before, "aria-label=\"Add a reaction\"")

  let after = press(model, project_reactions.Add)
  assert process.receive(asked, 0)
    == Ok(#("line:4", "👍", project_reactions.Add))
  assert string.contains(drawn(after), "react-chip react-mine")

  let back = press(after, project_reactions.Remove)
  assert process.receive(asked, 0)
    == Ok(#("line:4", "👍", project_reactions.Remove))
  assert !string.contains(drawn(back), "react-chip react-mine")
}

pub fn a_questions_recommended_answer_says_so_test() {
  let #(start, _) = serving(mixed())
  let assert Some(projects) = start.projects as "the fixture serves projects"
  let asking =
    json.Object([
      #("kind", json.String("message")),
      #("seq", json.Int(7)),
      #("text", json.String("Which way?")),
      #("asks", json.Bool(True)),
      #("open", json.Bool(True)),
      #("options", json.Array([json.String("Left"), json.String("Right")])),
      #("recommended", json.Int(1)),
    ])
  let place =
    home.Place(..place_fixture.silent(), conversation: fn(_, _, deliver) {
      deliver(
        feed.ConversationHeard(
          json.Object([#("entries", json.Array([asking]))]),
        ),
      )
    })
  let start =
    home.Start(..start, projects: Some(home.Projects(..projects, place: place)))
  let html = drawn(run(opened(start), home.ProjectOpened("p1")))

  // Only the second answer, which the daemon counts from zero, is marked.
  assert string.contains(
    html,
    "Right<em class=\"pchat-recommended\"> recommended</em>",
  )
  assert !string.contains(html, "Left<em")
}

pub fn a_refused_reaction_is_said_under_its_message_test() {
  let #(model, _) =
    reacting(feed.NotWritten("that message holds too many reactions"))
  let html = drawn(press(model, project_reactions.Add))

  assert string.contains(html, "react-refused")
  assert string.contains(html, "that message holds too many reactions")
  assert !string.contains(html, "react-chip react-mine")
}

// The page offers to approve a routine under its program and nowhere else, so
// nobody approves one from the name the router gave it.
pub fn a_routine_is_approved_under_its_program_test() {
  let asked = process.new_subject()
  let row = [
    #("id", json.String("c-4")),
    #("name", json.String("new <b>issues</b>")),
    #("standing", json.String("waiting")),
    #("by", json.String("router")),
    #("every_minutes", json.Int(60)),
    #("within_minutes", json.Int(5)),
    #("hosts", json.Array([json.String("api.github.com")])),
    #("agents", json.Bool(False)),
    #("runs", json.Int(0)),
  ]
  let board =
    json.Object([
      #("project", json.String("p1")),
      #("revision", json.Int(4)),
      #("total", json.Int(0)),
      #("tickets", json.Array([])),
      #("routines", json.Array([json.Object(row)])),
    ])
  let whole =
    json.Object(
      list.append(row, [#("program", json.String("pub fn main() { <i> }"))]),
    )
  let page =
    sourcing(
      board,
      sourced_settings("pull_request"),
      asked,
      feed.Governed(whole),
    )
    |> run(home.ProjectPaneChosen(project_page.Threads))
  let before = drawn(page)
  assert string.contains(before, "ROUTINES TO APPROVE")
  assert string.contains(before, "new &lt;b&gt;issues&lt;/b&gt;")
  assert string.contains(before, "Reaches api.github.com. Starts no agents.")
  assert string.contains(before, "Read the program")
  assert !string.contains(before, ">Approve<")

  let read = feed.ReadRoutine("c-4")
  let opened = run(page, home.ProjectGoverning(read))
  assert drain_governed(asked) == [Governing("p1", read)]
  let after = drawn(opened)
  assert string.contains(after, "pub fn main() { &lt;i&gt; }")
  assert string.contains(after, ">Approve<")

  let approve = feed.SettleRoutine("c-4", project_notebook.Approve)
  let settled = run(opened, home.ProjectGoverning(approve))
  assert drain_governed(asked) == [Governing("p1", approve)]
  assert !string.contains(drawn(settled), "pub fn main()")
}
