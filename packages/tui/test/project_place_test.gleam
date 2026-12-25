//// The project's own page and its conversation in the shipped loop
//// (protocol-change/138 and 139): which requests the terminal makes, one at a
//// time, and what it does with each answer.

import core/json
import etui/backend
import etui/geometry
import etui/widgets/textarea
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import session_view/model as session_model
import session_view/msg
import session_view/project_place as place
import tui
import tui/connection
import tui/daemon/protocol as control_protocol
import tui/daemon/selection as daemon_selection
import tui/effect
import tui/frame
import tui/job
import tui/model as tui_model
import tui/project_screen
import tui/render
import tui/runtime
import tui/session_control
import tui/view_set
import tui/workspace
import tui_test/stepping
import weft

@external(erlang, "effects_test_ffi", "host_on")
fn host_on(owner: Subject(Dynamic)) -> daemon_selection.Host

// --- fixtures ----------------------------------------------------------------

fn board() -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("revision", json.Int(1)),
    #("total", json.Int(0)),
    #("tickets", json.Array([])),
  ])
}

fn record(name: String, revision: Int, state: String) -> json.JsonValue {
  json.Object([
    #("id", json.String("p1")),
    #("name", json.String(name)),
    #("revision", json.Int(revision)),
    #("state", json.String(state)),
    #("workspace", json.String("/work")),
    #("instructions", json.String("run make check")),
    #("session_count", json.Int(1)),
    #(
      "sessions",
      json.Array([
        json.Object([
          #("session", json.String("s-in")),
          #("added_ms", json.Int(0)),
        ]),
      ]),
    ),
  ])
}

fn talk(text: String, next: option.Option(Int)) -> json.JsonValue {
  json.Object([
    #("project", json.String("p1")),
    #("next", case next {
      Some(line) -> json.Int(line)
      None -> json.Null
    }),
    #(
      "entries",
      json.Array([
        json.Object([
          #("seq", json.Int(option.unwrap(next, 1))),
          #("kind", json.String("answer")),
          #("trigger", json.String("r-1")),
          #("text", json.String(text)),
        ]),
      ]),
    ),
  ])
}

fn catalogue() -> List(control_protocol.Session) {
  [
    control_protocol.Session(
      session_id: "s-free",
      workspace: "/work",
      name: "free one",
      created_at: 5,
      status: control_protocol.Saved,
      subtitle: Some("look at the parser"),
      executor: None,
      worktree: None,
      project: None,
    ),
  ]
}

fn at_time(model: tui_model.Model, now_ms: Int) -> tui_model.Model {
  tui_model.Model(
    ..model,
    shared: session_model.Shared(
      ..model.shared,
      stamp: msg.Stamp(now_ms, now_ms),
    ),
  )
}

// The clock on the wall, which a message's id is made from.
fn at_wall_time(model: tui_model.Model, wall_ms: Int) -> tui_model.Model {
  tui_model.Model(..model, view: tui_model.View(..model.view, wall_ms:))
}

fn press(
  model: tui_model.Model,
  key: String,
) -> #(tui_model.Model, List(job.ControlJob)) {
  let #(next, effects) = stepping.step(backend.KeyPress(key), model)
  #(next, asked(effects))
}

fn presses(model: tui_model.Model, keys: List(String)) -> tui_model.Model {
  list.fold(keys, model, fn(model, key) { press(model, key).0 })
}

fn asked(effects: List(effect.Effect)) -> List(job.ControlJob) {
  list.filter_map(effects, fn(each) {
    case each {
      effect.StartJob(_, job.Control(request:, ..)) -> Ok(request)
      _ -> Error(Nil)
    }
  })
}

fn arrive(
  model: tui_model.Model,
  pulled: weft.Pulled(job.ControlOutcome, String),
) -> tui_model.Model {
  let assert Some(tui_model.ControlRequest(job: awaiting, ..)) =
    model.view.control_request
    as "a request is running"
  let key = job.key(awaiting)

  model
  |> runtime.hold(job.ControlArrived(key, pulled))
  |> runtime.hold(job.ControlArrived(key, weft.AllDelivered))
  |> session_control.drain_control
  |> session_control.drain_control
}

