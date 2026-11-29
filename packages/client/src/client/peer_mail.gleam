//// Recipient-owned peer grants and idempotent durable message admission.
////
//// The host invokes this module through the Agency's small endpoint. A send
//// carries authenticated source metadata as data, never a Runtime borrowed
//// from another session. The recipient's grant sequence and receipt absence
//// are compared in the same writer transaction as the delivered prompt.
////
//// A grant is not the only way to be admitted. Under the owner's opt-in
//// `[peers] default_links = "same_owner"` (protocol-change/077) a session is
//// also admitted from every other session that the owner holds alone, `main`
//// to `main`, with the policy's wake permission and no grant recorded. That
//// decision lives in `implicit_wake` and nowhere else: delivery asks it when no
//// grant exists, and the listings the model and the owner read (`Links`,
//// `Grants`, `Roster`) ask it so that what they show is what delivery would
//// admit. An explicit grant for a pair takes precedence over it, and an
//// explicit unlink records a denial that ends it for that direction until the
//// owner grants the pair again.
////
//// The sending session's own endpoint answers four more commands
//// (`OutboxClaim`, `OutboxSettle`, `OutboxDue`, `OutboxReceipt`). They keep
//// one durable row per outgoing message so that a message to an unreachable
//// owner is still owed after a restart; `client/peer_outbox` has the rules and
//// `client/peers.send` the flow. Running them here puts them in the same
//// serialized actor as every other write to the session's peer facts.
////
//// ## Flow
////
//// `handle` → `handle_with` → `deliver` → `implicit_wake`
////
//// 1. `handle_with` receives one `Command` in the recipient's Agency actor;
////    `handle` is the same call for a host with no defaults.
//// 2. `put_clearing` and `delete_denying` change a grant or link together with
////    the denial that a default would otherwise contradict.
//// 3. `deliver` finds the grant's cell, or asks `implicit_wake` when there is
////    none, and commits the message under the guard that matches the decision.
//// 4. `roster`, `implicit_links` and `implicit_grants` list what `deliver`
////    would admit, through the same decision.
//// 5. `overview` summarizes the whole session for the owner's picker.

import client/approval_evidence
import client/attention
import client/attention_feed
import client/internal/message_inspection
import client/internal/peer_outbox_store
import client/peer_outbox
import client/session_brief
import client/span_read
import client/timeline_read
import core/attention as records
import core/clock
import core/entry
import core/glance
import core/ids.{type EntryId, type OpId}
import core/json.{type JsonValue}
import core/message
import core/origin
import core/register
import core/tx
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import machine/codec
import machine/operation
import runtime/api
import runtime/escalation
import runtime/lineage
import runtime/writer
import session/session
import storage/snapshot
import storage/storage
import tools/blob
import web_view/block_clip

/// Waking an idle recipient is an independent operator permission.
pub type Wake {
  /// Delivery is allowed only while the target has an active run.
  BusyOnly

  /// Delivery may start a new run on the explicitly exported strand.
  MayWake
}

/// Whether sessions are linked without a per-pair grant
/// (protocol-change/077).
pub type DefaultLinks {
  /// Every link is an explicit owner grant. This is the default.
  NoDefaultLinks

  /// The owner's own sessions are linked to each other, `main` to `main`, in
  /// both directions. A session that has a member or an observer is not one
  /// of them, so the implicit link never reaches a session another person can
  /// read (`Defaults.eligible`).
  SameOwner
}

/// The daemon-wide choice read from the `[peers]` table.
pub type Policy {
  Policy(
    /// Whether implicit links exist at all.
    links: DefaultLinks,
    /// The wake permission every implicit link carries. An explicit grant for
    /// the same pair carries its own and takes precedence.
    wake: Wake,
  )
}

/// What the daemon lends a session's admission so that it can decide an
/// implicit link: the owner's policy and the one fact the session cannot see
/// for itself, which sessions the owner holds alone.
pub type Defaults {
  Defaults(
    /// The owner's choice.
    policy: Policy,
    /// The resident sessions that have no member and no observer, read from
    /// the catalogue each time it is called. It is called only under
    /// `SameOwner`, and it is read at the moment of each admission and listing
    /// rather than remembered, so inviting a person into a session ends its
    /// implicit links at once. A catalogue that cannot answer yields no
    /// sessions, which refuses every implicit link.
    eligible: fn() -> List(String),
  )
}

/// One directional, exact-strand communication grant.
pub type Grant {
  Grant(
    /// Canonical session identity bound by the sending harness.
    source_session: String,
    /// Exact sending strand, with no wildcard interpretation.
    source_strand: String,
    /// Exact recipient strand explicitly exported by the operator.
    target_strand: String,
    /// Whether admission may wake an idle strand.
    wake: Wake,
  )
}

/// Harness-supplied provenance retained in the atomic receipt.
pub type Source {
  Source(
    /// Canonical sending session identity.
    session: String,
    /// Authenticated sending strand identity.
    strand: String,
    /// Operator-owned display metadata, never parsed as authority.
    metadata: JsonValue,
  )
}

/// The attribution a project trigger carries into a session: the source that
/// produced it, its id, and the actor, all from the engine's stored record and
/// never from a model.
pub type TriggerSource {
  TriggerSource(
    /// The source's name, such as `composer` or `github`.
    source: String,
    /// The stored trigger's id.
    trigger: String,
    /// The person or bot the source names.
    actor: String,
  )
}

/// Commands reachable only through a harness-owned endpoint.
pub type Command {
  /// Owner-authorized grant replacement.
  Allow(grant: Grant)

  /// Owner-authorized grant removal.
  Revoke(grant: Grant)

  /// Records an outgoing link after recipient authorization is durable.
  Link(source_strand: String, target_session: String, target_strand: String)

  /// Removes discovery before recipient revocation.
  Unlink(source_strand: String, target_session: String, target_strand: String)

  /// Returns this strand's explicit outgoing links.
  Links(source_strand: String)

  /// Returns incoming grants to one exact recipient strand for owner inspection.
  Grants(target_strand: String)

  /// Commits the message and request identity together.
  Deliver(source: Source, target: String, message_id: String, text: String)

  /// Admits a stored project trigger to a resident session with the
  /// trigger origin. Only the daemon's project actor sends it, and the actor
  /// is the caller, so there is no grant to check; the remote port refuses it
  /// by construction (`orchestrator_port.served`), so no peer reaches it.
  /// The receipt is keyed on `message_id`, so a repeat admits nothing.
  Trigger(
    from: TriggerSource,
    target: String,
    message_id: String,
    text: String,
    wake: Wake,
  )

  /// Lists only strands this source is authorized to address.
  Describe(strand: String, description: String)
  Activity(strand: String)
  Roster(source_session: String, source_strand: String)

  /// Reads the authenticated caller's pending inputs without consuming them.
  Inbox(strand: String, after: String, limit: Int)

  /// Looks up an ID only within the authenticated caller's pending queues.
  InboxGet(strand: String, entry: String)

  /// Pages materialized user inputs on the caller's conversation branch.
  History(strand: String, before: Int, limit: Int)

  /// Pages existing admission receipts addressed to the caller.
  Received(strand: String, after: String, limit: Int)

  /// Looks up a receipt only when its recorded recipient is the caller.
  ReceivedGet(
    strand: String,
    source_session: String,
    source_strand: String,
    message_id: String,
  )

  /// Looks up an existing receipt for a harness-authenticated sending identity.
  SentReceipt(source_session: String, source_strand: String, message_id: String)

  /// Summarizes the whole session for the owner's cross-session view
  /// (`protocol-change/050`). It reads and never writes, and its answer is
  /// bounded to `overview_row_bytes` whatever the session holds.
  Overview

  /// Lists what the session needs from a person: its open owner-routed asks,
  /// its open finds and its stuck strands, bounded to
  /// `attention_feed.row_bytes` (`protocol-change/120`). It reads and never
  /// writes.
  AttentionFeed

  /// Reads one ask or find with the revision of its cell, in the stored
  /// shape (`protocol-change/120`). It reads and never writes.
  AttentionRead(id: String)

  /// Lists the session's pending approvals as evidence: for each the tool, a
  /// bounded rendering of the action, what held it and the grants it wants, at
  /// the revision of its cell (`client/approval_evidence`). It reads and never
  /// decides, claims or consumes.
  ApprovalRead

  /// Reports the session's recent work as a bounded brief: the latest assistant
  /// text, a few tool steps, the strands, the goal's spend, the peer messages
  /// recorded after `since` (Unix milliseconds) and the last shell command
  /// (`protocol-change/125`). It reads and never writes.
  SessionBrief(since: Int)

  /// Reports one page of the session's timeline cards, the newest `limit` older
  /// than the span `before` begins at (or the newest when it is none), the
  /// cursor for the older ones and the span still open
  /// (`protocol-change/134`). It reads and never writes.
  SessionTimeline(before: Option(Int), limit: Int)

  /// Reports the lines of one timeline span: the records from sequence `from_seq`
  /// to `to_seq`, found by scanning down from the span's last record `last`
  /// (`protocol-change/134`). It reads and never writes.
  SessionSpan(last: String, from_seq: Int, to_seq: Int)

  /// Settles an open record as answered or closed, expecting its cell to be at
  /// `revision` (`protocol-change/120`). The daemon has already decided who may
  /// do it and, for an answer, delivered the prompt.
  AttentionSettle(id: String, revision: Int, settlement: attention.Settlement)

  /// Records that `by` has seen a stuck strand's failure and set it aside, when
  /// the strand's last result is still the failed run `operation` names
  /// (`protocol-change/131`). The daemon has already decided who may do it.
  StuckDismiss(strand: String, operation: String, by: String)

  /// Records an outgoing message in the sender's outbox before its first
  /// delivery attempt (`client/peer_outbox`). The answer says whether the
  /// caller should attempt delivery (`pending`) or already holds a receipt
  /// (`admitted`). Sent only to the sender's own endpoint.
  OutboxClaim(
    source_session: String,
    strand: String,
    session: String,
    target_strand: String,
    message_id: String,
    text: String,
  )

  /// Records what a delivery attempt found. Sent only to the sender's own
  /// endpoint, by `peers.send` and by the outbox drainer.
  OutboxSettle(
    strand: String,
    session: String,
    message_id: String,
    outcome: peer_outbox.Outcome,
  )

  /// Lists the outbox rows that still need an attempt, after refusing the ones
  /// that have waited too long. Sent only to the sender's own endpoint, by the
  /// drainer.
  OutboxDue

  /// Reads the receipt the outbox holds for an admitted message, or null.
  /// Sent only to the sender's own endpoint.
  OutboxReceipt(strand: String, session: String, message_id: String)
}

