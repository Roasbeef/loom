//// `/permissions`: the words it parses to, the numbered rows a listing
//// prints, and what each forget sends over a real attached lane
//// (protocol-change/073).
////
//// The lane is the one `evolution_lane_test` builds: an adopted lane and a
//// credited transfer that leaves it ready. A typed listing is a read, and its
//// reply is written to the transcript because the operator asked for it. A
//// forget by row number echoes the sequence of the board the row was read
//// from. The daemon's refusal of either is the operator's to read, and a
//// refused forget is followed by a fresh listing rather than a silent one, so
//// a row number is never resolved against rows the operator has not seen.

import core/codec
import core/json
import core/message
import core/usage_evidence
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import session_view/command
import session_view/commands
import session_view/connection_event
import session_view/event_fold
import session_view/inbox
import session_view/lane_fold
import session_view/model.{type Shared, Shared} as session_model
import session_view/msg
import session_view/protocol
import session_view/remembered
import session_view/session_channel
import session_view/shared_set
import session_view/snapshot
import session_view/step
import session_view/step_effect
import session_view/surfaces
import session_view/transcript_line
import session_view/worktree_view

// --- the command and the rows --------------------------------------------------

pub fn permissions_alone_lists_and_takes_no_row_test() {
  assert command.parse("/permissions")
    == command.Session(command.PermissionsShow)
  assert command.parse("  /permissions  ")
    == command.Session(command.PermissionsShow)
}

pub fn a_forget_names_a_row_and_forget_all_names_everything_test() {
  assert command.parse("/permissions forget 2")
    == command.Session(command.PermissionsForget(row: 2))
  assert command.parse("/permissions forget-all")
    == command.Session(command.PermissionsForgetAll)
}

// A row that is not a number is refused before it is sent, and the word the
// operator typed is shown back: nothing is guessed from it. Row zero is not
// a row any listing prints.
pub fn a_forget_whose_row_is_not_a_number_is_refused_test() {
  assert command.parse("/permissions forget x")
    == command.Session(command.PermissionsRowInvalid(word: "x"))
  assert command.parse("/permissions forget 0")
    == command.Session(command.PermissionsRowInvalid(word: "0"))
  assert command.parse("/permissions forget")
    == command.Session(command.MissingArgument("permissions forget"))
}

// `clear` is deliberately not a spelling. Read as a wildcard, it would forget
// everything on a word that may have meant an empty listing.
pub fn another_word_is_refused_and_clear_is_no_wildcard_test() {
  assert command.parse("/permissions bogus")
    == command.Session(command.PermissionsArgument(word: "bogus"))
  assert command.parse("/permissions clear")
    == command.Session(command.PermissionsArgument(word: "clear"))
}

pub fn the_palette_and_the_help_offer_the_command_test() {
  let offered = list.map(command.suggestions("/perm"), fn(row) { row.command })
  assert offered == ["/permissions"]
  let help = command.help_text()
  assert string.contains(help, "/permissions forget <row>")
  assert string.contains(help, "/permissions forget-all")
}

// --- the rows -----------------------------------------------------------------

fn approved() -> remembered.Provenance {
  remembered.Approved(
    principal: Some("alice"),
    name: Some("Alice"),
    via: remembered.Device(fingerprint: "9c1e"),
    at_ms: 1_790_000_000_000,
  )
}

