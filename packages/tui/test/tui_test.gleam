import core/accounting
import core/json
import core/message
import core/usage_evidence
import etui/backend
import etui/buffer
import etui/geometry.{Position}
import etui/keys
import etui/span
import etui/style
import etui/widgets/block
import etui/widgets/textarea as text_area
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit
import session_view/agent_view
import session_view/command
import session_view/commands
import session_view/composer
import session_view/connection_event
import session_view/model as session_model
import session_view/pasted_image
import session_view/protocol.{ModelInfo, Strand}
import session_view/session_channel
import session_view/shared_set
import session_view/text_hygiene
import session_view/transcript_line
import session_view/transcript_lines
import simplifile
import snapshot_test
import tui
import tui/agents
import tui/buffered
import tui/connection
import tui/frame
import tui/image_drop
import tui/inbound
import tui/interaction
import tui/internal/ffi_file
import tui/internal/workspace_file
import tui/layout
import tui/markdown
import tui/model as tui_model
import tui/model_selector
import tui/pacing
import tui/projection
import tui/recording
import tui/render
import tui/selection
import tui/submit
import tui/theme
import tui/view_set
import tui/virtual_backend
import tui/workspace
import tui_test/ffi_term
import tui_test/gateway

pub fn main() {
  gleeunit.main()
}

pub fn prompt_test() {
  assert command.parse("hello") == command.Session(command.Prompt("hello"))
}

pub fn keyboard_socket_drain_retains_message_beyond_its_budget_test() {
  let model =
    tui.new_model(connection.new_inbox(), workspace.Context("test", None))
  int.range(from: 0, to: 64, with: Nil, run: fn(_, _) {
    process.send(
      buffered.sender(model.shared.inbox),
      connection_event.Connected,
    )
  })
  let retained =
    connection_event.Incoming("message sixty-five must remain queued")
  process.send(buffered.sender(model.shared.inbox), retained)
  let updated = tui.update(backend.KeyPress("a"), model)
  assert text_area.value(updated.view.input) == "a"
  let #(rest, next) = buffered.receive(updated.shared.inbox, 0)
  assert next == Ok(retained)
    as "the input path consumes at most64 messages and never discards message65"
  assert buffered.receive(rest, 0).1 == Error(Nil)
}

pub fn websocket_startup_panic_becomes_an_error_test() {
  let result =
    connection.start_safely(fn() { panic as "dependency initialiser crashed" })

  let assert Error(reason) = result
  assert string.starts_with(reason, "websocket startup crashed:")
}

pub fn websocket_startup_return_is_preserved_test() {
  assert connection.start_safely(fn() { Ok(42) }) == Ok(42)
  assert connection.start_safely(fn() { Error("handshake refused") })
    == Error("handshake refused")
}

pub fn websocket_startup_has_a_bounded_wait_test() {
  let result =
    connection.start_safely_within(
      fn() {
        process.sleep(20)
        Ok(42)
      },
      1,
    )

  assert result == Error("websocket startup timed out")
}

pub fn usage_footer_keeps_input_output_cache_and_cost_visible_test() {
  let usage =
    message.Usage(
      input: 12_345,
      output: 678,
      cache_read: 90_000,
      cache_write: 123,
      cache_write_1h: None,
      reasoning: Some(40),
      total_tokens: 103_146,
      cost: message.UsageCost(0.01, 0.02, 0.003, 0.004, 0.037),
      evidence: usage_evidence.priced_api(),
    )

  assert transcript_lines.usage_summary(usage)
    == "est $0.04 · in 12k · out 678 · cache 90k/123"
  let measured =
    message.Usage(
      ..usage,
      cost: message.UsageCost(0.0, 0.0, 0.0, 0.0, 5.674667835999998),
    )
  assert string.contains(transcript_lines.usage_summary(measured), "est $5.67")

  // Tokens were spent and none was priced: the figure is unknown, not zero.
  let unpriced =
    message.Usage(
      ..usage,
      cost: message.UsageCost(0.0, 0.0, 0.0, 0.0, 0.0),
      evidence: usage_evidence.reported(usage_evidence.Other),
    )
  assert transcript_lines.cost_words(unpriced) == "est —"
  assert string.contains(transcript_lines.usage_summary(unpriced), "est — ·")

  // A zero token total cannot supply missing price evidence.
  let fresh = message.Usage(..unpriced, total_tokens: 0)
  assert transcript_lines.cost_words(fresh) == "est —"

  // No admitted inference carries explicit no-expense evidence.
  let idle = accounting.zero_usage()
  assert transcript_lines.cost_words(idle) == "est $0.00"
}

pub fn elapsed_label_reads_like_a_clock_test() {
  assert layout.elapsed_label(0) == ""
  assert layout.elapsed_label(1) == " (1s)"
  assert layout.elapsed_label(59) == " (59s)"
  assert layout.elapsed_label(60) == " (1m 00s)"
  assert layout.elapsed_label(65) == " (1m 05s)"
  assert layout.elapsed_label(754) == " (12m 34s)"
}

pub fn output_rate_is_tokens_over_streamed_seconds_test() {
  assert transcript_lines.output_rate(300, 2000) == Some(150)
  assert transcript_lines.output_rate(7, 1000) == Some(7)
  // A window under a second is no rate: a whole-part provider can land
  // a short reply as one burst, and 126 tokens over one millisecond
  // once showed as 126000 tok/s.
  assert transcript_lines.output_rate(126, 1) == None
  assert transcript_lines.output_rate(
      300,
      transcript_lines.output_rate_min_ms - 1,
    )
    == None
  assert transcript_lines.output_rate(300, 0) == None
  assert transcript_lines.output_rate_label(Some(87)) == ["87 tok/s"]
  assert transcript_lines.output_rate_label(None) == []
}

pub fn footer_rows_depend_on_the_width_alone_test() {
  // The thresholds are the sections' fixed caps summed, so the row count
  // is a property of the window and cannot move while a turn runs. A
  // 133-column pane is always two rows; a 213-column one is always one.
  assert layout.footer_rows(213) == 1
  assert layout.footer_rows(212) == 2
  assert layout.footer_rows(133) == 2
  assert layout.footer_rows(112) == 2
  assert layout.footer_rows(111) == 3
  assert layout.footer_rows(40) == 3
  assert layout.transcript_height(40, 3, 2) == 33
  assert layout.transcript_height(40, 3, 3) == 32
  assert layout.transcript_height(40, 3, 1) == 34
  assert projection.viewport_height_changed(
    layout.transcript_height(40, 3, 2),
    layout.transcript_height(40, 3, 1),
  )
}

pub fn workspace_path_abbreviates_macos_and_linux_homes_test() {
  assert workspace.path_label("/Users/alice/gocode/src/repo")
    == "~/gocode/src/repo"
  assert workspace.path_label("/home/alice/gocode/src/repo")
    == "~/gocode/src/repo"
  assert workspace.path_label("/srv/loom") == "/srv/loom"
}

pub fn workspace_branch_decodes_symbolic_and_detached_heads_test() {
  assert workspace.branch_from_head("ref: refs/heads/client/footer\n")
    == Some("client/footer")
  assert workspace.branch_from_head(
      "0123456789abcdef0123456789abcdef01234567\n",
    )
    == Some("01234567")
  assert workspace.branch_from_head("not-a-commit\n") == None
  assert workspace.branch_from_head("ref: refs/heads/unsafe\nname\n") == None
  assert workspace.branch_from_head("\n") == None
}

pub fn workspace_metadata_read_is_descriptor_bounded_test() {
  let path = "build/tui-workspace-metadata.txt"
  let assert Ok(Nil) =
    simplifile.write_bits(to: path, bits: <<"thirteen bytes":utf8>>)
  let oversized = workspace_file.read_small_regular(path, 12)
  let exact = workspace_file.read_small_regular(path, 14)
  let _ = simplifile.delete(path)

  assert oversized == Error(Nil)
  let assert Ok(contents) = exact
  assert bit_array.to_string(contents) == Ok("thirteen bytes")
}

pub fn footer_status_preserves_transient_operator_feedback_test() {
  assert render.footer_status("0 live / 3 agents", "queued after main", 40)
    == "0 live / 3 agents · queued after main"
}

pub fn footer_project_label_grows_on_stacked_footers_test() {
  // One row: the label shares its row with usage and the model, so the cap
  // holds however wide the screen is.
  assert render.footer_project_limit(213) == 68
  assert render.footer_project_limit(300) == 68

  // Two or three rows: the primary row holds only the label and the model,
  // so the label takes every column the model's cap leaves, never less
  // than its own cap.
  assert render.footer_project_limit(150) == 118
  assert render.footer_project_limit(100) == 68
  assert render.footer_project_limit(60) == 68
}

pub fn footer_status_grows_with_a_wide_terminal_test() {
  let notice = "steer captured; waiting for stop"

  // At the single-row threshold the fixed cap holds and the notice is cut;
  // every column past it goes to the status, so a wide screen shows it all.
  assert render.footer_status_limit(213) == 40
  assert render.footer_status("2 live / 3 agents", notice, 40)
    == "2 live / 3 agents · steer captured; wai…"
  assert render.footer_status_limit(246) == 73
  assert render.footer_status("2 live / 3 agents", notice, 73)
    == "2 live / 3 agents · steer captured; waiting for stop"

  // Stacked layouts give the status its shared or whole row, never less
  // than the floor.
  assert render.footer_status_limit(150) == 78
  assert render.footer_status_limit(60) == 58
  assert render.footer_status_limit(30) == 40
}

pub fn footer_status_sanitizes_untrusted_server_text_test() {
  assert render.footer_status("0 live", "\u{1b}[31mhostile\nnotice", 40)
    == "0 live · hostile notice"
}

// With no notice there is nothing to separate, so no trailing ` ·`.
pub fn footer_status_without_a_notice_has_no_separator_test() {
  assert render.footer_status("3 agents · 2 working", "", 40)
    == "3 agents · 2 working"
}

// Millions keep a decimal, so a footer does not understate 1.9m as 1m.
pub fn token_counts_keep_a_decimal_in_millions_test() {
  assert transcript_lines.tokens(1_950_000) == "1.9m"
  assert transcript_lines.tokens(12_000_000) == "12.0m"
  assert transcript_lines.tokens(812_000) == "812k"
}

pub fn footer_status_omits_the_dedicated_model_label_test() {
  assert render.footer_status("0 live / 3 agents", "model: baseten-kimi-k3", 40)
    == "0 live / 3 agents"
}

pub fn active_indicator_advances_at_a_readable_cadence_test() {
  assert layout.activity_glyph(0) == "◐"
  assert layout.activity_glyph(3) == "◓"
  assert layout.activity_glyph(6) == "◑"
  assert layout.activity_glyph(9) == "◒"
  assert layout.activity_glyph(12) == "◐"
}

pub fn cached_frame_reuses_the_exact_buffer_term_test() {
  let screen = geometry.rect_new(0, 0, 8, 2)
  let cached_buffer = buffer.buffer_new(screen)
  let cached = #(cached_buffer, Ok(Position(2, 1)))
  let #(reused, cursor) =
    render.cached_frame(cached, screen, screen, fn() {
      panic as "a matching frame cache must not rebuild"
    })

  assert ffi_term.same_term(cached_buffer, reused)
  assert cursor == Ok(Position(2, 1))
}

