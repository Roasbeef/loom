//// `insights.source` and `insights.delete` over a real daemon socket, a real
//// registry and a real catalogue (protocol-change/135, section 7): the order
//// of checks, who may ask, the flag, the refusals, and what a deletion leaves
//// in the catalogue. The running session is a fake that records what reached
//// it, so nothing is read from a store and nothing is sent to a model.

import client/daemon/insight_door
import client/daemon/limits
import client/daemon/manager
import client/daemon/root
import client/daemon_insight_door_test.{body, field, make_session, member, store}
import client/daemon_server_test.{connect, send}
import client/deployment
import client/insights_settings
import client/session_directory
import client/session_insight/erase
import client/session_insight/sources
import client/session_movers
import core/json.{type JsonValue}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/string
import session_view/insight/copy
import session_view/insight/reply
import storage/catalogue
import storage/insights
import support/internal/ffi_ws

/// What the recorder holds: the calls that reached a running session.
type Recorded {
  Called(String)
  Taken(reply: Subject(List(String)))
}

fn recorder() -> Subject(Recorded) {
  let assert Ok(started) =
    actor.new([])
    |> actor.on_message(fn(held, message) {
      case message {
        Called(call) -> actor.continue([call, ..held])
        Taken(reply) -> {
          process.send(reply, list.reverse(held))
          actor.continue([])
        }
      }
    })
    |> actor.start
    as "the recorder starts"
  started.data
}

fn calls(recorded: Subject(Recorded)) -> List(String) {
  process.call(recorded, waiting: 1000, sending: Taken)
}

/// What the fake running session answers.
type Answers {
  Answers(
    erase: Result(erase.Outcome, insight_door.Running(erase.Refusal)),
    source: Result(List(reply.Record), insight_door.Running(sources.Refusal)),
  )
}

fn a_record() -> reply.Record {
  reply.Record(
    entry: "entry-1",
    seq: Some(4),
    at: Some(5000),
    by: reply.PersonRole,
    name: Some("Alice"),
    text: "go ahead",
    clipped: reply.Complete,
  )
}

fn running() -> Answers {
  Answers(
    erase: Ok(erase.Erased(generation: 3, lineage: 2)),
    source: Ok([a_record()]),
  )
}

fn with_session(
  development: insights_settings.Development,
  answers: Answers,
  check: fn(root.Ready(String), Int, String, Subject(Recorded)) -> Nil,
) -> Nil {
  let seen = recorder()
  let assert Ok(door) =
    insight_door.start_clocked(development, fn() { 1_000_000 })
    as "the door starts"
  let door =
    insight_door.with_seam(
      door,
      insight_door.Reach(
        press: fn(_, _) { Error(insight_door.NotResident) },
        erase: fn(session) {
          process.send(seen, Called("erase " <> session))
          answers.erase
        },
        source: fn(session, id) {
          process.send(seen, Called("source " <> session <> " " <> id))
          answers.source
        },
      ),
    )
  daemon_server_test.fixture_insighting(
    limits.defaults,
    fn(_) { None },
    fn(_) { None },
    daemon_server_test.refusing_strand_send,
    fn(record, _domain, _services, _owner, _directory) { Ok(record.id) },
    session_directory.none(),
    session_movers.idle(),
    deployment.alone("nonode@nohost"),
    None,
    None,
    door,
    fn(_, ready, port, credential) { check(ready, port, credential, seen) },
  )
}

fn code(reply: JsonValue) -> JsonValue {
  body(reply, "code")
}

fn source_body(session: String, id: String, epoch: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("id", json.String(id)),
    #("epoch", json.String(epoch)),
  ])
}

fn delete_body(session: String, epoch: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("confirm", json.String("delete_insights")),
    #("epoch", json.String(epoch)),
  ])
}

fn asked_source(socket, n: Int, session: String, id: String, epoch: String) {
  send(
    socket,
    n,
    "insights.source",
    source_body(session, id, epoch),
    within_ms: 1000,
  )
}

fn asked_delete(socket, n: Int, session: String, epoch: String) {
  send(
    socket,
    n,
    "insights.delete",
    delete_body(session, epoch),
    within_ms: 1000,
  )
}

fn opened(port: Int, token: String) {
  let #(socket, _) = connect(port, token, "/v2/control")
  let _hello = daemon_server_test.frame(socket, within_ms: 1000)
  socket
}

// --- insights.source ---------------------------------------------------------

