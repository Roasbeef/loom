//// Daemon control: opening, creating, renaming, archiving and deleting
//// catalogue sessions, inspecting and mutating exact peer links, and
//// reattaching after a lost connection.
////
//// These requests go to the daemon's control socket rather than a session
//// channel, and each runs in a background job so the terminal never
//// waits on the daemon. At most one catalogue request runs at a time; a
//// second is refused with a transcript line rather than queued.
////
//// This module decides which request to make and what its outcome means.
//// It describes each request as a `job.Spec` and queues its start with a
//// key (`tui_model.start_job`); `tui/job_runner` runs it after the step.
//// The runtime admits each reply into the slot that names its key, and
//// the tick takes it from there through `drain_control`, `drain_reconnect`,
//// `drain_activity` and `drain_configuration`, which are also what a test
//// drives directly after handing the slot a reply with `runtime.hold`. An
//// opened session comes back as an attachment candidate instead, through
//// `tui/attachment`.
////
//// ## Flow
////
//// `load_catalogue` → `start_control` → `drain_control` → `apply_control_reply` → `staged` → `finish_control`
////
//// 1. An operator action calls a `begin_*` or `load_*` function (`load_catalogue`,
////    `begin_rename`, `begin_removal`, `begin_peer_link`, `begin_access_request`).
////    It refuses a second request while the one control slot is busy, then
////    `start_control` queues a `job.Control` with `tui_model.start_job` and
////    parks a `ControlRequest` on the view.
//// 2. The runtime puts the reply in that slot, and the tick calls `drain_control`,
////    which takes it with `job.take`.
//// 3. `apply_control_reply` maps every weft outcome (completed, failed, crashed,
////    abandoned, relay lost) to either a stored result or an error line;
////    `staged` keeps the result on the slot until the relay reports it is done.
//// 4. On `weft.AllDelivered`, `finish_control` applies the outcome: a catalogue
////    page opens the selector, a rename or removal updates the catalogue
////    (`catalogue_removed`), peer and access replies go to `finish_peer_workspace`,
////    `finish_peer_inspection`, `finish_access_listing` and `finish_access_change`.
//// 5. `begin_open` is the other half: it starts an attach job and an attachment
////    candidate, and `tui/attachment` finishes it.
//// 6. Three more slots follow the same shape: `drain_reconnect` (after a lost
////    connection), `drain_configuration` (`create_session`) and `drain_activity`
////    (`service_activity`).

import core/agency_limits
import core/json
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import session_view/attempt
import session_view/shared_set
import tui/access_overlay
import tui/agents
import tui/ask_control
import tui/attachment
import tui/daemon/protocol as control_protocol
import tui/inbound
import tui/job.{
  AccessChanged, AccessListed, MembershipsListed, PageLoaded,
  PeerInspectionLoaded, PeerOperationCompleted, PeerSessionsLoaded,
  PeerWorkspaceLoaded, SessionArchived, SessionDeleted, SessionRenamed,
  SessionRestored,
}
import tui/model.{
  type Model, AccessManager, ActivityAsking, ActivityDue, ActivityResting,
  AgentInspector, ApprovalInspector, ControlRequest, DaemonSelector,
  EvolutionReview, GoalInspector, MemoryOverview, Model, ModelSelector,
  NoOverlay, PeerLinkManager, ProjectScreen, ProposalReview, ReconnectAttempting,
  ReconnectIdle, ReconnectSpent, View, Waiting,
} as tui_model
import tui/peer_links
import tui/placement
import tui/project_control
import tui/recording
import tui/session_selector
import tui/view_set
import tui/waiting_control
import tui/workspace
import weft

/// Takes the relaunch's next reply, if the runtime has admitted one, and
/// applies it.
///
/// A success reattaches the same session through the shipped open path, which
/// is what gives the operator a working channel again; the transcript it
/// already had is merged rather than replaced. A failure is terminal: the
/// attempt is marked spent and the reason is written to the transcript, so a
/// relaunch that cannot succeed is reported once instead of being retried.
/// Every `weft.Pulled` variant is named rather than swept up, because each is a
/// different fact about the attempt and a catch-all would hide a new one.
///
/// Only replies to the attempt in the slot reach it: the runtime admits a
/// reply only when its key is the slot's, so this compares nothing.
///
/// ## Examples
///
/// ```gleam
/// // session_control.drain_reconnect(runtime.hold(model, arrival))
/// ```
@internal
pub fn drain_reconnect(model: Model) -> Model {
  case model.view.reconnect {
    ReconnectIdle | ReconnectSpent -> model
    ReconnectAttempting(job: awaiting) ->
      case job.take(awaiting) {
        #(_, Error(Nil)) -> model
        #(awaiting, Ok(reply)) ->
          apply_reconnect_reply(
            Model(
              ..model,
              view: view_set.reconnect(
                model.view,
                ReconnectAttempting(awaiting),
              ),
            ),
            reply,
          )
      }
  }
}

/// Applies reconnect daemon outcome to model and initiates reattach.
fn apply_reconnect_reply(
  model: Model,
  reply: job.ReconnectReply(job.Daemon),
) -> Model {
  case reply {
    weft.NotYet -> model

    // The connection of the daemon that died stays in the runtime's table,
    // as it stayed unclosed on the model before control keys. It is one
    // entry per daemon death, and the reconnect is offered once per death.
    weft.PulledOutcome(weft.Completed(value: host, ..)) -> {
      let model =
        Model(..model, view: view_set.reconnect(model.view, ReconnectSpent))
      let model = tui_model.adopt_daemon(model, host)
      reattach_after_reconnect(model)
    }
    weft.PulledOutcome(weft.Failed(error:, ..)) ->
      reconnect_failed(model, error)
    weft.PulledOutcome(weft.Crashed(reason:, ..))
    | weft.PulledOutcome(weft.DrainProofLost(reason:, ..)) ->
      reconnect_failed(model, string.inspect(reason))
    weft.PulledOutcome(weft.Abandoned(..))
    | weft.PulledOutcome(weft.NeverStarted(..))
    | weft.PulledOutcome(weft.CancellationUnconfirmed(..)) ->
      reconnect_failed(model, "the daemon relaunch did not complete")
    weft.RunLost(reason) -> reconnect_failed(model, string.inspect(reason))
    weft.AllDelivered ->
      reconnect_failed(model, "the daemon relaunch ended without an outcome")
  }
}

