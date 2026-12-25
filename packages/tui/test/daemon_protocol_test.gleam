import core/agency_limits
import core/json
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import session_view/command
import tui
import tui/daemon/protocol

const hello =
  "{\"v\":2,\"event\":\"hello\",\"body\":{\"protocol\":2,\"epoch\":\"epoch-one\",\"principal\":\"owner\",\"limits\":{\"control_bytes\":65536}}}"

pub fn rename_command_preserves_spaces_and_requires_argument_test() {
  assert command.parse("/rename review auth")
    == command.Surface(command.Rename("review auth"))
  assert command.parse("/rename   ")
    == command.Session(command.MissingArgument("rename"))
  assert protocol.mutates(protocol.RenameSession("invalid", "name"))
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.RenameSession("invalid", "name"),
      protocol.Epoch("epoch"),
    )
    as "rename retains canonical session identity validation"
}

pub fn every_truncated_hello_is_rejected_test() {
  assert protocol.decode(hello)
    == Ok(
      protocol.Greeting(protocol.Hello(
        protocol.Epoch("epoch-one"),
        "owner",
        65_536,
        None,
        protocol.NoWebView,
      )),
    )
  list.each(
    list.index_map(string.to_graphemes(hello), fn(_, i) { i }),
    fn(size) {
      let assert Error(_) = protocol.decode(string.slice(hello, 0, size))
        as "every incomplete envelope must be refused"
    },
  )
}

// Issue #392. A daemon that names its build gives a client two comparison
// strings; a daemon that predates the fields gives `None`, which is
// reported as an unknown build rather than refused.
pub fn a_hello_carries_the_daemons_build_when_it_names_one_test() {
  assert protocol.decode(
      "{\"v\":2,\"event\":\"hello\",\"body\":{\"protocol\":2,\"epoch\":\"e\",\"principal\":\"owner\",\"build_version\":\"0.1.0\",\"build_commit\":\"4c266dde\",\"limits\":{\"control_bytes\":65536}}}",
    )
    == Ok(
      protocol.Greeting(protocol.Hello(
        protocol.Epoch("e"),
        "owner",
        65_536,
        Some(protocol.Build("0.1.0", "4c266dde")),
        protocol.NoWebView,
      )),
    )

  // A hello with only one of the two fields is an unknown build, not a
  // half-read one: `build_at` yields `None` when either field is absent.
  assert protocol.decode(
      "{\"v\":2,\"event\":\"hello\",\"body\":{\"protocol\":2,\"epoch\":\"e\",\"principal\":\"owner\",\"build_version\":\"0.1.0\",\"limits\":{\"control_bytes\":65536}}}",
    )
    == Ok(
      protocol.Greeting(protocol.Hello(
        protocol.Epoch("e"),
        "owner",
        65_536,
        None,
        protocol.NoWebView,
      )),
    )
}

pub fn duplicate_keys_versions_and_complete_frame_bound_test() {
  list.each(
    [
      "{\"v\":1,\"event\":\"hello\",\"body\":{}}",
      "{\"v\":2,\"v\":2,\"event\":\"hello\",\"body\":{}}",
      "{\"v\":2,\"reply_to\":0,\"event\":\"daemon.shutdown\",\"body\":{\"state\":\"draining\"}}",
      "{\"v\":2,\"event\":\"error\",\"reply_to\":null,\"body\":{\"code\":\"bad\",\"message\":\"bad\"}}",
      string.repeat(" ", protocol.max_bytes + 1),
    ],
    fn(text) {
      let assert Error(_) = protocol.decode(text)
        as "invalid envelopes cannot reach control state"
    },
  )
}

pub fn empty_page_and_refusal_are_distinct_test() {
  assert protocol.decode(
      "{\"v\":2,\"reply_to\":7,\"event\":\"sessions.list\",\"body\":{\"revision\":9,\"sessions\":[],\"after\":null}}",
    )
    == Ok(protocol.Answer(
      7,
      "sessions.list",
      protocol.SessionsReply(protocol.Page(9, [], None)),
    ))
  assert protocol.decode(
      "{\"v\":2,\"reply_to\":7,\"event\":\"error\",\"body\":{\"code\":\"revision_changed\",\"message\":\"request refused\"}}",
    )
    == Ok(protocol.Refused(Some(7), "revision_changed", "request refused"))
}

