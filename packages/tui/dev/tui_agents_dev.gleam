//// A native, provider-free review fixture for the agent workspace.
////
//// These illustrative tasks enter through the same snapshot decoder and
//// presentation reducer as an attached session. They are not provider runs.
//// Keeping the fixture executable lets a reviewer reproduce narrow layouts,
//// navigation, draft ownership, and palette behavior in a real terminal.

import core/usage_evidence

import core/clock
import core/codec as core_codec
import core/entry
import core/ids
import core/json
import core/message
import core/register
import etui/app
import etui/backend
import etui/backend/default
import etui/widgets/textarea
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import machine/codec
import machine/operation
import machine/strand
import session_view/advisor_pending
import session_view/context_view
import session_view/goal_view
import session_view/live_jobs
import session_view/model as session_model
import session_view/notes_view
import session_view/protocol
import session_view/queued_input
import session_view/session_channel
import session_view/shared_set
import session_view/snapshot
import session_view/snapshot_view
import session_view/transcript_line
import session_view/transcript_lines
import session_view/worktree_view
import tui
import tui/agents
import tui/appearance
import tui/connection
import tui/inbound
import tui/internal/ffi_terminal
import tui/model as tui_model
import tui/queue_editor
import tui/render
import tui/tick
import tui/workspace
import tui_perf_dev

type Work {
  Active(tool: String)
  Complete
  Failed
  Held
}

type Agent {
  Agent(name: String, task: String, update: String, work: Work)
}

/// Opens an illustrative captured workspace in the native etui event loop.
///
/// ## Examples
///
/// ```sh
/// gleam dev agents dark
/// gleam dev agents light
/// gleam dev agents ansi
/// gleam dev agents plain
/// ```
pub fn run(palette: String) -> Nil {
  ffi_terminal.silence_logger()
  run_model(fixture_model(palette))
}

/// Opens the illustrative context observation without requesting a daemon.
///
/// This entry point exists only for native presentation review. The board is
/// fixture evidence, not a provider observation, and production `/context`
/// continues to require the live read lifecycle.
///
/// ## Examples
///
/// ```sh
/// gleam dev agents-context plain
/// ```
pub fn run_context(palette: String) -> Nil {
  ffi_terminal.silence_logger()
  let initial = fixture_model(palette)
  run_model(tui_model.Model(
    shared: session_model.Shared(
      ..initial.shared,
      peer: session_model.Replaying,
      context: context_view.State(
        ..initial.shared.context,
        surface: context_view.Overview,
        request: context_view.Idle,
        notice: "Illustrative captured observation · no provider calls",
      ),
    ),
    view: tui_model.View(..initial.view, overlay: tui_model.NoOverlay),
  ))
}

fn fixture_model(palette: String) -> tui_model.Model {
  let base =
    tui.new_model(
      connection.new_inbox(),
      workspace.Context("native UI fixture", None),
    )
  fixture(base, palette, main_update)
}

/// The captured six-agent fixture on the benchmark's pinned clock.
///
/// It uses the normal transcript surface so a full frame and a wheel event
/// exercise the same layout, strip and text painting as the shipped client.
///
/// ## Examples
///
/// ```gleam
/// let model = tui_agents_dev.render_model()
/// ```
pub fn render_model() -> tui_model.Model {
  let #(_, base) = tui_perf_dev.bench_model()
  let model =
    fixture(
      base,
      "dark",
      string.repeat(
        "Checking scroll anchors, allocation and CPU for six agents. 中文 👩‍💻 café é.\n\n",
        100,
      ),
    )
  tui_model.Model(
    ..model,
    view: tui_model.View(
      ..model.view,
      overlay: tui_model.NoOverlay,
      diff_view: tui_model.DiffHidden,
      queue_editor: queue_editor.new(),
    ),
  )
}

/// The row count and scroll position that witness a measured wheel burst.
///
/// ## Examples
///
/// ```gleam
/// let #(rows, offset) = tui_agents_dev.render_witness(model)
/// ```
pub fn render_witness(model: tui_model.Model) -> #(Int, Int) {
  #(model.view.rendered_row_count, model.view.scroll_offset)
}