/// Reattaches to previous session after successful daemon reconnect.
fn reattach_after_reconnect(model: Model) -> Model {
  case model.shared.session {
    "" ->
      Model(
        ..model,
        shared: shared_set.notice(
          model.shared,
          "daemon reconnected; no session was attached",
        ),
      )
    session ->
      tui_model.append_system(
        begin_open(
          Model(
            ..model,
            shared: shared_set.notice(
              model.shared,
              "reattaching to " <> session,
            ),
          ),
          session,
        ),
        "daemon restarted; reattaching to " <> session,
      )
  }
}

// The terminal failure of one reconnect. The attempt is spent either way, so
// the operator gets the reason and the standing Disconnected advice rather
// than a loop; `/sessions` remains the explicit way back.
fn reconnect_failed(model: Model, reason: String) -> Model {
  tui_model.append_error(
    Model(..model, view: view_set.reconnect(model.view, ReconnectSpent)),
    "reconnect failed: " <> reason <> "; press /sessions to reconnect",
  )
}

// One deadline covers the whole attachment: the control open or create, the
// socket handshake and the initial cut.
const attach_timeout_ms = 90_000

/// Opens a catalogue session through daemon control as a recorded
/// attachment candidate, after cancelling any unsent frame for the old target.
@internal
pub fn begin_open(model: Model, session: String) -> Model {
  let model =
    inbound.cancel_pending(model, "target change from " <> model.shared.session)

  // Check whether candidate is busy and daemon host is connected.
  case attachment.busy(model.view.candidate), model.view.daemon_host {
    True, _ ->
      tui_model.append_error(model, "a session switch is already in progress")
    False, None ->
      tui_model.append_error(model, "daemon control is disconnected")
    False, Some(host) -> {
      let #(model, key) =
        tui_model.start_job(
          model,
          job.Attach(job.OpenSession(host.control, session), attach_timeout_ms),
        )
      Model(
        shared: shared_set.notice(model.shared, "opening session " <> session),
        view: model.view
          |> view_set.overlay(NoOverlay)
          |> view_set.next_attempt(model.view.next_attempt + 1)
          |> view_set.candidate(attachment.opening(
            key,
            recording.trace(
              model.shared.recorder,
              attempt.Id(model.view.next_attempt),
            ),
          )),
      )
    }
  }
}

/// Opens a session the operator chose, by picker or by `--session` at launch,
/// and owes them a line when the launch named a model profile.
///
/// A profile applies only when a session is created, so a launch that names one
/// and opens an existing session would otherwise ignore the flag without a word.
/// The line cannot be written now: adopting the attach replaces the transcript
/// with the opened session's, so it waits in `View.launch_note` for
/// `interaction.candidate_outcome` to write it after that cut. It is owed only
/// when the attach actually started, which is when `next_attempt` advanced, and
/// only here: a reconnect reattaches through `begin_open` and must not repeat
/// it, and creating a session uses the profile instead of keeping one.
///
/// ## Examples
///
/// ```gleam
/// // session_control.open_chosen(model, "01a11401")
/// ```
@internal
pub fn open_chosen(model: Model, session: String) -> Model {
  let opened = begin_open(model, session)

  // Check whether session attempt changed.
  case opened.view.next_attempt == model.view.next_attempt {
    True -> opened
    False ->
      Model(
        ..opened,
        view: view_set.launch_note(opened.view, kept_profile_line(model)),
      )
  }
}

/// Paging observes only authorized metadata in the requested revision.
@internal
pub fn load_catalogue(
  model: Model,
  after: String,
  revision: Option(Int),
) -> Model {
  load_catalogue_collection(model, after, revision, session_selector.Active)
}

/// Collection belongs to the request, so a late page cannot be relabelled by
/// a key pressed while its one bounded control job is still outstanding.
@internal
pub fn load_catalogue_collection(
  model: Model,
  after: String,
  revision: Option(Int),
  collection: session_selector.Collection,
) -> Model {
  // Choose active or archived list command.
  let command = case collection {
    session_selector.Active -> control_protocol.ListSessions(after, revision)
    session_selector.Archived ->
      control_protocol.ListArchivedSessions(after, revision)
  }

  // Verify control socket availability before dispatching list.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "a catalogue page is already loading")
    None, None ->
      tui_model.append_error(model, "daemon control is disconnected")
    None, Some(host) -> {
      let model =
        start_control(
          model,
          host,
          job.LoadPage(
            command,
            collection,
            model.shared.session,
            model.view.workspace.path,
          ),
        )
      Model(
        ..model,
        shared: shared_set.notice(
          model.shared,
          "loading authorized session metadata",
        ),
      )
    }
  }
}

/// Starts a control job in the picker slot.
fn start_control(
  model: Model,
  host: job.Daemon,
  request: job.ControlJob,
) -> Model {
  let #(model, key) =
    tui_model.start_job(model, job.Control(host.control, request))
  Model(
    ..model,
    view: view_set.control_request(
      model.view,
      Some(ControlRequest(job.awaiting(key), None)),
    ),
  )
}

/// A rename shares the picker's one control job slot with paging, so a
/// rename while a page is in flight is refused rather than queued behind it.
/// The reply owns the displayed name. A timeout leaves the outcome unknown
/// and never causes the metadata mutation to be sent a second time.
@internal
pub fn begin_rename(model: Model, session: String, name: String) -> Model {
  // Verify control channel is free before dispatching rename.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "a catalogue action is already running")
    None, None ->
      tui_model.append_error(model, "daemon control is disconnected")
    None, Some(host) -> {
      let model = start_control(model, host, job.Rename(session, name))
      Model(
        ..model,
        shared: shared_set.notice(model.shared, "renaming session"),
      )
    }
  }
}

/// Permanently deletes a catalogue session through daemon control.
@internal
pub fn begin_delete(model: Model, session: String) -> Model {
  begin_removal(model, session, job.PermanentlyDelete)
}

/// Starts one archive or delete request against daemon control. Only one
/// catalogue request runs at a time; a second is refused with a transcript
/// error rather than queued.
@internal
pub fn begin_removal(
  model: Model,
  session: String,
  removal: job.Removal,
) -> Model {
  // Verify control channel is free before dispatching removal.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "a catalogue request is already running")
    None, None ->
      tui_model.append_error(model, "daemon control is disconnected")
    None, Some(host) -> {
      let model = start_control(model, host, job.Remove(session, removal))
      Model(
        ..model,
        shared: shared_set.notice(model.shared, case removal {
          job.Archive -> "stopping and archiving session " <> session
          job.Restore -> "restoring session " <> session
          job.PermanentlyDelete ->
            "stopping and permanently deleting session " <> session
        }),
      )
    }
  }
}

