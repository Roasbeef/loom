//// The bounded version-two daemon control envelope from protocol-change/015.
////
//// Decoding proves only wire shape and scalar limits. Credential authority,
//// canonical workspace policy, epoch fencing, and lifecycle admission belong
//// to the server and its serialized manager. Conversation frames use a separate
//// codec; a control connection cannot retarget itself into a session stream.
////
//// ## Flow
////
//// `decode` → `decode_fields` → `event`
////
//// 1. `decode` bounds the text, parses it, checks the envelope's version and
////    correlation id, and hands the command name and body to `decode_fields`,
////    which turns every failure into one `Fault` addressed to the request.
//// 2. `decode_fields` maps each command name to its typed command through the
////    small field readers below it. `elsewhere_request` reads the optional pair
////    of the sessions.elsewhere command together, because a cursor means nothing
////    without the orchestrator whose page it follows. A creation reads `executor_field` first,
////    because whether the workspace is a path (`text_field`) or a registered
////    name (`created_workspace`), and which scope is the default
////    (`domain_scope`), both depend on it.
//// 3. `decode_claim` is the same envelope for the one command the claim socket
////    accepts, with its own smaller bound.
//// 3b. `decode_insight` reads the same envelope (`read_envelope`) and maps the
////    eight Insights commands of protocol-change/135 to an `InsightCommand`
////    through `insight_fields`. `decode` does not call it: the Insights door
////    does, for the frames `decode` refused, and `command_name` tells it which
////    name a frame carries.
//// 4. `event` encodes a reply or a push and refuses one past the outbound bound.

import client/insight_recipient
import client/peer_mail
import client/project_reactions
import client/project_records
import client/project_relay
import client/project_relay_outbox
import client/project_routines
import client/project_starts
import client/project_team
import client/workspaces
import core/agency_limits.{
  type AgencyLimits, AgencyLimits, BoundedDepth, UnlimitedDepth,
}
import core/attention
import core/ids
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import project/model
import storage/access
import storage/catalogue
import storage/domain
import storage/project_files
import tools/project as project_tools
import web_view/timeline_feed

/// The only control envelope version accepted by this module.
pub const version = 2

/// A complete control frame or fragmented message may contain at most 64 KiB.
pub const max_bytes = 65_536

/// The most records a `sessions.span` request may name between its first and last
/// sequence. It is the scan bound of `client/span_read`.
pub const max_span_records = 5000

/// The most sessions one `sessions.activity` request may name. Each answer
/// is bounded to 2,400 encoded bytes, so this many fit the 60,000-byte reply
/// budget without a page cursor.
pub const activity_limit = 24

/// Decoded requests carry no client-supplied principal or database path.
/// Whether a home link's exchange sets a browser login (protocol-change/065).
pub type Remembering {
  /// The exchange sets the login, so the next visit needs no `loom ui`.
  Remember

  /// The exchange opens the page and sets nothing: `loom ui --no-remember`.
  Forget
}

/// One key of a project's settings as a client asks to change it. The words
/// are checked by `project_overrides.parse`, so the wire's rule and the file's
/// are the same.
pub type SettingChange {
  SettingChange(
    /// The key's word, such as `check` or `max_workers`.
    key: String,
    /// The new value's words, or none to give the key back to the file.
    values: Option(List(String)),
  )
}