pub fn cached_frame_keeps_a_deferred_frame_on_screen_test() {
  // A frame left stale to pace a burst must reach etui as the exact cached
  // term: the view rebuilding it would both undo the deferral and diff a
  // frame nobody stored. Visible revisions are settled when the event is
  // handled, which `frame_decision` pins.
  let screen = geometry.rect_new(0, 0, 8, 2)
  let cached_buffer = buffer.buffer_new(screen)
  let cached = #(cached_buffer, Error(Nil))
  let #(shown, _) =
    render.cached_frame(cached, screen, screen, fn() {
      panic as "a deferred frame must not be rebuilt by the view"
    })
  assert ffi_term.same_term(cached_buffer, shown)
}

pub fn frame_decision_keeps_a_current_cache_test() {
  assert pacing.frame_decision(pacing.Paced, pacing.FrameCurrent, 0)
    == pacing.KeepCachedFrame
  assert pacing.frame_decision(pacing.FlushPoint, pacing.FrameCurrent, 1000)
    == pacing.KeepCachedFrame
}

pub fn frame_decision_paces_a_burst_test() {
  // Inside the interval a stale frame waits; at or past it, it renders. A
  // wheel flick decoded from one read therefore costs one frame per interval
  // rather than one per event.
  assert pacing.frame_decision(pacing.Paced, pacing.FrameStale, 0)
    == pacing.DeferFrame
  assert pacing.frame_decision(pacing.Paced, pacing.FrameStale, 15)
    == pacing.DeferFrame
  assert pacing.frame_decision(pacing.Paced, pacing.FrameStale, 16)
    == pacing.RenderFrame
  assert pacing.frame_decision(pacing.Paced, pacing.FrameStale, 400)
    == pacing.RenderFrame
}

pub fn frame_decision_flushes_at_a_tick_or_resize_test() {
  // The tick that follows a drained queue renders whatever was deferred, no
  // matter how recently the previous frame was drawn.
  assert pacing.frame_decision(pacing.FlushPoint, pacing.FrameStale, 0)
    == pacing.RenderFrame
  assert pacing.frame_decision(pacing.FlushPoint, pacing.FrameStale, 3)
    == pacing.RenderFrame
}

pub fn paced_poll_timeout_shortens_the_wait_for_a_deferred_frame_test() {
  assert pacing.paced_poll_timeout(pacing.FrameDeferred, 0) == 8
  assert pacing.paced_poll_timeout(pacing.FrameDeferred, 320) == 8
  assert pacing.paced_poll_timeout(pacing.FrameSettled, 0) == 40
  assert pacing.paced_poll_timeout(pacing.FrameSettled, 320) == 400
}

pub fn panel_inner_trims_the_border_test() {
  assert layout.panel_inner(geometry.rect_new(0, 1, 10, 5))
    == geometry.rect_new(1, 2, 8, 3)
  assert layout.panel_inner(geometry.rect_new(0, 0, 1, 1))
    == geometry.rect_new(1, 1, 0, 0)
}

pub fn panel_border_matches_the_block_it_replaces_test() {
  // The border-only draw must put the same bytes on the wire as etui's block
  // over a blank canvas; only the interior clear is gone.
  let cases = [
    #(geometry.rect_new(0, 0, 12, 4), " transcript / main "),
    #(geometry.rect_new(2, 1, 30, 6), " transcript / main "),
    #(geometry.rect_new(0, 0, 8, 3), " a much longer title than fits "),
    #(geometry.rect_new(0, 0, 2, 2), ""),
  ]
  list.each(cases, fn(case_) {
    let #(area, title) = case_
    let screen = geometry.rect_new(0, 0, 32, 8)
    let expected =
      block.block_new()
      |> block.with_border(block.Rounded)
      |> block.with_colors(theme.quiet, style.Default)
      |> block.with_title(title, block.Top)
      |> block.render(buffer.buffer_new(screen), area, _)
    let actual =
      buffer.buffer_new(screen)
      |> render.render_panel_border(area, title, theme.quiet)
    assert buffer.to_ansi(actual) == buffer.to_ansi(expected)
  })
}

pub fn panel_border_preserves_prepainted_interior_test() {
  let screen = geometry.rect_new(0, 0, 12, 4)
  let inside = Position(3, 2)
  let painted =
    buffer.buffer_new(screen)
    |> buffer.set_string(inside, "kept", theme.current_bold())
  let drawn =
    render.render_panel_border(painted, screen, " transcript ", theme.quiet)

  // The border renderer must leave both the content and style untouched.
  assert buffer.get_cell(drawn, inside) == buffer.get_cell(painted, inside)
}

pub fn panel_border_draws_nothing_when_too_small_test() {
  let screen = geometry.rect_new(0, 0, 4, 4)
  let blank = buffer.buffer_new(screen)
  let drawn =
    render.render_panel_border(
      blank,
      geometry.rect_new(0, 0, 1, 3),
      "t",
      theme.quiet,
    )
  assert ffi_term.same_term(blank, drawn)
}

