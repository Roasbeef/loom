//// Version-two routing separates daemon control from resident conversations.
////
//// Every upgrade authenticates a digest against the durable access catalogue.
//// Control requests repeat that check; membership and operation identities are
//// checked by the serialized registry. Session routing never opens a runtime.
//// The supplied conversation adapter must speak v2 and must not return before
//// its websocket process has attempted the parser reservation's transfer, or
//// the release here would race it; the legacy gateway is not an adapter.
////
//// With `loomd --ui` the router also serves the web view under `/ui`
//// (protocol-change/051): a page per session, the ticket exchange, the
//// page's socket and a fixed list of assets, and a home page that is bound
//// to no session (protocol-change/065) with the same three routes under its
//// own scope (`home_grant`, `home_socket`), and the owner's admin page, a third
//// scope with its own three routes (`admin_grant`, `admin_socket`). Without it
//// every `/ui` path is a 404 and the control `hello` does not name the view, so
//// the two v2 endpoints are the whole surface, as spec Part 1.6 says.
////
//// ## Flow
////
//// `handle` → `authenticated` → `resident_upgrade` or `control_upgrade` →
//// `control` → `dispatch` → `dispatch_class`
////
//// 1. `handle` reads the path and chooses a family: the control socket, a
////    session socket, the claim socket (`claim_route`), or `/ui` through
////    `web_view` when the daemon was started with it.
//// 2. `authenticated` asks `ready` whether the root admits attachments, reads
////    the bearer with `credential`, and has the registry authenticate its
////    digest before any socket exists.
//// 3. A session path goes to `resident_upgrade`, which resolves the resident
////    session, acquires the parser permit and hands a checked `Attachment` to
////    the supplied adapter.
//// 4. A control path goes to `control_upgrade`; each frame then runs
////    `control`, which decodes it, re-checks the root with `control_use` and
////    the credential, and calls `dispatch`.
//// 5. `dispatch` answers operation reads itself and sends every other command
////    to `dispatch_class`, one arm per command; replies leave through `send`.
//// 6. A `/ui` request takes `web_socket` for the page's socket or
////    `web_document` for the page and images, each re-checking cookie, grant
////    and credential through `page_grant`. A ticket link takes
////    `offered_exchange`, which redeems a first-party navigation at once and
////    answers any other with a confirmation (`confirm_exchange`); the
////    confirmation's press is `confirmed_exchange`, and both redeem through
////    `redeem_ticket`. The
////    home's socket and page take `home_socket` and `home_grant` instead, and
////    the admin page's take `admin_socket` and `admin_grant`. The admin page's
////    machines are read by `admin_deployment`, which makes the control
////    command's own `deployment_status` read and decodes it with the page's
////    decoder, and the other orchestrators' sessions by `heard_elsewhere`,
////    which the home shares.
//// 7. Moving a session is one function for the terminal and the pages.
////    `move_session` and `abandon_move` are what the control command for a
////    move runs with and without its abandon member, and the home's Move
////    (`moves_for`, which also reads `move_candidates_for`) and the Admin
////    page's Abandon call the same two, so the checks cannot differ.
////    `move_refusal_code` words a refusal for the control socket.

import broker/token
import client/call_feed
import client/daemon/attention_door
import client/daemon/brief_door
import client/daemon/insight_door
import client/daemon/insight_home
import client/daemon/manager
import client/daemon/profiles
import client/daemon/project_book
import client/daemon/project_host
import client/daemon/project_places
import client/daemon/project_settings_wire
import client/daemon/project_shelf
import client/daemon/project_start
import client/daemon/project_verdict
import client/daemon/protocol
import client/daemon/review_door
import client/daemon/root
import client/daemon/timeline_door
import client/daemon/ui_assets
import client/daemon/ui_http
import client/daemon/ui_login
import client/daemon/ui_origin
import client/daemon/ui_passkey
import client/daemon/ui_projects
import client/daemon/ui_relay
import client/daemon/ui_result
import client/daemon/ui_sessions
import client/daemon/upgrade_log
import client/deployment
import client/directory/deletion
import client/directory/store
import client/elsewhere
import client/evolution/store as evolution_store
import client/executors
import client/insights_settings
import client/internal/ffi_os
import client/ledger_control
import client/move_checkout
import client/orchestrators
import client/peer_mail
import client/peers
import client/pools
import client/project_lookup
import client/project_overrides
import client/project_proposal
import client/project_reactions
import client/project_records
import client/project_relay
import client/project_relay_outbox
import client/project_routines
import client/project_standing
import client/project_team
import client/remote/orchestrator_port
import client/roster.{type Roster}
import client/session_directory
import client/session_movers
import client/spawn_pairing
import core/clock
import core/ids
import core/json.{type JsonValue}
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/erlang/process
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/pair
import gleam/result
import gleam/string
import host/bootstrap
import host/build_identity
import host/claim
import host/login
import mist
import project/model as project_model
import session_view/move_candidates
import session_view/transcript_image
import simplifile
import storage/access
import storage/catalogue
import storage/domain
import storage/snapshot as storage_snapshot
import telemetry/field
import telemetry/level
import telemetry/log
import tools/project as project_tools
import web_view/attention_feed as page_attention
import web_view/elsewhere as page_elsewhere
import web_view/ending.{type Ending}
import web_view/image
import web_view/machines
import web_view/page
import web_view/placements
import web_view/review_feed
import web_view/saved_attention
import web_view/session_brief
import web_view/sessions as listed_sessions
import web_view/span_feed
import web_view/thread_send
import web_view/timeline_feed
import web_view/tool_result
import weft

/// Capabilities owned by the daemon, not supplied over the wire.
pub type Config(instance) {
  Config(
    /// Lifetime owner and admission authority.
    daemon: root.Root(instance),
    /// Projects the address-only communication endpoint from a resident.
    peer_endpoint: fn(instance) -> Option(peer_mail.Endpoint),
    /// Projects a resident's own observation of its workspace, the closure the
    /// web view's Changes tab reads (`serve.Resident.worktree`), or nothing for
    /// a resident that has none. It takes nothing from a request: the review
    /// read (`review_door`, protocol-change/123) calls it and never runs Git
    /// itself.
    worktree: fn(instance) -> Option(fn() -> Result(JsonValue, String)),
    /// Makes the send `attention.answer` delivers its prompt with
    /// (protocol-change/128). Given the registry, the caller's credential and
    /// the daemon epoch, it answers a function from a session, a strand and the
    /// prompt's text to what the session's gateway said. The daemon builds it
    /// from the same code the web view's answer uses (`ui_socket.strand_sender`),
    /// so a prompt from a native client is sent under the same binding and
    /// authority cap as one from a page. It never takes anything from a request
    /// but the three arguments of the function it returns.
    strand_send: fn(manager.Manager(instance), access.Digest, String) ->
      fn(String, String, String) -> thread_send.Answer,
    /// Captured owner domain config reference; empty explicitly selects no file.
    domain_configuration: String,
    /// The `[executors.<name>]` the owner configured, read once at startup,
    /// and in ledger mode the executors the ledger links this node to, read
    /// whenever the list is needed (`client/ledger_rows`). A creation that names
    /// an executor outside this list is refused before anything is reserved
    /// (protocol-change/078).
    executors: Roster(executors.Executor),
    /// The `[pools.<name>]` the owner configured, read once at startup. A
    /// creation that names a pool outside this list is refused before anything
    /// is reserved (protocol-change/078).
    pools: List(pools.Pool),
    /// The other orchestrators a session this daemon does not hold may live on
    /// (protocol-change/078, phase 3). It is asked only after the daemon's own
    /// catalogue missed, and only for the owner principal.
    directory: session_directory.Directory,
    /// How an owner starts handing a session to another orchestrator, and the
    /// orchestrators it may name (protocol-change/078, phase 5).
    /// `session_movers.idle()` when there are none.
    movers: session_movers.Control,
    /// How this daemon connects to the nodes of its own configuration, and what
    /// it calls itself, which `deployment.status` reads (protocol-change/085).
    /// `deployment.alone` when the daemon has no distribution.
    deployment: deployment.Reach,
    /// The membership ledger of a daemon that runs from one, which the
    /// `ledger.*` owner commands read and extend (protocol-change/086). `None`
    /// answers them `not_found`.
    ledger: Option(ledger_control.Handle),
    /// What `executors.reload` runs (protocol-change/116): reread the file the
    /// daemon started from and bring the untrusted links to match. `None` on a
    /// daemon started with no configuration file, which answers `not_found`.
    executors_reload: Option(ExecutorsReload),
    /// Fresh entropy-seeded generator for explicit creation.
    generator: fn() -> ids.Generator,
    /// A v2-only conversation adapter, responsible for transferring its permit.
    session_upgrade: fn(Request(mist.Connection), Attachment(instance)) ->
      Response(mist.ResponseData),
    /// The web view, present only when the daemon was started with `--ui`.
    ui: Option(Ui(instance)),
    /// Project mode's control, present once the daemon started its project
    /// table. `None` answers the `projects.*` commands `not_found`.
    projects: Option(project_start.Control),
    /// The Insights feed's door: the development flag and the allowance of
    /// reads (protocol-change/135). `insight_door.off()` serves nothing.
    insights: insight_door.Door,
    /// The record of every tool call, or `None` on a daemon that keeps none
    /// (protocol-change/164).
    calls: Option(ToolCalls),
  )
}

/// The record of every tool call as the control socket serves it.
pub type ToolCalls {
  ToolCalls(
    /// The id of the one principal that may read it.
    reader: String,
    /// The process that holds it.
    journal: call_feed.Feed,
  )
}

/// The web view's half of the router's configuration (protocol-change/051).
pub type Ui(instance) {
  Ui(
    /// The ticket and UI-session tables.
    sessions: ui_sessions.Sessions,
    /// The `https` origins the owner listed in `[daemon] ui_origins`, read
    /// once at startup (protocol-change/052). A request whose `Host` names one
    /// is admitted as `ui_http.Remote`; an empty list admits loopback alone.
    origins: List(ui_origin.Origin),
    /// Reads only immutable result records from the authorized resident.
    result_reader: fn(instance) -> storage_snapshot.Reader,
    /// The page's stylesheet and scripts and Lustre's client runtime, read
    /// once when the daemon started.
    assets: ui_assets.Assets,
    /// The root key every browser login is signed under and verified from
    /// (protocol-change/065, PR 8), read or drawn when the daemon started. It
    /// is held here and nowhere else: no token, log line or reply carries it.
    root_key: login.RootKey,
    /// Upgrades a checked page request to the component's socket; like
    /// `session_upgrade`, it transfers the attachment's permit. The third
    /// argument answers the page's deadline while its UI session is still
    /// live, which the socket checks with every authorization and carries onto
    /// a ticket it mints for a switch; the fourth records how the page's images
    /// are read, under the page's cookie (`ui_sessions.register_images`); the
    /// fifth is what the daemon knows of the page that opened the socket: its
    /// ceiling, which the relay caps every authorization with, its reach, which
    /// the socket carries onto every ticket the page mints and which decides
    /// whether the page may go home, its origin and its login.
    upgrade: fn(
      Request(mist.Connection),
      Attachment(instance),
      fn() -> Result(Int, Nil),
      fn(ui_sessions.Images) -> Nil,
      PageGrant,
    ) -> Response(mist.ResponseData),
    /// Upgrades a checked home request to the home component's socket
    /// (protocol-change/065). It takes the same custody of the attachment's
    /// permit, and its third and fourth arguments are the page's deadline
    /// check and what the daemon knows of the page, as for `upgrade`. The sixth
    /// records how the page's images are read, as `upgrade`'s fourth does: a
    /// relayed session's live page draws images (protocol-change/108), and no
    /// other home has any.
    home: fn(
      Request(mist.Connection),
      HomeAttachment(instance),
      fn() -> Result(Int, Nil),
      PageGrant,
      Option(Visit),
      fn(ui_sessions.Images) -> Nil,
    ) -> Response(mist.ResponseData),
    /// Upgrades a checked admin request to the admin component's socket
    /// (protocol-change/065, the fifth pull request). It takes the same custody
    /// of the attachment's permit, and its third and fourth arguments are the
    /// page's deadline check and ceiling, as for `home`. The page has no reach:
    /// it draws no way to another page.
    admin: fn(
      Request(mist.Connection),
      AdminAttachment(instance),
      fn() -> Result(Int, Nil),
      access.Role,
    ) -> Response(mist.ResponseData),
  )
}

/// The session of another orchestrator a home socket is opened to show
/// (protocol-change/094). The router has checked the grammar of both fields and
/// the server has checked that the orchestrator is configured and that the page is
/// the owner's operating page, so the upgrade is handed values that name a
/// session the daemon may ask about, not one it has verified exists: the box
/// answers that when the page reads.
pub type Visit {
  Visit(
    /// The `[orchestrators.<name>]` key.
    orchestrator: String,
    /// The session's canonical identity on that orchestrator.
    session: String,
  )
}

/// One authorized admin page, which is bound to no session and whose principal
/// is the daemon's owner. It holds what the admin socket needs to read the
/// catalogue and to ask for the owner's changes, and the daemon's own epoch,
/// which every change is fenced with.
pub type AdminAttachment(instance) {
  AdminAttachment(
    /// Current daemon lifetime identity, which the registry's dispatch checks
    /// every change against.
    epoch: String,
    /// The authenticated principal the page was opened for, whom `admin_grant`
    /// has already found to be the daemon's owner.
    principal: access.Principal,
    /// Digest for repeated authorization; never the plaintext credential.
    digest: access.Digest,
    /// Transferred to the actual WebSocket PID in that process's first
    /// handler turn, before it serves a frame.
    permit: root.Permit,
    /// The registry the page's reads and changes go to.
    registry: manager.Manager(instance),
    /// The daemon's own node name, which the admin page's sidebar names beside the
    /// product and tags every session with as the machine that runs its agent.
    machine: String,
    /// Asks the named sessions what they are doing, as the home's does
    /// (`HomeAttachment.activity`, narrowed by `session_activity`), for the admin
    /// sidebar's dots.
    activity: fn(List(String)) -> List(#(String, listed_sessions.Activity)),
    /// The daemon's own state directory, which an isolated session's fresh
    /// stores are minted under (`manager.isolate`). It is the daemon's value and
    /// never a page's.
    state_root: String,
    /// The browser login the page was opened from, when it was, which the page
    /// marks in the owner's own sign-ins. A page a `loom ui` exchange opened
    /// has none.
    login: Option(ui_sessions.Issuer),
    /// The deployment as the page's machines list draws it: the same
    /// `deployment.status` read the control command runs, with the ledger's
    /// members, for the whole deployment or for the one node a configuration key
    /// names (protocol-change/085, the addendum of 2026-10-16). It dials the
    /// nodes the daemon is configured with and nothing the page names, and waits
    /// up to the read's own deadline, so the page never calls it from its runtime
    /// (`ui_socket.admin_deployment_task`).
    deployment: fn(Option(String)) -> machines.Reading,
    /// What the other orchestrators list, for the Sessions tab of a machine's
    /// page: the first page of every configured orchestrator, as the home reads
    /// it. It blocks for up to the fan-out's deadline.
    elsewhere: fn() -> page_elsewhere.Read,
    /// Gives up the move of a session now (`abandon_move`), for the Activity
    /// tab's Abandon: the daemon's own function, closed over its configuration.
    /// It answers `NotAMember` on a daemon that is not a directory member, and
    /// the page asks it only for a move the machine's report lists.
    abandon: fn(String) -> Result(String, MoveRefusal),
  )
}

/// What the daemon knows of the page that opened a socket, which the socket
/// carries onto every ticket and every ask the page makes (protocol-change/065).
/// The daemon wrote all of it when it minted the page's ticket, and the page
/// says none of it of itself.
pub type PageGrant {
  PageGrant(
    /// What the page's UI session grants: its credential, principal, ceiling,
    /// reach and origin.
    grant: ui_sessions.Grant,
    /// The browser login the page is the browser of, when it is one: the one
    /// its exchange set, the one that resumed it, or the one the page that
    /// minted its ticket belonged to.
    login: Option(ui_sessions.Issuer),
    /// This daemon's web address as the browser reached it, which a device
    /// link and the bookmark are drawn under: `http://` and the loopback
    /// `Host`, or the listed `https` origin the request was admitted under
    /// (`ui_http.address`). It is the validated origin and not anything the
    /// page said.
    address: String,
    /// The key of the page's own address (`/ui/p/<key>/...`), which the router
    /// matched and the cookie names. A page that departs for another keyed page
    /// of its own, a relayed session's, builds the address under it.
    key: String,
  )
}

/// One authorized home page, which is bound to no session. It holds what the
/// home's socket needs to answer the page's questions about its principal
/// and nothing about any session, because there is none to resolve.
pub type HomeAttachment(instance) {
  HomeAttachment(
    /// Current daemon lifetime identity.
    epoch: String,
    /// The authenticated principal the page was opened for.
    principal: access.Principal,
    /// Digest for repeated authorization; never the plaintext credential.
    digest: access.Digest,
    /// Transferred to the actual WebSocket PID in that process's first
    /// handler turn, before it serves a frame.
    permit: root.Permit,
    /// The registry the page's reads go to.
    registry: manager.Manager(instance),
    /// Asks the named sessions what they are doing: the `sessions.activity`
    /// read (protocol-change/050) the control socket serves the owner, made on
    /// a page for the sessions its credential holds, and reduced to one
    /// report for each session that answered (`home_activity`): its activity,
    /// its last finished message and its strands' glances. It blocks for up to the read's own
    /// deadline, so the page never calls it from its runtime
    /// (`ui_socket.activity_task`).
    activity: fn(List(String)) -> List(#(String, listed_sessions.Report)),
    /// Asks the named sessions what they need from a person: the
    /// `sessions.attention` read (protocol-change/120), made for the sessions the
    /// page's credential holds, reduced to one typed row for each session that
    /// answered (`home_attention`). It blocks for up to the read's deadline, so
    /// the page never calls it from its runtime.
    attention: fn(List(String)) -> List(#(String, page_attention.Row)),
    /// The catalogue's summary rows for the named sessions the page's credential
    /// holds, saved or resident (`home_saved_attention`, protocol-change/122).
    /// One registry turn, so a page may call it from a task of its own.
    saved_attention: fn(List(String)) -> List(saved_attention.Saved),
    /// What an answer to an ask, and the closing of a find, need to reach a
    /// session as the page's credential (`attention_door`): the registry, the
    /// credential and the resident's peer endpoint. The door reads authority from
    /// the registry at each act and never from the page.
    attention_reach: attention_door.Reach(instance),
    /// One session's worktree as a review, as the page's credential may read it
    /// (`home_review`, protocol-change/123). It blocks for up to
    /// `review_door.deadline_ms` and spends the credential's workspace-read
    /// allowance, so a page runs it in a task of its own
    /// (`ui_socket.review_for`) and only for a page whose ceiling is not an
    /// observer's.
    review: fn(String) -> Result(review_feed.Review, attention_door.Refusal),
    /// One session's brief as the page's credential may read it
    /// (`home_brief`, protocol-change/125). It spends the credential's brief
    /// allowance and asks the resident's own Agency actor, so a page runs it in
    /// a task of its own.
    brief: fn(String, Int) ->
      Result(session_brief.Brief, attention_door.Refusal),
    /// One page of a session's timeline cards as the page's credential may read
    /// it (`home_timeline`, protocol-change/134). It spends the brief allowance
    /// and asks the resident's own Agency actor, so a page runs it in a task of
    /// its own.
    timeline: fn(String, Option(Int), Int) ->
      Result(timeline_feed.Feed, attention_door.Refusal),
    /// One span's lines as the page's credential may read them (`home_span`,
    /// protocol-change/134), spending the brief allowance and asking the
    /// resident's own Agency actor, so a page runs it in a task of its own.
    span: fn(String, String, Int, Int) ->
      Result(span_feed.Feed, attention_door.Refusal),
    /// The daemon's own sessions directory, which deleting a session removes
    /// the database family from (`manager.delete_session`). It is the daemon's
    /// value and never a page's, and only the owner's fresh home may reach it
    /// (`ui_socket.manage_for`).
    sessions_directory: String,
    /// The daemon's own state directory, which a typed folder may never be, lie
    /// in or contain (`new_folder.check_in`, protocol-change/074). It is the
    /// daemon's value and never a page's.
    state_root: String,
    /// Creates a session as the principal it is given, which is the control
    /// command's own `create_session` over this daemon's registry and sessions
    /// directory. It blocks for the registry's call, so the page never calls it
    /// from its runtime (`ui_socket.create_task`). The principal is the one the
    /// socket authenticated afresh at the press, and the function refuses all
    /// but the owner.
    create: fn(access.Principal, manager.Creation, domain.Scope) ->
      Result(manager.View, String),
    /// The model profile names the daemon's configuration defines, sorted, which
    /// the owner's new-session forms offer (protocol-change/076). It reads the
    /// configuration file, so it blocks briefly and a page's runtime never calls
    /// it: the home socket asks once when the page opens. A configuration the
    /// daemon cannot read has no names.
    profiles: fn() -> List(String),
    /// The model keys the same configuration defines, sorted, which the forms
    /// offer as the session's main model (protocol-change/080). It is read and
    /// bounded as `profiles` is, and a key is only a name: nothing else of a
    /// `[models.<key>]` entry is ever handed to a page.
    models: fn() -> List(String),
    /// The `[executors.<name>]` names of the daemon's configuration, in the
    /// order the configuration lists them, which the owner's page offers a form
    /// for a registered workspace on (protocol-change/078). They are the
    /// daemon's startup capture (`Config.executors`) and never reread, so unlike
    /// the profiles they cost no read. A page learns them once, when it opens,
    /// and only an owner's page that holds the creation capability is told.
    executors: List(String),
    /// The asking daemon's own node name, which the new-session form names as
    /// "this machine" beside its executors. It is the name `deployment.status`
    /// gives the asker (`Reach.self`), a configuration value and not a secret.
    machine: String,
    /// The `[pools.<name>]` names of the configuration, in the order it lists
    /// them, told to the same pages for the same reason and checked again when a
    /// creation runs (`create_session` answers `pool_unknown`). They are the
    /// daemon's startup capture and cost no read.
    pools: List(String),
    /// Reads the placements the creation panel draws as cards
    /// (protocol-change/085): the daemon connects to its executors, each bounded
    /// at one second and all at once, and answers the state of each executor and
    /// pool as the page may know it. It blocks for that time, so the page never
    /// calls it from its runtime (`ui_socket.read_task`), and it is asked each
    /// time the panel opens and not cached.
    placements: fn() -> placements.Read,
    /// Reads the sessions the daemon's other orchestrators list
    /// (protocol-change/085), for the owner's home: the first page of every
    /// configured orchestrator, or with a key and the identity a page ended with
    /// the next page of that one. It asks over the connections of the daemon's own
    /// configuration, which takes up to three seconds, so the page never calls it
    /// from its runtime (`ui_socket.read_task`). A key outside the configuration
    /// is `Unread`, and nothing is dialled for it.
    elsewhere: fn(Option(String), Option(String)) -> page_elsewhere.Read,
    /// What the owner's home may read of the daemon's projects and do with a
    /// ticket's question (protocol-change/106, the addendum on the web view), or
    /// nothing when the daemon started no project table. The reads run in tasks
    /// of the page's own (`ui_socket.read_task`), and the socket hands them to
    /// the owner's operating page alone.
    projects: Option(ui_projects.Feed),
    /// The `[orchestrators.<name>]` keys of the daemon's configuration, in order,
    /// which the owner's page draws in its Agent chip and sidebar and asks
    /// through the relay (protocol-change/094). The relay dials none the page
    /// names that is not among them.
    orchestrators: List(String),
    /// What the owner's home may ask about moving a session: which
    /// orchestrators could take it, and the move itself
    /// (protocol-change/085, the addendum on Move and Abandon). They are the
    /// control command's own functions, so a page reaches the checks the
    /// terminal does, and only an owner's fresh home may reach them
    /// (`ui_socket.manage_for`).
    moves: Moves,
    /// What the page's Insights feed asks the daemon (protocol-change/135), or
    /// nothing while the development flag is off, in which case the page is
    /// handed no capability and draws no way to the feed.
    insights: Option(insight_home.Daemon),
  )
}

/// Whose role an attachment carries.
type Role {
  /// The principal's membership role, as a terminal socket carries it.
  MembershipRole

  /// The membership role capped by a web page's ceiling and by Operator
  /// (`ui_relay.capped`).
  PageRole(ceiling: access.Role)
}

/// One authorized resident target; it cannot be retargeted by a later command.
pub type Attachment(instance) {
  Attachment(
    /// The resident value resolved with an atomic incarnation comparison.
    instance: instance,
    /// Canonical durable identity from the route.
    session_id: String,
    /// Original runtime reservation identity.
    incarnation: String,
    /// Fresh identity for this attachment, distinct from durable session identity.
    connection_id: String,
    /// Current daemon lifetime identity.
    epoch: String,
    /// Authenticated durable principal.
    principal: access.Principal,
    /// Session-scoped authority at upgrade time.
    authority: access.Authority,
    /// Digest for repeated authorization; never the plaintext credential.
    digest: access.Digest,
    /// Transferred to the actual WebSocket PID in that process's first
    /// handler turn, before it serves a frame.
    permit: root.Permit,
    /// The registry that answers every later question about this attachment.
    /// It is captured here so per-frame authorization and reader failure
    /// reach the registry directly: asking the root for its readiness first
    /// cost a round trip per frame, and a timeout on that round trip once
    /// dropped the incarnation stop a poisoned reader depends on.
    registry: manager.Manager(instance),
    /// The daemon's own node name, which a session page's sidebar and header name
    /// as the machine that runs the agent. It is the name `deployment.status`
    /// gives the asker (`Reach.self`), a configuration value and not a secret.
    machine: String,
    /// The daemon's own state directory, which making the session shareable
    /// isolates it under (`client/daemon/shareable`). It is the daemon's value
    /// and never a page's.
    state_root: String,
    /// The daemon's own sessions directory, which the sidebar's session actions
    /// pass to `ui_socket.manage_for` as the home does. Only the owner's fresh
    /// page may reach it, and only Delete, which a session page never offers,
    /// removes anything from it.
    sessions_directory: String,
    /// The session's catalogue registration, read while the route resolved
    /// the session. The web view's heading takes its name and workspace
    /// from here, so a page needs no second read of the catalogue.
    registration: catalogue.Registration,
    /// Asks the sessions what they are doing, for the page's sidebar: the same
    /// read the home makes (`home_activity`), with the page's own credential,
    /// so a member is told only about sessions they hold. It blocks for the
    /// read's deadline, so the page runs it from a task
    /// (`ui_socket.activity_task`). Each answer is the session's state and
    /// its count of asks waiting on the owner, and nothing it said.
    activity: fn(List(String)) -> List(#(String, listed_sessions.Watch)),
    /// The daemon's resident-only peer lookups, which an owner's page reads
    /// and changes its session's peer links through (`client/daemon/ui_peers`,
    /// protocol-change/077). They are the daemon's own and a page never
    /// supplies one.
    peers: peers.Directory,
    /// Configured model keys for an operator page's completion table.
    /// Read once during socket admission, outside the component runtime.
    models: fn() -> List(String),
    /// Configured profile names for the same completion table.
    profiles: fn() -> List(String),
    /// Asks the named sessions what they need from a person
    /// (`sessions.attention`, protocol-change/120), as the home's own feed read
    /// does, with the page's credential. A session page asks for its own
    /// session alone, for the rail's open asks, stuck strands and finds. It
    /// blocks for up to the read's deadline, so the page runs it from a task.
    attention: fn(List(String)) -> List(#(String, page_attention.Row)),
    /// What an answer to an ask needs to reach the session as the page's
    /// credential (`attention_door`). The door reads authority from the
    /// registry at each answer and never from the page.
    attention_reach: attention_door.Reach(instance),
    /// What the session page's Insights tab asks the daemon for this
    /// credential (protocol-change/135), or nothing while the development flag
    /// is off, in which case the page is handed no capability and draws no tab.
    insights: Option(insight_home.Daemon),
  )
}

type Signal {
  // The self-addressed message that runs the permit transfer. The control
  // socket's initializer queues it and nothing else ever sends it.
  Admit
}

type AfterReply {
  KeepServing
  DrainDaemon
}

/// Routes only the two v2 endpoint families, refusing unknown paths.
///
/// ## Examples
///
/// ```gleam
/// // mist.new(fn(request) { server.handle(config, request) })
/// ```
pub fn handle(
  config: Config(instance),
  request: Request(mist.Connection),
) -> Response(mist.ResponseData) {
  // This branch resolves request path_segments request before the operation continues.
  case request.path_segments(request) {
    ["v2", "control"] -> authenticated(config, request, None)
    ["v2", "sessions", id, "ws"] -> authenticated(config, request, Some(id))
    ["v2", "claim"] -> claim_route(config, request)
    ["v2", "projects", project, "files"] if request.method == http.Put ->
      shared_file(config, request, project_shelf.receive(_, request, project))
    ["v2", "projects", project, "files", version]
      if request.method == http.Get
    -> shared_file(config, request, project_shelf.send(_, project, version))
    [] | ["ui", ..] ->
      // This branch resolves config ui before the operation continues.
      case config.ui {
        Some(ui) -> web_view(config, ui, request)
        None -> plain(404, "unknown endpoint")
      }

    _ -> plain(404, "unknown endpoint")
  }
}

/// The web view's routes, in the order protocol-change/051 checks them: the
/// host first, then the check that belongs to the route, then the cookie and
/// the credential behind it. Every response carries the view's headers except
/// the socket's upgrade, which carries mist's.
///
/// The host check is where the page's origin is decided, once, and the
/// decision is handed to every handler below (protocol-change/052). A `Host`
/// that is neither loopback nor one of the owner's listed origins is refused
/// here, which is the DNS rebinding defence; no forwarded header is read.
fn web_view(config: Config(instance), ui: Ui(instance), request) {
  // This branch resolves ui_http page_origin request ui origins before the operation continues.
  case ui_http.page_origin(request, ui.origins) {
    Error(Nil) -> ui_http.refused(plain(403, "forbidden host"))
    Ok(origin) ->
      // This branch resolves ui_http route request before the operation continues.
      case ui_http.route(request) {
        ui_http.Socket(key, id, nonce) ->
          web_socket(config, ui, request, origin, key, id, nonce)
        ui_http.HomeSocket(key, nonce) ->
          home_socket(config, ui, request, origin, key, nonce, None)
        ui_http.RelayedSocket(key, orchestrator, session, nonce) ->
          home_socket(
            config,
            ui,
            request,
            origin,
            key,
            nonce,
            Some(Visit(orchestrator:, session:)),
          )

        // The resume page holds the one form a login's visit posts, so it is
        // served under the policy that lets that form submit to this origin.
        // Every other document, the answer to the post included, keeps
        // `form-action 'none'`.
        ui_http.LoginPage(key) ->
          ui_http.secured_for(login_page(request, key), origin, page.OwnForms)

        // The claim form is the second document that holds a form, so it is
        // served under the same policy. Its answers are secured by the handler,
        // which knows which of them draws the form again.
        ui_http.ClaimPage ->
          ui_http.secured_for(claim_page(request), origin, page.OwnForms)
        ui_http.ClaimSubmit -> claim_submit(config, ui, request, origin)

        // The passkey sign-in page (protocol-change/127) is a document that holds
        // a form, served under the same policy, and carries a challenge. The
        // registration page and its post are the owner's fresh home's; each
        // handler secures its own answers, since the page that draws the form
        // needs the policy that lets it post and a refusal does not.
        ui_http.SigninPage ->
          ui_http.secured_for(
            signin_page(ui, request, origin),
            origin,
            page.OwnForms,
          )
        ui_http.PasskeyPage(key) ->
          passkey_page(config, ui, request, origin, key)
        ui_http.PasskeySubmit(key) ->
          passkey_submit(config, ui, request, origin, key)

        // The three ticket exchanges share one path through `offered_exchange`
        // and `confirmed_exchange`, which secure their own answers because the
        // confirmation is a document that holds a form.
        ui_http.Exchange(id, ticket) ->
          offered_exchange(
            config,
            ui,
            request,
            origin,
            ui_sessions.SessionExchange(id),
            ticket,
          )
        ui_http.HomeExchange(ticket) ->
          offered_exchange(
            config,
            ui,
            request,
            origin,
            ui_sessions.HomeExchange,
            ticket,
          )
        ui_http.AdminExchange(ticket) ->
          offered_exchange(
            config,
            ui,
            request,
            origin,
            ui_sessions.AdminExchange,
            ticket,
          )
        ui_http.ConfirmedExchange(exchange) ->
          confirmed_exchange(config, ui, request, origin, exchange)

        ui_http.AdminSocket(key, nonce) ->
          admin_socket(config, ui, request, origin, key, nonce)
        route -> {
          let secured =
            ui_http.secured(
              web_document(config, ui, request, origin, route),
              origin,
            )

          // Inject specialized CSP headers for iframe assets such as Mermaid diagrams.
          case route {
            ui_http.Asset(ui_http.MermaidFrame) ->
              response.set_header(
                secured,
                "content-security-policy",
                page.mermaid_content_security_policy,
              )
            _ -> secured
          }
        }
      }
  }
}

/// The page's socket: this origin, then a nonce in the query, then the
/// page's grant under its key, then that nonce against the grant's, then the
/// same resident-session resolution a terminal's socket uses, with the
/// membership role capped by the page's ceiling.
fn web_socket(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  id: String,
  nonce: Option(String),
) {
  let checked = {
    // Verify that the request origin matches the expected web view page origin.
    use Nil <- result.try(case ui_http.origin_matches(request, origin) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden origin"))
    })

    // A socket with no nonce at all is refused before the grant is looked
    // up, so it costs the daemon no readiness, authentication or membership
    // read.
    use nonce <- result.try(
      option.to_result(nonce, Nil)
      |> result.map_error(fn(_) { plain(403, "forbidden page") }),
    )
    use #(state, page, cookie) <- result.try(page_grant(
      config,
      ui,
      request,
      origin,
      key,
      id,
    ))

    // The nonce is what the tab kept and no other port can read. It is
    // compared with the digest this UI session was given, in constant time,
    // before any resident session is resolved.
    use Nil <- result.try(case ui_sessions.admits(page, nonce) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden page"))
    })

    Ok(#(state, ui_sessions.grant(page), cookie))
  }

  // Branch on whether origin and credential admission checks succeeded.
  case checked {
    Error(response) -> ui_http.secured(response, origin)
    Ok(#(state, grant, cookie)) -> {
      let open = ui_sessions.open_until(ui.sessions, cookie, grant)
      let register = ui_sessions.register_images(ui.sessions, cookie, _)
      let seen =
        PageGrant(
          grant:,
          login: ui_sessions.login_of(ui.sessions, cookie),
          address: ui_http.address(origin),
          key:,
        )
      resident_upgrade(
        config,
        request,
        state,
        grant.credential,
        id,
        PageRole(grant.ceiling),
        fn(request, attachment) {
          ui.upgrade(request, attachment, open, register, seen)
        },
      )
    }
  }
}

/// The home's socket (protocol-change/065): the same checks as a session's
/// socket, in the same order, against a grant of the `Home` scope. There is no
/// session to resolve, so the checks end with the credential, and the upgrade
/// is handed the principal it authenticated, under an observer-class permit,
/// since the home takes only clicks and never a prompt.
fn home_socket(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  nonce: Option(String),
  visit: Option(Visit),
) {
  let checked = {
    // Verify that the request origin matches the expected web view page origin.
    use Nil <- result.try(case ui_http.origin_matches(request, origin) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden origin"))
    })

    use nonce <- result.try(
      option.to_result(nonce, Nil)
      |> result.map_error(fn(_) { plain(403, "forbidden page") }),
    )
    use #(state, page, cookie, principal) <- result.try(home_grant(
      config,
      ui,
      request,
      origin,
      key,
    ))
    use Nil <- result.try(admitted_visit(
      config,
      visit,
      principal,
      ui_sessions.grant(page).ceiling,
    ))

    // Compare provided session nonce against the registered page authorization.
    use Nil <- result.try(case ui_sessions.admits(page, nonce) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden page"))
    })

    Ok(#(state, ui_sessions.grant(page), cookie, principal))
  }

  // Branch on whether origin and credential admission checks succeeded.
  case checked {
    Error(response) -> ui_http.secured(response, origin)
    Ok(#(state, grant, cookie, principal)) ->
      home_upgrade(
        config,
        ui,
        request,
        state,
        principal,
        PageGrant(
          grant:,
          login: ui_sessions.login_of(ui.sessions, cookie),
          address: ui_http.address(origin),
          key:,
        ),
        ui_sessions.open_until(ui.sessions, cookie, grant),
        visit,
        relayed_register(ui.sessions, cookie, visit),
      )
  }
}

/// What a relayed session's page needs beyond a home's (protocol-change/094): the
/// page is the owner's operating page, and the orchestrator is one the daemon is
/// configured with. A refusal is the plain status, because nothing here is a
/// state of the person's page that a document could advise on. A page that visits
/// nothing needs nothing.
fn admitted_visit(
  config: Config(instance),
  visit: Option(Visit),
  principal: access.Principal,
  ceiling: access.Role,
) -> Result(Nil, Response(mist.ResponseData)) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case visit {
    None -> Ok(Nil)
    Some(Visit(orchestrator:, ..)) ->
      case
        principal.kind,
        ceiling,
        orchestrators.find(
          roster.rows(config.movers.orchestrators),
          orchestrator,
        )
      {
        access.OwnerPrincipal, access.Operator, Ok(_) -> Ok(Nil)
        access.OwnerPrincipal, access.Operator, Error(Nil) ->
          Error(plain(404, "unknown endpoint"))
        access.OwnerPrincipal, access.Observer, _
        | access.MemberPrincipal, _, _
        -> Error(plain(403, "forbidden page"))
      }
  }
}