/// Takes the control job's next reply, if the runtime has admitted one,
/// and applies it.
///
/// The outcome is staged on the slot and applied only at the relay's
/// `AllDelivered`, which is what proves the worker is gone. Only replies to
/// the job in the slot reach it: the runtime admits a reply only when its
/// key is the slot's, so this compares nothing.
///
/// ## Examples
///
/// ```gleam
/// // session_control.drain_control(runtime.hold(model, arrival))
/// ```
@internal
pub fn drain_control(model: Model) -> Model {
  case model.view.control_request {
    None -> model
    Some(run) ->
      case job.take(run.job) {
        #(_, Error(Nil)) -> model
        #(awaiting, Ok(reply)) ->
          apply_control_reply(
            model,
            ControlRequest(..run, job: awaiting),
            reply,
          )
      }
  }
}

/// Stages incoming control reply on model.
fn apply_control_reply(
  model: Model,
  run: tui_model.ControlRequest,
  reply: job.ControlReply,
) -> Model {
  case reply {
    weft.NotYet ->
      Model(..model, view: view_set.control_request(model.view, Some(run)))
    weft.PulledOutcome(weft.Completed(value:, ..)) ->
      staged(model, run, Ok(value))
    weft.PulledOutcome(weft.Failed(error:, ..)) ->
      staged(model, run, Error(error))
    weft.PulledOutcome(weft.Crashed(reason:, ..))
    | weft.PulledOutcome(weft.DrainProofLost(reason:, ..)) ->
      staged(model, run, Error(string.inspect(reason)))
    weft.PulledOutcome(weft.Abandoned(..))
    | weft.PulledOutcome(weft.NeverStarted(..))
    | weft.PulledOutcome(weft.CancellationUnconfirmed(..)) ->
      staged(model, run, Error("control request did not complete"))

    // The overlay that asked holds a mark for what is on its way, so it has to
    // hear that nothing will come.
    weft.RunLost(reason) ->
      finish_control_failure(
        Model(..model, view: view_set.control_request(model.view, None)),
        string.inspect(reason),
      )
    weft.AllDelivered ->
      finish_control(
        Model(..model, view: view_set.control_request(model.view, None)),
        run.result,
      )
  }
}

/// Retains control outcome on the request slot until relay settles.
fn staged(
  model: Model,
  run: tui_model.ControlRequest,
  result: Result(job.ControlOutcome, String),
) -> Model {
  Model(
    ..model,
    view: view_set.control_request(
      model.view,
      Some(ControlRequest(..run, result: Some(result))),
    ),
  )
}

