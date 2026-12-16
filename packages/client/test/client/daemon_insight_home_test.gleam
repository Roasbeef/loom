//// The home page's Insights capability over made-up answers: how many requests
//// a load makes, what it says of sessions it could not read, what each session
//// needs, and how a mark leaves the page. The route over a real daemon is held
//// in `ui_route_test`.

import client/daemon/attention_door.{type Refusal, Refusal}
import client/daemon/insight_door
import client/daemon/insight_home
import client/daemon/protocol
import client/insight_recipient
import client/insights_settings
import core/json.{type JsonValue}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import storage/access
import web_view/attention_feed
import web_view/insights_feed as feed
import web_view/insights_host as host
import web_view/insights_pane
import web_view/insights_rule as rule
import web_view/saved_attention
import web_view/session_brief
import web_view/sessions.{type Entry, Entry}
import web_view/view/insights_view

/// What the fake daemon was asked.
type Asked {
  Heads(count: Int)
  Cards(count: Int)
  Place
  Mark(String, String, protocol.InsightMarkKind)
  CaughtUp(count: Int)
}

fn entry(id: String, residency: sessions.Residency) -> Entry {
  Entry(
    id:,
    name: "work " <> id,
    workspace: "/src/loom",
    created_at: 1,
    residency:,
    subtitle: None,
    role: None,
    project: None,
    executor: None,
    standing: sessions.Ordinary,
  )
}

/// A head that says the session has a card, so the page wants its row.
fn head(id: String) -> JsonValue {
  json.Object([
    #("session", json.String(id)),
    #("status", json.String("current")),
    #("newest_card_at", json.Int(5)),
  ])
}

fn row(id: String) -> JsonValue {
  json.Object([
    #("session", json.String(id)),
    #("status", json.String("current")),
    #("view", json.String("0.1.1.n")),
    #("cards", json.Array([])),
    #("left", json.Array([])),
  ])
}

