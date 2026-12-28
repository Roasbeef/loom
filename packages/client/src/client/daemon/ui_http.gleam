//// The web view's request checks and response headers (protocol-change/051),
//// as pure functions of a request.
////
//// A page served from loopback is reachable by every other page the same
//// browser loads, so the loopback bind that protects the v2 sockets does
//// not protect the view. These checks are what does. Each is a function of
//// the request alone, generic over its body, so the tests can hand them any
//// header a browser, a rebinding attacker or a program that is not a
//// browser might send, without a listener. `client/daemon/server` applies
//// them in the order 051 gives: the host first, then the check that belongs
//// to the route, then the cookie.
////
//// The host check resolves the request to one `PageOrigin`
//// (protocol-change/052): `Loopback`, a loopback `Host` exactly as 051
//// admits it, or `Remote`, a `Host` that names one of the `https` origins
//// the owner listed in `[daemon] ui_origins`. Every later rule that differs
//// between the two is a function of that one value and never of a second
//// input: the `Origin` a socket upgrade must present, the cookie's name and
//// its `Secure` attribute, and the socket scheme the content security policy
//// names. So a request admitted as `Remote` can never be handed a loopback
//// cookie or be checked against a loopback origin. No `X-Forwarded-*` or
//// `Forwarded` header is read anywhere, because the daemon cannot tell a
//// proxy's header from one any local process wrote.
////
//// ## Flow
////
//// `page_origin` → `route` → `navigation_allowed` → `secured`
////
//// 1. `page_origin` resolves the request's `Host` to the one origin every later
////    rule reads.
//// 2. `route` reads the method and path into a `Route`, whose names the server
////    then checks.
//// 3. `navigation_allowed` and its siblings are the check that belongs to the
////    route's kind of request.
//// 4. `secured` puts the view's headers on whatever answer the server chose.

import client/daemon/ui_origin
import client/daemon/ui_sessions
import core/ids
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import storage/catalogue
import web_view/image
import web_view/page

/// The cookie that carries a UI session on a loopback origin.
pub const cookie_name = "loom_ui"

/// The cookie that carries a browser login (protocol-change/065) on a
/// loopback origin.
pub const login_cookie_name = "loom_login"

/// The cookie that carries a UI session on a listed `https` origin
/// (protocol-change/052, the addendum). The `__Secure-` prefix makes a
/// browser refuse the cookie unless it is `Secure` and was set over `https`.
pub const remote_cookie_name = "__Secure-loom_ui"

/// The cookie that carries a browser login on a listed `https` origin.
pub const remote_login_cookie_name = "__Secure-loom_login"

/// Which origin a `/ui` request was admitted under. The host check is the one
/// place this is decided, and every rule after it is chosen by it.
pub type PageOrigin {
  /// The request's `Host` is `127.0.0.1`, `[::1]`, `localhost` or a name under
  /// `.localhost`, with any port, as protocol-change/051 and the 052 addendum
  /// admit it. `host` is the header as the browser sent it.
  Loopback(host: String)

  /// The request's `Host` names this origin, one the owner listed in
  /// `[daemon] ui_origins` (protocol-change/052). It reached the daemon
  /// through a TLS proxy on the daemon's own host.
  Remote(origin: ui_origin.Origin)
}