const main_update =
  "Drafts now stay with their original session and strand. Checking the native layouts next."

fn fixture(
  base: tui_model.Model,
  palette: String,
  main_update: String,
) -> tui_model.Model {
  fixture_of(base, palette, six_agents(main_update))
}

/// A captured workspace of `count` agents on the benchmark's pinned clock,
/// for measuring how the capture fold scales with the number of strands.
///
/// The agents cycle through the four kinds of work the six-agent fixture
/// shows, so a share of them is live and a share carries an approval. The
/// capture decoder bounds a cut at 1024 cells, so a count above about two
/// hundred is refused by the decoder rather than measured.
///
/// ## Examples
///
/// ```gleam
/// let model = tui_agents_dev.scale_model(100)
/// ```
pub fn scale_model(count: Int) -> tui_model.Model {
  let #(_, base) = tui_perf_dev.bench_model()
  let model = fixture_of(base, "dark", scale_agents(count))
  tui_model.Model(
    shared: shared_set.tool_tails(model.shared, scale_tool_tails(count)),
    view: tui_model.View(
      ..model.view,
      overlay: tui_model.NoOverlay,
      diff_view: tui_model.DiffHidden,
      queue_editor: queue_editor.new(),
    ),
  )
}

/// The cut `scale_model(count)` is built from, undecoded, as the wire
/// delivers it. A `revision` above zero moves the cut's sequence, so the
/// model sees a changed cut rather than a repeat it ignores.
///
/// ## Examples
///
/// ```gleam
/// let captured = tui_agents_dev.scale_capture(100, 1)
/// ```
pub fn scale_capture(count: Int, revision: Int) -> snapshot.Captured {
  let #(_, base) = tui_perf_dev.bench_model()
  capture_of(base.shared.usage, scale_agents(count), revision).0
}

/// The shipped decoder over a cut, so a benchmark can time it alone.
///
/// ## Examples
///
/// ```gleam
/// let view = tui_agents_dev.scale_decode(captured)
/// ```
pub fn scale_decode(captured: snapshot.Captured) -> snapshot_view.View {
  let assert Ok(view) = snapshot_view.decode(captured)
    as "the scale fixture must pass the shipped capture decoder"
  view
}

/// A decoded cut applied to the model, as the lane applies a pushed
/// notice, whether the cut it carries is new or a repeat.
///
/// ## Examples
///
/// ```gleam
/// let again = tui_agents_dev.scale_apply(model, captured, view)
/// ```
pub fn scale_apply(
  model: tui_model.Model,
  captured: snapshot.Captured,
  view: snapshot_view.View,
) -> tui_model.Model {
  inbound.apply_channel_update(
    model,
    session_channel.Captured(captured, view, session_channel.Refreshed),
  )
}

/// The model with `count` strands listed beside the captured ones, as a
/// `strands` listing adopted from the daemon would leave it.
///
/// A capture is bounded at 1024 cells, but the listing is not bounded by the
/// decoder, so this is how a benchmark reaches counts the capture cannot.
///
/// ## Examples
///
/// ```gleam
/// let model = tui_agents_dev.listed_strands(tui_agents_dev.scale_model(6), 100_000)
/// ```
pub fn listed_strands(model: tui_model.Model, count: Int) -> tui_model.Model {
  let listed =
    list.repeat(Nil, count)
    |> list.index_map(fn(_, index) {
      let id = "sub:listed-" <> int.to_string(index)
      protocol.Strand(id, Some(id), case index % 7 {
        0 -> Some("assistant")
        _ -> None
      })
    })
  tui_model.Model(
    ..model,
    shared: shared_set.strands(
      model.shared,
      list.append(model.shared.strands, listed),
    ),
  )
}

