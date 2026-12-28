//// Paints the model into an etui buffer.
////
//// `view` and `cached_frame` are the entry points; `render_frame` splits
//// the screen with `tui/layout` and draws the header, transcript, agent
//// rail, changes panel, composer, pending band, footer and whichever
//// overlay or surface owns focus. Rendering is a pure function of the
//// model: nothing here sends a frame or changes state, which is what lets
//// the tick cache a frame and repaint it only when a revision moved.
////
//// Transcript rows arrive as `Line`s from `session_view/transcript_lines`, already
//// ordered; this module styles them, applies Markdown, wraps them to the
//// pane width, and adds the speaker gutter.
////
//// ## Flow
////
//// `view` → `cached_frame` → `render_frame` → `render_transcript` → `render_rows` → `render_footer`
////
//// 1. `view` is what etui calls each frame. If the tick cached a frame and the
////    screen has not changed, `cached_frame` returns it; otherwise `render_frame`
////    builds one.
//// 2. `render_frame` takes every rectangle from `tui/layout`, then paints in
////    z-order: the canvas (`repaint_canvas`), header, transcript, agent rail,
////    changes panel, queue and todo, composer, pending band, footer and strip,
////    and the command palette last among the base surfaces.
//// 3. `render_transcript` shows the notes, the diff or the transcript rows the
////    projection already built; `render_rows` takes the visible window and
////    `render_transcript_row` paints each. Those rows come from `render_line`,
////    which picks a speaker's gutter (`speaker_rows`) and reflows with
////    `tui/markdown`.
//// 4. `render_footer` shows the compact footer unless details are expanded, and
////    otherwise a single, stacked or split footer by height
////    (`render_single_footer`, `render_stacked_footer`, `render_split_footer`).
//// 5. The open overlay is painted over the base, so each overlay's own
////    render function decides what it covers; the selection highlight and the
////    cursor come last.
//// 6. `render_summary_surface` and `render_context_surface` take over the frame
////    when their surfaces are open, and `appearance.apply` maps the palette.
////
//// `view` and `cached_frame` lead to `render_frame`.
//// `render_frame` divides the screen and calls the owned rendering sections.
//// For held input, `render_frame` builds the input frame's `frame_status`,
//// whose keys come from `input_title_keys`, which asks `layout.input_keys`.
//// Follow `render_inline_queue` for the matching queue hint.
//// Both read the same shared projection rather than an old interrupt notice.
//// `goal_availability` derives the inspector command state from the shared
//// request slot; the composer goal summary is owned by `tui/layout`.

import core/entry
import core/json
import core/message
import core/register
import etui/buffer
import etui/geometry.{type Rect, Length}
import etui/span
import etui/style
import etui/text
import etui/widgets/block
import etui/widgets/paragraph
import etui/widgets/statusbar
import etui/widgets/textarea as text_area
import filepath
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import session_view/agent_messages
import session_view/agent_roster
import session_view/agent_view
import session_view/approval
import session_view/btw
import session_view/command
import session_view/completion_summary
import session_view/composer
import session_view/context_view
import session_view/lane_fold
import session_view/live_jobs
import session_view/model as session_model
import session_view/notes_view
import session_view/protocol
import session_view/queued_input
import session_view/remote_transcript
import session_view/remote_usage
import session_view/remote_usage_words
import session_view/snapshot_view
import session_view/strand_card
import session_view/text_hygiene
import session_view/transcript_line.{
  type Line, type Speaker, Assistant, Failure, ImageRow, Line, PeerMessage,
  ProgramFailure, ProgramRunning, ProgramSettled, Reasoning, ReasoningDigest,
  SentMessage, Spacer, StrandMessage, SummarizedAdvice, SummarizedReasoning,
  System, ToolCall, ToolDetail, ToolFailure, ToolGroup, ToolPatch, ToolResult,
  TriggerMessage, User,
}
import session_view/transcript_lines
import session_view/worktree_view
import tui/access_overlay
import tui/agent_message_panel
import tui/agent_strip
import tui/agents
import tui/appearance
import tui/approval_panel
import tui/ask_panel
import tui/collaboration_view
import tui/context_panel
import tui/diff_panel
import tui/focused_goal_panel
import tui/input_frame
import tui/layout
import tui/live_tail
import tui/markdown
import tui/message_rows
import tui/model.{
  type Model, AccessManager, AgentInspector, ApprovalInspector, DaemonSelector,
  EvolutionReview, FrameCache, GoalInspector, MemoryOverview, Model,
  ModelSelector, NoOverlay, PeerLinkManager, ProjectScreen, ProposalReview,
  Waiting,
} as tui_model
import tui/waiting

import tui/evolution_panel
import tui/memory_panel
import tui/model_selector
import tui/note_panel
import tui/peer_links
import tui/program_rows
import tui/project_screen
import tui/proposal_panel
import tui/queue_editor
import tui/queue_panel
import tui/rail_view
import tui/selection
import tui/session_selector
import tui/summary_panel
import tui/theme
import tui/todo_panel
import tui/view_set
import tui/workspace

// The frame on screen is whatever `refresh_frame_cache` last decided to
// render, including a frame it deliberately left stale to pace a burst. The
// view therefore never consults the revision: rendering here would undo the
// deferral, and would also build a frame nobody caches. Only a screen etui
// reports that the cache was not drawn for falls through to a fresh render.
/// Returns the frame for one screen, cached or freshly rendered.
///
/// ## Examples
///
/// ```gleam
/// let #(frame, cursor) = tui.view(model, geometry.rect_new(0, 0, 80, 24))
/// ```
@internal
pub fn view(
  model: Model,
  screen: Rect,
) -> #(buffer.Buffer, Result(geometry.Position, Nil)) {
  case model.view.caches.frame_cache {
    Some(FrameCache(screen: cached_screen, rendered:, ..)) ->
      cached_frame(rendered, cached_screen, screen, fn() {
        render_frame(model, screen)
      })
    None -> render_frame(model, screen)
  }
}

/// Reuses a completed frame while it was rendered for this screen.
///
/// The cached tuple is returned directly rather than reconstructed, preserving
/// the Buffer term identity that etui uses as its constant-time diff fast path.
/// Whether the cache is current or deliberately stale is `frame_decision`'s
/// question, answered when the event was handled, not here.
@internal
pub fn cached_frame(
  cached: #(buffer.Buffer, Result(geometry.Position, Nil)),
  cached_screen: Rect,
  screen: Rect,
  build: fn() -> #(buffer.Buffer, Result(geometry.Position, Nil)),
) -> #(buffer.Buffer, Result(geometry.Position, Nil)) {
  case cached_screen == screen {
    True -> cached
    False -> build()
  }
}

/// Paints one complete frame and returns it with the terminal cursor
/// position, if the focused surface shows one.
@internal
pub fn render_frame(
  model: Model,
  screen: Rect,
) -> #(buffer.Buffer, Result(geometry.Position, Nil)) {
  let #(header_area, body_area, input_area, footer_area) =
    layout.layout(screen, model)
  let #(conversation_area, queue_area) =
    layout.queue_body_layout(body_area, model)

  // Layout transcript and changes panels within the screen.
  let transcript_panel = conversation_area
  let changes_panel = layout.changes_panel_area(screen, model)
  let transcript_area = layout.transcript_inner(transcript_panel)

  // Compute nested input composer and editor rects.
  let #(pending_area, composer_area) =
    layout.pending_layout(layout.panel_inner(input_area), model)
  let #(paste_area, editor_area) =
    layout.input_layout(composer_area, model.shared.attachments)
  let editor_area = input_frame.prompt_area(editor_area)

  // Split footer line into status message and agent strip.
  let #(footer_area, strip_area) = layout.footer_split(footer_area, model)
  let strip = layout.strip_lines(model)

  // The editor is wrapped to the cells the chip leaves it, never resized to
  // fit: the source text and cursor stay exactly what history will replay.
  let input_view =
    layout.input_view_state(model.view.input, editor_area.size.width)
  let editor =
    text_area.textarea_new()
    |> text_area.with_max_lines(0)
    |> text_area.with_colors(theme.paper, style.Default)
    |> text_area.with_cursor_style(style.new(
      theme.graphite,
      theme.signal,
      style.bold(),
    ))

  // Paint order is also z-order: the canvas owns every cell, the panels draw
  // only their borders over it, and the palette and overlays land last.
  let base =
    repaint_canvas(screen, model.view.repaint_phase)
    |> input_frame.render_identity(header_area, identity(model, strip))
    |> render_reading_row(transcript_panel, model)
    |> render_transcript(transcript_area, model)
    |> rail_view.render(screen, model)
    |> render_changes_panel(changes_panel, model)
    |> render_inline_queue(queue_area, model)
    |> render_todo_panel(layout.todo_area(body_area, model), model)
    |> input_frame.render(input_area, frame_status(model, strip))
    |> render_ask_card(layout.ask_area(screen, model), model)
    |> render_pending_band(pending_area, model)
    |> render_paste_chip(paste_area, model.shared.attachments)
    |> text_area.render(editor_area, editor, input_view)
    |> input_frame.render_prompt(editor_area, placeholder(model, strip))
    |> render_footer(footer_area, model)
    |> agent_strip.render(
      strip_area,
      strip,
      model.view.strip_focus,
      model.shared.active_strand,
    )
    |> render_command_palette(body_area, model)

  // Handle render frame branch dispatch.
  let base = case layout.borrowed_diff_panel(model) {
    Some(area) ->
      base
      |> buffer.clear(area)
      |> render_panel_border(area, diff_title(model), theme.signal)
      |> render_diff_view(layout.panel_inner(area), model)
    None -> base
  }

  // Handle render frame branch dispatch.
  let rendered = case model.view.overlay {
    NoOverlay -> base
    ModelSelector(selector) -> model_selector.render(base, screen, selector)
    AgentInspector(selected) ->
      agents.render_inspection(
        base,
        layout.workspace_area(screen, body_area, selected),
        layout.displayed_agents(model),
        model.shared.active_strand,
        selected,
        agents.Facts(
          roster: model.shared.roster,
          messages: model.shared.agent_messages,
        ),
        agent_detail_content(model, selected),
      )
    GoalInspector(state) ->
      focused_goal_panel.render(
        base,
        layout.goal_inspector_area(body_area, editor_area),
        state,
        goal_availability(model),
      )
    DaemonSelector(selector) ->
      session_selector.render(
        base,
        below_identity(screen),
        selector,
        model.view.wall_ms,
      )
    PeerLinkManager(state) -> peer_links.render(base, screen, state)
    AccessManager(state) -> access_overlay.render(base, screen, state)
    ProposalReview(state) ->
      proposal_panel.render(
        base,
        layout.goal_inspector_area(body_area, editor_area),
        state,
        model.shared.proposals,
        model.shared.proposals_notice,
        model.view.wall_ms,
      )
    EvolutionReview(state) ->
      evolution_panel.render(
        base,
        layout.goal_inspector_area(body_area, editor_area),
        state,
        evolution_panel.facts(model.shared, model.view.wall_ms),
      )
    MemoryOverview(state) ->
      memory_panel.render(
        base,
        layout.goal_inspector_area(body_area, editor_area),
        state,
        model.shared.memory,
        model.shared.memory_notice,
      )
    ProjectScreen(state) ->
      project_screen.render(base, screen, state, model.view.wall_ms)
    Waiting(state) -> waiting.render(base, screen, state)
    ApprovalInspector(panel) ->
      approval_panel.render(
        base,
        geometry.rect_new(
          screen.position.x,
          screen.position.y + 1,
          screen.size.width,
          int.max(0, input_area.position.y - screen.position.y - 1),
        ),
        panel,
        waiting: list.count(model.shared.approvals, fn(review) {
          review.status == approval.Pending
        }),
      )
  }

  // Handle render frame branch dispatch.
  let rendered = case model.view.overlay {
    AgentInspector(agents.Inspector(focus: agents.Composing, ..)) ->
      render_command_palette(
        rendered,
        body_area,
        Model(..model, view: view_set.overlay(model.view, NoOverlay)),
      )
    _ -> rendered
  }

  // Selected cells keep their original contents. A growing pending/reviewer
  // band may shrink the pane, so restore only its current intersection; the
  // selected transcript must never paint over newly visible controls.
  let rendered = case model.view.selection {
    Some(selected) -> {
      let current_area =
        [
          transcript_area,
          layout.panel_inner(changes_panel),
          layout.panel_inner(input_area),
        ]
        |> list.find(fn(area) { area.position == selected.area.position })
        |> result.unwrap(selected.area)

      // Handle render frame branch dispatch.
      case
        model.view.caches.selection_frame,
        geometry.intersect(selected.area, current_area)
      {
        Some(original), Ok(area) ->
          buffer.blit(
            rendered,
            selection.highlight(original, selected),
            area,
            area.position,
          )
        None, _ -> selection.highlight(rendered, selected)
        Some(_), Error(Nil) -> rendered
      }
    }
    None -> rendered
  }

  // Handle render frame branch dispatch.
  let cursor = case model.view.overlay, model.view.queue_editor.surface {
    NoOverlay, queue_editor.Editor -> queue_editor_cursor(model, queue_area)
    NoOverlay, _ -> text_area.cursor_screen_pos(input_view, editor_area)
    AgentInspector(agents.Inspector(focus: agents.Composing, ..)), _ ->
      text_area.cursor_screen_pos(input_view, editor_area)
    ModelSelector(_), _
    | AgentInspector(_), _
    | GoalInspector(_), _
    | DaemonSelector(_), _
    | PeerLinkManager(_), _
    | AccessManager(_), _
    | ProposalReview(_), _
    | EvolutionReview(_), _
    | MemoryOverview(_), _
    | ProjectScreen(_), _
    | Waiting(_), _
    | ApprovalInspector(_), _
    -> Error(Nil)
  }

  let #(rendered, cursor) =
    render_summary_surface(rendered, cursor, screen, model)
  let #(rendered, cursor) =
    render_context_surface(rendered, cursor, screen, model)
  #(appearance.apply(rendered, model.view.palette), cursor)
}

