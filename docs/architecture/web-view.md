# The web view

`loomd --ui` serves a page for one session to a browser. The page is a
Lustre 5.7.1 server component that runs inside the daemon, and it drives
the same session lane and transcript projection as the terminal, from
`packages/session_view`. The browser runs only Lustre's small client
runtime, which applies the patches the component sends and sends back the
DOM events the component's view asked for. No credential, session state or
session logic reaches the browser.

Three terms recur below and name different things. **The session lane**,
or the lane, is one attached client's connection to one session,
`session_view/session_channel.Channel`: each terminal and each page holds
its own, and a lane carries the frames of every strand in the session. **A
strand** is one conversation thread in the session, such as `main`, the
advisor or `sub:reviewer`. **The transcript** is what the page draws of one
strand's entries; today that strand is always `main`. So one page has one
lane, the lane sees every strand, and the transcript shows one of them.

The view is off unless the daemon was started with `--ui`. With it off, the
listener routes exactly `/v2/control` and `/v2/sessions/<id>/ws`, and the
control `hello` does not mention the view. A person gets a page by running
`loom ui --session <id>`, which prints a single-use link.

This document describes how the view is built. The decisions behind it are
in [ADR-014](../adr/014-second-runtime.md) (one engine, two views) and
[protocol-change/051](../../protocol-change/051-web-view-route.md) (the
routes, the tickets and cookies, and the operator addendum).
[protocol-change/052](../../protocol-change/052-web-view-remote-origin.md)
proposes serving the page behind a TLS origin; it is a design and is not
implemented. [Writing the web view with Lustre](../lustre.md) is the
companion guide to Lustre itself: how server components work, the rules
for view code, and the checklist for a change. This document links to it
rather than repeating it. The [web UI design note](../design-notes/web-ui.md)
is the working spec for where the page is going.

## Why a second runtime exists

The terminal is one person at one keyboard. Loom's sessions are shared: an
owner invites operators and observers, and several people can watch the
same agents work ([multiplayer](multiplayer.md)). A browser page lets a
person follow a session without a terminal attached, and it is where the
agent-first, multi-session views of the design note will live.

The page could have been built three other ways, and each was rejected for
a stated reason ([ADR-014](../adr/014-second-runtime.md), "Alternatives
considered"):

- **A single-page app that speaks the protocol from the browser.**
  `session_view` compiles to JavaScript, so the lane could run there. It
  would put the person's bearer credential in the browser, and it would
  make the browser a second place where session behaviour must match the
  terminal's.
- **A sidecar program that serves the page.** Per-person authentication
  needs the daemon's own credential store, which a sidecar does not have.
- **A web model of its own.** Less code at first, and a rewrite later.

The server component keeps the engine on the BEAM, next to the terminal's
copy of the same code. One rule follows, and reviews hold the code to it:
**the web view grows no session logic of its own.** What a frame means,
when to catch up, which lines a capture becomes, and what an operator's
input becomes on the wire are `session_view`'s. [The client engine and its
hosts](client.md#the-client-engine-and-its-hosts) draws the layering this
rule keeps.

## What runs where

Each open page is three processes in the daemon, plus the client runtime
in the browser.

```mermaid
flowchart LR
    subgraph browser["Browser tab"]
        rt["Lustre client runtime<br/>(shadow root, patches)"]
        script["web_view_page.js<br/>(nonce from sessionStorage)"]
    end
    subgraph daemon["loomd --ui"]
        router["server.handle<br/>ui_http checks"]
        tickets[("ui_sessions actor<br/>tickets and UI sessions")]
        socket["ui_socket<br/>(mist WebSocket)"]
        subgraph comp["Lustre runtime process"]
            app["component or operator_page"]
            engine["session_view lane<br/>and projection"]
        end
        relay["ui_relay"]
        gateway["session gateway"]
    end
    script -- "sets csrf-token, then route" --> rt
    rt -- "GET /ui/..." --> router
    router --> tickets
    router -- "upgrade" --> socket
    rt <-- "Lustre JSON frames" --> socket
    socket <-- "events in, patches out" --> app
    app --- engine
    engine -- "Transmit / Shut" --> relay
    relay -- "connection_request, pushes" --> gateway
```

- **The browser** holds the page shell, Lustre's client runtime (served
  from the `lustre` application's `priv` directory), the stylesheet and
  two small scripts. It keeps the page nonce in `sessionStorage` and never
  holds a credential.
- **The router** is `client/daemon/server.handle`, which sends every
  `/ui/...` path to the web view's checks (`web_view` at
  `packages/client/src/client/daemon/server.gleam:186`) when the view is
  on. The checks themselves are pure functions of the request in
  `client/daemon/ui_http`.
- **`client/daemon/ui_sessions`** is one `weft/actor` that owns the ticket
  and UI-session tables. Every mint, redemption and lookup is a call to
  it, so a ticket is redeemed at most once.
- **`client/daemon/ui_socket`** is the page's WebSocket. It takes the
  connection permit's custody, starts one Lustre runtime for the
  connection, forwards the browser's frames that the page's role allows,
  and writes the runtime's patches to the browser.
- **The Lustre runtime** runs `web_view/component` for an observer or
  `web_view/operator_page` for an operator. The engine lives inside its
  model, which is two records: the shared session state
  (`session_view/model.Shared`, holding the `session_channel.Channel`, the
  inbox of frames not yet reduced, the last capture, the history window,
  the approvals and the agent rows) and what only the page holds (the
  transport, the timer, the rows and the strip it draws, the connection's
  status).
- **`client/daemon/ui_relay`** stands in for a session socket. It attaches
  to the session's gateway with the page's principal and capped role,
  turns each frame the lane transmits into one bounded
  `gateway.connection_request`, and hands every reply and push back to the
  component as a `connection_event.Message`. One mailbox serializes both,
  as in `session_socket`, so a reply and a push never interleave.

The component is linked to the socket process, and the relay monitors the
component and the gateway. When the browser goes away, the socket shuts
the component down and the relay detaches. When the gateway ends the
attachment, the relay reports it, the socket waits a quarter second so
the component's patch for the ended state is sent, and then closes. The
reason is a closed type (`web_view/ending`), so the page draws a fixed
notice for it, and the close code follows from it: 1000 (final, the client
runtime does not reconnect) when the person has to act, 4000 (retried) when
the daemon may clear it. [lustre.md](../lustre.md#lifecycle-and-cleanup)
walks that chain one link at a time.

[Protocol 097](../../protocol-change/097-reconnect-failed-pages.md) makes
`ConnectionFailed` a retry. A live lane's explicit close also tells the browser
socket to close, so it cannot remain attached to an ended component. The next
socket repeats page admission and starts a fresh snapshot; it carries no
commands from the retired relay. Gateway reply timeouts, dead gateways and
returned errors are distinguished in `daemon.page_request_failed`, while
`daemon.page_connection_ended` records which boundary ended the relay. Those
records carry identifiers and sizes, never command frames or page secrets.

## From `loom ui` to a live socket

A page is reached in four requests: one control command from the person's
own `loom`, then three HTTP requests from the browser.

### Minting the link

```mermaid
sequenceDiagram
    participant L as loom ui
    participant D as loomd control socket
    participant T as ui_sessions
    L->>D: authenticate, read hello
    D-->>L: hello with ui field
    L->>D: sessions.open, if the session is not resident
    L->>D: ui.link session_id and page
    D->>D: check membership
    D->>T: mint ticket for principal, session, credential, ceiling
    T-->>D: ticket, expires in 60 s
    D-->>L: path /ui/sessions/ID?ticket=T
    L->>L: print origin + path, then open it if --open
```

`loom ui --session <id> [--operate] [--open]` is `tui.run_view`
(`packages/tui/src/tui.gleam:1024`). It resolves the daemon with
`bootstrap.resolve_viewing_daemon`, which adds `--ui` to the launch
arguments when it has to start one. A daemon that is already running and
whose `hello` has no `ui` field was started without the view; `loom`
prints that, exits with status 1, and leaves that daemon alone, because
other people's terminals may be attached to it. Otherwise it opens the
session if it is not resident and sends `ui.link` with `page:"operator"`
when `--operate` was given and `page:"observer"` otherwise.

The command also takes the daemon options a local launch takes
(`--state-dir`, `--config`, `--server`, `--workspace`), in any order.
`loom --ui ...` is the older spelling and still works: `parse_launch`
takes `--ui` out wherever it appears in argv and hands the rest to the
same parser, `tui.view_request`, so both spellings accept the same
options in the same orders.

The daemon answers `ui.link` only for a member of the session
(`manager.session_authority`), and refuses it with `unavailable` when the
view is off. `ui_sessions.mint` draws a 32-byte ticket from the same
entropy source invitations use and keeps only its SHA-256 digest, with
the principal, the session, the digest of the credential that asked, and
the page's ceiling. The ticket lives 60 seconds (`ticket_ms`) and is spent
by its first redemption. `loom` joins the returned path to the address it
discovered and prints the link as the first line of standard output.
With `--open` it then hands the link to `open` or `xdg-open`
(`tui/view_link`); a failed opener is a note on standard error, not a
failure, because the printed link still works.

### Exchanging the ticket and opening the socket

```mermaid
sequenceDiagram
    participant B as Browser
    participant R as server.handle
    participant T as ui_sessions
    participant S as ui_socket
    participant C as component
    participant Y as ui_relay
    B->>R: GET /ui/sessions/ID?ticket=T
    R->>T: redeem T for ID
    T-->>R: cookie, page key K, nonce N
    R-->>B: 200 enter page, Set-Cookie loom_ui Path=/ui/p/K
    B->>B: keep N in sessionStorage, replace location
    B->>R: GET /ui/p/K/sessions/ID
    R->>T: look up cookie under K
    R-->>B: 200 page shell
    B->>R: GET /ui/p/K/sessions/ID/ws?csrf-token=N
    R->>T: look up cookie under K, compare N
    R->>S: upgrade with the capped role
    S->>C: start component for the role
    C->>Y: connect, returns at once
    Y-->>C: Opened, after the gateway attach
    C->>Y: subscribe, then the credited transfer
```

1. **The exchange.** `GET /ui/sessions/<id>?ticket=<t>` redeems the ticket
   inside the actor. A redemption ends no other page, except that a
   principal already holding `ui_sessions.max_pages` (four) live pages for
   the session has its oldest ended to make room (protocol-change/051, the
   addendum on several pages). It mints three secrets for the new page: the `loom_ui` cookie, the page key, and the page nonce. The
   response is a small same-origin page whose body carries the keyed path
   and the nonce as data attributes, and whose script
   (`web_view_enter.js`) stores the nonce in `sessionStorage` under `loom-page-nonce.<key>` and calls
   `location.replace` on the keyed path. A `303` redirect was not used: a
   `SameSite=Strict` cookie is not sent on a redirect that started from
   another site, so a link clicked on a cross-site page would land on a
   `401`.

   The exchange redeems at once only when `Sec-Fetch-Site` is `none` (a link
   pasted into the address bar or opened from a bookmark) or `same-origin`.
   Any other link is answered with a confirmation instead, and so is one that
   carries no `Sec-Fetch-Site` at all. That is how a phone's camera, a QR
   scanner or a chat app opens a link: as `cross-site`, or with no header.
   The confirmation (`page.exchange_confirmation`, from
   `server.confirm_exchange`) names the origin, the page the link opens and,
   for a link that sets a browser login, the thirty days it lasts, and holds
   one button. The button is a form that posts the ticket, in a hidden field,
   to the exchange's own path (`POST /ui/sessions/<id>`, `/ui/home` or
   `/ui/admin`), never back into a URL. `server.confirmed_exchange` accepts
   the post only with `Sec-Fetch-Site: same-origin` and a declared, bounded
   URL-encoded form, as the login's resume does, and then redeems through
   the same `server.redeem_ticket` the fast path uses. Loading the
   confirmation spends nothing (`ui_sessions.preview` reads the ticket and
   leaves it), and a dead ticket is answered with the "link expired" page
   rather than a button.

   The check exists so another page cannot put a keyed page in front of the
   person or sign their browser in with an attacker's ticket (login CSRF).
   The confirmation keeps that: an attacker's page can still navigate the
   person to it, but cannot finish the exchange without the person pressing
   a button on Loom's own origin that says what it does. A cross-site form
   posting the ticket directly is refused by the same-origin rule.
2. **The page.** `GET /ui/p/<key>/sessions/<id>` returns the shell
   (`web_view/page.shell`), one empty `<lustre-server-component>` element
   and the page script. The script reads the nonce back, sets it as the
   element's `csrf-token` attribute, and only then sets `route`, because
   the client runtime reads the token when `route` is set. A tab with no
   nonce opens no socket and tells the person to run `loom ui` again.
3. **The socket.** The client runtime opens
   `/ui/p/<key>/sessions/<id>/ws?csrf-token=<nonce>`. The router checks the
   `Origin`, the nonce, the cookie under the key, the credential and the
   membership, then resolves the resident session exactly as a terminal's
   socket does, with the role capped by the page's ceiling
   (`web_socket` at `packages/client/src/client/daemon/server.gleam:698`).
   The parser permit it reserves counts the page against the daemon's
   connection limits.
4. **The component.** In its first handler turn the socket takes the
   permit's custody and starts the component for the admitted role
   (`start_page` at `packages/client/src/client/daemon/ui_socket.gleam:10029`).
   The component's `init` selects two sources: the transport, whose
   `connect` starts the relay and returns at once, and a deadline timer,
   which it arms for the lane's next due reading once the lane exists.
   The relay attaches to the gateway as its first message and answers
   `Opened` or `Refused`. On `Opened` the component starts the lane, which
   issues `subscribe` and pulls the transfer chunk by chunk, and the first
   `Captured` update puts the transcript on the page.

"Security layers" below lists what each check in steps 1 to 3 stops.

## Two components, chosen by role

The page's role is the smallest of three things: the principal's
membership role, the ceiling the link was minted with, and Operator
(`ui_relay.capped`). A page never carries `Owner`: the one power an owner
has inside a session beyond an operator's is the worktree bytes. The gateway
still refuses a page that read, but an owner's page and an operator's page
are handed a daemon-run read of the workspace for the Changes tab, under an
admission of its own that is checked again at every read (protocol-change/051,
the addendum of 2026-10-05). Without `--operate` every page is an observer's,
whatever the person's membership says.

```mermaid
flowchart LR
    link["ui.link ceiling<br/>observer by default"] --> cap
    member["membership role"] --> cap
    cap{"ui_relay.capped<br/>min(membership, ceiling, Operator)"}
    cap -- "Observer" --> obs["component.app()<br/>no command in Msg<br/>one handler: Load older<br/>socket admits only that click"]
    cap -- "Operator" --> op["operator_page.app()<br/>Submitted and Decided<br/>composer and approval cards<br/>socket forwards click and submit"]
```

- **The observer's page** is `web_view/component`. Its message type is the
  connection's outcome, the timer's subject, batches of arrivals, the
  timer's fire, `OlderRequested`, a read of older history, `FocusRequested`,
  a change of the strand the page shows, the sidebar read's answer
  `SessionsListed` and the daemon's answer to a request to open a session,
  `Linked` (both dispatched by effects and carried by no handler), and
  nothing else, so it has no way to express a command or to ask for a
  session. Its view attaches two kinds of event handler: the lane's "Load
  older" click, drawn only while older rows exist (051, the addendum on
  history paging), and one click per chip of the agent strip (051, the
  addendum on strand focus). Where an operator's page has its composer, it
  draws a fixed line saying the page is read-only. The socket admits only a
  click at the button's fixed path (`component.older_path`) or beneath the
  strip's chip list (`component.strip_path`), and drops every other browser
  frame before it reaches the runtime (`observer_accepts`), which also
  spares the component a render per dropped frame.
