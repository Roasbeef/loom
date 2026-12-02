//// The Insights heads read over a real daemon socket, a real registry and a
//// real catalogue (protocol-change/135, section 7, A5).
////
//// Four things are held here. With the flag off every Insights command is
//// refused as the document says and nothing is read. With it on only
//// `sessions.insight_heads` is served, and every other Insights command is an
//// unknown command exactly as it was before the door existed. The reply for a
//// session the credential does not hold equals the reply for one that does
//// not exist, and the reader is always the authenticated credential's, whatever
//// the body says. The allowance stops the thirteenth read in a window.
////
//// Copies are written through `manager.write_insight_copy`, the call the card
//// maker will use, so the registry that owns the catalogue is the only writer.

import client/daemon/insight_door
import client/daemon/limits
import client/daemon/manager
import client/daemon/root
import client/daemon_server_test.{connect, send}
import client/deployment
import client/insights_settings
import client/session_directory
import client/session_movers
import core/agency_limits
import core/clock
import core/ids
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import host/bootstrap
import session_view/insight/copy
import storage/access
import storage/catalogue
import storage/insights
import support/internal/ffi_ws
import weft/poll

const covers_at = 1_790_000_000_000

fn field(value: JsonValue, key: String) -> JsonValue {
  let assert json.Object(fields) = value as "an object"
  let assert Ok(found) = list.key_find(fields, key) as "the field is present"
  found
}

fn body(reply: JsonValue, key: String) -> JsonValue {
  field(field(reply, "body"), key)
}

fn digest_of(token: String) -> access.Digest {
  let assert Ok(digest) =
    token
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the digest is valid"
  digest
}

/// A made-up session id, which names no registration.
fn unknown_session() -> String {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(0), 990))
  ids.session_id_to_string(id)
}

/// Runs `check` against a daemon with the Insights door in the given state.
fn with_door(
  development: insights_settings.Development,
  check: fn(root.Ready(String), Int, String) -> Nil,
) -> Nil {
  let assert Ok(door) =
    insight_door.start_clocked(development, fn() { 1_000_000 })
    as "the door's counting process starts"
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
    fn(_, ready, port, credential) { check(ready, port, credential) },
  )
}

/// Registers one session and leaves it saved.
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

  // The daemon keeps two sessions resident, and the door reads columns only,
  // so each session is stopped, once resident, and left saved.
  let assert poll.Answered(_) =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.resolve(ready.registry, id) {
        Ok(instance) -> poll.Done(instance)
        Error(_) -> poll.Retry
      }
    })
    as "the session becomes resident"
  let assert Ok(_) = manager.stop_session(ready.registry, id)
    as "the session stops"
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.get(ready.registry, id) {
        Ok(manager.View(status: manager.Saved, ..)) -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the session becomes saved"
  id
}

/// The cards column of a copy: a line, an open row, a waiting row, a gap and a
/// claim.
fn cards_column() -> String {
  let assert Ok(text) =
    copy.encode_cards([
      copy.Entry(copy.LineEntry, 5, 1, 1000),
      copy.Entry(copy.OpenEntry, 8, 0, 2000),
      copy.Entry(copy.WaitingEntry, 9, 0, 3000),
      copy.Entry(copy.GapEntry, 4, 0, 500),
      copy.Entry(copy.ClaimEntry, 12, 0, 4000),
    ])
    as "the fixture's cards column encodes"
  text
}

fn copy_at(lineage: Int, cards: String) -> insights.Copy {
  let assert Ok(view) = copy.encode_view(copy.empty_view())
    as "the empty view encodes"
  insights.Copy(
    generation: 0,
    lineage:,
    status: insights.Current,
    covers: Some(insights.Covers(entry: "e1", seq: 10, at: covers_at, brief: 2)),
    newer_records: 0,
    records_at: covers_at,
    model: Some("model-a"),
    written_at: covers_at,
    cards:,
    view:,
  )
}

/// Writes a copy and waits until the registry has stored it.
fn store(
  ready: root.Ready(String),
  session: String,
  written: insights.Copy,
) -> Nil {
  manager.write_insight_copy(ready.registry, session, written)
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.insight_heads(ready.registry, [session], reader_id: "wait") {
        Ok([head]) if head.row.lineage == written.lineage -> poll.Done(Nil)
        _ -> poll.Retry
      }
    })
    as "the copy is stored"
  Nil
}