/// A small endpoint; its closure captures an address, never a runtime graph.
pub type Endpoint {
  Endpoint(
    /// Canonical resident identity, checked after directory lookup.
    session: String,
    /// One bounded request to the recipient's Agency actor, here or on the
    /// orchestrator that owns the session.
    call: fn(Command) -> Result(JsonValue, Failure),
  )
}

/// Why an endpoint call produced no answer from the recipient.
pub type Failure {
  /// The recipient, or the host in front of it, answered and said no: no
  /// catalogue holds the session, no grant, an id reused for different text, a
  /// command the host does not accept. Asking again unchanged cannot succeed.
  Refused(reason: String)

  /// Nobody answered for the recipient: the orchestrator that owns the session
  /// cannot be reached, so the message is neither admitted nor refused. Only a
  /// remote endpoint, or a directory that could not tell who owns the session,
  /// produces it. The sender's outbox treats this and `NotOpen` as "try again
  /// later" and every `Refused` as the recipient's definitive answer.
  Unreachable

  /// The recipient's owner answered, and its catalogue holds the session, but
  /// the session is saved and not resident, so nothing is running to admit the
  /// message. Opening a session is the owner's decision and a message never
  /// causes it (protocol-change/077), so this is not a refusal: the same
  /// request succeeds once the owner opens the session. A session that no
  /// catalogue holds is `Refused`, because nothing will ever open it. A spawn
  /// that another orchestrator answered `NotYetOpen` is `NotOpen` as well
  /// (`remote_spawner.spawn_answer`): the orchestrator answered, and the
  /// child's session is not open yet, often because its pool has no free scope.
  NotOpen
}

/// The text recorded in an outbox row that waited too long for its owner, and
/// the text a model or an operator is shown for an `Unreachable` failure.
pub const unreachable_reason = "owner unreachable"

/// The text a remote owner answers when a command names a session its
/// catalogue holds and that is not resident. `remote/remote_peer` turns it back
/// into `NotOpen`, so it is the one spelling of that fact on the wire, and it is
/// what `reason` gives for `NotOpen`.
pub const not_open_reason =
  "that session is saved, not running; the owner has to open it"

/// The text recorded in an outbox row that waited an hour for its recipient to
/// be opened.
pub const not_opened_in_time_reason = "recipient not opened in time"

/// The failure of a call that was answered locally with an error text. Every
/// local endpoint answers this way, because a local call is always answered.
///
/// ## Examples
///
/// ```gleam
/// assert peer_mail.refused(Error("no grant")) == Error(peer_mail.Refused("no grant"))
/// ```
pub fn refused(answer: Result(a, String)) -> Result(a, Failure) {
  result.map_error(answer, Refused)
}

/// The failure as the single error text the model-facing and operator-facing
/// paths carry.
///
/// ## Examples
///
/// ```gleam
/// assert peer_mail.reason(peer_mail.Unreachable) == "owner unreachable"
/// ```
///
/// ```gleam
/// assert peer_mail.reason(peer_mail.NotOpen) == peer_mail.not_open_reason
/// ```
pub fn reason(failure: Failure) -> String {
  case failure {
    Refused(reason:) -> reason
    Unreachable -> unreachable_reason
    NotOpen -> not_open_reason
  }
}

/// A call's answer with its failure reduced to text, for a caller that does
/// not distinguish an unreachable owner from a refusal.
///
/// ## Examples
///
/// ```gleam
/// assert peer_mail.plain(Error(peer_mail.Unreachable)) == Error("owner unreachable")
/// ```
pub fn plain(answer: Result(a, Failure)) -> Result(a, String) {
  result.map_error(answer, reason)
}

/// The defaults of a host that links nothing implicitly: every embedded
/// session, and a daemon whose configuration has no `[peers]` table.
pub const no_defaults =
  Defaults(
    policy: Policy(links: NoDefaultLinks, wake: BusyOnly),
    eligible: no_sessions,
  )

fn no_sessions() -> List(String) {
  []
}

const grant_prefix = "client/peers/grant/"

const link_prefix = "client/peers/link/"

// A denial records that the owner removed one directional link, so that a
// default link does not bring it back. Both sessions of the pair record it:
// the sender's copy decides what its roster lists and the recipient's decides
// what it admits. Only the pair a default link could join is recorded.
const denial_prefix = "client/peers/denial/"

// The one strand a default link joins on each side. A session's other strands
// (children, branches) are the model's own workers and are linked only by an
// explicit grant naming them.
const default_strand = "main"

/// Maximum number of outgoing links recorded for one source strand.
pub const outgoing_link_limit = 64

/// The encoded size an `Overview` answer never exceeds. The daemon adds a
/// session identity to each answer and places up to 24 of them in one
/// 60,000-byte reply, so this bound is what lets that reply fit without a
/// page cursor.
pub const overview_row_bytes = 2300

// The per-field bounds `protocol-change/050` names. Each is applied with
// `glance.clip`, which cuts on a grapheme boundary.
const overview_message_bytes = 280

const overview_model_bytes = 64

const overview_strand_bytes = 96

const overview_title_bytes = 60

const overview_summary_bytes = 160

const overview_glances = 4

const receipt_prefix = "client/peers/receipt/"

fn digest(value: JsonValue) -> String {
  blob.ref_for(<<json.to_string(value):utf8>>)
}

/// Builds the stable key used to find a persisted peer grant.
fn grant_key(grant: Grant) -> String {
  grant_prefix
  <> digest(
    json.Array([
      json.String(grant.source_session),
      json.String(grant.source_strand),
      json.String(grant.target_strand),
    ]),
  )
}

