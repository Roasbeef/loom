# Loom client protocol, version 2

This document defines the WebSocket protocol a Loom client speaks to a
Loom daemon. It is complete enough to write a new frontend against
without reading the server sources.

The key words MUST, MUST NOT, SHOULD, SHOULD NOT and MAY are to be
interpreted as described in RFC 2119. A MUST on the client side is an
obligation; a MUST on the server side is a guarantee a client may rely
on.

Every claim below cites the source that fixes it, in the repository's
`path.gleam:line` form. Where an existing Loom document disagrees with
the source, this document follows the source and records the
disagreement in section 11.

---

## 1. Scope and conventions

### 1.1 Transport

The transport is WebSocket over HTTP. Every frame is a text frame
carrying exactly one JSON object. Binary frames are not part of the
protocol: a server that receives one closes the connection.
Source: (`client/daemon/session_socket.gleam:176-182`).

Per-message compression is disabled on both endpoints.
Source: (`client/daemon/server.gleam:273`).

### 1.2 Envelopes

A client sends command envelopes. A server sends event envelopes.

Command envelope:

```json
{"v": 2, "id": 7, "cmd": "catch_up", "body": {"from_seq": 42}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `v` | integer | required | Protocol version. MUST be `2`. |
| `id` | integer | required | Client-assigned correlation id. MUST be greater than zero and unique among the commands in flight on this connection. |
| `cmd` | string | required | Command name. |
| `body` | object | required in practice | Command body. An absent `body` decodes as `{}` on the session endpoint and is a refusal on the control endpoint. |

Source: (`client/protocol.gleam:708-737`) and
(`client/daemon/protocol.gleam:124-160`).

Event envelope:

```json
{"v": 2, "reply_to": 7, "event": "snapshot", "seq": 12, "body": {"mode": "resume", "next_seq": 57}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `v` | integer | required | Always `2`. |
| `reply_to` | integer | optional | The `id` of the command this frame answers. Absent on a frame the server sent on its own initiative. |
| `event` | string | required | Event name. |
| `seq` | integer | optional | Storage sequence of the durable write this event reports. Present only on durable-stream events. |
| `body` | object | required | Event body. |

Source: (`client/protocol.gleam:941-950`).

Field order in an encoded envelope is `v`, `reply_to`, `event`, `seq`,
`body`. A client MUST NOT depend on that order; JSON object key order
carries no meaning here.

### 1.3 Correlation

Every command a client sends receives exactly one reply on the same
connection: an event carrying `reply_to` equal to that command's `id`,
or an `error` event carrying that `reply_to`. A client MUST match
replies by `id` and MUST NOT infer a reply from the event name alone.

A frame with no `reply_to` answers no command. Such frames are described
in section 6. A client MUST accept an uncorrelated frame in any phase
of the connection and MUST NOT treat it as the answer to an outstanding
request. Source: (`client/protocol.gleam:498-508`).

The reference terminal enforces the rule directly: a frame whose
`reply_to` names anything other than the outstanding request is a
protocol failure that closes the socket, while an absent `reply_to`
routes to the pushed path. Source: (`session_view/session_wire.gleam:188-192`).

### 1.4 Sequence numbers

`seq` is the storage sequence of the write that produced the event. All
writes in one session share a single increasing sequence space, so
sequence numbers are sparse from any one event stream's point of view. A
numeric gap does not by itself mean an event was lost.
Source: (`client/gateway.gleam:129-134`).

`snapshot`, `snapshot_begin`, `snapshot_chunk`, `snapshot_end`,
`stream_delta`, `tool_output`, `block_summary`, `goal_changed`, `proposals_changed`,
`evolution_changed`, `mutation_outcome`, `presence` and `error` carry no `seq`.

### 1.5 Forward compatibility

Within version 2:

- A receiver MUST ignore unknown fields inside a body it otherwise
  understands.
- A client MUST ignore an event whose name it does not know rather than
  closing the connection. Source: (`client/protocol.gleam:1361`).
- A server answers an unknown command name with an `error` event whose
  code is `unsupported`.
  Source: (`client/gateway.gleam:2880-2888`).

A server MUST NOT remove a field or change the meaning of one within
version 2.

Both sides keep an unrecognised name as data rather than failing on it.
A command name this server does not know decodes to `UnknownCommand`,
which carries the raw body so the refusal can name it
(`client/protocol.gleam:208`). An event name a client does not know
decodes to `UnknownEvent` with its body kept
(`client/protocol.gleam:488`).

### 1.6 Nested durable values

Some bodies embed values that already have a durable JSON form inside
the harness: conversation entries, agent messages and usage rows. Those
are carried verbatim in the durable codec's own vocabulary, which uses
camelCase field names. Every field the protocol itself defines uses
snake_case. Source: (`client/protocol.gleam:12-18`).

Two details of the wire form differ from the harness's internal
rendering, and the wire form is normative:

- An assistant `toolCall` content block nests the call under a
  `toolCall` key, where the internal codec inlines its fields.
  Source: (`client/protocol.gleam:2051-2064`).
- A `thinking` content block always carries `redacted`, where the
  internal codec omits the default `false`.
  Source: (`client/protocol.gleam:2066-2073`).

Floats are printed positionally for decimal exponents between -7 and 21
(`0.00027`), and in scientific notation outside that range.
Source: (`client/protocol.gleam:2128-2148`).

---

## 2. Connecting

### 2.1 Endpoints

One listener serves three endpoints.

| Path | Purpose |
|---|---|
| `/v2/control` | Daemon metadata, membership and lifecycle. |
| `/v2/sessions/<session-id>/ws` | One resident session's conversation. |
| `PUT /v2/projects/<id>/files?name=<name>` | Saves the body as one of a project's shared files (§3.32). |
| `GET /v2/projects/<id>/files/<version>` | The contents of one version of a shared file (§3.32). |
| `/v2/claim` | Redeems a claim token once, for a credential the client drew (§2.7). |

A daemon started with `loomd --ui` also serves the web view's routes under
`/ui/`: the ticket exchange, the page, the page's Lustre WebSocket and a
fixed list of assets. A browser is admitted to them by a ticket from
`ui.link` (section 3.22), a cookie, a page key and a nonce, never by a
bearer header, and they carry Lustre's own messages rather than `v: 2`
envelopes. [protocol-change/051](../protocol-change/051-web-view-route.md)
specifies them and [the web view](architecture/web-view.md) describes them.
An exchange link that a browser opens from outside any page with
`Sec-Fetch-Site: none`, or from the view itself, redeems at once; one opened
from another app or page (a phone's camera reading a QR code, a chat app) is
answered with a confirmation whose one button posts the ticket back to the
same path, and only that same-origin post redeems it (051, the addendum on
links from another app).
Without `--ui`, every `/ui/` path returns HTTP 404.

Any other path returns HTTP 404.
Source: `handle` (`client/daemon/server.gleam:658-187`).

`<session-id>` MUST be the canonical session identifier the control
endpoint reported. A path segment that is not a canonical session id is
refused with HTTP 409. Source: (`client/daemon/server.gleam:190-192`).

### 2.2 The upgrade request

The upgrade request MUST carry an `Authorization` header of the form
`Bearer <token>`. The header MUST be at most 4096 bytes and the token
part MUST be non-empty. The server hashes the token with SHA-256 and
matches the lowercase hexadecimal digest against its durable credential
catalogue; the plaintext token is never stored.
Source: (`client/daemon/server.gleam:152-171`).

An upgrade with no header, a header that is not a bearer, a token that
authenticates nothing, or a daemon that has stopped accepting
attachments, returns HTTP 401 with the body `unauthorized or
unavailable`. The response does not distinguish those cases.
Source: (`client/daemon/server.gleam:129-150`).

Session upgrades have three further outcomes:

| Status | Body | Cause |
|---|---|---|
| 409 | `session unavailable` | The session id is not canonical, the credential has no membership in it, or the session is not currently resident. |
| 503 | `connection capacity unavailable` | The daemon holds no free connection reservation. |
| 101 | (upgrade) | Admitted. |

Source: (`client/daemon/server.gleam:207-238`).

A session route resolves an already resident session only. It never
opens a saved one; opening is the separate `sessions.open` control
command. Source: (`client/daemon/server.gleam:242-250`).

### 2.3 Obtaining a bearer

There are two kinds of credential.

**The owner token.** The daemon mints one 256-bit token on first start
and writes it, as 64 lowercase hexadecimal characters with no trailing
newline, to `owner.token` inside its private state directory. The
directory defaults to `$HOME/.loom` and is overridden by the daemon's
`--state-dir` flag; the file's path is therefore `$HOME/.loom/owner.token`
by default. Source: (`client/daemon/root.gleam:859-876`) and
(`client/daemon/main.gleam:191-197`).

A client discovering a running daemon reads the same file, rejecting
anything that is not exactly 64 hexadecimal characters after trimming.
Source: (`tui/daemon/bootstrap.gleam:241-260`).

The daemon prints the endpoint and the token file path on startup.
Source: (`client/daemon/main.gleam:465-477`).

**Per-principal credentials.** A member's client draws its own bearer;
the daemon never sends one (protocol-change/053). The owner invites a
member with `sessions.invite`, which creates the member identity and one
session membership in a single durable transaction, and either issues a
single-use **claim token** or enrolls a credential digest the member
already sent the owner. `credentials.rotate` does the same for an
existing member. Section 3 gives both bodies.

A claim token is `loomclaim_` followed by 64 lowercase hexadecimal
characters. It authenticates nothing: the member's client draws 32 random
bytes, hex-encodes them as its bearer, stores them, and presents the claim
on `/v2/claim` with only the bearer's SHA-256 digest (§2.7). From then on
the member authenticates with that bearer like any other. A claim lives 24
hours unless the owner chose a lifetime, and is spent once bound.
Source: (`client/daemon/server.gleam:1447`) and
(`client/daemon/server.gleam:701`).

No reply on the control endpoint carries a bearer. A client MUST NOT log
a bearer or a claim token, place either in a URL, or send either anywhere
but the `Authorization` header of an upgrade request. A client MUST refuse
a claim-shaped value where a bearer belongs; `loom --token` and
`--token-file` do.

### 2.4 Transport security

The daemon binds loopback only. Its `--bind` flag and the `[daemon] bind`
key in its startup configuration share one parser, which accepts
`127.0.0.1:port` or `[::1]:port` and refuses anything else, so there is no
cleartext listener on a routable address to protect. The flag outranks the
key, and the key outranks the default `127.0.0.1:0`.
Source: (`client/daemon/listen_address.gleam:61-84`).

The daemon terminates no TLS of its own. A client reaching a daemon from
another host MUST do so through a trusted TLS endpoint or an
authenticated tunnel, and MUST NOT send a bearer over unprotected TCP.

The web view's `/ui` routes admit a request whose `Host` is a loopback name,
or names one of the `https` origins listed in `[daemon] ui_origins`, which a
TLS-terminating proxy on the daemon's own host serves
([protocol-change/052](../protocol-change/052-web-view-remote-origin.md), as
built in its addendum). Any other `Host` is refused with HTTP 403. The daemon
reads no `X-Forwarded-*` or `Forwarded` header. A request admitted under a
listed origin gets `__Secure-` cookies with `Secure`, and its socket upgrade
must carry that origin, exactly, in `Origin`.

### 2.5 Roles

Authentication resolves a principal; authorization resolves that
principal's authority over the target session. Three authorities exist.

| Authority | Origin | Session commands allowed |
|---|---|---|
| `owner` | The owner token. | All, subject to original-author checks on queued input. |
| `operator` | A membership with role `operator`. | All except `worktree_diff`, subject to original-author checks on queued input. |
| `observer` | A membership with role `observer`. | Read-only commands that do not require owner or mutable-principal authority. |

Source: (`client/gateway.gleam:1917-1923`).

The read-only set is `subscribe`, `catch_up`, `snapshot_next`,
`history`, `history_lineage`, `escalations_get`, `escalations_decided`, `models`, `skills`, `notes`, `live_jobs`, `queued_input`,
`worktree_diff`, `context`, `child_history` and `schedules`. Every other
command from an observer is refused with the code `forbidden` before any
durable write or effect dispatch.
Source: (`client/gateway.gleam:1982-2006`) and
(`client/gateway.gleam:2859-2871`).

Read classification does not grant access to every observation. `worktree_diff`
requires owner authority; `queued_input` requires the currently mutable original
submitting principal. Sections 4.9.17 and 4.9.18 define those narrower checks.

On the control endpoint, owner authority is required for
`sessions.create`, `sessions.default`, `sessions.set_default`,
`sessions.stop`, `sessions.invite`, `credentials.rotate` and
`daemon.shutdown`; a member principal receives `forbidden`.
Source: (`client/daemon/server.gleam:495-500`).

### 2.6 Revocation while attached

Authority is resolved fresh on every frame rather than cached at
attachment. The server re-resolves it when it admits a command and again
immediately before it writes the answer, and closes the attachment if
the answer changed. A command already admitted may finish; its reply
does not reach a peer that has lost the right to it, and no further
command from that socket is admitted.
Source: (`client/gateway.gleam:63-74`) and
(`client/gateway.gleam:1766-1775`).

Three refusals close an attached socket:

| Refusal | Meaning |
|---|---|
| `stale epoch` | The attachment names a previous daemon lifetime. |
| `stale incarnation` | The session's resident instance is no longer the admitted one. |
| `unauthorized` | The credential is revoked, or is no longer a member of this session. |

Source: (`client/daemon/session_socket.gleam:359-366`) and
(`client/daemon/manager.gleam:423-435`).

A client MUST treat a closed socket as an unknown outcome for any
command whose reply it did not receive, and MUST NOT resend that
command. Section 6.5 states the rule in full.

### 2.7 Redeeming a claim: `/v2/claim`

`/v2/claim` redeems one claim token for one credential digest
(protocol-change/053). The route is authenticated by the claim, not by a
credential, and carries one command.

The upgrade request MUST carry `Authorization: Bearer loomclaim_<64
lowercase hex>`. The server hashes the whole token and answers:

| Status | Cause |
|---|---|
| 401 | The header does not have exactly that form, or no claim with that digest exists, or the claim was voided by `credentials.rotate` or `credentials.revoke`. A bearer presented here is 401. |
| 409 | Another upgrade for the same claim is open. At most one is admitted per claim at a time. |
| 503 | The daemon is not admitting connections. |
| 101 | Admitted. |

The existence check only filters: an expired or already claimed claim is
admitted and then refused by the command, with its reason. Source:
(`client/daemon/server.gleam:701`) and
(`client/daemon/root.gleam:1072`).

The server first sends `{"v":2,"event":"hello","body":{"protocol":2}}`.
The client then sends exactly one command. An inbound message larger
than 1024 bytes is refused, and the server closes a socket that has sent
no command 2 seconds after the upgrade.

```json
{"v":2,"id":1,"cmd":"credentials.claim","body":{"credential_digest":"<64 lowercase hex>"}}
```

`credential_digest` is the SHA-256 digest, in lowercase hexadecimal, of
the bearer the client drew. The client stores the bearer before it sends
the digest. The server binds the digest to the claim in one serialized
transaction, answers, and closes the socket:

```json
{"v":2,"reply_to":1,"event":"credentials.claim","body":{"principal_id":"reviewer-1","name":"Reviewer","fingerprint":"9c1e0f2ab3d4e5f6","sessions":[{"session_id":"0198c0de-0000-7000-8000-000000000001","role":"operator"}]}}
```

| Field | Type | Meaning |
|---|---|---|
| `principal_id` | string | The member the claim names. |
| `name` | string | The member's display name. |
| `fingerprint` | string | The first 16 hexadecimal characters of the bound credential digest. Not secret. The owner and the member compare it out of band. |
| `sessions` | array | At most 16 memberships, `{session_id, role}`, in session-id order. `sessions.list` returns the full set. |

A claim binds once. Presenting it again with the same digest, while that
credential is still active, returns the same body; this is how a client
recovers a lost reply. Refusals, as `error` events:

| Code | Cause |
|---|---|
| `not_found` | No such claim, a voided one, or a claimed one whose credential is no longer active. |
| `expired` | The claim was still open when its expiry passed. |
| `conflict` | The claim is bound to another digest; the digest is already a credential in any state; or the digest is the SHA-256 of the claim token itself. |
| `bad_request` | Any message that is not one well-formed `credentials.claim`. |
| `unavailable` | The daemon could not answer. The claim may or may not be bound; presenting the same claim and digest again answers which. |

A claim token authenticates nothing on `/v2/control` or a session route;
presented there as a bearer it is 401. Source:
(`storage/access.gleam:482`) and (`client/daemon/protocol.gleam:522`).

---

## 3. The control endpoint

### 3.1 The `hello` event

Immediately after admission the server sends one `hello` event with no
`reply_to`. A client MUST read it before issuing any command, because it
carries the daemon epoch that most control commands must echo.

```json
{"v":2,"event":"hello","body":{"protocol":2,"epoch":"ep-7f3a","principal":"owner-1a2b","build_version":"0.2.0","build_commit":"b4eeb50c","limits":{"control_bytes":65536,"observer_bytes":65536,"operator_bytes":33554432,"connections":64,"reserved_message_bytes":536870912}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `protocol` | integer | required | Always `2`. |
| `epoch` | string | required | This daemon lifetime's identity. |
| `principal` | string | required | The authenticated principal's id. |
| `build_version` | string | required | The daemon's build version. A client compares it with its own and reports a mismatch. |
| `build_commit` | string | required | The commit the daemon was built from. |
| `limits.control_bytes` | integer | required | Maximum control message size, in bytes. |
| `limits.observer_bytes` | integer | required | Maximum session message size for an observer. |
| `limits.operator_bytes` | integer | required | Maximum session message size for an operator or owner. |
| `limits.connections` | integer | required | Maximum simultaneous reservations and admitted sockets. |
| `limits.reserved_message_bytes` | integer | required | Aggregate admission budget across all connections. |
| `ui.path` | string | optional | Present only when the daemon was started with `--ui`: the web view's route prefix, `"/ui"`. A client that does not know the field ignores it. |
| `ui.origins` | array of strings | optional | Present only when the daemon serves the view and `[daemon] ui_origins` lists at least one origin: each listed `https` origin as a browser writes it, the host lowercased and port 443 left out ([protocol-change/052](../protocol-change/052-web-view-remote-origin.md)). `loom ui --origin` and `--device` build their link on one of them. A client that does not know the field ignores it. |

Source: (`client/daemon/server.gleam:577-617`); the `ui` field is
`hello_view` (`client/daemon/server.gleam:3246`).

The epoch changes when the daemon restarts. A client MUST discard
ephemeral state and re-select a session on reconnecting to a different
epoch.

### 3.2 Envelope rules on this endpoint

A control message MUST be at most 65536 bytes, in both directions. The
size check precedes parsing. Source:
(`client/daemon/protocol.gleam:21`) and
(`client/daemon/protocol.gleam:366-372`).

The JSON parser refuses duplicate keys and excessive nesting, so field
lookup has one interpretation. Source:
(`client/daemon/protocol.gleam:113-117`).

`body` is required on this endpoint; an absent one is
`bad_request`.
Source: (`client/daemon/protocol.gleam:157-166`).

Every text field is bounded. The bound is stated per command below, and
an empty string never satisfies a required text field.
Source: (`client/daemon/protocol.gleam:288-303`).

A successful reply's `event` name is the command name. A failure is an
`error` event carrying `{"code": ..., "message": ...}` with the same
`reply_to`.
Source: (`client/daemon/server.gleam:426-458`).

Dispatcher refusals carry `request refused`, except an authorized exact
`operations.get` startup failure (protocol 055), the refusals that
`sessions.move` and its abandon decide themselves, which carry their cause
(section 3.27), and the `moving` and `busy` refusals of `sessions.archive`,
`sessions.restore` and `sessions.delete`, which carry words. The
`operations.get` `start_failed` code
remains machine-readable and its message preserves one line of at most 2048
UTF-8 bytes, including the configuration path and available parser context.
The recorded failure precedes live `stopping` status while cleanup retains
the slot. Diagnostic reads release no capacity or replacement fence; the
next admitted operation clears the old failure memo.
Credential, membership and epoch checks precede that read; other failures
never quote the request or a private path.
Source: (`client/daemon/server.gleam:1039`).

The two redirect refusals, `not_owner` and `owner_unreachable`, carry a fixed
sentence in `message` and also the members section 3.5 names (`orchestrator` and
`address`, or `orchestrators`). `moving`, which says a session is on its way to
another orchestrator, carries `orchestrator` and `op` (section 3.27). A client
ignores a member it does not know.

### 3.3 `status`

Reads daemon readiness and capacity. Body is `{}`. Requires no epoch and
no particular authority.

```json
{"v":2,"id":1,"cmd":"status","body":{}}
```

Reply:

```json
{"v":2,"reply_to":1,"event":"status","body":{"ready":true,"epoch":"ep-7f3a","capacity":8,"occupied":1,"opening":0,"resident":1,"stopping":0,"blocked":0,"domain_capacity":8,"domain_occupied":1,"domain_blocked":0}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `ready` | boolean | required | Whether the daemon is accepting new work. |
| `epoch` | string | required | This daemon lifetime. |
| `capacity` | integer | required | Maximum simultaneous resident sessions. |
| `occupied` | integer | required | Session slots held. |
| `opening` | integer | required | Sessions currently opening. |
| `resident` | integer | required | Sessions currently resident. |
| `stopping` | integer | required | Sessions currently draining. |
| `blocked` | integer | required | Sessions whose recovery is blocked. |
| `domain_capacity` | integer | required | Maximum simultaneous retained domains. |
| `domain_occupied` | integer | required | Domain slots held, including a retired domain whose sessions have not yet retired. |
| `domain_blocked` | integer | required | Domain slots with a reported failure or lost cleanup proof. |

Source: (`client/daemon/server.gleam:603-623`).

Errors: `unavailable`, `not_initialized`, `capacity`, `not_found`,
`conflict`, `bad_request` (all through the shared mapping in
`client/daemon/server.gleam:862-874`).

### 3.4 `sessions.list`

Lists the sessions this credential may see, in one bounded page.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `after` | string | required | Continuation cursor. The empty string starts a listing; otherwise a canonical session id. |
| `revision` | integer | optional | Catalogue revision the client is paging over. A mismatch is refused. |

Source: (`client/daemon/protocol.gleam:214-218`) and
(`client/daemon/protocol.gleam:316-332`).

```json
{"v":2,"id":2,"cmd":"sessions.list","body":{"after":""}}
```

Reply:

```json
{"v":2,"reply_to":2,"event":"sessions.list","body":{"revision":19,"sessions":[{"session_id":"0198c0de-0000-7000-8000-000000000001","workspace":"/src/loom","name":"retry work","created_at":1756000000000,"status":{"state":"resident","incarnation":"ep-7f3a:op-4"}}],"after":"0198c0de-0000-7000-8000-000000000001"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `revision` | integer | required | The catalogue revision this page was read at. |
| `sessions` | array | required | Session records, in cursor order. |
| `after` | string or null | required | The last record's id, to pass as the next `after`; `null` when the page is empty. |

Source: (`client/daemon/server.gleam:800-810`).

Each session record:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session identity. |
| `workspace` | string | required | Server-canonicalized workspace directory, or, when `executor` is present, the name of a workspace registered on that executor. |
| `name` | string | required | Display name chosen at creation. |
| `created_at` | integer | required | Creation time in milliseconds. |
| `status` | object | required | Lifecycle status, described below. |
| `subtitle` | string | optional | The first line of the first prompt a person sent the session, at most 60 characters, derived once by the daemon and never changed ([protocol-change/067](../protocol-change/067-session-subtitle.md)). Omitted when the session has none. A client that does not know the member ignores it; a client that does treats a value that is not a nonblank string of at most 60 characters as absent. |
| `standing` | object | optional | Present on a session that a project runs (protocol-change/106): `{"kind":"router","project"}` for the project's router, `{"kind":"worker","project","ticket"}` for a ticket's worker. Omitted for every other session, so an ordinary record is unchanged. `sessions.list` returns every session; a client that offers a list of conversations to pick from leaves the sessions that carry it out, and reaches a worker from its ticket's `session`. The terminal's picker and `loom sessions list` do, and so do the web home's lists, its sidebar and its remembered folders. The web home's inbox is the exception: it reads them, and lists one as a thread only while it waits on an approval or its feed holds an ask or a stuck strand. A client that does not know the member ignores it. |
| `project` | string | optional | The id of the project the owner put this session in (protocol-change/138). Such a session is an ordinary conversation, so it carries no `standing` and a client lists it like any other. |
| `executor` | string | optional | The executor the session's `workspace` is registered on ([protocol-change/078](../protocol-change/078-distributed-runtime.md)). Present only for a session created with an `executor`, so the record of a local session is unchanged. When it is present `workspace` is a name and not a path on the daemon's host. A client that does not know the member ignores it. |
| `pool` | string | optional | The executor pool the session was created in ([protocol-change/078](../protocol-change/078-distributed-runtime.md), the addendum on pools). Present only for a session created with a `pool`. Such a session has no `executor` member until its first open chooses one, and carries both afterwards. A client that does not know the member ignores it. |
| `moving` | object | optional | While a move to another orchestrator is in flight: `op` and `to`, as section 3.5 gives them. The session is stopped and still reads `saved`, and it cannot be opened here. |
| `moved` | object | optional | After the move finished: `to`, the orchestrator that owns the session now. The record is this daemon's tombstone, and a client does not list it as a session it can open ([protocol-change/085](../protocol-change/085-distributed-admin-surface.md)). |

Source: (`client/daemon/server.gleam:829-837`).

A status object is discriminated by `state`:

| `state` | Extra fields | Meaning |
|---|---|---|
| `reserved` | `failure` (optional) | A creation reserved this identity and never reconciled it. No database stands behind the row, `sessions.open` refuses it with `not_initialized`, and only a `sessions.create` retry under its original request key can finish it. When the start failed, `failure` is an object `{"reason": string, "at": integer}`: the one cleaned line (at most 512 bytes) the daemon kept for it, which survives a restart, and when it failed in Unix milliseconds ([protocol-change/093](../protocol-change/093-failed-session-start.md)). A retry, a confirmed file or a delete ends it. The member is omitted for a reservation with no kept failure. A client that does not know it draws `reserved`; a client that does treats a `failure` it cannot decode (no `reason`, a multi-line or oversized one, a negative `at`) as absent. |
| `saved` | none | Not resident. |
| `opening` | `operation` | An open is in progress under that operation id. |
| `resident` | `incarnation` | Resident under that runtime incarnation. |
| `stopping` | `operation` | Draining under that operation id. |
| `recovery_blocked` | none | Retained after a failure; not openable. |

Source: (`client/daemon/server.gleam:4780-4821`).

A page stops on an authorized record boundary once its encoded size
would exceed 60000 bytes. The next request resumes after the last
emitted id. A single record too large for that budget is refused with
`metadata_too_large`. Source: (`client/daemon/server.gleam:6902`).

Errors: `revision_changed` when `revision` was supplied and differs from
the catalogue's current one; `metadata_too_large`; `unavailable`.
Source: (`client/daemon/server.gleam:624-632`) and
(`client/daemon/server.gleam:792-798`).

### 3.5 `sessions.get`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id, at most 64 bytes. |

Source: (`client/daemon/protocol.gleam:219`) and
(`client/daemon/protocol.gleam:305-314`).

```json
{"v":2,"id":3,"cmd":"sessions.get","body":{"session_id":"0198c0de-0000-7000-8000-000000000001"}}
```

The reply body is a session record. For the owner it carries one extra
field, `domain_scope`, whose value is `workspace_private` or
`session_only`; a member principal receives the plain record.
Source: (`client/daemon/server.gleam:759-790`).

Errors: `forbidden` when the credential has no membership,
`not_found`, `unavailable`, and for the owner principal `not_owner` and
`owner_unreachable`.

A session whose move to another orchestrator is in flight or finished carries
one more member (protocol-change/078, phase 5). Neither member is present for a
session that is not moving and has not moved, so its record is what it was
before moves existed. `sessions.list` (section 3.4) carries the same two members
on its records, worded alike, so a client draws a move from a listing without a
`sessions.get` for each row.

| Member | Type | Presence | Meaning |
|---|---|---|---|
| `moving` | object | while a move is in flight | `op`, the move's identity, and `to`, the name of the destination in this daemon's `[orchestrators.<name>]` table. The session is stopped and cannot be opened here. |
| `moved` | object | after the move finished | `to`, the name of the orchestrator that owns the session now. The record is the tombstone this daemon keeps; the conversation is on the other orchestrator. |

On a daemon whose configuration has `[orchestrators.<name>]` tables (a deployment
with more than one orchestrator, protocol-change/078), an owner who names a
session this daemon's catalogue does not hold is answered by what the other
orchestrators say. `not_owner` means one of them holds it. The error body carries,
beside `code` and `message`, `orchestrator` (the name of the owner in this
daemon's `[orchestrators.<name>]` table) and, when the operator configured one,
`address`, the control address to give `loom --addr`. `owner_unreachable` means no
orchestrator said it holds the session and some could not be asked. Its error
body carries `orchestrators`, an array of the names that did not answer. A session
every orchestrator answered it does not hold is `not_found`, and a member
principal is always answered `not_found` for a session this daemon does not
hold. A client treats `not_owner` as a statement of where the session is: this
daemon does not forward the client, and the client needs a credential for the
owner to use it. `owner_unreachable` can be retried.

On a daemon that is a member of a session directory (a `[directory]` table,
[protocol-change/083](../protocol-change/083-khepri-session-ownership.md)), the
answer comes from the daemon's own copy of the owner records and no other
orchestrator is asked. `not_owner` carries the same members, for a session on
an executor or a pool and for a local session alike: every session on a member
has a record. A local session's record is written a few seconds after it is
created, without waiting for it, so a local session that new, or one created
while the directory had no majority, is `not_found` elsewhere until the record
lands. `owner_unreachable` is never sent: a session with no record is
`not_found`. A deleted local session's record may be left behind, naming its
former owner, which answers `not_found`. When the daemon's copy cannot be read
at all, because its store is not running, the answer is `no_quorum`, whose
`message` carries the store's reason.

### 3.6 `sessions.default` and `sessions.set_default`

Both are owner-only and neither opens a session.

`sessions.default` body:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `workspace` | string | required | Workspace path, at most 4096 bytes. |

`sessions.set_default` body:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `workspace` | string | required | Workspace path, at most 4096 bytes. |
| `session_id` | string | required | Canonical session id to make default. |

Source: (`client/daemon/protocol.gleam:220-226`).

```json
{"v":2,"id":4,"cmd":"sessions.set_default","body":{"workspace":"/src/loom","session_id":"0198c0de-0000-7000-8000-000000000001"}}
```

The reply body of each is a session record.
Source: (`client/daemon/server.gleam:642-653`).

Errors: `forbidden`, `not_found`, `unavailable`.

### 3.7 `sessions.create`

Owner-only. Reserves a durable identity and initializes the session.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `request_key` | string | required | Idempotency key, at most 256 bytes. Retrying with the same key recovers the original identity. |
| `workspace` | string | required | Workspace directory, at most 4096 bytes. Canonicalized by the server. With an `executor` it is instead the name of a workspace registered on that executor: one to 128 bytes with no `/` and no NUL, kept exactly as sent and never canonicalized, statted or created on the daemon's host. |
| `name` | string | required | Display name, at most 256 bytes. Never becomes a filename. |
| `configuration` | string | required | Configuration file path, at most 4096 bytes. Canonicalized by the server. |
| `domain_scope` | string | optional | `workspace_private` (the default) or `session_only`. With an `executor` the default is `session_only` and `workspace_private` is refused as malformed, because the workspace aggregate is keyed by a path on the daemon's host. |
| `executor` | string | optional | The executor the workspace is registered on: an `[executors.<name>]` key of the daemon's configuration, in the grammar of a profile name. Absent means `workspace` is a path on the daemon's host and the command is exactly what it was. A present value that is not an executor name, including the empty string, is refused as malformed. The daemon stores the name with the session. See [protocol-change/078](../protocol-change/078-distributed-runtime.md). |
| `pool` | string | optional | A pool of executors the workspace may be registered on: a `[pools.<name>]` key of the daemon's configuration, in the same grammar. Exclusive with `executor`: a request with both, or with a present value that is not a pool name, is refused as malformed. With a `pool` the workspace is a registered name, the domain scope defaults to `session_only`, and the daemon picks the executor when the session first opens. See the addendum on pools in [protocol-change/078](../protocol-change/078-distributed-runtime.md). |
| `profile` | string | optional | A model profile of the session's configuration (`[profiles.<name>.roles]`): a lowercase letter, then lowercase letters, numbers, `_` or `-`, at most 32 characters. Absent means the configuration's default roles. A present value that is not a profile name, including the empty string, is refused as malformed. The server stores the name with the session and resolves it again at every open. See [protocol-change/076](../protocol-change/076-config-profiles.md). |
| `model` | string | optional | A `[models.<key>]` key of the session's configuration to pin the `main` role to, 1 to 64 bytes. Absent means the chain the profile or configuration gives. A present value that is not a key of that length, including the empty string and a non-string, is refused as malformed. The server stores the key with the session and resolves it again at every open, after the profile. See [protocol-change/080](../protocol-change/080-session-model-choice.md). |
| `worktree` | object | optional | Create the session in its own Git worktree of `workspace`, on a branch `loom/<session id>`. The object holds one optional member, `base`, the commit-ish the branch starts from (default `HEAD`; not empty, at most 255 bytes, not starting with `-`, no space or control character). `{}` asks for a worktree from `HEAD`. Only a path on the daemon's host has one: with `executor` or `pool` the request is malformed. The folder must be the top of a primary checkout, a directory with a `.git` directory, or the daemon refuses `not_a_repository`. A retry under the same `request_key` must repeat it. The reply, `sessions.get` and each `sessions.list` record then carry `"worktree":{"base","branch"}`, and `workspace` stays the folder. See [protocol-change/133](../protocol-change/133-session-worktree.md). |
| `project` | string | optional | The project the session joins before it first opens, so that its first prompt carries the project's instructions ([protocol-change/138](../protocol-change/138-first-class-projects.md)). An unknown or archived project is `bad_request`, and no session is made. The reply then carries `project`, as the session's `sessions.list` record does. |
| `agency` | object | optional | Per-session subagent limits (`fan_out` integer in `1..10000`, `session_strands` integer in `1..10000` with `fan_out <= session_strands`, `depth_cap` integer in `1..256` or `"unlimited"`). Omitted keys inherit the daemon/Agency defaults (`100`, `256`, `1`). Unknown keys or out-of-range values are refused as `bad_request`. See [protocol-change/113](../protocol-change/113-session-agency-limits.md). |

Source: (`client/daemon/protocol.gleam:227-234`) and
(`client/daemon/protocol.gleam:256-263`).

```json
{"v":2,"id":5,"cmd":"sessions.create","body":{"request_key":"tui-9c1","workspace":"/src/loom","name":"retry work","configuration":"/src/loom/loom.toml","domain_scope":"session_only"}}
```

The reply body is a session record.
Source: (`client/daemon/server.gleam:654-674`).

Errors: `forbidden`; `invalid_workspace` and `invalid_configuration`
when a path cannot be canonicalized; `unknown_profile` when the
configuration the session will load does not define `profile`, which is
a refusal whose `message` names the profiles that do exist
(`unknown profile "x"; the configuration defines: a, b`);
`unknown_model` when it does not define `model`, with a `message` that names
the keys that exist (`unknown model "x"; the configuration defines: a, b`), and
the profile is judged first when both are wrong;
`unusable_configuration` when a profile or a model is named and that configuration
cannot be read or parsed, whose `message` is the daemon's startup wording
(for an unknown top-level key, ``unknown key `x` in the top level (allowed: ...)``);
`not_a_repository` when `worktree` is asked of a folder that is not the top
of a primary checkout (before anything is reserved);
`executor_unknown` when `executor` names no `[executors.<name>]` of the
daemon's configuration, and `pool_unknown` when `pool` names no
`[pools.<name>]`, each before anything is reserved; `conflict` when
the key was reused with different metadata, a different `profile`,
`model`, `executor`, `pool`, `agency` or `worktree` included; `unavailable`.
Source: (`client/daemon/server.gleam:657-664`).

On a session directory member, a session with an `executor` or a `pool` is
created only once its owner record is written. When the record cannot be
written for want of a majority of the directory's members, the command is
refused `no_quorum`; the identity stays reserved under `request_key`, and a
retry with the same key completes it once the majority returns. A record that
already names another orchestrator is `conflict`.

`loom --executor <name> --workspace <registered name>` is the terminal's way to
send `executor`, and the web home's "New session" form, with an executor chosen
under "Runs on", is the browser's; neither adds a member to this command. `loom --pool <name>
--workspace <registered name>` sends `pool` the same way.

The server assigns the database path beneath its own private session
directory. A client MUST NOT expect its `name` to appear in any path.

### 3.8 `sessions.open`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `epoch` | string | required | The epoch from `hello`, at most 256 bytes. |

Source: (`client/daemon/protocol.gleam:235-239`).

```json
{"v":2,"id":6,"cmd":"sessions.open","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a"}}
```

The reply body is a status object (section 3.4). Concurrent opens share
one operation, so two clients opening the same session receive the same
operation id. Source: (`client/daemon/server.gleam:675-682`).

Requires operator authority or better on the target session.
Errors: `stale_epoch`, `forbidden`, `not_found`, `capacity`,
`unavailable`, and for the owner principal `not_owner` and `owner_unreachable`
under the conditions of section 3.5. The epoch is checked first, so a stale
epoch is never turned into a redirect.

A session that is being moved answers `moving`, and one that has moved answers
`not_owner` for the owner principal, naming the orchestrator that holds it now
(section 3.27). Neither opens a runtime.

A client MUST wait for `status.state` to become `resident` before
attempting the session upgrade. `operations.get` is how it polls.

### 3.9 `sessions.stop`

Owner-only. Requests ordered cleanup; the conversation database is
preserved.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `epoch` | string | required | Current daemon epoch. |

Source: (`client/daemon/protocol.gleam:240-244`).

```json
{"v":2,"id":7,"cmd":"sessions.stop","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a"}}
```

The reply body is a status object. For a resident session it is
`stopping` with the operation id of the cleanup. A caller's timeout does
not cancel cleanup and does not free the slot. The id stops being
readable when cleanup finishes; section 3.10 says how to wait for that.
Source: (`client/daemon/server.gleam:683-689`).

Errors: `forbidden`, `stale_epoch`, `not_found`, `unavailable`.

### 3.10 `operations.get`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `operation` | string | required | Operation id, at most 512 bytes. |
| `epoch` | string | required | Current daemon epoch. |

Source: (`client/daemon/protocol.gleam:245-250`).

```json
{"v":2,"id":8,"cmd":"operations.get","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","operation":"ep-7f3a:op-4","epoch":"ep-7f3a"}}
```

The reply body is a session record whose `status` reflects that
operation. Source: (`client/daemon/server.gleam:707-696`).

Operation ids contain the daemon epoch and an opening nonce, so a
request for an old operation cannot observe a replacement as though it
were the old one. Errors: `stale_operation`, `stale_epoch`, `forbidden`,
`not_found`, `unavailable`.

The daemon holds an operation only while the session's runtime slot is
held. `operations.get` therefore answers a finished `sessions.stop` with
`stale_operation`, and that is the documented outcome, not a lost stop:
the `stopping` operation id that `sessions.stop` returned is forgotten
once cleanup completes, and the session is `saved`. A client that
stops a session and waits for it polls `sessions.get` until
`status.state` is `saved`. A `stale_operation` from `operations.get` says
only that the cleanup is no longer pending, so the client confirms the state
with `sessions.get`. An open behaves differently:
`operations.get` answers `resident` while the incarnation is held, and
`start_failed` with the startup reason when the build failed (the daemon
remembers the failure until the session is opened again), so a client
that polls an open never meets `stale_operation` unless something else
opened or stopped the session in between.

### 3.11 `sessions.invite`

Owner-only, and the only command besides `credentials.rotate` whose
reply can contain a secret: a single-use claim token, never a bearer.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Session the membership is created in. |
| `principal_id` | string | required | Caller-chosen member id, at most 128 bytes. Reserved permanently. |
| `name` | string | required | Display name, at most 256 bytes. |
| `role` | string | required | `operator` or `observer`. Never `owner`. |
| `claim_ttl_ms` | integer | optional | The claim's lifetime, 300000 (5 minutes) through 604800000 (7 days). Default 86400000 (24 hours). |
| `credential_digest` | string | optional | 64 lowercase hex: the digest of a credential the member drew (`loom enroll`). Enrolls it directly; no claim is created. |
| `epoch` | string | required | Current daemon epoch. |

`claim_ttl_ms` and `credential_digest` together are `bad_request`, as is
a `claim_ttl_ms` outside its range. The secret behind a
`credential_digest` must itself be 64 lowercase hex: the daemon refuses any
other bearer with `401` before it hashes it (protocol-change/065, PR 7), so a
digest enrolled from a shorter, longer, uppercase or non-hex secret no longer
authenticates. Re-enroll with `loom enroll`, which draws a conforming secret. Source:
(`client/daemon/protocol.gleam:367`) and
(`client/daemon/protocol.gleam:475`).

```json
{"v":2,"id":9,"cmd":"sessions.invite","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","principal_id":"reviewer-1","name":"Reviewer","role":"operator","epoch":"ep-7f3a"}}
```

Reply:

```json
{"v":2,"reply_to":9,"event":"sessions.invite","body":{"principal_id":"reviewer-1","name":"Reviewer","claim":"loomclaim_4be1...","expires_in_ms":86400000}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `principal_id` | string | required | The member id. |
| `name` | string | required | The member's display name. |
| `claim` | string | absent under `credential_digest` | The claim token. Returned once and never again; the daemon keeps only its digest. |
| `expires_in_ms` | integer | with `claim` | The claim's lifetime as a duration, so no clock agreement is needed. |

The invited member has no credential until it redeems the claim on
`/v2/claim` (§2.7). The owner delivers the claim over a channel outside
Loom and never through a Loom session: a claim pasted into a composer
becomes part of the transcript and of the agent's context. Source:
(`client/daemon/server.gleam:1472`).

The target session's domain scope MUST be `session_only`; a
workspace-private session is refused with `isolation_required`.
Source: (`client/daemon/server.gleam:749-757`).

Errors: `forbidden`, `stale_epoch`, `isolation_required`, `conflict`
when the principal id was already used or `credential_digest` is already
a credential, `bad_request`, `unavailable`.

A client MUST NOT retry an invitation automatically after a timeout.
The outcome is unknown, and the caller recovers the known identity with
`credentials.rotate`, which voids the lost claim and issues another.

### 3.12 `sessions.set_role` and `sessions.revoke`

`sessions.set_role` body:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Session whose membership changes. |
| `principal_id` | string | required | Member id. |
| `role` | string | required | `operator` or `observer`. |
| `epoch` | string | required | Current daemon epoch. |

`sessions.revoke` body:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Session whose membership is removed. |
| `principal_id` | string | required | Member id. |
| `epoch` | string | required | Current daemon epoch. |

Source: (`client/daemon/protocol.gleam:190-202`).

```json
{"v":2,"id":10,"cmd":"sessions.set_role","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","principal_id":"reviewer-1","role":"observer","epoch":"ep-7f3a"}}
```

Each reply body carries `principal_id` and `name` and no bearer.
Source: (`client/daemon/server.gleam:576-593`).

A `sessions.set_role` that creates a membership requires
`session_only` scope and is otherwise refused with
`isolation_required`. Revoking a membership does not.
Errors also include `forbidden`, `stale_epoch`, `not_found`,
`unavailable`.

Revocation takes effect at the target's next command, transfer
continuation, or delivery check, which closes that attachment.

### 3.13 `credentials.rotate` and `credentials.revoke`

Both take `principal_id` (member id, at most 128 bytes) and `epoch`.
`credentials.rotate` also takes the optional `claim_ttl_ms` or
`credential_digest` of `sessions.invite`, with the same rules.
Source: (`client/daemon/protocol.gleam:389`).

```json
{"v":2,"id":11,"cmd":"credentials.rotate","body":{"principal_id":"reviewer-1","epoch":"ep-7f3a"}}
```

`credentials.rotate` voids the member's open claim and revokes every
active credential, then inserts a new claim, or the enrolled digest, in
the same transaction. Its reply has the shape of the `sessions.invite`
reply: `principal_id`, `name`, and `claim` with `expires_in_ms` unless a
digest was enrolled. `credentials.revoke` voids the open claim and
revokes every active credential without a replacement; its reply is
`principal_id` and `name`. Neither reply carries a bearer. Source:
(`storage/access.gleam:376`) and (`storage/access.gleam:402`).

Owner credentials are outside these commands: the owner token file has
its own lifetime.

Errors: `forbidden`, `stale_epoch`, `not_found`, `unavailable`.

### 3.14 `sessions.isolate`

Owner-only. Gives a session its own domain so that it can be shared.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `transcript` | string | required | MUST be exactly `share_existing`. Any other value is `bad_request`. |
| `epoch` | string | required | Current daemon epoch. |

Source: (`client/daemon/protocol.gleam:228`).

```json
{"v":2,"id":12,"cmd":"sessions.isolate","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","transcript":"share_existing","epoch":"ep-7f3a"}}
```

Reply:

```json
{"v":2,"reply_to":12,"event":"sessions.isolate","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","domain_scope":"session_only"}}
```

Source: (`client/daemon/server.gleam:525-537`).

The acknowledgement is required because isolation is prospective. It
creates fresh domain metadata and copies no aggregate memory or index
files, but the existing transcript may already contain private recalled
text. A client MUST present that consequence to the person before
sending the command.

Errors: `forbidden`, `stale_epoch`, `conflict` when a runtime slot is
still retained, `unavailable`.

### 3.15 `daemon.shutdown`

Owner-only.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `epoch` | string | required | Current daemon epoch. |

Source: (`client/daemon/protocol.gleam:251`).

```json
{"v":2,"id":13,"cmd":"daemon.shutdown","body":{"epoch":"ep-7f3a"}}
```

Reply:

```json
{"v":2,"reply_to":13,"event":"daemon.shutdown","body":{"state":"draining"}}
```

The acknowledgement is written before the drain begins, so a client
receives it. Source: (`client/daemon/server.gleam:323-333`) and
(`client/daemon/server.gleam:697-704`).

Errors: `forbidden`, `stale_epoch`.

### 3.16 `sessions.delete`

Owner-only. Removes a registration and unlinks its conversation database.
This is the only command that destroys durable conversation data, and
there is no undo.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `epoch` | string | required | Current daemon epoch. |

```json
{"v":2,"id":14,"cmd":"sessions.delete","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a"}}
```

Reply:

```json
{"v":2,"reply_to":14,"event":"sessions.delete","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","workspace":"/work","name":"Wire session"}}
```

The reply reports the registration as it was immediately before removal,
so a client can name what it deleted without having read it first.

The daemon refuses `busy` while it holds a runtime reservation for the
session, in any lifecycle state other than `saved`. A client that wants a
running session removed sends `sessions.stop`, waits for `status.state`
to become `saved`, and then sends this command. The daemon does not stop
the session on the caller's behalf, so a delete can never race a live
writer.

A session this daemon received from another orchestrator is also `busy` until
that orchestrator has finished handing it over. Until then the source may still
retry its activation, and a delete would remove the record that retry depends on,
so the source would import the session again and undo the delete. The daemon asks
the source whether it has retired the move and deletes only when it says so. A
source that is down, silent or no longer in this daemon's `[orchestrators.<name>]`
tables gives the same `busy`. Ask again once the source's move has finished
(`sessions.get` there reports `moved`) or the source is reachable.

On a session directory member that hold does not apply. Deleting a session on an
executor or a pool first marks it as being deleted, in the same step that
checks no runtime is reserved, then deletes its owner record, then removes the
registration and the files as below. While the mark exists the session cannot
be opened, and an open or another lifecycle command answers `busy`. The record
delete expects the record to name this daemon as serving: a record that names
another orchestrator is refused `not_owner`, and one that says this daemon is
moving the session is refused `moving`, and in both cases the mark is removed.
Without a majority of the directory's members the command is refused
`no_quorum` and the mark stays, so the session stays closed; the daemon finishes
the delete by itself once the majority returns, and a repeat of the command
finishes it at once.

On success the daemon removes, in one catalogue transaction: the
registration, every membership in it, a workspace default that named it,
and its domain mapping. The catalogue revision is incremented, so an open
`sessions.list` pagination is refused with `revision_changed` rather than
continuing across the removal, and later pages of `sessions.list` no
longer contain the session.

The daemon then unlinks the conversation database and the files SQLite
keeps beside it: `<path>-wal`, `<path>-shm`, `<path>-journal` and a
`<path>.tmp` scratch directory if one is present. A missing sidecar is
not an error. The durable rows are removed before the files, so an
interrupted delete leaves files that nothing refers to rather than a
registration whose database is gone.

Remembered memory is not removed. The memory store, its index and any
shared-history rows derived from the session belong to the domain, which
is the workspace's and outlives any one conversation that fed it. A
client MUST NOT describe this command as erasing what the session
contributed to memory.

Errors: `forbidden`, `stale_epoch`, `not_found`, `busy`, `unavailable`. A
session being moved is `moving`, and one that moved is `not_owner` for the owner,
because the registration this daemon keeps for it is the only record of who owns
it (section 3.27).

### 3.17 Reads during a drain

While the daemon is draining, an existing control socket may still issue
the read commands `status`, `sessions.list`, `sessions.get`,
`sessions.default`, `operations.get`, `peers.inspect`, `sessions.activity`, `sessions.attention`, `sessions.saved_attention`, `attention.read`, `approval.read`, `session.brief`, `sessions.timeline`, `sessions.span`, `sessions.review`,
`principals.list`, `principals.memberships`, and `ui.link`. Every mutating control command is refused. Source:
`control_use` (`client/daemon/server.gleam:3621-1145`).

That includes `sessions.delete`, which is a mutation like any other.

### 3.18 `peers.link` and `peers.unlink`

These owner-only mutations grant or revoke messaging from one session and
strand to another. Each request MUST include the current `epoch`, canonical
`source_session` and `target_session` IDs, and non-empty `source_strand` and
`target_strand` names. A member credential is refused with `forbidden`; an old
epoch is refused with `stale_epoch` before either session is resolved.

`peers.link` also requires `wake`: `busy_only` permits steering an existing run,
while `may_wake` permits starting work on an idle target. Both sessions MUST be
resident. The recipient grant is written before the outgoing link is published.
A reverse link requires a separate request. The link grants messaging only;
it grants no permission to join, cancel, or access the recipient's workspace.

`peers.unlink` removes the outgoing link before revoking the recipient grant.
The source MUST be resident. If the recipient is unavailable, the response
reports `outgoing_link_removed: true` and a `recipient_grant` string explaining
that the recipient grant remains. No outgoing authority remains at the source.
Neither command opens a saved session.

The response event uses the command name. See the
[API guide](async-collaboration.md#peer-messaging) for a request example and
[Protocol 048](../protocol-change/048-async-collaboration.md) for delivery and
retry semantics. The model-facing tools are `peer_roster`, `peer_send`, and
`peer_describe`; they cannot create grants.

### 3.19 `peers.send`

An owner-authenticated script sends on behalf of a source strand through this
mutation. The request MUST carry `epoch`, canonical `source_session` and
`target_session` IDs, and non-empty `source_strand` and `target_strand` names.
It also requires `message_id` (1 to 128 bytes) and `text` (1 to 32,768 bytes).
The normal 64 KiB envelope bound still applies after JSON encoding.

The server checks owner authority and epoch before resolving the source. It
then uses the same outgoing-link, recipient-grant, wake-policy, and receipt
checks as `peer_send`. The source MUST be resident. The owner can select the
source strand, but cannot bypass its communication grants or supply source
metadata. The harness constructs provenance from the selected resident endpoint
and its catalogue record.

The success event is `peers.send`, and its body is the recipient's admission
receipt. The body is instead `{"state": "queued", "session", "message_id",
"note"}` in two cases, and the message is then delivered once, later (see the
[sender outbox](architecture/messaging.md#the-sender-outbox)):

- The recipient's owner is on another orchestrator and cannot be reached. The
  message is delivered when the owner answers.
- The recipient's owner holds the session saved, here or on another
  orchestrator, so nothing is running to admit the message. The `note` says so.
  The message is delivered when the owner next opens the session, under the wake
  permission the recipient's grant has at that moment, and the send never opens
  it. The owner's attempts become less frequent the longer the session stays
  saved (5 seconds, then doubling to 5 minutes). A message that waits an hour
  is refused with `recipient not opened in time`. A recipient that no
  catalogue holds is refused at once with `that session is not running; the
  owner has to open it`, as is one deleted while the message waits.

Retrying requires the same message ID, target, and text. A changed body
is refused; revoking a grant, or removing the link, can also end a retry: the
pending messages to a removed link are deleted. During daemon drain the
command is refused like other control mutations. See the
[API guide](async-collaboration.md#peer-messaging) for an example.

### 3.20 `peers.inspect`

An owner reads the peer authority attached to one resident source session and
strand. The request carries the current `epoch`, canonical `source_session`,
and non-empty `source_strand`:

```json
{"v":2,"id":10,"cmd":"peers.inspect","body":{"source_session":"0198c0de-0000-7000-8000-000000000001","source_strand":"main","epoch":"ep-7f3a"}}
```

The `peers.inspect` response body contains `source_session`, `source_strand`,
source catalogue `metadata`, `outgoing` links, `incoming` grants, and `next`.
Each outgoing row has `session`, `target_strand`, catalogue `metadata`, and the
effective `wake` for that exact target strand. It does not repeat unrelated
exports. A saved or unavailable target remains visible with `wake: null`.
A target on another orchestrator is read from its owner: the `metadata` is that
owner's catalogue record, saved sessions included, and the `wake` is the owner's
grant to the source strand while the target is open there. An owner that cannot
be reached leaves the row with `metadata: {"unavailable": "owner unreachable"}`
and `wake: null`, and does not fail the reply. Incoming rows name exact source
coordinates, source catalogue metadata, and the recipient-owned `wake`
permission.

The first request omits `after`. If `next` is a string, repeat the same request
with `after` set to that opaque string; `next: null` ends the listing. The
cursor advances across both directions. Each complete serialized reply is at
most 60,000 bytes; a row that cannot fit alone is refused as
`metadata_too_large`. Pages are fresh observations rather than one snapshot,
so concurrent grant changes may affect later pages. The CLI follows pages
and aggregates them into one JSON result.

The server checks owner authority and epoch before resolving the source. A
saved source is refused. The command never opens a saved target, and it
remains readable on an existing control socket during daemon drain. The result
is an observation; subsequent sends still check the current grant. See
[Protocol 049](../protocol-change/049-peer-inspection.md) for the decision.

### 3.21 `sessions.activity`

The owner, and a member for the sessions it holds, read what a set of resident
sessions are doing. The request carries the current `epoch` and `sessions`, an
array of 1 to 24 distinct canonical session ids:

```json
{"v":2,"id":11,"cmd":"sessions.activity","body":{"sessions":["0198c0de-0000-7000-8000-000000000001","0198c0de-0000-7000-8000-000000000002"],"epoch":"ep-7f3a"}}
```

An empty array, more than 24 ids, a repeated id, or an id that is not
canonical is refused with `bad_request`, and an old epoch with `stale_epoch`,
before any session is resolved. A member credential is not refused: it is
answered for the ids it holds at any role, and an id it does not hold is dropped
as an unknown one is, so the reply never tells the two apart
([Protocol 050](../protocol-change/050-session-activity.md), the addendum on
members; the handler calls `held` and never `owner`).

Reply:

```json
{"v":2,"reply_to":11,"event":"sessions.activity","body":{"activity":[{"session_id":"0198c0de-0000-7000-8000-000000000001","state":"working","strands":2,"working":1,"approvals":0,"last_outcome":"completed","last_message":"Merged the retry fix.","model":"glm-5.2","glances":[{"strand":"sub:main/audit-1a2b","title":"Audit","summary":"Reading manager.gleam"}]}]}}
```

`activity` holds one row per requested session that is resident, in request
order. A session that is saved, archived, opening, stopping, blocked, or not
registered is absent; a client treats absence as inactive. The server never
opens a saved session and never reads its database.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session identity. |
| `state` | string | required | `needs_you`, `working`, `idle`, or `unknown`. |
| `strands` | integer | optional | Number of strands in the session. |
| `working` | integer | optional | Number of strands with a current operation. |
| `approvals` | integer | optional | Number of pending escalation records. |
| `last_outcome` | string or null | optional | How main's last run ended: `completed`, `failed`, or `aborted`. `null` when main has not finished a run, or its latest terminal result is a compaction or navigation. |
| `last_message` | string or null | optional | Main's final assistant text for that run, newlines kept, at most 280 bytes, cut between blocks. A reader that draws it on one line flattens it. See [Protocol 050](../protocol-change/050-session-activity.md), the addendum on newlines. |
| `last_message_at` | integer or null | optional | Unix milliseconds of the entry behind `last_message`; `null` whenever `last_message` is. See [Protocol 050](../protocol-change/050-session-activity.md), the addendum on times. |
| `turn_started_at` | integer or null | optional | Unix milliseconds at which the turn now open on main began; `null` while main runs nothing. |
| `asks` | integer | optional | Number of asks that are open and routed to the owner. An ask routed to a strand is not counted. A client reads a missing member as 0. See [Protocol 050](../protocol-change/050-session-activity.md), the addendum on open asks. |
| `model` | string or null | optional | Main's configured model identity, at most 64 bytes. |
| `glances` | array | optional | At most four glances of strands whose operation is still current (`main` included), newest first, each with `strand` (at most 96 bytes), `title` (at most 60), and `summary` (at most 160, possibly empty). |

`state` is `needs_you` when an approval is pending, or when main's last run
failed and main has no current operation; otherwise `working` when any strand
has a current operation; otherwise `idle`. A session that does not answer
within 2,000 ms, or that fails to answer, is reported as a row with only
`session_id` and `state: "unknown"`. A client MUST treat a `state` value it
does not recognize as `unknown`, and a missing optional field as empty.

Each row is at most 2,400 encoded bytes, so the reply stays within 60,000
bytes; the server refuses with `metadata_too_large` if it would not. Each
reply is a fresh observation; the server does not cache or push activity.
The command is a read, so it remains available on an existing control socket
during daemon drain. See
[Protocol 050](../protocol-change/050-session-activity.md) for the decision.

### 3.22 `ui.link`

A member asks for a single-use link that opens one session's web page in
a browser. The command exists only on a daemon started with `--ui`, which
the `hello` states with its `ui` field. The request carries the canonical
`session_id` and an optional `page`:

```json
{"v":2,"id":12,"cmd":"ui.link","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","page":"operator"}}
```

`page` is the page's ceiling: `"observer"`, which is also the value when
the field is absent, or `"operator"`. Any other value is refused with
`bad_request` (`page_ceiling`, `client/daemon/protocol.gleam:2594`). The
ceiling caps the page's role and never grants one: the page acts with the
smallest of the principal's membership role, the ceiling, and Operator.

With no `session_id` the request is for the principal's home page
([protocol-change/065](../protocol-change/065-web-workspace-mode.md)): no
membership is checked, the reply's `path` is `/ui/home?ticket=<t>`, and the
exchange also signs the browser in for 30 days (the browser login, below)
unless the request carries `"remember": false`, which `loom ui --no-remember`
sends. `remember` is `true` when absent; a request that names both a session
and `remember` is refused with `bad_request`, since a session's link sets no
login.

The login is a second cookie, `loom_login`, whose value is a signed token the
daemon verifies from its own root key (`<state-dir>/browser.key`, mode `0600`);
the daemon stores only one catalogue row for the login, never the token. The
cookie is `HttpOnly; SameSite=Strict`, scoped by `Path=/ui/l/<login key>`, and
its `Max-Age` runs to the token's expiry, thirty days from the exchange and
never extended. The exchange's page carries the login's key and a nonce in two
data attributes, which the enter script keeps in `localStorage` under
`loom.login.<key>`; the daemon keeps only the nonce's digest, inside the
token. `GET /ui/l/<key>/home` serves a fixed page whose script posts the nonce
to the same path, and `POST /ui/l/<key>/home` verifies the login and answers
with the exchange page of a new home page, which can start no admin page and
make no device link (a "resumed" home).

With `"device": true` the request asks for a device link
([protocol-change/052](../protocol-change/052-web-view-remote-origin.md), the
addendum): the home's ticket, which always sets the browser login and is
redeemable for 600,000 milliseconds instead of 60,000, so a person can carry
it to a phone. `loom ui --device` sends it. A device link names no session
and cannot decline the login: with `session_id`, or with `"remember": false`,
the request is refused with `bad_request`, as is a `device` that is not a
boolean. Absent or `false` is the ordinary link. A daemon that predates the
field ignores it and mints a 60-second home ticket, which the reply's
`expires_in_ms` shows.

```json
{"v":2,"id":13,"cmd":"ui.link","body":{"device":true,"page":"operator"}}
```

Reply:

```json
{"v":2,"reply_to":12,"event":"ui.link","body":{"path":"/ui/sessions/0198c0de-0000-7000-8000-000000000001?ticket=5f1c…","expires_in_ms":60000}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `path` | string | required | The exchange path, holding the ticket. The client joins it to the address it connected to; the reply carries no host. |
| `expires_in_ms` | integer | required | The ticket's remaining lifetime in milliseconds, 60,000 when issued, or 600,000 for a device link. It is a duration, so the client needs no clock agreement with the daemon. |

The server checks the caller's membership with the call a session upgrade
makes, `manager.session_authority`, and refuses a non-member; it refuses
with `unavailable` when the daemon was started without `--ui` (`UiLink`,
`client/daemon/server.gleam:1639`). The ticket is 32 random bytes, sent
base16 encoded; the daemon keeps only its SHA-256 digest, with the
principal, the session, the digest of the credential that asked and the
ceiling. It is redeemed at most once, and redeeming it ends every earlier
page of the same principal for the same session. A client MUST treat the
ticket as a secret: it MUST NOT log it, and SHOULD print or open the link
only for the person who asked. The command is a read, so it remains
available during daemon drain. See
[protocol-change/051](../protocol-change/051-web-view-route.md) for the
decision and its operator addendum.

### 3.23 `principals.list` and `principals.memberships`

Owner-only reads of who has access ([protocol-change/053](../protocol-change/053-owner-admin-and-claims.md)
phase 2). A member credential is refused with `forbidden` before any parameter
is judged, so a member learns nothing about which principals exist. Neither
command carries an `epoch`, since a read changes nothing a previous daemon
lifetime could have meant differently.

`principals.list` takes an optional `after`, a principal ID (at most 128
bytes, from the `next` of the previous page):

```json
{"v":2,"id":13,"cmd":"principals.list","body":{"after":"alice"}}
```

Reply:

```json
{"v":2,"reply_to":13,"event":"principals.list","body":{"principals":[{"principal_id":"bob","name":"Bob","kind":"member","credential":{"state":"claim_open","expires_in_ms":86399000}}],"next":"bob"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `principals[].principal_id` | string | required | The stable identity, never a credential. |
| `principals[].name` | string | required | The current display name. |
| `principals[].kind` | string | required | `owner` or `member`. |
| `principals[].credential` | object | required | One state per principal, below. |
| `principals[].logins` | integer | optional | How many browser logins the principal holds that are active and unexpired (protocol-change/065). Absent from a daemon that predates it. A login is counted here and is never reported as the `credential`. |
| `next` | string | optional | Present only when another page follows; the last principal ID of this page. |

`credential.state` is one of:

| State | Other fields | Meaning |
|---|---|---|
| `active` | `fingerprint`, and `claimed_at_ms` when a claim bound the credential | One active credential. `fingerprint` is the first 16 hexadecimal characters of its digest. `claimed_at_ms` is the wall-clock instant of the claim, in Unix milliseconds; it is absent for the owner's credential and for one enrolled by digest. |
| `claim_open` | `expires_in_ms` | An unexpired claim and no credential. The duration is measured when the reply is built. |
| `claim_expired` | none | The only claim expired unredeemed and there is no active credential. `credentials.rotate` issues a new claim. |
| `none` | none | No active credential and no open claim: revoked, or never enrolled. |

No reply carries a claim, a bearer or a digest.

`principals.memberships` takes a required `principal_id` and an optional
`after`, a canonical session ID:

```json
{"v":2,"id":14,"cmd":"principals.memberships","body":{"principal_id":"alice"}}
```

```json
{"v":2,"reply_to":14,"event":"principals.memberships","body":{"principal_id":"alice","memberships":[{"session_id":"0198c0de-0000-7000-8000-000000000001","name":"Review","role":"operator"}]}}
```

`name` is the session's current display name, `role` is `operator` or
`observer`, and `next` is the last session ID when another page follows. The
owner holds no memberships, so its list is empty; an unknown principal is
`not_found`.

Each page holds at most 100 rows and at most 60,000 bytes of them. A row cut
off by either limit is the first row of the next page, and the client resumes
with `after` set to `next`. Both commands are reads, so they remain available
on an existing control socket during daemon drain.

Errors: `forbidden`, `not_found`, `bad_request`, `unavailable`.

### 3.24 `sessions.members`

The owner-only read of who holds one session
([protocol-change/065](../protocol-change/065-web-workspace-mode.md), the fifth
addendum): the other direction of `principals.memberships`. A member credential
is refused with `forbidden` as the two listings above are, and it carries no
`epoch`. It takes a required canonical `session_id` and an optional `after`, a
principal ID (at most 128 bytes, from the `next` of the previous page):

```json
{"v":2,"id":15,"cmd":"sessions.members","body":{"session_id":"0198c0de-0000-7000-8000-000000000001"}}
```

```json
{"v":2,"reply_to":15,"event":"sessions.members","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","scope":"session_only","members":[{"principal_id":"alice","name":"Alice","role":"operator"}],"next":"alice"}}
```

`scope` is the scope the session was created with, `session_only` for a session
that may be shared and `workspace_private` for one that shares its notes and
history with its workspace and may not (the sixth addendum to protocol-change/065).
A client that does not read it is unaffected. `role` is `operator` or `observer`.
The members are in principal-ID order, and
the owner holds no membership rows, so it never appears. A session the
catalogue does not hold is `not_found`. The page and byte bounds are the other
listings': at most 100 rows and 60,000 bytes, and `next` is the last principal
ID when another page follows. `loom access members SESSION [--after PRINCIPAL]`
prints it, one JSON line for each member and a `{"next": ...}` line.

Errors: `forbidden`, `not_found`, `bad_request`, `unavailable`.

### 3.25 `credentials.signins` and `credentials.revoke_login`

A principal's browser logins ([protocol-change/065](../protocol-change/065-web-workspace-mode.md)),
read and ended from a terminal (`loom access signins` and `revoke-login`). A
member omits `principal_id` and works on its own logins; naming another
principal is `forbidden`. The owner may name any principal, itself included.
The caller's credential is authenticated again in the registry's own turn, so a
credential revoked a moment ago reads and revokes nothing.

```json
{"v":2,"id":15,"cmd":"credentials.signins","body":{"principal_id":"alice","after":"0123456789abcdef"}}
{"v":2,"reply_to":15,"event":"credentials.signins","body":{"principal_id":"alice","signins":[{"fingerprint":"9c1e0f2ab3d4e5f6","issued_at_ms":1790000000000,"last_resumed_ms":1790003600000,"expires_at_ms":1792592000000,"issued_by":"0123456789abcdef"}],"next":"9c1e0f2ab3d4e5f6"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `signins[].fingerprint` | string | required | The first 16 hexadecimal characters of the login row's digest. It identifies the login and authenticates nothing; the token is in the browser and on no reply. |
| `signins[].issued_at_ms` | integer | required | When the login was made. |
| `signins[].last_resumed_ms` | integer | optional | When the login last minted a home page, written at most once an hour. |
| `signins[].expires_at_ms` | integer | optional | When the login ends. A login a device link made inherits the issuing login's. |
| `signins[].issued_by` | string | optional | The fingerprint of the login whose device link made this one. |
| `next` | string | optional | The last fingerprint of this page, when another follows. |

The list holds the principal's active, unexpired logins in fingerprint order,
at most 100 and 60,000 bytes of them; an unknown principal is `not_found`.

```json
{"v":2,"id":16,"cmd":"credentials.revoke_login","body":{"principal_id":"alice","fingerprint":"9c1e0f2ab3d4e5f6","epoch":"..."}}
{"v":2,"reply_to":16,"event":"credentials.revoke_login","body":{"principal_id":"alice","fingerprint":"9c1e0f2ab3d4e5f6"}}
```

`credentials.revoke_login` ends one login: its row is revoked, so the login
resumes nothing and every page it minted is refused at its next request and
closes at its next frame. A fingerprint that names no login of the principal
(another principal's, a bearer's, or none) is `not_found`; one that is not 16
lowercase hexadecimal characters is `bad_request`. It carries the daemon
`epoch` as every mutation does, and is refused during a drain. The daemon logs
`daemon.login_revoked` with the principal's ID and the fingerprint. Revoking
credentials or rotating a member ends every login of that member too.

Errors: `forbidden`, `not_found`, `bad_request`, `stale_epoch`, `unavailable`.

### 3.26 `principals.rename`

A principal's display name ([protocol-change/065](../protocol-change/065-web-workspace-mode.md),
the tenth pull request). A member omits `principal_id` and renames itself, and
naming itself is the same; a member naming another principal is `forbidden`. The
owner may name any principal, itself included. The caller's credential and the
`epoch` are authenticated in the registry's own turn, so a credential revoked a
moment ago renames nothing, and the command is refused during a drain.

```json
{"v":2,"id":17,"cmd":"principals.rename","body":{"principal_id":"guest-1a2b3c4d","name":"Mira","epoch":"..."}}
{"v":2,"reply_to":17,"event":"principals.rename","body":{"principal_id":"guest-1a2b3c4d","name":"Mira"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `principal_id` | string | optional | The principal to rename, at most 128 bytes. Absent means the caller. |
| `name` | string | required | The new display name, at most 1024 bytes on the wire. It is trimmed and then held to the rule a claim's chosen name is held to: not blank, at most 256 bytes, no control, zero-width or direction-changing character. |
| `epoch` | string | required | The daemon epoch, as every mutation carries. |

The reply carries the name as stored, which is the trimmed text. A name the rule
refuses is `invalid_name` and stores nothing; an unknown principal is `not_found`.
Sessions and pages already admitted keep the name they were admitted under, and the
next admission reads the new one.

Errors: `forbidden`, `invalid_name`, `not_found`, `bad_request`, `stale_epoch`,
`unavailable`.

### 3.27 `sessions.move`

Owner-only. Hands a session that lives on an executor to another orchestrator
([protocol-change/078](../protocol-change/078-distributed-runtime.md), phase 5).
The daemon commits the intent, stops the session, and then carries the move out on
its own: it closes the session's scope on the executor, copies the conversation
file to the destination, has the destination take the session, and sets its own
file aside. The command returns as soon as the intent is committed.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `to` | string | required | The destination, as the key of an `[orchestrators.<name>]` table of this daemon's configuration: a lowercase letter, then lowercase letters, numbers, `_` or `-`, at most 32 characters. |
| `epoch` | string | required | The epoch from `hello`. |
| `abandon` | boolean | optional | On a session directory member only: `true` asks the daemon to abandon the move in flight now instead of starting one. `to` is then not required. |

```json
{"v":2,"id":18,"cmd":"sessions.move","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","to":"bravo","epoch":"ep-7f3a"}}
{"v":2,"reply_to":18,"event":"sessions.move","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","op":"0198c0de-0000-7000-8000-000000000a01","to":"bravo","state":"moving"}}
```

`op` identifies the move on both orchestrators and in the files each keeps. A
repeat of the request toward the same destination answers the stored `op`, so two
callers asking at once start one move. A request toward another destination while
a move is in flight is `conflict`.

What a client sees while the move runs and after it:

- `sessions.get` carries a `moving` member, then a `moved` member (section 3.5).
- `sessions.open` answers `moving`, with `orchestrator` (the destination) and
  `op`, and then `not_owner`, with `orchestrator` and the `address` this daemon's
  configuration holds for it. `sessions.archive`, `sessions.restore` and
  `sessions.delete` answer the same two codes. The owner is told where the
  session went from this daemon's own record, and no other orchestrator is asked.
- The destination holds the session, saved, as soon as it activates it, and a
  client connects to it with a credential for that daemon. This daemon does not
  forward the client, and members' grants and claims stay where they were
  recorded.

A move that cannot proceed stays in flight and is retried: the executor or the
destination may be down, and an unreachable destination never abandons a move,
because it may have taken the session and lost the reply. A move is abandoned,
and the session returns to this daemon, only when something answers no: the
executor could not prove the scope's cleanup, the file is corrupt or larger than
256 MiB, or the destination refused the copy. A daemon that restarts resumes every
move that was in flight.

Errors: `forbidden`, `stale_epoch`, `not_found`, `unavailable`,
`orchestrator_unknown` (the destination is not in this daemon's
`[orchestrators.<name>]` tables), `not_movable` (the session works in a directory on this machine and the destination's
`[orchestrators.<name>]` names no `checkout_executor` and `checkout_workspace`, or names an
executor this daemon does not list, or the directory is not the top of a primary checkout; the
session is in a pool and has no executor yet; it is archived; has not finished being created, or was imported from an orchestrator that has not yet retired the move that brought it here), `conflict` (a move toward
another destination is in flight), and `not_owner` (the session already moved).
`moving` is not a refusal of this command: asking again is how a client learns
the stored `op`.

Every refusal that the move itself decides carries its cause in `message`, in
words an owner can act on: the destination's table that lacks `checkout_executor`
and `checkout_workspace`, the executor this daemon does not list, a directory that
is not the top of a primary checkout, a move already in flight toward another
destination, and so on. A refusal before the command is dispatched (`unavailable`,
`unauthorized`) stays bare for every command. `sessions.archive`,
`sessions.restore` and `sessions.delete` of a session that is moving answer
`moving` with `orchestrator` and `op` beside the words. The words name configuration keys and orchestrators and
never a path of the daemon's machine. A client prints the code and the message
together and does not match on the message.

On a session directory member
([protocol-change/083](../protocol-change/083-khepri-session-ownership.md)) the
owner record decides the move. Three things differ for a client:

- An imported session can move onward at once; `not_movable` is no longer
  answered for a session whose origin has not retired the move that brought it.
- A destination that stays silent for thirty minutes, while the directory has a
  majority, is given up on: the daemon abandons the move and serves the session
  again, and `sessions.get` drops the `moving` member.
- `abandon: true` abandons a move now. The reply is
  `{"session_id": ..., "op": ..., "state": "abandoning"}`, and the abandon runs
  in the daemon's mover: when it commits, `sessions.get` drops the `moving`
  member; when the destination took the session first, the daemon keeps the
  move, asks the destination again, and finishes the move on its answer, after
  which `sessions.get` reports `moved`. A mover that is running when the request
  arrives is not interrupted: the daemon keeps the request and gives the move up
  as that run ends, by the same rule. A session with no move in flight
  is refused `conflict`, and a daemon that is not a member refuses `not_movable`,
  because without the record a move cannot be abandoned safely.

```json
{"v":2,"id":19,"cmd":"sessions.move","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","abandon":true,"epoch":"ep-7f3a"}}
{"v":2,"reply_to":19,"event":"sessions.move","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","op":"0198c0de-0000-7000-8000-000000000a01","state":"abandoning"}}
```

### 3.28 `directory.status`

Owner-only, no arguments. Reports this daemon's view of the session directory's
Khepri cluster (protocol-change/083). A daemon that is not a member refuses it
`not_found`.

```json
{"v":2,"id":20,"cmd":"directory.status","body":{}}
{"v":2,"reply_to":20,"event":"directory.status","body":{"members":["alpha@10.0.0.1","bravo@10.0.0.4","exec@10.0.0.2"],"joined":true,"ra_members":[{"node":"alpha@10.0.0.1","voter":true},{"node":"bravo@10.0.0.4","voter":true},{"node":"exec@10.0.0.2","voter":true}],"applied_index":12,"leader":"bravo@10.0.0.4"}}
```

| Member | Type | Presence | Meaning |
|---|---|---|---|
| `members` | array of strings | always | The configured `[directory] members`, as node names. |
| `joined` | boolean | always | This member has joined the cluster. |
| `ra_members` | array of objects | always | The membership in force, each with `node` and `voter`; a member that is catching up is listed with `voter: false`. Empty when the store cannot be asked. |
| `applied_index` | integer | always | The last log index this member has applied. |
| `leader` | string | when known | The cluster's leader. |
| `unavailable` | string | when the store cannot be asked | The store's reason. |

A member the leader removed (a revoked name enrolled again on the same disk) finds
out by itself, resets its store and joins again; until it has, `joined` is `false`
and `unavailable` says that it was removed and is joining again.

When `members` and `ra_members` disagree, `ra_members` is the membership in
force: membership lives in the cluster's log, and `members` only tells a daemon
whom to join and whom to keep connected.

### 3.29 `deployment.status`

Owner-only (a member is refused `forbidden`). Reports which of the nodes the
daemon is configured with (its `[orchestrators.<name>]` and `[executors.<name>]`
tables) its own connection attempts reach, what each reachable node says of itself
when asked, and the executors and pools a session may be placed on
(protocol-change/085). Every statement is as seen from the daemon that answers;
nothing is cached, and each read connects again. The daemon connects to all nodes
at once, each connection bounded at one second and then each ask for the node's
report at 2.6 seconds (a node bounds its own sources at 2.5), and the read as a
whole at four. The answering daemon reports
on itself without a connection. The request body is `{}` or `{"node": <key>}`, and
it needs no epoch.

```json
{"v":2,"id":21,"cmd":"deployment.status","body":{}}
{"v":2,"reply_to":21,"event":"deployment.status","body":{"as_of_ms":1760191331000,"self":"alpha@10.0.0.1","state":"degraded","reasons":[{"node":"exec2@10.0.0.9","reason":"timeout"},{"node":"box@10.0.0.2","reason":"unclean_scope"}],"nodes":[{"node":"alpha@10.0.0.1","name":"alpha@10.0.0.1","roles":["orchestrator","member"],"state":"ok","self":true,"build_version":"0.3.0","build_commit":"b4eeb50c9d1e","uptime_ms":86400000,"orchestrator":{"capacity":8,"occupied":2,"resident":2,"imports":"receiving","moves_in_flight":1}},{"node":"bravo@10.0.0.4","name":"bravo","roles":["orchestrator","member"],"state":"ok"},{"node":"box@10.0.0.2","name":"box","roles":["executor","member"],"state":"degraded","reasons":["unclean_scope"],"build_version":"0.3.0","build_commit":"b4eeb50c9d1e","uptime_ms":3600000,"protocol":3,"executor":{"scopes":{"open":3,"closing":0,"closed_clean":9,"closed_unknown":1},"scope_limit":16,"ledger_bytes":2097152,"ledger_limit":536870912,"unacknowledged":0,"platform":"linux/x86_64","contradiction":null}},{"node":"exec2@10.0.0.9","name":"exec2","roles":["executor"],"state":"down","reason":"timeout"}],"edges":[{"from":"alpha@10.0.0.1","to":"bravo@10.0.0.4","kind":"peer","link":"connected"},{"from":"alpha@10.0.0.1","to":"box@10.0.0.2","kind":"serves","sessions":3,"link":"connected"},{"from":"alpha@10.0.0.1","to":"exec2@10.0.0.9","kind":"serves","sessions":0,"link":"none"},{"from":"alpha@10.0.0.1","to":"bravo@10.0.0.4","kind":"member","voter":true,"leader":true,"link":"connected"},{"from":"alpha@10.0.0.1","to":"box@10.0.0.2","kind":"member","voter":true,"leader":false,"link":"connected"}],"placements":{"executors":[{"name":"box","node":"box@10.0.0.2","state":"degraded","free_scopes":12,"declared":{"platform":"linux/x86_64","enforcement":"enforced","toolchains":["codemode"]}},{"name":"exec2","node":"exec2@10.0.0.9","state":"down","declared":{"toolchains":[]}}],"pools":[{"name":"builders","executors":["box","exec2"],"eligible":["box"]}]},"orchestrators":[{"name":"bravo","node":"bravo@10.0.0.4","state":"ok"}],"directory":{"members":["alpha@10.0.0.1","bravo@10.0.0.4","box@10.0.0.2"],"joined":true,"ra_members":[{"node":"alpha@10.0.0.1","voter":true},{"node":"bravo@10.0.0.4","voter":true},{"node":"box@10.0.0.2","voter":true}],"applied_index":412,"leader":"bravo@10.0.0.4","copy":"current"},"moves":[{"session_id":"0198c0de-0000-7000-8000-000000000001","op":"0198c0de-0000-7000-8000-000000000a01","to":"bravo","phase":"waiting","stalled_ms":240000,"reason":"the receiver did not answer"}]}}
```

| Member | Type | Presence | Meaning |
|---|---|---|---|
| `as_of_ms` | integer | always | The answering daemon's wall clock when the reply was built. |
| `self` | string | always | The answering daemon's node. |
| `state` | string | always | The whole deployment, from the configured nodes (not counting the answering daemon): `ok` when every node is `ok`, `down` only when none answered, and `degraded` otherwise. A node that answered with reasons counts as reachable and not `ok`, so one `degraded` node among `ok` ones makes the deployment `degraded`, and one dead executor among several is a degraded deployment. |
| `reasons` | array | always | One entry for a node that is `down`, with its reason word, and one for each reason of a node that is `degraded`. Each has `node` and a fixed `reason` word. |
| `nodes` | array | always | At most 64 entries: the answering daemon first, then its orchestrators, then its executors, each in table order. |
| `edges` | array | without `node` | Relations. `kind` is `peer` (an orchestrator), `serves` (an orchestrator places sessions on an executor, with `sessions`, the resident and the saved ones) or `member` (a directory member, with `voter` and `leader`, both booleans, describing the node at `to`). `link` is `connected` or `none` and is present only on an edge that touches the answering daemon, the only end whose connection it observes. What another orchestrator serves is its `serves` list in `orchestrators`, which says it once, and not an edge. A `member` edge runs from the answering daemon to each directory member that appears in `nodes`. |
| `placements` | object | without `node` | `executors`, each with `name`, `node`, a `state` (`ready`, `degraded`, `full` or `down`), `free_scopes` when the executor reported, `contradiction` when its census disagrees with what its operator declared, and `declared` (the operator's `platform` and `enforcement` when stated, and `toolchains`); and `pools`, each with `name`, `executors` (those the pool admits, in its trial order) and `eligible` (those neither `down` nor `full`, in the same order). |
| `orchestrators` | array | without `node` | The configured orchestrators, each with `name`, `node`, `state`, and when it reported `imports` (`receiving` or `not_receiving`) and `serves`, the executors it configures, by the answering daemon's name for each, or the node when it has none. |
| `directory` | object | without `node`, on a daemon that is a directory member | The body of `directory.status` (§3.28) and `copy`, `current` when the member's consistent read completed in time and `unconfirmed` when it did not. |
| `omitted`, `more` | array | when the reply was cut | See Size, below. |
| `moves` | array | without `node`, unless omitted | The moves in flight on the answering daemon: `session_id`, `op`, `to` (the destination's name), `phase` (`running` or `waiting`), and `stalled_ms` and `reason` when stalled. A reason is cut to 200 bytes. |
| `ledger` | object | without `node`, on a daemon that runs from a membership ledger | The body of `ledger.status` (§3.30): the daemon's head, its standing, each active member with the head it last reported to this daemon and how long ago, and the last line it refused. At most 64 members. Absent when the ledger does not answer, and then a client treats it as unknown. |
| `distribution` | string | without `node` | `configured` when the answering daemon started distribution under a configured node name, `none` when it has no `[distribution]` table. Without distribution `self` is a name the BEAM made up (`nonode@nohost` or a generated profile name), and the Admin page draws the daemon as "This machine" rather than by that name (protocol-change/085, the addendum of 2026-10-19). A client that does not know the member ignores it, and one that reads a reply without it treats it as `configured`. |
| `host` | string | without `node`, when the daemon could read it | The answering daemon's host name, as `inet:gethostname/0` gives it, read once when the daemon starts; at most 253 bytes. The Admin page titles a standalone daemon's card with it. |
| `spawning` | array | without `node` | The directions of spawning configured with each peer orchestrator, read from the answering daemon's own `[orchestrators.<name>]` rows and `[spawners.<name>]` tables and joined by node, at most 32 entries (issue #1137). A peer with a row comes first, in table order, then a spawner no row names. Each entry has `name` (the peer's key here), `node`, `to_peer` (boolean: the daemon holds an `[orchestrators.<name>]` row for the peer, so it can spawn on it) and `from_peer` (boolean: it holds a `[spawners.<name>]` table for the peer, so the peer can spawn on it). `seed` (`none` or `workspace`) is present with `from_peer`, and `add` is present when only one direction exists and holds the table the operator would add on the answering daemon for the other, such as `[spawners.box]`. The statements are about the answering daemon's configuration and not the peer's, whose own `[spawners.<this daemon>]` decides whether it admits a spawn. Nothing is written and no pairing changes. The member is empty when the daemon has no peers; a client that does not know it ignores it. |

On a daemon that runs from a membership ledger, the configured orchestrators and
executors include the ones the ledger derives (protocol-change/086, phase 2), so
a member enrolled while the daemon runs appears in `nodes` and `placements` on the
next read.

A node carries `node`, `name` (the daemon's key for it, or the node name when it
has none, as for itself), `roles` and `state`. `roles` holds `orchestrator`,
`executor` and `member` (a directory member, as the answering daemon's cluster view
or the node's own report says). `state` is one of:

| State | Meaning | Further members |
|---|---|---|
| `ok` | The daemon connected to the node and received its report, and no reason applies. | The report's members, below. |
| `degraded` | It did, and one or more reasons apply. | `reasons`, an array of the words below, and the report's members. |
| `down` | It did not connect, or connected and received no report, within the bounds. | `reason`, one of `timeout`, `unreachable` and `unavailable`. |

The `down` words are `timeout` (the connection did not settle, or it did and the
report did not arrive in time; a first TLS handshake may outlast the bound and
settle in the background, so the node reads `ok` on the next read), `silent` (the
node connected and no report came at once, because no orchestrator port is
registered there or it ended; it is additive, and a client that does not know it
shows the word),
`unreachable` (refused, or the host could not be reached; a wrong pin and a wrong
certificate read this way) and `unavailable` (the daemon has no distribution, or
the node is not one it pinned). The `degraded` words are fixed:

| Reason | It holds when |
|---|---|
| `unclean_scope` | The executor has a scope that blocks a reopen: closing, or closed with unknown cleanup. Only `loomd executor release` frees its slot. |
| `full` | The executor's open scopes and the scopes that block a reopen are at its limit, so the next attach is refused. |
| `declaration_contradicted` | The executor's census disagrees with its `[executors.<name>]` row. |
| `build_differs` | The node's build version or commit is not the answering daemon's. |
| `protocol_differs` | The executor's wire protocol version is not the answering daemon's. |
| `directory_no_leader` | A directory member cannot name the cluster's leader. |
| `directory_copy_unconfirmed` | A directory member could not confirm that its own copy is current. |
| `directory_quorum_lost` | Fewer of the directory's voters answered the answering daemon than a majority, counting the daemon itself. A voter the daemon did not ask is not counted against it. It is stated of the answering daemon only. |

There are no thresholds below a limit: scope counts and ledger bytes are numbers.

A node that reported adds these members, each optional for a client. They come
from the node's own report, and a client treats an absent one as unknown.

| Member | Meaning |
|---|---|
| `self` | `true` on the answering daemon's own entry. |
| `build_version`, `build_commit` | The node's build. |
| `uptime_ms` | The node's own clock at the answer less its clock at start, never compared with the answering daemon's. |
| `protocol` | An executor's wire protocol version. |
| `orchestrator` | `capacity`, `occupied`, `resident`, `imports` and `moves_in_flight`. |
| `executor` | `scopes` (`open`, `closing`, `closed_clean`, `closed_unknown`), `scope_limit`, `ledger_bytes`, `ledger_limit`, `unacknowledged`, `platform`, and from its latest attach census `enforcement` and `toolchains`, and `contradiction`, `null` or the words saying how the census disagrees with the declaration. |

**Size.** The terminal refuses a frame over 64 KiB, so the daemon encodes the
reply, measures it, and keeps it at or under 60,000 bytes. When the whole reply is
over, it renders again with less. An overview first drops `moves`; then the facts of
each node beyond its scope counts and build, the executors' `declared` and the
`pools`; then `edges`, `placements` and each orchestrator's `serves`. It names what
it dropped in `omitted` (`moves`, `node_facts`, `declared`, `pools`, `edges`,
`placements`, `serves`), and a client that sees a non-empty `omitted` reads one node
with `node` for the rest. A reply for one node cuts each long list to 16 entries,
then to none, and names the lists it cut in `more` (`workspaces`, `unclean`,
`placements`, `moves`). A reply that fits has neither member. A deployment of 64
nodes with long names and 64 moves in flight encodes to under 40,000 bytes at the
last level.

`node` must be a key of the daemon's `[executors]` or `[orchestrators]` tables.
It is looked up in the configuration and never itself connected to: a key the
configuration lacks is `not_found`, and the daemon connects to nobody. A value
that is not shaped like a key is `bad_request`. With `node`, `nodes` holds only
the nodes the key names, and `edges`, `placements`, `orchestrators`, `directory`
and `moves` are absent. The node then carries its long lists: an executor's
`workspaces` (the names of the registered workspaces, never their paths) and
`unclean` (each scope that blocks a reopen, with `session`, `state` of `closing`
or `unknown_cleanup`, and `count`, the children not proven gone, for the latter),
and an orchestrator's `placements` (`executor_node`, `resident`, `saved`) and
`moves`. A daemon built before this command refuses it `bad_request` with the
message `unsupported control command`.

### 3.30 `ledger.append`, `ledger.entries`, `ledger.status` and `ledger.holdings`

Owner-only (a member is refused `forbidden`), and none needs an epoch. They read
and extend the membership ledger of a daemon that runs from one
([protocol-change/086](../protocol-change/086-membership-ledger.md)). A daemon
with no `[distribution] ledger` answers each `not_found`. A frame is 64 KiB in
both directions, so the bounds below are those of one frame.

`ledger.append` takes `{"lines": ["<line>", ...]}`: one to 64 strings of at most
8 KiB each. The daemon offers them to its ledger process in order, through the
acceptance procedure a peer's line goes through, so the command adds no trust
beyond the owner check. It replies `{"applied": 2, "head": {"seq": 9, "id":
"<64 hex>"}}`, where `applied` does not count a line the ledger already held. A
line that fails is refused `ledger_invalid` and the `message` is the step:
`malformed`, `bad_signature`, `fork`, `chain`, `invalid`, `unsupported_format`, or
`gap` for a line more than one past the head. Lines before the failing one stay
applied. A line the file could not take is refused `unavailable`. A request over
64 lines or 8 KiB a line is `bad_request`.

`ledger.entries` takes `{"after": 7, "limit": 64}`: `after` is the sequence number
the caller holds (0 or more) and `limit` a positive integer that the ledger
clamps to 1 through 64. It replies `{"lines": ["<line>", ...], "head_seq": 9}`
with at most 48,000 bytes of lines, so a page may hold fewer than `limit`; the
caller continues from the last line it received.

`ledger.status` takes `{}` and replies

```json
{"v":2,"reply_to":3,"event":"ledger.status","body":{"deployment":"3f9c...","state":"ok","head":{"seq":9,"id":"4c1e..."},"self":{"name":"hub","enrolled":true},"members":[{"name":"hub","node":"hub@10.0.0.1","role":"orchestrator","directory":"none","links":[],"pin":"1c7e...","reported_seq":9,"ms_since_report":0},{"name":"laptop2","node":"loom@laptop2.example.net","role":"orchestrator","directory":"none","links":["hub"],"pin":"9d2f..."}],"last_refusal":null}}
```

`state` is `ok`, `revoked` or `not_enrolled`. `reported_seq` is the newest
sequence number the member reported to the answering daemon and is absent for a
member that has not reported; `ms_since_report` is the answering daemon's own
elapsed time. The daemon reports itself at its own head. `links` is the plan
names the member is linked to and `pin` is the lower-case hexadecimal SHA-256 of
its leaf certificate (the 2026-10-16 addendum to protocol-change/086); a daemon
that predates them omits both. `last_refusal` is `null`
or `{"seq": 7, "step": "fork", "ours": "<hex>", "theirs": "<hex>"}`, where `seq`
is `null` when the line had none and `ours` and `theirs` appear only for a fork.
`loom distribution enroll`, `revoke`, `renew`, `log` and `import` are the clients.

`ledger.holdings` takes `{}`. The daemon asks each orchestrator its pin table lists,
and itself if it is an orchestrator, what its catalogue holds, all at once and within
four seconds, and replies with one entry for each:

```json
{"v":2,"reply_to":4,"event":"ledger.holdings","body":{"orchestrators":[{"name":"hub","node":"hub@10.0.0.1","sessions":3,"placed":[{"node":"box@10.0.0.2","sessions":2}]},{"name":"laptop2","node":"loom@laptop2.example.net"}]}}
```

`sessions` is the number of sessions the orchestrator owns: its active registrations
whose custody is not `moved`, so a session handed to another orchestrator and an
archived session are not counted. `placed` says how many of them are placed on each
executor the orchestrator lists, by the executor's node, at most 64 entries. An entry
with no `sessions` is an orchestrator that did not answer: it was unreachable, ran no
port, answered late or could not read its catalogue. A client must read that as
unknown and never as none. A catalogue longer than 20,000 sessions, and one with sessions
placed on more than 64 executors, answer as an orchestrator that did not answer, because
a count cut short would read as the whole. An orchestrator answers any pinned peer, and the
answer reveals two counts and executor nodes, no session identity. `loom distribution
revoke` is the client: it refuses while the member owns sessions or has sessions
placed on it, or cannot be told, unless `--force`.

### 3.31 `sessions.elsewhere`

Owner-only (a member is refused `forbidden`, before anything is dialled). Lists the
sessions the daemon's other orchestrators hold, a page of each, so that an owner
who runs several orchestrators can find a session that is not in this daemon's
`sessions.list` (protocol-change/085). It needs no epoch. The request body is `{}`
for the first page of every group, or `{"orchestrator": <key>, "after": <session
id>}` for one group's next page, where `after` is the identity of the last row of
that group's previous page and `orchestrator` alone is that group's first page. `after`
without `orchestrator` is `bad_request`, because identities are not ordered across
orchestrators and there is no cursor across groups.

`orchestrator` is a key of the daemon's `[orchestrators.<name>]` table. The key is
looked up in the configuration before any connection is made, and a key the
configuration lacks is `not_found` and connects to nobody; a value that is not shaped
like a key, such as a node name, is `bad_request`. The daemon connects to the
orchestrators it asks at once, each connection bounded at one second and each ask at
one second more, and the whole read at three seconds. It asks each for at most 20 rows.

```json
{"v":2,"id":22,"cmd":"sessions.elsewhere","body":{}}
{"v":2,"reply_to":22,"event":"sessions.elsewhere","body":{"orchestrators":[{"name":"bravo","node":"bravo@10.0.0.4","state":"answered","address":"ws://10.0.0.4:7000","more":false,"sessions":[{"session_id":"0198c1aa-0000-7000-8000-000000000002","workspace":"/src/loom","name":"docs pass","created_at":1756000100000,"status":{"state":"saved"},"executor":"box","executor_node":"box@10.0.0.9"}]},{"name":"laptop","node":"laptop@10.0.0.7","state":"silent","more":false,"sessions":[]}]}}
```

| Member | Type | Presence | Meaning |
|---|---|---|---|
| `orchestrators` | array | always | One entry for each orchestrator asked, in table order. A daemon with no other orchestrators answers an empty array. |
| `name`, `node` | string | always | The orchestrator's key in the answering daemon's configuration, and its node. |
| `state` | string | always | `answered` when a page arrived, and `silent` when none did: the daemon could not connect, the orchestrator did not answer in time, or its catalogue could not be read. Silent is never the same as having no sessions. An orchestrator with none answers an empty page. |
| `address` | string | when configured | The control address the answering daemon's configuration holds for the orchestrator, as `not_owner` carries it. |
| `more` | boolean | always | Whether rows follow the ones shown. The next page is asked with the key and the identity of the last row shown. A silent group has `false`. |
| `sessions` | array | always | The rows, in identity order. A silent group has none. |

A row has the members of a `sessions.list` record (§3.4) in the same meaning, and one
more, `executor_node`. A row's `executor` is a key of the *answering orchestrator's*
`[executors]` table, and two orchestrators need not call one executor by one name, so
`executor_node` gives the executor's node, from that orchestrator's table, when it lists
the executor. It is optional, as `executor` and `pool` are.

An orchestrator lists the sessions its catalogue would list to its own owner and leaves
out archived sessions and every session whose custody is `moving` or `moved`, so no
identity is listed by two orchestrators. Rows show the answering machine's workspace
paths to the asking owner, who is the same operator.

The reply is kept at or under 60,000 bytes, the bound `sessions.list` uses. When the
rows would pass it the daemon removes the last row of whichever group has the most rows,
one at a time, so a group of long names does not leave the others empty, and a group that
lost a row has `more: true`. An older daemon answers the command `bad_request` with
`unsupported control command`, and a client hides the view. `loom sessions list` ends
with this reply as a section (`--local` leaves it out), and `loom sessions elsewhere`
prints it, as text or, with `--json`, as the daemon sent it.

---

### 3.32 `projects.*`

Project mode's control commands (protocol-change/106, design note
`docs/design-notes/project-mode.md`) and what makes a project a place to work
(protocol-change/138). All but `projects.relay`, `projects.relay_outbox` and `projects.relay_outcome` are owner-only, and a daemon that
started no project table answers every one `not_found`. A reply carries the
engine's own spelling of a stage, and a client displays it and never derives it.

| Command | Read | Body fields | Reply event |
|---|---|---|---|
| `projects.create` | no | `workspace` (string, required), `name` (string, required), `profile` (a `[profiles.<name>]` name, optional) | `projects.create` |
| `projects.list` | yes | `state` (`active` or `archived`, optional, `active` by default) | `projects.list` |
| `projects.get` | yes | `project` (string, required) | `projects.get` |
| `projects.update` | no | `project` (string), `revision` (integer, required), and any of `name` (at most 256 bytes), `description` (at most 2048), `instructions` (at most 16384), `routing_note` (at most 500) | `projects.update` |
| `projects.archive` | no | `project` (string, required) | `projects.archive` |
| `projects.restore` | no | `project` (string, required) | `projects.restore` |
| `projects.add_session` | no | `project`, `session` (strings, required) | `projects.add_session` |
| `projects.remove_session` | no | `project`, `session` (strings, required) | `projects.remove_session` |
| `projects.files` | yes | `project` (string, required), `after` (string, optional) | `projects.files` |
| `projects.file_versions` | yes | `project`, `name` (strings, required) | `projects.file_versions` |
| `projects.pin_file` | no | `project`, `name` (strings), `pinned` (boolean), all required | `projects.pin_file` |
| `projects.remove_file` | no | `project`, `name` (strings, required) | `projects.remove_file` |
| `projects.restore_file` | no | `project` (string), `version` (integer), both required | `projects.restore_file` |
| `projects.clear_file_history` | no | `project` (string, required) | `projects.clear_file_history` |
| `projects.board` | yes | `project` (string, required), `page` (integer, optional, zero-based) | `projects.board` |
| `projects.conversation` | yes | `project` (string, required), `before` (positive integer or `null`, optional) | `projects.conversation` |
| `projects.post` | no | `project`, `request_id` (at most 64 of letters, digits, `_`, `-`, `.`), `text` (string, required) | `projects.post` |
| `projects.react` | yes | `project`, `target`, `emoji` (strings, required), `action` (`add` or `remove`) | `projects.react` |
| `projects.relay` | no | `project`, `source`, `request_id`, `thread`, `sender`, `text` (strings), `addressed` (boolean), all required, and `post` and `proof` (strings, optional) | `projects.relay` |
| `projects.relay_outbox` | no | `project`, `source`, `after` (strings, all required, `after` may be empty) | `projects.relay_outbox` |
| `projects.relay_outcome` | no | `project`, `source`, `post`, `outcome` (strings, required), `reason`, `by` (strings, optional) | `projects.relay_outcome` |
| `projects.stop` | no | `project`, `ticket` (strings, required) | `projects.stop` |
| `projects.close` | no | `project`, `ticket` (strings, required) | `projects.close` |
| `projects.ticket` | yes | `project`, `ticket` (strings, required) | `projects.ticket` |
| `projects.answer` | no | `project`, `ticket` (strings), `seq` (integer, required), `text` (string, required, at most 32768 bytes) | `projects.answer` |
| `projects.retry` | no | `project`, `ticket` (strings, required) | `projects.retry` |
| `projects.requeue` | no | `project`, `trigger` (strings, required) | `projects.requeue` |
| `projects.settings` | yes | `project` (string, required) | `projects.settings` |
| `projects.set_settings` | no | `project` (string), `revision` (integer, required), `changes` (array of at most five `{key, value}`), `publish_to` (string, optional) | `projects.set_settings` |
| `projects.propose` | yes | `project` (string, required) | `projects.propose` |
| `projects.publish` | no | `project`, `ticket` (strings, required) | `projects.publish` |
| `projects.land` | no | `project`, `ticket` (strings, required) | `projects.land` |
| `projects.settle_reply` | no | `project`, `key` (strings, required), `ruling` (`send` or `discard`) | `projects.settle_reply` |
| `projects.drop_note` | no | `project`, `note` (strings, required) | `projects.drop_note` |
| `projects.reminders` | yes | `project` (string, required), `after` (string, optional) | `projects.reminders` |
| `projects.set_reminder` | no | `project`, `text` (strings, required), `in_minutes` (integer, required), `every_hours` (integer, optional) | `projects.set_reminder` |
| `projects.drop_reminder` | no | `project`, `reminder` (strings, required) | `projects.drop_reminder` |
| `projects.settle_proposal` | no | `project`, `proposal` (strings, required), `ruling` (`approve` or `decline`) | `projects.settle_proposal` |
| `projects.routines` | yes | `project` (string, required) | `projects.routines` |
| `projects.routine` | yes | `project`, `routine` (strings, required) | `projects.routine` |
| `projects.create_routine` | no | `project`, `name`, `program` (strings, required), `every_minutes` (integer, required), `within_minutes` (integer, optional), `hosts` (array of strings, optional), `agents` (boolean, optional) | `projects.create_routine` |
| `projects.settle_routine` | no | `project`, `routine` (strings, required), `ruling` (`approve` or `decline`) | `projects.settle_routine` |
| `projects.drop_routine` | no | `project`, `routine` (strings, required) | `projects.drop_routine` |
| `projects.lookups` | yes | `project` (string, required), `tool` (string, optional) | `projects.lookups` |
| `projects.accept_lookup` | no | `project`, `tool`, `digest` (strings, required) | `projects.accept_lookup` |
| `projects.set_mode` | no | `project`, `rule` (strings, required), `mode` (`off`, `observe`, `auto` or `limited`) | `projects.set_mode` |
| `projects.labels` | yes | `project`, `rule` (strings, required) | `projects.labels` |
| `projects.label` | no | `project`, `trigger` (strings, required), `label` (`accept` or `reject`) | `projects.label` |
| `projects.verdict` | no | `project`, `rule` (strings, required), `lane` (`replay` or `live`, optional, `replay` by default), `router` (`model` or `jev`, optional, the daemon's `[project] router` by default) | `projects.verdict` |

```json
{"v":2,"id":9,"cmd":"projects.create","body":{"workspace":"/src/loom","name":"loom"}}
```

`projects.create` replies `{"project","workspace","router_session","state","profile"}`. `profile` is
the model profile the project is on, or `null` for the `[roles]` default: its router was registered on
it, and its workers start on it unless their agent names another. A name the configuration does not
define is `unknown_profile`, and a configuration that cannot be read is `unusable_configuration`, both
in the words `sessions.create` uses, with nothing made. A project that already exists keeps its own
profile and answers that one, and a daemon from before the member sends none, so a client that asked
for a profile compares the two. The owner changes it with `profile_set` on the router's session. The project
id is a function of the canonical workspace, so creating twice answers the first
project. An archived one is answered too, with `state` `archived`, and is not started: only `projects.restore`
brings it back. `projects.list` replies `{"projects":[{"id","name","description","state",
"running","workspace","router_session","created_ms","session_count","needs_person",
"counts":{"<stage>":n}}]}`, a row for every project in the state, whether or not it
is running. `session_count` is always sent. `needs_person` is how many tickets wait
on a person by the engine's own rule. For a project that is not running it is zero and
`counts` is empty. `projects.board` replies `{"project","revision","page",
"total","tickets":[...],"replies":[...],"unrouted":[...]}` with at most 20 tickets a page,
needs-a-person first, and `revision` is the project ledger's newest sequence number.
A ticket is the record of protocol-change/106, `{id, project, title, stage, session,
mandate, check, review, failure, actions, opened_ms, question, kept_worktrees, pull_request, ended}`, where `opened_ms` is when
the ticket's opening message arrived in Unix milliseconds, or `null` when the engine no
longer holds that message (a client shows an age from it and never from when it first
saw the ticket), where `stage` is one of
`person/delivery`, `person/answer`, `person/review`, `person/blocked`,
`person/failed`, `queued`, `idle`, `working` or `ended/<outcome>`, `check` is `null` until the
host's check has judged the head and then `{commit, outcome}` with `outcome` one of `passed`,
`failed` or `overridden` (a person published past the check), `review` is `null` or the host's
sentence for why a ticket waits for a person although its work may be done (no check is
configured, the check gave no result, publishing is off, the branch could not be published, the host
repository would not take the worker's commit in, the worker made no commit, its clone holds changes that no commit has, or the change touched a protected path), and `question` is `null` or `{seq, text, options}`.
`failure` is `null`, or the host's sentence for why a worker's session was given up on before it
reported anything (it did not start after five attempts); the stage is then `person/failed`, and a
retry or a person's message clears it. `actions` lists what a person can do with the ticket now,
from `answer`, `close`, `retry`, `publish` and `stop`, in that order. It is the engine's own rule: an
action is listed exactly when its command would be accepted and would change the ticket, so a client
shows a control for each word listed and derives none from the stage. `publish` is also dropped while
`[project].publish` is `off`, and `retry` is not listed for a ticket that has a session or is already
waiting for one. A client ignores a word it does not know.
`kept_worktrees` is a list, empty unless a worker's clone stayed after its ticket
ended because it held changes, or refs naming objects the host repository had not taken
in, and then each entry is `{seq, path, reason}`. The clone is the worker's, so its
configuration and hooks are the worker's: a person should fetch from the ticket's refs
(`refs/tickets/<ticket>/<commit>`) in the project's `host.git` and not run Git inside the clone. `replies`
holds the router's queued replies on page zero. `unrouted` holds, on page zero, the messages the
router was offered three times and decided nothing about, each `{trigger, source, actor, text,
reason, at_ms}` with `text` cut at 2000 characters; they are never offered again until a person
sends `projects.requeue` for the `trigger`. An explicit message that ends here is not lost: it is
this record. `projects.post` replies
`{"trigger","repeated"}`; posting a `request_id` again changes nothing and answers
`repeated: true`. Errors: `not_found` (no such project), `bad_request` (a refused
post or stop), `forbidden` (a member principal), `unavailable`.

`projects.relay` (protocol-change/156) brings in a message that somebody else wrote. A post is the
owner speaking, and this is a program saying who spoke:

```json
{"v":2,"id":10,"cmd":"projects.relay","body":{"project":"p-0123456789ab","source":"room",
 "request_id":"8841","thread":"general","sender":"ada","addressed":true,"text":"fix the parser"}}
```

`source` is the `name` of a `[[project.source]]` of the kind `relay` that is bound to this project's
workspace. `request_id` is the relay's id for the message and `thread` its id for the conversation,
each 1 to 64 letters, digits and hyphens. `sender` is at most 64 letters, digits and `-_.[]`, and not
`owner`. The table's lists give it its class, which is never the owner's, whoever delivers.
`addressed` says whether the message was said to the agent. `text` is at most 32768 bytes. The reply
is `{"trigger","repeated"}`. A relay sends the same `request_id` again until it is answered: a
message the project has is `repeated: true`, and the text sent with it is dropped.

`proof` is at most 49152 bytes of whatever the relay has to show that `sender` wrote the message.
The daemon hands it to the program in the table's `checker` and does not read it
(protocol-change/163). A message that program does not find to be the sender's is taken under the
name with a `?` before it, and the reply does not say so. If the program gives no answer in ten
seconds the relay is answered `unavailable`.

The owner may deliver, and so may the one member that the table's `principal` names. Any other
member is answered `forbidden`, also for a project or a relay that does not exist. The owner is
answered `not_found` for a project and `bad_request` in words for a relay. `bad_request` also names a
field that is not well formed, and sending it again changes nothing. `unavailable` means to send it
again.

`projects.relay_outbox` (protocol-change/157) is the way back. Whoever may deliver for a relay reads
what the project has for its room, oldest first:

```json
{"v":2,"id":11,"cmd":"projects.relay_outbox","body":{"project":"p-0123456789ab","source":"room","after":"418-0"}}
```

```json
{"items":[
  {"id":"431-0","kind":"progress","request_id":"8841","thread":"general","at_ms":1793613000000,
   "step":"opened","ticket":"t-r_7e_room_7e_8841","outcome":null},
  {"id":"440-0","kind":"reply","request_id":"8841","thread":"general","at_ms":1793613060000,
   "purpose":"clarify","text":"Which parser?"}],
 "more":false}
```

`after` is the `id` of the last item the relay has stored, or `""` when it has stored none. It gets
what is after that item, and the project forgets everything up to it. So a relay stores a page and the
last id together, posts from what it stored, and asks again. An item keeps its id until it is
confirmed, and one it has not confirmed comes again. Sending an old `after` again does no harm. An id
is opaque to a relay. A page holds at most 50 items, and `more` says that there are others. There is
no wait: a relay polls, and a poll that confirms nothing new writes nothing.

`request_id` and `thread` are the relay's own. A `progress` item is the project's word about a message,
and no model wrote it. Its `step` is

- `opened`: the message became the ticket `ticket`.
- `joined`: it was added to the ticket.
- `declined`: it will not be worked on. `ticket` is null. The owner can have it looked at again, and
  then another step follows.
- `answered`: the router answered it and opened no work (protocol-change/158). It follows the answer,
  once that is sent. If the owner discards the answer the step is `declined`. `ticket` is null.
- `stopped`: it stopped the ticket.
- `ended`: the ticket is over, and `outcome` is `done` when its work was merged and `closed`
  otherwise. `outcome` is null on every other step.
- `reopened`: a ticket that had ended is worked on again.

Progress is given for a message that was `addressed`, and for one that opened a ticket without being. A
`reply` is the router's text, with `acknowledge`, `clarify`, `decline` or `answer` as its `purpose`. An
`answer` settles the message, and is given only where the relay's table has a `share`
(protocol-change/158). A relay passes over a `step` or a `purpose` it does not know. A reply waits for
`projects.settle_reply` first, unless the relay's table has `replies = "allowed"`. Its text encodes to
at most 16384 bytes. A stranger's message may have shaped it, so a relay posts it as plain text.

A `post` item is about no message (protocol-change/160). The router opens a thread with it, or hands
work to an agent. `request_id` and `thread` are null:

```json
{"id":"452-0","kind":"post","request_id":null,"thread":null,"at_ms":1793613120000,
 "post":"p-1793613119000-451","purpose":"handoff","to":"build-agent","title":"Look at CI",
 "text":"It is red on main.","about":"8841"}
```

`post` names it for good, and the relay posts it once under that name. `purpose` is `thread` or
`handoff`. `to` is a name on the table's lists, and null for a thread that is for the whole room.
`about` is the `request_id` of the message that led to it, or null. `title` is one line of at most 120
characters, and `text` at most 4000. A model wrote both. It is given only where the relay's table has
`starts`, and with `held` only once the owner has sent it.

With the `purpose` `team` it asks for a team (protocol-change/166). `to` is null, and there are two
more fields: `hours`, how long it is wanted, and `members`, 1 to 8 of `{part, job, tokens}`. The relay
finds a name and keys for each and has the owner asked in the room. It is given only where the table
has `team_size`.

`projects.relay_outcome` says what became of one: `posted`, `accepted`, `done`, `closed`, `declined`,
or `refused` with a `reason` of `limit`, `waiting`, `paused`, `unknown_name` or `not_allowed`. `by` is
who did it. The reply is `{"post","taken"}`, where `taken` is `recorded`, `repeated` for what the
project knew already, or `unknown` for a start it never gave this relay or has forgotten. A relay
goes on after each of them, and sends a report again only when it was not answered. The errors are
those of `projects.relay`.

A message in the thread of a `post` item carries its id as `post` in `projects.relay`. From the one in
`to` it then counts as addressed.

`projects.bring_team` (protocol-change/166) brings a team that the owner signed for:

```json
{"v":2,"id":12,"cmd":"projects.bring_team","body":{"project":"p-0123456789ab","source":"room",
 "team":"<64 hexadecimal digits>","proposer":"ada-bot","until_ms":1793700000000,
 "members":[{"name":"ada-bot-docs-7f3a","job":"Write the release notes.","tokens":5000000}],
 "proof":"<what the checker reads>"}}
```

`team` is the room's digest of what was signed, and names the team for good. `proposer` is the
`account` of the relay's table, and each name begins with it and a hyphen. `until_ms` is at most 31
days ahead, a `job` is at most 4000 bytes, and there are at most `team_size` members. The program in
`checker` is asked about the whole list, and `bad_request` answers one that it does not find signed.
The reply is the team as it stands:

```json
{"team":"<the same>","source":"room","proposer":"ada-bot","until_ms":1793700000000,"stage":"going",
 "members":[{"name":"ada-bot-docs-7f3a","tokens":5000000,"work":"working",
  "project":"p-89abcdef0123","source":"team-0123456789ab-0"}]}
```

`stage` is `going`, `ending` or `ended`. `work` is `unmade`, `working`, `spent` when the tokens are
used, or `stopped`. The members are made after the answer, so a relay sends the command again
until each is `working`, and then delivers to that member's `project` and `source`. A repeat makes
nothing twice, and a team that is over is answered as `ended` and never made again.

`projects.end_team` has `project`, `source` and `team`, and ends it for good, with whatever its
members are at. The answer means that this is on disk, and stopping them follows. One that was never
brought is ended as well, so a list that comes later makes nobody. Both commands may be used by whoever
may deliver for the relay, with the errors of `projects.relay`. `projects.teams` has `project`, is the
owner's, and replies `{project, teams}`, at most 50, the one that ends last first.

A relay's item is dropped unread after thirty days, and beyond the newest 1000. The errors are those of
`projects.relay`. `bad_request` also answers an `after` that is not an id, and one this project never
gave out, which means that its ledger is not the one the relay read before.

`projects.get`, `projects.update`, `projects.archive` and `projects.restore` reply the
project's record: the members of a list row but `needs_person` and `counts`, and
`instructions`, `routing_note`, `decision_service`, `revision` and `sessions`, the newest 200
member sessions as `{session, added_ms}`. `routing_note` is what the owner says belongs in the
project. The router reads it, and `decision_service` says where else it goes with the messages it
is about: `null` when `[project] router` is `"model"` and the router decides alone, `"hosted"`
when Jev's service is asked first, and `"local"` when a service on the daemon's own machine is. It is the daemon's configuration, so it is the same for every
project, an archived one too, and it does not say that there is a key or that the service answers.
A client labels the note by it.
One command goes past it: `projects.verdict` with `router` `"jev"` sends the labelled messages
and the note to the service `[jev]` names, also when this is `null`. `projects.update` changes the fields it is sent; an empty
`description`, `instructions` or `routing_note` clears it, and a `revision` that is not the one in force is
`conflict` and writes nothing. Instructions are carried in the prompt of every session of the
project that starts afterwards. `projects.archive` is `bad_request`, in words, while a ticket is
being worked; otherwise it stops the project's actor and router and leaves its members as they
are. A project whose actor is down is judged by its ledger, and one whose ledger can't be read,
or whose actor can't be started, is archived all the same. Archiving an archived project replies
its record and starts nothing. `projects.add_session` moves an ordinary session into an active project, out of any other,
and is `bad_request` for a router or a worker. `projects.remove_session` is `not_found` for a
session that is not a member of that project. Both reply `{project, session}`.

The six file commands work on the project's shared files (protocol-change/151). `projects.files`
replies `{project, revision, files, next, usage}`, at most 50 files by name, and `next` is the name to
send as `after`, or `null`. A full page may be the last one. A file is `{name, pinned, version, digest,
size, saved_ms, saved_by}`, where `version` is a number that is never used twice in the project,
`digest` is the SHA-256 of the contents in hexadecimal, and `saved_by` is `{part, session, ticket}` with
`part` one of `owner`, `router`, `worker` or `member` and the others `null` when it has none.
`usage` is `{stored, current, files, versions, limit, file_limit}`: the bytes on disk with old versions,
the bytes of the current files, the two counts, and the most bytes the project and one file may take.
`projects.file_versions` replies `{project, name, versions}`, newest first, each a file's members with
`ended_ms`, when the name stopped standing for it, in place of `name` and `pinned`; `null` is the
current one. `projects.pin_file` and `projects.remove_file` reply `{project, name}`.
`projects.restore_file` makes an old version current again under its own name, as a new version by the
old one's author, and replies `{project, version, outcome}` with `outcome` `added`, `replaced` or `unchanged`.
`projects.clear_file_history` forgets every old version now and replies `{project, usage}`. A write to an
archived project's files is `conflict`.

Contents go over HTTP with the owner's credential as a bearer. `PUT /v2/projects/<id>/files?name=<name>`
needs a `content-length`, saves the body and answers `{project, name, version, outcome}`.
`GET /v2/projects/<id>/files/<version>` answers the bytes as an attachment, with the digest in
`x-loom-digest`. A refusal of either is `{error, message}` under 400, 404, 409 or 503, where
`error` is the control code. Without a credential the answer is 401, and for a member principal 403. The
text of a file is a thread's words as often as the owner's, so a client draws it as untrusted text and
says who saved it.

```json
{"v":2,"id":10,"cmd":"projects.ticket","body":{"project":"p1","ticket":"t-a"}}
{"v":2,"event":"projects.ticket","reply_to":10,"body":{
  "project":"p1","revision":14,
  "ticket":{"id":"t-a","project":"p1","title":"fix a","stage":"person/answer",
    "session":"s_01","mandate":{"strength":"explicit","via":"composer",
    "source":"composer","actor":"owner","policy_version":"v1"},"check":null,
    "opened_ms":1761993600000,"question":{"seq":9,"text":"which database?","options":[]},
    "pull_request":null,"ended":null},
  "assignments":[{"seq":1,"session":"s_01","status":"running"}],
  "inputs":[{"trigger":"tr-1","delivery":"delivered","source":"composer",
    "actor":"owner","text":"fix a"}]}}
{"v":2,"id":11,"cmd":"projects.answer","body":{"project":"p1","ticket":"t-a","seq":9,"text":"sqlite"}}
{"v":2,"event":"projects.answer","reply_to":11,"body":{"ticket":"t-a","seq":9}}
{"v":2,"id":14,"cmd":"projects.close","body":{"project":"p1","ticket":"t-a"}}
{"v":2,"event":"projects.close","reply_to":14,"body":{"ticket":"t-a"}}
{"v":2,"id":12,"cmd":"projects.retry","body":{"project":"p1","ticket":"t-a"}}
{"v":2,"event":"projects.retry","reply_to":12,"body":{"ticket":"t-a"}}
{"v":2,"id":13,"cmd":"projects.requeue","body":{"project":"p1","trigger":"tr-1"}}
{"v":2,"event":"projects.requeue","reply_to":13,"body":{"trigger":"tr-1"}}
```

`projects.ticket` replies the ticket record, its `assignments` newest first as
`{seq, session, status}` (`status` is `pending`, `running`, `done/exited` or
`done/crashed` or `done/rested`, and `session` is `null` until the host binds one), and its `inputs`:
the messages on the ticket's opening thread, oldest first and at most the newest 20, each
`{trigger, delivery, source, actor, text}`. `delivery` is `delivered`, `waiting` (queued for
a session), `failed` (never reached the worker) or `recorded` (the gate did not admit it).
`source`, `actor` and `text` are absent when the ledger holds no text for that message, and
`text` is cut at 2000 characters. All three are external text and are drawn as text. `revision`
is the ledger's newest sequence number, as on the board. `projects.answer` echoes the question's
`seq` from the ticket's `question`; an answer whose `seq` is not the ticket's open question is
refused `conflict` and records nothing, and a client says the question changed. The answer's
text is stored in the project ledger beside the `Answered` event, and it is delivered to the
ticket's worker as a trigger keyed by the ticket and the question, with the source `owner` and
the principal as the actor, waking the worker if it is idle. A ticket with no live session keeps
the answer pending, and it goes to the next assignment's worker first. The reply means the answer
was accepted and queued, not that the worker has read it. `projects.retry` and `projects.requeue`
reply an echo, and the engine's refusal of either (a ticket that has a live worker, a message that
is not waiting) is `bad_request`. `projects.ticket` is a read; the other three are not. An unknown
project or ticket is `not_found` for all four.

`projects.set_mode` sets the mode of one configured rule of a GitHub source and replies
`{rule, mode}`. The mode survives a restart. An unknown rule and an unknown mode word are refused
`bad_request`. So is `auto` without a current passing verdict for that source and rule, and the
refusal's `message` is a sentence, not the generic "request refused": it says whether no verdict was
recorded, the latest one failed, or a passing one went stale, which of the policy version, the router
prompt and the router model changed, and how many of the thirty labels a verdict needs the rule has.
On page zero `projects.board` also carries `would_have_done`, the
newest 50 inferred messages that an `observe` rule recorded as work it would have done and did not,
each `{trigger, source, actor, rule, text, link, at_ms}` (`link` is the issue, pull request or checks
page, or `null`, and `text` is external), `decisions`, the newest 20 routing decisions, each `{trigger, decision, at_ms, decider, ..}` where `decision` is `accepted`, `attached`, `resumed`, `ignored`, `answered` or `would_accept`, `decider` is `model` or `jev`, a Jev decision adds `service` (`hosted`, or `local` for the service on the daemon's machine), `model`, `probability` (basis points, or `null`), `reason` (why an `ignored` was declined, `off_topic` or `nothing_to_do`, else `null`) and `agent`, and a model decision adds `fallback`, the reason Jev left the trigger or `null`, and `sources`, one record per configured source,
`{source, interval_s, last_poll_ms, next_poll_ms, note, shed, rules:[{name, mode, verdict}]}`. `verdict`
is `{state, words, labelled, needed, lane}`: `state` is `none`, `failing`, `stale` or `current`, `words`
is a sentence saying what a passing verdict claims or what is missing, `labelled` is the triggers of
that rule a person has labelled, `needed` is the thirty a verdict asks for, and `lane` is `replay`,
`live` or `null`. `note` is empty
when the last pass ran clean and otherwise says what it could not read or when a rate limit ends. `shed`
counts triggers that overload shed, which a person can queue again with `projects.requeue`.

`projects.board` also carries `router`, `{phase, queued, offered}`, on every page (`phase` is `idle` or
`busy`, `queued` the candidates waiting to be offered and `offered` those the router holds). A client that
predates the field ignores it, and one that finds it absent treats the router's state as unknown. The
`decisions` above are what the web view's project page lists.

Page zero carries `overlaps` too (protocol-change/140), the open tickets that change the same files:
`{pairs, total, unread}`, where each of at most ten `pairs` is `{tickets:[{id, title}, {id, title}],
files, file_count, merge}`. `merge` is `clean`, `conflict` or `unknown`, and pairs that conflict come
first. `files` names at most three of the `file_count` paths both change, each at most 80 characters and
external text. `unread` counts the tickets whose commit could not be compared. The daemon compares beside
its ledger, so `overlaps` changes with no change of `revision`, and a client takes it from every read. It
is `null` on later pages and absent from a daemon that predates it.

`projects.conversation` is what the owner and the project's router said to each other, with what
became of the tickets between.

```json
{"v":2,"id":11,"cmd":"projects.conversation","body":{"project":"p1","before":90}}
{"v":2,"event":"projects.conversation","reply_to":11,"body":{
  "project":"p1","revision":91,"next":41,"entries":[
    {"kind":"post","seq":41,"at_ms":1767312000000,"trigger":"r-7","outcome":"answered",
     "ticket":null,"text":"what is left before we can release?","truncated":false},
    {"kind":"answer","seq":43,"at_ms":1767312009000,"trigger":"r-7",
     "text":"One ticket waits for your review.","truncated":false},
    {"kind":"ticket","seq":88,"at_ms":1767312600000,"ticket":"t-r-5",
     "title":"Fix the flaky sweep","change":"needs_person","stage":"person/review"},
    {"kind":"message","seq":93,"at_ms":1767312700000,"id":"say-93","ticket":"t-r-5",
     "title":"Fix the flaky sweep","asks":true,"open":true,"options":["Ship it","Wait"],
     "text":"Shall this go out before the release?","truncated":false}]}}
```

`entries` are oldest first, each with its `seq`, the ledger's sequence number, and `at_ms`. A page is
the newest entries whose `seq` is below `before`, or the newest of all without it, at most 50 and at
most 48,000 encoded bytes. `next` is what to send as `before` for the page above, or `null` when this
page holds the start. `revision` is the ledger's newest sequence number, as on the board, so a client
that sees it move reads the newest page again. An entry does not change once written, except a
`post`, whose `outcome` and `ticket` are read as they are now, and a `message`, whose `open` and
`title` are.

- A `post` is a message the owner sent with `projects.post`. `outcome` is `waiting` (the router has not
  decided), `answered`, `ticket` (it opened, joined or reopened `ticket`), `stopped` (it stopped
  `ticket`), `ignored`, or `unrouted` (the router was offered it several times and decided nothing).
  `projects.requeue` with the `trigger` gives a post that was answered, ignored or left unrouted back to
  the router, and the post then reads `waiting`. What the owner types into a worker's own session is
  not a post.
- An `answer` is a reply of the router's to the post that `trigger` names. A post can have more than one,
  and one that was acknowledged or asked about still has an outcome of its own.
- A `ticket` entry says that a ticket came to need a person for a reason it did not have before, or ended:
  `change` is `needs_person` or `ended`, and `stage` is the stage it came to. The daemon writes it, and
  `title` may be text a stranger wrote.
- A `message` is one the router wrote to the owner without being written to (protocol-change/146).
  `ticket` and `title` are `null` for one about no ticket. `asks` is true for a question, and `open`
  while it has no answer: the owner's next `projects.post` answers it, whatever it says. `options` are
  answers the router suggests, at most four, and a client sends the chosen one's words as a post. An
  open question adds one to the project's count of things that need a person, and its text is the
  board's `router.asking`, which is `null` when there is none.

An entry that has reactions carries `reactions`: `[{"emoji":"👀","by":["router"]}]`, in the order each
emoji first appeared. `by` holds `owner`, `router`, or a ticket's id for that ticket's worker. The field
is absent where there are none, and a ticket entry never has one.

`projects.react` adds or removes the owner's emoji (protocol-change/152). `target` is `line:<seq>` for a
`post`, `answer` or `message` entry, or `thread:<ticket>:<seq>` for what a ticket's worker said, where
`seq` is the session record. `emoji` is one emoji, at most 40 bytes. The command replies
`{"target":"line:41"}`, is a no-op when the mark is already as asked, and is `bad_request` in words for a
target that names no message, a text that is not one emoji, or a message that already has twelve
different ones. A reaction is not a message: no model reads it and no ticket opens. `projects.ticket`
carries `reactions` (`[{"seq":7,"reactions":[...]}]`, the worker's messages that have them) and each
input carries `line`, its `line:` target's number, with `reactions` when it has any.

A client leaves out an entry whose `kind` it does not know. `text` is external text and so is an answer, because the router has read what strangers wrote: draw it
as untrusted text, fetch no image in it and open no link without a click. `truncated` is true for a text
too long for a page, which is cut. A post leaves the conversation with its answers thirty days after it
settles, and a ticket's entries leave with the ticket. The command is owner-only and a read. An unknown
project and an archived one are `not_found`.

`projects.close` records that the owner accepted a ticket's work. It is not a stop. A stop
withdraws the ticket's mandate, so the ticket can never resume; a close ends the ticket as
`ended/closed`, stops its session, frees its slot and keeps the mandate, so a later message that
the router resumes the ticket with reopens it. It replies an echo, and is refused `bad_request` for
a ticket that already ended or that a person stopped, and `not_found` for an unknown project or
ticket. A worker whose work waits for a person is idle, so its assignment ends as `done/rested`
and frees its slot while the session and its clone stay; a message to the ticket starts a new
assignment in the same session.

Three owner-only commands produce the verdict that `auto` needs. `projects.labels`
(`{project, rule}`, a read) replies `{rule, labelled, needed, triggers}` where `triggers` are up to
twenty recorded triggers of that rule that no one has labelled yet, newest first, each
`{trigger, actor, text, recorded, at_ms}`; `recorded` is `took` (the project took the trigger on, or an
`observe` rule recorded that it would have), `declined` (the router ignored it) or `not_asked`, and
`text` is external. `projects.label` (`{project, trigger, label}` with `label` `accept` or `reject`)
replies `{trigger, label}`. The label is an event of the project ledger and survives a restart, a later
label of a trigger replaces the earlier, and a trigger no rule matched or the project does not hold is
refused `bad_request`. `projects.verdict` (`{project, rule, lane, router}` with `lane` `replay` by default and `router` the daemon's by default; `router` `jev` measures Jev first with the router for what Jev leaves, is live only, and is refused `bad_request` on the replay lane)
measures the rule's labelled triggers with the evaluation instrument and records the finding. It is
refused `bad_request`, with a sentence, below thirty labels or when no trigger is labelled `accept`, or none `reject`.

The `replay` lane runs the current gate over the recorded triggers, costs nothing, says nothing about
the router's prompt or model, and so reads `replay_only` and does not unlock `auto`. It replies at once
with `{rule, outcome, lane, triggers, trials, changed, bound_points, agreement_points, words}`.

The `live` lane asks the router's model what it would do with each labelled trigger, three times each,
and is the only lane that unlocks `auto`. Each trial runs in a scratch session of its own: the router's
prompt pack and resolved model, one tool (`route`, with the router's schema, whose calls are recorded
and applied to nothing), the trigger's text under the same fence the router sees and the thread as it
stood at that trigger. It is not the router's session, and nothing it decides reaches the project's
ledger except the verdict. A live run is thirty or more triggers at three trials each, which is real
spend, so it is bounded: four trials at a time and twenty minutes of wall time. The command replies at
once with `{rule, lane: "live", state: "running", triggers, trials, words}` and the finding is
recorded when every trial is done. A second `live` run on a rule whose run is going is refused
`bad_request` in words. A run that fails, is cut off by its wall limit, or ends under a different
router pin records no verdict and so no pass.

The `run` object of each rule on the board's `sources` reports a live run: `{state: "running", done, of,
calls, tokens, started_ms}` while it goes, and `{state, words, calls, tokens, ended_ms}` after, with
`state` `passed`, `failed` or `incomplete`. It is memory only and is `null` before the first run and
after a restart.

A pass needs the instrument's verdict to be neither `harmed` nor `incomplete`, its interval of the change
in agreement with the labels to stay above a drop of 30 points, and the candidate's own agreement with
the labels to reach 75 percent of its trials, among the triggers labelled `accept` and among those labelled `reject`, whichever share is lower (`agreement_points`). A verdict is pinned to the policy
version, the router prompt revision and the router model, and a change to any of them returns the
rule to `observe`.

`projects.publish` publishes a ticket's current commit past a failing or missing check. It is
recorded with the principal, it is the owner's alone, and no tool a model holds reaches it. It
replies `{ticket, commit}`. It is refused `bad_request` while `[project].publish` is `off`, for a
ticket with no commit, and when the engine refuses the commit as out of date. The push and the
pull request it asks for are the host's: `git push` to `refs/heads/project/<ticket>` of the
`origin` remote, and `gh api` (REST only) to look for an open pull request from that branch and
open one when there is none. The ticket's `pull_request` carries the URL once it is recorded.

`projects.land` puts a ticket's current commit on the branch `project/<ticket>` of the owner's own
repository (protocol-change/143) and replies `{ticket, branch, commit}`. It is the owner's alone, it
doesn't read the project's `publish` setting, and it takes a ticket whose check failed or which has
ended. No checked-out branch moves and no hook of the owner's runs. It is refused `bad_request`, in
the host's words, for a ticket with no commit, a branch that is checked out, and a branch that holds
commits the work does not build on. A ticket's `landed` is `{branch, commit, at_ms}` for its latest
landing and `null` before one, and its `actions` lists `land` when it has a commit. It may take half a
minute in a large repository, and a call whose answer was lost can be made again.

`projects.settle_reply` rules on a reply the router wrote to somebody outside the project
(protocol-change/142). Page zero of the board lists them, oldest first, as `held`: an array of
`{key, to, purpose, text, queued_ms}`, where `to` is a word for a person such as `#12`, or `room/general` for a relay's thread
(protocol-change/157). The text is the
router's and a stranger's message may have shaped it, so a client draws it as untrusted. `send` posts
it and `discard` drops it, and the reply is `{key}`. It is `bad_request` for a key that no longer
waits, and for `send` on a GitHub reply while the project's `publish` is `off`. A daemon from before it sends no `held`.

`projects.settle_proposal` rules on a setting the router proposed (protocol-change/147). Page zero of
the board lists them, oldest first, as `proposals`: an array of `{id, setting, value, now, reason, at_ms}`,
where `setting` is `check`, `setup` or `max_workers`, `now` is the value in force, empty for none, and
`value` is the one proposed. All three texts are untrusted, and a client shows both values whole,
because a check is a program that will run. `approve` puts the value in force as the owner's own
change and `decline` leaves the setting alone. Each open proposal adds one to the project's count of
things that need a person.

`projects.drop_note` drops one of the router's notes. Page zero of the board lists them, oldest first,
as `notes`: an array of `{id, text, post, owner_said, at_ms}`, where `text` is the router's wording and
`owner_said` is what the owner wrote in the post it rests on. A note of what somebody else said
(protocol-change/174) has `from`, their name at the source, and `they_said` in place of
`owner_said`. Both commands are the owner's alone, no
tool a model holds reaches them, and an id that no longer waits is `bad_request`. A daemon from before
them sends neither array.

`projects.reminders` answers what the router is woken for, oldest first and twenty at a time
(protocol-change/159): `reminders`, an array of `{id, text, by, due_ms, in_minutes, every_ms}`, and
`more`. `by` is `owner` or `router`, `in_minutes` is how far off it is by the daemon's clock, and
`every_ms` is null for one that comes once. `after` names the last id a client has. One that has gone
since starts the list again, so a client drops the ids it already holds. `text` is untrusted.

`projects.set_reminder` sets one for the owner: at most 500 characters, first due in 5 to 43,200
minutes, and repeated at least 4 hours apart for thirty days. `projects.drop_reminder` takes back one,
whoever set it. Both answer `{reminder}`, its id, and a refusal is `bad_request` in the project's words.
There is no key for a retry, so a client that is not sure reads the list first.

`projects.routines` answers the programs a project runs on a schedule, oldest first and at most twenty
(protocol-change/161), as `routines`: an array of `{id, name, by, at_ms, standing, every_minutes,
within_minutes, hosts, agents, runs}`. `by` is `owner` or `router`, and `standing` is `waiting`,
`active` or `stopped`. An active one adds `due_ms`. One that has run adds `last`, `{outcome, at_ms}`,
whose `outcome` is `running`, `quiet`, `said`, `failed` or `lost`, and which carries a `text` when the
run left one. `projects.routine` answers one of them with its `program`, whole. The name, the text and
the program are untrusted.

`projects.create_routine` makes one for the owner, which approves it: 15 to 43,200 minutes between
runs, 1 to 15 for one run (5 when it is left out), at most twenty hosts, and no agents unless `agents`
is `true`. `projects.settle_routine` rules on one the router proposed, and `approve` also starts a
stopped one again. A client offers it only beside the program it shows. `projects.drop_routine` removes
one and ends its run. All three answer `{routine}`, its id, and a refusal is `bad_request` in the
project's words. A daemon from before them refuses all five as unknown commands.

`projects.lookups` answers the tools of MCP servers that the project's router has been shown
(protocol-change/165), as `lookups`: an array of `{tool, digest, standing}`. `standing` is
`in_use`, or `changed` when the server now says something else about the tool and the router goes
without it. With a `tool`, the array holds that one alone, which adds `text`, what the server said when it was
accepted, and `offered`, `{digest, text}` for what it says now, or null. The texts are the server's
words and are untrusted.

`projects.accept_lookup` accepts the form that waits, by its `digest`. A client offers it only beside the
text it shows. The router has the tool from the daemon's next start. It answers `{tool}`, and a digest that
isn't the one that waits is `bad_request`. A daemon from before them refuses both as unknown commands.

### 3.33 `executors.reload`

Owner-only (a member is refused `forbidden`), and it needs no epoch
([protocol-change/116](../protocol-change/116-executors-reload.md)). It is a
mutation, so a daemon that is draining refuses it as it refuses any mutation. The
daemon rereads the configuration file it started from and brings the links of its
untrusted executors to match it. A daemon that was started with no configuration
file answers `not_found`.

`executors.reload` takes `{}`. The daemon decodes the whole document with the
decoder its start uses, and refuses the call with `reload_invalid`, the reason as
the `message`, and no change, when

- the file is one a start would refuse;
- `[executor_link]` is not one the daemon may apply: it must equal the table the
  daemon started with, or be dropped by a file that holds no untrusted row (what
  `loom vm rm` of the last guest writes), or the daemon must have started with
  none and each of the table's files must resolve to a path under `$HOME/.loom/vm`
  or `<state root>/vm`, as that directory existed when the daemon started;
- an untrusted row has the name of an executor the ledger enrols;
- the file holds more than 512 untrusted rows, or the daemon would have seen more
  than 1,024 distinct untrusted names since it started.

From a file that passes, the daemon takes every row whose `trust` is `"untrusted"`.
A new row starts a link (`started`). A row with the address and pin of the running
link, whose link is alive, is left alone (`unchanged`). A row whose link has
ended, or whose address or pin differs, gets a new link under the same name
(`restarted`). A row that the file no longer holds has its link stopped
(`stopped`). A row that could not be brought to match within three seconds is
left as it was before the call (`failed`). Trusted rows and every other table are
neither applied nor compared. The reply lists every untrusted row the file holds
or the daemon held, sorted by name, at most 512 entries:

```json
{"v":2,"reply_to":7,"event":"executors.reload","body":{"executors":[{"name":"old-9a01c2","change":"stopped"},{"name":"proj-464e8b","change":"started"},{"name":"review-pod","change":"unchanged"}]}}
```

`started`, `restarted` and `unchanged` mean that the daemon holds the row and a
link for it. They do not mean that the executor answers: a link dials on its
first request. The daemon logs every entry that is not `unchanged` at warning
level, with the old and the new address and pin and the reason of a `failed` one.
A daemon that predates the command answers `bad_request`, which a client reads as
"this daemon predates the command". `client/executor_reload.decode` reads the
reply.

### 3.34 `sessions.attention`, `sessions.saved_attention`, `attention.read`, `attention.answer`, `attention.close_find` and `attention.dismiss_stuck`

What a person has to decide in a set of resident sessions, what the catalogue
remembers of a set of saved ones, one record in full, the answer to an ask and
the closing of a find and the dismissal of a stuck strand's failure. All six take
the current `epoch` and are refused with `stale_epoch` when it is old. The answer is delivered through the session's
gateway by the same send the web view's home page uses
(`ui_socket.strand_sender`), which `server.Config` carries as `strand_send`. See
[Protocol 120](../protocol-change/120-attention-feed.md) and
[Protocol 128](../protocol-change/128-attention-control-reads.md).

`sessions.attention` takes `sessions`, 1 to 24 distinct canonical ids, exactly
as `sessions.activity` does, and is answered for the owner on every id and for a
member on the ids it holds at any role. Reply:

```json
{"v":2,"reply_to":1,"event":"sessions.attention","body":{"attention":[{"session_id":"0198c0de-0000-7000-8000-000000000001","state":"ok","waiting_since":1763400000000,"asks":{"count":2,"items":[{"id":"ask-3f9c01a2b4","strand":"main","created_at":1763400000000,"head":"Which branch should the fix target?","questions":2}]},"finds":{"count":5,"items":[{"id":"find-77d0a1c9e2","strand":"sub:main/audit-1a2b","kind":"bug","created_at":1763401000000,"head":"The retry loop never backs off.","path":"src/retry.gleam","line":88}]},"stuck":{"count":1,"items":[{"strand":"sub:main/audit-1a2b","reason":"provider_error","failed_at":1763402000000,"retry_after_ms":30000,"parent":"main"}]}}]}}
```

A `count` is the number of records the session read and `items` may be shorter:
a row over 2,300 bytes sheds its oldest finds, then its oldest stuck strands,
then its oldest asks, and never reduces a count. `asks` lists only open asks
routed to the owner. `waiting_since` is the smallest `created_at` of those and
is absent when there is none. A strand is stuck when it is not `main` or the
advisor, has no current operation, and its latest terminal result is a failed
run. A stuck item is `strand` and `reason` (the run's error code, a fixed word),
and, when it has them, `failed_at` (Unix milliseconds of the failed response
entry the run ended on, absent when there is no such entry), `retry_after_ms`
(the provider's wait, when it named one) and `parent` (the spawning strand), and
`operation`, the failed run's operation identifier in canonical UUID text, which
`attention.dismiss_stuck` names ([Protocol 131](../protocol-change/131-dismiss-stuck-strand.md)).
A strand whose failed run the owner dismissed is not listed and is not in `count`
until it fails again. A resident that does not answer in 2,000 ms, or answers a row over 2,400 bytes, is
a row with only `session_id` and `state: "unknown"`.

`sessions.saved_attention` takes `sessions`, 1 to 24 distinct canonical ids,
exactly as `sessions.attention` does, and answers the summary the catalogue keeps
for each session among them that the credential holds, saved or resident
([Protocol 122](../protocol-change/122-attention-catalogue-summary.md)). The
owner is answered for every id and a member for the ids it holds, at any role.
It reads the summary table only and never opens a session. Request and reply:

```json
{"v":2,"id":4,"cmd":"sessions.saved_attention","body":{"sessions":["0198c0de-0000-7000-8000-000000000001","0198c0de-0000-7000-8000-000000000002"],"epoch":"ep-7f3a"}}
{"v":2,"reply_to":4,"event":"sessions.saved_attention","body":{"saved":[{"session_id":"0198c0de-0000-7000-8000-000000000002","pending_approvals":1,"open_asks":0,"open_finds":2,"oldest_open_at":1763400000000,"updated_at":1763400100000}]}}
```

`saved` holds one row for each requested session that has one, in request order.
A session with no row (never summarised since the upgrade), one the credential
does not hold and an unknown id leave no entry, so a client cannot tell the
last two from the first. A row is a cache of the session's own records and can lag
them, so a client that draws it says it came from the catalogue; for a resident
session the live `sessions.attention` and `sessions.activity` are current.
`pending_approvals`, `open_asks` and `open_finds` are counts of at least zero,
`oldest_open_at` is Unix milliseconds of the oldest open ask or find and is
absent when there is none (it says nothing of approvals, which carry a time only
through `approval.read`), and `updated_at` is Unix milliseconds on the daemon's
clock when the row was written. Errors: `bad_request` for the batch rules,
`stale_epoch`, and `unavailable` when the summary read fails, which is not
answered as an empty `saved`. A failed membership check is different: the
registry's check that the credential holds an id leaves that id out, so a
membership read that fails can answer `{"saved":[]}`, and a client treats an
absent id as not read, never as nothing open.

`attention.read` takes `session` and `id` (an ask or find identifier) and
answers the record in full: `kind`, `id`, `revision` (the sequence number of its
cell), `status`, `strand`, `created_at`, `anchor`, and for an ask `routing`,
`why`, `questions` and, once answered, `answer` with `by` and `at`, and
`may_answer`; for a find `find_kind`, `text`, `path`, `line` and, once closed,
`closure` with `outcome`, `at` and `by`, and `may_close`. An observer is told
`false` for both. `bad_request` is an id with no record's shape, `not_found` a
record that is absent or not decodable or a session the credential does not hold,
and `not_resident` a session that is not running.

`attention.answer` takes `session`, `ask` (an ask identifier), `revision` (a
nonnegative integer, the `revision` of the `attention.read` the person answered
from) and `answer` (a JSON object, the answer of
[Protocol 119](../protocol-change/119-attention-records.md), "The answer", without
its `ask` key, which the daemon adds). It delivers one prompt to the asking strand,
worded as [Protocol 130](../protocol-change/130-ask-answer-wording.md) says, and settles the ask as answered by the caller. Request and reply:

```json
{"v":2,"id":5,"cmd":"attention.answer","body":{"session":"0198c0de-0000-7000-8000-000000000001","ask":"ask-3f9c01a2b4","revision":41,"answer":{"answers":{"q1":true,"q2":"Retry"}},"epoch":"ep-7f3a"}}
{"v":2,"reply_to":5,"event":"attention.answer","body":{"ask":"ask-3f9c01a2b4","delivery":"admitted","revision":42}}
```

`delivery` is `admitted` (the strand was idle and the prompt started its next run)
or `queued` (the strand was busy and holds the prompt behind its turn), and
`revision` is the ask's new revision. The owner, and a member holding the session
as an Operator, may answer; an observer is `forbidden`, and a member that does
not hold the session is `not_found`. The daemon checks, in order, the epoch,
authority, that the session is resident, the record, that the ask is open and
routed to the owner, that `revision` is the one it reads now, and the answer
against the stored ask, then delivers, then settles. Refusals, with the ask left
as it was unless the message says the prompt may have arrived:

| Code | Cause |
|---|---|
| `stale_epoch` | The epoch is old. |
| `bad_request` | A malformed body, a record that is a find or an ask routed to a strand, or an answer that fails validation; the message names the first failing key, as `q2: not one of the options`. |
| `forbidden` | The caller holds the session as an Observer. |
| `not_found` | The session is not held by the credential, the ask is absent, or the asking strand no longer exists. |
| `not_resident` | The session is saved, opening, stopping, or has no gateway. |
| `conflict` | The ask is already answered, `revision` is not the one read now, the strand's queue is full, or the settling write lost a race after delivery (the message is `delivered; the record changed`). |
| `unavailable` | The gateway did not take the prompt or did not answer in time (the prompt may have arrived, and the ask is still open), or the settling write failed after delivery. |

A prompt is delivered before the ask is settled, so a failure between the two
leaves the ask open with the prompt in the strand's transcript, and a second
answer to an ask that is still open is accepted, the later one standing. On a
`conflict` or `unavailable` whose message says `delivered`, a client reads the
record again before offering another answer. The command is a mutation and is
refused while the daemon drains.

`attention.close_find` takes `session`, `find`, `revision` and `outcome`
(`dismissed`, `fixed` or `filed`) and answers `{"find","revision"}` with the new
revision. The owner and an Operator member may close; an observer is `forbidden`.
A find that is already closed, or whose revision is not the one given, is
`conflict`. Nothing is sent to any strand.

`attention.dismiss_stuck` takes `session`, `strand` (at most 128 bytes),
`operation` (at most 64 bytes, the `operation` of the stuck item the caller read)
and `epoch`, and answers `{"strand","operation"}`. It records that the person has
seen that failure and set it aside: the strand is left out of `stuck` until a run
of it fails again, which is a new operation. Nothing is sent to the strand and
nothing about it changes. The owner and an Operator member may dismiss, the
principals that may retry the strand; an observer is `forbidden`, and a session
the credential does not hold is `not_found`. The session must be resident
(`not_resident` otherwise). A strand with no failed result, `main` and the
advisor's strand are `not_found`; a strand that has run since, or failed again
with another operation, is `conflict`, and a dismissal of a failure already
dismissed succeeds and changes nothing. `unavailable` is a store that could not
be read or written.

`approval.read` takes `session` and answers `{"approvals": {"count", "items"}}`:
the session's pending approvals as evidence, at most four items, oldest id first,
with `count` the number pending. Each item is `id`, `revision` (the sequence
number of the record's cell), `tool`, `preview` (a bounded rendering of the
call's arguments, or `null`), `source` (`policy` or `execution`), `reason` (the
denial's, at most 300 bytes), `wanted` (at most six `{kind, detail}` grants, the
detail at most 160 bytes) and `asked`. An item also carries, when it has them:
`raised_at` (Unix milliseconds, [Protocol 126](../protocol-change/126-escalation-raise-time.md);
absent for a record written before the field), `network` (`on` or `off`, the
network the call would have), `policy` (`{sandbox, network}`, the assembled base policy with the remembered
grants folded in, at the moment of the read; each of the two is left out when it
cannot be exact), as the addendum to
[Protocol 120](../protocol-change/120-attention-feed.md) words them. The owner and a member at any role
read; `not_found` is a session the credential does not hold and `not_resident` a
session that is not running. It never decides, claims or consumes an approval,
which is decided on the session's own page.

`sessions.attention`, `sessions.saved_attention`, `attention.read` and
`approval.read` are reads and remain available during a drain. `attention.answer`,
`attention.close_find` and `attention.dismiss_stuck` write one record and are
refused during a drain.

`sessions.span` takes `session`, `last` (a record id), `from_seq`, `to_seq` and the
current `epoch`, and answers `{"span": {"lines", "omitted"}}`: the lines of one
timeline span, at most 100, each a `{seq, at, kind, words, trust, outcome}`
([Protocol 134](../protocol-change/134-session-timeline.md)). It has the timeline
read's authority and spends the brief allowance.

`sessions.timeline` takes `session`, an optional `before` (a card's `from_seq`), an
optional `limit` (1 to 20, default 10) and the current `epoch`, and answers
`{"timeline": {"cards", "older", "now"}}`: the newest page of the session's timeline
cards for Home ([Protocol 134](../protocol-change/134-session-timeline.md)). A card
holds a `kind`, its `turn_seq`, `from_seq`, `to_seq` and `last`, its times, its
counts, up to six files, a reduced command with its exit status, and an excerpt of a
prompt or an answer; every string in it is session text. `older` is the `before` for
the next page, and `now` is the open span. It spends the brief allowance and is
refused for a session that is not running.

`session.brief` takes `session`, an optional `since` (Unix milliseconds, default
0) and the current `epoch`, and answers `{"brief": {...}}`: a bounded account of
the session's recent work for Home ([Protocol 125](../protocol-change/125-session-brief.md)).
Its members, each omitted when it has nothing: `assistant` (`{text, trust, at}`,
the latest assistant text even mid-turn, newlines kept, at most 1600 bytes, cut
between blocks), `steps` (at most four
`{at, tool, words, trust, outcome}`, newest first, `outcome` being `running`,
`succeeded` or `failed`), `strands` (at most twelve `{name, state, since}`, `state`
being `working`, `idle` or `stopped`), `goal` (`{objective, status, tokens_used,
token_budget}`), `peers` (at most three `{session, strand, at, text, trust}`
recorded after `since`, newest first) and `command` (`{command, trust, exit,
at}`, the last `bash` call with an exit status). Every `trust` is `untrusted`:
that text was written by a model or another session. The owner and a member at
any role read, as `attention.read`; a session the credential does not hold is
`not_found`, a saved session `not_resident`, and a credential past six reads in
four seconds is `unavailable`.

### 3.34a Session insights: the request shapes

[Protocol 135](../protocol-change/135-session-insights.md), section 7, defines
eight commands. This section is the shape of each request, as
`client/daemon/protocol.decode_insight` reads it, and says which the daemon
answers. `sessions.insight_heads`, `sessions.insight_cards`, `insights.mark`
and `insights.caught_up` are served, and only behind the development flag
(below). Every other command here is an unknown command today, and the daemon
answers it as one. The replies, the order of checks (decode,
epoch, flag, authority, work) and the refusal codes are Protocol 135's.

Every request carries the current `epoch` (1 to 256 bytes). A decode failure
is `bad_request`: a missing member, a member of the wrong JSON type, a string
over its bound, a value outside its table, a repeated id, or a name not in the
table. Members the table does not name are ignored, as for every other command.

| Command | Body | Bounds |
|---|---|---|
| `sessions.insight_heads` | `sessions`, `epoch` | 1 to 24 distinct canonical session ids |
| `sessions.insight_cards` | `sessions`, `epoch` | 1 to 8 distinct canonical session ids |
| `insights.source` | `session`, `id`, `epoch` | `id` is a fact, claim, answer or brief-line id |
| `insights.mark` | `session`, `card`, `mark`, `view`, `epoch` | `mark` is `useful`, `noise`, `wrong` or `clear` |
| `insights.caught_up` | `marks`, `epoch` | 1 to 24 entries, each `{session, mark_to, view}`, for distinct sessions |
| `insights.switch` | `session`, `switch`, `epoch`, and `recipient` when `switch` is `on` | `switch` is `on` or `off` |
| `insights.delete` | `session`, `confirm`, `epoch` | `confirm` is `delete_insights` |
| `insights.budget` | `session`, `grant`, `epoch` | `grant` is `standard` |

An id (`id`, `card`) is 1 to 64 bytes of ASCII letters, digits, `.`, `:` and
`-`. A `session` is a canonical session id of at most 64 bytes. A `view` is
`<generation>.<lineage>.<revision>.<nonce>`: three decimal numbers with digits
only, no sign and no leading zero (`0` itself is allowed for `generation` and
`lineage`), then 32 lower-case hexadecimal digits. `generation` and `lineage`
are at most 2147483647 and `revision` is 1 to 9223372036854775807, so a token
is at most 74 bytes. A `mark_to` is `{seq, brief, at}` with `seq` an integer of
0 or more, `brief` an integer of 1 or more and `at` an integer, sent back as the
read gave it. A negative `seq` or a `brief` below 1 is `bad_request` here, and
never reaches the table. A `recipient` is the object of section 9 of Protocol
135 and nothing else is read from it: `dialect`, `scheme`, `host`, `port`,
`path`, `key_name` (text or null) and `profile` (text or null), each at most
1,024 bytes, checked by `insight_recipient.of_json`. A request is refused whole;
no list is truncated or deduplicated.

```json
{"v":2,"id":7,"cmd":"insights.mark","body":{"session":"0198c0de-0000-7000-8000-000000000001","card":"f41","mark":"useful","view":"3.5.41.0123456789abcdef0123456789abcdef","epoch":"ep-7f3a"}}
{"v":2,"id":8,"cmd":"insights.caught_up","body":{"marks":[{"session":"0198c0de-0000-7000-8000-000000000001","mark_to":{"seq":7312,"brief":12,"at":1790000000000},"view":"3.5.41.0123456789abcdef0123456789abcdef"}],"epoch":"ep-7f3a"}}
```

**`sessions.insight_heads` behind the flag.** The daemon answers it when
`[insights] development = "on"` (default `"off"`, read once at startup). The
checks run in the order of Protocol 135: decode (`bad_request`), epoch
(`stale_epoch`), flag, authority, the work.

- **Flag off.** `sessions.insight_heads`, `sessions.insight_cards`,
  `insights.source`, `insights.mark`, `insights.caught_up` and
  `insights.budget`, once they decode and carry the current epoch, answer
  `unavailable` with "insights are not enabled on this daemon". Nothing is read
  and the allowance is not spent. `insights.delete` is served with the flag on
  or off, as `insights.switch` off is. Both are described below.
- **Flag on.** `sessions.insight_heads`, `sessions.insight_cards`,
  `insights.source`, `insights.mark`, `insights.caught_up`, `insights.switch`
  and `insights.delete` are served. `insights.budget` answers exactly as an
  unknown command, whatever the body holds.
- **Authority.** The reader is the principal the registry finds for the
  credential of the socket at the moment of the request. The body names no
  reader, and a `reader`, `principal` or `credential` member in it is not read.
  A session the credential does not hold is left out of the reply, which is the
  reply for a session that does not exist. The owner holds every session, and a
  member holds those it has a role on, at any role.
- **Allowance.** One allowance for each credential: 12 reads in 4,000 ms, taken
  before the registry is asked anything, whatever sessions the request names.
  Past it the answer is `unavailable` with "Insights were read a moment ago; try
  again shortly." Commands that are not the four reads are not counted, and
  several sockets of one credential share the count.
- **Reply.** `{"heads":[...]}` in request order, one head for each held session
  that has a saved copy, in the shape of Protocol 135 section 7. A session with
  no copy has no head, which the app reads as not read. A copy whose `cards`
  column is empty, as the catalogue writes for `off`, `failed` and `too_large`,
  has a head with that status and no cards: `new_cards` is null without a mark,
  and `open_rows` and `gaps` are 0. A session whose
  copy's `cards` column is not empty and cannot be read has none either, because a count from fewer entries than
  the copy has would say the reader is caught up. `new_cards` and `mark` are
  null unless the reader has a mark made on the copy's current generation and
  lineage. `newest_card_at` is the time of the newest card the copy holds.

**`sessions.insight_cards`.** `{"rows":[...]}`, one row for each held session in
request order, in the shape of Protocol 135 section 7 and its addendum of
2026-12-01. It spends one read of the allowance. The daemon reads one stored
view at a time and builds it for the reader. A held session with no copy has a
row with status `not_read`, an empty `view` and no card. A copy with no view (as
for `off`, `failed` and `too_large`) has its status and no card, and a view that
cannot be read has status `failed`, no card and no `mark_to`. `refs` is empty,
because a copy holds no references. `my_mark` is the reader's own mark of the
copy's generation. A row has `mark_reset: "rewind"` when the reader has a stored
mark of the copy's generation but of another lineage, and no such member
otherwise; the mark does not apply, so `mark` is null and the cards are
`unmarked`.

**`insights.mark` and `insights.caught_up`.** Any reader, own marks only. They
write, so the daemon must be accepting mutations, and they are not counted
against the reads. `insights.mark` answers `{"marked":{"card","mark"}}`; a
session the credential does not hold is `not_found`, a `view` whose generation,
lineage or nonce is not the copy's is `stale_view`, and a mark other than
`clear` needs the card in that view (`not_found`). `insights.caught_up` answers
`{"caught_up":{"stored":[...],"skipped":[...]}}` as Protocol 135 says. A session
the credential does not hold is in neither list. The skip reasons are
`stale_view`, `no_brief`, `no_change`, `unknown`, `bad_value` and `unavailable`.
`unavailable` is a press the catalogue could not complete, such as a failed
storage write: nothing was stored and the press may be made again (Protocol 135,
addendum of 2026-12-11).

**`insights.switch`.** The owner turns a running session's insights on or off.
It is checked decode, epoch, flag, authority, then work. `off` is served with
the flag on or off and needs no route; `on` with the flag off is
`unavailable`.

```json
{"v":2,"id":9,"cmd":"insights.switch","body":{"session":"0198c0de-0000-7000-8000-000000000001","switch":"on","recipient":{"dialect":"openai","scheme":"https","host":"inference.example.invalid","port":443,"path":"/v1","key_name":"EXAMPLE_API_KEY","profile":null},"epoch":"ep-7f3a"}}
{"v":2,"id":10,"cmd":"insights.switch","body":{"session":"0198c0de-0000-7000-8000-000000000001","switch":"off","epoch":"ep-7f3a"}}
```

The reply is event `insights.switch` with
`{"insights_switch":{"session","switch"}}`. Refusals: `bad_request`,
`stale_epoch`, `unavailable` (flag off for `on`, or a session that cannot make
insights), `not_found`, `forbidden` (not the owner), `not_resident` ("open the
session first"), `conflict` (no `summarize` model is routed, the recipient is
not the route's, the session moved away, or the route is too long to record)
and `busy` (the store could not be written). A `conflict` for a changed
recipient also carries `recipient`, the current recipient object, and `words`,
the sentence that describes it, because no read of a session's recipient is
served yet: send `on` with any recipient, read these, and press again with the
one you approve. Nothing is stored by a refused press.

**`insights.source`.** The records and quotes behind one fact, claim, answer or
brief line. `id` is `f<n>` (fact), `c<n>` (claim), `a:<ask>` (answer) or
`b<brief>.<w|d|r|o|c><index>` (brief line). It spends one read of the allowance
and has the authority of the cards read: the owner holds every session, a
member holds the sessions it has a role on, an observer may read, and a session
the credential does not hold is `not_found`. The reply is event
`insights.source` with `{"session","id","records":[...]}`, at most 5 records
(a fact or line shows up to 4 cited records, a claim its message and the
message it accepts), each `{"entry","seq","at","by","name","text","clipped"}`.
The text is masked and clipped as the model's request was, under the secrets
the daemon holds now. Refusals: `bad_request`, `stale_epoch`, `unavailable`
(flag off, the allowance, or a store that cannot be read), `not_found` (a
session not held, or an id the session does not hold or whose record is no
longer on its branch), and `not_resident` ("open the session first"). A saved
session is `not_resident` because its records are read from the running
session's store.

**`insights.delete`.** `{"session","confirm":"delete_insights","epoch"}`,
the owner's only (an observer or other non-owner member is `forbidden` when it
holds the session and `not_found` when it does not). It works with the flag off
and is counted as a mutation. The running session removes its facts, claims,
state and brief and turns insights off with the next generation, keeping the
spend cell and the lineage; its transcript is untouched. The daemon then
replaces the saved copy with the stub of that generation (status `off`, no
cards or view) and removes every reader's marks. The reply is event
`insights.delete` with `{"insights_delete":{"session","generation"}}`; a
session that never switched insights on stores nothing, replies `generation`
0 and gets no copy, so it still reads as not read. A store that holds insight
cells but no control cell that reads (a file's arrival removes one it cannot
read and keeps the cells under it) has those cells removed, and any control
cell that does not read is removed with them; the reply is `generation` 0 and
no copy is made. Refusals: `bad_request` (including a `confirm` other than
`delete_insights`), `stale_epoch`, `not_found` (a session not held, or one
that moved away while the delete ran), `forbidden`, `not_resident`, `conflict`
(the session moved away, or a cell kept changing under the delete and it lost
every attempt), `busy` (the store could not be read or written) and
`unavailable` (the saved copy's stub could not be written after the cells were
removed). The store's half is a single transaction, so a `busy` or `conflict`
from it stores nothing. `unavailable` is different: the session's cells are
already removed, and a second `insights.delete` converges, because the control
cell is already off and the delete raises its generation again and writes the
stub.

### 3.35 `sessions.review`

A session's worktree as a review: the files its workspace changed, each file's
hunks and a diff stat, in the order a reviewer reads them. It takes `session` (a
canonical identity) and the current `epoch`, and is refused `stale_epoch` when
it is old. The owner, and a member holding the session as an Operator, are answered; an
observer is `forbidden`, as the Changes tab refuses an observer's page. See [Protocol 123](../protocol-change/123-review-hunks.md).

The daemon does not run Git. It calls the resident session's own observation of
its workspace, which clears a fixed set of Git calls through the session's
broker inside its sandbox, and reads the answer into hunks. Reply:

```json
{"v":2,"reply_to":1,"event":"sessions.review","body":{"observed_at_ms":1763400000000,"repository":"head","stat":{"files":3,"added":41,"removed":9},"omitted":0,"extent":"whole","files":[{"path":"src/retry.gleam","change":"modified","section":"source","content":"text","added":30,"removed":9,"hunks_omitted":0,"extent":"whole","hunks":[{"header":"@@ -80,6 +80,9 @@ pub fn retry(","omitted":0,"shortened":0,"lines":[{"k":" ","o":80,"n":80,"t":"let wait = base"},{"k":"-","o":81,"t":"loop(base)"},{"k":"+","n":81,"t":"loop(base * 2)"}]}]}]}}
```

`repository` is `head`, `unborn` or `not_repository`. `files` is ordered source,
then tests, then docs, and by path inside each; every `path` is relative to the
workspace. A file's `change` is `added`, `modified` or `deleted` (the observation
does not detect renames, so a moved file is a removal and an addition),
`content` is `text`, `binary`, `no_net_change` or `metadata_only` (a binary file
carries no hunks), and `extent` is `whole` or `cut`. A line's `k` is `+`, `-`, a
space or `\`; `o` and `n` are its line numbers in the old and new file when the
hunk header gave them; `t` is its text, which is the repository's own and is
drawn as text.

Everything is bounded and every cut is counted: at most 24 files (`omitted` is
the files read and not carried), 12 hunks a file (`hunks_omitted`), 80 lines a
hunk (a hunk's `omitted`), 400 bytes a line (`shortened`), and 48,000 encoded
bytes, whose last files go first. `stat.files` counts every file the observation
read; line counts are lower bounds on a `cut` file. Commits made since the
session began are not shown.

Refusals: `stale_epoch`; `bad_request` (not a canonical identity); `forbidden` (an
observer); `not_found` (an
unknown session, or one the credential does not hold); `not_resident` (the
session is saved, opening, stopping or has no observation); `unavailable` (the
credential's workspace reads, counted with the web view's Changes tab, were
spent, or the observation failed or ran past its deadline, in fixed words that
never carry the repository's own). The read waits up to 14 s. The home page
reads the same review in process (`server.home_review`).

`projects.settings` reads the settings a project holds for itself over the daemon's `[project]`
defaults (protocol-change/106, "settings held per project"). It replies:

```json
{"project":"p-…","revision":3,"publish_url":"https://github.com/o/r",
 "settings":[{"key":"check","value":["make check"],"source":"project","changed_by":"owner","changed_ms":1767312000000},
             {"key":"setup","value":[],"source":"default","changed_by":null,"changed_ms":null}]}
```

There is a row for each of `check`, `setup`, `publish`, `max_workers` and `protected_paths`, in
that order. `value` is the words in force: one for a command, the mode or the count, any number for
`protected_paths`, and none for a `check` or `setup` that nobody set. `source` is `project` (the
project holds it), `file` (`[project]` sets it) or `default`, and a client keeps a source it does
not know as text. `publish_url` is the URL a published branch would go to, or null when the project
has no remote. `revision` counts the changes the project has had.

`projects.set_settings` changes keys for the project. `changes` is an array of `{"key","value"}`
where `value` is an array of strings, or `null` to give the key back to the file. Every value is
checked by the rules `loom.toml` is checked by and is refused `bad_request` in the file's words.
A `revision` older than the project's is refused `conflict` and nothing is written, so a client
reads, then writes. A change that leaves a key as it is writes nothing. Turning `publish` from
`off` to `pull_request` is refused `bad_request` unless `publish_to` equals the `publish_url` the
read showed; the message states that URL, and a write that carries other keys beside it is
refused whole. The reply is the settings now in force. A changed `check` or `setup` takes effect
with no restart: the template is rebuilt and the base check proved again, new workers wait for
it, and workers already running are not stopped. The commands are the owner's alone, checked on
every request, and a member is `forbidden`.

`projects.propose` reads the project's repository and replies `{"project","check","setup","notes"}`.
`check` and `setup` are each null or `{"command","because"}`, where `command` is one of the table's
fixed strings and `because` names the marker, such as `Makefile target unit`. `notes` lists marker
files that were present and not read (a symbolic link, a file over 256 KiB). Nothing is applied: a
client shows the proposal and sends `projects.set_settings` when the person confirms.

### 3.36 `tools.calls`

[Protocol 164](../protocol-change/164-tool-call-feed.md). The record of every tool call of every
session, for the one principal that `[tool_feed]` in the daemon's configuration names. Everybody
else is answered `forbidden`, the owner too, whether there is a record or not.

```json
{"v":2,"id":12,"cmd":"tools.calls","body":{"feed":"9f0c4e…","after":418}}
```

```json
{"feed":"9f0c4e…","items":[
  {"seq":419,"at_ms":1793613000000,"call":{"event":"started","session":"0198…","strand":"main",
    "operation":"0198…","step":"turn-4:tools","index":0,"tool":"bash","maker":"model",
    "arguments":{"text":"{\"command\":\"make test\"}","bytes":23,"sha256":"5d1e…"}}},
  {"seq":420,"at_ms":1793613004000,"call":{"event":"finished","session":"0198…","strand":"main",
    "operation":"0198…","step":"turn-4:tools","index":0,"tool":"bash","maker":"model",
    "ending":"ok","result":{"text":"ok (3 s)","bytes":8,"sha256":"77a0…"},"images":0}}],
 "more":false}
```

`feed` and `after` are both required. They name the journal and the last record the reader has
stored, and are `""` and `0` for a reader that has none. The daemon deletes every record up to
`after`, then answers with what follows, oldest first. So a reader stores a page together with
its `feed` and the last `seq`, and only then asks again. With a `feed` that isn't this journal's,
nothing is deleted and the page is the first one. `after` past the last record is `bad_request`,
and `unavailable` means to ask again.

`seq` has no holes. A number that is missing, or a new `feed`, means that records were lost: the
reader was away until the bound was reached, or the file was removed. A page holds at most 48 kB of
records, and `more` says that there are others. There is no wait, so a reader polls.

`call` has one of three `event`s:

- `started`: the call is about to run, with these `arguments`.
- `refused`: it was refused before it ran, for this `reason`. `strand` is `null`.
- `finished`: it ended. `ending` is `ok`, `error` (the tool answered with an error), `broke` (it gave
  no answer), `lost` (where it ran stopped, and nobody knows what it did) or `never_ran`.

A call and its end have the same `session`, `operation`, `step`, `index`, `tool`, `maker` and
`ordinal`. A call that is approved after a refusal by the sandbox begins and ends twice. `maker` is
`program` for a call that a `code_mode` program makes. Its `index` is the program's, `tool` is a
capability such as `fs.write`, and `ordinal` counts the calls of that capability from 0. A
`started` with no `finished` means that nobody knows how the call ended.

`arguments`, `reason` and `result` are texts whose secrets were taken out. `bytes` and `sha256` are
of the whole text after that. A long one has its beginning in `text` and its end in `end`. A text
that the daemon could not search for secrets is `{"withheld":true,"bytes":…}`. A reader passes
over a field, an `event` or an `ending` that it doesn't know.

## 4. The session endpoint

### 4.1 Attachment and admission

The upgrade resolves an immutable attachment: session id, daemon epoch,
resident incarnation, principal, role, credential digest and a fresh
connection id. Nothing a client sends can change any of them.
Source: (`client/daemon/server.gleam:70-98`).

The socket sends no `hello`. A client's first command MUST be
`subscribe`; every other command before it is refused with
`bad_request` and the message `subscribe before sending commands`.
Source: (`client/gateway.gleam:2902-2911`).

A second `subscribe` on the same connection is refused with `conflict`.
Source: (`client/gateway.gleam:2892-2901`).

### 4.2 Stop-and-wait credit

A client MUST have at most one command in flight. The server admits one
frame, computes one bounded reply, writes it, and only then reads the
next frame from that socket. Source:
(`client/daemon/session_socket.gleam:287-309`).

A reply is bounded at 65536 encoded bytes. The server sizes the encoded
envelope before serializing it; an envelope that would exceed the bound
fails, and the failure closes the attachment rather than truncating.
Source: (`client/gateway.gleam:2660-2671`).

Inbound frames are bounded per role: 65536 bytes for an observer, and
33554432 bytes for an operator or owner. The bound applies to a complete
message, fragmented or not.
Source: (`client/daemon/root.gleam:412-417`) and
(`client/daemon/session_socket.gleam:110-123`).

The server answers one command within six seconds. A client that
receives no reply in that window MUST treat the outcome as unknown.
Source: (`client/gateway.gleam:808-818`).

### 4.3 The bounded snapshot transfer

Conversation state does not arrive in one frame. It arrives as a
transfer: one header, then a fragment per credit, then a terminator.

Six commands begin a transfer: `subscribe`, `catch_up`, `history`,
`history_lineage`, `escalations_get` and `escalations_decided`.
Source: (`client/gateway.gleam:1259-1289`).

A connection holds at most one transfer. Beginning a second while one is
open is refused with `stale_snapshot` and the message `finish the
current transfer or subscribe first`.
Source: (`client/gateway.gleam:1365-1377`).

A transfer expires 30000 milliseconds after its capture. The deadline is
absolute: a fragment does not extend it.
Source: (`client/daemon/transfer.gleam:33-34`) and
(`client/daemon/transfer.gleam:165-167`).

#### 4.3.1 The procedure

1. Send `subscribe`, `catch_up`, `history`, `history_lineage`,
   `escalations_get` or `escalations_decided`.
2. Receive `snapshot_begin`. Validate its identity fields against the
   attachment the client selected, and record `snapshot_id`,
   `next_seq`, `record_bytes_limit` and `fragment_bytes_limit`. Set the
   local continuation index to `0`.
3. Send `snapshot_next` with that `snapshot_id` and index.
4. Receive one frame. It is either `snapshot_chunk` or `snapshot_end`.
   - On `snapshot_chunk`: verify `snapshot_id` and that `index` equals
     the index last sent. Base64-decode `data`. Verify that `offset`
     equals the number of bytes already accumulated for `record_id`, and
     that `offset + len(data) <= total_bytes`. Append. Increment the
     local index by one and return to step 3.
   - On `snapshot_end`: verify `snapshot_id`, that `next_seq` equals the
     value from `snapshot_begin`, and that no record is partially
     accumulated. The transfer is complete.
5. Apply the assembled state atomically. A client MUST NOT show a
   partial transfer as a new view.

Source: (`client/daemon/transfer.gleam:195-202`),
(`client/daemon/transfer.gleam:245-269`) and
(`session_view/snapshot.gleam:296-345`).

The first record of every transfer is the metadata document, carried
under `record_id` `metadata` with `record_seq` `null`. Entry records
follow, in ascending `record_seq`. A client MUST reject an entry
fragment that arrives before metadata is complete.
Source: (`session_view/snapshot.gleam:352-372`).

Records are contiguous: a client MUST NOT interleave two `record_id`
values. A fragment naming a different record while one is incomplete is
a protocol violation. Source: (`session_view/snapshot.gleam:340-350`).

#### 4.3.2 `snapshot_begin`

```json
{"v":2,"reply_to":1,"event":"snapshot_begin","body":{"snapshot_id":"3:0","next_seq":42,"window":"recent","complete_history":false,"record_bytes_limit":33554432,"fragment_bytes_limit":24576,"oldest_seq":11,"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a","incarnation":"ep-7f3a:op-4","connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `snapshot_id` | string | required | Transfer identity, 1 to 256 bytes. |
| `next_seq` | integer | required | First sequence after this cut. Nothing in the transfer has a sequence at or above it. |
| `window` | string | required | `recent`, `catch_up`, `history`, `lineage`, `escalations` or `decided`. |
| `complete_history` | boolean | required | Always `false`. The window is explicitly partial. |
| `record_bytes_limit` | integer | required | Largest single record, in bytes. Always `33554432`. |
| `fragment_bytes_limit` | integer | required | Largest decoded fragment, in bytes. Always `24576`. |
| `oldest_seq` | integer or null | required | Sequence of the earliest descriptor in this window; `null` when there is none. |
| `session_id` | string | required | Canonical session id of this attachment. |
| `epoch` | string | required | Daemon lifetime of this attachment. |
| `incarnation` | string | required | Resident instance of this attachment. |
| `connection_id` | string | required | This attachment's own identity, distinct from the session id. |
| `origin` | object or null | required | `{principal, name}` of the authenticated peer. |
| `role` | string | required | `owner`, `operator` or `observer`. |

Source: (`client/gateway.gleam:1476-1512`) and
(`client/protocol.gleam:1367-1401`).

A client MUST check `session_id`, `epoch` and `incarnation` against the
attachment it selected, MUST check that `complete_history`
is `false`, and MUST refuse a transfer whose declared limits exceed the
values it is prepared to buffer.
Source: (`session_view/snapshot.gleam:236-283`).

A client SHOULD refuse a transfer whose identity differs from an earlier
transfer on the same socket. The attachment identity cannot change
during a connection, so a change is evidence of a fault.
Source: (`session_view/snapshot.gleam:244-249`).

#### 4.3.3 `snapshot_chunk`

```json
{"v":2,"reply_to":2,"event":"snapshot_chunk","body":{"snapshot_id":"3:0","index":0,"kind":"metadata","record_id":"metadata","record_seq":null,"total_bytes":4096,"offset":0,"data":"eyJtaXNzaW5nIjpbXSwiY2VsbHMiOlt..."}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `snapshot_id` | string | required | Transfer identity. MUST equal the one from `snapshot_begin`. |
| `index` | integer | required | Continuation index this frame answers. |
| `kind` | string | required | `metadata` or `entry`. |
| `record_id` | string | required | `metadata` for the metadata document; otherwise the canonical entry id. |
| `record_seq` | integer or null | required | `null` for metadata; the entry's durable storage sequence otherwise. |
| `total_bytes` | integer | required | Full byte length of the record being fragmented. |
| `offset` | integer | required | Byte offset of this fragment within the record. |
| `data` | string | required | Base64 of this fragment, at most 32768 encoded bytes. |

Source: (`client/daemon/transfer.gleam:323-344`).

The decoded fragment is at least one byte and at most 24576 bytes;
`offset + len(data)` never exceeds `total_bytes`; `total_bytes` never
exceeds 33554432. A metadata record's `total_bytes` never exceeds
2097152. Source: (`client/protocol.gleam:1411-1443`).

A record whose `total_bytes` exceeds what a client is willing to decode
MAY be drained and retained as a placeholder carrying its id, sequence
and size, rather than materialized. The reference terminal does this
above 4194304 bytes. Source: (`session_view/snapshot.gleam:415-420`).

#### 4.3.4 `snapshot_end`

```json
{"v":2,"reply_to":9,"event":"snapshot_end","body":{"snapshot_id":"3:0","index":7,"next_seq":42,"more_after":null}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `snapshot_id` | string | required | Transfer identity. |
| `index` | integer | required | The final continuation index. |
| `next_seq` | integer | required | Same value the header carried. |
| `more_after` | integer or null | required | For a `history` window, the sequence to pass as the next request's `after_seq`; `null` when the window is exhausted. Always `null` for a `lineage` window, which has no cursor. |

Source: (`client/daemon/transfer.gleam:253-263`) and
(`client/protocol.gleam:1446-1453`).

`more_after` is non-null only for a `history` window, and only when the
descriptor page came back full.
Source: (`client/daemon/transfer.gleam:378-386`).

#### 4.3.5 The metadata document

The metadata record is a JSON object. It is the coherent cut of session
state: everything a client needs besides the entries themselves.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `missing` | array of string | required | For an `escalations` window, the requested ids that had no cell. Empty for every other window, a `decided` window included. |
| `cells` | array | required | Register cells in the cut. |
| `usage` | object | required | Session running total, in the durable usage shape (section 5.9). |
| `message_count` | integer | required | Messages in the session. |
| `host_run_settings` | object | required | The host's effective run defaults. |
| `peers` | array | required | Presence roster at capture time; same shape as the `presence` event's entries. |
| `stream_preview` | object or null | required | A bounded, discontinuous sample of a live request, or `null`. |
| `pending_inputs` | array | optional | Host-held input ordered by priority and arrival; empty authoritatively clears the queue. |
| `tool_availability` | object or null | optional | Actual registered names, optional code-mode boot diagnostic, and bounded extension startup refusals. |

Source: (`client/gateway.gleam:1418-1462`).

Each cell:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `namespace` | string | required | Register namespace. |
| `key` | string | required | Register key. |
| `seq` | integer | required | Sequence of the write that set this cell. |
| `value` | any | required | The cell's payload, verbatim. |

Source: (`client/gateway.gleam:1439-1448`).

For a `recent`, `catch_up` or `history` window, the cells cover strand
configuration, strand leaves, strand state, each strand's last result,
the client fact prefix, pending escalations, and the open operation's
state and metadata. Source: (`client/gateway.gleam:1316-1348`).

For an `escalations` window, the cells are exactly the requested
escalation records, and nothing else.
Source: (`client/gateway.gleam:1383-1394`).

`stream_preview`, when present, carries `revision`, `operation`, `generation`,
`kind`, `text` and `discontinuous: true`. Older recordings may omit generation
and kind. Because it is discontinuous, a client MUST
render it as a standalone sample and MUST NOT concatenate two samples.
Source: (`client/gateway.gleam:1874-1882`).

`pending_inputs` rows contain `id`, `strand`, `kind` (`steer` or `queue`),
and `text` (at most 512 UTF-8 bytes). The ID combines connection and request
identity; repeated text is not interchangeable. The host retains the full
message and author. Unadmitted input has the gateway's transient lifetime.
`tool_availability` contains `registered` (names), `code_mode_issue` (text
or null), and optional `extension_refusals` (protocol 055). A missing refusal
list means no reported refusals; a present list holds at most 32 strings of
2048 UTF-8 bytes each. Wrong types or excess bounds refuse the whole capture.
Each assembly notice names the extension, its refusal and the existing
remove-then-install guidance. Above 32 refusals, the first 31 are followed by
a notice pointing at `loom ext list`. These immutable startup observations
reach every attachment and reconnect. Strand configuration still decides
which registered tools are enabled.

### 4.4 `subscribe`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session` | string | required | Canonical session id. MUST equal the one in the route. |
| `from_seq` | integer | optional | Ignored by the authenticated transport. |

Source: (`client/protocol.gleam:777-781`).

```json
{"v":2,"id":1,"cmd":"subscribe","body":{"session":"0198c0de-0000-7000-8000-000000000001"}}
```

The reply is `snapshot_begin` with `window` `recent`. The window is at
most 100 of the newest entry descriptors, and it is not the parent
closure of anything: a client MUST expect entries whose parents it does
not hold, and MUST index entries by id and parent rather than assuming a
single strand's chain. Source: (`client/gateway.gleam:1378-1381`) and
(`storage/snapshot.gleam:42`).

A `session` that is not this attachment's own is refused with the code
`wrong_session`. Source: (`client/gateway.gleam:2988`).

`from_seq` exists in the command's decoder for the in-process host
fixture, where it selects a resume reply. Over the authenticated
transport it is not read: the reply is always a fresh `recent`
transfer, and reconciliation is `catch_up`.
Source: (`client/gateway.gleam:1260-1269`).

### 4.5 `catch_up`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `from_seq` | integer | required | Lower bound of the reconciliation interval. |

Source: (`client/protocol.gleam:783-786`).

```json
{"v":2,"id":7,"cmd":"catch_up","body":{"from_seq":42}}
```

The reply is `snapshot_begin` with `window` `catch_up`, followed by a
transfer carrying fresh metadata and every entry in the interval.

The interval is `[from_seq, new_next_seq)`. The server converts
`from_seq` into the reader's exclusive lower bound by subtracting one,
so a client passes the `next_seq` of the cut it last adopted.
Source: (`client/daemon/transfer.gleam:134-137`).

A `catch_up` whose interval is empty still costs a metadata capture and
still returns a complete transfer. That is deliberate: metadata-only
changes, such as a configuration change or a strand's leaf moving,
matter even when no entry was written. A client MUST reconcile on a
schedule rather than only when it has evidence that an entry exists.

A client MUST deduplicate entries by storage sequence. Overlapping
catch-up intervals are legal.

### 4.6 `history`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `after_seq` | integer | required | Exclusive lower bound. |
| `before_seq` | integer | required | Exclusive upper bound. |

Both MUST be non-negative. Source: (`client/protocol.gleam:771-775`).

```json
{"v":2,"id":14,"cmd":"history","body":{"after_seq":0,"before_seq":11}}
```

The reply is `snapshot_begin` with `window` `history`, then metadata,
then one ascending page of at most 100 entry descriptors between the
bounds. Source: (`client/daemon/transfer.gleam:138-140`) and
(`storage/snapshot.gleam:42`).

When the page came back full, `snapshot_end` carries `more_after` set to
the last sequence delivered. A client requesting the next page passes
that value as `after_seq` and keeps the same `before_seq`.
Source: (`client/daemon/transfer.gleam:378-386`).

`history` does not move the client's adopted history cursor. It fills in
older entries beside the window a `subscribe` or `catch_up` established.

#### 4.6.1 `history_lineage`

The read of one strand's records. A `history` page is an interval of the
session's sequence and holds every strand's records in it, so reading one
strand's turns through it costs a read for every hundred sequences between them,
however few of the strand's own there are. `history_lineage` walks the strand's
own parent links instead (protocol-change/072).

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `from` | string | required | The identity of the newest entry the reply may hold. |

A client names a strand by its leaf, which the cut's metadata gives, and pages
by naming the parent of the oldest record it holds. A `from` that is not an
entry identity is refused with `bad_request`.

```json
{"v":2,"id":17,"cmd":"history_lineage","body":{"from":"0198c0de-0000-7000-8000-0000000000a1"}}
```

The reply is `snapshot_begin` with `window` `lineage`, then metadata, then one
ascending page of the records on the path from `from` down its parent links, at
most 100 descriptors and at most 2 MiB of payload past the first record (which
is always returned, so a record larger than the bound still has a page). The
newest record of the page is `from` itself. A client MUST refuse a page whose
newest record is another entry. An entry the store does not hold, or one at or
above the transfer's `next_seq`, has no records, and the page is empty.

`snapshot_end` carries `more_after: null`. The next page is a request of its
own, from the parent of the page's oldest record, which the client reads from
that record's payload. A record the client cannot decode (over the presentation
limit) names no parent, so a walk ends there.

The command is read-only. An observer's attachment may issue it, and it is
authorized per frame as `history` is. Naming an entry reveals nothing a
`history` interval over the same sequences would not.
Like `history`, it does not move the client's adopted history cursor.

### 4.7 `escalations_get`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `ids` | array of string | required | One to eight escalation ids. Each is non-empty and at most 256 bytes. |

An empty array, more than eight ids, or a non-string element refuses the
command with `bad_request`. Duplicate ids are collapsed.

An id holding a slash is `<orchestrator>/<id there>`, the identity of a child's
request on another orchestrator (protocol-change/089). It is read from the
register `remote-escalation/<id>` as well as `escalation/<id>`, and is missing
only when neither holds a cell. A local id never holds a slash.
Source: (`client/protocol.gleam:744-764`).

```json
{"v":2,"id":15,"cmd":"escalations_get","body":{"ids":["esc-1","esc-2"]}}
```

The reply is `snapshot_begin` with `window` `escalations`, followed by a
metadata-only transfer: the found cells, each with its current register
sequence and resolution origin, plus a `missing` array naming the ids
that had no cell. No entry descriptors follow.
Source: (`client/gateway.gleam:1421-1436`).

A client applies the result to those questions only. It MUST NOT replace
its history cursor or its pending-escalation projection from an
escalations transfer. A missing record names no author.

#### 4.7.1 `escalations_decided`

The body is empty. Any field refuses the command with `bad_request`.

```json
{"v":2,"id":16,"cmd":"escalations_decided","body":{}}
```

The reply is `snapshot_begin` with `window` `decided`, followed by the
same metadata-only transfer an `escalations_get` returns: the cells of
the session's decided escalations, oldest first, each with its current
register sequence and resolution origin, and an empty `missing` array. A
decided escalation is one whose status is `approved`, `rejected` or
`consumed`; a pending one is never in the answer, because the pending
ones already arrive with every capture. The server keeps the newest
sixteen by register sequence and drops the rest, which is the number of
resolved records a client's approval ledger holds. No entry descriptors
follow.

The read exists for a client that opens after a request was decided. It
never saw the request pending, so it has no id to give `escalations_get`.
A client folds the cells into the same ledger it fills from
`escalations_get`, keyed by escalation id, so a decision it saw live and
reads again is one record. A cell's `value.scope.strand` names the strand
whose call raised the request. If the selection exceeds the metadata
budget (1024 cells or 1 MiB), the transfer is refused with `snapshot_failed`
and the client keeps only the decisions it saw live.

An observer may send it: it is a read, and the decision rows it supplies
are the ones the live path already shows every attachment. Authority is
checked at admission like any other command. A client MUST NOT replace its
history cursor or its pending-escalation projection from a `decided`
transfer.

### 4.8 `snapshot_next`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `snapshot_id` | string | required | The transfer this credit belongs to. |
| `index` | integer | required | The continuation index being granted. |

Source: (`client/protocol.gleam:765-770`).

```json
{"v":2,"id":2,"cmd":"snapshot_next","body":{"snapshot_id":"3:0","index":0}}
```

Each accepted `snapshot_next` yields exactly one `snapshot_chunk` or one
`snapshot_end`. A mismatched `snapshot_id`, a mismatched `index`, or an
expired transfer is refused with `stale_snapshot`.
Source: (`client/gateway.gleam:1528-1543`) and
(`client/gateway.gleam:1556-1565`).

On `stale_snapshot` a client MUST discard the partial transfer and begin
a new one. The server has already dropped its own state.

### 4.9 Mutating commands

Over the authenticated transport, a mutation's reply is a
`mutation_outcome` rather than the durable record it produced. The
record itself travels the credited transfer path, which is the one place
the size bound and the retention window are enforced.
Source: (`client/gateway.gleam:2660-2671`).

Three statuses exist.

| Status | Meaning | Commands |
|---|---|---|
| `admitted` | The command was accepted and its durable write is under way. Not proof that it committed. | `prompt`, `prompt_content`, `steer`, `follow_up`, `abort`, `compact` |
| `committed` | The durable transition has landed. | `approve`, `deny`, `fork`, `create_strand`, `navigate`, `set_config` |
| `queued` | The server holds the message in memory and will submit it when the strand goes idle. | `prompt`, `prompt_content` on a busy strand |

Source: (`client/gateway.gleam:2661-2667`),
(`client/gateway.gleam:4144-4152`),
(`client/gateway.gleam:4330-4333`) and
(`client/gateway.gleam:3536-3543`).

`queued` is not a durable acknowledgement. A client MUST NOT render it
as one, and MUST clear its own queued state when the socket closes,
because the server's queue is process memory that a restart drops.
Source: (`client/gateway.gleam:631-640`).

#### 4.9.1 `prompt`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Target strand name. |
| `text` | string | required | The user turn's text. |

Source: (`client/protocol.gleam:788`) and
(`client/protocol.gleam:903-911`).

```json
{"v":2,"id":3,"cmd":"prompt","body":{"strand":"main","text":"add a retry to the fetcher"}}
```

Reply: `mutation_outcome` with status `admitted` on an idle strand, or
`queued` on a busy one.

A strand may hold at most four queued prompts. A fifth is refused with
`conflict` and the message `the strand is busy and its queue is full`.
Source: (`client/gateway.gleam:660`) and
(`client/gateway.gleam:3525-3535`).

Errors: `unknown_strand`; `conflict`; `bad_request` for an invalid
message; `internal`.

#### 4.9.2 `prompt_content`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Target strand name. |
| `content` | array | required | One or more user content blocks, in order. |

Source: (`client/protocol.gleam:789-801`).

```json
{"v":2,"id":18,"cmd":"prompt_content","body":{"strand":"main","content":[{"type":"text","text":"inspect this"},{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"}]}}
```

A block is either `{"type":"text","text":...}` with an optional
`textSignature`, or `{"type":"image","data":...,"mimeType":...}` where
`data` is base64. An empty array, an unknown block type, invalid base64,
an empty media type, or a field of the wrong type refuses the whole
command with `bad_request`; no partial message is admitted.
Source: (`client/protocol.gleam:887-901`).

The server appends exactly one user message, preserving block order. A
server that predates this command answers `unsupported`.

#### 4.9.3 `steer`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Target strand name. |
| `text` | string | required | Priority replacement instruction. |

Source: (`client/protocol.gleam:802`).

```json
{"v":2,"id":4,"cmd":"steer","body":{"strand":"main","text":"prefer exponential backoff"}}
```

The host puts the text ahead of ordinary queued turns, then stops the observed
operation. An idle steer starts a turn. Arrival order is preserved among steers,
and each strand has four steering slots independent of its four normal slots.
The reply is `queued`: custody is in gateway memory until the turn is admitted.
A gateway restart may lose unadmitted input. `pending_inputs` and
`input_queue_changed` expose the current queue without guessing from entries.
See [protocol 022](../protocol-change/022-human-input-priority.md).

#### 4.9.4 `follow_up`

Body is identical to `steer`. Source: (`client/protocol.gleam:1537`).

```json
{"v":2,"id":5,"cmd":"follow_up","body":{"strand":"main","text":"now add tests"}}
```

The turn uses the same normal host queue as `prompt`. On an idle strand it
starts a run. Stopping the current operation does not discard this queue.

#### 4.9.5 `abort`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Target strand name. |

Source: (`client/protocol.gleam:804-808`).

```json
{"v":2,"id":6,"cmd":"abort","body":{"strand":"main"}}
```

The server captures the current operation identity, marks that operation
cancelled and sweeps its effect plane, so its background jobs also stop.
Retries retain the same identity and cannot cancel a successor. Host-held
prompts and steers remain queued and are *halted*: nothing held starts when
the aborted operation retires. The next `prompt`, `follow_up` or `steer` from
any client on that strand joins the queue and releases the whole of it as one
successor run, so a client sees one `op_transition` sequence rather than one
per queued row ([protocol 033](../protocol-change/033-abort-halts-held-input.md)).
The per-priority queue bound does not refuse that release: it counts messages
waiting for a run, and this one ends the wait.
A strand with no live operation refuses with `conflict`.
Source: (`client/gateway.gleam:3805-3848`).

The durable `cancel_requested` transition reaches every subscriber
through the notice path; the reply itself is `mutation_outcome` with
status `admitted`.

#### 4.9.6 `approve`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `escalation_id` | string | required | The escalation being answered. |
| `grants` | array | required | The exact policy diff the client displayed. |
| `action` | string | required | The action digest the client displayed. The empty string when the record names no action. |
| `expected_seq` | integer | required | The record's register sequence as displayed. |

Source: (`client/protocol.gleam:809-826`).

```json
{"v":2,"id":16,"cmd":"approve","body":{"escalation_id":"esc-1","grants":[{"type":"network","network":{"mode":"proxy","allow":["registry.npmjs.org"],"proxy":"127.0.0.1:3128"}}],"action":"9f2c1a7b4e0d63859ac41d2f7b6e8035","expected_seq":11}}
```

All four fields are required. The server reads the record once, checks
the three echoes against it, and commits the approval guarded at that
same sequence, so a competing claim landing in between loses the commit
rather than passing unseen.
Source: (`client/gateway.gleam:3883-3915`).

Three checks, in order:

1. `expected_seq` MUST equal the record's current sequence. A mismatch
   is `stale_approval`. Source: (`client/gateway.gleam:8351`).
2. The record MUST still be pending. Otherwise the code is
   `not_pending`.
   Source: (`client/gateway.gleam:3941-3952`).
3. `action` MUST equal the record's action, and `grants` MUST be a
   subset of the denial's `wanted` diff. Narrowing is legal; widening is
   not. A failure of either is `stale_approval`.
   Source: (`client/gateway.gleam:3982-4009`).

A `stale_approval` reply carries the record as the server now holds it,
under `details.escalation`, in exactly the `escalation` event's body
shape. The command had no effect. A client re-renders its prompt from
those details and issues the command again; it needs no `catch_up` to
recover.
Source: (`client/protocol.gleam:1166-1168`).

A client MUST NOT reconstruct `grants` or `action` from anything but the
record it actually displayed to the person answering. The echo is what
makes consent a statement about a specific widening of a specific
action.

Reply on success: `mutation_outcome` with status `committed`.
Errors: `unknown_escalation`, `not_pending`, `stale_approval`,
`conflict`, `internal`.

**A request with a placement.** When the escalation record has a
`placement`, the question was raised by a child on another orchestrator
(protocol-change/089), and this session cannot commit the answer: the
other orchestrator owns the record. The session sends the answer there and
replies when it comes back. Everything above holds, with these
differences:

- `escalation_id` is the record's `escalation_id` as the event carried it,
  `<placement>/<id there>`, and `expected_seq` is the `seq` that event
  carried, which is the other orchestrator's sequence for the record.
- `grants` MUST be drawn from the record's `admitted` list, a subset of
  `denial.wanted`. A grant outside it is refused with `bad_request` and the
  words `outside the spawner's approval ceiling`, without leaving this
  session. The other orchestrator checks again against its own ceiling.
- `approve_for_session` is allowed to the session's owner and remembers the
  grants in the delegate session on the other orchestrator, not in this one.
- A `stale_approval` reply carries the record as the other orchestrator now
  holds it, under `details.escalation`, with the same `placement`.
- A reply that says the other orchestrator did not answer (`internal`) does
  not say whether the decision was applied. The client shows the record as
  it next arrives.

#### 4.9.7 `deny`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `escalation_id` | string | required | The escalation being answered. |
| `expected_seq` | integer | required | The record's register sequence as displayed. |

Source: (`client/protocol.gleam:827-832`).

```json
{"v":2,"id":17,"cmd":"deny","body":{"escalation_id":"esc-1","expected_seq":11}}
```

`deny` runs the same sequence check as `approve` and carries the same
`stale_approval` recovery. It echoes no diff, because a refusal
authorizes nothing. Source: (`client/gateway.gleam:4093-4128`).

Reply: `mutation_outcome` with status `committed`.

#### 4.9.8 `fork`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Source strand. |
| `scope` | string | required | `branch` or `tree`. |
| `name` | string | optional | Requested name for the new strand. |

Source: (`client/protocol.gleam:833-844`).

```json
{"v":2,"id":19,"cmd":"fork","body":{"strand":"main","scope":"branch","name":"alt-approach"}}
```

Both scopes fork in place: the new strand's leaf is the source strand's
current leaf, in the same session. `scope` is accepted and validated but
does not change the result today.
Source: (`client/gateway.gleam:2953-2954`) and
(`client/gateway.gleam:4154-4185`).

An absent `name` produces `<strand>-fork`. A name already in use is
given a numeric suffix rather than refused.
Source: (`client/gateway.gleam:4226-4240`).

Reply: `mutation_outcome` with status `committed`. The new strand
appears in the next transfer's metadata cells.

Errors: `unknown_strand`, `internal`.

#### 4.9.9 `create_strand`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `name` | string | optional | Requested name. Defaults to `strand-<n>`. |

Source: (`client/protocol.gleam:857-861`).

```json
{"v":2,"id":20,"cmd":"create_strand","body":{"name":"research"}}
```

The new strand is idle and copies its configuration from `main`, or from
the first existing strand when there is no `main`. Its per-turn thinking
level comes from the catalogue entry its model identity names rather
than from the copied strand's current level.
Source: (`client/gateway.gleam:4188-4223`) and
(`client/gateway.gleam:4308-4320`).

Reply: `mutation_outcome` with status `committed`.
Errors: `conflict` when the name exists, `internal`.

#### 4.9.10 `navigate`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand whose leaf moves. |
| `to_entry` | string | required | Canonical entry id to move the leaf to. |

Source: (`client/protocol.gleam:845-850`).

```json
{"v":2,"id":21,"cmd":"navigate","body":{"strand":"main","to_entry":"0198c0de-0000-7000-8000-000000000004"}}
```

A `to_entry` that is not a canonical entry id is `bad_request`; one that
does not exist is `bad_request` with the message `the navigation target
does not exist`.
Source: (`client/gateway.gleam:4351-4359`) and
(`client/gateway.gleam:4459-4462`).

Reply: `mutation_outcome` with status `committed`.

#### 4.9.11 `compact`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand to compact. |
| `instructions` | string | optional | Extra summarization instructions. |

Source: (`client/protocol.gleam:851-856`).

```json
{"v":2,"id":22,"cmd":"compact","body":{"strand":"main","instructions":"keep the API decisions"}}
```

The compaction cuts where an automatic one would cut and keeps what an
automatic one would keep. Source: (`client/gateway.gleam:4422-4439`).

Reply: `mutation_outcome` with status `admitted`.
Errors: `conflict` when the strand is busy or there is nothing to
compact, `unknown_strand`, `internal`.

#### 4.9.12 `set_config`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | optional | The strand to change. Required for per-strand keys. |
| `config` | object | required | The keys to set. |

Source: (`client/protocol.gleam:865-873`).

The accepted keys:

| Key | Value | Scope |
|---|---|---|
| `queue_mode` | `consume_all` or `one_at_a_time` | Session-wide run setting. |
| `tool_execution` | `sequential` or `parallel` | Session-wide run setting. |
| `model_name` | A catalogue name from the `models` listing | The named strand, or every strand when `strand` is absent. |
| `model` | `{provider, model_id}` | Requires `strand`. |
| `thinking_level` | A thinking level name | Requires `strand`. |
| `active_tools` | Array of tool names | Requires `strand`. Validated against the server's tool registry. |
| `machine` | `{executor, workspace}` or `null` | Session-wide, alone, owner only. Attaches or detaches a second machine (protocol-change/150). The reply and the `config` snapshot carry `machine`. |

Source: (`client/gateway.gleam:4630-4640`).

```json
{"v":2,"id":23,"cmd":"set_config","body":{"strand":"main","config":{"model_name":"baseten-oss"}}}
```

An unknown key is refused with `bad_request` and nothing is applied. An
unknown `model_name` is refused rather than resolved.
Source: (`client/gateway.gleam:4648-4657`).

Reply to the issuing connection: `mutation_outcome` with status
`committed`. Every other subscribed connection receives an uncorrelated
`snapshot` event with mode `config` carrying the authoritative new
value, so that shared settings converge without a round trip.
Source: (`client/gateway.gleam:4664-4673`).

#### 4.9.13 `models`

Body is `{}`. Read-only, so an observer MAY send it.
Source: (`client/protocol.gleam:864`).

```json
{"v":2,"id":24,"cmd":"models","body":{}}
```

Reply: a `snapshot` event with mode `models` (section 5.4). A server
with no configured catalogue answers an empty list rather than an error.
Source: (`client/gateway.gleam:4476-4488`).

#### 4.9.14 `schedules`

Body is `{}`. Read-only. Source: (`client/protocol.gleam:876`).

```json
{"v":2,"id":25,"cmd":"schedules","body":{}}
```

Reply: a `snapshot` event with mode `schedules` (section 5.5). The body
is deliberately empty because there is nothing to scope: an operator
watching a session is watching all of it. A server with no scheduling
plane answers an empty list.
Source: (`client/gateway.gleam:4513-4523`).

#### 4.9.15 `schedule_cancel`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `target` | string | required | The strand the schedule fires onto. |
| `name` | string | required | The schedule's own name. |

Source: (`client/protocol.gleam:877-882`).

```json
{"v":2,"id":26,"cmd":"schedule_cancel","body":{"target":"sub:main/reviewer-abc123","name":"heartbeat"}}
```

Both fields are required because the pair is the schedule's durable
identity; a cancel that guessed a target would name a different clock.

Only a schedule a strand created can be cancelled here. On success the
reply is the `schedules` listing as it stands after the cancellation, so
one round trip both acts and re-renders.
Source: (`client/gateway.gleam:4568-4570`).

Errors:

| Code | Cause |
|---|---|
| `bad_request` | No such schedule fires onto that target. A name never used and a name already cancelled are the same absence. |
| `conflict` | The named schedule is an operator `[[schedule]]` table. Those are edited in the configuration file and take effect on restart. |
| `unsupported` | The server has no scheduling plane. |
| `internal` | The scheduling store could not be read. |

Source: (`client/gateway.gleam:4550-4607`).

---

#### 4.9.16 `notes`

This read-only auxiliary command takes `{"strand":"main"}` and replies with
`snapshot` mode `notes`, containing `board`. The board has `strand`, `as_of`
(the session revision read), `total` (all note cells), and `notes` (newest-write
first). Each row has `key`, `seq`, `text`, and `extent`, either `complete` or
`excerpt`. Values are at most 4096 UTF-8 bytes; encoded rows total at most
48000 bytes. `total` may exceed the displayed count. A row's `seq` cannot
exceed `as_of`.

The separate storage capture is bounded to 1 MiB and 1024 cells. Exceeding it
returns `notes_too_large` for this view; conversation capture remains available.
A client must label excerpts and omissions and must not equate an older
run-start digest with this current observation. See
[protocol 023](../protocol-change/023-current-client-observations.md).

#### 4.9.17 `queued_input`, `edit_queued_input`, `remove_queued_input`

`queued_input` takes `strand` and the opaque held item `id`. Its `snapshot`
mode is `queued_input`, and `board` contains the complete `text`, `revision`,
`kind`, and `attachment_count` alongside both identities. Only the original
submitting principal, currently allowed to mutate the session, can read or
edit the item. Owner status does not override another principal's authorship.
Ordinary `pending_inputs` includes a per-recipient `editable` flag and revision.

`edit_queued_input` takes `strand`, `id`, `expected_revision`, and replacement
`text`. A successful compare-and-swap preserves position, priority, author,
timestamp, and images, increments revision, and replies with `mutation_outcome`
status `queued`. A stale or drained item returns `conflict`. Full encoded
boards must fit 48,000 bytes; oversized text is refused rather than excerpted.
An uncertain edit must be explicitly reconciled, never resubmitted as a new
prompt. See [protocol 024](../protocol-change/024-edit-queued-input.md).

`text` is what the person typed, before a skill command was expanded, in this
read and in `held_input_returned`. An edit replaces the one text block of what
was typed, keeps every image where it was, and expands the result as a submit
would. An item with more than one text block, and a queued answer to an ask,
carry `"locked": "yes"` in the read and in `pending_inputs`, and an edit of one
answers `queued_input_locked`; it can still be removed. `editable` keeps its
meaning. See [protocol 135](../protocol-change/135-session-insights.md),
section 10a.

`remove_queued_input` takes `strand`, `id`, and nonnegative
`expected_revision`. The same mutable-author check applies. A successful
comparison withdraws only that item and replies with `mutation_outcome` status
`removed`; `input_queue_changed` invalidates all peers' captures. Remaining
items retain their order, content and revisions. A stale, drained or previously
removed identity returns `conflict`. Removing the final item retires its queue
and halt. Running work is unaffected. See
[protocol 088](../protocol-change/088-queued-input-removal.md).

#### 4.9.18 `worktree_diff`

This subscribed owner-only read takes an empty body and uses the attached
session's workspace and sandbox policy. The ordinary reply is `snapshot` mode
`worktree_diff`, with `board: {status: "pending", request_id: Int}`. The final
snapshot is a push with no `reply_to`; its board retains that request ID and
has status `ready` or `failed`. A final failure supplies `code` and `message`.

A ready board contains `source: "git"`, `observed_at_ms`, `repository`,
`entries`, `total`, `omitted`, and `extent`. Each entry contains literal `path`,
`index_status`, `worktree_status`, `patch`, `kind`, and `extent`. At most 24 files
and 40,960 encoded bytes are returned; files whose patch the capture deadline
does not reach are counted in `omitted` and the board is `limited`. Patches compare staged and unstaged
changes together against a pinned HEAD; untracked and unborn files are
additions. Concurrent filesystem reads are an observation, not an atomic
snapshot. See [protocol 025](../protocol-change/025-worktree-observation.md)
for closed vocabularies, exact limits, and cancellation ownership.

Newer hosts also include `committed: {message, patch, extent}`. This is a
bounded commit patch stream since the session's durable first-activation Git
baseline, separately selectable from current file status. It shows at most 24
commits and four KiB of patch text, explicitly labelling that scope and byte
truncation. Merge patches compare the first parent so resolution changes remain
visible. Missing or unrelated starting revisions produce an unavailable notice;
commit timestamps are never used to invent a baseline. Older hosts may omit the
field. See [protocol 029](../protocol-change/029-session-commit-observation.md).

#### 4.9.19 `live_jobs`

This read takes `strand` and returns `snapshot` mode `live_jobs`, with a
`board` containing `strand`, `observed_at_ms`, `jobs`, `total`, and `omitted`.
Each job supplies `id`, `state`, `started_by`, `command_excerpt`, `age_ms`, and
`deadline_ms`. States are `starting`, `running`, and `draining`; the originating
operation is independent of the strand's current operation. The existing jobs
actor returns at most four rows. An unavailable actor is an error rather than
an empty roster. See [protocol 026](../protocol-change/026-live-jobs-observation.md).

#### 4.9.20 `skills`

This subscribed read takes an integer `offset`, starting at zero. Observers
may request it. The reply is `snapshot` mode `skills`, with a `board` containing
`offset`, `skills`, and `next`. Each row has `name`, `description`, and
`argument_hint`; no instruction body is included. Rows are sorted by name and
include only skills that permit explicit invocation.

```json
{"v":2,"id":30,"cmd":"skills","body":{"offset":0}}
{"v":2,"reply_to":30,"event":"snapshot","body":{"mode":"skills","board":{"offset":0,"skills":[{"name":"explain-change","description":"Explain a code change to a reviewer.","argument_hint":"[change]"}],"next":null}}}
```

The encoded row array fits 48,000 bytes. `next` is null when complete; otherwise
it equals `offset` plus the returned row count and advances strictly. Request
that offset to continue. An offset outside zero through the visible count is
`bad_request`. An empty library returns an empty final page. Clients clear the
catalogue when replacing their session attachment.

Explicit `/name arguments` uses the existing prompt commands. A recognized
skill expands before admission, preserving the message origin and remaining
content blocks. Hidden skills refuse explicit invocation; unknown slash text
remains ordinary input for clients with their own command language. See
[protocol 027](../protocol-change/027-markdown-skills.md) for capture, invocation
flags and expansion limits.

#### 4.9.21 `context`

`{strand: string}` reads the current model window and projected context with
ordinary session-read authority. The pending reply uses mode `context`; the
final push carries the same `board.request_id` without `reply_to`. It shares
`worktree_diff`'s worker slots, fourteen-second deadline, socket cancellation,
and delivery revalidation. Worktree authority remains owner-only.

A ready board includes `strand`, `as_of`, `model`, positive `context_window`,
`used_tokens`, `basis`, `compaction_used_tokens`, nullable `checkpoint_at`,
`reserve_tokens`, `categories`, `items`, `items_total`, and `items_omitted`.
Category rows carry `name` and `tokens`; items also carry `category`. Counts are
nonnegative. The board is bounded to 48,000 encoded bytes; omitted detail never
changes the aggregate estimates. A failed observation is unavailable, not zero.

`reported_plus_estimate` reuses the newest usable provider total and estimates
newer messages. `estimated` prices the pinned system prompt, active definitions,
and projected messages when no post-compaction baseline exists. Component
estimates are independent; they are not normalized to the headline. The provider
total includes output and already includes static context. See
[protocol 030](../protocol-change/030-context-observation.md) for the complete
accounting contract and limits.


#### 4.9.22 `goal_set`

Body is `{objective: string, token_budget: integer, check?: string}`. This mutation pins or
replaces the session's goal; the reply on success is the `goal` snapshot of
section 4.9.27 carrying the fresh board, which is the committed outcome —
one round trip, the way `schedule_cancel` answers with the schedule listing
rather than with a bare `mutation_outcome` and a second read. The `objective` is non-empty after trimming and at most
4,000 characters; `token_budget` is a positive integer, because the goal
has no unbudgeted form and a zero is a typo rather than a wish. Setting the
same objective again replaces the budget and keeps the accounting; a changed
objective starts the accounting over. A server that routes no advisor
answers `code_unsupported`, because a goal without its reviewer is not a
state the operator can steer.

`check` is the optional shell command the harness runs before each goal feed
(section 4.9.27). It is bounded at 1,000 characters, refused in words with
both counts, and an absent one leaves whatever check the goal already carries
— so a `goal_set` that changes only the budget does not clear the check. Use
`goal_check` to change the check on its own. See [protocol
044](../protocol-change/044-session-goals.md).

```json
{"v":2,"id":31,"cmd":"goal_set","body":{"objective":"land the migration","token_budget":400000}}
{"v":2,"reply_to":31,"event":"snapshot","body":{"mode":"goal","board":{"status":"active","reason":null,"...":"..."}}}
```

#### 4.9.23 `goal_get`

Body is `{}`. Read-only, so an observer MAY send it. The reply is a
`snapshot` with mode `goal`. A session with no goal answers a board whose
`status` is `"none"`; a store that will not answer is `unavailable`, never a
positive empty. The read never changes the goal.

#### 4.9.24 `goal_check`

Body is `{command?: string}`. This mutation sets the command the harness runs
before each goal feed, and answers with the fresh board. A body with no
`command`, or one whose command is empty after trimming, clears the check;
the command is bounded at 1,000 characters, refused in words with both
counts. It requires a pinned goal and refuses `bad_request` without one.

It is a command of its own rather than only an argument to `goal_set` because
`goal_set` with an unchanged objective is defined as a refresh, and a refresh
clears the loop's bound counters: an operator who wants the reviewer to start
seeing `make check` should not have to reset the loop's accounting to ask for
it.

```json
{"v":2,"id":32,"cmd":"goal_check","body":{"command":"make check"}}
{"v":2,"id":33,"cmd":"goal_check","body":{}}
```

#### 4.9.25 `goal_clear`

Body is `{}`. This mutation clears the goal whatever its status and answers
with the fresh board, which is its committed outcome. A late verdict against a cleared goal is
refused in its tool result rather than acted on.

#### 4.9.26 `goal_pause`, `goal_resume`

Both take `{}`. `goal_pause` holds the goal; pausing a paused goal is a
committed no-op. `goal_resume` continues a paused or budget-tripped goal and
answers with the fresh board; on an idle primary the resumed loop offers its reviewer
the goal feed again, so a resume does not wait on the operator's next
prompt. A complete goal refuses `conflict`-classed `bad_request`, because
completion is the reviewer's verdict, not a status to undo.

#### 4.9.27 The `goal` snapshot

Every committed mutation and every `goal_get` answers with this board.

```json
{"v":2,"reply_to":31,"event":"snapshot","body":{"mode":"goal","board":{"status":"paused","reason":"aborted","because":"you aborted the run the goal loop had started","objective":"land the migration","token_budget":400000,"tokens_used":51200,"cost_used":0.41,"continuations":3,"created_ms":1726000000000,"updated_ms":1726003600000,"reviewer_note":null,"check":"make check","last_check":{"command":"make check","status":1,"not_finished":null,"output":"stdout:\nFAIL client","ran_at_ms":1726003500000},"observed_at_ms":1000}}}
```

`status` is one of `none`, `active`, `paused`, `budget_limited` or
`complete`.

`reason` is why a stopped goal stopped, and it is present because the status
word alone does not say. A `paused` goal carries `operator`, `aborted`,
`zero_progress` or `reviewer_unresponsive`; a `budget_limited` one carries
`token_budget` or `continuation_cap`; `active`, `complete` and `none` carry
null. `because` is the same fact as one sentence, rendered server-side so a
client does not have to word six cases and so the operator's panel, the
wrap-up the primary reads and the refusals the reviewer reads cannot disagree.
A client that does not recognize a reason word should show `because`.

`tokens_used` is the primary strand's accounted spend, and `cost_used` is its
dollar cost; the reviewer's own spend is never in either. `reviewer_note` is
the text the reviewer sent with its terminal verdict, null until one lands.
`check` is the command the harness runs before each goal feed, or null when
the operator pinned none. `last_check` is what its last run produced, or null
when none has run under this goal: `command` is the command that actually ran,
which may differ from the pinned one when the operator has just changed it;
exactly one of `status` and `not_finished` carries a value, because a run the
harness stopped has no exit status at all and a number invented for one would
read as the command's own verdict on the work; `output` is a bounded tail of
what it printed, already clipped server-side. The same run is what the
reviewer was shown, from the same cell, so the panel and the reviewer cannot
be told different stories.

The board deliberately does not carry the loop's phase or its other bound
counters: those are the harness's own bookkeeping, and an observer has no
transition for them. See [protocol
044](../protocol-change/044-session-goals.md) for the loop these fields
report and the bounds that trip `budget_limited`.

#### 4.9.28 `block_summaries`

A subscribed, read-only command that observers may send. It reads the
stored summaries of up to 32 committed blocks by exact key.

```json
{"v":2,"id":61,"cmd":"block_summaries","body":{"blocks":[{"entry":"0198c0de-0000-7000-8000-000000000006","block":0},{"entry":"0198c0de-0000-7000-8000-000000000009","block":2}]}}
{"v":2,"reply_to":61,"event":"snapshot","body":{"mode":"block_summaries","board":{"summaries":[{"entry":"0198c0de-0000-7000-8000-000000000006","block":0,"text":"The agent traces the retry path and settles on a bounded backoff around the fetch."}]}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `blocks` | array | required | One to 32 blocks. |
| `blocks[].entry` | string | required | An entry id in canonical form. |
| `blocks[].block` | integer | required | The block's zero-based index in the entry's message `content`. |

A body outside these bounds is `bad_request`; duplicates collapse. The
reply's `board.summaries` holds `{entry, block, text}` for each named block
that has a stored summary, in the order asked. A block with none is absent;
its absence claims nothing. A failed storage read is `unavailable`. A
server that does not know the command answers `unsupported`, and a client
SHOULD stop asking for the rest of the attachment. See
[protocol 050](../protocol-change/050-reasoning-summaries.md) and
section 5.19.

#### 4.9.29 `permissions` and `permission_forget`

What a session remembers for its operator: the filesystem and network
permissions, and the exact-action consents, that an approval for the session
(`approve` with `scope: "session"`) left behind, each with who approved it.
Neither command is a read an observer may make, and both are the daemon
owner's alone, as is `approve` with `scope: "session"`. The listing names
principals and credentials, and forgetting is a mutation, so an observer
attachment or an authenticated member is refused with `forbidden`, and neither
runs while the session is draining.
See [protocol 073](../protocol-change/073-web-session-grants.md).

```json
{"v":2,"id":62,"cmd":"permissions","body":{}}
{"v":2,"reply_to":62,"event":"snapshot","body":{"mode":"permissions","board":{"seq":9,"grants":[{"grant":{"type":"readable_root","path":"/repo"},"provenance":{"by":{"principal":"alice","name":"Alice"},"via":{"kind":"login","fingerprint":"9c1e0f2ab3d4e5f6"},"at_ms":1790000000000}}],"actions":[]}}}
```

The board's `seq` is the sequence of the general fact, or `null` while the
session remembers none. `grants` holds each permission in the grant
vocabulary of section 5.10, with its `provenance`, which is `null` for a
permission remembered before approvals were attributed. A provenance's `via.kind`
is `login` (a browser sign-in), `device` (a bearer credential, the terminal's)
or `none`, and the fingerprint is the first sixteen digits of the credential's
digest. `actions` holds each exact-action consent as `{id, seq, tool, strand,
preview, provenance}`, where `id` names the consent to a forget, `seq` is the
sequence it was read at, and `tool`, `strand` and `preview` are `null` for a
consent that predates them. Each list holds at most 100 rows.

```json
{"v":2,"id":63,"cmd":"permission_forget","body":{"target":{"kind":"grant","grant":{"type":"readable_root","path":"/repo"}},"expected_seq":9}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `target.kind` | string | required | `grant`, `action` or `all`. |
| `target.grant` | object | for `grant` | One permission, as the listing carried it. |
| `target.id` | string | for `action` | A consent's `id`, lower-case hexadecimal. |
| `expected_seq` | integer | for `grant` and `all` when the fact exists; always for `action` | The sequence the listing carried: the general fact's for `grant` and `all`, the consent's own for `action`. |

The edit is one transaction through the session's writer, guarded by the
sequences the operator saw. A cell that moved since, or a grant or consent
already gone, is `conflict` and nothing is written; the client reads again. A
forget of everything when nothing is remembered succeeds with the empty list. A malformed
target, including a consent id that is not hexadecimal, is `bad_request`. On
success the reply is the `permissions` snapshot that remains, so one round
trip both acts and redraws. A forget does not reach a call that is already
running with the authority it captured.

#### 4.9.30 `profile_get` and `profile_set`

The session's model role profile (`[profiles.<name>.roles]` of the daemon's
configuration, [protocol 076](../protocol-change/076-config-profiles.md)) and the
profiles it may switch to. See
[protocol 082](../protocol-change/082-session-profile-switch.md).

```json
{"v":2,"id":64,"cmd":"profile_get","body":{}}
{"v":2,"reply_to":64,"event":"snapshot","body":{"mode":"profile","profile":"codex","available":["codex","codex-blue"]}}
```

`profile_get` has an empty body and is a read. The reply is a `profile` snapshot
(section 5.2): `profile` is the profile the session routes its roles by and is
absent for the configuration's default roles, and `available` is the profile
names the configuration defines now, sorted. The names are read from the file at
each request.

```json
{"v":2,"id":65,"cmd":"profile_set","body":{"profile":"codex-blue"}}
{"v":2,"reply_to":65,"event":"snapshot","body":{"mode":"profile","profile":"codex-blue","available":["codex","codex-blue"],"moved":1}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `profile` | string | optional | The profile to switch to: a lowercase letter, then lowercase letters, numbers, `_` or `-`, at most 32 characters. Absent means the default roles. A present value that is not a profile name, including null and the empty string, is refused as `bad_request` and never read as the default. |

`profile_set` is the session owner's alone. An observer is refused as for every
mutation, and an authenticated member is refused with `forbidden`. It saves the
profile with the session's registration, moves the strands that held the old
profile's model for a role to the new profile's, replies, and then stops and
reopens the session so that every role is built from the new profile. The reply
carries `moved`, the number of strands moved, and a client that sees it MUST expect
the connection to close and reattach by opening the session again. A strand whose
model was chosen with `set_config` `model_name` and is not the head of any role of
the old profile is left where it is.

Errors: `bad_request` for a malformed name, and for a name the configuration does
not define, with the sentence that lists the ones it does; `conflict` while any
strand has a running operation, because the restart would end it; `forbidden` for
a member; `unsupported` for a session with no daemon behind it; `internal` when the
registration could not be written, in which case nothing changed, or when the
strands could not be moved after it was written. A `profile_set` to the profile
the session already has is answered with the listing, as `profile_get`, and
changes nothing.

#### 4.9.31 `btw`

`btw` asks an attachment-private side question while its strand keeps working.
Its required body fields are `strand`, `action` (`read`, `ask`, `refresh`,
`clear`, or `cancel`), and `text` (ignored for actions other than `ask`). All
five actions require operator authority, including reads. Each successful action returns a
correlated `snapshot` with `mode: "btw"` and a `board` containing `strand`,
`snapshot`, `model`, `status`, `notice`, and `exchanges`; each exchange has
`question` and `answer` text. Clients poll reads while status is `running`.

The first ask freezes the latest effective dispatched request and any settled
text-only answer. Follow-ups retain that base until explicit refresh. Side
inference cannot execute tools or write main transcript entries. Disconnect
cancels and forgets the attachment's history. See
[protocol 087](../protocol-change/087-btw-side-queries.md) for the wire addition,
limits and lifecycle, and [side queries](architecture/side-queries.md) for the
implementation boundary.

#### 4.9.32 `proposals_get` and `proposal_decide`

The standing rules a model has suggested with its `propose` tool, and a
person's decisions on them. A proposal is queued and waits; nothing is written
until a person approves it, and what an approval writes is `loom-rules.md`, a
file the host owns beside the domain's memory store, which later sessions carry
in their system prompt. The model never names the file and the workspace's
`AGENTS.md` and `CLAUDE.md` are never written. See
[protocol 086](../protocol-change/086-memory-proposals.md).

Both commands are the daemon owner's alone and neither is a read an observer
may make: the proposals are model-authored text a person is about to turn into
a rule, so an observer attachment or an authenticated member is refused with
`forbidden`.

```json
{"v":2,"id":66,"cmd":"proposals_get","body":{}}
{"v":2,"reply_to":66,"event":"snapshot","body":{"mode":"proposals","board":{"proposals":[{"id":"prop-0123456789","kind":"rule","target":"loom-rules.md","base_digest":"cbf29ce484222325-0","old":"","new":"Run make check before pushing.","rationale":"it failed twice","source":{"session":"sess-01","entry":"0198c0de-0000-7000-8000-000000000003"},"created_ms":1790000000000,"state":"pending"}],"pending":1,"limit":64}}}
```

The board holds the proposals the host keeps, newest first (at most 64 pending
and the newest 100 decided), the number of all proposals that are `pending`, and
`limit`, the most that may be pending at once. The encoded board is kept within
48,000 bytes by leaving out the oldest decided rows first and then the oldest
pending ones. `omitted`, an integer, counts the rows left out; it is absent when
none were, and a client that does not know it MAY ignore it. A client that shows
the list SHOULD say that `omitted` older proposals are not shown when it is
positive. The queue is a reserved fact prefix outside the snapshot's captures, so
a full queue never prevents an attach. A row is:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `id` | string | required | `prop-` and ten lower-case hexadecimal digits. |
| `kind` | string | required | `rule`, or `config` for an edit to the `loom.toml` the proposing session loaded ([protocol-change/092](../protocol-change/092-config-proposals.md)). A client MUST show a kind it does not know as unknown rather than refuse the board, and MUST NOT offer a decision on it. |
| `target` | string | required | For `rule`, the rules file's name, `loom-rules.md`, a name and never a path. For `config`, the configuration's absolute path; only a session that loads that file approves it. |
| `base_digest` | string | required | The digest of the target file's exact text when the proposal was judged. An approval is applied only to a file that still has it. |
| `old` | string | required | Existing rule text to replace, which matched the file exactly once when proposed. Empty means the proposal appends `new` as a new rule. |
| `new` | string | required | The rule text, at most 2048 bytes. |
| `rationale` | string | required | Why, in the model's words, for the reviewer. |
| `source` | object | required | `{session, entry}`: the proposing session's id, and `entry`, the id of the entry that prompted the proposal, which is absent when the model named none. |
| `created_ms` | integer | required | Milliseconds since the epoch. |
| `state` | string | required | `pending`, `approved`, `rejected` or `stale`. Only `pending` can change. |

```json
{"v":2,"id":67,"cmd":"proposal_decide","body":{"id":"prop-0123456789","decision":"approve"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `id` | string | required | A proposal's `id`. |
| `decision` | string | required | `approve` or `reject`. Anything else is `bad_request`. |

The reply is the `proposals` snapshot as it now stands, so one round trip both
acts and redraws. A rejection records the decision and writes nothing. An
approval applies the exact edit to the rules file atomically if, and only if,
the file still has the proposal's `base_digest` and `old` still matches exactly
once; otherwise nothing is written and the proposal comes back `stale`. A stale
proposal is an answer, not an error. Errors: `bad_request` for an id that names
no proposal, `conflict` when the proposal was decided already or another
decision settled it first (so a second approval applies nothing twice),
`internal` when the rules file could not be read or written, in which case the
proposal stays pending, and `unsupported` for a host with no proposal queue.

An approved rule reaches sessions opened afterwards and not the running one,
because a session's system prompt is pinned for its life.

#### 4.9.33 `memory_get`

A read-only snapshot of what the daemon remembers for the session's workspace
and what each run receives of it: the effective `[memory] inject` mode, the
size of each file a run may read, the newest typed notes, the approved rules,
and how many proposals wait. Nothing here changes anything. A note's body is
not in the board; the model reads one with `history_search kind=note`. See
[protocol 087](../protocol-change/087-memory-overview.md).

The command is the daemon owner's alone and is not a read an observer may
make: the rows are model-authored text and the rules are standing instructions,
so an observer attachment or an authenticated member is refused with
`forbidden`. A host with no overview answers `unsupported`.

```json
{"v":2,"id":68,"cmd":"memory_get","body":{}}
{"v":2,"reply_to":68,"event":"snapshot","body":{"mode":"memory","board":{"inject":"notes","receives":[{"file":"loom-rules.md","state":"injected","bytes":512},{"file":"loom-memory.notes","state":"injected","bytes":380}],"notes":{"state":"ok","total":2,"omitted":0,"rows":[{"kind":"decision","date":"2026-10-11","title":"Use CBOR","description":"wire format choice","legacy":false},{"kind":"fact","date":"2026-10-02","title":"the retry ladder lives in serve","description":"","legacy":true}]},"rules":{"state":"ok","total":1,"omitted":0,"rows":[{"id":"prop-0123456789","approved":"2026-10-11","session":"0198c0de-0000-7000-8000-000000000001","line":"Run make check before pushing."}]},"proposals":{"state":"ok","pending":1}}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `inject` | string | required | What `[memory] inject` selects: `off` or `notes`. A client MUST show a value it does not know as unknown. |
| `receives` | array | required | The files a run may read: `loom-rules.md` and `loom-memory.notes`, in that order. |
| `notes` | object | required | A section: the newest typed notes. |
| `rules` | object | required | A section: the approved rules, newest first. |
| `proposals` | object | required | `{state, pending}`, or `{state:"unavailable", reason}` when the queue could not be read. |

A `receives` row is `{file, state, bytes}` and, for `unavailable`, a `reason`.
`file` is a name and never a path. `bytes` is the file's size on disk, `0` when
it does not exist. `state` is `injected` (every run reads it), `off` (it exists
and `inject` is `off`), `missing` (not written yet) or
`unavailable` (it exists and a run leaves it out, because it is over the size
its reader refuses above or cannot be read).

A section is `{state:"ok", total, omitted, rows}` or `{state:"unavailable",
reason}`. A fault is never an empty section, so a client MUST NOT draw
`unavailable` as "no rows". `total` counts what the store holds, `rows` is at
most 50, and `omitted` is `total` less the rows listed; it is never absent and
never silent. The board as a whole is at most 48,000 bytes, and rows are cut
from the end of the longer list until it fits, each cut counted in `omitted`.

A note row is `{kind, date, title, description, legacy}`. `date` is the UTC date
the note was written. `legacy` is `true` for a note written before notes were
typed: its title is its first words, its kind is `fact` and its description is
empty. `title` is cut to 80 characters, `description` to 160, each on one line.
A rule row is `{id, approved, session, line}`, read from the `### Rule <id>
(approved <date>, from session <sid>)` headers the proposal queue writes;
`line` is the rule's first line, cut to 200 characters. Text in the rules file
outside any header is counted in its `bytes` and listed nowhere.

The notes are counted up to the store's lifetime ceiling of 256, which is the
most a read scans. The read takes no lease on the memory store, so it never
waits on a `remember` call.

No push announces a change to memory. A client that is showing the overview
reads it when it opens and again no more than once a minute.
#### 4.9.34 `child_history`

`{child: string, before: integer}` reads one page of the transcript of a child
that runs on another orchestrator, with ordinary session-read authority, so an
observer's attachment may ask for it. `child` is the child's strand name there,
as the `remote_children` snapshot (section 5.2) lists it, nonempty and at most
512 bytes; `before` is the sequence the page reads below, zero for the newest
page. The daemon finds the child's stub by that name, so a name that is not a
remote child of the session reads nothing and fails.

The read is an observation as `context` is (section 4.9.21): the reply is a
`snapshot` with mode `child_history` and a `board` of `{status: "pending",
request_id}`, and the outcome is pushed with the same `board.request_id` and no
`reply_to`. It shares `context`'s worker slots, fourteen-second deadline and
socket cancellation. A ready board adds the page: `child`, `entries` (at most 50
durable entries in the shared entry shape of section 5.7, oldest first, within
49,152 bytes of encoded entries, with every reasoning block taken out on the
orchestrator that runs the child), `omitted` (entries too large to send alone) and
`next` (the `before` of the next older page, or null at the child's first
entry). A failed board carries `message`. The whole board is bounded to 65,536
encoded bytes, the bound on any pushed observation. The orchestrator that runs the child answers only when its
`[spawners.<name>] transcript` is `"visible"`; otherwise the board fails with
the orchestrator's refusal. A daemon that reaches no other orchestrator answers
`unavailable`. The page is model text from another machine and a client draws it
as text. See
[protocol 090](../protocol-change/090-remote-observation.md).

## 5. Events

### 5.1 Which events reach which client

Over the authenticated session transport a client sees:

- transfer frames: `snapshot_begin`, `snapshot_chunk`, `snapshot_end`;
- mutation replies: `mutation_outcome`;
- auxiliary replies: `snapshot` with mode `models`, `skills`, `schedules`, `notes`,
  `permissions`, `queued_input`, `live_jobs`, `block_summaries`, `btw`, or pending `worktree_diff` /
  `context` / `child_history`;
- pushed frames: `committed`, `stream_delta`, `tool_output`, `block_summary`, `goal_changed`,
  `proposals_changed`, `evolution_changed`, `presence`, `snapshot` with mode `config` or `remote_children`, or
  final `worktree_diff` / `context` / `child_history`, and `error`;
- refusals: `error` with `reply_to`.

`snapshot` with mode `full`, `resume` or `strands`, and the durable
events `entry`, `op_transition`, `usage`, `escalation` and
`strand_result`, are produced by the in-process host fixture stream and
do not reach a network client. Their bodies are documented here because
they are the shapes carried by the register cells and entry records a
transfer delivers, and because the `escalation` shape is what a
`stale_approval` error carries back.
Source: (`client/gateway.gleam:2016-2034`) and
(`client/gateway.gleam:2661-2667`).

### 5.2 `snapshot`

One body, discriminated by `mode`.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `mode` | string | required | `full`, `resume`, `strands`, `config`, `models`, `skills`, `notes`, `schedules`, `queued_input`, `worktree_diff`, `live_jobs`, `context`, `child_history`, `remote_children`, `btw` or `profile`. |

Source: (`client/protocol.gleam:1471-1540`).

Mode `full` carries `session`, `next_seq`, `strands`, `entries`,
`escalations` (pending only, omitted when empty) and `usage`.
Mode `resume` carries `next_seq` only. Mode `strands` carries a full
replacement `strands` list. Mode `config` carries `config`. Mode
`models` carries `models`. Mode `notes` carries `board` (section 4.9.16).
Mode `schedules` carries `schedules`. Mode `profile` carries `profile`
(absent for the default roles), `available` and, in the reply to `profile_set`
only, `moved` (section 4.9.30). Modes `queued_input`, `worktree_diff`,
`live_jobs`, `skills`, `context` and `goal` carry `board` (sections 4.9.17 through 4.9.27). Mode `btw` carries its attachment-private `board` (section
4.9.31). Mode `child_history` carries `board` (section 4.9.34).

Mode `remote_children` is pushed and answers no request
([protocol 090](../protocol-change/090-remote-observation.md)). It carries
`remote_children`, the session's children on other orchestrators as their stubs
stand, at most 64, which replaces whatever list the client held. The daemon
pushes it once to a connection that subscribes, when the list is not empty, and
to every subscriber whenever a stub changes. Each entry:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `id` | string | required | The child's strand name on the orchestrator that runs it, nonempty. A `child_history` names the child by it. |
| `parent` | string | required | The parent strand in this session. |
| `orchestrator` | string | required | The `[orchestrators.<name>]` the child runs on. |
| `standing` | string | required | `starting` (the spawn is unanswered), `running`, `expired` (the deadline passed with no settlement seen), `completed`, `stopped` or `refused`. |
| `title` | string | required | The newest glance's title, or the purpose the spawn asked for. |
| `summary` | string | required | The newest glance's one-line summary, empty before the first. |
| `tokens` | integer | required | The context size the newest glance reported, zero when unknown. |
| `model` | string | required | The catalogue name of the child's model, empty while the spawn is unanswered. |
| `age_ms` | integer or null | required | How long before the push, on the daemon's clock, the newest glance reached it; null before the first. |

`title`, `summary` and `model` are at most 256 bytes, the daemon clipping them,
and the names `id`, `parent` and `orchestrator` at most 512. The daemon sends
the longest head of the list whose encoding is within 60,000 bytes, so the push
fits the 64 KiB frame bound. A client decodes the list whole or refuses it. The entries are model text and configuration from another machine
and a client draws them as text.
Source: (`client/protocol.gleam:1036-1073`).

```json
{"v":2,"reply_to":1,"event":"snapshot","body":{"mode":"full","session":"sess-01","next_seq":5,"strands":[{"id":"main","name":"main","leaf":"0198c0de-0000-7000-8000-000000000004","live_op":{"op":"op-1","phase":"assistant"}},{"id":"research","name":"research"}],"entries":[{"strand":"main","entry":{"id":"0198c0de-0000-7000-8000-000000000003","parentId":null,"seq":1,"timestamp":1756000000000,"type":"message","message":{"role":"user","content":[{"type":"text","text":"hello"}],"timestamp":1756000000000,"origin":null}}}],"usage":{"input":1200,"output":300,"cacheRead":900,"cacheWrite":0,"totalTokens":1500,"cost":{"input":0.0036,"output":0.0045,"cacheRead":0.00027,"cacheWrite":0.0,"total":0.00837}}}}
```

A strand:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `id` | string | required | Durable strand name. |
| `name` | string | optional | Display name. |
| `leaf` | string | optional | Entry id of the strand's current leaf. |
| `live_op` | object | optional | `{op, phase}` of the open operation. |

Source: (`client/protocol.gleam:1109-1124`).

### 5.3 `snapshot` mode `config`

```json
{"v":2,"event":"snapshot","body":{"mode":"config","config":{"queue_mode":"consume_all","tool_execution":"parallel","model_name":"baseten-oss"}}}
```

`config` is the effective configuration object. It carries the defined
`set_config` keys, plus `model_name` when the strand's model identity is
one the catalogue lists.
Source: (`client/gateway.gleam:5115-5140`).

### 5.4 `snapshot` mode `models`

```json
{"v":2,"reply_to":24,"event":"snapshot","body":{"mode":"models","models":[{"name":"anthropic-opus","dialect":"anthropic","model_id":"claude-opus-5","roles":["main"],"active":["main"]},{"name":"baseten-oss","dialect":"openai","model_id":"openai/gpt-oss-120b","roles":["main","summarize"],"active":["summarize"]}]}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `name` | string | required | Catalogue name. This is what `set_config`'s `model_name` accepts. |
| `dialect` | string | required | `anthropic` or `openai`. The set is open; a client displays an unknown value verbatim. |
| `model_id` | string | required | The provider's own model identifier. |
| `roles` | array of string | required | Roles whose fallback chain lists this entry. May be empty. |
| `active` | array of string | required | Roles this entry currently resolves for. May be empty. |

Source: (`client/protocol.gleam:1099-1107`) and
(`client/gateway.gleam:4493-4503`).

### 5.5 `snapshot` mode `schedules`

```json
{"v":2,"reply_to":25,"event":"snapshot","body":{"mode":"schedules","schedules":[{"name":"nightly","target":"main","owner":"operator","when":"every 3600s, at most 24 times","wake":true,"fired":7,"body":"summarize what changed today"},{"name":"heartbeat","target":"sub:main/reviewer-abc123","owner":"main","when":"every 300s, at most 20 times","wake":false,"fired":2,"body":"report where the review has got to"}]}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `name` | string | required | Schedule name. Half of its durable identity. |
| `target` | string | required | Strand the schedule fires onto. The other half. |
| `owner` | string | required | `operator` for a configuration table, otherwise the creating strand's name. |
| `when` | string | required | The server's own rendering of the timing. An open string: display it verbatim, never parse it. |
| `wake` | boolean | required | `true` when a fire may start a fresh run on an idle target; `false` when it may only steer a run already open. |
| `fired` | integer | required | Occurrences already spent. |
| `body` | string | required | The text one fire injects. |

Every field is always present. Source:
(`client/protocol.gleam:1079-1089`).

Rows are ordered: every operator schedule first, then every
model-created one.

A schedule a model created is model-controlled data. A client MUST
sanitize `body`, and SHOULD sanitize `name` and `when`, before they
reach a terminal, using the rules in section 5.10.

### 5.6 `entry`

```json
{"v":2,"event":"entry","seq":5,"body":{"strand":"main","entry":{"id":"0198c0de-0000-7000-8000-000000000005","parentId":"0198c0de-0000-7000-8000-000000000004","seq":5,"timestamp":1756000010000,"type":"message","message":{"role":"user","content":[{"type":"text","text":"add a retry to the fetcher"}],"timestamp":1756000010000,"origin":null}}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand this entry is attributed to. |
| `entry` | object | required | The durable entry record, verbatim. |

Source: (`client/protocol.gleam:1126-1131`).

The nested `seq` is the entry's storage sequence. On a durable-stream
event the envelope's `seq` equals it; on the acknowledgement of a queued
`steer` or `follow_up` the nested `seq` is `0`, `parentId` is `null`,
and the envelope carries no `seq`.
Source: (`client/gateway.gleam:3751-3767`).

### 5.7 Durable entry shapes

Every entry carries five common fields and then per-type fields.

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `id` | string | required | Canonical entry id. |
| `parentId` | string or null | required | Parent entry id; `null` at a root. |
| `seq` | integer | required | Storage sequence. |
| `timestamp` | integer | required | Milliseconds since the epoch. |
| `type` | string | required | `message`, `compaction`, `branch_summary` or `custom`. |

Source: (`core/codec.gleam:679-750`).

The type set is closed. A client MUST treat an unknown `type` as
corruption rather than ignoring it.
Source: (`core/codec.gleam:760-764`).

#### 5.7.1 `type: "message"`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `message` | object | required | The agent message, discriminated by `role`. |
| `terminate` | boolean | optional | Omitted when `false`. Marks a terminal turn. |

Source: (`core/codec.gleam:680-688`).

`role` is `user`, `assistant`, `toolResult` or `custom`.
Source: (`core/codec.gleam:249-260`).

**`role: "user"`**

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `content` | array | required | User content blocks: `text` or `image`. |
| `timestamp` | integer | required | Milliseconds. |
| `origin` | object or null | required | Human `{principal, name}`, peer `{kind: "peer", session, strand}`, same-session strand `{kind: "strand", strand}`, external trigger `{kind: "trigger", source, trigger, actor}`, or `null`. |

Source: (`core/codec.gleam:152-158`).

```json
{"role":"user","content":[{"type":"text","text":"add a retry to the fetcher"}],"timestamp":1756000010000,"origin":{"principal":"reviewer-1","name":"Reviewer"}}
```

A peer message keeps `role: "user"` while its distinct origin identifies the
sending agent. Human origins retain the original untagged representation.
Unknown origin kinds and malformed peer identities fail decoding; they do not
become anonymous. Peer session IDs are bounded to 256 bytes and strand names
to 512 bytes, with no control characters or surrounding whitespace.
Source: (`core/origin.gleam:98-153`).

```json
{"role":"user","content":[{"type":"text","text":"Review found a missing cancellation check."}],"timestamp":1756000010000,"origin":{"kind":"peer","session":"sess-review","strand":"security"}}
```

A trigger message carries text that arrived from outside any session through a
stored trigger of a project ([protocol-change/106](../protocol-change/106-project-mode.md)).
`source` is at most 128 bytes, `trigger` and `actor` at most 256, and each is
non-empty with no control characters, no surrounding whitespace, and none of
`"`, `\` or `·`. A trigger origin that breaks any bound fails decoding like a
malformed peer. The `actor` is the name the source reported and nothing more.
A client that draws the message MUST build its heading from these three fields
and never from the text, and MUST present the text as untrusted data.

```json
{"role":"user","content":[{"type":"text","text":"Issue 7 was opened."}],"timestamp":1756000010000,"origin":{"kind":"trigger","source":"github","trigger":"trg-1","actor":"octocat"}}
```

`origin` is durable attribution, and a client MUST NOT derive any
authority from it. Authority is decided server-side from the
authenticated principal.
Source: (`core/origin.gleam:6-19`).

**`role: "assistant"`**

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `content` | array | required | Assistant blocks: `text`, `thinking` or `toolCall`. |
| `api` | string | required | Provider API used. |
| `provider` | string | required | Provider name. |
| `model` | string | required | Model requested. |
| `responseModel` | string | optional | Model the provider reported. |
| `responseId` | string | optional | Provider response id. |
| `diagnostics` | any | optional | Provider diagnostics, opaque. |
| `usage` | object | required | Usage for this turn. |
| `stopReason` | string | required | Normalized stop reason. |
| `deferred` | object | optional | Deferred-response handle. |
| `errorMessage` | string | optional | Provider error text. |
| `rawStopReason` | string | optional | The provider's own stop reason. |
| `endTurn` | boolean | optional | Whether the provider marked the turn ended. |
| `timestamp` | integer | required | Milliseconds. |

Source: (`core/codec.gleam:159-193`).

```json
{"role":"assistant","content":[{"type":"thinking","thinking":"The fetcher lives in fetch.go.","redacted":false},{"type":"text","text":"I will wrap the call in a bounded retry."},{"type":"toolCall","toolCall":{"id":"call-1","name":"bash","arguments":{"command":"go test ./..."}}}],"api":"anthropic-messages","provider":"anthropic","model":"orpheus-4","usage":{"input":1200,"output":300,"cacheRead":900,"cacheWrite":0,"totalTokens":1500,"cost":{"input":0.0036,"output":0.0045,"cacheRead":0.00027,"cacheWrite":0.0,"total":0.00837}},"stopReason":"toolUse","timestamp":1756000012000}
```

A `toolCall` block nests `{id, name, arguments}` under `toolCall`, with
optional `thoughtSignature` and `namespace`.
Source: (`core/codec.gleam:572-580`).

**`role: "toolResult"`**

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `toolCallId` | string | required | The call this answers. |
| `toolName` | string | required | The tool's name. |
| `content` | array | required | Result blocks: `text` or `image`. |
| `details` | any | optional | Structured detail, opaque to the protocol. |
| `usage` | object | optional | Usage attributed to the tool. |
| `addedToolNames` | array of string | optional | Tools this result made available. |
| `isError` | boolean | required | Whether the tool failed. |
| `timestamp` | integer | required | Milliseconds. |

Source: (`core/codec.gleam:194-220`).

```json
{"role":"toolResult","toolCallId":"call-1","toolName":"bash","content":[{"type":"text","text":"ok  \tloom/fetch\t0.31s"}],"details":{"exitCode":0},"isError":false,"timestamp":1756000015000}
```

**`role: "custom"`**

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `schema` | string | required | Registered schema name. |
| `payload` | any | required | Schema-defined payload. |

Source: (`core/codec.gleam:221-226`).

```json
{"role":"custom","schema":"loom.note.v1","payload":{"note":"resumed after restart"}}
```

#### 5.7.2 `type: "compaction"`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `summary` | string | required | The summary that replaces the compacted span. |
| `retainedTail` | array | required | Messages kept verbatim after the summary. |
| `tokensBefore` | integer | required | Context size before the compaction. |
| `fromHook` | boolean | required | Whether an automatic hook triggered it. |
| `usage` | object | optional | Usage spent summarizing. |

Source: (`core/codec.gleam:689-716`).

```json
{"id":"0198c0de-0000-7000-8000-000000000008","parentId":"0198c0de-0000-7000-8000-000000000007","seq":8,"timestamp":1756000020000,"type":"compaction","summary":"Added bounded retry to the fetcher; tests pass.","retainedTail":[],"tokensBefore":41000,"fromHook":false}
```

#### 5.7.3 `type: "branch_summary"`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `fromId` | string or null | required | Entry the summarized branch was taken from. |
| `summary` | string | required | The branch summary text. |
| `fromHook` | boolean | required | Whether an automatic hook triggered it. |
| `usage` | object | optional | Usage spent summarizing. |

Source: (`core/codec.gleam:717-739`).

```json
{"id":"0198c0de-0000-7000-8000-000000000009","parentId":"0198c0de-0000-7000-8000-000000000004","seq":9,"timestamp":1756000030000,"type":"branch_summary","fromId":"0198c0de-0000-7000-8000-000000000008","summary":"Explored a channel-based retry and abandoned it.","fromHook":false}
```

#### 5.7.4 `type: "custom"`

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `customType` | string | required | Registered custom entry type. |
| `data` | any | required | Type-defined payload. |

Source: (`core/codec.gleam:740-749`).

```json
{"id":"0198c0de-0000-7000-8000-00000000000a","parentId":"0198c0de-0000-7000-8000-000000000009","seq":10,"timestamp":1756000040000,"type":"custom","customType":"loom.marker.v1","data":{"label":"release cut"}}
```

### 5.8 `op_transition`

```json
{"v":2,"event":"op_transition","seq":9,"body":{"op":"op-1","strand":"main","phase":"tools"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `op` | string | required | Operation id. |
| `strand` | string | required | Strand the operation runs on. |
| `phase` | string | required | Display phase label. |

Source: (`client/protocol.gleam:1277-1283`).

The phases the server emits are `starting`, `checkpoint`, `assistant`,
`tools`, `compacting`, `awaiting_deferred`, `failure_drain`,
`navigating`, `cancel_requested` and `done`.
Source: (`client/gateway.gleam:2542-2566`).

The set is open. A client MUST display an unknown phase verbatim rather
than refusing the frame. The phase is a display label; the operation's
own durable state register is the truth.

### 5.9 `usage`

```json
{"v":2,"event":"usage","seq":10,"body":{"strand":"main","op":"op-1","usage":{"input":1200,"output":300,"cacheRead":900,"cacheWrite":0,"totalTokens":1500,"cost":{"input":0.0036,"output":0.0045,"cacheRead":0.00027,"cacheWrite":0.0,"total":0.00837}}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand the usage is attributed to. |
| `op` | string | optional | Operation, when the row names one. |
| `usage` | object | required | One usage-ledger append. |

Source: (`client/protocol.gleam:1351-1358`).

The usage object:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `input` | integer | required | Input tokens. |
| `output` | integer | required | Output tokens. |
| `cacheRead` | integer | required | Tokens read from cache. |
| `cacheWrite` | integer | required | Tokens written to cache. |
| `cacheWrite1h` | integer | optional | Tokens written to a one-hour cache. |
| `reasoning` | integer | optional | Reasoning tokens. |
| `totalTokens` | integer | required | Total tokens. |
| `cost` | object | required | `{input, output, cacheRead, cacheWrite, total}`, all floats. |

Source: (`core/codec.gleam:73-93`) and (`core/codec.gleam:118-126`).

A client accumulates ledger appends onto the running total the metadata
document's `usage` field carries.

Protocol 081 extends both usage event shapes with `last_usage`, an optional
final-attempt observation distinct from aggregate request consumption.
Historical events without the field read their aggregate as the observation;
malformed present values are refused. Sequence and legacy projections retain
aggregate evidence but preserve context and cache state when the observation
is unknown with all primary token counters zero. A reported zero is a valid
measurement. Goal board cells also carry `cost_evidence`, with unknown
coverage for historical cells lacking it.

Protocol 047 also allows a bounded unsolicited `usage_observation` with this
same body and a durable `seq`. It is a per-request reading for live cache
analysis, not another ledger append. A client must not add it to the captured
running total. The distinct event name lets older clients ignore the push;
reusing `usage` would make them count the same row twice.

### 5.10 `escalation`

```json
{"v":2,"event":"escalation","seq":11,"body":{"seq":11,"origin":null,"escalation_id":"esc-1","op":"op-1","strand":"main","status":"pending","tool":"bash","action":"9f2c1a7b4e0d63859ac41d2f7b6e8035","preview":"{\"command\":\"npm install left-pad\"}","asked":1,"denial":{"reason":"connect to registry.npmjs.org:443 blocked by policy","source":"policy","wanted":[{"type":"network","network":{"mode":"proxy","allow":["registry.npmjs.org"],"proxy":"127.0.0.1:3128"}}]}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `seq` | integer | required | The record's register sequence. This is what `approve` and `deny` echo as `expected_seq`. |
| `origin` | object or null | required | Author of the winning decision, once one exists. |
| `escalation_id` | string | required | Record identity. |
| `op` | string | required | Operation the denial was raised for. Empty when the record names no call. |
| `strand` | string | required | Strand the denial was raised for. Empty together with `op`. |
| `status` | string | required | `pending`, `approved`, `rejected` or `consumed`. |
| `tool` | string | optional | The tool an approval would authorize. Absent means the empty string. |
| `action` | string | optional | Digest of the call's effective arguments. Absent means the empty string. |
| `preview` | string | optional | Bounded rendering of those arguments. Absent means the empty string. |
| `asked` | integer | optional | How many questions this record has put to a human. Absent means `0`. |
| `denial` | object | optional | Present when `status` is `pending`. |
| `placement` | string | optional | The orchestrator the question was raised on, when it is not this one (protocol-change/089). Absent for this session's own questions. When present, `escalation_id` is `<placement>/<id there>` and `seq` is that orchestrator's. |
| `admitted` | array | optional | With `placement`: the grants of `denial.wanted` that the other orchestrator's approval ceiling admits, which is all an `approve` may carry. Absent for this session's own questions. |

Source: (`client/protocol.gleam:1135-1152`) and
(`client/gateway.gleam:2442-2465`).

`op` and `strand` come off the record's own call scope and are never
inferred from which strand happens to be busy.
Source: (`client/gateway.gleam:2475-2482`).

A field that is absent reads as the empty string or zero; a field that
is present with the wrong type is a malformed body. A record with no
`tool`, `action` or `preview` MUST still render and MUST still be
approvable, with `action: ""` as its echo.

The denial:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `reason` | string | required | Why the call was denied. |
| `source` | string | required | `policy` or `execution`. |
| `enforcement` | array of string | optional | Enforcement layers involved. The current server never sets it. |
| `wanted` | array | required | The exact widening that would satisfy the denial. |

Source: (`client/protocol.gleam:1177-1189`) and
(`client/gateway.gleam:2493-2506`).

A grant, discriminated by `type`:

| `type` | Fields |
|---|---|
| `writable_root` | `path` |
| `readable_root` | `path` |
| `network` | `network`: `{mode: "off"\|"proxy"\|"full", allow?: [host glob], proxy?: string}` |
| `env` | `name` |
| `limit` | `field`: one of `cpu_seconds`, `wall_seconds`, `mem_bytes`, `pids`, `fsize_bytes`, `output_bytes`; `value`: integer |
| `scratch` | `scratch`: `{mode: "tmpfs"\|"path", path?: string}` |

Source: (`client/protocol.gleam:1730-1764`) and
(`client/protocol.gleam:1887-1896`).

A client shows `wanted` verbatim. An approval answers that diff and
nothing wider.

**Rendering the preview.** `preview` is model-controlled untrusted
display data, shown inside the one prompt whose purpose is to be
answered truthfully. A client that prints it raw gives the model a
forgery primitive: a command line carrying terminal control sequences
can clear the screen, address the cursor over the client's own words,
and repaint a different question above the approve and deny it is about
to be answered with. The rules below bind any client.

1. A client MUST escape, rather than delete, every C0 control
   (`U+0000` to `U+001F`, above all ESC), `U+007F`, every C1 control
   (`U+0080` to `U+009F`), and the bidirectional formatting characters
   (`U+200E`, `U+200F`, `U+202A` to `U+202E`, `U+2066` to `U+2069`).
   Deleting a byte hides that it was there: `npm install left-pad` and
   `npm install\b\b\b\b evil` MUST NOT print identically. Invalid UTF-8
   becomes `U+FFFD`.
2. A client MUST render the preview in a block visually separated from
   its own words, so nothing inside it reads as chrome.
3. A client MUST bound the preview on screen. An unbounded block of
   model-authored text pushes the wanted lines and the decision keys out
   of the viewport, which forges a prompt as effectively as a cursor
   move does.
4. A client MUST print `tool` even when it is empty, and MUST state that
   the preview is a window onto a larger action. The approval binds the
   whole action through `action`, while the screen shows at most a 2 KiB
   sample of it.

The server bounds `preview` at 2 KiB and appends its own truncation
marker, of the form `… [2,048 of 41,203 bytes]`, when the arguments did
not fit. A client renders that marker when it is present and states the
size it holds regardless.

`action` is compared for equality and MUST never be interpreted.

### 5.11 `strand_result`

```json
{"v":2,"event":"strand_result","seq":14,"body":{"strand":"main","op":"op-1","status":"failed","error":{"code":"provider_error","message":"stream disconnected after 3 attempts"}}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand whose operation settled. |
| `op` | string | required | Operation id. |
| `status` | string | required | `done`, `aborted` or `failed`. |
| `error` | object | optional | `{code, message}`. Present when `status` is `failed`. |

Source: (`client/protocol.gleam:1335-1350`).

A result is emitted for every operation kind: runs, compactions and
navigations. Source: (`client/gateway.gleam:2570-2608`).

### 5.12 `committed`

```json
{"v":2,"event":"committed","seq":41,"body":{"strand":"main"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand the durable write landed on. |

Source: (`client/protocol.gleam:1284-1288`).

The envelope's `seq` is the storage sequence of that write. The notice
carries no record: the record travels the credited transfer path.

One notice is pushed per newly committed durable emit the server
observes, to every subscribed connection.
Source: (`client/gateway.gleam:2024-2033`).

A notice is idempotent and order-free. A client that already holds that
sequence ignores it. A client with a request in flight defers acting on
it. A client that missed one entirely is repaired by any later
`catch_up`.

### 5.13 `stream_delta`

```json
{"v":2,"event":"stream_delta","body":{"strand":"main","op":"op-1","ephemeral":true,"kind":"text","text":"I will wrap the call"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand receiving the fragment. |
| `op` | string | required | Operation the fragment belongs to. |
| `ephemeral` | boolean | required | Always `true`. |
| `generation` | string | optional | Request identity within the operation; supplied by current hosts. |
| `kind` | string | required | `text`, `thinking`, `tool_call` or `end`. |
| `text` | string | optional | Carries `text` and `thinking` fragments. |
| `call_id` | string | optional | Carries `tool_call` fragments. |
| `tool_name` | string | optional | Carries `tool_call` fragments. |
| `arguments_fragment` | string | optional | A fragment of the arguments JSON. Not necessarily parseable alone. |

Source: (`client/protocol.gleam:1289-1316`).

```json
{"v":2,"event":"stream_delta","body":{"strand":"main","op":"op-1","ephemeral":true,"kind":"tool_call","call_id":"call-1","tool_name":"bash","arguments_fragment":"{\"command\":\"go te"}}
```

Deltas are ephemeral and never part of durable history. Current hosts identify
each provider request by operation and generation. A new generation replaces
all old fragment kinds on that strand. `end` carries the same identities and
no content; it retires only that generation. It proves neither durable
settlement nor completed effect cleanup.

A terminal retains an empty end marker to suppress a late preview of that
request. A late cut or terminal marker must not erase a newer pushed request.
Captured previews are standalone observations, never appended to delta history.
Historical recordings without generation retain operation-only handling.
Each fragment is clipped to 24576 bytes before encoding. Deltas reach every
subscribed connection, including peers that did not issue the prompt.
See [protocol 021](../protocol-change/021-request-scoped-streams.md).

`input_queue_changed` is another ephemeral push, with an empty body.
It requests a fresh cut even if the durable sequence cursor did not change;
the queue rows themselves arrive only in captured metadata.

### 5.14 `mutation_outcome`

```json
{"v":2,"reply_to":7,"event":"mutation_outcome","body":{"status":"queued"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `status` | string | required | `admitted`, `committed` or `queued`. |

A status outside those three is a malformed body.
Source: (`client/protocol.gleam:1249-1260`).

Section 4.9 gives which command produces which status, and what each one
promises.

### 5.15 `presence`

```json
{"v":2,"event":"presence","body":{"peers":[{"connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner"},{"connection_id":"op-92","origin":{"principal":"reviewer-1","name":"Reviewer"},"role":"observer"}]}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `peers` | array | required | The complete roster. Not a delta. |

Each peer:

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `connection_id` | string | required | The peer's attachment identity. |
| `origin` | object or null | required | `{principal, name}`. |
| `role` | string | required | `owner`, `operator` or `observer`. |

Source: (`client/protocol.gleam:959-962`) and
(`client/gateway.gleam:1929-1947`).

Only an authenticated and subscribed connection is a peer.
Source: (`client/gateway.gleam:1931-1946`).

Presence is transient. It never writes conversation entries, and a
client MUST replace its whole roster on each frame rather than merging.

A departure pushes a `presence` frame. A join does not: every pushed
frame costs one authority check per peer, and a joining client's own
transfer metadata already carries the roster.
Source: (`client/gateway.gleam:1901-1915`).

### 5.16 `attachment`

```json
{"v":2,"event":"attachment","body":{"session_id":"sess-01","epoch":"ep-7f3a","incarnation":"ep-7f3a:op-4","connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner","peers":[]}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `session_id` | string | required | Canonical session id. |
| `epoch` | string | required | Daemon lifetime. |
| `incarnation` | string | required | Resident instance. |
| `connection_id` | string | required | This attachment's identity. |
| `origin` | object or null | required | The authenticated peer. |
| `role` | string | required | `owner`, `operator` or `observer`. |
| `peers` | array | required | Roster at attachment time. |

Source: (`client/gateway.gleam:3004-3014`).

The authenticated transport does not emit this event: it routes
`subscribe` straight to a transfer, and `snapshot_begin` carries the
same identity fields. A client MUST read its attachment identity from
`snapshot_begin` (section 4.3.2), and MAY accept an `attachment` frame
for compatibility. Section 11 records the discrepancy.
Source: (`client/gateway.gleam:1260-1269`).

### 5.17 `error`

```json
{"v":2,"reply_to":3,"event":"error","body":{"code":"conflict","message":"strand main has no live operation to steer"}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `code` | string | required | Machine-readable refusal category. |
| `message` | string | required | Human-readable diagnostic. |
| `details` | any | optional | Code-specific structured detail. |

Source: (`client/protocol.gleam:1351-1360`).

With `reply_to`: the named command failed and had no effect. Without
`reply_to`: a connection-scoped fault, described in section 6.4.

The code set is open. A client MUST display an unknown code rather than
closing the connection. Section 7 lists every code the current server
produces.

### 5.18 `tool_output`

```json
{"v":2,"event":"tool_output","body":{"strand":"main","op":"op-1","step":"step-3","source_index":0,"ephemeral":true,"stream":"stdout","tail":"compiling core","total_bytes":14}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `strand` | string | required | Strand whose tool call is printing. |
| `op` | string | required | Operation the call belongs to. |
| `step` | string | required | Step within the operation; one call batch. |
| `source_index` | integer | required | The call's index within its step; every call of a batch shares `{op, step}`, so this tells two printing calls apart. |
| `ephemeral` | boolean | required | Always `true`. |
| `stream` | string | required | `stdout` or `stderr`. |
| `tail` | string | required | The whole retained window of that stream after its latest chunk. |
| `total_bytes` | integer | required | Bytes the stream has carried in all. |

The rolling tail of a tool call that is still running
([protocol 031](../protocol-change/031-tool-output-stream.md)). Pushed
unsolicited to every subscribed connection while the call runs; never
persisted, never seq'd, never replayed; wholly superseded by the settled
tool-result `entry` for the same `op`. Unlike a `stream_delta` the frame
is a snapshot and not a fragment: `tail` is at most 4096 bytes, begins
and ends on a UTF-8 character boundary, and is empty when the window
holds bytes that are not text. A client MUST replace what it shows for
`{op, step, source_index, stream}` rather than append, which is also what makes a
dropped frame cost nothing the next one does not restate. `total_bytes`
beside a short `tail` is how a client tells a window that is the whole
output from one that is its last few kilobytes.

### 5.19 `block_summary`

```json
{"v":2,"event":"block_summary","body":{"subject":"block","entry":"0198c0de-0000-7000-8000-000000000006","block":0,"text":"The agent traces the retry path and settles on a bounded backoff around the fetch."}}
{"v":2,"event":"block_summary","body":{"subject":"stream","strand":"main","op":"op-1","generation":"[\"generation\",\"step-3\",1,\"0198c0de-0000-7000-8000-000000000006\"]","text":"The agent is comparing two places to add the retry."}}
```

| Field | Type | Presence | Meaning |
|---|---|---|---|
| `subject` | string | required | `block` or `stream`. |
| `entry` | string | `block` only | The committed entry the summarized block belongs to. |
| `block` | integer | `block` only | The block's zero-based index in the entry's message `content`. |
| `strand` | string | `stream` only | Strand whose provider request is streaming reasoning. |
| `op` | string | `stream` only | Operation the request belongs to. |
| `generation` | string | `stream` only | The request identity the stream's `stream_delta` frames carry. |
| `text` | string | required | The summary, at most 512 bytes. |

A two- or three-sentence summary the daemon's `summarize` role wrote for a
long reasoning block or a long delivered advice or nudges message
([protocol 050](../protocol-change/050-reasoning-summaries.md)). Pushed to
every subscribed connection; never seq'd and never replayed. A `block`
summary is also stored and can be read back with `block_summaries`. A
`stream` summary describes reasoning still being written, is stored
nowhere, and is replaced by the next `stream` summary for the same
`generation` and, once the response commits, by the `block` summary. A
client MUST present `text` as the summarizer's and never as the agent's or
the advisor's own words. A client MUST ignore a frame whose `subject` it
does not know.

---

### 5.20 `goal_changed`

```json
{"v":2,"event":"goal_changed","body":{}}
```

The advisor publishes this invalidation only after the reserved goal cell's
write or deletion succeeds (protocol-change/056). The gateway pushes it to
subscribed, authorized peers. It carries no goal state, `reply_to` or `seq`;
`goal_get` remains the authoritative observation.

A client MUST retain a goal read owed until it issues `goal_get`. A notification
received during an older read MUST survive that reply. Repeated notifications
may coalesce, and already queued operator intent may run before the read. The
shared session lane enforces this ordering for both hosts. No operation phase
edge is required to display a paused, limited or satisfied outcome.

---

### 5.21 `proposals_changed`

```json
{"v":2,"event":"proposals_changed","body":{}}
```

The host pushes this to subscribed, authorized peers after a proposal is queued
or decided (protocol-change/086). It carries no board, `reply_to` or `seq`;
`proposals_get` remains the authoritative observation. A client that is showing
the proposals SHOULD read them again, and repeated notifications may coalesce.
A client with no proposals view MAY ignore it.

---

### 5.22 `evolution_changed`

```json
{"v":2,"event":"evolution_changed","body":{}}
```

The host pushes this to subscribed, authorized peers after the evolution
catalogue changed: an approval, revocation or selection committed, or a staged
selection ended (protocol-change/099). It carries no board, `reply_to` or `seq`.
The authoritative observation is the `evolution` command with action `board`,
which any attached peer may make, an observer included. A client that is showing
the evolution catalogue SHOULD read the board again, and repeated notifications
may coalesce. A client with no such view MAY ignore it. A generation that
publishes late is not announced, so a client that shows one SHOULD also read the
board on a long interval.

---

## 6. Pushed frames and client obligations

### 6.1 What may arrive uncorrelated

On the session endpoint: `committed`, `stream_delta`, `tool_output`,
`block_summary`, `goal_changed`, `presence`, `snapshot` with mode `config`, and `error`.
Source: (`client/protocol.gleam:498-505`).

On the control endpoint: `hello`, once, before anything else.

A client MUST accept these in any phase, including while a request is
outstanding and during a snapshot transfer. They consume no credit and
allocate no request identity.
Source: (`session_view/session_channel.gleam:8-11`).

The server writes replies and pushes from a single process, so a push
never interleaves inside a reply frame and a notice for a sequence is
never written before a reply computed after that sequence committed. A
client MUST NOT depend on that ordering: a different server would be
conformant without it.
Source: (`client/daemon/session_socket.gleam:13-25`).

### 6.2 Acting on a notice

A `committed` notice is a hint that a durable write landed. It is
idempotent and order-free, and the correct response is to reconcile.

A client SHOULD, on receiving a notice whose `seq` is at or above its
own `next_seq`, issue a `catch_up` from its current `next_seq`, either
immediately or when its outstanding request finishes. A client MUST NOT
acknowledge, buffer or reorder notices.

### 6.3 The idle refresh is the recovery path

A client SHOULD issue a `catch_up` on an idle timer even when no notice
arrived. The reference terminal uses 250 milliseconds.
Source: (`session_view/session_channel.gleam:672-682`).

The refresh is what makes a lost notice harmless, and it is the only
path on a server that pushes nothing. It also picks up metadata-only
changes, which produce no entry and therefore no notice a client could
key on.

### 6.4 Uncorrelated errors

An `error` with no `reply_to` is a fault about the connection rather
than about a command. The server emits one when a held prompt fails at
drain time, long after the command that queued it was answered.
Source: (`client/gateway.gleam:3593-3603`).

A client SHOULD surface such an error against the strand it names in its
message and MUST NOT correlate it with any outstanding request.

### 6.5 Lost replies

A command whose reply never arrives has an unknown outcome. A client
MUST NOT resend it automatically. This applies to `prompt`,
`prompt_content`, `steer`, `follow_up`, `fork`, `approve`, `deny`,
`navigate`, `compact`, `create_strand` and `set_config`, and to the
control commands `sessions.invite` and `credentials.rotate`.

`sessions.create` is the exception: its `request_key` is durable, so a
retry with the same key recovers the original identity rather than
creating a second session.

The correct recovery for a session mutation is to reconcile durable
state with `catch_up` and let the person decide. The correct recovery
for a lost invitation is `credentials.rotate` against the principal id
the caller chose, which voids the lost claim instead of revoking a lost
bearer.

`credentials.claim` is the other exception. The client stores its
credential before it sends the digest, so presenting the same claim and
the same digest again after a lost reply returns the same success, or
refuses if the claim was bound to another digest meanwhile (§2.7).

No claim of exactly-once external execution follows from either rule.

### 6.6 One transfer at a time

A client MUST hold at most one open transfer per connection, MUST send
exactly one `snapshot_next` per received chunk, and MUST NOT begin a
second transfer before the first ends or is refused.
Source: (`client/gateway.gleam:1365-1377`).

A client MUST NOT apply a partial transfer to its view. It adopts a cut
only after `snapshot_end`.
Source: (`session_view/snapshot.gleam:448-462`).

### 6.7 Reconnect procedure

1. Read the endpoint record and owner token, or use the credential the
   owner issued.
2. Open `/v2/control` and read `hello`.
3. If `hello.epoch` differs from the epoch held before the drop, discard
   every piece of ephemeral state, including transfer state, queued
   prompts and the strand selection, and re-select a session.
4. `sessions.get` the target. If its `status.state` is not `resident`,
   send `sessions.open` and poll `operations.get` until it is.
5. Open `/v2/sessions/<id>/ws`.
6. Send `subscribe`. Complete the `recent` transfer.
7. If the client retained a `next_seq` from before the drop and that
   value is below the new cut's `next_seq`, send `catch_up` from it to
   fill the gap; otherwise page backwards with `history` as the person
   scrolls.

A client MUST NOT carry an unsent command across a reconnect, and MUST
NOT move one to a replacement connection.
Source: (`docs/architecture/client.md:111-115`).

---

## 7. Errors

### 7.1 Session endpoint codes

| Code | Returned by | What a client does |
|---|---|---|
| `bad_request` | Any command with a malformed body; a command before `subscribe`; `set_config` with an unknown key; `navigate` with a bad target; `schedule_cancel` naming nothing live. | Fix the request. Do not retry unchanged. |
| `unknown_session` | `subscribe` on the host-fixture stream when the name does not match. | Re-select the session. |
| `wrong_session` | `subscribe` over the authenticated transport when `session` is not the attachment's own. | Close and reattach to the right route. |
| `unknown_strand` | Any strand-scoped command naming a strand with no registers. | Refresh the strand list from a transfer. |
| `unknown_escalation` | `approve`, `deny` on an id with no record. | Refresh with `escalations_get`. |
| `not_pending` | `approve`, `deny` on a record already resolved. | Refresh and stop asking. |
| `stale_approval` | `approve`, `deny` when `expected_seq`, `action` or `grants` do not match. | Re-render from `details.escalation` and ask again. |
| `conflict` | A busy strand with a full queue; `abort` with no live operation; nothing to compact; a duplicate strand name; an operator `[[schedule]]`; a lost write lease; `profile_set` while a strand runs. | Reconcile, then decide. |
| `unsupported` | An unknown command name; a bounded-transfer command on the host fixture; `schedule_cancel` with no scheduling plane; `profile_get` or `profile_set` on a session with no daemon behind it. | Stop offering the feature. |
| `forbidden` | Any mutation from an observer. | Disable the control. |
| `internal` | A server-side failure. The command's effect is unspecified. | Reconcile with `catch_up`. |
| `stale_snapshot` | `snapshot_next` with a wrong id or index; an expired transfer; beginning a second transfer. | Discard the partial transfer and begin a new one. |
| `snapshot_limit` | A metadata document that exceeds its encoded budget. | Report; retry later. |
| `snapshot_failed` | A bounded storage read that did not answer inside this request, or was refused. | Retry the transfer. |
| `closed` | The attachment is gone. | Reconnect. |

Sources: (`client/protocol.gleam:512-540`),
(`client/gateway.gleam:1270-1279`),
(`client/gateway.gleam:1356-1377`),
(`client/gateway.gleam:1736-1760`),
(`client/gateway.gleam:2859-2871`) and
(`client/gateway.gleam:2921-2928`).

### 7.2 Control endpoint codes

| Code | Cause | What a client does |
|---|---|---|
| `malformed` | The frame is not valid JSON. | Fix the encoder. |
| `bad_envelope` | Not an object, or no positive `id`. | Fix the encoder. |
| `unsupported_version` | `v` is not `2`. | Speak version 2. |
| `bad_request` | An unknown command name, a missing field, a field over its byte bound, or a bad enumerated value. | Fix the request. |
| `too_large` | The message exceeds 65536 bytes, in either direction. | Page the request, or read a smaller listing. |
| `forbidden` | An owner-only command from a member, or an observer opening a session. | Disable the control. |
| `stale_epoch` | The supplied epoch is not the daemon's current one. | Re-read `hello` and retry with the new epoch. |
| `stale_operation` | `operations.get` named an operation the daemon no longer holds: one from a replaced incarnation, or one whose runtime slot has been released. A finished `sessions.stop` is the usual case, because the `stopping` operation id is forgotten when cleanup completes (section 3.10). | Read `sessions.get` for the session's state. After a stop it is `saved`. |
| `start_failed` | `operations.get` named the operation of an open whose builder returned an error. Distinct from `stale_operation`, which claims the request was overtaken. | Display the bounded startup reason in `message`, then decide whether to retry; the daemon log retains the classified cause. |
| `revision_changed` | `sessions.list` supplied a revision that no longer holds. | Restart the listing from the empty cursor. |
| `metadata_too_large` | A single session record exceeds the page budget. | Report; nothing to page around. |
| `isolation_required` | `sessions.invite` or a membership-creating `sessions.set_role` on a workspace-private session. | Offer `sessions.isolate` first. |
| `not_found` | No such session, principal or operation; on `/v2/claim`, no redeemable claim. | Refresh the listing. |
| `expired` | `credentials.claim` on `/v2/claim` presented a claim whose lifetime passed before it was bound. | Ask the owner to rotate. |
| `conflict` | A reused `request_key` with different metadata; a repeated invitation; an isolation with a retained slot. | Inspect, then decide. |
| `capacity` | No free session slot. | Retry later, or stop a session. |
| `not_initialized` | The named registration is still `reserved`: its creation never reconciled and no database stands behind it. | Retry `sessions.create` under its original request key. A listing renders such a row as `reserved`, or as a failed start when its status carries `failure`, so a client should not offer it for opening. |
| `unavailable` | The daemon is draining, or a durable read failed. | Retry later. |
| `invalid_workspace` | `sessions.create` could not canonicalize the workspace path. | Fix the path. |
| `invalid_configuration` | `sessions.create` could not canonicalize the configuration path. | Fix the path. |
| `not_a_repository` | `sessions.create` asked for a `worktree` of a folder that is not the top of a primary Git checkout (no `.git` directory: a subdirectory, a linked worktree, or not a repository). | Choose the repository's top directory, or create the session without `worktree`. |
| `executor_unknown` | `sessions.create` named an `executor` that the daemon's `[executors.<name>]` tables do not define. | Fix the name, or have the owner add the executor and restart the daemon. |
| `pool_unknown` | `sessions.create` named a `pool` that the daemon's `[pools.<name>]` tables do not define. | Fix the name, or have the owner add the pool and restart the daemon. |
| `not_owner` | `sessions.get` or `sessions.open` by the owner principal named a session this daemon's catalogue does not hold, and an orchestrator in its `[orchestrators.<name>]` tables does; or `sessions.open`, `sessions.archive`, `sessions.restore`, `sessions.delete` or `sessions.move` named a session this daemon handed to another orchestrator. The body also carries `orchestrator` and, when configured, `address`. | Connect to the named orchestrator with a credential for it, using `address` when present. Do not retry here. |
| `moving` | `sessions.open`, `sessions.archive`, `sessions.restore` or `sessions.delete` named a session that is being handed to another orchestrator (section 3.27). The body also carries `orchestrator`, the destination, and `op`. | Wait and ask again: the move ends in `not_owner` for this daemon or, if it is abandoned, in an ordinary session. |
| `orchestrator_unknown` | `sessions.move` named a destination that is not a key of the daemon's `[orchestrators.<name>]` tables. | Fix the name, or have the owner add the orchestrator and restart the daemon. |
| `not_movable` | `sessions.move` named a session that has no executor (a local session, or a pooled one that never opened), is archived, or has not finished being created. It is also the answer for a session this daemon imported when the orchestrator it came from did not answer that it has handed the session on: that orchestrator may still be finishing its move, or is down, or is no longer in this daemon's `[orchestrators.<name>]` tables. | Move a session that lives on an executor, restoring it first if it is archived. For an imported session, ask again after the source's move has finished (`sessions.get` there reports `moved`), or when the source is reachable again. |
| `owner_unreachable` | `sessions.get` or `sessions.open` by the owner principal named a session this daemon's catalogue does not hold, no orchestrator said it holds it, and some could not be asked. The body also carries `orchestrators`, the names that did not answer. | Retry later, or connect to one of the named orchestrators directly. |
| `executor_unavailable` | Not a code of its own: the leading word of the `message` of a `start_failed` for a session registered on an executor or a pool. The open could not place the session on its executor. The connection failed (epmd, the distribution port, a pin or a certificate), the executor refused the attach (it holds its maximum number of scopes, its scope is at another incarnation, the workspace name is not registered there), or its answer contradicted its declared platform, enforcement or toolchains. The text after the colon says which. Nothing is created on the daemon's host for the workspace name. | Fix the cause the message names, then retry. A session whose first open failed stays `reserved` and only a `sessions.create` retry under its original request key finishes it (section 3.4). A session that has opened before stays `saved`, and `sessions.open` retries it on the same executor. |

Sources: (`client/daemon/protocol.gleam:124-160`),
(`client/daemon/server.gleam:749-757`),
(`client/daemon/server.gleam:792-798`) and
(`client/daemon/server.gleam:862-874`).

---

## 8. Limits and timeouts

| Limit | Value | Applies to |
|---|---|---|
| Control message, either direction | 65536 bytes | `/v2/control` |
| Claim message, inbound | 1024 bytes | `/v2/claim` |
| Claim socket with no command | closed after 2 seconds | `/v2/claim` |
| Claim upgrades per claim | 1 at a time; a second is HTTP 409 | `/v2/claim` |
| Session inbound message, observer | 65536 bytes | `/v2/sessions/<id>/ws` |
| Session inbound message, operator or owner | 33554432 bytes | `/v2/sessions/<id>/ws` |
| Session reply, encoded | 65536 bytes | Every correlated reply |
| Snapshot fragment, decoded | 24576 bytes | `snapshot_chunk.data` |
| Snapshot fragment, base64 | 32768 bytes | `snapshot_chunk.data` |
| Snapshot record | 33554432 bytes | `snapshot_chunk.total_bytes` |
| Metadata record | 2097152 bytes | The metadata document |
| Descriptor page | 100 entries | `subscribe`, `catch_up`, `history`, `history_lineage` |
| Lineage page, payload | 2097152 bytes past the first record | `history_lineage` |
| Recent window | 100 entries | `subscribe` |
| Escalation lookup | 8 ids | `escalations_get` |
| Decided approvals read | 16 cells | `escalations_decided` |
| Held normal inputs per strand | 4 | `prompt`, `prompt_content`, `follow_up` |
| Held priority inputs per strand | 4 | `steer` |
| Stream delta text | 24576 bytes | `stream_delta` |
| Tool output tail | 4096 bytes per stream | `tool_output.tail` |
| Summary lookup | 32 blocks | `block_summaries` |
| Summary text | 512 bytes | `block_summary.text`, `block_summaries` rows |
| Escalation preview | 2048 bytes | `escalation.preview` |
| Session listing page | 60000 bytes | `sessions.list` |
| Simultaneous connections | 64 by default; `daemon.max_connections` | The daemon |
| Aggregate admission budget | 536870912 bytes by default; `daemon.max_reserved_message_bytes` | The daemon |

| Timeout | Value | Meaning |
|---|---|---|
| Transfer lifetime | 30000 ms | Absolute, from capture. A fragment does not extend it. |
| Command reply | 6000 ms | The server answers one command within this. |
| Continuation wall | 5000 ms | The budget one `snapshot_next` may spend on storage reads. |
| Reader exchange, maximum | 5000 ms | Longest a single bounded storage read may wait. |
| Reader exchange, minimum | 1000 ms | Below this no read is issued; the transfer is refused instead. |
| Idle refresh | 250 ms | Recommended client reconciliation cadence. |

Sources: (`client/daemon/protocol.gleam:21`),
(`client/daemon/root.gleam:132-136`),
(`client/daemon/root.gleam:412-417`),
(`client/daemon/transfer.gleam:28-47`),
(`client/gateway.gleam:660`),
(`client/gateway.gleam:808-818`),
(`client/gateway.gleam:1554`),
(`client/gateway.gleam:2660-2671`),
(`storage/snapshot.gleam:42-48`) and
(`session_view/session_channel.gleam:672-682`).

A client MUST reject a `snapshot_begin` whose `record_bytes_limit` or
`fragment_bytes_limit` exceeds what it is prepared to buffer, rather
than trusting the server's figure.
Source: (`session_view/snapshot.gleam:266-283`).

---

## 9. Sequence diagrams

### 9.1 Attach and initial transfer

```mermaid
sequenceDiagram
    participant C as Client
    participant D as Daemon
    C->>D: GET /v2/sessions/S/ws (Authorization: Bearer ...)
    D-->>C: 101 Switching Protocols
    C->>D: subscribe {session: S}
    D-->>C: snapshot_begin {snapshot_id, next_seq, window: recent}
    C->>D: snapshot_next {snapshot_id, index: 0}
    D-->>C: snapshot_chunk {kind: metadata, offset: 0}
    C->>D: snapshot_next {snapshot_id, index: 1}
    D-->>C: snapshot_chunk {kind: entry, record_seq: 40}
    C->>D: snapshot_next {snapshot_id, index: 2}
    D-->>C: snapshot_end {next_seq, more_after: null}
    Note over C: Apply the cut atomically
```

### 9.2 Catch-up after a notice

```mermaid
sequenceDiagram
    participant C as Client
    participant D as Daemon
    Note over C: Holds next_seq = 42
    D-->>C: committed {seq: 43, body: {strand: main}}
    C->>D: catch_up {from_seq: 42}
    D-->>C: snapshot_begin {window: catch_up, next_seq: 44}
    C->>D: snapshot_next {index: 0}
    D-->>C: snapshot_chunk {kind: metadata}
    C->>D: snapshot_next {index: 1}
    D-->>C: snapshot_chunk {kind: entry, record_seq: 43}
    C->>D: snapshot_next {index: 2}
    D-->>C: snapshot_end {next_seq: 44}
    Note over C: next_seq = 44
```

### 9.3 A prompt from submission to entry delivery

```mermaid
sequenceDiagram
    participant A as Operator A
    participant D as Daemon
    participant B as Operator B
    A->>D: prompt {strand: main, text: "..."}
    D-->>A: mutation_outcome {status: admitted}
    D-->>A: committed {seq: 44}
    D-->>B: committed {seq: 44}
    D-->>A: stream_delta {kind: thinking, op: op-9}
    D-->>B: stream_delta {kind: thinking, op: op-9}
    A->>D: catch_up {from_seq: 44}
    D-->>A: snapshot_begin / chunk / end
    Note over A: The user entry is now in the tree
```

### 9.4 An approval race between two operators

```mermaid
sequenceDiagram
    participant A as Operator A
    participant D as Daemon
    participant B as Operator B
    Note over A,B: Both hold escalation esc-1 at seq 11
    A->>D: approve {escalation_id: esc-1, expected_seq: 11, grants, action}
    B->>D: approve {escalation_id: esc-1, expected_seq: 11, grants, action}
    D-->>A: mutation_outcome {status: committed}
    D-->>B: error {code: stale_approval, details: {escalation: ...}}
    Note over B: Re-render from details. The record is now approved
```

### 9.5 Revocation of an attached member

```mermaid
sequenceDiagram
    participant O as Owner control socket
    participant D as Daemon
    participant M as Member session socket
    M->>D: prompt {strand: main, text: "..."}
    O->>D: sessions.revoke {session_id, principal_id, epoch}
    D-->>O: sessions.revoke {principal_id, name}
    Note over D: The admitted prompt finishes
    D--xM: reply withheld, attachment closed
    Note over M: Unknown outcome. Do not resend.
```

### 9.6 A queued prompt

```mermaid
sequenceDiagram
    participant C as Client
    participant D as Daemon
    Note over D: strand main has a live operation
    C->>D: prompt {strand: main, text: "then add tests"}
    D-->>C: mutation_outcome {status: queued}
    Note over D: The run settles and the held prompt is submitted
    D-->>C: committed {seq: 51}
    C->>D: catch_up {from_seq: 50}
    D-->>C: snapshot_begin / chunk / end
```

---

## 10. A worked session

One complete exchange, from connecting to leaving. Lines beginning `>`
are client to server; lines beginning `<` are server to client. The
transcript omits nothing except the WebSocket handshake bytes.

```text
# Control socket: GET /v2/control
#   Authorization: Bearer 4f1c9a2e...  (from $HOME/.loom/owner.token)

< {"v":2,"event":"hello","body":{"protocol":2,"epoch":"ep-7f3a","principal":"owner-1a2b","limits":{"control_bytes":65536,"observer_bytes":65536,"operator_bytes":33554432,"connections":64,"reserved_message_bytes":536870912}}}

> {"v":2,"id":1,"cmd":"sessions.list","body":{"after":""}}
< {"v":2,"reply_to":1,"event":"sessions.list","body":{"revision":19,"sessions":[{"session_id":"0198c0de-0000-7000-8000-000000000001","workspace":"/src/loom","name":"retry work","created_at":1756000000000,"status":{"state":"saved"}}],"after":"0198c0de-0000-7000-8000-000000000001"}}

> {"v":2,"id":2,"cmd":"sessions.open","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a"}}
< {"v":2,"reply_to":2,"event":"sessions.open","body":{"state":"opening","operation":"ep-7f3a:op-4"}}

> {"v":2,"id":3,"cmd":"operations.get","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","operation":"ep-7f3a:op-4","epoch":"ep-7f3a"}}
< {"v":2,"reply_to":3,"event":"operations.get","body":{"session_id":"0198c0de-0000-7000-8000-000000000001","workspace":"/src/loom","name":"retry work","created_at":1756000000000,"status":{"state":"resident","incarnation":"ep-7f3a:op-4"}}}

# Session socket: GET /v2/sessions/0198c0de-0000-7000-8000-000000000001/ws
#   Authorization: Bearer 4f1c9a2e...

> {"v":2,"id":1,"cmd":"subscribe","body":{"session":"0198c0de-0000-7000-8000-000000000001"}}
< {"v":2,"reply_to":1,"event":"snapshot_begin","body":{"snapshot_id":"3:0","next_seq":42,"window":"recent","complete_history":false,"record_bytes_limit":33554432,"fragment_bytes_limit":24576,"oldest_seq":40,"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a","incarnation":"ep-7f3a:op-4","connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner"}}

> {"v":2,"id":2,"cmd":"snapshot_next","body":{"snapshot_id":"3:0","index":0}}
< {"v":2,"reply_to":2,"event":"snapshot_chunk","body":{"snapshot_id":"3:0","index":0,"kind":"metadata","record_id":"metadata","record_seq":null,"total_bytes":812,"offset":0,"data":"eyJtaXNzaW5nIjpbXSwiY2VsbHMiOltdLCJ1c2FnZSI6e30sIm1lc3NhZ2VfY291bnQiOjIsInBlZXJzIjpbXX0="}}

> {"v":2,"id":3,"cmd":"snapshot_next","body":{"snapshot_id":"3:0","index":1}}
< {"v":2,"reply_to":3,"event":"snapshot_chunk","body":{"snapshot_id":"3:0","index":1,"kind":"entry","record_id":"0198c0de-0000-7000-8000-000000000041","record_seq":41,"total_bytes":214,"offset":0,"data":"eyJpZCI6IjAxOThjMGRlLTAwMDAtNzAwMC04MDAwLTAwMDAwMDAwMDA0MSJ9"}}

> {"v":2,"id":4,"cmd":"snapshot_next","body":{"snapshot_id":"3:0","index":2}}
< {"v":2,"reply_to":4,"event":"snapshot_end","body":{"snapshot_id":"3:0","index":2,"next_seq":42,"more_after":null}}

# The cut is adopted. next_seq = 42.

> {"v":2,"id":5,"cmd":"prompt","body":{"strand":"main","text":"add a retry to the fetcher"}}
< {"v":2,"reply_to":5,"event":"mutation_outcome","body":{"status":"admitted"}}

< {"v":2,"event":"committed","seq":42,"body":{"strand":"main"}}

< {"v":2,"event":"stream_delta","body":{"strand":"main","op":"op-9","ephemeral":true,"kind":"thinking","text":"The fetcher lives in"}}
< {"v":2,"event":"stream_delta","body":{"strand":"main","op":"op-9","ephemeral":true,"kind":"text","text":"I will wrap the call"}}

> {"v":2,"id":6,"cmd":"catch_up","body":{"from_seq":42}}
< {"v":2,"reply_to":6,"event":"snapshot_begin","body":{"snapshot_id":"3:1","next_seq":43,"window":"catch_up","complete_history":false,"record_bytes_limit":33554432,"fragment_bytes_limit":24576,"oldest_seq":null,"session_id":"0198c0de-0000-7000-8000-000000000001","epoch":"ep-7f3a","incarnation":"ep-7f3a:op-4","connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner"}}

> {"v":2,"id":7,"cmd":"snapshot_next","body":{"snapshot_id":"3:1","index":0}}
< {"v":2,"reply_to":7,"event":"snapshot_chunk","body":{"snapshot_id":"3:1","index":0,"kind":"metadata","record_id":"metadata","record_seq":null,"total_bytes":790,"offset":0,"data":"eyJtaXNzaW5nIjpbXSwiY2VsbHMiOltdfQ=="}}

> {"v":2,"id":8,"cmd":"snapshot_next","body":{"snapshot_id":"3:1","index":1}}
< {"v":2,"reply_to":8,"event":"snapshot_chunk","body":{"snapshot_id":"3:1","index":1,"kind":"entry","record_id":"0198c0de-0000-7000-8000-000000000042","record_seq":42,"total_bytes":268,"offset":0,"data":"eyJpZCI6IjAxOThjMGRlLTAwMDAtNzAwMC04MDAwLTAwMDAwMDAwMDA0MiJ9"}}

> {"v":2,"id":9,"cmd":"snapshot_next","body":{"snapshot_id":"3:1","index":2}}
< {"v":2,"reply_to":9,"event":"snapshot_end","body":{"snapshot_id":"3:1","index":2,"next_seq":43,"more_after":null}}

# The user entry is now in the tree. next_seq = 43.

< {"v":2,"event":"presence","body":{"peers":[{"connection_id":"op-91","origin":{"principal":"owner-1a2b","name":"Owner"},"role":"owner"}]}}

# The client closes the session socket, then the control socket.
```

---

## 11. Discrepancies

Each item names a document that disagrees with the code as of this
writing, and states what the code does. The code wins; the documents
below have not been edited.

1. **`packages/client/protocol.md` is a version 1 document.** It
   specifies `v: 1`, the endpoint `/v1/ws`, and a reply table in which
   `subscribe` answers with a `snapshot` event. The code speaks version
   2 on `/v2/control` and `/v2/sessions/<id>/ws`
   (`client/protocol.gleam:84`, `client/daemon/server.gleam:122-127`). It
   also omits `history`, `escalations_get`, `snapshot_next`, the three
   transfer events, `mutation_outcome`, `committed`, `presence`,
   `attachment`, and `approve`'s `expected_seq` field
   (`client/protocol.gleam:165-170`).

2. **`protocol-change/015` states an outbound chunk limit of 256 KiB.**
   The code advertises and enforces 24576 bytes per decoded fragment and
   32768 bytes per base64 payload
   (`client/daemon/transfer.gleam:28`, `client/protocol.gleam:1411-1414`).

3. **`protocol-change/015`'s body sketch for the transfer events is
   superseded by its own addendum.** The sketch shows
   `snapshot_chunk {snapshot_id, index, entries:[...]}` and
   `snapshot_end {snapshot_id, chunks}`. The code emits the
   fragment shape of the addendum
   (`client/daemon/transfer.gleam:323-344`) and a terminator carrying
   `index`, `next_seq` and `more_after`
   (`client/daemon/transfer.gleam:253-263`).

4. **`protocol-change/015` says a cleartext listener binds only
   loopback and that remote deployment requires TLS at a trusted
   endpoint.** The code accepts no non-loopback bind at all, so there is
   no cleartext remote listener to protect, and the daemon terminates no
   TLS itself (`client/daemon/listen_address.gleam:61-84`).

5. **The `attachment` event is unreachable over the authenticated
   transport.** It is built and sent on the in-process fixture path
   (`client/gateway.gleam:2996-3017`), while the network path routes
   `subscribe` straight to a transfer
   (`client/gateway.gleam:1260-1269`). Its identity fields are carried
   by `snapshot_begin` instead. `protocol-change/018` lists `attachment`
   among the frames that may arrive unsolicited.

6. **`subscribe`'s `from_seq` is decoded but not read over the
   authenticated transport.** The decoder accepts it
   (`client/protocol.gleam:780`) and the fixture path uses it, but the
   network path always begins a `recent` transfer
   (`client/gateway.gleam:1260-1269`). `packages/client/protocol.md`
   documents resume semantics for it.

7. **`denial.enforcement` is documented but never emitted.** The wire
   codec supports it (`client/protocol.gleam:1181-1186`), and the
   server's view constructor always sets it to absent
   (`client/gateway.gleam:2503`).

8. **Two operation phases are missing from the documented label set.**
   `packages/client/protocol.md` lists eight labels. The code also emits
   `checkpoint` (`client/gateway.gleam:5165`) and `navigating`
   (`client/gateway.gleam:3052`).

9. **The spec's control command list is incomplete.**
   `docs/loom-implementation-spec.md` §1.6 names ten control commands.
   The code implements six more: `sessions.isolate`, `sessions.invite`,
   `sessions.set_role`, `sessions.revoke`, `credentials.rotate` and
   `credentials.revoke` (`client/daemon/protocol.gleam:976`). The
   six are specified in `protocol-change/015`'s addenda, so the gap is
   in the spec's summary rather than in the decision record.
   `protocol-change/053` adds a third route, `/v2/claim`, with its one
   command `credentials.claim`, and changes the invitation and rotation
   replies; its phase 2 adds the owner-only `principals.list` and
   `principals.memberships` (§3.23), and `protocol-change/065` adds
   `sessions.members` (§3.24). The spec's summary lacks those too.

10. **`protocol-change/003`, `011` and `013` were written against
    `v: 1`.** Each shows a `v:1` envelope in its proposal text.
    `protocol-change/015` bumped the envelope to `v: 2` afterwards
    (`client/protocol.gleam:84`), so the command and event shapes those
    three define are current while their envelope examples are not.

11. **A malformed command frame is answered with `reply_to: 0`.** The
    network dispatcher replies with id `0` when it cannot read an id
    (`client/gateway.gleam:1238-1246`). No document states this, and a
    client that matches replies strictly by outstanding id will treat
    such a frame as a correlation failure.