/// Renders and formats below identity elements for the TUI surface.
fn below_identity(screen: Rect) -> Rect {
  geometry.rect_new(
    screen.position.x,
    screen.position.y + 1,
    screen.size.width,
    int.max(0, screen.size.height - 1),
  )
}

/// Draws a rounded border and a left-aligned title, leaving the interior alone.
///
/// This is etui's `block.render` without its interior clear. That clear walks
/// every inner cell, repainting an area the canvas already owns; `make
/// bench-tui` measures the area-dependent work this removes. Leaving the
/// interior to the canvas also keeps its repaint phase on vacated cells, which
/// is what lets a detail-mode toggle rewrite positions the diff would otherwise
/// retain. The bytes on the wire for a steady frame are the same as the
/// block's; the test pins that.
///
/// ## Examples
///
/// ```gleam
/// let screen = geometry.rect_new(0, 0, 12, 3)
/// buffer.buffer_new(screen)
/// |> tui.render_panel_border(screen, " title ", theme.quiet)
/// ```
@internal
pub fn render_panel_border(
  buf: buffer.Buffer,
  area: Rect,
  title: String,
  color: style.Color,
) -> buffer.Buffer {
  let width = area.size.width
  let height = area.size.height

  // Handle render panel border branch dispatch.
  case width < 2 || height < 2 {
    True -> buf
    False -> {
      let x0 = area.position.x
      let y0 = area.position.y
      let x_right = geometry.right(area) - 1
      let y_bottom = geometry.bottom(area) - 1
      let border = style.new(color, style.Default, style.none())
      let horizontal = string.repeat("─", width - 2)

      // One string write per edge row is one array pass each, and the two
      // verticals are one cell per row: a few dozen writes for the whole
      // frame of the panel instead of one per interior cell.
      let framed =
        buf
        |> buffer.set_string(
          geometry.Position(x0, y0),
          "╭" <> horizontal <> "╮",
          border,
        )
        |> buffer.set_string(
          geometry.Position(x0, y_bottom),
          "╰" <> horizontal <> "╯",
          border,
        )
        |> render_vertical_edges(x0, x_right, y0 + 1, y_bottom, border)

      // The title sits one cell in from the corner and is cut to the top
      // edge with an ellipsis, exactly where the block would have put it.
      let title_width = width - 2
      buffer.set_string(
        framed,
        geometry.Position(x0 + 1, y0),
        text.truncate(title, title_width, "…"),
        border,
      )
    }
  }
}

/// Renders and formats render vertical edges elements for the TUI surface.
fn render_vertical_edges(
  buf: buffer.Buffer,
  x_left: Int,
  x_right: Int,
  y: Int,
  y_end: Int,
  border: style.Style,
) -> buffer.Buffer {
  case y >= y_end {
    True -> buf
    False ->
      buf
      |> buffer.set_string(geometry.Position(x_left, y), "│", border)
      |> buffer.set_string(geometry.Position(x_right, y), "│", border)
      |> render_vertical_edges(x_left, x_right, y + 1, y_end, border)
  }
}

/// Renders and formats render changes panel elements for the TUI surface.
fn render_changes_panel(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  case area.size.width > 0 {
    True -> render_diff_view(buf, layout.panel_inner(area), model)
    False -> buf
  }
}