fn readable(path: String) -> remembered.Permission {
  remembered.Permission(
    kind: remembered.Readable(path),
    wire: json.Object([#("type", json.String("readable_root"))]),
    provenance: remembered.Unknown,
  )
}

fn network() -> remembered.Permission {
  remembered.Permission(
    kind: remembered.FullNetwork,
    wire: json.Object([#("type", json.String("network"))]),
    provenance: approved(),
  )
}

fn consent() -> remembered.Consent {
  remembered.Consent(
    id: "ab12",
    seq: 4,
    tool: Some("bash"),
    strand: Some("main"),
    preview: Some("make check"),
    provenance: remembered.Unknown,
  )
}

// A board with two permissions prints two rows, numbered from one in the
// order the board lists them: who approved each, from which credential, and
// the UTC date when one was recorded. A permission approved before approvals
// were attributed says that instead of a date.
pub fn a_board_with_two_permissions_prints_two_numbered_rows_test() {
  let board =
    remembered.Board(
      seq: Some(7),
      grants: [readable("/repo"), network()],
      actions: [],
    )
  let assert [first, second] = remembered.row_words(board)
  assert first == "1. Read /repo · Approved before approvals were recorded"
  assert second
    == "2. Network access · approved Alice from a terminal on 2026-09-21"
}

pub fn an_empty_board_prints_one_line_test() {
  assert remembered.listing(remembered.Board(None, [], []))
    == ["Nothing is remembered"]
}

// A consent counts as a row after the permissions, and is forgotten by the
// identity and sequence the board listed it with, not as a grant.
pub fn a_consent_is_a_row_and_is_forgotten_by_its_identity_test() {
  let board =
    remembered.Board(seq: Some(7), grants: [readable("/repo")], actions: [
      consent(),
    ])
  let assert [_, second] = remembered.row_words(board)
  assert string.starts_with(second, "2. bash on main: make check · ")
  assert remembered.at(board, 2) == Ok(remembered.ForgetConsent("ab12", 4))
}

// A grant is forgotten as the grant the board carried, at the board's own
// sequence, so a list that moved is refused by the daemon rather than guessed.
pub fn a_row_names_the_grant_at_the_boards_sequence_test() {
  let board =
    remembered.Board(
      seq: Some(7),
      grants: [readable("/repo"), network()],
      actions: [],
    )
  let assert Ok(remembered.ForgetPermission(wire, seq: Some(7))) =
    remembered.at(board, 2)
  assert wire == json.Object([#("type", json.String("network"))])
}

// A row no listing printed names nothing.
pub fn a_row_no_listing_printed_names_nothing_test() {
  assert remembered.at(remembered.Board(None, [], []), 1) == Error(Nil)
}

// --- the lane ----------------------------------------------------------------------

// --- the harness --------------------------------------------------------------

type Record =
  Shared(String, Nil, String, String)

fn attached() -> Record {
  let lane =
    session_channel.start(
      "socket",
      snapshot.Expected("session", "epoch", "incarnation"),
      now: 0,
    )
  let shared =
    step.new(
      "main",
      "0198c0de-0000",
      msg.Stamp(0, 0),
      inbox.new("frames"),
      inbox.new("replay"),
    )
  Shared(
    ..session_model.hold_channel(shared, lane),
    peer: session_model.Attached,
  )
}

fn reply(id: Int, event: String, body: json.JsonValue) {
  connection_event.Incoming(
    json.to_string(
      json.Object([
        #("v", json.Int(2)),
        #("reply_to", json.Int(id)),
        #("event", json.String(event)),
        #("body", body),
      ]),
    ),
  )
}

fn transfer(role: String) -> List(connection_event.Message) {
  let metadata =
    json.to_string(
      json.Object([
        #("cells", json.Array([])),
        #("message_count", json.Int(0)),
        #(
          "usage",
          codec.encode_usage(message.Usage(
            0,
            0,
            0,
            0,
            None,
            None,
            0,
            message.UsageCost(0.0, 0.0, 0.0, 0.0, 0.0),
            usage_evidence.none(),
          )),
        ),
        #(
          "host_run_settings",
          json.Object([
            #("queue_mode", json.String("one_at_a_time")),
            #("tool_execution", json.String("parallel")),
            #("origin", json.Null),
          ]),
        ),
        #("peers", json.Array([])),
      ]),
    )
  [
    reply(
      1,
      "snapshot_begin",
      json.Object([
        #("snapshot_id", json.String("recent:1")),
        #("session_id", json.String("session")),
        #("epoch", json.String("epoch")),
        #("incarnation", json.String("incarnation")),
        #("connection_id", json.String("connection")),
        #(
          "origin",
          json.Object([
            #("principal", json.String("alice")),
            #("name", json.String("Alice")),
          ]),
        ),
        #("role", json.String(role)),
        #("next_seq", json.Int(10)),
        #("oldest_seq", json.Null),
        #("window", json.String("recent")),
        #("complete_history", json.Bool(False)),
        #("record_bytes_limit", json.Int(snapshot.record_limit)),
        #("fragment_bytes_limit", json.Int(snapshot.piece_limit)),
      ]),
    ),
    reply(
      2,
      "snapshot_chunk",
      json.Object([
        #("snapshot_id", json.String("recent:1")),
        #("index", json.Int(0)),
        #("kind", json.String("metadata")),
        #("record_id", json.String("metadata")),
        #("record_seq", json.Null),
        #("total_bytes", json.Int(string.byte_size(metadata))),
        #("offset", json.Int(0)),
        #(
          "data",
          json.String(bit_array.base64_encode(
            bit_array.from_string(metadata),
            True,
          )),
        ),
      ]),
    ),
    reply(
      3,
      "snapshot_end",
      json.Object([
        #("snapshot_id", json.String("recent:1")),
        #("index", json.Int(1)),
        #("next_seq", json.Int(10)),
        #("more_after", json.Null),
      ]),
    ),
  ]
}

fn applied(shared: Record, update: session_channel.Update) -> Record {
  lane_fold.apply_channel_update(shared, update, lane_fold.nothing_shown())
  |> step.forget_surfaces
}

fn drain(shared: Record, remaining: Int) -> Record {
  case remaining <= 0 {
    True -> shared
    False -> {
      let #(taken, next) = inbox.take(shared.inbox)
      let shared = Shared(..shared, inbox: taken)
      case next, shared.channel {
        Ok(message), Some(channel) -> {
          let #(shared, updates) = lane_fold.receive(shared, channel, message)
          drain(list.fold(updates, shared, applied), remaining - 1)
        }
        Ok(_), None | Error(Nil), _ -> shared
      }
    }
  }
}

// A lane that has finished its first capture and may mutate, over a roster
// holding the strand the mutation guard looks for.
fn ready() -> Record {
  ready_as("operator")
}

// The same lane for an attachment whose role is `role`, which the first
// capture carries and which decides whether the lane may mutate.
fn ready_as(role: String) -> Record {
  let arrivals = list.map(transfer(role), msg.Frame("frames", _))
  let filed = step.update(attached(), msg.Arrived(arrivals)).0
  shared_set.strands(drain(filed, 3), [
    protocol.Strand(id: "main", name: Some("main"), live_phase: None),
  ])
}

// --- the permissions commands over the lane ----------------------------------

// Dispatches one session command as a control chooses it, without a draft.
fn act(shared: Record, command: command.Session) -> Record {
  commands.act(shared, msg.Control(command: command))
}

// The frame a dispatched command queued for the socket.
fn written(shared: Record) -> String {
  list.filter_map(shared.outbox, fn(effect) {
    case effect {
      // The capture's own reads of the snapshot are still queued here beside
      // the command's frame, so only a permissions frame is the command's.
      step_effect.Lane(session_channel.Transmit(frame:, ..)) ->
        case
          string.contains(frame, "\"cmd\":\"permissions\"")
          || string.contains(frame, "\"cmd\":\"permission_forget\"")
        {
          True -> Ok(frame)
          False -> Error(Nil)
        }
      step_effect.Recorded(..)
      | step_effect.Lane(session_channel.Note(..))
      | step_effect.Lane(session_channel.Shut(..)) -> Error(Nil)
    }
  })
  |> list.first
  |> result.unwrap("")
}

// The request id of the frame a command queued.
fn request_id(shared: Record) -> Int {
  let assert Ok(json.Object(fields)) = json.parse(written(shared))
  let assert Ok(json.Int(id)) = list.key_find(fields, "id")
  id
}

// A `permissions` snapshot body carrying `grants` at sequence seven.
fn board_body(grants: List(json.JsonValue)) -> json.JsonValue {
  json.Object([
    #("mode", json.String("permissions")),
    #(
      "board",
      json.Object([
        #("seq", json.Int(7)),
        #("grants", json.Array(grants)),
        #("actions", json.Array([])),
      ]),
    ),
  ])
}

// One path grant `by` approved from a terminal.
fn path_grant(kind: String, path: String, by: String) -> json.JsonValue {
  let wire =
    json.Object([#("type", json.String(kind)), #("path", json.String(path))])
  json.Object([#("grant", wire), ..provenance(by)])
}

// A full network access grant `by` approved from a terminal.
fn network_grant(by: String) -> json.JsonValue {
  json.Object([
    #("grant", json.Object([#("type", json.String("network"))])),
    ..provenance(by)
  ])
}

fn provenance(by: String) -> List(#(String, json.JsonValue)) {
  [
    #(
      "provenance",
      json.Object([
        #("by", json.Object([#("name", json.String(by))])),
        #(
          "via",
          json.Object([
            #("kind", json.String("device")),
            #("fingerprint", json.String("9c1e")),
          ]),
        ),
        #("at_ms", json.Int(1_790_000_000_000)),
      ]),
    ),
  ]
}

// The transcript's system and failure lines, oldest first. The capture's own
// attachment line is left out: it is the lane's, and not a command's answer.
fn words(shared: Record) -> List(String) {
  list.filter_map(shared.transcript, fn(line) {
    case line {
      transcript_line.Line(speaker: transcript_line.System, text:)
      | transcript_line.Line(speaker: transcript_line.Failure, text:) ->
        case string.starts_with(text, "Attached as:") {
          True -> Error(Nil)
          False -> Ok(text)
        }
      transcript_line.Line(..) -> Error(Nil)
    }
  })
}

// The transcript's failure lines, oldest first.
fn failures(shared: Record) -> List(String) {
  list.filter_map(shared.transcript, fn(line) {
    case line {
      transcript_line.Line(speaker: transcript_line.Failure, text:) -> Ok(text)
      transcript_line.Line(..) -> Error(Nil)
    }
  })
}

// The last two lines of a transcript, for a listing that follows an earlier
// one.
fn last_two(lines: List(String)) -> List(String) {
  list.take(list.drop(lines, list.length(lines) - 2), 2)
}

// The last line of a transcript.
fn last_one(lines: List(String)) -> String {
  let assert [line] = last_two(lines)
  line
}

// The reply to the request a command queued, folded as a host folds it.
fn answered(shared: Record, body: json.JsonValue) -> Record {
  let assert Some(channel) = shared.channel
  let #(channel, updates) =
    session_channel.receive(
      channel,
      reply(request_id(shared), "snapshot", body),
      now: 0,
    )
  list.fold(
    updates,
    settled(Shared(..shared, channel: Some(channel))),
    fn(shared, update) { applied(shared, update) },
  )
}

// The daemon's refusal of the request a command queued, folded as a host
// folds it. An error answers a request on the wire as its code and message.
fn refused(shared: Record, code: String, message: String) -> Record {
  let assert Some(channel) = shared.channel
  let #(channel, updates) =
    session_channel.receive(
      channel,
      reply(
        request_id(shared),
        "error",
        json.Object([
          #("code", json.String(code)),
          #("message", json.String(message)),
        ]),
      ),
      now: 0,
    )
  list.fold(
    updates,
    settled(Shared(..shared, channel: Some(channel))),
    fn(shared, update) { applied(shared, update) },
  )
}

fn settled(shared: Record) -> Record {
  Shared(..shared, outbox: [])
}

// A typed listing is one read on the lane. Nothing is written to the
// transcript until the daemon answers, and the answer is the listing.
pub fn a_typed_listing_sends_the_read_and_prints_the_rows_test() {
  let asked = act(ready(), command.PermissionsShow)
  assert string.contains(written(asked), "\"cmd\":\"permissions\"")
  assert words(asked) == []

  let shown =
    answered(
      asked,
      board_body([
        path_grant("readable_root", "/repo", "Al"),
        path_grant("writable_root", "/out", "Bo"),
      ]),
    )
  assert words(shown)
    == [
      "2 remembered permissions",
      "1. Read /repo · approved Al from a terminal on 2026-09-21",
      "2. Write /out · approved Bo from a terminal on 2026-09-21",
    ]
  assert shown.remembered_ask == session_model.Unasked
}

// An empty board is one line, not a heading over nothing.
pub fn an_empty_listing_prints_that_nothing_is_remembered_test() {
  let shown = answered(act(ready(), command.PermissionsShow), board_body([]))
  assert words(shown) == ["Nothing is remembered"]
}

// A forget by row number echoes the grant the listing carried and the
// sequence the board was read at, and the reply is the list that remains
// under a line saying so.
pub fn a_forget_sends_the_grant_at_the_listed_sequence_and_relists_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([
        path_grant("readable_root", "/repo", "Al"),
        path_grant("writable_root", "/out", "Bo"),
      ]),
    ))
  let frame = written(act(listed, command.PermissionsForget(row: 2)))
  assert string.contains(frame, "\"cmd\":\"permission_forget\"")
  assert string.contains(frame, "\"kind\":\"grant\"")
  assert string.contains(frame, "\"path\":\"/out\"")
  assert string.contains(frame, "\"expected_seq\":7")

  let sent = act(listed, command.PermissionsForget(row: 2))
  let shown =
    answered(sent, board_body([path_grant("readable_root", "/repo", "Al")]))
  assert last_two(words(shown))
    == [
      "Forgotten · 1 remembered permission",
      "1. Read /repo · approved Al from a terminal on 2026-09-21",
    ]
}