/// Encodes one peer grant for the durable authority store.
fn grant_value(grant: Grant) -> JsonValue {
  json.Object([
    #("source_session", json.String(grant.source_session)),
    #("source_strand", json.String(grant.source_strand)),
    #("target_strand", json.String(grant.target_strand)),
    #("wake", json.String(wake_word(grant.wake))),
  ])
}

/// Encodes one authorized outgoing peer link for storage.
fn link_value(source: String, session: String, target: String) -> JsonValue {
  json.Object([
    #("source_strand", json.String(source)),
    #("session", json.String(session)),
    #("strand", json.String(target)),
  ])
}

/// Reads the authorized outgoing links available to the caller.
fn outgoing_links(
  runtime: api.Runtime,
  source: String,
) -> Result(List(#(String, JsonValue)), String) {
  use links <- result.try(
    api.reserved_facts(runtime, link_prefix)
    |> result.map_error(string.inspect),
  )
  Ok(
    list.filter(links, fn(pair) { text(pair.1, "source_strand") == Ok(source) }),
  )
}

/// Executes one endpoint command in the recipient's serialized Agency actor,
/// for a host that links nothing implicitly.
///
/// ## Examples
///
/// ```gleam
/// // peer_mail.handle(runtime, clock, command)
/// ```
pub fn handle(
  runtime: api.Runtime,
  clock: clock.Clock,
  command: Command,
) -> Result(JsonValue, String) {
  handle_with(runtime, clock, no_defaults, command)
}

/// Executes one endpoint command in the recipient's serialized Agency actor
/// under the daemon's `defaults`.
///
/// ## Examples
///
/// ```gleam
/// // peer_mail.handle_with(runtime, clock, defaults, command)
/// ```
pub fn handle_with(
  runtime: api.Runtime,
  clock: clock.Clock,
  defaults: Defaults,
  command: Command,
) -> Result(JsonValue, String) {
  handle_reporting(runtime, clock, defaults, attention.silent(), command)
}

/// Executes one endpoint command as `handle_with` does, and calls `report`
/// after an `AttentionSettle` commits, so the catalogue's open ask and find
/// counts drop with the record (protocol-change/122). A refused settle
/// reports nothing, because nothing changed.
///
/// ## Examples
///
/// ```gleam
/// // peer_mail.handle_reporting(runtime, clock, defaults, report, command)
/// ```
pub fn handle_reporting(
  runtime: api.Runtime,
  clock: clock.Clock,
  defaults: Defaults,
  report: attention.Report,
  command: Command,
) -> Result(JsonValue, String) {
  // The incoming peer message determines its state transition and reply.
  case command {
    History(strand, before, limit) ->
      message_inspection.history(runtime.session, strand, before, limit)
    Inbox(strand, after, limit) ->
      message_inspection.inbox(runtime.session, strand, after, limit)
    InboxGet(strand, id) ->
      message_inspection.inbox_get(runtime.session, strand, id)
    Received(strand, after, limit) -> received(runtime, strand, after, limit)
    ReceivedGet(strand, source_session, source_strand, id) ->
      receipt(runtime, source_session, source_strand, id, Some(strand))
    SentReceipt(source_session, source_strand, id) ->
      receipt(runtime, source_session, source_strand, id, None)
    Allow(grant) -> {
      use config <- result.try(
        session.strand_configuration(runtime.session, grant.target_strand)
        |> result.map_error(string.inspect),
      )
      use _ <- result.try(option.to_result(
        config,
        "recipient strand does not exist",
      ))
      let own = own_session(runtime)
      put_clearing(
        runtime,
        grant_key(grant),
        grant_value(grant),
        denial_for(
          grant.source_session,
          grant.source_strand,
          own,
          grant.target_strand,
        ),
      )
    }
    Revoke(grant) -> {
      let own = own_session(runtime)
      delete_denying(
        runtime,
        grant_key(grant),
        denial_for(
          grant.source_session,
          grant.source_strand,
          own,
          grant.target_strand,
        ),
      )
    }
    Link(source, session, target) -> {
      let value = link_value(source, session, target)
      let key = link_prefix <> digest(value)
      use links <- result.try(outgoing_links(runtime, source))

      // The incoming peer message determines its state transition and reply.
      use Nil <- result.try(case list.any(links, fn(pair) { pair.0 == key }) {
        True -> Ok(Nil)
        False ->
          case list.length(links) < outgoing_link_limit {
            True -> Ok(Nil)
            False -> Error("peer roster exceeds the 64-link bound")
          }
      })

      put_clearing(
        runtime,
        key,
        value,
        denial_for(own_session(runtime), source, session, target),
      )
    }
    Unlink(source, session, target) -> {
      use removed <- result.try(delete_denying(
        runtime,
        link_prefix <> digest(link_value(source, session, target)),
        denial_for(own_session(runtime), source, session, target),
      ))

      // A message queued for a link the owner has just removed must not be
      // delivered later, when the recipient might be reachable again.
      use Nil <- result.try(peer_outbox_store.forget_pending(
        runtime,
        source,
        session,
        target,
      ))
      Ok(removed)
    }
    Links(source) -> {
      use links <- result.try(outgoing_links(runtime, source))
      use implicit <- result.try(implicit_links(
        runtime,
        defaults,
        source,
        links,
      ))
      Ok(
        json.Array(list.append(list.map(links, fn(pair) { pair.1 }), implicit)),
      )
    }
    Grants(target) -> {
      use grants <- result.try(
        api.reserved_facts(runtime, grant_prefix)
        |> result.map_error(string.inspect),
      )
      use grants <- result.try(
        list.try_map(grants, fn(pair) { decode_grant(pair.1) }),
      )
      let explicit =
        list.filter(grants, fn(grant) { grant.target_strand == target })
      use implicit <- result.try(implicit_grants(
        runtime,
        defaults,
        target,
        explicit,
      ))
      Ok(json.Array(list.append(list.map(explicit, grant_value), implicit)))
    }
    Deliver(source, target, id, body) ->
      deliver(runtime, clock, defaults, source, target, id, body)
    Trigger(from, target, id, body, wake) ->
      trigger(runtime, clock, from, target, id, body, wake)
    Describe(strand, description) -> {
      case string.byte_size(description) <= 2048 {
        False -> Error("self-description exceeds 2048 bytes")
        True ->
          api.put_reserved_fact(
            runtime,
            "client/peers/description/" <> strand,
            json.String(description),
          )
          |> result.replace(json.Null)
          |> result.map_error(string.inspect)
      }
    }
    Activity(strand) -> activity(runtime, strand)
    Roster(source_session, source_strand) ->
      roster(runtime, defaults, source_session, source_strand)
    Overview -> overview(runtime)
    AttentionFeed -> attention_feed.feed(runtime)
    AttentionRead(id) -> attention_read(runtime, id)
    ApprovalRead -> approval_evidence.read(runtime, None)
    SessionBrief(since) -> session_brief.read(runtime, since)
    SessionTimeline(before, limit) -> timeline_read.read(runtime, before, limit)
    SessionSpan(last, from_seq, to_seq) ->
      span_read.read(runtime, last, from_seq, to_seq)
    AttentionSettle(id, revision, settlement) -> {
      let answer = attention_settle(runtime, clock, id, revision, settlement)

      // The report follows the commit and only a commit.
      case answer {
        Ok(_) -> attention.settled(report, runtime)
        Error(_) -> Nil
      }

      answer
    }
    StuckDismiss(strand, failed_run, by) ->
      stuck_dismiss(runtime, clock, strand, failed_run, by)
    OutboxClaim(source, strand, session, target, id, body) -> {
      let #(now, _) = clock.read(clock)
      peer_outbox_store.claim(
        runtime,
        source,
        peer_outbox.pending(strand, session, target, id, body, now),
      )
    }
    OutboxSettle(strand, session, id, outcome) ->
      peer_outbox_store.settle(runtime, strand, session, id, outcome)
      |> result.replace(json.Null)
    OutboxDue -> {
      let #(now, _) = clock.read(clock)
      peer_outbox_store.due(
        runtime,
        now,
        unreachable_reason,
        not_opened_in_time_reason,
      )
      |> result.map(fn(rows) { json.Array(list.map(rows, peer_outbox.encode)) })
    }
    OutboxReceipt(strand, session, id) ->
      peer_outbox_store.receipt(runtime, strand, session, id)
  }
}

/// Delivers a message through the resolved peer route and records failure details.
fn deliver(
  runtime: api.Runtime,
  clock: clock.Clock,
  defaults: Defaults,
  source: Source,
  target: String,
  id: String,
  body: String,
) -> Result(JsonValue, String) {
  // The route and receipt state determine whether durable delivery can proceed.
  use Nil <- result.try(
    case
      string.byte_size(id) > 0
      && string.byte_size(id) <= 128
      && string.byte_size(body) <= 32_768
    {
      True -> Ok(Nil)
      False -> Error("message id or body exceeds its bound")
    },
  )

  let key = grant_key(Grant(source.session, source.strand, target, BusyOnly))
  use cell <- result.try(
    api.fact_cell(runtime, key) |> result.map_error(string.inspect),
  )

  // A recorded grant is the whole decision when there is one. Only a pair with
  // no grant asks the default, so an explicit grant's wake permission
  // overrides the policy's and an explicit unlink (a grant that is gone, and a
  // denial in its place) is never read as an invitation.

  // The route and receipt state determine whether durable delivery can proceed.
  use #(grant, guards) <- result.try(case cell {
    Some(cell) -> {
      use grant <- result.try(decode_grant(cell.value))

      // The route and receipt state determine whether durable delivery can proceed.
      use Nil <- result.try(
        case
          grant.source_session == source.session
          && grant.source_strand == source.strand
          && grant.target_strand == target
        {
          True -> Ok(Nil)
          False -> Error("peer grant identity mismatch")
        },
      )

      Ok(#(grant, [tx.Expect(register.FactCustom, key, Some(cell.seq))]))
    }
    None -> {
      use implicit <- result.try(implicit_wake(
        runtime,
        defaults,
        source.session,
        source.strand,
        target,
      ))

      // The route and receipt state determine whether durable delivery can proceed.
      case implicit {
        Some(wake) ->
          Ok(
            #(Grant(source.session, source.strand, target, wake), [
              // The default holds only while no grant and no denial has
              // appeared, so a concurrent explicit decision loses the admission
              // as a changed grant does.
              tx.Expect(register.FactCustom, key, None),
              tx.Expect(
                register.FactCustom,
                denial_key(
                  source.session,
                  source.strand,
                  own_session(runtime),
                  target,
                ),
                None,
              ),
            ]),
          )
        None -> Error("no directional peer grant")
      }
    }
  })

  let request =
    json.Object([
      #("source_session", json.String(source.session)),
      #("source_strand", json.String(source.strand)),
      #("target_strand", json.String(target)),
      #("message_id", json.String(id)),
      #("body", json.String(body)),
    ])
  let receipt_key = receipt_key(source.session, source.strand, id)
  let receipt =
    json.Object([
      #("request", request),
      #("source", source.metadata),
      #("admitted", json.Bool(True)),
    ])
  use existing <- result.try(
    api.fact(runtime, receipt_key) |> result.map_error(string.inspect),
  )

  // The route and receipt state determine whether durable delivery can proceed.
  case existing {
    Some(existing) -> same_receipt(existing, request)
    None -> {
      let #(now, _) = clock.read(clock)
      use peer_origin <- result.try(
        origin.validate_peer(source.session, source.strand)
        |> result.map_error(fn(_) { "invalid peer source identity" }),
      )
      let payload =
        message.UserMessage(
          content: [message.UserText(body, None)],
          timestamp: now,
          origin: Some(peer_origin),
        )
      let mark = api.GuardedMark(receipt_key, receipt, guards)

      // The route and receipt state determine whether durable delivery can proceed.
      let accepted = case grant.wake {
        BusyOnly ->
          api.steer_marking(api.on_strand(runtime, target), payload, mark)
          |> result.replace(Nil)
        MayWake ->
          api.send_to_strand_marking(runtime, target, payload, mark)
          |> result.replace(Nil)
      }

      // The route and receipt state determine whether durable delivery can proceed.
      case accepted {
        Ok(Nil) -> {
          api.nudge(api.on_strand(runtime, target))
          Ok(receipt)
        }
        Error(api.FactConflict(_)) -> {
          use existing <- result.try(
            api.fact(runtime, receipt_key) |> result.map_error(string.inspect),
          )
          use existing <- result.try(option.to_result(
            existing,
            "peer grant changed during admission",
          ))
          same_receipt(existing, request)
        }
        Error(error) -> Error(string.inspect(error))
      }
    }
  }
}