/// Reserves the permit and hands the home's attachment to the upgrade, which
/// takes custody of it in the socket's process. The release here follows the
/// upgrade's own barrier exactly as `resident_upgrade`'s does.
fn home_upgrade(
  config: Config(instance),
  ui: Ui(instance),
  request,
  state: root.Ready(instance),
  principal: access.Principal,
  seen: PageGrant,
  open: fn() -> Result(Int, Nil),
  visit: Option(Visit),
  register: fn(ui_sessions.Images) -> Nil,
) {
  // This branch resolves the input state before the operation continues.
  let grant = seen.grant

  // A home takes only clicks and is held to an observer-class permit. A relayed
  // session's route may become the live page, which sends prompts through a socket
  // of the operator's size, so it is held to the operator page's permit, as a
  // local operator page is.
  let class = case visit {
    Some(_) -> root.PageOperator
    None -> root.Observer
  }

  // Either the permit is taken, or the page is refused as busy and nothing starts.
  case
    upgrade_log.timed(upgrade_log.Page, "acquire", fn() {
      root.acquire(config.daemon, class, within: 1000)
    })
  {
    Error(reason) -> {
      upgrade_log.refused(upgrade_log.Page, "acquire", reason)
      plain(503, reason)
    }
    Ok(permit) -> {
      let response =
        ui.home(
          request,
          HomeAttachment(
            epoch: state.epoch,
            principal:,
            digest: grant.credential,
            permit:,
            registry: state.registry,
            activity: home_activity(config, state.registry, grant.credential),
            attention: home_attention(config, state.registry, grant.credential),
            saved_attention: home_saved_attention(
              state.registry,
              grant.credential,
            ),
            attention_reach: attention_reach(
              config,
              state.registry,
              grant.credential,
            ),
            review: home_review(
              config,
              state.registry,
              grant.credential,
              control_reserve(config, grant.credential),
            ),
            brief: home_brief(config, state.registry, grant.credential),
            timeline: home_timeline(config, state.registry, grant.credential),
            span: home_span(config, state.registry, grant.credential),
            insights: home_insights(config, state.registry, grant.credential),
            sessions_directory: state.sessions_directory,
            state_root: state.state_root,
            create: fn(principal, request, scope) {
              create_session(
                config,
                state.registry,
                state.sessions_directory,
                principal,
                request,
                scope,
              )
            },
            profiles: fn() {
              profiles.names(config.domain_configuration)
              |> result.unwrap([])
            },
            models: fn() {
              profiles.model_keys(config.domain_configuration)
              |> result.unwrap([])
            },
            executors: list.map(roster.rows(config.executors), fn(executor) {
              executor.name
            }),
            machine: page_machine(config.deployment),
            pools: list.map(config.pools, fn(pool) { pool.name }),
            placements: fn() {
              deployment.placed(
                config.deployment,
                roster.rows(config.executors),
                config.pools,
              )
              |> deployment.for_page
              |> placements.Reported
            },
            elsewhere: fn(orchestrator, after) {
              heard_elsewhere(config, orchestrator, after)
            },
            projects: ui_projects.feed(config.projects),
            orchestrators: list.map(
              roster.rows(config.movers.orchestrators),
              fn(orchestrator) { orchestrator.name },
            ),
            moves: moves_for(config, state.registry, grant.credential),
          ),
          open,
          seen,
          visit,
          register,
        )
      root.release(config.daemon, permit)
      response
    }
  }
}

/// The admin page's socket (protocol-change/065, the fifth pull request): the
/// home's checks in the home's order, against a grant of the `Admin` scope, and
/// then one more that no other page has: the principal the credential
/// authenticates as must be the daemon's owner (`admin_grant`).
fn admin_socket(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  nonce: Option(String),
) {
  let checked = {
    // Verify that the request origin matches the expected web view page origin.
    use Nil <- result.try(case ui_http.origin_matches(request, origin) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden origin"))
    })

    use nonce <- result.try(
      option.to_result(nonce, Nil)
      |> result.map_error(fn(_) { plain(403, "forbidden page") }),
    )
    use #(state, page, cookie, principal) <- result.try(admin_grant(
      config,
      ui,
      request,
      origin,
      key,
    ))

    // Compare provided session nonce against the registered page authorization.
    use Nil <- result.try(case ui_sessions.admits(page, nonce) {
      True -> Ok(Nil)
      False -> Error(plain(403, "forbidden page"))
    })

    Ok(#(state, ui_sessions.grant(page), cookie, principal))
  }

  // Branch on whether origin and credential admission checks succeeded.
  case checked {
    Error(response) -> ui_http.secured(response, origin)
    Ok(#(state, grant, cookie, principal)) ->
      admin_upgrade(
        config,
        ui,
        request,
        state,
        principal,
        grant,
        ui_sessions.login_of(ui.sessions, cookie),
        ui_sessions.open_until(ui.sessions, cookie, grant),
      )
  }
}

/// Reserves the permit and hands the admin page's attachment to the upgrade,
/// which takes custody of it in the socket's process, as `home_upgrade` does.
fn admin_upgrade(
  config: Config(instance),
  ui: Ui(instance),
  request,
  state: root.Ready(instance),
  principal: access.Principal,
  grant: ui_sessions.Grant,
  login: Option(ui_sessions.Issuer),
  open: fn() -> Result(Int, Nil),
) {
  // Acquire an observer-class permit to bound concurrent admin page sessions.
  case
    upgrade_log.timed(upgrade_log.Page, "acquire", fn() {
      root.acquire(config.daemon, root.Observer, within: 1000)
    })
  {
    Error(reason) -> {
      upgrade_log.refused(upgrade_log.Page, "acquire", reason)
      plain(503, reason)
    }
    Ok(permit) -> {
      let response =
        ui.admin(
          request,
          AdminAttachment(
            epoch: state.epoch,
            principal:,
            digest: grant.credential,
            permit:,
            registry: state.registry,
            machine: page_machine(config.deployment),
            activity: session_activity(config, state.registry, grant.credential),
            state_root: state.state_root,
            login:,
            deployment: fn(node) { admin_deployment(config, node) },
            elsewhere: fn() { heard_elsewhere(config, None, None) },
            abandon: fn(session) {
              abandon_move(config, state.registry, session)
            },
          ),
          open,
          grant.ceiling,
        )
      root.release(config.daemon, permit)
      response
    }
  }
}

/// What the other orchestrators list, for a page that draws it: the first page of
/// each, or the page after `after` of the one `orchestrator` names. A read that
/// could not be made is `Unread`.
fn heard_elsewhere(
  config: Config(instance),
  orchestrator: Option(String),
  after: Option(String),
) -> page_elsewhere.Read {
  elsewhere.heard(
    config.deployment,
    roster.rows(config.movers.orchestrators),
    orchestrator,
    after,
  )
  |> result.map(elsewhere.for_page)
  |> result.unwrap(page_elsewhere.Unread)
}

/// The deployment read the Admin page's machines list draws, made as the
/// `deployment.status` control command makes it (`deployment_status`) and read
/// back through the page's own total decoder. A key that names nothing, a reply
/// the decoder refuses and a read that failed are all `Unread`, and the page
/// keeps what it has.
fn admin_deployment(
  config: Config(instance),
  node: Option(String),
) -> machines.Reading {
  let read = {
    use #(_, body) <- result.try(
      deployment_status(config, node) |> result.replace_error(Nil),
    )

    // Decode deployment overview or detailed node status based on query parameter.
    case node {
      None ->
        machines.decode_overview(body)
        |> result.map(machines.Heard)
        |> result.replace_error(Nil)
      Some(_) ->
        machines.decode_detail(body)
        |> result.map(machines.HeardOne)
        |> result.replace_error(Nil)
    }
  }
  result.unwrap(read, machines.Unread)
}

/// Serves static web assets, session pages, and image attachments for the web view.
fn web_document(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  route: ui_http.Route,
) {
  // This branch resolves route before the operation continues.
  case route {
    ui_http.Unknown
    | ui_http.Socket(..)
    | ui_http.HomeSocket(..)
    | ui_http.RelayedSocket(..)
    | ui_http.LoginPage(..)
    | ui_http.ClaimPage
    | ui_http.ClaimSubmit
    | ui_http.SigninPage
    | ui_http.PasskeyPage(..)
    | ui_http.PasskeySubmit(..)
    | ui_http.Exchange(..)
    | ui_http.HomeExchange(..)
    | ui_http.AdminExchange(..)
    | ui_http.ConfirmedExchange(..)
    | ui_http.AdminSocket(..) -> plain(404, "unknown endpoint")

    // The root page holds no credential and has no effect, so it asks nothing
    // of the request beyond the host check the router already made.
    ui_http.Root ->
      document(
        200,
        "text/html; charset=utf-8",
        page.root_page(ui_http.sign_in_command(origin)),
      )

    ui_http.Asset(asset) -> {
      let #(content_type, body) = ui_assets.body(ui.assets, asset)
      document(200, content_type, body)
    }

    // A keyed page is reached only by a navigation from this origin or from
    // outside any page, so no other page can put it in front of the person.
    ui_http.Page(key, id) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden navigation")
        True ->
          // This branch resolves page_grant config ui request origin key id before the operation continues.
          case page_grant(config, ui, request, origin, key, id) {
            Error(response) -> response
            Ok(_) -> document(200, "text/html; charset=utf-8", page.shell(id))
          }
      }

    // One image of the page's transcript. It is a fetch of this origin's own
    // (`navigation_allowed`), and it is answered only for a page that passes
    // every check the page itself does (`page_grant`): a live UI session under
    // this key, for this session, whose credential still authenticates and is
    // still a member. The page's component then says whether it drew an image
    // at that row and place; the bytes are the daemon's to check (`picture`).
    ui_http.Image(key, id, ref, position) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden fetch")
        True -> image_of(config, ui, request, origin, key, id, ref, position)
      }

    // One image of a relayed session's live page. It is a fetch of this origin's
    // own, answered only for the owner's operating page of a configured
    // orchestrator, from the reader the page's socket registered under its cookie.
    ui_http.RelayedImage(key, orchestrator, session, ref, position) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden fetch")
        True ->
          relayed_image_of(
            config,
            ui,
            request,
            origin,
            key,
            Visit(orchestrator:, session:),
            ref,
            position,
          )
      }

    // Every explicit result read repeats the page's current authorization and
    // resolves its immutable identity within this session, before reading bytes.
    ui_http.ResultPage(key, id, ref, index) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden fetch")
        True ->
          result_of(config, ui, request, origin, key, id, ref, Some(index))
      }

    ui_http.ResultDownload(key, id, ref) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden fetch")
        True -> result_of(config, ui, request, origin, key, id, ref, None)
      }

    // One shared file's bytes: a picture the viewer draws or a download it
    // links to. It is a fetch of this origin's own, answered only for the
    // owner's operating home page, the one page that is shown a project.
    ui_http.SharedFile(key, project, version) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden fetch")
        True -> home_file_of(config, ui, request, origin, key, project, version)
      }

    // The home page, kept to the same two rules as a session's: a navigation
    // from this origin or from outside any page, and a cookie under the key
    // that names a live page of the `Home` scope.
    ui_http.HomePage(key) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden navigation")
        True ->
          // This branch resolves home_grant config ui request origin key before the operation continues.
          case home_grant(config, ui, request, origin, key) {
            Error(response) -> response
            Ok(_) ->
              document(200, "text/html; charset=utf-8", page.home_shell())
          }
      }

    // The page of a session on another orchestrator (protocol-change/094): the
    // home's two rules, and the two more every relayed request makes: the page is
    // the owner's operating page, and the orchestrator is a configured one.
    ui_http.RelayedPage(key, orchestrator, session) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden navigation")
        True ->
          relayed_document(
            config,
            ui,
            request,
            origin,
            key,
            Visit(orchestrator:, session:),
          )
      }

    // The admin page, kept to the same two rules: a navigation from this origin
    // or from outside any page, and a cookie under the key that names a live
    // page of the `Admin` scope whose credential is still the owner's.
    ui_http.AdminPage(key) ->
      // This branch resolves ui_http navigation_allowed request before the operation continues.
      case ui_http.navigation_allowed(request) {
        False -> plain(403, "forbidden navigation")
        True ->
          // This branch resolves admin_grant config ui request origin key before the operation continues.
          case admin_grant(config, ui, request, origin, key) {
            Error(response) -> response
            Ok(_) ->
              document(200, "text/html; charset=utf-8", page.admin_shell())
          }
      }

    // A browser's visit to its bookmark: the verification, and then a home page
    // the login mints (protocol-change/065, PR 8).
    ui_http.LoginResume(key) -> login_resume(config, ui, request, origin, key)
    ui_http.SigninSubmit -> signin_submit(config, ui, request, origin)
  }
}

/// The relayed session page's document, after its navigation check: the home's
/// grant, and then the two more every relayed request makes.
fn relayed_document(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  visit: Visit,
) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case home_grant(config, ui, request, origin, key) {
    Error(response) -> response
    Ok(#(_, held, _, principal)) ->
      case
        admitted_visit(
          config,
          Some(visit),
          principal,
          ui_sessions.grant(held).ceiling,
        )
      {
        Error(response) -> response
        Ok(Nil) ->
          document(200, "text/html; charset=utf-8", page.relayed_shell())
      }
  }
}

/// The scope a relayed tab's image reader is kept under: the orchestrator and the
/// session the tab draws. Tabs of one home share a cookie, and a reader kept by
/// the cookie alone would be replaced by the newest tab's, so an older tab's images
/// would come from another tab's lane.
fn relayed_scope(visit: Visit) -> String {
  visit.orchestrator <> "/" <> visit.session
}

/// How a home socket registers its page's images: a relayed tab's under its own
/// session, and any other home's as the cookie's only reader.
fn relayed_register(
  sessions: ui_sessions.Sessions,
  cookie: String,
  visit: Option(Visit),
) -> fn(ui_sessions.Images) -> Nil {
  case visit {
    Some(visit) -> ui_sessions.register_images_for(
      sessions,
      cookie,
      relayed_scope(visit),
      _,
    )
    None -> ui_sessions.register_images(sessions, cookie, _)
  }
}

/// A relayed session's image at a row's name and position: the relayed page's
/// grant (the home's two rules and the two more every relayed request makes),
/// then the reader the page's socket registered under its cookie, and the bytes
/// are checked as a local page's are (`picture`). A page whose socket has not
/// opened has no reader and so no image.
fn relayed_image_of(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  visit: Visit,
  ref: String,
  position: Int,
) {
  let found = {
    use #(_, held, cookie, principal) <- result.try(home_grant(
      config,
      ui,
      request,
      origin,
      key,
    ))
    use Nil <- result.try(admitted_visit(
      config,
      Some(visit),
      principal,
      ui_sessions.grant(held).ceiling,
    ))
    ui_sessions.images_for(ui.sessions, cookie, relayed_scope(visit))
    |> result.map(fn(read) { picture(read(ref, position)) })
    |> result.map_error(fn(_) { plain(404, "unknown image") })
  }

  // Either way the answer is a response.
  case found {
    Ok(answer) | Error(answer) -> answer
  }
}

/// A ticket link, `GET` with the ticket in its query. A link opened from outside
/// any page (`none`) or from this origin redeems at once, as it always has. Any
/// other link, which is how a phone's camera, a QR scanner or a chat app opens
/// one (`cross-site`, or no `Sec-Fetch-Site` at all), is not redeemed and not
/// refused: it is answered with a confirmation that says what signing in will
/// do and holds one button. That keeps the exchange's defence, since another
/// page can still put the confirmation in front of the person but cannot finish
/// the exchange without the person pressing a button on this origin that names
/// what it does, and loading the confirmation spends nothing.
fn offered_exchange(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  exchange: ui_sessions.Exchange,
  ticket: String,
) {
  // This branch resolves ui_http exchange_allowed request before the operation continues.
  case ui_http.exchange_allowed(request) {
    True ->
      ui_http.secured(
        redeem_ticket(config, ui, origin, exchange, ticket),
        origin,
      )
    False -> confirm_exchange(ui, origin, exchange, ticket)
  }
}

/// The confirmation for a ticket that is still live, or the exchange's own
/// "link expired" answer for one that is not, so a dead link does not offer a
/// button that cannot work. The preview leaves the ticket in the table. The
/// document is the one answer under `OwnForms`, and like every `/ui` answer it
/// carries `Referrer-Policy: no-referrer`, so neither its stylesheet fetch nor
/// its form's post tells anyone the address that holds the ticket, and
/// `Cache-Control: no-store`, so the ticket in its body is not kept on disk.
fn confirm_exchange(
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  exchange: ui_sessions.Exchange,
  ticket: String,
) {
  // Preview ticket validity before rendering confirmation document.
  case ui_sessions.preview(ui.sessions, ticket) {
    Error(Nil) -> ui_http.secured(expired_link(exchange), origin)
    Ok(remember) -> {
      // Determine sign-in persistence notice from remember configuration.
      let staying = case remember {
        ui_sessions.Remembered -> page.StaysSignedIn
        ui_sessions.Forgotten -> page.ForThisPage
      }

      document(
        200,
        "text/html; charset=utf-8",
        page.exchange_confirmation(
          opening(exchange),
          staying,
          ui_http.address(origin),
          ticket,
        ),
      )
      |> ui_http.secured_for(origin, page.OwnForms)
    }
  }
}

/// The press on a confirmation: a `POST` to the exchange's own address, with the
/// ticket as the form's one field. It is held to the rules the login's resume
/// is: this origin's own page as the sender, so a form another page posts and a
/// program that says nothing of its origin are both refused, and a declared,
/// bounded URL-encoded body. Only then is the body read and the ticket redeemed,
/// by the same function the `GET` uses, so the cookie, its `__Secure-` name on a
/// listed origin and any login are set exactly as they would be there.
fn confirmed_exchange(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  exchange: ui_sessions.Exchange,
) {
  // Assert same-origin POST and declared form payload bounds before reading body.
  let answer = case
    ui_http.same_origin_post(request),
    ui_http.form_declared(request)
  {
    False, _ -> plain(403, "forbidden exchange")
    True, False -> plain(400, "bad request")
    True, True -> {
      let posted = {
        use body <- result.try(
          mist.read_body(request, max_body_limit: ui_http.max_form_bytes)
          |> result.replace_error(Nil),
        )
        ui_http.posted_ticket(body.body)
      }

      // Redeem ticket if posted form payload parsed successfully.
      case posted {
        Error(Nil) -> plain(400, "bad request")
        Ok(ticket) -> redeem_ticket(config, ui, origin, exchange, ticket)
      }
    }
  }

  ui_http.secured(answer, origin)
}

/// One redemption, whichever way the ticket arrived. A ticket presented at
/// another exchange than its own, another session's or another scope's, is
/// spent without a UI session. A redeemed one adds a page and leaves the
/// principal's others open (the oldest ends only at `ui_sessions.max_pages`),
/// and hands this tab the new page's key, in the cookie's path, and its nonce,
/// in the body, never in a redirect.
fn redeem_ticket(
  config: Config(instance),
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  exchange: ui_sessions.Exchange,
  ticket: String,
) {
  // This branch resolves ui_sessions redeem ui sessions ticket exchange before the operation continues.
  case ui_sessions.redeem(ui.sessions, ticket, exchange) {
    Error(ui_sessions.UnknownTicket) -> expired_link(exchange)
    Error(ui_sessions.OtherScope) ->
      // This branch resolves exchange before the operation continues.
      case exchange {
        ui_sessions.SessionExchange(_) ->
          plain(403, "ticket names another session")
        ui_sessions.HomeExchange | ui_sessions.AdminExchange ->
          plain(403, "ticket names another page")
      }

    Ok(redeemed) ->
      entered(config, ui, origin, redeemed, landing(exchange, redeemed.key))
  }
}

/// The keyed page a redeemed ticket moves the tab to.
fn landing(exchange: ui_sessions.Exchange, key: String) -> String {
  // This branch resolves exchange before the operation continues.
  case exchange {
    ui_sessions.SessionExchange(id) -> page.session_path(key, id)
    ui_sessions.HomeExchange -> page.home_path(key)
    ui_sessions.AdminExchange -> page.admin_path(key)
  }
}

/// The answer to a ticket that is not live, in the words of the page it was for.
fn expired_link(exchange: ui_sessions.Exchange) {
  // This branch resolves exchange before the operation continues.
  case exchange {
    ui_sessions.SessionExchange(id) -> refused_page(401, ending.LinkExpired, id)
    ui_sessions.HomeExchange -> refused_home(401, ending.LinkExpired)
    ui_sessions.AdminExchange -> refused_admin(401, ending.LinkExpired)
  }
}

/// What the confirmation names the exchange as.
fn opening(exchange: ui_sessions.Exchange) -> page.Opening {
  // This branch resolves exchange before the operation continues.
  case exchange {
    ui_sessions.SessionExchange(id) -> page.OpensSession(id)
    ui_sessions.HomeExchange -> page.OpensHome
    ui_sessions.AdminExchange -> page.OpensAdmin
  }
}

/// The fixed resume page, for a visit to the bookmark. It is a navigation from
/// outside any page or from this origin, as every keyed page is, and its key is
/// the shape a login key has, so no other path under `/ui/l` is a page.
fn login_page(request, key: String) {
  // This branch resolves ui_http navigation_allowed request login_key key before the operation continues.
  case ui_http.navigation_allowed(request), login_key(key) {
    False, _ -> plain(403, "forbidden navigation")
    True, False -> plain(404, "unknown endpoint")
    True, True -> document(200, "text/html; charset=utf-8", page.login_page())
  }
}

// A login key is 32 lowercase hexadecimal digits, which is what the token's `k`
// caveat holds, so a path under `/ui/l` that is not one is no login's.
fn login_key(key: String) -> Bool {
  login.is_key(key)
}

/// The resume, a `POST` to the bookmark. The checks run in the order 065 gives:
/// the host was checked by the router, then this origin's own page as the sender,
/// the form's declared size and type, a control-class parser permit (which a
/// daemon that is not serving refuses), the body, and the login itself, which is
/// verified from the cookies and the posted nonce before the catalogue is asked
/// anything. Every refusal of the login is the same `401` with a fixed document
/// that echoes nothing.
fn login_resume(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key,
) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case
    ui_http.same_origin_post(request),
    login_key(key),
    ui_http.form_declared(request)
  {
    False, _, _ -> plain(403, "forbidden sender")
    True, False, _ -> plain(404, "unknown endpoint")
    True, True, False -> plain(400, "bad request")
    True, True, True ->
      case
        upgrade_log.timed(upgrade_log.Page, "acquire", fn() {
          root.acquire(config.daemon, root.Control, within: 1000)
        })
      {
        Error(reason) -> {
          upgrade_log.refused(upgrade_log.Page, "acquire", reason)
          plain(503, "daemon not ready")
        }
        Ok(permit) -> {
          let answer = resumed_page(config, ui, request, origin, key)
          root.release(config.daemon, permit)
          answer
        }
      }
  }
}

/// Renders the HTML document following a resumed session authentication exchange.
fn resumed_page(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key,
) {
  // This branch resolves mist read_body request max_body_limit ui_http max_form_bytes before the operation continues.
  case mist.read_body(request, max_body_limit: ui_http.max_form_bytes) {
    Error(_) -> plain(400, "bad request")
    Ok(body) ->
      // This branch resolves the input state before the operation continues.

      // This branch resolves the input state before the operation continues.
      case ui_http.posted_nonce(body.body), ready(config, upgrade_log.Page) {
        Error(Nil), _ -> plain(400, "bad request")
        Ok(_), Error(_) -> plain(503, "daemon not ready")
        Ok(nonce), Ok(state) ->
          case
            ui_login.resume(
              ui.root_key,
              state.registry,
              ui_http.login_cookies(request, origin),
              key,
              nonce,
              bootstrap.system_time_ms(),
            )
          {
            Error(Nil) -> document_refused()
            Ok(resumed) -> resume_exchange(config, ui, origin, resumed)
          }
      }
  }
}

// The answer to a login that did not open, which is the same whatever the
// reason: a forged token, an altered one, a wrong key or nonce, an expired or
// revoked or unknown row.
fn document_refused() {
  document(401, "text/html; charset=utf-8", page.login_refused())
}

/// The passkey sign-in page (protocol-change/127), for a person who opens the
/// address with no login. It is a navigation from outside any page, from this
/// origin or from a link in another app, and it holds a challenge the daemon
/// issued for this visit and the relying party id of the origin it was admitted
/// under, and nothing the request said. A table that cannot issue is a daemon that is not
/// serving.
fn signin_page(ui: Ui(instance), request, origin: ui_http.PageOrigin) {
  // A challenge is issued only to a navigation, so no other page can fill the
  // table by fetching the address. A link tapped in another app is a top-level
  // navigation marked `cross-site`, which this page admits and no other does,
  // and a site that opens many windows is bounded by the challenge table, which
  // replaces only a sign-in challenge at its limit.
  case ui_http.signin_navigation_allowed(request) {
    False -> plain(403, "forbidden navigation")
    True ->
      case ui_sessions.challenge(ui.sessions, ui_sessions.SigningIn) {
        Error(Nil) -> plain(503, "daemon not ready")
        Ok(challenge) ->
          document(
            200,
            "text/html; charset=utf-8",
            page.signin_page(challenge, ui_http.rp_id(origin)),
          )
      }
  }
}

/// The passkey sign-in, a `POST` from the sign-in page (protocol-change/127). The
/// checks run in the order the resume's do: the host was checked by the router,
/// then this origin's own page as the sender, the form's declared size and type,
/// a control-class parser permit, the body, and the assertion itself, whose
/// challenge is spent before anything else is looked up. Every refusal of the
/// assertion is the same `401` with a fixed document that echoes nothing.
fn signin_submit(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
) {
  case
    ui_http.same_origin_post(request),
    ui_http.form_declared_within(request, ui_http.max_passkey_form_bytes)
  {
    False, _ -> plain(403, "forbidden sender")
    True, False -> plain(400, "bad request")
    True, True ->
      case
        upgrade_log.timed(upgrade_log.Page, "acquire", fn() {
          root.acquire(config.daemon, root.Control, within: 1000)
        })
      {
        Error(reason) -> {
          upgrade_log.refused(upgrade_log.Page, "acquire", reason)
          plain(503, "daemon not ready")
        }
        Ok(permit) -> {
          let answer = signed_in(config, ui, request, origin)
          root.release(config.daemon, permit)
          answer
        }
      }
  }
}

/// Reads the sign-in's body and answers with the home it opened or the fixed
/// refusal.
fn signed_in(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
) {
  case mist.read_body(request, max_body_limit: ui_http.max_passkey_form_bytes) {
    Error(_) -> plain(400, "bad request")
    Ok(body) ->
      case
        ui_http.posted_fields(body.body, ["id", "cdj", "ad", "sig"], []),
        ready(config, upgrade_log.Page)
      {
        Error(Nil), _ -> plain(400, "bad request")
        Ok(_), Error(_) -> plain(503, "daemon not ready")
        Ok(fields), Ok(state) ->
          case
            ui_passkey.sign_in(
              ui.root_key,
              ui.sessions,
              state.registry,
              origin,
              fields,
              bootstrap.system_time_ms(),
            )
          {
            Error(Nil) ->
              document(401, "text/html; charset=utf-8", page.signin_refused())
            Ok(opened) -> passkey_home(ui, origin, opened)
          }
      }
  }
}

/// What a passkey that verified opens: a `Home` page of the principal at
/// `Operator` ceiling and with the origin the sign-in is ruled to have
/// (`ui_sessions.passkey_origin`), opened by the login the sign-in set and
/// carried by the page so the home marks "this browser". The ticket is minted and
/// redeemed in this one request and is never seen by the browser. The response
/// is the exchange page that keeps the page's nonce and the login's, as the
/// resume's does.
fn passkey_home(
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  opened: ui_passkey.Opened,
) {
  let grant =
    ui_sessions.Grant(
      scope: ui_sessions.Home,
      credential: opened.minted.digest,
      principal: opened.principal.id,
      ceiling: access.Operator,
      reach: ui_sessions.Workspace,
      origin: ui_sessions.passkey_origin,
      remember: ui_sessions.Forgotten,
    )
  let redeemed = {
    use issued <- result.try(
      ui_sessions.mint_resumed(ui.sessions, grant, opened.minted.issuer)
      |> result.replace_error(Nil),
    )
    ui_sessions.redeem(ui.sessions, issued.ticket, ui_sessions.HomeExchange)
    |> result.replace_error(Nil)
  }

  // Branch on redemption success to hand the browser its page and its login.
  case redeemed {
    Error(Nil) -> plain(503, "daemon not ready")
    Ok(redeemed) ->
      enter_response(
        origin,
        redeemed,
        page.home_path(redeemed.key),
        Ok(option.Some(opened.minted)),
      )
  }
}

/// The registration page of an owner's fresh home (protocol-change/127): a
/// navigation, from a page whose cookie is under `key` and which may register
/// (`ui_passkey.may_register`). It holds a challenge for that principal, the
/// relying party id, the principal's opaque handle and display name, and the
/// page's key. A page that may not register is refused with one fixed `403`.
fn passkey_page(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  // Only a navigation is answered with a page that holds a challenge, so no
  // other page can fill the challenge table by fetching the address.
  let drawn = case ui_http.navigation_allowed(request) {
    False -> Error(Nil)
    True -> {
      use #(_state, _page, principal) <- result.try(registering(
        config,
        ui,
        request,
        origin,
        key,
      ))
      use challenge <- result.map(ui_sessions.challenge(
        ui.sessions,
        ui_sessions.Registering(principal.id),
      ))
      document(
        200,
        "text/html; charset=utf-8",
        page.passkey_page(
          key,
          challenge,
          ui_http.rp_id(origin),
          ui_passkey.user_handle(principal.id),
          principal.display_name,
        ),
      )
    }
  }

  // The page that draws the form needs the policy that lets it post; a refusal
  // draws none.
  case drawn {
    Ok(drawn) -> ui_http.secured_for(drawn, origin, page.OwnForms)
    Error(Nil) -> ui_http.secured(passkey_refusal(), origin)
  }
}

/// The registration's `POST`: the sender, the declared size and type, the body,
/// the page's standing and its nonce, and then the ceremony. A registration that
/// verified moves the tab back to the home with a `303`; every refusal is one
/// fixed `403` that echoes nothing.
fn passkey_submit(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  // The sender and the declared form come before the body is read, as the
  // resume's do, so an oversized or foreign post is refused unread.
  let answer = case
    ui_http.same_origin_post(request),
    ui_http.form_declared_within(request, ui_http.max_passkey_form_bytes)
  {
    False, _ -> passkey_refusal()
    True, False -> plain(400, "bad request")
    True, True -> registration_body(config, ui, request, origin, key)
  }

  ui_http.secured(answer, origin)
}

/// Reads the registration's body, which is at most `max_passkey_form_bytes`, and
/// hands the five encoded fields and the label to `registered`.
fn registration_body(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  // A body that cannot be read, or is not exactly the form's fields, is a
  // malformed request and not a refusal of the passkey.
  case mist.read_body(request, max_body_limit: ui_http.max_passkey_form_bytes) {
    Error(_) -> plain(400, "bad request")
    Ok(body) ->
      case
        ui_http.posted_fields(body.body, ["nonce", "id", "cdj", "ad", "pk"], [
          "label",
        ])
      {
        Error(Nil) -> plain(400, "bad request")
        Ok(fields) -> registered(config, ui, request, origin, key, fields)
      }
  }
}

/// The registration once its form is parsed: the page is the owner's fresh
/// operating home and the nonce is the page's, and then `ui_passkey.register`.
fn registered(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  fields,
) {
  let nonce = dict.get(fields, "nonce") |> result.unwrap("")

  // The page's standing, then its nonce, then the ceremony: each refusal is the
  // same fixed document, and a registration that verified returns to the home.
  case registering(config, ui, request, origin, key) {
    Error(Nil) -> passkey_refusal()
    Ok(#(state, page, principal)) ->
      case ui_sessions.admits(page, nonce) {
        False -> passkey_refusal()
        True -> {
          let written =
            ui_passkey.register(
              ui.sessions,
              state.registry,
              origin,
              state.epoch,
              ui_sessions.grant(page).credential,
              principal,
              fields,
              bootstrap.system_time_ms(),
            )
          registered_answer(written, key)
        }
      }
  }
}

/// The answer to a registration: back to the home it was made from, or the fixed
/// refusal.
fn registered_answer(written: Result(Nil, Nil), key: String) {
  // A `303` makes the browser fetch the home with a `GET`, whatever was posted.
  case written {
    Error(Nil) -> passkey_refusal()
    Ok(Nil) ->
      response.new(303)
      |> response.set_header("location", page.home_path(key))
      |> response.set_body(mist.Bytes(bytes_tree.new()))
  }
}

/// The page and principal behind a registration request: the cookie names a live
/// home under `key` whose credential still authenticates, and the page may
/// register (`ui_passkey.may_register`).
fn registering(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) -> Result(#(root.Ready(instance), ui_sessions.Page, access.Principal), Nil) {
  case home_grant(config, ui, request, origin, key) {
    Error(_) -> Error(Nil)
    Ok(#(state, page, _cookie, principal)) ->
      case ui_passkey.may_register(principal, ui_sessions.grant(page)) {
        True -> Ok(#(state, page, principal))
        False -> Error(Nil)
      }
  }
}

/// The one fixed answer to a registration that is refused.
fn passkey_refusal() {
  document(403, "text/html; charset=utf-8", page.passkey_refused())
}

// The fixed claim form, for a person who opens the address. It is a navigation
// from outside any page or from this origin, as the resume page is, and it
// holds nothing the request said.
/// Claim page keeps this client decision explicit for its callers.
fn claim_page(request) {
  // This branch resolves ui_http navigation_allowed request before the operation continues.
  case ui_http.navigation_allowed(request) {
    False -> plain(403, "forbidden navigation")
    True -> document(200, "text/html; charset=utf-8", page.claim_page(None))
  }
}

/// The browser claim, a `POST` from the claim form (protocol-change/065, PR 9).
/// The checks run cheapest first: the host was checked by the router, then this
/// origin's own page as the sender (the claim's one secret is typed by a person,
/// so no other page may post it on their behalf and a program that says nothing
/// of its origin is refused too), the form's declared size and type, then the
/// body, which is at most 1 KiB, and the token's shape. Only a value that is a
/// claim token takes a reservation, one per claim as `/v2/claim` takes it, so a
/// second post for a claim already in flight is refused and nothing a stranger
/// can post without a claim-shaped value costs the daemon a place. The answer to
/// a refusal that a person can correct is the form again with fixed words above
/// it, which needs the policy that lets the form post, so this handler secures
/// its own answers.
fn claim_submit(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
) {
  // This branch resolves ui_http same_origin_post request ui_http form_declared request before the operation continues.
  case ui_http.same_origin_post(request), ui_http.form_declared(request) {
    False, _ -> ui_http.secured(plain(403, "forbidden sender"), origin)
    True, False -> ui_http.secured(plain(400, "bad request"), origin)
    True, True ->
      // This branch resolves mist read_body request max_body_limit ui_http max_form_bytes before the operation continues.
      case mist.read_body(request, max_body_limit: ui_http.max_form_bytes) {
        Error(_) -> ui_http.secured(plain(400, "bad request"), origin)
        Ok(body) ->
          // This branch resolves ui_http posted_claim body body before the operation continues.
          case ui_http.posted_claim(body.body) {
            Error(Nil) -> ui_http.secured(plain(400, "bad request"), origin)
            Ok(#(typed, name)) ->
              reserve_claim(config, ui, origin, string.trim(typed), name)
          }
      }
  }
}

/// The token's shape is checked before anything is looked up or reserved, so a
/// bearer, a login or a stray word typed into the field is refused having asked
/// the daemon nothing. A token that has the shape is hashed here and dropped:
/// only its hash goes further, and nothing the person typed is written to a log
/// or drawn back.
fn reserve_claim(
  config: Config(instance),
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  typed: String,
  name: Option(String),
) {
  // Validate token shape before deriving claim hash digest.
  let hashed = case claim.validate_token(typed) {
    Ok(Nil) -> access.claim_digest(claim.digest(typed))
    Error(_) -> Error(catalogue.Invalid("not a claim token"))
  }

  // Branch on hashed claim validation result before acquiring root permit.
  case hashed {
    Error(_) -> claim_refused(origin, 400, page.NotAClaim)
    Ok(presented) ->
      // This branch resolves root acquire_claim config daemon presented within 1000 before the operation continues.
      case root.acquire_claim(config.daemon, presented, within: 1000) {
        Error(root.ClaimInFlight) -> claim_refused(origin, 409, page.ClaimBusy)
        Error(root.NotAdmitted(reason)) -> {
          upgrade_log.refused(upgrade_log.Page, "acquire", reason)
          ui_http.secured(plain(503, "daemon not ready"), origin)
        }
        Ok(permit) -> {
          let answer = redeem_claim(config, ui, origin, presented, name)
          root.release(config.daemon, permit)
          answer
        }
      }
  }
}

/// Redeems an invite claim token and establishes initial member enrollment credentials.
fn redeem_claim(
  config: Config(instance),
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  presented: access.ClaimDigest,
  name: Option(String),
) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case ready(config, upgrade_log.Page) {
    Error(_) -> ui_http.secured(plain(503, "daemon not ready"), origin)
    Ok(state) ->
      case
        ui_login.claim(
          ui.root_key,
          state.registry,
          presented,
          name,
          bootstrap.system_time_ms(),
        )
      {
        Error(refusal) -> claim_unbound(origin, refusal)
        Ok(bound) -> claim_opened(ui, origin, bound)
      }
  }
}

/// What a claim that bound opens: a `Home` page of the principal at `Operator`
/// ceiling, `Fresh` since the person was handed the claim a moment ago, and the
/// login the claim bound, attached to the page it opened so the home marks "this
/// browser". The ticket is minted and redeemed in this one request and is never
/// seen by the browser. A claim that bound and then found the table gone is
/// spent with a login nobody holds; the owner rotates, as for a lost reply.
fn claim_opened(
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  bound: ui_login.Claimed,
) {
  let grant =
    ui_sessions.Grant(
      scope: ui_sessions.Home,
      credential: bound.digest,
      principal: bound.principal.id,
      ceiling: access.Operator,
      reach: ui_sessions.Workspace,
      origin: ui_sessions.Fresh,
      remember: ui_sessions.Forgotten,
    )
  let redeemed = {
    use issued <- result.try(
      ui_sessions.mint(ui.sessions, grant) |> result.replace_error(Nil),
    )
    ui_sessions.redeem(ui.sessions, issued.ticket, ui_sessions.HomeExchange)
    |> result.replace_error(Nil)
  }

  // Branch on redemption success to establish new browser login session.
  case redeemed {
    Error(Nil) -> ui_http.secured(plain(503, "daemon not ready"), origin)
    Ok(redeemed) -> {
      ui_sessions.attach_login(
        ui.sessions,
        redeemed.cookie,
        bound.minted.issuer,
      )
      ui_http.secured(
        enter_response(
          origin,
          redeemed,
          page.home_path(redeemed.key),
          Ok(option.Some(bound.minted)),
        ),
        origin,
      )
    }
  }
}

/// A claim that bound nothing, in the words for its reason. Each is the form
/// again so the person can correct it.
fn claim_unbound(origin: ui_http.PageOrigin, refusal: manager.ClaimError) {
  // This branch resolves refusal before the operation continues.
  case refusal {
    manager.ClaimRefused(access.UnknownClaim) ->
      claim_refused(origin, 404, page.ClaimUnknown)
    manager.ClaimRefused(access.ExpiredClaim) ->
      claim_refused(origin, 410, page.ClaimExpired)
    manager.ClaimRefused(access.ConflictingClaim) ->
      claim_refused(origin, 409, page.ClaimUsed)
    manager.ClaimRefused(access.InvalidClaimName) ->
      claim_refused(origin, 400, page.NameRefused)
    manager.ClaimRefused(access.ClaimStore(_)) | manager.ClaimUnavailable ->
      claim_refused(origin, 503, page.ClaimBusy)
  }
}

/// Generates an HTTP response rendering a claim redemption refusal notification.
fn claim_refused(
  origin: ui_http.PageOrigin,
  status: Int,
  notice: page.ClaimNotice,
) {
  document(
    status,
    "text/html; charset=utf-8",
    page.claim_page(option.Some(notice)),
  )
  |> ui_http.secured_for(origin, page.OwnForms)
}

/// What a verified login mints. A login narrowed to one session mints a page of
/// that session and never a home, because a home's asks (its sign-ins, "sign out
/// everywhere", a device link) are the principal's and not the session's; any
/// other login mints a home, as a `Resumed` one. The page opens at the login's
/// ceiling and is an ordinary eight-hour page: the ticket is minted and redeemed
/// in this one request and is never seen by the browser.
fn resume_exchange(
  config: Config(instance),
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  resumed: ui_login.Resumed,
) {
  // Map login ceiling permissions to corresponding access authority level.
  let ceiling = case resumed.allowance.ceiling {
    login.Observer -> access.Observer
    login.Operator -> access.Operator
  }

  // Select target exchange scope and address for the resumed allowance.
  let #(scope, reach, exchange, address) = case resumed.allowance.session {
    option.Some(id) -> #(
      ui_sessions.Session(id),
      ui_sessions.OneSession,
      ui_sessions.SessionExchange(id),
      page.session_path(_, id),
    )
    option.None -> #(
      ui_sessions.Home,
      ui_sessions.Workspace,
      ui_sessions.HomeExchange,
      page.home_path,
    )
  }

  // Mint and redeem ticket for the target session grant.
  let grant =
    ui_sessions.Grant(
      scope:,
      credential: resumed.digest,
      principal: resumed.principal.id,
      ceiling:,
      reach:,
      origin: ui_sessions.Resumed,
      remember: ui_sessions.Forgotten,
    )
  let redeemed = {
    use issued <- result.try(
      ui_sessions.mint_resumed(ui.sessions, grant, resumed.issuer)
      |> result.replace_error(Nil),
    )
    ui_sessions.redeem(ui.sessions, issued.ticket, exchange)
    |> result.replace_error(Nil)
  }

  // Branch on resumed session ticket redemption result to navigate to destination.
  case redeemed {
    Error(Nil) -> plain(503, "daemon not ready")
    Ok(redeemed) -> entered(config, ui, origin, redeemed, address(redeemed.key))
  }
}

