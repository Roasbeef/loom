//// The shell around the project board screen: opening it, keeping it current,
//// and filing the daemon's replies into it.
////
//// `tui/project_screen` is pure. This module is where the screen meets the
//// terminal's model: it starts the control jobs the screen asks for, takes the
//// outcome of each, and decides whether the frame needs repainting. It shares
//// the terminal's one control-job slot with the session picker and the access
//// overlay, so a read starts only when the slot is empty and an answer sent
//// while a read is in flight is refused with a line saying to try again,
//// keeping the person's draft.
////
//// ## Flow
////
//// `open` → `service` → `finish` → `act`
////
//// 1. `open` shows the screen for the working directory's project.
//// 2. `service` runs on every tick while the screen is open, and asks for what
////    the open page is due. On a ticket that is its read when that is older than
////    the board, and otherwise the board when the poll's rest has passed. On the
////    conversation it is a message to send, then older entries, then the newest
////    page. On the project's own page it is the record, once.
//// 3. `finish` takes the outcome of a read or a change. A board whose
////    revision is the one already shown leaves the frame alone, so nothing is
////    repainted.
//// 4. `act` turns a key's `Action` into a job, a new state, or the worker's
////    session.

import core/json
import etui/geometry
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/project_board
import session_view/project_conversation
import session_view/project_held
import session_view/project_place
import session_view/text_hygiene
import tui/daemon/protocol as control_protocol
import tui/job
import tui/model.{
  type Model, AccessManager, AgentInspector, ApprovalInspector, ControlRequest,
  DaemonSelector, EvolutionReview, GoalInspector, MemoryOverview, Model,
  ModelSelector, NoOverlay, PeerLinkManager, ProjectScreen, ProposalReview,
  Waiting,
} as tui_model
import tui/project_details
import tui/project_screen
import tui/project_talk
import tui/view_set

/// How long a read that failed rests before the next one, in milliseconds.
const failure_rest_ms = 10_000

/// Opens the screen for the project of the working directory and starts the
/// first read when the control slot is free. A terminal with no daemon
/// connection says so and opens nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_control.open(model)
/// ```
pub fn open(model: Model) -> Model {
  case model.view.daemon_host {
    None ->
      tui_model.append_error(
        model,
        "daemon control is unavailable; reconnect explicitly",
      )
    Some(_) ->
      shown(model, project_screen.new(model.view.workspace.path))
      |> service
  }
}

/// Opens the board of the project on `workspace`, which need not be the one
/// this terminal was started in.
///
/// ## Examples
///
/// ```gleam
/// // project_control.open_at(model, "/work/repo")
/// ```
pub fn open_at(model: Model, workspace: String) -> Model {
  case model.view.daemon_host {
    None ->
      tui_model.append_error(
        model,
        "daemon control is unavailable; reconnect explicitly",
      )
    Some(_) -> service(shown(model, project_screen.new(workspace)))
  }
}

/// Starts the read the screen is due for, when the control slot is empty.
///
/// A ticket's page needs its own read first when the one it holds is older
/// than the board, and the board is polled when the rest after the last answer
/// has passed. Nothing is asked while another control request is running, and
/// a screen that is not open asks nothing.
///
/// ## Examples
///
/// ```gleam
/// // project_control.service(model)
/// ```
pub fn service(model: Model) -> Model {
  // A read starts only for an open screen with a daemon connection and an empty
  // control slot. Any other combination leaves the model as it is, and the next
  // tick asks again.
  case open_screen(model), model.view.daemon_host, model.view.control_request {
    Some(state), Some(host), None -> {
      let now = model.shared.stamp.now_ms

      // The rest begins when the read does, so a slow answer is not followed
      // by a second request for the same board.
      case wanted(state, now) {
        Some(request) ->
          start(
            model,
            host,
            state
              |> begun(request)
              |> project_screen.rest(now + project_board.refresh_ms),
            request,
          )
        None -> model
      }
    }
    None, _, _ | Some(_), None, _ | Some(_), Some(_), Some(_) -> model
  }
}