fn deliver(
  model: tui_model.Model,
  outcome: job.ControlOutcome,
) -> tui_model.Model {
  arrive(model, weft.PulledOutcome(weft.Completed(0, outcome)))
}

fn tick(model: tui_model.Model) -> #(tui_model.Model, List(job.ControlJob)) {
  let #(next, effects) = stepping.step(backend.Tick, model)
  #(next, asked(effects))
}

fn opened() -> tui_model.Model {
  let owner_inbox: Subject(Dynamic) = process.new_subject()
  let model =
    tui.new_model(connection.new_inbox(), workspace.Context("/work", None))
    |> runtime.adopt_control(host_on(owner_inbox))
    |> at_time(0)

  tui_model.Model(
    ..model,
    view: view_set.input(model.view, textarea.state_from_string("/project")),
  )
  |> presses(["enter"])
}

// The terminal on the board of project p1.
fn on_board() -> tui_model.Model {
  deliver(opened(), job.ProjectBoardLoaded(board()))
}

// The terminal on the project's own page, after its first read.
fn on_details() -> tui_model.Model {
  presses(on_board(), ["i"])
  |> deliver(job.ProjectPlaceLoaded(record("loom", 4, "active"), catalogue()))
}

fn on_talk() -> tui_model.Model {
  presses(on_board(), ["t"])
  |> deliver(job.ProjectTalkLoaded(talk("hello", None), None))
}

fn painted(model: tui_model.Model) -> String {
  let sized = tui.update(backend.Resize(120, 40), model)
  let #(drawn, _) = render.view(sized, geometry.rect_new(0, 0, 120, 40))
  frame.buffer_to_text(drawn)
}

fn screen(model: tui_model.Model) -> project_screen.State {
  let assert tui_model.ProjectScreen(state) = model.view.overlay
    as "the project screen is open"
  state
}

// --- the project's page ------------------------------------------------------

pub fn i_reads_the_project_once_and_shows_it_test() {
  let #(asking, jobs) = press(on_board(), "i")
  assert jobs == [job.ReadProjectPlace("p1")]

  let shown =
    deliver(
      asking,
      job.ProjectPlaceLoaded(record("loom", 4, "active"), catalogue()),
    )
  let words = painted(shown)
  assert string.contains(words, "loom · details")
  assert string.contains(words, "run make check")
  assert string.contains(words, "SESSIONS (1)")

  // The page does not poll, whatever time passes.
  assert tick(at_time(shown, 60_000)).1 == []
}

pub fn a_saved_name_is_sent_with_the_revision_and_then_shown_test() {
  let #(sending, jobs) = press(presses(on_details(), ["enter", "s"]), "enter")
  let change = job.WriteText("p1", 4, place.Name, "looms")
  assert jobs == [job.ChangePlace(change)]

  let saved =
    deliver(
      sending,
      job.ProjectPlaceChanged(change, Ok(record("looms", 5, "active"))),
    )
  assert string.contains(painted(saved), "Name saved.")
  assert string.contains(painted(saved), "looms · details")
}

pub fn a_conflict_reads_again_and_keeps_the_text_test() {
  let #(sending, _) = press(presses(on_details(), ["enter", "s"]), "enter")
  let refused =
    deliver(
      sending,
      job.ProjectPlaceChanged(
        job.WriteText("p1", 4, place.Name, "looms"),
        Error(job.ProjectRefusal("conflict", "conflict")),
      ),
    )
  assert string.contains(painted(refused), "Your text is still here")

  let #(reading, jobs) = tick(refused)
  assert jobs == [job.ReadProjectPlace("p1")]
  let read =
    deliver(
      reading,
      job.ProjectPlaceLoaded(record("theirs", 5, "active"), catalogue()),
    )
  assert press(read, "enter").1
    == [job.ChangePlace(job.WriteText("p1", 5, place.Name, "looms"))]
}

pub fn a_lost_connection_keeps_the_text_test() {
  let #(sending, _) = press(presses(on_details(), ["enter", "s"]), "enter")
  let lost = arrive(sending, weft.PulledOutcome(weft.Failed(0, "timed out")))
  assert string.contains(painted(lost), "timed out")
  assert string.contains(painted(lost), "looms")
}

