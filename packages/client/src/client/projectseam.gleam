//// The host half of the project tools: the closures `tools/project` takes,
//// filled over the project actor.
////
//// A session gets its seam when it is built, from its standing. The seam
//// carries the session's own id, because a tool call does not (the tool
//// context names a strand, not a session), and the actor judges a worker's
//// report against the assignment bound to that session. A router's tools are
//// refused to any session but the project's router, so even a seam handed to
//// the wrong session would answer `NotPermitted` and nothing more.
////
//// A session outlives its project's actor: the table starts the actor again
//// after a crash, and a resident session is not rebuilt when that happens. So
//// the seam holds a `Finder`, which looks the handle up on every call, and
//// never a handle. A project that is not running answers each call with an
//// `Unavailable` refusal, and a cast with nothing.

import client/daemon/project_host.{type Handle}
import client/project_scan
import tools/project as tools

/// Looks up the project's current handle. The daemon passes a lookup in the
/// project table, so a call made after a restart reaches the new actor.
pub type Finder =
  fn() -> Result(Handle, Nil)

/// The seam for the session `session` of the project whose router is
/// `router_session`.
///
/// ## Examples
///
/// ```gleam
/// // projectseam.seam(fn() { project_book.get(book, project) }, router, session_id)
/// ```
pub fn seam(
  find: Finder,
  router_session: String,
  session: String,
) -> tools.Projects {
  tools.Projects(
    route: fn(_ctx, items) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.route(handle, items)
    },
    read: fn(_ctx, resource) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.read(handle, resource)
    },
    reply: fn(_ctx, queued) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.queue_reply(handle, queued)
    },
    ticket: fn(_ctx, act) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.act_on_ticket(handle, act)
    },
    say: fn(_ctx, saying) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.say(handle, saying)
    },
    note: fn(_ctx, act) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.take_note(handle, act)
    },
    remind: fn(_ctx, act) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.remind(handle, act)
    },
    routine: fn(_ctx, act) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.propose_or_withdraw(handle, act)
    },
    program: fn(_ctx, wanted) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.run_program(handle, wanted)
    },
    start: fn(_ctx, opening) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.start_one(handle, opening)
    },
    setting: fn(_ctx, wanted) {
      use Nil <- as_router(router_session, session)
      use handle <- running(find)
      project_host.propose_setting(handle, wanted)
    },
    react: fn(_ctx, reaction) {
      use handle <- running(find)

      // The mark is the router's or the worker's by which session is calling.
      let by = case session == router_session {
        True -> project_host.TheRouter
        False -> project_host.TheWorker(session:)
      }

      project_host.agent_react(handle, by, reaction)
    },
    report: fn(_ctx, report) {
      use handle <- running(find)
      project_host.report(handle, session, report)
    },
    handback: fn(_ctx, handback) {
      use handle <- running(find)
      project_host.hand_back(handle, session, handback)
    },
  )
}

/// Where the commit scanner of the worker `session` sends what it finds. Each
/// closure is a cast or one read of the project actor, so the scanner never
/// waits on the ledger while a turn is in flight. While the project is not
/// running a read fails, which the scanner retries, and a cast is dropped: the
/// cursor has not moved, so the next pass finds the same entries again.
///
/// ## Examples
///
/// ```gleam
/// // projectseam.feed(fn() { project_book.get(book, project) }, session_id)
/// ```
pub fn feed(find: Finder, session: String) -> project_scan.Feed {
  project_scan.Feed(
    cursor: fn() {
      case find() {
        Ok(handle) -> project_host.scan_cursor(handle, session)
        Error(Nil) -> Error(not_running)
      }
    },
    turn: fn(turn) {
      cast(find, fn(handle) {
        project_host.human_turn(
          handle,
          session,
          turn.entry,
          turn.actor,
          turn.text,
        )
      })
    },
    report: fn(report) {
      cast(find, fn(handle) {
        project_host.replay_report(handle, session, report)
      })
    },
    checkpoint: fn(entry) {
      cast(find, fn(handle) {
        project_host.checkpoint_scan(handle, session, entry)
      })
    },
  )
}

const not_running = "the project is not running"

/// Runs a cast against the project's current actor, or drops it.
fn cast(find: Finder, send: fn(Handle) -> Nil) -> Nil {
  case find() {
    Ok(handle) -> send(handle)
    Error(Nil) -> Nil
  }
}

/// Runs a tool call against the project's current actor, or refuses it.
fn running(
  find: Finder,
  then: fn(Handle) -> Result(a, tools.Refusal),
) -> Result(a, tools.Refusal) {
  case find() {
    Ok(handle) -> then(handle)
    Error(Nil) -> Error(tools.Unavailable(not_running))
  }
}

/// The router's tools answer the router and no one else.
fn as_router(
  router_session: String,
  session: String,
  then: fn(Nil) -> Result(a, tools.Refusal),
) -> Result(a, tools.Refusal) {
  case session == router_session {
    True -> then(Nil)
    False ->
      Error(tools.NotPermitted("only the project's router may use this tool"))
  }
}