/// Files the outcome of a project job into the open screen. After the screen was
/// closed only the refusal of something the person wrote is still said.
///
/// ## Examples
///
/// ```gleam
/// // project_control.finish(model, job.ProjectBoardLoaded(document))
/// ```
pub fn finish(model: Model, outcome: job.ControlOutcome) -> Model {
  // A closed screen has no place to file anything.
  case open_screen(model) {
    None -> unfiled(model, outcome)
    Some(state) -> {
      let next =
        filed(state, outcome, model.shared.stamp.now_ms, model.shared.session)

      // Only the poll's rest differs when the board has the revision already
      // shown, and a frame that would look the same is not repainted.
      case project_screen.same_picture(state, next) {
        True -> held(model, next)
        False -> shown(model, next)
      }
    }
  }
}

/// An outcome that has no screen to go to. A read is dropped, and so is a change
/// that was accepted. A message or a text that was refused is not anywhere, and
/// the person who closed the screen would believe otherwise.
fn unfiled(model: Model, outcome: job.ControlOutcome) -> Model {
  case outcome {
    job.ProjectPosted(_, Some(job.ProjectRefusal(code, message)))
    | job.ProjectPlaceChanged(_, Error(job.ProjectRefusal(code, message))) ->
      tui_model.append_error(model, project_place.refusal_words(code, message))
    _ -> model
  }
}

/// Files a failed job: the notice says what happened and the poll rests, so a
/// daemon that cannot answer is asked once per rest and not once per tick.
///
/// ## Examples
///
/// ```gleam
/// // project_control.failed(model, "daemon control timed out")
/// ```
pub fn failed(model: Model, reason: String) -> Model {
  case open_screen(model) {
    None -> model
    Some(state) ->
      shown(
        model,
        state
          |> project_screen.lost(reason)
          |> project_screen.rest(model.shared.stamp.now_ms + failure_rest_ms),
      )
  }
}

/// Carries out what a key asked of the screen. `open_worker` opens a session
/// by id, and `start_member` starts a new one in the project it is given; they
/// are passed in because the session controls import this module.
///
/// ## Examples
///
/// ```gleam
/// // project_control.act(project_screen.update(key, state), model, open_worker, start_member)
/// ```
pub fn act(
  action: project_screen.Action,
  model: Model,
  open_worker: fn(Model, String) -> Model,
  start_member: fn(Model, String) -> Model,
) -> Model {
  case action {
    project_screen.Continue(state) -> shown(model, state)
    project_screen.Look(state) -> shown(model, state) |> service
    project_screen.Close ->
      Model(..model, view: view_set.overlay(model.view, NoOverlay))
      |> unsent(open_screen(model))
      |> tui_model.invalidate_frame
    project_screen.Open(state, _) -> shown(model, state) |> service
    project_screen.Worker(session) -> open_worker(model, session)
    project_screen.Send(state, ticket, seq, text) ->
      change(model, state, answer(state, ticket, seq, text))
    project_screen.Accept(state, ticket) ->
      change(model, state, closing(state, ticket))
    project_screen.Retry(state, ticket) ->
      change(model, state, retry(state, ticket))
    project_screen.Recheck(state, ticket) ->
      change(model, state, rechecking(state, ticket))
    project_screen.Publish(state, ticket) ->
      change(model, state, publishing(state, ticket))
    project_screen.Rule(state, key, ruling) ->
      change(
        model,
        state,
        option.map(state.project, fn(project) {
          job.SettleReply(project:, key:, ruling:)
        }),
      )
    project_screen.Land(state, ticket) ->
      change(model, state, landing(state, ticket))
    project_screen.Stop(state, ticket) ->
      change(model, state, stopping(state, ticket))
    project_screen.Label(state, _) -> shown(model, state) |> service
    project_screen.Judge(state, trigger, judgement) ->
      change(model, state, judged(state, trigger, judgement))
    project_screen.SetMode(state, rule, mode) ->
      change_rule(model, state, moded(state, rule, mode))
    project_screen.RunVerdict(state, rule, lane) ->
      change_rule(model, state, measured(state, rule, lane))
    project_screen.Save(state, field, text, revision) ->
      change_place(model, state, fn(project) {
        job.WriteText(project:, revision:, field:, text:)
      })
    project_screen.AddSession(state, session) ->
      change_place(model, state, job.AddMember(_, session))
    project_screen.RemoveSession(state, session) ->
      change_place(model, state, job.RemoveMember(_, session))
    project_screen.Archive(state) ->
      change_place(model, state, job.ArchivePlace)
    project_screen.Restore(state) ->
      change_place(model, state, job.RestorePlace)

    // The message is queued and `service` sends it, so that one written while a
    // read runs goes out when the read ends.
    project_screen.Post(state, text) ->
      shown(model, project_screen.posting(state, text, request_id(model)))
      |> service
    project_screen.NewSession(state) ->
      case state.project {
        Some(project) -> start_member(shown(model, state), project)
        None -> shown(model, state)
      }
  }
}