/// One `/ui` request, by route.
///
/// A page and its socket live under the page key its UI session was given
/// at the exchange (`/ui/p/<key>`), which is also the path its cookie is
/// scoped to (protocol-change/051, the operator addendum). The exchange and
/// the assets carry no key.
pub type Route {
  /// `GET /ui/p/<key>/sessions/<id>`: the page.
  Page(key: String, session_id: String)

  /// `GET /ui/sessions/<id>?ticket=<ticket>`: the ticket exchange.
  Exchange(session_id: String, ticket: String)

  /// `GET /ui/p/<key>/sessions/<id>/ws`: the component's socket. `nonce`
  /// is the socket URL's `csrf-token`, the page nonce the tab kept.
  Socket(key: String, session_id: String, nonce: Option(String))

  /// `GET /ui/p/<key>/sessions/<id>/image/<ref>/<position>`: one image of the
  /// page's transcript. `ref` is a row's name and `position` an image's place
  /// in the row (protocol-change/051, the addendum on images). Neither is
  /// trusted: the page answers for a name and place it drew and no other.
  Image(key: String, session_id: String, ref: String, position: Int)

  /// `GET /ui/p/<key>/orchestrators/<name>/sessions/<id>/image/<ref>/<position>`:
  /// one image of a relayed session's live page (protocol-change/108). It is the
  /// local route's address under the relayed document, which is where the page's
  /// relative image address resolves. The checks are the relayed page's own, and
  /// the bounds are the local route's.
  RelayedImage(
    key: String,
    orchestrator: String,
    session_id: String,
    ref: String,
    position: Int,
  )

  /// One bounded text page of an immutable result, behind its page grant.
  ResultPage(key: String, session_id: String, ref: ids.EntryId, index: Int)

  /// An explicit download of that result's complete stored JSON record.
  ResultDownload(key: String, session_id: String, ref: ids.EntryId)

  /// `GET /ui/home?ticket=<ticket>`: the home page's ticket exchange
  /// (protocol-change/065).
  HomeExchange(ticket: String)

  /// `GET /ui/p/<key>/home`: the home page.
  HomePage(key: String)

  /// The bytes of one version of a project's shared file, for the home page's
  /// viewer.
  SharedFile(
    /// The page's key.
    key: String,
    /// The project's id.
    project: String,
    /// The version's number.
    version: Int,
  )

  /// `GET /ui/p/<key>/orchestrators/<name>/sessions/<id>`: the page of a
  /// session that runs on another orchestrator (protocol-change/094). The router
  /// has already checked that `orchestrator` has the grammar of a configured key
  /// and `session_id` is a canonical identity; whether the key is configured is
  /// the server's to check.
  RelayedPage(key: String, orchestrator: String, session_id: String)

  /// `GET /ui/p/<key>/orchestrators/<name>/sessions/<id>/ws`: the relayed page's
  /// socket, with the nonce as the socket URL's `csrf-token`.
  RelayedSocket(
    key: String,
    orchestrator: String,
    session_id: String,
    nonce: Option(String),
  )

  /// `GET /ui/p/<key>/home/ws`: the home component's socket, with the nonce
  /// as the socket URL's `csrf-token`.
  HomeSocket(key: String, nonce: Option(String))

  /// `GET /ui/l/<key>/home`: the fixed resume page, which posts the login nonce
  /// the browser kept to the same address.
  LoginPage(key: String)

  /// `POST /ui/l/<key>/home`: a browser login asks for a home page.
  LoginResume(key: String)

  /// `GET /ui/signin`: the passkey sign-in page (protocol-change/127), which
  /// needs no login and carries a challenge.
  SigninPage

  /// `POST /ui/signin`: a passkey assertion, which signs a browser in.
  SigninSubmit

  /// `GET /ui/p/<key>/passkey`: the registration page of an owner's fresh home.
  PasskeyPage(key: String)

  /// `POST /ui/p/<key>/passkey`: a passkey registration.
  PasskeySubmit(key: String)

  /// `GET /ui/claim`: the fixed claim form.
  ClaimPage

  /// `POST /ui/claim`: the browser claim (protocol-change/065, PR 9).
  ClaimSubmit

  /// `GET /ui/admin?ticket=<ticket>`: the admin page's ticket exchange
  /// (protocol-change/065, the fifth pull request).
  AdminExchange(ticket: String)

  /// `GET /ui/p/<key>/admin`: the admin page.
  AdminPage(key: String)

  /// `GET /ui/p/<key>/admin/ws`: the admin component's socket, with the nonce
  /// as the socket URL's `csrf-token`.
  AdminSocket(key: String, nonce: Option(String))

  /// `POST /ui/sessions/<id>`, `POST /ui/home` or `POST /ui/admin`: the press
  /// on an exchange's confirmation, which carries the ticket in its form body
  /// and never in the URL (protocol-change/051, the addendum on links from
  /// another app). `exchange` is the one the path names.
  ConfirmedExchange(exchange: ui_sessions.Exchange)

  /// `GET /`: the forwarder page (protocol-change/052, the addendum on
  /// `.localhost` names and the root page). It is the one route outside `/ui`
  /// and it holds no credential.
  Root

  /// `GET /ui/assets/<name>`, for one of the fixed asset names.
  Asset(asset: Asset)

  /// Anything else under `/ui`.
  Unknown
}

/// The fixed list of assets.
pub type Asset {
  /// Lustre's client runtime.
  Runtime

  /// The page's stylesheet.
  Stylesheet

  /// The exchange page's script.
  EnterScript

  /// The session page's script.
  PageScript

  /// The resume page's script, which posts the login nonce.
  ResumeScript

  /// The root page's script, which forwards to a remembered login.
  RootScript

  /// The passkey sign-in page's script (protocol-change/127).
  SigninScript

  /// The passkey registration page's script.
  PasskeyScript

  /// The client components' bundle.
  Client

  /// The tab icon, an SVG.
  Favicon

  /// The isolated Mermaid child-frame document.
  MermaidFrame

  /// The isolated Mermaid renderer script.
  MermaidScript
}

/// The most images one row may carry that the route will ask the page for.
/// A person's message and a tool's result hold a handful; the bound keeps a
/// request from naming a position no row could have.
pub const max_position = 256

