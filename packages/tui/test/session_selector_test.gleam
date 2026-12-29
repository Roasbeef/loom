import core/agency_limits
import etui/backend
import etui/buffer
import etui/geometry
import etui/keys
import etui/style
import etui/text
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import tui
import tui/connection
import tui/daemon/protocol
import tui/frame
import tui/model as tui_model
import tui/render
import tui/session_selector
import tui/theme
import tui/view_set
import tui/workspace

fn sessions() -> List(protocol.Session) {
  ["01a07d71-e1fb", "01a07d74-272d"]
  |> list.map(fn(prefix) {
    protocol.Session(
      prefix <> "-7cc1-beeb-8da1658eec67",
      "/Users/operator/"
        <> string.repeat("long-parent-directory/", 8)
        <> "loom-worktree",
      "loom · main",
      1,
      protocol.RecoveryBlocked,
      option.None,
      option.None,
      None,
      option.None,
    )
  })
}

fn selector(selected: Int) -> session_selector.State {
  let rows = sessions()
  let assert Ok(first) = list.first(rows) as "the fixture has two sessions"
  session_selector.State(
    protocol.Page(1, rows, None),
    selected,
    first.session_id,
    session_selector.Active,
    session_selector.Browsing,
    session_selector.AllSessions,
    dict.new(),
    dict.new(),
  )
}

pub fn link_uses_selected_resident_without_opening_it_test() {
  let selected = selector(1)
  let assert Ok(row) = list.first(list.drop(selected.page.sessions, 1))
    as "the fixture has a selected session"
  let assert Ok(first) = list.first(selected.page.sessions)
    as "the fixture has a first session"
  let resident = protocol.Session(..row, status: protocol.Resident("live"))
  let sessions = [first, resident]
  let selected =
    session_selector.State(
      ..selected,
      page: protocol.Page(..selected.page, sessions:),
    )
  assert session_selector.update(keys.Char("l"), selected)
    == session_selector.Link(resident)
  assert session_selector.update(keys.Enter, selected)
    == session_selector.Choose(resident)
}

pub fn saved_link_refusal_stays_in_the_selector_test() {
  let selected = selector(1)
  let assert session_selector.Continue(refused) =
    session_selector.update(keys.Char("l"), selected)
  assert refused.prompt == session_selector.LinkUnavailable
  let assert Ok(row) = list.first(list.drop(selected.page.sessions, 1))
    as "the fixture has a selected session"
  assert session_selector.update(keys.Enter, refused)
    == session_selector.Choose(row)
  let assert session_selector.Continue(restored) =
    session_selector.update(keys.Escape, refused)
  assert restored.prompt == session_selector.Browsing
}