/// Applies settled control job outcome to the model.
fn finish_control(model: Model, result) {
  // Match control result variant.
  case result {
    Some(Ok(PageLoaded(page, selected, collection, projects))) -> {
      let selector =
        session_selector.new(
          session_selector.prioritize(page, model.view.workspace.path),
          selected,
        )

      // A new page of the same collection is the same view to the operator,
      // so it keeps their filter and the last activity answers. A switch of
      // collection starts over: the archive has no resident rows.
      let selector =
        session_selector.with_projects(
          session_selector.State(..selector, collection:),
          projects,
        )

      // Ctrl+K asked for the list before it existed, so the query opens now.
      let selector = case model.view.picker_entry {
        session_selector.Finding -> session_selector.search(selector)
        session_selector.Listing -> selector
      }

      // Carry over previous selector state if same collection.
      let selector = case model.view.overlay {
        DaemonSelector(previous) if previous.collection == collection ->
          session_selector.carry(previous, selector)
        _ -> selector
      }

      Model(
        shared: shared_set.notice(model.shared, case collection {
          session_selector.Active ->
            "Enter opens · d archives · a shows archived sessions"
          session_selector.Archived ->
            "Enter restores · d permanently deletes · a shows active sessions"
        }),
        view: model.view
          |> view_set.overlay(DaemonSelector(selector))
          |> view_set.picker_entry(session_selector.Listing)
          |> view_set.activity_poll(case model.view.activity_poll {
            ActivityAsking(..) -> model.view.activity_poll
            ActivityDue | ActivityResting(..) -> ActivityDue
          }),
      )
      |> tui_model.invalidate_frame
    }

    Some(Ok(SessionRenamed(row))) ->
      Model(
        shared: model.shared
          |> shared_set.session_label(
            case row.session_id == model.shared.session {
              True -> Some(#(row.session_id, row.name))
              False -> model.shared.session_label
            },
          )
          |> shared_set.notice("renamed session to " <> row.name),
        view: view_set.overlay(model.view, case model.view.overlay {
          DaemonSelector(selector) ->
            DaemonSelector(session_selector.renamed(selector, row))
          NoOverlay
          | ModelSelector(_)
          | AgentInspector(_)
          | GoalInspector(_)
          | ApprovalInspector(_)
          | PeerLinkManager(_)
          | ProposalReview(_)
          | EvolutionReview(_)
          | MemoryOverview(_)
          | ProjectScreen(_)
          | Waiting(_)
          | AccessManager(_) -> model.view.overlay
        }),
      )
      |> tui_model.invalidate_frame

    // The row is dropped from the page already on screen rather than by
    // re-listing: the reply proves this identity is gone, and a fresh page
    // would move every other row under the operator's cursor.
    Some(Ok(PeerWorkspaceLoaded(page, document))) ->
      finish_peer_workspace(model, page, document)
    Some(Ok(PeerSessionsLoaded(page))) -> finish_peer_sessions(model, page)
    Some(Ok(PeerInspectionLoaded(document, after))) ->
      finish_peer_inspection(model, document, after)
    Some(Ok(PeerOperationCompleted(document))) ->
      finish_peer_operation(model, document)
    Some(Ok(AccessListed(document, after))) ->
      finish_access_listing(model, document, after)
    Some(Ok(MembershipsListed(document, principal, after))) ->
      finish_memberships(model, document, principal, after)
    Some(Ok(AccessChanged(document))) -> finish_access_change(model, document)
    Some(Ok(job.ProjectBoardLoaded(..) as outcome))
    | Some(Ok(job.ProjectTicketLoaded(..) as outcome))
    | Some(Ok(job.ProjectLabelsLoaded(..) as outcome))
    | Some(Ok(job.ProjectChanged(..) as outcome))
    | Some(Ok(job.ProjectRuled(..) as outcome))
    | Some(Ok(job.ProjectArchivedHere(..) as outcome))
    | Some(Ok(job.ProjectPlaceLoaded(..) as outcome))
    | Some(Ok(job.ProjectTalkLoaded(..) as outcome))
    | Some(Ok(job.ProjectPlaceChanged(..) as outcome))
    | Some(Ok(job.ProjectPosted(..) as outcome)) ->
      project_control.finish(model, outcome)
    Some(Ok(job.WaitingLoaded(report))) ->
      waiting_control.observed(model, report)
    Some(Ok(job.AskAnswered(session:, ask:, delivery:))) ->
      ask_control.answered(model, session, ask, delivery)
    Some(Ok(SessionDeleted(id))) ->
      catalogue_removed(model, id, "deleted session ")
    Some(Ok(SessionArchived(id))) ->
      catalogue_removed(model, id, "archived session ")
    Some(Ok(SessionRestored(id))) ->
      catalogue_removed(model, id, "restored session ")
    Some(Error(reason)) -> finish_control_failure(model, reason)
    None ->
      tui_model.append_error(model, "control job ended without an outcome")
  }
}

/// Removes session from active selector overlay and emits notice.
fn catalogue_removed(model: Model, id: String, description: String) -> Model {
  Model(
    shared: shared_set.notice(model.shared, description <> id),
    view: view_set.overlay(model.view, case model.view.overlay {
      DaemonSelector(selector) ->
        DaemonSelector(session_selector.without(selector, id))
      NoOverlay
      | ModelSelector(_)
      | AgentInspector(_)
      | GoalInspector(_)
      | ApprovalInspector(_)
      | PeerLinkManager(_)
      | ProposalReview(_)
      | EvolutionReview(_)
      | MemoryOverview(_)
      | ProjectScreen(_)
      | Waiting(_)
      | AccessManager(_) -> model.view.overlay
    }),
  )
  |> tui_model.invalidate_frame
}

/// Creates a new daemon session from the local launch options, resolving
/// the session configuration before any creation key is retained.
///
/// Resolving the configuration reads the file system, so a terminal with
/// local launch options starts a `job.Configure` job and continues in
/// `drain_configuration` when the tick takes its reply. A terminal with no
/// local options has nothing to resolve and creates at once with no
/// configuration, as it always did.
@internal
pub fn create_session(model: Model) -> Model {
  create_session_with_limits(model, agency_limits.empty)
}

/// Starts a session creation carrying optional per-session subagent limits.
///
/// ## Examples
///
/// ```gleam
/// // session_control.create_session_with_limits(model, agency_limits.empty)
/// ```
@internal
pub fn create_session_with_limits(
  model: Model,
  agency: agency_limits.AgencyLimits,
) -> Model {
  creating(model, agency, None)
}

/// Starts a session creation in a project, so that the session's first prompt has
/// the project's instructions (protocol-change/138).
///
/// ## Examples
///
/// ```gleam
/// // session_control.create_member(model, "p-1a2b3c")
/// ```
@internal
pub fn create_member(model: Model, project: String) -> Model {
  creating(model, agency_limits.empty, Some(project))
}

/// Resolves the configuration of a session creation and goes on to it.
fn creating(
  model: Model,
  agency: agency_limits.AgencyLimits,
  project: Option(String),
) -> Model {
  // Resolve local paths before retaining a creation key: a local failure sent
  // nothing and must leave the operator free to correct the invocation.
  //
  // Resolution runs per attempt, so a retained key retried after a lost reply
  // carries whatever `<state-root>/loom.toml` says at that moment, and
  // `reserve_creation` answers `Conflict` if the answer changed. That is
  // accepted rather than cached: the file would have to appear inside a single
  // lost-reply window, and the operator sees a named conflict, not a session
  // created under a catalogue they did not ask for.
  case model.view.local_options, model.view.configuring {
    None, _ -> create_session_configured(model, "", agency, project)

    // A second press while the first resolution runs adds nothing: the
    // first creation continues when its configuration arrives.
    Some(_), Some(_) -> model
    Some(options), None -> {
      let #(model, key) = tui_model.start_job(model, job.Configure(options))
      Model(
        ..model,
        view: View(
          ..model.view,
          configuring: Some(job.awaiting(key)),
          pending_agency: agency,
          pending_project: project,
        ),
      )
    }
  }
}

/// Takes the configuration job's reply, if the runtime has admitted one,
/// and continues the session creation that asked for it.
///
/// A resolved configuration goes on to `create_session_configured`, which
/// makes every check and change the creation made when it resolved the
/// configuration inside the step: it cancels the pending submission,
/// refuses while a creation key is retained, control is disconnected or
/// another attachment is starting, and otherwise retains the key and starts
/// the attachment. A failure is written to the transcript, as it was, and
/// nothing else changes. The slot is cleared by the first outcome, so the
/// relay's `AllDelivered` that follows finds no slot naming its key and the
/// runtime drops it.
///
/// ## Examples
///
/// ```gleam
/// // session_control.drain_configuration(runtime.hold(model, arrival))
/// ```
@internal
pub fn drain_configuration(model: Model) -> Model {
  case model.view.configuring {
    None -> model
    Some(awaiting) ->
      case job.take(awaiting) {
        #(_, Error(Nil)) -> model
        #(awaiting, Ok(reply)) ->
          apply_configuration_reply(
            Model(
              ..model,
              view: view_set.configuring(model.view, Some(awaiting)),
            ),
            reply,
          )
      }
  }
}

/// Handles configuration job completion and triggers session creation.
fn apply_configuration_reply(
  model: Model,
  reply: job.ConfigurationReply,
) -> Model {
  let agency = model.view.pending_agency
  let project = model.view.pending_project
  let finished =
    Model(
      ..model,
      view: View(..model.view, pending_project: None)
        |> view_set.configuring(None)
        |> view_set.pending_agency(agency_limits.empty),
    )

  // Check configuration reply status.
  case reply {
    weft.NotYet -> model

    // The key press that asked for this painted the picker still open, and
    // the tick repaints only when the frame revision moves, so the closed
    // picker and the creation notice need an invalidation of their own. The
    // failure arms below get theirs from `append_error`.
    weft.PulledOutcome(weft.Completed(value: config, ..)) ->
      create_session_configured(finished, config, agency, project)
      |> tui_model.invalidate_frame
    weft.PulledOutcome(weft.Failed(error:, ..)) ->
      tui_model.append_error(finished, error)
    weft.PulledOutcome(weft.Crashed(reason:, ..))
    | weft.PulledOutcome(weft.DrainProofLost(reason:, ..)) ->
      tui_model.append_error(finished, string.inspect(reason))
    weft.PulledOutcome(weft.Abandoned(..))
    | weft.PulledOutcome(weft.NeverStarted(..))
    | weft.PulledOutcome(weft.CancellationUnconfirmed(..)) ->
      tui_model.append_error(
        finished,
        "resolving the session configuration did not complete",
      )
    weft.RunLost(reason) ->
      tui_model.append_error(finished, string.inspect(reason))
    weft.AllDelivered ->
      tui_model.append_error(
        finished,
        "the configuration job ended without an outcome",
      )
  }
}

/// The line that says the launch's model profile is ignored because the session
/// it opens already exists and keeps the profile it was created with. The
/// profile only applies at creation, so without the line the flag would be
/// silently ignored. A launch with no `--model-profile` has nothing to say.
///
/// ## Examples
///
/// ```gleam
/// // session_control.kept_profile_line(model)
/// ```
@internal
pub fn kept_profile_line(model: Model) -> Option(String) {
  case chosen_profile(model) {
    "" -> None
    name ->
      Some(
        "--model-profile "
        <> name
        <> " applies to new sessions; this session keeps the profile it was created with",
      )
  }
}

// The model profile the launch asked for, which only a local launch has:
// `--model-profile` is one of its options, and a terminal attached to a remote
// session has none. Empty means the configuration's default roles.
fn chosen_profile(model: Model) -> String {
  case model.view.local_options {
    Some(options) -> options.profile
    None -> ""
  }
}

// Where the launch asked new sessions to be created. Like the profile, only a
// local launch has one, and it applies to every creation this terminal makes,
// so a terminal started with `--executor` or `--pool` keeps creating there until
// it exits. Without local options a session is created on this host.
fn chosen_placement(model: Model) -> placement.Placement {
  case model.view.local_options {
    Some(options) -> options.placement
    None -> placement.OnThisHost
  }
}

// A refused creation writes its reason to the transcript and closes the picker
// that asked for it. The picker is drawn over the transcript, so a refusal
// written under an open picker is invisible until the person dismisses it, and
// a second `n` then looks like it did nothing. Closing it shows the reason on
// every press, as the accepted path closes it to show the creation notice.
fn refuse_creation(model: Model, reason: String) -> Model {
  Model(..model, view: view_set.overlay(model.view, NoOverlay))
  |> tui_model.append_error(reason)
}

/// Initiates session creation with parsed configuration.
fn create_session_configured(
  model: Model,
  config: String,
  agency: agency_limits.AgencyLimits,
  project: Option(String),
) -> Model {
  let model =
    inbound.cancel_pending(model, "target change from " <> model.shared.session)

  // Verify creation precondition states.
  case
    model.view.creation_key,
    model.view.daemon_host,
    attachment.busy(model.view.candidate)
  {
    // An earlier creation never reported its outcome. The key names it for
    // the daemon's reconciliation and means nothing to a reader, so the
    // line says what to do and leaves the key out.
    Some(_), _, _ ->
      refuse_creation(
        model,
        "the previous session creation did not finish; reopen /sessions",
      )
    None, None, _ -> refuse_creation(model, "daemon control is disconnected")
    None, Some(_), True ->
      refuse_creation(model, "a session switch is already in progress")
    None, Some(host), False -> {
      // The terminal's identity and the wall-clock reading make the key
      // unique across terminals and restarts, and `next_id` across
      // attempts within one terminal. Both are read before the step, so
      // building the key reads no clock and no process identity.
      let key =
        "tui-"
        <> model.view.terminal
        <> "-"
        <> int.to_string(model.view.wall_ms)
        <> "-"
        <> int.to_string(model.shared.next_id)

      // The workspace is the launch's directory unless the launch named an
      // executor or a pool, whose registered name goes to the daemon exactly as
      // typed.
      let #(target, name, executor, pool, worktree) = case
        chosen_placement(model)
      {
        placement.OnExecutor(executor:, workspace: registered) -> #(
          registered,
          workspace.session_name(workspace.Context(registered, None)),
          executor,
          "",
          None,
        )
        placement.InPool(pool:, workspace: registered) -> #(
          registered,
          workspace.session_name(workspace.Context(registered, None)),
          "",
          pool,
          None,
        )
        placement.OnThisHost -> #(
          model.view.workspace.path,
          workspace.session_name(model.view.workspace),
          "",
          "",
          None,
        )
        placement.InWorktree(base:) -> #(
          model.view.workspace.path,
          workspace.session_name(model.view.workspace),
          "",
          "",
          Some(base),
        )
      }

      let route =
        job.CreateSession(
          host.control,
          key,
          target,
          name,
          config,
          chosen_profile(model),
          executor,
          pool,
          agency,
          worktree,
          project,
        )
      let #(model, job_key) =
        tui_model.start_job(model, job.Attach(route, attach_timeout_ms))
      Model(
        shared: model.shared
          |> shared_set.next_id(model.shared.next_id + 1)
          |> shared_set.notice("creating a new session"),
        view: View(
          ..{
            model.view
            |> view_set.overlay(NoOverlay)
            |> view_set.next_attempt(model.view.next_attempt + 1)
            |> view_set.candidate(attachment.opening(
              job_key,
              recording.trace(
                model.shared.recorder,
                attempt.Id(model.view.next_attempt),
              ),
            ))
          },
          creation_key: Some(key),
        ),
      )
    }
  }
}