/// A member of the daemon holding `session` as an observer, or nothing.
fn member(
  ready: root.Ready(String),
  name: String,
  token: String,
  held: option.Option(String),
) {
  let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
    as "the catalogue opens"
  let assert Ok(principal) =
    access.create_member(store, name, name, digest_of(token))
    as "the member exists"
  case held {
    Some(session) -> {
      let assert Ok(Nil) =
        access.grant(store, principal.id, session, access.Observer)
      Nil
    }
    None -> Nil
  }
  assert catalogue.close(store) == Ok(Nil)
  principal.id
}

fn request(
  sessions: List(String),
  epoch: String,
  extra: List(#(String, JsonValue)),
) -> JsonValue {
  json.Object([
    #("sessions", json.Array(list.map(sessions, json.String))),
    #("epoch", json.String(epoch)),
    ..extra
  ])
}

fn heads(socket, id: Int, sessions: List(String), epoch: String) -> JsonValue {
  send(
    socket,
    id,
    "sessions.insight_heads",
    request(sessions, epoch, []),
    within_ms: 1000,
  )
}

/// What a command no daemon has ever heard of answers.
fn unknown(socket, epoch: String) -> JsonValue {
  send(
    socket,
    900,
    "sessions.no_such_command",
    request([], epoch, []),
    within_ms: 1000,
  )
  |> fn(reply) { field(reply, "body") }
}

fn the_members(reply: JsonValue) -> List(JsonValue) {
  let assert json.Array(items) = body(reply, "heads") as "heads is a list"
  items
}

// --- the flag ---------------------------------------------------------------

pub fn with_the_flag_off_the_reads_answer_unavailable_in_135s_order_test() {
  with_door(insights_settings.DevelopmentOff, fn(ready, port, credential) {
    let seen = make_session(ready, 811)
    let #(socket, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)

    let view_token = "0.1.1." <> string.repeat("a", 32)

    // Every read, the two mark commands and the budget are `unavailable`.
    list.each(
      [
        #("sessions.insight_heads", request([seen], ready.epoch, [])),
        #("sessions.insight_cards", request([seen], ready.epoch, [])),
        #(
          "insights.mark",
          json.Object([
            #("session", json.String(seen)),
            #("card", json.String("f1")),
            #("mark", json.String("useful")),
            #("view", json.String(view_token)),
            #("epoch", json.String(ready.epoch)),
          ]),
        ),
        #(
          "insights.caught_up",
          json.Object([
            #(
              "marks",
              json.Array([
                json.Object([
                  #("session", json.String(seen)),
                  #(
                    "mark_to",
                    json.Object([
                      #("seq", json.Int(5)),
                      #("brief", json.Int(1)),
                      #("at", json.Int(1000)),
                    ]),
                  ),
                  #("view", json.String(view_token)),
                ]),
              ]),
            ),
            #("epoch", json.String(ready.epoch)),
          ]),
        ),
        #(
          "insights.budget",
          json.Object([
            #("session", json.String(seen)),
            #("grant", json.String("standard")),
            #("epoch", json.String(ready.epoch)),
          ]),
        ),
        #(
          "insights.source",
          json.Object([
            #("session", json.String(seen)),
            #("id", json.String("f1")),
            #("epoch", json.String(ready.epoch)),
          ]),
        ),
      ],
      fn(pair) {
        let reply = send(socket, 1, pair.0, pair.1, within_ms: 1000)
        assert field(reply, "event") == json.String("error")
        assert body(reply, "code") == json.String("unavailable")
        assert body(reply, "message")
          == json.String(insight_door.disabled_words)
      },
    )

    // Decoding comes first, so a bad shape is a bad request and not
    // `unavailable`; and the epoch comes before the flag.
    let many =
      list.index_map(list.repeat(Nil, 25), fn(_, seed) {
        let #(id, _) = ids.mint_session(ids.generator(clock.fixed(0), seed))
        ids.session_id_to_string(id)
      })
    let refused =
      send(
        socket,
        2,
        "sessions.insight_heads",
        request(many, ready.epoch, []),
        within_ms: 1000,
      )
    assert body(refused, "code") == json.String("bad_request")

    // Decode comes before the epoch: a shape that is wrong is `bad_request`
    // even when the epoch is stale too.
    let both =
      send(
        socket,
        2,
        "sessions.insight_heads",
        request(many, "previous-epoch", []),
        within_ms: 1000,
      )
    assert body(both, "code") == json.String("bad_request")
    let stale = heads(socket, 3, [seen], "previous-epoch")
    assert body(stale, "code") == json.String("stale_epoch")

    // The owner commands of 135 that this daemon does not serve yet are
    // unknown commands, whatever the flag says.
    let nothing = unknown(socket, ready.epoch)
    list.each(["insights.switch", "insights.delete"], fn(name) {
      let reply =
        send(socket, 4, name, request([], ready.epoch, []), within_ms: 1000)
      assert field(reply, "body") == nothing
    })
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn with_the_flag_on_only_the_heads_are_served_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 821)
    let #(socket, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)
    let nothing = unknown(socket, ready.epoch)
    assert body_of_code(nothing) == json.String("bad_request")

    // Cards, source, both mark commands, switch, delete and budget are
    // answered exactly as a command nobody has heard of: valid bodies and
    // bodies that are not valid alike.
    list.each(
      [
        "sessions.insight_cards",
        "insights.source",
        "insights.mark",
        "insights.caught_up",
        "insights.switch",
        "insights.delete",
        "insights.budget",
      ],
      fn(name) {
        let valid =
          send(
            socket,
            5,
            name,
            request([seen], ready.epoch, []),
            within_ms: 1000,
          )
        assert field(valid, "body") == nothing
        let odd = send(socket, 6, name, json.Object([]), within_ms: 1000)
        assert field(odd, "body") == nothing
      },
    )
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

