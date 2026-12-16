//// `insights.switch` over a real daemon socket, a real registry and a real
//// catalogue (protocol-change/135, section 7): the order of checks, who may
//// press, the flag, and the wire refusals. The running session is a recorder,
//// so what reached it is asserted and nothing is sent.

import client/daemon/attention_door
import client/daemon/insight_door
import client/daemon/insight_home
import client/daemon/limits
import client/daemon/manager
import client/daemon/root
import client/daemon_server_test.{connect, send}
import client/deployment
import client/insight_recipient.{type Recipient}
import client/insights_settings
import client/session_directory
import client/session_insight/switch
import client/session_movers
import core/agency_limits
import core/clock
import core/ids
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/string
import host/bootstrap
import storage/access
import support/insight_routes as routes
import web_view/insights_pane

fn field(value: JsonValue, key: String) -> JsonValue {
  let assert json.Object(fields) = value as "an object"
  let assert Ok(found) = list.key_find(fields, key) as "the field is present"
  found
}

fn code(reply: JsonValue) -> JsonValue {
  field(field(reply, "body"), "code")
}

fn recipient() -> Recipient {
  routes.route(routes.catalogue()).recipient
}

/// What the recorder holds: the presses that reached it, oldest first.
type Recorded {
  Pressed(String, switch.Change)
  Taken(reply: Subject(List(#(String, switch.Change))))
}

/// A recorder in its own process, so the daemon and the test body, which run in
/// different processes, both reach it.
fn recorder() -> Subject(Recorded) {
  let assert Ok(started) =
    actor.new([])
    |> actor.on_message(fn(held, message) {
      case message {
        Pressed(session, change) -> actor.continue([#(session, change), ..held])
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

/// The presses since the last call. The daemon's reply was received first, so
/// a press behind it has been sent.
fn presses(recorded: Subject(Recorded)) -> List(#(String, switch.Change)) {
  process.call(recorded, waiting: 1000, sending: Taken)
}

/// A daemon whose running sessions answer each press with `answer`, recording
/// the session and change.
fn with_press(
  development: insights_settings.Development,
  answer: Result(Nil, insight_door.PressRefused),
  check: fn(root.Ready(String), Int, String, Subject(Recorded)) -> Nil,
) -> Nil {
  with_door(development, answer, fn(_, ready, port, credential, pressed) {
    check(ready, port, credential, pressed)
  })
}

/// `with_press`, with the door that the daemon was built on handed to the check,
/// so a test can call `insight_door.switched` over the real registry.
fn with_door(
  development: insights_settings.Development,
  answer: Result(Nil, insight_door.PressRefused),
  check: fn(
    insight_door.Door,
    root.Ready(String),
    Int,
    String,
    Subject(Recorded),
  ) -> Nil,
) -> Nil {
  let pressed = recorder()
  let assert Ok(door) =
    insight_door.start_clocked(development, fn() { 1_000_000 })
    as "the door starts"
  let door =
    insight_door.with_switch(door, fn(session, change) {
      process.send(pressed, Pressed(session, change))
      answer
    })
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
    fn(_, ready, port, credential) {
      check(door, ready, port, credential, pressed)
    },
  )
}

fn make_session(ready: root.Ready(String), seed: Int) -> String {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(0), seed))
  let id = ids.session_id_to_string(id)
  let assert Ok(_) =
    manager.create(
      ready.registry,
      manager.Creation(
        id,
        ready.state_root,
        id,
        "",
        None,
        None,
        "",
        "",
        agency_limits.empty,
        None,
      ),
      directory: ready.sessions_directory,
      generator: ids.generator(clock.fixed(0), seed),
    )
    as "the session is created"
  id
}

fn on_body(session: String, epoch: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("switch", json.String("on")),
    #("recipient", insight_recipient.to_json(recipient())),
    #("epoch", json.String(epoch)),
  ])
}

fn off_body(session: String, epoch: String) -> JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("switch", json.String("off")),
    #("epoch", json.String(epoch)),
  ])
}

fn press(socket, id: Int, body: JsonValue) -> JsonValue {
  send(socket, id, "insights.switch", body, within_ms: 1000)
}

pub fn the_owner_turns_a_running_session_on_and_off_test() {
  with_press(
    insights_settings.DevelopmentOn,
    Ok(Nil),
    fn(ready, port, credential, pressed) {
      let session = make_session(ready, 911)
      let #(socket, _) = connect(port, credential, "/v2/control")
      let _hello = daemon_server_test.frame(socket, within_ms: 1000)

      let reply = press(socket, 1, on_body(session, ready.epoch))
      assert field(reply, "event") == json.String("insights.switch")
      assert field(field(reply, "body"), "insights_switch")
        == json.Object([
          #("session", json.String(session)),
          #("switch", json.String("on")),
        ])
      assert presses(pressed) == [#(session, switch.TurnOn(recipient()))]

      let _ = press(socket, 2, off_body(session, ready.epoch))
      assert presses(pressed) == [#(session, switch.TurnOff)]

      // A stale epoch, and a session nobody holds, reach no session.
      assert code(press(socket, 3, on_body(session, "stale")))
        == json.String("stale_epoch")
      let #(other, _) = ids.mint_session(ids.generator(clock.fixed(0), 912))
      assert code(press(
          socket,
          4,
          on_body(ids.session_id_to_string(other), ready.epoch),
        ))
        == json.String("not_found")
      assert presses(pressed) == []
    },
  )
}

pub fn with_the_flag_off_only_turning_off_reaches_a_session_test() {
  with_press(
    insights_settings.DevelopmentOff,
    Ok(Nil),
    fn(ready, port, credential, pressed) {
      let session = make_session(ready, 913)
      let #(socket, _) = connect(port, credential, "/v2/control")
      let _hello = daemon_server_test.frame(socket, within_ms: 1000)

      assert code(press(socket, 1, on_body(session, ready.epoch)))
        == json.String("unavailable")
      assert presses(pressed) == []

      let reply = press(socket, 2, off_body(session, ready.epoch))
      assert field(reply, "event") == json.String("insights.switch")
      assert presses(pressed) == [#(session, switch.TurnOff)]
    },
  )
}

pub fn a_changed_route_answers_with_the_current_recipient_test() {
  let current = routes.route(routes.moved_catalogue())
  with_press(
    insights_settings.DevelopmentOn,
    Error(
      insight_door.Refused(switch.RouteChanged(current.recipient, "made words")),
    ),
    fn(ready, port, credential, _) {
      let session = make_session(ready, 914)
      let #(socket, _) = connect(port, credential, "/v2/control")
      let _hello = daemon_server_test.frame(socket, within_ms: 1000)

      let reply = press(socket, 1, on_body(session, ready.epoch))
      let body = field(reply, "body")
      assert field(body, "code") == json.String("conflict")
      assert field(body, "recipient")
        == insight_recipient.to_json(current.recipient)
      assert field(body, "words") == json.String("made words")
    },
  )
}

pub fn a_session_that_is_not_running_says_so_test() {
  with_press(
    insights_settings.DevelopmentOn,
    Error(insight_door.NotResident),
    fn(ready, port, credential, _) {
      let session = make_session(ready, 915)
      let #(socket, _) = connect(port, credential, "/v2/control")
      let _hello = daemon_server_test.frame(socket, within_ms: 1000)

      assert code(press(socket, 1, on_body(session, ready.epoch)))
        == json.String("not_resident")
    },
  )
}

/// A page's daemon that holds only the switch, over the real door and registry.
fn switching_over(
  door: insight_door.Door,
  ready: root.Ready(String),
  digest: access.Digest,
) -> insight_home.Daemon {
  let refused = fn(_) { Error(attention_refusal()) }
  insight_home.Daemon(
    doing: fn(_) { [] },
    heads: refused,
    cards: refused,
    place: fn() { Ok(Nil) },
    mark: fn(_, _, _, _) { Error(attention_refusal()) },
    caught_up: fn(_) { Error(attention_refusal()) },
    source: fn(_, _) { Error(attention_refusal()) },
    switch: fn(session, change) {
      insight_door.switched(door, ready.registry, digest, session, change)
    },
    erase: fn(session) {
      insight_door.erased(door, ready.registry, digest, session)
    },
  )
}

fn attention_refusal() {
  attention_door.Refusal("unavailable", "not used here")
}

/// The page's switch over the real door: the door's changed-route refusal reaches
/// the page as the approval, and approving sends that recipient to the press as
/// a turn-on of exactly that recipient.
pub fn the_page_switch_over_the_real_door_approves_the_current_route_test() {
  let current = routes.route(routes.moved_catalogue())
  with_door(
    insights_settings.DevelopmentOn,
    Error(
      insight_door.Refused(switch.RouteChanged(current.recipient, "made words")),
    ),
    fn(door, ready, _port, credential, pressed) {
      let session = make_session(ready, 915)
      let assert Ok(digest) =
        credential
        |> bit_array.from_string
        |> bootstrap.sha256
        |> bit_array.base16_encode
        |> string.lowercase
        |> access.credential_digest
        as "the owner's digest is valid"
      let page =
        insight_home.Page(
          standing: fn() { Ok(Nil) },
          sessions: fn() { Ok([]) },
          attention: fn(_) { [] },
          saved: fn(_) { [] },
        )
      let press =
        insight_home.switcher(
          switching_over(door, ready, digest),
          page,
          session,
          fn(work) { work() },
        )
      let answers = process.new_subject()

      press(insights_pane.ReadRecipient, fn(answer) {
        process.send(answers, answer)
      })
      let assert Ok(insights_pane.Approval(recipient:, words:)) =
        process.receive(answers, 1000)
      assert words == "made words"
      assert recipient == insight_recipient.to_json(current.recipient)

      // The read reached the press as a turn-on with the probe's recipient.
      let assert [#(read_session, switch.TurnOn(_))] = presses(pressed)
      assert read_session == session

      // Approving returns the recipient exactly as the daemon gave it.
      press(insights_pane.TurnOn(recipient), fn(answer) {
        process.send(answers, answer)
      })
      let _ = process.receive(answers, 1000)
      assert presses(pressed) == [#(session, switch.TurnOn(current.recipient))]
    },
  )
}
