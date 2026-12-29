//// The daemon requests behind the project board screen.
////
//// Each function here runs inside a weft control job (`tui/job_runner`), on the
//// terminal's borrowed control connection, and returns the outcome the shell
//// files back into the screen. They are separate from `job_runner` because
//// the board needs three small requests and one lookup, and none of them
//// touches the session catalogue.
////
//// A refusal that the screen shows in words, such as a stale answer, is an
//// outcome (`ProjectChanged` with a code) and not a job failure. A failure
//// means the request did not complete: the connection dropped, the daemon
//// timed out, or the daemon has no project table.
////
//// ## Flow
////
//// `read_board` → `read_ticket` → `change` → `change_rule`
////
//// 1. `read_board` finds the project of a workspace through the daemon's
////    project list when it was not named, then reads its first board page.
//// 2. `read_ticket` reads one ticket with its assignments and inputs.
//// 3. `change` sends an answer or a retry and reports the daemon's refusal as
////    data.
//// 4. `change_rule` sends a rule's mode or a verdict run and reports the
////    daemon's refusal as its sentence.
//// 5. `read_place` reads the project's record with the catalogue's sessions, and
////    `change_place` writes to it.
//// 6. `read_talk` reads a page of the conversation, and `post` adds to it.

import core/json
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import session_view/project_board
import session_view/project_held
import session_view/project_place
import tui/daemon
import tui/daemon/protocol as control_protocol
import tui/daemon/selection as daemon_selection
import tui/job
import tui/session_selector

/// The words for a workspace with no project, which name the command that
/// makes one.
pub const no_project_words =
  "No project for this directory. Run `loom project init` here."