/// Routes a web view request, `/ui` or the root; every route is a `GET` except
/// the login's resume, the claim's submission and the three exchanges'
/// confirmed presses, which are `POST`s. The session ID is returned as the path gave it; the caller
/// parses it as a canonical ID before using it. The home's three routes and the
/// admin page's three name no session (protocol-change/065).
///
/// ## Examples
///
/// ```gleam
/// // ui_http.route(request) == ui_http.Socket("0198...")
/// ```
pub fn route(request: Request(body)) -> Route {
  // This branch resolves request method request path_segments request before the operation continues.
  case request.method, request.path_segments(request) {
    http.Get, [] -> Root

    // Only the exchange lives at the unkeyed session path. A page asked for
    // there has no key, so no cookie scoped to a key reaches it.
    http.Get, ["ui", "sessions", id] ->
      // This branch resolves query request ticket before the operation continues.
      case query(request, "ticket") {
        Some(ticket) -> Exchange(id, ticket)
        None -> Unknown
      }

    http.Post, ["ui", "sessions", id] ->
      ConfirmedExchange(ui_sessions.SessionExchange(id))
    http.Get, ["ui", "p", key, "sessions", id] -> Page(key, id)
    http.Get, ["ui", "p", key, "sessions", id, "ws"] ->
      Socket(key, id, query(request, "csrf-token"))
    http.Get, ["ui", "p", key, "sessions", id, "image", ref, position] ->
      // This branch resolves image plausible_ref ref int parse position before the operation continues.
      case image.plausible_ref(ref), int.parse(position) {
        True, Ok(place) if place >= 0 && place < max_position ->
          Image(key, id, ref, place)
        _, _ -> Unknown
      }

    http.Get, ["ui", "p", key, "sessions", id, "result", ref, "page", index] ->
      // This branch resolves ids parse_entry_id ref int parse index before the operation continues.
      case ids.parse_entry_id(ref), int.parse(index) {
        Ok(ref), Ok(index) if index >= 0 && index < 2098 ->
          ResultPage(key, id, ref, index)
        _, _ -> Unknown
      }

    http.Get, ["ui", "p", key, "sessions", id, "result", ref, "download"] ->
      // This branch resolves ids parse_entry_id ref before the operation continues.
      case ids.parse_entry_id(ref) {
        Ok(ref) -> ResultDownload(key, id, ref)
        Error(_) -> Unknown
      }

    http.Get, ["ui", "home"] ->
      // This branch resolves query request ticket before the operation continues.
      case query(request, "ticket") {
        Some(ticket) -> HomeExchange(ticket)
        None -> Unknown
      }

    http.Post, ["ui", "home"] -> ConfirmedExchange(ui_sessions.HomeExchange)
    http.Get, ["ui", "p", key, "home"] -> HomePage(key)

    // One shared file of a project, for the owner's viewer
    // (protocol-change/051, the addendum on shared files).
    http.Get, ["ui", "p", key, "projects", project, "files", version] ->
      // The number is bounded by what parses, and the id is looked up as is.
      case int.parse(version) {
        Ok(number) if number > 0 -> SharedFile(key, project, number)
        Ok(_) | Error(Nil) -> Unknown
      }
    http.Get, ["ui", "p", key, "orchestrators", name, "sessions", id] ->
      // This branch resolves relayed_target name id before the operation continues.
      case relayed_target(name, id) {
        True -> RelayedPage(key, name, id)
        False -> Unknown
      }

    http.Get,
      [
        "ui",
        "p",
        key,
        "orchestrators",
        name,
        "sessions",
        id,
        "image",
        ref,
        position,
      ]
    ->
      // The relayed page's image has the local route's bounds on the reference
      // and the place, and the relayed page's grammar on the names.
      case
        relayed_target(name, id),
        image.plausible_ref(ref),
        int.parse(position)
      {
        True, True, Ok(place) if place >= 0 && place < max_position ->
          RelayedImage(key, name, id, ref, place)
        _, _, _ -> Unknown
      }

    http.Get, ["ui", "p", key, "orchestrators", name, "sessions", id, "ws"] ->
      // This branch resolves relayed_target name id before the operation continues.
      case relayed_target(name, id) {
        True -> RelayedSocket(key, name, id, query(request, "csrf-token"))
        False -> Unknown
      }

    http.Get, ["ui", "p", key, "home", "ws"] ->
      HomeSocket(key, query(request, "csrf-token"))
    http.Get, ["ui", "l", key, "home"] -> LoginPage(key)
    http.Post, ["ui", "l", key, "home"] -> LoginResume(key)
    http.Get, ["ui", "claim"] -> ClaimPage
    http.Post, ["ui", "claim"] -> ClaimSubmit
    http.Get, ["ui", "signin"] -> SigninPage
    http.Post, ["ui", "signin"] -> SigninSubmit
    http.Get, ["ui", "p", key, "passkey"] -> PasskeyPage(key)
    http.Post, ["ui", "p", key, "passkey"] -> PasskeySubmit(key)

    http.Get, ["ui", "admin"] ->
      // This branch resolves query request ticket before the operation continues.
      case query(request, "ticket") {
        Some(ticket) -> AdminExchange(ticket)
        None -> Unknown
      }

    http.Post, ["ui", "admin"] -> ConfirmedExchange(ui_sessions.AdminExchange)
    http.Get, ["ui", "p", key, "admin"] -> AdminPage(key)
    http.Get, ["ui", "p", key, "admin", "ws"] ->
      AdminSocket(key, query(request, "csrf-token"))
    http.Get, ["ui", "assets", name] ->
      // This branch resolves name before the operation continues.
      case name {
        _ if name == page.runtime_asset -> Asset(Runtime)
        _ if name == page.stylesheet_asset -> Asset(Stylesheet)
        _ if name == page.enter_asset -> Asset(EnterScript)
        _ if name == page.page_asset -> Asset(PageScript)
        _ if name == page.resume_asset -> Asset(ResumeScript)
        _ if name == page.root_asset -> Asset(RootScript)
        _ if name == page.signin_asset -> Asset(SigninScript)
        _ if name == page.passkey_asset -> Asset(PasskeyScript)
        _ if name == page.client_asset -> Asset(Client)
        _ if name == page.favicon_asset -> Asset(Favicon)
        _ if name == page.mermaid_frame_asset -> Asset(MermaidFrame)
        _ if name == page.mermaid_script_asset -> Asset(MermaidScript)
        _ -> Unknown
      }

    _, _ -> Unknown
  }
}