fn body_of_code(body: JsonValue) -> JsonValue {
  field(body, "code")
}

// --- the heads --------------------------------------------------------------

pub fn heads_come_from_the_copy_and_leave_out_what_the_reader_cannot_read_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 831)
    let damaged = make_session(ready, 832)
    let uncopied = make_session(ready, 833)
    let hidden = make_session(ready, 834)
    let never = unknown_session()
    let _holder = member(ready, "holder", string.repeat("a", 64), Some(seen))
    let _stranger = member(ready, "stranger", string.repeat("b", 64), None)
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    // Before any copy exists nothing is read for anyone.
    let before =
      heads(owner, 1, [seen, damaged, uncopied, hidden, never], ready.epoch)
    assert body(before, "heads") == json.Array([])

    store(ready, seen, copy_at(1, cards_column()))
    store(ready, damaged, copy_at(1, "this is not a cards column"))
    store(ready, hidden, copy_at(1, cards_column()))

    // The owner holds every session. A copy with a damaged `cards` column and a
    // session with no copy have no head, and neither has an unknown one.
    let all =
      heads(owner, 2, [hidden, damaged, uncopied, never, seen], ready.epoch)
    let assert [first, second] = the_members(all)
    assert field(first, "session") == json.String(hidden)
    assert field(second, "session") == json.String(seen)
    assert field(second, "status") == json.String("current")
    assert field(second, "covers_to")
      == json.Object([#("seq", json.Int(10)), #("at", json.Int(covers_at))])
    assert field(second, "newer_records") == json.Int(0)
    assert field(second, "newer") == json.String("at_least")
    assert field(second, "records_at") == json.Int(covers_at)
    assert field(second, "written_at") == json.Int(covers_at)
    assert field(second, "open_rows") == json.Int(2)
    assert field(second, "may_wait") == json.String("yes")
    assert field(second, "gaps") == json.Int(1)
    assert field(second, "newest_card_at") == json.Int(4000)

    // With no mark there is no count, and zero would say "caught up".
    assert field(second, "mark") == json.Null
    assert field(second, "new_cards") == json.Null

    // A member holding `seen` is answered for it and for nothing else it
    // asked about.
    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let held = heads(holder, 3, [hidden, seen, never], ready.epoch)
    let assert [only] = the_members(held)
    assert field(only, "session") == json.String(seen)

    // A member holding nothing gets the answer that an unknown session gets.
    let #(stranger, _) = connect(port, string.repeat("b", 64), "/v2/control")
    let _hello = daemon_server_test.frame(stranger, within_ms: 1000)
    let none = heads(stranger, 4, [seen, hidden], ready.epoch)
    let nowhere = heads(stranger, 5, [never], ready.epoch)
    assert field(none, "body") == field(nowhere, "body")
    assert body(none, "heads") == json.Array([])

    // More than 24 ids, a repeated id and no id are refused before anything
    // is read.
    let many =
      list.index_map(list.repeat(Nil, 25), fn(_, seed) {
        let #(id, _) = ids.mint_session(ids.generator(clock.fixed(0), seed))
        ids.session_id_to_string(id)
      })
    list.each(
      [
        request(many, ready.epoch, []),
        request([seen, seen], ready.epoch, []),
        request([], ready.epoch, []),
      ],
      fn(refused) {
        let reply =
          send(owner, 6, "sessions.insight_heads", refused, within_ms: 1000)
        assert body(reply, "code") == json.String("bad_request")
      },
    )
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(holder)
    let _ = ffi_ws.tcp_close(stranger)
    Nil
  })
}