/// Reads a project's first board page.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_board(host, job.InWorkspace("/work/repo"))
/// ```
pub fn read_board(
  host: daemon_selection.Host,
  target: job.ProjectTarget,
) -> Result(job.ControlOutcome, String) {
  // A project already named by an earlier read is not looked up again; only
  // the first read of a workspace asks the daemon which project it belongs to.
  use found <- result.try(case target {
    job.ProjectId(id) -> Ok(Running(id))
    job.InWorkspace(path) -> find_project(host, path)
  })

  // An archived project has no board, and its own page is where it is restored.
  case found {
    PutAway(project:) -> Ok(job.ProjectArchivedHere(project))
    Running(project:) -> {
      use document <- result.map(
        ask(host, "projects.board", [#("project", json.String(project))]),
      )

      job.ProjectBoardLoaded(document)
    }
  }
}

/// Reads a project's record, and the sessions of the catalogue that give its
/// members their titles.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_place(host, "p1")
/// ```
pub fn read_place(
  host: daemon_selection.Host,
  project: String,
) -> Result(job.ControlOutcome, String) {
  use document <- result.try(
    ask(host, "projects.get", [#("project", json.String(project))]),
  )
  use sessions <- result.map(catalogue(host, "", [], catalogue_pages))

  // The catalogue lists in the order of its ids, and a person looks for a recent
  // session.
  job.ProjectPlaceLoaded(
    document,
    list.sort(sessions, fn(a, b) { int.compare(b.created_at, a.created_at) }),
  )
}

/// The most pages of the catalogue that are read for titles. A session past them
/// is shown by its id.
const catalogue_pages = 10

/// The sessions of the catalogue, a page at a time.
fn catalogue(
  host: daemon_selection.Host,
  after: String,
  held: List(control_protocol.Session),
  pages: Int,
) -> Result(List(control_protocol.Session), String) {
  use page <- result.try(daemon_selection.list(host, after))
  let all = list.append(page.sessions, held)

  // The daemon names the next page until there is none, and the bound ends a
  // catalogue that is too long to read for its titles.
  case page.after, pages > 1 {
    Some(next), True -> catalogue(host, next, all, pages - 1)
    Some(_), False | None, _ -> Ok(all)
  }
}

/// Reads a page of a project's conversation.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_talk(host, "p1", Some(41))
/// ```
pub fn read_talk(
  host: daemon_selection.Host,
  project: String,
  before: Option(Int),
) -> Result(job.ControlOutcome, String) {
  // Without a line the daemon answers the newest page.
  let cursor = case before {
    Some(line) -> [#("before", json.Int(line))]
    None -> []
  }

  use document <- result.map(
    ask(host, "projects.conversation", [
      #("project", json.String(project)),
      ..cursor
    ]),
  )
  job.ProjectTalkLoaded(document, before)
}

/// Sends the router a message. A refusal is an outcome, so that the screen can say
/// why and keep the text.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.post(host, "p1", "tui-1", "what is left?")
/// ```
pub fn post(
  host: daemon_selection.Host,
  project: String,
  request: String,
  text: String,
) -> Result(job.ControlOutcome, String) {
  let fields = [
    #("project", json.String(project)),
    #("request_id", json.String(request)),
    #("text", json.String(text)),
  ]

  // A refusal is the daemon's answer. Any other failure leaves open whether it
  // has the message.
  case send(host, "projects.post", fields) {
    Ok(_) -> Ok(job.ProjectPosted(request, None))
    Error(daemon.Refused(code, message)) ->
      Ok(job.ProjectPosted(request, Some(job.ProjectRefusal(code, message))))
    Error(other) -> Error(daemon_selection.failure(other))
  }
}

/// Sends a change of the project itself. A refusal is an outcome with the
/// daemon's code and sentence, because a conflict and a ticket that is still being
/// worked are things a person acts on.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.change_place(host, job.ArchivePlace("p1"))
/// ```
pub fn change_place(
  host: daemon_selection.Host,
  change: job.PlaceChange,
) -> Result(job.ControlOutcome, String) {
  // Each change is one command of its own.
  let #(name, fields) = case change {
    job.WriteText(project:, revision:, field:, text:) -> #("projects.update", [
      #("project", json.String(project)),
      #("revision", json.Int(revision)),
      #(project_place.key(field), json.String(text)),
    ])
    job.AddMember(project:, session:) -> #("projects.add_session", [
      #("project", json.String(project)),
      #("session", json.String(session)),
    ])
    job.RemoveMember(project:, session:) -> #("projects.remove_session", [
      #("project", json.String(project)),
      #("session", json.String(session)),
    ])
    job.ArchivePlace(project:) -> #("projects.archive", [
      #("project", json.String(project)),
    ])
    job.RestorePlace(project:) -> #("projects.restore", [
      #("project", json.String(project)),
    ])
  }

  // A refusal is the daemon's answer. Any other failure leaves open whether the
  // change was made.
  case send_within(host, name, fields, 30_000) {
    Ok(reply) -> Ok(job.ProjectPlaceChanged(change, Ok(reply)))
    Error(daemon.Refused(code, message)) ->
      Ok(job.ProjectPlaceChanged(
        change,
        Error(job.ProjectRefusal(code, message)),
      ))
    Error(other) -> Error(daemon_selection.failure(other))
  }
}

/// Reads one ticket.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_ticket(host, "p1", "t-a")
/// ```
pub fn read_ticket(
  host: daemon_selection.Host,
  project: String,
  ticket: String,
) -> Result(job.ControlOutcome, String) {
  use document <- result.map(
    ask(host, "projects.ticket", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ]),
  )

  job.ProjectTicketLoaded(document)
}

/// Reads the triggers of one rule that want a label.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_labels(host, "p1", "ci")
/// ```
pub fn read_labels(
  host: daemon_selection.Host,
  project: String,
  rule: String,
) -> Result(job.ControlOutcome, String) {
  use document <- result.map(
    ask(host, "projects.labels", [
      #("project", json.String(project)),
      #("rule", json.String(rule)),
    ]),
  )

  job.ProjectLabelsLoaded(document)
}