/// Says that a message still waiting for its turn goes away with the screen that
/// is being closed. One already on its way is answered by `finish` or `failed`.
fn unsent(model: Model, closed: Option(project_screen.State)) -> Model {
  case option.map(closed, fn(state) { state.talk.outgoing }) {
    Some(project_talk.Queued(..)) ->
      tui_model.append_error(
        model,
        "The project screen was closed before your message to the router was sent.",
      )
    Some(project_talk.NoMessage)
    | Some(project_talk.Sending(..))
    | Some(project_talk.Taken)
    | Some(project_talk.Unsent(..))
    | None -> model
  }
}

/// An id for one message. The daemon takes at most 64 letters, digits and `_-.`,
/// and treats a message with an id it has seen as one it already has, so the id
/// names this process and the time.
fn request_id(model: Model) -> String {
  // The terminal's identity starts with its process id, and the rest of it holds
  // characters the daemon would refuse.
  let process = case string.split_once(model.view.terminal, "-") {
    Ok(#(process, _)) -> process
    Error(Nil) -> "0"
  }

  "tui-" <> process <> "-" <> int.to_string(model.view.wall_ms)
}

// --- jobs --------------------------------------------------------------------

/// The open screen's state, if a project screen is the overlay.
fn open_screen(model: Model) -> Option(project_screen.State) {
  case model.view.overlay {
    ProjectScreen(state) -> Some(state)
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | PeerLinkManager(_)
    | AccessManager(_)
    | ApprovalInspector(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | Waiting(_) -> None
  }
}

/// What the open page is due to ask, if anything. The project's own page and its
/// conversation do not poll the board, which they do not show.
fn wanted(state: project_screen.State, now_ms: Int) -> Option(job.ControlJob) {
  case state.page, state.project {
    project_screen.Details, Some(project) -> wanted_place(state, project)
    project_screen.Talking, Some(project) -> wanted_talk(state, project, now_ms)
    _, _ -> wanted_tickets(state, now_ms)
  }
}

/// The project's record, when it is due.
fn wanted_place(
  state: project_screen.State,
  project: String,
) -> Option(job.ControlJob) {
  case state.details.read {
    project_details.Due -> Some(job.ReadProjectPlace(project))
    project_details.Reading | project_details.Settled -> None
  }
}

/// What the conversation is due: a message goes before any read, and entries a
/// person asked for go before the poll.
fn wanted_talk(
  state: project_screen.State,
  project: String,
  now_ms: Int,
) -> Option(job.ControlJob) {
  let earlier = option.then(state.talk.held, fn(held) { held.earlier })

  // Only one of the three is asked for, and the next tick asks for the next.
  case state.talk.outgoing, state.talk.older, earlier {
    project_talk.Queued(request:, text:), _, _ ->
      Some(job.PostToProject(project:, request:, text:))
    _, project_talk.Wanted, Some(line) ->
      Some(job.ReadProjectTalk(project, Some(line)))
    _, _, _ ->
      case project_screen.poll_due(state, now_ms) {
        True -> Some(job.ReadProjectTalk(project, None))
        False -> None
      }
  }
}

/// The screen with a request marked as asked, for the pages that ask for a thing
/// once and not at every tick.
fn begun(
  state: project_screen.State,
  request: job.ControlJob,
) -> project_screen.State {
  case request {
    job.ReadProjectPlace(..) ->
      project_screen.State(
        ..state,
        details: project_details.asked(state.details),
      )
    job.PostToProject(..) | job.ReadProjectTalk(before: Some(_), ..) ->
      project_screen.State(..state, talk: project_talk.started(state.talk))
    _ -> state
  }
}

/// What the board, a ticket or the labelling page is due to read: the open ticket
/// when its read is missing or older than the board, and otherwise the board when
/// its rest has passed.
fn wanted_tickets(
  state: project_screen.State,
  now_ms: Int,
) -> Option(job.ControlJob) {
  // The labelling page needs its candidates before anything else, and reads
  // them once: a label empties them, and the next read refills them.
  case state.project, project_screen.labelling_rule(state), state.labels {
    Some(project), Some(rule), None ->
      Some(job.ReadProjectLabels(project, rule))
    _, _, _ -> wanted_board(state, now_ms)
  }
}

/// The ticket or board read the screen is due for.
fn wanted_board(
  state: project_screen.State,
  now_ms: Int,
) -> Option(job.ControlJob) {
  case state.project, project_screen.open_ticket(state), state.board {
    Some(project), Some(ticket), Some(held) ->
      case stale(state, held) {
        True -> Some(job.ReadProjectTicket(project, ticket))
        False -> poll(state, now_ms)
      }
    Some(_), Some(_), None
    | Some(_), None, _
    | None, Some(_), _
    | None, None, _
    -> poll(state, now_ms)
  }
}

/// Whether the open ticket's read is missing or older than the board.
fn stale(state: project_screen.State, held: project_board.Board) -> Bool {
  case state.detail {
    None -> True
    Some(detail) -> detail.revision < held.revision
  }
}

/// The board read, when its rest has passed.
fn poll(state: project_screen.State, now_ms: Int) -> Option(job.ControlJob) {
  case project_screen.poll_due(state, now_ms) {
    False -> None
    True ->
      Some(
        job.ReadProjectBoard(case state.project {
          Some(id) -> job.ProjectId(id)
          None -> job.InWorkspace(state.workspace)
        }),
      )
  }
}

/// Starts a job in the control slot and shows the screen with its rest. The
/// screen is stored without a repaint, because starting a read changes nothing
/// a person can see.
fn start(
  model: Model,
  host: job.Daemon,
  state: project_screen.State,
  request: job.ControlJob,
) -> Model {
  let #(started, key) =
    tui_model.start_job(model, job.Control(host.control, request))

  Model(
    ..started,
    view: view_set.control_request(
      view_set.overlay(started.view, ProjectScreen(state)),
      Some(ControlRequest(job.awaiting(key), None)),
    ),
  )
}

/// Sends a change when the control slot is free. A busy slot keeps the draft
/// and says to try again, because dropping an answer silently would lose the
/// person's text.
fn change(
  model: Model,
  state: project_screen.State,
  request: Option(job.ProjectChange),
) -> Model {
  case model.view.control_request, model.view.daemon_host, request {
    Some(_), _, _ ->
      shown(
        model,
        project_screen.failed(
          state,
          "Another daemon request is running. Try again in a moment.",
        ),
      )
    None, Some(host), Some(sent) ->
      start(model, host, state, job.ChangeProject(sent))
    None, None, _ | None, Some(_), None -> shown(model, state)
  }
}

/// Sends a change on a rule when the control slot is free. A busy slot says to
/// try again and sends nothing, so a live verdict is never queued behind
/// another request and started later than the owner confirmed.
fn change_rule(
  model: Model,
  state: project_screen.State,
  request: Option(job.RuleChange),
) -> Model {
  case model.view.control_request, model.view.daemon_host, request {
    Some(_), _, _ ->
      shown(
        model,
        project_screen.failed(
          state,
          "Another daemon request is running. Try again in a moment.",
        ),
      )
    None, Some(host), Some(sent) ->
      start(model, host, state, job.ChangeRule(sent))
    None, None, _ | None, Some(_), None -> shown(model, state)
  }
}

/// Sends a change of the project itself when the control slot is free. A busy slot
/// says to try again, and a text being written stays in its editor.
fn change_place(
  model: Model,
  state: project_screen.State,
  request: fn(String) -> job.PlaceChange,
) -> Model {
  case model.view.control_request, model.view.daemon_host, state.project {
    Some(_), _, _ ->
      shown(
        model,
        project_screen.failed(
          state,
          "Another daemon request is running. Try again in a moment.",
        ),
      )
    None, Some(host), Some(project) ->
      start(
        model,
        host,
        project_screen.failed(state, "Working..."),
        job.ChangePlace(request(project)),
      )
      |> tui_model.invalidate_frame
    None, None, _ | None, Some(_), None -> shown(model, state)
  }
}

/// The mode change a key sent, when the screen knows the project.
fn moded(
  state: project_screen.State,
  rule: String,
  mode: project_board.RuleMode,
) -> Option(job.RuleChange) {
  option.map(state.project, fn(project) {
    job.SetRuleMode(project:, rule:, mode:)
  })
}

/// The verdict run a key sent, when the screen knows the project.
fn measured(
  state: project_screen.State,
  rule: String,
  lane: project_board.Lane,
) -> Option(job.RuleChange) {
  option.map(state.project, fn(project) {
    job.RunVerdict(project:, rule:, lane:)
  })
}

/// The answer a key sent, in the daemon's terms, when the screen knows the
/// project.
fn answer(
  state: project_screen.State,
  ticket: String,
  seq: Int,
  text: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) {
    job.AnswerTicket(project:, ticket:, seq:, text:)
  })
}