pub type Command {
  /// Reads both directions of one resident strand's operator peer grants.
  InspectPeers(
    source_session: String,
    source_strand: String,
    after: Option(String),
    epoch: String,
  )

  /// Grants exact directional peer delivery without granting join or custody.
  LinkPeers(
    source_session: String,
    source_strand: String,
    target_session: String,
    target_strand: String,
    wake: peer_mail.Wake,
    epoch: String,
  )

  /// Sends on behalf of an exact source strand after owner authorization.
  SendPeer(
    /// Resident session on whose behalf the owner sends.
    source_session: String,
    /// Source strand whose outgoing link authorizes delivery.
    source_strand: String,
    /// Resident recipient session.
    target_session: String,
    /// Exact recipient strand named by the grant.
    target_strand: String,
    /// Stable identity reused only for the same target and body.
    message_id: String,
    /// Message data, never source code or caller-supplied authority.
    text: String,
    /// Current daemon epoch, checked before resolving either session.
    epoch: String,
  )

  /// Revokes one directional peer delivery permission.
  UnlinkPeers(
    source_session: String,
    source_strand: String,
    target_session: String,
    target_strand: String,
    epoch: String,
  )

  /// Changes only display metadata under owner authority in this daemon epoch.
  RenameSession(session_id: String, name: String, epoch: String)

  /// Prospectively isolates a stopped session after explicit transcript consent.
  IsolateSession(session_id: String, epoch: String)

  /// Creates a stable member identity with one initial session membership.
  /// The member receives either a claim or the credential digest it sent
  /// (protocol-change/053); no reply carries a bearer.
  Invite(
    session_id: String,
    principal_id: String,
    name: String,
    role: access.Role,
    enrollment: Enrollment,
    epoch: String,
  )

  /// Changes one member's session role.
  SetRole(
    session_id: String,
    principal_id: String,
    role: access.Role,
    epoch: String,
  )

  /// Removes one membership without affecting other sessions.
  RevokeMembership(session_id: String, principal_id: String, epoch: String)

  /// Voids the open claim and revokes every credential of a member identified
  /// by its recovery ID, then issues a new claim or binds the sent digest.
  RotateCredential(principal_id: String, enrollment: Enrollment, epoch: String)

  /// Revokes all credentials of a member and voids its open claim, without
  /// deleting its identity.
  RevokeCredentials(principal_id: String, epoch: String)

  /// Lists principals after one principal ID, each with the state of its
  /// credential (protocol-change/053). Owner-only. An empty cursor starts the
  /// listing.
  ListPrincipals(after: String)

  /// Lists one principal's session memberships after one session ID.
  /// Owner-only. An empty cursor starts the listing.
  PrincipalMemberships(principal_id: String, after: String)

  /// Lists a principal's browser logins, its sign-ins, after one fingerprint
  /// (protocol-change/065, PR 8). A member omits the principal and reads its
  /// own; the owner may name any principal. An empty cursor starts the listing.
  CredentialSignins(principal_id: Option(String), after: String)

  /// Revokes one browser login, named by its fingerprint. A member omits the
  /// principal and revokes its own; the owner may name any principal. Every page
  /// the login minted ends at its next frame.
  RevokeLogin(principal_id: Option(String), fingerprint: String, epoch: String)

  /// Changes one principal's display name (protocol-change/065, PR 10). A member
  /// omits the principal and renames itself; the owner may name any member and
  /// itself. `name` is unjudged here: the catalogue trims it and applies the rule
  /// a claim's chosen name is held to, and a refused name is `invalid_name`.
  RenamePrincipal(principal_id: Option(String), name: String, epoch: String)

  /// Lists one session's members after one principal ID, each with its display
  /// name and role in that session (protocol-change/065). Owner-only. An empty
  /// cursor starts the listing.
  SessionMembers(session_id: String, after: String)

  /// Reads daemon readiness and aggregate capacity counts.
  Status

  /// Mints a single-use ticket that lets this principal's browser open the
  /// web view of one session (protocol-change/051), or, when `session_id` is
  /// `None`, the principal's home page (protocol-change/065). Served only
  /// when the daemon was started with `--ui`. `page` is the page's ceiling,
  /// from the optional `page` field: `observer` when absent, `operator` only
  /// when the launcher was asked for an operator's page. It caps the
  /// membership role and never grants one. `remember` is meaningful only for
  /// the home: it says whether the exchange sets a browser login
  /// (protocol-change/065), and absent is `Remember`.
  UiLink(
    session_id: Option(String),
    page: access.Role,
    remember: Option(Remembering),
  )

  /// Mints a link that signs another device in to this principal's home:
  /// `ui.link` with `"device": true` (protocol-change/052, the addendum). It
  /// is the home's ticket, always `Remember`, living the device link's ten
  /// minutes rather than sixty seconds, so `loom ui --device` can print it as
  /// a code a phone scans. `page` is the page's ceiling, as for `UiLink`. A
  /// device link names no session and cannot decline the login, since
  /// setting one is what it is for.
  DeviceLink(page: access.Role)

  /// Lists authorized metadata after one canonical identity.
  ListSessions(after: String, revision: Option(Int))

  /// Creates a project for a workspace, with its router session
  /// (protocol-change/106). Owner-only.
  CreateProject(
    /// The workspace the project is for.
    workspace: String,
    /// The name the project is made with.
    name: String,
    /// The model profile the project is made on, or `None` for the `[roles]`
    /// default (protocol-change/138, the addendum on a project's profile).
    profile: Option(String),
  )

  /// Lists the projects in one state with their counts by stage. Owner-only.
  ListProjects(state: catalogue.ProjectState)

  /// Reads a project's record: its details, its state and its member sessions
  /// (protocol-change/138). Owner-only.
  GetProject(project: String)

  /// Changes a project's details at the revision the writer read. A field left
  /// out is unchanged. Owner-only.
  UpdateProject(
    project: String,
    revision: Int,
    name: Option(String),
    description: Option(String),
    instructions: Option(String),
    routing_note: Option(String),
  )

  /// Stops a project's actor and router and marks it archived. Owner-only.
  ArchiveProject(project: String)

  /// Marks an archived project active and starts it again. Owner-only.
  RestoreProject(project: String)

  /// Puts an ordinary session in a project. Owner-only.
  AddProjectSession(project: String, session: String)

  /// Takes a member session out of a project. Owner-only.
  RemoveProjectSession(project: String, session: String)

  /// One page of a project's board, needs-a-person first. Owner-only.
  ProjectBoard(project: String, page: Int)

  /// The newest entries of a project's conversation before a ledger line, or the
  /// newest of all. Owner-only.
  ProjectConversation(project: String, before: Option(Int))

  /// Adds the owner's text to a project as an explicit trigger, keyed by a
  /// request id so a repeat changes nothing. Owner-only.
  PostToProject(project: String, request: String, text: String)

  /// Adds or takes back the owner's emoji on a message of a project
  /// (protocol-change/152). Owner-only.
  ReactInProject(
    project: String,
    target: String,
    emoji: String,
    change: project_reactions.Change,
  )

  /// Brings a message from outside into a project under the name of whoever wrote
  /// it (protocol-change/156). The owner's, and the one member's that the relay's
  /// table names.
  RelayToProject(project: String, delivery: project_relay.Delivery)

  /// Read what a relay has to post after the last item it stored
  /// (protocol-change/157).
  ReadRelayOutbox(
    project: String,
    source: String,
    after: project_relay_outbox.Id,
  )

  /// Read the record of every tool call after the last one stored, and confirm
  /// that one (protocol-change/164). Allowed to the one principal that the daemon's
  /// configuration names.
  ReadToolCalls(feed: String, after: Int)

  /// What became of a thread or a hand-off the project started
  /// (protocol-change/160).
  ReportRelayOutcome(project: String, report: project_relay.Report)

  /// Brings a team that the owner signed for in a relay's room
  /// (protocol-change/166). The owner's, and the one member's that the relay's table
  /// names. Repeating it says how far the team is.
  BringTeam(project: String, asking: project_team.Asking)

  /// Ends a team for good, whether or not it was ever brought. The same two may.
  EndTeam(project: String, source: String, team: String)

  /// The teams of a project. Owner-only.
  ProjectTeams(project: String)

  /// A person's stop of one ticket, which withdraws its mandate. Owner-only.
  StopTicket(project: String, ticket: String)

  /// One ticket with its Mandate, assignments, inputs, session id and
  /// question. Owner-only.
  ProjectTicket(project: String, ticket: String)

  /// A person's answer to the ticket's open question, echoing the question's
  /// sequence number so an answer to a question that has since changed is
  /// refused. Owner-only.
  AnswerQuestion(project: String, ticket: String, seq: Int, text: String)

  /// A person's close of a ticket whose work they accepted. The ticket ends as
  /// `closed` and its mandate stands, so a later message can resume it, unlike
  /// a stop. Owner-only.
  CloseTicket(project: String, ticket: String)

  /// A person's request for a new assignment on a stalled ticket. Owner-only.
  RetryTicket(project: String, ticket: String)

  /// A person's request that the check run again on the commit it already
  /// judged, because it failed there or gave no result. Owner-only.
  RecheckTicket(project: String, ticket: String)

  /// A read of the project's settings: the value in force for each key and
  /// where it came from. Owner-only.
  ProjectSettings(project: String)

  /// A change of the project's own settings, naming the revision the caller
  /// read. Turning `publish` on names, in `publish_to`, the URL the settings
  /// reply showed. Owner-only.
  SetProjectSettings(
    project: String,
    revision: Int,
    changes: List(SettingChange),
    publish_to: Option(String),
  )

  /// A proposal of `setup` and `check` read from the project's repository.
  /// Nothing is applied. Owner-only.
  ProposeProject(project: String)

  /// A person's request that a stored trigger be evaluated afresh. Owner-only.
  RequeueTrigger(project: String, trigger: String)

  /// A person's mode for one configured rule: `off`, `observe`, `auto` or `limited`.
  /// `auto` is refused until a rule has a passing verdict. Owner-only.
  SetProjectMode(project: String, rule: String, mode: String)

  /// A person's label of one recorded trigger: `accept` when the project
  /// should have taken it on as work and `reject` when it should not. Counts
  /// toward the verdict of the rule the trigger matched. Owner-only.
  LabelTrigger(project: String, trigger: String, label: String)

  /// The recorded triggers of one rule that want a label, newest first, with
  /// the labelled count against what a verdict needs. Owner-only.
  ProjectLabels(project: String, rule: String)

  /// Runs a verdict for one rule on a lane, `replay` or `live`, and records
  /// it. Owner-only.
  RunProjectVerdict(
    project: String,
    rule: String,
    lane: Option(String),
    router: Option(String),
  )

  /// A person's publish of a ticket's current commit past a failing or missing
  /// check, recorded with the principal. Owner-only, and refused while the
  /// project keeps `publish` off.
  PublishTicket(project: String, ticket: String)

  /// Puts a ticket's current commit on a branch of the owner's own repository.
  /// Owner-only, and it works whatever `publish` says, because nothing leaves
  /// the machine (protocol-change/143).
  LandTicket(project: String, ticket: String)

  /// The owner's ruling on a reply the router wrote to somebody outside the
  /// project, which nothing sends until they say so. `key` is the one the
  /// board's `held` gives. Owner-only (protocol-change/142).
  SettleReply(project: String, key: String, ruling: project_records.ReplyRuling)

  /// The owner drops one of the router's notes.
  DropNote(project: String, note: String)

  /// The reminders that wait for the project's router (protocol-change/159).
  /// Owner-only, as the two below are.
  ProjectReminders(project: String, after: Option(String))

  /// The owner sets a reminder, bounded as one the router sets for itself.
  SetReminder(
    project: String,
    text: String,
    in_minutes: Int,
    every_hours: Option(Int),
  )

  /// The owner takes a reminder back, whoever set it.
  DropReminder(project: String, reminder: String)

  /// The project's code routines, without their programs (protocol-change/161).
  /// Owner-only, as the four below are.
  ProjectRoutines(project: String)

  /// One routine with its program, which the owner reads before approving it.
  ProjectRoutine(project: String, routine: String)

  /// The owner makes a routine, which approves it. The project's own rules judge
  /// the draft, as they do one from the router.
  CreateRoutine(project: String, draft: project_routines.Draft)

  /// The owner approves or declines a routine that waits, or starts one that has
  /// stopped.
  SettleRoutine(
    project: String,
    routine: String,
    ruling: project_records.ProposalRuling,
  )

  /// The owner removes a routine, whoever asked for it.
  DropRoutine(project: String, routine: String)

  /// The tools of MCP servers that the project's router may look things up with
  /// (protocol-change/165), or one of them with what its server says about it.
  /// Owner-only, as the one below is.
  ProjectLookups(project: String, tool: Option(String))

  /// The owner accepts another form of such a tool, by the digest of the one they
  /// read.
  AcceptLookup(project: String, tool: String, digest: String)

  /// The owner approves or declines a setting the router proposed.
  SettleProposal(
    project: String,
    proposal: String,
    ruling: project_records.ProposalRuling,
  )

  /// A page of the project's shared files, after a name or from the beginning
  /// (protocol-change/151). Owner-only, as every command on them is. Contents
  /// travel over HTTP and never in a frame.
  ProjectFiles(project: String, after: String)

  /// What one shared file's name stands for and stood for.
  ProjectFileVersions(project: String, name: String)

  /// Pins a shared file or takes its pin away.
  PinProjectFile(project: String, name: String, pin: project_files.Pin)

  /// Takes a shared file off the list. Its contents are kept as an old version.
  RemoveProjectFile(project: String, name: String)

  /// Makes a name stand for an old version's contents again.
  RestoreProjectFile(project: String, version: Int)

  /// Forgets every old version of the project's shared files now.
  ClearProjectFileHistory(project: String)

  /// Asks the named resident sessions what they are doing
  /// (`protocol-change/050`). Owner-only; saved sessions are never opened.
  SessionActivity(
    /// Between one and `activity_limit` distinct canonical identities, in
    /// the order the reply keeps.
    sessions: List(String),
    /// Current daemon epoch, checked before any session is resolved.
    epoch: String,
  )

  /// Asks the named resident sessions what they need from a person: their open
  /// owner-routed asks, open finds and stuck strands (`protocol-change/120`).
  /// The owner is answered for every identity and a member for the identities
  /// it holds; saved sessions are never opened.
  SessionAttention(
    /// Between one and `activity_limit` distinct canonical identities, in the
    /// order the reply keeps.
    sessions: List(String),
    /// Current daemon epoch, checked before any session is resolved.
    epoch: String,
  )

  /// Reads the catalogue's attention summaries for the named sessions, saved or
  /// resident (`protocol-change/128`, over `protocol-change/122`). The owner is
  /// answered for every identity and a member for the identities it holds. It
  /// reads the summary table only and never opens a session.
  SavedAttention(
    /// Between one and `activity_limit` distinct canonical identities, in the
    /// order the reply keeps.
    sessions: List(String),
    /// Current daemon epoch, checked before any session is resolved.
    epoch: String,
  )

  /// Reads one ask or find in full with its revision (`protocol-change/120`).
  /// The owner, or a member that holds the session at any role.
  ReadAttention(session: String, id: String, epoch: String)

  /// Answers an open ask, expecting the record to be at `revision`
  /// (`protocol-change/128`, over `protocol-change/120`). The owner, or a member
  /// that holds the session as an Operator. `answer` is the object of
  /// `protocol-change/119`, "The answer", whose shape the daemon checks against
  /// the stored ask and not here.
  AnswerAsk(
    session: String,
    ask: String,
    revision: Int,
    answer: JsonValue,
    epoch: String,
  )

  /// Reads a session's pending approvals as evidence (`protocol-change/120`,
  /// the addendum "Approval evidence"). The owner, or a member that holds the
  /// session at any role. It reads and never decides.
  ReadApprovals(session: String, epoch: String)

  /// Reads a running session's recent work as a bounded brief
  /// (`protocol-change/125`): the latest assistant text, a few tool steps, the
  /// strands, the goal's spend, the peer messages recorded after `since` and the
  /// last shell command. The owner, or a member that holds the session at any
  /// role, as `ReadAttention` is. It reads and never writes.
  SessionBrief(
    session: String,
    /// Unix milliseconds; peer messages recorded after it are listed. Zero when
    /// the request names none.
    since: Int,
    epoch: String,
  )

  /// Reads one page of a running session's timeline cards: the newest `limit`
  /// cards older than the span `before` begins at, or the newest when it is
  /// none, the cursor for the older ones and the span still open
  /// (`protocol-change/134`). The owner, or a member that holds the session at
  /// any role, as `SessionBrief` is. It reads and never writes.
  SessionTimeline(
    session: String,
    before: Option(Int),
    limit: Int,
    epoch: String,
  )

  /// Reads the lines of one timeline span of a running session: the records from
  /// `from_seq` to `to_seq`, scanned down from the span's last record `last`
  /// (`protocol-change/134`). The owner, or a member that holds the session at
  /// any role, as `SessionTimeline` is. It reads and never writes.
  SessionSpan(
    session: String,
    last: String,
    from_seq: Int,
    to_seq: Int,
    epoch: String,
  )

  /// Reads the session's worktree as a review: the files its workspace
  /// changed, each file's hunks and a diff stat, bounded (`protocol-change/123`).
  /// The owner, or a member that holds the session as an Operator.
  ReviewSession(session: String, epoch: String)

  /// Closes an open find as dismissed, fixed or filed, expecting the record to
  /// be at `revision` (`protocol-change/120`). The owner, or a member that holds
  /// the session as an Operator.
  CloseFind(
    session: String,
    find: String,
    revision: Int,
    outcome: attention.Closure,
    epoch: String,
  )

  /// Dismisses a stuck strand's failure, so the feed stops listing the strand
  /// until it fails again (`protocol-change/131`). `operation` is the failed run
  /// the caller read. The owner, or a member that holds the session as an
  /// Operator.
  DismissStuck(
    session: String,
    strand: String,
    operation: String,
    epoch: String,
  )

  /// Lists the owner's archived metadata without admitting execution.
  ListArchivedSessions(after: String, revision: Option(Int))

  /// Preserves a stopped session outside ordinary listings.
  ArchiveSession(session_id: String, epoch: String)

  /// Makes a stopped archived session eligible for explicit admission again.
  RestoreSession(session_id: String, epoch: String)

  /// Reads one authorized registration without opening its conversation.
  GetSession(session_id: String)

  /// Reads the owner's durable workspace selection.
  WorkspaceDefault(workspace: String)

  /// Changes the owner's workspace selection without starting work.
  SetDefault(workspace: String, session_id: String)

  /// Reserves durable identity and explicitly initializes the new session.
  CreateSession(
    request_key: String,
    workspace: String,
    name: String,
    configuration: String,
    /// The model profile to create the session under, or `None` for the
    /// configuration's default roles (protocol-change/076).
    profile: Option(String),
    /// The `[models.<key>]` entry to pin the session's `main` role to, or
    /// `None` for the chain the profile or configuration gives
    /// (protocol-change/080).
    model: Option(String),
    /// The executor `workspace` is registered on, or `None` when `workspace`
    /// is a path on this host. When it is present `workspace` is a registered
    /// workspace name and the scope is session-only (protocol-change/078).
    executor: Option(String),
    /// The pool of executors `workspace` is registered on, or `None`. It is
    /// exclusive with `executor`: the daemon picks the executor when the
    /// session first opens. When it is present `workspace` is a registered
    /// workspace name and the scope is session-only (protocol-change/078).
    pool: Option(String),
    domain_scope: domain.Scope,
    /// Optional per-session subagent limits (protocol-change/113).
    agency: AgencyLimits,
    /// The commit-ish a worktree of `workspace` branches from, or `None` for a
    /// session that works in the folder itself. Present only beside a path on
    /// this host (protocol-change/133).
    worktree: Option(String),
    /// The project the session joins before it first opens, or `None`
    /// (protocol-change/138).
    project: Option(String),
  )

  /// Explicitly requests execution in the named daemon epoch.
  OpenSession(session_id: String, epoch: String)

  /// Requests ordered cleanup without deleting the conversation.
  StopSession(session_id: String, epoch: String)

  /// Hands a stopped session to another orchestrator, named as the owner's
  /// `[orchestrators.<name>]` table names it (protocol-change/078, phase 5).
  /// Owner-only. The reply names the move and says it is in flight; the move
  /// itself runs on, and outlasts, the connection.
  MoveSession(session_id: String, to: String, epoch: String)

  /// `sessions.move` with `abandon: true`: gives up the session's move in
  /// flight, on a directory member (protocol-change/083). Owner-only. The
  /// abandon is a compare-and-set that fails if the receiver already took the
  /// session, in which case the move is retired instead.
  AbandonMove(session_id: String, epoch: String)

  /// Removes a stopped registration and its conversation database.
  DeleteSession(session_id: String, epoch: String)

  /// Observes only the named operation, never a replacement incarnation.
  GetOperation(session_id: String, operation: String, epoch: String)

  /// Requests owner-authorized daemon drain.
  Shutdown(epoch: String)

  /// Reports this daemon's view of the session directory's Khepri cluster
  /// (protocol-change/083). Owner-only.
  DirectoryStatus

  /// Reports which of the nodes this daemon is configured with answer its own
  /// connection attempts, and the executors and pools a session may be placed
  /// on (protocol-change/085). Owner-only. The optional `node` is a key of the
  /// daemon's `[executors]` or `[orchestrators]` tables, which narrows the
  /// reply to the nodes it names; it is looked up in the configuration and is
  /// never itself connected to.
  DeploymentStatus(node: Option(String))

  /// Lists the sessions the daemon's other orchestrators hold, a page of each
  /// (protocol-change/085). Owner-only. With neither member, every configured
  /// orchestrator is asked for its first page. `orchestrator` is a key of the
  /// daemon's `[orchestrators]` table, looked up in the configuration before
  /// anything is dialled, and `after` is the identity of the last row of that
  /// group's previous page.
  SessionsElsewhere(orchestrator: Option(String), after: Option(String))

  /// Offers lines to the daemon's membership ledger, in order, through the
  /// acceptance procedure a peer's line goes through (protocol-change/086).
  /// Owner-only. A daemon with no ledger answers `not_found`.
  LedgerAppend(lines: List(String))

  /// Reads the ledger's lines after a sequence number, the control-protocol twin
  /// of a peer's `Pull`. Owner-only.
  LedgerEntries(after: Int, limit: Int)

  /// Reports the ledger's head, this node's standing, its members' reported
  /// heads and the last refusal. Owner-only.
  LedgerStatus

  /// Asks each orchestrator the daemon is linked to, and the daemon itself,
  /// what its catalogue holds, for the operator's check before a `revoke`
  /// (protocol-change/086, phase 2). Owner-only.
  LedgerHoldings

  /// Makes the daemon reread the configuration file it started from and bring
  /// the links of its untrusted executors to match it (protocol-change/116).
  /// The body is empty. Owner-only; a daemon started with no file answers
  /// `not_found`.
  ReloadExecutors
}

/// What an invitation or rotation gives the member, as the request chose it.
pub type Enrollment {
  /// A single-use claim token living `ttl_ms` milliseconds, between
  /// `min_claim_ttl_ms` and `max_claim_ttl_ms`. The default when the request
  /// names neither field.
  IssueClaim(ttl_ms: Int)

  /// The digest of a credential the invitee drew itself (`credential_digest`);
  /// no claim is created and the reply carries no secret.
  EnrollDigest(credential: access.Digest)
}

/// A claim lives this long when the request does not set `claim_ttl_ms`.
pub const default_claim_ttl_ms = 86_400_000

/// The shortest `claim_ttl_ms` a request may set: five minutes.
pub const min_claim_ttl_ms = 300_000

/// The longest `claim_ttl_ms` a request may set: seven days.
pub const max_claim_ttl_ms = 604_800_000

/// The largest message the `/v2/claim` socket accepts. Its one command carries
/// a 64-character digest and an optional display name of at most 256 bytes,
/// so this leaves room for the envelope and the name's escapes and no more.
pub const max_claim_bytes = 1024

/// The one command `/v2/claim` accepts, decoded apart from the control
/// commands so that `credentials.claim` never reaches `/v2/control` and no
/// control command reaches `/v2/claim`.
pub type ClaimRequest {
  ClaimRequest(
    /// The client's correlation for the one reply.
    id: Int,
    /// The digest of the credential the invitee drew and stored.
    credential: access.Digest,
    /// The display name the invitee chose, unjudged: the catalogue trims and
    /// checks it in the transaction that binds, and `None` keeps the
    /// inviter's.
    name: Option(String),
  )
}

/// A positive request ID is local to one authenticated control connection.
pub type Request {
  Request(
    /// The reply correlation chosen by the client.
    id: Int,
    /// The decoded operation, before authorization or admission.
    command: Command,
  )
}

/// A bounded refusal contains no input frame or credential. Protocol 055
/// permits configuration paths in authorized exact-operation startup errors.
pub type Fault {
  Fault(
    /// A valid request ID when one was available before the failure.
    reply_to: Option(Int),
    /// A stable machine-readable refusal category.
    code: String,
    /// A fixed invalid-shape diagnostic, or the authorized operation's startup
    /// reason of at most 2048 UTF-8 bytes (protocol 055).
    message: String,
  )
}