pub fn the_records_behind_a_card_are_read_from_the_running_session_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1101)
      let socket = opened(port, credential)

      let reply = asked_source(socket, 1, session, "f41", ready.epoch)
      assert field(reply, "event") == json.String("insights.source")
      assert body(reply, "session") == json.String(session)
      assert body(reply, "id") == json.String("f41")
      let assert json.Array([one]) = body(reply, "records") as "one record"
      assert field(one, "entry") == json.String("entry-1")
      assert field(one, "by") == json.String("person")
      assert field(one, "name") == json.String("Alice")
      assert field(one, "text") == json.String("go ahead")
      assert field(one, "clipped") == json.String("no")
      assert calls(seen) == ["source " <> session <> " f41"]
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn an_observer_reads_and_a_member_without_the_session_does_not_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, _credential, seen) {
      let session = make_session(ready, 1102)
      let _watcher =
        member(ready, "watcher", string.repeat("a", 64), Some(session))
      let _stranger = member(ready, "stranger", string.repeat("b", 64), None)

      let watcher = opened(port, string.repeat("a", 64))
      let reply = asked_source(watcher, 1, session, "f1", ready.epoch)
      assert field(reply, "event") == json.String("insights.source")

      // A session nobody holds is refused as one that does not exist, and
      // reaches nothing.
      let stranger = opened(port, string.repeat("b", 64))
      let hidden = asked_source(stranger, 2, session, "f1", ready.epoch)
      let nowhere =
        asked_source(
          stranger,
          3,
          daemon_insight_door_test.unknown_session(),
          "f1",
          ready.epoch,
        )
      assert code(hidden) == json.String("not_found")
      assert field(hidden, "body") == field(nowhere, "body")
      assert calls(seen) == ["source " <> session <> " f1"]
      let _ = ffi_ws.tcp_close(watcher)
      let _ = ffi_ws.tcp_close(stranger)
      Nil
    },
  )
}

pub fn a_source_is_refused_in_135s_order_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1103)
      let socket = opened(port, credential)

      // Decode comes first, then the epoch.
      assert code(asked_source(socket, 1, session, "", "stale"))
        == json.String("bad_request")
      assert code(asked_source(socket, 2, session, "f1", "stale"))
        == json.String("stale_epoch")
      assert calls(seen) == []
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn with_the_flag_off_a_source_is_unavailable_test() {
  with_session(
    insights_settings.DevelopmentOff,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1104)
      let socket = opened(port, credential)

      let reply = asked_source(socket, 1, session, "f1", ready.epoch)
      assert code(reply) == json.String("unavailable")
      assert body(reply, "message") == json.String(insight_door.disabled_words)
      assert calls(seen) == []
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn each_way_a_source_can_fail_has_its_own_code_test() {
  let cases = [
    #(Error(insight_door.NotRunning), "not_resident"),
    #(Error(insight_door.Declined(sources.NotFound)), "not_found"),
    #(Error(insight_door.Declined(sources.Unreadable)), "unavailable"),
  ]
  list.index_map(cases, fn(one, index) {
    with_session(
      insights_settings.DevelopmentOn,
      Answers(..running(), source: one.0),
      fn(ready, port, credential, _) {
        let session = make_session(ready, 1110 + index)
        let socket = opened(port, credential)
        assert code(asked_source(socket, 1, session, "f1", ready.epoch))
          == json.String(one.1)
        let _ = ffi_ws.tcp_close(socket)
        Nil
      },
    )
  })
  Nil
}

pub fn a_source_spends_one_of_the_credentials_reads_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1105)
      let socket = opened(port, credential)

      // 12 reads in the window, and the 13th is refused before the session is
      // asked.
      list.each(int.range(from: 1, to: 13, with: [], run: list.prepend), fn(n) {
        assert field(
            asked_source(socket, n, session, "f1", ready.epoch),
            "event",
          )
          == json.String("insights.source")
      })
      let refused = asked_source(socket, 13, session, "f1", ready.epoch)
      assert code(refused) == json.String("unavailable")
      assert body(refused, "message") == json.String(insight_door.busy_words)
      assert list.length(calls(seen)) == 12
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

// --- insights.delete ---------------------------------------------------------