/// Sends a person's change. The daemon's refusal comes back as the outcome's
/// code, and only a request that did not complete is an error.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.change(host, job.RetryTicket("p1", "t-a"))
/// ```
pub fn change(
  host: daemon_selection.Host,
  change: job.ProjectChange,
) -> Result(job.ControlOutcome, String) {
  // Each change names its wire command and carries the body that command takes.
  let #(name, fields) = case change {
    job.AnswerTicket(project:, ticket:, seq:, text:) -> #("projects.answer", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
      #("seq", json.Int(seq)),
      #("text", json.String(text)),
    ])
    job.CloseTicket(project:, ticket:) -> #("projects.close", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.RetryTicket(project:, ticket:) -> #("projects.retry", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.RecheckTicket(project:, ticket:) -> #("projects.recheck", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.PublishTicket(project:, ticket:) -> #("projects.publish", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.SettleReply(project:, key:, ruling:) -> #("projects.settle_reply", [
      #("project", json.String(project)),
      #("key", json.String(key)),
      #("ruling", json.String(project_held.ruling_word(ruling))),
    ])
    job.LandTicket(project:, ticket:) -> #("projects.land", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.StopTicket(project:, ticket:) -> #("projects.stop", [
      #("project", json.String(project)),
      #("ticket", json.String(ticket)),
    ])
    job.LabelTrigger(project:, trigger:, judgement:) -> #("projects.label", [
      #("project", json.String(project)),
      #("trigger", json.String(trigger)),
      #("label", json.String(project_board.judgement_word(judgement))),
    ])
  }

  // A refusal is an outcome the screen shows in words, such as an answer to a
  // question that has changed. Only a request that did not complete is a
  // failure of the job.
  case send(host, name, fields) {
    Ok(_) -> Ok(job.ProjectChanged(change, None))
    Error(daemon.Refused(code, message)) ->
      Ok(job.ProjectChanged(change, Some(refusal(change, code, message))))
    Error(other) -> Error(daemon_selection.failure(other))
  }
}

/// What a refusal of a ticket change carries. An answer, a close and a label
/// keep the daemon's code, which the screen words itself. The commands the
/// daemon answers in the project's own words (a retry, a re-run, a publish, a landing and a
/// stop) carry the sentence, because the engine or the host knows why and the
/// code only says that it refused.
fn refusal(change: job.ProjectChange, code: String, message: String) -> String {
  case change {
    job.AnswerTicket(..) | job.CloseTicket(..) | job.LabelTrigger(..) -> code
    job.RetryTicket(..)
    | job.RecheckTicket(..)
    | job.PublishTicket(..)
    | job.LandTicket(..)
    | job.SettleReply(..)
    | job.StopTicket(..) -> message
  }
}

/// Sends a change on a rule: a mode or a verdict run. The daemon's refusal
/// comes back as its own sentence, which the screen shows as sent. Only a
/// request that did not complete is an error.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.change_rule(host, job.RunVerdict("p1", "ci", project_board.Replay))
/// ```
pub fn change_rule(
  host: daemon_selection.Host,
  change: job.RuleChange,
) -> Result(job.ControlOutcome, String) {
  // Each change names its wire command and carries the body that command takes.
  let #(name, fields) = case change {
    job.SetRuleMode(project:, rule:, mode:) -> #("projects.set_mode", [
      #("project", json.String(project)),
      #("rule", json.String(rule)),
      #("mode", json.String(project_board.mode_word(mode))),
    ])
    job.RunVerdict(project:, rule:, lane:) -> #("projects.verdict", [
      #("project", json.String(project)),
      #("rule", json.String(rule)),
      #("lane", json.String(project_board.lane_word(lane))),
    ])
  }

  // A refusal is the daemon's decision, with a sentence that says why. It is
  // an outcome, and the client derives nothing from it.
  case send(host, name, fields) {
    Ok(reply) -> Ok(job.ProjectRuled(change, Ok(reply)))
    Error(daemon.Refused(_, message)) ->
      Ok(job.ProjectRuled(change, Error(message)))
    Error(other) -> Error(daemon_selection.failure(other))
  }
}

/// The projects in use, for the session picker's headings. A daemon with no
/// project table, or a list that does not answer, gives none, because the
/// picker stands without headings.
///
/// ## Examples
///
/// ```gleam
/// // project_jobs.read_rows(host)
/// ```
pub fn read_rows(
  host: daemon_selection.Host,
) -> List(session_selector.ProjectRow) {
  case ask(host, "projects.list", []) {
    Ok(listed) -> project_rows(listed)
    Error(_) -> []
  }
}