pub fn cached_frame_rebuilds_for_resize_test() {
  let before = geometry.rect_new(0, 0, 8, 2)
  let after = geometry.rect_new(0, 0, 9, 2)
  let cached_buffer = buffer.buffer_new(before)
  let replacement = buffer.buffer_new(after)
  let #(rebuilt, cursor) =
    render.cached_frame(
      #(cached_buffer, Ok(Position(1, 1))),
      before,
      after,
      fn() { #(replacement, Ok(Position(1, 1))) },
    )

  assert ffi_term.same_term(replacement, rebuilt)
  assert cursor == Ok(Position(1, 1))
}

pub fn adaptive_poll_enters_quiet_only_after_hysteresis_test() {
  assert pacing.poll_timeout_for(0) == 40
  assert pacing.poll_timeout_for(319) == 40
  assert pacing.poll_timeout_for(320) == 400

  let after_seven_ticks =
    [1, 2, 3, 4, 5, 6, 7]
    |> list.fold(0, fn(quiet_for, _) {
      pacing.next_quiet_for(quiet_for, 40, False)
    })
  assert after_seven_ticks == 280
  assert pacing.poll_timeout_for(after_seven_ticks) == 40
  let quiet = pacing.next_quiet_for(after_seven_ticks, 40, False)
  assert quiet == 320
  assert pacing.poll_timeout_for(quiet) == 400
}

pub fn adaptive_poll_activity_immediately_restores_fast_cadence_test() {
  let reset = pacing.next_quiet_for(320, 400, True)
  assert reset == 0
  assert pacing.poll_timeout_for(reset) == 40
}

pub fn slash_command_palette_filters_and_completes_test() {
  let suggestions = command.suggestions("/str")
  assert suggestions
    == [
      command.Suggestion("/strands", "list session strands", False),
      command.Suggestion("/strand", "switch the active strand", True),
    ]
  assert command.selected(suggestions, 1) == Some("/strand ")
  assert command.suggestions("ordinary prompt") == []
  assert command.suggestions("/strand main") == []
  // A closed argument vocabulary keeps the palette open past the space.
  assert list.map(command.suggestions("/effort "), fn(s) { s.command })
    == [
      "/effort off", "/effort minimal", "/effort low", "/effort medium",
      "/effort high", "/effort xhigh", "/effort max", "/effort persistent",
    ]
  assert list.map(command.suggestions("/effort hi"), fn(s) { s.command })
    == ["/effort high"]
  assert command.suggestions("/effort nope") == []
  assert interaction.command_palette_escape(keys.Escape)
  assert !interaction.command_palette_escape(keys.Char("x"))
}

pub fn models_test() {
  assert command.parse("/models") == command.Surface(command.Models)
  assert command.parse("/model") == command.Surface(command.Models)
}

pub fn agents_test() {
  assert command.parse("/agents") == command.Surface(command.Agents)
}

// `/access` is a terminal surface: the daemon's control connection is the
// terminal's, and the page refuses every surface command
// (`web_view/completion_test`), which keeps owner administration out of the
// browser (protocol-change/053).
pub fn access_test() {
  assert command.parse("/access") == command.Surface(command.Access)
  assert list.contains(
    list.map(command.suggestions("/acc"), fn(row) { row.command }),
    "/access",
  )
  assert string.contains(command.help_text(), "/access")
}

/// The operator's schedule surface: a listing with no argument, and a
/// cancellation whose target defaults to the strand being watched.
pub fn schedule_commands_test() {
  assert command.parse("/schedules") == command.Session(command.Schedules)
  assert command.parse("/unschedule poll")
    == command.Session(command.Unschedule(name: "poll", target: None))
  assert command.parse("/unschedule poll sub:main/x")
    == command.Session(command.Unschedule(
      name: "poll",
      target: Some("sub:main/x"),
    ))
  assert command.parse("/unschedule")
    == command.Session(command.MissingArgument("unschedule"))
  assert command.suggestions("/unsch")
    == [command.Suggestion("/unschedule", "retire one schedule", True)]
}

pub fn schedule_frames_test() {
  assert protocol.schedules(10)
    == "{\"v\":2,\"id\":10,\"cmd\":\"schedules\",\"body\":{}}"
  assert protocol.schedule_cancel(11, "main", "heartbeat")
    == "{\"v\":2,\"id\":11,\"cmd\":\"schedule_cancel\",\"body\":"
    <> "{\"target\":\"main\",\"name\":\"heartbeat\"}}"
}

/// The fixture the server's own conformance corpus pins, decoded by the
/// client's total decoder: the two implementations are kept compatible
/// by these bytes rather than by discipline. The wake flag is the wire's
/// one boolean and becomes two variants here, so a polarity flip would
/// fail this rather than mislead an operator.
pub fn schedules_snapshot_decodes_the_pinned_fixture_test() {
  let frame =
    "{\"v\":1,\"reply_to\":19,\"event\":\"snapshot\",\"body\":"
    <> "{\"mode\":\"schedules\",\"schedules\":["
    <> "{\"name\":\"nightly\",\"target\":\"main\",\"owner\":\"operator\","
    <> "\"when\":\"every 3600s, at most 24 times\",\"wake\":true,"
    <> "\"fired\":7,\"body\":\"summarize what changed today\"},"
    <> "{\"name\":\"heartbeat\",\"target\":\"sub:main/reviewer-abc123\","
    <> "\"owner\":\"main\",\"when\":\"every 300s, at most 20 times\","
    <> "\"wake\":false,\"fired\":2,"
    <> "\"body\":\"report where the review has got to\"}]}}"
  assert protocol.decode_event(frame)
    == Ok(
      protocol.SchedulesSnapshot(schedules: [
        protocol.ScheduleRow(
          name: "nightly",
          target: "main",
          owner: "operator",
          when: "every 3600s, at most 24 times",
          wake: protocol.WakesIdle,
          fired: 7,
          body: "summarize what changed today",
        ),
        protocol.ScheduleRow(
          name: "heartbeat",
          target: "sub:main/reviewer-abc123",
          owner: "main",
          when: "every 300s, at most 20 times",
          wake: protocol.SteersOnly,
          fired: 2,
          body: "report where the review has got to",
        ),
      ]),
    )

  // A `wake` of the wrong type is a refused body, not a defaulted one.
  let assert Error(reason) =
    protocol.decode_event(
      "{\"v\":1,\"event\":\"snapshot\",\"body\":{\"mode\":\"schedules\","
      <> "\"schedules\":[{\"name\":\"n\",\"target\":\"main\","
      <> "\"owner\":\"main\",\"when\":\"once\",\"wake\":1,"
      <> "\"fired\":0,\"body\":\"b\"}]}}",
    )
  assert reason == "wake must be a boolean"
}

pub fn sessions_command_parses_and_is_suggested_test() {
  assert command.parse("/sessions") == command.Surface(command.Sessions)
  assert command.suggestions("/sess")
    == [command.Suggestion("/sessions", "switch local sessions", False)]
}

pub fn session_selector_paths_keep_their_tails_test() {
  assert text_hygiene.fit_tail("/home/me/work/project", 10) == "…k/project"
  assert text_hygiene.fit_tail("/short", 10) == "/short"
  assert text_hygiene.fit_tail("/short", 6) == "/short"
  assert text_hygiene.fit_tail("/short", 0) == ""
  assert text_hygiene.fit_tail("/short", 1) == "…"
}

pub fn agent_inspector_selection_wraps_and_resolves_a_strand_test() {
  let strands = [
    Strand("main", Some("main"), None),
    Strand("sub:review", Some("review"), Some("assistant")),
  ]

  assert agents.move_selection(0, 2, False) == 1
  assert agents.move_selection(1, 2, True) == 0
  assert agents.selected_strand(strands, 1) == Some("sub:review")
  assert agents.selected_strand(strands, 2) == None

  let long = [
    Strand("0", None, None),
    Strand("1", None, None),
    Strand("2", None, None),
    Strand("3", None, None),
    Strand("4", None, None),
    Strand("5", None, None),
    Strand("6", None, None),
  ]
  let #(visible, offset) = agents.selection_window(long, 6, 3)
  assert offset == 4
  assert agents.selected_strand(visible, 2) == Some("6")
}

pub fn notes_test() {
  assert command.parse("/notes") == command.Surface(command.Notes)
}

pub fn details_test() {
  assert command.parse("/details") == command.Surface(command.Details)
}

pub fn steer_and_queue_commands_test() {
  assert command.parse("/steer use the new constraint")
    == command.Session(command.Steer("use the new constraint"))
  assert command.parse("/queue review the result")
    == command.Session(command.Queue("review the result"))
  assert command.parse("/queue") == command.Surface(command.QueueInspect)
}

pub fn steer_and_follow_up_frames_test() {
  assert protocol.steer(7, "main", "now")
    == "{\"v\":2,\"id\":7,\"cmd\":\"steer\",\"body\":{\"strand\":\"main\",\"text\":\"now\"}}"
  assert protocol.follow_up(8, "main", "later")
    == "{\"v\":2,\"id\":8,\"cmd\":\"follow_up\",\"body\":{\"strand\":\"main\",\"text\":\"later\"}}"
}

pub fn config_readback_frame_test() {
  assert protocol.config(6, "main")
    == "{\"v\":2,\"id\":6,\"cmd\":\"set_config\",\"body\":{\"strand\":\"main\",\"config\":{}}}"
}

pub fn model_argument_test() {
  assert command.parse(" /model baseten-kimi-k3 ")
    == command.Session(command.Model("baseten-kimi-k3"))
}

pub fn missing_argument_test() {
  assert command.parse("/fork")
    == command.Session(command.MissingArgument("fork"))
  assert command.parse("/effort")
    == command.Session(command.MissingArgument("effort"))
  assert command.parse("/effort high")
    == command.Session(command.Effort("high"))
  assert command.help_text() |> string.contains("/effort <level>")
}

pub fn unknown_command_test() {
  assert command.parse("/dance now")
    == command.Session(command.Unknown("dance"))
}

pub fn model_selector_accepts_initials_test() {
  let models = [
    ModelInfo("baseten-kimi-k3", "openai", "moonshotai/Kimi-K3", [], ["main"]),
    ModelInfo(
      "baseten-glm-5-3-flash",
      "openai",
      "zai-org/GLM-5.3-Flash",
      [],
      [],
    ),
  ]
  let state = model_selector.State(models:, query: "glm53f", selected: 0)
  assert model_selector.update(keys.Enter, state)
    == model_selector.Choose("baseten-glm-5-3-flash")
  let assert model_selector.Continue(next) =
    model_selector.update(keys.Down, state)
  assert model_selector.update(keys.Enter, next)
    == model_selector.Choose("baseten-glm-5-3-flash")
}

pub fn model_selector_keeps_its_selected_row_inside_the_overlay_test() {
  let models =
    indices(12)
    |> list.map(fn(index) {
      let active = case index == 11 {
        True -> ["main"]
        False -> []
      }
      ModelInfo(
        "provider-catalogue-entry-" <> int.to_string(index),
        "anthropic",
        "claude-sonnet-4-5-20250929",
        [],
        active,
      )
    })
  let screen = geometry.rect_new(0, 0, 44, 16)
  let state = model_selector.State(models:, query: "", selected: 11)
  let painted = model_selector.render(buffer.buffer_new(screen), screen, state)

  // Every catalogue row is wider than the overlay. A wrapping render spends
  // the window on the rows above the cursor, so both the cursor and the role
  // badge that belongs to it disappear from the frame entirely.
  let assert Ok(marker_row) = symbol_row(painted, screen, "▸")
    as "the selected catalogue row must survive the overlay clip"
  let assert Ok(badge_row) = symbol_row(painted, screen, "●")
    as "the selected row's role badge must survive the overlay clip"
  assert marker_row == badge_row
}

pub fn agent_inspector_rows_stay_inside_the_overlay_test() {
  let strands =
    indices(8)
    |> list.map(fn(index) {
      Strand(
        "sub:worker-" <> int.to_string(index),
        Some(
          "a strand name long enough to wrap this narrow inspector several"
          <> " times over and steal the rows below it "
          <> int.to_string(index),
        ),
        Some("assistant"),
      )
    })
  let screen = geometry.rect_new(0, 0, 40, 20)
  let painted =
    agents.render_overlay(
      buffer.buffer_new(screen),
      screen,
      agent_view.legacy(strands),
      "sub:worker-0",
      agents.inspect("sub:worker-7"),
    )

  // The inspector reserves three rows per strand and two more for its
  // footer. Wrapped names break that arithmetic, and the selection and the
  // key legend are the two things pushed off the bottom when it breaks.
  let assert Ok(_) = symbol_row(painted, screen, "▸")
    as "the selected strand must survive the inspector clip"
  let assert Ok(_) = symbol_row(painted, screen, "↑")
    as "the inspector footer must survive the inspector clip"
}

fn indices(count: Int) -> List(Int) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, index) { index })
}

// Reports the first row holding one glyph. A row that the widget clipped
// leaves no cell behind at all, so an absent answer is the regression these
// overlay tests are written to catch.
fn symbol_row(
  painted: buffer.Buffer,
  screen: geometry.Rect,
  symbol: String,
) -> Result(Int, Nil) {
  indices(screen.size.height)
  |> list.find(fn(row) {
    indices(screen.size.width)
    |> list.any(fn(column) {
      buffer.cell_symbol(buffer.get_cell(painted, Position(column, row)))
      == symbol
    })
  })
}

pub fn transcript_scroll_clamps_at_the_live_tail_test() {
  assert interaction.scroll_offset(12, True, 3) == 15
  assert interaction.scroll_offset(12, False, 3) == 9
  assert interaction.scroll_offset(2, False, 3) == 0
}

pub fn transcript_scroll_clamps_at_the_oldest_viewport_test() {
  assert projection.bounded_scroll_offset(80, 50, 20) == 30
  assert projection.bounded_scroll_offset(3, 10, 20) == 0
  assert projection.viewport_height_changed(18, 21)
  assert !projection.viewport_height_changed(21, 21)
}

pub fn streaming_output_preserves_the_scrollback_anchor_test() {
  assert projection.anchored_scroll_offset(0, 20, 23) == 0
    as "a reader at the tail keeps following it"
  assert projection.anchored_scroll_offset(8, 20, 23) == 11
    as "rows arriving below the reader move the tail-relative offset"
}

/// Rows leaving the bottom do not move a reader who is up in history.
///
/// A stream generation is cleared whole when its entry settles, so the shrink
/// is several rows at once rather than one. Following it down would walk the
/// reader towards the live tail, and from a shallow offset would land them on
/// it; the second case is the one that made scrollback unusable during a
/// running turn.
pub fn shrinking_the_live_tail_holds_the_scrollback_anchor_test() {
  assert projection.anchored_scroll_offset(8, 20, 17) == 8
    as "a deep offset is unmoved by rows retiring below it"
  assert projection.anchored_scroll_offset(2, 20, 17) == 2
    as "a shallow offset is held rather than snapped to the live tail"
}

/// Enter on a running strand sends a prompt, and tab is what steers.
///
/// The two are told apart by the notice each path sets, which is also the
/// label the operator reads in the footer. Steering is deliberately not
/// echoed: it is folded into the run that is already on screen, so it comes
/// back as part of that answer rather than as a turn of its own.
pub fn enter_queues_a_prompt_while_tab_steers_the_live_turn_test() {
  let live = live_model("look at this too")

  let queued = tui.update(backend.KeyPress("enter"), live)
  assert string.contains(queued.shared.notice, "prompt sent")
    as "enter sends a prompt, which the daemon holds until the run settles"
  assert queued.shared.queued
    == [transcript_line.HeldPrompt("look at this too")]
    as "the operator's line is echoed the moment it is submitted"

  let steered =
    tui.update(
      backend.KeyPress("enter"),
      tui_model.Model(
        ..live,
        view: view_set.submission_mode(live.view, tui_model.SteerNow),
      ),
    )
  assert string.contains(steered.shared.notice, "steered")
    as "tab mode folds the draft into the run that is already going"
  assert steered.shared.queued == [transcript_line.Interjection]
    as "a steer draws nothing but is still owed an entry of its own"
}

/// The echo stands in for the turn until that turn's own entry arrives.
///
/// Both halves matter. An echo that never retired would sit under the
/// transcript beside the committed copy of itself; one retired by any entry
/// at all would disappear while the daemon was still holding the prompt.
pub fn a_queued_echo_is_retired_by_the_turn_it_stands_for_test() {
  let submitted =
    tui.update(backend.KeyPress("enter"), live_model("look at this too"))

  let after_assistant =
    inbound.accept_connection_message(
      submitted,
      connection_event.Incoming(gateway.assistant_entry(
        "main",
        "still working",
        4,
      )),
    )
  assert after_assistant.shared.queued
    == [transcript_line.HeldPrompt("look at this too")]
    as "the run's own output does not retire a prompt the daemon still holds"

  let after_user =
    inbound.accept_connection_message(
      after_assistant,
      connection_event.Incoming(gateway.user_entry(
        "main",
        "look at this too",
        5,
      )),
    )
  assert after_user.shared.queued == []
    as "the committed user turn replaces the echo that stood in for it"
}