fn a_copy() -> insights.Copy {
  let assert Ok(view) = copy.encode_view(copy.empty_view())
    as "the view encodes"
  let assert Ok(cards) =
    copy.encode_cards([copy.Entry(copy.OpenEntry, 8, 0, 2000)])
    as "the cards encode"
  insights.Copy(
    generation: 2,
    lineage: 2,
    status: insights.Current,
    covers: Some(insights.Covers(entry: "e1", seq: 10, at: 9000, brief: 2)),
    newer_records: 0,
    records_at: 9000,
    model: Some("model-a"),
    written_at: 9000,
    cards:,
    view:,
  )
}

fn the_head(ready: root.Ready(String), session: String, reader: String) {
  let assert Ok([head]) =
    manager.insight_heads(ready.registry, [session], reader_id: reader)
    as "the session has a copy"
  head
}

pub fn the_owner_deletes_and_the_copy_and_marks_go_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1201)
      let assert Ok(owner) =
        manager.authenticate(
          ready.registry,
          daemon_insight_door_test.digest_of(credential),
        )
        as "the owner authenticates"
      store(ready, session, a_copy())

      // The owner is caught up on the copy before the delete.
      let row = the_head(ready, session, owner.id).row
      let assert Ok([insights.Stored(..)]) =
        manager.insight_press(ready.registry, [
          insights.Press(
            session_id: session,
            reader_id: owner.id,
            generation: 2,
            lineage: 2,
            nonce: row.nonce,
            seq: 5,
            brief: 1,
            at: 1000,
            pressed_at: 9500,
          ),
        ])
        as "a press is stored"
      assert the_head(ready, session, owner.id).caught_up != None

      let socket = opened(port, credential)
      let reply = asked_delete(socket, 1, session, ready.epoch)
      assert field(reply, "event") == json.String("insights.delete")
      assert body(reply, "insights_delete")
        == json.Object([
          #("session", json.String(session)),
          #("generation", json.Int(3)),
        ])
      assert calls(seen) == ["erase " <> session]

      // The copy is the stub of the next generation: off, no cards, and no
      // reader's mark.
      let after = the_head(ready, session, owner.id)
      assert after.row.status == insights.Off
      assert after.row.generation == 3
      assert after.row.lineage == 2
      assert after.cards == ""
      assert after.caught_up == None

      // The heads read says the session is off, with nothing to count.
      let heads =
        send(
          socket,
          2,
          "sessions.insight_heads",
          json.Object([
            #("sessions", json.Array([json.String(session)])),
            #("epoch", json.String(ready.epoch)),
          ]),
          within_ms: 1000,
        )
      let assert json.Array([head]) = body(heads, "heads") as "one head"
      assert field(head, "status") == json.String("off")
      assert field(head, "open_rows") == json.Int(0)

      // A second call reaches the session again, and the fake answers the same
      // generation, which the door writes as the same stub.
      let again = asked_delete(socket, 3, session, ready.epoch)
      assert body(again, "insights_delete")
        == json.Object([
          #("session", json.String(session)),
          #("generation", json.Int(3)),
        ])
      assert calls(seen) == ["erase " <> session]
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn a_deletion_survives_a_restart_and_so_does_a_copy_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, _) {
      let kept = make_session(ready, 1202)
      let deleted = make_session(ready, 1203)
      store(ready, kept, a_copy())
      store(ready, deleted, a_copy())
      let socket = opened(port, credential)
      let _ = asked_delete(socket, 1, deleted, ready.epoch)
      let _ = ffi_ws.tcp_close(socket)

      // A fresh handle on the catalogue file is what a restarted daemon reads.
      let assert Ok(fresh) = catalogue.open(ready.state_root <> "/catalogue.db")
        as "the catalogue opens again"
      let assert Ok([first, second]) =
        insights.heads(fresh, [kept, deleted], reader_id: "reader")
        as "both sessions read"
      assert first.row.status == insights.Current
      assert first.cards == a_copy().cards
      assert second.row.status == insights.Off
      assert second.row.generation == 3
      assert second.cards == ""
      assert catalogue.close(fresh) == Ok(Nil)
      Nil
    },
  )
}