// One streaming tail for each live agent, the shape a running tool call
// leaves on the strand until its durable result lands. The fold tests every
// retained tail against the cut, so a roster of live agents is what makes
// that cost visible. The presentation holds at most `max_tool_tails`.
fn scale_tool_tails(count: Int) -> List(transcript_line.ToolTail) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, offset) { offset + 1 })
  |> list.filter(fn(index) { index % 4 == 1 })
  |> list.take(transcript_lines.max_tool_tails)
  |> list.map(fn(index) {
    let name = "sub:scale-" <> int.to_string(index)
    transcript_line.ToolTail(
      strand: name,
      operation: "scale-op-" <> int.to_string(index),
      step: "step-1",
      source_index: 0,
      call_id: "scale-call-" <> int.to_string(index),
      stream: "stdout",
      text: "Reading the shard.",
      total_bytes: 18,
    )
  })
}

fn scale_agents(count: Int) -> List(Agent) {
  list.repeat(Nil, count)
  |> list.index_map(fn(_, offset) {
    let index = offset + 1
    let name = "sub:scale-" <> int.to_string(index)
    case index % 4 {
      0 -> Agent(name, "Check shard " <> name, "Shard finished.", Complete)
      1 ->
        Agent(
          name,
          "Run shard " <> name,
          "Reading the shard.",
          Active("fs_read"),
        )
      2 -> Agent(name, "Probe shard " <> name, "Probe failed.", Failed)
      _ -> Agent(name, "Hold shard " <> name, "Held for review.", Held)
    }
  })
  |> list.prepend(Agent(
    "main",
    "Integrate shards.",
    "Working.",
    Active("fs_read"),
  ))
}

fn six_agents(main_update: String) -> List(Agent) {
  [
    Agent(
      "main",
      "Integrate the agent workspace and preserve message targeting.",
      main_update,
      Active("agent_wait"),
    ),
    Agent(
      "sub:viewport-review",
      "Review scroll anchors and per-strand reading positions.",
      "Returning to main restores the frozen transcript and its original reading position.",
      Complete,
    ),
    Agent(
      "sub:terminal-checks",
      "Exercise small terminals, Unicode names, and control sequences.",
      "One fixture exposed a clipped action label at 40 columns. The normal 80-column layout fits.",
      Failed,
    ),
    Agent(
      "sub:protocol-review",
      "Verify exact-request approval ownership across refreshes.",
      "Ready to write the review report. Waiting for permission to write the requested file.",
      Active("fs_write"),
    ),
    Agent(
      "sub:paused-review",
      "Review restart behavior without changing the running daemon.",
      "Stopped before touching the running daemon. The next message will resume this strand.",
      Held,
    ),
    Agent(
      "advisor",
      "Review the primary strand's implementation and validation claims.",
      "Keep queued advice visibly separate from advice that the primary already received.",
      Active("fs_read"),
    ),
  ]
}

fn capture_of(
  usage: message.Usage,
  fixture: List(Agent),
  revision: Int,
) -> #(snapshot.Captured, snapshot_view.View) {
  let cells =
    fixture
    |> list.index_map(fn(agent, index) { agent_cells(agent, index * 10 + 1) })
    |> list.flatten
  let items =
    fixture
    |> list.index_map(fn(agent, index) {
      agent_entries(agent, index * 10 + 1, usage)
    })
    |> list.flatten
  let metadata =
    json.Object([
      #("cells", json.Array(cells)),
      #("message_count", json.Int(list.length(items))),
      #("usage", core_codec.encode_usage(usage)),
      #(
        "host_run_settings",
        json.Object([
          #("queue_mode", json.String("one_at_a_time")),
          #("tool_execution", json.String("parallel")),
          #("origin", json.Null),
        ]),
      ),
      #("peers", json.Array([])),
      #("pending_inputs", json.Array(fixture_queue())),
    ])
  let captured =
    snapshot.Captured(
      snapshot.Attachment(
        snapshot.Expected("native-fixture", "fixture", "fixture"),
        "review",
        message.Origin("reviewer", "Reviewer"),
        snapshot.Owner,
      ),
      list.length(fixture) * 10 + 100 + revision,
      metadata,
      // A cut retains at most one hundred items, newest first.
      snapshot.Window(list.take(list.reverse(items), 100), 0, None),
      None,
    )
  let assert Ok(view) = snapshot_view.decode(captured)
    as "the native fixture must pass the shipped capture decoder"
  #(captured, view)
}

