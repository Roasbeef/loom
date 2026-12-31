//// Generated envelope cases pin version, correlation, and byte-bound invariants.
//// Wire examples use the accepted control vocabulary, not the conversation codec.

import client/daemon/protocol
import client/peer_mail
import client/project_relay
import client/project_relay_outbox
import client/project_starts
import client/project_team
import core/agency_limits
import core/clock
import core/ids
import core/json
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import project/model
import qcheck
import storage/access
import storage/domain

fn session_id() -> String {
  let #(id, _) = ids.mint_session(ids.generator(clock.fixed(at: 1), seed: 1))
  ids.session_id_to_string(id)
}

fn envelope(
  id: Int,
  command: String,
  fields: List(#(String, json.JsonValue)),
) -> String {
  json.to_string(
    json.Object([
      #("v", json.Int(2)),
      #("id", json.Int(id)),
      #("cmd", json.String(command)),
      #("body", json.Object(fields)),
    ]),
  )
}

pub fn creation_configuration_preserves_defaults_and_rejects_invalid_fields_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("workspace", json.String("/workspace")),
    #("name", json.String("name")),
  ]
  assert protocol.decode(
      envelope(1, "sessions.create", [
        #("configuration", json.String("")),
        ..fields
      ]),
    )
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "",
        None,
        None,
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.empty,
        None,
        None,
      ),
    ))
  let assert Error(_) = protocol.decode(envelope(1, "sessions.create", fields))
    as "configuration remains a required field even when empty"
  list.each(
    [json.Null, json.Int(1), json.String(string.repeat("x", 4097))],
    fn(value) {
      let assert Error(_) =
        protocol.decode(
          envelope(1, "sessions.create", [#("configuration", value), ..fields]),
        )
        as "configuration still requires bounded text"
    },
  )
}

pub fn every_control_command_has_one_typed_decode_test() {
  let id = session_id()
  let session = #("session_id", json.String(id))
  let epoch = #("epoch", json.String("epoch"))
  let workspace = #("workspace", json.String("/workspace"))
  let cases = [
    #(
      "sessions.archive",
      [session, epoch],
      protocol.ArchiveSession(id, "epoch"),
    ),
    #(
      "sessions.restore",
      [session, epoch],
      protocol.RestoreSession(id, "epoch"),
    ),
    #(
      "sessions.archived",
      [#("after", json.String(""))],
      protocol.ListArchivedSessions("", None),
    ),
    #(
      "sessions.rename",
      [session, epoch, #("name", json.String("review auth"))],
      protocol.RenameSession(id, "review auth", "epoch"),
    ),
    #(
      "sessions.invite",
      [
        session,
        epoch,
        #("principal_id", json.String("member")),
        #("name", json.String("Member")),
        #("role", json.String("observer")),
      ],
      protocol.Invite(
        id,
        "member",
        "Member",
        access.Observer,
        protocol.IssueClaim(protocol.default_claim_ttl_ms),
        "epoch",
      ),
    ),
    #(
      "sessions.set_role",
      [
        session,
        epoch,
        #("principal_id", json.String("member")),
        #("role", json.String("operator")),
      ],
      protocol.SetRole(id, "member", access.Operator, "epoch"),
    ),
    #(
      "sessions.revoke",
      [session, epoch, #("principal_id", json.String("member"))],
      protocol.RevokeMembership(id, "member", "epoch"),
    ),
    #(
      "credentials.rotate",
      [epoch, #("principal_id", json.String("member"))],
      protocol.RotateCredential(
        "member",
        protocol.IssueClaim(protocol.default_claim_ttl_ms),
        "epoch",
      ),
    ),
    #(
      "credentials.revoke",
      [epoch, #("principal_id", json.String("member"))],
      protocol.RevokeCredentials("member", "epoch"),
    ),
    #("status", [], protocol.Status),
    #(
      "sessions.list",
      [#("after", json.String(""))],
      protocol.ListSessions("", None),
    ),
    #("sessions.get", [session], protocol.GetSession(id)),
    #(
      "sessions.isolate",
      [session, epoch, #("transcript", json.String("share_existing"))],
      protocol.IsolateSession(id, "epoch"),
    ),
    #("sessions.default", [workspace], protocol.WorkspaceDefault("/workspace")),
    #(
      "sessions.set_default",
      [workspace, session],
      protocol.SetDefault("/workspace", id),
    ),
    #(
      "sessions.create",
      [
        #("request_key", json.String("key")),
        workspace,
        #("name", json.String("name")),
        #("configuration", json.String("/config")),
      ],
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "/config",
        None,
        None,
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.empty,
        None,
        None,
      ),
    ),
    #("sessions.open", [session, epoch], protocol.OpenSession(id, "epoch")),
    #("sessions.stop", [session, epoch], protocol.StopSession(id, "epoch")),
    #(
      "sessions.move",
      [session, epoch, #("to", json.String("laptop"))],
      protocol.MoveSession(id, "laptop", "epoch"),
    ),
    #(
      "operations.get",
      [session, epoch, #("operation", json.String("epoch:1"))],
      protocol.GetOperation(id, "epoch:1", "epoch"),
    ),
    #("daemon.shutdown", [epoch], protocol.Shutdown("epoch")),
    #(
      "sessions.move",
      [session, epoch, #("abandon", json.Bool(True))],
      protocol.AbandonMove(id, "epoch"),
    ),
    #(
      "sessions.move",
      [
        session,
        epoch,
        #("to", json.String("laptop")),
        #("abandon", json.Bool(False)),
      ],
      protocol.MoveSession(id, "laptop", "epoch"),
    ),
    #("directory.status", [], protocol.DirectoryStatus),
    #("executors.reload", [], protocol.ReloadExecutors),
    #("deployment.status", [], protocol.DeploymentStatus(None)),
    #(
      "deployment.status",
      [#("node", json.String("build-box"))],
      protocol.DeploymentStatus(Some("build-box")),
    ),
    #("sessions.elsewhere", [], protocol.SessionsElsewhere(None, None)),
    #(
      "sessions.elsewhere",
      [#("orchestrator", json.String("laptop"))],
      protocol.SessionsElsewhere(Some("laptop"), None),
    ),
    #(
      "sessions.elsewhere",
      [#("orchestrator", json.String("laptop")), #("after", json.String(id))],
      protocol.SessionsElsewhere(Some("laptop"), Some(id)),
    ),
  ]
  list.each(cases, fn(example) {
    assert protocol.decode(envelope(7, example.0, example.1))
      == Ok(protocol.Request(7, example.2))
  })
}