/// The exchange page for a redeemed ticket: the keyed address to move to and
/// the page's nonce in the body, and the cookie scoped to the page's key. An
/// exchange whose ticket was `Remembered` also sets a browser login, in the same
/// response: its token is a second cookie, scoped to the login's own key, and its
/// nonce is a second value in the body, which the enter script keeps. This is
/// the one function that builds a redeemed ticket's response, so it is the one
/// place a login is set (protocol-change/065, PR 8).
fn entered(
  config: Config(instance),
  ui: Ui(instance),
  origin: ui_http.PageOrigin,
  redeemed: ui_sessions.Redeemed,
  next: String,
) {
  // Mint persistent browser login credential when the grant requests persistence.
  let minted = case redeemed.grant.remember {
    ui_sessions.Remembered -> remembered(config, ui, redeemed)
    ui_sessions.Forgotten -> Ok(option.None)
  }

  enter_response(origin, redeemed, next, minted)
}

/// The response itself, from the redeemed ticket and the login to set with it,
/// if any. A device link exists to set a login, so one whose login cannot be set
/// (`Error`) opens no page at all. Opening it without would leave a page with no
/// login and no parent, whose own device link would then start a family of
/// thirty fresh days past the one the link came from. The browser claim reaches
/// here with the login its claim bound, so it too sets its login in the one place
/// a login is set.
fn enter_response(
  origin: ui_http.PageOrigin,
  redeemed: ui_sessions.Redeemed,
  next: String,
  minted: Result(Option(ui_login.Minted), Nil),
) {
  let page_cookie = ui_http.set_cookie(redeemed.cookie, redeemed.key, origin)

  // Branch on minted login status to issue credentials or render entry redirection.
  case minted {
    Error(Nil) -> refused_home(401, ending.LinkExpired)
    Ok(option.None) ->
      document(
        200,
        "text/html; charset=utf-8",
        page.enter(next, redeemed.nonce),
      )
      |> response.set_header("set-cookie", page_cookie)
    Ok(option.Some(login)) ->
      document(
        200,
        "text/html; charset=utf-8",
        page.enter_remembered(next, redeemed.nonce, login.key, login.nonce),
      )
      |> response.set_header(
        "set-cookie",
        ui_http.set_login_cookie(
          login.token,
          login.key,
          login.max_age_s,
          origin,
        ),
      )
      |> response.prepend_header("set-cookie", page_cookie)
  }
}

/// The login a remembered exchange sets, written to the catalogue and attached to
/// the page the exchange opened. A ticket with no issuing login is a person's
/// own `loom ui`: when the daemon is not ready or the row is refused, the page
/// still opens with none, and the person can run `loom ui` again. A ticket
/// minted under a login is a device link, which never opens without one, so the
/// same failures, and a parent whose time has run out, are an `Error`.
fn remembered(
  config: Config(instance),
  ui: Ui(instance),
  redeemed: ui_sessions.Redeemed,
) -> Result(Option(ui_login.Minted), Nil) {
  // Determine fallback when no login credential was requested.
  let none = case redeemed.login {
    option.None -> Ok(option.None)
    option.Some(_) -> Error(Nil)
  }

  // Branch on daemon readiness before registering persistent browser login.
  case ready(config, upgrade_log.Page) {
    Error(_) -> none
    Ok(state) ->
      case
        ui_login.issue(
          ui.root_key,
          state.registry,
          redeemed.grant,
          redeemed.login,
          bootstrap.system_time_ms(),
        )
      {
        Error(_) -> none
        Ok(minted) -> {
          ui_sessions.attach_login(ui.sessions, redeemed.cookie, minted.issuer)
          Ok(option.Some(minted))
        }
      }
  }
}

/// The cookie's UI session, re-authorized from scratch: it must be live, be
/// the one the path's page key names, name this session, and its minting
/// credential must still authenticate and still be a member. The answer
/// carries the readiness the socket's upgrade reuses, the UI session, and the
/// cookie, which the socket keeps checking.
///
/// A browser sends every `loom_ui` cookie whose path covers the request, and
/// a longer path sorts first, so a server on another loopback port that knows
/// the key could plant one that shadows the real cookie. Every value is
/// therefore tried, and the one whose UI session is live under this key wins;
/// a planted value names no UI session and is passed over.
fn page_grant(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  id: String,
) {
  use #(cookie, page) <- result.try(
    keyed_page(ui, request, origin, key)
    |> result.map_error(fn(_) { refused_page(401, ending.PageEnded, id) }),
  )
  let grant = ui_sessions.grant(page)

  // Verify that the retrieved grant matches the requested session scope.
  use Nil <- result.try(case grant.scope == ui_sessions.Session(id) {
    True -> Ok(Nil)
    False -> Error(refused_page(403, ending.OtherPage, id))
  })

  use state <- result.try(
    ready(config, upgrade_log.Page)
    |> result.map_error(fn(_) { refused_page(503, ending.DaemonNotReady, id) }),
  )
  use _principal <- result.try(
    asked(upgrade_log.Page, "authenticate", fn() {
      manager.authenticate(state.registry, grant.credential)
    })
    |> result.map_error(fn(_) { refused_page(401, ending.AccessRevoked, id) }),
  )
  use _authority <- result.try(
    asked(upgrade_log.Page, "session_authority", fn() {
      manager.session_authority(state.registry, grant.credential, id)
    })
    |> result.map_error(fn(_) { refused_page(403, ending.AccessRevoked, id) }),
  )
  Ok(#(state, page, cookie))
}

/// The cookie value whose UI session is live under `key`, with that session,
/// which is what both kinds of page start from. A planted value that names no
/// UI session under the key is passed over.
fn keyed_page(
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  ui_http.session_cookies(request, origin)
  |> list.find_map(fn(cookie) {
    use page <- result.try(ui_sessions.lookup(ui.sessions, cookie))

    // Confirm that the candidate session page key matches the requested route key.
    case ui_sessions.keyed(page, key) {
      True -> Ok(#(cookie, page))
      False -> Error(Nil)
    }
  })
}

/// A home page's `page_grant` (protocol-change/065): the cookie names a live
/// UI session under this key, whose scope is `Home`, and its credential still
/// authenticates. There is no session to hold a membership in, so that check
/// does not exist; what the home then shows is read with the same credential
/// digest on every refresh. The answer carries the readiness the socket's
/// upgrade reuses, the UI session, the cookie and the principal.
fn home_grant(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  use #(cookie, page) <- result.try(
    keyed_page(ui, request, origin, key)
    |> result.map_error(fn(_) { refused_home(401, ending.PageEnded) }),
  )
  let grant = ui_sessions.grant(page)

  // Verify that the grant represents a Home scope page.
  use Nil <- result.try(case grant.scope {
    ui_sessions.Home -> Ok(Nil)
    ui_sessions.Session(_) | ui_sessions.Admin ->
      Error(refused_home(403, ending.OtherPage))
  })

  use state <- result.try(
    ready(config, upgrade_log.Page)
    |> result.map_error(fn(_) { refused_home(503, ending.DaemonNotReady) }),
  )
  use principal <- result.map(
    asked(upgrade_log.Page, "authenticate", fn() {
      manager.authenticate(state.registry, grant.credential)
    })
    |> result.map_error(fn(_) { refused_home(401, ending.AccessRevoked) }),
  )
  #(state, page, cookie, principal)
}

/// The answer for one version of a shared file the owner's page asked for: the
/// home's grant, then the two checks that the page is the owner's and was
/// minted to operate, which are what let it see a project at all
/// (`ui_socket.home_projects_capability`). The bytes come from the project's own
/// store, so a version of another project is not found.
fn home_file_of(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  project: String,
  version: Int,
) {
  let found = {
    use #(_, page, _, principal) <- result.try(home_grant(
      config,
      ui,
      request,
      origin,
      key,
    ))

    // Only the owner's operating page is shown a project.
    use Nil <- result.try(case principal.kind, ui_sessions.grant(page).ceiling {
      access.OwnerPrincipal, access.Operator -> Ok(Nil)
      access.OwnerPrincipal, access.Observer
      | access.MemberPrincipal, access.Operator
      | access.MemberPrincipal, access.Observer
      -> Error(plain(403, "forbidden"))
    })

    use control <- result.map(option.to_result(
      config.projects,
      plain(404, "unknown file"),
    ))

    project_shelf.shown(control.files, project, version)
  }

  // A refusal is the answer it built.
  case found {
    Ok(answer) | Error(answer) -> answer
  }
}

/// An admin page's `page_grant`: the cookie names a live UI session under this
/// key whose scope is `Admin`, its credential still authenticates, and the
/// principal it authenticates as is the daemon's owner. The last is checked here
/// as well as when a ticket is minted, because the admin page is the one page
/// that changes who may see what, so no earlier check is trusted to stay true:
/// a credential that was the owner's when the page was opened and is not now ends
/// the page at its next request. The answer is `home_grant`'s.
fn admin_grant(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
) {
  use #(cookie, page) <- result.try(
    keyed_page(ui, request, origin, key)
    |> result.map_error(fn(_) { refused_admin(401, ending.PageEnded) }),
  )
  let grant = ui_sessions.grant(page)

  // Verify that the grant represents an Admin scope page.
  use Nil <- result.try(case grant.scope {
    ui_sessions.Admin -> Ok(Nil)
    ui_sessions.Session(_) | ui_sessions.Home ->
      Error(refused_admin(403, ending.OtherPage))
  })

  use state <- result.try(
    ready(config, upgrade_log.Page)
    |> result.map_error(fn(_) { refused_admin(503, ending.DaemonNotReady) }),
  )
  use principal <- result.try(
    asked(upgrade_log.Page, "authenticate", fn() {
      manager.authenticate(state.registry, grant.credential)
    })
    |> result.map_error(fn(_) { refused_admin(401, ending.AccessRevoked) }),
  )

  // Assert that authenticated principal is the daemon owner.
  use Nil <- result.map(case principal.kind {
    access.OwnerPrincipal -> Ok(Nil)
    access.MemberPrincipal -> Error(refused_admin(403, ending.AccessRevoked))
  })

  #(state, page, cookie, principal)
}

/// The page's image at a row's name and position, for a request that already
/// passed the fetch-site check: the page grant, then the reader the page's
/// socket registered under its cookie. A page whose socket has not opened has
/// no reader and so no image.
fn image_of(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key: String,
  id: String,
  ref: String,
  position: Int,
) {
  let found = {
    use #(_, _, cookie) <- result.try(page_grant(
      config,
      ui,
      request,
      origin,
      key,
      id,
    ))
    ui_sessions.images(ui.sessions, cookie)
    |> result.map(fn(read) { picture(read(ref, position)) })
    |> result.map_error(fn(_) { plain(404, "unknown image") })
  }

  // Branch on whether image resolution produced a valid response.
  case found {
    Ok(answer) | Error(answer) -> answer
  }
}

/// The result identity is resolved only through this session's concrete store.
/// The resident is resolved without opening or attaching another session. The
/// grant is checked again after a bounded read, so expiry while reading cannot
/// deliver result bytes after the handler's final authorization check.
fn result_of(
  config: Config(instance),
  ui: Ui(instance),
  request,
  origin: ui_http.PageOrigin,
  key,
  id,
  ref,
  index,
) {
  let found = {
    use #(ready, _, _) <- result.try(page_grant(
      config,
      ui,
      request,
      origin,
      key,
      id,
    ))
    use resident <- result.try(
      manager.resolve(ready.registry, id)
      |> result.map_error(fn(_) { plain(404, "session unavailable") }),
    )
    let reader = ui.result_reader(resident)
    use descriptor <- result.try(
      ui_result.descriptor(reader, ref)
      |> result.map_error(fn(_) { plain(404, "result unavailable") }),
    )

    // Render paginated HTML document or raw binary download according to index parameter.
    use answer <- result.try(case index {
      Some(index) -> {
        use #(text, pages) <- result.map(
          ui_result.page(reader, descriptor, index)
          |> result.map_error(fn(_) { plain(404, "result page unavailable") }),
        )
        document(
          200,
          "text/html; charset=utf-8",
          tool_result.document(text, index, pages, descriptor.byte_length),
        )
      }
      None -> {
        use bytes <- result.map(
          ui_result.download(reader, descriptor)
          |> result.map_error(fn(_) {
            plain(503, "result download unavailable")
          }),
        )
        response.new(200)
        |> response.set_header("content-type", "application/json")
        |> response.set_header(
          "content-disposition",
          "attachment; filename=\"loom-tool-result.json\"",
        )
        |> response.set_body(mist.Bytes(bytes))
      }
    })

    use _ <- result.map(page_grant(config, ui, request, origin, key, id))
    answer
  }

  // Branch on result read outcome to return rendered response or error status.
  case found {
    Ok(answer) | Error(answer) -> answer
  }
}

/// The answer for one image the page drew, or the refusal for one it did not
/// or one the daemon will not send. `image.serve` is the check: a raster type,
/// bytes that decode, at most the terminal's limit and a magic number that
/// says the declared type. The type is the served one and the response is
/// already `nosniff`, so the browser draws what was checked and nothing it
/// might sniff from the bytes.
fn picture(found: Result(transcript_image.Image, Nil)) {
  let served = {
    use held <- result.try(
      result.map_error(found, fn(_) { plain(404, "unknown image") }),
    )
    use image.Served(mime_type:, bytes:) <- result.map(
      image.serve(held)
      |> result.map_error(fn(refusal) {
        // This branch resolves refusal before the operation continues.
        case refusal {
          image.NotAnImage -> plain(415, "not a supported image")
          image.TooLarge -> plain(413, "image too large")
        }
      }),
    )
    response.new(200)
    |> response.set_header("content-type", mime_type)
    |> response.set_header("content-disposition", "inline")
    |> response.set_body(mist.Bytes(bytes_tree.from_bit_array(bytes)))
  }

  // Return the verified image response or the mapped error response.
  case served {
    Ok(answer) | Error(answer) -> answer
  }
}

/// The answer to a page request that cannot be served: the status the check
/// chose, and a document that says which ending it is and what to do, in the
/// fixed words of `web_view/ending`. The page's socket is refused by the same
/// checks and its browser reads only that the handshake failed, so the body
/// matters to a person who reloads or opens the address; a script never
/// reads it. The path's session identity is drawn only if it parses as a
/// canonical identity, because it is otherwise whatever the address said and
/// the advice would repeat it as a command to run.
fn refused_page(status: Int, reason: Ending, id: String) {
  // Parse session id safely to avoid echoing invalid input in the refusal page.
  let session = case ids.parse_session_id(id) {
    Ok(parsed) -> ids.session_id_to_string(parsed)
    Error(_) -> "<id>"
  }

  document(status, "text/html; charset=utf-8", page.refusal(reason, session))
}

// `refused_page` for the home: the same fixed documents, with the home's
// words, which name no session.
fn refused_home(status: Int, reason: Ending) {
  document(status, "text/html; charset=utf-8", page.home_refusal(reason))
}

// `refused_page` for the admin page: the same fixed documents, with its words,
// which name its fifteen minutes and the home's "Admin" button.
fn refused_admin(status: Int, reason: Ending) {
  document(status, "text/html; charset=utf-8", page.admin_refusal(reason))
}

fn document(status: Int, content_type: String, body: String) {
  response.new(status)
  |> response.set_header("content-type", content_type)
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

/// Authenticates request bearer tokens and validates root readiness before handling.
fn authenticated(config: Config(instance), request, target) {
  // A root which has fenced readiness cannot create another control or session
  // attachment, even when a previously read credential remains valid.
  let route = case target {
    None -> upgrade_log.Control
    Some(_) -> upgrade_log.Session
  }

  let ready = ready(config, route)
  let identity = {
    use state <- result.try(ready)
    use digest <- result.try(credential(request))
    use principal <- result.try(
      asked(route, "authenticate", fn() {
        manager.authenticate(state.registry, digest)
      })
      |> result.replace_error("unauthorized"),
    )
    Ok(#(state, digest, principal))
  }

  // Branch on authenticated caller identity and dispatch to control or session upgrade.
  case identity {
    Error(_) -> plain(401, "unauthorized or unavailable")
    Ok(#(state, digest, principal)) ->
      // This branch resolves target before the operation continues.
      case target {
        None -> control_upgrade(config, request, state, digest, principal)
        Some(id) ->
          resident_upgrade(
            config,
            request,
            state,
            digest,
            id,
            MembershipRole,
            config.session_upgrade,
          )
      }
  }
}

/// The bearer reader for `/v2/control` and the session attach. A credential
/// the daemon or `loom claim` draws is exactly 64 lowercase hex characters, so
/// any other presented string is refused here, before it is hashed and before
/// the catalogue is read. `access.credential_digest` is the shape check, since
/// a credential and its digest have the same 64-character shape. This narrows
/// what reaches the catalogue; the `Bearer` kind in the lookup is what decides
/// which row can match (protocol-change/065).
fn credential(request) {
  use header <- result.try(
    request.get_header(request, "authorization")
    |> result.replace_error("unauthorized"),
  )

  // This branch resolves the input state before the operation continues.
  use token <- result.try(string.drop_start(header, 7) |> nonempty)

  // Validate bearer token hex format and non-empty length before deriving digest.
  case
    string.starts_with(header, "Bearer ") && string.byte_size(header) <= 4096
  {
    False -> Error("unauthorized")
    True -> {
      use _shape <- result.try(
        access.credential_digest(token)
        |> result.replace_error("unauthorized"),
      )
      token
      |> bit_array.from_string
      |> bootstrap.sha256
      |> bit_array.base16_encode
      |> string.lowercase
      |> access.credential_digest
      |> result.replace_error("unauthorized")
    }
  }
}

/// Nonempty keeps this client decision explicit for its callers.
fn nonempty(value) {
  // This branch resolves value before the operation continues.
  case value {
    "" -> Error("unauthorized")
    _ -> Ok(value)
  }
}

/// Resolves one resident session for an authenticated upgrade and hands the
/// attachment to `upgrade`. A terminal socket carries the principal's
/// membership role; the web view's socket carries that role capped by the
/// page's ceiling and by Operator, and is admitted with that role's parser
/// permit.
fn resident_upgrade(
  config: Config(instance),
  request,
  state: root.Ready(instance),
  digest,
  id,
  role: Role,
  upgrade: fn(Request(mist.Connection), Attachment(instance)) ->
    Response(mist.ResponseData),
) {
  // Determine audit route based on membership or web view role.
  let route = case role {
    MembershipRole -> upgrade_log.Session
    PageRole(..) -> upgrade_log.Page
  }

  // Resolve metadata first, then compare the observed incarnation in one actor
  // turn. A stop/reopen between those calls must refuse this upgrade.
  let target = {
    use _ <- result.try(
      ids.parse_session_id(id) |> result.replace_error(manager.Unavailable),
    )
    use #(principal, authority) <- result.try(
      asked(route, "session_authority", fn() {
        manager.session_authority(state.registry, digest, id)
      }),
    )
    use view <- result.try(
      asked(route, "get", fn() { manager.get(state.registry, id) }),
    )
    use incarnation <- result.try(resident(route, view.status))
    use instance <- result.try(
      asked(route, "resolve_incarnation", fn() {
        manager.resolve_incarnation(state.registry, id, incarnation)
      }),
    )
    Ok(#(principal, authority, incarnation, instance, view.registration))
  }

  // Branch on session resolution to acquire permit or refuse unavailable upgrade.
  case target {
    Error(_) -> plain(409, "session unavailable")
    Ok(#(principal, membership, incarnation, instance, registration)) -> {
      // Determine effective authority level based on role and ceiling restrictions.
      let authority = case role {
        MembershipRole -> membership
        PageRole(ceiling:) -> ui_relay.capped(membership, ceiling)
      }

      // Map authority and role to connection classification for admission limits.
      let class = case authority, role {
        access.Participant(access.Observer), _ -> root.Observer
        access.Owner, MembershipRole
        | access.Participant(access.Operator), MembershipRole
        -> root.Operator
        access.Owner, PageRole(..)
        | access.Participant(access.Operator), PageRole(..)
        -> root.PageOperator
      }

      // Acquire class-based permit from root before proceeding with attachment.
      case
        upgrade_log.timed(route, "acquire", fn() {
          root.acquire(config.daemon, class, within: 1000)
        })
      {
        Error(reason) -> {
          upgrade_log.refused(route, "acquire", reason)
          plain(503, reason)
        }
        Ok(permit) -> {
          let #(connection_id, _) = ids.mint_op(config.generator())
          let response =
            upgrade(
              request,
              Attachment(
                instance:,
                session_id: id,
                incarnation:,
                connection_id: ids.op_id_to_string(connection_id),
                epoch: state.epoch,
                principal:,
                authority:,
                digest:,
                permit:,
                registry: state.registry,
                machine: page_machine(config.deployment),
                state_root: state.state_root,
                sessions_directory: state.sessions_directory,
                registration:,
                activity: session_watches(config, state.registry, digest),
                peers: peer_directory(config, state.registry),
                models: fn() {
                  profiles.model_keys(config.domain_configuration)
                  |> result.unwrap([])
                },
                profiles: fn() {
                  profiles.names(config.domain_configuration)
                  |> result.unwrap([])
                },
                attention: home_attention(config, state.registry, digest),
                attention_reach: attention_reach(config, state.registry, digest),
                insights: home_insights(config, state.registry, digest),
              ),
            )
          root.release(config.daemon, permit)
          response
        }
      }
    }
  }
}

/// A session that is not resident answers 409, which a browser reports as a
/// bare failed socket. The status is what says why, and a page whose session
/// was stopped stays refused until something opens it again.
fn resident(route: upgrade_log.Route, status) {
  // Translate manager status into incarnation identifier or refusal explanation.
  let refusal = case status {
    manager.Resident(incarnation) -> Ok(incarnation)
    manager.Reserved -> Error("session is reserved")
    manager.FailedStart(..) -> Error("session failed to start")
    manager.Saved -> Error("session is saved, not open")
    manager.Opening(_) -> Error("session is opening")
    manager.Stopping(_) -> Error("session is stopping")
    manager.RecoveryBlocked(_) -> Error("session recovery is blocked")
  }

  // Log audit failure and return unavailable status if session is not resident.
  case refusal {
    Ok(incarnation) -> Ok(incarnation)
    Error(reason) -> {
      upgrade_log.refused(route, "resident", reason)
      Error(manager.Unavailable)
    }
  }
}

/// The root's readiness, timed and, when the daemon is the one refusing,
/// written down. Every refusal here is the daemon's own: a root that is
/// starting, stopping, fenced or slow to answer.
fn ready(config: Config(instance), route: upgrade_log.Route) {
  upgrade_log.timed(route, "ready", fn() {
    root.ready(config.daemon, within: 1000)
  })
  |> result.map_error(fn(reason) {
    upgrade_log.refused(route, "ready", reason)
    reason
  })
}

/// One registry question, timed and, when the registry could not answer it,
/// written down. A credential or membership the catalogue does not hold is the
/// caller's and is passed through unrecorded.
fn asked(
  route: upgrade_log.Route,
  step: String,
  question: fn() -> Result(answer, manager.Error),
) -> Result(answer, manager.Error) {
  let answer = upgrade_log.timed(route, step, question)

  // Log internal registry refusal when operation error warrants audit.
  case answer {
    Ok(_) -> Nil
    Error(error) ->
      // This branch resolves registry_refusal error before the operation continues.
      case registry_refusal(error) {
        Some(reason) -> upgrade_log.refused(route, step, reason)
        None -> Nil
      }
  }

  answer
}

/// Translates registry manager errors into user-facing refusal descriptions.
fn registry_refusal(error: manager.Error) -> Option(String) {
  // This branch resolves error before the operation continues.
  case error {
    manager.Catalogue(catalogue.Missing) -> None
    manager.Catalogue(_) -> Some("catalogue failed")
    manager.Unavailable -> Some("registry did not answer or is stopping")
    manager.NotInitialized -> Some("session is not initialized")
    manager.SessionArchived -> Some("session is archived")
    manager.Capacity -> Some("registry is at capacity")
    manager.StaleOperation -> Some("operation was overtaken")
    manager.StartFailed(_) -> Some("session start failed")
    manager.Preparation(_) -> Some("session preparation failed")
    manager.SessionMoving(..) ->
      Some("session is moving to another orchestrator")
    manager.SessionMoved(..) ->
      Some("session was moved to another orchestrator")
    manager.SessionDeleting -> Some("session is being deleted")
  }
}

/// Upgrades inbound HTTP requests to authenticated control WebSocket connections.
fn control_upgrade(
  config: Config(instance),
  request,
  state: root.Ready(instance),
  digest,
  principal: access.Principal,
) {
  // The daemon's own build identity, read once per upgrade. It is a
  // process-wide fact that cannot change while the listener serves, so
  // there is nothing to re-read, and reading it here rather than per frame
  // keeps the hello's shape built from one value.
  let hello_identity = build_identity.current()

  // Acquire a control-class permit from root before establishing WebSocket connection.
  case root.acquire(config.daemon, root.Control, within: 1000) {
    Error(reason) -> plain(503, reason)
    Ok(permit) -> {
      // The barrier that keeps the permit's custody transfer ordered against
      // the release below. This process owns it; the websocket process signals
      // it once the transfer has been attempted.
      let settled = process.new_subject()
      let response =
        mist.websocket_with_options(
          request:,
          options: mist.WebsocketOptions(
            protocol.max_bytes,
            protocol.max_bytes,
            mist.CompressionDisabled,
          ),
          on_init: fn(_) {
            let signals = process.new_subject()

            // The permit transfer is a one second call into the root, and mist
            // allows this initializer 500 ms it does not expose, killing the
            // process and its socket when that budget is missed. So the call
            // is paid for in the first handler turn, and this self-send is
            // what makes that turn the transfer's: mist arms the socket only
            // after the initializer returns (`mist.websocket_upgrade`), so
            // `Admit` is queued ahead of any frame the peer sends.
            process.send(signals, Admit)
            #(Nil, Some(process.new_selector() |> process.select(signals)))
          },
          handler: fn(_, message, socket) {
            // Dispatch inbound WebSocket frames or control signals.
            case message {
              mist.Custom(Admit) ->
                admit(config.daemon, upgrade_log.Control, permit, settled, fn() {
                  send(
                    socket,
                    protocol.event(
                      None,
                      "hello",
                      json.Object([
                        #("protocol", json.Int(2)),
                        #("epoch", json.String(state.epoch)),
                        #("principal", json.String(principal.id)),
                        // The build this daemon is (issue #392). A client
                        // compares it against its own and reports a
                        // mismatch instead of attaching silently to a
                        // daemon a newer client cannot speak to.
                        #("build_version", json.String(hello_identity.version)),
                        #("build_commit", json.String(hello_identity.commit)),
                        #(
                          "limits",
                          json.Object([
                            #("control_bytes", json.Int(protocol.max_bytes)),
                            #(
                              "observer_bytes",
                              json.Int(root.message_limit(root.Observer)),
                            ),
                            #(
                              "operator_bytes",
                              json.Int(root.message_limit(root.Operator)),
                            ),
                            #(
                              "connections",
                              json.Int(
                                root.connection_limits(config.daemon).connections,
                              ),
                            ),
                            #(
                              "reserved_message_bytes",
                              json.Int(
                                root.connection_limits(config.daemon).reserved_message_bytes,
                              ),
                            ),
                          ]),
                        ),
                        ..hello_view(config)
                      ]),
                    ),
                  )
                })
              mist.Text(frame) -> {
                let #(reply, after) = control(config, state, digest, frame)
                let next = send(socket, reply)

                // Write the acknowledgement before root drain terminates sockets.
                case after {
                  KeepServing -> Nil
                  DrainDaemon -> root.request_shutdown(config.daemon)
                }

                next
              }
              mist.Binary(_) | mist.Closed | mist.Shutdown -> mist.stop()
            }
          },
          on_close: fn(_) { Nil },
        )

      // Hold this HTTP process until the websocket process has attempted the
      // transfer. The release below and this process's own exit would each
      // race a transfer still in flight, and a release that won would leave an
      // admitted socket refused with its accounting already freed. The reply
      // is consumed from the single process that sends it, so it orders the
      // two rather than assuming anything about two senders. On a transfer the
      // root answers promptly this waits exactly as long as the initializer
      // used to; what it no longer does is give up at 500 ms.
      case response.body {
        mist.Websocket -> {
          let _ = process.receive(settled, within: 5000)
          Nil
        }

        // No websocket process was started, so nothing will ever signal; mist
        // answers a failed start with an empty 400.
        mist.Bytes(_) | mist.Chunked | mist.File(..) | mist.ServerSentEvents ->
          Nil
      }

      root.release(config.daemon, permit)
      response
    }
  }
}

/// The `hello` names the web view only when the daemon serves it, so a
/// client can tell a daemon started with `--ui` from one that was not. When
/// the owner listed `https` origins they are named too (protocol-change/052),
/// normalized as a browser writes them, so `loom ui --device` can build a link
/// on one of them. The hello is sent only after the control endpoint has
/// authenticated the connection.
fn hello_view(config: Config(instance)) -> List(#(String, JsonValue)) {
  // Check if UI is configured to advertise the web view path and origin endpoints.
  case config.ui {
    Some(ui) -> {
      // Include configured origins list if any are specified.
      let origins = case ui.origins {
        [] -> []
        listed -> [
          #(
            "origins",
            json.Array(
              list.map(listed, fn(origin) {
                json.String(ui_origin.to_string(origin))
              }),
            ),
          ),
        ]
      }

      [#("ui", json.Object([#("path", json.String(page.prefix)), ..origins]))]
    }
    None -> []
  }
}

/// How long a `/v2/claim` socket may stay open without its one command.
const claim_idle_ms = 2000

type ClaimSignal {
  // The permit transfer, queued by the initializer ahead of any frame, as
  // `Admit` is for the control socket.
  AdmitClaim

  // The idle bound. It is armed at the upgrade and never cancelled: the
  // socket stops after answering its one command, so a fire that arrives
  // finds either a socket still waiting for that command or no socket.
  ClaimIdle
}