// Forget-all is the target that covers the permissions and the exact-action
// consents alike, guarded by the sequence of the listing the operator read.
pub fn forget_all_sends_everything_at_the_listed_sequence_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([path_grant("readable_root", "/repo", "Al")]),
    ))
  let frame = written(act(listed, command.PermissionsForgetAll))
  assert string.contains(frame, "\"cmd\":\"permission_forget\"")
  assert string.contains(frame, "\"kind\":\"all\"")
  assert string.contains(frame, "\"expected_seq\":7")
}

// With no listing read there is no row to name. The daemon is not asked to
// guess one, and the operator is told where the number comes from.
pub fn a_forget_before_any_listing_is_refused_here_test() {
  let sent = act(ready(), command.PermissionsForget(row: 1))
  assert written(sent) == ""
  assert failures(sent)
    == [
      "/permissions forget names a row of a /permissions listing; run /permissions first",
    ]
}

// A row past the end of the listing is refused with the count, so the
// operator is told which numbers the listing did print.
pub fn a_row_past_the_listing_is_refused_with_the_count_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([path_grant("readable_root", "/repo", "Al")]),
    ))
  let sent = act(listed, command.PermissionsForget(row: 4))
  assert written(sent) == ""
  assert failures(sent)
    == [
      "/permissions forget: the last /permissions listing printed 1 rows, and 4 is not one of them · /permissions lists them again",
    ]
}

