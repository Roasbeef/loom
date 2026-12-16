//// The inbox thread's insights (docs/design-notes/session-insights.md, section
//// 9.3, protocol-change/135): "Where it stands" and the new cards above a
//// thread's timeline, and the count of new cards on an Updates row.
////
//// The tests drive the real home with a capability that answers at once with
//// the sample's context (`insights_fixture`), so the cards, the plan and the
//// drawing are the Insights page's own. They pin four things: the section's
//// place in the pane, that a page without the capability reads and draws
//// nothing, that the count is a note and joins no need, and that the cards add
//// no handler, so the socket admits nothing new.

import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import insights_fixture as fixture
import lustre/effect
import lustre/element.{type Element}
import session_view/timeline
import web_view/approval_evidence
import web_view/ending
import web_view/home
import web_view/insights_feed
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/session_brief
import web_view/sessions.{type Entry, type Report, Entry, Glance, Live, Report}
import web_view/signins
import web_view/timeline_feed

@external(erlang, "page_events_ffi", "handlers")
fn handlers(view: Element(message)) -> List(String)

fn entry(id: String, name: String) -> Entry {
  Entry(
    id:,
    name:,
    workspace: "/src/loom",
    created_at: 100_000,
    residency: Live,
    subtitle: None,
    role: None,
    project: None,
    executor: None,
    standing: sessions.Ordinary,
  )
}

// `s-gateway` works, `s-parser` finished and said something with hostile text in
// its cards, and `s-review` waits on an approval, which is the one need.
fn reports() -> List(#(String, Report)) {
  [
    #(
      "s-gateway",
      Report(
        sessions.Working,
        None,
        [Glance("s1", "Retries", "running the suite")],
        None,
        None,
        asks: 0,
        wants: None,
      ),
    ),
    #(
      "s-parser",
      Report(
        sessions.Idle,
        Some("The limits are in."),
        [],
        None,
        None,
        asks: 0,
        wants: None,
      ),
    ),
    #(
      "s-review",
      Report(sessions.NeedsYou, None, [], None, None, asks: 0, wants: None),
    ),
  ]
}

fn start(held: option.Option(insights_pane.Insights)) -> home.Start {
  home.Start(
    name: "Alice",
    ceiling: home.OperatorCeiling,
    refresh_ms: 5,
    sessions: fn(deliver) {
      deliver(
        home.Listed([
          entry("s-gateway", "gateway-retries"),
          entry("s-parser", "parser-limits"),
          entry("s-review", "btc-review"),
        ]),
      )
    },
    open: fn(_) { sessions.Declined(sessions.NotHeld) },
    resume: fn(_, _) { Nil },
    now: fn() { 1_795_530_000_000 },
    activity: fn(_, deliver) { deliver(reports()) },
    rename: None,
    manage: None,
    thread_send: None,
    attention: None,
    create: None,
    folders: None,
    elsewhere: None,
    projects: None,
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
    insights: held,
    executors: [],
    pools: [],
    machine: "box",
    placements: fn(_) { Nil },
  )
}

// A capability that counts its reads and answers at once with the sample.
fn capability(reads: Subject(Nil)) -> insights_pane.Insights {
  insights_pane.Insights(
    read: fn(_) { Nil },
    inbox: fn(deliver) {
      process.send(reads, Nil)
      deliver(fixture.context())
    },
    source: fn(_, _) { Nil },
    mark: fn(_, _) { Nil },
    caught_up: fn(_, _) { Nil },
  )
}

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

fn opened(start: home.Start) -> home.Model {
  run(home.new(start), home.TimerReady(process.new_subject()))
}

fn drawn(model: home.Model) -> String {
  element.to_string(home.view(model))
}

