//// The page's WebSocket: Lustre's transport between one browser and one
//// server component, which drives the session's lane through a relay
//// (protocol-change/051).
////
//// `client/daemon/server` has already checked the request's host, origin,
//// cookie, page key and nonce, re-authenticated the credential that minted
//// the page's ticket, resolved the resident session with the page's capped
//// role, and reserved the parser permit for that role. This module does what
//// `session_socket` does for a terminal with the rest: it takes the permit's
//// custody in the socket's first handler turn, and then, instead of serving
//// v2 frames, it starts the component and carries Lustre's messages in both
//// directions.
////
//// Which component it starts is decided by the admitted role: an
//// observer's page is `web_view/component`, whose messages hold no command,
//// and an operator's is `web_view/operator_page` (protocol-change/051, the
//// operator addendum). The role also bounds what the browser may send. An
//// observer's page attaches no handler, so every browser message is dropped
//// here before it costs the component a render. An operator's page takes
//// only the events it attaches, a click and a submit; anything else is
//// dropped here too.
////
//// The socket also makes the one way the page's images are read. A request
//// for an image (`GET .../image/<row>/<position>`) arrives on an HTTP handler
//// that knows the page's cookie and nothing of the component, whose lane holds
//// the images the page drew. When the component starts, the socket registers,
//// under the page's cookie, a function that asks it (`ui_sessions.Images`),
//// and the handler reads that function back after its own checks
//// (protocol-change/051, the addendum on images). The question is a Lustre
//// message sent from the daemon's side with `lustre.dispatch`, which a browser
//// frame cannot produce, so an observer's socket, which forwards almost
//// nothing, still answers it.
////
//// A third role is an operator's page whose principal is the daemon's owner
//// (`Owning`). A page never carries owner authority, but its principal may be
//// the owner, and only that page draws the invitation control and is handed
//// the capability to use it (`invite_for`; the addendum on inviting from the
//// session page). The socket admits a click beneath `component.invite_path`
//// only for it, so a member operator's browser cannot press the control even
//// by forging the path.
////
//// An owner's page also draws a rename control for the page's own session
//// (protocol-change/067). It is admitted the way the invitation control is: the
//// socket takes a submit beneath `component.rename_path` only for an owner's
//// page, and `rename_for` is the daemon's own check, made afresh in a task of
//// its own (`rename_task`) so the page's runtime never waits on the registry.
//// The page sends the typed name and nothing else, and no frame can name a
//// session, because the session is the attachment's.
////
//// One component per connection. It is started from this socket's process
//// and linked to it, and the socket shuts it down when the browser goes
//// away, which is what ends its relay (the relay monitors the component).
//// When the relay ends from the gateway's side (the session stopped, or the
//// attachment was revoked) it tells this socket, which closes, so a revoked
//// page does not stay open showing a transcript it may no longer read.
////
//// The close code is the message to Lustre's client runtime, which
//// reconnects after any code but 1000 and treats 1000 as final. A page that
//// ended for a reason the person resolves (a newer link replaced it, access
//// was revoked, the session stopped) closes with 1000 after the component
//// has drawn why, so the notice stays and no reconnect is refused every ten
//// seconds. A failure the daemon may clear by itself (the session was still
//// opening, the permit transfer or the component's start ran over its
//// budget) closes with 4000, which the runtime retries. `web_view/ending`
//// decides which is which, one closed type for both the words and the code
//// (protocol-change/051, the addendum on an ended page).
////
//// The home page (protocol-change/065) is the other page this socket serves.
//// It is bound to no session, so `upgrade_home` starts `web_view/home`
//// with no relay, over the same `websocket`, and its reads of the principal's
//// sessions (`home_listing`) are also what end it: a page whose UI session
//// ended or whose credential was revoked is told so by its next read.
////
//// A relayed session's page (protocol-change/094 and 108) is the third. Its route
//// reaches `upgrade_home` with a `Visit`, and before the socket starts anything
//// it attaches a feed on the orchestrator that runs the session (`choose`). If
//// the box offers the live page, the socket starts the session component with
//// `ui_feed` as its transport (`live_socket`), so the page, the strip, the
//// approvals dock and the top bar are the ones a local session has. If the box
//// does not answer, the same component starts and draws that the orchestrator is
//// not answering, which the browser retries. If the box does not offer the live
//// page, the home component starts with the 094 transcript page and a sentence
//// that says why. No answer is kept, so each reconnect chooses again.
////
//// A page and the home lead to each other by tickets (the second pull
//// request). A running session's row on the home asks `ticket_for` for a page
//// of that session, and a session page opened from a home asks
//// `home_ticket_for` for the way back. Both mint with the asking page's own
//// `Standing`: its credential, principal, ceiling and reach, so the page they
//// open can do no more than the page that asked, and both carry the asking
//// page's deadline, so a chain home, session, home never outlives the page it
//// began from. A page a link for one session opened has `OneSession` reach and
//// is handed no capability to go home.
////
//// A saved session is opened by the same two pages, and only when the page was
//// minted to operate (protocol-change/065, the third pull request).
//// `resume_for` is the control command's `OpenSession` run on the page's behalf
//// with the page's credential digest: the authority check, the registry's own
//// open, a bounded wait for the session to become resident, and then the
//// ticket `ticket_for` mints. The wait is long, so `resume_task` runs it in a
//// weft run of its own and the page's runtime, which called it, returns at
//// once; the run's last act is to hand its answer back as the message the
//// component is waiting for.
////
//// An owner's home page also draws a "New session" control under each workspace
//// (protocol-change/065, the fourth pull request). It is admitted as the
//// invitation control is: the socket takes a `submit` beneath `home.table_path`
//// only for a home whose principal is the owner and which was minted to operate
//// (`home_owner_accepts`, which the rename form shares), and `create_for` is the
//// daemon's own check, made
//// afresh in a task of its own (`create_task`). The page sends a workspace its
//// own list drew, a name and a sharing choice, and nothing else, and the
//// daemon creates only in a workspace the owner already holds a session in, or
//// has recently created in and still may (protocol-change/074).
////
//// The same page can start a session in a folder that holds none: the owner types
//// a path, and `create_for` hands it to `client/daemon/new_folder`, which expands
//// it, makes it canonical and refuses anything that is not a usable folder inside
//// the owner's home directory. `recent_for` and `forget_for` read and edit the
//// owner's list of recent folders, each in a task of its own and each after the
//// same owner check as a creation.
////
//// A home page also manages the browser logins of its own principal
//// (protocol-change/065, PR 8). `signins_read` lists them, `sign_out_for` and
//// `sign_out_all_for` end one or all, and `device_link_for` makes a link that
//// signs in another device. Each is the daemon's own check, made afresh from the
//// grant the daemon holds and never from the page: the page is still open, the
//// credential still authenticates as the principal, and for the link the page is
//// a fresh home (`Origin`) and the credential's grant allowance has a place. A
//// home the bookmark resumed is handed no device capability, and the daemon
//// refuses the request from one as well.
//// The owner's home also draws an "Admin" button (protocol-change/065, the fifth
//// pull request), and the admin page it opens is the third page this socket
//// serves. The button is admitted as the creation control is, and only a little
//// narrower: the socket takes a click at `home.admin_path` only for a home whose
//// principal is the owner, minted to operate and opened by a fresh `loom ui`
//// exchange (`home_admin_capability`, `home_admin_accepts`), and
//// `admin_ticket_for` is the daemon's own check, made afresh in a task of its own
//// (`admin_ticket_task`). `upgrade_admin` starts `web_view/admin` over the same
//// `websocket`. The page's reads of the catalogue (`admin_reading`) are also what
//// end it, and each of its five changes (`admin_for`) is made afresh in a task of
//// its own (`admin_task`): the page open, its ceiling, the credential
//// authenticating as the owner, the epoch, and, for a grant, the one allowance
//// the session page's invitation control is held to.
////
//// ## Flow
////
//// `upgrade` → `websocket` → `admit` → `start_page` → `serve` → `closing`
////
//// 1. `upgrade` reads the page's `role_of` its attachment, builds the relay
////    `Attach` and the invitation capability, and opens `websocket`.
////    `upgrade_home` opens the same `websocket` for a home, whose `admit_home`
////    starts its component through `launch` in place of `start_page`, and
////    `upgrade_admin` does the same for the admin page through `admit_admin`.
//// 2. The socket's first turn handles `Admit`, which calls `admit`: it takes
////    the permit's custody with `root.transfer`, then builds the component's
////    transport from `listed_for`, `opened_for` and `ticket_for`.
//// 3. `start_page` picks the component the role calls for and `serve` starts
////    it, returning the `Page` the socket holds for its life: forward a
////    browser frame (after `observer_accepts`, `operator_accepts` or
////    `owner_accepts`), shut down, read an image.
////    `upgrade_home` also builds the home's capabilities. The owner's operating
////    page is handed `home_elsewhere_capability` (protocol-change/085), whose
////    reads run in `read_task` through `elsewhere_for`, which repeats the owner
////    check before the daemon dials any other orchestrator. The page's "Where"
////    and "Show more" are clicks beneath `home.table_path`, so `home_accepts`
////    already admits them. The admin page's machines are read in tasks of their
////    own, apart from the people read, so a fan-out that waits seconds for a
////    machine never holds up the catalogue: `admin_deployment_task` runs
////    `admin_deployment_for` and `admin_elsewhere_task` runs
////    `admin_elsewhere_for`, each repeating the owner check before the daemon
////    dials anything. The page's rows and tabs are clicks beneath
////    `admin.body_path`, so `admin_accepts` already admits them.
//// 4. Afterwards the handler forwards browser frames, writes the component's
////    frames to the browser, and on the relay's `Ended` schedules `Stop`. A
////    relayed page's retry ending goes through `report_ending` instead: the
////    socket stays open and `Held` starts the wait, which sends `Stop` once
////    the box answers or the page's own standing ends.
//// 5. `closing` turns an ending's close code into mist's clean stop (1000) or
////    its abnormal one (4000, which the client runtime retries).
////
//// ## Transitions
////
//// <!-- transitions: ui_socket.Phase -->
////
//// | state | Admit | browser text | component frame | Ended | Held | Stop | binary, closed, shutdown |
//// | --- | --- | --- | --- | --- | --- | --- | --- |
//// | `Pending` | `Serving` once the permit transfers and the component starts; otherwise `closing` with a retry close | socket stops | socket stops | socket stops | socket stops | socket stops | socket stops |
//// | `Serving` | socket stops | forwarded to the component, filtered by role; stays `Serving` | written to the browser, stays `Serving`; socket stops if the write fails | stays `Serving`; schedules `Stop` after the grace period | stays `Serving`; starts `ui_wait`, which sends `Stop` with a retry close once | `closing`: clean stop or retry close | socket stops |
////
//// Leaving `Serving` for any reason runs the component's shutdown from
//// `on_close`.

import broker/token
import client/attention as store
import client/daemon/attention_door
import client/daemon/folder_listing
import client/daemon/insight_home
import client/daemon/manager
import client/daemon/new_folder
import client/daemon/project_start
import client/daemon/root
import client/daemon/server
import client/daemon/shareable
import client/daemon/ui_feed
import client/daemon/ui_http
import client/daemon/ui_login
import client/daemon/ui_peers
import client/daemon/ui_project
import client/daemon/ui_projects
import client/daemon/ui_relay
import client/daemon/ui_sessions
import client/daemon/ui_top
import client/daemon/ui_wait
import client/daemon/upgrade_log
import client/gateway
import client/peer_mail
import client/peers
import client/project_repo
import client/project_standing
import client/protocol as session_protocol
import client/remote/top_relay
import client/remote_escalation
import client/remote_feed
import client/remote_top
import core/agency_limits
import core/attention
import core/ids
import core/json as wire
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor as otp_actor
import gleam/result
import gleam/string
import host/bootstrap
import host/claim
import lustre
import lustre/server_component
import mist
import session_view/connection_event
import session_view/operator
import session_view/snapshot
import session_view/text_hygiene
import session_view/transcript_image
import session_view/worktree_view
import storage/access
import storage/catalogue
import storage/domain
import telemetry/field
import telemetry/level
import telemetry/log
import telemetry/owner
import web_view/actions
import web_view/admin
import web_view/approval_evidence
import web_view/attention_feed as page_attention
import web_view/component
import web_view/creations
import web_view/elsewhere as page_elsewhere
import web_view/ending
import web_view/folder_browse
import web_view/grants
import web_view/home
import web_view/insights_pane
import web_view/invites
import web_view/item_pane
import web_view/machines
import web_view/names
import web_view/operator_page
import web_view/orchestrators as relayed_roster
import web_view/page
import web_view/passkeys
import web_view/peer_links
import web_view/placements
import web_view/projects as page_projects
import web_view/relayed
import web_view/remembered
import web_view/renames
import web_view/review_feed
import web_view/sessions
import web_view/signins
import web_view/thread_send
import web_view/worktrees
import weft
import weft/poll

/// The inbound frame limit on an operator's page socket: 12 MiB, which holds
/// a text prompt and up to `web_view/image.max_attached_bytes` of images (8 MiB
/// before base64, a third more after) in one submit event, and is well under
/// the terminal's 32 MiB. It was 1 MiB while the page sent text alone
/// (protocol-change/051, the operator addendum); the addendum on images raised
/// it and says why. An observer's page keeps the 64 KiB an observer's
/// connection class has. The permit an operator's page holds is charged
/// `root.operator_peak` (64 MiB, the `PageOperator` class), which covers the transient peak of one such
/// submit: the frame, the event string, the parsed images, their decoded bytes
/// and the re-encoding, five copies of at most 12 MiB.
pub const operator_frame_limit = 12_582_912

/// How long a page's request to resume a saved session waits for the session to
/// become resident, in milliseconds. A session that is not resident by then is
/// refused in the fixed words and no ticket is minted, though the registry may
/// still finish the open and the session then shows as running on the next
/// read. Thirty seconds is a terminal's patience for the same open, and the
/// bound is on the wait and not on the open, which the registry owns.
pub const resume_wait_ms = 30_000

// How long a request for an image waits for the component's answer, in
// milliseconds. The component answers from a lane it holds in memory, so a
// second is long; a component that does not answer in that time is gone or
// stuck, and the request is refused rather than held.
@internal
pub const image_wait_ms = 2000

// How long a page's socket stays open after the relay reports the page
// ended, in milliseconds. The component reduces the close as it arrives,
// so its last patch is one message behind; a quarter second covers a
// component busy with a batch when the close lands.
const ended_grace_ms = 250

type Signal {
  // The self-addressed message that runs admission, queued by `on_init`.
  Admit

  // One message from the component for the browser's client runtime,
  // already encoded, so the socket's state names no component's type.
  Client(frame: json.Json)

  // The relay ended from the gateway's side; the page closes shortly.
  Ended(reason: ending.Ending)

  // The delayed close after `Ended`, once the component has drawn its end,
  // with the close code that ending calls for.
  Stop(close: ending.Close)

  // A relayed page's link ended in a way that may clear. The socket stays open,
  // so the page keeps what it drew under the waiting notice, and `awaiting`
  // asks the orchestrator whether it answers. The socket closes with a retry,
  // once, when it does (`ui_wait`).
  Held(lead: ui_wait.Lead, awaiting: fn() -> ui_wait.Reach)
}

// A serving page is the two things the socket does with its component:
// hand it a browser frame (or drop it), and shut it down.
type Phase {
  // Admission owns the resolved attachment only until the component starts.
  // Keeping it in the handler would retain that runtime after Serving begins.
  Pending(
    signals: process.Subject(Signal),
    admit: fn(process.Subject(Signal)) -> mist.Next(Phase, Signal),
  )
  Serving(
    forward: fn(String) -> Nil,
    shutdown: fn() -> Nil,
    signals: process.Subject(Signal),
  )
}

/// The browser messages an observer's page takes: exactly one kind,
/// Lustre's `EventFired` for a `click`, and only at five places. A fifth, added
/// after the four below, is `component.context_refresh_path`, the Refresh
/// button of the context breakdown, whose message carries nothing and asks the
/// page's own lane for a fresh read of the board it already draws
/// (protocol-change/075). One is
/// `component.older_path`, the lane's "Load older" button, whose message asks
/// for a read of older history and nothing else (protocol-change/051, the
/// addendum on history paging). The other is any path beneath
/// `component.strip_path`, the agent strip's chip list, where each handler is
/// a chip's button and its message moves the page's focus to that chip's
/// strand, which is a change of what the page reads and sends no command (the
/// addendum on strand focus). The strand is named by the message the server
/// drew and not by the frame, so the frame chooses among the chips and cannot
/// name a strand. The third is `component.home_path`, the "Home" button of a
/// page opened from a home, whose message carries nothing and whose answer is
/// a ticket the daemon mints for the page's own principal and ceiling
/// (`home_ticket_for`; protocol-change/065, the second pull request). The
/// fourth is the divider of a settled turn's work (`component.fold_click`),
/// whose message names a fold by a number the server drew into the handler and
/// asks the page to draw or drop that turn's steps from records it already
/// holds, so it reads nothing new and sends nothing (protocol-change/070). It
/// is admitted at the divider's exact path and nowhere beneath or beside it.
/// A fifth is the button after a shortened message (`component.message_click`),
/// whose message names the message by the block key the server drew into the
/// handler and asks the page to draw the whole text from the entry the block
/// already holds, so it too reads nothing and sends nothing (the addendum to
/// protocol-change/070 on messages), and is admitted at its two exact paths.
/// A sixth is `component.rail_click`, the live rail's insight press, at exactly
/// the shape that predicate names, where each handler is an insight's
/// button, whole or folded, and its message asks the page to
/// draw that insight folded, or whole again if it is folded: a key the server drew into the
/// handler, so the frame cannot name one, and a change of what the page
/// draws that reads and sends nothing (the addendum to protocol-change/051 on
/// the live rail). The buttons beneath a stuck strand's or a find's card on that
/// rail (`component.rail_retry`, `component.rail_close`) retry and close, so
/// they are an operator's alone: an observer's page draws none and this list
/// names none of their paths (the addendum on the live rail's actions). Every
/// other message is dropped here, a batch included, so
/// it costs the component no render; the gateway refuses any mutation from an
/// observer's binding on its own, whatever reaches it. A click beneath
/// `component.sidebar_path`, where an operator's page has its session
/// buttons, is dropped: an observer's page has no sidebar, and switching
/// sessions is an operator's (the addendum on switching sessions).
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.observer_accepts("{\"kind\":1,\"name\":\"submit\"}")
/// ```
pub fn observer_accepts(frame: String) -> Bool {
  // This branch resolves json parse frame observer_click before the operation continues.
  case json.parse(frame, observer_click()) {
    Ok(accepted) -> accepted
    Error(_) -> False
  }
}

/// Decodes click events permitted for observer-class access.
fn observer_click() -> decode.Decoder(Bool) {
  use kind <- decode.field("kind", decode.int)
  use name <- decode.field("name", decode.string)
  use path <- decode.field("path", decode.string)
  decode.success(
    kind == 1
    // This branch resolves name before the operation continues.
    && case name {
      "click" -> observer_path(path)
      "input" -> path == component.notes_search_path
      _ -> False
    },
  )
}

/// The seven places an observer's click may fire: the older button, the Home
/// button, the context breakdown's Refresh button, a chip beneath the strip's
/// list, an insight's button on the live rail, the divider of a settled turn's
/// work, and the button after a shortened message. The list's own path is not
/// a chip, so that prefix includes the separator; an insight, a divider and a
/// message's button are admitted only at the exact paths `rail_click`,
/// `fold_click` and `message_click` name.
fn observer_path(path: String) -> Bool {
  path == component.older_path
  || path == component.latest_path
  || path == component.home_path
  || path == component.context_refresh_path
  || string.starts_with(path, component.notes_path <> "\t")
  || string.starts_with(path, component.strip_path <> "\t")
  || component.rail_click(path)
  || component.fold_click(path)
  || component.message_click(path)
}

/// The browser messages a member operator's page takes: Lustre's `EventFired`
/// for the events its view attaches, a `click` and a `submit`, alone or
/// batched. Every other message is dropped before it reaches the component. A
/// click is admitted at any path but one, so the session buttons beneath
/// `component.sidebar_path` and a peer message's Open button need no entry of
/// their own; Lustre dispatches the event only to a handler the page drew at
/// that path, and the daemon checks the session again before it mints a ticket
/// (`ticket_for`). The two places it drops are `component.invite_path` and
/// `component.rename_path` and `component.peers_path` and anything beneath
/// them, the invitation control, the rename control and the peer-link section,
/// which are an owner's and which this page does not draw (`owner_accepts`; the
/// addendum on inviting from the session page, and protocol-change/067 and
/// 077). A message in a batch that reaches one of them drops the
/// whole batch.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.operator_accepts("{\"kind\":1,\"name\":\"click\"}")
/// ```
pub fn operator_accepts(frame: String) -> Bool {
  accepts(frame, ExceptOwner)
}

/// The browser messages an owner's page takes: what `operator_accepts` takes,
/// and an event at or beneath `component.invite_path` and
/// `component.rename_path` as well. It is the one socket that admits the
/// invitation control's buttons and the rename form's submit, and it is started
/// only for a page whose principal is the daemon's owner.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.owner_accepts("{\"kind\":1,\"name\":\"submit\"}")
/// ```
pub fn owner_accepts(frame: String) -> Bool {
  accepts(frame, Everywhere)
}

/// The browser messages an observer's page takes when it holds the Insights tab
/// (protocol-change/051, the addendum on the session's Insights tab): what
/// `observer_accepts` takes, and a `click` and a `keydown` beneath
/// `component.insights_prefix`. It is chosen only for a page whose transport holds
/// the capability, so every other page drops both at that path whatever a frame
/// names. A `keydown` is admitted only with the seven properties the tab asks the
/// browser for and nothing else, and at most one to a frame.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.observer_accepts_with_insights("{\"kind\":1,\"name\":\"submit\"}")
/// ```
pub fn observer_accepts_with_insights(frame: String) -> Bool {
  session_admitted(frame, ObserverRights)
}

/// What `operator_accepts` takes, and the Insights tab's events as
/// `observer_accepts_with_insights` does.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.operator_accepts_with_insights("{\"kind\":1,\"name\":\"keydown\"}")
/// ```
pub fn operator_accepts_with_insights(frame: String) -> Bool {
  session_admitted(frame, OperatorRights(ExceptOwner))
}

/// What `owner_accepts` takes, and the Insights tab's events as
/// `observer_accepts_with_insights` does.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.owner_accepts_with_insights("{\"kind\":1,\"name\":\"keydown\"}")
/// ```
pub fn owner_accepts_with_insights(frame: String) -> Bool {
  session_admitted(frame, OperatorRights(Everywhere))
}

// Whose events a session page's socket admits beside the Insights tab's.
type SessionRights {
  ObserverRights
  OperatorRights(reach: Reach)
}

/// Reads a frame as a session page that holds the Insights tab admits it. A frame
/// is admitted when every event in it is and it carries no more than one key press,
/// since a person's key press makes one event and a longer run is not a person.
fn session_admitted(frame: String, rights: SessionRights) -> Bool {
  case json.parse(frame, session_event(rights)) {
    Ok(Verdict(admission: Admitted, keys:, menus: _)) ->
      keys <= insights_events_per_frame
    Ok(Verdict(admission: Refused, keys: _, menus: _)) | Error(_) -> False
  }
}

/// One event of a session page. The tab's own events are read apart from the rest,
/// because a key press carries data the socket reads and must carry nothing else.
/// An observer's page takes no batch, as `observer_click` takes none.
fn session_event(rights: SessionRights) -> decode.Decoder(Verdict) {
  use kind <- decode.field("kind", decode.int)

  // An event is the tab's own when its path is beneath the tab's prefix, and then
  // only a click or a key press is admitted; any other event is judged by role.
  case kind {
    1 -> {
      use name <- decode.field("name", decode.string)
      use path <- decode.optional_field("path", "", decode.string)

      // The tab's key press is read for its exact shape.
      case string.starts_with(path, component.insights_prefix), name {
        True, "keydown" -> key_event()
        True, "click" -> plain(Admitted)
        True, _ -> plain(Refused)
        False, _ ->
          plain(case session_event_allowed(rights, name, path) {
            True -> Admitted
            False -> Refused
          })
      }
    }
    3 if rights != ObserverRights -> {
      use messages <- decode.field(
        "messages",
        decode.list(decode.recursive(fn() { session_event(rights) })),
      )

      // A batch is admitted when it holds an event and every event is.
      decode.success(Verdict(
        admission: case
          messages != []
          && list.all(messages, fn(each) { each.admission == Admitted })
        {
          True -> Admitted
          False -> Refused
        },
        keys: list.fold(messages, 0, fn(sum, each) { sum + each.keys }),
        menus: 0,
      ))
    }
    _ -> plain(Refused)
  }
}

/// What a session page admits outside the Insights tab: what its role's own
/// predicate admits (`observer_click` and `accepted`).
fn session_event_allowed(
  rights: SessionRights,
  name: String,
  path: String,
) -> Bool {
  case rights, name {
    ObserverRights, "click" -> observer_path(path)
    ObserverRights, "input" -> path == component.notes_search_path
    ObserverRights, _ -> False
    OperatorRights(reach:), "click" | OperatorRights(reach:), "submit" ->
      reaches(reach, path)
    OperatorRights(reach:), "input" ->
      path == component.notes_search_path && reaches(reach, path)
    OperatorRights(_), _ -> False
  }
}

// Where an operator-class socket admits an event.
type Reach {
  // At any path: an owner's page.
  Everywhere

  // At any path but the owner controls': a member operator's page.
  ExceptOwner
}

/// Accepts keeps this client decision explicit for its callers.
fn accepts(frame: String, reach: Reach) -> Bool {
  // This branch resolves json parse frame accepted reach before the operation continues.
  case json.parse(frame, accepted(reach)) {
    Ok(accepted) -> accepted
    Error(_) -> False
  }
}

/// An event names its path when the browser sent one. A frame with none
/// cannot name a handler and is judged as a click at no path, which the
/// runtime drops if nothing is drawn there.
fn accepted(reach: Reach) -> decode.Decoder(Bool) {
  use kind <- decode.field("kind", decode.int)

  // This branch resolves kind before the operation continues.
  case kind {
    1 -> {
      use name <- decode.field("name", decode.string)
      use path <- decode.optional_field("path", "", decode.string)
      decode.success(
        {
          name == "click"
          || name == "submit"
          || { name == "input" && path == component.notes_search_path }
        }
        && reaches(reach, path),
      )
    }
    3 -> {
      use messages <- decode.field(
        "messages",
        decode.list(decode.recursive(fn() { accepted(reach) })),
      )
      decode.success(messages != [] && list.all(messages, fn(ok) { ok }))
    }
    _ -> decode.success(False)
  }
}

/// Whether a socket of this reach admits an event at `path`. Each owner
/// control's own path is excluded for a member, and so is anything beneath it,
/// with the separator so that a path that merely begins with the same digits is
/// not.
fn reaches(reach: Reach, path: String) -> Bool {
  // This branch resolves reach before the operation continues.
  case reach {
    Everywhere -> True
    ExceptOwner ->
      !beneath(path, component.invite_path)
      && !beneath(path, component.rename_path)
      && !beneath(path, component.peers_path)
      && !beneath(path, component.proposals_path)
  }
}

// Whether `path` is `region` or inside it. A path inside a mapped subtree
// continues with the subtree's own separator (`\r`) and not a tab.
fn beneath(path: String, region: String) -> Bool {
  path == region
  || string.starts_with(path, region <> "\t")
  || string.starts_with(path, region <> "\r")
}

/// Upgrades one checked page request to the component's socket.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.upgrade(root, request, attachment, attachment.instance.gateway)
/// ```
pub fn upgrade(
  daemon: root.Root(instance),
  request: Request(mist.Connection),
  attachment: server.Attachment(instance),
  hub: gateway.Gateway,
  observe: fn() -> Result(wire.JsonValue, String),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  register: fn(ui_sessions.Images) -> Nil,
  seen: server.PageGrant,
) -> Response(mist.ResponseData) {
  let role = role_of(attachment)
  let ceiling = seen.grant.ceiling

  // This branch resolves role before the operation continues.
  let limit = case role {
    Observing -> root.message_limit(root.Observer)
    Operating | Owning -> operator_frame_limit
  }

  let attach =
    ui_relay.Attach(
      hub:,
      binding: gateway.Binding(
        session_id: attachment.session_id,
        epoch: attachment.epoch,
        incarnation: attachment.incarnation,
        connection_id: attachment.connection_id,
        principal: attachment.principal,
        authority: attachment.authority,
        digest: attachment.digest,
        signin: option.map(seen.login, fn(issuer) { issuer.fingerprint }),
        door: gateway.PageDoor,
      ),
      check: ui_relay.while_open(
        authorize_for(
          attachment.registry,
          attachment.epoch,
          attachment.session_id,
          attachment.incarnation,
          attachment.digest,
        ),
        fn() { result.replace(open(), Nil) },
      ),
      ceiling:,
      failed_reader: stop_reader_for(
        attachment.registry,
        attachment.session_id,
        attachment.incarnation,
      ),
    )
  let expected =
    snapshot.Expected(
      attachment.session_id,
      attachment.epoch,
      attachment.incarnation,
    )

  // The barrier that orders the permit's custody transfer against the
  // HTTP process's release, exactly as in `session_socket`.
  let settled = process.new_subject()

  // The capability to invite exists only on an owner's page. Any other page
  // has none to draw a control for or to call. It is made here, from the
  // request's own host, so the address the command names is the one the page
  // was reached at.
  let address = claim_address(request)

  // An invitation and a shareable session are new access, so both are handed
  // only to a page a `loom ui` exchange opened, never to one a bookmark opened
  // (`mints_access`).
  let origin = seen.grant.origin
  let invite =
    invite_capability(role, origin, fn(chosen) {
      invite_for(attachment, origin, tickets, open, address, chosen)
    })

  // The capability to rename is an owner's too, and is made from the same
  // attachment: the session it renames is the attachment's, and the daemon's
  // epoch is the one the router read when it admitted the page.
  let standing = page_standing(attachment, seen)
  let rename =
    rename_capability(role, fn(name, deliver) {
      rename_task(
        standing,
        open,
        attachment.epoch,
        attachment.session_id,
        name,
        deliver,
      )
    })

  // The capability to make the session shareable is an owner's as well, and
  // its task outlives the page it was asked from (`shareable_task`).
  let shareable =
    shareable_capability(role, origin, fn(deliver) {
      shareable_task(attachment, origin, open, deliver)
    })

  // The sidebar's archive action is the home's Archive button on another page:
  // the same capability, so the same rules. It exists only on an owner's
  // operating page that a fresh `loom ui` exchange opened and that was minted
  // for the whole workspace, never on a bookmark's page or a page of one
  // session, and `manage_for` decides each press again.
  let managing =
    home_manage_capability(
      attachment.principal,
      ceiling,
      seen.grant.reach,
      origin,
      fn(action, target, deliver) {
        manage_task(
          standing,
          open,
          attachment.epoch,
          attachment.sessions_directory,
          server.no_moves(),
          action,
          target,
          deliver,
        )
      },
    )

  // The capability to read the workspace is an owner's or an operator's, and
  // the daemon asks `attach.check` again each time it is called, so a page whose
  // grant was revoked or whose UI session ended is refused at its next read.
  // It is made from the instance's own observation of its own workspace, and
  // nothing the page sends reaches it.
  let peer_links =
    peer_links_capability(role, fn(request, deliver) {
      peer_links_task(
        standing,
        open,
        attachment.peers,
        attachment.session_id,
        request,
        deliver,
      )
    })
  let worktree =
    worktree_capability(role, fn(deliver) {
      worktree_task(
        attach.check,
        attach.ceiling,
        fn() { ui_sessions.reserve_worktree_read(tickets, attachment.digest) },
        observe,
        deliver,
      )
    })
  websocket(request, limit, settled, fn(signals) {
    admit(
      daemon,
      attachment,
      attach,
      tickets,
      open,
      register,
      invite,
      rename,
      shareable,
      worktree,
      peer_links,
      managing,
      seen,
      expected,
      signals,
      settled,
    )
  })
}

/// The WebSocket both kinds of page run on: a page of a session
/// (`upgrade`) and the home (`upgrade_home`). `admit` is what the socket does
/// in its first handler turn, which differs: it takes the permit's custody and
/// starts the component the page calls for. Everything after that is the same
/// for both: the browser's frames go to the component's `forward`, the
/// component's frames go to the browser, and an ending closes the socket, or,
/// for a relayed page's retry ending, holds it open until the box answers
/// (`report_ending`).
/// The HTTP process waits on `settled` for the custody transfer to have been
/// attempted, so its release of the permit cannot overtake the transfer.
fn websocket(
  request: Request(mist.Connection),
  limit: Int,
  settled: process.Subject(Nil),
  admit: fn(process.Subject(Signal)) -> mist.Next(Phase, Signal),
) -> Response(mist.ResponseData) {
  let response =
    mist.websocket_with_options(
      request:,
      options: mist.WebsocketOptions(limit, limit, mist.CompressionDisabled),
      on_init: fn(_) {
        let signals = process.new_subject()

        // Mist arms the socket only after this initializer returns, so
        // `Admit` is the first message the handler sees.
        process.send(signals, Admit)
        #(
          Pending(signals, admit),
          Some(process.new_selector() |> process.select(signals)),
        )
      },
      handler: fn(phase, event, socket) {
        // This branch resolves phase event before the operation continues.
        case phase, event {
          Pending(signals, begin), mist.Custom(Admit) -> begin(signals)

          // Nothing can reach a pending socket before its own `Admit`; the
          // arms are spelled out so a change to that order fails closed.
          Pending(..), mist.Text(_)
          | Pending(..), mist.Binary(_)
          | Pending(..), mist.Closed
          | Pending(..), mist.Shutdown
          | Pending(..), mist.Custom(Client(_))
          | Pending(..), mist.Custom(Ended(_))
          | Pending(..), mist.Custom(Stop(_))
          | Pending(..), mist.Custom(Held(..))
          -> mist.stop()

          // The browser's client runtime speaks Lustre's protocol. What the
          // page's role lets through is decided by `forward`.
          Serving(forward, _, _) as serving, mist.Text(text) -> {
            forward(text)
            mist.continue(serving)
          }

          Serving(..) as serving, mist.Custom(Client(frame)) ->
            // This branch resolves mist send_text_frame socket json to_string frame before the operation continues.
            case mist.send_text_frame(socket, json.to_string(frame)) {
              Ok(Nil) -> mist.continue(serving)
              Error(_) -> mist.stop()
            }

          // The gateway ended the page. The relay has already told the
          // component or, for a held page, the wait has (`ui_wait.announced`),
          // and the component reduces the close as it arrives and sends the
          // patch that draws the ended state; closing now could drop that
          // patch, which reaches this socket through the component rather
          // than from the relay. `ended_grace_ms` covers the component's
          // one message and its broadcast. The reason picks the close code:
          // a reason that names no ending is a failure the person resolves.
          Serving(signals:, ..) as serving, mist.Custom(Ended(reason)) -> {
            process.send_after(
              signals,
              ended_grace_ms,
              Stop(ending.close(reason)),
            )
            mist.continue(serving)
          }

          Serving(..), mist.Custom(Stop(close)) -> closing(close)

          // The orchestrator did not answer. The run asks again at growing
          // pauses and hands the socket one `Stop(Retry)` when it does, so a
          // box that stays down costs no socket exit and no crash report per
          // attempt. A page whose own standing ended ends as the feed would end
          // it, with that ending. A second `Held` cannot arrive, because the
          // feed reports its end once.
          Serving(signals:, ..) as serving, mist.Custom(Held(lead, awaiting)) -> {
            ui_wait.start(ui_wait.production(), lead, awaiting, fn(reach) {
              process.send(signals, case reach {
                ui_wait.Standing(why) -> Ended(why)
                ui_wait.Answering | ui_wait.Silent -> Stop(ending.Retry)
              })
            })
            mist.continue(serving)
          }

          Serving(..), mist.Binary(_)
          | Serving(..), mist.Closed
          | Serving(..), mist.Shutdown
          | Serving(..), mist.Custom(Admit)
          -> mist.stop()
        }
      },
      on_close: fn(phase) {
        // This branch resolves phase before the operation continues.
        case phase {
          Serving(shutdown:, ..) -> shutdown()
          Pending(..) -> Nil
        }
      },
    )

  // This branch resolves response body before the operation continues.
  case response.body {
    mist.Websocket -> {
      let _ = process.receive(settled, within: 5000)
      Nil
    }
    mist.Bytes(_) | mist.Chunked | mist.File(..) | mist.ServerSentEvents -> Nil
  }

  response
}

/// Stops image reader processes associated with the terminated session.
fn stop_reader_for(
  registry: manager.Manager(instance),
  session_id: String,
  incarnation: String,
) -> fn() -> Nil {
  fn() {
    let _ = manager.stop_if_incarnation(registry, session_id, incarnation)
    Nil
  }
}

/// Upgrades one checked home request to the home component's socket
/// (protocol-change/065).
///
/// The home is bound to no session, so there is no relay, no lane and no
/// gateway: the socket starts `web_view/home`, which asks the daemon for the
/// principal's sessions when it opens and on a timer, and draws them. The
/// permit is an observer's, whose frame limit is the one this socket takes,
/// since the home takes only clicks, `home_accepts` admits nothing else, and a
/// click is a few dozen bytes.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.upgrade_home(root, request, attachment, tickets, open, seen)
/// ```
pub fn upgrade_home(
  daemon: root.Root(instance),
  request: Request(mist.Connection),
  attachment: server.HomeAttachment(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  seen: server.PageGrant,
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
  relay: top_relay.Relay,
  visit: Option(server.Visit),
  register: fn(ui_sessions.Images) -> Nil,
) -> Response(mist.ResponseData) {
  let settled = process.new_subject()
  let limit = root.message_limit(root.Observer)
  let ceiling = seen.grant.ceiling
  let standing = home_standing(attachment, seen)

  // An owner's page minted to operate may rename the sessions it lists
  // (protocol-change/067) and create new ones (protocol-change/065, the fourth
  // pull request). Each is its own capability, handed to that page alone, and
  // each is checked again by the daemon when the request runs (`rename_for`,
  // `create_for`). Both forms submit beneath `home.table_path`, so the owner's
  // socket admits a submit when it holds either capability, and every other home
  // draws no control and drops the event. Which form a submit belongs to is
  // decided by the component, where each form's own decoder and message are.
  let rename =
    home_rename_capability(
      attachment.principal,
      ceiling,
      fn(target, name, deliver) {
        rename_task(standing, open, attachment.epoch, target, name, deliver)
      },
    )
  let creating =
    home_create_capability(
      attachment.principal,
      ceiling,
      fn(place, name, sharing, roles, agency, worktree, prompt, deliver) {
        create_task_with_agency(
          standing,
          tickets,
          open,
          attachment.create,
          fn(session) {
            manager.delete_session(
              attachment.registry,
              attachment.digest,
              attachment.epoch,
              session,
              attachment.sessions_directory,
            )
            |> result.replace(Nil)
          },
          new_folder.check(_, attachment.state_root),
          place,
          name,
          sharing,
          roles,
          agency,
          worktree,
          prompt,
          first_message_for(attachment, gateway_of),
          deliver,
        )
      },
    )

  // The inbox's message field (protocol-change/118) is the owner's alone and
  // is built as the creation is. Its form submits beneath `home.table_path`,
  // which the owner's socket already admits, so no admission is added; the
  // capability is what makes the field exist, and `thread_send_for` is what
  // decides each press.
  let thread_sending =
    home_thread_send_capability(
      attachment.principal,
      ceiling,
      fn(session, text, delivery, deliver) {
        thread_send_task(
          standing,
          open,
          message_to(attachment, gateway_of),
          session,
          text,
          delivery,
          deliver,
        )
      },
    )

  // The attention feed's reads belong to every page, and its acts to the
  // owner's operating page alone (protocol-change/120). The acts reach the
  // daemon's own door, which reads authority from the registry at each press;
  // the page's submit is admitted by the rule that admits the message form.
  let brief_of = attachment.brief
  let timeline_of = attachment.timeline
  let span_of = attachment.span
  let home_attention =
    home_attention_capability(
      attachment.principal,
      ceiling,
      home.Attention(
        feed: fn(ids, deliver) {
          activity_task(attachment.attention, ids, deliver)
        },
        saved: fn(ids, deliver) {
          read_task(deliver, fn() { attachment.saved_attention(ids) })
        },
        record: fn(session, id, deliver) {
          read_task(deliver, fn() {
            record_for(attachment.attention_reach, session, id)
          })
        },
        approvals: fn(session, deliver) {
          read_task(deliver, fn() {
            approvals_for(attachment.attention_reach, session)
          })
        },
        brief: fn(session, since, deliver) {
          read_task(deliver, fn() {
            brief_of(session, since)
            |> result.map_error(fn(refusal) { refusal.words })
          })
        },
        timeline: fn(session, before, limit, deliver) {
          read_task(deliver, fn() {
            timeline_of(session, before, limit)
            |> result.map_error(fn(refusal) { refusal.words })
          })
        },
        span: fn(session, last, from_seq, to_seq, deliver) {
          read_task(deliver, fn() {
            span_of(session, last, from_seq, to_seq)
            |> result.map_error(fn(refusal) { refusal.words })
          })
        },
        review_pause_ms: ui_sessions.worktree_read_window_ms + 500,
        review: Some(fn(session, deliver) {
          read_task(deliver, fn() {
            review_for(standing, open, attachment.review, session)
          })
        }),
        act: None,
      ),
      home.Act(
        answer: fn(session, ask, revision, form, deliver) {
          read_task(deliver, fn() {
            answer_ask_for(
              standing,
              open,
              attachment.attention_reach.endpoint,
              message_to_strand(attachment, gateway_of),
              session,
              ask,
              revision,
              form,
            )
            |> answer_outcome
          })
        },
        close: fn(session, find, revision, closure, deliver) {
          read_task(deliver, fn() {
            close_find_for(
              standing,
              open,
              attachment.attention_reach.endpoint,
              session,
              find,
              revision,
              closure,
            )
            |> close_outcome
          })
        },
        dismiss_stuck: fn(session, strand, operation, deliver) {
          read_task(deliver, fn() {
            dismiss_stuck_for(
              standing,
              open,
              attachment.attention_reach.endpoint,
              session,
              strand,
              operation,
            )
            |> dismiss_outcome
          })
        },
        strand: fn(session, strand, text, delivery, deliver) {
          thread_send_within(
            fn() {
              strand_send_for(
                standing,
                open,
                message_to_strand(attachment, gateway_of),
                session,
                strand,
                text,
                delivery,
              )
            },
            thread_send_ms,
            deliver,
          )
        },
      ),
    )

  // The model profiles the new-session forms offer (protocol-change/076) are the
  // owner's creation capability's own concern, so only a page that holds it is
  // told of them. The read is of the daemon's configuration file, made here in
  // the request's process and never in the page's runtime. A page learns the
  // names when it opens; a creation checks the chosen one again when it runs,
  // so a configuration edited since is refused in fixed words, not trusted.
  let profiles = case creating {
    Some(_) -> attachment.profiles()
    None -> []
  }

  // The model keys the forms offer as the session's main model are told to the
  // same pages, read the same way and checked again at the creation
  // (protocol-change/080). Only the keys are read out of the configuration.
  let models = case creating {
    Some(_) -> attachment.models()
    None -> []
  }

  // The executors a registered workspace may be created on (protocol-change/078)
  // are told to the same page for the same reason, and are the daemon's startup
  // capture, so there is no read to make. A creation checks the executor again
  // when it runs (`server.create_session`), so a name a page was never told of
  // is refused as `UnknownExecutor` whatever it sends.
  let executors = case creating {
    Some(_) -> attachment.executors
    None -> []
  }

  // The pools are told the same way and checked again the same way
  // (`UnknownPool`). The state of each executor and pool, which the creation
  // panel draws on its cards (protocol-change/085), is the one thing here that
  // costs a read: the daemon connects to its executors, so the read runs in a
  // task of its own, started when the owner opens the panel, and the page's
  // runtime never waits for it. A page without the creation capability is given
  // no pools and a read that asks nobody.
  let pools = case creating {
    Some(_) -> attachment.pools
    None -> []
  }

  let read_placements = attachment.placements
  let placing = fn(deliver) {
    // This branch resolves creating before the operation continues.
    case creating {
      Some(_) -> read_task(deliver, read_placements)
      None -> Nil
    }
  }

  // The owner's recent folders (protocol-change/074) go with the creation, since
  // they exist to start one from. A read or a forget runs in a task of its own
  // and the daemon's home directory is read there too, so the runtime never
  // waits on the filesystem. A daemon that cannot find its home directory lists
  // no folder.
  let folders =
    home_folders_capability(
      attachment.principal,
      ceiling,
      home.Folders(
        recent: fn(deliver) {
          read_task(deliver, fn() {
            // This branch resolves new_folder home before the operation continues.
            case new_folder.home() {
              Ok(directory) -> recent_for(standing, open, directory)
              Error(_) -> []
            }
          })
        },
        forget: fn(id, deliver) {
          read_task(deliver, fn() {
            // This branch resolves new_folder home before the operation continues.
            case new_folder.home() {
              Ok(directory) -> forget_for(standing, open, directory, id)
              Error(_) -> []
            }
          })
        },
        // The folder picker's directory listing (protocol-change/132) is a read
        // of the filesystem, so it runs in a task of its own like the reads
        // above and never in the page's runtime.
        browse: fn(trail, deliver) {
          browse_within(
            fn() { browse_for(standing, open, new_folder.home, trail) },
            browse_ms,
            deliver,
          )
        },
        // The folder index (protocol-change/132, the addendum on searching) is
        // one walk of the home, so it is a task of its own under a deadline, and
        // the page asks for one build at a time.
        index: fn(seeds, deliver) {
          within_deadline(
            fn() { index_for(standing, open, new_folder.home, seeds) },
            browse_ms,
            Error(folder_browse.Unreadable),
            deliver,
          )
        },
      ),
    )

  // The owner's other orchestrators (protocol-change/085) are read in tasks of
  // their own, because the daemon dials them, and delivered by the page's
  // numbered read. The "Where" and "Show more" presses are clicks beneath
  // `home.table_path`, which every home's socket admits, so no admission is
  // added: the capability is what makes the group exist, and the page honours a
  // press only for a row it holds.
  let elsewhere =
    home_elsewhere_capability(
      attachment.principal,
      ceiling,
      home.Elsewhere(
        groups: fn(deliver) {
          read_task(deliver, fn() {
            elsewhere_for(standing, open, attachment.elsewhere, None, None)
          })
        },
        next: fn(group, after, deliver) {
          read_task(deliver, fn() {
            elsewhere_for(
              standing,
              open,
              attachment.elsewhere,
              Some(group),
              Some(after),
            )
          })
        },
      ),
    )

  // The owner's projects (protocol-change/106, the addendum on the web view) are
  // read and answered in tasks of the page's own, as the other orchestrators
  // are. The section is the head of the inbox list, beneath `home.table_path`,
  // so its buttons are clicks and its forms are submits that region already
  // admits (`home_event`) and no admission is added. The capability is what makes
  // the section exist and each message the component ignores without it, and
  // `projects_for` and its siblings are what decide each read and answer.
  let projecting =
    option.then(attachment.projects, fn(feed) {
      home_projects_capability(
        attachment.principal,
        ceiling,
        home.Projects(
          boards: fn(deliver) {
            read_task(deliver, fn() { projects_for(standing, open, feed) })
          },
          ticket: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              ticket_read_for(standing, open, feed, project, ticket)
            })
          },
          answer: fn(project, ticket, seq, text, deliver) {
            read_task(deliver, fn() {
              answer_for(standing, open, feed, project, ticket, seq, text)
            })
          },
          close: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              close_for(standing, open, feed, project, ticket)
            })
          },
          stop: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              stop_ticket_for(standing, open, feed, project, ticket)
            })
          },
          retry: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              retry_ticket_for(standing, open, feed, project, ticket)
            })
          },
          recheck: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              recheck_ticket_for(standing, open, feed, project, ticket)
            })
          },
          publish: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              publish_ticket_for(standing, open, feed, project, ticket)
            })
          },
          land: fn(project, ticket, deliver) {
            read_task(deliver, fn() {
              land_ticket_for(standing, open, feed, project, ticket)
            })
          },
          settings: fn(project, deliver) {
            read_task(deliver, fn() {
              settings_for(standing, open, feed, project)
            })
          },
          set_settings: fn(project, revision, changes, publish_to, deliver) {
            read_task(deliver, fn() {
              set_settings_for(
                standing,
                open,
                feed,
                project,
                revision,
                changes,
                publish_to,
              )
            })
          },
          post: fn(project, request, text, deliver) {
            read_task(deliver, fn() {
              post_for(standing, open, feed, project, request, text)
            })
          },
          govern: fn(project, request, deliver) {
            read_task(deliver, fn() {
              govern_for(standing, open, feed, project, request)
            })
          },
          place: place_for(standing, open, feed),
          propose: fn(folder, deliver) {
            read_task(deliver, fn() {
              propose_for(
                standing,
                open,
                new_folder.check(_, attachment.state_root),
                feed,
                folder,
              )
            })
          },
          create: fn(folder, check, setup, profile, deliver) {
            read_task(deliver, fn() {
              create_project_for(
                standing,
                open,
                new_folder.check(_, attachment.state_root),
                feed,
                folder,
                check,
                setup,
                profile,
              )
            })
          },
        ),
      )
    })

  // The same fresh home may stop, archive and delete the sessions it lists
  // (protocol-change/065, the addendum on session actions). The click on a row's
  // button is beneath `home.table_path`, which every home's socket admits, so no
  // admission is added: the capability is what makes the buttons exist, and
  // `manage_for` is what decides each press.
  let managing =
    home_manage_capability(
      attachment.principal,
      ceiling,
      seen.grant.reach,
      seen.grant.origin,
      fn(action, target, deliver) {
        manage_task(
          standing,
          open,
          attachment.epoch,
          attachment.sessions_directory,
          attachment.moves,
          action,
          target,
          deliver,
        )
      },
    )

  // The owner's operating home that a `loom ui` exchange opened may also open
  // the admin page, and its socket then admits the one click that asks for it
  // (`home_admin_accepts`). Every other home draws no button and admits no such
  // click, so each layer holds alone.
  let administering =
    home_admin_capability(
      attachment.principal,
      ceiling,
      seen.grant.reach,
      seen.grant.origin,
      fn(deliver) { admin_ticket_task(standing, tickets, open, deliver) },
    )

  // The Insights page (protocol-change/051, the addendum on the Insights pane).
  // It exists only while the development flag is on. `admit_home` chooses the
  // socket's rule from this one value and starts the component with it, so a
  // home that draws the page and a home whose socket admits its events cannot
  // differ.
  let insighting = home_insights_capability(attachment, standing, open)

  // The page's own sign-ins. Every home reads and ends its principal's logins,
  // whatever its ceiling, since they are the principal's own. Only a fresh home
  // is handed the capability to make a device link.
  let epoch = attachment.epoch
  let signing =
    Signing(
      read: fn() { signins_read(standing, open) },
      login: option.map(seen.login, fn(issuer) { issuer.fingerprint }),
      bookmark: option.map(seen.login, fn(issuer) {
        seen.address <> page.login_home_path(issuer.key)
      }),
      out: fn(fingerprint) {
        sign_out_for(standing, tickets, epoch, open, fingerprint)
      },
      all: fn() { sign_out_all_for(standing, tickets, epoch, open) },
      device: device_capability(seen.grant.origin, fn() {
        device_link_for(standing, tickets, open, seen.address)
      }),
      who: fn() { name_read(standing, open) },
      rename_self: home_rename_self_capability(ceiling, fn(name, deliver) {
        rename_self_task(standing, open, epoch, name, deliver)
      }),
      passkeys: home_passkeys_capability(
        attachment.principal,
        ceiling,
        seen.grant.origin,
        seen.key,
        fn(deliver) {
          read_task(deliver, fn() { passkeys_read(standing, open) })
        },
        fn(fingerprint) {
          remove_passkey_for(standing, epoch, open, fingerprint)
        },
      ),
    )

  // A page opened on a session of another orchestrator (protocol-change/094) is
  // handed the functions that ask that orchestrator, and no other page is. The
  // server admitted the route only for the owner's operating page and a
  // configured orchestrator; every function checks the page's standing again.
  //
  // The choice between the live page and the transcript is made here, before the
  // socket starts any component, and it is made again at every reconnect.
  let chosen = option.map(visit, choose(relay, _, attachment.principal))

  // Only the transcript page says why it is not the live one.
  let fallback = case chosen {
    Some(TranscriptPage(why:)) -> why
    Some(LivePage(_)) | None -> relayed.Unsaid
  }

  let visiting =
    option.map(visit, visiting_for(
      standing,
      open,
      relay,
      attachment.principal.display_name,
      fallback,
      _,
    ))

  // The orchestrators the owner's page may start sessions on and list
  // (protocol-change/094). The capability exists for the owner's operating page
  // of a daemon configured with one, as the creation capability does, and every
  // function in it checks the page again when it runs.
  let orchestrating =
    home_orchestrators_capability(
      attachment.principal,
      ceiling,
      attachment.orchestrators,
      fn() {
        orchestrating_for(
          standing,
          tickets,
          open,
          relay,
          attachment.orchestrators,
          seen.key,
        )
      },
    )

  // A relayed route that chose the live page gets the session component. Every
  // other page is the home component, with the transcript when there is a visit.
  case visit, chosen {
    Some(target), Some(LivePage(reach)) ->
      live_socket(
        request,
        daemon,
        attachment,
        relay,
        target,
        reach,
        tickets,
        open,
        register,
        seen,
        settled,
      )
    Some(_), Some(TranscriptPage(_)) | Some(_), None | None, _ ->
      websocket(request, limit, settled, fn(signals) {
        admit_home(
          daemon,
          attachment,
          fn(target) { ticket_for(standing, tickets, open, target) },
          fn(target, deliver) {
            resume_task(standing, tickets, open, target, deliver)
          },
          rename,
          managing,
          thread_sending,
          home_attention,
          creating,
          profiles,
          models,
          executors,
          pools,
          placing,
          folders,
          elsewhere,
          projecting,
          signing,
          administering,
          visiting,
          orchestrating,
          insighting,
          open,
          ceiling,
          signals,
          settled,
        )
      })
  }
}

/// The check a home's socket makes of each browser frame, from the capabilities
/// the page was handed: the admin click when it may open the admin page, the
/// owner's submits when it may rename or create, and the Insights page's events
/// when it holds that capability. It takes each capability as a value it does
/// not read, so the choice is the one place that pairs a capability with the
/// event it makes possible.
///
/// ## Examples
///
/// ```gleam
/// let admits = ui_socket.home_admission(None, None, None, None)
/// assert !admits("{\"kind\":1,\"name\":\"submit\"}")
/// ```
@internal
pub fn home_admission(
  rename: Option(a),
  creating: Option(b),
  administering: Option(c),
  insights: Option(d),
) -> fn(String) -> Bool {
  // This branch resolves rename creating administering insights before the operation continues.
  case rename, creating, administering, insights {
    _, _, Some(_), None -> home_admin_accepts
    Some(_), _, None, None | None, Some(_), None, None -> home_owner_accepts
    None, None, None, None -> home_accepts
    _, _, Some(_), Some(_) -> home_admin_accepts_with_insights
    Some(_), _, None, Some(_) | None, Some(_), None, Some(_) ->
      home_owner_accepts_with_insights
    None, None, None, Some(_) -> home_accepts_with_insights
  }
}

/// Which page a relayed session's route gets.
pub type Choice {
  /// The box offers the live session page, or a link that is down says the page
  /// should wait for it.
  LivePage(
    /// Whether the box attached the feed.
    reach: Carriage,
  )

  /// The box does not offer the live page, so the 094 transcript page is drawn.
  TranscriptPage(
    /// Why, which the page's heading says.
    why: relayed.Fallback,
  )
}

/// Whether a live page has a feed to carry its frames.
pub type Carriage {
  /// The box attached the feed.
  Attached(
    /// The token, epoch and incarnation the box answered.
    attached: remote_feed.Attached,
  )

  /// The box did not answer, or asked the page to try again, so the session
  /// component starts and draws that it is waiting.
  Waiting

  /// The box holds the most feeds it allows for this daemon, so the component
  /// draws that, which is true and clears within a few seconds.
  Crowded
}

/// Attaches a feed on the orchestrator that runs the session, within `call_ms`,
/// and chooses the page from the answer (protocol-change/108, "Choosing the
/// page"). A box that does not advertise the revision or serves the paged page
/// gets the transcript page with a sentence that says which. A box that does not
/// answer, or has no room for the feed, gets the live page's waiting state,
/// which the browser retries. Anything else the box refuses with its own words
/// gets the transcript page, whose read draws them.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.choose(relay, visit, principal)
/// ```
fn choose(
  relay: top_relay.Relay,
  target: server.Visit,
  principal: access.Principal,
) -> Choice {
  let attach =
    remote_feed.Attach(
      session: target.session,
      principal: principal.id,
      name: principal.display_name,
    )
  chosen(top_relay.attach(relay, target.orchestrator, attach))
}

/// The page an attach's outcome chooses, which is the whole of `choose` apart
/// from the call. Each outcome is one page: a feed is the live page. A box that
/// cannot be reached, or that asked for another try (a saved session that did not
/// open in time, a refused permit, a slow feed host, a failed store) is the live
/// page waiting, because the box offers the page and the attach can succeed
/// later. A box holding the most feeds it allows is the live page waiting with
/// its own words, since an ended feed counts until the box forgets it. A box that
/// lacks the revisions, serves the transcript, or answered something this daemon
/// cannot read is the transcript with the sentence that fits, because retrying an
/// answer that does not read would leave a feed on the box for every try.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.chosen(Error(top_relay.Unsupported))
///   == ui_socket.TranscriptPage(relayed.Absent)
/// ```
@internal
pub fn chosen(
  attached: Result(remote_feed.Attached, top_relay.Failure),
) -> Choice {
  case attached {
    Ok(attached) -> LivePage(Attached(attached))
    Error(top_relay.Unsupported)
    | Error(top_relay.OlderBuild)
    | Error(top_relay.InvalidPeer)
    | Error(top_relay.RequestTooLarge)
    | Error(top_relay.Unreadable(_)) -> TranscriptPage(relayed.Absent)
    Error(top_relay.Refused(remote_top.NotOffered(remote_top.OfferedPage, _))) ->
      TranscriptPage(relayed.Served)
    Error(top_relay.Refused(remote_top.CapReached(remote_top.MaxFeeds, _))) ->
      LivePage(Crowded)
    Error(top_relay.Unreachable)
    | Error(top_relay.Silent)
    | Error(top_relay.PeerChanged) -> LivePage(Waiting)
    Error(top_relay.Refused(refusal)) ->
      case remote_top.retryable(refusal) {
        True -> LivePage(Waiting)
        False -> TranscriptPage(relayed.Unsaid)
      }
    Error(top_relay.NotConfigured(_)) -> TranscriptPage(relayed.Unsaid)
  }
}

/// The Insights capability of a home page (`insight_home.capability`), or
/// nothing when the daemon serves no insights. Every request the page makes
/// first checks that the page is open and that its credential still
/// authenticates as the principal it was admitted for. Every ceiling holds it,
/// since any reader keeps marks of their own (protocol-change/135, section 8).
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.home_insights_capability(attachment, standing, open)
/// ```
@internal
pub fn home_insights_capability(
  attachment: server.HomeAttachment(instance),
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Option(insights_pane.Insights) {
  use daemon <- option.map(attachment.insights)

  insight_home.capability(
    daemon,
    insight_page(attachment, standing, open),
    fn(work) { read_task(fn(_) { Nil }, work) },
  )
}

/// The Insights tab of a session's own page (`insight_home.capability`), or
/// nothing when the daemon serves no insights. The tab is for this session alone:
/// its list of sessions holds this one, read with the page's own credential, so a
/// page that holds the session reads its row whatever its role, and no other
/// session's name or workspace reaches the page. Every request checks that the
/// page is open and that its credential still authenticates as the principal it
/// was admitted for, as the feed's do. A session that is running has no saved
/// summary, so the tab asks for none.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.session_insights(attachment, standing, Owning, open)
/// ```
fn session_insights(
  attachment: server.Attachment(instance),
  standing: Standing(instance),
  role: Role,
  open: fn() -> Result(Int, Nil),
) -> Option(insights_pane.Local) {
  use daemon <- option.map(attachment.insights)
  let registry = attachment.registry
  let session = attachment.session_id

  let page =
    insight_home.Page(
      standing: fn() { same_principal(standing, open) },
      sessions: fn() { own_entry(registry, session) },
      attention: attachment.attention,
      saved: fn(_) { [] },
    )
  let spawn = fn(work) { read_task(fn(_) { Nil }, work) }

  insights_pane.Local(
    switch: switch_for(
      role,
      insight_home.switcher(daemon, page, session, spawn),
    ),
    reads: insight_home.capability(daemon, page, spawn),
    clock: bootstrap.system_time_ms,
  )
}

/// The switch only the owner's page is handed. A member's page and an observer's
/// get none, so they draw no control and the component ignores the messages that
/// would use one; the daemon checks the owner again on every press.
fn switch_for(
  role: Role,
  switch: fn(insights_pane.Switch, fn(insights_pane.Switched) -> Nil) -> Nil,
) -> Option(fn(insights_pane.Switch, fn(insights_pane.Switched) -> Nil) -> Nil) {
  case role {
    Owning -> Some(switch)
    Operating | Observing -> None
  }
}

/// The one session a page is for, read from the registry by its own id. It is
/// not picked out of the sidebar's list, which holds only ordinary sessions and
/// only the first page of them, so a project's router or worker and a session
/// past that page are read like any other. A session the registry cannot give
/// leaves the tab without a read, which it draws as not read yet.
fn own_entry(
  registry: manager.Manager(instance),
  session: String,
) -> Result(List(sessions.Entry), Nil) {
  manager.get(registry, session)
  |> result.map(fn(view) { [listed_entry(view)] })
  |> result.replace_error(Nil)
}

/// What the feed reads about its own page.
fn insight_page(
  attachment: server.HomeAttachment(instance),
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> insight_home.Page {
  insight_home.Page(
    standing: fn() { same_principal(standing, open) },
    sessions: fn() { home_read(attachment, open) |> result.replace_error(Nil) },
    attention: attachment.attention,
    saved: attachment.saved_attention,
  )
}

/// `Ok` while the page is open and its credential authenticates as the principal
/// the page was admitted for.
fn same_principal(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Result(Nil, Nil) {
  use _ <- result.try(open() |> result.replace_error(Nil))
  use principal <- result.try(
    manager.authenticate(standing.registry, standing.digest)
    |> result.replace_error(Nil),
  )

  // The credential must still be the principal's own.
  case principal.id == standing.principal {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

/// Upgrades the request to the socket of a relayed session's live page. The
/// socket's frame limit is an operator's, which is what the permit `home_upgrade`
/// reserved for a relayed route is too (`root.PageOperator`): the page sends
/// prompts and steers to the box.
fn live_socket(
  request: Request(mist.Connection),
  daemon: root.Root(instance),
  attachment: server.HomeAttachment(instance),
  relay: top_relay.Relay,
  target: server.Visit,
  reach: Carriage,
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  register: fn(ui_sessions.Images) -> Nil,
  seen: server.PageGrant,
  settled: process.Subject(Nil),
) -> Response(mist.ResponseData) {
  websocket(request, operator_frame_limit, settled, fn(signals) {
    admit_live(
      daemon,
      attachment,
      relay,
      target,
      reach,
      tickets,
      open,
      register,
      seen,
      signals,
      settled,
    )
  })
}

/// Takes the permit's custody in the socket's first handler turn, as `admit` does,
/// and starts the session component for a relayed session with the feed as its
/// transport. The component's own capabilities that are the laptop's (the
/// sidebar, switching, resuming, going home) are the ones a local page has, and
/// the ones that are a power of the daemon that serves the session (invite,
/// rename, shareable, manage, peers, logins) are not offered, because the box
/// offers none of them over the feed. The workspace read is offered as a request
/// to the box, which decides it (`108.worktree.1`).
fn admit_live(
  daemon: root.Root(instance),
  attachment: server.HomeAttachment(instance),
  relay: top_relay.Relay,
  target: server.Visit,
  reach: Carriage,
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  register: fn(ui_sessions.Images) -> Nil,
  seen: server.PageGrant,
  signals: process.Subject(Signal),
  settled: process.Subject(Nil),
) -> mist.Next(Phase, Signal) {
  let transferred = root.transfer(daemon, attachment.permit, within: 1000)
  process.send(settled, Nil)

  // The page acts as the owner's operating page, which `admitted_visit` checked.
  // Every function that outlives this turn checks it again.
  let role = Operating
  let standing = home_standing(attachment, seen)
  let registry = attachment.registry
  let credential = attachment.digest
  let still_open = fn() {
    // A page whose own session ended is `PageEnded`. One that is open but whose
    // principal no longer authenticates as the owner at the operator's ceiling has
    // lost its access, which is `AccessRevoked`, as 108 says.
    case open() {
      Error(Nil) -> Error(ending.PageEnded)
      Ok(_) ->
        case owner_operating(standing, open) {
          Ok(_) -> Ok(Nil)
          Error(Nil) -> Error(ending.AccessRevoked)
        }
    }
  }

  // The workspace is the box's to read. The capability asks the box for its
  // observation through the feed's own attach, and the box decides whether this
  // feed may have it, so holding the capability grants the laptop nothing. A page
  // with no feed has nothing to ask.
  let worktree = case reach {
    Attached(attached:) ->
      worktree_capability(role, fn(deliver) {
        reading(deliver, fn() {
          relayed_worktree_answer(still_open, fn() {
            top_relay.worktree(relay, target.orchestrator, attached)
          })
        })
      })
    Waiting | Crowded -> None
  }

  // The question a held page asks of its orchestrator: its placements, a read
  // that makes nothing on the box.
  let orchestrator = target.orchestrator

  // The page's own standing comes first (`ui_wait.checked`), so a page whose
  // session ended or whose access was revoked while it waited closes at the
  // next ask and meets the upgrade check.
  let awaiting = fn() {
    ui_wait.checked(still_open, fn() {
      ui_wait.reach_of(top_relay.placements(relay, orchestrator))
    })
  }

  // An attach that was refused as a wait would be refused again at once, so
  // such a page pauses before its first ask. A page that had a feed asks at
  // once, since a lapsed feed on a box that is up clears on the next attach.
  let lead = case reach {
    Attached(..) -> ui_wait.AskAtOnce
    Waiting | Crowded -> ui_wait.PauseFirst
  }

  let transport =
    component.Transport(
      insights: None,
      connect: fn(inbox, opened) {
        // A held page's component has already drawn the ending that held it,
        // and a lane that has failed ignores a later close, so the wait cannot
        // tell the component through `inbox`. `opened` is the one subject the
        // component reads for the whole life of the page, and a refusal sent
        // on it replaces the status, so the ending the wait finds is told
        // there before the socket closes (`ui_wait.announced`).
        let held =
          ui_wait.announced(awaiting, fn(standing) {
            process.send(opened, Error(ending.reason(standing)))
          })
        connect_feed(relay, target, reach, still_open, inbox, opened, fn(why) {
          report_ending(signals, why, lead, held)
        })
      },
      transmit: ui_feed.transmit,
      shut: ui_feed.shut,
      now: bootstrap.monotonic_time_ms,
      sessions: fn(deliver) {
        listed_task(role, fn() { listed(registry, credential) }, deliver)
      },
      activity: session_activity_for(
        role,
        server.watches_of(attachment.activity),
      ),
      open: fn(session) {
        opened_for(role, fn() { ticket_for(standing, tickets, open, session) })
      },
      resume: fn(session, deliver) {
        resumed_for(role, deliver, fn() {
          resume_task(standing, tickets, open, session, deliver)
        })
      },
      invite: None,
      home: home_capability(seen.grant.reach, fn() {
        home_ticket_for(standing, tickets, open)
      }),
      rename: None,
      shareable: None,
      worktree:,
      manage: None,
      logins: None,
      peers: None,
      attention: None,
    )
  let start = live_start(target, reach, attachment.principal.id, transport)

  // Start the component under the operator's admission, as `admit` does.
  case transferred {
    Error(reason) -> {
      upgrade_log.closed_early(upgrade_log.Page, "transfer", reason)
      closing(ending.close(ending.DaemonNotReady))
    }
    Ok(Nil) ->
      case start_page(role, start) {
        Error(Nil) -> {
          upgrade_log.closed_early(
            upgrade_log.Page,
            "start_page",
            "the component did not start",
          )
          closing(ending.close(ending.DaemonNotReady))
        }
        Ok(page) -> {
          register(page.images)
          serving(page, signals)
        }
      }
  }
}

/// Reports a relayed page's ending to its socket. An ending that may clear by
/// itself holds the socket open so the page keeps what it drew, and starts the
/// wait for the orchestrator once the component has drawn the notice, which
/// takes `ended_grace_ms` as it does for a close. An ending the person must
/// resolve closes the socket after the same grace.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.report_ending(signals, ending.PeerUnreachable, lead, awaiting)
/// ```
fn report_ending(
  signals: process.Subject(Signal),
  why: ending.Ending,
  lead: ui_wait.Lead,
  awaiting: fn() -> ui_wait.Reach,
) -> Nil {
  // A retry ending holds the page open and waits for the box, and a final
  // ending closes the socket once the component has drawn it.
  case ending.close(why) {
    ending.Retry -> {
      let _ = process.send_after(signals, ended_grace_ms, Held(lead, awaiting))
      Nil
    }
    ending.Final -> process.send(signals, Ended(why))
  }
}

/// Opens the component's transport: starts the feed client over the feed the
/// socket attached, or, when there is none, says at once that the orchestrator
/// is not answering. Either way the component's start returns at once.
fn connect_feed(
  relay: top_relay.Relay,
  target: server.Visit,
  reach: Carriage,
  still_open: fn() -> Result(Nil, ending.Ending),
  inbox: process.Subject(connection_event.Message),
  opened: process.Subject(Result(ui_feed.Feed, String)),
  ended: fn(ending.Ending) -> Nil,
) -> Nil {
  case reach {
    Attached(attached:) ->
      ui_feed.start(
        ui_feed.Settings(
          relay:,
          orchestrator: target.orchestrator,
          attached:,
          open: still_open,
          inbox:,
          component: process.self(),
          ended:,
        ),
        opened,
      )

    // The component draws the ending it is refused with, and the socket closes
    // with the code a waiting page calls for, so the browser tries again.
    Waiting -> {
      process.send(opened, Error(ending.reason(ending.PeerUnreachable)))
      ended(ending.PeerUnreachable)
    }
    Crowded -> {
      process.send(opened, Error(ending.reason(ending.PeerCrowded)))
      ended(ending.PeerCrowded)
    }
  }
}

/// What the session component starts with for a relayed session: the identity
/// the box answered, the heading's words from its label, and the standing of the
/// owner's page on a session that runs elsewhere. The page's storage identity is
/// the digest of the orchestrator's name and the placement, so a relayed layout
/// never collides with a local workspace's.
fn live_start(
  target: server.Visit,
  reach: Carriage,
  page: String,
  transport: component.Transport(ui_feed.Feed),
) -> component.Start(ui_feed.Feed) {
  // The heading and the identity the lane checks every cut against come from the
  // attach's answer. A page that is waiting has no answer, and checks nothing
  // because it never opens a lane.
  let #(label, expected) = case reach {
    Attached(attached:) -> #(
      labelled(attached.label),
      snapshot.Expected(target.session, attached.epoch, attached.incarnation),
    )
    Waiting | Crowded -> #(
      component.Label(
        name: "",
        workspace: "",
        executor: "",
        pool: "",
        branch: "",
      ),
      snapshot.Expected(target.session, "", ""),
    )
  }

  component.Start(
    session_id: target.session,
    label: Some(label),
    workspace_digest: digest(
      target.orchestrator
      <> "\n"
      <> label.executor
      <> label.pool
      <> label.workspace,
    ),
    expected:,
    standing: component.Standing(
      reader: component.DaemonOwner,
      sharing: None,
      opening: component.FromBookmark,
      machine: target.orchestrator,
      route: component.Relayed(page:),
    ),
    completion_models: [],
    completion_profiles: [],
    transport:,
  )
}

/// The heading's words from the box's label, drawn as the page draws a local
/// session's registration: where the session runs is the executor, the pool or
/// the folder.
fn labelled(label: remote_feed.Label) -> component.Label {
  case label.placement {
    remote_top.Folder(path:) ->
      component.Label(
        name: label.name,
        workspace: path,
        executor: "",
        pool: "",
        branch: "",
      )
    remote_top.Workspace(executor:, name:) ->
      component.Label(
        name: label.name,
        workspace: name,
        executor:,
        pool: "",
        branch: "",
      )
    remote_top.Pooled(pool:, name:) ->
      component.Label(
        name: label.name,
        workspace: name,
        executor: "",
        pool:,
        branch: "",
      )
  }
}

/// The capability a page is handed to start sessions on the orchestrators its
/// daemon relays for and to list theirs (protocol-change/094): `make` for the
/// owner's operating page of a daemon configured with at least one
/// `[orchestrators.<name>]`, and none for any other page. The daemon checks the
/// page again when each function runs (`orchestrating_for`), so holding it grants
/// nothing once the page's standing has changed.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_orchestrators_capability(member, access.Operator, ["box"], make) == None
/// ```
@internal
pub fn home_orchestrators_capability(
  principal: access.Principal,
  ceiling: access.Role,
  names: List(String),
  make: fn() -> home.Orchestrators,
) -> Option(home.Orchestrators) {
  // This branch resolves principal kind ceiling names before the operation continues.
  case principal.kind, ceiling, names {
    access.OwnerPrincipal, access.Operator, [_, ..] -> Some(make())
    access.OwnerPrincipal, access.Operator, []
    | access.OwnerPrincipal, access.Observer, _
    | access.MemberPrincipal, _, _
    -> None
  }
}

/// What the owner's page asks of the orchestrators it relays for. Each function
/// runs in a task of its own and answers once, so the page's runtime never waits
/// on a link, and each call is bounded by the relay's own timeouts, so a box that
/// does not answer holds up only its own reads. A read needs the page to be open.
/// A create is checked again as the owner's operating page, counts against the
/// credential's creation allowance as a local creation does
/// (`ui_sessions.reserve_creation`, protocol-change/094), and is given a request
/// identity and a message identity drawn here, which the relay resends with if an
/// answer is lost, so a create is made once.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.orchestrating_for(standing, tickets, open, relay, ["box"], key)
/// ```
@internal
pub fn orchestrating_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  relay: top_relay.Relay,
  names: List(String),
  key: String,
) -> home.Orchestrators {
  home.Orchestrators(
    key:,
    names:,
    refresh_ms: home.relay_refresh_ms,
    offers: fn(orchestrator, deliver) {
      read_task(deliver, fn() {
        // This branch resolves open before the operation continues.
        case open() {
          Ok(_) -> ui_top.offers(relay, orchestrator)
          Error(Nil) -> relayed_roster.Withheld(why: "this page has ended")
        }
      })
    },
    sessions: fn(orchestrator, deliver) {
      read_task(deliver, fn() {
        // This branch resolves open before the operation continues.
        case open() {
          Ok(_) -> ui_top.listing(relay, orchestrator)
          Error(Nil) -> relayed_roster.Missed(why: "this page has ended")
        }
      })
    },
    create: fn(orchestrator, place, roles, prompt, deliver) {
      read_task(deliver, fn() {
        let allowed = {
          use _ <- result.try(
            owner_operating(standing, open)
            |> result.replace_error("this page can no longer act for you"),
          )
          ui_sessions.reserve_creation(tickets, standing.digest)
          |> result.map_error(fn(_) {
            creations.reason_words(creations.TooMany)
          })
        }

        // This branch resolves allowed before the operation continues.
        case allowed {
          Error(why) -> relayed_roster.Refused(why:)
          Ok(_) ->
            ui_top.found(
              relay,
              orchestrator,
              "web-" <> hex_entropy(16),
              hex_entropy(16),
              place,
              roles,
              prompt,
            )
        }
      })
    },
  )
}

/// The functions the relayed session page asks the other orchestrator with. Each
/// runs in a task of its own, so the page's runtime never waits on the link. A
/// press is checked again as the owner's operating page before anything is sent,
/// and a reply is given a fresh message identity, which the relay resends with
/// if the answer is lost.
fn visiting_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  relay: top_relay.Relay,
  name: String,
  fallback: relayed.Fallback,
  target: server.Visit,
) -> home.Visit {
  let orchestrator = target.orchestrator
  let session = target.session
  let decider = remote_escalation.Decider(principal: standing.principal, name:)
  let acting = fn(act: fn() -> relayed.Outcome) {
    // This branch resolves owner_operating standing open before the operation continues.
    case owner_operating(standing, open) {
      Ok(_) -> act()
      Error(Nil) -> relayed.Refusal(why: "this page can no longer act for you")
    }
  }

  home.Visit(
    orchestrator:,
    session:,
    refresh_ms: home.relay_refresh_ms,
    fallback:,
    read: fn(deliver) {
      read_task(deliver, fn() {
        // This branch resolves open before the operation continues.
        case open() {
          Ok(_) -> ui_top.read(relay, orchestrator, session)
          Error(Nil) -> relayed.Unreached(why: "this page has ended")
        }
      })
    },
    send: fn(text, deliver) {
      read_task(deliver, fn() {
        acting(fn() {
          ui_top.send(relay, orchestrator, session, hex_entropy(16), text)
        })
      })
    },
    stop: fn(deliver) {
      read_task(deliver, fn() {
        acting(fn() { ui_top.stop(relay, orchestrator, session) })
      })
    },
    archive: fn(deliver) {
      read_task(deliver, fn() {
        acting(fn() { ui_top.archive(relay, orchestrator, session) })
      })
    },
    decide: fn(escalation, seq, choice, deliver) {
      read_task(deliver, fn() {
        acting(fn() {
          ui_top.decide(
            relay,
            orchestrator,
            session,
            decider,
            escalation,
            seq,
            choice,
          )
        })
      })
    },
  )
}

// What a home page is handed to manage its principal's sign-ins and name: the
// read, the fingerprint of the login this page belongs to, the bookmark it draws,
// the two ways to end logins and, on a fresh home alone, the way to make a device
// link, the read of the principal's display name and, on a page minted to
// operate, the way to rename the principal.
type Signing {
  Signing(
    read: fn() -> signins.Listing,
    login: Option(String),
    bookmark: Option(String),
    out: fn(String) -> signins.Answer,
    all: fn() -> signins.Answer,
    device: Option(fn() -> signins.Answer),
    who: fn() -> Option(String),
    rename_self: Option(fn(String, fn(names.Answer) -> Nil) -> Nil),
    passkeys: Option(home.Passkeys),
  )
}

/// The capability to rename a listed session that a home page minted for
/// `principal` with `ceiling` is handed: `ask` for the daemon's owner on a page
/// minted to operate, and none for any other (protocol-change/067). The daemon
/// checks both facts again when the request runs (`rename_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_rename_capability(member, access.Operator, ask) == None
/// ```
@internal
pub fn home_rename_capability(
  principal: access.Principal,
  ceiling: access.Role,
  ask: fn(String, String, fn(renames.Answer) -> Nil) -> Nil,
) -> Option(fn(String, String, fn(renames.Answer) -> Nil) -> Nil) {
  // This branch resolves principal kind ceiling before the operation continues.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(ask)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The capability to stop, archive and delete the sessions a home or session
/// page lists, that a home or session page minted for `principal` with `ceiling`, `reach` and `origin` is
/// handed: `ask` for the daemon's owner on a page minted to operate and opened
/// by a fresh `loom ui` exchange, and none for any other (protocol-change/065,
/// the addendum on session actions). The origin rule is the Admin button's
/// (`fresh_home`): a home that a bookmark resumed, a member's home and a
/// read-only link are all refused, so a stolen bookmark cannot delete a
/// session. The daemon checks all of it again when the request runs
/// (`manage_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_manage_capability(member, access.Operator, ui_sessions.Workspace, ui_sessions.Fresh, ask) == None
/// ```
@internal
pub fn home_manage_capability(
  principal: access.Principal,
  ceiling: access.Role,
  reach: ui_sessions.Reach,
  origin: ui_sessions.Origin,
  ask: fn(actions.Action, String, fn(actions.Answer) -> Nil) -> Nil,
) -> Option(fn(actions.Action, String, fn(actions.Answer) -> Nil) -> Nil) {
  // This branch resolves principal kind ceiling fresh_home reach origin before the operation continues.
  case principal.kind, ceiling, fresh_home(reach, origin) {
    access.OwnerPrincipal, access.Operator, Ok(Nil) -> Some(ask)
    access.OwnerPrincipal, access.Operator, Error(Nil)
    | access.OwnerPrincipal, access.Observer, _
    | access.MemberPrincipal, access.Operator, _
    | access.MemberPrincipal, access.Observer, _
    -> None
  }
}

/// The capability to create a session that a home page minted for `principal`
/// with `ceiling` is handed: `ask` for the daemon's owner on a page minted to
/// operate, and none for any other (protocol-change/065, the fourth pull
/// request). The daemon checks both facts again when the request runs
/// (`create_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_create_capability(member, access.Operator, ask) == None
/// ```
@internal
pub fn home_create_capability(
  principal: access.Principal,
  ceiling: access.Role,
  ask: fn(
    creations.Place,
    String,
    creations.Sharing,
    creations.Roles,
    agency_limits.AgencyLimits,
    Option(String),
    String,
    fn(creations.Answer) -> Nil,
  ) -> Nil,
) -> Option(
  fn(
    creations.Place,
    String,
    creations.Sharing,
    creations.Roles,
    agency_limits.AgencyLimits,
    Option(String),
    String,
    fn(creations.Answer) -> Nil,
  ) -> Nil,
) {
  // This branch resolves principal kind ceiling before the operation continues.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(ask)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The capability to send a message to a session from the inbox on Home that a
/// home page minted for `principal` with `ceiling` is handed: `ask` for the
/// daemon's owner on a page minted to operate, and none for any other, so a
/// member's home and an observer's draw no message field
/// (protocol-change/118). It is built as `home_create_capability` is, and the
/// daemon checks both facts again when the request runs (`thread_send_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_thread_send_capability(member, access.Operator, ask) == None
/// ```
@internal
pub fn home_thread_send_capability(
  principal: access.Principal,
  ceiling: access.Role,
  ask: fn(String, String, operator.Delivery, fn(thread_send.Answer) -> Nil) ->
    Nil,
) -> Option(
  fn(String, String, operator.Delivery, fn(thread_send.Answer) -> Nil) -> Nil,
) {
  // Only the owner at the operator's ceiling may send, as for a creation.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(ask)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The longest a message to a session may take to be answered: the gateway's
/// attachment waits up to five seconds and each of the two requests up to six,
/// so a send that has not answered in twenty seconds is not going to.
const thread_send_ms = 20_000

/// Sends one message from a home page to a session its principal holds, or says
/// why not (protocol-change/118). The page sends the session's identity, the
/// text and a delivery, and nothing else: whose message it is, is the page's
/// principal, which the daemon reads from the grant it holds and never from a
/// frame.
///
/// Each step is the daemon's and is made afresh:
///
/// 0. The asking page must still be open (`open`), have an operator's ceiling,
///    and its credential must still authenticate as the daemon's owner
///    (`authorized_owner`). Any failure is `NotHeld`, so a page learns nothing
///    else about its standing.
/// 1. The text must hold something besides whitespace and fit the bound
///    (`thread_send.sendable`), though the page already checked it.
/// 2. `send` is the delivery, which resolves the session as the page's principal
///    (`message_to`).
///
/// It blocks the calling process for as long as the gateway takes, so a page's
/// component never calls it directly: `thread_send_task` runs it in a run of its
/// own.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.thread_send_for(standing, open, send, session, "go on", operator.Prompt)
/// ```
@internal
pub fn thread_send_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  send: fn(String, String, operator.Delivery) -> thread_send.Answer,
  session: String,
  text: String,
  delivery: operator.Delivery,
) -> thread_send.Answer {
  case authorized_owner(standing, open), thread_send.sendable(text) {
    Error(_), _ -> thread_send.Refused(thread_send.NotHeld)
    Ok(_), False ->
      thread_send.Refused(thread_send.NotAccepted(
        "the message is empty or too long",
      ))
    Ok(_), True -> send(session, text, delivery)
  }
}

/// Runs `thread_send_for` in a weft run of its own that returns at once, and
/// delivers its answer as the run's last act, so the page's runtime never waits
/// on the gateway. The run is linked to the page's runtime as `manage_task`'s
/// is: a page that goes away cancels it, and a message the gateway has already
/// taken is the gateway's.
///
/// The send itself runs under a deadline (`thread_send_ms`) inside that run, and
/// the answer is delivered whether the send finished or not, so an outbox that
/// says "Sending…" is always settled. A send that missed its deadline is
/// `NotAccepted`, and the message may or may not have reached the gateway: the
/// words say only that the session did not accept it in time.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.thread_send_task(standing, open, send, session, "go on", operator.Prompt, deliver)
/// ```
@internal
pub fn thread_send_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  send: fn(String, String, operator.Delivery) -> thread_send.Answer,
  session: String,
  text: String,
  delivery: operator.Delivery,
  deliver: fn(thread_send.Answer) -> Nil,
) -> Nil {
  thread_send_within(
    fn() { thread_send_for(standing, open, send, session, text, delivery) },
    thread_send_ms,
    fn(answer) {
      log_not_accepted(session, answer)
      deliver(answer)
    },
  )
}

/// Answers an ask from a home page, or says why not (protocol-change/120). It
/// is `thread_send_for`'s standing check, the page still open at an operator's
/// ceiling for the daemon's owner, followed by the door's own steps
/// (`attention_door.answer`), which read the caller's authority from the registry
/// again and deliver one prompt to the asking strand before settling the record.
///
/// `send` is `message_to_strand` over the page's attachment. It blocks for as
/// long as the gateway takes, so a page's component never calls it directly.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.answer_ask_for(standing, open, endpoint, send, session, ask, revision, wire)
/// ```
@internal
pub fn answer_ask_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  send: fn(String, String, String, operator.Delivery) -> thread_send.Answer,
  session: String,
  ask: String,
  revision: Int,
  wire: wire.JsonValue,
) -> Result(attention_door.Answered, attention_door.AnswerFault) {
  case authorized_owner(standing, open) {
    Error(_) ->
      Error(
        attention_door.Declined(attention_door.Refusal(
          "forbidden",
          "this page cannot answer",
        )),
      )
    Ok(_) ->
      attention_door.answer(
        reach_of(standing, endpoint),
        fn(strand, text) { send(session, strand, text, operator.Prompt) },
        session,
        ask,
        revision,
        wire,
      )
  }
}

/// Closes a find from a home page, or says why not (protocol-change/120), under
/// the standing check of `answer_for`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.close_find_for(standing, open, endpoint, session, find, revision, records.Filed)
/// ```
@internal
pub fn close_find_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  session: String,
  find: String,
  revision: Int,
  outcome: attention.Closure,
) -> Result(Int, attention_door.Refusal) {
  case authorized_owner(standing, open) {
    Error(_) ->
      Error(attention_door.Refusal("forbidden", "this page cannot close a find"))
    Ok(_) ->
      attention_door.close_find(
        reach_of(standing, endpoint),
        session,
        find,
        revision,
        outcome,
      )
  }
}

/// Dismisses a stuck strand's failure from a home page, or says why not
/// (protocol-change/131), under the standing check of `close_find_for`: only the
/// owner's operating page is admitted, and the door reads the caller's authority
/// again.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.dismiss_stuck_for(standing, open, endpoint, session, "sub:main/a", "0194f7b2-...")
/// ```
@internal
pub fn dismiss_stuck_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  endpoint: fn(instance) -> Option(peer_mail.Endpoint),
  session: String,
  strand: String,
  operation: String,
) -> Result(Nil, attention_door.Refusal) {
  case authorized_owner(standing, open) {
    Error(_) ->
      Error(attention_door.Refusal(
        "forbidden",
        "this page cannot dismiss a failure",
      ))
    Ok(_) ->
      attention_door.dismiss_stuck(
        reach_of(standing, endpoint),
        session,
        strand,
        operation,
      )
  }
}

/// The door's reach for a page: the registry and credential are the page's
/// standing and nothing else, so a pair that disagrees cannot be built. Only
/// the resident's peer endpoint comes from outside, since the standing does
/// not hold one.
fn reach_of(
  standing: Standing(instance),
  endpoint: fn(instance) -> Option(peer_mail.Endpoint),
) -> attention_door.Reach(instance) {
  attention_door.Reach(
    registry: standing.registry,
    digest: standing.digest,
    endpoint:,
  )
}

/// The attention capability a home page minted for `principal` with `ceiling`
/// is handed (protocol-change/120): the reads for every page, since the daemon
/// answers only for the sessions the credential holds, and the acts for the
/// daemon's owner on a page minted to operate alone. A member's home and an
/// observer's draw the threads and the record and no form, no staging, no
/// outbox and no Send, and the daemon checks the owner again whenever an act
/// runs.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_attention_capability(member, access.Operator, reads, act).act == None
/// ```
@internal
pub fn home_attention_capability(
  principal: access.Principal,
  ceiling: access.Role,
  reads: home.Attention,
  act: home.Act,
) -> home.Attention {
  home.Attention(
    ..reads,
    review: case ceiling {
      access.Operator -> reads.review
      access.Observer -> None
    },
    act: case principal.kind, ceiling {
      access.OwnerPrincipal, access.Operator -> Some(act)
      access.OwnerPrincipal, access.Observer
      | access.MemberPrincipal, access.Operator
      | access.MemberPrincipal, access.Observer
      -> None
    },
  )
}

/// One session's worktree as a review, for a home page whose ceiling is an
/// operator's (protocol-change/123): the page is still open, its ceiling is not
/// an observer's, and the credential still authenticates as the principal the
/// page was admitted for. Those three are the standing check the owner's acts
/// make, without the owner-only step, since a member holding the session as an
/// Operator may read its tree. The door then reads the credential's authority
/// over the session from the registry and refuses an observer. A refusal is the
/// door's fixed words, and a page that failed the standing check learns only
/// that it may not read.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.review_for(standing, open, review, "0198...")
/// ```
@internal
pub fn review_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  review: fn(String) -> Result(review_feed.Review, attention_door.Refusal),
  session: String,
) -> Result(review_feed.Review, String) {
  let standing_words = "This page may not read a worktree."

  use _ <- result.try(open() |> result.replace_error(standing_words))
  use _ <- result.try(
    operating_ceiling(standing.ceiling)
    |> result.replace_error(standing_words),
  )
  use principal <- result.try(
    manager.authenticate(standing.registry, standing.digest)
    |> result.replace_error(standing_words),
  )

  // The credential must authenticate as the principal the page was admitted for.
  use _ <- result.try(case principal.id == standing.principal {
    True -> Ok(Nil)
    False -> Error(standing_words)
  })

  review(session) |> result.map_error(fn(refusal) { refusal.words })
}

/// Sends one message from a home page to a named strand of a session its
/// principal holds, or says why not. It is `thread_send_for` with the strand
/// chosen by the page's thread rather than fixed to `main`: the standing check
/// is the same, the text is bounded as a message's is, and a strand the session
/// does not have is the gateway's own `UnknownStrand`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.strand_send_for(standing, open, send, session, "sub:main/audit", "retry", operator.Prompt)
/// ```
@internal
pub fn strand_send_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  send: fn(String, String, String, operator.Delivery) -> thread_send.Answer,
  session: String,
  strand: String,
  text: String,
  delivery: operator.Delivery,
) -> thread_send.Answer {
  case authorized_owner(standing, open), thread_send.sendable(text) {
    Error(_), _ -> thread_send.Refused(thread_send.NotHeld)
    Ok(_), False ->
      thread_send.Refused(thread_send.NotAccepted(
        "the message is empty or too long",
      ))
    Ok(_), True -> send(session, strand, text, delivery)
  }
}

/// A record read for the pane: the ask or find and the revision it was read
/// at, or the door's fixed words for why there is none.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.record_for(reach, "0198...", "ask-3f9c01a2b4")
/// ```
@internal
pub fn record_for(
  reach: attention_door.Reach(instance),
  session: String,
  id: String,
) -> Result(item_pane.Record, String) {
  case attention_door.read_stored(reach, session, id) {
    Ok(store.StoredAsk(ask:, revision:)) ->
      Ok(item_pane.AskRecord(ask:, revision:))
    Ok(store.StoredFind(find:, revision:)) ->
      Ok(item_pane.FindRecord(find:, revision:))
    Error(refusal) -> Error(refusal.words)
  }
}

/// A session's pending approvals as the page reads them: the door's evidence
/// decoded, or fixed words for why there is none. It reads and never decides.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.approvals_for(reach, "0198...")
/// ```
@internal
pub fn approvals_for(
  reach: attention_door.Reach(instance),
  session: String,
) -> Result(approval_evidence.Evidence, String) {
  case attention_door.read_approvals(reach, session) {
    Ok(reply) ->
      approval_evidence.decode(reply)
      |> result.replace_error("The approvals could not be read.")
    Error(refusal) -> Error(refusal.words)
  }
}

/// What the door's answer says to the page, in fixed words. A prompt that was
/// delivered and not settled says so, since the ask may still be open and the
/// person must not answer it twice without looking.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.answer_outcome(Error(attention_door.Declined(refusal)))
/// ```
@internal
pub fn answer_outcome(
  result: Result(attention_door.Answered, attention_door.AnswerFault),
) -> home.ActOutcome {
  case result {
    Ok(attention_door.Answered(delivery:, ..)) ->
      home.Succeeded(
        "Answered. "
        <> thread_send.answer_words(
          thread_send.Delivered(delivery),
          operator.Prompt,
          "the strand",
        ),
      )
    Error(attention_door.Declined(refusal)) ->
      home.Failed("Not sent: " <> refusal.words)
    Error(attention_door.NotSent(refusal)) ->
      home.Failed(
        thread_send.answer_words(
          thread_send.Refused(refusal),
          operator.Prompt,
          "the strand",
        )
        <> ". The ask is still open.",
      )
    Error(attention_door.Unsettled(refusal)) ->
      home.Failed(
        "Delivered, but " <> refusal.words <> ". The ask may still be open.",
      )
  }
}

/// What the door's close says to the page, in fixed words.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.close_outcome(Ok(42))
/// ```
@internal
pub fn close_outcome(
  result: Result(Int, attention_door.Refusal),
) -> home.ActOutcome {
  case result {
    Ok(_) -> home.Succeeded("Closed.")
    Error(refusal) -> home.Failed("Not closed: " <> refusal.words)
  }
}

/// What the door's dismissal says to the page, in fixed words.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.dismiss_outcome(Ok(Nil)) == home.Succeeded("Dismissed.")
/// ```
@internal
pub fn dismiss_outcome(
  result: Result(Nil, attention_door.Refusal),
) -> home.ActOutcome {
  case result {
    Ok(Nil) -> home.Succeeded("Dismissed.")
    Error(refusal) -> home.Failed("Not dismissed: " <> refusal.words)
  }
}

/// The row a session's own page reads for its rail: the feed row of the one
/// session, or fixed words when the daemon had none for it.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.own_row(attachment.attention, "0198...")
/// ```
@internal
pub fn own_row(
  read: fn(List(String)) -> List(#(String, page_attention.Row)),
  session: String,
) -> Result(page_attention.Row, String) {
  case read([session]) {
    [#(_, row), ..] -> Ok(row)
    [] -> Error("The session did not answer.")
  }
}

/// The capability to answer an ask from the live rail that a session page of
/// `role` is handed: `answer` for an operator's page (a member operator or the
/// owner) and none for an observer's, which then draws no form and whose socket
/// admits no submit. The daemon reads authority again at each answer
/// (`attention_door.answer`), whatever this page was handed.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.rail_answer_capability(Observing, answer) == None
/// ```
@internal
pub fn rail_answer_capability(role: Role, answer: answer) -> Option(answer) {
  case role {
    Operating | Owning -> Some(answer)
    Observing -> None
  }
}

/// The capability to close a find or retry a stuck strand from the live rail
/// that a session page of `role` is handed (protocol-change/051, the addendum on
/// the live rail's actions): `act` for an operator's page (a member operator or
/// the owner) and none for an observer's, which then draws no button and whose
/// socket admits no event at a button's path. It is `rail_answer_capability`'s
/// rule applied to the second capability, so the two cannot differ. The daemon
/// reads authority again whenever either runs (`attention_door.close_find`, the
/// gateway's own check of a prompt), whatever this page was handed.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.rail_act_capability(Observing, act) == None
/// ```
@internal
pub fn rail_act_capability(role: Role, act: act) -> Option(act) {
  case role {
    Operating | Owning -> Some(act)
    Observing -> None
  }
}

/// Closes a find from a session's own page, or says why not. The page must
/// still be open, and the door reads the caller's authority from the registry,
/// so only the owner and an Operator member close one. The find must be the
/// session's own: the page names no session, so a find of another session
/// cannot be reached from it.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_close_for(reach, open, session, find, 52, records.Filed)
/// ```
@internal
pub fn page_close_for(
  reach: attention_door.Reach(instance),
  open: fn() -> Result(Int, Nil),
  session: String,
  find: String,
  revision: Int,
  closure: attention.Closure,
) -> Result(Int, attention_door.Refusal) {
  case open() {
    Error(_) ->
      Error(attention_door.Refusal("forbidden", "this page cannot close a find"))
    Ok(_) -> attention_door.close_find(reach, session, find, revision, closure)
  }
}

/// Dismisses a stuck strand's failure from a session's own page, or says why
/// not (protocol-change/131). The page must still be open, and the door reads the
/// caller's authority from the registry, so only the owner and an Operator
/// member dismiss one. The strand is the session's own: the page names no
/// session, so a strand of another session cannot be reached from it.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_dismiss_for(reach, open, session, "sub:main/a", "0194f7b2-...")
/// ```
@internal
pub fn page_dismiss_for(
  reach: attention_door.Reach(instance),
  open: fn() -> Result(Int, Nil),
  session: String,
  strand: String,
  operation: String,
) -> Result(Nil, attention_door.Refusal) {
  case open() {
    Error(_) ->
      Error(attention_door.Refusal(
        "forbidden",
        "this page cannot dismiss a failure",
      ))
    Ok(_) -> attention_door.dismiss_stuck(reach, session, strand, operation)
  }
}

/// Asks a stuck strand of a session's own page to retry, by sending it the
/// fixed retry prompt, or says why not. The page must still be open, and `send`
/// delivers over the page's own gateway attachment, which refuses a prompt from
/// a binding that may not give one. The words are the home's own for the same
/// act, so the two pages word a retry alike.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_retry_for(open, send, "main")
/// ```
@internal
pub fn page_retry_for(
  open: fn() -> Result(Int, Nil),
  send: fn(String, String) -> thread_send.Answer,
  strand: String,
) -> home.ActOutcome {
  // An ended page sends nothing; an open one sends and words the gateway's answer.
  case open() {
    Error(_) -> home.Failed("Not sent: this page cannot act")
    Ok(_) -> {
      let answer = send(strand, thread_send.retry_prompt)
      let words =
        thread_send.answer_words(answer, operator.Prompt, "the strand")

      // A delivery is a success and every refusal a failure, in the same words.
      case answer {
        thread_send.Delivered(_) -> home.Succeeded(words)
        thread_send.Refused(_) -> home.Failed(words)
      }
    }
  }
}

/// Answers an ask from a session's own page, or says why not
/// (protocol-change/120). The page must still be open, and the door reads the
/// caller's authority from the registry, so only the owner and an Operator
/// member are answered. `send` delivers the one prompt to the asking strand
/// over the page's own gateway attachment, and it blocks for as long as the
/// gateway takes, so a page's component never calls it directly.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_answer_for(reach, open, send, session, ask, revision, form)
/// ```
@internal
pub fn page_answer_for(
  reach: attention_door.Reach(instance),
  open: fn() -> Result(Int, Nil),
  send: fn(String, String) -> thread_send.Answer,
  session: String,
  ask: String,
  revision: Int,
  form: wire.JsonValue,
) -> Result(attention_door.Answered, attention_door.AnswerFault) {
  case open() {
    Error(_) ->
      Error(
        attention_door.Declined(attention_door.Refusal(
          "forbidden",
          "this page cannot answer",
        )),
      )
    Ok(_) -> attention_door.answer(reach, send, session, ask, revision, form)
  }
}

/// Sends a prompt to a strand of the page's own session over the page's own
/// gateway attachment, under a binding of its own that carries the page's
/// ceiling, as the home's send does. The text is a JSON string inside the frame
/// and is never interpreted.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_strand_send(attach)("main", "Answer to ask-...")
/// ```
@internal
pub fn page_strand_send(
  attach: ui_relay.Attach,
) -> fn(String, String) -> thread_send.Answer {
  fn(strand, text) {
    send_to_strand(
      attach.hub,
      gateway.Binding(
        ..attach.binding,
        connection_id: "web-answer-" <> hex_entropy(8),
        authority: ui_relay.capped(attach.binding.authority, attach.ceiling),
      ),
      fn() {
        use #(who, held) <- result.map(attach.check())
        #(who, ui_relay.capped(held, attach.ceiling))
      },
      strand,
      text,
      operator.Prompt,
    )
  }
}

/// The page's own word for an outcome the home's words already say.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.rail_outcome(home.Failed("no")) == component.AnswerFailed("no")
/// ```
@internal
pub fn rail_outcome(outcome: home.ActOutcome) -> component.AnswerOutcome {
  case outcome {
    home.Succeeded(words:) -> component.AnswerSent(words)
    home.Failed(words:) -> component.AnswerFailed(words)
  }
}

/// Writes the reason of a refusal the page will not be shown to the daemon's
/// log, as `first_message_sent` does for a first message that did not arrive.
/// The page is told fixed words only.
fn log_not_accepted(session: String, answer: thread_send.Answer) -> Nil {
  case answer {
    thread_send.Refused(thread_send.NotAccepted(reason:)) ->
      log.warn(
        log.erlang(threshold: level.Info),
        "daemon.thread_send_not_accepted",
        [field.ident("session", session), field.text("reason", reason)],
      )
    thread_send.Delivered(_)
    | thread_send.Refused(thread_send.NotHeld)
    | thread_send.Refused(thread_send.NotResident)
    | thread_send.Refused(thread_send.QueueFull)
    | thread_send.Refused(thread_send.UnknownStrand)
    | thread_send.Refused(thread_send.Unanswered) -> Nil
  }
}

/// `thread_send_task` with the deadline as an argument and the send as a thunk,
/// so a test can give a send that never answers and a short deadline.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.thread_send_within(fn() { answer }, 20_000, deliver)
/// ```
@internal
pub fn thread_send_within(
  attempt: fn() -> thread_send.Answer,
  within: Int,
  deliver: fn(thread_send.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        let outcomes =
          weft.new([fn() { Ok(attempt()) }])
          |> weft.deadline(within)
          |> weft.start

        // A deadline kills the send, so the answer is delivered either way:
        // an unanswered send says so, because the gateway may have taken it.
        case outcomes {
          [weft.Completed(value: answer, ..)] -> deliver(answer)
          _ -> deliver(thread_send.Refused(thread_send.Unanswered))
        }

        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The capability to read and edit the owner's recent folders that a home page
/// minted for `principal` with `ceiling` is handed (protocol-change/074): `ask`
/// for the daemon's owner on a page minted to operate, and none for any other,
/// which is the creation capability's own rule, since the list exists only to
/// start a creation from. The daemon checks both facts again when a read or a
/// forget runs (`recent_for`, `forget_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_folders_capability(member, access.Operator, folders) == None
/// ```
@internal
pub fn home_folders_capability(
  principal: access.Principal,
  ceiling: access.Role,
  folders: home.Folders,
) -> Option(home.Folders) {
  // This branch resolves principal kind ceiling before the operation continues.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(folders)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The capability to read the owner's other orchestrators that a home page
/// minted for `principal` with `ceiling` is handed (protocol-change/085): `ask`
/// for the daemon's owner on a page minted to operate, and none for any other,
/// which is the creation capability's own rule. The group it draws is
/// information about the owner's own deployment. The daemon checks both facts
/// again when a read runs (`elsewhere_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_elsewhere_capability(member, access.Operator, reads) == None
/// ```
@internal
pub fn home_elsewhere_capability(
  principal: access.Principal,
  ceiling: access.Role,
  reads: home.Elsewhere,
) -> Option(home.Elsewhere) {
  // This branch resolves principal kind ceiling before the operation continues.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(reads)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The capability to read the owner's projects and answer a ticket's question
/// that a home page minted for `principal` with `ceiling` is handed
/// (protocol-change/106, the addendum on the web view): `ask` for the daemon's
/// owner on a page minted to operate, and none for any other, which is the
/// creation capability's own rule. The daemon checks both facts again when a read
/// or an answer runs (`projects_for`, `ticket_read_for`, `answer_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_projects_capability(member, access.Operator, reads) == None
/// ```
@internal
pub fn home_projects_capability(
  principal: access.Principal,
  ceiling: access.Role,
  reads: home.Projects,
) -> Option(home.Projects) {
  // The owner on a page minted to operate is the only page that may see a
  // project, because a ticket carries text from people who are not the owner.
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator -> Some(reads)
    access.OwnerPrincipal, access.Observer
    | access.MemberPrincipal, access.Operator
    | access.MemberPrincipal, access.Observer
    -> None
  }
}

/// The browser messages a home page takes: Lustre's `EventFired` for a
/// `click`, alone or batched, at a path beneath `home.table_path`,
/// `home.sidebar_path` or `home.signins_path`, where the home's only handlers
/// are, and a `submit` beneath `home.signins_path`, where the "Your name" form is
/// (protocol-change/065, the tenth pull request), and nothing else. Each handler in the first two is one session's row,
/// whose message names the session the server drew and not one the frame chose,
/// so the frame can choose only among the rows that were drawn. Each in the
/// third is one of the page's own sign-in controls (protocol-change/065, PR 8),
/// which the daemon answers only for the principal's own logins and, for a
/// device link, only from a fresh home. Every other frame is dropped before it costs
/// the component a render, a batch with one of them included.
///
/// The paths and the separator are exact, so a path that merely begins with the
/// same digits is not admitted. The daemon refuses a row whose session the
/// principal does not hold or that no process runs (`ticket_for`), whatever
/// frame reached it, and the home's component sends its own messages from this
/// side of the socket, which a browser frame cannot produce.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_accepts("{\"kind\":1,\"name\":\"submit\"}")
/// ```
pub fn home_accepts(frame: String) -> Bool {
  admitted(frame, Browsing, NoInsights)
}

/// The browser messages an owner's home page takes: what `home_accepts` takes,
/// and a `submit` beneath `home.table_path`, where the forms of the owner's home
/// are: a row's rename form (protocol-change/067) and a workspace's form that
/// creates a session (protocol-change/065, the fourth pull request). It is
/// started only for a home whose principal is the daemon's owner on a page
/// minted to operate, so a member's home and an observer-ceiling home drop the
/// submit even if a frame names the path. A submit anywhere else, including the
/// sidebar, is still dropped, and so is a batch with one in it.
///
/// The socket does not say which form a submit belongs to, and cannot: it
/// admits the event by path, as it does a click. Each form's decoder and message
/// are in the component, which draws them at different places in the tree, so a
/// frame that names one form's path reaches that form's handler and only its
/// decoder, and no other.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_owner_accepts("{\"kind\":1,\"name\":\"submit\",\"path\":\"0\\t1\\t0\"}")
/// ```
pub fn home_owner_accepts(frame: String) -> Bool {
  admitted(frame, Submitting, NoInsights)
}

/// The browser messages an owner's home page takes when it may open the admin
/// page: what `home_owner_accepts` takes, and a `click` at `home.admin_path`,
/// where the "Admin" button is (protocol-change/065, the fifth pull request). It
/// is started only for a home whose principal is the daemon's owner, minted to
/// operate and opened by a fresh `loom ui` exchange (`home_admin_capability`), so
/// every other home, an owner's resumed one included, drops the click even if a
/// frame names the path. The path is exact: the bar holds no other handler, and a
/// path that merely begins with the same digits is not admitted.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_accepts("{\"kind\":1,\"name\":\"click\",\"path\":\"0\\t0\\t5\"}")
/// ```
pub fn home_admin_accepts(frame: String) -> Bool {
  admitted(frame, Administering, NoInsights)
}

/// The browser messages a home page takes when it holds the Insights capability
/// (protocol-change/051, the addendum on the Insights pane): what `home_accepts`
/// takes, and a `click`, a `keydown` and a `change` beneath `home.insights_path`.
/// It is chosen only for a home whose `Start.insights` is `Some`, so every other
/// home drops all three at that path whatever a frame names.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_accepts_with_insights("{\"kind\":1,\"name\":\"submit\"}")
/// ```
pub fn home_accepts_with_insights(frame: String) -> Bool {
  admitted(frame, Browsing, WithInsights)
}

/// What `home_owner_accepts` takes, and the Insights page's events as
/// `home_accepts_with_insights` does.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_owner_accepts_with_insights("{\"kind\":1,\"name\":\"keydown\"}")
/// ```
pub fn home_owner_accepts_with_insights(frame: String) -> Bool {
  admitted(frame, Submitting, WithInsights)
}

/// What `home_admin_accepts` takes, and the Insights page's events as
/// `home_accepts_with_insights` does.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.home_admin_accepts_with_insights("{\"kind\":1,\"name\":\"change\"}")
/// ```
pub fn home_admin_accepts_with_insights(frame: String) -> Bool {
  admitted(frame, Administering, WithInsights)
}

// What a home socket admits besides a click on a row: nothing, the owner's
// submit of one of its forms, or that and the click on the "Admin" button.
type HomeRights {
  Browsing
  Submitting
  Administering
}

// Whether the home holds the Insights capability. It is a second axis beside
// `HomeRights` because a member's and an observer's home draw the page too.
type InsightsRights {
  NoInsights
  WithInsights
}

// Whether the socket lets one event through.
type Admission {
  Admitted
  Refused
}

// What one frame costs in the Insights page's events. A frame is admitted only
// when every event in it is, and a batch may carry at most one `keydown` and one
// `change`, because a person's key press and menu choice each make one event and
// a longer run is not a person.
type Verdict {
  Verdict(admission: Admission, keys: Int, menus: Int)
}

// The most keydown and change events one frame may carry.
const insights_events_per_frame = 1

// The longest a key's name or a tag's name may be, in bytes. The longest key name
// the browser sends is under twenty, and no tag name is longer than this.
const insights_name_bytes = 32

// The longest a menu value may be: `session/` and a checked session id, which
// has at most 128 characters.
const insights_value_bytes = 136

/// Reads a frame as a home admits it. A frame that is not JSON of a known kind is
/// dropped, and so is one whose events are not all admitted or that carries more
/// of the Insights page's key presses or menu choices than a person makes.
fn admitted(
  frame: String,
  rights: HomeRights,
  insights: InsightsRights,
) -> Bool {
  // This branch resolves the frame's parse before the operation continues.
  case json.parse(frame, home_event(rights, insights)) {
    Ok(Verdict(admission: Admitted, keys:, menus:)) ->
      keys <= insights_events_per_frame && menus <= insights_events_per_frame
    Ok(Verdict(admission: Refused, keys: _, menus: _)) | Error(_) -> False
  }
}

/// One event of a kind that costs nothing in the Insights page's budget.
fn plain(admission: Admission) -> decode.Decoder(Verdict) {
  decode.success(Verdict(admission:, keys: 0, menus: 0))
}

/// Decodes home page user interaction events based on granted rights.
fn home_event(
  rights: HomeRights,
  insights: InsightsRights,
) -> decode.Decoder(Verdict) {
  use kind <- decode.field("kind", decode.int)

  // This branch resolves kind before the operation continues.
  case kind {
    1 -> {
      use name <- decode.field("name", decode.string)
      use path <- decode.field("path", decode.string)

      // The Insights page's own events are read apart from the rest, because
      // they carry data the socket reads and must carry nothing else.
      case insights_path(path, insights), name {
        True, "keydown" -> key_event()
        True, "change" -> menu_event()
        True, "click" -> plain(Admitted)
        True, _ | False, _ ->
          case home_event_allowed(rights, name, path) {
            True -> plain(Admitted)
            False -> plain(Refused)
          }
      }
    }
    3 -> {
      use messages <- decode.field(
        "messages",
        decode.list(decode.recursive(fn() { home_event(rights, insights) })),
      )

      // A batch is admitted when it holds an event and every event is.
      decode.success(Verdict(
        admission: case
          messages != []
          && list.all(messages, fn(each) { each.admission == Admitted })
        {
          True -> Admitted
          False -> Refused
        },
        keys: list.fold(messages, 0, fn(sum, each) { sum + each.keys }),
        menus: list.fold(messages, 0, fn(sum, each) { sum + each.menus }),
      ))
    }
    _ -> plain(Refused)
  }
}

/// Whether a frame's path is beneath the Insights page's region, for a home that
/// holds the capability. The region's own path is not beneath it, and neither is
/// a sibling that shares its digits, so the prefix includes the separator.
fn insights_path(path: String, insights: InsightsRights) -> Bool {
  // This branch resolves whether the home holds the capability.
  case insights {
    WithInsights -> string.starts_with(path, home.insights_prefix)
    NoInsights -> False
  }
}

/// The event names and paths a home admits outside the Insights page, as the
/// home's rights allow them.
fn home_event_allowed(rights: HomeRights, name: String, path: String) -> Bool {
  // This branch resolves the event's name and the home's rights.
  case name, rights {
    "click", Administering -> home_row_path(path) || path == home.admin_path
    "click", Submitting -> home_row_path(path)
    "click", Browsing -> home_row_path(path)
    "submit", Submitting | "submit", Administering ->
      string.starts_with(path, home.table_path <> "\t") || named_path(path)
    "submit", Browsing -> named_path(path)

    // The composer's code picker narrows its rows as the owner types
    // (`view/new_session`). The text only filters rows the page drew, and the
    // handler exists only on the owner's page, so the other homes admit none.
    "input", Submitting | "input", Administering ->
      string.starts_with(path, home.table_path <> "\t")
    "input", Browsing -> False

    // An option radio of the inbox's ask form stages its option on its own
    // press (protocol-change/051, the addendum on the answer form's
    // `change`). The only handlers for the event are those radios, and
    // each carries a message the server built, so the frame's data is
    // never read. Only the owner's page draws them, and the other homes
    // admit none.
    "change", Submitting | "change", Administering ->
      string.starts_with(path, home.table_path <> "\t")
    "change", Browsing -> False
    _, _ -> False
  }
}

/// A key press at the Insights page: the frame holds exactly `kind`, `path`,
/// `name` and `event`, and `event` holds exactly the seven properties the page
/// asks the browser for (`insights_view.key_fields`), each of its type, with
/// `target` holding exactly `tagName`. A member that is missing, extra or of
/// another type, or a name that is too long, is refused, so what the page's own
/// decoder reads is all a frame can say.
fn key_event() -> decode.Decoder(Verdict) {
  use frame <- decode.then(object())
  use event <- decode.field("event", object())
  use target <- decode.subfield(["event", "target"], object())
  use pressed <- decode.subfield(["event", "key"], decode.string)
  use tag <- decode.subfield(["event", "target", "tagName"], decode.string)
  use _ <- decode.subfield(["event", "shiftKey"], decode.bool)
  use _ <- decode.subfield(["event", "ctrlKey"], decode.bool)
  use _ <- decode.subfield(["event", "altKey"], decode.bool)
  use _ <- decode.subfield(["event", "metaKey"], decode.bool)
  use _ <- decode.subfield(["event", "repeat"], decode.bool)

  // The members are exact and the two names are short.
  let fits =
    exactly(frame, frame_members)
    && exactly(event, key_members)
    && exactly(target, ["tagName"])
    && string.byte_size(pressed) <= insights_name_bytes
    && string.byte_size(tag) <= insights_name_bytes

  decode.success(Verdict(
    admission: case fits {
      True -> Admitted
      False -> Refused
    },
    keys: 1,
    menus: 0,
  ))
}

/// A menu choice at the Insights page: the frame holds exactly the four members,
/// and `event` holds exactly `target`, which holds exactly `value`, a string of
/// at most `insights_value_bytes`. The page decides whether the value names a
/// choice it drew.
fn menu_event() -> decode.Decoder(Verdict) {
  use frame <- decode.then(object())
  use event <- decode.field("event", object())
  use target <- decode.subfield(["event", "target"], object())
  use value <- decode.subfield(["event", "target", "value"], decode.string)

  // The members are exact and the value is short.
  let fits =
    exactly(frame, frame_members)
    && exactly(event, ["target"])
    && exactly(target, ["value"])
    && string.byte_size(value) <= insights_value_bytes

  decode.success(Verdict(
    admission: case fits {
      True -> Admitted
      False -> Refused
    },
    keys: 0,
    menus: 1,
  ))
}

// The members of every event frame the Insights page's keys and menu send.
const frame_members = ["kind", "path", "name", "event"]

// The members of a key press's `event`: `insights_view.key_fields` with
// `target.tagName` as its `target`.
const key_members = [
  "key",
  "shiftKey",
  "ctrlKey",
  "altKey",
  "metaKey",
  "repeat",
  "target",
]

/// An object, read as the names of its members. The values are read apart.
fn object() -> decode.Decoder(List(String)) {
  decode.dict(decode.string, decode.dynamic)
  |> decode.map(dict.keys)
}

/// Whether an object has exactly these member names, in any order.
fn exactly(members: List(String), names: List(String)) -> Bool {
  list.sort(members, string.compare) == list.sort(names, string.compare)
}

// The "Your name" form is beneath the account panel (`home.signins_path`), where
// the page's own controls are, so a page that draws it is admitted a submit there
// and nowhere else outside the owner's table forms.
fn named_path(path: String) -> Bool {
  string.starts_with(path, home.signins_path <> "\t")
}

// A row's button is beneath the table's section or the sidebar's column. The
// region's own path is not a row, so the prefix includes the separator.
fn home_row_path(path: String) -> Bool {
  string.starts_with(path, home.table_path <> "\t")
  || string.starts_with(path, home.sidebar_path <> "\t")
  || string.starts_with(path, home.signins_path <> "\t")
}

/// Takes the permit in the socket's first handler turn, as `admit` does, and
/// then starts the home component with the read of the principal's sessions
/// and the request to open one as they are: closures over the attachment, run
/// in the component's process.
fn admit_home(
  daemon: root.Root(instance),
  attachment: server.HomeAttachment(instance),
  opening: fn(String) -> sessions.Answer,
  resuming: fn(String, fn(sessions.Answer) -> Nil) -> Nil,
  rename: Option(fn(String, String, fn(renames.Answer) -> Nil) -> Nil),
  managing: Option(fn(actions.Action, String, fn(actions.Answer) -> Nil) -> Nil),
  thread_sending: Option(
    fn(String, String, operator.Delivery, fn(thread_send.Answer) -> Nil) -> Nil,
  ),
  attention: home.Attention,
  creating: Option(
    fn(
      creations.Place,
      String,
      creations.Sharing,
      creations.Roles,
      agency_limits.AgencyLimits,
      Option(String),
      String,
      fn(creations.Answer) -> Nil,
    ) -> Nil,
  ),
  profiles: List(String),
  models: List(String),
  executors: List(String),
  pools: List(String),
  placing: fn(fn(placements.Read) -> Nil) -> Nil,
  folders: Option(home.Folders),
  elsewhere: Option(home.Elsewhere),
  projecting: Option(home.Projects),
  signing: Signing,
  administering: Option(fn(fn(sessions.Answer) -> Nil) -> Nil),
  visiting: Option(home.Visit),
  orchestrating: Option(home.Orchestrators),
  insights: Option(insights_pane.Insights),
  open: fn() -> Result(Int, Nil),
  ceiling: access.Role,
  signals: process.Subject(Signal),
  settled: process.Subject(Nil),
) -> mist.Next(Phase, Signal) {
  let transferred = root.transfer(daemon, attachment.permit, within: 1000)
  process.send(settled, Nil)

  // The socket's rule is chosen here from the same values the component is
  // started with, so a home cannot draw a page its socket does not admit.
  let admits = home_admission(rename, creating, administering, insights)

  // This branch resolves the input state before the operation continues.
  let start =
    home.Start(
      name: attachment.principal.display_name,
      ceiling: home_ceiling(ceiling),
      refresh_ms: home.refresh_ms,
      sessions: fn(deliver) {
        read_task(deliver, fn() {
          // The project lookup is a few stats for each entry, so it runs in the
          // same task as the read it decorates and never on the home's runtime.
          case
            home_listing(attachment, open, fn(reason) {
              process.send(signals, Ended(reason))
            })
          {
            home.Listed(entries) -> home.Listed(with_projects(entries))
            home.Unread -> home.Unread
            home.Closed(reason) -> home.Closed(reason)
          }
        })
      },
      open: opening,
      resume: resuming,
      now: bootstrap.system_time_ms,
      activity: home_activity(attachment.activity),
      rename:,
      manage: managing,
      thread_send: thread_sending,
      attention: Some(attention),
      create: creating,
      profiles:,
      models:,
      executors:,
      pools:,
      machine: attachment.machine,
      placements: placing,
      folders:,
      elsewhere:,
      projects: projecting,
      signins: read_task_for(signing.read),
      login: signing.login,
      bookmark: signing.bookmark,
      sign_out: signing.out,
      sign_out_all: signing.all,
      device: signing.device,
      admin: administering,
      who: read_task_for(signing.who),
      rename_self: signing.rename_self,
      passkeys: signing.passkeys,
      visiting:,
      orchestrators: orchestrating,
      insights:,
    )

  // This branch resolves transferred before the operation continues.
  let started = case transferred {
    Error(reason) -> {
      upgrade_log.closed_early(upgrade_log.Page, "transfer", reason)
      Error(Nil)
    }
    Ok(Nil) ->
      launch(home.app(), start, admits)
      |> result.map_error(fn(_) {
        upgrade_log.closed_early(
          upgrade_log.Page,
          "start_page",
          "the component did not start",
        )
      })
  }

  // This branch resolves started before the operation continues.
  case started {
    // The permit transfer was slow or the component's start ran over its
    // budget: the close is one the client runtime retries.
    Error(Nil) -> closing(ending.close(ending.DaemonNotReady))
    Ok(#(_, page)) -> serving(page, signals)
  }
}

// The ceiling a home page was minted with, as the home words it.
/// Home ceiling keeps this client decision explicit for its callers.
fn home_ceiling(ceiling: access.Role) -> home.Ceiling {
  // This branch resolves ceiling before the operation continues.
  case ceiling {
    access.Operator -> home.OperatorCeiling
    access.Observer -> home.ObserverCeiling
  }
}

// Why a read of the home's sessions gave no list.
type Failure {
  // The page can no longer be served, for this reason.
  Gone(reason: ending.Ending)

  // The registry did not answer. The page keeps the list it has.
  Unreadable
}

/// The home's list of sessions, read as the page's principal with the digest
/// of the credential the page was admitted under. A member is listed only the
/// sessions they hold a membership in, an owner every active session, and the
/// catalogue's own fields are all an entry carries (`listed_entry`).
///
/// The read is the home's frame check as well. A page whose UI session has
/// ended, or whose credential no longer authenticates, is not listed anything:
/// the answer is `Closed`, and `ended` tells the socket, which closes after
/// the component has drawn why. A registry that does not answer is `Unread`,
/// which keeps the page's last list and ends nothing, since a slow registry
/// is no reason to sign a person out.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.home_listing(attachment, open, ended) == home.Listed([])
/// ```
@internal
pub fn home_listing(
  attachment: server.HomeAttachment(instance),
  open: fn() -> Result(Int, Nil),
  ended: fn(ending.Ending) -> Nil,
) -> home.Listing {
  // This branch resolves home_read attachment open before the operation continues.
  case home_read(attachment, open) {
    Ok(entries) -> home.Listed(entries)
    Error(Unreadable) -> home.Unread
    Error(Gone(reason)) -> {
      ended(reason)
      home.Closed(reason)
    }
  }
}

/// The two steps of a home's read, each made afresh: the page is live, and the
/// catalogue's authorized page is read with the credential, which authenticates
/// it first.
fn home_read(
  attachment: server.HomeAttachment(instance),
  open: fn() -> Result(Int, Nil),
) -> Result(List(sessions.Entry), Failure) {
  use _ <- result.try(open() |> result.replace_error(Gone(ending.PageEnded)))
  use #(_, views) <- result.map(
    manager.authorized_page(attachment.registry, attachment.digest, after: "")
    |> result.map_error(authentication_failure),
  )
  let entries = home_entries(attachment.registry, views)

  // A failed read of the roles leaves the rows without one, which is the owner's
  // case too: a row that says less than it could is the safe way to be wrong.
  case manager.authorized_roles(attachment.registry, attachment.digest) {
    Ok(roles) -> with_roles(entries, roles)
    Error(_) -> entries
  }
}

/// The catalogue holding no such credential is a revoked one. Every other
/// refusal is the registry failing to answer, which is not the person's doing.
fn authentication_failure(error: manager.Error) -> Failure {
  // This branch resolves error before the operation continues.
  case error {
    manager.Catalogue(catalogue.Missing) -> Gone(ending.AccessRevoked)
    manager.Catalogue(_)
    | manager.NotInitialized
    | manager.SessionArchived
    | manager.Capacity
    | manager.Unavailable
    | manager.StaleOperation
    | manager.StartFailed(_)
    | manager.Preparation(_)
    | manager.SessionMoving(..)
    | manager.SessionMoved(..)
    | manager.SessionDeleting -> Unreadable
  }
}

/// What the admitted page is: an observer's, an operator's, or an operator's
/// whose principal is the daemon's owner.
pub type Role {
  /// Read-only. The page's authority, capped by its ceiling, is observer.
  Observing

  /// The page may send prompts and answer approvals, for a member.
  Operating

  /// An operator's page whose principal is the owner: the page that draws the
  /// invitation control and holds the capability behind it. A page's
  /// authority never becomes `Owner`, so this is a fact about the principal
  /// and never about what the page's role permits.
  Owning
}

/// The lower-case SHA-256 of a workspace path in hex, which the page carries
/// as its storage identity (`component.Start`). A digest is not the path: the
/// page's attribute and the browser's storage key never hold a path, and the
/// browser cannot recover one from it.
fn digest(workspace: String) -> String {
  workspace
  |> bit_array.from_string
  |> bootstrap.sha256
  |> bit_array.base16_encode
  |> string.lowercase
}

/// The role the admitted authority and the principal give the page. The
/// router has already capped the authority, so `Owner` does not reach here
/// from a page; it is read as a member operator's for totality, which never
/// lets it invite. A page is `Owning` only when it is an operator's and its
/// principal is the daemon's owner, so an owner who asked for an observer's
/// page has no control either.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.role_of(attachment) == ui_socket.Owning
/// ```
@internal
pub fn role_of(attachment: server.Attachment(instance)) -> Role {
  // This branch resolves attachment authority attachment principal kind before the operation continues.
  case attachment.authority, attachment.principal.kind {
    access.Participant(access.Observer), _ -> Observing
    access.Owner, _
    | access.Participant(access.Operator), access.MemberPrincipal
    -> Operating
    access.Participant(access.Operator), access.OwnerPrincipal -> Owning
  }
}

/// Takes the permit in the socket's first handler turn, then starts the
/// component the page's role calls for, with a transport whose `connect`
/// starts the relay and returns at once. `connect` runs in the component's
/// process, so the relay monitors the component and the subjects it answers
/// on belong to the component; the gateway's attach runs in the relay, after
/// the component's start has returned.
fn admit(
  daemon: root.Root(instance),
  attachment: server.Attachment(instance),
  attach: ui_relay.Attach,
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  register: fn(ui_sessions.Images) -> Nil,
  invite: Option(fn(invites.Role) -> invites.Answer),
  rename: Option(fn(String, fn(renames.Answer) -> Nil) -> Nil),
  shareable: Option(fn(fn(grants.Answer) -> Nil) -> Nil),
  worktree: Option(fn(fn(worktrees.Read) -> Nil) -> Nil),
  peer_links: Option(
    fn(peer_links.Request, fn(peer_links.Answer) -> Nil) -> Nil,
  ),
  managing: Option(fn(actions.Action, String, fn(actions.Answer) -> Nil) -> Nil),
  seen: server.PageGrant,
  expected: snapshot.Expected,
  signals: process.Subject(Signal),
  settled: process.Subject(Nil),
) -> mist.Next(Phase, Signal) {
  // Resolve connection roles and transfer the root admission permit.
  let role = role_of(attachment)
  let standing = page_standing(attachment, seen)

  // Transfer admission permit and notify arrival.
  let reach = seen.grant.reach
  let transferred = root.transfer(daemon, attachment.permit, within: 1000)
  process.send(settled, Nil)

  // The component and its read tasks outlive admission. Retain the registry
  // and identities each read uses, rather than the attachment's runtime.
  let registry = attachment.registry
  let credential = attachment.digest
  let principal = attachment.principal.id
  let feed = attachment.attention
  let session_id = attachment.session_id
  let attention_reach = attachment.attention_reach

  // The rail's reads are every page's, and its answer is an operator's page's
  // alone (protocol-change/051, the addendum "the live rail, answered"). The
  // reach is built from the page's own standing, as the home's is.
  let rail_attention =
    component.Attention(
      read: fn(deliver) {
        read_task(deliver, fn() { own_row(feed, session_id) })
      },
      record: fn(id, deliver) {
        read_task(deliver, fn() { record_for(attention_reach, session_id, id) })
      },
      answer: rail_answer_capability(role, fn(ask, revision, form, deliver) {
        read_task(deliver, fn() {
          page_answer_for(
            reach_of(standing, attention_reach.endpoint),
            open,
            page_strand_send(attach),
            session_id,
            ask,
            revision,
            form,
          )
          |> answer_outcome
          |> rail_outcome
        })
      }),
      act: rail_act_capability(
        role,
        component.Act(
          close: fn(find, revision, closure, deliver) {
            read_task(deliver, fn() {
              page_close_for(
                reach_of(standing, attachment.attention_reach.endpoint),
                open,
                attachment.session_id,
                find,
                revision,
                closure,
              )
              |> close_outcome
              |> rail_outcome
            })
          },
          retry: fn(strand, deliver) {
            read_task(deliver, fn() {
              page_retry_for(open, page_strand_send(attach), strand)
              |> rail_outcome
            })
          },
          dismiss_stuck: fn(strand, operation, deliver) {
            read_task(deliver, fn() {
              page_dismiss_for(
                reach_of(standing, attachment.attention_reach.endpoint),
                open,
                attachment.session_id,
                strand,
                operation,
              )
              |> dismiss_outcome
              |> rail_outcome
            })
          },
        ),
      ),
    )
  let transport =
    component.Transport(
      insights: session_insights(attachment, standing, role, open),
      connect: fn(inbox, opened) {
        ui_relay.start(attach, inbox, process.self(), opened, fn(reason) {
          process.send(signals, Ended(reason))
        })
      },
      transmit: ui_relay.transmit,
      shut: ui_relay.shut,
      now: bootstrap.monotonic_time_ms,
      sessions: fn(deliver) {
        listed_task(role, fn() { listed(registry, credential) }, deliver)
      },
      activity: session_activity_for(role, attachment.activity),
      open: fn(target) {
        opened_for(role, fn() { ticket_for(standing, tickets, open, target) })
      },
      resume: fn(target, deliver) {
        resumed_for(role, deliver, fn() {
          resume_task(standing, tickets, open, target, deliver)
        })
      },
      invite:,
      home: home_capability(reach, fn() {
        home_ticket_for(standing, tickets, open)
      }),
      rename:,
      shareable:,
      worktree:,
      manage: managing,
      peers: peer_links,
      attention: Some(rail_attention),
      logins: logins_capability(role, fn(logins, deliver) {
        read_task(deliver, fn() {
          ended_logins(
            principal,
            open,
            fn(target) {
              manager.signins(
                registry,
                credential,
                target,
                after: "",
                now_ms: bootstrap.system_time_ms(),
              )
              |> result.map(fn(answer) { answer.1 })
              |> result.replace_error(Nil)
            },
            logins,
          )
        })
      }),
    )

  // The start takes its standing as an argument because reading it can wait on
  // the registry for seconds, which only a page whose permit transferred should
  // pay.
  let session_id = attachment.session_id
  let registration = attachment.registration
  let models_fn = attachment.models
  let profiles_fn = attachment.profiles
  let start = fn(standing) {
    // Build initial component configuration payload.
    component.Start(
      session_id:,
      // The route read the registration when it resolved the session,
      // so the heading's name and workspace cost no second lookup.
      label: Some(component.Label(
        name: registration.name,
        workspace: registration.workspace,
        // Where the session runs is the owner's configuration, so only the
        // owner's page says it. A member or an observer is told the workspace
        // and nothing about the machines behind it.
        executor: case role {
          Owning -> registration.executor
          Observing | Operating -> ""
        },
        // This branch resolves role before the operation continues.
        pool: case role {
          Owning -> registration.pool
          Observing | Operating -> ""
        },
        // A session in its own worktree says which branch it works on, to
        // every role: the branch is named for the session, so it tells a
        // reader nothing of the machine.
        branch: case manager.worktree_base(attachment.registry, session_id) {
          Ok(Some(_)) -> "loom/" <> session_id
          Ok(None) | Error(_) -> ""
        },
      )),
      // The digest, not the path, is what the page's storage is keyed by.
      workspace_digest: digest(registration.workspace),
      expected:,
      standing:,
      // This branch resolves role before the operation continues.
      completion_models: case role {
        Observing -> []
        Operating | Owning -> models_fn()
      },
      // This branch resolves role before the operation continues.
      completion_profiles: case role {
        Observing -> []
        Operating | Owning -> profiles_fn()
      },
      transport:,
    )
  }

  // Start the appropriate page component under the established role.
  let started = case transferred {
    Error(reason) -> {
      upgrade_log.closed_early(upgrade_log.Page, "transfer", reason)
      Error(Nil)
    }
    Ok(Nil) ->
      start_page(role, start(standing_of(role, seen.grant.origin, attachment)))
      |> result.map_error(fn(_) {
        upgrade_log.closed_early(
          upgrade_log.Page,
          "start_page",
          "the component did not start",
        )
      })
  }

  // This branch resolves started before the operation continues.
  case started {
    // Neither failure is the person's to resolve: the daemon's permit
    // transfer was slow, or the component's start ran over its budget. The
    // close is one the client runtime retries, so a tab that hit one is not
    // left empty for good behind a final close (1000).
    Error(Nil) -> closing(ending.close(ending.DaemonNotReady))

    // The page's images are readable from the moment its component is, and a
    // reload's new socket replaces the reader the old one left.
    Ok(page) -> {
      register(page.images)
      serving(page, signals)
    }
  }
}

/// What the page is told about its principal and session beyond the capture:
/// whether the principal is the daemon's owner, and, for a page that may invite,
/// whether the session was created to be shared. The scope is the catalogue's
/// domain record, read through the owner-only members read the admin page makes
/// (`chosen_members`), so a page for a private session can say so before the
/// owner presses a button and no new frame exists. A page that cannot invite
/// reads nothing, and a read that fails leaves the scope unknown, which draws
/// the buttons as before: the daemon refuses an invitation to a private session
/// whether or not the page knew.
fn standing_of(
  role: Role,
  origin: ui_sessions.Origin,
  attachment: server.Attachment(instance),
) -> component.Standing {
  // This branch resolves attachment principal kind before the operation continues.
  let reader = case attachment.principal.kind {
    access.OwnerPrincipal -> component.DaemonOwner
    access.MemberPrincipal -> component.Participant
  }

  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  let sharing = case role {
    Owning ->
      case
        manager.session_member_page(
          attachment.registry,
          attachment.digest,
          attachment.session_id,
          after: "",
        )
      {
        Ok(members) ->
          // This branch resolves members scope before the operation continues.
          Some(case members.scope {
            domain.SessionOnly -> creations.Shareable
            domain.WorkspacePrivate -> creations.Private
          })

        Error(_) -> None
      }

    Observing | Operating -> None
  }

  // An owner's page that a bookmark opened is the one page that would have the
  // invitation control but for how it was opened, which is what it says.
  let opening = case role, mints_access(origin) {
    Owning, Error(Nil) -> component.FromBookmark
    Owning, Ok(Nil) | Observing, _ | Operating, _ -> component.FromLink
  }

  component.Standing(
    reader:,
    sharing:,
    opening:,
    machine: attachment.machine,
    route: component.Local,
  )
}

/// Whether a page's origin may mint access: an invitation, or a session made
/// shareable. Only a page a `loom ui` exchange, a claim or a device link opened
/// may. A page a bookmark opened, or one a bookmark's home opened, may not, as
/// it cannot start the admin page or make a device link
/// (protocol-change/065, the eighth pull request).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.mints_access(ui_sessions.Resumed) == Error(Nil)
/// ```
@internal
pub fn mints_access(origin: ui_sessions.Origin) -> Result(Nil, Nil) {
  // This branch resolves origin before the operation continues.
  case origin {
    ui_sessions.Fresh -> Ok(Nil)
    ui_sessions.Resumed -> Error(Nil)
  }
}

/// A started page as the socket serves it: its browser frames go to the
/// component, and what the component sends, like a signal of the socket's own,
/// arrives in this process's mailbox.
fn serving(page: Page, signals: process.Subject(Signal)) {
  mist.continue(Serving(page.forward, page.shutdown, signals))
  |> mist.with_selector(
    process.new_selector()
    |> process.select(signals)
    |> process.merge_selector(process.map_selector(page.frames, Client)),
  )
}

// Ends the page's socket with the close code the ending calls for. Mist
// sends 1000, which Lustre's client runtime treats as final, when a handler
// returns `stop`, and 4000, which it retries after a backoff, when a handler
// returns `stop_abnormal` (the user-message path of mist's websocket
// module). The abnormal stop also exits this process abnormally, which takes
// the linked component down with it; the relay follows on its monitor.
/// Closing keeps this client decision explicit for its callers.
fn closing(close: ending.Close) -> mist.Next(Phase, Signal) {
  // This branch resolves close before the operation continues.
  case close {
    ending.Final -> mist.stop()
    ending.Retry -> mist.stop_abnormal("the page may retry")
  }
}

/// Starts the sidebar's read in a run of its own and returns at once, so the
/// page's runtime is free while the registry answers; `deliver` is called,
/// from that run, with the list, whatever it is. `listed_for` decides the
/// read's place: an observer's page is handed its empty list and `read` is
/// never called, so no task is started for it.
///
/// The read is one registry call (`manager.authorized_page`), bounded by its
/// own five-second timeout, and a registry busy with a turn can hold it for
/// that long. Made in the runtime's own process it held every click and
/// patch of the page behind it for up to five seconds every thirty
/// (protocol-change/051: the runtime never blocks, and daemon work runs as
/// weft tasks). The run is linked to the calling process, the page's runtime,
/// so a page that goes away cancels a read still waiting; the task's last act
/// is `deliver`, so a page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.listed_task(Operating, read, deliver)
/// ```
@internal
pub fn listed_task(
  role: Role,
  read: fn() -> List(sessions.Entry),
  deliver: fn(List(sessions.Entry)) -> Nil,
) -> Nil {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> deliver(listed_for(role, read))
    Operating | Owning -> {
      let _ =
        weft.new([
          fn() {
            deliver(listed_for(role, read))
            Ok(Nil)
          },
        ])
        |> weft.start_witnessed
      Nil
    }
  }
}

/// The sessions the page's principal may see, for the sidebar
/// (protocol-change/051, the addendum on the session sidebar): the same
/// authorized read a terminal's session picker makes. It is made with the
/// digest of the credential the page was admitted under, which the registry
/// authenticates again on every call, so a member is listed only the sessions
/// they hold a membership in, an owner every active session, and a revoked
/// credential none. It carries the catalogue's own fields, and never a
/// database path or a configuration, which the entry has no place for. A
/// failed read is an empty list, which the sidebar draws as nothing. It blocks
/// the calling process on the registry for up to the call's five seconds, and
/// on a few stats for each entry's project, so `listed_task` runs it off the
/// page's runtime.
fn listed(
  registry: manager.Manager(instance),
  credential: access.Digest,
) -> List(sessions.Entry) {
  // This branch resolves manager authorized_page registry credential after before the operation continues.
  case manager.authorized_page(registry, credential, after: "") {
    Ok(#(_, views)) -> held_entries(registry, views) |> with_projects
    Error(_) -> []
  }
}

/// The sidebar's list for a page of `role`: the read's result for an
/// operator's page, and an empty list for an observer's, with the read never
/// made.
///
/// An observer's page is the one a person hands to someone who may only watch
/// one session, and the page's authority is already the smaller of the
/// membership and the link's ceiling. The names, host paths and residency of
/// the principal's other sessions are not part of what watching one session
/// grants, so a stolen observer link must not widen to them
/// (protocol-change/051, the addendum on strand focus and the session
/// sidebar). Only an operator's page lists, and only an operator's page will
/// be offered switching.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.listed_for(Observing, read) == []
/// ```
@internal
pub fn listed_for(
  role: Role,
  read: fn() -> List(sessions.Entry),
) -> List(sessions.Entry) {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> []
    Operating | Owning -> read()
  }
}

/// The sidebar's activity read for a page of `role`: the daemon's read
/// (`server.home_activity`, held by the page's own credential) from a task of
/// its own for an operator's page, and nothing for an observer's, which lists no
/// sessions and so asks about none. The answer is delivered from the task.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.activity_for(Observing, ask, ["0198..."], deliver)
/// ```
@internal
pub fn activity_for(
  role: Role,
  ask: fn(List(String)) -> List(#(String, sessions.Watch)),
  ids: List(String),
  deliver: fn(List(#(String, sessions.Watch))) -> Nil,
) -> Nil {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> Nil
    Operating | Owning -> activity_task(ask, ids, deliver)
  }
}

/// The daemon's answer to an operator's page asking to open another session:
/// `ask`'s result for an operator's page, and a refusal for an observer's,
/// with nothing asked.
///
/// The observer's view draws no sidebar and its message type has no way to
/// ask, and its socket drops every click beneath the sidebar's path, so no
/// request reaches here from one. This is the third independent layer, so that
/// a change to either of the others cannot let a link handed to someone who
/// may only watch mint a ticket (protocol-change/051, the addendum on
/// switching sessions). The refusal is `NotHeld`, the same words as for a
/// session the principal does not hold.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.opened_for(Observing, ask) == sessions.Declined(sessions.NotHeld)
/// ```
@internal
pub fn opened_for(role: Role, ask: fn() -> sessions.Answer) -> sessions.Answer {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> sessions.Declined(sessions.NotHeld)
    Operating | Owning -> ask()
  }
}

/// Starts the resume of a saved session for an operator's page, and answers a
/// refusal for an observer's without starting anything. `start` is the task
/// that does the work and `deliver` is where the refusal goes.
///
/// As `opened_for`, this is the third independent layer for an observer's page:
/// the observer's view draws no sidebar and its message type has no resume, its
/// socket drops every click beneath the sidebar, and the daemon refuses here.
/// The refusal is `NotHeld`, the words for a session the principal does not
/// hold, so a page learns nothing about sessions it may not open.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.resumed_for(Observing, deliver, start)
/// ```
@internal
pub fn resumed_for(
  role: Role,
  deliver: fn(sessions.Answer) -> Nil,
  start: fn() -> Nil,
) -> Nil {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> deliver(sessions.Declined(sessions.NotHeld))
    Operating | Owning -> start()
  }
}

/// What a page that asks for a ticket stands for: the registry that answers
/// its questions, the digest of the credential it was admitted under, its
/// principal, the ceiling it was minted with and the reach it was minted for.
/// The daemon builds it from the attachment the router authenticated and never
/// from anything the page said, and every ticket the page asks for carries its
/// credential, principal, ceiling and reach, so a page can mint nothing that
/// stands for more than it does. A session page and a home page are asked for
/// tickets in the same way, which is why they share it.
pub type Standing(instance) {
  Standing(
    /// The registry the page's questions go to.
    registry: manager.Manager(instance),
    /// The credential the page was admitted under. Every later check
    /// authenticates it again.
    digest: access.Digest,
    /// The authenticated principal's identity.
    principal: String,
    /// The most the page may do, which caps the role every page it opens is
    /// admitted with.
    ceiling: access.Role,
    /// What the page was minted for, carried onto every page it opens.
    reach: ui_sessions.Reach,
    /// How the page was reached, carried onto every ticket it mints so a chain
    /// from a resumed page stays resumed (protocol-change/065, PR 8).
    origin: ui_sessions.Origin,
    /// The browser login the page is the browser of, carried onto every ticket
    /// it mints so the page it opens belongs to the same login, and which a
    /// device link inherits its expiry from.
    login: Option(ui_sessions.Issuer),
  )
}

/// The standing of a session page, from its attachment and the grant it was
/// admitted under.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.page_standing(attachment, seen)
/// ```
@internal
pub fn page_standing(
  attachment: server.Attachment(instance),
  seen: server.PageGrant,
) -> Standing(instance) {
  Standing(
    registry: attachment.registry,
    digest: attachment.digest,
    principal: attachment.principal.id,
    ceiling: seen.grant.ceiling,
    reach: seen.grant.reach,
    origin: seen.grant.origin,
    login: seen.login,
  )
}

/// The standing of a home page, from its attachment and the grant it was
/// admitted under.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.home_standing(attachment, seen)
/// ```
@internal
pub fn home_standing(
  attachment: server.HomeAttachment(instance),
  seen: server.PageGrant,
) -> Standing(instance) {
  Standing(
    registry: attachment.registry,
    digest: attachment.digest,
    principal: attachment.principal.id,
    ceiling: seen.grant.ceiling,
    reach: seen.grant.reach,
    origin: seen.grant.origin,
    login: seen.login,
  )
}

/// The principal's own sign-ins, read with the page's credential, or `Unread`
/// when the page has ended or the registry did not answer. The registry
/// authenticates the credential again and reads only that principal's rows, so a
/// page learns nothing about another principal's logins. A page whose credential
/// was revoked is ended by the sessions read; this read has nothing to add.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.signins_read(standing, open)
/// ```
@internal
pub fn signins_read(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> signins.Listing {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case open() {
    Error(Nil) -> signins.Unread
    Ok(_) ->
      case
        manager.signins(
          standing.registry,
          standing.digest,
          None,
          after: "",
          now_ms: bootstrap.system_time_ms(),
        )
      {
        Ok(#(_, page)) -> signins.Listed(list.map(page.entries, listed_signin))
        Error(_) -> signins.Unread
      }
  }
}

/// A login as the catalogue holds it, as the page draws it.
fn listed_signin(row: access.Signin) -> signins.Signin {
  signins.Signin(
    fingerprint: row.fingerprint,
    issued_at_ms: row.issued_at_ms,
    last_resumed_ms: row.last_resumed_ms,
    expires_at_ms: row.expires_at_ms,
    issued_by: row.issued_by,
  )
}

/// Ends one of the page's principal's own sign-ins, named by `fingerprint`
/// (protocol-change/065, PR 8). The page must still be open and the registry
/// authenticates its credential and the daemon's epoch again in the same turn as
/// the write, and finds the login among this principal's `browser` rows and no
/// other: a fingerprint of another principal's login, or of a bearer, is
/// `NotFound`. Revoking the row ends every page the login opened, however the
/// page was reached, at that page's next frame: the registry's write is followed
/// by `ui_sessions.end_login`, which drops those pages from `tickets`, because a
/// page a `loom ui` exchange opened is bound to the bearer and would not notice
/// the row. It is logged as `daemon.login_revoked`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.sign_out_for(standing, tickets, epoch, open, "9c1e0f2ab3d4e5f6")
/// ```
@internal
pub fn sign_out_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  open: fn() -> Result(Int, Nil),
  fingerprint: String,
) -> signins.Answer {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case open() {
    Error(Nil) -> signins.Declined(signins.Unavailable)
    Ok(_) ->
      case
        manager.revoke_login(
          standing.registry,
          standing.digest,
          epoch,
          None,
          fingerprint,
        )
      {
        Ok(#(principal, digest)) -> {
          ui_login.revoked(principal, digest)
          ui_sessions.end_login(tickets, access.fingerprint(digest))
          signins.Revoked
        }
        Error(error) -> signins.Declined(sign_out_reason(error))
      }
  }
}

/// Ends every sign-in of the page's principal ("sign out everywhere"), under the
/// rules of `sign_out_for`, and logs the count as `daemon.login_revoked`. Every
/// page of the principal that has a login ends with them
/// (`ui_sessions.end_logins`), the page that asked included.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.sign_out_all_for(standing, tickets, epoch, open)
/// ```
@internal
pub fn sign_out_all_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  open: fn() -> Result(Int, Nil),
) -> signins.Answer {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case open() {
    Error(Nil) -> signins.Declined(signins.Unavailable)
    Ok(_) ->
      case
        manager.revoke_logins(standing.registry, standing.digest, epoch, None)
      {
        Ok(#(principal, count)) -> {
          ui_login.revoked_all(principal, count)
          ui_sessions.end_logins(tickets, principal)
          signins.Revoked
        }
        Error(error) -> signins.Declined(sign_out_reason(error))
      }
  }
}

/// A refused sign-out in the page's words. A fingerprint the principal does not
/// hold is the one the person can act on; every other refusal is the daemon's.
fn sign_out_reason(error: manager.AdminError) -> signins.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminMetadata(catalogue.Missing)
    | manager.AdminMetadata(catalogue.Invalid(_)) -> signins.NotFound
    manager.AdminMetadata(_)
    | manager.IsolationRequired
    | manager.AdminForbidden
    | manager.AdminStaleEpoch
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> signins.Unavailable
  }
}

/// The capability to manage passkeys that a home page minted for `principal` at
/// `ceiling` and reached as `origin` is handed (protocol-change/127): the owner's
/// operating home has it, and every other page, a member's, an observer's and a
/// read-only link, has none. `read` and `remove` are the daemon's own questions,
/// each of which authenticates the page's credential again. The address of the
/// registration page, `page.passkey_path(key)`, is offered only to a page a
/// `loom ui` exchange opened, because that is the only page the registration
/// route accepts; a passkey's or a bookmark's own home lists and removes.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_passkeys_capability(member, access.Operator, ui_sessions.Fresh, "k", read, remove) == None
/// ```
@internal
pub fn home_passkeys_capability(
  principal: access.Principal,
  ceiling: access.Role,
  origin: ui_sessions.Origin,
  key: String,
  read: fn(fn(passkeys.Listing) -> Nil) -> Nil,
  remove: fn(String) -> passkeys.Answer,
) -> Option(home.Passkeys) {
  case principal.kind, ceiling {
    access.OwnerPrincipal, access.Operator ->
      Some(
        home.Passkeys(read:, remove:, add: case origin {
          ui_sessions.Fresh -> Some(page.passkey_path(key))
          ui_sessions.Resumed -> None
        }),
      )
    access.OwnerPrincipal, access.Observer | access.MemberPrincipal, _ -> None
  }
}

/// The owner's passkeys, read with the page's credential, or `Unread` when the
/// page has ended or the registry did not answer. The registry authenticates the
/// credential as the owner again and reads only that principal's rows. Each row
/// is drawn by its fingerprint and label; the credential id and the key stay in
/// the catalogue.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.passkeys_read(standing, open)
/// ```
@internal
pub fn passkeys_read(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> passkeys.Listing {
  case open() {
    Error(Nil) -> passkeys.Unread
    Ok(_) ->
      case manager.list_passkeys(standing.registry, standing.digest) {
        Ok(rows) -> passkeys.Listed(list.map(rows, listed_passkey))
        Error(_) -> passkeys.Unread
      }
  }
}

/// A passkey as the catalogue holds it, as the page draws it.
fn listed_passkey(row: access.Passkey) -> passkeys.Passkey {
  passkeys.Passkey(
    fingerprint: access.passkey_fingerprint(row.credential_id),
    label: row.label,
    created_at_ms: row.created_at_ms,
    last_used_ms: row.last_used_ms,
  )
}

/// Removes one of the owner's passkeys, named by `fingerprint`. The page must
/// still be open and at `Operator` ceiling, and the registry authenticates its
/// credential as the owner and checks the daemon's epoch in the same turn as the
/// write, and finds the passkey among this principal's own and no other. It is
/// logged as `daemon.passkey_removed` with the fingerprint.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.remove_passkey_for(standing, epoch, open, "9c1e0f2ab3d4e5f6")
/// ```
@internal
pub fn remove_passkey_for(
  standing: Standing(instance),
  epoch: String,
  open: fn() -> Result(Int, Nil),
  fingerprint: String,
) -> passkeys.Answer {
  case open(), standing.ceiling {
    Error(Nil), _ -> passkeys.Declined(passkeys.Unavailable)
    Ok(_), access.Observer -> passkeys.Declined(passkeys.NotAllowed)
    Ok(_), access.Operator ->
      case
        manager.remove_passkey(
          standing.registry,
          standing.digest,
          epoch,
          fingerprint,
        )
      {
        Ok(Nil) -> {
          log.info(log.erlang(threshold: level.Info), "daemon.passkey_removed", [
            field.ident("principal_id", standing.principal),
            field.ident("passkey", fingerprint),
          ])
          passkeys.Removed
        }
        Error(error) -> passkeys.Declined(remove_reason(error))
      }
  }
}

/// A refused removal in the page's words. A fingerprint the owner does not hold
/// is the one the person can act on, and a caller that is not the owner is told
/// so; every other refusal is the daemon's.
fn remove_reason(error: manager.AdminError) -> passkeys.Reason {
  case error {
    manager.AdminMetadata(catalogue.Missing)
    | manager.AdminMetadata(catalogue.Invalid(_)) -> passkeys.NotFound
    manager.AdminForbidden -> passkeys.NotAllowed
    manager.AdminMetadata(_)
    | manager.IsolationRequired
    | manager.AdminStaleEpoch
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> passkeys.Unavailable
  }
}

/// The capability to make a device link that a home page of `origin` is handed:
/// `ask` for a fresh home, and none for a home the bookmark resumed, which draws
/// no control. The daemon checks the origin again when the request runs
/// (`device_link_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.device_capability(ui_sessions.Resumed, ask) == None
/// ```
@internal
pub fn device_capability(
  origin: ui_sessions.Origin,
  ask: fn() -> signins.Answer,
) -> Option(fn() -> signins.Answer) {
  // This branch resolves origin before the operation continues.
  case origin {
    ui_sessions.Fresh -> Some(ask)
    ui_sessions.Resumed -> None
  }
}

/// A link that signs in another device, or the reason there is none
/// (protocol-change/065, PR 8). The link is a `Home` ticket that is
/// `Remembered`, so its exchange sets a browser login on the device that opens
/// it, and it lives ten minutes (`ui_sessions.device_ms`) instead of sixty
/// seconds.
///
/// Each step is the daemon's own and is made afresh, and none is taken from the
/// page:
///
/// 0. The page must still be open (`open`), and its deadline goes on the ticket,
///    so the page the link opens never outlives the page that made it.
/// 1. The page must be a fresh home: opened by a `loom ui` exchange, a claim or a
///    device link, and not by the bookmark and not by a chain from the bookmark.
///    A stolen bookmark must not be able to make a second credential, so a
///    resumed home is `NotFresh` (the second layer; it is handed no control).
/// 2. The credential the page was admitted under must still authenticate as the
///    principal.
/// 3. The credential must have a place in its grant allowance
///    (`ui_sessions.reserve_invite`), the one allowance an invitation, a
///    promotion and a link share. A place is given back if no ticket was minted.
/// 4. The ticket carries the page's own principal, credential and ceiling, and
///    the login the page belongs to, so the login the link sets inherits that
///    login's expiry and names it as its parent: no family of logins outlives the
///    one it began from. A page with no login (`loom ui --no-remember`) gives the
///    new login thirty days of its own.
///
/// The answer is the whole address, `address` (the daemon's own, as the browser
/// reached it) and the ticket's exchange.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.device_link_for(standing, tickets, open, "http://127.0.0.1:4000")
/// ```
@internal
pub fn device_link_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  address: String,
) -> signins.Answer {
  let checked = {
    use until <- result.try(open() |> result.replace_error(signins.Unavailable))

    // This branch resolves standing origin before the operation continues.
    use Nil <- result.try(case standing.origin {
      ui_sessions.Fresh -> Ok(Nil)
      ui_sessions.Resumed -> Error(signins.NotFresh)
    })

    use principal <- result.try(
      manager.authenticate(standing.registry, standing.digest)
      |> result.replace_error(signins.Unavailable),
    )

    // This branch resolves principal id standing principal before the operation continues.
    use Nil <- result.map(case principal.id == standing.principal {
      True -> Ok(Nil)
      False -> Error(signins.Unavailable)
    })

    until
  }

  // This branch resolves checked before the operation continues.
  case checked {
    Error(reason) -> signins.Declined(reason)
    Ok(until) ->
      // This branch resolves the input state before the operation continues.

      // This branch resolves the input state before the operation continues.
      case ui_sessions.reserve_invite(tickets, standing.digest) {
        Error(_) -> signins.Declined(signins.TooMany)
        Ok(Nil) ->
          case
            ui_sessions.mint_device(
              tickets,
              ui_sessions.Grant(
                scope: ui_sessions.Home,
                credential: standing.digest,
                principal: standing.principal,
                ceiling: standing.ceiling,
                reach: ui_sessions.Workspace,
                origin: ui_sessions.Fresh,
                remember: ui_sessions.Remembered,
              ),
              until,
              standing.login,
            )
          {
            Ok(issued) ->
              signins.Linked(address <> page.home_exchange_path(issued.ticket))
            Error(Nil) -> {
              ui_sessions.release_invite(tickets, standing.digest)
              signins.Declined(signins.Unavailable)
            }
          }
      }
  }
}

/// The capability to go home that a page of `reach` is handed: `ask` for a
/// page that was opened from a home, and none for a page a link for one
/// session opened, which is the whole of who draws the "Home" button.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_capability(ui_sessions.OneSession, ask) == None
/// ```
@internal
pub fn home_capability(
  reach: ui_sessions.Reach,
  ask: fn() -> sessions.Answer,
) -> Option(fn() -> sessions.Answer) {
  // This branch resolves reach before the operation continues.
  case reach {
    ui_sessions.Workspace -> Some(ask)
    ui_sessions.OneSession -> None
  }
}

/// A ticket for the home page of the asking page's principal, or the reason
/// there is none (protocol-change/065, the second pull request).
///
/// Each step is the daemon's own and is made afresh, and none is taken from
/// the page:
///
/// 0. The asking page must still be open, as for `ticket_for`: `open` answers
///    its deadline while the page's UI session is live and unreplaced. The
///    deadline goes on the ticket, so the home it becomes ends no later than
///    this page, and a chain home, session, home never outlives the home it
///    began from.
/// 1. The credential the page was admitted under must still authenticate, and
///    must still be the principal's: a revoked credential gets no way back.
/// 2. The ticket carries the page's own credential, principal, ceiling, origin
///    and login, so a home reached from an observer page is an observer's home
///    and a home reached from a resumed page is a resumed one. Its reach is
///    `Workspace`, and it is never remembered: nothing a page mints sets a
///    browser login.
///
/// Every refusal is `NoHome`, whose words do not say which step failed.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.home_ticket_for(standing, tickets, open)
/// ```
@internal
pub fn home_ticket_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
) -> sessions.Answer {
  let outcome = {
    use until <- result.try(open() |> result.replace_error(sessions.NoHome))
    use principal <- result.try(
      manager.authenticate(standing.registry, standing.digest)
      |> result.replace_error(sessions.NoHome),
    )

    // This branch resolves principal id standing principal before the operation continues.
    use _ <- result.try(case principal.id == standing.principal {
      True -> Ok(Nil)
      False -> Error(sessions.NoHome)
    })

    ui_sessions.mint_in(
      tickets,
      ui_sessions.Grant(
        scope: ui_sessions.Home,
        credential: standing.digest,
        principal: standing.principal,
        ceiling: standing.ceiling,
        reach: ui_sessions.Workspace,
        origin: standing.origin,
        remember: ui_sessions.Forgotten,
      ),
      until,
      standing.login,
    )
    |> result.replace_error(sessions.NoHome)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(issued) -> sessions.Ticketed(page.home_exchange_path(issued.ticket))
    Error(reason) -> sessions.Declined(reason)
  }
}

/// A ticket for the asking page's principal to open `target`, or the reason
/// there is none. The asking page is a session page's operator or a home.
///
/// Each step is the daemon's own and is made afresh, with the digest of the
/// credential the page was admitted under, and none is taken from the page:
///
/// 0. The asking page must still be open: `open` answers its deadline while
///    the page's UI session is live and unreplaced, and a page that has ended
///    but whose socket is still up mints nothing (`NotHeld`). The deadline
///    goes on the ticket (`ui_sessions.mint_before`), so the page it becomes
///    ends no later than this one, and a chain of switches never outlives
///    the page it began from.
/// 1. `target` must be a canonical session identity.
/// 2. `manager.session_authority` must find a membership of the page's
///    principal in `target`, an owner's in every active session. This is the
///    check `ui.link` makes for `loom ui`, so a page can open exactly the
///    sessions its principal could already ask a link for, and a revoked
///    credential or a removed membership opens none.
/// 3. `target` must have a process running it, since the ticket's page would
///    otherwise be refused at its socket with nothing to say why.
/// 4. The ticket carries the page's own ceiling, which caps the role the new
///    page is admitted with and never grants one, so a switch cannot raise
///    what a link allowed, and its own reach, so a page opened from a home
///    draws its way back and a page opened from a link for one session does
///    not. It is single use and lives 60 seconds like any other, and is minted
///    into the same table, so the page cap and the redemption rules are
///    unchanged.
///
/// The reasons are `NotHeld` for an identity that is not a session's or is
/// not the principal's, `NotRunning` for a saved session and `Unavailable`
/// for anything the daemon could not answer. `NotHeld` covers a session that
/// does not exist and one the principal cannot see alike.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.ticket_for(standing, tickets, open, target)
/// ```
@internal
pub fn ticket_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  target: String,
) -> sessions.Answer {
  let outcome = {
    use until <- result.try(open() |> result.replace_error(sessions.NotHeld))
    use _ <- result.try(
      ids.parse_session_id(target) |> result.replace_error(sessions.NotHeld),
    )
    use _ <- result.try(
      manager.session_authority(standing.registry, standing.digest, target)
      |> result.map_error(not_held),
    )
    use view <- result.try(
      manager.get(standing.registry, target)
      |> result.replace_error(sessions.Unavailable),
    )
    use _ <- result.try(running(view.status))
    ui_sessions.mint_in(
      tickets,
      ui_sessions.Grant(
        scope: ui_sessions.Session(target),
        credential: standing.digest,
        principal: standing.principal,
        ceiling: standing.ceiling,
        reach: standing.reach,
        origin: standing.origin,
        remember: ui_sessions.Forgotten,
      ),
      until,
      standing.login,
    )
    |> result.replace_error(sessions.Unavailable)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(issued) -> sessions.Ticketed(page.exchange_path(target, issued.ticket))
    Error(reason) -> sessions.Declined(reason)
  }
}

/// Resumes a saved session for the asking page's principal and mints a ticket
/// for the page it opens, waiting at most `within` milliseconds for the session
/// to become resident, or gives the reason there is no ticket
/// (protocol-change/065, the third pull request). It blocks the calling process
/// for the wait, so a page's component never calls it directly: `resume_task`
/// runs it in a run of its own.
///
/// It is the control command's `OpenSession` (`client/daemon/server`) made on
/// the page's behalf. Each step is the daemon's and is made afresh, with the
/// digest of the credential the page was admitted under, and none is taken from
/// the page:
///
/// 0. The asking page must still be open (`open` answers its deadline). That is
///    also the page's epoch: a page's UI session lives in this daemon's memory,
///    so a page that is open was admitted by this daemon and by no earlier one,
///    which is the check the control command makes by comparing epochs.
/// 1. The page's ceiling must be Operator. An observer-ceiling page's home and
///    session pages are refused as a session the principal does not hold, so
///    they learn nothing about it.
/// 2. `target` must be a canonical session identity, and
///    `manager.session_authority` must find the principal Owner or Operator in
///    it. An observer member gets `NotOperator`, the words the control command's
///    own refusal ("forbidden") has, and a principal with no membership gets
///    `NotHeld` as `ticket_for` does.
/// 3. `manager.open` is the registry turn `sessions.open` runs: capacity, a
///    reserved creation, an archived session, the domain slot. Any refusal is
///    `NotOpened`, and its detail stays in the daemon.
/// 4. The registry is read until the session is resident, for at most `within`.
///    A session still opening is waited for. A session that stops being
///    openable (back to saved, stopping, blocked) or an unreadable registry
///    ends the wait at once, and a wait that runs out is `NotOpened` too: no
///    ticket exists for a session that did not open in time.
/// 5. `ticket_for` mints as it does for a switch, after checking the page,
///    membership and residency a second time, since the wait was long.
///
/// A ticket that `ticket_for` would refuse as `NotRunning` is `NotOpened` here:
/// the session was resident a moment ago and is not now.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.resume_for(standing, tickets, open, target, within: 30_000)
/// ```
@internal
pub fn resume_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  target: String,
  within within: Int,
) -> sessions.Answer {
  let checked = {
    use _ <- result.try(open() |> result.replace_error(sessions.NotHeld))
    use _ <- result.try(operating_ceiling(standing.ceiling))
    use _ <- result.try(
      ids.parse_session_id(target) |> result.replace_error(sessions.NotHeld),
    )
    use #(_, authority) <- result.try(
      manager.session_authority(standing.registry, standing.digest, target)
      |> result.map_error(not_held),
    )
    operating_authority(authority)
  }

  // This branch resolves checked before the operation continues.
  case checked {
    Error(reason) -> sessions.Declined(reason)
    Ok(Nil) -> opened_ticket(standing, tickets, open, target, within)
  }
}

/// Asks the registry to open `target`, waits for it to be resident and mints the
/// page's ticket, which is the part of a resume and of a creation that comes after
/// the page's standing has been checked. A ticket that `ticket_for` would refuse
/// as `NotRunning` is `NotOpened` here: the session was resident a moment ago and
/// is not now.
fn opened_ticket(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  target: String,
  within: Int,
) -> sessions.Answer {
  let outcome = {
    use _ <- result.try(
      manager.open(standing.registry, target)
      |> result.replace_error(sessions.NotOpened),
    )
    resident_within(standing.registry, target, within)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Error(reason) -> sessions.Declined(reason)
    Ok(Nil) ->
      // This branch resolves ticket_for standing tickets open target before the operation continues.
      case ticket_for(standing, tickets, open, target) {
        sessions.Declined(sessions.NotRunning) ->
          sessions.Declined(sessions.NotOpened)
        answer -> answer
      }
  }
}

// Only a page minted to operate may ask the daemon to run a session. The
// refusal is the one for a session the principal does not hold, as an
// observer's switch is refused.
/// Operating ceiling keeps this client decision explicit for its callers.
fn operating_ceiling(ceiling: access.Role) -> Result(Nil, sessions.Reason) {
  // This branch resolves ceiling before the operation continues.
  case ceiling {
    access.Operator -> Ok(Nil)
    access.Observer -> Error(sessions.NotHeld)
  }
}

/// The control command's own role check for an open: Owner or Operator.
fn operating_authority(
  authority: access.Authority,
) -> Result(Nil, sessions.Reason) {
  // This branch resolves authority before the operation continues.
  case authority {
    access.Owner | access.Participant(access.Operator) -> Ok(Nil)
    access.Participant(access.Observer) -> Error(sessions.NotOperator)
  }
}

/// Reads the registry until `target` is resident or the wait ends, by
/// `weft/poll`. A status that cannot become resident without a new request ends
/// the wait at once rather than burning the budget on it.
fn resident_within(
  registry: manager.Manager(instance),
  target: String,
  within: Int,
) -> Result(Nil, sessions.Reason) {
  let outcome =
    poll.until(within:, every: 50, attempt: fn() {
      // This branch resolves manager get registry target before the operation continues.
      case manager.get(registry, target) {
        Error(_) -> poll.Fail(sessions.NotOpened)
        Ok(view) ->
          // This branch resolves view status before the operation continues.
          case view.status {
            manager.Resident(_) -> poll.Done(Nil)
            manager.Opening(_) -> poll.Retry
            manager.Reserved
            | manager.FailedStart(..)
            | manager.Saved
            | manager.Stopping(_)
            | manager.RecoveryBlocked(_) -> poll.Fail(sessions.NotOpened)
          }
      }
    })

  // This branch resolves outcome before the operation continues.
  case outcome {
    poll.Answered(Nil) -> Ok(Nil)
    poll.Failed(reason) -> Error(reason)
    poll.Expired -> Error(sessions.NotOpened)
  }
}

/// Starts `resume_for` in a run of its own and returns at once, so the page's
/// runtime is free while a session starts; `deliver` is called, from that run,
/// with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which
/// is the page's runtime: a page that goes away cancels the wait, and the open
/// it already asked for finishes on the registry's own custody as any open
/// does. The task's last act is `deliver`, so a page that stays open is always
/// answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.resume_task(standing, tickets, open, target, deliver)
/// ```
@internal
pub fn resume_task(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  target: String,
  deliver: fn(sessions.Answer) -> Nil,
) -> Nil {
  // The run has no deadline of its own. Every step of `resume_for` is bounded
  // by its own call timeouts (the wait by `resume_wait_ms`, each registry call
  // by its own few seconds), so the task always answers within about a minute;
  // a deadline could only kill a task that would have answered. The link to
  // the runtime still cancels it when the page goes away.
  let _ =
    weft.new([
      fn() {
        deliver(resume_for(
          standing,
          tickets,
          open,
          target,
          within: resume_wait_ms,
        ))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// Creates a session for the asking page's owner in `workspace`, opens it and
/// mints a ticket for its page, waiting at most `within` milliseconds for it to
/// become resident, or gives the reason there is no ticket (protocol-change/065,
/// the fourth pull request). It blocks the calling process, so a page's
/// component never calls it directly: `create_task` runs it in a run of its own.
///
/// It is the control command `sessions.create` (`server.create_session`) made
/// on the page's behalf. Each step is the daemon's and is made afresh, with the
/// digest of the credential the page was admitted under, and nothing is taken
/// from the page but the text of the name, the sharing it chose and the
/// workspace its own list drew:
///
/// 0. The asking page must still be open (`open`). That is also the page's
///    epoch, as for `resume_for`: a page that is open was admitted by this
///    daemon and by no earlier one.
/// 1. The page's ceiling must be Operator, and the credential must still
///    authenticate as the principal the page was admitted for, and that
///    principal must be the daemon's owner (`authorized_owner`). Each is
///    `NotOwner`, so a page learns nothing else about its standing.
/// 2. The place is resolved to a canonical workspace (`placed`). A workspace the
///    page drew must be one the owner holds a session in, read afresh from the
///    catalogue with the page's credential, or one of the owner's recent
///    folders (`NotKnown` otherwise); a recent folder is judged again by
///    `folder`, since the directory may have been removed or moved since it was
///    remembered. A path the owner typed is judged by `folder` alone
///    (`new_folder.check` in production: `NotAFolder` or one of the refusals of where a folder may lie). A
///    workspace the owner holds a session in is not judged again: the owner put
///    it there, wherever it is.
/// 3. The name must pass `creations.chosen_name` against that workspace
///    (`InvalidName`).
///    The profile and the model, when either was chosen, are passed on to the
///    creation and judged there against the configuration the session will load
///    (`UnknownProfile`, `UnknownModel`), because the page's lists are only what
///    the daemon read when it opened.
/// 4. The credential must have a creation left (`ui_sessions.reserve_creation`),
///    counted for the credential and not for the page (`TooMany`).
/// 5. `create` makes the session under a key drawn here, which no other
///    request shares, so a retry of this call is a new creation and a repeat of
///    the page's press is stopped by the component, which has one out at a
///    time. The sharing becomes the domain scope: `Shareable` is
///    `session_only` and `Private` is `workspace_private`. The control
///    command's own creation remembers the workspace among the recent folders.
/// 6. The session is opened and its ticket minted as a resume's is
///    (`opened_ticket`), with the page's own ceiling, reach and deadline. A
///    session that was created and did not open is `Unstarted` (`unstarted`):
///    it carries the startup reason the registry kept for the exact operation
///    the creation began, which the control socket already shows the owner
///    (protocol-change/055), and says whether the session was kept. A creation
///    that never initialized a database is released from the catalogue through
///    `release`, because this page draws a fresh key for every press and so no
///    later request can complete it.
///
/// A success is logged as `daemon.session_created` with the principal and the
/// session, so a run of creations from a page is visible in the daemon's log.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_for(standing, tickets, open, create, release, new_folder.check, creations.Drawn("/work/loom"), "", creations.Private, creations.default_roles, within: 30_000)
/// ```
@internal
pub fn create_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  create: fn(access.Principal, manager.Creation, domain.Scope) ->
    Result(manager.View, String),
  release: fn(String) -> Result(Nil, manager.AdminError),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
  name: String,
  sharing: creations.Sharing,
  roles: creations.Roles,
  within within: Int,
) -> creations.Answer {
  create_with(
    standing,
    tickets,
    open,
    create,
    release,
    folder,
    place,
    name,
    sharing,
    roles,
    "",
    fn(_, _) { Ok(Nil) },
    within:,
  )
}

/// `create_for`, and then the session's first message: when `prompt` is not
/// empty it is sent to the new session's main strand, once it is open, through
/// `send` (the session's own id and the text), which is how the operator's session
/// page sends a message, as the daemon's owner. The creation, its checks and its
/// ticket are exactly `create_for`'s, and nothing else about them depends on the
/// message. A session that was created and opened but did not take the message is
/// kept: the answer is `Unsent`, carrying the ticket that opens it, and nothing is
/// deleted. An empty `prompt` sends nothing, and `send` is called at most once.
///
/// The text is the browser's. It is passed to `send` as it is, to be sent as a
/// user message and nothing else, and is never drawn by this module.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_with(standing, tickets, open, create, release, folder, place, "", creations.Private, creations.default_roles, "fix it", send, within: 30_000)
/// ```
@internal
pub fn create_with(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  create: fn(access.Principal, manager.Creation, domain.Scope) ->
    Result(manager.View, String),
  release: fn(String) -> Result(Nil, manager.AdminError),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
  name: String,
  sharing: creations.Sharing,
  roles: creations.Roles,
  prompt: String,
  send: fn(String, String) -> Result(Nil, String),
  within within: Int,
) -> creations.Answer {
  create_with_agency(
    standing,
    tickets,
    open,
    create,
    release,
    folder,
    place,
    name,
    sharing,
    roles,
    agency_limits.empty,
    None,
    prompt,
    send,
    within:,
  )
}

/// `create_with`, carrying optional per-session subagent limits (`protocol-change/113`).
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_with_agency(standing, tickets, open, create, release, folder, place, "", creations.Private, creations.default_roles, agency_limits.empty, "fix it", send, within: 30_000)
/// ```
@internal
pub fn create_with_agency(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  create: fn(access.Principal, manager.Creation, domain.Scope) ->
    Result(manager.View, String),
  release: fn(String) -> Result(Nil, manager.AdminError),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
  name: String,
  sharing: creations.Sharing,
  roles: creations.Roles,
  agency: agency_limits.AgencyLimits,
  worktree: Option(String),
  prompt: String,
  send: fn(String, String) -> Result(Nil, String),
  within within: Int,
) -> creations.Answer {
  let outcome = {
    use principal <- result.try(authorized_owner(standing, open))
    use agency <- result.try(
      agency_limits.validate(agency)
      |> result.replace_error(creations.InvalidLimits),
    )
    use workspace <- result.try(placed(standing, folder, place))
    use name <- result.try(
      creations.chosen_name(name, workspace)
      |> result.replace_error(creations.InvalidName),
    )
    use _ <- result.try(
      ui_sessions.reserve_creation(tickets, standing.digest)
      |> result.replace_error(creations.TooMany),
    )
    let key = "web-" <> hex_entropy(16)
    manager.Creation(
      key,
      workspace,
      name,
      "",
      roles.profile,
      roles.model,
      executor_of(place),
      pool_of(place),
      agency,
      worktree,
    )
    |> create(principal, _, scope_of(place, sharing))
    |> result.map(fn(view) { #(principal, view) })
    |> result.map_error(creation_refusal)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Error(reason) -> creations.Declined(reason)
    Ok(#(principal, view)) -> {
      let session = view.registration.id

      // Both are identifiers the catalogue minted and carry no authority, so
      // they are written as `ident`: the free-text rule would replace a long
      // unbroken run, which a principal's identity can be, with a redaction
      // marker, and the line exists so a run of creations can be attributed.
      log.info(log.erlang(threshold: level.Info), "daemon.session_created", [
        field.ident("principal", principal.id),
        field.ident("session", session),
        field.ident("via", "page"),
      ])

      // This branch resolves opened_ticket standing tickets open session within before the operation continues.
      case opened_ticket(standing, tickets, open, session, within) {
        sessions.Ticketed(path:) ->
          first_message_sent(path, session, prompt, send)
        sessions.Declined(_) -> unstarted(standing.registry, release, view)
      }
    }
  }
}

/// The answer for a session that was created and opened: its ticket, once the first
/// message, if there is one, has been sent. A session that did not take the message
/// is kept and the answer says so, with the same ticket, and the reason goes to the
/// daemon's log. An empty message sends nothing.
fn first_message_sent(
  path: String,
  session: String,
  prompt: String,
  send: fn(String, String) -> Result(Nil, String),
) -> creations.Answer {
  // This branch resolves prompt before the operation continues.
  case prompt {
    "" -> creations.Ticketed(path)
    text ->
      // This branch resolves send session text before the operation continues.
      case send(session, text) {
        Ok(Nil) -> creations.Ticketed(path)
        Error(reason) -> {
          log.warn(
            log.erlang(threshold: level.Info),
            "daemon.first_message_not_sent",
            [field.ident("session", session), field.text("reason", reason)],
          )
          creations.Unsent(path)
        }
      }
  }
}

/// Answers for a creation the registry accepted and could not open. The reason
/// comes from the registry's memo of the exact operation this creation began,
/// read before anything else can supersede it. The owner's own terminal reads
/// the same text through `operations.get` (protocol-change/055), so this adds
/// no path or detail the owner is not shown elsewhere, and only an owner's page
/// reaches here because `authorized_owner` ran first.
///
/// Once the failed slot has drained, a row still `Reserved` has no database and
/// nothing holds it, and this page never keeps its request key, so no retry
/// could complete it: it is released instead of left as a row the page cannot
/// open. A row that was initialized is a saved session and stays. A release the
/// registry refuses leaves the row for the owner's Delete, which is how the
/// home already treats a reserved row.
fn unstarted(
  registry: manager.Manager(instance),
  release: fn(String) -> Result(Nil, manager.AdminError),
  view: manager.View,
) -> creations.Answer {
  let session = view.registration.id
  let why = startup_reason(registry, session, view.status)
  let _ = drained(registry, session)

  // This branch resolves manager get registry session before the operation continues.
  let remains = case manager.get(registry, session) {
    Ok(manager.View(status: manager.Reserved, ..))
    | Ok(manager.View(status: manager.FailedStart(..), ..)) ->
      // This branch resolves release session before the operation continues.
      case release(session) {
        Ok(Nil) -> creations.Dropped
        Error(_) -> creations.InList
      }

    Ok(_) | Error(_) -> creations.InList
  }

  creations.Unstarted(why:, remains:)
}

/// The line of text the registry kept for a failed opening, drawn safe for one
/// line. An operation that is not the creation's own opening, or one the
/// registry kept nothing for, has no reason.
fn startup_reason(
  registry: manager.Manager(instance),
  session: String,
  status: manager.Status,
) -> Option(String) {
  // This branch resolves status before the operation continues.
  case status {
    manager.Opening(operation:) ->
      // This branch resolves manager operation registry session operation before the operation continues.
      case manager.operation(registry, session, operation) {
        Error(manager.StartFailed(reason:)) ->
          // This branch resolves text_hygiene single_line reason before the operation continues.
          case text_hygiene.single_line(reason) {
            "" -> None
            line -> Some(line)
          }

        Ok(_)
        | Error(manager.Catalogue(_))
        | Error(manager.NotInitialized)
        | Error(manager.SessionArchived)
        | Error(manager.Capacity)
        | Error(manager.Unavailable)
        | Error(manager.StaleOperation)
        | Error(manager.Preparation(_))
        | Error(manager.SessionMoving(..))
        | Error(manager.SessionMoved(..))
        | Error(manager.SessionDeleting) -> None
      }

    manager.Reserved
    | manager.FailedStart(..)
    | manager.Saved
    | manager.Resident(_)
    | manager.Stopping(_)
    | manager.RecoveryBlocked(_) -> None
  }
}

/// The first two steps of every owner-only request a home page makes: the page is
/// still open, its ceiling is an operator's, and the credential still
/// authenticates as the principal the page was admitted for, who is the daemon's
/// owner. Each refusal is `NotOwner`, so a page learns nothing else about its
/// standing. The request's own steps run after it, so no later check runs for a
/// page that may not ask.
fn authorized_owner(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Result(access.Principal, creations.Reason) {
  use _ <- result.try(open() |> result.replace_error(creations.NotOwner))
  use _ <- result.try(
    operating_ceiling(standing.ceiling)
    |> result.replace_error(creations.NotOwner),
  )
  use principal <- result.try(
    manager.authenticate(standing.registry, standing.digest)
    |> result.replace_error(creations.NotOwner),
  )

  // This branch resolves principal id standing principal before the operation continues.
  use _ <- result.map(case principal.id == standing.principal {
    True -> owner_of(principal)
    False -> Error(creations.NotOwner)
  })

  principal
}

/// The canonical workspace a place stands for. A typed path is only what
/// `folder` says it is. A workspace the page drew is one the owner holds a
/// session in now, which needs no further judgement, or one of the owner's recent
/// folders, which is judged again by `folder`: the directory may have been
/// removed, moved or replaced since it was remembered, and the home page that
/// drew it may be hours old.
fn placed(
  standing: Standing(instance),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
) -> Result(String, creations.Reason) {
  // This branch resolves place before the operation continues.
  case place {
    creations.Typed(path:) -> folder(path)

    // A registered name is no folder on this host and is never statted or
    // canonicalized here: only its shape is judged, so a name that could be
    // taken for a path is refused. The executor is judged by the creation, which
    // knows the daemon's configuration.
    creations.Registered(workspace:, ..) | creations.Pooled(workspace:, ..) ->
      creations.registered_name(workspace)
      |> result.replace_error(creations.InvalidWorkspaceName)
    creations.Drawn(workspace:) ->
      // This branch resolves known_workspace standing workspace before the operation continues.
      case known_workspace(standing, workspace) {
        Ok(Nil) -> Ok(workspace)
        Error(creations.NotKnown) ->
          remembered_workspace(standing, folder, workspace)
        Error(reason) -> Error(reason)
      }
  }
}

/// A workspace the owner has no session in is still creatable when it is one of
/// the owner's recent folders, and it is then judged as a typed path is.
fn remembered_workspace(
  standing: Standing(instance),
  folder: fn(String) -> Result(String, creations.Reason),
  workspace: String,
) -> Result(String, creations.Reason) {
  // This branch resolves manager recent_folders standing registry before the operation continues.
  case manager.recent_folders(standing.registry) {
    Error(_) -> Error(creations.Unavailable)
    Ok(recent) ->
      // This branch resolves list any recent fn entry entry workspace workspace before the operation continues.
      case list.any(recent, fn(entry) { entry.workspace == workspace }) {
        True -> folder(workspace)
        False -> Error(creations.NotKnown)
      }
  }
}

// Only the daemon's owner creates a session. A member's page is refused here
// even if a message reached it.
/// Owner of keeps this client decision explicit for its callers.
fn owner_of(principal: access.Principal) -> Result(Nil, creations.Reason) {
  // This branch resolves principal kind before the operation continues.
  case principal.kind {
    access.OwnerPrincipal -> Ok(Nil)
    access.MemberPrincipal -> Error(creations.NotOwner)
  }
}

/// A workspace is known when the owner holds a session in it now. The read is the
/// home's own list, made with the page's credential, so the creation is possible
/// in exactly the workspaces the page could have drawn a button for.
fn known_workspace(
  standing: Standing(instance),
  workspace: String,
) -> Result(Nil, creations.Reason) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case manager.authorized_page(standing.registry, standing.digest, after: "") {
    Error(_) -> Error(creations.Unavailable)
    Ok(#(_, views)) ->
      case
        list.any(views, fn(view) {
          view.registration.workspace == workspace
          && view.registration.executor == ""
        })
      {
        True -> Ok(Nil)
        False -> Error(creations.NotKnown)
      }
  }
}

/// The domain scope a creation asks for. A session on an executor is always
/// session-only, whatever the form said: its workspace aggregate would be keyed
/// by a path on this host, which a registered name is not (protocol-change/078).
fn scope_of(
  place: creations.Place,
  sharing: creations.Sharing,
) -> domain.Scope {
  // This branch resolves place sharing before the operation continues.
  case place, sharing {
    creations.Registered(..), _
    | creations.Pooled(..), _
    | _, creations.Shareable
    -> domain.SessionOnly
    creations.Drawn(_), creations.Private
    | creations.Typed(_), creations.Private
    -> domain.WorkspacePrivate
  }
}

// The executor a creation names, or the empty string for a place on this host or
// in a pool.
/// Executor of keeps this client decision explicit for its callers.
fn executor_of(place: creations.Place) -> String {
  // This branch resolves place before the operation continues.
  case place {
    creations.Registered(executor:, ..) -> executor
    creations.Pooled(..) | creations.Drawn(_) | creations.Typed(_) -> ""
  }
}

// The pool a creation names, or the empty string for any other place. A creation
// names an executor or a pool, never both: the daemon picks a pool's executor
// when the session first opens.
/// Pool of keeps this client decision explicit for its callers.
fn pool_of(place: creations.Place) -> String {
  // This branch resolves place before the operation continues.
  case place {
    creations.Pooled(pool:, ..) -> pool
    creations.Registered(..) | creations.Drawn(_) | creations.Typed(_) -> ""
  }
}

/// The control command's code for a refused creation, in the page's fixed words.
/// A workspace that cannot be canonicalized now is not one the owner can use, a
/// full registry is its own words, and the rest read alike: the daemon's detail
/// stays in the daemon.
fn creation_refusal(code: String) -> creations.Reason {
  // This branch resolves code before the operation continues.
  case code {
    "forbidden" -> creations.NotOwner
    "invalid_workspace" -> creations.NotAFolder
    "not_a_repository" -> creations.NotARepository
    "capacity" -> creations.Full
    "unknown_profile" -> creations.UnknownProfile
    "unknown_model" -> creations.UnknownModel
    "executor_unknown" -> creations.UnknownExecutor
    "pool_unknown" -> creations.UnknownPool
    _ -> creations.Unavailable
  }
}

fn hex_entropy(bytes: Int) -> String {
  token.production_entropy()(bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// Starts `create_for` in a run of its own and returns at once, so the page's
/// runtime is free while a session is created and started; `deliver` is called,
/// from that run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `resume_task`'s is: a page that goes away cancels the
/// wait, and a creation the registry has already begun finishes on the
/// registry's own custody. The run has no deadline, since every step of
/// `create_for` is bounded by its own call timeouts (the wait by
/// `resume_wait_ms`) and a deadline could only kill a task that would have
/// answered. Its last act is `deliver`, so a page that stays open is always
/// answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_task(standing, tickets, open, create, release, new_folder.check, place, "", creations.Private, creations.default_roles, deliver)
/// ```
@internal
pub fn create_task(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  create: fn(access.Principal, manager.Creation, domain.Scope) ->
    Result(manager.View, String),
  release: fn(String) -> Result(Nil, manager.AdminError),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
  name: String,
  sharing: creations.Sharing,
  roles: creations.Roles,
  prompt: String,
  send: fn(String, String) -> Result(Nil, String),
  deliver: fn(creations.Answer) -> Nil,
) -> Nil {
  create_task_with_agency(
    standing,
    tickets,
    open,
    create,
    release,
    folder,
    place,
    name,
    sharing,
    roles,
    agency_limits.empty,
    None,
    prompt,
    send,
    deliver,
  )
}

/// `create_task`, carrying optional per-session subagent limits (`protocol-change/113`).
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_task_with_agency(standing, tickets, open, create, release, new_folder.check, place, "", creations.Private, creations.default_roles, agency_limits.empty, "", send, deliver)
/// ```
@internal
pub fn create_task_with_agency(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  create: fn(access.Principal, manager.Creation, domain.Scope) ->
    Result(manager.View, String),
  release: fn(String) -> Result(Nil, manager.AdminError),
  folder: fn(String) -> Result(String, creations.Reason),
  place: creations.Place,
  name: String,
  sharing: creations.Sharing,
  roles: creations.Roles,
  agency: agency_limits.AgencyLimits,
  worktree: Option(String),
  prompt: String,
  send: fn(String, String) -> Result(Nil, String),
  deliver: fn(creations.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(create_with_agency(
          standing,
          tickets,
          open,
          create,
          release,
          folder,
          place,
          name,
          sharing,
          roles,
          agency,
          worktree,
          prompt,
          send,
          within: resume_wait_ms,
        ))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The owner's recent folders as a home page may draw them (protocol-change/074),
/// newest first: the folders the catalogue remembers that lie where a session may
/// start, judged by `creations.inside` against `home`, the canonical home
/// directory. A folder outside it (one a terminal created in, say) is left out,
/// since pressing its button could only be refused; the check at the press is
/// still made, and still judges the filesystem, which this read does not touch.
///
/// The same owner check as a creation runs first (`authorized_owner`), so a page
/// that may not create is told of no folder, and so is a registry that did not
/// answer.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.recent_for(standing, open, "/Users/o")
/// ```
@internal
pub fn recent_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  home: String,
) -> List(creations.Recent) {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Ok(_) -> listed_recent(standing, home)
    Error(_) -> []
  }
}

/// How long one directory listing for the folder picker may take, in
/// milliseconds. A listing makes up to `folder_browse.inspect_limit` names
/// canonical, and a stale network mount under the home can stall one, so the
/// whole read runs under this deadline.
const browse_ms = 5000

/// Runs a folder listing in a weft run of its own under `within` milliseconds and
/// delivers its answer, or `Unreadable` if the deadline passed first. The
/// deadline kills the read, so a listing that stalls on the filesystem cannot
/// outlive the press that asked for it, and a person who closes and reopens the
/// picker cannot pile up reads. It returns at once.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.browse_within(fn() { answer }, 5000, deliver)
/// ```
@internal
pub fn browse_within(
  attempt: fn() -> folder_browse.Answer,
  within: Int,
  deliver: fn(folder_browse.Answer) -> Nil,
) -> Nil {
  within_deadline(attempt, within, Error(folder_browse.Unreadable), deliver)
}

/// Runs one attempt in a witnessed weft task under a deadline and delivers its
/// answer, or `expired` when the deadline passed first. Both folder reads share
/// it, so the deadline is one rule.
fn within_deadline(
  attempt: fn() -> answer,
  within: Int,
  expired: answer,
  deliver: fn(answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        let outcomes =
          weft.new([fn() { Ok(attempt()) }])
          |> weft.deadline(within)
          |> weft.start

        // An attempt that passed its deadline is answered all the same, so the
        // picker never waits for one that will not come.
        case outcomes {
          [weft.Completed(value: answer, ..)] -> deliver(answer)
          _ -> deliver(expired)
        }

        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// One directory below the owner's home as the composer's folder picker may draw
/// it (protocol-change/132). The same owner check as a creation runs first
/// (`authorized_owner`), so a page that may not create is told nothing about the
/// filesystem and costs none: the home, which is a path resolution, is read only
/// after the check, through `home`. A page that fails the check and one whose
/// registry did not answer get the refusal a missing folder gets, so the answer
/// does not say which it was.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.browse_for(standing, open, fn() { Ok("/Users/o") }, ["code"])
/// ```
@internal
pub fn browse_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  home: fn() -> Result(String, creations.Reason),
  trail: List(String),
) -> folder_browse.Answer {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Ok(_) ->
      case home() {
        Ok(directory) -> folder_listing.list_in(directory, trail)
        Error(_) -> Error(folder_browse.NoHome)
      }
    Error(_) -> Error(folder_browse.NotAFolder)
  }
}

/// The index of folder names below the owner's home, for the composer's folder
/// search (protocol-change/132, the addendum on searching). The same owner check as
/// a creation and a listing runs first, so a page that may not create is told
/// nothing about the filesystem and costs none, and the home is read only after
/// it. A page that fails the check gets the refusal a missing folder gets. The
/// seeds are hints that `folder_listing.index_in` checks itself.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.index_for(standing, open, fn() { Ok("/Users/o") }, [])
/// ```
@internal
pub fn index_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  home: fn() -> Result(String, creations.Reason),
  seeds: List(String),
) -> folder_browse.IndexAnswer {
  // The owner check comes first so a page that may not create costs no filesystem
  // read, and the home is resolved only after it for the same reason.
  case authorized_owner(standing, open) {
    Ok(_) ->
      case home() {
        Ok(directory) ->
          Ok(folder_listing.index_in(
            directory,
            seeds,
            folder_listing.limits,
            bootstrap.system_time_ms,
          ))
        Error(_) -> Error(folder_browse.NoHome)
      }
    Error(_) -> Error(folder_browse.NotAFolder)
  }
}

/// The other orchestrators' sessions as the owner's home may draw them
/// (protocol-change/085). The same owner check as a creation runs first
/// (`authorized_owner`), so a page that may not create is told of nothing and the
/// daemon dials nobody for it, and so is a page whose registry did not answer.
/// `read` is the daemon's read over its own configuration, which resolves a key
/// before it connects.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.elsewhere_for(standing, open, attachment.elsewhere, None, None)
/// ```
@internal
pub fn elsewhere_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  read: fn(Option(String), Option(String)) -> page_elsewhere.Read,
  orchestrator: Option(String),
  after: Option(String),
) -> page_elsewhere.Read {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Ok(_) -> read(orchestrator, after)
    Error(_) -> page_elsewhere.Unread
  }
}

/// What a project's page reads and changes besides its board
/// (protocol-change/106, 138, 139 and 150). Each call runs in a task of its own
/// and begins with the same owner check as the board read (`authorized_owner`),
/// so a page that may not ask reaches no actor, no catalogue row and no file.
fn place_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
) -> home.Place {
  // The three arguments of the owner check are the same for every call.
  let owner = #(standing, open)
  let forbidden = page_projects.NotWritten("This page may not change that.")

  home.Place(
    conversation: fn(project, before, deliver) {
      as_owner(owner, deliver, page_projects.ConversationUnread, fn() {
        feed.conversation(project, before)
      })
    },
    record: fn(project, deliver) {
      as_owner(owner, deliver, page_projects.RecordUnread, fn() {
        feed.record(project)
      })
    },
    edit: fn(project, revision, edit, deliver) {
      as_owner(owner, deliver, forbidden, fn() {
        feed.edit(project, revision, edit)
      })
    },
    archive: fn(project, deliver) {
      as_owner(owner, deliver, forbidden, fn() { feed.archive(project) })
    },
    react: fn(project, target, emoji, change, deliver) {
      as_owner(owner, deliver, forbidden, fn() {
        feed.react(project, target, emoji, change)
      })
    },
    files: fn(project, deliver) {
      as_owner(owner, deliver, page_projects.FilesUnread, fn() {
        feed.files(project)
      })
    },
    file: fn(project, name, deliver) {
      as_owner(
        owner,
        deliver,
        page_projects.FileUnshown("This page may not read it."),
        fn() { feed.file(project, name) },
      )
    },
    pin: fn(project, name, pinning, deliver) {
      as_owner(owner, deliver, forbidden, fn() {
        feed.pin(project, name, pinning)
      })
    },
    remove: fn(project, name, deliver) {
      as_owner(owner, deliver, forbidden, fn() { feed.remove(project, name) })
    },
  )
}

/// One read or change of a project, run in a task of its own, as the owner or
/// not at all.
fn as_owner(
  owner: #(Standing(instance), fn() -> Result(Int, Nil)),
  deliver: fn(answer) -> Nil,
  refused: answer,
  run: fn() -> answer,
) -> Nil {
  read_task(deliver, fn() {
    case authorized_owner(owner.0, owner.1) {
      Ok(_) -> run()
      Error(_) -> refused
    }
  })
}

/// Every project's first board page as the owner's home may draw it
/// (protocol-change/106, the addendum on the web view). The same owner check as a
/// creation runs first (`authorized_owner`), so a page that may not create is
/// told of no project and no actor is asked for it, and so is a page whose
/// registry did not answer.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.projects_for(standing, open, feed)
/// ```
@internal
pub fn projects_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
) -> page_projects.Read {
  // The owner check comes first, so a page that fails it reaches no actor.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.boards()
    Error(_) -> page_projects.Unread
  }
}

/// One ticket as the owner's home may read it, after the same owner check.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.ticket_read_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn ticket_read_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.TicketRead {
  // A page that fails the owner check learns nothing of a ticket, not even
  // whether it exists.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.ticket(project, ticket)
    Error(_) -> page_projects.TicketUnread
  }
}

/// An answer to a ticket's question from the owner's home, after the same owner
/// check. A page that fails it records nothing and is told `forbidden`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.answer_for(standing, open, feed, "p1", "t-a", 9, "use sqlite")
/// ```
@internal
pub fn answer_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
  seq: Int,
  text: String,
) -> page_projects.Answer {
  // The check comes before the actor, so a page that may not answer writes
  // nothing to a project's ledger.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.answer(project, ticket, seq, text)
    Error(_) -> page_projects.Refused("forbidden")
  }
}

/// Closes a ticket for the owner's page. The owner check runs first, as for an
/// answer, and a page that fails it closes nothing.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.close_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn close_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Closing {
  // The check comes before the actor, so a page that may not close writes
  // nothing to a project's ledger.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.close(project, ticket)
    Error(_) -> page_projects.NotClosed("forbidden")
  }
}

/// Stops a ticket for the owner's page, withdrawing its mandate. The owner check
/// runs first, as for a close, and a page that fails it stops nothing.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.stop_ticket_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn stop_ticket_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Acted {
  // The check comes before the actor, so a page that may not stop writes
  // nothing to a project's ledger.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.stop(project, ticket)
    Error(_) -> page_projects.Declined("forbidden")
  }
}

/// Asks for a new worker on a stalled ticket for the owner's page, after the
/// same owner check.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.retry_ticket_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn retry_ticket_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Acted {
  // The check comes before the actor, as it does for a stop.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.retry(project, ticket)
    Error(_) -> page_projects.Declined("forbidden")
  }
}

/// Asks for a ticket's check to run again for the owner's page, after the same
/// owner check. The actor refuses it for a ticket whose check has not failed or
/// given no result at its head.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.recheck_ticket_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn recheck_ticket_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Acted {
  // The check comes before the actor, as it does for a retry.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.recheck(project, ticket)
    Error(_) -> page_projects.Declined("forbidden")
  }
}

/// Publishes a ticket's head for the owner's page, after the same owner check.
/// The host pushes the branch and opens a pull request under the owner's
/// account, so no other page reaches it. The actor refuses it when the project
/// keeps publishing off or the ticket has no commit.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.publish_ticket_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn publish_ticket_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Acted {
  // The check comes before the actor, so a page that is not the owner's
  // never starts a push.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.publish(project, ticket)
    Error(_) -> page_projects.Declined("forbidden")
  }
}

/// Puts a ticket's head on a branch of the owner's repository for the owner's
/// page, after the same owner check. It writes the owner's repository, so no
/// other page reaches it.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.land_ticket_for(standing, open, feed, "p1", "t-a")
/// ```
@internal
pub fn land_ticket_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  ticket: String,
) -> page_projects.Acted {
  // The check comes before the actor, so a page that is not the owner's
  // never starts Git.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.land(project, ticket)
    Error(_) -> page_projects.Declined("forbidden")
  }
}

/// A project's settings for the owner's page, after the same owner check. A
/// page that fails it learns nothing of them.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.settings_for(standing, open, feed, "p1")
/// ```
@internal
pub fn settings_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
) -> page_projects.SettingsRead {
  // The check comes before the actor, so a page that fails it asks none.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.settings(project)
    Error(_) -> page_projects.SettingsUnread
  }
}

/// A change to a project's settings for the owner's page, after the same owner
/// check. A page that fails it writes nothing and is told `forbidden`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.set_settings_for(standing, open, feed, "p1", 3, [#("check", Some(["make"]))], None)
/// ```
@internal
pub fn set_settings_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  revision: Int,
  changes: List(#(String, Option(List(String)))),
  publish_to: Option(String),
) -> page_projects.SettingsWrite {
  // The check comes before the actor, so a page that may not write writes
  // nothing to a project's ledger.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.set_settings(project, revision, changes, publish_to)
    Error(_) ->
      page_projects.SettingsDeclined(
        "forbidden",
        "Only the owner can change a project's settings.",
      )
  }
}

/// A person's act on a project's rules from the owner's page, after the same
/// owner check. A page that fails it changes no mode, label or verdict and is
/// told `forbidden`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.govern_for(standing, open, feed, "p1", page_projects.Verdict("ci"))
/// ```
@internal
pub fn govern_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  request: page_projects.Governance,
) -> page_projects.Governed {
  // The check comes before the actor, so a page that may not act reaches none.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.govern(project, request)
    Error(_) ->
      page_projects.GovernDeclined(
        "forbidden",
        "Only the owner can change a project's rules.",
      )
  }
}

/// The owner's request from the composer, after the same owner check. A page
/// that fails it posts nothing and is told `forbidden`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.post_for(standing, open, feed, "p1", "web-1", "fix the flaky test")
/// ```
@internal
pub fn post_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  feed: ui_projects.Feed,
  project: String,
  request: String,
  text: String,
) -> page_projects.Posted {
  // The check comes before the actor, so a page that may not post writes
  // nothing to a project's ledger.
  case authorized_owner(standing, open) {
    Ok(_) -> feed.post(project, request, text)
    Error(_) -> page_projects.NotPosted("forbidden")
  }
}

/// The proposal for a folder, for the owner's page, after the same owner check
/// and the same judgement of the folder as a new session's. The folder is the
/// text of a button the page drew or of the field the owner typed, and the
/// daemon decides which it is: `project_folder` accepts a workspace the owner
/// holds a session in or remembers, and judges any other text as a typed path.
/// Nothing is read from a folder that fails it, and nothing runs in one that
/// passes: the proposal names files and picks from a fixed table.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.propose_for(standing, open, new_folder.check(_, state_root), feed, "/work/loom")
/// ```
@internal
pub fn propose_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  folder: fn(String) -> Result(String, creations.Reason),
  feed: ui_projects.Feed,
  text: String,
) -> page_projects.Proposal {
  // The owner check comes first, then the folder, then the read.
  let judged = {
    use _ <- result.try(authorized_owner(standing, open))
    project_folder(standing, folder, text)
  }

  // A folder that passed both checks reaches the feed, and any refusal is the
  // reason the checks gave, so no actor is asked for a folder that failed.
  case judged {
    Ok(workspace) -> feed.propose(workspace)
    Error(reason) -> page_projects.ProposalRefused(reason)
  }
}

/// A project for a folder, for the owner's page, after the checks
/// `propose_for` makes. A page that fails them makes nothing and writes to no
/// project's ledger.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.create_project_for(standing, open, new_folder.check(_, state_root), feed, "/work/loom", None, None, None)
/// ```
@internal
pub fn create_project_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  folder: fn(String) -> Result(String, creations.Reason),
  feed: ui_projects.Feed,
  text: String,
  check: Option(String),
  setup: Option(String),
  profile: Option(String),
) -> page_projects.Creation {
  let judged = {
    use _ <- result.try(authorized_owner(standing, open))
    project_folder(standing, folder, text)
  }

  // As for a proposal: only a judged folder reaches the feed, and nothing is
  // made or written for one that failed.
  case judged {
    Ok(workspace) -> feed.create(workspace, check, setup, profile)
    Error(reason) -> page_projects.NotMade(reason)
  }
}

/// The canonical folder a page's text stands for when the owner makes a
/// project: the workspace of a session the owner holds or a recent folder, as a
/// new session's drawn button is judged, and otherwise the text as a typed path.
/// The first ends at `NotKnown` for text that is neither, which is when the text
/// is judged as typed.
fn project_folder(
  standing: Standing(instance),
  folder: fn(String) -> Result(String, creations.Reason),
  text: String,
) -> Result(String, creations.Reason) {
  case placed(standing, folder, creations.Drawn(text)) {
    Error(creations.NotKnown) -> placed(standing, folder, creations.Typed(text))
    Ok(workspace) -> Ok(workspace)
    Error(reason) -> Error(reason)
  }
}

/// The list `recent_for` answers once the owner check has passed, so a caller that
/// has made its own check does not make it twice.
fn listed_recent(
  standing: Standing(instance),
  home: String,
) -> List(creations.Recent) {
  // This branch resolves manager recent_folders standing registry before the operation continues.
  case manager.recent_folders(standing.registry) {
    Ok(recent) ->
      recent
      // A worker's clone is made by the host for one assignment, so it is no
      // folder a person starts a session in again.
      |> list.filter(fn(entry) { !project_repo.is_clone_path(entry.workspace) })
      |> list.filter_map(fn(entry) {
        creations.inside(home, entry.workspace)
        |> result.replace(creations.Recent(entry.id, entry.workspace))
      })
    Error(_) -> []
  }
}

/// Forgets one recent folder, named by the identity `recent_for` listed it
/// under, and answers the list as it is now. The same owner check runs first,
/// and a page that fails it forgets nothing and is told of no folder. An identity
/// that is gone, or that a newer remembering retired, changes nothing.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.forget_for(standing, open, "/Users/o", 4)
/// ```
@internal
pub fn forget_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  home: String,
  id: Int,
) -> List(creations.Recent) {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Error(_) -> []
    Ok(_) -> {
      let _forgotten = manager.forget_folder(standing.registry, id)
      listed_recent(standing, home)
    }
  }
}

/// Starts the home page's activity read in a run of its own and returns at
/// once, so the page's runtime never waits for the sessions to answer;
/// `deliver` is called, from that run, with what `ask` returned.
///
/// `ask` is the daemon's `sessions.activity` read (`server.home_activity`, whose
/// answers are reports, `server.session_watches`, whose are states and ask
/// counts for the session page, or `server.session_activity`, whose are states),
/// which asks every named session concurrently under one deadline of its own
/// and leaves out any that did not answer, so the run ends within that
/// deadline. The run is linked to the calling process, which is the page's
/// runtime, so a page that goes away cancels the read, and `deliver` is its last
/// act, so a page that stays open is always answered, with an empty list when
/// nothing answered. A run that crashed delivers nothing, and the page keeps
/// the words it had until the next list asks again.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.activity_task(attachment.activity, ["0198..."], deliver)
/// ```
@internal
pub fn activity_task(
  ask: fn(List(String)) -> List(#(String, answer)),
  ids: List(String),
  deliver: fn(List(#(String, answer))) -> Nil,
) -> Nil {
  read_task(deliver, fn() { ask(ids) })
}

/// Runs `read`, a registry read that may wait up to its calls' timeouts, in
/// a weft run of its own and returns at once; `deliver` is called from that
/// run with the answer, whatever it is. The home's three timer-driven reads
/// (the list, the sign-ins and the name) take this shape, as the activity
/// read does, so the home's runtime never waits on the registry
/// (protocol-change/051, the addendum on the sidebar's read). The run is
/// linked to the calling process, the page's runtime, so a page that goes
/// away cancels a read still waiting; the task's last act is `deliver`, so a
/// page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.read_task(deliver, fn() { signins_read(standing, open) })
/// ```
@internal
pub fn read_task(deliver: fn(answer) -> Nil, read: fn() -> answer) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(read())
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The capability a page of `role` is handed to read the workspace's Git
/// tree: `start` for an owner's or an operator's page and none for an observer's,
/// which is the whole of who may draw the worktree's changes
/// (protocol-change/051, the addendum on the worktree read). The daemon checks
/// the page again when `start` is called (`worktree_answer`), so holding the
/// capability grants nothing once the page's standing has changed.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.worktree_capability(ui_socket.Observing, start) == None
/// ```
@internal
pub fn worktree_capability(
  role: Role,
  start: fn(fn(worktrees.Read) -> Nil) -> Nil,
) -> Option(fn(fn(worktrees.Read) -> Nil) -> Nil) {
  // This branch resolves role before the operation continues.
  case role {
    Observing -> None
    Operating | Owning -> Some(start)
  }
}

/// The capability a page of `role` is handed to ask which browser sign-ins
/// have ended: `ask` for an owner's page and none for a member's or an
/// observer's, neither of which draws a list of what the session remembers
/// (protocol-change/073). The daemon asks the registry again when `ask` runs
/// (`ended_logins`), so holding the capability judges nothing about a sign-in
/// on its own.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.logins_capability(ui_socket.Observing, ask) == None
/// ```
@internal
pub fn logins_capability(
  role: Role,
  ask: fn(List(remembered.Login), fn(List(remembered.Login)) -> Nil) -> Nil,
) -> Option(
  fn(List(remembered.Login), fn(List(remembered.Login)) -> Nil) -> Nil,
) {
  // This branch resolves role before the operation continues.
  case role {
    Observing | Operating -> None
    Owning -> Some(ask)
  }
}

/// Which of `logins` are no longer standing sign-ins of their principals, as
/// the registry reads them now.
///
/// `signins` asks the registry for a principal's active sign-ins: `None` for
/// the page's own principal `own`, and `Some(id)` for another's, which only
/// the owner may read (`manager.signins`). A login is judged ended only when
/// the registry answered for its principal and the principal's whole list of
/// active sign-ins did not hold it. A member's page cannot judge another
/// principal's login, and neither can a page whose registry read failed or
/// whose list ran past one page: those are left out, because the page words
/// only what the daemon could say. The page's own standing is checked first,
/// as every read a page makes is: one that has ended judges nothing.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.ended_logins("alice", open, signins, [remembered.Login("alice", "9c1e0f2ab3d4e5f6")])
/// ```
@internal
pub fn ended_logins(
  own: String,
  open: fn() -> Result(Int, Nil),
  signins: fn(Option(String)) -> Result(access.SigninPage, Nil),
  logins: List(remembered.Login),
) -> List(remembered.Login) {
  // This branch resolves open before the operation continues.
  case open() {
    Error(Nil) -> []
    Ok(_) -> {
      let principals =
        list.map(logins, fn(login) { login.principal }) |> list.unique
      list.flat_map(principals, fn(principal) {
        // This branch resolves principal own before the operation continues.
        let target = case principal == own {
          True -> None
          False -> Some(principal)
        }

        // This branch resolves signins target before the operation continues.
        case signins(target) {
          Ok(access.SigninPage(entries:, remainder: access.Exhausted)) -> {
            let active = list.map(entries, fn(entry) { entry.fingerprint })
            list.filter(logins, fn(login) {
              login.principal == principal
              && !list.contains(active, login.fingerprint)
            })
          }
          Ok(_) | Error(Nil) -> []
        }
      })
    }
  }
}

/// Starts the page's read of the workspace in a run of its own and returns at
/// once, so the page's runtime never waits for the observation; `deliver` is
/// called, from that run, with what `worktree_answer` returned.
///
/// The run is linked to the calling process, which is the page's runtime, so a
/// page that goes away cancels the read, and it has a deadline of its own that
/// covers the observation's execution deadline and the broker's cleanup grace.
/// A run that is cancelled or crashes delivers nothing; the page treats a read
/// that never answers as lost (`worktrees.lost_ms`) and asks again.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.worktree_task(check, access.Operator, reserve, observe, deliver)
/// ```
@internal
pub fn worktree_task(
  check: fn() -> Result(#(access.Principal, access.Authority), String),
  ceiling: access.Role,
  reserve: fn() -> Result(Nil, Nil),
  observe: fn() -> Result(wire.JsonValue, String),
  deliver: fn(worktrees.Read) -> Nil,
) -> Nil {
  reading(deliver, fn() { worktree_answer(check, ceiling, reserve, observe) })
}

/// Runs one read of the workspace in a weft run of its own that returns at
/// once, and delivers what `answer` made from that run. Both pages' reads go
/// through it, so a read of the daemon's own workspace and a read the box makes
/// for a relayed page have the same run, the same link to the page's runtime
/// and the same deadline. It is 14 s, which covers the observation's execution
/// deadline and the broker's cleanup grace (13 s together), and so the relayed
/// read's call, which waits that long (`top_relay.worktree_ms`), and its page
/// check.
fn reading(
  deliver: fn(worktrees.Read) -> Nil,
  answer: fn() -> worktrees.Read,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(answer())
        Ok(Nil)
      },
    ])
    |> weft.deadline(14_000)
    |> weft.start_witnessed
  Nil
}

/// What a page is told of its session's workspace.
///
/// The page's standing is read afresh here, with the same check the page's
/// attachment runs at every frame (`check`: its UI session still open, its
/// credential and membership still authenticating), capped by the page's
/// ceiling and by Operator (`ui_relay.capped`). Only an owner's or an operator's
/// page is shown the observation; an observer's, and any page whose check now
/// fails, is `Declined` and the observation does not run. The observation is
/// the instance's own, over its own workspace and base commit, and takes
/// nothing from the page. A credential's reads are counted together across its
/// pages (`ui_sessions.reserve_worktree_read`), so many sockets cannot spend
/// the session's helper pool on Git calls; a refused read is `Throttled`, which
/// tells the page nothing about the workspace or its standing, and the
/// observation does not run. Its failure text is never forwarded: it can carry a
/// repository's own words, so the page is told only `Unreadable`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.worktree_answer(check, access.Operator, reserve, observe)
/// ```
@internal
pub fn worktree_answer(
  check: fn() -> Result(#(access.Principal, access.Authority), String),
  ceiling: access.Role,
  reserve: fn() -> Result(Nil, Nil),
  observe: fn() -> Result(wire.JsonValue, String),
) -> worktrees.Read {
  // This branch resolves check before the operation continues.
  case check() {
    Error(_) -> worktrees.Declined
    Ok(#(_, authority)) ->
      case ui_relay.may_read_workspace(authority, ceiling) {
        False -> worktrees.Declined

        // This branch resolves reserve before the operation continues.
        True ->
          case reserve() {
            Ok(Nil) -> worktree_read(observe())
            Error(Nil) -> worktrees.Throttled
          }
      }
  }
}

/// What a relayed page is told of its session's workspace: the box's own
/// observation, which the box judged for the feed's standing, or the reason the
/// page draws none.
///
/// The page's own standing is checked first, with the check the feed client
/// runs before every poll (`open`), so a page whose UI session ended asks
/// nothing of the box and is `Declined`. The box then answers (`ask` is
/// `top_relay.worktree`): a board is read by the same decoder a local page's is,
/// so one that does not read is `Unreadable`, and a box that withholds the
/// workspace from this feed, or that does not have the revision, is `Withheld`.
/// `Withheld` is the read of a page that holds no capability, so the tab lists
/// the agent's edits exactly as it does without one and the page does not ask
/// again (`component.observed`). A refusal, a silence or a garbled answer is
/// `Unreadable` and never carries the box's words.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.relayed_worktree_answer(open, ask)
/// ```
@internal
pub fn relayed_worktree_answer(
  open: fn() -> Result(Nil, ending.Ending),
  ask: fn() -> Result(remote_feed.Observation, top_relay.Failure),
) -> worktrees.Read {
  case open() {
    Error(_) -> worktrees.Declined
    Ok(Nil) ->
      case ask() {
        Ok(remote_feed.Observed(board:)) -> worktree_read(Ok(board))
        Ok(remote_feed.Withheld)
        | Error(top_relay.Unsupported)
        | Error(top_relay.OlderBuild) -> worktrees.Withheld
        Ok(remote_feed.Unreadable)
        | Error(top_relay.NotConfigured(_))
        | Error(top_relay.Unreachable)
        | Error(top_relay.Silent)
        | Error(top_relay.Refused(_))
        | Error(top_relay.PeerChanged)
        | Error(top_relay.InvalidPeer)
        | Error(top_relay.RequestTooLarge)
        | Error(top_relay.Unreadable(_)) -> worktrees.Unreadable
      }
  }
}

/// The observation as the page holds it: the gateway's own envelope around the
/// board, so `worktree_view.decode` validates it as it validates the terminal's,
/// and anything it refuses is `Unreadable`.
fn worktree_read(observed: Result(wire.JsonValue, String)) -> worktrees.Read {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case observed {
    Ok(wire.Object(fields)) ->
      case
        worktree_view.decode(
          wire.Object([
            #("status", wire.String("ready")),
            #("request_id", wire.Int(0)),
            ..fields
          ]),
        )
      {
        Ok(worktree_view.Ready(board)) -> worktrees.Seen(board)
        Ok(worktree_view.Pending(_))
        | Ok(worktree_view.Failed(..))
        | Error(_) -> worktrees.Unreadable
      }

    Ok(_) | Error(_) -> worktrees.Unreadable
  }
}

/// The daemon's answer to an owner's page asking to invite a person to the
/// page's own session: an invitation, or the reason there is none
/// (protocol-change/051, the addendum on inviting from the session page).
///
/// It is the `sessions.invite` the control endpoint runs, through the same
/// manager dispatch and the same claim, made on the page's behalf and for its
/// own session only. Each step is the daemon's and is made afresh, with the
/// digest of the credential the page was admitted under, and nothing is taken
/// from the page but the role its button named:
///
/// 0. The asking page must still be open. A page that ended but whose socket
///    is still up invites nobody (`NotOwner`).
/// 1. The page's principal must be the daemon's owner, read from the
///    principal the router authenticated and never from the page.
/// 2. The claim's address must be known: the page was reached at a loopback
///    host, and `loom claim` accepts the address made from it.
/// 3. The credential must have an invitation left
///    (`ui_sessions.reserve_invite`), counted for the credential and not for
///    the page. A page taken by a program is held to the same count as the
///    owner's own, and opening or switching pages does not reset it.
/// 4. `manager.administer` invites a new principal into this session with a
///    claim that lives `invites.claim_ttl_ms`. It authenticates the credential
///    and the epoch a second time and needs the owner, so it is the last word
///    on who may. A refusal that made nothing gives the invitation back; an
///    unknown outcome (the registry did not answer) keeps it spent, since a
///    principal may have been made.
///
/// The principal's ID and name are the daemon's, `guest-` and eight
/// hexadecimal digits, so the page chooses neither. The claim exists in this
/// function's result and nowhere else: it is not logged, stored or put in a
/// URL, and the catalogue holds only its digest.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.invite_for(attachment, ui_sessions.Fresh, tickets, open, Ok(address), invites.Observer)
/// ```
@internal
pub fn invite_for(
  attachment: server.Attachment(instance),
  origin: ui_sessions.Origin,
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  address: Result(String, Nil),
  chosen: invites.Role,
) -> invites.Answer {
  let standing = {
    use _ <- result.try(
      mints_access(origin) |> result.replace_error(invites.NotOwner),
    )
    may_invite(open, attachment.principal, address)
  }

  // This branch resolves standing before the operation continues.
  case standing {
    Error(reason) -> invites.Declined(reason)
    Ok(address) ->
      // This branch resolves ui_sessions reserve_invite tickets attachment digest before the operation continues.
      case ui_sessions.reserve_invite(tickets, attachment.digest) {
        Error(_) -> invites.Declined(invites.TooMany)
        Ok(Nil) ->
          // This branch resolves invited attachment address chosen before the operation continues.
          case invited(attachment, address, chosen) {
            Ok(invitation) -> invites.Minted(invitation)
            Error(refusal) -> {
              give_back(tickets, attachment.digest, refusal)
              invites.Declined(reason_of(refusal))
            }
          }
      }
  }
}

/// The capability a page of `role` is handed: `ask` for an owner's page and
/// none for any other, which is the whole of who may draw and call the
/// invitation control.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.invite_capability(ui_socket.Operating, ui_sessions.Fresh, ask) == None
/// ```
@internal
pub fn invite_capability(
  role: Role,
  origin: ui_sessions.Origin,
  ask: fn(invites.Role) -> invites.Answer,
) -> Option(fn(invites.Role) -> invites.Answer) {
  // This branch resolves role mints_access origin before the operation continues.
  case role, mints_access(origin) {
    Owning, Ok(Nil) -> Some(ask)
    Owning, Error(Nil) | Observing, _ | Operating, _ -> None
  }
}

/// The first three steps of `invite_for`, which reach neither the allowance
/// nor the manager: the page must still be open, its principal must be the
/// owner, and the claim address must be known. Returns the address.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.may_invite(fn() { Ok(0) }, member, Error(Nil)) == Error(invites.NotOwner)
/// ```
@internal
pub fn may_invite(
  open: fn() -> Result(Int, Nil),
  principal: access.Principal,
  address: Result(String, Nil),
) -> Result(String, invites.Reason) {
  use _ <- result.try(open() |> result.replace_error(invites.NotOwner))
  use _ <- result.try(owner_principal(principal))
  address |> result.replace_error(invites.Unavailable)
}

// Only the daemon's owner invites. A member operator's page is refused here
// even if a message reached it.
/// Owner principal keeps this client decision explicit for its callers.
fn owner_principal(principal: access.Principal) -> Result(Nil, invites.Reason) {
  // This branch resolves principal kind before the operation continues.
  case principal.kind {
    access.OwnerPrincipal -> Ok(Nil)
    access.MemberPrincipal -> Error(invites.NotOwner)
  }
}

// Why an invitation was not made, in the daemon's own terms: the manager's
// refusal, or that no claim could be drawn.
type Refusal {
  Managed(error: manager.AdminError)
  Undrawn
}

/// The session page's invitation: the page's own session, the daemon's default
/// name.
fn invited(
  attachment: server.Attachment(instance),
  address: String,
  chosen: invites.Role,
) -> Result(invites.Invitation, Refusal) {
  invitation(
    attachment.registry,
    attachment.digest,
    attachment.epoch,
    attachment.session_id,
    address,
    chosen,
    None,
  )
}

/// The dispatch both invitations share, the session page's and the admin page's,
/// so a claim and its principal are made one way whichever asked. The claim is
/// drawn here and handed to the registry as a digest, and the token comes back
/// only in the invitation the caller shows. `named` is the inviter's suggested
/// name, which the caller has already judged, or none for the daemon's own.
fn invitation(
  registry: manager.Manager(instance),
  digest: access.Digest,
  epoch: String,
  session: String,
  address: String,
  chosen: invites.Role,
  named: Option(String),
) -> Result(invites.Invitation, Refusal) {
  use #(enrollment, claim_token) <- result.try(
    server.claim_enrollment(invites.claim_ttl_ms)
    |> result.replace_error(Undrawn),
  )
  let id =
    "guest-"
    <> {
      token.production_entropy()(4)
      |> bit_array.base16_encode
      |> string.lowercase
    }

  // This branch resolves chosen before the operation continues.
  let member = case chosen {
    invites.Observer -> access.Observer
    invites.Operator -> access.Operator
  }

  let name =
    option.lazy_unwrap(named, fn() { "Guest " <> string.drop_start(id, 6) })
  use principal <- result.map(
    manager.administer(
      registry,
      digest,
      epoch,
      manager.Invite(id, name, enrollment, session, member),
    )
    |> result.map_error(Managed),
  )
  invites.Invitation(
    principal: principal.id,
    role: chosen,
    page: browser_claim_address(address),
    command: "loom claim --addr " <> address,
    token: claim_token,
    expires_in_ms: invites.claim_ttl_ms,
  )
}

/// A refusal that made nothing gives the invitation back. The registry not
/// answering leaves an unknown outcome, in which a principal may exist, so that
/// one stays counted.
fn give_back(
  tickets: ui_sessions.Sessions,
  credential: access.Digest,
  refusal: Refusal,
) -> Nil {
  // This branch resolves refusal before the operation continues.
  case refusal {
    Managed(manager.AdminUnavailable) -> Nil
    Managed(manager.IsolationRequired)
    | Managed(manager.AdminForbidden)
    | Managed(manager.AdminStaleEpoch)
    | Managed(manager.AdminBusy)
    | Managed(manager.AdminForeignPath)
    | Managed(manager.AdminMoving(..))
    | Managed(manager.AdminMoved(..))
    | Managed(manager.AdminNotMovable(..))
    | Managed(manager.AdminFailed(..))
    | Managed(manager.AdminMetadata(..))
    | Undrawn -> ui_sessions.release_invite(tickets, credential)
  }
}

/// The fixed reason a page words for a refusal. A stale epoch, a busy session
/// and a metadata refusal are the daemon's to sort out and read alike.
fn reason_of(refusal: Refusal) -> invites.Reason {
  // This branch resolves refusal before the operation continues.
  case refusal {
    Managed(manager.IsolationRequired) -> invites.NotIsolated
    Managed(manager.AdminForbidden) -> invites.NotOwner
    Managed(manager.AdminStaleEpoch)
    | Managed(manager.AdminUnavailable)
    | Managed(manager.AdminBusy)
    | Managed(manager.AdminForeignPath)
    | Managed(manager.AdminMoving(..))
    | Managed(manager.AdminMoved(..))
    | Managed(manager.AdminNotMovable(..))
    | Managed(manager.AdminFailed(..))
    | Managed(manager.AdminMetadata(..))
    | Undrawn -> invites.Unavailable
  }
}

/// The capability to make the page's session shareable that a page of `role` is
/// handed: `ask` for an owner's page that a `loom ui` exchange opened and none
/// for any other, which is the whole of who may draw and use the control
/// (protocol-change/065, the addendum on making a session shareable). It is the
/// invitation control's rule, because the two controls sit in one region and the
/// second is the first's way out of a private session. A page a bookmark opened
/// is handed neither, since a shareable session is new access.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.shareable_capability(ui_socket.Operating, ui_sessions.Fresh, ask) == None
/// ```
@internal
pub fn shareable_capability(
  role: Role,
  origin: ui_sessions.Origin,
  ask: fn(fn(grants.Answer) -> Nil) -> Nil,
) -> Option(fn(fn(grants.Answer) -> Nil) -> Nil) {
  // This branch resolves role mints_access origin before the operation continues.
  case role, mints_access(origin) {
    Owning, Ok(Nil) -> Some(ask)
    Owning, Error(Nil) | Observing, _ | Operating, _ -> None
  }
}

/// Stops, isolates and resumes the asking page's own session for its owner, or
/// gives the reason it did not (protocol-change/065, the addendum on making a
/// session shareable). It blocks the calling process for the stop and the
/// resume, so a page never calls it directly: `shareable_task` runs it.
///
/// Each step is the daemon's and is made afresh, with the digest of the
/// credential the page was admitted under, and nothing is taken from the page:
/// the session is the attachment's.
///
/// 0. The page must not be one a bookmark opened, which cannot mint access, and
///    it must still be open and hold the owner's authority in its session: an observer-ceiling page, a member's page and a page that
///    has ended are `NotOwner`, so a page learns nothing else about its
///    standing.
/// 1. `shareable.make` authenticates the credential as the daemon's owner
///    before it stops anything, stops the session, isolates it under the
///    registry's own owner-and-epoch check, and resumes it. Its module says in
///    what state each refusal leaves the session.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.shareable_for(attachment, ui_sessions.Fresh, open)
/// ```
@internal
pub fn shareable_for(
  attachment: server.Attachment(instance),
  origin: ui_sessions.Origin,
  open: fn() -> Result(Int, Nil),
) -> grants.Answer {
  let outcome = {
    use _ <- result.try(
      mints_access(origin) |> result.replace_error(grants.NotOwner),
    )
    use _ <- result.try(open() |> result.replace_error(grants.NotOwner))

    // This branch resolves role_of attachment before the operation continues.
    use _ <- result.try(case role_of(attachment) {
      Owning -> Ok(Nil)
      Observing | Operating -> Error(grants.NotOwner)
    })

    shareable.make(
      attachment.registry,
      attachment.digest,
      attachment.epoch,
      attachment.state_root,
      attachment.session_id,
    )
    |> result.replace(grants.Changed)
    |> result.map_error(shareable_reason)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(answer) -> answer
    Error(reason) -> grants.Declined(reason)
  }
}

/// Starts `shareable_for` in a run no page owns and returns at once, so the
/// page's runtime is free while the session stops and starts; `deliver` is
/// called, from that run, with the answer.
///
/// The page is the one thing the task must outlive. Stopping the session ends
/// the page's relay and then its socket, as any stop does, and the page draws the
/// session-stopped notice it always has; a run linked to the page would end with
/// it, between the stop and the isolation. `deliver` then goes to a runtime that
/// is gone, which is harmless, and the owner reloads the page, whose own link
/// still works once the session has resumed.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.shareable_task(attachment, ui_sessions.Fresh, open, deliver)
/// ```
@internal
pub fn shareable_task(
  attachment: server.Attachment(instance),
  origin: ui_sessions.Origin,
  open: fn() -> Result(Int, Nil),
  deliver: fn(grants.Answer) -> Nil,
) -> Nil {
  detached(fn() { shareable_for(attachment, origin, open) }, deliver)
}

/// The capability to read and change the peer links of the page's session that
/// a page of `role` is handed: `ask` for an owner's page and none for any other,
/// which is the whole of who may draw and use the peer-link section
/// (protocol-change/077).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.peer_links_capability(ui_socket.Operating, ask) == None
/// ```
@internal
pub fn peer_links_capability(
  role: Role,
  ask: fn(peer_links.Request, fn(peer_links.Answer) -> Nil) -> Nil,
) -> Option(fn(peer_links.Request, fn(peer_links.Answer) -> Nil) -> Nil) {
  // This branch resolves role before the operation continues.
  case role {
    Owning -> Some(ask)
    Observing | Operating -> None
  }
}

/// Reads or changes the peer links of the page's own session for the asking
/// page's principal, or gives the reason it did not (protocol-change/077).
///
/// Every step is the daemon's and is made afresh, whatever the page showed when
/// it asked, and nothing is taken from the page but the request's strands and
/// the other session it names:
///
/// 0. The asking page must still be open (`open`). A page that ended but whose
///    socket is still up changes nothing (`NotOwner`).
/// 1. The page must have been minted to operate. An observer-ceiling page is
///    refused, whatever its principal is.
/// 2. The credential must still authenticate, and as the principal the page was
///    admitted for, and that principal must be the daemon's owner. A member's
///    credential is refused here even if a forged event reached this function.
/// 3. `client/daemon/ui_peers.run` runs the request against `session_id`, which
///    is the attachment's, with the same functions the control commands
///    `peers.inspect`, `peers.link` and `peers.unlink` use. It judges the
///    strands and the other session's identity again, resolves only running
///    sessions, and maps a refusal to a fixed reason.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.peer_links_for(standing, open, directory, session_id, peer_links.Read("main"))
/// ```
@internal
pub fn peer_links_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  directory: peers.Directory,
  session_id: String,
  request: peer_links.Request,
) -> peer_links.Answer {
  let owner = {
    use _ <- result.try(open() |> result.replace_error(Nil))
    use _ <- result.try(
      operating_ceiling(standing.ceiling) |> result.replace_error(Nil),
    )
    use principal <- result.try(
      manager.authenticate(standing.registry, standing.digest)
      |> result.replace_error(Nil),
    )

    // This branch resolves principal id standing principal principal kind before the operation continues.
    case principal.id == standing.principal, principal.kind {
      True, access.OwnerPrincipal -> Ok(Nil)
      True, access.MemberPrincipal | False, _ -> Error(Nil)
    }
  }

  // This branch resolves owner before the operation continues.
  case owner {
    Error(Nil) -> peer_links.Declined(peer_links.NotOwner)
    Ok(Nil) -> ui_peers.run(directory, session_id, request)
  }
}

/// Starts `peer_links_for` in a run of its own and returns at once, so the
/// page's runtime is free while the sessions answer; `deliver` is called, from
/// that run, with the answer, whatever it is. It is a weft run with one task,
/// linked to the calling process as `rename_task`'s is, and every call inside
/// `peer_links_for` is bounded by its own timeout.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.peer_links_task(standing, open, directory, session_id, request, deliver)
/// ```
@internal
pub fn peer_links_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  directory: peers.Directory,
  session_id: String,
  request: peer_links.Request,
  deliver: fn(peer_links.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(peer_links_for(standing, open, directory, session_id, request))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The capability to rename the page's session that a page of `role` is
/// handed: `ask` for an owner's page and none for any other, which is the whole
/// of who may draw and use the rename control (protocol-change/067).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.rename_capability(ui_socket.Operating, ask) == None
/// ```
@internal
pub fn rename_capability(
  role: Role,
  ask: fn(String, fn(renames.Answer) -> Nil) -> Nil,
) -> Option(fn(String, fn(renames.Answer) -> Nil) -> Nil) {
  // This branch resolves role before the operation continues.
  case role {
    Owning -> Some(ask)
    Observing | Operating -> None
  }
}

/// Renames `target` to `name` for the asking page's principal, or gives the
/// reason it did not (protocol-change/067). A page's own session is the one it
/// names, and the daemon reads it from the attachment and never from a frame.
///
/// Every step is the daemon's and is made afresh, with the digest of the
/// credential the page was admitted under, and nothing is taken from the page
/// but the text of the name:
///
/// 0. The asking page must still be open (`open`), as for every other action the
///    page takes. A page that ended but whose socket is still up renames
///    nothing (`NotOwner`).
/// 1. The page must have been minted to operate. An observer-ceiling page is
///    refused, whatever its principal is.
/// 2. The credential must still authenticate, and as the principal the page was
///    admitted for, and that principal must be the daemon's owner. The page's
///    own role is not read: the rename control's presence says nothing here.
/// 3. `target` must be a canonical session identity, which a forged or
///    malformed one is not (`NotOwner`, the words for every standing the page
///    cannot claim).
/// 4. The name, trimmed, must pass `catalogue.display_name`: nonblank, at most
///    256 bytes, no control, zero-width or direction-changing character
///    (`InvalidName`).
/// 5. `manager.rename` is the registry turn the control command's
///    `sessions.rename` runs: it authenticates the credential and the epoch a
///    second time, needs the owner, and writes the name and the catalogue
///    revision together. An identity the catalogue does not hold is refused
///    there (`NotOwner`), as is a stale epoch or a member.
///
/// The name an answer carries is the one the catalogue now holds. The detail of
/// any other refusal stays in the daemon.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.rename_for(standing, open, epoch, session_id, "review auth")
/// ```
@internal
pub fn rename_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  target: String,
  name: String,
) -> renames.Answer {
  let outcome = {
    use _ <- result.try(open() |> result.replace_error(renames.NotOwner))
    use _ <- result.try(
      operating_ceiling(standing.ceiling)
      |> result.replace_error(renames.NotOwner),
    )
    use principal <- result.try(
      manager.authenticate(standing.registry, standing.digest)
      |> result.replace_error(renames.NotOwner),
    )

    // The owner check rejects unauthorized rename attempts before mutation.
    use _ <- result.try(
      // This branch resolves principal id standing principal principal kind before the operation continues.
      case principal.id == standing.principal, principal.kind {
        True, access.OwnerPrincipal -> Ok(Nil)
        True, access.MemberPrincipal | False, _ -> Error(renames.NotOwner)
      },
    )

    use _ <- result.try(
      ids.parse_session_id(target) |> result.replace_error(renames.NotOwner),
    )
    let name = string.trim(name)
    use _ <- result.try(
      catalogue.display_name(name) |> result.replace_error(renames.InvalidName),
    )

    // Confirm request ownership before any rename mutation is permitted.
    use view <- result.map(
      manager.rename(standing.registry, standing.digest, epoch, target, name)
      |> result.map_error(rename_refusal),
    )
    view.registration.name
  }

  // This branch resolves outcome before the operation continues.

  // Confirm request ownership before any rename mutation is permitted.
  case outcome {
    Ok(stored) -> renames.Renamed(stored)
    Error(reason) -> renames.Declined(reason)
  }
}

/// The fixed reason for a refusal of the registry's rename. A principal that is
/// not the owner, a stale epoch and a session the catalogue does not hold read
/// alike, so a page learns nothing about which; a name the catalogue itself
/// refused is a bad name, and anything else is the daemon's to sort out.
fn rename_refusal(error: manager.AdminError) -> renames.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminForbidden
    | manager.AdminStaleEpoch
    | manager.AdminMetadata(catalogue.Missing) -> renames.NotOwner
    manager.AdminMetadata(catalogue.Invalid(_)) -> renames.InvalidName
    manager.AdminMetadata(catalogue.Unsupported)
    | manager.AdminMetadata(catalogue.Conflict)
    | manager.AdminMetadata(catalogue.Database(_))
    | manager.IsolationRequired
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> renames.Unavailable
  }
}

/// Starts `rename_for` in a run of its own and returns at once, so the page's
/// runtime is free while the registry answers; `deliver` is called, from that
/// run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `resume_task`'s is: a page that goes away cancels it,
/// and a rename the registry has already begun finishes on the registry's own
/// turn. Every step of `rename_for` is bounded by its own call timeouts, so the
/// task always answers within seconds and needs no deadline of its own. Its last
/// act is `deliver`, so a page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.rename_task(standing, open, epoch, session_id, "review auth", deliver)
/// ```
@internal
pub fn rename_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  target: String,
  name: String,
  deliver: fn(renames.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(rename_for(standing, open, epoch, target, name))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// How long a stop waits for the session to leave the registry before it
/// answers, in milliseconds. The registry begins a stop without waiting for the
/// drain, so the answer would otherwise come before the session is saved and the
/// page's next read would still list it running. A drain that takes longer is
/// not a failure: the stop has begun, the session leaves at its own pace, and
/// the page's own timer reads it as saved.
const stop_wait_ms = 5000

/// Stops, archives or deletes `target` for the asking home or session page's owner, or gives the
/// reason it did not (protocol-change/065, the addendum on session actions). The
/// session is named by the page's row and the daemon decides everything else,
/// each step made afresh with the digest of the credential the page was
/// admitted under:
///
/// 0. The page must have been opened by a fresh `loom ui` exchange
///    (`fresh_home`), and must still be open and minted to operate, with a
///    credential that still authenticates as the daemon's owner
///    (`owner_operating`). One refusal, `NotOwner`, for each, so a page learns
///    nothing about which.
/// 1. `target` must be a canonical session identity.
/// 2. A stop is `manager.stop_session`, which the control command's
///    `sessions.stop` runs after its own owner check, and then waits for the
///    registry to report the session saved (`stop_wait_ms`). An archive is
///    `manager.set_visibility` and a delete is `manager.delete_session`, which
///    authenticate the credential and the epoch a second time in the registry's
///    own turn, need the owner, and refuse a session a process still holds
///    (`Running`). The page offers neither on a running row, and the registry
///    does not rely on that.
///
/// 3. Move reads first. `Destinations` is `moves.candidates`, the deployment
///    read judged by `deployment.candidates`, and changes nothing. `Move` is
///    `moves.begin`, which is the control command `sessions.move`'s own
///    function (`server.move_session`): it refuses a destination the daemon
///    does not list and a session that cannot move, whatever the page offered.
///    It does not judge eligibility again.
///
/// The detail of every other refusal stays in the daemon.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.manage_for(standing, open, epoch, sessions, server.no_moves(), actions.Archive, session_id)
/// ```
@internal
pub fn manage_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  sessions_directory: String,
  moves: server.Moves,
  action: actions.Action,
  target: String,
) -> actions.Answer {
  let outcome = {
    use _ <- result.try(
      fresh_home(standing.reach, standing.origin)
      |> result.replace_error(actions.NotOwner),
    )
    use _ <- result.try(
      owner_operating(standing, open) |> result.replace_error(actions.NotOwner),
    )
    use _ <- result.try(
      ids.parse_session_id(target) |> result.replace_error(actions.NotOwner),
    )

    // This branch resolves action before the operation continues.
    case action {
      // Move reads before it asks. Which orchestrators could take the session
      // is a read of the deployment and changes nothing; the move itself is the
      // control command's own function, which refuses a destination the daemon
      // does not list, whatever the page offered. It does not judge
      // eligibility again: a destination that stopped qualifying since the
      // read is accepted, and the move stalls and retries.
      actions.Destinations ->
        moves.candidates(target)
        |> result.map(actions.Heard)
        |> result.map_error(move_refusal)
      actions.Move(to:) ->
        moves.begin(epoch, target, to)
        |> result.replace(actions.Done(action))
        |> result.map_error(move_refusal)
      actions.Stop ->
        stop_for(standing, target)
        |> result.replace(actions.Done(action))
      actions.Archive ->
        archive_for(standing, epoch, target)
        |> result.replace(actions.Done(action))

      // The sidebar's one action on a running row. The stop returns once the
      // registry reports the session saved, or when its wait ends, and the
      // archive follows in this task. A session that outlasted the wait is
      // still held, so the registry refuses the archive as busy and the page
      // says the session is still running: the stop was made and the owner may
      // ask again.
      actions.StopArchive -> {
        use _ <- result.try(stop_for(standing, target))
        archive_for(standing, epoch, target)
        |> result.replace(actions.Done(action))
      }
      actions.Delete ->
        manager.delete_session(
          standing.registry,
          standing.digest,
          epoch,
          target,
          sessions_directory,
        )
        |> result.replace(actions.Done(action))
        |> result.map_error(action_refusal)
    }
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(answer) -> answer
    Error(reason) -> actions.Declined(reason)
  }
}

/// The fixed reason for a refused move. An owner check the registry repeated is
/// the page's `NotOwner`; a registry that did not answer is `Unavailable`; every
/// other refusal says the session cannot move now, since the page's one
/// sentence for it is all the owner can act on.
fn move_refusal(refusal: server.MoveRefusal) -> actions.Reason {
  // This branch resolves refusal before the operation continues.
  case refusal {
    server.Declined(manager.AdminForbidden)
    | server.Declined(manager.AdminStaleEpoch)
    | server.Unreadable(manager.Catalogue(catalogue.Missing)) ->
      actions.NotOwner
    server.Unanswered
    | server.Declined(manager.AdminUnavailable)
    | server.Declined(manager.AdminFailed(..)) -> actions.Unavailable
    server.UnknownDestination
    | server.Declined(manager.IsolationRequired)
    | server.Declined(manager.AdminForeignPath)
    | server.Declined(manager.AdminBusy)
    | server.Declined(manager.AdminMoving(..))
    | server.Declined(manager.AdminMoved(..))
    | server.Declined(manager.AdminNotMovable(..))
    | server.Declined(manager.AdminMetadata(..))
    | server.NotAMember
    | server.NotMoving
    | server.Unreadable(..) -> actions.NotMovable
  }
}

/// Hides the session from the lists, keeping everything it holds. The registry
/// authenticates the credential and the epoch in its own turn, needs the owner,
/// and refuses a session a process still holds.
fn archive_for(
  standing: Standing(instance),
  epoch: String,
  target: String,
) -> Result(Nil, actions.Reason) {
  manager.set_visibility(
    standing.registry,
    standing.digest,
    epoch,
    target,
    catalogue.Archived,
  )
  |> result.replace(Nil)
  |> result.map_error(action_refusal)
}

/// Begins the stop and waits, within `stop_wait_ms`, for the registry to report
/// the session saved. A drain that outlasts the wait is still a stop that was
/// made. A session the registry holds as recovering is not one a stop can end.
fn stop_for(
  standing: Standing(instance),
  target: String,
) -> Result(Nil, actions.Reason) {
  let registry = standing.registry

  // The line names the page's principal, so a stop that nobody remembers
  // making can be attributed afterwards. It is an identifier the catalogue
  // minted and carries no authority.
  log.info(log.erlang(threshold: level.Info), "daemon.session_stop", [
    field.ident("principal", standing.principal),
    field.ident("session", target),
    field.ident("via", "page"),
  ])
  use status <- result.try(
    manager.stop_session(registry, target)
    |> result.map_error(fn(error) {
      // This branch resolves error before the operation continues.
      case error {
        manager.Catalogue(catalogue.Missing) -> actions.NotOwner
        manager.Catalogue(_)
        | manager.NotInitialized
        | manager.SessionArchived
        | manager.Capacity
        | manager.Unavailable
        | manager.StaleOperation
        | manager.StartFailed(_)
        | manager.Preparation(_)
        | manager.SessionMoving(..)
        | manager.SessionMoved(..)
        | manager.SessionDeleting -> actions.Unavailable
      }
    }),
  )

  // This branch resolves status before the operation continues.
  case status {
    manager.Saved | manager.Reserved | manager.FailedStart(..) -> Ok(Nil)
    manager.Stopping(_) ->
      // This branch resolves drained registry target before the operation continues.
      case drained(registry, target) {
        poll.Failed(reason) -> Error(reason)
        poll.Answered(Nil) | poll.Expired -> Ok(Nil)
      }

    manager.Resident(_) | manager.Opening(_) | manager.RecoveryBlocked(_) ->
      Error(actions.Unavailable)
  }
}

/// Looks at the session until the registry holds nothing for it.
///
/// `stop_session` marks the slot closing in the turn that answers it, and a
/// closing slot never reopens, so a session seen opening or resident here is a
/// new incarnation somebody resumed after the drain. The stop that was asked
/// for has completed and is reported done; waiting on would only run out the
/// clock. The resumed session is another person's change, and an archive or
/// delete of it meets the registry's own busy check.
fn drained(
  registry: manager.Manager(instance),
  target: String,
) -> poll.Outcome(Nil, actions.Reason) {
  poll.until(within: stop_wait_ms, every: 100, attempt: fn() {
    // This branch resolves manager get registry target before the operation continues.
    case manager.get(registry, target) {
      Error(_) -> poll.Fail(actions.Unavailable)
      Ok(view) ->
        // This branch resolves view status before the operation continues.
        case view.status {
          manager.Saved | manager.Reserved | manager.FailedStart(..) ->
            poll.Done(Nil)
          manager.Resident(_) | manager.Opening(_) -> poll.Done(Nil)
          manager.Stopping(_) -> poll.Retry
          manager.RecoveryBlocked(_) -> poll.Fail(actions.Unavailable)
        }
    }
  })
}

/// The fixed reason for a refusal of the registry's archive or delete. A
/// principal that is not the owner, a stale epoch and a session the catalogue
/// does not hold read alike, so a page learns nothing about which; a session a
/// process holds is the one reason a person can act on.
fn action_refusal(error: manager.AdminError) -> actions.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminForbidden
    | manager.AdminStaleEpoch
    | manager.AdminMetadata(catalogue.Missing) -> actions.NotOwner
    manager.AdminBusy -> actions.Running
    manager.AdminMetadata(catalogue.Invalid(_))
    | manager.AdminMetadata(catalogue.Unsupported)
    | manager.AdminMetadata(catalogue.Conflict)
    | manager.AdminMetadata(catalogue.Database(_))
    | manager.IsolationRequired
    | manager.AdminUnavailable
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> actions.Unavailable
  }
}

/// Starts `manage_for` in a run of its own and returns at once, so the page's
/// runtime is free while the registry answers, and a stop is free to wait for a
/// drain; `deliver` is called, from that run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `rename_task`'s is: a page that goes away cancels it,
/// and a change the registry has already begun finishes on the registry's own
/// turn. Every step is bounded by its own call timeouts and the stop's wait is
/// bounded by `stop_wait_ms`, so the task always answers within seconds and needs
/// no deadline of its own. Its last act is `deliver`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.manage_task(standing, open, epoch, sessions, actions.Stop, session_id, deliver)
/// ```
@internal
pub fn manage_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  sessions_directory: String,
  moves: server.Moves,
  action: actions.Action,
  target: String,
  deliver: fn(actions.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(manage_for(
          standing,
          open,
          epoch,
          sessions_directory,
          moves,
          action,
          target,
        ))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The capability to rename the page's own principal that a home page minted
/// with `ceiling` is handed: `ask` on a page minted to operate, whoever its
/// principal is, and none on a read-only link (protocol-change/065, the tenth
/// pull request). A member renames itself and the owner renames itself, so the
/// principal does not decide it. The daemon checks the ceiling and the credential
/// again when the request runs (`rename_self_for`).
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_rename_self_capability(access.Observer, ask) == None
/// ```
@internal
pub fn home_rename_self_capability(
  ceiling: access.Role,
  ask: fn(String, fn(names.Answer) -> Nil) -> Nil,
) -> Option(fn(String, fn(names.Answer) -> Nil) -> Nil) {
  // This branch resolves ceiling before the operation continues.
  case ceiling {
    access.Operator -> Some(ask)
    access.Observer -> None
  }
}

/// The page's principal's display name as the catalogue holds it now, read with
/// the page's own credential, or `None` when the page has ended or the registry
/// did not answer. The registry authenticates the credential again, so a page
/// whose credential was revoked reads nothing; the sessions read is what ends it.
/// The home asks with every list, so a name the owner changed from the admin page
/// reaches an open home at its next read.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.name_read(standing, open)
/// ```
@internal
pub fn name_read(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Option(String) {
  // This branch resolves open before the operation continues.
  case open() {
    Error(Nil) -> None
    Ok(_) ->
      // This branch resolves manager authenticate standing registry standing digest before the operation continues.
      case manager.authenticate(standing.registry, standing.digest) {
        Ok(principal) if principal.id == standing.principal ->
          Some(principal.display_name)
        Ok(_) | Error(_) -> None
      }
  }
}

/// Renames the asking page's own principal to `name`, or gives the reason it did
/// not (protocol-change/065, the tenth pull request). The page sends the text of
/// the name and nothing else: whose name it is, is the page's principal, which
/// the daemon reads from the grant it holds and never from a frame.
///
/// Every step is the daemon's and is made afresh, with the digest of the
/// credential the page was admitted under:
///
/// 0. The asking page must still be open (`open`). A page that ended but whose
///    socket is still up renames nothing (`NotAllowed`).
/// 1. The page must have been minted to operate. A read-only page is refused,
///    whoever its principal is.
/// 2. `manager.rename_principal` is the registry turn the control command's
///    `principals.rename` runs, with no principal named: it authenticates the
///    credential and the epoch in the same dispatch as the write, so a revoked
///    credential and a stale epoch are `NotAllowed`, and the credential's own
///    principal is the one renamed. The credential must also still authenticate
///    as the principal the page was admitted for.
/// 3. The name is trimmed and judged there by the rule a claim's chosen name is
///    held to (`storage/access.rename`): nonblank, at most 256 bytes, no control,
///    zero-width or direction-changing character (`InvalidName`).
///
/// The name an answer carries is the one the catalogue now holds. An origin
/// already admitted keeps the name it was admitted under.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.rename_self_for(standing, open, epoch, "Alex")
/// ```
@internal
pub fn rename_self_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  name: String,
) -> names.Answer {
  let outcome = {
    use _ <- result.try(open() |> result.replace_error(names.NotAllowed))
    use _ <- result.try(
      operating_ceiling(standing.ceiling)
      |> result.replace_error(names.NotAllowed),
    )
    use principal <- result.try(
      manager.authenticate(standing.registry, standing.digest)
      |> result.replace_error(names.NotAllowed),
    )

    // This branch resolves principal id standing principal before the operation continues.
    use _ <- result.try(case principal.id == standing.principal {
      True -> Ok(Nil)
      False -> Error(names.NotAllowed)
    })

    use renamed <- result.map(
      manager.rename_principal(
        standing.registry,
        standing.digest,
        epoch,
        None,
        name,
      )
      |> result.map_error(name_refusal),
    )
    renamed.display_name
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(stored) -> names.Renamed(stored)
    Error(reason) -> names.Declined(reason)
  }
}

/// The fixed reason for a refusal of the registry's rename of a principal. A
/// credential that no longer authenticates, a stale epoch, a principal the
/// catalogue does not hold and a member naming another read alike, so a page
/// learns nothing about which; a name the catalogue itself refused is a bad name,
/// and anything else is the daemon's to sort out.
fn name_refusal(error: manager.AdminError) -> names.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminForbidden
    | manager.AdminStaleEpoch
    | manager.AdminMetadata(catalogue.Missing) -> names.NotAllowed
    manager.AdminMetadata(catalogue.Invalid(_)) -> names.InvalidName
    manager.AdminMetadata(catalogue.Unsupported)
    | manager.AdminMetadata(catalogue.Conflict)
    | manager.AdminMetadata(catalogue.Database(_))
    | manager.IsolationRequired
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> names.Unavailable
  }
}

/// Starts `rename_self_for` in a run of its own and returns at once, so the
/// page's runtime is free while the registry answers; `deliver` is called, from
/// that run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `rename_task`'s is: a page that goes away cancels it,
/// and a rename the registry has already begun finishes on the registry's own
/// turn. Every step of `rename_self_for` is bounded by its own call timeouts, so
/// the task always answers within seconds and needs no deadline of its own. Its
/// last act is `deliver`, so a page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.rename_self_task(standing, open, epoch, "Alex", deliver)
/// ```
@internal
pub fn rename_self_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  epoch: String,
  name: String,
  deliver: fn(names.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(rename_self_for(standing, open, epoch, name))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The capability to open the admin page that a home page minted for
/// `principal` with `ceiling` and `reach` is handed: `ask` for the daemon's
/// owner on a page minted to operate and opened by a fresh `loom ui` exchange,
/// and none for any other (protocol-change/065, the fifth pull request). The
/// daemon checks all of it again when the request runs (`admin_ticket_for`).
///
/// The origin rule is `fresh_home` and nothing else reads it, so a home the
/// bookmark resumed is refused in one place.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.home_admin_capability(member, access.Operator, ui_sessions.Workspace, ui_sessions.Fresh, ask) == None
/// ```
@internal
pub fn home_admin_capability(
  principal: access.Principal,
  ceiling: access.Role,
  reach: ui_sessions.Reach,
  origin: ui_sessions.Origin,
  ask: fn(fn(sessions.Answer) -> Nil) -> Nil,
) -> Option(fn(fn(sessions.Answer) -> Nil) -> Nil) {
  // This branch resolves principal kind ceiling fresh_home reach origin before the operation continues.
  case principal.kind, ceiling, fresh_home(reach, origin) {
    access.OwnerPrincipal, access.Operator, Ok(Nil) -> Some(ask)
    access.OwnerPrincipal, access.Operator, Error(Nil)
    | access.OwnerPrincipal, access.Observer, _
    | access.MemberPrincipal, access.Operator, _
    | access.MemberPrincipal, access.Observer, _
    -> None
  }
}

/// Whether a home page was opened by a fresh `loom ui` exchange, which is the
/// only home an admin page may be opened from (protocol-change/065, the fifth
/// pull request; the design note's section 4.3, ruled by the owner on
/// 2026-10-04). It is the one place the rule is judged: the capability and the
/// ticket both ask it.
///
/// A fresh step is what bounds the admin page's fifteen minutes. A page that a
/// bookmark could mint again would bound nothing against a stolen login, so the
/// owner runs `loom ui` on the day they administer. A home is fresh when it is
/// a home (the `Workspace` reach) and a `loom ui` exchange or a device link
/// opened it, not the bookmark's resume (`Origin`, protocol-change/065, the
/// eighth pull request). The origin travels on every ticket a page mints, so a
/// chain that began at a resumed home is never fresh.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.fresh_home(ui_sessions.Workspace, ui_sessions.Fresh) == Ok(Nil)
/// ```
@internal
pub fn fresh_home(
  reach: ui_sessions.Reach,
  origin: ui_sessions.Origin,
) -> Result(Nil, Nil) {
  // This branch resolves reach origin before the operation continues.
  case reach, origin {
    ui_sessions.Workspace, ui_sessions.Fresh -> Ok(Nil)
    ui_sessions.Workspace, ui_sessions.Resumed | ui_sessions.OneSession, _ ->
      Error(Nil)
  }
}

/// A ticket for an admin page of the asking home's owner, or the reason there is
/// none (protocol-change/065, the fifth pull request).
///
/// Each step is the daemon's own and is made afresh, with the digest of the
/// credential the page was admitted under, and none is taken from the page:
///
/// 0. The asking home must still be open: `open` answers its deadline while its
///    UI session is live and unreplaced. The deadline goes on the ticket
///    (`ui_sessions.mint_before`), so the admin page ends at the earlier of this
///    home's end and fifteen minutes from its own exchange, and a chain home,
///    admin, never outlives the home it began from.
/// 1. The home must have been minted to operate, and must be a fresh one
///    (`fresh_home`).
/// 2. The credential must still authenticate, as the principal the home was
///    admitted for, and that principal must be the daemon's owner.
/// 3. The ticket carries the home's own credential, principal and ceiling, so an
///    admin page can do no more than the home that asked. Its reach is
///    `Workspace`, and a ticket redeems only at the admin exchange.
///
/// Every refusal is `NoAdmin`, whose words do not say which step failed.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_ticket_for(standing, tickets, open)
/// ```
@internal
pub fn admin_ticket_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
) -> sessions.Answer {
  let outcome = {
    use _ <- result.try(
      fresh_home(standing.reach, standing.origin)
      |> result.replace_error(sessions.NoAdmin),
    )
    use until <- result.try(
      owner_operating(standing, open) |> result.replace_error(sessions.NoAdmin),
    )
    ui_sessions.mint_in(
      tickets,
      ui_sessions.Grant(
        scope: ui_sessions.Admin,
        credential: standing.digest,
        principal: standing.principal,
        ceiling: standing.ceiling,
        reach: ui_sessions.Workspace,
        origin: ui_sessions.Fresh,
        remember: ui_sessions.Forgotten,
      ),
      until,
      standing.login,
    )
    |> result.replace_error(sessions.NoAdmin)
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(issued) -> sessions.Ticketed(page.admin_exchange_path(issued.ticket))
    Error(reason) -> sessions.Declined(reason)
  }
}

/// The steps an admin ticket and every admin change begin with: the asking page
/// is open (its deadline is the answer), was minted to operate, and its credential
/// still authenticates as the principal it was admitted for, who is the daemon's
/// owner. A member's page is refused here even if a message reached it.
fn owner_operating(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Result(Int, Nil) {
  use until <- result.try(open())
  use _ <- result.try(
    operating_ceiling(standing.ceiling) |> result.replace_error(Nil),
  )
  use principal <- result.try(
    manager.authenticate(standing.registry, standing.digest)
    |> result.replace_error(Nil),
  )

  // This branch resolves principal id standing principal principal kind before the operation continues.
  case principal.id == standing.principal, principal.kind {
    True, access.OwnerPrincipal -> Ok(until)
    True, access.MemberPrincipal | False, _ -> Error(Nil)
  }
}

/// Starts `admin_ticket_for` in a run of its own and returns at once, so the
/// page's runtime is free while the registry authenticates; `deliver` is
/// called, from that run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `resume_task`'s is: a page that goes away cancels it.
/// Every step of `admin_ticket_for` is bounded by its own call timeouts, so the
/// task always answers within seconds and needs no deadline of its own. Its last
/// act is `deliver`, so a page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_ticket_task(standing, tickets, open, deliver)
/// ```
@internal
pub fn admin_ticket_task(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  deliver: fn(sessions.Answer) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(admin_ticket_for(standing, tickets, open))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// Upgrades one checked admin request to the admin component's socket
/// (protocol-change/065, the fifth pull request).
///
/// The admin page is bound to no session, so there is no relay, no lane and no
/// gateway: the socket starts `web_view/admin`, which asks the daemon for the
/// catalogue when it opens and on a timer, and for the owner's changes when a
/// button is pressed, each in a task of its own. The permit is an observer's,
/// whose frame limit is the one this socket takes: the page sends clicks and one
/// small form, and `admin_accepts` admits nothing else.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.upgrade_admin(root, request, attachment, tickets, open, access.Operator)
/// ```
pub fn upgrade_admin(
  daemon: root.Root(instance),
  request: Request(mist.Connection),
  attachment: server.AdminAttachment(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  ceiling: access.Role,
) -> Response(mist.ResponseData) {
  let settled = process.new_subject()
  let limit = root.message_limit(root.Observer)
  let standing = admin_standing(attachment, ceiling)

  // The address a claim's command names is the one the page was reached at, as
  // the session page's invitation makes it.
  let address = claim_address(request)
  websocket(request, limit, settled, fn(signals) {
    admit_admin(
      daemon,
      attachment,
      standing,
      tickets,
      open,
      address,
      signals,
      settled,
    )
  })
}

/// The browser messages an admin page takes: Lustre's `EventFired` for a `click`
/// or a `submit`, alone or batched, at a path beneath `admin.body_path`, where
/// every control of the page is, and nothing else. Every other frame is dropped
/// before it costs the component a render, a batch with one of them included.
///
/// Each handler names the principal or the session the server drew, and the
/// invitation form's fields are judged by the page's own decoder, so the frame
/// chooses only among the controls that were drawn. The path and the separator
/// are exact, so a path that merely begins with the same digits is not admitted,
/// and the top bar, which holds no handler on this page, is not either. The daemon
/// checks the page, the credential and the owner again for every change
/// (`admin_for`), whatever frame reached it.
///
/// ## Examples
///
/// ```gleam
/// assert !ui_socket.admin_accepts("{\"kind\":1,\"name\":\"click\",\"path\":\"0\\t0\\t5\"}")
/// ```
pub fn admin_accepts(frame: String) -> Bool {
  // This branch resolves json parse frame admin_event before the operation continues.
  case json.parse(frame, admin_event()) {
    Ok(accepted) -> accepted
    Error(_) -> False
  }
}

/// Decodes admin management events submitted through the administrative socket.
fn admin_event() -> decode.Decoder(Bool) {
  use kind <- decode.field("kind", decode.int)

  // This branch resolves kind before the operation continues.
  case kind {
    1 -> {
      use name <- decode.field("name", decode.string)
      use path <- decode.field("path", decode.string)
      decode.success(
        { name == "click" || name == "submit" }
        && string.starts_with(path, admin.body_path <> "\t")
        || name == "click"
        && string.starts_with(path, admin.sidebar_path <> "\t"),
      )
    }
    3 -> {
      use messages <- decode.field(
        "messages",
        decode.list(decode.recursive(fn() { admin_event() })),
      )
      decode.success(messages != [] && list.all(messages, fn(ok) { ok }))
    }
    _ -> decode.success(False)
  }
}

/// What an admin page asks the daemon with: the registry, the credential it was
/// admitted under, its principal and the ceiling it was minted with. Its reach is
/// `Workspace` and its origin `Fresh`, which only the tickets a page mints read,
/// and the admin page mints none; the login it was opened from is the one its
/// sign-in rows mark as this browser.
///
/// `Fresh` is written here and not read from the page, and that is sound only
/// because `admin_ticket_for` mints an admin ticket from nothing but a `Fresh`
/// home (`fresh_home`), and the admin socket mints no tickets of any scope. If an
/// admin page ever minted one, its origin would have to travel on the grant as
/// the home's does.
fn admin_standing(
  attachment: server.AdminAttachment(instance),
  ceiling: access.Role,
) -> Standing(instance) {
  Standing(
    registry: attachment.registry,
    digest: attachment.digest,
    principal: attachment.principal.id,
    ceiling:,
    reach: ui_sessions.Workspace,
    origin: ui_sessions.Fresh,
    login: attachment.login,
  )
}

/// Takes the permit in the socket's first handler turn, as `admit_home` does, and
/// then starts the admin component with its two requests as closures over the
/// attachment: each starts the daemon's task and returns at once.
fn admit_admin(
  daemon: root.Root(instance),
  attachment: server.AdminAttachment(instance),
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  address: Result(String, Nil),
  signals: process.Subject(Signal),
  settled: process.Subject(Nil),
) -> mist.Next(Phase, Signal) {
  let transferred = root.transfer(daemon, attachment.permit, within: 1000)
  process.send(settled, Nil)

  // A change needs only the epoch of the attachment, since the registry and the
  // credential it asks with are the standing's, so its closure keeps that.
  let epoch = attachment.epoch

  // The two machine reads are the daemon's own closures, projected here so the
  // page's closures keep only them and not the whole attachment.
  let read_deployment = attachment.deployment
  let read_elsewhere = attachment.elsewhere

  // The page's end, read once as the page opens: the live UI session's deadline,
  // which already is the earlier of the home's end and fifteen minutes from the
  // exchange (`ui_sessions.mint_before`). The table answers it on its own
  // monotonic clock, whose zero is arbitrary, so it is carried to the wall clock
  // the page's reads are counted in as how far it is from the monotonic clock
  // now, added to the wall clock now (`ui_sessions` does the same for an
  // allowance). That is correct because `daemon/main` injects the same
  // `bootstrap.monotonic_time_ms` as the table's `now`, and the arithmetic is
  // `ui_sessions.frees_at`'s. A page that is not open at this instant has no deadline to show,
  // and its first read ends it.
  let wall = bootstrap.system_time_ms()

  // This branch resolves open before the operation continues.
  let ends_at = case open() {
    Ok(until) -> wall + { until - bootstrap.monotonic_time_ms() }
    Error(Nil) -> wall
  }

  let start =
    admin.Start(
      name: attachment.principal.display_name,
      refresh_ms: admin.refresh_ms,
      read: fn(chosen, deliver) {
        admin_read_task(attachment, open, chosen, deliver, fn(reason) {
          process.send(signals, Ended(reason))
        })
      },
      act: admin_act_for(
        standing,
        tickets,
        open,
        epoch,
        attachment.state_root,
        address,
        attachment.abandon,
      ),
      now: bootstrap.system_time_ms,
      login: option.map(attachment.login, fn(issuer) { issuer.fingerprint }),
      ends_at:,
      machine: attachment.machine,
      activity: home_activity(attachment.activity),
      deployment: fn(node, deliver) {
        admin_deployment_task(standing, open, read_deployment, node, deliver)
      },
      elsewhere: fn(deliver) {
        admin_elsewhere_task(standing, open, read_elsewhere, deliver)
      },
    )

  // This branch resolves transferred before the operation continues.
  let started = case transferred {
    Error(reason) -> {
      upgrade_log.closed_early(upgrade_log.Page, "transfer", reason)
      Error(Nil)
    }
    Ok(Nil) ->
      launch(admin.app(), start, admin_accepts)
      |> result.map_error(fn(_) {
        upgrade_log.closed_early(
          upgrade_log.Page,
          "start_page",
          "the component did not start",
        )
      })
  }

  // This branch resolves started before the operation continues.
  case started {
    // The permit transfer was slow or the component's start ran over its
    // budget: the close is one the client runtime retries.
    Error(Nil) -> closing(ending.close(ending.DaemonNotReady))
    Ok(#(_, page)) -> serving(page, signals)
  }
}

/// What the admin page reads of the catalogue, as the page's principal with the
/// digest of the credential the page was admitted under: who exists and what
/// each can authenticate with, the owner's sessions, and, when the owner has
/// chosen one, that session's members. Every row is a catalogue field. A claim
/// is not among them, because the catalogue holds only its digest.
///
/// The read is the page's frame check as well, as the home's is. A page whose UI
/// session has ended, or whose credential no longer authenticates as the owner,
/// is not read anything: the answer is `Closed`, and `ended` tells the socket,
/// which closes after the component has drawn why. A registry that does not
/// answer is `Unread`, which keeps the page's last snapshot and ends nothing,
/// since a slow registry is no reason to sign the owner out.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_reading(attachment, open, None, ended)
/// ```
@internal
pub fn admin_reading(
  attachment: server.AdminAttachment(instance),
  open: fn() -> Result(Int, Nil),
  chosen: Option(String),
  ended: fn(ending.Ending) -> Nil,
) -> grants.Reading {
  // This branch resolves admin_snapshot attachment open chosen before the operation continues.
  case admin_snapshot(attachment, open, chosen) {
    Ok(snapshot) -> grants.Read(snapshot)
    Error(Unreadable) -> grants.Unread
    Error(Gone(reason)) -> {
      ended(reason)
      grants.Closed(reason)
    }
  }
}

/// The three reads of a snapshot, each made afresh: the page is live, the
/// principals with their credential state, the owner's sessions, and the chosen
/// session's members. A credential that no longer authenticates as the owner is
/// the registry's own refusal on the first read.
fn admin_snapshot(
  attachment: server.AdminAttachment(instance),
  open: fn() -> Result(Int, Nil),
  chosen: Option(String),
) -> Result(grants.Snapshot, Failure) {
  use _ <- result.try(open() |> result.replace_error(Gone(ending.PageEnded)))
  use people <- result.try(
    manager.principal_page(
      attachment.registry,
      attachment.digest,
      after: "",
      now_ms: bootstrap.system_time_ms(),
    )
    |> result.map_error(admin_failure),
  )
  use #(_, views) <- result.try(
    manager.authorized_page(attachment.registry, attachment.digest, after: "")
    |> result.map_error(authentication_failure),
  )
  use selection <- result.try(chosen_members(attachment, chosen))
  use logins <- result.try(admin_logins(attachment, people.entries))
  let listed = list.take(views, sessions.listed_limit)
  let #(entries, shown) = admin_rows(attachment.registry, listed)

  // This branch resolves the input state before the operation continues.
  use summaries <- result.map(admin_summaries(attachment, shown))
  grants.Snapshot(
    principals: owner_first(list.map(people.entries, listed_principal)),
    more_principals: more_of(people.remainder),
    sessions: entries,
    selection:,
    logins:,
    summaries:,
  )
}

// The most principals whose sign-ins one read lists. A principal beyond them
// still shows its count, and the terminal's `loom access signins` lists any.
const admin_logins_principals = 20

/// The sign-ins of each principal that holds any, the first few of at most
/// `admin_logins_principals` of them, each read as the page's owner with the
/// registry's own `signins` (which authenticates the credential and names the
/// principal again). A principal whose read fails fails the snapshot: the
/// registry's refusal ends the page or leaves the last snapshot, as `admin_failure`
/// words it, and no principal is shown without its rows.
fn admin_logins(
  attachment: server.AdminAttachment(instance),
  rows: List(access.Listing),
) -> Result(List(grants.Logins), Failure) {
  list.filter(rows, fn(row) { row.logins > 0 })
  |> list.take(admin_logins_principals)
  |> list.try_map(fn(row) {
    case
      manager.signins(
        attachment.registry,
        attachment.digest,
        Some(row.principal.id),
        after: "",
        now_ms: bootstrap.system_time_ms(),
      )
    {
      Ok(#(_, page)) ->
        Ok(grants.Logins(
          principal: row.principal.id,
          count: row.logins,
          shown: list.map(
            list.take(page.entries, grants.signins_shown),
            listed_signin,
          ),
        ))
      Error(error) -> Error(admin_failure(error))
    }
  })
}

/// One summary for each listed session: how many people hold it and whether it
/// may be shared, read with the same registry call that reads the chosen
/// session's members, as the page's owner (protocol-change/065, the addendum on
/// the admin page's session rows). A session the catalogue no longer holds when
/// the read reaches it is left out, so its row has no line; any other failure
/// of the registry is the registry failing to answer, as it is for the chosen
/// session. The count is the owner and the members one page lists, with the page
/// saying whether that is all of them.
fn admin_summaries(
  attachment: server.AdminAttachment(instance),
  views: List(manager.View),
) -> Result(List(grants.Summary), Failure) {
  list.try_fold(views, [], fn(kept, view) {
    // This branch resolves the input state before the operation continues.

    // A member-page lookup decides whether this session contributes summaries.
    let session = view.registration.id

    // A member-page lookup decides whether this session contributes summaries.
    case
      manager.session_member_page(
        attachment.registry,
        attachment.digest,
        session,
        after: "",
      )
    {
      Ok(members) -> {
        let selected = selection_of(session, members)
        Ok([
          grants.Summary(
            session:,
            people: 1 + list.length(selected.holders),
            more: selected.more,
            scope: selected.scope,
          ),
          ..kept
        ])
      }
      Error(manager.AdminMetadata(catalogue.Missing)) -> Ok(kept)
      Error(error) -> Error(admin_failure(error))
    }
  })
}

/// The chosen session's members, or none when no session is chosen or the
/// catalogue holds none by that identity. A chosen identity that is not a session
/// identity is none too: a page only ever chooses one it drew.
fn chosen_members(
  attachment: server.AdminAttachment(instance),
  chosen: Option(String),
) -> Result(Option(grants.Selection), Failure) {
  // This branch resolves chosen before the operation continues.
  case chosen {
    None -> Ok(None)
    Some(session) ->
      // This branch resolves the input state before the operation continues.

      // This branch resolves the input state before the operation continues.
      case ids.parse_session_id(session) {
        Error(_) -> Ok(None)
        Ok(_) ->
          case
            manager.session_member_page(
              attachment.registry,
              attachment.digest,
              session,
              after: "",
            )
          {
            Ok(members) -> Ok(Some(selection_of(session, members)))
            Error(manager.AdminMetadata(catalogue.Missing)) -> Ok(None)
            Error(error) -> Error(admin_failure(error))
          }
      }
  }
}

/// One session's members as the page's selection: who holds it, whether there are
/// more, and whether it may be shared. The registry holds `SessionOnly` for a
/// session created to be shared, and the page words the two scopes by what they
/// allow.
fn selection_of(session: String, members: manager.Members) -> grants.Selection {
  grants.Selection(
    session:,
    holders: list.map(members.page.entries, listed_holder),
    more: more_of(members.page.remainder),
    // This branch resolves members scope before the operation continues.
    scope: case members.scope {
      domain.SessionOnly -> creations.Shareable
      domain.WorkspacePrivate -> creations.Private
    },
  )
}

/// The registry's refusal of an administration read as the page's failure: a
/// credential that is not the owner's or no longer exists ends the page, and
/// anything else is the registry failing to answer.
fn admin_failure(error: manager.AdminError) -> Failure {
  // This branch resolves error before the operation continues.
  case error {
    manager.AdminForbidden -> Gone(ending.AccessRevoked)
    manager.AdminMetadata(catalogue.Missing) -> Gone(ending.AccessRevoked)
    manager.AdminMetadata(catalogue.Invalid(_))
    | manager.AdminMetadata(catalogue.Unsupported)
    | manager.AdminMetadata(catalogue.Conflict)
    | manager.AdminMetadata(catalogue.Database(_))
    | manager.IsolationRequired
    | manager.AdminStaleEpoch
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> Unreadable
  }
}

/// The owner leads the list and the invited follow in the catalogue's identity
/// order, so the owner is where the eye starts and an invitation's `guest-` name
/// does not sort above them.
fn owner_first(rows: List(grants.Principal)) -> List(grants.Principal) {
  let #(owners, members) =
    list.partition(rows, fn(row) {
      // This branch resolves row kind before the operation continues.
      case row.kind {
        grants.OwnerKind -> True
        grants.MemberKind -> False
      }
    })
  list.append(owners, members)
}

/// More of keeps this client decision explicit for its callers.
fn more_of(remainder: access.Remainder) -> grants.More {
  // This branch resolves remainder before the operation continues.
  case remainder {
    access.Exhausted -> grants.Whole
    access.Remaining -> grants.Truncated
  }
}

/// One principal as the page draws it: the catalogue's own fields and the
/// credential's state, with a fingerprint and a lifetime and nothing to sign in
/// with.
fn listed_principal(row: access.Listing) -> grants.Principal {
  grants.Principal(
    id: row.principal.id,
    name: row.principal.display_name,
    // This branch resolves row principal kind before the operation continues.
    kind: case row.principal.kind {
      access.OwnerPrincipal -> grants.OwnerKind
      access.MemberPrincipal -> grants.MemberKind
    },
    // This branch resolves row credential before the operation continues.
    credential: case row.credential {
      access.CredentialActive(fingerprint:, claimed_at_ms:) ->
        grants.Active(fingerprint:, claimed_at_ms:)
      access.CredentialClaimOpen(expires_in_ms:) ->
        grants.ClaimOpen(expires_in_ms:)
      access.CredentialClaimExpired -> grants.ClaimExpired
      access.CredentialNone -> grants.NoCredential
    },
  )
}

/// Encodes session holder metadata for the administrative directory listing.
fn listed_holder(row: access.SessionMember) -> grants.Holder {
  grants.Holder(
    principal: row.principal_id,
    name: row.name,
    role: page_role(row.role),
  )
}

/// Page role keeps this client decision explicit for its callers.
fn page_role(role: access.Role) -> invites.Role {
  // This branch resolves role before the operation continues.
  case role {
    access.Observer -> invites.Observer
    access.Operator -> invites.Operator
  }
}

/// Starts `admin_reading` in a run of its own and returns at once, so the page's
/// runtime is free while the registry answers; `deliver` is called, from that
/// run, with the reading, whatever it is, and `ended` tells the socket a page that
/// can no longer be served.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `resume_task`'s is: a page that goes away cancels it.
/// Every step of the reading is bounded by its own call timeouts, so the task
/// always answers, though not within seconds: a reading makes one registry call
/// for each listed session (up to `sessions.listed_limit`), each bounded by its
/// own call timeout, so the bound is that timeout times the sessions listed. It
/// needs no deadline of its own, and the page runs one reading at a time
/// (`web_view/admin`), so a slow registry is never asked for two at once. Its last act
/// is `deliver`, so a page that stays open is always answered.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_read_task(attachment, open, None, deliver, ended)
/// ```
@internal
pub fn admin_read_task(
  attachment: server.AdminAttachment(instance),
  open: fn() -> Result(Int, Nil),
  chosen: Option(String),
  deliver: fn(grants.Reading) -> Nil,
  ended: fn(ending.Ending) -> Nil,
) -> Nil {
  let _ =
    weft.new([
      fn() {
        deliver(admin_reading(attachment, open, chosen, ended))
        Ok(Nil)
      },
    ])
    |> weft.start_witnessed
  Nil
}

/// The deployment as the admin page's machines list may draw it. The same owner
/// check as a change runs first (`authorized_owner`), so a page that may not
/// operate is told of nothing and the daemon dials nobody for it, and so is a
/// page whose registry did not answer. `read` is the daemon's own
/// `deployment.status` read, which resolves a key against its configuration
/// before it connects.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_deployment_for(standing, open, attachment.deployment, None)
/// ```
@internal
pub fn admin_deployment_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  read: fn(Option(String)) -> machines.Reading,
  node: Option(String),
) -> machines.Reading {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Ok(_) -> read(node)
    Error(_) -> machines.Unread
  }
}

/// Starts `admin_deployment_for` in a run of its own and returns at once;
/// `deliver` is called, from that run, with the reading, whatever it is.
///
/// The run is separate from the people read (`admin_read_task`), which the page
/// runs one at a time and which can wait on the registry, so a fan-out to the
/// machines, bounded at about four seconds, never delays the catalogue and the
/// catalogue never delays it. The run is a weft run linked to the calling
/// process, the page's runtime, so a page that goes away cancels it, and its
/// last act is `deliver`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_deployment_task(standing, open, attachment.deployment, None, deliver)
/// ```
@internal
pub fn admin_deployment_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  read: fn(Option(String)) -> machines.Reading,
  node: Option(String),
  deliver: fn(machines.Reading) -> Nil,
) -> Nil {
  read_task(deliver, fn() { admin_deployment_for(standing, open, read, node) })
}

/// The other orchestrators' sessions as the admin page's Sessions tab may draw
/// them, after the same owner check as `admin_deployment_for`.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_elsewhere_for(standing, open, attachment.elsewhere)
/// ```
@internal
pub fn admin_elsewhere_for(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  read: fn() -> page_elsewhere.Read,
) -> page_elsewhere.Read {
  // This branch resolves authorized_owner standing open before the operation continues.
  case authorized_owner(standing, open) {
    Ok(_) -> read()
    Error(_) -> page_elsewhere.Unread
  }
}

/// Starts `admin_elsewhere_for` in a run of its own and returns at once.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_elsewhere_task(standing, open, attachment.elsewhere, deliver)
/// ```
@internal
pub fn admin_elsewhere_task(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
  read: fn() -> page_elsewhere.Read,
  deliver: fn(page_elsewhere.Read) -> Nil,
) -> Nil {
  read_task(deliver, fn() { admin_elsewhere_for(standing, open, read) })
}

/// Makes one change the admin page asked for, or gives the reason it did not
/// (protocol-change/065, the fifth pull request). It blocks the calling process
/// for the registry's call, so a page's component never calls it directly:
/// `admin_task` runs it in a run of its own.
///
/// Each step is the daemon's and is made afresh, with the digest of the
/// credential the page was admitted under, and nothing is taken from the page but
/// the identities the server drew into its tree and the text of a name:
///
/// 0. The asking page must still be open (`open`). That is also the page's epoch,
///    as for `resume_for`: a page that is open was admitted by this daemon and by
///    no earlier one. A page that ended but whose socket is still up changes
///    nothing (`NotOwner`).
/// 1. The page's ceiling must be Operator, and the credential must still
///    authenticate as the principal the page was admitted for, and that
///    principal must be the daemon's owner. Each is `NotOwner`.
/// 2. A change that grants access, an invitation, a rotation or a role raised to
///    operator, must have one of the credential's allowance left
///    (`ui_sessions.reserve_invite`), counted for the credential and not for the
///    page, and counted with the session page's invitation control: a page taken
///    by a program is held to three an hour across both (`TooMany`). A change
///    that only reduces access, lowering a role, removing a membership or
///    revoking credentials, is not counted. A raised role is counted whatever
///    the member held, since a read of the held role would be a second read to
///    save a place on a no-op.
/// 3. `manager.administer` is the registry turn `loomd access` runs: it
///    authenticates the credential and the epoch a second time and needs the
///    owner, so it is the last word on who may. A refusal that made nothing gives
///    an allowance back; an unknown outcome (the registry did not answer) keeps
///    it spent, since the change may have been made.
///
/// Making a session shareable is none of these: it grants no one anything, so it
/// costs no allowance, and it is not one registry turn but three
/// (`client/daemon/shareable`), which is why it has a detached run of its own
/// (`admin_task`).
///
/// An invitation's principal identity is the daemon's, `guest-` and eight
/// hexadecimal digits, and its name is the suggested one when it passes the
/// catalogue's display-name rule. A claim exists in this function's result and
/// nowhere else: it is not logged, stored or put in a URL, and the catalogue
/// holds only its digest.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_for(standing, tickets, open, epoch, state_root, Ok(address), grants.Rotate("alice"))
/// ```
@internal
pub fn admin_for(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  epoch: String,
  state_root: String,
  address: Result(String, Nil),
  abandon: fn(String) -> Result(String, server.MoveRefusal),
  action: grants.Action,
) -> grants.Answer {
  let outcome = {
    use _ <- result.try(administering(standing, open))

    // This branch resolves action before the operation continues.
    case action {
      grants.AbandonMove(session:) -> abandon_for_admin(abandon, session)
      grants.Invite(session:, role:, name:) ->
        invite_for_admin(standing, tickets, epoch, address, session, role, name)
      grants.SetRole(session:, principal:, role: invites.Operator) ->
        granted(
          standing,
          tickets,
          epoch,
          manager.SetRole(principal, session, access.Operator),
        )
      grants.SetRole(session:, principal:, role: invites.Observer) ->
        reduced(
          standing,
          epoch,
          manager.SetRole(principal, session, access.Observer),
        )
      grants.RevokeMembership(session:, principal:) ->
        reduced(standing, epoch, manager.RevokeMembership(principal, session))
      grants.RevokeCredentials(principal:) ->
        reduced(standing, epoch, manager.RevokeMember(principal))
      grants.RevokeSignin(principal:, fingerprint:) ->
        revoke_signin_for_admin(
          standing,
          tickets,
          epoch,
          principal,
          fingerprint,
        )
      grants.Rotate(principal:) ->
        rotate_for_admin(standing, tickets, epoch, address, principal)
      grants.Rename(principal:, name:) ->
        rename_for_admin(standing, epoch, principal, name)
      grants.MakeShareable(session:) ->
        shareable_for_admin(standing, epoch, state_root, session)
    }
  }

  // This branch resolves outcome before the operation continues.
  case outcome {
    Ok(answer) -> answer
    Error(reason) -> grants.Declined(reason)
  }
}

/// The steps every change begins with: the page is open, was minted to operate,
/// and its credential still authenticates as the owner it was admitted for.
fn administering(
  standing: Standing(instance),
  open: fn() -> Result(Int, Nil),
) -> Result(Nil, grants.Reason) {
  owner_operating(standing, open)
  |> result.replace(Nil)
  |> result.replace_error(grants.NotOwner)
}

/// A move given up, which is `server.abandon_move`, the control command's own
/// function. It is refused unless this daemon is a directory member, and it only
/// begins the abandon: the movers carry it out, and the receiver having taken the
/// session first makes the move finish instead. The session is the page's pick
/// from a machine's moves and must still be a canonical identity. It grants no
/// one anything, so it costs no allowance.
fn abandon_for_admin(
  abandon: fn(String) -> Result(String, server.MoveRefusal),
  session: String,
) -> Result(grants.Answer, grants.Reason) {
  use _ <- result.try(
    ids.parse_session_id(session) |> result.replace_error(grants.NotFound),
  )
  abandon(session)
  |> result.replace(grants.Changed)
  |> result.map_error(fn(refusal) {
    // This branch resolves refusal before the operation continues.
    case refusal {
      server.NotAMember -> grants.NotMember
      server.NotMoving -> grants.NotMoving
      server.Unreadable(manager.Catalogue(catalogue.Missing)) -> grants.NotFound
      server.UnknownDestination
      | server.Declined(_)
      | server.Unanswered
      | server.Unreadable(_) -> grants.Unavailable
    }
  })
}

/// A private session made shareable: stopped, isolated and resumed by
/// `shareable.make`, which authenticates the owner again before it stops anything
/// and whose isolation the registry authenticates a third time. The session is
/// the page's own pick, drawn from the catalogue, and must still be a canonical
/// identity. It costs no allowance, since it gives no one a seat.
fn shareable_for_admin(
  standing: Standing(instance),
  epoch: String,
  state_root: String,
  session: String,
) -> Result(grants.Answer, grants.Reason) {
  use _ <- result.try(
    ids.parse_session_id(session) |> result.replace_error(grants.NotFound),
  )
  shareable.make(standing.registry, standing.digest, epoch, state_root, session)
  |> result.replace(grants.Changed)
  |> result.map_error(shareable_reason)
}

/// The fixed reason a page words for a refusal of the task. Each is the module's
/// own, and the page's words for it say what state the session is left in.
fn shareable_reason(refusal: shareable.Refusal) -> grants.Reason {
  // This branch resolves refusal before the operation continues.
  case refusal {
    shareable.NotOwner -> grants.NotOwner
    shareable.NotFound -> grants.NotFound
    shareable.Unavailable -> grants.Unavailable
    shareable.NotStopped -> grants.NotStopped
    shareable.NotMoved -> grants.NotMoved
    shareable.Stranded -> grants.Stranded
    shareable.NotResumed -> grants.NotResumed
  }
}

/// One sign-in of the named principal ended, which only reduces access and costs
/// no allowance. The registry authenticates the owner's credential and the epoch
/// in the same turn as the write and drops its frame memo before it answers, and
/// `ui_sessions.end_login` then drops every page the login opened, so each ends
/// at its next frame. The log says which login, by fingerprint, as the control
/// command's does.
fn revoke_signin_for_admin(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  principal: String,
  fingerprint: String,
) -> Result(grants.Answer, grants.Reason) {
  // This branch resolves the input state before the operation continues.

  // This branch resolves the input state before the operation continues.
  case
    manager.revoke_login(
      standing.registry,
      standing.digest,
      epoch,
      Some(principal),
      fingerprint,
    )
  {
    Ok(#(revoked, digest)) -> {
      ui_login.revoked(revoked, digest)
      ui_sessions.end_login(tickets, access.fingerprint(digest))
      Ok(grants.Changed)
    }
    Error(error) -> Error(admin_reason(error))
  }
}

/// One principal's display name changed, which grants nothing and costs no
/// allowance. The registry authenticates the owner's credential and the epoch in
/// the same turn as the write and judges the name there, by the rule a claim's
/// chosen name is held to, so a refused name writes nothing.
fn rename_for_admin(
  standing: Standing(instance),
  epoch: String,
  principal: String,
  name: String,
) -> Result(grants.Answer, grants.Reason) {
  case
    manager.rename_principal(
      standing.registry,
      standing.digest,
      epoch,
      Some(principal),
      name,
    )
  {
    Ok(_) -> Ok(grants.Changed)
    Error(manager.AdminMetadata(catalogue.Invalid(_))) ->
      Error(grants.InvalidName)
    Error(error) -> Error(admin_reason(error))
  }
}

/// A change that grants access: one allowance first, then the registry turn, and
/// the allowance back when the turn made nothing.
fn granted(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  action: manager.Administration,
) -> Result(grants.Answer, grants.Reason) {
  use _ <- result.try(
    ui_sessions.reserve_invite(tickets, standing.digest)
    |> result.map_error(too_many),
  )

  // This branch resolves manager administer standing registry standing digest epoch action before the operation continues.
  case manager.administer(standing.registry, standing.digest, epoch, action) {
    Ok(_) -> Ok(grants.Changed)
    Error(error) -> {
      give_back(tickets, standing.digest, Managed(error))
      Error(admin_reason(error))
    }
  }
}

/// A change that only reduces access, which costs no allowance.
fn reduced(
  standing: Standing(instance),
  epoch: String,
  action: manager.Administration,
) -> Result(grants.Answer, grants.Reason) {
  // This branch resolves manager administer standing registry standing digest epoch action before the operation continues.
  case manager.administer(standing.registry, standing.digest, epoch, action) {
    Ok(_) -> Ok(grants.Changed)
    Error(error) -> Error(admin_reason(error))
  }
}

/// An invitation into a session the page chose, with the suggested name when it
/// is one, and one allowance. The name and the session are judged before the
/// allowance is taken, so a refused name costs nothing.
fn invite_for_admin(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  address: Result(String, Nil),
  session: String,
  role: invites.Role,
  name: String,
) -> Result(grants.Answer, grants.Reason) {
  use named <- result.try(suggested_name(name))
  use _ <- result.try(
    ids.parse_session_id(session) |> result.replace_error(grants.NotFound),
  )
  use address <- result.try(address |> result.replace_error(grants.Unavailable))

  // This branch resolves the input state before the operation continues.

  // The invitation lookup distinguishes an existing invite from a new claim.
  use _ <- result.try(
    ui_sessions.reserve_invite(tickets, standing.digest)
    |> result.map_error(too_many),
  )

  // The invitation lookup distinguishes an existing invite from a new claim.
  case
    invitation(
      standing.registry,
      standing.digest,
      epoch,
      session,
      address,
      role,
      named,
    )
  {
    Ok(made) ->
      Ok(
        grants.Claimed(grants.Claim(
          principal: made.principal,
          purpose: grants.Invited(role),
          page: made.page,
          command: made.command,
          token: made.token,
          expires_in_ms: made.expires_in_ms,
        )),
      )
    Error(refusal) -> {
      give_back(tickets, standing.digest, refusal)
      Error(refusal_reason(refusal))
    }
  }
}

// The refusal of a grant that found the allowance spent, with the count and the
// instant a place frees. The count is the whole allowance, since a refusal only
// happens when every place is taken.
fn too_many(free_at_ms: Int) -> grants.Reason {
  grants.TooMany(used: ui_sessions.invite_limit, free_at_ms:)
}

/// The suggested name: none when blank, the trimmed text when it passes the
/// catalogue's display-name rule, and a refusal when it does not.
fn suggested_name(name: String) -> Result(Option(String), grants.Reason) {
  // This branch resolves string trim name before the operation continues.
  case string.trim(name) {
    "" -> Ok(None)
    text ->
      catalogue.display_name(text)
      |> result.map(fn(_) { Some(text) })
      |> result.replace_error(grants.InvalidName)
  }
}

/// A rotation of one principal's credentials, which makes a new claim and costs
/// one allowance.
fn rotate_for_admin(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  epoch: String,
  address: Result(String, Nil),
  principal: String,
) -> Result(grants.Answer, grants.Reason) {
  use address <- result.try(address |> result.replace_error(grants.Unavailable))
  use _ <- result.try(
    ui_sessions.reserve_invite(tickets, standing.digest)
    |> result.map_error(too_many),
  )

  // This branch resolves rotation standing epoch address principal before the operation continues.
  case rotation(standing, epoch, address, principal) {
    Ok(claim) -> Ok(grants.Claimed(claim))
    Error(refusal) -> {
      give_back(tickets, standing.digest, refusal)
      Error(refusal_reason(refusal))
    }
  }
}

/// The dispatch: a claim is drawn and handed to the registry as a digest, and the
/// token comes back only in the claim the page shows.
fn rotation(
  standing: Standing(instance),
  epoch: String,
  address: String,
  principal: String,
) -> Result(grants.Claim, Refusal) {
  use #(enrollment, claim_token) <- result.try(
    server.claim_enrollment(invites.claim_ttl_ms)
    |> result.replace_error(Undrawn),
  )
  use rotated <- result.map(
    manager.administer(
      standing.registry,
      standing.digest,
      epoch,
      manager.RotateMember(principal, enrollment),
    )
    |> result.map_error(Managed),
  )
  grants.Claim(
    principal: rotated.id,
    purpose: grants.Rotated,
    page: browser_claim_address(address),
    command: "loom claim --addr " <> address,
    token: claim_token,
    expires_in_ms: invites.claim_ttl_ms,
  )
}

/// The fixed reason for a refused administration. A principal or session the
/// catalogue does not hold is `NotFound`, which is what a row that was removed
/// since it was drawn reads as; the rest are the daemon's to sort out.
fn admin_reason(error: manager.AdminError) -> grants.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.IsolationRequired -> grants.NotIsolated
    manager.AdminForbidden -> grants.NotOwner
    manager.AdminMetadata(catalogue.Missing) -> grants.NotFound
    manager.AdminMetadata(catalogue.Invalid(_))
    | manager.AdminMetadata(catalogue.Unsupported)
    | manager.AdminMetadata(catalogue.Conflict)
    | manager.AdminMetadata(catalogue.Database(_))
    | manager.AdminStaleEpoch
    | manager.AdminUnavailable
    | manager.AdminBusy
    | manager.AdminForeignPath
    | manager.AdminMoving(..)
    | manager.AdminMoved(..)
    | manager.AdminNotMovable(..)
    | manager.AdminFailed(..) -> grants.Unavailable
  }
}

/// Refusal reason keeps this client decision explicit for its callers.
fn refusal_reason(refusal: Refusal) -> grants.Reason {
  // This branch resolves refusal before the operation continues.
  case refusal {
    Managed(error) -> admin_reason(error)
    Undrawn -> grants.Unavailable
  }
}

/// Starts `admin_for` in a run of its own and returns at once, so the page's
/// runtime is free while the registry answers; `deliver` is called, from that
/// run, with the answer, whatever it is.
///
/// The run is a weft run with one task, linked to the calling process, which is
/// the page's runtime, as `rename_task`'s is: a page that goes away cancels it,
/// and a change the registry has already begun finishes on the registry's own
/// turn. Every step of `admin_for` is bounded by its own call timeouts, so the
/// task always answers within seconds and needs no deadline of its own. Its last
/// act is `deliver`, so a page that stays open is always answered.
///
/// Making a session shareable is the one change that is not linked to the page
/// (`detached`), and it answers within about a minute, not seconds: it waits for
/// a drain and for a resume.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.admin_task(standing, tickets, open, epoch, state_root, Ok(address), grants.Rotate("alice"), deliver)
/// ```
@internal
pub fn admin_task(
  standing: Standing(instance),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  epoch: String,
  state_root: String,
  address: Result(String, Nil),
  abandon: fn(String) -> Result(String, server.MoveRefusal),
  action: grants.Action,
  deliver: fn(grants.Answer) -> Nil,
) -> Nil {
  let answer = fn() {
    admin_for(
      standing,
      tickets,
      open,
      epoch,
      state_root,
      address,
      abandon,
      action,
    )
  }

  // This branch resolves action before the operation continues.
  case action {
    grants.MakeShareable(..) -> detached(answer, deliver)
    grants.AbandonMove(..)
    | grants.Invite(..)
    | grants.SetRole(..)
    | grants.RevokeMembership(..)
    | grants.RevokeCredentials(..)
    | grants.Rotate(..)
    | grants.RevokeSignin(..)
    | grants.Rename(..) -> {
      let _ =
        weft.new([
          fn() {
            deliver(answer())
            Ok(Nil)
          },
        ])
        |> weft.start_witnessed
      Nil
    }
  }
}

/// Runs `ask` in a process that no page owns, and delivers its answer. A stopped
/// session ends every page open on it, so a run that a page's runtime owns ends
/// with the page, between the stop and the isolation, and leaves the session
/// stopped and private. No weft shape fits: every weft start links its scope to
/// the process that calls it, and a run the caller does not outlive is cancelled,
/// while this one must outlive the page the stop ends. The process is therefore a
/// plain `spawn_unlinked`, which ends when `ask` returns. `ask` is bounded by the
/// registry's call timeouts and by the 15 s stop wait and 30 s resume wait
/// (`shareable`), so the worst case is about 90 s, and a deadline would only
/// kill a task that was about to answer. `deliver` goes to a runtime that may be
/// gone, which a send to a dead process ignores.
fn detached(
  ask: fn() -> grants.Answer,
  deliver: fn(grants.Answer) -> Nil,
) -> Nil {
  let _ = process.spawn_unlinked(fn() { deliver(ask()) })
  Nil
}

/// The address a person without `loom` opens to claim in a browser, made from
/// the address `claim_address` made for the command: `http://`, the same host
/// and `/ui/claim` (`page.claim_path`). It names no token, and the command's
/// address ends in `/v2/control` by construction, so only the scheme and the
/// path change.
///
/// ## Examples
///
/// ```gleam
/// assert ui_socket.browser_claim_address("ws://127.0.0.1:4000/v2/control")
///   == "http://127.0.0.1:4000/ui/claim"
/// ```
@internal
pub fn browser_claim_address(address: String) -> String {
  let host =
    address
    |> string.drop_start(string.length("ws://"))
    |> string.drop_end(string.length("/v2/control"))
  "http://" <> host <> page.claim_path
}

/// The address a page's claim command names: `ws://` and the `Host` the page
/// was reached at, then `/v2/control`, when `loom claim` accepts it.
///
/// The router has already required the host to be a loopback name
/// (`ui_http.loopback_host`), and every name that is not an IP literal,
/// `localhost` and each `<name>.localhost`, is written as `127.0.0.1` with the
/// same port because `loom claim` refuses a `ws` address that is not a literal
/// loopback one. The command therefore works on the machine that runs the daemon,
/// which the page says. A daemon reached through a proxy on another origin
/// would need its own address, which no page can learn from a `Host` that the
/// router refused.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.claim_address(request) == Ok("ws://127.0.0.1:4000/v2/control")
/// ```
@internal
pub fn claim_address(request: Request(body)) -> Result(String, Nil) {
  use host <- result.try(ui_http.loopback_host(request))

  // This branch resolves host before the operation continues.
  let literal = case host {
    "[" <> _ -> host
    _ -> {
      // This branch resolves string split_once host before the operation continues.
      let #(name, port) = case string.split_once(host, ":") {
        Ok(#(name, port)) -> #(name, ":" <> port)
        Error(Nil) -> #(host, "")
      }

      // This branch resolves string lowercase name before the operation continues.
      case string.lowercase(name) {
        "127.0.0.1" -> host
        _ -> "127.0.0.1" <> port
      }
    }
  }

  let address = "ws://" <> literal <> "/v2/control"
  claim.remote_address(address)
  |> result.replace(address)
  |> result.replace_error(Nil)
}

// A refused membership check: the catalogue holds no such membership, or the
// registry could not answer.
/// Not held keeps this client decision explicit for its callers.
fn not_held(error: manager.Error) -> sessions.Reason {
  // This branch resolves error before the operation continues.
  case error {
    manager.Catalogue(catalogue.Missing) -> sessions.NotHeld
    _ -> sessions.Unavailable
  }
}

/// Only a resident session has a page to show.
fn running(status: manager.Status) -> Result(Nil, sessions.Reason) {
  // This branch resolves status before the operation continues.
  case status {
    manager.Resident(_) -> Ok(Nil)
    manager.Reserved
    | manager.FailedStart(..)
    | manager.Saved
    | manager.Opening(_)
    | manager.Stopping(_)
    | manager.RecoveryBlocked(_) -> Error(sessions.NotRunning)
  }
}

/// One catalogue view as the sidebar's entry: the identity, name, workspace
/// and creation time, whether a process runs the session and, for one that
/// does not, whether a page may ask the daemon to resume it. The database
/// path, the request key and the configuration reference the registration
/// also holds have no place in an entry, so none reaches a page.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.listed_entry(manager.View(registration, manager.Saved))
/// ```
@internal
pub fn listed_entry(view: manager.View) -> sessions.Entry {
  let record = view.registration
  sessions.Entry(
    id: record.id,
    name: record.name,
    workspace: record.workspace,
    created_at: record.created_at,
    // This branch resolves view status before the operation continues.
    residency: case view.status {
      manager.Opening(..) | manager.Resident(..) | manager.Stopping(..) ->
        sessions.Live
      manager.Saved -> sessions.Saved
      manager.Reserved | manager.RecoveryBlocked(..) -> sessions.Blocked
      manager.FailedStart(reason:, ..) -> sessions.FailedStart(reason:)
    },
    subtitle: record.subtitle,
    role: None,
    project: None,
    // This branch resolves record executor before the operation continues.
    executor: case record.executor {
      "" -> None
      executor -> Some(executor)
    },
    standing: sessions.Ordinary,
  )
}

/// The entries of a page of the catalogue that this daemon still serves, with
/// the move each is in: the page's custody is read once
/// (`manager.custodies`) and applied by `with_moves`. A failed read leaves the
/// rows as the catalogue says them, which is the safe way to be wrong, since the
/// registry refuses an open, archive or delete of a session in a move on its own.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.held_entries(registry, views)
/// ```
@internal
pub fn held_entries(
  registry: manager.Manager(instance),
  views: List(manager.View),
) -> List(sessions.Entry) {
  home_entries(registry, views)
  |> list.filter(fn(entry) { entry.standing == sessions.Ordinary })
}

/// Every entry the daemon holds, with what each session is to a project and the
/// move each is in. The router and the workers of a project are the project's
/// machinery and are reached from a ticket (`web_view/projects`), so a list of
/// conversations leaves them out (`held_entries`): listing them in the sidebar
/// and the home would bury the conversations a person started under one worker
/// for each ticket. The home's inbox reads this list as well, because a router
/// or a worker that asks or waits on an approval must still reach the owner
/// (`web_view/home`, "project sessions in the inbox"), and a worker the owner
/// cannot see would otherwise wait for ever.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.home_entries(registry, views)
/// ```
@internal
pub fn home_entries(
  registry: manager.Manager(instance),
  views: List(manager.View),
) -> List(sessions.Entry) {
  let standings =
    project_start.standings(
      registry,
      list.map(views, fn(view) { view.registration.id }),
    )
  let entries = entries_with_standings(views, standings)

  // This branch resolves manager custodies registry list map entries fn entry entry id before the operation continues.
  case manager.custodies(registry, list.map(entries, fn(entry) { entry.id })) {
    Ok(custodies) -> with_moves(entries, custodies)
    Error(_) -> entries
  }
}

/// The entries of the views, each with what the session is to a project as the
/// catalogue's standings say it: a session with no standing is ordinary, and the
/// router and the workers of a project carry theirs. The home's lists keep the
/// ordinary entries (`held_entries`) and its inbox reads the rest.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.entries_with_standings(views, [#("0198...", project_standing.Router("p-1"))])
/// ```
@internal
pub fn entries_with_standings(
  views: List(manager.View),
  standings: List(#(String, project_standing.Standing)),
) -> List(sessions.Entry) {
  list.map(views, fn(view) {
    sessions.Entry(
      ..listed_entry(view),
      standing: case list.key_find(standings, view.registration.id) {
        Ok(project_standing.Router(project:)) ->
          sessions.ProjectRouter(project:)
        Ok(project_standing.Worker(project:, ticket:, ..)) ->
          sessions.ProjectWorker(project:, ticket:)
        Ok(project_standing.Routine(project:, routine:)) ->
          sessions.ProjectRoutine(project:, routine:)

        // A member is a session a person started and reads, so the page lists
        // it with the ordinary ones.
        Ok(project_standing.Member(..))
        | Ok(project_standing.Ordinary)
        | Error(Nil) -> sessions.Ordinary
      },
    )
  })
}

/// The entries with their moves applied. A session this catalogue is handing to
/// another orchestrator becomes a `Moving` row naming the destination, and a
/// session it has handed over is dropped: the conversation lives on the other
/// orchestrator, which lists it, and the tombstone here is not something a page
/// can open (protocol-change/085). A session with no custody pair, a resident
/// one and an imported one keep their rows.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.with_moves(entries, [#(id, catalogue.Moving(op: "a", to: "bravo"))])
/// ```
@internal
pub fn with_moves(
  entries: List(sessions.Entry),
  custodies: List(#(String, catalogue.Custody)),
) -> List(sessions.Entry) {
  list.filter_map(entries, fn(entry) {
    // This branch resolves list key_find custodies entry id before the operation continues.
    case list.key_find(custodies, entry.id) {
      Ok(catalogue.Moving(to:, ..)) ->
        Ok(sessions.Entry(..entry, residency: sessions.Moving(to:)))
      Ok(catalogue.Moved(..)) -> Error(Nil)
      Ok(catalogue.Resident) | Ok(catalogue.Imported(..)) | Error(Nil) ->
        Ok(entry)
    }
  })
}

/// The rows the admin drawer lists for a page of the catalogue: the entries, as
/// the home lists them (`held_entries`), and the views of the sessions that are
/// drawn, so the drawer reads a summary for no row it leaves out. A session in a
/// move reads as moving, and a session that has moved is not drawn.
///
/// ## Examples
///
/// ```gleam
/// // let #(entries, shown) = ui_socket.admin_rows(registry, views)
/// ```
@internal
pub fn admin_rows(
  registry: manager.Manager(instance),
  views: List(manager.View),
) -> #(List(sessions.Entry), List(manager.View)) {
  let entries = held_entries(registry, views)
  let shown =
    list.filter(views, fn(view) {
      list.any(entries, fn(entry) { entry.id == view.registration.id })
    })
  #(entries, shown)
}

/// The entries with the project of each one's workspace, read from the host's
/// disk now (`ui_project.locate`). A workspace that is no repository, or whose
/// pointer does not check out, keeps no project, which makes it its own.
///
/// The read is a few stats for each entry, so a caller runs it off the page's
/// runtime: the session page's list task does, and the home's listing keeps it
/// beside `home_listing` so it moves into that read's task with it. It uses the
/// workspace the catalogue recorded, and nothing a page sent reaches it.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.with_projects(entries)
/// ```
@internal
pub fn with_projects(entries: List(sessions.Entry)) -> List(sessions.Entry) {
  list.map(entries, fn(entry) {
    // This branch resolves entry executor before the operation continues.
    case entry.executor, entry.standing {
      // A registered workspace is a name, not a directory on this host, so
      // there is nothing here to stat and it is its own project.
      Some(_), _ -> entry

      // A project's router, workers and routines are the project's own and never a
      // project the list groups under.
      None, sessions.ProjectRouter(_)
      | None, sessions.ProjectWorker(..)
      | None, sessions.ProjectRoutine(..)
      -> entry
      None, sessions.Ordinary ->
        sessions.Entry(..entry, project: ui_project.locate(entry.workspace))
    }
  })
}

/// The entries with the role the principal holds in each, from the daemon's
/// own membership rows (`manager.authorized_roles`). A session with no row,
/// which is every session of the owner's, keeps no role.
///
/// The roles are matched by session identity and nothing else reaches them: a
/// page sends the daemon no role, so the word a row says is the catalogue's
/// and a person cannot raise it by anything they send.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.with_roles(entries, [#(session_id, access.Observer)])
/// ```
@internal
pub fn with_roles(
  entries: List(sessions.Entry),
  roles: List(#(String, access.Role)),
) -> List(sessions.Entry) {
  list.map(entries, fn(entry) {
    // This branch resolves list key_find roles entry id before the operation continues.
    case list.key_find(roles, entry.id) {
      Ok(access.Operator) ->
        sessions.Entry(..entry, role: Some(sessions.Operates))
      Ok(access.Observer) ->
        sessions.Entry(..entry, role: Some(sessions.Observes))
      Error(Nil) -> entry
    }
  })
}

/// A started page, as its socket holds it: how a browser frame reaches the
/// component, how to shut the component down, and a selector over what the
/// component sends the browser, each message already encoded.
pub type Page {
  Page(
    /// Hands one browser frame to the component, or drops it.
    forward: fn(String) -> Nil,
    /// Shuts the component down.
    shutdown: fn() -> Nil,
    /// The component's messages for the browser, as JSON.
    frames: process.Selector(json.Json),
    /// Asks the component for the image its lane drew at a row's name and
    /// position. It answers `Error(Nil)` for any other, and at once when the
    /// socket that owns the component has ended.
    images: ui_sessions.Images,
  )
}

/// The message that asks an operator's page for an image, in its own message
/// type.
fn operator_image(
  ref: String,
  at: Int,
  reply: process.Subject(Result(transcript_image.Image, Nil)),
) -> operator_page.Msg(socket) {
  operator_page.Observed(component.ImageRequested(ref, at, reply))
}

/// Starts the component a page of `role` gets: an observer's page, which
/// takes one click at three places, or an operator's, which takes only the
/// events its view attaches, with an owner's also taking the invitation
/// control's. Called from the socket's own process, which then owns the
/// subject the component's messages arrive on.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.start_page(ui_socket.Observing, start)
/// ```
@internal
pub fn start_page(
  role: Role,
  start: component.Start(socket),
) -> Result(Page, Nil) {
  // This branch resolves role before the operation continues.
  case role {
    Observing ->
      serve(
        component.app(),
        start,
        case start.transport.insights {
          Some(_) -> observer_accepts_with_insights
          None -> observer_accepts
        },
        component.ImageRequested,
      )
    Operating ->
      serve(
        operator_page.app(),
        start,
        case start.transport.insights {
          Some(_) -> operator_accepts_with_insights
          None -> operator_accepts
        },
        operator_image,
      )
    Owning ->
      serve(
        operator_page.app(),
        start,
        case start.transport.insights {
          Some(_) -> owner_accepts_with_insights
          None -> owner_accepts
        },
        operator_image,
      )
  }
}

/// Starts a session's component and returns what the socket needs of it,
/// including the reader of its images: the message that asks the component for
/// one, `ask`, is built in the application's own message type.
fn serve(
  app: lustre.App(component.Start(socket), model, message),
  start: component.Start(socket),
  admits: fn(String) -> Bool,
  ask: fn(String, Int, process.Subject(Result(transcript_image.Image, Nil))) ->
    message,
) -> Result(Page, Nil) {
  use #(runtime, page) <- result.map(launch(app, start, admits))

  // This process owns the component and ends with it, so it is the page's
  // owner for the inspector; the component's own process belongs to Lustre
  // and stays unlabelled.
  owner.label([#("session", start.session_id)], owner.PageSocket)

  // The reader belongs to this socket's process, which owns the component and
  // ends with it. A request that arrives after the socket ended is refused
  // without a message, and one that arrives while it is up waits for the
  // component's own answer on a subject of the asking process.
  let socket = process.self()
  let images = fn(ref, position) {
    // This branch resolves process is_alive socket before the operation continues.
    case process.is_alive(socket) {
      False -> Error(Nil)
      True -> {
        let reply = process.new_subject()
        lustre.send(runtime, lustre.dispatch(ask(ref, position, reply)))
        process.receive(reply, image_wait_ms) |> result.flatten
      }
    }
  }
  Page(..page, images:)
}

/// Starts one component and returns its runtime and what the socket needs of
/// it: how a browser frame reaches it, how to shut it down, and a selector over
/// the subject its client messages arrive on, encoding each as it is received.
/// `admits` says which browser frames reach it. The page has no image reader
/// until `serve` makes one, and the home never does.
///
/// It is public for the test of a component whose start runs past Lustre's
/// budget, which needs an application whose `init` blocks. A page's own
/// application cannot be made to: it connects its transport after it starts.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.launch(component.app(), start, fn(_frame) { False })
/// ```
@internal
pub fn launch(
  app: lustre.App(arguments, model, message),
  start: arguments,
  admits: fn(String) -> Bool,
) -> Result(#(lustre.Runtime(message), Page), Nil) {
  use runtime <- result.map(
    lustre.start_server_component(app, start)
    |> result.map_error(fn(error) {
      // Keep the startup category before callers reduce it to a page ending.
      // Initializer failures and exits may contain application data, so their
      // free-form reasons never enter the upgrade log.
      let reason = case error {
        lustre.ActorError(otp_actor.InitTimeout) ->
          "the component initializer timed out"
        lustre.ActorError(otp_actor.InitFailed(_)) ->
          "the component initializer refused startup"
        lustre.ActorError(otp_actor.InitExited(_)) ->
          "the component initializer exited"
        lustre.BadComponentName(_) -> "the component name is invalid"
        lustre.ComponentAlreadyRegistered(_) ->
          "the component is already registered"
        lustre.ElementNotFound(_) -> "the component mount is missing"
        lustre.NotABrowser -> "the component requires a browser"
      }

      upgrade_log.closed_early(upgrade_log.Page, "component_start", reason)
    }),
  )

  // The component's messages for the browser arrive on a subject this socket
  // owns, and are written from this process's own turns.
  let client = process.new_subject()
  lustre.send(runtime, server_component.register_subject(client))
  let encoded =
    process.new_selector()
    |> process.select_map(client, server_component.client_message_to_json)
  let forward = fn(text) {
    // This branch resolves admits text before the operation continues.
    case admits(text) {
      False -> Nil
      True ->
        // This branch resolves json parse text server_component runtime_message_decoder before the operation continues.
        case json.parse(text, server_component.runtime_message_decoder()) {
          Ok(message) -> lustre.send(runtime, message)
          Error(_) -> Nil
        }
    }
  }
  #(
    runtime,
    Page(
      forward:,
      shutdown: fn() { lustre.send(runtime, lustre.shutdown()) },
      frames: encoded,
      images: fn(_, _) { Error(Nil) },
    ),
  )
}

// The same check a terminal socket makes, with the digest of the credential
// that minted the page's ticket, so revoking that credential or the
// membership stops the page's pushes and closes it.
fn home_activity(activity) {
  fn(ids, deliver) { activity_task(activity, ids, deliver) }
}

fn read_task_for(read) {
  fn(deliver) { read_task(deliver, read) }
}

fn session_activity_for(role, activity) {
  fn(ids, deliver) { activity_for(role, activity, ids, deliver) }
}

/// Resolves the admin management action corresponding to a client event.
fn admin_act_for(standing, tickets, open, epoch, state_root, address, abandon) {
  fn(action, deliver) {
    admin_task(
      standing,
      tickets,
      open,
      epoch,
      state_root,
      address,
      abandon,
      action,
      deliver,
    )
  }
}

/// Authorization outlives routing in both the relay and the gateway. Project
/// its immutable identities before retaining the callback, so neither owner
/// copies the resolved runtime and its unrelated effects.
fn authorize_for(
  registry: manager.Manager(instance),
  epoch: String,
  session_id: String,
  incarnation: String,
  digest: access.Digest,
) {
  fn() {
    manager.frame_authority(
      registry,
      epoch:,
      id: session_id,
      incarnation:,
      digest:,
    )
    |> result.map_error(fn(_) { ending.reason(ending.AccessRevoked) })
  }
}

/// What the home sends a new session as its first message: the daemon's own path
/// for the owner's page, which is `message_to` with a `Prompt`. A refusal is
/// worded for the daemon's log, since the creation keeps the session whether or
/// not the message arrived (`first_message_sent`).
fn first_message_for(
  attachment: server.HomeAttachment(instance),
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
) -> fn(String, String) -> Result(Nil, String) {
  let send = message_to(attachment, gateway_of)

  fn(session, text) {
    case send(session, text, operator.Prompt) {
      thread_send.Delivered(_) -> Ok(Nil)
      thread_send.Refused(thread_send.NotHeld) ->
        Error("the session is not held")
      thread_send.Refused(thread_send.NotResident) ->
        Error("the session is not running")
      thread_send.Refused(thread_send.NotAccepted(reason:)) -> Error(reason)
      thread_send.Refused(thread_send.QueueFull) ->
        Error("the session's queue is full")
      thread_send.Refused(thread_send.UnknownStrand) ->
        Error("the strand does not exist")
      thread_send.Refused(thread_send.Unanswered) ->
        Error("the session did not answer in time")
    }
  }
}

/// What the home sends a session it holds: a `Prompt` or a `Steer` to one of its
/// strands, made from the page's attachment. It serves the first message of a
/// session the page has just created, every message the inbox sends to a
/// session that already exists and an answer to an ask
/// (protocol-change/120), so a message typed on Home takes one path whichever
/// it is.
///
/// It resolves the session as the page's principal (the membership and its
/// role, the same read a page's ticket makes), finds the resident incarnation
/// and its gateway, and sends under a binding whose authority is the held
/// authority capped at Operator, as every page's is. A session the principal
/// does not hold is `NotHeld`, and a saved one, or one with no gateway, is
/// `NotResident`.
///
/// A strand the session does not have is `UnknownStrand`, the gateway's own
/// answer for it and not a refusal of the session as a whole.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.message_to_strand(attachment, gateway_of)("01HX", "sub:main/audit-1a2b", "retry", operator.Prompt)
/// ```
@internal
pub fn message_to_strand(
  attachment: server.HomeAttachment(instance),
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
) -> fn(String, String, String, operator.Delivery) -> thread_send.Answer {
  // The page keeps this closure for as long as it is open, so it holds the
  // three values it reads and not the whole attachment.
  strand_sender(
    attachment.registry,
    attachment.digest,
    attachment.epoch,
    gateway_of,
  )
}

/// What `message_to_strand` is made of, for a caller that holds a credential
/// and not a page: the registry that answers authority and residency, the
/// credential the authority is read for, and the daemon epoch the binding
/// carries. The control socket's `attention.answer` delivers its prompt through
/// this (protocol-change/128), so a prompt sent from a page and one sent from a
/// native client take one path, under the same binding and the same cap.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.strand_sender(registry, digest, epoch, gateway_of)("01HX", "main", "retry", operator.Prompt)
/// ```
@internal
pub fn strand_sender(
  registry: manager.Manager(instance),
  digest: access.Digest,
  epoch: String,
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
) -> fn(String, String, String, operator.Delivery) -> thread_send.Answer {
  fn(session, strand, text, delivery) {
    let sent = {
      use #(principal, authority) <- result.try(
        manager.session_authority(registry, digest, session)
        |> result.replace_error(thread_send.NotHeld),
      )
      use view <- result.try(
        manager.get(registry, session)
        |> result.replace_error(thread_send.NotResident),
      )

      // Only a resident incarnation has a gateway to send to.
      use incarnation <- result.try(case view.status {
        manager.Resident(incarnation) -> Ok(incarnation)
        manager.Reserved
        | manager.FailedStart(..)
        | manager.Saved
        | manager.Opening(..)
        | manager.Stopping(..)
        | manager.RecoveryBlocked(..) -> Error(thread_send.NotResident)
      })

      use instance <- result.try(
        manager.resolve_incarnation(registry, session, incarnation)
        |> result.replace_error(thread_send.NotResident),
      )
      use hub <- result.map(
        gateway_of(instance) |> result.replace_error(thread_send.NotResident),
      )

      // The control socket's `attention.answer` shares this binding, so its
      // prompts carry `PageDoor` and a `web-send-` connection id. That is
      // harmless: the only reader of `door` is `gateway.evolution_via`, which a
      // prompt never reaches.
      let binding =
        gateway.Binding(
          session_id: session,
          epoch:,
          incarnation:,
          connection_id: "web-send-" <> hex_entropy(8),
          principal:,
          authority: ui_relay.capped(authority, access.Operator),
          digest:,
          signin: None,
          door: gateway.PageDoor,
        )

      // The gateway compares what the check answers with the binding's
      // authority on every request, so the check is capped as the binding is,
      // as a page's relay caps its own.
      let check = authorize_for(registry, epoch, session, incarnation, digest)
      send_to_strand(
        hub,
        binding,
        fn() {
          use #(who, held) <- result.map(check())
          #(who, ui_relay.capped(held, access.Operator))
        },
        strand,
        text,
        delivery,
      )
    }

    // A refusal while resolving the session is an answer like any other, so
    // the caller never has to tell a failed lookup from a failed send.
    case sent {
      Ok(answer) -> answer
      Error(refusal) -> thread_send.Refused(refusal)
    }
  }
}

/// What the home sends the main strand of a session it holds:
/// `message_to_strand` with the strand left to the default. A page that names no
/// strand sends to `main`, so the first-message path and the inbox's message
/// field are as they were before a strand could be named.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.message_to(attachment, gateway_of)("01HX", "go on", operator.Prompt)
/// ```
@internal
pub fn message_to(
  attachment: server.HomeAttachment(instance),
  gateway_of: fn(instance) -> Result(gateway.Gateway, Nil),
) -> fn(String, String, operator.Delivery) -> thread_send.Answer {
  let send = message_to_strand(attachment, gateway_of)
  fn(session, text, delivery) { send(session, "main", text, delivery) }
}

/// Sends `text` to a gateway as a prompt or a steer to `strand` over an
/// attachment of its own, and detaches. It is the one frame a session page's
/// composer sends for each delivery, so the gateway does what it does for that
/// page: the text becomes a user message attributed to the binding's
/// principal, and a run starts, or the message is held (a prompt after the
/// turn, a steer first, which also stops the turn).
///
/// The answer is `Delivered` only for the gateway's own acceptance of the
/// message: `admitted` is `Admitted` and `queued` is `Queued`. A full queue is
/// the gateway's `conflict` carrying `gateway.queue_full_message`, and is
/// `QueueFull`. A strand the session does not have is `UnknownStrand`, the
/// gateway's own `unknown_strand`. Any other refusal, an attachment the gateway
/// refused or a reply that did not come is `NotAccepted` with the words that say
/// which, for the log.
///
/// The text is never interpreted here: it is a JSON string inside the frame, so
/// it cannot name another command.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.send_to_strand(hub, binding, check, "main", "fix the retry test", operator.Prompt)
/// ```
@internal
pub fn send_to_strand(
  hub: gateway.Gateway,
  binding: gateway.Binding,
  check: fn() -> Result(#(access.Principal, access.Authority), String),
  strand: String,
  text: String,
  delivery: operator.Delivery,
) -> thread_send.Answer {
  let attached =
    gateway.attach_authenticated(
      hub,
      binding,
      check,
      fn(_) { Nil },
      fn() { Nil },
      fn() { Nil },
      process.self(),
    )

  // A gateway that would not attach the page has refused it and nothing was
  // sent; only an attached page goes on to subscribe and send.
  case attached {
    Error(reason) -> thread_send.Refused(thread_send.NotAccepted(reason))
    Ok(connection) -> {
      // The gateway answers a mutation only to an attachment that has
      // subscribed, as a page's lane does before it sends anything. The
      // snapshot the subscribe starts goes to the sink, which drops it.
      let reply = {
        use _ <- result.try(gateway.connection_request(
          connection,
          session_protocol.encode_command(session_protocol.CommandEnvelope(
            id: 1,
            command: session_protocol.Subscribe(binding.session_id, None),
          )),
        ))
        gateway.connection_request(
          connection,
          session_protocol.encode_command(
            session_protocol.CommandEnvelope(id: 2, command: case delivery {
              operator.Prompt -> session_protocol.Prompt(strand:, text:)
              operator.Steer -> session_protocol.Steer(strand:, text:)
            }),
          ),
        )
      }
      gateway.connection_detach(connection)

      // The detach above is made before the reply is read, so no path leaks it.
      case reply {
        Ok(frame) -> answer_of(frame)
        Error(reason) -> thread_send.Refused(thread_send.NotAccepted(reason))
      }
    }
  }
}

/// Sends `text` to the main strand of a gateway: `send_to_strand` with the
/// strand left to the default.
///
/// ## Examples
///
/// ```gleam
/// // ui_socket.send_message(hub, binding, check, "fix the retry test", operator.Prompt)
/// ```
@internal
pub fn send_message(
  hub: gateway.Gateway,
  binding: gateway.Binding,
  check: fn() -> Result(#(access.Principal, access.Authority), String),
  text: String,
  delivery: operator.Delivery,
) -> thread_send.Answer {
  send_to_strand(hub, binding, check, "main", text, delivery)
}

/// The answer a gateway's reply frame stands for.
fn answer_of(frame: String) -> thread_send.Answer {
  // This branch resolves session_protocol decode_event frame before the operation continues.
  case session_protocol.decode_event(frame) {
    Ok(session_protocol.EventEnvelope(
      event: session_protocol.MutationOutcome(wire.Object(fields)),
      ..,
    )) ->
      // This branch resolves list key_find fields status before the operation continues.
      case list.key_find(fields, "status") {
        Ok(wire.String("admitted")) ->
          thread_send.Delivered(thread_send.Admitted)
        Ok(wire.String("queued")) -> thread_send.Delivered(thread_send.Queued)
        _ -> unaccepted()
      }

    // The one conflict that means the strand's queue is at its bound. Every
    // other refusal is the gateway declining for a reason of its own.
    Ok(session_protocol.EventEnvelope(
      event: session_protocol.ErrorEvent(code:, message:, ..),
      ..,
    ))
      if code == session_protocol.code_conflict
      && message == gateway.queue_full_message
    -> thread_send.Refused(thread_send.QueueFull)

    // The gateway checks a named strand against the session's own, so a name
    // that was cut or has gone stale is this answer and not a general refusal.
    Ok(session_protocol.EventEnvelope(
      event: session_protocol.ErrorEvent(code:, ..),
      ..,
    ))
      if code == session_protocol.code_unknown_strand
    -> thread_send.Refused(thread_send.UnknownStrand)

    Ok(_) | Error(_) -> unaccepted()
  }
}

/// The refusal for a reply that was not an acceptance and not a full queue.
fn unaccepted() -> thread_send.Answer {
  thread_send.Refused(thread_send.NotAccepted(
    "the session did not accept the message",
  ))
}