- **The operator's page** is `web_view/operator_page`. It wraps the
  observer's messages in `Observed` and adds `Submitted(text, delivery)`
  and `Decided(id, seq, answer)`. The lane's "Load older" button sends
  the observer's own `OlderRequested`, wrapped. Its model is the
  observer's model. The inputs reach the shared step through
  `component.submit` and `component.decide`, which wrap them as the step's
  commands (`msg.Submit` and `msg.Decide`, run by `session_view/commands`),
  and the read through `component.older`. The socket forwards only
  Lustre's `EventFired` for `click` and `submit`, alone or in a batch
  (`operator_accepts`). A draft may be any session command, since the page
  parses it as the terminal does; the socket's admitted events and the role
  checks are as they were (protocol-change/051, the addendum "the operator
  page runs session commands"). The page also has buttons for commands the
  terminal runs from a typed draft, `Controlled(control)` and
  `Replying(key)`, which are clicks and submits like the rest (the
  addendum "the page's session controls, the pending nudges and the peer
  reply", and the addendum of 2026-10-02): the goal's Pause, Resume and
  Clear, a Fork form, and a Reply button on a peer's message. The goal's
  buttons and the Fork form are in the Session pane, after the invitation
  control, and the dock keeps one goal line while a goal is active or paused
  (the addendum of 2026-10-03). A control's
  command is `msg.Control`, which has no draft, so it never empties the
  composer. Stop and the Set goal form are gone: stopping a strand is the
  terminal's Escape, and a goal is pinned by typing `/goal ...` in the
  composer, which the page parses as a command.
  The advisor's pending nudges are a card on both pages with no button,
  because the queue has no accept or dismiss command. It sits under the
  strand panel’s original four panes, on every tab except Notes, so the dock holds only what the
  operator types into or answers.

The socket's inbound frame limit follows the role: 64 KiB for an
observer's page, which is the daemon's observer limit, and 12 MiB for an
operator's (`operator_frame_limit`), below a terminal operator's 32 MiB. The
largest thing a page sends is a draft with up to four images and 8 MiB of them,
at their base64 size, in one `submit` event (051, the addendum on images).

## Images

A row that carries images draws each raster one as a thumbnail, on both pages.
`session_view/transcript_image` names them (a row's key and a position) and
`view/lane` draws a `<details><img>` whose `src` is
`<session>/image/<row>/<position>`, relative to the page's address, so the
policy's `img-src 'self'` admits it and no `data:` or `blob:` source exists. The
daemon answers `GET /ui/p/<key>/sessions/<id>/image/<row>/<position>` after the
host, the shape, the fetch site (`same-origin` or `none`) and the page grant,
by asking the page's component whether it drew that image: the page socket
registers, under the page's cookie in `ui_sessions`, a function that sends the
component `ImageRequested` with `lustre.dispatch`. What comes back is checked by
`web_view/image.serve` (a raster type, base64 that decodes, at most 20 MiB, and a
magic number that says the type) and sent with the view's headers, so the browser
draws what was checked.

An operator's composer draws `<loom-attach>`, which reads files, pasted images and
images dropped on the composer (`drop_rule`; `drop_guard` stops a file dropped
elsewhere from navigating the tab) in the browser and submits them as one form field, a JSON array of base64
strings, with the draft. `component.submit` runs `web_view/image.admit` on them,
which reads each type from its bytes and bounds the count and the total, and the
prompt goes out as `prompt_content` through the shared step. One bad image
refuses the whole prompt with a notice.

The role does not change while a page is open. The relay's binding
carries the capped role, and its `check` recomputes the same minimum from
the current membership record at every request and every push. The
gateway refuses a frame unless the answer equals the binding, so a
demotion, a removed membership or a revoked credential closes the page at
its next frame. A reload admits a page for whatever the record and the
ceiling allow then.

## The engine inside the component

The component is a host in ADR-014's sense: it reads what the engine may
not read and performs what the engine decides, and it holds no session
logic. Its model is two records, as the terminal's is. `shared` is
`session_view/model.Shared(socket, Nil, Nil, Nil)`, the session state the
shared step reads and writes; the component has no recorder and its two
inboxes have no sources to tell apart, so the last three handle parameters
are `Nil`. `view` is what only this host holds. The component writes
`shared` in two places, both the page's own: it trims the history window to
the rows the page draws, and it marks the window as wanting older rows.

**Delivery.** Delivery is event-driven (ADR-013, the addendum on
event-driven delivery; [delivery.md](delivery.md) traces it end to end).
The selector's mapping for the relay's inbox drains the inbox behind the
frame it matched, up to `arrival_batch` (64) frames, and builds one
`Arrived(messages)`. `update` turns it into two step messages in one
Lustre message: `step.update(msg.Arrived(..))` files the frames into the
record's `session_view/inbox` and reduces nothing, and a `Ticked` input
then drains every filed frame to the lane, oldest first, and ticks the
lane. One burst is one message, and so one render: Lustre renders, diffs
and broadcasts once per message whatever the message changed
([lustre.md](../lustre.md#an-empty-reconcile-is-still-broadcast)), and
`delivery_test` counts the patches a burst costs.

There is no periodic tick. After each transition `component.rearm`
cancels the timer it armed before and arms one `process.send_after` for
the lane's `session_channel.next_due`: the in-flight deadline, or the idle
refresh, which is 250 ms until the daemon has pushed a frame and
`pushing_refresh_ms` (5 s) after (see [delivery.md](delivery.md)). The
daemon pushes the roster to a page when it subscribes
([protocol-change/054](../../protocol-change/054-roster-push-on-subscribe.md)),
so a page moves to the 5 s refresh at attach even on a quiet session. When
the timer fires, `Ticked` runs the same tick. An idle page wakes once
every five seconds, where the 250 ms tick woke it four times a second.
`Opened` adopts the lane and ticks, so frames filed before the lane
existed are drained in order.

**Time.** `component.update` reads the transport's clock once, at its top,
and every step the message takes runs at that reading, as the terminal's
`runtime.message` stamps each input once. The step reads no clock: the
messages it is given carry the reading as a `msg.Stamp`, and the shared
record stores it. The component's own messages carry no reading, and
neither selector mapping reads a clock: `update` takes the reading when it
takes the message. The one host action `update`
performs is arming the timer, because its `Timer` handle has to stay in
the model for the next arming to cancel. Tests give the transport a
settable clock (`page_fixture.clock`).

**Commands.** `component.submit` refuses empty text and text over 256 KiB
(`prompt_limit`) with a notice, since those are the page socket's limits.
It then parses the draft with `command.parse_with_skills`, as the terminal
does. A `command.Session` goes to the shared step as `msg.Submit`, run by
`commands.act`, so `/compact` is a compaction and `/model`, `/fork`,
`/goal` and the rest run as they do in the terminal, and an unknown
command is refused as the terminal refuses it. A `command.Surface` is
refused with a notice and never sent, and so are `/add-dir` and
`/add-write-dir`, which name a path on the daemon's host that a browser
reader can neither see nor pick (`component.page_command`). The page loads
no skills catalogue, so a skill's slash command is refused as unknown until
it does. `component.decide` finds the pending record with exactly the drawn
escalation ID and sequence (`operator.drawn`) and hands the step
`msg.Decide`, which encodes an `approve` or a `deny` that echoes that
record's action digest, grants and `expected_seq`. A record that moved after
its card was drawn is not decided, and the page says so. A decision takes
the same refusals as any mutation (`outbound.mutation_refusal`): it is
refused when the strand is unknown, when no conversation is attached, and
when the lane cannot take a mutation (`session_channel.mutation_available`:
another mutation is in flight, the queued slot is taken, the attachment is
read-only, or the lane has not synchronized). The card stays and the
operator presses again. On a synchronized lane a read in flight does not
refuse it, and the lane queues the decision behind the read. The lane
itself refuses a mutation when the attachment's role is observer
(`session_channel.can_mutate`), which is a third layer under the
component's type and the gateway's role check. A decision draws a row in
the transcript ("Owner allowed bash") from the approval ledger. A page
opened after the decision never saw the request pending, so it sends one
`escalations_decided` read when its lane first idles after the capture's
reads (`component.decisions_read`; never queued, so an operator's first
command is not refused behind it) and the answer joins the ledger as an
exact lookup does, keyed by escalation id: a decision seen live and read is
one row. The step leaves the facts a
command recorded on the record; the component reads `DraftTaken` to know
the command consumed the composer's draft, then drops them
(`step.forget_surfaces`).

**The composer and its notice.** The editor is drawn inside
`<loom-composer>` (`packages/web_client`), which lists the slash commands as
the draft grows (`web_view/completion` builds its table from the terminal's
suggestions, less what `component.page_command` refuses), sends the draft on
Command or Control with Enter by submitting the form, and puts a prompt the
daemon handed back into the editor. None adds a handler or a socket event.
The page's notice is an outcome, not the shared record's notice: the
refusal the page made, else the daemon's reply to the last command
(`Shared.answer`), else what the step worded when the page ran it. A
returned prompt is taken from `Shared.returned_drafts` at the end of every
message and kept, with a number, for the element (protocol-change/051, the
addendum on the composer's element).

**Effects.** The step returns the effects it decided, and the component
performs them through the transport inside one `effect.from`, in the
order the step decided them: `Transmit(socket, frame)` writes a frame and
`Shut(socket)` closes the relay. The component holds no recorder, so the
step never queues a `Note`. The interpreter has the shape of the
terminal's `tui/terminal_lane.perform`.

**What the page draws.** `component.refreshed` runs at the end of every
message and derives what the page draws from the shared record. It
compares what each projection was built from and rebuilds only what
moved. The blocks and turns are rebuilt when the capture, the history
window, the cache notices, the agent rows or the paging differ from the
inputs of the last projection (`Projected`), and the strip when its inputs
(`Stripped`, less the roster's clock) or a cache label it draws did. The
record's `render_revision` is not the signal. It moves for stream fragments,
which change the live region and nothing a capture projects, and for tool
tails the page does not draw, and a page that re-projected on each would
project once per batch of a streaming answer. The comparison
is of state, so an unchanged input is the same term and costs a pointer
check, and a change of paging forces a reprojection without a `before`
record. A projection folds the history window's branch into keyed blocks
for `main` with `transcript.branch_blocks`, keeps the newest turns that fit
the row limit (below) and lays them out as `turns.Piece` values. Only
durable records are in the blocks; the response still being written is the
live region, below. The page draws no tool tail. After a `history` read is answered, refused or abandoned, the window
is still in the reading mode `history_view.older` set, which the terminal
leaves until its reader scrolls back; `refreshed` resumes it and folds
the newest capture in.

**The live region.** Between a request going out and its answer
committing, the page would say nothing for as long as the model takes. It
draws what the terminal draws for that interval, from the same state: the
shared record's `streams` for the followed strand
(`transcript_lines.display_streams`, which also seeds a stream from the
capture's sampled preview when the page attached mid-answer), the
summarizer's `summaries` for the request's headline (protocol 050), the
generation clock, and the inputs the daemon holds for the strand (the
capture's `pending_inputs`, filtered by `transcript_lines.held_inputs` and
worded by `held_words`, the terminal's own rule), so a steer or a queued
prompt the daemon took is on the page until the capture that no longer lists
it. No read and no socket event is added. `component.live`
turns them into `live.Row`s and `view/live` draws them as the last entry of
the lane's keyed list, keyed `live`:

- a reasoning row, `Reasoning · <loom-elapsed>` and a one-line preview of the
  latest line, a `<loom-expand kind="live">` that opens to the reasoning so far
  as Markdown (cut at the last blank line so only the paragraph being written
  is parsed again), with the headline as text beneath when there is one. An
  open live row hands its open state to the settled row that replaces it. The
  count of lines is the row's title. The time is a `<loom-elapsed offset>` in
  milliseconds since the generation clock started, so the browser counts the
  seconds and the server renders again for a fragment and not to move a
  clock (the chips' mechanism);
- the answer so far, drawn as the lane draws an assistant line, Markdown
  parsed into text nodes.

A tool call the model is composing is not drawn; the capture shows it as a
running call. The region carries `aria-live="off"` so the polite log does
not read an answer out as it grows, and the committed row that replaces it
is announced once.

The hand-over is exact. A pushed entry clears the strand's streams in the
shared record before the capture that gives the page the row, and a page
that drew only what the record holds would show a gap. `component.streamed`
therefore keeps the streams it last drew when the record has none, while
`transcript_lines.response_awaited` says their answer is still owed: the
request's identity names the entry it reserved (`stream_identity`), the
window the page projects does not hold that entry, and the capture still
shows the operation running on the strand. When the capture holds the entry,
the row replaces the region in the same patch, and the keyed list places it
where the region was. When the capture says the operation ended without the
entry (an interrupted answer), the region goes. A request that reserved no
entry (an older daemon) leaves with the record's streams. A stream whose
entry the window already holds is dropped, so a capture that lands before
the push cannot draw the answer twice. A page that attached mid-answer keeps
the capture's sampled preview until the pushed text is at least as long,
where the record alone would shrink the answer to the first fragment.

The patch cost is the region's, and the committed rows do not enter it.
A fragment changes `Shared.streams` and nothing a capture projects, so
`refreshed` projects nothing and every committed line's memo holds
(`live_test` counts the lines a render draws: the live answer's one, and
none of a page's 150). Lustre replaces the text node of the paragraph being
written, so a fragment's patch is that paragraph and a fixed envelope. The
patch does not grow with the answer or the page. Measured in `live_test`
with Lustre's own diff, one fragment of a stream of 120 sentences (paragraphs
of six, about 50 bytes each) costs 107 to 268 bytes on a page of 150 rows, and
the same within two bytes on a page of one; and in `delivery_test` on the
real runtime, a burst of eight fragments is one patch of 576 to 668 bytes and
the burst that opens the region 864. The worst case is a single paragraph as
long as the stream's limit, 24 KiB (`live_stream_limit`), sent again for
each batch.

**What the step does for surfaces the page lacks.** The page runs the
shared step and so does what the step does, including reads for surfaces
it does not draw. After a first capture it reads the strand's notes, to
seed a todo board, which the todo panel draws, and then the session's context, the
advisor's pending nudges and the goal, each when the one before is
answered; it reads the context again when an operation ends, when the
configuration changes, and, while the followed strand runs, when a provider
usage row lands, at most once every `surfaces.usage_refresh_interval_ms` (30 s;
protocol-change/075). Ten seconds after it opens, and then on a tick at most every ten seconds, it also reads the followed
strand's live jobs for the Session pane (the lane also asks for them whenever a run's completion changes; the delay keeps the startup reads the same as the terminal's):
`live_jobs` is one of the gateway's read-only commands, every role may send
it, and its answer is a snapshot the lane folds like the others, so it adds
no page event. That is four round trips at load that hold the
lane's one command slot, and a context read the daemon answers with a
branch scan on each operation, for every open page. Ruling 12 of the step
extraction design chose that over choosing which reads a host has a
surface for. The step's tick leaves out the block-summary read, because
the daemon may run a summarizer for a label it is asked for and the page
draws no labels. The composer's notice line shows the outcome of the
last command, not the shared record's `notice`, so "notes sent" after that
first read and "streaming text" during an answer do not appear there; only
the page's own refusals are drawn as warnings. The web host uses `step.update_retaining_surfaces` and takes a matching
`NotesArrived` fact into the Notes pane before dropping other surface facts
with `step.forget_surfaces`. The default shared step still drops tick facts
for hosts with no such surface. That includes a held prompt the daemon hands back
(protocol-change/038's custody return): the page has no editor to put it
in, so the operator does not see it, and it is the prompt's last copy.

## Strand notes

The Notes tab is a dedicated fifth panel pane. It is appended after the
original panes and pending-nudge region, preserving their Lustre event paths.
Only Notes is visible on its tab, including when the focused strand is `main`;
advisor commentary and pending nudges are hidden there. The shell persists
the tab preference through its existing layout storage and does not store
note text, query or selection.

Refresh sends the existing bounded notes read through the shared lane. The
index searches supplied keys and content, states the snapshot revision and
omitted count, and labels each cell's revision and completeness. A complete
value uses the existing readable projection and safe Markdown renderer;
Raw value keeps the exact supplied text. An excerpt remains literal in both
the index and detail, regardless of whether its prefix happens to parse.

The component owns one board, query and selected key for the focused strand.
Focus clears that state. Matching snapshots cannot regress revision, and a
refresh resolves selection against the replacement board. Numeric row
identities are never reused within a page, including across strand changes;
removed keys leave the identity map. The observer admits clicks only beneath
this read-only pane and `input` only at its exact search field. None of these
controls can mutate a note or issue a session command.

The client helper `<loom-notes>` keeps browser geometry while the server keeps
content and selection. Entering detail focuses Back. Returning restores the
query, row focus and panel scroll position. Escape inside notes detail presses
its Back button before the shell's strand navigation; editors keep Escape.

## Paging older history

The page holds a bounded number of transcript rows, so its memory does not
grow with the session. Lustre's server runtime keeps every element it
rendered, to diff the next render against, and a row of rendered Markdown
retains several times what a plain row does: 600 Markdown rows held 6.7
MB where the same rows as plain text held 2.5 MB (#587).

**The window.** The page holds the newest turns of `main` whose drawn rows
fit `component.live_rows` (150). A settled turn is drawn as its prompt, its
answer and one divider, and its steps are drawn only while the reader has its
fold open (protocol-change/070), so a turn of 170 calls costs the page what a
turn of two does. It also costs the page no records
(protocol-change/071). When a turn closes, which is when every record of it is
in the history window and nothing will be added to it, the page keeps its
summary (`session_view/turn_ledger.Sealed`: the pieces it draws, where its
records lie, what they added to the Changes and Trace boards) and trims the
window to the records after it (`history_view.retain_from`). The window holds
the running turn and nothing older, so a turn of 570 calls, over a thousand
records, is the same few rows as any other, and its divider counts every call
whatever the window held when the page opened. The turns are cut between turns
(`turns.grouped`), so the oldest row the page holds is a turn's input, and a
turn keyed by its input keeps its key when rows are added above it or the
oldest turn leaves, and its lines' memos are reused (`lane_memo_test`). When a
new capture brings rows, the oldest turns leave the page. The one exception to
the turn boundary is a single running turn longer than the limit, which the
page draws from its newest blocks back, and only while it runs.

**What the page reads.** A page opened on a settled session holds the newest
hundred records, which are the end of a turn. It draws nothing for that turn
until it has read its start, and then draws it once, with the right figures. The
read is the history window's scan (`history_view.scan`): a transient read of one
stretch of the strand's ancestry, from one record downward along the strand's own
parent links through the lane's lineage read (`history_lineage`,
protocol-change/072) in pages of at most a hundred of the strand's records, kept
apart from the window so that a read through a turn of thousands of records
cannot evict the live end. It starts from the records the page already holds, the capture's and
the window's, and asks the daemon only for what those do not settle. The page
has one read out at a time and chooses the next from what it wants, in this
order: the start of the turn the window began inside, the steps of an open fold
it does not hold, and the turns below its oldest after a press of "Load older".
What other strands wrote between the strand's records is never read, so a strand
sparse among the session's sequences opens in one read and pages by its own
turns, and a turn of any length is complete when the reads reach its input. A
read that adds nothing ends the scan. The scan is bounded at 4,096 records, and
a read the lane refuses is given up and not asked again until the reader presses
again.

**Load older.** Above the oldest row the lane draws `lane.Top`: the
beginning of the conversation, a "Load older" button, "Loading older
rows…" while the page reads turns, or a line saying the page is full. The button
sends `component.OlderRequested` on both pages, which `component.older` turns
into a want (`View.older`). The page then reads from the parent of the oldest
closed turn's first record, on its own lane, through the lineage read
(`session_channel.lineage`), and stops at the first page that holds ten whole
turns, the strand's first record or the scan's bound. A press loads turns, not
records. Until the first cut has arrived the lane says it is loading, and it says
the conversation begins only when a read of the strand found its first record. The lane has one request out at a time: when it is busy the demand
stays `Wanted` and is offered again after every reduction until the lane takes
it, and a second press while a read is out asks nothing. The page keeps
following the session while the read is out, since the records it reads are kept
apart from the live ones.

**Folds.** The divider of a settled turn is a button, and pressing it opens or
closes the fold on the server. The click's message carries the fold's number,
the sequence of the first record the work holds (`turns.Work.id`), fixed when
the tree is drawn, and the page applies it only while it is reading a session
and only for a fold of a turn it holds. Opening the fold of a closed turn reads
that turn's newest steps, starting from its last record, which the page holds
in the turn's summary, until the newest 100 rows (`fold_budget.fold_rows`) of
steps are in hand or the turn's input is reached; the divider reads "Reading
the steps…" meanwhile. Closing the fold drops them, so the page never holds a
closed turn's steps beyond the folds the reader has open.
`session_view/fold_budget` decides what is drawn: `weigh` costs a turn, `fit`
says how many turns fit with the folds that are open, and `draw` cuts an open
fold to the newest steps it has room for. Opening a fold adds its steps to the
count; if the page then does not fit, the folds opened before it close, oldest
first, and a fold that alone is larger than the limit shows its newest steps and
a line saying how many earlier ones are not shown. The observer's socket admits
the click at the divider's exact path (`component.fold_click`) and nothing else
at that row, and the read is the lane's `history` read, which the gateway admits
for an observer as for an operator and the page's relay authorizes at each
frame. The alternative, a fold the browser opens by itself, left every step in
the server's retained tree; the cost of this one is a round trip on a press, and
steps that find-in-page cannot see until the fold is open.

**The cap and historical browsing.** Loading older turns raises the live
summary view's limit to `component.held_rows` (300). A page whose live rows or
closed-summary bytes reach that limit continues offering Load older. Another
press enters a frozen historical endpoint (`component.Browsing`), as does a
press when a running turn already fills the 150-row tail. There is no wait for
turn completion. The initial running window keeps the displayed suffix, so a
read prepends adjacent history rather than skipping an unseen interval. Older
range replies extend that ancestry; drawing keeps its oldest blocks within
300 rows and drops newer records when necessary. `history_view` also bounds
raw retention to 600 records and 16 MiB. Compact tool groups are split at
entry boundaries after their joined results, so a large group cannot hide calls
behind the row cap. Calls with overlapping results stay together. An indivisible
entry or overlapping batch exceeding the row allowance is retained whole, with
the record and per-row expansion bounds still applying.

Live captures continue supplying current session metadata, approvals and
operation state while the displayed endpoint stays frozen. Live fragments are
not drawn under historical rows. The last historical group stays open because
the endpoint can end partway through a turn. The mode and window park together
when the reader changes strands.

Jump to latest discards the historical endpoint and its request, clears the
page's historical summaries and folds, and projects the latest captured tail.
Correlated late history replies cannot move that tail. Both roles draw a real
return button beside Load older at `component.latest_path`; the observer socket
admits only its click. The browser's floating jump activates that button, and
stays offered on a frozen page even when the scroll gap is zero. A composer
send uses the same return. The browser keeps the return intent until the
server changes `history` from `reading` to `live`, then follows after paint;
a transient shrink while the old page is replaced cannot cancel the return.
An ordinary resize only scrolls the current window.

**Keeping the reader's place.** Rows loaded above the reader would move
everything they are reading down by the height of what arrived. The
stylesheet turns the browser's scroll anchoring off for the transcript, so
the page keeps the reader's place itself. `<loom-follow>` hears the click on
the button (it carries a fixed `data-loom-older` marker) as it hears a
fold's toggle: it becomes `Reading`, so the growth that follows does not
scroll to the tail, and it holds the lane's first row and its position on
screen. When that row stops being the lane's first, the older rows have
arrived, and it scrolls the transcript by however far the row moved. A click on
a settled turn's divider (`data-loom-fold`) holds the pressed button and where
its top edge was in the viewport instead, and each time the lane changes size it
scrolls by however far the button moved, until the reader next touches the
transcript, so the divider stays under the pointer when the steps are drawn.

**Observers.** A `history` or `history_lineage` read is a read. The gateway
admits it for an observer's binding (`gateway.read_only` lists `History` and
`HistoryLineage`), and the lane sends it on any attachment
(`session_channel.lineage` and `session_channel.history` check no role).
Protocol-change/051's addendum on history paging lets the observer's page
carry this one handler: the button's message is `component.OlderRequested`
on both pages, and the page socket admits from an observer a `click` at
`component.older_path` and drops every other frame
(`ui_socket.observer_accepts`). `page_events_test` pins that the
observer's rendered view registers that handler at that path.

## Strand focus and the session sidebar

**Focus.** Each chip of the agent strip is a button whose message is
`FocusRequested(name)`, built from the name the strip was drawn with, so a
browser's click chooses among the chips and cannot name a strand. The
component runs `step.focus` (the terminal's change of strand less its
surfaces: cancel the lane's unsent frames, `commands.focus`,
`commands.load_strand`), drops any history read owed for the strand being
left, and restarts paging at the newest rows. The projection, strip, todo
panel and composer then read the active strand instead of `main`. It is a
change of what the page reads and sends no command, so it is on the
observer's page as well; the gateway and the lane refuse an observer's
mutation as before, and an operator's prompt, steer, queue and commands go
to the strand on screen. The socket admits an observer's click beneath
`component.strip_path` (051, the addendum on strand focus).
`focus_test` covers the behaviour and `page_events_test` the paths.

**A remote child's card.** A child that runs on another orchestrator is listed
after the session's strands from the daemon's pushed `remote_children` list
(protocol-change/090), and its card says `<child> @ <orchestrator>`. It has no
strand here, so focusing its card does not change the strand on screen: the
component runs the shared step's `Peek` as a control (`peek_at`), which sends
`child_history`, and `detail` draws the peek (`view/peek`) in the Strands tab in
place of the list. The page is model text from another machine, drawn as text
nodes under the harness's framing lines and never through the Markdown drawer.
The peek's back link is the strand view's marker control on `main`'s card, and
focusing any card closes the peek, so it adds no event class, path, scope or
policy change. `remote_peek_test` covers it.

**The sidebar and the composer (the placement revamp, slice S1).** The
sidebar below is the column every page draws, and since S1 it lists sessions by
what each needs from the person and not by project. `web_view/listing` puts each
row in a group (`NeedsYou`, `Working`, `Idle`, and the folded `Saved`) from its
residency and the activity read, tags it with the machine that runs its agent and
where its code is (the serving daemon, and a folder or an executor's workspace),
and offers machine pills for the machines that tell rows apart. A press on a pill
sets a filter that the page checks against the pills it holds (`listing.chosen`),
so a forged name changes nothing; the filter is each page's own state, so it does
not carry from one page to the next. The home opens the owner on a composer
(`web_view/composer`, `view/new_session`) with three chips: Agent, which offers the
serving daemon and says why no other machine is offered; Code, whose list holds the
folders the page drew, one section for each executor with what it reported (a
disabled row with a reason where it is down) and one for each pool, with a search.
The Code list opens under the chip with the cursor in the search field. Its folder
rows are the remembered folders ("Recent", at most eight, the folder in force
checked), the folders ranked from the daemon's index of names below the owner's home
("Folders"; one bounded index built when the list opens and refreshed after five
minutes), and the owner's projects, each drawn as a name with
its parent dimmed beside it; "Open folder…" opens the folder picker. The arrow keys
move down the rows, Enter chooses the first row from the field or the focused row,
and Escape closes the list, which `<loom-picklist>` does in the browser. On a phone
the list is a sheet over the full width with the same layout
([protocol-change/132](../../protocol-change/132-folder-listing.md), the addendum on
searching).
A pool's heading says only what its report carries: "Any of linux: exec, other"
when the report names its executors, "Any of 2 machines in linux" or "linux pool,
1 machine" when the remote box only counts them, and "Any machine in linux" before
a report. A pool whose one answering executor is already drawn with the same
workspaces is left out, since it offers the same rows. Naming members for a remote
box would need the offers wire to carry names, which it does not. The offered set
the submit re-checks is unchanged.
A daemon with no session draws a first-run pane (`new_session.History`): the heading
"Start your first session", one line saying that sessions are listed in the sidebar,
and, while the daemon's configuration names no `[models.<name>]` key, a note saying
that a session then uses the `LOOM_*` environment variables if they are set, with the
pointer to `docs/configuration.md`. The page cannot tell a daemon with no model from
one that reads the environment, because it is given only the keys of a file's model
tables, so the note informs and does not block. Start is disabled, with its reason
beside it, while no folder is chosen. The subagent limits are behind an "Advanced"
disclosure under the chips, in plain words, with the daemon's defaults as values. On
a phone the composer follows the heading, the controls wrap into one column, and the
account control stays in the top bar, one tap from the passkeys.
The third chip is Model, which merges the profile and the main model. A chip's list is a popover
on a wide window and a bottom sheet on a phone, from one tree. Every row is a
button whose message carries a value the server built, `composer.update` honours it
only if the lists the page was drawn from still hold it, and the daemon judges the
place, the profile and the model again when `Start.create` runs. The code picker's
search is an `input` event the owner's socket admits beneath `home.table_path` and
nowhere else. A session's header carries a placement strip (`view/placement`), and
the admin page has the same sidebar (its rows are text, since the admin page mints
no ticket) and two tabs, Machines and People. The old home form and list stay
reachable behind a link until the removal slice. The composer's box is the
session's first message: the daemon creates the session as before, names it from
the message's first line, sends the message to the main strand through the same
gateway frame a session page's composer sends, and opens the page, keeping the
session and saying so in one line if the message was not accepted. What S1 leaves
for later slices is in the design note: another orchestrator as the agent machine,
a worktree per session, and nested remote subagents.

**The sidebar.** `ui_socket` gives the component `Transport.sessions`, the
authorized catalogue read the terminal's session picker uses
(`manager.authorized_page`) made with the page's credential digest, so a
member sees only their own sessions and a revoked credential none. The read
runs in a weft task of the daemon's (`ui_socket.listed_task`) and answers
as the component's `SessionsListed`, so the page's runtime, which once made
the registry call itself and could wait up to five seconds on a busy
registry with every click and patch held behind it, never waits for it. The
component starts it when the page opens and at most every 30 seconds on a
tick (an observer's page is given an empty list and draws no sidebar, so a
stolen observer link does not disclose the principal's other sessions),
groups it by project (`web_view/sessions`), and `view/sidebar`
draws it as the frame's second child (the left column). A project is the
repository a session's workspace belongs to: the daemon reads it from the
filesystem (`client/daemon/ui_project`: a plain checkout is its own project, a
git worktree's `.git` file is followed to the main repository and accepted only
when the repository's own backlink names the worktree, anything else has none),
with no cache, in the same task that reads the catalogue. It reaches the component as the
entry's `project` field, in process and not on a wire, so it needs no protocol
addendum. The heading is the project's directory name, qualified by its parent
directory when two projects share one; a worktree's row leads its quiet line with the
worktree's name, whose `title` is the whole path. The sidebar lists running sessions
and keeps the saved ones behind a quiet "N saved" line: they stay in the
document, so the session switcher still lists them, and `<loom-saved>` shows
them in place in the browser and remembers the choice in local storage. The row of the session
on screen says what it is doing from the page's own lane (a strand
waiting on a decision, or main's failed last run, needs the person; a strand
with an operation is working; otherwise idle), so it never lags the Strands
panel; the other rows say what the daemon's activity read last answered, which
the component repeats every `activity_refresh_ms` (5 s) on a tick, apart from
the list's 30 s. Projects are listed alphabetically by directory name, so
selecting another session never reorders them, and an idle dot is the same quiet
colour on the home and in the sidebar. An empty `nav` child sits
above the first group for the app's navigation. The entry carries
name, workspace, creation time and residency, and nothing of the registration's
path, key or configuration.

## Switching sessions

A page is bound to one session by its key, cookie and nonce, so opening another
session is a navigation to a new page (051, the addendum on switching
sessions). Only an operator page does it.

- **The request.** On an operator page a sidebar row for a running session
  other than the one on screen is a button (`view/sidebar`, beneath
  `component.sidebar_path`), and a peer message in the lane has an `Open <name>`
  button when the session it names is one of the principal's listed running
  sessions (`component.openable`, `lane.Replies.open`). Both send
  `operator_page.Opening(id)` with the catalogue's identity.
  `component.switch_to` calls `Transport.open`, and the daemon's answer returns
  as `Linked`.
- **The daemon.** `ui_socket.ticket_for` runs the checks afresh with the page's
  credential digest: a canonical identity, `manager.session_authority`
  (membership), `manager.get` (resident), then `ui_sessions.mint_before` with the
  page's principal, its own ceiling and its own reach. `ui_socket.opened_for` refuses an
  observer page without asking. The answer is `sessions.Ticketed(path)` or
  `sessions.Declined(reason)` with the fixed words of `sessions.reason_words`.
- **The browser.** A ticket becomes `component.departure`, which the operator
  page writes into the `to` attribute of the hidden `<loom-switch>`, the
  centre's last child. The element accepts only
  `/ui/sessions/<identity>?ticket=<64 hex digits>` (`switch_rule.target`) and
  calls `location.assign`, so each keyed page is a history entry and Back returns to it (its nonce is kept per page key). The exchange, the keyed page and the nonce are the
  ones `loom ui` already uses, and the page left behind is not ended.
- **What holds.** A page for one session holds no text of another
  (`session_isolation_test`); the sidebar is the one region that lists the
  others. The observer's socket drops a click beneath `component.sidebar_path`.

### The session switcher

Command or Control and K, or the `Search ⌘K` chip in the bar, opens a popover
over the page that lists the pages the bar offers (`Home` on a session page,
`Admin` on the owner's home) and the sessions the sidebar already offers, filtered
by what is typed, and opens one on Enter or a click (protocol-change/051, the
addendum on the session switcher). The chip is drawn by `<loom-shell>` on pages
with a sidebar and carries `data-opens="switcher"`; the switcher's document
listener hears a click whose composed path holds that marker. It is
`<loom-switcher>` (`web_client/switcher`, `switcher_rule`), drawn by
`view/switch.switcher` after `<loom-switch>` as the centre's last child on the
operator's page and the home, so no admitted path moves. When it opens it reads the
page's `.sidebar .session-open` buttons, takes each one's name, workspace and
subtitle as text, and on a choice presses that session's own button, so the daemon
mints the ticket and `<loom-switch>` navigates exactly as for a sidebar press: the
switcher has no route and sends nothing. Every name is a text node of its own view
and the filter only compares strings (`switcher_test` runs it under Node with a name
that holds markup). The one listener serves document `keydown` and `click`,
removed with the element; the popover floats, so it takes `--shadow-float`.

### The tab title

A session page's served document is titled `Loom`: the shell knows the session
only by identity, and the identity names nothing. `view/heading` draws a hidden
`<loom-title>` as the bar's last child (`web_client/title`, `title_rule`), which
reads the bar's heading text and the frame's `needing` attribute and sets
`document.title` to `name — Loom`, with `(N) ` in front while N strands wait. The
name reaches the title only as text assigned on the client; the server's
document escapes whatever it writes and writes no name. The home and admin shells
are `Home — Loom` and `Admin — Loom`.

## Renaming and the subtitle (protocol-change/067)

A session's first prompt names it for the page. The daemon reduces the first
accepted prompt's first line to at most 60 characters, once, and the page draws
it as a text node under the name in the sidebar and as the lead of a home row's
quiet line. It is never an attribute, a class, a key or a title.

An owner's page may rename. The session page's control is the Session pane's
fifth child (`component.rename_path`); the home draws a Rename button after each
row and one open form in place of a row. Both send the typed text and nothing
else. `ui_socket.rename_for` re-derives the page's standing at the click and
makes the registry's owner-checked rename, from a task linked to the page's
runtime, so the runtime never waits on the registry. A member's page and an
observer's page are handed no capability and their sockets drop the event.

Both forms open with the field holding the current name, which the server cannot
write: a name is never an attribute. The field sits in a `<loom-rename>` element
(`web_client/rename`, `rename_rule.copy`) and the form's lead draws the name as a
text node in a span marked `data-loom-name`, inside a container marked
`data-loom-renames`. When the form appears the element copies that text node into
the field if the field is empty, cut to the field's 256 characters, and focuses
it. The markers are fixed and valueless and the element wraps only the input, so
the form's handler paths do not move and the server's HTML has no `value`.

## Inviting from the session page

An owner's operator page has one control that a member's page and every
observer's page lack: "invite to this session" (051, the addendum on inviting
from the session page). It is the last child of the Session pane, at
`component.invite_path`.

- **Who has it.** `ui_socket.role_of` gives a page the role `Owning` when its
  authority is operator and its principal is the daemon's owner. Only `Owning`
  gets `Transport.invite`; the component draws nothing and ignores the message
  without it. The socket admits a click at or beneath the path only for an
  owner (`owner_accepts`), `invite_for` reads the principal again, and
  `manager.administer` authenticates the credential as the owner a last time.
- **A private session.** The invitation control starts as `invites.Unshareable`
  on an owner's page whose `Start.standing.sharing` is `Private` (the daemon
  reads the scope with `manager.session_member_page` in
  `ui_socket.standing_of`, the read the admin page makes; no frame is added).
  `view/share` then draws the admin page's sentence in the control's place and
  no button, and `component.invite` ignores a press, so the refusal that tells
  a browser user to run `loomd` cannot be reached. A scope that could not be
  read leaves the buttons, which the daemon still refuses correctly. The owner's
  page offers `Make shareable` in the same place (protocol-change/065, the
  addendum on making a session shareable): the button asks its question in place
  (`shareables.Move`, held only in the server model), and its confirm sends
  `Transport.shareable`, which runs `shareable_for` in a task no page owns, since
  the stop that begins it ends the page. The page then shows the session-stopped
  notice it always shows and the owner reloads it; the admin page offers the same
  button under a private session's sentence and stays open throughout.
- **The request.** Two buttons, observer and operator, send
  `operator_page.Inviting(role)`; a third, "Hide the token", sends
  `Dismissing`. `component.invite` moves the control from `Ready` to `Asking`,
  and the daemon's answer returns as `Invited`. A press while a request is out
  or an invitation is on screen asks nothing.
- **The daemon.** `ui_socket.invite_for` checks that the page is still open and
  that the principal is the owner, takes one of the credential's three
  invitations an hour (`ui_sessions.reserve_invite`), and runs
  `manager.Invite` for a new `guest-` principal in the page's own session with
  a claim that lives an hour (`server.claim_enrollment`). The answer is an
  `invites.Invitation` or a `Declined` reason with fixed words.
- **The browser.** The control shows the role, the principal, the lifetime, the
  command and the token, and the words for handing them over. The command and
  the token are each a `<loom-copy>` box (`subject` and `text` attributes),
  which draws its text and copies it to the clipboard only when it has exactly
  the shape the daemon writes (`copy_rule.text`).
- **What holds.** The token is in the component's state only while the
  invitation shows and is dropped when the owner hides it. It is not in the
  session's transcript, the shared record, a log, a URL, the catalogue (which
  holds its digest) or another page. A stolen owner page can mint three
  invitations an hour for its credential, and each is a membership that
  outlives the page; 051's addendum prices that.

## The home page

Protocol-change/065 and `docs/design-notes/web-workspace-mode.md` add a page
bound to no session: the principal's home, which lists the sessions the
credential may see, grouped by workspace, with resident and saved marked.
`loom ui` with no `--session` sends `ui.link` without a `session_id`
(an operator's page unless `--observe`; `loom ui --session ID` keeps its
observer default) and prints `/ui/home?ticket=<t>`.

A `ui_sessions.Grant` now names a `Scope` (`Session(id)` or `Home`) and a
`Reach` (`OneSession` or `Workspace`; the Home button and the tickets a page mints read it). The
scope is part of redemption: a session's ticket at the home exchange and a
home's at a session's are each spent and refused (`OtherScope`). The page cap
(`max_pages`) is counted per principal and per scope, and a home lives
`ui_sessions.session_ms`, as a session page does. The router adds `GET /ui/home`, `GET /ui/p/<key>/home`
and `GET /ui/p/<key>/home/ws`, checked in the session routes' order against a
`Home` grant (`server.home_grant`); there is no membership check, since there
is no session. One function (`server.entered`) builds the exchange response
for both kinds of ticket.

The socket (`ui_socket.upgrade_home`) shares `websocket` with the session
page and starts `web_view/home` with no relay. The component draws the A2
frame with the sidebar (`sidebar.home`, a "Home" entry above the rows), a
list per workspace (`view/home_table`: name, a quiet line with the residency,
the activity word and the age), and no strand panel (the frame class
`loom-home` hides the panel column in the stylesheet). It reads the sessions
with the page's credential digest when it opens and every 30 s
(`ui_socket.home_listing`); that read is also the page's check: a UI session
that ended or a credential that no longer authenticates answers `Closed`, the
page draws the home's words (`ending.home_headline`, `home_advice`) and
the socket closes. The read runs in the component's process, as the
sidebar's does. The only handlers are a running session's rows, and the socket
admits a click beneath them and no other frame (`ui_socket.home_accepts`, next
section).

What each running session is doing is a second read, started by every list that
answers: `Start.activity` hands the ids (at most 24) to
`ui_socket.activity_task`, a weft run linked to the runtime that calls
`server.home_activity`, which is the control command's `sessions.activity`
(protocol-change/050) as one `sessions.Report` per session: the activity, the
final text of the main strand's last finished run (`last_message`, clipped to 280
bytes) and the strands' `Glance`s. The runtime never waits for it, the answer
comes back as `Observed`, and the read covers only the ids the page's credential
holds, re-derived in the registry at each read (050's addendum on members). The
session page's sidebar and the admin page's dots stay on the narrow state word
(`server.session_activity`), so the message and the glances reach the home page
alone. Every field a report holds that a session wrote is untrusted model text,
and the home draws it only as text nodes.

#### The attention inbox

The home's centre lands on the owner's projects when the boards list one
(`web_view/view/projects_home`, protocol-change/051's addendum on the
project-first home). With no project it lands on an inbox when something waits
or runs (`web_view/landing_rule.landing`): a full-height split of a 388px thread list and
a reading pane, each scrolling on its own, with no card and no maximum width
(`view/inbox`, drawn into the centre's body, so it sits at `home.table_path`).
The frame carries the class `loom-inbox` while it shows (`shell.Inbox`), which
gives it a 44px bar and a 184px rail; every other page of the home keeps its
frame. A group's band is sticky across the list, with its name and count at the
left and a gloss at the right (`inbox_rule.gloss`), and a row is two lines: a dot,
the name and an age when the data has one, then a kind chip and the head. Rows,
bands, the pane's frame and the outbox bar pinned to its foot are one module
(`view/inbox_parts`), which `view/attention_thread`, `view/ticket_thread`,
`view/review_thread` and the session threads all call.
The groups are `Needs you` (an approval is pending, or the last run failed),
`Waiting` (idle with a last message, phase 0's stand-in for asks and review: the
page words it as the last thing said and never claims a question), `Updates`
(working) and `Quiet` (idle and silent, folded to one line of names, and never a
session that has a row in the attention feed: `inbox_rule.grouped_with` leaves it
out, because the feed draws its ask, stuck strand or find). A thread
is ordered by session name, because phase 0 has no times and prints no age. What
the counts read is the note under the rail's folders ("Counts read 6 running
sessions. Saved sessions are not checked."), and the number that wait on the
owner is the pill in the top bar. The rail's folders ("Everything, by need" and
one for each group that holds a thread) narrow the list to a group through
`FolderPicked`; the filter is the page's own and the daemon is told nothing
(protocol-change/051, the addendum on the rail's folders). The reading pane shows
the kind's chip, the session and its workspace and state, the last message under
the label "The agent's last message, untrusted text", and the strands'
glances. On a screen under 768px the list is the page and the pane covers it
with a back control (`InboxClosed`). A stuck strand's thread offers Retry and,
beside it, Dismiss (protocol-change/131): Dismiss tells the daemon that the owner
has seen that failure, naming the failed run the feed row held, and the strand
leaves the list until it fails again. The same button is the second action of the
strand's card in a session page's live rail, for an operator's page and not an
observer's. A pending approval is named and
sent to the session's own page; nothing of the approval, and no deciding
control, is drawn on Home.

The centre is decided once per page load (`Model.centre_choice`), when the last
read of the first round has answered (`web_view/landing_rule`): the list, the
activity read of the running sessions, the catalogue summaries of the saved ones,
the projects' boards and the feed, each due only when the page asks it, in any
order. The round puts the inbox there when anything across them waits or runs,
and the composer otherwise; an unreadable, overtaken or empty answer counts as an
answer. No later read changes it, so a missed or late read, or a session that starts working later,
never replaces a pane or a composer the person is using. Only clicks change it:
"New session", the list link, a composer control, and the "Inbox" control, which
is drawn whenever the inbox has a thread and the centre is elsewhere. An inbox
whose threads all go away says "Nothing waits on you right now" and offers "New
session"; it does not switch by itself. The sentence is never drawn beside an
attention row. A saved session whose catalogue summary holds a pending approval
or an open ask is a row under "Needs you", and one with open finds a row under
"Finds", so every count the headline takes from the catalogue is a row the person
can act on; the row names the session, words its counts and the oldest open age,
and its one action is `Opening`. The thread shown by default stays shown.
An observer's page lands on the same inbox read-only. Pressing a
thread is `InboxOpened`; "Open session" and "Decide on the session's page" send
`Opening`, the message a list row sends, and every handler is a click beneath
`home.table_path`, which `ui_socket.home_accepts` already admits, so the inbox
adds no admission rule and no frame.

Each thread of the owner's operating home ends in a message field
(protocol-change/118): one box in the pane, and in the outbox bar at the pane's
foot the buttons the session's state offers, which belong to the form through
their `form` attribute (Send
for idle or failed, Queue and Steer for working, Send with a note that a message
starts a new turn and does not decide it for a pending approval, since the
approval parks and the strand is idle). The press is a submit beneath
`home.table_path`, which `home_owner_accepts` admits for the owner's home and
`home_accepts` does not, so a member's home and an observer's draw no field and
the socket would drop the event. The daemon re-derives the page's standing and
the 16,384-byte bound at the press, resolves the session as the page's principal,
and sends a `Prompt` or a `Steer` on strand `main` as a message typed on the
session's own page. The bar says "Not sent." before a send, then "Sending…", "Delivered to
(session) · admitted", "· queued" or "· steering: …", or one of five fixed refusals; none
carries text from the session or the gateway. Once the person has chosen the
list or the composer, an "Inbox" control returns to the landing centre while the
inbox has content.

### Navigation: home to session and back

The second pull request of 065 makes the home and the session pages lead to
each other, in one tab, each page a new UI session.

- **A row opens a session.** A running session's name in the home's table
  (`view/home_table`, beneath `home.table_path`) and its row in the sidebar
  (`sidebar.home(groups, open)`, beneath `home.sidebar_path`) are buttons whose
  message is `home.Opening(id)`, with the catalogue's identity. A saved
  session's row is text on a page minted to read, and a button on a page minted
  to operate (next section). The component asks
  `Start.open`, in its own process, and the answer returns as `Linked`: a
  ticket becomes the `to` attribute of the hidden `<loom-switch>` (the centre's
  last child), a refusal is a `home_table.Note` (`Refused`) beside the row, in
  `sessions.reason_words`. The empty node at the centre's first child remains
  as the path pin, so the table stays at `home.table_path`. Rows are keyed by
  session identity, so a handler's path names its session and not a position.
- **The socket admits exactly that.** `ui_socket.home_accepts` takes a `click`,
  alone or batched, at a path beneath `home.table_path` or `home.sidebar_path`
  and nothing else, where it admitted no frame before. A frame can choose among
  the rows that were drawn and cannot name a session.
- **The daemon.** `ui_socket.ticket_for` now takes a `Standing`: the registry,
  the credential digest, the principal, the ceiling and the reach of the page
  that asked, from `page_standing` for a session page and `home_standing` for a
  home. It checks as before (the page is open, a canonical identity, a
  membership, resident) and mints with the page's own ceiling and its own
  `Reach`, so a page opened from a home is a `Workspace` page and one a link
  for one session opened stays `OneSession`. A forged press for a session the
  principal does not hold is `NotHeld`.
- **The way back.** A session page whose grant has `Reach.Workspace` is handed
  `Transport.home` (`ui_socket.home_capability`) and draws a "Home" button as
  the top bar's second child (`heading.home_link`, at `component.home_path`),
  on the observer's page as well as the operator's. It sends
  `component.GoingHome`, which carries nothing. `ui_socket.home_ticket_for`
  checks that the page is open and that the credential still authenticates as
  the page's principal, and mints a `Home` ticket with the page's credential,
  principal, ceiling and deadline, `Workspace` reach and no login. The observer
  socket admits a click at `component.home_path` and nowhere new. The ticket's
  exchange is `/ui/home?ticket=<64 hex digits>`, which `switch_rule.target`
  accepts as its second shape.
- **What holds.** A chain home, session, home ends with the first home's
  deadline (`mint_before`). An observer page opened from a link for one session
  still draws no sidebar and no Home control. `ui_route_test` reads the chain,
  both reaches and the refusals; `page_events_test` pins the Home button's path
  and that no other path moved.

### Opening a saved session

The third pull request of 065 lets a page minted to operate open a saved
session, through the control command's own checks. `view/resume` holds the rule
for a saved row: a button on an operator-ceiling page, "opening" while its
resume is out, text for every other saved row meanwhile and text always on a
read-only page or for a session the catalogue reports `Reserved` or
`RecoveryBlocked` (`sessions.Blocked`), or a reservation whose start failed
(`sessions.FailedStart(reason)`, drawn as "failed to start" and the reason in a
text node, with the same Archive and Delete a blocked row has). The press is `home.Resuming(id)` or
`operator_page.Resuming(id)`, beneath the regions the sockets already admit.

The component calls `Start.resume` or `Transport.resume`, which starts the
daemon's task and returns, so the Lustre runtime is free while a session
starts; the task's answer arrives as `Linked`. `ui_socket.resume_task` runs
`resume_for` in a weft run (one task, no deadline, linked to the
runtime): the page is open, its ceiling is Operator, `session_authority` finds
Owner or Operator in the target (an observer member is `NotOperator`),
`manager.open`, a `weft/poll` over `manager.get` for at most
`ui_socket.resume_wait_ms` (30 s), and then `ticket_for`'s own checks and mint.
Any refusal of the open or a wait that runs out is `NotOpened`, in fixed words,
and mints nothing. `ui_route_test` runs each step against a real registry and
`home_test` and `session_switch_test` read the rows and the messages.

### Creating a session

The fourth pull request of 065 lets the owner's home make a session. The owner
picks a workspace the owner already has a session in, or, since
[protocol-change/074](../../protocol-change/074-web-new-folder-sessions.md),
types a folder inside their home directory (below). `ui_socket.home_create_capability` hands `Start.create` to a page whose principal
is the daemon's owner and whose ceiling is Operator, and to no other, so any
other home draws nothing (`view/create` has `Never`) and drops the messages.
With it `view/home_table` draws a "New session" button at the head of each
workspace and, under the one pressed, a form: an optional name, a "Shareable"
checkbox and Create and Cancel. The workspace is the catalogue's text carried by
the message the server drew (`home.Choosing`, `home.Creating`), and the form's
fields are decoded totally (`view/create.fields`: one `name`, at most one
`shareable` that reads `on`, nothing else). A tick of Shareable creates the
session `session_only`, the scope an invitation needs (`NotIsolated` otherwise),
so the invite control is not a dead end afterwards.

When the daemon's configuration defines model profiles
([protocol-change/076](../../protocol-change/076-config-profiles.md)), both
forms also draw a select of them after the Shareable box, with the default roles
first, so the owner chooses the model set a session uses. The page is told the
names once, when it opens (`Start.profiles`, read by `upgrade_home` from
`server.HomeAttachment.profiles`), and only a page that holds `Start.create`
is told. A profile name is the daemon's text, so it is an `<option>`'s label and
never an attribute; an option's value is its position in that list, and
`create.fields_with_profile` turns the submitted position back into a name from
the same list, so the browser can choose among the names the page drew and name no
other. `create_for` passes the choice to `server.create_session`, which checks it
against the configuration again, and a profile the configuration no longer
defines is declined as `creations.UnknownProfile` in fixed words.

The same forms draw a second select, "Main model", of the daemon's
`[models.<key>]` keys ([protocol-change/080](../../protocol-change/080-session-model-choice.md)),
read once when the page opens (`Start.models`, from `server.HomeAttachment.models`)
and drawn the same way: the key is an `<option>`'s label and never an attribute,
the value is its position, and `create.fields_with_roles` turns the position
back into a key from the same list. It is independent of the profile select, and
the two choices travel together as one `creations.Roles(profile, model)`. Only
key strings reach the page; nothing else of a model entry does. A key removed
from the configuration since the page opened is declined as
`creations.UnknownModel` in fixed words.

`ui_socket.create_task` runs `create_for` in a weft run of its own (one task, no
deadline, linked to the runtime) and returns at once; the answer arrives as
`home.Created`. `create_for` is the control command's `sessions.create`
(`server.create_session`, the one function both call) made on the page's behalf
and re-derived from the grant: the page is still open (which is also the epoch
check, since a page lives in this daemon's memory), the ceiling is Operator, the
credential still authenticates as the principal the page was admitted for and
that principal is the owner, the name passes `creations.chosen_name`, the
workspace is one the owner's own authorized read lists, and the credential has a
creation left (`ui_sessions.reserve_creation`, ten an hour, counted apart from
invitations). Then `create` makes the session under a key drawn for the call,
`daemon.session_created` is logged with the principal and the session, and the
session is opened and ticketed as a resume's is (`opened_ticket`). A session made
and not started is `Unstarted`: it carries the owner's startup reason (protocol-change/055) and whether the never-initialized reservation was released (protocol-change/074, addendum F195). The socket takes the
form's `submit` beneath `home.table_path` for that page only. That admission is
the one rename already has (`home_owner_accepts`, protocol-change/067): the owner's
socket admits a submit beneath the table when its home holds either the rename or
the creation capability, which are separate and are given on the same condition,
and every other home keeps `home_accepts`, which admits clicks alone. The socket
admits by path and does not say which form a submit is. The two forms sit at
different paths, each handler has its own decoder, and the decoders refuse each
other's fields (`text` for a rename, `name` and `shareable` for a creation), so a
submit reaches one handler and one message. `ui_route_test`, `ui_socket_test`, `ui_sessions_test` and
`home_test` read each refusal and the admission.

#### New session

Protocol-change/074 adds an "Other folders" section after the home's lists
(`view/folders`), drawn only where `view/create` is `Offered` and the page has
read its list. It holds one "New session" button and one row for each remembered
folder that no group already shows. The button opens the one form for a session
that does not belong to a group the page draws (`create.Elsewhere`, then
`create.Sending` while the creation is out). Protocol-change/078 and 085 add
executors and pools to the same form as a choice of where the session runs.

The form has two parts. A "Runs on" choice comes first and is drawn only where the
daemon has executors or pools (`placements.any`), so a single-machine daemon sees
the folder form and none of the distributed vocabulary. Under it are the fields
for the choice. The page's own state holds the choice (`create.State`: `Elsewhere`
is this machine, `Chosen(choice)` an executor or a pool), and a card's button sends
the choice it was drawn for, built by the server from the names it was given, so
no executor or pool name is a form field. The submit carries only what a person
typed or picked from a list, and a forged `executor` or `pool` field is an extra
field and refuses the event.

**Runs on.** The first card is the daemon serving the page, worded `<name> (this
machine)` and chosen by default (`Start.machine`, the daemon's node name). Then
come a card for each executor and each pool, in the configuration's order: the name,
the kind, a state pill, what the executor's operator declared about it, how many
scopes it reports free and any contradiction between its census and its
declaration, and a Choose button. The state is what the daemon found a moment
before the form opened, by connecting to each executor under the same bounds
`deployment.status` uses (`client/deployment.placed`), and it is advice. A `down`
executor is drawn with that word and can still be chosen, because the daemon
decides again when the session opens. The state is `ready`, `degraded` (the
executor's report names a reason), `full` (every scope it admits is held) or
`down`, and the pill uses the three tints the page already has, `online` for
`ready`, `pending` for `degraded` and `ended` for `full` and `down`
(`placements.pill_class`; a card that has not been checked yet also reads
`pending`), so no colour is added. One line under the cards says where work
happens for the choice: "Commands run on exec (linux/x86_64); the conversation
stays on box.", "Commands and the conversation stay on box." for this machine, and
for a pool that the daemon picks the executor when the session first opens.

The form opens at once, with cards drawn from the names the page was told when it
opened (`Start.executors`, `Start.pools`, the daemon's startup capture), and the
read of the states runs in a weft task the daemon starts (`ui_socket.read_task`),
so the page's runtime never waits on a connection. Its answer replaces the cards,
numbered so that an older read cannot overwrite a newer one; if it never comes, or
gives nothing, the cards stay as names and the form says so. Choosing a card is a
click beneath the sessions list's section, where the home already admits one, so
the owner's socket admits no new event class (`ChoosingHere`, `ChoosingPlace`).
The read's answer changes what a card says without changing `create.State`, so the
memoized table's key includes the cards (`create.cards`).

**This machine.** The workspace is a field, so `view/create.typed_fields` accepts
exactly one `path`, one `name`, at most one `shareable` and nothing else, and the
profile, model and remembered-folder selects are read by
`typed_fields_with_roles`. The remembered folders are a select beside the path
field, drawn only when the page has some: an option's value is its position in the
list the page drew, its label is the path as a text node, and a path typed in the
field wins over the select. A creation names a `creations.Place`: `Typed(path)`
for either (the select is only a way to fill the same field), and `Drawn` for a
group's own button. The submit sits beneath `home.table_path`, so the owner's
admission is unchanged.

`create_for` resolves the place before anything is created (`placed`). A typed
path goes to `client/daemon/new_folder.check`: the text rule, `~` expansion,
`bootstrap.canonical_directory`, the rule that the canonical folder lies strictly
inside the canonical home directory with no hidden segment below it
(`creations.inside`), and ownership by the home directory's owner with owner
read, write and search. A refusal is `NotAFolder` or `OutsideHome`, in fixed words
that never say the path. A `Drawn` workspace is accepted when the owner holds a
session in it, or when it is one of the owner's remembered folders, which is then
judged like a typed path, so a folder deleted since is refused at the press.

The remembered folders are the catalogue's `catalogue_recent_folders` (version 8,
ten rows, ordered by an autoincrement sequence that is also the entry's identity).
`server.create_session` remembers the canonical workspace once a session exists, so
every surface feeds it. `Start.folders` (`home.Folders`, given on the creation
capability's condition by `ui_socket.home_folders_capability`) reads the list after
each list read (`recent_for`, which leaves out folders outside home) and forgets
an entry by its identity (`forget_for`), each in a task after the same owner check
as a creation. The rows are keyed by that identity, and a path is drawn only as a
text node.

**An executor or a pool.** The folder field gives way to a select of the workspaces
that place registered. The page learns them from the same read as the states:
`placements.Report.workspaces` is the names in the executor's own report (names
and never roots, `node_report.ExecutorFacts.workspaces`), and
`placements.PoolReport.workspaces` is the names every reached executor of the pool
registered, because a first open can land on any of them. The select's values are
positions into that list and the decoder (`remote_fields`) turns a position back
into a name, so, when a list is known, the browser can name only a workspace the page drew
and the daemon's "serves no workspace" refusal is a backstop the form cannot
reach; it can be reached only through the typed fallback below. A place
whose workspaces are not known, because the read is still out or the executor is
down, not heard or reported none, draws a note ("exec has not reported its
workspaces; type the name it serves.", `unknown_words`) and a text field for the
name instead. `remote_fields` then holds the typed text to
`creations.registered_name`, the grammar the daemon applies, and the daemon's
refusal of a name the executor does not serve comes back on the form and leaves the
field to correct. As soon as a list is known the select replaces the field. There is no Shareable box, because the daemon makes a session on
an executor or in a pool session-only whatever the form says, and the profile and
model selects are the same as on the folder form. The creation names an executor
(`creations.Registered`) or a pool (`creations.Pooled`); the daemon checks the
executor or pool against its configuration again (`executor_unknown`,
`pool_unknown`), and for a pool picks the executor when the session first opens, in
the pool's order.

**Profile and model.** When the configuration defines `[profiles.<name>]` or
`[models.<name>]` entries, every form draws a select for each, in the daemon's
order, with "Default" first (protocol-change/076, 080). A value is a position into
the list the page drew, so a name is never an attribute and the browser picks among
what was drawn. A line beneath says that Default uses the configuration's roles, a
profile sets the roles, and a model replaces the main model the profile gives; the
server resolves them in that order (`profiles.resolve`). The line is a
`home-create-note` and not a hint, because the stylesheet hides the hints after the
name field once it holds a name.

#### Projects and a ticket's page

A daemon with project mode adds a Projects section (protocol-change/106, the addendum on
the web view). It is the head of the inbox list while the rail's "Projects" folder is
chosen, which an owner's operating page always lists; it was the first 211 px of every
page's first screen until the fidelity pass of 2026-11-24 took it out of the flow. It
answers one question, what is waiting on the owner, and a project with
nothing waiting is one line. A project with tickets that need a person lists them
under the daemon's stage word (delivery, answer, review, blocked, failed, then a
stage this client does not know but the daemon spelled `person/...`), most urgent
first and newest first within a stage, each as a button with its title and age, and
ends with the line that counts the rest. The order and the words come from
`session_view/project_board`, which the terminal's board screen uses too. The section
is given on the creation capability's condition (`Start.projects`, from
`ui_socket.home_projects_capability`): the owner's operating page, and no other.

A ticket's button opens its page in the centre (`Ticketed`). The page says why the
ticket was allowed in words from its Mandate, shows the worker's question with an
answer box, lists the messages the worker was given and offers the worker's session
through the row's own open or resume press when the page holds that row. The form
sends the question's sequence number it was drawn with and one text field. A stale
answer is refused by the daemon and the page says the question changed and that
nothing was recorded, keeping the text. Reads run in weft tasks behind the owner
check (`projects_for`, `ticket_read_for`, `answer_for`) and an unchanged board
revision changes nothing. The addendum states the routes and their authority.

#### Sessions on other orchestrators

A deployment with more than one orchestrator adds a group, "On other orchestrators",
after "Other folders" (`view/elsewhere`, protocol-change/085). A session is served by
the orchestrator that created it, so this daemon lists only its own; the group lists,
for each other orchestrator the daemon is configured to ask, the rows that orchestrator
reports, drawn under its configuration key and address as text. It is given on the
creation capability's condition (`Start.elsewhere`, from
`ui_socket.home_elsewhere_capability`): the owner's operating page, and no other.

Each list read starts one read of the first page of every other orchestrator
(`client/elsewhere.heard`, which dials only the orchestrators of the daemon's own
configuration, each connection bounded at one second and each ask at one second more,
under a three second deadline). It runs in a weft task (`ui_socket.read_task`), so the
page's runtime never waits on a connection, behind the same owner check as a creation
(`elsewhere_for`). The answer is numbered by `Model.elsewhere_reads`, and an answer a
newer read overtook is dropped, as a placement read's is. The page is given the key, the
address and, for each row, a fixed state and text (`web_view/elsewhere`); it is given no
node. An orchestrator that did not answer is one line, "No answer in time from
this orchestrator.", and is never drawn as an empty group.

A row is information and not a door: this daemon cannot open another daemon's session
for a browser. Its "Where" button (`Locating`) opens a detail under the row with the
launch line that reaches the session on the machine that has it, in a `<loom-copy>` box
of the subject `launch` (`web_client/copy_rule` copies exactly `loom --addr`, an address,
`--session`, an identity and the fixed `--token-file` ending), and the words are those the
terminal prints for a `not_owner` answer (`session_view/launch_words`). A group that has
more rows than the page holds has "Show more" (`ShowingMore`), which asks for the page after
the last row the page holds for that group, and `MoreRead` joins it only if no newer
first-page read has replaced the rows, up to `elsewhere.max_rows`.

Both buttons are clicks beneath the sessions' region (`home.table_path`), where the home
already admits clicks, so the socket admits no new event class, scope, route or content
security policy change (`ui_socket_test` pins the admission and the near misses). A press
names the orchestrator and the session the server drew into the tree, and the page honours it
only for a group and a row it holds. Every name, address and path is a text node, no class,
attribute or key is built from one, and the group reuses the page's existing tinted boxes and
hairline borders.

### The admin page

The fifth pull request of 065 gives the owner a page to see and change who has
access (protocol-change/065, the fifth addendum). It is the third scope under the
ticket, cookie, key and nonce machinery: `ui_sessions.Admin`, with its own
exchange (`/ui/admin`), page (`/ui/p/<key>/admin`) and socket (`.../admin/ws`)
and a lifetime of `ui_sessions.admin_ms`, fifteen minutes, or the minting home's
deadline if that is earlier. A ticket is honoured only at its own scope's
exchange, so a session's and a home's are spent at the admin exchange and an
admin ticket is spent at theirs. The only way to a ticket is the "Admin" button
on the owner's home, which `ui_socket.home_admin_capability` hands to a home whose
principal is the owner, minted to operate and fresh (`ui_socket.fresh_home`, the
one function that also refuses a home the bookmark resumed), and `admin_ticket_for` checks again
at the press. `server.admin_grant` checks at every page and socket request that the
grant is of the `Admin` scope and its credential still authenticates as the owner.

`web_view/admin` is a server component in the home's frame with no sidebar and no
panel. Its reads and its five changes both run in weft tasks
(`ui_socket.admin_read_task`, `admin_task`): the Lustre runtime never waits on the
registry, a read's number is how an answer that was overtaken is dropped, and a
change is followed by a read so the page shows what the catalogue now holds. A
read is the principals with their credential state (`manager.principal_page`),
the owner's sessions (`authorized_page`) and, once the owner has chosen one, its
members (`manager.session_member_page`, the `sessions.members` read). The page
draws two lists in `view/admin_people` and `view/admin_sessions`: the people
(owner first, each once, with `People · 5 · 1 invited` for the heading and an open
claim drawn in its person's row) and the sessions with a chosen one's members.
Each member of a session has a button that raises or lowers the role and a
two-step button that removes the member. A person's buttons follow what they hold:
Rotate and a two-step Revoke access for an active credential, one two-step `Void
invitation` for an open claim, Rotate alone for none. Identities are drawn as a
prefix and eight characters with the whole in a `title`
(`grants.short_identity`). A form invites a new person into the chosen session
with a name and a role (`admin_sessions.fields` is the one rule for what the form
may hold); a session whose members read reports the `workspace_private` scope
(`grants.Selection.scope`, the `scope` field of `sessions.members`) draws one
sentence in its place, since the registry would refuse the invitation. The two-step shape (`view/admin_buttons`) is a
guard against a mis-click: the first press shows what will happen in words that
name the person and the second sends it. While a change is out every button is
drawn disabled.

The one secret the page holds is a claim. An invitation or a rotation returns the
token to the page that asked; the component holds it until the owner presses "Hide
the token" and draws it once in the session page's copy boxes
(`view/admin_claim`, `<loom-copy>`), beside the action that made it: under the
invitation form for an invitation (`admin_claim.for_session`) and under the
person's row for a rotation (`for_person`). Nothing on the page is sticky, and
`scripts/web_client_css_check.sh` refuses a `position:sticky` rule under
`.admin-body`. The box leads with the browser claim address (`share.handover`:
`http://` and the page's host, `/ui/claim`, a `<loom-copy subject="claim-address">`),
then the token, then the `loom claim` command for a person who has `loom`. Each
claim place is one child of its parent, `element.none()` when no claim belongs
there, so a claim appearing never moves another path and the differ never has a
reason to resend the token (`admin_test` diffs the real patches and finds the
token in the one that shows it). A notice is a line beside what was acted on
(`view/notice`: `Said` fades, `Refused` stays), and a refused fourth grant names
the count and the UTC time a place frees (`ui_sessions.reserve_invite` answers the
wall-clock instant). The catalogue keeps only a claim's digest, so no
read carries one, and no frame of the admin socket carries `loomclaim_` except the
one that shows the owner a claim they just made. `ui_route_test` scans the real
socket's frames for it and `admin_test` pins the display's life.

Every change is `ui_socket.admin_for`, made afresh from the grant: the page is open
(which is also the epoch check), the ceiling is Operator, and the credential
authenticates as the principal the page was admitted for and that principal is
the owner; then `manager.administer`, which authenticates the credential and the
epoch again. An invitation, a rotation and a role raised to operator each take one
place from `ui_sessions.reserve_invite`, the allowance the session page's
invitation control already used, so the fourth grant in an hour across the two is
`TooMany`; lowering a role, removing a membership and revoking credentials cost
nothing. The invitation's dispatch (`invitation`) is shared with the session page,
and a refusal that made nothing gives the place back through the same
`give_back`.

The admissions are the paths the two sockets take. The owner's home that holds the
capability takes `home_admin_accepts`: the clicks and submits `home_owner_accepts`
takes, and a click at exactly `home.admin_path` (`"0\t0\t5"`, the bar's last
child). The admin socket takes `admin_accepts`: a click or a submit beneath
`admin.body_path` (`"0\t2\t1"`) and nothing else. `ui_socket_test` pins both and
the near misses, `home_test` and `admin_test` pin where the view puts its
handlers, and no path an earlier pull request pinned moved.

The page's lifetime is a quiet pill in the bar, `ends in 14m`, and no sentence of
the body. `admin.Start.ends_at` is the instant the page ends, read once as the
socket opens from the live UI session's deadline (`open()`, which answers on the
table's monotonic clock and is carried to the wall clock the reads are counted
in), so it is an in-daemon value. The pill draws it as
`home_bar.ending`: the text `ends in ` and a `<loom-elapsed remaining="...">`
that counts the milliseconds left down in the browser (`duration.remaining`,
whole minutes rounded up and then seconds) and anchors again on every new figure.
It is drawn after the first read, which is when the component has a clock
reading to count from.

Three details of round 5 (B20). A claim's box opens with an empty `<loom-reveal>`,
which scrolls the box into view once when it is inserted, and each secret shares a
row with its copy button. The invitation form is keyed by how many invitations the
page has made, so an invitation opens a fresh form with its name empty, and the
box no longer states a role, since the member's row does. The refusal of a spent
allowance draws the time a place frees in a `<loom-time at=ms>`, which the browser
words in its own zone with the UTC time in the element's `title`. Each session's
row says its people and scope after its path, from `Snapshot.summaries`, one
`session_member_page` call for each listed session.

#### Deployment: the machines list and a page for each machine

Below People and Sessions the admin page draws a Deployment section
(protocol-change/085, the addenda of 2026-10-16 and 2026-10-19). Under its heading is
one line that counts the machines by group and says whether all are ok or how many
need a look, with the first reason one is not ok (`machines.summary_words`, for example
"5 machines · 2 orchestrators · 3 executors · 1 degraded · 1 down · 1 not linked from
here: box: …"), then a line when this daemon's copy of the session directory is
unconfirmed and one when the daemon left something out of the reply to fit a frame
(`view/admin_machines`).

The machines are grouped by what they do (`machines.group_of`): Orchestrators, with
this daemon first and marked "this daemon", Executors, and directory members that are
neither, then the Pools the daemon configures (`placements.pools` of the reply). A
group with nothing in it is not drawn. A row is the machine's name and state pill and,
quieter under them, its node string when that differs from the name
(`machines.title`), and then only the facts its group has: an orchestrator's build,
resident sessions, slots, uptime and last report, or an executor's platform,
enforcement, toolchains, open scopes and last report. A fact the machine did not state
is left out rather than drawn as a dash, and the ledger's standing is stated only on a
daemon that runs from a ledger. A pool's row says how many of its executors could take
a session now and which executors it admits; it is not a button. The pill is one of
the three tints the page already has (`machines.pill_class`).

A daemon with no `[distribution]` table is named by the BEAM (`nonode@nohost`, or a
generated profile name), which means nothing to a person. The reply says so
(`"distribution": "none"`, from `deployment.Footing`), and when it lists only the
asking daemon the section draws one card titled by the machine's host name (the
reply's `host`, which the daemon reads once at start with `ffi_os.host_name`) and
labelled "This machine", or titled "This machine" when there is no host name, with
its build and sessions and a quiet note that distribution is not configured,
pointing to `docs/distributed-setup.md`. The made-up name is drawn nowhere, the machine's own page
included.

The markup is one tree at every width and no row is a table cell, so no column can
starve another. Each group is a list tinted like a raised surface with a hairline
border and a hairline between rows. On a wide screen a row's name block is on the left
(at most 15rem) and its facts wrap on the right; at 640 px and narrower the facts stack
under the name as label and value. Pills and fact labels never wrap, a name breaks only
where it would overflow, and only the node string may break anywhere. The home and the
admin page keep a 16px side gutter on a phone.

A machine is a node the daemon dials or a member of the membership ledger that it
does not (`web_view/machines`). The second kind is listed because the ledger is the
deployment's membership and an owner who revokes a member must see the ones this
daemon cannot reach. It is marked "not linked from here", shows no state, and is never
dialled: its row has no read, and choosing it opens a page whose Overview says so. The
two kinds are merged by node name when the document is decoded.

The read is `deployment.status` made by the daemon as the control command makes it,
with the ledger's members (`server.admin_deployment`), decoded by the page's total
decoder (`machines.decode_overview`, `machines.decode_detail`: only the members the
protocol requires are required, every text and list is bounded, a state it does not
know is refused). It runs in a weft task of its own (`ui_socket.admin_deployment_task`)
behind the owner check (`admin_deployment_for`), apart from the people read, so a
fan-out that waits seconds on a node never delays the catalogue. The page numbers its
deployment reads (`Model.deployed`) and drops an answer a newer press overtook, rather
than holding to one read at a time. Pressing a machine's name (`MachineChosen`) reads
that one node, which returns its long lists, and opens its page under the section. The
asking daemon is listed and is not read, because the daemon resolves a key against its
configuration and it is no key of it.

A machine's page has four tabs (`TabChosen`): Overview (health and the daemon's fixed
reasons, build, protocol, uptime, the link from this daemon and the relations it
reported), Sessions (the catalogue's rows on the machine, the counts the orchestrators
report, and the rows other orchestrators list as placed on the machine, matched by the
executor node a row names and grouped under the orchestrator; this tab reads the other
orchestrators through `ui_socket.admin_elsewhere_task`), Access (the ledger row, the
directory seat, the head the member reported and when, its links, the certificate pin
and the commands) and Activity (scope counts, the scopes that block a reopen, and the
moves with phase, stall time and reason).

The page runs nothing. There is no terminal and no enroll, renew, revoke or release
button: those sign ledger entries with a key that lives on the operator's machine or
open an executor's ledger with its daemon stopped. The Access tab states the exact
command in a `<loom-copy subject="operate">` box (`web_view/operator_commands`): `loom
distribution renew NAME` and `loom distribution revoke NAME --reason 'REASON'` for a
member, `loom distribution enroll NAME --node NODE --role ROLE --links THIS` for a node
the ledger does not list, and `loomd executor release SESSION` for each stuck scope.
Each name is one shell word, single-quoted with escaped quotes when it is not plain,
and a name that cannot be made safe gets no command; the copy box checks the same
grammar in the browser (`web_client/copy_rule`).

Every control is a click beneath `admin.body_path`, which `admin_accepts` already
admits, so there is no new scope, route, ticket, event class or content security policy
change. Every name is a text node, no class, attribute or key is built from one, and the
style is a tinted block with a hairline border and no accent bar or shadow. The owner's
operating home draws a one-line strip under the bar naming the peer orchestrators
(`view/elsewhere.strip`), as text with no handler.

### Stopping, archiving and deleting from the home

The home offers the owner the three session operations the daemon already has
(protocol-change/065, the addendum on session actions). A running row has a quiet
`Stop`, a saved row `Archive` and `Delete`, in one `home-acts` group after the
row's own button (`view/home_table.Manage`, `web_view/actions`), so the row's own
path and the paths the socket admits are as they were: the buttons are clicks
beneath `home.table_path`, which every home's socket admits for a row. What makes
a button exist is `Start.manage`, which `ui_socket.home_manage_capability` hands
to the owner's operating home that a `loom ui` exchange opened (`fresh_home`, as
for the Admin button), so a member's home, a read-only link and a home a bookmark
resumed draw nothing and ignore the messages. Archive asks at once, and so does Stop on an
idle row. Delete takes a second press in the row: the row's words become `Delete
this session? This cannot be undone.` with a Delete and a Cancel
(`home.Confirming`), and only the second press asks. Stop takes the same step, as
`Stop this session mid-turn?` in a neutral tint, on a row the page's own activity
read has as working or needing the person; a confirmation acts only for the row
and the action that are confirming, so a forged one does nothing.

A press is a message that names the session the server drew into the row. The
component starts the daemon's task (`ui_socket.manage_task`, a weft run) and
returns, and the answer is `ActionAnswered`: the page says what happened in fixed
words (`actions.done_words`, `actions.reason_words`), as a `home_table.Note` that
sits in the row, or in the workspace's heading naming the session once the row is
gone, and never moves the list (a completed one fades, a refusal stays), and reads
its list again, so a stopped session shows as saved and an archived or deleted one
is gone. While one
request is out every other press asks nothing. `ui_socket.manage_for` decides
each press from the attachment, again at the click: the home is open and fresh,
minted to operate, its credential authenticates as the owner, the target is a
canonical identity. A stop is `manager.stop_session` followed by a bounded
`weft/poll` wait (`stop_wait_ms`) for the registry to hold the session saved;
an archive is `manager.set_visibility` and a delete `manager.delete_session`,
which authenticate the credential and the epoch in the registry's own turn and
refuse a session a process still holds (`Running`, in the words "That session is
still running. Stop it first."). `HomeAttachment.sessions_directory` is the
daemon's own directory a delete removes from. `ui_route_test` drives each action
against a real registry and every refusal.

The sidebar offers the owner the same actions on its own rows (protocol-change/065,
the addendum on archiving from the sidebar). `view/archiving` draws a quiet button
after each row's own button, `Archive` on a saved or blocked row and `Stop and
archive` on a running one, which the stylesheet shows on hover and on keyboard
focus and never removes from the tab order. A press opens the row's question and
asks nothing; the question names both steps for a running row and the session as a
text node. The confirm asks for `actions.StopArchive` or `actions.Archive`, chosen
by the server from the row's residency, as one `manage_task`: the daemon stops the
session, waits for it to be saved, and archives it. The home and the session page
are handed the same capability by `home_manage_capability` (the session page's is
`Transport.manage`, dispatched as `ManageAnswered`), so a bookmark's page, a member's
page, a read-only link and a page of one session draw nothing. The session on screen
has no button, with the reason in its `title`. `sidebar_archive_test` reads it.

#### Moving a session, and giving a move up

Move (protocol-change/085, the addendum on Move and Abandon) rides the same path and
reads before it asks. A saved row on an executor has a `Move` beside `Archive` and
`Delete` (a row with no executor has it disabled, and its `title` says why). The first
press is `actions.Destinations`: it changes nothing, the daemon reads the deployment in a
`manage_task` (up to its four-second bound) and answers `actions.Heard`, and the page's
stage becomes `actions.Choosing`. The row's words are replaced by a button for each
orchestrator that could take the session and a line for each that could not, with the
reason in fixed words (`session_view/move_candidates`). A button is `MoveChosen`, which
the page honours only for a destination it was offered; it opens the question Delete
uses, `Move this session to bravo?`, and its button, `MoveConfirmed`, asks for
`actions.Move(to)`. `ui_socket.manage_for` runs the daemon's own `server.move_session`
under its usual `fresh_home` and `owner_operating` checks, so a resumed home, a member
and a read-only page reach nothing, and the daemon checks only that the destination is one of its configured orchestrators, not that it is still eligible. The
row then reads `moving to bravo` from its residency. `home_test` and `ui_route_test`
drive each step and each refusal.

The session page's Session tab says where the session runs, under the workspace:
`runs on box (pool builders)`, as text, from the registration. Only the owner's page
says it.

Abandon is on the Admin page, not on the home row. A machine's Activity tab lists the
moves the asking daemon has in flight, and when that daemon is a directory member each
has an `Abandon` (`grants.AbandonMove`, run by `ui_socket.admin_for` through the
Admin page's `administering` re-check). It is two presses, and the question says that if
the receiver has already taken the session the move finishes instead. A daemon that is
not a member answers `NotMember`, and the page draws no button.

### The browser login and the home's sign-ins

Protocol-change/065's eighth pull request lets a browser come back to its
home a month after `loom ui`, with no `loom`. `loom ui` with no `--session`
(and without `--no-remember`) mints a `Remembered` home ticket; its exchange,
in `server.entered`, also sets a login: a token whose chain is an HMAC from the
daemon's root key (`<state-dir>/browser.key`, read once at `--ui` start by
`ui_login.root_key`), whose caveats say whose it is, its ceiling, its reach,
its expiry (thirty days, fixed), its login key and the digest of a nonce, and
whose only record on the daemon is one catalogue row of kind `browser`, keyed by
the digest of the token's public identifier. The token is a second cookie,
`loom_login`, scoped to `Path=/ui/l/<key>` and living to the token's expiry; the
exchange page carries the key and a nonce, which `web_view_enter.js` keeps in
`localStorage` under `loom.login.<key>`. `host/login` is the pure part (grammar,
chain, intersection), and the identifier authenticates nothing: every
credential lookup names the kind its digest was made as (`storage/access`), and
a wire path can only make a bearer.

The bookmark `/ui/l/<key>/home` is a `GET` that serves a fixed page
(`page.login_page`), whose script (`web_view_resume.js`) posts the stored nonce
to the same path under `form-action 'self'`, the one document with that policy.
`POST /ui/l/<key>/home` (`server.login_resume`) checks the sender is this
origin's own page, a small declared form, a control-class parser permit and the
body; then `ui_login.resume` opens each of up to four `loom_login` values in
turn (parse, chain, caveats, the path's key, the nonce, the clock) and only for
the first that holds asks the registry whether its row is active, a login, and
the token's principal. The answer is the exchange page of a new home, a
`Resumed` one, whose ticket is minted and redeemed in the same request. A login
narrowed to one session (`s`) mints that session's page instead, never a home.
Every refusal is one `401` document that echoes nothing.

Pages know their login. A ticket carries the `Issuer` (fingerprint, expiry, key)
of the context that minted it, and the page keeps it (`ui_sessions.login_of`);
every ticket a page mints carries the page's `Origin` and login too, so a chain
from the bookmark stays `Resumed` and keeps its login, and a device link inherits
the issuing login's expiry. The home reads the principal's own logins with its
sessions (`Start.signins`, `ui_socket.signins_read`) and draws them in the
account panel (`view/signins`, beneath `home.signins_path`, which has not moved:
the region is still the centre's third child, and the stylesheet floats it under
the bar). The person's name in the bar is the button that opens it, inside a
`<loom-popover>` that toggles it in the browser with no server state
(`view/home_bar.account`); the panel opens by itself while a device link is on
show. The centre of a home is the session list and nothing else. "This browser" marks the
page's own, "Sign out" and "Sign out everywhere" end the principal's logins
(`manager.revoke_login`, `revoke_logins`; the registry drops its frame memo, and
`ui_sessions.end_login` or `end_logins` then drops every page and ticket the login
opened, so each ends at its next request or frame), and a fresh home alone has
"Sign in another device", a ten-minute `Remembered` ticket
(`ui_socket.device_link_for`) that costs one place of the grant allowance an
invitation shares and is shown once in a `<loom-copy subject="device">` box. A
resumed home is handed no device capability and the daemon refuses the request
from one. The Admin button, which only a fresh home may reach, is the same
rule (`fresh_home`), and the admin page lists each principal's sign-ins with a
two-step revoke (`grants.Logins`, `grants.RevokeSignin`), made as the owner at the
click like its other changes.

### Renaming a person

Protocol-change/065's tenth pull request adds `principals.rename`
(`client-protocol` section 3.26) and two surfaces for it. The home's account panel
opens with a "Your name" form (`view/your_name`, beneath `home.signins_path`): the
current name is a text node in the lead, the field sits in a `<loom-rename>` that
copies it in the browser, and the form is keyed by how many times the name changed.
`Start.rename_self` is `Some` for a page minted to operate, whoever its principal is,
and the daemon renames the page's own principal and no other
(`ui_socket.rename_self_for`, run by `rename_self_task`); a refusal is the fixed
words of `web_view/names`. `Start.who` reads the principal's name with every list, so
a name the owner changed reaches an open home. The home's socket admits the form's
`submit` beneath the panel for every home (`ui_socket.home_event`, 051's addendum on
the name form). On the admin page every person's row, the owner's too, has a Rename
button that opens an in-row form (`admin.Editing`, `view/admin_people.rename_form`),
whose submit is the page's seventh change (`grants.Rename`, `ui_socket.rename_for_admin`):
it grants nothing and costs no allowance. Both go through `manager.rename_principal`,
one registry turn that authenticates the caller and the epoch, applies the claim's own
name rule (`storage/access.rename`) and drops the authority memo.

### The browser claim

Protocol-change/065's ninth pull request lets an invitee with no `loom` redeem a
claim in a browser. `GET /ui/claim` serves a fixed form (`page.claim_page`: a
token field, an optional name field and the words that say the inviter's name is
kept when it is left empty), under `form-action 'self'`, the second document with
that policy. `POST /ui/claim` (`server.claim_submit`) takes the sender (this
origin's own page, `none` refused as for the resume), a small declared form and
the body, and then checks the token's shape (`loomclaim_` and 64 lowercase hex,
after trimming a paste's spaces) before anything is reserved or looked up, so a
bearer, a login or a stray word is refused having cost no lookup and no place.
Only a claim-shaped token takes the claim's reservation (`root.acquire_claim`,
one per claim as `/v2/claim` takes it), so a second post of a claim in flight is
refused. `ui_login.claim` draws a login, binds its row to the claim with
the name in the one transaction that spends it (`manager.claim_login`,
`access.claim_login`), and signs the token afterwards for the principal the
catalogue names. The invitee holds no bearer: the login is the credential the
claim made, listed by `principals.list` as the principal's credential with the
claim's instant and counted in `logins`.

The answer is the exchange page of a new `Fresh` `Operator` home, minted and
redeemed in the same request, whose page is the browser of the login (attached as
a remembered exchange's is), and `server.enter_response` sets the page cookie, the
login cookie and the login's key and nonce in the body. A refusal that a person
can correct is the form again with one fixed paragraph over it (`page.ClaimNotice`:
not a claim, unknown or withdrawn, expired, already used, a name the catalogue
refuses, the daemon busy), under the form's policy and with no cookie; a name that
is refused binds nothing and leaves the claim open. A lost reply cannot be
replayed, since the login drawn for it is gone: the owner rotates, which voids the
login with the rest.

## The context breakdown (protocol-change/075)

The top bar's `ctx ~41%` is the summary of a native `<details>`
(`heading.view`), and its body is `view/context_breakdown`: the headline
`Context window ~U / W (N%)`, the basis in words, a stacked bar, rows for the
pinned prompt, the tools, the messages, what the provider counted beyond them,
the compaction reserve and free space, the tokens left until the session
compacts itself, and a closed list of the tools by name and the messages by
kind, bounded at eight rows each. It is drawn from the board the shared record
already holds (`context_view.State`), the one the figure reads, so it adds no
read and no wire field. The browser opens and closes it, so the server renders
nothing for that, and the stylesheet places the panel under the bar at the
right edge (`.ctx-panel`, fixed, hairline border, no shadow). A tool name or a
message kind is a text node; each bar segment's `style` holds an integer
percentage the module computed.

The panel has two buttons in its first child, so their paths do not depend on
whether a board has arrived. Refresh (`component.ContextRefreshRequested`,
`component.context_refresh_path`) marks the board stale and ticks the shared
step, which sends the read, as the terminal's `r` does. The observer's socket
admits a click at that exact path and nowhere new in the bar, since the button
asks only for a read of a board the page draws. Compact now
(`component.CompactStrand`, the next sibling) runs `/compact` through the
shared step's control arm, the path a typed `/compact` takes, and only the
operator's page draws it (`context_breakdown.Actions.compact`).

The figure itself follows the board, which `surfaces.sync_context` keeps
fresh. While the active strand runs, a usage row landing in the cache ledger
(`cache_watch.Ledger.seen`) starts a read when the last automatic read is 30
seconds old, so a long turn's figure follows it at about two reads a minute at
most. A tool result admits no row and starts none.

## Expanding a row

The terminal's `Ctrl+g` expands every row at once; the page lets the reader
expand one. A code-mode call whose program succeeded shows only its summary
and a result line, and a reasoning block shows its opening line, so the
program and the reasoning could not be read from the page.

The full text is already in the model. When `component.relaned` projects a
capture it asks `turns.pieces` for the terminal's own expanded rows, cut by
the page's budget, and stores them on the pieces: `Step.full` for a call,
`thoughts` for a reasoning row. They are built once per projection, not per
render, and no piece holds the uncapped text. A step reads as one line
(`session_view/step_words`: `Edit calc.py +3 −1`, `Memory · 4 lines`,
`Reasoning · 4s`), and `view/fold_row` draws a row that has a body as
`<loom-expand>` holding the line in a child marked `slot="head"` and the body
in one marked `slot="body"`. The element draws the row's one chevron, so a
turn of ten steps has ten chevrons and no "Expand" buttons, and a row with
nothing behind it has none. The body is the full form when the page holds one.
A `history_search` step is the one such row that reads its result's `details`
(`session_view/recall_view`): its line says `Searched history for "deploy" · 3
hits`, and its body is one literal row with a hit to a line (session, entry,
kind, UTC date, snippet), so a snippet, which is old session text, is never
parsed as Markdown. The page adds no component for it; a record that is not the
tool's shape leaves the line with its query and the body with the tool's prose.
A button in the element's shadow root shows or hides the body. That choice is
the browser's alone, as a fold's is: no read, no page event and no new entry
in the socket's accepted list, so it works on an observer's page, and the
server never renders which rows are open, so a later patch leaves the reader's
choice alone. The alternative, sending the expanded row on request, would need
a new event and a round trip for text the page already holds.

The cost is that every body is in every viewer's document whether or not
anyone opens it, so each expanded row is cut to 300 lines or 8,000
characters (`view/expansion`), with one line after a cut row saying so. The
terminal shows all of it. The element emits the fold's toggle event, so
`<loom-follow>` treats an expansion as the reader's doing: the reader at the
bottom who expands the newest row keeps the button in view instead of being
scrolled past it.

The heading's status reads "connected" (it read "following"). It is the
connection's state, and the word was mistaken for the scroll state, which
only `<loom-follow>` knows.

### A page with no session says why

A page can be without its session because a newer link replaced it, its
eight hours ran out, its access was revoked, the session stopped, the
daemon has not opened the session yet, or the daemon was not ready. Each is
one variant of `web_view/ending.Ending`, and everything the page says about
it is a fixed string chosen by the variant; a reason that names none is
drawn as a failed connection, so no text from a peer reaches the browser.
Three places draw it:

- **A live page that ended** draws a notice inside its heading
  (`view/ended`): the headline and what to do, usually to run
  `loom ui --session <id>` for a fresh link. The last transcript stays under
  it, and no region after the heading changes its path.
- **A reload of an ended page**, and a ticket that was used or expired, get a
  small document for the ending (`page.refusal`) under the status they always
  had, in place of the bare status text: the brand, the headline, the advice's
  lead (`ending.Advice`) and the command that mints a fresh link in a
  `<loom-copy subject="link">` box, so the document loads the client bundle.
- **A page that never connects** shows a fixed paragraph the shell puts inside
  the `<lustre-server-component>` element. It is the element's light-DOM
  content, which Lustre's runtime hides when it attaches the shadow root on
  the first tree, so it is on screen exactly while the page has no session.
  A refused WebSocket handshake shows the browser nothing but a failure, so
  the shell is where a refusal can be explained.

What it does not do: a tab that had mounted and then lost its socket (the
daemon restarted, the network broke) keeps its last transcript with no
notice while the client runtime retries, because nothing in the browser
tells the two apart. Protocol-change/051's addendum on an ended page lists
what was considered and why a client element was not added.

## Remote origins

[Protocol-change/052](../../protocol-change/052-web-view-remote-origin.md),
as built in its addendum, lets a browser on another machine open the view
through a TLS-terminating proxy on the daemon's own host. The daemon still
binds loopback only and terminates no TLS; the proxy holds the certificate
and forwards to the loopback listener. The owner lists the proxy's origin in
the daemon's configuration, and the daemon admits a request whose `Host`
names it.

### Setting it up with Tailscale Serve

On the machine that runs the daemon, pick a fixed loopback port for the
listener and list the origin Serve will present:

```toml
# loom.toml, read by loomd at startup
[daemon]
bind = "127.0.0.1:4100"
ui = true
ui_origins = ["https://obelisk.tail0a99b.ts.net:8443"]
```

```sh
loomd --config loom.toml &
tailscale serve --bg --https=8443 http://127.0.0.1:4100
```

`bind` keeps the port in the file, so a daemon that `loom` starts uses it
too. An explicit `loomd --bind` would outrank it, and a changed value takes
effect only when the daemon restarts.

The origin is the node's MagicDNS name on the tailnet with the port Serve
listens on; `tailscale serve status` prints it. Port 443 is the default and
is written without a port (`https://obelisk.tail0a99b.ts.net`). `loom ui`
finds a running daemon through its state directory, so give it the same
`--state-dir` when the daemon was started with one.

Then, on the same machine:

```sh
loom ui --device
```

prints a link on the listed origin and, on standard error, a QR code of it.
Scan the code with the phone's camera, or open the link on the other device,
within ten minutes. A link the camera or another app opens arrives without
`Sec-Fetch-Site: none`, so the phone first shows a page asking "Sign this
browser in to Loom on https://…?" with one Sign in button; pressing it is the
exchange (see "Exchanging the ticket" above). A link pasted into the address
bar skips that page. The exchange opens the home page and signs that browser
in for thirty days, so its bookmark works without `loom` afterwards. With
several listed origins, `--origin https://…` picks one; with none listed the
command refuses and names `ui_origins`. `loom ui --origin https://…` without
`--device` prints an ordinary sixty-second link on a listed origin.

The proxy must forward the browser's `Host`, `Origin`, `Cookie` and
`Sec-Fetch-*` headers unchanged and forward WebSocket upgrades on every path.
Tailscale Serve forwards `Host` as the browser sent it. A proxy that rewrites
`Host` to the loopback address (nginx's `proxy_pass` default; set
`proxy_set_header Host $host` there) gets a page whose socket the daemon
refuses, because the upgrade's `Origin` is the `https` origin and not
`http://127.0.0.1:<port>`.

### How a request is admitted

`ui_http.page_origin` is the first check on every `/ui` request, as the
loopback check was. It answers `Loopback(host)` for a `Host` that is
`127.0.0.1`, `[::1]`, `localhost` or one or more DNS labels and then
`.localhost` (`loom.localhost:7440`), with any port; `Remote(origin)` for a `Host` that names a listed origin, compared lowercased
and with the port required to match; and `403` for anything else. The
daemon never reads `X-Forwarded-Host`, `Forwarded` or any other forwarded
header: they arrive on the same loopback listener as a header any local
process could write. A DNS rebinding page still presents its own name, which
is neither loopback nor listed, so the list keeps that defence whole.

A `.localhost` name is admitted because a browser resolves every such name to
loopback itself (RFC 6761 section 6.3) and never asks DNS, so a page cannot
rebind one to a remote address. A label is one to 63 characters of `a-z`,
`0-9` and `-`, without a hyphen at either end, and the name is at most 253
characters. `localhost.evil.com`, `evil.com.localhost.` with a trailing dot,
an empty label and a label with any other character are refused. The request
is `Loopback(host)` with the `Host` as sent, so the socket accepts the
`Origin` `http://<that host>` and no other. The 052 addendum on `.localhost`
names has the argument.

### The page at `/`

`GET /` serves `page.root_page`, a fixed document with no credential and no
side effect, so that the daemon's bare address, whether the fixed `[daemon]
bind` port or a listed origin, leads somewhere. It goes through the same
`page_origin` check as every `/ui` request (`403 forbidden host` otherwise),
is secured by `ui_http.secured` with the same policy and no inline script, sets
no cookie, and is `404` when the view is off. Its script,
`/ui/assets/web_view_root.js`, reads the `loom.login.<key>` entries
`web_view_enter.js` keeps in `localStorage` and accepts only a 32-digit key
with a 64-digit nonce. One entry replaces the location with that login's
resume page, `/ui/l/<key>/home`. Several are listed as links in key order and
none is followed, because the page cannot tell which the daemon still
honours. None, or unreadable storage, shows `loom ui` (`loom ui --device` on a
listed origin, `ui_http.sign_in_command`). The page names no key, reads the
nonce nowhere but in the browser, and moves the tab only to the resume page,
which the daemon verifies as it does for a bookmark, so it adds no authority.

`loom ui` always prints a `127.0.0.1` link, so its login belongs to that
origin and `http://loom.localhost:<port>/` finds none. To use a `.localhost`
name, open one `loom ui` link with its host changed to that name; the root page
then forwards from that origin from then on. Or keep using `127.0.0.1`.

Every rule after the host check is a function of that one answer, handed to
each handler by `server.web_view`:

| Rule | `Loopback(host)` | `Remote(origin)` |
|---|---|---|
| Socket `Origin` | `http://` and the `Host` | the listed origin, byte for byte |
| Page cookie | `loom_ui`, `HttpOnly; SameSite=Strict; Path=/ui/p/<key>` | `__Secure-loom_ui`, the same and `Secure` |
| Login cookie | `loom_login`, `Path=/ui/l/<key>`, `Max-Age` | `__Secure-loom_login`, the same and `Secure` |
| Policy `connect-src` | `'self' ws://<Host>` | `'self' wss://<listed host>` |
| Links a page mints | `http://<Host>` | the listed origin |

A request is read only by the cookie name its origin implies, so a cookie
set on one kind of origin is never accepted on the other. The cookies keep
their keyed paths rather than taking the `__Host-` prefix, which requires
`Path=/`: browsers do not scope a cookie by port, so a cookie at `/` would
reach every other service Serve offers on the same name, and one cookie at
`/` would let a second page overwrite the first. The 052 addendum gives the
whole argument, including what a sibling subdomain can and cannot do with a
planted `__Secure-` cookie.

The listed origins appear in the control `hello` as `ui.origins`, which is
how `loom ui` checks an `--origin` before minting anything. A device link is
`ui.link` with `"device": true`: the home's ticket, `Remembered` and `Fresh`,
redeemable for ten minutes (`ui_sessions.mint_carried`). It is minted for
the credential that asked, like any `ui.link`, and the QR code is drawn by
`tui/device_code` from `qrkit`'s encoding.

## Security layers

The page is served from loopback, and loopback does not protect a page:
every other page the browser loads can reach it, including through DNS
rebinding, and any program on another loopback port receives cookies for
the host. Protocol-change/051 sets the threat model. The case that matters
most is the session's own agent, whose tools can reach the loopback
listener unless the session runs with `--network off`, trying to drive an
operator's page and answer its own escalations. Each layer below stops a
named attack, and several are independent, so that any one of them alone
keeps a page from acting.

| Layer | What it stops | Where |
|---|---|---|
| `--ui` flag | Any `/ui` surface on a daemon that did not ask for one. | `client/daemon/main`, `server.handle` |
| Loopback or listed `Host` | DNS rebinding: an attacker's page reaches the listener under its own host name and gets `403`. Loopback names include `*.localhost`, which browsers pin to loopback. A `Host` that names an origin in `[daemon] ui_origins` is admitted as that origin, and forwarded headers are never read (protocol-change/052). | `ui_http.page_origin`, `ui_http.loopback_host` |
| Single-use ticket | A replayed or forwarded link. 60 s, redeemed once inside one actor, digest stored, minted only for a member. | `ui_sessions.mint`, `ui_sessions.redeem` |
| `Sec-Fetch-Site` | Another site, or another loopback port, driving the exchange or navigating to the keyed page. Only `none` and `same-origin` pass. An exchange link that fails it gets a confirmation that spends nothing, and only that confirmation's `same-origin` form post redeems. | `ui_http.navigation_allowed`, `ui_http.same_origin_post`, `server.offered_exchange` |
| Cookie attributes | Script reading the cookie (`HttpOnly`) and cross-site requests sending it (`SameSite=Strict`). No `Max-Age`; the UI session lives 8 hours. The login cookie has the same attributes and a `Max-Age` to its token's expiry. On a listed origin both are `__Secure-` and `Secure`, so neither travels over `http`. | `ui_http.set_cookie`, `ui_http.set_login_cookie` |
| Login chain | A forged, altered or narrowed-past token. Verified from the root key before the catalogue is asked; every comparison is constant time. | `host/login`, `ui_login.resume` |
| Login nonce, key and sender | A cookie planted by another port or copied alone. The nonce stays in `localStorage` and is posted by the daemon's own page; the key is in the path; `Sec-Fetch-Site: same-origin` is required. | `web_view_resume.js`, `ui_http.same_origin_post`, `ui_login.resume` |
| Credential kind | A login's public identifier presented as a bearer. Every lookup names the kind its digest was made as, and a presented bearer is exactly 64 lowercase hex. | `storage/access`, `server.credential` |
| Fresh and resumed | A stolen bookmark making a second credential. Only a `Fresh` home mints a device link, and a chain carries its origin. | `ui_socket.device_link_for`, `ui_sessions.Origin` |
| Page key | The cookie reaching other ports. Its `Path=/ui/p/<key>` means a browser sends it only to a path holding the key. The unkeyed page route is `404`. | `ui_http.route`, `page_grant` |
| Page nonce | A server on another port that learned the key. The nonce is delivered once, in the exchange body, and kept in `sessionStorage`, which is scoped by port. The socket compares its digest in constant time. | `page.enter`, `ui_sessions.admits` |
| `Origin` on upgrade | A page on another origin, including another loopback port, opening the socket. It must equal `http://` and the request's `Host`, or, on a listed origin, that `https` origin exactly. | `ui_http.origin_matches` |
| Credential and membership | A page outliving its authority. Every page request re-authenticates the minting credential and its membership, and the gateway re-checks at every frame. | `page_grant`, `ui_relay.while_open` |
| Role ceiling | An operator's power by default. A page is an observer's unless minted with `--operate`, and never above Operator. | `ui_relay.capped` |
| Component type | An observer's page sending a command. Its `Msg` has no command and its view three kinds of handler, the "Load older" read, a chip's focus and a settled turn's divider (read or drop that turn's steps); the socket admits only those clicks at their fixed paths and drops every other frame. | `web_view/component`, `ui_socket.observer_accepts` |
| Approval card rules | Tricking the person into approving (below). | `web_view/operator_page` |
| Text only | Script injected through session content. Session text is drawn only as text nodes; no attribute, handler, key or URL is built from it. An answer's Markdown becomes fixed elements from a closed tree, and a link's destination is hidden text that `<loom-link>` validates in the browser before it draws an anchor. | `web_view/view/lane`, `web_view/view/strip`, `web_view/view/todo_panel`, `web_view/markdown_view`, `web_view/operator_page` |
| Response headers | Inline script and style, framing, `Referer` leaks of the ticket and key, caching. | `ui_http.secured`, `page.content_security_policy` |

The approval card follows its own rules, because it is where an agent
would try to trick the person into approving:

- It is drawn from the escalation record alone
  (`approval.presentation`), never from transcript text, in a region
  that transcript content cannot occupy, and in a style no transcript
  line uses. The region sits directly above the composer in the dock, the
  footer at the bottom of the page's pinned frame, so a pending card is on
  screen wherever the operator has scrolled the transcript. A card
  appearing grows the dock upward, shrinks the transcript by as much, and
  leaves the composer's controls where they were. For 600 ms after a card is
  inserted its buttons refuse clicks and are drawn dimmed (a CSS
  animation on the action row's `arming` class), so a click already
  heading for the bottom of the transcript cannot land on Allow (051, the
  addendum on the pinned composer).
- Deny comes first, each button names the tool ("Deny bash", "Allow bash
  once"), nothing has `autofocus`, and a new card never takes focus.
- Enter in the composer is a newline. A draft is sent by the form's own
  Send, Queue or Steer button, or by Command or Control with Enter in the
  editor, which submits that same form; the form's submit never carries a
  decision.
- The owner's page offers allow once, allow for the session and deny; a member's
  offers allow once and deny only, and draws no list, because remembering,
  listing and forgetting are the owner's alone (the gateway refuses them to a
  member; `component.may_remember` is the page's offer)
  ([protocol-change/073](../../protocol-change/073-web-session-grants.md)).
  Allow for the session follows allow once, names the tool ("Allow bash for
  this session"), and appears only where `approval.rememberable` holds, the
  terminal's rule; `component.decide` asks it again at the click and echoes
  the drawn sequence, action digest and grants with `scope: "session"`.
  A remembered grant outlives the page that gave it, so the Session pane
  lists what the session remembers (`view/remembered`): each filesystem or
  network permission and each remembered command, who allowed it, from which
  browser sign-in or terminal, and when. Each row has a two-step Forget and
  "Forget all" sits under the list. A permission from a browser sign-in that
  has since ended says so (`Transport.logins`, judged by the daemon from the
  registry). The list is the Session pane's sixth child
  (`component.remembered_path`); an observer's page draws none and its socket
  admits none, and the gateway refuses `permissions` and
  `permission_forget` to an observer on its own.
- **Peer links** (protocol-change/077). The Session pane's seventh child
  (`component.peers_path`, `view/peer_links`) is the owner's list of the focused
  strand's peer links as `this › target` and `source › this` rows, with a mark
  on a link that may wake its target and on one the daemon's `[peers]` default
  supplies. The owner may Link a running session (chosen from the sidebar's own
  list, with a wake choice, a **Both directions** toggle and a target strand that
  starts as `main`) and Unlink a row; a two-way pair asks which direction or
  both. The page asks by value through `Transport.peers`, which is `Some` only on
  an owner's operating page, and `ui_socket.peer_links_for` re-derives the owner
  at each request before `client/daemon/ui_peers` runs the same `peers.inspect`,
  `peers.link` and `peers.unlink` code the terminal uses. The socket admits events
  beneath the path only for an owner, a member's or observer's page draws nothing
  and reads nothing, every name and strand is a text node, and a refusal is one of
  seven fixed sentences. The page reads on open, on a focus change, after its own
  change and every 15 seconds.
- **Proposals** (protocol-change/086). The Session pane's eighth and last child
  (`component.proposals_path`, `view/proposals`) is the daemon owner's review of
  the standing rules a model has proposed with its `propose` tool. Each row
  shows the proposal's identity, its time in UTC, its state and the first line
  of why; a native drawer opens onto the whole rationale, the proposing session
  and the edit as the page's one diff drawer, removed text in red and added
  text in green. A pending row has **Approve**, which asks its question in
  place (what it writes, that only sessions opened afterwards read it, that
  `AGENTS.md` is never edited) before it sends, and **Reject**, which sends at
  once. A `stale` row says that `loom-rules.md` moved and nothing was written; an
  approved or rejected row, and a row of a kind or state the page does not
  know, has no button. The board is `Shared.proposals`, read with
  `proposals_get` when the page opens and again on the daemon's
  `proposals_changed` push, with a 60 second backstop. The Session tab's badge
  is the pending count (`loom-shell`'s `proposals` attribute, written on the
  owner's page alone, which the tab press follows to the pane). The page
  draws the pane, reads and sends only where `component.may_review_proposals`
  holds, which is the daemon owner's page; the daemon refuses `proposals_get`
  and `proposal_decide` to a member and to an observer on its own. The
  operator socket admits clicks beneath the path like any click that is not an
  owner's control, so the daemon's refusal is the gate there, as it is for the
  remembered permissions. Every id, rationale, rule and session identity is a text
  node, and a refusal is worded from the code, not echoed.
- **Memory** (protocol-change/087). The Session pane's ninth and last child
  (`view/memory`) is the daemon owner's read-only overview of what the daemon
  remembers: four counts (notes, approved rules, pending proposals, bytes a run
  is handed), the `[memory] inject` mode with the size of each file a run may
  read, the newest typed notes with their kind and date and a `legacy` mark for
  an untyped one, and the approved rules with their date, source session and
  first line. A note's body is not in the board; the section says the agent
  reads one with `history_search kind=note`. The board is `Shared.memory`, read
  with `memory_get` when the owner's page opens and again whenever it is a
  minute old (`surfaces.service_memory_read`), because a change to memory pushes
  nothing. The section has no handler, so the socket admits no path beneath it;
  it is drawn and read only where `component.may_review_proposals` holds, and
  the daemon refuses `memory_get` to a member and an observer on its own.
- **Evolution** (protocol-change/099). The strand panel's seventh child,
  appended after Notes (`component.evolution_path`, `0\t3\t6`;
  `view/evolution`), is an operator's tab for the session's governed
  evolution: the candidates a session proposed, grouped as extensions,
  programs and prompts, each a tinted box with a hairline border showing its
  name, short identity, where it stands, its evidence and who approved it; what
  is live; the decisions made, newest first; and a core card that is read-only
  status. A row offers an approval, a selection, a revocation or a rollback, and
  each is two presses: the button opens a question in the row that names the
  candidate, the evidence and the generation as the page drew them and sends
  nothing, and the question's confirm sends exactly those and no other
  (`component.confirm_evolve`). The confirm looks the change up in the board the
  page holds now, so a board that moved while the question was open, such as a
  newer generation, sends nothing and says so. A selection the daemon queues
  draws `staging…` on its row from the lane's own tracker, which polls `status`
  with an identity the lane minted and the page never draws, and the lane's wake-up
  (`surfaces.evolution_due`, armed beside `session_channel.next_due`) redraws
  the row as the daemon reports. The daemon holds one active job and refuses a
  second with `Busy:`, so a selection or a rollback is not offered while another
  is staging. Core upgrade and downgrade are never drawn: the daemon admits them
  to the native owner alone, and the card says to use `loom evolution`. The
  board is `Shared.evolution`, read with the `board` action when the page opens
  and on the daemon's `evolution_changed` push, with a 60 second backstop, and
  drawn only when its session is the attached one. The tab is the owner's and a
  member operator's. The page splits what it offers in two. Deciding (approve and
  revoke) is a catalogue write, which the daemon lets the owner make on any row,
  so the owner's page is offered it on every row the board lists, another
  session's included, with owner authority derived by the gateway from the
  principal's kind. Selecting and rolling back are offered on this session's own
  rows, and on the owner's workspace and model rows on the owner's page alone,
  because a session-scoped selection runs through this session's queue and live
  owner and a row of another session belongs to that session's own. A member
  operator's page is offered this session's own rows only, for both, which is
  the store's rule. An approval, revocation or selection from the page records
  `web` in its audit entry; the daemon reads that from the page's door and
  sign-in, never from the click. The daemon
  refuses what a page should not have offered, so the offer is a convenience
  and never the gate. An observer's page draws no tab, no pane and no `evolution`
  attribute on `<loom-shell>`, and its socket drops every event beneath the
  path. Every name, description, reason and identity is a text node. The shell
  draws the tab button only on a page that carries the `evolution` attribute
  (the count of candidates and selections waiting for a person, even as `0`).
- Cards are keyed by the record's sequence, so a click in flight while the
  list shifts reaches the same card or none.

What the layers do not defend: a process that can read the browser's
profile gets the cookie, and with the key and a live tab's nonce, an
operator's page for one session for up to 8 hours or until revocation.
`loom ui --open` passes the ticket in the opener's argument vector,
which other local users can read with `ps` while the opener runs; printing
the link without `--open` avoids that. A daemon restart ends every UI
session, since the tables live in memory.

## Lustre specifics that shape the code

Four properties of Lustre 5.7.1 decide the shape of `web_view`. Each is
covered in full in [lustre.md](../lustre.md).

- **`effect.batch` does not order its effects, and the server runtime
  performs them in reverse.** The lane's outputs must leave in the order
  the lane decided them, so `component.perform` runs the whole list inside
  one `effect.from`. The component uses `effect.batch` only for effects
  that do not depend on each other: in `init`, opening the transport and
  selecting the timer; and in `Opened`, the subscribe the lane wrote and
  whatever the first reduction wrote after it
  ([lustre.md](../lustre.md#what-differs)).
- **`init` and its effects must finish within a 1000 ms start timeout.**
  The gateway's attach can take longer, so the transport's `connect`
  starts the relay and returns at once, and the relay attaches as its own
  first message and answers on a subject the component selected in `init`
  ([lustre.md](../lustre.md#process-model)).
- **A browser event names its target by path, and a path segment is the
  child's key.** Lists whose items change are keyed by identities the
  engine owns: the transcript by `transcript.Row.key`, which names the
  durable sequence, block and line a row came from; approval cards by the
  record's sequence; and the composer's editor by the count of drafts that
  left it (`component.drafts`: the ones the lane sent and the ones a
  command consumed), which is how the uncontrolled editor is emptied after
  a send
  ([lustre.md](../lustre.md#only-events-you-attach-can-arrive)).
- **Every message runs `view` on the whole model and diffs the whole
  tree.** Nothing skips the render when the model did not change, and an
  idle page receives a patch per message, which is why arrivals are
  batched before `update`. So the rows are projected only when an input
  of the projection moved (`refreshed`), and the lane draws every transcript
  line and card body inside its own `element.memo`, so a capture draws,
  parses and diffs only the lines that are new. The memos are the lane's
  leaves with no memo around them, and a turn's work is keyed by its
  input, because Lustre forgets memos nested in a memo that hit and
  redraws a keyed subtree whose key changed
  ([lustre.md](../lustre.md#cost-of-a-message-and-sizing)).

Two further rules come from the runtime's process model: every
`server_component.select` runs once, from `init`, because a selector added
later is never removed; and the socket sends `lustre.shutdown()` when the
browser goes away, because a runtime outlives its last client.

## What is not built yet

- **A teammate's remote launch.** [Remote origins](#remote-origins) serve
  the page through a proxy on the daemon's host, and `loom ui --device`
  signs in another device of the person who runs it. A teammate on another
  machine minting their own ticket with `loom --ui --addr wss://…`
  (protocol-change/052) is not built.
- **Accepting or dismissing an advisor nudge.** The card shows the queue and
  offers no action. The wire has one operation on it, the read-only
  `advisor_pending`, and the primary's next run start is the drain, so an
  accept or a dismiss needs a new gateway command and a protocol change.
- **The rest of the page's features.** The page runs the shared step, and
  what it draws is a small part of what the step knows. Part 2 of
  [issue #569](https://github.com/Roasbeef/loom/issues/569) builds the
  page out: strand focus and the session sidebar, among others. History paging is built on the shared record's `scrollback`
  (`history_view.State`); the row limit and `Paging` stay the page's view
  state.
- **One strand, one session.** The page shows and addresses `main`. The
  routes already carry the session ID, so a later page can mount one
  component per session or agent.

## Where the code lives

| Path | What it owns |
|---|---|
| `packages/web_view/src/web_view/component.gleam` | The observer's application: the shared step's host, event-driven delivery (a batch per burst, one timer for the lane's next due reading), the clock read once per message, `submit` and `decide` wrapping the operator's inputs as the step's commands, the history read `older`, `refreshed` deriving the row window (`live_rows`, `held_rows`, `Paging`) and the strip from the record, and `view`, which lays out the regions below. |
| `packages/web_view/src/web_view/ending.gleam` | `Ending`, the closed reason a page has no session, with its fixed headline and advice, its reason string (the relay's hop to the component) and its close code (`Final` or `Retry`). |
| `packages/web_view/src/web_view/view/ended.gleam` | The notice a page draws from an `Ending`, inside the heading. |
| `packages/web_view/src/web_view/view/heading.gleam` | The top bar: the brand, the session's workspace and name, the connection's status and the context and cost estimates, drawn from plain values the component hands it. The context figure opens `context_breakdown`. |
| `packages/web_view/src/web_view/view/context_breakdown.gleam` | The panel the context figure opens: headline, stacked bar, rows, tokens until compaction and a bounded item list, drawn from `context_view.State`, with Refresh and, on the operator's page, Compact now. |
| `packages/web_view/src/web_view/view/switch.gleam` | The hidden `<loom-switch>` both pages draw as their centre's last child, carrying a ticket's address only once the daemon has minted one. |
| `packages/web_view/src/web_view/view/shell.gleam` | The page's frame, `<loom-shell>`, and the order of its four children: the top bar, the sidebar, the centre column and the strand panel. The `sidebar` attribute is written from the `Sidebar` type, and `workspace` carries the digest the daemon computed, for the browser's saved layout. |
| `packages/web_view/src/web_view/view/panel.gleam` | The strand panel, the right column and the frame's last child: four panes, always all drawn, the Strands pane (a title and the strip's cards), the Changes pane, the Session pane and the Trace pane. `<loom-shell>` draws the tabs and shows one pane; the panel carries no decision control. |
| `packages/web_view/src/web_view/view/strip.gleam` | The strand cards (the agent strip's old name) and their `Strip` and `Chip` types: each card a ring, a name and one status line, with `data-loom-card` for its position (`positions` numbers the cards for the cards and the lane), and the hue, ring and status classes. |
| `packages/web_view/src/web_view/view/strand_detail.gleam` | A strand's own view in the Strands tab, while a strand other than `main` is in focus: the back link (a marker, no handler), the ring, name and status line, the figures a card leaves out (model, context, cache, running) and the tools it ran lately. |
| `packages/web_view/src/web_view/view/crumb.gleam` | The breadcrumb above the transcript while a strand other than `main` is in focus: the session and strand names and an `All strands` link that is a marker, with no handler, and an `Esc` hint for the shell's key. |
| `packages/web_view/src/web_view/view/sidebar.gleam` | The session sidebar: the principal's sessions by workspace, memoized, the frame's second child. A row for a running session other than the one on screen is a button that asks to open it. |
| `packages/web_view/src/web_view/sessions.gleam` | The sidebar's `Entry` (with its `project`), `Residency` and `Group`, `grouped` (by project), `titles`, `worktree`, the ordering (current project first, newest first), `label`, and `Answer` and `Reason` with their fixed words, which a switch request and its refusal are made of. |
| `packages/web_view/src/web_view/view/todo_panel.gleam` | The todo panel: the followed strand's board as one line (`Todo · n of m done · <active task>`, a `<loom-fold>` summary; a board with every task closed is not drawn) which opens to the phase that holds the active task expanded and the others folded into one row, the terminal's status glyphs, `n/m done`, and the reviewer band beneath it, drawn from plain values (`component.plan` reads the shared record's `todo_boards` and `reviewer_status.lines`). It is the operator's dock's first child and sits above the observer's bar; its height is capped and it scrolls on its own. |
| `packages/web_view/src/web_view/view/trace.gleam` | The Trace pane: the session's `code_mode` programs (`session_view/trace_view`), the newest with its state, result excerpt and a collapsed budget line, the earlier ones as rows, the panel's fourth pane after Session. It lists programs, the newest with the rows of its call record, and says a program with no record lists none; every string is a text node and it holds no handler. |
| `packages/web_view/src/web_view/view/program_card.gleam` | A foreground `code_mode` call as one card in the lane (`session_view/program_card`, carried by `turns.Step.program`): a closed line with the outcome sentence, side-effect and failure chips, call count and time; sections for the program, the calls on the program's own time axis (a bar is two bounded percentages) and the result or the compiler's diagnostic. A failed program draws open. Every string is a text node, classes come from closed types, and it holds no handler. |
| `packages/web_view/src/web_view/view/changes.gleam` | The Changes pane: the files the session's own `fs_edit` results and `fs_write` calls named (a write is one hunk of added lines, `written · N lines`) and their diffs (`session_view/changes_view`), the panel's second pane on both pages, bounded and drawn as text nodes with a class from a closed row kind. It is also the dispatcher: given a board of a Git checkout (`web_view/worktrees.Seen`) it draws `view/worktree`, and otherwise the edit board, with one sentence when the workspace was looked for and not shown. |
| `packages/web_view/src/web_view/view/worktree.gleam` | The Changes pane drawn from the daemon's bounded observation of the session's workspace: the files that differ from HEAD (status words from a closed set, a `details` each with the shared red and green diff drawer), files left out counted, a cut patch marked, and the commits since the session started as a second section. Paths and diff lines are text nodes. |
| `packages/web_view/src/web_view/worktrees.gleam` | The page's read of the workspace: `Read` (withheld, unread, the daemon's board, declined, unreadable), `Asking`, `latest_result` (the tool-result sequence that says the tree may have changed), and the two timings (`refresh_ms`, `lost_ms`). The component asks once on open and after a new tool result, at most once in four seconds, through `Transport.worktree`, a capability that is `None` on an observer's page. |
| `packages/web_view/src/web_view/view/session_tab.gleam` | The Session pane, as groups under eyebrow headings (Session, People, Goal, Fork, Jobs, Cost; the stylesheet orders them, the children keep their pinned paths): the workspace, the goal, the followed strand's live jobs (the read-only `live_jobs` read the component makes on a tick, first ten seconds after opening and then at most every 10 s), on an operator's page only the attached viewers, and the estimated cost, as text nodes in the panel's third pane. |
| `packages/web_view/src/web_view/invites.gleam` | The invitation an owner's page may mint: `Role` (observer or operator, never an owner), `Invitation`, `Reason` with its fixed words, `Answer`, the control's `Share` state and `claim_ttl_ms` (one hour). |
| `packages/web_view/src/web_view/view/share.gleam` | The invitation control in the Session pane: two buttons, or the invitation with a `<loom-copy>` box for the command and for the token. Drawn on an owner's page only; the messages its buttons send are values handed in. |
| `packages/web_view/src/web_view/remembered.gleam` | The page's own part of the remembered-permissions list: `State` (when it was last wanted, the open question, the sign-ins the daemon said have ended), `Armed` (one forget as the list looked when its button was drawn), `Login`, the row identities, and `refresh_ms` (30 s). |
| `packages/web_view/src/web_view/view/remembered.gleam` | The Session pane's list of what "Allow for this session" kept: each permission and remembered command, who allowed it, from which sign-in or terminal and when, a two-step Forget for each row and for all of them, and a note under a permission whose browser sign-in has ended. The pane's sixth child. Every path, command and name is a text node. |
| `packages/web_view/src/web_view/proposals.gleam` | The page's own part of the proposals review: `State` (when the board was last wanted, the approval being asked about), `refresh_ms` (60 s), and the labels and the question an approval asks. |
| `packages/web_view/src/web_view/view/proposals.gleam` | The Session pane's proposals section on the owner's page: a row for each proposal, its drawer with the rationale, source and the red and green diff, Approve behind an in-place question, Reject, and the settled words for a row that cannot change. The pane's eighth child. Every string a model wrote is a text node. |
| `packages/web_view/src/web_view/evolution.gleam` | The page's own part of the Evolution tab: `Armed` (one change as the page drew it: the candidate, the evidence and the generation), `State` (the open question), `offers` (what a candidate may offer a page, by `Reach` and whether a selection is `Staging`), `find_offer` (the check both the first press and the confirm make against the board held now), `request` and `reason_for` (what the confirm sends), and `waiting` (the tab's badge). |
| `packages/web_view/src/web_view/view/evolution.gleam` | The strand panel's Evolution pane on an operator's page: the live summary, a box for each candidate with its evidence, approval, staging line and buttons, the question that replaces the buttons in place, the history, and the read-only core card. The panel's seventh child. Every string a model or a catalogue wrote is a text node. |
| `packages/web_view/src/web_view/view/nudges.gleam` | The advisor's pending nudges, read-only, every body received as a text node and the count the server left out. It is drawn under the strand panel's panes on both pages and has no handler. |
| `packages/web_view/src/web_view/view/commentary.gleam` | The advisor's settled commentary, read-only: the request labels and full bodies of the reviews, drawn in the Strands pane under the strand cards as one closed `details` whose summary is `Advisor · N reviews · last: …`, the bodies as Markdown, newest three then a count, with the board's not-loaded line. No handler, and nothing while the advisor itself is on screen. |
| `packages/web_view/src/web_view/view/controls.gleam` | The operator's session controls: the goal row with its buttons and the Fork form (`session`, in the Session pane), and the dock's one goal line while a goal runs or is held (`dock`). It takes the messages its buttons send and the form's submit handler as values. |
| `packages/web_view/src/web_view/view/expansion.gleam` | The budget an expanded row is cut to (300 lines, 8,000 characters) and the line that says a row was cut. |
| `packages/web_view/src/web_view/view/lane.gleam` | The transcript lane: the line above its oldest row (`Top`, the "Load older" button), the keyed pieces as timeline rows with a dot in the strand's hue, the tags and dots that carry a marker for a listed strand (`Marks`), folded work, the cards, no row for the advisor's commentary (the panel's section is its record), and each transcript line and card body in its own leaf memo. |
| `packages/web_view/src/web_view/code_view.gleam` | A code fence's lines drawn with the token classes `session_view/code_tokens` shares with the terminal: a `span` per token, its `tok-` class a literal chosen from the closed kind type, its text a text node. A `code_mode` program (a fenced `gleam` block) and an answer's fenced code both pass through it. |
| `packages/web_view/src/web_view/markdown_view.gleam` | The elements for an answer's Markdown, drawn from `session_view/markdown`'s tree: fixed tags, classes from closed types, every string a text node, a link as `<loom-link>` holding its label and its destination as two text children; `line` is the one-row preview (bold and code kept, cut on the parsed spans) a finished sub-agent row and a strand's latest answer use. |
| `packages/web_view/src/web_view/operator_page.gleam` | The operator's application: `Submitted`, `Decided`, `Controlled` and `Replying`, the uncontrolled composer and its total form decoder, the control forms' decoder, the approval cards. |
| `packages/web_view/src/web_view/page.gleam` | The shell, the exchange page, the two scripts, the stylesheet, the keyed paths and the content security policy. |
| `packages/client/src/client/daemon/server.gleam` | `/ui` routing and its check order, `ui.link`, and the `hello` `ui` field. |
| `packages/client/src/client/daemon/ui_http.gleam` | Pure request checks and response headers: route, host, `Sec-Fetch-Site`, origin, cookies. |
| `packages/web_view/src/web_view/home.gleam`, `view/home_bar.gleam`, `view/home_table.gleam` | The home page's component, top bar and per-workspace lists, whose running rows open a session and, on an operator-ceiling page, whose saved rows resume one (protocol-change/065). The bar draws the name as the account panel's button and a `read-only link` pill for an observer-ceiling page, and a member's rows say their role (`sessions.Entry.role`, filled from `manager.authorized_roles`). |
| `packages/web_view/src/web_view/actions.gleam` | The home's stop, archive and delete: `Action`, `Answer`, `Reason` with their fixed words, and the row's `Stage` (`Calm`, `Confirming`, `Working`). |
| `packages/web_client/src/web_client/switcher.gleam`, `switcher_rule.gleam` | `<loom-switcher>`, the keyboard and chip switcher, and the rule it decides by: the shortcut, the chip's marker, the filter and its order, the highlight. |
| `packages/web_client/src/web_client/link.gleam`, `link_rule.gleam` | `<loom-link>`, which reads a Markdown link's destination from its own hidden child text and, when the rule accepts it (plain absolute `http` or `https`, no credentials, 2048 characters at most), draws a real `target="_blank" rel="noopener noreferrer"` anchor with the destination as its `title`. Protocol-change/051, the addendum on clickable links. |
| `packages/web_client/src/web_client/title.gleam`, `title_rule.gleam` | `<loom-title>`, which sets the tab's title from the bar's name and the waiting count, and the rule that words it. |
| `packages/web_view/src/web_view/view/resume.gleam` | The one rule for a saved row on the sidebar and the home's table: text, a resume button, or "opening" while a resume is out. |
| `packages/client/src/client/daemon/ui_sessions.gleam` | The ticket and UI-session actor: mint, single-use redeem, lookup, key and nonce comparison, sweep, and the page-minted invitations' allowance (three an hour per credential). |
| `packages/client/src/client/daemon/ui_socket.gleam` | The page's WebSocket: permit custody, the component chosen by role (observer, member operator, owner), frame filtering by role, the session and home tickets (`Standing`, `ticket_for`, `home_ticket_for`) and the invitation the daemon makes for a page, the home's socket and its row clicks, shutdown. |
| `packages/client/src/client/daemon/ui_relay.gleam` | The relay into the gateway, the role cap, and the four ways a page ends. |
| `packages/tui/src/tui.gleam` (`run_view`), `packages/tui/src/tui/view_link.gleam` | `loom ui`: daemon resolution, `ui.link`, printing and opening the link. |
| `packages/session_view/src/session_view/step.gleam`, `commands.gleam`, `operator.gleam` | The whole-event entry `step.update` the component calls, the commands it runs, and what an operator's input becomes on the wire, shared with the terminal. |

Tests: `web_view/test/component_test` and `operator_page_test` drive the
components through `lustre/dev/simulate`; `paging_test` holds the row
window, the history read and its one-in-flight rule, the cap and the
refused read, through the page's real lane, and `lane_memo_test` counts
the lines a capture, a slide and a prepended page draw; `client/web_view_parity_test`
checks that the component draws the lines the terminal's projection draws
for the same capture; `client/ui_http_test`, `ui_route_test`,
`ui_sessions_test`, `ui_socket_test`, `ui_relay_test` and
`web_operator_page_test` cover the route's defences and the relay's ends;
`web_view/test/invite_test` and the invitation tests in `ui_route_test` cover
the owner's control.

### Recorded child cancellation causes

`session_view/child_stop` reads the reserved lifecycle fact captured for each
strand's latest terminal operation. The shared transcript and agent inspector
show parent completion or child budget expiry alongside the provider's
cancellation acknowledgement diagnostic. Attribution requires the exact aborted
operation, final assistant entry and recorded strand. Older history without
that captured metadata retains its generic diagnostic.

## Mermaid diagram boundary

[Protocol-change/091](../../protocol-change/091-isolated-mermaid-diagrams.md)
keeps the session page's text-only rule while allowing Mermaid fences to draw
diagrams. `web_view/markdown_view` supplies a fixed `<loom-mermaid>` tag and
plain source text. The Gleam client component reads that text, retains a
selectable source disclosure and sends a bounded revisioned request to one
fixed-address opaque frame. Streaming source changes are debounced, and stale
results cannot replace newer source or a timed-out render. The frame is created
only once the element comes within a viewport of the visible area, because each
frame holds its own copy of the 5.4 MB renderer and its heap; a transcript with
two dozen diagrams otherwise started two dozen renderers at once.

Mermaid's DOM generation runs only in the frame, which has a separate HTTP
sandbox and content policy. Its response admits its own classic bundled
script and inline diagram styles, but no network-backed resources or forms.
No SVG returns to the parent. `ui_http` and `ui_assets` extend the closed asset
table; `server` replaces the ordinary page policy only for the frame document.
The frame's internal `web_mermaid` program is Gleam: a pure controller returns
ordered effects for its runtime to interpret over minimal DOM/vendor bindings.
Its empty Lustre view mounts separately from vendor SVG, so updates never
reconcile away a diagram. Request policy, Drawing/Checking stages, latest-only
queueing, SVG policy and reply encoding contain no handwritten JS. The npm
bootstrap only injects the pinned vendor. Neither this program nor its FFI is
a dependency of the session client.

The generated renderer has its own offline source/lock/body digest gate in
`scripts/web_assets.sh`, including the frame program's Gleam sources and lock. The session bundle's no-markup DOM binding is unchanged.

The renderer intentionally refuses configuration and navigation directives.
A native source disclosure and explicit Copy source action remain available
for unsupported or malformed diagrams. Renderer failures with a string exception
message show up to 2,000 Unicode code points of diagnostic text above that
disclosure. The parent bounds and decodes the JSON reply, checks frame identity
and current revision, and renders it as a text node; stacks, exception objects
and SVG stay inside the frame. Failures without diagnostics and timeouts keep
the generic fallback. The TUI still shows source; future
terminal graphics work is scoped separately in the
[terminal graphics note](../design-notes/mermaid-terminal-graphics.md).

## One frame on every page (2026-11-19)

Every page draws the final design's frame: a 44px bar and a 184px rail, with the
class `loom-inbox` on `<loom-shell>`. A session's bar is `loom ‹ Inbox
folder / name ● live`, the need pill and a role chip. The context and cost
figures and the placement chips are the stream strip's (`view/stream_head`,
`view/figures`), which moved `component.context_refresh_path`. The rail on a
session's page has the same folders (without counts) and "Watch live" list as
Home's, with `watch_rule`'s second lines. See protocol-change/051, the addendum
"one frame on every page".

## Signing in with a passkey (protocol-change/127)

The owner can register a WebAuthn credential from a fresh home and sign a browser
in with it later at `/ui/signin`, with no shell on the daemon's machine. This is
the way a phone reaches a daemon on a box over a listed origin
([Remote origins](#remote-origins)) without `loom ui --device`.

### Who may do what

| Step | Page | Origin of the page | Ceiling |
|---|---|---|---|
| Add a passkey | the owner's home | `Fresh` (a `loom ui` exchange) | `Operator` |
| Sign in | none: a browser with no login | not applicable | not applicable |
| List and remove passkeys | the owner's home | any | `Operator` |

A member is never offered a passkey and the daemon refuses every route for one.
A home that a passkey signs in is `Resumed`, the bookmark's origin
(`ui_sessions.passkey_origin`), so it cannot add a passkey, make a device link or
open the admin page. That is a provisional ruling recorded in
`protocol-change/127-passkey-sign-in.md`, and flipping it is one constant.

### The routes

| Route | What it does |
|---|---|
| `GET /ui/signin` | Draws the sign-in page: a fixed document with one form, a challenge from `ui_sessions.challenge` and the relying party id, as data attributes. It needs no login, and it opens from a link in another app: any top-level document navigation (`Sec-Fetch-Mode: navigate`, `Sec-Fetch-Dest: document`) is admitted whatever its `Sec-Fetch-Site`, and a script's `fetch` or an embedded request is refused (`ui_http.signin_navigation_allowed`, protocol-change/127 addendum). |
| `POST /ui/signin` | `server.signin_submit`: the sender, the declared form, a control-class permit, then `ui_passkey.sign_in`. A good assertion answers like `login_resume` does: the exchange page of a new home, with the page cookie and the login cookie. Every refusal is one `401` document. |
| `GET /ui/p/<key>/passkey` | Draws the registration page for a page that `ui_passkey.may_register` accepts. |
| `POST /ui/p/<key>/passkey` | `server.passkey_submit`: the same checks, the page's nonce, then `ui_passkey.register`. A good registration answers `303` to the home; every refusal is one `403`. |

The two pages are served under the resume page's policy: `script-src 'self'`,
`form-action 'self'`, no inline script and no inline style. Their scripts
(`web_view_signin.js`, `web_view_passkey.js`, sources in
`packages/web_client/assets`) call `navigator.credentials`, put the base64url
results into the form and submit it, so there is no `fetch` and `connect-src` is
unchanged. The challenge and the relying party id are data attributes the daemon
wrote.

### One ceremony

The relying party id is the host of the origin the request was admitted under,
without a port (`ui_http.rp_id`), and the origin in the client data must be the
page's address byte for byte (`ui_http.address`). For a sign-in the daemon:

1. reads the challenge out of the posted client data and spends it
   (`ui_sessions.answer`), which removes it, so a replayed, expired or unknown
   challenge or a registration's challenge is refused before anything else is read;
2. finds the passkey by credential id and its principal (`manager.find_passkey`)
   and refuses a principal that is not the owner;
3. verifies the assertion (`client/daemon/passkey.verify_assertion`): client data
   `webauthn.get`, the issued challenge and the page's origin, authenticator data
   with the relying party's hash and the user-present and user-verified flags, a
   counter that rose (or zero beside zero), and an ES256 signature over the
   authenticator data and the hash of the client data under the stored key;
4. records the counter and sets a login (`ui_login.passkey`, an `Operator` login
   with no parent), then mints and redeems a `Resumed` home ticket for it in the
   same request.

A registration is the same with `webauthn.create`, the attested credential id
compared with the posted one, and no signature, because attestation is `none`. The
key arrives as the browser's `getPublicKey()`, `SubjectPublicKeyInfo` DER, which
`kryptos` parses and whose curve it names. The daemon has no COSE or CBOR reader
and no FFI of its own. `client/daemon/passkey` holds these checks as pure
functions, and `client/daemon/ui_passkey` holds the part that reads the catalogue
and the challenge table.

### The challenge table

The challenges are held by `ui_sessions`, the actor that holds every other
single-use secret of the view. A challenge lives five minutes. The sign-in page
issues one to anyone, so the table holds at most 64, and a new challenge at the
bound replaces the one that expires first.

### Storage

Catalogue version 23 adds `access_passkeys`: credential id, principal, public key
(base64url text of a 91-byte P-256 `SubjectPublicKeyInfo`), counter, label,
created and last used. A principal holds at most eight. Every row is decoded
totally on read. `storage/access` is the only reader and writer, and
`manager` serializes the registry's calls (`find_passkey`, `use_passkey`,
`list_passkeys`, `add_passkey`, `remove_passkey`).

### The account panel

The panel's last region, `view/passkeys`, lists the passkeys by label, when each
was added and when it last signed a browser in. "Remove" asks for a second press,
"Confirm", before the home asks the daemon (`ui_socket.remove_passkey_for`), which
authenticates the page's credential as the owner again and removes only the
named passkey. "Add a passkey" is a link to the registration page, drawn only
when the daemon handed the page an address for it, which it does for a fresh
owner's home alone (`ui_socket.home_passkeys_capability`). All the region's
handlers are beneath `home.signins_path`, so the home socket's admission is
unchanged.

### What is not checked here

The daemon's half is tested with keys made in the tests. What a phone sends, and
whether an iOS or Android browser offers `getPublicKey`, needs a phone: register
from a fresh home at a listed `https` origin, sign out, and sign in again at
`/ui/signin`. The registration page says when a browser cannot hand over the key.

### Passkeys outlive logins

A passkey is a row keyed by its principal, not a login, so nothing that ends
logins ends a passkey: "Sign out everywhere", deleting the root key (which
revokes every login at the next start, `ui_login.root_key`) and rotating the
owner's credential all leave the table as it was. A passkey must be removed by
hand, and the account panel's Passkeys list is where the owner checks for a key
they do not recognise. Removing a passkey likewise does not end the logins it
signed in; the notice after a removal says so, and those browsers are signed out
from the Sign-ins list. The owner ruled that deleting the root key leaves the table
as it is (`protocol-change/127-passkey-sign-in.md`).