/// Returns the value that follows `flag` in a launch argument list.
@internal
pub fn flag_value(
  arguments: List(String),
  flag: String,
) -> Result(String, Nil) {
  case arguments {
    [] | [_] -> Error(Nil)
    [name, value, ..rest] ->
      case name == flag {
        True -> Ok(value)
        False -> flag_value([value, ..rest], flag)
      }
  }
}

/// Applies one peer-manager key without changing the attached conversation.
///
/// ## Examples
///
/// ```gleam
/// // session_control.update_peer_link_manager(key, model, state)
/// ```
pub fn update_peer_link_manager(key, model, state) {
  case peer_links.update(key, state) {
    peer_links.Continue(next) ->
      Model(..model, view: view_set.overlay(model.view, PeerLinkManager(next)))
      |> tui_model.invalidate_frame
    peer_links.Close ->
      Model(
        shared: shared_set.notice(
          model.shared,
          "peer links closed; composer draft retained",
        ),
        view: view_set.overlay(model.view, case state.return_to {
          peer_links.Conversation -> NoOverlay
          peer_links.Agents(inspector) -> AgentInspector(inspector)
          peer_links.Sessions(selector) -> DaemonSelector(selector)
        }),
      )
      |> tui_model.invalidate_frame
    peer_links.Inspect(session, strand) ->
      begin_peer_inspection(model, session, strand, None)
    peer_links.NextPage(cursor) ->
      begin_peer_inspection(
        model,
        state.source_session,
        state.source_strand,
        Some(cursor),
      )
    peer_links.NextSessions(cursor, revision) ->
      begin_peer_sessions(model, cursor, revision)
    peer_links.Link(proposal) -> begin_peer_link(model, proposal)
    peer_links.Unlink(grant) -> begin_peer_unlink(model, grant)
  }
}

