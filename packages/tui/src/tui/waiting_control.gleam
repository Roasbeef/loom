//// The shell of the Waiting screen: it opens the screen, starts its read when
//// the daemon's control slot is free, files the reply and carries out the
//// screen's actions.
////
//// The read borrows the one control connection that paging and the project
//// board share, so a screen opened while another request is out waits for the
//// next tick. Opening a session or a project is passed in by the caller,
//// because `tui/session_control` owns both and imports this module.
////
//// ## Flow
////
//// `open` → `service` → `observed` → `act`
////
//// 1. `open` shows the screen and starts its first read.
//// 2. `service` starts a due read, from `open` and from each tick.
//// 3. `observed` and `failed` file what came of it.
//// 4. `act` carries out what a key asked for.

import gleam/option.{None, Some}
import tui/job
import tui/model.{type Model, ControlRequest, Model, NoOverlay, Waiting} as tui_model
import tui/view_set
import tui/waiting

/// Opens the screen. A terminal with no daemon connection says so and opens
/// nothing.
///
/// ## Examples
///
/// ```gleam
/// // waiting_control.open(model)
/// ```
pub fn open(model: Model) -> Model {
  case model.view.daemon_host {
    None ->
      tui_model.append_error(
        model,
        "daemon control is unavailable; reconnect explicitly",
      )
    Some(_) -> service(shown(model, waiting.new()))
  }
}

/// Starts the read the screen is due for, when the control slot is empty.
///
/// ## Examples
///
/// ```gleam
/// // waiting_control.service(model)
/// ```
pub fn service(model: Model) -> Model {
  // A read starts only for an open screen that wants one, on a free slot.
  case model.view.overlay, model.view.daemon_host, model.view.control_request {
    Waiting(state), Some(host), None if state.fetch == waiting.Due -> {
      let #(started, key) =
        tui_model.start_job(model, job.Control(host.control, job.ReadWaiting))

      // The request holds the slot until its reply, so a second is not sent.
      Model(
        ..started,
        view: view_set.control_request(
          view_set.overlay(started.view, Waiting(waiting.asking(state))),
          Some(ControlRequest(job.awaiting(key), None)),
        ),
      )
    }
    _, _, _ -> model
  }
}

/// Files a read into the screen. A screen that has since been closed drops it.
///
/// ## Examples
///
/// ```gleam
/// // waiting_control.observed(model, report)
/// ```
pub fn observed(model: Model, report: waiting.Report) -> Model {
  case model.view.overlay {
    Waiting(state) ->
      tui_model.invalidate_frame(shown(model, waiting.observe(state, report)))
    _ -> model
  }
}

/// Records a read that did not complete on the screen.
///
/// ## Examples
///
/// ```gleam
/// // waiting_control.failed(model, "daemon timed out")
/// ```
pub fn failed(model: Model, reason: String) -> Model {
  case model.view.overlay {
    Waiting(state) if state.fetch == waiting.Asking ->
      tui_model.invalidate_frame(shown(model, waiting.failed(state, reason)))

    // The failed request was another surface's, so it is said in the
    // conversation, where it would have been without this screen.
    _ -> tui_model.append_error(model, reason)
  }
}

/// Carries out what a key asked for.
///
/// ## Examples
///
/// ```gleam
/// // waiting_control.act(model, waiting.Close, open_session, open_project)
/// ```
pub fn act(
  model: Model,
  action: waiting.Action,
  open_session: fn(Model, String) -> Model,
  open_project: fn(Model, String) -> Model,
) -> Model {
  let closed = Model(..model, view: view_set.overlay(model.view, NoOverlay))

  // Leaving for a session or a project closes the screen first.
  case action {
    waiting.Stay(state) -> service(shown(model, state))
    waiting.Close -> closed
    waiting.OpenSession(session) -> open_session(closed, session)
    waiting.OpenProject(workspace) -> open_project(closed, workspace)
  }
}

/// Puts the screen on the model.
fn shown(model: Model, state: waiting.State) -> Model {
  Model(..model, view: view_set.overlay(model.view, Waiting(state)))
}
