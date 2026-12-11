//// The Insights cards and marks over a real daemon socket, a real registry and
//// a real catalogue (protocol-change/135, sections 7 and 8).
////
//// A row is built from the stored view for the reader of the socket, so these
//// tests write views through `manager.write_insight_copy`, the call the card
//// maker uses, and read them back as an app would. They hold the order of
//// checks, that a session the credential does not hold answers as one that
//// does not exist, that a mark is the reader's alone and needs the view it was
//// made on, and that only reads are counted against the allowance.

import client/daemon/insight_door
import client/daemon/root
import client/daemon_insight_door_test.{
  body, covers_at, field, make_session, member, store, unknown_session,
  with_door,
}
import client/daemon_server_test.{connect, send}
import client/insights_settings
import core/json.{type JsonValue}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/insight/brief
import session_view/insight/copy
import session_view/insight/fact
import session_view/insight/input
import storage/access
import storage/catalogue
import storage/insights
import support/internal/ffi_ws

/// The id of the one line of the fixture's brief.
const line_card = "b1790000000000.r1"

/// The id of the fixture's open blocker, which is above the covered record.
const row_card = "f1"

/// A view with a brief that covers record 10, one results line at record 5 and
/// one open blocker at record 12.
fn view_text() -> String {
  let line =
    copy.LineRow(
      id: line_card,
      section: brief.Results,
      text: "The suite passes.",
      kind: copy.Milestone,
      pos: 5,
      since: 1,
      at: covers_at - 100,
      cites: [2],
      changed: input.Current,
    )
  let written =
    copy.BriefView(
      number: 2,
      at: covers_at,
      covers: Some(brief.Covers("e1", 10, covers_at)),
      model: "model-a",
      lines: [line],
      since: [#(2, 1)],
    )
  let open =
    copy.Open(
      n: 1,
      problem: input.OpenBlocker,
      pos: 12,
      at: covers_at,
      says: fact.Says("The release is blocked.", None),
      quote: "blocked",
      settlement: input.Unsettled,
      unseen_since: None,
      author: None,
    )
  let assert Ok(text) =
    copy.encode_view(
      copy.View(
        ..copy.empty_view(),
        brief: Some(written),
        cited: [copy.Cited(2, fact.Milestone, "it passes")],
        open: [open],
      ),
    )
    as "the fixture's view encodes"
  text
}

/// A copy of the fixture's view at a lineage.
fn written(lineage: Int, view: String) -> insights.Copy {
  insights.Copy(
    generation: 0,
    lineage:,
    status: insights.Current,
    covers: Some(insights.Covers(entry: "e1", seq: 10, at: covers_at, brief: 2)),
    newer_records: 0,
    records_at: covers_at,
    model: Some("model-a"),
    written_at: covers_at,
    cards: "",
    view:,
  )
}

/// The cards request of these sessions.
fn cards(socket, id: Int, sessions: List(String), epoch: String) -> JsonValue {
  send(
    socket,
    id,
    "sessions.insight_cards",
    json.Object([
      #("sessions", json.Array(list.map(sessions, json.String))),
      #("epoch", json.String(epoch)),
    ]),
    within_ms: 1000,
  )
}

/// Whether a row has a member of this name. `mark_reset` is absent, never null,
/// unless a rewind reset the reader's mark.
fn has_member(row: JsonValue, key: String) -> Bool {
  let assert json.Object(fields) = row as "a row is an object"
  list.key_find(fields, key) != Error(Nil)
}

/// The rows of a cards reply.
fn rows(reply: JsonValue) -> List(JsonValue) {
  let assert json.Array(items) = body(reply, "rows") as "rows is a list"
  items
}

/// The first row of a cards reply.
fn first_row(reply: JsonValue) -> JsonValue {
  let assert [row, ..] = rows(reply) as "a row came back"
  row
}

/// The card ids of a row, in order.
fn card_ids(row: JsonValue) -> List(JsonValue) {
  let assert json.Array(items) = field(row, "cards") as "cards is a list"
  list.map(items, field(_, "id"))
}

/// The card of a row with this id.
fn card_of(row: JsonValue, id: String) -> JsonValue {
  let assert json.Array(items) = field(row, "cards") as "cards is a list"
  let assert Ok(found) =
    list.find(items, fn(one) { field(one, "id") == json.String(id) })
    as "the card is in the row"
  found
}

/// A string member of a row.
fn word(value: JsonValue, key: String) -> String {
  let assert json.String(found) = field(value, key) as "a string member"
  found
}

/// The `insights.mark` request.
fn mark(
  socket,
  id: Int,
  session: String,
  card: String,
  how: String,
  view: String,
  epoch: String,
) -> JsonValue {
  send(
    socket,
    id,
    "insights.mark",
    json.Object([
      #("session", json.String(session)),
      #("card", json.String(card)),
      #("mark", json.String(how)),
      #("view", json.String(view)),
      #("epoch", json.String(epoch)),
    ]),
    within_ms: 1000,
  )
}

/// One entry of an `insights.caught_up` request, from the row it came from.
fn offered(row: JsonValue) -> JsonValue {
  json.Object([
    #("session", field(row, "session")),
    #("mark_to", field(row, "mark_to")),
    #("view", field(row, "view")),
  ])
}

/// The `insights.caught_up` request of these entries.
fn caught_up(
  socket,
  id: Int,
  entries: List(JsonValue),
  epoch: String,
) -> JsonValue {
  send(
    socket,
    id,
    "insights.caught_up",
    json.Object([
      #("marks", json.Array(entries)),
      #("epoch", json.String(epoch)),
    ]),
    within_ms: 1000,
  )
}

/// One list of a `caught_up` reply.
fn list_of(reply: JsonValue, key: String) -> List(JsonValue) {
  let assert json.Array(items) = field(body(reply, "caught_up"), key)
    as "a list of the reply"
  items
}

// --- the cards ---------------------------------------------------------------

pub fn a_row_is_built_for_the_reader_and_for_held_sessions_only_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 911)
    let uncopied = make_session(ready, 912)
    let hidden = make_session(ready, 913)
    let never = unknown_session()
    let _holder = member(ready, "holder", string.repeat("a", 64), Some(seen))
    let _stranger = member(ready, "stranger", string.repeat("b", 64), None)
    store(ready, seen, written(1, view_text()))
    store(ready, hidden, written(1, view_text()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    // One row for each held session in request order. A session with no copy
    // is not read, and an unknown one is left out.
    let reply = cards(owner, 1, [uncopied, never, seen], ready.epoch)
    assert field(reply, "event") == json.String("sessions.insight_cards")
    let assert [empty, full] = rows(reply)
    assert field(empty, "session") == json.String(uncopied)
    assert field(empty, "status") == json.String("not_read")
    assert card_ids(empty) == []
    assert field(full, "session") == json.String(seen)
    assert field(full, "status") == json.String("current")
    assert card_ids(full) == [json.String(line_card), json.String(row_card)]
    assert field(full, "mark") == json.Null
    assert field(card_of(full, line_card), "age") == json.String("unmarked")
    assert string.starts_with(word(full, "view"), "0.1.1.")

    // The row card is above the covered record, so a reader with no mark may
    // still press (135, section 8, the addendum of 2026-12-03).
    assert field(full, "mark_to")
      == json.Object([
        #("seq", json.Int(10)),
        #("brief", json.Int(2)),
        #("at", json.Int(covers_at)),
      ])

    // A member holding one session is answered for it alone, and a member
    // holding none gets the answer an unknown session gets.
    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let held = cards(holder, 2, [hidden, seen], ready.epoch)
    assert list.map(rows(held), field(_, "session")) == [json.String(seen)]
    let #(stranger, _) = connect(port, string.repeat("b", 64), "/v2/control")
    let _hello = daemon_server_test.frame(stranger, within_ms: 1000)
    let none = cards(stranger, 3, [seen, hidden], ready.epoch)
    let nowhere = cards(stranger, 4, [never], ready.epoch)
    assert field(none, "body") == field(nowhere, "body")
    assert rows(none) == []
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(holder)
    let _ = ffi_ws.tcp_close(stranger)
    Nil
  })
}