/// Whether a relayed route names something a configured orchestrator could hold:
/// a key in the grammar of every `[orchestrators.<name>]` key
/// (`catalogue.is_profile_name`) and a session identity in its canonical text.
/// Anything else is `Unknown`, so no route parameter that is not one reaches a
/// handler (protocol-change/094).
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.relayed_target("box", "0198c0de-0000-7000-8000-000000000001")
/// assert !ui_http.relayed_target("Box/..", "0198c0de-0000-7000-8000-000000000001")
/// ```
pub fn relayed_target(orchestrator: String, session_id: String) -> Bool {
  catalogue.is_profile_name(orchestrator)
  // This branch resolves ids parse_session_id session_id before the operation continues.
  && case ids.parse_session_id(session_id) {
    Ok(parsed) -> ids.session_id_to_string(parsed) == session_id
    Error(_) -> False
  }
}

fn query(request: Request(body), name: String) -> Option(String) {
  request.get_query(request)
  |> result.unwrap([])
  |> list.key_find(name)
  |> option.from_result
}

/// Resolves the request's `Host` to the origin it is admitted under, or
/// refuses it. A loopback name is `Loopback`, exactly as `loopback_host`
/// says. Any other `Host` is `Remote` only when it names one of `allowed`,
/// the owner's `[daemon] ui_origins`, compared case-insensitively and with
/// the port required to match the origin's (`ui_origin.names_host`).
///
/// This is the DNS rebinding defence as well as the remote admission: a
/// rebinding page reaches the listener under its own name, which is neither
/// loopback nor listed. No forwarded header is consulted.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.page_origin(request, []) == Ok(ui_http.Loopback("127.0.0.1:4000"))
/// ```
pub fn page_origin(
  request: Request(body),
  allowed: List(ui_origin.Origin),
) -> Result(PageOrigin, Nil) {
  loopback_host(request)
  |> result.map(Loopback)
  |> result.lazy_or(fn() {
    use host <- result.try(request.get_header(request, "host"))
    list.find(allowed, ui_origin.names_host(_, host))
    |> result.map(Remote)
  })
}