pub fn request_scalar_limits_and_stale_operation_epoch_test() {
  let epoch = protocol.Epoch("current")
  assert protocol.encode(0, protocol.Status, epoch)
    == Error("invalid request id")
  let assert Error(_) =
    protocol.encode(1, protocol.ListSessions("not-an-id", None), epoch)
    as "session cursors are canonical identities"
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.CreateSession(
        "key",
        "/work",
        string.repeat("x", 257),
        "/config",
        "",
        "",
        "",
        agency_limits.empty,
        None,
        None,
      ),
      epoch,
    )
    as "names are bounded before serialization"
  assert protocol.encode(
      1,
      protocol.GetOperation("ignored", "op", protocol.Epoch("old")),
      epoch,
    )
    == Error("stale epoch")
  assert protocol.encode(1, protocol.Shutdown, epoch)
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"daemon.shutdown\",\"body\":{\"epoch\":\"current\"}}",
    )
}

pub fn peer_control_commands_bind_epoch_exact_coordinates_and_wake_test() {
  let epoch = protocol.Epoch("current")
  let source = "00000000-0000-7000-8000-000000000001"
  let target = "00000000-0000-7000-8000-000000000002"
  assert protocol.mutates(protocol.InspectPeers(source, "main", None)) == False
  assert protocol.mutates(protocol.LinkPeers(
    source,
    "main",
    target,
    "reviewer",
    protocol.BusyOnly,
  ))
  assert protocol.encode(1, protocol.InspectPeers(source, "main", None), epoch)
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"peers.inspect\",\"body\":{\"epoch\":\"current\",\"source_session\":\"00000000-0000-7000-8000-000000000001\",\"source_strand\":\"main\"}}",
    )
  assert protocol.encode(
      4,
      protocol.InspectPeers(source, "main", Some("cursor-2")),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":4,\"cmd\":\"peers.inspect\",\"body\":{\"epoch\":\"current\",\"source_session\":\"00000000-0000-7000-8000-000000000001\",\"source_strand\":\"main\",\"after\":\"cursor-2\"}}",
    )
  assert protocol.encode(
      2,
      protocol.LinkPeers(source, "main", target, "reviewer", protocol.MayWake),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":2,\"cmd\":\"peers.link\",\"body\":{\"epoch\":\"current\",\"source_session\":\"00000000-0000-7000-8000-000000000001\",\"source_strand\":\"main\",\"target_session\":\"00000000-0000-7000-8000-000000000002\",\"target_strand\":\"reviewer\",\"wake\":\"may_wake\"}}",
    )
  assert protocol.encode(
      3,
      protocol.UnlinkPeers(source, "main", target, "reviewer"),
      epoch,
    )
    |> result.is_ok
}

pub fn peer_inspection_reply_preserves_server_document_test() {
  assert protocol.decode(
      "{\"v\":2,\"reply_to\":9,\"event\":\"peers.inspect\",\"body\":{\"incoming\":[],\"outgoing\":[]}}",
    )
    == Ok(protocol.Answer(
      9,
      "peers.inspect",
      protocol.PeersInspectionReply(
        json.Object([
          #("incoming", json.Array([])),
          #("outgoing", json.Array([])),
        ]),
      ),
    ))
}