/// The rows of a `projects.list` body. A row without an id, a name and a
/// workspace cannot head a group and is left out.
///
/// ## Examples
///
/// ```gleam
/// assert project_jobs.project_rows(json.Null) == []
/// ```
pub fn project_rows(
  listed: json.JsonValue,
) -> List(session_selector.ProjectRow) {
  case listed {
    json.Object(fields) ->
      case list.key_find(fields, "projects") {
        Ok(json.Array(rows)) -> list.filter_map(rows, project_row)
        Ok(_) | Error(Nil) -> []
      }
    _ -> []
  }
}

/// One project row, with no waiting tickets when the daemon gave no count.
fn project_row(
  row: json.JsonValue,
) -> Result(session_selector.ProjectRow, Nil) {
  case row {
    json.Object(fields) ->
      case
        list.key_find(fields, "id"),
        list.key_find(fields, "name"),
        list.key_find(fields, "workspace")
      {
        Ok(json.String(id)), Ok(json.String(name)), Ok(json.String(workspace))
        ->
          Ok(
            session_selector.ProjectRow(
              id:,
              name:,
              workspace:,
              needs: case list.key_find(fields, "needs_person") {
                Ok(json.Int(count)) -> count
                Ok(_) | Error(Nil) -> 0
              },
            ),
          )
        _, _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// What the daemon has for a workspace.
type Found {
  /// A project in use.
  Running(project: String)

  /// A project that was archived.
  PutAway(project: String)
}

/// The project whose workspace is `path`, from the daemon's lists. The archived
/// ones are asked for only when none in use is found. A daemon from before
/// projects could be archived ignores the state and answers the same list, which
/// has no match either.
fn find_project(
  host: daemon_selection.Host,
  path: String,
) -> Result(Found, String) {
  use listed <- result.try(ask(host, "projects.list", []))

  // The archived ones are a second request, made only when the first finds
  // nothing.
  case project_board.project_for(listed, path) {
    Some(project) -> Ok(Running(project))
    None -> {
      use archived <- result.try(
        ask(host, "projects.list", [#("state", json.String("archived"))]),
      )

      project_board.project_for(archived, path)
      |> option.map(PutAway)
      |> option.to_result(no_project_words)
    }
  }
}

/// One request, with a failure in words.
fn ask(
  host: daemon_selection.Host,
  name: String,
  fields: List(#(String, json.JsonValue)),
) -> Result(json.JsonValue, String) {
  send(host, name, fields) |> result.map_error(daemon_selection.failure)
}

/// One request, keeping the failure as the daemon reported it.
fn send(
  host: daemon_selection.Host,
  name: String,
  fields: List(#(String, json.JsonValue)),
) -> Result(json.JsonValue, daemon.Failure) {
  send_within(host, name, fields, 5000)
}

/// `send` with a time of its own, for a command that stops or starts processes.
fn send_within(
  host: daemon_selection.Host,
  name: String,
  fields: List(#(String, json.JsonValue)),
  within_ms: Int,
) -> Result(json.JsonValue, daemon.Failure) {
  use reply <- result.try(daemon.request(
    daemon_selection.control(host),
    control_protocol.ProjectsCommand(name:, fields:),
    within_ms,
  ))

  // Every other reply belongs to another command, and each is named so that a
  // new kind of reply is a compile error here and not a silent fall-through.
  case reply {
    control_protocol.ProjectsReply(document) -> Ok(document)
    control_protocol.StatusReply(_)
    | control_protocol.SessionsReply(_)
    | control_protocol.SessionReply(_)
    | control_protocol.LifecycleReply(_)
    | control_protocol.DeletedReply(_)
    | control_protocol.MovedReply(..)
    | control_protocol.AbandonedReply(..)
    | control_protocol.PeersInspectionReply(_)
    | control_protocol.PeersMutationReply(_)
    | control_protocol.AccessListingReply(_)
    | control_protocol.AccessChangeReply(_)
    | control_protocol.DeploymentReply(_)
    | control_protocol.DirectoryReply(_)
    | control_protocol.ElsewhereReply(_)
    | control_protocol.ActivityReply(_)
    | control_protocol.AttentionReply(_)
    | control_protocol.UiLinkReply(..)
    | control_protocol.ShutdownReply ->
      Error(daemon.Invalid(name <> " returned an unexpected control reply"))
  }
}