/// The request's `Host` when it names loopback, with any port.
///
/// A name is loopback when it is `127.0.0.1`, `[::1]`, `localhost`, or one or
/// more DNS labels followed by `.localhost` (RFC 6761 section 6.3), compared
/// lowercased. The last is what lets an operator keep a stable name such as
/// `loom.localhost` beside a fixed `[daemon] bind` port. It is safe for the
/// reason the other names are: Chrome and Firefox resolve every `*.localhost`
/// name to loopback themselves and never ask DNS, so a page cannot rebind one
/// to a remote address. A name that merely contains `localhost`
/// (`localhost.evil.example`), ends in a dot (`evil.example.localhost.`), has
/// an empty label, or has a label that is not a DNS label is refused.
///
/// The listener binds only loopback, and a browser that reaches it through
/// a local forward presents the forward's port, so the port is not checked.
/// The name is: a DNS rebinding attack reaches the listener under its own
/// host name, and is refused here.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.loopback_host(request) == Ok("127.0.0.1:4000")
/// // A request with `Host: loom.localhost:7440` is also Ok.
/// ```
pub fn loopback_host(request: Request(body)) -> Result(String, Nil) {
  use host <- result.try(request.get_header(request, "host"))

  // Split host into name and port components, handling IPv6 bracket syntax.
  let name = case string.split_once(host, "]") {
    // A bracketed IPv6 literal, with or without a port after the bracket.
    Ok(#(literal, rest)) -> #(literal <> "]", rest)
    Error(Nil) ->
      // This branch resolves string split_once host before the operation continues.
      case string.split_once(host, ":") {
        Ok(#(name, port)) -> #(name, ":" <> port)
        Error(Nil) -> #(host, "")
      }
  }

  // Verify that the host is a recognized loopback name and carries a valid port.
  case loopback_name(name.0) && valid_port(name.1) {
    True -> Ok(host)
    False -> Error(Nil)
  }
}

/// Checks whether the hostname is an approved loopback target (IPv4, IPv6, localhost, or sub-localhost).
fn loopback_name(name: String) -> Bool {
  let ascii = string.byte_size(name) == string.length(name)
  let lowered = string.lowercase(name)
  ascii
  && {
    lowered == "127.0.0.1"
    || lowered == "[::1]"
    || lowered == "localhost"
    || under_localhost(lowered)
  }
}

// The longest host name DNS allows, in text form without a trailing dot.
const max_name_length = 253

// The longest DNS label.
const max_label_length = 63

/// Validates that a hostname consists of valid DNS labels under the .localhost domain.
fn under_localhost(name: String) -> Bool {
  // Test for .localhost suffix before validating individual DNS labels.
  case string.ends_with(name, ".localhost") {
    False -> False
    True -> {
      let labels =
        string.drop_end(name, string.length(".localhost"))
        |> string.split(".")
      string.length(name) <= max_name_length && list.all(labels, dns_label)
    }
  }
}

/// Validates an individual DNS label according to RFC 1123 format rules.
fn dns_label(label: String) -> Bool {
  let letters = string.to_graphemes(label)
  letters != []
  && list.length(letters) <= max_label_length
  && list.all(letters, fn(letter) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789-", letter)
  })
  && !string.starts_with(label, "-")
  && !string.ends_with(label, "-")
}

/// Validates that an optional port suffix has valid numeric syntax.
fn valid_port(suffix: String) -> Bool {
  // This branch resolves suffix before the operation continues.
  case suffix {
    "" -> True
    ":" <> digits ->
      digits != ""
      && string.length(digits) <= 5
      && list.all(string.to_graphemes(digits), fn(digit) {
        string.contains("0123456789", digit)
      })
    _ -> False
  }
}

/// Whether the ticket exchange may redeem at once: `Sec-Fetch-Site` is `none`
/// (a link pasted into the address bar, or opened from a bookmark) or
/// `same-origin`.
///
/// A top-level navigation sends no `Origin`, so this is the exchange's
/// cross-site check. The ticket itself is the CSRF secret; this keeps another
/// site from driving the browser through the exchange. A link that fails it is
/// not refused outright: a phone's camera, a QR scanner and a chat app open
/// links as `cross-site` or with no header, so the exchange answers with a
/// confirmation instead, and only its same-origin press (`same_origin_post`)
/// redeems (protocol-change/051, the addendum on links from another app).
///
/// ## Examples
///
/// ```gleam
/// // ui_http.exchange_allowed(request)
/// ```
pub fn exchange_allowed(request: Request(body)) -> Bool {
  navigation_allowed(request)
}

/// Whether a navigation to a keyed page may proceed: `Sec-Fetch-Site` is
/// `same-origin`, the exchange page's move or a reload, or `none`, a link
/// or bookmark opened from outside a page. A missing header, `same-site`
/// (another loopback port) or `cross-site` is refused, so no other page can
/// put the keyed page in front of the person.
///
/// The image route asks the same question. The page's own `<img>` is
/// `same-origin`, and an image opened on its own is `none`; another page's
/// `<img src>` aimed at the daemon is `same-site` or `cross-site` and is
/// refused, so another origin cannot have the browser fetch the person's
/// images on its behalf (and the cookie, which is `SameSite=Strict`, would
/// not go with it in any case).
///
/// ## Examples
///
/// ```gleam
/// // ui_http.navigation_allowed(request)
/// ```
pub fn navigation_allowed(request: Request(body)) -> Bool {
  // This branch resolves request get_header request sec fetch site before the operation continues.
  case request.get_header(request, "sec-fetch-site") {
    Ok("none") | Ok("same-origin") -> True
    Ok(_) | Error(Nil) -> False
  }
}

/// Whether the sign-in page may be opened by this request: either a navigation
/// `navigation_allowed` admits, or any top-level document navigation whatever
/// its `Sec-Fetch-Site`, which is `Sec-Fetch-Mode: navigate` together with
/// `Sec-Fetch-Dest: document`.
///
/// Only the sign-in page asks this question. It exists for a phone that has no
/// login, and its owner reaches it by tapping a link in another app (a chat
/// app's in-app browser, Messages, an email), which a browser marks
/// `cross-site`. The page carries no authority: it draws a challenge the
/// daemon issued for the visit and answers nothing about the person. What the
/// check protects is that a challenge is issued only to a navigation, so no
/// other page can fill the table by fetching the address, and a script on
/// another page cannot make a top-level navigation silently: `fetch`,
/// `XMLHttpRequest`, `<img>`, `<iframe>` and `<script>` carry another mode or
/// destination and are refused. A site that opens many top-level windows is
/// bounded by the challenge table, which replaces only a challenge of the same
/// kind at its limit (`ui_sessions.challenge`). Every other page, which carries
/// or creates authority, keeps `navigation_allowed`.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.signin_navigation_allowed(request)
/// ```
pub fn signin_navigation_allowed(request: Request(body)) -> Bool {
  // This branch resolves the ordinary first-party check before the headers
  // that name a top-level document navigation are read.
  case navigation_allowed(request) {
    True -> True
    False ->
      case
        request.get_header(request, "sec-fetch-mode"),
        request.get_header(request, "sec-fetch-dest")
      {
        Ok("navigate"), Ok("document") -> True
        Ok(_), Ok(_) | Ok(_), Error(Nil) | Error(Nil), Ok(_) -> False
        Error(Nil), Error(Nil) -> False
      }
  }
}

/// Whether a state-changing request came from this origin's own page:
/// `Sec-Fetch-Site` is `same-origin` and nothing else. The login's resume is a
/// `POST` from the resume page, and an exchange's confirmed press is a `POST`
/// from its confirmation, both this origin's, so a link another page
/// followed, a form another page posted and a request with no such header (a
/// program that is not a browser, or one that cannot be trusted to say) are all
/// refused, `none` included: nobody types a `POST`.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.same_origin_post(request)
/// ```
pub fn same_origin_post(request: Request(body)) -> Bool {
  // This branch resolves request get_header request sec fetch site before the operation continues.
  case request.get_header(request, "sec-fetch-site") {
    Ok("same-origin") -> True
    Ok(_) | Error(Nil) -> False
  }
}

/// The most bytes the resume form's body may hold.
pub const max_form_bytes = 1024

/// The most bytes a passkey form's body may hold (protocol-change/127). A
/// registration posts a credential id of up to 512 characters, authenticator
/// data and a key, each in base64url, and a label: well under this.
pub const max_passkey_form_bytes = 4096

/// Whether the request declares a body the resume may read: a `Content-Length`
/// of at most `max_form_bytes`, no `Transfer-Encoding` (a chunked body has no
/// length to bound before it is read), and the URL-encoded form type a form
/// posts. The caller reads the body only after this holds, so an oversized or
/// unbounded one is refused unread.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.form_declared(request)
/// ```
pub fn form_declared(request: Request(body)) -> Bool {
  form_declared_within(request, max_form_bytes)
}

/// `form_declared` for a form that may hold up to `limit` bytes: the passkey
/// forms, whose fields are longer than a nonce or a ticket.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.form_declared_within(request, ui_http.max_passkey_form_bytes)
/// ```
pub fn form_declared_within(request: Request(body), limit: Int) -> Bool {
  // Parse and bound the Content-Length header value.
  let length = case request.get_header(request, "content-length") {
    Ok(text) -> int.parse(text) |> result.unwrap(limit + 1)
    Error(Nil) -> limit + 1
  }

  let chunked = result.is_ok(request.get_header(request, "transfer-encoding"))

  // Verify that Content-Type specifies form-urlencoded encoding.
  let kind = case request.get_header(request, "content-type") {
    Ok(text) -> string.lowercase(text) == "application/x-www-form-urlencoded"
    Error(Nil) -> False
  }

  length >= 0 && length <= limit && !chunked && kind
}

/// The login nonce a resume form posted: a body of exactly one field, `nonce`,
/// whose value is 64 lowercase hexadecimal digits. Anything else, a second
/// field included, is not a resume.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.posted_nonce(<<"nonce=00...">>)
/// ```
pub fn posted_nonce(body: BitArray) -> Result(String, Nil) {
  posted_secret(body, "nonce")
}

/// The ticket an exchange's confirmation posted: a body of exactly one field,
/// `ticket`, whose value is 64 lowercase hexadecimal digits, the shape every
/// ticket is minted in. Anything else is not a confirmation, and is refused
/// before the ticket table is asked.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.posted_ticket(<<"ticket=00...">>)
/// ```
pub fn posted_ticket(body: BitArray) -> Result(String, Nil) {
  posted_secret(body, "ticket")
}

/// Extracts a 64-character lowercase hex secret parameter from URL-encoded form data.
fn posted_secret(body: BitArray, name: String) -> Result(String, Nil) {
  use text <- result.try(bit_array.to_string(body))
  use fields <- result.try(uri.parse_query(text))

  // Match on parsed fields ensuring exactly one field matching the requested parameter name.
  case fields {
    [#(field, value)] if field == name ->
      // This branch resolves string byte_size value 64 lowercase_hex value before the operation continues.
      case string.byte_size(value) == 64 && lowercase_hex(value) {
        True -> Ok(value)
        False -> Error(Nil)
      }

    _ -> Error(Nil)
  }
}

fn lowercase_hex(value: String) -> Bool {
  list.all(string.to_graphemes(value), fn(digit) {
    string.contains("0123456789abcdef", digit)
  })
}

/// The fields of a passkey form, from the body it posted: exactly the names in
/// `encoded`, each once with a value of 1 to 2048 base64url characters, and
/// exactly the names in `typed`, each once with a value of at most 256 bytes
/// and no control character, and no other field. The answer maps each name to
/// its value as sent, for the caller to decode and judge; nothing is looked up
/// here.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.posted_fields(<<"id=AAAA&label=Phone">>, ["id"], ["label"])
/// ```
pub fn posted_fields(
  body: BitArray,
  encoded: List(String),
  typed: List(String),
) -> Result(Dict(String, String), Nil) {
  use text <- result.try(bit_array.to_string(body))
  use fields <- result.try(uri.parse_query(text))
  let names = list.append(encoded, typed)
  let found = dict.from_list(fields)

  // Each expected name once and no other, so a repeated or extra field is not a
  // passkey form.
  let exact =
    list.length(fields) == list.length(names)
    && dict.size(found) == list.length(names)
    && list.all(names, dict.has_key(found, _))
  let valid =
    list.all(encoded, field_holds(found, _, base64url_value))
    && list.all(typed, field_holds(found, _, typed_value))

  // The shape and every value must hold, or the body is not a passkey form.
  case exact && valid {
    True -> Ok(found)
    False -> Error(Nil)
  }
}

/// Whether the posted field `name` is present and `holds` of its value.
fn field_holds(
  found: Dict(String, String),
  name: String,
  holds: fn(String) -> Bool,
) -> Bool {
  dict.get(found, name) |> result.map(holds) |> result.unwrap(False)
}

/// One to 2048 base64url characters.
fn base64url_value(value: String) -> Bool {
  let size = string.byte_size(value)
  size >= 1
  && size <= 2048
  && list.all(string.to_graphemes(value), fn(char) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
      char,
    )
  })
}