// A trigger is the daemon's own act, so it skips the grant that guards a peer
// message and keeps the rest: a bound on the text, an admission receipt that
// commits with the message, and the same wake split. The receipt's request
// names the stored trigger and the target, so reusing a message id for
// anything else fails instead of delivering twice.
/// Admits a stored project trigger with the trigger origin, once.
fn trigger(
  runtime: api.Runtime,
  clock: clock.Clock,
  from: TriggerSource,
  target: String,
  id: String,
  body: String,
  wake: Wake,
) -> Result(JsonValue, String) {
  // The same bounds a peer message has, so a trigger cannot carry more.
  use Nil <- result.try(
    case
      string.byte_size(id) > 0
      && string.byte_size(id) <= 128
      && string.byte_size(body) <= 32_768
    {
      True -> Ok(Nil)
      False -> Error("message id or body exceeds its bound")
    },
  )

  use trigger_origin <- result.try(
    origin.validate_trigger(from.source, from.trigger, from.actor)
    |> result.map_error(fn(_) { "invalid trigger attribution" }),
  )

  let request =
    json.Object([
      #("source_session", json.String("trigger")),
      #("source_strand", json.String(from.source)),
      #("target_strand", json.String(target)),
      #("message_id", json.String(id)),
      #("body", json.String(body)),
    ])
  let key = receipt_key("trigger", from.source, id)
  let receipt =
    json.Object([
      #("request", request),
      #("source", json.Object([#("trigger", json.String(from.trigger))])),
      #("admitted", json.Bool(True)),
    ])
  use existing <- result.try(
    api.fact(runtime, key) |> result.map_error(string.inspect),
  )

  // A repeat of a delivered trigger answers its receipt and admits nothing.
  case existing {
    Some(existing) -> same_receipt(existing, request)
    None -> {
      let #(now, _) = clock.read(clock)
      let payload =
        message.UserMessage(
          content: [message.UserText(body, None)],
          timestamp: now,
          origin: Some(trigger_origin),
        )
      let mark = api.GuardedMark(key, receipt, [])

      // A busy-only trigger steers a run that is already going and never starts
      // one. A may-wake trigger starts a run on an idle strand.
      let accepted = case wake {
        BusyOnly ->
          api.steer_marking(api.on_strand(runtime, target), payload, mark)
          |> result.replace(Nil)
        MayWake ->
          api.send_to_strand_marking(runtime, target, payload, mark)
          |> result.replace(Nil)
      }

      // Admission and the receipt committed together, so the nudge may follow.
      case accepted {
        Ok(Nil) -> {
          api.nudge(api.on_strand(runtime, target))
          Ok(receipt)
        }
        Error(api.FactConflict(_)) -> {
          use existing <- result.try(
            api.fact(runtime, key) |> result.map_error(string.inspect),
          )
          use existing <- result.try(option.to_result(
            existing,
            "trigger receipt vanished during admission",
          ))
          same_receipt(existing, request)
        }
        Error(error) -> Error(string.inspect(error))
      }
    }
  }
}

/// Checks whether two admission receipts describe the same durable request.
fn same_receipt(
  receipt: JsonValue,
  request: JsonValue,
) -> Result(JsonValue, String) {
  case field(receipt, "request") == Ok(request) {
    True -> Ok(receipt)
    False ->
      Error("message id was already used for different content or target")
  }
}