/// This terminal's own steer does not retire the prompt it queued behind.
///
/// Both entries arrive as an ordinary user turn on the active strand, so
/// nothing in the entry itself says which is which. The steer commits during
/// the run and the held prompt is drained only once that run has settled, and
/// the interjection recorded at submission is what carries that order across
/// to the retirement rule. Without it the operator queues a prompt, steers the
/// running turn, and watches their queued line vanish while the daemon is
/// still holding it.
pub fn a_steer_does_not_retire_the_prompt_queued_behind_it_test() {
  let live = live_model("look at this too")
  let submitted = tui.update(backend.KeyPress("enter"), live)
  let steered =
    tui.update(
      backend.KeyPress("enter"),
      tui_model.Model(
        ..submitted,
        view: submitted.view
          |> view_set.submission_mode(tui_model.SteerNow)
          |> view_set.input(text_area.state_from_string(
            "actually try the other file",
          )),
      ),
    )
  assert steered.shared.queued
    == [
      transcript_line.Interjection,
      transcript_line.HeldPrompt("look at this too"),
    ]
    as "premise: the steer commits before the prompt the daemon still holds"

  let after_steer_entry =
    inbound.accept_connection_message(
      steered,
      connection_event.Incoming(gateway.user_entry(
        "main",
        "actually try the other file",
        5,
      )),
    )
  assert after_steer_entry.shared.queued
    == [transcript_line.HeldPrompt("look at this too")]
    as "the steer's own entry retires the steer, not the prompt behind it"

  let after_prompt_entry =
    inbound.accept_connection_message(
      after_steer_entry,
      connection_event.Incoming(gateway.user_entry(
        "main",
        "look at this too",
        6,
      )),
    )
  assert after_prompt_entry.shared.queued == []
    as "the drained prompt's entry then retires the echo standing for it"
}

/// An abort cancels this terminal's queued steer, so its echo record goes too.
///
/// Abort's contract is asymmetric, and the asymmetry is the whole test: the
/// run's still-queued steer and follow-up items are drained without ever
/// committing, while a held prompt lives in the gateway rather than the run
/// and drains once the strand goes idle. An interjection left in the queue
/// therefore waits for an entry that will never arrive, and absorbs the
/// drained prompt's entry instead — leaving the prompt's echo on screen for
/// the rest of the session.
pub fn an_abort_retires_the_steer_it_cancelled_test() {
  let submitted =
    tui.update(backend.KeyPress("enter"), live_model("look at this too"))
  let steered =
    tui.update(
      backend.KeyPress("enter"),
      tui_model.Model(
        ..submitted,
        view: submitted.view
          |> view_set.submission_mode(tui_model.SteerNow)
          |> view_set.input(text_area.state_from_string(
            "actually try the other file",
          )),
      ),
    )
  assert steered.shared.queued
    == [
      transcript_line.Interjection,
      transcript_line.HeldPrompt("look at this too"),
    ]
    as "premise: the steer is recorded ahead of the prompt still being held"

  let aborted =
    inbound.apply_channel_update(
      steered,
      session_channel.Acknowledged("abort", "accepted"),
    )
  assert aborted.shared.queued
    == [transcript_line.HeldPrompt("look at this too")]
    as "the aborted steer commits no entry, so its record goes with the run"

  let drained =
    inbound.accept_connection_message(
      aborted,
      connection_event.Incoming(gateway.user_entry(
        "main",
        "look at this too",
        6,
      )),
    )
  assert drained.shared.queued == []
    as "the drained prompt's own entry then retires the echo standing for it"
}

/// A snapshot rebuilds the transcript, so the echoes drawn over it go too.
///
/// The gateway's hold queue outlives a client disconnect and drains on its
/// own, so a terminal that reconnects gets the committed entry in the
/// snapshot. An echo carried across the rebuild would sit under the entry it
/// stood for as a second copy of the same line, which is the duplicate the
/// retirement rule exists to avoid.
pub fn a_snapshot_clears_the_echoes_drawn_over_the_old_transcript_test() {
  let stale = {
    let base = live_model("")
    tui_model.Model(
      ..base,
      shared: base.shared
        |> shared_set.queued([transcript_line.HeldPrompt("look at this too")])
        |> shared_set.awaiting_outcome(
          Some(transcript_line.HeldPrompt("and one more thing")),
        ),
    )
  }
  let synchronized =
    inbound.accept_connection_message(
      stale,
      connection_event.Incoming(gateway.full_snapshot("demo")),
    )
  assert synchronized.shared.queued == []
    as "the server's own account of the strand replaces the local one"
  assert synchronized.shared.awaiting_outcome == None
    as "including the submission that was still waiting on the old socket"
}

/// A refused prompt takes its echo with it instead of leaving it on screen.
///
/// The daemon holds four prompts per strand and answers the fifth with
/// `code_conflict`. That prompt commits no entry, so nothing later would ever
/// retire an echo drawn for it, and before this it sat under the transcript
/// for the rest of the session claiming to be queued. The refusal is the
/// reply to the submission still awaiting an outcome, because the
/// conversation channel carries one mutation at a time.
pub fn a_refused_prompt_retires_its_own_echo_test() {
  let submitted = {
    let base = live_model("")
    tui_model.Model(
      ..base,
      shared: shared_set.awaiting_outcome(
        base.shared,
        Some(transcript_line.HeldPrompt("a fifth one")),
      ),
    )
  }
  let refused =
    inbound.accept_connection_message(
      submitted,
      connection_event.Incoming(gateway.server_error(
        "conflict",
        "the strand is busy and its queue is full",
      )),
    )
  assert refused.shared.awaiting_outcome == None
    as "a refusal retires the submission it refused"
  assert refused.shared.queued == []
    as "and the refused prompt never joins the queue it was refused from"
}

/// The echo is drawn under the live tail, where the operator is looking.
///
/// Position is the whole point of it: local notices are written above the
/// durable history, so an echo placed there would be off the top of the
/// screen in any session long enough for the wait to matter. The check is
/// that the queued line renders below an answer that is already on screen.
pub fn a_queued_echo_renders_below_the_live_transcript_test() {
  let inbox = connection.new_inbox()
  let steps =
    list.flatten([
      [
        virtual_backend.Deliver(
          connection_event.Incoming(gateway.full_snapshot("demo")),
        ),
        virtual_backend.Deliver(
          connection_event.Incoming(
            gateway.strands_snapshot([
              #("main", "main", "assistant"),
            ]),
          ),
        ),
        virtual_backend.Deliver(
          connection_event.Incoming(gateway.assistant_entry(
            "main",
            "earlier answer",
            3,
          )),
        ),
      ],
      "and one more thing"
        |> string.to_graphemes
        |> list.map(fn(character) {
          virtual_backend.Input(backend.KeyPress(character))
        }),
      [virtual_backend.Input(backend.KeyPress("enter"))],
    ])
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 20),
      steps,
      inbox,
    )
  let assert Ok(run) =
    tui.run_script(
      {
        let base = quiet_model(inbox)
        tui_model.Model(
          ..base,
          shared: shared_set.peer(base.shared, session_model.Replaying),
        )
      },
      script,
    )
    as "the scripted backend cannot refuse to start"
  let assert Ok(last) = list.last(run.frames)
    as "every run draws at least its initial frame"

  assert run.final.shared.queued
    == [transcript_line.HeldPrompt("and one more thing")]
    as "premise: the submission produced an echo to look for"
  let rows = string.split(frame.buffer_to_text(last), "\n")
  let assert Ok(answer_row) = row_containing(rows, "earlier answer")
    as "premise: the answer already on screen is visible"
  let assert Ok(echo_row) = row_containing(rows, "and one more thing")
    as "the echoed line is on screen the moment it is submitted"
  let assert Ok(marker_row) = row_containing(rows, "queued ·")
    as "the echo says what it is waiting for"

  assert echo_row > answer_row
    as "the echo is drawn under the transcript, not above the history"
  assert marker_row > echo_row
    as "the queued marker trails the lines it describes"
}