fn index_of(html: String, needle: String) -> Int {
  case string.split_once(html, needle) {
    Ok(#(before, _)) -> string.length(before)
    Error(Nil) -> -1
  }
}

// With the capability, an Updates thread opens with "Where it stands" and its
// new cards, above the buttons that follow the pane's other sections.
pub fn a_thread_opens_with_where_it_stands_and_new_cards_test() {
  let model = opened(start(Some(capability(process.new_subject()))))
  let html = drawn(run(model, home.InboxOpened("s-gateway")))

  assert string.contains(html, "insights-thread")
  assert string.contains(html, "Where it stands")
  assert string.contains(html, "The retry fix is in review.")

  // A card keeps its quote and who wrote it.
  assert string.contains(html, "the scripted provider returns 429 twice")

  // The section comes before the pane's buttons.
  assert index_of(html, "Where it stands") < index_of(html, "Watch it live")
}

// The count is on the row, and the row's card still names the session.
pub fn an_updates_row_says_how_many_cards_are_new_test() {
  let model = opened(start(Some(capability(process.new_subject()))))
  let html = drawn(model)

  assert string.contains(html, "8 new insights")
  assert string.contains(
    html,
    "<span class=\"upd-title\">gateway-retries</span>",
  )
}

// A page without the capability asks for nothing and draws nothing of insights.
pub fn without_the_capability_the_inbox_is_as_it_was_test() {
  let model = opened(start(None))
  let html = drawn(run(model, home.InboxOpened("s-gateway")))

  assert !string.contains(html, "insights-thread")
  assert !string.contains(html, "Where it stands")
  assert !string.contains(html, "new insights")
}

// A page with the capability asks the daemon, and one without never does.
pub fn the_inbox_reads_only_with_the_capability_test() {
  let reads = process.new_subject()
  let _ = opened(start(Some(capability(reads))))
  assert process.receive(reads, 0) == Ok(Nil)
}

// A capability that has read nothing, the state of a session with no insights.
fn quiet() -> insights_pane.Insights {
  insights_pane.Insights(
    read: fn(_) { Nil },
    inbox: fn(deliver) { deliver(insights_pane.open(0).context) },
    source: fn(_, _) { Nil },
    mark: fn(_, _) { Nil },
    caught_up: fn(_, _) { Nil },
  )
}

// What the page draws from the list onward, leaving out the rail's "Agent feed"
// entry, which the capability adds to every home.
fn from_list(html: String) -> String {
  case string.split_once(html, "<main class=\"centre\">") {
    Ok(#(_, rest)) -> rest
    Error(Nil) -> html
  }
}

// A thread whose session has no insights is the thread it was.
pub fn a_thread_with_no_insights_is_unchanged_test() {
  let with =
    drawn(run(opened(start(Some(quiet()))), home.InboxOpened("s-gateway")))
  let without = drawn(run(opened(start(None)), home.InboxOpened("s-gateway")))

  assert from_list(with) == from_list(without)
}

// The count of new cards is a note. The need count is the same with and without
// the capability, and the count never enters it.
pub fn the_new_count_is_not_a_need_test() {
  let on = drawn(opened(start(Some(capability(process.new_subject())))))
  let off = drawn(opened(start(None)))

  assert string.contains(on, "1 need you</span>")
  assert string.contains(off, "1 need you</span>")
  assert string.contains(on, "Needs you<span class=\"inbox-count\"> · 1</span>")
  assert string.contains(
    on,
    "Updates<span class=\"inbox-count\"> · " <> updates_count(off) <> "</span>",
  )
}

fn updates_count(html: String) -> String {
  case string.split_once(html, "Updates<span class=\"inbox-count\"> · ") {
    Ok(#(_, rest)) ->
      case string.split_once(rest, "</span>") {
        Ok(#(count, _)) -> count
        Error(Nil) -> ""
      }
    Error(Nil) -> ""
  }
}

// What a session wrote is text: hostile card text never becomes markup.
pub fn hostile_card_text_stays_inert_test() {
  let model = opened(start(Some(capability(process.new_subject()))))
  let html = drawn(run(model, home.InboxOpened("s-parser")))

  assert string.contains(html, "&lt;img src=x onerror=alert(1)&gt;")
  assert !string.contains(html, "<img src=x")
}

// The cards are not controls: the thread and the rows add no handler, so the
// socket admits nothing it did not already admit under the table.
pub fn the_cards_add_no_handler_test() {
  let full =
    run(
      opened(start(Some(capability(process.new_subject())))),
      home.InboxOpened("s-gateway"),
    )
  let empty = run(opened(start(Some(quiet()))), home.InboxOpened("s-gateway"))

  assert handlers(home.view(full)) == handlers(home.view(empty))
}

// How many reads the inbox asked the capability for so far.
fn read_count(reads: Subject(Nil)) -> Int {
  case process.receive(reads, 0) {
    Ok(Nil) -> 1 + read_count(reads)
    Error(Nil) -> 0
  }
}

// Opening threads and refreshing inside one refresh interval read once: the
// load spends several places of the daemon's shared allowance, so it must not
// follow each press.
pub fn opening_threads_does_not_read_again_inside_the_interval_test() {
  let reads = process.new_subject()
  let model = opened(start(Some(capability(reads))))
  let model = run(model, home.InboxOpened("s-parser"))
  let model = run(model, home.InboxOpened("s-gateway"))
  let _ = run(model, home.Ticked)

  assert read_count(reads) == 1
}

// A reading that holds no head or row for a session leaves the cards the page
// already drew.
pub fn a_reading_with_empty_heads_keeps_the_earlier_cards_test() {
  let model = opened(start(Some(capability(process.new_subject()))))
  let thin = rule.Context(..fixture.context(), heads: [], rows: [], failed: [])
  let model = run(model, home.InboxInsightsHeard(thin))
  let html = drawn(run(model, home.InboxOpened("s-gateway")))

  assert string.contains(html, "Where it stands")
  assert string.contains(html, "8 new insights")
}

// A reading that arrives after the page ended is dropped.
pub fn a_reading_after_the_page_ended_is_dropped_test() {
  let model = opened(start(Some(quiet())))
  let ended =
    run(model, home.Refreshed(home.reads(model), home.Closed(ending.PageEnded)))
  let model = run(ended, home.InboxInsightsHeard(fixture.context()))

  assert !string.contains(drawn(model), "8 new insights")
}

fn with_timeline(held: insights_pane.Insights) -> home.Start {
  home.Start(
    ..start(Some(held)),
    attention: Some(
      home.Attention(
        feed: fn(_, deliver) { deliver([]) },
        saved: fn(_, deliver) { deliver([]) },
        record: fn(_, _, deliver) { deliver(Error("none")) },
        approvals: fn(_, deliver) {
          deliver(Ok(approval_evidence.Evidence(count: 0, items: [])))
        },
        review: None,
        review_pause_ms: 5,
        act: None,
        brief: fn(_, _, _) { Nil },
        timeline: fn(_, _, _, _) { Nil },
        span: fn(_, _, _, _, deliver) { deliver(Error("none")) },
      ),
    ),
  )
}

fn one_card() -> timeline_feed.Feed {
  timeline_feed.Feed(
    cards: [
      timeline_feed.Card(
        kind: timeline.Worked,
        turn_seq: 1,
        from_seq: 1,
        to_seq: 3,
        last: "entry",
        started_at: 6_000_000,
        ended_at: 6_100_000,
        steps: 5,
        reads: 1,
        failed: 0,
        files: [],
        files_total: 0,
        command: None,
        spawned: [],
        peers: 0,
        tokens_before: None,
        excerpt: Some(session_brief.untrusted("worked")),
      ),
    ],
    older: None,
    now: None,
  )
}

// The insights come above the timeline once the timeline is drawn.
pub fn the_insights_come_above_the_timeline_test() {
  let model = opened(with_timeline(capability(process.new_subject())))
  let model = run(model, home.InboxOpened("s-gateway"))
  let html =
    drawn(run(model, home.TimelineRead("s-gateway", None, Ok(one_card()))))

  assert string.contains(html, "Timeline")
  assert index_of(html, "Where it stands") < index_of(html, ">Timeline<")
}

// A listed session whose row holds nothing to show draws no section.
pub fn a_row_with_no_blocks_draws_nothing_test() {
  let bare =
    rule.Context(
      ..fixture.context(),
      rows: list.map(fixture.context().rows, fn(row) {
        case row.session == "s-gateway" {
          True -> insights_feed.Row(..row, cards: [], left: [])
          False -> row
        }
      }),
    )
  let held =
    insights_pane.Insights(
      read: fn(_) { Nil },
      inbox: fn(deliver) { deliver(bare) },
      source: fn(_, _) { Nil },
      mark: fn(_, _) { Nil },
      caught_up: fn(_, _) { Nil },
    )
  let html =
    drawn(run(opened(start(Some(held))), home.InboxOpened("s-gateway")))

  assert !string.contains(html, "insights-thread")
}

// An approval's thread is about the approval and draws no insights.
pub fn an_approval_thread_draws_no_insights_test() {
  let model = opened(start(Some(capability(process.new_subject()))))
  let html = drawn(run(model, home.InboxOpened("s-review")))

  assert string.contains(html, "An approval is pending.")
  assert !string.contains(html, "insights-thread")
}