/// Builds the bounded peer roster from activity and authorized exports.
fn roster(
  runtime: api.Runtime,
  defaults: Defaults,
  source: String,
  strand: String,
) -> Result(JsonValue, String) {
  use grants <- result.try(
    api.reserved_facts(runtime, grant_prefix)
    |> result.map_error(string.inspect),
  )
  use grants <- result.try(
    list.try_map(grants, fn(pair) { decode_grant(pair.1) }),
  )
  let explicit =
    list.filter(grants, fn(grant) {
      grant.source_session == source && grant.source_strand == strand
    })

  // A default link is one more row of the same shape, so a model reads it as it
  // reads a grant, and an explicit grant for the pair has already answered.

  // The requested scope determines which peer and activity records are exposed.
  use implicit <- result.try(
    case
      list.any(explicit, fn(grant) { grant.target_strand == default_strand })
    {
      True -> Ok(None)
      False -> implicit_wake(runtime, defaults, source, strand, default_strand)
    },
  )

  // The requested scope determines which peer and activity records are exposed.
  let targets = case implicit {
    Some(wake) ->
      list.append(explicit, [Grant(source, strand, default_strand, wake)])
    None -> explicit
  }

  use rows <- result.try(
    list.try_map(targets, fn(grant) {
      use state <- result.try(
        session.strand_state(runtime.session, grant.target_strand)
        |> result.map_error(string.inspect),
      )
      use state <- result.try(option.to_result(
        state,
        "recipient strand does not exist",
      ))
      use cell <- result.try(
        api.fact(runtime, lineage.register_key(grant.target_strand))
        |> result.map_error(string.inspect),
      )

      // The requested scope determines which peer and activity records are exposed.
      let parent = case cell {
        Some(value) ->
          case lineage.decode(value) {
            Ok(cell) -> json.String(cell.parent)
            Error(_) -> json.Null
          }
        None -> json.Null
      }

      use observed <- result.try(activity(runtime, grant.target_strand))
      Ok(
        json.Object([
          #("activity", observed),
          #("strand", json.String(grant.target_strand)),
          #("parent", parent),
          #("current_operation", case state.value.current_operation {
            None -> json.Null
            Some(op) -> json.String(ids.op_id_to_string(op))
          }),
          #("wake", json.String(wake_word(grant.wake))),
        ]),
      )
    }),
  )
  Ok(json.Array(rows))
}

fn wake_word(wake: Wake) -> String {
  case wake {
    BusyOnly -> "busy_only"
    MayWake -> "may_wake"
  }
}

// The session's own canonical identity, which a default link and a denial
// both name as one end of the pair.
fn own_session(runtime: api.Runtime) -> String {
  ids.session_id_to_string(runtime.session_id)
}

// Decides whether a default link admits `source_strand` of `source_session`
// into `target_strand` of this session, and with which wake permission.
//
// This is the only place a default link is decided. Delivery, the roster, the
// outgoing list and the incoming list all call it or the same predicates it
// is built from, so what they show is what delivery admits and no second path
// can drift from the first. A pair is admitted only when every one of these
// holds:
//
// 1. the owner chose `same_owner`;
// 2. both strands are `main`, so a session's workers are never reachable
//    without a grant naming them;
// 3. the source is another session, since a session does not message itself
//    by default;
// 4. no denial of the pair is recorded here, which an explicit unlink writes;
// 5. the source and this session are both among the sessions the owner holds
//    alone (`Defaults.eligible`).
//
// The caller has already found no grant for the pair. The answer is the
// policy's wake permission, or `None`.
/// Determines whether the current recipient activity permits a wake.
fn implicit_wake(
  runtime: api.Runtime,
  defaults: Defaults,
  source_session: String,
  source_strand: String,
  target_strand: String,
) -> Result(Option(Wake), String) {
  let own = own_session(runtime)

  // The recipient activity and granted wake policy determine whether delivery may start work.
  case defaults.policy.links {
    NoDefaultLinks -> Ok(None)
    SameOwner ->
      case default_pair(source_strand, target_strand) && source_session != own {
        False -> Ok(None)
        True -> {
          use denied <- result.try(denied(
            runtime,
            denial_key(source_session, source_strand, own, target_strand),
          ))
          let held = defaults.eligible()

          // The recipient activity and granted wake policy determine whether delivery may start work.
          case
            !denied
            && list.contains(held, source_session)
            && list.contains(held, own)
          {
            True -> Ok(Some(defaults.policy.wake))
            False -> Ok(None)
          }
        }
      }
  }
}

fn default_pair(source_strand: String, target_strand: String) -> Bool {
  source_strand == default_strand && target_strand == default_strand
}

/// Builds the stable identity for a peer delivery denial.
fn denial_key(
  source_session: String,
  source_strand: String,
  target_session: String,
  target_strand: String,
) -> String {
  denial_prefix
  <> digest(
    json.Array([
      json.String(source_session),
      json.String(source_strand),
      json.String(target_session),
      json.String(target_strand),
    ]),
  )
}

fn denied(runtime: api.Runtime, key: String) -> Result(Bool, String) {
  api.fact(runtime, key)
  |> result.map(option.is_some)
  |> result.map_error(string.inspect)
}

// One recorded denial, ready to write.
type Denial {
  Denial(key: String, value: JsonValue)
}

// The denial an explicit decision about this pair clears or records, or none
// when the pair is not one a default link could join.
/// Resolves a denial record for the requested peer operation.
fn denial_for(
  source_session: String,
  source_strand: String,
  target_session: String,
  target_strand: String,
) -> Option(Denial) {
  case default_pair(source_strand, target_strand) {
    False -> None
    True ->
      Some(Denial(
        denial_key(source_session, source_strand, target_session, target_strand),
        json.Object([
          #("source_session", json.String(source_session)),
          #("source_strand", json.String(source_strand)),
          #("target_session", json.String(target_session)),
          #("target_strand", json.String(target_strand)),
        ]),
      ))
  }
}

// Writes an explicit cell and, in the same transaction, removes the denial
// that would otherwise outlive the owner's decision to link the pair again.
/// Persists a peer value while clearing a stale denial atomically.
fn put_clearing(
  runtime: api.Runtime,
  key: String,
  value: JsonValue,
  denial: Option(Denial),
) -> Result(JsonValue, String) {
  use cell <- result.try(
    api.fact_cell(runtime, key) |> result.map_error(string.inspect),
  )
  let write =
    api.ReservedFactSet(api.ReservedFactChange(
      key:,
      value:,
      expected: option.map(cell, fn(held) { held.seq }),
    ))

  // The put clearing state determines which branch is valid for this peer operation.
  use clearing <- result.try(case denial {
    None -> Ok([])
    Some(Denial(key: denial_key, ..)) -> {
      use held <- result.try(
        api.fact_cell(runtime, denial_key) |> result.map_error(string.inspect),
      )
      Ok(case held {
        Some(held) -> [api.ReservedFactRemove(denial_key, held.seq)]
        None -> []
      })
    }
  })

  api.edit_reserved_facts(runtime, [write, ..clearing])
  |> result.replace(json.Null)
  |> result.map_error(string.inspect)
}

// Removes an explicit cell and, in the same transaction, records the denial
// that stops a default link from bringing the pair back. The denial is written
// even when the cell is already gone, because removing a pair that exists only
// as a default link is exactly what the owner may ask for.
/// Deletes a peer value and records a denial if deletion is refused.
fn delete_denying(
  runtime: api.Runtime,
  key: String,
  denial: Option(Denial),
) -> Result(JsonValue, String) {
  use cell <- result.try(
    api.fact_cell(runtime, key) |> result.map_error(string.inspect),
  )

  // The delete denying state determines which branch is valid for this peer operation.
  let removal = case cell {
    Some(held) -> [api.ReservedFactRemove(key, held.seq)]
    None -> []
  }

  // The delete denying state determines which branch is valid for this peer operation.
  use recording <- result.try(case denial {
    None -> Ok([])
    Some(Denial(key: denial_key, value:)) -> {
      use held <- result.try(
        api.fact_cell(runtime, denial_key) |> result.map_error(string.inspect),
      )
      Ok([
        api.ReservedFactSet(api.ReservedFactChange(
          key: denial_key,
          value:,
          expected: option.map(held, fn(held) { held.seq }),
        )),
      ])
    }
  })

  api.edit_reserved_facts(runtime, list.append(recording, removal))
  |> result.replace(json.Null)
  |> result.map_error(string.inspect)
}

