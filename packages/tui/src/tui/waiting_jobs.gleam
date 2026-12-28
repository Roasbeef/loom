//// The daemon requests behind the Waiting screen.
////
//// The daemon has no one question that answers "what is waiting on me", so
//// this asks three: the catalogue for the sessions there are, each session's
//// activity and asks, and the board of each project whose row says a ticket
//// needs a person. It runs in the control job (`tui/job_runner`), on the
//// terminal's borrowed connection, and only when the screen is open and asks.
////
//// Every part is bounded, because the screen waits on the whole. Whatever a
//// bound or a failure left out is named in the report's `gaps`, so an empty
//// list never claims more than was read.
////
//// ## Flow
////
//// `read` → `sessions` → `session_items` → `ticket_items`
////
//// 1. `read` lists the sessions, newest first, and joins the two halves.
//// 2. `session_items` asks what the newest of them are doing and what they ask.
//// 3. `ticket_items` reads the boards of the projects that need a person.

import core/json
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import session_view/project_board
import tui/ask_board
import tui/daemon
import tui/daemon/protocol as control_protocol
import tui/daemon/selection as daemon_selection
import tui/waiting.{type Item, type Report}

/// The most pages of the catalogue read for sessions.
const catalogue_pages = 10

/// The most sessions asked about, newest first. Two requests of the daemon's
/// size for activity, and one request each for asks.
const session_limit = 48

/// The most project boards read.
const project_limit = 8

/// What one part of the read found.
type Part {
  Part(items: List(Item), gaps: List(String))
}

/// Reads everything that is waiting on the owner.
///
/// A failure to list the sessions fails the read. A failure of anything after
/// it is a sentence in the report, because the rest of the answer still stands.
///
/// ## Examples
///
/// ```gleam
/// // waiting_jobs.read(host)
/// ```
pub fn read(host: daemon_selection.Host) -> Result(Report, String) {
  use listed <- result.map(sessions(host, "", [], catalogue_pages))
  let newest =
    list.sort(listed.0, fn(a, b) { int.compare(b.created_at, a.created_at) })
  let asked = list.take(newest, session_limit)

  // What was left unread is said, not hidden.
  let gaps = case listed.1 || list.drop(newest, session_limit) != [] {
    True -> [
      "Only the newest "
      <> int.to_string(list.length(asked))
      <> " sessions were checked.",
    ]
    False -> []
  }

  let from_sessions = session_items(host, asked)
  let from_projects = ticket_items(host)

  waiting.Report(
    items: list.append(from_sessions.items, from_projects.items),
    gaps: list.flatten([gaps, from_sessions.gaps, from_projects.gaps]),
  )
}