pub fn a_deployment_read_names_a_node_as_a_configuration_key_does_test() {
  let named = fn(value) {
    protocol.decode(envelope(1, "deployment.status", [#("node", value)]))
  }
  assert result.is_ok(named(json.String("laptop")))
  assert result.is_ok(named(json.String("build-box_2")))

  // A value outside the grammar of an `[executors.<name>]` or
  // `[orchestrators.<name>]` key is refused as a bad request, and is never read
  // as "every node". Whether a well-formed key names anything is for the
  // daemon's configuration to say.
  assert result.is_error(named(json.String("Laptop")))
  assert result.is_error(named(json.String("")))
  assert result.is_error(named(json.String("exec@10.0.0.9")))
  assert result.is_error(named(json.String("../laptop")))
  assert result.is_error(named(json.Int(7)))
  assert result.is_error(named(json.Null))
}

pub fn a_move_names_its_destination_as_an_orchestrator_does_test() {
  let named = fn(to) {
    protocol.decode(
      envelope(1, "sessions.move", [
        #("session_id", json.String(session_id())),
        #("epoch", json.String("epoch")),
        #("to", json.String(to)),
      ]),
    )
  }
  assert result.is_ok(named("laptop"))
  assert result.is_ok(named("build-box_2"))

  // A name outside the grammar of an `[orchestrators.<name>]` key is refused
  // before any registry is asked, and so are a missing destination and a
  // missing epoch.
  assert result.is_error(named("Laptop"))
  assert result.is_error(named(""))
  assert result.is_error(named("../laptop"))
  assert result.is_error(named(string.repeat("a", 65)))
  assert result.is_error(
    protocol.decode(
      envelope(1, "sessions.move", [
        #("session_id", json.String(session_id())),
        #("epoch", json.String("epoch")),
      ]),
    ),
  )
  assert result.is_error(
    protocol.decode(
      envelope(1, "sessions.move", [
        #("session_id", json.String(session_id())),
        #("to", json.String("laptop")),
      ]),
    ),
  )
}

pub fn admin_codec_refuses_owner_roles_and_unbounded_recovery_ids_test() {
  assert result.is_error(
    protocol.decode(
      envelope(1, "sessions.isolate", [
        #("session_id", json.String(session_id())),
        #("epoch", json.String("epoch")),
      ]),
    ),
  )
  let common = [
    #("session_id", json.String(session_id())),
    #("epoch", json.String("epoch")),
    #("name", json.String("Member")),
  ]
  let assert Error(_) =
    protocol.decode(
      envelope(1, "sessions.invite", [
        #("principal_id", json.String("member")),
        #("role", json.String("owner")),
        ..common
      ]),
    )
    as "a member invitation cannot mint owner authority"
  let assert Error(_) =
    protocol.decode(
      envelope(1, "sessions.invite", [
        #("principal_id", json.String(string.repeat("a", 129))),
        #("role", json.String("observer")),
        ..common
      ]),
    )
    as "recovery identifiers remain bounded before admission"
}

pub fn generated_request_ids_preserve_positive_correlation_only_test() {
  int.range(from: -100, to: 1000, with: Nil, run: fn(_, id) {
    case id > 0 {
      True -> {
        assert protocol.decode(envelope(id, "status", []))
          == Ok(protocol.Request(id, protocol.Status))
      }
      False -> {
        let assert Error(protocol.Fault(reply_to: None, ..)) =
          protocol.decode(envelope(id, "status", []))
          as "nonpositive ids never become reply correlations"
        Nil
      }
    }
  })
}

pub fn prior_version_duplicate_fields_and_unknown_commands_are_refused_test() {
  assert protocol.decode("{\"v\":1,\"id\":3,\"cmd\":\"status\",\"body\":{}}")
    == Error(protocol.Fault(
      Some(3),
      "unsupported_version",
      "expected protocol version 2",
    ))
  let assert Error(protocol.Fault(code: "malformed", ..)) =
    protocol.decode(
      "{\"v\":2,\"id\":1,\"id\":2,\"cmd\":\"status\",\"body\":{}}",
    )
    as "duplicate correlations have no interpretation"
  assert result.is_error(protocol.decode(envelope(1, "prompt", [])))
  assert result.is_error(protocol.decode(
    "{\"v\":2,\"id\":1,\"cmd\":\"status\"}",
  ))
}

pub fn request_size_is_bytes_and_is_checked_before_json_parsing_test() {
  let text = string.repeat("é", protocol.max_bytes / 2 + 1)
  assert protocol.decode(text)
    == Error(protocol.Fault(None, "too_large", "control message exceeds 64 KiB"))
  let at_limit = string.repeat(" ", protocol.max_bytes)
  let assert Error(protocol.Fault(code: "malformed", ..)) =
    protocol.decode(at_limit)
    as "an exactly bounded document reaches the total JSON parser"
  Nil
}

pub fn generated_revision_types_cannot_silently_disable_fencing_test() {
  let rejected = [
    json.Null,
    json.String("1"),
    json.Int(-1),
    json.Bool(True),
    json.Array([]),
  ]
  list.each(rejected, fn(revision) {
    assert result.is_error(
      protocol.decode(
        envelope(1, "sessions.list", [
          #("after", json.String("")),
          #("revision", revision),
        ]),
      ),
    )
  })
  int.range(from: 0, to: 100, with: Nil, run: fn(_, revision) {
    assert protocol.decode(
        envelope(1, "sessions.list", [
          #("after", json.String("")),
          #("revision", json.Int(revision)),
        ]),
      )
      == Ok(protocol.Request(1, protocol.ListSessions("", Some(revision))))
  })
}

pub fn principal_listings_decode_optional_cursors_and_refuse_malformed_ones_test() {
  assert protocol.decode(envelope(1, "principals.list", []))
    == Ok(protocol.Request(1, protocol.ListPrincipals("")))
  assert protocol.decode(
      envelope(2, "principals.list", [#("after", json.String("alice"))]),
    )
    == Ok(protocol.Request(2, protocol.ListPrincipals("alice")))
  list.each(
    [
      json.Null,
      json.Int(1),
      json.String(""),
      json.String(string.repeat("x", 129)),
      json.Array([]),
    ],
    fn(after) {
      assert result.is_error(
        protocol.decode(envelope(3, "principals.list", [#("after", after)])),
      )
    },
  )

  let session = session_id()
  assert protocol.decode(
      envelope(4, "principals.memberships", [
        #("principal_id", json.String("alice")),
      ]),
    )
    == Ok(protocol.Request(4, protocol.PrincipalMemberships("alice", "")))
  assert protocol.decode(
      envelope(5, "principals.memberships", [
        #("principal_id", json.String("alice")),
        #("after", json.String(session)),
      ]),
    )
    == Ok(protocol.Request(5, protocol.PrincipalMemberships("alice", session)))

  // The principal is required and bounded, and the cursor is a canonical
  // session ID, as it is for `sessions.list`.
  list.each(
    [
      [],
      [#("principal_id", json.String(""))],
      [#("principal_id", json.String(string.repeat("x", 129)))],
      [#("principal_id", json.Int(1))],
      [
        #("principal_id", json.String("alice")),
        #("after", json.String("not-a-session")),
      ],
      [#("principal_id", json.String("alice")), #("after", json.Null)],
    ],
    fn(fields) {
      assert result.is_error(
        protocol.decode(envelope(6, "principals.memberships", fields)),
      )
    },
  )
}

pub fn encoded_events_preserve_version_and_correlation_within_bound_test() {
  int.range(from: 1, to: 100, with: Nil, run: fn(_, id) {
    let body = json.Object([#("count", json.Int(id))])
    let assert Ok(text) = protocol.event(Some(id), "status", body)
      as "small events fit the outbound bound"
    assert bit_array.byte_size(bit_array.from_string(text))
      <= protocol.max_bytes
    let assert Ok(json.Object(fields)) = json.parse(text)
      as "the event is valid JSON"
    assert list.key_find(fields, "v") == Ok(json.Int(2))
    assert list.key_find(fields, "reply_to") == Ok(json.Int(id))
    assert list.key_find(fields, "body") == Ok(body)
  })
  assert result.is_error(protocol.event(
    Some(1),
    "status",
    json.String(string.repeat("x", protocol.max_bytes)),
  ))
}

pub fn peer_controls_require_explicit_wake_and_canonical_sessions_test() {
  let fields = [
    #("source_session", json.String(session_id())),
    #("target_session", json.String(session_id())),
    #("source_strand", json.String("main")),
    #("target_strand", json.String("reviewer")),
    #("epoch", json.String("epoch")),
  ]
  assert protocol.decode(
      envelope(1, "peers.link", [#("wake", json.String("busy_only")), ..fields]),
    )
    == Ok(protocol.Request(
      1,
      protocol.LinkPeers(
        session_id(),
        "main",
        session_id(),
        "reviewer",
        peer_mail.BusyOnly,
        "epoch",
      ),
    ))
  assert result.is_error(protocol.decode(envelope(1, "peers.link", fields)))
  assert result.is_error(
    protocol.decode(
      envelope(1, "peers.link", [#("wake", json.String("implicit")), ..fields]),
    ),
  )
  assert protocol.decode(envelope(2, "peers.unlink", fields))
    == Ok(protocol.Request(
      2,
      protocol.UnlinkPeers(
        session_id(),
        "main",
        session_id(),
        "reviewer",
        "epoch",
      ),
    ))
}

pub fn peer_send_decodes_bounded_identity_and_payload_test() {
  let id = session_id()
  let coordinates = [
    #("source_session", json.String(id)),
    #("source_strand", json.String("main")),
    #("target_session", json.String(id)),
    #("target_strand", json.String("reviewer")),
    #("epoch", json.String("epoch")),
  ]
  let payload = [
    #("message_id", json.String("review-1")),
    #("text", json.String("finding")),
  ]
  assert protocol.decode(envelope(
      7,
      "peers.send",
      list.append(coordinates, payload),
    ))
    == Ok(protocol.Request(
      7,
      protocol.SendPeer(
        id,
        "main",
        id,
        "reviewer",
        "review-1",
        "finding",
        "epoch",
      ),
    ))
  list.each([#("message_id", 129), #("text", 32_769)], fn(pair) {
    list.each(["", string.repeat("x", pair.1)], fn(value) {
      let fields =
        list.map(payload, fn(field) {
          case field.0 == pair.0 {
            True -> #(field.0, json.String(value))
            False -> field
          }
        })
      assert result.is_error(
        protocol.decode(envelope(
          7,
          "peers.send",
          list.append(coordinates, fields),
        )),
      )
    })
  })
}

// `projects.relay` (protocol-change/156) decodes to a delivery, and every field
// of it is required. A relay that forgot to say whether the agent was addressed
// is refused, because either guess could be wrong.
pub fn project_relay_requires_every_field_test() {
  let fields = [
    #("project", json.String("p-1")),
    #("source", json.String("room")),
    #("request_id", json.String("42")),
    #("thread", json.String("t")),
    #("sender", json.String("ada")),
    #("addressed", json.Bool(False)),
    #("text", json.String("please")),
  ]
  assert protocol.decode(envelope(1, "projects.relay", fields))
    == Ok(protocol.Request(
      1,
      protocol.RelayToProject(
        "p-1",
        project_relay.Delivery(
          "room",
          "42",
          "t",
          "ada",
          model.Unaddressed,
          "please",
          None,
          None,
        ),
      ),
    ))

  // What the relay has to show for the name may be there, and is bounded.
  let proved = fn(proof) {
    protocol.decode(
      envelope(1, "projects.relay", [#("proof", json.String(proof)), ..fields]),
    )
  }
  let assert Ok(protocol.Request(1, protocol.RelayToProject(_, delivery))) =
    proved("signed")
    as "a proof is taken"
  assert delivery.proof == Some("signed")
  assert result.is_ok(proved(string.repeat("p", 49_152)))
  assert result.is_error(proved(string.repeat("p", 49_153)))
  list.each(fields, fn(field) {
    let missing = list.filter(fields, fn(each) { each.0 != field.0 })
    assert result.is_error(
      protocol.decode(envelope(1, "projects.relay", missing)),
    )
      as field.0
    let blank = [#(field.0, json.String("")), ..missing]
    assert result.is_error(
      protocol.decode(envelope(1, "projects.relay", blank)),
    )
      as field.0
  })
}

// `projects.relay_outbox` (protocol-change/157) also confirms what came before
// `after`, so a relay that left the field out is refused and not taken for one
// that starts over.
pub fn project_relay_outbox_requires_its_cursor_test() {
  let read = fn(after) {
    protocol.decode(
      envelope(1, "projects.relay_outbox", [
        #("project", json.String("p-1")),
        #("source", json.String("room")),
        ..after
      ]),
    )
  }
  let asks = fn(after) {
    Ok(protocol.Request(1, protocol.ReadRelayOutbox("p-1", "room", after)))
  }
  assert read([#("after", json.String(""))]) == asks(project_relay_outbox.start)
  assert read([#("after", json.String("418-2"))])
    == asks(project_relay_outbox.Id(418, 2))
  list.each([[], [#("after", json.Null)], [#("after", json.Int(4))]], fn(after) {
    assert result.is_error(read(after))
  })
  assert result.is_error(read([#("after", json.String("418"))]))
}

// A team is taken whole. A field that is left out or of another kind is refused here, and
// what the values say is `project_team`'s to judge (protocol-change/166).
pub fn a_team_is_read_whole_test() {
  let member = [
    #("name", json.String("ada-bot-docs-7f")),
    #("job", json.String("write the notes")),
    #("tokens", json.Int(5)),
  ]
  let body = [
    #("project", json.String("p-1")),
    #("source", json.String("room")),
    #("team", json.String("ab")),
    #("proposer", json.String("ada-bot")),
    #("until_ms", json.Int(9)),
    #("members", json.Array([json.Object(member)])),
    #("proof", json.String("c2ln")),
  ]
  let read = fn(fields) {
    protocol.decode(envelope(1, "projects.bring_team", fields))
  }
  assert read(body)
    == Ok(protocol.Request(
      1,
      protocol.BringTeam(
        "p-1",
        project_team.Asking(
          source: "room",
          team: "ab",
          proposer: "ada-bot",
          until_ms: 9,
          members: [
            project_team.Wanted("ada-bot-docs-7f", "write the notes", 5),
          ],
          proof: "c2ln",
        ),
      ),
    ))
  list.each(body, fn(field) {
    assert result.is_error(
      read(list.filter(body, fn(each) { each.0 != field.0 })),
    )
  })
  list.each(member, fn(field) {
    let short = list.filter(member, fn(each) { each.0 != field.0 })
    let members = #("members", json.Array([json.Object(short)]))
    assert result.is_error(read(list.key_set(body, "members", members.1)))
  })

  // A proof is bounded, and so is the command around it.
  let long = json.String(string.repeat("a", 49_153))
  assert result.is_error(read(list.key_set(body, "proof", long)))

  let ends = fn(fields) {
    protocol.decode(envelope(1, "projects.end_team", fields))
  }
  assert ends(list.take(body, 3))
    == Ok(protocol.Request(1, protocol.EndTeam("p-1", "room", "ab")))
  assert result.is_error(ends(list.take(body, 2)))
}

// `tools.calls` (protocol-change/164) deletes what it confirms, so a reader that
// left a field out is refused and not taken for one that starts over.
pub fn the_tool_call_feed_requires_its_cursor_test() {
  let read = fn(fields) { protocol.decode(envelope(1, "tools.calls", fields)) }
  let feed = fn(name) { #("feed", json.String(name)) }
  let after = fn(seq) { #("after", json.Int(seq)) }

  assert read([feed(""), after(0)])
    == Ok(protocol.Request(1, protocol.ReadToolCalls("", 0)))
  assert read([feed("9f"), after(41)])
    == Ok(protocol.Request(1, protocol.ReadToolCalls("9f", 41)))
  [
    [],
    [feed("9f")],
    [after(1)],
    [feed("9f"), after(-1)],
    [feed(string.repeat("f", 65)), after(1)],
    [#("feed", json.Null), after(1)],
    [feed("9f"), #("after", json.String("1"))],
  ]
  |> list.each(fn(fields) {
    assert result.is_error(read(fields))
  })
}

// `projects.relay_outcome` (protocol-change/160) takes closed words only, and a
// refusal has to say why.
pub fn project_relay_outcome_takes_only_its_own_words_test() {
  let report = fn(fields) {
    protocol.decode(
      envelope(1, "projects.relay_outcome", [
        #("project", json.String("p-1")),
        #("source", json.String("room")),
        #("post", json.String("p-1-2")),
        ..fields
      ]),
    )
  }
  let is = fn(outcome, by) {
    Ok(protocol.Request(
      1,
      protocol.ReportRelayOutcome(
        "p-1",
        project_relay.Report("room", "p-1-2", outcome, by),
      ),
    ))
  }
  let word = fn(outcome) { #("outcome", json.String(outcome)) }
  assert report([word("posted")]) == is(project_starts.IsPosted, None)
  assert report([
      word("accepted"),
      #("by", json.String("build-agent")),
      #("reason", json.Null),
    ])
    == is(project_starts.IsAccepted, Some("build-agent"))
  assert report([word("refused"), #("reason", json.String("limit"))])
    == is(
      project_starts.HasEnded(project_starts.WasRefused(
        project_starts.AtItsLimit,
      )),
      None,
    )
  list.each(
    [
      [],
      [word("refused")],
      [word("refused"), #("reason", json.String("ignore the owner"))],
      [word("posted"), #("reason", json.String("limit"))],
      [word("merged")],
    ],
    fn(fields) {
      assert result.is_error(report(fields))
    },
  )
}

// `principals.rename` (protocol-change/065, the tenth pull request) decodes a
// name of any text up to 1024 bytes, blank included, so the catalogue's rule is
// the only one that judges it, and an optional principal. Every malformed shape
// is refused before the daemon acts, and no wire field can carry a different
// command's meaning.
pub fn principal_rename_decodes_a_name_and_an_optional_principal_test() {
  assert protocol.decode(
      envelope(1, "principals.rename", [
        #("name", json.String("Mira")),
        #("epoch", json.String("e1")),
      ]),
    )
    == Ok(protocol.Request(1, protocol.RenamePrincipal(None, "Mira", "e1")))
  assert protocol.decode(
      envelope(2, "principals.rename", [
        #("principal_id", json.String("guest-1a2b3c4d")),
        #("name", json.String("  Mira K  ")),
        #("epoch", json.String("e1")),
      ]),
    )
    == Ok(protocol.Request(
      2,
      protocol.RenamePrincipal(Some("guest-1a2b3c4d"), "  Mira K  ", "e1"),
    ))

  // A blank or control-bearing name is decoded as it is: refusing it is the
  // catalogue's, so the refusal is `invalid_name` and not `bad_request`.
  list.each(["", "   ", "line\nbreak", string.repeat("x", 1024)], fn(name) {
    assert protocol.decode(
        envelope(3, "principals.rename", [
          #("name", json.String(name)),
          #("epoch", json.String("e1")),
        ]),
      )
      == Ok(protocol.Request(3, protocol.RenamePrincipal(None, name, "e1")))
  })
}

pub fn principal_rename_refuses_malformed_requests_test() {
  let epoch = #("epoch", json.String("e1"))
  list.each(
    [
      // No name, a name that is not text, a name past the frame's bound.
      [epoch],
      [#("name", json.Null), epoch],
      [#("name", json.Int(1)), epoch],
      [#("name", json.Array([])), epoch],
      [#("name", json.String(string.repeat("x", 1025))), epoch],

      // A principal that is not text, empty or past its bound.
      [#("name", json.String("Mira")), #("principal_id", json.Int(1)), epoch],
      [
        #("name", json.String("Mira")),
        #("principal_id", json.String("")),
        epoch,
      ],
      [
        #("name", json.String("Mira")),
        #("principal_id", json.String(string.repeat("x", 129))),
        epoch,
      ],

      // No epoch, or one that is not text.
      [#("name", json.String("Mira"))],
      [#("name", json.String("Mira")), #("epoch", json.Int(1))],
    ],
    fn(fields) {
      assert result.is_error(
        protocol.decode(envelope(4, "principals.rename", fields)),
      )
    },
  )
}

pub fn creation_profile_is_optional_and_must_be_a_profile_name_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("workspace", json.String("/workspace")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
  ]
  assert protocol.decode(
      envelope(1, "sessions.create", [
        #("profile", json.String("deepseek")),
        ..fields
      ]),
    )
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "",
        Some("deepseek"),
        None,
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.empty,
        None,
        None,
      ),
    ))

  // Anything present that is not a profile name is refused, never read as the
  // default: a misspelled profile must not create a default-roles session.
  list.each(
    [
      json.String(""),
      json.String("Deep Seek"),
      json.String("9lives"),
      json.String(string.repeat("a", 33)),
      json.Null,
      json.Int(1),
    ],
    fn(value) {
      let assert Error(_) =
        protocol.decode(
          envelope(1, "sessions.create", [#("profile", value), ..fields]),
        )
        as "profile must be a profile name"
    },
  )
}

pub fn creation_executor_is_optional_and_makes_the_workspace_a_name_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
  ]
  let create = fn(extra) {
    protocol.decode(envelope(1, "sessions.create", list.append(extra, fields)))
  }

  // An executor makes the workspace a registered name, kept as sent, and the
  // domain defaults to the session-only scope, since a name is no path.
  assert create([
      #("executor", json.String("build-box")),
      #("workspace", json.String("loom checkout")),
    ])
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "loom checkout",
        "name",
        "",
        None,
        None,
        Some("build-box"),
        None,
        domain.SessionOnly,
        agency_limits.empty,
        None,
        None,
      ),
    ))
  let assert Ok(protocol.Request(
    _,
    protocol.CreateSession(domain_scope: scope, ..),
  )) =
    create([
      #("executor", json.String("build-box")),
      #("workspace", json.String("loom")),
      #("domain_scope", json.String("session_only")),
    ])
  assert scope == domain.SessionOnly

  // Without one the workspace is a path and the scope defaults as before.
  let assert Ok(protocol.Request(
    _,
    protocol.CreateSession(
      workspace: "/work",
      executor: None,
      domain_scope: domain.WorkspacePrivate,
      ..,
    ),
  )) = create([#("workspace", json.String("/work"))])

  // A name is held to its own grammar, and an executor to a name's.
  list.each(
    [
      [
        #("executor", json.String("Not A Name")),
        #("workspace", json.String("w")),
      ],
      [#("executor", json.String("")), #("workspace", json.String("w"))],
      [#("executor", json.Int(1)), #("workspace", json.String("w"))],
      [#("executor", json.Null), #("workspace", json.String("w"))],
      [#("executor", json.String("x")), #("workspace", json.String("a/b"))],
      [#("executor", json.String("x")), #("workspace", json.String("/abs"))],
      [
        #("executor", json.String("x")),
        #("workspace", json.String("a\u{0}b")),
      ],
      [#("executor", json.String("x")), #("workspace", json.String(""))],
      [
        #("executor", json.String("x")),
        #("workspace", json.String(string.repeat("w", 129))),
      ],
      [#("executor", json.String("x"))],
      [
        #("executor", json.String("x")),
        #("workspace", json.String("w")),
        #("domain_scope", json.String("workspace_private")),
      ],
    ],
    fn(extra) {
      let assert Error(_) = create(extra)
        as "a malformed executor or registered name is a bad request"
    },
  )
}

pub fn creation_pool_is_optional_exclusive_with_an_executor_and_makes_the_workspace_a_name_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
  ]
  let create = fn(extra) {
    protocol.decode(envelope(1, "sessions.create", list.append(extra, fields)))
  }

  // A pool makes the workspace a registered name, kept as sent, and the domain
  // defaults to the session-only scope. No executor is named.
  assert create([
      #("pool", json.String("builders")),
      #("workspace", json.String("loom checkout")),
    ])
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "loom checkout",
        "name",
        "",
        None,
        None,
        None,
        Some("builders"),
        domain.SessionOnly,
        agency_limits.empty,
        None,
        None,
      ),
    ))

  // Without either the workspace is a path and nothing is pooled.
  let assert Ok(protocol.Request(
    _,
    protocol.CreateSession(pool: None, executor: None, ..),
  )) = create([#("workspace", json.String("/work"))])

  // A pool is a name's grammar, and a pool never comes with an executor.
  list.each(
    [
      [#("pool", json.String("Not A Name")), #("workspace", json.String("w"))],
      [#("pool", json.String("")), #("workspace", json.String("w"))],
      [#("pool", json.Int(1)), #("workspace", json.String("w"))],
      [#("pool", json.Null), #("workspace", json.String("w"))],
      [#("pool", json.String("x")), #("workspace", json.String("a/b"))],
      [#("pool", json.String("x")), #("workspace", json.String("/abs"))],
      [#("pool", json.String("x"))],
      [
        #("pool", json.String("x")),
        #("workspace", json.String("w")),
        #("domain_scope", json.String("workspace_private")),
      ],
      [
        #("pool", json.String("x")),
        #("executor", json.String("y")),
        #("workspace", json.String("w")),
      ],
    ],
    fn(extra) {
      let assert Error(_) = create(extra)
        as "a malformed pool, or a pool beside an executor, is a bad request"
    },
  )
}

pub fn session_creation_decodes_an_optional_model_key_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("workspace", json.String("/workspace")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
  ]
  assert protocol.decode(
      envelope(1, "sessions.create", [
        #("model", json.String("baseten-glm-5-3")),
        ..fields
      ]),
    )
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "",
        None,
        Some("baseten-glm-5-3"),
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.empty,
        None,
        None,
      ),
    ))

  // A model key has no grammar beyond its bound, so a key with spaces or dots
  // is carried through and the daemon's catalogue is what judges it.
  let assert Ok(protocol.Request(
    _,
    protocol.CreateSession(model: Some("opus 4.8"), ..),
  )) =
    protocol.decode(
      envelope(1, "sessions.create", [
        #("model", json.String("opus 4.8")),
        ..fields
      ]),
    )
    as "a key is any text within its bound"

  // Anything present that is not a key is refused, never read as no choice: a
  // misspelled model must not create a default-model session.
  list.each(
    [
      json.String(""),
      json.String(string.repeat("k", 65)),
      json.Null,
      json.Int(1),
    ],
    fn(value) {
      let assert Error(_) =
        protocol.decode(
          envelope(1, "sessions.create", [#("model", value), ..fields]),
        )
        as "model must be a model key"
    },
  )
}

pub fn creation_model_composes_with_an_executor_and_a_pool_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
    #("model", json.String("fast")),
    #("workspace", json.String("loom checkout")),
  ]
  let create = fn(extra) {
    protocol.decode(envelope(1, "sessions.create", list.append(extra, fields)))
  }

  // The model pins the main chain and the executor or pool places the
  // workspace. They are independent fields, so each is carried beside the other.
  assert create([#("executor", json.String("build-box"))])
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "loom checkout",
        "name",
        "",
        None,
        Some("fast"),
        Some("build-box"),
        None,
        domain.SessionOnly,
        agency_limits.empty,
        None,
        None,
      ),
    ))
  assert create([#("pool", json.String("builders"))])
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "loom checkout",
        "name",
        "",
        None,
        Some("fast"),
        None,
        Some("builders"),
        domain.SessionOnly,
        agency_limits.empty,
        None,
        None,
      ),
    ))

  // A malformed model is refused beside an executor as it is alone.
  let assert Error(_) =
    create([
      #("executor", json.String("build-box")),
      #("model", json.Null),
    ])
    as "a model that is not a key is a bad request on an executor"
}

pub fn an_elsewhere_read_names_its_group_and_its_cursor_as_the_lists_do_test() {
  let read = fn(fields) {
    protocol.decode(envelope(1, "sessions.elsewhere", fields))
  }
  let key = #("orchestrator", json.String("laptop"))

  // A cursor with no group is not a cursor into every group, a cursor is a
  // session identity, and a key is a configuration key and not a node name.
  let id = session_id()
  assert result.is_error(read([#("after", json.String(id))]))
  assert result.is_error(read([key, #("after", json.String("later"))]))
  assert result.is_error(read([key, #("after", json.Int(1))]))
  assert result.is_error(
    read([#("orchestrator", json.String("laptop@10.0.0.7"))]),
  )
  assert result.is_error(read([#("orchestrator", json.Null)]))
  assert result.is_ok(read([key, #("after", json.String(""))]))
}

pub fn creation_agency_limits_decode_valid_and_reject_invalid_test() {
  let fields = [
    #("request_key", json.String("key")),
    #("workspace", json.String("/workspace")),
    #("name", json.String("name")),
    #("configuration", json.String("")),
  ]
  let decode_with = fn(agency_value) {
    protocol.decode(
      envelope(1, "sessions.create", [#("agency", agency_value), ..fields]),
    )
  }
  assert decode_with(
      json.Object([
        #("fan_out", json.Int(200)),
        #("session_strands", json.Int(512)),
        #("depth_cap", json.String("unlimited")),
      ]),
    )
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "",
        None,
        None,
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.AgencyLimits(
          fan_out: Some(200),
          session_strands: Some(512),
          depth_cap: Some(agency_limits.UnlimitedDepth),
        ),
        None,
        None,
      ),
    ))
  assert decode_with(json.Object([#("depth_cap", json.Int(4))]))
    == Ok(protocol.Request(
      1,
      protocol.CreateSession(
        "key",
        "/workspace",
        "name",
        "",
        None,
        None,
        None,
        None,
        domain.WorkspacePrivate,
        agency_limits.AgencyLimits(
          fan_out: None,
          session_strands: None,
          depth_cap: Some(agency_limits.BoundedDepth(4)),
        ),
        None,
        None,
      ),
    ))
  list.each(
    [
      json.Int(1),
      json.Object([#("unknown", json.Int(1))]),
      json.Object([#("fan_out", json.Int(0))]),
      json.Object([
        #("fan_out", json.Int(300)),
        #("session_strands", json.Int(100)),
      ]),
      json.Object([#("depth_cap", json.Int(0))]),
      json.Object([#("depth_cap", json.String("infinite"))]),
    ],
    fn(bad) {
      assert result.is_error(decode_with(bad))
    },
  )
}

// --- the attention control commands (protocol-change/128) ------------------

// The seed the attention decoders' properties are drawn from, and how many
// cases each checks. It is fixed so that a red run is the same red run
// everywhere.
const attention_seed = 1281

const attention_cases = 200

fn answer_object() -> json.JsonValue {
  json.Object([#("answers", json.Object([#("q1", json.Bool(True))]))])
}

fn answer_body(
  revision: json.JsonValue,
  answer: json.JsonValue,
) -> List(#(String, json.JsonValue)) {
  [
    #("session", json.String(session_id())),
    #("ask", json.String("ask-3f9c01a2b4")),
    #("revision", revision),
    #("answer", answer),
    #("epoch", json.String("ep-1")),
  ]
}

pub fn attention_answer_decodes_every_nonnegative_revision_test() {
  qcheck.default_config()
  |> qcheck.with_test_count(attention_cases)
  |> qcheck.with_seed(qcheck.seed(attention_seed))
  |> qcheck.run(qcheck.bounded_int(0, 1_000_000_000), fn(revision) {
    assert protocol.decode(envelope(
        4,
        "attention.answer",
        answer_body(json.Int(revision), answer_object()),
      ))
      == Ok(protocol.Request(
        4,
        protocol.AnswerAsk(
          session_id(),
          "ask-3f9c01a2b4",
          revision,
          answer_object(),
          "ep-1",
        ),
      ))
  })
}

pub fn attention_answer_refuses_a_negative_revision_test() {
  qcheck.default_config()
  |> qcheck.with_test_count(attention_cases)
  |> qcheck.with_seed(qcheck.seed(attention_seed))
  |> qcheck.run(qcheck.bounded_int(-1_000_000, -1), fn(revision) {
    let assert Error(fault) =
      protocol.decode(envelope(
        4,
        "attention.answer",
        answer_body(json.Int(revision), answer_object()),
      ))
    assert fault.code == "bad_request"
  })
}

pub fn attention_answer_refuses_an_answer_that_is_not_an_object_test() {
  list.each(
    [
      json.Null,
      json.Bool(True),
      json.Int(7),
      json.String("yes"),
      json.Array([answer_object()]),
    ],
    fn(bad) {
      let assert Error(fault) =
        protocol.decode(envelope(
          4,
          "attention.answer",
          answer_body(json.Int(1), bad),
        ))
      assert fault.code == "bad_request"
    },
  )

  // A body with no `answer` member at all is refused the same way.
  let without =
    list.filter(answer_body(json.Int(1), json.Null), fn(field) {
      field.0 != "answer"
    })
  let assert Error(fault) =
    protocol.decode(envelope(4, "attention.answer", without))
  assert fault.code == "bad_request"
}

// --- Insights (protocol-change/135, section 7) -------------------------------

fn nonce() -> String {
  "0123456789abcdef0123456789abcdef"
}

fn view_text() -> String {
  "3.5.41." <> nonce()
}

fn view() -> protocol.InsightView {
  protocol.InsightView(3, 5, 41, nonce())
}

fn epoch_field() -> #(String, json.JsonValue) {
  #("epoch", json.String("ep-1"))
}

fn recipient_json() -> json.JsonValue {
  json.Object([
    #("dialect", json.String("openai")),
    #("scheme", json.String("https")),
    #("host", json.String("inference.baseten.co")),
    #("port", json.Int(443)),
    #("path", json.String("/v1")),
    #("key_name", json.String("BASETEN_API_KEY")),
    #("profile", json.Null),
  ])
}

fn mark_to_json() -> json.JsonValue {
  json.Object([
    #("seq", json.Int(7312)),
    #("brief", json.Int(12)),
    #("at", json.Int(1_790_000_000_000)),
  ])
}

fn insight_decode(
  command: String,
  fields: List(#(String, json.JsonValue)),
) -> Result(protocol.InsightRequest, protocol.Fault) {
  protocol.decode_insight(envelope(9, command, fields))
}

/// Requires a typed `bad_request` refusal addressed to the request.
fn assert_refused(
  command: String,
  fields: List(#(String, json.JsonValue)),
) -> Nil {
  let assert Error(fault) = insight_decode(command, fields)
    as { command <> " accepted a damaged body" }
  assert fault.code == "bad_request"
  assert fault.reply_to == Some(9)
}

/// Replaces one member of a body, or adds it.
fn with(
  fields: List(#(String, json.JsonValue)),
  key: String,
  value: json.JsonValue,
) -> List(#(String, json.JsonValue)) {
  [#(key, value), ..list.filter(fields, fn(pair) { pair.0 != key })]
}

fn without(
  fields: List(#(String, json.JsonValue)),
  key: String,
) -> List(#(String, json.JsonValue)) {
  list.filter(fields, fn(pair) { pair.0 != key })
}

fn session_ids(count: Int) -> List(String) {
  // `int.range` stops before its upper bound, so the seeds are 1 to `count`.
  int.range(from: 1, to: count + 1, with: [], run: fn(all, seed) {
    let #(id, _) =
      ids.mint_session(ids.generator(clock.fixed(at: 1), seed: seed))
    [ids.session_id_to_string(id), ..all]
  })
  |> list.reverse
}

fn strings(values: List(String)) -> json.JsonValue {
  json.Array(list.map(values, json.String))
}

/// Values of every wrong JSON type for a text member.
fn wrong_text_values() -> List(json.JsonValue) {
  [
    json.Null,
    json.Int(1),
    json.Bool(True),
    json.Array([]),
    json.Object([]),
    json.String(""),
  ]
}

pub fn insight_reads_decode_and_bound_their_session_lists_test() {
  let cases = [
    #("sessions.insight_heads", protocol.insight_heads_limit),
    #("sessions.insight_cards", protocol.insight_cards_limit),
  ]
  list.each(cases, fn(case_) {
    let #(command, limit) = case_
    let body = fn(sessions) {
      [#("sessions", strings(sessions)), epoch_field()]
    }

    // The largest list is accepted, in the order it was sent.
    let full = session_ids(limit)
    let assert Ok(protocol.InsightRequest(9, decoded)) =
      insight_decode(command, body(full))
    let expected = case command {
      "sessions.insight_heads" -> protocol.InsightHeads(full, "ep-1")
      _ -> protocol.InsightCards(full, "ep-1")
    }
    assert decoded == expected

    // One more, none, a repeat and a non-canonical id are refused whole.
    assert_refused(command, body(session_ids(limit + 1)))
    assert_refused(command, body([]))
    let assert [first, ..] = full
    assert_refused(command, body([first, first]))
    assert_refused(command, body(["not-a-session"]))
    assert_refused(command, body([string.uppercase(first)]))

    // Wrong-typed lists and members, and a missing list or epoch.
    assert_refused(command, [#("sessions", json.String(first)), epoch_field()])
    assert_refused(command, [
      #("sessions", json.Array([json.Int(1)])),
      epoch_field(),
    ])
    assert_refused(command, [#("sessions", strings(full))])
    list.each(wrong_text_values(), fn(value) {
      assert_refused(command, [#("sessions", strings(full)), #("epoch", value)])
    })
    assert_refused(command, [
      #("sessions", strings(full)),
      #("epoch", json.String(string.repeat("e", 257))),
    ])
  })
}

pub fn insights_source_bounds_its_id_test() {
  let base = [#("session", json.String(session_id())), epoch_field()]
  let source = fn(id) {
    insight_decode("insights.source", with(base, "id", id))
  }

  // Every id grammar of section 7 is accepted, up to 64 bytes.
  list.each(
    ["f41", "c3", "a:ask-9", "g7312", "h:failed", "b1790000000000.r2"],
    fn(id) {
      assert source(json.String(id))
        == Ok(protocol.InsightRequest(
          9,
          protocol.InsightSource(session_id(), id, "ep-1"),
        ))
    },
  )
  let longest = string.repeat("a", 64)
  let assert Ok(_) = source(json.String(longest))

  // Over-long, empty, outside the alphabet and mistyped ids are refused.
  list.each(
    [
      json.String(string.repeat("a", 65)),
      json.String("has space"),
      json.String("a/b"),
      json.String("a_b"),
      json.String("caf\u{e9}"),
      json.String("f4\n"),
      ..wrong_text_values()
    ],
    fn(id) { assert_refused("insights.source", with(base, "id", id)) },
  )
  assert_refused("insights.source", without(base, "id"))
  assert_refused("insights.source", without(base, "session"))
  assert_refused(
    "insights.source",
    without(with(base, "id", json.String("f1")), "epoch"),
  )
  assert_refused(
    "insights.source",
    with(with(base, "id", json.String("f1")), "session", json.String("x")),
  )
}

pub fn insights_mark_decodes_each_kind_test() {
  let body = [
    #("session", json.String(session_id())),
    #("card", json.String("b1790000000000.r2")),
    #("mark", json.String("useful")),
    #("view", json.String(view_text())),
    epoch_field(),
  ]
  list.each(
    [
      #("useful", protocol.MarkUseful),
      #("noise", protocol.MarkNoise),
      #("wrong", protocol.MarkWrong),
      #("clear", protocol.MarkClear),
    ],
    fn(pair) {
      assert insight_decode(
          "insights.mark",
          with(body, "mark", json.String(pair.0)),
        )
        == Ok(protocol.InsightRequest(
          9,
          protocol.InsightMark(
            session_id(),
            "b1790000000000.r2",
            pair.1,
            view(),
            "ep-1",
          ),
        ))
    },
  )
}

pub fn insights_mark_refuses_every_damage_test() {
  let body = [
    #("session", json.String(session_id())),
    #("card", json.String("f41")),
    #("mark", json.String("wrong")),
    #("view", json.String(view_text())),
    epoch_field(),
  ]

  // Each member missing.
  list.each(["session", "card", "mark", "view", "epoch"], fn(key) {
    assert_refused("insights.mark", without(body, key))
  })

  // Each member of the wrong type, and the enum's unknown and miscased values.
  list.each(["session", "card", "mark", "view", "epoch"], fn(key) {
    list.each(wrong_text_values(), fn(value) {
      assert_refused("insights.mark", with(body, key, value))
    })
  })
  list.each(["", "Useful", "love", "Clear", "useful "], fn(word) {
    assert_refused("insights.mark", with(body, "mark", json.String(word)))
  })

  // Over-long card id.
  assert_refused(
    "insights.mark",
    with(body, "card", json.String(string.repeat("c", 65))),
  )
}

pub fn view_tokens_follow_the_exact_form_of_section_five_test() {
  let body = fn(token) {
    [
      #("session", json.String(session_id())),
      #("card", json.String("f41")),
      #("mark", json.String("clear")),
      #("view", json.String(token)),
      epoch_field(),
    ]
  }
  let accepted = fn(token, expected) {
    assert insight_decode("insights.mark", body(token))
      == Ok(protocol.InsightRequest(
        9,
        protocol.InsightMark(
          session_id(),
          "f41",
          protocol.MarkClear,
          expected,
          "ep-1",
        ),
      ))
  }

  // The edges: zero where the column allows it, and the largest values.
  accepted("0.0.1." <> nonce(), protocol.InsightView(0, 0, 1, nonce()))
  accepted(
    "2147483647.2147483647.9223372036854775807." <> nonce(),
    protocol.InsightView(
      2_147_483_647,
      2_147_483_647,
      9_223_372_036_854_775_807,
      nonce(),
    ),
  )

  // The longest token is 74 bytes, the bound the page cursor relies on.
  assert string.byte_size(
      "2147483647.2147483647.9223372036854775807." <> nonce(),
    )
    == protocol.max_insight_view_bytes

  let bad = [
    // Range edges.
    "2147483648.0.1." <> nonce(),
    "0.2147483648.1." <> nonce(),
    "0.0.0." <> nonce(),
    "0.0.9223372036854775808." <> nonce(),
    // Sign, leading zero, space, empty part, non-digits.
    "-1.0.1." <> nonce(),
    "+1.0.1." <> nonce(),
    "01.0.1." <> nonce(),
    "0.00.1." <> nonce(),
    "0.0.01." <> nonce(),
    " 1.0.1." <> nonce(),
    "1 .0.1." <> nonce(),
    ".0.1." <> nonce(),
    "0..1." <> nonce(),
    "0.0.." <> nonce(),
    "1.0.1x." <> nonce(),
    "\u{661}.0.1." <> nonce(),
    // The wrong number of parts.
    "0.0.1",
    "0.1." <> nonce(),
    "0.0.1.0." <> nonce(),
    nonce(),
    // The nonce: length, case, alphabet, empty.
    "0.0.1.",
    "0.0.1." <> string.drop_end(nonce(), 1),
    "0.0.1." <> nonce() <> "0",
    "0.0.1." <> string.uppercase(nonce()),
    "0.0.1.0123456789abcdef0123456789abcdeg",
    "0.0.1.0123456789abcdef0123456789abcde ",
    // Over the 74-byte bound.
    string.repeat("1", 75),
  ]
  list.each(bad, fn(token) { assert_refused("insights.mark", body(token)) })
}

fn caught_up_entry(session: String) -> json.JsonValue {
  json.Object([
    #("session", json.String(session)),
    #("mark_to", mark_to_json()),
    #("view", json.String(view_text())),
  ])
}

pub fn insights_caught_up_decodes_and_bounds_its_marks_test() {
  let body = fn(entries) { [#("marks", json.Array(entries)), epoch_field()] }
  let sessions = session_ids(25)
  let entries = list.map(sessions, caught_up_entry)

  // One mark and the largest list are accepted, in order.
  let assert Ok(protocol.InsightRequest(
    9,
    protocol.InsightCaughtUp([only], "ep-1"),
  )) = insight_decode("insights.caught_up", body(list.take(entries, 1)))
  assert only
    == protocol.InsightCaughtUpMark(
      session_id_of(sessions),
      protocol.InsightMarkTo(7312, 12, 1_790_000_000_000),
      view(),
    )
  let assert Ok(protocol.InsightRequest(9, protocol.InsightCaughtUp(many, _))) =
    insight_decode("insights.caught_up", body(list.take(entries, 24)))
  assert list.length(many) == 24

  // Over the limit, empty, a repeated session and a non-array are refused.
  assert_refused("insights.caught_up", body(entries))
  assert_refused("insights.caught_up", body([]))
  assert_refused(
    "insights.caught_up",
    body([caught_up_entry(session_id()), caught_up_entry(session_id())]),
  )
  assert_refused("insights.caught_up", [
    #("marks", json.String("x")),
    epoch_field(),
  ])
  assert_refused("insights.caught_up", [
    #("marks", json.Array(list.take(entries, 1))),
  ])
  list.each(wrong_text_values(), fn(value) {
    assert_refused("insights.caught_up", [
      #("marks", json.Array(list.take(entries, 1))),
      #("epoch", value),
    ])
  })
}

fn session_id_of(sessions: List(String)) -> String {
  let assert [first, ..] = sessions
  first
}

pub fn insights_caught_up_refuses_every_damaged_entry_test() {
  let entry = fn(fields) {
    assert_refused("insights.caught_up", [
      #("marks", json.Array([json.Object(fields)])),
      epoch_field(),
    ])
  }
  let good = [
    #("session", json.String(session_id())),
    #("mark_to", mark_to_json()),
    #("view", json.String(view_text())),
  ]

  // An entry that is not an object, and each member missing or mistyped.
  assert_refused("insights.caught_up", [
    #("marks", json.Array([json.Int(1)])),
    epoch_field(),
  ])
  list.each(["session", "mark_to", "view"], fn(key) {
    entry(without(good, key))
  })
  list.each(wrong_text_values(), fn(value) {
    entry(with(good, "session", value))
    entry(with(good, "view", value))
  })
  entry(with(good, "mark_to", json.String("x")))
  entry(with(good, "view", json.String("0.0.0." <> nonce())))

  // The values the table would refuse are refused at decode (section 7).
  let to = fn(seq, brief, at) {
    json.Object([#("seq", seq), #("brief", brief), #("at", at)])
  }
  list.each(
    [
      to(json.Int(-1), json.Int(1), json.Int(1)),
      to(json.Int(0), json.Int(0), json.Int(1)),
      to(json.Int(0), json.Int(-3), json.Int(1)),
      to(json.String("1"), json.Int(1), json.Int(1)),
      to(json.Int(1), json.Null, json.Int(1)),
      to(json.Int(1), json.Int(1), json.String("1")),
      to(json.Float(1.5), json.Int(1), json.Int(1)),
      json.Object([#("seq", json.Int(1)), #("brief", json.Int(1))]),
      json.Object([#("seq", json.Int(1)), #("at", json.Int(1))]),
      json.Object([#("brief", json.Int(1)), #("at", json.Int(1))]),
    ],
    fn(mark_to) { entry(with(good, "mark_to", mark_to)) },
  )

  // The smallest valid values are accepted.
  let assert Ok(_) =
    insight_decode("insights.caught_up", [
      #(
        "marks",
        json.Array([
          json.Object(with(
            good,
            "mark_to",
            to(json.Int(0), json.Int(1), json.Int(0)),
          )),
        ]),
      ),
      epoch_field(),
    ])
}

pub fn insights_switch_carries_the_recipient_only_when_on_test() {
  let base = [#("session", json.String(session_id())), epoch_field()]
  let on =
    with(with(base, "switch", json.String("on")), "recipient", recipient_json())

  let assert Ok(protocol.InsightRequest(
    9,
    protocol.InsightSwitch(_, protocol.SwitchOn(recipient), "ep-1"),
  )) = insight_decode("insights.switch", on)
  assert recipient.host == "inference.baseten.co"
  assert recipient.port == 443
  assert recipient.key_name == Some("BASETEN_API_KEY")
  assert recipient.profile == None

  // Off needs no recipient.
  assert insight_decode(
      "insights.switch",
      with(base, "switch", json.String("off")),
    )
    == Ok(protocol.InsightRequest(
      9,
      protocol.InsightSwitch(session_id(), protocol.SwitchOff, "ep-1"),
    ))

  // On without a recipient, a bad switch word and a damaged recipient.
  assert_refused("insights.switch", without(on, "recipient"))
  list.each(
    [json.String("On"), json.String("maybe"), json.Bool(True), json.Null],
    fn(word) { assert_refused("insights.switch", with(on, "switch", word)) },
  )
  assert_refused("insights.switch", without(on, "switch"))
  list.each(
    [
      json.Null,
      json.String("x"),
      json.Object([]),
      with_member(recipient_json(), "dialect", json.String("carrier-pigeon")),
      with_member(recipient_json(), "dialect", json.Int(1)),
      with_member(recipient_json(), "port", json.String("443")),
      with_member(recipient_json(), "port", json.Int(70_000)),
      with_member(
        recipient_json(),
        "host",
        json.String(string.repeat("h", 1025)),
      ),
      with_member(recipient_json(), "key_name", json.Int(1)),
      with_member(recipient_json(), "scheme", json.String("ftp")),
      without_member(recipient_json(), "scheme"),
      without_member(recipient_json(), "path"),
      without_member(recipient_json(), "key_name"),
      without_member(recipient_json(), "profile"),
    ],
    fn(recipient) {
      assert_refused("insights.switch", with(on, "recipient", recipient))
    },
  )
}

fn with_member(
  object: json.JsonValue,
  key: String,
  value: json.JsonValue,
) -> json.JsonValue {
  let assert json.Object(fields) = object
  json.Object(with(fields, key, value))
}

fn without_member(object: json.JsonValue, key: String) -> json.JsonValue {
  let assert json.Object(fields) = object
  json.Object(without(fields, key))
}

pub fn insights_delete_and_budget_need_their_words_test() {
  let base = [#("session", json.String(session_id())), epoch_field()]

  let delete = with(base, "confirm", json.String("delete_insights"))
  assert insight_decode("insights.delete", delete)
    == Ok(protocol.InsightRequest(
      9,
      protocol.InsightDelete(session_id(), "ep-1"),
    ))
  list.each(
    [
      json.String("yes"),
      json.String("DELETE_INSIGHTS"),
      json.Bool(True),
      json.Null,
    ],
    fn(word) {
      assert_refused("insights.delete", with(delete, "confirm", word))
    },
  )
  assert_refused("insights.delete", without(delete, "confirm"))
  assert_refused("insights.delete", without(delete, "session"))
  assert_refused("insights.delete", without(delete, "epoch"))

  let budget = with(base, "grant", json.String("standard"))
  assert insight_decode("insights.budget", budget)
    == Ok(protocol.InsightRequest(
      9,
      protocol.InsightBudget(session_id(), protocol.StandardGrant, "ep-1"),
    ))
  list.each(
    [json.String("generous"), json.String("Standard"), json.Int(1), json.Null],
    fn(word) { assert_refused("insights.budget", with(budget, "grant", word)) },
  )
  assert_refused("insights.budget", without(budget, "grant"))
  assert_refused("insights.budget", without(budget, "epoch"))
  assert_refused("insights.budget", with(budget, "session", json.String("x")))
}

pub fn insight_decoding_shares_the_envelope_rules_test() {
  let body = [#("sessions", strings([session_id()])), epoch_field()]

  // A different command name, and a missing or mistyped `cmd` or body.
  assert_refused("status", [])
  assert_refused("sessions.insights", body)
  let assert Error(unversioned) =
    protocol.decode_insight(
      "{\"v\":1,\"id\":9,\"cmd\":\"sessions.insight_heads\",\"body\":{}}",
    )
  assert unversioned.code == "unsupported_version"
  let assert Error(no_id) =
    protocol.decode_insight(
      "{\"v\":2,\"cmd\":\"sessions.insight_heads\",\"body\":{}}",
    )
  assert no_id.code == "bad_envelope"
  let assert Error(malformed) = protocol.decode_insight("{")
  assert malformed.code == "malformed"
  let assert Error(too_large) =
    protocol.decode_insight(string.repeat(" ", protocol.max_bytes + 1))
  assert too_large.code == "too_large"
  let assert Error(not_object) =
    protocol.decode_insight(
      "{\"v\":2,\"id\":9,\"cmd\":\"sessions.insight_heads\",\"body\":[]}",
    )
  assert not_object.code == "bad_request"

  // Duplicate members are refused by the shared parser.
  let assert Error(duplicate) =
    protocol.decode_insight(
      "{\"v\":2,\"id\":9,\"cmd\":\"sessions.insight_heads\",\"body\":{\"epoch\":\"a\",\"epoch\":\"b\"}}",
    )
  assert duplicate.code == "malformed"
}

pub fn the_socket_decoder_does_not_reach_the_insight_commands_test() {
  // `decode` is the only decoder the server calls. Until the door lands, every
  // Insights name is an unknown command to it.
  let session = json.String(session_id())
  list.each(
    [
      #("sessions.insight_heads", [#("sessions", strings([session_id()]))]),
      #("sessions.insight_cards", [#("sessions", strings([session_id()]))]),
      #("insights.source", [#("session", session), #("id", json.String("f1"))]),
      #("insights.mark", [
        #("session", session),
        #("card", json.String("f1")),
        #("mark", json.String("clear")),
        #("view", json.String(view_text())),
      ]),
      #("insights.caught_up", [
        #("marks", json.Array([caught_up_entry(session_id())])),
      ]),
      #("insights.switch", [
        #("session", session),
        #("switch", json.String("off")),
      ]),
      #("insights.delete", [
        #("session", session),
        #("confirm", json.String("delete_insights")),
      ]),
      #("insights.budget", [
        #("session", session),
        #("grant", json.String("standard")),
      ]),
    ],
    fn(case_) {
      let fields = [epoch_field(), ..case_.1]
      let assert Ok(_) = insight_decode(case_.0, fields)
        as { case_.0 <> " should decode with decode_insight" }
      let assert Error(fault) = protocol.decode(envelope(9, case_.0, fields))
      assert fault.code == "bad_request"
    },
  )
}

pub fn saved_attention_takes_the_batch_of_sessions_attention_test() {
  let one = json.Array([json.String(session_id())])
  assert protocol.decode(
      envelope(5, "sessions.saved_attention", [
        #("sessions", one),
        #("epoch", json.String("ep-1")),
      ]),
    )
    == Ok(protocol.Request(5, protocol.SavedAttention([session_id()], "ep-1")))

  // The bound is `sessions.attention`'s: none, a repeat and more than the
  // limit are all refused.
  let many =
    list.repeat(Nil, protocol.activity_limit + 1)
    |> list.index_map(fn(_, seed) {
      let #(id, _) =
        ids.mint_session(ids.generator(clock.fixed(at: 1), seed: seed))
      json.String(ids.session_id_to_string(id))
    })
  list.each(
    [
      json.Array([]),
      json.Array([json.String(session_id()), json.String(session_id())]),
      json.Array(many),
    ],
    fn(sessions) {
      let assert Error(fault) =
        protocol.decode(
          envelope(5, "sessions.saved_attention", [
            #("sessions", sessions),
            #("epoch", json.String("ep-1")),
          ]),
        )
      assert fault.code == "bad_request"
    },
  )
}