// The daemon refuses a forget made from a list that moved. Its sentence is
// the operator's to read, and the list is read again and printed, so the next
// row number the operator types is one this listing printed.
pub fn a_refused_forget_is_shown_and_the_list_is_printed_again_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([
        path_grant("readable_root", "/repo", "Al"),
        path_grant("writable_root", "/out", "Bo"),
      ]),
    ))
  let sent = act(listed, command.PermissionsForget(row: 2))
  let refused =
    refused(sent, "conflict", "the remembered permissions have moved")
    |> settled
  assert last_one(failures(refused))
    == "conflict: the remembered permissions have moved"
  assert refused.remembered_refresh == worktree_view.Requested
  assert refused.remembered_ask == session_model.Relisting

  // The shared step sends the read it owes, and because the operator typed
  // the forget, its reply is the fresh listing.
  let reread = surfaces.service_remembered_read(refused)
  assert string.contains(written(reread), "\"cmd\":\"permissions\"")

  let shown = answered(reread, board_body([network_grant("Al")]))
  assert last_two(words(shown))
    == [
      "The list has moved · this is what the session remembers now · 1 remembered permission",
      "1. Network access · approved Al from a terminal on 2026-09-21",
    ]
  assert shown.remembered_ask == session_model.Unasked
}

// A page's own silent read replaces the board a page lists but never the
// listing the operator saw. A row typed after such a read names a row of the
// printed listing and echoes that board's sequence, not the newer one.
pub fn a_silent_board_never_moves_the_listing_a_forget_names_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([
        path_grant("readable_root", "/repo", "Al"),
        path_grant("writable_root", "/out", "Bo"),
      ]),
    ))
  assert listed.remembered_listed != None

  // The page asks on its own schedule, with no typed command outstanding,
  // and its poll is answered with a different board: one row, at a
  // sequence the listing never carried. Nothing is printed for it.
  let polled =
    listed
    |> shared_set.remembered_refresh(worktree_view.Requested)
    |> surfaces.service_remembered_read
    |> answered(board_at(9, [network_grant("Cy")]))
    |> settled
  let assert Some(latest) = polled.remembered
  assert latest.seq == Some(9)
  assert words(polled)
    == [
      "2 remembered permissions",
      "1. Read /repo · approved Al from a terminal on 2026-09-21",
      "2. Write /out · approved Bo from a terminal on 2026-09-21",
    ]

  // The silent board replaced the board a page lists.
  assert polled.remembered_listed != polled.remembered

  assert polled.remembered_ask == session_model.Unasked

  // Row 2 is the listing's second row, and the request echoes its sequence.
  let forgotten = act(polled, command.PermissionsForget(row: 2))
  let frame = written(forgotten)
  assert string.contains(frame, "\"path\":\"/out\"")
  assert string.contains(frame, "\"expected_seq\":7")
}

