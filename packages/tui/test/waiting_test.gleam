import core/json
import etui/backend
import etui/buffer
import etui/geometry
import etui/keys
import frame_scene
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import tui
import tui/frame
import tui/model as tui_model
import tui/project_jobs
import tui/session_selector
import tui/view_set
import tui/waiting

fn report(items: List(waiting.Item)) -> waiting.Report {
  waiting.Report(items:, gaps: [])
}

fn failed_run() -> waiting.Item {
  waiting.FailedRun("s-failed", "old run", "/work/a")
}

fn approval() -> waiting.Item {
  waiting.Approval("s-approval", "deploy", "/work/b", 2)
}

fn ticket() -> waiting.Item {
  waiting.Ticket(
    "p1",
    "/work/c",
    "loom",
    "t-1",
    "Land the fix",
    "person/review",
  )
}

fn loaded(items: List(waiting.Item)) -> waiting.State {
  waiting.observe(waiting.asking(waiting.new()), report(items))
}

fn drawn(state: waiting.State) -> String {
  let area = geometry.rect_new(0, 0, 80, 12)
  buffer.buffer_new(area)
  |> waiting.render(area, state)
  |> frame.buffer_to_lines
  |> string.join("\n")
}

pub fn rows_are_ordered_by_what_they_hold_up_test() {
  let question = waiting.Question("s-q", "asking", "/work/d", 1)
  assert waiting.ordered([failed_run(), ticket(), question, approval()])
    == [approval(), question, ticket(), failed_run()]
}

pub fn enter_opens_the_place_and_never_decides_test() {
  let state = loaded([ticket(), approval()])
  assert waiting.update(keys.Enter, state) == waiting.OpenSession("s-approval")

  let assert waiting.Stay(on_ticket) = waiting.update(keys.Down, state)
    as "movement keeps the screen"
  assert waiting.update(keys.Enter, on_ticket) == waiting.OpenProject("/work/c")
}

pub fn ctrl_n_wraps_and_arrows_stop_at_the_ends_test() {
  let state = loaded([approval(), ticket()])
  let assert waiting.Stay(second) = waiting.update(keys.Ctrl("n"), state)
    as "Ctrl+N moves on"
  let assert waiting.Stay(wrapped) = waiting.update(keys.Ctrl("n"), second)
    as "Ctrl+N wraps"
  let assert waiting.Stay(clamped) = waiting.update(keys.Down, second)
    as "Down stops"

  assert second.cursor == 1
  assert wrapped.cursor == 0
  assert clamped.cursor == 1
}

pub fn a_refresh_keeps_the_cursor_on_the_same_row_test() {
  let assert waiting.Stay(on_ticket) =
    waiting.update(keys.Down, loaded([approval(), ticket()]))
    as "the ticket is second"
  let question = waiting.Question("s-q", "asking", "/work/d", 1)
  let refreshed =
    waiting.observe(on_ticket, report([approval(), question, ticket()]))

  assert waiting.selected(refreshed) == Some(ticket())
}

pub fn r_asks_again_only_when_no_read_is_out_test() {
  let assert waiting.Stay(again) =
    waiting.update(keys.Char("r"), loaded([approval()]))
    as "r asks again"
  assert again.fetch == waiting.Due

  let asking = waiting.asking(waiting.new())
  assert waiting.update(keys.Char("r"), asking) == waiting.Stay(asking)
}

pub fn a_failed_read_keeps_the_rows_and_says_why_test() {
  let state = waiting.failed(loaded([approval()]), "daemon timed out")

  assert state.report != None
  assert string.contains(drawn(state), "daemon timed out")
  assert string.contains(drawn(state), "deploy")
}

pub fn an_empty_read_with_gaps_does_not_claim_nothing_waits_test() {
  let clean = loaded([])
  let partial =
    waiting.observe(
      waiting.new(),
      waiting.Report([], ["Only the newest 48 sessions were checked."]),
    )

  assert string.contains(drawn(clean), "Nothing is waiting on you.")
  assert !string.contains(drawn(partial), "Nothing is waiting on you.")
  assert string.contains(drawn(partial), "newest 48")
}

pub fn a_row_says_what_and_where_and_strips_escapes_test() {
  let item = waiting.Approval("s", "bad\u{1b}[31mname", "/work/x", 2)
  let text = drawn(loaded([item]))

  assert string.contains(text, "approval")
  assert string.contains(text, "×2")
  assert string.contains(text, "/work/x")
  assert !string.contains(text, "\u{1b}")
}

pub fn a_long_list_scrolls_to_the_cursor_test() {
  let items =
    list.repeat(Nil, 30)
    |> list.index_map(fn(_, index) {
      waiting.FailedRun(
        "s" <> string.inspect(index),
        "run-" <> string.inspect(index),
        "/w",
      )
    })
  let state = waiting.State(..loaded(items), cursor: 29)

  assert string.contains(drawn(state), "run-29")
  assert !string.contains(drawn(state), "run-0 ")
}

pub fn escape_leaves_the_screen_through_the_shell_test() {
  let model = frame_scene.model()
  let opened =
    tui_model.Model(
      ..model,
      view: view_set.overlay(
        model.view,
        tui_model.Waiting(loaded([approval()])),
      ),
    )
  let closed = tui.update(backend.KeyPress("esc"), opened)

  assert closed.view.overlay == tui_model.NoOverlay
}

pub fn ctrl_n_without_a_daemon_opens_nothing_test() {
  let model = frame_scene.model()
  let after = tui.update(backend.KeyPress("ctrl+n"), model)

  assert after.view.overlay == tui_model.NoOverlay
}

pub fn project_rows_keep_only_whole_rows_test() {
  let listed =
    json.Object([
      #(
        "projects",
        json.Array([
          json.Object([
            #("id", json.String("p1")),
            #("name", json.String("loom")),
            #("workspace", json.String("/w")),
            #("needs_person", json.Int(3)),
          ]),
          json.Object([#("id", json.String("p2"))]),
        ]),
      ),
    ])

  assert project_jobs.project_rows(listed)
    == [session_selector.ProjectRow("p1", "loom", "/w", 3)]
  assert project_jobs.project_rows(json.Null) == []
}