/// At most 256 bytes and no control character.
fn typed_value(value: String) -> Bool {
  string.byte_size(value) <= 256
  && list.all(string.to_utf_codepoints(value), fn(point) {
    string.utf_codepoint_to_int(point) >= 32
  })
}

/// The WebAuthn relying party id of a page: the host of its origin without a
/// port, lowercase. It is the name a passkey is bound to and the one whose hash
/// the authenticator data carries, so it is taken from the origin the request
/// was admitted under and never from a header the request adds.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.rp_id(ui_http.Loopback("localhost:4000")) == "localhost"
/// ```
pub fn rp_id(origin: PageOrigin) -> String {
  // A loopback `Host` is the one the browser sent; a listed origin's is the one
  // the owner listed.
  let host = case origin {
    Loopback(host) -> host
    Remote(listed) -> ui_origin.host(listed)
  }

  string.lowercase(host_name(host))
}

/// A `Host` without its port: a bracketed IPv6 literal ends at its bracket, and
/// any other name at its first colon.
fn host_name(host: String) -> String {
  // A literal's own colons are inside its brackets, so the bracket is looked for
  // first.
  case string.split_once(host, "]") {
    Ok(#(literal, _)) -> literal <> "]"
    Error(Nil) ->
      string.split_once(host, ":")
      |> result.map(fn(parts) { parts.0 })
      |> result.unwrap(host)
  }
}

/// The claim form's fields, from the body it posted: `token`, and optionally
/// `name`, each at most once and no other field. An empty `name` is no name, so
/// the claim keeps the one the inviter chose. The token is returned as sent, for
/// the caller to check the shape of before anything is looked up, and the name
/// is returned as sent, for the catalogue's rule to judge.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.posted_claim(<<"token=loomclaim_00&name=Alex">>)
///   == Ok(#("loomclaim_00", Some("Alex")))
/// ```
pub fn posted_claim(body: BitArray) -> Result(#(String, Option(String)), Nil) {
  use text <- result.try(bit_array.to_string(body))
  use fields <- result.try(uri.parse_query(text))

  // Match sorted claim fields allowing optional name beside mandatory token.
  case list.sort(fields, fn(a, b) { string.compare(a.0, b.0) }) {
    [#("name", name), #("token", token)] -> Ok(#(token, named(name)))
    [#("token", token)] -> Ok(#(token, None))
    _ -> Error(Nil)
  }
}

/// Named keeps this client decision explicit for its callers.
fn named(name: String) -> Option(String) {
  // This branch resolves name before the operation continues.
  case name {
    "" -> None
    given -> Some(given)
  }
}

/// Whether a WebSocket upgrade came from this origin: `Origin` is present and
/// is exactly the page's own address (`address`). For `Loopback` that is
/// `http://` and the request's host; for `Remote` it is the listed origin,
/// byte for byte, so an `http://` page on the listed name, which a network
/// attacker could serve, is refused, as is the listed name on another port.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.origin_matches(request, ui_http.Loopback("127.0.0.1:4000"))
/// ```
pub fn origin_matches(request: Request(body), origin: PageOrigin) -> Bool {
  // This branch resolves request get_header request origin before the operation continues.
  case request.get_header(request, "origin") {
    Ok(sent) -> sent == address(origin)
    Error(Nil) -> False
  }
}

/// The page's own address, scheme and authority, as a browser writes it in
/// `Origin`: `http://` and the host for `Loopback`, the listed `https` origin
/// for `Remote`. A link the page mints, such as a device sign-in link, starts
/// with it.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.address(ui_http.Loopback("127.0.0.1:4000"))
///   == "http://127.0.0.1:4000"
/// ```
pub fn address(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(host) -> "http://" <> host
    Remote(listed) -> ui_origin.to_string(listed)
  }
}

/// The origin the page's socket connects to, for the content security
/// policy's `connect-src`: `ws://` and the host for `Loopback`, `wss://` and
/// the listed host for `Remote`.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.socket_origin(ui_http.Loopback("127.0.0.1:4000"))
///   == "ws://127.0.0.1:4000"
/// ```
pub fn socket_origin(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(host) -> "ws://" <> host
    Remote(listed) -> "wss://" <> ui_origin.host(listed)
  }
}

/// The command that mints a sign-in link for a browser on this origin: `loom
/// ui` for a browser on the daemon's own machine, `loom ui --device` for one
/// that reaches it through a listed origin (protocol-change/052).
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.sign_in_command(ui_http.Loopback("127.0.0.1:4000"))
///   == "loom ui"
/// ```
pub fn sign_in_command(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(_) -> "loom ui"
    Remote(_) -> "loom ui --device"
  }
}