fn fixture_of(
  base: tui_model.Model,
  palette: String,
  fixture: List(Agent),
) -> tui_model.Model {
  let #(captured, view) = capture_of(base.shared.usage, fixture, 0)
  let initial =
    tui_model.Model(
      shared: session_model.Shared(
        ..base.shared,
        session: "native-fixture",
        strands: [],
        transcript: [],
        models: [],
        current_model: "fixture-model",
      ),
      view: tui_model.View(..base.view, palette: selected_palette(palette)),
    )
    |> inbound.apply_channel_update(session_channel.Captured(
      captured,
      view,
      session_channel.Requested,
    ))
  let initial =
    tui_model.Model(
      shared: session_model.Shared(
        ..initial.shared,
        notice: "illustrative fixture · no provider calls",
        worktree: fixture_worktree(),
        note_board: Some(fixture_notes()),
        goal: Some(fixture_goal()),
        context: fixture_context(),
        jobs: Some(fixture_jobs()),
        jobs_observed_ms: Some(initial.view.last_frame_ms),
        jobs_notice: "Illustrative live-job observation · no provider calls",
        nudges: Some(advisor_pending.Board(
          "main",
          1,
          [
            "Keep exact approval ownership intact.\nThe selected preview is not permission to broaden the request.",
          ],
          1,
        )),
      ),
      view: tui_model.View(
        ..initial.view,
        overlay: tui_model.AgentInspector(agents.inspect("main")),
        diff_view: tui_model.DiffVisible,
        note_selected: Some("plan"),
        queue_editor: fixture_queue_editor(),
      ),
    )
  initial
}

fn run_model(initial: tui_model.Model) -> Nil {
  let _ =
    app.run_buffered_cursor_adaptive(
      default.new_with_options(backend.Options(mouse: True, paste: True)),
      initial,
      render.view,
      fixture_update,
      fn(model) { model.shared.quit },
      tick.terminal_poll_timeout,
    )
  Nil
}

fn fixture_context() -> context_view.State {
  context_view.State(
    "native-fixture:fixture:fixture:review",
    "main",
    context_view.Hidden,
    Some(context_view.Board(
      51,
      "main",
      42,
      "fixture-model",
      128_000,
      51_200,
      "reported_plus_estimate",
      49_500,
      Some(96_000),
      16_000,
      [
        context_view.Item("System prompt", "System prompt", 12_400),
        context_view.Item("Messages", "Messages", 31_800),
        context_view.Item("Tools", "Tools", 7000),
      ],
      [
        context_view.Item("message", "Native fixture summary", 1200),
        context_view.Item("tool", "worktree observation", 640),
      ],
      3,
    )),
    context_view.Requested,
    "Illustrative observation; refresh pending without a provider",
    0,
    None,
    None,
    context_view.Unrefused,
  )
}

fn fixture_jobs() -> live_jobs.Board {
  live_jobs.Board(
    "main",
    1_120_000,
    [
      live_jobs.Job(
        "job-native-layout",
        "running",
        "fixture-operation-a",
        "gleam run -m tui_agents_dev -- agents plain --verify-all-terminal-widths-and-capture-the-final-native-summary",
        62_000,
        1_300_000,
      ),
      live_jobs.Job(
        "job-review",
        "draining",
        "fixture-operation-b",
        "review illustrative context and summary panels",
        125_000,
        1_110_000,
      ),
    ],
    3,
    1,
  )
}