pub fn a_view_that_cannot_be_read_and_a_stub_give_no_card_to_mark_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let broken = make_session(ready, 921)
    let off = make_session(ready, 922)
    store(ready, broken, written(1, "this is not a view"))
    store(
      ready,
      off,
      insights.Copy(..written(1, ""), status: insights.Off, covers: None),
    )
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    let assert [first, second] =
      rows(cards(owner, 1, [broken, off], ready.epoch))
    assert field(first, "status") == json.String("failed")
    assert field(second, "status") == json.String("off")
    list.each([first, second], fn(row) {
      assert card_ids(row) == []
      assert field(row, "mark_to") == json.Null
    })
    let _ = ffi_ws.tcp_close(owner)
    Nil
  })
}

// --- line marks ---------------------------------------------------------------

pub fn a_line_mark_needs_the_current_view_and_is_the_readers_alone_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 931)
    let hidden = make_session(ready, 932)
    let holder_id = member(ready, "holder", string.repeat("a", 64), Some(seen))
    store(ready, seen, written(1, view_text()))
    store(ready, hidden, written(1, view_text()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)
    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let view = word(first_row(cards(holder, 1, [seen], ready.epoch)), "view")

    // An observer marks its own card.
    let set = mark(holder, 2, seen, line_card, "useful", view, ready.epoch)
    assert field(set, "event") == json.String("insights.mark")
    assert body(set, "marked")
      == json.Object([
        #("card", json.String(line_card)),
        #("mark", json.String("useful")),
      ])
    let mine = first_row(cards(holder, 3, [seen], ready.epoch))
    assert field(card_of(mine, line_card), "my_mark") == json.String("useful")
    let theirs = first_row(cards(owner, 4, [seen], ready.epoch))
    assert field(card_of(theirs, line_card), "my_mark") == json.Null

    // A card that is not in the view is not found, and a mark is cleared with
    // no card at all.
    let absent = mark(holder, 5, seen, "f999", "noise", view, ready.epoch)
    assert body(absent, "code") == json.String("not_found")
    let cleared = mark(holder, 6, seen, line_card, "clear", view, ready.epoch)
    assert field(cleared, "event") == json.String("insights.mark")
    let gone = mark(holder, 7, seen, "f999", "clear", view, ready.epoch)
    assert field(gone, "event") == json.String("insights.mark")
    let after = first_row(cards(holder, 8, [seen], ready.epoch))
    assert field(card_of(after, line_card), "my_mark") == json.Null

    // Another nonce is another view, and a badly spelled one is a bad request.
    let other = "0.1.1." <> string.repeat("f", 32)
    let stale = mark(holder, 9, seen, line_card, "wrong", other, ready.epoch)
    assert body(stale, "code") == json.String("stale_view")
    let clearing =
      mark(holder, 10, seen, line_card, "clear", other, ready.epoch)
    assert body(clearing, "code") == json.String("stale_view")
    let odd = mark(holder, 11, seen, line_card, "wrong", "v", ready.epoch)
    assert body(odd, "code") == json.String("bad_request")
    let epoch = mark(holder, 12, seen, line_card, "wrong", view, "previous")
    assert body(epoch, "code") == json.String("stale_epoch")

    // A session the credential does not hold answers as one that does not
    // exist, for a set and for a clear.
    list.each(["useful", "clear"], fn(how) {
      let unheld = mark(holder, 13, hidden, line_card, how, view, ready.epoch)
      let nowhere =
        mark(holder, 14, unknown_session(), line_card, how, view, ready.epoch)
      assert body(unheld, "code") == json.String("not_found")
      assert field(unheld, "body") == field(nowhere, "body")
    })

    // Membership is read at the moment of each request.
    revoke(ready, holder_id, seen)
    let revoked = mark(holder, 15, seen, line_card, "useful", view, ready.epoch)
    assert body(revoked, "code") == json.String("not_found")
    assert rows(cards(holder, 16, [seen], ready.epoch)) == []
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(holder)
    Nil
  })
}