// Names are presentation only. Pairing one with its identity prevents a
// legacy switch or replay from showing a previous session's title.
fn session_title(model: Model) -> String {
  case model.shared.session_label {
    Some(#(id, name)) if id == model.shared.session && name != "" -> name
    Some(_) | None -> model.shared.session
  }
}

/// Renders and formats identity elements for the TUI surface.
fn identity(
  model: Model,
  strip: List(agent_strip.Line),
) -> input_frame.Identity {
  input_frame.Identity(
    workspace: filepath.base_name(model.view.workspace.path),
    session: session_title(model),
    strand: model.shared.active_strand,
    task: agent_strip.badge(strip, model.shared.active_strand),
    model: short_model(model.shared.current_model),
    effort: effort(model),
  )
}

/// Renders and formats short model elements for the TUI surface.
fn short_model(model: String) -> String {
  model
  |> text_hygiene.single_line
  |> string.split("/")
  |> list.last
  |> result.unwrap(model)
}

/// Renders and formats effort elements for the TUI surface.
fn effort(model: Model) -> Option(String) {
  case model.shared.captured {
    Some(#(_, view)) ->
      dict.get(view.configurations, model.shared.active_strand)
      |> result.map(fn(config) {
        lane_fold.thinking_name(config.configuration.thinking_level)
      })
      |> option.from_result
    None -> None
  }
}

/// Renders and formats needs you elements for the TUI surface.
fn needs_you(model: Model, strip: List(agent_strip.Line)) -> Int {
  let waiting =
    strip
    |> list.filter(fn(line) { line.status == agent_view.NeedsInput })
    |> list.map(fn(line) { line.id })
  strand_card.needing(strip)
  + list.count(model.shared.approvals, fn(review) {
    review.status == approval.Pending
    && case review.strand {
      Some(strand) -> !list.contains(waiting, strand)
      None -> True
    }
  })
}

/// Renders and formats frame status elements for the TUI surface.
fn frame_status(
  model: Model,
  strip: List(agent_strip.Line),
) -> input_frame.Status {
  // Handle frame status branch dispatch.
  let activity = case layout.active_status_label(model) {
    None -> input_frame.Resting
    Some(doing) ->
      input_frame.Busy(
        glyph: layout.activity_glyph(model.view.activity_frame),
        doing: text_hygiene.single_line(doing),
        elapsed: case model.shared.activity_elapsed_s {
          seconds if seconds > 0 -> agent_roster.duration(seconds)
          _ -> ""
        },
      )
  }

  input_frame.Status(
    target: recipient_label(model),
    keys: string.trim(input_title_keys(model)),
    activity:,
    queued: list.length(layout.queue_rows(model)),
    strand: model.shared.active_strand,
    model: short_model(model.shared.current_model),
    effort: effort(model),
    context: context_view.footer(model.shared.context),
    cost: transcript_lines.cost_figure(model.shared.usage),
    needs: needs_you(model, strip),
    proposals: proposal_panel.badge(model.shared.proposals),
    evolution: evolution_panel.badge(model.shared),
    lock: case model.view.overlay {
      ApprovalInspector(_) -> input_frame.Deciding
      _ -> input_frame.Unlocked
    },
  )
}

/// Renders and formats placeholder elements for the TUI surface.
fn placeholder(model: Model, strip: List(agent_strip.Line)) -> Option(String) {
  // Handle placeholder branch dispatch.
  let composing = case model.view.overlay, model.view.strip_focus {
    NoOverlay, agent_strip.Composing -> True
    _, _ -> False
  }

  // Handle placeholder branch dispatch.
  case composing, text_area.value(model.view.input) {
    True, "" ->
      [
        sessions_hint("", model.shared.attachments, model.view.daemon_host),
        case agent_strip.visible(strip) {
          True -> "↓ agents"
          False -> ""
        },
        "/ commands",
      ]
      |> list.filter(fn(piece) { piece != "" })
      |> string.join(" · ")
      |> Some
    _, _ -> None
  }
}

/// Renders and formats render reading row elements for the TUI surface.
fn render_reading_row(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  case tui_model.reading_history(model), surface_title(model) {
    // Help, the notes and a diff borrow the transcript's area, so the
    // bottom row says which of them is showing and for which strand.
    False, Some(title) ->
      buffer.set_string(
        buf,
        geometry.Position(area.position.x, geometry.bottom(area) - 1),
        text.truncate(title, area.size.width, "…"),
        theme.quiet_text(),
      )
    False, None -> buf
    True, _ -> {
      let below = model.view.scroll_offset + tui_model.viewport_backlog(model)
      buffer.set_string(
        buf,
        geometry.Position(area.position.x, geometry.bottom(area) - 1),
        text.truncate(
          " ↑ reading · "
            <> int.to_string(below)
            <> case below {
            1 -> " row below"
            _ -> " rows below"
          }
            <> " · End jumps to latest · click to jump ",
          area.size.width,
          "…",
        ),
        theme.signal_bold(),
      )
    }
  }
}

/// Renders and formats render transcript elements for the TUI surface.
fn render_transcript(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  case model.shared.btw.visibility, model.shared.peek {
    btw.Visible, _ -> render_btw(buf, area, model)
    btw.Hidden, remote_transcript.Closed ->
      render_main_transcript(buf, area, model)
    btw.Hidden, remote_transcript.Loading(..)
    | btw.Hidden, remote_transcript.Shown(..)
    | btw.Hidden, remote_transcript.Unavailable(..)
    -> render_peek(buf, area, model)
  }
}

/// Renders and formats render main transcript elements for the TUI surface.
fn render_main_transcript(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  case model.view.notes_open {
    True ->
      paragraph.render_styled(
        buffer.clear(buf, area),
        area,
        notes_content(model, area, model.shared.active_strand).lines,
      )
    False ->
      render_rows(
        buf,
        area,
        model.view.caches.rendered_rows,
        transcript_offset(model),
      )
  }
}

/// Renders and formats render rows elements for the TUI surface.
fn render_rows(
  buf: buffer.Buffer,
  area: Rect,
  rows: List(span.Line),
  offset: Int,
) -> buffer.Buffer {
  let visible =
    window(rows, offset, area.size.height)
    |> list.index_map(fn(line, row) { #(line, row) })
  list.fold(visible, buf, fn(buf, row) {
    render_transcript_row(buf, area, row.0, row.1)
  })
}

// The rows a viewport shows, top first. The rows are held newest first, and
// `offset` counts rows from the newest, so the viewport is a slice of the
// held list that is then turned over.
fn window(rows: List(span.Line), offset: Int, height: Int) -> List(span.Line) {
  rows
  |> list.drop(offset)
  |> list.take(height)
  |> list.reverse
}

/// The rectangle the transcript rows are painted into on a screen: the
/// panel the layout gives the main strand, less its border, margin and any
/// visible side-question area.
///
/// Anything that reasons about where a transcript row landed on screen reads
/// it here rather than from `layout` itself, so that it asks the same
/// question `render_frame` answers.
///
/// ## Examples
///
/// ```gleam
/// let area = render.transcript_area(model, geometry.rect_new(0, 0, 80, 24))
/// ```
@internal
pub fn transcript_area(model: Model, screen: Rect) -> Rect {
  let #(_, body_area, _, _) = layout.layout(screen, model)
  let #(conversation_area, _) = layout.queue_body_layout(body_area, model)
  let transcript_panel = conversation_area
  layout.transcript_areas(layout.transcript_inner(transcript_panel), model).0
}

/// The transcript rows the frame shows in `area`, top first: exactly the
/// rows `render_transcript` paints, so a row's place in this list is its
/// distance in rows from the top of `area`.
///
/// ## Examples
///
/// ```gleam
/// let rows = render.transcript_window(model, area)
/// ```
@internal
pub fn transcript_window(model: Model, area: Rect) -> List(span.Line) {
  window(
    model.view.caches.rendered_rows,
    transcript_offset(model),
    area.size.height,
  )
}

// How many rows the viewport is above the newest: the reader's scroll plus
// the rows the pacing walk has not revealed yet.
fn transcript_offset(model: Model) -> Int {
  model.view.scroll_offset + tui_model.viewport_backlog(model)
}

/// Renders and formats render transcript row elements for the TUI surface.
fn render_transcript_row(
  buf: buffer.Buffer,
  area: Rect,
  line: span.Line,
  row: Int,
) -> buffer.Buffer {
  let position = geometry.Position(area.position.x, area.position.y + row)

  // Handle render transcript row branch dispatch.
  case line.spans {
    // A message's bar belongs to the margin column the transcript keeps to
    // its left, so it is painted there and the rest of the row is painted
    // where any row is. The transcript area always has that column
    // (`layout.transcript_inner`).
    [first, ..rest] if first.content == message_rows.margin_bar ->
      buffer.set_string(
        buf,
        geometry.Position(position.x - 1, position.y),
        first.content,
        first.style,
      )
      |> render_transcript_row(area, span.Line(..line, spans: rest), row)

    [first, ..]
      if first.style.bg == theme.user_background
      || first.style.bg == theme.raised
    -> {
      let width = span.line_width(line)

      // Appending padding used to make a colored row occupy the whole width,
      // so even centered and right-aligned rows started at the left edge.
      buf
      |> span.render_line(
        position,
        span.Line(..line, alignment: text.Left),
        area.size.width,
      )
      |> buffer.set_string(
        geometry.Position(position.x + width, position.y),
        string.repeat(" ", int.max(0, area.size.width - width)),
        first.style,
      )
    }
    _ -> span.render_line(buf, position, line, area.size.width)
  }
}

/// Renders and formats surface title elements for the TUI surface.
fn surface_title(model: Model) -> Option(String) {
  // Handle surface title branch dispatch.
  let surface = case model.view.help_open, model.view.notes_open {
    True, _ -> Some("help")
    False, True -> Some("agent notes")
    False, False -> None
  }

  option.map(surface, fn(surface) {
    " "
    <> surface
    <> " / "
    <> text_hygiene.single_line(model.shared.active_strand)
    <> " "
  })
}

/// Renders and formats transcript content elements for the TUI surface.
fn transcript_content(
  lines: List(Line),
  width: Int,
  strand: String,
) -> span.Text {
  lines
  |> list.flat_map(render_line(_, width, strand))
  |> span.text_new
}

/// Rows for one transcript line, wrapped to the pane and ready to paint.
///
/// The wrapping lives here rather than at the call sites because only this
/// function knows which bodies arrive already wrapped. A Markdown body is
/// wrapped at `markdown_room`, the room the mark leaves rather
/// than at the full pane, which is what seats a continuation row at the
/// gutter instead of the left margin; prefixing the mark brings those rows
/// back to exactly `width`. A second pass over them would re-measure every
/// span of every row to arrive at the rows it was handed, and the live stream
/// re-renders its whole body on every delta, so that pass was paid per token.
///
/// `strand` is the strand whose transcript the line belongs to, which names
/// an answer's heading (`◆ main`).
@internal
pub fn render_line(line: Line, width: Int, strand: String) -> List(span.Line) {
  case line.speaker {
    Assistant | Reasoning -> speaker_rows(line, width, strand)

    // A summarized block lays out its own rows to the pane: a clipped
    // header and at most `summary_rows` wrapped secondary rows. A second
    // wrap could only add rows the bound was there to prevent.
    SummarizedReasoning | SummarizedAdvice -> speaker_rows(line, width, strand)

    // A message wraps its body to the room its bar leaves, and its first
    // span is a bar painted in the margin, outside the row's width; a second
    // wrap would count that bar against the pane. The operator's turn wraps
    // each typed line under its mark, which a second wrap would undo.
    SentMessage | StrandMessage | PeerMessage | TriggerMessage | User ->
      speaker_rows(line, width, strand)

    // A program block cuts every row to its box; a wrap could only break
    // the box's right edge onto a row of its own. An image's row is cut to
    // the pane, so its key stays at the end of the one row.
    ProgramRunning | ProgramFailure | ProgramSettled | ImageRow(..) ->
      speaker_rows(line, width, strand)

    // Every other body is laid out against the full pane and has never been
    // measured, so it is wrapped on the way out.
    System
    | ToolGroup
    | ReasoningDigest
    | ToolCall
    | ToolResult
    | ToolDetail
    | ToolPatch
    | ToolFailure
    | Failure
    | Spacer -> speaker_rows(line, width, strand) |> markdown.wrap_lines(width)
  }
}

/// The cells a Markdown body of `speaker` is wrapped to inside a pane of
/// `width`: the pane less the speaker's mark, and never less than one.
///
/// The live tail wraps an answer in pieces, and every piece must be wrapped
/// at the width `render_line` would have used for the whole of it.
///
/// ## Examples
///
/// ```gleam
/// assert render.markdown_room(transcript_line.Assistant, 80) == 78
/// ```
@internal
pub fn markdown_room(speaker: Speaker, width: Int) -> Int {
  // Markdown is wrapped to this room rather than to the pane because the
  // wrap width and the prefix are a single decision. Row zero pays for the
  // whole mark and every later row pays for `speaker_gutter`, so a body
  // measured against the bare pane would overrun row zero, and a wrapper run
  // afterwards would answer that overrun by dropping the spilled words to
  // column zero — which is the two-left-edges bug itself. Measuring every row
  // against the widest of the two prefixes is what the fix costs: a
  // continuation row stops a few cells short of the pane, in exchange for one
  // left edge shared by a wrapped paragraph, a list and a fence alike. An
  // answer's mark sits on a heading row of its own, so each of its rows pays
  // only the gutter, which is the width of that mark.
  let #(mark, _) = speaker_mark(speaker, "")

  // The mark is measured in cells rather than codepoints for the same reason
  // `digest_row` measures it that way: a two-cell glyph counted as one would
  // leave row zero a cell short of the room it was promised and spill.
  int.max(1, width - text.cell_width(mark))
}

/// Turns wrapped Markdown rows of `speaker` into the rows `render_line`
/// paints.
///
/// An answer opens with a heading naming `strand`, `◆ main`, and its body
/// sits under it behind the gutter. Every other speaker's first row carries
/// its mark and every later row the gutter. `run` says whether `rows` begin
/// the line or continue rows already finished, which is what lets the live
/// tail finish the settled part of an answer once and the rest of it on
/// every frame. Every row is finished on its own, so finishing a list in two
/// runs gives the rows finishing it in one would.
///
/// ## Examples
///
/// ```gleam
/// let rows =
///   markdown.render("hello", 78)
///   |> markdown.wrap_lines(78)
///   |> render.finish_markdown_rows(
///     transcript_line.Assistant,
///     _,
///     live_tail.OpensLine,
///     "main",
///   )
/// ```
@internal
pub fn finish_markdown_rows(
  speaker: Speaker,
  rows: List(span.Line),
  run: live_tail.RowRun,
  strand: String,
) -> List(span.Line) {
  case speaker {
    // The heading is a row of its own, so the body's first row is indented
    // like every other: an answer has one left edge, two cells in, and a
    // run that opens the line differs from one that continues it only by
    // the heading above it.
    Assistant -> {
      let body =
        list.map(rows, fn(line) {
          span.Line(..line, spans: [
            span.span_plain(speaker_gutter),
            ..line.spans
          ])
        })

      // The session's own voice needs no name: the heading is drawn only
      // for another strand, whose answer would otherwise read as main's.
      case run, strand {
        live_tail.OpensLine, "main" -> body
        live_tail.OpensLine, _ -> [answer_heading(strand), ..body]
        live_tail.ContinuesLine, _ -> body
      }
    }
    Reasoning
    | System
    | ToolGroup
    | User
    | ReasoningDigest
    | SummarizedReasoning
    | SummarizedAdvice
    | ToolCall
    | ToolResult
    | ToolDetail
    | ToolPatch
    | ToolFailure
    | Failure
    | Spacer
    | SentMessage
    | StrandMessage
    | PeerMessage
    | TriggerMessage
    | ProgramRunning
    | ProgramFailure
    | ProgramSettled
    | ImageRow(..) -> marked_rows(speaker, rows, run)
  }
}

/// Renders and formats answer heading elements for the TUI surface.
fn answer_heading(strand: String) -> span.Line {
  span.line_new([
    span.span_styled("◆ ", theme.current_bold()),
    span.span_styled(
      text_hygiene.single_line(strand),
      style.new(theme.paper, style.Default, style.bold()),
    ),
  ])
}

/// Renders and formats marked rows elements for the TUI surface.
fn marked_rows(
  speaker: Speaker,
  rows: List(span.Line),
  run: live_tail.RowRun,
) -> List(span.Line) {
  let #(mark, mark_style) = speaker_mark(speaker, "")

  // Handle marked rows branch dispatch.
  let first = case run {
    live_tail.OpensLine -> mark
    live_tail.ContinuesLine -> speaker_gutter
  }

  let marked =
    list.index_map(rows, fn(line, index) {
      let span.Line(spans:, alignment:) = line

      // Handle marked rows branch dispatch.
      let prefix = case index == 0 {
        True -> first
        False -> speaker_gutter
      }

      span.Line(
        spans: [span.span_styled(prefix, mark_style), ..spans],
        alignment:,
      )
    })
  marked
}

/// Renders and formats speaker mark elements for the TUI surface.
fn speaker_mark(speaker: Speaker, text: String) -> #(String, style.Style) {
  case speaker {
    System -> #("◇ ", theme.quiet_text())

    // A tool group's heading folds its calls, so it takes the mark a reader
    // knows as "more inside"; `◇` stays the harness's own.
    ToolGroup -> #("▸ ", theme.quiet_text())
    User -> #("› ", theme.signal_bold())
    Assistant -> #("◆ ", theme.current_bold())
    Reasoning -> #("∴ Reasoning ", theme.quiet_text())
    ReasoningDigest -> #(markdown.digest_mark, theme.quiet_text())
    SummarizedReasoning -> #(summarized_mark, theme.quiet_text())
    SummarizedAdvice -> #("◇ ", theme.quiet_text())
    ToolCall ->
      case string.starts_with(text, "✓ ") {
        True -> #("✓ ", theme.success_text())
        False -> #("◐ ", theme.current_bold())
      }

    // A result hangs under its call, two cells in, and the call keeps the
    // gutter with its own glyph, the way Codex draws a step.
    ToolResult -> #("  └ ", theme.quiet_text())
    ToolDetail | ToolPatch -> #("  ", theme.quiet_text())
    ToolFailure -> #("■ ", theme.danger_text())
    Failure -> #("! error ", theme.danger_text())
    Spacer
    | SentMessage
    | StrandMessage
    | PeerMessage
    | TriggerMessage
    | ProgramRunning
    | ProgramFailure
    | ProgramSettled -> #("", theme.quiet_text())
    ImageRow(..) -> #("▣ ", theme.current_bold())
  }
}

/// Renders and formats speaker rows elements for the TUI surface.
fn speaker_rows(line: Line, width: Int, strand: String) -> List(span.Line) {
  let #(mark, mark_style) = speaker_mark(line.speaker, line.text)

  // Handle speaker rows branch dispatch.
  let body = case
    line.speaker == ToolCall && string.starts_with(line.text, "✓ ")
  {
    True -> string.drop_start(line.text, 2)
    False -> line.text
  }

  // Handle speaker rows branch dispatch.
  case line.speaker {
    // The operator's turn is its own text in a shaded band, opened by the
    // prompt's mark and wrapped under itself; the band, not a title row,
    // says who wrote it. Each source line is wrapped on its own, so the
    // operator's line breaks and indentation stay where they were typed.
    User -> {
      let body_style =
        style.new(theme.paper, theme.user_background, style.none())
      let mark_style =
        style.new(theme.signal, theme.user_background, style.bold())
      let room = int.max(1, width - 2)
      let rows =
        line.text
        |> text_hygiene.multiline
        |> string.split("\n")
        |> list.flat_map(fn(text) {
          markdown.wrap_line(span.line_plain(text), room)
        })
        |> list.index_map(fn(row, index) {
          // Handle speaker rows branch dispatch.
          let prefix = case index == 0 {
            True -> span.span_styled("› ", mark_style)
            False -> span.span_styled(speaker_gutter, body_style)
          }

          span.Line(..row, spans: [
            prefix,
            ..list.map(row.spans, fn(value) {
              span.Span(..value, style: body_style)
            })
          ])
        })
      list.append(rows, [span.line_plain("")])
    }

    // The live tail builds these rows in pieces from the same three calls
    // (`live_tail`), so they are the only way an answer becomes rows.
    Assistant | Reasoning -> {
      let room = markdown_room(line.speaker, width)
      markdown.render(line.text, room)
      |> markdown.wrap_lines(room)
      |> finish_markdown_rows(line.speaker, _, live_tail.OpensLine, strand)
    }
    ToolPatch -> markdown.diff(line.text)

    // The spacer is a row and nothing else: the fold that placed it has
    // already decided it belongs here, so there is no mark to draw and
    // nothing to wrap.
    Spacer -> [span.line_plain("")]

    // A digest stands in for a whole reasoning block, and the one property
    // it has to keep is its height: the collapsed live row and the
    // collapsed settled row are the same row with different words in it.
    // So it is drawn literally, with no blank above or below it and no
    // Markdown pass which could answer a stray fence with a second row.
    ReasoningDigest -> [digest_row(line.text, mark, mark_style, width)]

    // A summarized reasoning block is its clipped header and the summary
    // beneath it, with no blank of its own, like the digest it replaces: the
    // live and settled forms show the same summary and so the same rows.
    SummarizedReasoning -> summarized_rows(line.text, mark, mark_style, width)

    // A message between agents draws its heading from the speaker and its
    // body as body (`message_rows`).
    SentMessage | StrandMessage | PeerMessage | TriggerMessage ->
      message_rows.rows(line.speaker, line.text, width)

    // A program awaiting its result, one that failed and one that completed
    // are titled blocks (`program_rows`).
    ProgramRunning | ProgramFailure | ProgramSettled ->
      program_rows.rows(line.speaker, line.text, width)

    // An image's row names it and the key that opens it; a second row, when
    // the projection gives one, says why the picture itself is not drawn.
    ImageRow(..) -> image_rows(line.text, mark, mark_style, width)

    // Advice closes with a blank like every other system row.
    SummarizedAdvice ->
      summarized_rows(line.text, mark, mark_style, width)
      |> list.append([span.line_plain("")])

    ToolDetail ->
      markdown.render_detail(line.text, width - string.length(mark))
      |> prefix_rendered_lines(mark, mark_style)
    System | ToolGroup | ToolCall | ToolResult | ToolFailure | Failure ->
      body
      |> text_hygiene.multiline
      |> string.split("\n")
      |> list.index_map(fn(text, index) {
        // Handle speaker rows branch dispatch.
        let prefix = case index == 0 {
          True -> mark
          False -> speaker_gutter
        }

        span.line_new([
          span.span_styled(prefix, mark_style),
          span.span_plain(text),
        ])
      })
      |> list.append(case transcript_lines.closes_bare(line.speaker) {
        True -> []
        False -> [span.line_plain("")]
      })
  }
}

/// The key an image's row offers, at the end of its words.
pub const image_key = "o opens externally"

/// Renders and formats image rows elements for the TUI surface.
fn image_rows(
  text: String,
  mark: String,
  mark_style: style.Style,
  width: Int,
) -> List(span.Line) {
  // Handle image rows branch dispatch.
  let #(words, note) = case string.split_once(text, "\n") {
    Ok(#(words, note)) -> #(words, Some(note))
    Error(Nil) -> #(text, None)
  }

  let room = int.max(0, width - 2 - 3 - string.length(image_key))
  let words = text.truncate(text_hygiene.single_line(words), room, "…")
  let first =
    span.line_new([
      span.span_styled(mark, mark_style),
      span.span_styled(
        words,
        style.new(theme.paper, style.Default, style.none()),
      ),
      span.span_styled("   " <> image_key, theme.quiet_text()),
    ])

  // Handle image rows branch dispatch.
  case note {
    Some(note) -> [
      first,
      span.line_new([
        span.span_styled(
          speaker_gutter <> text_hygiene.single_line(note),
          theme.quiet_text(),
        ),
      ]),
    ]
    None -> [first]
  }
}

/// The mark a summarized reasoning block's header row opens with. The
/// words "(summarized)" are the attribution: what follows beneath is the
/// summarizer's text, not the model's reasoning.
pub const summarized_mark = "∴ Reasoning (summarized)"

/// Renders and formats summarized rows elements for the TUI surface.
fn summarized_rows(
  text: String,
  mark: String,
  mark_style: style.Style,
  width: Int,
) -> List(span.Line) {
  // Handle summarized rows branch dispatch.
  let #(header, summary) = case string.split_once(text, "\n") {
    Ok(halves) -> halves
    Error(Nil) -> #(text, "")
  }

  [digest_row(header, mark, mark_style, width), ..summary_rows(summary, width)]
}

/// Renders and formats summary rows elements for the TUI surface.
fn summary_rows(summary: String, width: Int) -> List(span.Line) {
  let room = width - 2
  let words =
    summary
    |> text_hygiene.single_line
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  use <- bool.guard(when: room <= 0 || words == [], return: [])

  let rows =
    words
    |> list.fold([], fn(rows, word) {
      let word = text.truncate(word, room, "…")

      // Handle summary rows branch dispatch.
      case rows {
        [current, ..earlier] ->
          case text.cell_width(current) + 1 + text.cell_width(word) <= room {
            True -> [current <> " " <> word, ..earlier]
            False -> [word, ..rows]
          }
        [] -> [word]
      }
    })
    |> list.reverse
  let kept = list.take(rows, transcript_lines.summary_rows)

  // Handle summary rows branch dispatch.
  let kept = case list.drop(rows, transcript_lines.summary_rows) {
    [] -> kept
    [_, ..] -> ellipsized(kept, room)
  }

  list.map(kept, fn(row) {
    span.line_new([span.span_styled("  " <> row, theme.quiet_text())])
  })
}

/// Renders and formats ellipsized elements for the TUI surface.
fn ellipsized(rows: List(String), room: Int) -> List(String) {
  case list.reverse(rows) {
    [last, ..earlier] ->
      list.reverse([text.truncate(last <> "…", room, "…"), ..earlier])
    [] -> []
  }
}

/// Renders and formats digest row elements for the TUI surface.
fn digest_row(
  text: String,
  mark: String,
  mark_style: style.Style,
  width: Int,
) -> span.Line {
  let body = text_hygiene.single_line(text)
  let room = width - text.cell_width(mark)

  // Handle digest row branch dispatch.
  let #(opening, hint) = case
    string.ends_with(body, transcript_lines.expand_hint)
  {
    True -> #(
      string.drop_end(body, string.length(transcript_lines.expand_hint)),
      transcript_lines.expand_hint,
    )
    False -> #(body, "")
  }

  let for_opening = room - text.cell_width(hint)

  // Handle digest row branch dispatch.
  let clipped = case for_opening > 0 {
    True -> text.truncate(opening, for_opening, "…") <> hint
    False -> text.truncate(body, room, "…")
  }

  span.line_new([
    span.span_styled(mark, mark_style),
    span.span_plain(clipped),
  ])
}

// The cells every row of a block after its first is indented by.
//
// A speaker mark is a heading, not a left edge. Repeating its whole width
// under a message's second paragraph, list or fence left that body
// hanging in from the margin while the first paragraph's own wrapped rows
// fell back to column zero, so one message had two left edges and neither was
// the glyph's. Every mark this transcript draws opens with a glyph and a
// space, so two cells is the one column all of them can share, and a list's
// own nesting is then measured from it.
const speaker_gutter = "  "

/// Renders and formats prefix rendered lines elements for the TUI surface.
fn prefix_rendered_lines(
  lines: List(span.Line),
  mark: String,
  mark_style: style.Style,
) -> List(span.Line) {
  lines
  |> list.index_map(fn(line, index) {
    let span.Line(spans:, alignment:) = line

    // Handle prefix rendered lines branch dispatch.
    let prefix = case index == 0 {
      True -> mark
      False -> speaker_gutter
    }

    span.Line(
      spans: [span.span_styled(prefix, mark_style), ..spans],
      alignment:,
    )
  })
}

/// The slash-command help text, as shown when the help surface is open.
@internal
pub fn help_content() -> span.Text {
  let command_lines =
    command.help_text()
    |> string.split("\n")
    |> list.map(fn(line) {
      case string.split_once(line, " ") {
        Ok(#(name, rest)) ->
          span.line_new([
            span.span_styled(name, theme.signal_bold()),
            span.span_plain(" " <> rest),
          ])
        Error(Nil) -> span.line_plain(line)
      }
    })
  span.text_new([
    span.line_new([
      span.span_styled("SLASH COMMANDS", theme.current_bold()),
      span.span_styled(" · press esc to close", theme.quiet_text()),
    ]),
    span.line_plain(""),
    ..command_lines
  ])
}

/// Renders and formats agent detail content elements for the TUI surface.
fn agent_detail_content(model: Model, inspector: agents.Inspector) {
  let selected = inspector.selected
  let message = inspector.message
  let scroll = inspector.scroll

  // Handle agent detail content branch dispatch.
  case inspector.detail {
    agents.Overview -> None
    agents.Messages -> {
      let messages = model.shared.agent_messages
      Some(fn(area: Rect) {
        messages
        |> agent_messages.for_strand(selected)
        |> agent_message_panel.render(message, scroll, area)
        |> fn(rendered) { rendered.lines }
      })
    }
    agents.Notes ->
      Some(fn(area: Rect) { notes_content(model, area, selected).lines })
    agents.Collaboration -> {
      let captured = model.shared.captured
      Some(fn(area: Rect) {
        case captured {
          Some(#(cut, view)) ->
            collaboration_view.lines(
              view,
              cut.window,
              selected,
              area.size.width,
            )
          None -> [span.line_plain("Collaboration capture unavailable")]
        }
      })
    }
  }
}

/// Renders and formats notes content elements for the TUI surface.
fn notes_content(model: Model, area: Rect, target: String) -> span.Text {
  let rows = prepared_notes(model, target, area)
  let context = note_context(model, target)
  note_panel.render(
    rows,
    model.view.note_selected,
    model.view.note_scroll,
    context,
    area,
  )
}

/// The notes panel's rows for `target`, wrapped to the panel width with
/// the selected note marked.
@internal
pub fn prepared_notes(
  model: Model,
  target: String,
  area: Rect,
) -> List(note_panel.Row) {
  let width = note_panel.body_width(area)

  // Handle prepared notes branch dispatch.
  case model.shared.note_board {
    Some(board) if board.strand == target -> {
      let chosen = selected_note(model, board)
      list.map(board.notes, fn(note) {
        // Handle prepared notes branch dispatch.
        let extent = case note.extent {
          notes_view.Complete -> "Complete"
          notes_view.Excerpt -> "Excerpt"
        }

        // Handle prepared notes branch dispatch.
        let body = case chosen == Some(note.key) {
          False -> []
          True -> {
            // Handle prepared notes branch dispatch.
            let value = case model.view.note_mode, note.extent {
              note_panel.Raw, notes_view.Complete -> raw_note_line(note.text)
              note_panel.Readable, notes_view.Complete ->
                Line(ToolDetail, notes_view.readable_note(note))
              note_panel.Raw, notes_view.Excerpt
              | note_panel.Readable, notes_view.Excerpt
              -> Line(ToolResult, note.text)
            }

            transcript_content([value], width, target).lines
          }
        }

        note_panel.Row(
          key: note.key,
          seq: note.seq,
          excerpt: transcript_lines.compact(notes_view.summary(note), 48),
          extent:,
          relation: note_turn_relation(note.seq, model, target),
          body:,
        )
      })
    }
    Some(_) | None -> historical_note_rows(model, target, width)
  }
}

/// Renders and formats historical note rows elements for the TUI surface.
fn historical_note_rows(model: Model, target: String, width: Int) {
  case historical_note_payload(model, target) {
    None -> []
    Some(payload) -> [
      note_panel.Row(
        key: "historical run-start digest",
        seq: 0,
        excerpt: transcript_lines.compact(notes_view.historical(payload), 48),
        extent: "Historical",
        relation: " · not a current read",
        body: transcript_content(
          [
            case model.view.note_mode {
              note_panel.Raw ->
                Line(ToolDetail, "```text\n" <> payload <> "\n```")
              note_panel.Readable ->
                Line(ToolDetail, notes_view.historical(payload))
            },
          ],
          width,
          target,
        ).lines,
      ),
    ]
  }
}

/// Renders and formats note context elements for the TUI surface.
fn note_context(model: Model, target: String) -> List(String) {
  case model.shared.note_board {
    Some(board) if board.strand == target -> [
      "notes for "
        <> target
        <> " · read at revision "
        <> int.to_string(board.as_of),
      note_read_status(board, model),
      note_compact_status(board, model),
    ]
    Some(_) -> missing_note_context(model, target)
    None ->
      case historical_note_payload(model, target) {
        Some(_) -> ["Historical run-start digest · r fetches current notes"]
        None ->
          case model.view.overlay {
            AgentInspector(_) -> [
              "no agent notes are available for " <> target <> " · r refresh",
            ]
            NoOverlay
            | ModelSelector(_)
            | GoalInspector(_)
            | DaemonSelector(_)
            | PeerLinkManager(_)
            | AccessManager(_)
            | ProposalReview(_)
            | EvolutionReview(_)
            | MemoryOverview(_)
            | ProjectScreen(_)
            | Waiting(_)
            | ApprovalInspector(_) -> ["No observed notes for " <> target]
          }
      }
  }
}

/// Renders and formats missing note context elements for the TUI surface.
fn missing_note_context(model: Model, target: String) -> List(String) {
  case model.view.overlay {
    AgentInspector(_) -> [
      "no agent notes are available for " <> target <> " · r refresh",
    ]
    NoOverlay
    | ModelSelector(_)
    | GoalInspector(_)
    | DaemonSelector(_)
    | PeerLinkManager(_)
    | AccessManager(_)
    | ProposalReview(_)
    | EvolutionReview(_)
    | MemoryOverview(_)
    | ProjectScreen(_)
    | Waiting(_)
    | ApprovalInspector(_) -> ["No observed notes for " <> target]
  }
}

/// Renders and formats note compact status elements for the TUI surface.
fn note_compact_status(board: notes_view.Board, model: Model) -> String {
  // Handle note compact status branch dispatch.
  let freshness = case model.shared.captured {
    Some(#(cut, _)) if cut.next_seq - 1 > board.as_of -> "stale · "
    _ -> "current read · "
  }

  // Handle note compact status branch dispatch.
  let omitted = case board.total - list.length(board.notes) {
    count if count > 0 -> int.to_string(count) <> " more notes omitted · "
    _ -> ""
  }

  freshness <> omitted <> "↑/↓ or [/] select · r refresh · Ctrl+g readable/raw"
}

/// Renders and formats historical note payload elements for the TUI surface.
fn historical_note_payload(model: Model, target: String) -> Option(String) {
  model.shared.records
  |> list.find_map(fn(record) {
    let protocol.EntryRecord(strand:, entry:) = record

    // Handle historical note payload branch dispatch.
    case strand == target, entry {
      True, entry.MessageEntry(message: value, ..) ->
        transcript_lines.agent_notes_payload(value) |> option.to_result(Nil)
      _, _ -> Error(Nil)
    }
  })
  |> result.map(Some)
  |> result.unwrap(None)
}

/// Renders and formats note read status elements for the TUI surface.
fn note_read_status(board: notes_view.Board, model: Model) -> String {
  case model.shared.captured {
    Some(#(cut, _)) if cut.next_seq - 1 > board.as_of ->
      "Session advanced since this read · r refreshes. Saved plans may need correction."
    _ ->
      "Last observed note values. Saved plans may need correction as work progresses."
  }
}

/// Renders and formats note turn relation elements for the TUI surface.
fn note_turn_relation(seq: Int, model: Model, target: String) -> String {
  // Handle note turn relation branch dispatch.
  case model.shared.captured {
    None -> ""
    Some(#(_, view)) -> {
      let started = {
        use current <- result.try(dict.get(view.operations, target))
        list.find(view.cells, fn(cell) {
          cell.namespace == register.OpMeta && cell.key == current
        })
      }

      // Handle note turn relation branch dispatch.
      case started {
        Ok(cell) if seq < cell.seq -> " · written before current turn"
        _ -> ""
      }
    }
  }
}

/// Renders and formats raw note line elements for the TUI surface.
fn raw_note_line(text: String) -> Line {
  case json.parse(text) {
    Ok(value) ->
      Line(
        ToolDetail,
        "```json\n" <> transcript_lines.pretty_json(value, 0) <> "\n```",
      )
    Error(_) -> Line(ToolResult, text)
  }
}

/// The key of the selected note on `board`, falling back to the first note
/// when the recorded selection is no longer on the board.
@internal
pub fn selected_note(model: Model, board: notes_view.Board) -> Option(String) {
  case
    list.find(board.notes, fn(note) {
      Some(note.key) == model.view.note_selected
    })
  {
    Ok(note) -> Some(note.key)
    Error(Nil) ->
      list.first(board.notes)
      |> result.map(fn(note) { note.key })
      |> option.from_result
  }
}

/// Renders and formats render footer elements for the TUI surface.
fn render_footer(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  use <- bool.lazy_guard(!model.shared.details_expanded, fn() {
    render_compact_footer(buf, area, model)
  })
  let #(project, model_name, usage, status, combined) = footer_sections(model)

  // Handle render footer branch dispatch.
  case area.size.height {
    1 -> render_single_footer(buf, area, project, usage, combined)
    2 -> render_stacked_footer(buf, area, project, model_name, usage, status)
    _ -> render_split_footer(buf, area, project, model_name, usage, status)
  }
}

/// Renders and formats render compact footer elements for the TUI surface.
fn render_compact_footer(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  // The outlook leads the line when present. The footer truncates from the
  // right, so placing it after cost hid the only forward-looking reading at
  // ordinary terminal widths.
  let pieces =
    [
      model.view.cache_outlook,
      text_hygiene.single_line(model.shared.notice),
      text_hygiene.single_line(model.shared.current_model),
      context_view.footer(model.shared.context),
      transcript_lines.cost_words(model.shared.usage),
      remote_usage_words.line(model.shared.remote_usage),
      sessions_hint(
        text_area.value(model.view.input),
        model.shared.attachments,
        model.view.daemon_host,
      ),
    ]
    |> list.filter(fn(piece) { piece != "" })
  let status = agents.summary_rows(layout.displayed_agents(model))

  // Handle render compact footer branch dispatch.
  case area.size.height > 1 {
    True ->
      paragraph.render_styled(
        buf,
        area,
        list.map([fit_pieces(pieces, area.size.width - 1), status], fn(row) {
          span.line_new([
            span.span_styled(
              text.truncate(" " <> row, area.size.width, "…"),
              theme.footer_text(),
            ),
          ])
        }),
      )
    False -> {
      let left_width = int.max(0, area.size.width - text.cell_width(status) - 3)
      let row =
        " "
        <> text.pad_right(fit_pieces(pieces, left_width), left_width)
        <> "  "
        <> status
      paragraph.render_styled(buf, area, [
        span.line_new([span.span_styled(row, theme.footer_text())]),
      ])
    }
  }
}

/// Names the key that opens the session picker, while that key would.
///
/// Left opens the picker only from an empty composer with no pending paste
/// and with daemon control, so the hint needs all three and vanishes the
/// moment Left goes back to moving the cursor. It is drawn in the compact
/// footer only, as its last piece and so the first a narrow terminal drops;
/// the Ctrl+G footer spends its row on accounting.
/// The attachments and control are generic because only their presence is
/// read.
///
/// ## Examples
///
/// ```gleam
/// assert render.sessions_hint("", [], Some(host)) == "← sessions"
/// assert render.sessions_hint("draft", [], Some(host)) == ""
/// ```
@internal
pub fn sessions_hint(
  draft: String,
  attachments: List(attachment),
  control: Option(host),
) -> String {
  case draft, attachments, control {
    "", [], Some(_) -> "← sessions"
    _, _, _ -> ""
  }
}

/// Joins footer pieces with ` · ` while they fit, in order, and stops at the
/// first that does not. A piece is either shown whole or not at all, so a
/// figure is never cut through the middle; only a first piece too long for
/// the whole width is truncated, since an empty section says less.
///
/// ## Examples
///
/// ```gleam
/// assert render.fit_pieces(["ctx ~5%", "est $0.00", "in 812k"], 20)
///   == "ctx ~5% · est $0.00"
/// assert render.fit_pieces(["a long first piece"], 8) == "a long …"
/// ```
@internal
pub fn fit_pieces(pieces: List(String), limit: Int) -> String {
  case pieces {
    [] -> ""
    [first, ..rest] ->
      case text.cell_width(first) <= limit {
        False -> text.truncate(first, int.max(0, limit), "…")
        True -> fit_rest(rest, limit, first)
      }
  }
}

/// Renders and formats fit rest elements for the TUI surface.
fn fit_rest(pieces: List(String), limit: Int, taken: String) -> String {
  // Handle fit rest branch dispatch.
  case pieces {
    [] -> taken
    [next, ..rest] -> {
      let longer = taken <> " · " <> next

      // Handle fit rest branch dispatch.
      case text.cell_width(longer) <= limit {
        True -> fit_rest(rest, limit, longer)
        False -> taken
      }
    }
  }
}

/// Renders and formats footer sections elements for the TUI surface.
fn footer_sections(
  model: Model,
) -> #(span.Line, span.Line, span.Line, span.Line, span.Line) {
  let project_text =
    model.view.workspace |> workspace.label |> text_hygiene.single_line
  let model_text = text_hygiene.single_line(model.shared.current_model)
  let status_text = model |> model_footer_status |> text_hygiene.single_line
  let project =
    span.line_new([
      span.span_styled(
        " "
          <> transcript_lines.compact(
          project_text,
          footer_project_limit(layout.column_width(model)),
        )
          <> " ",
        theme.footer_text(),
      ),
    ])
  let model_name =
    span.line_new([
      span.span_styled(
        " " <> transcript_lines.compact(model_text, 28) <> " ",
        theme.footer_text(),
      ),
    ])

  // The detailed usage row is whole pieces in priority order. One that does
  // not fit is dropped from the right rather than cut, because an ellipsis
  // through the middle of `cache 1.2m/40k` hid the very figures the
  // expanded footer exists to show.
  let rate =
    transcript_lines.output_rate_label(session_model.output_rate_tps(
      model.shared,
    ))
  let #(cache, spend) =
    transcript_lines.usage_pieces(model.shared.usage, model.view.cache_outlook)
  let usage =
    span.line_new([
      span.span_styled(
        " "
          <> fit_pieces(
          [
            cache,
            context_view.footer(model.shared.context),
            ..list.append(
              after_cost(spend, remote_pieces(model.shared.remote_usage)),
              rate,
            )
          ],
          footer_usage_limit(layout.column_width(model)),
        )
          <> " ",
        theme.footer_text(),
      ),
    ])
  let status =
    span.line_new([
      span.span_styled(" " <> status_text <> " ", theme.footer_text()),
    ])
  let combined =
    span.line_new([
      span.span_styled(
        " "
          <> transcript_lines.compact(model_text, 28)
          <> " · "
          <> status_text
          <> " ",
        theme.footer_text(),
      ),
    ])
  #(project, model_name, usage, status, combined)
}

// Pieces of the spend row with `extra` placed straight after the cost, which is
// the first of them. The row keeps whole pieces in priority order and drops from
// the right, so spend elsewhere outranks the in and out counts that fill the
// remaining cells.
fn after_cost(spend: List(String), extra: List(String)) -> List(String) {
  case spend {
    [cost, ..rest] -> [cost, ..list.append(extra, rest)]
    [] -> extra
  }
}

// The spend of children on other orchestrators as footer pieces: none for a
// session without such a child, so the row is what it was.
fn remote_pieces(entries: List(remote_usage.RemoteUsage)) -> List(String) {
  case remote_usage_words.line(entries) {
    "" -> []
    words -> ["remote " <> words]
  }
}

/// Renders and formats model footer status elements for the TUI surface.
fn model_footer_status(model: Model) -> String {
  footer_status(
    agents.summary_rows(layout.displayed_agents(model)),
    model.shared.notice,
    footer_status_limit(layout.column_width(model)),
  )
}

/// Preserves transient operator feedback beside the agent summary, within
/// the cells the footer's layout leaves it.
///
/// ## Examples
///
/// ```gleam
/// assert tui.footer_status("0 live", "copied 2 lines", 40)
///   == "0 live · copied 2 lines"
/// ```
@internal
pub fn footer_status(
  agent_summary: String,
  notice: String,
  limit: Int,
) -> String {
  let safe_summary = text_hygiene.single_line(agent_summary)
  let safe_notice = text_hygiene.single_line(notice)

  // An empty notice adds nothing, not a dangling separator.
  case safe_notice == "" || string.starts_with(safe_notice, "model: ") {
    True -> transcript_lines.compact(safe_summary, limit)
    False ->
      transcript_lines.compact(safe_summary <> " · " <> safe_notice, limit)
  }
}

/// The cells the footer's workspace label may take at a terminal width.
///
/// On one row the label shares the row with usage and the model, so its
/// cap holds. On two or three rows it shares the primary row with the model
/// alone, and every column past the two caps is otherwise idle: a long
/// `path (branch)` cut to sixty-eight cells beside fifty blank ones was the
/// same fixed cap outliving its reason that `footer_status_limit` retired.
///
/// ## Examples
///
/// ```gleam
/// assert tui.footer_project_limit(213) == 68
/// assert tui.footer_project_limit(150) == 118
/// ```
@internal
pub fn footer_project_limit(width: Int) -> Int {
  let floor = layout.footer_project_cells - 2

  // Handle footer project limit branch dispatch.
  case layout.footer_rows(width) {
    1 -> floor
    _ -> int.max(floor, width - layout.footer_model_cells - 2)
  }
}

/// The cells the footer status may take at a terminal width.
///
/// The row count is decided from fixed caps so it cannot flap with the
/// notice text, and the status keeps the cap's forty cells as a floor. A
/// terminal wider than the single row needs hands the status every spare
/// cell, because a notice such as `steer captured; waiting for stop` cut
/// to forty cells on a 246-column screen was the fixed cap outliving its
/// reason. On two rows the status shares its row with usage; on three it
/// has the row to itself.
///
/// ## Examples
///
/// ```gleam
/// assert tui.footer_status_limit(213) == 40
/// assert tui.footer_status_limit(246) == 73
/// ```
@internal
pub fn footer_status_limit(width: Int) -> Int {
  let floor = layout.footer_status_cells - 2

  // Handle footer status limit branch dispatch.
  case layout.footer_rows(width) {
    1 -> floor + width - layout.footer_single_row_cells()
    2 -> int.max(floor, width - layout.footer_usage_cells - 2)
    _ -> int.max(floor, width - 2)
  }
}

/// The cells the footer's cumulative usage may take at a terminal width.
///
/// On one and two rows the section shares its row with others and the fixed
/// cap is what keeps the row count decidable from the width alone. On three
/// rows the usage has the row to itself and that row can be narrower than
/// the cap, so the cap comes down to the width: at fifty columns a cap of
/// sixty-eight never fired, and the render buffer clipped the last digit of
/// `cache 0/0` with no ellipsis to say anything had been dropped.
///
/// ## Examples
///
/// ```gleam
/// assert tui.footer_usage_limit(213) == 68
/// assert tui.footer_usage_limit(50) == 48
/// ```
@internal
pub fn footer_usage_limit(width: Int) -> Int {
  let cap = layout.footer_usage_cells - 2

  // Handle footer usage limit branch dispatch.
  case layout.footer_rows(width) {
    1 | 2 -> cap
    _ -> int.min(cap, width - 2)
  }
}

/// Renders and formats render single footer elements for the TUI surface.
fn render_single_footer(
  buf: buffer.Buffer,
  area: Rect,
  left: span.Line,
  usage: span.Line,
  right: span.Line,
) -> buffer.Buffer {
  let bar =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([left])
    |> statusbar.with_center([usage])
    |> statusbar.with_right([right])
  statusbar.render(buf, area, bar)
}

/// Renders and formats render stacked footer elements for the TUI surface.
fn render_stacked_footer(
  buf: buffer.Buffer,
  area: Rect,
  project: span.Line,
  model_name: span.Line,
  usage: span.Line,
  status: span.Line,
) -> buffer.Buffer {
  let primary =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([project])
    |> statusbar.with_right([model_name])
  let usage_bar =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([usage])
    |> statusbar.with_right([status])

  // Handle render stacked footer branch dispatch.
  case geometry.split_v(area, [Length(1), Length(1)]) {
    [primary_area, usage_area] ->
      buf
      |> statusbar.render(primary_area, primary)
      |> statusbar.render(usage_area, usage_bar)
    _ -> statusbar.render(buf, area, primary)
  }
}

/// Renders and formats render split footer elements for the TUI surface.
fn render_split_footer(
  buf: buffer.Buffer,
  area: Rect,
  project: span.Line,
  model_name: span.Line,
  usage: span.Line,
  status: span.Line,
) -> buffer.Buffer {
  let primary =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([project])
    |> statusbar.with_right([model_name])
  let usage_bar =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([usage])
  let status_bar =
    statusbar.statusbar_new()
    |> statusbar.with_style(theme.paper, theme.graphite)
    |> statusbar.with_left([status])

  // Handle render split footer branch dispatch.
  case geometry.split_v(area, [Length(1), Length(1), Length(1)]) {
    [primary_area, usage_area, status_area] ->
      buf
      |> statusbar.render(primary_area, primary)
      |> statusbar.render(usage_area, usage_bar)
      |> statusbar.render(status_area, status_bar)
    _ -> statusbar.render(buf, area, primary)
  }
}

/// Renders and formats repaint canvas elements for the TUI surface.
fn repaint_canvas(screen: Rect, phase: Bool) -> buffer.Buffer {
  // The buffer's default already represents every blank cell. The old bulk
  // fill materialized the whole grid even though its one-character row only
  // changed the first column. Keep the default sparse and write that column
  // only in the alternate phase, preserving the existing diff markers.
  let blank = buffer.buffer_new(screen)

  // Handle repaint canvas branch dispatch.
  case phase {
    False -> blank
    True ->
      int.range(0, screen.size.height, blank, fn(buf, row) {
        buffer.set_string(
          buf,
          geometry.Position(screen.position.x, screen.position.y + row),
          " ",
          style.new(style.Default, style.Default, style.dim()),
        )
      })
  }
}

/// Draws the open asks in the rows above the composer.
///
/// The card is part of the layout and not an overlay, so it is drawn with the
/// panels beneath any overlay, and a model with no open ask has an empty area
/// and draws nothing.
fn render_ask_card(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  // An empty area means no ask is open or the screen is too short for one.
  case area.size.height > 0 {
    True ->
      ask_panel.render(buf, area, model.view.asks, model.shared.clock_offset)
    False -> buf
  }
}

/// Renders and formats render pending band elements for the TUI surface.
fn render_pending_band(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  // The band's rows start one cell in from the frame's side, where the
  // prompt's own text starts, rather than against the border.
  let area =
    geometry.rect_new(
      area.position.x + 1,
      area.position.y,
      int.max(0, area.size.width - 1),
      area.size.height,
    )
  paragraph.render_styled(
    buf,
    area,
    list.map(layout.composer_status_lines(model), fn(status) {
      span.line_new([
        span.span_styled(
          transcript_lines.compact(status, area.size.width),
          theme.quiet_text(),
        ),
      ])
    }),
  )
}

/// Renders and formats input title keys elements for the TUI surface.
fn input_title_keys(model: Model) -> String {
  case model.view.overlay, model.view.strip_focus {
    AgentInspector(agents.Inspector(focus: agents.Browsing, ..)), _ ->
      " w writes · Enter opens agent "
    _, agent_strip.Browsing(_) ->
      case layout.rail_lists_strands(model) {
        True -> ""
        False -> " ↑↓ select agent · Enter opens · x stops · Esc back "
      }
    _, agent_strip.Composing -> layout.input_keys(model).0
  }
}

/// Renders and formats recipient label elements for the TUI surface.
fn recipient_label(model: Model) -> String {
  model.shared.active_strand
  |> text_hygiene.single_line
  |> string.reverse
  |> text.truncate(int.max(8, int.min(32, layout.column_width(model) / 3)), "…")
  |> string.reverse
}

/// Renders and formats render paste chip elements for the TUI surface.
fn render_paste_chip(
  buf: buffer.Buffer,
  area: Rect,
  attachments: List(composer.Attachment),
) -> buffer.Buffer {
  let rows = composer.preview_lines(attachments)
  let lines =
    rows
    |> list.take(area.size.height)
    |> list.map(fn(row) {
      let truncated = text.truncate(row, int.max(0, area.size.width - 2), "…")
      span.line_new([
        span.span_styled("[" <> truncated <> "]", theme.signal_bold()),
      ])
    })
  paragraph.render_styled(buf, area, lines)
}

/// Renders and formats render command palette elements for the TUI surface.
fn render_command_palette(
  buf: buffer.Buffer,
  body: Rect,
  model: Model,
) -> buffer.Buffer {
  let suggestions =
    command.suggestions_with_skills(
      text_area.value(model.view.input),
      model.shared.skills,
    )

  // Handle render command palette branch dispatch.
  case suggestions, model.view.overlay {
    [], _
    | _, ModelSelector(_)
    | _, AgentInspector(_)
    | _, GoalInspector(_)
    | _, DaemonSelector(_)
    | _, PeerLinkManager(_)
    | _, AccessManager(_)
    | _, ProposalReview(_)
    | _, EvolutionReview(_)
    | _, MemoryOverview(_)
    | _, ProjectScreen(_)
    | _, Waiting(_)
    | _, ApprovalInspector(_)
    -> buf
    _, NoOverlay -> {
      let width = int.max(1, int.min(72, body.size.width - 4))
      let height = int.max(1, int.min(10, list.length(suggestions) + 2))
      let selected =
        int.min(model.view.command_selected, list.length(suggestions) - 1)
      let offset = int.max(0, selected - { height - 3 })

      // Create bounded card area positioned above composer.
      let area =
        geometry.rect_new(
          body.position.x + 2,
          geometry.bottom(body) - height,
          width,
          height,
        )
      let frame =
        block.block_new()
        |> block.with_border(block.Rounded)
        |> block.with_colors(theme.signal, theme.graphite)
        |> block.with_bg_fill
        |> block.with_title_styled(
          [
            span.span_styled(" commands ", theme.overlay_signal()),
          ],
          block.Top,
        )

      // Render visible suggestion lines.
      let lines =
        suggestions
        |> list.drop(offset)
        |> list.take(height - 2)
        |> list.index_map(fn(suggestion, relative) {
          let command.Suggestion(command: name, description:, ..) = suggestion
          let is_selected = offset + relative == selected
          let signal = theme.overlay_signal()
          let current = theme.overlay_current()
          let quiet = theme.overlay_quiet()
          span.line_new([
            span.span_styled(
              case is_selected {
                True -> "▸ "
                False -> "  "
              },
              case is_selected {
                True -> signal
                False -> quiet
              },
            ),
            span.span_styled(name, case is_selected {
              True -> signal
              False -> current
            }),
            span.span_styled("  " <> description, quiet),
          ])
        })
      buf
      |> buffer.clear(area)
      |> block.render(area, frame)
      |> paragraph.render_styled(block.inner(area, frame), lines)
    }
  }
}

/// Whether the goal panel may start a new goal command, or is waiting on
/// one already sent.
@internal
pub fn goal_availability(model: Model) -> focused_goal_panel.Availability {
  case model.shared.goal_request {
    Some(_) -> focused_goal_panel.Pending
    None -> focused_goal_panel.Ready
  }
}

/// Renders and formats render todo panel elements for the TUI surface.
fn render_todo_panel(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  // Handle render todo panel branch dispatch.
  case layout.todo_board(model), area.size.height {
    None, _ | _, 0 -> buf
    Some(board), rows -> {
      let inset =
        geometry.Rect(
          position: geometry.Position(
            x: area.position.x + 1,
            y: area.position.y,
          ),
          size: geometry.Size(
            width: int.max(area.size.width - 2, 0),
            height: rows,
          ),
        )
      paragraph.render_styled(
        buf,
        inset,
        todo_panel.lines(board, inset.size.width, rows),
      )
    }
  }
}

/// Renders and formats render inline queue elements for the TUI surface.
fn render_inline_queue(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  let state = model.view.queue_editor

  // The queue card and composer use one shared hold predicate. Even the
  // smallest card keeps the hold label instead of suggesting automatic drain.
  let held = tui_model.active_queue_halted(model)

  // Configure title and control hint strings based on queue hold status.
  let held_hint = case held {
    True -> " · held until your next message "
    False -> " "
  }

  // Handle render inline queue branch dispatch.
  let tiny_controls = case held {
    True -> "held ↵ Esc"
    False -> layout.tiny_queue_controls()
  }

  // Handle render inline queue branch dispatch.
  let short_title = case held {
    True -> " queue · held ↵ Esc "
    False -> " queue · ↑↓ Pg ↵ e Esc "
  }

  // Render the queue editor according to surface and height.
  case state.surface, area.size.height {
    _, 0 -> buf
    queue_editor.Closed, _ -> {
      let rows = layout.queue_rows(model)
      buf
      |> render_panel_border(
        area,
        case area.size.height <= 2 {
          True ->
            tiny_queue_title(
              rows,
              0,
              0,
              case held {
                True -> "held"
                False -> "Alt+q"
              },
              area.size.width,
            )
          False ->
            " queue · "
            <> int.to_string(list.length(rows))
            <> " pending · Alt+q inspect"
            <> held_hint
        },
        theme.signal,
      )
      |> paragraph.render_styled(
        layout.panel_inner(area),
        queue_panel.compact(rows, layout.panel_inner(area)),
      )
    }
    queue_editor.Inspector, _ -> {
      let rows = layout.queue_rows(model)
      let inner = layout.panel_inner(area)
      let body = layout.queue_content_area(area)

      // Handle render inline queue branch dispatch.
      let title = case area.size.height {
        height if height <= 2 ->
          tiny_queue_title(
            rows,
            state.selected,
            state.preview_scroll,
            tiny_controls,
            area.size.width,
          )
        height if height <= 4 -> short_title
        _ -> " queued inputs · " <> model.shared.active_strand <> held_hint
      }

      buf
      |> buffer.clear(area)
      |> render_panel_border(area, title, theme.signal)
      |> paragraph.render_styled(inner, queue_inspector_controls(state, inner))
      |> paragraph.render_styled(body, case area.size.height <= 4 {
        True -> [
          queue_panel.tiny_line(
            rows,
            state.selected,
            state.preview_scroll,
            body.size.width,
          ),
        ]
        False ->
          queue_panel.lines(rows, state.selected, state.preview_scroll, body)
      })
    }
    queue_editor.Editor, _ -> render_queue_draft(buf, area, state)
  }
}

/// Renders and formats tiny queue title elements for the TUI surface.
fn tiny_queue_title(
  rows: List(snapshot_view.PendingInput),
  selected: Int,
  preview_scroll: Int,
  controls: String,
  width: Int,
) -> String {
  // Handle tiny queue title branch dispatch.
  case list.first(list.drop(rows, selected)) {
    Error(Nil) -> " queue · " <> controls <> " "
    Ok(row) -> {
      let #(suffix, preview_width) =
        layout.tiny_queue_measure(row, controls, width)
      let wrapped =
        row.text
        |> text_hygiene.multiline
        |> string.split("\n")
        |> list.flat_map(fn(line) { text.wrap(line, preview_width) })
      let offset = int.min(preview_scroll, int.max(0, list.length(wrapped) - 1))
      let preview =
        wrapped
        |> list.drop(offset)
        |> list.first
        |> result.unwrap("")
      " "
      <> text.truncate(text_hygiene.single_line(preview), preview_width, "")
      <> suffix
      <> " "
    }
  }
}

/// Renders and formats queue inspector controls elements for the TUI surface.
fn queue_inspector_controls(
  state: queue_editor.State,
  area: Rect,
) -> List(span.Line) {
  let lines = [
    span.line_new([span.span_styled(state.message, theme.overlay_quiet())]),
    span.line_new([
      span.span_styled(
        "↑/↓ select · Enter fetch/edit · e resume draft · Esc back",
        theme.overlay_signal(),
      ),
    ]),
    span.line_new([
      span.span_styled(
        "PgUp/PgDn scroll captured excerpt",
        theme.overlay_signal(),
      ),
    ]),
  ]
  list.take(lines, layout.queue_control_rows(area))
}

/// Renders and formats render queue draft elements for the TUI surface.
fn render_queue_draft(
  buf: buffer.Buffer,
  area: Rect,
  state: queue_editor.State,
) -> buffer.Buffer {
  // Handle render queue draft branch dispatch.
  case state.draft {
    None -> buf
    Some(draft) -> {
      let inner = layout.panel_inner(area)
      let editor_area = layout.queue_draft_area(area)

      // Handle render queue draft branch dispatch.
      let priority = case draft.document.kind {
        queued_input.Queue -> "queue"
        queued_input.Steer -> "steer"
      }

      // Handle render queue draft branch dispatch.
      let delivery = case draft.delivery {
        queue_editor.Editable -> "editable revision"
        queue_editor.Saving -> "save awaiting acknowledgement"
        queue_editor.Unknown -> "save outcome unknown"
      }

      // Presentation removes terminal controls while the full source remains
      // unchanged in the draft. Saving never round-trips displayed excerpts.
      let safe =
        text_area.TextAreaState(
          ..draft.input,
          lines: list.map(draft.input.lines, text_hygiene.single_line),
        )
      let input = queue_input_view(safe, editor_area)
      buf
      |> buffer.clear(area)
      |> render_panel_border(
        area,
        " queued input · "
          <> text_hygiene.single_line(draft.document.id)
          <> " · revision "
          <> int.to_string(draft.document.revision)
          <> " ",
        theme.signal,
      )
      |> paragraph.render_styled(
        inner,
        list.take(
          [
            span.line_plain(
              priority
              <> " · "
              <> delivery
              <> " · "
              <> int.to_string(draft.document.attachment_count)
              <> " image attachments retained",
            ),
            span.line_plain(state.message),
            span.line_new([
              span.span_styled(
                "Ctrl+s save · Ctrl+r reconcile · Esc back · Enter newline",
                theme.overlay_signal(),
              ),
            ]),
          ],
          layout.queue_control_rows(area),
        ),
      )
      |> text_area.render(
        editor_area,
        text_area.textarea_new() |> text_area.with_max_lines(0),
        input,
      )
    }
  }
}

/// Renders and formats queue input view elements for the TUI surface.
fn queue_input_view(input: text_area.TextAreaState, area: Rect) {
  let wrapped = layout.input_view_state(input, area.size.width)
  let offset = int.max(0, wrapped.cursor_y - int.max(1, area.size.height) + 1)
  text_area.TextAreaState(
    ..wrapped,
    lines: wrapped.lines |> list.drop(offset) |> list.take(area.size.height),
    cursor_y: wrapped.cursor_y - offset,
  )
}

/// Renders and formats queue editor cursor elements for the TUI surface.
fn queue_editor_cursor(model: Model, area: Rect) {
  // Handle queue editor cursor branch dispatch.
  case model.view.queue_editor.draft {
    Some(draft) -> {
      let editor_area = layout.queue_draft_area(area)
      let safe =
        text_area.TextAreaState(
          ..draft.input,
          lines: list.map(draft.input.lines, text_hygiene.single_line),
        )
      text_area.cursor_screen_pos(
        queue_input_view(safe, editor_area),
        editor_area,
      )
    }
    None -> Error(Nil)
  }
}

/// Renders and formats diff title elements for the TUI surface.
fn diff_title(model: Model) -> String {
  case model.shared.worktree.focus, model.shared.worktree.board {
    worktree_view.Navigator, Some(_) -> " worktree · NAV ↑↓ r Enter PgUp/Dn "
    worktree_view.Navigator, None -> " captured · NAV ↑↓ r Enter PgUp/Dn "
    worktree_view.Composer, Some(_) -> " worktree · COMPOSER Ctrl+d "
    worktree_view.Composer, None -> " captured changes · COMPOSER Ctrl+d "
  }
}

type DiffTone {
  DiffCurrent
  DiffAdded
  DiffChanged
  DiffRemoved
  DiffQuiet
}

type DiffNavigationItem {
  DiffNavigationItem(label: String, tone: DiffTone)
}

/// Renders and formats diff navigation items elements for the TUI surface.
fn diff_navigation_items(
  state: worktree_view.State,
) -> List(DiffNavigationItem) {
  case state.board {
    None -> [DiffNavigationItem("[ALL] Captured edits", DiffQuiet)]
    Some(board) ->
      list.append(
        [
          DiffNavigationItem(
            "[ALL] " <> int.to_string(board.total) <> " files",
            DiffCurrent,
          ),
          ..list.map(board.files, fn(file) {
            let status =
              text_hygiene.single_line(
                file.index_status <> file.worktree_status,
              )

            // Handle diff navigation items branch dispatch.
            let badge = case file.kind {
              "binary" -> "[BIN]"
              "metadata_only" -> "[META]"
              "no_net_change" -> "[NO Δ]"
              _ -> "[" <> string.trim(status) <> "]"
            }

            DiffNavigationItem(
              badge <> " " <> text_hygiene.single_line(file.path),
              diff_tone(status, file.kind),
            )
          })
        ],
        [DiffNavigationItem("[COMMITS] Since session start", DiffQuiet)],
      )
  }
}

/// Renders and formats diff tone elements for the TUI surface.
fn diff_tone(status: String, kind: String) -> DiffTone {
  case kind, string.contains(status, "D"), string.contains(status, "A") {
    _, True, _ -> DiffRemoved
    _, False, True -> DiffAdded
    "binary", False, False -> DiffCurrent
    "metadata_only", False, False | "no_net_change", False, False -> DiffQuiet
    _, False, False -> DiffChanged
  }
}

/// Renders and formats diff navigation line elements for the TUI surface.
fn diff_navigation_line(
  item: DiffNavigationItem,
  index: Int,
  selected: Int,
  width: Int,
) -> span.Line {
  let DiffNavigationItem(label, tone) = item
  let chosen = index == selected

  // Select cursor indicator and background color based on selection.
  let marker = case chosen {
    True -> "▸ "
    False -> "  "
  }

  // Handle diff navigation line branch dispatch.
  let background = case chosen {
    True -> theme.raised
    False -> theme.graphite
  }

  // Color file name tone according to diff modification type.
  let foreground = case tone {
    DiffCurrent -> theme.current
    DiffAdded -> theme.added
    DiffChanged -> theme.signal
    DiffRemoved -> theme.danger
    DiffQuiet -> theme.quiet
  }

  // Format and truncate file label line.
  let value =
    marker
    <> label
    |> text.truncate(width, "…")
    |> text.pad_right(width)
  span.line_new([
    span.span_styled(value, style.new(foreground, background, style.none())),
  ])
}

/// Renders and formats diff selected header elements for the TUI surface.
fn diff_selected_header(state: worktree_view.State, width: Int) -> span.Line {
  // Handle diff selected header branch dispatch.
  let label = case state.board {
    None -> "Captured edits · current worktree unavailable"
    Some(board) -> {
      let files = board.files
      let commits_index = list.length(files) + 1

      // Handle diff selected header branch dispatch.
      case state.selected {
        0 ->
          "All files · observation "
          <> board.extent
          <> " · "
          <> int.to_string(board.omitted)
          <> " omitted"
        selected if selected == commits_index -> {
          let worktree_view.Committed(message, _, extent) = board.committed
          text_hygiene.single_line(message) <> " · " <> extent
        }
        selected ->
          case list.first(list.drop(files, selected - 1)) {
            Ok(file) ->
              text_hygiene.single_line(file.path)
              <> " · "
              <> file.kind
              <> " · "
              <> file.extent
            Error(Nil) -> "Selected file unavailable in this observation"
          }
      }
    }
  }

  let value =
    label
    |> text.truncate(width, "…")
    |> text.pad_right(width)
  span.line_new([
    span.span_styled(value, style.new(theme.paper, theme.raised, style.none())),
  ])
}

/// Renders and formats render diff view elements for the TUI surface.
fn render_diff_view(
  buf: buffer.Buffer,
  area: Rect,
  model: Model,
) -> buffer.Buffer {
  let items = diff_navigation_items(model.shared.worktree)
  let panel =
    diff_panel.layout(area, list.length(items), model.shared.worktree.selected)
  buf
  |> paragraph.render_styled(
    panel.heading,
    diff_heading_lines(model.shared.worktree, panel.heading.size.height),
  )
  |> paragraph.render_styled(
    panel.navigation,
    items
      |> list.drop(panel.navigation_offset)
      |> list.take(panel.navigation.size.height)
      |> list.index_map(fn(item, index) {
        diff_navigation_line(
          item,
          panel.navigation_offset + index,
          model.shared.worktree.selected,
          panel.navigation.size.width,
        )
      }),
  )
  |> paragraph.render_styled(panel.selected, [
    diff_selected_header(model.shared.worktree, panel.selected.size.width),
  ])
  |> render_rows(
    panel.patch,
    model.view.caches.diff_rows,
    model.view.diff_scroll_offset,
  )
}

/// Renders and formats diff heading lines elements for the TUI surface.
fn diff_heading_lines(
  state: worktree_view.State,
  height: Int,
) -> List(span.Line) {
  // Handle diff heading lines branch dispatch.
  let focus = case state.focus {
    worktree_view.Composer ->
      "Composer focus · Ctrl+d file navigation · Esc close"
    worktree_view.Navigator ->
      "Navigator focus · ↑/↓ files · r refresh · PgUp/PgDn patch · Enter composer · Esc close"
  }

  // Handle diff heading lines branch dispatch.
  case height {
    0 -> []
    1 -> [
      span.line_new([span.span_styled(state.message, theme.overlay_quiet())]),
    ]
    _ -> [
      span.line_new([span.span_styled(state.message, theme.overlay_quiet())]),
      span.line_new([span.span_styled(focus, theme.overlay_signal())]),
    ]
  }
}

/// Renders and formats queue count line elements for the TUI surface.
fn queue_count_line(model: Model) -> String {
  case model.shared.captured {
    Some(#(_, view)) ->
      case view.pending_inputs {
        Some(rows) ->
          "Queued inputs: "
          <> int.to_string(
            list.length(
              list.filter(rows, fn(row) {
                row.strand == model.shared.active_strand
              }),
            ),
          )
        None -> "Queued input count unavailable"
      }
    None -> "Queued input count unavailable"
  }
}

/// The rows of the summary surface for the selected tab.
@internal
pub fn summary_lines(model: Model, width: Int) -> List(span.Line) {
  // Handle summary lines branch dispatch.
  let #(jobs, jobs_notice) = case model.shared.jobs {
    Some(board) if board.strand == model.shared.active_strand -> #(
      Some(board),
      model.shared.jobs_notice,
    )
    Some(_) -> #(None, "Live jobs unavailable for the current strand")
    None -> #(None, model.shared.jobs_notice)
  }

  summary_panel.lines(
    model.view.summary_tab,
    completion_summary.latest(
      model.shared.completion,
      model.shared.active_strand,
    ),
    model.shared.usage,
    context_usage_line(model),
    queue_count_line(model),
    jobs,
    jobs_notice,
    jobs_observation_line(model),
    model.view.summary_job_selected,
    width,
  )
}

/// Renders and formats jobs observation line elements for the TUI surface.
fn jobs_observation_line(model: Model) -> String {
  case model.shared.jobs_observed_ms {
    Some(observed) ->
      "Job ages and deadlines are at last refresh · observation received "
      <> live_jobs.duration(int.max(0, model.view.last_frame_ms - observed))
      <> " ago"
    None ->
      "Job ages and deadlines are at last refresh · receipt age unavailable"
  }
}

/// Renders and formats context usage line elements for the TUI surface.
fn context_usage_line(model: Model) -> String {
  // Handle context usage line branch dispatch.
  let records = case model.shared.captured {
    Some(#(cut, view)) ->
      snapshot_view.branch(view, cut.window, model.shared.active_strand).records
    None -> model.shared.records
  }

  let measured =
    records
    |> list.find_map(fn(record) {
      case record.entry {
        entry.MessageEntry(message: message.AssistantMessage(usage:, ..), ..)
          if usage.total_tokens > 0
        -> Ok(usage)
        _ -> Error(Nil)
      }
    })

  // Handle context usage line branch dispatch.
  case measured {
    Ok(usage) ->
      "Context at last measured request: "
      <> transcript_lines.tokens(
        usage.input + usage.cache_read + usage.cache_write,
      )
      <> " input tokens (including cache); output "
      <> transcript_lines.tokens(usage.output)
      <> case usage.reasoning {
        Some(count) ->
          " (includes " <> transcript_lines.tokens(count) <> " reasoning)"
        None -> ""
      }
    Error(Nil) -> "Context: no measured request loaded for this strand"
  }
}

/// Renders and formats render summary surface elements for the TUI surface.
fn render_summary_surface(buf, cursor, screen, model: Model) {
  // Handle render summary surface branch dispatch.
  case model.view.summary_surface {
    queue_editor.Closed -> #(buf, cursor)
    queue_editor.Inspector | queue_editor.Editor -> {
      let inner = layout.panel_inner(screen)
      let body = layout.summary_body_area(screen)
      let lines = summary_lines(model, body.size.width)
      let offset =
        int.min(
          model.view.summary_scroll,
          int.max(0, list.length(lines) - body.size.height),
        )
      let rendered =
        buffer.buffer_new(screen)
        |> render_panel_border(screen, " summary ", theme.signal)
        |> paragraph.render_styled(
          geometry.rect_new(
            inner.position.x,
            inner.position.y,
            inner.size.width,
            int.min(2, inner.size.height),
          ),
          [
            summary_panel.tab_line(model.view.summary_tab, inner.size.width),
            span.line_new([
              span.span_styled(
                "[] job · PgUp/Dn · r jobs · Esc back",
                theme.overlay_signal(),
              ),
            ]),
          ],
        )
        |> paragraph.render_styled(body, list.drop(lines, offset))
      #(rendered, Error(Nil))
    }
  }
}

/// Renders and formats render context surface elements for the TUI surface.
fn render_context_surface(buf, cursor, screen, model: Model) {
  // Handle render context surface branch dispatch.
  case model.shared.context.surface {
    context_view.Hidden -> #(buf, cursor)
    context_view.Overview | context_view.All -> {
      let inner = layout.panel_inner(screen)

      // Handle render context surface branch dispatch.
      let title = case screen.size.width < 60 {
        True -> " context · a · PgUp/Dn · r · Esc "
        False -> " context · a detail · PgUp/Dn · r refresh · Esc back "
      }

      let lines = context_panel.lines(model.shared.context, inner.size.width)
      let offset =
        int.min(
          model.shared.context.scroll,
          int.max(0, list.length(lines) - inner.size.height),
        )
      let rendered =
        buffer.buffer_new(screen)
        |> render_panel_border(screen, title, theme.signal)
        |> paragraph.render_styled(inner, list.drop(lines, offset))
      #(rendered, Error(Nil))
    }
  }
}

/// Renders and formats render peek elements for the TUI surface.
fn render_peek(buf: buffer.Buffer, area: Rect, model: Model) -> buffer.Buffer {
  let #(main, side) = layout.transcript_areas(area, model)
  let lines =
    remote_transcript.lines(model.shared.peek)
    |> list.flat_map(string.split(_, "\n"))
    |> list.flat_map(fn(text) { text.wrap(text, int.max(1, side.size.width)) })
  let shown =
    list.drop(lines, int.max(0, list.length(lines) - side.size.height))
    |> list.map(span.line_plain)
  render_main_transcript(buf, main, model)
  |> paragraph.render_styled(side, shown)
}

/// Renders and formats render btw elements for the TUI surface.
fn render_btw(buf: buffer.Buffer, area: Rect, model: Model) -> buffer.Buffer {
  let #(main, side) = layout.transcript_areas(area, model)
  let lines =
    btw.lines(model.shared.btw)
    |> list.flat_map(string.split(_, "\n"))
    |> list.flat_map(fn(text) { text.wrap(text, int.max(1, side.size.width)) })
  let lines =
    lines
    |> list.drop(model.shared.btw.scroll)
    |> list.map(fn(text) { span.line_plain(text) })
  render_main_transcript(buf, main, model)
  |> paragraph.render_styled(side, lines)
}