fn fixture_queue() -> List(json.JsonValue) {
  [
    fixture_pending(
      "fixture-steer",
      "steer",
      "Review the failed compact-layout assertion.\nConfirm the selected identity.\nCheck the steer badge.\nCheck the edit badge.\nInspect the captured excerpt label.\nPage to the next block.\nKeep the list selection stable.\nConfirm the eighth row.\nConfirm the ninth row.\nConfirm the tenth row.\nConfirm the eleventh row.\nNative paging tail reached.",
      11,
      snapshot_view.Editable,
    ),
    fixture_pending(
      "fixture-queued",
      "queue",
      "Prepare the native layout report with the wide and compact evidence attached.",
      12,
      snapshot_view.Editable,
    ),
    fixture_pending(
      "fixture-read-only",
      "queue",
      "This captured input belongs to an attachment without replacement authority.",
      13,
      snapshot_view.ReadOnly,
    ),
  ]
}

fn fixture_pending(
  id,
  kind,
  text,
  revision,
  editing: snapshot_view.Editing,
) -> json.JsonValue {
  json.Object([
    #("id", json.String(id)),
    #("strand", json.String("main")),
    #("kind", json.String(kind)),
    #("text", json.String(text)),
    #("revision", json.Int(revision)),
    #(
      "editable",
      json.Bool(case editing {
        snapshot_view.Editable -> True
        snapshot_view.ReadOnly -> False
      }),
    ),
  ])
}

fn fixture_queue_editor() -> queue_editor.State {
  let document =
    queued_input.Document(
      "fixture-queued",
      "main",
      12,
      queued_input.Queue,
      "Prepare the native layout report with the wide and compact evidence attached.\n\nKeep this authoritative original separate from the local unsaved line.",
      1,
      queued_input.Unlocked,
    )
  queue_editor.State(
    ..queue_editor.new(),
    message: "Retained unsaved draft · illustrative fixture",
    draft: Some(queue_editor.Draft(
      document,
      "native-fixture:fixture:fixture:review",
      json.to_string(
        json.Array([
          json.String("native-fixture"),
          json.String("fixture"),
          json.String("fixture"),
        ]),
      ),
      textarea.state_from_string(
        document.text <> "\nLocal unsaved draft: add the compact queue capture.",
      ),
      queue_editor.Editable,
    )),
  )
}

fn fixture_goal() -> goal_view.Board {
  goal_view.Pinned(
    status: goal_view.Paused(by: goal_view.ByOperator),
    because: "you paused this illustrative goal before native review",
    objective: "Finish the native agent workspace, preserve every session draft, and verify compact layouts.",
    token_budget: 400_000,
    tokens_used: 51_200,
    cost_used: 0.42,
    cost_evidence: usage_evidence.with_price(
      usage_evidence.reported(usage_evidence.Api),
      usage_evidence.ApiRates,
    ),
    continuations: 3,
    created_ms: 1_000_000,
    updated_ms: 1_060_000,
    reviewer_note: Some(
      "The focused goal card still needs review at 40 columns before the session is complete.",
    ),
    check: Some("bash scripts/test.sh tui --match goal"),
    last_check: Some(goal_view.CheckRun(
      command: "bash scripts/test.sh tui --match goal",
      status: Some(0),
      not_finished: None,
      output: "676 tests, 0 failures",
      ran_at_ms: 1_055_000,
    )),
    observed_at_ms: 1_120_000,
  )
}

// These boards are illustrative observations, not replies from a daemon.
// The production reducer still owns all navigation and recipient changes.
fn fixture_update(
  event: backend.InputEvent,
  model: tui_model.Model,
) -> tui_model.Model {
  let changed = tui.update(event, model)
  let target = case changed.view.overlay, changed.view.notes_open {
    tui_model.AgentInspector(agents.Inspector(
      detail: agents.Notes,
      selected:,
      ..,
    )),
      _
    -> Some(selected)
    _, True -> Some(changed.shared.active_strand)
    _, False -> None
  }
  case target {
    None -> changed
    Some(target) -> {
      let board = case target {
        "main" -> fixture_notes()
        _ ->
          notes_view.Board(target, 42, 2, [
            notes_view.Note(
              "findings",
              40,
              "{\"summary\":\"Recipient ownership stays explicit\",\"checks\":[\"Inspecting a worker keeps main as recipient\",\"Late replies retain their original note owner\"]}",
              notes_view.Complete,
            ),
            notes_view.Note(
              "next",
              42,
              "Report the remaining narrow-layout findings to main.\n\nThis is illustrative fixture data.",
              notes_view.Complete,
            ),
          ])
      }
      case changed.shared.note_board == Some(board) {
        True -> changed
        False ->
          changed
          |> inbound.apply_channel_update(
            session_channel.Auxiliary(protocol.NotesSnapshot(board)),
          )
          |> tui.update(backend.Tick, _)
      }
    }
  }
}