/// The close a key sent, when the screen knows the project.
fn closing(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.CloseTicket(project:, ticket:) })
}

/// The label a key sent, when the screen knows the project.
fn judged(
  state: project_screen.State,
  trigger: String,
  judgement: project_board.Judgement,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) {
    job.LabelTrigger(project:, trigger:, judgement:)
  })
}

/// The retry a key sent, when the screen knows the project.
fn retry(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.RetryTicket(project:, ticket:) })
}

/// The re-run a key sent, when the screen knows the project.
fn rechecking(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.RecheckTicket(project:, ticket:) })
}

/// The publish a key sent, when the screen knows the project.
fn publishing(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.PublishTicket(project:, ticket:) })
}

/// The landing a key sent, when the screen knows the project.
fn landing(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.LandTicket(project:, ticket:) })
}

/// The stop a key sent, when the screen knows the project.
fn stopping(
  state: project_screen.State,
  ticket: String,
) -> Option(job.ProjectChange) {
  option.map(state.project, fn(project) { job.StopTicket(project:, ticket:) })
}

// --- replies -----------------------------------------------------------------

/// The state after an outcome. An outcome of another kind of job cannot reach
/// an open project screen, and leaves it as it was.
fn filed(
  state: project_screen.State,
  outcome: job.ControlOutcome,
  now_ms: Int,
  attached: String,
) -> project_screen.State {
  case outcome {
    job.ProjectArchivedHere(project) -> project_screen.put_away(state, project)
    job.ProjectPlaceLoaded(document, sessions) ->
      case project_place.decode(document) {
        Ok(fresh) ->
          project_screen.observed_place(
            state,
            fresh,
            list.map(sessions, known),
            attached,
          )
        Error(reason) -> project_screen.lost(state, reason)
      }
    job.ProjectTalkLoaded(document, before) ->
      case project_conversation.decode(document) {
        Ok(page) -> project_screen.observed_talk(state, page, before, now_ms)
        Error(reason) -> project_screen.lost(state, reason)
      }
    job.ProjectPosted(request, None) -> project_screen.posted(state, request)
    job.ProjectPosted(_, Some(job.ProjectRefusal(code, message))) ->
      project_screen.post_refused(state, code, message)
    job.ProjectPlaceChanged(change, Ok(reply)) ->
      place_filed(state, change, reply)
    job.ProjectPlaceChanged(_, Error(job.ProjectRefusal(code, message))) ->
      project_screen.place_refused(state, code, message)
    job.ProjectBoardLoaded(document) ->
      case project_board.decode_board(document) {
        Ok(fresh) -> project_screen.observe(state, fresh, now_ms)
        Error(reason) -> project_screen.failed(state, reason)
      }
    job.ProjectTicketLoaded(document) ->
      case project_board.decode_detail(document) {
        Ok(detail) -> project_screen.observed_ticket(state, detail)
        Error(reason) -> project_screen.failed(state, reason)
      }
    job.ProjectLabelsLoaded(document) ->
      case project_board.decode_labels(document) {
        Ok(found) -> project_screen.observed_labels(state, found)
        Error(reason) -> project_screen.failed(state, reason)
      }
    job.ProjectChanged(job.LabelTrigger(..), None) ->
      project_screen.labelled(state)
    job.ProjectChanged(job.LabelTrigger(..), Some(code)) ->
      project_screen.failed(
        state,
        "The daemon refused the label (" <> code <> ").",
      )
    job.ProjectRuled(job.SetRuleMode(rule:, mode:, ..), Ok(_)) ->
      project_screen.settled(
        state,
        "Rule " <> rule <> " is now " <> project_board.mode_word(mode) <> ".",
      )
    job.ProjectRuled(job.RunVerdict(rule:, lane:, ..), Ok(reply)) ->
      project_screen.settled(
        state,
        project_board.verdict_reply_words(lane, rule, reply),
      )

    // The daemon's sentence is shown as sent. Which of the three reasons keeps
    // a rule out of `auto` is its to say, and the client adds nothing to it.
    job.ProjectRuled(_, Error(sentence)) ->
      project_screen.failed(state, sentence)
    job.ProjectChanged(job.AnswerTicket(..), None) ->
      project_screen.answered(state)
    job.ProjectChanged(job.AnswerTicket(..), Some(code)) ->
      project_screen.answer_refused(state, code)
    job.ProjectChanged(job.CloseTicket(..), None) ->
      project_screen.failed(state, "Ticket closed.")
    job.ProjectChanged(job.CloseTicket(..), Some(code)) ->
      project_screen.failed(
        state,
        "The daemon refused the close (" <> code <> ").",
      )
    job.ProjectChanged(job.RetryTicket(..), None) ->
      project_screen.requested(state, "A new worker was asked for.")
    job.ProjectChanged(job.RecheckTicket(..), None) ->
      project_screen.requested(state, "The check will run again.")
    job.ProjectChanged(job.PublishTicket(..), None) ->
      project_screen.published(state)
    job.ProjectChanged(job.SettleReply(ruling:, ..), None) ->
      project_screen.requested(state, project_held.ruled_words(ruling))
    job.ProjectChanged(job.LandTicket(..), None) ->
      project_screen.requested(
        state,
        "The work is on a branch of your repository; the ticket names it.",
      )
    job.ProjectChanged(job.StopTicket(..), None) ->
      project_screen.requested(state, "Ticket stopped.")

    // The daemon's own sentence says why it refused, and the screen shows it
    // as sent.
    job.ProjectChanged(job.RetryTicket(..), Some(sentence))
    | job.ProjectChanged(job.RecheckTicket(..), Some(sentence))
    | job.ProjectChanged(job.PublishTicket(..), Some(sentence))
    | job.ProjectChanged(job.LandTicket(..), Some(sentence))
    | job.ProjectChanged(job.SettleReply(..), Some(sentence))
    | job.ProjectChanged(job.StopTicket(..), Some(sentence)) ->
      project_screen.failed(state, sentence)
    job.PageLoaded(..)
    | job.SessionDeleted(..)
    | job.SessionArchived(..)
    | job.SessionRestored(..)
    | job.SessionRenamed(..)
    | job.PeerWorkspaceLoaded(..)
    | job.PeerSessionsLoaded(..)
    | job.PeerInspectionLoaded(..)
    | job.PeerOperationCompleted(..)
    | job.AccessListed(..)
    | job.MembershipsListed(..)
    | job.AccessChanged(..)
    | job.AskAnswered(..)
    | job.WaitingLoaded(..) -> state
  }
}