/// Removes a member's role on a session.
fn revoke(ready: root.Ready(String), principal: String, session: String) {
  let assert Ok(opened) = catalogue.open(ready.state_root <> "/catalogue.db")
    as "the catalogue opens"
  let assert Ok(_) = access.revoke_membership(opened, principal, session)
    as "the membership is removed"
  assert catalogue.close(opened) == Ok(Nil)
}

// --- caught up -----------------------------------------------------------------

pub fn a_press_stores_the_offered_point_for_the_reader_alone_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 941)
    let hidden = make_session(ready, 942)
    let _holder = member(ready, "holder", string.repeat("a", 64), Some(seen))
    store(ready, seen, written(1, view_text()))
    store(ready, hidden, written(1, view_text()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)
    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let drawn = first_row(cards(holder, 1, [seen], ready.epoch))
    let unheld = first_row(cards(owner, 2, [hidden], ready.epoch))

    // The held session is stored. The one the member does not hold is in
    // neither list.
    let pressed =
      caught_up(holder, 3, [offered(drawn), offered(unheld)], ready.epoch)
    assert field(pressed, "event") == json.String("insights.caught_up")
    assert list_of(pressed, "skipped") == []
    assert list_of(pressed, "stored")
      == [
        json.Object([
          #("session", json.String(seen)),
          #("seq", json.Int(10)),
          #("brief", json.Int(2)),
          #("at", json.Int(covers_at)),
          #("limited", json.String("no")),
        ]),
      ]

    // The reader's row now carries the mark, and the line is before it while
    // the blocker above the cover stays new. The owner has no mark.
    let after = first_row(cards(holder, 4, [seen], ready.epoch))
    assert field(card_of(after, line_card), "age") == json.String("before")
    assert field(card_of(after, row_card), "age") == json.String("new")
    assert field(first_row(cards(owner, 5, [seen], ready.epoch)), "mark")
      == json.Null

    // A reader with a mark at the current lineage, and one with no mark, get no
    // `mark_reset` (protocol-change/135, test 24).
    assert !has_member(after, "mark_reset")
    assert !has_member(
      first_row(cards(owner, 5, [seen], ready.epoch)),
      "mark_reset",
    )

    // The same press again changes nothing.
    let again = caught_up(holder, 6, [offered(drawn)], ready.epoch)
    assert list_of(again, "stored") == []
    assert list_of(again, "skipped") == [skipped(seen, "no_change")]

    // A rewind raises the lineage, so the old view is stale.
    store(ready, seen, written(2, view_text()))
    let late = caught_up(holder, 7, [offered(drawn)], ready.epoch)
    assert list_of(late, "skipped") == [skipped(seen, "stale_view")]
    let reset = first_row(cards(holder, 8, [seen], ready.epoch))
    assert field(reset, "mark") == json.Null

    // The reader's mark is of the same generation and the old lineage, so the
    // row says a rewind reset it. The owner never marked, so its row does not.
    assert field(reset, "mark_reset") == json.String("rewind")
    assert !has_member(
      first_row(cards(owner, 9, [seen], ready.epoch)),
      "mark_reset",
    )
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(holder)
    Nil
  })
}