// The index of the first row containing `needle`, which is what an ordering
// check between two rendered lines compares.
fn row_containing(rows: List(String), needle: String) -> Result(Int, Nil) {
  rows
  |> list.index_map(fn(row, index) { #(row, index) })
  |> list.find_map(fn(pair) {
    let #(row, index) = pair
    case string.contains(row, needle) {
      True -> Ok(index)
      False -> Error(Nil)
    }
  })
}

// One attached-looking client whose active strand is mid-answer, with a
// draft in the editor. `Replaying` performs the whole local half of a
// submission and writes to no socket, which is the half these checks read.
fn live_model(draft: String) -> tui_model.Model {
  {
    let base = quiet_model(connection.new_inbox())
    tui_model.Model(
      shared: base.shared
        |> shared_set.peer(session_model.Replaying)
        |> shared_set.active_strand("main")
        |> shared_set.strands([
          Strand(id: "main", name: None, live_phase: Some("assistant")),
        ]),
      view: view_set.input(base.view, text_area.state_from_string(draft)),
    )
  }
}

pub fn prompt_history_restores_the_unsent_draft_test() {
  let history = ["newest", "older"]
  let #(index, draft, value) =
    submit.history_selection(history, 0, "", "unsent draft", True)
  assert #(index, draft, value) == #(1, "unsent draft", "newest")

  let #(index, draft, value) =
    submit.history_selection(history, index, draft, value, True)
  assert #(index, draft, value) == #(2, "unsent draft", "older")

  let #(index, draft, value) =
    submit.history_selection(history, index, draft, value, False)
  assert #(index, draft, value) == #(1, "unsent draft", "newest")

  assert submit.history_selection(history, index, draft, value, False)
    == #(0, "unsent draft", "unsent draft")
}

pub fn large_paste_becomes_a_compact_attachment_test() {
  let text = string.repeat("x", 2000)

  assert composer.classify(text)
    == composer.Compact(composer.Attachment(text:, estimated_tokens: 500))
  assert composer.summary([
      composer.Attachment(text:, estimated_tokens: 500),
    ])
    == Some("pasted ~500 tokens")
}

pub fn line_heavy_paste_becomes_a_compact_attachment_test() {
  let text = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight"

  let assert composer.Compact(_) = composer.classify(text)
}

pub fn compact_paste_expands_without_changing_its_bytes_test() {
  let pasted = "first\nsecond\nthird"
  let attachments = [composer.Attachment(pasted, 5)]

  assert composer.expand("summarize this", attachments)
    == "summarize this\n\nfirst\nsecond\nthird"
  assert composer.expand("", attachments) == pasted
}

pub fn compact_user_turn_is_reversible_in_detail_mode_test() {
  let text = string.repeat("four", 500)
  let collapsed = composer.transcript_text(text, False)

  assert string.contains(collapsed, "[~500 tokens · Ctrl+G to expand]")
  assert string.length(collapsed) < string.length(text)
  assert composer.transcript_text(text, True) == text
}

// A heartbeat sits under both paste thresholds — seven lines and about a
// hundred tokens — so before it was recognised as an injection it printed
// in full, which is the whole reason this collapse exists rather than a
// lowered threshold that would also swallow ordinary pastes.
pub fn a_harness_injection_collapses_to_its_attribution_line_test() {
  let text =
    "[loom] scheduled heartbeat \"pulse\"\n\n"
    <> "This is standing operator configuration, firing automatically on a "
    <> "timer.\n\n--- begin scheduled heartbeat \"pulse\" ---\nbody\n"
    <> "--- end scheduled heartbeat \"pulse\" ---"
  let collapsed = composer.transcript_text(text, False)

  assert collapsed == "[loom] scheduled heartbeat \"pulse\"  [Ctrl+G to expand]"
  assert !string.contains(collapsed, "standing operator configuration")
  assert !string.contains(collapsed, "body")
  // Reversible, exactly like the paste bound above it.
  assert composer.transcript_text(text, True) == text
}

// The late marker rides on the attribution line precisely so it survives
// the collapse: it is the one fact about a fire that changes what the
// reader should do, and it would otherwise sit inside an unopened body.
pub fn a_late_heartbeat_says_so_while_collapsed_test() {
  let text = "[loom] scheduled heartbeat \"pulse\" (late)\n\nprose\n\nbody"

  assert composer.transcript_text(text, False)
    == "[loom] scheduled heartbeat \"pulse\" (late)  [Ctrl+G to expand]"
}

pub fn an_ordinary_turn_is_not_treated_as_an_injection_test() {
  assert composer.harness_injection_summary("ordinary turn") == None
  // The marker has to start the message, not merely appear in it.
  assert composer.harness_injection_summary("see [loom] here\nand here") == None
  assert composer.transcript_text("short", False) == "short"
}

// A one-line injection is already its own summary, so there is nothing to
// fold and no affordance to advertise.
pub fn a_single_line_injection_is_left_alone_test() {
  assert composer.harness_injection_summary("[loom] something") == None
  assert composer.transcript_text("[loom] something", False)
    == "[loom] something"
}

// A session saved by an older release holds the distilled memory digest as a
// user message of its own, which is not owner text and can run to twenty
// kilobytes. It folds to a count of its digest lines and reopens to exactly
// the text it was.
pub fn a_memory_context_collapses_to_a_line_count_test() {
  let text =
    composer.memory_attribution_lead
    <> "sessions.\n\n"
    <> composer.memory_fence
    <> "\n- (fact) one\n- (fact) two\n- (fact) three\n```"
  let collapsed = composer.transcript_text(text, False)

  assert collapsed == "memory context (3 lines)  [Ctrl+G to expand]"
  assert composer.transcript_text(text, True) == text
}

// Recognition needs the attribution to start the message and the fence to
// follow it, so an owner who quotes either does not lose their own text.
pub fn a_prompt_that_mentions_memory_is_not_folded_test() {
  assert composer.memory_context_lines("```loom-memory\n- a\n```") == None
  assert composer.memory_context_lines(
      composer.memory_attribution_lead <> "sessions, but no fence",
    )
    == None
  assert composer.transcript_text("what is in my memory?", False)
    == "what is in my memory?"
}

pub fn backspace_drops_only_the_newest_paste_test() {
  let first = composer.Attachment("first", 2)
  let second = composer.Attachment("second", 2)

  assert composer.drop_last([first, second]) == [first]
  assert composer.drop_last([]) == []
}

pub fn dropped_path_parsing_never_performs_shell_expansion_test() {
  assert image_drop.pasted_path("/tmp/one\\ two.png")
    == Some("/tmp/one two.png")
  assert image_drop.pasted_path("'/tmp/one two.png'")
    == Some("/tmp/one two.png")
  assert image_drop.pasted_path("/tmp/one.png /tmp/two.png") == None
  assert image_drop.pasted_path("$(touch /tmp/never)") == None
}

pub fn image_magic_and_size_admission_test() {
  assert image_drop.media_type(<<
      0x89,
      0x50,
      0x4E,
      0x47,
      0x0D,
      0x0A,
      0x1A,
      0x0A,
    >>)
    == Some("image/png")
  assert image_drop.media_type(<<0xFF, 0xD8, 0xFF>>) == Some("image/jpeg")
  assert image_drop.media_type(<<"GIF89a":utf8>>) == Some("image/gif")
  assert image_drop.media_type(<<"RIFF":utf8, 0:32, "WEBP":utf8>>)
    == Some("image/webp")
  assert image_drop.media_type(<<"not an image":utf8>>) == None
  assert image_drop.size_allowed(pasted_image.max_image_bytes)
  assert !image_drop.size_allowed(pasted_image.max_image_bytes + 1)
}

pub fn supported_image_paste_keeps_path_out_of_the_wire_block_test() {
  let path = "build/tui-golden-drop.png"
  let bytes = <<
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
    0x01,
  >>
  let assert Ok(Nil) = simplifile.write_bits(to: path, bits: bytes)
  let assert Ok(Some(image)) = image_drop.load_paste(path)
  let _ = simplifile.delete(path)
  let pasted_image.Image(filename:, mime_type:, byte_size:, data:, ..) = image
  assert filename == "tui-golden-drop.png"
  assert mime_type == "image/png"
  assert byte_size == bit_array.byte_size(bytes)
  let content = commands.image_prompt_content("inspect this", [image])
  assert content
    == [
      message.UserText("inspect this", None),
      message.UserImage(data, mime_type),
    ]
  let frame = protocol.prompt_content(18, "main", content)
  assert !string.contains(frame, path)
  assert frame
    == "{\"v\":2,\"id\":18,\"cmd\":\"prompt_content\",\"body\":{\"strand\":\"main\",\"content\":[{\"type\":\"text\",\"text\":\"inspect this\"},{\"type\":\"image\",\"data\":\"iVBORw0KGgoB\",\"mimeType\":\"image/png\"}]}}"
}

pub fn unsupported_regular_file_stays_ordinary_text_test() {
  let path = "build/tui-golden-drop.txt"
  let assert Ok(Nil) =
    simplifile.write_bits(to: path, bits: <<"ordinary text":utf8>>)
  let result = image_drop.load_paste(path)
  let _ = simplifile.delete(path)

  assert result == Ok(None)
}

pub fn bounded_image_read_refuses_growth_past_the_limit_test() {
  let path = "build/tui-bounded-drop.bin"
  let assert Ok(Nil) =
    simplifile.write_bits(to: path, bits: <<"thirteen bytes":utf8>>)
  let result = ffi_file.read_bounded(path, 12)
  let _ = simplifile.delete(path)

  assert result == Error("file exceeds the bounded read limit")
}

pub fn file_read_worker_has_a_bounded_wait_test() {
  let result =
    ffi_file.read_safely_within(
      fn() {
        process.sleep(20)
        Ok(<<>>)
      },
      1,
    )

  assert result == Error("file read timed out")
}

pub fn image_attachment_summary_sanitizes_the_filename_test() {
  let image =
    test_image("\u{1b}]0;spoof\u{7}\u{1b}[31mred.png\u{1b}[0m\nnext", 1)

  assert composer.summary([composer.ImageAttachment(image)])
    == Some("red.png next · image/png · 1 B")
}

/// An attached image must not cost the editor its width.
///
/// The chip row is taken off the top of the prompt interior, so the editor
/// keeps every column it had beneath the count and filename. Both halves are asserted:
/// a layout that gave the editor the full rectangle would pass a width
/// check alone while drawing the chip over the first line of the prompt.
pub fn attachment_chips_stack_above_a_full_width_editor_test() {
  let area = geometry.rect_new(1, 10, 80, 4)

  let #(no_chips, whole_area) = layout.input_layout(area, [])
  assert no_chips == geometry.rect_zero()
    as "an unattached prompt draws no chip row"
  assert whole_area == area
    as "an unattached prompt gives the editor the whole interior"

  let image = test_image("screenshot.png", 1000)
  let #(chips, editor) =
    layout.input_layout(area, [composer.ImageAttachment(image)])

  assert chips == geometry.rect_new(1, 10, 80, 2)
    as "the image has a count row and a filename row"
  assert editor == geometry.rect_new(1, 12, 80, 2)
    as "the editor keeps the full width below the image list"
}

pub fn image_attachments_have_count_and_aggregate_byte_limits_test() {
  let assert Ok(one) =
    composer.admit_attachment([], composer.ImageAttachment(test_image("1", 1)))
  let assert Ok(two) =
    composer.admit_attachment(one, composer.ImageAttachment(test_image("2", 1)))
  let assert Ok(three) =
    composer.admit_attachment(two, composer.ImageAttachment(test_image("3", 1)))
  let assert Ok(four) =
    composer.admit_attachment(
      three,
      composer.ImageAttachment(test_image("4", 1)),
    )

  assert composer.admit_attachment(
      four,
      composer.ImageAttachment(test_image("5", 1)),
    )
    == Error("not attached: 5; 4/4 images retained (per-prompt limit)")

  let full =
    composer.ImageAttachment(test_image(
      "full",
      composer.max_image_attachment_bytes,
    ))
  let assert Ok(at_limit) = composer.admit_attachment([], full)
  assert composer.admit_attachment(
      at_limit,
      composer.ImageAttachment(test_image("overflow", 1)),
    )
    == Error("a prompt may attach at most 20 MiB of images")
}

pub fn image_attachments_keep_drop_order_and_remove_the_newest_test() {
  let first =
    pasted_image.Image(
      local_path: "/tmp/a.png",
      filename: "a.png",
      mime_type: "image/png",
      byte_size: 1,
      data: "YQ==",
    )
  let second =
    pasted_image.Image(
      local_path: "/tmp/b.jpg",
      filename: "b.jpg",
      mime_type: "image/jpeg",
      byte_size: 1,
      data: "Yg==",
    )
  let attachments = [
    composer.ImageAttachment(first),
    composer.ImageAttachment(second),
  ]

  assert composer.images(attachments) == [first, second]
  assert composer.drop_last(attachments) == [composer.ImageAttachment(first)]
  assert composer.summary(attachments)
    == Some("2 images · a.png image/png 1 B · b.jpg image/jpeg 1 B")
  assert commands.image_prompt_content("", composer.images(attachments))
    == [
      message.UserImage("YQ==", "image/png"),
      message.UserImage("Yg==", "image/jpeg"),
    ]
}

fn test_image(filename: String, byte_size: Int) -> pasted_image.Image {
  pasted_image.Image(
    local_path: "/tmp/" <> filename,
    filename:,
    mime_type: "image/png",
    byte_size:,
    data: "YQ==",
  )
}

/// An image prompt goes out while the strand is running.
///
/// The client used to refuse one, because `prompt` on a busy strand was a
/// conflict. The daemon now holds it and drains it when the run settles, so
/// the refusal only cost the operator their attachment. `Replaying` is the
/// peer here because it performs the whole local half of a submission and
/// writes nothing to a socket, which is exactly the half under test.
pub fn an_image_prompt_is_submitted_while_the_strand_is_live_test() {
  let live = {
    let base = quiet_model(connection.new_inbox())
    tui_model.Model(
      shared: base.shared
        |> shared_set.peer(session_model.Replaying)
        |> shared_set.active_strand("main")
        |> shared_set.strands([
          Strand(id: "main", name: None, live_phase: Some("assistant")),
        ])
        |> shared_set.attachments([
          composer.ImageAttachment(test_image("shot.png", 12)),
        ]),
      view: view_set.input(
        base.view,
        text_area.state_from_string("what is wrong with this screen"),
      ),
    )
  }

  let submitted = tui.update(backend.KeyPress("enter"), live)

  assert submitted.shared.submitting == Some("main")
    as "the image prompt was submitted rather than refused"
  assert submitted.shared.attachments == []
    as "a submitted image prompt clears the composer"
  assert !list.any(submitted.shared.transcript, fn(line) {
    line.speaker == transcript_line.Failure
  })
    as "no local refusal was written"
}

pub fn code_mode_program_renders_as_gleam_test() {
  let arguments =
    json.Object([
      #(
        "program",
        json.String(
          "import cap/report\n\npub fn main() {\n  report.text(\"live\")\n}",
        ),
      ),
    ])

  assert transcript_lines.code_mode_program("code_mode", arguments, False)
    == Some(
      "```gleam\nimport cap/report\n\npub fn main() {\n  report.text(\"live\")\n}\n```",
    )
}

pub fn code_mode_program_preview_is_bounded_test() {
  let source = string.repeat("// preview row\n", 5) <> "// LINE_6\n// LINE_7"
  let arguments = json.Object([#("program", json.String(source))])
  let assert Some(collapsed) =
    transcript_lines.code_mode_program("code_mode", arguments, False)
    as "A valid source field has a compact preview"
  let assert Some(expanded) =
    transcript_lines.code_mode_program("code_mode", arguments, True)
    as "A valid source field can be expanded"

  assert string.contains(collapsed, "LINE_6")
  assert !string.contains(collapsed, "LINE_7")
  assert string.contains(collapsed, "// …")
  assert string.contains(expanded, "LINE_7")
}

pub fn bash_tool_call_shows_the_command_not_its_json_envelope_test() {
  let arguments =
    json.Object([#("command", json.String("gleam test --target erlang"))])

  assert transcript_lines.tool_call_summary("bash", arguments, False)
    == "Bash(gleam test --target erlang)"
  assert transcript_lines.tool_call_summary("bash", arguments, True)
    == "Bash($ gleam test --target erlang)"
}

// A `propose` call is the one tool row whose arguments were ever shown as raw
// JSON, and that is exactly the row a person reads before approving a
// configuration change. It says what file and how much changes instead, and
// its expanded detail draws the edit as a diff rather than as escaped quotes.
pub fn propose_tool_call_says_what_would_change_test() {
  let arguments =
    json.Object([
      #("target", json.String("config")),
      #("old", json.String("model_id = \"v4-flash\"")),
      #("new", json.String("model_id = \"v41-flash\"")),
      #("rationale", json.String("the snapshot is retired")),
    ])

  let compact = transcript_lines.tool_call_summary("propose", arguments, False)
  assert compact
    == "propose · the configuration · +1 -1 · the snapshot is retired"

  // Nothing of the transport envelope survives: no braces, no key names, and
  // no escaped quote standing in for a quote the model wrote.
  assert !string.contains(compact, "{")
  assert !string.contains(compact, "\\\"")

  // The same call expanded keeps the same one-line summary, and its detail
  // rows carry the edit as the diff it is.
  assert transcript_lines.tool_call_summary("propose", arguments, True)
    == compact
  let detail =
    transcript_lines.assistant_block_lines(
      message.AssistantToolCall(message.ToolCall(
        id: "call-1",
        name: "propose",
        arguments: arguments,
        thought_signature: None,
        namespace: None,
      )),
      False,
      None,
    )
    |> list.map(fn(line) { line.text })
    |> string.join("\n")
  assert string.contains(detail, "-model_id = \"v4-flash\"")
  assert string.contains(detail, "+model_id = \"v41-flash\"")
}

// A run of reads on one file is only distinguishable in the transcript if
// the row says which window each one asked for, and the absence of
// `offset` has to be visible as an absence.
pub fn fs_read_tool_call_shows_the_window_it_asked_for_test() {
  let window = fn(fields) {
    transcript_lines.tool_call_summary("fs_read", json.Object(fields), False)
  }
  let path = #("path", json.String("a/b.gleam"))

  assert window([path]) == "fs_read · a/b.gleam"
  assert window([path, #("limit", json.Int(45))])
    == "fs_read · a/b.gleam · limit 45"
  assert window([path, #("offset", json.Int(1010))])
    == "fs_read · a/b.gleam · offset 1010"
  assert window([path, #("offset", json.Int(1010)), #("limit", json.Int(32))])
    == "fs_read · a/b.gleam · offset 1010 limit 32"
}

// A write and an edit take no window, so their rows are unchanged.
pub fn fs_edit_tool_call_shows_only_its_path_test() {
  assert transcript_lines.tool_call_summary(
      "fs_edit",
      json.Object([
        #("path", json.String("a/b.gleam")),
        #("digest", json.String("abcdef0123456789-42")),
      ]),
      False,
    )
    == "fs_edit · a/b.gleam"
}

pub fn live_tool_call_hides_partial_json_arguments_test() {
  assert transcript_lines.live_tool_call_summary("bash")
    == "bash · preparing arguments…"
}

pub fn markdown_diff_lines_have_distinct_styles_test() {
  let assert [
    _,
    span.Line(spans: [_, span.Span(style: removed, ..)], ..),
    span.Line(spans: [_, span.Span(style: added, ..)], ..),
    ..
  ] = markdown.render("```diff\n-old\n+new\n```", 80)

  assert removed == theme.diff_removed()
  assert added == theme.diff_added()
}

pub fn modal_quiet_style_does_not_dim_its_background_test() {
  let style.Style(modifier:, bg:, ..) = theme.overlay_quiet()
  assert style.is_none(modifier)
  assert bg == theme.graphite
}

pub fn injected_agent_notes_are_recognized_as_machine_context_test() {
  let value =
    message.UserMessage(
      content: [
        message.UserText(
          text: "Your own notes for strand `main`, newest first — quoted.\n```agent-notes\nperf/cache = true\n```",
          text_signature: None,
        ),
      ],
      timestamp: 1,
      origin: None,
    )

  assert transcript_lines.agent_notes_payload(value)
    == Some("perf/cache = true")
}

pub fn ordinary_user_text_is_not_mistaken_for_agent_notes_test() {
  let value =
    message.UserMessage(
      content: [message.UserText(text: "show my notes", text_signature: None)],
      timestamp: 1,
      origin: None,
    )

  assert transcript_lines.agent_notes_payload(value) == None
}

pub fn long_prompt_wraps_without_changing_its_source_test() {
  let source = "check out the current diff and explain the remaining work"
  let state = text_area.state_from_string(source)
  let view = layout.input_view_state(state, 12)

  assert text_area.value(state) == source
  assert view.lines
    == [
      "check out th",
      "e current di",
      "ff and expla",
      "in the remai",
      "ning work",
    ]
  assert view.cursor_y == 4
  assert view.cursor_x == 9
}

pub fn prompt_cursor_moves_to_the_next_visual_row_at_a_wrap_boundary_test() {
  let state = text_area.state_from_string("abcdefghijkl")
  let view = layout.input_view_state(state, 12)

  assert view.lines == ["abcdefghijkl", ""]
  assert view.cursor_y == 1
  assert view.cursor_x == 0
}

pub fn prompt_wrap_uses_terminal_cells_for_wide_graphemes_test() {
  let state = text_area.state_from_string("ab界cd")
  let view = layout.input_view_state(state, 4)

  assert view.lines == ["ab界", "cd"]
  assert view.cursor_y == 1
  assert view.cursor_x == 2
}

pub fn buffer_to_lines_skips_wide_continuation_cells_test() {
  let screen = geometry.rect_new(0, 0, 6, 2)
  let drawn =
    buffer.buffer_new(screen)
    |> buffer.set_string(
      Position(0, 0),
      "\u{4F60}\u{597D}",
      style.default_style(),
    )
    |> buffer.set_string(Position(0, 1), "ok", style.default_style())

  // Two wide glyphs fill four cells, and the two continuation markers must
  // not become spaces or the row would be wider than the terminal drew it.
  assert frame.buffer_to_lines(drawn) == ["\u{4F60}\u{597D}", "ok"]
  assert frame.buffer_to_text(drawn) == "\u{4F60}\u{597D}\nok"
}

pub fn a_script_draws_one_frame_per_event_test() {
  let inbox = connection.new_inbox()
  let model = quiet_model(inbox)
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [virtual_backend.Input(backend.KeyPress("/"))],
      inbox,
    )

  // The initial resize etui synthesizes, the scripted key, and the two
  // settling ticks: four iterations, four frames.
  let assert Ok(run) = tui.run_script(model, script)
  assert list.length(run.frames) == 4
  let assert Ok(last) = list.last(run.frames)
  assert string.contains(frame.buffer_to_text(last), "/diff")
}

pub fn a_scripted_resize_moves_the_reported_size_test() {
  let inbox = connection.new_inbox()
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 40, height: 10),
      [virtual_backend.Input(backend.Resize(72, 20))],
      inbox,
    )
  let assert Ok(run) = tui.run_script(quiet_model(inbox), script)
  let assert Ok(last) = list.last(run.frames)
  assert list.length(frame.buffer_to_lines(last)) == 20
}

pub fn a_delivered_message_reaches_the_model_test() {
  let inbox = connection.new_inbox()
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 72, height: 14),
      [
        virtual_backend.Deliver(
          connection_event.Incoming(gateway.full_snapshot("demo")),
        ),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(quiet_model(inbox), script)
  let assert Ok(last) = list.last(run.frames)
  assert string.contains(frame.buffer_to_text(last), "attached to session")
}

// A model with the demo scaffolding removed, so a frame shows only what the
// script put there. The workspace is fixed rather than discovered: the footer
// prints it, and the checkout path is not a property of the client.
fn quiet_model(
  inbox: process.Subject(connection_event.Message),
) -> tui_model.Model {
  {
    let base =
      tui.new_model(inbox, workspace.Context(path: "/w/demo", branch: None))
    tui_model.Model(
      ..base,
      shared: base.shared
        |> shared_set.transcript([])
        |> shared_set.strands([])
        |> shared_set.notice("ready"),
    )
  }
}

/// Every recordable shape survives the round trip, including the text that
/// a hand-rolled encoder would break on: a quote, a backslash, a newline,
/// and a codepoint outside the basic plane.
pub fn a_recording_line_round_trips_test() {
  let awkward = "a\"b\\c\nd\u{1F600}"
  let moments = [
    recording.Moment(0, recording.Key(text: "Enter")),
    recording.Moment(7, recording.Key(text: awkward)),
    recording.Moment(19, recording.Pasted(text: awkward)),
    recording.Moment(23, recording.Resized(width: 120, height: 40)),
    recording.Moment(
      31,
      recording.Scrolled(x: 4, y: 9, direction: recording.ScrollUp),
    ),
    recording.Moment(
      37,
      recording.Scrolled(x: 0, y: 0, direction: recording.ScrollDown),
    ),
    recording.Moment(
      38,
      recording.Pressed(x: 2, y: 3, button: backend.MouseLeft),
    ),
    recording.Moment(
      39,
      recording.Dragged(x: 9, y: 3, button: backend.MouseMiddle),
    ),
    recording.Moment(
      40,
      recording.Released(x: 9, y: 4, button: backend.MouseRight),
    ),
    recording.Moment(41, recording.Arrived(connection_event.Connected)),
    recording.Moment(
      43,
      recording.Arrived(
        connection_event.Incoming(text: gateway.full_snapshot("s")),
      ),
    ),
    recording.Moment(
      47,
      recording.Arrived(connection_event.Closed(reason: awkward)),
    ),
    recording.Moment(
      53,
      recording.Arrived(connection_event.NetworkFault(reason: awkward)),
    ),
  ]

  // One line each, and no line may contain a newline of its own or the
  // file would decode as more moments than were written.
  list.each(moments, fn(moment) {
    let line = recording.encode_line(moment)
    assert !string.contains(line, "\n")
    assert recording.decode_line(line) == Ok(moment)
  })
}

pub fn a_malformed_recording_line_is_a_worded_error_test() {
  assert recording.decode_line("not json")
    |> result.is_error
  assert recording.decode_line("[1,2]")
    == Error("a recording line must be a JSON object")
  assert recording.decode_line("{\"t\":\"key\",\"key\":\"a\"}")
    == Error("at must be an integer")
  assert recording.decode_line("{\"at\":1,\"t\":\"key\"}")
    == Error("key must be a string")
  assert recording.decode_line("{\"at\":1,\"t\":\"scroll\",\"x\":1,\"y\":2}")
    == Error("scroll needs a boolean \"up\"")
  assert recording.decode_line("{\"at\":1,\"t\":\"wheel\"}")
    == Error("unknown recording event \"wheel\"")
  assert recording.decode_line(
      "{\"at\":1,\"t\":\"press\",\"x\":1,\"y\":2,\"button\":\"fourth\"}",
    )
    == Error("unknown mouse button \"fourth\"")
}

// The transcript's inner area on a 60x12 screen: one header row, then the
// panel border, so text starts at row 2, column 1.
const transcript_origin = Position(1, 1)

pub fn a_drag_over_the_transcript_copies_what_it_highlighted_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(transcript_line.System, "alpha beta"),
        transcript_line.Line(transcript_line.System, "gamma delta"),
      ]),
    )
  }
  let Position(x, y) = transcript_origin
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [
        virtual_backend.Input(backend.MousePress(x + 2, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseDrag(x + 4, y + 1, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(
          x + 4,
          y + 1,
          backend.MouseLeft,
        )),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  let assert Ok(last) = list.last(run.frames)
  let shown = frame.buffer_to_text(last)
  assert string.contains(shown, "copied 2 lines")

  // The highlight is on the cells the hand covered, and on no others: the
  // cell before the press is plain, the pressed cell and the released cell
  // are reversed.
  let reversed = fn(at) {
    style.has(buffer.cell_modifier(buffer.get_cell(last, at)), style.reverse())
  }
  assert reversed(Position(x + 2, y))
  assert reversed(Position(x + 4, y + 1))
  assert !reversed(Position(x + 1, y))
  assert !reversed(Position(x + 5, y + 1))

  // What was copied is what the frame showed under the selection the loop
  // stored, read back from the same buffer. The compact footer leaves room
  // for both lines, so this range covers the first line and its separator.
  let assert Some(selected) = run.final.view.selection
  assert selection.text(last, selected) == "alpha beta\n"
}

pub fn an_answer_opens_under_its_strand_name_test() {
  let inbox = connection.new_inbox()
  let model = assistant_copy_model(inbox)
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 18),
      [],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  let assert Ok(last) = list.last(run.frames)
  let rows = frame.buffer_to_lines(last)
  let assert Ok(heading_y) = row_containing(rows, "◆ main")
  let assert Ok(answer_y) = row_containing(rows, "  opening paragraph")
  let area = layout.hit_area(run.final, Position(2, 2))

  // The heading names the strand and the body sits under it, unshaded: the
  // heading, not a band, says whose words these are.
  assert answer_y == heading_y + 1
  assert !list.any(rows, string.contains(_, "◆ opening paragraph"))
  assert buffer.get_cell(last, Position(geometry.right(area) - 1, answer_y)).style.bg
    == style.Default
}

pub fn rendered_assistant_copy_keeps_authored_structure_test() {
  let inbox = connection.new_inbox()
  let model = assistant_copy_model(inbox)
  let preview =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 18),
      [],
      inbox,
    )
  let assert Ok(previewed) = tui.run_script(model, preview)
  let assert Ok(drawn) = list.last(previewed.frames)
  let rows = frame.buffer_to_lines(drawn)
  let assert Ok(first_y) = row_containing(rows, "  opening paragraph")
  let assert Ok(last_y) = row_containing(rows, "let answer = 1")
  let area = layout.hit_area(previewed.final, Position(2, 2))
  let last_x = area.position.x + 22
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 18),
      [
        virtual_backend.Input(backend.MousePress(
          area.position.x,
          first_y,
          backend.MouseLeft,
        )),
        virtual_backend.Input(backend.MouseRelease(
          last_x,
          last_y,
          backend.MouseLeft,
        )),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  let assert Some(selected) = run.final.view.selection
  let assert Some(original) = run.final.view.caches.selection_frame
  let copied =
    interaction.transcript_selection_text(
      original,
      selected,
      run.final.view.selection_gutters,
    )

  assert copied
    == "opening paragraph\n\nsecond paragraph\n\n▎ gleam\n▎   let answer = 1"
}

pub fn rendered_assistant_copy_handles_partial_and_reverse_drags_test() {
  let inbox = connection.new_inbox()
  let model = assistant_copy_model(inbox)
  let preview =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 18),
      [],
      inbox,
    )
  let assert Ok(previewed) = tui.run_script(model, preview)
  let assert Ok(drawn) = list.last(previewed.frames)
  let rows = frame.buffer_to_lines(drawn)
  let assert Ok(first_y) = row_containing(rows, "  opening paragraph")
  let assert Ok(last_y) = row_containing(rows, "let answer = 1")
  let area = layout.hit_area(previewed.final, Position(2, 2))
  let assert Some(tui_model.FrameCache(selection_gutters:, ..)) =
    previewed.final.view.caches.frame_cache
    as "the painted frame owns its copy layout"
  let partial =
    selection.start(area, Position(area.position.x + 4, last_y))
    |> selection.extend(Position(area.position.x + 10, last_y))

  // This range begins after the speaker gutter, inside the code's authored
  // indentation. Its actual cached prefix must not trim any selected text.
  assert interaction.transcript_selection_text(
      drawn,
      partial,
      selection_gutters,
    )
    == selection.text(drawn, partial)

  let backwards =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 18),
      [
        virtual_backend.Input(backend.MousePress(
          area.position.x + 22,
          last_y,
          backend.MouseLeft,
        )),
        virtual_backend.Input(backend.MouseRelease(
          area.position.x,
          first_y,
          backend.MouseLeft,
        )),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, backwards)
  let assert Some(selected) = run.final.view.selection
  let assert Some(original) = run.final.view.caches.selection_frame
  assert interaction.transcript_selection_text(
      original,
      selected,
      run.final.view.selection_gutters,
    )
    == "opening paragraph\n\nsecond paragraph\n\n▎ gleam\n▎   let answer = 1"
}