pub fn a_session_is_added_and_the_project_is_read_again_test() {
  let picking = presses(on_details(), ["+"])
  assert string.contains(painted(picking), "free one · look at the parser")

  let #(sending, jobs) = press(picking, "enter")
  let change = job.AddMember("p1", "s-free")
  assert jobs == [job.ChangePlace(change)]

  let added = deliver(sending, job.ProjectPlaceChanged(change, Ok(json.Null)))
  assert string.contains(painted(added), "in this project now")

  // The change shows before the read that follows it.
  assert string.contains(painted(added), "SESSIONS (2)")
  assert tick(added).1 == [job.ReadProjectPlace("p1")]
}

pub fn x_takes_the_highlighted_session_out_test() {
  let #(sending, jobs) = press(presses(on_details(), ["end"]), "x")
  let change = job.RemoveMember("p1", "s-in")
  assert jobs == [job.ChangePlace(change)]

  let gone = deliver(sending, job.ProjectPlaceChanged(change, Ok(json.Null)))
  assert string.contains(painted(gone), "NO SESSIONS YET")
}

pub fn archiving_waits_for_enter_and_leaves_a_page_that_restores_test() {
  let asking = presses(on_details(), ["A"])
  assert press(asking, "y").1 == []
  let #(sending, jobs) = press(asking, "enter")
  assert jobs == [job.ChangePlace(job.ArchivePlace("p1"))]

  let gone =
    deliver(
      sending,
      job.ProjectPlaceChanged(
        job.ArchivePlace("p1"),
        Ok(record("loom", 5, "archived")),
      ),
    )
  assert string.contains(painted(gone), "ARCHIVED")
  assert press(gone, "R").1 == [job.ChangePlace(job.RestorePlace("p1"))]

  // An archived project has no board to go back to.
  assert press(gone, "esc").0.view.overlay == tui_model.NoOverlay
}

pub fn a_refused_archive_says_why_test() {
  let sending = presses(on_details(), ["A", "enter"])
  let refused =
    deliver(
      sending,
      job.ProjectPlaceChanged(
        job.ArchivePlace("p1"),
        Error(job.ProjectRefusal("bad_request", "t-1 is being worked")),
      ),
    )
  assert string.contains(painted(refused), "t-1 is being worked")
}

pub fn an_archived_project_opens_on_its_own_page_test() {
  let away = deliver(opened(), job.ProjectArchivedHere("p1"))
  let #(reading, jobs) = tick(away)
  assert jobs == [job.ReadProjectPlace("p1")]
  let shown =
    deliver(reading, job.ProjectPlaceLoaded(record("loom", 4, "archived"), []))
  assert string.contains(painted(shown), "R restore")
}

// The session is made in the project, so its first prompt has the instructions.
pub fn n_starts_a_session_in_the_project_test() {
  let #(model, effects) = stepping.step(backend.KeyPress("n"), on_details())
  let created =
    list.find_map(effects, fn(each) {
      case each {
        effect.StartJob(_, job.Attach(job.CreateSession(project:, ..), _)) ->
          Ok(project)
        _ -> Error(Nil)
      }
    })
  assert created == Ok(Some("p1"))
  assert model.view.overlay == tui_model.NoOverlay
}

// --- the conversation --------------------------------------------------------

pub fn t_reads_the_conversation_and_polls_it_test() {
  let #(_, jobs) = press(on_board(), "t")
  assert jobs == [job.ReadProjectTalk("p1", None)]

  let shown = on_talk()
  assert string.contains(painted(shown), "hello")
  assert tick(shown).1 == []
  assert tick(at_time(shown, 60_000)).1 == [job.ReadProjectTalk("p1", None)]
}

pub fn a_message_goes_out_once_and_the_answer_is_read_at_once_test() {
  let #(sending, jobs) = press(presses(on_talk(), ["h", "i"]), "enter")
  let assert [job.PostToProject(project: "p1", request:, text: "hi")] = jobs
    as "Enter posts the text"

  // The daemon takes at most 64 letters, digits and `_-.`.
  assert string.length(request) <= 64
  assert list.all(string.to_graphemes(request), fn(each) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.",
      each,
    )
  })
  assert press(sending, "enter").1 == []

  let sent = deliver(sending, job.ProjectPosted(request, None))
  assert string.contains(painted(sent), "Sent.")
  let #(reading, jobs) = tick(sent)
  assert jobs == [job.ReadProjectTalk("p1", None)]
  let read = deliver(reading, job.ProjectTalkLoaded(talk("done", None), None))
  assert !string.contains(painted(read), "Sent.")
}