pub fn session_activity_request_names_distinct_bounded_sessions_test() {
  let epoch = protocol.Epoch("current")
  let first = "00000000-0000-7000-8000-000000000001"
  let second = "00000000-0000-7000-8000-000000000002"
  assert protocol.mutates(protocol.SessionActivity([first])) == False
  assert protocol.encode(1, protocol.SessionActivity([first, second]), epoch)
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"sessions.activity\",\"body\":{\"sessions\":[\"00000000-0000-7000-8000-000000000001\",\"00000000-0000-7000-8000-000000000002\"],\"epoch\":\"current\"}}",
    )

  // Each of these is a request the daemon refuses whole.
  // Distinct identities, so the count bound is tested apart from the
  // duplicate rule.
  let too_many =
    list.repeat(Nil, protocol.activity_limit + 1)
    |> list.index_map(fn(_, index) {
      "00000000-0000-7000-8000-0000000001" <> pad(index)
    })
  list.each([[], [first, first], ["not-a-session"], too_many], fn(sessions) {
    let assert Error(_) =
      protocol.encode(1, protocol.SessionActivity(sessions), epoch)
      as "an invalid identity list is refused before sending"
  })
}

pub fn session_activity_reply_decodes_every_field_test() {
  let frame =
    "{\"v\":2,\"reply_to\":3,\"event\":\"sessions.activity\",\"body\":{\"activity\":[{\"session_id\":\"00000000-0000-7000-8000-000000000001\",\"state\":\"needs_you\",\"strands\":3,\"working\":1,\"approvals\":2,\"last_outcome\":\"failed\",\"last_message\":\"Tests fail on main.\",\"model\":\"glm-5.2\",\"glances\":[{\"strand\":\"sub:main/audit\",\"title\":\"Audit\",\"summary\":\"\"}]}]}}"
  assert protocol.decode(frame)
    == Ok(protocol.Answer(
      3,
      "sessions.activity",
      protocol.ActivityReply([
        protocol.Activity(
          session_id: "00000000-0000-7000-8000-000000000001",
          state: protocol.NeedsYou,
          strands: 3,
          working: 1,
          approvals: 2,
          last_outcome: Some(protocol.LastFailed),
          last_message: Some("Tests fail on main."),
          model: Some("glm-5.2"),
          glances: [protocol.GlanceLine("sub:main/audit", "Audit", "")],
        ),
      ]),
    ))
}

pub fn session_activity_reply_tolerates_unknown_and_missing_fields_test() {
  // An unanswered session carries only its identity, and a later daemon may
  // send a state or outcome this terminal has never heard of.
  let frame =
    "{\"v\":2,\"reply_to\":4,\"event\":\"sessions.activity\",\"body\":{\"activity\":[{\"session_id\":\"00000000-0000-7000-8000-000000000001\",\"state\":\"unknown\"},{\"session_id\":\"00000000-0000-7000-8000-000000000002\",\"state\":\"hibernating\",\"last_outcome\":\"paused\",\"glances\":[{\"strand\":\"\"},7],\"extra\":true}]}}"
  let empty = fn(id) {
    protocol.Activity(
      session_id: id,
      state: protocol.Unknown,
      strands: 0,
      working: 0,
      approvals: 0,
      last_outcome: None,
      last_message: None,
      model: None,
      glances: [],
    )
  }
  assert protocol.decode(frame)
    == Ok(protocol.Answer(
      4,
      "sessions.activity",
      protocol.ActivityReply([
        empty("00000000-0000-7000-8000-000000000001"),
        empty("00000000-0000-7000-8000-000000000002"),
      ]),
    ))

  // A row the terminal cannot attribute to a session refuses the reply.
  let assert Error(_) =
    protocol.decode(
      "{\"v\":2,\"reply_to\":5,\"event\":\"sessions.activity\",\"body\":{\"activity\":[{\"state\":\"idle\"}]}}",
    )
    as "a row without an identity is a daemon fault"
}

pub fn creation_allows_empty_configuration_but_bounds_explicit_paths_test() {
  let epoch = protocol.Epoch("current")
  let assert Ok(encoded) =
    protocol.encode(
      1,
      protocol.CreateSession(
        "key",
        "/work",
        "New session",
        "",
        "",
        "",
        "",
        agency_limits.empty,
        None,
        None,
      ),
      epoch,
    )
    as "omitted config can reach the daemon's inherited defaults"
  assert string.contains(encoded, "\"configuration\":\"\"")
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.CreateSession(
        "key",
        "/work",
        "New session",
        string.repeat("x", 4097),
        "",
        "",
        "",
        agency_limits.empty,
        None,
        None,
      ),
      epoch,
    )
    as "allowing absence does not relax the explicit path ceiling"
}