fn assistant_copy_model(
  inbox: process.Subject(connection_event.Message),
) -> tui_model.Model {
  {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(
          transcript_line.Assistant,
          "opening paragraph\n\nsecond paragraph\n\n```gleam\n  let answer = 1\n```",
        ),
      ]),
    )
  }
}

pub fn a_resize_drops_a_settled_selection_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(transcript_line.System, "alpha beta"),
      ]),
    )
  }
  let Position(x, y) = transcript_origin
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [
        virtual_backend.Input(backend.MousePress(x, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(x + 3, y, backend.MouseLeft)),
        virtual_backend.Input(backend.Resize(80, 20)),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  assert run.final.view.selection == None
}

pub fn escape_clears_a_selection_without_interrupting_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(transcript_line.System, "alpha beta"),
      ]),
    )
  }
  let Position(x, y) = transcript_origin
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [
        virtual_backend.Input(backend.MousePress(x, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(x + 3, y, backend.MouseLeft)),
        virtual_backend.Input(backend.KeyPress("esc")),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  let assert Ok(last) = list.last(run.frames)
  assert run.final.view.selection == None
  assert string.contains(frame.buffer_to_text(last), "selection cleared")
  assert !style.has(
    buffer.cell_modifier(buffer.get_cell(last, Position(x, y))),
    style.reverse(),
  )
}

pub fn a_click_dismisses_a_settled_selection_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(transcript_line.System, "alpha beta"),
      ]),
    )
  }
  let Position(x, y) = transcript_origin
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [
        virtual_backend.Input(backend.MousePress(x, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(x + 3, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MousePress(x, y, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(x, y, backend.MouseLeft)),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
  assert run.final.view.selection == None
}

pub fn a_press_outside_every_panel_selects_across_the_screen_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      view: base.view
        |> view_set.width(60)
        |> view_set.height(12),
    )
  }
  let screen = geometry.rect_new(0, 0, 60, 12)

  // The header row belongs to no panel; a transcript cell belongs to the
  // transcript's inner area, which excludes its border.
  assert layout.hit_area(model, Position(5, 0)) == screen
  let inner = layout.hit_area(model, transcript_origin)
  assert inner != screen
  assert geometry.contains(inner, transcript_origin)
  assert !geometry.contains(inner, Position(0, 1))
}