/// `/v2/claim` (protocol-change/053). The route redeems a claim token for the
/// credential digest the invitee's client drew, and nothing else: it carries
/// one command, `credentials.claim`, over one short-lived socket.
///
/// The upgrade's checks run in this order. The header must be exactly
/// `Bearer loomclaim_<64 hex>`; a bearer, or anything else, is 401 before the
/// daemon is asked anything. The claim row must exist and not be void, also
/// 401 otherwise. That lookup only filters: the command decides expiry and
/// binding. Then the root admits at most one reservation per claim digest, so
/// a second upgrade for the same claim is 409 while the first is open. A
/// spent claim is public from then on, sitting in a chat log, and passes the
/// filter; the per-digest bound and the idle close are what keep such a token
/// from holding control permits open.
fn claim_route(config: Config(instance), request) {
  let admitted = {
    use presented <- result.try(claim_header(request))
    use state <- result.try(
      root.ready(config.daemon, within: 1000)
      |> result.map_error(fn(_) { plain(503, "daemon unavailable") }),
    )

    // Check if the presented claim token digest is registered in the catalogue.
    use Nil <- result.try(case manager.claim_known(state.registry, presented) {
      Ok(Nil) -> Ok(Nil)
      Error(manager.Catalogue(catalogue.Missing)) ->
        Error(plain(401, "unauthorized"))
      Error(_) -> Error(plain(503, "daemon unavailable"))
    })

    Ok(#(state, presented))
  }

  // Branch on claim admission before acquiring reservation permit.
  case admitted {
    Error(response) -> response
    Ok(#(state, presented)) ->
      // This branch resolves root acquire_claim config daemon presented within 1000 before the operation continues.
      case root.acquire_claim(config.daemon, presented, within: 1000) {
        Error(root.ClaimInFlight) -> plain(409, "claim already in use")
        Error(root.NotAdmitted(reason)) -> plain(503, reason)
        Ok(permit) -> claim_socket(config, request, state, presented, permit)
      }
  }
}

/// The token is hashed here and never kept: from this line on the daemon holds
/// only the claim's digest, as it does for bearers.
fn claim_header(
  request,
) -> Result(access.ClaimDigest, Response(mist.ResponseData)) {
  let unauthorized = plain(401, "unauthorized")
  use header <- result.try(
    request.get_header(request, "authorization")
    |> result.replace_error(unauthorized),
  )

  // Extract bearer token from the authorization header.
  use token <- result.try(case string.split_once(header, "Bearer ") {
    Ok(#("", token)) -> Ok(token)
    Ok(_) | Error(Nil) -> Error(unauthorized)
  })

  use Nil <- result.try(
    claim.validate_token(token) |> result.replace_error(unauthorized),
  )
  access.claim_digest(claim.digest(token))
  |> result.replace_error(unauthorized)
}

/// Handles the WebSocket upgrade for browser claim submission and token redemption.
fn claim_socket(
  config: Config(instance),
  request,
  state: root.Ready(instance),
  presented: access.ClaimDigest,
  permit: root.Permit,
) {
  // The same custody barrier as the control socket's; see `control_upgrade`.
  let settled = process.new_subject()
  let response =
    mist.websocket_with_options(
      request:,
      options: mist.WebsocketOptions(
        protocol.max_claim_bytes,
        protocol.max_claim_bytes,
        mist.CompressionDisabled,
      ),
      on_init: fn(_) {
        let signals = process.new_subject()
        process.send(signals, AdmitClaim)
        let _idle = process.send_after(signals, claim_idle_ms, ClaimIdle)
        #(Nil, Some(process.new_selector() |> process.select(signals)))
      },
      handler: fn(_, message, socket) {
        // This branch resolves message before the operation continues.
        case message {
          mist.Custom(AdmitClaim) ->
            admit(config.daemon, upgrade_log.Claim, permit, settled, fn() {
              send(
                socket,
                protocol.event(
                  None,
                  "hello",
                  json.Object([#("protocol", json.Int(2))]),
                ),
              )
            })

          // One connection carries one command. The socket closes after the
          // reply is written, whatever the reply said.
          mist.Text(frame) -> {
            let _written = send(socket, claim_reply(state, presented, frame))
            mist.stop()
          }
          mist.Custom(ClaimIdle)
          | mist.Binary(_)
          | mist.Closed
          | mist.Shutdown -> mist.stop()
        }
      },
      on_close: fn(_) { Nil },
    )

  // Wait for permit custody transfer to complete before releasing parent reservation.
  case response.body {
    mist.Websocket -> {
      let _ = process.receive(settled, within: 5000)
      Nil
    }
    mist.Bytes(_) | mist.Chunked | mist.File(..) | mist.ServerSentEvents -> Nil
  }

  root.release(config.daemon, permit)
  response
}

/// Decodes the one command, redeems the claim in one serialized registry
/// dispatch, and encodes the answer. Refusals carry a fixed code and message
/// and never the digest the client sent.
fn claim_reply(
  state: root.Ready(instance),
  presented: access.ClaimDigest,
  frame: String,
) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case protocol.decode_claim(frame) {
    Error(fault) -> refusal(fault)
    Ok(protocol.ClaimRequest(id:, credential:, name:)) ->
      case
        manager.claim(
          state.registry,
          presented,
          credential,
          name,
          now_ms: bootstrap.system_time_ms(),
        )
      {
        Ok(claimed) ->
          protocol.event(
            Some(id),
            "credentials.claim",
            claimed_json(claimed, access.fingerprint(credential)),
          )
        Error(error) ->
          refusal(protocol.Fault(
            Some(id),
            claim_error_code(error),
            "claim refused",
          ))
      }
  }
}

/// Serializes claimed enrollment details and credential fingerprint into JSON.
fn claimed_json(claimed: access.Claimed, fingerprint: String) -> JsonValue {
  json.Object([
    #("principal_id", json.String(claimed.principal.id)),
    #("name", json.String(claimed.principal.display_name)),
    #("fingerprint", json.String(fingerprint)),
    #(
      "sessions",
      json.Array(
        list.map(claimed.memberships, fn(membership) {
          json.Object([
            #("session_id", json.String(membership.session_id)),
            #("role", json.String(role_text(membership.role))),
          ])
        }),
      ),
    ),
  ])
}

/// Role text keeps this client decision explicit for its callers.
fn role_text(role: access.Role) -> String {
  // This branch resolves role before the operation continues.
  case role {
    access.Operator -> "operator"
    access.Observer -> "observer"
  }
}

/// Translates claim failure categories into stable protocol error codes.
fn claim_error_code(error: manager.ClaimError) -> String {
  // This branch resolves error before the operation continues.
  case error {
    manager.ClaimRefused(access.UnknownClaim) -> "not_found"
    manager.ClaimRefused(access.ExpiredClaim) -> "expired"
    manager.ClaimRefused(access.ConflictingClaim) -> "conflict"
    manager.ClaimRefused(access.InvalidClaimName) -> "invalid_name"
    manager.ClaimRefused(access.ClaimStore(_)) | manager.ClaimUnavailable ->
      "unavailable"
  }
}

/// Takes the reserved permit in a socket's first handler turn and then writes
/// whatever the caller had waiting. `process.self()` is still the websocket
/// process here, so the permit's new owner and the PID the root monitors are
/// the ones the initializer would have named.
fn admit(
  daemon,
  route: upgrade_log.Route,
  permit,
  settled: process.Subject(Nil),
  then: fn() -> mist.Next(Nil, signal),
) {
  let transferred = root.transfer(daemon, permit, within: 1000)

  // Custody is decided either way now, so the waiting HTTP process is released
  // before anything is written to the socket.
  process.send(settled, Nil)

  // Verify that root custody transfer succeeded before continuing.
  case transferred {
    // A failed transfer must not leave an unaccounted active socket actor. A
    // stop from a handler turn is terminal, and the root keeps its charge
    // until the DOWN, so the refusal frees nothing here.
    Error(reason) -> {
      upgrade_log.closed_early(route, "transfer", reason)
      mist.stop()
    }
    Ok(Nil) -> then()
  }
}

/// Delivers an encoded JSON message over the control WebSocket connection.
fn send(socket, frame) {
  // This branch resolves frame before the operation continues.
  case frame {
    Error(_) -> mist.stop()
    Ok(text) ->
      // This branch resolves mist send_text_frame socket text before the operation continues.
      case mist.send_text_frame(socket, text) {
        Ok(Nil) -> mist.continue(Nil)
        Error(_) -> mist.stop()
      }
  }
}

/// Processes inbound control WebSocket frames and dispatches administrative commands.
fn control(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  frame,
) {
  // Decode the inbound control frame from its wire JSON representation.
  case protocol.decode(frame) {
    Error(fault) -> #(
      insight_or_refuse(config, state, digest, frame, fault),
      KeepServing,
    )
    Ok(request) -> {
      let outcome = {
        // Socket authentication is not a cached grant. Credential revocation
        // takes effect on the next request without waiting for reconnection.
        use current <- result.try(
          root.control_state(
            config.daemon,
            control_use(request.command),
            within: 1000,
          )
          |> result.map_error(fn(_) { control_refusal("unavailable") }),
        )
        use principal <- result.try(
          manager.authenticate(current.registry, digest)
          |> result.map_error(fn(_) { control_refusal("unauthorized") }),
        )
        dispatch(config, state, digest, principal, request.id, request.command)
      }

      // Branch on command dispatch outcome to format event response.
      case outcome {
        Ok(#(event, body)) -> {
          // Which commands drain the daemon after their acknowledgement is
          // written, enumerated for the reason `control_use` beside it is: a
          // second shutdown-shaped command must arrive with a compiler prompt
          // rather than inheriting "keep serving" from a catch-all.
          let after = case request.command {
            protocol.Shutdown(_) -> DrainDaemon
            protocol.DirectoryStatus -> KeepServing
            protocol.DeploymentStatus(_) -> KeepServing
            protocol.SessionsElsewhere(..) -> KeepServing
            protocol.LedgerAppend(..)
            | protocol.LedgerEntries(..)
            | protocol.LedgerStatus
            | protocol.LedgerHoldings -> KeepServing
            protocol.ReloadExecutors -> KeepServing
            protocol.InspectPeers(..)
            | protocol.LinkPeers(..)
            | protocol.UnlinkPeers(..)
            | protocol.SendPeer(..)
            | protocol.Status
            | protocol.ListPrincipals(_)
            | protocol.PrincipalMemberships(..)
            | protocol.CredentialSignins(..)
            | protocol.RevokeLogin(..)
            | protocol.RenamePrincipal(..)
            | protocol.SessionMembers(..)
            | protocol.UiLink(..)
            | protocol.DeviceLink(..)
            | protocol.ListSessions(..)
            | protocol.CreateProject(..)
            | protocol.ListProjects(..)
            | protocol.GetProject(..)
            | protocol.UpdateProject(..)
            | protocol.ArchiveProject(..)
            | protocol.RestoreProject(..)
            | protocol.AddProjectSession(..)
            | protocol.RemoveProjectSession(..)
            | protocol.ProjectBoard(..)
            | protocol.ProjectConversation(..)
            | protocol.ProjectTeams(..)
            | protocol.PostToProject(..)
            | protocol.ReactInProject(..)
            | protocol.RelayToProject(..)
            | protocol.ReadRelayOutbox(..)
            | protocol.ReadToolCalls(..)
            | protocol.ReportRelayOutcome(..)
            | protocol.BringTeam(..)
            | protocol.EndTeam(..)
            | protocol.StopTicket(..)
            | protocol.ProjectTicket(..)
            | protocol.AnswerQuestion(..)
            | protocol.CloseTicket(..)
            | protocol.RetryTicket(..)
            | protocol.RecheckTicket(..)
            | protocol.ProjectSettings(..)
            | protocol.SetProjectSettings(..)
            | protocol.ProposeProject(..)
            | protocol.RequeueTrigger(..)
            | protocol.SetProjectMode(..)
            | protocol.LabelTrigger(..)
            | protocol.ProjectLabels(..)
            | protocol.RunProjectVerdict(..)
            | protocol.PublishTicket(..)
            | protocol.LandTicket(..)
            | protocol.SettleReply(..)
            | protocol.DropNote(..)
            | protocol.ProjectReminders(..)
            | protocol.SetReminder(..)
            | protocol.DropReminder(..)
            | protocol.ProjectRoutines(..)
            | protocol.ProjectLookups(..)
            | protocol.AcceptLookup(..)
            | protocol.ProjectRoutine(..)
            | protocol.CreateRoutine(..)
            | protocol.SettleRoutine(..)
            | protocol.DropRoutine(..)
            | protocol.SettleProposal(..)
            | protocol.ProjectFiles(..)
            | protocol.ProjectFileVersions(..)
            | protocol.PinProjectFile(..)
            | protocol.RemoveProjectFile(..)
            | protocol.RestoreProjectFile(..)
            | protocol.ClearProjectFileHistory(..)
            | protocol.SessionActivity(..)
            | protocol.SessionAttention(..)
            | protocol.SavedAttention(..)
            | protocol.ReadAttention(..)
            | protocol.ReadApprovals(..)
            | protocol.SessionBrief(..)
            | protocol.SessionTimeline(..)
            | protocol.SessionSpan(..)
            | protocol.ReviewSession(..)
            | protocol.CloseFind(..)
            | protocol.DismissStuck(..)
            | protocol.AnswerAsk(..)
            | protocol.ListArchivedSessions(..)
            | protocol.ArchiveSession(..)
            | protocol.RestoreSession(..)
            | protocol.GetSession(_)
            | protocol.WorkspaceDefault(_)
            | protocol.GetOperation(..)
            | protocol.SetDefault(..)
            | protocol.RenameSession(..)
            | protocol.IsolateSession(..)
            | protocol.Invite(..)
            | protocol.SetRole(..)
            | protocol.RevokeMembership(..)
            | protocol.RotateCredential(..)
            | protocol.RevokeCredentials(..)
            | protocol.CreateSession(..)
            | protocol.OpenSession(..)
            | protocol.StopSession(..)
            | protocol.MoveSession(..)
            | protocol.AbandonMove(..)
            | protocol.DeleteSession(..) -> KeepServing
          }

          #(protocol.event(Some(request.id), event, body), after)
        }
        Error(Refused(code:, message:, detail:)) -> #(
          refusal_with(protocol.Fault(Some(request.id), code, message), detail),
          KeepServing,
        )
      }
    }
  }
}

/// Answers a control message that `protocol.decode` refused. The Insights door
/// takes the messages that are its own under the flag (`insight_door.route`),
/// and every other message keeps the refusal `decode` gave it, so a daemon
/// with the flag off answers every command it did not answer before exactly as
/// it did.
fn insight_or_refuse(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  frame: String,
  fault: protocol.Fault,
) -> Result(String, protocol.Fault) {
  // The order of checks is 135's: decode, epoch, the flag, authority, the work.
  case insight_door.route(config.insights, frame) {
    insight_door.Unsupported -> refusal(fault)
    insight_door.Malformed(fault: shape) -> refusal(shape)
    insight_door.Disabled(id:, epoch: supplied) ->
      insight_reply(id, {
        use Nil <- result.try(
          epoch(state, supplied) |> result.map_error(control_refusal),
        )
        Error(attention_refusal(insight_door.disabled()))
      })
    insight_door.ReadHeads(id:, sessions:, epoch: supplied) ->
      insight_reply(id, {
        insight_command(
          config,
          state,
          digest,
          supplied,
          id,
          "sessions.insight_heads",
          root.ControlRead,
          insight_door.heads(
            config.insights,
            state.registry,
            digest,
            _,
            sessions,
          ),
        )
      })
    insight_door.ReadCards(id:, sessions:, epoch: supplied) ->
      insight_reply(id, {
        insight_command(
          config,
          state,
          digest,
          supplied,
          id,
          "sessions.insight_cards",
          root.ControlRead,
          insight_door.cards(
            config.insights,
            state.registry,
            digest,
            _,
            sessions,
          ),
        )
      })
    insight_door.SetMark(id:, session:, card:, mark:, view:, epoch: supplied) ->
      insight_reply(id, {
        insight_command(
          config,
          state,
          digest,
          supplied,
          id,
          "insights.mark",
          root.ControlMutation,
          insight_door.set_mark(
            config.insights,
            state.registry,
            digest,
            _,
            session,
            card,
            mark,
            view,
          ),
        )
      })
    insight_door.CatchUp(id:, marks:, epoch: supplied) ->
      insight_reply(id, {
        insight_command(
          config,
          state,
          digest,
          supplied,
          id,
          "insights.caught_up",
          root.ControlMutation,
          insight_door.caught_up(
            config.insights,
            state.registry,
            digest,
            _,
            marks,
          ),
        )
      })
    insight_door.ReadSource(id:, session:, source:, epoch: supplied) ->
      insight_reply(id, {
        insight_command(
          config,
          state,
          digest,
          supplied,
          id,
          "insights.source",
          root.ControlRead,
          fn(_principal) {
            insight_door.source(
              config.insights,
              state.registry,
              digest,
              session,
              source,
            )
          },
        )
      })
    insight_door.ChangeSwitch(id:, session:, change:, epoch: supplied) ->
      insight_reply(
        id,
        insight_switch(config, state, digest, session, change, supplied),
      )
    insight_door.EraseInsights(id:, session:, epoch: supplied) ->
      insight_reply(
        id,
        insight_owned(config, state, digest, supplied, "insights.delete", fn() {
          insight_door.erased(config.insights, state.registry, digest, session)
        }),
      )
  }
}

/// Applies the owner's `insights.switch`. It writes a session's store, so it
/// needs the daemon to be accepting changes, as every mutation does.
fn insight_switch(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  session: String,
  change: protocol.InsightSwitchChange,
  supplied: String,
) -> Result(#(String, JsonValue), Refused) {
  insight_owned(config, state, digest, supplied, "insights.switch", fn() {
    insight_door.switched(
      config.insights,
      state.registry,
      digest,
      session,
      change,
    )
  })
}

/// Runs an owner's command that writes a session's store: the daemon must be
/// accepting changes, the credential must be known and the epoch current
/// before `work` runs. Its refusal keeps whatever detail it carries.
fn insight_owned(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  supplied: String,
  event: String,
  work: fn() -> Result(JsonValue, insight_door.SwitchRefusal),
) -> Result(#(String, JsonValue), Refused) {
  use current <- result.try(
    root.control_state(config.daemon, root.ControlMutation, within: 1000)
    |> result.map_error(fn(_) { control_refusal("unavailable") }),
  )
  use _principal <- result.try(
    manager.authenticate(current.registry, digest)
    |> result.map_error(fn(_) { control_refusal("unauthorized") }),
  )
  use Nil <- result.try(
    epoch(state, supplied) |> result.map_error(control_refusal),
  )
  use body <- result.map(
    work()
    |> result.map_error(fn(refused) {
      Refused(..attention_refusal(refused.refusal), detail: refused.detail)
    }),
  )

  #(event, body)
}

/// What a home page's Insights feed asks the daemon for one credential, or
/// nothing while the flag is off. Each function authenticates the credential
/// when it runs and goes through the door the control socket goes through, so a
/// read spends the credential's reads and authority is the registry's. A mark
/// needs the daemon to be accepting mutations, as the socket's does.
///
/// ## Examples
///
/// ```gleam
/// // server.home_insights(config, registry, digest)
/// ```
@internal
pub fn home_insights(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> Option(insight_home.Daemon) {
  case insight_door.development(config.insights) {
    insights_settings.DevelopmentOff -> None
    insights_settings.DevelopmentOn ->
      Some(insight_daemon(config, registry, digest))
  }
}

/// The functions of a home page's feed over the door.
fn insight_daemon(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> insight_home.Daemon {
  let door = config.insights
  let read = fn(work) { insight_page(registry, digest, work) }
  let write = fn(work) {
    insight_writing(config, fn() { insight_page(registry, digest, work) })
  }

  insight_home.Daemon(
    doing: fn(ids) { home_doing(config, registry, digest, ids) },
    heads: fn(ids) { read(insight_door.heads(door, registry, digest, _, ids)) },
    cards: fn(ids) { read(insight_door.cards(door, registry, digest, _, ids)) },
    place: fn() { insight_door.reserve_page_mark(door, digest) },
    source: fn(session, card) {
      read(fn(_) { insight_door.source(door, registry, digest, session, card) })
    },
    mark: fn(session, card, kind, view) {
      write(insight_door.set_mark(
        door,
        registry,
        digest,
        _,
        session,
        card,
        kind,
        view,
      ))
    },
    caught_up: fn(marks) {
      write(insight_door.caught_up(door, registry, digest, _, marks))
    },
    switch: fn(session, change) {
      insight_switching(config, registry, digest, session, change)
    },
    erase: fn(session) { insight_erasing(config, registry, digest, session) },
  )
}

/// The owner's switch for a home or session page's credential. It writes a
/// session's store, so it needs the daemon to be accepting changes, as the
/// control socket's `insights.switch` does, and the door checks the owner.
fn insight_switching(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
  change: protocol.InsightSwitchChange,
) -> Result(JsonValue, insight_door.SwitchRefusal) {
  insight_page_writing(config, registry, digest, fn() {
    insight_door.switched(config.insights, registry, digest, session, change)
  })
}

/// The owner's deletion of a session's insights for a session page's
/// credential, under the same conditions as the switch: the daemon must be
/// accepting changes and the credential must authenticate, and the door checks
/// the owner.
fn insight_erasing(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  session: String,
) -> Result(JsonValue, insight_door.SwitchRefusal) {
  insight_page_writing(config, registry, digest, fn() {
    insight_door.erased(config.insights, registry, digest, session)
  })
}

/// Runs an owner's write for a page's credential once the daemon accepts
/// changes and the credential authenticates. A refusal here carries no detail.
fn insight_page_writing(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  work: fn() -> Result(JsonValue, insight_door.SwitchRefusal),
) -> Result(JsonValue, insight_door.SwitchRefusal) {
  let refused = fn(code, words) {
    insight_door.SwitchRefusal(attention_door.Refusal(code, words), [])
  }
  use _ <- result.try(
    root.control_state(config.daemon, root.ControlMutation, within: 1000)
    |> result.map_error(fn(_) {
      refused("unavailable", insight_door.unstored_words)
    }),
  )
  use _ <- result.try(
    manager.authenticate(registry, digest)
    |> result.map_error(fn(_) {
      refused("unauthorized", "This page may not switch insights.")
    }),
  )

  work()
}

/// Runs a door call for the principal the credential authenticates as now.
fn insight_page(
  registry: manager.Manager(instance),
  digest: access.Digest,
  work: fn(access.Principal) -> Result(JsonValue, attention_door.Refusal),
) -> Result(JsonValue, attention_door.Refusal) {
  use principal <- result.try(
    manager.authenticate(registry, digest)
    |> result.replace_error(attention_door.Refusal(
      "unauthorized",
      "This page may not read insights.",
    )),
  )

  work(principal)
}

/// Runs a write only while the daemon accepts mutations.
fn insight_writing(
  config: Config(instance),
  work: fn() -> Result(JsonValue, attention_door.Refusal),
) -> Result(JsonValue, attention_door.Refusal) {
  use _ <- result.try(
    root.control_state(config.daemon, root.ControlMutation, within: 1000)
    |> result.replace_error(attention_door.Refusal(
      "unavailable",
      insight_door.unstored_words,
    )),
  )

  work()
}

/// What the running sessions among `ids` that the credential holds are doing,
/// with each row's count of pending approvals, which `listed_sessions.Report`
/// does not keep. It asks at most `protocol.activity_limit` sessions.
fn home_doing(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  ids: List(String),
) -> List(#(String, listed_sessions.Report, Int)) {
  let asked = list.take(ids, protocol.activity_limit)

  activity(config, registry, held(registry, digest, asked))
  |> list.filter_map(fn(row) {
    use #(id, report) <- result.map(report_of(row))
    #(id, report, approvals_of(row))
  })
}

/// The pending approvals a row of the activity read counts. A row with no count,
/// or one that is not a whole non-negative number, counts none.
fn approvals_of(row: JsonValue) -> Int {
  case row {
    json.Object(fields) -> count_field(fields, "approvals") |> option.unwrap(0)
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> 0
  }
}

/// Runs one Insights command for the credential of this socket. The reader is
/// the principal the registry finds for the credential now, never a member of
/// the request. A command that writes needs the daemon to be accepting
/// mutations, as every other one does.
fn insight_command(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  supplied: String,
  id: Int,
  event: String,
  use_of: root.ControlUse,
  work: fn(access.Principal) -> Result(JsonValue, attention_door.Refusal),
) -> Result(#(String, JsonValue), Refused) {
  use current <- result.try(
    root.control_state(config.daemon, use_of, within: 1000)
    |> result.map_error(fn(_) { control_refusal("unavailable") }),
  )
  use principal <- result.try(
    manager.authenticate(current.registry, digest)
    |> result.map_error(fn(_) { control_refusal("unauthorized") }),
  )
  use Nil <- result.try(
    epoch(state, supplied) |> result.map_error(control_refusal),
  )
  use body <- result.try(work(principal) |> result.map_error(attention_refusal))

  within_frame(id, event, body)
}

/// Writes the reply or the refusal of an Insights read as a control frame.
fn insight_reply(
  id: Int,
  outcome: Result(#(String, JsonValue), Refused),
) -> Result(String, protocol.Fault) {
  case outcome {
    Ok(#(event, body)) -> protocol.event(Some(id), event, body)
    Error(Refused(code:, message:, detail:)) ->
      refusal_with(protocol.Fault(Some(id), code, message), detail)
  }
}

/// Existing sockets may inspect cleanup while the root refuses new attachment.
/// Every mutation still requires accepting admission, including durable defaults.
fn control_use(command: protocol.Command) {
  // This branch resolves command before the operation continues.
  case command {
    protocol.Status
    | protocol.ListPrincipals(_)
    | protocol.PrincipalMemberships(..)
    | protocol.CredentialSignins(..)
    | protocol.SessionMembers(..)
    | protocol.UiLink(..)
    | protocol.DeviceLink(..)
    | protocol.InspectPeers(..)
    | protocol.ListSessions(..)
    | protocol.SessionActivity(..)
    | protocol.SessionAttention(..)
    | protocol.SavedAttention(..)
    | protocol.ReadAttention(..)
    | protocol.ReadApprovals(..)
    | protocol.SessionBrief(..)
    | protocol.SessionTimeline(..)
    | protocol.SessionSpan(..)
    | protocol.ReviewSession(..)
    | protocol.ListArchivedSessions(..)
    | protocol.GetSession(_)
    | protocol.WorkspaceDefault(_)
    | protocol.ListProjects(..)
    | protocol.GetProject(..)
    | protocol.ProjectBoard(..)
    | protocol.ProjectConversation(..)
    | protocol.ProjectTeams(..)
    | protocol.ProjectTicket(..)
    | protocol.ProjectSettings(..)
    | protocol.ProposeProject(..)
    | protocol.ProjectLabels(..)
    | protocol.ProjectReminders(..)
    | protocol.ProjectRoutines(..)
    | protocol.ProjectLookups(..)
    | protocol.ProjectRoutine(..)
    | protocol.ProjectFiles(..)
    | protocol.ProjectFileVersions(..)
    | protocol.DirectoryStatus
    | protocol.DeploymentStatus(_)
    | protocol.SessionsElsewhere(..)
    | protocol.LedgerEntries(..)
    | protocol.LedgerStatus
    | protocol.LedgerHoldings
    | protocol.GetOperation(..) -> root.ControlRead
    protocol.LinkPeers(..)
    | protocol.UnlinkPeers(..)
    | protocol.SendPeer(..)
    | protocol.SetDefault(..)
    | protocol.ArchiveSession(..)
    | protocol.RestoreSession(..)
    | protocol.RenameSession(..)
    | protocol.IsolateSession(..)
    | protocol.Invite(..)
    | protocol.SetRole(..)
    | protocol.RevokeMembership(..)
    | protocol.RotateCredential(..)
    | protocol.RevokeCredentials(..)
    | protocol.RevokeLogin(..)
    | protocol.RenamePrincipal(..)
    | protocol.CreateSession(..)
    | protocol.CreateProject(..)
    | protocol.UpdateProject(..)
    | protocol.ArchiveProject(..)
    | protocol.RestoreProject(..)
    | protocol.AddProjectSession(..)
    | protocol.RemoveProjectSession(..)
    | protocol.PostToProject(..)
    | protocol.ReactInProject(..)
    | protocol.RelayToProject(..)
    | protocol.ReadRelayOutbox(..)
    | protocol.ReadToolCalls(..)
    | protocol.ReportRelayOutcome(..)
    | protocol.BringTeam(..)
    | protocol.EndTeam(..)
    | protocol.StopTicket(..)
    | protocol.AnswerQuestion(..)
    | protocol.CloseTicket(..)
    | protocol.RetryTicket(..)
    | protocol.RecheckTicket(..)
    | protocol.SetProjectSettings(..)
    | protocol.RequeueTrigger(..)
    | protocol.SetProjectMode(..)
    | protocol.LabelTrigger(..)
    | protocol.RunProjectVerdict(..)
    | protocol.PublishTicket(..)
    | protocol.LandTicket(..)
    | protocol.SettleReply(..)
    | protocol.DropNote(..)
    | protocol.SetReminder(..)
    | protocol.DropReminder(..)
    | protocol.CreateRoutine(..)
    | protocol.SettleRoutine(..)
    | protocol.AcceptLookup(..)
    | protocol.DropRoutine(..)
    | protocol.SettleProposal(..)
    | protocol.PinProjectFile(..)
    | protocol.RemoveProjectFile(..)
    | protocol.RestoreProjectFile(..)
    | protocol.ClearProjectFileHistory(..)
    | protocol.CloseFind(..)
    | protocol.DismissStuck(..)
    | protocol.AnswerAsk(..)
    | protocol.OpenSession(..)
    | protocol.StopSession(..)
    | protocol.MoveSession(..)
    | protocol.AbandonMove(..)
    | protocol.DeleteSession(..)
    | protocol.LedgerAppend(..)
    | protocol.ReloadExecutors
    | protocol.Shutdown(_) -> root.ControlMutation
  }
}

fn refusal(fault: protocol.Fault) {
  refusal_with(fault, [])
}

/// A refusal frame with more members than the code and the words. The two
/// redirect codes of protocol-change/078 name where the session lives, and every
/// other refusal passes an empty list.
fn refusal_with(fault: protocol.Fault, detail: List(#(String, JsonValue))) {
  protocol.event(
    fault.reply_to,
    "error",
    json.Object([
      #("code", json.String(fault.code)),
      #("message", json.String(fault.message)),
      ..detail
    ]),
  )
}

/// Owner keeps this client decision explicit for its callers.
fn owner(principal: access.Principal) {
  // This branch resolves principal kind before the operation continues.
  case principal.kind {
    access.OwnerPrincipal -> Ok(Nil)
    access.MemberPrincipal -> Error("forbidden")
  }
}

/// Epoch keeps this client decision explicit for its callers.
fn epoch(state: root.Ready(instance), supplied) {
  // This branch resolves supplied state epoch before the operation continues.
  case supplied == state.epoch {
    True -> Ok(Nil)
    False -> Error("stale_epoch")
  }
}

fn authorized(state: root.Ready(instance), digest, id) {
  manager.session_authority(state.registry, digest, id)
  |> result.map_error(error_code)
}

// A ticket for `grant`, or the control refusal for a table that did not
// answer.
fn mint_link(ui: Ui(instance), grant: ui_sessions.Grant) {
  ui_sessions.mint(ui.sessions, grant) |> result.replace_error("unavailable")
}

/// The `ui.link` reply: the exchange address the browser is sent to, and how
/// long its ticket lasts.
fn link_reply(
  path: String,
  issued: ui_sessions.Issued,
) -> #(String, JsonValue) {
  #(
    "ui.link",
    json.Object([
      #("path", json.String(path)),
      #("expires_in_ms", json.Int(issued.expires_in_ms)),
    ]),
  )
}

/// Startup diagnostics follow the same epoch and membership checks as every
/// operation read. Other control refusals retain their fixed public wording.
fn dispatch(
  config: Config(instance),
  state: root.Ready(instance),
  digest: access.Digest,
  principal: access.Principal,
  reply_to: Int,
  command: protocol.Command,
) -> Result(#(String, JsonValue), Refused) {
  // This branch resolves command before the operation continues.
  case command {
    protocol.GetOperation(id, operation, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use _ <- result.try(
        authorized(state, digest, id) |> result.map_error(control_refusal),
      )
      manager.operation(state.registry, id, operation)
      |> result.map_error(fn(error) {
        // This branch resolves error before the operation continues.
        case error {
          manager.StartFailed(reason) -> Refused("start_failed", reason, [])
          other -> control_refusal(error_code(other))
        }
      })
      |> result.map(fn(view) { #("operations.get", view_json(view)) })
    }
    protocol.CreateSession(
      _,
      _,
      _,
      configuration,
      profile,
      model,
      _,
      _,
      _,
      _,
      _,
      _,
    ) ->
      dispatch_class(config, state, digest, principal, reply_to, command)
      |> result.map_error(fn(code) {
        choice_refusal(config, configuration, profile, model, code)
      })

    // A session this daemon's catalogue does not hold may be one that another
    // orchestrator owns. The miss comes out of the authorization step as
    // `not_found`, and for the owner principal that is the one place the
    // directory is asked (protocol-change/078, phase 3). A session this
    // daemon handed away is held here as a tombstone, and `open` on it says
    // where it went and, while it is on its way, that it is moving (phase 5).
    protocol.GetSession(id) | protocol.OpenSession(id, _) ->
      dispatch_class(config, state, digest, principal, reply_to, command)
      |> result.map_error(control_refusal)
      |> result.map_error(redirected(config, principal, id, _))
      |> result.map_error(in_flight(state, id, _))

    // Archiving, restoring and deleting a session that moved away name the new
    // owner from the tombstone, and ask no one: the directory is not consulted
    // for a session this daemon never held.
    protocol.ArchiveSession(id, _)
    | protocol.RestoreSession(id, _)
    | protocol.DeleteSession(id, _) ->
      dispatch_class(config, state, digest, principal, reply_to, command)
      |> result.map_error(control_refusal)
      |> result.map_error(tombstoned(config, principal, id, _))
      |> result.map_error(in_flight(state, id, _))
      |> result.map_error(busy_in_words)

    // The attention reads and the closing of a find answer in words as well as
    // codes (`attention_door.Refusal`), which the string codes of
    // `dispatch_class` cannot carry, so they are served here
    // (protocol-change/120). `sessions.attention` is a plain read and is served
    // by `dispatch_class` beside `sessions.activity`.
    protocol.ReadAttention(session, id, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use record <- result.try(
        attention_door.read(
          attention_reach(config, state.registry, digest),
          session,
          id,
        )
        |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "attention.read", record)
    }
    protocol.ReadApprovals(session, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use evidence <- result.try(
        attention_door.read_approvals(
          attention_reach(config, state.registry, digest),
          session,
        )
        |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "approval.read", evidence)
    }

    // The brief is a read that refuses in words and spends the credential's brief
    // allowance (`brief_door`, protocol-change/125).
    protocol.SessionBrief(session, since, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use brief <- result.try(
        brief_door.read(
          attention_reach(config, state.registry, digest),
          brief_allowance(config, digest),
          session,
          since,
        )
        |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "session.brief", brief)
    }

    // The timeline is read like the brief: it refuses in words and spends the
    // credential's brief allowance (`timeline_door`, protocol-change/134).
    protocol.SessionTimeline(session, before, limit, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use page <- result.try(
        timeline_door.read(
          attention_reach(config, state.registry, digest),
          brief_allowance(config, digest),
          session,
          before,
          limit,
        )
        |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "sessions.timeline", page)
    }

    // A span's lines are read like the timeline: they refuse in words and spend
    // the credential's brief allowance (`timeline_door`, protocol-change/134).
    protocol.SessionSpan(session, last, from_seq, to_seq, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      use span <- result.try(
        timeline_door.read_span(
          attention_reach(config, state.registry, digest),
          brief_allowance(config, digest),
          session,
          last,
          from_seq,
          to_seq,
        )
        |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "sessions.span", span)
    }

    // The review is a read that refuses in words, like the attention reads, and
    // its observation runs in a run of its own (`review_door`,
    // protocol-change/123).
    protocol.ReviewSession(session, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      let reach =
        review_reach(
          config,
          state.registry,
          digest,
          control_reserve(config, digest),
        )
      use review <- result.try(
        review_door.read(reach, session) |> result.map_error(attention_refusal),
      )
      within_frame(reply_to, "sessions.review", review_feed.encode(review))
    }

    // An answer is delivered to the asking strand before the ask is settled
    // (`attention_door.answer`, protocol-change/128). The send is the web view's
    // own, made for this credential, so the prompt enters the session under the
    // same binding whichever door a person answered through.
    protocol.AnswerAsk(session, ask, revision, answer, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      let send = config.strand_send(state.registry, digest, state.epoch)
      attention_door.answer(
        attention_reach(config, state.registry, digest),
        fn(strand, text) { send(session, strand, text) },
        session,
        ask,
        revision,
        answer,
      )
      |> result.map_error(answer_refusal)
      |> result.map(fn(answered) {
        #(
          "attention.answer",
          json.Object([
            #("ask", json.String(ask)),
            #("delivery", json.String(delivery_word(answered.delivery))),
            #("revision", json.Int(answered.revision)),
          ]),
        )
      })
    }
    protocol.DismissStuck(session, strand, operation, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      attention_door.dismiss_stuck(
        attention_reach(config, state.registry, digest),
        session,
        strand,
        operation,
      )
      |> result.map_error(attention_refusal)
      |> result.map(fn(_) {
        #(
          "attention.dismiss_stuck",
          json.Object([
            #("strand", json.String(strand)),
            #("operation", json.String(operation)),
          ]),
        )
      })
    }
    protocol.CloseFind(session, find, revision, outcome, supplied) -> {
      use Nil <- result.try(
        epoch(state, supplied) |> result.map_error(control_refusal),
      )
      attention_door.close_find(
        attention_reach(config, state.registry, digest),
        session,
        find,
        revision,
        outcome,
      )
      |> result.map_error(attention_refusal)
      |> result.map(fn(settled) {
        #(
          "attention.close_find",
          json.Object([
            #("find", json.String(find)),
            #("revision", json.Int(settled)),
          ]),
        )
      })
    }

    // The ledger commands answer with the step that failed, which the string
    // codes of `dispatch_class` cannot carry, so they are served here.
    protocol.LedgerAppend(..)
    | protocol.LedgerEntries(..)
    | protocol.LedgerStatus
    | protocol.LedgerHoldings -> ledger_command(config, principal, command)

    // A refused reload names the reason in words, as the ledger's refusals do.
    protocol.ReloadExecutors -> executors_command(config, principal)

    // A refused move says why in words, which the string codes of
    // `dispatch_class` cannot carry, so the two move commands are served here.
    protocol.MoveSession(id, to, supplied) ->
      move_command(config, state, digest, principal, id, to, supplied)
    protocol.AbandonMove(id, supplied) ->
      abandon_command(config, state, principal, id, supplied)

    // The project commands answer with project facts rather than session ones
    // (protocol-change/106) and are the owner's alone.
    protocol.CreateProject(workspace:, name:, profile:) ->
      project_command_in_words(config, principal, fn(control) {
        project_create(control, workspace, name, profile)
      })
    protocol.ListProjects(wanted) ->
      project_command(config, principal, fn(control) {
        control.places.listed(wanted)
        |> result.map(fn(body) { #("projects.list", body) })
      })
    protocol.GetProject(project) ->
      place_command(config, principal, "projects.get", fn(places) {
        places.record(project)
      })
    protocol.UpdateProject(
      project:,
      revision:,
      name:,
      description:,
      instructions:,
      routing_note:,
    ) ->
      place_command(config, principal, "projects.update", fn(places) {
        places.update(
          project,
          project_places.Change(
            revision:,
            name:,
            description:,
            instructions:,
            routing_note:,
          ),
        )
      })
    protocol.ArchiveProject(project) ->
      place_command(config, principal, "projects.archive", fn(places) {
        places.archive(project)
      })
    protocol.RestoreProject(project) ->
      place_command(config, principal, "projects.restore", fn(places) {
        places.restore(project)
      })
    protocol.AddProjectSession(project, session) ->
      place_command(config, principal, "projects.add_session", fn(places) {
        places.add_session(project, session)
      })
    protocol.RemoveProjectSession(project, session) ->
      place_command(config, principal, "projects.remove_session", fn(places) {
        places.remove_session(project, session)
      })
    protocol.ProjectBoard(project, page) ->
      project_command(config, principal, fn(control) {
        project_board(control, project, page)
      })
    protocol.ProjectConversation(project, before) ->
      project_command(config, principal, fn(control) {
        project_conversation(control, project, before)
      })
    protocol.PostToProject(project, request, text) ->
      project_command(config, principal, fn(control) {
        project_post(control, project, request, text)
      })
    protocol.ReactInProject(project, target, emoji, change) ->
      project_command_in_words(config, principal, fn(control) {
        project_react(control, project, target, emoji, change)
      })
    protocol.RelayToProject(project, delivery) ->
      project_relayed(config, principal, project, delivery)
    protocol.ReportRelayOutcome(project, report) ->
      project_relay_outcome(config, principal, project, report)
    protocol.BringTeam(project, asking) ->
      team_command(config, principal, "projects.bring_team", fn(door, caller) {
        door.take(project, caller, asking)
      })
    protocol.EndTeam(project, source, team) ->
      team_command(config, principal, "projects.end_team", fn(door, caller) {
        door.end(project, caller, source, team)
      })
    protocol.ProjectTeams(project) ->
      project_command(config, principal, fn(control) {
        project_teams_read(control, project)
      })
    protocol.ReadRelayOutbox(project, source, after) ->
      project_relay_outbox_read(config, principal, project, source, after)
    protocol.ReadToolCalls(feed, after) ->
      tool_calls_read(config, principal, feed, after)
    protocol.StopTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_stop(control, project, ticket)
      })
    protocol.ProjectTicket(project, ticket) ->
      project_command(config, principal, fn(control) {
        project_ticket(control, project, ticket)
      })
    protocol.AnswerQuestion(project, ticket, seq, text) ->
      project_command(config, principal, fn(control) {
        project_answer(control, project, ticket, seq, text)
      })
    protocol.CloseTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_close(control, project, ticket)
      })
    protocol.RetryTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_retry(control, project, ticket)
      })
    protocol.RecheckTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_recheck(control, project, ticket)
      })
    protocol.PublishTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_publish(control, project, ticket)
      })
    protocol.LandTicket(project, ticket) ->
      project_command_in_words(config, principal, fn(control) {
        project_land(control, project, ticket)
      })
    protocol.SettleReply(project, key, ruling) ->
      project_command_in_words(config, principal, fn(control) {
        project_settle_reply(control, project, key, ruling)
      })
    protocol.DropNote(project, note) ->
      project_command_in_words(config, principal, fn(control) {
        project_drop_note(control, project, note)
      })
    protocol.ProjectReminders(project, after) ->
      project_command_in_words(config, principal, fn(control) {
        project_reminders(control, project, after)
      })
    protocol.SetReminder(project, text, in_minutes, every_hours) ->
      project_command_in_words(config, principal, fn(control) {
        project_remind(
          control,
          project,
          "projects.set_reminder",
          project_tools.SetReminder(text:, in_minutes:, every_hours:),
        )
      })
    protocol.DropReminder(project, reminder) ->
      project_command_in_words(config, principal, fn(control) {
        project_remind(
          control,
          project,
          "projects.drop_reminder",
          project_tools.DropReminder(reminder:),
        )
      })
    protocol.ProjectLookups(project, tool) ->
      project_command_in_words(config, principal, fn(control) {
        project_lookups_read(control, project, tool)
      })
    protocol.AcceptLookup(project, tool, digest) ->
      project_command_in_words(config, principal, fn(control) {
        use handle <- project_for_routine(control, project)
        project_host.accept_lookup(handle, tool, digest, "owner")
        |> result.map(fn(_) {
          #(
            "projects.accept_lookup",
            json.Object([#("tool", json.String(tool))]),
          )
        })
        |> result.map_error(fn(words) { Refused("bad_request", words, []) })
      })
    protocol.ProjectRoutines(project) ->
      project_command_in_words(config, principal, fn(control) {
        project_routines_listed(control, project)
      })
    protocol.ProjectRoutine(project, routine) ->
      project_command_in_words(config, principal, fn(control) {
        project_routine_read(control, project, routine)
      })
    protocol.CreateRoutine(project, draft) ->
      project_command_in_words(config, principal, fn(control) {
        use handle <- project_for_routine(control, project)
        project_host.create_routine(handle, draft, "owner")
        |> routine_changed("projects.create_routine")
      })
    protocol.SettleRoutine(project, routine, ruling) ->
      project_command_in_words(config, principal, fn(control) {
        use handle <- project_for_routine(control, project)
        project_host.settle_routine(handle, routine, ruling, "owner")
        |> result.replace(routine)
        |> routine_changed("projects.settle_routine")
      })
    protocol.DropRoutine(project, routine) ->
      project_command_in_words(config, principal, fn(control) {
        use handle <- project_for_routine(control, project)
        project_host.drop_routine(handle, routine, "owner")
        |> result.replace(routine)
        |> routine_changed("projects.drop_routine")
      })
    protocol.SettleProposal(project, proposal, ruling) ->
      project_command_in_words(config, principal, fn(control) {
        project_settle_proposal(control, project, proposal, ruling)
      })
    protocol.ProjectFiles(project, after) ->
      file_command(config, principal, "projects.files", fn(shelf) {
        project_shelf.listed(shelf, project, after)
      })
    protocol.ProjectFileVersions(project, name) ->
      file_command(config, principal, "projects.file_versions", fn(shelf) {
        project_shelf.versions(shelf, project, name)
      })
    protocol.PinProjectFile(project, name, pin) ->
      file_command(config, principal, "projects.pin_file", fn(shelf) {
        project_shelf.pinned(shelf, project, name, pin)
      })
    protocol.RemoveProjectFile(project, name) ->
      file_command(config, principal, "projects.remove_file", fn(shelf) {
        project_shelf.removed(shelf, project, name)
      })
    protocol.RestoreProjectFile(project, version) ->
      file_command(config, principal, "projects.restore_file", fn(shelf) {
        project_shelf.restored(shelf, project, version)
      })
    protocol.ClearProjectFileHistory(project) ->
      file_command(config, principal, "projects.clear_file_history", fn(shelf) {
        project_shelf.cleared(shelf, project)
      })
    protocol.ProjectSettings(project) ->
      project_command_in_words(config, principal, fn(control) {
        project_settings_read(control, project)
      })
    protocol.SetProjectSettings(project, revision, changes, publish_to) ->
      project_command_in_words(config, principal, fn(control) {
        project_settings_write(control, project, revision, changes, publish_to)
      })
    protocol.ProposeProject(project) ->
      project_command_in_words(config, principal, fn(control) {
        project_propose(control, project)
      })
    protocol.RequeueTrigger(project, trigger) ->
      project_command(config, principal, fn(control) {
        project_requeue(control, project, trigger)
      })
    protocol.SetProjectMode(project, rule, mode) ->
      project_command_in_words(config, principal, fn(control) {
        project_set_mode(control, project, rule, mode)
      })
    protocol.LabelTrigger(project, trigger, label) ->
      project_command_in_words(config, principal, fn(control) {
        project_label(control, project, trigger, label)
      })
    protocol.ProjectLabels(project, rule) ->
      project_command_in_words(config, principal, fn(control) {
        project_labels(control, project, rule)
      })
    protocol.RunProjectVerdict(project, rule, lane, router) ->
      project_command_in_words(config, principal, fn(control) {
        project_verdict(control, project, rule, lane, router)
      })
    _ ->
      dispatch_class(config, state, digest, principal, reply_to, command)
      |> result.map_error(control_refusal)
  }
}