// Whether `id` already has a recorded outgoing link to this strand pair.
fn recorded_link(explicit: List(#(String, JsonValue)), id: String) -> Bool {
  list.any(explicit, fn(pair) {
    text(pair.1, "session") == Ok(id)
    && text(pair.1, "strand") == Ok(default_strand)
  })
}

// This session's default outgoing links, as rows of the same shape as a
// recorded link with `default: true`. A pair that already has a recorded link
// is not repeated, a denied pair is left out, and the rows share the explicit
// links' bound. The recipient's own denial is not consulted here: a pair the
// owner unlinked is denied on both sides, so this side's copy is the one that
// decides what the roster lists.
/// Projects authorized outgoing links from the current peer catalogue.
fn implicit_links(
  runtime: api.Runtime,
  defaults: Defaults,
  source_strand: String,
  explicit: List(#(String, JsonValue)),
) -> Result(List(JsonValue), String) {
  let own = own_session(runtime)

  // The catalogue state determines which authorized outgoing links can be projected.
  case defaults.policy.links, source_strand == default_strand {
    NoDefaultLinks, _ | SameOwner, False -> Ok([])
    SameOwner, True -> {
      let held = defaults.eligible()

      // The catalogue state determines which authorized outgoing links can be projected.
      case list.contains(held, own) {
        False -> Ok([])
        True -> {
          use rows <- result.try(
            held
            |> list.filter(fn(id) { id != own && !recorded_link(explicit, id) })
            |> list.try_map(fn(id) {
              use denied <- result.try(denied(
                runtime,
                denial_key(own, source_strand, id, default_strand),
              ))
              Ok(case denied {
                True -> None
                False ->
                  Some(
                    json.Object([
                      #("source_strand", json.String(source_strand)),
                      #("session", json.String(id)),
                      #("strand", json.String(default_strand)),
                      #("default", json.Bool(True)),
                    ]),
                  )
              })
            }),
          )
          Ok(list.take(
            option.values(rows),
            int.max(outgoing_link_limit - list.length(explicit), 0),
          ))
        }
      }
    }
  }
}

// The default links that reach this session's `target` strand, as rows of the
// same shape as a recorded grant with `default: true`.
/// Projects the grants implied by the caller and current peer authority.
fn implicit_grants(
  runtime: api.Runtime,
  defaults: Defaults,
  target: String,
  explicit: List(Grant),
) -> Result(List(JsonValue), String) {
  let own = own_session(runtime)

  // The available authority determines which peer grants can be reconstructed.
  case defaults.policy.links, target == default_strand {
    NoDefaultLinks, _ | SameOwner, False -> Ok([])
    SameOwner, True -> {
      let held = defaults.eligible()

      // The available authority determines which peer grants can be reconstructed.
      case list.contains(held, own) {
        False -> Ok([])
        True -> {
          use rows <- result.try(
            held
            |> list.filter(fn(id) {
              id != own
              && !list.any(explicit, fn(grant) {
                grant.source_session == id
                && grant.source_strand == default_strand
              })
            })
            |> list.try_map(fn(id) {
              use denied <- result.try(denied(
                runtime,
                denial_key(id, default_strand, own, target),
              ))
              Ok(case denied {
                True -> None
                False ->
                  Some(
                    json.Object([
                      #("source_session", json.String(id)),
                      #("source_strand", json.String(default_strand)),
                      #("target_strand", json.String(target)),
                      #("wake", json.String(wake_word(defaults.policy.wake))),
                      #("default", json.Bool(True)),
                    ]),
                  )
              })
            }),
          )
          Ok(option.values(rows))
        }
      }
    }
  }
}

/// Decodes one persisted peer grant and validates its fields.
fn decode_grant(value: JsonValue) -> Result(Grant, String) {
  use source_session <- result.try(text(value, "source_session"))
  use source_strand <- result.try(text(value, "source_strand"))
  use target_strand <- result.try(text(value, "target_strand"))
  use wake <- result.try(text(value, "wake"))

  // The decode grant state determines which branch is valid for this peer operation.
  use wake <- result.try(case wake {
    "busy_only" -> Ok(BusyOnly)
    "may_wake" -> Ok(MayWake)
    _ -> Error("invalid peer wake permission")
  })

  Ok(Grant(source_session:, source_strand:, target_strand:, wake:))
}

/// Reads a required field from a peer result value.
fn field(value: JsonValue, key: String) -> Result(JsonValue, String) {
  case value {
    json.Object(fields) ->
      list.key_find(fields, key)
      |> result.map_error(fn(_) { "missing peer field " <> key })
    _ -> Error("expected peer object")
  }
}

/// Extracts text from a structured peer value.
fn text(value: JsonValue, key: String) -> Result(String, String) {
  use value <- result.try(field(value, key))

  // The value shape determines whether it can be represented as text.
  case value {
    json.String(value) -> Ok(value)
    _ -> Error("expected peer text field " <> key)
  }
}

/// Decodes host-observed peer activity into the public activity record.
fn activity(runtime: api.Runtime, strand: String) -> Result(JsonValue, String) {
  use state <- result.try(
    session.strand_state(runtime.session, strand)
    |> result.map_error(string.inspect),
  )
  use state <- result.try(option.to_result(state, "strand does not exist"))
  use terminal <- result.try(
    session.last_result(runtime.session, strand)
    |> result.map_error(string.inspect),
  )
  use description <- result.try(
    api.fact(runtime, "client/peers/description/" <> strand)
    |> result.map_error(string.inspect),
  )
  use git <- result.try(
    api.fact(runtime, "client/peers/git-observation")
    |> result.map_error(string.inspect),
  )
  Ok(
    json.Object([
      #("strand", json.String(strand)),
      #("state_commit_sequence", json.Int(state.seq)),
      #("current_operation", case state.value.current_operation {
        Some(op) -> json.String(ids.op_id_to_string(op))
        None -> json.Null
      }),
      #("last_terminal", case terminal {
        None -> json.Null
        Some(last) ->
          json.Object([
            #("commit_sequence", json.Int(last.seq)),
            #(
              "operation",
              json.String(ids.op_id_to_string(api.result_operation(last.value))),
            ),
            #("outcome", json.String(string.inspect(last.value))),
          ])
      }),
      #(
        "model_claim",
        json.Object([
          #("author", json.String("model")),
          #("description", option.unwrap(description, json.Null)),
        ]),
      ),
      #("git_observation", option.unwrap(git, json.Null)),
    ]),
  )
}