pub fn a_recording_file_decodes_in_order_test() {
  let path = "build/tui-recording-test.jsonl"
  let moments = [
    recording.Moment(0, recording.Resized(width: 72, height: 14)),
    recording.Moment(4, recording.Arrived(connection_event.Connected)),
    recording.Moment(9, recording.Key(text: "h")),
  ]
  let text =
    moments
    |> list.map(recording.encode_line)
    |> string.join("\n")
  let assert Ok(Nil) = simplifile.write(path, text <> "\n")

  // The trailing newline every appended file carries must not decode as a
  // fourth, empty moment.
  assert recording.decode_file(path) == Ok(moments)
  let assert Ok(Nil) = simplifile.delete(path)
}

// ─────────────────────────────────────────────────────────────────
// Frame snapshots
//
// Each of these drives the shipped loop under the virtual backend and pins
// the last frame it drew. They are the only tests that see the client the
// way an operator does, so they are written as scripts — keys and gateway
// frames — rather than as models assembled field by field, except where the
// state is one only a clock can produce.

// The three widths are the row-count thresholds `footer_rows` decides
// from: the sections' fixed caps summed, so a snapshot moves only when
// those caps or the sections' text do, never while a turn runs.
pub fn footer_snapshot_one_row_test() {
  snapshot_test.assert_snapshot(
    "footer-one-row",
    last_frame(quiet_model(connection.new_inbox()), 222, 12, []),
  )
}

pub fn footer_snapshot_two_rows_test() {
  snapshot_test.assert_snapshot(
    "footer-two-rows",
    last_frame(quiet_model(connection.new_inbox()), 133, 12, []),
  )
}

pub fn footer_snapshot_three_rows_test() {
  snapshot_test.assert_snapshot(
    "footer-three-rows",
    last_frame(quiet_model(connection.new_inbox()), 50, 12, []),
  )
}

pub fn usage_footer_snapshot_without_a_rate_test() {
  // A settlement that never streamed leaves the rate unknown, so the tail
  // of the usage row is the cost and nothing after it.
  let inbox = connection.new_inbox()
  snapshot_test.assert_snapshot(
    "usage-footer-plain",
    last_frame(quiet_model(inbox), 96, 12, [
      virtual_backend.Deliver(
        connection_event.Incoming(gateway.usage("main", 1200, 340, 0.0125)),
      ),
    ]),
  )
}

pub fn usage_footer_snapshot_with_a_rate_test() {
  // The rate is the one footer field a clock produces, so it is set on the
  // model rather than raced for over the wire.
  let inbox = connection.new_inbox()
  let timed = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.output_rate_tps(base.shared, Some(87)),
    )
  }
  snapshot_test.assert_snapshot(
    "usage-footer-with-rate",
    last_frame(timed, 96, 12, [
      virtual_backend.Deliver(
        connection_event.Incoming(gateway.usage("main", 1200, 340, 0.0125)),
      ),
    ]),
  )
}