fn selected_palette(value: String) -> appearance.Palette {
  case value {
    "light" -> appearance.Light
    "ansi" -> appearance.Terminal
    "plain" -> appearance.Plain
    _ -> appearance.Dark
  }
}

fn op_id(n) {
  ids.mint_op(ids.generator(clock.fixed(n), n)).0
}

fn entry_id(n) {
  ids.mint_entry(ids.generator(clock.fixed(n), n)).0
}

fn configuration() {
  strand.StrandConfiguration(
    strand.ModelIdentity("fixture", "fixture-model"),
    strand.ThinkingHigh,
    ["fs_read"],
  )
}

fn fixture_notes() -> notes_view.Board {
  notes_view.Board("main", 42, 2, [
    notes_view.Note(
      "plan",
      41,
      "{\"goal\":\"Preserve recipient ownership\",\"next\":[\"Review send receipts\",\"Check narrow layout\"]}",
      notes_view.Complete,
    ),
    notes_view.Note(
      "evidence",
      42,
      "{\"fixture\":\"provider-free\",\"coverage\":[\"started\",\"steered\",\"failed\"]}",
      notes_view.Complete,
    ),
  ])
}

fn fixture_worktree() -> worktree_view.State {
  worktree_view.State(
    "fixture",
    None,
    Some(worktree_view.Board(
      7,
      42,
      "fixture-head",
      [
        worktree_view.File(
          "docs/review/native-layout.md",
          "A",
          " ",
          "@@ -0,0 +1,12 @@\n+native agent workspace findings\n+wide navigation verified\n+compact navigation verified\n+selected identity retained\n+added status visible\n+deleted status visible\n+binary status visible\n+sticky file header visible\n+page one complete\n+page two begins\n+composer draft retained\n+native patch paging tail\n",
          "text",
          "complete",
        ),
        worktree_view.File(
          "packages/tui/src/tui.gleam",
          " ",
          "D",
          "-legacy agent overlay path\n",
          "text",
          "complete",
        ),
      ],
      2,
      0,
      "complete",
      worktree_view.Committed("Fixture commit view", "", "complete"),
    )),
    0,
    worktree_view.Composer,
    worktree_view.Settled,
    "captured fixture worktree · 1 added · 1 deleted",
  )
}

fn send_calls(agent: String) -> List(message.AssistantBlock) {
  case agent {
    "main" -> [
      message.AssistantToolCall(message.ToolCall(
        "send-main-to-protocol",
        "agent_send",
        json.Object([
          #("to", json.String("sub:protocol-review")),
          #(
            "message",
            json.String(
              "Please verify the approval ownership path.\nRecord the exact request owner and the operation handle.\nReply with the observed delivery state.",
            ),
          ),
        ]),
        None,
        None,
      )),
    ]
    "sub:protocol-review" -> [
      message.AssistantToolCall(message.ToolCall(
        "send-protocol-to-main",
        "agent_send",
        json.Object([
          #("to", json.String("main")),
          #(
            "message",
            json.String(
              "Approval ownership is still exact.\nThe request belongs to sub:protocol-review.\nThe main strand may continue after the recorded decision.",
            ),
          ),
        ]),
        None,
        None,
      )),
    ]
    _ -> []
  }
}