/// Opens peer management for the attached strand.
///
/// ## Examples
///
/// ```gleam
/// // session_control.begin_peer_workspace(model)
/// ```
pub fn begin_peer_workspace(model: Model) {
  begin_peer_workspace_state(
    model,
    peer_links.new(model.shared.session, model.shared.active_strand),
  )
}

/// Opens peer management from an agent inspection, retaining its selection.
///
/// ## Examples
///
/// ```gleam
/// // session_control.begin_peer_workspace_for(model, inspector)
/// ```
pub fn begin_peer_workspace_for(model: Model, inspector: agents.Inspector) {
  begin_peer_workspace_state(
    model,
    peer_links.from_agent(model.shared.session, inspector),
  )
}

/// Opens the selected target session in the peer manager without attaching it.
///
/// ## Examples
///
/// ```gleam
/// // session_control.begin_peer_workspace_for_session(model, selector, row)
/// ```
pub fn begin_peer_workspace_for_session(
  model: Model,
  selector: session_selector.State,
  target: control_protocol.Session,
) {
  begin_peer_workspace_state(
    model,
    peer_links.from_session(
      model.shared.session,
      model.shared.active_strand,
      selector,
      target,
    ),
  )
}

/// Initiates peer workspace state refresh.
fn begin_peer_workspace_state(model: Model, state: peer_links.State) {
  // Check preconditions for peer workspace state query.
  case
    model.shared.session,
    model.view.daemon_host,
    model.view.control_request
  {
    "", _, _ ->
      tui_model.append_error(model, "peer links require an attached session")
    _, _, Some(_) ->
      tui_model.append_error(model, "another daemon control request is running")
    _session, Some(host), None -> {
      let model =
        start_control(
          model,
          host,
          job.LoadPeerWorkspace(state.source_session, state.source_strand),
        )
      Model(
        shared: shared_set.notice(
          model.shared,
          "loading owner-authorized peer grants",
        ),
        view: view_set.overlay(model.view, PeerLinkManager(state)),
      )
      |> tui_model.invalidate_frame
    }
    _, None, None ->
      tui_model.append_error(model, "daemon owner control is unavailable")
  }
}

/// Initiates peer link inspection request.
fn begin_peer_inspection(
  model: Model,
  session: String,
  strand: String,
  after: Option(String),
) {
  // Verify control socket availability.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "another daemon control request is running")
    None, None ->
      tui_model.append_error(model, "daemon owner control is unavailable")
    None, Some(host) -> {
      let model =
        start_control(model, host, job.InspectPeers(session, strand, after))
      Model(
        ..model,
        shared: shared_set.notice(model.shared, case after {
          None -> "refreshing peer grants"
          Some(_) -> "loading next peer page"
        }),
      )
    }
  }
}

/// Fetches next page of target sessions for peer link chooser.
fn begin_peer_sessions(model: Model, after: String, revision: Int) {
  // Check control request slot availability.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "another daemon control request is running")
    None, None ->
      tui_model.append_error(model, "daemon owner control is unavailable")
    None, Some(host) -> {
      let model =
        start_control(model, host, job.LoadPeerSessions(after, revision))
      Model(
        ..model,
        shared: shared_set.notice(model.shared, "loading more target sessions"),
      )
    }
  }
}

/// Dispatches link creation request between peers.
fn begin_peer_link(model: Model, proposal: peer_links.Proposal) {
  run_peer_mutation(
    model,
    control_protocol.LinkPeers(
      proposal.source_session,
      proposal.source_strand,
      proposal.target_session,
      proposal.target_strand,
      proposal.wake,
    ),
  )
}

/// Dispatches link removal request between peers.
fn begin_peer_unlink(model: Model, grant: peer_links.Grant) {
  run_peer_mutation(
    model,
    control_protocol.UnlinkPeers(
      grant.source_session,
      grant.source_strand,
      grant.target_session,
      grant.target_strand,
    ),
  )
}

/// Dispatches a peer topology mutation command through control.
fn run_peer_mutation(model: Model, command: control_protocol.Command) {
  // Check control request slot availability.
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      tui_model.append_error(model, "another daemon control request is running")
    None, None ->
      tui_model.append_error(model, "daemon owner control is unavailable")
    None, Some(host) -> {
      let model = start_control(model, host, job.MutatePeers(command))
      Model(
        ..model,
        shared: shared_set.notice(
          model.shared,
          "sending one directional peer operation",
        ),
      )
    }
  }
}