// A refusal that is not a conflict is the daemon's answer to the forget the
// operator typed: it is shown, the ask is spent, and no fresh listing is owed
// or announced as a list that moved.
pub fn a_refused_forget_outside_a_conflict_is_only_shown_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([path_grant("readable_root", "/repo", "Al")]),
    ))
  let sent = act(listed, command.PermissionsForget(row: 1))
  let refused =
    refused(sent, "forbidden", "this attachment may not forget")
    |> settled
  assert failures(refused) == ["forbidden: this attachment may not forget"]
  assert refused.remembered_refresh == worktree_view.Settled
  assert refused.remembered_ask == session_model.Unasked
  assert words(refused)
    == [
      "1 remembered permission",
      "1. Read /repo · approved Al from a terminal on 2026-09-21",
      "forbidden: this attachment may not forget",
    ]
  assert !string.contains(string.join(words(refused), "\n"), "list has moved")

  // Nothing is owed, so the shared step sends no read.
  let _ = surfaces.service_remembered_read(refused)
  assert written(refused) == ""
}

// With no channel the listing has nowhere to go. The operator is told, and
// nothing is armed: a later board is not printed as this command's answer.
pub fn a_listing_with_no_channel_is_not_armed_test() {
  let unconnected = Shared(..attached(), channel: None)
  let asked = act(unconnected, command.PermissionsShow)
  assert written(asked) == ""
  assert words(asked)
    == [
      "/permissions needs a connected session; connect to list what it remembers",
    ]
  assert asked.remembered_ask == session_model.Unasked

  // A forget typed with no lane is refused here before anything is armed.
  let listed =
    shared_set.remembered_listed(
      unconnected,
      Some(remembered.Board(None, [readable("/repo")], [])),
    )
  let forgotten = act(listed, command.PermissionsForget(row: 1))
  assert forgotten.remembered_ask == session_model.Unasked

  // A host that is only previewing has no lane to refuse the forget, so the
  // send itself finds no channel: the ask is not left armed for it.
  let preview = Shared(..listed, channel: None, peer: session_model.Preview)
  let unsent = act(preview, command.PermissionsForget(row: 1))
  assert unsent.remembered_ask == session_model.Unasked
  assert last_one(failures(unsent))
    == "/permissions forget needs a connected session; nothing was forgotten"
}