pub fn only_the_owner_deletes_and_the_flag_does_not_matter_test() {
  list.each(
    [insights_settings.DevelopmentOn, insights_settings.DevelopmentOff],
    fn(development) {
      with_session(development, running(), fn(ready, port, credential, seen) {
        let session = make_session(ready, 1204)
        let _watcher =
          member(ready, "watcher", string.repeat("a", 64), Some(session))
        let _stranger = member(ready, "stranger", string.repeat("b", 64), None)

        // An observer is forbidden and a stranger finds no session, and
        // neither reaches the running session.
        let watcher = opened(port, string.repeat("a", 64))
        assert code(asked_delete(watcher, 1, session, ready.epoch))
          == json.String("forbidden")
        let stranger = opened(port, string.repeat("b", 64))
        assert code(asked_delete(stranger, 2, session, ready.epoch))
          == json.String("not_found")
        assert calls(seen) == []

        // The owner deletes with the flag on or off.
        let owner = opened(port, credential)
        assert field(asked_delete(owner, 3, session, ready.epoch), "event")
          == json.String("insights.delete")
        assert calls(seen) == ["erase " <> session]
        let _ = ffi_ws.tcp_close(watcher)
        let _ = ffi_ws.tcp_close(stranger)
        let _ = ffi_ws.tcp_close(owner)
        Nil
      })
    },
  )
}

pub fn a_delete_is_refused_in_135s_order_test() {
  with_session(
    insights_settings.DevelopmentOn,
    running(),
    fn(ready, port, credential, seen) {
      let session = make_session(ready, 1205)
      let socket = opened(port, credential)

      // The confirmation word is part of the shape, and the epoch is next.
      let unconfirmed =
        send(
          socket,
          1,
          "insights.delete",
          json.Object([
            #("session", json.String(session)),
            #("confirm", json.String("yes")),
            #("epoch", json.String(ready.epoch)),
          ]),
          within_ms: 1000,
        )
      assert code(unconfirmed) == json.String("bad_request")
      assert code(asked_delete(socket, 2, session, "stale"))
        == json.String("stale_epoch")
      assert calls(seen) == []
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn a_saved_session_cannot_be_deleted_and_keeps_its_copy_test() {
  with_session(
    insights_settings.DevelopmentOn,
    Answers(..running(), erase: Error(insight_door.NotRunning)),
    fn(ready, port, credential, _) {
      let session = make_session(ready, 1206)
      store(ready, session, a_copy())
      let socket = opened(port, credential)

      assert code(asked_delete(socket, 1, session, ready.epoch))
        == json.String("not_resident")
      assert the_head(ready, session, "reader").row.status == insights.Current
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn a_session_never_switched_on_has_nothing_to_delete_test() {
  with_session(
    insights_settings.DevelopmentOn,
    Answers(..running(), erase: Ok(erase.NothingStored)),
    fn(ready, port, credential, _) {
      let session = make_session(ready, 1207)
      let socket = opened(port, credential)

      let reply = asked_delete(socket, 1, session, ready.epoch)
      assert body(reply, "insights_delete")
        == json.Object([
          #("session", json.String(session)),
          #("generation", json.Int(0)),
        ])

      // No copy was made for it, so it is still not read.
      assert manager.insight_heads(ready.registry, [session], reader_id: "r")
        == Ok([])
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}

pub fn each_way_a_delete_can_fail_has_its_own_code_test() {
  // 135, section 4: a store that could not be read or written is `busy` (the
  // word section 7 reserves for it), and one that lost every race is
  // `conflict`.
  let cases = [
    #(Error(insight_door.Declined(erase.Busy)), "busy"),
    #(Error(insight_door.Declined(erase.Contended)), "conflict"),
  ]
  list.index_map(cases, fn(one, index) {
    with_session(
      insights_settings.DevelopmentOn,
      Answers(..running(), erase: one.0),
      fn(ready, port, credential, _) {
        let session = make_session(ready, 1208 + index)
        let socket = opened(port, credential)
        assert code(asked_delete(socket, 1, session, ready.epoch))
          == json.String(one.1)
        let _ = ffi_ws.tcp_close(socket)
        Nil
      },
    )
  })
  Nil
}

pub fn cells_cleared_with_no_control_cell_make_no_stub_test() {
  with_session(
    insights_settings.DevelopmentOn,
    Answers(..running(), erase: Ok(erase.Cleared)),
    fn(ready, port, credential, _) {
      let session = make_session(ready, 1210)
      let socket = opened(port, credential)
      let reply = asked_delete(socket, 1, session, ready.epoch)
      assert body(reply, "insights_delete")
        == json.Object([
          #("session", json.String(session)),
          #("generation", json.Int(0)),
        ])
      assert manager.insight_heads(ready.registry, [session], reader_id: "r")
        == Ok([])
      let _ = ffi_ws.tcp_close(socket)
      Nil
    },
  )
}