pub fn a_reader_is_counted_against_its_own_mark_and_never_a_forged_one_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 841)
    let holder_id = member(ready, "holder", string.repeat("a", 64), Some(seen))
    let assert Ok(owner_principal) =
      manager.authenticate(ready.registry, digest_of(credential))
      as "the owner authenticates"
    store(ready, seen, copy_at(1, cards_column()))

    // The holder presses at record 8. The owner never pressed.
    let assert Ok([head]) =
      manager.insight_heads(ready.registry, [seen], reader_id: holder_id)
    let assert Ok([insights.Stored(..)]) =
      manager.insight_press(ready.registry, [
        insights.Press(
          session_id: seen,
          reader_id: holder_id,
          generation: 0,
          lineage: 1,
          nonce: head.row.nonce,
          seq: 8,
          brief: 1,
          at: covers_at,
          pressed_at: covers_at,
        ),
      ])
      as "the press is stored"
    let assert Ok([stored]) =
      manager.insight_heads(ready.registry, [seen], reader_id: holder_id)
    let assert Some(caught_up) = stored.caught_up

    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    // The holder's mark applies: a waiting row at 9 and a claim at 12 are
    // beyond 8, the line (5, since 1) and the row at 8 are not.
    let mine = the_members(heads(holder, 1, [seen], ready.epoch))
    let assert [mine] = mine
    assert field(mine, "new_cards") == json.Int(2)
    assert field(mine, "mark")
      == json.Object([
        #("seq", json.Int(caught_up.seq)),
        #("brief", json.Int(caught_up.brief)),
        #("at", json.Int(caught_up.at)),
      ])

    // Nobody sees another person's mark: the owner has none.
    let assert [theirs] = the_members(heads(owner, 2, [seen], ready.epoch))
    assert field(theirs, "new_cards") == json.Null
    assert field(theirs, "mark") == json.Null

    // The body names no reader. A `reader`, a `principal` or a `credential`
    // member naming someone else changes nothing: the holder still reads as
    // the holder and the owner as the owner.
    let forged =
      request([seen], ready.epoch, [
        #("reader", json.String(holder_id)),
        #("principal", json.String(holder_id)),
        #("credential", json.String(string.repeat("a", 64))),
      ])
    let as_owner =
      send(owner, 3, "sessions.insight_heads", forged, within_ms: 1000)
    let assert [still_theirs] = the_members(as_owner)
    assert field(still_theirs, "new_cards") == json.Null
    let forged_by_holder =
      request([seen], ready.epoch, [
        #("reader", json.String(owner_principal.id)),
        #("principal", json.String(owner_principal.id)),
      ])
    let as_holder =
      send(
        holder,
        4,
        "sessions.insight_heads",
        forged_by_holder,
        within_ms: 1000,
      )
    let assert [still_mine] = the_members(as_holder)
    assert field(still_mine, "new_cards") == json.Int(2)

    // A rewind raises the lineage, which resets the mark: no count at all.
    store(ready, seen, copy_at(2, cards_column()))
    let assert [reset] = the_members(heads(holder, 5, [seen], ready.epoch))
    assert field(reset, "new_cards") == json.Null
    assert field(reset, "mark") == json.Null
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(holder)
    Nil
  })
}