pub fn domain_status_counts_are_separate_required_observations_test() {
  let frame =
    "{\"v\":2,\"reply_to\":1,\"event\":\"status\",\"body\":{\"epoch\":\"current\",\"ready\":true,\"capacity\":4,\"occupied\":2,\"opening\":0,\"resident\":1,\"stopping\":1,\"blocked\":0,\"domain_capacity\":8,\"domain_occupied\":3,\"domain_blocked\":1}}"
  let assert Ok(protocol.Answer(_, _, protocol.StatusReply(summary))) =
    protocol.decode(frame)
    as "domain counts do not replace the independent runtime counts"
  assert summary.occupied == 2
  assert summary.domain_capacity == 8
  assert summary.domain_occupied == 3
  assert summary.domain_blocked == 1
  list.each(["domain_capacity", "domain_occupied", "domain_blocked"], fn(key) {
    let wrong_type = string.replace(frame, "\"" <> key <> "\":", "\"unknown\":")
    let assert Error(_) = protocol.decode(wrong_type)
      as "a missing domain observation is not silently reported as zero"
  })
}

// The owner actions retain the epoch fence while archive listing stays read-only.
pub fn archive_controls_encode_with_their_authority_fields_test() {
  let id = "00000000-0000-7000-8000-000000000001"
  let epoch = protocol.Epoch("current")
  list.each(
    [
      #(protocol.ArchiveSession(id), "sessions.archive"),
      #(protocol.RestoreSession(id), "sessions.restore"),
    ],
    fn(pair) {
      assert protocol.mutates(pair.0)
      assert protocol.encode(7, pair.0, epoch)
        == Ok(
          "{\"v\":2,\"id\":7,\"cmd\":\""
          <> pair.1
          <> "\",\"body\":{\"epoch\":\"current\",\"session_id\":\""
          <> id
          <> "\"}}",
        )
    },
  )
  assert !protocol.mutates(protocol.ListArchivedSessions("", None))
  assert protocol.encode(7, protocol.ListArchivedSessions("", None), epoch)
    == Ok(
      "{\"v\":2,\"id\":7,\"cmd\":\"sessions.archived\",\"body\":{\"after\":\"\"}}",
    )
}

fn pad(index: Int) -> String {
  case index < 10 {
    True -> "0" <> int.to_string(index)
    False -> int.to_string(index)
  }
}

// protocol-change/051. A daemon started with `--ui` names the view's route
// prefix in its hello; one started without it names nothing, and
// `loom ui` refuses it with the reason rather than relaunching it.
pub fn a_hello_names_the_web_view_only_when_it_is_served_test() {
  assert protocol.decode(
      "{\"v\":2,\"event\":\"hello\",\"body\":{\"protocol\":2,\"epoch\":\"e\",\"principal\":\"owner\",\"limits\":{\"control_bytes\":65536},\"ui\":{\"path\":\"/ui\"}}}",
    )
    == Ok(
      protocol.Greeting(protocol.Hello(
        protocol.Epoch("e"),
        "owner",
        65_536,
        None,
        protocol.WebViewAt("/ui", []),
      )),
    )
  let assert Error(_) =
    protocol.decode(
      "{\"v\":2,\"event\":\"hello\",\"body\":{\"protocol\":2,\"epoch\":\"e\",\"principal\":\"owner\",\"limits\":{\"control_bytes\":65536},\"ui\":{}}}",
    )
    as "a malformed view field is refused, not ignored"

  assert tui.view_served(protocol.WebViewAt("/ui", [])) == Ok(Nil)
  let assert Error(reason) = tui.view_served(protocol.NoWebView)
    as "a daemon without the view is refused"
  assert string.contains(reason, "started without --ui")
}