// Leaving a session drops its remembered boards: another session's rows are
// not rows the operator saw, and the read this session owed is not owed there.
pub fn leaving_a_session_forgets_its_remembered_boards_test() {
  let listed =
    settled(answered(
      act(ready(), command.PermissionsShow),
      board_body([path_grant("readable_root", "/repo", "Al")]),
    ))
  let pending = shared_set.remembered_refresh(listed, worktree_view.Requested)
  let left = event_fold.leave_session(pending)
  assert left.remembered == None
  assert left.remembered_listed == None
  assert left.remembered_refresh == worktree_view.Settled
  assert left.remembered_ask == session_model.Unasked

  // A forget typed afterwards has no row to name.
  assert failures(act(left, command.PermissionsForget(row: 1)))
    == [
      "/permissions forget names a row of a /permissions listing; run /permissions first",
    ]
}

// A board read at `seq` with these grants.
fn board_at(seq: Int, grants: List(json.JsonValue)) -> json.JsonValue {
  json.Object([
    #("mode", json.String("permissions")),
    #(
      "board",
      json.Object([
        #("seq", json.Int(seq)),
        #("grants", json.Array(grants)),
        #("actions", json.Array([])),
      ]),
    ),
  ])
}

// An observer's terminal may read, and the daemon refuses the operator's read
// in its own words. That sentence is written to the transcript: the operator
// typed the command, and a silent refusal would leave them with no answer.
pub fn a_refused_typed_listing_is_shown_test() {
  let shown =
    act(ready_as("observer"), command.PermissionsShow)
    |> refused("forbidden", "observer attachments are read-only")
    |> settled
  assert failures(shown) == ["forbidden: observer attachments are read-only"]
  assert shown.remembered_ask == session_model.Unasked
}