pub fn a_message_written_while_a_read_runs_goes_out_after_it_test() {
  let #(reading, _) = tick(at_time(on_talk(), 60_000))
  let #(queued, jobs) = press(presses(reading, ["h"]), "enter")
  assert jobs == []

  let read = deliver(queued, job.ProjectTalkLoaded(talk("hello", None), None))
  let assert [job.PostToProject(text: "h", ..)] = tick(read).1
    as "the message goes out when the slot is free"
}

pub fn a_message_whose_reply_was_lost_is_sent_under_the_same_id_test() {
  let #(sending, first) = press(presses(on_talk(), ["h"]), "enter")
  let lost = arrive(sending, weft.PulledOutcome(weft.Failed(0, "timed out")))
  assert string.contains(painted(lost), "timed out")

  // Time has passed, so an id made now would be another one.
  let later = at_wall_time(lost, 90_000)
  assert press(later, "enter").1 == first
  let assert [job.PostToProject(request: again, ..)] = first as "it was sent"
  let assert [job.PostToProject(request:, text: "hi", ..)] =
    press(presses(later, ["i"]), "enter").1
    as "an edited message is another one"
  assert request != again
}

// The run can end without an outcome. The page may not wait for it for ever.
pub fn a_send_whose_run_was_lost_frees_the_input_test() {
  let #(sending, first) = press(presses(on_talk(), ["h"]), "enter")
  let lost = arrive(sending, weft.RunLost(process.Killed))
  assert press(lost, "enter").1 == first
}

pub fn a_message_that_was_refused_after_the_screen_closed_is_said_test() {
  let #(sending, _) = press(presses(on_talk(), ["h"]), "enter")
  let closed = presses(sending, ["esc", "esc"])
  assert closed.view.overlay == tui_model.NoOverlay
  let refused =
    deliver(
      closed,
      job.ProjectPosted("r", Some(job.ProjectRefusal("busy", "try later"))),
    )
  assert string.contains(painted(refused), "try later")
}

pub fn closing_the_screen_says_that_a_waiting_message_was_not_sent_test() {
  let #(reading, _) = tick(at_time(on_talk(), 60_000))
  let closed = presses(reading, ["h", "enter", "esc", "esc"])
  assert string.contains(painted(closed), "before your message to the router")
}

pub fn a_restore_that_lands_late_keeps_the_text_test() {
  let shown =
    deliver(opened(), job.ProjectArchivedHere("p1"))
    |> fn(away) { tick(away).0 }
    |> deliver(job.ProjectPlaceLoaded(record("loom", 4, "archived"), []))
  let typing = presses(shown, ["R", "enter", "s"])
  let back =
    deliver(
      typing,
      job.ProjectPlaceChanged(
        job.RestorePlace("p1"),
        Ok(record("loom", 4, "active")),
      ),
    )
  assert string.contains(painted(back), "looms")
}

pub fn a_draft_survives_a_look_at_the_board_test() {
  let back = presses(on_talk(), ["h", "e", "y", "esc"])
  assert screen(back).page == project_screen.Listing
  let away = deliver(back, job.ProjectBoardLoaded(board()))
  assert string.contains(painted(presses(away, ["t"])), "hey")
}

pub fn the_top_of_the_page_reads_older_entries_test() {
  let shown =
    presses(on_board(), ["t"])
    |> deliver(job.ProjectTalkLoaded(talk("newest", Some(9)), None))
  let #(reading, jobs) = press(shown, "up")
  assert jobs == [job.ReadProjectTalk("p1", Some(9))]

  let read =
    deliver(reading, job.ProjectTalkLoaded(talk("oldest", None), Some(9)))
  assert string.contains(painted(read), "oldest")
  assert string.contains(painted(read), "newest")
}