pub fn command_palette_snapshot_test() {
  let inbox = connection.new_inbox()
  snapshot_test.assert_snapshot(
    "command-palette-de",
    last_frame(quiet_model(inbox), 76, 18, typed("/de")),
  )
}

pub fn details_toggle_snapshot_test() {
  // Enter on the highlighted palette row runs the command, so this pins
  // the toggle's own label beside the agent count — the pair the status
  // section's forty-two cells have to hold without cutting either.
  let inbox = connection.new_inbox()
  let script = list.append(typed("/details"), [key("enter")])
  snapshot_test.assert_snapshot(
    "details-toggled",
    last_frame(quiet_model(inbox), 96, 14, script),
  )
}

pub fn transcript_snapshot_test() {
  let inbox = connection.new_inbox()
  snapshot_test.assert_snapshot(
    "transcript-turn-and-tool",
    last_frame(quiet_model(inbox), 84, 24, conversation_steps()),
  )
}

pub fn replay_round_trip_snapshot_test() {
  let path = "build/tui-replay-round-trip.jsonl"
  let text =
    conversation_moments()
    |> list.map(recording.encode_line)
    |> string.join("\n")
  let assert Ok(Nil) = simplifile.write(path, text <> "\n")

  // The same decode-and-drive path `loom replay` runs, so a change that
  // broke the command would fail here rather than in a manual check.
  let assert Ok(moments) = recording.decode_file(path)
  let assert Ok(frames) =
    tui.replay_steps(
      recording.to_steps(moments),
      backend.TerminalSize(width: 84, height: 24),
    )
  let assert Ok(last) = list.last(frames)
  let assert Ok(Nil) = simplifile.delete(path)

  snapshot_test.assert_snapshot("replay-transcript", frame.buffer_to_text(last))
}

pub fn a_replay_invents_no_catalogue_test() {
  // The demo catalogue belongs to the demo peer. `connect_remote` empties
  // it, so a live client whose server never sent a models snapshot opens
  // an empty selector; a replay of that session must open the same one,
  // not the four entries `new_model` seeds for `--demo`. The same rule
  // that stops a replay echoing a prompt.
  //
  // The selector is where the catalogue is visible: the footer's model
  // label is seeded on both paths alike, so it proves nothing either way.
  let script = list.flatten([typed("/models"), [key("enter")]])
  let assert Ok(frames) =
    tui.replay_steps(script, backend.TerminalSize(width: 133, height: 20))
  let assert Ok(drawn) = list.last(frames)
  let text = frame.buffer_to_text(drawn)
  assert string.contains(text, "replay")
  assert !string.contains(text, "baseten-deepseek-v4-flash")
}

pub fn a_live_recording_replays_to_its_settled_frame_test() {
  // `test/recordings/gemini-flash-reply.jsonl` was recorded with
  // `loom --record` against a real server and a real Gemini turn: the
  // attach, the catalogue snapshots, one prompt, and its stream, usage and
  // settlement. Replaying it is the whole point of the format — a bug seen
  // in a live pane becomes a frame a test can hold.
  //
  // The recording stops at the settled turn and the golden pins the *last*
  // frame, both for the same reason. Only the last frame is reproducible:
  // whether a key press draws a fresh frame or leaves the previous one on
  // screen depends on how long ago the client last drew, while the settling
  // tick that ends a replay is a flush point. Indexing into the middle
  // would be a golden that changes with the machine.
  let assert Ok(moments) =
    recording.decode_file("test/recordings/gemini-flash-reply.jsonl")
  let assert Ok(frames) =
    tui.replay_steps(
      recording.to_steps(moments),
      backend.TerminalSize(width: 133, height: 40),
    )
  let assert Ok(settled) = list.last(frames)

  // A golden that could be satisfied by an empty screen proves nothing, so
  // the reply and the settled phase are asserted before the picture. The
  // operator's own turn must appear exactly once: the server echoed it as
  // an entry, and a replay that also drew a local copy would show two.
  let text = frame.buffer_to_text(settled)
  assert string.contains(text, "The recording works.")
  assert string.contains(text, "main: done")

  // The golden is only reproducible because the fixture ends settled. A
  // live strand paints the elapsed seconds of the *replay* into the
  // prompt border, so a fixture truncated mid-turn would flake under
  // load; the idle border title is that property, asserted.
  assert string.contains(text, "· idle")
  assert !string.contains(text, "Design-preview echo received.")
  assert count_occurrences(text, "Reply with exactly this sentence") == 1
  snapshot_test.assert_snapshot("live-gemini-flash-reply", text)
}

/// A blank last row survives the golden round trip.
///
/// `write` appends one newline and the comparison takes one back off. An
/// asymmetric pair — stripping every trailing newline on read — would make
/// this frame permanently unmatchable against its own freshly written
/// golden, which is the shape of a bug this pins.
pub fn a_snapshot_keeps_a_blank_last_row_test() {
  let screen = geometry.rect_new(0, 0, 6, 3)
  snapshot_test.assert_snapshot(
    "blank-rows",
    frame.buffer_to_text(buffer.buffer_new(screen)),
  )
}

fn count_occurrences(text: String, needle: String) -> Int {
  case string.split_once(text, needle) {
    Ok(#(_before, after)) -> 1 + count_occurrences(after, needle)
    Error(Nil) -> 0
  }
}

// One session's worth of traffic: an attach, a user turn, a tool call and
// its failing result, and a stream fragment that has not settled yet. The
// delta comes last because a settled entry clears its strand's fragments.
//
// Typed as inbound messages rather than as script steps, so the script and
// the recording below are both derived from it and neither can lose a
// field converting to the other.
fn conversation() -> List(connection_event.Message) {
  [
    connection_event.Connected,
    connection_event.Incoming(gateway.full_snapshot("demo")),
    connection_event.Incoming(gateway.user_entry("main", "run the tests", 1)),
    connection_event.Incoming(gateway.tool_call_entry(
      "main",
      "bash",
      "make check-tui",
      2,
    )),
    connection_event.Incoming(gateway.tool_result_entry(
      "main",
      "error: compilation failed\n  test/tui_test.gleam:12",
      3,
    )),
    connection_event.Incoming(gateway.stream_delta(
      "main",
      "text",
      "Looking at the failure now.",
    )),
  ]
}

fn conversation_steps() -> List(virtual_backend.Step) {
  list.map(conversation(), fn(message) { virtual_backend.Deliver(message:) })
}

// The same traffic as a recording, so the round-trip test writes a file the
// CLI would have written.
fn conversation_moments() -> List(recording.Moment) {
  conversation()
  |> list.index_map(fn(message, index) {
    recording.Moment(at_ms: index * 10, event: recording.Arrived(message:))
  })
}

fn typed(text: String) -> List(virtual_backend.Step) {
  text |> string.to_graphemes |> list.map(key)
}

fn key(name: String) -> virtual_backend.Step {
  virtual_backend.Input(backend.KeyPress(name))
}

// Every snapshot ends the same way: run the script on a fixed screen and
// take the frame the settling ticks flushed.
fn last_frame(
  model: tui_model.Model,
  width: Int,
  height: Int,
  steps: List(virtual_backend.Step),
) -> String {
  let script =
    virtual_backend.script(
      backend.TerminalSize(width:, height:),
      steps,
      buffered.sender(model.shared.inbox),
    )
  let assert Ok(run) = tui.run_script(model, script)
  let assert Ok(last) = list.last(run.frames)
  frame.buffer_to_text(last)
}

pub fn a_selection_keeps_its_original_cells_during_incoming_output_test() {
  let inbox = connection.new_inbox()
  let model = {
    let base = quiet_model(inbox)
    tui_model.Model(
      ..base,
      shared: shared_set.transcript(base.shared, [
        transcript_line.Line(transcript_line.System, "alpha beta"),
        transcript_line.Line(transcript_line.System, "gamma delta"),
      ]),
    )
  }
  let Position(x, y) = transcript_origin
  let script =
    virtual_backend.script(
      backend.TerminalSize(width: 60, height: 12),
      [
        virtual_backend.Input(backend.MousePress(x + 2, y, backend.MouseLeft)),
        virtual_backend.Deliver(
          connection_event.Incoming(gateway.assistant_entry(
            "main",
            "NEW_TEXT_MUST_NOT_REPLACE_SELECTION",
            4,
          )),
        ),
        virtual_backend.Input(backend.Tick),
        virtual_backend.Input(backend.KeyPress("ctrl+g")),
        virtual_backend.Input(backend.MouseDrag(x + 4, y + 1, backend.MouseLeft)),
        virtual_backend.Input(backend.MouseRelease(
          x + 4,
          y + 1,
          backend.MouseLeft,
        )),
      ],
      inbox,
    )
  let assert Ok(run) = tui.run_script(model, script)
    as "the native reducer completes the selection"
  let assert Some(selected) = run.final.view.selection
    as "the copied range remains highlighted"
  let assert Some(original) = run.final.view.caches.selection_frame
    as "the selection owns its original bounded screen"
  let assert Ok(last) = list.last(run.frames)
    as "the script painted a final frame"
  assert selection.text(last, selected) == selection.text(original, selected)
  assert selection.text(last, selected) == "alpha beta\n"
  assert list.any(run.final.shared.records, fn(record) { record.entry.seq == 4 })
    as "incoming output still advances the model behind the selected pane"
}

/// Each image has its own row even when long names would fill the old chip.
pub fn image_preview_lists_all_four_images_test() {
  let attachments =
    list.map(
      [
        "one-long-name.png",
        "two-long-name.png",
        "three-long-name.png",
        "four-long-name.png",
      ],
      fn(name) { composer.ImageAttachment(test_image(name, 10)) },
    )
  assert composer.preview_lines(attachments)
    == [
      "4/4 images attached",
      "1. one-long-name.png image/png 10 B",
      "2. two-long-name.png image/png 10 B",
      "3. three-long-name.png image/png 10 B",
      "4. four-long-name.png image/png 10 B",
    ]
  let #(images, editor) =
    layout.input_layout(geometry.rect_new(0, 0, 30, 8), attachments)
  assert images.size.height == 5
  assert editor.size.height == 3
  assert editor.size.width == 30

  // A short terminal must still leave a row for editing the prompt.
  let #(short_images, short_editor) =
    layout.input_layout(geometry.rect_new(0, 0, 30, 2), attachments)
  assert short_images.size.height == 1
  assert short_editor.size.height == 1
}

/// The complete frame, not only the summary helper, must show the fourth drop.
pub fn image_preview_renders_fourth_image_and_keeps_prompt_visible_test() {
  let model = {
    let base = quiet_model(connection.new_inbox())
    tui_model.Model(
      shared: shared_set.attachments(
        base.shared,
        list.map(["one.png", "two.png", "three.png", "four.png"], fn(name) {
          composer.ImageAttachment(test_image(name, 10))
        }),
      ),
      view: view_set.input(
        base.view,
        text_area.state_from_string("review these screenshots"),
      ),
    )
  }
  let #(drawn, _) = render.view(model, geometry.rect_new(0, 0, 50, 24))
  let shown = frame.buffer_to_text(drawn)
  assert string.contains(shown, "4/4 images attached")
  assert string.contains(shown, "1. one.png")
  assert string.contains(shown, "4. four.png")
  assert string.contains(shown, "review these screenshots")
}