fn row_with(painted: buffer.Buffer, needle: String) -> Int {
  let assert Ok(#(index, _)) =
    painted
    |> frame.buffer_to_lines
    |> list.index_map(fn(line, index) { #(index, line) })
    |> list.find(fn(row) { string.contains(row.1, needle) })
    as "the expected selector text must survive clipping"
  index
}

fn line_at(painted: buffer.Buffer, row: Int) -> String {
  let assert Ok(line) =
    painted |> frame.buffer_to_lines |> list.drop(row) |> list.first
    as "the rendered row exists"
  line
}

// Two sessions that share a name are told apart by their short identity at
// every width, and every row keeps its state word in a column of its own.
// The workspace heading keeps the path's tail rather than the enclosing
// directories. Without a details pane the highlighted row's second line
// carries its reason; with one, the pane does.
pub fn session_selector_preserves_markers_labels_and_distinct_ids_test() {
  list.each([44, 80, 96, 292], fn(width) {
    let screen = geometry.rect_new(0, 0, width, 24)
    let painted =
      session_selector.render(buffer.buffer_new(screen), screen, selector(0), 0)
    let selected = row_with(painted, "▸")
    let title = line_at(painted, selected)
    let header = line_at(painted, selected - 1)
    assert string.contains(title, "01a07d71")
    assert string.contains(title, "blocked")
    assert string.contains(header, "loom-worktree")
    assert !string.contains(header, "/Users/operator")
    assert list.all(frame.buffer_to_lines(painted), fn(line) {
      text.cell_width(line) <= width
    })
    case width == 292 {
      True -> {
        assert row_with(painted, "01a07d74") == selected + 1
        assert row_with(painted, "recovery blocked · Enter opens") == selected
      }
      False -> {
        assert string.contains(
          line_at(painted, selected + 1),
          "recovery blocked",
        )
        assert row_with(painted, "01a07d74") == selected + 2
      }
    }
  })
}

// The picker is as tall as its content, not the screen: the tabs, one group
// header and two rows, beside a details pane of about the same height.
pub fn two_session_picker_fits_its_content_test() {
  let screen = geometry.rect_new(0, 0, 116, 38)
  let painted =
    session_selector.render(buffer.buffer_new(screen), screen, selector(1), 0)
  let title = row_with(painted, "SESSIONS · Ctrl+K")
  let help = row_with(painted, "Enter open · / find")
  assert help - title < 24
  assert row_with(painted, "All 2") == title + 2
  assert row_with(painted, "▸") == title + 6
  assert row_with(painted, "Esc close") == help + 1
}

// A page taller than the picker scrolls to the highlighted row and says how
// many sessions it cut off, so a list that ends at the frame never reads as
// the whole page.
pub fn session_selector_scroll_keeps_the_selected_record_visible_test() {
  let rows =
    list.repeat(Nil, 12)
    |> list.index_map(fn(_, index) {
      protocol.Session(
        "session-" <> int.to_string(index),
        "/a/long/workspace/path/loom-worktree",
        "loom · main",
        1,
        protocol.Resident("generation"),
        option.None,
        option.None,
        None,
        option.None,
      )
    })
  let state =
    session_selector.State(
      protocol.Page(1, rows, None),
      11,
      "session-11",
      session_selector.Active,
      session_selector.Browsing,
      session_selector.AllSessions,
      dict.new(),
      dict.new(),
    )
  let screen = geometry.rect_new(0, 0, 80, 16)
  let painted =
    session_selector.render(buffer.buffer_new(screen), screen, state, 0)
  assert row_with(painted, "session-11") == row_with(painted, "▸")
  assert row_with(painted, "more above") < row_with(painted, "▸")
  assert row_with(painted, "↑↓ move") > row_with(painted, "session-11")
}

pub fn session_selector_arrows_repaint_the_cached_terminal_frame_test() {
  let initial =
    tui.new_model_with_clock(
      connection.new_inbox(),
      workspace.Context("/test/workspace", None),
      fn() { -1000 },
    )
  let initial =
    tui_model.Model(
      ..initial,
      view: view_set.overlay(
        initial.view,
        tui_model.DaemonSelector(selector(0)),
      ),
    )
  let initial = tui.update(backend.Resize(96, 24), initial)
  let screen = geometry.rect_new(0, 0, 96, 24)
  let #(first, _) = render.view(initial, screen)
  let down = tui.update(backend.KeyPress("down"), initial)
  let down = tui.update(backend.Tick, down)
  let #(second, _) = render.view(down, screen)
  assert row_with(second, "▸") == row_with(first, "▸") + 1
  assert row_with(second, "›") == row_with(first, "▸")
  assert first != second

  // A clock that does not advance exercises the deferred frame flush, not
  // merely the pure widget: the next terminal tick must expose both moves.
  let up = tui.update(backend.KeyPress("up"), down)
  let up = tui.update(backend.Tick, up)
  let #(third, _) = render.view(up, screen)
  let selected = row_with(third, "▸")
  assert selected == row_with(first, "▸")
  let assert Ok(#(before, _)) = string.split_once(line_at(third, selected), "▸")
    as "the selected marker remains visible"
  let cell =
    buffer.get_cell(third, geometry.Position(text.cell_width(before), selected))
  assert cell.style == style.new(theme.signal, theme.raised, style.bold())
}

// Directory ranking must not confuse sibling prefixes or lose the current ID.
pub fn session_picker_prefers_workspace_and_preserves_group_order_test() {
  let rows =
    [
      #("other", "/work/project-old"),
      #("child", "/work/project/sub"),
      #("same-one", "/work/project"),
      #("parent", "/work"),
      #("same-two", "/work/project/"),
      #("distant", "/elsewhere"),
    ]
    |> list.map(fn(pair) {
      protocol.Session(
        pair.0,
        pair.1,
        pair.0,
        1,
        protocol.RecoveryBlocked,
        option.None,
        option.None,
        None,
        option.None,
      )
    })
  let page =
    protocol.Page(7, rows, None)
    |> session_selector.prioritize("/work/project/")
  assert list.map(page.sessions, fn(row) { row.session_id })
    == ["same-one", "same-two", "child", "parent", "other", "distant"]
  let state = session_selector.new(page, "other")
  assert state.selected == 4
  assert state.current == "other"
  assert state.page.revision == 7
}

// A session being handed to another orchestrator reads as moving to it, at
// every width, and says it cannot be opened from here. It never offers the
// Enter the other inactive rows do, since the daemon would refuse the open.
pub fn a_moving_session_names_its_destination_and_offers_no_open_test() {
  let rows =
    list.map(sessions(), fn(row) {
      protocol.Session(..row, status: protocol.Moving("laptop"))
    })
  let moving =
    session_selector.State(..selector(0), page: protocol.Page(1, rows, None))
  list.each([80, 292], fn(width) {
    let screen = geometry.rect_new(0, 0, width, 24)
    let painted =
      session_selector.render(buffer.buffer_new(screen), screen, moving, 0)
    let selected = row_with(painted, "▸")
    let drawn = string.join(frame.buffer_to_lines(painted), "\n")
    assert string.contains(line_at(painted, selected), "moving to laptop")
    assert string.contains(drawn, "cannot be opened")
    assert !string.contains(drawn, "Enter opens")
  })
}

pub fn creating_limits_prompt_accepts_custom_bounds_and_unlimited_depth_test() {
  let state = selector(0)
  let assert session_selector.Continue(state) =
    session_selector.update(keys.Char("N"), state)
  let assert session_selector.CreatingLimits(_) = state.prompt
  let press = fn(s, key) {
    let assert session_selector.Continue(next) = session_selector.update(key, s)
    next
  }
  let state = press(state, keys.Char("1"))
  let state = press(state, keys.Char("5"))
  let state = press(state, keys.Char("0"))
  let state = press(state, keys.Tab)
  let state = press(state, keys.Char("3"))
  let state = press(state, keys.Char("0"))
  let state = press(state, keys.Char("0"))
  let state = press(state, keys.Tab)
  let state = press(state, keys.Char("u"))
  assert session_selector.update(keys.Enter, state)
    == session_selector.NewSessionWithLimits(agency_limits.AgencyLimits(
      fan_out: Some(150),
      session_strands: Some(300),
      depth_cap: Some(agency_limits.UnlimitedDepth),
    ))
}

// Two resident-free rows whose names differ, so a query can tell them apart.
fn searchable() -> protocol.Page {
  let rows =
    ["alpha", "beta"]
    |> list.map(fn(name) {
      protocol.Session(
        "s-" <> name,
        "/work/loom",
        name,
        1,
        protocol.Saved,
        None,
        None,
        None,
        None,
      )
    })
  protocol.Page(1, rows, None)
}

pub fn slash_narrows_the_rows_and_escape_keeps_the_marker_test() {
  let state = session_selector.new(searchable(), "s-alpha")
  let assert session_selector.Continue(state) =
    session_selector.update(keys.Char("/"), state)
  let state = typed(state, "BET")
  assert list.map(session_selector.visible(state), fn(row) { row.session_id })
    == ["s-beta"]

  // Letters that act on a row while browsing are text here.
  let assert session_selector.Continue(state) =
    session_selector.update(keys.Char("d"), state)
  assert state.prompt == session_selector.Searching("BETd")
  assert session_selector.visible(state) == []

  let assert session_selector.Continue(state) =
    session_selector.update(keys.Backspace, state)
  let assert session_selector.Continue(state) =
    session_selector.update(keys.Escape, state)
  assert state.prompt == session_selector.Browsing
  assert list.length(session_selector.visible(state)) == 2
  let assert Some(row) = session_selector.selected_row(state)
  assert row.session_id == "s-beta" as "the marker stays on the found row"
}

pub fn enter_in_a_search_opens_the_first_match_test() {
  let state =
    session_selector.new(searchable(), "s-alpha") |> session_selector.search
  let assert session_selector.Choose(row) =
    session_selector.update(keys.Enter, typed(state, "beta"))
  assert row.session_id == "s-beta"
}

fn typed(
  state: session_selector.State,
  text: String,
) -> session_selector.State {
  list.fold(string.to_graphemes(text), state, fn(state, character) {
    let assert session_selector.Continue(next) =
      session_selector.update(keys.Char(character), state)
    next
  })
}

fn in_project(
  id: String,
  name: String,
  project: option.Option(String),
) -> protocol.Session {
  protocol.Session(
    id,
    "/work/" <> name,
    name,
    1,
    protocol.Saved,
    option.None,
    option.None,
    None,
    project,
  )
}

// Three rows: one in no project, one in a quiet project, one in a project with
// tickets waiting.
fn with_two_projects() -> session_selector.State {
  let rows = [
    in_project("s-loose", "scratch", None),
    in_project("s-quiet", "docs", Some("p-quiet")),
    in_project("s-busy", "fixes", Some("p-busy")),
  ]

  session_selector.new(protocol.Page(1, rows, None), "s-loose")
  |> session_selector.with_projects([
    session_selector.ProjectRow("p-quiet", "quiet one", "/work/q", 0),
    session_selector.ProjectRow("p-busy", "busy one", "/work/b", 2),
  ])
}

pub fn projects_head_the_list_with_waiting_ones_first_test() {
  let state = with_two_projects()
  let ids =
    session_selector.visible(state) |> list.map(fn(row) { row.session_id })

  assert ids == ["s-busy", "s-quiet", "s-loose"]
  assert session_selector.selected_row(state)
    |> option.map(fn(row) { row.session_id })
    == Some("s-loose")
}

pub fn p_opens_the_project_of_the_highlighted_row_only_test() {
  let state = with_two_projects()

  // The current session is in no project, so p does nothing there.
  assert session_selector.update(keys.Char("p"), state)
    == session_selector.Continue(state)
  assert session_selector.update(
      keys.Char("p"),
      session_selector.State(..state, selected: 0),
    )
    == session_selector.OpenProject("/work/b")
}

pub fn a_search_matches_the_project_name_test() {
  let assert session_selector.Continue(searching) =
    session_selector.update(keys.Char("/"), with_two_projects())
    as "/ starts a search"
  let found = typed(searching, "busy one")

  assert session_selector.visible(found)
    |> list.map(fn(row) { row.session_id })
    == ["s-busy"]
}