/// The catalogue, a page at a time, and whether pages were left unread.
fn sessions(
  host: daemon_selection.Host,
  after: String,
  held: List(control_protocol.Session),
  pages: Int,
) -> Result(#(List(control_protocol.Session), Bool), String) {
  use page <- result.try(daemon_selection.list(host, after))
  let all = list.append(page.sessions, held)

  // The daemon names the next page until there is none.
  case page.after, pages > 1 {
    Some(next), True -> sessions(host, next, all, pages - 1)
    Some(_), False -> Ok(#(all, True))
    None, _ -> Ok(#(all, False))
  }
}

/// The rows the sessions give: approvals and failed runs from their activity,
/// and questions from their asks.
fn session_items(
  host: daemon_selection.Host,
  asked: List(control_protocol.Session),
) -> Part {
  let resident =
    list.filter(asked, fn(session) {
      case session.status {
        control_protocol.Resident(..) -> True
        control_protocol.Saved
        | control_protocol.Reserved
        | control_protocol.Opening(_)
        | control_protocol.Stopping(_)
        | control_protocol.FailedStart(..)
        | control_protocol.Moving(_)
        | control_protocol.RecoveryBlocked -> False
      }
    })

  // The daemon takes at most `activity_limit` identities in one request.
  let activity =
    resident
    |> list.sized_chunk(control_protocol.activity_limit)
    |> list.map(activity_items(host, _))
  let asks = list.map(asked, ask_items(host, _))

  join(list.append(activity, asks))
}

/// The rows one chunk of activity gives.
fn activity_items(
  host: daemon_selection.Host,
  chunk: List(control_protocol.Session),
) -> Part {
  let ids = list.map(chunk, fn(session) { session.session_id })
  let reply =
    daemon.request(
      daemon_selection.control(host),
      control_protocol.SessionActivity(ids),
      5000,
    )

  // A chunk that did not answer is a gap, not a failed read.
  case reply {
    Ok(control_protocol.ActivityReply(rows)) ->
      Part(
        items: list.filter_map(rows, fn(row) { activity_item(chunk, row) }),
        gaps: [],
      )
    Ok(_) | Error(_) ->
      Part(items: [], gaps: ["What some sessions are doing could not be read."])
  }
}

/// The row one session's activity gives, if it needs the owner.
fn activity_item(
  chunk: List(control_protocol.Session),
  row: control_protocol.Activity,
) -> Result(Item, Nil) {
  use session <- result.try(
    list.find(chunk, fn(session) { session.session_id == row.session_id }),
  )

  // The daemon says a session needs the owner for a pending approval or for a
  // failed run that left main stopped.
  case row.state, row.approvals > 0 {
    control_protocol.NeedsYou, True ->
      Ok(waiting.Approval(
        session: session.session_id,
        name: session.name,
        workspace: session.workspace,
        count: row.approvals,
      ))
    control_protocol.NeedsYou, False ->
      Ok(waiting.FailedRun(
        session: session.session_id,
        name: session.name,
        workspace: session.workspace,
      ))
    control_protocol.Working, _
    | control_protocol.Idle, _
    | control_protocol.Unknown, _
    -> Error(Nil)
  }
}

/// The row one session's asks give, if it has any.
fn ask_items(
  host: daemon_selection.Host,
  session: control_protocol.Session,
) -> Part {
  let found =
    ask(
      host,
      control_protocol.AttentionCommand(control_protocol.ReadAttentionFeed(
        session.session_id,
      )),
    )
    |> result.try(fn(reply) {
      case reply {
        control_protocol.AttentionReply(document) ->
          ask_board.decode_feed(document, session.session_id)
        _ -> Error("unexpected reply")
      }
    })

  // A session that did not answer says nothing about its asks. It is not a gap
  // worth a line each, since a stopped session cannot be asked, so it is left
  // out.
  case found {
    Ok(feed) if feed.count > 0 ->
      Part(
        items: [
          waiting.Question(
            session: session.session_id,
            name: session.name,
            workspace: session.workspace,
            count: feed.count,
          ),
        ],
        gaps: [],
      )
    Ok(_) | Error(_) -> Part(items: [], gaps: [])
  }
}

/// The rows the projects give.
fn ticket_items(host: daemon_selection.Host) -> Part {
  let listed =
    ask(host, control_protocol.ProjectsCommand("projects.list", []))
    |> result.try(projects_needing)

  // The boards are read only for the projects whose row says so.
  case listed {
    // A daemon with no project table refuses, which is the same as having no
    // projects.
    Error(_) -> Part(items: [], gaps: [])
    Ok(rows) -> {
      // What the bound leaves unread is said.
      let gaps = case list.drop(rows, project_limit) != [] {
        True -> ["Only some projects with waiting tickets were read."]
        False -> []
      }

      let part =
        rows
        |> list.take(project_limit)
        |> list.map(board_items(host, _))
        |> join

      Part(items: part.items, gaps: list.append(gaps, part.gaps))
    }
  }
}

/// One row of the project list that has a ticket waiting.
type Project {
  Project(id: String, name: String, workspace: String)
}

/// The projects whose row says a ticket needs a person.
fn projects_needing(
  reply: control_protocol.Reply,
) -> Result(List(Project), String) {
  case reply {
    control_protocol.ProjectsReply(json.Object(fields)) ->
      case list.key_find(fields, "projects") {
        Ok(json.Array(rows)) -> Ok(list.filter_map(rows, needing_row))
        Ok(_) | Error(Nil) -> Error("no projects in the list")
      }
    _ -> Error("unexpected reply")
  }
}

/// A project row, when its count of waiting tickets is above zero.
fn needing_row(row: json.JsonValue) -> Result(Project, Nil) {
  case row {
    json.Object(fields) ->
      case
        list.key_find(fields, "needs_person"),
        list.key_find(fields, "id"),
        list.key_find(fields, "workspace")
      {
        Ok(json.Int(count)), Ok(json.String(id)), Ok(json.String(workspace))
          if count > 0
        ->
          Ok(
            Project(id:, workspace:, name: case list.key_find(fields, "name") {
              Ok(json.String(name)) -> name
              Ok(_) | Error(Nil) -> id
            }),
          )
        _, _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The waiting tickets of one project.
fn board_items(host: daemon_selection.Host, project: Project) -> Part {
  let board =
    ask(
      host,
      control_protocol.ProjectsCommand("projects.board", [
        #("project", json.String(project.id)),
      ]),
    )
    |> result.try(fn(reply) {
      case reply {
        control_protocol.ProjectsReply(document) ->
          project_board.decode_board(document)
        _ -> Error("unexpected reply")
      }
    })

  // An unread board is named, since its tickets are missing from the list.
  case board {
    Error(_) ->
      Part(items: [], gaps: [
        "The board of " <> project.name <> " could not be read.",
      ])
    Ok(board) ->
      Part(
        items: list.map(project_board.needing(board), fn(ticket) {
          waiting.Ticket(
            project: project.id,
            workspace: project.workspace,
            name: project.name,
            ticket: ticket.id,
            title: project_board.title_words(ticket),
            stage: project_board.stage_word(ticket.stage),
          )
        }),
        gaps: [],
      )
  }
}

/// One request on the borrowed connection, with a failure in words.
fn ask(
  host: daemon_selection.Host,
  command: control_protocol.Command,
) -> Result(control_protocol.Reply, String) {
  daemon.request(daemon_selection.control(host), command, 5000)
  |> result.map_error(daemon_selection.failure)
}

/// Many parts as one, with each sentence said once.
fn join(parts: List(Part)) -> Part {
  Part(
    items: list.flat_map(parts, fn(part) { part.items }),
    gaps: list.flat_map(parts, fn(part) { part.gaps }) |> list.unique,
  )
}