/// Files an accepted change. The changes of membership reply with two ids, and
/// the rest with the project's record.
fn place_filed(
  state: project_screen.State,
  change: job.PlaceChange,
  reply: json.JsonValue,
) -> project_screen.State {
  let words = change_words(change)

  // A record in the reply is shown as it is. A membership replies with two ids,
  // which are enough to show the change until the record is read again.
  case change {
    job.AddMember(session:, ..) ->
      project_screen.session_added(state, session, words)
    job.RemoveMember(session:, ..) ->
      project_screen.session_removed(state, session, words)
    job.WriteText(field:, text:, ..) ->
      case project_place.decode(reply) {
        Ok(fresh) -> project_screen.text_saved(state, fresh, field, text, words)
        Error(reason) -> project_screen.failed(state, reason)
      }
    job.ArchivePlace(..) | job.RestorePlace(..) ->
      case project_place.decode(reply) {
        Ok(fresh) -> project_screen.place_changed(state, fresh, words)
        Error(reason) -> project_screen.failed(state, reason)
      }
  }
}

/// What an accepted change says, with what it does not do where a person could
/// expect it to.
fn change_words(change: job.PlaceChange) -> String {
  case change {
    job.WriteText(field: project_place.Instructions, ..) ->
      "Saved. Sessions that have already started keep the instructions they have."
    job.WriteText(field:, ..) -> project_place.label(field) <> " saved."
    job.AddMember(..) -> "The session is in this project now."
    job.RemoveMember(..) ->
      "The session is out of this project. Nothing in it was changed."
    job.ArchivePlace(..) -> "The project is archived. R restores it."
    job.RestorePlace(..) -> "The project is back."
  }
}

/// A session of the catalogue as the project's page lists it: its name and the
/// first line it was asked, when there is one.
fn known(session: control_protocol.Session) -> project_details.Known {
  // A session that was never asked anything has only its name.
  let title = case session.subtitle {
    Some(asked) -> session.name <> " · " <> asked
    None -> session.name
  }

  project_details.Known(
    session: session.session_id,
    title: text_hygiene.single_line(title),
    project: session.project,
    created_ms: session.created_at,
  )
}

/// Shows the screen and repaints. The conversation scrolls by rows, so it is told
/// the size it is drawn at.
fn shown(model: Model, state: project_screen.State) -> Model {
  let screen = geometry.rect_new(0, 0, model.view.width, model.view.height)
  let state = project_screen.resized(state, screen)

  Model(..model, view: view_set.overlay(model.view, ProjectScreen(state)))
  |> tui_model.invalidate_frame
}

/// Keeps the screen as the poll left it, without a repaint: only its rest
/// changed.
fn held(model: Model, state: project_screen.State) -> Model {
  Model(..model, view: view_set.overlay(model.view, ProjectScreen(state)))
}