/// Updates peer link manager with inspected workspace session state.
fn finish_peer_workspace(
  model: Model,
  page: control_protocol.Page,
  document: json.JsonValue,
) {
  case model.view.overlay {
    PeerLinkManager(state) ->
      case
        peer_links.decode_inspection_page(
          document,
          state.source_session,
          state.source_strand,
        )
      {
        Ok(inspection) ->
          Model(
            ..model,
            view: view_set.overlay(
              model.view,
              PeerLinkManager(peer_links.loaded(
                peer_links.catalogue(state, page),
                page.sessions,
                inspection.inspection,
                inspection.next,
              )),
            ),
          )
          |> tui_model.invalidate_frame
        Error(reason) ->
          Model(
            ..model,
            view: view_set.overlay(
              model.view,
              PeerLinkManager(peer_links.failed(state, reason)),
            ),
          )
          |> tui_model.invalidate_frame
      }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | ApprovalInspector(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | AccessManager(_) -> model
  }
}

/// Appends fetched peer sessions page to peer link manager.
fn finish_peer_sessions(model: Model, page: control_protocol.Page) {
  case model.view.overlay {
    PeerLinkManager(state) ->
      Model(
        ..model,
        view: view_set.overlay(
          model.view,
          PeerLinkManager(case state.session_revision {
            Some(revision) if revision == page.revision ->
              peer_links.append_sessions(state, page)
            _ -> peer_links.failed(state, "target session catalogue changed")
          }),
        ),
      )
      |> tui_model.invalidate_frame
    _ -> model
  }
}

/// Decodes peer inspection page and updates peer link manager overlay.
fn finish_peer_inspection(
  model: Model,
  document: json.JsonValue,
  after: Option(String),
) {
  case model.view.overlay {
    PeerLinkManager(state) ->
      case
        peer_links.decode_inspection_page(
          document,
          state.source_session,
          state.source_strand,
        )
      {
        Ok(page) ->
          Model(
            ..model,
            view: view_set.overlay(
              model.view,
              PeerLinkManager(case after {
                None ->
                  peer_links.loaded(
                    state,
                    state.sessions,
                    page.inspection,
                    page.next,
                  )
                Some(_) -> peer_links.append_page(state, page)
              }),
            ),
          )
          |> tui_model.invalidate_frame
        Error(reason) ->
          Model(
            ..model,
            view: view_set.overlay(
              model.view,
              PeerLinkManager(peer_links.failed(state, reason)),
            ),
          )
          |> tui_model.invalidate_frame
      }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | ApprovalInspector(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | AccessManager(_) -> model
  }
}

/// Completes peer link mutation and triggers refresh inspection.
fn finish_peer_operation(model: Model, document: json.JsonValue) {
  // Verify peer link manager overlay is open.
  case model.view.overlay {
    PeerLinkManager(state) -> {
      let notice = peer_links.completed(state, document)
      begin_peer_inspection(
        Model(
          ..model,
          view: view_set.overlay(model.view, PeerLinkManager(notice)),
        ),
        state.source_session,
        state.source_strand,
        None,
      )
    }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | ApprovalInspector(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | AccessManager(_) -> model
  }
}

/// Records daemon control failure reason onto active overlay.
fn finish_control_failure(model: Model, reason: String) {
  // A request the ask card started fails into the card, which words it for the
  // owner or rests quietly; no overlay asked for it.
  case ask_control.owns_request(model) {
    True -> ask_control.failed(model, reason)
    False -> finish_overlay_failure(model, reason)
  }
}

/// Records a failed control job on the overlay that asked for it.
fn finish_overlay_failure(model: Model, reason: String) {
  case model.view.overlay {
    PeerLinkManager(state) ->
      Model(
        ..model,
        view: view_set.overlay(
          model.view,
          PeerLinkManager(peer_links.failed(state, reason)),
        ),
      )
      |> tui_model.invalidate_frame
    AccessManager(state) ->
      Model(
        ..model,
        view: view_set.overlay(
          model.view,
          AccessManager(access_overlay.failed(state, reason)),
        ),
      )
      |> tui_model.invalidate_frame
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ApprovalInspector(_) -> tui_model.append_error(model, reason)
    ProjectScreen(_) -> project_control.failed(model, reason)
    Waiting(_) -> waiting_control.failed(model, reason)
  }
}

/// Opens the owner's `/access` overlay and reads its first page.
///
/// The overlay does not need an attached session, only the daemon's control
/// connection. Whether that connection is the owner's is the daemon's
/// judgment: a member is refused `forbidden` and the overlay says so.
///
/// ## Examples
///
/// ```gleam
/// // session_control.begin_access(model)
/// ```
pub fn begin_access(model: Model) -> Model {
  // Check control connection and request availability.
  case model.view.daemon_host, model.view.control_request {
    _, Some(_) ->
      tui_model.append_error(model, "another daemon control request is running")
    None, None ->
      tui_model.append_error(model, "daemon owner control is unavailable")
    Some(host), None -> {
      let model =
        start_control(
          model,
          host,
          job.ReadAccess(control_protocol.ListPrincipals(None)),
        )
      Model(
        ..model,
        view: view_set.overlay(model.view, AccessManager(access_overlay.new())),
      )
      |> tui_model.invalidate_frame
    }
  }
}

/// Applies one key to the access overlay and starts the request it asks for.
///
/// ## Examples
///
/// ```gleam
/// // session_control.update_access_overlay(key, model, state)
/// ```
pub fn update_access_overlay(key, model: Model, state: access_overlay.State) {
  case access_overlay.update(key, state) {
    access_overlay.Continue(next) -> show_access(model, next)
    access_overlay.Close ->
      Model(
        shared: shared_set.notice(model.shared, "access overlay closed"),
        view: view_set.overlay(model.view, NoOverlay),
      )
      |> tui_model.invalidate_frame
    access_overlay.ReadPrincipals(next, after) ->
      begin_access_request(
        model,
        next,
        job.ReadAccess(control_protocol.ListPrincipals(after)),
      )
    access_overlay.ReadMemberships(next, principal, after) ->
      begin_access_request(
        model,
        next,
        job.ReadAccess(control_protocol.PrincipalMemberships(principal, after)),
      )
    access_overlay.Apply(next, change) ->
      begin_access_request(
        model,
        next,
        job.ChangeAccess(access_command(change)),
      )
  }
}

/// Encodes access control change into protocol command.
fn access_command(change: access_overlay.Change) -> control_protocol.Command {
  case change {
    access_overlay.SetRole(session_id:, principal_id:, role:, ..) ->
      control_protocol.SetMemberRole(session_id, principal_id, role)
    access_overlay.RevokeMembership(session_id:, principal_id:, ..) ->
      control_protocol.RevokeMembership(session_id, principal_id)
    access_overlay.RevokeCredentials(principal_id:, ..) ->
      control_protocol.RevokeCredentials(principal_id)
  }
}

fn show_access(model: Model, state: access_overlay.State) -> Model {
  Model(..model, view: view_set.overlay(model.view, AccessManager(state)))
  |> tui_model.invalidate_frame
}

/// Dispatches access control request if control slot is idle.
fn begin_access_request(
  model: Model,
  state: access_overlay.State,
  request: job.ControlJob,
) -> Model {
  case model.view.control_request, model.view.daemon_host {
    Some(_), _ ->
      show_access(
        model,
        access_overlay.failed(
          state,
          "another daemon control request is running",
        ),
      )
    None, None ->
      show_access(
        model,
        access_overlay.failed(state, "daemon owner control is unavailable"),
      )
    None, Some(host) -> show_access(start_control(model, host, request), state)
  }
}

/// Updates access manager overlay with decoded principals listing.
fn finish_access_listing(
  model: Model,
  document: json.JsonValue,
  after: Option(String),
) -> Model {
  case model.view.overlay {
    AccessManager(state) ->
      case access_overlay.decode_principals(document) {
        Ok(page) ->
          show_access(model, access_overlay.listed(state, page, after))
        Error(reason) ->
          show_access(model, access_overlay.failed(state, reason))
      }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | PeerLinkManager(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | ApprovalInspector(_) -> model
  }
}

/// Updates access manager overlay with decoded memberships listing.
fn finish_memberships(
  model: Model,
  document: json.JsonValue,
  principal: String,
  after: Option(String),
) -> Model {
  case model.view.overlay {
    AccessManager(state) ->
      case access_overlay.decode_memberships(document, principal) {
        Ok(page) ->
          show_access(
            model,
            access_overlay.memberships_listed(state, principal, page, after),
          )
        Error(reason) ->
          show_access(model, access_overlay.failed(state, reason))
      }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | PeerLinkManager(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | ApprovalInspector(_) -> model
  }
}

/// Processes access change response and triggers subsequent listing reads.
fn finish_access_change(model: Model, document: json.JsonValue) -> Model {
  case model.view.overlay {
    AccessManager(state) ->
      case access_overlay.changed(state, document) {
        access_overlay.ReadPrincipals(next, after) ->
          begin_access_request(
            model,
            next,
            job.ReadAccess(control_protocol.ListPrincipals(after)),
          )
        access_overlay.ReadMemberships(next, principal, after) ->
          begin_access_request(
            model,
            next,
            job.ReadAccess(control_protocol.PrincipalMemberships(
              principal,
              after,
            )),
          )
        access_overlay.Continue(next) -> show_access(model, next)
        access_overlay.Close | access_overlay.Apply(..) -> model
      }
    NoOverlay
    | ModelSelector(_)
    | AgentInspector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | PeerLinkManager(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | ApprovalInspector(_) ->
      tui_model.append_system(model, "access change acknowledged")
  }
}

/// How long the picker waits after one activity answer before asking again.
///
/// Three seconds is often enough that a session which just started or
/// finished work changes tab while the operator is looking, and rare enough
/// that an open picker costs the daemon one small request, and one
/// authenticated handshake, every few seconds.
const activity_interval_ms = 3000

/// Starts one activity request when the picker is open on resident rows and
/// the last answer has rested long enough.
///
/// Nothing is asked while the picker is closed, on the archive, or when its
/// page holds no resident row, so an idle terminal sends nothing. The request
/// runs on a control connection the worker opens and closes itself: the
/// terminal's borrowed control has one outstanding slot, which an operator's
/// page turn must never find occupied by a poll.
///
/// ## Examples
///
/// ```gleam
/// // session_control.service_activity(model)
/// ```
@internal
pub fn service_activity(model: Model) -> Model {
  case model.view.overlay, model.view.daemon_host {
    DaemonSelector(selector), Some(host) ->
      case activity_due(model), session_selector.resident_ids(selector) {
        True, [_, ..] as ids -> start_activity(model, host, ids)
        _, _ -> model
      }

    // The project board is polled from the same tick, so the tick's chain of
    // services does not grow a step for it.
    ProjectScreen(_), _ -> project_control.service(model)
    Waiting(_), _ -> waiting_control.service(model)

    // Everything else is the ask card's to poll: it reads only when no surface
    // owns the control request.
    NoOverlay, _
    | ModelSelector(_), _
    | AgentInspector(_), _
    | GoalInspector(_), _
    | DaemonSelector(_), _
    | PeerLinkManager(_), _
    | AccessManager(_), _
    | ApprovalInspector(_), _
    | ProposalReview(_), _
    | EvolutionReview(_), _
    | MemoryOverview(_), _
    -> ask_control.service(model)
  }
}

/// Determines whether a session activity status poll is due.
fn activity_due(model: Model) -> Bool {
  case model.view.activity_poll {
    ActivityDue -> True
    ActivityResting(until_ms:) -> model.shared.stamp.now_ms >= until_ms
    ActivityAsking(..) -> False
  }
}

/// Dispatches an activity status query job for active session rows.
fn start_activity(model: Model, host: job.Daemon, ids: List(String)) -> Model {
  let #(model, key) =
    tui_model.start_job(model, job.Activity(host.control, ids))

  // Closing the picker does not cancel this job: its deadline and its own
  // connection bound what it can hold, and its answer is dropped by
  // `drain_activity` when no picker is open to take it. A quit cancels it.
  Model(
    ..model,
    view: view_set.activity_poll(
      model.view,
      ActivityAsking(job.awaiting(key), ids),
    ),
  )
}

/// Takes the activity job's next reply, if the runtime has admitted one.
///
/// An answer is applied only to a picker that is still open, and `observe`
/// applies it only to rows still on its page, so an answer that outlived its
/// page or its picker changes nothing. A refusal or a lost worker is not an
/// operator error: the rows stay as they were, marked by whatever the last
/// answer said, and the poll rests before asking again. An older daemon that
/// does not know `sessions.activity` is therefore asked once per interval
/// while the picker is open and costs nothing more.
///
/// ## Examples
///
/// ```gleam
/// // session_control.drain_activity(model)
/// ```
@internal
pub fn drain_activity(model: Model) -> Model {
  case model.view.activity_poll {
    ActivityDue | ActivityResting(..) -> model
    ActivityAsking(job: awaiting, asked:) ->
      case job.take(awaiting) {
        #(_, Error(Nil)) -> model
        #(awaiting, Ok(reply)) ->
          apply_activity_reply(
            Model(
              ..model,
              view: view_set.activity_poll(
                model.view,
                ActivityAsking(awaiting, asked),
              ),
            ),
            asked,
            reply,
          )
      }
  }
}

/// Applies activity poll reply to model or advances poll rest timer.
fn apply_activity_reply(
  model: Model,
  asked: List(String),
  reply: job.ActivityReply,
) -> Model {
  case reply {
    weft.PulledOutcome(weft.Completed(value:, ..)) ->
      observe_activity(model, asked, value)
    weft.AllDelivered | weft.RunLost(_) ->
      Model(
        ..model,
        view: view_set.activity_poll(
          model.view,
          ActivityResting(model.shared.stamp.now_ms + activity_interval_ms),
        ),
      )
    weft.NotYet | weft.PulledOutcome(_) -> model
  }
}

/// Updates session selector with fresh activity status observations.
fn observe_activity(
  model: Model,
  asked: List(String),
  rows: List(control_protocol.Activity),
) -> Model {
  case model.view.overlay {
    DaemonSelector(selector) ->
      Model(
        ..model,
        view: view_set.overlay(
          model.view,
          DaemonSelector(session_selector.observe(selector, asked, rows)),
        ),
      )
      |> tui_model.invalidate_frame
    _ -> model
  }
}