/// Decodes a complete bounded control message without invoking any effect.
///
/// The byte bound precedes parsing. The shared JSON parser also rejects duplicate
/// keys and excessive nesting, so downstream field lookup has one interpretation.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.decode("{\"v\":2,\"id\":1,\"cmd\":\"status\",\"body\":{}}")
///   == Ok(protocol.Request(1, protocol.Status))
/// ```
pub fn decode(text: String) -> Result(Request, Fault) {
  use #(id, fields) <- result.try(read_envelope(text))
  use command <- result.map(
    decode_fields(fields)
    |> result.map_error(fn(reason) { Fault(Some(id), "bad_request", reason) }),
  )
  Request(id, command)
}

/// Checks the bound, the JSON, the version and the correlation id of one
/// control message, and returns the id with the envelope's own members. Both
/// `decode` and `decode_insight` start here, so the two read an envelope the
/// same way.
fn read_envelope(
  text: String,
) -> Result(#(Int, List(#(String, JsonValue))), Fault) {
  use Nil <- result.try(within_limit(text, None))
  use value <- result.try(
    json.parse(text)
    |> result.replace_error(Fault(
      None,
      "malformed",
      "expected a valid JSON control envelope",
    )),
  )
  use fields <- result.try(
    object(value)
    |> result.map_error(fn(reason) { Fault(None, "bad_envelope", reason) }),
  )

  // Extract the request correlation id when present and positive.
  let reply_to = case list.key_find(fields, "id") {
    Ok(json.Int(id)) if id > 0 -> Some(id)
    Ok(_) | Error(Nil) -> None
  }

  // Enforce protocol envelope version 2.
  use Nil <- result.try(case list.key_find(fields, "v") {
    Ok(json.Int(2)) -> Ok(Nil)
    Ok(_) | Error(Nil) ->
      Error(Fault(
        reply_to,
        "unsupported_version",
        "expected protocol version 2",
      ))
  })

  // Ensure request carries a positive integer request id.
  case reply_to {
    Some(id) -> Ok(#(id, fields))
    None -> Error(Fault(None, "bad_envelope", "expected a positive request id"))
  }
}

/// Decodes the payload fields for a specific wire command name.
fn decode_fields(
  fields: List(#(String, JsonValue)),
) -> Result(Command, String) {
  use name <- result.try(text_field(fields, "cmd", 64))
  use body <- result.try(required(fields, "body"))
  use fields <- result.try(object(body))

  // Dispatch payload decoding based on the requested command verb.
  case name {
    "peers.inspect" -> {
      use source <- result.try(text_field(fields, "source_session", 128))
      use _ <- result.try(
        ids.parse_session_id(source)
        |> result.replace_error("invalid source session id"),
      )
      use strand <- result.try(text_field(fields, "source_strand", 512))
      use after <- result.try(optional_after(fields))
      use epoch <- result.try(text_field(fields, "epoch", 256))
      Ok(InspectPeers(source, strand, after, epoch))
    }
    "peers.link" | "peers.unlink" | "peers.send" -> {
      use source <- result.try(text_field(fields, "source_session", 128))
      use _ <- result.try(
        ids.parse_session_id(source)
        |> result.replace_error("invalid source session id"),
      )
      use from <- result.try(text_field(fields, "source_strand", 512))
      use target <- result.try(text_field(fields, "target_session", 128))
      use _ <- result.try(
        ids.parse_session_id(target)
        |> result.replace_error("invalid target session id"),
      )
      use to <- result.try(text_field(fields, "target_strand", 512))
      use epoch <- result.try(text_field(fields, "epoch", 256))

      // Decode the specific peer messaging or link command action.
      case name {
        "peers.unlink" -> Ok(UnlinkPeers(source, from, target, to, epoch))
        "peers.send" -> {
          use id <- result.try(text_field(fields, "message_id", 128))
          use text <- result.try(text_field(fields, "text", 32_768))
          Ok(SendPeer(source, from, target, to, id, text, epoch))
        }
        _ -> {
          use wake <- result.try(text_field(fields, "wake", 32))

          // Validate wake setting options for the link.
          use wake <- result.try(case wake {
            "busy_only" -> Ok(peer_mail.BusyOnly)
            "may_wake" -> Ok(peer_mail.MayWake)
            _ -> Error("wake must be busy_only or may_wake")
          })

          Ok(LinkPeers(source, from, target, to, wake, epoch))
        }
      }
    }
    "sessions.rename" -> {
      use id <- result.try(session_id(fields))
      use name <- result.try(text_field(fields, "name", 256))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RenameSession(id, name, epoch)
    }
    "sessions.archive" -> {
      use id <- result.try(session_id(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      ArchiveSession(id, epoch)
    }
    "sessions.restore" -> {
      use id <- result.try(session_id(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RestoreSession(id, epoch)
    }
    "sessions.isolate" -> {
      use id <- result.try(session_id(fields))
      use transcript <- result.try(text_field(fields, "transcript", 32))

      // Enforce explicit transcript sharing acknowledgement.
      use Nil <- result.try(case transcript {
        "share_existing" -> Ok(Nil)
        _other ->
          Error(
            "explicit share_existing transcript acknowledgement is required",
          )
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      IsolateSession(id, epoch)
    }
    "sessions.invite" -> {
      use session <- result.try(session_id(fields))
      use principal <- result.try(text_field(fields, "principal_id", 128))
      use name <- result.try(text_field(fields, "name", 256))
      use role <- result.try(member_role(fields))
      use enrollment <- result.try(enrollment(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      Invite(session, principal, name, role, enrollment, epoch)
    }
    "sessions.set_role" -> {
      use session <- result.try(session_id(fields))
      use principal <- result.try(text_field(fields, "principal_id", 128))
      use role <- result.try(member_role(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      SetRole(session, principal, role, epoch)
    }
    "sessions.revoke" -> {
      use session <- result.try(session_id(fields))
      use principal <- result.try(text_field(fields, "principal_id", 128))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RevokeMembership(session, principal, epoch)
    }
    "credentials.rotate" -> {
      use principal <- result.try(text_field(fields, "principal_id", 128))
      use enrollment <- result.try(enrollment(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RotateCredential(principal, enrollment, epoch)
    }
    "credentials.revoke" -> {
      use principal <- result.try(text_field(fields, "principal_id", 128))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RevokeCredentials(principal, epoch)
    }
    "principals.list" -> {
      // Decode optional principal listing cursor.
      use after <- result.map(case list.key_find(fields, "after") {
        Error(Nil) -> Ok("")
        Ok(_) -> text_field(fields, "after", 128)
      })

      ListPrincipals(after)
    }
    "principals.memberships" -> {
      use principal <- result.try(text_field(fields, "principal_id", 128))

      // Decode optional principal memberships cursor.
      use after <- result.map(case list.key_find(fields, "after") {
        Error(Nil) -> Ok("")
        Ok(json.String(text)) -> canonical_id(text)
        Ok(_) -> Error("expected a session cursor")
      })

      PrincipalMemberships(principal, after)
    }
    "credentials.signins" -> {
      use target <- result.try(optional_principal(fields))

      // Decode optional credential sign-in cursor.
      use after <- result.map(case list.key_find(fields, "after") {
        Error(Nil) -> Ok("")
        Ok(json.String("")) -> Ok("")
        Ok(_) -> fingerprint_field(fields, "after")
      })

      CredentialSignins(target, after)
    }
    "principals.rename" -> {
      use target <- result.try(optional_principal(fields))
      use name <- result.try(name_field(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RenamePrincipal(target, name, epoch)
    }
    "credentials.revoke_login" -> {
      use target <- result.try(optional_principal(fields))
      use fingerprint <- result.try(fingerprint_field(fields, "fingerprint"))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      RevokeLogin(target, fingerprint, epoch)
    }

    "sessions.members" -> {
      use session <- result.try(session_id(fields))

      // Decode optional session members cursor token.
      use after <- result.map(case list.key_find(fields, "after") {
        Error(Nil) -> Ok("")
        Ok(_) -> text_field(fields, "after", 128)
      })

      SessionMembers(session, after)
    }
    "status" -> Ok(Status)
    "ui.link" -> {
      use id <- result.try(optional_session_id(fields))
      use page <- result.try(page_ceiling(fields))
      use remember <- result.try(remembering(fields))
      use link <- result.try(link_kind(fields))

      // Match combination of link, session ID, and remember preferences.
      case link, id, remember {
        DeviceSignIn, Some(_), _ ->
          Error("a device link opens the home and names no session")
        DeviceSignIn, None, Some(Forget) ->
          Error("a device link always sets a browser login")
        DeviceSignIn, None, _ -> Ok(DeviceLink(page))
        PageLink, Some(_), Some(_) ->
          Error("remember applies to the home link and not to a session's")
        PageLink, _, _ -> Ok(UiLink(id, page, remember))
      }
    }
    "projects.create" -> {
      use workspace <- result.try(text_field(fields, "workspace", 4096))
      use name <- result.try(text_field(fields, "name", 256))
      use profile <- result.map(profile_field(fields))
      CreateProject(workspace:, name:, profile:)
    }
    "projects.list" -> project_state_field(fields) |> result.map(ListProjects)
    "projects.get" ->
      text_field(fields, "project", 64) |> result.map(GetProject)
    "projects.archive" ->
      text_field(fields, "project", 64) |> result.map(ArchiveProject)
    "projects.restore" ->
      text_field(fields, "project", 64) |> result.map(RestoreProject)
    "projects.update" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use revision <- result.try(revision_field(fields))
      use name <- result.try(optional_text_field(
        fields,
        "name",
        catalogue.project_name_limit,
      ))
      use description <- result.try(optional_prose_field(
        fields,
        "description",
        catalogue.project_description_limit,
      ))
      use instructions <- result.try(optional_prose_field(
        fields,
        "instructions",
        catalogue.project_instructions_limit,
      ))
      use routing_note <- result.map(optional_prose_field(
        fields,
        "routing_note",
        catalogue.project_routing_note_limit,
      ))
      UpdateProject(
        project:,
        revision:,
        name:,
        description:,
        instructions:,
        routing_note:,
      )
    }
    "projects.add_session" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use session <- result.map(text_field(fields, "session", 64))
      AddProjectSession(project, session)
    }
    "projects.remove_session" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use session <- result.map(text_field(fields, "session", 64))
      RemoveProjectSession(project, session)
    }
    "projects.board" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use page <- result.map(page_field(fields))
      ProjectBoard(project, page)
    }
    "projects.conversation" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use before <- result.map(before_field(fields))
      ProjectConversation(project, before)
    }
    "projects.post" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use request <- result.try(text_field(fields, "request_id", 64))
      use text <- result.map(text_field(fields, "text", 32_768))
      PostToProject(project, request, text)
    }
    "projects.react" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use target <- result.try(text_field(fields, "target", 192))
      use emoji <- result.try(text_field(fields, "emoji", 64))
      use change <- result.try(text_field(fields, "action", 8))

      // The two words are the whole grammar.
      case change {
        "add" ->
          Ok(ReactInProject(project, target, emoji, project_reactions.Add))
        "remove" ->
          Ok(ReactInProject(project, target, emoji, project_reactions.Remove))
        _other -> Error("action is `add` or `remove`")
      }
    }
    "projects.relay" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use source <- result.try(text_field(fields, "source", 64))
      use request <- result.try(text_field(fields, "request_id", 64))
      use thread <- result.try(text_field(fields, "thread", 64))
      use sender <- result.try(text_field(fields, "sender", 64))
      use addressing <- result.try(addressed_field(fields))
      use text <- result.try(text_field(fields, "text", 32_768))
      use post <- result.try(nullable_text_field(fields, "post", 64))
      use proof <- result.map(nullable_text_field(fields, "proof", 49_152))
      RelayToProject(
        project,
        project_relay.Delivery(
          source:,
          request:,
          thread:,
          sender:,
          addressing:,
          text:,
          post:,
          proof:,
        ),
      )
    }
    "projects.relay_outbox" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use source <- result.try(text_field(fields, "source", 64))
      use after <- result.map(after_field(fields))
      ReadRelayOutbox(project, source, after)
    }
    "tools.calls" -> {
      use feed <- result.try(feed_field(fields))
      use after <- result.map(stored_field(fields))
      ReadToolCalls(feed, after)
    }
    "projects.relay_outcome" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use source <- result.try(text_field(fields, "source", 64))
      use post <- result.try(text_field(fields, "post", 64))
      use word <- result.try(text_field(fields, "outcome", 16))
      use reason <- result.try(nullable_text_field(fields, "reason", 16))
      use by <- result.try(nullable_text_field(fields, "by", 64))

      // A room's free text has no way in here, because the words are closed.
      use outcome <- result.map(
        project_starts.outcome_of(word, reason)
        |> result.map_error(fn(_) {
          "outcome is `posted`, `accepted`, `done`, `closed` or `declined`, or "
          <> "`refused` with a reason of `limit`, `waiting`, `paused`, "
          <> "`unknown_name` or `not_allowed`"
        }),
      )
      ReportRelayOutcome(
        project,
        project_relay.Report(source:, post:, outcome:, by:),
      )
    }
    "projects.bring_team" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use source <- result.try(text_field(fields, "source", 64))
      use team <- result.try(text_field(fields, "team", 64))
      use proposer <- result.try(text_field(fields, "proposer", 64))
      use until <- result.try(whole_field(fields, "until_ms"))
      use until_ms <- result.try(option.to_result(
        until,
        "until_ms is when the team is to end, in Unix milliseconds",
      ))
      use members <- result.try(wanted_field(fields))
      use proof <- result.map(text_field(fields, "proof", 49_152))
      BringTeam(
        project,
        project_team.Asking(
          source:,
          team:,
          proposer:,
          until_ms:,
          members:,
          proof:,
        ),
      )
    }
    "projects.end_team" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use source <- result.try(text_field(fields, "source", 64))
      use team <- result.map(text_field(fields, "team", 64))
      EndTeam(project, source, team)
    }
    "projects.teams" -> {
      use project <- result.map(text_field(fields, "project", 64))
      ProjectTeams(project)
    }
    "projects.stop" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      StopTicket(project, ticket)
    }
    "projects.ticket" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      ProjectTicket(project, ticket)
    }
    "projects.answer" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.try(text_field(fields, "ticket", 128))
      use seq <- result.try(question_seq_field(fields))
      use text <- result.map(text_field(fields, "text", 32_768))
      AnswerQuestion(project, ticket, seq, text)
    }
    "projects.close" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      CloseTicket(project, ticket)
    }
    "projects.retry" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      RetryTicket(project, ticket)
    }
    "projects.recheck" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      RecheckTicket(project, ticket)
    }
    "projects.publish" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      PublishTicket(project, ticket)
    }
    "projects.land" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use ticket <- result.map(text_field(fields, "ticket", 128))
      LandTicket(project, ticket)
    }
    "projects.settle_reply" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use key <- result.try(text_field(fields, "key", 256))
      use word <- result.try(text_field(fields, "ruling", 16))

      // The two words are the whole vocabulary. Any other is refused, because a
      // guess here would post text to people outside the project.
      use ruling <- result.map(case word {
        "send" -> Ok(project_records.SendReply)
        "discard" -> Ok(project_records.DiscardReply)
        _ -> Error("ruling must be `send` or `discard`")
      })

      SettleReply(project, key, ruling)
    }
    "projects.drop_note" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use note <- result.map(text_field(fields, "note", 64))
      DropNote(project, note)
    }
    "projects.reminders" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use after <- result.map(optional_text_field(fields, "after", 64))
      ProjectReminders(project, after)
    }
    "projects.set_reminder" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use text <- result.try(text_field(fields, "text", 2000))
      use wait <- result.try(whole_field(fields, "in_minutes"))
      use in_minutes <- result.try(option.to_result(
        wait,
        "in_minutes is missing",
      ))
      use every_hours <- result.try(whole_field(fields, "every_hours"))

      // The router's own tool refuses the same length, so neither writes a
      // reminder the other could not.
      use <- bool.guard(
        when: string.length(text) > project_tools.max_kept_chars,
        return: Error("a reminder holds at most 500 characters"),
      )
      Ok(SetReminder(project, text, in_minutes, every_hours))
    }
    "projects.drop_reminder" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use reminder <- result.map(text_field(fields, "reminder", 64))
      DropReminder(project, reminder)
    }
    "projects.lookups" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use tool <- result.map(optional_text_field(fields, "tool", 64))
      ProjectLookups(project, tool)
    }
    "projects.accept_lookup" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use tool <- result.try(text_field(fields, "tool", 64))
      use digest <- result.map(text_field(fields, "digest", 128))
      AcceptLookup(project, tool, digest)
    }
    "projects.routines" -> {
      use project <- result.map(text_field(fields, "project", 64))
      ProjectRoutines(project)
    }
    "projects.routine" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use routine <- result.map(text_field(fields, "routine", 64))
      ProjectRoutine(project, routine)
    }
    "projects.create_routine" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use draft <- result.map(routine_draft(fields))
      CreateRoutine(project, draft)
    }
    "projects.settle_routine" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use routine <- result.try(text_field(fields, "routine", 64))
      use word <- result.try(text_field(fields, "ruling", 16))

      // Any other word is refused, because a guess would run a program.
      use ruling <- result.map(case word {
        "approve" -> Ok(project_records.Approve)
        "decline" -> Ok(project_records.Decline)
        _ -> Error("ruling must be `approve` or `decline`")
      })

      SettleRoutine(project, routine, ruling)
    }
    "projects.drop_routine" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use routine <- result.map(text_field(fields, "routine", 64))
      DropRoutine(project, routine)
    }
    "projects.settle_proposal" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use proposal <- result.try(text_field(fields, "proposal", 64))
      use word <- result.try(text_field(fields, "ruling", 16))

      // Any other word is refused, because a guess would change how work is
      // checked.
      use ruling <- result.map(case word {
        "approve" -> Ok(project_records.Approve)
        "decline" -> Ok(project_records.Decline)
        _ -> Error("ruling must be `approve` or `decline`")
      })

      SettleProposal(project, proposal, ruling)
    }
    "projects.files" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use after <- result.map(optional_text_field(
        fields,
        "after",
        project_files.name_limit,
      ))
      ProjectFiles(project, option.unwrap(after, ""))
    }
    "projects.file_versions" -> {
      use #(project, name) <- result.map(project_file(fields))
      ProjectFileVersions(project, name)
    }
    "projects.pin_file" -> {
      use #(project, name) <- result.try(project_file(fields))
      use pinned <- result.try(required(fields, "pinned"))

      // The pin is a yes or a no, and anything else would be guessed at.
      case pinned {
        json.Bool(True) ->
          Ok(PinProjectFile(project, name, project_files.Pinned))
        json.Bool(False) ->
          Ok(PinProjectFile(project, name, project_files.Unpinned))
        _ -> Error("pinned must be true or false")
      }
    }
    "projects.remove_file" -> {
      use #(project, name) <- result.map(project_file(fields))
      RemoveProjectFile(project, name)
    }
    "projects.restore_file" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use value <- result.try(required(fields, "version"))

      // Versions are numbered from one.
      case value {
        json.Int(version) if version > 0 ->
          Ok(RestoreProjectFile(project, version))
        _ -> Error("expected a positive version")
      }
    }
    "projects.clear_file_history" ->
      text_field(fields, "project", 64) |> result.map(ClearProjectFileHistory)
    "projects.settings" ->
      text_field(fields, "project", 64) |> result.map(ProjectSettings)
    "projects.propose" ->
      text_field(fields, "project", 64) |> result.map(ProposeProject)
    "projects.set_settings" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use revision <- result.try(revision_field(fields))
      use changes <- result.try(setting_changes_field(fields))
      use publish_to <- result.map(optional_text_field(
        fields,
        "publish_to",
        2048,
      ))
      SetProjectSettings(project, revision, changes, publish_to)
    }
    "projects.requeue" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use trigger <- result.map(text_field(fields, "trigger", 128))
      RequeueTrigger(project, trigger)
    }
    "projects.set_mode" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use rule <- result.try(text_field(fields, "rule", 64))
      use mode <- result.map(text_field(fields, "mode", 16))
      SetProjectMode(project, rule, mode)
    }
    "projects.label" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use trigger <- result.try(text_field(fields, "trigger", 128))
      use label <- result.map(text_field(fields, "label", 16))
      LabelTrigger(project, trigger, label)
    }
    "projects.labels" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use rule <- result.map(text_field(fields, "rule", 64))
      ProjectLabels(project, rule)
    }
    "projects.verdict" -> {
      use project <- result.try(text_field(fields, "project", 64))
      use rule <- result.try(text_field(fields, "rule", 64))
      use lane <- result.try(optional_text_field(fields, "lane", 16))
      use router <- result.map(optional_text_field(fields, "router", 16))
      RunProjectVerdict(project, rule, lane, router)
    }
    "sessions.list" -> {
      use after <- result.try(cursor(fields))
      use revision <- result.try(optional_revision(fields))
      Ok(ListSessions(after, revision))
    }
    "sessions.activity" -> {
      use sessions <- result.try(activity_sessions(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      SessionActivity(sessions, epoch)
    }
    "sessions.attention" -> {
      use sessions <- result.try(activity_sessions(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      SessionAttention(sessions, epoch)
    }
    "sessions.saved_attention" -> {
      use sessions <- result.try(activity_sessions(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      SavedAttention(sessions, epoch)
    }
    "attention.answer" -> {
      use session <- result.try(attention_session(fields))
      use ask <- result.try(text_field(fields, "ask", 64))
      use revision <- result.try(attention_revision(fields))
      use answer <- result.try(answer_field(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      AnswerAsk(session, ask, revision, answer, epoch)
    }
    "attention.read" -> {
      use session <- result.try(attention_session(fields))
      use id <- result.try(text_field(fields, "id", 64))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      ReadAttention(session, id, epoch)
    }
    "approval.read" -> {
      use session <- result.try(attention_session(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      ReadApprovals(session, epoch)
    }
    "session.brief" -> {
      use session <- result.try(attention_session(fields))

      // An absent `since` lists the latest, and a negative or mistyped one is refused.
      use since <- result.try(case list.key_find(fields, "since") {
        Error(Nil) -> Ok(0)
        Ok(json.Int(since)) if since >= 0 -> Ok(since)
        Ok(_) -> Error("expected a nonnegative since")
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      SessionBrief(session, since, epoch)
    }
    "sessions.timeline" -> {
      use session <- result.try(attention_session(fields))

      // An absent `before` asks for the newest page, and a negative or mistyped
      // one is refused.
      use before <- result.try(case list.key_find(fields, "before") {
        Error(Nil) -> Ok(None)
        Ok(json.Int(before)) if before >= 0 -> Ok(Some(before))
        Ok(_) -> Error("expected a nonnegative before")
      })

      // An absent `limit` asks for the default page, and one outside the bound
      // is refused rather than clamped, so a caller learns its own mistake.
      use limit <- result.try(case list.key_find(fields, "limit") {
        Error(Nil) -> Ok(timeline_feed.default_limit)
        Ok(json.Int(limit)) if limit >= 1 && limit <= timeline_feed.max_cards ->
          Ok(limit)
        Ok(_) -> Error("expected a limit of one to twenty")
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      SessionTimeline(session, before, limit, epoch)
    }
    "sessions.span" -> {
      use session <- result.try(attention_session(fields))
      use last <- result.try(text_field(fields, "last", 64))
      use last <- result.try(
        ids.parse_entry_id(last)
        |> result.map(ids.entry_id_to_string)
        |> result.replace_error("expected a record id"),
      )

      // The span's first sequence is a nonnegative integer.
      use from_seq <- result.try(case list.key_find(fields, "from_seq") {
        Ok(json.Int(from_seq)) if from_seq >= 0 -> Ok(from_seq)
        Ok(_) | Error(Nil) -> Error("expected a nonnegative from_seq")
      })

      // Its last is no earlier than its first.
      use to_seq <- result.try(case list.key_find(fields, "to_seq") {
        Ok(json.Int(to_seq)) if to_seq >= from_seq -> Ok(to_seq)
        Ok(_) | Error(Nil) -> Error("expected a to_seq no less than from_seq")
      })

      // A span longer than the scan bound is refused, since the read would be cut.
      use Nil <- result.try(case to_seq - from_seq < max_span_records {
        True -> Ok(Nil)
        False -> Error("expected a span of fewer than 5000 records")
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      SessionSpan(session, last, from_seq, to_seq, epoch)
    }
    "sessions.review" -> {
      use session <- result.try(attention_session(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      ReviewSession(session, epoch)
    }
    "attention.close_find" -> {
      use session <- result.try(attention_session(fields))
      use find <- result.try(text_field(fields, "find", 64))
      use revision <- result.try(attention_revision(fields))
      use outcome <- result.try(closure_field(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      CloseFind(session, find, revision, outcome, epoch)
    }
    "attention.dismiss_stuck" -> {
      use session <- result.try(attention_session(fields))
      use strand <- result.try(text_field(fields, "strand", 128))
      use operation <- result.try(text_field(fields, "operation", 64))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      DismissStuck(session, strand, operation, epoch)
    }
    "sessions.archived" -> {
      use after <- result.try(cursor(fields))
      use revision <- result.try(optional_revision(fields))
      Ok(ListArchivedSessions(after, revision))
    }
    "sessions.get" -> result.map(session_id(fields), GetSession)
    "sessions.default" ->
      result.map(text_field(fields, "workspace", 4096), WorkspaceDefault)
    "sessions.set_default" -> {
      use workspace <- result.try(text_field(fields, "workspace", 4096))
      use id <- result.map(session_id(fields))
      SetDefault(workspace, id)
    }
    "sessions.create" -> {
      use key <- result.try(text_field(fields, "request_key", 256))
      use executor <- result.try(executor_field(fields))
      use pool <- result.try(pool_field(fields))

      // Enforce exclusivity between executor and pool.
      use Nil <- result.try(case executor, pool {
        Some(_), Some(_) ->
          Error("executor and pool are exclusive: name at most one")
        _, _ -> Ok(Nil)
      })

      let placed = option.or(executor, pool)
      use workspace <- result.try(created_workspace(fields, placed))
      use name <- result.try(text_field(fields, "name", 256))
      use configuration <- result.try(configuration_field(fields))
      use profile <- result.try(profile_field(fields))
      use model <- result.try(model_field(fields))
      use scope <- result.try(domain_scope(fields, placed))
      use agency <- result.try(agency_field(fields))
      use worktree <- result.try(worktree_field(fields, placed))
      use project <- result.map(optional_text_field(fields, "project", 64))
      CreateSession(
        key,
        workspace,
        name,
        configuration,
        profile,
        model,
        executor,
        pool,
        scope,
        agency,
        worktree,
        project,
      )
    }
    "sessions.open" -> {
      use id <- result.try(session_id(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      OpenSession(id, epoch)
    }
    "sessions.stop" -> {
      use id <- result.try(session_id(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      StopSession(id, epoch)
    }
    "sessions.delete" -> {
      use id <- result.try(session_id(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      DeleteSession(id, epoch)
    }
    "sessions.move" ->
      case list.key_find(fields, "abandon") {
        Ok(json.Bool(True)) -> {
          use id <- result.try(session_id(fields))
          use epoch <- result.map(text_field(fields, "epoch", 256))
          AbandonMove(id, epoch)
        }
        Ok(json.Bool(False)) | Error(Nil) -> move_session(fields)
        Ok(_) -> Error("abandon must be a boolean")
      }
    "operations.get" -> {
      use id <- result.try(session_id(fields))
      use operation <- result.try(text_field(fields, "operation", 512))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      GetOperation(id, operation, epoch)
    }
    "daemon.shutdown" -> result.map(text_field(fields, "epoch", 256), Shutdown)
    "directory.status" -> Ok(DirectoryStatus)
    "deployment.status" -> result.map(node_field(fields), DeploymentStatus)
    "sessions.elsewhere" -> elsewhere_request(fields)
    "ledger.append" -> result.map(ledger_lines(fields), LedgerAppend)
    "ledger.entries" -> ledger_entries(fields)
    "ledger.status" -> Ok(LedgerStatus)
    "ledger.holdings" -> Ok(LedgerHoldings)
    "executors.reload" -> Ok(ReloadExecutors)
    _unknown -> Error("unsupported control command")
  }
}

// The lines of a `ledger.append`: a non-empty array of at most 64 strings, each
// of at most 8 KiB, which is more than the 4 KiB body bound allows once
// encoded. The ledger judges the lines themselves; this reader bounds their
// shape and number.
/// Decodes bounded ledger text lines from command payload fields.
fn ledger_lines(
  fields: List(#(String, JsonValue)),
) -> Result(List(String), String) {
  // Extract lines array from payload.
  case list.key_find(fields, "lines") {
    Ok(json.Array(items)) -> {
      use lines <- result.try(
        list.try_map(items, fn(item) {
          // Decode line text and enforce size bound.
          case item {
            json.String(line) ->
              case bit_array.byte_size(bit_array.from_string(line)) <= 8192 {
                True -> Ok(line)
                False -> Error("a ledger line is longer than 8192 bytes")
              }
            _ -> Error("lines must be an array of strings")
          }
        }),
      )

      // Validate bounds on line array length.
      case list.length(lines) {
        0 -> Error("lines must hold at least one line")
        count if count > 64 -> Error("lines holds more than 64 lines")
        _ -> Ok(lines)
      }
    }
    _ -> Error("lines must be an array of strings")
  }
}

// `after` is a sequence number from 0 up (the sequence number the asker holds),
// and `limit` is any positive integer: the ledger clamps it to a page.
/// Decodes raw ledger entry lines from a JSON payload object.
fn ledger_entries(
  fields: List(#(String, JsonValue)),
) -> Result(Command, String) {
  case list.key_find(fields, "after"), list.key_find(fields, "limit") {
    Ok(json.Int(after)), Ok(json.Int(limit))
      if after >= 0 && after < 100_000 && limit >= 1 && limit <= 100_000
    -> Ok(LedgerEntries(after, limit))
    _, _ ->
      Error("after must be a sequence number and limit a positive integer")
  }
}

/// Decodes a session migration request payload targeting an orchestrator.
fn move_session(fields) {
  use id <- result.try(session_id(fields))
  use to <- result.try(text_field(fields, "to", 64))

  // Validate orchestrator destination name format.
  use Nil <- result.try(case catalogue.is_orchestrator_name(to) {
    True -> Ok(Nil)
    False -> Error("to must be the name of an orchestrator")
  })

  use epoch <- result.map(text_field(fields, "epoch", 256))
  MoveSession(id, to, epoch)
}

// The scope of a creation. A session on an executor or in a pool can only be
// session-only: the workspace aggregate is keyed by a path on this host, and a
// registered name is not one, so the default for such a creation is the scope
// that exists and asking for the other is refused rather than quietly changed.
// `placed` is the executor or the pool the creation names.
/// Decodes domain scope bounds and session limits from fields.
fn domain_scope(fields, placed: Option(String)) {
  case list.key_find(fields, "domain_scope"), placed {
    Error(Nil), None | Ok(json.String("workspace_private")), None ->
      Ok(domain.WorkspacePrivate)
    Error(Nil), Some(_) -> Ok(domain.SessionOnly)
    Ok(json.String("session_only")), _ -> Ok(domain.SessionOnly)
    Ok(json.String("workspace_private")), Some(_) ->
      Error(
        "domain_scope must be session_only for a session on an executor or in a pool",
      )
    Ok(_), _ -> Error("expected workspace_private or session_only domain_scope")
  }
}

// The two optional enrollment fields are exclusive. A digest enrolls the
// invitee's own credential and creates no claim, so a lifetime for a claim
// that will not exist names nothing and is refused rather than ignored.
/// Decodes a node enrollment payload from field key-value pairs.
fn enrollment(
  fields: List(#(String, JsonValue)),
) -> Result(Enrollment, String) {
  case
    list.key_find(fields, "claim_ttl_ms"),
    list.key_find(fields, "credential_digest")
  {
    Error(Nil), Error(Nil) -> Ok(IssueClaim(default_claim_ttl_ms))
    Ok(json.Int(ttl)), Error(Nil)
      if ttl >= min_claim_ttl_ms && ttl <= max_claim_ttl_ms
    -> Ok(IssueClaim(ttl))
    Ok(_), Error(Nil) ->
      Error("claim_ttl_ms must be between 300000 and 604800000")
    Error(Nil), Ok(_) ->
      digest_field(fields, "credential_digest") |> result.map(EnrollDigest)
    Ok(_), Ok(_) ->
      Error("credential_digest and claim_ttl_ms are mutually exclusive")
  }
}

/// Decodes an expected hexadecimal digest string from payload fields.
fn digest_field(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(access.Digest, String) {
  use text <- result.try(text_field(fields, key, 64))
  access.credential_digest(text)
  |> result.replace_error("expected a 64-character lowercase hex digest")
}

/// Decodes the one `/v2/claim` message without invoking any effect.
///
/// The byte bound precedes parsing, and only `credentials.claim` is
/// accepted: a control command sent here is refused as `bad_request`, and
/// `decode` refuses `credentials.claim` on the control socket.
///
/// ## Examples
///
/// ```gleam
/// let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
/// let assert Ok(request) =
///   protocol.decode_claim(
///     "{\"v\":2,\"id\":1,\"cmd\":\"credentials.claim\",\"body\":{\"credential_digest\":\""
///     <> digest
///     <> "\"}}",
///   )
/// assert request.id == 1
/// ```
pub fn decode_claim(text: String) -> Result(ClaimRequest, Fault) {
  // Enforce byte size limit on raw claim payload.
  use Nil <- result.try(
    case bit_array.byte_size(bit_array.from_string(text)) <= max_claim_bytes {
      True -> Ok(Nil)
      False -> Error(Fault(None, "bad_request", "claim message exceeds 1 KiB"))
    },
  )

  // Every shape fault is `bad_request`, the one refusal protocol-change/053
  // gives this route for a message it cannot use.
  use value <- result.try(
    json.parse(text)
    |> result.replace_error(Fault(
      None,
      "bad_request",
      "expected a valid JSON claim envelope",
    )),
  )
  use fields <- result.try(
    object(value)
    |> result.map_error(fn(reason) { Fault(None, "bad_request", reason) }),
  )

  // Verify version 2 protocol and extract valid request id.
  use id <- result.try(
    case list.key_find(fields, "v"), list.key_find(fields, "id") {
      Ok(json.Int(2)), Ok(json.Int(id)) if id > 0 -> Ok(id)
      _, _ ->
        Error(Fault(
          None,
          "bad_request",
          "expected protocol version 2 and a positive request id",
        ))
    },
  )

  let claim = {
    use name <- result.try(text_field(fields, "cmd", 64))

    // Ensure the endpoint receives only credentials.claim commands.
    use Nil <- result.try(case name {
      "credentials.claim" -> Ok(Nil)
      _other -> Error("the claim endpoint accepts only credentials.claim")
    })

    use body <- result.try(required(fields, "body"))
    use body <- result.try(object(body))
    use credential <- result.try(digest_field(body, "credential_digest"))

    // Extract optional name field from the body.
    use name <- result.map(case list.key_find(body, "name") {
      Error(Nil) -> Ok(None)
      Ok(json.String(chosen)) -> Ok(Some(chosen))
      Ok(_) -> Error("expected name to be text")
    })

    #(credential, name)
  }

  // Map result into ClaimRequest or Fault.
  case claim {
    Ok(#(credential, name)) -> Ok(ClaimRequest(id, credential, name))
    Error(reason) -> Error(Fault(Some(id), "bad_request", reason))
  }
}

/// Decodes a membership role string into the corresponding domain role.
fn member_role(fields) {
  use text <- result.try(text_field(fields, "role", 16))

  // Map role name string to the corresponding access level.
  case text {
    "operator" -> Ok(access.Operator)
    "observer" -> Ok(access.Observer)
    _other -> Error("expected operator or observer")
  }
}

fn object(value: JsonValue) -> Result(List(#(String, JsonValue)), String) {
  case value {
    json.Object(fields) -> Ok(fields)
    _other -> Error("expected a JSON object")
  }
}

fn required(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(JsonValue, String) {
  list.key_find(fields, key) |> result.map_error(fn(_) { "missing " <> key })
}

/// The draft of a routine in a `projects.create_routine`. The program's byte bound
/// is checked again with the rest of the draft, where the router's is.
fn routine_draft(
  fields: List(#(String, JsonValue)),
) -> Result(project_routines.Draft, String) {
  use name <- result.try(text_field(fields, "name", 400))
  use source <- result.try(text_field(
    fields,
    "program",
    project_routines.max_source_bytes,
  ))
  use gap <- result.try(whole_field(fields, "every_minutes"))
  use every_minutes <- result.try(option.to_result(
    gap,
    "every_minutes is missing",
  ))
  use within_minutes <- result.try(whole_field(fields, "within_minutes"))
  use hosts <- result.try(routine_hosts(fields))

  // Whether it starts agents is a permission, so any value but the two is refused.
  use agents <- result.map(case list.key_find(fields, "agents") {
    Error(Nil) -> Ok(project_routines.StartsNone)
    Ok(json.Bool(may)) -> Ok(project_routines.agents_of(may))
    Ok(_) -> Error("agents must be true or false")
  })

  project_routines.Draft(
    name:,
    source:,
    every_minutes:,
    within_minutes:,
    hosts:,
    agents:,
  )
}

/// The hosts of a draft, none when the field is left out.
fn routine_hosts(
  fields: List(#(String, JsonValue)),
) -> Result(List(String), String) {
  case list.key_find(fields, "hosts") {
    Error(Nil) -> Ok([])
    Ok(json.Array(found)) ->
      list.try_map(found, fn(each) {
        case each {
          json.String(host) -> Ok(host)
          _ -> Error("hosts must be a list of texts")
        }
      })
    Ok(_) -> Error("hosts must be a list of texts")
  }
}

/// Extracts a non-empty text field from a list of JSON fields.
fn text_field(
  fields: List(#(String, JsonValue)),
  key: String,
  limit: Int,
) -> Result(String, String) {
  use value <- result.try(required(fields, key))

  // Validate non-empty text string value and check byte bounds.
  case value {
    json.String(text) if text != "" -> {
      // Check byte limit for text field.
      case bit_array.byte_size(bit_array.from_string(text)) <= limit {
        True -> Ok(text)
        False -> Error("text field exceeds its byte limit")
      }
    }
    _other -> Error("expected nonempty text field")
  }
}

// A display name as the wire carries it: any text of at most 1024 bytes, blank
// included, so that the catalogue's rule is the only one that judges it and a
// name it refuses is `invalid_name` rather than a malformed request. The bound
// only keeps a frame from carrying a megabyte to the catalogue.
/// Extracts a valid name field string from a list of JSON fields.
fn name_field(fields: List(#(String, JsonValue))) -> Result(String, String) {
  use value <- result.try(required(fields, "name"))

  // Ensure name field is a string and conforms to size limits.
  case value {
    json.String(text) ->
      // Bound name string bytes to 1024.
      case bit_array.byte_size(bit_array.from_string(text)) <= 1024 {
        True -> Ok(text)
        False -> Error("text field exceeds its byte limit")
      }
    _other -> Error("expected name to be text")
  }
}

/// The most changes one settings request carries: one for each key.
const max_setting_changes = 5

/// The most words one changed value carries, which bounds `protected_paths`.
const max_setting_words = 64

/// The changes of a settings request: an array of `{key, value}` where `value`
/// is an array of strings, or null to give the key back to the file. Only the
/// shape and the bounds are checked here. Whether a value is allowed is
/// `project_overrides.parse`'s to say, so the wire never has a rule of its own.
fn setting_changes_field(
  fields: List(#(String, JsonValue)),
) -> Result(List(SettingChange), String) {
  use value <- result.try(required(fields, "changes"))

  // An array within the bound is judged item by item.
  case value {
    json.Array(items) -> bounded_changes(items)
    _ -> Error("expected changes to be an array")
  }
}

/// The settings revision a write read, echoed back. Only a nonnegative integer
/// can be one the daemon sent.
fn revision_field(fields: List(#(String, JsonValue))) -> Result(Int, String) {
  // Anything else is refused, so a write that never read cannot pass.
  case list.key_find(fields, "revision") {
    Ok(json.Int(revision)) if revision >= 0 -> Ok(revision)
    _ -> Error("expected the nonnegative revision the settings reply gave")
  }
}

/// The items of a `changes` array, when there are no more than one for each
/// key.
fn bounded_changes(
  items: List(JsonValue),
) -> Result(List(SettingChange), String) {
  // More than the bound is refused before any item is read.
  case list.length(items) <= max_setting_changes {
    False -> Error("a settings request holds at most five changes")
    True -> {
      use changes <- result.try(list.try_map(items, setting_change))
      let keys = list.map(changes, fn(change) { change.key })

      // Two changes to one key would make the outcome depend on their order.
      case list.length(list.unique(keys)) == list.length(keys) {
        True -> Ok(changes)
        False -> Error("a settings request names each key at most once")
      }
    }
  }
}

/// One `{key, value}` change.
fn setting_change(item: JsonValue) -> Result(SettingChange, String) {
  // Each change is an object, and its value is words or null.
  case item {
    json.Object(fields) -> {
      use key <- result.try(text_field(fields, "key", 64))
      use values <- result.map(setting_value(fields))
      SettingChange(key:, values:)
    }
    _ -> Error("expected each change to be an object")
  }
}

/// The new value of a change: its words, or none for a release.
fn setting_value(
  fields: List(#(String, JsonValue)),
) -> Result(Option(List(String)), String) {
  // Null gives the key back to the file, and an array holds words.
  case list.key_find(fields, "value") {
    Ok(json.Null) -> Ok(None)
    Ok(json.Array(words)) -> setting_words(words) |> result.map(Some)
    _ -> Error("expected value to be an array of text, or null")
  }
}

/// The words of one value: text of at most 4096 bytes each.
fn setting_words(words: List(JsonValue)) -> Result(List(String), String) {
  case list.length(words) <= max_setting_words {
    False -> Error("a setting holds at most 64 values")
    True ->
      list.try_map(words, fn(word) {
        case word {
          json.String(text) ->
            case bit_array.byte_size(bit_array.from_string(text)) <= 4096 {
              True -> Ok(text)
              False -> Error("a setting value exceeds 4096 bytes")
            }
          _ -> Error("expected each value to be text")
        }
      })
  }
}

/// Extracts an optional nonempty text field within a byte limit. An absent key
/// is none, and a present key must satisfy `text_field`, so a field that is
/// sent is never silently read as absent.
fn optional_text_field(
  fields: List(#(String, JsonValue)),
  key: String,
  limit: Int,
) -> Result(Option(String), String) {
  // Absence is the only way to send no value.
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(None)
    Ok(_) -> text_field(fields, key, limit) |> result.map(Some)
  }
}

/// Extracts an optional text field of a relay's. Null is the same as absent, so a
/// relay can send back a field that it was given as null.
fn nullable_text_field(
  fields: List(#(String, JsonValue)),
  key: String,
  limit: Int,
) -> Result(Option(String), String) {
  case list.key_find(fields, key) {
    Ok(json.Null) -> Ok(None)
    Ok(_) | Error(Nil) -> optional_text_field(fields, key, limit)
  }
}

/// Extracts an optional whole number above zero. Null is the same as absent.
fn whole_field(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(Int), String) {
  case list.key_find(fields, key) {
    Error(Nil) | Ok(json.Null) -> Ok(None)
    Ok(json.Int(number)) if number > 0 -> Ok(Some(number))
    Ok(_) -> Error("expected " <> key <> " to be a whole number above zero")
  }
}

/// The project and the name of one of its shared files.
fn project_file(
  fields: List(#(String, JsonValue)),
) -> Result(#(String, String), String) {
  use project <- result.try(text_field(fields, "project", 64))
  use name <- result.map(text_field(fields, "name", project_files.name_limit))
  #(project, name)
}

/// Extracts optional text that may be empty, which is how a writer clears it.
fn optional_prose_field(
  fields: List(#(String, JsonValue)),
  key: String,
  limit: Int,
) -> Result(Option(String), String) {
  case list.key_find(fields, key) {
    Ok(json.String("")) -> Ok(Some(""))
    Ok(_) | Error(Nil) -> optional_text_field(fields, key, limit)
  }
}

/// The state whose projects are listed, `active` when the reader names none.
fn project_state_field(
  fields: List(#(String, JsonValue)),
) -> Result(catalogue.ProjectState, String) {
  case list.key_find(fields, "state") {
    Error(Nil) | Ok(json.String("active")) -> Ok(catalogue.ProjectActive)
    Ok(json.String("archived")) -> Ok(catalogue.ProjectArchived)
    Ok(_other) -> Error("state must be active or archived")
  }
}

/// Extracts an optional pagination cursor from payload fields.
fn optional_after(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "after") {
    Error(Nil) -> Ok(None)
    Ok(json.String(after)) if after != "" -> {
      case bit_array.byte_size(bit_array.from_string(after)) <= 4096 {
        True -> Ok(Some(after))
        False -> Error("peer cursor exceeds its byte limit")
      }
    }
    Ok(_) -> Error("expected nonempty peer cursor")
  }
}

// An empty registration selects the daemon's runtime defaults. Keep this
// exception on the configuration field, not on identities or display names.
/// Extracts an optional configuration path string from fields.
fn configuration_field(
  fields: List(#(String, JsonValue)),
) -> Result(String, String) {
  case list.key_find(fields, "configuration") {
    Ok(json.String("")) -> Ok("")
    Ok(_) | Error(Nil) -> text_field(fields, "configuration", 4096)
  }
}

/// Decodes optional per-session subagent limits from `sessions.create`.
fn agency_field(
  fields: List(#(String, JsonValue)),
) -> Result(AgencyLimits, String) {
  // Absence means inherit all daemon/Agency defaults.
  case list.key_find(fields, "agency") {
    Error(Nil) -> Ok(agency_limits.empty)
    Ok(json.Object(nested)) -> decode_agency_object(nested)
    Ok(_) -> Error("agency must be an object")
  }
}

/// Validates keys and scalar bounds of the `"agency"` creation object.
fn decode_agency_object(
  nested: List(#(String, JsonValue)),
) -> Result(AgencyLimits, String) {
  // Reject unexpected keys so typos fail closed as bad_request.
  use Nil <- result.try(
    list.try_each(nested, fn(pair) {
      case pair.0 {
        "fan_out" | "session_strands" | "depth_cap" -> Ok(Nil)
        other -> Error("unknown agency field: " <> other)
      }
    }),
  )
  use fan_out <- result.try(optional_agency_int(nested, "fan_out"))
  use session_strands <- result.try(optional_agency_int(
    nested,
    "session_strands",
  ))
  use depth_cap <- result.try(optional_depth_cap(nested))
  agency_limits.validate(AgencyLimits(fan_out:, session_strands:, depth_cap:))
}

/// Decodes an optional integer inside `"agency"`.
fn optional_agency_int(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(Option(Int), String) {
  case list.key_find(fields, key) {
    Error(Nil) -> Ok(None)
    Ok(json.Int(value)) -> Ok(Some(value))
    Ok(_) -> Error("agency." <> key <> " must be an integer")
  }
}

/// Decodes optional `depth_cap` as an integer or `"unlimited"`.
fn optional_depth_cap(
  fields: List(#(String, JsonValue)),
) -> Result(Option(agency_limits.DepthCap), String) {
  case list.key_find(fields, "depth_cap") {
    Error(Nil) -> Ok(None)
    Ok(json.Int(value)) -> Ok(Some(BoundedDepth(value)))
    Ok(json.String("unlimited")) -> Ok(Some(UnlimitedDepth))
    Ok(_) -> Error("agency.depth_cap must be an integer or \"unlimited\"")
  }
}

// The optional `worktree` object of a creation: `{"base": "<commit-ish>"}`,
// where `base` defaults to `HEAD`. Its presence is the choice, so `{}` asks for
// a worktree from `HEAD`. A worktree is made of a folder on this host, so it is
// refused beside an executor or a pool, whose workspaces choose their own mode
// in the executor's `[workspaces]` table (protocol-change/095). An unknown key
// is refused so that a typo fails closed instead of silently choosing the
// folder.
/// Decodes the optional `worktree` creation object into its base.
fn worktree_field(
  fields: List(#(String, JsonValue)),
  placed: Option(String),
) -> Result(Option(String), String) {
  // Absence is the folder itself; presence is the choice, judged by what it
  // is placed beside and then by its own members.
  case list.key_find(fields, "worktree"), placed {
    Error(Nil), _ -> Ok(None)
    Ok(_), Some(_) ->
      Error(
        "worktree is for a folder on this host, not a registered workspace: drop executor or pool",
      )
    Ok(json.Object(nested)), None -> {
      use Nil <- result.try(
        list.try_each(nested, fn(pair) {
          case pair.0 {
            "base" -> Ok(Nil)
            other -> Error("unknown worktree field: " <> other)
          }
        }),
      )

      // A base is optional and defaults to `HEAD`; one that is present is held
      // to the rule that keeps Git from reading it as an option.
      case list.key_find(nested, "base") {
        Error(Nil) -> Ok(Some(workspaces.default_base))
        Ok(json.String(text)) ->
          workspaces.usable_base(text)
          |> result.map(Some)
          |> result.map_error(fn(reason) { "worktree.base " <> reason })
        Ok(_) -> Error("worktree.base must be a string")
      }
    }
    Ok(_), None -> Error("worktree must be an object")
  }
}

const profile_words =
  "profile must be a name of lowercase letters, numbers, _ and -, starting with a letter"

// The optional model profile of a creation. An absent field is the default
// roles; a field that is present must be a profile name, so a malformed one is
// refused as a bad request and never read as the default.
/// Extracts an optional profile name string from payload fields.
fn profile_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "profile") {
    Error(Nil) -> Ok(None)
    Ok(json.String(name)) ->
      case catalogue.is_profile_name(name) {
        True -> Ok(Some(name))
        False -> Error(profile_words)
      }
    Ok(_other) -> Error(profile_words)
  }
}

const executor_words =
  "executor must be a name of lowercase letters, numbers, _ and -, starting with a letter"

// The optional executor of a creation. An absent field is a workspace on this
// host; a field that is present must be an executor name, so a malformed one is
// refused as a bad request and never read as a local session.
/// Extracts an optional executor identity string from payload fields.
fn executor_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "executor") {
    Error(Nil) -> Ok(None)
    Ok(json.String(name)) ->
      case catalogue.is_executor_name(name) {
        True -> Ok(Some(name))
        False -> Error(executor_words)
      }
    Ok(_other) -> Error(executor_words)
  }
}

const pool_words =
  "pool must be a name of lowercase letters, numbers, _ and -, starting with a letter"

// The optional pool of a creation, read as the executor is: an absent field is
// no pool, and a field that is present must be a pool name, so a malformed one
// is refused as a bad request and never read as a creation with no pool.
/// Extracts an optional executor pool name string from payload fields.
fn pool_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "pool") {
    Error(Nil) -> Ok(None)
    Ok(json.String(name)) ->
      case catalogue.is_pool_name(name) {
        True -> Ok(Some(name))
        False -> Error(pool_words)
      }
    Ok(_other) -> Error(pool_words)
  }
}

// The workspace of a creation. Without an executor or a pool it is a path, as
// it always was. With either it is the name of a workspace registered there,
// which is held to its own grammar and to no filesystem rule: the name is never
// canonicalized on this host, so nothing about it is checked against a disk.
/// Decodes workspace creation parameters and placement flags.
fn created_workspace(
  fields: List(#(String, JsonValue)),
  placed: Option(String),
) -> Result(String, String) {
  // Check whether creation is placed or uses raw workspace path.
  case placed {
    None -> text_field(fields, "workspace", 4096)
    Some(_) -> {
      use name <- result.try(required(fields, "workspace"))

      // Validate placed workspace name.
      case name {
        json.String(text) ->
          // Check against registered workspace name constraints.
          case catalogue.is_workspace_name(text) {
            True -> Ok(text)
            False ->
              Error(
                "workspace must be a registered workspace name of at most 128 bytes with no / or NUL",
              )
          }
        _other -> Error("expected nonempty text field")
      }
    }
  }
}

const node_words =
  "node must be an executor or orchestrator name of lowercase letters, numbers, _ and -, starting with a letter"

// The request of `sessions.elsewhere`. The `orchestrator` that is present must
// have the shape of a configuration key, and `after` must be a canonical session
// identity or the empty text. A page that follows a row names the group it
// belongs to, because identities are not ordered across orchestrators, so `after`
// without `orchestrator` is refused and not read as a cursor into every group.
/// Decodes remote session query coordinates from payload fields.
fn elsewhere_request(
  fields: List(#(String, JsonValue)),
) -> Result(Command, String) {
  // Decode optional orchestrator filter name.
  use orchestrator <- result.try(case list.key_find(fields, "orchestrator") {
    Error(Nil) -> Ok(None)
    Ok(json.String(key)) ->
      // Check that orchestrator identifier matches name syntax.
      case catalogue.is_orchestrator_name(key) {
        True -> Ok(Some(key))
        False -> Error(orchestrator_words)
      }
    Ok(_) -> Error(orchestrator_words)
  })

  // Decode optional after cursor token.
  use after <- result.try(case list.key_find(fields, "after") {
    Error(Nil) -> Ok(None)
    Ok(_) -> cursor(fields) |> result.map(Some)
  })

  // Enforce that pagination after cursor requires an orchestrator target.
  case orchestrator, after {
    None, Some(_) -> Error("after needs the orchestrator it follows")
    _, _ -> Ok(SessionsElsewhere(orchestrator, after))
  }
}

const orchestrator_words =
  "orchestrator must be an orchestrator key of 1 to 64 bytes"

// The optional node of a deployment read. An absent field is every configured
// node; a field that is present must have the shape of a configuration key, so
// a malformed one is refused as a bad request and never read as "every node".
// Whether a well-formed key names anything is the daemon's configuration to
// say, and an unknown one is answered `not_found` without a connection.
/// Extracts a node name string from payload fields with validation.
fn node_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "node") {
    Error(Nil) -> Ok(None)
    Ok(json.String(name)) ->
      case
        catalogue.is_executor_name(name) || catalogue.is_orchestrator_name(name)
      {
        True -> Ok(Some(name))
        False -> Error(node_words)
      }
    Ok(json.Object(_))
    | Ok(json.Array(_))
    | Ok(json.Int(_))
    | Ok(json.Float(_))
    | Ok(json.Bool(_))
    | Ok(json.Null) -> Error(node_words)
  }
}

const model_words = "model must be a model key of 1 to 64 bytes"

// The optional model key of a creation. An absent field leaves the main chain
// as the profile or configuration gives it; a field that is present must be a
// key, so a malformed one is refused as a bad request and never read as no
// choice (protocol-change/080).
/// Extracts an optional model identifier string from payload fields.
fn model_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "model") {
    Error(Nil) -> Ok(None)
    Ok(json.String(key)) ->
      case catalogue.is_model_key(key) {
        True -> Ok(Some(key))
        False -> Error(model_words)
      }
    Ok(_other) -> Error(model_words)
  }
}

fn session_id(fields: List(#(String, JsonValue))) -> Result(String, String) {
  use text <- result.try(text_field(fields, "session_id", 64))
  canonical_id(text)
}

// A session identity that may be left out. An absent field is the request
// for a home page (protocol-change/065); a field that is present must be a
// canonical identity, so a malformed one is refused and never read as a home.
/// Extracts an optional session identity string from payload fields.
fn optional_session_id(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "session_id") {
    Error(Nil) -> Ok(None)
    Ok(_) -> session_id(fields) |> result.map(Some)
  }
}

// A principal the command names, or none when it is absent, which means the
// caller's own.
/// Extracts an optional principal identity string from payload fields.
fn optional_principal(
  fields: List(#(String, JsonValue)),
) -> Result(Option(String), String) {
  case list.key_find(fields, "principal_id") {
    Error(Nil) -> Ok(None)
    Ok(_) -> text_field(fields, "principal_id", 128) |> result.map(Some)
  }
}

// A login's fingerprint: the first sixteen hexadecimal digits of its digest,
// lowercase, which is the whole of how a login is named on the wire.
/// Decodes and validates an identity key fingerprint string.
fn fingerprint_field(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, String) {
  use text <- result.try(text_field(fields, key, 16))

  // Validate 16-character lowercase hex format.
  case
    bit_array.byte_size(bit_array.from_string(text)) == 16
    && list.all(string.to_graphemes(text), fn(digit) {
      string.contains("0123456789abcdef", digit)
    })
  {
    True -> Ok(text)
    False -> Error("expected a 16-digit lowercase hex fingerprint")
  }
}

// Whether a home link's exchange sets a browser login. Absent is no answer,
// which the daemon reads as `Remember`.
/// Decodes memory retention preferences and flags from payload fields.
fn remembering(
  fields: List(#(String, JsonValue)),
) -> Result(Option(Remembering), String) {
  case list.key_find(fields, "remember") {
    Error(Nil) -> Ok(None)
    Ok(json.Bool(True)) -> Ok(Some(Remember))
    Ok(json.Bool(False)) -> Ok(Some(Forget))
    Ok(_) -> Error("remember must be true or false")
  }
}

// Which link `ui.link` asks for: an ordinary page link, or, with
// `"device": true`, a device sign-in link (protocol-change/052, the addendum).
type LinkKind {
  PageLink
  DeviceSignIn
}

// The `device` field. Absent or `false` is the page link every launcher sent
// before the field existed.
/// Decodes an outbound or inbound link kind descriptor string.
fn link_kind(fields: List(#(String, JsonValue))) -> Result(LinkKind, String) {
  case list.key_find(fields, "device") {
    Error(Nil) | Ok(json.Bool(False)) -> Ok(PageLink)
    Ok(json.Bool(True)) -> Ok(DeviceSignIn)
    Ok(_) -> Error("device must be true or false")
  }
}

// A page's ceiling. An absent field is an observer's page, which is what
// a launcher that predates the field asks for.
/// Decodes an integer pagination item limit from payload fields.
fn page_ceiling(
  fields: List(#(String, JsonValue)),
) -> Result(access.Role, String) {
  case list.key_find(fields, "page") {
    Error(Nil) -> Ok(access.Observer)
    Ok(json.String("observer")) -> Ok(access.Observer)
    Ok(json.String("operator")) -> Ok(access.Operator)
    Ok(_) -> Error("page must be \"observer\" or \"operator\"")
  }
}

/// Reads a session id that is canonical: it parses and is spelled the way the
/// daemon prints it (lower-case hexadecimal). The parser also reads upper-case,
/// so without the second check one session could appear twice in a list under
/// two spellings and pass the distinctness rule.
fn canonical_id(text: String) -> Result(String, String) {
  case ids.parse_session_id(text) {
    Ok(id) ->
      case ids.session_id_to_string(id) == text {
        True -> Ok(text)
        False -> Error("expected a canonical session id")
      }
    Error(_) -> Error("expected a canonical session id")
  }
}

/// Decodes an opaque pagination cursor string from payload fields.
fn cursor(fields: List(#(String, JsonValue))) -> Result(String, String) {
  case list.key_find(fields, "after") {
    Ok(json.String("")) -> Ok("")
    Ok(json.String(text)) -> canonical_id(text)
    Ok(_) | Error(Nil) -> Error("expected a session cursor")
  }
}

// The identity list is refused whole rather than truncated or deduplicated:
// a reply shorter than the request must mean "these sessions are not
// resident", never "the server dropped some of what you asked".
/// Decodes a bounded list of unique session IDs for activity checks.
fn activity_sessions(
  fields: List(#(String, JsonValue)),
) -> Result(List(String), String) {
  distinct_sessions(fields, activity_limit)
}

/// Decodes a nonempty `sessions` array of at most `limit` distinct canonical
/// ids. `activity_sessions` and the insight reads share it.
fn distinct_sessions(
  fields: List(#(String, JsonValue)),
  limit: Int,
) -> Result(List(String), String) {
  // Decode non-empty session identity list.
  use values <- result.try(case list.key_find(fields, "sessions") {
    Ok(json.Array([_, ..] as values)) -> Ok(values)
    Ok(_) | Error(Nil) -> Error("expected a nonempty sessions array")
  })

  // Enforce session count ceiling.
  use Nil <- result.try(case list.drop(values, limit) {
    [] -> Ok(Nil)
    [_, ..] ->
      Error(
        "sessions names more than " <> int.to_string(limit) <> " identities",
      )
  })

  use sessions <- result.try(
    list.try_map(values, fn(value) {
      // Decode canonical session ID.
      case value {
        json.String(text) -> canonical_id(text)
        _ -> Error("expected a canonical session id")
      }
    }),
  )

  // Ensure all session IDs are unique.
  case list.length(list.unique(sessions)) == list.length(sessions) {
    True -> Ok(sessions)
    False -> Error("sessions repeats an identity")
  }
}

/// The canonical session identity an attention command names, under `session`.
fn attention_session(
  fields: List(#(String, JsonValue)),
) -> Result(String, String) {
  use text <- result.try(text_field(fields, "session", 64))
  canonical_id(text)
}

/// The revision an attention command echoes: the sequence number the caller
/// read the record at, a nonnegative integer.
fn attention_revision(
  fields: List(#(String, JsonValue)),
) -> Result(Int, String) {
  case list.key_find(fields, "revision") {
    Ok(json.Int(revision)) if revision >= 0 -> Ok(revision)
    Ok(_) | Error(Nil) -> Error("expected a nonnegative revision")
  }
}

/// The answer object of an `attention.answer`: a JSON object, whose members the
/// daemon checks against the stored ask and not here.
fn answer_field(
  fields: List(#(String, JsonValue)),
) -> Result(JsonValue, String) {
  case list.key_find(fields, "answer") {
    Ok(json.Object(_) as answer) -> Ok(answer)
    Ok(_) | Error(Nil) -> Error("expected an answer object")
  }
}

/// How a person settled a find: `dismissed`, `fixed` or `filed`.
fn closure_field(
  fields: List(#(String, JsonValue)),
) -> Result(attention.Closure, String) {
  case list.key_find(fields, "outcome") {
    Ok(json.String("dismissed")) -> Ok(attention.Dismissed)
    Ok(json.String("fixed")) -> Ok(attention.Fixed)
    Ok(json.String("filed")) -> Ok(attention.Filed)
    Ok(_) | Error(Nil) -> Error("outcome is dismissed, fixed or filed")
  }
}

// A zero-based page number, defaulting to the first.
/// Decodes the optional `page` field of a board read.
fn page_field(fields: List(#(String, JsonValue))) -> Result(Int, String) {
  case list.key_find(fields, "page") {
    Error(Nil) -> Ok(0)
    Ok(json.Int(page)) if page >= 0 && page <= 100_000 -> Ok(page)
    Ok(_) -> Error("expected a nonnegative page number")
  }
}

/// Whether a relayed message was said to the agent. It is required, because it
/// decides whether a listed person's words are a request, and neither answer is a
/// safe one to assume for a relay that forgot it.
fn addressed_field(
  fields: List(#(String, JsonValue)),
) -> Result(model.Addressing, String) {
  case list.key_find(fields, "addressed") {
    Ok(json.Bool(True)) -> Ok(model.Addressed)
    Ok(json.Bool(False)) -> Ok(model.Unaddressed)
    Ok(_) | Error(Nil) -> Error("addressed must be true or false")
  }
}

/// The members of a team as a relay names them. `project_team.asked` judges what they say.
/// Here each only has to be whole.
fn wanted_field(
  fields: List(#(String, JsonValue)),
) -> Result(List(project_team.Wanted), String) {
  case list.key_find(fields, "members") {
    Ok(json.Array(items)) ->
      list.try_map(items, fn(item) {
        // One member that can't be read refuses the whole list, as the owner signed it whole.
        case item {
          json.Object(member) -> {
            use name <- result.try(text_field(member, "name", 64))
            use job <- result.try(text_field(
              member,
              "job",
              project_team.max_job_bytes,
            ))
            use tokens <- result.try(whole_field(member, "tokens"))
            option.to_result(tokens, "a member has `tokens` above zero")
            |> result.map(fn(tokens) {
              project_team.Wanted(name:, job:, tokens:)
            })
          }
          _ -> Error("a member is an object")
        }
      })
    Ok(_) | Error(Nil) -> Error("members must be an array")
  }
}

/// The last item a relay stored, as `projects.relay_outbox` named it. It is
/// required, because it also confirms, and a relay that lost its place has to say
/// so with the empty text.
fn after_field(
  fields: List(#(String, JsonValue)),
) -> Result(project_relay_outbox.Id, String) {
  let refusal = "after must be the id of an item, or empty for the start"

  // An id is read whole or refused. A cursor guessed too high confirms what the
  // relay never had.
  case list.key_find(fields, "after") {
    Ok(json.String(text)) ->
      project_relay_outbox.parse_id(text) |> result.replace_error(refusal)
    Ok(_) | Error(Nil) -> Error(refusal)
  }
}

/// The name of the journal a reader has records of, or the empty text when it has
/// none. Required, because it decides whether anything is deleted.
fn feed_field(fields: List(#(String, JsonValue))) -> Result(String, String) {
  let refusal = "feed must be the name of a feed, or empty for the start"

  // The name is compared and never stored, so its length is all there is to check.
  case list.key_find(fields, "feed") {
    Ok(json.String(name)) ->
      case string.length(name) <= 64 {
        True -> Ok(name)
        False -> Error(refusal)
      }
    Ok(_) | Error(Nil) -> Error(refusal)
  }
}

/// The number of the last record a reader stored, or 0 for none.
fn stored_field(fields: List(#(String, JsonValue))) -> Result(Int, String) {
  case list.key_find(fields, "after") {
    Ok(json.Int(after)) if after >= 0 -> Ok(after)
    Ok(_) | Error(Nil) -> Error("after must be the number of a record, or 0")
  }
}

/// Where a `projects.conversation` page ends: the `next` of the page below it.
/// Absent and `null` both ask for the newest page, since `next` is `null` at the
/// start.
fn before_field(
  fields: List(#(String, JsonValue)),
) -> Result(Option(Int), String) {
  case list.key_find(fields, "before") {
    Error(Nil) | Ok(json.Null) -> Ok(None)
    Ok(json.Int(seq)) if seq > 0 -> Ok(Some(seq))
    Ok(_) -> Error("expected a positive sequence number")
  }
}

/// The sequence number a `projects.answer` echoes. It is required, because an
/// answer with no sequence number could not be told apart from one given to an
/// earlier question.
fn question_seq_field(
  fields: List(#(String, JsonValue)),
) -> Result(Int, String) {
  use value <- result.try(required(fields, "seq"))

  // Only a nonnegative integer can echo a sequence number the daemon assigned.
  case value {
    json.Int(seq) if seq >= 0 -> Ok(seq)
    _other -> Error("expected a nonnegative question sequence number")
  }
}

/// Decodes an optional integer revision sequence number.
fn optional_revision(
  fields: List(#(String, JsonValue)),
) -> Result(Option(Int), String) {
  case list.key_find(fields, "revision") {
    Error(Nil) -> Ok(None)
    Ok(json.Int(revision)) if revision >= 0 -> Ok(Some(revision))
    Ok(_) -> Error("expected a nonnegative catalogue revision")
  }
}

/// Encodes one version-two event, refusing an oversized outbound message.
///
/// Callers build authorized metadata first. The encoder cannot redact a record
/// that the caller should never have read or selected.
///
/// ## Examples
///
/// ```gleam
/// // protocol.event(Some(1), "status", json.Object([]))
/// ```
pub fn event(
  reply_to: Option(Int),
  name: String,
  body: JsonValue,
) -> Result(String, Fault) {
  // Format reply correlation ID into event if present.
  let correlation = case reply_to {
    None -> []
    Some(id) -> [#("reply_to", json.Int(id))]
  }

  let text =
    json.to_string(
      json.Object([
        #("v", json.Int(version)),
        #("event", json.String(name)),
        #("body", body),
        ..correlation
      ]),
    )
  use Nil <- result.map(within_limit(text, reply_to))
  text
}

/// Decodes a timeout duration integer bounded by maximum allowed limits.
fn within_limit(text: String, reply_to: Option(Int)) -> Result(Nil, Fault) {
  case bit_array.byte_size(bit_array.from_string(text)) <= max_bytes {
    True -> Ok(Nil)
    False ->
      Error(Fault(reply_to, "too_large", "control message exceeds 64 KiB"))
  }
}

// --- Session insights (protocol-change/135, section 7) -------------------------

/// The most sessions one `sessions.insight_heads` or `insights.caught_up`
/// request may name. It is `activity_limit`: 24 heads of at most 600 bytes each
/// fit the reply bound.
pub const insight_heads_limit = 24

/// The most sessions one `sessions.insight_cards` request may name: eight rows
/// of at most 7,000 bytes each fit the reply bound.
pub const insight_cards_limit = 8

/// The longest card or source id, in bytes. It is the width of the catalogue's
/// `card_id` column.
pub const max_insight_id_bytes = 64

/// The longest view token, in bytes: 10, 10 and 19 digits, a 32 digit nonce and
/// three dots.
pub const max_insight_view_bytes = 74

/// The value `insights.delete` must carry in `confirm`.
pub const insight_delete_confirmation = "delete_insights"

/// A view token as a client sends it back: the four parts of
/// `<generation>.<lineage>.<revision>.<nonce>`, each already checked against
/// the ranges of section 5. Whether the token names the stored copy is for the
/// registry to judge.
pub type InsightView {
  InsightView(
    /// The deletion count, 0 to 2,147,483,647.
    generation: Int,
    /// The rewind count, 0 to 2,147,483,647.
    lineage: Int,
    /// The write count of the row, 1 to 9,223,372,036,854,775,807.
    revision: Int,
    /// Exactly 32 lower-case hexadecimal digits.
    nonce: String,
  )
}

/// The place a reader asks to be marked caught up to, as the read gave it.
pub type InsightMarkTo {
  InsightMarkTo(
    /// The store sequence, not negative.
    seq: Int,
    /// The brief number, at least 1.
    brief: Int,
    /// The time of the record at `seq`, in Unix milliseconds.
    at: Int,
  )
}

/// One session of an `insights.caught_up` request.
pub type InsightCaughtUpMark {
  InsightCaughtUpMark(
    /// The canonical session identity.
    session: String,
    /// The `mark_to` the reader was given, sent back whole.
    mark_to: InsightMarkTo,
    /// The view the `mark_to` came from.
    view: InsightView,
  )
}

/// What a reader does to one card with `insights.mark`.
pub type InsightMarkKind {
  /// The card helped.
  MarkUseful

  /// The card was not worth showing.
  MarkNoise

  /// The card was incorrect.
  MarkWrong

  /// Removes the reader's earlier mark on the card.
  MarkClear
}

/// What `insights.switch` asks for.
pub type InsightSwitchChange {
  /// Turns insights on for the recipient the owner was shown.
  SwitchOn(
    /// The recipient the owner approved, to be compared field by field with
    /// the current one.
    recipient: insight_recipient.Recipient,
  )

  /// Turns insights off. It needs no recipient.
  SwitchOff
}

/// The budget grants `insights.budget` accepts.
pub type InsightGrant {
  /// Adds 450,000 and 150,000 tokens to the extraction and brief limits.
  StandardGrant
}

/// One decoded Insights command. Decoding proves only the shape of the request;
/// the epoch, the flag, the session's authority and the copy's state are judged
/// by the daemon, in that order (section 7).
pub type InsightCommand {
  /// `sessions.insight_heads`: the heads of 1 to 24 sessions.
  InsightHeads(sessions: List(String), epoch: String)

  /// `sessions.insight_cards`: the cards of 1 to 8 sessions.
  InsightCards(sessions: List(String), epoch: String)

  /// `insights.source`: the records one card or fact cites.
  InsightSource(session: String, id: String, epoch: String)

  /// `insights.mark`: one reader's mark on one card.
  InsightMark(
    session: String,
    card: String,
    mark: InsightMarkKind,
    view: InsightView,
    epoch: String,
  )

  /// `insights.caught_up`: marks 1 to 24 distinct sessions caught up.
  InsightCaughtUp(marks: List(InsightCaughtUpMark), epoch: String)

  /// `insights.switch`: the owner turns insights on or off for a session.
  InsightSwitch(session: String, change: InsightSwitchChange, epoch: String)

  /// `insights.delete`: the owner deletes a session's insights. The
  /// confirmation word was checked.
  InsightDelete(session: String, epoch: String)

  /// `insights.budget`: the owner adds to a session's budget.
  InsightBudget(session: String, grant: InsightGrant, epoch: String)
}

/// A decoded Insights request, before any check of authority.
pub type InsightRequest {
  InsightRequest(
    /// The reply correlation chosen by the client.
    id: Int,
    /// The decoded command.
    command: InsightCommand,
  )
}

/// A view token of the exact form of protocol-change/135, section 5, read from
/// its text alone, for a caller that holds the token and not a request: the web
/// view's home page.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.insight_view_token("not a token") == Error(Nil)
/// ```
pub fn insight_view_token(text: String) -> Result(InsightView, Nil) {
  insight_view([#("view", json.String(text))]) |> result.replace_error(Nil)
}

/// Decodes one Insights control message with the envelope rules of `decode`.
/// Every shape error, including an unknown command name, is a `bad_request`
/// fault addressed to the request. It is not called by `decode`: the daemon's
/// door (`insight_door.route`) calls it, after `decode` has refused a frame, for
/// the commands the flag lets it answer.
///
/// ## Examples
///
/// ```gleam
/// let assert Error(fault) =
///   protocol.decode_insight("{\"v\":2,\"id\":1,\"cmd\":\"status\",\"body\":{}}")
/// assert fault.code == "bad_request"
/// ```
pub fn decode_insight(text: String) -> Result(InsightRequest, Fault) {
  use #(id, fields) <- result.try(read_envelope(text))
  use command <- result.map(
    insight_fields(fields)
    |> result.map_error(fn(reason) { Fault(Some(id), "bad_request", reason) }),
  )
  InsightRequest(id, command)
}

/// The command name of a control message whose envelope reads, or nothing when
/// the envelope, the name or the body is not one `decode` could read. The
/// daemon asks it before it decides whether a message is an Insights command,
/// so that every message that is not one keeps the answer `decode` gave it.
///
/// ## Examples
///
/// ```gleam
/// assert protocol.command_name("{\"v\":2,\"id\":1,\"cmd\":\"status\",\"body\":{}}")
///   == Some("status")
/// ```
pub fn command_name(text: String) -> Option(String) {
  let named = {
    use #(_, fields) <- result.try(
      read_envelope(text) |> result.replace_error(Nil),
    )
    use name <- result.try(
      text_field(fields, "cmd", 64) |> result.replace_error(Nil),
    )
    use body <- result.try(
      required(fields, "body") |> result.replace_error(Nil),
    )
    use _ <- result.map(object(body) |> result.replace_error(Nil))
    name
  }

  option.from_result(named)
}

/// Maps an Insights command name to its typed command.
fn insight_fields(
  fields: List(#(String, JsonValue)),
) -> Result(InsightCommand, String) {
  use name <- result.try(text_field(fields, "cmd", 64))
  use body <- result.try(required(fields, "body"))
  use fields <- result.try(object(body))

  // The command name selects which members of the body are read; a name that
  // is not one of the eight is a refusal, never a pass to another decoder.
  case name {
    "sessions.insight_heads" -> {
      use sessions <- result.try(distinct_sessions(fields, insight_heads_limit))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightHeads(sessions, epoch)
    }
    "sessions.insight_cards" -> {
      use sessions <- result.try(distinct_sessions(fields, insight_cards_limit))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightCards(sessions, epoch)
    }
    "insights.source" -> {
      use session <- result.try(attention_session(fields))
      use id <- result.try(insight_card_id(fields, "id"))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightSource(session, id, epoch)
    }
    "insights.mark" -> {
      use session <- result.try(attention_session(fields))
      use card <- result.try(insight_card_id(fields, "card"))
      use mark <- result.try(insight_mark_kind(fields))
      use view <- result.try(insight_view(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightMark(session, card, mark, view, epoch)
    }
    "insights.caught_up" -> {
      use marks <- result.try(insight_marks(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightCaughtUp(marks, epoch)
    }
    "insights.switch" -> {
      use session <- result.try(attention_session(fields))
      use change <- result.try(insight_switch_change(fields))
      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightSwitch(session, change, epoch)
    }
    "insights.delete" -> {
      use session <- result.try(attention_session(fields))

      // Only the exact confirmation word deletes; no other value is a yes.
      use Nil <- result.try(case list.key_find(fields, "confirm") {
        Ok(json.String(word)) if word == insight_delete_confirmation -> Ok(Nil)
        Ok(_) | Error(Nil) -> Error("expected confirm to be delete_insights")
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightDelete(session, epoch)
    }
    "insights.budget" -> {
      use session <- result.try(attention_session(fields))

      // One grant exists; any other word, or none, is a refusal.
      use grant <- result.try(case list.key_find(fields, "grant") {
        Ok(json.String("standard")) -> Ok(StandardGrant)
        Ok(_) | Error(Nil) -> Error("expected grant to be standard")
      })

      use epoch <- result.map(text_field(fields, "epoch", 256))
      InsightBudget(session, grant, epoch)
    }
    _ -> Error("not an insights command")
  }
}

/// A card, fact, claim, answer or brief-line id: 1 to 64 bytes of ASCII
/// letters, digits, `.`, `:` and `-`.
fn insight_card_id(
  fields: List(#(String, JsonValue)),
  key: String,
) -> Result(String, String) {
  use text <- result.try(text_field(fields, key, max_insight_id_bytes))

  // The grammar is checked on code points, so a multi-byte character is
  // refused whole rather than accepted by its byte length.
  case list.all(string.to_utf_codepoints(text), card_id_codepoint) {
    True -> Ok(text)
    False -> Error("expected an id of letters, digits, '.', ':' and '-'")
  }
}

/// Whether a code point may appear in a card id.
fn card_id_codepoint(point: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(point)
  { code >= 48 && code <= 58 }
  || { code >= 65 && code <= 90 }
  || { code >= 97 && code <= 122 }
  || code == 45
  || code == 46
}

/// The `mark` of an `insights.mark`: `useful`, `noise`, `wrong` or `clear`.
fn insight_mark_kind(
  fields: List(#(String, JsonValue)),
) -> Result(InsightMarkKind, String) {
  case list.key_find(fields, "mark") {
    Ok(json.String("useful")) -> Ok(MarkUseful)
    Ok(json.String("noise")) -> Ok(MarkNoise)
    Ok(json.String("wrong")) -> Ok(MarkWrong)
    Ok(json.String("clear")) -> Ok(MarkClear)
    Ok(_) | Error(Nil) -> Error("mark is useful, noise, wrong or clear")
  }
}

/// The `view` token of a request, under `view`.
fn insight_view(
  fields: List(#(String, JsonValue)),
) -> Result(InsightView, String) {
  use text <- result.try(text_field(fields, "view", max_insight_view_bytes))

  // A token has exactly four parts, because the nonce is hexadecimal and holds
  // no dot; any other count is damage.
  case string.split(text, ".") {
    [generation, lineage, revision, nonce] -> {
      use generation <- result.try(token_number(generation, 0, 2_147_483_647))
      use lineage <- result.try(token_number(lineage, 0, 2_147_483_647))
      use revision <- result.try(token_number(
        revision,
        1,
        9_223_372_036_854_775_807,
      ))
      use nonce <- result.map(token_nonce(nonce))
      InsightView(generation:, lineage:, revision:, nonce:)
    }
    _ -> Error("expected a view token of four parts")
  }
}

/// One decimal part of a view token: digits only, no sign, no leading zero
/// except `0` itself, within `least` and `most`.
fn token_number(text: String, least: Int, most: Int) -> Result(Int, String) {
  let digits = string.to_utf_codepoints(text)
  let plain =
    digits != []
    && list.all(digits, ascii_digit)
    && { text == "0" || !string.starts_with(text, "0") }

  // The text must be plain digits first, since `int.parse` also takes a sign.
  case plain, int.parse(text) {
    True, Ok(number) if number >= least && number <= most -> Ok(number)
    _, _ -> Error("expected a view token number in range")
  }
}

/// Whether a code point is an ASCII digit.
fn ascii_digit(point: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(point)
  code >= 48 && code <= 57
}

/// The nonce of a view token: exactly 32 lower-case hexadecimal digits.
fn token_nonce(text: String) -> Result(String, String) {
  let lower_hex = fn(point: UtfCodepoint) {
    let code = string.utf_codepoint_to_int(point)
    { code >= 48 && code <= 57 } || { code >= 97 && code <= 102 }
  }
  let points = string.to_utf_codepoints(text)

  // The nonce is compared as a string by the registry, so only the one
  // spelling the catalogue stores is accepted.
  case list.length(points) == 32 && list.all(points, lower_hex) {
    True -> Ok(text)
    False -> Error("expected a view nonce of 32 lower-case hex digits")
  }
}

/// The `marks` array of an `insights.caught_up`: 1 to 24 entries for distinct
/// sessions, refused whole rather than truncated.
fn insight_marks(
  fields: List(#(String, JsonValue)),
) -> Result(List(InsightCaughtUpMark), String) {
  // The array must be present and hold at least one entry.
  use values <- result.try(case list.key_find(fields, "marks") {
    Ok(json.Array([_, ..] as values)) -> Ok(values)
    Ok(_) | Error(Nil) -> Error("expected a nonempty marks array")
  })

  // An entry past the limit refuses the whole request.
  use Nil <- result.try(case list.drop(values, insight_heads_limit) {
    [] -> Ok(Nil)
    [_, ..] -> Error("marks names more than 24 sessions")
  })

  use marks <- result.try(list.try_map(values, insight_caught_up_mark))
  let sessions = list.map(marks, fn(mark) { mark.session })

  // One session may appear once, so the reply's two lists never name it twice.
  case list.length(list.unique(sessions)) == list.length(sessions) {
    True -> Ok(marks)
    False -> Error("marks repeats a session")
  }
}

/// One entry of the `marks` array.
fn insight_caught_up_mark(
  value: JsonValue,
) -> Result(InsightCaughtUpMark, String) {
  use fields <- result.try(object(value))
  use session <- result.try(attention_session(fields))
  use mark_to <- result.try(insight_mark_to(fields))
  use view <- result.map(insight_view(fields))
  InsightCaughtUpMark(session, mark_to, view)
}

/// The `mark_to` object: a sequence of 0 or more, a brief number of 1 or more
/// and a time.
fn insight_mark_to(
  fields: List(#(String, JsonValue)),
) -> Result(InsightMarkTo, String) {
  use value <- result.try(required(fields, "mark_to"))
  use fields <- result.try(object(value))

  // A negative sequence is a value the table would refuse.
  use seq <- result.try(case list.key_find(fields, "seq") {
    Ok(json.Int(seq)) if seq >= 0 -> Ok(seq)
    Ok(_) | Error(Nil) -> Error("expected a nonnegative seq")
  })

  // Brief numbers start at 1, as the table's check does.
  use brief <- result.try(case list.key_find(fields, "brief") {
    Ok(json.Int(brief)) if brief >= 1 -> Ok(brief)
    Ok(_) | Error(Nil) -> Error("expected a brief number of at least 1")
  })

  // The time carries no stated bound in the proposal, so only its type is
  // checked here.
  use at <- result.map(case list.key_find(fields, "at") {
    Ok(json.Int(at)) -> Ok(at)
    Ok(_) | Error(Nil) -> Error("expected an integer at")
  })

  InsightMarkTo(seq, brief, at)
}

/// The `switch` of an `insights.switch`. Only `on` carries a recipient.
fn insight_switch_change(
  fields: List(#(String, JsonValue)),
) -> Result(InsightSwitchChange, String) {
  // Turning off needs no route, so only `on` reads and checks a recipient.
  case list.key_find(fields, "switch") {
    Ok(json.String("off")) -> Ok(SwitchOff)
    Ok(json.String("on")) -> {
      use value <- result.try(required(fields, "recipient"))
      insight_recipient.of_json(value) |> result.map(SwitchOn)
    }
    Ok(_) | Error(Nil) -> Error("switch is on or off")
  }
}