fn send_results(agent: String, n: Int) -> List(snapshot.Item) {
  case agent {
    "main" -> [
      send_result(
        n,
        "send-main-to-protocol",
        "sub:protocol-review",
        "started",
        "Delivered to sub:protocol-review and started its active operation.",
      ),
    ]
    "sub:protocol-review" -> [
      send_result(
        n,
        "send-protocol-to-main",
        "main",
        "steered",
        "Delivered to main and steered its running turn.",
      ),
    ]
    _ -> []
  }
}

fn send_result(
  n: Int,
  call_id: String,
  target: String,
  delivery: String,
  text: String,
) -> snapshot.Item {
  snapshot.Loaded(
    entry.MessageEntry(
      entry_id(n + 3),
      Some(entry_id(n + 1)),
      n + 3,
      n + 3,
      message.ToolResultMessage(
        call_id,
        "agent_send",
        [message.ToolResultText(text <> "\nTarget: " <> target, None)],
        Some(json.Object([#("delivery", json.String(delivery))])),
        None,
        None,
        False,
        n + 3,
      ),
      False,
    ),
    0,
  )
}

fn cell(namespace, key, seq, value) {
  json.Object([
    #("namespace", json.String(register.ns_to_string(namespace))),
    #("key", json.String(key)),
    #("seq", json.Int(seq)),
    #("value", value),
  ])
}

fn agent_cells(agent: Agent, n: Int) -> List(json.JsonValue) {
  let current = case agent.work {
    Active(_) -> Some(op_id(n))
    Complete | Failed | Held -> None
  }
  let common = [
    cell(
      register.StrandConfig,
      agent.name,
      n,
      codec.encode_configuration(configuration()),
    ),
    cell(
      register.StrandLeaf,
      agent.name,
      n + 1,
      json.String(
        ids.entry_id_to_string(entry_id(
          n
          + case agent.work {
            Complete | Failed -> 2
            Active(_) ->
              case agent.name {
                "main" | "sub:protocol-review" -> 3
                _ -> 1
              }
            Held -> 1
          },
        )),
      ),
    ),
    cell(
      register.StrandState,
      agent.name,
      n + 1,
      codec.encode_strand_state(strand.StrandState(current, [])),
    ),
    cell(
      register.OpMeta,
      ids.op_id_to_string(op_id(n)),
      n,
      codec.encode_operation(operation.Operation(
        op_id(n),
        agent.name,
        None,
        n,
        operation.RunIntent([entry_id(n)]),
      )),
    ),
  ]
  let lifecycle = case agent.work {
    Active(_) ->
      cell(
        register.OpState,
        ids.op_id_to_string(op_id(n)),
        n + 1,
        codec.encode_state(operation.RunState(
          operation.Running,
          operation.RunSettings(
            operation.CompactionSettings(False, 0, 0),
            operation.ConsumeAll,
            operation.ConsumeAll,
            operation.Parallel,
          ),
          operation.Tools(
            operation.ToolBatch(
              entry_id(n + 1),
              configuration(),
              "fixture-step",
              [
                operation.CallEffectPending(
                  1,
                  entry_id(n + 2),
                  operation.ReplaySafe,
                ),
              ],
            ),
          ),
          operation.Inbox([], [], []),
          Some(entry_id(n + 1)),
        )),
      )
    Complete | Failed | Held ->
      cell(
        register.StrandLastResult,
        agent.name,
        n + 2,
        codec.encode_last_result(operation.RunLastResult(
          op_id(n),
          Some(entry_id(n + 1)),
          outcome(agent.work),
          Some(entry_id(n + 1)),
        )),
      )
  }
  let pending = case agent.work {
    Active("fs_write") -> [
      cell(
        register.FactCustom,
        "escalation/fixture-permission",
        n + 2,
        json.Object([
          #("id", json.String("fixture-permission")),
          #("status", json.String("pending")),
          #("tool", json.String("fs_write")),
          #(
            "preview",
            json.String(
              json.to_string(
                json.Object([
                  #("path", json.String("docs/review/native-layout.md")),
                  #(
                    "content",
                    json.String(
                      "Native layout checks passed.\nApproval keeps the transcript visible.\n",
                    ),
                  ),
                ]),
              ),
            ),
          ),
          #("action", json.String("fixture-action")),
          #("origin", json.Null),
          #(
            "denial",
            json.Object([
              #(
                "wanted",
                json.Array([
                  json.Object([
                    #("grant", json.String("writable_root")),
                    #("path", json.String("docs/review/native-layout.md")),
                  ]),
                ]),
              ),
            ]),
          ),
          #(
            "scope",
            json.Object([
              #("strand", json.String(agent.name)),
              #("operation", json.String(ids.op_id_to_string(op_id(n)))),
            ]),
          ),
        ]),
      ),
    ]
    _ -> []
  }
  list.append([lifecycle, ..common], pending)
}