/// The name a UI session's cookie has on this origin: `loom_ui` on loopback,
/// `__Secure-loom_ui` on a listed origin. A request is looked up by the name
/// its origin implies and the other name is ignored, so a cookie set on one
/// kind of origin is never accepted on the other.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.session_cookie_name(ui_http.Loopback("127.0.0.1:4000"))
///   == "loom_ui"
/// ```
pub fn session_cookie_name(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(_) -> cookie_name
    Remote(_) -> remote_cookie_name
  }
}

/// The name a browser login's cookie has on this origin, chosen as
/// `session_cookie_name` chooses.
///
/// ## Examples
///
/// ```gleam
/// assert ui_http.login_cookie_name_for(ui_http.Loopback("127.0.0.1:4000"))
///   == "loom_login"
/// ```
pub fn login_cookie_name_for(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(_) -> login_cookie_name
    Remote(_) -> remote_login_cookie_name
  }
}

// The attributes after the path that only a listed origin carries. `Secure`
// keeps the cookie off plain `http`, which the `__Secure-` prefix also
// requires before a browser will store the cookie at all.
/// Transport keeps this client decision explicit for its callers.
fn transport(origin: PageOrigin) -> String {
  // This branch resolves origin before the operation continues.
  case origin {
    Loopback(_) -> ""
    Remote(_) -> "; Secure"
  }
}

/// The most `loom_ui` values a request is searched for. A browser sends one
/// per cookie whose path covers the request, which is one for a page opened
/// normally; the bound keeps a request stuffed with planted values from
/// costing a UI-session lookup each.
pub const max_session_cookies = 4

/// Every UI-session cookie value the request carries under the name its
/// origin implies (`session_cookie_name`), in the order the browser sent
/// them, up to `max_session_cookies`. The caller accepts the one whose UI
/// session is live under the page's key, so a value planted under a longer
/// path, which the browser sends first, cannot shadow the real one.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.session_cookies(request, origin) == ["planted", "real"]
/// ```
pub fn session_cookies(
  request: Request(body),
  origin: PageOrigin,
) -> List(String) {
  let name = session_cookie_name(origin)
  request.get_cookies(request)
  |> list.filter_map(fn(pair) {
    // This branch resolves pair 0 name before the operation continues.
    case pair.0 == name {
      True -> Ok(pair.1)
      False -> Error(Nil)
    }
  })
  |> list.take(max_session_cookies)
}