// An observer's terminal may not forget. Its lane puts no mutation on the
// wire, so the daemon never sees the forget to refuse it: the sentence is this
// client's own and says the true reason, rather than the shared admission's
// words about a busy command slot and a retained draft. The daemon refuses an
// observer the listing as well, so the board is given as another host's read
// of this session would leave it.
pub fn an_observers_forget_is_refused_and_sends_nothing_test() {
  let assert Ok(board) =
    remembered.decode(
      json.Object([
        #("seq", json.Int(7)),
        #("grants", json.Array([path_grant("readable_root", "/repo", "Al")])),
        #("actions", json.Array([])),
      ]),
    )
  let shown = shared_set.remembered(ready_as("observer"), Some(board))
  let sent = act(shown, command.PermissionsForget(row: 1))
  assert written(sent) == ""
  assert failures(sent)
    == [
      "forgetting remembered permissions needs an attachment that may approve; this one is read-only",
    ]
  assert sent.remembered_ask == session_model.Unasked
}

// A page's own read is refused just as silently as before: it is no command
// of the operator's, and an error row every half minute would be the only
// trace of a read nobody asked for.
pub fn a_pages_own_read_is_still_refused_silently_test() {
  let owing = shared_set.remembered_refresh(ready(), worktree_view.Requested)
  let sent = surfaces.service_remembered_read(owing)
  let shown = refused(sent, "unsupported", "unknown command") |> settled
  assert failures(shown) == []
}