// One session's activity, as the owner's session picker shows it. Every
// read here is a single register, one entry, or one prefix listing (the asks
// are one more, the one `attention.summary` makes), so the
// Agency actor answering it is held for a fixed number of store calls
// rather than a walk over the conversation.
/// Builds a bounded human-readable overview of peer activity.
fn overview(runtime: api.Runtime) -> Result(JsonValue, String) {
  use states <- result.try(strand_operations(runtime))
  use escalations <- result.try(
    api.escalations(runtime) |> result.map_error(string.inspect),
  )
  use last <- result.try(
    session.last_result(runtime.session, "main")
    |> result.map_error(string.inspect),
  )
  use configuration <- result.try(
    session.strand_configuration(runtime.session, "main")
    |> result.map_error(string.inspect),
  )
  use glances <- result.try(current_glances(runtime, states))
  use asks <- result.map(attention.asks(runtime))
  let last = option.map(last, fn(cell) { cell.value })
  let #(doing, approvals, working) = standing_from(states, escalations, last)
  let state = doing_word(doing)

  // The overview state determines which branch is valid for this peer operation.
  let model = case configuration {
    Some(cell) ->
      json.String(glance.clip(cell.value.model.model_id, overview_model_bytes))
    None -> json.Null
  }

  let base = [
    #("state", json.String(state)),
    #("strands", json.Int(list.length(states))),
    #("working", json.Int(working)),
    #("approvals", json.Int(approvals)),
    #("asks", json.Int(list.length(attention.open_owner_asks(asks)))),
    #("last_outcome", last_outcome(last)),
    #("model", model),
    #("turn_started_at", turn_started_at(states)),
    ..case approval_evidence.wants(escalations) {
      // The member is present only while an approval is pending and it wants a
      // grant the line has words for.
      Some(line) -> [#("wants", json.String(line))]
      None -> []
    }
  ]
  let #(message, message_at) = final_message(runtime, last)
  fit_overview(base, message, message_at, glances)
}

/// One record in the stored shape beside its revision. A record that is not
/// there is `not_found`, the word the daemon turns into its refusal.
fn attention_read(
  runtime: api.Runtime,
  id: String,
) -> Result(JsonValue, String) {
  case attention.read(runtime, id) {
    Ok(attention.StoredAsk(ask:, revision:)) ->
      Ok(stored_record(records.encode_ask(ask), revision))
    Ok(attention.StoredFind(find:, revision:)) ->
      Ok(stored_record(records.encode_find(find), revision))
    Error(attention.NoSuchRecord) -> Error("not_found")
    Error(attention.Unreadable(reason:)) -> Error(reason)
  }
}

/// The reply of `AttentionRead`: the revision and the record as it is stored.
fn stored_record(record: JsonValue, revision: Int) -> JsonValue {
  json.Object([
    #("revision", json.Int(revision)),
    #("record", record),
  ])
}

/// Settles a record and answers its new revision. The refusals are the words
/// `not_found`, `conflict` and `bad_request`, which the daemon maps onto its
/// own codes; anything else is the store's own reason.
fn attention_settle(
  runtime: api.Runtime,
  time: clock.Clock,
  id: String,
  revision: Int,
  settlement: attention.Settlement,
) -> Result(JsonValue, String) {
  case attention.settle(runtime, time, id, revision, settlement) {
    Ok(settled) -> Ok(json.Object([#("revision", json.Int(settled))]))
    Error(attention.Missing) -> Error("not_found")
    Error(attention.Moved) | Error(attention.AlreadySettled) ->
      Error("conflict")
    Error(attention.WrongKind) -> Error("bad_request")
    Error(attention.Failed(reason:)) -> Error(reason)
  }
}

/// Dismisses a stuck strand's failure and words the refusals as the other
/// attention commands do: `not_found` for a strand with nothing to dismiss and
/// `conflict` for a failure that is no longer the strand's own.
fn stuck_dismiss(
  runtime: api.Runtime,
  time: clock.Clock,
  strand: String,
  failed_run: String,
  by: String,
) -> Result(JsonValue, String) {
  case attention_feed.dismiss_stuck(runtime, time, strand, failed_run, by) {
    Ok(Nil) -> Ok(json.Object([]))
    Error(attention_feed.UnknownStrand) -> Error("not_found")
    Error(attention_feed.StaleFailure) | Error(attention_feed.DismissalLost) ->
      Error("conflict")
    Error(attention_feed.DismissalUnavailable(reason:)) -> Error(reason)
  }
}

/// What a session is doing, as its overview words it and as a spawner's
/// sidebar draws it (protocol-change/094).
pub type Doing {
  /// A request is pending, or main's last run failed and nothing has run since.
  NeedsAnswer

  /// A strand is running and nothing is asked.
  Running

  /// Nothing is running and nothing is asked.
  Resting
}

/// What a session is doing and how many approvals it holds, from the same reads
/// the overview makes.
///
/// ## Examples
///
/// ```gleam
/// // peer_mail.standing(runtime) == Ok(#(peer_mail.Resting, 0))
/// ```
pub fn standing(runtime: api.Runtime) -> Result(#(Doing, Int), String) {
  use states <- result.try(strand_operations(runtime))
  use escalations <- result.try(
    api.escalations(runtime) |> result.map_error(string.inspect),
  )
  use last <- result.map(
    session.last_result(runtime.session, "main")
    |> result.map_error(string.inspect),
  )
  let #(doing, approvals, _working) =
    standing_from(
      states,
      escalations,
      option.map(last, fn(cell) { cell.value }),
    )
  #(doing, approvals)
}

// The one rule for the three words, shared by the overview and `standing`. A
// failed main run asks for the operator only once main has stopped: a main
// already running its next operation has moved past the failure. The figures
// are the doing, the pending approvals and the strands with a run.
/// Converts an observed strand state into its stable standing description.
fn standing_from(
  states: List(#(String, Option(OpId))),
  escalations: List(escalation.Escalation),
  last: Option(operation.LastResult),
) -> #(Doing, Int, Int) {
  let approvals =
    list.count(escalations, fn(record) { record.status == escalation.Pending })
  let working = list.count(states, fn(pair) { option.is_some(pair.1) })

  // The standing from state determines which branch is valid for this peer operation.
  let main_running = case list.key_find(states, "main") {
    Ok(Some(_)) -> True
    Ok(None) | Error(Nil) -> False
  }

  // Determine whether terminal failure requires user intervention.

  // The standing from state determines which branch is valid for this peer operation.
  let failed = case last {
    Some(operation.RunLastResult(outcome: operation.RunFailed(_), ..)) -> True
    Some(operation.RunLastResult(..))
    | Some(operation.CompactionLastResult(..))
    | Some(operation.NavigationLastResult(..))
    | None -> False
  }

  // The standing from state determines which branch is valid for this peer operation.
  let doing = case approvals > 0 || { failed && !main_running }, working > 0 {
    True, _ -> NeedsAnswer
    False, True -> Running
    False, False -> Resting
  }

  #(doing, approvals, working)
}

/// Renders the current operation state as a concise word.
fn doing_word(state: Doing) -> String {
  case state {
    NeedsAnswer -> "needs_you"
    Running -> "working"
    Resting -> "idle"
  }
}

// Every strand's current operation, from one listing of the strand-state
// namespace rather than one read per strand name.
/// Lists the operations currently attributed to the strand.
fn strand_operations(
  runtime: api.Runtime,
) -> Result(List(#(String, Option(OpId))), String) {
  use cells <- result.try(
    writer.list_registers(runtime.tree.writer, register.StrandState, None)
    |> result.map_error(string.inspect),
  )
  list.try_map(cells, fn(pair) {
    let #(strand, storage.Register(value:, ..)) = pair
    codec.decode_strand_state(value.payload)
    |> result.map(fn(state) { #(strand, state.current_operation) })
    |> result.map_error(string.inspect)
  })
}

// The glances a reader may still show: `main`'s first when it has a current
// one, then the others newest first. `core/glance` says a glance describes
// one operation and is shown only while that operation is its strand's
// current one, so a cell left behind by a finished task is dropped here
// rather than reported as present work. `main` leads because `fit_overview`
// sheds from the end, and the session's own current work is the line the
// attention inbox needs last of all to lose.
/// Builds the bounded set of current peer activity summaries.
fn current_glances(
  runtime: api.Runtime,
  states: List(#(String, Option(OpId))),
) -> Result(List(JsonValue), String) {
  use cells <- result.try(
    api.reserved_facts(runtime, prefix: glance.key_prefix)
    |> result.map_error(string.inspect),
  )
  let current =
    states
    |> list.filter_map(fn(pair) {
      case pair.1 {
        Some(op) -> Ok(#(pair.0, ids.op_id_to_string(op)))
        None -> Error(Nil)
      }
    })
    |> dict.from_list
  let live =
    cells
    |> list.filter_map(fn(pair) {
      use strand <- result.try(glance.strand_of(pair.0))
      use cell <- result.try(glance.decode(pair.1) |> result.replace_error(Nil))

      // The current glances state determines which branch is valid for this peer operation.
      case dict.get(current, strand) == Ok(cell.operation) {
        True -> Ok(#(strand, cell))
        False -> Error(Nil)
      }
    })
    |> list.sort(fn(left, right) { int.compare({ right.1 }.at, { left.1 }.at) })
  let #(primary, others) =
    list.partition(live, fn(pair) { pair.0 == default_strand })

  list.append(primary, others)
  |> list.take(overview_glances)
  |> list.map(glance_line)
  |> Ok
}

/// Renders one peer activity summary as a text line.
fn glance_line(pair: #(String, glance.Glance)) -> JsonValue {
  let #(strand, cell) = pair
  json.Object([
    #("strand", json.String(glance.clip(strand, overview_strand_bytes))),
    #("title", json.String(glance.clip(cell.title, overview_title_bytes))),
    #("summary", json.String(glance.clip(cell.summary, overview_summary_bytes))),
  ])
}

/// Extracts the latest terminal outcome from the strand activity.
fn last_outcome(last: Option(operation.LastResult)) -> JsonValue {
  case last {
    Some(operation.RunLastResult(outcome: operation.RunCompleted(_), ..)) ->
      json.String("completed")
    Some(operation.RunLastResult(outcome: operation.RunFailed(_), ..)) ->
      json.String("failed")
    Some(operation.RunLastResult(outcome: operation.RunAborted, ..)) ->
      json.String("aborted")

    // A compaction or navigation is not a run, so it has no outcome the
    // picker could show as the session's last result.
    Some(operation.CompactionLastResult(..))
    | Some(operation.NavigationLastResult(..))
    | None -> json.Null
  }
}

// The time main's current turn began, as the mint time of its current
// operation's id, in Unix milliseconds (protocol-change/050, the addendum on
// times). It is null when main is not running a turn, so a page reads a
// number as "a turn is running and began then" and never as the time of the
// last one.
/// The mint time of main's current operation, or null when it has none.
fn turn_started_at(states: List(#(String, Option(OpId)))) -> JsonValue {
  case list.key_find(states, default_strand) {
    Ok(Some(operation)) -> json.Int(ids.op_id_timestamp_ms(operation))
    Ok(None) | Error(Nil) -> json.Null
  }
}

// The final assistant text of main's last run and the time of its entry.
// `LastResult` holds only the entry id, so this is one point read of that
// entry; a run with no final answer, or an entry with no text, reports null
// for both, so a time is never present without the words it dates.
/// Selects the final assistant message, and when it was written, from the
/// materialized history.
fn final_message(
  runtime: api.Runtime,
  last: Option(operation.LastResult),
) -> #(JsonValue, JsonValue) {
  // A run with a final answer reports its text and the time of its entry.
  case last {
    Some(operation.RunLastResult(final_assistant: Some(id), ..)) -> {
      let #(text, at) = assistant_text(runtime, id)

      // The cut keeps the message's newlines and ends between blocks, so a
      // page can take the first line as a title and draw the rest as Markdown.
      // A message of only whitespace is null here rather than an empty string.
      case block_clip.clip(text, overview_message_bytes) {
        "" -> #(json.Null, json.Null)
        text -> #(json.String(text), json.Int(at))
      }
    }
    Some(operation.RunLastResult(final_assistant: None, ..))
    | Some(operation.CompactionLastResult(..))
    | Some(operation.NavigationLastResult(..))
    | None -> #(json.Null, json.Null)
  }
}

/// Extracts assistant text and its entry's time from a materialized peer
/// entry.
fn assistant_text(runtime: api.Runtime, id: EntryId) -> #(String, Int) {
  case writer.get_entries(runtime.tree.writer, [id]) {
    Error(_) -> #("", 0)
    Ok(found) ->
      case dict.get(found, id) {
        Ok(entry.MessageEntry(
          message: message.AssistantMessage(content:, ..),
          ts:,
          ..,
        )) -> #(
          content
            |> list.filter_map(fn(block) {
              case block {
                message.AssistantText(text:, ..) -> Ok(text)
                _ -> Error(Nil)
              }
            })
            |> string.join("\n\n"),
          ts,
        )
        _ -> #("", 0)
      }
  }
}

// Each field is clipped, but JSON escaping can still grow a clipped string
// several times over, so the encoded row is measured. An oversized row sheds
// glances from the end of the list, so `main`'s, which leads it, is the last
// to go, and then the final message. What remains is counts,
// fixed names, and a model clipped to 64 bytes, which fits even escaped.
/// Trims overview text to fit its declared output bound.
fn fit_overview(
  base: List(#(String, JsonValue)),
  message: JsonValue,
  message_at: JsonValue,
  glances: List(JsonValue),
) -> JsonValue {
  let row =
    json.Object(
      list.append(base, [
        #("last_message", message),
        #("last_message_at", message_at),
        #("glances", json.Array(glances)),
      ]),
    )
  let fits = string.byte_size(json.to_string(row)) <= overview_row_bytes

  // The fit overview state determines which branch is valid for this peer operation.
  case fits, glances, message {
    True, _, _ -> row
    False, [_, ..], _ ->
      fit_overview(
        base,
        message,
        message_at,
        list.take(glances, list.length(glances) - 1),
      )
    False, [], json.Null -> row
    False, [], _ -> fit_overview(base, json.Null, json.Null, [])
  }
}

// Admission history survives operation cleanup. A receipt's stored request
// owns authorization; neither an opaque key nor an input argument grants read
// access to another recipient. Sender calls arrive only from the peer router.
/// Builds the durable key for an admitted outgoing peer request.
fn receipt_key(
  source_session: String,
  source_strand: String,
  id: String,
) -> String {
  receipt_prefix
  <> digest(
    json.Array([
      json.String(source_session),
      json.String(source_strand),
      json.String(id),
    ]),
  )
}

/// Decodes a durable receipt for the outgoing peer request.
fn receipt(
  runtime: api.Runtime,
  source_session: String,
  source_strand: String,
  id: String,
  recipient: Option(String),
) -> Result(JsonValue, String) {
  use found <- result.try(
    api.fact(runtime, receipt_key(source_session, source_strand, id))
    |> result.map_error(string.inspect),
  )

  // The receipt state determines which branch is valid for this peer operation.
  case found {
    None -> Ok(json.Null)
    Some(value) -> {
      use request <- result.try(field(value, "request"))
      use source <- result.try(text(request, "source_session"))
      use strand <- result.try(text(request, "source_strand"))
      use target <- result.try(text(request, "target_strand"))
      use message_id <- result.try(text(request, "message_id"))
      let permitted =
        source == source_session
        && strand == source_strand
        && message_id == id
        && case recipient {
          None -> True
          Some(own) -> target == own
        }

      // The receipt state determines which branch is valid for this peer operation.
      case permitted {
        True -> message_inspection.bounded(value)
        False -> Ok(json.Null)
      }
    }
  }
}

/// Reads retained delivery receipts from the caller-owned receipt store.
fn received(
  runtime: api.Runtime,
  strand: String,
  after: String,
  limit: Int,
) -> Result(JsonValue, String) {
  use Nil <- result.try(message_inspection.valid_limit(limit, 64))
  use cut <- result.try(
    runtime.session.snapshot_reader.capture(
      snapshot.Plan(
        selections: [
          snapshot.KeyPage(
            register.FactCustom,
            receipt_prefix,
            after,
            limit + 1,
          ),
        ],
        references: [],
        recent_entries: 0,
      ),
      5000,
    )
    |> result.map_error(string.inspect),
  )
  use rows <- result.try(
    list.try_map(cut.cells, fn(cell) {
      use request <- result.try(field(cell.register.value.payload, "request"))
      use target <- result.try(text(request, "target_strand"))
      Ok(#(cell.key, target, cell.register.value.payload))
    }),
  )
  let scanned = rows |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let window = list.take(scanned, limit)
  let page = list.filter(window, fn(row) { row.1 == strand })

  // The received state determines which branch is valid for this peer operation.
  let next = case list.last(window), list.length(scanned) > limit {
    Ok(row), True -> json.String(row.0)
    _, _ -> json.Null
  }

  message_inspection.bounded(
    json.Object([
      #(
        "items",
        json.Array(
          list.map(page, fn(row) {
            json.Object([#("cursor", json.String(row.0)), #("receipt", row.2)])
          }),
        ),
      ),
      #("next", next),
    ]),
  )
}