/// A skipped entry with no field.
fn skipped(session: String, reason: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("reason", json.String(reason)),
  ])
}

pub fn a_press_for_more_than_the_copy_covers_is_lowered_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 951)
    store(ready, seen, written(1, view_text()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)
    let drawn = first_row(cards(owner, 1, [seen], ready.epoch))
    let forged =
      json.Object([
        #("session", json.String(seen)),
        #(
          "mark_to",
          json.Object([
            #("seq", json.Int(9000)),
            #("brief", json.Int(90)),
            #("at", json.Int(covers_at + 1)),
          ]),
        ),
        #("view", field(drawn, "view")),
      ])

    let assert [stored] =
      list_of(caught_up(owner, 2, [forged], ready.epoch), "stored")
    assert field(stored, "seq") == json.Int(10)
    assert field(stored, "brief") == json.Int(2)
    assert field(stored, "at") == json.Int(covers_at)
    assert field(stored, "limited") == json.String("yes")
    let _ = ffi_ws.tcp_close(owner)
    Nil
  })
}

// --- the allowance ------------------------------------------------------------

pub fn the_two_mark_commands_are_not_counted_against_the_reads_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 961)
    store(ready, seen, written(1, view_text()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    // Twelve reads are the window's places, and a thirteenth is refused.
    let drawn =
      list.fold(
        list.index_map(list.repeat(Nil, 12), fn(_, at) { at + 1 }),
        json.Null,
        fn(_, n) { first_row(cards(owner, n, [seen], ready.epoch)) },
      )
    let busy = cards(owner, 13, [seen], ready.epoch)
    assert body(busy, "message") == json.String(insight_door.busy_words)

    // Protocol 135 counts reads and not commands, so both marks still work.
    let view = word(drawn, "view")
    let set = mark(owner, 14, seen, line_card, "useful", view, ready.epoch)
    assert field(set, "event") == json.String("insights.mark")
    let pressed = caught_up(owner, 15, [offered(drawn)], ready.epoch)
    assert field(pressed, "event") == json.String("insights.caught_up")
    let _ = ffi_ws.tcp_close(owner)
    Nil
  })
}