/// A daemon that records what it is asked and answers every request.
fn daemon(asked: Subject(Asked)) -> insight_home.Daemon {
  insight_home.Daemon(
    doing: fn(ids) {
      list.map(ids, fn(id) {
        #(
          id,
          sessions.Report(sessions.NeedsYou, None, [], None, None, 0, None),
          3,
        )
      })
    },
    heads: fn(ids) {
      process.send(asked, Heads(list.length(ids)))
      Ok(json.Object([#("heads", json.Array(list.map(ids, head)))]))
    },
    cards: fn(ids) {
      process.send(asked, Cards(list.length(ids)))
      Ok(json.Object([#("rows", json.Array(list.map(ids, row)))]))
    },
    place: fn() {
      process.send(asked, Place)
      Ok(Nil)
    },
    mark: fn(session, card, kind, _) {
      process.send(asked, Mark(session, card, kind))
      Ok(json.Null)
    },
    caught_up: fn(marks) {
      process.send(asked, CaughtUp(list.length(marks)))
      Ok(json.Null)
    },
    source: fn(_, _) { Ok(json.Null) },
    switch: fn(_, _) { Ok(json.Null) },
    erase: fn(_) { Ok(json.Null) },
  )
}

fn page(entries: List(Entry)) -> insight_home.Page {
  insight_home.Page(
    standing: fn() { Ok(Nil) },
    sessions: fn() { Ok(entries) },
    attention: fn(ids) {
      list.map(ids, fn(id) {
        #(
          id,
          attention_feed.Row(
            waiting_since: None,
            asks: attention_feed.Section(0, []),
            finds: attention_feed.Section(0, []),
            stuck: attention_feed.Section(0, []),
          ),
        )
      })
    },
    saved: fn(ids) {
      list.map(ids, fn(id) {
        let asks = case id {
          "asking" -> 2
          _ -> 0
        }
        let assert Ok(row) = saved_attention.from_row(id, 1, asks, 0, None, 5)
          as "the made-up summary is whole"
        row
      })
    },
  )
}

fn drain(asked: Subject(Asked)) -> List(Asked) {
  case process.receive(asked, 0) {
    Ok(one) -> [one, ..drain(asked)]
    Error(Nil) -> []
  }
}

fn numbered(count: Int) -> List(Entry) {
  list.index_map(list.repeat(Nil, count), fn(_, at) {
    entry("s" <> int.to_string(at), sessions.Saved)
  })
}

fn needs_of(context: rule.Context, id: String) -> rule.Needs {
  let assert Ok(found) =
    list.find(context.needs, fn(needs) { needs.session == id })
    as "every session has needs"
  found
}

// A load asks for heads in batches of 24 and for rows in batches of 8, and every
// wanted row is read while the window has places.
pub fn a_load_reads_the_heads_and_then_the_wanted_rows_test() {
  let asked = process.new_subject()
  let assert Ok(context) = insight_home.load(daemon(asked), page(numbered(30)))
  assert drain(asked)
    == [Heads(24), Heads(6), Cards(8), Cards(8), Cards(8), Cards(6)]
  assert list.length(context.rows) == 30
  assert context.failed == []
}

// One load never asks more than the window holds, and a session whose row was
// left over is listed as failed, so the page does not say it is loading.
pub fn a_load_keeps_to_the_window_and_says_what_it_left_test() {
  let asked = process.new_subject()
  let assert Ok(context) = insight_home.load(daemon(asked), page(numbered(200)))
  let requests = drain(asked)
  assert list.length(requests) == 12
  assert list.length(context.rows) == 24
  assert list.length(context.failed) == 176
  assert rule.plan(context).unloaded == 0
}

pub fn refused_requests_leave_the_sessions_unread_or_failed_test() {
  let asked = process.new_subject()
  let refusing =
    insight_home.Daemon(..daemon(asked), cards: fn(_) {
      Error(Refusal("unavailable", insight_door.busy_words))
    })
  let assert Ok(context) = insight_home.load(refusing, page(numbered(3)))
  assert context.rows == []
  assert list.length(context.failed) == 3

  let headless =
    insight_home.Daemon(..daemon(asked), heads: fn(_) {
      Error(Refusal("unavailable", insight_door.busy_words))
    })
  // Every heads request refused means nothing was read, and nothing is
  // delivered: an empty read would draw a session that is on as not read.
  assert insight_home.load(headless, page(numbered(3))) == Error(Nil)

  // One refused batch among others still leaves the rest read.
  let first_only =
    insight_home.Daemon(..daemon(asked), heads: fn(ids) {
      case ids {
        ["s0", ..] -> Error(Refusal("unavailable", insight_door.busy_words))
        _ -> Ok(json.Object([#("heads", json.Array(list.map(ids, head)))]))
      }
    })
  let assert Ok(context) = insight_home.load(first_only, page(numbered(30)))
  assert list.length(context.heads) == 6
  assert list.length(context.sessions) == 30
}

// A page that has ended reads nothing at all.
pub fn an_ended_page_loads_and_marks_nothing_test() {
  let asked = process.new_subject()
  let ended =
    insight_home.Page(..page(numbered(2)), standing: fn() { Error(Nil) })
  assert insight_home.load(daemon(asked), ended) == Error(Nil)
  let change = insights_view.MarkChange("s0", "f1", view(), Some(feed.Noise))
  assert insight_home.save(daemon(asked), ended, change) == host.Refused
  assert insight_home.catch_up(daemon(asked), ended, []) == Error(Nil)
  assert drain(asked) == []
}

// The approvals are the activity row's count, and a saved session with open asks
// and no details is not checked.
pub fn needs_say_what_was_checked_test() {
  let asked = process.new_subject()
  let entries = [
    entry("live", sessions.Live),
    entry("asking", sessions.Saved),
    entry("quiet", sessions.Saved),
  ]
  let assert Ok(context) = insight_home.load(daemon(asked), page(entries))
  let live = needs_of(context, "live")
  assert live.approvals == 3
  assert live.check == rule.Checked
  assert live.run == rule.Running
  assert needs_of(context, "asking").check == rule.NotChecked
  assert needs_of(context, "quiet").check == rule.Checked
  assert needs_of(context, "quiet").approvals == 1
}

fn view() -> String {
  "0.1.1.0123456789abcdef0123456789abcdef"
}

// Each mark takes one of the page's places, and a view that is not a token asks
// nothing of the door: the token is read before a place is spent, so a mark
// that cannot be sent costs the credential nothing.
pub fn marks_take_a_place_and_go_to_the_door_test() {
  let asked = process.new_subject()
  let change = insights_view.MarkChange("s0", "f1", view(), None)
  assert insight_home.save(daemon(asked), page([]), change) == host.Stored(None)
  assert drain(asked) == [Place, Mark("s0", "f1", protocol.MarkClear)]

  let odd = insights_view.MarkChange("s0", "f1", "odd", None)
  assert insight_home.save(daemon(asked), page([]), odd) == host.Refused
  assert drain(asked) == []

  let marks =
    list.map(numbered(30), fn(one) {
      rule.Marking(
        session: one.id,
        name: session_brief.untrusted(one.id),
        mark_to: feed.Mark(1, 1, 1),
        view: view(),
      )
    })
  assert insight_home.catch_up(daemon(asked), page([]), marks) == Ok(Nil)
  assert drain(asked) == [Place, CaughtUp(24), CaughtUp(6)]

  let busy =
    insight_home.Daemon(..daemon(asked), place: fn() {
      Error(Refusal("unavailable", insight_door.marks_busy_words))
    })
  assert insight_home.save(busy, page([]), change) == host.Refused
  assert drain(asked) == []
}

// The page's marks are counted in a book of their own, 12 in a window, for each
// credential.
pub fn the_pages_marks_have_twelve_places_of_their_own_test() {
  let assert Ok(door) =
    insight_door.start_clocked(insights_settings.DevelopmentOn, fn() { 1000 })
    as "the door's counting process starts"
  let assert Ok(first) =
    access.credential_digest(
      "1111111111111111111111111111111111111111111111111111111111111111",
    )
    as "a made-up digest"
  let assert Ok(second) =
    access.credential_digest(
      "2222222222222222222222222222222222222222222222222222222222222222",
    )
    as "another made-up digest"

  list.each(list.repeat(Nil, 12), fn(_) {
    assert insight_door.reserve_page_mark(door, first) == Ok(Nil)
  })
  let assert Error(refused) = insight_door.reserve_page_mark(door, first)
  assert refused.words == insight_door.marks_busy_words
  assert insight_door.reserve_page_mark(door, second) == Ok(Nil)
}

// --- the owner's switch --------------------------------------------------------

/// A daemon whose `insights.switch` answers as given, and records the change it
/// was asked.
fn switching(
  changes: Subject(protocol.InsightSwitchChange),
  answer: Result(JsonValue, insight_door.SwitchRefusal),
) -> insight_home.Daemon {
  insight_home.Daemon(..daemon(process.new_subject()), switch: fn(_, change) {
    process.send(changes, change)
    answer
  })
}

/// Runs the switch the way the page does, with the work done at once.
fn pressed(
  daemon: insight_home.Daemon,
  change: insights_pane.Switch,
) -> insights_pane.Switched {
  let answers = process.new_subject()
  let switch = insight_home.switcher(daemon, page([]), "A", fn(work) { work() })
  switch(change, fn(answer) { process.send(answers, answer) })
  let assert Ok(answer) = process.receive(answers, 0) as "the switch answered"
  answer
}

fn conflict(
  detail: List(#(String, JsonValue)),
) -> Result(JsonValue, insight_door.SwitchRefusal) {
  Error(insight_door.SwitchRefusal(
    Refusal("conflict", "the route changed; read it again"),
    detail,
  ))
}

// Reading the recipient is a turn-on with a recipient the route never has, and
// the refusal's recipient and words are the approval.
pub fn the_recipient_is_read_from_the_refusal_test() {
  let changes = process.new_subject()
  let recipient = json.Object([#("host", json.String("inference.example"))])
  let daemon =
    switching(
      changes,
      conflict([
        #("recipient", recipient),
        #("words", json.String("model glm-5.2")),
      ]),
    )

  assert pressed(daemon, insights_pane.ReadRecipient)
    == insights_pane.Approval(recipient:, words: "model glm-5.2")

  let assert Ok(protocol.SwitchOn(probe)) = process.receive(changes, 0)
  assert probe.host == "recipient-probe.invalid"
}

// A conflict with no recipient is the missing route, and each other refusal is
// said in the tab's own words.
pub fn the_other_refusals_are_said_in_words_test() {
  let none = process.new_subject()
  let no_route =
    Error(
      insight_door.SwitchRefusal(
        Refusal("conflict", insight_door.no_route_words),
        [],
      ),
    )
  assert pressed(switching(none, no_route), insights_pane.ReadRecipient)
    == insights_pane.NoSummarizeRoute

  let refuse = fn(code) {
    pressed(
      switching(none, Error(insight_door.SwitchRefusal(Refusal(code, "x"), []))),
      insights_pane.TurnOff,
    )
  }
  assert refuse("not_resident")
    == insights_pane.Declined("Open the session first, then try again.")
  assert refuse("forbidden")
    == insights_pane.Declined("Only the owner can switch insights.")

  // Only the door's no-route conflict is the missing route. A session that moved
  // away and a route too long to record are said in their own words, because
  // they are not a route to set up.
  let conflicted = fn(words) {
    pressed(
      switching(
        none,
        Error(insight_door.SwitchRefusal(Refusal("conflict", words), [])),
      ),
      insights_pane.TurnOff,
    )
  }
  assert conflicted(insight_door.no_route_words)
    == insights_pane.NoSummarizeRoute
  assert conflicted(insight_door.moved_away_words)
    == insights_pane.Declined(
      "This session has moved to another daemon. Switch insights there.",
    )
  assert conflicted("the route is too long to record")
    == insights_pane.Declined(
      "The route is too long to record, so insights cannot be turned on.",
    )
}

// Turning on sends the approved recipient exactly as the daemon gave it, and
// turning off sends off. A recipient that does not read is refused on the page's
// side of the daemon, and nothing is sent.
pub fn a_switch_sends_what_was_approved_test() {
  let changes = process.new_subject()
  let ok = Ok(json.Null)
  let daemon = switching(changes, ok)

  assert pressed(daemon, insights_pane.TurnOff) == insights_pane.SwitchedOff
  assert process.receive(changes, 0) == Ok(protocol.SwitchOff)

  let approved =
    insight_recipient.Recipient(
      dialect: insight_recipient.OpenAi,
      scheme: "https",
      host: "inference.example",
      port: 443,
      path: "/v1",
      key_name: Some("LOOM_APPROVED_KEY"),
      profile: None,
    )
  assert pressed(
      daemon,
      insights_pane.TurnOn(insight_recipient.to_json(approved)),
    )
    == insights_pane.SwitchedOn
  assert process.receive(changes, 0) == Ok(protocol.SwitchOn(approved))

  let assert insights_pane.Declined(_) =
    pressed(daemon, insights_pane.TurnOn(json.Null))
  assert process.receive(changes, 0) == Error(Nil)
}

// --- the sources and the owner's deletion -----------------------------------------

/// The reply of `insights.source` for the card the page asks about.
fn source_reply(session: String, card: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("id", json.String(card)),
    #("records", json.Array([])),
  ])
}

/// What the page's source closure delivers for a daemon that answers as given.
fn read_source(
  answer: Result(JsonValue, Refusal),
  standing: Result(Nil, Nil),
) -> Result(feed.Sources, String) {
  let held =
    insight_home.Daemon(..daemon(process.new_subject()), source: fn(_, _) {
      answer
    })
  let open = insight_home.Page(..page([]), standing: fn() { standing })
  let delivered = process.new_subject()
  let reading = insight_home.capability(held, open, fn(work) { work() })
  reading.source(rule.CardKey("A", "f1"), fn(read) {
    process.send(delivered, read)
  })
  let assert Ok(read) = process.receive(delivered, 0)
    as "the read was delivered"
  read
}

// An observer reads sources as any holder does: the closure asks the daemon for
// the card it was given, and a reply for another card is a read that failed.
pub fn a_card_is_read_through_the_same_closure_for_any_role_test() {
  let assert Ok(sources) = read_source(Ok(source_reply("A", "f1")), Ok(Nil))
  assert sources.id == "f1"

  assert read_source(Ok(source_reply("A", "f2")), Ok(Nil))
    == Error("The sources could not be read.")
  assert read_source(Ok(json.Null), Ok(Nil))
    == Error("The sources could not be read.")
}

// Each refusal of `insights.source` has its words, and a page that no longer
// stands reads nothing.
pub fn each_source_refusal_is_said_in_its_own_words_test() {
  let table = [
    #(
      "not_resident",
      "This session is not running, so its sources cannot be read.",
    ),
    #("not_found", "This line's sources are no longer on the session's branch."),
    #(
      "unavailable",
      "Sources cannot be read right now. Open the card again shortly.",
    ),
    #("unauthorized", "This page can no longer read sources."),
    #("bad_request", "The sources could not be read."),
  ]

  list.each(table, fn(row) {
    assert read_source(Error(Refusal(row.0, "daemon words")), Ok(Nil))
      == Error(row.1)
    assert insight_home.source_words(row.0) == row.1
  })

  assert read_source(Ok(source_reply("A", "f1")), Error(Nil))
    == Error("This page can no longer read sources.")
}

/// A daemon whose `insights.delete` answers as given, and records the session.
fn erasing(
  sessions: Subject(String),
  answer: Result(JsonValue, insight_door.SwitchRefusal),
) -> insight_home.Daemon {
  insight_home.Daemon(..daemon(process.new_subject()), erase: fn(session) {
    process.send(sessions, session)
    answer
  })
}

fn refused_with(code: String) -> Result(JsonValue, insight_door.SwitchRefusal) {
  Error(insight_door.SwitchRefusal(Refusal(code, "daemon words"), []))
}

// A deletion that the daemon accepted is the tab's `Deleted`, for the session the
// switch was made for, and it never reaches the daemon's switch.
pub fn a_deletion_is_pressed_through_the_owners_switch_test() {
  let sessions = process.new_subject()
  let changes = process.new_subject()
  let held =
    insight_home.Daemon(
      ..erasing(sessions, Ok(json.Null)),
      switch: fn(_, change) {
        process.send(changes, change)
        Ok(json.Null)
      },
    )

  assert pressed(held, insights_pane.Delete) == insights_pane.Deleted
  assert process.receive(sessions, 0) == Ok("A")
  assert process.receive(changes, 0) == Error(Nil)
}

// Each refusal of `insights.delete` says its own words, and a page that no longer
// stands sends nothing.
pub fn each_deletion_refusal_is_said_in_its_own_words_test() {
  let table = [
    #(
      "busy",
      "The insights could not be read or written just now, so nothing was deleted. Try again shortly.",
    ),
    #(
      "conflict",
      "The session moved or changed while the insights were being deleted, so nothing was deleted. Try again.",
    ),
    #(
      "unavailable",
      "The deletion may not have finished. Delete again to make sure.",
    ),
    #("not_resident", "Open the session first, then delete its insights."),
    #("forbidden", "Only the owner can delete insights."),
    #("not_found", "This session is not held here, so nothing was deleted."),
    #("bad_request", "Insights could not be deleted."),
  ]

  list.each(table, fn(row) {
    let sessions = process.new_subject()
    assert pressed(erasing(sessions, refused_with(row.0)), insights_pane.Delete)
      == insights_pane.Declined(row.1)
    assert insight_home.delete_words(row.0) == row.1
  })
}

// A page that no longer stands sends no deletion, and says so.
pub fn a_page_that_no_longer_stands_sends_no_deletion_test() {
  let sessions = process.new_subject()
  let ended = insight_home.Page(..page([]), standing: fn() { Error(Nil) })
  let answers = process.new_subject()
  let switch =
    insight_home.switcher(
      erasing(sessions, Ok(json.Null)),
      ended,
      "A",
      fn(work) { work() },
    )
  switch(insights_pane.Delete, fn(answer) { process.send(answers, answer) })

  assert process.receive(answers, 0)
    == Ok(insights_pane.Declined("This page can no longer switch insights."))
  assert process.receive(sessions, 0) == Error(Nil)
}
