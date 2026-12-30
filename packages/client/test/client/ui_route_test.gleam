//// The web view's routes on a real daemon listener (protocol-change/051 and
//// its operator addendum): without `--ui` none of them exist; with it, a
//// ticket from `ui.link` is exchanged once for a cookie scoped to a page
//// key and a nonce the tab keeps, and every request is checked for its
//// host, its origin or fetch site, its cookie, its key, its nonce and the
//// credential behind it, and carries the view's security headers. The
//// page's socket reaches the upgrade only after every check, with the
//// membership role capped by the page's ceiling and by Operator.
////
//// The session assembly is inert, as in `daemon_server_test`: these tests
//// are about routing and authorization. The upgrade is a stub that answers
//// with the role the router handed it, since the Lustre transport behind it
//// is exercised by the relay, component and operator page tests.

import broker/token
import client/daemon/admin as access_admin
import client/daemon/attention_door
import client/daemon/domain as domain_service
import client/daemon/insight_door
import client/daemon/limits
import client/daemon/manager
import client/daemon/new_folder
import client/daemon/root
import client/daemon/server
import client/daemon/ui_assets
import client/daemon/ui_login
import client/daemon/ui_origin
import client/daemon/ui_projects
import client/daemon/ui_sessions
import client/daemon/ui_socket
import client/daemon_claim_test
import client/daemon_server_test
import client/deployment
import client/gateway
import client/insights_settings
import client/orchestrators
import client/peer_mail
import client/peers
import client/remote/address
import client/remote/orchestrator_port
import client/remote/peer_service
import client/remote/top_relay
import client/remote_mail
import client/remote_top
import client/roster
import client/session_directory
import client/session_movers
import client/ui_result_test
import core/agency_limits
import core/attention
import core/clock
import core/ids
import core/json
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/node
import gleam/erlang/process
import gleam/http/request as req
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import host/bootstrap
import host/claim
import host/login
import kryptos/ec
import kryptos/ecdsa
import kryptos/hash
import mist
import session_view/insight/copy
import session_view/move_candidates
import session_view/operator as session_operator
import session_view/transcript_image
import simplifile
import sqlight
import storage/access
import storage/catalogue
import storage/domain
import storage/insights
import support/addresses
import support/extensions
import support/internal/ffi_daemon_socket
import support/internal/ffi_ws
import web_view/actions
import web_view/admin
import web_view/creations
import web_view/elsewhere as page_elsewhere
import web_view/ending
import web_view/folder_browse
import web_view/grants
import web_view/home
import web_view/invites
import web_view/machines
import web_view/names
import web_view/orchestrators as relayed_roster
import web_view/page
import web_view/passkeys
import web_view/peer_links
import web_view/projects as page_projects
import web_view/renames
import web_view/sessions
import web_view/signins
import web_view/thread_send
import weft
import weft/poll

// How long a session named `slow-...` takes to build, in milliseconds.
const slow_build_ms = 1200

// The managed body owns the whole fixture, including a blocking session change.
const fixture_body_ms = 40_000

// What the page's upgrade does: answer with the role the router handed it, or
// be the daemon's own page socket over a gateway that is not running.
type Upgrade {
  Stubbed
  Real

  /// As `Stubbed`, and the upgrade registers a reader for the page's images
  /// that knows a fixed table (`held`), as the page socket registers its
  /// component's. The upgrade registers before it answers, so a test that
  /// opened the socket may then ask for an image.
  Pictured

  /// The upgrade asks the daemon for a ticket to open the session a header
  /// names, as an operator's page does when its sidebar row is pressed, and
  /// answers with the outcome: 290 and the ticket's address, or 291 and the
  /// reason.
  Switching

  /// The home's upgrade runs the page's own sign-in asks with the standing the
  /// daemon built from the grant (protocol-change/065, PR 8): `x-signins` lists,
  /// `x-sign-out` and `x-sign-out-all` end logins, and `x-device-link` asks for a
  /// link, through the capability the socket would be handed, or, with
  /// `x-device-force`, the daemon's own check as a forged request would reach it.
  /// Every answer says the origin, login and address the router read from the
  /// page's grant.
  Signing

  /// The upgrade does what the page socket does for an invitation: it reads
  /// the role the router admitted (`ui_socket.role_of`) and, for an owner's
  /// page, asks the daemon to invite as the page's transport would, with the
  /// role a header names. The answer is 292 and the invitation's fields one
  /// to a line, or 293 and the reason. A page the transport gives no
  /// capability is answered 294 for a member operator's and 295 for an
  /// observer's. `x-invite-force` asks the daemon anyway, as a page whose
  /// capability was wrongly handed out would, and `x-switch-ended` asks as
  /// a page that has ended. A request that names `x-shareable` asks as the
  /// session page's "Make shareable" confirm does instead
  /// (`ui_socket.shareable_for`): 296 when the session was made shareable, or
  /// 297 and the reason, or 294 and 295 for a page with no capability, and
  /// `x-invite-force` asks the daemon anyway.
  Inviting

  /// The upgrades do what `Inviting` does for a session's page, and also what the
  /// owner's admin page and the home's "Admin" button do (protocol-change/065,
  /// the fifth pull request), so one fixture holds both ends of the grant
  /// allowance. The home answers a request that carries `x-admin-open` as the
  /// button's press does: 290 and the ticket's address, or 291 and the reason, or
  /// 289 for a home with no capability unless `x-admin-force` asks the daemon
  /// anyway. The admin page answers a request that names `x-admin-do` with the
  /// change it asks for, and any other with the catalogue it reads.
  Granting

  /// As `Stubbed`, on a daemon with the Insights flag as given, and the home's
  /// upgrade runs the page's own Insights read with the standing the daemon
  /// built from the grant. The answer is 280 and one line each for the
  /// sessions, the heads and the rows it read, or one line saying the page has
  /// no capability.
  Insighting(insights_settings.Development)
}

// A daemon whose router serves the web view, with the owner credential and
// the listener's port handed to `run`. The page's upgrade is a stub.
fn fixture(run: fn(root.Ready(String), Int, String) -> Nil) -> Nil {
  fixture_with(Stubbed, run)
}

fn fixture_with(
  serving: Upgrade,
  run: fn(root.Ready(String), Int, String) -> Nil,
) -> Nil {
  fixture_lasting(serving, ui_sessions.session_ms, run)
}

// `fixture_with` for pages that live `session_ms` milliseconds, so a test can
// see one expire.
fn fixture_lasting(
  serving: Upgrade,
  session_ms: Int,
  run: fn(root.Ready(String), Int, String) -> Nil,
) -> Nil {
  fixture_lasting_with_root(serving, session_ms, fn(ready, port, credential, _) {
    run(ready, port, credential)
  })
}

// Exposes custody only to fixtures that need to witness a connection retiring.
fn fixture_lasting_with_root(
  serving: Upgrade,
  session_ms: Int,
  run: fn(root.Ready(String), Int, String, root.Root(String)) -> Nil,
) -> Nil {
  let directory =
    "build/test_db/daemon-ui-"
    <> bit_array.base16_encode(token.production_entropy()(8))
  let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
    as "private fixture directory exists"
  let assert Ok(daemon) =
    root.start(
      root.Config(directory, "Owner", 2, limits.defaults),
      manager.Assembly(
        domain_build: fn(_, _, _) { Ok(domain_service.inert()) },
        build: fn(record, _domain, _services, _, _directory) {
          // A session named `slow-...` takes a moment to build, so a test can
          // see an open that has not finished.
          case string.starts_with(record.name, "slow-") {
            True -> process.sleep(slow_build_ms)
            False -> Nil
          }

          // A session named `broken-...` is refused as a bad configuration is,
          // with the line the owner's terminal would show.
          case string.starts_with(record.name, "broken-") {
            True -> Error(broken_reason)
            False -> Ok(record.id)
          }
        },
        drain: fn(_, _) { Nil },
        fatal: fn(_) { [] },
      ),
    )
    as "daemon is prepared"
  let assert Ok(ready) = root.ready(daemon, within: 5000)
    as "durable owner and empty registry are ready"
  let assert Ok(credential) = root.listener_credential(daemon)
    as "only the fixture receives plaintext owner credential"
  let assert Ok(sessions) =
    ui_sessions.start(ui_sessions.Settings(
      now: bootstrap.monotonic_time_ms,
      wall: bootstrap.system_time_ms,
      entropy: token.production_entropy(),
      ticket_ms: ui_sessions.ticket_ms,
      device_ms: ui_sessions.device_ms,
      session_ms:,
    ))
    as "the web view's tables start"

  // The login's root key is read or drawn as the daemon's own start does, so a
  // test that forges a token reads the same key back from the state directory.
  let assert Ok(root_key) = ui_login.root_key(ready.state_root, ready.registry)
    as "the login's root key is ready"
  let assert Ok(assets) = ui_assets.load()
    as "the web view's assets are in web_view's and lustre's priv"

  // Every fixture lists one remote origin, as a daemon behind Tailscale Serve
  // would (protocol-change/052). A loopback request is admitted exactly as
  // before, so only the tests that present this origin's `Host` see it.
  let assert Ok(listed) = ui_origin.parse(remote_origin)
    as "the fixture's remote origin parses"
  let config =
    server.Config(
      worktree: fn(_) { None },
      strand_send: daemon_server_test.refusing_strand_send,
      peer_endpoint: fn(_) { None },
      daemon:,
      domain_configuration: "",
      executors: roster.fixed([]),
      pools: [],
      directory: session_directory.none(),
      movers: session_movers.Control(
        ..session_movers.idle(),
        orchestrators: roster.fixed([
          orchestrators.plain("box", "box@127.0.0.1"),
        ]),
      ),
      deployment: deployment.alone("nonode@nohost"),
      ledger: None,
      executors_reload: None,
      generator: fn() { ids.generator(clock.fixed(1_700_000_000_000), 123) },
      session_upgrade: fn(_, _) { stub(501, "v2 adapter absent") },
      projects: None,
      insights: insights_for(serving),
      ui: Some(server.Ui(
        sessions:,
        origins: [listed],
        result_reader: fn(_) { ui_result_test.reader(ui_result_test.payload()) },
        assets:,
        root_key:,
        upgrade: fn(request, attachment, open, register, seen) {
          let reach = seen.grant.reach
          case serving {
            // The router hands the page's upgrade the capped role and the
            // grant's reach. The stub reports what it was given.
            Stubbed | Signing | Insighting(_) ->
              with_page(reported(capped(attachment), reach), seen)

            Pictured -> {
              register(held)
              reported(capped(attachment), reach)
            }

            Switching -> switching(sessions, request, attachment, seen, open)

            Inviting | Granting ->
              inviting(
                sessions,
                request,
                attachment,
                open,
                origin_of(request, seen),
              )

            // The session is resident but its gateway is not running: the
            // relay's attach is refused, as it is when a session is
            // stopped between the router's check and the attach.
            Real ->
              ui_socket.upgrade(
                daemon,
                request,
                attachment,
                gateway.Gateway(name: addresses.new()),
                fn() { Error("no worktree") },
                sessions,
                open,
                register,
                seen,
              )
          }
        },
        home: fn(request, attachment, open, seen, visit, register) {
          let ceiling = seen.grant.ceiling
          case serving {
            // The home's own socket, as the daemon serves it. A request that
            // carries `x-revoke-between` names a credential revoked after the
            // router admitted the page and before the component's first read,
            // which the refresh interval is far too long for a test to wait
            // out.
            //
            // A request that carries `x-admin-open` is the owner's press of the
            // "Admin" button instead, answered as the stub answers it, so a test
            // can hold an admin ticket and then watch the real admin socket.
            Real -> {
              case req.get_header(request, "x-admin-open") {
                Ok(_) ->
                  opening_admin_from_home(
                    sessions,
                    request,
                    attachment,
                    seen,
                    open,
                  )
                Error(Nil) -> {
                  case req.get_header(request, "x-revoke-between") {
                    Ok(token) -> revoke(ready.state_root, token)
                    Error(Nil) -> Nil
                  }
                  ui_socket.upgrade_home(
                    daemon,
                    request,
                    attachment,
                    sessions,
                    open,
                    seen,
                    fn(_) { Error(Nil) },
                    top_relay.through(
                      fn(name) { Error(top_relay.NotConfigured(name)) },
                      top_relay.production(),
                    ),
                    visit,
                    register,
                  )
                }
              }
            }

            // The home as the "Admin" button asks for a ticket, and otherwise as
            // a plain read.
            Granting ->
              case req.get_header(request, "x-admin-open") {
                Ok(_) ->
                  opening_admin_from_home(
                    sessions,
                    request,
                    attachment,
                    seen,
                    open,
                  )
                Error(Nil) ->
                  homed(
                    ready.state_root,
                    request,
                    attachment,
                    open,
                    ceiling,
                    visit,
                  )
              }

            // The home as a row press asks for a ticket: the same call the
            // home's transport makes, for the session a header names.
            Switching ->
              case
                req.get_header(request, "x-switch-target"),
                req.get_header(request, "x-create-workspace"),
                req.get_header(request, "x-send-session")
              {
                Ok(target), _, _ ->
                  opening_from_home(
                    sessions,
                    request,
                    attachment,
                    seen,
                    open,
                    target,
                  )
                Error(Nil), Ok(workspace), _ ->
                  creating_from_home(
                    sessions,
                    request,
                    attachment,
                    seen,
                    open,
                    workspace,
                  )
                Error(Nil), Error(Nil), Ok(session) ->
                  sending_from_home(request, attachment, seen, open, session)
                Error(Nil), Error(Nil), Error(Nil) ->
                  with_page(
                    homed(
                      ready.state_root,
                      request,
                      attachment,
                      open,
                      ceiling,
                      visit,
                    ),
                    seen,
                  )
              }

            Signing ->
              signing_from_home(sessions, request, attachment, seen, open)

            Insighting(_) -> insighted(attachment, seen, open)

            // A relayed session's live page registers its image reader as a
            // session page does, so `Pictured` does it for the home upgrade too.
            Pictured -> {
              register(visited(visit))
              with_page(
                homed(
                  ready.state_root,
                  request,
                  attachment,
                  open,
                  ceiling,
                  visit,
                ),
                seen,
              )
            }

            Stubbed | Inviting ->
              with_page(
                homed(
                  ready.state_root,
                  request,
                  attachment,
                  open,
                  ceiling,
                  visit,
                ),
                seen,
              )
          }
        },
        admin: fn(request, attachment, open, ceiling) {
          case serving {
            // The admin page's own socket, as the daemon serves it. A request
            // that carries `x-revoke-between` names a credential revoked after
            // the router admitted the page and before the component's first read.
            Real -> {
              case req.get_header(request, "x-revoke-between") {
                Ok(token) -> revoke(ready.state_root, token)
                Error(Nil) -> Nil
              }
              ui_socket.upgrade_admin(
                daemon,
                request,
                attachment,
                sessions,
                open,
                ceiling,
              )
            }

            Granting ->
              administered(sessions, request, attachment, open, ceiling)

            Stubbed
            | Pictured
            | Switching
            | Inviting
            | Signing
            | Insighting(_) ->
              stub(
                278,
                string.join(
                  [
                    attachment.principal.id,
                    case ceiling {
                      access.Operator -> "operator"
                      access.Observer -> "observer"
                    },
                  ],
                  "\n",
                ),
              )
          }
        },
      )),
      calls: None,
    )
  let ports = process.new_subject()
  let assert Ok(listener) =
    mist.new(fn(request) { server.handle(config, request) })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(ports, port) })
    |> mist.start
    as "one listener serves the daemon router"
  process.unlink(listener.pid)
  let assert Ok(port) = process.receive(ports, 1000) as "listener port is known"
  let outcomes =
    weft.new([fn() { Ok(run(ready, port, credential, daemon)) }])
    |> weft.deadline(fixture_body_ms)
    |> weft.start
  assert root.shutdown(daemon, within: 5000) == Ok(Nil)
  process.kill(listener.pid)
  let assert [weft.Completed(0, _)] = outcomes
    as "the fixture body ran to completion inside its own deadline"
  Nil
}

// An answer that also says what the router read from the page's grant besides
// its reach: the origin it was reached by, the login it belongs to and the
// address it was reached at (protocol-change/065, PR 8).
fn with_page(answer, seen: server.PageGrant) {
  answer
  |> response.set_header("x-page-origin", case seen.grant.origin {
    ui_sessions.Fresh -> "fresh"
    ui_sessions.Resumed -> "resumed"
  })
  |> response.set_header("x-page-ceiling", case seen.grant.ceiling {
    access.Operator -> "operator"
    access.Observer -> "observer"
  })
  |> response.set_header("x-page-login", case seen.login {
    Some(issuer) -> issuer.fingerprint
    None -> "none"
  })
  |> response.set_header("x-page-address", seen.address)
}

// An answer that also says which reach the router read from the page's grant,
// in `x-page-reach`.
fn reported(answer, reach: ui_sessions.Reach) {
  response.set_header(answer, "x-page-reach", case reach {
    ui_sessions.OneSession -> "one_session"
    ui_sessions.Workspace -> "workspace"
  })
}

// What the stubbed upgrade answers: the role the router capped the page to.
fn capped(attachment: server.Attachment(String)) {
  case attachment.authority {
    access.Participant(access.Observer) -> stub(299, "observer")
    access.Participant(access.Operator) -> stub(298, "operator")
    access.Owner -> stub(297, "not capped")
  }
}

// The page's upgrade as a session switch asks for one: the same two calls the
// page socket's transport makes, `opened_for` with the role the router
// admitted and `ticket_for` with the attachment and ceiling it handed over,
// for the session the request's header names.
//
// A request that carries `x-switch-ended` is asked as a page that has ended
// but whose socket is still up: its `open` answers that it is no longer open.
// The answer carries the asking page's deadline in `x-page-deadline`.
//
// A request that carries `x-go-home` asks as the page's "Home" button does
// instead: the capability the page socket is handed (`home_capability`) is
// consulted first and a page with none is answered 289, and otherwise the
// daemon's `home_ticket_for` answers 288 and the home exchange's address, or 291
// and the reason. Every answer carries the page's reach in `x-page-reach`.
fn switching(
  tickets,
  request,
  attachment: server.Attachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
) {
  let reach = seen.grant.reach
  let role = case attachment.authority {
    access.Participant(access.Observer) -> ui_socket.Observing
    access.Participant(access.Operator) | access.Owner -> ui_socket.Operating
  }
  let target = result.unwrap(req.get_header(request, "x-switch-target"), "")
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let deadline = case open() {
    Ok(until) -> [#("x-page-deadline", int.to_string(until))]
    Error(Nil) -> []
  }
  let standing = ui_socket.page_standing(attachment, seen)
  let answer = case
    req.get_header(request, "x-resume"),
    req.get_header(request, "x-go-home")
  {
    Ok(mode), _ -> resumed(role, standing, tickets, open, target, mode)
    Error(Nil), Ok(_) ->
      case
        ui_socket.home_capability(reach, fn() {
          ui_socket.home_ticket_for(standing, tickets, open)
        })
      {
        None -> stub(289, "no capability")
        Some(ask) ->
          case ask() {
            sessions.Ticketed(path) -> stub(288, path)
            sessions.Declined(reason) -> stub(291, string.inspect(reason))
          }
      }
    Error(Nil), Error(Nil) ->
      case
        ui_socket.opened_for(role, fn() {
          ui_socket.ticket_for(standing, tickets, open, target)
        })
      {
        sessions.Ticketed(path) -> stub(290, path)
        sessions.Declined(reason) -> stub(291, string.inspect(reason))
      }
  }
  list.fold(
    deadline,
    with_page(reported(answer, reach), seen),
    fn(answer, header) { response.set_header(answer, header.0, header.1) },
  )
}

// A resume as a page asks for one, with the page socket's own gate for its role
// (`resumed_for`) in front of either way of running it: `task` is the weft run
// the page uses, and a number is the blocking steps with that wait in
// milliseconds. The answer is 290 and the ticket's address, or 291 and the
// reason, as a switch's is.
fn resumed(
  role: ui_socket.Role,
  standing: ui_socket.Standing(String),
  tickets,
  open: fn() -> Result(Int, Nil),
  target: String,
  mode: String,
) {
  let answers = process.new_subject()
  let deliver = fn(answer) { process.send(answers, answer) }
  ui_socket.resumed_for(role, deliver, fn() {
    case mode {
      "task" -> ui_socket.resume_task(standing, tickets, open, target, deliver)
      within ->
        deliver(ui_socket.resume_for(
          standing,
          tickets,
          open,
          target,
          within: result.unwrap(int.parse(within), 0),
        ))
    }
  })
  case process.receive(answers, 10_000) {
    Ok(sessions.Ticketed(path)) -> stub(290, path)
    Ok(sessions.Declined(reason)) -> stub(291, string.inspect(reason))
    Error(Nil) -> stub(298, "the task never answered")
  }
}

// The home's upgrade as a row press asks for a ticket: `ticket_for` with the
// home's standing, for the session `target` names. A request that carries
// `x-switch-ended` is asked as a home that has ended but whose socket is still
// up. The answer is as `switching`'s.
fn opening_from_home(
  tickets,
  request,
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
  target: String,
) {
  let reach = seen.grant.reach
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let deadline = case open() {
    Ok(until) -> [#("x-page-deadline", int.to_string(until))]
    Error(Nil) -> []
  }
  let standing = ui_socket.home_standing(attachment, seen)
  let answer = case req.get_header(request, "x-resume") {
    Ok(mode) ->
      resumed(ui_socket.Operating, standing, tickets, open, target, mode)
    Error(Nil) ->
      case ui_socket.ticket_for(standing, tickets, open, target) {
        sessions.Ticketed(path) -> stub(290, path)
        sessions.Declined(reason) -> stub(291, string.inspect(reason))
      }
  }
  list.fold(deadline, reported(answer, reach), fn(answer, header) {
    response.set_header(answer, header.0, header.1)
  })
}

// The home's upgrade as the form that creates a session asks: the capability the
// socket hands a page (`home_create_capability`) is consulted first, and a page
// with none is answered 289 unless `x-create-force` asks the daemon anyway, as a
// forged message from a page that was wrongly handed the capability would. The
// request is run in the task the page uses (`create_task`) with the daemon's own
// `create` and answered 290 and the ticket's address, or 291 and the reason. The
// name and sharing come from headers; `x-switch-ended` asks as a page that has
// ended but whose socket is still up.
fn creating_from_home(
  tickets,
  request,
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
  workspace: String,
) {
  let ceiling = seen.grant.ceiling
  let reach = seen.grant.reach
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let standing = ui_socket.home_standing(attachment, seen)
  let name = result.unwrap(req.get_header(request, "x-create-name"), "")
  let sharing = case req.get_header(request, "x-create-sharing") {
    Ok("shareable") -> creations.Shareable
    Ok(_) | Error(Nil) -> creations.Private
  }
  // `x-create-home` stands for the owner's home directory, so a test can type a
  // path under a directory of its own; without it the daemon's own is used.
  let folder = case req.get_header(request, "x-create-home") {
    Ok(home) -> new_folder.check_in(_, home, attachment.state_root)
    Error(Nil) -> new_folder.check(_, attachment.state_root)
  }
  let profile = case req.get_header(request, "x-create-profile") {
    Ok(chosen) -> Some(chosen)
    Error(Nil) -> None
  }
  let model = case req.get_header(request, "x-create-model") {
    Ok(chosen) -> Some(chosen)
    Error(Nil) -> None
  }
  let ask = fn(place, name, sharing, roles, _agency, _worktree, prompt, deliver) {
    ui_socket.create_task(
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
      folder,
      place,
      name,
      sharing,
      roles,
      prompt,
      fn(_, _) { Ok(Nil) },
      deliver,
    )
  }
  let capability =
    ui_socket.home_create_capability(attachment.principal, ceiling, ask)
  let asked = case capability, req.get_header(request, "x-create-force") {
    Some(ask), _ -> Some(ask)
    None, Ok(_) -> Some(ask)
    None, Error(Nil) -> None
  }
  case asked {
    None -> stub(289, "no capability")
    Some(ask) -> {
      let answers = process.new_subject()
      let place = case req.get_header(request, "x-create-typed") {
        Ok(_) -> creations.Typed(workspace)
        Error(Nil) -> creations.Drawn(workspace)
      }
      ask(
        place,
        name,
        sharing,
        creations.Roles(profile:, model:),
        agency_limits.empty,
        None,
        "",
        fn(answer) { process.send(answers, answer) },
      )
      case process.receive(answers, 10_000) {
        Ok(creations.Ticketed(path)) -> reported(stub(290, path), reach)
        Ok(creations.Declined(reason)) ->
          reported(stub(291, string.inspect(reason)), reach)
        Ok(creations.Unstarted(..) as unstarted) ->
          reported(stub(292, string.inspect(unstarted)), reach)
        Ok(creations.Unsent(path)) -> reported(stub(293, path), reach)
        Error(Nil) -> stub(298, "the task never answered")
      }
    }
  }
}

// The home's upgrade as the inbox's message field asks: the capability the
// socket hands a page (`home_thread_send_capability`) is consulted first, and a
// page with none is answered 289 unless `x-send-force` asks the daemon anyway, as
// a forged message from a page that was wrongly handed the capability would. The
// request is run in the task the page uses (`thread_send_task`) over the
// daemon's own resolution of the session (`message_to`), with no gateway to
// reach, and answered 290 and the answer if it was delivered, or 291 and the
// refusal. The text, the delivery and the ended page come from headers.
fn sending_from_home(
  request,
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
  session: String,
) {
  let ceiling = seen.grant.ceiling
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let standing = ui_socket.home_standing(attachment, seen)
  let text = result.unwrap(req.get_header(request, "x-send-text"), "go on")
  let delivery = case req.get_header(request, "x-send-delivery") {
    Ok("steer") -> session_operator.Steer
    Ok(_) | Error(Nil) -> session_operator.Prompt
  }
  let ask = fn(session, text, delivery, deliver) {
    ui_socket.thread_send_task(
      standing,
      open,
      ui_socket.message_to(attachment, fn(_) { Error(Nil) }),
      session,
      text,
      delivery,
      deliver,
    )
  }
  let capability =
    ui_socket.home_thread_send_capability(attachment.principal, ceiling, ask)
  let asked = case capability, req.get_header(request, "x-send-force") {
    Some(ask), _ -> Some(ask)
    None, Ok(_) -> Some(ask)
    None, Error(Nil) -> None
  }
  case asked {
    None -> stub(289, "no capability")
    Some(ask) -> {
      let answers = process.new_subject()
      ask(session, text, delivery, fn(answer) { process.send(answers, answer) })
      case process.receive(answers, 10_000) {
        Ok(thread_send.Delivered(_) as answer) ->
          stub(290, string.inspect(answer))
        Ok(thread_send.Refused(refusal)) -> stub(291, string.inspect(refusal))
        Error(Nil) -> stub(298, "the task never answered")
      }
    }
  }
}

// The home's upgrade as the "Admin" button asks: the capability the socket hands
// a page (`home_admin_capability`) is consulted first, and a page with none is
// answered 289 unless `x-admin-force` asks the daemon anyway, as a forged
// message from a page that was wrongly handed the capability would. The request
// is run in the task the page uses (`admin_ticket_task`) and answered 290 and the
// ticket's address, or 291 and the reason. `x-switch-ended` asks as a page that
// has ended but whose socket is still up. A request that carries `x-admin-mint`
// instead mints an admin ticket for the member credential it names, whom the
// daemon would never mint one for, so a test can present the router with a grant
// that should not exist.
fn opening_admin_from_home(
  tickets,
  request,
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
) {
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let standing = ui_socket.home_standing(attachment, seen)
  case req.get_header(request, "x-admin-mint") {
    Ok(credential) -> {
      let assert Ok(issued) =
        ui_sessions.mint(
          tickets,
          ui_sessions.Grant(
            scope: ui_sessions.Admin,
            credential: digest_of(credential),
            principal: result.unwrap(
              req.get_header(request, "x-admin-mint-principal"),
              "",
            ),
            ceiling: access.Operator,
            reach: ui_sessions.Workspace,
            origin: ui_sessions.Fresh,
            remember: ui_sessions.Forgotten,
          ),
        )
        as "a ticket is minted"
      stub(290, page.admin_exchange_path(issued.ticket))
    }
    Error(Nil) -> {
      let ask = fn(deliver) {
        ui_socket.admin_ticket_task(standing, tickets, open, deliver)
      }
      let capability =
        ui_socket.home_admin_capability(
          attachment.principal,
          seen.grant.ceiling,
          seen.grant.reach,
          seen.grant.origin,
          ask,
        )
      let asked = case capability, req.get_header(request, "x-admin-force") {
        Some(ask), _ -> Some(ask)
        None, Ok(_) -> Some(ask)
        None, Error(Nil) -> None
      }
      case asked {
        None -> stub(289, "no capability")
        Some(ask) -> {
          let answers = process.new_subject()
          ask(fn(answer) { process.send(answers, answer) })
          case process.receive(answers, 10_000) {
            Ok(sessions.Ticketed(path)) -> stub(290, path)
            Ok(sessions.Declined(reason)) -> stub(291, string.inspect(reason))
            Error(Nil) -> stub(298, "the task never answered")
          }
        }
      }
    }
  }
}

// The admin page's upgrade as the daemon's socket asks it. A request that names
// `x-admin-do` asks for that change as the page's component would, in the task
// the page uses (`admin_task`), with the identities and text the other
// `x-admin-` headers carry, and is answered 292 and the claim's fields one to a
// line, or 294 for a change that made no claim, or 293 and the reason. Any other
// request reads the catalogue as the component does (`admin_reading`) and is
// answered 279 and what the read found, one line for each of the principals, the
// sessions and the chosen session's members. `x-switch-ended` asks as a page that
// has ended but whose socket is still up.
fn administered(
  tickets,
  request,
  attachment: server.AdminAttachment(String),
  open: fn() -> Result(Int, Nil),
  ceiling,
) {
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let standing =
    ui_socket.Standing(
      registry: attachment.registry,
      digest: attachment.digest,
      principal: attachment.principal.id,
      ceiling:,
      reach: ui_sessions.Workspace,
      origin: ui_sessions.Fresh,
      login: attachment.login,
    )
  let header = fn(name) { result.unwrap(req.get_header(request, name), "") }
  case req.get_header(request, "x-admin-do") {
    Error(Nil) -> {
      let chosen = case header("x-admin-chosen") {
        "" -> None
        session -> Some(session)
      }
      let logins = header("x-admin-logins") != ""
      let scope = header("x-admin-scope") != ""
      let summaries = header("x-admin-summaries") != ""
      stub(
        279,
        case ui_socket.admin_reading(attachment, open, chosen, fn(_) { Nil }) {
          grants.Read(snapshot) if summaries -> row_summaries(snapshot)
          grants.Read(snapshot) if scope -> scope_summary(snapshot)
          grants.Read(snapshot) if logins -> logins_summary(snapshot)
          grants.Read(snapshot) -> summary(snapshot)
          grants.Unread -> "unread"
          grants.Closed(reason) -> "closed " <> ending.reason(reason)
        },
      )
    }
    Ok(kind) -> {
      let role = case header("x-admin-role") {
        "operator" -> invites.Operator
        _ -> invites.Observer
      }
      let session = header("x-admin-session")
      let principal = header("x-admin-principal")
      let action = case kind {
        "invite" -> grants.Invite(session, role, header("x-admin-name"))
        "set-role" -> grants.SetRole(session, principal, role)
        "revoke-membership" -> grants.RevokeMembership(session, principal)
        "revoke-credentials" -> grants.RevokeCredentials(principal)
        "revoke-signin" ->
          grants.RevokeSignin(principal, header("x-admin-fingerprint"))
        _ -> grants.Rotate(principal)
      }
      let answers = process.new_subject()
      ui_socket.admin_task(
        standing,
        tickets,
        open,
        attachment.epoch,
        attachment.state_root,
        ui_socket.claim_address(request),
        attachment.abandon,
        action,
        fn(answer) { process.send(answers, answer) },
      )
      case process.receive(answers, 10_000) {
        Ok(grants.Claimed(claim)) ->
          stub(
            292,
            string.join(
              [
                claim.command,
                claim.token,
                claim.principal,
                case claim.purpose {
                  grants.Invited(role) -> invites.role_word(role)
                  grants.Rotated -> "rotated"
                },
                int.to_string(claim.expires_in_ms),
                claim.page,
              ],
              "\n",
            ),
          )
        Ok(grants.Changed) -> stub(294, "changed")
        Ok(grants.Declined(grants.TooMany(..))) -> stub(293, "TooMany")
        Ok(grants.Declined(reason)) -> stub(293, string.inspect(reason))
        Error(Nil) -> stub(298, "the task never answered")
      }
    }
  }
}

// What a read found for each listed session's row, one line each as
// `session:people:words`, in the catalogue's order.
fn row_summaries(snapshot: grants.Snapshot) -> String {
  string.join(
    list.filter_map(snapshot.sessions, fn(entry) {
      list.find(snapshot.summaries, fn(held) { held.session == entry.id })
      |> result.map(fn(held) {
        entry.id
        <> ":"
        <> int.to_string(held.people)
        <> ":"
        <> grants.summary_words(held)
      })
    }),
    "\n",
  )
}

// What a read found for the chosen session's scope, as `shareable`, `private` or
// `none` when no session was found.
fn scope_summary(snapshot: grants.Snapshot) -> String {
  case snapshot.selection {
    None -> "none"
    Some(selection) ->
      case selection.scope {
        creations.Shareable -> "shareable"
        creations.Private -> "private"
      }
  }
}

// The sign-ins a read found, one line: each principal that holds any, its count
// and the fingerprints listed, as `id:count:fingerprint+fingerprint`.
fn logins_summary(snapshot: grants.Snapshot) -> String {
  "logins "
  <> string.join(
    list.map(snapshot.logins, fn(held) {
      held.principal
      <> ":"
      <> int.to_string(held.count)
      <> ":"
      <> string.join(list.map(held.shown, fn(row) { row.fingerprint }), "+")
    }),
    ",",
  )
}

// What a read of the catalogue found, one line each: the principals with their
// kinds and credential states, the sessions, and the chosen session's members.
fn summary(snapshot: grants.Snapshot) -> String {
  let credential = fn(state) {
    case state {
      grants.Active(..) -> "active"
      grants.ClaimOpen(..) -> "claim_open"
      grants.ClaimExpired -> "claim_expired"
      grants.NoCredential -> "none"
    }
  }
  string.join(
    [
      "principals "
        <> string.join(
        list.map(snapshot.principals, fn(row) {
          row.id
          <> ":"
          <> case row.kind {
            grants.OwnerKind -> "owner"
            grants.MemberKind -> "member"
          }
          <> ":"
          <> credential(row.credential)
        }),
        ",",
      ),
      "sessions "
        <> string.join(list.map(snapshot.sessions, fn(entry) { entry.id }), ","),
      case snapshot.selection {
        None -> "selection none"
        Some(selection) ->
          "selection "
          <> selection.session
          <> " "
          <> string.join(
            list.map(selection.holders, fn(holder) {
              holder.principal <> "=" <> invites.role_word(holder.role)
            }),
            ",",
          )
      },
    ],
    "\n",
  )
}

// The page's upgrade as an invitation asks for one: what `ui_socket.upgrade`
// does with the role it admitted, without the Lustre component in the way.
// The origin the daemon is asked as. `x-origin-resumed` asks as a page that a
// bookmark opened, which the stub cannot reach through a real login.
fn origin_of(request, seen: server.PageGrant) -> ui_sessions.Origin {
  case req.get_header(request, "x-origin-resumed") {
    Ok(_) -> ui_sessions.Resumed
    Error(Nil) -> seen.grant.origin
  }
}

fn inviting(
  tickets,
  request,
  attachment: server.Attachment(String),
  open: fn() -> Result(Int, Nil),
  origin: ui_sessions.Origin,
) {
  case req.get_header(request, "x-shareable") {
    Ok(_) -> shareabling(request, attachment, open, origin)
    Error(Nil) -> inviting_in(tickets, request, attachment, open, origin)
  }
}

// The page's upgrade as the "Make shareable" confirm asks for it: the daemon's
// own function, behind the capability the socket would hand an owner's page and
// nobody else's, or called anyway when `x-invite-force` names a page whose
// capability was wrongly handed out.
fn shareabling(
  request,
  attachment: server.Attachment(String),
  open: fn() -> Result(Int, Nil),
  origin: ui_sessions.Origin,
) {
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let ask = fn() {
    // `x-shareable-task` asks as the page's capability does, through the task
    // that outlives the page, and answers at once: the request's process ends
    // while the task runs.
    case req.get_header(request, "x-shareable-task") {
      Ok(_) -> {
        ui_socket.shareable_task(attachment, origin, open, fn(_) { Nil })
        stub(298, "started")
      }
      Error(Nil) -> asked_now(attachment, origin, open)
    }
  }
  let capability =
    ui_socket.shareable_capability(ui_socket.role_of(attachment), origin, fn(_) {
      Nil
    })
  case capability, req.get_header(request, "x-invite-force") {
    Some(_), _ | None, Ok(_) -> ask()
    None, Error(Nil) ->
      case ui_socket.role_of(attachment) {
        ui_socket.Operating | ui_socket.Owning -> stub(294, "no capability")
        ui_socket.Observing -> stub(295, "no capability")
      }
  }
}

fn asked_now(
  attachment: server.Attachment(String),
  origin: ui_sessions.Origin,
  open: fn() -> Result(Int, Nil),
) {
  {
    case ui_socket.shareable_for(attachment, origin, open) {
      grants.Changed -> stub(296, "changed")
      grants.Declined(reason) -> stub(297, string.inspect(reason))
      grants.Claimed(..) -> stub(297, "a claim")
    }
  }
}

fn inviting_in(
  tickets,
  request,
  attachment: server.Attachment(String),
  open: fn() -> Result(Int, Nil),
  origin: ui_sessions.Origin,
) {
  let chosen = case req.get_header(request, "x-invite-role") {
    Ok("operator") -> invites.Operator
    Ok(_) | Error(Nil) -> invites.Observer
  }
  let open = case req.get_header(request, "x-switch-ended") {
    Ok(_) -> fn() { Error(Nil) }
    Error(Nil) -> open
  }
  let ask = fn() {
    case
      ui_socket.invite_for(
        attachment,
        origin,
        tickets,
        open,
        ui_socket.claim_address(request),
        chosen,
      )
    {
      invites.Minted(invitation) ->
        stub(
          292,
          string.join(
            [
              invitation.command,
              invitation.token,
              invitation.principal,
              invites.role_word(invitation.role),
              int.to_string(invitation.expires_in_ms),
              invitation.page,
            ],
            "\n",
          ),
        )
      invites.Declined(reason) -> stub(293, string.inspect(reason))
    }
  }
  let capability =
    ui_socket.invite_capability(ui_socket.role_of(attachment), origin, fn(_) {
      invites.Declined(invites.Unavailable)
    })
  case
    capability,
    ui_socket.role_of(attachment),
    req.get_header(request, "x-invite-force")
  {
    Some(_), _, _ -> ask()
    None, _, Ok(_) -> ask()
    None, ui_socket.Operating, Error(Nil)
    | None, ui_socket.Owning, Error(Nil)
    -> stub(294, "no capability")
    None, ui_socket.Observing, Error(Nil) -> stub(295, "no capability")
  }
}

// The Insights door a fixture's daemon is started with: on for the one mode
// that asks the feed, and off for every other.
fn insights_for(serving: Upgrade) -> insight_door.Door {
  case serving {
    Insighting(development) -> {
      let assert Ok(door) = insight_door.start(development)
        as "the door's counting process starts"
      door
    }
    Stubbed | Real | Pictured | Switching | Signing | Inviting | Granting ->
      insight_door.off()
  }
}

// The home's upgrade as the socket hands the page its Insights capability, and
// the read that capability makes.
fn insighted(
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
) {
  let standing = ui_socket.home_standing(attachment, seen)

  case ui_socket.home_insights_capability(attachment, standing, open) {
    None -> stub(280, "no capability")
    Some(held) -> {
      let answers = process.new_subject()
      held.read(fn(context) { process.send(answers, context) })
      let assert Ok(context) = process.receive(answers, 800)
        as "the read answers"
      let named = fn(kind, ids) { kind <> " " <> string.join(ids, ",") }

      stub(
        280,
        string.join(
          [
            named(
              "sessions",
              list.map(context.sessions, fn(one) { one.session }),
            ),
            named("heads", list.map(context.heads, fn(one) { one.session })),
            named("rows", list.map(context.rows, fn(one) { one.session })),
          ],
          "\n",
        ),
      )
    }
  }
}

// The home's upgrade as the daemon's socket asks it: the read the home
// component makes (`ui_socket.home_listing`), answered as status 280 and, one
// to a line, the principal, the ceiling the router handed over and what the
// read found. A request that carries `x-revoke-between` names a credential
// that is revoked after the first read and before a second, which is the
// home's next read after access was taken away; both answers are in the body.
fn homed(
  state_root: String,
  request,
  attachment: server.HomeAttachment(String),
  open: fn() -> Result(Int, Nil),
  ceiling: access.Role,
  visit: option.Option(server.Visit),
) {
  let read = fn() {
    case ui_socket.home_listing(attachment, open, fn(_) { Nil }) {
      home.Listed(entries) ->
        "listed " <> string.join(list.map(entries, fn(entry) { entry.id }), ",")
      home.Unread -> "unread"
      home.Closed(reason) -> "closed " <> ending.reason(reason)
    }
  }
  let first = read()
  let reads = case req.get_header(request, "x-revoke-between") {
    Ok(token) -> {
      revoke(state_root, token)
      [first, read()]
    }
    Error(Nil) -> [first]
  }
  let who = case ceiling {
    access.Operator -> "operator"
    access.Observer -> "observer"
  }
  let visiting = case visit {
    Some(server.Visit(orchestrator:, session:)) -> [
      "visit " <> orchestrator <> " " <> session,
    ]
    None -> []
  }
  stub(
    280,
    string.join(
      list.flatten([[attachment.principal.id, who], reads, visiting]),
      "\n",
    ),
  )
}

// The home's upgrade as the sign-in controls ask: the daemon's own functions
// with the standing built from the page's grant, for the asks the request's
// headers name. A listing is 281 and one line for each login; a sign-out is 282
// or 283 and the reason; a link is 284 and the whole address, or 283 and the
// reason, or 289 for a page the socket would hand no capability.
fn signing_from_home(
  tickets,
  request,
  attachment: server.HomeAttachment(String),
  seen: server.PageGrant,
  open: fn() -> Result(Int, Nil),
) {
  let standing = ui_socket.home_standing(attachment, seen)

  // `x-login-ended` asks as a page whose login ran out a moment ago would, for
  // a test that cannot wait thirty days.
  let standing = case req.get_header(request, "x-login-ended") {
    Ok(_) ->
      ui_socket.Standing(
        ..standing,
        login: option.map(standing.login, fn(issuer) {
          ui_sessions.Issuer(..issuer, expires_at_ms: 0)
        }),
      )
    Error(Nil) -> standing
  }
  let answer = case
    req.get_header(request, "x-sign-out"),
    req.get_header(request, "x-sign-out-all"),
    req.get_header(request, "x-device-link"),
    req.get_header(request, "x-signins")
  {
    Ok(fingerprint), _, _, _ ->
      case
        ui_socket.sign_out_for(
          standing,
          tickets,
          attachment.epoch,
          open,
          fingerprint,
        )
      {
        signins.Revoked -> stub(282, "revoked")
        signins.Linked(_) -> stub(283, "unexpected")
        signins.Declined(reason) -> stub(283, string.inspect(reason))
      }
    Error(Nil), Ok(_), _, _ ->
      case
        ui_socket.sign_out_all_for(standing, tickets, attachment.epoch, open)
      {
        signins.Revoked -> stub(282, "revoked")
        signins.Linked(_) -> stub(283, "unexpected")
        signins.Declined(reason) -> stub(283, string.inspect(reason))
      }
    Error(Nil), Error(Nil), Ok(_), _ -> {
      let ask = fn() {
        ui_socket.device_link_for(standing, tickets, open, seen.address)
      }
      let capability = ui_socket.device_capability(seen.grant.origin, ask)
      let forced = result.is_ok(req.get_header(request, "x-device-force"))
      case capability, forced {
        None, False -> stub(289, "no capability")
        Some(_), _ | None, True ->
          case ask() {
            signins.Linked(address) -> stub(284, address)
            signins.Revoked -> stub(283, "unexpected")
            signins.Declined(reason) -> stub(283, string.inspect(reason))
          }
      }
    }
    Error(Nil), Error(Nil), Error(Nil), _ ->
      case ui_socket.signins_read(standing, open) {
        signins.Listed(rows) ->
          stub(
            281,
            string.join(
              list.map(rows, fn(row) {
                string.join(
                  [
                    row.fingerprint,
                    int.to_string(row.issued_at_ms),
                    string.inspect(row.last_resumed_ms),
                    string.inspect(row.expires_at_ms),
                    string.inspect(row.issued_by),
                  ],
                  "|",
                )
              }),
              "\n",
            ),
          )
        signins.Unread -> stub(281, "unread")
      }
  }
  with_page(answer, seen)
}

// Revokes the credential `token` names, as the owner's administration would.
fn revoke(state_root: String, token: String) -> Nil {
  let assert Ok(digest) =
    token
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the digest is valid"
  let assert Ok(store) = catalogue.open(state_root <> "/catalogue.db")
    as "fixture administration opens the durable catalogue"
  assert access.revoke_credential(store, digest) == Ok(Nil)
  assert catalogue.close(store) == Ok(Nil)
  Nil
}

fn stub(status: Int, text: String) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
}

/// One HTTP response: its status, its headers (lowercased names), its body as
/// text where it is text, and its body's bytes.
type Answer {
  Answer(
    status: Int,
    headers: List(#(String, String)),
    body: String,
    raw: BitArray,
  )
}

// A raw GET, so a test can send any Host, Origin, Sec-Fetch-Site or cookie
// a browser or an attacker might.
fn get(port: Int, path: String, headers: List(#(String, String))) -> Answer {
  send_request(port, "GET", path, headers, "")
}

// A raw request with a method and a body, which `get` is the bodyless case of.
// The caller writes every header, `Content-Length` included, so a test can send
// the sizes and types a form, a script or an attacker might.
fn send_request(
  port: Int,
  method: String,
  path: String,
  headers: List(#(String, String)),
  body: String,
) -> Answer {
  send_request_within(port, method, path, headers, body, fixture_body_ms)
}

// One deadline covers connection, headers and body. Functional requests use the
// managed fixture's existing lifetime; explicit timing probes retain their bound.
fn send_request_within(
  port: Int,
  method: String,
  path: String,
  headers: List(#(String, String)),
  body: String,
  within_ms: Int,
) -> Answer {
  let deadline = bootstrap.monotonic_time_ms() + within_ms
  let assert Ok(socket) =
    ffi_daemon_socket.connect(
      #(127, 0, 0, 1),
      port,
      [ffi_ws.Binary, ffi_ws.Active(False)],
      response_remaining(deadline),
    )
    as "raw TCP client connects"
  let lines =
    list.map(headers, fn(header) { header.0 <> ": " <> header.1 <> "\r\n" })
  let request =
    method
    <> " "
    <> path
    <> " HTTP/1.1\r\n"
    <> string.concat(lines)
    <> "\r\n"
    <> body
  assert ffi_daemon_socket.send(socket, bit_array.from_string(request))
    == Ok(Nil)
  let assert Ok(#(head, buffered)) = read_response_head(socket, <<>>, deadline)
    as "the complete response head arrives inside the request deadline"
  let assert [status_line, ..header_lines] = string.split(head, "\r\n")
    as "a status line"
  let assert [_, code, ..] = string.split(status_line, " ") as "a status code"
  let assert Ok(status) = int.parse(code) as "a numeric status"
  let parsed =
    list.filter_map(header_lines, fn(line) {
      case string.split_once(line, ": ") {
        Ok(#(name, value)) -> Ok(#(string.lowercase(name), value))
        Error(Nil) -> Error(Nil)
      }
    })
  let length =
    list.key_find(parsed, "content-length")
    |> result.try(int.parse)
    |> result.unwrap(0)
  let raw = case length > 0 && status != 101 {
    True -> {
      let present = int.min(length, bit_array.byte_size(buffered))
      let assert Ok(prefix) = bit_array.slice(buffered, 0, present)
        as "the buffered body prefix stays within Content-Length"
      case present == length {
        True -> prefix
        False -> {
          let assert Ok(suffix) =
            ffi_ws.tcp_receive(
              socket,
              length - present,
              response_remaining(deadline),
            )
            as "the remaining body arrives inside the request deadline"
          <<prefix:bits, suffix:bits>>
        }
      }
    }
    False -> <<>>
  }
  let _ = ffi_ws.tcp_close(socket)
  Answer(status, parsed, result.unwrap(bit_array.to_string(raw), ""), raw)
}

fn response_remaining(deadline: Int) -> Int {
  int.max(0, deadline - bootstrap.monotonic_time_ms())
}

// Chunk reads avoid a socket call per header byte. The split retains any body
// bytes coalesced with the final header chunk, without interpreting them as text.
fn read_response_head(socket, accumulated: BitArray, deadline: Int) {
  case split_response_head(accumulated, 0) {
    Ok(head) -> Ok(head)
    Error(Nil) -> {
      use _ <- result.try(case response_remaining(deadline) > 0 {
        True -> Ok(Nil)
        False -> Error(Nil)
      })
      use chunk <- result.try(
        ffi_ws.tcp_receive(socket, 0, response_remaining(deadline))
        |> result.map_error(fn(_) { Nil }),
      )
      read_response_head(socket, <<accumulated:bits, chunk:bits>>, deadline)
    }
  }
}

fn split_response_head(buffer: BitArray, offset: Int) {
  case buffer {
    <<head:bytes-size(offset), "\r\n\r\n":utf8, body:bits>> -> {
      let assert Ok(head) = bit_array.to_string(head)
        as "the response head is UTF-8"
      Ok(#(head, body))
    }
    <<_:bytes-size(offset), _:size(32), _:bits>> ->
      split_response_head(buffer, offset + 1)
    _ -> Error(Nil)
  }
}

// A raw upgrade must leave the first WebSocket frame on the socket. This path
// deliberately reads exactly through the header terminator and no further.
fn read_head(socket, accumulated: String) -> String {
  case string.split_once(accumulated, "\r\n\r\n") {
    Ok(#(head, _)) -> head
    Error(Nil) -> {
      let assert Ok(byte) = ffi_ws.tcp_receive(socket, 1, 1000)
        as "the response head arrives"
      let assert Ok(text) = bit_array.to_string(byte) as "the head is ASCII"
      read_head(socket, accumulated <> text)
    }
  }
}

// Functional replies share the managed fixture's lifetime. A split header may
// wait longer than a second, and its final chunk may already carry binary data.
pub fn a_functional_http_read_waits_for_chunks_and_keeps_body_bytes_test() {
  let assert Ok(listener) =
    ffi_ws.tcp_listen(0, [ffi_ws.Binary, ffi_ws.Active(False)])
    as "the response fixture has a private listener"
  let assert Ok(port) = ffi_ws.tcp_port(listener)
    as "the response fixture's ephemeral port is known"
  let body = <<0, 255, 13, 10, 128>>
  let outcomes =
    weft.new([
      fn() {
        let answer = get(port, "/", [host(port)])
        assert answer.status == 200
        assert list.key_find(answer.headers, "x-test") == Ok("split")
        assert answer.raw == body
        Ok(Nil)
      },
      fn() {
        let assert Ok(peer) = ffi_ws.tcp_accept(listener, fixture_body_ms)
          as "the reader connects to its response fixture"
        let assert Ok(_) = ffi_ws.tcp_receive(peer, 0, fixture_body_ms)
          as "the fixture receives the request before replying"
        assert ffi_daemon_socket.send(peer, <<
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Test: ":utf8,
          >>)
          == Ok(Nil)

        // This separates the header across the old per-byte receive bound.
        process.sleep(1200)
        assert ffi_daemon_socket.send(peer, <<"split\r\n\r\n":utf8, body:bits>>)
          == Ok(Nil)
        let _ = ffi_ws.tcp_close(peer)
        Ok(Nil)
      },
    ])
    |> weft.deadline(fixture_body_ms)
    |> weft.start
  let _ = ffi_ws.tcp_close(listener)
  let assert [weft.Completed(0, Nil), weft.Completed(1, Nil)] = outcomes
    as "both response peers finish within the unchanged fixture lifetime"
}

fn field(value, key) {
  let assert json.Object(fields) = value as "an object"
  list.key_find(fields, key)
}

fn create_session(ready: root.Ready(String), key: String, seed: Int) -> String {
  create_session_in(ready, key, seed, ready.state_root)
}

// A session in the given workspace, resident when this returns.
fn create_session_in(
  ready: root.Ready(String),
  key: String,
  seed: Int,
  workspace: String,
) -> String {
  let assert Ok(created) =
    manager.create(
      ready.registry,
      manager.Creation(
        key,
        workspace,
        key,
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
  let id = created.registration.id
  let assert poll.Answered(_) =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.resolve(ready.registry, id) {
        Ok(instance) -> poll.Done(instance)
        Error(_) -> poll.Retry
      }
    })
    as "the session becomes resident"
  id
}

// A ticket for an observer's page of `session` from `credential`'s own
// control connection.
fn link(port: Int, credential: String, session: String) -> String {
  link_for(port, credential, session, [])
}

// A ticket for an operator's page, as `loom ui --operate` asks for one.
fn operate(port: Int, credential: String, session: String) -> String {
  link_for(port, credential, session, [#("page", json.String("operator"))])
}

fn link_for(
  port: Int,
  credential: String,
  session: String,
  page: List(#(String, json.JsonValue)),
) -> String {
  let #(socket, _) = daemon_server_test.connect(port, credential, "/v2/control")
  let _hello = daemon_server_test.frame(socket, within_ms: 1000)
  let reply =
    daemon_server_test.send(
      socket,
      1,
      "ui.link",
      json.Object([#("session_id", json.String(session)), ..page]),
      within_ms: 1000,
    )
  let _ = ffi_ws.tcp_close(socket)
  let assert Ok(body) = field(reply, "body") as "the reply has a body"
  let assert Ok(json.String(path)) = field(body, "path") as "a link"
  assert field(body, "expires_in_ms") == Ok(json.Int(60_000))
  path
}

fn host(port: Int) -> #(String, String) {
  #("host", "127.0.0.1:" <> int.to_string(port))
}

fn cookie_of(answer: Answer) -> String {
  let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
    as "the exchange sets a cookie"
  let assert Ok(#(pair, _)) = string.split_once(set, ";") as "attributes follow"
  let assert Ok(#("loom_ui", value)) = string.split_once(pair, "=")
    as "the cookie is loom_ui"
  value
}

fn exchange(port: Int, path: String) -> Answer {
  get(port, path, [host(port), #("sec-fetch-site", "none")])
}

/// What an exchange hands one tab: the cookie, the keyed page it moves to,
/// and the nonce it keeps.
type Entered {
  Entered(cookie: String, page: String, nonce: String)
}

fn entered(answer: Answer) -> Entered {
  assert answer.status == 200
  Entered(
    cookie: cookie_of(answer),
    page: attribute(answer.body, "data-next"),
    nonce: attribute(answer.body, "data-nonce"),
  )
}

fn enter(port: Int, path: String) -> Entered {
  entered(exchange(port, path))
}

// A link's address and its ticket, split where the query starts: the address
// is what the link's confirmation posts to, and the ticket is what it posts.
fn split_link(path: String) -> #(String, String) {
  let assert Ok(parts) = string.split_once(path, "?ticket=")
    as "the link carries a ticket"
  parts
}

// A raw `POST` of `body` to a link's exchange address, with its length
// declared, so a test can send the sender, type and body any page might.
fn press(
  port: Int,
  path: String,
  headers: List(#(String, String)),
  body: String,
) -> Answer {
  let length = #("content-length", int.to_string(string.byte_size(body)))
  send_request(port, "POST", split_link(path).0, [length, ..headers], body)
}

// The press on a link's confirmation, as the confirmation's own form sends it:
// a same-origin, URL-encoded post of the one `ticket` field. `more` carries
// the host.
fn confirm(port: Int, path: String, more: List(#(String, String))) -> Answer {
  press(
    port,
    path,
    [
      #("sec-fetch-site", "same-origin"),
      #("content-type", "application/x-www-form-urlencoded"),
      ..more
    ],
    "ticket=" <> split_link(path).1,
  )
}

fn attribute(body: String, name: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(body, name <> "=\"")
    as "the exchange page carries the attribute"
  let assert Ok(#(value, _)) = string.split_once(rest, "\"")
    as "the attribute is closed"
  value
}

// The keyed page, asked for as the exchange page's own move asks for it.
fn open_page(port: Int, entered: Entered) -> Answer {
  get(port, entered.page, [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("cookie", "loom_ui=" <> entered.cookie),
  ])
}

// The page's socket, with this origin, the cookie and `nonce` in the query
// Lustre's client runtime appends.
fn open_socket(port: Int, entered: Entered, nonce: String) -> Answer {
  get(port, entered.page <> "/ws?csrf-token=" <> nonce, [
    host(port),
    #("cookie", "loom_ui=" <> entered.cookie),
    #("origin", "http://127.0.0.1:" <> int.to_string(port)),
  ])
}

fn member(
  ready: root.Ready(String),
  name: String,
  session: String,
  role: access.Role,
) -> String {
  // A wire bearer is 64 lowercase hex characters, so the fixture's token is
  // the hash of a name-derived string rather than the string itself.
  let credential =
    { name <> "-token" }
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
  let assert Ok(digest) =
    credential
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "member digest is valid"
  let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
    as "fixture administration opens the durable catalogue"
  let assert Ok(principal) = access.create_member(store, name, name, digest)
    as "the member is created"
  assert access.grant(store, principal.id, session, role) == Ok(Nil)
  assert catalogue.close(store) == Ok(Nil)
  credential
}

// A member that already exists, given a role in another session.
fn also_holds(
  ready: root.Ready(String),
  member: String,
  session: String,
  role: access.Role,
) -> Nil {
  let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
    as "fixture administration opens the durable catalogue"
  assert access.grant(store, member, session, role) == Ok(Nil)
  assert catalogue.close(store) == Ok(Nil)
}

fn referrer_policy(answer: Answer) -> Result(String, Nil) {
  list.key_find(answer.headers, "referrer-policy")
}

pub fn without_ui_the_routes_do_not_exist_test() {
  daemon_server_test.fixture(fn(_, _, port, credential) {
    let session = "0198c0de-0000-7000-8000-000000000001"
    assert get(port, "/ui/sessions/" <> session, [host(port)]).status == 404
    assert get(port, "/ui/assets/web_client.css", [host(port)]).status == 404
    assert get(port, "/", [host(port)]).status == 404

    // The hello names no view, and a link is refused.
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let hello = daemon_server_test.frame(socket, within_ms: 1000)
    let assert Ok(body) = field(hello, "body") as "the hello has a body"
    assert field(body, "ui") == Error(Nil)
    let refused =
      daemon_server_test.send(
        socket,
        1,
        "ui.link",
        json.Object([#("session_id", json.String(session))]),
        within_ms: 1000,
      )
    let assert Ok(refusal) = field(refused, "body") as "a refusal body"
    assert field(refusal, "code") == Ok(json.String("unavailable"))
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn with_ui_the_hello_names_the_view_test() {
  fixture(fn(_, port, credential) {
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let hello = daemon_server_test.frame(socket, within_ms: 1000)
    let assert Ok(body) = field(hello, "body") as "the hello has a body"
    let assert Ok(view) = field(body, "ui") as "the hello names the view"
    assert field(view, "path") == Ok(json.String("/ui"))
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn a_ticket_becomes_a_keyed_page_once_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "once", 901)
    let path = link(port, credential, session)

    // A cross-site navigation cannot exchange it and does not spend it: it is
    // answered with the confirmation, which sets no cookie.
    let cross = get(port, path, [host(port), #("sec-fetch-site", "cross-site")])
    assert cross.status == 200
    assert list.key_find(cross.headers, "set-cookie") == Error(Nil)
    let absent = get(port, path, [host(port)])
    assert absent.status == 200
    assert list.key_find(absent.headers, "set-cookie") == Error(Nil)

    // The exchange answers 200, never a redirect, with the keyed page and
    // the nonce in its body, and a cookie scoped to the page key.
    let answer = exchange(port, path)
    assert string.contains(answer.body, "web_view_enter.js")
    assert list.key_find(answer.headers, "location") == Error(Nil)
    let page = entered(answer)
    assert string.starts_with(page.page, "/ui/p/")
    assert string.ends_with(page.page, "/sessions/" <> session)
    assert page.nonce != ""
    let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
      as "the cookie is set"
    assert string.contains(set, "HttpOnly")
    assert string.contains(set, "SameSite=Strict")
    let key_path = string.replace(page.page, "/sessions/" <> session, "")
    assert string.ends_with(set, "Path=" <> key_path)

    // Spent.
    assert exchange(port, path).status == 401

    // The cookie opens the keyed page; nothing else does, and the unkeyed
    // path holds no page at all.
    let opened = open_page(port, page)
    assert opened.status == 200
    assert string.contains(opened.body, "lustre-server-component")
    assert string.contains(opened.body, "web_view_page.js")
    assert !string.contains(opened.body, page.nonce)
    assert get(port, page.page, [host(port), #("sec-fetch-site", "none")]).status
      == 401
    assert get(port, page.page, [
        host(port),
        #("sec-fetch-site", "none"),
        #("cookie", "loom_ui=forged"),
      ]).status
      == 401
    assert get(port, "/ui/sessions/" <> session, [
        host(port),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
      == 404
  })
}

// A link opened from another app, as a phone's camera, a QR scanner or a chat
// app opens one, arrives `cross-site` or with no `Sec-Fetch-Site` at all. It is
// answered with a confirmation that spends nothing: one form that posts the
// ticket in a hidden field to the exchange's own address, under the policy that
// lets this origin's forms submit, uncached and sending no referrer. The press,
// a same-origin post, redeems it exactly as a first-party link would.
pub fn a_link_from_another_app_is_confirmed_before_it_is_spent_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "confirmed-link", 5301)
    let path = link(port, credential, session)
    let ticket = split_link(path).1
    let sites = [
      [#("sec-fetch-site", "cross-site")],
      [#("sec-fetch-site", "same-site")],
      [],
    ]
    list.each(sites, fn(site) {
      let offered = get(port, path, [host(port), ..site])
      assert offered.status == 200
      assert list.key_find(offered.headers, "set-cookie") == Error(Nil)
      assert list.key_find(offered.headers, "cache-control") == Ok("no-store")
      assert referrer_policy(offered) == Ok("no-referrer")
      let assert Ok(policy) =
        list.key_find(offered.headers, "content-security-policy")
        as "the confirmation carries the policy"
      assert string.contains(policy, "form-action 'self'")
      assert string.contains(
        offered.body,
        "method=\"post\" action=\"/ui/sessions/" <> session <> "\"",
      )
      assert string.contains(
        offered.body,
        "<input type=\"hidden\" name=\"ticket\" value=\"" <> ticket <> "\">",
      )
      assert string.contains(offered.body, "a page for one session")
      assert !string.contains(offered.body, "thirty days")

      // The ticket is in the field and nowhere else, so in no URL.
      assert list.length(string.split(offered.body, ticket)) == 2
      assert !string.contains(offered.body, "?ticket=")
      assert !string.contains(offered.body, "<script")
    })

    // Three loads spent nothing: the press redeems, under the policy every
    // other answer has, and the page it hands over opens.
    let answer = confirm(port, path, [host(port)])
    let page = entered(answer)
    assert string.ends_with(page.page, "/sessions/" <> session)
    let assert Ok(policy) =
      list.key_find(answer.headers, "content-security-policy")
      as "the exchange carries the policy"
    assert string.contains(policy, "form-action 'none'")
    assert open_page(port, page).status == 200

    // Spent. Neither the press nor the link opens a second page, and a spent
    // link from another app is told it has expired rather than offered a
    // button that cannot work.
    assert confirm(port, path, [host(port)]).status == 401
    assert exchange(port, path).status == 401
    let dead = get(port, path, [host(port), #("sec-fetch-site", "cross-site")])
    assert dead.status == 401
    assert !string.contains(dead.body, "name=\"ticket\"")
  })
}

// The press is this origin's own form and nothing else. A post from another
// site or another loopback port, one that says nothing of its origin, `none`
// (nobody types a post), a body that is not a declared form, and a form that
// does not hold exactly one ticket-shaped field are each refused before the
// ticket is asked about, so the link still opens afterwards.
pub fn only_a_same_origin_form_press_redeems_a_confirmed_link_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "pressed-link", 5302)
    let path = link(port, credential, session)
    let ticket = split_link(path).1
    let body = "ticket=" <> ticket
    let form = #("content-type", "application/x-www-form-urlencoded")
    let from = fn(site) {
      press(port, path, [host(port), form, ..site], body).status
    }
    assert from([#("sec-fetch-site", "cross-site")]) == 403
    assert from([#("sec-fetch-site", "same-site")]) == 403
    assert from([#("sec-fetch-site", "none")]) == 403
    assert from([]) == 403

    // A same-origin post that is not the confirmation's form.
    let same = #("sec-fetch-site", "same-origin")
    let shaped = fn(headers, sent) { press(port, path, headers, sent).status }
    assert shaped([host(port), same, #("content-type", "text/plain")], body)
      == 400
    assert shaped([host(port), same], body) == 400
    assert shaped([host(port), same, form], body <> "&x=1") == 400
    assert shaped([host(port), same, form], "nonce=" <> ticket) == 400
    assert shaped([host(port), same, form], "ticket=0f") == 400
    assert shaped([#("host", "evil.example"), same, form], body) == 403

    // None of them spent it: the link still opens.
    let page = enter(port, path)
    assert string.ends_with(page.page, "/sessions/" <> session)
  })
}

// Only a navigation from this origin, or from outside any page, reaches a
// keyed page: no other site and no other loopback port can frame or open it
// in front of the person.
pub fn a_keyed_page_needs_a_first_party_navigation_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "navigation", 906)
    let page = enter(port, link(port, credential, session))
    let from = fn(site) {
      get(port, page.page, [
        host(port),
        #("sec-fetch-site", site),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
    }
    assert from("same-origin") == 200
    assert from("none") == 200
    assert from("same-site") == 403
    assert from("cross-site") == 403
    assert get(port, page.page, [
        host(port),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
      == 403
  })
}

// A cookie is honoured only under the key it was issued with: another live
// page's key, with this page's cookie, is refused.
pub fn a_valid_cookie_under_another_key_is_refused_test() {
  fixture(fn(ready, port, credential) {
    let first = create_session(ready, "first-key", 907)
    let second = create_session(ready, "second-key", 908)
    let one = enter(port, link(port, credential, first))
    let two = enter(port, link(port, credential, second))
    let key_of = fn(entered: Entered, session) {
      string.replace(entered.page, "/sessions/" <> session, "")
    }

    // The first page's cookie on the first session's path under the second
    // page's key.
    let crossed = key_of(two, second) <> "/sessions/" <> first
    assert get(port, crossed, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> one.cookie),
      ]).status
      == 401
    assert get(port, crossed <> "/ws?csrf-token=" <> one.nonce, [
        host(port),
        #("cookie", "loom_ui=" <> one.cookie),
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 401
    assert open_page(port, one).status == 200
  })
}

// A server on another loopback port that knows the key can plant a
// `loom_ui` cookie under a longer path, which the browser sends first. The
// planted value names no UI session, so the real one behind it still opens
// the page and its socket.
pub fn a_planted_cookie_does_not_shadow_the_real_one_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "planted", 912)
    let page = enter(port, operate(port, credential, session))
    let both = #("cookie", "loom_ui=planted; loom_ui=" <> page.cookie)
    assert get(port, page.page, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        both,
      ]).status
      == 200
    assert get(port, page.page <> "/ws?csrf-token=" <> page.nonce, [
        host(port),
        both,
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 298
    assert get(port, page.page, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=planted"),
      ]).status
      == 401
  })
}

pub fn the_socket_needs_origin_cookie_key_and_nonce_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "socket", 902)
    let page = enter(port, link(port, credential, session))
    let socket = page.page <> "/ws?csrf-token=" <> page.nonce
    let with_cookie = #("cookie", "loom_ui=" <> page.cookie)
    let origin = "http://127.0.0.1:" <> int.to_string(port)

    // A rebinding attack's host is refused before anything else.
    assert get(port, socket, [#("host", "evil.example"), with_cookie]).status
      == 403

    // This origin, and nothing else.
    assert get(port, socket, [host(port), with_cookie]).status == 403
    assert get(port, socket, [
        host(port),
        with_cookie,
        #("origin", "http://evil.example"),
      ]).status
      == 403

    // The nonce the exchange handed this tab, and nothing else.
    assert get(port, page.page <> "/ws", [
        host(port),
        with_cookie,
        #("origin", origin),
      ]).status
      == 403
    assert open_socket(port, page, "forged").status == 403
    assert open_socket(port, page, page.nonce <> "0").status == 403

    // With all of them, the upgrade is reached as an observer, although the
    // ticket was minted by the owner: an observer's page is the default.
    assert open_socket(port, page, page.nonce).status == 299
  })
}

// The ceiling caps and never grants: an operator's page is an operator's for
// the owner and for an operator, and an observer's for an observer.
pub fn an_operators_page_caps_the_membership_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "operate", 909)
    let as_owner = enter(port, operate(port, credential, session))
    assert open_socket(port, as_owner, as_owner.nonce).status == 298

    let operator = member(ready, "ui-operator", session, access.Operator)
    let as_operator = enter(port, operate(port, operator, session))
    assert open_socket(port, as_operator, as_operator.nonce).status == 298

    let observer = member(ready, "ui-observer", session, access.Observer)
    let as_observer = enter(port, operate(port, observer, session))
    assert open_socket(port, as_observer, as_observer.nonce).status == 299

    // A page asked for without `--operate` stays an observer's.
    let plain = enter(port, link(port, operator, session))
    assert open_socket(port, plain, plain.nonce).status == 299
  })
}

// The policy protocol-change/051 specifies, spelled out rather than taken
// from `page.content_security_policy`, so that a change to it fails here and
// has to be argued in a protocol proposal. Protocol-change/091 adds only
// same-origin frames; script and stylesheet sources remain unchanged.
fn policy(port: Int) -> String {
  "default-src 'none'; script-src 'self'; style-src 'self'; "
  <> "frame-src 'self'; style-src-attr 'unsafe-inline'; connect-src 'self' ws://127.0.0.1:"
  <> int.to_string(port)
  <> "; img-src 'self'; base-uri 'none'; form-action 'none'; "
  <> "frame-ancestors 'none'"
}

// Every asset is served from the file its application ships, byte for byte,
// under the unchanged policy; the scripts keep the nonce under the item name
// the page module names.
pub fn the_assets_are_the_priv_files_under_the_unchanged_policy_test() {
  fixture(fn(_ready, port, _credential) {
    let javascript = "text/javascript; charset=utf-8"
    let assets = [
      #(page.stylesheet_asset, "text/css; charset=utf-8", page.static_file),
      #(page.enter_asset, javascript, page.static_file),
      #(page.page_asset, javascript, page.static_file),
      #(page.root_asset, javascript, page.static_file),
      #(page.client_asset, javascript, page.static_file),
      #(page.favicon_asset, "image/svg+xml", page.static_file),
      #(page.runtime_asset, javascript, fn(_) { page.runtime_file() }),
    ]
    list.each(assets, fn(asset) {
      let #(name, content_type, file) = asset
      let answer = get(port, page.asset_path(name), [host(port)])
      assert answer.status == 200
      assert list.key_find(answer.headers, "content-type") == Ok(content_type)
      assert list.key_find(answer.headers, "content-security-policy")
        == Ok(policy(port))
      assert list.key_find(answer.headers, "x-content-type-options")
        == Ok("nosniff")
      let assert Ok(path) = file(name) as "the asset has a priv path"
      let assert Ok(on_disk) = simplifile.read(path) as "the priv file reads"
      assert answer.body == on_disk
    })
    list.each([page.enter_asset, page.page_asset], fn(name) {
      let answer = get(port, page.asset_path(name), [host(port)])
      assert string.contains(answer.body, "\"" <> page.nonce_item <> "\"")
    })
  })
}

// The root page (protocol-change/052, the addendum on the root page) goes
// through the same host admission as every `/ui` request, so it answers a
// loopback name, a `.localhost` name and a listed origin, and refuses any
// other `Host`. It carries the view's policy, names its script as an external
// file, holds no inline script, and sets no cookie.
pub fn the_root_page_is_admitted_like_every_view_request_test() {
  fixture(fn(_ready, port, _credential) {
    let loopback = get(port, "/", [host(port)])
    assert loopback.status == 200
    assert list.key_find(loopback.headers, "content-type")
      == Ok("text/html; charset=utf-8")
    assert list.key_find(loopback.headers, "content-security-policy")
      == Ok(policy(port))
    assert list.key_find(loopback.headers, "set-cookie") == Error(Nil)
    assert list.key_find(loopback.headers, "cache-control") == Ok("no-store")
    assert string.contains(
      loopback.body,
      "<script src=\"" <> page.asset_path(page.root_asset) <> "\">",
    )
    assert !string.contains(loopback.body, "<script>")
    assert string.contains(loopback.body, "Run this in a terminal")
    assert string.contains(loopback.body, "text=\"loom ui\"")
    assert !string.contains(loopback.body, "--device")

    // The page is the same document for every loopback name, and its policy
    // names the socket origin of the name it was reached by.
    let named = "loom.localhost:" <> int.to_string(port)
    let localhost = get(port, "/", [#("host", named)])
    assert localhost.status == 200
    assert localhost.body == loopback.body
    assert list.key_find(localhost.headers, "content-security-policy")
      == Ok(string.replace(
        policy(port),
        "ws://127.0.0.1:",
        "ws://loom.localhost:",
      ))

    // A listed origin is told the device command, and gets the wss policy.
    let remote = get(port, "/", [#("host", remote_host)])
    assert remote.status == 200
    assert list.key_find(remote.headers, "set-cookie") == Error(Nil)
    assert string.contains(remote.body, "text=\"loom ui --device\"")
    let assert Ok(remote_policy) =
      list.key_find(remote.headers, "content-security-policy")
      as "the listed origin's page carries the policy"
    assert string.contains(
      remote_policy,
      "connect-src 'self' wss://" <> remote_host,
    )
  })
}

pub fn the_root_page_refuses_other_hosts_and_methods_test() {
  fixture(fn(_ready, port, _credential) {
    list.each(
      [
        "evil.example",
        "localhost.evil.example",
        "evil.example.localhost.",
        ".localhost",
        "loom.test.example:9999",
      ],
      fn(name) {
        let answer = get(port, "/", [#("host", name)])
        assert answer.status == 403
        assert answer.body == "forbidden host"
        assert list.key_find(answer.headers, "set-cookie") == Error(Nil)
        assert string.contains(
          result.unwrap(
            list.key_find(answer.headers, "content-security-policy"),
            "",
          ),
          "default-src 'none'",
        )
      },
    )

    // Only a GET reaches the page; nothing else under the root exists.
    let posted =
      send_request(
        port,
        "POST",
        "/",
        [host(port), #("content-length", "0")],
        "",
      )
    assert posted.status == 404
    assert get(port, "/elsewhere", [host(port)]).status == 404
  })
}

// The root script reads only the entries `web_view_enter.js` writes, under the
// same item prefix, and only moves to a resume page.
pub fn the_root_script_reads_the_logins_the_enter_script_keeps_test() {
  fixture(fn(_ready, port, _credential) {
    let script = get(port, page.asset_path(page.root_asset), [host(port)])
    assert script.status == 200
    assert string.contains(script.body, "loom\\.login\\.")
    assert string.contains(script.body, "/ui/l/")
    assert string.contains(script.body, "try {")
    let enter = get(port, page.asset_path(page.enter_asset), [host(port)])
    assert string.contains(enter.body, page.login_nonce_item)
  })
}

// The tab keeps one nonce per keyed page (protocol-change/051, the addendum on
// navigation), so Back can return to a page and find its own. Both scripts
// build the item name from the prefix and the page's key; neither spells the
// bare, one-per-tab name, which a later page would overwrite. The bundle
// navigates with `location.assign`, and no component of it replaces the
// location.
pub fn the_nonce_is_kept_per_page_and_the_bundle_assigns_the_location_test() {
  list.each([page.enter_asset, page.page_asset], fn(name) {
    let assert Ok(path) = page.static_file(name) as "the script has a priv path"
    let assert Ok(script) = simplifile.read(path) as "the script reads"
    assert string.contains(script, "\"" <> page.nonce_item <> "\" + ")
    assert !string.contains(script, "\"loom-page-nonce\"")
  })

  let assert Ok(path) = page.static_file(page.client_asset)
    as "the bundle has a priv path"
  let assert Ok(bundle) = simplifile.read(path) as "the bundle reads"
  assert string.contains(bundle, "location.assign(")
  assert !string.contains(bundle, "location.replace(")
  assert string.contains(bundle, "history.back()")
}

// The shell's fallback paragraph is removed once the component has mounted, so
// text extraction never reads a false disconnect from a connected page, and it
// stays when the component never mounts.
pub fn the_page_script_removes_the_fallback_once_the_component_mounts_test() {
  fixture(fn(_ready, port, _credential) {
    let script = get(port, "/ui/assets/web_view_page.js", [host(port)])
    assert script.status == 200
    assert string.contains(script.body, "\"lustre:mount\"")
    assert string.contains(script.body, "querySelector(\"loom-waiting\")")
    assert string.contains(script.body, "waiting.remove()")
  })
}

// The page's bundles are served at fixed, unversioned URLs, so a browser that
// kept one across a daemon rebuild would run the old client against the new
// daemon. Every asset is `no-store`, which a browser never reuses, and this
// holds each of the ones a page loads to it.
pub fn every_script_and_the_stylesheet_are_served_uncached_test() {
  fixture(fn(_ready, port, _credential) {
    list.each(
      [
        "web_client.mjs",
        "web_client.css",
        "web_view_page.js",
        "web_view_enter.js",
        "lustre-server-component-5.7.1.mjs",
      ],
      fn(name) {
        let asset = get(port, "/ui/assets/" <> name, [host(port)])
        assert asset.status == 200
        assert list.key_find(asset.headers, "cache-control") == Ok("no-store")
        assert list.key_find(asset.headers, "etag") == Error(Nil)
      },
    )
  })
}

// Referrer-Policy is load-bearing: the exchange's URL carries the ticket and
// the page's carries its key, and neither may leave in a Referer.
pub fn every_document_and_script_withholds_the_referrer_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "referrer", 910)
    let answer = exchange(port, link(port, credential, session))
    assert referrer_policy(answer) == Ok("no-referrer")
    let page = entered(answer)
    assert referrer_policy(open_page(port, page)) == Ok("no-referrer")
    let enter_script = get(port, "/ui/assets/web_view_enter.js", [host(port)])
    assert enter_script.status == 200
    assert referrer_policy(enter_script) == Ok("no-referrer")
    let page_script = get(port, "/ui/assets/web_view_page.js", [host(port)])
    assert page_script.status == 200
    assert referrer_policy(page_script) == Ok("no-referrer")

    // A refusal carries the policy too.
    let refused = get(port, page.page, [host(port)])
    assert refused.status == 403
    assert referrer_policy(refused) == Ok("no-referrer")
    let assert Ok(policy) =
      list.key_find(refused.headers, "content-security-policy")
      as "a refusal carries the policy"
    assert string.contains(policy, "form-action 'none'")
    assert get(port, "/ui/assets/elsewhere.js", [host(port)]).status == 404
  })
}

/// The Mermaid child receives a sandboxing policy independent of the parent.
pub fn mermaid_asset_routes_keep_the_child_policy_isolated_test() {
  fixture(fn(_ready, port, _credential) {
    let frame = get(port, "/ui/assets/mermaid.html", [host(port)])
    assert frame.status == 200
    assert list.key_find(frame.headers, "content-security-policy")
      == Ok(page.mermaid_content_security_policy)

    // Replaced, not appended: a second page policy's frame-ancestors 'none'
    // would stop the frame from loading at all (protocol-change/091).
    assert list.count(frame.headers, fn(header) {
        header.0 == "content-security-policy"
      })
      == 1
    assert string.contains(frame.body, "/ui/assets/mermaid.js")
    assert string.contains(
      page.mermaid_content_security_policy,
      "sandbox allow-scripts",
    )
    assert string.contains(
      page.mermaid_content_security_policy,
      "connect-src 'none'",
    )
    assert string.contains(
      page.mermaid_content_security_policy,
      "frame-ancestors 'self'",
    )
    let script = get(port, "/ui/assets/mermaid.js", [host(port)])
    assert script.status == 200
    assert string.contains(script.body, "securityLevel")
    assert list.key_find(script.headers, "content-security-policy")
      == Ok(policy(port))
    assert !string.contains(
      page.mermaid_content_security_policy,
      "allow-same-origin",
    )
  })
}

// Protocol-change/051, the addendum on several pages: a second exchange for
// the same principal and session opens a second page and leaves the first
// open. Each keeps its own cookie, key and nonce, so neither page's
// credentials reach the other's socket.
pub fn a_second_exchange_leaves_the_first_page_open_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "several", 911)
    let first = enter(port, link(port, credential, session))
    assert open_page(port, first).status == 200
    let second = enter(port, link(port, credential, session))
    assert open_page(port, second).status == 200
    assert open_page(port, first).status == 200
    assert first.cookie != second.cookie
    assert first.page != second.page
    assert first.nonce != second.nonce

    // A page's nonce opens no socket for another page's cookie.
    assert open_socket(port, first, first.nonce).status == 299
    assert open_socket(port, second, second.nonce).status == 299
    assert open_socket(port, first, second.nonce).status == 403
  })
}

// The fifth link for one principal and session is redeemed, and ends the
// oldest of the four pages already open. The other three stay open and the
// ended one is answered as an ended page.
pub fn a_page_past_the_cap_ends_only_the_oldest_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "capped", 923)
    let held =
      list.repeat(Nil, ending.max_pages)
      |> list.map(fn(_) { enter(port, link(port, credential, session)) })
    list.each(held, fn(page) {
      assert open_page(port, page).status == 200
    })

    let newest = enter(port, link(port, credential, session))
    assert open_page(port, newest).status == 200
    let assert [oldest, ..rest] = held
    let ended = open_page(port, oldest)
    assert ended.status == 401
    assert string.contains(ended.body, ending.headline(ending.PageEnded))
    assert open_socket(port, oldest, oldest.nonce).status == 401
    list.each(rest, fn(page) {
      assert open_page(port, page).status == 200
    })
  })
}

// The reload of a page that ended answers with the ending and what to do,
// in the fixed words, not the bare status text it once did. A reload cannot
// bring the page back, so the words say to ask for a fresh link. A cookie
// that names no live UI session is what an expired or forgotten page sends.
pub fn an_ended_pages_reload_says_it_ended_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "ended", 921)
    let first = enter(port, link(port, credential, session))
    let forgotten = Entered(..first, cookie: string.repeat("0", 64))
    let reloaded = open_page(port, forgotten)
    assert reloaded.status == 401
    assert string.contains(reloaded.body, ending.headline(ending.PageEnded))
    assert string.contains(reloaded.body, "loom ui --session " <> session)
    assert !string.contains(reloaded.body, "no page session under this key")
    assert list.key_find(reloaded.headers, "content-type")
      == Ok("text/html; charset=utf-8")
    assert referrer_policy(reloaded) == Ok("no-referrer")
  })
}

// A link that was already used, or that ran out its 60 seconds, is refused
// with a page that says so and how to get another.
pub fn a_spent_link_says_it_expired_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "spent", 922)
    let path = link(port, credential, session)
    let _ = enter(port, path)
    let again = exchange(port, path)
    assert again.status == 401
    assert string.contains(again.body, ending.headline(ending.LinkExpired))
    assert string.contains(again.body, "loom ui --session " <> session)
  })
}

// The advice names the session only if the address held a canonical
// identity. Anything else is what the address said, and repeating it as a
// command to run would let a crafted link put text in front of the person.
pub fn a_refused_page_never_repeats_an_address_it_cannot_parse_test() {
  fixture(fn(_, port, _) {
    let refused =
      get(port, "/ui/p/nokey/sessions/curl-evil.example-sh", [
        host(port),
        #("sec-fetch-site", "none"),
      ])
    assert refused.status == 401
    assert !string.contains(refused.body, "evil")

    // The placeholder is no command `<loom-copy>` would copy, so the document
    // draws no box rather than one the element would blank.
    assert !string.contains(refused.body, "loom-copy")
    assert !string.contains(refused.body, "--session")
  })
}

// A raw WebSocket to the page's socket, with this origin, the cookie and the
// nonce. Answers the frames the daemon sends until it closes, and the close
// code, or 0 when the connection ended without one.
type Closed {
  Closed(texts: List(String), code: Int)
}

fn watch_socket(port: Int, entered: Entered) -> Closed {
  let socket = connect_socket(port, entered, [])
  let closed = read_until_closed(socket, [])
  let _ = ffi_ws.tcp_close(socket)
  closed
}

// The handshake alone, with more request headers: a WebSocket to the page's
// socket that is open and not yet read.
fn connect_socket(port: Int, entered: Entered, more: List(#(String, String))) {
  let assert Ok(socket) =
    ffi_daemon_socket.connect(
      #(127, 0, 0, 1),
      port,
      [ffi_ws.Binary, ffi_ws.Active(False)],
      1000,
    )
    as "raw TCP client connects"
  let handshake =
    "GET "
    <> entered.page
    <> "/ws?csrf-token="
    <> entered.nonce
    <> " HTTP/1.1\r\nHost: 127.0.0.1:"
    <> int.to_string(port)
    <> "\r\nOrigin: http://127.0.0.1:"
    <> int.to_string(port)
    <> "\r\nCookie: loom_ui="
    <> entered.cookie
    <> string.concat(
      list.map(more, fn(header) { "\r\n" <> header.0 <> ": " <> header.1 }),
    )
    <> "\r\nUpgrade: websocket\r\nConnection: Upgrade"
    <> "\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
    <> "\r\nSec-WebSocket-Version: 13\r\n\r\n"
  assert ffi_daemon_socket.send(socket, bit_array.from_string(handshake))
    == Ok(Nil)
  let head = read_head(socket, "")
  assert string.starts_with(head, "HTTP/1.1 101")
  socket
}

// One masked client text frame carrying a Lustre `click` at `path`, as a browser
// sends it. The mask key is zero, so the payload goes out as written.
fn client_click(path: String) -> BitArray {
  let escaped = string.replace(path, "\t", "\\t")
  let payload =
    bit_array.from_string(
      "{\"kind\":1,\"path\":\""
      <> escaped
      <> "\",\"name\":\"click\",\"event\":{}}",
    )
  let size = bit_array.byte_size(payload)
  let head = case size < 126 {
    True -> <<0x81, 1:1, size:7>>
    False -> <<0x81, 1:1, 126:7, size:16>>
  }
  bit_array.concat([head, <<0, 0, 0, 0>>, payload])
}

// Reads server frames, which are never masked, until a close frame or the
// end of the connection. Each text frame is kept, oldest first.
fn read_until_closed(socket, texts: List(String)) -> Closed {
  case ffi_ws.tcp_receive(socket, 2, 5000) {
    Error(_) -> Closed(list.reverse(texts), 0)
    Ok(<<_:4, opcode:4, _:1, marker:7>>) -> {
      let size = case marker {
        126 -> {
          let assert Ok(<<size:16>>) = ffi_ws.tcp_receive(socket, 2, 5000)
            as "the extended length arrives"
          size
        }
        127 -> {
          let assert Ok(<<size:64>>) = ffi_ws.tcp_receive(socket, 8, 5000)
            as "the long length arrives"
          size
        }
        size -> size
      }
      let assert Ok(payload) = case size {
        0 -> Ok(<<>>)
        _ -> ffi_ws.tcp_receive(socket, size, 5000)
      }
        as "the payload arrives"
      case opcode {
        // A close frame opens with its code.
        8 ->
          case payload {
            <<code:16, _:bytes>> -> Closed(list.reverse(texts), code)
            _ -> Closed(list.reverse(texts), 0)
          }
        1 -> {
          let assert Ok(text) = bit_array.to_string(payload)
            as "a text frame is UTF-8"
          read_until_closed(socket, [text, ..texts])
        }
        _ -> read_until_closed(socket, texts)
      }
    }
    Ok(_) -> Closed(list.reverse(texts), 0)
  }
}

// The relay's attach is refused, so the page draws that the session is not
// open and closes with a code Lustre's client runtime retries (anything but
// 1000). The gateway's own words are not among what the browser is sent.
pub fn a_refused_attach_is_drawn_and_retried_test() {
  fixture_with(Real, fn(ready, port, credential) {
    let session = create_session(ready, "unattached", 923)
    let page = enter(port, link(port, credential, session))
    let closed = watch_socket(port, page)
    let drawn = string.join(closed.texts, "\n")
    assert string.contains(drawn, ending.headline(ending.NotOpen))
    assert string.contains(drawn, "loom ui --session " <> session)
    assert !string.contains(drawn, "gateway unavailable")
    assert closed.code == 4000
  })
}

pub fn a_revoked_credential_refuses_the_page_request_test() {
  fixture(fn(ready, port, _) {
    let session = create_session(ready, "revoked", 903)
    let credential = member(ready, "ui-member", session, access.Operator)
    let page = enter(port, link(port, credential, session))
    assert open_page(port, page).status == 200

    let assert Ok(digest) =
      credential
      |> bit_array.from_string
      |> bootstrap.sha256
      |> bit_array.base16_encode
      |> string.lowercase
      |> access.credential_digest
      as "member digest is valid"
    let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
      as "fixture administration opens the durable catalogue"
    assert access.revoke_credential(store, digest) == Ok(Nil)
    assert catalogue.close(store) == Ok(Nil)
    assert open_page(port, page).status == 401
  })
}

pub fn a_ticket_for_another_session_is_refused_and_signs_nothing_out_test() {
  fixture(fn(ready, port, credential) {
    let first = create_session(ready, "first", 904)
    let second = create_session(ready, "second", 905)
    let page = enter(port, link(port, credential, first))

    // The second session's ticket, presented on the first session's path:
    // refused, spent, and no cookie is set.
    let misdirected =
      string.replace(link(port, credential, second), second, first)
    let refused =
      get(port, misdirected, [host(port), #("sec-fetch-site", "none")])
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)

    // The first page still opens with the cookie it had.
    assert open_page(port, page).status == 200
  })
}

// The page's socket as a switch asks for a ticket: the upgrade of the page
// `entered` is asked for `target`, and answers with what the daemon decided.
fn ask(port: Int, entered: Entered, target: String) -> Answer {
  ask_with(port, entered, target, [])
}

// `ask`, with more request headers.
fn ask_with(
  port: Int,
  entered: Entered,
  target: String,
  more: List(#(String, String)),
) -> Answer {
  get(port, entered.page <> "/ws?csrf-token=" <> entered.nonce, [
    host(port),
    #("cookie", "loom_ui=" <> entered.cookie),
    #("origin", "http://127.0.0.1:" <> int.to_string(port)),
    #("x-switch-target", target),
    ..more
  ])
}

// The deadline a switch answer says the asking page ends at.
fn deadline_of(answer: Answer) -> Int {
  let assert Ok(text) = list.key_find(answer.headers, "x-page-deadline")
    as "the answer carries the asking page's deadline"
  let assert Ok(until) = int.parse(text) as "the deadline is a number"
  until
}

// A page's switch to another session never ends later than the page it left:
// the ticket carries the asking page's deadline, and the page it becomes is
// given the earlier of that and its own eight hours, so a chain of switches
// is bounded by the page it began from.
pub fn a_switch_never_outlives_the_page_it_left_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "chain-left", 941)
    let target = create_session(ready, "chain-target", 942)
    let first = enter(port, operate(port, credential, left))
    let from_first = ask(port, first, target)
    assert from_first.status == 290
    let first_ends = deadline_of(from_first)

    let second = enter(port, from_first.body)
    let from_second = ask(port, second, left)
    assert from_second.status == 290
    assert deadline_of(from_second) <= first_ends

    let third = enter(port, from_second.body)
    assert deadline_of(ask(port, third, target)) <= first_ends

    // A link from `loom ui` is not a switch, and keeps its own eight hours.
    let fresh = enter(port, operate(port, credential, target))
    assert deadline_of(ask(port, fresh, left)) >= first_ends
  })
}

// A page that has ended but whose socket is still up mints nothing.
pub fn an_ended_page_mints_no_ticket_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "ended-left", 943)
    let target = create_session(ready, "ended-target", 944)
    let page = enter(port, operate(port, credential, left))
    let refused = ask_with(port, page, target, [#("x-switch-ended", "yes")])
    assert refused.status == 291
    assert refused.body == "NotHeld"
  })
}

// A principal who operates the session it is on and only observes the target
// gets an observer's page there, which cannot switch onward.
pub fn a_switch_cannot_raise_the_role_on_the_target_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let left = create_session(ready, "role-left", 945)
    let target = create_session(ready, "role-target", 946)
    let operator = member(ready, "ui-mixed", left, access.Operator)
    also_holds(ready, "ui-mixed", target, access.Observer)
    let page = enter(port, operate(port, operator, left))
    let asked = ask(port, page, target)
    assert asked.status == 290
    let arrived = enter(port, asked.body)
    let refused = ask(port, arrived, left)
    assert refused.status == 291
    assert refused.body == "NotHeld"
  })
}

// The daemon answers an operator's page holding another session with a ticket
// for it, which is exchanged like any other into a new page that carries the
// page's own ceiling. The page left behind stays open, and is not the one a
// new page for the other session could displace.
pub fn an_operators_page_opens_a_session_its_principal_holds_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let left = create_session(ready, "left", 931)
    let target = create_session(ready, "target", 932)
    let operator = member(ready, "ui-switcher", left, access.Operator)
    also_holds(ready, "ui-switcher", target, access.Operator)

    let page_left = enter(port, operate(port, operator, left))
    let asked = ask(port, page_left, target)
    assert asked.status == 290
    assert string.starts_with(
      asked.body,
      "/ui/sessions/" <> target <> "?ticket=",
    )

    // The ticket opens a page of the target session, and the page left behind
    // is still open.
    let page_target = enter(port, asked.body)
    assert open_page(port, page_target).status == 200
    assert open_page(port, page_left).status == 200
    assert page_target.cookie != page_left.cookie

    // The new page is an operator's: the ceiling the switch carried is the
    // page's own.
    assert ask(port, page_target, left).status == 290

    // The ticket is spent once.
    let again = get(port, asked.body, [host(port), #("sec-fetch-site", "none")])
    assert again.status == 401
  })
}

// A ticket is minted only for a session the page's principal holds: a session
// it has no membership in, one that does not exist and text that is not a
// session identity are all the same refusal, so a page learns nothing about
// sessions it cannot open.
pub fn a_page_cannot_open_a_session_its_principal_does_not_hold_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let held = create_session(ready, "held", 933)
    let other = create_session(ready, "other", 934)
    let operator = member(ready, "ui-narrow", held, access.Operator)
    let page = enter(port, operate(port, operator, held))
    list.each(
      [
        other,
        "01900000-0000-7000-8000-000000000000",
        "not a session",
        "",
      ],
      fn(target) {
        let refused = ask(port, page, target)
        assert refused.status == 291
        assert refused.body == "NotHeld"
      },
    )
  })
}

// An observer's page asks and is refused in the same words, although its
// principal holds the target, and no ticket exists for a later redemption.
pub fn an_observers_page_cannot_open_a_session_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "watching", 935)
    let target = create_session(ready, "watched", 936)
    let observed = enter(port, link(port, credential, left))
    let refused = ask(port, observed, target)
    assert refused.status == 291
    assert refused.body == "NotHeld"
  })
}

// A session no process runs has no page to show, so the daemon says so
// instead of minting a ticket for a page that would be refused at its socket.
pub fn a_saved_session_is_not_opened_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "running", 937)
    let target = create_session(ready, "saved", 938)
    let assert Ok(_) = manager.stop_session(ready.registry, target)
      as "stop requested"
    assert poll.until(within: 2000, every: 1, attempt: fn() {
        case manager.get(ready.registry, target) {
          Ok(manager.View(status: manager.Saved, ..)) -> poll.Done(Nil)
          Ok(_) -> poll.Retry
          Error(error) -> poll.Fail(error)
        }
      })
      == poll.Answered(Nil)
    let page = enter(port, operate(port, credential, left))
    let refused = ask(port, page, target)
    assert refused.status == 291
    assert refused.body == "NotRunning"
  })
}

// --- the home (protocol-change/065) ------------------------------------------

// The reach the router read from the page's grant, as the stub's answer says.
fn reach_of(answer: Answer) -> String {
  let assert Ok(reach) = list.key_find(answer.headers, "x-page-reach")
    as "the answer says the page's reach"
  reach
}

// A press of a running session's row on the home, for `target`.
fn press_row(port: Int, home: Entered, target: String) -> Answer {
  home_socket(port, home, [#("x-switch-target", target)])
}

// A press of a session page's "Home" button.
fn press_home(
  port: Int,
  page: Entered,
  more: List(#(String, String)),
) -> Answer {
  ask_with(port, page, "", [#("x-go-home", "yes"), ..more])
}

// A row on the home mints a ticket for a page of that session, with the
// home's own ceiling and reach, so the page it becomes is a `Workspace` page.
// The home stays open, the ticket is single use, and the new page's own socket
// reports the reach it was admitted with.
pub fn a_home_row_opens_a_session_page_of_workspace_reach_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "row-open", 970)
    let home = enter(port, operator_home(port, credential))
    let asked = press_row(port, home, session)
    assert asked.status == 290
    assert reach_of(asked) == "workspace"
    assert string.starts_with(
      asked.body,
      "/ui/sessions/" <> session <> "?ticket=",
    )
    let page = enter(port, asked.body)
    assert open_page(port, page).status == 200
    assert open_page(port, home).status == 200
    assert exchange(port, asked.body).status == 401

    // The page the row opened was admitted as a `Workspace` page.
    assert reach_of(ask(port, page, session)) == "workspace"
  })
}

// A switch from a page a link for one session opened keeps `OneSession`: the
// page it opens draws no way home, as the ruling on handed-out links says. Only
// a home's tickets carry `Workspace`, and a page carries it onward.
pub fn a_switch_carries_the_pages_own_reach_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "reach-left", 971)
    let target = create_session(ready, "reach-target", 972)
    let linked = enter(port, operate(port, credential, left))
    assert reach_of(ask(port, linked, left)) == "one_session"
    let switched = ask(port, linked, target)
    assert switched.status == 290
    assert reach_of(switched) == "one_session"
    let arrived = enter(port, switched.body)
    assert reach_of(ask(port, arrived, left)) == "one_session"

    // From a home, the same switch carries `Workspace` onward.
    let home = enter(port, operator_home(port, credential))
    let opened = enter(port, press_row(port, home, left).body)
    let onward = ask(port, opened, target)
    assert onward.status == 290
    assert reach_of(onward) == "workspace"
    assert reach_of(ask(port, enter(port, onward.body), left)) == "workspace"
  })
}

// A page opened from a home may go home: the daemon mints a home ticket whose
// exchange is the home's, for the same principal. A page a link for one session
// opened has no capability to call, so the way home is not offered to it, and
// that holds for the owner's own operating link (`operate`): the link grants one
// session, and a home would widen it.
pub fn only_a_workspace_page_may_go_home_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "go-home", 973)
    let home = enter(port, operator_home(port, credential))
    let page = enter(port, press_row(port, home, session).body)
    let back = press_home(port, page, [])
    assert back.status == 288
    assert string.starts_with(back.body, "/ui/home?ticket=")
    let arrived = enter(port, back.body)
    assert string.ends_with(arrived.page, "/home")
    assert open_page(port, arrived).status == 200
    assert exchange(port, back.body).status == 401

    let linked = enter(port, operate(port, credential, session))
    let refused = press_home(port, linked, [])
    assert refused.status == 289
    assert refused.body == "no capability"
  })
}

// The way home is an observer page's one control: an observer page opened from
// an observer home has it, cannot switch to another session, and the home it
// returns to is an observer's too.
pub fn an_observers_workspace_page_goes_home_but_not_elsewhere_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "observed-home", 974)
    let other = create_session(ready, "observed-other", 975)
    let home = enter(port, home_link(port, credential, []))
    let page = enter(port, press_row(port, home, session).body)
    assert reach_of(ask(port, page, other)) == "workspace"
    let refused = ask(port, page, other)
    assert refused.status == 291
    assert refused.body == "NotHeld"

    let back = press_home(port, page, [])
    assert back.status == 288
    let again = enter(port, back.body)

    // The observer's home opens only observer pages.
    let reopened = enter(port, press_row(port, again, session).body)
    assert ask(port, reopened, other).status == 291
  })
}

// A chain home, session, home, session never outlives the first home: each
// ticket a page mints carries the page's deadline, and a fresh `loom ui` link
// keeps its own eight hours.
pub fn a_chain_through_a_home_ends_with_the_first_home_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "chain-through-home", 976)
    let first = enter(port, operator_home(port, credential))
    let opened = press_row(port, first, session)
    let first_ends = deadline_of(opened)

    let page = enter(port, opened.body)
    let back = press_home(port, page, [])
    assert back.status == 288
    assert deadline_of(back) <= first_ends

    let second = enter(port, back.body)
    let again = press_row(port, second, session)
    assert deadline_of(again) <= first_ends

    let last = enter(port, press_home(port, enter(port, again.body), []).body)
    assert deadline_of(press_row(port, last, session)) <= first_ends

    let fresh = enter(port, operator_home(port, credential))
    assert deadline_of(press_row(port, fresh, session)) >= first_ends
  })
}

// A row for a session the principal does not hold, that does not exist or that
// is not a session's identity is the same refusal, whatever frame carried it:
// the daemon makes the membership check itself, from the home's own
// credential.
pub fn a_forged_row_press_for_a_session_not_held_is_refused_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let held = create_session(ready, "home-held", 977)
    let other = create_session(ready, "home-other", 978)
    let operator = member(ready, "ui-home-narrow", held, access.Operator)
    let home =
      enter(
        port,
        home_link(port, operator, [#("page", json.String("operator"))]),
      )
    list.each(
      [
        other,
        "01900000-0000-7000-8000-000000000000",
        "not a session",
        "",
      ],
      fn(target) {
        let refused = press_row(port, home, target)
        assert refused.status == 291
        assert refused.body == "NotHeld"
      },
    )
    assert press_row(port, home, held).status == 290
  })
}

// A saved session has no page to show: the home's row is text for it, and a
// forged press is refused in the reason's own word.
pub fn a_row_press_for_a_saved_session_is_refused_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "home-saved", 979)
    let assert Ok(_) = manager.stop_session(ready.registry, session)
      as "stop requested"
    assert poll.until(within: 2000, every: 1, attempt: fn() {
        case manager.get(ready.registry, session) {
          Ok(manager.View(status: manager.Saved, ..)) -> poll.Done(Nil)
          Ok(_) -> poll.Retry
          Error(error) -> poll.Fail(error)
        }
      })
      == poll.Answered(Nil)
    let home = enter(port, operator_home(port, credential))
    let refused = press_row(port, home, session)
    assert refused.status == 291
    assert refused.body == "NotRunning"
  })
}

// A home or a page that has ended but whose socket is still up mints nothing.
pub fn an_ended_page_mints_nothing_across_the_home_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let session = create_session(ready, "home-ended", 980)
    let operator = member(ready, "ui-home-ended", session, access.Operator)
    let home =
      enter(
        port,
        home_link(port, operator, [#("page", json.String("operator"))]),
      )
    let page = enter(port, press_row(port, home, session).body)
    let ended = [#("x-switch-ended", "yes")]
    let refused = press_row_with(port, home, session, ended)
    assert refused.status == 291
    assert refused.body == "NotHeld"
    let refused = press_home(port, page, ended)
    assert refused.status == 291
    assert refused.body == "NoHome"
  })
}

// The way home is checked against the registry when it is asked for, not when
// the page opened: a credential that no longer authenticates, or whose
// principal is not the one the page says it is, is given no ticket. (A revoked
// credential's page is refused earlier still, at its next socket.)
pub fn the_way_home_is_checked_against_the_registry_test() {
  fixture(fn(ready, _, _) {
    let session = create_session(ready, "home-revoked", 981)
    let credential = member(ready, "ui-home-revoked", session, access.Operator)
    let assert Ok(tickets) =
      ui_sessions.start(ui_sessions.Settings(
        now: bootstrap.monotonic_time_ms,
        wall: bootstrap.system_time_ms,
        entropy: token.production_entropy(),
        ticket_ms: ui_sessions.ticket_ms,
        device_ms: ui_sessions.device_ms,
        session_ms: ui_sessions.session_ms,
      ))
      as "the web view's tables start"
    let assert Ok(digest) =
      credential
      |> bit_array.from_string
      |> bootstrap.sha256
      |> bit_array.base16_encode
      |> string.lowercase
      |> access.credential_digest
      as "the digest is valid"
    let standing =
      ui_socket.Standing(
        registry: ready.registry,
        digest:,
        principal: "ui-home-revoked",
        ceiling: access.Operator,
        reach: ui_sessions.Workspace,
        origin: ui_sessions.Fresh,
        login: None,
      )
    let open = fn() { Ok(bootstrap.monotonic_time_ms() + 60_000) }

    // The principal the credential authenticates as, with the page's own
    // ceiling, gets a home ticket.
    let assert sessions.Ticketed(path) =
      ui_socket.home_ticket_for(standing, tickets, open)
      as "an authenticated page may go home"
    assert string.starts_with(path, "/ui/home?ticket=")

    // The same credential under another principal's name is refused.
    assert ui_socket.home_ticket_for(
        ui_socket.Standing(..standing, principal: "someone-else"),
        tickets,
        open,
      )
      == sessions.Declined(sessions.NoHome)

    // A page that has ended is refused, and so is a revoked credential.
    assert ui_socket.home_ticket_for(standing, tickets, fn() { Error(Nil) })
      == sessions.Declined(sessions.NoHome)
    revoke(ready.state_root, credential)
    assert ui_socket.home_ticket_for(standing, tickets, open)
      == sessions.Declined(sessions.NoHome)
    assert ui_socket.ticket_for(standing, tickets, open, session)
      == sessions.Declined(sessions.NotHeld)
  })
}

fn press_row_with(
  port: Int,
  home: Entered,
  target: String,
  more: List(#(String, String)),
) -> Answer {
  home_socket(port, home, [#("x-switch-target", target), ..more])
}

// A ticket for the home, as `loom ui` with no session asks for one: a
// `ui.link` that names no session.
fn home_link(
  port: Int,
  credential: String,
  page: List(#(String, json.JsonValue)),
) -> String {
  let #(socket, _) = daemon_server_test.connect(port, credential, "/v2/control")
  let _hello = daemon_server_test.frame(socket, within_ms: 1000)
  let reply =
    daemon_server_test.send(
      socket,
      1,
      "ui.link",
      json.Object(page),
      within_ms: 1000,
    )
  let _ = ffi_ws.tcp_close(socket)
  let assert Ok(body) = field(reply, "body") as "the reply has a body"
  let assert Ok(json.String(path)) = field(body, "path") as "a link"
  path
}

fn operator_home(port: Int, credential: String) -> String {
  home_link(port, credential, [#("page", json.String("operator"))])
}

fn home_socket(port: Int, entered: Entered, more) -> Answer {
  home_socket_within(port, entered, more, 1000)
}

// Admin snapshots complete synchronous registry reads before sending their
// response head. Ordinary routing probes retain their one-second bound.
fn home_socket_within(
  port: Int,
  entered: Entered,
  more,
  within_ms: Int,
) -> Answer {
  send_request_within(
    port,
    "GET",
    entered.page <> "/ws?csrf-token=" <> entered.nonce,
    [
      host(port),
      #("cookie", "loom_ui=" <> entered.cookie),
      #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ..more
    ],
    "",
    within_ms,
  )
}

// The three routes of the home work in order: the ticket exchange, the keyed
// page, and the socket, which the router hands to the home's upgrade with the
// principal and the ceiling the ticket was minted with. The exchange's cookie
// is scoped to the page's key as a session page's is.
pub fn a_home_ticket_becomes_a_keyed_home_once_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "home-one", 960)
    let path = operator_home(port, credential)
    assert string.starts_with(path, "/ui/home?ticket=")

    // The exchange's checks are the session exchange's: a cross-site link is
    // confirmed first and not spent.
    let offered =
      get(port, path, [host(port), #("sec-fetch-site", "cross-site")])
    assert offered.status == 200
    assert string.contains(offered.body, "action=\"/ui/home\"")
    let answer = exchange(port, path)
    let page = entered(answer)
    assert string.ends_with(page.page, "/home")
    let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
      as "the cookie is set"
    assert string.contains(set, "HttpOnly")
    assert string.contains(set, "SameSite=Strict")
    assert string.ends_with(
      set,
      "Path=" <> string.replace(page.page, "/home", ""),
    )
    assert exchange(port, path).status == 401

    // The page is the home's shell, which names no session.
    let opened = open_page(port, page)
    assert opened.status == 200
    assert string.contains(opened.body, "Home — Loom")
    assert !string.contains(opened.body, page.nonce)
    assert !string.contains(opened.body, session)
    assert referrer_policy(opened) == Ok("no-referrer")

    // The socket needs the host, the origin, the cookie, the key and the
    // nonce, in that order.
    let socket = page.page <> "/ws?csrf-token=" <> page.nonce
    let with_cookie = #("cookie", "loom_ui=" <> page.cookie)
    assert get(port, socket, [#("host", "evil.example"), with_cookie]).status
      == 403
    assert get(port, socket, [host(port), with_cookie]).status == 403
    assert home_socket(port, Entered(..page, nonce: "forged"), []).status == 403
    assert get(port, page.page <> "/ws", [
        host(port),
        with_cookie,
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 403
    assert get(port, page.page <> "/ws?csrf-token=" <> page.nonce, [
        host(port),
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 401
    let upgraded = home_socket(port, page, [])
    assert upgraded.status == 280
    let assert [_, "operator", listed] = string.split(upgraded.body, "\n")
    assert listed == "listed " <> session
  })
}

// A ticket is honoured only at the exchange of its own scope: a session's at
// the home and a home's at a session's are each refused and spent, and no
// cookie is set for either.
pub fn a_ticket_of_the_other_scope_is_refused_and_spent_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "scopes", 961)
    let for_session = link(port, credential, session)
    let for_home = home_link(port, credential, [])
    let home_at_session =
      "/ui/sessions/" <> session <> "?ticket=" <> after_ticket(for_home)
    let session_at_home = "/ui/home?ticket=" <> after_ticket(for_session)

    let refused = exchange(port, home_at_session)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)
    let refused = exchange(port, session_at_home)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)

    // Both are spent: neither opens its own exchange afterwards.
    assert exchange(port, for_home).status == 401
    assert exchange(port, for_session).status == 401
  })
}

fn after_ticket(path: String) -> String {
  let assert Ok(#(_, ticket)) = string.split_once(path, "?ticket=")
    as "a link carries a ticket"
  ticket
}

// A home page's cookie opens no session page and a session page's cookie
// opens no home, under their own keys or each other's.
pub fn a_cookie_opens_only_the_scope_it_was_issued_for_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "cookies", 962)
    let home_page = enter(port, home_link(port, credential, []))
    let session_page = enter(port, link(port, credential, session))
    let home_key = string.replace(home_page.page, "/home", "")
    let session_key =
      string.replace(session_page.page, "/sessions/" <> session, "")

    let wrong_scope = fn(path, cookie) {
      get(port, path, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> cookie),
      ]).status
    }
    assert wrong_scope(home_key <> "/sessions/" <> session, home_page.cookie)
      == 403
    assert wrong_scope(session_key <> "/home", session_page.cookie) == 403
    assert wrong_scope(session_key <> "/home", home_page.cookie) == 401
    assert open_page(port, home_page).status == 200
    assert open_page(port, session_page).status == 200

    // The home's socket is refused to a session page, and a session's socket
    // to a home page, before any upgrade.
    assert get(
        port,
        home_key
          <> "/sessions/"
          <> session
          <> "/ws?csrf-token="
          <> home_page.nonce,
        [
          host(port),
          #("cookie", "loom_ui=" <> home_page.cookie),
          #("origin", "http://127.0.0.1:" <> int.to_string(port)),
        ],
      ).status
      == 403
    assert get(
        port,
        session_key <> "/home/ws?csrf-token=" <> session_page.nonce,
        [
          host(port),
          #("cookie", "loom_ui=" <> session_page.cookie),
          #("origin", "http://127.0.0.1:" <> int.to_string(port)),
        ],
      ).status
      == 403
  })
}

pub fn the_home_page_needs_a_first_party_navigation_test() {
  fixture(fn(_, port, credential) {
    let page = enter(port, home_link(port, credential, []))
    let from = fn(site) {
      get(port, page.page, [
        host(port),
        #("sec-fetch-site", site),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
    }
    assert from("same-origin") == 200
    assert from("none") == 200
    assert from("same-site") == 403
    assert from("cross-site") == 403
    assert get(port, page.page, [host(port)]).status == 403
    assert get(port, "/ui/home", [host(port)]).status == 404
  })
}

// The ceiling the ticket was minted with reaches the home's upgrade: a link
// asked for with no page is an observer's, as `ui.link`'s default says.
pub fn the_home_socket_carries_the_tickets_ceiling_test() {
  fixture(fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))
    let observer = enter(port, home_link(port, credential, []))
    let ceiling_of = fn(page) {
      let assert [_, ceiling, ..] =
        string.split(home_socket(port, page, []).body, "\n")
      ceiling
    }
    assert ceiling_of(operator) == "operator"
    assert ceiling_of(observer) == "observer"
  })
}

const relayed_identity = "0198c0de-0000-7000-8000-000000000001"

// The address of a relayed session's page under a home page's key.
fn relayed_path(
  entered: Entered,
  orchestrator: String,
  session: String,
) -> String {
  string.replace(entered.page, "/home", "")
  <> "/orchestrators/"
  <> orchestrator
  <> "/sessions/"
  <> session
}

fn relayed_get(port: Int, entered: Entered, path: String) -> Answer {
  get(port, path, [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("cookie", "loom_ui=" <> entered.cookie),
  ])
}

fn relayed_socket(
  port: Int,
  entered: Entered,
  path: String,
  nonce: String,
) -> Answer {
  get(port, path <> "/ws?csrf-token=" <> nonce, [
    host(port),
    #("cookie", "loom_ui=" <> entered.cookie),
    #("origin", "http://127.0.0.1:" <> int.to_string(port)),
  ])
}

// The page of a session on another orchestrator is served to the owner's
// operating page alone, and only for an orchestrator the daemon is configured
// with and a session identity in its canonical text (protocol-change/094).
pub fn the_relayed_page_is_the_owners_and_names_a_configured_orchestrator_test() {
  fixture(fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))
    let observer = enter(port, home_link(port, credential, []))
    let path = relayed_path(operator, "box", relayed_identity)

    let served = relayed_get(port, operator, path)
    assert served.status == 200
    assert string.contains(served.body, "Session — Loom")
    assert !string.contains(served.body, relayed_identity)
    assert !string.contains(served.body, operator.nonce)

    // An orchestrator the daemon does not list, and a name or an identity that
    // is not in the grammar, are not routes.
    let desk = relayed_path(operator, "desk", relayed_identity)
    assert relayed_get(port, operator, desk).status == 404
    let upper = relayed_path(operator, "Box", relayed_identity)
    assert relayed_get(port, operator, upper).status == 404
    let dotted = relayed_path(operator, "box.x", relayed_identity)
    assert relayed_get(port, operator, dotted).status == 404
    let bad = relayed_path(operator, "box", "not-a-session")
    assert relayed_get(port, operator, bad).status == 404
    let shouted =
      relayed_path(operator, "box", string.uppercase(relayed_identity))
    assert relayed_get(port, operator, shouted).status == 404

    // A page minted to read is refused, and a navigation from elsewhere too.
    let observed = relayed_path(observer, "box", relayed_identity)
    assert relayed_get(port, observer, observed).status == 403
    assert get(port, path, [
        host(port),
        #("sec-fetch-site", "cross-site"),
        #("cookie", "loom_ui=" <> operator.cookie),
      ]).status
      == 403
  })
}

// The relayed socket takes the home's checks in the home's order and then the
// two more, and hands the upgrade the session it was opened for.
pub fn the_relayed_socket_is_handed_the_session_it_was_opened_for_test() {
  fixture(fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))
    let observer = enter(port, home_link(port, credential, []))
    let path = relayed_path(operator, "box", relayed_identity)

    let served = relayed_socket(port, operator, path, operator.nonce)
    assert string.contains(served.body, "visit box " <> relayed_identity)
    assert string.contains(served.body, "operator")

    assert relayed_socket(port, operator, path, "forged").status == 403
    assert get(port, path <> "/ws", [
        host(port),
        #("cookie", "loom_ui=" <> operator.cookie),
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 403
    let desk = relayed_path(operator, "desk", relayed_identity)
    assert relayed_socket(port, operator, desk, operator.nonce).status == 404
    let observed = relayed_path(observer, "box", relayed_identity)
    assert relayed_socket(port, observer, observed, observer.nonce).status
      == 403

    // The home's own socket is told of no visit.
    let home = home_socket(port, operator, [])
    assert !string.contains(home.body, "visit")
  })
}

// An image of a relayed session's live page, asked for as the page's own `<img>`
// asks: the relayed document's address with `image/<ref>/<position>` after it
// (protocol-change/108). It is answered from the reader the page's socket
// registered, with the local route's headers and bounds.
fn relayed_picture(
  port: Int,
  entered: Entered,
  orchestrator: String,
  ref: String,
  position: String,
) -> Answer {
  relayed_picture_of(
    port,
    entered,
    orchestrator,
    relayed_identity,
    ref,
    position,
  )
}

fn relayed_picture_of(
  port: Int,
  entered: Entered,
  orchestrator: String,
  session: String,
  ref: String,
  position: String,
) -> Answer {
  get(
    port,
    relayed_path(entered, orchestrator, session)
      <> "/image/"
      <> ref
      <> "/"
      <> position,
    [
      host(port),
      #("sec-fetch-site", "same-origin"),
      #("cookie", "loom_ui=" <> entered.cookie),
    ],
  )
}

pub fn a_relayed_page_reads_its_image_with_the_headers_of_the_view_test() {
  fixture_with(Pictured, fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))

    // Before the page's socket has opened there is no reader and so no image.
    let early = relayed_picture(port, operator, "box", "1.0", "0")
    assert early.status == 404
    assert early.raw == <<"unknown image":utf8>>

    let path = relayed_path(operator, "box", relayed_identity)
    assert relayed_socket(port, operator, path, operator.nonce).status == 280
    let answer = relayed_picture(port, operator, "box", "1.0", "0")
    assert answer.status == 200
    assert answer.raw == <<png_bytes:bits, relayed_identity:utf8>>
    assert list.key_find(answer.headers, "content-type") == Ok("image/png")
    assert list.key_find(answer.headers, "x-content-type-options")
      == Ok("nosniff")
    assert list.key_find(answer.headers, "cache-control") == Ok("no-store")

    // The bytes are checked as a local page's are: an SVG, an HTML document
    // declared as a PNG, and an image past the limit are not served.
    assert relayed_picture(port, operator, "box", "1.0", "1").status != 200
    assert relayed_picture(port, operator, "box", "1.0", "2").status != 200
    assert relayed_picture(port, operator, "box", "2.0", "0").status != 200
  })
}

// Two tabs of one home share a cookie. Each tab's reader is kept under the
// session it draws, so the newer tab does not replace the older one's, and a
// request for a session answers only from that session's tab.
pub fn two_relayed_tabs_under_one_cookie_read_their_own_images_test() {
  fixture_with(Pictured, fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))
    let other = "0198c0de-0000-7000-8000-000000000002"
    let first = relayed_path(operator, "box", relayed_identity)
    let second = relayed_path(operator, "box", other)
    assert relayed_socket(port, operator, first, operator.nonce).status == 280
    assert relayed_socket(port, operator, second, operator.nonce).status == 280

    let older =
      relayed_picture_of(port, operator, "box", relayed_identity, "1.0", "0")
    let newer = relayed_picture_of(port, operator, "box", other, "1.0", "0")
    assert older.raw == <<png_bytes:bits, relayed_identity:utf8>>
    assert newer.raw == <<png_bytes:bits, other:utf8>>

    // A session no open tab draws has no reader under this cookie.
    let absent = "0198c0de-0000-7000-8000-000000000003"
    assert relayed_picture_of(port, operator, "box", absent, "1.0", "0").status
      == 404
  })
}

pub fn a_relayed_image_is_the_owners_and_names_a_configured_orchestrator_test() {
  fixture_with(Pictured, fn(_, port, credential) {
    let operator = enter(port, operator_home(port, credential))
    let observer = enter(port, home_link(port, credential, []))
    let path = relayed_path(operator, "box", relayed_identity)
    assert relayed_socket(port, operator, path, operator.nonce).status == 280

    // An orchestrator the daemon does not list, a page minted to read, a
    // malformed address and a fetch from another origin are all refused.
    assert relayed_picture(port, operator, "desk", "1.0", "0").status == 404
    assert relayed_picture(port, observer, "box", "1.0", "0").status == 403
    assert relayed_picture(port, operator, "box", "../1.0", "0").status == 404
    assert relayed_picture(port, operator, "box", "1.0", "-1").status == 404
    assert get(port, path <> "/image/1.0/0", [
        host(port),
        #("sec-fetch-site", "cross-site"),
        #("cookie", "loom_ui=" <> operator.cookie),
      ]).status
      == 403
  })
}

// A member's home lists only their memberships, and not the sessions the owner
// holds that they do not.
pub fn a_members_home_lists_only_their_sessions_test() {
  fixture(fn(ready, port, credential) {
    let held = create_session(ready, "member-held", 963)
    let other = create_session(ready, "member-other", 964)
    let member = member(ready, "home-member", held, access.Operator)
    let as_member = enter(port, operator_home(port, member))
    let body = home_socket(port, as_member, []).body
    assert string.contains(body, "listed " <> held)
    assert !string.contains(body, other)

    let as_owner = enter(port, operator_home(port, credential))
    let owner_body = home_socket(port, as_owner, []).body
    assert string.contains(owner_body, held)
    assert string.contains(owner_body, other)
  })
}

// A daemon with the flag off hands a home no Insights capability, so the page
// draws no entry and its socket admits none of the page's events.
pub fn a_home_with_the_insights_flag_off_has_no_capability_test() {
  fixture_with(
    Insighting(insights_settings.DevelopmentOff),
    fn(ready, port, credential) {
      let _session = create_session(ready, "insight-off", 971)
      let page = enter(port, operator_home(port, credential))
      assert home_socket(port, page, []).body == "no capability"
    },
  )
}

// A member's home reads the feed of the sessions its credential holds and of no
// other: the sessions, their heads and their rows. The owner reads both.
pub fn a_members_home_reads_the_insights_of_its_own_sessions_only_test() {
  fixture_with(
    Insighting(insights_settings.DevelopmentOn),
    fn(ready, port, credential) {
      let held = create_session(ready, "insight-held", 973)
      let other = create_session(ready, "insight-other", 974)
      store_insights(ready, held)
      store_insights(ready, other)
      let member = member(ready, "insight-member", held, access.Observer)
      let as_member = enter(port, home_link(port, member, []))
      let body = home_socket(port, as_member, []).body
      assert body
        == "sessions " <> held <> "\nheads " <> held <> "\nrows " <> held

      let as_owner = enter(port, operator_home(port, credential))
      let owner_body = home_socket(port, as_owner, []).body
      assert string.contains(owner_body, held)
      assert string.contains(owner_body, other)
    },
  )
}

// Writes a saved copy for a session through the registry and waits for it.
fn store_insights(ready: root.Ready(String), session: String) {
  let assert Ok(view) = copy.encode_view(copy.empty_view())
    as "the empty view encodes"
  let assert Ok(cards) =
    copy.encode_cards([copy.Entry(copy.ClaimEntry, 1, 0, 1000)])
    as "the cards column encodes"
  manager.write_insight_copy(
    ready.registry,
    session,
    insights.Copy(
      generation: 0,
      lineage: 1,
      status: insights.Current,
      covers: None,
      newer_records: 0,
      records_at: 1,
      model: None,
      written_at: 1,
      cards:,
      view:,
    ),
  )
  let assert poll.Answered(Nil) =
    poll.until(within: 2000, every: 5, attempt: fn() {
      case manager.insight_heads(ready.registry, [session], reader_id: "wait") {
        Ok([_]) -> poll.Done(Nil)
        Ok(_) | Error(_) -> poll.Retry
      }
    })
    as "the copy is stored"
  Nil
}

// A revoked credential's home is refused at its next request, and a home
// that is already open learns it at its next read, which answers `Closed`.
pub fn a_revoked_credential_ends_the_home_test() {
  fixture(fn(ready, port, _) {
    let session = create_session(ready, "home-revoked", 965)
    let credential =
      member(ready, "home-revoked-member", session, access.Operator)
    let page = enter(port, operator_home(port, credential))
    assert open_page(port, page).status == 200

    let read = home_socket(port, page, [#("x-revoke-between", credential)])
    assert read.status == 280
    let assert [_, _, first, second] = string.split(read.body, "\n")
    assert first == "listed " <> session
    assert second == "closed " <> ending.reason(ending.AccessRevoked)

    let reloaded = open_page(port, page)
    assert reloaded.status == 401
    assert string.contains(
      reloaded.body,
      ending.home_headline(ending.AccessRevoked),
    )
    assert string.contains(reloaded.body, "subject=\"link\" text=\"loom ui\"")
    assert !string.contains(reloaded.body, "--session")
    assert home_socket(port, page, []).status == 401
  })
}

// The home's own socket, not the stub: a home whose credential is revoked
// after the router admitted it reads the catalogue, finds no such credential,
// draws the home's ending and closes the socket.
pub fn a_revoked_credential_closes_the_real_home_socket_test() {
  fixture_with(Real, fn(ready, port, _) {
    let session = create_session(ready, "home-real", 967)
    let credential = member(ready, "home-real-member", session, access.Operator)
    let page = enter(port, operator_home(port, credential))
    let socket = connect_socket(port, page, [#("x-revoke-between", credential)])
    let closed = read_until_closed(socket, [])
    let _ = ffi_ws.tcp_close(socket)
    assert closed.code != 0
    assert string.contains(
      string.join(closed.texts, "\n"),
      ending.home_headline(ending.AccessRevoked),
    )
  })
}

// A home that has been replaced by a fifth is the oldest's end, and a home
// beyond the cap leaves the principal's session pages open.
pub fn homes_are_capped_apart_from_session_pages_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "home-cap", 966)
    let session_page = enter(port, link(port, credential, session))
    let homes =
      list.map(list.repeat(Nil, ui_sessions.max_pages + 1), fn(_) {
        enter(port, home_link(port, credential, []))
      })
    let assert [oldest, ..rest] = homes
    assert open_page(port, oldest).status == 401
    list.each(rest, fn(page) {
      assert open_page(port, page).status == 200
    })
    assert open_page(port, session_page).status == 200
  })
}

// Without `--ui` there is no home to link to.
pub fn without_ui_a_home_link_is_refused_test() {
  daemon_server_test.fixture(fn(_, _, port, credential) {
    assert get(port, "/ui/home?ticket=t", [host(port)]).status == 404
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)
    let refused =
      daemon_server_test.send(
        socket,
        1,
        "ui.link",
        json.Object([]),
        within_ms: 1000,
      )
    let assert Ok(refusal) = field(refused, "body") as "a refusal body"
    assert field(refusal, "code") == Ok(json.String("unavailable"))
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

// A malformed session identity is refused, and never read as a request for
// the home.
pub fn a_malformed_session_is_not_a_home_link_test() {
  fixture(fn(_, port, credential) {
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)
    let refused =
      daemon_server_test.send(
        socket,
        1,
        "ui.link",
        json.Object([#("session_id", json.String("not a session"))]),
        within_ms: 1000,
      )
    let assert Ok(refusal) = field(refused, "body") as "a refusal body"
    assert field(refusal, "code") == Ok(json.String("bad_request"))
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

pub fn a_refused_host_still_carries_the_policy_test() {
  fixture(fn(_, port, _) {
    let refused =
      get(port, "/ui/assets/web_client.css", [#("host", "evil.example")])
    assert refused.status == 403
    let assert Ok(policy) =
      list.key_find(refused.headers, "content-security-policy")
      as "the refusal carries a policy"
    assert string.contains(policy, "default-src 'none'")
    assert !string.contains(policy, "evil.example")
  })
}

// --- images (protocol-change/051, the addendum on images) ------------------

const png_bytes = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3>>

// The images the stubbed page's reader knows, as the page socket's component
// would answer for a lane that drew them: a PNG, an SVG declared as such, an
// HTML document declared as a PNG, and a PNG one byte over the limit's text.
fn held(ref: String, position: Int) -> Result(transcript_image.Image, Nil) {
  case ref, position {
    "1.0", 0 ->
      Ok(transcript_image.Image(
        "image/png",
        bit_array.base64_encode(png_bytes, True),
      ))
    "1.0", 1 ->
      Ok(transcript_image.Image(
        "image/svg+xml",
        bit_array.base64_encode(<<"<svg><script/></svg>":utf8>>, True),
      ))
    "1.0", 2 ->
      Ok(transcript_image.Image(
        "image/png",
        bit_array.base64_encode(<<"<html><script/></html>":utf8>>, True),
      ))
    "2.0", 0 ->
      Ok(transcript_image.Image("image/png", string.repeat("A", 28_000_000)))
    _, _ -> Error(Nil)
  }
}

// The reader of a relayed tab: the page's images, with the tab's own session
// written after the PNG's bytes so a test can tell whose lane answered. A page
// that visits nothing reads `held`.
fn visited(
  visit: option.Option(server.Visit),
) -> fn(String, Int) -> Result(transcript_image.Image, Nil) {
  case visit {
    None -> held
    Some(server.Visit(session:, ..)) -> fn(ref, position) {
      case held(ref, position), ref, position {
        Ok(transcript_image.Image("image/png", _)), "1.0", 0 ->
          Ok(transcript_image.Image(
            "image/png",
            bit_array.base64_encode(<<png_bytes:bits, session:utf8>>, True),
          ))
        other, _, _ -> other
      }
    }
  }
}

// An image of the page, asked for as the page's own `<img>` asks.
fn picture(port: Int, page: Entered, ref: String, position: String) -> Answer {
  get(port, page.page <> "/image/" <> ref <> "/" <> position, [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("cookie", "loom_ui=" <> page.cookie),
  ])
}

// A page whose socket has opened, so its reader is registered.
fn opened(port: Int, path: String) -> Entered {
  let page = enter(port, path)
  let status = open_socket(port, page, page.nonce).status
  assert status == 298 || status == 299
  page
}

pub fn a_page_reads_its_image_with_the_headers_of_the_view_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "pictures", 940)
    let page = opened(port, operate(port, credential, session))
    let answer = picture(port, page, "1.0", "0")
    assert answer.status == 200
    assert answer.raw == png_bytes
    assert list.key_find(answer.headers, "content-type") == Ok("image/png")
    assert list.key_find(answer.headers, "x-content-type-options")
      == Ok("nosniff")
    assert list.key_find(answer.headers, "cache-control") == Ok("no-store")
    assert list.key_find(answer.headers, "referrer-policy") == Ok("no-referrer")
    assert list.key_find(answer.headers, "content-security-policy")
      == Ok(policy(port))
  })
}

// An image is read for either role: an observer's page draws pictures too,
// and neither reader can name anything the page did not draw.
pub fn an_observers_page_reads_its_image_too_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "watchers", 941)
    let observer = opened(port, link(port, credential, session))
    assert picture(port, observer, "1.0", "0").status == 200
    let operator = opened(port, operate(port, credential, session))
    assert picture(port, operator, "1.0", "0").status == 200
  })
}

pub fn an_image_is_unknown_until_the_pages_socket_has_opened_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "early", 942)
    let page = enter(port, operate(port, credential, session))
    let answer = picture(port, page, "1.0", "0")
    assert answer.status == 404
    assert answer.raw == <<"unknown image":utf8>>
  })
}

// Each page reads its own component's images. A second page of the same
// principal and session whose socket never opened has no reader, however the
// first page's readers answer.
pub fn a_page_cannot_read_through_another_pages_reader_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "twins", 943)
    let first = opened(port, operate(port, credential, session))
    let second = enter(port, operate(port, credential, session))
    assert picture(port, first, "1.0", "0").status == 200
    assert picture(port, second, "1.0", "0").status == 404
    assert get(port, first.page <> "/image/1.0/0", [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> second.cookie),
      ]).status
      == 401
  })
}

pub fn the_daemon_serves_only_what_it_has_checked_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "checked", 944)
    let page = opened(port, operate(port, credential, session))

    // The page drew nothing at this name or place.
    assert picture(port, page, "9.0", "0").status == 404
    assert picture(port, page, "1.0", "7").status == 404

    // A non-raster type, however declared, and bytes that are not the type
    // they were declared as.
    assert picture(port, page, "1.0", "1").status == 415
    assert picture(port, page, "1.0", "2").status == 415

    // More than the terminal's own limit.
    assert picture(port, page, "2.0", "0").status == 413
  })
}

pub fn a_malformed_image_address_is_not_routed_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "shapes", 945)
    let page = opened(port, operate(port, credential, session))
    assert picture(port, page, "1.0", "-1").status == 404
    assert picture(port, page, "1.0", "x").status == 404
    assert picture(port, page, "1.0", "9999").status == 404
    assert picture(port, page, "..%2Fx", "0").status == 404
    assert picture(port, page, "a.b", "0").status == 404
    assert picture(port, page, string.repeat("1", 49), "0").status == 404
  })
}

pub fn an_image_needs_the_pages_own_cookie_key_and_session_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "guarded", 946)
    let elsewhere = create_session(ready, "elsewhere", 947)
    let page = opened(port, operate(port, credential, session))
    let other = opened(port, operate(port, credential, elsewhere))
    let address = page.page <> "/image/1.0/0"
    let same_origin = #("sec-fetch-site", "same-origin")

    // No cookie, a planted one, and another page's.
    assert get(port, address, [host(port), same_origin]).status == 401
    assert get(port, address, [
        host(port),
        same_origin,
        #("cookie", "loom_ui=planted"),
      ]).status
      == 401
    assert get(port, address, [
        host(port),
        same_origin,
        #("cookie", "loom_ui=" <> other.cookie),
      ]).status
      == 401

    // The page's own key with another session's identity in the path.
    let crossed =
      string.replace(page.page, session, elsewhere) <> "/image/1.0/0"
    assert get(port, crossed, [
        host(port),
        same_origin,
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
      == 403

    // A host that is not loopback.
    assert get(port, address, [
        #("host", "evil.example"),
        same_origin,
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
      == 403
  })
}

// Another page cannot have the browser fetch the person's images: the fetch
// must be this origin's own, or one the person opened from outside a page.
pub fn an_image_is_only_a_fetch_of_this_origin_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "origins", 948)
    let page = opened(port, operate(port, credential, session))
    let address = page.page <> "/image/1.0/0"
    let cookie = #("cookie", "loom_ui=" <> page.cookie)
    let with = fn(site) {
      get(port, address, [host(port), #("sec-fetch-site", site), cookie])
    }
    assert with("same-origin").status == 200
    assert with("none").status == 200
    assert with("same-site").status == 403
    assert with("cross-site").status == 403
    assert get(port, address, [host(port), cookie]).status == 403
  })
}

pub fn an_expired_page_reads_no_image_test() {
  fixture_lasting(Pictured, 1500, fn(ready, port, credential) {
    let session = create_session(ready, "expiring", 949)
    let page = opened(port, operate(port, credential, session))
    assert picture(port, page, "1.0", "0").status == 200
    assert poll.until(within: 5000, every: 100, attempt: fn() {
        case picture(port, page, "1.0", "0").status {
          401 -> poll.Done(Nil)
          _ -> poll.Retry
        }
      })
      == poll.Answered(Nil)
  })
}

pub fn a_revoked_credential_reads_no_image_test() {
  fixture_with(Pictured, fn(ready, port, _) {
    let session = create_session(ready, "revoked-pictures", 950)
    let credential = member(ready, "ui-picture", session, access.Operator)
    let page = opened(port, operate(port, credential, session))
    assert picture(port, page, "1.0", "0").status == 200

    let assert Ok(digest) =
      credential
      |> bit_array.from_string
      |> bootstrap.sha256
      |> bit_array.base16_encode
      |> string.lowercase
      |> access.credential_digest
      as "member digest is valid"
    let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
      as "fixture administration opens the durable catalogue"
    assert access.revoke_credential(store, digest) == Ok(Nil)
    assert catalogue.close(store) == Ok(Nil)
    assert picture(port, page, "1.0", "0").status == 401
  })
}

pub fn without_ui_the_image_route_does_not_exist_test() {
  daemon_server_test.fixture(fn(_, _, port, _) {
    let session = "0198c0de-0000-7000-8000-000000000001"
    assert get(port, "/ui/p/k/sessions/" <> session <> "/image/1.0/0", [
        host(port),
        #("sec-fetch-site", "same-origin"),
      ]).status
      == 404
  })
}

// --- inviting from an owner's page (protocol-change/051, the addendum) --------

// A session that is shared (`SessionOnly`) and resident, which is the only
// kind the daemon lets anyone else into.
fn create_shared_session(
  ready: root.Ready(String),
  key: String,
  seed: Int,
) -> String {
  let assert Ok(created) =
    manager.create_scoped(
      ready.registry,
      manager.Creation(
        key,
        ready.state_root,
        key,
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
      scope: domain.SessionOnly,
      configuration: "",
    )
    as "the shared session is created"
  let id = created.registration.id
  let assert poll.Answered(_) =
    poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.resolve(ready.registry, id) {
        Ok(instance) -> poll.Done(instance)
        Error(_) -> poll.Retry
      }
    })
    as "the session becomes resident"
  id
}

// What an invitation answer carries, one field to a line.
type Minted {
  Minted(
    command: String,
    token: String,
    principal: String,
    role: String,
    expires_in_ms: Int,
    page: String,
  )
}

fn minted(answer: Answer) -> Minted {
  assert answer.status == 292
  let assert [command, token, principal, role, expires, page] =
    string.split(answer.body, "\n")
    as "an invitation is six lines"
  let assert Ok(expires_in_ms) = int.parse(expires) as "a lifetime"
  Minted(command:, token:, principal:, role:, expires_in_ms:, page:)
}

// The page's socket as an invitation asks for one, for the role named.
fn invite(port: Int, entered: Entered, role: String) -> Answer {
  invite_with(port, entered, role, [])
}

fn invite_with(
  port: Int,
  entered: Entered,
  role: String,
  more: List(#(String, String)),
) -> Answer {
  get(port, entered.page <> "/ws?csrf-token=" <> entered.nonce, [
    host(port),
    #("cookie", "loom_ui=" <> entered.cookie),
    #("origin", "http://127.0.0.1:" <> int.to_string(port)),
    #("x-invite-role", role),
    ..more
  ])
}

fn catalogue_rows(
  state_root: String,
  query: String,
  with: List(sqlight.Value),
) {
  let assert Ok(db) = sqlight.open(state_root <> "/catalogue.db")
    as "a read connection opens"
  let assert Ok(rows) =
    sqlight.query(
      query,
      on: db,
      with:,
      expecting: decode.at([0], decode.string),
    )
    as "the catalogue answers"
  assert sqlight.close(db) == Ok(Nil)
  rows
}

fn members(state_root: String) -> List(String) {
  catalogue_rows(
    state_root,
    "SELECT principal_id FROM access_principals WHERE kind = 'member' ORDER BY principal_id",
    [],
  )
}

fn role_in(
  state_root: String,
  principal: String,
  session: String,
) -> List(String) {
  catalogue_rows(
    state_root,
    "SELECT role FROM access_memberships WHERE principal_id = ? AND session_id = ?",
    [sqlight.text(principal), sqlight.text(session)],
  )
}

fn grants_of(state_root: String, principal: String) -> List(String) {
  catalogue_rows(
    state_root,
    "SELECT session_id FROM access_memberships WHERE principal_id = ?",
    [sqlight.text(principal)],
  )
}

// An owner's operator page asks the daemon to invite and is given the same
// claim `loomd access invite` makes: a principal the daemon named, a member
// role in this session and no other, an open claim that lives an hour, and a
// command that names this daemon's loopback address and not the token.
pub fn an_owners_operator_page_invites_into_its_own_session_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "invite-one", 951)
    let other = create_shared_session(ready, "invite-two", 952)
    let page = enter(port, operate(port, credential, session))
    let answer = minted(invite(port, page, "observer"))

    assert claim.validate_token(answer.token) == Ok(Nil)
    assert string.starts_with(answer.principal, "guest-")
    assert string.length(answer.principal) == 14
    assert answer.role == "observer"
    assert answer.expires_in_ms == 3_600_000
    assert answer.command
      == "loom claim --addr ws://127.0.0.1:"
      <> int.to_string(port)
      <> "/v2/control"
    assert !string.contains(answer.command, "loomclaim_")
    assert answer.page
      == "http://127.0.0.1:" <> int.to_string(port) <> "/ui/claim"
    assert !string.contains(answer.page, "loomclaim_")

    // The membership is this session's alone, at the role asked for.
    assert role_in(ready.state_root, answer.principal, session) == ["observer"]
    assert grants_of(ready.state_root, answer.principal) == [session]
    assert role_in(ready.state_root, answer.principal, other) == []

    // The claim is open and expires an hour from now, on the wall clock.
    let expiry =
      catalogue_rows(
        ready.state_root,
        "SELECT CAST(expires_at_ms AS TEXT) FROM access_claims WHERE principal_id = ? AND state = 'open'",
        [sqlight.text(answer.principal)],
      )
    let assert [text] = expiry as "one open claim"
    let assert Ok(expires_at) = int.parse(text) as "an instant"
    let remaining = expires_at - bootstrap.system_time_ms()
    assert remaining > 3_500_000 && remaining <= 3_600_000
  })
}

// The owner may pick operator, and the role reaches the catalogue as asked.
// Owner is not a role the control has, so there is nothing to forge.
pub fn the_owner_may_invite_an_operator_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "invite-role", 953)
    let page = enter(port, operate(port, credential, session))
    let answer = minted(invite(port, page, "operator"))
    assert answer.role == "operator"
    assert role_in(ready.state_root, answer.principal, session) == ["operator"]

    // Anything else a header says is the default, an observer.
    let default = minted(invite(port, page, "owner"))
    assert default.role == "observer"
    assert role_in(ready.state_root, default.principal, session) == ["observer"]
  })
}

// Which pages the capability is given to, decided from the router's own
// admission: only an operator's page of the owner's principal. An owner who
// asked for an observer's page, a member operator and a member observer get
// none.
pub fn only_an_owners_operator_page_is_offered_the_capability_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "invite-offer", 954)
    let operator = member(ready, "ui-op", session, access.Operator)
    let watcher = member(ready, "ui-watch", session, access.Observer)

    let owning = enter(port, operate(port, credential, session))
    assert invite(port, owning, "observer").status == 292
    let owner_watching = enter(port, link(port, credential, session))
    assert invite(port, owner_watching, "observer").status == 295
    let operating = enter(port, operate(port, operator, session))
    assert invite(port, operating, "observer").status == 294

    // A member who asked for an operator's page only observes.
    let watching = enter(port, operate(port, watcher, session))
    assert invite(port, watching, "observer").status == 295

    // Only the one invitation was made.
    assert list.length(members(ready.state_root)) == 3
  })
}

// The daemon refuses again if the capability reached a page it was not meant
// for, by the principal and never by the page: a member operator's page that
// asked anyway is `NotOwner`, and nothing is made.
pub fn the_daemon_refuses_a_member_that_reaches_it_anyway_test() {
  fixture_with(Inviting, fn(ready, port, _) {
    let session = create_shared_session(ready, "invite-member", 955)
    let operator = member(ready, "ui-forced", session, access.Operator)
    let page = enter(port, operate(port, operator, session))
    let before = members(ready.state_root)
    let refused =
      invite_with(port, page, "operator", [#("x-invite-force", "1")])
    assert refused.status == 293
    assert refused.body == "NotOwner"
    assert members(ready.state_root) == before
  })
}

// A page that has ended but whose socket is still up invites nobody.
pub fn an_ended_page_invites_nobody_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "invite-ended", 956)
    let page = enter(port, operate(port, credential, session))
    let before = members(ready.state_root)
    let refused =
      invite_with(port, page, "observer", [#("x-switch-ended", "yes")])
    assert refused.status == 293
    assert refused.body == "NotOwner"
    assert members(ready.state_root) == before
  })
}

// A session that still shares its history with its workspace is not shared
// with anyone, and the daemon says how to change that. A refusal that made
// nothing costs none of the credential's invitations, so the owner who hit it
// three times can still invite once the session is isolated.
pub fn a_session_that_is_not_shared_is_refused_and_costs_nothing_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let private = create_session(ready, "invite-private", 957)
    let shared = create_shared_session(ready, "invite-shared", 958)
    let before = members(ready.state_root)
    let private_page = enter(port, operate(port, credential, private))
    list.each(list.repeat(Nil, 5), fn(_) {
      let refused = invite(port, private_page, "observer")
      assert refused.status == 293
      assert refused.body == "NotIsolated"
    })
    assert members(ready.state_root) == before

    let shared_page = enter(port, operate(port, credential, shared))
    assert invite(port, shared_page, "observer").status == 292
  })
}

// The limit is the credential's: `ui_sessions.invite_limit` invitations from
// any of its pages in the window, and the next is `TooMany` on the same page,
// on a second page of the same session, and on a page of another session.
pub fn the_limit_is_the_credentials_across_pages_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let first = create_shared_session(ready, "limit-one", 959)
    let second = create_shared_session(ready, "limit-two", 960)
    let page = enter(port, operate(port, credential, first))
    list.each(list.repeat(Nil, ui_sessions.invite_limit), fn(_) {
      assert invite(port, page, "observer").status == 292
    })
    let made = members(ready.state_root)
    assert list.length(made) == ui_sessions.invite_limit

    let refused = invite(port, page, "observer")
    assert refused.status == 293
    assert refused.body == "TooMany"

    // A fresh page for the same session, and a page of another session,
    // start with nothing left.
    let again = enter(port, operate(port, credential, first))
    assert invite(port, again, "observer").body == "TooMany"
    let elsewhere = enter(port, operate(port, credential, second))
    assert invite(port, elsewhere, "operator").body == "TooMany"
    assert members(ready.state_root) == made
  })
}

// The claim an invitation carries is real: an invitee redeems it once on
// `/v2/claim`, and the daemon keeps only its digest. Neither the token nor
// the invitee's credential is in any file under the state root.
pub fn the_claim_redeems_and_only_its_digest_is_kept_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "invite-claim", 961)
    let page = enter(port, operate(port, credential, session))
    let answer = minted(invite(port, page, "observer"))
    let invitee = claim.random_credential()
    let redeemed =
      daemon_claim_test.redeem(port, answer.token, claim.digest(invitee))
    let assert json.Object(fields) = redeemed as "a reply"
    assert list.key_find(fields, "event")
      == Ok(json.String("credentials.claim"))

    // A second binding with another credential is refused: a claim is single
    // use.
    let other = claim.digest(claim.random_credential())
    let assert json.Object(refusal) =
      daemon_claim_test.redeem(port, answer.token, other)
      as "a refusal"
    assert list.key_find(refusal, "event") == Ok(json.String("error"))

    let assert Ok(files) = simplifile.get_files(ready.state_root)
      as "the state root is readable"
    list.each(files, fn(path) {
      let assert Ok(bytes) = simplifile.read_bits(path) as "a state file reads"
      assert !holds(bytes, bit_array.from_string(answer.token))
      assert !holds(bytes, bit_array.from_string(invitee))
    })
  })
}

fn holds(haystack: BitArray, needle: BitArray) -> Bool {
  let size = bit_array.byte_size(needle)
  holds_from(haystack, needle, size, 0, bit_array.byte_size(haystack) - size)
}

fn holds_from(haystack, needle, size, offset, last) -> Bool {
  case offset > last {
    True -> False
    False ->
      case bit_array.slice(haystack, offset, size) == Ok(needle) {
        True -> True
        False -> holds_from(haystack, needle, size, offset + 1, last)
      }
  }
}

// --- opening a saved session (protocol-change/065, the third pull request) ----

// Stops `session` and waits until the registry says it is saved.
fn saved(ready: root.Ready(String), session: String) -> Nil {
  let assert Ok(_) = manager.stop_session(ready.registry, session)
    as "stop requested"
  assert poll.until(within: 2000, every: 1, attempt: fn() {
      case manager.get(ready.registry, session) {
        Ok(manager.View(status: manager.Saved, ..)) -> poll.Done(Nil)
        Ok(_) -> poll.Retry
        Error(error) -> poll.Fail(error)
      }
    })
    == poll.Answered(Nil)
}

// Whether the registry holds `session` as saved.
fn is_saved(ready: root.Ready(String), session: String) -> Bool {
  case manager.get(ready.registry, session) {
    Ok(manager.View(status: manager.Saved, ..)) -> True
    _ -> False
  }
}

// A page's standing for the member `name`, whose credential `member` made, with
// a fresh table of tickets to mint into.
fn standing_of(
  ready: root.Ready(String),
  name: String,
  ceiling: access.Role,
) -> #(ui_socket.Standing(String), ui_sessions.Sessions) {
  let assert Ok(tickets) =
    ui_sessions.start(ui_sessions.Settings(
      now: bootstrap.monotonic_time_ms,
      wall: bootstrap.system_time_ms,
      entropy: token.production_entropy(),
      ticket_ms: ui_sessions.ticket_ms,
      device_ms: ui_sessions.device_ms,
      session_ms: ui_sessions.session_ms,
    ))
    as "the web view's tables start"
  let assert Ok(digest) =
    { name <> "-token" }
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the digest is valid"
  #(
    ui_socket.Standing(
      registry: ready.registry,
      digest:,
      principal: name,
      ceiling:,
      reach: ui_sessions.Workspace,
      origin: ui_sessions.Fresh,
      login: None,
    ),
    tickets,
  )
}

fn page_open() -> Result(Int, Nil) {
  Ok(bootstrap.monotonic_time_ms() + 60_000)
}

// The steps of `resume_for`, one at a time, each against the real registry: an
// operator opens a saved session and is given a ticket for its page, and the
// registry then holds the session as resident. A resident session resumes too,
// since the open is idempotent.
pub fn an_operator_resumes_a_saved_session_and_is_minted_a_ticket_test() {
  fixture(fn(ready, _, _) {
    let session = create_session(ready, "resume-ok", 1001)
    let _ = member(ready, "ui-resumer", session, access.Operator)
    let #(standing, tickets) = standing_of(ready, "ui-resumer", access.Operator)
    saved(ready, session)
    let assert sessions.Ticketed(path) =
      ui_socket.resume_for(standing, tickets, page_open, session, within: 5000)
      as "the session opens and a ticket is minted"
    assert string.starts_with(path, "/ui/sessions/" <> session <> "?ticket=")
    assert is_saved(ready, session) == False
    assert result.is_ok(manager.resolve(ready.registry, session))

    // Resident already: the open is idempotent, so the same call mints again.
    let assert sessions.Ticketed(again) =
      ui_socket.resume_for(standing, tickets, page_open, session, within: 5000)
      as "a resident session resumes too"
    assert string.starts_with(again, "/ui/sessions/" <> session <> "?ticket=")
  })
}

// Each refusal opens nothing: the session is as saved afterwards as it was.
pub fn a_resume_refuses_and_opens_nothing_test() {
  fixture(fn(ready, _, _) {
    let held = create_session(ready, "resume-held", 1002)
    saved(ready, held)
    let watched = create_session(ready, "resume-watched", 1003)
    saved(ready, watched)
    let other = create_session(ready, "resume-other", 1004)
    saved(ready, other)
    let _ = member(ready, "ui-refused", held, access.Operator)
    also_holds(ready, "ui-refused", watched, access.Observer)
    let #(standing, tickets) = standing_of(ready, "ui-refused", access.Operator)
    let resume = fn(standing, open, target) {
      ui_socket.resume_for(standing, tickets, open, target, within: 2000)
    }

    // An observer member is told to ask an operator, as the control command's
    // own check refuses, and the session stays saved.
    assert resume(standing, page_open, watched)
      == sessions.Declined(sessions.NotOperator)

    // A session the principal holds nothing in, one that does not exist and
    // text that is no identity are the same refusal.
    list.each(
      [other, "01900000-0000-7000-8000-000000000000", "not a session", ""],
      fn(target) {
        assert resume(standing, page_open, target)
          == sessions.Declined(sessions.NotHeld)
      },
    )

    // A page minted to read opens nothing, though its principal operates the
    // session, and a page that has ended asks nothing.
    assert resume(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        held,
      )
      == sessions.Declined(sessions.NotHeld)
    assert resume(standing, fn() { Error(Nil) }, held)
      == sessions.Declined(sessions.NotHeld)

    assert is_saved(ready, held)
    assert is_saved(ready, watched)
    assert is_saved(ready, other)
  })
}

// A session that is not resident within the wait is refused in the fixed words,
// and the refusal minted nothing: a later exchange of any ticket would find
// none for it.
pub fn an_open_that_outlasts_the_wait_mints_nothing_test() {
  fixture(fn(ready, _, _) {
    let session = create_session(ready, "slow-wait", 1005)
    let _ = member(ready, "ui-slow", session, access.Operator)
    let #(standing, tickets) = standing_of(ready, "ui-slow", access.Operator)
    saved(ready, session)
    assert ui_socket.resume_for(
        standing,
        tickets,
        page_open,
        session,
        within: 200,
      )
      == sessions.Declined(sessions.NotOpened)
    assert sessions.reason_words(sessions.NotOpened)
      == "That session did not open. Resume it from a terminal."
  })
}

// A creation the registry accepts and whose session cannot start, for a
// configuration that is bad, says why in the startup reason the registry kept
// for that operation, and the reservation that never initialized a database is
// released: the list holds nothing for it, and the same creation made again once
// the cause is corrected succeeds. The release is the registry's own delete, so
// it is what the owner's Delete button would do, made for them.
pub fn a_creation_that_cannot_start_says_why_and_is_released_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "failing-known", 1130)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    let attempt = fn(name, seed) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        registry_create(ready, seed),
        registry_release(ready, credential),
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        name,
        creations.Private,
        creations.default_roles,
        within: 3000,
      )
    }

    assert attempt("broken-config", 1131)
      == creations.Unstarted(Some(broken_reason), creations.Dropped)
    assert session_count(ready, credential) == before

    // The corrected configuration is the same press with a name the stub no
    // longer refuses, and it opens.
    let assert creations.Ticketed(path) = attempt("fixed-config", 1132)
    assert string.starts_with(path, "/ui/sessions/")
    assert session_count(ready, credential) == before + 1
  })
}

// A release the registry refuses leaves the reserved row for the owner's Delete,
// and the answer still carries the reason and does not claim the session was
// dropped.
pub fn a_refused_release_keeps_the_row_and_the_reason_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "kept-known", 1133)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        registry_create(ready, 1134),
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "broken-kept",
        creations.Private,
        creations.default_roles,
        within: 3000,
      )
      == creations.Unstarted(Some(broken_reason), creations.InList)
    assert session_count(ready, credential) == before + 1
  })
}

// Only the owner's creation reaches a startup reason: a member's page is refused
// as not the owner before any session exists, so it holds no reason and the
// registry gains no row.
pub fn a_member_page_learns_no_startup_reason_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "member-known", 1135)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    assert ui_socket.create_for(
        ui_socket.Standing(..standing, principal: "someone-else"),
        tickets,
        page_open,
        registry_create(ready, 1136),
        registry_release(ready, credential),
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "broken-member",
        creations.Private,
        creations.default_roles,
        within: 3000,
      )
      == creations.Declined(creations.NotOwner)
    assert session_count(ready, credential) == before
  })
}

// The wait runs in a task of its own: the call that starts it returns before
// the slow session has opened, and the answer arrives afterwards from the task,
// as the message the page's component is waiting for.
pub fn the_wait_runs_off_the_callers_process_test() {
  fixture(fn(ready, _, _) {
    let session = create_session(ready, "slow-task", 1006)
    let _ = member(ready, "ui-task", session, access.Operator)
    let #(standing, tickets) = standing_of(ready, "ui-task", access.Operator)
    saved(ready, session)
    let answers = process.new_subject()
    ui_socket.resume_task(standing, tickets, page_open, session, fn(answer) {
      process.send(answers, #(answer, process.self()))
    })
    assert process.receive(answers, 0) == Error(Nil)
    let assert Ok(#(sessions.Ticketed(path), task)) =
      process.receive(answers, 10_000)
      as "the task answers once the session is resident"
    assert string.starts_with(path, "/ui/sessions/" <> session <> "?ticket=")
    assert task != process.self()
  })
}

// The home's activity read asks the sessions in a task of its own: the call
// that starts it returns before the slowest session has answered, so the page's
// runtime is never held for the deadline, and the answer then arrives from the
// task, naming the sessions the page asked about.
pub fn the_activity_read_runs_off_the_callers_process_test() {
  let answers = process.new_subject()
  let asked = process.new_subject()
  let ask = fn(ids) {
    process.send(asked, ids)
    process.sleep(300)
    [#("A", sessions.Working)]
  }
  ui_socket.activity_task(ask, ["A", "B"], fn(rows) {
    process.send(answers, #(rows, process.self()))
  })

  // Nothing has answered when the call returns, and the task is another
  // process.
  assert process.receive(answers, 0) == Error(Nil)
  assert process.receive(asked, 5000) == Ok(["A", "B"])
  let assert Ok(#(rows, task)) = process.receive(answers, 5000)
    as "the task answers once the sessions have"
  assert rows == [#("A", sessions.Working)]
  assert task != process.self()
}

// An observer page's socket gate refuses before any task starts, so nothing is
// opened for it, and an operator's page starts the work.
pub fn only_an_operators_page_starts_the_task_test() {
  let refused = process.new_subject()
  let started = process.new_subject()
  let deliver = fn(answer) { process.send(refused, answer) }
  let start = fn() { process.send(started, Nil) }
  ui_socket.resumed_for(ui_socket.Observing, deliver, start)
  assert process.receive(refused, 0) == Ok(sessions.Declined(sessions.NotHeld))
  assert process.receive(started, 0) == Error(Nil)
  ui_socket.resumed_for(ui_socket.Operating, deliver, start)
  ui_socket.resumed_for(ui_socket.Owning, deliver, start)
  assert process.receive(started, 0) == Ok(Nil)
  assert process.receive(started, 0) == Ok(Nil)
  assert process.receive(refused, 0) == Error(Nil)
}

// The whole path through the router: a press on a saved session's row on an
// operator home opens it, and the ticket becomes a page of that session in the
// tab, a `Workspace` page like any a home opens.
pub fn a_saved_session_opens_from_the_home_and_the_tab_lands_on_it_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "home-resume", 1007)
    saved(ready, session)
    let home = enter(port, operator_home(port, credential))
    let asked =
      home_socket(port, home, [
        #("x-switch-target", session),
        #("x-resume", "task"),
      ])
    assert asked.status == 290
    assert reach_of(asked) == "workspace"
    assert string.starts_with(
      asked.body,
      "/ui/sessions/" <> session <> "?ticket=",
    )
    assert is_saved(ready, session) == False
    let page = enter(port, asked.body)
    assert open_page(port, page).status == 200
    assert open_page(port, home).status == 200
    assert exchange(port, asked.body).status == 401
  })
}

// A home minted to read is refused for a forged resume, and the session stays
// saved: the daemon decides from the grant it holds, whatever the socket
// forwarded.
pub fn an_observer_homes_forged_resume_is_refused_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "home-observer-resume", 1008)
    saved(ready, session)
    let home = enter(port, home_link(port, credential, []))
    let refused =
      home_socket(port, home, [
        #("x-switch-target", session),
        #("x-resume", "task"),
      ])
    assert refused.status == 291
    assert refused.body == "NotHeld"
    assert is_saved(ready, session)
  })
}

// An operator-ceiling page may not open a session its principal only observes,
// from the home or from a session page, whatever the ceiling says: the daemon
// takes the principal's own role in the target, as the control command does.
pub fn an_observer_member_cannot_resume_from_an_operator_page_test() {
  fixture_with(Switching, fn(ready, port, _) {
    let left = create_session(ready, "resume-left", 1009)
    let target = create_session(ready, "resume-target", 1010)
    let credential = member(ready, "ui-observer-of", left, access.Operator)
    also_holds(ready, "ui-observer-of", target, access.Observer)
    saved(ready, target)
    let operator = [#("page", json.String("operator"))]
    let home = enter(port, home_link(port, credential, operator))
    let from_home =
      home_socket(port, home, [
        #("x-switch-target", target),
        #("x-resume", "task"),
      ])
    assert from_home.status == 291
    assert from_home.body == "NotOperator"

    let page = enter(port, operate(port, credential, left))
    let from_page = ask_with(port, page, target, [#("x-resume", "task")])
    assert from_page.status == 291
    assert from_page.body == "NotOperator"
    assert is_saved(ready, target)
  })
}

// An observer's session page has no resume at all: the socket's gate refuses
// before the daemon is asked, in the words for a session not held.
pub fn an_observer_session_page_cannot_resume_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let left = create_session(ready, "observer-page", 1011)
    let target = create_session(ready, "observer-target", 1012)
    saved(ready, target)
    let page = enter(port, link(port, credential, left))
    let refused = ask_with(port, page, target, [#("x-resume", "task")])
    assert refused.status == 291
    assert refused.body == "NotHeld"
    assert is_saved(ready, target)
  })
}

// A home that has ended but whose socket is still up resumes nothing.
pub fn an_ended_home_resumes_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "ended-resume", 1013)
    saved(ready, session)
    let home = enter(port, operator_home(port, credential))
    let refused =
      home_socket(port, home, [
        #("x-switch-target", session),
        #("x-resume", "task"),
        #("x-switch-ended", "yes"),
      ])
    assert refused.status == 291
    assert refused.body == "NotHeld"
    assert is_saved(ready, session)
  })
}

// --- renaming from a page (protocol-change/067) ------------------------------

// The owner's page standing: the daemon's owner and the digest of the plaintext
// credential the fixture's daemon minted for it.
fn owner_standing(
  ready: root.Ready(String),
  credential: String,
  ceiling: access.Role,
) -> ui_socket.Standing(String) {
  let assert Ok(digest) =
    credential
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the owner's digest is valid"
  ui_socket.Standing(
    registry: ready.registry,
    digest:,
    principal: ready.owner.id,
    ceiling:,
    reach: ui_sessions.Workspace,
    origin: ui_sessions.Fresh,
    login: None,
  )
}

// The name the registry holds for `session`.
fn name_of(ready: root.Ready(String), session: String) -> String {
  let assert Ok(view) = manager.get(ready.registry, session)
    as "the session is listed"
  view.registration.name
}

// The owner's page renames its session through the registry's owner-checked
// rename. The name is trimmed first, and the answer carries the name the
// catalogue now holds, which the registry's own listing agrees with.
pub fn an_owners_page_renames_its_session_through_the_registry_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-owner", 1101)
    let standing = owner_standing(ready, credential, access.Operator)
    assert ui_socket.rename_for(
        standing,
        page_open,
        ready.epoch,
        session,
        "  review auth  ",
      )
      == renames.Renamed("review auth")
    assert name_of(ready, session) == "review auth"

    // Naming it again to what it already is stores the same name.
    assert ui_socket.rename_for(
        standing,
        page_open,
        ready.epoch,
        session,
        "review auth",
      )
      == renames.Renamed("review auth")
  })
}

// Each refusal stores nothing: a member, a forged or unknown session identity, a
// page that has ended, a page minted to read, a stale epoch and a principal the
// page was not admitted for are the owner-only words, and a name that breaks the
// display-name rule is the name's own. The session keeps its name throughout, and
// so does another session.
pub fn a_page_rename_refuses_and_stores_nothing_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-held", 1102)
    let other = create_session(ready, "rename-other", 1103)
    let _ = member(ready, "ui-renamer", session, access.Operator)
    let owner = owner_standing(ready, credential, access.Operator)
    let #(member_standing, _) =
      standing_of(ready, "ui-renamer", access.Operator)
    let rename = fn(standing, open, epoch, target, name) {
      ui_socket.rename_for(standing, open, epoch, target, name)
    }
    let refused = renames.Declined(renames.NotOwner)

    // A member operator of the very session is not the owner, even holding a
    // credential that authenticates.
    assert rename(member_standing, page_open, ready.epoch, session, "mine")
      == refused

    // A forged identity: not a session's, empty, or canonical but unknown. The
    // owner is refused the same way, so a page learns nothing about which.
    list.each(
      ["not a session", "", "01900000-0000-7000-8000-000000000000"],
      fn(target) {
        assert rename(owner, page_open, ready.epoch, target, "forged")
          == refused
      },
    )

    // The page has ended, was minted to read, or holds a daemon lifetime that is
    // no longer the daemon's.
    assert rename(owner, fn() { Error(Nil) }, ready.epoch, session, "late")
      == refused
    assert rename(
        ui_socket.Standing(..owner, ceiling: access.Observer),
        page_open,
        ready.epoch,
        session,
        "watching",
      )
      == refused
    assert rename(owner, page_open, "an-earlier-epoch", session, "stale")
      == refused

    // The owner's credential for a principal the page was not admitted as.
    assert rename(
        ui_socket.Standing(..owner, principal: "someone-else"),
        page_open,
        ready.epoch,
        session,
        "swapped",
      )
      == refused

    // Names the catalogue refuses: blank, control, zero-width and
    // direction-changing characters, and past 256 bytes.
    list.each(
      [
        "",
        "   ",
        "line\nbreak",
        "bell\u{7}",
        "reversed \u{202E}name",
        "zero\u{200B}width",
        string.repeat("x", 257),
      ],
      fn(name) {
        assert rename(owner, page_open, ready.epoch, session, name)
          == renames.Declined(renames.InvalidName)
      },
    )
    assert name_of(ready, session) == "rename-held"
    assert name_of(ready, other) == "rename-other"
  })
}

// The page's request runs in a task of its own and the answer is handed to the
// function the page's runtime gave, from that task: the call returns to its
// caller, and the answer arrives from another process.
pub fn the_rename_runs_in_a_task_and_delivers_its_answer_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-task", 1104)
    let owner = owner_standing(ready, credential, access.Operator)
    let answered = process.new_subject()
    ui_socket.rename_task(
      owner,
      page_open,
      ready.epoch,
      session,
      "from a task",
      fn(answer) { process.send(answered, #(process.self(), answer)) },
    )
    let assert Ok(#(pid, answer)) = process.receive(answered, 5000)
      as "the task answers"
    assert answer == renames.Renamed("from a task")
    assert pid != process.self()
    assert name_of(ready, session) == "from a task"

    // A refusal is delivered too, so a page that stays open is always answered.
    ui_socket.rename_task(
      owner,
      page_open,
      ready.epoch,
      "not a session",
      "x",
      fn(answer) { process.send(answered, #(process.self(), answer)) },
    )
    let assert Ok(#(_, refusal)) = process.receive(answered, 5000)
      as "the task answers a refusal"
    assert refusal == renames.Declined(renames.NotOwner)
  })
}

// --- creating a session (protocol-change/065, the fourth pull request) --------

// The digest of a plaintext credential, as the registry stores it.
fn digest_of(credential: String) -> access.Digest {
  let assert Ok(digest) =
    credential
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the digest is valid"
  digest
}

// How many sessions the owner's authorized read lists: what exists in the
// catalogue, which a refused creation must leave as it was.
fn session_count(ready: root.Ready(String), credential: String) -> Int {
  let assert Ok(#(_, views)) =
    manager.authorized_page(ready.registry, digest_of(credential), after: "")
    as "the owner's read answers"
  list.length(views)
}

// The identity in a ticket's exchange address, `/ui/sessions/<id>?ticket=...`.
fn session_of(path: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(path, "/ui/sessions/")
    as "a session exchange"
  let assert Ok(#(id, _)) = string.split_once(rest, "?") as "the ticket follows"
  id
}

// The owner's standing, as the home's socket holds it, with a fresh table of
// tickets to mint into.
fn creator_standing(
  ready: root.Ready(String),
  credential: String,
  ceiling: access.Role,
) -> #(ui_socket.Standing(String), ui_sessions.Sessions) {
  let assert Ok(tickets) =
    ui_sessions.start(ui_sessions.Settings(
      now: bootstrap.monotonic_time_ms,
      wall: bootstrap.system_time_ms,
      entropy: token.production_entropy(),
      ticket_ms: ui_sessions.ticket_ms,
      device_ms: ui_sessions.device_ms,
      session_ms: ui_sessions.session_ms,
    ))
    as "the web view's tables start"
  #(
    ui_socket.Standing(
      registry: ready.registry,
      digest: digest_of(credential),
      principal: ready.owner.id,
      ceiling:,
      reach: ui_sessions.Workspace,
      origin: ui_sessions.Fresh,
      login: None,
    ),
    tickets,
  )
}

// A `create` that makes nothing and says how often it was asked, answering with
// the view of a session that already exists, so a test can follow the daemon's
// steps without a second session of the fixture's one seeded identity.
fn counting_create(
  ready: root.Ready(String),
  existing: String,
  asked: process.Subject(manager.Creation),
) -> fn(access.Principal, manager.Creation, domain.Scope) ->
  Result(manager.View, String) {
  fn(_, creation, _) {
    process.send(asked, creation)
    manager.get(ready.registry, existing) |> result.replace_error("unavailable")
  }
}

// The whole path through the router: a press on "New session" on the owner's
// operator home creates a session in a workspace the owner already runs one in,
// with the typed name and the scope the box chose, opens it and mints a ticket,
// and the ticket becomes a page of the new session in the tab, a `Workspace`
// page like any a home opens.
pub fn an_owners_home_creates_a_session_and_the_tab_lands_on_it_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let _known = create_session(ready, "create-known", 1101)
    let before = session_count(ready, credential)
    let home = enter(port, operator_home(port, credential))
    let asked =
      home_socket(port, home, [
        #("x-create-workspace", ready.state_root),
        #("x-create-name", "  fresh session  "),
        #("x-create-sharing", "shareable"),
      ])
    assert asked.status == 290
    assert reach_of(asked) == "workspace"
    assert string.starts_with(asked.body, "/ui/sessions/")
    let created = session_of(asked.body)
    assert session_count(ready, credential) == before + 1

    // The registry holds what the form said, resident, in the owner's
    // workspace, with the scope the box chose.
    let assert Ok(view) = manager.get(ready.registry, created)
    assert view.registration.name == "fresh session"
    assert view.registration.workspace == ready.state_root
    assert result.is_ok(manager.resolve(ready.registry, created))
    let assert Ok(shared) = manager.session_domain(ready.registry, created)
    assert shared.scope == domain.SessionOnly

    // The tab lands on it, and the ticket is spent.
    let page = enter(port, asked.body)
    assert open_page(port, page).status == 200
    assert open_page(port, home).status == 200
    assert exchange(port, asked.body).status == 401
  })
}

// Without the box and without a name the session is private and named for its
// workspace's folder, as the terminal names one.
pub fn a_blank_form_makes_a_private_session_named_for_its_folder_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let _known = create_session(ready, "create-blank", 1102)
    let home = enter(port, operator_home(port, credential))
    let asked =
      home_socket(port, home, [#("x-create-workspace", ready.state_root)])
    assert asked.status == 290
    let created = session_of(asked.body)
    let assert Ok(view) = manager.get(ready.registry, created)
    let assert Ok(folder) = list.last(string.split(ready.state_root, "/"))
    assert view.registration.name == folder
    let assert Ok(private) = manager.session_domain(ready.registry, created)
    assert private.scope == domain.WorkspacePrivate
  })
}

// A member's operator home is handed no capability, and a forged creation that
// reaches the daemon anyway is refused from the grant it holds, whatever the
// frame said. An owner's page minted to read is refused the same way. Nothing
// is created by any of them.
pub fn a_members_and_an_observers_home_create_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "create-refused", 1103)
    let before = session_count(ready, credential)
    let operator = [#("page", json.String("operator"))]
    let grant = member(ready, "ui-creator", session, access.Operator)
    let members_home = enter(port, home_link(port, grant, operator))
    let observers_home = enter(port, home_link(port, credential, []))
    let ask = [#("x-create-workspace", ready.state_root)]

    list.each([members_home, observers_home], fn(home) {
      let plain = home_socket(port, home, ask)
      assert plain.status == 289
      let forced = home_socket(port, home, [#("x-create-force", "yes"), ..ask])
      assert forced.status == 291
      assert forced.body == "NotOwner"
    })
    assert session_count(ready, credential) == before
  })
}

// The workspace is the owner's own list's and never a path: a directory the
// owner holds no session in is refused and nothing is created, whatever the
// frame named, and so is a name the page's text rule refuses.
pub fn a_forged_workspace_or_name_creates_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let _known = create_session(ready, "create-forged", 1104)
    let before = session_count(ready, credential)
    let home = enter(port, operator_home(port, credential))
    list.each(
      ["/tmp", "/", ready.state_root <> "/..", "not a path", ""],
      fn(workspace) {
        let refused =
          home_socket(port, home, [#("x-create-workspace", workspace)])
        assert refused.status == 291
        assert refused.body == "NotKnown"
      },
    )
    list.each([string.repeat("n", 257)], fn(name) {
      let refused =
        home_socket(port, home, [
          #("x-create-workspace", ready.state_root),
          #("x-create-name", name),
        ])
      assert refused.status == 291
      assert refused.body == "InvalidName"
    })
    assert session_count(ready, credential) == before
  })
}

// A home that has ended but whose socket is still up creates nothing: its
// `open` no longer answers, which is also the epoch check, since a page's UI
// session lives in this daemon's memory and no earlier daemon's page answers.
pub fn an_ended_home_creates_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let _known = create_session(ready, "create-ended", 1105)
    let before = session_count(ready, credential)
    let home = enter(port, operator_home(port, credential))
    let refused =
      home_socket(port, home, [
        #("x-create-workspace", ready.state_root),
        #("x-switch-ended", "yes"),
      ])
    assert refused.status == 291
    assert refused.body == "NotOwner"
    assert session_count(ready, credential) == before
  })
}

// The whole path through the router for the inbox's message field
// (protocol-change/118): the owner's operating home resolves the session as its
// principal. A session the registry does not hold is `NotHeld`, and one it holds
// that is saved, or whose gateway is not running, is `NotResident`, so the page
// can word each. Nothing is sent by either, since there is no gateway to send to.
pub fn an_owners_home_resolves_the_session_it_sends_to_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "send-held", 1201)
    let home = enter(port, operator_home(port, credential))
    let send = fn(target) {
      home_socket(port, home, [#("x-send-session", target)])
    }

    // Held and resident, with no gateway behind it in this rig.
    let resident = send(session)
    assert resident.status == 291
    assert resident.body == "NotResident"

    // Held and saved.
    saved(ready, session)
    let stopped = send(session)
    assert stopped.status == 291
    assert stopped.body == "NotResident"

    // Not held at all.
    let unknown = send("01HXNOSUCHSESSION")
    assert unknown.status == 291
    assert unknown.body == "NotHeld"
  })
}

// A member's operator home and an observer's home are handed no capability, and
// a forged send that reaches the daemon anyway is refused from the grant the page
// holds, whatever the frame said. A page that has ended is refused the same way.
pub fn a_members_and_an_observers_home_send_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "send-refused", 1202)
    let operator = [#("page", json.String("operator"))]
    let grant = member(ready, "ui-sender", session, access.Operator)
    let members_home = enter(port, home_link(port, grant, operator))
    let observers_home = enter(port, home_link(port, credential, []))

    list.each([members_home, observers_home], fn(home) {
      let plain = home_socket(port, home, [#("x-send-session", session)])
      assert plain.status == 289
      let forced =
        home_socket(port, home, [
          #("x-send-session", session),
          #("x-send-force", "yes"),
        ])
      assert forced.status == 291
      assert forced.body == "NotHeld"
    })

    let owners_home = enter(port, operator_home(port, credential))
    let ended =
      home_socket(port, owners_home, [
        #("x-send-session", session),
        #("x-switch-ended", "yes"),
      ])
    assert ended.status == 291
    assert ended.body == "NotHeld"
  })
}

// A draft with nothing in it, or over the bound, is refused by the daemon
// whatever the page checked, and the words are the gateway-side refusal's, not a
// resolution failure: the session is never looked up.
pub fn an_empty_or_oversized_message_is_not_sent_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "send-bounds", 1203)
    let home = enter(port, operator_home(port, credential))

    list.each(["   ", "", string.repeat("m", 16_385)], fn(text) {
      let refused =
        home_socket(port, home, [
          #("x-send-session", session),
          #("x-send-text", text),
        ])
      assert refused.status == 291
      assert string.starts_with(refused.body, "NotAccepted")
    })
  })
}

// `thread_send_for` against the real registry: the page's standing is judged
// before `send` is asked, so a page that may not send reaches nobody, and an
// owner's page reaches `send` with exactly the session, the text and the delivery
// it was given.
pub fn a_send_is_asked_only_for_an_owners_operating_page_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let send = fn(session, text, delivery) {
      process.send(asked, #(session, text, delivery))
      thread_send.Delivered(thread_send.Queued)
    }

    assert ui_socket.thread_send_for(
        standing,
        page_open,
        send,
        "S1",
        "go on",
        session_operator.Steer,
      )
      == thread_send.Delivered(thread_send.Queued)
    assert process.receive(asked, 0)
      == Ok(#("S1", "go on", session_operator.Steer))

    // Each of an observer's ceiling, another principal's page and an ended page
    // is `NotHeld`, and none reaches `send`.
    let refused = thread_send.Refused(thread_send.NotHeld)
    assert ui_socket.thread_send_for(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        send,
        "S1",
        "go on",
        session_operator.Prompt,
      )
      == refused
    assert ui_socket.thread_send_for(
        ui_socket.Standing(..standing, principal: "someone-else"),
        page_open,
        send,
        "S1",
        "go on",
        session_operator.Prompt,
      )
      == refused
    assert ui_socket.thread_send_for(
        standing,
        fn() { Error(Nil) },
        send,
        "S1",
        "go on",
        session_operator.Prompt,
      )
      == refused

    // A revoked credential authenticates as nobody.
    revoke(ready.state_root, credential)
    assert ui_socket.thread_send_for(
        standing,
        page_open,
        send,
        "S1",
        "go on",
        session_operator.Prompt,
      )
      == refused
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// `answer_ask_for` judges the page's standing before the door is asked, as
// `thread_send_for` does: an ended page and an observer's ceiling are each
// declined as `forbidden`, and the send, which would deliver the prompt, is
// never called (protocol-change/120).
pub fn an_answer_is_asked_only_for_an_owners_operating_page_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let send = fn(session, strand, text, delivery) {
      process.send(asked, #(session, strand, text, delivery))
      thread_send.Delivered(thread_send.Admitted)
    }
    let endpoint = fn(_) { None }
    let declined =
      Error(
        attention_door.Declined(attention_door.Refusal(
          "forbidden",
          "this page cannot answer",
        )),
      )

    assert ui_socket.answer_ask_for(
        standing,
        fn() { Error(Nil) },
        endpoint,
        send,
        "S1",
        "ask-0123456789",
        1,
        json.Object([]),
      )
      == declined
    assert ui_socket.answer_ask_for(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        endpoint,
        send,
        "S1",
        "ask-0123456789",
        1,
        json.Object([]),
      )
      == declined
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// A message to a named strand judges the page's standing before the gateway is
// asked, as `thread_send_for` does, and refuses an empty text. A strand the
// session no longer has is the gateway's own word and reaches the page as it is
// (protocol-change/120).
pub fn a_strand_message_is_asked_only_for_an_owners_operating_page_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let send = fn(session, strand, text, delivery) {
      process.send(asked, #(session, strand, text, delivery))
      thread_send.Refused(thread_send.UnknownStrand)
    }
    let refused = thread_send.Refused(thread_send.NotHeld)

    // An ended page and an observer's ceiling never reach the gateway.
    assert ui_socket.strand_send_for(
        standing,
        fn() { Error(Nil) },
        send,
        "S1",
        "sub:main/a",
        "retry",
        session_operator.Prompt,
      )
      == refused
    assert ui_socket.strand_send_for(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        send,
        "S1",
        "sub:main/a",
        "retry",
        session_operator.Prompt,
      )
      == refused
    assert process.receive(asked, 0) == Error(Nil)

    // An empty text is refused before the gateway too.
    let assert thread_send.Refused(thread_send.NotAccepted(_)) =
      ui_socket.strand_send_for(
        standing,
        page_open,
        send,
        "S1",
        "sub:main/a",
        "  ",
        session_operator.Prompt,
      )
    assert process.receive(asked, 0) == Error(Nil)

    // The owner's operating page sends to the strand it named, and the
    // gateway's word about an unknown strand is the answer.
    assert ui_socket.strand_send_for(
        standing,
        page_open,
        send,
        "S1",
        "sub:main/a",
        "retry",
        session_operator.Steer,
      )
      == thread_send.Refused(thread_send.UnknownStrand)
    assert process.receive(asked, 0)
      == Ok(#("S1", "sub:main/a", "retry", session_operator.Steer))
  })
}

// What the door says to the page is worded from constants: a prompt that was
// delivered and not settled says the ask may still be open, a refusal that sent
// nothing says the ask is still open, and no text of a person or a session is
// repeated.
pub fn the_doors_words_reach_the_page_as_fixed_words_test() {
  assert ui_socket.answer_outcome(
      Ok(attention_door.Answered(thread_send.Admitted, 8)),
    )
    == home.Succeeded("Answered. Delivered to the strand · admitted")
  assert ui_socket.answer_outcome(
      Error(
        attention_door.Declined(attention_door.Refusal(
          "conflict",
          "that ask was already answered",
        )),
      ),
    )
    == home.Failed("Not sent: that ask was already answered")
  assert ui_socket.answer_outcome(
      Error(attention_door.NotSent(thread_send.QueueFull)),
    )
    == home.Failed("Not sent: its queue is full. The ask is still open.")
  assert ui_socket.answer_outcome(
      Error(
        attention_door.Unsettled(attention_door.Refusal(
          "conflict",
          "delivered; the record changed",
        )),
      ),
    )
    == home.Failed(
      "Delivered, but delivered; the record changed. The ask may still be open.",
    )
  assert ui_socket.close_outcome(Ok(4)) == home.Succeeded("Closed.")
  assert ui_socket.close_outcome(
      Error(attention_door.Refusal("conflict", "the record changed")),
    )
    == home.Failed("Not closed: the record changed")
}

// A rail's answer needs the page open, and then the door's own authority:
// an ended page is declined as `forbidden` before anything is sent, and a
// session the credential does not hold is told no such session, with nothing
// sent either way (protocol-change/120).
pub fn a_rail_answer_needs_an_open_page_and_the_doors_authority_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let send = fn(strand, text) {
      process.send(asked, #(strand, text))
      thread_send.Delivered(thread_send.Admitted)
    }
    let reach =
      attention_door.Reach(
        registry: ready.registry,
        digest: standing.digest,
        endpoint: fn(_) { None },
      )

    assert ui_socket.page_answer_for(
        reach,
        fn() { Error(Nil) },
        send,
        "S1",
        "ask-0123456789",
        1,
        json.Object([]),
      )
      == Error(
        attention_door.Declined(attention_door.Refusal(
          "forbidden",
          "this page cannot answer",
        )),
      )

    let assert Error(attention_door.Declined(attention_door.Refusal(
      code: "not_found",
      ..,
    ))) =
      ui_socket.page_answer_for(
        reach,
        page_open,
        send,
        "S1",
        "ask-0123456789",
        1,
        json.Object([]),
      )
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// A rail's close needs the page open and then the door's own authority, as an
// answer does: an ended page is refused as `forbidden` before the door is read,
// and a session the credential does not hold is told no such session
// (protocol-change/051, the addendum on the live rail's actions).
pub fn a_rail_close_needs_an_open_page_and_the_doors_authority_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let reach =
      attention_door.Reach(
        registry: ready.registry,
        digest: standing.digest,
        endpoint: fn(_) { None },
      )

    assert ui_socket.page_close_for(
        reach,
        fn() { Error(Nil) },
        "S1",
        "find-0123456789",
        1,
        attention.Filed,
      )
      == Error(attention_door.Refusal(
        "forbidden",
        "this page cannot close a find",
      ))

    let assert Error(attention_door.Refusal(code: "not_found", ..)) =
      ui_socket.page_close_for(
        reach,
        page_open,
        "S1",
        "find-0123456789",
        1,
        attention.Dismissed,
      )

    Nil
  })
}

// A rail's dismissal needs the page open and then the door's own authority, as a
// close does: an ended page is refused as `forbidden` before the door is read, and
// a session the credential does not hold is told no such session
// (protocol-change/131).
pub fn a_rail_dismissal_needs_an_open_page_and_the_doors_authority_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let reach =
      attention_door.Reach(
        registry: ready.registry,
        digest: standing.digest,
        endpoint: fn(_) { None },
      )

    assert ui_socket.page_dismiss_for(
        reach,
        fn() { Error(Nil) },
        "S1",
        "sub:a",
        "op-1",
      )
      == Error(attention_door.Refusal(
        "forbidden",
        "this page cannot dismiss a failure",
      ))

    let assert Error(attention_door.Refusal(code: "not_found", ..)) =
      ui_socket.page_dismiss_for(reach, page_open, "S1", "sub:a", "op-1")

    Nil
  })
}

// The home's dismissal is the owner's operating page's alone: an ended page is
// refused as `forbidden`, and the door's words are the page's fixed ones.
pub fn the_homes_dismissal_needs_an_open_owner_page_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)

    assert ui_socket.dismiss_stuck_for(
        standing,
        fn() { Error(Nil) },
        fn(_) { None },
        "S1",
        "sub:a",
        "op-1",
      )
      == Error(attention_door.Refusal(
        "forbidden",
        "this page cannot dismiss a failure",
      ))

    // The door reads the registry afterwards, and an unknown session is told so.
    let assert Error(attention_door.Refusal(code: "not_found", ..)) =
      ui_socket.dismiss_stuck_for(
        standing,
        page_open,
        fn(_) { None },
        "S1",
        "sub:a",
        "op-1",
      )

    assert ui_socket.dismiss_outcome(Ok(Nil)) == home.Succeeded("Dismissed.")
    assert ui_socket.dismiss_outcome(
        Error(attention_door.Refusal("conflict", "that failure moved")),
      )
      == home.Failed("Not dismissed: that failure moved")
    Nil
  })
}

// A rail's retry needs the page open, sends the one fixed prompt to the strand
// it names and words the gateway's answer as the home words the same act.
pub fn a_rail_retry_sends_the_fixed_prompt_from_an_open_page_test() {
  let asked = process.new_subject()
  let send = fn(strand, text) {
    process.send(asked, #(strand, text))

    case strand {
      "gone" -> thread_send.Refused(thread_send.UnknownStrand)
      _ -> thread_send.Delivered(thread_send.Admitted)
    }
  }

  assert ui_socket.page_retry_for(fn() { Error(Nil) }, send, "sub:a")
    == home.Failed("Not sent: this page cannot act")
  assert process.receive(asked, 0) == Error(Nil)

  assert ui_socket.page_retry_for(page_open, send, "sub:a")
    == home.Succeeded("Delivered to the strand · admitted")
  assert process.receive(asked, 0)
    == Ok(#("sub:a", "The last run of this strand failed. Please retry it."))

  assert ui_socket.page_retry_for(page_open, send, "gone")
    == home.Failed("Not sent: that strand no longer exists")
}

// The task answers whether or not the send does: one that finishes is delivered
// as it answered, and one that outlasts its deadline is delivered as not
// accepted, so an outbox that says "Sending…" is always settled.
pub fn a_send_that_outlasts_its_deadline_is_answered_test() {
  let answers = process.new_subject()
  ui_socket.thread_send_within(
    fn() { thread_send.Delivered(thread_send.Admitted) },
    2000,
    fn(answer) { process.send(answers, answer) },
  )
  assert process.receive(answers, 5000)
    == Ok(thread_send.Delivered(thread_send.Admitted))

  ui_socket.thread_send_within(
    fn() {
      process.sleep(10_000)
      thread_send.Delivered(thread_send.Admitted)
    },
    50,
    fn(answer) { process.send(answers, answer) },
  )
  assert process.receive(answers, 5000)
    == Ok(thread_send.Refused(thread_send.Unanswered))
}

// The steps of `create_for` against the real registry, one at a time, with a
// `create` that counts its calls: an owner's page creates, and each of a revoked
// credential, a principal that is not the one the page was admitted for, a page
// minted to read, an ended page and a member's credential is refused before
// `create` is asked.
pub fn each_standing_that_is_not_the_owners_asks_nothing_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "standing-known", 1106)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    let attempt = fn(standing) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        creations.default_roles,
        within: 2000,
      )
    }

    // A principal that is not the one the credential authenticates as.
    assert attempt(ui_socket.Standing(..standing, principal: "someone-else"))
      == creations.Declined(creations.NotOwner)

    // A page minted to read.
    assert attempt(ui_socket.Standing(..standing, ceiling: access.Observer))
      == creations.Declined(creations.NotOwner)

    // A page that has ended.
    assert ui_socket.create_for(
        standing,
        tickets,
        fn() { Error(Nil) },
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        creations.default_roles,
        within: 2000,
      )
      == creations.Declined(creations.NotOwner)

    // A member's credential, with the member's own principal.
    let grant = member(ready, "ui-not-owner", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    assert attempt(ui_socket.Standing(..members, principal: "ui-not-owner"))
      == creations.Declined(creations.NotOwner)

    // A revoked credential authenticates as nobody.
    revoke(ready.state_root, credential)
    assert attempt(standing) == creations.Declined(creations.NotOwner)
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// A creation on an executor (protocol-change/078) asks for a registered place:
// the workspace is a name that is never judged as a folder (the folder check is
// not asked at all), the executor reaches the creation, the scope is
// session-only whatever the sharing said, and a name that is a path is refused
// before anything is asked.
pub fn a_registered_workspace_is_created_as_a_name_on_an_executor_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "registered-known", 1108)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = fn(_, creation, scope) {
      process.send(asked, #(creation, scope))
      manager.get(ready.registry, existing)
      |> result.replace_error("unavailable")
    }
    let attempt = fn(place, name, sharing) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        fn(_) { panic as "a registered name is no folder to check" },
        place,
        name,
        sharing,
        creations.default_roles,
        within: 2000,
      )
    }

    // The name reaches the creation as typed (trimmed), with the executor, as
    // the session-only session an executor's workspace requires. A blank
    // session name is the workspace's.
    let _ = attempt(creations.Registered("box", " app "), "", creations.Private)
    let assert Ok(#(creation, scope)) = process.receive(asked, 0)
    assert creation.workspace == "app"
    assert creation.executor == "box"
    assert creation.name == "app"
    assert creation.configuration == ""
    assert scope == domain.SessionOnly

    // A shareable one is the same scope.
    let _ =
      attempt(creations.Registered("box", "app"), "named", creations.Shareable)
    let assert Ok(#(creation, scope)) = process.receive(asked, 0)
    assert creation.name == "named"
    assert scope == domain.SessionOnly

    // A name that could be a path, or is empty, is refused before `create`.
    assert attempt(
        creations.Registered("box", "/work/app"),
        "",
        creations.Private,
      )
      == creations.Declined(creations.InvalidWorkspaceName)
    assert attempt(creations.Registered("box", "a/b"), "", creations.Private)
      == creations.Declined(creations.InvalidWorkspaceName)
    assert attempt(creations.Registered("box", "  "), "", creations.Private)
      == creations.Declined(creations.InvalidWorkspaceName)
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// A creation in a pool (protocol-change/085) asks for a pooled place: the
// workspace is a name judged as a registered one is, the pool and no executor
// reaches the creation (the daemon picks the executor when the session first
// opens), and the scope is session-only whatever the sharing said.
pub fn a_pooled_workspace_is_created_as_a_name_in_a_pool_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "pooled-known", 1110)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = fn(_, creation, scope) {
      process.send(asked, #(creation, scope))
      manager.get(ready.registry, existing)
      |> result.replace_error("unavailable")
    }
    let attempt = fn(place, name, sharing) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        fn(_) { panic as "a registered name is no folder to check" },
        place,
        name,
        sharing,
        creations.default_roles,
        within: 2000,
      )
    }

    // The pool reaches the creation and the executor does not, the name as typed
    // (trimmed), as the session-only session a registered workspace requires.
    let _ =
      attempt(creations.Pooled("builders", " app "), "", creations.Private)
    let assert Ok(#(creation, scope)) = process.receive(asked, 0)
    assert creation.workspace == "app"
    assert creation.pool == "builders"
    assert creation.executor == ""
    assert creation.name == "app"
    assert scope == domain.SessionOnly

    // A shareable one is the same scope, and an executor's creation names no
    // pool.
    let _ =
      attempt(creations.Pooled("builders", "app"), "named", creations.Shareable)
    let assert Ok(#(creation, scope)) = process.receive(asked, 0)
    assert creation.name == "named"
    assert scope == domain.SessionOnly
    let _ = attempt(creations.Registered("box", "app"), "", creations.Private)
    let assert Ok(#(creation, _)) = process.receive(asked, 0)
    assert creation.executor == "box"
    assert creation.pool == ""

    // A name that could be a path, or is empty, is refused before `create`, as
    // an executor's is.
    assert attempt(
        creations.Pooled("builders", "/work/app"),
        "",
        creations.Private,
      )
      == creations.Declined(creations.InvalidWorkspaceName)
    assert attempt(creations.Pooled("builders", "a/b"), "", creations.Private)
      == creations.Declined(creations.InvalidWorkspaceName)
    assert attempt(creations.Pooled("builders", "  "), "", creations.Private)
      == creations.Declined(creations.InvalidWorkspaceName)
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// The daemon's own `pool_unknown` is the page's fixed words, as an unknown
// executor's is.
pub fn an_unconfigured_pool_is_refused_in_fixed_words_test() {
  fixture(fn(ready, _, credential) {
    let _existing = create_session(ready, "unknown-pool-known", 1111)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let refused = fn(_, _, _) { Error("pool_unknown") }
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        refused,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Pooled("gone", "app"),
        "",
        creations.Private,
        creations.default_roles,
        within: 2000,
      )
      == creations.Declined(creations.UnknownPool)
  })
}

// The daemon's own `executor_unknown` is the page's fixed words, and the other
// codes are as they were.
pub fn an_unconfigured_executor_is_refused_in_fixed_words_test() {
  fixture(fn(ready, _, credential) {
    let _existing = create_session(ready, "unknown-executor-known", 1109)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let refused = fn(_, _, _) { Error("executor_unknown") }
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        refused,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Registered("gone", "app"),
        "",
        creations.Private,
        creations.default_roles,
        within: 2000,
      )
      == creations.Declined(creations.UnknownExecutor)
  })
}

// The owner's page creates, and a creation the daemon refused before it asked
// costs no allowance: an invalid name and an unknown workspace come first, and
// then ten creations are granted and the eleventh in the hour is refused with
// the counting `create` never asked a second time for it.
pub fn the_eleventh_creation_in_an_hour_is_refused_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "limit-known", 1107)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    let attempt = fn(workspace, name) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(workspace),
        name,
        creations.Shareable,
        creations.default_roles,
        within: 2000,
      )
    }
    assert attempt(ready.state_root, "a\nb")
      == creations.Declined(creations.InvalidName)
    assert attempt("/nowhere", "ok") == creations.Declined(creations.NotKnown)
    assert process.receive(asked, 0) == Error(Nil)

    let granted =
      list.index_map(list.repeat(Nil, ui_sessions.creation_limit), fn(_, index) {
        let number = index + 1
        let assert creations.Ticketed(path) =
          attempt(ready.state_root, "session " <> int.to_string(number))
          as "the creation is granted"
        assert string.starts_with(path, "/ui/sessions/")
        let assert Ok(creation) = process.receive(asked, 0)
        assert creation.name == "session " <> int.to_string(number)
        assert creation.workspace == ready.state_root
        assert string.starts_with(creation.request_key, "web-")
      })
      |> list.length
    assert granted == ui_sessions.creation_limit
    assert attempt(ready.state_root, "one too many")
      == creations.Declined(creations.TooMany)
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// Two creations never share a key, so a press repeated by a program cannot be
// mistaken for a retry of the first and silently return it.
pub fn each_creation_draws_its_own_request_key_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "keys-known", 1108)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    list.each([1, 2], fn(_) {
      let _ =
        ui_socket.create_for(
          standing,
          tickets,
          page_open,
          create,
          no_release,
          new_folder.check(_, ready.state_root),
          creations.Drawn(ready.state_root),
          "k",
          creations.Private,
          creations.default_roles,
          within: 2000,
        )
      Nil
    })
    let assert Ok(first) = process.receive(asked, 0)
    let assert Ok(second) = process.receive(asked, 0)
    assert first.request_key != second.request_key
  })
}

// A session that was made and did not open is reported as that, which says it
// exists, and not as a refusal that says nothing was made.
pub fn a_session_that_does_not_open_is_reported_as_created_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "unopened-known", 1109)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()

    // The creation answers with a session identity the registry cannot open.
    let create = fn(principal, creation, scope) {
      let _ = principal
      let _ = scope
      process.send(asked, creation)
      let assert Ok(view) = manager.get(ready.registry, existing)
      Ok(
        manager.View(
          ..view,
          registration: catalogue.Registration(
            ..view.registration,
            id: "01900000-0000-7000-8000-000000000000",
          ),
        ),
      )
    }
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        creations.default_roles,
        within: 300,
      )
      == creations.Unstarted(None, creations.InList)
    let assert Ok(_) = process.receive(asked, 0)
    Nil
  })
}

// The wait runs in a task of its own: the call that starts it returns before
// the creation has answered, and the answer then arrives from the task, a
// process other than the caller, as the message the page's component is
// waiting for.
pub fn the_creation_runs_off_the_callers_process_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "task-known", 1110)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let slow = fn(principal, creation, scope) {
      process.sleep(300)
      counting_create(ready, existing, process.new_subject())(
        principal,
        creation,
        scope,
      )
    }
    let answers = process.new_subject()
    ui_socket.create_task(
      standing,
      tickets,
      page_open,
      slow,
      no_release,
      new_folder.check(_, ready.state_root),
      creations.Drawn(ready.state_root),
      "slow",
      creations.Private,
      creations.default_roles,
      "",
      fn(_, _) { Ok(Nil) },
      fn(answer) { process.send(answers, #(answer, process.self())) },
    )
    assert process.receive(answers, 0) == Error(Nil)
    let assert Ok(#(creations.Ticketed(path), task)) =
      process.receive(answers, 10_000)
      as "the task answers once the session is resident"
    assert string.starts_with(path, "/ui/sessions/")
    assert task != process.self()
  })
}

// --- a session in a folder that holds none (protocol-change/074) -------------

// The startup reason a session named `broken-...` is refused with: the owner's
// configuration message, with markup in it so a test can see it drawn as text.
const broken_reason = "profile <b>fast</b> is not defined in /etc/loom/loom.toml"

// A creation through the registry's own turn, as the control command makes it,
// under a seed that gives each call its own identity.
fn registry_create(
  ready: root.Ready(String),
  seed: Int,
) -> fn(access.Principal, manager.Creation, domain.Scope) ->
  Result(manager.View, String) {
  fn(_, creation, scope) {
    manager.create_scoped(
      ready.registry,
      creation,
      directory: ready.sessions_directory,
      generator: ids.generator(clock.fixed(0), seed),
      scope:,
      configuration: "",
    )
    |> result.replace_error("unavailable")
  }
}

// The release a page's creation task holds: the registry's own delete, made
// with the owner's credential and this daemon's epoch.
fn registry_release(
  ready: root.Ready(String),
  credential: String,
) -> fn(String) -> Result(Nil, manager.AdminError) {
  fn(session) {
    manager.delete_session(
      ready.registry,
      digest_of(credential),
      ready.epoch,
      session,
      ready.sessions_directory,
    )
    |> result.replace(Nil)
  }
}

// A release the registry would refuse, for a test that does not look at it.
fn no_release(_session: String) -> Result(Nil, manager.AdminError) {
  Error(manager.AdminUnavailable)
}

// A directory the test treats as the owner's home: canonical, empty, and made
// afresh for each test, with a folder `proj` inside it.
fn owners_home(name: String) -> String {
  let assert Ok(home) = bootstrap.canonical_directory(extensions.scratch(name))
    as "the scratch directory resolves"
  let assert Ok(Nil) = simplifile.create_directory_all(home <> "/proj")
    as "the project folder is made"
  home
}

// The whole path through the router: the owner types a path under their home
// into the form for another folder, the daemon makes it canonical, creates the
// session there with the typed name, mints a ticket, and remembers the folder.
pub fn a_typed_folder_creates_a_session_and_is_remembered_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let home = owners_home("typed-creates")
    let before = session_count(ready, credential)
    let owner = enter(port, operator_home(port, credential))
    let asked =
      home_socket(port, owner, [
        #("x-create-workspace", "~/proj/../proj"),
        #("x-create-typed", "yes"),
        #("x-create-home", home),
        #("x-create-name", "typed one"),
      ])
    assert asked.status == 290
    assert string.starts_with(asked.body, "/ui/sessions/")
    assert session_count(ready, credential) == before + 1

    // The session is in the canonical folder, not in the text that was typed.
    let assert Ok(view) = manager.get(ready.registry, session_of(asked.body))
    assert view.registration.workspace == home <> "/proj"
    assert view.registration.name == "typed one"

    // The folder is remembered, once, as the newest.
    let assert Ok([newest, ..]) = manager.recent_folders(ready.registry)
    assert newest.workspace == home <> "/proj"
  })
}

// A path the daemon will not use creates nothing and is answered in a reason's
// fixed words: outside the home directory, the home directory itself, a hidden
// folder, one that is not there, a file, a link that leaves home and a path
// that is not absolute.
pub fn a_typed_path_that_is_not_a_usable_folder_creates_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let home = owners_home("typed-refused")
    let assert Ok(Nil) = simplifile.create_directory_all(home <> "/.hidden")
      as "a hidden folder"
    let assert Ok(Nil) = simplifile.write(home <> "/file.txt", "x") as "a file"
    let assert Ok(outside) =
      bootstrap.canonical_directory(extensions.scratch("typed-outside"))
      as "a folder outside home"
    let assert Ok(Nil) = simplifile.create_symlink(outside, home <> "/escape")
      as "a link that leaves home"
    let before = session_count(ready, credential)
    let owner = enter(port, operator_home(port, credential))
    let ask = fn(path) {
      home_socket(port, owner, [
        #("x-create-workspace", path),
        #("x-create-typed", "yes"),
        #("x-create-home", home),
      ])
    }
    list.each([outside, "/", "/etc", "~/escape", "~/escape/.."], fn(path) {
      let refused = ask(path)
      assert refused.status == 291
      assert refused.body == "OutsideHome"
    })
    list.each([home, "~"], fn(path) {
      let refused = ask(path)
      assert refused.status == 291
      assert refused.body == "HomeItself"
    })
    let hidden = ask("~/.hidden")
    assert hidden.status == 291
    assert hidden.body == "HiddenFolder"
    list.each(["~/missing", "~/file.txt", "proj", "", "~other/proj"], fn(path) {
      let refused = ask(path)
      assert refused.status == 291
      assert refused.body == "NotAFolder"
    })
    assert session_count(ready, credential) == before
    assert manager.recent_folders(ready.registry) == Ok([])
  })
}

// A forged typed creation from a member's page or an observer-ceiling page is
// refused for who they are, before the path is looked at, and creates nothing.
pub fn a_forged_typed_creation_from_another_page_creates_nothing_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "typed-forged", 1121)
    let home = owners_home("typed-forged-home")
    let before = session_count(ready, credential)
    let operator = [#("page", json.String("operator"))]
    let grant = member(ready, "ui-typist", session, access.Operator)
    let members_home = enter(port, home_link(port, grant, operator))
    let observers_home = enter(port, home_link(port, credential, []))
    list.each([members_home, observers_home], fn(page) {
      let forced =
        home_socket(port, page, [
          #("x-create-force", "yes"),
          #("x-create-workspace", home <> "/proj"),
          #("x-create-typed", "yes"),
          #("x-create-home", home),
        ])
      assert forced.status == 291
      assert forced.body == "NotOwner"
    })
    assert session_count(ready, credential) == before
    assert manager.recent_folders(ready.registry) == Ok([])
  })
}

// A folder that was remembered is creatable after its sessions are gone, is
// judged again at the press, and is refused with a plain reason once the
// directory has been removed. A path the daemon does not remember is not
// creatable as a place the page drew, whatever the frame said.
pub fn a_remembered_folder_is_judged_again_at_the_press_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "remembered-known", 1122)
    let home = owners_home("remembered")
    let folder = home <> "/proj"
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    let attempt = fn(path) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check_in(_, home, ready.state_root),
        creations.Drawn(path),
        "again",
        creations.Private,
        creations.default_roles,
        within: 2000,
      )
    }

    // Not remembered, not held: not in the owner's list.
    assert attempt(folder) == creations.Declined(creations.NotKnown)
    assert process.receive(asked, 0) == Error(Nil)

    // Remembered: creatable, in the folder the daemon knows.
    manager.remember_folder(ready.registry, folder)
    let assert creations.Ticketed(_) = attempt(folder)
    let assert Ok(creation) = process.receive(asked, 0)
    assert creation.workspace == folder

    // The directory is removed: the entry is still listed but the press is
    // refused in plain words, and nothing is asked of the registry.
    let assert Ok(Nil) = simplifile.delete(folder) as "the folder is removed"
    assert attempt(folder) == creations.Declined(creations.NotAFolder)
    assert process.receive(asked, 0) == Error(Nil)

    // A remembered folder outside the home directory (a terminal made it) is
    // refused too.
    manager.remember_folder(ready.registry, "/etc")
    assert attempt("/etc") == creations.Declined(creations.OutsideHome)
  })
}

// The page's list is the owner's remembered folders that a session may start in:
// newest first, only those inside the home directory, and only for the owner.
// Forgetting names the identity the list gave and answers the list that remains.
pub fn the_owners_recent_folders_are_listed_and_forgotten_test() {
  fixture(fn(ready, _, credential) {
    let home = owners_home("recents")
    let assert Ok(Nil) = simplifile.create_directory_all(home <> "/second")
      as "a second folder"
    manager.remember_folder(ready.registry, home <> "/proj")
    manager.remember_folder(ready.registry, "/etc")
    manager.remember_folder(ready.registry, home <> "/second")
    manager.remember_folder(ready.registry, home <> "/.hidden")
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let listed = ui_socket.recent_for(standing, page_open, home)
    assert list.map(listed, fn(entry) { entry.path })
      == [home <> "/second", home <> "/proj"]

    // A folder remembered again moves to the front under a new identity, so the
    // old one forgets nothing.
    let assert [second, proj] = listed
    manager.remember_folder(ready.registry, home <> "/proj")
    assert ui_socket.forget_for(standing, page_open, home, proj.id)
      |> list.map(fn(entry) { entry.path })
      == [home <> "/proj", home <> "/second"]
    let assert [fresh, _] = ui_socket.recent_for(standing, page_open, home)
    assert fresh.id != proj.id

    // Forgetting a listed identity removes just that folder, and forgetting it
    // again changes nothing.
    assert ui_socket.forget_for(standing, page_open, home, second.id)
      |> list.map(fn(entry) { entry.path })
      == [home <> "/proj"]
    assert ui_socket.forget_for(standing, page_open, home, second.id)
      |> list.map(fn(entry) { entry.path })
      == [home <> "/proj"]

    // A page that has ended, one minted to read and a member's page are told of
    // no folder and forget nothing.
    let #(readonly, _) = creator_standing(ready, credential, access.Observer)
    assert ui_socket.recent_for(readonly, page_open, home) == []
    assert ui_socket.forget_for(readonly, page_open, home, fresh.id) == []
    assert ui_socket.recent_for(standing, fn() { Error(Nil) }, home) == []
    let existing = create_session(ready, "recents-known", 1123)
    let grant = member(ready, "ui-recents", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    let members = ui_socket.Standing(..members, principal: "ui-recents")
    assert ui_socket.recent_for(members, page_open, home) == []
    assert ui_socket.forget_for(members, page_open, home, fresh.id) == []
    assert list.map(ui_socket.recent_for(standing, page_open, home), fn(entry) {
        entry.path
      })
      == [home <> "/proj"]
  })
}

// The folder picker's listing is answered for the owner's operating page alone
// (protocol-change/132). A page that has ended, one minted to read and a member's
// page get the refusal a missing folder gets, so the answer does not say which
// it was, and none of them reaches the filesystem.
pub fn the_folder_listing_is_answered_for_the_owners_operating_page_only_test() {
  fixture(fn(ready, _, credential) {
    let home = owners_home("browse")
    let assert Ok(Nil) = simplifile.create_directory_all(home <> "/code/app")
      as "a folder to list"
    let #(standing, _) = creator_standing(ready, credential, access.Operator)

    let assert Ok(listing) =
      ui_socket.browse_for(standing, page_open, fn() { Ok(home) }, [])
    assert list.contains(
      listing.children,
      folder_browse.Child("code", folder_browse.Plain),
    )
    let assert Ok(inner) =
      ui_socket.browse_for(standing, page_open, fn() { Ok(home) }, ["code"])
    assert inner.trail == ["code"]

    let refused = Error(folder_browse.NotAFolder)
    let #(readonly, _) = creator_standing(ready, credential, access.Observer)
    assert ui_socket.browse_for(readonly, page_open, fn() { Ok(home) }, [])
      == refused
    assert ui_socket.browse_for(
        standing,
        fn() { Error(Nil) },
        fn() { Ok(home) },
        [],
      )
      == refused
    let existing = create_session(ready, "browse-known", 1124)
    let grant = member(ready, "ui-browse", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    let members = ui_socket.Standing(..members, principal: "ui-browse")
    assert ui_socket.browse_for(members, page_open, fn() { Ok(home) }, [])
      == refused

    // The home is a path resolution, so a page that fails the owner check never
    // reads it.
    let read = process.new_subject()
    let watching = fn() {
      process.send(read, Nil)
      Ok(home)
    }
    assert ui_socket.browse_for(readonly, page_open, watching, []) == refused
    assert ui_socket.browse_for(members, page_open, watching, []) == refused
    assert process.receive(read, 0) == Error(Nil)
    let assert Ok(_) = ui_socket.browse_for(standing, page_open, watching, [])
    assert process.receive(read, 0) == Ok(Nil)

    // The owner's page is still refused a trail that leaves the home.
    assert ui_socket.browse_for(standing, page_open, fn() { Ok(home) }, [".."])
      == refused
  })
}

// The folder index is answered for the owner's operating page alone
// (protocol-change/132, the addendum on searching), by the same owner check as the
// listing, and the home is read only after it.
pub fn the_folder_index_is_answered_for_the_owners_operating_page_only_test() {
  fixture(fn(ready, _, credential) {
    let home = owners_home("index")
    let assert Ok(Nil) = simplifile.create_directory_all(home <> "/code/loomy")
      as "a folder to index"
    let #(standing, _) = creator_standing(ready, credential, access.Operator)

    let assert Ok(index) =
      ui_socket.index_for(standing, page_open, fn() { Ok(home) }, [])
    assert list.contains(list.map(index.entries, fn(entry) { entry.trail }), [
      "code",
      "loomy",
    ])

    let refused = Error(folder_browse.NotAFolder)
    let #(readonly, _) = creator_standing(ready, credential, access.Observer)
    assert ui_socket.index_for(readonly, page_open, fn() { Ok(home) }, [])
      == refused
    assert ui_socket.index_for(
        standing,
        fn() { Error(Nil) },
        fn() { Ok(home) },
        [],
      )
      == refused
    let existing = create_session(ready, "index-known", 1125)
    let grant = member(ready, "ui-index", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    let members = ui_socket.Standing(..members, principal: "ui-index")
    assert ui_socket.index_for(members, page_open, fn() { Ok(home) }, [])
      == refused

    // The home is never read for a page that fails the check.
    let read = process.new_subject()
    let watching = fn() {
      process.send(read, Nil)
      Ok(home)
    }
    assert ui_socket.index_for(readonly, page_open, watching, []) == refused
    assert ui_socket.index_for(members, page_open, watching, []) == refused
    assert process.receive(read, 0) == Error(Nil)
  })
}

// The other orchestrators are read for the owner's operating page alone. A page
// that has ended, one minted to read and a member's page are told of nothing, and
// the daemon's read, which dials the other orchestrators, is never made for them.
pub fn the_other_orchestrators_are_read_for_the_owners_operating_page_only_test() {
  fixture(fn(ready, _, credential) {
    let asked = process.new_subject()
    let read = fn(orchestrator, after) {
      process.send(asked, #(orchestrator, after))
      page_elsewhere.Heard([])
    }
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    assert ui_socket.elsewhere_for(standing, page_open, read, None, None)
      == page_elsewhere.Heard([])
    assert process.receive(asked, 0) == Ok(#(None, None))

    // A key and a cursor go through as the page named them.
    let _ =
      ui_socket.elsewhere_for(
        standing,
        page_open,
        read,
        Some("desk"),
        Some("x"),
      )
    assert process.receive(asked, 0) == Ok(#(Some("desk"), Some("x")))

    let #(readonly, _) = creator_standing(ready, credential, access.Observer)
    assert ui_socket.elsewhere_for(readonly, page_open, read, None, None)
      == page_elsewhere.Unread
    assert ui_socket.elsewhere_for(
        standing,
        fn() { Error(Nil) },
        read,
        None,
        None,
      )
      == page_elsewhere.Unread
    let existing = create_session(ready, "elsewhere-known", 1124)
    let grant = member(ready, "ui-elsewhere", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    let members = ui_socket.Standing(..members, principal: "ui-elsewhere")
    assert ui_socket.elsewhere_for(members, page_open, read, None, None)
      == page_elsewhere.Unread
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// The admin page's machines are read for the owner's operating page alone, as
// the other orchestrators are: a page that has ended, one minted to read and a
// member's page are told of nothing, and the daemon's read, which dials the
// configured nodes, is never made for them. A key goes through as the page named
// it, for the daemon to resolve against its configuration.
pub fn the_deployment_is_read_for_the_owners_operating_page_only_test() {
  fixture(fn(ready, _, credential) {
    let asked = process.new_subject()
    let read = fn(node) {
      process.send(asked, node)
      machines.Unread
    }
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    assert ui_socket.admin_deployment_for(standing, page_open, read, None)
      == machines.Unread
    assert process.receive(asked, 0) == Ok(None)
    let _ =
      ui_socket.admin_deployment_for(standing, page_open, read, Some("box"))
    assert process.receive(asked, 0) == Ok(Some("box"))

    let #(readonly, _) = creator_standing(ready, credential, access.Observer)
    let _ = ui_socket.admin_deployment_for(readonly, page_open, read, None)
    let _ =
      ui_socket.admin_deployment_for(standing, fn() { Error(Nil) }, read, None)
    let existing = create_session(ready, "deployment-known", 1125)
    let grant = member(ready, "ui-deployment", existing, access.Operator)
    let #(members, _) = creator_standing(ready, grant, access.Operator)
    let members = ui_socket.Standing(..members, principal: "ui-deployment")
    let _ = ui_socket.admin_deployment_for(members, page_open, read, None)
    assert process.receive(asked, 0) == Error(Nil)

    // The other orchestrators follow the same rule.
    let peers = fn() {
      process.send(asked, Some("peers"))
      page_elsewhere.Heard([])
    }
    assert ui_socket.admin_elsewhere_for(standing, page_open, peers)
      == page_elsewhere.Heard([])
    assert process.receive(asked, 0) == Ok(Some("peers"))
    assert ui_socket.admin_elsewhere_for(readonly, page_open, peers)
      == page_elsewhere.Unread
    assert ui_socket.admin_elsewhere_for(members, page_open, peers)
      == page_elsewhere.Unread
    assert process.receive(asked, 0) == Error(Nil)
  })
}

// Two reads in flight at once do not collide: a deployment read that is still
// waiting on a slow node does not hold up the people read or a second deployment
// read, each answers its own subject, and the slow one answers when it is done.
pub fn a_slow_deployment_read_does_not_hold_up_the_people_read_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let deployment = process.new_subject()
    ui_socket.admin_deployment_task(
      standing,
      page_open,
      fn(_) {
        process.sleep(600)
        machines.Unread
      },
      None,
      fn(reading) { process.send(deployment, reading) },
    )

    // The people read answers while the deployment read is still out.
    let people = process.new_subject()
    ui_socket.read_task(fn(found) { process.send(people, found) }, fn() {
      "people"
    })
    assert process.receive(people, 300) == Ok("people")
    assert process.receive(deployment, 0) == Error(Nil)

    // A second deployment read is its own run and is not queued behind the first.
    let second = process.new_subject()
    ui_socket.admin_deployment_task(
      standing,
      page_open,
      fn(_) { machines.Unread },
      Some("box"),
      fn(reading) { process.send(second, reading) },
    )
    assert process.receive(second, 300) == Ok(machines.Unread)
    assert process.receive(deployment, 0) == Error(Nil)
    assert process.receive(deployment, 3000) == Ok(machines.Unread)
  })
}

// --- the browser login (protocol-change/065, PR 8) -----------------------------

@external(erlang, "client_test_ffi", "reductions_of")
fn reductions_of(pid: process.Pid) -> Int

@external(erlang, "client_test_ffi", "log_capture_start")
fn log_capture_start() -> Nil

@external(erlang, "client_test_ffi", "log_capture_stop")
fn log_capture_stop() -> List(String)

// What a remembered exchange handed one browser: the page it opened, the
// login's token (the cookie's value), its key, the nonce the page kept, and the
// cookie's lifetime in seconds.
type Signed {
  Signed(
    page: Entered,
    token: String,
    key: String,
    nonce: String,
    max_age: Int,
    cookies: List(String),
  )
}

// Every `Set-Cookie` of a response, in the order the daemon wrote them.
fn set_cookies(answer: Answer) -> List(String) {
  list.filter_map(answer.headers, fn(header) {
    case header.0 {
      "set-cookie" -> Ok(header.1)
      _ -> Error(Nil)
    }
  })
}

// An exchange that set a login, read the way the browser's enter script reads
// it: the cookie from the headers, the key and nonce from the body.
fn signed_in(answer: Answer) -> Signed {
  let page = entered(answer)
  let cookies = set_cookies(answer)
  let assert [cookie] =
    list.filter(cookies, fn(set) { string.starts_with(set, "loom_login=") })
    as "the exchange set one login cookie"
  let assert Ok(#(pair, attributes)) = string.split_once(cookie, "; ")
    as "attributes follow the token"
  let assert Ok(#(_, max_age)) = string.split_once(attributes, "Max-Age=")
    as "the login cookie has a lifetime"
  let assert Ok(seconds) = int.parse(max_age) as "the lifetime is a number"
  Signed(
    page:,
    token: string.drop_start(pair, string.length("loom_login=")),
    key: attribute(answer.body, "data-login-key"),
    nonce: attribute(answer.body, "data-login-nonce"),
    max_age: seconds,
    cookies:,
  )
}

// `loom ui`: a home ticket the daemon mints with the login unless declined,
// exchanged by a browser.
fn sign_in(port: Int, credential: String) -> Signed {
  signed_in(exchange(port, operator_home(port, credential)))
}

// A home ticket the launcher asked not to remember (`loom ui --no-remember`).
fn forgotten_home(port: Int, credential: String) -> String {
  home_link(port, credential, [
    #("page", json.String("operator")),
    #("remember", json.Bool(False)),
  ])
}

// The resume, as the resume page's own form posts it: this origin's
// `Sec-Fetch-Site`, the form's type and length, the cookie header the browser
// sends, and the nonce in the body.
fn resume(
  port: Int,
  key: String,
  cookie: String,
  nonce: String,
  more: List(#(String, String)),
) -> Answer {
  let body = "nonce=" <> nonce
  let defaults = [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("content-type", "application/x-www-form-urlencoded"),
    #("content-length", int.to_string(string.byte_size(body))),
    #("cookie", cookie),
  ]
  send_request(
    port,
    "POST",
    "/ui/l/" <> key <> "/home",
    list.append(defaults, more),
    body,
  )
}

fn resume_as(port: Int, signed: Signed) -> Answer {
  resume(port, signed.key, "loom_login=" <> signed.token, signed.nonce, [])
}

// The root key the daemon signs logins under, read from the state directory the
// way a restart reads it.
fn root_key(ready: root.Ready(String)) -> login.RootKey {
  let assert Ok(login.Present(key)) = login.probe_root(ready.state_root)
    as "the daemon wrote its login key"
  key
}

fn id_of(token: String) -> String {
  let assert Ok(parsed) = login.parse(token) as "the token parses"
  login.id(parsed)
}

fn parsed(token: String) -> login.Parsed {
  let assert Ok(found) = login.parse(token) as "the token parses"
  found
}

// The six caveats a login is minted with, for a token a test signs itself.
fn six(
  principal: String,
  key: String,
  nonce: String,
  expires_at_ms: Int,
) -> List(login.Caveat) {
  [
    login.Caveat("p", principal),
    login.Caveat("c", "operator"),
    login.Caveat("r", "workspace"),
    login.Caveat("e", int.to_string(expires_at_ms)),
    login.Caveat("k", key),
    login.Caveat("n", login.nonce_digest(nonce)),
  ]
}

// A refusal of a login is the same `401` document whatever the reason, with no
// cookie and nothing the request carried.
fn refused_login(answer: Answer, signed: Signed) -> Nil {
  assert answer.status == 401
  assert string.contains(answer.body, "loom ui")
  assert set_cookies(answer) == []
  assert !string.contains(answer.body, signed.token)
  assert !string.contains(answer.body, signed.key)
  assert !string.contains(answer.body, signed.nonce)
  Nil
}

// One control command as `credential` sends it, with the daemon's epoch in
// the body when the command is fenced.
fn control(
  port: Int,
  credential: String,
  command: String,
  fields: List(#(String, json.JsonValue)),
) -> json.JsonValue {
  let #(socket, _) = daemon_server_test.connect(port, credential, "/v2/control")
  let hello = daemon_server_test.frame(socket, within_ms: 1000)
  let assert Ok(hello_body) = field(hello, "body") as "the hello has a body"
  let assert Ok(json.String(epoch)) = field(hello_body, "epoch")
    as "the hello names the epoch"
  let reply =
    daemon_server_test.send(
      socket,
      1,
      command,
      json.Object([#("epoch", json.String(epoch)), ..fields]),
      within_ms: 1000,
    )
  let _ = ffi_ws.tcp_close(socket)
  reply
}

// The fingerprints the credential's principal lists as its sign-ins.
fn listed_signins(port: Int, credential: String) -> List(json.JsonValue) {
  let reply = control(port, credential, "credentials.signins", [])
  assert field(reply, "event") == Ok(json.String("credentials.signins"))
  let assert Ok(body) = field(reply, "body") as "a body"
  let assert Ok(json.Array(rows)) = field(body, "signins") as "the rows"
  rows
}

fn fingerprints(rows: List(json.JsonValue)) -> List(String) {
  list.map(rows, fn(row) {
    let assert Ok(json.String(fingerprint)) = field(row, "fingerprint")
      as "a fingerprint"
    fingerprint
  })
}

fn sha256_text(text: String) -> String {
  text
  |> bit_array.from_string
  |> bootstrap.sha256
  |> bit_array.base16_encode
  |> string.lowercase
}

// An exchange of `loom ui` sets a login whose cookie has exactly the attributes
// 065 gives it, carries the key and nonce in the body, and leaves one row; the
// page's own cookie keeps no `Max-Age`, since only the login lasts a month.
pub fn a_remembered_exchange_sets_the_login_beside_the_page_test() {
  fixture(fn(ready, port, credential) {
    let answer = exchange(port, operator_home(port, credential))
    let signed = signed_in(answer)

    // Two cookies, the page's first. The page's has no lifetime and the login's
    // is thirty days, the same instant the token's expiry names.
    let assert [page_cookie, login_cookie] = signed.cookies
    assert string.starts_with(page_cookie, "loom_ui=")
    assert !string.contains(page_cookie, "Max-Age")
    assert string.ends_with(
      login_cookie,
      "; HttpOnly; SameSite=Strict; Path=/ui/l/"
        <> signed.key
        <> "; Max-Age="
        <> int.to_string(signed.max_age),
    )
    assert signed.max_age <= 2_592_000
    assert signed.max_age >= 2_591_990

    // The token is what the grammar says, signed by this daemon's key and for
    // this principal, and the body delivers the nonce once.
    assert string.byte_size(signed.token) <= login.max_token_bytes
    let now = bootstrap.system_time_ms()
    let assert Ok(opened) =
      login.open(
        root_key(ready),
        signed.token,
        now_ms: now,
        key: signed.key,
        nonce: signed.nonce,
      )
      as "the daemon's own key opens the token"
    assert opened.allowance.principal == ready.owner.id
    assert opened.allowance.ceiling == login.Operator
    assert string.byte_size(signed.nonce) == 64
    assert string.byte_size(signed.key) == 32
    assert signed.max_age * 1000 <= opened.allowance.expires_at_ms - now + 1000

    // The principal has one sign-in now, and it is this one: the row is keyed
    // by the digest of the identifier.
    let rows = listed_signins(port, credential)
    assert fingerprints(rows)
      == [string.slice(login.row_digest(opened.id), 0, 16)]
  })
}

// `loom ui --no-remember` opens the page and sets nothing: one cookie, no key
// or nonce in the body, no row.
pub fn no_remember_sets_no_login_test() {
  fixture(fn(_, port, credential) {
    let answer = exchange(port, forgotten_home(port, credential))
    let page = entered(answer)
    assert list.length(set_cookies(answer)) == 1
    assert !string.contains(answer.body, "data-login")
    assert string.starts_with(page.page, "/ui/p/")
    assert listed_signins(port, credential) == []
  })
}

// A link for one session is not a home, and neither is a ticket a page mints:
// no exchange but a home's, from `loom ui`, a claim or a device link, sets a
// login. The launcher cannot ask a session link to remember either.
pub fn session_links_and_switch_tickets_set_no_login_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "no-login", 970)
    let answer = exchange(port, operate(port, credential, session))
    assert list.length(set_cookies(answer)) == 1
    assert !string.contains(answer.body, "data-login")

    // A home page's row press asks for a ticket, and exchanging it sets no
    // login either.
    let home = enter(port, operator_home(port, credential))
    let pressed = press_row(port, home, session)
    assert pressed.status == 290
    let switched = exchange(port, pressed.body)
    assert switched.status == 200
    assert list.length(set_cookies(switched)) == 1
    assert !string.contains(switched.body, "data-login")

    // The way home from a session page is a ticket too, and a forgotten one.
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)
    let reply =
      daemon_server_test.send(
        socket,
        1,
        "ui.link",
        json.Object([
          #("session_id", json.String(session)),
          #("remember", json.Bool(True)),
        ]),
        within_ms: 1000,
      )
    let _ = ffi_ws.tcp_close(socket)
    assert field(reply, "event") == Ok(json.String("error"))
  })
}

// The bookmark: a new browser with no page and no tab, only the cookie and the
// nonce its storage kept, is served the resume page, posts its nonce and lands
// on a home page. No `loom`, no ticket.
pub fn the_bookmark_resumes_a_home_without_loom_test() {
  fixture(fn(_, port, credential) {
    let signed = sign_in(port, credential)
    let bookmark = "/ui/l/" <> signed.key <> "/home"

    // The resume page is a fixed document with one form, served under the one
    // policy that lets a form submit to this origin; every other document keeps
    // `form-action 'none'`.
    let resume_page =
      get(port, bookmark, [host(port), #("sec-fetch-site", "none")])
    assert resume_page.status == 200
    assert string.contains(resume_page.body, "name=\"nonce\"")
    assert string.contains(resume_page.body, "method=\"post\"")
    assert !string.contains(resume_page.body, signed.token)
    assert !string.contains(resume_page.body, signed.key)
    let assert Ok(policy) =
      list.key_find(resume_page.headers, "content-security-policy")
    assert string.contains(policy, "form-action 'self'")
    assert referrer_policy(resume_page) == Ok("no-referrer")
    let other = open_page(port, signed.page)
    let assert Ok(other_policy) =
      list.key_find(other.headers, "content-security-policy")
    assert string.contains(other_policy, "form-action 'none'")

    // The resume page's script and the enter script both spell the storage
    // item the nonce lives under.
    let script = get(port, "/ui/assets/web_view_resume.js", [host(port)])
    assert script.status == 200
    assert string.contains(script.body, page.login_nonce_item)
    let enter_script = get(port, "/ui/assets/web_view_enter.js", [host(port)])
    assert string.contains(enter_script.body, page.login_nonce_item)

    // Posting the nonce with the cookie mints a home page. The login's expiry
    // is fixed when it is made: a resume reads it and never moves it.
    let expiry = fn() {
      list.map(listed_signins(port, credential), fn(row) {
        field(row, "expires_at_ms")
      })
    }
    let before = expiry()
    assert before != [Error(Nil)]
    let resumed = resume_as(port, signed)
    assert resumed.status == 200
    let home = entered(resumed)
    assert string.ends_with(home.page, "/home")
    assert home.nonce != signed.page.nonce
    assert home.cookie != signed.page.cookie

    // It mints a page and not another login: the resume sets one cookie, and the
    // login ends when it always did.
    assert list.length(set_cookies(resumed)) == 1
    assert expiry() == before
    assert !string.contains(resumed.body, "data-login")
    let shown = open_page(port, home)
    assert shown.status == 200
    assert string.contains(shown.body, "Home — Loom")

    // The page is the login's: it is a resumed home, at the login's ceiling,
    // and the login it belongs to is the one that resumed it.
    let upgraded = home_socket(port, home, [])
    assert upgraded.status == 280
    assert list.key_find(upgraded.headers, "x-page-origin") == Ok("resumed")
    let assert Ok(fingerprint) = list.key_find(upgraded.headers, "x-page-login")
    assert fingerprints(listed_signins(port, credential)) == [fingerprint]
    let assert [_, "operator", ..] = string.split(upgraded.body, "\n")

    // The first page, which a `loom ui` exchange opened, is a fresh home.
    let first = home_socket(port, signed.page, [])
    assert list.key_find(first.headers, "x-page-origin") == Ok("fresh")
    assert list.key_find(first.headers, "x-page-login") == Ok(fingerprint)
  })
}

// The resume page and the resume are held to their sender and their size.
pub fn the_resume_is_a_same_origin_form_of_one_small_field_test() {
  fixture(fn(_, port, credential) {
    let signed = sign_in(port, credential)
    let path = "/ui/l/" <> signed.key <> "/home"
    let cookie = "loom_login=" <> signed.token

    // The page is a navigation, from outside any page or from this origin.
    let from_elsewhere = fn(site) {
      get(port, path, [host(port), #("sec-fetch-site", site)]).status
    }
    assert from_elsewhere("none") == 200
    assert from_elsewhere("same-origin") == 200
    assert from_elsewhere("same-site") == 403
    assert from_elsewhere("cross-site") == 403
    assert get(port, path, [host(port)]).status == 403
    assert get(port, "/ui/l/short/home", [
        host(port),
        #("sec-fetch-site", "none"),
      ]).status
      == 404
    assert get(port, path, [
        #("host", "evil.example"),
        #("sec-fetch-site", "none"),
      ]).status
      == 403

    // The post is this origin's own page and nothing else, `none` included.
    let sent_from = fn(site) {
      resume(port, signed.key, cookie, signed.nonce, [#("sec-fetch-site", site)]).status
    }
    assert sent_from("same-origin") == 200
    assert sent_from("same-site") == 403
    assert sent_from("cross-site") == 403
    assert sent_from("none") == 403
    assert send_request(
        port,
        "POST",
        path,
        [
          host(port),
          #("content-type", "application/x-www-form-urlencoded"),
          #("content-length", "70"),
          #("cookie", cookie),
        ],
        "nonce=" <> signed.nonce,
      ).status
      == 403

    // The form is one field of the declared size and type.
    let post = fn(headers, body) {
      send_request(
        port,
        "POST",
        path,
        list.append(
          [host(port), #("sec-fetch-site", "same-origin"), #("cookie", cookie)],
          headers,
        ),
        body,
      ).status
    }
    let form = [#("content-type", "application/x-www-form-urlencoded")]
    let sized = fn(body) {
      list.append(form, [
        #("content-length", int.to_string(string.byte_size(body))),
      ])
    }
    let good = "nonce=" <> signed.nonce
    assert post(sized(good), good) == 200
    assert post(
        [#("content-type", "text/plain"), #("content-length", "70")],
        good,
      )
      == 400
    assert post(form, good) == 400
    let big = string.repeat("a", 2000)
    assert post(sized(big), big) == 400
    let extra = good <> "&other=1"
    assert post(sized(extra), extra) == 400
    let short = "nonce=00"
    assert post(sized(short), short) == 400
    let upper = "nonce=" <> string.uppercase(signed.nonce)
    assert post(sized(upper), upper) == 400
    let other = "other=" <> signed.nonce
    assert post(sized(other), other) == 400
  })
}

// Everything that is not a login that opens is refused as one: a forged
// signature, a caveat removed, an unknown caveat, capitals, the wrong key in the
// path, the wrong nonce, an expired login, a row that was never made, a row of
// another principal and a row that was revoked. Each is the same `401` with no
// cookie and nothing echoed, and none of the first seven makes the registry do
// any work: the chain and the caveats are checked before the catalogue is asked.
pub fn every_token_that_does_not_open_is_refused_alike_test() {
  fixture(fn(ready, port, credential) {
    let signed = sign_in(port, credential)
    let id = id_of(signed.token)
    let root = root_key(ready)
    let owner = ready.owner.id
    let soon = bootstrap.system_time_ms() + 600_000
    let good = six(owner, signed.key, signed.nonce, soon)
    let attempt = fn(token) {
      resume(port, signed.key, "loom_login=" <> token, signed.nonce, [])
    }
    let registry = manager.pid(ready.registry)

    // Pure refusals: none of them reaches the registry.
    let before = reductions_of(registry)
    refused_login(
      attempt(string.replace(signed.token, owner, "owner-other")),
      signed,
    )
    refused_login(attempt(login.sign(root_key_other(), id, good)), signed)
    refused_login(attempt(login.sign(root, id, list.take(good, 5))), signed)
    refused_login(
      attempt(login.sign(root, id, list.append(good, [login.Caveat("x", "1")]))),
      signed,
    )
    refused_login(
      attempt(string.replace(signed.token, id, string.uppercase(id))),
      signed,
    )
    refused_login(attempt(signed.token <> "00"), signed)
    refused_login(attempt(""), signed)
    refused_login(attempt(string.repeat("a", 400)), signed)

    // The wrong key in the path and the wrong nonce in the body, and an expiry
    // in the past, are caveats the request fails.
    refused_login(
      resume(
        port,
        string.repeat("0", 32),
        "loom_login=" <> signed.token,
        signed.nonce,
        [],
      ),
      signed,
    )
    refused_login(
      resume(
        port,
        signed.key,
        "loom_login=" <> signed.token,
        string.repeat("0", 64),
        [],
      ),
      signed,
    )
    refused_login(
      attempt(login.sign(root, id, six(owner, signed.key, signed.nonce, 1000))),
      signed,
    )
    refused_login(resume(port, signed.key, "", signed.nonce, []), signed)
    assert reductions_of(registry) == before

    // A genuine chain is looked up. A row that was never made, a row of
    // another principal and a revoked row are each refused after that.
    let unknown =
      login.sign(root, login.fresh_id(token.production_entropy()), good)
    refused_login(attempt(unknown), signed)
    assert reductions_of(registry) > before
    refused_login(
      attempt(login.sign(
        root,
        id,
        six("someone-else", signed.key, signed.nonce, soon),
      )),
      signed,
    )
    let fingerprint = string.slice(login.row_digest(id), 0, 16)
    let revoked =
      control(port, credential, "credentials.revoke_login", [
        #("fingerprint", json.String(fingerprint)),
      ])
    assert field(revoked, "event")
      == Ok(json.String("credentials.revoke_login"))
    refused_login(resume_as(port, signed), signed)
  })
}

fn root_key_other() -> login.RootKey {
  login.draw_root(token.production_entropy())
}

// A cookie another page planted under a longer path is sent first, and must not
// deny the person their own: the first value that opens is the login. Four
// values are tried and no more, so a request stuffed with cookies costs four
// chain checks at most.
pub fn a_planted_login_cookie_does_not_deny_the_real_one_test() {
  fixture(fn(ready, port, credential) {
    let signed = sign_in(port, credential)
    let root = root_key(ready)
    let planted = fn(n) {
      // A genuine token for another login, under another key: it opens nothing
      // at this path, as the cookie of an attacker's own login would not.
      login.sign(
        root,
        login.fresh_id(token.production_entropy()),
        six(
          "someone-else",
          login.fresh_key(token.production_entropy()),
          "00",
          1,
        )
          |> list.take(n),
      )
    }
    let real = "loom_login=" <> signed.token
    let with = fn(values: List(String)) {
      resume(
        port,
        signed.key,
        string.join(
          list.map(values, fn(value) { "loom_login=" <> value }),
          "; ",
        ),
        signed.nonce,
        [],
      )
    }
    assert with([signed.token]).status == 200
    assert with(["garbage", signed.token]).status == 200
    assert with([planted(6), "garbage", signed.token]).status == 200
    assert with(["a", "b", "c", signed.token]).status == 200

    // A fifth value is not read.
    refused_login(with(["a", "b", "c", "d", signed.token]), signed)

    // The real cookie among others of another name is found as well.
    let mixed =
      resume(
        port,
        signed.key,
        "loom_ui=x; " <> real <> "; other=y",
        signed.nonce,
        [],
      )
    assert mixed.status == 200
  })
}

// A token narrowed by a caveat the daemon appends verifies, and is held to the
// narrower value: a ceiling, an earlier expiry, one session. A wider repeat is
// ignored, two sessions allow nothing, and a login narrowed to a session mints
// a page of that session and never a home.
pub fn a_narrowed_token_is_held_to_the_narrower_value_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "narrowed", 971)
    let signed = sign_in(port, credential)
    let wide = parsed(signed.token)
    let cookie = fn(token) { "loom_login=" <> token }
    let resume_with = fn(token) {
      resume(port, signed.key, cookie(token), signed.nonce, [])
    }

    // The ceiling: an observer's token mints an observer's home, and a wider
    // repeat appended afterwards does not widen it.
    let observer = login.append(wide, login.Caveat("c", "observer"))
    let narrowed = resume_with(observer)
    assert narrowed.status == 200
    let assert [_, who, ..] =
      string.split(home_socket(port, entered(narrowed), []).body, "\n")
    assert who == "observer"
    let widened = login.append(parsed(observer), login.Caveat("c", "operator"))
    let again = resume_with(widened)
    assert again.status == 200
    let assert [_, still, ..] =
      string.split(home_socket(port, entered(again), []).body, "\n")
    assert still == "observer"

    // The expiry: an earlier instant appended holds until it comes, and a later
    // one appended after it does not extend it.
    let instant = bootstrap.system_time_ms() + 5000
    let early = login.append(wide, login.Caveat("e", int.to_string(instant)))
    let extended =
      login.append(parsed(early), login.Caveat("e", "9999999999999"))
    assert resume_with(extended).status == 200
    process.sleep(int.max(0, instant - bootstrap.system_time_ms()) + 100)
    refused_login(resume_with(extended), signed)
    refused_login(resume_with(early), signed)

    // One session: a page of that session, opened at the login's ceiling and
    // with the reach of a link for one session, and no home.
    let one = login.append(wide, login.Caveat("s", session))
    let opened = resume_with(one)
    assert opened.status == 200
    let page = entered(opened)
    assert string.ends_with(page.page, "/sessions/" <> session)
    assert !string.contains(opened.body, "/home")
    assert list.length(set_cookies(opened)) == 1
    let socket = open_socket(port, page, page.nonce)
    assert list.key_find(socket.headers, "x-page-reach") == Ok("one_session")
    assert list.key_find(socket.headers, "x-page-origin") == Ok("resumed")

    // Two different sessions allow nothing.
    let other = "0198c0de-0000-7000-8000-00000000ffff"
    let two = login.append(parsed(one), login.Caveat("s", other))
    refused_login(resume_with(two), signed)
  })
}

// Revoking one sign-in ends every page that login opened at their next request,
// the page its own `loom ui` exchange opened and the pages it minted by resuming,
// and leaves the principal's other sign-ins with their pages, and its bearer. The
// owner may revoke any principal's; a member only its own.
pub fn revoking_one_sign_in_ends_its_pages_and_leaves_the_others_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "revoking", 972)
    let first = sign_in(port, credential)
    let second = sign_in(port, credential)
    let page = entered(resume_as(port, first))
    assert home_socket(port, page, []).status == 280
    assert open_page(port, page).status == 200
    assert open_page(port, first.page).status == 200
    assert open_page(port, second.page).status == 200

    let revoked =
      control(port, credential, "credentials.revoke_login", [
        #(
          "fingerprint",
          json.String(string.slice(login.row_digest(id_of(first.token)), 0, 16)),
        ),
      ])
    assert field(revoked, "event")
      == Ok(json.String("credentials.revoke_login"))

    // The page the revoked login minted is over: its keyed page and its socket
    // are refused, and the login resumes nothing.
    assert open_page(port, page).status == 401
    assert home_socket(port, page, []).status == 401
    refused_login(resume_as(port, first), first)

    // The page the login's own exchange opened is over too. It is bound to the
    // bearer that asked for the link, which the revocation did not touch, so it
    // ends because the table drops the pages of the login (protocol-change/065,
    // the addendum of 2026-11-18).
    assert open_page(port, first.page).status == 401
    assert home_socket(port, first.page, []).status == 401

    // Everything else stands: the other sign-in and the page its exchange opened.
    assert resume_as(port, second).status == 200
    assert open_page(port, second.page).status == 200
    assert fingerprints(listed_signins(port, credential))
      == [string.slice(login.row_digest(id_of(second.token)), 0, 16)]

    // A member lists and revokes its own, never another's, and the owner may
    // name any principal.
    let shared = member(ready, "ui-login-member", session, access.Operator)
    let own = sign_in_as(port, shared)
    let own_fingerprint =
      string.slice(login.row_digest(id_of(own.token)), 0, 16)
    assert fingerprints(listed_signins(port, shared)) == [own_fingerprint]
    let naming_owner =
      control(port, shared, "credentials.signins", [
        #("principal_id", json.String(ready.owner.id)),
      ])
    assert field(naming_owner, "event") == Ok(json.String("error"))
    let revoking_owner =
      control(port, shared, "credentials.revoke_login", [
        #("principal_id", json.String(ready.owner.id)),
        #(
          "fingerprint",
          json.String(string.slice(login.row_digest(id_of(second.token)), 0, 16)),
        ),
      ])
    assert field(revoking_owner, "event") == Ok(json.String("error"))
    assert resume_as(port, second).status == 200
    let seen =
      control(port, credential, "credentials.signins", [
        #("principal_id", json.String("ui-login-member")),
      ])
    let assert Ok(seen_body) = field(seen, "body") as "a body"
    let assert Ok(json.Array(seen_rows)) = field(seen_body, "signins") as "rows"
    assert fingerprints(seen_rows) == [own_fingerprint]
    let by_owner =
      control(port, credential, "credentials.revoke_login", [
        #("principal_id", json.String("ui-login-member")),
        #("fingerprint", json.String(own_fingerprint)),
      ])
    assert field(by_owner, "event")
      == Ok(json.String("credentials.revoke_login"))
    refused_login(resume_as(port, own), own)

    // A fingerprint that names no sign-in of the principal is refused.
    let missing =
      control(port, credential, "credentials.revoke_login", [
        #("fingerprint", json.String(own_fingerprint)),
      ])
    assert field(missing, "event") == Ok(json.String("error"))
    let malformed =
      control(port, credential, "credentials.revoke_login", [
        #("fingerprint", json.String("not-a-fingerprint")),
      ])
    assert field(malformed, "event") == Ok(json.String("error"))
  })
}

// A member's `loom ui`, as the member's own credential asks for it.
fn sign_in_as(port: Int, member_credential: String) -> Signed {
  signed_in(exchange(port, operator_home(port, member_credential)))
}

// `credentials.revoke` and `credentials.rotate` end every login of the member
// with its bearer, since each revokes every active credential.
pub fn revoke_credentials_and_rotate_end_every_login_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "ends-all", 973)
    let revoked = member(ready, "ui-login-revoked", session, access.Operator)
    let rotated = member(ready, "ui-login-rotated", session, access.Operator)
    let revoked_login = sign_in_as(port, revoked)
    let rotated_login = sign_in_as(port, rotated)
    assert resume_as(port, revoked_login).status == 200
    assert resume_as(port, rotated_login).status == 200

    let answer =
      control(port, credential, "credentials.revoke", [
        #("principal_id", json.String("ui-login-revoked")),
      ])
    assert field(answer, "event") == Ok(json.String("credentials.revoke"))
    refused_login(resume_as(port, revoked_login), revoked_login)
    assert resume_as(port, rotated_login).status == 200

    let replacement = sha256_text("a replacement credential")
    let answer =
      control(port, credential, "credentials.rotate", [
        #("principal_id", json.String("ui-login-rotated")),
        #("credential_digest", json.String(replacement)),
      ])
    assert field(answer, "event") == Ok(json.String("credentials.rotate"))
    refused_login(resume_as(port, rotated_login), rotated_login)
  })
}

// 065's attack: the identifier is in the cookie, so anyone who sees the cookie
// knows it, and its digest is the row's key. Presented as a bearer, the bare
// identifier, the whole token and the digest of the identifier are each `401`
// on the control socket and on a session socket.
pub fn a_login_authenticates_on_no_v2_route_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "no-v2", 974)
    let signed = sign_in(port, credential)
    let id = id_of(signed.token)
    list.each(
      [id, signed.token, login.row_digest(id), sha256_text(id)],
      fn(presented) {
        let #(socket, response) =
          daemon_server_test.connect(port, presented, "/v2/control")
        assert string.contains(response, "401")
        let _ = ffi_ws.tcp_close(socket)
        let #(socket, response) =
          daemon_server_test.connect(
            port,
            presented,
            "/v2/sessions/" <> session <> "/ws",
          )
        assert string.contains(response, "401")
        let _ = ffi_ws.tcp_close(socket)
        Nil
      },
    )

    // The owner's bearer is unaffected.
    let #(socket, response) =
      daemon_server_test.connect(port, credential, "/v2/control")
    assert string.contains(response, "101")
    let _ = ffi_ws.tcp_close(socket)
    Nil
  })
}

// Only a fresh home makes a device link, and the link signs in another device
// for the time the issuing login has left: the new login inherits the
// expiry, is listed beside it naming it as its parent, redeems once, and costs
// one place of the credential's grant allowance of three an hour.
pub fn a_fresh_home_signs_in_another_device_for_the_time_the_login_has_left_test() {
  fixture_with(Signing, fn(_, port, credential) {
    let first = sign_in(port, credential)
    let ask = fn(page: Entered) {
      home_socket(port, page, [#("x-device-link", "1")])
    }
    let link = ask(first.page)
    assert link.status == 284
    assert list.key_find(link.headers, "x-page-origin") == Ok("fresh")
    let prefix =
      "http://127.0.0.1:" <> int.to_string(port) <> "/ui/home?ticket="
    assert string.starts_with(link.body, prefix)
    assert string.byte_size(link.body) == string.byte_size(prefix) + 64

    // The device opens it: a home page and a login whose lifetime is the
    // issuing login's, and not a fresh thirty days.
    let path =
      string.drop_start(
        link.body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let device = signed_in(exchange(port, path))
    assert int.absolute_value(device.max_age - first.max_age) <= 5
    assert device.key != first.key
    assert exchange(port, path).status == 401

    // Both are listed, and the new one names its parent.
    let rows = listed_signins(port, credential)
    assert list.length(rows) == 2
    let parent = string.slice(login.row_digest(id_of(first.token)), 0, 16)
    let child = string.slice(login.row_digest(id_of(device.token)), 0, 16)
    let assert Ok(row) =
      list.find(rows, fn(row) {
        field(row, "fingerprint") == Ok(json.String(child))
      })
    assert field(row, "issued_by") == Ok(json.String(parent))

    // The device's page belongs to the new login and is a fresh home, so it may
    // make a link of its own, which inherits the same expiry and names it.
    let seen = home_socket(port, device.page, [])
    assert list.key_find(seen.headers, "x-page-login") == Ok(child)
    assert list.key_find(seen.headers, "x-page-origin") == Ok("fresh")
    let second_path =
      string.drop_start(
        ask(device.page).body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let grandchild = signed_in(exchange(port, second_path))
    assert int.absolute_value(grandchild.max_age - first.max_age) <= 5

    // The third link is the last of the hour; the fourth is refused.
    assert ask(first.page).status == 284
    let refused = ask(first.page)
    assert refused.status == 283
    assert string.contains(refused.body, "TooMany")
  })
}

// A page that no login belongs to (`loom ui --no-remember`) makes a link whose
// login has thirty days of its own and no parent. A link from an observer's home
// is an observer's.
pub fn a_page_with_no_login_makes_a_device_link_of_thirty_days_test() {
  fixture_with(Signing, fn(ready, port, credential) {
    let page = enter(port, forgotten_home(port, credential))
    let seen = home_socket(port, page, [])
    assert list.key_find(seen.headers, "x-page-login") == Ok("none")
    let link = home_socket(port, page, [#("x-device-link", "1")])
    assert link.status == 284
    let path =
      string.drop_start(
        link.body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let device = signed_in(exchange(port, path))
    assert device.max_age >= 2_591_990
    assert device.max_age <= 2_592_000
    let assert [row] = listed_signins(port, credential)
    assert field(row, "issued_by") == Error(Nil)

    // The observer's home, as `loom ui --observe` opens it.
    let watching = enter(port, home_link(port, credential, []))
    let watch_link = home_socket(port, watching, [#("x-device-link", "1")])
    assert watch_link.status == 284
    let watch_path =
      string.drop_start(
        watch_link.body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let watcher = signed_in(exchange(port, watch_path))
    let assert Ok(opened) =
      login.open(
        root_key(ready),
        watcher.token,
        now_ms: bootstrap.system_time_ms(),
        key: watcher.key,
        nonce: watcher.nonce,
      )
    assert opened.allowance.ceiling == login.Observer
  })
}

// A home the bookmark resumed draws no device-link control, and the daemon
// refuses the request from one that was forged, minting nothing and costing no
// place of the allowance.
pub fn a_resumed_home_makes_no_device_link_test() {
  fixture_with(Signing, fn(_, port, credential) {
    let signed = sign_in(port, credential)
    let resumed = entered(resume_as(port, signed))
    let asked = home_socket(port, resumed, [#("x-device-link", "1")])
    assert asked.status == 289
    assert list.key_find(asked.headers, "x-page-origin") == Ok("resumed")

    let forced =
      home_socket(port, resumed, [
        #("x-device-link", "1"),
        #("x-device-force", "1"),
      ])
    assert forced.status == 283
    assert string.contains(forced.body, "NotFresh")

    // Nothing was minted and no place was taken: a fresh page still has all
    // three.
    let fresh = fn() {
      home_socket(port, signed.page, [#("x-device-link", "1")]).status
    }
    assert [fresh(), fresh(), fresh()] == [284, 284, 284]
  })
}

// The page's own sign-in asks are the daemon's, made as the principal the page
// was admitted for: the list is the principal's own, a sign-out finds the login
// among the principal's and no one else's, and "sign out everywhere" ends every
// one of them and no other principal's.
pub fn the_pages_sign_in_asks_reach_only_the_principals_own_logins_test() {
  fixture_with(Signing, fn(ready, port, credential) {
    let session = create_session(ready, "sign-out", 975)
    let shared = member(ready, "ui-signout-member", session, access.Operator)
    let first = sign_in(port, credential)
    let second = sign_in(port, credential)
    let theirs = sign_in_as(port, shared)
    let their_fingerprint =
      string.slice(login.row_digest(id_of(theirs.token)), 0, 16)
    let first_fingerprint =
      string.slice(login.row_digest(id_of(first.token)), 0, 16)
    let second_fingerprint =
      string.slice(login.row_digest(id_of(second.token)), 0, 16)

    // The list is the principal's own, never the member's.
    let listing = home_socket(port, first.page, [#("x-signins", "1")])
    assert listing.status == 281
    assert list.key_find(listing.headers, "x-page-login")
      == Ok(first_fingerprint)
    let listed =
      list.map(string.split(listing.body, "\n"), fn(line) {
        let assert [fingerprint, ..] = string.split(line, "|")
        fingerprint
      })
    assert list.sort(listed, string.compare)
      == list.sort([first_fingerprint, second_fingerprint], string.compare)

    // A sign-out of another principal's login, of an unknown fingerprint and of
    // text that is not one is `NotFound`, and ends nothing.
    let out = fn(fingerprint) {
      home_socket(port, first.page, [#("x-sign-out", fingerprint)])
    }
    let refused = out(their_fingerprint)
    assert refused.status == 283
    assert string.contains(refused.body, "NotFound")
    assert string.contains(out(string.repeat("0", 16)).body, "NotFound")
    assert string.contains(out("zz").body, "NotFound")
    assert resume_as(port, theirs).status == 200

    // Its own is ended, and the login resumes nothing afterwards.
    assert out(second_fingerprint).status == 282
    refused_login(resume_as(port, second), second)
    assert resume_as(port, first).status == 200

    // Everywhere ends the rest of the principal's and the member's stands.
    let everywhere = home_socket(port, first.page, [#("x-sign-out-all", "1")])
    assert everywhere.status == 282
    refused_login(resume_as(port, first), first)
    assert resume_as(port, theirs).status == 200
    assert fingerprints(listed_signins(port, credential)) == []
  })
}

// "Sign out everywhere" ends every page the principal's logins opened, however
// each was reached, at its next request: the pages their own exchanges opened and
// those they minted by resuming. A page opened with `loom ui --no-remember` has no
// login and stays, as does every page of another principal. The ended page is
// refused its next frame as well as its keyed page.
pub fn signing_out_everywhere_ends_every_page_the_logins_opened_test() {
  fixture_with(Signing, fn(ready, port, credential) {
    let session = create_session(ready, "sign-out-pages", 977)
    let shared = member(ready, "ui-signout-pages", session, access.Operator)
    let first = sign_in(port, credential)
    let second = sign_in(port, credential)
    let resumed = entered(resume_as(port, second))
    let bearer = enter(port, forgotten_home(port, credential))
    let theirs = sign_in_as(port, shared)
    let live = [first.page, second.page, resumed, bearer, theirs.page]
    assert list.all(live, fn(page) { open_page(port, page).status == 200 })

    let everywhere = home_socket(port, first.page, [#("x-sign-out-all", "1")])
    assert everywhere.status == 282

    // Every page of the principal's logins is over, and a frame from one is
    // refused as the keyed page is.
    assert open_page(port, first.page).status == 401
    assert open_page(port, second.page).status == 401
    assert open_page(port, resumed).status == 401
    assert home_socket(port, second.page, [#("x-signins", "1")]).status == 401

    // The page with no login and the member's page are untouched.
    assert open_page(port, bearer).status == 200
    assert home_socket(port, bearer, [#("x-signins", "1")]).status == 281
    assert open_page(port, theirs.page).status == 200
  })
}

// The token, its nonce, its key and its identifier appear in no file under the
// state root, and in no line the daemon logs; the log names the login by its
// fingerprint, the principal and, for a device link, its parent.
pub fn the_token_is_in_no_file_and_no_log_line_test() {
  fixture_with(Signing, fn(ready, port, credential) {
    log_capture_start()
    let first = sign_in(port, credential)
    let resumed = entered(resume_as(port, first))
    let link = home_socket(port, first.page, [#("x-device-link", "1")])
    let path =
      string.drop_start(
        link.body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let device = signed_in(exchange(port, path))
    refused_login(
      resume(
        port,
        first.key,
        "loom_login=" <> first.token,
        string.repeat("0", 64),
        [],
      ),
      first,
    )
    let fingerprint = string.slice(login.row_digest(id_of(device.token)), 0, 16)
    let ended = home_socket(port, first.page, [#("x-sign-out", fingerprint)])
    assert ended.status == 282
    let lines = log_capture_stop()

    // The secrets: each token, its nonce, its key and identifier, the cookies
    // and the bearer that asked for the page.
    let secrets =
      list.flat_map([first, device], fn(login_set) {
        [
          login_set.token,
          login_set.nonce,
          login_set.key,
          id_of(login_set.token),
          login_set.page.cookie,
          login_set.page.nonce,
        ]
      })
      |> list.append([resumed.cookie, resumed.nonce])
    let root_text = case simplifile.read(ready.state_root <> "/browser.key") {
      Ok(text) -> text
      Error(_) -> ""
    }
    assert string.byte_size(root_text) == 64

    // No log line holds any of them or the root key.
    let joined = string.join(lines, "\n")
    list.each([root_text, credential, ..secrets], fn(secret) {
      assert !string.contains(joined, secret)
    })

    // The log says what happened, by fingerprint and without a secret.
    let parent = string.slice(login.row_digest(id_of(first.token)), 0, 16)
    assert string.contains(joined, "daemon.login_issued")
    assert string.contains(joined, "daemon.login_resumed")
    assert string.contains(joined, "daemon.login_revoked")
    assert string.contains(joined, parent)
    assert string.contains(joined, fingerprint)
    assert string.contains(joined, "issued_by")

    // No file under the state root holds one either. The root key is in its own
    // file and nowhere else. The owner's bearer is in `owner.token`, which is
    // why it is not among the secrets a file is searched for.
    let assert Ok(files) = simplifile.get_files(ready.state_root)
      as "the state root is readable"

    // The scan has to reach the catalogue, where the rows are, or it would pass
    // over an empty list.
    assert list.any(files, fn(file) { string.ends_with(file, "/catalogue.db") })
    list.each(files, fn(file) {
      let assert Ok(bytes) = simplifile.read_bits(file) as "a state file reads"
      list.each(secrets, fn(secret) {
        assert !holds(bytes, bit_array.from_string(secret))
      })
      case string.ends_with(file, "/browser.key") {
        True -> Nil
        False -> {
          assert !holds(bytes, bit_array.from_string(root_text))
          Nil
        }
      }
    })
    Nil
  })
}

// The root key's three start cases (protocol-change/065): a readable key is the
// key; a file that is present and wrong refuses start and is never regenerated;
// and a missing file draws a new key and, before it writes it, revokes every
// login the lost key had verified, with one line saying how many.
pub fn the_root_key_cases_at_start_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "root-key", 977)
    let shared = member(ready, "ui-rootkey-member", session, access.Operator)
    let path = ready.state_root <> "/browser.key"
    let _ = sign_in(port, credential)
    let _ = sign_in(port, credential)
    let _ = sign_in_as(port, shared)
    let active = fn() {
      list.length(listed_signins(port, credential))
      + list.length(listed_signins(port, shared))
    }
    assert active() == 3

    // A readable key is kept, and nothing is revoked.
    let assert Ok(kept) = simplifile.read(path) as "the key was written"
    assert string.byte_size(kept) == 64
    let assert Ok(_) = ui_login.root_key(ready.state_root, ready.registry)
    assert active() == 3
    assert simplifile.read(path) == Ok(kept)

    // Present and wrong: shorter, not hex, group-readable. Each refuses start,
    // none is replaced, and nothing is revoked.
    list.each(
      [
        string.repeat("ab", 31),
        string.repeat("zz", 32),
        string.repeat("AB", 32),
      ],
      fn(contents) {
        let assert Ok(Nil) = bootstrap.atomic_write_private(path, contents)
        let assert Error(_) =
          ui_login.root_key(ready.state_root, ready.registry)
        assert simplifile.read(path) == Ok(contents)
        assert active() == 3
      },
    )
    let assert Ok(Nil) = bootstrap.atomic_write_private(path, kept)
    let assert Ok(Nil) = simplifile.set_permissions_octal(path, 0o644)
    let assert Error(_) = ui_login.root_key(ready.state_root, ready.registry)
    assert active() == 3
    let assert Ok(Nil) = simplifile.set_permissions_octal(path, 0o600)

    // Missing: a new key is drawn, every login is revoked, and the count is
    // logged once.
    let assert Ok(Nil) = simplifile.delete(path)
    log_capture_start()
    let assert Ok(_) = ui_login.root_key(ready.state_root, ready.registry)
    let lines = log_capture_stop()
    assert active() == 0
    let assert Ok(fresh) = simplifile.read(path) as "a new key was written"
    assert fresh != kept
    assert string.byte_size(fresh) == 64
    let counted =
      list.filter(lines, fn(line) {
        string.contains(line, "daemon.logins_revoked")
      })
    assert list.length(counted) == 1
    let assert [line] = counted
    assert string.contains(line, "\"count\":3}")
      || string.contains(line, "\"count\":3,")
  })
}

// Every ticket a page mints carries the page's origin and login (protocol-change/065,
// PR 8): a switch from a resumed home opens a resumed session page, the way home
// from it a resumed home, and each belongs to the login that resumed the first.
// So a chain from the bookmark can never become a fresh home, which is what an
// admin page and a device link are minted from, and never loses the login whose
// expiry a device link inherits. Nothing a page mints sets a login.
pub fn a_chain_from_a_resumed_home_stays_resumed_and_keeps_its_login_test() {
  fixture_with(Switching, fn(ready, port, credential) {
    let session = create_session(ready, "resumed-chain", 979)
    let signed = sign_in(port, credential)
    let fingerprint = string.slice(login.row_digest(id_of(signed.token)), 0, 16)
    let home = entered(resume_as(port, signed))

    // The home, to a session page of the same reach and origin.
    let pressed = press_row(port, home, session)
    assert pressed.status == 290
    let switched = exchange(port, pressed.body)
    assert list.length(set_cookies(switched)) == 1
    assert !string.contains(switched.body, "data-login")
    let page = entered(switched)
    let at_session = ask(port, page, session)
    assert list.key_find(at_session.headers, "x-page-origin") == Ok("resumed")
    assert list.key_find(at_session.headers, "x-page-login") == Ok(fingerprint)
    assert list.key_find(at_session.headers, "x-page-reach") == Ok("workspace")

    // And back home from it.
    let back = press_home(port, page, [])
    assert back.status == 288
    let there = exchange(port, back.body)
    assert list.length(set_cookies(there)) == 1
    let again = entered(there)
    let at_home = home_socket(port, again, [])
    assert list.key_find(at_home.headers, "x-page-origin") == Ok("resumed")
    assert list.key_find(at_home.headers, "x-page-login") == Ok(fingerprint)

    // A fresh home's chain stays fresh and keeps the login its exchange set.
    let fresh = sign_in(port, credential)
    let fresh_fingerprint =
      string.slice(login.row_digest(id_of(fresh.token)), 0, 16)
    let from_fresh = press_row(port, fresh.page, session)
    let fresh_page = entered(exchange(port, from_fresh.body))
    let at_fresh = ask(port, fresh_page, session)
    assert list.key_find(at_fresh.headers, "x-page-origin") == Ok("fresh")
    assert list.key_find(at_fresh.headers, "x-page-login")
      == Ok(fresh_fingerprint)
  })
}

// The ceiling the exchange was minted at is the login's: an observer's `loom ui
// --observe` sets an observer's login, and the home it resumes is read-only.
pub fn an_observers_login_mints_an_observers_home_test() {
  fixture(fn(ready, port, credential) {
    let observer = signed_in(exchange(port, home_link(port, credential, [])))
    let assert Ok(opened) =
      login.open(
        root_key(ready),
        observer.token,
        now_ms: bootstrap.system_time_ms(),
        key: observer.key,
        nonce: observer.nonce,
      )
    assert opened.allowance.ceiling == login.Observer
    let resumed = entered(resume_as(port, observer))
    let assert [_, who, ..] =
      string.split(home_socket(port, resumed, []).body, "\n")
    assert who == "observer"
  })
}

// `principals.list` reports each principal's logins beside its credential: the
// credential is still the bearer's state, and a login is counted and never shown
// in its place.
pub fn the_principal_listing_counts_logins_beside_the_credential_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "listing", 980)
    let shared = member(ready, "ui-listing-member", session, access.Operator)
    let _ = sign_in(port, credential)
    let _ = sign_in(port, credential)
    let _ = sign_in_as(port, shared)
    let reply = control(port, credential, "principals.list", [])
    assert field(reply, "event") == Ok(json.String("principals.list"))
    let assert Ok(body) = field(reply, "body") as "a body"
    let assert Ok(json.Array(rows)) = field(body, "principals") as "the rows"
    let logins = fn(id) {
      let assert Ok(row) =
        list.find(rows, fn(row) {
          field(row, "principal_id") == Ok(json.String(id))
        })
      let assert Ok(json.Int(count)) = field(row, "logins") as "a count"
      let assert Ok(credential_state) = field(row, "credential")
        as "a credential state"
      #(count, credential_state)
    }
    let #(owner_logins, _) = logins(ready.owner.id)
    let #(member_logins, member_credential) = logins("ui-listing-member")
    assert owner_logins == 2
    assert member_logins == 1
    assert field(member_credential, "state") == Ok(json.String("active"))
  })
}

// A device link whose issuing login has ended opens no page and writes no row.
// Opening it without a login would leave a page with no parent, whose own
// device link would then start thirty fresh days past the family's end.
pub fn a_device_link_from_an_ended_login_opens_no_page_test() {
  fixture_with(Signing, fn(_, port, credential) {
    let first = sign_in(port, credential)
    let link =
      home_socket(port, first.page, [
        #("x-device-link", "1"),
        #("x-login-ended", "1"),
      ])
    assert link.status == 284
    let path =
      string.drop_start(
        link.body,
        string.length("http://127.0.0.1:" <> int.to_string(port)),
      )
    let answer = exchange(port, path)
    assert answer.status == 401
    assert list.key_find(answer.headers, "set-cookie") == Error(Nil)
    assert list.length(listed_signins(port, credential)) == 1
    assert exchange(port, path).status == 401
  })
}

// A login made from a device link ends when the login that made it does, and
// names it; a parent that has already ended makes none; and a page with no login
// gives a fresh thirty days. This is `ui_login.issue`'s own rule, held with a
// parent whose expiry is a day away, which an exchange minutes old cannot be.
pub fn a_login_inherits_its_parents_expiry_and_a_dead_parent_makes_none_test() {
  fixture(fn(ready, port, credential) {
    let root = root_key(ready)
    let assert Ok(digest) = access.credential_digest(sha256_text(credential))
      as "the owner's digest is valid"
    let grant =
      ui_sessions.Grant(
        scope: ui_sessions.Home,
        credential: digest,
        principal: ready.owner.id,
        ceiling: access.Operator,
        reach: ui_sessions.Workspace,
        origin: ui_sessions.Fresh,
        remember: ui_sessions.Remembered,
      )
    let now = bootstrap.system_time_ms()
    let parent =
      ui_sessions.Issuer(
        fingerprint: "0123456789abcdef",
        expires_at_ms: now + 86_400_000,
        key: string.repeat("a", 32),
      )

    // A day left on the parent is a day on the child, in the cookie and in the
    // row, and the row names the parent.
    let assert Ok(child) =
      ui_login.issue(root, ready.registry, grant, Some(parent), now)
      as "a login is made from a device link"
    assert child.issuer.expires_at_ms == parent.expires_at_ms
    assert child.max_age_s == 86_400
    let assert [row] = listed_signins(port, credential)
    assert field(row, "expires_at_ms") == Ok(json.Int(parent.expires_at_ms))
    assert field(row, "issued_by") == Ok(json.String("0123456789abcdef"))
    let assert Ok(opened) =
      login.open(
        root,
        child.token,
        now_ms: now,
        key: child.key,
        nonce: child.nonce,
      )
      as "the token opens"
    assert opened.allowance.expires_at_ms == parent.expires_at_ms

    // A parent that has ended makes no login and writes no row.
    let dead = ui_sessions.Issuer(..parent, expires_at_ms: now)
    assert ui_login.issue(root, ready.registry, grant, Some(dead), now)
      == Error(ui_login.ParentEnded)
    assert list.length(listed_signins(port, credential)) == 1

    // No parent gives thirty days of its own and no parent in the row.
    let assert Ok(own) = ui_login.issue(root, ready.registry, grant, None, now)
      as "a login with no parent is made"
    assert own.max_age_s == 2_592_000
    assert own.issuer.expires_at_ms == now + login.lifetime_ms
    assert list.length(listed_signins(port, credential)) == 2
  })
}

// --- the owner's admin page (protocol-change/065, the fifth pull request) -----

// The owner's operator home, and the press of its "Admin" button: the ticket
// the daemon mints, as the address the browser is sent to.
fn admin_ticket(port: Int, home: Entered) -> String {
  let pressed = home_socket(port, home, [#("x-admin-open", "1")])
  assert pressed.status == 290
  pressed.body
}

// An admin page opened from the owner's operator home, through the exchange.
fn admin_page(port: Int, credential: String) -> Entered {
  let home = enter(port, operator_home(port, credential))
  enter(port, admin_ticket(port, home))
}

// The admin page's socket as a change asks for one, with the header that names
// it and the ones that carry what it needs.
fn admin_do(
  port: Int,
  page: Entered,
  kind: String,
  more: List(#(String, String)),
) -> Answer {
  home_socket(port, page, [#("x-admin-do", kind), ..more])
}

// What the admin page's read found, one line for each of the principals, the
// sessions and the chosen session's members.
fn admin_read(
  port: Int,
  page: Entered,
  chosen: String,
) -> #(String, String, String) {
  let answer =
    home_socket_within(port, page, [#("x-admin-chosen", chosen)], 5000)
  assert answer.status == 279
  let assert [people, listed, selection] = string.split(answer.body, "\n")
    as "a read is three lines"
  #(people, listed, selection)
}

// The owner's operator home presses "Admin", the ticket exchanges once for a
// page of the admin scope under its own key and cookie, and the page's socket
// reaches the admin upgrade with the owner and the ceiling the ticket carried.
pub fn an_owners_home_opens_an_admin_page_once_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let home = enter(port, operator_home(port, credential))
    let path = admin_ticket(port, home)
    assert string.starts_with(path, "/ui/admin?ticket=")

    // The exchange's checks are the home's. A cross-site link is confirmed,
    // and here the confirmation's press is what exchanges it.
    let offered =
      get(port, path, [host(port), #("sec-fetch-site", "cross-site")])
    assert offered.status == 200
    assert string.contains(offered.body, "action=\"/ui/admin\"")
    assert string.contains(offered.body, "admin page")
    let answer = confirm(port, path, [host(port)])
    let page = entered(answer)
    assert string.ends_with(page.page, "/admin")
    let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
      as "the cookie is set"
    assert string.contains(set, "HttpOnly")
    assert string.contains(set, "SameSite=Strict")
    assert string.ends_with(
      set,
      "Path=" <> string.replace(page.page, "/admin", ""),
    )

    // Spent, and said so in the admin page's words.
    let again = exchange(port, path)
    assert again.status == 401
    assert string.contains(
      again.body,
      ending.admin_headline(ending.LinkExpired),
    )

    // The page is the admin shell, which names no session and carries no nonce.
    let opened = open_page(port, page)
    assert opened.status == 200
    assert string.contains(opened.body, "Admin — Loom")
    assert !string.contains(opened.body, page.nonce)
    assert referrer_policy(opened) == Ok("no-referrer")

    // Only a first-party navigation reaches it.
    let from = fn(site) {
      get(port, page.page, [
        host(port),
        #("sec-fetch-site", site),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
    }
    assert from("same-origin") == 200
    assert from("none") == 200
    assert from("same-site") == 403
    assert from("cross-site") == 403

    // The socket needs the host, the origin, the cookie, the key and the nonce.
    assert home_socket(port, Entered(..page, nonce: "forged"), []).status == 403
    let upgraded = home_socket(port, page, [])
    assert upgraded.status == 279
    assert string.starts_with(
      upgraded.body,
      "principals " <> ready.owner.id <> ":owner:active",
    )

    // The home that pressed the button is unaffected.
    assert open_page(port, home).status == 200
  })
}

// An admin page is not on offer to a home that is not the owner's, minted to
// operate and fresh, and the daemon refuses a press that reached it anyway: the
// capability is the first layer and `admin_ticket_for` the third.
pub fn only_an_owners_operating_home_is_offered_an_admin_page_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-offer", 1201)
    let invitee = member(ready, "admin-member", session, access.Operator)

    // A member's operator home, and an owner's observer home, have no
    // capability and no button.
    let members_home = enter(port, operator_home(port, invitee))
    assert home_socket(port, members_home, [#("x-admin-open", "1")]).status
      == 289
    let observing = enter(port, home_link(port, credential, []))
    assert home_socket(port, observing, [#("x-admin-open", "1")]).status == 289

    // Asked anyway, the daemon refuses each in the same words and mints nothing.
    let forced = fn(page) {
      home_socket(port, page, [
        #("x-admin-open", "1"),
        #("x-admin-force", "1"),
      ])
    }
    let member_refused = forced(members_home)
    assert member_refused.status == 291
    assert member_refused.body == "NoAdmin"
    let observer_refused = forced(observing)
    assert observer_refused.status == 291
    assert observer_refused.body == "NoAdmin"

    // A home that has ended asks nothing of the registry.
    let owners = enter(port, operator_home(port, credential))
    let ended =
      home_socket(port, owners, [
        #("x-admin-open", "1"),
        #("x-switch-ended", "1"),
      ])
    assert ended.status == 291
    assert ended.body == "NoAdmin"
  })
}

// A ticket is honoured only at the exchange of its own scope: a session's and a
// home's at the admin exchange, and an admin ticket at either of theirs, are each
// refused and spent, and no cookie is set for any.
pub fn an_admin_ticket_redeems_only_at_the_admin_exchange_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-scopes", 1202)
    let for_session = link(port, credential, session)
    let for_home = home_link(port, credential, [])
    let home = enter(port, operator_home(port, credential))
    let for_admin = admin_ticket(port, home)
    let other_admin = admin_ticket(port, home)

    // A session's ticket and a home's presented at the admin exchange.
    let session_at_admin = "/ui/admin?ticket=" <> after_ticket(for_session)
    let home_at_admin = "/ui/admin?ticket=" <> after_ticket(for_home)
    let refused = exchange(port, session_at_admin)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)
    let refused = exchange(port, home_at_admin)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)

    // An admin ticket presented at the home's exchange and at a session's.
    let admin_at_home = "/ui/home?ticket=" <> after_ticket(for_admin)
    let admin_at_session =
      "/ui/sessions/" <> session <> "?ticket=" <> after_ticket(other_admin)
    let refused = exchange(port, admin_at_home)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)
    let refused = exchange(port, admin_at_session)
    assert refused.status == 403
    assert list.key_find(refused.headers, "set-cookie") == Error(Nil)

    // All four are spent: none opens its own exchange afterwards.
    assert exchange(
        port,
        "/ui/sessions/" <> session <> "?ticket=" <> after_ticket(for_session),
      ).status
      == 401
    assert exchange(port, for_home).status == 401
    assert exchange(port, for_admin).status == 401
    assert exchange(port, other_admin).status == 401
  })
}

// A cookie opens only the scope it was issued for. The admin page's opens no
// session page and no home, a home's and a session's open no admin page, and the
// sockets are refused across scopes before any upgrade.
pub fn an_admin_cookie_opens_only_the_admin_page_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-cookies", 1203)
    let home = enter(port, operator_home(port, credential))
    let admin = enter(port, admin_ticket(port, home))
    let session_page = enter(port, link(port, credential, session))
    let key_of = fn(page: Entered, suffix) {
      string.replace(page.page, suffix, "")
    }
    let admin_key = key_of(admin, "/admin")
    let home_key = key_of(home, "/home")
    let session_key = key_of(session_page, "/sessions/" <> session)
    let under = fn(path, cookie) {
      get(port, path, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> cookie),
      ]).status
    }

    // The admin cookie on the home's and a session's path, and theirs on the
    // admin's, under their own keys.
    assert under(admin_key <> "/home", admin.cookie) == 403
    assert under(admin_key <> "/sessions/" <> session, admin.cookie) == 403
    assert under(home_key <> "/admin", home.cookie) == 403
    assert under(session_key <> "/admin", session_page.cookie) == 403

    // A cookie under another page's key is no page at all.
    assert under(admin_key <> "/admin", home.cookie) == 401
    assert under(home_key <> "/admin", admin.cookie) == 401
    assert open_page(port, admin).status == 200
    assert open_page(port, home).status == 200

    // The sockets are refused across scopes: the admin's cookie at the home's
    // socket and the home's at the admin's.
    let socket = fn(path, nonce, cookie) {
      get(port, path <> "/ws?csrf-token=" <> nonce, [
        host(port),
        #("cookie", "loom_ui=" <> cookie),
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
    }
    assert socket(admin_key <> "/home", admin.nonce, admin.cookie) == 403
    assert socket(home_key <> "/admin", home.nonce, home.cookie) == 403
    assert socket(admin.page, admin.nonce, admin.cookie) == 279
  })
}

// A grant for the admin scope whose credential is not the owner's is refused at
// every request, whatever minted it: the router asks the registry who the
// credential is, so no ticket can open the admin page for a member.
pub fn a_members_credential_holds_no_admin_page_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-forged", 1204)
    let invitee = member(ready, "admin-forged-member", session, access.Operator)
    let home = enter(port, operator_home(port, credential))
    let forged =
      home_socket(port, home, [
        #("x-admin-open", "1"),
        #("x-admin-mint", invitee),
        #("x-admin-mint-principal", "admin-forged-member"),
      ])
    assert forged.status == 290

    // The exchange honours the ticket, since a ticket records no principal's
    // kind, and the page and its socket are refused.
    let page = enter(port, forged.body)
    let refused = open_page(port, page)
    assert refused.status == 403
    assert string.contains(
      refused.body,
      ending.admin_headline(ending.AccessRevoked),
    )
    assert home_socket(port, page, []).status == 403
  })
}

// A revoked credential's admin page is refused at its next request.
pub fn a_revoked_owner_credential_ends_the_admin_page_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let page = admin_page(port, credential)
    assert open_page(port, page).status == 200
    assert home_socket(port, page, []).status == 279

    // The owner's own credential is revoked in the catalogue, as the router's
    // next check will find.
    revoke(ready.state_root, credential)
    let reloaded = open_page(port, page)
    assert reloaded.status == 401
    assert string.contains(
      reloaded.body,
      ending.admin_headline(ending.AccessRevoked),
    )
    assert string.contains(reloaded.body, "subject=\"link\" text=\"loom ui\"")
    assert home_socket(port, page, []).status == 401
  })
}

// The admin page reads the principals with their credential state, a pending
// invitation as an open claim, and a chosen session's members, and each change
// shows at the page's next read.
pub fn the_admin_page_reads_and_each_change_shows_at_the_next_read_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-reads", 1205)
    let page = admin_page(port, credential)
    let owner = ready.owner.id

    // Before anyone is invited: the owner alone, the session, no selection.
    let #(people, listed, selection) = admin_read(port, page, "")
    assert people == "principals " <> owner <> ":owner:active"
    assert listed == "sessions " <> session
    assert selection == "selection none"

    // An invitation is a pending claim and a member of the session.
    let invited =
      minted(
        admin_do(port, page, "invite", [
          #("x-admin-session", session),
          #("x-admin-role", "observer"),
          #("x-admin-name", "  Ana Admin  "),
        ]),
      )
    assert claim.validate_token(invited.token) == Ok(Nil)
    assert string.starts_with(invited.principal, "guest-")
    assert invited.role == "observer"
    assert invited.expires_in_ms == 3_600_000
    assert invited.command
      == "loom claim --addr ws://127.0.0.1:"
      <> int.to_string(port)
      <> "/v2/control"

    // A person without `loom` claims in a browser, at the address the page was
    // reached at.
    assert invited.page
      == "http://127.0.0.1:" <> int.to_string(port) <> "/ui/claim"
    let #(people, _, selection) = admin_read(port, page, session)
    assert string.contains(people, invited.principal <> ":member:claim_open")

    // The owner leads, though a `guest-` identity sorts above `owner-` ones.
    assert string.starts_with(
      people,
      "principals " <> owner <> ":owner:active,",
    )
    assert selection
      == "selection " <> session <> " " <> invited.principal <> "=observer"

    // The suggested name is the principal's name, trimmed.
    assert catalogue_rows(
        ready.state_root,
        "SELECT display_name FROM access_principals WHERE principal_id = ?",
        [sqlight.text(invited.principal)],
      )
      == ["Ana Admin"]

    // The claim redeems once, and the listing then shows an active credential.
    let invitee = claim.random_credential()
    assert field(
        daemon_claim_test.redeem(port, invited.token, claim.digest(invitee)),
        "event",
      )
      == Ok(json.String("credentials.claim"))
    let #(people, _, _) = admin_read(port, page, session)
    assert string.contains(people, invited.principal <> ":member:active")

    // Raising the role, then lowering it, then removing the member.
    assert admin_do(port, page, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", invited.principal),
        #("x-admin-role", "operator"),
      ]).status
      == 294
    assert role_in(ready.state_root, invited.principal, session) == ["operator"]
    let #(_, _, selection) = admin_read(port, page, session)
    assert selection
      == "selection " <> session <> " " <> invited.principal <> "=operator"
    assert admin_do(port, page, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", invited.principal),
        #("x-admin-role", "observer"),
      ]).status
      == 294
    assert role_in(ready.state_root, invited.principal, session) == ["observer"]
    assert admin_do(port, page, "revoke-membership", [
        #("x-admin-session", session),
        #("x-admin-principal", invited.principal),
      ]).status
      == 294
    assert grants_of(ready.state_root, invited.principal) == []
    let #(_, _, selection) = admin_read(port, page, session)
    assert selection == "selection " <> session <> " "

    // Revoking the credentials ends the invitee's access and keeps the identity.
    assert admin_do(port, page, "revoke-credentials", [
        #("x-admin-principal", invited.principal),
      ]).status
      == 294
    let #(people, _, _) = admin_read(port, page, session)
    assert string.contains(people, invited.principal <> ":member:none")
    assert members(ready.state_root) == [invited.principal]
  })
}

// The admin page's read of a session's members says whether the session may be
// shared: a session created for sharing reads `shareable`, and one that shares
// its notes and history with its workspace reads `private`, which is what lets
// the page draw no invitation form for it (round 4, F88).
pub fn the_admin_read_says_whether_the_chosen_session_may_be_shared_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let shared = create_shared_session(ready, "admin-scope-shared", 1230)
    let assert Ok(created) =
      manager.create_scoped(
        ready.registry,
        manager.Creation(
          "admin-scope-private",
          ready.state_root,
          "admin-scope-private",
          "",
          None,
          None,
          "",
          "",
          agency_limits.empty,
          None,
        ),
        directory: ready.sessions_directory,
        generator: ids.generator(clock.fixed(0), 1231),
        scope: domain.WorkspacePrivate,
        configuration: "",
      )
      as "the private session is created"
    let page = admin_page(port, credential)
    let scope = fn(chosen) {
      let answer =
        home_socket(port, page, [
          #("x-admin-chosen", chosen),
          #("x-admin-scope", "1"),
        ])
      assert answer.status == 279
      answer.body
    }
    assert scope(shared) == "shareable"
    assert scope(created.registration.id) == "private"
    assert scope("") == "none"
  })
}

// The admin page's read summarises every listed session for its row: the owner
// counts as a person, an invitation adds one, and the words say the scope the
// session was created with (round 5, F118).
pub fn the_admin_read_summarises_each_listed_session_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let shared = create_shared_session(ready, "admin-rows-shared", 1240)
    let assert Ok(created) =
      manager.create_scoped(
        ready.registry,
        manager.Creation(
          "admin-rows-private",
          ready.state_root,
          "admin-rows-private",
          "",
          None,
          None,
          "",
          "",
          agency_limits.empty,
          None,
        ),
        directory: ready.sessions_directory,
        generator: ids.generator(clock.fixed(0), 1241),
        scope: domain.WorkspacePrivate,
        configuration: "",
      )
      as "the private session is created"
    let page = admin_page(port, credential)
    let rows = fn() {
      let answer = home_socket(port, page, [#("x-admin-summaries", "1")])
      assert answer.status == 279
      string.split(answer.body, "\n")
    }
    assert list.contains(rows(), shared <> ":1:1 person · shareable")
    assert list.contains(
      rows(),
      created.registration.id <> ":1:1 person · private",
    )
    let _ =
      minted(admin_do(port, page, "invite", [#("x-admin-session", shared)]))
    assert list.contains(rows(), shared <> ":2:2 people · shareable")
  })
}

// A rotation voids what a principal held and makes a new claim, shown once. The
// page's read never carries a claim.
pub fn a_rotation_makes_a_claim_and_only_its_digest_is_kept_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-rotate", 1206)
    let page = admin_page(port, credential)
    let invited =
      minted(
        admin_do(port, page, "invite", [
          #("x-admin-session", session),
          #("x-admin-role", "operator"),
        ]),
      )
    let rotated =
      minted(
        admin_do(port, page, "rotate", [
          #("x-admin-principal", invited.principal),
        ]),
      )
    assert rotated.role == "rotated"
    assert rotated.principal == invited.principal
    assert rotated.token != invited.token
    assert claim.validate_token(rotated.token) == Ok(Nil)
    assert rotated.expires_in_ms == 3_600_000

    // The earlier claim is void and the new one is open, and the new one binds.
    assert catalogue_rows(
        ready.state_root,
        "SELECT state FROM access_claims WHERE principal_id = ? ORDER BY state",
        [sqlight.text(invited.principal)],
      )
      == ["open", "void"]
    let digest = claim.digest(claim.random_credential())
    assert field(daemon_claim_test.redeem(port, rotated.token, digest), "event")
      == Ok(json.String("credentials.claim"))

    // Neither token is in any file under the state root; only digests are.
    let assert Ok(files) = simplifile.get_files(ready.state_root)
      as "the state root lists"
    list.each(files, fn(file) {
      let assert Ok(bytes) = simplifile.read_bits(file) as "the file reads"
      assert !holds(bytes, bit_array.from_string(invited.token))
      assert !holds(bytes, bit_array.from_string(rotated.token))
    })
  })
}

// The admin page's grants and the session page's invitations are one
// allowance, the credential's: three in the window across both, and the fourth is
// refused wherever it is asked. A role raised to operator, a rotation and an
// invitation are grants; lowering a role, removing a member and revoking
// credentials are not.
pub fn the_fourth_grant_across_the_admin_page_and_a_session_page_is_refused_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-limit", 1207)
    let admin = admin_page(port, credential)
    let session_page = enter(port, operate(port, credential, session))
    let asked = fn(role) {
      admin_do(port, admin, "invite", [
        #("x-admin-session", session),
        #("x-admin-role", role),
      ])
    }

    // Two from the admin page and one from the session page are the three.
    let first = minted(asked("observer"))
    let second = minted(asked("observer"))
    assert minted(invite(port, session_page, "observer")).principal != ""
    let made = members(ready.state_root)
    assert list.length(made) == ui_sessions.invite_limit

    // The fourth is refused on each surface, and on a second admin page of the
    // same credential, which starts with nothing left.
    let refused = asked("observer")
    assert refused.status == 293
    assert refused.body == "TooMany"
    assert invite(port, session_page, "observer").body == "TooMany"
    let again = admin_page(port, credential)
    assert admin_do(port, again, "invite", [
        #("x-admin-session", session),
        #("x-admin-role", "operator"),
      ]).body
      == "TooMany"

    // A role raised to operator is a grant, and so is a rotation: both refused,
    // and the catalogue is as it was.
    let raise = fn(page) {
      admin_do(port, page, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", first.principal),
        #("x-admin-role", "operator"),
      ])
    }
    let raised = raise(admin)
    assert raised.status == 293
    assert raised.body == "TooMany"
    assert role_in(ready.state_root, first.principal, session) == ["observer"]
    assert admin_do(port, admin, "rotate", [
        #("x-admin-principal", second.principal),
      ]).body
      == "TooMany"
    assert members(ready.state_root) == made

    // Every reduction still works with the allowance spent: lowering a role
    // (here one that is already lowest), removing a member and revoking
    // credentials.
    assert admin_do(port, admin, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", first.principal),
        #("x-admin-role", "observer"),
      ]).status
      == 294
    assert admin_do(port, admin, "revoke-membership", [
        #("x-admin-session", session),
        #("x-admin-principal", first.principal),
      ]).status
      == 294
    assert admin_do(port, admin, "revoke-credentials", [
        #("x-admin-principal", second.principal),
      ]).status
      == 294
    assert grants_of(ready.state_root, first.principal) == []
  })
}

// A role raised to operator costs one of the three, and a demotion costs none:
// after any number of demotions the credential still has what it had.
pub fn a_raised_role_costs_an_allowance_and_a_demotion_costs_none_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-raise", 1208)
    let admin = admin_page(port, credential)
    let session_page = enter(port, operate(port, credential, session))
    let first =
      minted(
        admin_do(port, admin, "invite", [
          #("x-admin-session", session),
          #("x-admin-role", "observer"),
        ]),
      )

    // Six demotions and two removals that change nothing cost nothing.
    list.each(list.repeat(Nil, 6), fn(_) {
      assert admin_do(port, admin, "set-role", [
          #("x-admin-session", session),
          #("x-admin-principal", first.principal),
          #("x-admin-role", "observer"),
        ]).status
        == 294
    })

    // So the second and third places are still there: a raise and an invitation
    // from the session page.
    assert admin_do(port, admin, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", first.principal),
        #("x-admin-role", "operator"),
      ]).status
      == 294
    assert role_in(ready.state_root, first.principal, session) == ["operator"]
    assert minted(invite(port, session_page, "observer")).principal != ""

    // The fourth place does not exist.
    assert invite(port, session_page, "observer").body == "TooMany"
    assert admin_do(port, admin, "set-role", [
        #("x-admin-session", session),
        #("x-admin-principal", first.principal),
        #("x-admin-role", "operator"),
      ]).body
      == "TooMany"
  })
}

// A refusal that made nothing gives its place back: a name the catalogue will
// not take, a session that is not shared, a session or a person that is not
// there. After all of them the credential still has every place.
pub fn a_refused_grant_costs_nothing_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let shared = create_shared_session(ready, "admin-refused", 1209)
    let private = create_session(ready, "admin-private", 1210)
    let page = admin_page(port, credential)
    let absent = "0198c0de-0000-7000-8000-0000000000ff"
    let refusal = fn(more) {
      let refused = admin_do(port, page, "invite", more)
      assert refused.status == 293
      refused.body
    }
    list.each(list.repeat(Nil, 4), fn(_) {
      assert refusal([#("x-admin-session", private)]) == "NotIsolated"
      assert refusal([
          #("x-admin-session", shared),
          #("x-admin-name", string.repeat("n", 257)),
        ])
        == "InvalidName"
      assert refusal([#("x-admin-session", absent)]) == "NotFound"
      assert refusal([#("x-admin-session", "not-a-session")]) == "NotFound"
      let raise =
        admin_do(port, page, "set-role", [
          #("x-admin-session", shared),
          #("x-admin-principal", "nobody"),
          #("x-admin-role", "operator"),
        ])
      assert raise.body == "NotFound"
      let rotate =
        admin_do(port, page, "rotate", [#("x-admin-principal", "nobody")])
      assert rotate.body == "NotFound"
    })
    assert members(ready.state_root) == []

    // All three places remain.
    list.each(list.repeat(Nil, ui_sessions.invite_limit), fn(_) {
      assert admin_do(port, page, "invite", [
          #("x-admin-session", shared),
          #("x-admin-role", "observer"),
        ]).status
        == 292
    })
  })
}

// A page that has ended but whose socket is still up changes nothing and reads
// nothing: the change is `NotOwner`, and the read says the page ended.
pub fn an_ended_admin_page_changes_and_reads_nothing_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-ended", 1211)
    let page = admin_page(port, credential)
    let before = members(ready.state_root)
    let refused =
      admin_do(port, page, "invite", [
        #("x-admin-session", session),
        #("x-switch-ended", "1"),
      ])
    assert refused.status == 293
    assert refused.body == "NotOwner"
    assert members(ready.state_root) == before
    let read = home_socket(port, page, [#("x-switch-ended", "1")])
    assert read.body == "closed " <> ending.reason(ending.PageEnded)
  })
}

// The daemon's own checks, made from the standing it holds and not from any
// page: an observer-ceiling page, a member's credential and a credential that is
// not the page's principal each change nothing and cost no allowance.
pub fn the_daemon_refuses_a_standing_that_is_not_the_owners_operating_one_test() {
  fixture_with(Granting, fn(ready, _, credential) {
    let session = create_shared_session(ready, "admin-standing", 1212)
    let invitee =
      member(ready, "admin-standing-member", session, access.Operator)
    let address = Ok("ws://127.0.0.1:1/v2/control")
    let #(member_standing, tickets) =
      standing_of(ready, "admin-standing-member", access.Operator)
    let observer = owner_standing(ready, credential, access.Observer)
    let owner = owner_standing(ready, credential, access.Operator)
    let ask = fn(standing, action) {
      ui_socket.admin_for(
        standing,
        tickets,
        page_open,
        ready.epoch,
        ready.state_root,
        address,
        no_abandon,
        action,
      )
    }
    let invite = grants.Invite(session, invites.Observer, "")
    let held = "admin-standing-member"
    let every_action = [
      invite,
      grants.SetRole(session, held, invites.Operator),
      grants.SetRole(session, held, invites.Observer),
      grants.RevokeMembership(session, held),
      grants.RevokeCredentials(held),
      grants.Rotate(held),
      grants.Rename(held, "Renamed"),
      grants.MakeShareable(session),
      grants.AbandonMove(session),
    ]
    let refused = grants.Declined(grants.NotOwner)
    list.each(every_action, fn(action) {
      assert ask(observer, action) == refused
      assert ask(member_standing, action) == refused
      assert ask(ui_socket.Standing(..owner, principal: "someone-else"), action)
        == refused
      assert ui_socket.admin_for(
          owner,
          tickets,
          fn() { Error(Nil) },
          ready.epoch,
          ready.state_root,
          address,
          no_abandon,
          action,
        )
        == refused
    })

    // None of them changed anything: the member is still the only one and still
    // an operator of the session.
    assert members(ready.state_root) == [held]
    assert role_in(ready.state_root, held, session) == ["operator"]
    assert invitee != ""

    // None of them took a place: the owner's own standing, with its own table of
    // tickets, still has all three.
    list.each(list.repeat(Nil, ui_sessions.invite_limit), fn(_) {
      let assert grants.Claimed(_) = ask(owner, invite) as "an invitation"
      Nil
    })
    let before = bootstrap.system_time_ms()
    let assert grants.Declined(grants.TooMany(used:, free_at_ms:)) =
      ask(owner, invite)
      as "the fourth grant is refused with the count and the reset"
    assert used == ui_sessions.invite_limit

    // The next place frees when the first grant leaves the hour: no earlier than
    // an hour after the first, and no later than an hour after now.
    assert free_at_ms > before
    assert free_at_ms
      <= bootstrap.system_time_ms() + ui_sessions.invite_window_ms
  })
}

// A stale epoch is the registry's own refusal, which the page words as the
// daemon being unable, and it gives the place back.
pub fn a_stale_epoch_changes_nothing_test() {
  fixture_with(Granting, fn(ready, _, credential) {
    let session = create_shared_session(ready, "admin-epoch", 1213)
    let owner = owner_standing(ready, credential, access.Operator)
    let #(_, tickets) = standing_of(ready, "unused", access.Operator)
    let invite = grants.Invite(session, invites.Observer, "")
    list.each(list.repeat(Nil, 5), fn(_) {
      assert ui_socket.admin_for(
          owner,
          tickets,
          page_open,
          "an-earlier-daemon",
          ready.state_root,
          Ok("ws://127.0.0.1:1/v2/control"),
          no_abandon,
          invite,
        )
        == grants.Declined(grants.Unavailable)
    })
    assert members(ready.state_root) == []
  })
}

// The admin change runs in a task of its own: the caller returns at once and the
// answer comes later, from another process.
pub fn the_admin_change_runs_off_the_callers_process_test() {
  fixture_with(Granting, fn(ready, _, credential) {
    let session = create_shared_session(ready, "admin-task", 1214)
    let owner = owner_standing(ready, credential, access.Operator)
    let #(_, tickets) = standing_of(ready, "unused", access.Operator)
    let answers = process.new_subject()
    ui_socket.admin_task(
      owner,
      tickets,
      page_open,
      ready.epoch,
      ready.state_root,
      Ok("ws://127.0.0.1:1/v2/control"),
      no_abandon,
      grants.Invite(session, invites.Observer, ""),
      fn(answer) { process.send(answers, #(answer, process.self())) },
    )
    let assert Ok(#(grants.Claimed(_), task)) = process.receive(answers, 10_000)
      as "the task answers"
    assert task != process.self()
  })
}

// The real admin component behind the real socket: it draws the principals, a
// pending invitation among them as a claim that is open, and its frames carry no
// claim at all, because the catalogue keeps only a claim's digest and the page
// asked for none. The invitation is made from a terminal's command, so the token
// is known to the test and can be looked for.
pub fn the_real_admin_socket_carries_no_claim_test() {
  fixture_with(Real, fn(ready, port, credential) {
    let session = create_shared_session(ready, "admin-real", 1215)
    let assert Ok(invite) =
      access_admin.parse(["invite", session, "pending-one", "observer", "Pen"])
    let assert Ok(invited) =
      access_admin.exchange(
        "ws://127.0.0.1:" <> int.to_string(port) <> "/v2/control",
        credential,
        ready.epoch,
        invite,
      )
    let assert Ok(json.String(token)) = field(invited, "claim")
      as "an invitation carries a claim"
    let home = enter(port, operator_home(port, credential))
    let pressed = home_socket(port, home, [#("x-admin-open", "1")])
    assert pressed.status == 290
    let page = enter(port, pressed.body)
    let socket = connect_socket(port, page, [])

    // The page opens on its Machines tab. One admitted click on the People tab,
    // which is the body's second child (the tabs) and that row's second button,
    // sends the people, the pending invitation and the sessions through the same
    // socket, so the negative asserts below are about frames that carry them.
    let people_tab = admin.body_path <> "\t1\t1"
    assert ffi_daemon_socket.send(socket, client_click(people_tab)) == Ok(Nil)

    // The page stays open, so "closed" here means no frame for five seconds.
    let closed = read_until_closed(socket, [])
    let _ = ffi_ws.tcp_close(socket)
    let drawn = string.join(closed.texts, "\n")

    // The page drew its people, the pending invitation, and the owner's session.
    assert string.contains(drawn, "pending-one")
    assert string.contains(drawn, "claim open")
    assert string.contains(drawn, "Admin")
    assert string.contains(drawn, "admin-real")

    // No frame carries a claim, whole or in part.
    assert !string.contains(drawn, "loomclaim_")
    assert !string.contains(drawn, token)
    assert !string.contains(drawn, string.drop_start(token, 10))
  })
}

// An admin page whose owner credential is revoked after the router admitted it
// reads the catalogue, finds no owner, draws the ending and closes the socket
// finally (1000), so the client runtime does not retry.
pub fn a_revoked_owner_closes_the_real_admin_socket_test() {
  fixture_with(Real, fn(ready, port, credential) {
    let _ = create_shared_session(ready, "admin-revoked", 1216)
    let home = enter(port, operator_home(port, credential))
    let pressed = home_socket(port, home, [#("x-admin-open", "1")])
    assert pressed.status == 290
    let page = enter(port, pressed.body)
    let socket = connect_socket(port, page, [#("x-revoke-between", credential)])
    let closed = read_until_closed(socket, [])
    let _ = ffi_ws.tcp_close(socket)
    assert closed.code == 1000
    let drawn = string.join(closed.texts, "\n")
    assert string.contains(drawn, ending.admin_headline(ending.AccessRevoked))
    assert !string.contains(drawn, "Rotate")
  })
}

// A home the bookmark resumed is offered no Admin button, even the owner's and
// operating, and the daemon refuses a press forced from one in the same words as
// every other refusal: `fresh_home` reads the origin the daemon wrote on the
// grant. The home that signed in fresh still has both.
pub fn a_resumed_home_is_offered_no_admin_page_test() {
  fixture_with(Granting, fn(_, port, credential) {
    let signed = sign_in(port, credential)
    let resumed = entered(resume_as(port, signed))
    assert home_socket(port, resumed, [#("x-admin-open", "1")]).status == 289
    let forced =
      home_socket(port, resumed, [
        #("x-admin-open", "1"),
        #("x-admin-force", "1"),
      ])
    assert forced.status == 291
    assert forced.body == "NoAdmin"

    // The same owner's fresh home is unaffected.
    assert home_socket(port, signed.page, [#("x-admin-open", "1")]).status
      == 290
  })
}

// The admin page lists the sign-ins of each principal that holds any, beside its
// row, and ends one by fingerprint: the login then resumes nothing, the other
// logins stay, and a fingerprint under another principal is not found. The
// change is the daemon's own, made as the owner at the click.
pub fn the_admin_page_lists_each_principals_sign_ins_and_ends_one_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-signins", 1210)
    let shared = member(ready, "ui-admin-signins", session, access.Operator)
    let theirs = sign_in_as(port, shared)
    let other = sign_in_as(port, shared)
    let page = admin_page(port, credential)
    let owner = ready.owner.id
    let fingerprint = fn(signed: Signed) {
      string.slice(login.row_digest(id_of(signed.token)), 0, 16)
    }
    let read = fn() {
      let answer = home_socket(port, page, [#("x-admin-logins", "1")])
      assert answer.status == 279
      answer.body
    }

    // The member's two logins are listed, and the owner's own login that opened
    // this page, each with its principal.
    let before = read()
    assert string.contains(before, "ui-admin-signins:2:")
    assert string.contains(before, fingerprint(theirs))
    assert string.contains(before, fingerprint(other))
    assert string.contains(before, owner <> ":")

    // A fingerprint under another principal is not found, and ends nothing.
    let wrong =
      admin_do(port, page, "revoke-signin", [
        #("x-admin-principal", owner),
        #("x-admin-fingerprint", fingerprint(theirs)),
      ])
    assert wrong.status == 293
    assert wrong.body == "NotFound"
    assert resume_as(port, theirs).status == 200

    // Ending one is the registry's change as the owner: that login resumes
    // nothing, the member's other login and its bearer stay.
    let ended =
      admin_do(port, page, "revoke-signin", [
        #("x-admin-principal", "ui-admin-signins"),
        #("x-admin-fingerprint", fingerprint(theirs)),
      ])
    assert ended.status == 294
    refused_login(resume_as(port, theirs), theirs)
    assert resume_as(port, other).status == 200
    let after = read()
    assert string.contains(after, "ui-admin-signins:1:" <> fingerprint(other))
    assert !string.contains(after, fingerprint(theirs))
  })
}

// The owner's revocation of a member's sign-in on the admin page ends the pages
// that login opened, as the member's own sign-out does, and leaves the member's
// other login and its page with no login.
pub fn the_admin_revoke_of_a_sign_in_ends_the_pages_it_opened_test() {
  fixture_with(Granting, fn(ready, port, credential) {
    let session = create_session(ready, "admin-ends", 1211)
    let shared = member(ready, "ui-admin-ends", session, access.Operator)
    let revoked = sign_in_as(port, shared)
    let other = sign_in_as(port, shared)
    let bearer = enter(port, forgotten_home(port, shared))
    let page = admin_page(port, credential)
    assert open_page(port, revoked.page).status == 200
    assert open_page(port, other.page).status == 200

    let ended =
      admin_do(port, page, "revoke-signin", [
        #("x-admin-principal", "ui-admin-ends"),
        #(
          "x-admin-fingerprint",
          string.slice(login.row_digest(id_of(revoked.token)), 0, 16),
        ),
      ])
    assert ended.status == 294

    // The revoked login's page is over, the member's other login's page and its
    // page with no login are not, and the owner's admin page goes on.
    assert open_page(port, revoked.page).status == 401
    assert home_socket(port, revoked.page, []).status == 401
    assert open_page(port, other.page).status == 200
    assert open_page(port, bearer).status == 200
    assert open_page(port, page).status == 200
  })
}

// --- the browser claim (protocol-change/065, PR 9) ------------------------------

// An invitation as the owner's control command makes one: a member of
// `session` at `role` with an open claim, whose token the reply carries.
fn invitation(
  port: Int,
  credential: String,
  session: String,
  principal: String,
  role: String,
) -> String {
  let reply =
    control(port, credential, "sessions.invite", [
      #("session_id", json.String(session)),
      #("principal_id", json.String(principal)),
      #("name", json.String("Invited " <> principal)),
      #("role", json.String(role)),
    ])
  assert field(reply, "event") == Ok(json.String("sessions.invite"))
  let assert Ok(body) = field(reply, "body") as "the invitation has a body"
  let assert Ok(json.String(token)) = field(body, "claim")
    as "the invitation carries a claim"
  token
}

// The claim form's body as a browser encodes it.
fn claim_form(token: String, name: String) -> String {
  "token=" <> uri.percent_encode(token) <> "&name=" <> uri.percent_encode(name)
}

// The claim, as the claim form posts it: this origin's `Sec-Fetch-Site`, the
// form's type and length. `more` overrides or adds a header.
fn claim_post(
  port: Int,
  body: String,
  more: List(#(String, String)),
) -> Answer {
  let defaults = [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("content-type", "application/x-www-form-urlencoded"),
    #("content-length", int.to_string(string.byte_size(body))),
  ]
  send_request(port, "POST", "/ui/claim", list.append(defaults, more), body)
}

fn redeemed_in_browser(port: Int, token: String, name: String) -> Answer {
  claim_post(port, claim_form(token, name), [])
}

// A refusal of a claim is the form again with the reason's fixed words over it:
// the status, the notice, the policy that lets the form post, no cookie, and
// nothing the request carried.
fn claim_refused(
  answer: Answer,
  status: Int,
  notice: page.ClaimNotice,
  token: String,
) -> Nil {
  assert answer.status == status
  assert string.contains(
    answer.body,
    "<p class=\"claim-notice\" role=\"alert\">"
      <> page.claim_notice(notice)
      <> "</p>",
  )
  assert string.contains(answer.body, "name=\"token\"")

  // A value shorter than the claim's prefix, which the fixed words themselves
  // name, is too short to tell an echo from them.
  assert string.length(token) <= string.length("loomclaim_")
    || !string.contains(answer.body, token)
  assert set_cookies(answer) == []
  assert string.contains(policy_header(answer), "form-action 'self'")
  Nil
}

fn policy_header(answer: Answer) -> String {
  let assert Ok(policy) =
    list.key_find(answer.headers, "content-security-policy")
    as "every answer carries the policy"
  policy
}

// The states of the claim's row, as the catalogue holds it, read straight from
// the file.
fn claim_rows(state_root: String, token: String) -> List(String) {
  catalogue_rows(
    state_root,
    "SELECT state FROM access_claims WHERE digest = ?",
    [
      sqlight.text(claim.digest(token)),
    ],
  )
}

// The form is a fixed document: two fields, no script of its own, no value from
// the request, under the one policy that lets a form post to this origin. It is
// a navigation, from outside any page or from this origin.
pub fn the_claim_form_is_one_fixed_document_test() {
  fixture(fn(_, port, _) {
    let path = "/ui/claim"
    let open = fn(site) {
      get(port, path, [host(port), #("sec-fetch-site", site)])
    }
    let first = open("none")
    assert first.status == 200
    assert first.body == page.claim_page(None)
    assert string.contains(first.body, "name=\"token\"")
    assert string.contains(first.body, "name=\"name\"")
    assert string.contains(first.body, page.claim_name_hint())
    assert !string.contains(first.body, "<script")
    assert string.contains(policy_header(first), "form-action 'self'")
    assert referrer_policy(first) == Ok("no-referrer")
    assert open("same-origin").body == first.body

    // Another site, another port and a program that says nothing are refused,
    // and so is a host that is not this daemon's.
    assert open("same-site").status == 403
    assert open("cross-site").status == 403
    assert get(port, path, [host(port)]).status == 403
    assert get(port, path, [
        #("host", "evil.example"),
        #("sec-fetch-site", "none"),
      ]).status
      == 403

    // A query on the address is not read: a token in a URL would sit in history.
    assert get(port, path <> "?token=" <> string.repeat("a", 74), [
        host(port),
        #("sec-fetch-site", "none"),
      ]).body
      == first.body
  })
}

// The claim redeems in a browser with no `loom`: the response sets a page and a
// login, the page is an operator `Fresh` home that is the browser of the login,
// the login's row ends in thirty days, the name the person chose is the
// principal's, and the owner's listing shows the claim redeemed and one login.
pub fn a_browser_claim_lands_on_an_operator_fresh_home_with_a_login_test() {
  fixture_with(Signing, fn(ready, port, credential) {
    let session = create_shared_session(ready, "browser-claim", 1300)
    let token = invitation(port, credential, session, "claimant", "observer")
    let before = bootstrap.system_time_ms()
    let answer = redeemed_in_browser(port, token, "  Alex  ")
    let signed = signed_in(answer)
    assert string.contains(policy_header(answer), "form-action 'none'")
    assert signed.max_age <= 2_592_000
    assert signed.max_age >= 2_592_000 - 60

    // The page is a home, fresh, at operator ceiling, and it is the browser of
    // the login the claim bound.
    let fingerprint = string.slice(login.row_digest(id_of(signed.token)), 0, 16)
    assert string.contains(signed.page.page, "/home")
    assert open_page(port, signed.page).status == 200
    let home = home_socket(port, signed.page, [])
    assert home.status == 281
    assert list.key_find(home.headers, "x-page-origin") == Ok("fresh")
    assert list.key_find(home.headers, "x-page-ceiling") == Ok("operator")
    assert list.key_find(home.headers, "x-page-login") == Ok(fingerprint)

    // The login's row records its end, as a login the exchange sets does.
    let assert [row] = string.split(home.body, "\n")
    let assert [listed, issued, resumed, expires, parent] =
      string.split(row, "|")
    assert listed == fingerprint
    let assert Ok(began) = int.parse(issued) as "an instant"
    assert began >= before
    assert resumed == "None"
    assert expires == "Some(" <> int.to_string(began + login.lifetime_ms) <> ")"
    assert parent == "None"

    // The owner's listing shows the name chosen, the claim redeemed and the one
    // login.
    let reply = control(port, credential, "principals.list", [])
    let assert Ok(body) = field(reply, "body") as "a body"
    let assert Ok(json.Array(rows)) = field(body, "principals") as "the rows"
    let assert Ok(claimant) =
      list.find(rows, fn(row) {
        field(row, "principal_id") == Ok(json.String("claimant"))
      })
    assert field(claimant, "name") == Ok(json.String("Alex"))
    assert field(claimant, "logins") == Ok(json.Int(1))
    let assert Ok(credential_state) = field(claimant, "credential")
      as "a credential state"
    assert field(credential_state, "state") == Ok(json.String("active"))
    assert field(credential_state, "fingerprint")
      == Ok(json.String(fingerprint))
    assert field(credential_state, "claimed_at_ms") == Ok(json.Int(began))

    // The bookmark resumes without `loom`, and the claim is spent.
    assert resume_as(port, signed).status == 200
    claim_refused(
      redeemed_in_browser(port, token, "Again"),
      409,
      page.ClaimUsed,
      token,
    )
    assert claim_rows(ready.state_root, token) == ["claimed"]
  })
}

// Each way a claim cannot redeem is a refusal in its own fixed words: a spent
// claim, one bound to a bearer through `/v2/claim`, one the owner replaced, one
// nobody issued, one that has expired, and a name the catalogue will not take,
// which binds nothing and leaves the claim open for another try. None of them
// sets a cookie or repeats the token.
pub fn a_claim_that_cannot_redeem_is_refused_in_fixed_words_test() {
  let run = fn(ready, port, credential, daemon) {
    let session = create_shared_session(ready, "browser-claim-refusals", 1301)

    // Spent: a second redemption of one that bound.
    let spent = invitation(port, credential, session, "spent", "observer")
    assert redeemed_in_browser(port, spent, "").status == 200
    claim_refused(
      redeemed_in_browser(port, spent, ""),
      409,
      page.ClaimUsed,
      spent,
    )

    // Bound to a bearer by the terminal's own route.
    let other = invitation(port, credential, session, "other", "observer")
    let bearer = claim.random_credential()
    let wire = daemon_claim_test.redeem(port, other, claim.digest(bearer))
    assert field(wire, "event") == Ok(json.String("credentials.claim"))

    // The reply precedes the socket's death and the root's DOWN handling.
    // Reacquiring its digest witnesses retirement before the browser asks
    // about the spent claim rather than a still-reserved claim socket.
    let assert Ok(presented) = access.claim_digest(claim.digest(other))
      as "the issued claim digest is valid"
    let assert poll.Answered(permit) =
      poll.until(within: 2000, every: 1, attempt: fn() {
        case root.acquire_claim(daemon, presented, within: 1000) {
          Ok(permit) -> poll.Done(permit)
          Error(refusal) -> {
            let assert root.ClaimInFlight = refusal
              as "only the retiring claim socket can delay the custody witness"
            poll.Retry
          }
        }
      })
      as "the terminal claim socket releases its allocation"
    root.release(daemon, permit)
    let assert Ok(_) = root.ready(daemon, within: 1000)
      as "the root processes the witness release before the browser request"
    claim_refused(
      redeemed_in_browser(port, other, ""),
      409,
      page.ClaimUsed,
      other,
    )

    // Void: the owner rotated the member, which ends its open claim. One that
    // was never issued is the same words.
    let voided = invitation(port, credential, session, "voided", "observer")
    let rotated =
      control(port, credential, "credentials.rotate", [
        #("principal_id", json.String("voided")),
      ])
    assert field(rotated, "event") == Ok(json.String("credentials.rotate"))
    claim_refused(
      redeemed_in_browser(port, voided, ""),
      404,
      page.ClaimUnknown,
      voided,
    )
    let never = claim.mint_token(token.production_entropy())
    claim_refused(
      redeemed_in_browser(port, never, ""),
      404,
      page.ClaimUnknown,
      never,
    )

    // Expired: the claim's time ran out before it was used.
    let late = invitation(port, credential, session, "late", "observer")
    let assert Ok(db) = sqlight.open(ready.state_root <> "/catalogue.db")
      as "the catalogue opens"
    assert sqlight.exec(
        "UPDATE access_claims SET expires_at_ms = 1 WHERE digest = '"
          <> claim.digest(late)
          <> "'",
        on: db,
      )
      == Ok(Nil)
    assert sqlight.close(db) == Ok(Nil)
    claim_refused(
      redeemed_in_browser(port, late, ""),
      410,
      page.ClaimExpired,
      late,
    )

    // A name the catalogue refuses binds nothing and leaves the claim open, so
    // another name redeems it.
    let named = invitation(port, credential, session, "named", "observer")
    claim_refused(
      redeemed_in_browser(port, named, string.repeat("n", 257)),
      400,
      page.NameRefused,
      named,
    )
    claim_refused(
      redeemed_in_browser(port, named, "  "),
      400,
      page.NameRefused,
      named,
    )
    claim_refused(
      redeemed_in_browser(port, named, "a\u{1}b"),
      400,
      page.NameRefused,
      named,
    )
    assert claim_rows(ready.state_root, named) == ["open"]
    assert redeemed_in_browser(port, named, "Second try").status == 200
    assert claim_rows(ready.state_root, named) == ["claimed"]
  }
  fixture_lasting_with_root(Stubbed, ui_sessions.session_ms, run)
}

// A cross-site post is refused before the claim is touched, and so is every
// request that does not declare itself this origin's own form: the claim is
// still open afterwards and redeems from the form. A bearer, a login and any
// other value that is not a claim token are refused before the registry does
// any work.
pub fn a_cross_site_claim_and_a_value_that_is_no_claim_ask_nothing_test() {
  fixture(fn(ready, port, credential) {
    let session = create_shared_session(ready, "browser-claim-senders", 1302)
    let token = invitation(port, credential, session, "careful", "observer")
    let body = claim_form(token, "Sam")
    let sent_from = fn(site) {
      claim_post(port, body, [#("sec-fetch-site", site)]).status
    }
    assert sent_from("same-site") == 403
    assert sent_from("cross-site") == 403
    assert sent_from("none") == 403
    assert send_request(
        port,
        "POST",
        "/ui/claim",
        [
          host(port),
          #("content-type", "application/x-www-form-urlencoded"),
          #("content-length", int.to_string(string.byte_size(body))),
        ],
        body,
      ).status
      == 403
    assert claim_post(port, body, [#("host", "evil.example")]).status == 403
    assert claim_rows(ready.state_root, token) == ["open"]

    // The form is a small URL-encoded body of the fields and no others.
    let post = fn(headers, text) { claim_post(port, text, headers).status }
    assert post([#("content-type", "text/plain")], body) == 400
    assert send_request(
        port,
        "POST",
        "/ui/claim",
        [
          host(port),
          #("sec-fetch-site", "same-origin"),
          #("content-type", "application/x-www-form-urlencoded"),
        ],
        body,
      ).status
      == 400
    assert post([], claim_form(token, string.repeat("a", 1100))) == 400
    assert post([], body <> "&other=1") == 400
    assert post([], "token=" <> token <> "&token=" <> token) == 400
    assert post([], "name=Sam") == 400
    assert claim_rows(ready.state_root, token) == ["open"]

    // Not a claim: a bearer, the owner's credential, a login, a claim with a
    // capital or too few hex characters, the claim's prefix alone. Each is the
    // notice for a value that is not a claim, with the registry untouched.
    let registry = manager.pid(ready.registry)
    let before = reductions_of(registry)
    let tail = string.drop_start(token, string.length("loomclaim_"))
    list.each(
      [
        credential,
        claim.random_credential(),
        sha256_text(token),
        "loomb1:" <> tail,
        "loomclaim_" <> string.uppercase(tail),
        "loomclaim_" <> string.drop_end(tail, 1),
        token <> "0",
        "loomclaim_",
        "",
      ],
      fn(typed) {
        claim_refused(
          redeemed_in_browser(port, typed, "Sam"),
          400,
          page.NotAClaim,
          typed,
        )
      },
    )
    assert reductions_of(registry) == before

    // A genuine claim is looked up, which the registry's work shows, and the
    // surrounding spaces a paste carries are not part of it.
    let signed =
      signed_in(claim_post(port, claim_form(" " <> token <> "\n", "Sam"), []))
    assert string.length(signed.token) > 0
    assert reductions_of(registry) > before
    assert claim_rows(ready.state_root, token) == ["claimed"]
  })
}

// The claim token, the login's three secrets and the page's are in no file
// under the state root and in no log line: the catalogue holds the claim's and
// the login's digests, and the owner's bearer is in `owner.token` only.
pub fn the_browser_claim_keeps_only_digests_under_the_state_root_test() {
  fixture(fn(ready, port, credential) {
    let session = create_shared_session(ready, "browser-claim-scan", 1303)
    let token = invitation(port, credential, session, "scanned", "observer")
    log_capture_start()
    let signed = signed_in(redeemed_in_browser(port, token, "Quinn"))
    claim_refused(
      redeemed_in_browser(port, token, "Quinn"),
      409,
      page.ClaimUsed,
      token,
    )
    let lines = log_capture_stop()
    let secrets = [
      token,
      signed.token,
      signed.nonce,
      signed.key,
      id_of(signed.token),
      signed.page.cookie,
      signed.page.nonce,
    ]

    // The log says a login was issued for a claim, by fingerprint.
    let joined = string.join(lines, "\n")
    list.each(secrets, fn(secret) {
      assert !string.contains(joined, secret)
    })
    assert string.contains(joined, "daemon.login_issued")
    assert string.contains(
      joined,
      string.slice(login.row_digest(id_of(signed.token)), 0, 16),
    )

    // No file under the state root holds one either. The scan has to reach the
    // catalogue, where the digests are, or it would pass over an empty list.
    let assert Ok(files) = simplifile.get_files(ready.state_root)
      as "the state root is readable"
    assert list.any(files, fn(file) { string.ends_with(file, "/catalogue.db") })
    list.each(files, fn(file) {
      let assert Ok(bytes) = simplifile.read_bits(file) as "a state file reads"
      list.each(secrets, fn(secret) {
        assert !holds(bytes, bit_array.from_string(secret))
      })
    })

    // The digests are there: the claim's, bound, and the login row's.
    assert claim_rows(ready.state_root, token) == ["claimed"]
    assert catalogue_rows(
        ready.state_root,
        "SELECT kind FROM access_credentials WHERE digest = ?",
        [sqlight.text(login.row_digest(id_of(signed.token)))],
      )
      == ["browser"]
  })
}

// Two browsers posting one claim at once redeem it once: the claim is reserved
// for the one in flight, and the other is refused either as busy (the first still
// holds the reservation) or as used (it had already finished). Never two logins
// for one claim, and the catalogue holds one.
pub fn two_posts_of_one_claim_redeem_it_once_test() {
  fixture(fn(ready, port, credential) {
    let session = create_shared_session(ready, "browser-claim-race", 1304)
    let token = invitation(port, credential, session, "racer", "observer")
    let answers = process.new_subject()
    let post = fn(name) {
      process.spawn(fn() {
        process.send(answers, redeemed_in_browser(port, token, name).status)
      })
    }
    let _ = post("One")
    let _ = post("Two")
    let assert Ok(first) = process.receive(answers, 10_000)
      as "the first post answers"
    let assert Ok(second) = process.receive(answers, 10_000)
      as "the second post answers"
    assert list.sort([first, second], int.compare) == [200, 409]
    assert claim_rows(ready.state_root, token) == ["claimed"]
    assert catalogue_rows(
        ready.state_root,
        "SELECT CAST(COUNT(*) AS TEXT) FROM access_credentials WHERE principal_id = 'racer'",
        [],
      )
      == ["1"]
  })
}

// --- stopping, archiving and deleting from the home (protocol-change/065) ----

// One action asked of the registry as the page's standing, in the open page's
// daemon lifetime.
fn manage(
  ready: root.Ready(String),
  standing: ui_socket.Standing(String),
  action: actions.Action,
  target: String,
) -> actions.Answer {
  ui_socket.manage_for(
    standing,
    page_open,
    ready.epoch,
    ready.sessions_directory,
    server.no_moves(),
    action,
    target,
  )
}

// A stop ends the process and answers once the registry holds the session saved,
// so the page's next read does not list it as running.
pub fn an_owners_home_stops_a_running_session_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "manage-stop", 1201)
    let owner = owner_standing(ready, credential, access.Operator)
    assert !is_saved(ready, session)
    assert manage(ready, owner, actions.Stop, session)
      == actions.Done(actions.Stop)
    assert is_saved(ready, session)

    // Stopping a session that is already saved is a stop that was made.
    assert manage(ready, owner, actions.Stop, session)
      == actions.Done(actions.Stop)
  })
}

// The sidebar's action on a running row is the stop and the archive as one
// request: the session ends, is held saved, and is hidden from the owner's list,
// all from the one answer.
pub fn an_owners_page_stops_and_archives_a_running_session_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "manage-stop-archive", 1205)
    let owner = owner_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    assert !is_saved(ready, session)
    assert manage(ready, owner, actions.StopArchive, session)
      == actions.Done(actions.StopArchive)
    assert session_count(ready, credential) == before - 1

    // A session that is already saved is archived all the same, so a row that
    // stopped between the page's list and the press is not an error.
    let saved_already = create_session(ready, "manage-saved-archive", 1206)
    saved(ready, saved_already)
    let listed = session_count(ready, credential)
    assert manage(ready, owner, actions.StopArchive, saved_already)
      == actions.Done(actions.StopArchive)
    assert session_count(ready, credential) == listed - 1
  })
}

// An archive and a delete refuse a session a process still holds, in the
// reason's words for it, and change nothing. Once the session is stopped an
// archive hides it from the owner's list and a delete removes it.
pub fn an_owners_home_archives_and_deletes_only_a_stopped_session_test() {
  fixture(fn(ready, _, credential) {
    let kept = create_session(ready, "manage-kept", 1202)
    let doomed = create_session(ready, "manage-doomed", 1203)
    let owner = owner_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)

    // Running: both are refused and the sessions are still listed.
    assert manage(ready, owner, actions.Archive, kept)
      == actions.Declined(actions.Running)
    assert manage(ready, owner, actions.Delete, doomed)
      == actions.Declined(actions.Running)
    assert session_count(ready, credential) == before

    // Saved: the archive hides one, and the delete removes the other.
    saved(ready, kept)
    saved(ready, doomed)
    assert manage(ready, owner, actions.Archive, kept)
      == actions.Done(actions.Archive)
    assert session_count(ready, credential) == before - 1
    assert manage(ready, owner, actions.Delete, doomed)
      == actions.Done(actions.Delete)
    assert session_count(ready, credential) == before - 2
    assert case manager.get(ready.registry, doomed) {
      Error(_) -> True
      Ok(_) -> False
    }
  })
}

// Each refusal changes nothing and is the owner-only words: a member, a home a
// bookmark resumed, a page minted to read, a page that has ended, a stale
// epoch, a principal the page was not admitted for, and a forged or unknown
// identity.
pub fn a_home_action_refuses_and_changes_nothing_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "manage-held", 1204)
    let _ = member(ready, "ui-manager", session, access.Operator)
    let owner = owner_standing(ready, credential, access.Operator)
    let #(member_standing, _) =
      standing_of(ready, "ui-manager", access.Operator)
    let refused = actions.Declined(actions.NotOwner)
    let asked = process.new_subject()
    let moves = recording_moves(asked, session)
    let ask = fn(standing, open, epoch, action, target) {
      ui_socket.manage_for(
        standing,
        open,
        epoch,
        ready.sessions_directory,
        moves,
        action,
        target,
      )
    }

    list.each(
      [
        actions.Stop,
        actions.Archive,
        actions.Delete,
        actions.StopArchive,
        actions.Destinations,
        actions.Move("bravo"),
      ],
      fn(action) {
        assert ask(member_standing, page_open, ready.epoch, action, session)
          == refused
        assert ask(
            ui_socket.Standing(..owner, origin: ui_sessions.Resumed),
            page_open,
            ready.epoch,
            action,
            session,
          )
          == refused
        assert ask(
            ui_socket.Standing(..owner, reach: ui_sessions.OneSession),
            page_open,
            ready.epoch,
            action,
            session,
          )
          == refused
        assert ask(
            ui_socket.Standing(..owner, ceiling: access.Observer),
            page_open,
            ready.epoch,
            action,
            session,
          )
          == refused
        assert ask(owner, fn() { Error(Nil) }, ready.epoch, action, session)
          == refused
        assert ask(
            ui_socket.Standing(..owner, principal: "someone-else"),
            page_open,
            ready.epoch,
            action,
            session,
          )
          == refused
        list.each(
          ["not a session", "", "01900000-0000-7000-8000-000000000000"],
          fn(target) {
            assert ask(owner, page_open, ready.epoch, action, target) == refused
          },
        )
      },
    )

    // A stale epoch reaches the registry, which refuses an archive or a delete
    // in the same words.
    saved(ready, session)
    assert ask(owner, page_open, "an-earlier-epoch", actions.Archive, session)
      == refused
    assert ask(owner, page_open, "an-earlier-epoch", actions.Delete, session)
      == refused
    assert is_saved(ready, session)
    assert session_count(ready, credential) >= 1

    // Only the owner's presses for a canonical identity reach the daemon's
    // moves: the member's, the resumed home's, the read-only page's and the
    // other principal's did not, and the one identity no session holds was
    // answered by the daemon as not the owner's.
    only_unheld_reached(asked)
  })
}

// A subject that is told each time the moves are reached, and answers as if
// every session could go to `bravo`.
fn missing() -> Result(a, server.MoveRefusal) {
  Error(server.Unreadable(manager.Catalogue(catalogue.Missing)))
}

fn only_unheld_reached(asked: process.Subject(String)) -> Nil {
  case process.receive(asked, 0) {
    Ok(words) -> {
      assert string.contains(words, "01900000-0000-7000-8000-000000000000")
      only_unheld_reached(asked)
    }
    Error(Nil) -> Nil
  }
}

fn recording_moves(
  asked: process.Subject(String),
  held: String,
) -> server.Moves {
  server.Moves(
    candidates: fn(session) {
      process.send(asked, "candidates " <> session)
      case session == held {
        True ->
          Ok([move_candidates.Candidate("bravo", move_candidates.Eligible)])
        False -> missing()
      }
    },
    begin: fn(_epoch, session, to) {
      process.send(asked, "begin " <> session <> " " <> to)
      case session == held {
        True -> Ok(server.MoveBegun(op: "op-1", to:))
        False -> missing()
      }
    },
  )
}

fn no_abandon(_session: String) -> Result(String, server.MoveRefusal) {
  Error(server.NotAMember)
}

// Move on a fresh owner's home reads the candidates and then asks the daemon's
// own move, each as the page's standing, and a move the daemon refuses is the
// page's fixed words for it. Nothing here needs a second orchestrator: the
// daemon's moves are the ones the test supplies.
pub fn an_owners_home_reads_candidates_and_moves_a_session_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "manage-move", 1207)
    let owner = owner_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let moves = recording_moves(asked, session)
    let move = fn(action) {
      ui_socket.manage_for(
        owner,
        page_open,
        ready.epoch,
        ready.sessions_directory,
        moves,
        action,
        session,
      )
    }
    assert move(actions.Destinations)
      == actions.Heard([
        move_candidates.Candidate("bravo", move_candidates.Eligible),
      ])
    assert move(actions.Move("bravo")) == actions.Done(actions.Move("bravo"))
    assert process.receive(asked, 0) == Ok("candidates " <> session)
    assert process.receive(asked, 0) == Ok("begin " <> session <> " bravo")

    let refusing =
      server.Moves(
        candidates: fn(_) {
          Error(server.Declined(manager.AdminNotMovable("no executor")))
        },
        begin: fn(_, _, _) { Error(server.UnknownDestination) },
      )
    let refused = fn(action) {
      ui_socket.manage_for(
        owner,
        page_open,
        ready.epoch,
        ready.sessions_directory,
        refusing,
        action,
        session,
      )
    }
    assert refused(actions.Destinations) == actions.Declined(actions.NotMovable)
    assert refused(actions.Move("ghost"))
      == actions.Declined(actions.NotMovable)
  })
}

// Abandon is the admin page's change: the owner's standing reaches the daemon's
// abandon, a daemon that is not a directory member says so in its own reason,
// a move that ended says that, and a forged identity is not a session.
pub fn an_owners_admin_page_abandons_a_move_only_on_a_member_test() {
  fixture_with(Granting, fn(ready, _, credential) {
    let owner = owner_standing(ready, credential, access.Operator)
    let #(_, tickets) = standing_of(ready, "unused", access.Operator)
    let session = create_session(ready, "abandon-move", 1208)
    let abandon = fn(abandoned, target) {
      ui_socket.admin_for(
        owner,
        tickets,
        page_open,
        ready.epoch,
        ready.state_root,
        Ok("ws://127.0.0.1:1/v2/control"),
        abandoned,
        grants.AbandonMove(target),
      )
    }
    assert abandon(fn(_) { Ok("op-1") }, session) == grants.Changed
    assert abandon(no_abandon, session) == grants.Declined(grants.NotMember)
    assert abandon(fn(_) { Error(server.NotMoving) }, session)
      == grants.Declined(grants.NotMoving)
    assert abandon(fn(_) { Ok("op-1") }, "not a session")
      == grants.Declined(grants.NotFound)
  })
}

// The request runs in a task of its own and the answer is handed to the function
// the page's runtime gave, from that task, whatever it is.
pub fn the_home_action_runs_in_a_task_and_delivers_its_answer_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "manage-task", 1205)
    let owner = owner_standing(ready, credential, access.Operator)
    let answered = process.new_subject()
    ui_socket.manage_task(
      owner,
      page_open,
      ready.epoch,
      ready.sessions_directory,
      server.no_moves(),
      actions.Stop,
      session,
      fn(answer) { process.send(answered, #(process.self(), answer)) },
    )
    let assert Ok(#(pid, answer)) = process.receive(answered, 10_000)
      as "the task answers"
    assert answer == actions.Done(actions.Stop)
    assert pid != process.self()
    assert is_saved(ready, session)

    ui_socket.manage_task(
      owner,
      page_open,
      ready.epoch,
      ready.sessions_directory,
      server.no_moves(),
      actions.Delete,
      "not a session",
      fn(answer) { process.send(answered, #(process.self(), answer)) },
    )
    let assert Ok(#(_, refusal)) = process.receive(answered, 10_000)
      as "the task answers a refusal"
    assert refusal == actions.Declined(actions.NotOwner)
  })
}

// `principals.rename` (protocol-change/065, the tenth pull request): a member
// omits the principal and renames itself, naming itself is the same, a member
// naming another is `forbidden`, and the owner may name any member and itself.
// The reply carries the name as stored, trimmed, and the owner's listing shows
// it at once.
pub fn principals_rename_follows_who_may_name_whom_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "rename-control", 1401)
    let mira = member(ready, "rename-mira", session, access.Operator)
    let _ = member(ready, "rename-noor", session, access.Operator)
    let renamed = fn(reply, id, name) {
      assert field(reply, "event") == Ok(json.String("principals.rename"))
      let assert Ok(body) = field(reply, "body") as "a body"
      assert field(body, "principal_id") == Ok(json.String(id))
      assert field(body, "name") == Ok(json.String(name))
    }
    let refused = fn(reply, code) {
      assert field(reply, "event") == Ok(json.String("error"))
      let assert Ok(body) = field(reply, "body") as "a body"
      assert field(body, "code") == Ok(json.String(code))
    }
    let named = fn(id) {
      let listed = control(port, credential, "principals.list", [])
      let assert Ok(body) = field(listed, "body") as "a body"
      let assert Ok(json.Array(rows)) = field(body, "principals") as "rows"
      let assert Ok(row) =
        list.find(rows, fn(row) {
          field(row, "principal_id") == Ok(json.String(id))
        })
        as "the principal is listed"
      field(row, "name")
    }

    // A member renames itself, with or without naming itself, and the name is
    // trimmed.
    renamed(
      control(port, mira, "principals.rename", [
        #("name", json.String("  Mira  ")),
      ]),
      "rename-mira",
      "Mira",
    )
    assert named("rename-mira") == Ok(json.String("Mira"))
    renamed(
      control(port, mira, "principals.rename", [
        #("principal_id", json.String("rename-mira")),
        #("name", json.String("Mira K")),
      ]),
      "rename-mira",
      "Mira K",
    )

    // A member naming another, or the owner, is forbidden and changes nothing.
    refused(
      control(port, mira, "principals.rename", [
        #("principal_id", json.String("rename-noor")),
        #("name", json.String("Taken")),
      ]),
      "forbidden",
    )
    refused(
      control(port, mira, "principals.rename", [
        #("principal_id", json.String(ready.owner.id)),
        #("name", json.String("Taken")),
      ]),
      "forbidden",
    )
    assert named("rename-noor") == Ok(json.String("rename-noor"))

    // The owner names a member, and itself with or without naming itself.
    renamed(
      control(port, credential, "principals.rename", [
        #("principal_id", json.String("rename-noor")),
        #("name", json.String("Noor")),
      ]),
      "rename-noor",
      "Noor",
    )
    assert named("rename-noor") == Ok(json.String("Noor"))
    renamed(
      control(port, credential, "principals.rename", [
        #("name", json.String("Olive")),
      ]),
      ready.owner.id,
      "Olive",
    )
    renamed(
      control(port, credential, "principals.rename", [
        #("principal_id", json.String(ready.owner.id)),
        #("name", json.String("Olive O")),
      ]),
      ready.owner.id,
      "Olive O",
    )
    assert named(ready.owner.id) == Ok(json.String("Olive O"))

    // A principal the catalogue does not hold is not found.
    refused(
      control(port, credential, "principals.rename", [
        #("principal_id", json.String("nobody-here")),
        #("name", json.String("Ghost")),
      ]),
      "not_found",
    )
  })
}

// A name the claim-time rule refuses is `invalid_name` and stores nothing:
// blank, control, zero-width and direction-changing characters and more than 256
// bytes. A malformed request is `bad_request`, and a stale epoch is
// `stale_epoch`, before the name is judged.
pub fn principals_rename_refuses_names_by_the_claim_rule_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "rename-rule", 1402)
    let ines = member(ready, "rename-ines", session, access.Operator)
    let code_of = fn(reply) {
      assert field(reply, "event") == Ok(json.String("error"))
      let assert Ok(body) = field(reply, "body") as "a body"
      let assert Ok(json.String(code)) = field(body, "code") as "a code"
      code
    }
    list.each(
      [
        "",
        "   ",
        "line\nbreak",
        "bell\u{7}",
        "reversed \u{202E}name",
        "zero\u{200B}width",
        string.repeat("x", 257),
      ],
      fn(name) {
        let reply =
          control(port, ines, "principals.rename", [
            #("name", json.String(name)),
          ])
        assert code_of(reply) == "invalid_name"
      },
    )
    let listed = control(port, credential, "principals.list", [])
    let assert Ok(body) = field(listed, "body") as "a body"
    let assert Ok(json.Array(rows)) = field(body, "principals") as "rows"
    let assert Ok(row) =
      list.find(rows, fn(row) {
        field(row, "principal_id") == Ok(json.String("rename-ines"))
      })
      as "the member is listed"
    assert field(row, "name") == Ok(json.String("rename-ines"))

    // Malformed: no name, a name that is not text, a principal that is not text,
    // and a frame that carries a megabyte of name.
    list.each(
      [
        [],
        [#("name", json.Int(7))],
        [#("name", json.String("Ines")), #("principal_id", json.Int(1))],
        [#("name", json.String(string.repeat("x", 2048)))],
      ],
      fn(fields) {
        assert code_of(control(port, ines, "principals.rename", fields))
          == "bad_request"
      },
    )

    // A stale epoch is refused, whatever the name.
    let #(socket, _) = daemon_server_test.connect(port, ines, "/v2/control")
    let _ = daemon_server_test.frame(socket, within_ms: 1000)
    let stale =
      daemon_server_test.send(
        socket,
        1,
        "principals.rename",
        json.Object([
          #("epoch", json.String("an-earlier-epoch")),
          #("name", json.String("Ines")),
        ]),
        within_ms: 1000,
      )
    let _ = ffi_ws.tcp_close(socket)
    assert code_of(stale) == "stale_epoch"
  })
}

// The home's own rename (protocol-change/065, the tenth pull request): a member
// operator's page and an owner's page rename their own principal through the
// registry, the answer is the name as stored, and `name_read` shows it on the
// next read. The name is trimmed, and a name that is already the page's stores
// the same one.
pub fn a_home_page_renames_its_own_principal_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-self", 1403)
    let _ = member(ready, "rename-self-member", session, access.Operator)
    let #(member_standing, _) =
      standing_of(ready, "rename-self-member", access.Operator)
    let owner = owner_standing(ready, credential, access.Operator)

    assert ui_socket.name_read(member_standing, page_open)
      == Some("rename-self-member")
    assert ui_socket.rename_self_for(
        member_standing,
        page_open,
        ready.epoch,
        "  Mira  ",
      )
      == names.Renamed("Mira")
    assert ui_socket.name_read(member_standing, page_open) == Some("Mira")
    assert ui_socket.rename_self_for(
        member_standing,
        page_open,
        ready.epoch,
        "Mira",
      )
      == names.Renamed("Mira")

    assert ui_socket.rename_self_for(owner, page_open, ready.epoch, "Olive")
      == names.Renamed("Olive")
    assert ui_socket.name_read(owner, page_open) == Some("Olive")
  })
}

// Each refusal stores nothing: a page that ended, a page minted to read, a stale
// epoch and a credential that is not the page's principal are the page's own
// words, and a name that breaks the claim-time rule is the name's.
pub fn a_home_page_rename_refuses_and_stores_nothing_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-self-refused", 1404)
    let _ = member(ready, "rename-self-held", session, access.Operator)
    let #(standing, _) = standing_of(ready, "rename-self-held", access.Operator)
    let rename = fn(standing, open, epoch, name) {
      ui_socket.rename_self_for(standing, open, epoch, name)
    }
    let refused = names.Declined(names.NotAllowed)

    assert rename(standing, fn() { Error(Nil) }, ready.epoch, "late") == refused
    assert rename(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        ready.epoch,
        "watching",
      )
      == refused
    assert rename(standing, page_open, "an-earlier-epoch", "stale") == refused
    assert rename(
        ui_socket.Standing(..standing, principal: "someone-else"),
        page_open,
        ready.epoch,
        "swapped",
      )
      == refused

    list.each(
      [
        "",
        "   ",
        "line\nbreak",
        "bell\u{7}",
        "reversed \u{202E}name",
        "zero\u{200B}width",
        string.repeat("x", 257),
      ],
      fn(name) {
        assert rename(standing, page_open, ready.epoch, name)
          == names.Declined(names.InvalidName)
      },
    )

    // A name that was never read back: the page is open and the credential is
    // the principal's, and nothing above changed it.
    assert ui_socket.name_read(standing, page_open) == Some("rename-self-held")
    assert ui_socket.name_read(standing, fn() { Error(Nil) }) == None
    assert ui_socket.name_read(
        ui_socket.Standing(..standing, principal: "someone-else"),
        page_open,
      )
      == None
    let owner = owner_standing(ready, credential, access.Operator)
    assert ui_socket.name_read(owner, page_open) != None
  })
}

// The admin page's rename (protocol-change/065, the tenth pull request): the
// owner's page renames a member and itself, the answer carries no claim, and it
// costs no allowance: more renames than the allowance holds all succeed. A name
// the rule refuses is `InvalidName` and a principal the catalogue lacks is
// `NotFound`.
pub fn the_admin_page_renames_people_without_spending_the_allowance_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "rename-admin", 1405)
    let _ = member(ready, "rename-admin-member", session, access.Operator)
    let #(member_standing, tickets) =
      standing_of(ready, "rename-admin-member", access.Operator)
    let owner = owner_standing(ready, credential, access.Operator)
    let ask = fn(standing, action) {
      ui_socket.admin_for(
        standing,
        tickets,
        page_open,
        ready.epoch,
        ready.state_root,
        Ok("ws://127.0.0.1:1/v2/control"),
        no_abandon,
        action,
      )
    }

    list.index_map(list.repeat(Nil, ui_sessions.invite_limit + 2), fn(_, index) {
      let number = index + 1
      assert ask(
          owner,
          grants.Rename("rename-admin-member", "Name " <> int.to_string(number)),
        )
        == grants.Changed
    })
    assert ui_socket.name_read(member_standing, page_open) == Some("Name 5")
    assert ask(owner, grants.Rename(ready.owner.id, "  The Owner "))
      == grants.Changed
    assert ui_socket.name_read(owner, page_open) == Some("The Owner")

    assert ask(owner, grants.Rename("rename-admin-member", "line\nbreak"))
      == grants.Declined(grants.InvalidName)
    assert ask(owner, grants.Rename("rename-admin-member", "   "))
      == grants.Declined(grants.InvalidName)
    assert ask(owner, grants.Rename("nobody-here", "Ghost"))
      == grants.Declined(grants.NotFound)
    assert ui_socket.name_read(member_standing, page_open) == Some("Name 5")
  })
}

// The page's socket as the "Make shareable" confirm asks for it.
fn shareable_with(
  port: Int,
  entered: Entered,
  more: List(#(String, String)),
) -> Answer {
  shareable_within(port, entered, more, 1000)
}

// Only the running-session proof waits for the synchronous stop/isolate/resume
// result. Refusals, detached admission and idempotent asks keep the short probe.
fn shareable_within(
  port: Int,
  entered: Entered,
  more: List(#(String, String)),
  within_ms: Int,
) -> Answer {
  send_request_within(
    port,
    "GET",
    entered.page <> "/ws?csrf-token=" <> entered.nonce,
    [
      host(port),
      #("cookie", "loom_ui=" <> entered.cookie),
      #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      #("x-shareable", "1"),
      ..more
    ],
    "",
    within_ms,
  )
}

// The scope the catalogue holds for a session.
fn scope_in(state_root: String, session: String) -> List(String) {
  catalogue_rows(
    state_root,
    "SELECT d.scope FROM catalogue_domains d JOIN catalogue_domain_sessions s ON s.domain_id = d.domain_id WHERE s.session_id = ?",
    [sqlight.text(session)],
  )
}

// Whether the registry holds a process for the session.
fn running_now(ready: root.Ready(String), session: String) -> Bool {
  result.is_ok(manager.resolve(ready.registry, session))
}

// Only an owner's operator page is handed the capability: an owner who asked for
// an observer's page, a member operator and a member observer get none.
pub fn only_an_owners_operator_page_is_offered_make_shareable_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_session(ready, "shareable-offer", 1501)
    let operator = member(ready, "shareable-op", session, access.Operator)
    let watcher = member(ready, "shareable-watch", session, access.Observer)

    let owner_watching = enter(port, link(port, credential, session))
    assert shareable_with(port, owner_watching, []).status == 295
    let operating = enter(port, operate(port, operator, session))
    assert shareable_with(port, operating, []).status == 294
    let watching = enter(port, operate(port, watcher, session))
    assert shareable_with(port, watching, []).status == 295

    // None of them touched the session.
    assert scope_in(ready.state_root, session) == ["workspace_private"]
    assert running_now(ready, session)
  })
}

// The daemon refuses again if the capability reached a page it was not meant
// for, by the principal and the page's own standing and never by the page: a
// member operator, an owner's read-only page and a page that has ended each get
// `NotOwner`, and the session is neither stopped nor changed.
pub fn the_daemon_refuses_a_forced_make_shareable_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_session(ready, "shareable-forced", 1502)
    let operator =
      member(ready, "shareable-forced-op", session, access.Operator)
    let force = [#("x-invite-force", "1")]

    let operating = enter(port, operate(port, operator, session))
    let refused = shareable_with(port, operating, force)
    assert refused.status == 297
    assert refused.body == "NotOwner"

    let owner_watching = enter(port, link(port, credential, session))
    assert shareable_with(port, owner_watching, force).body == "NotOwner"

    let owning = enter(port, operate(port, credential, session))
    let ended = [#("x-switch-ended", "1"), ..force]
    assert shareable_with(port, owning, ended).body == "NotOwner"

    assert scope_in(ready.state_root, session) == ["workspace_private"]
    assert running_now(ready, session)
  })
}

// The whole task against the real registry: a running private session is stopped,
// isolated and resumed, the owner's invitation into it was refused before and is
// made after, and asking again changes nothing.
pub fn an_owner_makes_a_running_private_session_shareable_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    // The existing slow assembly makes resume take longer than the ordinary
    // one-second HTTP probe.
    let session = create_session(ready, "slow-shareable-run", 1503)
    let page = enter(port, operate(port, credential, session))
    assert invite(port, page, "observer").body == "NotIsolated"
    assert scope_in(ready.state_root, session) == ["workspace_private"]

    // The reply follows completion, within the unchanged whole-body deadline.
    let answer = shareable_within(port, page, [], fixture_body_ms)
    assert answer.status == 296
    assert scope_in(ready.state_root, session) == ["session_only"]

    // The session was started again, so the page's next request finds it.
    let assert poll.Answered(Nil) =
      poll.until(within: 5000, every: 10, attempt: fn() {
        case running_now(ready, session) {
          True -> poll.Done(Nil)
          False -> poll.Retry
        }
      })
    let again = enter(port, operate(port, credential, session))
    assert invite(port, again, "observer").status == 292
    assert shareable_with(port, again, []).status == 296
  })
}

// A page that a bookmark opened mints no access: the owner's operator page gets
// neither capability, and a press forced from it is refused as `NotOwner`
// before the session is stopped or an invitation is made. The session is still
// running, still private, and nobody was invited.
pub fn a_bookmarks_page_may_not_mint_access_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_session(ready, "bookmark-mint", 1504)
    let page = enter(port, operate(port, credential, session))
    let bookmark = [#("x-origin-resumed", "1")]
    let force = [#("x-invite-force", "1"), ..bookmark]

    assert shareable_with(port, page, bookmark).status == 294
    assert invite_with(port, page, "observer", bookmark).status == 294

    let refused = shareable_with(port, page, force)
    assert refused.status == 297
    assert refused.body == "NotOwner"
    let refused = invite_with(port, page, "observer", force)
    assert refused.status == 293
    assert refused.body == "NotOwner"

    assert scope_in(ready.state_root, session) == ["workspace_private"]
    assert running_now(ready, session)
    assert members(ready.state_root) == []
  })
}

// The property the design rests on: the task outlives the request that began it.
// The stub answers at once and its process goes, and the session still ends up
// session-only and running again, which a task linked to that process could not
// do once the stop had ended the page.
pub fn the_task_outlives_the_page_that_asked_for_it_test() {
  fixture_with(Inviting, fn(ready, port, credential) {
    let session = create_session(ready, "task-outlives", 1505)
    let page = enter(port, operate(port, credential, session))
    let started = shareable_with(port, page, [#("x-shareable-task", "1")])
    assert started.status == 298

    let assert poll.Answered(Nil) =
      poll.until(within: 10_000, every: 20, attempt: fn() {
        case
          scope_in(ready.state_root, session) == ["session_only"]
          && running_now(ready, session)
        {
          True -> poll.Done(Nil)
          False -> poll.Retry
        }
      })
      as "the session becomes session-only and runs again"
    Nil
  })
}

// The profile a page chose reaches the creation unchanged, and the default
// roles are no profile at all: the daemon's registry stores what this hands it.
pub fn a_page_creation_carries_the_chosen_profile_to_the_registry_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "profile-known", 1108)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    let attempt = fn(roles) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        roles,
        within: 2000,
      )
    }
    let _ = attempt(creations.Roles(Some("deepseek"), None))
    let assert Ok(named) = process.receive(asked, 0)
    assert named.profile == Some("deepseek")
    assert named.model == None
    let _ = attempt(creations.default_roles)
    let assert Ok(plain) = process.receive(asked, 0)
    assert plain.profile == None
    assert plain.model == None
  })
}

// The model a page chose reaches the creation beside the profile, and each is
// independent: the registry stores both when both were chosen and either alone.
pub fn a_page_creation_carries_the_chosen_model_to_the_registry_test() {
  fixture(fn(ready, _, credential) {
    let existing = create_session(ready, "model-known", 1110)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let create = counting_create(ready, existing, asked)
    let attempt = fn(roles) {
      ui_socket.create_for(
        standing,
        tickets,
        page_open,
        create,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        roles,
        within: 2000,
      )
    }
    let _ = attempt(creations.Roles(None, Some("fast")))
    let assert Ok(pinned) = process.receive(asked, 0)
    assert pinned.model == Some("fast")
    assert pinned.profile == None
    let _ = attempt(creations.Roles(Some("deepseek"), Some("fast")))
    let assert Ok(both) = process.receive(asked, 0)
    assert both.model == Some("fast")
    assert both.profile == Some("deepseek")
  })
}

// The registry's refusal of a model its configuration does not define reaches
// the page as the model's own fixed words, not as a general failure.
pub fn an_unknown_model_is_declined_in_its_own_words_test() {
  fixture(fn(ready, _, credential) {
    let _existing = create_session(ready, "model-unknown", 1111)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let refuse = fn(_, _, _) { Error("unknown_model") }
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        refuse,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        creations.Roles(None, Some("nope")),
        within: 2000,
      )
      == creations.Declined(creations.UnknownModel)
  })
}

// The registry's refusal of a profile its configuration does not define reaches
// the page as the profile's own fixed words, not as a general failure.
pub fn an_unknown_profile_is_declined_in_its_own_words_test() {
  fixture(fn(ready, _, credential) {
    let _existing = create_session(ready, "profile-unknown", 1109)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let refuse = fn(_, _, _) { Error("unknown_profile") }
    assert ui_socket.create_for(
        standing,
        tickets,
        page_open,
        refuse,
        no_release,
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "x",
        creations.Private,
        creations.Roles(Some("nope"), None),
        within: 2000,
      )
      == creations.Declined(creations.UnknownProfile)
  })
}

// --- peer links from a page (protocol-change/077) ----------------------------

// A directory that resolves no session, so a request that passes the daemon's
// authority checks is refused at the first resolution with the fixed words for
// an unavailable read, and any refusal before that is the owner-only words.
fn unreachable_directory() -> peers.Directory {
  peers.Directory(
    resolve: fn(_) { Error(peer_mail.Refused("not resident")) },
    describe: fn(_) { Error("not resident") },
  )
}

// The authority is re-derived at each request: a member of the very session, a
// page that has ended, one minted to read and a principal the page was not
// admitted as are all refused as the owner-only words before the request is
// looked at, and only the owner's open operating page reaches it.
pub fn a_page_peer_request_is_refused_unless_the_owner_still_asks_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "peers-held", 1121)
    let _ = member(ready, "ui-peer-member", session, access.Operator)
    let owner = owner_standing(ready, credential, access.Operator)
    let #(member_standing, _) =
      standing_of(ready, "ui-peer-member", access.Operator)
    let directory = unreachable_directory()
    let ask = fn(standing, open) {
      ui_socket.peer_links_for(
        standing,
        open,
        directory,
        session,
        peer_links.Read("main"),
      )
    }
    let refused = peer_links.Declined(peer_links.NotOwner)
    assert ask(member_standing, page_open) == refused
    assert ask(owner, fn() { Error(Nil) }) == refused
    assert ask(ui_socket.Standing(..owner, ceiling: access.Observer), page_open)
      == refused
    assert ask(
        ui_socket.Standing(..owner, principal: "someone-else"),
        page_open,
      )
      == refused

    // The owner's open page passes every check and stops at the directory.
    assert ask(owner, page_open) == peer_links.Declined(peer_links.Unavailable)
  })
}

// A link names its other session and strand as text, and each is judged again
// by the daemon: an identity that is not a session's, the page's own session
// and a strand that is blank are refused with their own words, and nothing is
// resolved for any of them.
pub fn a_page_link_judges_what_the_request_names_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "peers-judged", 1122)
    let other = create_session(ready, "peers-other", 1123)
    let owner = owner_standing(ready, credential, access.Operator)
    let link = fn(target_session, target) {
      ui_socket.peer_links_for(
        owner,
        page_open,
        unreachable_directory(),
        session,
        peer_links.Link(
          "main",
          target_session,
          target,
          peer_links.BusyOnly,
          peer_links.OneWay,
        ),
      )
    }
    assert link(session, "main") == peer_links.Declined(peer_links.SameSession)
    assert link(other, "") == peer_links.Declined(peer_links.InvalidStrand)
    assert link(other, string.repeat("x", 129))
      == peer_links.Declined(peer_links.InvalidStrand)
    assert link("not a session", "main")
      == peer_links.Declined(peer_links.NotRunning)

    // A session that is not resident is not opened for the link.
    assert link(other, "main") == peer_links.Declined(peer_links.NotRunning)
  })
}

// The request runs in a task of its own and the answer is handed to the
// function the page's runtime gave, from that task.
pub fn the_peer_request_runs_in_a_task_and_delivers_its_answer_test() {
  fixture(fn(ready, _, credential) {
    let session = create_session(ready, "peers-task", 1124)
    let owner = owner_standing(ready, credential, access.Operator)
    let answered = process.new_subject()
    ui_socket.peer_links_task(
      owner,
      page_open,
      unreachable_directory(),
      session,
      peer_links.Read("main"),
      fn(answer) { process.send(answered, #(process.self(), answer)) },
    )
    let assert Ok(#(from, answer)) = process.receive(answered, 5000)
      as "the task answers"
    assert from != process.self()
    assert answer == peer_links.Declined(peer_links.Unavailable)
  })
}

// --- default peer links' eligibility (protocol-change/077) -------------------

// A session with a member is not one the owner holds alone, and one with none is. The registry answers from one query of
// the membership table, in session-ID order.
pub fn a_session_with_a_member_is_not_unshared_test() {
  fixture(fn(ready, _, _) {
    let alone = create_session(ready, "peers-alone", 1131)
    let shared = create_session(ready, "peers-shared", 1132)
    let _ = member(ready, "ui-peer-operator", shared, access.Operator)
    let listed = manager.unshared_sessions(ready.registry)
    assert list.contains(listed, alone)
    assert !list.contains(listed, shared)
    assert list.sort(listed, string.compare) == listed
  })
}

// Explicit result reads go through a real HTTP listener and the same page grant
// as images. Their fixture reader supplies immutable bytes, never HTML.
fn result_read(port: Int, page: Entered, suffix: String) -> Answer {
  get(
    port,
    page.page
      <> "/result/"
      <> ids.entry_id_to_string(ui_result_test.result_id())
      <> "/"
      <> suffix,
    [
      host(port),
      #("sec-fetch-site", "same-origin"),
      #("cookie", "loom_ui=" <> page.cookie),
    ],
  )
}

pub fn large_results_page_and_download_through_the_authenticated_router_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "results", 951)
    let early = enter(port, operate(port, credential, session))
    assert result_read(port, early, "page/0").status == 200
    let page = opened(port, link(port, credential, session))
    let answer = result_read(port, page, "page/0")
    assert answer.status == 200
    assert bit_array.byte_size(answer.raw) < 35_000
    assert !string.contains(answer.body, "<script>")
    assert string.contains(answer.body, "&lt;script&gt;")
    assert list.key_find(answer.headers, "cache-control") == Ok("no-store")
    assert list.key_find(answer.headers, "content-security-policy")
      == Ok(policy(port))
    assert result_read(port, page, "page/-1").status == 404
    assert result_read(port, page, "page/2098").status == 404
    let download = result_read(port, page, "download")
    assert download.status == 200
    assert download.raw == bit_array.from_string(ui_result_test.payload())
    assert list.key_find(download.headers, "content-type")
      == Ok("application/json")
    assert list.key_find(download.headers, "content-disposition")
      == Ok("attachment; filename=\"loom-tool-result.json\"")
    assert list.key_find(download.headers, "x-content-type-options")
      == Ok("nosniff")
    let unknown =
      get(
        port,
        page.page <> "/result/0198c0de-0000-7000-8000-000000000002/download",
        [
          host(port),
          #("sec-fetch-site", "same-origin"),
          #("cookie", "loom_ui=" <> page.cookie),
        ],
      )
    assert unknown.status == 404
  })
}

pub fn a_result_read_keeps_page_isolation_and_fetch_site_checks_test() {
  fixture_with(Pictured, fn(ready, port, credential) {
    let session = create_session(ready, "result-guards", 952)
    let page = opened(port, operate(port, credential, session))
    let other = opened(port, operate(port, credential, session))
    let address =
      page.page
      <> "/result/"
      <> ids.entry_id_to_string(ui_result_test.result_id())
      <> "/download"
    assert get(port, address, [host(port), #("sec-fetch-site", "same-origin")]).status
      == 401
    assert get(port, address, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> other.cookie),
      ]).status
      == 401
    assert get(port, address, [
        host(port),
        #("sec-fetch-site", "cross-site"),
        #("cookie", "loom_ui=" <> page.cookie),
      ]).status
      == 403
  })
}

pub fn a_revoked_credential_reads_neither_a_result_page_nor_download_test() {
  fixture_with(Pictured, fn(ready, port, _) {
    let session = create_session(ready, "revoked-results", 953)
    let credential = member(ready, "ui-result", session, access.Operator)
    let page = opened(port, operate(port, credential, session))
    assert result_read(port, page, "page/0").status == 200
    let assert Ok(digest) =
      credential
      |> bit_array.from_string
      |> bootstrap.sha256
      |> bit_array.base16_encode
      |> string.lowercase
      |> access.credential_digest
      as "the member digest is valid"
    let assert Ok(store) = catalogue.open(ready.state_root <> "/catalogue.db")
      as "fixture administration opens the catalogue"
    assert access.revoke_credential(store, digest) == Ok(Nil)
    assert catalogue.close(store) == Ok(Nil)
    assert result_read(port, page, "page/0").status == 401
    assert result_read(port, page, "download").status == 401
  })
}

pub fn an_expired_page_reads_neither_a_result_page_nor_download_test() {
  fixture_lasting(Pictured, 1500, fn(ready, port, credential) {
    let session = create_session(ready, "expired-results", 954)
    let page = opened(port, operate(port, credential, session))
    assert result_read(port, page, "page/0").status == 200
    assert poll.until(within: 5000, every: 100, attempt: fn() {
        case result_read(port, page, "page/0").status {
          401 -> poll.Done(Nil)
          _ -> poll.Retry
        }
      })
      == poll.Answered(Nil)
    assert result_read(port, page, "download").status == 401
  })
}

// --- a listed remote origin (protocol-change/052) ----------------------------

// The `https` origin every fixture lists, as Tailscale Serve would present it
// for a daemon whose loopback listener it forwards to.
const remote_origin = "https://loom.test.example:8443"

// The `Host` a browser sends for that origin.
const remote_host = "loom.test.example:8443"

// The cookie value a remote exchange set, under the `__Secure-` name.
fn remote_cookie_of(answer: Answer) -> String {
  let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
    as "the exchange sets a cookie"
  let assert Ok(#(pair, _)) = string.split_once(set, ";") as "attributes follow"
  let assert Ok(#("__Secure-loom_ui", value)) = string.split_once(pair, "=")
    as "the cookie is __Secure-loom_ui"
  value
}

// The Host matrix: loopback is admitted as before, the listed origin is
// admitted in any letter case, and the listed name on another port, a name
// that is not listed, and a foreign name that claims the listed one in
// `X-Forwarded-Host` are each refused before any route is looked at.
pub fn only_loopback_and_a_listed_origin_pass_the_host_check_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "remote-hosts", 5201)
    let path = link(port, credential, session)
    let from = fn(headers) {
      get(port, path, [#("sec-fetch-site", "none"), ..headers]).status
    }
    assert from([#("host", "loom.test.example:9443")]) == 403
    assert from([#("host", "loom.test.example")]) == 403
    assert from([#("host", "other.test.example:8443")]) == 403
    assert from([
        #("host", "evil.example"),
        #("x-forwarded-host", remote_host),
        #("forwarded", "host=" <> remote_host),
      ])
      == 403

    // A listed origin's exchange spends the ticket, so the admitted case is
    // last, and the header's case does not matter.
    assert from([#("host", "LOOM.Test.Example:8443")]) == 200
  })
}

// A page reached through the listed origin is the loopback page with three
// rules changed by that one fact: its cookie is `__Secure-loom_ui` and
// `Secure`, its policy names `wss://`, and its socket needs the listed
// `https` origin. A loopback cookie is not read on the remote origin and the
// remote cookie is not read on loopback.
pub fn a_listed_origin_gets_its_own_cookie_policy_and_socket_rule_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "remote-page", 5202)
    let path = operate(port, credential, session)
    let answer =
      get(port, path, [#("host", remote_host), #("sec-fetch-site", "none")])
    assert answer.status == 200
    let assert Ok(set) = list.key_find(answer.headers, "set-cookie")
      as "the exchange sets a cookie"
    assert string.starts_with(set, "__Secure-loom_ui=")
    assert string.contains(set, "; HttpOnly; SameSite=Strict; Path=/ui/p/")
    assert string.ends_with(set, "; Secure")
    let assert Ok(policy) =
      list.key_find(answer.headers, "content-security-policy")
      as "the exchange carries the policy"
    assert string.contains(policy, "connect-src 'self' wss://" <> remote_host)
    assert !string.contains(policy, "ws://127.0.0.1")

    let cookie = remote_cookie_of(answer)
    let next = attribute(answer.body, "data-next")
    let nonce = attribute(answer.body, "data-nonce")
    let page = fn(host, cookie_header) {
      get(port, next, [
        #("host", host),
        #("sec-fetch-site", "same-origin"),
        #("cookie", cookie_header),
      ]).status
    }
    assert page(remote_host, "__Secure-loom_ui=" <> cookie) == 200
    assert page(remote_host, "loom_ui=" <> cookie) == 401
    assert page(
        "127.0.0.1:" <> int.to_string(port),
        "__Secure-loom_ui=" <> cookie,
      )
      == 401

    let socket = fn(origin) {
      get(port, next <> "/ws?csrf-token=" <> nonce, [
        #("host", remote_host),
        #("cookie", "__Secure-loom_ui=" <> cookie),
        #("origin", origin),
      ]).status
    }
    assert socket("http://" <> remote_host) == 403
    assert socket("https://loom.test.example:9443") == 403
    assert socket("http://127.0.0.1:" <> int.to_string(port)) == 403

    // The owner asked for an operator's page, which the stub answers as 298.
    assert socket(remote_origin) == 298
  })
}

// The `hello` names the listed origins beside the view's path, so `loom ui
// --device` can build its link on one of them.
pub fn the_hello_names_the_listed_origins_test() {
  fixture(fn(_ready, port, credential) {
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let hello = daemon_server_test.frame(socket, within_ms: 1000)
    let _ = ffi_ws.tcp_close(socket)
    let assert Ok(body) = field(hello, "body") as "the hello has a body"
    let assert Ok(view) = field(body, "ui") as "the hello names the view"
    assert field(view, "path") == Ok(json.String("/ui"))
    assert field(view, "origins")
      == Ok(json.Array([json.String(remote_origin)]))
  })
}

// `ui.link` with `"device": true` is the home's ticket living the device
// link's ten minutes, and it sets a browser login when exchanged on the
// listed origin, under that origin's cookie name. It names no session and
// cannot decline the login.
pub fn a_device_link_is_a_ten_minute_remembered_home_ticket_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "device-link", 5203)
    let ask = fn(fields) {
      let #(socket, _) =
        daemon_server_test.connect(port, credential, "/v2/control")
      let _hello = daemon_server_test.frame(socket, within_ms: 1000)
      let reply =
        daemon_server_test.send(
          socket,
          1,
          "ui.link",
          json.Object([#("device", json.Bool(True)), ..fields]),
          within_ms: 1000,
        )
      let _ = ffi_ws.tcp_close(socket)
      reply
    }
    let assert Ok(body) = field(ask([]), "body") as "the reply has a body"
    assert field(body, "expires_in_ms") == Ok(json.Int(ui_sessions.device_ms))
    let assert Ok(json.String(path)) = field(body, "path") as "a link"
    assert string.starts_with(path, "/ui/home?ticket=")

    // The refusals carry no link.
    assert field(ask([#("session_id", json.String(session))]), "body")
      |> result.try(field(_, "path"))
      |> result.is_error
    assert field(ask([#("remember", json.Bool(False))]), "body")
      |> result.try(field(_, "path"))
      |> result.is_error

    let answer =
      get(port, path, [#("host", remote_host), #("sec-fetch-site", "none")])
    assert answer.status == 200
    let cookies =
      list.filter_map(answer.headers, fn(header) {
        case header.0 {
          "set-cookie" -> Ok(header.1)
          _ -> Error(Nil)
        }
      })
    assert list.any(cookies, string.starts_with(_, "__Secure-loom_ui="))
    let assert Ok(login) =
      list.find(cookies, string.starts_with(_, "__Secure-loom_login="))
      as "a device link sets a login"
    assert string.contains(login, "; Path=/ui/l/")
    assert string.ends_with(login, "; Secure")
  })
}

// The case a phone's camera reaches: a device link scanned from the QR code
// arrives on the listed origin `cross-site`. It is confirmed in that origin's
// words, naming the thirty days its login lasts, under the `wss://` policy, and
// the press sets the `__Secure-` page cookie and login with `Secure`, exactly
// as the same link pasted into the address bar would.
pub fn a_device_link_from_a_qr_code_is_confirmed_on_the_listed_origin_test() {
  fixture(fn(_ready, port, credential) {
    let #(socket, _) =
      daemon_server_test.connect(port, credential, "/v2/control")
    let _hello = daemon_server_test.frame(socket, within_ms: 1000)
    let reply =
      daemon_server_test.send(
        socket,
        1,
        "ui.link",
        json.Object([#("device", json.Bool(True))]),
        within_ms: 1000,
      )
    let _ = ffi_ws.tcp_close(socket)
    let assert Ok(json.String(path)) =
      field(reply, "body") |> result.try(field(_, "path"))
      as "a device link"

    let offered =
      get(port, path, [
        #("host", remote_host),
        #("sec-fetch-site", "cross-site"),
      ])
    assert offered.status == 200
    assert string.contains(offered.body, "on " <> remote_origin <> "?")
    assert string.contains(offered.body, "thirty days")
    assert string.contains(offered.body, "action=\"/ui/home\"")
    assert list.key_find(offered.headers, "set-cookie") == Error(Nil)
    let assert Ok(policy) =
      list.key_find(offered.headers, "content-security-policy")
      as "the confirmation carries the policy"
    assert string.contains(policy, "connect-src 'self' wss://" <> remote_host)
    assert string.contains(policy, "form-action 'self'")

    let answer = confirm(port, path, [#("host", remote_host)])
    assert answer.status == 200
    assert string.ends_with(attribute(answer.body, "data-next"), "/home")
    let cookies =
      list.filter_map(answer.headers, fn(header) {
        case header.0 {
          "set-cookie" -> Ok(header.1)
          _ -> Error(Nil)
        }
      })
    let assert Ok(page_cookie) =
      list.find(cookies, string.starts_with(_, "__Secure-loom_ui="))
      as "the press sets the page cookie"
    assert string.ends_with(page_cookie, "; Secure")
    let assert Ok(login) =
      list.find(cookies, string.starts_with(_, "__Secure-loom_login="))
      as "the press sets the device's login"
    assert string.ends_with(login, "; Secure")
    assert !list.any(cookies, string.starts_with(_, "loom_ui="))
  })
}

// The composer's first message follows the creation. The session is created
// exactly as `create_for` makes it, opened, and only then is the message sent,
// once, for the session just made; the answer is the ticket that opens it.
pub fn a_first_message_is_sent_once_after_the_session_exists_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "first-known-1310", 1310)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    let sent = process.new_subject()
    let send = fn(session, text) {
      // The session is already in the registry and running when it is sent to.
      let assert Ok(manager.View(status: manager.Resident(_), ..)) =
        manager.get(ready.registry, session)
        as "the session is resident when its first message is sent"
      process.send(sent, #(session, text))
      Ok(Nil)
    }

    let assert creations.Ticketed(path) =
      ui_socket.create_with(
        standing,
        tickets,
        page_open,
        registry_create(ready, 1301),
        registry_release(ready, credential),
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "fix the retry test",
        creations.Private,
        creations.default_roles,
        "fix the retry test\nthen the docs",
        send,
        within: 3000,
      )
    assert session_count(ready, credential) == before + 1
    assert process.receive(sent, 0)
      == Ok(#(session_of(path), "fix the retry test\nthen the docs"))
    assert process.receive(sent, 0) == Error(Nil)
  })
}

// An empty message creates the session and sends nothing, and a creation the
// daemon refuses sends nothing either.
pub fn an_empty_message_or_a_refused_creation_sends_nothing_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "first-known-1311", 1311)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let sent = process.new_subject()
    let send = fn(session, text) {
      process.send(sent, #(session, text))
      Ok(Nil)
    }
    let attempt = fn(seed, place, prompt) {
      ui_socket.create_with(
        standing,
        tickets,
        page_open,
        registry_create(ready, seed),
        registry_release(ready, credential),
        new_folder.check(_, ready.state_root),
        place,
        "",
        creations.Private,
        creations.default_roles,
        prompt,
        send,
        within: 3000,
      )
    }

    let assert creations.Ticketed(_) =
      attempt(1302, creations.Drawn(ready.state_root), "")
    assert process.receive(sent, 0) == Error(Nil)

    // A workspace the owner holds no session in and never remembered is refused,
    // and the message is not sent to anything.
    let refused = attempt(1303, creations.Drawn("/nowhere/at/all"), "hello")
    assert refused == creations.Declined(creations.NotKnown)
    assert process.receive(sent, 0) == Error(Nil)
  })
}

// A session that was created and opened but did not take the message is kept: the
// answer is `Unsent` with the ticket that opens it, the session is in the list,
// and nothing is deleted.
pub fn a_message_that_is_not_accepted_keeps_the_session_test() {
  fixture(fn(ready, _, credential) {
    let _known = create_session(ready, "first-known-1312", 1312)
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let before = session_count(ready, credential)
    let answer =
      ui_socket.create_with(
        standing,
        tickets,
        page_open,
        registry_create(ready, 1304),
        registry_release(ready, credential),
        new_folder.check(_, ready.state_root),
        creations.Drawn(ready.state_root),
        "",
        creations.Private,
        creations.default_roles,
        "hello",
        fn(_, _) { Error("the session did not accept the message") },
        within: 3000,
      )

    let assert creations.Unsent(path) = answer
    assert string.starts_with(path, "/ui/sessions/")
    assert session_count(ready, credential) == before + 1
  })
}

// --- the owner's page and the orchestrators its daemon relays for -------------------

// A relay to a box named "box", whose host answers its offers, records each create
// and accepts each message. Any other name is not configured.
fn box_relay(created: process.Subject(String)) -> top_relay.Relay {
  let name = process.new_name("orchestrator_port")
  let offers =
    remote_top.Offers(
      folders: [remote_top.FolderOffer(path: "/srv/app", label: "app")],
      executors: [],
      pools: [],
      profiles: ["default"],
      models: [],
    )
  let assert Ok(_) =
    peer_service.start(
      name,
      "epoch-test",
      "build-test",
      orchestrator_port.TopHost(
        ..orchestrator_port.refusing_top(),
        placements: fn(_node) { Ok(remote_top.encode_offers(offers)) },
        create: fn(_node, request_id, _placement, _profile, _model) {
          process.send(created, request_id)
          Ok("0198c0de-0000-7000-8000-000000000001")
        },
        send: fn(_node, _session, _message_id, _text) {
          Ok(remote_mail.encode_landing(remote_mail.Admitted))
        },
      ),
    )
    as "the peer service starts"
  let port = address.Address(node: node.self(), name:)

  top_relay.through(
    fn(box) {
      case box {
        "box" -> Ok(port)
        other -> Error(top_relay.NotConfigured(other))
      }
    },
    top_relay.Timing(
      retry_window_ms: 600,
      create_ms: 150,
      call_ms: 150,
      first_pause_ms: 10,
      longest_pause_ms: 40,
    ),
  )
}

fn orchestrating(
  standing: ui_socket.Standing(String),
  tickets: ui_sessions.Sessions,
  open: fn() -> Result(Int, Nil),
  relay: top_relay.Relay,
) -> home.Orchestrators {
  ui_socket.orchestrating_for(standing, tickets, open, relay, ["box"], "key")
}

// What a create task delivers, made synchronous for a test.
fn founded(
  held: home.Orchestrators,
  box: String,
  prompt: String,
) -> relayed_roster.Founding {
  let answered = process.new_subject()
  held.create(
    box,
    creations.Drawn("/srv/app"),
    creations.default_roles,
    prompt,
    fn(founding) { process.send(answered, founding) },
  )
  let assert Ok(founding) = process.receive(answered, 5000)
    as "the create task answered"
  founding
}

// The owner's operating page creates on a box through the box's own offers, and a
// create is one of the credential's creations: after the allowance is spent a
// create is refused in the words a local one is, and nothing more reaches the box.
pub fn a_create_on_a_box_counts_against_the_pages_allowance_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let created = process.new_subject()
    let held = orchestrating(standing, tickets, page_open, box_relay(created))

    // The credential's allowance is `ui_sessions.creation_limit`, shared with a
    // local creation: that many creates reach the box.
    list.each(list.repeat(Nil, ui_sessions.creation_limit), fn(_) {
      assert founded(held, "box", "hello")
        == relayed_roster.Founded("0198c0de-0000-7000-8000-000000000001")
      let assert Ok(_) = process.receive(created, 1000) as "the box created"
    })

    // The next is refused in the words a local creation's refusal has, and the
    // box is not asked.
    assert founded(held, "box", "")
      == relayed_roster.Refused(creations.reason_words(creations.TooMany))
    assert process.receive(created, 100) == Error(Nil)
  })
}

// A page that can no longer act as the owner's operating page creates nothing, and
// a box this daemon is not configured with is refused by the relay without a dial.
pub fn a_create_needs_the_owners_operating_page_test() {
  fixture(fn(ready, _, credential) {
    let created = process.new_subject()
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Observer)
    let held = orchestrating(standing, tickets, page_open, box_relay(created))

    assert founded(held, "box", "x")
      == relayed_roster.Refused("this page can no longer act for you")
    assert process.receive(created, 100) == Error(Nil)

    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let held = orchestrating(standing, tickets, page_open, box_relay(created))
    assert founded(held, "desk", "x")
      == relayed_roster.Refused(
        "desk is not one of this daemon's orchestrators",
      )
    assert process.receive(created, 100) == Error(Nil)
  })
}

// The reads need the page to be open, and answer in the page's words when it is
// not, so a page that ended asks no orchestrator anything.
pub fn the_reads_need_an_open_page_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, tickets) =
      creator_standing(ready, credential, access.Operator)
    let ended = fn() { Error(Nil) }
    let held =
      orchestrating(standing, tickets, ended, box_relay(process.new_subject()))
    let answered = process.new_subject()

    held.offers("box", fn(read) { process.send(answered, read) })
    assert process.receive(answered, 5000)
      == Ok(relayed_roster.Withheld("this page has ended"))

    let listed = process.new_subject()
    held.sessions("box", fn(read) { process.send(listed, read) })
    assert process.receive(listed, 5000)
      == Ok(relayed_roster.Missed("this page has ended"))

    // While it is open the read reaches the box and reports its offers.
    let open =
      orchestrating(
        standing,
        tickets,
        page_open,
        box_relay(process.new_subject()),
      )
    open.offers("box", fn(read) { process.send(answered, read) })
    let assert Ok(relayed_roster.Offered(offers)) =
      process.receive(answered, 5000)
    assert offers.folders == ["/srv/app"]
  })
}

// Only the owner's operating page of a daemon configured with an orchestrator is
// handed the capability. A member's page, an observer-ceiling page and a daemon
// with none are not, and nothing is built for them.
pub fn only_an_owners_operating_page_is_handed_the_orchestrators_test() {
  let make = fn() {
    home.Orchestrators(
      key: "k",
      names: ["box"],
      refresh_ms: 5,
      offers: fn(_, _) { Nil },
      sessions: fn(_, _) { Nil },
      create: fn(_, _, _, _, _) { Nil },
    )
  }
  let owner =
    access.Principal(id: "p", display_name: "P", kind: access.OwnerPrincipal)
  let member =
    access.Principal(id: "p", display_name: "P", kind: access.MemberPrincipal)

  let assert Some(_) =
    ui_socket.home_orchestrators_capability(
      owner,
      access.Operator,
      ["box"],
      make,
    )
  assert ui_socket.home_orchestrators_capability(
      owner,
      access.Operator,
      [],
      make,
    )
    == None
  assert ui_socket.home_orchestrators_capability(
      owner,
      access.Observer,
      ["box"],
      make,
    )
    == None
  assert ui_socket.home_orchestrators_capability(
      member,
      access.Operator,
      ["box"],
      make,
    )
    == None
  assert ui_socket.home_orchestrators_capability(
      member,
      access.Observer,
      ["box"],
      make,
    )
    == None
}

// A review read judges the page's standing before the door is asked: an ended
// page and an observer's ceiling never reach it, and the door's refusal reaches
// the page as the door's fixed words (protocol-change/123).
pub fn a_review_is_read_only_for_a_page_that_may_operate_test() {
  fixture(fn(ready, _, credential) {
    let #(standing, _) = creator_standing(ready, credential, access.Operator)
    let asked = process.new_subject()
    let review = fn(session) {
      process.send(asked, session)
      Error(attention_door.Refusal("forbidden", "an observer cannot read it"))
    }

    // An ended page and an observer's ceiling never reach the door.
    assert ui_socket.review_for(standing, fn() { Error(Nil) }, review, "S1")
      == Error("This page may not read a worktree.")
    assert ui_socket.review_for(
        ui_socket.Standing(..standing, ceiling: access.Observer),
        page_open,
        review,
        "S1",
      )
      == Error("This page may not read a worktree.")
    assert process.receive(asked, 0) == Error(Nil)

    // An operating page asks the door, and the door's words are the answer.
    assert ui_socket.review_for(standing, page_open, review, "S1")
      == Error("an observer cannot read it")
    assert process.receive(asked, 0) == Ok("S1")
  })
}

// A stop, a retry, a recheck or a publish of a ticket from Home is the owner's
// alone. A page whose standing check fails (a read-only page, a member at
// Operator, an ended page) reaches no actor and is told `forbidden`, so a
// project's ledger is written, and a branch pushed, by nothing a member or an
// observer could press (protocol-change/051, the
// addendum on project tickets on Home).
pub fn a_ticket_stop_and_retry_run_the_owner_check_before_the_actor_test() {
  fixture(fn(ready, _, _) {
    let reached = process.new_subject()
    let feed =
      ui_projects.Feed(
        conversation: fn(_, _) { page_projects.ConversationUnread },
        record: fn(_) { page_projects.RecordUnread },
        edit: fn(_, _, _) { page_projects.NotWritten("unused") },
        archive: fn(_) { page_projects.NotWritten("unused") },
        files: fn(_) { page_projects.FilesUnread },
        file: fn(_, _) { page_projects.FileGone },
        pin: fn(_, _, _) { page_projects.NotWritten("unused") },
        remove: fn(_, _) { page_projects.NotWritten("unused") },
        propose: fn(_) { page_projects.ProposalRefused(creations.Unavailable) },
        settings: fn(_) { page_projects.SettingsUnread },
        govern: fn(_, _) { page_projects.GovernDeclined("x", "x") },
        set_settings: fn(_, _, _, _) {
          page_projects.SettingsDeclined("unused", "unused")
        },
        react: fn(_, _, _, _) { page_projects.NotWritten("unused") },
        post: fn(_, _, _) { page_projects.NotPosted("unused") },
        create: fn(_, _, _, _) { page_projects.NotMade(creations.Unavailable) },
        boards: fn() { page_projects.Unread },
        ticket: fn(_, _) { page_projects.TicketUnread },
        answer: fn(_, _, _, _) { page_projects.Refused("unused") },
        close: fn(_, _) { page_projects.NotClosed("unused") },
        stop: fn(project, ticket) {
          process.send(reached, "stop " <> project <> " " <> ticket)
          page_projects.Acted
        },
        retry: fn(project, ticket) {
          process.send(reached, "retry " <> project <> " " <> ticket)
          page_projects.Acted
        },
        recheck: fn(project, ticket) {
          process.send(reached, "recheck " <> project <> " " <> ticket)
          page_projects.Acted
        },
        land: fn(_, _) { page_projects.Declined("unused") },
        publish: fn(project, ticket) {
          process.send(reached, "publish " <> project <> " " <> ticket)
          page_projects.Acted
        },
      )
    let #(standing, _) = standing_of(ready, "ui-ticket-member", access.Operator)

    list.each(
      [
        #(standing, page_open),
        #(ui_socket.Standing(..standing, ceiling: access.Observer), page_open),
        #(standing, fn() { Error(Nil) }),
      ],
      fn(page) {
        assert ui_socket.stop_ticket_for(page.0, page.1, feed, "p1", "t-a")
          == page_projects.Declined("forbidden")
        assert ui_socket.retry_ticket_for(page.0, page.1, feed, "p1", "t-a")
          == page_projects.Declined("forbidden")
        assert ui_socket.recheck_ticket_for(page.0, page.1, feed, "p1", "t-a")
          == page_projects.Declined("forbidden")
        assert ui_socket.publish_ticket_for(page.0, page.1, feed, "p1", "t-a")
          == page_projects.Declined("forbidden")
      },
    )

    // No refused page reached an actor.
    assert process.receive(reached, 0) == Error(Nil)
  })
}

// Making a project from Home is the owner's alone, and the folder is judged as a
// new session's is before anything is read from it or made for it
// (protocol-change/106, the addendum on creating a project from the web view). A
// page that fails the owner check, and a folder the daemon cannot use, reach no
// actor and are refused in the fixed words. A workspace the owner holds a
// session in reaches the feed as it is, a typed path reaches it as the folder
// check canonicalizes it, and the daemon's own state folder, which no session
// holds here, is refused as a typed path is.
pub fn a_project_is_proposed_and_made_only_for_the_owner_and_a_usable_folder_test() {
  fixture(fn(ready, _, credential) {
    let reached = process.new_subject()
    let feed =
      ui_projects.Feed(
        conversation: fn(_, _) { page_projects.ConversationUnread },
        record: fn(_) { page_projects.RecordUnread },
        edit: fn(_, _, _) { page_projects.NotWritten("unused") },
        archive: fn(_) { page_projects.NotWritten("unused") },
        files: fn(_) { page_projects.FilesUnread },
        file: fn(_, _) { page_projects.FileGone },
        pin: fn(_, _, _) { page_projects.NotWritten("unused") },
        remove: fn(_, _) { page_projects.NotWritten("unused") },
        settings: fn(_) { page_projects.SettingsUnread },
        govern: fn(_, _) { page_projects.GovernDeclined("x", "x") },
        set_settings: fn(_, _, _, _) {
          page_projects.SettingsDeclined("unused", "unused")
        },
        react: fn(_, _, _, _) { page_projects.NotWritten("unused") },
        post: fn(_, _, _) { page_projects.NotPosted("unused") },
        propose: fn(folder) {
          process.send(reached, "propose " <> folder)
          page_projects.Proposed(json.Null)
        },
        create: fn(folder, check, setup, profile) {
          process.send(
            reached,
            "create "
              <> folder
              <> " "
              <> string.inspect(check)
              <> " "
              <> string.inspect(setup)
              <> " "
              <> string.inspect(profile),
          )
          page_projects.Made("p-new", page_projects.SettingsHeld)
        },
        boards: fn() { page_projects.Unread },
        ticket: fn(_, _) { page_projects.TicketUnread },
        answer: fn(_, _, _, _) { page_projects.Refused("unused") },
        close: fn(_, _) { page_projects.NotClosed("unused") },
        stop: fn(_, _) { page_projects.Declined("unused") },
        retry: fn(_, _) { page_projects.Declined("unused") },
        recheck: fn(_, _) { page_projects.Declined("unused") },
        publish: fn(_, _) { page_projects.Declined("unused") },
        land: fn(_, _) { page_projects.Declined("unused") },
      )

    // The folder check as production runs it, judged against the checkout as
    // the home directory, and a stand-in that accepts one typed path, which
    // needs no folder in the owner's real home. The fixture's state folder and
    // workspaces live in the checkout's build directory, which is inside the
    // real home on a laptop and on a hosted runner but not in the signoff
    // container, where the checkout is /work. Against the real home there the
    // state folder was refused as OutsideHome before StateFolder was reached.
    let assert Ok(checkout) = bootstrap.canonical_directory(".")
      as "the package directory resolves"
    let real_check = new_folder.check_in(_, checkout, ready.state_root)
    let typed_ok = fn(text) {
      case text {
        "~/typed/app" -> Ok("/home/owner/typed/app")
        _ -> real_check(text)
      }
    }

    // The session whose workspace is the folder the page draws.
    let directory =
      "build/test_db/project-folder-"
      <> bit_array.base16_encode(token.production_entropy()(8))
    let assert Ok(Nil) = bootstrap.ensure_private_directory(directory)
      as "the project folder is made"
    let assert Ok(held) = bootstrap.canonical_directory(directory)
      as "the folder is canonical"
    let _known = create_session_in(ready, "project-known", 1140, held)
    let #(owner, _) = creator_standing(ready, credential, access.Operator)

    // The pages that fail the owner check reach no actor.
    list.each(
      [
        #(owner, fn() { Error(Nil) }),
        #(ui_socket.Standing(..owner, ceiling: access.Observer), page_open),
      ],
      fn(page) {
        assert ui_socket.propose_for(page.0, page.1, real_check, feed, held)
          == page_projects.ProposalRefused(creations.NotOwner)
        assert ui_socket.create_project_for(
            page.0,
            page.1,
            real_check,
            feed,
            held,
            None,
            None,
            None,
          )
          == page_projects.NotMade(creations.NotOwner)
      },
    )
    assert process.receive(reached, 0) == Error(Nil)

    // A folder that does not exist, and the daemon's own state folder, which no
    // session holds here, are refused before the feed is asked.
    list.each(
      [
        #("/no/such/folder/for/a/project", creations.NotAFolder),
        #(ready.state_root, creations.StateFolder),
      ],
      fn(refused) {
        assert ui_socket.propose_for(
            owner,
            page_open,
            real_check,
            feed,
            refused.0,
          )
          == page_projects.ProposalRefused(refused.1)
        assert ui_socket.create_project_for(
            owner,
            page_open,
            real_check,
            feed,
            refused.0,
            None,
            None,
            None,
          )
          == page_projects.NotMade(refused.1)
      },
    )
    assert process.receive(reached, 0) == Error(Nil)

    // A workspace the owner holds a session in is the folder, as drawn.
    assert ui_socket.propose_for(owner, page_open, real_check, feed, held)
      == page_projects.Proposed(json.Null)
    assert process.receive(reached, 0) == Ok("propose " <> held)
    assert ui_socket.create_project_for(
        owner,
        page_open,
        real_check,
        feed,
        held,
        Some("make check"),
        None,
        Some("codex"),
      )
      == page_projects.Made("p-new", page_projects.SettingsHeld)
    assert process.receive(reached, 0)
      == Ok("create " <> held <> " Some(\"make check\") None Some(\"codex\")")

    // A typed path reaches the feed as the folder check canonicalizes it.
    assert ui_socket.propose_for(
        owner,
        page_open,
        typed_ok,
        feed,
        "~/typed/app",
      )
      == page_projects.Proposed(json.Null)
    assert process.receive(reached, 0) == Ok("propose /home/owner/typed/app")
  })
}

// A page key is issued for the one page a link opened. The drive of #1137 opened
// the box's home from `loom ui --no-remember` and typed a session's address
// under that home's key: the cookie and key are live, but the grant is the
// home's, so the session's page refuses it. The refusal says that the link was
// opened for a different page, and not that the page ended, because the page
// has not ended and the home under the same key still opens.
pub fn a_home_key_on_a_session_address_says_it_is_another_page_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "other-page", 970)
    let home = enter(port, forgotten_home(port, credential))
    let by_hand = string.replace(home.page, "/home", "/sessions/" <> session)
    let refused =
      get(port, by_hand, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> home.cookie),
      ])
    assert refused.status == 403
    assert string.contains(refused.body, ending.headline(ending.OtherPage))
    assert !string.contains(refused.body, ending.headline(ending.PageEnded))
    assert string.contains(refused.body, "loom ui --session " <> session)

    // The socket is refused the same way, and the home itself is untouched.
    assert get(port, by_hand <> "/ws?csrf-token=" <> home.nonce, [
        host(port),
        #("cookie", "loom_ui=" <> home.cookie),
        #("origin", "http://127.0.0.1:" <> int.to_string(port)),
      ]).status
      == 403
    assert open_page(port, home).status == 200
  })
}

// The same holds for a session's page key on another session's address.
pub fn a_session_key_on_another_sessions_address_says_it_is_another_page_test() {
  fixture(fn(ready, port, credential) {
    let first = create_session(ready, "first-page", 971)
    let second = create_session(ready, "second-page", 972)
    let one = enter(port, link(port, credential, first))
    let crossed =
      string.replace(one.page, "/sessions/" <> first, "/sessions/" <> second)
    let refused =
      get(port, crossed, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> one.cookie),
      ])
    assert refused.status == 403
    assert string.contains(refused.body, ending.headline(ending.OtherPage))
    assert open_page(port, one).status == 200
  })
}

// The home and the admin page refuse a key issued for another page the same
// way: the link was opened for a different page, and the page has not ended.
// A session's key on the home's address and the home's key on the admin
// page's address are the two a person reaches by editing an address.
pub fn a_key_for_another_page_on_home_or_admin_says_it_is_another_page_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "other-home", 973)
    let one = enter(port, link(port, credential, session))
    let on_home = string.replace(one.page, "/sessions/" <> session, "/home")
    let refused =
      get(port, on_home, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> one.cookie),
      ])
    assert refused.status == 403
    assert string.contains(refused.body, ending.home_headline(ending.OtherPage))
    assert !string.contains(
      refused.body,
      ending.home_headline(ending.PageEnded),
    )
    assert open_page(port, one).status == 200

    let home = enter(port, forgotten_home(port, credential))
    let on_admin = string.replace(home.page, "/home", "/admin")
    let refused =
      get(port, on_admin, [
        host(port),
        #("sec-fetch-site", "same-origin"),
        #("cookie", "loom_ui=" <> home.cookie),
      ])
    assert refused.status == 403
    assert string.contains(
      refused.body,
      ending.admin_headline(ending.OtherPage),
    )
    assert !string.contains(
      refused.body,
      ending.admin_headline(ending.PageEnded),
    )
    assert open_page(port, home).status == 200
  })
}

// ---------------------------------------------------------------------------
// Passkeys (protocol-change/127). Each test drives the real router with keys
// the test makes, as a browser's authenticator would: a P-256 key pair, the
// client data and authenticator data a browser writes, and a signature over
// them. The daemon cannot tell these from a phone's, and what a phone adds
// beyond them (the biometric, the sync) is the authenticator's.
// ---------------------------------------------------------------------------

// The relying party id and origin the fixture's loopback requests are admitted
// under.
const passkey_rp = "127.0.0.1"

fn passkey_address(port: Int) -> String {
  "http://127.0.0.1:" <> int.to_string(port)
}

fn base64url(bits: BitArray) -> String {
  bit_array.base64_url_encode(bits, False)
}

// What a browser writes as `clientDataJSON`.
fn passkey_client_data(
  kind: String,
  challenge: String,
  origin: String,
) -> BitArray {
  json.Object([
    #("type", json.String(kind)),
    #("challenge", json.String(challenge)),
    #("origin", json.String(origin)),
    #("crossOrigin", json.Bool(False)),
  ])
  |> json.to_string
  |> bit_array.from_string
}

// Authenticator data without credential data.
fn passkey_data(rp: String, flags: Int, count: Int) -> BitArray {
  let hashed = bootstrap.sha256(bit_array.from_string(rp))
  <<hashed:bits, flags:8, count:32>>
}

// The same for a registration, with the credential id and a stand-in for the key.
fn passkey_attested(credential: BitArray, flags: Int) -> BitArray {
  <<
    passkey_data(passkey_rp, flags, 0):bits,
    0:size(128),
    bit_array.byte_size(credential):16,
    credential:bits,
    "cose":utf8,
  >>
}

// A urlencoded form as a browser posts it.
fn passkey_form(fields: List(#(String, String))) -> String {
  uri.query_to_string(fields)
}

fn post_form(
  port: Int,
  path: String,
  fields: List(#(String, String)),
  more: List(#(String, String)),
) -> Answer {
  let body = passkey_form(fields)
  let defaults = [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("content-type", "application/x-www-form-urlencoded"),
    #("content-length", int.to_string(string.byte_size(body))),
  ]
  send_request(port, "POST", path, list.append(defaults, more), body)
}

// The key a page's address names: `/ui/p/<key>/home`.
fn page_key(entered: Entered) -> String {
  let assert ["", "ui", "p", key, ..] = string.split(entered.page, "/")
    as "the page's address is keyed"
  key
}

// A passkey a test registered: the key to sign with and the credential id.
type Authenticator {
  Authenticator(private: ec.PrivateKey, credential: BitArray, id: String)
}

// The registration page of a fresh home, as the home's link opens it.
fn passkey_page(port: Int, entered: Entered) -> Answer {
  get(port, "/ui/p/" <> page_key(entered) <> "/passkey", [
    host(port),
    #("sec-fetch-site", "same-origin"),
    #("cookie", "loom_ui=" <> entered.cookie),
  ])
}

// The registration's post as the page's script makes it: the authenticator's
// results and the page's nonce.
fn passkey_register(
  port: Int,
  entered: Entered,
  challenge: String,
  label: String,
) -> #(Authenticator, Answer) {
  let #(private, public) = ec.generate_key_pair(ec.P256)
  let assert Ok(der) = ec.public_key_to_der(public) as "the key has DER"
  let credential = token.production_entropy()(32)
  let fields = [
    #("nonce", entered.nonce),
    #("id", base64url(credential)),
    #(
      "cdj",
      base64url(passkey_client_data(
        "webauthn.create",
        challenge,
        passkey_address(port),
      )),
    ),
    #("ad", base64url(passkey_attested(credential, 69))),
    #("pk", base64url(der)),
    #("label", label),
  ]
  let answer =
    post_form(port, "/ui/p/" <> page_key(entered) <> "/passkey", fields, [
      #("cookie", "loom_ui=" <> entered.cookie),
    ])
  #(Authenticator(private:, credential:, id: base64url(credential)), answer)
}

// The sign-in page, as a browser with no login opens it.
fn signin_page(port: Int) -> Answer {
  get(port, "/ui/signin", [host(port), #("sec-fetch-site", "none")])
}

// The sign-in's post as the page's script makes it, signed by `authenticator`.
fn passkey_assert(
  port: Int,
  authenticator: Authenticator,
  challenge: String,
  count: Int,
  flags: Int,
) -> Answer {
  let client =
    passkey_client_data("webauthn.get", challenge, passkey_address(port))
  let data = passkey_data(passkey_rp, flags, count)
  let message = <<data:bits, bootstrap.sha256(client):bits>>
  post_form(
    port,
    "/ui/signin",
    [
      #("id", authenticator.id),
      #("cdj", base64url(client)),
      #("ad", base64url(data)),
      #(
        "sig",
        base64url(ecdsa.sign(authenticator.private, message, hash.Sha256)),
      ),
    ],
    [],
  )
}

// A fresh owner's home, a registered passkey, and the challenge-issuing page the
// registration came from.
fn registered_passkey(
  port: Int,
  credential: String,
) -> #(Signed, Authenticator) {
  let signed = sign_in(port, credential)
  let page = passkey_page(port, signed.page)
  assert page.status == 200
  let challenge = attribute(page.body, "data-challenge")
  let #(authenticator, answer) =
    passkey_register(port, signed.page, challenge, "Phone")
  assert answer.status == 303
  assert list.key_find(answer.headers, "location") == Ok(signed.page.page)
  #(signed, authenticator)
}

fn bearer_digest(credential: String) -> access.Digest {
  let assert Ok(digest) =
    credential
    |> bit_array.from_string
    |> bootstrap.sha256
    |> bit_array.base16_encode
    |> string.lowercase
    |> access.credential_digest
    as "the owner's digest is valid"
  digest
}

// The whole of it: a fresh owner's home registers a passkey, a browser with no
// login signs in with it and is handed a resumed home and a login cookie.
pub fn a_passkey_registers_from_a_fresh_home_and_signs_a_browser_in_test() {
  fixture(fn(ready, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)

    // The catalogue holds it, with the label and the counter the registration
    // reported.
    let assert Ok(held) =
      manager.list_passkeys(ready.registry, bearer_digest(credential))
      as "the owner's passkeys are listed"
    let assert [row] = held as "one passkey is held"
    assert row.credential_id == authenticator.id
    assert row.label == "Phone"
    assert row.sign_count == 0

    // The sign-in page needs no login and carries a challenge, under the policy
    // that lets its form post to this origin.
    let page = signin_page(port)
    assert page.status == 200
    assert attribute(page.body, "data-rp-id") == passkey_rp
    let assert Ok(policy) =
      list.key_find(page.headers, "content-security-policy")
    assert string.contains(policy, "form-action 'self'")
    let challenge = attribute(page.body, "data-challenge")
    let answer = passkey_assert(port, authenticator, challenge, 1, 5)
    let signed = signed_in(answer)

    // The home it opened is the bookmark's, not a `loom ui` exchange's, and
    // belongs to the login the sign-in set.
    let socket = home_socket(port, signed.page, [])
    assert list.key_find(socket.headers, "x-page-origin") == Ok("resumed")
    assert list.key_find(socket.headers, "x-page-ceiling") == Ok("operator")
    assert list.key_find(socket.headers, "x-page-login") != Ok("none")

    // The login resumes like any other, and the passkey's counter moved.
    assert resume_as(port, signed).status == 200
    let assert Ok(after) =
      manager.list_passkeys(ready.registry, bearer_digest(credential))
      as "the owner's passkeys are listed again"
    let assert [used] = after as "one passkey is held"
    assert used.sign_count == 1
    assert used.last_used_ms != None
  })
}

// The owner opens the sign-in page from a link in another app, which a browser
// marks `cross-site`. A top-level navigation is served a challenge; a request
// another page's script makes is refused without issuing one, and the post
// stays this origin's own page's alone.
pub fn the_sign_in_page_opens_from_a_link_in_another_app_test() {
  fixture(fn(_, port, _) {
    let from = fn(site, mode, dest) {
      get(port, "/ui/signin", [
        host(port),
        #("sec-fetch-site", site),
        #("sec-fetch-mode", mode),
        #("sec-fetch-dest", dest),
      ])
    }
    let opened = from("cross-site", "navigate", "document")
    assert opened.status == 200
    assert attribute(opened.body, "data-challenge") != ""
    assert from("same-site", "navigate", "document").status == 200

    // Another page's `fetch`, an image, a frame and a request that says nothing
    // of its mode are refused.
    assert from("cross-site", "cors", "empty").status == 403
    assert from("cross-site", "no-cors", "empty").status == 403
    assert from("cross-site", "no-cors", "image").status == 403
    assert from("cross-site", "navigate", "iframe").status == 403
    assert get(port, "/ui/signin", [
        host(port),
        #("sec-fetch-site", "cross-site"),
      ]).status
      == 403

    // The post is unchanged: a cross-site sender is refused even when it names
    // a navigation.
    let body = passkey_form([#("id", "AA")])
    let posted =
      send_request(
        port,
        "POST",
        "/ui/signin",
        [
          host(port),
          #("sec-fetch-site", "cross-site"),
          #("sec-fetch-mode", "navigate"),
          #("sec-fetch-dest", "document"),
          #("content-type", "application/x-www-form-urlencoded"),
          #("content-length", int.to_string(string.byte_size(body))),
        ],
        body,
      )
    assert posted.status == 403
  })
}

// A challenge answers once. The same assertion posted again, whole, is refused
// with the one fixed document that echoes nothing.
pub fn a_replayed_passkey_assertion_is_refused_test() {
  fixture(fn(_, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let challenge = attribute(signin_page(port).body, "data-challenge")
    // The counter is zero beside a stored zero, which the counter rule accepts
    // every time, so only the challenge's single use can refuse the second post.
    assert passkey_assert(port, authenticator, challenge, 0, 5).status == 200
    let again = passkey_assert(port, authenticator, challenge, 0, 5)
    assert again.status == 401
    assert string.contains(again.body, "This passkey could not sign you in.")
    assert !string.contains(again.body, authenticator.id)
    assert !string.contains(again.body, challenge)
  })
}

// A counter that does not rise is a clone and is refused; a rising one signs in
// again.
pub fn a_passkey_counter_that_does_not_rise_is_refused_test() {
  fixture(fn(_, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let first = attribute(signin_page(port).body, "data-challenge")
    assert passkey_assert(port, authenticator, first, 5, 5).status == 200
    let second = attribute(signin_page(port).body, "data-challenge")
    assert passkey_assert(port, authenticator, second, 5, 5).status == 401
    let third = attribute(signin_page(port).body, "data-challenge")
    assert passkey_assert(port, authenticator, third, 6, 5).status == 200
  })
}

// Every way a sign-in can be wrong is the same `401` and the same document.
pub fn a_passkey_sign_in_that_is_wrong_is_one_refusal_test() {
  fixture(fn(_, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let fresh = fn() { attribute(signin_page(port).body, "data-challenge") }
    let refused = fn(answer: Answer) {
      assert answer.status == 401
      assert string.contains(answer.body, "This passkey could not sign you in.")
    }

    // An unknown credential, no user verification, and no user presence.
    let stranger = Authenticator(..authenticator, id: base64url(<<7:128>>))
    refused(passkey_assert(port, stranger, fresh(), 1, 5))
    refused(passkey_assert(port, authenticator, fresh(), 1, 1))
    refused(passkey_assert(port, authenticator, fresh(), 1, 4))

    // A challenge that was never issued and one the registration page issued.
    refused(passkey_assert(port, authenticator, base64url(<<1:256>>), 1, 5))
    let registering = sign_in(port, credential)
    let page = passkey_page(port, registering.page)
    refused(passkey_assert(
      port,
      authenticator,
      attribute(page.body, "data-challenge"),
      1,
      5,
    ))

    // A signature made for another origin, another relying party and by
    // another key.
    let challenge = fresh()
    let client =
      passkey_client_data("webauthn.get", challenge, "https://evil.example")
    let data = passkey_data(passkey_rp, 5, 1)
    let message = <<data:bits, bootstrap.sha256(client):bits>>
    refused(
      post_form(
        port,
        "/ui/signin",
        [
          #("id", authenticator.id),
          #("cdj", base64url(client)),
          #("ad", base64url(data)),
          #(
            "sig",
            base64url(ecdsa.sign(authenticator.private, message, hash.Sha256)),
          ),
        ],
        [],
      ),
    )

    // The right origin and a signature over authenticator data that hashes
    // another relying party's id.
    let challenge = fresh()
    let client =
      passkey_client_data("webauthn.get", challenge, passkey_address(port))
    let data = passkey_data("evil.example", 5, 1)
    let message = <<data:bits, bootstrap.sha256(client):bits>>
    refused(
      post_form(
        port,
        "/ui/signin",
        [
          #("id", authenticator.id),
          #("cdj", base64url(client)),
          #("ad", base64url(data)),
          #(
            "sig",
            base64url(ecdsa.sign(authenticator.private, message, hash.Sha256)),
          ),
        ],
        [],
      ),
    )
    let other = Authenticator(..authenticator, private: pair_key())
    refused(passkey_assert(port, other, fresh(), 1, 5))

    // The good one still works after every refusal.
    assert passkey_assert(port, authenticator, fresh(), 1, 5).status == 200
  })
}

fn pair_key() -> ec.PrivateKey {
  let #(private, _) = ec.generate_key_pair(ec.P256)
  private
}

// The sign-in post is checked as the resume's is: this origin's own page as the
// sender, a declared form, exactly the four fields.
pub fn the_passkey_sign_in_post_is_checked_before_it_is_read_test() {
  fixture(fn(_, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let challenge = attribute(signin_page(port).body, "data-challenge")
    let fields = [
      #("id", authenticator.id),
      #("cdj", "AAAA"),
      #("ad", "AAAA"),
      #("sig", "AAAA"),
    ]
    let post = fn(headers) {
      let body = passkey_form(fields)
      send_request(
        port,
        "POST",
        "/ui/signin",
        list.append(
          [
            host(port),
            #("content-type", "application/x-www-form-urlencoded"),
            #("content-length", int.to_string(string.byte_size(body))),
          ],
          headers,
        ),
        body,
      )
    }

    // Another site, a navigation, and a request that says nothing of its sender.
    assert post([#("sec-fetch-site", "cross-site")]).status == 403
    assert post([#("sec-fetch-site", "same-site")]).status == 403
    assert post([#("sec-fetch-site", "none")]).status == 403
    assert post([]).status == 403

    // A body of another shape: a missing field, an extra one, a repeat.
    assert post_form(port, "/ui/signin", [#("id", authenticator.id)], []).status
      == 400
    assert post_form(
        port,
        "/ui/signin",
        [#("challenge", challenge), ..fields],
        [],
      ).status
      == 400
    assert post_form(port, "/ui/signin", [#("id", "AA"), ..fields], []).status
      == 400

    // A body that is not urlencoded, and one over its bound.
    let bytes =
      send_request(
        port,
        "POST",
        "/ui/signin",
        [
          host(port),
          #("sec-fetch-site", "same-origin"),
          #("content-type", "application/json"),
          #("content-length", "2"),
        ],
        "{}",
      )
    assert bytes.status == 400
    let big = string.repeat("A", 5000)
    assert post_form(
        port,
        "/ui/signin",
        [#("id", big), ..list.drop(fields, 1)],
        [],
      ).status
      == 400
  })
}

// The registration page is the owner's fresh home's: a page a passkey signed in
// is resumed, so it is refused the page and the post alike.
pub fn a_resumed_home_cannot_register_a_passkey_test() {
  fixture(fn(ready, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let challenge = attribute(signin_page(port).body, "data-challenge")
    let signed = signed_in(passkey_assert(port, authenticator, challenge, 1, 5))
    let page = passkey_page(port, signed.page)
    assert page.status == 403
    assert string.contains(page.body, "No passkey was added.")

    // A live registration challenge, from a second fresh home of the same owner,
    // posted with the resumed page's own cookie and nonce: only the page's
    // standing can refuse it.
    let second = sign_in(port, credential)
    let live = attribute(passkey_page(port, second.page).body, "data-challenge")
    let #(_, answer) = passkey_register(port, signed.page, live, "Tablet")
    assert answer.status == 403
    let assert Ok(held) =
      manager.list_passkeys(ready.registry, bearer_digest(credential))
      as "the passkeys are listed"
    assert list.length(held) == 1

    // The bookmark's resumed home is refused the same.
    let resumed = resume_as(port, signed)
    assert resumed.status == 200
  })
}

// The registration post is the page's: its cookie, its nonce, this origin, and a
// challenge issued for this principal's registration.
pub fn a_registration_without_the_pages_standing_is_refused_test() {
  fixture(fn(ready, port, credential) {
    let signed = sign_in(port, credential)
    let page = passkey_page(port, signed.page)
    let challenge = attribute(page.body, "data-challenge")

    // The registration page's policy lets its form post and nothing wider.
    let assert Ok(policy) =
      list.key_find(page.headers, "content-security-policy")
    assert string.contains(policy, "form-action 'self'")
    assert string.contains(policy, "script-src 'self'")
    assert attribute(page.body, "data-key") == page_key(signed.page)

    // Another page's nonce, no nonce, another origin as the sender, and no
    // cookie are each refused with nothing written.
    let wrong = Entered(..signed.page, nonce: string.repeat("0", 64))
    assert passkey_register(port, wrong, challenge, "A").1.status == 403
    let path = "/ui/p/" <> page_key(signed.page) <> "/passkey"
    assert post_form(port, path, [#("nonce", signed.page.nonce)], [
        #("cookie", "loom_ui=" <> signed.page.cookie),
      ]).status
      == 400
    let elsewhere =
      post_form(port, path, [#("nonce", signed.page.nonce)], [
        #("sec-fetch-site", "cross-site"),
        #("cookie", "loom_ui=" <> signed.page.cookie),
      ])
    assert elsewhere.status == 403
    assert passkey_register(
        port,
        Entered(..signed.page, cookie: "nope"),
        challenge,
        "A",
      ).1.status
      == 403

    // A challenge that is the sign-in's is not a registration's.
    let signin = attribute(signin_page(port).body, "data-challenge")
    assert passkey_register(port, signed.page, signin, "A").1.status == 403

    // Nothing was written by any of them, and the original challenge was not
    // spent by them: it still registers.
    assert manager.list_passkeys(ready.registry, bearer_digest(credential))
      == Ok([])
    assert passkey_register(port, signed.page, challenge, "A").1.status == 303
    let assert Ok(held) =
      manager.list_passkeys(ready.registry, bearer_digest(credential))
      as "the passkeys are listed"
    assert list.length(held) == 1
  })
}

// A member's home is refused the registration page and the post.
pub fn a_members_home_cannot_register_a_passkey_test() {
  fixture(fn(ready, port, credential) {
    let session = create_session(ready, "member-passkey", 1301)
    let member_credential =
      member(ready, "ui-passkey", session, access.Operator)
    let signed = sign_in_as(port, member_credential)
    let page = passkey_page(port, signed.page)
    assert page.status == 403

    // The owner's live registration challenge, posted with the member's own
    // cookie and nonce, registers nothing for either of them.
    let owner = sign_in(port, credential)
    let live = attribute(passkey_page(port, owner.page).body, "data-challenge")
    assert passkey_register(port, signed.page, live, "A").1.status == 403
    assert manager.list_passkeys(ready.registry, bearer_digest(credential))
      == Ok([])
  })
}

// The label is judged by the catalogue's rule and a blank one is "Passkey".
pub fn a_passkey_label_is_judged_and_defaults_test() {
  fixture(fn(ready, port, credential) {
    let signed = sign_in(port, credential)
    let register = fn(label) {
      let page = passkey_page(port, signed.page)
      let challenge = attribute(page.body, "data-challenge")
      passkey_register(port, signed.page, challenge, label).1.status
    }

    // A control character never parses, a name too long is refused by the
    // catalogue's rule, a blank label defaults, and a name of
    // spaces and punctuation is kept.
    assert register("bad\tlabel") == 400
    assert label_refused_keeps_the_challenge(port, signed)
    assert register(string.repeat("x", 33)) == 403
    assert register("  ") == 303
    assert register("Work laptop (2026)") == 303
    let assert Ok(held) =
      manager.list_passkeys(ready.registry, bearer_digest(credential))
      as "the passkeys are listed"
    assert list.sort(list.map(held, fn(row) { row.label }), string.compare)
      == ["Kept", "Passkey", "Work laptop (2026)"]
  })
}

// A label the catalogue refuses does not spend the challenge: the same
// challenge registers once the label is corrected.
fn label_refused_keeps_the_challenge(port: Int, signed: Signed) -> Bool {
  let page = passkey_page(port, signed.page)
  let challenge = attribute(page.body, "data-challenge")
  let first =
    passkey_register(port, signed.page, challenge, string.repeat("x", 33))
  let second = passkey_register(port, signed.page, challenge, "Kept")
  first.1.status == 403 && second.1.status == 303
}

// An ES256 key is the only kind accepted: a registration with another curve's
// key writes nothing.
pub fn a_passkey_of_another_curve_is_refused_test() {
  fixture(fn(ready, port, credential) {
    let signed = sign_in(port, credential)
    let page = passkey_page(port, signed.page)
    let challenge = attribute(page.body, "data-challenge")
    let #(_, other) = ec.generate_key_pair(ec.P384)
    let assert Ok(der) = ec.public_key_to_der(other) as "the key has DER"
    let credential_id = token.production_entropy()(32)
    let answer =
      post_form(
        port,
        "/ui/p/" <> page_key(signed.page) <> "/passkey",
        [
          #("nonce", signed.page.nonce),
          #("id", base64url(credential_id)),
          #(
            "cdj",
            base64url(passkey_client_data(
              "webauthn.create",
              challenge,
              passkey_address(port),
            )),
          ),
          #("ad", base64url(passkey_attested(credential_id, 69))),
          #("pk", base64url(der)),
          #("label", "Other"),
        ],
        [#("cookie", "loom_ui=" <> signed.page.cookie)],
      )
    assert answer.status == 403
    assert manager.list_passkeys(ready.registry, bearer_digest(credential))
      == Ok([])
  })
}

// The daemon's two new scripts and the sign-in link on the root page are served.
pub fn the_passkey_scripts_and_root_link_are_served_test() {
  fixture(fn(_, port, _) {
    let script = fn(name) {
      get(port, "/ui/assets/" <> name, [
        host(port),
        #("sec-fetch-site", "same-origin"),
      ])
    }
    let signin = script("web_view_signin.js")
    assert signin.status == 200
    assert string.contains(signin.body, "userVerification")
    assert string.contains(signin.body, "navigator.credentials.get")
    let register = script("web_view_passkey.js")
    assert register.status == 200
    assert string.contains(register.body, "navigator.credentials.create")
    assert string.contains(register.body, "alg: -7")
    assert string.contains(register.body, "attestation: \"none\"")
    assert string.contains(register.body, "loom-page-nonce.")
    let root = get(port, "/", [host(port), #("sec-fetch-site", "none")])
    assert string.contains(root.body, "href=\"/ui/signin\"")
  })
}

// The home's passkeys capability is the owner's operating page's, and its
// registration link is a fresh home's.
pub fn the_passkeys_capability_is_the_owners_operating_pages_test() {
  fixture(fn(ready, _, _) {
    let owner = ready.owner
    let member =
      access.Principal(
        id: "someone",
        display_name: "Someone",
        kind: access.MemberPrincipal,
      )
    let read = fn(deliver) { deliver(passkeys.Listed([])) }
    let remove = fn(_) { passkeys.Removed }
    let capability = fn(principal, ceiling, origin) {
      ui_socket.home_passkeys_capability(
        principal,
        ceiling,
        origin,
        "key",
        read,
        remove,
      )
    }
    let assert Some(fresh) =
      capability(owner, access.Operator, ui_sessions.Fresh)
    assert fresh.add == Some("/ui/p/key/passkey")
    let assert Some(resumed) =
      capability(owner, access.Operator, ui_sessions.Resumed)
    assert resumed.add == None
    assert capability(owner, access.Observer, ui_sessions.Fresh) == None
    assert capability(member, access.Operator, ui_sessions.Fresh) == None
  })
}

// Removal is the owner's, names the passkey by fingerprint, and removes only
// that one; a stale or unknown fingerprint is `NotFound`.
pub fn an_owner_removes_a_passkey_by_fingerprint_test() {
  fixture(fn(ready, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let standing = owner_standing(ready, credential, access.Operator)
    let fingerprint = access.passkey_fingerprint(authenticator.id)

    // The listing names it by fingerprint and label and by nothing else.
    let assert passkeys.Listed([row]) =
      ui_socket.passkeys_read(standing, page_open)
      as "the owner's passkeys are read"
    assert row.fingerprint == fingerprint
    assert row.label == "Phone"

    // An observer-ceiling page, a page that ended and an unknown fingerprint
    // remove nothing.
    let watching = owner_standing(ready, credential, access.Observer)
    assert ui_socket.remove_passkey_for(
        watching,
        ready.epoch,
        page_open,
        fingerprint,
      )
      == passkeys.Declined(passkeys.NotAllowed)
    assert ui_socket.remove_passkey_for(
        standing,
        ready.epoch,
        fn() { Error(Nil) },
        fingerprint,
      )
      == passkeys.Declined(passkeys.Unavailable)
    assert ui_socket.remove_passkey_for(
        standing,
        ready.epoch,
        page_open,
        "0000000000000000",
      )
      == passkeys.Declined(passkeys.NotFound)
    assert ui_socket.remove_passkey_for(
        standing,
        "another-daemon",
        page_open,
        fingerprint,
      )
      == passkeys.Declined(passkeys.Unavailable)

    // The owner's own removes it, and a browser holding it can sign in no more.
    assert ui_socket.remove_passkey_for(
        standing,
        ready.epoch,
        page_open,
        fingerprint,
      )
      == passkeys.Removed
    assert ui_socket.passkeys_read(standing, page_open) == passkeys.Listed([])
    let challenge = attribute(signin_page(port).body, "data-challenge")
    assert passkey_assert(port, authenticator, challenge, 1, 5).status == 401
  })
}

// A member's page reads no passkey and removes none, whatever it asks.
pub fn a_member_reads_and_removes_no_passkey_test() {
  fixture(fn(ready, port, credential) {
    let #(_, authenticator) = registered_passkey(port, credential)
    let session = create_session(ready, "member-reads", 1302)
    let _ = member(ready, "ui-reader", session, access.Operator)
    let #(standing, _) = standing_of(ready, "ui-reader", access.Operator)
    assert ui_socket.passkeys_read(standing, page_open) == passkeys.Unread
    assert ui_socket.remove_passkey_for(
        standing,
        ready.epoch,
        page_open,
        access.passkey_fingerprint(authenticator.id),
      )
      == passkeys.Declined(passkeys.NotAllowed)
  })
}

// A listing runs under a deadline: one that stalls is answered `Unreadable` when
// the deadline passes, and a quick one is answered as it is (protocol-change/132).
pub fn a_stalled_folder_listing_is_answered_unreadable_at_its_deadline_test() {
  let answers = process.new_subject()
  let listing = folder_browse.Listing([], [], folder_browse.Whole)

  ui_socket.browse_within(
    fn() {
      process.sleep(2000)
      Ok(listing)
    },
    100,
    process.send(answers, _),
  )
  assert process.receive(answers, 1500) == Ok(Error(folder_browse.Unreadable))

  ui_socket.browse_within(fn() { Ok(listing) }, 1000, process.send(answers, _))
  assert process.receive(answers, 1500) == Ok(Ok(listing))
}