// --- the allowance ----------------------------------------------------------

pub fn the_thirteenth_read_in_a_window_is_refused_for_that_credential_only_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let seen = make_session(ready, 851)
    let _holder = member(ready, "holder", string.repeat("a", 64), Some(seen))
    store(ready, seen, copy_at(1, cards_column()))
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)

    // Commands are not counted: fifteen others change nothing.
    list.each(counting(1, 15), fn(n) {
      let reply = send(owner, n, "status", json.Object([]), within_ms: 1000)
      assert field(reply, "event") == json.String("status")
    })

    // Twelve reads are served, in a window of 4,000 ms or any shorter time.
    list.each(counting(1, 12), fn(n) {
      let reply = heads(owner, 100 + n, [seen], ready.epoch)
      assert field(reply, "event") == json.String("sessions.insight_heads")
    })

    // The thirteenth is refused with fixed words, whatever it names, and a
    // body that tries to name another credential does not help.
    let busy = heads(owner, 113, [seen], ready.epoch)
    assert field(busy, "event") == json.String("error")
    assert body(busy, "code") == json.String("unavailable")
    assert body(busy, "message") == json.String(insight_door.busy_words)
    let pretending =
      send(
        owner,
        114,
        "sessions.insight_heads",
        request([seen], ready.epoch, [
          #("credential", json.String(string.repeat("a", 64))),
          #("reader", json.String("someone-else")),
        ]),
        within_ms: 1000,
      )
    assert body(pretending, "code") == json.String("unavailable")

    // A second socket of the same credential shares the allowance.
    let #(again, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(again, within_ms: 1000)
    let shared = heads(again, 115, [seen], ready.epoch)
    assert body(shared, "code") == json.String("unavailable")

    // Another credential is not limited by this one.
    let #(holder, _) = connect(port, string.repeat("a", 64), "/v2/control")
    let _hello = daemon_server_test.frame(holder, within_ms: 1000)
    let fresh = heads(holder, 116, [seen], ready.epoch)
    assert field(fresh, "event") == json.String("sessions.insight_heads")
    let _ = ffi_ws.tcp_close(owner)
    let _ = ffi_ws.tcp_close(again)
    let _ = ffi_ws.tcp_close(holder)
    Nil
  })
}

/// The integers from `first` to `last`, both included.
fn counting(first: Int, last: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, last - first + 1), fn(_, at) { first + at })
}

// --- the stubs the catalogue writes -----------------------------------------

pub fn heads_carry_the_status_of_a_row_with_no_cards_test() {
  with_door(insights_settings.DevelopmentOn, fn(ready, port, credential) {
    let rows = [
      #(make_session(ready, 861), insights.Off, "off", "exact"),
      #(make_session(ready, 862), insights.Failed, "failed", "exact"),
      #(make_session(ready, 863), insights.TooLarge, "too_large", "exact"),
    ]
    list.each(rows, fn(row) {
      store(
        ready,
        row.0,
        insights.Copy(..copy_at(1, ""), status: row.1, covers: None, view: ""),
      )
    })
    let #(owner, _) = connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(owner, within_ms: 1000)
    let reply = heads(owner, 1, list.map(rows, fn(row) { row.0 }), ready.epoch)

    // An empty column is no cards, so the status reaches the app. With no
    // mark there is no count, and with no cards nothing is open, waiting or
    // unreadable, so none of these rows says that the reader is caught up.
    let assert [first, second, third] = the_members(reply)
    list.each([first, second, third], fn(head) {
      assert field(head, "new_cards") == json.Null
      assert field(head, "mark") == json.Null
      assert field(head, "covers_to") == json.Null
      assert field(head, "open_rows") == json.Int(0)
      assert field(head, "may_wait") == json.String("no")
      assert field(head, "gaps") == json.Int(0)
      assert field(head, "newest_card_at") == json.Null
    })
    assert field(first, "status") == json.String("off")
    assert field(second, "status") == json.String("failed")
    assert field(third, "status") == json.String("too_large")
    assert field(third, "newer") == json.String("exact")
    let _ = ffi_ws.tcp_close(owner)
    Nil
  })
}