/// The most `loom_login` values a request is tried with. A browser sends one for
/// every login cookie whose path covers the request, which is one for a login
/// set normally, and sends a value planted under a longer path first. Four is
/// enough to pass over a few planted values and still reach the real one, and
/// the bound keeps a request stuffed with cookies from costing a chain
/// verification each.
pub const max_login_cookies = 4

/// Every login cookie value the request carries under the name its origin
/// implies (`login_cookie_name_for`), in the order the browser sent them, up
/// to `max_login_cookies`. The caller opens each in turn and takes the first
/// that verifies and holds for the request.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.login_cookies(request, origin) == ["planted", "real"]
/// ```
pub fn login_cookies(
  request: Request(body),
  origin: PageOrigin,
) -> List(String) {
  let name = login_cookie_name_for(origin)
  request.get_cookies(request)
  |> list.filter_map(fn(pair) {
    // This branch resolves pair 0 name before the operation continues.
    case pair.0 == name {
      True -> Ok(pair.1)
      False -> Error(Nil)
    }
  })
  |> list.take(max_login_cookies)
}

/// The `Set-Cookie` value for a browser login whose login key is `key`, with
/// the token `value`, ending `max_age` seconds from now.
///
/// It has the page cookie's attributes: `HttpOnly` keeps it from every script,
/// `SameSite=Strict` keeps a cross-site navigation from carrying it, and
/// `Path=/ui/l/<key>` keeps it off every path that does not name the login key,
/// on this port and on every other, since browsers do not scope a cookie by
/// port. It also has a `Max-Age`, the page cookie's one difference: the login
/// is the cookie that outlives the browser, and it ends when its token's
/// expiry does, so the browser drops it when the token would stop verifying.
///
/// On a listed origin it is `__Secure-loom_login` and `Secure`, for the
/// reasons `set_cookie` gives.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.set_login_cookie(token, key, 2_592_000, origin)
/// ```
pub fn set_login_cookie(
  value: String,
  key: String,
  max_age: Int,
  origin: PageOrigin,
) -> String {
  login_cookie_name_for(origin)
  <> "="
  <> value
  <> "; HttpOnly; SameSite=Strict; Path="
  <> page.login_prefix(key)
  <> "; Max-Age="
  <> int.to_string(max_age)
  <> transport(origin)
}

/// The `Set-Cookie` value for a new UI session whose page key is `key`.
///
/// `HttpOnly` keeps it from every script, `SameSite=Strict` keeps a
/// cross-site navigation from carrying it, and `Path=/ui/p/<key>` keeps it
/// off every path that does not name the page key, on this port and on
/// every other port of the host, since browsers do not scope a cookie by
/// port. It has no `Max-Age`, so the browser drops it when its session
/// ends; the daemon's own lifetime bounds it either way.
///
/// On a listed `https` origin (protocol-change/052, the addendum) the cookie
/// is `__Secure-loom_ui` and adds `Secure`, so it never travels over plain
/// `http`. It keeps the keyed path rather than taking the `__Host-` prefix,
/// which requires `Path=/`: browsers do not scope a cookie by port, so
/// `Path=/` would send it to every other service the same proxy serves on
/// another port of that name, and one cookie name at `/` would let a second
/// page in the same browser overwrite the first page's cookie.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.set_cookie("abc", "key", ui_http.Loopback("127.0.0.1:4000"))
/// ```
pub fn set_cookie(value: String, key: String, origin: PageOrigin) -> String {
  session_cookie_name(origin)
  <> "="
  <> value
  <> "; HttpOnly; SameSite=Strict; Path="
  <> page.keyed_prefix(key)
  <> transport(origin)
}

/// Adds the view's headers to a refusal made before the host was trusted.
///
/// The policy names no socket origin, since the request's `Host` is exactly
/// what was refused, and allows nothing to load at all.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.refused(response)
/// ```
pub fn refused(response: Response(body)) -> Response(body) {
  response
  |> response.set_header(
    "content-security-policy",
    "default-src 'none'; base-uri 'none'; form-action 'none'; "
      <> "frame-ancestors 'none'",
  )
  |> response.set_header("x-content-type-options", "nosniff")
  |> response.set_header("referrer-policy", "no-referrer")
  |> response.set_header("cache-control", "no-store")
}

/// Adds the headers every `/ui` response carries, for a request admitted
/// under `origin`.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.secured(response, ui_http.Loopback("127.0.0.1:4000"))
/// ```
pub fn secured(response: Response(body), origin: PageOrigin) -> Response(body) {
  secured_for(response, origin, page.NoForms)
}

/// `secured` for a document that holds a form, whose policy lets that form
/// submit to this origin and nowhere else. The resume page is the one such
/// document, and nothing else in the policy widens for it.
///
/// ## Examples
///
/// ```gleam
/// // ui_http.secured_for(response, origin, page.OwnForms)
/// ```
pub fn secured_for(
  response: Response(body),
  origin: PageOrigin,
  forms: page.Forms,
) -> Response(body) {
  response
  |> response.set_header(
    "content-security-policy",
    page.content_security_policy_for(socket_origin(origin), forms),
  )
  |> response.set_header("x-content-type-options", "nosniff")
  |> response.set_header("referrer-policy", "no-referrer")
  |> response.set_header("cache-control", "no-store")
}