fn outcome(work: Work) -> operation.RunOutcome {
  case work {
    Complete -> operation.RunCompleted(operation.CompletedByAssistant)
    Failed ->
      operation.RunFailed(operation.OperationError(
        "fixture-check",
        "Narrow action-label check failed",
        None,
      ))
    Held -> operation.RunAborted
    Active(_) -> operation.RunCompleted(operation.CompletedByAssistant)
  }
}

fn agent_entries(
  agent: Agent,
  n: Int,
  usage: message.Usage,
) -> List(snapshot.Item) {
  let prompt =
    entry.MessageEntry(
      entry_id(n),
      None,
      n,
      n,
      message.UserMessage([message.UserText(agent.task, None)], n, None),
      False,
    )
  let tools = case agent.work {
    Active(tool) ->
      list.append(send_calls(agent.name), [
        message.AssistantToolCall(message.ToolCall(
          "fixture-call",
          tool,
          case tool {
            "agent_wait" ->
              json.Object([
                #(
                  "handles",
                  json.Array([
                    json.String(
                      "sub:terminal-checks#" <> ids.op_id_to_string(op_id(21)),
                    ),
                  ]),
                ),
              ])
            "fs_write" ->
              json.Object([
                #("path", json.String("docs/review/native-layout.md")),
                #(
                  "content",
                  json.String(
                    "Native layout checks passed.\nApproval keeps the transcript visible.\n",
                  ),
                ),
              ])
            _ ->
              json.Object([#("path", json.String("packages/tui/src/tui.gleam"))])
          },
          None,
          None,
        )),
      ])
    Complete | Failed -> [
      message.AssistantToolCall(message.ToolCall(
        "fixture-call",
        "bash",
        json.Object([#("command", json.String("make check-tui"))]),
        None,
        None,
      )),
    ]
    Held -> []
  }
  let response =
    entry.MessageEntry(
      entry_id(n + 1),
      Some(entry_id(n)),
      n + 1,
      n + 1,
      message.AssistantMessage(
        [message.AssistantText(agent.update, None), ..tools],
        "fixture",
        "fixture",
        "fixture-model",
        None,
        None,
        None,
        usage,
        message.Stop,
        None,
        None,
        None,
        None,
        n + 1,
      ),
      False,
    )
  let results = case agent.work {
    Complete | Failed -> [
      snapshot.Loaded(
        entry.MessageEntry(
          entry_id(n + 2),
          Some(entry_id(n + 1)),
          n + 2,
          n + 2,
          message.ToolResultMessage(
            "fixture-call",
            "bash",
            [
              message.ToolResultText(
                case agent.work {
                  Failed ->
                    "Layout assertion failed at 40 columns.\nThe approval action label was clipped."
                  _ -> "The viewport and reading-position checks passed."
                },
                None,
              ),
            ],
            None,
            None,
            None,
            agent.work == Failed,
            n + 2,
          ),
          False,
        ),
        0,
      ),
    ]
    Active(_) -> send_results(agent.name, n)
    Held -> []
  }
  list.append(
    [snapshot.Loaded(prompt, 0), snapshot.Loaded(response, 0)],
    results,
  )
}