/// The owner gate and the daemon's project control, once, for the five project
/// commands. A daemon that started no project table answers `not_found`.
fn project_command(
  config: Config(instance),
  principal: access.Principal,
  run: fn(project_start.Control) -> Result(#(String, JsonValue), String),
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(owner(principal) |> result.map_error(control_refusal))
  use control <- result.try(
    option.to_result(config.projects, Nil)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  run(control) |> result.map_error(control_refusal)
}

/// `projects.create`: makes the project row, its ledger and its router session
/// for a workspace, and answers their ids with the profile the router is on. A
/// profile the configuration does not define is refused with the code and the
/// sentence a session's creation gets, and any other failure is `bad_request`.
fn project_create(
  control: project_start.Control,
  workspace: String,
  name: String,
  profile: Option(String),
) -> Result(#(String, JsonValue), Refused) {
  control.create(workspace, name, profile)
  |> result.map_error(fn(failure) {
    case failure {
      project_start.ProfileRefused(refusal:) ->
        Refused(
          choice_refusal_code(refusal),
          profiles.refusal_message(refusal),
          [],
        )
      project_start.NotMade(_) -> control_refusal("bad_request")
    }
  })
  |> result.map(fn(created) {
    #(
      "projects.create",
      json.Object([
        #("project", json.String(created.project)),
        #("workspace", json.String(created.workspace)),
        #("router_session", json.String(created.router_session)),
        #("state", json.String(project_places.state_word(created.state))),
        #("profile", case created.profile {
          Some(name) -> json.String(name)
          None -> json.Null
        }),
      ]),
    )
  })
}