// Protocol-change/051, the operator addendum. An observer's page is the
// request a launcher sent before the field existed, so it names no page; only
// `--operate` adds `page:"operator"`, which caps and never grants.
pub fn a_ui_link_names_the_page_only_for_an_operator_test() {
  let id = "00000000-0000-7000-8000-000000000001"
  let epoch = protocol.Epoch("current")
  assert protocol.encode(
      1,
      protocol.UiLink(Some(id), protocol.ObserverPage, protocol.Remember),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{\"session_id\":\""
      <> id
      <> "\"}}",
    )
  assert protocol.encode(
      1,
      protocol.UiLink(Some(id), protocol.OperatorPage, protocol.Remember),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{\"session_id\":\""
      <> id
      <> "\",\"page\":\"operator\"}}",
    )
}

// Protocol-change/065. A link to the home names no session, which is the whole
// of what makes it one; the page's ceiling is named exactly as for a session.
pub fn a_home_link_names_no_session_test() {
  let epoch = protocol.Epoch("current")
  assert protocol.encode(
      1,
      protocol.UiLink(None, protocol.ObserverPage, protocol.Remember),
      epoch,
    )
    == Ok("{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{}}")
  assert protocol.encode(
      1,
      protocol.UiLink(None, protocol.OperatorPage, protocol.Remember),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{\"page\":\"operator\"}}",
    )
}

// Protocol-change/065, PR 8. The home's link sets a browser login unless the
// person declined it, and only the decline is sent: absent is the default, so a
// daemon that predates the field is asked what it always was.
pub fn a_home_link_names_remember_only_to_decline_it_test() {
  let epoch = protocol.Epoch("current")
  assert protocol.encode(
      1,
      protocol.UiLink(None, protocol.ObserverPage, protocol.Forget),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{\"remember\":false}}",
    )
  assert protocol.encode(
      1,
      protocol.UiLink(None, protocol.OperatorPage, protocol.Forget),
      epoch,
    )
    == Ok(
      "{\"v\":2,\"id\":1,\"cmd\":\"ui.link\",\"body\":{\"page\":\"operator\",\"remember\":false}}",
    )
}

// A session row as the daemon writes it, with the given extra members after
// the fields every daemon has always sent.
fn session_frame(extra: String) -> String {
  "{\"v\":2,\"reply_to\":7,\"event\":\"sessions.list\",\"body\":{\"revision\":9,\"sessions\":[{\"session_id\":\"00000000-0000-7000-8000-000000000001\",\"workspace\":\"/work\",\"name\":\"review auth\",\"created_at\":5,\"status\":{\"state\":\"saved\"}"
  <> extra
  <> "}],\"after\":null}}"
}

fn subtitles_of(frame: String) {
  let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
    protocol.decode(frame)
    as "the frame decodes whatever its subtitle holds"
  list.map(page.sessions, fn(session) { session.subtitle })
}

pub fn a_session_row_reads_its_optional_subtitle_test() {
  // A frame from an older daemon has no member, and a newer one's has a
  // string; both decode, which is the compatibility `protocol-change/067`
  // promises in each direction.
  assert subtitles_of(session_frame("")) == [None]
  assert subtitles_of(session_frame(",\"subtitle\":\"Fix the retry test\""))
    == [Some("Fix the retry test")]
  assert subtitles_of(session_frame(",\"subtitle\":null")) == [None]
}

fn executors_of(frame: String) {
  let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
    protocol.decode(frame)
    as "the frame decodes whatever its executor holds"
  list.map(page.sessions, fn(session) { session.executor })
}

// Protocol-change/078. A remote session's row names its executor and a local
// one's, or an older daemon's, has no member; a member that is not a bounded
// string is a display aid that does not fail the page.
pub fn a_session_row_reads_its_optional_executor_test() {
  assert executors_of(session_frame("")) == [None]
  assert executors_of(session_frame(",\"executor\":\"build-box\""))
    == [Some("build-box")]
  list.each(
    [
      ",\"executor\":null",
      ",\"executor\":7",
      ",\"executor\":\"\"",
      ",\"executor\":\"" <> string.repeat("x", 65) <> "\"",
    ],
    fn(extra) {
      assert executors_of(session_frame(extra)) == [None]
    },
  )
}

pub fn a_malformed_subtitle_reads_as_absent_and_never_fails_the_page_test() {
  list.each(
    [
      ",\"subtitle\":7",
      ",\"subtitle\":\"\"",
      ",\"subtitle\":[\"a\"]",
      ",\"subtitle\":\"" <> string.repeat("x", 61) <> "\"",
    ],
    fn(extra) {
      assert subtitles_of(session_frame(extra)) == [None]
    },
  )
}

fn statuses_of(frame: String) {
  let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
    protocol.decode(frame)
    as "the frame decodes whatever its custody members hold"
  list.map(page.sessions, fn(session) { session.status })
}

// Protocol-change/078, phase 5. The daemon reports a session being handed to
// another orchestrator as `saved` beside a `moving` member, and the client reads
// the two together as one lifecycle that names the destination. A frame from a
// daemon with no moves has no member, and reads as it always has.
pub fn a_session_row_reads_the_move_it_is_in_test() {
  assert statuses_of(session_frame("")) == [protocol.Saved]
  assert statuses_of(session_frame(
      ",\"moving\":{\"op\":\"0192f3c1-7b0e\",\"to\":\"laptop\"}",
    ))
    == [protocol.Moving("laptop")]
}

// A destination is drawn in a table cell and in one whitespace-free token of the
// plain listing, so a name outside the orchestrator grammar (whitespace, a
// control character, uppercase, a colon) reads as absent.
pub fn a_destination_outside_the_name_grammar_reads_as_absent_test() {
  list.each(
    [
      "lap top",
      "lap\\u001b[2Jtop",
      "Laptop",
      "lap:top",
      "lap\\ttop",
    ],
    fn(to) {
      assert statuses_of(session_frame(
          ",\"moving\":{\"op\":\"a\",\"to\":\"" <> to <> "\"}",
        ))
        == [protocol.Saved]
    },
  )
}

// The member is a display aid, so one that does not name a destination reads as
// absent and never fails the page. The row keeps the `saved` it came with, and
// the daemon refuses an open of it either way.
pub fn a_malformed_moving_member_reads_as_absent_and_never_fails_the_page_test() {
  list.each(
    [
      ",\"moving\":null",
      ",\"moving\":7",
      ",\"moving\":{}",
      ",\"moving\":{\"to\":\"\"}",
      ",\"moving\":{\"to\":7}",
      ",\"moving\":{\"to\":\"" <> string.repeat("x", 65) <> "\"}",
    ],
    fn(extra) {
      assert statuses_of(session_frame(extra)) == [protocol.Saved]
    },
  )
}

// A tombstone is a session another orchestrator owns now. The page leaves it
// out, whatever its `moved` member holds, so no consumer of a page can offer to
// open it. The rows beside it are kept, in order.
pub fn a_moved_session_is_left_out_of_a_page_test() {
  let frame = fn(moved: String) {
    "{\"v\":2,\"reply_to\":7,\"event\":\"sessions.list\",\"body\":{\"revision\":9,\"sessions\":["
    <> row("00000000-0000-7000-8000-000000000001", "")
    <> ","
    <> row("00000000-0000-7000-8000-000000000002", moved)
    <> ","
    <> row("00000000-0000-7000-8000-000000000003", "")
    <> "],\"after\":null}}"
  }
  list.each(
    [
      ",\"moved\":{\"to\":\"laptop\"}",
      ",\"moved\":{}",
      ",\"moved\":null",
      ",\"moved\":{\"to\":7}",
    ],
    fn(moved) {
      let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
        protocol.decode(frame(moved))
        as "a page with a tombstone decodes"
      assert list.map(page.sessions, fn(session) { session.session_id })
        == [
          "00000000-0000-7000-8000-000000000001",
          "00000000-0000-7000-8000-000000000003",
        ]
    },
  )
}

// A router and a worker belong to a project and are reached from its tickets.
// The page leaves them out of the list a person picks from, and the sessions
// beside them are kept, in order.
pub fn a_projects_router_and_workers_are_left_out_of_a_page_test() {
  let frame = fn(standing: String) {
    "{\"v\":2,\"reply_to\":7,\"event\":\"sessions.list\",\"body\":{\"revision\":9,\"sessions\":["
    <> row("00000000-0000-7000-8000-000000000001", "")
    <> ","
    <> row("00000000-0000-7000-8000-000000000002", standing)
    <> ","
    <> row("00000000-0000-7000-8000-000000000003", "")
    <> "],\"after\":null}}"
  }
  list.each(
    [
      ",\"standing\":{\"kind\":\"router\",\"project\":\"p-1\"}",
      ",\"standing\":{\"kind\":\"worker\",\"project\":\"p-1\",\"ticket\":\"t-a\"}",
    ],
    fn(standing) {
      let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
        protocol.decode(frame(standing))
        as "a page with a project session decodes"
      assert list.map(page.sessions, fn(session) { session.session_id })
        == [
          "00000000-0000-7000-8000-000000000001",
          "00000000-0000-7000-8000-000000000003",
        ]
    },
  )
}

fn row(id: String, extra: String) -> String {
  "{\"session_id\":\""
  <> id
  <> "\",\"workspace\":\"/work\",\"name\":\"n\",\"created_at\":5,\"status\":{\"state\":\"saved\"}"
  <> extra
  <> "}"
}

pub fn creation_omits_default_agency_and_encodes_custom_agency_test() {
  let epoch = protocol.Epoch("current")
  let assert Ok(plain) =
    protocol.encode(
      1,
      protocol.CreateSession(
        "key",
        "/work",
        "New",
        "",
        "",
        "",
        "",
        agency_limits.empty,
        None,
        None,
      ),
      epoch,
    )
  assert !string.contains(plain, "\"agency\"")
  let assert Ok(custom) =
    protocol.encode(
      2,
      protocol.CreateSession(
        "key",
        "/work",
        "New",
        "",
        "",
        "",
        "",
        agency_limits.AgencyLimits(
          fan_out: Some(200),
          session_strands: Some(512),
          depth_cap: Some(agency_limits.UnlimitedDepth),
        ),
        None,
        None,
      ),
      epoch,
    )
  assert string.contains(custom, "\"fan_out\":200")
  assert string.contains(custom, "\"session_strands\":512")
  assert string.contains(custom, "\"depth_cap\":\"unlimited\"")
}

// The attention commands the ask card sends carry the authenticated epoch and
// the bodies protocol-change/120 and 128 name, and only the answer mutates.
pub fn the_attention_commands_carry_the_epoch_and_their_bodies_test() {
  let session = "01a20b44-bca6-76ce-bfc8-46100bfc1e42"
  let epoch = protocol.Epoch("daemon-1")
  let answer =
    json.Object([
      #("answers", json.Object([#("q1", json.Bool(True))])),
      #("other", json.Object([])),
    ])

  let feed = protocol.AttentionCommand(protocol.ReadAttentionFeed(session))
  assert protocol.name(feed) == "sessions.attention"
  assert !protocol.mutates(feed)
  let assert Ok(text) = protocol.encode(1, feed, epoch)
  let assert Ok(json.Object(fields)) = json.parse(text)
  assert list.key_find(fields, "cmd") == Ok(json.String("sessions.attention"))
  assert list.key_find(fields, "body")
    == Ok(
      json.Object([
        #("sessions", json.Array([json.String(session)])),
        #("epoch", json.String("daemon-1")),
      ]),
    )

  let read =
    protocol.AttentionCommand(protocol.ReadAttentionRecord(
      session,
      "ask-3f9c01a2b4",
    ))
  assert protocol.name(read) == "attention.read"
  assert !protocol.mutates(read)
  let assert Ok(text) = protocol.encode(2, read, epoch)
  assert string.contains(text, "\"id\":\"ask-3f9c01a2b4\"")
  assert string.contains(text, "\"epoch\":\"daemon-1\"")

  let send =
    protocol.AttentionCommand(protocol.AnswerAttentionAsk(
      session,
      "ask-3f9c01a2b4",
      41,
      answer,
    ))
  assert protocol.name(send) == "attention.answer"
  assert protocol.mutates(send)
  let assert Ok(text) = protocol.encode(3, send, epoch)
  assert string.contains(text, "\"revision\":41")
  assert string.contains(text, "\"ask\":\"ask-3f9c01a2b4\"")
  assert string.contains(
    text,
    "\"answer\":{\"answers\":{\"q1\":true},\"other\":{}}",
  )
}

pub fn an_attention_command_is_refused_before_it_is_sent_when_malformed_test() {
  let epoch = protocol.Epoch("daemon-1")
  let session = "01a20b44-bca6-76ce-bfc8-46100bfc1e42"
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.AttentionCommand(protocol.ReadAttentionFeed("not-a-session")),
      epoch,
    )
    as "the session must be a canonical identity"
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.AttentionCommand(protocol.ReadAttentionRecord(session, "")),
      epoch,
    )
    as "an empty id names no record"
  let assert Error(_) =
    protocol.encode(
      1,
      protocol.AttentionCommand(protocol.AnswerAttentionAsk(
        session,
        "ask-3f9c01a2b4",
        -1,
        json.Null,
      )),
      epoch,
    )
    as "a revision is never negative"
}

pub fn the_attention_replies_decode_as_one_kept_document_test() {
  list.each(
    ["sessions.attention", "attention.read", "attention.answer"],
    fn(name) {
      let frame =
        "{\"v\":2,\"reply_to\":4,\"event\":\""
        <> name
        <> "\",\"body\":{\"x\":1}}"
      assert protocol.decode(frame)
        == Ok(protocol.Answer(
          4,
          name,
          protocol.AttentionReply(json.Object([#("x", json.Int(1))])),
        ))
    },
  )
}

// A session in no project says nothing about one, in the request and in the list
// (protocol-change/138).
pub fn a_creation_and_a_row_carry_the_project_only_when_there_is_one_test() {
  let encoded = fn(project) {
    protocol.encode(
      1,
      protocol.CreateSession(
        "key",
        "/work",
        "New",
        "",
        "",
        "",
        "",
        agency_limits.empty,
        None,
        project,
      ),
      protocol.Epoch("current"),
    )
  }
  let assert Ok(plain) = encoded(None) as "a creation in no project encodes"
  assert !string.contains(plain, "\"project\"")
  let assert Ok(member) = encoded(Some("p-1")) as "a creation in one encodes"
  assert string.contains(member, "\"project\":\"p-1\"")

  let assert Ok(protocol.Answer(_, _, protocol.SessionsReply(page))) =
    protocol.decode(
      "{\"v\":2,\"reply_to\":7,\"event\":\"sessions.list\",\"body\":{\"revision\":9,\"sessions\":["
      <> row("00000000-0000-7000-8000-000000000001", ",\"project\":\"p-1\"")
      <> ","
      <> row("00000000-0000-7000-8000-000000000002", "")
      <> "],\"after\":null}}",
    )
    as "a page with a member decodes"
  assert list.map(page.sessions, fn(session) { session.project })
    == [Some("p-1"), None]
}

// The conversation is a read, so a terminal may send it again.
pub fn the_conversation_is_a_read_whose_body_is_kept_test() {
  let ask =
    protocol.ProjectsCommand("projects.conversation", [
      #("project", json.String("p-1")),
    ])
  assert !protocol.mutates(ask)
  assert protocol.mutates(protocol.ProjectsCommand("projects.archive", []))

  let assert Ok(protocol.Answer(..)) =
    protocol.decode(
      "{\"v\":2,\"reply_to\":7,\"event\":\"projects.conversation\",\"body\":{\"entries\":[]}}",
    )
    as "the reply is one this client knows"
}