/// One of the commands on a project as a place (protocol-change/138): the owner
/// gate, the daemon's project control, and the refusal carried in its own words
/// when it has some.
fn place_command(
  config: Config(instance),
  principal: access.Principal,
  event: String,
  run: fn(project_places.Places) -> Result(JsonValue, project_places.Refusal),
) -> Result(#(String, JsonValue), Refused) {
  project_command_in_words(config, principal, fn(control) {
    run(control.places)
    |> result.map(fn(body) { #(event, body) })
    |> result.map_error(fn(refusal) {
      case refusal {
        project_places.Coded(code) -> control_refusal(code)
        project_places.InWords(code, words) -> Refused(code, words, [])
      }
    })
  })
}

/// One of the commands on a project's shared files (protocol-change/151): the
/// owner gate, the daemon's shelf, and the refusal in its own words.
fn file_command(
  config: Config(instance),
  principal: access.Principal,
  event: String,
  run: fn(project_shelf.Shelf) -> Result(JsonValue, project_shelf.Refusal),
) -> Result(#(String, JsonValue), Refused) {
  use control <- project_command_in_words(config, principal)
  run(control.files)
  |> result.map(fn(body) { #(event, body) })
  |> result.map_error(fn(refusal) { Refused(refusal.code, refusal.words, []) })
}

/// The two routes that carry a shared file's contents (protocol-change/151). They
/// take the bearer the control socket takes and serve the owner alone. A request
/// holds a control reservation while it runs, so uploads count against the
/// daemon's connections as sockets do, and a daemon that is draining, which grants
/// none, takes no more of them.
fn shared_file(
  config: Config(instance),
  request: Request(mist.Connection),
  serve: fn(project_shelf.Shelf) -> Response(mist.ResponseData),
) -> Response(mist.ResponseData) {
  let admitted = {
    let refused = plain(401, "unauthorized or unavailable")
    use state <- result.try(
      ready(config, upgrade_log.Control) |> result.replace_error(refused),
    )
    use digest <- result.try(
      credential(request) |> result.replace_error(refused),
    )
    use principal <- result.try(
      asked(upgrade_log.Control, "authenticate", fn() {
        manager.authenticate(state.registry, digest)
      })
      |> result.replace_error(refused),
    )
    use Nil <- result.try(
      owner(principal) |> result.map_error(fn(_) { plain(403, "forbidden") }),
    )
    use control <- result.try(option.to_result(
      config.projects,
      plain(404, "unknown endpoint"),
    ))
    use permit <- result.map(
      root.acquire(config.daemon, root.Control, within: 1000)
      |> result.map_error(plain(503, _)),
    )
    #(control.files, permit)
  }

  // The body of a refused upload is never read, so its connection is not reused.
  case admitted {
    Error(response) -> response.set_header(response, "connection", "close")
    Ok(#(shelf, permit)) -> {
      let answer = serve(shelf)
      root.release(config.daemon, permit)
      answer
    }
  }
}

/// `projects.board`: one page of a project's tickets with the revision they
/// were read at. An unknown project is `not_found`, and an actor that does not
/// answer is `unavailable`.
fn project_board(
  control: project_start.Control,
  project: String,
  page: Int,
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use shown <- result.map(
    project_host.board(handle, page) |> result.replace_error("unavailable"),
  )
  #("projects.board", ui_projects.board_body(project, shown))
}

/// `projects.conversation`: a page of what the owner and the router said. It
/// answers as the board does for an unknown project and a silent actor.
fn project_conversation(
  control: project_start.Control,
  project: String,
  before: Option(Int),
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use shown <- result.map(
    project_host.conversation(handle, before)
    |> result.replace_error("unavailable"),
  )
  #("projects.conversation", ui_projects.conversation_body(project, shown))
}

/// `projects.post`: the owner's text as an explicit trigger. The request id is
/// the idempotency key, and `repeated` tells the client its earlier post
/// already took.
fn project_post(
  control: project_start.Control,
  project: String,
  request: String,
  text: String,
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use posted <- result.map(
    project_host.post(handle, request, text)
    |> result.replace_error("bad_request"),
  )
  #("projects.post", posted_json(posted))
}

/// `projects.relay`: a message from outside under the name of whoever wrote it.
///
/// It is the one project command a member may be allowed, so it does not pass
/// `project_command`'s owner gate. The project's actor holds the relays and
/// decides. A member is answered `forbidden` for a project that does not exist
/// too, so what it may not use it can't find out about either.
fn project_relayed(
  config: Config(instance),
  principal: access.Principal,
  project: String,
  delivery: project_relay.Delivery,
) -> Result(#(String, JsonValue), Refused) {
  use #(handle, caller) <- result.try(relay_caller(config, principal, project))
  project_host.relay(handle, caller, delivery)
  |> result.map(fn(posted) { #("projects.relay", posted_json(posted)) })
  |> result.map_error(relay_refusal)
}

/// `projects.relay_outbox`: what a relay has to post in its room. It is allowed to
/// whoever may deliver for that relay, and to nobody else.
fn project_relay_outbox_read(
  config: Config(instance),
  principal: access.Principal,
  project: String,
  source: String,
  after: project_relay_outbox.Id,
) -> Result(#(String, JsonValue), Refused) {
  use #(handle, caller) <- result.try(relay_caller(config, principal, project))
  project_host.outbox(handle, caller, source, after)
  |> result.map(fn(page) {
    #(
      "projects.relay_outbox",
      json.Object([
        #(
          "items",
          json.Array(list.map(page.items, project_relay_outbox.item_json)),
        ),
        #("more", json.Bool(page.rest == project_relay_outbox.More)),
      ]),
    )
  })
  |> result.map_error(relay_refusal)
}

/// `tools.calls`: the record of every tool call of this daemon. Reading also deletes
/// what the reader has, so there is one reader and the daemon's owner isn't it: an
/// owner who could read could also empty the record before the reader came.
///
/// Whoever is not the reader hears the same whether there is a record or not. The
/// owner can see that in the configuration.
fn tool_calls_read(
  config: Config(instance),
  principal: access.Principal,
  feed: String,
  after: Int,
) -> Result(#(String, JsonValue), Refused) {
  case config.calls {
    Some(ToolCalls(reader:, journal:)) if reader == principal.id ->
      case call_feed.read(journal, name: feed, after:) {
        Ok(page) -> Ok(#("tools.calls", call_feed.page_json(page)))

        // A reader ahead of the journal is told where the journal is. It has
        // records of a file that was put back from a copy, or it is broken.
        Error(call_feed.Ahead(last:)) ->
          Error(
            Refused(
              "bad_request",
              "after is past the last record, " <> int.to_string(last),
              [],
            ),
          )
        Error(call_feed.Unreadable(reason:)) ->
          Error(Refused("unavailable", reason, []))
      }
    Some(_) | None ->
      Error(Refused("forbidden", "the tool call feed is not yours to read", []))
  }
}

/// `projects.relay_outcome`: what became of something the project started. The
/// answer says whether it was news, and a relay goes on whichever it is.
fn project_relay_outcome(
  config: Config(instance),
  principal: access.Principal,
  project: String,
  report: project_relay.Report,
) -> Result(#(String, JsonValue), Refused) {
  use #(handle, caller) <- result.try(relay_caller(config, principal, project))
  project_host.relay_outcome(handle, caller, report)
  |> result.map(fn(taken) {
    // The three words are the whole answer, and none of them is an error.
    let word = case taken {
      project_relay.Recorded -> "recorded"
      project_relay.AlreadyKnown -> "repeated"
      project_relay.Forgotten -> "unknown"
    }

    #(
      "projects.relay_outcome",
      json.Object([
        #("post", json.String(report.post)),
        #("taken", json.String(word)),
      ]),
    )
  })
  |> result.map_error(relay_refusal)
}

/// `projects.bring_team` and `projects.end_team`. Neither passes the owner's gate, since a
/// relay's member may use both. The door judges whether this one may.
fn team_command(
  config: Config(instance),
  principal: access.Principal,
  name: String,
  run: fn(project_start.TeamDoor, project_relay.Caller) ->
    Result(project_team.Team, project_relay.Refusal),
) -> Result(#(String, JsonValue), Refused) {
  use control <- result.try(option.to_result(
    config.projects,
    control_refusal("forbidden"),
  ))

  // The credential says who is asking, and nothing in the command does.
  let caller = case principal.kind {
    access.OwnerPrincipal -> project_relay.AsOwner
    access.MemberPrincipal -> project_relay.AsMember(principal.id)
  }

  run(control.teams, caller)
  |> result.map(fn(team) { #(name, team_json(team)) })
  |> result.map_error(relay_refusal)
}

/// The most teams one reply lists. The record keeps the rest.
const listed_teams = 50

/// `projects.teams`: a project's teams, the one that ends last first.
fn project_teams_read(
  control: project_start.Control,
  project: String,
) -> Result(#(String, JsonValue), String) {
  use teams <- result.map(
    control.teams.of(project) |> result.replace_error("unavailable"),
  )
  let shown =
    list.sort(teams, fn(a, b) { int.compare(b.until_ms, a.until_ms) })
    |> list.take(listed_teams)

  #(
    "projects.teams",
    json.Object([
      #("project", json.String(project)),
      #("teams", json.Array(list.map(shown, team_json))),
    ]),
  )
}

/// A team as a reply shows it. Where a member works is told as its project and its relay,
/// which is all that whoever delivers for it has to know. Its job is not repeated.
fn team_json(team: project_team.Team) -> JsonValue {
  let members =
    list.index_map(team.members, fn(member, place) {
      let #(work, project) = project_team.work_words(member.work)
      json.Object([
        #("name", json.String(member.name)),
        #("tokens", json.Int(member.tokens)),
        #("work", json.String(work)),
        #(
          "project",
          option.map(project, json.String) |> option.unwrap(json.Null),
        ),
        #("source", json.String(project_team.relay_name(team.id, place))),
      ])
    })

  json.Object([
    #("team", json.String(team.team)),
    #("source", json.String(team.source)),
    #("proposer", json.String(team.proposer)),
    #("until_ms", json.Int(team.until_ms)),
    #("stage", json.String(project_team.stage_word(team.stage))),
    #("members", json.Array(members)),
  ])
}

/// The project a relay command names and who is asking. Only the owner may learn
/// that a project does not exist.
fn relay_caller(
  config: Config(instance),
  principal: access.Principal,
  project: String,
) -> Result(#(project_host.Handle, project_relay.Caller), Refused) {
  // A member hears one word for everything it may not use.
  let #(caller, missing) = case principal.kind {
    access.OwnerPrincipal -> #(project_relay.AsOwner, "not_found")
    access.MemberPrincipal -> #(
      project_relay.AsMember(principal.id),
      "forbidden",
    )
  }

  option.to_result(config.projects, Nil)
  |> result.try(fn(control) { project_book.get(control.book, project) })
  |> result.map(fn(handle) { #(handle, caller) })
  |> result.map_error(fn(_) { control_refusal(missing) })
}

/// A relay's refusal as the control protocol says it.
fn relay_refusal(refusal: project_relay.Refusal) -> Refused {
  case refusal {
    project_relay.NotAllowed -> control_refusal("forbidden")
    project_relay.Refused(words) -> Refused("bad_request", words, [])
    project_relay.Unavailable -> control_refusal("unavailable")
  }
}

/// The trigger a post or a delivery made, and whether an earlier copy made it.
/// Both answers name the trigger, so a client can follow it on the board.
fn posted_json(posted: project_host.Posted) -> JsonValue {
  // The two differ only in whether this copy was the one that was written.
  let #(trigger, repeated) = case posted {
    project_host.Posted(trigger) -> #(trigger, False)
    project_host.Repeated(trigger) -> #(trigger, True)
  }

  json.Object([
    #("trigger", json.String(trigger)),
    #("repeated", json.Bool(repeated)),
  ])
}

/// `projects.react`: the owner's emoji on a message, or taking it back.
fn project_react(
  control: project_start.Control,
  project: String,
  target: String,
  emoji: String,
  change: project_reactions.Change,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.react(handle, target, emoji, change)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.react", json.Object([#("target", json.String(target))]))
}

/// `projects.stop`: a person's stop of one ticket, attributed to the owner.
fn project_stop(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.stop_ticket(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.stop", json.Object([#("ticket", json.String(ticket))]))
}

/// The `projects.ticket` step: one ticket with its assignments and inputs.
fn project_ticket(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use detail <- result.map(
    project_host.ticket(handle, ticket) |> result.replace_error("not_found"),
  )
  #("projects.ticket", detail)
}

/// The `projects.answer` step. A stale `seq` is `conflict`, which a client
/// shows as "the question changed" and which records nothing.
fn project_answer(
  control: project_start.Control,
  project: String,
  ticket: String,
  seq: Int,
  text: String,
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use Nil <- result.map(
    project_host.answer(handle, ticket, seq, text, "owner")
    |> result.map_error(fn(failure) {
      case failure {
        project_host.NoSuchTicket -> "not_found"
        project_host.StaleQuestion -> "conflict"
        project_host.NotAccepted(..) -> "bad_request"
      }
    }),
  )
  #(
    "projects.answer",
    json.Object([
      #("ticket", json.String(ticket)),
      #("seq", json.Int(seq)),
    ]),
  )
}

/// The `projects.close` step: the owner accepted a ticket's work. A ticket that
/// already ended, or that a person stopped, is `bad_request`.
fn project_close(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.close_ticket(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.close", json.Object([#("ticket", json.String(ticket))]))
}

/// The `projects.retry` step.
fn project_retry(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.retry(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.retry", json.Object([#("ticket", json.String(ticket))]))
}

/// The `projects.recheck` step: the owner asks for the check to run again on
/// the commit it already judged. A ticket whose check has not failed or given
/// no result at its head is `bad_request` with the engine's sentence.
fn project_recheck(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.recheck(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.recheck", json.Object([#("ticket", json.String(ticket))]))
}

/// The `projects.publish` step: the owner publishes a ticket's current commit
/// past a failing or missing check. The principal is the owner, who is the only
/// one `project_command` admits, and the project's actor records it. A project
/// that keeps `publish` off, or a ticket with no commit, is `bad_request`.
fn project_publish(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use commit <- result.map(
    project_host.publish(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.publish",
    json.Object([
      #("ticket", json.String(ticket)),
      #("commit", json.String(commit)),
    ]),
  )
}

/// The `projects.land` step: the owner has a ticket's current commit put on a
/// branch of their own repository. A ticket with no commit, or a branch that
/// cannot take it, is `bad_request` in the host's words.
fn project_land(
  control: project_start.Control,
  project: String,
  ticket: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use #(branch, commit) <- result.map(
    project_host.land(handle, ticket, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.land",
    json.Object([
      #("ticket", json.String(ticket)),
      #("branch", json.String(branch)),
      #("commit", json.String(commit)),
    ]),
  )
}

/// The `projects.settle_reply` step: the owner sends or drops a reply the
/// router wrote to somebody outside the project. A key that no longer waits,
/// or a project that does not publish, is `bad_request` in the actor's words.
fn project_settle_reply(
  control: project_start.Control,
  project: String,
  key: String,
  ruling: project_records.ReplyRuling,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.settle_reply(handle, key, ruling, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.settle_reply", json.Object([#("key", json.String(key))]))
}

/// The `projects.drop_note` step: the owner drops something the router keeps in
/// mind.
fn project_drop_note(
  control: project_start.Control,
  project: String,
  note: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.forget_note(handle, note, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.drop_note", json.Object([#("note", json.String(note))]))
}

/// The most reminders in one reply. A reply frame holds 65,536 bytes, and a
/// reminder's 500 characters may take four bytes each.
const reminders_page = 20

/// The `projects.reminders` step: the reminders after the one named, oldest first.
fn project_reminders(
  control: project_start.Control,
  project: String,
  after: Option(String),
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use all <- result.map(
    project_host.reminders(handle)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )

  // A reminder that has gone since it was named starts the list again, which
  // shows some twice and hides none.
  let rest = case after {
    None -> all
    Some(id) ->
      case list.drop_while(all, fn(each) { !is_reminder(each, id) }) {
        [_, ..rest] -> rest
        [] -> all
      }
  }

  let #(page, beyond) = list.split(rest, reminders_page)
  #(
    "projects.reminders",
    json.Object([
      #("reminders", json.Array(page)),
      #("more", json.Bool(beyond != [])),
    ]),
  )
}

fn is_reminder(row: JsonValue, id: String) -> Bool {
  case row {
    json.Object(fields) -> list.key_find(fields, "id") == Ok(json.String(id))
    _ -> False
  }
}

/// The `projects.set_reminder` and `projects.drop_reminder` steps. Either answers
/// the reminder's id.
fn project_remind(
  control: project_start.Control,
  project: String,
  named: String,
  act: project_tools.RemindAct,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use id <- result.map(
    project_host.owners_reminder(handle, act)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(named, json.Object([#("reminder", json.String(id))]))
}

/// Finds the running project that a routine command names.
fn project_for_routine(
  control: project_start.Control,
  project: String,
  carry_out: fn(project_host.Handle) -> Result(#(String, JsonValue), Refused),
) -> Result(#(String, JsonValue), Refused) {
  project_book.get(control.book, project)
  |> result.map_error(fn(_) { control_refusal("not_found") })
  |> result.try(carry_out)
}

/// What a command that changed a routine answers: the routine's id, or the
/// project's own reason for refusing.
fn routine_changed(
  answer: Result(String, String),
  named: String,
) -> Result(#(String, JsonValue), Refused) {
  answer
  |> result.map(fn(id) {
    #(named, json.Object([#("routine", json.String(id))]))
  })
  |> result.map_error(fn(words) { Refused("bad_request", words, []) })
}

/// The `projects.lookups` step. The list has no server's words in it, so any number
/// of tools fits a frame, and one that is named comes with both of its forms.
fn project_lookups_read(
  control: project_start.Control,
  project: String,
  tool: Option(String),
) -> Result(#(String, JsonValue), Refused) {
  use handle <- project_for_routine(control, project)
  use known <- result.try(
    project_host.lookups(handle)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )

  // The server's words go out only for the tool that was asked about.
  use rows <- result.map(case tool {
    None -> Ok(list.map(known, project_lookup.row))
    Some(name) ->
      list.find(known, fn(each) { each.name == name })
      |> result.map(fn(found) { [project_lookup.whole_row(found)] })
      |> result.map_error(fn(_) { control_refusal("not_found") })
  })

  #("projects.lookups", json.Object([#("lookups", json.Array(rows))]))
}

/// The `projects.routines` step: every routine, oldest first and without its
/// program. A project has at most twenty, which one frame holds.
fn project_routines_listed(
  control: project_start.Control,
  project: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- project_for_routine(control, project)
  use all <- result.map(
    project_host.routines(handle)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.routines",
    json.Object([
      #("routines", json.Array(list.map(all, project_routines.row))),
    ]),
  )
}

/// The `projects.routine` step: one routine with the program the owner approves.
fn project_routine_read(
  control: project_start.Control,
  project: String,
  routine: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- project_for_routine(control, project)
  use all <- result.try(
    project_host.routines(handle)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  project_routines.find(all, routine)
  |> result.map_error(fn(_) { control_refusal("not_found") })
  |> result.map(fn(found) {
    #("projects.routine", project_routines.whole(found))
  })
}

/// The `projects.settle_proposal` step: the owner approves or declines a setting
/// the router proposed. A proposal that no longer waits is `bad_request` in the
/// actor's words, so approving twice changes the setting once.
fn project_settle_proposal(
  control: project_start.Control,
  project: String,
  proposal: String,
  ruling: project_records.ProposalRuling,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use Nil <- result.map(
    project_host.settle_proposal(handle, proposal, ruling, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.settle_proposal",
    json.Object([#("proposal", json.String(proposal))]),
  )
}

/// The `projects.requeue` step.
fn project_requeue(
  control: project_start.Control,
  project: String,
  trigger: String,
) -> Result(#(String, JsonValue), String) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.replace_error("not_found"),
  )
  use Nil <- result.map(
    project_host.requeue(handle, trigger, "owner")
    |> result.replace_error("bad_request"),
  )
  #("projects.requeue", json.Object([#("trigger", json.String(trigger))]))
}

/// Like `project_command`, for a step whose refusal carries the project's own
/// words. A mode refused for want of a verdict says so in a sentence the
/// owner can act on, and the generic "request refused" would hide it.
fn project_command_in_words(
  config: Config(instance),
  principal: access.Principal,
  run: fn(project_start.Control) -> Result(#(String, JsonValue), Refused),
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(owner(principal) |> result.map_error(control_refusal))
  use control <- result.try(
    option.to_result(config.projects, Nil)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  run(control)
}

/// The `projects.settings` step: the value in force for each of the project's
/// five keys, where it came from, and the revision a write must echo.
fn project_settings_read(
  control: project_start.Control,
  project: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use view <- result.map(
    project_host.settings(handle)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.settings", project_settings_wire.view_json(project, view))
}

/// The `projects.set_settings` step: the owner changes the project's own
/// settings. Every value is checked by the rules the file is checked by. A
/// stale revision is `conflict`, and turning `publish` on without naming its
/// URL is `bad_request` with the sentence that states the URL.
fn project_settings_write(
  control: project_start.Control,
  project: String,
  revision: Int,
  changes: List(protocol.SettingChange),
  publish_to: Option(String),
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use parsed <- result.try(
    list.try_map(changes, setting_change)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  use view <- result.map(
    project_host.change_settings(handle, revision, parsed, publish_to, "owner")
    |> result.map_error(fn(failure) {
      case failure {
        project_host.StaleSettings ->
          Refused(
            "conflict",
            "the settings changed since you read them; read them again",
            [],
          )
        project_host.RefusedSettings(words) -> Refused("bad_request", words, [])
      }
    }),
  )
  #("projects.set_settings", project_settings_wire.view_json(project, view))
}

/// One requested change as the settings code takes it. A key and a value are
/// checked by `project_overrides`, so the refusal is the file's own.
fn setting_change(
  change: protocol.SettingChange,
) -> Result(project_overrides.Change, String) {
  use key <- result.try(project_overrides.key_from_word(change.key))

  // No words is a release, and words must pass the file's rules.
  case change.values {
    None -> Ok(project_overrides.Release(key))
    Some(words) ->
      project_overrides.parse(key, words) |> result.map(project_overrides.Hold)
  }
}

/// The `projects.propose` step: what the table in `project_proposal` reads from
/// the project's repository. Nothing is applied.
fn project_propose(
  control: project_start.Control,
  project: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.map(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  let proposals =
    project_proposal.read(handle.workspace) |> project_proposal.propose
  #(
    "projects.propose",
    project_settings_wire.proposals_json(project, proposals),
  )
}

/// The `projects.set_mode` step: the owner sets one rule's mode. An unknown
/// mode word, an unknown rule, and `auto` without a verdict are `bad_request`,
/// and the message is the actor's sentence.
fn project_set_mode(
  control: project_start.Control,
  project: String,
  rule: String,
  mode: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )

  // The words of a mode are the only ones there are.
  use parsed <- result.try(case mode {
    "off" -> Ok(project_model.Off)
    "observe" -> Ok(project_model.Observe)
    "auto" -> Ok(project_model.Auto)
    "limited" -> Ok(project_model.Limited)
    _ ->
      Error(
        Refused("bad_request", "a mode is off, observe, auto or limited", []),
      )
  })

  use Nil <- result.map(
    project_host.set_mode(handle, rule, parsed, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.set_mode",
    json.Object([
      #("rule", json.String(rule)),
      #("mode", json.String(mode)),
    ]),
  )
}

/// The `projects.label` step: the owner judges one recorded trigger. The two
/// words are `accept` (the project should have taken the trigger on) and
/// `reject` (it should not have). An unknown trigger, or one no rule matched,
/// is `bad_request` with the actor's sentence.
fn project_label(
  control: project_start.Control,
  project: String,
  trigger: String,
  label: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )

  // The two words of a label are the only ones there are.
  use parsed <- result.try(case label {
    "accept" -> Ok(project_model.ShouldAccept)
    "reject" -> Ok(project_model.ShouldNotAccept)
    _ -> Error(Refused("bad_request", "a label is accept or reject", []))
  })

  use Nil <- result.map(
    project_host.label(handle, trigger, parsed, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #(
    "projects.label",
    json.Object([
      #("trigger", json.String(trigger)),
      #("label", json.String(label)),
    ]),
  )
}

/// The `projects.labels` step: the recorded triggers of one rule that want a
/// label, with the labelled count against what a verdict needs.
fn project_labels(
  control: project_start.Control,
  project: String,
  rule: String,
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )

  use body <- result.map(
    project_host.labels(handle, rule, 20)
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.labels", body)
}

/// The `projects.verdict` step: run a verdict for one rule on a lane. A replay
/// run is recorded and answered with its finding. A live run is started and
/// answered with `state: running`, and its finding is recorded when its trials
/// are done. A lane the daemon cannot run, a run already going for the rule,
/// and too few labels are `bad_request` with the sentence saying what is
/// missing.
fn project_verdict(
  control: project_start.Control,
  project: String,
  rule: String,
  lane: Option(String),
  router: Option(String),
) -> Result(#(String, JsonValue), Refused) {
  use handle <- result.try(
    project_book.get(control.book, project)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  use chosen <- result.try(
    project_verdict.lane_of(lane, router, control.jev, fn() {
      control.judge(project)
    })
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )

  use body <- result.map(
    project_host.run_verdict(handle, rule, chosen, "owner")
    |> result.map_error(fn(words) { Refused("bad_request", words, []) }),
  )
  #("projects.verdict", body)
}

/// The `ledger.*` owner commands (protocol-change/086). A member principal is
/// refused as for every owner command, and a daemon with no ledger answers
/// `not_found`. A line the ledger refuses is `ledger_invalid` and the message is
/// the step, which is all a client needs to tell a forged line from a stale one.
fn ledger_command(
  config: Config(instance),
  principal: access.Principal,
  command: protocol.Command,
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(owner(principal) |> result.map_error(control_refusal))
  use handle <- result.try(
    option.to_result(config.ledger, Nil)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )

  // This branch resolves command before the operation continues.
  case command {
    protocol.LedgerAppend(lines) ->
      ledger_control.append(handle, lines)
      |> result.map(fn(body) { #("ledger.append", body) })
      |> result.map_error(ledger_refusal)
    protocol.LedgerEntries(after, limit) ->
      ledger_control.entries(handle, after, limit)
      |> result.map(fn(body) { #("ledger.entries", body) })
      |> result.map_error(ledger_refusal)
    protocol.LedgerHoldings ->
      ledger_control.holdings(handle)
      |> result.map(fn(body) { #("ledger.holdings", body) })
      |> result.map_error(ledger_refusal)
    _ ->
      ledger_control.status(handle)
      |> result.map(fn(body) { #("ledger.status", body) })
      |> result.map_error(ledger_refusal)
  }
}

/// The capability behind `executors.reload`, built by the daemon, which owns the
/// configuration file and the registry of links. The server holds a function
/// and nothing else, as it holds the ledger's handle, so it knows neither the
/// file nor the links.
pub type ExecutorsReload {
  ExecutorsReload(
    /// Rereads the file and reconciles the links, answering the reply body.
    reload: fn() -> Result(JsonValue, ReloadFailure),
  )
}

/// Why a reload gave no reply.
pub type ReloadFailure {
  /// The file, or the table the call would apply, is one the daemon refuses.
  /// Nothing changed, and the reason reaches the client as the message.
  ReloadInvalid(reason: String)

  /// The registry did not answer in time.
  ReloadUnavailable(reason: String)
}

/// The code `executors.reload` answers when the daemon refuses the file. The
/// message is the reason (protocol-change/116).
pub const reload_invalid_code = "reload_invalid"

/// `executors.reload`: owner-only, and `not_found` when the daemon has no
/// configuration file to reread.
fn executors_command(
  config: Config(instance),
  principal: access.Principal,
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(owner(principal) |> result.map_error(control_refusal))
  use capability <- result.try(
    option.to_result(config.executors_reload, Nil)
    |> result.map_error(fn(_) { control_refusal("not_found") }),
  )
  capability.reload()
  |> result.map(fn(body) { #("executors.reload", body) })
  |> result.map_error(reload_refusal)
}

/// The refusal frame of a failed reload.
fn reload_refusal(failure: ReloadFailure) -> Refused {
  // An invalid file has its own code; a silent registry is `unavailable`.
  case failure {
    ReloadInvalid(reason:) -> Refused(reload_invalid_code, reason, [])
    ReloadUnavailable(reason:) -> Refused("unavailable", reason, [])
  }
}

/// The code `ledger.append` answers when a line fails the acceptance procedure.
/// The message is the step (protocol-change/086).
pub const ledger_invalid_code = "ledger_invalid"

/// Ledger refusal keeps this client decision explicit for its callers.
fn ledger_refusal(failure: ledger_control.Failure) -> Refused {
  // This branch resolves failure before the operation continues.
  case failure {
    ledger_control.Invalid(step:) -> Refused(ledger_invalid_code, step, [])
    ledger_control.Unavailable(reason:) -> Refused("unavailable", reason, [])
  }
}

// A refusal as the control socket sends it: the code and its words, and any
// members beyond them. Only the two redirect codes carry members.
type Refused {
  Refused(code: String, message: String, detail: List(#(String, JsonValue)))
}

fn control_refusal(code: String) -> Refused {
  Refused(code, "request refused", [])
}

/// The code `sessions.get` and `sessions.open` answer when the session is not in
/// this daemon's catalogue but another configured orchestrator holds it
/// (protocol-change/078, phase 3).
pub const not_owner_code = "not_owner"

/// The code `sessions.get` and `sessions.open` answer when the session is not in
/// this daemon's catalogue, no orchestrator said it holds it, and some could not
/// be asked (protocol-change/078, phase 3).
pub const owner_unreachable_code = "owner_unreachable"

/// The refusal for a session this daemon does not hold. Only the owner principal
/// is redirected: a member's standing on the session is the owning daemon's to
/// judge, and this one cannot vouch for it. A miss that no orchestrator explains
/// stays `not_found`, and so does a directory that says the session is here after
/// all, which can only be a creation that landed between the two reads and which
/// the client's retry finds.
fn redirected(
  config: Config(instance),
  principal: access.Principal,
  id: String,
  refused: Refused,
) -> Refused {
  // This branch resolves refused code principal kind before the operation continues.
  case refused.code, principal.kind {
    "not_found", access.OwnerPrincipal ->
      // This branch resolves config directory lookup id before the operation continues.
      case config.directory.lookup(id) {
        Ok(session_directory.Elsewhere(owner)) -> not_owner(owner)
        Error(session_directory.Unreachable(names)) -> owner_unreachable(names)
        Error(session_directory.Unavailable(reason:)) -> no_quorum(reason)
        Ok(session_directory.Here) | Error(session_directory.Unknown) -> refused
      }

    code, access.OwnerPrincipal if code == not_owner_code ->
      tombstoned(config, principal, id, refused)
    _, _ -> refused
  }
}

/// The refusal for a session this daemon handed to another orchestrator. Only the
/// owner is told where it went, as for any redirect, and the answer comes from
/// the daemon's own tombstone: the directory answers a session it holds a
/// tombstone for without asking a peer. Anything else is left as it was.
fn tombstoned(
  config: Config(instance),
  principal: access.Principal,
  id: String,
  refused: Refused,
) -> Refused {
  // This branch resolves refused code principal kind before the operation continues.
  case refused.code, principal.kind {
    code, access.OwnerPrincipal if code == not_owner_code ->
      // This branch resolves config directory lookup id before the operation continues.
      case config.directory.lookup(id) {
        Ok(session_directory.Elsewhere(owner)) -> not_owner(owner)
        Ok(session_directory.Here) | Error(_) -> refused
      }

    _, _ -> refused
  }
}

/// The code `sessions.open` answers while the session is being handed to
/// another orchestrator (protocol-change/078, phase 5). It names the
/// orchestrator the session is going to and the move.
pub const moving_code = "moving"

/// A session whose move is in flight cannot be opened, and the refusal says where
/// it is going and which move it is, so a client can wait and then ask again.
fn in_flight(
  state: root.Ready(instance),
  id: String,
  refused: Refused,
) -> Refused {
  // This branch resolves refused code before the operation continues.
  case refused.code {
    code if code == moving_code ->
      // This branch resolves manager custody state registry id before the operation continues.
      case manager.custody(state.registry, id) {
        Ok(catalogue.Moving(op:, to:)) ->
          Refused(
            moving_code,
            "this session is being moved to another orchestrator",
            [
              #("orchestrator", json.String(to)),
              #("op", json.String(op)),
            ],
          )
        Ok(_) | Error(_) -> refused
      }

    _ -> refused
  }
}

/// Words a `busy` refusal of archive, restore and delete. The code is
/// unchanged. The refusal has two causes the owner can act on: the session is
/// open here, or it was imported and its origin has not yet said it retired the
/// move that brought it (`inbound_settled`).
fn busy_in_words(refused: Refused) -> Refused {
  case refused.code {
    "busy" ->
      Refused(
        "busy",
        "the session is open here, or the orchestrator it was moved from has "
          <> "not finished handing it over; stop it, or ask again later",
        [],
      )
    _ -> refused
  }
}

/// Formulates a refusal response redirecting requests to the current cluster owner.
fn not_owner(owner: orchestrators.Orchestrator) -> Refused {
  // This branch resolves owner address before the operation continues.
  let address = case owner.address {
    Some(address) -> [#("address", json.String(address))]
    None -> []
  }

  Refused(not_owner_code, "this session is owned by another orchestrator", [
    #("orchestrator", json.String(owner.name)),
    ..address
  ])
}

/// The code a directory member answers when the session directory could not
/// be read or could not commit in time (protocol-change/083).
pub const no_quorum_code = "no_quorum"

/// The `deployment.status` read. The daemon connects only to the nodes of its own
/// configuration: the request's `node` key is resolved against that configuration
/// before anything is dialled, so an unknown key is `not_found` and connects to
/// nobody. The daemon is an orchestrator, and a directory member as well when it
/// stands in the cluster.
fn deployment_status(
  config: Config(instance),
  node: Option(String),
) -> Result(#(String, JsonValue), String) {
  // This branch resolves config directory standing before the operation continues.
  let roles = case config.directory.standing {
    session_directory.Member(..) -> [
      deployment.OrchestratorRole,
      deployment.MemberRole,
    ]
    session_directory.NotMember -> [deployment.OrchestratorRole]
  }

  let orchestrators = roster.rows(config.movers.orchestrators)
  deployment.status(
    config.deployment,
    roles,
    orchestrators,
    roster.rows(config.executors),
    config.pools,
    node,
  )
  |> result.replace_error("not_found")
  |> result.map(fn(snapshot) {
    #(
      "deployment.status",
      deployment.to_json(snapshot, bootstrap.system_time_ms())
        |> with_footing(node, config.deployment)
        |> with_spawning(
          node,
          spawn_pairing.pairings(orchestrators, config.deployment.spawners),
        )
        |> with_ledger(node, config.ledger),
    )
  })
}

/// The whole-deployment read says which directions of spawning this daemon has
/// configured with each peer orchestrator: whether it can spawn on the peer, and
/// whether the peer can spawn here and with what `seed`, with the table to add
/// when only one direction exists (`client/spawn_pairing`). It is read from the
/// daemon's own configuration and writes nothing. A read that names one node is
/// about that node and carries nothing about the asking daemon, and a client that
/// does not know the member ignores it.
fn with_spawning(
  body: JsonValue,
  node: Option(String),
  found: List(spawn_pairing.Pairing),
) -> JsonValue {
  // The member joins the overview only, beside the facts of the asking daemon.
  case body, node {
    json.Object(fields), None ->
      json.Object(
        list.append(fields, [#("spawning", spawn_pairing.to_json(found))]),
      )
    _, _ -> body
  }
}

/// The whole-deployment read says whether this daemon runs with distribution,
/// and the machine's host name when the daemon could read it (protocol-change/085,
/// the addendum of 2026-10-19). Without distribution the daemon's node name is one
/// the BEAM made up, which the Admin page does not show, and the page draws one
/// card for this machine, titled by the host name. A read that names one node is
/// about that node and carries nothing about the asking daemon.
fn with_footing(
  body: JsonValue,
  node: Option(String),
  reach: deployment.Reach,
) -> JsonValue {
  // This branch resolves reach host before the operation continues.
  let host = case reach.host {
    Some(name) -> [#("host", json.String(name))]
    None -> []
  }

  // This branch resolves body node before the operation continues.
  case body, node {
    json.Object(fields), None ->
      json.Object(
        list.flatten([
          fields,
          [
            #(
              "distribution",
              json.String(deployment.footing_word(reach.footing)),
            ),
          ],
          host,
        ]),
      )
    _, _ -> body
  }
}

/// A daemon that runs from a membership ledger adds the ledger's own status to
/// the whole-deployment read, so that one command shows whether a change has
/// reached the members (protocol-change/086, phase 2). It is the body of
/// `ledger.status`, which is bounded by the ledger's member limit. A read that
/// names one node, and a ledger that does not answer, add nothing: the member is
/// optional, and an absent one reads as unknown.
fn with_ledger(
  body: JsonValue,
  node: Option(String),
  handle: Option(ledger_control.Handle),
) -> JsonValue {
  // This branch resolves body node handle before the operation continues.
  case body, node, handle {
    json.Object(fields), None, Some(handle) ->
      // This branch resolves ledger_control status handle before the operation continues.
      case ledger_control.status(handle) {
        Ok(status) -> json.Object(list.append(fields, [#("ledger", status)]))
        Error(_) -> body
      }

    _, _, _ -> body
  }
}

fn no_quorum(reason: String) -> Refused {
  Refused(no_quorum_code, "the session directory cannot answer: " <> reason, [])
}

/// Formulates a refusal response indicating the remote cluster owner is unreachable.
fn owner_unreachable(names: List(String)) -> Refused {
  Refused(
    owner_unreachable_code,
    "the orchestrator that owns this session could not be reached",
    [#("orchestrators", json.Array(list.map(names, json.String)))],
  )
}

/// The code `sessions.move` answers when the destination is not one of the
/// `[orchestrators.<name>]` the daemon's configuration defines (protocol-change/078,
/// phase 5).
pub const orchestrator_unknown_code = "orchestrator_unknown"

/// The code `create_session` answers when the profile a creation names is not
/// one its configuration defines.
pub const unknown_profile_code = "unknown_profile"

/// The code `create_session` answers when the model key a creation names is not
/// one its configuration defines (protocol-change/080).
pub const unknown_model_code = "unknown_model"

/// The code `create_session` answers when a creation names an executor that
/// the daemon's configuration does not define (protocol-change/078).
pub const executor_unknown_code = "executor_unknown"

/// The code `create_session` answers when a creation names a pool that the
/// daemon's configuration does not define (protocol-change/078).
pub const pool_unknown_code = "pool_unknown"

/// The code `create_session` answers when a creation names a profile or a model
/// and the configuration it would load cannot be read or parsed. Nothing was
/// looked up, so `unknown_profile` would blame the name for the file.
pub const unusable_configuration_code = "unusable_configuration"

/// The code for a refused profile or model, the same for a session's creation
/// and a project's.
fn choice_refusal_code(refusal: profiles.Refusal) -> String {
  case refusal {
    profiles.UnknownProfile(_) -> unknown_profile_code
    profiles.UnknownModel(_) -> unknown_model_code
    profiles.UnusableConfiguration(_) -> unusable_configuration_code
  }
}

/// A refused creation's code and message. An unknown profile, an unknown model,
/// an unusable configuration, an unknown executor and an unknown pool are the
/// refusals that say more than "request refused": the owner who mistyped a name
/// needs the names that exist, the owner whose file does not parse needs the key
/// it names, and the owner who named an executor or a pool needs to know it is
/// the configuration that lacks it. The caller is the owner because
/// `create_session` checks that first. The message is worded again here, from
/// the same check, rather than carried out of `create_session`, so that
/// function's error stays the single code the home page's creation shares.
fn choice_refusal(
  config: Config(instance),
  configuration: String,
  profile: Option(String),
  model: Option(String),
  code: String,
) -> Refused {
  // This branch resolves code before the operation continues.
  case code {
    "unknown_profile" | "unknown_model" | "unusable_configuration" -> {
      // This branch resolves configuration before the operation continues.
      let canonical = case configuration {
        "" -> ""
        path -> bootstrap.canonical_path(path) |> result.unwrap(path)
      }

      // This branch resolves the input state before the operation continues.
      let words = case
        profiles.check_choice(
          profiles.effective(canonical, config.domain_configuration),
          profile,
          model,
        )
      {
        Error(refusal) -> profiles.refusal_message(refusal)
        Ok(Nil) -> "request refused"
      }

      Refused(code, words, [])
    }

    "executor_unknown" ->
      Refused(
        code,
        "no executor with that name is configured on this daemon",
        [],
      )

    "pool_unknown" ->
      Refused(code, "no pool with that name is configured on this daemon", [])

    "not_a_repository" ->
      Refused(
        code,
        "a worktree needs a folder that is the top of a Git repository's main checkout, with a .git directory",
        [],
      )

    _ -> control_refusal(code)
  }
}

/// Dispatches control commands across session, placement, and peer management domains.
fn dispatch_class(
  config: Config(instance),
  state: root.Ready(instance),
  digest,
  principal,
  reply_to: Int,
  command,
) {
  // Owner-only filesystem choices are canonicalized on the host. Participant
  // authority is narrower: an operator may open a granted identity, but cannot
  // choose another workspace, configuration, or durable default.
  case command {
    protocol.InspectPeers(source, strand, after, supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      use endpoint <- result.try(peer_endpoint(config, state.registry, source))
      use metadata <- result.try(
        manager.get(state.registry, source)
        |> result.map(view_json)
        |> result.map_error(error_code),
      )
      let directory = peer_directory(config, state.registry)
      use empty_frame <- result.try(
        protocol.event(Some(reply_to), "peers.inspect", json.Null)
        |> result.map_error(fn(_) { "invalid inspection frame" }),
      )
      let body_budget = 60_000 - string.byte_size(empty_frame) + 4
      peers.inspect(
        peers.Wiring(endpoint, metadata, Some(directory)),
        strand,
        after,
        body_budget,
      )
      |> result.map(fn(value) { #("peers.inspect", value) })
    }
    protocol.LinkPeers(source, from, target, to, wake, supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      use source <- result.try(peer_endpoint(config, state.registry, source))
      use target <- result.try(
        link_target(config, state.registry, target) |> peer_mail.plain,
      )
      peers.link(source, target, from, to, wake)
      |> result.map(fn(value) { #("peers.link", value) })
    }
    protocol.SendPeer(source, from, target, to, id, text, supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      use source <- result.try(peer_endpoint(config, state.registry, source))
      let directory = peer_directory(config, state.registry)
      peers.send(
        peers.Wiring(source, json.Null, Some(directory)),
        from,
        target,
        to,
        id,
        text,
      )
      |> result.map(fn(value) { #("peers.send", value) })
    }
    protocol.UnlinkPeers(source, from, target, to, supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      use source <- result.try(peer_endpoint(config, state.registry, source))
      let directory = peer_directory(config, state.registry)
      let answer = peers.unlink_session(directory, source, from, target, to)
      answer |> result.map(fn(value) { #("peers.unlink", value) })
    }
    protocol.RenameSession(id, name, supplied) -> {
      manager.rename(state.registry, digest, supplied, id, name)
      |> result.map_error(admin_error_code)
      |> result.map(fn(view) { #("sessions.rename", view_json(view)) })
    }
    protocol.ArchiveSession(id, supplied) -> {
      manager.set_visibility(
        state.registry,
        digest,
        supplied,
        id,
        catalogue.Archived,
      )
      |> result.map_error(admin_error_code)
      |> result.map(fn(view) { #("sessions.archive", view_json(view)) })
    }
    protocol.RestoreSession(id, supplied) -> {
      manager.set_visibility(
        state.registry,
        digest,
        supplied,
        id,
        catalogue.Active,
      )
      |> result.map_error(admin_error_code)
      |> result.map(fn(view) { #("sessions.restore", view_json(view)) })
    }
    protocol.ListArchivedSessions(after, revision) -> {
      use #(current, views) <- result.try(
        manager.archived_page(state.registry, digest, after:)
        |> result.map_error(admin_error_code),
      )
      use Nil <- result.try(check_revision(revision, current))
      use bounded <- result.try(page_prefix(views, 60_000, [], view_json))
      Ok(#("sessions.archived", page_body(bounded, current, view_json)))
    }
    protocol.IsolateSession(id, supplied) -> {
      use selected <- result.try(
        manager.isolate(state.registry, digest, supplied, id, state.state_root)
        |> result.map_error(admin_error_code),
      )
      Ok(#(
        "sessions.isolate",
        json.Object([
          #("session_id", json.String(id)),
          #("domain_scope", json.String(scope_text(selected.scope))),
        ]),
      ))
    }
    protocol.Invite(session_id, id, name, role, requested, supplied) -> {
      use Nil <- result.try(owner(principal))
      use #(enrollment, issued) <- result.try(enrollment(requested))
      admin_result(
        state,
        digest,
        supplied,
        manager.Invite(id, name, enrollment, session_id, role),
        "sessions.invite",
        issued,
      )
    }
    protocol.RotateCredential(id, requested, supplied) -> {
      use Nil <- result.try(owner(principal))
      use #(enrollment, issued) <- result.try(enrollment(requested))
      admin_result(
        state,
        digest,
        supplied,
        manager.RotateMember(id, enrollment),
        "credentials.rotate",
        issued,
      )
    }
    protocol.SetRole(session_id, id, role, supplied) ->
      admin_result(
        state,
        digest,
        supplied,
        manager.SetRole(id, session_id, role),
        "sessions.set_role",
        None,
      )
    protocol.RevokeMembership(session_id, id, supplied) ->
      admin_result(
        state,
        digest,
        supplied,
        manager.RevokeMembership(id, session_id),
        "sessions.revoke",
        None,
      )
    protocol.RevokeCredentials(id, supplied) ->
      admin_result(
        state,
        digest,
        supplied,
        manager.RevokeMember(id),
        "credentials.revoke",
        None,
      )
    protocol.ListPrincipals(after) -> {
      use Nil <- result.try(owner(principal))
      use page <- result.try(
        manager.principal_page(
          state.registry,
          digest,
          after:,
          now_ms: bootstrap.system_time_ms(),
        )
        |> result.map_error(admin_error_code),
      )
      let rows =
        list.map(page.entries, fn(row) {
          #(row.principal.id, listing_json(row))
        })
      use #(bounded, more) <- result.try(bounded_rows(rows, page.remainder))
      Ok(#(
        "principals.list",
        json.Object(list.append(
          [#("principals", json.Array(list.map(bounded, pair.second)))],
          next_field(bounded, more),
        )),
      ))
    }

    // A principal's browser logins (protocol-change/065, PR 8). A member reads its
    // own; the owner may name any principal. The registry reauthenticates the
    // caller and applies that rule in its own dispatch, and a member naming
    // another principal is `forbidden`. A row is a fingerprint and times, never a
    // token.
    protocol.CredentialSignins(target, after) -> {
      use #(id, page) <- result.try(
        manager.signins(
          state.registry,
          digest,
          target,
          after:,
          now_ms: bootstrap.system_time_ms(),
        )
        |> result.map_error(admin_error_code),
      )
      let rows =
        list.map(page.entries, fn(row) { #(row.fingerprint, signin_json(row)) })
      use #(bounded, more) <- result.try(bounded_rows(rows, page.remainder))
      Ok(#(
        "credentials.signins",
        json.Object(list.append(
          [
            #("principal_id", json.String(id)),
            #("signins", json.Array(list.map(bounded, pair.second))),
          ],
          next_field(bounded, more),
        )),
      ))
    }
    protocol.RevokeLogin(target, fingerprint, supplied) -> {
      use #(id, revoked) <- result.map(
        manager.revoke_login(
          state.registry,
          digest,
          supplied,
          target,
          fingerprint,
        )
        |> result.map_error(admin_error_code),
      )
      ui_login.revoked(id, revoked)

      // The pages the login opened end with it. A daemon serving no web view
      // has none.
      case config.ui {
        Some(ui) ->
          ui_sessions.end_login(ui.sessions, access.fingerprint(revoked))
        None -> Nil
      }

      #(
        "credentials.revoke_login",
        json.Object([
          #("principal_id", json.String(id)),
          #("fingerprint", json.String(fingerprint)),
        ]),
      )
    }

    // A principal's display name (protocol-change/065, PR 10). A member omits the
    // principal and renames itself, and the owner may name any principal and
    // itself. The registry reauthenticates the caller and applies that rule in
    // its own dispatch, so a member naming another principal is `forbidden`. The
    // name is judged there too, by the rule a claim's chosen name is, and a name
    // it refuses is `invalid_name`. The reply names the principal and the name as
    // stored, which is the trimmed text.
    protocol.RenamePrincipal(target, name, supplied) -> {
      use renamed <- result.map(
        manager.rename_principal(state.registry, digest, supplied, target, name)
        |> result.map_error(rename_error_code),
      )
      #(
        "principals.rename",
        json.Object([
          #("principal_id", json.String(renamed.id)),
          #("name", json.String(renamed.display_name)),
        ]),
      )
    }
    protocol.PrincipalMemberships(id, after) -> {
      use Nil <- result.try(owner(principal))
      use page <- result.try(
        manager.membership_page(state.registry, digest, id, after:)
        |> result.map_error(admin_error_code),
      )
      let rows =
        list.map(page.entries, fn(row) {
          #(row.session_id, membership_json(row))
        })
      use #(bounded, more) <- result.try(bounded_rows(rows, page.remainder))
      Ok(#(
        "principals.memberships",
        json.Object(list.append(
          [
            #("principal_id", json.String(id)),
            #("memberships", json.Array(list.map(bounded, pair.second))),
          ],
          next_field(bounded, more),
        )),
      ))
    }
    protocol.SessionMembers(id, after) -> {
      use Nil <- result.try(owner(principal))
      use page <- result.try(
        manager.session_member_page(state.registry, digest, id, after:)
        |> result.map_error(admin_error_code),
      )
      let rows =
        list.map(page.page.entries, fn(row) {
          #(row.principal_id, member_json(row))
        })
      use #(bounded, more) <- result.try(bounded_rows(rows, page.page.remainder))
      Ok(#(
        "sessions.members",
        json.Object(list.append(
          [
            #("session_id", json.String(id)),
            #("scope", json.String(scope_text(page.scope))),
            #("members", json.Array(list.map(bounded, pair.second))),
          ],
          next_field(bounded, more),
        )),
      ))
    }
    protocol.Status -> {
      use summary <- result.try(
        manager.summary(state.registry) |> result.map_error(error_code),
      )
      Ok(#(
        "status",
        json.Object([
          #("ready", json.Bool(summary.admission == manager.Accepting)),
          #("epoch", json.String(state.epoch)),
          #("capacity", json.Int(summary.capacity)),
          #("occupied", json.Int(summary.occupied)),
          #("opening", json.Int(summary.opening)),
          #("resident", json.Int(summary.resident)),
          #("stopping", json.Int(summary.stopping)),
          #("blocked", json.Int(summary.blocked)),
          #("domain_capacity", json.Int(summary.domain_capacity)),
          #("domain_occupied", json.Int(summary.domain_occupied)),
          #("domain_blocked", json.Int(summary.domain_blocked)),
        ]),
      ))
    }

    // A ticket for this principal's browser to open one session's page. It
    // is minted only for a member of that session, and records the digest of
    // the credential asking, so every later check of the page re-checks it.
    // Its reach is `OneSession`: the page it opens draws nothing that names
    // another session unless the page's own role already did.
    protocol.UiLink(Some(id), page: ceiling, remember: _) -> {
      use ui <- result.try(option.to_result(config.ui, "unavailable"))
      use _ <- result.try(authorized(state, digest, id))
      use issued <- result.map(mint_link(
        ui,
        ui_sessions.Grant(
          scope: ui_sessions.Session(id),
          credential: digest,
          principal: principal.id,
          ceiling:,
          reach: ui_sessions.OneSession,
          origin: ui_sessions.Fresh,
          remember: ui_sessions.Forgotten,
        ),
      ))
      link_reply(page.exchange_path(id, issued.ticket), issued)
    }

    // A ticket for the principal's home page (protocol-change/065). No
    // membership is checked, since the home is bound to no session: the
    // credential that authenticated this control connection is the whole of
    // what the ticket records, and what the home lists is read with that
    // digest on every refresh, so it is what the principal may see then.
    protocol.UiLink(None, page: ceiling, remember:) -> {
      use ui <- result.try(option.to_result(config.ui, "unavailable"))

      // The exchange sets a browser login unless the launcher declined it, so
      // the next visit needs no `loom ui`. The ticket is `Fresh`: someone who
      // holds a credential asked for it a moment ago.
      let remember = case remember {
        option.Some(protocol.Forget) -> ui_sessions.Forgotten
        option.Some(protocol.Remember) | option.None -> ui_sessions.Remembered
      }

      use issued <- result.map(mint_link(
        ui,
        ui_sessions.Grant(
          scope: ui_sessions.Home,
          credential: digest,
          principal: principal.id,
          ceiling:,
          reach: ui_sessions.Workspace,
          origin: ui_sessions.Fresh,
          remember:,
        ),
      ))
      link_reply(page.home_exchange_path(issued.ticket), issued)
    }

    // A device link for `loom ui --device` (protocol-change/052, the
    // addendum): the home ticket above, always `Remembered`, minted to live
    // the device link's ten minutes so the person can carry it to a phone.
    // The credential that asked holds the same power to mint a home link
    // every minute, so the page's grant allowance, which keeps a stolen page
    // from minting credentials, is not spent here. The reply is the ordinary
    // `ui.link` reply, whose `expires_in_ms` says how long the ticket lives.
    protocol.DeviceLink(page: ceiling) -> {
      use ui <- result.try(option.to_result(config.ui, "unavailable"))
      use issued <- result.map(
        ui_sessions.mint_carried(
          ui.sessions,
          ui_sessions.Grant(
            scope: ui_sessions.Home,
            credential: digest,
            principal: principal.id,
            ceiling:,
            reach: ui_sessions.Workspace,
            origin: ui_sessions.Fresh,
            remember: ui_sessions.Remembered,
          ),
        )
        |> result.replace_error("unavailable"),
      )
      link_reply(page.home_exchange_path(issued.ticket), issued)
    }
    protocol.ListSessions(after, revision) -> {
      use #(current, views) <- result.try(
        manager.authorized_page(state.registry, digest, after:)
        |> result.map_error(error_code),
      )
      use Nil <- result.try(check_revision(revision, current))

      // One custody read for the page, so the byte bound below counts the
      // `moving` and `moved` members a row carries.
      use custodies <- result.try(
        manager.custodies(
          state.registry,
          list.map(views, fn(view) { view.registration.id }),
        )
        |> result.map_error(error_code),
      )
      let standings =
        project_start.standings(
          state.registry,
          list.map(views, fn(view) { view.registration.id }),
        )
      let worktrees =
        manager.worktree_bases(
          state.registry,
          list.map(views, fn(view) { view.registration.id }),
        )
        |> result.unwrap([])
      let encode = listed_json(custodies, standings, worktrees)
      use bounded <- result.try(page_prefix(views, 60_000, [], encode))
      Ok(#("sessions.list", page_body(bounded, current, encode)))
    }
    protocol.SessionActivity(sessions, supplied) -> {
      use Nil <- result.try(epoch(state, supplied))

      // A member is asked about only the sessions its credential holds; the
      // rest are dropped as unknown identities are (protocol-change/050, the
      // addendum on members).
      let rows =
        activity(config, state.registry, held(state.registry, digest, sessions))
      let body = json.Object([#("activity", json.Array(rows))])

      // Each row is bounded, so the reply fits by construction; the check
      // keeps that arithmetic honest if a bound above ever moves.
      use frame <- result.try(
        protocol.event(Some(reply_to), "sessions.activity", body)
        |> result.replace_error("metadata_too_large"),
      )

      // This branch resolves string byte_size frame 60_000 before the operation continues.
      case string.byte_size(frame) <= 60_000 {
        True -> Ok(#("sessions.activity", body))
        False -> Error("metadata_too_large")
      }
    }
    protocol.SessionAttention(sessions, supplied) -> {
      use Nil <- result.try(epoch(state, supplied))

      // A member is asked about only the sessions its credential holds, as for
      // `sessions.activity`: an identity it does not hold is dropped as an
      // unknown one is, so the reply never tells the two apart.
      let rows =
        attention_rows(
          config,
          state.registry,
          held(state.registry, digest, sessions),
        )
      let body = json.Object([#("attention", json.Array(rows))])
      use frame <- result.try(
        protocol.event(Some(reply_to), "sessions.attention", body)
        |> result.replace_error("metadata_too_large"),
      )

      // A frame over the bound is refused rather than sent.
      case string.byte_size(frame) <= 60_000 {
        True -> Ok(#("sessions.attention", body))
        False -> Error("metadata_too_large")
      }
    }
    protocol.SavedAttention(sessions, supplied) -> {
      use Nil <- result.try(epoch(state, supplied))

      // A member is asked about only the sessions its credential holds, as for
      // `sessions.attention`; the read is the home page's (`saved_rows`), and a
      // catalogue that cannot be read is `unavailable`, never a list of sessions
      // with nothing open.
      use rows <- result.try(
        saved_rows(state.registry, digest, sessions)
        |> result.replace_error("unavailable"),
      )
      let body =
        json.Object([#("saved", json.Array(list.map(rows, saved_json)))])
      use frame <- result.try(
        protocol.event(Some(reply_to), "sessions.saved_attention", body)
        |> result.replace_error("metadata_too_large"),
      )

      // A frame over the bound is refused rather than sent.
      case string.byte_size(frame) <= 60_000 {
        True -> Ok(#("sessions.saved_attention", body))
        False -> Error("metadata_too_large")
      }
    }
    protocol.GetSession(id) -> {
      use _ <- result.try(authorized(state, digest, id))
      manager.get(state.registry, id)
      |> result.map_error(error_code)
      |> result.try(fn(view) {
        use body <- result.map(owner_view(state, principal, view))
        #("sessions.get", with_custody(state, id, body))
      })
    }
    protocol.WorkspaceDefault(workspace) -> {
      use Nil <- result.try(owner(principal))
      manager.workspace_default(state.registry, workspace)
      |> result.map_error(error_code)
      |> result.map(fn(view) { #("sessions.default", view_json(view)) })
    }
    protocol.SetDefault(workspace, id) -> {
      use Nil <- result.try(owner(principal))
      manager.set_default(state.registry, workspace, id)
      |> result.map_error(error_code)
      |> result.map(fn(view) { #("sessions.set_default", view_json(view)) })
    }
    protocol.CreateSession(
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
    ) ->
      create_session_in(
        config,
        state.registry,
        state.sessions_directory,
        principal,
        project,
        manager.Creation(
          key,
          workspace,
          name,
          configuration,
          profile,
          model,
          option.unwrap(executor, ""),
          option.unwrap(pool, ""),
          agency,
          worktree,
        ),
        scope,
      )
      |> result.map(fn(view) {
        #("sessions.create", created_json(view, worktree, project))
      })
    protocol.OpenSession(id, supplied) -> {
      use Nil <- result.try(epoch(state, supplied))
      use #(_, authority) <- result.try(authorized(state, digest, id))
      use Nil <- result.try(operator(authority))
      manager.open(state.registry, id)
      |> result.map_error(error_code)
      |> result.map(fn(status) { #("sessions.open", status_json(status)) })
    }
    protocol.StopSession(id, supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))

      // A stop ends the session's slot for good, and a worker that was stopped
      // reads as lost with no cause of its own. The line names who asked, so a
      // stop that nobody remembers making can be attributed afterwards.
      log.info(log.erlang(threshold: level.Info), "daemon.session_stop", [
        field.ident("principal", principal.id),
        field.ident("session", id),
        field.ident("via", "control"),
      ])
      manager.stop_session(state.registry, id)
      |> result.map_error(error_code)
      |> result.map(fn(status) { #("sessions.stop", status_json(status)) })
    }
    protocol.DeleteSession(id, supplied) -> {
      // A session imported from an orchestrator that has not retired its move is
      // busy: deleting it would be undone by that orchestrator's retry. The
      // question crosses the network, so only the owner holding a current epoch
      // may cause it; the registry decides both again inside its own turn.
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      use Nil <- result.try(
        inbound_settled(config, state.registry, id)
        |> result.map_error(fn(_) { admin_error_code(manager.AdminBusy) }),
      )
      use through_directory <- result.try(deleted_through_directory(
        config,
        state,
        digest,
        supplied,
        id,
      ))

      // Owner, epoch and the busy check are all re-decided inside the
      // registry's own dispatch; the check here would only widen the window
      // between deciding and removing.
      use registration <- result.try(case through_directory {
        Some(registration) -> Ok(registration)
        None ->
          manager.delete_session(
            state.registry,
            digest,
            supplied,
            id,
            state.sessions_directory,
          )
          |> result.map_error(admin_error_code)
      })

      // A deleted local session's record is removed best-effort and not waited
      // for. One left behind names this daemon, which answers `not_found`.
      case registration.executor, registration.pool {
        "", "" -> config.movers.forget(registration.id)
        _, _ -> Nil
      }

      Ok(#(
        "sessions.delete",
        json.Object([
          #("session_id", json.String(registration.id)),
          #("workspace", json.String(registration.workspace)),
          #("name", json.String(registration.name)),
        ]),
      ))
    }
    protocol.GetOperation(id, operation, supplied) -> {
      use Nil <- result.try(epoch(state, supplied))
      use _ <- result.try(authorized(state, digest, id))
      manager.operation(state.registry, id, operation)
      |> result.map_error(error_code)
      |> result.map(fn(view) { #("operations.get", view_json(view)) })
    }
    protocol.DirectoryStatus -> {
      use Nil <- result.try(owner(principal))

      // This branch resolves config directory standing before the operation continues.
      case config.directory.standing {
        session_directory.NotMember -> Error("not_found")
        session_directory.Member(status:) ->
          Ok(#("directory.status", deployment.directory_status_json(status())))
      }
    }
    protocol.DeploymentStatus(node) -> {
      use Nil <- result.try(owner(principal))
      deployment_status(config, node)
    }

    // The other orchestrators' sessions, asked at the connection layer of the
    // daemon's own configuration. The key is resolved against the configured
    // orchestrators inside `elsewhere.read`, before anything is dialled.
    protocol.SessionsElsewhere(orchestrator, after) -> {
      use Nil <- result.try(owner(principal))
      elsewhere.read(
        config.deployment,
        roster.rows(config.movers.orchestrators),
        orchestrator,
        after,
      )
      |> result.replace_error("not_found")
      |> result.map(fn(body) { #("sessions.elsewhere", body) })
    }

    // Served by `ledger_command` in `dispatch`, because a refusal there names
    // a step and this function's refusals are bare codes. They never reach here.
    // The two move commands are served by `move_command` and `abandon_command`
    // for the same reason: a refusal of a move carries its cause in words.
    protocol.LedgerAppend(..)
    | protocol.LedgerEntries(..)
    | protocol.LedgerStatus
    | protocol.LedgerHoldings
    | protocol.ReloadExecutors
    | protocol.MoveSession(..)
    | protocol.AbandonMove(..) -> Error("unavailable")

    // The project commands are served by `dispatch` and never reach here.
    protocol.CreateProject(..)
    | protocol.ListProjects(..)
    | protocol.GetProject(..)
    | protocol.UpdateProject(..)
    | protocol.ArchiveProject(..)
    | protocol.RestoreProject(..)
    | protocol.AddProjectSession(..)
    | protocol.RemoveProjectSession(..)
    | protocol.ProjectBoard(..)
    | protocol.ProjectConversation(..)
    | protocol.ProjectTeams(..)
    | protocol.PostToProject(..)
    | protocol.ReactInProject(..)
    | protocol.RelayToProject(..)
    | protocol.ReadRelayOutbox(..)
    | protocol.ReadToolCalls(..)
    | protocol.ReportRelayOutcome(..)
    | protocol.BringTeam(..)
    | protocol.EndTeam(..)
    | protocol.StopTicket(..)
    | protocol.ProjectTicket(..)
    | protocol.AnswerQuestion(..)
    | protocol.CloseTicket(..)
    | protocol.RetryTicket(..)
    | protocol.RecheckTicket(..)
    | protocol.ProjectSettings(..)
    | protocol.SetProjectSettings(..)
    | protocol.ProposeProject(..)
    | protocol.RequeueTrigger(..)
    | protocol.SetProjectMode(..)
    | protocol.LabelTrigger(..)
    | protocol.ProjectLabels(..)
    | protocol.RunProjectVerdict(..)
    | protocol.PublishTicket(..)
    | protocol.LandTicket(..)
    | protocol.SettleReply(..)
    | protocol.DropNote(..)
    | protocol.ProjectReminders(..)
    | protocol.SetReminder(..)
    | protocol.DropReminder(..)
    | protocol.ProjectRoutines(..)
    | protocol.ProjectLookups(..)
    | protocol.AcceptLookup(..)
    | protocol.ProjectRoutine(..)
    | protocol.CreateRoutine(..)
    | protocol.SettleRoutine(..)
    | protocol.DropRoutine(..)
    | protocol.SettleProposal(..)
    | protocol.ProjectFiles(..)
    | protocol.ProjectFileVersions(..)
    | protocol.PinProjectFile(..)
    | protocol.RemoveProjectFile(..)
    | protocol.RestoreProjectFile(..)
    | protocol.ClearProjectFileHistory(..) -> Error("unavailable")

    // The attention reads that refuse in words are served by `dispatch` too.
    protocol.ReadAttention(..)
    | protocol.ReadApprovals(..)
    | protocol.SessionBrief(..)
    | protocol.SessionTimeline(..)
    | protocol.SessionSpan(..)
    | protocol.ReviewSession(..)
    | protocol.CloseFind(..)
    | protocol.DismissStuck(..)
    | protocol.AnswerAsk(..) -> Error("unavailable")
    protocol.Shutdown(supplied) -> {
      use Nil <- result.try(owner(principal))
      use Nil <- result.try(epoch(state, supplied))
      Ok(#(
        "daemon.shutdown",
        json.Object([#("state", json.String("draining"))]),
      ))
    }
  }
}

/// A session this daemon imported cannot be handed on, or deleted, until the
/// orchestrator it came from has retired the move that brought it here. Until
/// then that orchestrator still holds the session as `moving`, and its mover may
/// yet ask this one to activate it. Beginning a move here replaces the `imported`
/// row with `moving`, and a move that is then abandoned deletes that row, so the
/// activation of the first move would be refused for a conflict and the source
/// would abandon its move as well: both sides resident. A delete removes the row
/// outright, so the source's retry finds nothing, sends the file again and
/// imports it afresh, and the delete is undone. The origin's port answers `Moved`
/// only after its own row says so, and a retired source never holds the session
/// again under that move, so one answer decides and there is no race to lose. The
/// ask runs here, outside the registry's turn, because it crosses the network.
/// Silence, an origin this daemon no longer lists, and any other answer say the
/// session is not settled yet, and the caller refuses in the words of its own
/// command: the owner asks again later.
fn inbound_settled(
  config: Config(instance),
  registry: manager.Manager(instance),
  id: String,
) -> Result(Nil, Unsettled) {
  let movers = config.movers

  // This branch resolves config directory ownership before the operation continues.
  case config.directory.ownership {
    // On a directory member the origin's retry cannot undo anything here: it
    // abandons only by a compare-and-set that expects its own moving record,
    // which fails once this daemon activated the session, so there is nothing
    // to wait for (protocol-change/083).
    Some(_) -> Ok(Nil)
    None -> inbound_settled_by_rows(movers, registry, id)
  }
}

/// Verifies whether an inbound session move has settled by inspecting active movers.
fn inbound_settled_by_rows(
  movers: session_movers.Control,
  registry: manager.Manager(instance),
  id: String,
) -> Result(Nil, Unsettled) {
  // This branch resolves manager custody registry id before the operation continues.
  case manager.custody(registry, id) {
    Ok(catalogue.Imported(from:, ..)) ->
      // This branch resolves orchestrators find roster rows movers orchestrators from before the operation continues.
      case orchestrators.find(roster.rows(movers.orchestrators), from) {
        Ok(origin) ->
          // This branch resolves movers holds origin id before the operation continues.
          case movers.holds(origin, id) {
            Ok(orchestrator_port.Moved(..)) -> Ok(Nil)
            Ok(orchestrator_port.Owned)
            | Ok(orchestrator_port.NotOwned)
            | Error(Nil) -> Error(Unsettled)
          }

        Error(Nil) -> Error(Unsettled)
      }

    Ok(catalogue.Resident)
    | Ok(catalogue.Moving(..))
    | Ok(catalogue.Moved(..))
    | Error(_) -> Ok(Nil)
  }
}

/// A delete of a remote session on a directory member (protocol-change/083).
/// The deletion mark is written in the registry turn that finds no slot open,
/// then the record is deleted on the condition that it names this daemon as
/// serving, then the registration, the mark and the file go, and the deleted
/// registration is returned. A local session, or a daemon that is not a member,
/// is `Ok(None)` with nothing done, and the ordinary delete runs.
fn deleted_through_directory(
  config: Config(instance),
  state: root.Ready(instance),
  digest: access.Digest,
  supplied: String,
  id: String,
) -> Result(Option(catalogue.Registration), String) {
  // This branch resolves config directory ownership manager get state registry id before the operation continues.
  case config.directory.ownership, manager.get(state.registry, id) {
    Some(ownership), Ok(manager.View(registration:, ..))
      if registration.executor != "" || registration.pool != ""
    -> {
      use marked <- result.try(
        manager.begin_delete(state.registry, digest, supplied, id)
        |> result.map_error(admin_error_code),
      )
      deletion.finish(
        state.registry,
        state.sessions_directory,
        ownership,
        marked.id,
      )
      |> result.map(Some)
      |> result.map_error(deletion_code)
    }
    _, _ -> Ok(None)
  }
}

/// Maps session deletion refusal causes to protocol error string identifiers.
fn deletion_code(refusal: deletion.Refusal) -> String {
  // This branch resolves refusal before the operation continues.
  case refusal {
    deletion.Moving -> "moving"
    deletion.NotOwner -> not_owner_code
    deletion.NoQuorum -> no_quorum_code
    deletion.Registry(error:) -> admin_error_code(error)
  }
}

// The origin of an imported session has not said it retired the move. It is a
// value of its own so each command can name the refusal its contract has.
type Unsettled {
  Unsettled
}

/// Why a move or an abandon did not happen. The control commands word each as
/// a code (`move_refusal_code`) and a sentence (`move_refusal_words`), and the
/// pages word each in their own fixed sentences, so no text the daemon produced
/// reaches a browser.
pub type MoveRefusal {
  /// The destination is not an `[orchestrators.<name>]` of this daemon.
  UnknownDestination

  /// The registry or the daemon's own checks refused, for the reason given:
  /// the session cannot move, is moving, has moved, or its origin has not
  /// finished moving it here.
  Declined(error: manager.AdminError)

  /// The registry did not answer, or the session is at rest here and has no
  /// move to begin.
  Unanswered

  /// Only a directory member can abandon a move, and this daemon is not one.
  NotAMember

  /// The session has no move in flight.
  NotMoving

  /// The registry could not read the session.
  Unreadable(error: manager.Error)
}

/// The move a daemon accepted: its identity and where it goes.
pub type MoveBegun {
  MoveBegun(
    /// The move's identity, which a repeat of the request answers again.
    op: String,
    /// The orchestrator the session is going to.
    to: String,
  )
}

/// What a home page may ask about moving a session: who could take it, and the
/// move itself. They are the control commands' own functions (`move_session`
/// and the read `deployment.candidates` judges), closed over the daemon's
/// configuration and the credential the page was admitted under, so a page
/// reaches the same checks the terminal does.
pub type Moves {
  Moves(
    /// The orchestrators the session could move to, judged from a read of the
    /// deployment that dials the nodes of this daemon's configuration and waits
    /// up to the read's own deadline. A session with no executor has none.
    candidates: fn(String) ->
      Result(List(move_candidates.Candidate), MoveRefusal),
    /// Begins the move of a session to the named orchestrator under the given
    /// epoch, as `sessions.move` does.
    begin: fn(String, String, String) -> Result(MoveBegun, MoveRefusal),
  )
}

/// The page's moves, closed over what the control command uses.
///
/// ## Examples
///
/// ```gleam
/// // server.moves_for(config, registry, digest)
/// ```
pub fn moves_for(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> Moves {
  Moves(
    candidates: fn(id) { move_candidates_for(config, registry, id) },
    begin: fn(supplied, id, to) {
      move_session(config, registry, digest, supplied, id, to)
    },
  )
}

/// Moves that refuse everything, for a page that is never offered Move, such as
/// a session page whose sidebar only archives. The page does not draw a control,
/// and this is the second layer if a frame names one.
///
/// ## Examples
///
/// ```gleam
/// assert server.no_moves().candidates("s") == Error(server.Declined(manager.AdminForbidden))
/// ```
pub fn no_moves() -> Moves {
  Moves(
    candidates: fn(_) { Error(Declined(manager.AdminForbidden)) },
    begin: fn(_, _, _) { Error(Declined(manager.AdminForbidden)) },
  )
}

/// The orchestrators a session could move to. The session's executor is the one
/// its registration names, resolved to the node this daemon's configuration gives
/// that name; the deployment is then read as `deployment.status` reads it and the
/// orchestrators it lists are judged against that node. A session that names no
/// executor has nowhere to go (`movable` refuses it in the registry too), so the
/// read is not made for it.
fn move_candidates_for(
  config: Config(instance),
  registry: manager.Manager(instance),
  id: String,
) -> Result(List(move_candidates.Candidate), MoveRefusal) {
  use view <- result.try(
    manager.get(registry, id) |> result.map_error(Unreadable),
  )

  // This branch resolves view registration executor before the operation continues.
  use executor <- result.try(case view.registration.executor {
    "" ->
      Error(
        Declined(manager.AdminNotMovable(
          "only a session on an executor can move; this one has no executor yet",
        )),
      )
    name ->
      executors.find(roster.rows(config.executors), name)
      |> result.replace_error(Unanswered)
  })

  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.

  // Deployment status decides which candidate can host this move.
  let roles = case config.directory.standing {
    session_directory.Member(..) -> [
      deployment.OrchestratorRole,
      deployment.MemberRole,
    ]
    session_directory.NotMember -> [deployment.OrchestratorRole]
  }

  // Deployment status decides which candidate can host this move.
  case
    deployment.status(
      config.deployment,
      roles,
      roster.rows(config.movers.orchestrators),
      roster.rows(config.executors),
      config.pools,
      None,
    )
  {
    Ok(deployment.Overview(self:, others:, ..)) ->
      Ok(deployment.candidates(others, self.node, Some(executor.node)))
    Ok(deployment.Selected(..)) | Error(Nil) -> Error(Unanswered)
  }
}

/// Begins handing the session `id` to the orchestrator `to`, as the control
/// command `sessions.move` does and as the home page's Move does. The caller has
/// already established that the asker is the owner; the registry decides the
/// epoch and the credential again inside its own turn. The answer is the move's
/// identity and destination, or why nothing began.
///
/// Each asker mints an operation of its own and the registry keeps the first, so
/// a second request toward the same orchestrator answers the stored one and two
/// owners asking at once start one move.
///
/// ## Examples
///
/// ```gleam
/// // server.move_session(config, registry, digest, epoch, session, "bravo")
/// ```
pub fn move_session(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  supplied: String,
  id: String,
  to: String,
) -> Result(MoveBegun, MoveRefusal) {
  use destination <- result.try(
    orchestrators.find(roster.rows(config.movers.orchestrators), to)
    |> result.replace_error(UnknownDestination),
  )
  use departure <- result.try(departure_for(config, registry, id, destination))
  use Nil <- result.try(
    inbound_settled(config, registry, id)
    |> result.replace_error(
      Declined(manager.AdminNotMovable(
        "the move in from the session's origin has not finished",
      )),
    ),
  )
  use Nil <- result.try(selections_stay_behind(config, id))
  let #(minted, _) = ids.mint_op(config.generator())
  use custody <- result.try(
    manager.begin_move_from(
      registry,
      digest,
      supplied,
      id,
      to:,
      op: ids.op_id_to_string(minted),
      departure:,
    )
    |> result.map_error(Declined),
  )

  // This branch resolves custody before the operation continues.
  case custody {
    catalogue.Moving(op:, to: heading) -> {
      config.movers.begin(catalogue.Pending(session: id, op:, to: heading))
      Ok(MoveBegun(op:, to: heading))
    }
    catalogue.Moved(to: owner, ..) ->
      Error(Declined(manager.AdminMoved(to: owner)))
    catalogue.Resident | catalogue.Imported(..) -> Error(Unanswered)
  }
}

// Which sessions this move may take, judged where the configuration is known.
// A session on an executor moves as it always has. A session whose workspace is a
// directory on this machine moves only if the destination's table says where its
// checkout lands, that place is an executor this daemon lists, and the directory
// is the top of a primary checkout: a linked worktree keeps its objects in
// another directory, which the capture refuses, and a directory that is no
// repository has nothing to capture. These are refused here so that the owner is
// told before the session is stopped. What only the executor can judge (that it
// serves the workspace, in `worktree` mode) is learned by the checkout and ends
// the move with the executor's words.
/// Decides whether a move may carry the session's local checkout.
fn departure_for(
  config: Config(instance),
  registry: manager.Manager(instance),
  id: String,
  destination: orchestrators.Orchestrator,
) -> Result(manager.Departure, MoveRefusal) {
  use view <- result.try(
    manager.get(registry, id) |> result.map_error(Unreadable),
  )
  let registration = view.registration

  // A session on an executor needs nothing from the destination's table. One in
  // a directory on this machine needs a place for it and a directory that can be
  // carried.
  case move_checkout.is_local(registration), config.directory.ownership {
    False, _ -> Ok(manager.OnExecutors)

    // A member's mover swaps the owner record from `Serving` to `Moving`, and a
    // local session's record is `Local`, which no swap handles, so the move
    // would stall for good or end in a tombstone nobody received.
    True, Some(_) ->
      Error(
        Declined(manager.AdminNotMovable(
          "a directory member does not move a session that works in a directory "
          <> "on this machine yet",
        )),
      )
    True, None -> {
      use Nil <- result.try(no_worktree(registry, id))
      use target <- result.try(checkout_place(destination))
      use Nil <- result.try(checkout_executor_listed(
        config,
        destination,
        target,
      ))
      primary_checkout(registration)
    }
  }
}

/// The place the destination's table gives a local session's checkout, or the
/// refusal that names the keys to set.
fn checkout_place(
  destination: orchestrators.Orchestrator,
) -> Result(orchestrators.CheckoutTarget, MoveRefusal) {
  option.to_result(
    destination.checkout,
    Declined(manager.AdminNotMovable(
      "this session works in a directory on this machine; to move it, "
      <> "[orchestrators."
      <> destination.name
      <> "] needs checkout_executor and checkout_workspace",
    )),
  )
}

/// Requires the checkout's executor to be one this daemon lists, because this
/// daemon is the one that attaches to it.
fn checkout_executor_listed(
  config: Config(instance),
  destination: orchestrators.Orchestrator,
  target: orchestrators.CheckoutTarget,
) -> Result(Nil, MoveRefusal) {
  // A place on an executor this daemon does not list is not a place.
  case executors.find(roster.rows(config.executors), target.executor) {
    Ok(_) -> Ok(Nil)
    Error(Nil) ->
      Error(
        Declined(manager.AdminNotMovable(
          "[orchestrators."
          <> destination.name
          <> "] names the checkout executor `"
          <> target.executor
          <> "`, which this daemon does not list",
        )),
      )
  }
}

/// Refuses a session that works in its own worktree. A move carries the
/// session's directory, which is the folder, and not the tree it works in or
/// its branch, so the session would resume on the other machine in the folder
/// with its changes left behind (protocol-change/133).
fn no_worktree(
  registry: manager.Manager(instance),
  id: String,
) -> Result(Nil, MoveRefusal) {
  // A session with a base works in a tree; a read that fails is no answer.
  case manager.worktree_base(registry, id) {
    Ok(None) -> Ok(Nil)
    Ok(Some(_)) ->
      Error(
        Declined(manager.AdminNotMovable(
          "the session works in its own worktree, which a move does not carry",
        )),
      )
    Error(error) -> Error(Unreadable(error))
  }
}

/// Requires the session's directory to be the top of a primary checkout, whose
/// repository directory is a directory. A linked worktree has a file there that
/// points at another directory, and a directory that is no repository has none.
fn primary_checkout(
  registration: catalogue.Registration,
) -> Result(manager.Departure, MoveRefusal) {
  // Anything but a directory is a refusal; the capture would say the same
  // later, after the session was stopped.
  case simplifile.is_directory(registration.workspace <> "/.git") {
    Ok(True) -> Ok(manager.WithLocalCheckout)
    Ok(False) | Error(_) ->
      Error(
        Declined(manager.AdminNotMovable(
          "the session's directory is not the top of a primary checkout "
          <> "(a linked worktree, or not a repository), so it cannot be carried",
        )),
      )
  }
}

// The evolution catalogue is this daemon's, and a promoted extension or program
// is a selection in it. The manifest carries the session file and nothing of
// the catalogue, so the receiving orchestrator would serve the session without
// the selection and nothing would say so. The refusal names the remedy: a
// revoked selection serves nothing and is not listed.
//
// The read runs here, outside the registry's turn, for the reason
// `inbound_settled` does. The catalogue is a SQLite database under a lease, a
// busy one is waited for up to a second, and the registry's turns are bounded
// at a few seconds; a daemon's owner is asking, not the session, so one
// blocked caller costs nothing the registry would otherwise lose. A selection
// made between this read and `begin_move` is not seen. Making one needs the
// session open and the owner approving, and `begin_move` stops the slot, so
// the owner would be racing their own two commands.
/// Refuses a move when the session still serves a selected extension.
fn selections_stay_behind(
  config: Config(instance),
  id: String,
) -> Result(Nil, MoveRefusal) {
  use ready <- result.try(
    root.ready(config.daemon, within: 1000)
    |> result.replace_error(Unanswered),
  )

  // `serve.evolution_root` puts the catalogue beside the code-mode socket root,
  // `<state>/evolution`, and falls back to the session file's directory,
  // `<state>/sessions/evolution`, when a session's writable roots cover the
  // socket root. The session's settings are not at hand here, so both places
  // are read. A place with no database is no selections and opens nothing.
  let clock = clock.from_function(ffi_os.system_time_ms)
  let places = [
    ready.state_root <> "/evolution",
    ready.sessions_directory <> "/evolution",
  ]

  // An unreadable catalogue refuses as well: an empty answer is the only one
  // that lets the session leave.
  case
    list.try_fold(places, [], fn(found, place) {
      evolution_store.session_selections(place, id, clock)
      |> result.map(list.append(found, _))
    })
  {
    Ok([]) -> Ok(Nil)
    Ok([_, ..]) ->
      Error(
        Declined(manager.AdminNotMovable(
          "the session serves a selected extension; revoke the selection (evolution revoke) before moving it",
        )),
      )

    // The catalogue's own words can name a database path, so the reply says
    // only what could not be read.
    Error(_refusal) ->
      Error(
        Declined(manager.AdminNotMovable(
          "the evolution catalogue could not be read, so it is not known "
          <> "whether the session serves a selected extension; ask again",
        )),
      )
  }
}

/// Gives up the move of the session `id` now, as the control command
/// `sessions.move` with `abandon` does and as the Admin page's Abandon does, and
/// answers the move's identity. Only a directory member can: the abandon is a
/// compare-and-set that fails if the receiver already activated the session, so
/// it is safe only where the record that decides it exists (protocol-change/083).
/// The movers act at once, and the answer says the abandon began, not that it
/// ended; if the receiver has taken the session the move finishes instead.
///
/// ## Examples
///
/// ```gleam
/// // server.abandon_move(config, registry, session)
/// ```
pub fn abandon_move(
  config: Config(instance),
  registry: manager.Manager(instance),
  id: String,
) -> Result(String, MoveRefusal) {
  // This branch resolves config directory ownership before the operation continues.
  use Nil <- result.try(case config.directory.ownership {
    Some(_) -> Ok(Nil)
    None -> Error(NotAMember)
  })

  // This branch resolves manager custody registry id before the operation continues.
  case manager.custody(registry, id) {
    Ok(catalogue.Moving(op:, ..)) -> {
      config.movers.abandon(id)
      Ok(op)
    }
    Ok(catalogue.Resident)
    | Ok(catalogue.Imported(..))
    | Ok(catalogue.Moved(..)) -> Error(NotMoving)
    Error(error) -> Error(Unreadable(error))
  }
}

/// The control code for a refused move or abandon, as the commands have always
/// answered them.
///
/// ## Examples
///
/// ```gleam
/// assert server.move_refusal_code(server.UnknownDestination)
///   == server.orchestrator_unknown_code
/// ```
pub fn move_refusal_code(refusal: MoveRefusal) -> String {
  // This branch resolves refusal before the operation continues.
  case refusal {
    UnknownDestination -> orchestrator_unknown_code
    Declined(error:) -> admin_error_code(error)
    Unanswered -> "unavailable"
    NotAMember ->
      admin_error_code(manager.AdminNotMovable(
        "only a directory member can abandon a move",
      ))
    NotMoving -> "conflict"
    Unreadable(error:) -> error_code(error)
  }
}

/// The words a control refusal of a move or an abandon carries beside its code.
/// Each cause is worded for the owner who asked: what was refused and what to
/// change. A refusal the daemon's own checks produced already carries its
/// reason, composed from configuration names and fixed sentences, so it is
/// passed on as it is. No path of this machine and no text of a database or an
/// executor is written, because the daemon's log is where those belong.
///
/// ## Examples
///
/// ```gleam
/// assert server.move_refusal_words(server.NotMoving)
///   == "this session has no move in flight"
/// ```
pub fn move_refusal_words(refusal: MoveRefusal) -> String {
  // Each variant is a different cause, and each says its own.
  case refusal {
    UnknownDestination ->
      "no orchestrator with that name is configured on this daemon; name one "
      <> "of its [orchestrators.<name>] tables"
    Declined(error:) -> admin_refusal_words(error)
    Unanswered -> "the daemon could not begin the move now; ask again"
    NotAMember ->
      "only a directory member can abandon a move, and this daemon is not one"
    NotMoving -> "this session has no move in flight"
    Unreadable(error: manager.Catalogue(catalogue.Missing)) ->
      "this daemon has no session with that identity"
    Unreadable(..) -> "the session could not be read on this daemon"
  }
}

/// The words for a refusal of the registry or of the daemon's own checks.
fn admin_refusal_words(error: manager.AdminError) -> String {
  // A reason the checks wrote is the best words there are; the others are fixed.
  case error {
    manager.AdminNotMovable(reason:) -> reason
    manager.AdminMoved(to:) ->
      "this session was already handed to the orchestrator `" <> to <> "`"
    manager.AdminMoving(to:, ..) ->
      "this session is already moving to the orchestrator `" <> to <> "`"
    manager.AdminMetadata(catalogue.Conflict) ->
      "a move of this session toward another orchestrator is already in "
      <> "flight; wait for it to end"
    manager.AdminBusy -> "the session is in use; stop it and ask again"
    manager.AdminForbidden ->
      "only the owner of this daemon can move a session or give its move up"
    manager.AdminStaleEpoch ->
      "the daemon restarted since this connection was made; reconnect and ask "
      <> "again"
    manager.IsolationRequired
    | manager.AdminUnavailable
    | manager.AdminForeignPath
    | manager.AdminFailed(..)
    | manager.AdminMetadata(_) ->
      "the daemon could not begin the move now; ask again, and read the "
      <> "daemon's log if it persists"
  }
}

/// A refused move or abandon as the control socket sends it: the code the
/// commands have always answered, and the cause in words.
fn move_refused(refusal: MoveRefusal) -> Refused {
  Refused(move_refusal_code(refusal), move_refusal_words(refusal), [])
}

/// The gate of the two move commands: the asker must be the owner and must hold
/// the current epoch. Each failure is worded as the move's other refusals are, so
/// a member is told that only the owner moves a session.
fn move_asker(
  state: root.Ready(instance),
  principal: access.Principal,
  supplied: String,
) -> Result(Nil, Refused) {
  use Nil <- result.try(
    owner(principal)
    |> result.map_error(fn(_) { move_refused(Declined(manager.AdminForbidden)) }),
  )
  epoch(state, supplied)
  |> result.map_error(fn(_) { move_refused(Declined(manager.AdminStaleEpoch)) })
}

/// The control command `sessions.move`, which begins a move. The asker must be
/// the owner with a current epoch, and a refusal says why it was refused.
///
/// The command then waits up to `session_movers.settle_wait_ms` for the move to
/// end. A move the receiver refuses ends within seconds, and it is answered as
/// the refusal it is, with the receiver's words, so a script that asked for the
/// move is told that nothing moved. A move that is still going when the wait is
/// spent, or that finished, is answered with its identity as before.
fn move_command(
  config: Config(instance),
  state: root.Ready(instance),
  digest: access.Digest,
  principal: access.Principal,
  id: String,
  to: String,
  supplied: String,
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(move_asker(state, principal, supplied))
  use begun <- result.try(
    move_session(config, state.registry, digest, supplied, id, to)
    |> result.map_error(move_refused),
  )
  use Nil <- result.map(await_move_end(config, id, begun))
  #(
    "sessions.move",
    json.Object([
      #("session_id", json.String(id)),
      #("op", json.String(begun.op)),
      #("to", json.String(begun.to)),
      #("state", json.String("moving")),
    ]),
  )
}

/// Waits for a move the registry accepted to end, up to
/// `session_movers.settle_wait_ms`, and turns an abort into the refusal that
/// carries the receiver's reason. A move that finished, or is still going when
/// the wait is spent, is not a refusal.
fn await_move_end(
  config: Config(instance),
  id: String,
  begun: MoveBegun,
) -> Result(Nil, Refused) {
  let move = catalogue.Pending(session: id, op: begun.op, to: begun.to)

  // An abort is the only end that is a refusal: nothing moved, and the reason
  // is the receiver's own words.
  case config.movers.settled(move, session_movers.settle_wait_ms) {
    session_movers.Abandoned(reason:) ->
      Error(move_refused(Declined(manager.AdminNotMovable(reason))))
    session_movers.InFlight | session_movers.Completed -> Ok(Nil)
  }
}

/// The control command `sessions.move` with `abandon`, which gives a move up. A
/// refusal says why, so an owner of a daemon that is no member is told that
/// only a member can abandon.
fn abandon_command(
  config: Config(instance),
  state: root.Ready(instance),
  principal: access.Principal,
  id: String,
  supplied: String,
) -> Result(#(String, JsonValue), Refused) {
  use Nil <- result.try(move_asker(state, principal, supplied))
  use op <- result.map(
    abandon_move(config, state.registry, id) |> result.map_error(move_refused),
  )
  #(
    "sessions.move",
    json.Object([
      #("session_id", json.String(id)),
      #("op", json.String(op)),
      #("state", json.String("abandoning")),
    ]),
  )
}

/// The control command `sessions.create`, as a function of what it needs, so
/// the control socket and a home page's creation (`ui_socket.create_for`) run
/// one path. The caller must be the owner; the workspace is canonicalized on
/// the daemon's host; a configuration path is canonicalized and an empty one is
/// kept as the registration's own choice. The registry's own turn reserves the
/// identity under `request.request_key`, which is stable across a retry. Once
/// the session exists its canonical workspace is remembered among the owner's
/// recent folders (`manager.remember_folder`), so every surface that creates
/// feeds the list the home page offers.
///
/// The error is the control command's own code: `forbidden` for a caller that
/// is not the owner, `invalid_workspace` and `invalid_configuration` for a path
/// the host cannot canonicalize, `unknown_profile`, `unknown_model` and
/// `unusable_configuration` for a profile or model the configuration the session
/// will load does not define (checked before an identity is reserved), and the
/// registry's codes for the rest.
///
/// ## Examples
///
/// ```gleam
/// // server.create_session(config, registry, directory, owner, creation, domain.SessionOnly)
/// ```
@internal
pub fn create_session(
  config: Config(instance),
  registry: manager.Manager(instance),
  directory: String,
  principal: access.Principal,
  request: manager.Creation,
  scope: domain.Scope,
) -> Result(manager.View, String) {
  create_session_in(
    config,
    registry,
    directory,
    principal,
    None,
    request,
    scope,
  )
}

/// `create_session` for a session that may join a project as it is made
/// (protocol-change/138). A project that is unknown or archived is
/// `bad_request`, and nothing is reserved. Otherwise the session is reserved,
/// joined and only then opened, so the prompt its first open renders carries
/// the project's instructions. A retry under the same request key finds the
/// reservation and the membership and repeats neither.
fn create_session_in(
  config: Config(instance),
  registry: manager.Manager(instance),
  directory: String,
  principal: access.Principal,
  project: Option(String),
  request: manager.Creation,
  scope: domain.Scope,
) -> Result(manager.View, String) {
  use Nil <- result.try(owner(principal))
  use Nil <- result.try(joinable(registry, project))

  // A local workspace is a path on this host and is canonicalized here. A
  // registered one is a name that only the executor can resolve, so it is kept
  // exactly as sent and is never statted, canonicalized or created on this
  // host: the executor or the pool must be configured, and nothing more is asked
  // of it. A creation names one of the two, never both: a pool picks the
  // executor when the session first opens.
  use workspace <- result.try(case request.executor, request.pool {
    "", "" ->
      bootstrap.canonical_directory(request.workspace)
      |> result.replace_error("invalid_workspace")
    executor, "" ->
      // This branch resolves executors find roster rows config executors executor before the operation continues.
      case executors.find(roster.rows(config.executors), executor) {
        Ok(_) -> Ok(request.workspace)
        Error(Nil) -> Error(executor_unknown_code)
      }

    "", pool ->
      // This branch resolves pools find config pools pool before the operation continues.
      case pools.find(config.pools, pool) {
        Ok(_) -> Ok(request.workspace)
        Error(Nil) -> Error(pool_unknown_code)
      }

    _, _ -> Error("bad_request")
  })

  // A worktree is made of the folder, so the folder has to be the top of a
  // primary checkout, which is the shape `client/worktrees` writes through
  // (protocol-change/095). Refusing here, before an identity is reserved, means
  // a session never exists whose first open could only fail for this reason.
  use Nil <- result.try(worktree_folder(request.worktree, workspace))

  use configuration <- result.try(
    // This branch resolves request configuration before the operation continues.
    case request.configuration {
      // Absence is a registration choice, not the daemon's current path.
      // Canonicalizing it would replace inherited defaults with a directory.
      "" -> Ok("")
      path -> bootstrap.canonical_path(path)
    }
    |> result.replace_error("invalid_configuration"),
  )

  // A profile and a model are judged against the configuration this session
  // will load, before an identity is reserved, so a mistyped name stores
  // nothing. The session's builder resolves both again on every open, which is
  // what keeps a later edit of the file from being silently ignored.
  use Nil <- result.try(
    profiles.check_choice(
      profiles.effective(configuration, config.domain_configuration),
      request.profile,
      request.model,
    )
    |> result.map_error(choice_refusal_code),
  )
  use Nil <- result.try(recorded(
    config,
    registry,
    directory,
    manager.Creation(..request, workspace:, configuration:),
    scope,
  ))

  // A session created in a project is reserved and joined before it opens,
  // because its first open renders the prompt that carries the instructions.
  use Nil <- result.try(case project {
    None -> Ok(Nil)
    Some(joining) -> {
      use reserved <- result.try(
        manager.reserve(
          registry,
          manager.Creation(..request, workspace:, configuration:),
          directory:,
          generator: config.generator(),
          scope:,
          configuration: config.domain_configuration,
        )
        |> result.map_error(error_code),
      )
      joined(registry, joining, reserved.id)
    }
  })

  use created <- result.map(
    manager.create_scoped(
      registry,
      manager.Creation(..request, workspace:, configuration:),
      directory:,
      generator: config.generator(),
      scope:,
      configuration: config.domain_configuration,
    )
    |> result.map_error(error_code),
  )

  // The folder is remembered once the session exists, under the canonical text
  // the catalogue holds, so the home can offer it again after every session in
  // it is gone (protocol-change/074). A creation that failed leaves no trace.
  // A registered name is no folder on this host, so it is never offered. On a
  // directory member a local session's record is a lookup hint the movers'
  // next tick writes; the creation does not wait for it, so it succeeds without
  // a majority (protocol-change/083).
  case request.executor, request.pool {
    "", "" -> {
      manager.remember_folder(registry, workspace)
      config.movers.cover()
    }
    _, _ -> Nil
  }

  created
}

/// Checks, before anything is reserved, that the project a new session names is
/// there and active.
fn joinable(
  registry: manager.Manager(instance),
  project: Option(String),
) -> Result(Nil, String) {
  case project {
    None -> Ok(Nil)
    Some(id) ->
      case
        manager.with_catalogue(registry, fn(store) {
          catalogue.project(store, id)
        })
      {
        Ok(Ok(Some(catalogue.Project(state: catalogue.ProjectActive, ..)))) ->
          Ok(Nil)
        Ok(Ok(Some(catalogue.Project(state: catalogue.ProjectArchived, ..))))
        | Ok(Ok(None)) -> Error("bad_request")
        Ok(Error(_)) | Error(_) -> Error("unavailable")
      }
  }
}

/// Makes a reserved session a member of the project it was created in. A retry
/// whose session is already in another project is a different request under the
/// same key, so it is a conflict and moves nothing.
fn joined(
  registry: manager.Manager(instance),
  project: String,
  session: String,
) -> Result(Nil, String) {
  let answer =
    manager.with_catalogue(registry, fn(store) {
      catalogue.atomic(store, fn() {
        use standing <- result.try(catalogue.project_standing(store, session))

        // Adding would move a member of another project, which a creation
        // must not do.
        case standing {
          catalogue.MemberOf(project: held) if held != project ->
            Error(catalogue.Conflict)
          catalogue.MemberOf(..)
          | catalogue.NotProject
          | catalogue.RouterOf(..)
          | catalogue.WorkerOf(..) ->
            catalogue.add_project_member(
              store,
              project,
              session,
              ffi_os.system_time_ms(),
            )
        }
      })
    })

  // The project was there when the creation was admitted, so a miss now means
  // it was archived in between.
  case answer {
    Ok(Ok(Nil)) -> Ok(Nil)
    Ok(Error(catalogue.Conflict)) -> Error("conflict")
    Ok(Error(catalogue.Missing)) -> Error("bad_request")
    Ok(Error(_)) | Error(_) -> Error("unavailable")
  }
}

/// The code `sessions.create` answers when a worktree is asked of a folder that
/// is not the top of a Git repository's main checkout (protocol-change/133).
pub const not_a_repository_code = "not_a_repository"

// A session in its own worktree needs a repository whose `.git` is a directory
// beside the folder: that is a primary checkout, and the common directory the
// session's jail must write is `<folder>/.git`. A subdirectory of a repository
// has no `.git` of its own, and a linked worktree's `.git` is a file.
/// Checks the folder of a creation that asks for a worktree.
fn worktree_folder(
  worktree: Option(String),
  folder: String,
) -> Result(Nil, String) {
  case worktree {
    None -> Ok(Nil)
    Some(_) ->
      case simplifile.is_directory(folder <> "/.git") {
        Ok(True) -> Ok(Nil)
        Ok(False) | Error(_) -> Error(not_a_repository_code)
      }
  }
}

/// A remote session created on a directory member is recorded before it can be
/// served (protocol-change/083): the registration is reserved without opening
/// it, the record names this daemon, and only then does `create_scoped` find
/// the reservation by its request key and open it. A creation refused for no
/// quorum keeps its reservation, and a retry under the same key repeats the
/// record write, which accepts a record that already names this daemon.
fn recorded(
  config: Config(instance),
  registry: manager.Manager(instance),
  directory: String,
  request: manager.Creation,
  scope: domain.Scope,
) -> Result(Nil, String) {
  // This branch resolves request executor request pool config directory ownership before the operation continues.
  case request.executor, request.pool, config.directory.ownership {
    "", "", _ | _, _, None -> Ok(Nil)
    _, _, Some(ownership) -> {
      use reserved <- result.try(
        manager.reserve(
          registry,
          request,
          directory:,
          generator: config.generator(),
          scope:,
          configuration: config.domain_configuration,
        )
        |> result.map_error(error_code),
      )

      // This branch resolves ownership create reserved id before the operation continues.
      case ownership.create(reserved.id) {
        Ok(Nil) -> Ok(Nil)
        Error(store.NoQuorum(_)) -> Error(no_quorum_code)
        Error(store.Mismatch(_)) -> Error("conflict")
      }
    }
  }
}

/// Operator keeps this client decision explicit for its callers.
fn operator(authority) {
  // This branch resolves authority before the operation continues.
  case authority {
    access.Owner | access.Participant(access.Operator) -> Ok(Nil)
    access.Participant(access.Observer) -> Error("forbidden")
  }
}

// A claim minted for one invitation or rotation, kept only long enough to
// write it into the success reply.
type Issued {
  Issued(token: String, ttl_ms: Int)
}

/// Turns the requested enrollment into what the catalogue stores. A claim is
/// drawn here, from the same entropy source as every other daemon secret, and
/// only its digest leaves this function for the registry; its expiry is a
/// wall-clock instant so that it means the same thing after a restart.
fn enrollment(
  requested: protocol.Enrollment,
) -> Result(#(access.Enrollment, Option(Issued)), String) {
  // This branch resolves requested before the operation continues.
  case requested {
    protocol.EnrollDigest(credential:) ->
      Ok(#(access.DigestEnrollment(credential), None))
    protocol.IssueClaim(ttl_ms:) -> {
      use #(enrollment, issued) <- result.try(
        claim_enrollment(ttl_ms) |> result.replace_error("unavailable"),
      )
      Ok(#(enrollment, Some(Issued(issued, ttl_ms))))
    }
  }
}

/// Draws one claim token and the enrollment the catalogue stores for it: the
/// token's digest and an expiry `ttl_ms` from now, as a wall-clock instant.
/// This is the one place a claim is drawn. The control command's invitation
/// and a page's invitation (`ui_socket.invite_for`) both come here, so a claim
/// has the same entropy, shape and digest whichever asked. The token is the
/// caller's alone to hand on; only the digest goes to the registry.
///
/// ## Examples
///
/// ```gleam
/// // let assert Ok(#(enrollment, token)) = server.claim_enrollment(3_600_000)
/// ```
@internal
pub fn claim_enrollment(
  ttl_ms: Int,
) -> Result(#(access.Enrollment, String), Nil) {
  let issued = claim.mint_token(token.production_entropy())
  use digest <- result.try(
    access.claim_digest(claim.digest(issued)) |> result.replace_error(Nil),
  )
  let expires_at_ms = bootstrap.system_time_ms() + ttl_ms
  Ok(#(access.ClaimEnrollment(digest, expires_at_ms), issued))
}

/// Only an explicitly successful invitation or rotation returns a claim, and
/// no reply returns a bearer (protocol-change/053 rule 5). Refusals use fixed
/// codes and never stringify a request or durable error, so a claim minted for
/// a refused mutation is dropped here and exists nowhere else.
fn admin_result(
  state: root.Ready(instance),
  digest,
  epoch,
  action,
  event,
  issued: Option(Issued),
) {
  use principal <- result.try(
    manager.administer(state.registry, digest, epoch, action)
    |> result.map_error(admin_error_code),
  )
  let fields = [
    #("principal_id", json.String(principal.id)),
    #("name", json.String(principal.display_name)),
  ]

  // This branch resolves issued before the operation continues.
  let fields = case issued {
    None -> fields
    Some(Issued(token:, ttl_ms:)) ->
      list.append(fields, [
        #("claim", json.String(token)),
        #("expires_in_ms", json.Int(ttl_ms)),
      ])
  }

  Ok(#(event, json.Object(fields)))
}

/// A refused rename's code. A name the catalogue's display-name rule refuses is
/// `invalid_name`, as a refused claim's is, and every other refusal is the
/// administration's own.
fn rename_error_code(error) {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminMetadata(catalogue.Invalid(_)) -> "invalid_name"
    manager.IsolationRequired
    | manager.AdminForbidden
    | manager.AdminStaleEpoch
    | manager.AdminUnavailable
    | manager.AdminForeignPath
    | manager.AdminBusy
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..)
    | manager.AdminMetadata(_) -> admin_error_code(error)
  }
}

/// Maps administrative operation errors to stable error codes.
fn admin_error_code(error) {
  // This branch resolves error before the operation continues.
  case error {
    manager.IsolationRequired -> "isolation_required"
    manager.AdminForbidden -> "forbidden"
    manager.AdminStaleEpoch -> "stale_epoch"
    manager.AdminUnavailable -> "unavailable"
    manager.AdminForeignPath -> "unavailable"
    manager.AdminBusy -> "busy"
    manager.AdminMoving(..) -> "moving"
    manager.AdminMoved(..) -> not_owner_code
    manager.AdminNotMovable(..) -> "not_movable"
    manager.AdminFailed(..) -> "unavailable"
    manager.AdminMetadata(error) -> error_code(manager.Catalogue(error))
  }
}

/// The move a session is in, if any, as members of its view
/// (protocol-change/078, phase 5). A session that is not moving and has not moved
/// carries neither, so its view is byte for byte what a daemon without moves
/// sends. `moving` names the move and where it goes, and `moved` names where the
/// session went; a session that is moving is also still stopped and `saved`.
fn with_custody(
  state: root.Ready(instance),
  id: String,
  body: JsonValue,
) -> JsonValue {
  // This branch resolves manager custody state registry id before the operation continues.
  case manager.custody(state.registry, id) {
    Ok(custody) -> with_custody_members(body, custody)
    Error(_) -> body
  }
}

/// The members one custody adds to a record, which `sessions.get` and
/// `sessions.list` share so the two cannot word a move differently. A resident
/// session, and one this catalogue imported, add none.
fn with_custody_members(
  body: JsonValue,
  custody: catalogue.Custody,
) -> JsonValue {
  // This branch resolves body before the operation continues.
  case body {
    json.Object(fields) ->
      json.Object(list.append(fields, custody_members(custody)))
    other -> other
  }
}

/// Serializes cluster custody metadata into JSON property fields.
fn custody_members(custody: catalogue.Custody) -> List(#(String, JsonValue)) {
  // This branch resolves custody before the operation continues.
  case custody {
    catalogue.Moving(op:, to:) -> [
      #(
        "moving",
        json.Object([#("op", json.String(op)), #("to", json.String(to))]),
      ),
    ]
    catalogue.Moved(to:, ..) -> [
      #("moved", json.Object([#("to", json.String(to))])),
    ]
    catalogue.Resident | catalogue.Imported(..) -> []
  }
}

/// The encoder of a `sessions.list` record: the plain view, with the move
/// members of the custody read for its page. A session with no entry in
/// `custodies` is encoded as a plain view.
fn listed_json(
  custodies: List(#(String, catalogue.Custody)),
  standings: List(#(String, project_standing.Standing)),
  worktrees: List(#(String, String)),
) -> fn(manager.View) -> JsonValue {
  fn(view: manager.View) {
    // This branch resolves list key_find custodies view registration id before the operation continues.
    let moved = case list.key_find(custodies, view.registration.id) {
      Ok(custody) -> with_custody_members(view_json(view), custody)
      Error(Nil) -> view_json(view)
    }

    // A session in its own worktree says where, and an ordinary session's
    // record is byte for byte what it was.
    let plain = case list.key_find(worktrees, view.registration.id) {
      Ok(base) -> with_worktree(moved, view.registration.id, base)
      Error(Nil) -> moved
    }

    // A session that belongs to a project says so, and an ordinary session's
    // record is byte for byte what it was.
    case list.key_find(standings, view.registration.id), plain {
      Ok(held), json.Object(fields) ->
        json.Object(list.append(fields, belonging(held)))
      Ok(_), _ | Error(Nil), _ -> plain
    }
  }
}

/// The record `sessions.create` answers: the session's view, and for a creation
/// that asked for a worktree or a project the member that says the daemon
/// honoured it.
fn created_json(
  view: manager.View,
  worktree: Option(String),
  project: Option(String),
) -> JsonValue {
  let record = view_json(view)

  // Only a creation that asked for a tree has a base to report.
  let placed = case worktree {
    Some(base) -> with_worktree(record, view.registration.id, base)
    None -> record
  }

  // A session that joined a project says so as it does in the list, which is
  // how a client tells that this daemon honoured the member.
  case project, placed {
    Some(joined), json.Object(fields) ->
      json.Object(list.append(
        fields,
        belonging(project_standing.Member(joined)),
      ))
    Some(_), other | None, other -> other
  }
}

/// A session record with its `worktree` member: `{"base", "branch"}`, where
/// `base` is the commit-ish the branch started from and `branch` is the branch
/// the session works on, `loom/<session id>` (protocol-change/133). The
/// session's `workspace` stays the folder it was created in.
///
/// ## Examples
///
/// ```gleam
/// // server.with_worktree(server.view_json(view), session_id, "HEAD")
/// ```
@internal
pub fn with_worktree(
  record: JsonValue,
  session_id: String,
  base: String,
) -> JsonValue {
  case record {
    json.Object(fields) ->
      json.Object(
        list.append(fields, [
          #(
            "worktree",
            json.Object([
              #("base", json.String(base)),
              #("branch", json.String("loom/" <> session_id)),
            ]),
          ),
        ]),
      )
    other -> other
  }
}

/// What a session record says of the project the session belongs to. A router
/// carries `standing` `{"kind":"router","project"}` and a worker
/// `{"kind":"worker","project","ticket"}`, and a routine's session
/// `{"kind":"routine","project","routine"}`. A member carries `project`, the
/// project's id, and no `standing`: a client leaves a session with a standing
/// out of the list a person picks a conversation from, and a member is one of
/// those conversations. An ordinary session carries neither.
fn belonging(held: project_standing.Standing) -> List(#(String, JsonValue)) {
  case held {
    project_standing.Router(project:) -> [
      #(
        "standing",
        json.Object([
          #("kind", json.String("router")),
          #("project", json.String(project)),
        ]),
      ),
    ]
    project_standing.Worker(project:, ticket:, ..) -> [
      #(
        "standing",
        json.Object([
          #("kind", json.String("worker")),
          #("project", json.String(project)),
          #("ticket", json.String(ticket)),
        ]),
      ),
    ]
    project_standing.Routine(project:, routine:) -> [
      #(
        "standing",
        json.Object([
          #("kind", json.String("routine")),
          #("project", json.String(project)),
          #("routine", json.String(routine)),
        ]),
      ),
    ]
    project_standing.Member(project:) -> [#("project", json.String(project))]
    project_standing.Ordinary -> []
  }
}

/// Returns a session view augmented with owner-specific placement details.
fn owner_view(
  state: root.Ready(instance),
  principal: access.Principal,
  view: manager.View,
) {
  // This branch resolves principal kind before the operation continues.
  case principal.kind {
    access.MemberPrincipal -> Ok(view_json(view))
    access.OwnerPrincipal -> {
      use selected <- result.try(
        manager.session_domain(state.registry, view.registration.id)
        |> result.map_error(error_code),
      )
      let record =
        json.Object([
          #("session_id", json.String(view.registration.id)),
          #("workspace", json.String(view.registration.workspace)),
          #("name", json.String(view.registration.name)),
          #("created_at", json.Int(view.registration.created_at)),
          #("status", status_json(view.status)),
          #("domain_scope", json.String(scope_text(selected.scope))),
          ..placement_fields(view.registration)
        ])

      // A session in its own worktree says where it works.
      case manager.worktree_base(state.registry, view.registration.id) {
        Ok(Some(base)) -> Ok(with_worktree(record, view.registration.id, base))
        Ok(None) | Error(_) -> Ok(record)
      }
    }
  }
}

/// Scope text keeps this client decision explicit for its callers.
fn scope_text(scope) {
  // This branch resolves scope before the operation continues.
  case scope {
    domain.WorkspacePrivate -> "workspace_private"
    domain.SessionOnly -> "session_only"
  }
}

/// Asserts that expected and actual catalogue revisions match.
fn check_revision(expected, actual) {
  // This branch resolves expected before the operation continues.
  case expected {
    None -> Ok(Nil)
    Some(value) if value == actual -> Ok(Nil)
    Some(_) -> Error("revision_changed")
  }
}

/// Encodes a paginated slice of session views into a JSON response payload.
fn page_body(
  views: List(manager.View),
  revision,
  encode: fn(manager.View) -> JsonValue,
) {
  // This branch resolves list last views before the operation continues.
  let continuation = case list.last(views) {
    Ok(view) -> json.String(view.registration.id)
    Error(Nil) -> json.Null
  }

  json.Object([
    #("revision", json.Int(revision)),
    #("sessions", json.Array(list.map(views, encode))),
    #("after", continuation),
  ])
}

/// Stop on an authorized record boundary; the next request resumes after the
/// final emitted ID. The reserve covers envelope, revision, and continuation.
fn page_prefix(
  views: List(manager.View),
  remaining: Int,
  accumulated,
  encode: fn(manager.View) -> JsonValue,
) {
  // This branch resolves views before the operation continues.
  case views {
    [] -> Ok(list.reverse(accumulated))
    [view, ..rest] -> {
      let bytes = encode(view) |> json.to_string |> string.byte_size

      // This branch resolves bytes remaining accumulated before the operation continues.
      case bytes <= remaining, accumulated {
        True, _ ->
          page_prefix(
            rest,
            remaining - bytes - 1,
            [view, ..accumulated],
            encode,
          )
        False, [] -> Error("metadata_too_large")
        False, [_, ..] -> Ok(list.reverse(accumulated))
      }
    }
  }
}

// Keeps the longest prefix of the listing rows that fits the 60,000-byte
// page budget, always ending on a whole row so the next request can resume
// after the last row emitted. A row cut off by the budget makes the page
// incomplete exactly as a row cut off by the storage limit does. A first row
// that alone exceeds the budget is refused rather than skipped, as in
// `page_prefix`; principal and session rows are far smaller than the budget,
// so that refusal is unreachable with the bounds the catalogue enforces.
fn bounded_rows(
  rows: List(#(String, JsonValue)),
  remainder: access.Remainder,
) -> Result(#(List(#(String, JsonValue)), access.Remainder), String) {
  bounded_rows_loop(rows, 60_000, [], remainder)
}

/// Recursively accumulates encoded JSON rows up to the byte budget limit.
fn bounded_rows_loop(rows, remaining, accumulated, remainder) {
  // This branch resolves rows before the operation continues.
  case rows {
    [] -> Ok(#(list.reverse(accumulated), remainder))
    [#(_, value) as row, ..rest] -> {
      let bytes = json.to_string(value) |> string.byte_size

      // This branch resolves bytes remaining accumulated before the operation continues.
      case bytes <= remaining, accumulated {
        True, _ ->
          bounded_rows_loop(
            rest,
            remaining - bytes - 1,
            [row, ..accumulated],
            remainder,
          )
        False, [] -> Error("metadata_too_large")
        False, [_, ..] -> Ok(#(list.reverse(accumulated), access.Remaining))
      }
    }
  }
}

// `next` appears only when another page follows, and names the last row of
// this one.
/// Next field keeps this client decision explicit for its callers.
fn next_field(rows: List(#(String, JsonValue)), remainder: access.Remainder) {
  // This branch resolves remainder list last rows before the operation continues.
  case remainder, list.last(rows) {
    access.Remaining, Ok(#(id, _)) -> [#("next", json.String(id))]
    access.Remaining, Error(Nil) | access.Exhausted, _ -> []
  }
}

/// One principal as the owner's listing shows it. The credential is a fingerprint
/// and a lifetime, never a bearer or a claim: neither is stored in a form this
/// function could read.
fn listing_json(row: access.Listing) -> JsonValue {
  // This branch resolves row principal kind before the operation continues.
  let kind = case row.principal.kind {
    access.OwnerPrincipal -> "owner"
    access.MemberPrincipal -> "member"
  }

  json.Object([
    #("principal_id", json.String(row.principal.id)),
    #("name", json.String(row.principal.display_name)),
    #("kind", json.String(kind)),
    #("credential", credential_json(row.credential)),
    #("logins", json.Int(row.logins)),
  ])
}

/// One browser login as its principal's sign-in list shows it. The fingerprint
/// identifies the login and authenticates nothing; the token is in the browser and
/// on no row.
fn signin_json(row: access.Signin) -> JsonValue {
  json.Object(
    list.flatten([
      [
        #("fingerprint", json.String(row.fingerprint)),
        #("issued_at_ms", json.Int(row.issued_at_ms)),
      ],

      // This branch resolves row last_resumed_ms before the operation continues.
      case row.last_resumed_ms {
        Some(at) -> [#("last_resumed_ms", json.Int(at))]
        None -> []
      },

      // This branch resolves row expires_at_ms before the operation continues.
      case row.expires_at_ms {
        Some(at) -> [#("expires_at_ms", json.Int(at))]
        None -> []
      },

      // This branch resolves row issued_by before the operation continues.
      case row.issued_by {
        Some(parent) -> [#("issued_by", json.String(parent))]
        None -> []
      },
    ]),
  )
}

/// Serializes credential activity and claim timestamp status into JSON.
fn credential_json(summary: access.CredentialSummary) -> JsonValue {
  // This branch resolves summary before the operation continues.
  case summary {
    access.CredentialActive(fingerprint:, claimed_at_ms: None) ->
      json.Object([
        #("state", json.String("active")),
        #("fingerprint", json.String(fingerprint)),
      ])
    access.CredentialActive(fingerprint:, claimed_at_ms: Some(claimed)) ->
      json.Object([
        #("state", json.String("active")),
        #("fingerprint", json.String(fingerprint)),
        #("claimed_at_ms", json.Int(claimed)),
      ])
    access.CredentialClaimOpen(expires_in_ms:) ->
      json.Object([
        #("state", json.String("claim_open")),
        #("expires_in_ms", json.Int(expires_in_ms)),
      ])
    access.CredentialClaimExpired ->
      json.Object([#("state", json.String("claim_expired"))])
    access.CredentialNone -> json.Object([#("state", json.String("none"))])
  }
}

/// Serializes session membership entry details into JSON format.
fn membership_json(row: access.MembershipEntry) -> JsonValue {
  // This branch resolves row role before the operation continues.
  let role = case row.role {
    access.Operator -> "operator"
    access.Observer -> "observer"
  }

  json.Object([
    #("session_id", json.String(row.session_id)),
    #("name", json.String(row.name)),
    #("role", json.String(role)),
  ])
}

/// Serializes member principal information into JSON format.
fn member_json(row: access.SessionMember) -> JsonValue {
  json.Object([
    #("principal_id", json.String(row.principal_id)),
    #("name", json.String(row.name)),
    #("role", json.String(role_text(row.role))),
  ])
}

/// Serializes a session registration view into its external JSON representation.
///
/// ## Examples
///
/// ```gleam
/// // server.view_json(view)
/// ```
pub fn view_json(view: manager.View) -> JsonValue {
  json.Object([
    #("session_id", json.String(view.registration.id)),
    #("workspace", json.String(view.registration.workspace)),
    #("name", json.String(view.registration.name)),
    #("created_at", json.Int(view.registration.created_at)),
    #("status", status_json(view.status)),
    ..list.append(
      subtitle_field(view.registration.subtitle),
      placement_fields(view.registration),
    )
  ])
}

/// The optional `executor` and `pool` of `protocol-change/078`. A local session
/// omits both fields, so its frame is byte-for-byte what a daemon without
/// executors sent, and a client that does not know them reads the rest as before.
/// A session in a pool has no executor until its first open chooses one, so it
/// carries the pool alone until then.
fn placement_fields(
  registration: catalogue.Registration,
) -> List(#(String, JsonValue)) {
  list.append(
    named("executor", registration.executor),
    named("pool", registration.pool),
  )
}

/// Named keeps this client decision explicit for its callers.
fn named(key: String, name: String) -> List(#(String, JsonValue)) {
  // This branch resolves name before the operation continues.
  case name {
    "" -> []
    present -> [#(key, json.String(present))]
  }
}

// The optional `subtitle` of `protocol-change/067`. A session with none omits
// the field, so a frame for it is byte-for-byte what an older daemon sent, and
// a client that does not know the field reads the rest as before.
/// Subtitle field keeps this client decision explicit for its callers.
fn subtitle_field(subtitle: Option(String)) -> List(#(String, JsonValue)) {
  // This branch resolves subtitle before the operation continues.
  case subtitle {
    Some(text) -> [#("subtitle", json.String(text))]
    None -> []
  }
}

/// Serializes session runtime lifecycle status into JSON property representations.
fn status_json(status) {
  // This branch resolves status before the operation continues.
  case status {
    // Distinct from `saved` because the two differ in what a client may do
    // with the row: a reservation has no database and only a create retry
    // under its original request key can finish it.
    manager.Reserved -> json.Object([#("state", json.String("reserved"))])

    // A reservation whose start failed keeps the `reserved` word, so a client
    // that dispatches on it still draws a row it can delete and retry, and adds
    // the reason as a member that client ignores (protocol-change/093).
    manager.FailedStart(reason:, at:) ->
      json.Object([
        #("state", json.String("reserved")),
        #(
          "failure",
          json.Object([
            #("reason", json.String(reason)),
            #("at", json.Int(at)),
          ]),
        ),
      ])

    manager.Saved -> json.Object([#("state", json.String("saved"))])
    manager.Opening(operation) ->
      json.Object([
        #("state", json.String("opening")),
        #("operation", json.String(operation)),
      ])
    manager.Resident(incarnation) ->
      json.Object([
        #("state", json.String("resident")),
        #("incarnation", json.String(incarnation)),
      ])
    manager.Stopping(operation) ->
      json.Object([
        #("state", json.String("stopping")),
        #("operation", json.String(operation)),
      ])
    manager.RecoveryBlocked(_) ->
      json.Object([#("state", json.String("recovery_blocked"))])
  }
}

/// Maps internal manager lifecycle errors to stable protocol error codes.
fn error_code(error) {
  // This branch resolves error before the operation continues.
  case error {
    manager.StaleOperation -> "stale_operation"
    manager.StartFailed(..) -> "start_failed"
    manager.Capacity -> "capacity"
    manager.SessionArchived -> "session_archived"
    manager.NotInitialized -> "not_initialized"
    manager.Unavailable | manager.Preparation(_) -> "unavailable"
    manager.SessionMoving(..) -> "moving"
    manager.SessionMoved(..) -> not_owner_code
    manager.SessionDeleting -> "busy"
    manager.Catalogue(catalogue.Missing) -> "not_found"
    manager.Catalogue(catalogue.Conflict) -> "conflict"
    manager.Catalogue(catalogue.Invalid(_)) -> "bad_request"
    manager.Catalogue(catalogue.Unsupported)
    | manager.Catalogue(catalogue.Database(_)) -> "unavailable"
  }
}

fn plain(status, text) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
}

/// How long `sessions.activity` waits for the slowest resident to answer.
const activity_deadline_ms = 2000

/// The encoded size of one `sessions.activity` row, identity included. The
/// resident bounds its own part to `peer_mail.overview_row_bytes`; this is
/// that bound plus room for the session identity, and 24 rows of this size
/// fit the 60,000-byte reply.
const activity_row_bytes = 2400

/// One row per resident identity, in request order. Resolution goes through
/// the registry, which answers only for running slots, so a saved session is
/// never opened and its database is never read: it is simply left out, which
/// is what "inactive" means to the client.
///
/// The residents are then asked concurrently, from this control socket's
/// process and not the registry's, so a slow Agency holds up neither the
/// registry nor the other residents. The run's deadline kills and joins any
/// worker still waiting, and every outcome other than an answer becomes an
/// `unknown` row rather than a failed reply.
fn activity(
  config: Config(instance),
  registry: manager.Manager(instance),
  sessions: List(String),
) -> List(JsonValue) {
  resident_rows(config, registry, sessions, peer_mail.Overview)
}

/// One row per resident identity for what each is asked, in request order, as
/// `sessions.attention` reads the feed (protocol-change/120). It is
/// `activity`'s fan-out with another command, so the bounds, the deadline and
/// the `unknown` row are the same.
fn attention_rows(
  config: Config(instance),
  registry: manager.Manager(instance),
  sessions: List(String),
) -> List(JsonValue) {
  resident_rows(config, registry, sessions, peer_mail.AttentionFeed)
}

/// The fan-out both reads share: ask each resident `command` concurrently and
/// bound each answer to `activity_row_bytes`.
fn resident_rows(
  config: Config(instance),
  registry: manager.Manager(instance),
  sessions: List(String),
  command: peer_mail.Command,
) -> List(JsonValue) {
  let residents =
    list.filter_map(sessions, fn(id) {
      manager.resolve(registry, id)
      |> result.map(fn(resident) { #(id, config.peer_endpoint(resident)) })
    })

  // A resident without a peer service is still resident, so it is reported
  // as unknown rather than left out as if it were saved.
  let outcomes =
    residents
    |> list.map(fn(pair) {
      // This branch resolves pair 1 before the operation continues.
      case pair.1 {
        Some(peer_mail.Endpoint(call:, ..)) -> fn() { call(command) }
        None -> fn() { Error(peer_mail.Refused("peer_service_unavailable")) }
      }
    })
    |> weft.new
    |> weft.deadline(activity_deadline_ms)
    |> weft.start
  list.map2(residents, outcomes, fn(pair, outcome) {
    let #(id, _) = pair

    // This branch resolves outcome before the operation continues.
    case outcome {
      weft.Completed(value: json.Object(fields), ..) ->
        bounded_row(json.Object([#("session_id", json.String(id)), ..fields]))
        |> result.lazy_unwrap(fn() { unknown_row(id) })
      weft.Completed(..)
      | weft.Failed(..)
      | weft.Crashed(..)
      | weft.Abandoned(..)
      | weft.NeverStarted(..)
      | weft.DrainProofLost(..)
      | weft.CancellationUnconfirmed(..) -> unknown_row(id)
    }
  })
}

/// The activity read a home page is handed: `activity_reports` over the
/// sessions the page's credential holds. Membership is derived here, in the
/// registry, at the moment of each read, from the credential's digest and never
/// from the page's list, so a revoked credential or a removed membership reads
/// nothing from the next read on.
///
/// ## Examples
///
/// ```gleam
/// // server.home_activity(config, registry, digest)(["0198..."])
/// ```
@internal
pub fn home_activity(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(List(String)) -> List(#(String, listed_sessions.Report)) {
  // The control command refuses a list past `activity_limit`; this read has no
  // request to refuse, so it keeps the first ones and the bound holds here too.
  fn(ids) {
    let asked = list.take(ids, protocol.activity_limit)
    activity_reports(config, registry, held(registry, digest, asked))
  }
}

/// The attention summaries a home page is handed for the sessions its
/// credential holds, saved or resident (protocol-change/122).
///
/// Membership is derived here, in the registry, at the moment of each read,
/// by the same check `home_activity` makes, so a member learns the counts of the
/// sessions it holds and no others. One registry turn reads every row, and no
/// session is opened. A session with no row, or whose row does not decode, has
/// no entry, which is how the page tells "not checked" from "nothing open". A
/// failed read answers nothing for every session.
///
/// ## Examples
///
/// ```gleam
/// // server.home_saved_attention(registry, digest)(["0198..."])
/// ```
@internal
pub fn home_saved_attention(
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(List(String)) -> List(saved_attention.Saved) {
  // The listing is one catalogue page, so the read keeps its first ones too.
  fn(ids) {
    let asked = list.take(ids, listed_sessions.listed_limit)

    // A failed read answers nothing, which the page draws as every listed
    // session not checked and never as a session with nothing open.
    saved_rows(registry, digest, asked) |> result.unwrap([])
  }
}

/// The summary rows of the sessions among `ids` the credential holds, in the
/// order of `ids`, or the registry's error when the catalogue could not be read.
/// It is the one read the home page (`home_saved_attention`) and the control
/// command `sessions.saved_attention` share (protocol-change/128), so a session
/// is held, left out for having no row, or dropped for a damaged one by the same
/// code for both.
fn saved_rows(
  registry: manager.Manager(instance),
  digest: access.Digest,
  ids: List(String),
) -> Result(List(saved_attention.Saved), manager.Error) {
  use rows <- result.map(manager.attention_for(
    registry,
    held(registry, digest, ids),
  ))
  list.filter_map(rows, fn(row) {
    let #(id, summary) = row
    saved_attention.from_row(
      session_id: id,
      pending_approvals: summary.pending_approvals,
      open_asks: summary.open_asks,
      open_finds: summary.open_finds,
      oldest_open_at: summary.oldest_open_at,
      updated_at: summary.updated_at,
    )
  })
}

/// One summary row as `sessions.saved_attention` sends it. `oldest_open_at` is
/// present only when an ask or a find is open.
fn saved_json(saved: saved_attention.Saved) -> JsonValue {
  json.Object(
    list.flatten([
      [
        #("session_id", json.String(saved.session_id)),
        #("pending_approvals", json.Int(saved.pending_approvals)),
        #("open_asks", json.Int(saved.open_asks)),
        #("open_finds", json.Int(saved.open_finds)),
      ],
      case saved.oldest_open_at {
        Some(at) -> [#("oldest_open_at", json.Int(at))]
        None -> []
      },
      [#("updated_at", json.Int(saved.updated_at))],
    ]),
  )
}

/// The attention read a home page is handed: `sessions.attention` over the
/// sessions the page's credential holds, with each answered row decoded to the
/// page's own type (`web_view/attention_feed.decode_row`). Membership is derived
/// in the registry at the moment of each read, as `home_activity` does. A
/// session that is not running, did not answer in time, or answered a row the
/// page cannot decode has no entry, which a page words as not read.
///
/// ## Examples
///
/// ```gleam
/// // server.home_attention(config, registry, digest)(["0198..."])
/// ```
@internal
pub fn home_attention(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(List(String)) -> List(#(String, page_attention.Row)) {
  fn(ids) {
    let asked = list.take(ids, protocol.activity_limit)
    attention_rows(config, registry, held(registry, digest, asked))
    |> list.filter_map(attention_row_of)
  }
}

/// The session and the typed row a reply row carries, when it is an `ok` row.
///
/// ## Examples
///
/// ```gleam
/// // server.attention_row_of(row)
/// ```
@internal
pub fn attention_row_of(
  row: JsonValue,
) -> Result(#(String, page_attention.Row), Nil) {
  // Only an object can be a row.
  case row {
    json.Object(fields) -> {
      use id <- result.try(text_field(fields, "session_id"))
      use decoded <- result.map(page_attention.decode_row(row))
      #(id, decoded)
    }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// What an act on an attention record needs to reach a session as the
/// credential: the registry, the credential's digest and the resident's peer
/// endpoint.
///
/// ## Examples
///
/// ```gleam
/// // server.attention_reach(config, registry, digest)
/// ```
@internal
pub fn attention_reach(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> attention_door.Reach(instance) {
  attention_door.Reach(registry:, digest:, endpoint: config.peer_endpoint)
}

/// The worktree read a home page is handed: one session's review, as the
/// credential may read it (`review_door.read`). Membership is derived in the
/// registry at the moment of each read, so a revoked credential reads nothing
/// from the next read on. `reserve` is the caller's allowance for workspace
/// reads, which a home page takes from its credential's count
/// (`ui_sessions.reserve_worktree_read`). The read blocks for up to
/// `review_door.deadline_ms`, so a page runs it off its own runtime.
///
/// The authority checked here is the credential's over the session, and an
/// observer's is refused. The page's own ceiling is not checked, so a caller
/// does not offer this to a page whose ceiling is an observer's.
///
/// ## Examples
///
/// ```gleam
/// // server.home_review(config, registry, digest, reserve)("0198...")
/// ```
@internal
pub fn home_review(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  reserve: fn() -> Result(Nil, Nil),
) -> fn(String) -> Result(review_feed.Review, attention_door.Refusal) {
  fn(session) {
    review_door.read(review_reach(config, registry, digest, reserve), session)
  }
}

/// What a review read needs to reach a session as the credential.
fn review_reach(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
  reserve: fn() -> Result(Nil, Nil),
) -> review_door.Reach(instance) {
  review_door.Reach(registry:, digest:, observe: config.worktree, reserve:)
}

/// The allowance a brief read spends: the credential's brief reads in the web
/// view's table when the daemon serves one, and none otherwise. A daemon with no
/// web view has no table to count in, and its control sockets are the owner's
/// and its members' alone.
@internal
pub fn brief_allowance(
  config: Config(instance),
  digest: access.Digest,
) -> brief_door.Allowance {
  case config.ui {
    Some(ui) ->
      brief_door.Allowance(reserve: fn() {
        ui_sessions.reserve_brief_read(ui.sessions, digest)
      })
    None -> brief_door.Allowance(reserve: fn() { Ok(Nil) })
  }
}

/// One session's brief as the credential may read it, for a home page
/// (`brief_door.read_typed`).
///
/// ## Examples
///
/// ```gleam
/// // server.home_brief(config, registry, digest)("0198...", 0)
/// ```
@internal
pub fn home_brief(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(String, Int) -> Result(session_brief.Brief, attention_door.Refusal) {
  fn(session, since) {
    brief_door.read_typed(
      attention_reach(config, registry, digest),
      brief_allowance(config, digest),
      session,
      since,
    )
  }
}

/// One session's timeline page as the credential may read it, for a home page
/// (`timeline_door.read_typed`).
///
/// ## Examples
///
/// ```gleam
/// // server.home_timeline(config, registry, digest)("0198...", None, 10)
/// ```
@internal
pub fn home_timeline(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(String, Option(Int), Int) ->
  Result(timeline_feed.Feed, attention_door.Refusal) {
  fn(session, before, limit) {
    timeline_door.read_typed(
      attention_reach(config, registry, digest),
      brief_allowance(config, digest),
      session,
      before,
      limit,
    )
  }
}

/// One span's lines as the credential may read them, for a home page
/// (`timeline_door.read_span_typed`).
///
/// ## Examples
///
/// ```gleam
/// // server.home_span(config, registry, digest)("0198...", "0198...", 12, 40)
/// ```
@internal
pub fn home_span(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(String, String, Int, Int) ->
  Result(span_feed.Feed, attention_door.Refusal) {
  fn(session, last, from_seq, to_seq) {
    timeline_door.read_span_typed(
      attention_reach(config, registry, digest),
      brief_allowance(config, digest),
      session,
      last,
      from_seq,
      to_seq,
    )
  }
}

/// The allowance the control socket's review spends from: the web view's
/// workspace reads for the credential, when the daemon serves one, and none
/// otherwise. A daemon with no web view has no table to count in, and its
/// control sockets are the owner's and its members' alone.
fn control_reserve(
  config: Config(instance),
  digest: access.Digest,
) -> fn() -> Result(Nil, Nil) {
  case config.ui {
    Some(ui) -> fn() { ui_sessions.reserve_worktree_read(ui.sessions, digest) }
    None -> fn() { Ok(Nil) }
  }
}

/// The words and code of a door refusal, as the control socket sends it.
fn attention_refusal(refusal: attention_door.Refusal) -> Refused {
  Refused(refusal.code, refusal.words, [])
}

/// The code and words an answer that did not complete is sent as
/// (protocol-change/128). A refusal of the daemon's own keeps the door's code
/// and words. A prompt the gateway would not take keeps the ask open, and the
/// words say so, since the person must know that answering again is safe. A
/// prompt that was delivered and not settled is the door's own refusal, whose
/// words already say that it arrived.
fn answer_refusal(fault: attention_door.AnswerFault) -> Refused {
  // The two refusals the door worded itself pass through, and a refused send is
  // worded here, because only here is it known to be a control socket's.
  case fault {
    attention_door.Declined(refusal) | attention_door.Unsettled(refusal) ->
      attention_refusal(refusal)
    attention_door.NotSent(refusal) -> send_refusal(refusal)
  }
}

/// Each way the gateway can refuse a prompt, as one code and one sentence that
/// says whether the ask is still open.
fn send_refusal(refusal: thread_send.Refusal) -> Refused {
  // The code is the nearest of the control protocol's, and the words carry what
  // the code cannot: that the ask can be answered again.
  let #(code, words) = case refusal {
    thread_send.NotHeld -> #("not_found", "no such session")
    thread_send.NotResident -> #("not_resident", "the session is not running")
    thread_send.UnknownStrand -> #(
      "not_found",
      "the asking strand no longer exists; the ask is still open",
    )
    thread_send.QueueFull -> #(
      "conflict",
      "the strand's queue is full; the ask is still open",
    )
    thread_send.NotAccepted(_) -> #(
      "unavailable",
      "the session did not take the prompt or did not answer; the prompt may have arrived and the ask is still open",
    )
    thread_send.Unanswered -> #(
      "unavailable",
      "the session did not answer in time; the prompt may have arrived and the ask is still open",
    )
  }

  Refused(code, words, [])
}

/// How the gateway took a prompt, as the reply to an answer words it.
fn delivery_word(admission: thread_send.Admission) -> String {
  case admission {
    thread_send.Admitted -> "admitted"
    thread_send.Queued -> "queued"
  }
}

/// A reply body that is checked against the 60,000-byte frame, refused with
/// `metadata_too_large` when the encoded frame is over it. A record's own bounds
/// make that unreachable; the check keeps the arithmetic honest.
fn within_frame(
  reply_to: Int,
  event: String,
  body: JsonValue,
) -> Result(#(String, JsonValue), Refused) {
  use frame <- result.try(
    protocol.event(Some(reply_to), event, body)
    |> result.map_error(fn(_) { control_refusal("metadata_too_large") }),
  )

  // The encoded frame is checked against the reply bound.
  case string.byte_size(frame) <= 60_000 {
    True -> Ok(#(event, body))
    False -> Error(control_refusal("metadata_too_large"))
  }
}

/// The activity read the session page's sidebar and the admin page's dots are
/// handed: `home_activity` reduced to the one state word each draws. Only the
/// home page learns a session's last message and glances, so the narrowing
/// happens here, at the daemon, and neither of the other two pages can draw
/// what it was never given.
///
/// ## Examples
///
/// ```gleam
/// // server.session_activity(config, registry, digest)(["0198..."])
/// ```
@internal
pub fn session_activity(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(List(String)) -> List(#(String, listed_sessions.Activity)) {
  states_of(home_activity(config, registry, digest))
}

/// Narrows a read of reports to a read of states: the one place a page that
/// must not see what a session said is handed only what it may draw. A page
/// that is given the home's reports (a live page the home opened) passes them
/// through here, as `session_activity` does.
///
/// ## Examples
///
/// ```gleam
/// // server.states_of(reports)(["0198..."])
/// ```
@internal
pub fn states_of(
  reports: fn(List(String)) -> List(#(String, listed_sessions.Report)),
) -> fn(List(String)) -> List(#(String, listed_sessions.Activity)) {
  fn(ids) {
    reports(ids)
    |> list.map(fn(pair) { #(pair.0, { pair.1 }.activity) })
  }
}

/// The activity read the session page's sidebar is handed: `home_activity`
/// reduced to what each running session is doing and how many asks wait on the
/// owner (`listed_sessions.Watch`). As with `session_activity`, the narrowing
/// is here, so the page is never given another session's last message or
/// glances.
///
/// ## Examples
///
/// ```gleam
/// // server.session_watches(config, registry, digest)(["0198..."])
/// ```
@internal
pub fn session_watches(
  config: Config(instance),
  registry: manager.Manager(instance),
  digest: access.Digest,
) -> fn(List(String)) -> List(#(String, listed_sessions.Watch)) {
  watches_of(home_activity(config, registry, digest))
}

/// Narrows a read of reports to a read of watches, as `states_of` narrows to
/// states: the state word and the count of asks, and nothing a session said. A
/// live page the home opened passes the home's reports through here.
///
/// ## Examples
///
/// ```gleam
/// // server.watches_of(reports)(["0198..."])
/// ```
@internal
pub fn watches_of(
  reports: fn(List(String)) -> List(#(String, listed_sessions.Report)),
) -> fn(List(String)) -> List(#(String, listed_sessions.Watch)) {
  fn(ids) {
    reports(ids)
    |> list.map(fn(pair) {
      let report = pair.1
      #(pair.0, listed_sessions.Watch(report.activity, report.asks))
    })
  }
}

/// The identities among `ids` the credential holds a membership in, at any role,
/// in their order. The owner holds every session in the catalogue. An identity
/// the credential does not hold is dropped exactly as one the registry has never
/// heard of is, so `activity` leaves both out the same way and a reply never
/// tells a session that is not the caller's from one that is not running.
fn held(
  registry: manager.Manager(instance),
  digest: access.Digest,
  ids: List(String),
) -> List(String) {
  list.filter(ids, fn(id) {
    manager.session_authority(registry, digest, id) |> result.is_ok
  })
}

/// What the named sessions are doing, for the session page's sidebar and the
/// admin page's dots: the same read the control command `sessions.activity`
/// makes (`activity`, with its deadline and its bound on a row), reduced to the
/// one state word those pages draw for each session that answered. A session
/// that was not running, did not answer in time, or answered with a state the
/// page does not know has no entry. Only the state leaves the daemon here: the
/// row's last message, model and glances are dropped, so the session page
/// learns no more about another session than whether it works. The home page
/// is the exception: it gets the message and the glances, through
/// `activity_reports`.
///
/// The caller names sessions from the page's own authorized list, at most 24
/// of them, and runs this off the page's runtime. It blocks for up to the
/// deadline.
///
/// ## Examples
///
/// ```gleam
/// // server.activity_states(config, registry, ["0198..."]) == [#("0198...", Working)]
/// ```
@internal
pub fn activity_states(
  config: Config(instance),
  registry: manager.Manager(instance),
  sessions: List(String),
) -> List(#(String, listed_sessions.Activity)) {
  activity(config, registry, sessions)
  |> list.filter_map(state_of)
}

/// What the named sessions are doing and last said, for the home page's inbox:
/// the same read as `activity_states`, with the same deadline, bound and
/// omissions, but each answer keeps the row's `last_message` and `glances`
/// beside the state, as a `listed_sessions.Report`. The home page is the one
/// page that draws them, and only as text nodes, because they are model text.
///
/// A row decodes totally. A missing or non-string `last_message` is no message,
/// and a glance that is not an object of three strings is dropped alone, so a
/// malformed field never costs a session its state.
///
/// ## Examples
///
/// ```gleam
/// // server.activity_reports(config, registry, ["0198..."])
/// ```
@internal
pub fn activity_reports(
  config: Config(instance),
  registry: manager.Manager(instance),
  sessions: List(String),
) -> List(#(String, listed_sessions.Report)) {
  activity(config, registry, sessions)
  |> list.filter_map(report_of)
}

/// The session and the report a reply row names, when it names a state the
/// page knows. A `last_message` that is missing or is not a string is no
/// message, and a glance that is not an object of three strings is dropped
/// alone, so a malformed field never costs the row its state.
///
/// ## Examples
///
/// ```gleam
/// // server.report_of(row) == Ok(#("0198...", Report(Idle, None, [], None, None, 0)))
/// ```
@internal
pub fn report_of(
  row: JsonValue,
) -> Result(#(String, listed_sessions.Report), Nil) {
  use #(id, doing) <- result.try(state_of(row))

  // Only an object carries the extras, and `state_of` already took one.
  case row {
    json.Object(fields) -> {
      // A message of any type but a string is no message.
      let last_message = case list.key_find(fields, "last_message") {
        Ok(json.String(text)) -> Some(text)
        Ok(_) | Error(Nil) -> None
      }

      // Each glance is read alone, so one malformed glance costs only itself.
      let glances = case list.key_find(fields, "glances") {
        Ok(json.Array(items)) -> list.filter_map(items, glance_of)
        Ok(_) | Error(Nil) -> []
      }

      Ok(#(
        id,
        listed_sessions.Report(
          doing,
          last_message,
          glances,
          // A time of any type but a whole non-negative number is no time,
          // and an old daemon's row has neither.
          count_field(fields, "last_message_at"),
          count_field(fields, "turn_started_at"),
          // The count of asks waiting on the owner. A daemon that predates the
          // field, or a value that is not a whole non-negative number, says
          // none.
          count_field(fields, "asks") |> option.unwrap(0),
          // What the oldest pending approval asks. Any type but a string, an
          // empty line, a line past the bound and one with a control character
          // is no line (`sessions.wants_of`), so the reader holds the bound
          // whatever the resident sent.
          case list.key_find(fields, "wants") {
            Ok(json.String(text)) -> listed_sessions.wants_of(text)
            Ok(_) | Error(Nil) -> None
          },
        ),
      ))
    }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// A whole non-negative number of a row (a Unix-millisecond time, or a count),
/// or nothing for a member that is missing, null, not a whole number or
/// negative.
fn count_field(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Option(Int) {
  case list.key_find(fields, name) {
    Ok(json.Int(at)) if at >= 0 -> Some(at)
    Ok(_) | Error(Nil) -> None
  }
}

/// One glance of a row, or nothing for a value that is not an object with a
/// string strand, title and summary.
fn glance_of(item: JsonValue) -> Result(listed_sessions.Glance, Nil) {
  // A glance is an object of three strings and nothing else.
  case item {
    json.Object(fields) -> {
      use strand <- result.try(text_field(fields, "strand"))
      use title <- result.try(text_field(fields, "title"))
      use summary <- result.map(text_field(fields, "summary"))
      listed_sessions.Glance(strand:, title:, summary:)
    }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// The session and the state a reply row names, when it names a state the page
/// knows. The row's count of pending approvals tells a failed run from an
/// escalation, as both are `needs_you` (`listed_sessions.activity_from`); a row
/// that carries no count is taken at its word.
fn state_of(
  row: JsonValue,
) -> Result(#(String, listed_sessions.Activity), Nil) {
  // This branch resolves row before the operation continues.
  case row {
    json.Object(fields) -> {
      use id <- result.try(text_field(fields, "session_id"))
      use state <- result.try(text_field(fields, "state"))

      // This branch resolves list key_find fields approvals before the operation continues.
      let approvals = case list.key_find(fields, "approvals") {
        Ok(json.Int(count)) -> count
        Ok(_) | Error(Nil) -> 1
      }

      use doing <- result.map(listed_sessions.activity_from(state, approvals))
      #(id, doing)
    }
    json.Array(_)
    | json.String(_)
    | json.Int(_)
    | json.Float(_)
    | json.Bool(_)
    | json.Null -> Error(Nil)
  }
}

/// Extracts a string property value from parsed JSON object fields.
fn text_field(
  fields: List(#(String, JsonValue)),
  name: String,
) -> Result(String, Nil) {
  // This branch resolves list key_find fields name before the operation continues.
  case list.key_find(fields, name) {
    Ok(json.String(value)) -> Ok(value)
    Ok(_) | Error(Nil) -> Error(Nil)
  }
}

/// Bounded row keeps this client decision explicit for its callers.
fn bounded_row(row: JsonValue) -> Result(JsonValue, Nil) {
  // This branch resolves string byte_size json to_string row activity_row_bytes before the operation continues.
  case string.byte_size(json.to_string(row)) <= activity_row_bytes {
    True -> Ok(row)
    False -> Error(Nil)
  }
}

fn unknown_row(id: String) -> JsonValue {
  json.Object([
    #("session_id", json.String(id)),
    #("state", json.String("unknown")),
  ])
}

/// The daemon's peer lookups, which the control commands and an owner's web
/// page share so that both resolve a session the same way. A session resident
/// here resolves to its Agency, and one a configured orchestrator owns resolves
/// to that orchestrator's port (`peers.routed`); discovery is the catalogue's,
/// here or on the owner (`peers.described`).
fn peer_directory(
  config: Config(instance),
  registry: manager.Manager(instance),
) -> peers.Directory {
  peers.Directory(
    resolve: peers.routed(
      local_peer(registry, fn(resident) {
        config.peer_endpoint(resident)
        |> option.to_result(peer_mail.Refused("peer_service_unavailable"))
      }),
      config.directory,
    ),
    describe: peers.described(local_description(registry), config.directory),
  )
}

/// How a session that is not resident here stands for peer mail, read from
/// the catalogue without opening it.
@internal
pub type Standing {
  /// The catalogue holds it and its owner can open it: a message waits.
  Unopened

  /// The catalogue handed it to another orchestrator and holds only the record
  /// of whom. The sender's lookup was stale. A message waits, because the next
  /// attempt looks again and follows the move, where a refusal would end it.
  Handed

  /// The owner archived it. Opening it needs a restore first, which nothing a
  /// message does can ask for, so a message is refused as for a session that
  /// is gone.
  Archived

  /// The catalogue does not hold it, or could not say.
  Unheld
}

/// Reads a non-resident session's standing in one custody read and, for a
/// session that has not moved away, one visibility read.
///
/// A session handed to another orchestrator is `Handed` whatever its
/// visibility, because the owner may have archived the stub left behind and
/// the answer must still name where the session went.
///
/// ## Examples
///
/// ```gleam
/// // server.standing(registry, "0198...") == server.Unopened
/// ```
@internal
pub fn standing(registry: manager.Manager(instance), id: String) -> Standing {
  // A tombstone answers first, so an archived stub is still `Handed`.
  case manager.custody(registry, id) {
    Ok(catalogue.Moved(..)) -> Handed
    Ok(_) | Error(_) ->
      case manager.visibility(registry, id) {
        Error(_) -> Unheld
        Ok(catalogue.Archived) -> Archived
        Ok(catalogue.Active) -> Unopened
      }
  }
}

/// Resolves a recipient on this daemon to the endpoint of its resident
/// session, and says why it cannot. A session that is not resident but that
/// this catalogue holds and can open is `NotOpen`: its message can be admitted
/// once the owner opens it, and nothing here opens it. A session this
/// catalogue does not hold, an archived one, and a resident whose endpoint is
/// not available, are `Refused`.
///
/// `project` turns a resident into its endpoint, or into the failure that says
/// it has none.
///
/// ## Examples
///
/// ```gleam
/// // server.local_peer(registry, fn(resident) { Ok(resident.peer) })("0198...")
/// ```
@internal
pub fn local_peer(
  registry: manager.Manager(instance),
  project: fn(instance) -> Result(peer_mail.Endpoint, peer_mail.Failure),
) -> fn(String) -> Result(peer_mail.Endpoint, peer_mail.Failure) {
  fn(id) {
    // This branch resolves manager resolve registry id before the operation continues.
    case manager.resolve(registry, id) {
      Ok(resident) -> project(resident)
      Error(error) ->
        // This branch resolves standing registry id before the operation continues.
        case standing(registry, id) {
          Unopened | Handed -> Error(peer_mail.NotOpen)
          Archived -> Error(peer_mail.Refused("session_archived"))
          Unheld -> Error(peer_mail.Refused(error_code(error)))
        }
    }
  }
}

/// What this daemon's catalogue says about a session, without opening it, as
/// the metadata a peer listing shows. A session this catalogue handed to
/// another orchestrator is not described here: its row is only the record of
/// who owns it now, so the answer is `moved` and `peers.described` asks the
/// owner.
///
/// ## Examples
///
/// ```gleam
/// // server.local_description(registry)("0198...")
/// ```
@internal
pub fn local_description(
  registry: manager.Manager(instance),
) -> fn(String) -> Result(JsonValue, String) {
  fn(id) {
    use view <- result.try(
      manager.get(registry, id) |> result.map_error(error_code),
    )

    // This branch resolves manager custody registry id before the operation continues.
    case manager.custody(registry, id) {
      Ok(catalogue.Moved(..)) -> Error("moved")
      Ok(_) | Error(_) -> Ok(view_json(view))
    }
  }
}

/// The recipient of a link. A lookup bounds one connection at a second and a
/// half, and the first TLS handshake to a loaded orchestrator can take longer:
/// the lookup then finds the owner silent although only its first connection is
/// still being made, and the handshake goes on in the background. A send has its
/// outbox to retry from and a client's `sessions.get` can ask again, but a link
/// is one operator command with nothing behind it. So a link that finds the owner
/// silent waits once, bounded, for the connections to settle
/// (`Directory.settle`), and asks again; an owner that is truly down is still
/// unreachable, a few seconds later.
fn link_target(
  config: Config(instance),
  registry: manager.Manager(instance),
  target: String,
) -> Result(peer_mail.Endpoint, peer_mail.Failure) {
  let directory = peer_directory(config, registry)

  // This branch resolves directory resolve target before the operation continues.
  case directory.resolve(target) {
    Error(peer_mail.Unreachable) -> {
      config.directory.settle()
      directory.resolve(target)
    }
    answer -> answer
  }
}

/// Resolves a local or remote peer communication endpoint from the session registry.
fn peer_endpoint(
  config: Config(instance),
  registry: manager.Manager(instance),
  id: String,
) -> Result(peer_mail.Endpoint, String) {
  use resident <- result.try(
    manager.resolve(registry, id) |> result.map_error(error_code),
  )
  config.peer_endpoint(resident) |> option.to_result("peer_service_unavailable")
}

// The name a page gives the daemon that serves it: the node name when the daemon
// runs with distribution, and the machine's host name when it does not, since the
// node name of a standalone daemon is one the BEAM made up (`nonode@nohost`) and
// the admin page never draws it either (`machines.Standalone`). A host the daemon
// could not read is "this machine".
/// Page machine keeps this client decision explicit for its callers.
fn page_machine(reach: deployment.Reach) -> String {
  // This branch resolves reach footing before the operation continues.
  case reach.footing {
    deployment.Distributed -> reach.self_name
    deployment.Standalone -> option.unwrap(reach.host, "this machine")
  }
}
